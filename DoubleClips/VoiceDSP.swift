import Foundation
import Accelerate

// MARK: - Voiceover clean-up DSP (port of Desktop / Android voiceover/*.java)
//
// Line-by-line port of `Fft`, `EchoCanceller`, `VoiceEnhancer` and `WavFiles` from the Desktop app (the Android app
// carries the same Java files unchanged). The Java code is the reference: keep the numbers identical, so a take cleaned on
// any platform sounds the same. The Java self-test (`VoiceDspSelfTest`) holds the expected results.
//
// The two switches:
//  - Echo reduction: the project's sound the microphone heard comes out (EchoCanceller, then its residue) together with
//    the steady background noise, lightly - the voice is kept as it is (`VoiceEnhancer.Options.echoCleanup()`).
//  - Enhance voice: the same job at a higher level, plus clicks, a gate, presence and an even level (`.enhance()`).

// MARK: FFT

/// In-place radix-2 complex FFT on split real / imaginary arrays (Fft.java).
final class VoiceFft {
    let n: Int
    private var cosT: [Double]
    private var sinT: [Double]
    private var rev: [Int]

    init(_ n: Int) {
        precondition(n >= 2 && (n & (n - 1)) == 0, "FFT size must be a power of two")
        self.n = n
        cosT = (0..<(n / 2)).map { cos(-2 * Double.pi * Double($0) / Double(n)) }
        sinT = (0..<(n / 2)).map { sin(-2 * Double.pi * Double($0) / Double(n)) }
        let bits = n.trailingZeroBitCount
        rev = (0..<n).map { i in
            var r = 0, v = i
            for _ in 0..<bits { r = (r << 1) | (v & 1); v >>= 1 }
            return r
        }
    }

    func forward(_ re: inout [Double], _ im: inout [Double]) { transform(&re, &im, inverse: false) }
    /// Unscaled inverse.
    func inverse(_ re: inout [Double], _ im: inout [Double]) { transform(&re, &im, inverse: true) }

    private func transform(_ reA: inout [Double], _ imA: inout [Double], inverse: Bool) {
        let n = self.n
        reA.withUnsafeMutableBufferPointer { re in
            imA.withUnsafeMutableBufferPointer { im in
                cosT.withUnsafeBufferPointer { cs in
                    sinT.withUnsafeBufferPointer { sn in
                        rev.withUnsafeBufferPointer { rv in
                            for i in 0..<n {
                                let j = rv[i]
                                if j > i {
                                    var t = re[i]; re[i] = re[j]; re[j] = t
                                    t = im[i]; im[i] = im[j]; im[j] = t
                                }
                            }
                            var len = 2
                            while len <= n {
                                let half = len >> 1
                                let step = n / len
                                var i = 0
                                while i < n {
                                    for k in 0..<half {
                                        let wr = cs[k * step]
                                        let wi = inverse ? -sn[k * step] : sn[k * step]
                                        let a = i + k, b = a + half
                                        let xr = re[b] * wr - im[b] * wi
                                        let xi = re[b] * wi + im[b] * wr
                                        re[b] = re[a] - xr
                                        im[b] = im[a] - xi
                                        re[a] += xr
                                        im[a] += xi
                                    }
                                    i += len
                                }
                                len <<= 1
                            }
                        }
                    }
                }
            }
        }
    }

    static func nextPow2(_ v: Int) -> Int {
        var p = 1
        while p < v { p <<= 1 }
        return p
    }
}

/// 0..1 progress callback (may be called from the processing thread).
typealias VoiceProgress = (Double) -> Void

private func report(_ p: VoiceProgress?, _ f: Double) {
    p?(max(0, min(1, f)))
}

// MARK: - Enhance voice / clean-up

enum VoiceEnhancer {

