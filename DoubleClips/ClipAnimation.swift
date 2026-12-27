import Foundation

// MARK: - Clip animations (port of Android ClipAnimation / ClipAnimationFrame)
//
// One loaded clip animation (an "in" or an "out"): a set of channels, each a curve over progress
// p in [0, 1]. Immutable. Built by `ClipAnimationLoader` from a JSON file; nothing in here executes
// anything from the file: a curve is numbers plus one of three fixed formulas
// (constant / piecewise-linear knots / gaussian).
//
// Progress p is the animation's OWN time: for an "in" animation p = 0 at the clip's first frame;
// for an "out" animation p = 0 at the start of the out window and p = 1 at the clip's end.
// An out animation may be authored directly, or be the time-reverse of an in animation ("mirrorOf").

final class ClipAnimation {
    
    enum Direction: String, CaseIterable {
        case `in` = "in"
        case out = "out"
        /// One period of a movement that repeats for as long as it is on, ending as it starts. Only text animations use these.
        case loop = "loop"
    }
    
    /// Every channel an animation may drive, with the same ranges as Android (enforced on load).
    /// BLUR is capped at 5 % of the canvas width (Android's blur shader is a fixed 17-tap kernel).
    enum Channel: Int, CaseIterable {
        case opacity, scale, offsetX, offsetY, rotation, hue, saturation, brightness, contrast
        case temperature, blur, warpTopWidth, warpBottomWidth, warpHeight
        /// iOS additions (no Android equivalent): see the notes in DoubleClips-Glitch-Blur-and-Shake-Slide-Notes.md.
        case motionBlur, edgeSlide
        /// More iOS additions, used by transition styles and Shake Slide: brightness MULTIPLIER, streak direction, horizontal
        /// squeeze toward an anchor, and "fill the canvas with the picture's edge pixels".
        case exposure, blurAngle, squeezeX, squeezeAnchor, edgeFill, edgeSlideY
        /// 0 = unchanged, 1 = a strong red cast (green and blue cut to 40 %, red lifted 15 %): the "Triggered" look.
        case redTint
        /// 0 = unchanged, 1 = washed out to white (colours lerp toward white, alpha untouched): Fade White.
        case whiteMix
        /// Pixelate: the size of one square block as a fraction of the canvas WIDTH (0 = none): the Pixelize transition.
        case pixelate
        /// The "shape" stage (ShapeFx.swift, same maths as Android / desktop ShapeFx.java).
        case squeezeY, squeezeAnchorY, stretchX, stretchY, turnX, turnY
        case turnAnchorX, turnAnchorY, twirl, wave, waveCount, wavePhase
        case zoomBlur, rgbShift, invert, grain, grainSeed, ghost
        case ghostScale, ghostX, edges, mirrorX, mirrorY, sliceShift
        case sliceCount, sliceAngle, split, splitAngle, beam, beamPos
        case beamAngle, beamWidth, revealWipe, revealOpen, revealCircle, revealRect
        case revealDiamond, revealBlinds, revealClock, revealNoise, revealTiles, revealAngle
        case revealSoftness, revealCount
        case panX, panY, panScale, panTurn, spinBlur, bulge
        case ripple, sliceStagger, revealStar, revealHeart, revealDots
        case rim, revealHex, revealSpokes, tileFlip, glowHue, glowSaturation, rays
        case raysCount, raysTurn, ring, ringSize, ringWidth, sparks, sparksCount
        case sparksTime, scan, scanCount, duo, duoHue, duoHue2
        case art, artX, artY, artScale, artTurn
        // Second half of the shape stage (ShapeFx.moreFx): shards, a wall of copies, a turning box, a page curl, copies inside copies, turning
        // rings, stacks, printed frames, a backdrop, torn / brush / stair / panel reveals, a colour window, lightning, smoke, fire, confetti.
        // *.angle and *.turn are degrees, colours are hues, fx.time and fx.seed move the smoke, fire and confetti / pick the lightning.
        case shatter, shatterCount, shatterTurn, grid, gridGap, gridSlide, smear, boxTurnX
        case boxTurnY, boxShade, smearAngle, curl, curlAngle, curlSize, tunnel, tunnelTurn
        case nest, nestCount, stack, stackCount, stackX, stackY, stackScale, stackTurn
        case frame, round, frameFoot, frameHue, frameSaturation, frameLight, backdrop, backdropMono
        case backdropBlur, backdropDim, fxTime, revealTorn, revealBrush, revealStairs, revealPanels, focus
        case focusX, focusY, focusSize, focusShape, focusLine, bolt, boltAngle, flame
        case smoke, confetti, confettiCount, panelsHue, panelsHue2, panelsWidth, focusSoft, fxSeed, boxTurnZ, boxScale
        // shatter.fade takes the shards away one by one, shatter.toss throws them about; swarm fills the frame with drifting copies
        // of the picture (one turn of fx.time = one seamless round, upwards).
        case shatterFade, swarm, swarmScale, swarmGap, shatterToss
        /// Which side shatter.count shards fit along: 0 the long one, 1 the short one (a line of text: bits as big as its letters).
        case shatterSide
        
