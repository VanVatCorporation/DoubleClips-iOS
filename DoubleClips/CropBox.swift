import CoreGraphics
import Foundation

/// The crop box of a clip: a rectangle, possibly turned, on the clip's own picture. It is what the crop window drags and what the
/// renderers show. A clip stores it as five numbers: zoom, ratio, rotation and the pan on each axis. With ratio 1 the box has the
/// shape of the clip's frame; any other shape is shown whole and undistorted in the middle of the frame, with nothing beside it.
/// The box never leaves the picture: one that is too large once turned is shrunk until it fits.
/// The Swift twin of Desktop / Android `CropBox.java`. All lengths are in the units of `pw, ph`, y down.
struct CropBox {
    static let maxZoom = 8.0
    /// Turning stops at every quarter turn, this close to it (the preview's handles do the same).
    private static let turnStep = 90.0, turnReach = 3.0

    /// The picture's size, and how many times larger than the frame it is on each side (FrameFill).
    let pw: Double, ph: Double, fillX: Double, fillY: Double
    /// The box: middle, size, and degrees clockwise.
    private(set) var cx = 0.0, cy = 0.0, w = 0.0, h = 0.0, rot = 0.0
    /// The line of the picture the last drag snapped to (nil = none).
    private(set) var guideX: Double?, guideY: Double?

    // MARK: The clip's numbers <-> the box

    init(pw: Double, ph: Double, fillX: Double, fillY: Double, zoom: Double, ratio: Double, rot: Double, panX: Double, panY: Double) {
        self.pw = max(1e-6, pw)
        self.ph = max(1e-6, ph)
        self.fillX = fillX
        self.fillY = fillY
        let r = ratio > 0 ? ratio : 1
        var z = zoom > 0 ? max(0.02, min(zoom, 20)) : 1
        if r == 1 && rot == 0 && z < 1.0001 { z = 1 }
        w = self.pw / (z * fillX)                  // too large (a turned box may be longer than the picture is wide): fit() sees to it
        h = self.ph / (z * r * fillY)
        self.rot = rot
        fit()
        cx = self.pw * (0.5 + Self.clamp(panX, -1, 1) * roomX)
        cy = self.ph * (0.5 + Self.clamp(panY, -1, 1) * roomY)
    }

    var zoom: Double { pw / (w * fillX) }
    var ratio: Double {
        let r = ph / (h * fillY) / zoom
        return abs(r - 1) < 0.0005 ? 1 : r
    }
    var panX: Double { roomX < 1e-5 ? 0 : Self.clamp((cx / pw - 0.5) / roomX, -1, 1) }
    var panY: Double { roomY < 1e-5 ? 0 : Self.clamp((cy / ph - 0.5) / roomY, -1, 1) }
    /// How far the box can move to either side of the middle (a share of the picture).
    var roomX: Double { max(0, 0.5 - reachX / pw) }
    var roomY: Double { max(0, 0.5 - reachY / ph) }

    /// What of the picture shows. A point p of the frame (0...1, y down) shows the picture's
    /// 0.5 + shift + (m0 x + m1 y, m2 x + m3 y) with (x, y) = p - 0.5, and nothing where |x| > fitX / 2 or |y| > fitY / 2.
    struct Window {
        let m0, m1, m2, m3, shiftX, shiftY, fitX, fitY: Double

        /// The point of the picture shown at a point of the frame; nil beside a free shape, where nothing shows.
        func picture(at p: CGPoint) -> CGPoint? {
            let x = Double(p.x) - 0.5, y = Double(p.y) - 0.5
            guard abs(x) <= fitX / 2 + 1e-9, abs(y) <= fitY / 2 + 1e-9 else { return nil }
            return CGPoint(x: 0.5 + shiftX + m0 * x + m1 * y, y: 0.5 + shiftY + m2 * x + m3 * y)
        }

        /// The way back, picture -> frame: (a u + b v + e, c u + d v + g).
        var inverse: (a: Double, b: Double, e: Double, c: Double, d: Double, g: Double) {
            let det = m0 * m3 - m1 * m2, a = m3 / det, b = -m1 / det, c = -m2 / det, d = m0 / det
            return (a, b, 0.5 - a * (0.5 + shiftX) - b * (0.5 + shiftY), c, d, 0.5 - c * (0.5 + shiftX) - d * (0.5 + shiftY))
        }
    }

