import FireTVKit
import SwiftUI
import UIKit

// MARK: Choose a TV, then pair

struct ConnectFlow: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            DeviceList(onChoose: { d in
                model.choose(d)
                if model.pairing != .ready { path = ["pin"] }
            })
            .navigationDestination(for: String.self) { _ in PINStep() }
            .toolbar {
                if model.pairing == .ready {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        }
        .onAppear { if model.device != nil && model.pairing != .ready { path = ["pin"] } }
        .interactiveDismissDisabled(model.device == nil)
    }
}

struct DeviceList: View {
    @Environment(Model.self) private var model
    let onChoose: (FireTVDevice) -> Void
    @State private var found: [FireTVDevice] = []
    @State private var problem: String?
    @State private var scan = 0
    @State private var manual = ""

    var body: some View {
        List {
            Section {
                ForEach(found) { d in
                    Button { onChoose(d) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "tv").font(.title3).foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.name).font(.body.weight(.semibold))
                                Text(d.host).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if d.id == model.device?.id { Image(systemName: "checkmark").foregroundStyle(.orange) }
                        }
                    }
                    .foregroundStyle(.primary)
                }
                if found.isEmpty {
                    HStack(spacing: 12) {
                        if problem == nil { ProgressView() }
                        Text(problem ?? "Looking for Fire TV devices…").foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("On this Wi‑Fi")
            } footer: {
                Text("Your iPhone and the Fire TV must be on the same Wi‑Fi network.")
            }
            Section {
                HStack {
                    TextField("192.168.1.20", text: $manual)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit(connectManual)
                    Button("Connect", action: connectManual).disabled(!validHost)
                }
            } header: {
                Text("Or type its IP address")
            } footer: {
                Text("On the Fire TV: Settings → My Fire TV → About → Network.")
            }
        }
        .navigationTitle("Choose your Fire TV")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { Button { scan += 1 } label: { Image(systemName: "arrow.clockwise") } }
        }
        .task(id: scan) {
            found = []
            problem = nil
            for await e in FireTVDiscovery.events() {
                switch e {
                case .found(let d):
                    if let i = found.firstIndex(where: { $0.id == d.id }) { found[i] = d } else { found.append(d) }
                case .problem(let p):
                    problem = p
                }
            }
        }
    }

    private var trimmed: String { manual.trimmingCharacters(in: .whitespaces) }

    private var validHost: Bool {
        let s = trimmed
        guard !s.isEmpty, s.count <= 253, !s.hasPrefix("."), !s.hasPrefix("-"), !s.hasSuffix("."), !s.hasSuffix("-") else { return false }
        return s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" }
    }

    private func connectManual() {
        guard validHost else { return }
        onChoose(FireTVDevice(id: "ip:" + trimmed, name: trimmed, host: trimmed))
    }
}

struct PINStep: View {
    @Environment(Model.self) private var model
    @State private var pin = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 10)
            switch model.pairing {
            case .connecting:
                ProgressView().controlSize(.large)
                Text("Showing a PIN on \(model.device?.name ?? "your TV")…").foregroundStyle(.secondary)
            case .failed(let message):
                Image(systemName: "wifi.exclamationmark").font(.system(size: 44)).foregroundStyle(.orange)
                Text("Could not reach the TV: \(message).").multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("Try again") { model.requestPIN() }.buttonStyle(.borderedProminent)
            case .ready:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(.green)
                Text("Connected").font(.title2.bold())
            default:
                Image(systemName: "lock.display").font(.system(size: 44)).foregroundStyle(.orange)
                Text("Enter the PIN on your TV").font(.title2.bold())
                TextField("····", text: $pin)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 220)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.08)))
                    .focused($focused)
                    .onChange(of: pin) { _, v in
                        let digits = String(v.filter(\.isNumber).prefix(8))
                        if digits != v { pin = digits }
                        if digits.count == 4 { model.verify(digits) }
                    }
                if let error = model.pinError {
                    Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                HStack(spacing: 14) {
                    Button("Show PIN again") { pin = ""; model.requestPIN() }
                    Button {
                        model.verify(pin)
                    } label: {
                        if model.pairing == .verifying { ProgressView() } else { Text("Connect") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pin.count < 4 || model.pairing == .verifying)
                }
            }
            Spacer()
        }
        .padding(24)
        .navigationTitle(model.device?.name ?? "Pair")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { focused = true }
        .onChange(of: model.pinError) { _, e in if e != nil { pin = "" } }
    }
}

// MARK: Keyboard

