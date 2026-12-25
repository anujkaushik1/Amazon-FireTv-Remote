@testable import FireTVKit
import Foundation
import Network
import Testing

private func be32(_ n: Int) -> [UInt8] { [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)] }
private func be64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v >> (56 - 8 * UInt64($0))) } }
private func str(_ s: String) -> [UInt8] { be32(s.utf8.count) + Array(s.utf8) }

/// A message from the TV: strict header, sequence ID 0, then `body`.
private func message(_ name: String, type: UInt8 = 2, _ body: [UInt8]) -> [UInt8] {
    [0x80, 0x01, 0x00, type] + str(name) + [0, 0, 0, 0] + body
}

private let statusBody: [UInt8] =
    [0x0C, 0, 0]                                        // field 0: SimplePlayerStatus
    + [0x08, 0, 1] + be32(3)                            // state PLAYING
    + [0x0F, 0, 9, 0x0B] + be32(2) + str("a") + str("") // unknown list<string>
    + [0x08, 0, 2] + be32(1)                            // condition
    + [0x0D, 0, 8, 0x08, 0x0C] + be32(1) + be32(7) + [0x0A, 0, 1] + be64(9) + [0]  // unknown map<i32, struct>
    + [0x02, 0, 3, 1]                                   // mute
    + [0x04, 0, 4] + be64(0.5.bitPattern)               // volume
    + [0]                                               // end of status
    + [0]                                               // end of result

@Suite struct CastEncodingTests {
    @Test func setMediaSourceBytes() throws {
        let meta = CastPlayer.metadata(mimeType: "video/mp4", title: "A \"B\"\n")
        #expect(String(decoding: meta, as: UTF8.self) == #"{"type":"video/mp4","title":"A \"B\"\n","description":"A \"B\"\n"}"#)
        let info = CastPlayer.info(deviceUUID: "U-1", osVersion: "17.4")
        #expect(String(decoding: info, as: UTF8.self) ==
            #"{"Manufacturer":"Apple","DeviceModel":"iPhone","PackageName":"com.anujkaushik1.FireRemote","OSVersion":"17.4","FlingSDKVersion":"iOS-1.3.4","Uuid":"U-1"}"#)
        let url = "http://10.0.0.5:1010/download?path=images/img1.jpeg"
        let got = [UInt8](try #require(Thrift.setMediaSource(url: url, metadata: meta, autoPlay: true, info: info)))
        // Layout from docs/cast-protocol.md section 4.
        var want: [UInt8] = [0x80, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0E] + Array("setMediaSource".utf8) + [0, 0, 0, 0]
        want += [0x0B, 0x00, 0x01] + str(url)
        want += [0x0B, 0x00, 0x02] + be32(meta.count) + Array(meta)
        want += [0x02, 0x00, 0x03, 0x01]
        want += [0x02, 0x00, 0x04, 0x00]
        want += [0x0B, 0x00, 0x05] + be32(info.count) + info
        want += [0x00]
        #expect(got == want)
        let paused = [UInt8](try #require(Thrift.setMediaSource(url: url, metadata: meta, autoPlay: false, info: info)))
        let autoPlayAt = 26 + 7 + url.utf8.count + 7 + meta.count + 3
        #expect(got[autoPlayAt] == 1 && paused[autoPlayAt] == 0)
        #expect(paused.enumerated().allSatisfy { $0.offset == autoPlayAt || $0.element == got[$0.offset] })
        #expect(Thrift.setMediaSource(url: String(repeating: "x", count: Thrift.maxString + 1), metadata: meta, autoPlay: true, info: info) == nil)
    }

    @Test func otherCalls() {
        #expect([UInt8](Thrift.playCall) == [0x80, 1, 0, 1] + str("play") + [0, 0, 0, 0, 0])
        #expect([UInt8](Thrift.getStatusCall) == [0x80, 1, 0, 1] + str("getStatus") + [0, 0, 0, 0, 0])
        #expect([UInt8](Thrift.seek(milliseconds: 5000, relative: false)) ==
            [0x80, 1, 0, 1] + str("seek") + [0, 0, 0, 0] + [0x08, 0, 1, 0, 0, 0, 0] + [0x0A, 0, 2, 0, 0, 0, 0, 0, 0, 0x13, 0x88] + [0])
        #expect([UInt8](Thrift.seek(milliseconds: -5000, relative: true)) ==
            [0x80, 1, 0, 1] + str("seek") + [0, 0, 0, 0] + [0x08, 0, 1, 0, 0, 0, 1] + [0x0A, 0, 2, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xEC, 0x78] + [0])
        #expect([UInt8](Thrift.setVolume(0.5)) ==
            [0x80, 1, 0, 1] + str("setVolume") + [0, 0, 0, 0] + [0x04, 0, 1, 0x3F, 0xE0, 0, 0, 0, 0, 0, 0] + [0])

