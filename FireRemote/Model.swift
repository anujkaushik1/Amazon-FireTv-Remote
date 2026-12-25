import AVFoundation
import FireTVKit
import Foundation
import Observation
import Security
import UIKit

enum Pairing: Equatable {
    case none, connecting, needsPIN, verifying, ready
    case failed(String)
}

@MainActor @Observable
final class Model {
    private(set) var device: FireTVDevice?
    private(set) var linkState: LinkState = .idle
    private(set) var pairing: Pairing = .none
    private(set) var pinError: String?
    private(set) var banner: String?
    private(set) var apps: [FireTVApp] = []
    private(set) var appsLoading = false
    private(set) var listening = false
    /// Goes up by one each time the TV shows its keyboard after an OK press.
    private(set) var keyboardRequest = 0
    @ObservationIgnored private(set) var keyboardSeed = ""
    @ObservationIgnored var keyboardOpen = false
    var touchpad: Bool { didSet { UserDefaults.standard.set(touchpad, forKey: "touchpad") } }
    var volumeButtons: Bool {
        didSet {
            UserDefaults.standard.set(volumeButtons, forKey: "volumeButtons")
            if volumeButtons && active { hardware.activate() } else { hardware.deactivate() }
        }
    }

    @ObservationIgnored private(set) var link: FireTVLink?
    /// Second connection for slow or background requests (apps list, keyboard checks).
    /// Key presses on `link` never wait behind them (HTTP/1.1 answers in order).
    @ObservationIgnored private var aux: FireTVLink?
    @ObservationIgnored private var keyboardCheck: Task<Void, Never>?
    /// Last known TV keyboard state. The phone keyboard opens only when it turns visible.
    @ObservationIgnored private var tvKeyboardVisible = false
    @ObservationIgnored private var homeHeldAt: ContinuousClock.Instant?

    // Cast state (functions in Cast.swift).
    var cast: CastInfo?
    var castBusy: String?
    var castError: String?
    @ObservationIgnored var castPlayerKey = ""
    @ObservationIgnored var castPlayer: CastPlayer?
    @ObservationIgnored let media = MediaServer()
    @ObservationIgnored var castPoll: Task<Void, Never>?
    @ObservationIgnored var castJob = 0
    @ObservationIgnored var castBackground: UIBackgroundTaskIdentifier = .invalid
    /// Connection to the Fire Remote Receiver app on the TV (plays video and photos on every Fire OS).
    @ObservationIgnored var receiver: ReceiverPlayer?
    /// The current cast plays on the receiver (status pushed), not on the built-in player (status polled).
    @ObservationIgnored var castViaReceiver = false
    @ObservationIgnored var castLoadID = 0
    /// A TV where the receiver did not answer even after an open request: later casts skip the open.
    @ObservationIgnored var receiverMissingHost: String?
    @ObservationIgnored private var token: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    @ObservationIgnored private var rediscovering = false
    @ObservationIgnored private var voice: VoiceStream?
    @ObservationIgnored private var voiceEpoch = 0
    @ObservationIgnored private let mic = MicCapture()
    @ObservationIgnored let hardware = HardwareVolume()
    @ObservationIgnored private(set) var active = true

    init() {
        let d = UserDefaults.standard
        touchpad = d.bool(forKey: "touchpad")
        volumeButtons = d.object(forKey: "volumeButtons") as? Bool ?? true
        if let data = d.data(forKey: "device"), let dev = try? JSONDecoder().decode(FireTVDevice.self, from: data) {
            device = dev
            token = Keychain.get(dev.id)
            if let cached = d.data(forKey: "apps." + dev.id), let list = try? JSONDecoder().decode([CachedApp].self, from: cached) {
                apps = list.map { FireTVApp(id: $0.id, name: $0.name, iconURL: $0.icon, installed: $0.installed ?? true) }
            }
            connect(dev)
            pairing = token == nil ? .needsPIN : .ready
        }
        hardware.onStep = { [weak self] up in self?.volumeStep(up) }
        #if DEBUG
        selfTest()
        #endif
    }

