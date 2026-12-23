import Foundation

/// CapCut's velocity effects: a look that comes and goes with a clip's speed curve (its fast parts and the moments it speeds up or slows
/// down). Made as an ordinary `ClipAnimationFrame` that is merged with the clip's other animations, so everything that draws those draws
/// this. JSON key "velocityEffect" on the clip (the id). At a steady normal speed nothing shows. Same numbers as VelocityEffect.java.
enum VelocityEffect: String, CaseIterable {
    case flash, blurshake, fadeblur, retrozoom, rainbow
    
    var title: String {
        switch self {
        case .flash: return "Flash"
        case .blurshake: return "Blur shake"
        case .fadeblur: return "Fade blur"
        case .retrozoom: return "Retro zoom"
        case .rainbow: return "Rainbow"
        }
    }
    
    /// 0 at normal speed or slower ... 1 at 5x.
    private static func fast(_ speed: Double) -> Double { min(max(log(max(speed, 1e-3)) / log(5), 0), 1) }
    
    /// How quickly the speed is changing at t, 0 ... 1 (1 = doubling or halving in a tenth of a second).
    private static func turn(_ speed: (Double) -> Double, _ t: Double) -> Double {
        let h = 0.04, a = max(1e-3, speed(max(0, t - h))), b = max(1e-3, speed(t + h))
        return min(max(abs(log2(b / a)) / (2 * h) / 10, 0), 1)
    }
    
    /// `speed`: the clip's speed at a clip-local time; `t`: the clip-local time of the frame.
    func frame(speed: (Double) -> Double, at t: Double) -> ClipAnimationFrame {
        let e = Self.fast(speed(max(0, t))), r = Self.turn(speed, t)
        if e < 0.01 && r < 0.01 { return .neutral }
        let k = max(e, r)
        switch self {
        case .flash: return .make([.whiteMix: 0.75 * r * r, .exposure: 1 + 0.6 * r])
        case .blurshake: return .make([.motionBlur: 0.05 * k, .blurAngle: 35 * sin(t * 23), .panX: 0.022 * k * sin(t * 71),
                                       .panY: 0.018 * k * sin(t * 59 + 1.3), .panScale: 1 + 0.07 * k])
        case .fadeblur: return .make([.blur: 0.014 * k, .whiteMix: 0.22 * k, .saturation: 1 - 0.25 * k])
        case .retrozoom: return .make([.panScale: 1 + 0.35 * k, .zoomBlur: 0.22 * k, .exposure: 1 - 0.3 * k, .contrast: 1 + 0.15 * k, .temperature: 900 * k])
        case .rainbow: return .make([.hue: 70 * k * sin(t * 9), .saturation: 1 + 0.5 * k, .rgbShift: 0.007 * k])
        }
    }
}
