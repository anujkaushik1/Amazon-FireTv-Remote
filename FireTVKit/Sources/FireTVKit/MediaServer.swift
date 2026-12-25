import Foundation
import Network
import os
#if canImport(Darwin)
import Darwin
#endif

/// A tiny HTTP/1.1 server that streams published local files to a media player on the LAN.
///
/// - Serves only paths that `publish` returned. A path is a lookup key; it is never joined to a directory.
/// - GET and HEAD; other methods get 405. Keep-alive and pipelined requests are supported.
/// - One byte range per request: `bytes=a-b`, `bytes=a-`, `bytes=-n`. A Range header with more than one
///   range is ignored and the full file is sent with 200 (RFC 9110 permits this). An unknown range unit
///   is ignored too. A malformed or unsatisfiable byte range gets 416 with `Content-Range: bytes */size`.
///   `If-Range` is honored by exact match of the strong ETag or the Last-Modified date; on a mismatch
///   the Range is ignored (200).
/// - Each response opens the file once and streams it with `pread` in 256 KiB chunks. At most two chunks
///   per connection are queued in Network.framework (zero-copy `DispatchData`); the next read happens only
///   when a send completes. A reset, a failed send or a stopped server closes the file at once.
/// - A file unpublished while a response streams: that response finishes from the open descriptor;
///   new requests get 404.
/// - The listener and the connection table live on `q`. Each connection has its own serial queue that
///   owns all of its state. The published-file table is behind a lock.
public final class MediaServer: @unchecked Sendable {
    struct Entry: Sendable {
        let path: String
        let mime: String
    }

    static let chunk = 256 * 1024
    static let window = 2
    static let maxHeader = 16 * 1024
    static let rxCap = 64 * 1024
    static let maxConnections = 64

    /// Seconds an idle keep-alive connection stays open. Set before `start()`.
    var idleTimeout: Double = 30