    #if DEBUG
    /// Debug-only launch hook: -selftest-host <ip> [-selftest-pin <pin>] [-selftest-keys a,b,c]
    private func selfTest() {
        let d = UserDefaults.standard
        guard let host = d.string(forKey: "selftest-host") else { return }
        let pin = d.string(forKey: "selftest-pin")
        let keys = (d.string(forKey: "selftest-keys") ?? "").split(separator: ",").compactMap { RemoteKey(rawValue: String($0)) }
        Task {
            Keychain.delete("ip:" + host)
            self.choose(FireTVDevice(id: "ip:" + host, name: host, host: host))
            while self.pairing == .connecting { try? await Task.sleep(for: .milliseconds(50)) }
            if let pin { self.verify(pin) }
            while self.pairing == .verifying { try? await Task.sleep(for: .milliseconds(50)) }
            print("SELFTEST pairing=\(self.pairing)")
            for k in keys { if k == .select { self.select() } else { self.press(k) } }
            self.syncText(old: "", new: "hi")
            self.syncText(old: "hi", new: "hey")
            try? await Task.sleep(for: .milliseconds(800))
            print("SELFTEST link=\(self.linkState) apps=\(self.apps.count) pending=\(self.link?.pendingCount ?? -1) keyboardRequest=\(self.keyboardRequest) seed=\(self.keyboardSeed)")
            if let castPort = d.string(forKey: "selftest-castport").flatMap(UInt16.init), var dev = self.device {
                dev.castPort = castPort
                self.update(dev)
                let file = castDirectory.appendingPathComponent("selftest.mp4")
                try? FileManager.default.createDirectory(at: castDirectory, withIntermediateDirectories: true)
                try? Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: file)
                let t0 = ContinuousClock.now
                await self.castFile(file, mime: "video/mp4", title: "Selftest", isVideo: true)
                print("SELFTEST cast sent via=\(self.castViaReceiver ? "receiver" : "builtin") in \(ContinuousClock.now - t0)")
                try? await Task.sleep(for: .milliseconds(2500))
                print("SELFTEST cast state=\(String(describing: self.cast?.state)) pos=\(self.cast?.livePosition ?? -1) dur=\(self.cast?.duration ?? -1) error=\(self.castError ?? "-")")
                self.castSkip(seconds: 10)
                self.castPlayPause()
                try? await Task.sleep(for: .milliseconds(1500))
                print("SELFTEST cast after skip+pause state=\(String(describing: self.cast?.state)) pos=\(self.cast?.livePosition ?? -1)")
                try? await Task.sleep(for: .seconds(6))
                self.castStop()
                print("SELFTEST cast stopped")
            }
            if d.bool(forKey: "selftest-voice") {
                self.voiceDown()
                print("SELFTEST voice listening=\(self.listening)")
                try? await Task.sleep(for: .milliseconds(1500))
                self.voiceUp()
                print("SELFTEST voice stopped")
            }
        }
    }
    #endif

    // MARK: Commands (main thread, no awaits, no observable writes)

    func press(_ k: RemoteKey) { link?.press(k) }
    func tick(_ k: RemoteKey) -> Bool { link?.pressIfIdle(k) ?? false }
    func hold(_ k: RemoteKey, _ phase: KeyPhase) { link?.hold(k, phase) }

    /// Home held: the TV gets keyDown now and keyUp at release, at least 0.8 s later, so it sees a long press.
    func homeLongBegan() {
        homeHeldAt = .now
        link?.hold(.home, .down)
    }

    func homeLongEnded() {
        let held = homeHeldAt.map { ContinuousClock.now - $0 } ?? .seconds(1)
        homeHeldAt = nil
        let l = link
        if held >= .milliseconds(800) { l?.hold(.home, .up); return }
        Task { try? await Task.sleep(for: .milliseconds(800) - held); l?.hold(.home, .up) }
    }
    func playPause() { link?.playPause() }
    func scan(_ d: ScanDirection) { link?.scan(d) }
    func openApp(_ app: FireTVApp) { link?.openApp(app.id) }
    func openSettings() { link?.openSettings() }

    /// OK / select. If this focuses a text field, the TV shows its keyboard and the phone keyboard opens.
    func select() {
        link?.press(.select)
        guard pairing == .ready, !keyboardOpen, aux != nil else { return }
        keyboardCheck?.cancel()
        keyboardCheck = Task { [weak self] in
            for delay in [450, 900] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, !Task.isCancelled, !self.keyboardOpen else { return }
                guard let probe = await self.keyboardProbe(), !Task.isCancelled else { continue }
                let wasVisible = self.tvKeyboardVisible
                self.tvKeyboardVisible = probe.visible
                guard probe.visible else { continue }
                // Already visible before (the user closed the phone keyboard): do not open it again.
                guard !wasVisible, !self.keyboardOpen else { return }
                self.keyboardSeed = probe.text
                self.keyboardRequest += 1
                return
            }
        }
    }

    /// The text in the TV's keyboard when the TV shows its keyboard, else nil.
    func tvKeyboard() async -> String? {
        guard let probe = await keyboardProbe() else { return nil }
        tvKeyboardVisible = probe.visible
        return probe.visible ? probe.text : nil
    }

    /// The TV keyboard state, or nil when the TV did not answer usefully.
    private func keyboardProbe() async -> (visible: Bool, text: String)? {
        guard let aux, pairing == .ready else { return nil }
        return await withCheckedContinuation { c in
            aux.keyboardState { r in
                guard case .success(let resp) = r, let o = resp.json as? [String: Any] else { return c.resume(returning: nil) }
                let state = (o["state"] as? String)?.lowercased()
                let shown = state == "visible" || state == "shown" || (o["visible"] as? Bool) == true
                c.resume(returning: (shown, o["text"] as? String ?? ""))
            }
        }
    }

    private func volumeStep(_ up: Bool) {
        guard pairing == .ready, let link else { return }
        if link.pendingCount < 3 { link.press(up ? .volumeUp : .volumeDown) }
    }

    /// Sends the edit from `old` to `new` as backspaces plus appended text.
    func syncText(old: String, new: String) {
        guard let link else { return }
        let a = Array(old), b = Array(new)
        var p = 0
        while p < a.count && p < b.count && a[p] == b[p] { p += 1 }
        for _ in 0..<(a.count - p) { link.deleteBackward() }
        if p < b.count { link.type(String(b[p...])) }
    }

    // MARK: Devices and pairing

    func choose(_ dev: FireTVDevice) {
        generation += 1
        device = dev
        pinError = nil
        if let data = try? JSONEncoder().encode(dev) { UserDefaults.standard.set(data, forKey: "device") }
        token = Keychain.get(dev.id)
        apps = []
        connect(dev)
        if token != nil { pairing = .ready; loadApps() } else { requestPIN() }
    }

    func requestPIN() {
        guard let link else { return }
        pairing = .connecting
        pinError = nil
        let g = generation
        link.wake()
        link.showPIN(friendlyName: "Fire Remote") { [weak self] r in
            Task { @MainActor in
                guard let self, g == self.generation else { return }
                switch r {
                case .success: self.pairing = .needsPIN
                case .failure(let e): self.pairing = .failed(Self.message(e))
                }
            }
        }
    }

    func verify(_ pin: String) {
        guard let link, let dev = device, pairing != .verifying else { return }
        pairing = .verifying
        pinError = nil
        let g = generation
        link.verifyPIN(pin) { [weak self] r in
            Task { @MainActor in
                guard let self, g == self.generation else { return }
                switch r {
                case .success(let t):
                    Keychain.set(t, for: dev.id)
                    self.token = t
                    self.aux?.setToken(t)
                    self.pairing = .ready
                    self.loadApps()
                case .failure(.unauthorized), .failure(.http), .failure(.badResponse):
                    self.pairing = .needsPIN
                    self.pinError = "That PIN did not work. Check the TV and try again."
                case .failure(let e):
                    self.pairing = .failed(Self.message(e))
                }
            }
        }
    }

    func unpair() {
        guard let dev = device else { return }
        Keychain.delete(dev.id)
        token = nil
        link?.setToken(nil)
        aux?.setToken(nil)
        pairing = .needsPIN
        requestPIN()
    }

    private func connect(_ dev: FireTVDevice) {
        // A new generation: callbacks and events of the old links are ignored from here on.
        generation += 1
        link?.stop()
        aux?.stop()
        keyboardCheck?.cancel()
        appsLoading = false
        tvKeyboardVisible = false
        aux = FireTVLink(host: dev.host, token: token, linger: 20) { _ in }  // opens on first use
        let g = generation
        let l = FireTVLink(host: dev.host, token: token) { [weak self] event in
            Task { @MainActor in
                guard let self, g == self.generation else { return }
                self.handle(event)
            }
        }
        link = l
        linkState = .idle
        if active { l.start() }
    }

    private func handle(_ e: LinkEvent) {
        switch e {
        case .state(let s):
            linkState = s
            if s == .unreachable { rediscover() }
        case .unauthorized:
            guard pairing == .ready else { return }
            unpair()
            flash("The TV asked to pair again.")
        case .rejected(let code):
            flash("The TV refused that command (\(code)).")
        }
    }

    /// The TV's address can change (DHCP). Find it again by its Bonjour ID.
    private func rediscover() {
        guard !rediscovering, let dev = device, !dev.id.hasPrefix("ip:") else { return }
        rediscovering = true
        let g = generation
        Task {
            let found: FireTVDevice? = await withTaskGroup(of: FireTVDevice?.self) { group in
                group.addTask {
                    for await e in FireTVDiscovery.events() { if case .found(let d) = e, d.id == dev.id { return d } }
                    return nil
                }
                group.addTask { try? await Task.sleep(for: .seconds(6)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            self.rediscovering = false
            guard g == self.generation else { return }
            if let found, found.host != dev.host {
                var d = dev
                d.host = found.host
                d.castPort = found.castPort ?? d.castPort
                d.castSecurePort = found.castSecurePort ?? d.castSecurePort
                self.device = d
                if let data = try? JSONEncoder().encode(d) { UserDefaults.standard.set(data, forKey: "device") }
                self.connect(d)
                // A PIN request or check on the old address is lost: ask the TV again.
                if self.pairing == .connecting || self.pairing == .verifying { self.requestPIN() }
            }
        }
    }

    // MARK: Apps

    func loadApps() {
        guard let link, let dev = device, pairing == .ready, !appsLoading else { return }
        appsLoading = true
        let g = generation
        (aux ?? link).apps { [weak self] r in
            Task { @MainActor in
                guard let self, g == self.generation else { return }
                self.appsLoading = false
                switch r {
                case .success(let list):
                    self.apps = list
                    let cached = list.map { CachedApp(id: $0.id, name: $0.name, icon: $0.iconURL, installed: $0.installed) }
                    if let data = try? JSONEncoder().encode(cached) { UserDefaults.standard.set(data, forKey: "apps." + dev.id) }
                case .failure(let e):
                    self.flash("Could not load apps (\(Self.message(e))).")
                }
            }
        }
    }

    // MARK: Voice

    func voiceDown() {
        guard let link, let dev = device, pairing == .ready, !listening else { return }
        switch AVAudioApplication.shared.recordPermission {
        case .undetermined:
            AVAudioApplication.requestRecordPermission { _ in }
            return
        case .denied:
            flash("Allow the microphone in Settings → Fire Remote.")
            return
        default:
            break
        }
        hardware.deactivate()
        let stream = VoiceStream()
        voice = stream
        listening = true
        voiceEpoch += 1
        let ve = voiceEpoch
        // Capture starts in the background; audio buffers in `stream` until the socket opens.
        mic.start({ stream.send($0) }, failed: { [weak self] in
            Task { @MainActor in
                guard let self, self.voiceEpoch == ve, self.listening else { return }
                self.voiceUp()
                self.flash("The microphone is not available.")
            }
        })
        let host = dev.host, t = token
        link.voice(start: true) { [weak self] r in
            Task { @MainActor in
                switch r {
                case .success: stream.open(host: host, token: t)
                case .failure(let e):
                    guard let self, self.voiceEpoch == ve, self.listening else { return }
                    self.voiceUp()
                    self.flash("Voice did not start (\(Self.message(e))).")
                }
            }
        }
    }

    func voiceUp() {
        guard listening else { return }
        listening = false
        mic.stop()
        voice?.close()
        voice = nil
        link?.voice(start: false) { _ in }
        if volumeButtons && active { hardware.activate() }
    }

    // MARK: Lifecycle

    func scene(active: Bool) {
        self.active = active
        if active {
            link?.start()
            if volumeButtons { hardware.activate() }
        } else {
            voiceUp()
            keyboardCheck?.cancel()
            hardware.deactivate()
            link?.stop()
            aux?.stop()
        }
        castScene(active: active)
    }

    /// Saves a changed device (new address or cast port).
    func update(_ d: FireTVDevice) {
        guard d.id == device?.id else { return }
        device = d
        if let data = try? JSONEncoder().encode(d) { UserDefaults.standard.set(data, forKey: "device") }
    }

    func flash(_ text: String) {
        banner = text
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.banner = nil
        }
    }

    static func message(_ e: FireTVError) -> String {
        switch e {
        case .unreachable, .timeout: return "the TV did not answer. Check that it is on and on the same Wi‑Fi"
        case .unauthorized: return "the TV refused this phone"
        case .cancelled: return "cancelled"
        case .badResponse: return "unexpected reply from the TV"
        case .refused: return "the TV's player refused it"
        case .http(let code): return "HTTP \(code)"
        }
    }
}

private struct CachedApp: Codable {
    let id: String
    let name: String
    let icon: URL?
    let installed: Bool?
}

enum Keychain {
    private static let service = "FireRemote.token"

    static func get(_ account: String) -> String? {
        var out: CFTypeRef?
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let data = Data(value.utf8)
        if SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func delete(_ account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] as CFDictionary)
    }
}
