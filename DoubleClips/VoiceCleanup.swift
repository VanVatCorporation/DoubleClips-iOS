import Foundation
import AVFoundation

// MARK: - Voice clean-up (the clip's `voiceCleanup`: Off / Echo reduction / Enhance voice)
//
// Same as Desktop (data/editing/VoiceCleanup.java) and Android (VoiceCleanup.java). Audio clips, and video clips with
// sound (only their sound is replaced). Non-destructive: the
// clip's own file is never touched; a cleaned COPY of its sound, PreviewClips/<base>.vc-echo.wav or .vc-enhance.wav, is made
// once in the background (VoiceDSP.swift's chain) and the composition reads it instead of the original - preview and export.
// Off plays the original again. A voiceover recorded with the project audible also has PreviewClips/<base>.vc-src.wav, the
// take with the project's sound already taken out (only possible while recording, when the project's mix is known): copies
// are made from it when present. Copies are always made from the source, never from another copy, so changing the mode never
// stacks passes. Noise reduction is skipped while a clean-up is on (it already takes the noise out).

extension EditingView.Clip {
    /// An audio clip, or a video that has sound.
    var canCleanVoice: Bool { type == .audio || (type == .video && isClipHasAudio) }

    /// "echo", "enhance", or nil (off, or a clip without sound).
    var voiceCleanupMode: String? {
        guard canCleanVoice, let v = voiceCleanup, v == VoiceCleanupMedia.echo || v == VoiceCleanupMedia.enhance else { return nil }
        return v
    }
}

enum VoiceCleanupMedia {
    static let echo = "echo"
    static let enhance = "enhance"
    static let feature = "Voice"
    static let rate = 48000

    static func url(projectPath: String, clipName: String, mode: String) -> URL {
        ProxyMedia.directory(projectPath).appendingPathComponent("\(ProxyMedia.baseName(clipName)).vc-\(mode).wav")
    }

    /// The voiceover's take with the project's sound taken out (may not exist).
    static func sourceTakeURL(projectPath: String, clipName: String) -> URL {
        ProxyMedia.directory(projectPath).appendingPathComponent("\(ProxyMedia.baseName(clipName)).vc-src.wav")
    }

    /// The cleaned copy of a clip's sound, or nil (off, or the copy isn't made yet).
    static func asset(for clip: EditingView.Clip, projectPath: String) -> AVURLAsset? {
        guard let mode = clip.voiceCleanupMode else { return nil }
        let url = url(projectPath: projectPath, clipName: clip.clipName, mode: mode)
        guard ProxyMedia.isMade(url) else { return nil }
        let asset = AVURLAsset(url: url)
        return asset.tracks(withMediaType: .audio).first != nil ? asset : nil
    }

    struct Failure: Error { let message: String }

    /// Decodes `source` (any audio or video file AVFoundation reads) to mono 48 kHz, cleans it, writes `output`.
    static func make(source: URL, output: URL, mode: String, progress: @escaping (Double) -> Void) throws {
        let x = try decodeMono(source, rate: rate)
        guard !x.isEmpty else { throw Failure(message: L("This file has no audio.")) }
        progress(0.1)
        let options = mode == enhance ? VoiceEnhancer.Options.enhance() : VoiceEnhancer.Options.echoCleanup()
        let y = VoiceEnhancer.process(x, rate: rate, options: options) { p in progress(0.1 + 0.85 * p) }
        try WavFiles.writeMono16(output, samples: y, rate: rate)
        progress(1)
    }

    static func decodeMono(_ url: URL, rate: Int) throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { throw Failure(message: L("This file has no audio.")) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure(message: L("This file has no audio.")) }
        var out: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let bytes = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: bytes / 4)
            chunk.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: raw.baseAddress!)
            }
            out.append(contentsOf: chunk)
        }
        if reader.status == .failed { throw reader.error ?? Failure(message: L("This file has no audio.")) }
        return out
    }
}

// MARK: The queue (like AudioDenoiseManager: configured and synced by AudioPitchManager)

final class VoiceCleanupManager {
    static let shared = VoiceCleanupManager()
    static let feature = VoiceCleanupMedia.feature

    private struct Context {
        let projectPath: String
        let timeline: EditingView.Timeline
        let onChanged: () -> Void
    }

    private struct Job {
        let key: String
        let source: URL
        let output: URL
        let mode: String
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
        var seen = Set<String>()
        var added = false
        for clip in context.timeline.tracks.flatMap({ $0.clips }) {
            guard let mode = clip.voiceCleanupMode else { continue }
            let key = "\(clip.clipName)#\(mode)"
            guard seen.insert(key).inserted else { continue }
            let target = VoiceCleanupMedia.url(projectPath: context.projectPath, clipName: clip.clipName, mode: mode)
            if ProxyMedia.isMade(target) || queue.contains(where: { $0.key == key }) { continue }
            let take = VoiceCleanupMedia.sourceTakeURL(projectPath: context.projectPath, clipName: clip.clipName)
            let source = FileManager.default.fileExists(atPath: take.path) ? take : clip.mediaURL(projectPath: context.projectPath)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            queue.append(Job(key: key, source: source, output: target, mode: mode,
                             job: ProcessingTracker.shared.begin(source: clip.clipName, feature: Self.feature)))
            added = true
        }
        if added { startNext() }
    }

    private func startNext() {
        guard !working, let context else { return }
        while let first = queue.first, first.job.isCancelled { queue.removeFirst() }
        guard let current = queue.first else {
            if madeSomething {
                madeSomething = false
                AudioPitchManager.shared.sync()        // a pitch copy of a cleaned clip is made from the cleaned copy
                context.onChanged()
            }
            return
        }
        working = true
        let tracker = ProcessingTracker.shared
        let projectPath = context.projectPath
        let work = current.output.deletingPathExtension().appendingPathExtension("tmp.wav")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var failure: String?
            do {
                try FileManager.default.createDirectory(at: work.deletingLastPathComponent(), withIntermediateDirectories: true)
                try VoiceCleanupMedia.make(source: current.source, output: work, mode: current.mode,
                                           progress: { p in DispatchQueue.main.async { tracker.update(current.job, progress: p) } })
                try? FileManager.default.removeItem(at: current.output)
                try FileManager.default.moveItem(at: work, to: current.output)
            } catch {
                try? FileManager.default.removeItem(at: work)
                if !current.job.isCancelled { failure = (error as? VoiceCleanupMedia.Failure)?.message ?? error.localizedDescription }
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
