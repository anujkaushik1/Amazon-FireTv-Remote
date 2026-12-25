import Foundation
import Network

/// `SimplePlayerMediaState` of the Fire TV built-in media player.
public enum CastState: Int32, Sendable { case noMedia = 0, preparing, readyToPlay, playing, paused, seeking, done, error }

/// `SimplePlayerStatus`. `condition` is `SimplePlayerMediaCondition` (0 = good).
public struct CastStatus: Sendable, Equatable {
    public var state: CastState
    public var condition: Int32
    /// Nil when the TV leaves the field out (current Fire OS does): ask `getVolume`/`isMute` for it.
    public var mute: Bool?
    public var volume: Double?
    public init(state: CastState, condition: Int32, mute: Bool? = nil, volume: Double? = nil) {
        self.state = state
        self.condition = condition
        self.mute = mute
        self.volume = volume
    }
}

/// Client for the Fire TV built-in media player (`amzn.thin.pl`, service `SimplePlayer`).
///
/// One persistent plain-TCP connection: a WhisperLink header handshake, then strict
/// TBinaryProtocol, no framing, sequence ID 0. Calls are written at once (pipelined) and
/// replies are matched in order. All state lives on `q`; every callback runs on `q`.
/// After the peer closes, a timeout, or `close()`, the next call opens a new connection.
public final class CastPlayer: @unchecked Sendable {
    public let host: String
    public let port: UInt16
    public let deviceName: String
    public let deviceUUID: String

    static let connectTimeout: UInt64 = 3_000_000_000
    static let replyTimeout: UInt64 = 6_000_000_000
    /// The TV may answer setMediaSource only after it has loaded the start of the media.
    static let mediaTimeout: UInt64 = 15_000_000_000
    /// Largest handshake reply header accepted.
    static let maxHead = 16_384

    private let q = DispatchQueue(label: "CastPlayer", qos: .userInteractive)
    private let info: [UInt8]
    private let headPrefix: String
    private let headSuffix: String

    private enum Phase { case idle, connecting, handshaking, ready }
    private var phase = Phase.idle
    private var conn: NWConnection?
    private var gen = 0
    /// Calls waiting for the handshake.
    private var outbox: [Call] = []
    /// Written calls; `inflight[head...]` wait for replies, in order.
    private var inflight: [Call] = []
    private var head = 0
    private var rx: [UInt8] = []
    private var rxPos = 0
    private var connectDeadline: UInt64 = 0
    private var timer: DispatchSourceTimer?
    /// Deadline the timer is set to, 0 when it is not set.
    private var armed: UInt64 = 0

    enum Done: Sendable {
        case void(@Sendable (Result<Void, FireTVError>) -> Void)
        case i64(@Sendable (Result<Int64, FireTVError>) -> Void)
        case status(@Sendable (Result<CastStatus, FireTVError>) -> Void)
        case bool(@Sendable (Result<Bool, FireTVError>) -> Void)

        var kind: Thrift.Kind {
            switch self {
            case .void: .void
            case .i64: .i64
            case .status: .status
            case .bool: .bool
            }
        }

        func fail(_ e: FireTVError) {
            switch self {
            case .void(let d): d(.failure(e))
            case .i64(let d): d(.failure(e))
            case .status(let d): d(.failure(e))
            case .bool(let d): d(.failure(e))
            }
        }

        func complete(_ o: Thrift.Outcome) {
            switch (self, o) {
            case (.void(let d), .void): d(.success(()))
            case (.i64(let d), .i64(let v)): d(.success(v))
            case (.status(let d), .status(let s)): d(.success(s))
            case (.bool(let d), .bool(let v)): d(.success(v))
            // The player threw (`SimplePlayerException` or `TApplicationException`). Current Fire OS throws
            // from setMediaSource and play even when audio then plays, so callers confirm with `status`.
            case (_, .exception): fail(.refused)
            default: fail(.badResponse)
            }
        }
    }