        /// The shape channels: (json name, neutral, min, max, says HOW a shape looks rather than how much).
        private static let shapeTable: [Channel: (json: String, neutral: Double, min: Double, max: Double, modifier: Bool)] = [
            .squeezeY: ("squeezeY", 1, 0.02, 2, false),
            .squeezeAnchorY: ("squeezeAnchorY", 0.5, 0, 1, true),
            .stretchX: ("stretchX", 1, 0.01, 4, false),
            .stretchY: ("stretchY", 1, 0.01, 4, false),
            .turnX: ("turnX", 0, -1440, 1440, false),
            .turnY: ("turnY", 0, -1440, 1440, false),
            .turnAnchorX: ("turnAnchorX", 0.5, 0, 1, true),
            .turnAnchorY: ("turnAnchorY", 0.5, 0, 1, true),
            .twirl: ("twirl", 0, -1440, 1440, false),
            .wave: ("wave", 0, -0.5, 0.5, false),
            .waveCount: ("wave.count", 3, 0.1, 40, true),
            .wavePhase: ("wave.phase", 0, -100, 100, true),
            .zoomBlur: ("zoomBlur", 0, 0, 1, false),
            .rgbShift: ("rgbShift", 0, -0.2, 0.2, false),
            .invert: ("invert", 0, 0, 1, false),
            .grain: ("grain", 0, 0, 1, false),
            .grainSeed: ("grain.seed", 0, 0, 1000, true),
            .ghost: ("ghost", 0, 0, 1, false),
            .ghostScale: ("ghost.scale", 1.2, 0.2, 4, true),
            .ghostX: ("ghost.x", 0, -1, 1, true),
            .edges: ("edges", 0, 0, 1, false),
            .mirrorX: ("mirror.x", 0, 0, 1, true),
            .mirrorY: ("mirror.y", 0, 0, 1, true),
            .sliceShift: ("slice.shift", 0, -2, 2, false),
            .sliceCount: ("slice.count", 6, 1, 60, true),
            .sliceAngle: ("slice.angle", 0, -360, 360, true),
            .split: ("split", 0, 0, 2, false),
            .splitAngle: ("split.angle", 0, -360, 360, true),
            .beam: ("beam", 0, 0, 3, false),
            .beamPos: ("beam.pos", 0.5, -2, 3, true),
            .beamAngle: ("beam.angle", 0, -360, 360, true),
            .beamWidth: ("beam.width", 0.15, 0.01, 2, true),
            .revealWipe: ("reveal.wipe", 1, 0, 1, false),
            .revealOpen: ("reveal.open", 1, 0, 1, false),
            .revealCircle: ("reveal.circle", 1, 0, 1, false),
            .revealRect: ("reveal.rect", 1, 0, 1, false),
            .revealDiamond: ("reveal.diamond", 1, 0, 1, false),
            .revealBlinds: ("reveal.blinds", 1, 0, 1, false),
            .revealClock: ("reveal.clock", 1, 0, 1, false),
            .revealNoise: ("reveal.noise", 1, 0, 1, false),
            .revealTiles: ("reveal.tiles", 1, 0, 1, false),
            .revealAngle: ("reveal.angle", 0, -360, 360, true),
            .revealSoftness: ("reveal.softness", 0.02, 0.002, 1, true),
            .revealCount: ("reveal.count", 8, 1, 80, true),
            // A camera inside the picture's own box, which repeats mirrored past its edges (fractions of the box, zoom, degrees).
            .panX: ("pan.x", 0, -8, 8, false),
            .panY: ("pan.y", 0, -8, 8, false),
            .panScale: ("pan.scale", 1, 0.1, 10, false),
            .panTurn: ("pan.turn", 0, -1440, 1440, false),
            .spinBlur: ("spinBlur", 0, 0, 180, false),
            .bulge: ("bulge", 0, -1, 1, false),
            .ripple: ("ripple", 0, -0.2, 0.2, false),
            .sliceStagger: ("slice.stagger", 0, -4, 4, true),
            .revealStar: ("reveal.star", 1, 0, 1, false),
            .revealHeart: ("reveal.heart", 1, 0, 1, false),
            .revealDots: ("reveal.dots", 1, 0, 1, false),
            .rim: ("rim", 0, 0, 3, false),
            .revealHex: ("reveal.hex", 1, 0, 1, false),
            .revealSpokes: ("reveal.spokes", 1, 0, 1, false),
            .tileFlip: ("tile.flip", 0, 0, 1, false),
            .glowHue: ("glow.hue", 40, 0, 360, true),
            .glowSaturation: ("glow.saturation", 0.8, 0, 1, true),
            .rays: ("rays", 0, 0, 3, false),
            .raysCount: ("rays.count", 12, 2, 60, true),
            .raysTurn: ("rays.turn", 0, -720, 720, true),
            .ring: ("ring", 0, 0, 3, false),
            .ringSize: ("ring.size", 0.5, 0, 2, true),
            .ringWidth: ("ring.width", 0.06, 0.005, 1, true),
            .sparks: ("sparks", 0, 0, 3, false),
            .sparksCount: ("sparks.count", 14, 2, 60, true),
            .sparksTime: ("sparks.time", 0, -20, 20, true),
            .scan: ("scan", 0, 0, 1, false),
            .scanCount: ("scan.count", 90, 4, 400, true),
            .duo: ("duo", 0, 0, 1, false),
            .duoHue: ("duo.hue", 230, 0, 360, true),
            .duoHue2: ("duo.hue2", 35, 0, 360, true),
            // The file's "artwork" over the picture: opacity, place (fractions of the picture, + = right / down), size, degrees.
            .art: ("art", 0, 0, 1, false),
            .artX: ("art.x", 0, -3, 3, true),
            .artY: ("art.y", 0, -3, 3, true),
            .artScale: ("art.scale", 1, 0.01, 10, true),
            .artTurn: ("art.turn", 0, -1440, 1440, true),
            .shatter: ("shatter", 0, 0, 2, false),
            .shatterCount: ("shatter.count", 7, 2, 30, true),
            .shatterTurn: ("shatter.turn", 120, -720, 720, true),
            .grid: ("grid", 1, 0.2, 12, false),
            .gridGap: ("grid.gap", 0.06, 0, 1, true),
            .gridSlide: ("grid.slide", 0, -8, 8, false),
            .smear: ("smear", 0, 0, 1, false),
            .boxTurnX: ("box.turnX", 0, -1440, 1440, false),
            .boxTurnY: ("box.turnY", 0, -1440, 1440, false),
            .boxShade: ("box.shade", 0.55, 0, 1, true),
            .smearAngle: ("smear.angle", 0, -360, 360, true),
            .curl: ("curl", 0, 0, 1, false),
            .curlAngle: ("curl.angle", -35, -360, 360, true),
            .curlSize: ("curl.size", 0.14, 0.01, 1, true),
            .tunnel: ("tunnel", 0, 0, 1, false),
            .tunnelTurn: ("tunnel.turn", 0, -360, 360, true),
            .nest: ("nest", 0, -1440, 1440, false),
            .nestCount: ("nest.count", 5, 1, 8, true),
            .stack: ("stack", 0, 0, 4, false),
            .stackCount: ("stack.count", 4, 1, 8, true),
            .stackX: ("stack.x", 0.12, -2, 2, true),
            .stackY: ("stack.y", 0, -2, 2, true),
            .stackScale: ("stack.scale", 0.9, 0.2, 2, true),
            .stackTurn: ("stack.turn", 0, -180, 180, true),
            .frame: ("frame", 0, 0, 0.5, false),
            .round: ("round", 0, 0, 1, false),
            .frameFoot: ("frame.foot", 0, 0, 0.8, true),
            .frameHue: ("frame.hue", 0, 0, 360, true),
            .frameSaturation: ("frame.saturation", 0, 0, 1, true),
            .frameLight: ("frame.light", 0.96, 0, 1, true),
            .backdrop: ("backdrop", 0, 0, 1, false),
            .backdropMono: ("backdrop.mono", 0, 0, 1, true),
            .backdropBlur: ("backdrop.blur", 0.03, 0, 0.2, true),
            .backdropDim: ("backdrop.dim", 0.3, 0, 1, true),
            .fxTime: ("fx.time", 0, -100, 100, true),
            .revealTorn: ("reveal.torn", 1, 0, 1, false),
            .revealBrush: ("reveal.brush", 1, 0, 1, false),
            .revealStairs: ("reveal.stairs", 1, 0, 1, false),
            .revealPanels: ("reveal.panels", 1, 0, 1, false),
            .focus: ("focus", 0, 0, 1, false),
            .focusX: ("focus.x", 0, -2, 2, true),
            .focusY: ("focus.y", 0, -2, 2, true),
            .focusSize: ("focus.size", 0.5, 0, 4, true),
            .focusShape: ("focus.shape", 0, 0, 2, true),
            .focusLine: ("focus.line", 0, 0, 1, true),
            .bolt: ("bolt", 0, 0, 3, false),
            .boltAngle: ("bolt.angle", 0, -360, 360, true),
            .flame: ("flame", 0, 0, 1, false),
            .smoke: ("smoke", 0, 0, 1.2, false),
            .confetti: ("confetti", 0, 0, 1, false),
            .confettiCount: ("confetti.count", 10, 2, 40, true),
            .panelsHue: ("panels.hue", 200, 0, 360, true),
            .panelsHue2: ("panels.hue2", 330, 0, 360, true),
            .panelsWidth: ("panels.width", 0.35, 0.02, 1, true),
            .focusSoft: ("focus.soft", 0.01, 0.001, 1, true),
            .fxSeed: ("fx.seed", 0, 0, 1000, true),
            .boxTurnZ: ("box.turnZ", 0, -1440, 1440, false),
            .boxScale: ("box.scale", 1, 0.05, 4, false),
            .shatterFade: ("shatter.fade", 0, 0, 1, true),
            .swarm: ("swarm", 0, 0, 1, false),
            .swarmScale: ("swarm.scale", 1, 0.1, 3, true),
            .swarmGap: ("swarm.gap", 0.6, 0, 4, true),
            .shatterToss: ("shatter.toss", 0, 0, 20, true),
            .shatterSide: ("shatter.side", 0, 0, 1, true),
        ]
        /// Strength leaves these alone: an angle or a count is not an amount.
        var isModifier: Bool { Self.shapeTable[self]?.modifier ?? false }
        /// The shape stage's "how much" channels: all neutral = the stage has nothing to do.
        static let shapeAmounts: [Channel] = allCases.filter {
            guard let row = shapeTable[$0] else { return false }
            return !row.modifier || $0 == .mirrorX || $0 == .mirrorY
        }
        /// The ones of them that ShapeFx.moreFx draws.
        static let moreAmounts: [Channel] = shapeAmounts.filter { $0.rawValue > Channel.artTurn.rawValue }
        
