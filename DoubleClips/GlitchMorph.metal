#include <metal_stdlib>
using namespace metal;

// "Glitch morph" for the Motion panel (GlitchMorph.swift): the picture between two frames the way ffmpeg's minterpolate makes it with
// mb_size=16:search_param=400:vsbmc=0:scd=none and me_mode=bidir or bilat. A direct port of the desktop's glitch_*.frag / .vert.
//  - glitchLuma, glitchShrink, glitchAverages, glitchSearch / glitchWave: once per pair of frames, where every 16 x 16 block of either is found in the other.
//  - glitchFit: for ffmpeg's mc_mode=aobmc, how much of a block's patch counts where it lies on another block.
//  - glitchBlockVertex / Fragment: every block drawn as a soft 32 x 32 patch on its way to its match, added up.
//  - glitchResolve: the sum divided by its weight.

constexpr sampler glitchSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::none);

struct GlitchParams {
    int blocksX, blocksY;    // blocks across and down
    int row;                 // glitchSearch: the first output row of this pass
    int method;              // glitchSearch: the order of ClipOpticalFlow.Search: 0 esa, 1 tss, 2 tdls, 3 ntss, 4 fss, 5 ds, 6 hexbs (glitchWave: 7 epzs, 8 umh)
    int reach;               // glitchSearch: ffmpeg's search_param
    float alpha;             // where between A (0) and B (1) the picture is
    int wave, first;         // glitchWave: the diagonal, and the first block row it touches
    int mirror;              // 1 = me_mode=bilat: the blocks are those of the picture between, `cur` is frame A and `ref` frame B
    int adaptive;            // 1 = mc_mode=aobmc (only with mirror)
};

constant int BLOCK = 16;
constant int SMALL = 8;                    // glitchShrink makes pictures this many times smaller, for the full search
// Costs are whole numbers, 85 to one of ffmpeg's: places are often equally good, and then the first has to win on every GPU.
constant int PRICE = 64 * 85;              // ffmpeg's COST_PRED_SCALE
constant int LEVEL = 73;                   // one step of 255 is 219 / 255 of ffmpeg's video range (16 ... 235): 73 of 85
constant int WORST = 2147483647;
constant int2 SQUARE[8] = {int2(0, -1), int2(0, 1), int2(-1, 0), int2(1, 0), int2(-1, -1), int2(-1, 1), int2(1, -1), int2(1, 1)};
constant int2 DIAMOND[4] = {int2(-1, 0), int2(0, -1), int2(1, 0), int2(0, 1)};
constant int2 WIDE[8] = {int2(-2, 0), int2(-1, -1), int2(0, -2), int2(1, -1), int2(2, 0), int2(1, 1), int2(0, 2), int2(-1, 1)};
constant int2 HEXAGON[6] = {int2(-2, 0), int2(-1, -2), int2(-1, 2), int2(1, -2), int2(1, 2), int2(2, 0)};
constant int2 RING[15] = {int2(-4, -1), int2(-4, 0), int2(-4, 1), int2(-4, 2), int2(4, -2), int2(4, -1), int2(4, 0), int2(4, 1),
                          int2(4, 2), int2(-2, 3), int2(0, 4), int2(2, 3), int2(-2, -3), int2(0, -4), int2(2, -3)};      // ffmpeg skips (-4, -2)
constant int WALK = 512;                   // a search that walks step by step ends here at the latest

/// The brightness of a frame at the size the search works at. A pixel holds four: its own and those 2, 4 and 6 pixels further right, so
/// that the search compares four at once.
kernel void glitchLuma(texture2d<float, access::sample> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]])
{
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float4 four;
    for (int i = 0; i < 4; i++)
        four[i] = dot(src.sample(glitchSampler, uv + float2(float(2 * i) / float(dst.get_width()), 0.0)).rgb, float3(0.299, 0.587, 0.114));
    dst.write(four, gid);
}

/// Each pixel the average of SMALL x SMALL.
kernel void glitchShrink(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]])
{
    float sum = 0.0;
    for (int y = 0; y < SMALL; y++) for (int x = 0; x < SMALL; x++) sum += src.read(gid * uint(SMALL) + uint2(x, y)).r;
    dst.write(float4(sum / float(SMALL * SMALL)), gid);
}

