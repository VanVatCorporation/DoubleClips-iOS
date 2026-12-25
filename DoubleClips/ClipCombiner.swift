import Foundation

// MARK: - Join (the opposite of Split)
//
// Two clips that are the two halves of one source, side by side on one track, become one clip. The same rules as Desktop's and
// Android's `ClipCombiner`:
//
//   * `ClipCombiner.plan` says whether two clips can be joined and what differs between them. The hard rules (`Refusal`) have no popup:
//     they protect the footage. A joined clip never brings back source the person cut out, and never swallows a transition.
//   * The editor asks ONE question when the two clips look different at the seam (`Policy`).
//   * `ClipCombiner.combine` builds the joined clip as a NEW object, so the two originals are never touched and undo is exactly putting
//     them back (`CombineClipsCommand`).
//
// Pure logic: no UI, no AVFoundation.

enum ClipCombiner {

    typealias Clip = EditingView.Clip
    typealias Keyframe = EditingView.Keyframe
    typealias ValueType = EditingView.VideoProperties.ValueType

    /// Why two clips cannot be joined; `.none` = they can.
    enum Refusal {
        case none, unsupported, track, kind, source, reverse, sourceGap, timeGap, transition

        /// The text of the "can't be joined" alert (English is the key, see vi.lproj).
        var message: String {
            switch self {
            case .none: return ""
            case .unsupported: return L("Only video, audio and image clips can be joined.")
            case .track: return L("The two clips are on different tracks.")
            case .kind: return L("The two clips are not the same kind of clip.")
            case .source: return L("The two clips come from different files.")
            case .reverse: return L("One clip is reversed and the other is not.")
            case .sourceGap: return L("Some footage between the two clips was cut out, and joining them would bring it back.")
            case .timeGap: return L("The two clips don't touch on the timeline.")
            case .transition: return L("There is a transition between the two clips. Remove it to join them.")
            }
        }
    }

    /// What the person decides when the two clips look different at the seam.
    enum Policy {
        /// Nothing differs: both clips' keyframes carry on, de-duplicated.
        case same
        /// The first (left) clip's look for the whole clip.
        case first
        /// The second (right) clip's look for the whole clip.
        case second
        /// The first clip's values run to the cut and the second's start exactly there (keyframes at the seam).
        case hold
    }

    /// One thing that differs at the seam. `channel` is nil for what keyframes cannot animate (mute, masks, ...).
    struct Difference {
        let id: String
        let channel: ValueType?
        let label: String
        var keyframable: Bool { channel != nil }
    }

    struct Plan {
        let refusal: Refusal
        let differences: [Difference]
        /// "Hold at the cut" is possible: there are differences and every one of them can be keyframed.
        var canHold: Bool { !differences.isEmpty && differences.allSatisfy { $0.keyframable } }
        var ok: Bool { refusal == .none }
    }

    /// The properties compared at the seam and held by "Hold at the cut": the same 14 as Desktop and Android.
    static let seamChannels: [ValueType] = [.posX, .posY, .rot, .scaleX, .scaleY, .pivotX, .pivotY, .opacity,
                                            .speed, .volume, .hue, .saturation, .brightness, .temperature]

    // MARK: Rules

    /// Half a frame, in seconds: how far two edges may be apart and still count as meeting.
    static func tolerance(frameRate: Int) -> Float { frameRate > 0 ? 0.5 / Float(frameRate) : 0.005 }

    /// {earlier, later} on the timeline.
    static func inTimelineOrder(_ a: Clip, _ b: Clip) -> (left: Clip, right: Clip) {
        a.startTime <= b.startTime ? (a, b) : (b, a)
    }

    private static func joinable(_ t: EditingView.ClipType) -> Bool { t == .video || t == .audio || t == .image }

    /// A reversed video plays its used range backwards: its left edge is the source's END.
    private static func playsBackwards(_ c: Clip) -> Bool { (c.type == .video || c.type == .audio) && c.isReverse }

    /// The source's full length (a clip decoded from partial JSON can have originalDuration == 0: derive it, as splitClip does).
    private static func sourceLength(_ c: Clip) -> Float {
        c.originalDuration > 0 ? c.originalDuration : (c.startClipTrim + c.duration + c.endClipTrim)
    }

