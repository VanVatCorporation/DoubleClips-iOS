import CoreImage

// MARK: - The "shape" stage: reveals, 3D turn, twirl, wave, slices, split, light sweep, RGB split, grain...
//
// The same maths as Android's / desktop's ShapeFx.GLSL, as one Core Image kernel; keep the three in step. It runs on the clip's picture
// in canvas space, after edge slide / squeeze / motion blur / pixelate and before the Gaussian blur. y points up, as in the GLSL.
// The parameters are the same 16 vectors ShapeFx.pack builds there.

enum ShapeFx {
    
    static func isActive(_ f: ClipAnimationFrame) -> Bool {
        if f.isNeutral { return false }
        return ClipAnimation.Channel.shapeAmounts.contains { abs(Double(f.value($0)) - $0.neutral) > 1e-4 }
    }
    
    /// - opaque: the picture is a whole frame (an effect's look), so what a shape uncovers is black, not transparent.
    static func apply(_ image: CIImage, anim f: ClipAnimationFrame, canvas: CGRect, opaque: Bool) -> CIImage {
        guard isActive(f), let kernel else { return image }
        // The kernel wants the canvas to start at 0,0.
        let toOrigin = CGAffineTransform(translationX: -canvas.minX, y: -canvas.minY)
        let picture = canvas.origin == .zero ? image : image.transformed(by: toOrigin)
        let box = picture.extent
        guard !box.isEmpty, !box.isInfinite, canvas.width > 1, canvas.height > 1 else { return image }
        
        func v(_ c: ClipAnimation.Channel) -> CGFloat { CGFloat(f.value(c)) }
        func rad(_ c: ClipAnimation.Channel) -> CGFloat { CGFloat(f.value(c)) * .pi / 180 }
        let w = canvas.width, h = canvas.height
        let vectors: [CIVector] = [
            CIVector(x: box.minX / w, y: box.minY / h, z: box.maxX / w, w: box.maxY / h),
            CIVector(x: w, y: h, z: opaque ? 1 : 0, w: v(.grainSeed)),
            CIVector(x: rad(.turnX), y: rad(.turnY), z: v(.turnAnchorX), w: v(.turnAnchorY)),
            CIVector(x: v(.stretchX), y: v(.stretchY), z: v(.squeezeY), w: v(.squeezeAnchorY)),
            CIVector(x: rad(.twirl), y: v(.wave), z: v(.waveCount), w: v(.wavePhase)),
            CIVector(x: v(.zoomBlur), y: v(.rgbShift), z: v(.invert), w: v(.grain)),
            CIVector(x: v(.ghost), y: v(.ghostScale), z: v(.ghostX), w: v(.edges)),
            CIVector(x: v(.sliceShift), y: v(.sliceCount), z: rad(.sliceAngle), w: v(.mirrorX)),
            CIVector(x: v(.split), y: rad(.splitAngle), z: v(.mirrorY), w: v(.sliceStagger)),
            CIVector(x: v(.beam), y: v(.beamPos), z: rad(.beamAngle), w: v(.beamWidth)),
            CIVector(x: v(.revealWipe), y: v(.revealOpen), z: v(.revealCircle), w: v(.revealRect)),
            CIVector(x: v(.revealDiamond), y: v(.revealBlinds), z: v(.revealClock), w: v(.revealNoise)),
            CIVector(x: v(.revealTiles), y: rad(.revealAngle), z: v(.revealSoftness), w: v(.revealCount)),
            CIVector(x: v(.panX), y: v(.panY), z: v(.panScale), w: rad(.panTurn)),
            CIVector(x: rad(.spinBlur), y: v(.bulge), z: v(.ripple), w: f.edgeFill > 0.5 ? 1 : 0),
            CIVector(x: v(.revealStar), y: v(.revealHeart), z: v(.revealDots), w: 0),
        ]
        let frame = CGRect(x: 0, y: 0, width: w, height: h)
        // A pixel can come from anywhere in the picture (turn, twirl, mirror, ghost), so the whole box is asked for.
        // Negative, grain, glowing edges and light are defined on sRGB values (what Android and desktop work on); Core Image works in
        // linear light, so the picture goes through the sRGB curve and back for those.
        let onSRGB = [ClipAnimation.Channel.invert, .grain, .edges, .beam].contains { f.value($0) > 0.001 }
        let source = onSRGB ? picture.applyingFilter("CILinearToSRGBToneCurve") : picture
        guard var result = kernel.apply(extent: frame, roiCallback: { _, _ in box }, arguments: [source] + vectors) else { return image }
        if onSRGB { result = result.applyingFilter("CISRGBToneCurveToLinear") }
        return canvas.origin == .zero ? result : result.transformed(by: toOrigin.inverted())
    }
    