struct KeyboardSheet: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var ignoreNext = false
    @State private var asked = false
    @FocusState private var focused: Bool

    /// `seed` is the text already in the TV's field, so edits here map to the right TV edits.
    init(seed: String) { _text = State(initialValue: seed) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                TextField("Type on your TV", text: $text)
                    .font(.title3)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.08)))
                    .focused($focused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    .onSubmit { dismiss() }
                    .onChange(of: text) { old, new in
                        if ignoreNext { ignoreNext = false; return }
                        model.syncText(old: old, new: new)
                    }
                HStack {
                    Button("Clear") { text = "" }.disabled(text.isEmpty)
                    Spacer()
                    Button { model.press(.backspace) } label: { Label("Delete on TV", systemImage: "delete.left") }
                }
                Text("Select a text field on the TV first. Text appears there as you type.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
            }
            .padding()
            .navigationTitle("Keyboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.height(250), .medium])
        .onAppear { model.keyboardOpen = true; focused = true }
        .onDisappear { model.keyboardOpen = false }
        .task {
            // Opened by hand: copy the TV field's text if it answers before the first keystroke.
            guard !asked, text.isEmpty else { return }
            asked = true
            guard let t = await model.tvKeyboard(), !t.isEmpty, text.isEmpty else { return }
            ignoreNext = true
            text = t
        }
    }
}

// MARK: Apps

struct AppsSheet: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                HStack(spacing: 12) {
                    quick("gearshape.fill", "TV Settings") { model.openSettings() }
                    quick("list.bullet.rectangle", "Live TV guide") { model.press(.epg) }
                }
                .padding(.horizontal)
                .padding(.top, 8)
                grid(model.apps.filter(\.installed))
                let suggested = model.apps.filter { !$0.installed }
                if !suggested.isEmpty {
                    Text("Suggested by your TV (not installed)")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                    grid(suggested).opacity(0.6)
                }
                if model.apps.isEmpty {
                    if model.appsLoading { ProgressView().padding(40) } else {
                        Text("No apps yet. Pull down to load them from the TV.").foregroundStyle(.secondary).padding(40)
                    }
                }
            }
            .refreshable { model.loadApps() }
            .navigationTitle("Apps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onAppear { model.loadApps() }
    }

    private func grid(_ apps: [FireTVApp]) -> some View {
        LazyVGrid(columns: columns, spacing: 16) {
            ForEach(apps) { app in
                Button {
                    model.openApp(app)
                    dismiss()
                } label: {
                    VStack(spacing: 6) {
                        AppIcon(app: app).frame(height: 62)
                        Text(app.name).font(.caption).lineLimit(1).foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding()
    }

    private func quick(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }
}

struct AppIcon: View {
    let app: FireTVApp
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(hue: Double(abs(app.id.hashValue % 360)) / 360, saturation: 0.45, brightness: 0.35))
            if let image {
                Image(uiImage: image).resizable().scaledToFit().padding(6)
            } else {
                Text(String(app.name.prefix(1))).font(.title.bold())
            }
        }
        .task(id: app.iconURL) { image = await IconCache.shared.image(app.iconURL) }
    }
}

@MainActor
final class IconCache {
    static let shared = IconCache()
    private let cache = NSCache<NSURL, UIImage>()

    func image(_ url: URL?) async -> UIImage? {
        guard let url, url.scheme?.hasPrefix("http") == true else { return nil }
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard let (data, _) = try? await URLSession.shared.data(from: url), let raw = UIImage(data: data) else { return nil }
        let ready = await raw.byPreparingForDisplay() ?? raw
        cache.setObject(ready, forKey: url as NSURL)
        return ready
    }
}

// MARK: Settings

struct SettingsSheet: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    let open: (Sheet) -> Void

    var body: some View {
        @Bindable var m = model
        NavigationStack {
            Form {
                Section("Control") {
                    Toggle("Touchpad instead of buttons", isOn: $m.touchpad)
                    Toggle("iPhone volume buttons control the TV", isOn: $m.volumeButtons)
                }
                Section("TV") {
                    Button("Wake the TV") { model.press(.wakeup) }
                    Button("Put the TV to sleep") { model.press(.sleep) }
                    Button("Open TV settings") { model.openSettings() }
                    Button("Live TV guide") { model.press(.epg) }
                }
                Section("Connection") {
                    LabeledContent("TV", value: model.device?.name ?? "None")
                    LabeledContent("Address", value: model.device?.host ?? "-")
                    Button("Choose another TV") { open(.connect) }
                    Button("Pair again", role: .destructive) {
                        model.unpair()
                        open(.connect)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
