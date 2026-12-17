import Foundation
import AVFoundation

// MARK: - Pitch (the clip's `audioPitchSemitones` / `audioAdjustPitch`)
//
// AVFoundation changes a clip's speed with the pitch KEPT (the player item and the export both use a time-domain / spectral
// algorithm), and has no per-clip pitch control. So a clip whose pitch must differ gets a pitch-shifted COPY of its sound, made with
// AVAudioEngine's time-pitch unit (the duration is the same), and the composition reads the copy instead of the original:
//   - the pitch factor is  2^(semitones / 12)  times the clip's average speed when "Adjust pitch with speed" is on;
//   - the composition then speeds the copy up or down with its pitch kept, so the heard pitch is exactly that factor;
//   - a keyframed speed uses its average (the copy has one pitch for the whole clip: the other platforms follow the curve).
// The copies live in PreviewClips (regenerable, never exported); a clip whose copy isn't made yet plays its original, and the editor
// makes the missing ones at once ("Applying N features" badge, like Reverse and proxies).

/// A pitch that changes over the clip (experimental): the cents sampled over the source seconds the clip uses, straight between
/// samples, held at the ends. The pitch copy is rendered with it, block by block.
struct AudioPitchCurve {
    let origin: Double      // source seconds of the first sample
    let step: Double
    let cents: [Float]

    func cents(atSource t: Double) -> Float {
        guard cents.count > 1 else { return cents.first ?? 0 }
        let x = (t - origin) / step
        if x <= 0 { return cents[0] }
        if x >= Double(cents.count - 1) { return cents[cents.count - 1] }
        let i = Int(x)
        let u = Float(x - Double(i))
        return cents[i] + (cents[i + 1] - cents[i]) * u
    }

    /// A name for the copy: the same curve (and the same clip window) gives the same name. FNV-1a, because hashValue changes per launch.
    var tag: String {
        var h: UInt64 = 0xcbf29ce484222325
        func mix(_ v: Int64) { var x = UInt64(bitPattern: v); for _ in 0..<8 { h = (h ^ (x & 0xFF)) &* 0x100000001b3; x >>= 8 } }
        mix(Int64((origin * 1000).rounded()))
        for c in cents { mix(Int64(c.rounded())) }
        return "k" + String(h, radix: 16)
    }
}

extension EditingView.Clip {
    private var carriesSound: Bool { type == .audio || (type == .video && isClipHasAudio) }

    /// The pitch change in cents the clip's sound needs (0 = none) when it is ONE value, from its semitones and, when it is on, its
    /// average speed. 0 for a pitch curve: see `audioPitchCurve`.
    var audioPitchCents: Int {
        guard carriesSound, !AudioFx.pitchKeyed(self) else { return 0 }
        var factor = pow(2.0, Double(AudioFx.pitch(self, at: startTime)) / 12.0)
        if audioAdjustPitch { factor *= Double(averageSpeed) }
        let cents = Int((1200.0 * log2(max(factor, 0.01))).rounded())
        return abs(cents) < 2 ? 0 : max(-2400, min(2400, cents))
    }

    /// The pitch curve (two or more pitch keys), sampled over the source the clip uses; nil for a single value.
    var audioPitchCurve: AudioPitchCurve? {
        guard carriesSound, AudioFx.pitchKeyed(self), duration > 0 else { return nil }
        let speed = Double(averageSpeed)  // `averageSpeed` (Float) lives in EditingView+ClipSpeed.swift
        let step = 0.1
        let consumed = Double(duration) * speed
        let count = max(2, Int((consumed / step).rounded(.up)) + 1)
        var cents: [Float] = []
        for i in 0..<count {
            let source = min(Double(i) * step, consumed)
            let local = Float(source / max(speed, 0.0001))
            var factor = pow(2.0, Double(AudioFx.pitch(self, at: startTime + local)) / 12.0)
            if audioAdjustPitch { factor *= speed }
            cents.append(Float(max(-2400, min(2400, 1200.0 * log2(max(factor, 0.01))))))
        }
        if cents.allSatisfy({ abs($0) < 2 }) { return nil }
        return AudioPitchCurve(origin: Double(startClipTrim), step: step, cents: cents)
    }

