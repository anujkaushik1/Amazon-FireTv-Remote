import SwiftUI
import UIKit

enum KeyShape { case circle, capsule, rounded, bare }

/// A button that acts on touch-down, inside `touchesBegan`, before any drawing or haptics.
final class KeyControl: UIView {
    var onDown: (() -> Void)?
    var onRepeat: (() -> Bool)?
    var onLong: (() -> Void)?
    /// After release: `onLongUp` only if the long press fired, `onTap` only if it did not. `onUp` always.
    var onLongUp: (() -> Void)?
    var onTap: (() -> Void)?
    var onUp: (() -> Void)?
    var shape: KeyShape = .circle { didSet { applyColors() } }
    var tint = UIColor.white { didSet { icon.tintColor = tint; text.textColor = tint } }
    var accent = false { didSet { applyColors() } }

    private let icon = UIImageView()
    private let text = UILabel()
    private var isDown = false
    private var longFired = false
    private var repeatTimer: Timer?
    private var longTimer: Timer?
    private let impact = UIImpactFeedbackGenerator(style: .light)
    private let heavy = UIImpactFeedbackGenerator(style: .medium)
    private let selection = UISelectionFeedbackGenerator()

    init() {
        super.init(frame: .zero)
        isMultipleTouchEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .button
        layer.cornerCurve = .continuous
        icon.contentMode = .center
        icon.tintColor = .white
        text.textAlignment = .center
        text.textColor = .white
        text.font = .systemFont(ofSize: 20, weight: .semibold)
        addSubview(icon)
        addSubview(text)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func set(symbol: String?, title: String?, pointSize: CGFloat) {
        icon.image = symbol.flatMap { UIImage(systemName: $0, withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)) }
        text.text = title
        text.font = .systemFont(ofSize: pointSize * 0.9, weight: .bold)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        icon.frame = bounds
        text.frame = bounds
        switch shape {
        case .circle, .capsule, .bare: layer.cornerRadius = min(bounds.width, bounds.height) / 2
        case .rounded: layer.cornerRadius = 20
        }
    }

    private var restColor: UIColor {
        switch shape {
        case .bare: return .clear
        default: return accent ? UIColor.systemOrange.withAlphaComponent(0.9) : UIColor(white: 1, alpha: 0.10)
        }
    }

    private var pressedColor: UIColor { accent ? UIColor.systemOrange : UIColor(white: 1, alpha: shape == .bare ? 0.16 : 0.26) }

