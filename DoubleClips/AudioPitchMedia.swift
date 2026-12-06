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

extension EditingView.Clip {
    /// The pitch change in cents the clip's sound needs (0 = none), from its semitones and, when it is on, its average speed.
    var audioPitchCents: Int {
        guard type == .audio || (type == .video && isClipHasAudio) else { return 0 }
        var factor = pow(2.0, Double(audioPitchSemitones) / 12.0)
        if audioAdjustPitch, duration > 0 {
            let consumed = timeMap.sourceOffset(atLocal: Double(duration))
            if consumed > 0 { factor *= consumed / Double(duration) }
        }
        let cents = Int((1200.0 * log2(max(factor, 0.01))).rounded())
        return abs(cents) < 2 ? 0 : max(-2400, min(2400, cents))
    }
}

enum AudioPitchMedia {
    static let feature = "Pitch"

    /// PreviewClips/<flat name>_pitch<cents>.caf, one copy per file and pitch.
    static func url(projectPath: String, clipName: String, cents: Int) -> URL {
        ProxyMedia.directory(projectPath).appendingPathComponent("\(ProxyMedia.baseName(clipName))_pitch\(cents).caf")
    }

    /// The pitch-shifted sound of a clip as something the builder can read, or nil (no change wanted, or the copy isn't made yet).
    static func asset(for clip: EditingView.Clip, projectPath: String) -> AVURLAsset? {
        let cents = clip.audioPitchCents
        guard cents != 0 else { return nil }
        let url = url(projectPath: projectPath, clipName: clip.clipName, cents: cents)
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
    static func run(source: URL, output: URL, cents: Int, progress: @escaping (Double) -> Void, isCancelled: @escaping () -> Bool) throws {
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
        let job: ProcessingTracker.Job
    }

    private var context: Context?
    private var queue: [Job] = []
    private var working = false
    private var madeSomething = false

    func configure(projectPath: String, timeline: EditingView.Timeline, onChanged: @escaping () -> Void) {
        context = Context(projectPath: projectPath, timeline: timeline, onChanged: onChanged)
        sync()
    }

    /// Makes the copies the timeline's clips need and don't have yet (after open, and after every edit).
    func sync() {
        guard let context else { return }
        var wanted: [(key: String, name: String, source: URL, cents: Int)] = []
        var seen = Set<String>()
        for clip in context.timeline.tracks.flatMap({ $0.clips }) {
            let cents = clip.audioPitchCents
            guard cents != 0 else { continue }
            let key = "\(clip.clipName)#\(cents)"
            guard seen.insert(key).inserted else { continue }
            let target = AudioPitchMedia.url(projectPath: context.projectPath, clipName: clip.clipName, cents: cents)
            if ProxyMedia.isMade(target) || queue.contains(where: { $0.key == key }) { continue }
            let source = clip.mediaURL(projectPath: context.projectPath)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            wanted.append((key, clip.clipName, source, cents))
        }
        guard !wanted.isEmpty else { return }
        let tracker = ProcessingTracker.shared
        for w in wanted {
            queue.append(Job(key: w.key, clipName: w.name, source: w.source, cents: w.cents,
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
        let work = ProxyMedia.directory(projectPath).appendingPathComponent("\(ProxyMedia.baseName(current.clipName))_pitch\(current.cents).tmp.caf")
        let final = AudioPitchMedia.url(projectPath: projectPath, clipName: current.clipName, cents: current.cents)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var failure: String?
            do {
                try FileManager.default.createDirectory(at: ProxyMedia.directory(projectPath), withIntermediateDirectories: true)
                try AudioPitchRenderer.run(source: current.source, output: work, cents: current.cents,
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