        var json: String {
            switch self {
            case .opacity:         return "opacity"
            case .scale:           return "scale"
            case .offsetX:         return "offsetX"
            case .offsetY:         return "offsetY"
            case .rotation:        return "rotation"
            case .hue:             return "hue"
            case .saturation:      return "saturation"
            case .brightness:      return "brightness"
            case .contrast:        return "contrast"
            case .temperature:     return "temperature"
            case .blur:            return "blur"
            case .warpTopWidth:    return "warp.topWidth"
            case .warpBottomWidth: return "warp.bottomWidth"
            case .warpHeight:      return "warp.height"
            case .motionBlur:      return "motionBlur"
            case .edgeSlide:       return "edgeSlide"
            case .exposure:        return "exposure"
            case .blurAngle:       return "blurAngle"
            case .squeezeX:        return "squeezeX"
            case .squeezeAnchor:   return "squeezeAnchor"
            case .edgeFill:        return "edgeFill"
            case .edgeSlideY:      return "edgeSlideY"
            case .redTint:         return "redTint"
            case .whiteMix:        return "whiteMix"
            case .pixelate:        return "pixelate"
            default:               return Self.shapeTable[self]?.json ?? ""
            }
        }
        
        var neutral: Double {
            switch self {
            case .opacity, .scale, .saturation, .contrast, .warpTopWidth, .warpBottomWidth, .warpHeight, .exposure, .squeezeX: return 1
            case .squeezeAnchor: return 0.5
            default: return Self.shapeTable[self]?.neutral ?? 0
            }
        }
        
