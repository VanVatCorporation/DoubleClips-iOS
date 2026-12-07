import Foundation
import AVFoundation

// MARK: - Voiceover microphone capture (Desktop / Android VoiceRecorder)
//
// AVAudioEngine with a tap on the input node: mono Float32 at the node's own rate (the hardware rate, usually 48 kHz),
// the input gain applied, appended to one growing take. A peak envelope (one min/max pair per 20 ms) feeds the live
// waveform and every block's level feeds the meter - the same contract as the Java recorders.
//
// With `systemEchoReduction` the session runs in `.voiceChat` mode and the input node's voice processing is on: iOS
// cancels what the speaker plays itself (it knows the real output), so the app's own EchoCanceller is skipped afterwards
// (never cancel twice); the clean-up of the residue and the noise still runs.

final class VoiceRecorder {

    /// One capture device; `port == nil` is the system default.
    struct Device: Identifiable, Hashable {
        let id: String
        let name: String
        let port: AVAudioSessionPortDescription?

        static func == (a: Device, b: Device) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }
    }

    /// The inputs the session offers now, the system default first.
    static func listInputs(defaultLabel: String) -> [Device] {
        var out = [Device(id: "", name: defaultLabel, port: nil)]
        for p in AVAudioSession.sharedInstance().availableInputs ?? [] {
            out.append(Device(id: p.uid, name: p.portName, port: p))
        }
        return out
    }

    static var microphoneAvailable: Bool { AVAudioSession.sharedInstance().isInputAvailable }

    /// Asks for the microphone once; `done(true)` when it may be used (main thread).
    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        let finish: (Bool) -> Void = { ok in DispatchQueue.main.async { done(ok) } }
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: finish)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(finish)
        }
    }

    // MARK: state

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var peaks: [Float] = []          // min, max per 20 ms block
    private var blockMin: Float = 0, blockMax: Float = 0, blockFill = 0
    private var blockEnergy: Double = 0, blockPeak: Float = 0
    private var blockSize = 960
    private(set) var sampleRate = 48000
    private(set) var systemEchoCancelled = false
    private var anySignal = false
    private var running = false
    private var gainValue: Float = 1
    /// (rms, peak) of each ~20 ms block, from the audio thread.
    var onLevel: ((Double, Double) -> Void)?

    var gain: Double {
        get { lock.lock(); defer { lock.unlock() }; return Double(gainValue) }
        set { lock.lock(); gainValue = Float(max(0, newValue)); lock.unlock() }
    }

    /// Opens the session and the microphone and starts capturing. Throws when it can't (no permission, in use, none).
    func start(device: Device?, systemEchoReduction: Bool) throws {
        precondition(!running, "already recording")
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: systemEchoReduction ? .voiceChat : .default,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)
        if let port = device?.port { try? session.setPreferredInput(port) } else { try? session.setPreferredInput(nil) }

        let input = engine.inputNode
        systemEchoCancelled = false
        if systemEchoReduction {
            do {
                try input.setVoiceProcessingEnabled(true)
                systemEchoCancelled = input.isVoiceProcessingEnabled
                if #available(iOS 17.0, *) {
                    // The project keeps playing at its own level (the default would duck it hard).
                    input.voiceProcessingOtherAudioDuckingConfiguration =
                        AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
                }
            } catch {
                systemEchoCancelled = false   // not available: the app's own canceller does the job afterwards
            }
        }
        // Read the format only now: voice processing changes it.
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "Voiceover", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input."])
        }
        sampleRate = Int(format.sampleRate.rounded())
        blockSize = max(1, sampleRate / 50)          // 20 ms

        lock.lock()
        samples = []
        samples.reserveCapacity(sampleRate * 60)
        peaks = []
        blockFill = 0; blockMin = 0; blockMax = 0; blockEnergy = 0; blockPeak = 0
        anySignal = false
        lock.unlock()

        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.consume(buffer)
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

    private func consume(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let count = Int(buffer.format.channelCount)
        var levels: [(Double, Double)] = []
        lock.lock()
        let g = gainValue
        for i in 0..<frames {
            var v: Float = 0
            for c in 0..<count { v += channels[c][i] }
            v = v / Float(count) * g
            samples.append(v)
            if v != 0 { anySignal = true }
            if blockFill == 0 { blockMin = v; blockMax = v } else { blockMin = min(blockMin, v); blockMax = max(blockMax, v) }
            blockEnergy += Double(v) * Double(v)
            blockPeak = max(blockPeak, abs(v))
            blockFill += 1
            if blockFill == blockSize {
                peaks.append(blockMin); peaks.append(blockMax)
                levels.append((sqrt(blockEnergy / Double(blockSize)), Double(min(1, blockPeak))))
                blockFill = 0; blockEnergy = 0; blockPeak = 0
            }
        }
        lock.unlock()
        if let onLevel { for l in levels { onLevel(l.0, l.1) } }
    }

    /// Seconds captured so far (the take's own clock).
    var seconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(samples.count) / Double(sampleRate)
    }

    /// No non-zero sample has arrived (a refused permission delivers pure silence).
    var isSilentSoFar: Bool {
        lock.lock(); defer { lock.unlock() }
        return !anySignal
    }

    /// The peak envelope so far (min, max per 20 ms block).
    func copyPeaks() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return peaks
    }

    /// Ends the take and returns its samples; the session goes back to playback.
    func stop() -> [Float] {
        if running {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if systemEchoCancelled { try? engine.inputNode.setVoiceProcessingEnabled(false) }
            running = false
        }
        AudioSessionController.activatePlayback()
        lock.lock(); defer { lock.unlock() }
        return samples
    }

    /// Ends the take and throws it away.
    func abort() {
        _ = stop()
        lock.lock(); samples = []; peaks = []; lock.unlock()
    }
}
