@preconcurrency import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

/// Captures the microphone as 16 kHz mono Int16 PCM, the format the TV's voice socket takes.
final class MicCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var running = false

    struct Unavailable: Error {}

    private final class Fed: @unchecked Sendable { var done = false }

    func start(_ sink: @escaping @Sendable (Data) -> Void) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default, options: [])
        try? session.setPreferredSampleRate(16_000)
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, let converter = AVAudioConverter(from: inFormat, to: format) else { throw Unavailable() }
        let outFormat = format
        let ratio = 16_000 / inFormat.sampleRate
        let conv = converter
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            let fed = Fed()
            nonisolated(unsafe) let source = buffer
            var error: NSError?
            conv.convert(to: out, error: &error) { _, status in
                if fed.done { status.pointee = .noDataNow; return nil }
                fed.done = true
                status.pointee = .haveData
                return source
            }
            guard error == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return }
            sink(Data(bytes: ch[0], count: Int(out.frameLength) * 2))
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        running = true
    }

    func stop() {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Turns the iPhone's side volume buttons into TV volume steps while the app is open.
/// The phone's own volume is held at a middle value so every press is seen.
@MainActor
final class HardwareVolume {
    var onStep: ((Bool) -> Void)?
    weak var volumeView: MPVolumeView?
    private var observation: NSKeyValueObservation?
    private var baseline: Float = 0.5
    private var original: Float?
    private(set) var isActive = false

    func activate() {
        guard !isActive else { return }
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.ambient, options: [.mixWithOthers])
            try s.setActive(true)
        } catch { return }
        isActive = true
        original = s.outputVolume
        baseline = min(max(s.outputVolume, 0.2), 0.8)
        if baseline != s.outputVolume { setSystemVolume(baseline) }
        observation = s.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let v = change.newValue else { return }
            Task { @MainActor in self?.changed(v) }
        }
    }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        observation = nil
        if let original { setSystemVolume(original) }
        original = nil
    }

    private func changed(_ v: Float) {
        guard isActive, abs(v - baseline) > 0.001 else { return }
        onStep?(v > baseline)
        setSystemVolume(baseline)
    }

    private func setSystemVolume(_ v: Float) {
        guard let slider = volumeView?.subviews.lazy.compactMap({ $0 as? UISlider }).first else { return }
        DispatchQueue.main.async { slider.value = v }
    }
}

/// A hidden system volume view. Its presence hides the volume HUD and lets the app reset the level.
struct VolumeViewHost: UIViewRepresentable {
    let hardware: HardwareVolume
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        v.alpha = 0.011
        v.isUserInteractionEnabled = false
        hardware.volumeView = v
        return v
    }
    func updateUIView(_ v: MPVolumeView, context: Context) { hardware.volumeView = v }
}
