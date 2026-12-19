import AVFoundation

// MARK: - High-speed clips in an export
//
// A clip at 480x shows one source frame in 480. Put on a composition track as one scaled edit, AVFoundation still decodes every
// frame in between, so a long recording took as long as decoding all of it. Here the track gets one short sample of the source per
// output frame instead, and only those are decoded.
//
// Each sample costs a decode from the keyframe before it. So from the "Fast speedup" setting on (30x unless changed) a
// keyframe within a quarter of a step stands in for the exact frame (a quarter of an output frame off at most, the desktop's rule
// too: FastSpeedup), and when the file's keyframes are so far
// apart that this would decode more than it saves, nothing is changed.

enum FastFootage {
    /// Settings > "Fast speedup": the speed from which the nearest keyframe may be shown; 0 = always the exact frame.
    static let speedupKey = "fast_speedup"
    static let defaultSpeedup = 30.0
    static var speedup: Double {
        guard let set = UserDefaults.standard.object(forKey: speedupKey) as? Double, set.isFinite else { return defaultSpeedup }
        return set <= 0 ? 0 : min(max(set, 1), 10000)
    }
    
    /// More edits than this on one track is slower to build than it saves.
    private static let maxSamples = 6000
    /// Frames looked through for a keyframe before giving up on the file.
    private static let maxSteps = 1200
    private static let scale: CMTimeScale = 24000
    
    /// Puts `source` on `track` from timeline second `start`: one sample per frame of `window` seconds at `fps`, taken at
    /// `trim + offset(local time)`, never past `end` (source seconds). False = not worth it or not possible, and the track is as it was.
    static func insert(_ source: AVAssetTrack, into track: AVMutableCompositionTrack, start: Double, window: Double, fps: Int,
                       trim: Double, end: Double, offset: (Double) -> Double) -> Bool {
        let count = Int((window * Double(fps)).rounded())
        let sourceFPS = Double(source.nominalFrameRate)
        guard fps > 0, count > 1, count <= maxSamples, sourceFPS > 0 else { return false }
        let used = min(offset(window), end - trim)
        let step = used / Double(count)                       // source seconds per output frame
        guard step * sourceFPS >= 4 else { return false }     // nearly every frame is shown: nothing to skip
        
        let frame = 1 / sourceFPS
        let speedup = Self.speedup
        let tolerance = speedup > 0 && step * Double(fps) >= speedup - 0.01 ? step / 4 : 0
        var samples: [Double] = []
        samples.reserveCapacity(count)
        var decoded = 0                                       // frames these samples make the decoder go through
        let worthIt = Int(used * sourceFPS * 0.75)
        for k in 0..<count {
            let wanted = trim + offset(Double(k) / Double(fps))
            guard wanted < end else { break }
            guard let (time, cost) = sample(source, near: wanted, within: tolerance, frame: frame) else { return false }
            samples.append(max(0, min(time, end - frame)))
            decoded += cost
            if decoded > worthIt { return false }
        }
        guard samples.count > 1 else { return false }
        
        // The cuts sit half a frame before each output frame, so a rounded time never lands on the sample before.
        func cut(_ k: Int) -> CMTime {
            CMTime(seconds: start + min(window, max(0, (Double(k) - 0.5) / Double(fps))), preferredTimescale: scale)
        }
        let first = cut(0)
        for (k, time) in samples.enumerated() {
            let range = CMTimeRange(start: CMTime(seconds: time, preferredTimescale: scale), duration: CMTime(seconds: frame, preferredTimescale: scale))
            let at = cut(k)
            let next = k == samples.count - 1 && samples.count == count ? CMTime(seconds: start + window, preferredTimescale: scale) : cut(k + 1)
            do {
                try track.insertTimeRange(range, of: source, at: at)
            } catch {
                track.removeTimeRange(CMTimeRange(start: first, end: at))
                return false
            }
            track.scaleTimeRange(CMTimeRange(start: at, duration: range.duration), toDuration: CMTimeSubtract(next, at))
        }
        return true
    }
    
    /// The source time to show for `wanted`, and how many frames are decoded for it. Only the file's index is read.
    private static func sample(_ source: AVAssetTrack, near wanted: Double, within tolerance: Double, frame: Double) -> (Double, Int)? {
        let time = CMTime(seconds: wanted, preferredTimescale: scale)
        guard let back = source.makeSampleCursor(presentationTimeStamp: time) else { return nil }
        let here = back.presentationTimeStamp.seconds
        var steps = 0
        while !back.currentSampleSyncInfo.sampleIsFullSync.boolValue {
            if steps >= maxSteps || back.stepInDecodeOrder(byCount: -1) != -1 { return nil }
            steps += 1
        }
        // Two frames past a keyframe: an edit list can shift the asset's times against the samples' by a frame or two, and
        // landing just before the keyframe would decode the whole group of pictures before it.
        let before = back.presentationTimeStamp.seconds
        if steps <= 3 || (frame * 3 < tolerance && here - before <= tolerance) { return (steps <= 3 ? wanted : before + frame * 2, 3) }
        if frame * 3 < tolerance, let ahead = source.makeSampleCursor(presentationTimeStamp: time) {
            for _ in 0..<min(steps, Int(tolerance / frame)) {
                guard ahead.stepInDecodeOrder(byCount: 1) == 1 else { break }
                if ahead.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                    return (ahead.presentationTimeStamp.seconds + frame * 2, 3)
                }
            }
        }
        return (wanted, steps + 1)
    }
}
