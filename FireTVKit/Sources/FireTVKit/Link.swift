import Foundation
import Network
import os

public enum LinkState: Sendable, Equatable { case idle, connecting, ready, unreachable }
public enum LinkEvent: Sendable { case state(LinkState), unauthorized, rejected(Int) }

/// One persistent, pipelined HTTP/1.1-over-TLS connection to a Fire TV.
///
/// Every request is written immediately to the open socket, so presses never wait for
/// earlier replies. Replies are matched in order. The connection opens on `start()` and
/// reopens at once when the TV closes it, so the next press never pays a handshake.
/// All mutable state lives on `q`.
public final class FireTVLink: @unchecked Sendable {
    public static let apiKey = "0987654321"
    public let host: String
    public let apiPort: UInt16
    public let wakePort: UInt16

    private let q = DispatchQueue(label: "FireTVLink", qos: .userInteractive)
    private let onEvent: @Sendable (LinkEvent) -> Void
    private let pending = OSAllocatedUnfairLock(initialState: 0)

    private var token: String?
    private var cache: [String: Data] = [:]
    private var conn: NWConnection?
    private var gen = 0
    private var ready = false
    private var readyAt: UInt64 = 0
    private var outbox: [Job] = []
    private var inflight: [Job] = []
    private var rx: [UInt8] = []
    private var active = false
    private var failures = 0
    private var retry: DispatchWorkItem?
    private var lastWake: UInt64 = 0
    private var state: LinkState = .idle
    private var watchdog: DispatchWorkItem?
    private var connectTimer: DispatchWorkItem?
    private var idleClose: DispatchWorkItem?
    private var nextID: UInt64 = 0
    private let linger: Double

    typealias Done = @Sendable (Result<HTTPResponse, FireTVError>) -> Void

    struct Job {
        let id: UInt64
        let bytes: Data
        var tries: Int
        let created: UInt64
        let maxAge: UInt64
        let done: Done?
        var sent: UInt64 = 0
        /// How long a written request may wait for its reply before the link counts as stalled.
        var replyTimeout: UInt64 { maxAge <= FireTVLink.keyAge ? 2_500_000_000 : 8_000_000_000 }
    }

    /// Why a connection ended. Decides which unanswered requests are sent again.
    enum DropReason {
        /// The peer closed or reset the socket, or it never opened. Requests with no reply bytes
        /// were most likely not run (the idle-close race), so they are sent once more.
        case closed
        /// No reply in time, or an unreadable reply. The TV may have run the requests: never resend.
        case stalled
    }

    private static let keyAge: UInt64 = 1_500_000_000
    private static let callAge: UInt64 = 8_000_000_000
    private static let releaseAge: UInt64 = 10_000_000_000

    /// `linger`: for a link that is not started, how long the socket stays open after the last reply.
    public init(host: String, token: String?, apiPort: UInt16 = 8080, wakePort: UInt16 = 8009, linger: Double = 0,
                onEvent: @escaping @Sendable (LinkEvent) -> Void) {
        self.host = host
        self.token = token
        self.apiPort = apiPort
        self.wakePort = wakePort
        self.linger = linger
        self.onEvent = onEvent
    }

    deinit {
        conn?.cancel()
        // No closure holds the link any more, so its state is safe to read here.
        for job in inflight + outbox { job.done?(.failure(.cancelled)) }
    }

    // MARK: Public API (any thread)

    /// Opens the connection now and keeps it open.
    public func start() { q.async { self.active = true; self.connectIfNeeded() } }

    /// Lets queued work finish (at most 1.5 s), then closes the connection.
    public func stop() {
        q.async {
            self.active = false
            self.retry?.cancel()
            self.retry = nil
            if self.inflight.isEmpty && self.outbox.isEmpty {
                self.teardown()
            } else {
                // Strong capture: the link lives until its callbacks have run.
                self.q.asyncAfter(deadline: .now() + 1.5) {
                    guard !self.active else { return }
                    self.teardown()
                }
            }
        }
    }

    public func setToken(_ token: String?) { q.async { self.token = token; self.cache.removeAll() } }

