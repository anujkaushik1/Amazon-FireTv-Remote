import Foundation
import Network

/// Player state reported by the Fire Remote Receiver app (`docs/receiver-protocol.md`).
public enum ReceiverState: String, Sendable { case idle, loading, playing, paused, ended, showing, error }

public struct ReceiverStatus: Sendable, Equatable {
    /// The `id` of the `load` this status belongs to (0: none).
    public var id: Int
    public var state: ReceiverState
    public var position: Int64
    public var duration: Int64
    public var error: String?
    public init(id: Int, state: ReceiverState, position: Int64, duration: Int64, error: String? = nil) {
        self.id = id
        self.state = state
        self.position = position
        self.duration = duration
        self.error = error
    }
}

public enum ReceiverEvent: Sendable, Equatable {
    case hello(app: String, model: String)
    case status(ReceiverStatus)
    /// The connection ended. The next command connects again.
    case closed
}

/// Client for the Fire Remote Receiver app on the TV: one TCP connection, one JSON object per line
/// in each direction, status pushed by the TV (no polling). Commands sent before the connection is
/// ready wait in order and go out in one write. All work runs on one serial queue.
public final class ReceiverPlayer: @unchecked Sendable {
    public static let port: UInt16 = 47101
    public static let package = "com.anujkaushik1.fireremote.receiver"
    static let maxLine = 64 << 10

    public let host: String
    let port: UInt16
    private let q = DispatchQueue(label: "receiver", qos: .userInteractive)
    private let onEvent: @Sendable (ReceiverEvent) -> Void
    private var conn: NWConnection?
    private var gen = 0
    /// True after the receiver's `hello`.
    private var ready = false
    private var outbox: [Data] = []
    private var rx: [UInt8] = []
    private var waiters: [@Sendable (Result<Void, FireTVError>) -> Void] = []
    private var deadline: DispatchWorkItem?

    /// `onEvent` runs on the player's queue.
    public init(host: String, port: UInt16 = ReceiverPlayer.port, onEvent: @escaping @Sendable (ReceiverEvent) -> Void) {
        self.host = host
        self.port = port
        self.onEvent = onEvent
    }

    deinit {
        if let c = conn { c.stateUpdateHandler = nil; c.cancel() }
        deadline?.cancel()
        let w = waiters
        if !w.isEmpty { q.async { for d in w { d(.failure(.cancelled)) } } }
    }

    // MARK: Public API (any thread)

    /// Opens the connection if needed. `done` gets success at the receiver's `hello`, and a failure when the
    /// port refuses (the app is not running or not installed), the peer is not the receiver, or after `timeout` seconds.
    public func connect(timeout: Double = 1, _ done: @escaping @Sendable (Result<Void, FireTVError>) -> Void) {
        q.async {
            if self.ready { done(.success(())); return }
            self.waiters.append(done)
            self.open(timeout: timeout)
        }
    }

    public func load(id: Int, url: String, kind: String, mimeType: String, title: String, position: Int64 = 0, autoPlay: Bool = true) {
        let line = Self.loadLine(id: id, url: url, kind: kind, mimeType: mimeType, title: title, position: position, autoPlay: autoPlay)
        q.async { self.send(line) }
    }

    public func play() { q.async { self.send(Self.playLine) } }
    public func pause() { q.async { self.send(Self.pauseLine) } }
    public func toggle() { q.async { self.send(Self.toggleLine) } }
    public func stop() { q.async { self.send(Self.stopLine) } }
    public func requestStatus() { q.async { self.send(Self.statusLine) } }
    public func seek(to milliseconds: Int64) { let l = Self.line("{\"op\":\"seek\",\"ms\":\(max(0, milliseconds))}"); q.async { self.send(l) } }
    public func seek(by milliseconds: Int64) { let l = Self.line("{\"op\":\"seek\",\"by\":\(milliseconds)}"); q.async { self.send(l) } }

    /// Drops the connection and any unsent commands.
    public func close() { q.async { self.drop(.cancelled, notify: false) } }

    // MARK: Lines

