#include <metal_stdlib>
using namespace metal;

// Optical flow + motion blur for the Motion panel (EditingView+Motion.swift). A direct port of the desktop's GLSL passes
// (opticalflow_down / search / lk / median / compose .frag, motionblur_streak.frag), as compute kernels: one thread per output pixel.
// Per pair of frames, once: a Gaussian pyramid of both frames (flowDown; NOT generateMipmaps: the plain 2 x 2 averages of mipmaps
// let patterns finer than two pixels through as noise at the coarse levels, and the search then locks onto the wrong bar of a
// keyboard, a grille, fabric). Per picture: the coarsest level is a block match (flowSearch), every finer level starts from the
// median of the coarser one (flowSearch with radius 0) and is improved by Lucas-Kanade steps (flowLK), each followed by a median
// of the motion (flowMedian); flowCompose then pulls A forward and B back, with a cross-fade where the match can't be trusted.
// The flow textures are RGBA16F: RG = displacement d (A -> B, in that level's pixels), B = matching cost, A = contrast of the block.

constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::none);

struct SearchParams {
    int median;      // 1 = the start is the median of the coarser flow around the pixel
    int hasPrev;
    int radius;      // candidates: start + step * (i, j), i and j from -radius to +radius
    int win;         // the block reaches win pixels each side of the pixel
    int stride;      // ... and is sampled every stride pixels
    float alpha;     // where between A (0) and B (1) the picture to be made is
    float step;
    float bias;      // cost added per pixel a candidate moves away from the start
};

struct LKParams {
    float alpha;
    int win;
    float lambda;    // the pull towards no change, relative to the block's gradient energy
    float maxStep;   // the most d may change in one step, in this level's pixels
};

struct DownParams {
    int horizontal;  // 1 = halve X, 0 = halve Y
};

struct ComposeParams {
    float alpha;
    float costLo;
    float costHi;
    float incLo;
    float incHi;
    float ratioLo;
    float ratioHi;
    float tapGap;
    float plain;     // 1 = frame blending: always the plain mix
};

struct StreakParams {
    float length;    // 0 ... 1: how much of the frame-to-frame motion the exposure covers
    int direction;   // 0 both, 1 forward, 2 backward
    float blend;     // 0 ... 1: the sharp picture mixed back in (the last pass only)
    float costLo;
    float costHi;
    int maxTaps;
};

// (2 * win / stride + 1) squared must not be more than this
constant int MAX_SAMPLES = 64;

static inline float lumaOf(float3 c) {
    return dot(c, float3(0.299, 0.587, 0.114));
}

