import CoreTransferable
import FireTVKit
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Files prepared for casting live here until the next cast or stop.
let castDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("cast", isDirectory: true)

struct CastInfo: Equatable {
    var title: String
    var isVideo: Bool
    var state: CastState
    var position: Int64  // ms, as of `updatedAt`
    var duration: Int64  // ms, 0 when not known
    var updatedAt: ContinuousClock.Instant

    /// The position now: moves on between polls while the video plays.
    var livePosition: Int64 {
        guard state == .playing else { return position }
        let moved = Int64(((ContinuousClock.now - updatedAt) / .milliseconds(1)).rounded())
        let p = position + max(0, moved)
        return duration > 0 ? min(p, duration) : p
    }
}

extension Model {
    var castDeviceUUID: String {
        if let s = UserDefaults.standard.string(forKey: "castUUID") { return s }
        let s = UUID().uuidString
        UserDefaults.standard.set(s, forKey: "castUUID")
        return s
    }

    /// Shows a local file on the TV. The file is served from this iPhone; the TV fetches it.
    func castFile(_ file: URL, mime: String, title: String, isVideo: Bool) async {
        guard let dev = device else { castError = "Choose a Fire TV first."; return }
        castJob += 1
        let job = castJob
        castError = nil
        castBusy = "Sending to your TV…"
        defer { if job == castJob { castBusy = nil } }
        Self.removeCastFiles(except: file)

        let serverPort: UInt16
        do { serverPort = try media.start() } catch {
            castError = "Could not start sharing on this iPhone."
            return
        }
        guard let ip = MediaServer.localIPv4(reaching: dev.host) else {
            castError = "Connect this iPhone to the same Wi‑Fi as the TV."
            return
        }
        media.unpublishAll()
        let url = "http://\(ip):\(serverPort)" + media.publish(file: file, mimeType: mime)

        // 1. The receiver app: video and photos on every Fire OS, status pushed by the TV.
        let viaReceiver = await receiverReady(dev.host)
        guard job == castJob else { return }
        if viaReceiver, let r = receiver {
            castPoll?.cancel()
            castPoll = nil
            castLoadID += 1
            castViaReceiver = true
            r.load(id: castLoadID, url: url, kind: isVideo ? "video" : "image", mimeType: mime, title: title)
            cast = CastInfo(title: title, isVideo: isVideo, state: .preparing, position: 0, duration: 0, updatedAt: .now)
            return
        }
        castViaReceiver = false
        castBusy = "Sending to your TV…"

        // 2. The TV's built-in player. Current Fire OS plays only audio there.
        var port = dev.castPort
        if port == nil { port = await refreshCastPort() }
        guard job == castJob else { return }
        guard let first = port else {
            castError = "Could not find the TV's media player. Check that the TV is on."
            return
        }
        var result = await sendMedia(url: url, mime: mime, title: title, host: dev.host, port: first)
        if case .failure(let e) = result, e != .refused, job == castJob, let fresh = await refreshCastPort(), job == castJob {
            // The TV picks a new port when its service restarts: try once more on the current one.
            result = await sendMedia(url: url, mime: mime, title: title, host: dev.host, port: fresh)
        }
        guard job == castJob else { return }
        switch result {
        case .success:
            cast = CastInfo(title: title, isVideo: isVideo, state: isVideo ? .preparing : .playing,
                            position: 0, duration: 0, updatedAt: .now)
            if isVideo { startCastPoll() }
        case .failure(.refused):
            castError = "Your TV's built-in player can't show \(isVideo ? "videos" : "photos"). Install Fire Remote Receiver on the TV, then try again."
        case .failure(let e):
            castError = "The TV did not take the \(isVideo ? "video" : "photo"): \(Self.message(e))."
        }
    }

    // MARK: Receiver app