    /// Requests not yet answered. Read from any thread.
    public var pendingCount: Int { pending.withLock { $0 } }

    public func press(_ key: RemoteKey) { enqueue("POST", "/v1/FireTV?action=" + key.rawValue, nil, auth: true, maxAge: Self.keyAge, cacheable: true) }

    /// Deletes one character in the TV's text field. Same time limit as `type`, so one edit is never half applied.
    public func deleteBackward() {
        enqueue("POST", "/v1/FireTV?action=" + RemoteKey.backspace.rawValue, nil, auth: true, maxAge: Self.callAge, cacheable: true)
    }

    /// A repeat tick for a held button. Sends nothing while an earlier request is unanswered,
    /// so the TV never runs presses after the finger lifts. Returns true when sent.
    @discardableResult
    public func pressIfIdle(_ key: RemoteKey) -> Bool {
        let claimed = pending.withLock { count -> Bool in
            if count > 0 { return false }
            count += 1
            return true
        }
        guard claimed else { return false }
        q.async { self.add("POST", "/v1/FireTV?action=" + key.rawValue, nil, auth: true, maxAge: Self.keyAge, cacheable: true, done: nil) }
        return true
    }

    public func hold(_ key: RemoteKey, _ phase: KeyPhase) {
        enqueue("POST", "/v1/FireTV?action=" + key.rawValue, HTTP.json(["keyActionType": phase.rawValue]), auth: true,
                maxAge: phase == .up ? Self.releaseAge : Self.keyAge, cacheable: true)
    }

    public func playPause() { enqueue("POST", "/v1/media?action=play", nil, auth: true, maxAge: Self.keyAge, cacheable: true) }

    public func scan(_ direction: ScanDirection, _ phase: KeyPhase? = nil) {
        let body = phase.map { HTTP.json(["direction": direction.rawValue, "keyActionType": $0.rawValue]) } ?? HTTP.json(["direction": direction.rawValue])
        enqueue("POST", "/v1/media?action=scan", body, auth: true, maxAge: phase == .up ? Self.releaseAge : Self.keyAge, cacheable: true)
    }

    /// Types text into the focused field on the TV (appends).
    public func type(_ text: String) {
        guard !text.isEmpty else { return }
        enqueue("POST", "/v1/FireTV/text", HTTP.json(["text": text]), auth: true, maxAge: Self.callAge, cacheable: false)
    }

    public func openApp(_ appID: String) { enqueue("POST", "/v1/FireTV/app/" + HTTP.escape(appID), nil, auth: true, maxAge: Self.callAge, cacheable: false) }
    public func openSettings() { enqueue("POST", "/v1/FireTV/app/settings", nil, auth: true, maxAge: Self.callAge, cacheable: true) }

    public func apps(_ done: @escaping @Sendable (Result<[FireTVApp], FireTVError>) -> Void) {
        call("GET", "/v1/FireTV/apps", nil, auth: true) { r in done(Self.checked(r).map { parseApps($0.json) }) }
    }

    public func keyboardState(_ done: @escaping @Sendable (Result<HTTPResponse, FireTVError>) -> Void) {
        call("GET", "/v1/FireTV/keyboard", nil, auth: true) { done(Self.checked($0)) }
    }

    public func voice(start: Bool, _ done: @escaping @Sendable (Result<HTTPResponse, FireTVError>) -> Void) {
        call("POST", "/v1/FireTV/voiceCommand?action=" + (start ? "start" : "stop"), nil, auth: true) { done(Self.checked($0)) }
    }

    public func showPIN(friendlyName: String, _ done: @escaping @Sendable (Result<HTTPResponse, FireTVError>) -> Void) {
        call("POST", "/v1/FireTV/pin/display?friendlyName=" + HTTP.escape(friendlyName), HTTP.json(["friendlyName": friendlyName]), auth: false) { done(Self.checked($0)) }
    }

