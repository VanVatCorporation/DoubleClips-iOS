import Foundation

/// The colour grading of one clip (the Adjust panel): JSON key "colorGrade" on the clip, nil = none. The same settings and the same
/// numbers as ColorGrade.java on Android and desktop; keep them in step.
///
/// Everything that only depends on a pixel's own colour is baked into ONE small colour table (`Look.table`); what needs the picture
/// around a pixel or its place in it (sharpen, clarity, particles, vignette, the mask) is handed over as plain numbers.
nonisolated struct ColorGrade: Codable, Equatable {

    // MARK: The settings

    enum Slider: String, CaseIterable {
        case temp, tint, saturation, exposure, contrast, highlight, shadow, whites, blacks, brilliance, sharpen, clarity, particles, fade, vignette
        var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
        var lowest: Float { [.sharpen, .clarity, .particles, .fade].contains(self) ? 0 : -100 }
        /// Not part of the colour table.
        var isSpatial: Bool { [.sharpen, .clarity, .particles, .vignette].contains(self) }
    }

    /// HSL: where the eight colours (red, orange, yellow, green, cyan, blue, purple, magenta) sit on the hue circle, degrees.
    static let hueAt: [Float] = [0, 30, 60, 120, 180, 240, 280, 320]
    /// Points of the user's own LUT per axis as it is kept in the project, and of the baked table.
    static let stored = 17, baked = 32

    var enabled = true
    /// Slider values that aren't 0.
    var basic: [String: Float] = [:]
    /// Keyframed sliders: [clip-local seconds, value] in time order. Such a slider ignores `basic`.
    var keys: [String: [[Float]]] = [:]
    /// Auto adjust: amount, black point, white point, gamma, saturation.
    var auto: [Float]?
    /// Color correction: amount, red, green, blue gain.
    var balance: [Float]?
    /// Color match: amount, mean Y U V and spread Y U V of this picture, then of the one to look like.
    var match: [Float]?
    /// 8 colours x hue, saturation, brightness.
    var hsl: [Float]?
    /// Luma, red, green, blue: x, y, x, y ... An empty one is a straight line.
    var curves: [[Float]]?
    /// Four wheels x red, green, blue, brightness: shadows, middle, "tint" (the highlights' gain), offset.
    var primary: [Float]?
    var log: [Float]?
    var wheels: Float = 100
    var lut: Lut?
    var hdr: Hdr?
    var mask: Mask?

    /// A look-up table the user imported; it lives in the project itself. `data`: stored³ x RGB bytes (red fastest), base64.
    struct Lut: Codable, Equatable {
        var name = "LUT"
        var amount: Float = 100
        var protectSkin = false
        var data = ""

        init(name: String, data: String) { self.name = name; self.data = data }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? c.decode(String.self, forKey: .name)) ?? "LUT"
            amount = (try? c.decode(Float.self, forKey: .amount)) ?? 100
            protectSkin = (try? c.decode(Bool.self, forKey: .protectSkin)) ?? false
            data = (try? c.decode(String.self, forKey: .data)) ?? ""
        }
    }

    /// HDR footage shown as ordinary colours; `from` is "hlg" or "pq".
    struct Hdr: Codable, Equatable {
        var from = "hlg"
        var opacity: Float = 100
        var nits: Float = 1000

        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            from = (try? c.decode(String.self, forKey: .from)) ?? "hlg"
            opacity = (try? c.decode(Float.self, forKey: .opacity)) ?? 100
            nits = (try? c.decode(Float.self, forKey: .nits)) ?? 1000
        }
    }

    /// Where in the picture the grade shows; centre and size in fractions of the picture, rotation in degrees (clockwise).
    struct Mask: Codable, Equatable {
        static let types = ["linear", "mirror", "circle", "rect"]
        var type = "circle"
        var x: Float = 0.5, y: Float = 0.5, w: Float = 0.5, h: Float = 0.5
        var rotation: Float = 0
        var feather: Float = 20
        var invert = false
        /// 1 linear, 2 mirror, 3 circle, 4 rectangle.
        var kind: Int { (Self.types.firstIndex(of: type) ?? 0) + 1 }

        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func f(_ k: CodingKeys, _ d: Float) -> Float { (try? c.decode(Float.self, forKey: k)) ?? d }
            type = (try? c.decode(String.self, forKey: .type)) ?? "circle"
            x = f(.x, 0.5); y = f(.y, 0.5); w = f(.w, 0.5); h = f(.h, 0.5)
            rotation = f(.rotation, 0)
            feather = f(.feather, 20)
            invert = (try? c.decode(Bool.self, forKey: .invert)) ?? false
        }
    }

    init() {}

    private enum CodingKeys: String, CodingKey { case enabled, basic, keys, auto, balance, match, hsl, curves, primary, log, wheels, lut, hdr, mask }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func list(_ k: CodingKeys, _ n: Int) -> [Float]? {
            guard let v = try? c.decode([Float].self, forKey: k), v.count == n else { return nil }
            return v
        }
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        basic = (try? c.decode([String: Float].self, forKey: .basic)) ?? [:]
        keys = ((try? c.decode([String: [[Float]]].self, forKey: .keys)) ?? [:])
            .mapValues { $0.filter { $0.count == 2 } }.filter { !$0.value.isEmpty }
        auto = list(.auto, 5)
        balance = list(.balance, 4)
        match = list(.match, 13)
        hsl = list(.hsl, 24)
        curves = (try? c.decode([[Float]?].self, forKey: .curves))?.map { $0 ?? [] }
        primary = list(.primary, 16)
        log = list(.log, 16)
        wheels = (try? c.decode(Float.self, forKey: .wheels)) ?? 100
        lut = try? c.decode(Lut.self, forKey: .lut)
        hdr = try? c.decode(Hdr.self, forKey: .hdr)
        mask = try? c.decode(Mask.self, forKey: .mask)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        if !basic.isEmpty { try c.encode(basic, forKey: .basic) }
        if !keys.isEmpty { try c.encode(keys, forKey: .keys) }
        try c.encodeIfPresent(auto, forKey: .auto)
        try c.encodeIfPresent(balance, forKey: .balance)
        try c.encodeIfPresent(match, forKey: .match)
        try c.encodeIfPresent(hsl, forKey: .hsl)
        try c.encodeIfPresent(curves, forKey: .curves)
        try c.encodeIfPresent(primary, forKey: .primary)
        try c.encodeIfPresent(log, forKey: .log)
        try c.encode(wheels, forKey: .wheels)
        try c.encodeIfPresent(lut, forKey: .lut)
        try c.encodeIfPresent(hdr, forKey: .hdr)
        try c.encodeIfPresent(mask, forKey: .mask)
    }

    // MARK: Reading and changing it

    /// The slider's own value, whatever its keyframes say.
    func get(_ s: Slider) -> Float { basic[s.rawValue] ?? 0 }

    mutating func set(_ s: Slider, _ value: Float) {
        let v = value.isNaN ? 0 : max(s.lowest, min(100, value))
        basic[s.rawValue] = v == 0 ? nil : v
    }

    func isKeyed(_ s: Slider) -> Bool { !(keys[s.rawValue] ?? []).isEmpty }
    var isKeyed: Bool { keys.values.contains { !$0.isEmpty } }

    /// The slider at a clip-local time.
    func at(_ s: Slider, _ time: Double) -> Float {
        guard let k = keys[s.rawValue], var before = k.first else { return get(s) }
        for (i, next) in k.enumerated() {
            if time < Double(next[0]) {
                if i == 0 { return next[1] }
                let u = (time - Double(before[0])) / max(1e-6, Double(next[0] - before[0]))
                return Float(Double(before[1]) + Double(next[1] - before[1]) * (1 - cos(.pi * u)) / 2)
            }
            before = next
        }
        return before[1]
    }

    func keyAt(_ s: Slider, _ time: Double, near: Double) -> Int? {
        keys[s.rawValue]?.firstIndex { abs(Double($0[0]) - time) <= near }
    }

    mutating func putKey(_ s: Slider, _ time: Double, _ value: Float, near: Double) {
        if let i = keyAt(s, time, near: near) { keys[s.rawValue]![i][1] = value; return }
        var k = keys[s.rawValue] ?? []
        k.insert([Float(time), value], at: k.firstIndex { Double($0[0]) >= time } ?? k.count)
        keys[s.rawValue] = k
    }

    /// Takes a keyframe away; the last one leaves its value as the slider's own.
    mutating func removeKey(_ s: Slider, _ index: Int) {
        guard var k = keys[s.rawValue], k.indices.contains(index) else { return }
        let gone = k.remove(at: index)
        keys[s.rawValue] = k.isEmpty ? nil : k
        if k.isEmpty { set(s, gone[1]) }
    }

    /// A slider moved at a time: its keyframe there when it is keyframed, else its own value.
    mutating func change(_ s: Slider, _ time: Double, _ value: Float, near: Double) {
        if isKeyed(s) { putKey(s, time, value, near: near) } else { set(s, value) }
    }

    mutating func reset(_ s: Slider) {
        basic[s.rawValue] = nil
        keys[s.rawValue] = nil
    }

    /// The clip's start moved by `delta` against its footage: the keyframes stay on their frames.
    mutating func shiftKeys(_ delta: Float) {
        keys = keys.mapValues { $0.map { [$0[0] + delta, $0[1]] } }
    }

    /// The same settings with every slider at its value of one moment (no keyframes).
    func frozen(at time: Double) -> ColorGrade {
        var out = self
        for s in Slider.allCases where isKeyed(s) {
            out.reset(s)
            out.set(s, at(s, time))
        }
        return out
    }

    /// True when the settings change nothing (the clip then keeps no grade at all).
    var isNeutral: Bool {
        basic.isEmpty && !isKeyed && auto == nil && balance == nil && match == nil && Self.flat(hsl) && Self.flatCurves(curves)
            && Self.flat(primary) && Self.flat(log) && lut == nil && hdr == nil && mask == nil
    }

    fileprivate static func flat(_ a: [Float]?) -> Bool { a?.allSatisfy { $0 == 0 } ?? true }
    fileprivate static func flatCurves(_ c: [[Float]]?) -> Bool { c?.allSatisfy(\.isEmpty) ?? true }

    // MARK: What the compositor draws

    /// The grade of one frame.
    struct Look {
        /// Core Image's colour cube (baked³ x RGBA floats, red fastest), sRGB-coded colours in and out; nil = colours stay.
        var table: Data?
        /// Sharpen, clarity, particles (0 ... 1), vignette (-1 ... 1).
        var sharpen: Float = 0, clarity: Float = 0, particles: Float = 0, vignette: Float = 0
        var mask: Mask?
        /// Changes with the time, for the particles.
        var seed: Float = 0
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var tables: [ColorGrade: Data] = [:]
    nonisolated(unsafe) private static var order: [ColorGrade] = []

    /// What to draw at a clip-local time, or nil when that is nothing.
    static func look(_ grade: ColorGrade?, _ time: Double) -> Look? {
        guard let g = grade, g.enabled else { return nil }
        var out = Look()
        out.sharpen = g.at(.sharpen, time) / 100
        out.clarity = g.at(.clarity, time) / 100
        out.particles = g.at(.particles, time) / 100
        out.vignette = g.at(.vignette, time) / 100
        out.mask = g.mask
        out.seed = Float((max(0, time) * 24).rounded(.down).truncatingRemainder(dividingBy: 997))
        let colours = g.colours(time)
        if !colours.isNeutral {
            lock.lock()
            let known = tables[colours]
            lock.unlock()
            let table = known ?? colours.bake()
            out.table = table
            if known == nil {
                lock.lock()
                if tables[colours] == nil { tables[colours] = table; order.append(colours) }
                while order.count > 24 { tables[order.removeFirst()] = nil }
                lock.unlock()
            }
        }
        let plain = out.table == nil && out.sharpen == 0 && out.clarity == 0 && out.particles == 0 && out.vignette == 0
        return plain ? nil : out
    }

    /// Only what the table depends on, at one moment.
    private func colours(_ time: Double) -> ColorGrade {
        var c = self
        c.mask = nil
        c.keys = [:]
        for s in Slider.allCases { c.set(s, s.isSpatial ? 0 : (at(s, time) * 10).rounded() / 10) }
        return c
    }

    private func bake() -> Data {
        let n = Self.baked, m = Maths(self, 0), top = Float(n - 1)
        var out = [Float](repeating: 1, count: n * n * n * 4)
        out.withUnsafeMutableBufferPointer { p in
            var i = 0
            for b in 0..<n { for g in 0..<n { for r in 0..<n {
                let c = m.apply(SIMD3(Float(r) / top, Float(g) / top, Float(b) / top)).clamped(lowerBound: .zero, upperBound: .one)
                p[i] = c.x; p[i + 1] = c.y; p[i + 2] = c.z
                i += 4
            } } }
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// One colour through the whole grade, not limited to 0 ... 1.
    func apply(_ c: SIMD3<Float>, _ time: Double) -> SIMD3<Float> { Maths(self, time).apply(c) }

    // MARK: The automatic ones: made from a picture (0 ... 1 colours)

    enum Step { case balance, auto, match }

    /// The pixels as the steps ahead of an automatic one leave them, which is what that one has to work from.
    func before(_ step: Step, _ pixels: [SIMD3<Float>]) -> [SIMD3<Float>] {
        var g = ColorGrade()
        g.hdr = hdr
        if step != .balance { g.balance = balance }
        if step == .match { g.auto = auto }
        if g.isNeutral { return pixels }
        let m = Maths(g, 0)
        return pixels.map { m.apply($0).clamped(lowerBound: .zero, upperBound: .one) }
    }

    static func autoFor(_ pixels: [SIMD3<Float>], amount: Float) -> [Float] {
        var count = [Int](repeating: 0, count: 256), colour: Float = 0
        for p in pixels {
            count[max(0, min(255, Int(Maths.luma(p) * 255)))] += 1
            colour += p.max() - p.min()
        }
        let n = Double(max(1, pixels.count))
        func percentile(_ upTo: Double) -> Float {
            var sum = 0
            for i in 0..<256 { sum += count[i]; if Double(sum) >= upTo { return Float(i) / 255 } }
            return 1
        }
        // never stretched so far that a dark or flat scene falls apart
        let low = min(0.2, percentile(n * 0.005)), high = max(0.6, percentile(n * 0.995))
        let middle = Maths.clamp((percentile(n * 0.5) - low) / (high - low))
        let gamma = max(0.7, min(1.3, logf(Maths.mix(middle, 0.46, 0.5)) / logf(max(0.02, min(0.98, middle)))))
        return [amount, low, high, gamma, 1 + 0.25 * (1 - Maths.smooth(0.1, 0.4, colour / Float(n)))]
    }

    /// Color correction for this picture: gains that take its colour cast away.
    static func balanceFor(_ pixels: [SIMD3<Float>], amount: Float) -> [Float] {
        var sum = SIMD3<Double>()
        for p in pixels { for i in 0..<3 where p[i] < 0.98 { let v = Double(p[i]); sum[i] += v * v * v * v } }
        let m = (0..<3).map { max(1e-3, pow(sum[$0] / Double(max(1, pixels.count)), 0.25)) }
        let grey = 0.299 * m[0] + 0.587 * m[1] + 0.114 * m[2]
        return [amount] + m.map { Float(max(0.7, min(1.45, grey / $0))) }
    }

    /// Color match: makes `own` look like `other`.
    static func matchFor(_ own: [SIMD3<Float>], _ other: [SIMD3<Float>], amount: Float) -> [Float] {
        func spread(_ pixels: [SIMD3<Float>]) -> [Float] {
            var sum = SIMD3<Double>(), square = SIMD3<Double>()
            for p in pixels {
                let r = Double(p.x), g = Double(p.y), b = Double(p.z), y = 0.299 * r + 0.587 * g + 0.114 * b
                let v = SIMD3(y, (b - y) * 0.492, (r - y) * 0.877)
                sum += v
                square += v * v
            }
            let n = Double(max(1, pixels.count)), mean = sum / n
            return (0..<3).map { Float(mean[$0]) } + (0..<3).map { Float(max(0, square[$0] / n - mean[$0] * mean[$0]).squareRoot()) }
        }
        return [amount] + spread(own) + spread(other)
    }

    // MARK: .cube files

    /// Reads the text of a .cube file (3D or 1D); nil when it isn't one.
    static func readCube(name: String, text: String) -> Lut? {
        var n = 0, line = false, want = -1
        var low: [Float] = [0, 0, 0], high: [Float] = [1, 1, 1], v: [Float] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let w = raw.split(whereSeparator: \.isWhitespace)
            guard let first = w.first, !first.hasPrefix("#"), !first.hasPrefix("TITLE") else { continue }
            if first.first!.isLetter {
                if first == "LUT_3D_SIZE" || first == "LUT_1D_SIZE" {
                    line = first == "LUT_1D_SIZE"
                    guard w.count > 1, let size = Int(w[1]), size >= 2, size <= (line ? 65536 : 129) else { return nil }
                    n = size
                    want = (line ? n : n * n * n) * 3
                    v.reserveCapacity(want)
                } else if first == "DOMAIN_MIN" || first == "DOMAIN_MAX" {
                    let d = w.dropFirst().prefix(3).compactMap { Float($0) }
                    guard d.count == 3 else { return nil }
                    if first == "DOMAIN_MIN" { low = d } else { high = d }
                }
                continue
            }
            guard want >= 0, v.count + 3 <= want, w.count >= 3, let r = Float(w[0]), let g = Float(w[1]), let b = Float(w[2]) else { return nil }
            v.append(r); v.append(g); v.append(b)
        }
        guard want > 0, v.count == want else { return nil }
        var out = Data(capacity: stored * stored * stored * 3)
        for b in 0..<stored { for g in 0..<stored { for r in 0..<stored {
            let place = [r, g, b].enumerated().map { i, k in
                Maths.clamp((Float(k) / Float(stored - 1) - low[i]) / max(1e-6, high[i] - low[i])) * Float(n - 1)
            }
            let c = line ? SIMD3((0..<3).map { i -> Float in
                let k = min(Int(place[i]), n - 2)
                return Maths.mix(v[k * 3 + i], v[k * 3 + 3 + i], place[i] - Float(k))
            }) : v.withUnsafeBufferPointer { p in Maths.trilinear(n, SIMD3(place)) { SIMD3(p[$0 * 3], p[$0 * 3 + 1], p[$0 * 3 + 2]) } }
            for i in 0..<3 { out.append(UInt8((Maths.clamp(c[i]) * 255).rounded())) }
        } } }
        return Lut(name: name, data: out.base64EncodedString())
    }

    /// The curve through the points (x, y, x, y ...) at `n` even places, never overshooting them; nil for a straight line.
    static func curveTable(_ p: [Float], _ n: Int) -> [Float]? {
        let count = p.count / 2
        guard count > 0 else { return nil }
        var d = [Float](repeating: 0, count: count), slope = d
        for i in 0..<(count - 1) { d[i] = (p[i * 2 + 3] - p[i * 2 + 1]) / max(1e-4, p[i * 2 + 2] - p[i * 2]) }
        if count > 1 {
            for i in 0..<count {
                if i == 0 { slope[i] = d[0] } else if i == count - 1 { slope[i] = d[i - 1] }
                else { slope[i] = d[i - 1] * d[i] <= 0 ? 0 : 2 * d[i - 1] * d[i] / (d[i - 1] + d[i]) }
            }
        }
        var out = [Float](repeating: 0, count: n), s = 0
        for i in 0..<n {
            let x = Float(i) / Float(n - 1)
            if x <= p[0] { out[i] = p[1]; continue }
            if x >= p[count * 2 - 2] { out[i] = p[count * 2 - 1]; continue }
            while x > p[s * 2 + 2] { s += 1 }
            let w = max(1e-4, p[s * 2 + 2] - p[s * 2]), t = (x - p[s * 2]) / w, t2 = t * t, t3 = t2 * t
            let a = (2 * t3 - 3 * t2 + 1) * p[s * 2 + 1], b = (t3 - 2 * t2 + t) * w * slope[s]
            let e = (3 * t2 - 2 * t3) * p[s * 2 + 3], f = (t3 - t2) * w * slope[s + 1]
            out[i] = Maths.clamp(a + b + e + f)
        }
        return out
    }
}

nonisolated extension ColorGrade: Hashable {
    /// Enough to spread the tables; two different grades with the same hash are still told apart by ==.
    func hash(into h: inout Hasher) {
        h.combine(basic); h.combine(auto); h.combine(balance); h.combine(match); h.combine(hsl); h.combine(curves)
        h.combine(primary); h.combine(log); h.combine(wheels); h.combine(lut?.name); h.combine(lut?.amount); h.combine(hdr?.nits)
    }
}

// MARK: - The maths

nonisolated extension ColorGrade {
    /// The settings of one moment, ready to run on many colours.
    fileprivate struct Maths {
        typealias RGB = SIMD3<Float>
        let g: ColorGrade
        let temp, tint, saturation, exposure, contrast, highlight, shadow, whites, blacks, brilliance, fade: Float
        let tables: [[Float]?]
        let hslOn, primaryOn, logOn, toneOn: Bool
        let lut: [UInt8]?

        init(_ g: ColorGrade, _ time: Double) {
            self.g = g
            func v(_ s: Slider) -> Float { g.at(s, time) / 100 }
            temp = v(.temp); tint = v(.tint); saturation = v(.saturation)
            exposure = Float(pow(2, Double(v(.exposure)) * 1.5 / 2.2))      // stops of light on gamma-coded colours
            contrast = v(.contrast); highlight = v(.highlight); shadow = v(.shadow)
            whites = v(.whites); blacks = v(.blacks); brilliance = v(.brilliance); fade = v(.fade)
            toneOn = highlight != 0 || shadow != 0 || whites != 0 || blacks != 0 || brilliance != 0
            hslOn = !ColorGrade.flat(g.hsl)
            primaryOn = !ColorGrade.flat(g.primary)
            logOn = !ColorGrade.flat(g.log)
            tables = (0..<4).map { i in g.curves.flatMap { i < $0.count ? ColorGrade.curveTable($0[i], 256) : nil } }
            let bytes = g.lut.flatMap { Data(base64Encoded: $0.data) }.map { [UInt8]($0) }
            lut = bytes?.count == stored * stored * stored * 3 ? bytes : nil
        }

        static func clamp(_ v: Float) -> Float { v > 0 ? min(v, 1) : 0 }
        static func luma(_ c: RGB) -> Float { 0.299 * c.x + 0.587 * c.y + 0.114 * c.z }
        static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float { let t = clamp((x - a) / (b - a)); return t * t * (3 - 2 * t) }
        static func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
        static func mix(_ a: RGB, _ b: RGB, _ t: Float) -> RGB { a + (b - a) * t }
        static func saturate(_ c: RGB, _ k: Float) -> RGB { let y = luma(c); return (c - y) * k + y }
        /// Takes a colour of brightness `y` to brightness `to`, keeping it about as colourful as it looks.
        static func relight(_ c: RGB, _ y: Float, _ to: Float) -> RGB { (c - y) * max(0, (to + 0.05) / (y + 0.05)).squareRoot() + to }

        static func read(_ table: [Float], _ x: Float) -> Float {
            let at = clamp(x) * Float(table.count - 1), i = min(Int(at), table.count - 2)
            return mix(table[i], table[i + 1], at - Float(i))
        }

        static func trilinear(_ n: Int, _ at: RGB, _ value: (Int) -> RGB) -> RGB {
            let r = min(Int(at.x), n - 2), g = min(Int(at.y), n - 2), b = min(Int(at.z), n - 2)
            let f = at - RGB(Float(r), Float(g), Float(b)), i = (b * n + g) * n + r
            func along(_ i: Int) -> RGB { f.x == 0 ? value(i) : mix(value(i), value(i + 1), f.x) }
            func plane(_ i: Int) -> RGB { mix(along(i), along(i + n), f.y) }
            return mix(plane(i), plane(i + n * n), f.z)
        }

        func apply(_ input: RGB) -> RGB {
            var c = input
            if let h = g.hdr { c = Self.hdr(c, h) }
            if let b = g.balance { c *= Self.mix(RGB(repeating: 1), RGB(b[1], b[2], b[3]), b[0] / 100) }
            if let a = g.auto {
                let k = a[0] / 100, y = Self.luma(c)
                for i in 0..<3 { c[i] = Self.mix(c[i], powf(Self.clamp((c[i] - a[1]) / max(0.05, a[2] - a[1])), a[3]), k) }
                if y > 0 { c = Self.saturate(c, Self.mix(1, a[4], k)) }
            }
            if let m = g.match { c = Self.match(c, m) }
            if let l = g.lut, let bytes = lut { c = Self.lut(c, l, bytes) }

            if temp != 0 { c.x *= 1 + 0.25 * temp; c.z *= 1 - 0.25 * temp }
            if tint != 0 { c *= RGB(1 + 0.08 * tint, 1 - 0.16 * tint, 1 + 0.08 * tint) }
            c *= exposure
            if contrast > 0 {
                let x = RGB(Self.clamp(c.x), Self.clamp(c.y), Self.clamp(c.z))
                c += (x * x * (3 - 2 * x) - x) * (contrast * 1.1)
            } else if contrast < 0 {
                c += (c - 0.5) * (contrast * 0.6)
            }
            if toneOn {
                let y = Self.clamp(Self.luma(c)), n = 1 - y
                let low = y * n * n * n / 0.105, high = y * y * y * n / 0.105
                var to = y + 0.09 * (shadow + 0.7 * brilliance) * low + 0.09 * (highlight - 0.35 * brilliance) * high
                to += 0.18 * whites * y * y * y * y + 0.12 * blacks * n * n * n * n
                c = Self.relight(c, y, to)
                if brilliance != 0 { c = Self.saturate(c, 1 + 0.12 * brilliance) }
            }
            if saturation != 0 { c = Self.saturate(c, 1 + saturation) }
            if fade != 0 { c = Self.mix(c, c * 0.74 + 0.16, fade) }
            if hslOn, let s = g.hsl { c = Self.hsl(c, s) }
            for i in 0..<3 { if let t = tables[i + 1] { c[i] = Self.read(t, c[i]) } }
            if let t = tables[0] { let y = Self.clamp(Self.luma(c)); c = Self.relight(c, y, Self.read(t, y)) }
            if primaryOn || logOn, g.wheels > 0 { c = wheels(c) }
            return c
        }

        private func wheels(_ was: RGB) -> RGB {
            var c = was
            if primaryOn, let p = g.primary {
                for i in 0..<3 {
                    let lift = 0.25 * (p[i] + p[3]), mid = p[4 + i] + p[7], gain = p[8 + i] + p[11], offset = 0.25 * (p[12 + i] + p[15])
                    let v = c[i] * powf(2, 0.8 * gain) + lift * (1 - Self.clamp(c[i])) + offset
                    c[i] = mid == 0 ? v : powf(max(0, v), powf(2, -mid))
                }
            }
            if logOn, let p = g.log {
                let y = Self.clamp(Self.luma(c)), dark = 1 - Self.smooth(0.1, 0.45, y), light = Self.smooth(0.55, 0.9, y), middle = 1 - dark - light
                for i in 0..<3 {
                    let ends = dark * (p[i] + p[3]) + light * (p[8 + i] + p[11])
                    c[i] += 0.25 * (ends + middle * (p[4 + i] + p[7]) + p[12 + i] + p[15])
                }
            }
            return Self.mix(was, c, g.wheels / 100)
        }

        private static func match(_ c: RGB, _ m: [Float]) -> RGB {
            let k = m[0] / 100, y = luma(c)
            let own = RGB(y, (c.z - y) * 0.492, (c.x - y) * 0.877)
            var to = own
            for i in 0..<3 { to[i] = mix(own[i], (own[i] - m[1 + i]) * max(0.5, min(2, m[10 + i] / max(0.01, m[4 + i]))) + m[7 + i], k) }
            let r = to.x + to.z / 0.877, b = to.x + to.y / 0.492
            return RGB(r, (to.x - 0.299 * r - 0.114 * b) / 0.587, b)
        }

        /// Hue 0 ... 360.
        private static func hue(_ c: RGB) -> Float {
            let top = c.max(), d = top - c.min()
            guard d >= 1e-5 else { return 0 }
            let h = top == c.x ? (c.y - c.z) / d : top == c.y ? 2 + (c.z - c.x) / d : 4 + (c.x - c.y) / d
            return (h * 60 + 360).truncatingRemainder(dividingBy: 360)
        }

        private static func hsl(_ input: RGB, _ s: [Float]) -> RGB {
            var c = RGB(clamp(input.x), clamp(input.y), clamp(input.z))
            let top = c.max(), low = c.min(), strength = smooth(0.02, 0.2, top - low)       // greys have no hue to change
            guard strength > 0 else { return c }
            let h = hue(c)
            let a = ColorGrade.hueAt.lastIndex { h >= $0 } ?? 0, b = (a + 1) % 8
            let t = (h - ColorGrade.hueAt[a]) / ((b == 0 ? 360 : ColorGrade.hueAt[b]) - ColorGrade.hueAt[a])
            let dh = mix(s[a * 3], s[b * 3], t) / 100 * 30 * strength
            let ds = mix(s[a * 3 + 1], s[b * 3 + 1], t) / 100 * strength, dl = mix(s[a * 3 + 2], s[b * 3 + 2], t) / 100 * strength
            if dh != 0 {
                let x = (h + dh + 360).truncatingRemainder(dividingBy: 360) / 60
                let mid = low + (top - low) * (1 - abs(x.truncatingRemainder(dividingBy: 2) - 1))
                switch Int(x) % 6 {
                case 0: c = RGB(top, mid, low)
                case 1: c = RGB(mid, top, low)
                case 2: c = RGB(low, top, mid)
                case 3: c = RGB(low, mid, top)
                case 4: c = RGB(mid, low, top)
                default: c = RGB(top, low, mid)
                }
            }
            if ds != 0 { c = saturate(c, 1 + ds) }
            if dl > 0 { c = mix(c, RGB(repeating: 1), dl * 0.5) } else if dl < 0 { c *= 1 + dl * 0.7 }
            return c
        }

        private static func lut(_ c: RGB, _ lut: Lut, _ d: [UInt8]) -> RGB {
            let n = ColorGrade.stored
            let at = RGB(clamp(c.x), clamp(c.y), clamp(c.z)) * Float(n - 1)
            let v = trilinear(n, at) { RGB(Float(d[$0 * 3]), Float(d[$0 * 3 + 1]), Float(d[$0 * 3 + 2])) } / 255
            var k = lut.amount / 100
            if lut.protectSkin { k *= 1 - 0.75 * skin(c) }
            return mix(c, v, k)
        }

        /// How much a colour looks like skin, 0 ... 1.
        private static func skin(_ c: RGB) -> Float {
            let top = c.max()
            guard top >= 0.1 else { return 0 }
            var h = hue(c)
            let s = (top - c.min()) / top
            if h > 180 { h -= 360 }
            return smooth(-10, 8, h) * (1 - smooth(38, 55, h)) * smooth(0.08, 0.2, s) * (1 - smooth(0.65, 0.85, s))
        }

        private static func hdr(_ c: RGB, _ h: Hdr) -> RGB {
            var l = RGB()
            let peak = max(200, h.nits), pq = h.from == "pq"
            for i in 0..<3 {
                let e = Double(clamp(c[i]))
                if pq {
                    let p = pow(e, 1 / 78.84375)
                    l[i] = Float(10000 * pow(max(0, p - 0.8359375) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578125))
                } else {
                    l[i] = Float(e <= 0.5 ? e * e / 3 : (exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12)
                }
            }
            if !pq { l *= peak * powf(max(1e-6, 0.2627 * l.x + 0.678 * l.y + 0.0593 * l.z), 0.2) }
            // Rec. 2020 to Rec. 709 colours, then the light above ordinary white is squeezed in
            let r = 1.6605 * l.x - 0.5876 * l.y - 0.0728 * l.z
            let g = -0.1246 * l.x + 1.1329 * l.y - 0.0083 * l.z
            let b = -0.0182 * l.x - 0.1006 * l.y + 1.1187 * l.z
            let y = max(1e-4, (0.2126 * r + 0.7152 * g + 0.0722 * b) / 203), white = peak / 203
            let k = (1 + y / (white * white)) / (1 + y) * 1.3 / 203
            let o = RGB(powf(clamp(r * k), 1 / 2.2), powf(clamp(g * k), 1 / 2.2), powf(clamp(b * k), 1 / 2.2))
            return mix(c, o, h.opacity / 100)
        }
    }
}
