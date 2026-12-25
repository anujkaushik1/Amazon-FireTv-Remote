@preconcurrency import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

/// Every AVAudioSession and AVAudioEngine call runs on this serial queue, in order.
/// CoreAudio calls can block for hundreds of milliseconds; the main thread never waits on them.
let audioQueue = DispatchQueue(label: "FireRemoteAudio", qos: .userInitiated)

/// Captures the microphone as 16 kHz mono Int16 PCM, the format the TV's voice socket takes.
final class MicCapture: @unchecked Sendable {
    // Touched only on audioQueue.
    private var engine: AVAudioEngine?
    private var running = false
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    private struct Unavailable: Error {}
    private final class Fed: @unchecked Sendable { var done = false }

    /// Starts capture in the background. `failed` runs on audioQueue if the microphone cannot start.
    func start(_ sink: @escaping @Sendable (Data) -> Void, failed: @escaping @Sendable () -> Void) {
        audioQueue.async {
            do { try self.begin(sink) } catch { self.end(); failed() }
        }
    }

    func stop() { audioQueue.async { self.end() } }

    private func begin(_ sink: @escaping @Sendable (Data) -> Void) throws {
        guard !running else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default, options: [])
        try? session.setPreferredSampleRate(16_000)
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
        let engine = self.engine ?? AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0, let conv = AVAudioConverter(from: inFormat, to: format) else { throw Unavailable() }
        let outFormat = format
        let ratio = 16_000 / inFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { buffer, _ in
            if let data = Self.convert(buffer, conv, outFormat, ratio) { sink(data) }
        }
        running = true
        engine.prepare()
        try engine.start()
    }

    private func end() {
        guard let engine else { return }
        if running {
            running = false
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Streaming conversion: one input buffer per call, `.noDataNow` keeps the resampler state between calls.
    static func convert(_ buffer: AVAudioPCMBuffer, _ conv: AVAudioConverter, _ outFormat: AVAudioFormat, _ ratio: Double) -> Data? {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return nil }
        let fed = Fed()
        nonisolated(unsafe) let source = buffer
        var error: NSError?
        conv.convert(to: out, error: &error) { _, status in
            if fed.done { status.pointee = .noDataNow; return nil }
            fed.done = true
            status.pointee = .haveData
            return source
        }
        guard error == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return nil }
        return Data(bytes: ch[0], count: Int(out.frameLength) * 2)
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
    private var epoch = 0
    private(set) var isActive = false

    func activate() {
        guard !isActive else { return }
        isActive = true
        epoch += 1
        let e = epoch
        audioQueue.async { [weak self] in
            let s = AVAudioSession.sharedInstance()
            do {
                try s.setCategory(.ambient, options: [.mixWithOthers])
                try s.setActive(true)
            } catch { return }
            let v = s.outputVolume
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ready(e, v) } }
        }
    }

    private func ready(_ e: Int, _ v: Float) {
        guard isActive, e == epoch else { return }
        original = v
        baseline = min(max(v, 0.2), 0.8)
        if baseline != v { setSystemVolume(baseline) }
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let v = change.newValue else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.changed(v) } }
        }
    }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        epoch += 1
        observation = nil
        if let original { setSystemVolume(original) }
        original = nil
    }

    private func changed(_ v: Float) {
        guard isActive, observation != nil, abs(v - baseline) > 0.001 else { return }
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
