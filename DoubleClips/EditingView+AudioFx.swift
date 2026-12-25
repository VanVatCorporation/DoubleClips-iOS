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

extension EditingView.VideoProperties.ValueType {
    /// The audio effects (gain, pan, left, right, pitch): like `strength`, held only by a keyframe that lists them.
    /// The In / Out animation strength: also held only by a keyframe that lists it.
    /// (The crop / zoom / pan channels are explicit-only the same way, so they ride on this flag too.)
    var isAnimStrength: Bool { self == .animInStrength || self == .animOutStrength || isCrop || isPerspective }
    var isCrop: Bool { self == .cropZoom || self == .cropRatio || self == .cropRot || self == .cropPanX || self == .cropPanY }
    var isPerspective: Bool { Self.perspective.contains(self) }
    /// The perspective corners: x, y of TL, TR, BR, BL.
    static let perspective: [Self] = [.perspX0, .perspY0, .perspX1, .perspY1, .perspX2, .perspY2, .perspX3, .perspY3]
    var isAudio: Bool { self == .audioGain || self == .audioPan || self == .audioLeft || self == .audioRight || self == .audioPitch }
}

extension EditingView.Clip {
    /// The first audio build kept gain / pan / left / right / pitch in the clip's own fields; they are values of its properties now
    /// (so they can be keyframed). Moves any such value over, once, when a clip is read.
    func migrateAudioFx() {
        if audioGainDb != 0 { videoProperties.valueAudioGain = audioGainDb; audioGainDb = 0 }
        if audioPan != 0 { videoProperties.valueAudioPan = audioPan; audioPan = 0 }
        if audioVolumeL != 1 { videoProperties.valueAudioLeft = audioVolumeL; audioVolumeL = 1 }
        if audioVolumeR != 1 { videoProperties.valueAudioRight = audioVolumeR; audioVolumeR = 1 }
        if audioPitchSemitones != 0 { videoProperties.valueAudioPitch = audioPitchSemitones; audioPitchSemitones = 0 }
    }

    /// Whether any audio effect changes the sound (a keyed channel counts).
    var hasAudioFx: Bool {
        let v = videoProperties
        return v.valueAudioGain != 0 || v.valueAudioPan != 0 || v.valueAudioLeft != 1 || v.valueAudioRight != 1
            || AudioFx.normalizeLinear(self) != 1 || AudioFx.channelsKeyed(self) || audioFadeIn > 0 || audioFadeOut > 0
            || VoiceFilter.active(voiceFilter, voiceFilterAmount)
    }
}

enum AudioFx {
    static let gainRange: ClosedRange<Float> = -30...30
    static let channelMax: Float = 2
    /// A keyed curve is sampled at most this many times for the audio thread.
    static let maxSamples = 2000

    // MARK: keys

    static func isKeyed(_ clip: EditingView.Clip, _ type: EditingView.VideoProperties.ValueType) -> Bool {
        clip.keyframes.isAnimated(type)
    }

    static func holders(_ clip: EditingView.Clip, _ type: EditingView.VideoProperties.ValueType) -> Int {
        clip.keyframes.keyframes.filter { $0.animates(type) }.count
    }

    /// The pitch only follows a curve with two or more keys (one key is just the value; the keyed pitch is experimental).
    static func pitchKeyed(_ clip: EditingView.Clip) -> Bool { holders(clip, .audioPitch) >= 2 }

    static func channelsKeyed(_ clip: EditingView.Clip) -> Bool {
        isKeyed(clip, .audioGain) || isKeyed(clip, .audioPan) || isKeyed(clip, .audioLeft) || isKeyed(clip, .audioRight)
    }

    /// The property at a global (timeline) time: through its keys when keyed, else the plain value.
    static func value(_ clip: EditingView.Clip, _ type: EditingView.VideoProperties.ValueType, at time: Float) -> Float {
        let raw = isKeyed(clip, type) ? clip.keyframes.value(for: type, clip: clip, at: time) : clip.videoProperties.value(type)
        return raw.isFinite ? raw : clip.videoProperties.value(type)
    }

    /// The pitch in semitones at a global time: the curve with two keys or more, else the single value (the one key's, or the plain one).
    static func pitch(_ clip: EditingView.Clip, at time: Float) -> Float {
        var v = clip.videoProperties.valueAudioPitch
        if pitchKeyed(clip) {
            v = value(clip, .audioPitch, at: time)
        } else if let k = clip.keyframes.keyframes.first(where: { $0.animates(.audioPitch) }) {
            v = k.value.valueAudioPitch
        }
        return min(max(v + VoiceFilter.pitch(clip.voiceFilter, clip.voiceFilterAmount), -12), 12)   // with what the voice filter adds
    }

