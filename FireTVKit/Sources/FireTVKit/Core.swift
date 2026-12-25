import Foundation

/// Fire TV remote actions, as `POST /v1/FireTV?action=<rawValue>`.
public enum RemoteKey: String, Sendable, CaseIterable {
    case up = "dpad_up", down = "dpad_down", left = "dpad_left", right = "dpad_right"
    case select, back, home, menu, backspace
    case volumeUp = "volume_up", volumeDown = "volume_down", mute
    case play, epg, sleep, wakeup
}

/// Long-press phases, sent as `{"keyActionType": rawValue}`.
public enum KeyPhase: String, Sendable { case down = "keyDown", up = "keyUp" }

public enum ScanDirection: String, Sendable { case forward, back }

public struct FireTVDevice: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var host: String
    /// The WhisperLink port (Bonjour SRV port of `_amzn-wplay._tcp`) used for casting. Nil when not discovered.
    public var castPort: UInt16?
    /// The WhisperLink TLS port (TXT key `sp`).
    public var castSecurePort: UInt16?
    public init(id: String, name: String, host: String, castPort: UInt16? = nil, castSecurePort: UInt16? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.castPort = castPort
        self.castSecurePort = castSecurePort
    }
}

public struct FireTVApp: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let iconURL: URL?
    /// False for an app the TV only suggests (`"isInstalled":false`); opening it shows its store page.
    public let installed: Bool
    public init(id: String, name: String, iconURL: URL?, installed: Bool = true) {
        self.id = id
        self.name = name
        self.iconURL = iconURL
        self.installed = installed
    }
}

public enum FireTVError: Error, Sendable, Equatable {
    /// `refused`: the TV's cast player threw an exception for the call.
    case unreachable, unauthorized, timeout, cancelled, badResponse, refused
    case http(Int)
}

public struct HTTPResponse: Sendable, Equatable {
    public let status: Int
    public let headers: [String: String]
    public let body: [UInt8]
    public var ok: Bool { status >= 200 && status < 300 }
    var closes: Bool { headers["connection"]?.lowercased().contains("close") == true }
    public var text: String { String(decoding: body, as: UTF8.self) }
    public var json: Any? { body.isEmpty ? nil : try? JSONSerialization.jsonObject(with: Data(body), options: [.fragmentsAllowed]) }
    /// `description` field of a JSON object reply, used by the Fire TV API for status and tokens.
    public var descriptionField: String? { (json as? [String: Any])?["description"] as? String }
}

enum HTTP {
    enum Parse { case need, malformed, response(HTTPResponse, Int) }

    /// Largest reply body accepted. A larger declared size is treated as malformed (and never overflows).
    static let maxBody = 16 << 20

    /// Parses one response from the start of `b`. `used` is the byte count consumed.
    static func parse(_ b: [UInt8], eof: Bool) -> Parse {
        guard let headEnd = find(b, [13, 10, 13, 10], from: 0) else {
            return b.count > 65_536 ? .malformed : .need
        }
        let lines = String(decoding: b[0..<headEnd], as: UTF8.self).components(separatedBy: "\r\n")
        let statusParts = lines[0].split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/"), let status = Int(statusParts[1]) else { return .malformed }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { $0 + ", " + value } ?? value
        }
        let start = headEnd + 4
        if status < 200 || status == 204 || status == 304 {
            return .response(HTTPResponse(status: status, headers: headers, body: []), start)
        }
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            var i = start
            var body: [UInt8] = []
            while true {
                guard let lineEnd = find(b, [13, 10], from: i) else { return .need }
                let sizeText = String(decoding: b[i..<lineEnd], as: UTF8.self).split(separator: ";").first.map(String.init) ?? ""
                guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0,
                      size <= maxBody - body.count else { return .malformed }
                i = lineEnd + 2
                if size == 0 {
                    // Trailer section ends with an empty line.
                    if b.count >= i + 2 && b[i] == 13 && b[i + 1] == 10 {
                        return .response(HTTPResponse(status: status, headers: headers, body: body), i + 2)
                    }
                    guard let end = find(b, [13, 10, 13, 10], from: i) else { return .need }
                    return .response(HTTPResponse(status: status, headers: headers, body: body), end + 4)
                }
                guard b.count - i >= size + 2 else { return .need }
                body.append(contentsOf: b[i..<(i + size)])
                i += size + 2
            }
        }
        if let lengthText = headers["content-length"] {
            guard let length = Int(lengthText.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""),
                  length >= 0, length <= maxBody else { return .malformed }
            guard b.count - start >= length else { return .need }
            return .response(HTTPResponse(status: status, headers: headers, body: Array(b[start..<(start + length)])), start + length)
        }
        // No length: the body runs until the server closes the connection.
        guard eof else { return b.count - start > maxBody ? .malformed : .need }
        return .response(HTTPResponse(status: status, headers: headers.merging(["connection": "close"]) { a, _ in a }, body: Array(b[start...])), b.count)
    }

    static func find(_ b: [UInt8], _ pattern: [UInt8], from: Int) -> Int? {
        let n = pattern.count
        guard b.count >= n, from <= b.count - n else { return nil }
        var i = from
        let first = pattern[0]
        while i <= b.count - n {
            if b[i] == first {
                var j = 1
                while j < n && b[i + j] == pattern[j] { j += 1 }
                if j == n { return i }
            }
            i += 1
        }
        return nil
    }

    static func request(method: String, target: String, host: String, port: UInt16, token: String?, body: Data?) -> Data {
        var head = method + " " + target + " HTTP/1.1\r\nHost: " + host + ":" + String(port)
        head += "\r\nx-api-key: " + FireTVLink.apiKey
        if let token { head += "\r\nx-client-token: " + token }
        head += "\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: " + String(body?.count ?? 0) + "\r\n\r\n"
        var data = Data(head.utf8)
        if let body { data.append(body) }
        return data
    }

    static func json(_ pairs: KeyValuePairs<String, String>) -> Data {
        var s = "{"
        var first = true
        for (k, v) in pairs {
            if !first { s += "," }
            first = false
            s += quote(k) + ":" + quote(v)
        }
        return Data((s + "}").utf8)
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    static func escape(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }
}

/// Parses the `/v1/FireTV/apps` reply. A real TV sends a top-level array of
/// `{"appId","name","iconArtSmallUri","isInstalled"}`; an object that holds the array is also accepted.
/// Installed apps come first, each group in the TV's order.
public func parseApps(_ json: Any?) -> [FireTVApp] {
    var list: [Any] = []
    if let a = json as? [Any] {
        list = a
    } else if let o = json as? [String: Any] {
        for key in ["apps", "applications", "items", "data", "result"] {
            if let a = o[key] as? [Any] { list = a; break }
        }
    }
    var out: [FireTVApp] = []
    var seen = Set<String>()
    for item in list {
        guard let o = item as? [String: Any] else { continue }
        let id = (o["appId"] ?? o["packageName"] ?? o["id"] ?? o["asin"]) as? String
        guard let id, !id.isEmpty, seen.insert(id).inserted else { continue }
        let name = (o["name"] ?? o["title"] ?? o["appName"] ?? o["label"]) as? String ?? id
        let icon = (o["iconArtSmallUri"] ?? o["iconArtSmallURI"] ?? o["iconUri"] ?? o["iconUrl"] ?? o["icon"]) as? String
        let installed = (o["isInstalled"] as? Bool) ?? true
        out.append(FireTVApp(id: id, name: name, iconURL: icon.flatMap(URL.init(string:)), installed: installed))
    }
    return out.filter(\.installed) + out.filter { !$0.installed }
}