// One half-size step of the Gaussian pyramid, X or Y: the 6 tap binomial filter (1 5 10 10 5 1) / 32 centred between two source pixels.
kernel void flowDown(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     constant DownParams &prm [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int2 c = int2(gid);
    int2 sz = int2(int(src.get_width()), int(src.get_height()));
    const float w[6] = {1.0, 5.0, 10.0, 10.0, 5.0, 1.0};
    float4 sum = float4(0.0);
    for (int i = 0; i < 6; i++) {
        int2 q = prm.horizontal == 1 ? int2(2 * c.x - 2 + i, c.y) : int2(c.x, 2 * c.y - 2 + i);
        q = clamp(q, int2(0), sz - 1);
        sum += w[i] * src.read(uint2(q));
    }
    dst.write(sum / 32.0, gid);
}

// The coarsest level's block match (the big jumps), and with radius 0 the start of a finer level: the median of the coarser flow
// around the pixel, so one wrong block does not seed the next level with its mistake. The match is symmetric at the new frame's own
// pixels (no holes): the block around p - alpha * d in A against the one around p + (1 - alpha) * d in B. The cost is the mean
// absolute luma difference over the block AFTER taking out its average difference, so a fade or an exposure change doesn't pull the
// match away from the real motion. texA / texB are this level's pictures (the Gaussian pyramid), read at their own size.
kernel void flowSearch(texture2d<float, access::sample> texA [[texture(0)]],
                       texture2d<float, access::sample> texB [[texture(1)]],
                       texture2d<float, access::sample> texPrev [[texture(2)]],
                       texture2d<float, access::write> outFlow [[texture(3)]],
                       constant SearchParams &prm [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]])
{
    uint w = outFlow.get_width(), h = outFlow.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 size = float2(float(w), float(h));
    float2 p = float2(float(gid.x), float(gid.y)) + 0.5;
    float2 start = float2(0.0);
    if (prm.hasPrev == 1) {
        float2 prevSize = float2(float(texPrev.get_width()), float(texPrev.get_height()));
        float2 scale = size / prevSize;
        if (prm.median == 1) {
            float2 px = 1.0 / prevSize;
            float2 q = p / size;
            float xs[9], ys[9];
            int n9 = 0;
            for (int j = -1; j <= 1; j++) {
                for (int i = -1; i <= 1; i++) {
                    float2 v = texPrev.sample(linearSampler, q + float2(float(i), float(j)) * px, level(0)).xy;
                    xs[n9] = v.x;
                    ys[n9] = v.y;
                    n9++;
                }
            }
            for (int a = 0; a < 5; a++) {
                for (int b = a + 1; b < 9; b++) {
                    if (xs[b] < xs[a]) { float t = xs[a]; xs[a] = xs[b]; xs[b] = t; }
                    if (ys[b] < ys[a]) { float t = ys[a]; ys[a] = ys[b]; ys[b] = t; }
                }
            }
            start = float2(xs[4], ys[4]) * scale;
        } else {
            start = texPrev.sample(linearSampler, p / size, level(0)).xy * scale;
        }
    }
    float best = 1e9;
    float2 bestD = start;
    float diffs[MAX_SAMPLES];
    for (int j = -prm.radius; j <= prm.radius; j++) {
        for (int i = -prm.radius; i <= prm.radius; i++) {
            float2 off = prm.step * float2(float(i), float(j));
            float2 d = start + off;
            float2 pa = p - prm.alpha * d;
            float2 pb = p + (1.0 - prm.alpha) * d;
            int n = 0;
            for (int y = -prm.win; y <= prm.win; y += prm.stride) {
                for (int x = -prm.win; x <= prm.win; x += prm.stride) {
                    float2 o = float2(float(x), float(y));
                    float a = lumaOf(texA.sample(linearSampler, (pa + o) / size, level(0)).rgb);
                    float b = lumaOf(texB.sample(linearSampler, (pb + o) / size, level(0)).rgb);
                    if (n < MAX_SAMPLES) {
                        diffs[n] = a - b;
                        n++;
                    }
                }
            }
            float mean = 0.0;
            for (int k = 0; k < n; k++) mean += diffs[k];
            mean /= float(n);
            float sad = 0.0;
            for (int k = 0; k < n; k++) sad += abs(diffs[k] - mean);
            float cost = sad / float(n) + prm.bias * length(off);
            if (cost < best) {
                best = cost;
                bestD = d;
            }
        }
    }
    // the contrast of frame A's block where the best match was found
    float2 pa0 = p - prm.alpha * bestD;
    float sumA = 0.0;
    int m = 0;
    for (int y = -prm.win; y <= prm.win; y += prm.stride) {
        for (int x = -prm.win; x <= prm.win; x += prm.stride) {
            if (m < MAX_SAMPLES) {
                diffs[m] = lumaOf(texA.sample(linearSampler, (pa0 + float2(float(x), float(y))) / size, level(0)).rgb);
                sumA += diffs[m];
                m++;
            }
        }
    }
    float meanA = sumA / float(m);
    float contrast = 0.0;
    for (int k = 0; k < m; k++) contrast += abs(diffs[k] - meanA);
    outFlow.write(float4(bestD, best, contrast / float(m)), gid);
}

static inline float lumaAt(texture2d<float, access::sample> t, float2 pos, float2 size) {
    return lumaOf(t.sample(linearSampler, pos / size, level(0)).rgb);
}

