@testable import FireTVKit
import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#endif

// MARK: Helpers

private func pattern(_ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: i ^ (i >> 8) &* 7 ^ (i >> 16) &* 13) }

private func tempURL(_ ext: String = "mp4") -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("mediaserver-\(UUID().uuidString).\(ext)")
}

/// A file of `count` known bytes, also returned in memory.
private func makeFile(_ count: Int) throws -> (URL, [UInt8]) {
    var bytes = [UInt8](repeating: 0, count: count)
    for i in 0..<count { bytes[i] = pattern(i) }
    let url = tempURL()
    try Data(bytes).write(to: url)
    return (url, bytes)
}

/// A large file made of a repeated block whose size is not a power of two. Byte `o` is `block[o % block.count]`.
private func makeBigFile(_ count: Int) throws -> (URL, [UInt8]) {
    let block = (0..<1_000_003).map(pattern)
    let url = tempURL()
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let h = try FileHandle(forWritingTo: url)
    let d = Data(block)
    var left = count
    while left > 0 {
        let n = min(left, d.count)
        try h.write(contentsOf: n == d.count ? d : d.prefix(n))
        left -= n
    }
    try h.close()
    return (url, block)
}

private func matches(_ p: UnsafeRawBufferPointer, at fileOffset: Int, block: [UInt8]) -> Bool {
    block.withUnsafeBytes { bp in
        var i = 0
        while i < p.count {
            let bo = (fileOffset + i) % block.count
            let n = min(p.count - i, block.count - bo)
            if memcmp(p.baseAddress! + i, bp.baseAddress! + bo, n) != 0 { return false }
            i += n
        }
        return true
    }
}

/// Compares without handing big arrays to #expect (its diff is quadratic). Returns a short description on mismatch.
private func same(_ a: [UInt8], _ b: ArraySlice<UInt8>) -> String {
    if a.count != b.count { return "count \(a.count) != \(b.count)" }
    for (i, (x, y)) in zip(a, b).enumerated() where x != y { return "first mismatch at \(i): \(x) != \(y)" }
    return "ok"
}

private func eventually(_ timeout: Double = 3, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        usleep(5_000)
    }
    return cond()
}

private func req(_ path: String, _ extra: String = "", method: String = "GET") -> String {
    "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\(extra)\r\n"
}

struct HTTPReply {
    var status = 0
    var headers: [String: String] = [:]
    var body: [UInt8] = []
    subscript(_ name: String) -> String? { headers[name.lowercased()] }
}

/// A blocking BSD-socket HTTP client, so tests control exact bytes, pipelining and resets.
final class RawClient {
    private(set) var fd: Int32
    var buf: [UInt8] = []