        var min: Double {
            switch self {
            case .opacity: return 0
            case .scale: return 0.01
            case .offsetX, .offsetY: return -2
            case .rotation: return -3600
            case .hue: return -360
            case .saturation: return 0
            case .brightness: return -10
            case .contrast: return 0
            case .temperature: return -6000
            case .blur: return 0
            case .motionBlur: return 0
            case .edgeSlide, .edgeSlideY: return -2
            case .exposure: return 0
            case .blurAngle: return -180
            case .squeezeX: return 0.02
            case .squeezeAnchor, .edgeFill, .redTint, .whiteMix, .pixelate: return 0
            case .warpTopWidth, .warpBottomWidth, .warpHeight: return 0.1
            default: return Self.shapeTable[self]?.min ?? 0
            }
        }
        
        var max: Double {
            switch self {
            case .opacity: return 1
            case .scale: return 10
            case .offsetX, .offsetY: return 2
            case .rotation: return 3600
            case .hue: return 360
            case .saturation: return 10
            case .brightness: return 10
            case .contrast: return 10
            case .temperature: return 6000
            case .blur: return 0.05
            case .motionBlur: return 1
            case .edgeSlide, .edgeSlideY: return 2
            case .exposure: return 4
            case .blurAngle: return 180
            case .squeezeX: return 2
            case .squeezeAnchor, .edgeFill, .redTint, .whiteMix: return 1
            case .pixelate: return 0.2
            case .warpTopWidth, .warpBottomWidth, .warpHeight: return 2
            default: return Self.shapeTable[self]?.max ?? 0
            }
        }
        