inline float average(texture2d<float, access::read> src, int2 from) {
    int2 end = int2(src.get_width(), src.get_height()) - 1;
    float sum = 0.0;
    for (int y = 0; y < 4; y++) sum += dot(src.read(uint2(min(from + int2(y & 1, 2 * y), end))), float4(1.0));
    return sum / 16.0;
}

/// Four averages per pixel, of the 8 x 8 pixels right and below of it, of those 8 further right, 8 further down, and both (only of the
/// pixels the search compares).
kernel void glitchAverages(texture2d<float, access::read> src [[texture(0)]],
                           texture2d<float, access::write> dst [[texture(1)]],
                           uint2 gid [[thread_position_in_grid]])
{
    int2 from = int2(gid);
    dst.write(float4(average(src, from), average(src, from + int2(8, 0)), average(src, from + int2(0, 8)), average(src, from + int2(8, 8))), gid);
}

/// The search for one block of `cur` in `ref`. Like ffmpeg the match is measured on the 32 x 32 pixels around the block (every other
/// pixel here) and a far match pays 64 per pixel of distance. The searches differ in WHICH places they look at, and so in the
/// mistakes they make, which is the look.
struct GlitchSearch {
    texture2d<float, access::read> cur, ref, smallCur, smallRef;
    int2 home, last, lo, hi;               // the block, the last block, and where a match may be
    int2 best;
    int2 guess;                            // the motion that costs nothing extra: none, or what the neighbours do
    int bestCost;
    bool hasBoxes;                         // the averages (glitchAverages) are there: refBox, and the block's own in curBox
    texture2d<float, access::read> curBoxes, refBox;
    float4 curBox[4];
    bool isMirror;

    void look(int2 at) {
        if (at.x < lo.x || at.y < lo.y || at.x > hi.x || at.y > hi.y) return;
        int2 away = abs(at - home - guess);
        int cost = PRICE * (away.x + away.y);
        int2 c = clamp(home, int2(BLOCK / 2), last - BLOCK / 2) - BLOCK / 2;
        int2 r = clamp(at, int2(BLOCK / 2), last - BLOCK / 2) - BLOCK / 2;
        if (isMirror) {
            // me_mode=bilat: the block belongs to the picture between the two. What is this far away in A has to look like what is as
            // far away on the other side in B; near the edges of the picture both have less room.
            int2 room = min(c, last - BLOCK - c), move = clamp(at - c - BLOCK / 2, -room, room);
            r = c - move;
            c += move;
        }
        // Two patches differ by at least as much as their averages do. That rules out most places with a few reads and never a better
        // one; the 17 is for what the averages are rounded by.
        if (hasBoxes) {
            if (cost >= bestCost) return;
            if (isMirror) for (int k = 0; k < 4; k++) curBox[k] = curBoxes.read(uint2(c + int2(k & 1, k >> 1) * 16));
            float4 apart = float4(dot(abs(refBox.read(uint2(r)) - curBox[0]), float4(255.0)),
                                  dot(abs(refBox.read(uint2(r + int2(16, 0))) - curBox[1]), float4(255.0)),
                                  dot(abs(refBox.read(uint2(r + int2(0, 16))) - curBox[2]), float4(255.0)),
                                  dot(abs(refBox.read(uint2(r + int2(16, 16))) - curBox[3]), float4(255.0)));
            if (cost + max(0, int(dot(apart, float4(1.0))) - 17) * 64 * LEVEL >= bestCost) return;
        }
        for (int y = 0; y < BLOCK; y++) {
            if ((y & 3) == 0 && cost >= bestCost) return;  // already worse
            float row = 0.0;
            for (int x = 0; x < BLOCK / 4; x++) {
                int2 o = int2(8 * x + (y & 1), 2 * y);
                row += dot(abs(ref.read(uint2(r + o)) - cur.read(uint2(c + o))), float4(1.0));
            }
            cost += int(row * 255.0 + 0.5) * 4 * LEVEL;
        }
        if (cost < bestCost) {
            bestCost = cost;
            best = at;
        }
    }

