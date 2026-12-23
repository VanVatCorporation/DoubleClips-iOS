import Foundation

/// A clip's speed curve while it is edited (CapCut's Speed > Curve): points over the clip's FOOTAGE, x = 0 (its first frame) ... 1 (its
/// last), y = the speed there. It is not saved: a curve IS the clip's Speed keyframes, one per point, eased by a half cosine
/// (`easeInOutSine`) in time, made by `keys` and read back by `init(keysAt:)`. So trims, splits, undo, the export and the other
/// platforms need to know nothing about it. Same numbers as Android's / desktop's SpeedCurve.java.
struct SpeedCurve: Equatable {
    struct Point: Equatable { var x: Double, y: Double }
    
    static let minSpeed = 0.1, maxSpeed = 10.0
    /// Two points are never closer than this in x.
    static let gap = 0.02
    static let maxPoints = 20
    
    enum Preset: String, CaseIterable {
        case custom, montage, hero, bullet, jumpcut, flashin, flashout
        
        var title: String {
            switch self {
            case .custom: return "Custom"
            case .montage: return "Montage"
            case .hero: return "Hero"
            case .bullet: return "Bullet"
            case .jumpcut: return "Jump cut"
            case .flashin: return "Flash in"
            case .flashout: return "Flash out"
            }
        }
        
        fileprivate var numbers: [Double] {
            switch self {
            case .custom: return [0, 1, 0.25, 1, 0.5, 1, 0.75, 1, 1, 1]
            case .montage: return [0, 1, 0.2, 1.2, 0.36, 6.5, 0.5, 0.5, 0.64, 0.45, 0.8, 1, 1, 1]
            case .hero: return [0, 1, 0.16, 1, 0.34, 5.2, 0.45, 0.5, 0.55, 0.5, 0.66, 5.2, 0.84, 1, 1, 1]
            case .bullet: return [0, 5.2, 0.36, 5.2, 0.44, 0.5, 0.56, 0.5, 0.64, 5.2, 1, 5.2]
            case .jumpcut: return [0, 0.6, 0.4, 0.6, 0.47, 5.2, 0.53, 5.2, 0.6, 0.6, 1, 0.6]
            case .flashin: return [0, 5.2, 0.3, 5.2, 0.55, 1, 1, 1]
            case .flashout: return [0, 1, 0.45, 1, 0.7, 5.2, 1, 5.2]
            }
        }
    }
    
    /// Sorted by x; the first x is 0 and the last 1.
    private(set) var points: [Point]
    
    init(_ preset: Preset) {
        let n = preset.numbers
        points = stride(from: 0, to: n.count, by: 2).map { Point(x: n[$0], y: n[$0 + 1]) }
    }
    
    /// The preset these points are, or `custom`.
    var preset: Preset {
        Preset.allCases.first { p in
            let other = SpeedCurve(p).points
            // a keyframe sits on the frame grid, so the points come back a little moved
            return other.count == points.count && zip(other, points).allSatisfy { abs($0.x - $1.x) < 0.04 && abs($0.y / $1.y - 1) < 0.03 }
        } ?? .custom
    }
    
    private static func clamp(_ v: Double) -> Double { v.isNaN ? 1 : min(max(v, minSpeed), maxSpeed) }
    
    /// The speed a share u of the TIME between two points in.
    private static func eased(_ a: Double, _ b: Double, _ u: Double) -> Double { a + (b - a) * (1 - cos(.pi * u)) / 2 }
    
    /// The share of the footage between two points that is used up by then.
    private static func used(_ a: Double, _ b: Double, _ u: Double) -> Double {
        (a * u + (b - a) * (u / 2 - sin(.pi * u) / (2 * .pi))) / ((a + b) / 2)
    }
    
    /// The speed at a place in the footage (0 ... 1).
    func speed(at x: Double) -> Double {
        if x <= 0 { return points[0].y }
        for i in 1..<points.count where x <= points[i].x {
            let a = points[i - 1], b = points[i], share = (x - a.x) / max(1e-6, b.x - a.x)
            var lo = 0.0, hi = 1.0
            for _ in 0..<24 {
                let mid = (lo + hi) / 2
                if Self.used(a.y, b.y, mid) < share { lo = mid } else { hi = mid }
            }
            return Self.eased(a.y, b.y, lo)
        }
        return points[points.count - 1].y
    }
    