    /// Hard rules only. `left` must be the one on the left on the timeline.
    static func check(_ left: Clip, _ right: Clip, frameRate: Int) -> Refusal {
        if left === right { return .unsupported }
        guard joinable(left.type), joinable(right.type) else { return .unsupported }
        if left.trackIndex != right.trackIndex { return .track }
        if left.type != right.type { return .kind }
        let tol = tolerance(frameRate: frameRate)
        let lengthL = sourceLength(left), lengthR = sourceLength(right)
        if left.clipName != right.clipName || abs(lengthL - lengthR) > tol { return .source }
        if left.isReverse != right.isReverse { return .reverse }
        // The source ranges must continue each other. Forward: where the left one stops using the file is where the right one starts.
        // Reversed: the left one plays the LATER half, so its start is where the right one's end is.
        let continues = playsBackwards(left)
            ? abs(left.startClipTrim - (lengthR - right.endClipTrim)) <= tol
            : abs((lengthL - left.endClipTrim) - right.startClipTrim) <= tol
        if !continues { return .sourceGap }
        if abs((left.startTime + left.duration) - right.startTime) > tol { return .timeGap }
        if transitionOnSeam(left) { return .transition }
        return .none
    }

    /// A transition that does something sits at the end of the left clip (a placeholder with style "none" does not count).
    private static func transitionOnSeam(_ left: Clip) -> Bool {
        guard left.endTransitionEnabled, let t = left.endTransition else { return false }
        // Only pictures are ever blended, and touching clips have a placeholder with a duration: its style says whether anything is drawn.
        guard TransitionPlan.isPicture(left) else { return false }
        let style = TransitionPlan.normalizedStyle(t.effect.style)
        return !style.isEmpty && style != "none"
    }

    /// The rules, plus what differs at the seam.
    static func plan(_ left: Clip, _ right: Clip, frameRate: Int) -> Plan {
        let refusal = check(left, right, frameRate: frameRate)
        if refusal != .none { return Plan(refusal: refusal, differences: []) }
        return Plan(refusal: .none, differences: differences(left, right))
    }

    /// The two clips of a seam at `time` for the selected clip: the one on its left or on its right, whichever touches the playhead,
    /// when the pair can be joined. nil when the playhead is not on a seam or the pair is refused.
    static func pairAtSeam(timeline: EditingView.Timeline, selected: Clip, time: Float, frameRate: Int) -> (left: Clip, right: Clip)? {
        guard timeline.tracks.indices.contains(selected.trackIndex) else { return nil }
        let tol = tolerance(frameRate: frameRate)
        let start = selected.startTime, end = selected.startTime + selected.duration
        for other in timeline.tracks[selected.trackIndex].clips where other !== selected {
            var pair: (left: Clip, right: Clip)?
            if abs(time - start) <= tol && abs((other.startTime + other.duration) - start) <= tol { pair = (other, selected) }
            else if abs(time - end) <= tol && abs(other.startTime - end) <= tol { pair = (selected, other) }
            if let pair, check(pair.left, pair.right, frameRate: frameRate) == .none { return pair }
        }
        return nil
    }

    /// No other clip of the track sits where the joined clip now reaches (it can be longer when the speeds differ).
    static func fits(timeline: EditingView.Timeline, left: Clip, right: Clip, merged: Clip, frameRate: Int) -> Bool {
        let tol = tolerance(frameRate: frameRate)
        let end = merged.startTime + merged.duration
        if end <= right.startTime + right.duration + tol { return true }   // not longer than the two were
        guard timeline.tracks.indices.contains(left.trackIndex) else { return true }
        for c in timeline.tracks[left.trackIndex].clips where c !== left && c !== right {
            if c.startTime < end - tol && c.startTime + c.duration > merged.startTime + tol { return false }
        }
        return true
    }

    // MARK: Differences

    private static func valueAtLocal(_ c: Clip, _ t: ValueType, _ local: Float) -> Float {
        c.keyframes.value(for: t, clip: c, at: c.startTime + local)
    }