    // me=tss: the 8 neighbours at half the reach, then around the best at half of that ...
    void threeStep(int stride) {
        for (int s = stride; s > 0; s >>= 1) {
            int2 from = best;
            for (int i = 0; i < 8; i++) look(from + SQUARE[i] * s);
        }
    }

    // me=tdls: a cross; the step is halved only when the middle is the best
    void logarithmic(int stride) {
        int s = stride;
        for (int guard = 0; guard < 96 && s > 0; guard++) {
            int2 from = best;
            for (int i = 0; i < 4; i++) look(from + DIAMOND[i] * s);
            if (all(from == best)) s >>= 1;
        }
    }

    // me=ntss: the three step search that also looks right next to the block first, and stops there when that is best
    void newThreeStep(int stride) {
        int2 from = best;
        for (int i = 0; i < 8; i++) look(from + SQUARE[i] * stride);
        for (int i = 0; i < 8; i++) look(from + SQUARE[i]);
        if (all(from == best)) return;
        int2 moved = abs(from - best);
        if (moved.x <= 1 && moved.y <= 1) {
            from = best;
            for (int i = 0; i < 8; i++) look(from + SQUARE[i]);
            return;
        }
        threeStep(stride >> 1);
    }

    // me=fss: the 8 places two pixels away, on from the best of them until the middle is; then the same one pixel away
    void fourStep() {
        int s = 2;
        for (int guard = 0; guard < WALK && s > 0; guard++) {
            int2 from = best;
            for (int i = 0; i < 8; i++) look(from + SQUARE[i] * s);
            if (all(from == best)) s >>= 1;
        }
    }

    // me=epzs, and the end of ds and hexbs: a cross of one pixel, once or for as long as it finds something better
    void cross1(int times) {
        for (int guard = 0; guard < times; guard++) {
            int2 from = best;
            for (int i = 0; i < 4; i++) look(from + DIAMOND[i]);
            if (all(from == best)) return;
        }
    }

    // me=ds: walks with a diamond two pixels wide
    void diamond() {
        for (int guard = 0; guard < WALK; guard++) {
            int2 from = best;
            for (int i = 0; i < 8; i++) look(from + WIDE[i]);
            if (all(from == best)) break;
        }
        cross1(1);
    }

    // me=hexbs: walks with a hexagon
    void hexagon() {
        for (int guard = 0; guard < WALK; guard++) {
            int2 from = best;
            for (int i = 0; i < 6; i++) look(from + HEXAGON[i]);
            if (all(from == best)) break;
        }
        cross1(1);
    }

    // The rest of me=umh: a wide cross (twice as far sideways as up and down), the places around its best, ever larger rings around the
    // best of those, then a hexagon that walks.
    void unevenRings(int reach) {
        int2 from = best;
        for (int d = 1; d <= reach; d += 2) {
            look(from - int2(d, 0));
            look(from + int2(d, 0));
            if (d <= reach / 2) {
                look(from - int2(0, d));
                look(from + int2(0, d));
            }
        }
        int2 end = min(best + 2, hi);
        for (int y = max(lo.y, best.y - 2); y <= end.y; y++)
            for (int x = max(lo.x, best.x - 2); x <= end.x; x++) look(int2(x, y));     // best may move on the way: as in ffmpeg
        from = best;
        int2 off = abs(from - home - guess);
        for (int d = 1; d <= reach / 4; d++) {
            if (PRICE * (4 * d - off.x - off.y) >= bestCost) break;     // from here on the distance alone costs more
            for (int i = 0; i < 15; i++) look(from + RING[i] * d);
        }
        hexagon();
    }