        static func fromJSON(_ s: String) -> Channel? {
            allCases.first { $0.json == s }
        }
    }
    
    // MARK: Curves (three fixed kinds only)
    
    enum Curve {
        case constant(Double)
        /// Piecewise-linear (or smoothstep-eased) through (p, value) knots, p strictly increasing.
        /// Holds the first value before the first knot and the last value after the last.
        case knots(ps: [Double], vs: [Double], smooth: Bool)
        /// base + peak * envelope(p), envelope(p) = (exp(-(p/tau)^2) - tail) / (1 - tail) with
        /// tail = exp(-(1/tau)^2): exactly 1 at p = 0 and exactly 0 at p = 1.
        case gaussian(base: Double, peak: Double, tau: Double)
        
        func at(_ p: Double) -> Double {
            switch self {
            case .constant(let value):
                return value
            case .knots(let ps, let vs, let smooth):
                let last = ps.count - 1
                if p <= ps[0] { return vs[0] }
                if p >= ps[last] { return vs[last] }
                var i = 1
                while ps[i] < p { i += 1 }          // first knot at or after p; i >= 1 here
                var t = (p - ps[i - 1]) / (ps[i] - ps[i - 1])
                if smooth { t = t * t * (3.0 - 2.0 * t) }
                return vs[i - 1] + (vs[i] - vs[i - 1]) * t
            case .gaussian(let base, let peak, let tau):
                let tail = exp(-(1.0 / tau) * (1.0 / tau))
                let env = (exp(-(p / tau) * (p / tau)) - tail) / (1.0 - tail)
                return base + peak * env
            }
        }
    }
    
    // MARK: Artwork
    
    /// One shape of an animation's "artwork" (1 = half the picture's shorter side, y down, w and h are half sizes, turn clockwise).
    struct ArtShape {
        let kind: Int
        let x, y, w, h, turnDegrees: Double
        let red, green, blue: Double
    }
    static let maxArtShapes = 12
    /// The index is what the kernel gets; same order as Android and desktop.
    static let artKinds = ["ellipse", "box", "triangle", "star", "ring", "diamond"]
    
    // MARK: The animation
    