    func receiver(for host: String) -> ReceiverPlayer {
        if let r = receiver, r.host == host { return r }
        receiver?.close()
        // Main-queue hops keep the events in order.
        let r = ReceiverPlayer(host: host) { [weak self] e in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receiverEvent(e) } }
        }
        receiver = r
        return r
    }

    /// Connects to the receiver app. When it does not answer, asks the TV once to open it, then waits up to 3 s.
    func receiverReady(_ host: String) async -> Bool {
        let r = receiver(for: host)
        if await Self.connect(r, timeout: 0.7) { return true }
        guard receiverMissingHost != host, pairing == .ready, let link else { return false }
        castBusy = "Starting the receiver on your TV…"
        let opened: Result<HTTPResponse, FireTVError> = await withCheckedContinuation { c in
            link.call("POST", "/v1/FireTV/app/" + ReceiverPlayer.package, nil, auth: true) { c.resume(returning: $0) }
        }
        if case .success(let resp) = opened, resp.ok {
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(250))
                if await Self.connect(r, timeout: 0.5) { return true }
            }
        }
        receiverMissingHost = host
        return false
    }

    nonisolated static func connect(_ r: ReceiverPlayer, timeout: Double) async -> Bool {
        await withCheckedContinuation { c in r.connect(timeout: timeout) { res in c.resume(returning: (try? res.get()) != nil) } }
    }

    func receiverEvent(_ e: ReceiverEvent) {
        guard castViaReceiver, var info = cast else { return }
        if case .closed = e {
            // The TV dropped the connection mid-cast: ask again soon, which reconnects and brings a fresh status.
            let job = castJob
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, job == self.castJob, self.castViaReceiver, self.active else { return }
                self.receiver?.requestStatus()
            }
            return
        }
        guard case .status(let s) = e, s.id == castLoadID else { return }
        switch s.state {
        case .idle:
            // Stopped on the TV (Back key): end the cast here too.
            endCast()
            return
        case .error:
            castError = "The TV could not play it" + (s.error.map { " (\($0))" } ?? "") + "."
            info.state = .error
        case .loading: info.state = .preparing
        case .playing, .showing: info.state = .playing
        case .paused: info.state = .paused
        case .ended: info.state = .done
        }
        info.position = s.position
        if s.duration > 0 { info.duration = s.duration }
        info.updatedAt = .now
        cast = info
    }

    private func sendMedia(url: String, mime: String, title: String, host: String, port: UInt16) async -> Result<Void, FireTVError> {
        let key = host + ":" + String(port)
        let player: CastPlayer
        if let p = castPlayer, castPlayerKey == key {
            player = p
        } else {
            castPlayer?.close()
            player = CastPlayer(host: host, port: port, deviceName: UIDevice.current.name, deviceUUID: castDeviceUUID)
            castPlayer = player
            castPlayerKey = key
        }
        let r: Result<Void, FireTVError> = await withCheckedContinuation { c in
            player.setMedia(url: url, mimeType: mime, title: title, autoPlay: true) { c.resume(returning: $0) }
        }
        if case .failure = r, castPlayer === player {
            player.close()
            castPlayer = nil
            castPlayerKey = ""
        }
        return r
    }

    /// Opens the cast connection early (while the user picks a file), and learns the current port.
    func warmCast() async {
        guard let dev = device else { return }
        _ = try? media.start()
        if receiverMissingHost != dev.host, await Self.connect(receiver(for: dev.host), timeout: 1) { return }
        if dev.castPort == nil { _ = await refreshCastPort() }
        guard let d = device, let port = d.castPort else { return }
        let key = d.host + ":" + String(port)
        if castPlayer == nil || castPlayerKey != key {
            castPlayer?.close()
            let p = CastPlayer(host: d.host, port: port, deviceName: UIDevice.current.name, deviceUUID: castDeviceUUID)
            castPlayer = p
            castPlayerKey = key
        }
        castPlayer?.prepare()
        _ = try? media.start()
    }

    /// Finds the TV again on Bonjour for its current WhisperLink port (it changes when the TV restarts).
    func refreshCastPort() async -> UInt16? {
        guard let dev = device else { return nil }
        let found: FireTVDevice? = await withTaskGroup(of: FireTVDevice?.self) { group in
            group.addTask {
                for await e in FireTVDiscovery.events() {
                    if case .found(let d) = e, d.id == dev.id || d.host == dev.host, d.castPort != nil { return d }
                }
                return nil
            }
            group.addTask { try? await Task.sleep(for: .seconds(3)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let found, let port = found.castPort, var d = device, d.id == dev.id else { return nil }
        if d.castPort != port || d.castSecurePort != found.castSecurePort {
            d.castPort = port
            d.castSecurePort = found.castSecurePort ?? d.castSecurePort
            update(d)
        }
        return port
    }

    func startCastPoll() {
        castPoll?.cancel()
        castPoll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.castPlayer, self.cast != nil, self.active else { return }
                async let s = Self.result { player.status($0) }
                async let p = Self.result { player.position($0) }
                async let d = Self.result { player.duration($0) }
                let (st, pos, dur) = await (s, p, d)
                guard !Task.isCancelled, var info = self.cast else { return }
                if case .success(let v) = st { info.state = v.state }
                if case .success(let v) = pos { info.position = max(0, v); info.updatedAt = .now }
                if case .success(let v) = dur, v > 0 { info.duration = v }
                self.cast = info
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    nonisolated static func result<T: Sendable>(_ start: (@escaping @Sendable (Result<T, FireTVError>) -> Void) -> Void) async -> Result<T, FireTVError> {
        await withCheckedContinuation { c in start { c.resume(returning: $0) } }
    }

    func castPlayPause() {
        guard var info = cast else { return }
        let r = castViaReceiver ? receiver : nil
        let player = castViaReceiver ? nil : castPlayer
        guard r != nil || player != nil else { return }
        if info.state == .playing {
            info.position = info.livePosition
            info.state = .paused
            if let r { r.pause() } else { player?.pause { _ in } }
        } else {
            info.state = .playing
            if let r { r.play() } else { player?.play { _ in } }
        }
        info.updatedAt = .now
        cast = info
    }

    func castSeek(to ms: Int64) {
        guard var info = cast else { return }
        let target = max(0, info.duration > 0 ? min(ms, info.duration) : ms)
        if castViaReceiver, let r = receiver {
            r.seek(to: target)
        } else if let player = castPlayer {
            player.seek(milliseconds: target, relative: false) { _ in }
        } else {
            return
        }
        info.position = target
        info.updatedAt = .now
        cast = info
    }

    func castSkip(seconds: Int64) {
        guard var info = cast else { return }
        guard castViaReceiver, let r = receiver else { castSeek(to: info.livePosition + seconds * 1000); return }
        // The TV knows its exact position: move relative to it, and show the estimate until its status comes.
        r.seek(by: seconds * 1000)
        let p = info.livePosition + seconds * 1000
        info.position = max(0, info.duration > 0 ? min(p, info.duration) : p)
        info.updatedAt = .now
        cast = info
    }

    func castStop() {
        if castViaReceiver { receiver?.stop() } else { castPlayer?.stop { _ in } }
        endCast()
    }

    /// Clears the cast state here; the TV side is already stopped or stops on its own.
    func endCast() {
        castJob += 1
        castPoll?.cancel()
        castPoll = nil
        castViaReceiver = false
        cast = nil
        castBusy = nil
        media.unpublishAll()
        Self.removeCastFiles(except: nil)
    }

    func castScene(active: Bool) {
        if active {
            if castBackground != .invalid {
                UIApplication.shared.endBackgroundTask(castBackground)
                castBackground = .invalid
            }
            if cast != nil, castViaReceiver { receiver?.requestStatus() } else if cast?.isVideo == true { startCastPoll() }
        } else {
            castPoll?.cancel()
            guard cast != nil, castBackground == .invalid else { return }
            // Keep serving the file as long as iOS allows while the phone is locked or in another app.
            castBackground = UIApplication.shared.beginBackgroundTask(withName: "cast") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.castBackground != .invalid else { return }
                    UIApplication.shared.endBackgroundTask(self.castBackground)
                    self.castBackground = .invalid
                }
            }
        }
    }

    nonisolated static func removeCastFiles(except keep: URL?) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: castDirectory, includingPropertiesForKeys: nil) else { return }
        for f in files where f.standardizedFileURL != keep?.standardizedFileURL { try? fm.removeItem(at: f) }
    }
}