    struct Call: Sendable {
        let name: [UInt8]
        let bytes: Data
        let done: Done
        var sent: UInt64
        var timeout: UInt64 = CastPlayer.replyTimeout
    }

    public init(host: String, port: UInt16, deviceName: String, deviceUUID: String) {
        self.host = host
        self.port = port
        self.deviceName = deviceName
        self.deviceUUID = deviceUUID
        info = Self.info(deviceUUID: deviceUUID, osVersion: Self.osVersion)
        (headPrefix, headSuffix) = Self.handshakeParts(deviceName: deviceName, deviceUUID: deviceUUID)
    }

    deinit {
        timer?.setEventHandler {}
        timer?.cancel()
        if let c = conn { c.stateUpdateHandler = nil; c.cancel() }
        // No closure holds the player any more, so its state is safe to read here.
        let calls = (head < inflight.count ? Array(inflight[head...]) : []) + outbox
        if !calls.isEmpty { q.async { for c in calls { c.done.fail(.cancelled) } } }
    }

    // MARK: Public API (any thread)

    public func setMedia(url: String, mimeType: String, title: String, autoPlay: Bool, _ done: @escaping @Sendable (Result<Void, FireTVError>) -> Void) {
        let bytes = Thrift.setMediaSource(url: url, metadata: Self.metadata(mimeType: mimeType, title: title), autoPlay: autoPlay, info: info)
        submit(bytes, Thrift.nSetMediaSource, .void(done), timeout: Self.mediaTimeout)
    }

    public func play(_ done: @escaping @Sendable (Result<Void, FireTVError>) -> Void) { submit(Thrift.playCall, Thrift.nPlay, .void(done)) }
    public func pause(_ done: @escaping @Sendable (Result<Void, FireTVError>) -> Void) { submit(Thrift.pauseCall, Thrift.nPause, .void(done)) }
    public func stop(_ done: @escaping @Sendable (Result<Void, FireTVError>) -> Void) { submit(Thrift.stopCall, Thrift.nStop, .void(done)) }

    /// `relative`: move by `milliseconds` (may be negative) instead of going to it.
    public func seek(milliseconds: Int64, relative: Bool, _ done: @escaping @Sendable (Result<Void, FireTVError>) -> Void) {
        submit(Thrift.seek(milliseconds: milliseconds, relative: relative), Thrift.nSeek, .void(done))
    }

    public func status(_ done: @escaping @Sendable (Result<CastStatus, FireTVError>) -> Void) { submit(Thrift.getStatusCall, Thrift.nGetStatus, .status(done)) }
    public func position(_ done: @escaping @Sendable (Result<Int64, FireTVError>) -> Void) { submit(Thrift.getPositionCall, Thrift.nGetPosition, .i64(done)) }
    public func duration(_ done: @escaping @Sendable (Result<Int64, FireTVError>) -> Void) { submit(Thrift.getDurationCall, Thrift.nGetDuration, .i64(done)) }

    /// The TV's answer for one MIME type. Current Fire OS answers true only for audio.
    public func isMimeTypeSupported(_ mimeType: String, _ done: @escaping @Sendable (Result<Bool, FireTVError>) -> Void) {
        submit(Thrift.isMimeTypeSupported(mimeType), Thrift.nIsMimeTypeSupported, .bool(done))
    }

    public func setVolume(_ volume: Double, _ done: @escaping @Sendable (Result<Void, FireTVError>) -> Void) {
        submit(Thrift.setVolume(volume), Thrift.nSetVolume, .void(done))
    }

    /// Opens the connection and does the handshake now, so the first call pays no setup.
    public func prepare() { q.async { self.connectIfNeeded() } }

    /// Drops the connection and fails pending calls with `.cancelled`. A later call reconnects.
    public func close() { q.async { self.teardown(.cancelled) } }

    // MARK: Queue

    private func submit(_ bytes: Data?, _ name: [UInt8], _ done: Done, timeout: UInt64 = CastPlayer.replyTimeout) {
        q.async {
            guard let bytes else { done.fail(.badResponse); return }
            self.add(Call(name: name, bytes: bytes, done: done, sent: 0, timeout: timeout))
        }
    }