// One Lucas-Kanade step: improves the motion d of every pixel. The block around p - alpha * d in A and the block around
// p + (1 - alpha) * d in B should be the same picture; the pictures' own gradients say how far d has to move for them to be (a 2 x 2
// least squares over the block, plus a little pull towards "no change" so a flat block or a single straight edge does not make it
// jump, and pixels that match badly counting less). It has no "best of many" to take one repeat of a pattern for the next: it moves
// to the nearest match, from where the coarser level left it. Output: RG = new d, B = mean |difference| of the blocks at the old d,
// A = contrast of frame A's block.
kernel void flowLK(texture2d<float, access::sample> texA [[texture(0)]],
                   texture2d<float, access::sample> texB [[texture(1)]],
                   texture2d<float, access::read> flowIn [[texture(2)]],
                   texture2d<float, access::write> outFlow [[texture(3)]],
                   constant LKParams &prm [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]])
{
    uint w = outFlow.get_width(), h = outFlow.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 size = float2(float(texA.get_width()), float(texA.get_height()));
    float2 p = float2(float(gid.x), float(gid.y)) + 0.5;
    float2 d = flowIn.read(gid).xy;
    float h00 = 0.0, h01 = 0.0, h11 = 0.0, b0 = 0.0, b1 = 0.0, sad = 0.0, sumA = 0.0, energy = 0.0;
    int n = 0;
    for (int y = -prm.win; y <= prm.win; y++) {
        for (int x = -prm.win; x <= prm.win; x++) {
            float2 o = float2(float(x), float(y));
            float2 pa = p - prm.alpha * d + o;
            float2 pb = p + (1.0 - prm.alpha) * d + o;
            float a = lumaAt(texA, pa, size);
            float b = lumaAt(texB, pb, size);
            float2 ga = 0.5 * float2(lumaAt(texA, pa + float2(1.0, 0.0), size) - lumaAt(texA, pa - float2(1.0, 0.0), size),
                                     lumaAt(texA, pa + float2(0.0, 1.0), size) - lumaAt(texA, pa - float2(0.0, 1.0), size));
            float2 gb = 0.5 * float2(lumaAt(texB, pb + float2(1.0, 0.0), size) - lumaAt(texB, pb - float2(1.0, 0.0), size),
                                     lumaAt(texB, pb + float2(0.0, 1.0), size) - lumaAt(texB, pb - float2(0.0, 1.0), size));
            float2 g = (1.0 - prm.alpha) * gb + prm.alpha * ga;
            float r = b - a;
            float wt = 1.0 / sqrt(r * r + 0.0004);          // robust: a pixel that doesn't match counts less
            h00 += wt * g.x * g.x;
            h01 += wt * g.x * g.y;
            h11 += wt * g.y * g.y;
            b0 += wt * g.x * r;
            b1 += wt * g.y * r;
            sad += abs(r);
            sumA += a;
            energy += wt * dot(g, g);
            n++;
        }
    }
    float lam = prm.lambda * (energy / float(n)) + 1e-5 * float(n);
    h00 += lam;
    h11 += lam;
    float det = h00 * h11 - h01 * h01;
    float2 delta = float2(0.0);
    if (abs(det) > 1e-12) delta = -float2(h11 * b0 - h01 * b1, -h01 * b0 + h00 * b1) / det;
    float len = length(delta);
    if (len > prm.maxStep) delta *= prm.maxStep / len;
    float meanA = sumA / float(n);
    float contrast = 0.0;
    for (int y = -prm.win; y <= prm.win; y++) {
        for (int x = -prm.win; x <= prm.win; x++) {
            contrast += abs(lumaAt(texA, p - prm.alpha * d + float2(float(x), float(y)), size) - meanA);
        }
    }
    outFlow.write(float4(d + delta, sad / float(n), contrast / float(n)), gid);
}

// Every pixel's motion becomes the median of the motion of the 3 x 3 pixels around it (X and Y each on their own), so a pixel that
// went its own way is brought back to what its neighbours do. The cost and contrast channels pass through.
kernel void flowMedian(texture2d<float, access::read> flowIn [[texture(0)]],
                       texture2d<float, access::write> outFlow [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outFlow.get_width() || gid.y >= outFlow.get_height()) return;
    int2 c = int2(gid);
    int2 sz = int2(int(flowIn.get_width()), int(flowIn.get_height()));
    float xs[9], ys[9];
    int n = 0;
    float2 zw = flowIn.read(gid).zw;
    for (int j = -1; j <= 1; j++) {
        for (int i = -1; i <= 1; i++) {
            float2 v = flowIn.read(uint2(clamp(c + int2(i, j), int2(0), sz - 1))).xy;
            xs[n] = v.x;
            ys[n] = v.y;
            n++;
        }
    }
    for (int a = 0; a < 5; a++) {
        for (int b = a + 1; b < 9; b++) {
            if (xs[b] < xs[a]) { float t = xs[a]; xs[a] = xs[b]; xs[b] = t; }
            if (ys[b] < ys[a]) { float t = ys[a]; ys[a] = ys[b]; ys[b] = t; }
        }
    }
    outFlow.write(float4(xs[4], ys[4], zw), gid);
}

