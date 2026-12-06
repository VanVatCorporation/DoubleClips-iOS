import AVFoundation
import MediaToolbox

// MARK: - Audio effects: gain, pan, left / right volume, fades
//
// The same clip fields and maths as Android and Desktop (AudioFx.java): `audioGainDb`, `audioPan` (a balance: centre keeps both
// channels, towards one side the other channel falls to 0), `audioVolumeL` / `audioVolumeR` and `audioFadeIn` / `audioFadeOut`
// (seconds of the clip's own timeline time, linear like FFmpeg's afade). Every field at its default changes nothing.
//
// AVAudioMix can only change a track's overall volume, so these effects run in an MTAudioProcessingTap on the composition audio
// track (one per timeline track that needs one). The tap sees the track's own time, which is the composition's (= the timeline's),
// so each clip's piece is found by its start and length. Preview (AVPlayerItem.audioMix) and export (the reader's audio mix) use
// the same mix, so they agree. The clip's plain / keyframed volume stays the AVAudioMix ramps of EditingView+AudioVolume.swift.

extension EditingView.Clip {
    /// Whether any audio effect changes the sound.
    var hasAudioFx: Bool {
        audioGainDb != 0 || audioPan != 0 || audioVolumeL != 1 || audioVolumeR != 1 || audioFadeIn > 0 || audioFadeOut > 0
    }
}

enum AudioFx {
    static let gainRange: ClosedRange<Float> = -30...30
    static let channelMax: Float = 2

    /// One clip's effects as plain numbers, in timeline seconds (safe to hand to the audio thread).
    struct Segment {
        var start: Double
        var end: Double
        var left: Float
        var right: Float
        var fadeIn: Double
        var fadeOut: Double

        init(clip: EditingView.Clip) {
            start = Double(clip.startTime)
            end = Double(clip.startTime + clip.duration)
            let gain = powf(10, min(max(clip.audioGainDb, gainRange.lowerBound), gainRange.upperBound) / 20)
            let pan = min(max(clip.audioPan, -1), 1)
            left = gain * (pan > 0 ? 1 - pan : 1) * min(max(clip.audioVolumeL, 0), channelMax)
            right = gain * (pan < 0 ? 1 + pan : 1) * min(max(clip.audioVolumeR, 0), channelMax)
            let dur = Double(max(clip.duration, 0))
            var fi = min(max(Double(clip.audioFadeIn), 0), dur), fo = min(max(Double(clip.audioFadeOut), 0), dur)
            if fi + fo > dur, fi + fo > 0 { let k = dur / (fi + fo); fi *= k; fo *= k }
            fadeIn = fi
            fadeOut = fo
        }

        var isTrivial: Bool { left == 1 && right == 1 && fadeIn <= 0 && fadeOut <= 0 }

        /// The fade's multiplier at timeline time `t` (inside the clip).
        func fade(at t: Double) -> Float {
            var g = 1.0
            if fadeIn > 0, t - start < fadeIn { g = max(0, (t - start) / fadeIn) }
            if fadeOut > 0, end - t < fadeOut { g *= max(0, (end - t) / fadeOut) }
            return Float(g)
        }
    }

    /// What one tap works with: the clips of its track, and the format it was prepared with.
    final class TapContext {
        let segments: [Segment]
        var sampleRate: Double = 44100
        var isFloat = true
        var isNonInterleaved = true
        var bitsPerChannel: UInt32 = 32

        init(segments: [Segment]) { self.segments = segments.sorted { $0.start < $1.start } }

        func segment(at t: Double) -> Segment? {
            for s in segments where t >= s.start && t < s.end { return s }
            return nil
        }
    }

    /// A tap applying `segments` to an audio track, or nil when none of them changes anything (or the tap can't be made).
    static func makeTap(segments: [Segment]) -> MTAudioProcessingTap? {
        guard segments.contains(where: { !$0.isTrivial }) else { return nil }
        let context = TapContext(segments: segments)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(context).toOpaque()),
            init: tapInit, finalize: tapFinalize, prepare: tapPrepare, unprepare: nil, process: tapProcess)
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        guard status == noErr, let tap else {
            if let info = callbacks.clientInfo { Unmanaged<TapContext>.fromOpaque(info).release() }
            print("[AudioFx] Couldn't create the audio tap (\(status)): the effects are not heard")
            return nil
        }
        return tap
    }
}

// MARK: tap callbacks (plain C functions: no captures)

private let tapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    Unmanaged<AudioFx.TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
}

private let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, format in
    let context = Unmanaged<AudioFx.TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let asbd = format.pointee
    context.sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 44100
    context.isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
    context.isNonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    context.bitsPerChannel = asbd.mBitsPerChannel
}

private let tapProcess: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
    var range = CMTimeRange()
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, &range, numberFramesOut)
    guard status == noErr else { return }
    let context = Unmanaged<AudioFx.TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    // Only 32-bit float is touched (what AVFoundation hands a tap); anything else plays untouched.
    guard context.isFloat, context.bitsPerChannel == 32 else { return }
    let frames = Int(numberFramesOut.pointee)
    let start = range.start.isNumeric ? range.start.seconds : 0
    let rate = context.sampleRate
    let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)

    var segment: AudioFx.Segment?
    for f in 0..<frames {
        let t = start + Double(f) / rate
        if segment == nil || t < segment!.start || t >= segment!.end { segment = context.segment(at: t) }
        guard let s = segment, !s.isTrivial else { continue }
        let fade = s.fade(at: t)
        if context.isNonInterleaved {
            let channels = buffers.count
            for (index, buffer) in buffers.enumerated() {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let g = channels == 1 ? (s.left + s.right) / 2 : (index == 0 ? s.left : index == 1 ? s.right : (s.left + s.right) / 2)
                data[f] *= g * fade
            }
        } else if let buffer = buffers.first, let data = buffer.mData?.assumingMemoryBound(to: Float.self) {
            let channels = Int(max(buffer.mNumberChannels, 1))
            for c in 0..<channels {
                let g = channels == 1 ? (s.left + s.right) / 2 : (c == 0 ? s.left : c == 1 ? s.right : (s.left + s.right) / 2)
                data[f * channels + c] *= g * fade
            }
        }
    }
}
