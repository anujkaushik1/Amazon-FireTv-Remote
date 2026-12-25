import FireTVKit
import SwiftUI

@main
struct FireRemoteApp: App {
    @State private var model = Model()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .tint(.orange)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.scene(active: true) } else if phase == .background { model.scene(active: false) }
        }
    }
}

enum Sheet: Identifiable, Equatable {
    /// `keyboard` carries the text already in the TV's field (empty when opened by hand).
    case connect, keyboard(String), apps, settings, cast
    var id: Int {
        switch self {
        case .connect: 0
        case .keyboard: 1
        case .apps: 2
        case .settings: 3
        case .cast: 4
        }
    }
}

struct RootView: View {
    @Environment(Model.self) private var model
    @State private var sheet: Sheet?

    var body: some View {
        RemoteScreen(open: { sheet = $0 })
            .sheet(item: $sheet) { s in
                switch s {
                case .connect: ConnectFlow()
                case .keyboard(let seed): KeyboardSheet(seed: seed)
                case .apps: AppsSheet()
                case .settings: SettingsSheet(open: { sheet = $0 })
                case .cast: CastSheet()
                }
            }
            .onAppear { if model.device == nil || model.pairing != .ready { sheet = .connect } }
            .onChange(of: model.keyboardRequest) { _, _ in
                guard sheet == nil else { return }
                sheet = .keyboard(model.keyboardSeed)
            }
            .onChange(of: model.pairing) { _, p in
                if p == .ready, sheet == .connect { sheet = nil }
                if p == .needsPIN || p == .connecting, sheet == nil { sheet = .connect }
            }
    }
}

struct RemoteScreen: View {
    @Environment(Model.self) private var model
    let open: (Sheet) -> Void

    var body: some View {
        let on = model.pairing == .ready
        GeometryReader { g in
            let w = g.size.width
            let pad = min(w - 64, g.size.height * 0.38, 320)
            VStack(spacing: 0) {
                header
                Spacer(minLength: 4)
                HStack {
                    key("arrow.uturn.backward", "Back", on) { model.press(.back) }
                    Spacer()
                    Key(symbol: "house.fill", label: "Home", enabled: on,
                        onDown: { model.press(.home) },
                        onLong: { model.homeLongBegan() },
                        onLongUp: { model.homeLongEnded() })
                        .frame(width: 64, height: 64)
                    Spacer()
                    key("line.3.horizontal", "Menu", on) { model.press(.menu) }
                }
                .padding(.horizontal, 6)
                Spacer(minLength: 4)
                modePicker
                Spacer(minLength: 4)
                Group {
                    if model.touchpad {
                        TouchPad(enabled: on, onMove: { d in
                            switch d {
                            case .up: model.press(.up)
                            case .down: model.press(.down)
                            case .left: model.press(.left)
                            case .right: model.press(.right)
                            }
                        }, onTap: { model.select() })
                        .frame(width: w - 48, height: pad)
                    } else {
                        DPad(size: pad, enabled: on)
                    }
                }
                Spacer(minLength: 4)
                HStack {
                    Key(symbol: "backward.fill", label: "Rewind", enabled: on, onDown: { model.scan(.back) })
                        .frame(width: 64, height: 64)
                    Spacer()
                    key("playpause.fill", "Play or pause", on) { model.playPause() }
                    Spacer()
                    Key(symbol: "forward.fill", label: "Fast forward", enabled: on, onDown: { model.scan(.forward) })
                        .frame(width: 64, height: 64)
                }
                .padding(.horizontal, 6)
                Spacer(minLength: 4)
                HStack(spacing: 12) {
                    Key(symbol: "minus", pointSize: 24, shape: .capsule, label: "Volume down", enabled: on,
                        onDown: { model.press(.volumeDown) }, onRepeat: { model.tick(.volumeDown) })
                    key("speaker.slash.fill", "Mute", on) { model.press(.mute) }
                    MicKey(enabled: on)
                    Key(symbol: "plus", pointSize: 24, shape: .capsule, label: "Volume up", enabled: on,
                        onDown: { model.press(.volumeUp) }, onRepeat: { model.tick(.volumeUp) })
                }
                .frame(height: 64)
                Spacer(minLength: 6)
            }
            .padding(.horizontal, 24)
            .frame(width: w, height: g.size.height)
        }
        .background {
            ZStack {
                LinearGradient(colors: [Color(white: 0.09), Color(white: 0.03)], startPoint: .top, endPoint: .bottom)
                VolumeViewHost(hardware: model.hardware).frame(width: 1, height: 1).opacity(0.011)
            }
            .ignoresSafeArea()
        }
        .overlay(alignment: .top) {
            if let text = model.banner {
                Text(text)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: model.banner)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Button { open(.connect) } label: {
                HStack(spacing: 8) {
                    Circle().fill(statusColor).frame(width: 9, height: 9)
                    Text(model.device?.name ?? "Choose a Fire TV").font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                    Image(systemName: "chevron.down").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                }
                .padding(.vertical, 10)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 4)
            headerButton(model.cast == nil ? "tv.and.mediabox" : "tv.and.mediabox.fill", "Cast photos and videos") { open(.cast) }
                .foregroundStyle(model.cast == nil ? Color.primary : Color.orange)
            headerButton("square.grid.2x2.fill", "Apps") { open(.apps) }
            headerButton("keyboard", "Keyboard") { open(.keyboard("")) }
            headerButton("gearshape.fill", "Settings") { open(.settings) }
            Key(symbol: "power", pointSize: 17, label: "Sleep. Hold to wake.", enabled: model.pairing == .ready,
                onDown: {}, onLong: { model.press(.wakeup) }, onTap: { model.press(.sleep) })
                .frame(width: 40, height: 40)
        }
        .frame(height: 52)
    }