    var window: Window {
        let frame = pw / ph * fillY / fillX, shape = w / h
        var fx = 1.0, fy = 1.0
        if shape > frame * 1.0005 { fy = frame / shape } else if shape < frame / 1.0005 { fx = shape / frame }
        let (c, s) = axes
        return Window(m0: c * w / (fx * pw), m1: -s * h / (fy * pw), m2: s * w / (fx * ph), m3: c * h / (fy * ph),
                      shiftX: cx / pw - 0.5, shiftY: cy / ph - 0.5, fitX: fx, fitY: fy)
    }

    // MARK: Geometry

    private var axes: (c: Double, s: Double) { let a = rot * .pi / 180; return (cos(a), sin(a)) }
    /// Half the width / height of the upright rectangle around the turned box.
    private var reachX: Double { let (c, s) = axes; return (abs(c) * w + abs(s) * h) / 2 }
    private var reachY: Double { let (c, s) = axes; return (abs(s) * w + abs(c) * h) / 2 }

    /// A point of the box on the picture: (-1, -1) its top left corner, (0, -1) the middle of its top side, (1, 1) bottom right...
    func point(_ hx: Double, _ hy: Double) -> CGPoint {
        let (c, s) = axes, x = hx * w / 2, y = hy * h / 2
        return CGPoint(x: cx + x * c - y * s, y: cy + x * s + y * c)
    }

    func contains(_ x: Double, _ y: Double) -> Bool {
        let (c, s) = axes, dx = x - cx, dy = y - cy
        return abs(dx * c + dy * s) <= w / 2 && abs(dy * c - dx * s) <= h / 2
    }

    private var inside: Bool {
        let e = 1e-7 * (pw + ph), x = reachX, y = reachY
        return cx - x >= -e && cx + x <= pw + e && cy - y >= -e && cy + y <= ph + e
    }

    private mutating func fit() {
        let k = max(1, 2 * reachX / pw, 2 * reachY / ph)
        w /= k
        h /= k
    }

    private mutating func bringInside() {
        let x = min(reachX, pw / 2), y = min(reachY, ph / 2)
        cx = Self.clamp(cx, x, pw - x)
        cy = Self.clamp(cy, y, ph - y)
    }

    private var minW: Double { pw / fillX / Self.maxZoom }
    private var minH: Double { ph / fillY / Self.maxZoom }

    private var unguided: CropBox { var b = self; b.guideX = nil; b.guideY = nil; return b }

    // MARK: Drags: each gives a new box from the one at the press. snap = how near a line catches, 0 = no snapping

    /// The box moved by (dx, dy): its sides and middle catch the picture's sides and middle.
    func moved(_ dx: Double, _ dy: Double, snap: Double) -> CropBox {
        var b = unguided
        b.cx += dx
        b.cy += dy
        b.bringInside()
        if snap > 0 {
            let x = Self.nearest(b.cx, b.reachX, pw, snap), y = Self.nearest(b.cy, b.reachY, ph, snap)
            if let x { b.cx += x.shift; b.guideX = x.line }
            if let y { b.cy += y.shift; b.guideY = y.line }
            b.bringInside()
        }
        return b
    }

    /// The shift that puts one side or the middle on one of the lines 0, size / 2, size; nil when none is near.
    private static func nearest(_ middle: Double, _ reach: Double, _ size: Double, _ snap: Double) -> (shift: Double, line: Double)? {
        var best: (shift: Double, line: Double)?
        for line in [size / 2, 0, size] {
            for at in [middle, middle - reach, middle + reach] {
                let shift = line - at
                if abs(shift) <= snap, best == nil || abs(shift) < abs(best!.shift) - 1e-9 { best = (shift, line) }
            }
        }
        return best
    }