    struct Options {
        var highPass = true
        var highPassHz = 80.0
        var declick = true
        var denoise = true
        /// How much more noise to assume than measured (amplitude).
        var overSubtraction = 1.6
        /// The lowest gain a bin can get (0.08 = -22 dB).
        var spectralFloor = 0.08
        /// Share of the echo estimate (amplitude) treated as residual echo still in the take; 0 = ignore it.
        var echoSuppression = 0.6
        var gate = true
        var gateReductionDb = -14.0
        var presence = true
        var normalise = true
        var targetPeakDb = -3.0

        /// "Enhance voice": the full chain, strong.
        static func enhance() -> Options { Options() }

        /// "Echo reduction" on its own: residual echo and steady noise out, lightly; nothing else about the voice changes.
        static func echoCleanup() -> Options {
            var o = Options()
            o.declick = false
            o.overSubtraction = 1.0
            o.spectralFloor = 0.25
            o.echoSuppression = 0.35
            o.gate = false
            o.presence = false
            o.normalise = false
            return o
        }
    }

    /// `echoEstimate`: what EchoCanceller subtracted (same length and rate as `input`), or nil.
    static func process(_ input: [Float], rate: Int, options o: Options, echoEstimate: [Float]? = nil,
                        progress: VoiceProgress? = nil) -> [Float] {
        if input.isEmpty { return input }
        var x = input
        var echo: [Float]? = (echoEstimate != nil && echoEstimate!.count == x.count && o.echoSuppression > 0) ? echoEstimate : nil
        if o.highPass {
            highPass(&x, rate: rate, hz: o.highPassHz)
            if echo != nil { highPass(&echo!, rate: rate, hz: o.highPassHz) }
        }
        report(progress, 0.05)
        if o.declick { declick(&x, rate: rate) }
        report(progress, 0.10)
        if o.denoise {
            x = denoise(x, rate: rate, over: o.overSubtraction, floor: o.spectralFloor, echo: echo,
                        echoShare: o.echoSuppression) { p in report(progress, 0.10 + 0.80 * p) }
        }
        report(progress, 0.92)
        if o.gate { gate(&x, rate: rate, reductionDb: o.gateReductionDb) }
        if o.presence { peaking(&x, rate: rate, hz: 3500, q: 0.8, gainDb: 2.0) }
        report(progress, 0.96)
        if o.normalise { normalise(&x, targetPeakDb: o.targetPeakDb) }
        report(progress, 1.0)
        return x
    }

    // 1. high-pass: two cascaded Butterworth biquads (RBJ, Q = 0.7071)
    static func highPass(_ x: inout [Float], rate: Int, hz: Double) {
        if hz <= 0 || hz >= Double(rate) / 2 { return }
        let w0 = 2 * Double.pi * hz / Double(rate)
        let cosw = cos(w0)
        let alpha = sin(w0) / (2 * 0.70710678)
        let a0 = 1 + alpha
        let b0 = (1 + cosw) / 2 / a0, b1 = -(1 + cosw) / a0, b2 = b0
        let a1 = -2 * cosw / a0, a2 = (1 - alpha) / a0
        x.withUnsafeMutableBufferPointer { p in
            for _ in 0..<2 {
                var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
                for i in 0..<p.count {
                    let xi = Double(p[i])
                    let y = b0 * xi + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                    x2 = x1; x1 = xi; y2 = y1; y1 = y
                    p[i] = Float(y)
                }
            }
        }
    }

