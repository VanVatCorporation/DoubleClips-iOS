import Foundation
import AVFoundation

// MARK: - Ducking and normalize
//
// Ducking: a clip with `audioDuck` on (a voice, say) lowers every OTHER clip's sound by `audioDuckDb` while it plays: the level eases down
// over `attack` seconds before the voice starts and back up over `release` seconds after it ends; where several voices overlap the lowest
// level wins; a clip that ducks is never ducked itself. The same numbers as Desktop / Android (AudioDuck.java). Here it is folded into the
// clip's volume ramps of EditingView+AudioVolume.swift.
//
// Normalize: the peak of the part of the clip's sound that plays is measured once (when it is switched on) and the gain that brings it to
// -2 dBFS is kept as `audioNormalizeDb`; AudioFx adds it to the clip's gain.

enum AudioDuck {
    static let attack: Float = 0.3
    static let release: Float = 0.5
    static let depthRange: ClosedRange<Float> = -30...0

    struct Zone {
        var start: Double
        var end: Double
        var gain: Float
    }

    static func zone(of clip: EditingView.Clip) -> Zone {
        let db = min(max(clip.audioDuckDb, depthRange.lowerBound), depthRange.upperBound)
        return Zone(start: Double(clip.startTime), end: Double(clip.startTime + clip.duration), gain: powf(10, db / 20))
    }

    /// The zones of every audible clip that ducks the others (a muted track's clips are not heard, so they duck nothing).
    static func zones(in timeline: EditingView.Timeline) -> [Zone] {
        var out: [Zone] = []
        for track in timeline.tracks where !track.muted {
            for clip in track.clips where clip.audioDuck && !clip.isMute {
                guard clip.type == .audio || (clip.type == .video && clip.isClipHasAudio) else { continue }
                out.append(zone(of: clip))
            }
        }
        return out
    }

    static func near(_ zones: [Zone], from: Double, to: Double) -> [Zone] {
        zones.filter { $0.end + Double(release) >= from && $0.start - Double(attack) <= to }
    }

    /// The multiplier (0...1) the zones put on a clip at timeline time `t`.
    static func factor(_ zones: [Zone], _ t: Double) -> Float {
        guard !zones.isEmpty else { return 1 }
        var f: Float = 1
        for z in zones {
            if t < z.start - Double(attack) || t > z.end + Double(release) { continue }
            let k: Double
            if t < z.start { k = (t - (z.start - Double(attack))) / Double(attack) }
            else if t <= z.end { k = 1 }
            else { k = 1 - (t - z.end) / Double(release) }
            let level = Float(1 + Double(z.gain - 1) * k)
            if level < f { f = level }
        }
        return f
    }
}

enum AudioNormalize {
    static let targetDb: Float = -2

    /// The gain (dB) that brings the loudest sample of `seconds` of `url`'s sound, from `from`, to the target; nil when the file has no
    /// sound there or it is silent. Blocking: run it off the main thread.
    static func measureGainDb(url: URL, from: Double, seconds: Double) -> Float? {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first, seconds > 0,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, from), preferredTimescale: 6000),
                                       duration: CMTime(seconds: seconds, preferredTimescale: 6000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var peak: Int32 = 0
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var data = [UInt8](repeating: 0, count: length)
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &data) == kCMBlockBufferNoErr else { continue }
            var i = 0
            while i + 1 < length {
                let v = Int32(Int16(bitPattern: UInt16(data[i]) | UInt16(data[i + 1]) << 8))
                let a = v < 0 ? -v : v
                if a > peak { peak = a }
                i += 2
            }
        }
        guard peak >= 16 else { return nil }
        let peakDb = 20 * log10(Float(peak) / 32768)
        return min(max(targetDb - peakDb, AudioFx.gainRange.lowerBound), AudioFx.gainRange.upperBound)
    }
}