// MARK: Preparing files

/// A video from the photo picker, copied (an instant APFS clone) into the cast folder.
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try FileManager.default.createDirectory(at: castDirectory, withIntermediateDirectories: true)
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension.lowercased()
            let dest = castDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

enum CastPrep {
    struct Unreadable: Error {}

    /// A JPEG the TV can show at once: the original when it is already a normal JPEG up to 4K,
    /// else one ImageIO pass that scales to 3840 px, applies the orientation and encodes JPEG.
    static func photo(_ data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: castDirectory, withIntermediateDirectories: true)
        let dest = castDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw Unreadable() }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = props?[kCGImagePropertyOrientation] as? Int ?? 1
        if (CGImageSourceGetType(src) as String?) == UTType.jpeg.identifier, max(w, h) <= 3840, orientation == 1 {
            try data.write(to: dest)
            return dest
        }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 3840,
                                     kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
              let out = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw Unreadable() }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw Unreadable() }
        return dest
    }

    static func videoMime(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mov", "qt": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        default: return "video/mp4"
        }
    }
}

// MARK: Screen

struct CastSheet: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var item: PhotosPickerItem?
    @State private var preparing = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if model.cast != nil {
                    NowCasting()
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "tv.and.mediabox").font(.system(size: 46)).foregroundStyle(.orange)
                        Text("Show your photos and videos on the TV").font(.headline).multilineTextAlignment(.center)
                    }
                    .padding(.top, 24)
                }
                let pickTitle = model.cast == nil ? "Choose a photo or video" : "Cast something else"
                PhotosPicker(selection: $item, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current) {
                    Label(pickTitle, systemImage: "photo.on.rectangle")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 16).fill(Color.orange.opacity(0.9)))
                        .foregroundStyle(.white)
                }
                .disabled(preparing || model.castBusy != nil)
                if let busy = preparing ? "Preparing…" : model.castBusy {
                    HStack(spacing: 10) { ProgressView(); Text(busy).foregroundStyle(.secondary) }
                }
                if let error = model.castError {
                    Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                Spacer()
                Text("The TV plays the file from this iPhone. Keep Fire Remote open while a video plays.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(20)
            .navigationTitle("Cast")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { await model.warmCast() }
        .onChange(of: item) { _, picked in
            guard let picked else { return }
            item = nil
            load(picked)
        }
    }

    private func load(_ picked: PhotosPickerItem) {
        preparing = true
        let isVideo = picked.supportedContentTypes.contains { $0.conforms(to: .movie) }
        Task {
            do {
                if isVideo {
                    guard let movie = try await picked.loadTransferable(type: PickedMovie.self) else { throw CastPrep.Unreadable() }
                    preparing = false
                    await model.castFile(movie.url, mime: CastPrep.videoMime(movie.url), title: "Video", isVideo: true)
                } else {
                    guard let data = try await picked.loadTransferable(type: Data.self) else { throw CastPrep.Unreadable() }
                    let url = try await Task.detached(priority: .userInitiated) { try CastPrep.photo(data) }.value
                    preparing = false
                    await model.castFile(url, mime: "image/jpeg", title: "Photo", isVideo: false)
                }
            } catch {
                preparing = false
                model.castError = "Could not read that item."
            }
        }
    }
}

