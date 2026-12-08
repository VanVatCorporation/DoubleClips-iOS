import Foundation
import AVFoundation

// MARK: - Noise reduction (the clip's `audioDenoise` / `audioDenoiseDb`)
//
// A clip with noise reduction on gets a cleaned COPY of its sound (PreviewClips/<name>_dn<dB>.caf) and the composition reads the copy
// instead of the original - for the preview and for the export. The copy is made with FFmpeg's afftdn, the SAME filter and settings
// Desktop and Android use (FFmpegKit, Media/FFmpegBackend.swift), so all three sound the same. Only a build without FFmpegKit falls back
// to the spectral gate below (close, not identical). The copy has the same length as the source. A clip whose copy isn't made yet plays
// its original, and the editor makes the missing ones ("Applying N features" badge), like the pitch copies.

extension EditingView.Clip {
    /// The strength in dB (the same range as the other platforms: 6...30; 0 stored = the default 12).
    var audioDenoiseStrength: Float { max(6, min(30, audioDenoiseDb <= 0 ? 12 : audioDenoiseDb)) }

    /// Noise reduction is on for a clip that carries sound.
    /// (Off while a voice clean-up is on: it already takes the noise out, and the clip plays its cleaned copy.)
    var audioDenoiseActive: Bool { audioDenoise && voiceCleanupMode == nil && (type == .audio || (type == .video && isClipHasAudio)) }

    /// What names the denoise copy ("12"), or nil when it is off.
    var audioDenoiseTag: String? { audioDenoiseActive ? String(Int(audioDenoiseStrength.rounded())) : nil }
}

enum AudioDenoiseMedia {
    static let feature = "Noise"

    static func url(projectPath: String, clipName: String, tag: String) -> URL {
        ProxyMedia.directory(projectPath).appendingPathComponent("\(ProxyMedia.baseName(clipName))_dn\(tag).caf")
    }

    /// The cleaned copy of a clip's sound, or nil (noise reduction off, or the copy isn't made yet).
    static func asset(for clip: EditingView.Clip, projectPath: String) -> AVURLAsset? {
        guard let tag = clip.audioDenoiseTag else { return nil }
        let url = url(projectPath: projectPath, clipName: clip.clipName, tag: tag)
        guard ProxyMedia.isMade(url) else { return nil }
        let asset = AVURLAsset(url: url)
        return asset.tracks(withMediaType: .audio).first != nil ? asset : nil
    }
}

// MARK: The spectral gate

enum AudioDenoiseRenderer {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let n = 1024
    private static let hop = 256

    /// The filter Desktop and Android use (their AudioDenoise.ffmpegStage): keep the three in step.
    static func ffmpegFilter(reductionDb: Float) -> String {
        String(format: "afftdn=nr=%.1f:nf=-35:tn=1", locale: Locale(identifier: "en_US_POSIX"), Double(reductionDb))
    }

    /// Writes `output` (16-bit PCM CAF): `source`'s sound with the steady noise taken down by up to `reductionDb`, the same length.
    /// FFmpeg's afftdn when FFmpegKit is in the build (as on Desktop / Android), else the spectral gate. Blocking: run it off the main thread.
    static func run(source: URL, output: URL, reductionDb: Float, progress: @escaping (Double) -> Void, isCancelled: @escaping () -> Bool) throws {
        if FFmpegBackend.isAvailable {
            try? FileManager.default.removeItem(at: output)
            let length = AVURLAsset(url: source).duration.seconds
            let command = "-y -hide_banner -i \(FFmpegBackend.quote(source.path)) -vn -map 0:a:0 -af \(ffmpegFilter(reductionDb: reductionDb))"
                + " -c:a pcm_s16le -f caf \(FFmpegBackend.quote(output.path))"
            switch FFmpegBackend.run(command, duration: length.isFinite ? length : 0, progress: progress, isCancelled: isCancelled) {
            case .success:
                progress(1)
                return
            case .failure(let error):
                try? FileManager.default.removeItem(at: output)
                if isCancelled() { throw Failure(message: "Cancelled") }
                throw Failure(message: L("Noise can't be reduced.") + " " + error.message)
            }
        }
        try runSpectralGate(source: source, output: output, reductionDb: reductionDb, progress: progress, isCancelled: isCancelled)
    }

