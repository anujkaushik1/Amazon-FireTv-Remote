@testable import FireTVKit
import Foundation
import Network
import Testing

/// A fake Fire Remote Receiver on 127.0.0.1: sends `hello` (unless `silent`), records each line it gets,
/// and answers a line that matches a key in `replies` with its chunks (one write each, 20 ms apart).
private final class FakeReceiver: @unchecked Sendable {
    private let q = DispatchQueue(label: "fake-receiver")
    private let listener: NWListener
    private var conns: [NWConnection] = []
    private var buffer: [UInt8] = []
    private var _lines: [String] = []
    let silent: Bool
    let replies: [String: [[UInt8]]]

    init(silent: Bool = false, replies: [String: [[UInt8]]] = [:]) throws {
        self.silent = silent
        self.replies = replies
        listener = try NWListener(using: .tcp, on: .any)
    }

    var lines: [String] { q.sync { _lines } }

    func start() async -> UInt16 {
        await withCheckedContinuation { (c: CheckedContinuation<UInt16, Never>) in
            listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            listener.stateUpdateHandler = { [listener] s in
                if case .ready = s { c.resume(returning: listener.port!.rawValue) }
            }
            listener.start(queue: q)
        }
    }

    func stop() {
        listener.cancel()
        q.sync { for c in conns { c.cancel() } }
    }

    func send(_ s: String) { q.async { for c in self.conns { c.send(content: Data(s.utf8), completion: .idempotent) } } }

    private func accept(_ c: NWConnection) {
        conns.append(c)
        c.start(queue: q)
        if !silent { c.send(content: Data(#"{"ev":"hello","v":1,"app":"1.0","model":"AFTKA"}"#.utf8 + [10]), completion: .idempotent) }
        read(c)
    }

    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data {
                self.buffer.append(contentsOf: data)
                while let nl = self.buffer.firstIndex(of: 10) {
                    let line = String(decoding: self.buffer[..<nl], as: UTF8.self)
                    self.buffer.removeFirst(nl + 1)
                    self._lines.append(line)
                    for (key, chunks) in self.replies where line.contains(key) {
                        for (i, chunk) in chunks.enumerated() {
                            self.q.asyncAfter(deadline: .now() + .milliseconds(20 * i)) { c.send(content: Data(chunk), completion: .idempotent) }
                        }
                    }
                }
            }
            if done || error != nil { return }
            self.read(c)
        }
    }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [ReceiverEvent] = []
    func add(_ e: ReceiverEvent) { lock.lock(); list.append(e); lock.unlock() }
    var all: [ReceiverEvent] { lock.lock(); defer { lock.unlock() }; return list }
    var statuses: [ReceiverStatus] { all.compactMap { if case .status(let s) = $0 { s } else { nil } } }
}

/// Nil on success, else the error.
private func connect(_ p: ReceiverPlayer, timeout: Double = 1) async -> FireTVError? {
    await withCheckedContinuation { c in
        p.connect(timeout: timeout) { r in
            if case .failure(let e) = r { c.resume(returning: e) } else { c.resume(returning: nil) }
        }
    }
}

private func waitUntil(_ seconds: Double = 2, _ ok: () -> Bool) async {
    let end = ContinuousClock.now + .seconds(seconds)
    while !ok(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(10)) }
}

@Suite struct ReceiverLineTests {
    @Test func loadLineRoundTrips() throws {
        let title = "A \"quoted\"\\ title\nwith\ttabs \u{1} \u{2028} é 🎬"
        let line = ReceiverPlayer.loadLine(id: 7, url: "http://192.168.1.8:5000/m/ab.mp4", kind: "video", mimeType: "video/mp4",
                                           title: title, position: 1500, autoPlay: true)
        let bytes = [UInt8](line)
        #expect(bytes.last == 10)
        #expect(bytes.dropLast().contains(10) == false)  // one line, whatever the title holds
        let o = try #require(try JSONSerialization.jsonObject(with: Data(bytes.dropLast())) as? [String: Any])
        #expect(o["op"] as? String == "load")
        #expect(o["id"] as? Int == 7)
        #expect(o["url"] as? String == "http://192.168.1.8:5000/m/ab.mp4")
        #expect(o["kind"] as? String == "video")
        #expect(o["mime"] as? String == "video/mp4")
        #expect(o["title"] as? String == title)
        #expect(o["pos"] as? Int == 1500)
        #expect(o["autoplay"] as? Bool == true)
    }