    /// Verifies the PIN shown on the TV. On success the link keeps and uses the returned token.
    public func verifyPIN(_ pin: String, _ done: @escaping @Sendable (Result<String, FireTVError>) -> Void) {
        call("POST", "/v1/FireTV/pin/verify?pin=" + HTTP.escape(pin), HTTP.json(["pin": pin]), auth: false) { [weak self] r in
            switch Self.checked(r) {
            case .success(let resp):
                let token = resp.descriptionField ?? ((resp.json as? [String: Any])?["token"] as? String) ?? resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty, token != "OK", !token.contains("{") else { done(.failure(.badResponse)); return }
                self?.setToken(token)
                done(.success(token))
            case .failure(let e):
                done(.failure(e))
            }
        }
    }

    /// Turns a non-2xx reply into a failure for typed calls.
    static func checked(_ r: Result<HTTPResponse, FireTVError>) -> Result<HTTPResponse, FireTVError> {
        guard case .success(let resp) = r, !resp.ok else { return r }
        return .failure(resp.status == 401 || resp.status == 403 ? .unauthorized : .http(resp.status))
    }

    /// Any request, for tools and tests. Delivers every HTTP reply as success, whatever its status.
    public func call(_ method: String, _ target: String, _ body: Data?, auth: Bool, _ done: @escaping @Sendable (Result<HTTPResponse, FireTVError>) -> Void) {
        pending.withLock { $0 += 1 }
        q.async { self.add(method, target, body, auth: auth, maxAge: Self.callAge, cacheable: false, done: done) }
    }

    /// Starts the TV's remote service (DIAL launch on the wake port).
    public func wake(_ done: (@Sendable (Bool) -> Void)? = nil) { q.async { self.sendWake(done) } }

    // MARK: Queue

    private func enqueue(_ method: String, _ target: String, _ body: Data?, auth: Bool, maxAge: UInt64, cacheable: Bool) {
        pending.withLock { $0 += 1 }
        q.async { self.add(method, target, body, auth: auth, maxAge: maxAge, cacheable: cacheable, done: nil) }
    }

    private func add(_ method: String, _ target: String, _ body: Data?, auth: Bool, maxAge: UInt64, cacheable: Bool, done: Done?) {
        idleClose?.cancel()
        idleClose = nil
        if auth && token == nil {
            if let done { done(.failure(.unauthorized)) } else { onEvent(.unauthorized) }
            pending.withLock { $0 -= 1 }
            return
        }
        let bytes: Data
        let cacheKey = cacheable ? method + target + (body.map { String(decoding: $0, as: UTF8.self) } ?? "") : ""
        if cacheable, let cached = cache[cacheKey] {
            bytes = cached
        } else {
            bytes = HTTP.request(method: method, target: target, host: host, port: apiPort, token: auth ? token : nil, body: body)
            if cacheable { cache[cacheKey] = bytes }
        }
        nextID &+= 1
        let job = Job(id: nextID, bytes: bytes, tries: 0, created: Self.now(), maxAge: maxAge, done: done)
        if ready, let c = conn {
            write(job, c)
        } else {
            outbox.append(job)
            connectIfNeeded()
        }
    }

    private func write(_ job: Job, _ c: NWConnection) {
        var job = job
        job.sent = Self.now()
        inflight.append(job)
        c.send(content: job.bytes, completion: .idempotent)
        if inflight.count == 1 { armWatchdog() }
    }

    private func complete(_ job: Job, _ result: Result<HTTPResponse, FireTVError>) {
        if let done = job.done {
            done(result)
        } else if case .success(let r) = result, !r.ok {
            onEvent(r.status == 401 || r.status == 403 ? .unauthorized : .rejected(r.status))
        }
        pending.withLock { $0 -= 1 }
    }

    // MARK: Connection