    init(port: UInt16, timeout: Int = 10, rcvbuf: Int32? = nil) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        if var size = rcvbuf { setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size)) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let fd = fd
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else { Darwin.close(fd); throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    deinit { close() }

    func close(reset: Bool = false) {
        guard fd >= 0 else { return }
        if reset {
            var l = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, socklen_t(MemoryLayout<linger>.size))
        }
        Darwin.close(fd)
        fd = -1
    }

    func send(_ s: String) { send(Array(s.utf8)) }

    func send(_ b: [UInt8]) {
        b.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let n = Darwin.send(fd, p.baseAddress! + off, p.count - off, 0)
                if n <= 0 { return }
                off += n
            }
        }
    }

    /// Reads more bytes into `buf`. False on EOF, error or timeout.
    @discardableResult
    func fill() -> Bool {
        var tmp = [UInt8](repeating: 0, count: 65_536)
        let n = recv(fd, &tmp, tmp.count, 0)
        if n <= 0 { return false }
        buf.append(contentsOf: tmp[0..<n])
        return true
    }

    /// True when the server closed the connection (EOF or reset) within the receive timeout.
    func peerClosed() -> Bool {
        var tmp = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = recv(fd, &tmp, tmp.count, 0)
            if n == 0 { return true }
            if n < 0 { return errno == ECONNRESET }
        }
    }

    private func headerEnd() -> Int? {
        guard buf.count >= 4 else { return nil }
        for i in 0...(buf.count - 4) where buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10 { return i }
        return nil
    }

    func head() -> HTTPReply? {
        var end = headerEnd()
        while end == nil {
            guard fill() else { return nil }
            end = headerEnd()
        }
        let text = String(decoding: buf[0..<end!], as: UTF8.self)
        buf.removeFirst(end! + 4)
        var lines = text.components(separatedBy: "\r\n")
        let status = lines.removeFirst().split(separator: " ")
        var r = HTTPReply()
        r.status = status.count > 1 ? Int(status[1]) ?? 0 : 0
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            r.headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        return r
    }

    /// One response. `noBody`: a reply to HEAD.
    func reply(noBody: Bool = false) -> HTTPReply? {
        guard var r = head() else { return nil }
        let len = noBody ? 0 : Int(r["content-length"] ?? "0") ?? 0
        while buf.count < len { guard fill() else { return nil } }
        r.body = Array(buf[0..<len])
        buf.removeFirst(len)
        return r
    }

    /// Reads `count` body bytes in big pieces without keeping them; `check` sees each piece and its offset.
    func drain(_ count: Int, check: (UnsafeRawBufferPointer, Int) -> Bool = { _, _ in true }) -> Bool {
        var got = 0
        if !buf.isEmpty {
            let n = min(buf.count, count)
            let ok = buf.withUnsafeBytes { check(UnsafeRawBufferPointer(rebasing: $0[0..<n]), 0) }
            guard ok else { return false }
            buf.removeFirst(n)
            got = n
        }
        let size = 1 << 20
        let tmp = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { tmp.deallocate() }
        while got < count {
            let n = recv(fd, tmp, min(size, count - got), 0)
            if n <= 0 { return false }
            guard check(UnsafeRawBufferPointer(start: tmp, count: n), got) else { return false }
            got += n
        }
        return true
    }
}

// MARK: Tests

@Suite(.serialized) struct MediaServerTests {
    static let size = 3 * 1024 * 1024

    @Test func fullGetHeadersAndHead() throws {
        let (url, bytes) = try makeFile(Self.size)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        #expect(port != 0)
        #expect(try s.start() == port)
        let path = s.publish(file: url, mimeType: "video/mp4")
        #expect(path.hasPrefix("/m/") && path.hasSuffix(".mp4") && path.count == 3 + 32 + 4)

        let c = try RawClient(port: port)
        c.send(req(path))
        let r = try #require(c.reply())
        #expect(r.status == 200)
        #expect(r["Content-Length"] == "\(Self.size)")
        #expect(r["Content-Type"] == "video/mp4")
        #expect(r["Accept-Ranges"] == "bytes")
        #expect(r["Connection"] == "keep-alive")
        #expect(r["Content-Range"] == nil)
        #expect(r["ETag"]?.hasPrefix("\"") == true)
        #expect(r["Last-Modified"]?.hasSuffix(" GMT") == true)
        #expect(r["Date"] != nil)
        #expect(same(r.body, bytes[...]) == "ok")

        // HEAD sends headers only; the next reply on the same socket proves no body bytes followed.
        c.send(req(path, method: "HEAD"))
        let h = try #require(c.reply(noBody: true))
        #expect(h.status == 200)
        #expect(h["Content-Length"] == "\(Self.size)")
        #expect(h["ETag"] == r["ETag"])
        c.send(req(path, "Range: bytes=0-0\r\n"))
        let one = try #require(c.reply())
        #expect(one.status == 206)
        #expect(one.body == [bytes[0]])

        // HEAD with a range reports the partial length.
        c.send(req(path, "Range: bytes=10-19\r\n", method: "HEAD"))
        let hr = try #require(c.reply(noBody: true))
        #expect(hr.status == 206 && hr["Content-Length"] == "10" && hr["Content-Range"] == "bytes 10-19/\(Self.size)")
        c.send(req(path, "Range: bytes=1-1\r\n"))
        #expect(c.reply()?.body == [bytes[1]])
    }