    // 2. de-click
    static func declick(_ x: inout [Float], rate: Int) {
        let n = x.count
        if n < 64 { return }
        let maxSpan = max(8, Int(Double(rate) * 0.002))
        let margin = max(2, rate / 4000)
        var ema = 0.0
        let k = 1.0 / (Double(rate) * 0.02)
        var bad = [Bool](repeating: false, count: n)
        for i in 2..<n {
            let e = abs(Double(x[i]) - 2.0 * Double(x[i - 1]) + Double(x[i - 2]))
            if e > 10 * ema + 0.03 { bad[i] = true } else { ema += (e - ema) * k }
        }
        var i = 0
        while i < n {
            if !bad[i] { i += 1; continue }
            let s = i
            while i < n && (bad[i] || (i + 1 < n && bad[i + 1])) { i += 1 }
            let e = i
            let a = max(0, s - margin), b = min(n - 1, e + margin)
            if b - a <= maxSpan && a > 0 && b < n - 1 {
                let ya = x[a - 1], yb = x[b + 1]
                let len = Float(b - a + 2)
                for j in a...b { x[j] = ya + (yb - ya) * Float(j - a + 1) / len }
            }
        }
    }

    // 3. noise + residual-echo reduction: STFT Wiener filter with decision-directed a priori SNR
    static func denoise(_ x: [Float], rate: Int, over: Double, floor: Double, echo: [Float]?, echoShare: Double,
                        progress: VoiceProgress?) -> [Float] {
        let n = x.count
        var N = VoiceFft.nextPow2(Int((Double(rate) * 0.023).rounded()))
        N = max(256, N)
        let H = N / 4
        if n < N * 4 { return x }

        let fft = VoiceFft(N)
        let win = (0..<N).map { sqrt(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(N))) }

        let frames = (n - N) / H + 1
        var energy = [Double](repeating: 0, count: frames)
        for f in 0..<frames {
            let s = f * H
            var e = 0.0
            var i = 0
            while i < N { let v = Double(x[s + i]) * win[i]; e += v * v; i += 2 }
            energy[f] = e
        }
        // Stable order like Java's object sort (ties keep the frame order).
        let order = (0..<frames).sorted { energy[$0] != energy[$1] ? energy[$0] < energy[$1] : $0 < $1 }
        var want = Int(ceil(0.5 * Double(rate) / Double(H)))
        want = max(8, min(want, max(8, frames / 5)))
        want = min(want, frames)

        let bins = N / 2 + 1
        var noise = [Double](repeating: 0, count: bins)
        var re = [Double](repeating: 0, count: N), im = [Double](repeating: 0, count: N)
        for q in 0..<want {
            let s = order[q] * H
            for i in 0..<N { re[i] = Double(x[s + i]) * win[i]; im[i] = 0 }
            fft.forward(&re, &im)
            for k in 0..<bins { noise[k] += re[k] * re[k] + im[k] * im[k] }
        }
        for k in 0..<bins { noise[k] /= Double(want) }
        var noisePow = [Double](repeating: 0, count: bins)
        for k in 0..<bins {
            var sum = 0.0, c = 0
            for d in -2...2 { let j = k + d; if j >= 0 && j < bins { sum += noise[j]; c += 1 } }
            noisePow[k] = over * over * sum / Double(c) + 1e-14
        }

