import Foundation

/// Cutting an animation where a clip is cut. The second half of a split clip must not keep keyframes at negative times: what they still do
/// inside the clip becomes a keyframe at its start, holding the value of that moment, and the picture goes on as before.
///
/// - A property that is still moving at the cut gets a keyframe there. The rest of an eased movement keeps its shape: with the easing that
///   has it (the tail of an ease-out is an ease-out), else as a few straight pieces.
/// - A property whose keyframes are all before the cut no longer moves: it becomes a plain value, without keyframes.
///
/// The same rules on Desktop and Android.
enum KeyframeCut {
    typealias Keyframe = EditingView.Keyframe
    typealias Value = EditingView.VideoProperties.ValueType
    typealias Easing = EditingView.EasingType

    /// How far the cut movement may be from the original, as a part of the whole change. The speed decides the clip's length: stricter.
    private static let tolerance: Float = 0.01, speedTolerance: Float = 0.001
    private static let eps: Float = 1e-3

    /// Can the keyframe be seen in its clip (a trim, or a paste from a longer clip, can leave some outside; they come back with the edge)?
    static func inside(_ time: Float, _ clip: EditingView.Clip) -> Bool { time >= -0.01 && time <= clip.duration + 0.01 }

    /// Folds every keyframe before the clip's start into its start.
    static func foldStart(_ keys: inout EditingView.AnimatedProperty, _ base: inout EditingView.VideoProperties, frameRate: Int) {
        fold(&keys, &base, at: 0, start: true, frameRate)
    }

    /// Folds every keyframe after `end` (local seconds) into that moment.
    static func foldEnd(_ keys: inout EditingView.AnimatedProperty, _ base: EditingView.VideoProperties, end: Float, frameRate: Int) {
        var unused = base
        fold(&keys, &unused, at: end, start: false, frameRate)
    }

    private static func fold(_ keys: inout EditingView.AnimatedProperty, _ base: inout EditingView.VideoProperties, at: Float, start: Bool, _ frameRate: Int) {
        let whole = keys, plain = base
        let isOut: (Keyframe) -> Bool = { start ? $0.time < at - eps : $0.time > at + eps }
        let out = whole.keyframes.filter(isOut)
        var kept = whole.keyframes.filter { !isOut($0) }
        if start { for i in kept.indices where kept[i].time < 0 { kept[i].time = 0 } }
        guard !out.isEmpty else { keys.keyframes = kept; return }
        let all = EditingView.VideoProperties.channels
        var types: [Value] = []
        for k in out { for t in k.channelList where !types.contains(t) { types.append(t) } }
        var made: [Keyframe] = []

        /// The property joins the new keyframe of that time and easing, made on first use.
        func add(_ from: Keyframe, _ time: Float, _ easing: Easing, _ type: Value, _ value: Float) {
            var i = made.firstIndex { abs($0.time - time) < 1e-4 && $0.easing == easing }
            if i == nil {
                var k = from
                k.time = time
                k.frame = Int64((time * Float(frameRate)).rounded())
                k.easing = easing
                k.channels = []
                made.append(k)
                i = made.count - 1
            }
            if made[i!].channels?.contains(type) != true { made[i!].channels?.append(type) }
            made[i!].value.setValue(value, type)
        }

        for type in types {
            let before = start ? out : kept, after = start ? kept : out
            let p = before.lastIndex { $0.animates(type) }, next = after.first { $0.animates(type) }
            if let near = start ? next : p.map({ before[$0] }), abs(near.time - at) <= EditingView.minimumKeyframeSpacing { continue }   // one is there already
            let value = whole.value(for: type, base: plain, clipStartTime: 0, at: at)
            guard let p, let next else {
                if start && all.contains(type) { base.setValue(value, type) } else { add(p.map { before[$0] } ?? next!, at, .linear, type, value) }
                continue
            }
            let prev = before[p], span = next.time - prev.time, cut = (at - prev.time) / span
            let a = prev.value.value(type), b = next.value.value(type)
            // One tolerance for everything the two keyframes hold, so its pieces share their keyframes.
            let speedMoves = prev.animates(.speed) && next.animates(.speed) && prev.value.valueSpeed != next.value.valueSpeed
            for (n, piece) in pieces(prev.easing, from: start ? cut : 0, to: start ? 1 : cut, seconds: span,
                                     speedMoves ? speedTolerance : tolerance, frameRate).enumerated() {
                if n == 0 && !start {
                    if piece.easing == prev.easing { continue }
                    kept[p].animate(type, false)          // its easing belongs to its other properties
                }
                let time = n == 0 ? (start ? 0 : prev.time) : prev.time + piece.at * span
                add(prev, time, piece.easing, type, n == 0 ? (start ? value : a) : a + (b - a) * prev.easing.apply(piece.at))
            }
            if !start { add(prev, at, .linear, type, value) }
        }
        for i in made.indices where Set(made[i].channels ?? []) == Set(all) { made[i].channels = nil }
        keys.keyframes = kept.filter { $0.channels?.isEmpty != true } + made
        keys.sortKeyframes()
    }

