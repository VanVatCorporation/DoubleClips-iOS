import Foundation

// MARK: - A text clip's own animation (In, Out or Loop) at one moment
//
// Which of the three plays, and how a letter, word or line looks while it does. At most one plays at a time: the In from the clip's
// first frame, the Out up to its last, the Loop in between, and only while the CLIP's In / Out animation is not moving the text as
// well. The same rules as TextMotion.java on Android and desktop.

struct TextMotion {
    /// A loop fades in after an In and out before an Out over this long, so nothing jumps.
    private static let easeSeconds: Float = 0.25
    
    private struct Slot {
        let style: PackageTextAnimation
        let animation: ClipAnimation
        let seconds: Float
        let strength: Float
        
        /// nil when the slot is empty, names something that isn't installed, or something without that part.
        init?(_ slot: EditingView.AnimationClip?, _ direction: ClipAnimation.Direction) {
            guard let slot, slot.duration > 0, let style = SharedPackage.textAnimation(slot.type), let animation = style.part(direction) else { return nil }
            self.style = style
            self.animation = animation
            seconds = slot.duration
            strength = slot.strength.isFinite ? min(max(slot.strength, 0), 2) : 1
        }
    }
    
    private let slot: Slot
    private let part: ClipAnimation.Direction
    /// The window it plays in; for a loop also whether it has to ease at its ends.
    private let t: Float, from: Float, to: Float
    private var easeIn = false, easeOut = false
    
    /// What plays at `t`, or nil.
    static func of(_ layer: EditingView.RenderLayer, at t: Float) -> TextMotion? {
        guard !layer.textAnimations.isEmpty else { return nil }
        let entrance = Slot(layer.textAnimations.entrance, .in), exit = Slot(layer.textAnimations.exit, .out)
        let start = layer.startTime, duration = layer.duration, end = start + duration
        let inSeconds = entrance.map { ClipAnimation.fitDuration($0.seconds, other: exit?.seconds ?? 0, clip: duration) } ?? 0
        let outSeconds = exit.map { ClipAnimation.fitDuration($0.seconds, other: entrance?.seconds ?? 0, clip: duration) } ?? 0
        if let entrance, inSeconds > 0, t >= start, t < start + inSeconds {
            return TextMotion(slot: entrance, part: .in, t: t, from: start, to: start + inSeconds)
        }
        // Held at its last frame past the clip's end (the outgoing clip of a transition keeps drawing there).
        if let exit, outSeconds > 0, t >= end - outSeconds {
            return TextMotion(slot: exit, part: .out, t: t, from: end - outSeconds, to: end)
        }
        guard let loop = Slot(layer.textAnimations.loop, .loop) else { return nil }
        let inDef = ClipAnimationLoader.get(layer.inAnimation.type, direction: .in)      // (a combo moves the block all along: no window to wait for)
        let outDef = ClipAnimation.outBeside(inDef, ClipAnimationLoader.get(layer.outAnimation.type, direction: .out))
        let clipIn: Float = inDef.map { $0.spansClip ? 0 : layer.inAnimation.duration } ?? 0
        let clipOut: Float = outDef != nil ? layer.outAnimation.duration : 0
        let from = max(start + inSeconds, start + ClipAnimation.fitDuration(clipIn, other: clipOut, clip: duration))
        let to = min(end - outSeconds, end - ClipAnimation.fitDuration(clipOut, other: clipIn, clip: duration))
        guard t >= from, t < to else { return nil }
        return TextMotion(slot: loop, part: .loop, t: t, from: from, to: to, easeIn: from > start + 1e-4, easeOut: to < end - 1e-4)
    }
    
    private init(slot: Slot, part: ClipAnimation.Direction, t: Float, from: Float, to: Float, easeIn: Bool = false, easeOut: Bool = false) {
        self.slot = slot; self.part = part; self.t = t; self.from = from; self.to = to; self.easeIn = easeIn; self.easeOut = easeOut
    }
    
    /// "character", "word" or "line"; nil when it moves the whole text as one.
    var unitMode: String? { slot.style.unit == "none" ? nil : slot.style.unit }
    var order: String { slot.style.order }
    
    /// The look of the whole text, when it is not (or can't be) split.
    var whole: ClipAnimationFrame { frame(0, 0, echo: 0, of: 0) }
    
    /// The look of one unit; `frac` is its rank as 0...1 (0 = first to start).
    func unit(_ frac: Float) -> ClipAnimationFrame { echo(frac, 0) }
    
    /// How many ghosts follow each unit.
    var echoes: Int { slot.style.echoes }
    
    /// The look of a unit's `k`th ghost: the unit's own, a little earlier. The same as `unit` while the unit stands still.
    func echo(_ frac: Float, _ k: Int) -> ClipAnimationFrame { frame(frac, min(max(slot.style.stagger, 0), 0.95), echo: k, of: slot.style.echoes) }
    
    /// How much of the `k`th ghost shows (the unit itself, 0: all of it).
    func echoOpacity(_ k: Int) -> Float { pow(slot.style.echoFade, Float(k)) }
    
    private func frame(_ frac: Float, _ stagger: Float, echo: Int, of echoes: Int) -> ClipAnimationFrame {
        let window = to - from
        var strength = slot.strength
        var look = ClipAnimationFrame.neutral
        if part == .loop {
            let phase = (t - from) / slot.seconds - stagger * frac - Float(echo) * slot.style.echoGap
            look = slot.animation.evaluate(phase - phase.rounded(.down))
            if easeIn { strength *= min(1, (t - from) / Self.easeSeconds) }
            if easeOut { strength *= min(1, (to - t) / Self.easeSeconds) }
        } else {
            // The unit runs ahead a little, so its last ghost arrives as the window ends.
            let length = max(window * (1 - stagger), 0.001) / (1 + Float(echoes) * slot.style.echoGap)
            let e = t - from - stagger * window * frac - Float(echo) * slot.style.echoGap * length
            if e < 0 { if part == .in { look = slot.animation.evaluate(0) } }              // not started yet
            else if e >= length { if part == .out { look = slot.animation.evaluate(1) } }  // finished
            else { look = slot.animation.evaluate(e / length) }
        }
        return look.scaledDeviation(strength)
    }
}