        var out = [Float](repeating: 0, count: n)
        var norm = [Double](repeating: 0, count: n)
        var prevGain = [Double](repeating: 0, count: bins)
        var prevPow = [Double](repeating: 0, count: bins)
        var g = [Double](repeating: 0, count: bins)
        var er = [Double](repeating: 0, count: echo != nil ? N : 0)
        var ei = [Double](repeating: 0, count: echo != nil ? N : 0)
        let alpha = 0.98, xiMin = pow(10.0, -25.0 / 10.0)
        let share2 = echoShare * echoShare
        var first = true
        let start = -(N - H)
        let total = (n - start + H - 1) / H
        var done = 0
        var s = start
        while s < n {
            for i in 0..<N {
                let idx = s + i
                re[i] = (idx >= 0 && idx < n) ? Double(x[idx]) * win[i] : 0
                im[i] = 0
            }
            fft.forward(&re, &im)
            if let echo {
                for i in 0..<N {
                    let idx = s + i
                    er[i] = (idx >= 0 && idx < n) ? Double(echo[idx]) * win[i] : 0
                    ei[i] = 0
                }
                fft.forward(&er, &ei)
            }
            for k in 0..<bins {
                let pw = re[k] * re[k] + im[k] * im[k]
                var lambda = noisePow[k]
                if echo != nil { lambda += share2 * (er[k] * er[k] + ei[k] * ei[k]) }
                let gamma = pw / lambda
                var xi = first ? max(gamma - 1, 0)
                    : alpha * prevGain[k] * prevGain[k] * prevPow[k] / lambda + (1 - alpha) * max(gamma - 1, 0)
                xi = max(xi, xiMin)
                let gain = xi / (1 + xi)
                prevGain[k] = gain
                prevPow[k] = pw
                g[k] = max(floor, gain)
            }
            first = false
            for k in 0..<bins {
                let a = g[max(0, k - 1)], b = g[k], c = g[min(bins - 1, k + 1)]
                let t = max(floor, 0.25 * a + 0.5 * b + 0.25 * c)
                re[k] *= t
                im[k] *= t
                if k > 0 && k < N / 2 { re[N - k] = re[k]; im[N - k] = -im[k] }
            }
            fft.inverse(&re, &im)
            for i in 0..<N {
                let idx = s + i
                if idx < 0 || idx >= n { continue }
                out[idx] += Float(re[i] / Double(N) * win[i])
                norm[idx] += win[i] * win[i]
            }
            done += 1
            if let progress, (done & 255) == 0 { progress(Double(done) / Double(total)) }
            s += H
        }
        for i in 0..<n where norm[i] > 1e-6 { out[i] /= Float(norm[i]) }
        return out
    }

    // presence: RBJ peaking EQ
    static func peaking(_ x: inout [Float], rate: Int, hz: Double, q: Double, gainDb: Double) {
        if hz <= 0 || hz >= Double(rate) / 2 { return }
        let A = pow(10.0, gainDb / 40)
        let w0 = 2 * Double.pi * hz / Double(rate)
        let alpha = sin(w0) / (2 * q)
        let cosw = cos(w0)
        let a0 = 1 + alpha / A
        let b0 = (1 + alpha * A) / a0, b1 = -2 * cosw / a0, b2 = (1 - alpha * A) / a0
        let a1 = -2 * cosw / a0, a2 = (1 - alpha / A) / a0
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        x.withUnsafeMutableBufferPointer { p in
            for i in 0..<p.count {
                let xi = Double(p[i])
                let y = b0 * xi + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                x2 = x1; x1 = xi; y2 = y1; y1 = y
                p[i] = Float(y)
            }
        }
    }

    // 4. gate
    static func gate(_ x: inout [Float], rate: Int, reductionDb: Double) {
        let block = max(1, rate / 100)
        let blocks = x.count / block
        if blocks < 20 { return }
        var rmsB = [Double](repeating: 0, count: blocks)
        for b in 0..<blocks {
            var e = 0.0
            for i in 0..<block { let v = Double(x[b * block + i]); e += v * v }
            rmsB[b] = sqrt(e / Double(block))
        }
        let sorted = rmsB.sorted()
        let floorRms = sorted[max(0, blocks / 10)]
        let threshold = max(floorRms * 3, 0.0015)
        let closed = pow(10.0, reductionDb / 20)
        let holdBlocks = 15
        var hold = 0
        var gain = 1.0
        let attack = 1 - exp(-1.0 / (Double(rate) * 0.005))
        let release = 1 - exp(-1.0 / (Double(rate) * 0.08))
        for b in 0..<blocks {
            if rmsB[b] >= threshold { hold = holdBlocks } else if hold > 0 { hold -= 1 }
            let target = hold > 0 ? 1.0 : closed
            for i in 0..<block {
                gain += (target - gain) * (target > gain ? attack : release)
                x[b * block + i] *= Float(gain)
            }
        }
        if blocks * block < x.count {
            for i in (blocks * block)..<x.count { x[i] *= Float(gain) }
        }
    }

    // 5. normalise
    static func normalise(_ x: inout [Float], targetPeakDb: Double) {
        var hist = [Int](repeating: 0, count: 4097)
        for v in x { hist[min(4096, Int(abs(v) * 4096))] += 1 }
        let keep = Int(Double(x.count) * 0.9995)
        var seen = 0
        var bin = 0
        while bin <= 4096 { seen += hist[bin]; if seen >= keep { break }; bin += 1 }
        let peak = max(1e-9, Double(bin + 1) / 4096.0)
        if peak < 1e-4 { return }
        let gain = min(pow(10.0, 24.0 / 20), pow(10.0, targetPeakDb / 20) / peak)
        for i in 0..<x.count { x[i] = softLimit(Float(Double(x[i]) * gain)) }
    }

    static func softLimit(_ v: Float) -> Float {
        let a = abs(v)
        if a <= 0.9 { return v }
        let y = 0.9 + 0.1 * Float(tanh(Double((a - 0.9) / 0.1)))
        return v < 0 ? -y : y
    }

    static func rms(_ x: [Float], _ from: Int, _ to: Int) -> Double {
        var e = 0.0
        var c = 0
        let lo = max(0, from), hi = min(x.count, to)
        if lo < hi { for i in lo..<hi { e += Double(x[i]) * Double(x[i]); c += 1 } }
        return c == 0 ? 0 : sqrt(e / Double(c))
    }
}