    let id: String
    /// The "name" of the file, in English.
    let baseName: String
    /// The name in other languages (StyleNames); set by the loader.
    var names: [String: String] = [:]
    /// The name in the app's language when the file has it.
    var name: String { StyleNames.pick(names, baseName) }
    let direction: Direction
    /// Suggested duration in seconds (the editor's duration field default for this animation).
    let defaultDuration: Float
    /// True if p is flipped (1 - p) before sampling the curves (a "mirrorOf" animation).
    let reversed: Bool
    let referenceFrames: Int
    private let curves: [Channel: Curve]
    let art: [ArtShape]
    /// A combo ("span": "clip" in the file): it sits in the clip's In slot and plays once over the whole clip, entrance and exit in
    /// one, so the slot's duration and the Out animation don't count while it is there.
    let spansClip: Bool
    private let activeChannels: [Channel]
    
    init(id: String, name: String, direction: Direction, defaultDuration: Float,
         curves: [Channel: Curve], reversed: Bool, referenceFrames: Int, art: [ArtShape] = [], spansClip: Bool = false) {
        self.art = art
        self.spansClip = spansClip
        self.id = id
        self.baseName = name
        self.direction = direction
        self.defaultDuration = defaultDuration
        self.reversed = reversed
        self.referenceFrames = referenceFrames
        self.curves = curves
        self.activeChannels = curves.keys.sorted { $0.rawValue < $1.rawValue }
    }
    
    /// The time-reverse of `base`, sharing its curves, as a new animation.
    static func mirror(of base: ClipAnimation, id: String, name: String,
                       direction: Direction, defaultDuration: Float) -> ClipAnimation {
        ClipAnimation(id: id, name: name, direction: direction, defaultDuration: defaultDuration,
                      curves: base.curves, reversed: !base.reversed, referenceFrames: base.referenceFrames, art: base.art)
    }
    
    /// The name in the In list, where whole-clip ("combo") animations come after the entrances.
    var listName: String { spansClip ? "Combo: " + name : name }
    /// How long the animation in the In slot plays, before `fitDuration`: `slot` seconds, or the whole clip for a combo.
    static func inSeconds(_ entrance: ClipAnimation?, slot: Float, clip: Float) -> Float {
        guard let entrance else { return 0 }
        return entrance.spansClip ? clip : slot
    }
    /// The Out animation that plays beside this In: none beside a combo.
    static func outBeside(_ entrance: ClipAnimation?, _ exit: ClipAnimation?) -> ClipAnimation? { entrance?.spansClip == true ? nil : exit }
    
    /// The channels this animation drives (the rest stay neutral).
    var channels: Set<Channel> { Set(curves.keys) }
    func curve(for channel: Channel) -> Curve? { curves[channel] }
    
    /// Channel values at progress p. p < 0 (or NaN) means "not inside the animation window" and
    /// returns `.neutral`; p > 1 is held at 1.
    func evaluate(_ p: Float) -> ClipAnimationFrame {
        if p < 0 || p.isNaN { return .neutral }
        var q = p > 1 ? 1.0 : Double(p)
        if reversed { q = 1.0 - q }
        var values = ClipAnimationFrame.neutralValues
        for channel in activeChannels {
            if let curve = curves[channel] { values[channel.rawValue] = Float(curve.at(q)) }
        }
        return ClipAnimationFrame(values: values, isNeutral: false, art: art)
    }
    
    // MARK: Progress helpers
    
    /// Progress of an IN animation: elapsed seconds since the clip's first frame over the
    /// animation's duration, or -1 outside [0, duration).
    static func progress(elapsed: Float, duration: Float) -> Float {
        if duration <= 0 || elapsed < 0 || elapsed >= duration { return -1 }
        return elapsed / duration
    }
    
    /// Progress of an OUT animation: -1 before the window opens at (clipEnd - duration), then
    /// rising 0 → 1 at the clip's last frame, and HELD at 1 from the clip's end on (the outgoing
    /// clip of a transition keeps being drawn past its nominal end).
    static func progressOut(clipEnd: Float, t: Float, duration: Float) -> Float {
        if duration <= 0 { return -1 }
        let elapsed = t - (clipEnd - duration)
        if elapsed < 0 { return -1 }
        return elapsed >= duration ? 1 : elapsed / duration
    }
    