    // me=esa: every place. On the 8 times smaller pictures (at full size that is hours of work, also for ffmpeg), then narrowed down
    // to the pixel at full size.
    void everywhere() {
        int2 sHome = home / SMALL, sLast = last / SMALL;
        int2 sLo = lo / SMALL, sHi = hi / SMALL;
        int2 c = clamp(sHome, int2(1), sLast - 1) - 1;
        float block[16];
        for (int k = 0; k < 16; k++) block[k] = smallCur.read(uint2(c + int2(k & 3, k >> 2))).r;
        int least = WORST;
        int2 found = sHome;
        for (int y = sLo.y; y <= sHi.y; y++) {
            for (int x = sLo.x; x <= sHi.x; x++) {
                int2 at = int2(x, y);
                int2 away = abs(at - sHome);
                int cost = PRICE * SMALL * (away.x + away.y);
                int2 r = clamp(at, int2(1), sLast - 1) - 1, move = int2(0);
                if (isMirror) {
                    int2 room = min(c, sLast - 2 - c);
                    move = clamp(at - c - 1, -room, room);
                    r = c - move;
                }
                for (int k = 0; k < 16; k++) {
                    if ((k & 3) == 0 && cost >= least) break;
                    float here = isMirror ? smallCur.read(uint2(c + move + int2(k & 3, k >> 2))).r : block[k];
                    cost += int(abs(smallRef.read(uint2(r + int2(k & 3, k >> 2))).r - here) * 255.0 + 0.5) * SMALL * SMALL * LEVEL;
                }
                if (cost < least) {
                    least = cost;
                    found = at;
                }
            }
        }
        int stay = bestCost;               // not moving, measured at full size
        bestCost = WORST;
        look(found * SMALL);
        threeStep(SMALL / 2);
        if (stay <= bestCost) best = home;
    }
};

/// One output pixel per block: how far away its best match is, in pixels of the search's picture.
kernel void glitchSearch(texture2d<float, access::read> cur [[texture(0)]],
                         texture2d<float, access::read> ref [[texture(1)]],
                         texture2d<float, access::read> smallCur [[texture(2)]],
                         texture2d<float, access::read> smallRef [[texture(3)]],
                         texture2d<float, access::write> motion [[texture(4)]],
                         constant GlitchParams &prm [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]])
{
    GlitchSearch s;
    s.cur = cur; s.ref = ref; s.smallCur = smallCur; s.smallRef = smallRef;
    s.home = int2(gid) * BLOCK;
    s.last = (int2(prm.blocksX, prm.blocksY) - 1) * BLOCK;
    s.lo = max(int2(0), s.home - prm.reach);
    s.hi = min(s.last, s.home + prm.reach);
    s.best = s.home;
    s.guess = int2(0);
    s.bestCost = WORST;
    s.hasBoxes = false;
    s.curBoxes = cur; s.refBox = ref;
    s.isMirror = prm.mirror == 1;
    s.look(s.home);
    if (s.bestCost > 0) {
        int stride = (prm.reach + 1) / 2;
        if (prm.method == 0) s.everywhere();
        else if (prm.method == 2) s.logarithmic(stride);
        else if (prm.method == 3) s.newThreeStep(stride);
        else if (prm.method == 4) s.fourStep();
        else if (prm.method == 5) s.diamond();
        else if (prm.method == 6) s.hexagon();
        else s.threeStep(stride);
    }
    motion.write(float4(float2(s.best - s.home), 0.0, 1.0), uint2(gid.x, gid.y + uint(prm.row)));
}

inline int2 middle(int2 a, int2 b, int2 c) { return max(min(a, b), min(max(a, b), c)); }