// MARK: - Echo reduction

enum EchoCanceller {

    struct Result {
        var output: [Float]
        var delaySeconds = 0.0
        var correlation = 0.0
        var applied = false
        var reductionDb = 0.0
        /// What was subtracted (full rate), or nil when nothing was applied: VoiceEnhancer removes its residue.
        var echoEstimate: [Float]? = nil
    }

    private static let targetRate = 11025
    private static let maxDelayS = 0.6
    private static let tailS = 0.16

    static func cancel(mic: [Float], reference: [Float], rate: Int, progress: VoiceProgress? = nil) -> Result {
        var r = Result(output: mic)
        if mic.count < rate / 2 { return r }
        let n = mic.count
        var ref = reference
        if ref.count != n {
            if ref.count > n { ref = Array(ref[0..<n]) } else { ref += [Float](repeating: 0, count: n - ref.count) }
        }

        let d = max(1, Int((Float(rate) / Float(targetRate)).rounded()))
        let sr = rate / d
        let m = decimate(mic, d)
        let x = decimate(ref, d)
        let len = min(m.count, x.count)

        if VoiceEnhancer.rms(x, 0, len) < 1e-4 { return r }

        let maxLag = Int(maxDelayS * Double(sr))
        let probe = min(len, 30 * sr)
        let best = xcorrPeak(m, x, count: probe, maxLag: maxLag)
        let lag = Int(best.lag)
        r.correlation = best.corr
        r.delaySeconds = Double(lag) / Double(sr)
        let echoGain = best.gain
        report(progress, 0.15)
        if r.correlation < 0.03 { return r }

        let taps = max(64, Int(tailS * Double(sr)))
        var w = [Float](repeating: 0, count: taps)
        let warm = min(len, 5 * sr)
        var none: [Float]? = nil
        nlms(m, x, lag: lag, echoGain: echoGain, w: &w, from: 0, to: warm, est: &none, progress: nil)
        report(progress, 0.35)
        var est: [Float]? = [Float](repeating: 0, count: len)
        nlms(m, x, lag: lag, echoGain: echoGain, w: &w, from: 0, to: len, est: &est) { p in report(progress, 0.35 + 0.6 * p) }
        let e = est!

        var out = mic
        var full = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let pos = Double(i) / Double(d)
            var k = Int(pos)
            if k >= len - 1 { k = len - 2; if k < 0 { break } }
            let f = pos - Double(k)
            full[i] = Float(Double(e[k]) * (1 - f) + Double(e[k + 1]) * f)
            out[i] -= full[i]
        }
        var before = 0.0, after = 0.0
        var i = 0
        while i + 1 < len {
            if abs(x[i]) >= 0.05 {
                before += Double(m[i]) * Double(m[i])
                let v = Double(m[i] - e[i])
                after += v * v
            }
            i += 4
        }
        r.reductionDb = before > 0 && after > 0 ? 10 * log10(before / after) : 0
        r.output = out
        r.echoEstimate = full
        r.applied = true
        report(progress, 1.0)
        return r
    }

    /// Low-pass (windowed sinc, 63 taps, cut at 0.45 of the new rate) then keep every d-th sample.
    static func decimate(_ input: [Float], _ d: Int) -> [Float] {
        if d <= 1 { return input }
        let taps = 63, half = taps / 2
        let fc = 0.45 / Double(d)
        var h = [Double](repeating: 0, count: taps)
        var sum = 0.0
        for i in 0..<taps {
            let k = i - half
            let s = k == 0 ? 2 * fc : sin(2 * Double.pi * fc * Double(k)) / (Double.pi * Double(k))
            let w = 0.54 - 0.46 * cos(2 * Double.pi * Double(i) / Double(taps - 1))
            h[i] = s * w
            sum += h[i]
        }
        for i in 0..<taps { h[i] /= sum }
        let outLen = input.count / d
        var out = [Float](repeating: 0, count: outLen)
        input.withUnsafeBufferPointer { inp in
            for o in 0..<outLen {
                let c = o * d
                var acc = 0.0
                for i in 0..<taps {
                    let idx = c + i - half
                    if idx >= 0 && idx < inp.count { acc += h[i] * Double(inp[idx]) }
                }
                out[o] = Float(acc)
            }
        }
        return out
    }

    /// (lag 0..maxLag where m[n] ~ x[n - lag] correlates most, normalised peak 0..1, echo gain).
    static func xcorrPeak(_ m: [Float], _ x: [Float], count: Int, maxLag: Int) -> (lag: Double, corr: Double, gain: Double) {
        let size = VoiceFft.nextPow2(count + maxLag + 1)
        let fft = VoiceFft(size)
        var ar = [Double](repeating: 0, count: size), ai = [Double](repeating: 0, count: size)
        var br = [Double](repeating: 0, count: size), bi = [Double](repeating: 0, count: size)
        var em = 0.0, ex = 0.0
        for i in 0..<count {
            ar[i] = Double(m[i])
            br[i] = Double(x[i])
            em += Double(m[i]) * Double(m[i])
            ex += Double(x[i]) * Double(x[i])
        }
        fft.forward(&ar, &ai)
        fft.forward(&br, &bi)
        for i in 0..<size {
            let re = ar[i] * br[i] + ai[i] * bi[i]
            let im = ai[i] * br[i] - ar[i] * bi[i]
            ar[i] = re
            ai[i] = im
        }
        fft.inverse(&ar, &ai)
        var bestV = 0.0
        var bestLag = 0
        for lag in 0...maxLag {
            let v = abs(ar[lag] / Double(size))
            if v > bestV { bestV = v; bestLag = lag }
        }
        let denom = sqrt(em * ex)
        let gain = ex > 0 ? bestV / ex : 0
        return (Double(bestLag), denom > 0 ? min(1, bestV / denom) : 0, gain)
    }

    /// One NLMS pass over [from, to) (weights stored newest-tap-last), with the Geigel double-talk freeze.
    private static func nlms(_ m: [Float], _ x: [Float], lag: Int, echoGain: Double, w wr: inout [Float],
                             from: Int, to: Int, est: inout [Float]?, progress: VoiceProgress?) {
        let taps = wr.count
        let pad = taps + lag
        let copy = min(x.count, to)
        var xp = [Float](repeating: 0, count: pad + copy)
        for i in 0..<copy { xp[pad + i] = x[i] }
        let mu = 0.3, eps = 1e-4
        let hang = max(8, targetRate / 100)
        var frozen = 0
        var power = 0.0
        var dq = [Int](repeating: 0, count: taps + 2)
        var head = 0, tail = 0
        let mask = dq.count
        let hasEst = est != nil
        var estOut = est ?? []
        xp.withUnsafeMutableBufferPointer { xpp in
            wr.withUnsafeMutableBufferPointer { wp in
                for i in from..<to {
                    let xi = i - lag
                    let base = xi + pad
                    let xn = xpp[base]
                    power += Double(xn) * Double(xn)
                    let oldv = xpp[base - taps]
                    power -= Double(oldv) * Double(oldv)
                    if power < 0 { power = 0 }

                    let ax = abs(xn)
                    while tail > head && abs(xpp[dq[(tail - 1) % mask] + pad]) <= ax { tail -= 1 }
                    dq[tail % mask] = xi
                    tail += 1
                    while tail > head && dq[head % mask] <= xi - taps { head += 1 }
                    let maxX = tail > head ? abs(xpp[dq[head % mask] + pad]) : 0

                    let st = base - taps + 1
                    var y: Float = 0
                    vDSP_dotpr(wp.baseAddress!, 1, xpp.baseAddress! + st, 1, &y, vDSP_Length(taps))
                    if hasEst { estOut[i] = y }
                    let e = Double(m[i]) - Double(y)

                    if maxX > 1e-4 && Double(abs(m[i])) > echoGain * Double(maxX) { frozen = hang }
                    if frozen > 0 {
                        frozen -= 1
                    } else if power > 1e-6 {
                        var g = Float(mu * e / (power + eps))
                        // w += g * x[st ..< st + taps]
                        vDSP_vsma(xpp.baseAddress! + st, 1, &g, wp.baseAddress!, 1, wp.baseAddress!, 1, vDSP_Length(taps))
                    }
                    if let progress, ((i - from) & 0x3FFF) == 0 { progress(Double(i - from) / Double(max(1, to - from))) }
                }
            }
        }
        if hasEst { est = estOut }
    }
}