    private func add(_ call: Call) {
        guard phase == .ready, let c = conn else {
            outbox.append(call)
            connectIfNeeded()
            return
        }
        var call = call
        call.sent = Self.now()
        if head == inflight.count { arm(call.sent &+ call.timeout) }
        inflight.append(call)
        c.send(content: call.bytes, completion: .idempotent)
    }

    /// Writes every call queued during the handshake in one send.
    private func flush(_ c: NWConnection) {
        guard !outbox.isEmpty else { return }
        let now = Self.now()
        var bytes: Data
        if outbox.count == 1 {
            bytes = outbox[0].bytes
        } else {
            bytes = Data()
            bytes.reserveCapacity(outbox.reduce(0) { $0 + $1.bytes.count })
            for call in outbox { bytes.append(call.bytes) }
        }
        if head == inflight.count { arm(now &+ outbox[0].timeout) }
        for var call in outbox {
            call.sent = now
            inflight.append(call)
        }
        outbox.removeAll(keepingCapacity: true)
        c.send(content: bytes, completion: .idempotent)
    }

    // MARK: Connection

    private func connectIfNeeded() {
        guard conn == nil else { return }
        guard port != 0, let p = NWEndpoint.Port(rawValue: port) else { teardown(.unreachable); return }
        gen &+= 1
        let g = gen
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: FireTVLink.parameters(tls: false, queue: q, host: host))
        conn = c
        phase = .connecting
        rx.removeAll(keepingCapacity: true)
        rxPos = 0
        connectDeadline = Self.now() &+ Self.connectTimeout
        arm(connectDeadline)
        c.stateUpdateHandler = { [weak self] s in self?.connectionState(s, g) }
        c.start(queue: q)
    }

    private func connectionState(_ s: NWConnection.State, _ g: Int) {
        guard g == gen, let c = conn else { return }
        switch s {
        case .ready:
            guard phase == .connecting else { return }
            phase = .handshaking
            c.send(content: Data((headPrefix + String(Int.random(in: 0...8191)) + headSuffix).utf8), completion: .idempotent)
            receive(c, g)
        case .waiting, .failed:
            teardown(.unreachable)
        default:
            break
        }
    }

    private func receive(_ c: NWConnection, _ g: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, g == self.gen else { return }
            if let data, !data.isEmpty {
                self.rx.append(contentsOf: data)
                self.consume(g)
                guard g == self.gen else { return }
            }
            if isComplete || error != nil {
                self.teardown(.unreachable)
                return
            }
            self.receive(c, g)
        }
    }

    private func consume(_ g: Int) {
        if phase == .handshaking {
            guard let end = HTTP.find(rx, [13, 10, 13, 10], from: 0) else {
                if rx.count > Self.maxHead { teardown(.badResponse) }
                return
            }
            guard let status = Self.handshakeStatus(rx, end) else { teardown(.badResponse); return }
            guard (200..<300).contains(status) else { teardown(.http(status)); return }
            guard let c = conn else { return }
            rxPos = end + 4
            phase = .ready
            flush(c)
        }
        guard phase == .ready else { return }
        while rxPos < rx.count {
            // Bytes with no call waiting: the stream is out of step.
            guard head < inflight.count else { teardown(.badResponse); return }
            let call = inflight[head]
            let pos = rxPos
            let parsed = rx.withUnsafeBufferPointer { Thrift.reply(UnsafeBufferPointer(rebasing: $0[pos...]), name: call.name, kind: call.done.kind) }
            switch parsed {
            case .need:
                if rx.count - rxPos > Thrift.maxPending { teardown(.badResponse); return }
                if rxPos > 0 { rx.removeFirst(rxPos); rxPos = 0 }
                return
            case .malformed:
                teardown(.badResponse)
                return
            case .reply(let outcome, let used):
                rxPos += used
                head += 1
                if head == inflight.count {
                    inflight.removeAll(keepingCapacity: true)
                    head = 0
                } else if head >= 32 && head * 2 >= inflight.count {
                    inflight.removeFirst(head)
                    head = 0
                }
                // Watch the new head: calls have different limits, so its deadline can be earlier.
                if head < inflight.count { arm(inflight[head].sent &+ inflight[head].timeout) }
                call.done.complete(outcome)
            }
        }
        rx.removeAll(keepingCapacity: rx.capacity <= 65_536)
        rxPos = 0
    }

    /// Drops the connection and fails every queued and unanswered call with `e`. Written calls are never sent again.
    private func teardown(_ e: FireTVError) {
        gen &+= 1
        if let c = conn { c.stateUpdateHandler = nil; c.cancel() }
        conn = nil
        phase = .idle
        rx.removeAll(keepingCapacity: rx.capacity <= 65_536)
        rxPos = 0
        let calls = (head < inflight.count ? Array(inflight[head...]) : []) + outbox
        inflight.removeAll(keepingCapacity: true)
        head = 0
        outbox.removeAll(keepingCapacity: true)
        for c in calls { c.done.fail(e) }
    }

    // MARK: Timer

    /// One timer covers the connect deadline and the reply deadline of the oldest unanswered call.
    /// It only moves earlier; a late firing finds the current deadline and sets itself again.
    private func arm(_ deadline: UInt64) {
        if armed != 0 && armed <= deadline { return }
        armed = deadline
        if let t = timer {
            t.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .milliseconds(10))
            return
        }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.setEventHandler { [weak self] in self?.timerFired() }
        t.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .milliseconds(10))
        timer = t
        t.resume()
    }

    private func timerFired() {
        armed = 0
        let now = Self.now()
        switch phase {
        case .connecting, .handshaking:
            if now >= connectDeadline { teardown(.timeout) } else { arm(connectDeadline) }
        case .ready:
            guard head < inflight.count else { return }
            let deadline = inflight[head].sent &+ inflight[head].timeout
            if now >= deadline { teardown(.timeout) } else { arm(deadline) }
        case .idle:
            break
        }
    }

    // MARK: Encoding

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Like `UIDevice.systemVersion`: "17.4", or "17.4.1" when there is a patch number.
    static let osVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }()

    static func metadata(mimeType: String, title: String) -> Data {
        HTTP.json(["type": mimeType, "title": title, "description": title])
    }

    static func info(deviceUUID: String, osVersion: String) -> [UInt8] {
        [UInt8](HTTP.json(["Manufacturer": "Apple", "DeviceModel": "iPhone", "PackageName": "com.anujkaushik1.FireRemote",
                           "OSVersion": osVersion, "FlingSDKVersion": "iOS-1.3.4", "Uuid": deviceUUID]))
    }

    /// The handshake text before and after the connection ID number. Keys are in sorted order.
    static func handshakeParts(deviceName: String, deviceUUID: String) -> (String, String) {
        // A line break in a value would end the header line early.
        func clean(_ s: String) -> String { s.contains(where: \.isNewline) ? String(s.map { $0.isNewline ? " " : $0 }) : s }
        let prefix = "POST /whisperlink HTTP/1.0\r\n"
            + "x-amzn-account-hint: \r\n"
            + "x-amzn-amzn-dev-type: AMAZONFLINGDEV\r\n"
            + "x-amzn-channel: inet\r\n"
            + "x-amzn-connection-id: ios_"
        let suffix = "\r\n"
            + "x-amzn-connection-version: 0\r\n"
            + "x-amzn-dev-name: " + clean(deviceName) + "\r\n"
            + "x-amzn-dev-type: 0\r\n"
            + "x-amzn-dev-uuid: " + clean(deviceUUID) + "\r\n"
            + "x-amzn-dev-version: 1\r\n"
            + "x-amzn-svc-hash: \r\n"
            + "x-amzn-svc-name: AmazonSimpleMediaPlayer\r\n"
            + "x-amzn-svc-uuid: amzn.thin.pl\r\n"
            + "x-amzn-svc-version: 0\r\n"
            + "\r\n"
        return (prefix, suffix)
    }

    static func handshake(deviceName: String, deviceUUID: String, connectionID: Int) -> String {
        let (p, s) = handshakeParts(deviceName: deviceName, deviceUUID: deviceUUID)
        return p + String(connectionID) + s
    }

    /// Status code of the handshake reply whose header ends at `end` (the CRLFCRLF), or nil when malformed.
    static func handshakeStatus(_ b: [UInt8], _ end: Int) -> Int? {
        let lineEnd = min(HTTP.find(b, [13, 10], from: 0) ?? end, end)
        let parts = String(decoding: b[0..<lineEnd], as: UTF8.self).split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), parts[1].count == 3, parts[1].allSatisfy(\.isASCII),
              let status = Int(parts[1]), status >= 100 else { return nil }
        return status
    }
}