        #expect(Thrift.isMimeTypeSupported("video/mp4").map { [UInt8]($0) } ==
            [0x80, 1, 0, 1] + str("isMimeTypeSupported") + [0, 0, 0, 0] + [0x0B, 0, 1] + str("video/mp4") + [0])
    }

    @Test func handshakeText() {
        let text = CastPlayer.handshake(deviceName: "Anuj's iPhone\r\nx-evil: 1", deviceUUID: "UUID-1", connectionID: 4711)
        #expect(text == "POST /whisperlink HTTP/1.0\r\n"
            + "x-amzn-account-hint: \r\n"
            + "x-amzn-amzn-dev-type: AMAZONFLINGDEV\r\n"
            + "x-amzn-channel: inet\r\n"
            + "x-amzn-connection-id: ios_4711\r\n"
            + "x-amzn-connection-version: 0\r\n"
            + "x-amzn-dev-name: Anuj's iPhone x-evil: 1\r\n"
            + "x-amzn-dev-type: 0\r\n"
            + "x-amzn-dev-uuid: UUID-1\r\n"
            + "x-amzn-dev-version: 1\r\n"
            + "x-amzn-svc-hash: \r\n"
            + "x-amzn-svc-name: AmazonSimpleMediaPlayer\r\n"
            + "x-amzn-svc-uuid: amzn.thin.pl\r\n"
            + "x-amzn-svc-version: 0\r\n"
            + "\r\n")
        let keys = text.components(separatedBy: "\r\n").dropFirst().compactMap { $0.split(separator: ":").first.map(String.init) }
        #expect(keys == keys.sorted())
    }

    @Test func handshakeStatus() {
        func status(_ s: String) -> Int? {
            let b = Array(s.utf8)
            guard let end = HTTP.find(b, [13, 10, 13, 10], from: 0) else { return nil }
            return CastPlayer.handshakeStatus(b, end)
        }
        #expect(status("HTTP/1.0 200 OK\r\n\r\n") == 200)
        #expect(status("HTTP/1.1 204\r\nX-A: b\r\n\r\n") == 204)
        #expect(status("HTTP/1.0 403 Forbidden\r\n\r\n") == 403)
        #expect(status("garbage\r\n\r\n") == nil)
        #expect(status("HTTP/1.0 2x0 OK\r\n\r\n") == nil)
        #expect(status("HTTP/1.0 +20 OK\r\n\r\n") == nil)
    }
}

@Suite struct CastReplyTests {
    private let nStatus = Thrift.nGetStatus

    @Test func statusReply() {
        let b = message("getStatus", statusBody)
        #expect(Thrift.reply(b, name: nStatus, kind: .status) == .reply(.status(CastStatus(state: .playing, condition: 1, mute: true, volume: 0.5)), b.count))
    }

    @Test func voidAndI64Replies() {
        let ok = message("setMediaSource", [0])
        #expect(Thrift.reply(ok, name: Thrift.nSetMediaSource, kind: .void) == .reply(.void, ok.count))
        // An unknown field in a void result is skipped.
        let extra = message("play", [0x0B, 0, 7] + str("x") + [0])
        #expect(Thrift.reply(extra, name: Thrift.nPlay, kind: .void) == .reply(.void, extra.count))
        let pos = message("getPosition", [0x0A, 0, 0] + be64(1234) + [0])
        #expect(Thrift.reply(pos, name: Thrift.nGetPosition, kind: .i64) == .reply(.i64(1234), pos.count))
        // Old non-strict header: name length, name, type byte, sequence ID.
        let old = str("getDuration") + [2, 0, 0, 0, 0] + [0x0A, 0, 0] + be64(UInt64(bitPattern: -1)) + [0]
        #expect(Thrift.reply(old, name: Thrift.nGetDuration, kind: .i64) == .reply(.i64(-1), old.count))
    }