    /// The curve as a line to draw: x and height, both 0 ... 1 (heights as `height(of:)`).
    func line(perStretch: Int) -> [(x: Double, h: Double)] {
        var out = [(x: 0.0, h: Self.height(of: points[0].y))]
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            for k in 1...perStretch {
                let u = Double(k) / Double(perStretch)
                out.append((a.x + (b.x - a.x) * Self.used(a.y, b.y, u), Self.height(of: Self.eased(a.y, b.y, u))))
            }
        }
        return out
    }
    
    /// Between two points the average speed is the middle of both (a half cosine), so this is exact.
    private func seconds(_ i: Int, _ footage: Double) -> Double { (points[i].x - points[i - 1].x) * footage * 2 / (points[i - 1].y + points[i].y) }
    
    /// How long `footage` seconds take on the timeline with this curve.
    func playedSeconds(_ footage: Double) -> Double { (1..<points.count).reduce(0) { $0 + seconds($1, footage) } }
    
    /// Where a clip-local time is in the footage (0 ... 1), for the playhead line.
    func place(atLocal time: Double, footage: Double) -> Double {
        var t = 0.0
        for i in 1..<points.count {
            let dt = seconds(i, footage), a = points[i - 1], b = points[i]
            if time <= t + dt { return a.x + (b.x - a.x) * Self.used(a.y, b.y, max(0, time - t) / max(1e-9, dt)) }
            t += dt
        }
        return 1
    }
    
    /// The Speed keyframes that play `footage` seconds this way.
    func keys(footage: Double) -> [(time: Double, speed: Double)] {
        var time = 0.0
        return points.indices.map { i in
            if i > 0 { time += seconds(i, footage) }
            return (time, points[i].y)
        }
    }
    
    /// The curve a clip's Speed keyframes make: their clip-local times in order, its speed and the footage used up by a clip-local time.
    init(keysAt times: [Double], speedAt: (Double) -> Double, sourceAt: (Double) -> Double, duration: Double, footage: Double) {
        points = [Point(x: 0, y: Self.clamp(speedAt(0)))]
        for t in times where t > 0 && t < duration && points.count < Self.maxPoints - 1 {
            let x = sourceAt(t) / max(1e-6, footage)
            if x < points[points.count - 1].x + Self.gap / 2 || x > 1 - Self.gap / 2 { continue }
            points.append(Point(x: x, y: Self.clamp(speedAt(t))))
        }
        points.append(Point(x: 1, y: Self.clamp(speedAt(duration))))
    }
    
    // MARK: Editing
    
    /// Moves a point; the ends stay at x 0 and 1 and no point passes its neighbours.
    mutating func move(_ i: Int, x: Double, y: Double) {
        guard points.indices.contains(i) else { return }
        if i > 0 && i < points.count - 1 { points[i].x = max(points[i - 1].x + Self.gap, min(points[i + 1].x - Self.gap, x)) }
        points[i].y = Self.clamp(y)
    }
    
    /// Puts a point on the curve at x; returns its index, or nil when there is no room.
    mutating func add(_ x: Double) -> Int? {
        guard points.count < Self.maxPoints, let i = points.indices.dropFirst().first(where: { x < points[$0].x }),
              x - points[i - 1].x >= Self.gap, points[i].x - x >= Self.gap else { return nil }
        points.insert(Point(x: x, y: speed(at: x)), at: i)
        return i
    }
    
    /// Takes a point away (never the ends).
    mutating func remove(_ i: Int) -> Bool {
        guard i > 0, i < points.count - 1 else { return false }
        points.remove(at: i)
        return true
    }
    
    // MARK: The graph's scale: 0.1x at the bottom, 1x in the middle, 10x at the top
    
    static func height(of speed: Double) -> Double { (log10(clamp(speed)) + 1) / 2 }
    static func speed(ofHeight h: Double) -> Double { pow(10, min(max(h, 0), 1) * 2 - 1) }
}

extension EditingView.Clip {
    
    /// The seconds of footage the clip plays.
    var footageSeconds: Double { Double(max(0, originalDuration - startClipTrim - endClipTrim)) }
    
    /// The clip's speed curve, or nil when its speed doesn't change over time.
    var speedCurve: SpeedCurve? {
        guard keyframes.isAnimated(.speed) else { return nil }
        let map = timeMap
        return SpeedCurve(keysAt: keyframes.keyframes.filter { $0.animates(.speed) }.map { Double($0.time) }.sorted(),
                          speedAt: { map.speed(atLocal: $0) }, sourceAt: { map.sourceOffset(atLocal: $0) },
                          duration: Double(duration), footage: footageSeconds)
    }
    
    /// Gives the clip this curve (nil = plain 1x) in place of any speed it had, and the timeline length that goes with it.
    func setSpeedCurve(_ curve: SpeedCurve?, frameRate: Int) {
        var keys = keyframes
        for i in keys.keyframes.indices.reversed() where keys.keyframes[i].animates(.speed) {
            keys.keyframes[i].animate(.speed, false)
            if keys.keyframes[i].channelList.isEmpty { keys.keyframes.remove(at: i) }
        }
        var look = videoProperties
        look.valueSpeed = 1
        if let curve {
            for key in curve.keys(footage: footageSeconds) {
                let rate = Float(max(1, frameRate))
                let time = (Float(key.time) * rate).rounded() / rate      // keyframes live on the frame grid
                keys.setKey(.speed, atLocal: time, value: Float(key.speed), base: look, clipStartTime: startTime, frameRate: frameRate, easing: .easeInOutSine)
            }
        }
        videoProperties = look
        keyframes = keys
        refitDuration()
    }
}