/// Thrift TBinaryProtocol for the `SimplePlayer` service: strict call encoding and bounded reply decoding.
enum Thrift {
    static let maxString = 1 << 20
    static let maxElements = 10_000
    static let maxDepth = 32
    /// Buffered bytes allowed without a complete reply.
    static let maxPending = 2 << 20

    enum Kind: Sendable { case void, i64, status, bool }
    /// `exception`: a `SimplePlayerException` or a `TApplicationException`.
    /// `missing`: a well-formed reply without a usable success value.
    enum Outcome: Sendable, Equatable { case void, i64(Int64), status(CastStatus), bool(Bool), exception, missing }
    /// `used` in `.reply` is the byte count of the message.
    enum Parse: Sendable, Equatable { case need, malformed, reply(Outcome, Int) }
    enum Stop: Error { case need, malformed }

    static let nSetMediaSource = Array("setMediaSource".utf8)
    static let nPlay = Array("play".utf8)
    static let nPause = Array("pause".utf8)
    static let nStop = Array("stop".utf8)
    static let nSeek = Array("seek".utf8)
    static let nGetStatus = Array("getStatus".utf8)
    static let nGetPosition = Array("getPosition".utf8)
    static let nGetDuration = Array("getDuration".utf8)
    static let nSetVolume = Array("setVolume".utf8)
    static let nIsMimeTypeSupported = Array("isMimeTypeSupported".utf8)