    static let playLine = line(#"{"op":"play"}"#)
    static let pauseLine = line(#"{"op":"pause"}"#)
    static let toggleLine = line(#"{"op":"toggle"}"#)
    static let stopLine = line(#"{"op":"stop"}"#)
    static let statusLine = line(#"{"op":"status"}"#)

    static func line(_ s: String) -> Data { Data((s + "\n").utf8) }

    static func loadLine(id: Int, url: String, kind: String, mimeType: String, title: String, position: Int64, autoPlay: Bool) -> Data {
        var s = #"{"op":"load","id":"# + String(id)
        s += #","url":"# + quote(url) + #","kind":"# + quote(kind) + #","mime":"# + quote(mimeType)
        s += #","title":"# + quote(title) + #","pos":"# + String(max(0, position)) + #","autoplay":"# + (autoPlay ? "true" : "false") + "}\n"
        return Data(s.utf8)
    }

    /// A JSON string literal. Escapes quote, backslash and every control character, so a value can never end the line.
    static func quote(_ s: String) -> String {
        var o = "\""
        o.reserveCapacity(s.utf8.count + 2)
        for u in s.unicodeScalars {
            switch u {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            case "\r": o += "\\r"
            case "\t": o += "\\t"
            case "\u{2028}": o += "\\u2028"
            case "\u{2029}": o += "\\u2029"
            default:
                if u.value < 0x20 {
                    o += String(format: "\\u%04x", u.value)
                } else {
                    o.unicodeScalars.append(u)
                }
            }
        }
        return o + "\""
    }

    /// Parses one line from the TV. Nil for an event this client does not know or a malformed line.
    static func event(_ line: ArraySlice<UInt8>) -> ReceiverEvent? {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any], let ev = o["ev"] as? String else { return nil }
        switch ev {
        case "hello":
            return .hello(app: o["app"] as? String ?? "", model: o["model"] as? String ?? "")
        case "status":
            guard let s = (o["state"] as? String).flatMap(ReceiverState.init(rawValue:)) else { return nil }
            return .status(ReceiverStatus(id: int(o["id"]).map(Int.init) ?? 0, state: s, position: max(0, int(o["pos"]) ?? 0),
                                          duration: max(0, int(o["dur"]) ?? 0), error: o["err"] as? String))
        default:
            return nil
        }
    }

    private static func int(_ v: Any?) -> Int64? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d > -9.2e18, d < 9.2e18 else { return nil }
        return n.int64Value
    }

    // MARK: Connection (queue only)

    private func send(_ line: Data) {
        guard ready, let c = conn else {
            outbox.append(line)
            open(timeout: 3)
            return
        }
        c.send(content: line, completion: .idempotent)
    }

    private func open(timeout: Double) {
        guard conn == nil, let p = NWEndpoint.Port(rawValue: port) else {
            if conn == nil { fail(.unreachable) }
            return
        }
        gen &+= 1
        let g = gen
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: FireTVLink.parameters(tls: false, queue: q, host: host))
        conn = c
        ready = false
        rx.removeAll(keepingCapacity: true)
        let d = DispatchWorkItem { [weak self] in
            guard let self, g == self.gen, !self.ready else { return }
            self.drop(.timeout, notify: true)
        }
        deadline = d
        q.asyncAfter(deadline: .now() + timeout, execute: d)
        c.stateUpdateHandler = { [weak self] s in
            guard let self, g == self.gen else { return }
            switch s {
            case .ready: self.receive(c, g)
            case .waiting, .failed: self.drop(.unreachable, notify: true)
            default: break
            }
        }
        c.start(queue: q)
    }

    private func receive(_ c: NWConnection, _ g: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, g == self.gen else { return }
            if let data, !data.isEmpty {
                self.rx.append(contentsOf: data)
                self.lines(c, g)
                guard g == self.gen else { return }
            }
            if isComplete || error != nil {
                self.drop(.unreachable, notify: true)
                return
            }
            self.receive(c, g)
        }
    }

    private func lines(_ c: NWConnection, _ g: Int) {
        var start = 0
        while let nl = rx[start...].firstIndex(of: 10) {
            let line = rx[start..<nl]
            start = nl + 1
            guard let e = Self.event(line) else { continue }
            if case .hello = e, !ready { becomeReady(c) }
            onEvent(e)
            guard g == gen else { return }
        }
        if start > 0 { rx.removeFirst(start) }
        if rx.count > Self.maxLine { drop(.badResponse, notify: true) }
    }

    private func becomeReady(_ c: NWConnection) {
        ready = true
        deadline?.cancel()
        deadline = nil
        if !outbox.isEmpty {
            var all = Data()
            all.reserveCapacity(outbox.reduce(0) { $0 + $1.count })
            for l in outbox { all.append(l) }
            outbox.removeAll(keepingCapacity: true)
            c.send(content: all, completion: .idempotent)
        }
        let w = waiters
        waiters.removeAll()
        for d in w { d(.success(())) }
    }

    /// Ends the connection. Unsent commands are dropped: a stale play/seek must not fire later.
    private func drop(_ e: FireTVError, notify: Bool) {
        gen &+= 1
        deadline?.cancel()
        deadline = nil
        let wasOpen = conn != nil
        if let c = conn { c.stateUpdateHandler = nil; c.cancel() }
        conn = nil
        let hadHello = ready
        ready = false
        outbox.removeAll()
        rx.removeAll()
        fail(e)
        if notify, wasOpen, hadHello { onEvent(.closed) }
    }

    private func fail(_ e: FireTVError) {
        let w = waiters
        waiters.removeAll()
        for d in w { d(.failure(e)) }
    }
}