    /// The multiplier of the clip's normalize (1 when it is off or measured nothing to change).
    static func normalizeLinear(_ clip: EditingView.Clip) -> Float {
        guard clip.audioNormalize, clip.audioNormalizeDb != 0 else { return 1 }
        return powf(10, min(max(clip.audioNormalizeDb, gainRange.lowerBound), gainRange.upperBound) / 20)
    }

    /// The left / right multipliers at a global time: normalize x gain x balance x channel volume.
    static func gains(_ clip: EditingView.Clip, at time: Float) -> (left: Float, right: Float) {
        let gain = normalizeLinear(clip) * powf(10, min(max(value(clip, .audioGain, at: time), gainRange.lowerBound), gainRange.upperBound) / 20)
        let pan = min(max(value(clip, .audioPan, at: time), -1), 1)
        let l = gain * (pan > 0 ? 1 - pan : 1) * min(max(value(clip, .audioLeft, at: time), 0), channelMax)
        let r = gain * (pan < 0 ? 1 + pan : 1) * min(max(value(clip, .audioRight, at: time), 0), channelMax)
        return (l, r)
    }

    /// One clip's effects as plain numbers, in timeline seconds (safe to hand to the audio thread).
    struct Segment {
        var start: Double
        var end: Double
        var left: Float
        var right: Float
        var fadeIn: Double
        var fadeOut: Double
        /// A keyed channel: the multipliers sampled over the clip (timeline seconds, ascending); empty when nothing is keyed.
        var times: [Double] = []
        var lefts: [Float] = []
        var rights: [Float] = []
        var voiceFilter: String?
        var voiceAmount: Float = 1

        init(clip: EditingView.Clip) {
            start = Double(clip.startTime)
            if VoiceFilter.active(clip.voiceFilter, clip.voiceFilterAmount) { voiceFilter = clip.voiceFilter; voiceAmount = clip.voiceFilterAmount }
            end = Double(clip.startTime + clip.duration)
            let g = AudioFx.gains(clip, at: clip.startTime)
            left = g.left
            right = g.right
            let dur = Double(max(clip.duration, 0))
            var fi = min(max(Double(clip.audioFadeIn), 0), dur), fo = min(max(Double(clip.audioFadeOut), 0), dur)
            if fi + fo > dur, fi + fo > 0 { let k = dur / (fi + fo); fi *= k; fo *= k }
            fadeIn = fi
            fadeOut = fo
            if AudioFx.channelsKeyed(clip) {
                var ts: [Double] = []
                let step = max(0.05, dur / Double(AudioFx.maxSamples - 2))
                var t = 0.0
                while t < dur { ts.append(t); t += step }
                ts.append(dur)
                for k in clip.keyframes.keyframes where k.animates(.audioGain) || k.animates(.audioPan) || k.animates(.audioLeft) || k.animates(.audioRight) {
                    let lt = Double(k.time)
                    if lt > 0, lt < dur { ts.append(lt) }
                }
                ts.sort()
                var last = -1.0
                for local in ts where local - last > 1e-4 {
                    last = local
                    let g = AudioFx.gains(clip, at: clip.startTime + Float(local))
                    times.append(Double(clip.startTime) + local)
                    lefts.append(g.left)
                    rights.append(g.right)
                }
            }
        }

        var isTrivial: Bool { voiceFilter == nil && times.isEmpty && left == 1 && right == 1 && fadeIn <= 0 && fadeOut <= 0 }

        /// The channel multipliers at timeline time `t`: the sampled curve (straight between samples) when keyed, else the plain pair.
        func gains(at t: Double) -> (left: Float, right: Float) {
            guard times.count > 1 else { return (left, right) }
            if t <= times[0] { return (lefts[0], rights[0]) }
            if t >= times[times.count - 1] { return (lefts[times.count - 1], rights[times.count - 1]) }
            var lo = 0, hi = times.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if times[mid] <= t { lo = mid } else { hi = mid }
            }
            let span = times[hi] - times[lo]
            let u = span > 0 ? Float((t - times[lo]) / span) : 0
            return (lefts[lo] + (lefts[hi] - lefts[lo]) * u, rights[lo] + (rights[hi] - rights[lo]) * u)
        }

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
        /// The clips' volume (plain, keyed, ducked) at a timeline time: this tap runs before the track's volume is applied, so the
        /// level meter scales what it measures by it.
        var volumeAt: ((Double) -> Float)?

        /// The clips' running voice filters (by segment), made when the tap learns its rate, and room to run them in.
        private var voices: [VoiceFilter.Chain?] = []
        private var scratch: UnsafeMutablePointer<Float>?
        private var scratchFrames = 0

        init(segments: [Segment]) { self.segments = segments.sorted { $0.start < $1.start } }

        deinit { scratch?.deallocate() }

