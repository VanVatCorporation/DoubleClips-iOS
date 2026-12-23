import CoreImage

/// Draws a clip's colour grading (`ColorGrade.Look`) on its own picture: the same steps as GradeGl.java's shader on Android and desktop.
nonisolated enum GradeFx {

    /// - aspect: width / height of the clip as drawn; zoom: the clip's own crop zoom (sharpen and clarity reach that much further).
    static func apply(_ look: ColorGrade.Look?, to image: CIImage, aspect: CGFloat, zoom: CGFloat = 1) -> CIImage {
        let e = image.extent
        guard let look, let before, let after, e.width > 1, e.height > 1, !e.isInfinite, aspect > 0 else { return image }
        // Core Image works in linear light; the settings are made for sRGB-coded colours, as on Android and desktop.
        let coded = image.applyingFilter("CILinearToSRGBToneCurve")
        var graded = coded
        if look.sharpen > 0 || look.clarity > 0 {
            let reach = CGVector(dx: e.width / aspect * zoom, dy: e.height * zoom)
            let pad = max(reach.dx, reach.dy) / 28 + 3
            guard let made = before.apply(extent: e, roiCallback: { _, r in r.insetBy(dx: -pad, dy: -pad) }, arguments: [
                coded.clampedToExtent(), CIVector(x: reach.dx, y: reach.dy), CIVector(x: CGFloat(look.sharpen), y: CGFloat(look.clarity)),
            ]) else { return image }
            graded = made
        }
        if let table = look.table {
            graded = graded.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": ColorGrade.baked, "inputCubeData": table])
        }
        let m = look.mask
        func f(_ v: Float?) -> CGFloat { CGFloat(v ?? 0) }
        guard let out = after.apply(extent: e, roiCallback: { _, r in r }, arguments: [
            graded, coded, CIVector(x: e.minX, y: e.minY, z: e.width, w: e.height),
            CIVector(x: aspect, y: CGFloat(look.seed), z: CGFloat(look.particles), w: CGFloat(look.vignette)),
            CIVector(x: f(m?.x), y: f(m?.y), z: f(m?.w), w: f(m?.h)),
            CIVector(x: CGFloat(m?.kind ?? 0), y: f(m?.rotation) * .pi / 180, z: f(m?.feather) / 100, w: m?.invert == true ? 1 : 0),
        ]) else { return image }
        return out.applyingFilter("CISRGBToneCurveToLinear")
    }

    private static let before = CIKernel(source: """
    float grLuma(sampler src, vec2 p) {
        vec4 c = sample(src, samplerTransform(src, p));
        return c.a > 0.0 ? dot(c.rgb / c.a, vec3(0.299, 0.587, 0.114)) : 0.0;
    }
    kernel vec4 gradeBefore(sampler src, vec2 reach, vec2 amount) {
        vec2 p = destCoord();
        vec4 px = sample(src, samplerTransform(src, p));
        if (px.a <= 0.0) return px;
        vec3 c = px.rgb / px.a;
        float y = dot(c, vec3(0.299, 0.587, 0.114));
        if (amount.x > 0.0) {
            vec2 s = reach / 900.0;
            float near = 0.25 * (grLuma(src, p + vec2(s.x, 0.0)) + grLuma(src, p - vec2(s.x, 0.0)) + grLuma(src, p + vec2(0.0, s.y)) + grLuma(src, p - vec2(0.0, s.y)));
            c += (y - near) * amount.x * 2.5;
        }
        if (amount.y > 0.0) {
            float sum = 0.0;
            for (int i = 0; i < 12; i++) {
                float a = float(i) * 2.39996;
                float far = sqrt((float(i) + 0.5) / 12.0) / 28.0;
                sum += grLuma(src, p + vec2(cos(a), 0.0 - sin(a)) * far * reach);
            }
            c += clamp(y - sum / 12.0, -0.25, 0.25) * amount.y * 0.9;
        }
        return vec4(c * px.a, px.a);
    }
    """)

    private static let after = CIKernel(source: """
    float grCover(vec2 frame, float aspect, vec4 box, vec4 shape) {
        if (shape.x < 0.5) return 1.0;
        vec2 p = (frame - box.xy) * vec2(aspect, 1.0);
        float s = sin(shape.y);
        float k = cos(shape.y);
        p = vec2(p.x * k + p.y * s, p.y * k - p.x * s);
        vec2 arm = max(box.zw * vec2(aspect, 1.0) * 0.5, vec2(0.001));
        vec2 q = abs(p) - arm;
        float d = shape.x < 1.5 ? p.y : (shape.x < 2.5 ? q.y : (shape.x < 3.5 ? (length(p / arm) - 1.0) * min(arm.x, arm.y) : max(q.x, q.y)));
        float soft = shape.z * 0.3 + 0.002;
        float cover = 1.0 - smoothstep(0.0 - soft, soft, d);
        return shape.w > 0.5 ? 1.0 - cover : cover;
    }
    kernel vec4 gradeAfter(sampler graded, sampler own, vec4 frameBox, vec4 fx, vec4 box, vec4 shape) {
        vec2 p = destCoord();
        vec4 px = sample(own, samplerTransform(own, p));
        if (px.a <= 0.0) return px;
        vec4 g = sample(graded, samplerTransform(graded, p));
        vec3 was = px.rgb / px.a;
        vec3 c = g.a > 0.0 ? g.rgb / g.a : was;
        vec2 frame = vec2((p.x - frameBox.x) / frameBox.z, 1.0 - (p.y - frameBox.y) / frameBox.w);
        if (fx.w != 0.0) {
            vec2 q = frame * 2.0 - 1.0;
            float edge = smoothstep(0.15, 1.0, dot(q, q) * 0.5) * abs(fx.w);
            c = fx.w > 0.0 ? c * (1.0 - 0.85 * edge) : mix(c, vec3(1.0), 0.75 * edge);
        }
        if (fx.z > 0.0) {
            vec2 cell = floor(frame * vec2(fx.x, 1.0) * 540.0);
            vec3 h = fract(vec3(cell.x, cell.y, cell.x) * 0.1031 + fx.y * 0.0137);
            h += dot(h, vec3(h.y, h.z, h.x) + 33.33);
            c += (fract((h.x + h.y) * h.z) - 0.5) * 0.3 * fx.z;
        }
        return vec4(mix(was, clamp(c, 0.0, 1.0), grCover(frame, fx.x, box, shape)) * px.a, px.a);
    }
    """)
}