    @Test func byteRanges() throws {
        let (url, bytes) = try makeFile(Self.size)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        let path = s.publish(file: url, mimeType: "video/mp4")
        let c = try RawClient(port: port)
        let n = Self.size
        let cases: [(String, Int, Int)] = [
            ("bytes=0-0", 0, 0),
            ("bytes=100-199", 100, 199),
            ("bytes=-500", n - 500, n - 1),
            ("bytes=1000-", 1000, n - 1),
            ("bytes=\(n - 8)-99999999999", n - 8, n - 1),
            ("bytes=-99999999999999999999999", 0, n - 1),
            ("BYTES=5-9 ", 5, 9),
            ("bytes=7-7,", 7, 7),
        ]
        for (header, a, b) in cases {
            c.send(req(path, "Range: \(header)\r\n"))
            let r = try #require(c.reply(), "\(header)")
            #expect(r.status == 206, "\(header)")
            #expect(r["Content-Range"] == "bytes \(a)-\(b)/\(n)", "\(header)")
            #expect(r["Content-Length"] == "\(b - a + 1)", "\(header)")
            #expect(r["Accept-Ranges"] == "bytes")
            #expect(r["Connection"] == "keep-alive")
            #expect(same(r.body, bytes[a...b]) == "ok", "\(header)")
        }
    }

    @Test func unsatisfiableIgnoredAndIfRange() throws {
        let (url, _) = try makeFile(Self.size)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        let path = s.publish(file: url, mimeType: "video/mp4")
        let c = try RawClient(port: port)
        for header in ["bytes=\(Self.size)-", "bytes=\(Self.size + 5)-\(Self.size + 9)", "bytes=5-2", "bytes=-0", "bytes=abc", "bytes=", "bytes=1-x"] {
            c.send(req(path, "Range: \(header)\r\n"))
            let r = try #require(c.reply(), "\(header)")
            #expect(r.status == 416, "\(header)")
            #expect(r["Content-Range"] == "bytes */\(Self.size)", "\(header)")
            #expect(r.body.isEmpty)
            #expect(r["Connection"] == "keep-alive")
        }
        // Several ranges and unknown units are ignored: full 200.
        for header in ["bytes=0-1,5-6", "items=0-1"] {
            c.send(req(path, "Range: \(header)\r\n", method: "HEAD"))
            let r = try #require(c.reply(noBody: true))
            #expect(r.status == 200, "\(header)")
            #expect(r["Content-Length"] == "\(Self.size)")
        }
        c.send(req(path, method: "HEAD"))
        let etag = try #require(c.reply(noBody: true)?["ETag"])
        c.send(req(path, "Range: bytes=0-9\r\nIf-Range: \(etag)\r\n", method: "HEAD"))
        #expect(c.reply(noBody: true)?.status == 206)
        c.send(req(path, "Range: bytes=0-9\r\nIf-Range: \"other\"\r\n", method: "HEAD"))
        #expect(c.reply(noBody: true)?.status == 200)
        c.send(req(path, "Range: bytes=0-9\r\nIf-Range: W/\(etag)\r\n", method: "HEAD"))
        #expect(c.reply(noBody: true)?.status == 200)
    }