    static let playCall = empty(nPlay)
    static let pauseCall = empty(nPause)
    static let stopCall = empty(nStop)
    static let getStatusCall = empty(nGetStatus)
    static let getPositionCall = empty(nGetPosition)
    static let getDurationCall = empty(nGetDuration)

    /// Message header of a CALL with sequence ID 0.
    static func message(_ name: [UInt8], extra: Int) -> [UInt8] {
        var b: [UInt8] = []
        b.reserveCapacity(12 + name.count + extra)
        b.append(contentsOf: [0x80, 0x01, 0x00, 0x01])
        put32(&b, UInt32(name.count))
        b.append(contentsOf: name)
        b.append(contentsOf: [0, 0, 0, 0])
        return b
    }

    static func empty(_ name: [UInt8]) -> Data {
        var b = message(name, extra: 1)
        b.append(0)
        return Data(b)
    }

    static func put32(_ b: inout [UInt8], _ v: UInt32) {
        b.append(UInt8(truncatingIfNeeded: v >> 24))
        b.append(UInt8(truncatingIfNeeded: v >> 16))
        b.append(UInt8(truncatingIfNeeded: v >> 8))
        b.append(UInt8(truncatingIfNeeded: v))
    }

    static func put64(_ b: inout [UInt8], _ v: UInt64) {
        put32(&b, UInt32(truncatingIfNeeded: v >> 32))
        put32(&b, UInt32(truncatingIfNeeded: v))
    }