    private static func json<T: Encodable>(_ v: T?) -> String? {
        guard let v else { return nil }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(v)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func differences(_ left: Clip, _ right: Clip) -> [Difference] {
        var out: [Difference] = []
        for t in seamChannels {
            let a = valueAtLocal(left, t, left.duration)
            let b = valueAtLocal(right, t, 0)
            let tol = max(Float(0.0051), 1e-5 * abs(a))
            if abs(a - b) > tol {
                out.append(Difference(id: "\(t.rawValue)", channel: t, label: L(EditingView.VideoProperties.displayName(for: t))))
            }
        }
        if left.isMute != right.isMute { out.append(Difference(id: "mute", channel: nil, label: L("Mute"))) }
        if abs(left.audioVolume - right.audioVolume) > 0.0051 { out.append(Difference(id: "audioVolume", channel: nil, label: L("Clip volume"))) }
        if left.blendMode != right.blendMode { out.append(Difference(id: "blend", channel: nil, label: L("Blend mode"))) }
        if maskLooks(left.masks) != maskLooks(right.masks) { out.append(Difference(id: "masks", channel: nil, label: L("Masks"))) }
        if left.removeBackground != right.removeBackground || left.removeBackgroundFeather != right.removeBackgroundFeather
            || left.removeBackgroundShift != right.removeBackgroundShift || left.removeBackgroundSharpness != right.removeBackgroundSharpness
            || left.chromaKeys != right.chromaKeys {
            out.append(Difference(id: "background", channel: nil, label: L("Background")))
        }
        if !effectsCompatible(left, right) { out.append(Difference(id: "clipEffect", channel: nil, label: L("Clip effect"))) }
        if left.opticalFlow != right.opticalFlow || left.motionBlur != right.motionBlur || left.velocityEffect != right.velocityEffect {
            out.append(Difference(id: "motion", channel: nil, label: L("Motion")))
        }
        // The two halves of a split clip hold the same slider keyframes, seen from their own starts.
        var ahead = right.colorGrade
        ahead?.shiftKeys(right.startTime - left.startTime)
        func rounded(_ g: ColorGrade?) -> ColorGrade? {
            var out = g
            if let keys = g?.keys { out?.keys = keys.mapValues { list in list.map { [($0[0] * 100).rounded(), $0[1]] } } }
            return out
        }
        if rounded(ahead) != rounded(left.colorGrade) { out.append(Difference(id: "color", channel: nil, label: L("Color grading"))) }
        if emptyToNil(left.additionalFFmpegCommand) != emptyToNil(right.additionalFFmpegCommand) {
            out.append(Difference(id: "ffmpeg", channel: nil, label: L("Custom FFmpeg command")))
        }
        if !sameAnimation(left.comboAnimation, right.comboAnimation) {
            out.append(Difference(id: "combo", channel: nil, label: L("Combo animation")))
        }
        return out
    }

    private static func emptyToNil(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }

    private static func sameAnimation(_ a: EditingView.AnimationClip, _ b: EditingView.AnimationClip) -> Bool {
        guard a.type == b.type else { return false }
        return a.type == "none" || abs(a.duration - b.duration) < 0.001
    }

    /// The masks agree when each has the same shape and settings; their keyframes are not compared (they are joined).
    private static func maskLooks(_ masks: [EditingView.ClipMask]) -> [EditingView.ClipMask] {
        masks.map { var m = $0; m.keys = []; return m }
    }

    // MARK: Clip effect
    //
    // iOS cuts the window of a clip's own effect when the clip is split (Android and Desktop copy it to both halves), so the two halves of
    // one effect do not look equal. They are recognised here: "no difference" means the joined clip looks the same as the two did.

    private static let eps = 0.0005

    private static func sameEffectLook(_ a: EditingView.EffectTemplate, _ b: EditingView.EffectTemplate) -> Bool {
        var x = a, y = b
        x.offset = 0; x.duration = 0; y.offset = 0; y.duration = 0
        return json(x) == json(y)
    }

    /// The joined clip's effect and whether the two clips' effects fit together (`nil, true` = no effect at all).
    private static func joinedEffect(_ left: Clip, _ right: Clip) -> (effect: EditingView.EffectTemplate?, compatible: Bool) {
        let dL = Double(left.duration)
        switch (left.clipEffect, right.clipEffect) {
        case (nil, nil):
            return (nil, true)
        case (let l?, let r?):
            if json(l) == json(r) { return (l, true) }                                   // the same on both (Android / Desktop split)
            guard sameEffectLook(l, r) else { return (l, false) }
            // One window cut in two: the left reaches the end of its half, the right opens at its start.
            let leftReachesEnd = l.duration <= 0 || max(l.offset, 0) + l.duration >= dL - eps
            let rightOpensAtStart = max(r.offset, 0) <= eps
            guard leftReachesEnd, rightOpensAtStart else { return (l, false) }
            var merged = l
            merged.duration = r.duration <= 0 ? 0 : dL + r.duration - max(l.offset, 0)
            return (merged, true)
        case (let l?, nil):
            // The window closed inside the left half (a window that reaches its end would have been cut into the right half too).
            let closesInside = l.duration > 0 && max(l.offset, 0) + l.duration < dL - eps
            return (l, closesInside)
        case (nil, let r?):
            // The window opened after the cut: it moves by the left half's length. (An effect meant for the right clip only has
            // the same effect: it plays from where the right clip starts.)
            var merged = r
            merged.offset = max(r.offset, 0) + dL
            return (merged, true)
        }
    }

    private static func effectsCompatible(_ left: Clip, _ right: Clip) -> Bool { joinedEffect(left, right).compatible }

    // MARK: The joined clip

    /// Builds the joined clip. The first clip is the base (its copy), the second one is folded in. The two originals are left exactly as
    /// they were.
    ///
    /// - Trims are the source union: forward, start from the first and end from the second; reversed, start from the second and end
    ///   from the first.
    /// - The second clip's keyframes shift by the first one's length; a keyframe that lands on the seam twice is kept once.
    /// - The first clip's in-animation and the second's out-animation stay at the clip's two edges; the transition at the end is the
    ///   second clip's.
    ///
    /// `policy` is `.same` when `Plan.differences` is empty, otherwise what the person chose.
    static func combine(_ left: Clip, _ right: Clip, policy: Policy, frameRate: Int) -> Clip {
        let dL = left.duration
        let tol = tolerance(frameRate: frameRate)
        let fromRight = policy == .second

        let m = left.copy()
        m.motionTracking = nil   // the keyframes stay; they are no longer one clip's track
        m.startTime = left.startTime
        // the joined clip fades in like the first piece and out like the second
        m.audioFadeOut = right.audioFadeOut
        m.trackIndex = left.trackIndex

        // Everything that is "how the clip looks" comes from the clip the person picked (the first one unless told otherwise).
        if fromRight {
            m.videoProperties = right.videoProperties
            m.isMute = right.isMute
            m.audioGainDb = right.audioGainDb
            m.audioPan = right.audioPan
            m.audioVolumeL = right.audioVolumeL
            m.audioVolumeR = right.audioVolumeR
            m.audioVolume = right.audioVolume
            m.blendMode = right.blendMode
            m.chromaKeys = right.chromaKeys
            m.removeBackground = right.removeBackground
            m.removeBackgroundFeather = right.removeBackgroundFeather
            m.removeBackgroundShift = right.removeBackgroundShift
            m.removeBackgroundSharpness = right.removeBackgroundSharpness
            m.clipEffect = right.clipEffect
            m.opticalFlow = right.opticalFlow
            m.velocityEffect = right.velocityEffect
            m.colorGrade = right.colorGrade
            m.colorGrade?.shiftKeys(right.startTime - left.startTime)
            m.motionBlur = right.motionBlur
            m.additionalFFmpegCommand = right.additionalFFmpegCommand
            m.comboAnimation = right.comboAnimation
        } else {
            m.clipEffect = joinedEffect(left, right).effect
        }
        m.isLockedForTemplate = left.isLockedForTemplate || right.isLockedForTemplate
        m.reversedCopy = left.reversedCopy ?? right.reversedCopy        // one copy of the source, shared

        // Animations and transition stay at the edges they belong to.
        m.inAnimation = left.inAnimation
        m.outAnimation = right.outAnimation
        m.textAnimations.entrance = left.textAnimations.entrance
        m.textAnimations.exit = right.textAnimations.exit
        m.endTransition = right.endTransition
        m.endTransitionEnabled = right.endTransitionEnabled

        // Keyframes.
        // The halves of a split clip as it left them: the first one's keyframes are the whole animation. Otherwise what the first clip keeps
        // past its end must not run into the second.
        let halves = policy == .same && KeyframeCut.untouchedHalf(left, right, tolerance: tol, frameRate: frameRate)
        var first = left.keyframes
        if !halves && policy != .first { KeyframeCut.foldEnd(&first, left.videoProperties, end: dL, frameRate: frameRate) }
        var fromLeftKeys: [Keyframe] = policy == .second ? [] : first.keyframes
        var fromRightKeys: [Keyframe] = []
        if policy != .first && !halves {
            fromRightKeys = right.keyframes.keyframes.map { key in
                var k = key
                k.time += dL
                k.frame = frameOf(k.time, frameRate)
                return k
            }
        }
        if policy == .hold {
            for d in differences(left, right) {
                if let channel = d.channel {
                    holdAtSeam(channel, left: left, right: right, fromLeft: &fromLeftKeys, fromRight: &fromRightKeys,
                               dL: dL, tol: tol, frameRate: frameRate)
                }
            }
        }
        m.keyframes = EditingView.AnimatedProperty(keyframes: sortedWithoutRepeats(fromLeftKeys + fromRightKeys, tol: tol))

        m.masks = joinMasks(left, right, policy: policy, dL: dL, tol: tol)

        // The source range and the length.
        let backwards = playsBackwards(left)
        let newStart = backwards ? right.startClipTrim : left.startClipTrim
        let newEnd = backwards ? left.endClipTrim : right.endClipTrim
        m.originalDuration = sourceLength(left)
        m.startClipTrim = newStart
        m.endClipTrim = newEnd
        if policy == .first || policy == .second {
            // Dropping a clip's keyframes or taking its speed can change how long the source takes.
            m.duration = lengthFromSource(m, fallback: dL + right.duration)
        } else {
            m.duration = dL + right.duration
        }
        return m
    }

    private static func lengthFromSource(_ m: Clip, fallback: Float) -> Float {
        guard m.hasSource, m.originalDuration > 0 else { return fallback }
        return max(m.fittedDuration(), 0.01)
    }

    private static func frameOf(_ time: Float, _ frameRate: Int) -> Int64 {
        frameRate > 0 ? Int64((time * Float(frameRate)).rounded()) : 0
    }

    /// "Hold at the cut" for one property: the first clip's value runs to the cut (a keyframe there, set to Hold) and the second clip's
    /// value starts exactly at the cut (a keyframe there). Keys of the first clip past the cut and keys of the second before it are
    /// folded into those two, so nothing leaks across. A key that sits on the seam and also holds other properties keeps them: the
    /// property leaves it and gets a keyframe of its own.
    private static func holdAtSeam(_ t: ValueType, left: Clip, right: Clip,
                                   fromLeft: inout [Keyframe], fromRight: inout [Keyframe],
                                   dL: Float, tol: Float, frameRate: Int) {
        let vL = valueAtLocal(left, t, left.duration)
        let vR = valueAtLocal(right, t, 0)

        // First clip: keys past the cut go; the property is then held at the cut.
        for i in fromLeft.indices where fromLeft[i].animates(t) && (fromLeft[i].time > dL + tol || abs(fromLeft[i].time - dL) <= tol) {
            fromLeft[i].animate(t, false)
        }
        fromLeft.removeAll { $0.channels?.isEmpty == true }
        var look = left.keyframes.resolved(clip: left, at: left.startTime + left.duration)
        look.setValue(vL, t)
        fromLeft.append(Keyframe(time: dL, value: look, easing: .none, frame: frameOf(dL, frameRate), channels: [t]))

        // Second clip: keys before the cut go (the part of its curve that ran before it started); a key at the cut keeps its value.
        var lastBefore: EditingView.EasingType = .linear
        var atCut = false
        for i in fromRight.indices where fromRight[i].animates(t) {
            if fromRight[i].time < dL - tol {
                lastBefore = fromRight[i].easing
                fromRight[i].animate(t, false)
            } else if abs(fromRight[i].time - dL) <= tol {
                fromRight[i].value.setValue(vR, t)
                atCut = true
            }
        }
        fromRight.removeAll { $0.channels?.isEmpty == true }
        if !atCut {
            var start = right.keyframes.resolved(clip: right, at: right.startTime)
            start.setValue(vR, t)
            fromRight.append(Keyframe(time: dL, value: start, easing: lastBefore == .none ? .linear : lastBefore,
                                      frame: frameOf(dL, frameRate), channels: [t]))
        }
    }

    // MARK: Keyframe clean-up

    private static func sameKey(_ a: Keyframe, _ b: Keyframe, tol: Float) -> Bool {
        abs(a.time - b.time) <= tol && a.easing == b.easing && Set(a.channelList) == Set(b.channelList) && a.value == b.value
    }

    /// Time order (stable: the first clip's key stays before the second's at the same time), with identical keys kept once.
    private static func sortedWithoutRepeats(_ keys: [Keyframe], tol: Float) -> [Keyframe] {
        let sorted = keys.enumerated().sorted { x, y in
            x.element.time != y.element.time ? x.element.time < y.element.time : x.offset < y.offset
        }.map { $0.element }
        var out: [Keyframe] = []
        for k in sorted {
            var repeated = false
            var i = out.count - 1
            while i >= 0 && k.time - out[i].time <= tol {
                if sameKey(out[i], k, tol: tol) { repeated = true; break }
                i -= 1
            }
            if !repeated { out.append(k) }
        }
        return out
    }

    // MARK: Masks

    private static func joinMasks(_ left: Clip, _ right: Clip, policy: Policy, dL: Float, tol: Float) -> [EditingView.ClipMask] {
        func shifted(_ masks: [EditingView.ClipMask]) -> [EditingView.ClipMask] {
            masks.map { mask in
                var m = mask
                m.keys = m.keys.map { var k = $0; k.time += dL; return k }
                return m
            }
        }
        if policy == .first { return left.masks }
        let rightMasks = shifted(right.masks)
        if policy == .second { return rightMasks }
        // The masks agree (or the person would have had to pick): keep the first's and add the second's keys, kept once.
        var out = left.masks
        for i in out.indices where i < rightMasks.count {
            let all = (out[i].keys + rightMasks[i].keys).enumerated().sorted { x, y in
                x.element.time != y.element.time ? x.element.time < y.element.time : x.offset < y.offset
            }.map { $0.element }
            var unique: [EditingView.MaskKeyframe] = []
            for k in all {
                var repeated = false
                var j = unique.count - 1
                while j >= 0 && k.time - unique[j].time <= tol {
                    if unique[j].easing == k.easing && unique[j].values == k.values { repeated = true; break }
                    j -= 1
                }
                if !repeated { unique.append(k) }
            }
            out[i].keys = unique
        }
        return out
    }
}

// MARK: - Undo

/// Joins two clips (see `ClipCombiner`) as one undo step. The joined clip is a new object and the two clips it replaces are never edited,
/// so Undo puts back exactly what was there. Redo puts back the SAME joined clip, so commands recorded after the join stay valid.
/// Mirrors `SplitClipCommand`.
final class CombineClipsCommand: EditCommand {
    let timeline: EditingView.Timeline
    let left: EditingView.Clip
    let right: EditingView.Clip
    let merged: EditingView.Clip
    private var joined = false

    init(timeline: EditingView.Timeline, left: EditingView.Clip, right: EditingView.Clip, merged: EditingView.Clip) {
        self.timeline = timeline
        self.left = left
        self.right = right
        self.merged = merged
    }

    var description: String { "Join Clips: \(left.clipName)" }

    private var track: EditingView.Track? {
        timeline.tracks.indices.contains(left.trackIndex) ? timeline.tracks[left.trackIndex] : nil
    }

    func execute() {
        guard !joined, let track else { return }
        track.removeClip(left)
        track.removeClip(right)
        track.addClip(merged)
        track.sortClips()
        joined = true
    }

    func undo() {
        guard joined, let track else { return }
        track.removeClip(merged)
        track.addClip(left)
        track.addClip(right)
        track.sortClips()
        joined = false
    }
}