    @Test func exceptions() {
        let ex = message("setMediaSource", [0x0C, 0, 1] + [0x08, 0, 1] + be32(3) + [0x0B, 0, 2] + str("bad url") + [0] + [0])
        #expect(Thrift.reply(ex, name: Thrift.nSetMediaSource, kind: .void) == .reply(.exception, ex.count))
        let posEx = message("getPosition", [0x0C, 0, 1, 0, 0])
        #expect(Thrift.reply(posEx, name: Thrift.nGetPosition, kind: .i64) == .reply(.exception, posEx.count))
        // TApplicationException { 1:string message, 2:i32 type }
        let app = message("getStatus", type: 3, [0x0B, 0, 1] + str("unknown method") + [0x08, 0, 2] + be32(1) + [0])
        #expect(Thrift.reply(app, name: nStatus, kind: .status) == .reply(.exception, app.count))
    }

    @Test func boolReply() {
        let yes = message("isMimeTypeSupported", [0x02, 0, 0, 1, 0])
        #expect(Thrift.reply(yes, name: Thrift.nIsMimeTypeSupported, kind: .bool) == .reply(.bool(true), yes.count))
        let no = message("isMimeTypeSupported", [0x02, 0, 0, 0, 0])
        #expect(Thrift.reply(no, name: Thrift.nIsMimeTypeSupported, kind: .bool) == .reply(.bool(false), no.count))
    }

    /// A real Fire TV leaves `mute` and `volume` out of the status.
    @Test func statusWithoutMuteAndVolume() {
        let b = message("getStatus", [0x0C, 0, 0, 0x08, 0, 1] + be32(7) + [0x08, 0, 2] + be32(0) + [0, 0])
        #expect(Thrift.reply(b, name: Thrift.nGetStatus, kind: .status) == .reply(.status(CastStatus(state: .error, condition: 0)), b.count))
    }

    @Test func missingResult() {
        let none = message("getPosition", [0])
        #expect(Thrift.reply(none, name: Thrift.nGetPosition, kind: .i64) == .reply(.missing, none.count))
        // Field 0 with the wrong type is skipped, so the value is missing.
        let wrong = message("getPosition", [0x08, 0, 0] + be32(5) + [0])
        #expect(Thrift.reply(wrong, name: Thrift.nGetPosition, kind: .i64) == .reply(.missing, wrong.count))
        let badState = message("getStatus", [0x0C, 0, 0, 0x08, 0, 1] + be32(42) + [0, 0])
        #expect(Thrift.reply(badState, name: nStatus, kind: .status) == .reply(.missing, badState.count))
        let noState = message("getStatus", [0x0C, 0, 0, 0x02, 0, 3, 1, 0, 0])
        #expect(Thrift.reply(noState, name: nStatus, kind: .status) == .reply(.missing, noState.count))
    }

    @Test func partialReads() {
        let b = message("getStatus", statusBody)
        for n in 0..<b.count {
            #expect(Thrift.reply(Array(b.prefix(n)), name: nStatus, kind: .status) == .need, "prefix \(n)")
        }
        let ex = message("setMediaSource", [0x0C, 0, 1] + [0x0B, 0, 2] + str("bad") + [0] + [0])
        for n in 0..<ex.count {
            #expect(Thrift.reply(Array(ex.prefix(n)), name: Thrift.nSetMediaSource, kind: .void) == .need, "prefix \(n)")
        }
    }