    /// Nil when a string is longer than `maxString`.
    static func setMediaSource(url: String, metadata: Data, autoPlay: Bool, info: [UInt8]) -> Data? {
        let u = url.utf8
        guard u.count <= maxString, metadata.count <= maxString, info.count <= maxString else { return nil }
        var b = message(nSetMediaSource, extra: 24 + u.count + metadata.count + info.count)
        b.append(contentsOf: [11, 0, 1])
        put32(&b, UInt32(u.count))
        b.append(contentsOf: u)
        b.append(contentsOf: [11, 0, 2])
        put32(&b, UInt32(metadata.count))
        b.append(contentsOf: metadata)
        b.append(contentsOf: [2, 0, 3, autoPlay ? 1 : 0])
        b.append(contentsOf: [2, 0, 4, 0])
        b.append(contentsOf: [11, 0, 5])
        put32(&b, UInt32(info.count))
        b.append(contentsOf: info)
        b.append(0)
        return Data(b)
    }

    static func seek(milliseconds: Int64, relative: Bool) -> Data {
        var b = message(nSeek, extra: 19)
        b.append(contentsOf: [8, 0, 1])
        put32(&b, relative ? 1 : 0)
        b.append(contentsOf: [10, 0, 2])
        put64(&b, UInt64(bitPattern: milliseconds))
        b.append(0)
        return Data(b)
    }

    /// Nil when the type is longer than `maxString`.
    static func isMimeTypeSupported(_ mime: String) -> Data? {
        let m = mime.utf8
        guard m.count <= maxString else { return nil }
        var b = message(nIsMimeTypeSupported, extra: 8 + m.count)
        b.append(contentsOf: [11, 0, 1])
        put32(&b, UInt32(m.count))
        b.append(contentsOf: m)
        b.append(0)
        return Data(b)
    }

    static func setVolume(_ volume: Double) -> Data {
        var b = message(nSetVolume, extra: 12)
        b.append(contentsOf: [4, 0, 1])
        put64(&b, volume.bitPattern)
        b.append(0)
        return Data(b)
    }

    static func reply(_ bytes: [UInt8], name: [UInt8], kind: Kind) -> Parse {
        bytes.withUnsafeBufferPointer { reply($0, name: name, kind: kind) }
    }

    /// Parses one reply to the call `name` from the start of `b`. A reply to another method is malformed (the stream is out of step).
    static func reply(_ b: UnsafeBufferPointer<UInt8>, name: [UInt8], kind: Kind) -> Parse {
        var r = Reader(b: b)
        do throws(Stop) {
            let v = try r.u32()
            let type: UInt8
            if v & 0x8000_0000 != 0 {
                guard v & 0xFFFF_0000 == 0x8001_0000 else { throw .malformed }
                type = UInt8(truncatingIfNeeded: v)
                guard try r.length(maxString) == name.count else { throw .malformed }
                try r.match(name)
            } else {
                // Old non-strict header: name length, name, type byte.
                guard Int(v) == name.count else { throw .malformed }
                try r.match(name)
                type = try r.u8()
            }
            try r.skip(4)  // sequence ID
            switch type {
            case 2:
                let o = try r.result(kind)
                return .reply(o, r.i)
            case 3:
                try r.skipFields(1)
                return .reply(.exception, r.i)
            default:
                throw .malformed
            }
        } catch {
            return error == .need ? .need : .malformed
        }
    }

    /// Byte size of fixed-size types.
    static func width(_ t: UInt8) -> Int? {
        switch t {
        case 2, 3: 1
        case 6: 2
        case 8: 4
        case 4, 10: 8
        case 16: 16
        default: nil
        }
    }

    struct Reader {
        let b: UnsafeBufferPointer<UInt8>
        var i = 0

        mutating func skip(_ n: Int) throws(Stop) {
            guard b.count - i >= n else { throw .need }
            i += n
        }

        mutating func u8() throws(Stop) -> UInt8 {
            guard i < b.count else { throw .need }
            i += 1
            return b[i - 1]
        }

        mutating func u16() throws(Stop) -> UInt16 {
            guard b.count - i >= 2 else { throw .need }
            let v = UInt16(b[i]) << 8 | UInt16(b[i + 1])
            i += 2
            return v
        }