    private var modePicker: some View {
        @Bindable var m = model
        return Picker("Mode", selection: $m.touchpad) {
            Text("Buttons").tag(false)
            Text("Touchpad").tag(true)
        }
        .pickerStyle(.segmented)
        .frame(width: 200)
    }

    private var statusColor: Color {
        if model.pairing != .ready { return .gray }
        switch model.linkState {
        case .ready: return .green
        case .connecting, .idle: return .yellow
        case .unreachable: return .red
        }
    }

    private func key(_ symbol: String, _ label: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Key(symbol: symbol, label: label, enabled: on, onDown: action).frame(width: 64, height: 64)
    }

    private func headerButton(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).frame(width: 36, height: 40)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct DPad: View {
    @Environment(Model.self) private var model
    let size: CGFloat
    let enabled: Bool

    var body: some View {
        ZStack {
            Circle().fill(Color.white.opacity(0.07))
            Circle().strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
            arrow(.up, "chevron.up").offset(y: -size * 0.33)
            arrow(.down, "chevron.down").offset(y: size * 0.33)
            arrow(.left, "chevron.left").offset(x: -size * 0.33)
            arrow(.right, "chevron.right").offset(x: size * 0.33)
            Key(title: "OK", pointSize: 22, label: "Select", enabled: enabled, onDown: { model.select() })
                .frame(width: size * 0.36, height: size * 0.36)
        }
        .frame(width: size, height: size)
    }

    private func arrow(_ k: RemoteKey, _ symbol: String) -> some View {
        Key(symbol: symbol, pointSize: 26, shape: .bare, label: "\(k)", enabled: enabled,
            onDown: { model.press(k) }, onRepeat: { model.tick(k) })
            .frame(width: size * 0.3, height: size * 0.3)
    }
}

struct MicKey: View {
    @Environment(Model.self) private var model
    let enabled: Bool
    @State private var pulse = false

    var body: some View {
        Key(symbol: "mic.fill", pointSize: 24, accent: true, label: "Hold to talk", enabled: enabled,
            onDown: { model.voiceDown() }, onUp: { model.voiceUp() })
            .frame(width: 64, height: 64)
            .overlay {
                if model.listening {
                    Circle().stroke(Color.orange, lineWidth: 3)
                        .scaleEffect(pulse ? 1.35 : 1)
                        .opacity(pulse ? 0 : 0.9)
                        .allowsHitTesting(false)
                        .onAppear { withAnimation(.easeOut(duration: 0.9).repeatForever(autoreverses: false)) { pulse = true } }
                        .onDisappear { pulse = false }
                }
            }
    }
}