    @Test func twoRepliesInOneBuffer() {
        let a = message("getPosition", [0x0A, 0, 0] + be64(1234) + [0])
        let b = message("getDuration", [0x0A, 0, 0] + be64(120_000) + [0])
        let both = a + b
        #expect(Thrift.reply(both, name: Thrift.nGetPosition, kind: .i64) == .reply(.i64(1234), a.count))
        #expect(Thrift.reply(Array(both[a.count...]), name: Thrift.nGetDuration, kind: .i64) == .reply(.i64(120_000), b.count))
        // Part of the second reply only: the first still parses.
        #expect(Thrift.reply(Array(both.prefix(a.count + 5)), name: Thrift.nGetPosition, kind: .i64) == .reply(.i64(1234), a.count))
    }

    @Test func malformedAndOversized() {
        let n = Thrift.nGetPosition
        func parse(_ body: [UInt8], type: UInt8 = 2) -> Thrift.Parse { Thrift.reply(message("getPosition", type: type, body), name: n, kind: .i64) }
        // Huge or negative sizes fail at once; nothing waits for (or allocates) the declared bytes.
        #expect(parse([0x0B, 0, 9, 0x7F, 0xFF, 0xFF, 0xFF]) == .malformed)
        #expect(parse([0x0B, 0, 9] + be32(Thrift.maxString + 1)) == .malformed)
        #expect(parse([0x0B, 0, 9, 0xFF, 0xFF, 0xFF, 0xFF]) == .malformed)
        #expect(parse([0x0F, 0, 9, 0x0C] + be32(1_000_000)) == .malformed)
        #expect(parse([0x0D, 0, 9, 0x0B, 0x0B] + be32(Thrift.maxElements + 1)) == .malformed)
        #expect(parse([0x0E, 0, 9, 0x08, 0x80, 0, 0, 0]) == .malformed)
        // Unknown field and element types.
        #expect(parse([0x63, 0, 9, 0]) == .malformed)
        #expect(parse([0x0F, 0, 9, 0x01] + be32(1) + [0]) == .malformed)
        // Deep nesting stops at the depth limit.
        var nested: [UInt8] = []
        for _ in 0..<200 { nested += [0x0C, 0, 9] }
        #expect(parse(nested) == .malformed)
        var lists: [UInt8] = []
        for _ in 0..<200 { lists += [0x0F, 0, 9, 0x0F] + be32(1) }
        #expect(parse(lists) == .malformed)
        // Wrong header: version, message type, method name.
        #expect(Thrift.reply([0x80, 0x02, 0, 2] + str("getPosition") + [0, 0, 0, 0, 0], name: n, kind: .i64) == .malformed)
        #expect(parse([0], type: 1) == .malformed)
        #expect(Thrift.reply(message("getDuration", [0]), name: n, kind: .i64) == .malformed)
        #expect(Thrift.reply(message("getPositio", [0]), name: n, kind: .i64) == .malformed)
        #expect(Thrift.reply([0x7F, 0xFF, 0xFF, 0xFF], name: n, kind: .i64) == .malformed)
    }

    @Test func randomBytesNeverCrash() {
        // Deterministic SplitMix64, so a failure can be replayed.
        var seed: UInt64 = 0x5EED
        func next() -> UInt64 {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        let valid = message("getStatus", statusBody)
        let kinds: [Thrift.Kind] = [.void, .i64, .status]
        for round in 0..<20_000 {
            var b = valid
            if round % 2 == 0 {
                for _ in 0..<(1 + Int(next() % 4)) { b[Int(next() % UInt64(b.count))] = UInt8(truncatingIfNeeded: next()) }
            } else {
                b = message("getStatus", (0..<Int(next() % 64)).map { _ in [0, 2, 3, 4, 8, 10, 11, 12, 13, 14, 15, 0xFF][Int(next() % 12)] })
            }
            b = Array(b.prefix(Int(next() % UInt64(b.count + 1))))
            switch Thrift.reply(b, name: nStatus, kind: kinds[round % 3]) {
            case .reply(_, let used): #expect(used > 0 && used <= b.count)
            case .need, .malformed: break
            }
        }
    }
}

/// A one-connection WhisperLink peer on loopback. It answers the handshake with `status`
/// (or never, when nil), then runs `steps`: each waits until `after` Thrift bytes have
/// arrived, then writes `send` (or closes), 20 ms after the previous step.
private final class Peer: @unchecked Sendable {
    struct Step { var after: Int; var send: [UInt8] = []; var close = false }