    /// The fallback for a build without FFmpegKit: close to afftdn, not identical.
    private static func runSpectralGate(source: URL, output: URL, reductionDb: Float, progress: @escaping (Double) -> Void, isCancelled: @escaping () -> Bool) throws {
        let file = try AVAudioFile(forReading: source)
        let format = file.processingFormat
        let total = Int(file.length)
        guard total > 0 else { throw Failure(message: L("This file has no audio.")) }
        let channels = Int(format.channelCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)) else {
            throw Failure(message: L("Noise can't be reduced."))
        }
        try file.read(into: buffer)
        guard let data = buffer.floatChannelData else { throw Failure(message: L("Noise can't be reduced.")) }

        var cleaned: [[Float]] = []
        for c in 0..<channels {
            if isCancelled() { throw Failure(message: "Cancelled") }
            let input = Array(UnsafeBufferPointer(start: data[c], count: total))
            cleaned.append(process(input, reductionDb: reductionDb, isCancelled: isCancelled) { p in
                progress((Double(c) + p) / Double(channels))
            })
        }
        if isCancelled() { throw Failure(message: "Cancelled") }

        try? FileManager.default.removeItem(at: output)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate,
                                       AVNumberOfChannelsKey: format.channelCount, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let out = try AVAudioFile(forWriting: output, settings: settings)
        let block = 16384
        guard let writeBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block)),
              let dest = writeBuffer.floatChannelData else { throw Failure(message: L("Noise can't be reduced.")) }
        var pos = 0
        while pos < total {
            let count = min(block, total - pos)
            for c in 0..<channels {
                for i in 0..<count { dest[c][i] = max(-1, min(1, cleaned[c][pos + i])) }
            }
            writeBuffer.frameLength = AVAudioFrameCount(count)
            try out.write(from: writeBuffer)
            pos += count
        }
        progress(1)
    }

    /// One channel: STFT (sqrt-Hann, 75 % overlap), the noise spectrum taken from the quietest tenth of the frames, a smoothed
    /// spectral subtraction with a floor of `reductionDb` below the original, overlap-add.
    static func process(_ x: [Float], reductionDb: Float, isCancelled: () -> Bool, progress: (Double) -> Void) -> [Float] {
        let count = x.count
        guard count > n else { return x }
        let bins = n / 2 + 1
        let lead = n                                                  // silence in front, so the first samples get the full overlap too
        let frames = (lead + count) / hop + 4                         // and frames to spare at the end
        let padded = (frames - 1) * hop + n
        var signal = [Float](repeating: 0, count: padded)
        for i in 0..<count { signal[lead + i] = x[i] }

        var window = [Float](repeating: 0, count: n)                  // sqrt of a periodic Hann
        for i in 0..<n { window[i] = (0.5 - 0.5 * cos(2 * Float.pi * Float(i) / Float(n))).squareRoot() }

        // Pass 1: the energy of every frame; the quietest tenth is the noise.
        var energy = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            var e: Float = 0
            let s = f * hop
            for i in stride(from: 0, to: n, by: 4) { let v = signal[s + i]; e += v * v }
            energy[f] = e
        }
        let sorted = energy.sorted()
        let threshold = sorted[min(frames - 1, max(0, frames / 10))]
        var noise = [Float](repeating: 0, count: bins)
        var used = 0
        let fft = FFT(size: n)
        var re = [Float](repeating: 0, count: n)
        var im = [Float](repeating: 0, count: n)
        let strideFrames = max(1, frames / 800)
        var f = 0
        while f < frames {
            if energy[f] <= threshold {
                let s = f * hop
                for i in 0..<n { re[i] = signal[s + i] * window[i]; im[i] = 0 }
                fft.transform(&re, &im, inverse: false)
                for k in 0..<bins { noise[k] += (re[k] * re[k] + im[k] * im[k]).squareRoot() }
                used += 1
            }
            f += strideFrames
        }
        if used == 0 { return x }
        for k in 0..<bins { noise[k] /= Float(used) }

        // Pass 2: the gate.
        let floorGain = powf(10, -reductionDb / 20)
        let over: Float = 1.6                                        // subtract a little more than the average noise
        var gainPrev = [Float](repeating: 1, count: bins)
        var out = [Float](repeating: 0, count: padded)
        let scale: Float = 0.5                                        // sqrt-Hann analysis x synthesis at hop n/4 sums to 2
        for f in 0..<frames {
            if f % 256 == 0 {
                if isCancelled() { return x }
                progress(Double(f) / Double(frames))
            }
            let s = f * hop
            for i in 0..<n { re[i] = signal[s + i] * window[i]; im[i] = 0 }
            fft.transform(&re, &im, inverse: false)
            for k in 0..<bins {
                let mag = (re[k] * re[k] + im[k] * im[k]).squareRoot()
                var g: Float = mag > 1e-9 ? (mag - over * noise[k]) / mag : floorGain
                g = max(floorGain, min(1, g))
                g = 0.6 * g + 0.4 * gainPrev[k]                       // smoothing in time keeps the leftovers from twittering
                g = max(floorGain, g)
                gainPrev[k] = g
                re[k] *= g; im[k] *= g
                if k > 0 && k < n / 2 { re[n - k] = re[k]; im[n - k] = -im[k] }
            }
            fft.transform(&re, &im, inverse: true)
            for i in 0..<n { out[s + i] += re[i] * window[i] * scale }
        }
        return Array(out[lead..<(lead + count)])
    }

    /// An in-place radix-2 complex FFT (the inverse is scaled by 1/n).
    private final class FFT {
        let size: Int
        private let cosT: [Float]
        private let sinT: [Float]
        private let rev: [Int]

        init(size: Int) {
            self.size = size
            var c = [Float](repeating: 0, count: size / 2)
            var s = [Float](repeating: 0, count: size / 2)
            for i in 0..<size / 2 {
                let a = -2 * Double.pi * Double(i) / Double(size)
                c[i] = Float(cos(a)); s[i] = Float(sin(a))
            }
            cosT = c; sinT = s
            var r = [Int](repeating: 0, count: size)
            var bits = 0
            while (1 << bits) < size { bits += 1 }
            for i in 0..<size {
                var v = i, o = 0
                for _ in 0..<bits { o = (o << 1) | (v & 1); v >>= 1 }
                r[i] = o
            }
            rev = r
        }

        func transform(_ re: inout [Float], _ im: inout [Float], inverse: Bool) {
            for i in 0..<size {
                let j = rev[i]
                if j > i { re.swapAt(i, j); im.swapAt(i, j) }
            }
            var len = 2
            while len <= size {
                let half = len / 2
                let step = size / len
                var start = 0
                while start < size {
                    for k in 0..<half {
                        let wr = cosT[k * step]
                        let wi = inverse ? -sinT[k * step] : sinT[k * step]
                        let a = start + k, b = a + half
                        let tr = re[b] * wr - im[b] * wi
                        let ti = re[b] * wi + im[b] * wr
                        re[b] = re[a] - tr; im[b] = im[a] - ti
                        re[a] += tr; im[a] += ti
                    }
                    start += len
                }
                len <<= 1
            }
            if inverse {
                let inv = 1 / Float(size)
                for i in 0..<size { re[i] *= inv; im[i] *= inv }
            }
        }
    }
}