    /// A corner (`hx, hy` both -1 or 1) or a side (one of them 0) dragged to (x, y); the opposite one stays where it is.
    /// `keep`: the box keeps its shape.
    func resized(_ hx: Int, _ hy: Int, to x: Double, _ y: Double, keep: Bool, snap: Double) -> CropBox {
        var b = unguided
        var x = x, y = y
        let (c, s) = axes, hxd = Double(hx), hyd = Double(hy)
        let anchor = point(-hxd, -hyd), grabbed = point(hxd, hyd), ax = Double(anchor.x), ay = Double(anchor.y)
        let vx = Double(grabbed.x) - ax, vy = Double(grabbed.y) - ay
        if keep || hx == 0 || hy == 0 {
            // Along the line from the opposite handle through this one: f = 1 is where it was.
            let length = hypot(vx, vy), wanted = ((x - ax) * vx + (y - ay) * vy) / (length * length)
            let least = min(1, keep ? max(minW / w, minH / h) : hx != 0 ? minW / w : minH / h)
            var f = max(least, wanted)
            var lineX: Double?, lineY: Double?
            if snap > 0 {
                var best = snap
                for i in 0..<6 {
                    let across = i < 3
                    let line = (across ? pw : ph) * Double(i % 3) / 2, from = across ? ax : ay, v = across ? vx : vy
                    if abs(v) < 0.2 * length { continue }
                    let g = (line - from) / v, off = abs(g - wanted) * length
                    if g < least || off > best { continue }
                    best = off
                    f = g
                    lineX = across ? line : nil
                    lineY = across ? nil : line
                }
            }
            func stretch(_ f: Double) {
                b.place(ax, ay, hxd, hyd, keep || hx != 0 ? w * f : w, keep || hy != 0 ? h * f : h, c, s)
            }
            stretch(f)
            if b.inside {
                b.guideX = lineX
                b.guideY = lineY
                return b
            }
            var lo = least, hi = f
            for _ in 0..<40 {
                let mid = (lo + hi) / 2
                stretch(mid)
                if b.inside { lo = mid } else { hi = mid }
            }
            stretch(lo)
            return b
        }
        if snap > 0, abs(rot / 90 - (rot / 90).rounded()) < 1e-4 {        // the corner itself on a line, each way on its own
            for i in 0..<3 {
                let lineX = pw * Double(i) / 2, lineY = ph * Double(i) / 2
                if b.guideX == nil, abs(x - lineX) <= snap { x = lineX; b.guideX = lineX }
                if b.guideY == nil, abs(y - lineY) <= snap { y = lineY; b.guideY = lineY }
            }
        }
        let dx = x - ax, dy = y - ay
        let wantW = max(min(w, minW), hxd * (dx * c + dy * s)), wantH = max(min(h, minH), hyd * (dy * c - dx * s))
        var okW = min(w, wantW), okH = min(h, wantH)                      // inside for certain: a part of the box at the press
        /// The largest size up to `want` with which the box is still inside the picture.
        func grow(from ok: Double, to want: Double, _ size: (Double) -> (Double, Double)) -> Double {
            var lo = ok, hi = want
            for i in 0..<41 {
                let at = i == 0 ? hi : (lo + hi) / 2, box = size(at)
                b.place(ax, ay, hxd, hyd, box.0, box.1, c, s)
                if b.inside { lo = at; if i == 0 { return lo } } else { hi = at }
            }
            return lo
        }
        okW = grow(from: okW, to: wantW) { ($0, okH) }
        okH = grow(from: okH, to: wantH) { (okW, $0) }
        b.place(ax, ay, hxd, hyd, okW, okH, c, s)
        return b
    }

    private mutating func place(_ ax: Double, _ ay: Double, _ hx: Double, _ hy: Double, _ width: Double, _ height: Double, _ c: Double, _ s: Double) {
        w = width
        h = height
        let x = hx * w / 2, y = hy * h / 2
        cx = ax + x * c - y * s
        cy = ay + x * s + y * c
    }

    /// The box turned to `degrees`; it gets smaller where it would not fit.
    func turned(_ degrees: Double, snap: Bool) -> CropBox {
        var b = unguided
        var d = degrees - 360 * (degrees / 360).rounded(.toNearestOrEven)
        let near = (d / Self.turnStep).rounded(.toNearestOrEven) * Self.turnStep
        if snap, abs(d - near) <= Self.turnReach { d = near }
        b.rot = d == -180 ? 180 : d
        b.fit()
        b.bringInside()
        return b
    }

    /// The box `f` times as large around its middle.
    func scaled(_ f: Double) -> CropBox {
        var b = unguided
        let k = max(f, min(1, max(minW / w, minH / h)))
        b.w = w * k
        b.h = h * k
        b.fit()
        b.bringInside()
        return b
    }

    /// The box at another zoom, with its shape, turn and pan.
    func zoomed(_ zoom: Double) -> CropBox { scaled(self.zoom / max(0.05, min(Self.maxZoom, zoom))).panned(panX, panY) }

    /// The box with its middle at a pan (-1...1 on each axis).
    func panned(_ panX: Double, _ panY: Double) -> CropBox {
        var b = unguided
        b.cx = pw * (0.5 + Self.clamp(panX, -1, 1) * roomX)
        b.cy = ph * (0.5 + Self.clamp(panY, -1, 1) * roomY)
        return b
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { max(lo, min(hi, v)) }
}
