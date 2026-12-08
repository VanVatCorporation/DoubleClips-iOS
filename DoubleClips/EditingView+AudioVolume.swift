import AVFoundation

// MARK: - Audio volume (static and keyframed)
//
// `VideoProperties.valueVolume` and its keyframe channel (`.volume`) existed (and the Volume row even had a keyframe
// diamond), but nothing ever applied them: neither the preview nor the export changed the loudness of a clip. This is
// the audio counterpart of Opacity: the clip's loudness over its own length, 1 = as recorded, 0 = silent, 2 = twice as loud.
//
// Preview and export read the SAME AVAudioMix (CompositionBuilder makes it once):
//   - a clip with a static volume that isn't 1 sets it at its start;
//   - a clip whose volume is keyframed gets a chain of short linear ramps along its length. AVFoundation only ramps
//     linearly, so each keyframe segment is cut into steps of at most 50 ms that follow the segment's easing curve
//     (a "hold" key is a step, the others are smooth to the ear);
//   - when nothing on the timeline changes any loudness the mix is nil, so untouched projects play exactly as before.
// Scrubbing (EditingView+Audio.swift) applies the same gain to its grains.
//
// Keyframe times are seconds into the clip on the TIMELINE (speed changes don't move them), the same clock the
// composition's audio track runs on, so no speed mapping is needed here.

extension EditingView {
    
    /// One clip's footage on a composition audio track, with what decides its loudness.
    struct AudioVolumeEntry {
        let trackID: CMPersistentTrackID
        let startTime: Float
        let duration: Float
        let baseProperties: VideoProperties
        let keyframes: AnimatedProperty
        /// Gain, pan, left / right volume and fades (EditingView+AudioFx.swift), applied by the track's audio tap.
        var fx: AudioFx.Segment? = nil
        /// The ducking zones that lower this clip (none for a clip that ducks others itself).
        var duck: [AudioDuck.Zone] = []
        
        /// Plain volume 1 and nothing animated: this clip needs no instruction of its own.
        var isTrivial: Bool {
            !keyframes.isAnimated(.volume) && abs(baseProperties.valueVolume - 1) < 0.0005 && duck.isEmpty
        }
    }
    
    enum AudioVolume {
        
        /// Loudest gain allowed (400 %): the slider goes to 2, a typed value may go further.
        static let maxGain: Float = 4
        /// Longest stretch one ramp covers.
        static let stepSeconds: Float = 0.05
        /// A very long clip uses longer steps instead of thousands of ramps.
        static let maxStepsPerClip = 4000
        
        /// The gain of a clip at a timeline time: the keyframed volume when some keyframe holds it, else the static one.
        static func gain(_ properties: VideoProperties, _ keyframes: AnimatedProperty,
                         clipStart: Float, at time: Float) -> Float {
            let raw = keyframes.isAnimated(.volume)
                ? keyframes.value(for: .volume, base: properties, clipStartTime: clipStart, at: time)
                : properties.valueVolume
            guard raw.isFinite else { return 1 }
            return min(max(raw, 0), maxGain)
        }
        