        mutating func u32() throws(Stop) -> UInt32 {
            guard b.count - i >= 4 else { throw .need }
            let v = UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
            i += 4
            return v
        }

        mutating func u64() throws(Stop) -> UInt64 {
            let hi = try u32()
            let lo = try u32()
            return UInt64(hi) << 32 | UInt64(lo)
        }

        /// A string or container size, checked against `cap` before any byte of the content is needed.
        mutating func length(_ cap: Int) throws(Stop) -> Int {
            let n = Int32(bitPattern: try u32())
            guard n >= 0, Int(n) <= cap else { throw .malformed }
            return Int(n)
        }

        mutating func match(_ name: [UInt8]) throws(Stop) {
            guard b.count - i >= name.count else { throw .need }
            for k in 0..<name.count where b[i + k] != name[k] { throw .malformed }
            i += name.count
        }

        /// Skips one value of type `t` found at nesting `depth`.
        mutating func skipValue(_ t: UInt8, _ depth: Int) throws(Stop) {
            if let w = Thrift.width(t) { try skip(w); return }
            if t == 11 { try skip(try length(Thrift.maxString)); return }
            guard depth < Thrift.maxDepth else { throw .malformed }
            switch t {
            case 12:
                try skipFields(depth + 1)
            case 13:
                let k = try u8()
                let v = try u8()
                let n = try length(Thrift.maxElements)
                if let wk = Thrift.width(k), let wv = Thrift.width(v) {
                    try skip(n * (wk + wv))
                } else {
                    for _ in 0..<n {
                        try skipValue(k, depth + 1)
                        try skipValue(v, depth + 1)
                    }
                }
            case 14, 15:
                let e = try u8()
                let n = try length(Thrift.maxElements)
                if let w = Thrift.width(e) {
                    try skip(n * w)
                } else {
                    for _ in 0..<n { try skipValue(e, depth + 1) }
                }
            default:
                throw .malformed
            }
        }

        /// Skips the fields of a struct through its STOP byte.
        mutating func skipFields(_ depth: Int) throws(Stop) {
            while true {
                let t = try u8()
                if t == 0 { return }
                try skip(2)
                try skipValue(t, depth)
            }
        }

        /// The result struct of a REPLY: field 0 is the success value, field 1 the `SimplePlayerException`.
        mutating func result(_ kind: Kind) throws(Stop) -> Outcome {
            var out: Outcome = kind == .void ? .void : .missing
            var threw = false
            while true {
                let t = try u8()
                if t == 0 { return threw ? .exception : out }
                let id = Int16(bitPattern: try u16())
                if id == 0 && t == 10 && kind == .i64 {
                    out = .i64(Int64(bitPattern: try u64()))
                } else if id == 0 && t == 12 && kind == .status {
                    out = try status()
                } else if id == 0 && t == 2 && kind == .bool {
                    out = .bool(try u8() != 0)
                } else if id == 1 && t == 12 {
                    threw = true
                    try skipFields(2)
                } else {
                    try skipValue(t, 1)
                }
            }
        }

        /// `SimplePlayerStatus { 1:i32 state, 2:i32 condition, 3:bool mute, 4:double volume }`.
        mutating func status() throws(Stop) -> Outcome {
            var state: Int32?
            var condition: Int32 = 0
            var mute: Bool?
            var volume: Double?
            while true {
                let t = try u8()
                if t == 0 { break }
                let id = Int16(bitPattern: try u16())
                switch (id, t) {
                case (1, 8): state = Int32(bitPattern: try u32())
                case (2, 8): condition = Int32(bitPattern: try u32())
                case (3, 2): mute = try u8() != 0
                case (4, 4): volume = Double(bitPattern: try u64())
                default: try skipValue(t, 2)
                }
            }
            guard let s = state.flatMap(CastState.init(rawValue:)) else { return .missing }
            return .status(CastStatus(state: s, condition: condition, mute: mute, volume: volume))
        }
    }
}