/// me=epzs: a block tries what its left, upper and upper right neighbours found and walks on from the best of that, so one block's mistake
/// spreads over the picture. Those have to be done first: one dispatch per diagonal of blocks (x + 2 y = wave), one thread per block.
/// ffmpeg also tries what the frame before found. Not here: a picture would then depend on where playing started.
/// me=umh begins the same, and then looks around much further.
kernel void glitchWave(texture2d<float, access::read> cur [[texture(0)]],
                       texture2d<float, access::read> ref [[texture(1)]],
                       texture2d<float, access::write> motion [[texture(2)]],
                       texture2d<float, access::read> curBox [[texture(3)]],
                       texture2d<float, access::read> refBox [[texture(4)]],
                       constant GlitchParams &prm [[buffer(0)]],
                       device int2 *found [[buffer(1)]],
                       uint index [[thread_position_in_grid]])
{
    int y = prm.first + int(index), x = prm.wave - 2 * y;
    GlitchSearch s;
    s.cur = cur; s.ref = ref; s.smallCur = cur; s.smallRef = ref;     // the small ones are for the full search only
    s.home = int2(x, y) * BLOCK;
    s.last = (int2(prm.blocksX, prm.blocksY) - 1) * BLOCK;
    s.lo = max(int2(0), s.home - prm.reach);
    s.hi = min(s.last, s.home + prm.reach);
    s.best = s.home;
    s.bestCost = WORST;
    s.hasBoxes = true;
    s.curBoxes = curBox; s.refBox = refBox;
    s.isMirror = prm.mirror == 1;
    int2 c = clamp(s.home, int2(BLOCK / 2), s.last - BLOCK / 2) - BLOCK / 2;
    for (int k = 0; k < 4; k++) s.curBox[k] = curBox.read(uint2(c + int2(k & 1, k >> 1) * 16));
    int at = x + (y + prm.row) * prm.blocksX;
    bool isLeft = x > 0, isTop = y > 0, isRight = isTop && x + 1 < prm.blocksX;
    bool isCorner = prm.method == 8 && isLeft && isTop && !isRight;    // umh takes the top left one where there is no top right one
    int2 left = isLeft ? found[at - 1] : int2(0);
    int2 top = isTop ? found[at - prm.blocksX] : int2(0);
    int2 right = isRight ? found[at - prm.blocksX + 1] : isCorner ? found[at - prm.blocksX - 1] : int2(0);
    // the middle one of three, a missing one counts as standing still; a single one as it is
    s.guess = int(isLeft) + int(isTop) + int(isRight) == 1 ? left + top + right : middle(left, top, right);
    s.look(s.home + s.guess);
    s.look(s.home);
    if (isLeft) s.look(s.home + left);
    if (isTop) s.look(s.home + top);
    if (isRight || isCorner) s.look(s.home + right);
    if (prm.method == 8) s.unevenRings(prm.reach);
    else s.cross1(WALK);
    found[at] = s.best - s.home;
    motion.write(float4(float2(s.best - s.home), 0.0, 1.0), uint2(x, y + prm.row));
}

/// How different A and B are where that motion leads to from the block, on its own 16 x 16 pixels.
inline int glitchApart(texture2d<float, access::read> a, texture2d<float, access::read> b, int2 blocks, int2 block, int2 motion) {
    int2 home = block * BLOCK, room = min(home, (blocks - 1) * BLOCK - home), move = clamp(motion, -room, room);
    int sum = 0;
    for (int y = 0; y < BLOCK; y++) {
        float row = 0.0;
        for (int x = 0; x < 4; x++) {
            int2 o = int2((x & 1) + (x >> 1) * 8, y);
            row += dot(abs(a.read(uint2(home + move + o)) - b.read(uint2(home - move + o))), float4(1.0));
        }
        sum += int(row * 255.0 + 0.5);
    }
    return sum * LEVEL + PRICE * (abs(motion.x) + abs(motion.y));
}

/// ffmpeg's mc_mode=aobmc: how well the motion of a block suits the blocks around it. 3 x 3 output pixels per block, one for each block
/// next to it (the middle is the block itself): the outer part of the block's patch counts that much there. 1 = it suits the other
/// block at least as well as that one's own motion, less = the other one's own suits it better.
kernel void glitchFit(texture2d<float, access::read> a [[texture(0)]],
                      texture2d<float, access::read> b [[texture(1)]],
                      texture2d<float, access::read> motion [[texture(2)]],
                      texture2d<float, access::write> dst [[texture(3)]],
                      constant GlitchParams &prm [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]])
{
    int2 at = int2(gid), blocks = int2(prm.blocksX, prm.blocksY), block = at / 3, other = block + at - block * 3 - 1;
    if (all(other == block) || any(other < 0) || any(other >= blocks)) {
        dst.write(float4(1.0), gid);
        return;
    }
    int mine = glitchApart(a, b, blocks, other, int2(motion.read(uint2(block)).xy));
    int own = glitchApart(a, b, blocks, other, int2(motion.read(uint2(other)).xy));
    if (own >= mine) {
        dst.write(float4(1.0), gid);
        return;
    }
    // own / mine in steps of 1 / 1024, in whole numbers so that every GPU rounds the same
    int share = 0;
    for (int i = 0; i < 10; i++) {
        own *= 2;
        share *= 2;
        if (own >= mine) {
            own -= mine;
            share++;
        }
    }
    dst.write(float4(float(share) / 1024.0), gid);
}