        /// nil when no clip changes its loudness.
        static func makeMix(_ entries: [AudioVolumeEntry], in composition: AVComposition) -> AVAudioMix? {
            func time(_ seconds: Float) -> CMTime { CMTime(seconds: Double(seconds), preferredTimescale: 6000) }
            
            var parameters: [AVAudioMixInputParameters] = []
            for (trackID, list) in Dictionary(grouping: entries, by: { $0.trackID }) {
                // A track where every clip is plain needs no instructions. As soon as one clip changes the level, EVERY clip
                // of the track gets one, or a quiet clip's level would carry on into the plain clip after it.
                let segments = list.compactMap { $0.fx }
                // The effects tap also feeds the level meter (before the volume, so it is told the volume); a track without one gets
                // a tap that only measures (after the volume).
                let sorted = list.sorted(by: { $0.startTime < $1.startTime })
                let volumeAt: (Double) -> Float = { t in
                    guard let entry = sorted.last(where: { Double($0.startTime) <= t }), t < Double(entry.startTime + entry.duration) else { return 1 }
                    let local = Float(t) - entry.startTime
                    return Self.gain(entry.baseProperties, entry.keyframes, clipStart: entry.startTime, at: entry.startTime + local)
                        * AudioDuck.factor(entry.duck, t)
                }
                let tap = AudioFx.makeTap(segments: segments, volumeAt: volumeAt) ?? AudioLevelMeter.makeTap()
                guard list.contains(where: { !$0.isTrivial }) || tap != nil,
                      let track = composition.track(withTrackID: trackID) else { continue }
                let input = AVMutableAudioMixInputParameters(track: track)
                input.audioTapProcessor = tap
                guard list.contains(where: { !$0.isTrivial }) else { parameters.append(input); continue }   // only the tap
                
                // AVFoundation throws when two ramps of a track overlap, even by a rounding sliver. So every break point is
                // converted to a CMTime ONCE and shared: the end of one ramp IS the start of the next, and nothing may start
                // before the previous instruction ended (clips are sequential on a track; this also survives a malformed overlap).
                var lastEnd = CMTime.zero
                
                for entry in list.sorted(by: { $0.startTime < $1.startTime }) where entry.duration > 0 {
                    func gain(at local: Float) -> Float {
                        let base = Self.gain(entry.baseProperties, entry.keyframes, clipStart: entry.startTime,
                                             at: entry.startTime + local)
                        return base * AudioDuck.factor(entry.duck, Double(entry.startTime + local))
                    }
                    
                    guard entry.keyframes.isAnimated(.volume) || !entry.duck.isEmpty else {
                        let at = max(time(entry.startTime), lastEnd)
                        input.setVolume(gain(at: 0), at: at)
                        lastEnd = at
                        continue
                    }
                    
                    // Break points: the clip's ends and every key that holds the volume, each stretch cut into short steps.
                    var points: [Float] = [0, entry.duration]
                    for key in entry.keyframes.keyframes where key.animates(.volume) && key.time > 0 && key.time < entry.duration {
                        points.append(key.time)
                    }
                    for zone in entry.duck {
                        for edge in [zone.start - Double(AudioDuck.attack), zone.start, zone.end, zone.end + Double(AudioDuck.release)] {
                            let local = Float(edge) - entry.startTime
                            if local > 0, local < entry.duration { points.append(local) }
                        }
                    }
                    points.sort()
                    let step = max(stepSeconds, entry.duration / Float(maxStepsPerClip))
                    var marks: [Float] = []
                    for i in 0..<(points.count - 1) {
                        let from = points[i], to = points[i + 1]
                        guard to - from > 0.0005 else { continue }
                        let pieces = max(1, Int((to - from) / step + 0.999))
                        for j in 0..<pieces { marks.append(from + (to - from) * Float(j) / Float(pieces)) }
                    }
                    marks.append(entry.duration)
                    
                    // One CMTime per mark, from the absolute time in Double (not Float): the same value ends one ramp and starts the next.
                    let times: [CMTime] = marks.map {
                        CMTime(seconds: Double(entry.startTime) + Double($0), preferredTimescale: 6000)
                    }
                    
                    var wroteAny = false
                    for i in 0..<(marks.count - 1) {
                        let start = max(times[i], lastEnd)
                        let end = times[i + 1]
                        guard end > start else { continue }              // empty or already covered
                        let startGain = gain(at: marks[i])
                        // The end of a step is read just before the next mark, so a key that holds its value (or the start
                        // of the next segment) isn't pulled into this step.
                        let endGain = gain(at: max(marks[i + 1] - 0.0002, marks[i]))
                        input.setVolumeRamp(fromStartVolume: startGain, toEndVolume: endGain,
                                            timeRange: CMTimeRange(start: start, end: end))
                        lastEnd = end
                        wroteAny = true
                    }
                    if !wroteAny {
                        let at = max(time(entry.startTime), lastEnd)
                        input.setVolume(gain(at: 0), at: at)
                        lastEnd = at
                    }
                }
                parameters.append(input)
            }
            guard !parameters.isEmpty else { return nil }
            let mix = AVMutableAudioMix()
            mix.inputParameters = parameters
            return mix
        }
    }
}