// MARK: - WAV

enum WavFiles {

    /// 16-bit mono PCM WAV (the 44-byte header, like WavFiles.java).
    static func writeMono16(_ url: URL, samples: [Float], rate: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data(capacity: 44 + samples.count * 2)
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        let dataBytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1); u16(1)                              // PCM, mono
        u32(UInt32(rate)); u32(UInt32(rate * 2))    // rate, byte rate
        u16(2); u16(16)                             // block align, bits
        data.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            pcm[i] = Int16((max(-1, min(1, samples[i])) * 32767).rounded()).littleEndian
        }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url, options: .atomic)
    }

    /// Linear-interpolation resampler; when going down, a short moving average first keeps the worst aliasing out.
    static func resample(_ input: [Float], from: Int, to: Int) -> [Float] {
        if from == to || input.isEmpty { return input }
        var src = input
        if to < from {
            let w = max(1, Int((Float(from) / Float(to)).rounded()))
            if w > 1 {
                var acc = 0.0
                for i in 0..<input.count {
                    acc += Double(input[i])
                    if i >= w { acc -= Double(input[i - w]) }
                    src[i] = Float(acc / Double(min(w, i + 1)))
                }
            }
        }
        let outLen = Int(Int64(input.count) * Int64(to) / Int64(from))
        var out = [Float](repeating: 0, count: outLen)
        let step = Double(from) / Double(to)
        for i in 0..<outLen {
            let pos = Double(i) * step
            let k = Int(pos)
            let f = Float(pos - Double(k))
            let a = src[min(k, src.count - 1)], b = src[min(k + 1, src.count - 1)]
            out[i] = a + (b - a) * f
        }
        return out
    }
}
