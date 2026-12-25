@testable import FireTVKit
import Foundation
import Testing

@Suite struct HTTPParseTests {
    private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

    @Test func contentLength() throws {
        let raw = bytes("HTTP/1.1 200 OK\r\nContent-Length: 18\r\n\r\n{\"description\":\"OK\"}")
        // Body is 20 bytes; header says 18, so only 18 are the body.
        guard case .response(let r, let used) = HTTP.parse(raw, eof: false) else { Issue.record("no parse"); return }
        #expect(r.status == 200)
        #expect(r.body.count == 18)
        #expect(used == raw.count - 2)
    }

    @Test func hugeSizesAreMalformedNotCrashes() {
        let length = bytes("HTTP/1.1 200 OK\r\nContent-Length: 9223372036854775807\r\n\r\nab")
        guard case .malformed = HTTP.parse(length, eof: false) else { Issue.record("expected malformed length"); return }
        let chunk = bytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\nab")
        guard case .malformed = HTTP.parse(chunk, eof: false) else { Issue.record("expected malformed chunk"); return }
        let overflowHex = bytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffffffffff\r\nab")
        guard case .malformed = HTTP.parse(overflowHex, eof: false) else { Issue.record("expected malformed hex"); return }
    }

    @Test func needsMoreBytes() {
        let raw = bytes("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")
        guard case .need = HTTP.parse(raw, eof: false) else { Issue.record("expected need"); return }
        guard case .need = HTTP.parse(Array(raw.prefix(10)), eof: false) else { Issue.record("expected need"); return }
    }

    @Test func pipelinedResponsesParseInOrder() {
        var raw = bytes("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nA1HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2;x=y\r\nde\r\n0\r\n\r\n")
        var statuses: [Int] = []
        var bodies: [String] = []
        while case .response(let r, let used) = HTTP.parse(raw, eof: false) {
            statuses.append(r.status)
            bodies.append(r.text)
            raw.removeFirst(used)
        }
        #expect(statuses == [200, 403, 200])
        #expect(bodies == ["A1", "", "abcde"])
        #expect(raw.isEmpty)
    }

    @Test func chunkedWithTrailer() {
        let raw = bytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nz\r\n0\r\nX-T: 1\r\n\r\n")
        guard case .response(let r, let used) = HTTP.parse(raw, eof: false) else { Issue.record("no parse"); return }
        #expect(r.text == "z")
        #expect(used == raw.count)
    }

    @Test func bodyUntilClose() {
        let raw = bytes("HTTP/1.1 200 OK\r\n\r\nhello")
        guard case .need = HTTP.parse(raw, eof: false) else { Issue.record("expected need"); return }
        guard case .response(let r, _) = HTTP.parse(raw, eof: true) else { Issue.record("no parse"); return }
        #expect(r.text == "hello")
        #expect(r.closes)
    }

    @Test func informationalAndNoBody() {
        let raw = bytes("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n")
        guard case .response(let a, let u1) = HTTP.parse(raw, eof: false) else { Issue.record("no parse"); return }
        #expect(a.status == 100)
        guard case .response(let b, _) = HTTP.parse(Array(raw[u1...]), eof: false) else { Issue.record("no parse"); return }
        #expect(b.status == 204)
    }

    @Test func malformedStatusLine() {
        guard case .malformed = HTTP.parse(bytes("garbage\r\n\r\n"), eof: false) else { Issue.record("expected malformed"); return }
    }

    @Test func requestBytes() {
        let d = HTTP.request(method: "POST", target: "/v1/FireTV?action=home", host: "10.0.0.2", port: 8080, token: "tok", body: HTTP.json(["text": "a\"b"]))
        let s = String(decoding: d, as: UTF8.self)
        #expect(s.hasPrefix("POST /v1/FireTV?action=home HTTP/1.1\r\nHost: 10.0.0.2:8080\r\nx-api-key: 0987654321\r\nx-client-token: tok\r\n"))
        #expect(s.hasSuffix("Content-Length: 15\r\n\r\n{\"text\":\"a\\\"b\"}"))
    }

    @Test func escaping() {
        #expect(HTTP.escape("Fire Remote&x=1") == "Fire%20Remote%26x%3D1")
        #expect(String(decoding: HTTP.json(["k": "line\nend\u{1}"]), as: UTF8.self) == "{\"k\":\"line\\nend\\u0001\"}")
    }

    @Test func appsParsing() {
        let json: Any = ["apps": [["appId": "com.netflix.ninja", "name": "Netflix", "iconArtSmallUri": "https://x/y.png"], ["packageName": "b", "title": "B"], ["name": "no id"]]]
        let apps = parseApps(json)
        #expect(apps.map(\.id) == ["com.netflix.ninja", "b"])
        #expect(apps[0].iconURL?.absoluteString == "https://x/y.png")
        #expect(apps[1].name == "B")
        #expect(apps.allSatisfy { $0.installed })
    }

    /// The shape a real Fire TV sent (2026-12-25): a top-level array, suggested apps marked not installed.
    @Test func realTVAppsList() throws {
        let text = #"[{"appId":"com.netflix.ninja","iconArtSmallUri":"https://m.media-amazon.com/a.png","isInstalled":false,"name":"Netflix"},{"appId":"com.amazon.firetv.youtube","iconArtSmallUri":"https://m.media-amazon.com/b.png","isInstalled":true,"name":"YouTube"},{"appId":"com.amazon.cloud9","iconArtSmallUri":"https://m.media-amazon.com/c.png","isInstalled":true,"name":"Amazon Silk - Web Browser"}]"#
        let apps = parseApps(try JSONSerialization.jsonObject(with: Data(text.utf8)))
        #expect(apps.map(\.id) == ["com.amazon.firetv.youtube", "com.amazon.cloud9", "com.netflix.ninja"])
        #expect(apps.map(\.installed) == [true, true, false])
        #expect(apps[0].iconURL?.absoluteString == "https://m.media-amazon.com/b.png")
    }
}