    let q = DispatchQueue(label: "CastPeer")
    let listener: NWListener
    let status: String?
    var steps: [Step]
    var handshake: [UInt8] = []
    var received = 0
    var inHeader = true
    var conn: NWConnection?

    init(status: String?, steps: [Step] = []) throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        self.status = status
        self.steps = steps
    }

    func start() async -> UInt16 {
        await withCheckedContinuation { (c: CheckedContinuation<UInt16, Never>) in
            listener.stateUpdateHandler = { [listener] s in
                if case .ready = s { listener.stateUpdateHandler = nil; c.resume(returning: listener.port?.rawValue ?? 0) }
            }
            listener.newConnectionHandler = { conn in self.accept(conn) }
            listener.start(queue: q)
        }
    }

    func stop() { q.sync { conn?.cancel(); listener.cancel() } }

    var handshakeText: String { q.sync { String(decoding: handshake, as: UTF8.self) } }

    private func accept(_ c: NWConnection) {
        conn = c
        c.start(queue: q)
        read(c)
    }

    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
            if let data { self.got(c, [UInt8](data)) }
            if !done && error == nil { self.read(c) }
        }
    }

    private func got(_ c: NWConnection, _ d: [UInt8]) {
        var d = d
        if inHeader {
            handshake += d
            guard let end = HTTP.find(handshake, [13, 10, 13, 10], from: 0) else { return }
            d = Array(handshake[(end + 4)...])
            handshake = Array(handshake[..<(end + 4)])
            inHeader = false
            guard let status else { return }
            c.send(content: Data("HTTP/1.0 \(status)\r\n\r\n".utf8), completion: .idempotent)
        }
        received += d.count
        pump(c)
    }

    private func pump(_ c: NWConnection) {
        guard let s = steps.first, received >= s.after else { return }
        steps.removeFirst()
        if s.close { c.cancel(); return }
        c.send(content: Data(s.send), completion: .contentProcessed { _ in
            self.q.asyncAfter(deadline: .now() + 0.02) { self.pump(c) }
        })
    }
}

private final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

/// Starts the calls in this order (so they are pipelined in order) and waits for all of them.
private func run(_ calls: [(@escaping @Sendable () -> Void) -> Void]) async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        let left = Box(calls.count)
        for call in calls {
            call {
                left.value -= 1  // callbacks run one at a time on the player's queue
                if left.value == 0 { c.resume() }
            }
        }
    }
}

@Suite struct CastPlayerTests {
    @Test func pipelinedCallsQueuedBeforeHandshakeAndSplitReplies() async throws {
        let calls = Thrift.getStatusCall.count + Thrift.getPositionCall.count + Thrift.getDurationCall.count
        let status = message("getStatus", statusBody)
        let position = message("getPosition", [0x0A, 0, 0] + be64(1234) + [0])
        let duration = message("getDuration", [0x0A, 0, 0] + be64(120_000) + [0])
        let peer = try Peer(status: "200 OK", steps: [
            .init(after: calls, send: status + position + duration.prefix(5)),  // two replies and a part in one write
            .init(after: calls, send: Array(duration.dropFirst(5))),
        ])
        let port = await peer.start()
        defer { peer.stop() }
        let p = CastPlayer(host: "127.0.0.1", port: port, deviceName: "Test Phone", deviceUUID: "UUID-T")
        let s = Box<Result<CastStatus, FireTVError>?>(nil)
        let pos = Box<Result<Int64, FireTVError>?>(nil)
        let dur = Box<Result<Int64, FireTVError>?>(nil)
        await run([
            { done in p.status { s.value = $0; done() } },
            { done in p.position { pos.value = $0; done() } },
            { done in p.duration { dur.value = $0; done() } },
        ])
        #expect(s.value == .success(CastStatus(state: .playing, condition: 1, mute: true, volume: 0.5)))
        #expect(pos.value == .success(1234))
        #expect(dur.value == .success(120_000))
        let text = peer.handshakeText
        #expect(text.hasPrefix("POST /whisperlink HTTP/1.0\r\nx-amzn-account-hint: \r\n"))
        #expect(text.contains("\r\nx-amzn-dev-name: Test Phone\r\n") && text.hasSuffix("x-amzn-svc-version: 0\r\n\r\n"))
        // close() cancels a written call that has no reply.
        let played = Box<Result<Void, FireTVError>?>(nil)
        await run([{ done in p.play { played.value = $0; done() }; p.close() }])
        guard case .failure(.cancelled)? = played.value else { Issue.record("expected cancelled, got \(String(describing: played.value))"); return }
    }