// MARK: The queue

final class AudioDenoiseManager {
    static let shared = AudioDenoiseManager()
    static let feature = AudioDenoiseMedia.feature

    private struct Context {
        let projectPath: String
        let timeline: EditingView.Timeline
        let onChanged: () -> Void
    }

    private struct Job {
        let key: String
        let clipName: String
        let source: URL
        let reductionDb: Float
        let tag: String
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
            guard let tag = clip.audioDenoiseTag else { continue }
            let key = "\(clip.clipName)#\(tag)"
            guard seen.insert(key).inserted else { continue }
            let target = AudioDenoiseMedia.url(projectPath: context.projectPath, clipName: clip.clipName, tag: tag)
            if ProxyMedia.isMade(target) || queue.contains(where: { $0.key == key }) { continue }
            let source = clip.mediaURL(projectPath: context.projectPath)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            queue.append(Job(key: key, clipName: clip.clipName, source: source, reductionDb: clip.audioDenoiseStrength, tag: tag,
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
        let work = ProxyMedia.directory(projectPath).appendingPathComponent("\(ProxyMedia.baseName(current.clipName))_dn\(current.tag).tmp.caf")
        let final = AudioDenoiseMedia.url(projectPath: projectPath, clipName: current.clipName, tag: current.tag)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var failure: String?
            do {
                try FileManager.default.createDirectory(at: ProxyMedia.directory(projectPath), withIntermediateDirectories: true)
                try AudioDenoiseRenderer.run(source: current.source, output: work, reductionDb: current.reductionDb,
                                             progress: { p in DispatchQueue.main.async { tracker.update(current.job, progress: p) } },
                                             isCancelled: { current.job.isCancelled })
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: work, to: final)
            } catch {
                try? FileManager.default.removeItem(at: work)
                if !current.job.isCancelled { failure = (error as? AudioDenoiseRenderer.Failure)?.message ?? error.localizedDescription }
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