        func prepareVoices(maxFrames: Int) {
            guard segments.contains(where: { $0.voiceFilter != nil }) else { return }
            voices = segments.map { $0.voiceFilter == nil ? nil : VoiceFilter.Chain($0.voiceFilter, $0.voiceAmount, rate: sampleRate) }
            scratch?.deallocate()
            scratch = .allocate(capacity: maxFrames * 2)
            scratchFrames = maxFrames
        }

        /// Runs each clip's voice filter over its part of the block, before the gains and fades.
        func filterVoices(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int, start: Double) {
            guard let scratch, frames <= scratchFrames, !voices.isEmpty, let first = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = isNonInterleaved ? buffers.count : Int(max(buffers[0].mNumberChannels, 1))
            for (i, s) in segments.enumerated() {
                guard let voice = voices[i] else { continue }
                let from = max(0, Int(((s.start - start) * sampleRate).rounded(.up))), to = min(frames, Int(((s.end - start) * sampleRate).rounded(.up)))
                guard to > from else { continue }
                let n = to - from
                // where channel c's samples are, and how far apart
                func at(_ c: Int) -> UnsafeMutablePointer<Float>? {
                    isNonInterleaved ? buffers[c].mData?.assumingMemoryBound(to: Float.self) : first + c
                }
                let step = isNonInterleaved ? 1 : channels
                guard let l = at(0), let r = at(channels > 1 ? 1 : 0) else { continue }
                for f in 0..<n { scratch[f * 2] = l[(from + f) * step]; scratch[f * 2 + 1] = r[(from + f) * step] }
                voice.process(scratch, frames: n, at: Int(((start - s.start) * sampleRate + Double(from)).rounded()))
                if channels == 1 {
                    for f in 0..<n { l[(from + f) * step] = (scratch[f * 2] + scratch[f * 2 + 1]) / 2 }
                } else {
                    for c in 0..<channels {
                        guard let out = at(c) else { continue }
                        for f in 0..<n { out[(from + f) * step] = scratch[f * 2 + min(c, 1)] }
                    }
                }
            }
        }

        func segment(at t: Double) -> Segment? {
            for s in segments where t >= s.start && t < s.end { return s }
            return nil
        }
    }

    /// A tap applying `segments` to an audio track, or nil when none of them changes anything (or the tap can't be made).
    static func makeTap(segments: [Segment], volumeAt: ((Double) -> Float)? = nil) -> MTAudioProcessingTap? {
        guard segments.contains(where: { !$0.isTrivial }) else { return nil }
        let context = TapContext(segments: segments)
        context.volumeAt = volumeAt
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
    let context = Unmanaged<AudioFx.TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
    AudioLevelMeter.shared.forget(ObjectIdentifier(context.takeUnretainedValue()))
    context.release()
}

private let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, maxFrames, format in
    let context = Unmanaged<AudioFx.TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let asbd = format.pointee
    context.sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 44100
    context.isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
    context.isNonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    context.bitsPerChannel = asbd.mBitsPerChannel
    context.prepareVoices(maxFrames: Int(maxFrames))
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
    context.filterVoices(buffers, frames: frames, start: start)

    var segment: AudioFx.Segment?
    for f in 0..<frames {
        let t = start + Double(f) / rate
        if segment == nil || t < segment!.start || t >= segment!.end { segment = context.segment(at: t) }
        guard let s = segment, !s.isTrivial else { continue }
        let fade = s.fade(at: t)
        let gl = s.gains(at: t)
        if context.isNonInterleaved {
            let channels = buffers.count
            for (index, buffer) in buffers.enumerated() {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let g = channels == 1 ? (gl.left + gl.right) / 2 : (index == 0 ? gl.left : index == 1 ? gl.right : (gl.left + gl.right) / 2)
                data[f] *= g * fade
            }
        } else if let buffer = buffers.first, let data = buffer.mData?.assumingMemoryBound(to: Float.self) {
            let channels = Int(max(buffer.mNumberChannels, 1))
            for c in 0..<channels {
                let g = channels == 1 ? (gl.left + gl.right) / 2 : (c == 0 ? gl.left : c == 1 ? gl.right : (gl.left + gl.right) / 2)
                data[f * channels + c] *= g * fade
            }
        }
    }

    // The level meter: what this track plays now (the volume the mix applies after this tap is taken into account).
    let peaks = AudioLevelMeter.peaks(bufferListInOut, frames: frames, isFloat: true, bits: 32, nonInterleaved: context.isNonInterleaved)
    let scale = context.volumeAt?(start + Double(frames) / rate / 2) ?? 1
    AudioLevelMeter.shared.report(ObjectIdentifier(context), left: min(1, peaks.left * scale), right: min(1, peaks.right * scale))
}