    private let q = DispatchQueue(label: "MediaServer", qos: .userInitiated)
    private let startLock = NSLock()
    let table = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])
    let openFiles = OSAllocatedUnfairLock(initialState: 0)
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var conns: [Int: Conn] = [:]
    private var nextID = 0

    public init() {}

    deinit {
        listener?.cancel()
        for c in conns.values { c.shutdown() }
    }

    // MARK: Public API (any thread except the server's own queue)

    /// Starts listening on any free TCP port (or the given one) on all interfaces. Returns the port. Idempotent.
    public func start(port: UInt16 = 0) throws -> UInt16 {
        dispatchPrecondition(condition: .notOnQueue(q))
        startLock.lock()
        defer { startLock.unlock() }
        if let p = q.sync(execute: { listener != nil && boundPort != 0 ? boundPort : nil }) { return p }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 4
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        let endpoint: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let l = try NWListener(using: params, on: endpoint)
        let wait = StartWait()
        l.stateUpdateHandler = { [weak self, weak l] s in
            guard let l else { return }
            switch s {
            case .ready:
                let p = l.port?.rawValue ?? 0
                if let self, self.listener === l { self.boundPort = p }
                wait.finish(p == 0 ? .failure(.posix(.EADDRNOTAVAIL)) : .success(p))
            case .waiting(let e):
                // Only fatal while starting; once ready, the listener recovers by itself.
                if !wait.done { wait.finish(.failure(e)); self?.listenerDied(l) }
            case .failed(let e):
                wait.finish(.failure(e))
                self?.listenerDied(l)
            case .cancelled:
                wait.finish(.failure(.posix(.ECANCELED)))
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] c in
            guard let self else { c.cancel(); return }
            self.accept(c)
        }
        q.sync { listener = l }
        l.start(queue: q)
        if wait.sem.wait(timeout: .now() + 5) == .timedOut {
            q.sync { if listener === l { listener = nil; boundPort = 0 } }
            l.cancel()
            throw NWError.posix(.ETIMEDOUT)
        }
        switch wait.result {
        case .success(let p)?:
            return p
        case .failure(let e)?:
            q.sync { if listener === l { listener = nil; boundPort = 0 } }
            l.cancel()
            throw e
        case nil:
            throw NWError.posix(.ECANCELED)
        }
    }

    /// Stops listening and closes every connection and open file.
    public func stop() {
        dispatchPrecondition(condition: .notOnQueue(q))
        let all: [Conn] = q.sync {
            listener?.cancel()
            listener = nil
            boundPort = 0
            let a = Array(conns.values)
            conns.removeAll()
            return a
        }
        for c in all { c.shutdown() }
    }

    /// Makes a local file available. Returns the URL path, e.g. "/m/3F2A…9C1B.mp4" (128-bit random token + the file's extension).
    public func publish(file: URL, mimeType: String) -> String {
        var rng = SystemRandomNumberGenerator()
        let token = Self.hex(rng.next() as UInt64) + Self.hex(rng.next() as UInt64)
        let ext = String(file.pathExtension.lowercased().unicodeScalars.filter { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)) }.prefix(10).map(Character.init))
        let key = "/m/" + token + (ext.isEmpty ? "" : "." + ext)
        let path = file.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? file.path(percentEncoded: false)
        var mime = String(mimeType.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }.map(Character.init))
        mime = mime.trimmingCharacters(in: .whitespaces)
        if mime.isEmpty { mime = "application/octet-stream" }
        let entry = Entry(path: path, mime: mime)
        table.withLock { $0[key] = entry }
        return key
    }

    /// Removes a published path. New requests for it get 404; a response already streaming finishes.
    public func unpublish(path: String) {
        let key = path.hasPrefix("/") ? path : (URL(string: path)?.path(percentEncoded: true) ?? path)
        table.withLock { _ = $0.removeValue(forKey: key) }
    }

    public func unpublishAll() {
        table.withLock { $0.removeAll() }
    }

    /// The phone's IPv4 address on the interface that can reach `peer` (same subnet), else the Wi-Fi (en0) IPv4, else nil.
    public static func localIPv4(reaching peer: String) -> String? {
        var target = in_addr()
        let havePeer = inet_pton(AF_INET, peer, &target) == 1
        let peerHost = UInt32(bigEndian: target.s_addr)
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var best: (ip: String, mask: UInt32)?
        var wifi: String?
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            p = cur.pointee.ifa_next
            let flags = Int32(bitPattern: cur.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard let ip = ipString(addr) else { continue }
            if wifi == nil, String(cString: cur.pointee.ifa_name) == "en0" { wifi = ip }
            guard havePeer, let nm = cur.pointee.ifa_netmask else { continue }
            let mask = UInt32(bigEndian: nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
            let host = UInt32(bigEndian: addr.s_addr)
            if mask != 0, host & mask == peerHost & mask, mask > (best?.mask ?? 0) { best = (ip, mask) }
        }
        return best?.ip ?? wifi
    }

    // MARK: Internals

    /// Open connections (tests).
    var connectionCount: Int { q.sync { conns.count } }
    /// Files open for streaming (tests).
    var openFileCount: Int { openFiles.withLock { $0 } }

    private func accept(_ c: NWConnection) {
        guard listener != nil, conns.count < Self.maxConnections else { c.cancel(); return }
        nextID += 1
        let conn = Conn(id: nextID, nc: c, server: self, idleTimeout: idleTimeout)
        conns[nextID] = conn
        conn.begin()
    }

    private func listenerDied(_ l: NWListener) {
        if listener === l { listener = nil; boundPort = 0 }
        l.cancel()
    }

    fileprivate func forget(_ id: Int) { q.async { self.conns[id] = nil } }

    private final class StartWait: @unchecked Sendable {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<UInt16, NWError>?
        var done = false
        /// Called on the server queue only.
        func finish(_ r: Result<UInt16, NWError>) {
            guard !done else { return }
            done = true
            result = r
            sem.signal()
        }
    }

    private static func ipString(_ addr: in_addr) -> String? {
        var a = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let ok = buf.withUnsafeMutableBufferPointer { inet_ntop(AF_INET, &a, $0.baseAddress, socklen_t(INET_ADDRSTRLEN)) != nil }
        guard ok else { return nil }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    static func hex(_ v: UInt64) -> String {
        let s = String(v, radix: 16, uppercase: true)
        return String(repeating: "0", count: 16 - s.count) + s
    }

    private static let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    static func httpDate(_ t: Int) -> String {
        var tt = time_t(t)
        var g = tm()
        gmtime_r(&tt, &g)
        func two(_ v: Int32) -> String { v < 10 ? "0\(v)" : "\(v)" }
        return "\(days[Int(g.tm_wday)]), \(two(g.tm_mday)) \(months[Int(g.tm_mon)]) \(g.tm_year + 1900) \(two(g.tm_hour)):\(two(g.tm_min)):\(two(g.tm_sec)) GMT"
    }

    // MARK: Request parsing

    struct Request {
        var method = ""
        var target = ""
        var http10 = false
        var close = false
        var keepAlive = false
        var range: String?
        var rangeCount = 0
        var ifRange: String?
        var hosts = 0
        var body = false
    }

    enum Parsed {
        case ok(Request)
        case bad(Int)
    }

    static func parse(_ head: ArraySlice<UInt8>) -> Parsed {
        var req = Request()
        var first = true
        var length: Int64?
        for raw in head.split(separator: 10, omittingEmptySubsequences: false) {
            var line = raw
            if line.last == 13 { line = line.dropLast() }
            if line.isEmpty { continue }
            if line.contains(13) || line.contains(0) { return .bad(400) }
            let s = String(decoding: line, as: UTF8.self)
            if first {
                first = false
                let parts = s.split(separator: " ", omittingEmptySubsequences: false)
                guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty,
                      parts[0].utf8.allSatisfy({ isTokenByte($0) }) else { return .bad(400) }
                req.method = String(parts[0])
                req.target = String(parts[1])
                let v = Array(parts[2].utf8)
                guard v.count == 8, v.starts(with: Array("HTTP/".utf8)), v[6] == UInt8(ascii: "."),
                      (48...57).contains(v[5]), (48...57).contains(v[7]) else { return .bad(400) }
                if v[5] != UInt8(ascii: "1") { return .bad(v[5] > UInt8(ascii: "1") ? 505 : 400) }
                req.http10 = v[7] == UInt8(ascii: "0")
                continue
            }
            guard line.first != 32, line.first != 9, let colon = s.firstIndex(of: ":") else { return .bad(400) }
            let name = s[..<colon]
            guard !name.isEmpty, name.utf8.allSatisfy({ isTokenByte($0) }) else { return .bad(400) }
            let value = s[s.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            switch name.lowercased() {
            case "host":
                req.hosts += 1
            case "connection":
                for t in value.split(separator: ",") {
                    switch t.trimmingCharacters(in: .whitespaces).lowercased() {
                    case "close": req.close = true
                    case "keep-alive": req.keepAlive = true
                    default: break
                    }
                }
            case "range":
                req.rangeCount += 1
                req.range = value
            case "if-range":
                req.ifRange = value
            case "content-length":
                guard !value.isEmpty, value.utf8.count <= 18, value.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int64(value) else { return .bad(400) }
                if let length, length != n { return .bad(400) }
                length = n
                if n > 0 { req.body = true }
            case "transfer-encoding":
                req.body = true
            default:
                break
            }
        }
        if first { return .bad(400) }
        if req.hosts > 1 || (!req.http10 && req.hosts == 0) { return .bad(400) }
        return .ok(req)
    }

    static func isTokenByte(_ b: UInt8) -> Bool {
        switch b {
        case 48...57, 65...90, 97...122: return true
        case UInt8(ascii: "!"), UInt8(ascii: "#"), UInt8(ascii: "$"), UInt8(ascii: "%"), UInt8(ascii: "&"), UInt8(ascii: "'"),
             UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "^"), UInt8(ascii: "_"),
             UInt8(ascii: "`"), UInt8(ascii: "|"), UInt8(ascii: "~"): return true
        default: return false
        }
    }

    /// The lookup key of a request target: origin-form or absolute-form, without query or fragment.
    static func path(of target: String) -> String? {
        var t = Substring(target)
        if !t.hasPrefix("/") {
            guard let r = t.range(of: "://"), !t[..<r.lowerBound].isEmpty, t[..<r.lowerBound].allSatisfy({ $0.isLetter }) else { return nil }
            let rest = t[r.upperBound...]
            t = rest.firstIndex(of: "/").map { rest[$0...] } ?? "/"
        }
        if let cut = t.firstIndex(where: { $0 == "?" || $0 == "#" }) { t = t[..<cut] }
        return String(t)
    }

    enum Span: Equatable {
        case full
        case part(Int64, Int64)
        case unsatisfiable
    }

    /// Evaluates one Range header value against a file size.
    static func span(_ value: String, size: Int64) -> Span {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard v.utf8.count >= 6, v.prefix(6).lowercased() == "bytes=" else { return .full }
        let specs = v.dropFirst(6).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard specs.count == 1 else { return specs.isEmpty ? .unsatisfiable : .full }
        let s = specs[0]
        guard let dash = s.firstIndex(of: "-") else { return .unsatisfiable }
        let a = s[..<dash].trimmingCharacters(in: .whitespaces)
        let b = s[s.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        if a.isEmpty {
            guard let n = number(b), n > 0, size > 0 else { return .unsatisfiable }
            return .part(n >= size ? 0 : size - n, size - 1)
        }
        guard let start = number(a) else { return .unsatisfiable }
        var end = size - 1
        if !b.isEmpty {
            guard let e = number(b), e >= start else { return .unsatisfiable }
            end = min(e, size - 1)
        }
        guard start < size else { return .unsatisfiable }
        return .part(start, end)
    }

    /// Digits only; saturates at Int64.max.
    static func number(_ s: String) -> Int64? {
        guard !s.isEmpty else { return nil }
        var n: Int64 = 0
        for b in s.utf8 {
            guard (48...57).contains(b) else { return nil }
            let (m, o1) = n.multipliedReportingOverflow(by: 10)
            let (r, o2) = m.addingReportingOverflow(Int64(b - 48))
            if o1 || o2 { n = .max } else { n = r }
        }
        return n
    }

    static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 416: return "Range Not Satisfiable"
        case 431: return "Request Header Fields Too Large"
        case 505: return "HTTP Version Not Supported"
        default: return "Internal Server Error"
        }
    }

    // MARK: Connection

    /// One client connection. All state lives on `cq`.
    final class Conn: @unchecked Sendable {
        let id: Int
        let nc: NWConnection
        let cq = DispatchQueue(label: "MediaServer.conn", qos: .userInitiated)
        weak var server: MediaServer?
        let table: OSAllocatedUnfairLock<[String: Entry]>
        let openFiles: OSAllocatedUnfairLock<Int>
        let idleTimeout: Double

        var rx: [UInt8] = []
        var scanned = 0
        var receiving = false
        var peerDone = false
        var inProcess = false
        var busy = false
        var keepAlive = true
        var closing = false
        var closed = false
        var fd: Int32 = -1
        var offset: Int64 = 0
        var remaining: Int64 = 0
        var inflight = 0
        var idle: DispatchWorkItem?

        init(id: Int, nc: NWConnection, server: MediaServer, idleTimeout: Double) {
            self.id = id
            self.nc = nc
            self.server = server
            self.table = server.table
            self.openFiles = server.openFiles
            self.idleTimeout = idleTimeout
        }

        func begin() {
            // Strong capture: the connection lives until `abort` clears the handler.
            nc.stateUpdateHandler = { [self] s in
                switch s {
                case .failed, .cancelled: abort()
                default: break
                }
            }
            nc.start(queue: cq)
            cq.async { [self] in
                armIdle()
                receive()
            }
        }

        /// From any thread.
        func shutdown() { cq.async { [self] in abort() } }

        private func receive() {
            guard !closed, !closing, !receiving, !peerDone, rx.count < MediaServer.rxCap else { return }
            receiving = true
            nc.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
                receiving = false
                guard !closed, !closing else { return }
                if error != nil { abort(); return }
                if let data, !data.isEmpty { rx.append(contentsOf: data) }
                if isComplete { peerDone = true }
                if !busy { process() }
                receive()
            }
        }

        /// Answers every complete request in `rx` until one needs streaming.
        private func process() {
            inProcess = true
            defer { inProcess = false }
            while !closed, !closing, !busy {
                var lead = 0
                while lead < rx.count, rx[lead] == 13 || rx[lead] == 10 { lead += 1 }
                if lead > 0 { rx.removeFirst(lead); scanned = max(0, scanned - lead) }
                guard let end = headerEnd() else {
                    if rx.count > MediaServer.maxHeader { fail(431) } else if peerDone { closeGracefully() }
                    break
                }
                if end > MediaServer.maxHeader + 4 { fail(431); break }
                let head = rx[0..<end]
                idle?.cancel()
                idle = nil
                switch MediaServer.parse(head) {
                case .bad(let code):
                    fail(code)
                case .ok(let req):
                    rx.removeFirst(end)
                    scanned = 0
                    handle(req)
                }
            }
            if !closed, !closing, !busy, idle == nil { armIdle() }
        }

        /// Index just past the blank line that ends the header section.
        private func headerEnd() -> Int? {
            let n = min(rx.count, MediaServer.maxHeader + 4)
            var i = max(scanned, 1)
            while i < n {
                if rx[i] == 10, rx[i - 1] == 10 || (i >= 2 && rx[i - 1] == 13 && rx[i - 2] == 10) { return i + 1 }
                i += 1
            }
            scanned = max(n, 1)
            return nil
        }

        private func handle(_ req: Request) {
            keepAlive = !req.close && (!req.http10 || req.keepAlive) && !req.body
            guard req.method == "GET" || req.method == "HEAD" else {
                respond(405, "Allow: GET, HEAD\r\n")
                return
            }
            guard let path = MediaServer.path(of: req.target) else { fail(400); return }
            guard let entry = table.withLock({ $0[path] }) else { respond(404); return }
            let f = open(entry.path, O_RDONLY | O_CLOEXEC)
            guard f >= 0 else {
                let e = errno
                respond(e == ENOENT || e == ENOTDIR ? 404 : e == EACCES || e == EPERM ? 403 : 500)
                return
            }
            var st = stat()
            guard fstat(f, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
                Darwin.close(f)
                respond(404)
                return
            }
            let size = Int64(st.st_size)
            let sec = Int(st.st_mtimespec.tv_sec)
            let etag = "\"\(String(sec, radix: 16))-\(String(st.st_mtimespec.tv_nsec, radix: 16))-\(String(size, radix: 16))\""
            let modified = MediaServer.httpDate(sec)

            var span = Span.full
            if let r = req.range, req.rangeCount == 1 {
                let honor = req.ifRange.map { $0 == etag || $0 == modified } ?? true
                if honor { span = MediaServer.span(r, size: size) }
            }
            let start: Int64
            let length: Int64
            var h: String
            switch span {
            case .unsatisfiable:
                Darwin.close(f)
                respond(416, "Content-Range: bytes */\(size)\r\nAccept-Ranges: bytes\r\n")
                return
            case .full:
                start = 0
                length = size
                h = "HTTP/1.1 200 OK\r\n"
            case .part(let a, let b):
                start = a
                length = b - a + 1
                h = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(a)-\(b)/\(size)\r\n"
            }
            h += "Date: \(MediaServer.httpDate(time(nil)))\r\nContent-Type: \(entry.mime)\r\nContent-Length: \(length)\r\n"
            h += "Accept-Ranges: bytes\r\nLast-Modified: \(modified)\r\nETag: \(etag)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
            send(h)
            if req.method == "HEAD" || length == 0 {
                Darwin.close(f)
                if !keepAlive { closeGracefully() }
                return
            }
            fd = f
            openFiles.withLock { $0 += 1 }
            offset = start
            remaining = length
            busy = true
            pump()
        }

        /// Reads and queues chunks while fewer than `window` sends are pending.
        private func pump() {
            while !closed, remaining > 0, inflight < MediaServer.window {
                let n = Int(min(Int64(MediaServer.chunk), remaining))
                guard let buf = malloc(n) else { abort(); return }
                var got = 0
                while got < n {
                    let r = pread(fd, buf + got, n - got, off_t(offset + Int64(got)))
                    if r > 0 { got += r } else if r < 0 && errno == EINTR { continue } else { break }
                }
                if got == 0 {
                    // The file shrank or failed: the promised Content-Length cannot be met.
                    free(buf)
                    abort()
                    return
                }
                offset += Int64(got)
                remaining -= Int64(got)
                inflight += 1
                let data = DispatchData(bytesNoCopy: UnsafeRawBufferPointer(start: buf, count: got), deallocator: .free)
                nc.send(content: data, completion: .contentProcessed { [self] error in
                    inflight -= 1
                    guard !closed else { return }
                    if error != nil { abort(); return }
                    pump()
                })
                if remaining == 0 { endBody() }
            }
        }

        /// All body bytes are queued. Releases the file and moves to the next request.
        private func endBody() {
            closeFile()
            busy = false
            if !keepAlive { closeGracefully(); return }
            if !inProcess {
                process()
                receive()
            }
        }

        private func send(_ s: String) {
            nc.send(content: Data(s.utf8), completion: .contentProcessed { [self] error in
                if error != nil, !closed { abort() }
            })
        }

        private func respond(_ code: Int, _ extra: String = "") {
            send("HTTP/1.1 \(code) \(MediaServer.reason(code))\r\nDate: \(MediaServer.httpDate(time(nil)))\r\nContent-Length: 0\r\n\(extra)Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n")
            if !keepAlive { closeGracefully() }
        }

        private func fail(_ code: Int) {
            keepAlive = false
            respond(code)
        }

        /// Sends FIN after everything queued, then cancels.
        private func closeGracefully() {
            guard !closed, !closing else { return }
            closing = true
            closeFile()
            idle?.cancel()
            idle = nil
            nc.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] _ in abort() })
            cq.asyncAfter(deadline: .now() + 10) { [weak self] in self?.abort(force: true) }
        }

        private func armIdle() {
            idle?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.closed, !self.closing, !self.busy else { return }
                self.closeGracefully()
            }
            idle = work
            cq.asyncAfter(deadline: .now() + idleTimeout, execute: work)
        }

        private func closeFile() {
            guard fd >= 0 else { return }
            Darwin.close(fd)
            fd = -1
            remaining = 0
            openFiles.withLock { $0 -= 1 }
        }

        private func abort(force: Bool = false) {
            guard !closed else { return }
            closed = true
            closeFile()
            busy = false
            idle?.cancel()
            idle = nil
            rx = []
            nc.stateUpdateHandler = nil
            if force { nc.forceCancel() } else { nc.cancel() }
            server?.forget(id)
        }
    }
}