    @Test func errorsAndLookup() throws {
        let (url, _) = try makeFile(1000)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        let path = s.publish(file: url, mimeType: "video/mp4")

        let c = try RawClient(port: port)
        for p in ["/m/NOPE.mp4", "/", path + "x", "/m/../" + url.lastPathComponent, url.path] {
            c.send(req(p))
            #expect(c.reply()?.status == 404, "\(p)")
        }
        c.send(req(path, "Content-Length: 0\r\n", method: "OPTIONS"))
        let r405 = try #require(c.reply())
        #expect(r405.status == 405 && r405["Allow"] == "GET, HEAD")
        // Query strings and absolute-form targets resolve to the same file; the connection is still usable.
        c.send(req(path + "?t=1"))
        #expect(c.reply()?.body.count == 1000)
        c.send(req("http://127.0.0.1:\(port)" + path))
        #expect(c.reply()?.status == 200)

        // Malformed requests: 400 and close.
        for bad in ["HELLO\r\n\r\n", "GET /x HTTP/1.1\r\n\r\n", "GET /x HTTP/1.1\r\nHost: a\r\n bad fold\r\n\r\n",
                    "GET /x HTTP/1.1\r\nHost: a\r\nBad Name: v\r\n\r\n", "GET  /x HTTP/1.1\r\nHost: a\r\n\r\n",
                    "GET /x HTTP/1.1\r\nHost: a\r\nContent-Length: -1\r\n\r\n"] {
            let b = try RawClient(port: port)
            b.send(bad)
            let r = try #require(b.reply(), "\(bad)")
            #expect(r.status == 400, "\(bad)")
            #expect(r["Connection"] == "close")
            #expect(b.peerClosed(), "\(bad)")
        }
        let v2 = try RawClient(port: port)
        v2.send("GET \(path) HTTP/2.0\r\nHost: a\r\n\r\n")
        #expect(v2.reply()?.status == 505)

        // Header section over 16 KiB: 431 and close.
        let big = try RawClient(port: port)
        big.send("GET \(path) HTTP/1.1\r\nHost: a\r\nX-Big: " + String(repeating: "a", count: 17 * 1024) + "\r\n\r\n")
        let r431 = try #require(big.reply())
        #expect(r431.status == 431)
        #expect(big.peerClosed())

        // Connection: close and HTTP/1.0 close after the response.
        let cl = try RawClient(port: port)
        cl.send(req(path, "Connection: close\r\n"))
        let rc = try #require(cl.reply())
        #expect(rc.status == 200 && rc["Connection"] == "close" && rc.body.count == 1000)
        #expect(cl.peerClosed())
        let old = try RawClient(port: port)
        old.send("GET \(path) HTTP/1.0\r\n\r\n")
        #expect(old.reply()?["Connection"] == "close")
        #expect(old.peerClosed())
        let oldKA = try RawClient(port: port)
        oldKA.send("GET \(path) HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
        #expect(oldKA.reply()?["Connection"] == "keep-alive")
        oldKA.send("HEAD \(path) HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
        #expect(oldKA.reply(noBody: true)?.status == 200)
    }

    @Test func pipelinedAndPartialRequests() throws {
        let (url, bytes) = try makeFile(Self.size)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        let path = s.publish(file: url, mimeType: "video/mp4")

        let c = try RawClient(port: port)
        c.send(req(path, "Range: bytes=0-9\r\n") + req("/m/missing.mp4") + req(path, method: "HEAD") + "\r\n" + req(path, "Range: bytes=100-199\r\n") + req(path))
        let r1 = try #require(c.reply())
        #expect(r1.status == 206 && same(r1.body, bytes[0...9]) == "ok")
        #expect(c.reply()?.status == 404)
        #expect(c.reply(noBody: true)?.status == 200)
        let r4 = try #require(c.reply())
        #expect(r4.status == 206 && same(r4.body, bytes[100...199]) == "ok")
        let r5 = try #require(c.reply())
        #expect(r5.status == 200)
        #expect(same(r5.body, bytes[...]) == "ok")

        // A request that arrives a few bytes at a time.
        let raw = Array(req(path, "Range: bytes=500-599\r\n").utf8)
        var i = 0
        while i < raw.count {
            c.send(Array(raw[i..<min(i + 7, raw.count)]))
            usleep(2_000)
            i += 7
        }
        let rp = try #require(c.reply())
        #expect(rp.status == 206 && same(rp.body, bytes[500...599]) == "ok")
    }

    @Test func concurrentConnections() throws {
        let (url, bytes) = try makeFile(Self.size)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        let path = s.publish(file: url, mimeType: "video/mp4")
        let ok = OSAllocatedUnfairLockBox()
        DispatchQueue.concurrentPerform(iterations: 6) { k in
            guard let c = try? RawClient(port: port) else { return }
            let a = k * 500_000
            let b = a + 499_999
            c.send(req(path, "Range: bytes=\(a)-\(b)\r\n"))
            if let r = c.reply(), r.status == 206, same(r.body, bytes[a...b]) == "ok" { ok.add() }
        }
        #expect(ok.value == 6)
    }

    @Test func clientDisconnectMidStream() throws {
        let (url, block) = try makeBigFile(32 << 20)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        let path = s.publish(file: url, mimeType: "video/mp4")

        for reset in [false, true] {
            let a = try RawClient(port: port, rcvbuf: 64 * 1024)
            a.send(req(path))
            let h = try #require(a.head())
            #expect(h.status == 200)
            #expect(a.drain(256 * 1024) { matches($0, at: $1, block: block) })
            #expect(s.openFileCount == 1)
            let t0 = Date()
            a.close(reset: reset)
            #expect(eventually { s.openFileCount == 0 && s.connectionCount == 0 })
            print("MediaServer: file closed \(Int(Date().timeIntervalSince(t0) * 1000)) ms after client \(reset ? "reset" : "close")")
        }

        // The server keeps serving.
        let b = try RawClient(port: port)
        b.send(req(path, "Range: bytes=5000000-5000099\r\n"))
        let r = try #require(b.reply())
        #expect(r.status == 206)
        #expect(r.body.withUnsafeBytes { matches($0, at: 5_000_000, block: block) })
    }

    @Test func unpublish() throws {
        let (url, block) = try makeBigFile(32 << 20)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        let path = s.publish(file: url, mimeType: "video/mp4")
        let other = s.publish(file: url, mimeType: "video/mp4")
        #expect(path != other)

        // Unpublished while streaming: that response completes; later requests get 404.
        let c = try RawClient(port: port)
        c.send(req(path))
        #expect(c.head()?.status == 200)
        #expect(c.drain(1 << 20) { matches($0, at: $1, block: block) })
        s.unpublish(path: path)
        #expect(c.drain((32 << 20) - (1 << 20)) { matches($0, at: $1 + (1 << 20), block: block) })
        c.send(req(path, method: "HEAD"))
        #expect(c.reply(noBody: true)?.status == 404)
        c.send(req(other, method: "HEAD"))
        #expect(c.reply(noBody: true)?.status == 200)
        s.unpublishAll()
        c.send(req(other, method: "HEAD"))
        #expect(c.reply(noBody: true)?.status == 404)
        #expect(eventually { s.openFileCount == 0 })

        // A published file that no longer exists: 404.
        let gone = tempURL()
        let gp = s.publish(file: gone, mimeType: "video/mp4")
        c.send(req(gp))
        #expect(c.reply()?.status == 404)
    }

    @Test func idleTimeoutAndStop() throws {
        let (url, _) = try makeBigFile(8 << 20)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        s.idleTimeout = 0.3
        let port = try s.start()
        let path = s.publish(file: url, mimeType: "video/mp4")

        let idle = try RawClient(port: port)
        idle.send(req(path, "Range: bytes=0-0\r\n"))
        #expect(idle.reply()?.status == 206)
        let t0 = Date()
        #expect(idle.peerClosed())
        #expect(Date().timeIntervalSince(t0) < 3)

        // stop() closes streaming connections and their files; start() works again afterwards.
        let c = try RawClient(port: port, rcvbuf: 64 * 1024)
        c.send(req(path))
        #expect(c.head()?.status == 200)
        #expect(eventually { s.openFileCount == 1 })
        s.stop()
        #expect(c.peerClosed())
        #expect(eventually { s.openFileCount == 0 && s.connectionCount == 0 })
        let again = try s.start()
        defer { s.stop() }
        let d = try RawClient(port: again)
        d.send(req(path, "Range: bytes=0-0\r\n", method: "HEAD"))
        #expect(d.reply(noBody: true)?.status == 206)
    }

    @Test func rangeParser() {
        let n: Int64 = 1000
        #expect(MediaServer.span("bytes=0-0", size: n) == .part(0, 0))
        #expect(MediaServer.span("bytes=-1", size: n) == .part(999, 999))
        #expect(MediaServer.span("bytes=999-", size: n) == .part(999, 999))
        #expect(MediaServer.span("bytes=1000-", size: n) == .unsatisfiable)
        #expect(MediaServer.span("bytes=0-0", size: 0) == .unsatisfiable)
        #expect(MediaServer.span("bytes=-5", size: 0) == .unsatisfiable)
        #expect(MediaServer.span("bytes=+1-2", size: n) == .unsatisfiable)
        #expect(MediaServer.span("bytes=0-1, 4-5", size: n) == .full)
        #expect(MediaServer.span("pages=0-1", size: n) == .full)
        #expect(MediaServer.span("bytes=99999999999999999999-", size: n) == .unsatisfiable)
    }

    @Test func localAddress() {
        // Loopback is never chosen.
        let any = MediaServer.localIPv4(reaching: "127.0.0.1")
        #expect(any != "127.0.0.1")
        if let ip = any {
            var a = in_addr()
            #expect(inet_pton(AF_INET, ip, &a) == 1)
            // A peer on the same subnet as that address selects an address on that subnet.
            #expect(MediaServer.localIPv4(reaching: ip) != nil)
        }
        #expect(MediaServer.localIPv4(reaching: "not an ip") == MediaServer.localIPv4(reaching: "::1"))
    }

    @Test func loopbackThroughput() throws {
        let total = 50 << 20
        let (url, block) = try makeBigFile(total)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = MediaServer()
        let port = try s.start()
        defer { s.stop() }
        let path = s.publish(file: url, mimeType: "video/mp4")

        // Warm the page cache once so the numbers measure the server, not the disk.
        let warm = try RawClient(port: port)
        warm.send(req(path))
        _ = warm.head()
        #expect(warm.drain(total))

        let c = try RawClient(port: port)
        var t0 = Date()
        c.send(req(path))
        #expect(c.head()?.status == 200)
        #expect(c.drain(total) { matches($0, at: $1, block: block) })
        var secs = Date().timeIntervalSince(t0)
        print(String(format: "MediaServer: 1 connection, 50 MiB GET in %.0f ms = %.0f MB/s (content verified)", secs * 1000, Double(total) / secs / 1e6))

        // Seek: time to the first body byte of a new range on the warm keep-alive connection.
        t0 = Date()
        c.send(req(path, "Range: bytes=40000000-\r\n"))
        #expect(c.head()?.status == 206)
        while c.buf.isEmpty { c.fill() }
        let ttfb = Date().timeIntervalSince(t0)
        #expect(c.drain(total - 40_000_000) { matches($0, at: $1 + 40_000_000, block: block) })
        print(String(format: "MediaServer: seek time to first byte %.2f ms", ttfb * 1000))

        // Four parallel range requests, like a player that opens several connections.
        let quarter = total / 4
        let ok = OSAllocatedUnfairLockBox()
        t0 = Date()
        DispatchQueue.concurrentPerform(iterations: 4) { k in
            guard let p = try? RawClient(port: port) else { return }
            let a = k * quarter
            p.send(req(path, "Range: bytes=\(a)-\(a + quarter - 1)\r\n"))
            guard p.head()?.status == 206 else { return }
            if p.drain(quarter, check: { matches($0, at: $1 + a, block: block) }) { ok.add() }
        }
        secs = Date().timeIntervalSince(t0)
        #expect(ok.value == 4)
        print(String(format: "MediaServer: 4 connections, 50 MiB in %.0f ms = %.0f MB/s aggregate", secs * 1000, Double(total) / secs / 1e6))
        #expect(eventually { s.openFileCount == 0 })
    }
}

/// A thread-safe counter for concurrentPerform.
final class OSAllocatedUnfairLockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
