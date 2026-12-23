import Foundation

// Counting loops and min / max for plain numbers. The standard ones are generic, and a debug build runs those unspecialised: tracking
// was then some sixty times slower than in a release build. In this file `a..<b` and `min` / `max` mean these.
nonisolated private struct UpTo: Sequence, IteratorProtocol {
    var at: Int
    let end: Int
    @inline(__always) mutating func next() -> Int? {
        if at >= end { return nil }
        at &+= 1
        return at &- 1
    }
    @inline(__always) func makeIterator() -> UpTo { self }
}
@inline(__always) nonisolated private func ..< (a: Int, b: Int) -> UpTo { UpTo(at: a, end: b) }
@inline(__always) nonisolated private func min(_ a: Int, _ b: Int) -> Int { a < b ? a : b }
@inline(__always) nonisolated private func max(_ a: Int, _ b: Int) -> Int { a > b ? a : b }
@inline(__always) nonisolated private func min(_ a: Double, _ b: Double) -> Double { a < b ? a : b }
@inline(__always) nonisolated private func max(_ a: Double, _ b: Double) -> Double { a > b ? a : b }

/// Follows one object through a video: give it a frame and a box (`start`), then every following frame (`next`).
///
/// Two correlation filters (the DSST tracker), number for number Android's / desktop's MotionTracker.java: one finds where the object moved,
/// on brightness, edge directions and colour of the patch around it; the other how much bigger or smaller it got. Both learn only from
/// frames where the object was found for sure, so something passing in front of it is not learned. The box keeps its shape.
/// Frames are packed RGB, 3 bytes a pixel. Not thread-safe.
nonisolated final class MotionTracker {
    
    private typealias Floats = UnsafeMutablePointer<Float>
    /// Cells of the search patch per side (a power of two), each `cell` x `cell` samples.
    private static let n = 64, cell = 2, patch = 128, n2 = 64 * 64
    private static let orientations = 8, channels = 11
    /// The patch reaches this many object sizes past the box (both sides together).
    private static let context = 1.5
    private static let lambda: Float = 1e-2, learnRate: Float = 0.03, scaleLearnRate: Float = 0.03
    private static let scales = 17, scalePatch = 32, scaleCells = 8, scaleFeatureCount = 8 * 8 * 8
    private static let scaleStep = 1.02
    /// Peak-to-sidelobe ratio under which the object counts as not found, or under this share of how surely it is usually found.
    private static let lostPsr = 5.5, lostShare = 0.35, maxLostPsr = 10.0
    
    /// Where the object is, in pixels of the frame. Confidence 0 = not found (the box stays where it was).
    struct Result {
        let cx: Double, cy: Double, w: Double, h: Double
        let confidence: Float
        var found: Bool { confidence > 0 }
    }
    
    private let width: Int, height: Int
    private var frame: UnsafePointer<UInt8>!
    private var cx = 0.0, cy = 0.0, w = 0.0, h = 0.0, startW = 0.0
    private var usualPsr = 0.0
    
    private var owned: [Floats] = []
    // Per channel one after the other: channel c starts at c * n2.
    private let numRe: Floats, numIm: Floats, den: Floats, goalRe: Floats, goalIm: Floats, fRe: Floats, fIm: Floats
    private let respRe: Floats, respIm: Floats, hann: Floats, red: Floats, green: Floats, blue: Floats
    private let sNumRe: Floats, sNumIm: Floats, sDen: Floats, sGoalRe: Floats, sGoalIm: Floats, dftCos: Floats, dftSin: Floats
    private let scaleZ: Floats, cells: Floats
    private let fftCos: Floats, fftSin: Floats, lineRe: Floats, lineIm: Floats
    private var bitReverse = [Int](repeating: 0, count: 64)
    
    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        var made: [Floats] = []
        func floats(_ count: Int) -> Floats {
            let p = Floats.allocate(capacity: count)
            p.initialize(repeating: 0, count: count)
            made.append(p)
            return p
        }
        let n = Self.n, n2 = Self.n2, all = Self.channels * n2, s = Self.scales, sf = Self.scaleFeatureCount * s
        numRe = floats(all); numIm = floats(all); den = floats(n2); goalRe = floats(n2); goalIm = floats(n2); fRe = floats(all); fIm = floats(all)
        respRe = floats(n2); respIm = floats(n2); hann = floats(n)
        red = floats(Self.patch * Self.patch); green = floats(Self.patch * Self.patch); blue = floats(Self.patch * Self.patch)
        sNumRe = floats(sf); sNumIm = floats(sf); sDen = floats(s); sGoalRe = floats(s); sGoalIm = floats(s); dftCos = floats(s); dftSin = floats(s)
        scaleZ = floats(sf); cells = floats(Self.scaleFeatureCount)
        fftCos = floats(n / 2); fftSin = floats(n / 2); lineRe = floats(n); lineIm = floats(n)
        owned = made
        for i in 0..<n { hann[i] = Float(0.5 - 0.5 * cos(2 * .pi * (Double(i) + 0.5) / Double(n))) }
        for i in 0..<n / 2 {
            fftCos[i] = Float(cos(2 * .pi * Double(i) / Double(n)))
            fftSin[i] = Float(-sin(2 * .pi * Double(i) / Double(n)))
        }
        for i in 0..<n { var r = 0; for b in 0..<6 where i & (1 << b) != 0 { r |= 1 << (5 - b) }; bitReverse[i] = r }
        for i in 0..<s {
            dftCos[i] = Float(cos(2 * .pi * Double(i) / Double(s)))
            dftSin[i] = Float(-sin(2 * .pi * Double(i) / Double(s)))
        }
        // What the filters should answer: a small bump on the object (at cell 0, wrapping around) and on "same size".
        for y in 0..<n { for x in 0..<n {
            let dx = Double(x <= n / 2 ? x : x - n), dy = Double(y <= n / 2 ? y : y - n)
            goalRe[y * n + x] = Float(exp(-(dx * dx + dy * dy) / 8))
        } }
        fft2(goalRe, goalIm, inverse: false)
        let bump = floats(s)
        owned = made
        for i in 0..<s { let d = Double(i - s / 2); bump[i] = Float(exp(-d * d / (2 * 1.2 * 1.2))) }
        dft(bump, sGoalRe, sGoalIm)
    }
    
    deinit { for p in owned { p.deallocate() } }
    
    /// The first frame and the box around the object in it (centre and size, pixels). The frame is only read during the call.
    func start(_ rgb: UnsafePointer<UInt8>, cx: Double, cy: Double, w: Double, h: Double) {
        frame = rgb
        self.cx = cx; self.cy = cy
        self.w = max(4, w); self.h = max(4, h)
        startW = self.w
        usualPsr = 0
        learn(1)
        learnScale(1)
    }
    
    /// The next frame: finds the object in it.
    func next(_ rgb: UnsafePointer<UInt8>) -> Result {
        frame = rgb
        var hit = find(cx, cy)
        let lostBelow = max(Self.lostPsr, min(Self.maxLostPsr, Self.lostShare * usualPsr))
        if hit.psr < lostBelow {   // not where it was: it may have jumped past the patch
            let sx = regionW * 0.4, sy = regionH * 0.4
            for j in -1...1 { for i in -1...1 where i != 0 || j != 0 {
                let other = find(Self.clamp(cx + Double(i) * sx, 0, Double(width)), Self.clamp(cy + Double(j) * sy, 0, Double(height)))
                if other.psr > hit.psr && other.psr >= lostBelow * 1.3 { hit = other }   // a jump needs a surer match
            } }
        }
        if hit.psr < lostBelow { return Result(cx: cx, cy: cy, w: w, h: h, confidence: 0) }
        // Once more, centred on the find: the window is then on the object and the peak is at its sharpest.
        let again = find(hit.x, hit.y)
        if again.psr >= hit.psr * 0.8 { hit = again }
        cx = hit.x
        cy = hit.y
        usualPsr = usualPsr == 0 ? hit.psr : 0.95 * usualPsr + 0.05 * hit.psr
        let scale = findScale(), nw = w * scale
        if nw >= 4 && h * scale >= 4 && nw <= Double(width) * 2 && h * scale <= Double(height) * 2 && nw > startW * 0.05 {
            w = nw
            h *= scale
        }
        learn(Self.learnRate)
        learnScale(Self.scaleLearnRate)
        return Result(cx: cx, cy: cy, w: w, h: h, confidence: Float(Self.clamp(hit.psr / 15, 0.05, 1)))
    }
    
    // MARK: Where
    
    private var regionW: Double { w + Self.context * (w * h).squareRoot() }
    private var regionH: Double { h + Self.context * (w * h).squareRoot() }
    
    @_optimize(speed)
    private func find(_ atX: Double, _ atY: Double) -> (x: Double, y: Double, psr: Double) {
        let n = Self.n, n2 = Self.n2
        features(atX, atY)
        respRe.update(repeating: 0, count: n2)
        respIm.update(repeating: 0, count: n2)
        for c in 0..<Self.channels {
            let ar = numRe + c * n2, ai = numIm + c * n2, zr = fRe + c * n2, zi = fIm + c * n2
            for i in 0..<n2 {   // conj(filter) * patch
                respRe[i] += ar[i] * zr[i] + ai[i] * zi[i]
                respIm[i] += ar[i] * zi[i] - ai[i] * zr[i]
            }
        }
        for i in 0..<n2 {
            let d = 1 / (den[i] + Self.lambda)
            respRe[i] *= d
            respIm[i] *= d
        }
        fft2(respRe, respIm, inverse: true)
        var best = 0
        for i in 1..<n2 where respRe[i] > respRe[best] { best = i }
        let bx = best % n, by = best / n
        var sum = 0.0, sq = 0.0, count = 0
        for y in 0..<n {
            var dy = abs(y - by); dy = min(dy, n - dy)
            for x in 0..<n {
                var dx = abs(x - bx); dx = min(dx, n - dx)
                if dx <= 5 && dy <= 5 { continue }
                let v = Double(respRe[y * n + x])
                sum += v; sq += v * v; count += 1
            }
        }
        let mean = sum / Double(count), sd = max(1e-12, sq / Double(count) - mean * mean).squareRoot()
        let peak = Double(respRe[best])
        func at(_ x: Int, _ y: Int) -> Double { Double(respRe[((y + n) % n) * n + (x + n) % n]) }
        var ox = Double(bx) + Self.vertex(at(bx - 1, by), peak, at(bx + 1, by))
        var oy = Double(by) + Self.vertex(at(bx, by - 1), peak, at(bx, by + 1))
        if ox > Double(n) / 2 { ox -= Double(n) }
        if oy > Double(n) / 2 { oy -= Double(n) }
        return (atX + ox * regionW / Double(n), atY + oy * regionH / Double(n), (peak - mean) / sd)
    }
    
    /// Where between the cells the top is: the vertex of the parabola through three neighbours, -0.5 ... 0.5.
    private static func vertex(_ left: Double, _ mid: Double, _ right: Double) -> Double {
        let d = left - 2 * mid + right
        return d >= -1e-9 ? 0 : clamp(0.5 * (left - right) / d, -0.5, 0.5)
    }
    
    @_optimize(speed)
    private func learn(_ rate: Float) {
        let n2 = Self.n2, keep = 1 - rate
        features(cx, cy)
        for i in 0..<n2 { den[i] *= keep }
        for c in 0..<Self.channels {
            let zr = fRe + c * n2, zi = fIm + c * n2, ar = numRe + c * n2, ai = numIm + c * n2
            for i in 0..<n2 {   // A = conj(goal) * patch, so that conj(A) * patch / B gives the goal back
                ar[i] = keep * ar[i] + rate * (goalRe[i] * zr[i] + goalIm[i] * zi[i])
                ai[i] = keep * ai[i] + rate * (goalRe[i] * zi[i] - goalIm[i] * zr[i])
                den[i] += rate * (zr[i] * zr[i] + zi[i] * zi[i])
            }
        }
    }
    
    /// The windowed features of the patch around a point, transformed, into `fRe` / `fIm`.
    @_optimize(speed)
    private func features(_ atX: Double, _ atY: Double) {
        let n = Self.n, n2 = Self.n2, patch = Self.patch, cell = Self.cell, o = Self.orientations
        samplePatch(atX, atY, regionW, regionH, patch)
        fRe.update(repeating: 0, count: Self.channels * n2)
        fIm.update(repeating: 0, count: Self.channels * n2)
        edgeCells(patch, cell, n, fRe)
        let grey = fRe + o * n2, rg = fRe + (o + 1) * n2, yb = fRe + (o + 2) * n2
        let scale = 1 / Float(cell * cell)
        for y in 0..<patch { for x in 0..<patch {
            let p = y * patch + x, q = (y / cell) * n + x / cell
            let r = red[p], g = green[p], b = blue[p]
            grey[q] += scale * (0.299 * r + 0.587 * g + 0.114 * b)
            rg[q] += scale * (r - g)
            yb[q] += scale * (0.5 * (r + g) - b)
        } }
        for c in 0..<Self.channels {
            let f = fRe + c * n2
            var mean: Float = 0
            for i in 0..<n2 { mean += f[i] }
            mean /= Float(n2)
            for y in 0..<n { for x in 0..<n { f[y * n + x] = (f[y * n + x] - mean) * hann[x] * hann[y] } }
            fft2(f, fIm + c * n2, inverse: false)
        }
    }
    
    // MARK: How big
    
    /// Into `scaleZ`: feature f at scale s is `scaleZ[f * scales + s]`.
    @_optimize(speed)
    private func scaleFeatures() {
        let s = Self.scales, sp = Self.scalePatch, sc = Self.scaleCells
        for i in 0..<s {
            let k = pow(Self.scaleStep, Double(i - s / 2))
            samplePatch(cx, cy, w * k, h * k, sp)
            cells.update(repeating: 0, count: Self.scaleFeatureCount)
            edgeCells(sp, sp / sc, sc, cells)
            let window = Float(0.5 - 0.5 * cos(2 * .pi * Double(i + 1) / Double(s + 1)))
            for f in 0..<Self.scaleFeatureCount { scaleZ[f * s + i] = cells[f] * window }
        }
    }
    
    @_optimize(speed)
    private func findScale() -> Double {
        let s = Self.scales
        scaleFeatures()
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: s * 4) { t -> Double in
            let re = t.baseAddress!, im = re + s, zr = re + 2 * s, zi = re + 3 * s
            re.update(repeating: 0, count: s * 4)
            for f in 0..<Self.scaleFeatureCount {
                dft(scaleZ + f * s, zr, zi)
                let nr = sNumRe + f * s, ni = sNumIm + f * s
                for i in 0..<s {
                    re[i] += nr[i] * zr[i] + ni[i] * zi[i]
                    im[i] += nr[i] * zi[i] - ni[i] * zr[i]
                }
            }
            var resp = [Double](repeating: 0, count: s), best = 0
            for k in 0..<s {
                var v = 0.0
                for i in 0..<s {   // inverse DFT, real part
                    let a = (i * k) % s
                    v += Double((re[i] * dftCos[a] + im[i] * dftSin[a]) / (sDen[i] + Self.lambda))
                }
                resp[k] = v
                if v > resp[best] { best = k }
            }
            var at = Double(best)
            if best > 0 && best < s - 1 { at += Self.vertex(resp[best - 1], resp[best], resp[best + 1]) }
            return pow(Self.scaleStep, Self.clamp(at - Double(s / 2), -4, 4))   // at most 8 % a frame
        }
    }
    
    @_optimize(speed)
    private func learnScale(_ rate: Float) {
        let s = Self.scales, keep = 1 - rate
        scaleFeatures()
        withUnsafeTemporaryAllocation(of: Float.self, capacity: s * 2) { t in
            let zr = t.baseAddress!, zi = zr + s
            for i in 0..<s { sDen[i] *= keep }
            for f in 0..<Self.scaleFeatureCount {
                dft(scaleZ + f * s, zr, zi)
                let nr = sNumRe + f * s, ni = sNumIm + f * s
                for i in 0..<s {
                    nr[i] = keep * nr[i] + rate * (sGoalRe[i] * zr[i] + sGoalIm[i] * zi[i])
                    ni[i] = keep * ni[i] + rate * (sGoalRe[i] * zi[i] - sGoalIm[i] * zr[i])
                    sDen[i] += rate * (zr[i] * zr[i] + zi[i] * zi[i])
                }
            }
        }
    }
    
    // MARK: Pixels
    
    /// Resamples a rectangle of the frame to n x n (0 ... 1 per colour); outside the frame its edge pixels repeat.
    @_optimize(speed)
    private func samplePatch(_ atX: Double, _ atY: Double, _ rw: Double, _ rh: Double, _ n: Int) {
        let stepX = rw / Double(n), stepY = rh / Double(n)
        let subX = Int(Self.clamp(stepX.rounded(.up), 1, 4)), subY = Int(Self.clamp(stepY.rounded(.up), 1, 4))   // average when shrinking
        let norm = 1 / (255 * Float(subX * subY))
        let frame = self.frame!, maxX = Double(width - 1), maxY = Double(height - 1)
        for y in 0..<n { for x in 0..<n {
            var r: Float = 0, g: Float = 0, b: Float = 0
            for j in 0..<subY {
                let py = Self.clamp(atY - rh / 2 + (Double(y) + (Double(j) + 0.5) / Double(subY)) * stepY - 0.5, 0, maxY)
                let y0 = Int(py), y1 = min(height - 1, y0 + 1), fy = Float(py - Double(y0))
                for i in 0..<subX {
                    let px = Self.clamp(atX - rw / 2 + (Double(x) + (Double(i) + 0.5) / Double(subX)) * stepX - 0.5, 0, maxX)
                    let x0 = Int(px), x1 = min(width - 1, x0 + 1), fx = Float(px - Double(x0))
                    let a = (1 - fx) * (1 - fy), c = fx * (1 - fy), d = (1 - fx) * fy, e = fx * fy
                    let p00 = frame + 3 * (y0 * width + x0), p10 = frame + 3 * (y0 * width + x1)
                    let p01 = frame + 3 * (y1 * width + x0), p11 = frame + 3 * (y1 * width + x1)
                    r += a * Float(p00[0]) + c * Float(p10[0]) + d * Float(p01[0]) + e * Float(p11[0])
                    g += a * Float(p00[1]) + c * Float(p10[1]) + d * Float(p01[1]) + e * Float(p11[1])
                    b += a * Float(p00[2]) + c * Float(p10[2]) + d * Float(p01[2]) + e * Float(p11[2])
                }
            }
            let q = y * n + x
            red[q] = r * norm; green[q] = g * norm; blue[q] = b * norm
        } }
    }
    
    /// Edge strength per direction in each cell of the sampled n x n patch, evened out by the edges in the cell itself.
    @_optimize(speed)
    private func edgeCells(_ n: Int, _ cell: Int, _ cells: Int, _ out: Floats) {
        let os = Self.orientations, per = cells * cells, red = self.red, green = self.green, blue = self.blue
        @inline(__always) func grey(_ p: Int) -> Float { 0.299 * red[p] + 0.587 * green[p] + 0.114 * blue[p] }
        for y in 0..<n {
            let up = max(0, y - 1) * n, down = min(n - 1, y + 1) * n
            for x in 0..<n {
                let gx = grey(y * n + min(n - 1, x + 1)) - grey(y * n + max(0, x - 1)), gy = grey(down + x) - grey(up + x)
                let mag = (gx * gx + gy * gy).squareRoot()
                if mag < 1e-4 { continue }
                var angle = atan2(Double(gy), Double(gx))
                if angle < 0 { angle += .pi }
                let pos = angle / .pi * Double(os), o = Int(pos), f = Float(pos - Double(o))
                let q = (y / cell) * cells + x / cell
                out[(o % os) * per + q] += mag * (1 - f)
                out[((o + 1) % os) * per + q] += mag * f
            }
        }
        for q in 0..<per {
            var e: Float = 0
            for o in 0..<os { e += out[o * per + q] * out[o * per + q] }
            let k = 0.5 / (e.squareRoot() + 0.08 * Float(cell * cell))
            for o in 0..<os { out[o * per + q] *= k }
        }
    }
    
    // MARK: Transforms
    
    @_optimize(speed)
    private func dft(_ input: Floats, _ re: Floats, _ im: Floats) {
        let s = Self.scales
        for k in 0..<s {
            var r: Float = 0, i: Float = 0, a = 0
            for t in 0..<s {
                r += input[t] * dftCos[a]
                i += input[t] * dftSin[a]
                a += k
                if a >= s { a -= s }
            }
            re[k] = r
            im[k] = i
        }
    }
    
    @_optimize(speed)
    private func fft2(_ re: Floats, _ im: Floats, inverse: Bool) {
        for y in 0..<Self.n { line(re, im, y * Self.n, 1, inverse) }
        for x in 0..<Self.n { line(re, im, x, Self.n, inverse) }
    }
    
    @_optimize(speed)
    private func line(_ re: Floats, _ im: Floats, _ from: Int, _ step: Int, _ inverse: Bool) {
        let n = Self.n, lineRe = self.lineRe, lineIm = self.lineIm
        for i in 0..<n {
            let p = from + bitReverse[i] * step
            lineRe[i] = re[p]
            lineIm[i] = im[p]
        }
        var size = 2
        while size <= n {
            let half = size / 2, stride = n / size
            var s = 0
            while s < n {
                for k in 0..<half {
                    let c = fftCos[k * stride], sn = inverse ? -fftSin[k * stride] : fftSin[k * stride]
                    let a = s + k, b = a + half
                    let tr = lineRe[b] * c - lineIm[b] * sn, ti = lineRe[b] * sn + lineIm[b] * c
                    lineRe[b] = lineRe[a] - tr
                    lineIm[b] = lineIm[a] - ti
                    lineRe[a] += tr
                    lineIm[a] += ti
                }
                s += size
            }
            size <<= 1
        }
        let k: Float = inverse ? 1 / Float(n) : 1
        for i in 0..<n {
            re[from + i * step] = lineRe[i] * k
            im[from + i * step] = lineIm[i] * k
        }
    }
    
    @inline(__always)
    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { max(lo, min(hi, v)) }
}