    @Test func playerExceptionIsRefused() async throws {
        let call = Thrift.isMimeTypeSupported("video/mp4")!.count
        let ex = message("isMimeTypeSupported", [0x0C, 0, 1, 0x0B, 0, 2] + str("Requires ACCESS_HDMI_SERVICE_ADVANCED permission") + [0, 0])
        let yes = message("isMimeTypeSupported", [0x02, 0, 0, 1, 0])
        let peer = try Peer(status: "200 OK", steps: [.init(after: call, send: ex), .init(after: call, send: yes)])
        let port = await peer.start()
        defer { peer.stop() }
        let p = CastPlayer(host: "127.0.0.1", port: port, deviceName: "T", deviceUUID: "U")
        let first = Box<Result<Bool, FireTVError>?>(nil)
        let second = Box<Result<Bool, FireTVError>?>(nil)
        await run([{ done in p.isMimeTypeSupported("video/mp4") { first.value = $0; done() } }])
        await run([{ done in p.isMimeTypeSupported("video/mp4") { second.value = $0; done() } }])
        #expect(first.value == .failure(.refused))
        #expect(second.value == .success(true))
    }

    @Test func rejectedHandshakeFailsQueuedCalls() async throws {
        let peer = try Peer(status: "403 Forbidden")
        let port = await peer.start()
        defer { peer.stop() }
        let p = CastPlayer(host: "127.0.0.1", port: port, deviceName: "T", deviceUUID: "U")
        let a = Box<Result<Void, FireTVError>?>(nil)
        let b = Box<Result<Int64, FireTVError>?>(nil)
        await run([{ done in p.pause { a.value = $0; done() } }, { done in p.position { b.value = $0; done() } }])
        guard case .failure(.http(403))? = a.value else { Issue.record("pause: \(String(describing: a.value))"); return }
        #expect(b.value == .failure(.http(403)))
    }

    @Test func peerCloseFailsInFlightCalls() async throws {
        let peer = try Peer(status: "200 OK", steps: [.init(after: Thrift.getPositionCall.count, close: true)])
        let port = await peer.start()
        defer { peer.stop() }
        let p = CastPlayer(host: "127.0.0.1", port: port, deviceName: "T", deviceUUID: "U")
        let r = Box<Result<Int64, FireTVError>?>(nil)
        await run([{ done in p.position { r.value = $0; done() } }])
        #expect(r.value == .failure(.unreachable))
    }

    @Test func silentPeerTimesOutAfterThreeSeconds() async throws {
        let peer = try Peer(status: nil)
        let port = await peer.start()
        defer { peer.stop() }
        let p = CastPlayer(host: "127.0.0.1", port: port, deviceName: "T", deviceUUID: "U")
        let r = Box<Result<Int64, FireTVError>?>(nil)
        let t0 = DispatchTime.now().uptimeNanoseconds
        await run([{ done in p.duration { r.value = $0; done() } }])
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        #expect(r.value == .failure(.timeout))
        #expect(seconds > 2.9 && seconds < 4.5)
    }

    @Test func deinitCancelsPendingCalls() async throws {
        let peer = try Peer(status: nil)
        let port = await peer.start()
        defer { peer.stop() }
        let r = Box<Result<Void, FireTVError>?>(nil)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var p: CastPlayer? = CastPlayer(host: "127.0.0.1", port: port, deviceName: "T", deviceUUID: "U")
            p?.stop { r.value = $0; c.resume() }
            p = nil
        }
        guard case .failure(.cancelled)? = r.value else { Issue.record("expected cancelled, got \(String(describing: r.value))"); return }
    }
}