    private func applyColors() { backgroundColor = isDown ? pressedColor : restColor }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !isDown else { return }
        isDown = true
        longFired = false
        onDown?()
        backgroundColor = pressedColor
        impact.impactOccurred(intensity: 0.75)
        impact.prepare()
        if onRepeat != nil {
            let t = Timer(timeInterval: 0.33, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.beginRepeat() } }
            RunLoop.main.add(t, forMode: .common)
            repeatTimer = t
        }
        if onLong != nil {
            let t = Timer(timeInterval: 0.6, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isDown else { return }
                    self.longFired = true
                    self.heavy.impactOccurred()
                    self.onLong?()
                }
            }
            RunLoop.main.add(t, forMode: .common)
            longTimer = t
        }
    }

    private func beginRepeat() {
        guard isDown else { return }
        selection.prepare()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isDown else { return }
                if self.onRepeat?() == true { self.selection.selectionChanged() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        repeatTimer = t
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { release() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { release() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { release() } else { impact.prepare() }
    }

    func release() {
        guard isDown else { return }
        isDown = false
        repeatTimer?.invalidate()
        repeatTimer = nil
        longTimer?.invalidate()
        longTimer = nil
        backgroundColor = restColor
        onUp?()
        if longFired { onLongUp?() } else { onTap?() }
        longFired = false
    }

    override func accessibilityActivate() -> Bool {
        onDown?()
        onUp?()
        onTap?()
        return true
    }
}

struct Key: UIViewRepresentable {
    var symbol: String?
    var title: String?
    var pointSize: CGFloat = 22
    var shape: KeyShape = .circle
    var accent = false
    var label: String
    var enabled = true
    var onDown: () -> Void
    var onRepeat: (() -> Bool)?
    var onLong: (() -> Void)?
    var onLongUp: (() -> Void)?
    var onTap: (() -> Void)?
    var onUp: (() -> Void)?

    func makeUIView(context: Context) -> KeyControl {
        let v = KeyControl()
        v.set(symbol: symbol, title: title, pointSize: pointSize)
        return v
    }

    func updateUIView(_ v: KeyControl, context: Context) {
        v.shape = shape
        v.accent = accent
        v.onDown = onDown
        v.onRepeat = onRepeat
        v.onLong = onLong
        v.onLongUp = onLongUp
        v.onTap = onTap
        v.onUp = onUp
        v.accessibilityLabel = label
        if v.isUserInteractionEnabled != enabled {
            if !enabled { v.release() }
            v.isUserInteractionEnabled = enabled
        }
    }
}

/// Swipe to move focus (one step per 34 pt, flicks add steps), tap to select.
final class TouchPadControl: UIView {
    var onMove: ((Direction) -> Void)?
    var onTap: (() -> Void)?
    enum Direction { case up, down, left, right }

    private let step: CGFloat = 34
    private var last: CGPoint = .zero
    private var acc: CGPoint = .zero
    private var axis = 0
    private var moved = false
    private var began: TimeInterval = 0
    private var samples: [(CGPoint, TimeInterval)] = []
    private let tick = UISelectionFeedbackGenerator()
    private let tap = UIImpactFeedbackGenerator(style: .light)
    private let hint = UILabel()

    init() {
        super.init(frame: .zero)
        isMultipleTouchEnabled = false
        backgroundColor = UIColor(white: 1, alpha: 0.06)
        layer.cornerRadius = 28
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor(white: 1, alpha: 0.08).cgColor
        hint.text = "Swipe to move · Tap to select"
        hint.textColor = UIColor(white: 1, alpha: 0.28)
        hint.font = .systemFont(ofSize: 14, weight: .medium)
        hint.textAlignment = .center
        addSubview(hint)
        isAccessibilityElement = true
        accessibilityLabel = "Touchpad"
        accessibilityTraits = .allowsDirectInteraction
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        hint.frame = CGRect(x: 0, y: bounds.height - 34, width: bounds.width, height: 20)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first else { return }
        last = t.location(in: self)
        acc = .zero
        axis = 0
        moved = false
        began = t.timestamp
        samples = [(last, t.timestamp)]
        tick.prepare()
        backgroundColor = UIColor(white: 1, alpha: 0.09)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first else { return }
        let p = t.location(in: self)
        acc.x += p.x - last.x
        acc.y += p.y - last.y
        last = p
        samples.append((p, t.timestamp))
        if samples.count > 6 { samples.removeFirst(samples.count - 6) }
        if axis == 0 && hypot(acc.x, acc.y) > 10 {
            axis = abs(acc.x) > abs(acc.y) ? 1 : 2
            moved = true
        }
        if axis == 1 {
            acc.y = 0
            while acc.x >= step { emit(.right); acc.x -= step }
            while acc.x <= -step { emit(.left); acc.x += step }
        } else if axis == 2 {
            acc.x = 0
            while acc.y >= step { emit(.down); acc.y -= step }
            while acc.y <= -step { emit(.up); acc.y += step }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        backgroundColor = UIColor(white: 1, alpha: 0.06)
        guard let t = touches.first else { return }
        if !moved && t.timestamp - began < 0.4 {
            tap.impactOccurred()
            onTap?()
            return
        }
        // Flick: extra steps from the speed in the last 60 ms before the lift, lift point included.
        // A finger that stopped before lifting gives no extra steps.
        samples.append((t.location(in: self), t.timestamp))
        let recent = samples.filter { t.timestamp - $0.1 <= 0.06 }
        guard axis != 0, recent.count >= 2, let first = recent.first, let lastSample = recent.last, lastSample.1 - first.1 > 0.008 else { return }
        let dt = lastSample.1 - first.1
        let v = axis == 1 ? (lastSample.0.x - first.0.x) / dt : (lastSample.0.y - first.0.y) / dt
        let extra = min(Int(abs(v) / 900), 6)
        guard extra > 0 else { return }
        let dir: Direction = axis == 1 ? (v > 0 ? .right : .left) : (v > 0 ? .down : .up)
        for _ in 0..<extra { emit(dir) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        backgroundColor = UIColor(white: 1, alpha: 0.06)
    }

    private func emit(_ d: Direction) {
        onMove?(d)
        tick.selectionChanged()
    }
}

struct TouchPad: UIViewRepresentable {
    var enabled: Bool
    var onMove: (TouchPadControl.Direction) -> Void
    var onTap: () -> Void

    func makeUIView(context: Context) -> TouchPadControl { TouchPadControl() }

    func updateUIView(_ v: TouchPadControl, context: Context) {
        v.onMove = onMove
        v.onTap = onTap
        v.isUserInteractionEnabled = enabled
    }
}
