import CoreImage

// MARK: - Perspective: the four corners of a clip's picture, pulled
//
// Port of Perspective.java. The corners are 8 numbers, x and y of TL, TR, BR, BL, as fractions of the clip's box and counted from where
// the corner is without perspective (all 0 = none). The box is then scaled, turned and placed as always. The picture is drawn with a real
// perspective (a homography), as on the other platforms.

enum Perspective {
    
    typealias Corners = [CGFloat]
    
    private static let u: [CGFloat] = [0, 1, 1, 0], v: [CGFloat] = [0, 0, 1, 1]
    
    static func isFlat(_ c: Corners) -> Bool { c.allSatisfy { abs($0) <= 1e-5 } }
    
    /// A box's corners on the canvas (TL, TR, BR, BL) with this perspective.
    static func bend(_ box: [CGPoint], _ c: Corners) -> [CGPoint] {
        guard box.count == 4, c.count == 8, !isFlat(c) else { return box }
        let e = CGPoint(x: box[1].x - box[0].x, y: box[1].y - box[0].y), f = CGPoint(x: box[3].x - box[0].x, y: box[3].y - box[0].y)
        return (0..<4).map { i in
            CGPoint(x: box[i].x + c[i * 2] * e.x + c[i * 2 + 1] * f.x, y: box[i].y + c[i * 2] * e.y + c[i * 2 + 1] * f.y)
        }
    }
    
    /// A step in canvas pixels as fractions of the box `box` (its corners WITHOUT perspective), or nil for a box without area.
    static func boxStep(_ box: [CGPoint], _ d: CGSize) -> CGPoint? {
        let e = CGPoint(x: box[1].x - box[0].x, y: box[1].y - box[0].y), f = CGPoint(x: box[3].x - box[0].x, y: box[3].y - box[0].y)
        let det = e.x * f.y - e.y * f.x
        guard abs(det) > 1e-6 else { return nil }
        return CGPoint(x: (d.width * f.y - d.height * f.x) / det, y: (e.x * d.height - e.y * d.width) / det)
    }
    
    /// True while the four corners still make a picture that can be drawn: convex, not turned over, no corner folded onto a side.
    static func drawable(_ c: Corners) -> Bool {
        for i in 0..<4 {
            let j = (i + 1) % 4, k = (i + 2) % 4
            let ax = u[j] + c[j * 2] - u[i] - c[i * 2], ay = v[j] + c[j * 2 + 1] - v[i] - c[i * 2 + 1]
            let bx = u[k] + c[k * 2] - u[j] - c[j * 2], by = v[k] + c[k * 2 + 1] - v[j] - c[j * 2 + 1]
            if ax * by - ay * bx < 0.02 { return false }
        }
        return true
    }
    
    /// Takes the box (0...1, 0...1) to four points TL, TR, BR, BL.
    struct Map {
        var a, b, c, d, e, f, g, h: CGFloat
        
        init?(_ q: [CGPoint]) {
            guard q.count == 4 else { return nil }
            let dx1 = q[1].x - q[2].x, dx2 = q[3].x - q[2].x, sx = q[0].x - q[1].x + q[2].x - q[3].x
            let dy1 = q[1].y - q[2].y, dy2 = q[3].y - q[2].y, sy = q[0].y - q[1].y + q[2].y - q[3].y
            let den = dx1 * dy2 - dy1 * dx2
            guard abs(den) > 1e-9 else { return nil }
            g = (sx * dy2 - sy * dx2) / den
            h = (dx1 * sy - dy1 * sx) / den
            a = q[1].x - q[0].x + g * q[1].x; b = q[3].x - q[0].x + h * q[3].x; c = q[0].x
            d = q[1].y - q[0].y + g * q[1].y; e = q[3].y - q[0].y + h * q[3].y; f = q[0].y
        }
        
        /// nil for a point on or behind the horizon.
        func point(_ u: CGFloat, _ v: CGFloat) -> CGPoint? {
            let w = g * u + h * v + 1
            return w > 0.02 ? CGPoint(x: (a * u + b * v + c) / w, y: (d * u + e * v + f) / w) : nil
        }
        
        /// The point of the box that is drawn at `p`.
        func back(_ p: CGPoint) -> CGPoint? {
            let m11 = a - g * p.x, m12 = b - h * p.x, m21 = d - g * p.y, m22 = e - h * p.y
            let det = m11 * m22 - m12 * m21
            guard abs(det) > 1e-9 else { return nil }
            let x = p.x - c, y = p.y - f
            return CGPoint(x: (x * m22 - y * m12) / det, y: (m11 * y - m21 * x) / det)
        }
    }
    
    /// Draws `image` as `transform` would (Core Image space, y up), through the perspective of the box whose corners on the canvas (y down)
    /// are `box`. The image may be only a part of that box (a letter of a text). nil when it lies behind the horizon.
    static func draw(_ image: CIImage, _ transform: CGAffineTransform, box: [CGPoint], corners: Corners, canvasHeight: CGFloat) -> CIImage? {
        let r = image.extent
        guard !isFlat(corners), !r.isInfinite, r.width > 0, r.height > 0 else { return image.transformed(by: transform) }
        let e = CGPoint(x: box[1].x - box[0].x, y: box[1].y - box[0].y), f = CGPoint(x: box[3].x - box[0].x, y: box[3].y - box[0].y)
        let det = e.x * f.y - e.y * f.x
        guard abs(det) > 1e-6, let map = Map(bend(box, corners)) else { return image.transformed(by: transform) }
        var to: [CIVector] = []
        for p in [CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.minY)] {
            let q = p.applying(transform)
            let x = q.x - box[0].x, y = canvasHeight - q.y - box[0].y
            guard let at = map.point((x * f.y - y * f.x) / det, (e.x * y - e.y * x) / det) else { return nil }
            to.append(CIVector(x: at.x, y: canvasHeight - at.y))
        }
        return image.applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": to[0], "inputTopRight": to[1], "inputBottomRight": to[2], "inputBottomLeft": to[3]
        ])
    }
}

extension EditingView.VideoProperties {
    var perspective: Perspective.Corners {
        get { EditingView.VideoProperties.ValueType.perspective.map { CGFloat(value($0)) } }
        set { for (i, type) in EditingView.VideoProperties.ValueType.perspective.enumerated() { setValue(newValue.count == 8 ? Float(newValue[i]) : 0, type) } }
    }
}