    /// Shrinks `duration` so it and the clip's other animation fit inside the clip together: when
    /// duration + otherDuration exceeds clipDuration both are scaled by the same factor.
    static func fitDuration(_ duration: Float, other otherDuration: Float, clip clipDuration: Float) -> Float {
        if !(duration > 0) { return 0 }
        let other: Float = otherDuration > 0 ? otherDuration : 0
        let total = duration + other
        if !(clipDuration > 0) || total <= clipDuration { return duration }
        return duration * clipDuration / total
    }
}

// MARK: - One frame of channel values

/// The values of every animatable channel for ONE output frame. A channel an animation does not
/// define sits at its neutral value, so "no animation" and "outside its window" are both `.neutral`.
///
/// How each value combines with the clip's own (keyframed) properties is fixed in code, never
/// chosen by an animation file (see ClipCompositor.place):
///   additive       offsetX, offsetY, rotation, hue, brightness, temperature
///   multiplicative opacity, scale, saturation
///   standalone     contrast, blur, warp.* (the clip itself has no such property)
struct ClipAnimationFrame {
    fileprivate let values: [Float]
    let isNeutral: Bool
    /// The animation's artwork for the shape stage.
    var art: [ClipAnimation.ArtShape] = []
    
    fileprivate static let neutralValues: [Float] = ClipAnimation.Channel.allCases.map { Float($0.neutral) }
    static let neutral = ClipAnimationFrame(values: neutralValues, isNeutral: true)
    
    func value(_ channel: ClipAnimation.Channel) -> Float { values[channel.rawValue] }
    
    /// A frame made in code: the channels given (clamped to their range), every other one neutral.
    static func make(_ set: [ClipAnimation.Channel: Double]) -> ClipAnimationFrame {
        var v = neutralValues
        for (c, x) in set { v[c.rawValue] = Float(Swift.min(Swift.max(x, c.min), c.max)) }
        return ClipAnimationFrame(values: v, isNeutral: false)
    }
    
    /// Multiplier, 1 = unchanged.
    var opacity: Float { value(.opacity) }
    /// Uniform scale multiplier about the clip's pivot, 1 = unchanged.
    var scale: Float { value(.scale) }
    /// Offset as a fraction of the canvas WIDTH (+ = right).
    var offsetX: Float { value(.offsetX) }
    /// Offset as a fraction of the canvas HEIGHT (+ = down).
    var offsetY: Float { value(.offsetY) }
    /// Extra rotation in degrees.
    var rotationDegrees: Float { value(.rotation) }
    /// Extra hue rotation in degrees.
    var hueDegrees: Float { value(.hue) }
    /// Multiplier, 1 = unchanged.
    var saturation: Float { value(.saturation) }
    /// Additive, same -10..10 scale as Android's VideoProperties.Brightness.
    var brightness: Float { value(.brightness) }
    /// Multiplier about mid-grey, 1 = unchanged.
    var contrast: Float { value(.contrast) }
    /// Additive colour-temperature offset in Kelvin (0 = unchanged).
    var temperatureKelvin: Float { value(.temperature) }
    /// Gaussian blur sigma as a fraction of the canvas WIDTH (0 = none).
    var blurWidthFraction: Float { value(.blur) }
    /// Horizontal motion blur, total streak length as a fraction of the canvas WIDTH (0 = none).
    var motionBlurWidthFraction: Float { value(.motionBlur) }
    /// The picture slides sideways INSIDE its own box (fraction of canvas width, + = right) and the edge
    /// pixels are stretched into the gap it leaves, instead of the gap showing what is behind.
    var edgeSlideFraction: Float { value(.edgeSlide) }
    /// Like `edgeSlide` but vertical (fraction of canvas HEIGHT, + = down, so a negative value moves the picture's pixels up).
    var edgeSlideYFraction: Float { value(.edgeSlideY) }
    /// Brightness MULTIPLIER on the colours (1 = unchanged, 0.32 = the dark hit of Glitch Blur).
    var exposure: Float { value(.exposure) }
    /// Red colour cast, 0 = none ... 1 = strong (see `Channel.redTint`).
    var redTint: Float { value(.redTint) }
    /// Wash-out toward white, 0 = none ... 1 = all white.
    var whiteMix: Float { value(.whiteMix) }
    /// Pixelate block size as a fraction of the canvas WIDTH (0 = none).
    var pixelateWidthFraction: Float { value(.pixelate) }
    /// Direction of the motion-blur streaks, degrees counter-clockwise from the right (0 = horizontal).
    var blurAngleDegrees: Float { value(.blurAngle) }
    /// Horizontal squeeze of the picture toward its anchor (1 = unchanged); the edge pixels smear into the gap.
    var squeezeX: Float { value(.squeezeX) }
    /// Where the squeeze holds still: 0 = the picture's left edge, 1 = its right edge.
    var squeezeAnchor: Float { value(.squeezeAnchor) }
    /// 1 = after placing the picture, extend its edge pixels over the whole canvas (a shrunken picture leaves no black margin).
    var edgeFill: Float { value(.edgeFill) }
    /// Top-edge width of the top-centre-anchored squish, 1 = unchanged.
    var warpTopWidth: Float { value(.warpTopWidth) }
    /// Bottom-edge width of the squish, 1 = unchanged.
    var warpBottomWidth: Float { value(.warpBottomWidth) }
    /// Height of the squish (top edge fixed), 1 = unchanged.
    var warpHeight: Float { value(.warpHeight) }
    