    @Test func events() {
        func ev(_ s: String) -> ReceiverEvent? { ReceiverPlayer.event(ArraySlice(Array(s.utf8))) }
        #expect(ev(#"{"ev":"status","id":3,"state":"playing","pos":1200,"dur":60000,"x":[1]}"#) ==
            .status(ReceiverStatus(id: 3, state: .playing, position: 1200, duration: 60000)))
        #expect(ev(#"{"ev":"status","state":"error","err":"404"}"#) == .status(ReceiverStatus(id: 0, state: .error, position: 0, duration: 0, error: "404")))
        #expect(ev(#"{"ev":"hello","v":1,"app":"1.0","model":"AFTKA"}"#) == .hello(app: "1.0", model: "AFTKA"))
        #expect(ev(#"{"ev":"status","state":"flying"}"#) == nil)
        #expect(ev(#"{"ev":"later"}"#) == nil)
        #expect(ev(#"{"ev":"status","id":true,"state":"paused","pos":-5,"dur":1e300}"#) == .status(ReceiverStatus(id: 0, state: .paused, position: 0, duration: 0)))
        #expect(ev("not json") == nil)
        #expect(ev("[]") == nil)
    }
}

@Suite struct ReceiverPlayerTests {
    @Test func commandsBeforeHelloGoOutInOrder() async throws {
        let fake = try FakeReceiver()
        let port = await fake.start()
        defer { fake.stop() }
        let events = Events()
        let p = ReceiverPlayer(host: "127.0.0.1", port: port) { events.add($0) }
        p.load(id: 1, url: "http://h/a.mp4", kind: "video", mimeType: "video/mp4", title: "A")
        p.pause()
        p.seek(by: -10_000)
        p.seek(to: 5000)
        #expect(await connect(p) == nil)
        await waitUntil { fake.lines.count >= 4 }
        let lines = fake.lines
        #expect(lines.count == 4)
        #expect(lines.first?.hasPrefix(#"{"op":"load","id":1,"#) == true)
        #expect(Array(lines.dropFirst()) == [#"{"op":"pause"}"#, #"{"op":"seek","by":-10000}"#, #"{"op":"seek","ms":5000}"#])
        #expect(events.all.first == .hello(app: "1.0", model: "AFTKA"))
        // A second connect on a ready player succeeds at once.
        #expect(await connect(p) == nil)
    }

    @Test func statusSplitAcrossWritesAndJunkLines() async throws {
        let status = Array(#"{"ev":"status","id":9,"state":"playing","pos":100,"dur":2000}"#.utf8) + [10]
        let fake = try FakeReceiver(replies: [#""op":"status""#: [
            Array(status.prefix(10)),
            Array(status.dropFirst(10)) + Array("garbage\n{\"ev\":\"other\"}\n".utf8) + status,
        ]])
        let port = await fake.start()
        defer { fake.stop() }
        let events = Events()
        let p = ReceiverPlayer(host: "127.0.0.1", port: port) { events.add($0) }
        #expect(await connect(p) == nil)
        p.requestStatus()
        await waitUntil { events.statuses.count >= 2 }
        let one = ReceiverStatus(id: 9, state: .playing, position: 100, duration: 2000)
        #expect(events.statuses == [one, one])
    }

    @Test func refusedPortFailsFast() async throws {
        // A port that was just free: nothing listens there now.
        let fake = try FakeReceiver()
        let port = await fake.start()
        fake.stop()
        try await Task.sleep(for: .milliseconds(50))
        let p = ReceiverPlayer(host: "127.0.0.1", port: port) { _ in }
        let t0 = ContinuousClock.now
        #expect(await connect(p, timeout: 2) == .unreachable)
        #expect(ContinuousClock.now - t0 < .milliseconds(500))
    }

    @Test func peerWithoutHelloTimesOut() async throws {
        let fake = try FakeReceiver(silent: true)
        let port = await fake.start()
        defer { fake.stop() }
        let p = ReceiverPlayer(host: "127.0.0.1", port: port) { _ in }
        let t0 = ContinuousClock.now
        #expect(await connect(p, timeout: 0.3) == .timeout)
        #expect(ContinuousClock.now - t0 < .milliseconds(900))
    }

    @Test func oversizedLineClosesAndNextCommandReconnects() async throws {
        let fake = try FakeReceiver()
        let port = await fake.start()
        defer { fake.stop() }
        let events = Events()
        let p = ReceiverPlayer(host: "127.0.0.1", port: port) { events.add($0) }
        #expect(await connect(p) == nil)
        fake.send(String(repeating: "x", count: ReceiverPlayer.maxLine + 10))
        await waitUntil { events.all.contains(.closed) }
        #expect(events.all.contains(.closed))
        p.play()
        await waitUntil { fake.lines.contains(#"{"op":"play"}"#) }
        #expect(fake.lines.contains(#"{"op":"play"}"#))
    }
}