    /// nil where the kernel language is not available: shapes are left out and everything else still draws.
    private static let kernel = CIKernel(source: source)
    
    static let source = """
    float shHash(vec2 p) {
        vec3 q = fract(vec3(p.x, p.y, p.x) * 0.1031);
        q += dot(q, vec3(q.y, q.z, q.x) + 33.33);
        return fract((q.x + q.y) * q.z);
    }
    float shNoise(vec2 p) {
        vec2 i = floor(p), f = fract(p);
        f = f * f * (3.0 - 2.0 * f);
        return mix(mix(shHash(i), shHash(i + vec2(1.0, 0.0)), f.x),
                   mix(shHash(i + vec2(0.0, 1.0)), shHash(i + vec2(1.0, 1.0)), f.x), f.y);
    }
    float shAlong(vec2 l, float angle) {
        vec2 d = vec2(cos(angle), sin(angle));
        return dot(l - 0.5, d) / max(abs(d.x) + abs(d.y), 0.001) + 0.5;
    }
    float shCover(float t, float d, float soft) {
        if (t >= 0.9995) return 1.0;
        return clamp((t * (1.0 + soft) - d) / soft, 0.0, 1.0);
    }
    float shReveal(vec2 l, vec2 size, vec4 s10, vec4 s11, vec4 s12, vec4 s15) {
        float soft = max(s12.z, 0.002);
        float angle = s12.y, count = max(s12.w, 1.0);
        vec2 c = l - 0.5;
        vec2 ratio = size / max(size.x, size.y);
        float m = 1.0;
        if (s10.x < 0.9995) m *= shCover(s10.x, shAlong(l, angle), soft);
        if (s10.y < 0.9995) m *= shCover(s10.y, abs(shAlong(l, angle) - 0.5) * 2.0, soft);
        if (s10.z < 0.9995) m *= shCover(s10.z, length(c * ratio) / (0.5 * length(ratio)), soft);
        if (s10.w < 0.9995) m *= shCover(s10.w, max(abs(c.x), abs(c.y)) * 2.0, soft);
        if (s11.x < 0.9995) m *= shCover(s11.x, abs(c.x) + abs(c.y), soft);
        if (s11.y < 0.9995) m *= shCover(s11.y, fract(shAlong(l, angle) * count * 0.9999), soft);
        if (s11.z < 0.9995) m *= shCover(s11.z, fract(atan(c.x * ratio.x, c.y * ratio.y) / 6.2831853 + 1.0), soft);
        if (s11.w < 0.9995) {
            vec2 g = l * ratio * count;
            float n = shNoise(g) * 0.65 + shNoise(g * 2.7 + 11.0) * 0.35;
            m *= shCover(s11.w, smoothstep(0.15, 0.85, n), soft);
        }
        if (s12.x < 0.9995) m *= shCover(s12.x, shHash(floor(l * ratio * count * 0.9999) + 3.0), soft);
        if (s15.x < 0.9995) {
            vec2 h = c * ratio;
            float a = abs(fract(atan(h.x, h.y) / 6.2831853 * 5.0 + 0.5) - 0.5) * 1.2566371;
            m *= shCover(s15.x, length(h) * (cos(a) + 2.4045 * sin(a)) / (1.111 * length(ratio)), soft);
        }
        if (s15.y < 0.9995) {
            vec2 h = vec2(abs(c.x * ratio.x), c.y * ratio.y);
            m *= shCover(s15.y, length(vec2(h.x, h.y - 0.75 * h.x)) / length(vec2(ratio.x, ratio.y + 0.75 * ratio.x) * 0.5), soft);
        }
        if (s15.z < 0.9995) {
            vec2 g = fract(l * ratio * count) - 0.5;
            m *= shCover(s15.z, length(g) * 0.7071 + shAlong(l, angle) * 0.5, soft);
        }
        return m;
    }
    vec4 shPicture(sampler src, vec2 q, vec2 centre, vec2 halfSize, vec4 s1, vec4 s3, vec4 s7, vec4 s8, vec4 s13) {
        if (abs(s13.x) + abs(s13.y) + abs(s13.w) + abs(s13.z - 1.0) > 0.0001) {
            vec2 w = halfSize * 2.0;
            q = vec2(q.x * cos(s13.w) - q.y * sin(s13.w), q.x * sin(s13.w) + q.y * cos(s13.w)) / max(s13.z, 0.05);
            q -= vec2(s13.x, -s13.y) * w;
            q = w - abs(mod(q + halfSize, 2.0 * w) - w) - halfSize;
        }
        if (s7.w > 0.5) q.x = -abs(q.x);
        if (s8.z > 0.5) q.y = abs(q.y);
        float sq = max(s3.z, 0.02);
        if (abs(sq - 1.0) > 0.0005) {
            float a = (1.0 - 2.0 * s3.w) * halfSize.y;
            q.y = a + (q.y - a) / sq;
        }
        vec2 canvas = s1.xy;
        vec2 lo = max(centre - halfSize, vec2(0.0)) + 0.5, hi = min(centre + halfSize, canvas) - 0.5;
        vec2 at = clamp(centre + q, min(lo, hi), max(lo, hi));
        return sample(src, samplerTransform(src, at));
    }
    kernel vec4 shapeFx(sampler src, vec4 s0, vec4 s1, vec4 s2, vec4 s3, vec4 s4, vec4 s5, vec4 s6, vec4 s7, vec4 s8, vec4 s9, vec4 s10, vec4 s11, vec4 s12, vec4 s13, vec4 s14, vec4 s15) {
        vec2 canvas = s1.xy;
        vec4 nothing = vec4(0.0, 0.0, 0.0, s1.z);
        vec2 lo = s0.xy * canvas, hi = s0.zw * canvas;
        vec2 centre = (lo + hi) * 0.5, halfSize = max((hi - lo) * 0.5, vec2(0.5));
        vec2 p = destCoord() - centre;
        vec2 turn = s2.xy;
        if (abs(turn.x) + abs(turn.y) > 0.0005) {
            vec2 hinge = (vec2(s2.z, 1.0 - s2.w) * 2.0 - 1.0) * halfSize;
            float dist = 3.0 * max(halfSize.x, halfSize.y);
            vec3 ex = vec3(cos(turn.y), 0.0, sin(turn.y));
            vec3 ey = vec3(sin(turn.x) * sin(turn.y), cos(turn.x), -sin(turn.x) * cos(turn.y));
            vec3 n = cross(ex, ey);
            vec3 h = vec3(hinge, 0.0);
            vec3 eye = vec3(0.0, 0.0, -dist);
            vec3 ray = vec3(p, dist);
            float facing = dot(n, ray);
            if (abs(facing) < 0.001) return nothing;
            float k = dot(n, h - eye) / facing;
            if (k <= 0.0) return nothing;
            vec3 hit = eye + ray * k - h;
            p = vec2(dot(hit, ex), dot(hit, ey)) + hinge;
        }
        if (abs(s8.x) > 0.0005) {
            vec2 d = vec2(cos(s8.y), sin(s8.y));
            float gap = s8.x * dot(halfSize, abs(d));
            float c = dot(p, d);
            if (abs(c) < gap) return nothing;
            p -= (c < 0.0 ? -gap : gap) * d;
        }
        if (abs(s7.x) > 0.0005) {
            vec2 d = vec2(cos(s7.z), sin(s7.z));
            vec2 across = vec2(-d.y, d.x);
            float reach = dot(halfSize, abs(across));
            float band = floor((dot(p, across) / (2.0 * reach) + 0.5) * floor(s7.y + 0.5));
            float side = mod(band, 2.0) < 0.5 ? 1.0 : -1.0, by = s7.x;
            if (abs(s8.w) > 0.001) {
                float last = max(floor(s7.y + 0.5) - 1.0, 1.0), s = abs(s8.w);
                float turn01 = clamp(s8.w > 0.0 ? band / last : 1.0 - band / last, 0.0, 1.0) * s;
                float k = min(abs(by), 1.0);
                side = 1.0;
                by = by > 0.0 ? clamp(k * (1.0 + s) - turn01, 0.0, 1.0) : clamp((1.0 - k) * (1.0 + s) - turn01, 0.0, 1.0) - 1.0;
            }
            p -= d * side * by * 2.0 * dot(halfSize, abs(d));
        }
        p /= max(s3.xy, vec2(0.01));
        vec2 inside = clamp(halfSize - abs(p) + 0.5, vec2(0.0), vec2(1.0));
        float cover = s14.w > 0.5 ? 1.0 : inside.x * inside.y;
        if (cover <= 0.0) return nothing;
        vec2 l = p / (2.0 * halfSize) + 0.5;
        cover *= shReveal(l, halfSize * 2.0, s10, s11, s12, s15);
        if (cover <= 0.0) return nothing;
        vec2 q = p;
        float reach = length(halfSize), far01 = min(length(q) / reach, 1.0);
        if (abs(s14.y) > 0.0005) q *= 1.0 - s14.y * (1.0 - far01) * (s14.y > 0.0 ? 0.95 : 1.0);
        if (abs(s14.z) > 0.00005 && far01 > 0.0001) q += normalize(q) * s14.z * canvas.x * sin(6.2831853 * (far01 * s4.z - s4.w));
        if (abs(s4.x) > 0.0005) {
            float far = max(1.0 - length(q) / length(halfSize), 0.0);
            float a = s4.x * far * far;
            q = vec2(q.x * cos(a) - q.y * sin(a), q.x * sin(a) + q.y * cos(a));
        }
        if (abs(s4.y) > 0.00005) q.x += s4.y * canvas.x * sin(6.2831853 * (l.y * s4.z + s4.w));
        float shift = s5.y * canvas.x;
        bool split = abs(shift) > 0.05;
        float taps = s5.x > 0.001 || s14.x > 0.001 ? 14.0 : 1.0;
        vec4 sum = vec4(0.0);
        for (int i = 0; i < 14; i++) {
            if (float(i) >= taps) break;
            vec2 at = q * (1.0 - s5.x * float(i) / 14.0);
            if (s14.x > 0.001) {
                float a = s14.x * (float(i) / 13.0 - 0.5);
                at = vec2(at.x * cos(a) - at.y * sin(a), at.x * sin(a) + at.y * cos(a));
            }
            vec4 c = shPicture(src, at, centre, halfSize, s1, s3, s7, s8, s13);
            if (split) {
                vec4 r = shPicture(src, at - vec2(shift, 0.0), centre, halfSize, s1, s3, s7, s8, s13), b = shPicture(src, at + vec2(shift, 0.0), centre, halfSize, s1, s3, s7, s8, s13);
                c = vec4(r.r, c.g, b.b, max(c.a, max(r.a, b.a)));
            }
            sum += c;
        }
        vec4 c = sum / taps;
        if (s6.x > 0.001) {
            vec4 g = shPicture(src, (q - vec2(s6.z * canvas.x, 0.0)) / max(s6.y, 0.05), centre, halfSize, s1, s3, s7, s8, s13) * s6.x;
            c = g + c * (1.0 - g.a);
        }
        if (s6.w > 0.001) {
            float e = max(canvas.x / 480.0, 1.0);
            vec3 gx = shPicture(src, q + vec2(e, 0.0), centre, halfSize, s1, s3, s7, s8, s13).rgb - shPicture(src, q - vec2(e, 0.0), centre, halfSize, s1, s3, s7, s8, s13).rgb;
            vec3 gy = shPicture(src, q + vec2(0.0, e), centre, halfSize, s1, s3, s7, s8, s13).rgb - shPicture(src, q - vec2(0.0, e), centre, halfSize, s1, s3, s7, s8, s13).rgb;
            float line = clamp((length(gx) + length(gy)) * 2.2, 0.0, 1.0);
            c.rgb = mix(c.rgb, min(c.rgb * 1.5 + vec3(0.1, 0.25, 0.45) * c.a, vec3(c.a)) * line, s6.w);
        }
        c.rgb = mix(c.rgb, vec3(c.a) - c.rgb, s5.z);
        if (s5.w > 0.001) {
            float cell = max(canvas.x / 320.0, 1.0);
            float n = shHash(floor((p + halfSize) / cell) + floor(s1.w) * 17.0);
            c.rgb = mix(c.rgb, vec3(n) * c.a, s5.w);
        }
        if (s9.x > 0.001) {
            float d = (shAlong(l, s9.z) - s9.y) / max(s9.w, 0.01);
            c.rgb = min(c.rgb + (c.rgb * 0.7 + 0.3 * c.a) * s9.x * exp(-d * d), vec3(c.a));
        }
        c *= cover;
        return s1.z > 0.5 ? vec4(c.rgb, 1.0) : c;
    }
    """
}