    /// The part `from`...`to` of an eased movement: in one piece when an easing has its shape, else in straight ones.
    /// `at` = where the piece starts, 0...1 of the whole movement.
    private static func pieces(_ easing: Easing, from: Float, to: Float, seconds: Float, _ tolerance: Float, _ frameRate: Int) -> [(at: Float, easing: Easing)] {
        if easing == .linear || easing == .none { return [(from, easing)] }
        let a = easing.apply(from), b = easing.apply(to)
        var best: Easing?, least = tolerance
        for e in [easing] + Easing.allCases where e != .none {
            var worst: Float = 0, s = 1
            while s < 64 && worst < least {
                let u = Float(s) / 64
                worst = max(worst, abs(a + (b - a) * e.apply(u) - easing.apply(from + (to - from) * u)))
                s += 1
            }
            if worst < least { least = worst; best = e }
        }
        if let best { return [(from, best)] }
        let fps = Float(max(1, frameRate))
        let frames = max(1, Int((to - from) * seconds * fps + 0.25))
        var step = max(1, frames / 300)
        while step < frames && Float(step) / fps <= EditingView.minimumKeyframeSpacing * 1.05 { step += 1 }
        var grid = stride(from: 0, to: frames, by: step).map { from + (to - from) * Float($0) / Float(frames) }
        grid.append(to)
        func straight(_ i: Int, _ j: Int) -> Bool {
            let a = easing.apply(grid[i]), b = easing.apply(grid[j])
            return ((i + 1)..<j).allSatisfy { abs(a + (b - a) * (grid[$0] - grid[i]) / (grid[j] - grid[i]) - easing.apply(grid[$0])) <= tolerance }
        }
        var out: [(at: Float, easing: Easing)] = [], i = 0
        while i < grid.count - 1 {
            out.append((grid[i], .linear))
            var j = i + 1
            while j + 1 < grid.count && straight(i, j + 1) { j += 1 }
            i = j
        }
        return out
    }

    /// Is `right` still what a split of `left` makes? The left half keeps its keyframes past the cut, so joining the two then needs only
    /// those: the animation is back exactly as it was.
    static func untouchedHalf(_ left: EditingView.Clip, _ right: EditingView.Clip, tolerance: Float, frameRate: Int) -> Bool {
        if right.keyframes.keyframes.isEmpty && !left.keyframes.keyframes.contains(where: { $0.time > left.duration + eps }) { return true }
        var again = left.keyframes, base = left.videoProperties
        for i in again.keyframes.indices { again.keyframes[i].time -= left.duration }
        foldStart(&again, &base, frameRate: frameRate)
        again.reassignKeyframes(frameRate: frameRate)
        let a = again.keyframes, b = right.keyframes.keyframes
        func close(_ x: EditingView.VideoProperties, _ y: EditingView.VideoProperties, _ types: [Value]) -> Bool {
            types.allSatisfy { abs(x.value($0) - y.value($0)) <= 2e-3 * max(1, abs(x.value($0))) }
        }
        guard a.count == b.count, close(base, right.videoProperties, EditingView.VideoProperties.channels) else { return false }
        return zip(a, b).allSatisfy { x, y in
            abs(x.time - y.time) <= tolerance && x.easing == y.easing && Set(x.channelList) == Set(y.channelList) && close(x.value, y.value, x.channelList)
        }
    }
}