struct GlitchPatch {
    float4 position [[position]];
    float2 corner;
    float2 uv;
    float2 move [[flat]];                  // from B to A, in picture sizes
    int2 fit [[flat]];                     // the first of the block's 3 x 3 pixels of glitchFit
};

/// One 32 x 32 patch per block and direction, moved to where the block is at the new frame's moment (ffmpeg's bidirectional_obmc). The
/// first half of the instances are frame B's blocks on their way back to A, the second half frame A's on their way to B. With `mirror` there is
/// one patch per block, and it stays where it is.
vertex GlitchPatch glitchBlockVertex(uint vertexID [[vertex_id]], uint instance [[instance_id]],
                                     texture2d<float, access::read> motion [[texture(0)]],
                                     constant GlitchParams &prm [[buffer(0)]])
{
    int count = prm.blocksX * prm.blocksY;
    int forward = int(instance) / count;
    int i = int(instance) - forward * count;
    int2 b = int2(i % prm.blocksX, i / prm.blocksX);
    float2 move = motion.read(uint2(b + int2(0, forward * prm.blocksY))).xy;
    float part = forward == 1 ? prm.alpha : 1.0 - prm.alpha;
    if (prm.mirror == 1) {
        move *= 2.0;                       // as far again on the other side
        part = 0.0;
        forward = 0;
    }
    float2 size = float2(prm.blocksX, prm.blocksY) * float(BLOCK);
    GlitchPatch out;
    out.fit = b * 3;
    out.corner = float2(float(vertexID & 1), float(vertexID >> 1));
    out.uv = (float2(b) * float(BLOCK) - float(BLOCK) * 0.5 + trunc(move * part) + out.corner * float(BLOCK) * 2.0) / size;
    out.move = (forward == 1 ? -move : move) / size;
    out.position = float4(out.uv.x * 2.0 - 1.0, 1.0 - out.uv.y * 2.0, 0.0, 1.0);
    return out;
}

/// A patch of both frames pulled along the motion, fading out towards its edges (the overlapped block weights of mc_mode=obmc). With
/// `adaptive` its outer quarters count as much as they suit the block they lie on.
fragment float4 glitchBlockFragment(GlitchPatch in [[stage_in]],
                                    texture2d<float, access::sample> a [[texture(0)]],
                                    texture2d<float, access::sample> b [[texture(1)]],
                                    texture2d<float, access::read> fit [[texture(2)]],
                                    constant GlitchParams &prm [[buffer(0)]])
{
    float2 fade = 1.0 - abs(2.0 * in.corner - 1.0);
    float weight = fade.x * fade.y;
    if (prm.adaptive == 1) weight *= fit.read(uint2(in.fit + (clamp(int2(in.corner * 4.0), 0, 3) + 1) / 2)).r;
    float3 fromA = a.sample(glitchSampler, in.uv + prm.alpha * in.move).rgb;
    float3 fromB = b.sample(glitchSampler, in.uv - (1.0 - prm.alpha) * in.move).rgb;
    return float4(mix(fromA, fromB, prm.alpha) * weight, weight);
}

/// The added up patches divided by their weight; where every block has moved away, the plain mix.
kernel void glitchResolve(texture2d<float, access::read> sum [[texture(0)]],
                          texture2d<float, access::read> a [[texture(1)]],
                          texture2d<float, access::read> b [[texture(2)]],
                          texture2d<float, access::write> dst [[texture(3)]],
                          constant GlitchParams &prm [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]])
{
    float4 s = sum.read(gid);
    float4 plain = mix(a.read(gid), b.read(gid), prm.alpha);
    dst.write(float4(s.a > 0.0005 ? s.rgb / s.a : plain.rgb, plain.a), gid);
}
