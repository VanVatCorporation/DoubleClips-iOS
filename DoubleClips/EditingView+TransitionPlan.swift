import Foundation

// MARK: - Transition plan (timing only, no AVFoundation)
//
// A transition belongs to the END of a clip ("A") and joins it to the next clip on the same track
// ("B"): Android's Clip.endTransition / endTransitionEnabled. This file decides WHEN the blend
// happens and how far each clip has to be shown beyond its own range, from the same numbers as
// TransitionTiming.java on Android and desktop (T = end of A = the cut, d = duration, o = custom offset):
//
//     END_FIRST     [T - d, T)              the first clip ends inside the blend, which finishes at the cut
//     OVERLAP       [T - d/2, T + d/2)      half on each side
//     BEGIN_SECOND  [T, T + d)              starts at the cut
//     CUSTOM        [T + o - d/2, T + o + d/2)   the middle of the blend sits o seconds from the cut (below 0 = earlier)
//
// Files made before the offset was stored have their OVERLAP where END_FIRST is now; `TransitionClip.timing`
// reads them that way, so an older project keeps its look.
//
// While the blend runs, both clips draw at the SAME timeline position (not shifted):
//   - B shows the footage that lies before its trim-in point (or its first frame, held, when the
//     clip isn't trimmed there) -> "pre-roll", `preRoll[B]`
//   - A keeps going past its nominal end when the window reaches beyond it, with the
//     footage after its trim-out, or its last frame held -> "post-roll", `postRoll[A]`
// and after the blend the new clip simply takes over: A is visible only until the window's end, B
// from the window's start (a custom blend may finish before the cut: B is then already showing).
//
// Same rules as the Android knot: the two clips must touch (within the snap threshold) and be the
// neighbours in start-time order. Only pictures transition (video / image on both sides), as in
// Android's GPU export; text, effect and audio clips are skipped.

struct TransitionPlan {
    
    struct Window {
        let aID: UUID
        let bID: UUID
        let style: String           // normalized: trimmed, lower case
        let start: Float
        let end: Float
        var duration: Float { end - start }
    }
    
    var windows: [Window] = []
    /// Seconds a clip must be shown BEFORE its nominal start (it is the B of a transition).
    var preRoll: [UUID: Float] = [:]
    /// Seconds a clip must be shown AFTER its nominal end (it is the A of a transition).
    var postRoll: [UUID: Float] = [:]
    /// Where a clip's picture starts / stops, when that differs from its nominal range.
    var visibleStart: [UUID: Float] = [:]
    var visibleEnd: [UUID: Float] = [:]
    
    // MARK: Helpers shared with the knot UI
    
    static func normalizedStyle(_ style: String?) -> String {
        (style ?? "none").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    
    static func isPicture(_ clip: EditingView.Clip) -> Bool {
        clip.type == .video || clip.type == .image
    }
    
    /// Neighbouring clips that touch: the places where Android shows a transition knot.
    static func adjacentPairs(in clips: [EditingView.Clip]) -> [(a: EditingView.Clip, b: EditingView.Clip)] {
        let sorted = clips.sorted { $0.startTime < $1.startTime }
        guard sorted.count > 1 else { return [] }
        var pairs: [(a: EditingView.Clip, b: EditingView.Clip)] = []
        for i in 0..<(sorted.count - 1) {
            let a = sorted[i], b = sorted[i + 1]
            guard a.duration > 0, b.duration > 0 else { continue }
            if abs(b.startTime - (a.startTime + a.duration)) <= Constants.TRACK_CLIPS_SNAP_THRESHOLD_SECONDS {
                pairs.append((a, b))
            }
        }
        return pairs
    }
    
    /// A custom offset kept where the shortest blend still fits: from the start of A to the end of B.
    static func clampOffset(_ offset: Float, a: EditingView.Clip, b: EditingView.Clip) -> Float {
        let least = Constants.TRANSITION_MIN_SECONDS / 2
        guard offset.isFinite else { return 0 }
        return max(min(0, least - a.duration), min(max(0, b.duration - least), offset))
    }
    
    /// Longest blend that fits: END_FIRST lies in A and BEGIN_SECOND in B. OVERLAP takes half from each side and may be as long as the
    /// shorter clip, so a clip with an overlap at both ends has room for both. CUSTOM must start after A does and finish before B does.
    static func maxDuration(mode: EditingView.TransitionClip.TransitionMode, offset: Float, a: EditingView.Clip, b: EditingView.Clip) -> Float {
        switch mode {
        case .endFirst: return a.duration
        case .overlap: return min(a.duration, b.duration)
        case .beginSecond: return b.duration
        case .custom:
            let o = clampOffset(offset, a: a, b: b)
            return max(0, 2 * min(a.duration + o, b.duration - o))
        }
    }
    
    static func maxDuration(_ t: EditingView.TransitionClip, a: EditingView.Clip, b: EditingView.Clip) -> Float {
        maxDuration(mode: t.timing, offset: t.offset ?? 0, a: a, b: b)
    }
    
    /// Seconds from the cut to the middle of the blend.
    static func centre(mode: EditingView.TransitionClip.TransitionMode, duration: Float, offset: Float) -> Float {
        switch mode {
        case .endFirst: return -duration / 2
        case .overlap: return 0
        case .beginSecond: return duration / 2
        case .custom: return offset
        }
    }
    
    /// The window's start and end for a transition of `duration` at the cut `cut`.
    static func windowRange(mode: EditingView.TransitionClip.TransitionMode, cut: Float, duration: Float, offset: Float) -> (start: Float, end: Float) {
        switch mode {       // the ends that lie on the cut are the cut exactly
        case .endFirst: return (cut - duration, cut)
        case .beginSecond: return (cut, cut + duration)
        case .overlap, .custom:
            let middle = cut + centre(mode: mode, duration: duration, offset: offset)
            return (middle - duration / 2, middle + duration / 2)
        }
    }
    
    // MARK: Building
    
    static func make(clips: [EditingView.Clip]) -> TransitionPlan {
        var plan = TransitionPlan()
        for (a, b) in adjacentPairs(in: clips) {
            guard a.endTransitionEnabled, let transition = a.endTransition else { continue }
            let style = normalizedStyle(transition.effect.style)
            guard style != "none", !style.isEmpty, isPicture(a), isPicture(b) else { continue }
            
            let limit = maxDuration(transition, a: a, b: b)
            let duration = min(max(transition.duration, 0), limit)
            guard duration >= Constants.TRANSITION_MIN_SECONDS - 0.0001 else { continue }
            
            let cut = a.startTime + a.duration
            let range = windowRange(mode: transition.timing, cut: cut, duration: duration,
                                    offset: clampOffset(transition.offset ?? 0, a: a, b: b))
            
            plan.windows.append(Window(aID: a.id, bID: b.id, style: style, start: range.start, end: range.end))
            plan.preRoll[b.id] = max(plan.preRoll[b.id] ?? 0, max(0, b.startTime - range.start))
            plan.postRoll[a.id] = max(plan.postRoll[a.id] ?? 0, max(0, range.end - cut))
            plan.visibleStart[b.id] = range.start
            plan.visibleEnd[a.id] = range.end
        }
        return plan
    }
}