struct NowCasting: View {
    @Environment(Model.self) private var model
    @State private var scrub: Double?

    var body: some View {
        if let info = model.cast {
            VStack(spacing: 16) {
                Image(systemName: info.isVideo ? "film" : "photo").font(.system(size: 40)).foregroundStyle(.orange)
                Text(headline(info)).font(.headline)
                if info.isVideo {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        let total = max(Double(info.duration), 1)
                        let shown = scrub ?? Double(info.livePosition)
                        VStack(spacing: 4) {
                            Slider(value: Binding(get: { min(shown, total) }, set: { scrub = $0 }), in: 0...total) { editing in
                                if !editing, let s = scrub {
                                    model.castSeek(to: Int64(s))
                                    scrub = nil
                                }
                            }
                            .disabled(info.duration == 0)
                            HStack {
                                Text(Self.clock(Int64(shown)))
                                Spacer()
                                Text(info.duration > 0 ? Self.clock(info.duration) : "--:--")
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 28) {
                        Key(symbol: "gobackward.10", pointSize: 24, label: "Back 10 seconds", onDown: { model.castSkip(seconds: -10) })
                            .frame(width: 64, height: 64)
                        Key(symbol: info.state == .playing ? "pause.fill" : "play.fill", pointSize: 28, accent: true,
                            label: info.state == .playing ? "Pause" : "Play", onDown: { model.castPlayPause() })
                            .frame(width: 76, height: 76)
                        Key(symbol: "goforward.10", pointSize: 24, label: "Forward 10 seconds", onDown: { model.castSkip(seconds: 10) })
                            .frame(width: 64, height: 64)
                    }
                }
                Button("Stop casting", role: .destructive) { model.castStop() }
            }
        }
    }

    private func headline(_ info: CastInfo) -> String {
        guard info.isVideo else {
            switch info.state {
            case .preparing, .noMedia: return "Sending to your TV…"
            case .error: return "The TV could not show this photo"
            default: return "Showing on your TV"
            }
        }
        switch info.state {
        case .preparing, .noMedia: return "Starting on your TV…"
        case .seeking: return "Seeking…"
        case .paused: return "Paused"
        case .done: return "Finished"
        case .error: return "The TV could not play this video"
        default: return "Playing on your TV"
        }
    }

    static func clock(_ ms: Int64) -> String {
        let s = max(0, ms / 1000)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