    /// What names the pitch copy: the cents of a single value ("350"), or "k<hash>" of a curve; nil when no copy is needed.
    var audioPitchTag: String? {
        if let curve = audioPitchCurve { return curve.tag }
        let cents = audioPitchCents
        guard cents != 0 else { return nil }
        // A clip with noise reduction on is pitch-shifted from its cleaned copy: a different file, so a different name.
        if let vc = voiceCleanupMode { return "\(cents)_vc\(vc)" }   // pitch-shifted from the voice clean-up copy
        return audioDenoiseTag.map { "\(cents)_dn\($0)" } ?? "\(cents)"
    }
}

enum AudioPitchMedia {
    static let feature = "Pitch"

    /// PreviewClips/<same folders as Clips>/<name>_pitch<cents>.caf, one copy per file and pitch.
    static func url(projectPath: String, clipName: String, tag: String) -> URL {
        ProxyMedia.directory(projectPath).appendingPathComponent("\(ProxyMedia.baseName(clipName))_pitch\(tag).caf")
    }

    /// The pitch-shifted sound of a clip as something the builder can read, or nil (no change wanted, or the copy isn't made yet).
    static func asset(for clip: EditingView.Clip, projectPath: String) -> AVURLAsset? {
        guard let tag = clip.audioPitchTag else { return nil }
        let url = url(projectPath: projectPath, clipName: clip.clipName, tag: tag)
        guard ProxyMedia.isMade(url) else { return nil }
        let asset = AVURLAsset(url: url)
        return asset.tracks(withMediaType: .audio).first != nil ? asset : nil
    }
}

// MARK: Making one copy

enum AudioPitchRenderer {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Writes `output` (16-bit PCM CAF): `source`'s sound shifted by `cents`, the same length. Blocking: run it off the main thread.
    static func run(source: URL, output: URL, cents: Int, curve: AudioPitchCurve? = nil, progress: @escaping (Double) -> Void, isCancelled: @escaping () -> Bool) throws {
        let file = try AVAudioFile(forReading: source)
        let format = file.processingFormat
        guard file.length > 0 else { throw Failure(message: L("This file has no audio.")) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let unit = AVAudioUnitTimePitch()
        unit.pitch = Float(cents)
        unit.rate = 1
        engine.attach(player)
        engine.attach(unit)
        engine.connect(player, to: unit, format: format)
        engine.connect(unit, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        player.scheduleFile(file, at: nil)
        player.play()

        try? FileManager.default.removeItem(at: output)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate,
                                       AVNumberOfChannelsKey: format.channelCount, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let out = try AVAudioFile(forWriting: output, settings: settings)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                            frameCapacity: engine.manualRenderingMaximumFrameCount) else {
            throw Failure(message: L("The pitch can't be changed."))
        }
        var stalls = 0
        while engine.manualRenderingSampleTime < file.length {
            if isCancelled() { engine.stop(); try? FileManager.default.removeItem(at: output); throw Failure(message: "Cancelled") }
            // A pitch curve: the unit's pitch follows it, block by block (about 93 ms at 44.1 kHz), by the source time being rendered.
            if let curve { unit.pitch = curve.cents(atSource: Double(engine.manualRenderingSampleTime) / format.sampleRate) }
            let remaining = file.length - engine.manualRenderingSampleTime
            let frames = AVAudioFrameCount(min(Int64(buffer.frameCapacity), remaining))
            switch try engine.renderOffline(frames, to: buffer) {
            case .success:
                try out.write(from: buffer)
                stalls = 0
            case .insufficientDataFromInputNode, .cannotDoInCurrentContext:
                stalls += 1
                if stalls > 2000 { throw Failure(message: L("The pitch can't be changed.")) }
                Thread.sleep(forTimeInterval: 0.002)
            case .error:
                throw Failure(message: L("The pitch can't be changed."))
            @unknown default:
                throw Failure(message: L("The pitch can't be changed."))
            }
            progress(min(1, Double(engine.manualRenderingSampleTime) / Double(file.length)))
        }
        engine.stop()
        progress(1)
    }
}

// MARK: The queue

final class AudioPitchManager {
    static let shared = AudioPitchManager()
    static let feature = AudioPitchMedia.feature

    private struct Context {
        let projectPath: String
        let timeline: EditingView.Timeline
        let onChanged: () -> Void
    }