    var hasWarp: Bool { warpTopWidth != 1 || warpBottomWidth != 1 || warpHeight != 1 }
}

// MARK: - Combining two frames (a transition style's side + the clip's own In / Out animation)

extension ClipAnimationFrame {
    /// `self` combined with `other` (nil = unchanged), channel by channel with the same rules the compositor uses
    /// for a clip's own properties: additive channels add, multiplicative ones multiply (all clamped to their
    /// range); the streak angle follows the longer streak, the squeeze anchor follows the stronger squeeze,
    /// edge fill takes the larger.
    func merged(with other: ClipAnimationFrame?) -> ClipAnimationFrame {
        guard let other, !other.isNeutral else { return self }
        if isNeutral { return other }
        var out = values
        for channel in ClipAnimation.Channel.allCases {
            let i = channel.rawValue
            let a = Double(values[i]), b = Double(other.values[i])
            let combined: Double
            switch channel {
            case .offsetX, .offsetY, .rotation, .hue, .brightness, .temperature, .edgeSlide, .edgeSlideY, .motionBlur, .blur, .redTint, .whiteMix, .pixelate:
                combined = a + b
            case .opacity, .scale, .saturation, .contrast, .exposure, .warpTopWidth, .warpBottomWidth, .warpHeight, .squeezeX:
                combined = a * b
            case .blurAngle:
                combined = motionBlurWidthFraction >= other.motionBlurWidthFraction ? a : b
            case .squeezeAnchor:
                combined = abs(squeezeX - 1) >= abs(other.squeezeX - 1) ? a : b
            case .edgeFill:
                combined = Swift.max(a, b)
            default:
                // The shape channels: a "how" (angle, count, anchor) comes from whichever sets it; amounts add or multiply.
                if channel.isModifier { combined = abs(a - channel.neutral) > 1e-6 ? a : b }
                else if channel.neutral == 0 { combined = a + b }
                else { combined = a * b }
            }
            out[i] = Float(Swift.min(Swift.max(combined, channel.min), channel.max))
        }
        return ClipAnimationFrame(values: out, isNeutral: false, art: other.art.isEmpty ? art : other.art)
    }
}

// MARK: - Scaling a frame (effect strength)

extension ClipAnimationFrame {
    /// Every channel's distance from its neutral value times `amount` (1 = as authored, 0 = nothing), clamped to the
    /// channel's range. Used for an effect's strength slider: a push of 12% becomes 24% at 2. The streak direction, the
    /// squeeze anchor and edge fill describe HOW, not how much, so they are left alone.
    func scaledDeviation(_ amount: Float) -> ClipAnimationFrame {
        if isNeutral || abs(amount - 1) < 0.0001 { return self }
        var out = values
        for channel in ClipAnimation.Channel.allCases {
            switch channel {
            case .blurAngle, .squeezeAnchor, .edgeFill: continue
            case _ where channel.isModifier: continue
            default:
                let i = channel.rawValue
                let n = Float(channel.neutral)
                out[i] = Swift.min(Swift.max(n + (values[i] - n) * amount, Float(channel.min)), Float(channel.max))
            }
        }
        return ClipAnimationFrame(values: out, isNeutral: false, art: art)
    }
}