    private func connectIfNeeded() {
        guard conn == nil else { return }
        retry?.cancel()
        retry = nil
        gen &+= 1
        let g = gen
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: apiPort)!, using: Self.parameters(tls: true, queue: q, host: host))
        conn = c
        ready = false
        rx.removeAll(keepingCapacity: true)
        // Only from idle: an unreachable link stays unreachable until it is ready again.
        if state == .idle { setState(.connecting) }
        c.stateUpdateHandler = { [weak self] s in self?.connectionState(s, g) }
        // TCP has its own 2 s timeout; this also covers a TLS handshake that never completes.
        let timer = DispatchWorkItem { [weak self] in
            guard let self, g == self.gen, !self.ready else { return }
            self.drop(g, nil, .closed)
        }
        connectTimer?.cancel()
        connectTimer = timer
        q.asyncAfter(deadline: .now() + 3, execute: timer)
        c.start(queue: q)
    }

    private func connectionState(_ s: NWConnection.State, _ g: Int) {
        guard g == gen else { return }
        switch s {
        case .ready:
            guard let c = conn else { return }
            connectTimer?.cancel()
            connectTimer = nil
            ready = true
            readyAt = Self.now()
            setState(.ready)
            let now = Self.now()
            let queued = outbox
            outbox.removeAll(keepingCapacity: true)
            for job in queued {
                if now &- job.created > job.maxAge { complete(job, .failure(.timeout)) } else { write(job, c) }
            }
            receive(c, g)
        case .waiting(let e), .failed(let e):
            drop(g, e, .closed)
        default:
            break
        }
    }

    private func receive(_ c: NWConnection, _ g: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, g == self.gen else { return }
            if let data, !data.isEmpty {
                self.rx.append(contentsOf: data)
                self.parse(g, eof: false)
                guard g == self.gen else { return }
            }
            if isComplete || error != nil {
                if isComplete { self.parse(g, eof: true) }
                self.drop(g, error, .closed)
                return
            }
            self.receive(c, g)
        }
    }

    private func parse(_ g: Int, eof: Bool) {
        while g == gen {
            switch HTTP.parse(rx, eof: eof) {
            case .need:
                if inflight.isEmpty { watchdog?.cancel(); watchdog = nil }
                if !active && inflight.isEmpty && outbox.isEmpty { closeWhenIdle() }
                return
            case .malformed:
                drop(g, nil, .stalled)
                return
            case .response(let r, let used):
                rx.removeFirst(used)
                if r.status < 200 { continue }
                guard !inflight.isEmpty else { continue }
                let job = inflight.removeFirst()
                failures = 0
                complete(job, .success(r))
                if inflight.isEmpty { watchdog?.cancel(); watchdog = nil } else { armWatchdog() }
                if r.closes { drop(g, nil, .closed); return }
            }
        }
    }

    private func drop(_ g: Int, _ error: NWError?, _ reason: DropReason) {
        guard g == gen, let c = conn else { return }
        c.stateUpdateHandler = nil
        c.cancel()
        conn = nil
        ready = false
        // Bytes of an unfinished reply mean the TV ran the first unanswered request.
        let replyStarted = !rx.isEmpty
        rx.removeAll(keepingCapacity: true)
        watchdog?.cancel()
        watchdog = nil
        connectTimer?.cancel()
        connectTimer = nil
        let lived = readyAt == 0 ? 0 : Self.now() &- readyAt
        readyAt = 0
        let hadWork = !inflight.isEmpty || !outbox.isEmpty
        var again: [Job] = []
        let unanswered = inflight
        inflight.removeAll(keepingCapacity: true)
        for (i, var job) in unanswered.enumerated() {
            if reason == .closed && !(i == 0 && replyStarted) && job.tries == 0 {
                job.tries = 1
                again.append(job)
            } else {
                complete(job, .failure(reason == .stalled ? .timeout : .unreachable))
            }
        }
        outbox = again + outbox
        if !hadWork && lived > 2_000_000_000 { failures = 0 }
        failures += 1
        let refused: Bool
        if case .posix(let code)? = error, code == .ECONNREFUSED { refused = true } else { refused = false }
        if refused && Self.now() &- lastWake > 3_000_000_000 { sendWake(nil) }
        let now = Self.now()
        outbox.removeAll { job in
            guard now &- job.created > job.maxAge else { return false }
            complete(job, .failure(failures >= 3 ? .unreachable : .timeout))
            return true
        }
        if failures >= 3 { setState(.unreachable) } else if failures >= 2 && state == .ready { setState(.connecting) }
        guard active || !outbox.isEmpty else { setState(.idle); return }
        let delay: Double = failures <= 1 ? (refused ? 0.3 : 0) : min(0.25 * Double(1 << min(failures - 2, 5)), 5)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retry = nil
            if self.active || !self.outbox.isEmpty { self.connectIfNeeded() }
        }
        retry = work
        q.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func armWatchdog() {
        watchdog?.cancel()
        guard let first = inflight.first else { watchdog = nil; return }
        let id = first.id
        let g = gen
        let work = DispatchWorkItem { [weak self] in
            guard let self, g == self.gen, self.inflight.first?.id == id else { return }
            self.drop(g, nil, .stalled)
        }
        watchdog = work
        let deadline = first.sent &+ first.replyTimeout
        let now = Self.now()
        let wait = deadline > now ? deadline - now : 0
        q.asyncAfter(deadline: .now() + .nanoseconds(Int(max(wait, 50_000_000))), execute: work)
    }

    /// An unstarted link closes after its work, at once or after `linger` seconds without new work.
    private func closeWhenIdle() {
        idleClose?.cancel()
        idleClose = nil
        guard linger > 0 else { teardown(); return }
        let g = gen
        let work = DispatchWorkItem { [weak self] in
            guard let self, g == self.gen, !self.active, self.inflight.isEmpty, self.outbox.isEmpty else { return }
            self.teardown()
        }
        idleClose = work
        q.asyncAfter(deadline: .now() + linger, execute: work)
    }

    private func teardown() {
        gen &+= 1
        if let c = conn { c.stateUpdateHandler = nil; c.cancel() }
        conn = nil
        ready = false
        readyAt = 0
        rx.removeAll(keepingCapacity: true)
        watchdog?.cancel()
        watchdog = nil
        connectTimer?.cancel()
        connectTimer = nil
        idleClose?.cancel()
        idleClose = nil
        retry?.cancel()
        retry = nil
        let jobs = inflight + outbox
        inflight.removeAll()
        outbox.removeAll()
        for job in jobs { complete(job, .failure(.cancelled)) }
        failures = 0
        setState(.idle)
    }

    private func setState(_ s: LinkState) {
        guard s != state else { return }
        state = s
        onEvent(.state(s))
    }

    private final class Once: @unchecked Sendable { var fired = false }

    private func sendWake(_ done: (@Sendable (Bool) -> Void)?) {
        lastWake = Self.now()
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: wakePort)!, using: Self.parameters(tls: false, queue: q, host: host))
        let request = Data("POST /apps/FireTVRemote HTTP/1.1\r\nHost: \(host):\(wakePort)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        let once = Once()
        let finish: @Sendable (Bool) -> Void = { ok in
            guard !once.fired else { return }
            once.fired = true
            c.stateUpdateHandler = nil
            c.cancel()
            done?(ok)
        }
        c.stateUpdateHandler = { s in
            switch s {
            case .ready:
                c.send(content: request, completion: .contentProcessed { error in
                    if error != nil { finish(false); return }
                    c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                        finish(data.map { String(decoding: $0.prefix(16), as: UTF8.self).contains(" 2") } ?? false)
                    }
                })
            case .failed, .waiting:
                finish(false)
            default:
                break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 2) { finish(false) }
    }

    /// `host` binds the connection to the LAN interface that holds it (see `LAN.interface(for:)`).
    static func parameters(tls: Bool, queue: DispatchQueue, host: String) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 2
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let p: NWParameters
        if tls {
            let t = NWProtocolTLS.Options()
            let o = t.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(o, .TLSv12)
            sec_protocol_options_set_tls_resumption_enabled(o, true)
            // The TV serves a self-signed certificate on the local network.
            sec_protocol_options_set_verify_block(o, { _, _, complete in complete(true) }, queue)
            p = NWParameters(tls: t, tcp: tcp)
        } else {
            p = NWParameters(tls: nil, tcp: tcp)
        }
        p.serviceClass = .responsiveData
        p.prohibitedInterfaceTypes = [.cellular]
        p.requiredInterface = LAN.interface(for: host)
        p.preferNoProxies = true
        return p
    }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
}