// The new frame: A pulled forward and B pulled back along the motion, mixed by alpha. A plain cross-fade of A and B instead
//  - where the match is bad (cost against the block's contrast),
//  - where the motion jumps from one pixel of the flow to the next,
//  - and where, looked at in full detail, the two pulled pictures agree no better than the two frames do with no motion at all
//    (a wrong match on repeating bars looks right once blurred, but the bars then don't line up).
kernel void flowCompose(texture2d<float, access::sample> texA [[texture(0)]],
                        texture2d<float, access::sample> texB [[texture(1)]],
                        texture2d<float, access::sample> flow [[texture(2)]],
                        texture2d<float, access::write> outColor [[texture(3)]],
                        constant ComposeParams &prm [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]])
{
    uint w = outColor.get_width(), h = outColor.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(float(gid.x), float(gid.y)) + 0.5) / float2(float(w), float(h));
    float4 f = flow.sample(linearSampler, uv);
    float2 flowSize = float2(float(flow.get_width()), float(flow.get_height()));
    float2 duv = f.xy / flowSize;
    float4 a = texA.sample(linearSampler, uv - prm.alpha * duv, level(0));
    float4 b = texB.sample(linearSampler, uv + (1.0 - prm.alpha) * duv, level(0));
    float4 warped = mix(a, b, prm.alpha);
    float4 plain = mix(texA.sample(linearSampler, uv, level(0)), texB.sample(linearSampler, uv, level(0)), prm.alpha);
    float2 px = 1.0 / flowSize;
    float jump = max(max(length(flow.sample(linearSampler, uv + float2(px.x, 0.0)).xy - f.xy),
                         length(flow.sample(linearSampler, uv - float2(px.x, 0.0)).xy - f.xy)),
                     max(length(flow.sample(linearSampler, uv + float2(0.0, px.y)).xy - f.xy),
                         length(flow.sample(linearSampler, uv - float2(0.0, px.y)).xy - f.xy)));
    float bad = max(smoothstep(prm.costLo, prm.costHi, f.z / (f.w + 0.015)), smoothstep(prm.incLo, prm.incHi, jump));
    float2 tx = prm.tapGap / float2(float(texA.get_width()), float(texA.get_height()));
    float resWarped = 0.0, resPlain = 0.0;
    for (int j = -1; j <= 1; j++) {
        for (int i = -1; i <= 1; i++) {
            float2 o = float2(float(i), float(j)) * tx;
            resWarped += abs(lumaOf(texA.sample(linearSampler, uv + o - prm.alpha * duv, level(0)).rgb)
                             - lumaOf(texB.sample(linearSampler, uv + o + (1.0 - prm.alpha) * duv, level(0)).rgb));
            resPlain += abs(lumaOf(texA.sample(linearSampler, uv + o, level(0)).rgb)
                            - lumaOf(texB.sample(linearSampler, uv + o, level(0)).rgb));
        }
    }
    bad = max(bad, smoothstep(prm.ratioLo, prm.ratioHi, resWarped / (resPlain + 0.04)));
    outColor.write(mix(warped, plain, max(bad, prm.plain)), gid);
}

// Motion blur, one pass: the picture smeared along the way things move. A moving object seen over a time t after the frame is the
// picture shifted by t * d, so the smear is the average of the picture at p - t * d for t over the exposure:
//   Both     t from -0.5 to +0.5      Forward  t from 0 to +1      Backward  t from -1 to 0
// Where the match was bad the flow is not trusted and the pixel is left alone, so noise doesn't draw streaks.
kernel void motionStreak(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::sample> sharp [[texture(1)]],
                         texture2d<float, access::sample> flow [[texture(2)]],
                         texture2d<float, access::write> outColor [[texture(3)]],
                         constant StreakParams &prm [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]])
{
    uint w = outColor.get_width(), h = outColor.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 size = float2(float(w), float(h));
    float2 uv = (float2(float(gid.x), float(gid.y)) + 0.5) / size;
    float4 f = flow.sample(linearSampler, uv);
    float2 duv = f.xy / float2(float(flow.get_width()), float(flow.get_height()));
    float trust = 1.0 - smoothstep(prm.costLo, prm.costHi, f.z / (f.w + 0.015));
    float2 s = duv * prm.length * trust;
    float lengthPx = length(s * size);

    float t0 = -0.5, t1 = 0.5;
    if (prm.direction == 1) { t0 = 0.0; t1 = 1.0; }
    else if (prm.direction == 2) { t0 = -1.0; t1 = 0.0; }

    int taps = clamp(int(ceil(lengthPx)) + 1, 1, prm.maxTaps);   // about one tap per pixel of streak
    float4 sum = float4(0.0);
    for (int i = 0; i < taps; i++) {
        float t = mix(t0, t1, (float(i) + 0.5) / float(taps));
        sum += src.sample(linearSampler, uv - t * s, level(0));
    }
    float4 smeared = sum / float(taps);
    outColor.write(mix(smeared, sharp.sample(linearSampler, uv, level(0)), prm.blend), gid);
}
