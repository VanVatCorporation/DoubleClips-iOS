import CoreImage

// MARK: - The "shape" stage: reveals, 3D turn, twirl, wave, slices, split, light sweep, RGB split, grain...
//
// The same maths as Android's / desktop's ShapeFx.GLSL, as one Core Image kernel; keep the three in step. It runs on the clip's picture
// in canvas space, after edge slide / squeeze / motion blur / pixelate and before the Gaussian blur. y points up, as in the GLSL.
// The parameters are the same 21 vectors ShapeFx.pack builds there.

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
            CIVector(x: v(.revealStar), y: v(.revealHeart), z: v(.revealDots), w: v(.rim)),
            CIVector(x: v(.revealHex), y: v(.revealSpokes), z: v(.tileFlip), w: v(.glowHue) / 360),
            CIVector(x: v(.rays), y: v(.raysCount), z: rad(.raysTurn), w: v(.glowSaturation)),
            CIVector(x: v(.ring), y: v(.ringSize), z: v(.ringWidth), w: v(.sparks)),
            CIVector(x: v(.sparksCount), y: v(.sparksTime), z: v(.scan), w: v(.scanCount)),
            CIVector(x: v(.duo), y: v(.duoHue) / 360, z: v(.duoHue2) / 360, w: 0),
        ]
        let frame = CGRect(x: 0, y: 0, width: w, height: h)
        // A pixel can come from anywhere in the picture (turn, twirl, mirror, ghost), so the whole box is asked for.
        // Negative, grain, glowing edges and light are defined on sRGB values (what Android and desktop work on); Core Image works in
        // linear light, so the picture goes through the sRGB curve and back for those.
        let onSRGB = [ClipAnimation.Channel.invert, .grain, .edges, .beam, .rim, .rays, .ring, .sparks, .scan, .duo].contains { f.value($0) > 0.001 }
        let source = onSRGB ? picture.applyingFilter("CILinearToSRGBToneCurve") : picture
        guard var result = kernel.apply(extent: frame, roiCallback: { _, _ in box }, arguments: [source] + vectors) else { return image }
        if onSRGB { result = result.applyingFilter("CISRGBToneCurveToLinear") }
        result = drawMore(f, over: result, plain: picture, box: box, frame: frame, opaque: opaque)
        result = drawArt(f, over: result, box: box, frame: frame)
        return canvas.origin == .zero ? result : result.transformed(by: toOrigin.inverted())
    }
    
    /// The animation's artwork over the picture, one small pass a shape (Core Image joins them). Same maths as ShapeFx.java.
    private static func drawArt(_ f: ClipAnimationFrame, over image: CIImage, box: CGRect, frame: CGRect) -> CIImage {
        let opacity = CGFloat(f.value(.art))
        guard opacity > 0.001, !f.art.isEmpty, let artKernel else { return image }
        let place = CIVector(x: box.midX + CGFloat(f.value(.artX)) * box.width, y: box.midY - CGFloat(f.value(.artY)) * box.height,
                             z: max(min(box.width, box.height) / 2, 1) * max(CGFloat(f.value(.artScale)), 0.001),
                             w: CGFloat(f.value(.artTurn)) * .pi / 180)
        func linear(_ c: Double) -> CGFloat { CGFloat(c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)) }
        var out = image
        for s in f.art {
            let next = artKernel.apply(extent: frame, roiCallback: { _, rect in rect }, arguments: [
                out, place, CIVector(x: s.x, y: s.y, z: s.w, w: s.h),
                CIVector(x: linear(s.red), y: linear(s.green), z: linear(s.blue), w: opacity),
                CIVector(x: CGFloat(s.kind), y: s.turnDegrees * .pi / 180, z: frame.width, w: frame.height)])
            guard let next else { return out }
            out = next
        }
        return out
    }
    
    private static let artKernel = CIKernel(source: artSource)
    
    static let artSource = """
    kernel vec4 artFx(sampler src, vec4 place, vec4 box, vec4 ink, vec4 form) {
        vec4 c = sample(src, samplerCoord(src));
        vec2 g = (destCoord() - place.xy) / place.z;
        g = vec2(g.x * cos(place.w) - g.y * sin(place.w), g.x * sin(place.w) + g.y * cos(place.w));
        vec2 q = g - vec2(box.x, -box.y);
        q = vec2(q.x * cos(form.y) - q.y * sin(form.y), q.x * sin(form.y) + q.y * cos(form.y)) / box.zw;
        float a = abs(fract(atan(q.x, q.y) / 6.2831853 * 5.0 + 0.5) - 0.5) * 1.2566371;
        float d = abs(q.x) + abs(q.y) - 1.0;
        if (form.x < 0.5) d = length(q) - 1.0;
        else if (form.x < 1.5) d = max(abs(q.x), abs(q.y)) - 1.0;
        else if (form.x < 2.5) d = max(-q.y - 1.0, abs(q.x) - (1.0 - q.y) * 0.5);
        else if (form.x < 3.5) d = length(q) * (cos(a) + 2.4045 * sin(a)) - 1.0;
        else if (form.x < 4.5) d = abs(length(q) - 0.8) - 0.2;
        float m = clamp(0.5 - d * min(box.z, box.w) * place.z, 0.0, 1.0) * ink.w;
        // The extent is only a hint to Core Image: artwork that pokes out of the canvas is cut off here.
        vec2 at = destCoord();
        if (at.x < 0.0 || at.y < 0.0 || at.x > form.z || at.y > form.w) m = 0.0;
        return vec4(ink.rgb * m, m) + c * (1.0 - m);
    }
    """
    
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
    vec3 shTint(float hue, float sat) {
        vec3 k = abs(fract(vec3(hue) + vec3(0.0, 0.6666667, 0.3333333)) * 6.0 - 3.0) - 1.0;
        return mix(vec3(1.0), clamp(k, 0.0, 1.0), sat);
    }
    float shHex(vec2 g) {
        vec2 s = vec2(1.0, 1.7320508);
        vec2 a = floor(g / s) + 0.5, b = floor(g / s - 0.5) + 1.0;
        vec2 da = g - a * s, db = g - b * s;
        return dot(da, da) < dot(db, db) ? shHash(a * 2.0 + 5.0) : shHash(b * 2.0 + 41.0);
    }
    float shSparks(vec2 g, float time) {
        float sum = 0.0;
        for (int i = 0; i < 3; i++) {
            float k = float(i);
            vec2 at = g * (1.0 + 0.6 * k) + vec2(k * 7.3, -time * (1.0 + 0.5 * k));
            vec2 id = floor(at), f = fract(at) - 0.5;
            float r = shHash(id + k * 19.0);
            vec2 off = (vec2(shHash(id + 3.7), shHash(id + 8.1)) - 0.5) * 0.6;
            float blink = 0.5 + 0.5 * sin(6.2831853 * (time * 0.7 + r));
            sum += step(0.55, r) * blink * smoothstep(0.16, 0.0, length(f - off));
        }
        return sum;
    }
    float shReveal(vec2 l, vec2 size, vec4 s10, vec4 s11, vec4 s12, vec4 s15, vec4 s16) {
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
        if (s16.x < 0.9995) m *= shCover(s16.x, shHex(l * ratio * count) * 0.7 + shAlong(l, angle) * 0.3, soft);
        if (s16.y < 0.9995) m *= shCover(s16.y, fract(atan(c.x * ratio.x, c.y * ratio.y) / 6.2831853 * floor(count + 0.5) + 1.0), soft);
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
    kernel vec4 shapeFx(sampler src, vec4 s0, vec4 s1, vec4 s2, vec4 s3, vec4 s4, vec4 s5, vec4 s6, vec4 s7, vec4 s8, vec4 s9, vec4 s10, vec4 s11, vec4 s12, vec4 s13, vec4 s14, vec4 s15, vec4 s16, vec4 s17, vec4 s18, vec4 s19, vec4 s20) {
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
        if (s16.z > 0.0005) {
            vec2 span = 2.0 * halfSize;
            vec2 n = max(floor(max(s12.w, 1.0) * span / max(span.x, span.y) + 0.5), vec2(1.0));
            vec2 g = (p / span + 0.5) * n;
            vec2 id = clamp(floor(g), vec2(0.0), n - 1.0);
            float order = shAlong((id + 0.5) / n, s12.y);
            float turned = clamp(s16.z * 1.6 - (1.0 - order) * 0.6, 0.0, 1.0);
            float w = cos(turned * 1.5707963);
            float fx = (g.x - id.x - 0.5) / max(w, 0.001);
            if (w < 0.01 || abs(fx) > 0.5) return nothing;
            p.x = ((id.x + 0.5 + fx) / n.x - 0.5) * span.x;
        }
        vec2 inside = clamp(halfSize - abs(p) + 0.5, vec2(0.0), vec2(1.0));
        float cover = s14.w > 0.5 ? 1.0 : inside.x * inside.y;
        if (cover <= 0.0) return nothing;
        vec2 l = p / (2.0 * halfSize) + 0.5;
        float boxed = cover, shown = shReveal(l, halfSize * 2.0, s10, s11, s12, s15, s16);
        cover *= shown;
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
        if (s20.x > 0.001) {
            float y = dot(c.rgb, vec3(0.299, 0.587, 0.114)) / max(c.a, 0.001);
            vec3 two = mix(shTint(s20.y, 0.85) * 0.25, mix(shTint(s20.z, 0.7), vec3(1.0), y * 0.5), y);
            c.rgb = mix(c.rgb, two * c.a, s20.x);
        }
        if (s19.z > 0.001) c.rgb *= 1.0 - s19.z * (0.5 + 0.5 * cos(6.2831853 * l.y * s19.w));
        vec2 fromMid = (l - 0.5) * 2.0 * halfSize / max(halfSize.x, halfSize.y);
        float light = 0.0;
        if (s17.x > 0.001) {
            float a = atan(fromMid.x, fromMid.y) / 6.2831853 * floor(s17.y + 0.5);
            float turnBy = s17.z / 6.2831853 * floor(s17.y + 0.5);
            float spoke = pow(0.5 + 0.5 * cos(6.2831853 * (a - turnBy)), 6.0);
            light += s17.x * spoke * exp(-1.6 * length(fromMid));
        }
        if (s18.x > 0.001) {
            float d = (length(fromMid) - s18.y) / max(s18.z, 0.005);
            light += s18.x * exp(-d * d);
        }
        if (s18.w > 0.001) light += s18.w * shSparks(fromMid * s19.x * 0.5, s19.y);
        vec3 tint = shTint(s16.w, s17.w);
        if (light > 0.0) c.rgb = min(c.rgb + mix(tint, vec3(1.0), clamp(light - 1.0, 0.0, 1.0)) * light * c.a, vec3(c.a));
        c *= cover;
        if (s15.w > 0.001 && shown < 0.999) {
            float edge = min((1.0 - abs(2.0 * shown - 1.0)) * s15.w, 1.0) * boxed;
            c = vec4(tint * edge, edge) + c * (1.0 - edge);
        }
        return s1.z > 0.5 ? vec4(c.rgb, 1.0) : c;
    }
    """
    
    // MARK: The second half (ShapeFx.More in the Java version)
    
    /// Works on sRGB values throughout, like Android and desktop.
    private static func drawMore(_ f: ClipAnimationFrame, over image: CIImage, plain: CIImage, box: CGRect, frame: CGRect, opaque: Bool) -> CIImage {
        guard ClipAnimation.Channel.moreAmounts.contains(where: { abs(Double(f.value($0)) - $0.neutral) > 1e-4 }), let moreKernel else { return image }
        func v(_ c: ClipAnimation.Channel) -> CGFloat { CGFloat(f.value(c)) }
        func rad(_ c: ClipAnimation.Channel) -> CGFloat { CGFloat(f.value(c)) * .pi / 180 }
        let vectors: [CIVector] = [
            CIVector(x: 1, y: v(.shatter), z: v(.shatterCount), w: rad(.shatterTurn)),
            CIVector(x: v(.grid), y: v(.gridGap), z: v(.gridSlide), w: v(.smear)),
            CIVector(x: rad(.boxTurnX), y: rad(.boxTurnY), z: v(.boxShade), w: rad(.smearAngle)),
            CIVector(x: v(.curl), y: rad(.curlAngle), z: v(.curlSize), w: v(.tunnel)),
            CIVector(x: rad(.tunnelTurn), y: rad(.nest), z: v(.nestCount), w: v(.stack)),
            CIVector(x: v(.stackCount), y: v(.stackX), z: v(.stackY), w: v(.stackScale)),
            CIVector(x: rad(.stackTurn), y: v(.frame), z: v(.round), w: v(.frameFoot)),
            CIVector(x: v(.frameHue) / 360, y: v(.frameSaturation), z: v(.frameLight), w: v(.backdrop)),
            CIVector(x: v(.backdropMono), y: v(.backdropBlur), z: v(.backdropDim), w: v(.fxTime)),
            CIVector(x: v(.revealTorn), y: v(.revealBrush), z: v(.revealStairs), w: v(.revealPanels)),
            CIVector(x: v(.focus), y: v(.focusX), z: v(.focusY), w: v(.focusSize)),
            CIVector(x: v(.focusShape), y: v(.focusLine), z: v(.bolt), w: rad(.boltAngle)),
            CIVector(x: v(.flame), y: v(.smoke), z: v(.confetti), w: v(.confettiCount)),
            CIVector(x: v(.panelsHue) / 360, y: v(.panelsHue2) / 360, z: v(.panelsWidth), w: v(.focusSoft)),
            CIVector(x: v(.fxSeed), y: rad(.boxTurnZ), z: v(.boxScale), w: v(.shatterFade)),
            CIVector(x: v(.swarm), y: v(.swarmScale), z: v(.swarmGap), w: v(.shatterToss)),
            CIVector(x: v(.shatterSide), y: 0, z: 0, w: 0),
        ]
        let arguments: [Any] = [image.applyingFilter("CILinearToSRGBToneCurve"), plain.applyingFilter("CILinearToSRGBToneCurve"),
                                CIVector(x: box.minX, y: box.minY, z: box.maxX, w: box.maxY),
                                CIVector(x: frame.width, y: frame.height, z: opaque ? 1 : 0, w: 0),
                                CIVector(x: 0, y: rad(.revealAngle), z: v(.revealSoftness), w: v(.revealCount)),
                                CIVector(x: v(.glowHue) / 360, y: v(.glowSaturation))] + vectors
        // A pixel can come from anywhere in either picture.
        let result = moreKernel.apply(extent: frame, roiCallback: { index, _ in index == 0 ? frame : plain.extent }, arguments: arguments)
        return result?.applyingFilter("CISRGBToneCurveToLinear") ?? image
    }
    
    private static let moreKernel = CIKernel(source: moreSource)
    
    static let moreSource = """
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
    vec3 shTint(float hue, float sat) {
        vec3 k = abs(fract(vec3(hue) + vec3(0.0, 0.6666667, 0.3333333)) * 6.0 - 3.0) - 1.0;
        return mix(vec3(1.0), clamp(k, 0.0, 1.0), sat);
    }
    kernel vec4 moreFx(sampler src, sampler plain, vec4 box, vec4 frame, vec4 look, vec2 glow, vec4 e0, vec4 e1, vec4 e2, vec4 e3, vec4 e4, vec4 e5, vec4 e6, vec4 e7, vec4 e8, vec4 e9, vec4 e10, vec4 e11, vec4 e12, vec4 e13, vec4 e14, vec4 e15, vec4 e16) {
        vec2 canvas = frame.xy, boxLo = box.xy, boxHi = box.zw, here = destCoord();
        float turnR = look.y, softR = max(look.z, 0.002), countR = max(look.w, 1.0), hueR = glow.x, satR = glow.y;
        vec2 halfBox = max((boxHi - boxLo) * 0.5, vec2(0.5)), middle = (boxLo + boxHi) * 0.5;
        vec2 span = halfBox * 2.0, p = here - middle, start = p;
        float unit = min(halfBox.x, halfBox.y), wide = max(halfBox.x, halfBox.y);
        float cover = 1.0, shade = 1.0, back = 0.0, glint = 0.0;
        if (abs(e14.y) + abs(e14.z - 1.0) > 0.0005) p = vec2(p.x * cos(e14.y) - p.y * sin(e14.y), p.x * sin(e14.y) + p.y * cos(e14.y)) / max(e14.z, 0.05);
        if (abs(e2.x) + abs(e2.y) > 0.0005) {
            float deep = (halfBox.x * abs(e2.y) + halfBox.y * abs(e2.x)) / (abs(e2.x) + abs(e2.y));
            vec3 ex = vec3(cos(e2.y), 0.0, sin(e2.y));
            vec3 ey = vec3(sin(e2.x) * sin(e2.y), cos(e2.x), -sin(e2.x) * cos(e2.y));
            vec3 ez = cross(ex, ey);
            vec3 eye = vec3(0.0, 0.0, -3.0 * wide - deep), look = vec3(p, 3.0 * wide);
            vec3 o = vec3(dot(eye, ex), dot(eye, ey), dot(eye, ez));
            vec3 r = vec3(dot(look, ex), dot(look, ey), dot(look, ez)) + vec3(0.00131, 0.00117, 0.00123);
            vec3 size = vec3(halfBox, deep);
            vec3 a = (-size - o) / r, b = (size - o) / r;
            vec3 near = min(a, b), far = max(a, b);
            float hit = max(near.x, max(near.y, near.z));
            if (hit > min(far.x, min(far.y, far.z))) cover = 0.0;
            vec3 q = o + r * hit;
            vec3 face = normalize(r);
            float facing = abs(face.z);
            if (near.x >= near.y && near.x >= near.z) { p = vec2((q.x > 0.0 ? q.z : -q.z) / deep * halfBox.x, q.y); facing = abs(face.x); }
            else if (near.y >= near.z) { p = vec2(q.x, (q.y > 0.0 ? q.z : -q.z) / deep * halfBox.y); facing = abs(face.y); }
            else p = vec2(q.z > 0.0 ? -q.x : q.x, q.y);
            shade *= 1.0 - e2.z * (1.0 - facing);
        }
        if (e0.y > 0.0005) {
            float cell = 2.0 * mix(wide, unit, e16.x) / max(e0.z, 1.0), apart = 1.0 + e0.y * 2.5;
            vec2 g = p / cell, id0 = floor(g / apart), found = vec2(0.0);
            float hits = 0.0, wide2 = e15.w > 0.0005 ? 5.0 : 3.0;
            for (int i = 0; i < 25; i++) {
                float n = float(i);
                if (n >= wide2 * wide2) break;
                vec2 id = id0 + vec2(mod(n, wide2), floor(n / wide2)) - floor(wide2 * 0.5);
                vec2 rnd = vec2(shHash(id + 11.3), shHash(id + 47.9));
                vec2 seed = id + 0.5 + (rnd - 0.5) * 0.7;
                vec2 v = g - seed * apart - (vec2(rnd.y, rnd.x) - 0.5) * e0.y;
                if (e15.w > 0.0005) v -= clamp((vec2(shHash(id + 83.1), shHash(id + 29.3)) - 0.5) * 2.0 * e15.w * e0.y, vec2(-1.4), vec2(1.4));
                float a = (rnd.x - 0.5) * 2.0 * e0.w * e0.y, tip = cos((rnd.y - 0.5) * 2.0 * e0.w * e0.y);
                v = vec2(v.x * cos(a) - v.y * sin(a), v.x * sin(a) + v.y * cos(a));
                v.x /= max(abs(tip), 0.08);
                if (dot(v, v) > 1.9) continue;
                vec2 at = seed + v;
                float own = dot(v, v), other = 9.0;
                for (int j = 0; j < 9; j++) {
                    float m = float(j);
                    vec2 id2 = floor(at) + vec2(mod(m, 3.0) - 1.0, floor(m / 3.0) - 1.0);
                    vec2 rnd2 = vec2(shHash(id2 + 11.3), shHash(id2 + 47.9));
                    vec2 e = at - id2 - 0.5 - (rnd2 - 0.5) * 0.7;
                    vec2 same = abs(id2 - id);
                    if (same.x + same.y > 0.5) other = min(other, dot(e, e));
                }
                if (own <= other) {
                    found = at;
                    hits = 1.0;
                    glint = smoothstep(0.09, 0.0, sqrt(other) - sqrt(own)) * min(e0.y * 6.0, 1.0) * 0.55;
                    shade *= 0.75 + 0.25 * abs(tip);
                    if (e14.w > 0.0005) {
                        float last = shHash(id + 71.7);
                        cover = 1.0 - smoothstep(last, last + 0.15, e14.w * 1.15);
                    }
                    break;
                }
            }
            if (hits < 0.5) cover = 0.0;
            p = found * cell;
        }
        if (abs(e1.x - 1.0) + abs(e1.z) > 0.0005) {
            if (abs(p.x) > halfBox.x || abs(p.y) > halfBox.y) cover = 0.0;
            p *= max(e1.x, 0.05);
            vec2 step2 = span * (1.0 + e1.y);
            float row = floor(p.y / step2.y + 0.5);
            p.x -= e1.z * step2.x * (mod(row, 2.0) < 0.5 ? 1.0 : -1.0);
            p -= step2 * floor(p / step2 + 0.5);
        }
        if (e3.w > 0.0005 && e3.w < 0.9995) {
            for (int i = 0; i < 6; i++) {
                vec2 q = vec2(p.x * cos(e4.x) - p.y * sin(e4.x), p.x * sin(e4.x) + p.y * cos(e4.x)) / e3.w, u = abs(q) / halfBox;
                if (max(u.x, u.y) >= 1.0) break;
                p = clamp(q, 0.5 - halfBox, halfBox - 0.5);
            }
        }
        if (e3.x > 0.0005) {
            vec2 d = vec2(cos(e3.y), sin(e3.y));
            float reach = dot(halfBox, abs(d)), r = max(e3.z * wide, 1.0);
            float x = dot(p, d) - reach + e3.x * (2.0 * reach + r);
            if (x > r) cover = 0.0;
            else {
                float bend = x > 0.0 ? asin(clamp(x / r, 0.0, 1.0)) : 0.0;
                float over = x > 0.0 ? (3.1415927 - bend) * r : 3.1415927 * r - x;
                vec2 behind = p + d * (over - x);
                if (abs(behind.x) <= halfBox.x && abs(behind.y) <= halfBox.y) {
                    p = behind;
                    back = 1.0;
                    shade *= x > 0.0 ? 0.72 + 0.28 * cos(bend) : 1.0;
                } else {
                    p += d * (bend * r - max(x, 0.0));
                    shade *= x > 0.0 ? 0.55 + 0.45 * cos(bend) : 1.0 - 0.3 * smoothstep(-1.2 * r, 0.0, x);
                }
            }
        }
        if (e1.w > 0.0005) {
            vec2 d = vec2(cos(e2.w), sin(e2.w));
            float past = dot(p, d) - dot(halfBox, abs(d)) * (1.0 - 2.0 * e1.w);
            if (past > 0.0) p -= d * past;
        }
        vec4 c = vec4(0.0);
        float copies = e4.w > 0.0005 ? floor(e5.x + 0.5) : 0.0;
        for (int i = 0; i < 9; i++) {
            float k = float(i) * e4.w;
            if (float(i) > copies || c.a > 0.995 || cover <= 0.0) break;
            vec2 q = p - vec2(e5.y, -e5.z) * span * k;
            float a = e6.x * k;
            q = vec2(q.x * cos(a) - q.y * sin(a), q.x * sin(a) + q.y * cos(a)) / pow(max(e5.w, 0.05), k);
            float alone = 1.0;
            if (abs(e4.y) > 0.0005) {
                float rings = max(floor(e4.z + 0.5), 1.0);
                vec2 whole = q;
                alone = 0.0;
                for (int j = 0; j < 8; j++) {
                    float n = float(j);
                    if (n >= rings) break;
                    float t = e4.y * (mod(n, 2.0) < 0.5 ? 1.0 : -1.0);
                    vec2 w = vec2(whole.x * cos(t) - whole.y * sin(t), whole.x * sin(t) + whole.y * cos(t));
                    vec2 u = abs(w) / halfBox;
                    float m = max(u.x, u.y) * rings;
                    if (m >= n && m <= n + 1.0) { q = w; alone = 1.0; break; }
                }
            }
            float r = e6.z * unit;
            vec2 e = abs(q) - halfBox + r;
            float edge = length(max(e, vec2(0.0))) + min(max(e.x, e.y), 0.0) - r;
            float in01 = clamp(0.5 - edge, 0.0, 1.0) * alone;
            if (in01 <= 0.0) continue;
            vec2 l = q / span + 0.5;
            float along = shAlong(l, turnR), across = shAlong(l, turnR + 1.5707963), shown = 1.0;
            vec4 ink = vec4(0.0);
            if (e9.x < 0.9995) {
                float g = across * countR;
                float rough = (shNoise(vec2(g, 3.0)) + 0.5 * shNoise(vec2(g * 3.7, 9.0)) + 0.25 * shNoise(vec2(g * 11.0, 5.0))) / 1.75 - 0.5;
                float x = e9.x * 1.3 - 0.15 - along - rough * 0.22;
                float fibre = 0.012 + 0.035 * shNoise(vec2(g * 5.0, 21.0));
                shown *= smoothstep(-0.003, 0.003, x);
                ink = vec4(vec3(0.97, 0.96, 0.93), smoothstep(fibre + 0.004, fibre, x));
            }
            if (e9.y < 0.9995) {
                float band = floor(clamp(across, 0.0, 0.9999) * countR), h = shHash(vec2(band * 1.37 + 0.6, 7.3));
                float d = mod(band, 2.0) < 0.5 ? along : 1.0 - along;
                float rough = shNoise(vec2(across * countR * 9.0, d * 5.0)) * 0.7 + shNoise(vec2(across * countR * 31.0, d * 9.0)) * 0.3;
                shown *= smoothstep(0.0, 0.03, e9.y * (1.3 + 0.35 * h) - 0.35 * h - d - rough * 0.25);
            }
            if (e9.z < 0.9995) {
                float band = floor(clamp(across, 0.0, 0.9999) * countR);
                shown *= smoothstep(-softR, 0.0, e9.z * (1.6 + softR) - softR - 0.6 * band / max(countR - 1.0, 1.0) - along);
            }
            if (e9.w < 0.9995) {
                float lead = e9.w * (1.0 + e13.z), ahead = (along - lead + e13.z) / max(e13.z, 0.001);
                if (ahead >= 1.0) shown = 0.0;
                else if (ahead > 0.0) ink = vec4(shTint(mix(e13.x, e13.y, floor(ahead * 3.0) * 0.5), 0.72), 1.0);
            }
            if (shown <= 0.0) continue;
            vec4 s = sample(src, samplerTransform(src, clamp(middle + q, vec2(0.5), canvas - 0.5)));
            if (e6.y > 0.0005) {
                float w = e6.y * unit;
                float b = max(max(abs(q.x) - halfBox.x + w, q.y - halfBox.y + w), -q.y - halfBox.y + w + e6.w * unit);
                float m = clamp(b + 0.5, 0.0, 1.0);
                s = mix(s, vec4(shTint(e7.x, e7.y) * e7.z, 1.0), m);
            }
            s.rgb = mix(s.rgb, ink.rgb, ink.a);
            s.a = mix(s.a, 1.0, ink.a);
            s.rgb *= 1.0 - 0.09 * float(i);
            s *= in01 * shown;
            c += s * (1.0 - c.a);
        }
        c.rgb = mix(c.rgb, vec3(0.93, 0.92, 0.9) * c.a, back * 0.82) * shade;
        c.rgb = min(c.rgb + glint * c.a, vec3(c.a));
        c *= cover;
        if (e15.x > 0.0005) {
            vec4 field = vec4(0.0);
            for (int i = 0; i < 2; i++) {
                float n = float(i), big = e15.y * (1.0 - 0.6 * n), high = span.y * big * (1.0 + e15.z);
                float y = here.y / high + n * 0.37 - e8.w * 10.0, row = mod(floor(y), 10.0);
                float size = big * (1.0 - 0.45 * shHash(vec2(row + 0.7, n * 13.0 + 1.0)));
                float wideCell = span.x * size * 1.25, x = here.x / wideCell + shHash(vec2(row + 0.5, n * 17.0 + 3.0)) * 7.0;
                float pick = shHash(vec2(floor(x) + n * 31.0, row * 1.7 + n * 5.0 + 2.0));
                vec2 q = vec2((fract(x) - 0.5) * wideCell, (fract(y) - 0.5) * high) / size;
                if (pick < 0.3 + 0.35 * n || abs(q.x) > halfBox.x || abs(q.y) > halfBox.y) continue;
                vec4 s = sample(src, samplerTransform(src, clamp(middle + q, vec2(0.5), canvas - 0.5))) * (1.0 - 0.7 * n) * (0.35 + 0.65 * (pick - 0.3) / 0.7);
                field += s * (1.0 - field.a);
            }
            c = mix(c, field, min(e15.x, 1.0));
        }
        vec2 l0 = start / span + 0.5, m0 = start / unit;
        vec3 tint2 = shTint(hueR, satR);
        if (e10.x > 0.0005) {
            vec2 v = (start - vec2(e10.y, -e10.z) * span) / unit;
            float d = length(v) - e10.w;
            if (e11.x > 1.5) d = abs(dot(v, vec2(cos(turnR), sin(turnR)))) - e10.w;
            else if (e11.x > 0.5) d = max(abs(v.x), abs(v.y)) - e10.w;
            float grey = dot(c.rgb, vec3(0.299, 0.587, 0.114)) * 0.8;
            c.rgb = mix(c.rgb, vec3(grey), e10.x * smoothstep(-e13.w, e13.w, d));
            float line = e11.y * e10.x * smoothstep(0.022, 0.01, abs(d));
            c.rgb = mix(c.rgb, mix(tint2, vec3(1.0), 0.6) * c.a, min(line, 1.0));
        }
        if (e11.z > 0.0005) {
            vec2 d = vec2(cos(e11.w), sin(e11.w));
            float light = 0.0;
            for (int i = 0; i < 2; i++) {
                float n = float(i), a = dot(m0, d), b = dot(m0, vec2(-d.y, d.x));
                float seed = floor(e14.x) * 13.7 + n * 41.0;
                float path = (shNoise(vec2(a * 1.7 + seed, 2.0)) - 0.5) * 1.3 + (shNoise(vec2(a * 7.0 + seed, 8.0)) - 0.5) * 0.35
                    + (shNoise(vec2(a * 23.0 + seed, 5.0)) - 0.5) * 0.09 + (shHash(vec2(seed, 3.0)) - 0.5) * 0.9 * n;
                light += (1.0 - 0.45 * n) * min(0.016 / (abs(b - path) + 0.004), 3.5);
            }
            light *= e11.z;
            c.rgb = min(c.rgb + mix(tint2, vec3(1.0), clamp(light - 0.8, 0.0, 1.0)) * light * c.a, vec3(c.a));
        }
        if (e12.x + e12.y > 0.0005) {
            float inBox = max(abs(start.x) - halfBox.x, abs(start.y) - halfBox.y) < 0.5 ? 1.0 : 0.0;
            if (e12.y > 0.0005) {
                vec2 g = m0 * 1.5 + vec2(e8.w * 0.25, -e8.w * 0.6);
                float n = shNoise(g) * 0.5 + shNoise(g * 2.1 + 7.0) * 0.3 + shNoise(g * 4.3 + 19.0) * 0.2;
                float a = smoothstep(1.05 - e12.y * 1.1, 1.4 - e12.y * 1.1, n) * inBox;
                c = vec4(vec3(0.62 + 0.34 * n) * a, a) + c * (1.0 - a);
            }
            if (e12.x > 0.0005) {
                vec2 g = vec2(m0.x * 2.6, m0.y * 1.7 - e8.w * 2.2);
                float n = shNoise(g) * 0.55 + shNoise(g * 2.3 + 5.0) * 0.3 + shNoise(g * 4.9 + 13.0) * 0.15;
                float heat = clamp((e12.x * 1.9 - 0.35 - l0.y) * 1.5 + (n - 0.5) * 2.0, 0.0, 1.0) * smoothstep(0.0, 0.08, e12.x);
                float a = smoothstep(0.04, 0.4, heat) * inBox;
                heat *= clamp(0.3 + n * 1.25, 0.0, 1.0);
                c = vec4(min(vec3(heat * 2.4, heat * heat * 1.05, heat * heat * heat * 0.32), vec3(1.0)) * a, a) + c * (1.0 - a);
            }
        }
        if (e12.z > 0.0005) {
            for (int i = 0; i < 3; i++) {
                float n = float(i);
                vec2 g = m0 * e12.w * 0.5 * (1.0 + 0.35 * n) + vec2(n * 5.3 + 0.3 * sin(e8.w * 1.7 + n * 2.0 + m0.y * 2.0), e8.w * (1.6 + 0.5 * n));
                vec2 id = floor(g), f = fract(g) - 0.5;
                float h = shHash(id + n * 23.0), a = e8.w * (h - 0.5) * 9.0 + h * 6.2831853;
                f -= (vec2(shHash(id + 5.1), shHash(id + 9.7)) - 0.5) * 0.4;
                f = vec2(f.x * cos(a) - f.y * sin(a), f.x * sin(a) + f.y * cos(a));
                float turned = 0.25 + 0.75 * abs(cos(e8.w * 3.0 + h * 20.0));
                float m = step(0.45, h) * step(abs(f.x), 0.17) * step(abs(f.y), 0.09 * turned) * min(e12.z, 1.0);
                if (max(abs(start.x) - halfBox.x, abs(start.y) - halfBox.y) > 0.5) m = 0.0;
                c = vec4(shTint(shHash(id + 31.0), 0.7) * (0.65 + 0.35 * turned) * m, m) + c * (1.0 - m);
            }
        }
        if (e7.w > 0.0005 && c.a < 0.999) {
            vec2 lo = max(boxLo, vec2(0.0)), hi = min(boxHi, canvas), at = lo + (here / canvas) * max(hi - lo, vec2(1.0));
            vec4 b = vec4(0.0);
            for (int i = 0; i < 16; i++) {
                float n = float(i), a = n * 2.3999632, r = sqrt((n + 0.5) / 16.0) * e8.y * canvas.x;
                vec2 x = clamp(at + vec2(cos(a), sin(a)) * r, lo + 0.5, max(hi - 0.5, lo + 0.5));
                b += sample(plain, samplerTransform(plain, x));
            }
            b /= 16.0;
            b.rgb = mix(b.rgb, vec3(dot(b.rgb, vec3(0.299, 0.587, 0.114))), e8.x) * (1.0 - e8.z);
            c += b * min(e7.w, 1.0) * (1.0 - c.a);
        }
        return frame.z > 0.5 ? vec4(c.rgb, 1.0) : c;
    }
    """
}
