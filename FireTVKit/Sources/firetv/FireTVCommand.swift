import FireTVKit
import Foundation

/// Test tool for the Fire TV protocol. Token: argument or FIRETV_TOKEN.
@main
struct FireTVCommand {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        let port = takeOption(&args, "--port").flatMap(UInt16.init) ?? 8080
        let wakePort = takeOption(&args, "--wake-port").flatMap(UInt16.init) ?? 8009
        let voicePort = takeOption(&args, "--voice-port").flatMap(UInt16.init) ?? VoiceStream.port
        guard let command = args.first else { usage(); exit(2) }
        let rest = Array(args.dropFirst())
        let env = ProcessInfo.processInfo.environment["FIRETV_TOKEN"]

        func link(_ host: String, _ token: String?) -> FireTVLink {
            let l = FireTVLink(host: host, token: token, apiPort: port, wakePort: wakePort) { event in
                if case .state(let s) = event { log("link: \(s)") } else { log("event: \(event)") }
            }
            l.start()
            return l
        }

        switch command {
        case "discover":
            let seconds = rest.first.flatMap(Double.init) ?? 4
            let task = Task {
                for await e in FireTVDiscovery.events() {
                    switch e {
                    case .found(let d): print("\(d.host)\t\(d.name)\t\(d.id)")
                    case .problem(let p): log(p)
                    }
                }
            }
            try? await Task.sleep(for: .seconds(seconds))
            task.cancel()

        case "wake":
            guard let host = rest.first else { usage(); exit(2) }
            let l = FireTVLink(host: host, token: nil, apiPort: port, wakePort: wakePort) { _ in }
            let ok = await withCheckedContinuation { c in l.wake { c.resume(returning: $0) } }
            print(ok ? "wake: OK" : "wake: failed")

        case "pin":
            guard let host = rest.first else { usage(); exit(2) }
            let l = link(host, nil)
            let r = await call { l.showPIN(friendlyName: rest.count > 1 ? rest[1] : "Fire Remote", $0) }
            report(r)

        case "verify":
            guard rest.count >= 2 else { usage(); exit(2) }
            let l = link(rest[0], nil)
            let r: Result<String, FireTVError> = await withCheckedContinuation { c in l.verifyPIN(rest[1]) { c.resume(returning: $0) } }
            switch r {
            case .success(let t): print("token: \(t)")
            case .failure(let e): print("verify failed: \(e)"); exit(1)
            }

        case "key", "hold", "media", "scan", "type", "open", "settings", "apps", "keyboard", "voice", "raw", "bench":
            guard let host = rest.first else { usage(); exit(2) }
            var tail = Array(rest.dropFirst())
            let token = takeOption(&tail, "--token") ?? env
            let l = link(host, token)
            await run(command, l, host: host, token: token, voicePort: voicePort, tail)

        case "cast", "castctl":
            // cast <host> <port> <url> [mime] [title] | castctl <host> <port> <action> [arg]
            guard rest.count >= 3, let castPort = UInt16(rest[1]) else { usage(); exit(2) }
            let env = ProcessInfo.processInfo.environment
            let uuid = env["FIRETV_UUID"] ?? UUID().uuidString
            let player = CastPlayer(host: rest[0], port: castPort, deviceName: env["FIRETV_NAME"] ?? "firetv-cli", deviceUUID: uuid)
            let ok = await runCast(command, player, Array(rest.dropFirst(2)))
            player.close()
            if !ok { exit(1) }

        case "recv":
            // recv <host> [--port N] load <url> [kind] [mime] [title] | play | pause | toggle | seek <ms|+ms|-ms> | stop | status | watch [s]
            guard rest.count >= 2 else { usage(); exit(2) }
            var a = Array(rest.dropFirst())
            let rport = takeOption(&a, "--port").flatMap(UInt16.init) ?? ReceiverPlayer.port
            if !(await runReceiver(rest[0], rport, a)) { exit(1) }

        default:
            usage()
            exit(2)
        }
    }

    /// Connects to the Fire Remote Receiver, sends one command, and prints the events that follow.
    static func runReceiver(_ host: String, _ port: UInt16, _ a: [String]) async -> Bool {
        guard let op = a.first else { usage(); exit(2) }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let p = ReceiverPlayer(host: host, port: port) { e in
            switch e {
            case .status(let s):
                print("+\(ms(since: t0)) status id=\(s.id) \(s.state.rawValue) pos=\(s.position) dur=\(s.duration)\(s.error.map { " err=\($0)" } ?? "")")
            default:
                print("+\(ms(since: t0)) \(e)")
            }
        }
        defer { p.close() }
        let r = await wait { p.connect(timeout: 2, $0) }
        print("connect: \(text(r)) (\(ms(since: t0)))")
        guard case .success = r else { return false }
        var watch = 0.5
        switch op {
        case "load":
            guard a.count > 1 else { usage(); exit(2) }
            let url = a[1]
            let kind = a.count > 2 ? a[2] : "video"
            let mime = a.count > 3 ? a[3] : (kind == "image" ? "image/jpeg" : kind == "audio" ? "audio/mpeg" : "video/mp4")
            let title = a.count > 4 ? a[4] : (URL(string: url)?.lastPathComponent ?? url)
            p.load(id: Int(Date().timeIntervalSince1970) % 100_000, url: url, kind: kind, mimeType: mime, title: title)
            watch = 4
        case "play": p.play()
        case "pause": p.pause()
        case "toggle": p.toggle()
        case "stop": p.stop()
        case "status": p.requestStatus()
        case "seek":
            guard a.count > 1, let value = Int64(a[1]) else { usage(); exit(2) }
            if a[1].hasPrefix("+") || a[1].hasPrefix("-") { p.seek(by: value) } else { p.seek(to: value) }
        case "watch":
            watch = a.count > 1 ? Double(a[1]) ?? 5 : 5
        default:
            usage()
            exit(2)
        }
        try? await Task.sleep(for: .seconds(watch))
        return true
    }

    /// Returns false when a call failed.
    static func runCast(_ command: String, _ p: CastPlayer, _ a: [String]) async -> Bool {
        if command == "cast" {
            let url = a[0]
            let mime = a.count > 1 ? a[1] : "video/mp4"
            let title = a.count > 2 ? a[2] : (URL(string: url)?.lastPathComponent ?? url)
            let t0 = DispatchTime.now().uptimeNanoseconds
            let r = await wait { p.setMedia(url: url, mimeType: mime, title: title, autoPlay: true, $0) }
            print("setMediaSource: \(text(r)) (\(ms(since: t0)), incl. connect and handshake)")
            // Poll even after an error: a real Fire TV can throw from setMediaSource and still play.
            var ok = true
            if case .failure = r { ok = false }
            for _ in 0..<3 {
                try? await Task.sleep(for: .seconds(1))
                ok = await printStatus(p) && ok
            }
            return ok
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let r: Result<Void, FireTVError>
        switch a[0] {
        case "play": r = await wait { p.play($0) }
        case "pause": r = await wait { p.pause($0) }
        case "stop": r = await wait { p.stop($0) }
        case "status": return await printStatus(p)
        case "seek":
            // seek 5000 goes to 5 s; seek +5000 / -5000 moves by 5 s.
            guard a.count > 1, let value = Int64(a[1]) else { usage(); exit(2) }
            let relative = a[1].hasPrefix("+") || a[1].hasPrefix("-")
            r = await wait { p.seek(milliseconds: value, relative: relative, $0) }
        case "volume":
            guard a.count > 1, let value = Double(a[1]) else { usage(); exit(2) }
            r = await wait { p.setVolume(value, $0) }
        default:
            usage()
            exit(2)
        }
        print("\(a.joined(separator: " ")): \(text(r)) (\(ms(since: t0)))")
        if case .failure = r { return false }
        return true
    }

    /// Sends getStatus, getPosition and getDuration together (pipelined) and prints the replies.
    static func printStatus(_ p: CastPlayer) async -> Bool {
        let t0 = DispatchTime.now().uptimeNanoseconds
        async let status = wait { p.status($0) }
        async let position = wait { p.position($0) }
        async let duration = wait { p.duration($0) }
        let (s, pos, dur) = await (status, position, duration)
        let elapsed = ms(since: t0)
        switch (s, pos, dur) {
        case (.success, .success(let pos), .success(let dur)):
            print("status: \(text(s)) position=\(pos) ms duration=\(dur) ms (\(elapsed))")
            return true
        default:
            print("status: \(text(s)) position: \(text(pos)) duration: \(text(dur)) (\(elapsed))")
            return false
        }
    }

    static func wait<T: Sendable>(_ start: @Sendable (@escaping @Sendable (Result<T, FireTVError>) -> Void) -> Void) async -> Result<T, FireTVError> {
        await withCheckedContinuation { c in start { c.resume(returning: $0) } }
    }

    static func text<T>(_ r: Result<T, FireTVError>) -> String {
        switch r {
        case .success(let s as CastStatus): "\(s.state) condition=\(s.condition) mute=\(s.mute.map(String.init) ?? "-") volume=\(s.volume.map { String($0) } ?? "-")"
        case .success(let v): v is Void ? "OK" : "\(v)"
        case .failure(let e): "error \(e)"
        }
    }

    static func ms(since t0: UInt64) -> String { String(format: "%.1f ms", Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6) }

    static func run(_ command: String, _ l: FireTVLink, host: String, token: String?, voicePort: UInt16, _ a: [String]) async {
        switch command {
        case "key":
            for name in a {
                guard let k = RemoteKey(rawValue: name) ?? RemoteKey.allCases.first(where: { "\($0)" == name }) else { log("unknown key \(name)"); continue }
                report(await call { l.call("POST", "/v1/FireTV?action=" + k.rawValue, nil, auth: true, $0) }, label: k.rawValue)
            }
        case "hold":
            guard a.count >= 2, let k = RemoteKey(rawValue: a[0]) else { usage(); exit(2) }
            let ms = Int(a[1]) ?? 800
            report(await call { l.call("POST", "/v1/FireTV?action=" + k.rawValue, Data("{\"keyActionType\":\"keyDown\"}".utf8), auth: true, $0) }, label: "keyDown")
            try? await Task.sleep(for: .milliseconds(ms))
            report(await call { l.call("POST", "/v1/FireTV?action=" + k.rawValue, Data("{\"keyActionType\":\"keyUp\"}".utf8), auth: true, $0) }, label: "keyUp")
        case "media":
            report(await call { l.call("POST", "/v1/media?action=" + (a.first ?? "play"), nil, auth: true, $0) })
        case "scan":
            let dir = a.first ?? "forward"
            report(await call { l.call("POST", "/v1/media?action=scan", Data("{\"direction\":\"\(dir)\"}".utf8), auth: true, $0) })
        case "type":
            report(await call { l.call("POST", "/v1/FireTV/text", Data("{\"text\":\"\(a.joined(separator: " "))\"}".utf8), auth: true, $0) })
        case "open":
            guard let id = a.first else { usage(); exit(2) }
            report(await call { l.call("POST", "/v1/FireTV/app/" + id, nil, auth: true, $0) })
        case "settings":
            report(await call { l.call("POST", "/v1/FireTV/app/settings", nil, auth: true, $0) })
        case "apps":
            let r = await call { l.call("GET", "/v1/FireTV/apps", nil, auth: true, $0) }
            report(r)
            if case .success(let resp) = r { for app in parseApps(resp.json) { print("\(app.id)\t\(app.name)\t\(app.iconURL?.absoluteString ?? "-")") } }
        case "keyboard":
            report(await call { l.call("GET", "/v1/FireTV/keyboard", nil, auth: true, $0) })
        case "voice":
            // voice [seconds]: start, stream silence-free test tone, stop.
            let seconds = a.first.flatMap(Double.init) ?? 2
            report(await call { l.voice(start: true, $0) }, label: "voice start")
            let stream = VoiceStream()
            stream.open(host: host, token: token, port: voicePort) { ok in log("voice socket: \(ok ? "open" : "failed")") }
            let frames = Int(16_000 * seconds)
            var pcm = [Int16](repeating: 0, count: frames)
            for i in 0..<frames { pcm[i] = Int16(3000 * sin(Double(i) * 2 * .pi * 440 / 16_000)) }
            var i = 0
            while i < frames {
                let n = min(320, frames - i)
                stream.send(pcm[i..<(i + n)].withUnsafeBytes { Data($0) })
                i += n
                try? await Task.sleep(for: .milliseconds(20))
            }
            stream.close()
            report(await call { l.voice(start: false, $0) }, label: "voice stop")
        case "raw":
            guard a.count >= 2 else { usage(); exit(2) }
            let body = a.count > 2 ? Data(a[2].utf8) : nil
            report(await call { l.call(a[0].uppercased(), a[1], body, auth: true, $0) })
        case "bench":
            // bench [n] [action]: round trips of a harmless request on one warm connection.
            let n = a.first.flatMap(Int.init) ?? 30
            let target = "/v1/FireTV?action=" + (a.count > 1 ? a[1] : "__rea_noop__")
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = await call { l.call("POST", target, nil, auth: true, $0) }
            let connectMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            var rtts: [Double] = []
            var statuses: [Int: Int] = [:]
            for _ in 0..<n {
                let s = DispatchTime.now().uptimeNanoseconds
                let r = await call { l.call("POST", target, nil, auth: true, $0) }
                rtts.append(Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6)
                if case .success(let resp) = r { statuses[resp.status, default: 0] += 1 } else { statuses[-1, default: 0] += 1 }
            }
            let burstStart = DispatchTime.now().uptimeNanoseconds
            await withTaskGroup(of: Void.self) { g in
                for _ in 0..<n { g.addTask { _ = await call { l.call("POST", target, nil, auth: true, $0) } } }
            }
            let burstMs = Double(DispatchTime.now().uptimeNanoseconds - burstStart) / 1e6
            rtts.sort()
            func pct(_ p: Double) -> Double { rtts[min(rtts.count - 1, Int(Double(rtts.count) * p))] }
            print(String(format: "first request (incl. connect): %.1f ms", connectMs))
            print(String(format: "sequential round trip: min %.1f  median %.1f  p95 %.1f  max %.1f ms (n=%d)", rtts.first ?? 0, pct(0.5), pct(0.95), rtts.last ?? 0, n))
            print(String(format: "pipelined burst of %d: %.1f ms total, %.2f ms per request", n, burstMs, burstMs / Double(n)))
            print("statuses: \(statuses)")
        default:
            break
        }
    }

    static func call(_ start: @Sendable (@escaping @Sendable (Result<HTTPResponse, FireTVError>) -> Void) -> Void) async -> Result<HTTPResponse, FireTVError> {
        await withCheckedContinuation { c in start { c.resume(returning: $0) } }
    }

    static func report(_ r: Result<HTTPResponse, FireTVError>, label: String = "") {
        let prefix = label.isEmpty ? "" : label + ": "
        switch r {
        case .success(let resp): print("\(prefix)HTTP \(resp.status) \(resp.text.prefix(2000))")
        case .failure(let e): print("\(prefix)error \(e)")
        }
    }

    static func takeOption(_ args: inout [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        let v = args[i + 1]
        args.removeSubrange(i...(i + 1))
        return v
    }

    static func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

    static func usage() {
        log("""
        firetv [--port 8080] [--wake-port 8009] [--voice-port 9090] <command>
          discover [seconds]            list Fire TVs on the network
          wake <host>                   start the TV's remote service
          pin <host> [name]             show a PIN on the TV
          verify <host> <pin>           print the token for the PIN
          key <host> <key>...           e.g. key 192.168.1.20 volume_up home
          hold <host> <key> <ms>        keyDown, wait, keyUp
          media <host> [play]           /v1/media?action=...
          scan <host> forward|back
          type <host> <text>            type into the TV's focused field
          apps <host> | open <host> <appId> | settings <host> | keyboard <host>
          voice <host> [seconds]        start voice, stream a test tone, stop
          raw <host> <METHOD> <path> [json]
          bench <host> [n] [action]     measure round-trip times
          cast <host> <port> <url> [mime] [title]
                                        play a URL on the TV's media player, then poll its status
          castctl <host> <port> play|pause|stop|status|seek <ms>|volume <0..1>
                                        seek +ms or -ms moves relative to the position
          recv <host> [--port 47101] load <url> [video|image|audio] [mime] [title]
          recv <host> play|pause|toggle|stop|status|seek <ms|+ms|-ms>|watch [s]
                                        drive the Fire Remote Receiver app and print its events
        Commands that need a token read --token or FIRETV_TOKEN.
        Cast commands use the WhisperLink port (Bonjour SRV port of _amzn-wplay._tcp)
        and read FIRETV_NAME and FIRETV_UUID for the phone identity.
        """)
    }
}