    private struct Job {
        let key: String
        let clipName: String
        let source: URL
        let cents: Int
        let curve: AudioPitchCurve?
        let tag: String
        let job: ProcessingTracker.Job
    }

    private var context: Context?
    private var queue: [Job] = []
    private var working = false
    private var madeSomething = false

    func configure(projectPath: String, timeline: EditingView.Timeline, onChanged: @escaping () -> Void) {
        context = Context(projectPath: projectPath, timeline: timeline, onChanged: onChanged)
        AudioDenoiseManager.shared.configure(projectPath: projectPath, timeline: timeline, onChanged: onChanged)
        VoiceCleanupManager.shared.configure(projectPath: projectPath, timeline: timeline, onChanged: onChanged)
        sync()
    }

    /// Makes the copies the timeline's clips need and don't have yet (after open, and after every edit).
    func sync() {
        guard let context else { return }
        AudioDenoiseManager.shared.sync()
        VoiceCleanupManager.shared.sync()
        var wanted: [(key: String, name: String, source: URL, cents: Int, curve: AudioPitchCurve?, tag: String)] = []
        var seen = Set<String>()
        for clip in context.timeline.tracks.flatMap({ $0.clips }) {
            guard let tag = clip.audioPitchTag else { continue }
            let key = "\(clip.clipName)#\(tag)"
            guard seen.insert(key).inserted else { continue }
            let target = AudioPitchMedia.url(projectPath: context.projectPath, clipName: clip.clipName, tag: tag)
            if ProxyMedia.isMade(target) || queue.contains(where: { $0.key == key }) { continue }
            var source = clip.mediaURL(projectPath: context.projectPath)
            if let vc = clip.voiceCleanupMode {                   // from the voice clean-up copy, once it is made
                let cleaned = VoiceCleanupMedia.url(projectPath: context.projectPath, clipName: clip.clipName, mode: vc)
                guard ProxyMedia.isMade(cleaned) else { continue }
                source = cleaned
            } else if let dn = clip.audioDenoiseTag {                   // from the cleaned copy, once it is made
                let cleaned = AudioDenoiseMedia.url(projectPath: context.projectPath, clipName: clip.clipName, tag: dn)
                guard ProxyMedia.isMade(cleaned) else { continue }
                source = cleaned
            }
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            wanted.append((key, clip.clipName, source, clip.audioPitchCents, clip.audioPitchCurve, tag))
        }
        guard !wanted.isEmpty else { return }
        let tracker = ProcessingTracker.shared
        for w in wanted {
            queue.append(Job(key: w.key, clipName: w.name, source: w.source, cents: w.cents, curve: w.curve, tag: w.tag,
                             job: tracker.begin(source: w.name, feature: Self.feature)))
        }
        startNext()
    }

    private func startNext() {
        guard !working, let context else { return }
        while let first = queue.first, first.job.isCancelled { queue.removeFirst() }
        guard let current = queue.first else {
            if madeSomething { madeSomething = false; context.onChanged() }
            return
        }
        working = true
        let tracker = ProcessingTracker.shared
        let projectPath = context.projectPath
        let work = ProxyMedia.directory(projectPath).appendingPathComponent("\(ProxyMedia.baseName(current.clipName))_pitch\(current.tag).tmp.caf")
        let final = AudioPitchMedia.url(projectPath: projectPath, clipName: current.clipName, tag: current.tag)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var failure: String?
            do {
                try FileManager.default.createDirectory(at: work.deletingLastPathComponent(), withIntermediateDirectories: true)
                try AudioPitchRenderer.run(source: current.source, output: work, cents: current.cents, curve: current.curve,
                                           progress: { p in DispatchQueue.main.async { tracker.update(current.job, progress: p) } },
                                           isCancelled: { current.job.isCancelled })
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: work, to: final)
            } catch {
                try? FileManager.default.removeItem(at: work)
                if !current.job.isCancelled { failure = (error as? AudioPitchRenderer.Failure)?.message ?? error.localizedDescription }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.working = false
                self.queue.removeAll { $0.job === current.job }
                if let failure { tracker.fail(current.job, failure) }
                else if !current.job.isCancelled { tracker.finish(current.job); self.madeSomething = true }
                self.startNext()
            }
        }
    }
}
