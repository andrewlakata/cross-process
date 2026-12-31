// Metal source for the pipeline, compiled at runtime. `swift build` does not
// compile .metal files, so the kernels live here as a string; they move to a
// precompiled library when the Xcode app target exists.
//
// Parameter structs must match their Swift twins in ColorPipeline.swift
// field for field.

let shaderSource = """
#include <metal_stdlib>
using namespace metal;

// The color filter as a 6x6 tile, which an X-Trans sensor's pattern fills
// and a Bayer sensor's 2x2 repeats in exactly, so one lookup serves both.
struct Pattern {
    uchar color[36];    // 0 R, 1 G, 2 B
    float black[36];    // black level
    float invRange[36]; // 1 / (white - black)
    float wb[36];       // white balance multiplier
};

inline uint site(uint x, uint y) { return (y % 6) * 6 + x % 6; }

struct PrepareParams {
    uint width; uint height; uint pad0; uint pad1;
    float clipFraction; float maxValue; float clippedValue; float pad4;
};

// Raw photosites to normalized, white-balanced values, and a mask of the
// photosites where the sensor saturated. Clipped photosites start neutral at
// clippedValue. With highlight recovery off that is 1.0 (the lowest channel's
// clip level) and every value is capped there, so highlights stay neutral.
// With it on, unclipped values above 1.0 are kept, since they are real data,
// and clippedValue is the highest channel's clip level: where every channel
// saturated, each is at least its own clip level, so that is the darkest
// neutral the sensor allows.
kernel void prepare_cfa(device const ushort *raw [[buffer(0)]],
                        device float *out [[buffer(1)]],
                        device uchar *mask [[buffer(2)]],
                        constant PrepareParams &p [[buffer(3)]],
                        constant Pattern &pat [[buffer(4)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint i = gid.y * p.width + gid.x;
    uint s = site(gid.x, gid.y);
    float n = (float(raw[i]) - pat.black[s]) * pat.invRange[s];
    bool clipped = n >= p.clipFraction;
    mask[i] = clipped ? 1 : 0;
    out[i] = clipped ? p.clippedValue : min(max(n, 0.0f) * pat.wb[s], p.maxValue);
}

struct HighlightParams {
    uint width; uint height; uint tilesX; uint tilesY;
    uint tileSize; float minLevel;
    float floorScale;   // a clipped photosite is at least its multiplier times this
    float pad3;
};

inline int mirror(int v, int n) { return v < 0 ? -v : (v >= n ? 2 * n - 2 - v : v); }

// Mean of each channel's unclipped photosites in the 3x3 around (x, y);
// a channel with none gets -1.
inline float3 unclipped_means(device const float *v, device const uchar *mask,
                              int x, int y, constant HighlightParams &p, constant Pattern &pat) {
    float3 sum = 0, cnt = 0;
    int w = int(p.width), h = int(p.height);
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int xx = mirror(x + dx, w), yy = mirror(y + dy, h);
            uint j = uint(yy) * p.width + uint(xx);
            if (mask[j]) continue;
            uint c = pat.color[site(uint(xx), uint(yy))];
            sum[c] += v[j];
            cnt[c] += 1;
        }
    }
    return select(sum / max(cnt, 1.0f), float3(-1), cnt == 0);
}

// For each channel c and each other channel o, the log of value_c / mean_o,
// summed per tile over unclipped photosites near clipped ones, and how many
// there were; plus the number of clipped photosites. One thread per photosite,
// reduced across each SIMD group (whose row segment normally lies in one tile)
// before touching the shared totals.
// sums/counts[tile*9 + c*3+o]; counts[tiles*9]: clipped photosites.
kernel void hl_stats(device const float *v [[buffer(0)]],
                     device const uchar *mask [[buffer(1)]],
                     device atomic_float *sums [[buffer(2)]],
                     device atomic_uint *counts [[buffer(3)]],
                     constant HighlightParams &p [[buffer(4)]],
                     constant Pattern &pat [[buffer(5)]],
                     uint2 gid [[thread_position_in_grid]],
                     uint lane [[thread_index_in_simdgroup]]) {
    bool inside = gid.x < p.width && gid.y < p.height;
    uint2 at = min(gid, uint2(p.width - 1, p.height - 1));
    uint tile = (at.y / p.tileSize) * p.tilesX + at.x / p.tileSize;
    float3 logs = 0;          // indexed by o
    uint own = pat.color[site(at.x, at.y)], isClipped = 0;
    bool use = false;
    if (inside) {
        int x = int(gid.x), y = int(gid.y), w = int(p.width), h = int(p.height);
        uint i = gid.y * p.width + gid.x;
        if (mask[i]) {
            isClipped = 1;
        } else if (v[i] >= p.minLevel) {
            bool nearClip = false;
            // 5x5, so same-color photosites (two apart) count as neighbors.
            for (int dy = -2; dy <= 2 && !nearClip; dy++) {
                for (int dx = -2; dx <= 2; dx++) {
                    if (mask[uint(mirror(y + dy, h)) * p.width + uint(mirror(x + dx, w))]) { nearClip = true; break; }
                }
            }
            if (nearClip) {
                float3 m = unclipped_means(v, mask, x, y, p, pat);
                for (uint o = 0; o < 3; o++) {
                    if (o != own && m[o] > 1e-4f) logs[o] = log(v[i] / m[o]);
                }
                use = true;
            }
        }
    }
    uint tiles = p.tilesX * p.tilesY;
    uint clippedTotal = simd_sum(isClipped);
    if (lane == 0 && clippedTotal > 0) atomic_fetch_add_explicit(&counts[tiles * 9], clippedTotal, memory_order_relaxed);
    bool oneTile = simd_all(tile == simd_broadcast_first(tile));
    for (uint c = 0; c < 3; c++) {
        for (uint o = 0; o < 3; o++) {
            if (c == o) continue;
            bool mine = use && own == c && logs[o] != 0;
            uint k = c * 3 + o;
            if (oneTile) {
                float s = simd_sum(mine ? logs[o] : 0.0f);
                uint n = simd_sum(mine ? 1u : 0u);
                if (lane == 0 && n > 0) {
                    atomic_fetch_add_explicit(&sums[tile * 9 + k], s, memory_order_relaxed);
                    atomic_fetch_add_explicit(&counts[tile * 9 + k], n, memory_order_relaxed);
                }
            } else if (mine) {
                atomic_fetch_add_explicit(&sums[tile * 9 + k], logs[o], memory_order_relaxed);
                atomic_fetch_add_explicit(&counts[tile * 9 + k], 1u, memory_order_relaxed);
            }
        }
    }
}

// Log ratio of channel c to channel o at a photosite, interpolated between
// tile centers.
inline float local_log_ratio(device const float *ratios, constant HighlightParams &p,
                             uint2 gid, uint k) {
    float2 f = (float2(gid) + 0.5f) / float(p.tileSize) - 0.5f;
    float2 maxTile = float2(p.tilesX - 1, p.tilesY - 1);
    f = clamp(f, float2(0), maxTile);
    uint2 a = uint2(floor(f));
    uint2 b = min(a + 1, uint2(maxTile));
    float2 t = f - float2(a);
    float r00 = ratios[(a.y * p.tilesX + a.x) * 9 + k], r10 = ratios[(a.y * p.tilesX + b.x) * 9 + k];
    float r01 = ratios[(b.y * p.tilesX + a.x) * 9 + k], r11 = ratios[(b.y * p.tilesX + b.x) * 9 + k];
    return mix(mix(r00, r10, t.x), mix(r01, r11, t.x), t.y);
}

// Rebuilds each clipped photosite from the unclipped channels around it,
// each scaled by its local measured ratio, and never below what the sensor
// proved it to be. Where every neighbor clipped too, there is no color
// information, so the photosite keeps its neutral value.
kernel void hl_opposed(device const float *v [[buffer(0)]],
                       device const uchar *mask [[buffer(1)]],
                       device float *out [[buffer(2)]],
                       device const float *ratios [[buffer(3)]],
                       constant HighlightParams &p [[buffer(4)]],
                       constant Pattern &pat [[buffer(5)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint i = gid.y * p.width + gid.x;
    if (!mask[i]) { out[i] = v[i]; return; }
    uint pos = site(gid.x, gid.y);
    uint own = pat.color[pos];
    float3 m = unclipped_means(v, mask, int(gid.x), int(gid.y), p, pat);
    float estimate = 0, used = 0;
    for (uint o = 0; o < 3; o++) {
        if (o == own || m[o] < 0) continue;
        estimate += m[o] * exp(local_log_ratio(ratios, p, gid, own * 3 + o));
        used += 1;
    }
    if (used == 0) { out[i] = v[i]; return; }
    out[i] = max(estimate / used, pat.wb[pos] * p.floorScale);
}

struct DemosaicParams {
    uint width; uint height; uint pad0; uint pad1;
};

// Mirror at the edges; reflecting by an even distance keeps a Bayer color.
inline float cfa_at(device const float *c, int x, int y, int w, int h) {
    x = x < 0 ? -x : (x >= w ? 2 * w - 2 - x : x);
    y = y < 0 ? -y : (y >= h ? 2 * h - 2 - y : y);
    return c[y * w + x];
}

// Malvar-He-Cutler gradient-corrected linear demosaic (2004), for Bayer
// sensors: fast, at the cost of dotted colored edges along fine
// high-contrast detail. RCD fixed those at about 2.5 times the cost and was
// set aside for speed.
kernel void demosaic_mhc(device const float *cfa [[buffer(0)]],
                         texture2d<half, access::write> out [[texture(0)]],
                         constant DemosaicParams &p [[buffer(2)]],
                         constant Pattern &pat [[buffer(3)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    int x = int(gid.x), y = int(gid.y), w = int(p.width), h = int(p.height);
    #define C(dx, dy) cfa_at(cfa, x + (dx), y + (dy), w, h)
    float c0 = C(0, 0);
    float n1 = C(0, -1), s1 = C(0, 1), w1 = C(-1, 0), e1 = C(1, 0);
    float n2 = C(0, -2), s2 = C(0, 2), w2 = C(-2, 0), e2 = C(2, 0);
    float diag = C(-1, -1) + C(1, -1) + C(-1, 1) + C(1, 1);
    #undef C

    float green = (4 * c0 + 2 * (n1 + s1 + w1 + e1) - (n2 + s2 + w2 + e2)) / 8;
    float horiz = (5 * c0 + 4 * (w1 + e1) - (w2 + e2) - diag + 0.5f * (n2 + s2)) / 8;
    float vert  = (5 * c0 + 4 * (n1 + s1) - (n2 + s2) - diag + 0.5f * (w2 + e2)) / 8;
    float cross = (6 * c0 + 2 * diag - 1.5f * (n2 + s2 + w2 + e2)) / 8;

    float3 rgb;
    uint here = pat.color[site(gid.x, gid.y)];
    if (here == 1) {
        bool redBeside = pat.color[site(gid.x + 1, gid.y)] == 0;
        rgb = redBeside ? float3(horiz, c0, vert) : float3(vert, c0, horiz);
    } else if (here == 0) {
        rgb = float3(c0, green, cross);
    } else {
        rgb = float3(cross, green, c0);
    }
    out.write(half4(half3(max(rgb, 0.0f)), 1), gid);
}

// X-Trans demosaic, first pass: green at every photosite. More than half of
// an X-Trans sensor's photosites are green, and every red or blue one has
// green within three steps along each of four lines through it (across,
// down and both diagonals). Each line gives an estimate between its two
// nearest greens; lines that cross an edge disagree with themselves, so
// each counts by how flat it is, and detail follows the edge, not across it.
kernel void xtrans_green(device const float *cfa [[buffer(0)]],
                         device float *green [[buffer(1)]],
                         constant DemosaicParams &p [[buffer(2)]],
                         constant Pattern &pat [[buffer(3)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint i = gid.y * p.width + gid.x;
    uint own = pat.color[site(gid.x, gid.y)];
    float here = cfa[i];
    if (own == 1) { green[i] = here; return; }
    int x = int(gid.x), y = int(gid.y), w = int(p.width), h = int(p.height);
    const int2 lines[4] = { int2(1, 0), int2(0, 1), int2(1, 1), int2(1, -1) };
    float sum = 0, weights = 0, nearest = 0;
    for (uint l = 0; l < 4; l++) {
        float g[2] = { 0, 0 }, same[2] = { -1, -1 };
        int at[2] = { 0, 0 };
        for (int side = 0; side < 2; side++) {
            int2 d = side == 0 ? lines[l] : -lines[l];
            for (int k = 1; k <= 3; k++) {
                int xx = x + k * d.x, yy = y + k * d.y;
                if (xx < 0 || yy < 0 || xx >= w || yy >= h) break;
                uint c = pat.color[site(uint(xx), uint(yy))];
                float v = cfa[uint(yy) * p.width + uint(xx)];
                if (c == 1 && at[side] == 0) { g[side] = v; at[side] = k; }
                if (c == own && same[side] < 0) same[side] = v;
            }
        }
        if (at[0] == 0 && at[1] == 0) continue;
        // Only one side inside the frame, at its edge: that green alone.
        float estimate = at[0] == 0 ? g[1] : (at[1] == 0 ? g[0]
                       : (g[0] * float(at[1]) + g[1] * float(at[0])) / float(at[0] + at[1]));
        float gradient = (at[0] && at[1]) ? abs(g[0] - g[1]) : 0;
        for (int side = 0; side < 2; side++) {
            if (same[side] >= 0) gradient += 0.5f * abs(here - same[side]);
        }
        // Relative to the level, so dark and bright edges count alike.
        float eps = 1e-4f * (estimate * estimate + here * here) + 1e-10f;
        float weight = 1 / (gradient * gradient + eps);
        sum += weight * estimate;
        weights += weight;
        nearest = estimate;
    }
    green[i] = weights > 0 ? sum / weights : nearest;
}

// X-Trans demosaic, second pass: red and blue where the sensor did not
// measure them, from the nearby photosites that did, as differences from
// green (which change slowly even across fine detail). Closer photosites
// count more, and so do those whose green matches this one's, so color does
// not bleed across an edge.
kernel void xtrans_rgb(device const float *cfa [[buffer(0)]],
                       texture2d<half, access::write> out [[texture(0)]],
                       constant DemosaicParams &p [[buffer(2)]],
                       constant Pattern &pat [[buffer(3)]],
                       device const float *green [[buffer(4)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint i = gid.y * p.width + gid.x;
    uint own = pat.color[site(gid.x, gid.y)];
    int x = int(gid.x), y = int(gid.y), w = int(p.width), h = int(p.height);
    float g = green[i];
    float3 rgb = float3(g);
    rgb[own] = cfa[i];
    float eps = 4e-4f * g * g + 1e-10f;
    for (uint c = 0; c < 3; c += 2) {
        if (c == own) continue;
        float sum = 0, weights = 0;
        for (int dy = -3; dy <= 3; dy++) {
            int yy = y + dy;
            if (yy < 0 || yy >= h) continue;
            for (int dx = -3; dx <= 3; dx++) {
                int xx = x + dx;
                if (xx < 0 || xx >= w || pat.color[site(uint(xx), uint(yy))] != c) continue;
                uint j = uint(yy) * p.width + uint(xx);
                float dg = green[j] - g;
                float weight = 1 / (float(dx * dx + dy * dy) * (dg * dg + eps));
                sum += weight * (cfa[j] - green[j]);
                weights += weight;
            }
        }
        rgb[c] = g + (weights > 0 ? sum / weights : 0);
    }
    out.write(half4(half3(max(rgb, 0.0f)), 1), gid);
}

// A finished image at 1/factor size, for screen-sized previews: each output
// pixel the mean of its factor x factor block, as bin_cfa does for a raw.
kernel void shrink_image(texture2d<half, access::read> in [[texture(0)]],
                         texture2d<half, access::write> out [[texture(1)]],
                         constant uint &factor [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    uint2 a = gid * factor, b = min(a + factor, uint2(in.get_width(), in.get_height()));
    float3 sum = 0;
    for (uint y = a.y; y < b.y; y++) {
        for (uint x = a.x; x < b.x; x++) sum += float3(in.read(uint2(x, y)).rgb);
    }
    out.write(half4(half3(sum / float((b.x - a.x) * (b.y - a.y))), 1), gid);
}

struct BinParams {
    uint width; uint height; uint factor; uint pad0;
};

// A smaller scene image straight from the CFA, for screen-sized previews:
// each output pixel is the mean of each color's photosites in its
// factor x factor block. A box filter, so there is no aliasing to hide, and
// no full-resolution demosaic to pay for. An X-Trans block can miss red or
// blue (a 2x2 can be all green); such a color comes from just around it.
kernel void bin_cfa(device const float *cfa [[buffer(0)]],
                    texture2d<half, access::write> out [[texture(0)]],
                    constant BinParams &p [[buffer(2)]],
                    constant Pattern &pat [[buffer(3)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    uint x0 = gid.x * p.factor, y0 = gid.y * p.factor;
    uint x1 = min(x0 + p.factor, p.width), y1 = min(y0 + p.factor, p.height);
    float3 sum = 0, cnt = 0;
    for (uint y = y0; y < y1; y++) {
        for (uint x = x0; x < x1; x++) {
            uint c = pat.color[site(x, y)];
            sum[c] += cfa[y * p.width + x];
            cnt[c] += 1;
        }
    }
    for (uint margin = 1; margin <= 3 && any(cnt == 0); margin++) {
        bool3 missing = cnt == 0;
        uint xa = x0 >= margin ? x0 - margin : 0, ya = y0 >= margin ? y0 - margin : 0;
        uint xb = min(x1 + margin, p.width), yb = min(y1 + margin, p.height);
        for (uint y = ya; y < yb; y++) {
            for (uint x = xa; x < xb; x++) {
                uint c = pat.color[site(x, y)];
                if (!missing[c]) continue;
                sum[c] += cfa[y * p.width + x];
                cnt[c] += 1;
            }
        }
    }
    out.write(half4(half3(sum / max(cnt, 1.0f)), 1), gid);
}

struct DevelopParams {
    float4 cam0; float4 cam1; float4 cam2;     // camera -> linear Rec. 2020, with exposure
    float4 ins0; float4 ins1; float4 ins2;     // Rec. 2020 -> inset RGB
    float4 out0; float4 out1; float4 out2;     // inset RGB -> Display P3
    float4 r2p0; float4 r2p1; float4 r2p2;     // Rec. 2020 -> ProPhoto (look)
    float4 p2r0; float4 p2r1; float4 p2r2;     // ProPhoto -> Rec. 2020
    float4 d2p0; float4 d2p1; float4 d2p2;     // Display P3 -> ProPhoto
    float4 p2d0; float4 p2d1; float4 p2d2;     // ProPhoto -> Display P3
    float blackEV; float range; float pivotT; float pivotY;
    float toeScale; float shoulderScale; float toeNorm; float shoulderNorm;
    float toePower; float shoulderPower; float gamma; uint count;
    uint hueDiv; uint satDiv; uint valDiv; uint rgbSize;
    uint useHSV; uint useRGB; uint useCurve; uint curveSamples;
    float amount; float white; float pathToWhiteStops; float pad1;
    float4 tones;                              // shadows, highlights, whites, blacks (DisplayTransform.adjust)
    float4 grain;          // amplitude (amount × 0.15; 0 is off), size, paper delta, a full-size pixel (shorter sides)
    float4 grainSpace;     // texture coordinate -> shorter sides (x, y); the photo's offset into the noise (z, w)
    float4 grainPixel;     // x: one pixel of this scene image, in shorter sides (export)
    float4 mixHue0; float4 mixHue1;            // selective color, -100...100 per band (red ... magenta)
    float4 mixSat0; float4 mixSat1;
    float4 mixLum0; float4 mixLum1;
    float4 p3lms0; float4 p3lms1; float4 p3lms2;   // linear Display P3 -> OKLab cones
    float4 lmsp30; float4 lmsp31; float4 lmsp32;   // and back
    uint useMixer; uint useToneCurve; uint hsvSRGB; uint monochrome;
    uint profile; uint hsm2Offset; uint lookOffset; uint lookSRGB;
    uint lookHueDiv; uint lookSatDiv; uint lookValDiv; uint useLookTable;
    float hsmWeight; float profileGain; float profileContrast; uint profileCurve;
    float saturation; float vibrance; float satPad1; float satPad2;
    float4 splitTone;      // split toning (SplitToning): OKLab (a, b) push for shadows (xy), highlights (zw)
    float4 splitShape;     // hand-over lightness, half its width, black fade, white fade
    float4 sharpen;        // strength per stop (0 is off), radius in scene pixels, shadow floor, limit (Sharpening)
    float4 lumWeights;     // scene (white-balanced camera) RGB -> working luminance, before exposure
    float4 lensGeo0;       // lens correction (LensCorrection): source over output radius, a0 a1 a2 a3 ...
    float4 lensGeo1;       // ... a4; on (y > 0)
    float4 lensRed;        // red's radius over green's: v, c, b (at the green radius)
    float4 lensBlue;       // blue's
    float4 lensVig;        // falloff k1, k2, k3 (at the source radius); amount (0 is off)
};

inline float3 agx_g(float3 u, float p) { return u / pow(1.0f + pow(u, p), 1.0f / p); }
// Log position 0...1 to display-linear (curve, then the curve gamma).
inline float3 agx_curve(float3 t, constant DevelopParams &p) {
    float3 shoulder = p.pivotY + (1 - p.pivotY) * agx_g(p.shoulderScale * max(t - p.pivotT, 0.0f), p.shoulderPower) / p.shoulderNorm;
    float3 toe = p.pivotY - p.pivotY * agx_g(p.toeScale * max(p.pivotT - t, 0.0f), p.toePower) / p.toeNorm;
    float3 y = select(toe, shoulder, t >= p.pivotT);
    if (any(p.tones != 0)) {
        float3 below = clamp(y / p.pivotY, 0.0f, 1.0f), above = clamp((y - p.pivotY) / (1 - p.pivotY), 0.0f, 1.0f);
        float3 sb = sin(M_PI_F * below), sa = sin(M_PI_F * above);
        float3 smoothBelow = below * below * (3 - 2 * below), smoothAbove = above * above * (3 - 2 * above);
        y += p.tones.x * sb * sb + p.tones.y * sa * sa + p.tones.z * smoothAbove + p.tones.w * (1 - smoothBelow);
    }
    return pow(clamp(y, 0.0f, 1.0f), p.gamma);  // pow of a hair below 0 is NaN
}
inline float3 mul3(float4 r0, float4 r1, float4 r2, float3 v) {
    return float3(dot(r0.xyz, v), dot(r1.xyz, v), dot(r2.xyz, v));
}

// DNG RGB <-> HSV: hue in [0, 6), value = largest channel.
inline float3 dng_hsv(float3 c) {
    float v = max(c.r, max(c.g, c.b)), gap = v - min(c.r, min(c.g, c.b));
    if (gap <= 0 || v <= 0) return float3(0, 0, v);
    float h;
    if (c.r == v) { h = (c.g - c.b) / gap; if (h < 0) h += 6; }
    else if (c.g == v) h = 2 + (c.b - c.r) / gap;
    else h = 4 + (c.r - c.g) / gap;
    return float3(h, gap / v, v);
}
inline float3 dng_rgb(float3 hsv) {
    float h = fmod(hsv.x, 6.0f); if (h < 0) h += 6;
    float s = hsv.y, v = hsv.z;
    int i = min(int(h), 5); float f = h - float(i);
    float p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f));
    switch (i) {
        case 0: return float3(v, t, p);
        case 1: return float3(q, v, p);
        case 2: return float3(p, v, t);
        case 3: return float3(p, q, v);
        case 4: return float3(t, p, v);
        default: return float3(v, p, q);
    }
}

// dims: hue, saturation and value divisions.
inline float3 hsv_entry(device const float4 *t, uint3 dims, uint v, uint h, uint s) {
    return t[(v * dims.x + h) * dims.y + s].xyz;
}
inline float3 hsv_lookup_in(device const float4 *t, uint3 dims, float hue, float sat, float val) {
    float hs = hue * float(dims.x) / 6.0f;
    float ss = clamp(sat, 0.0f, 1.0f) * float(dims.y - 1);
    float vs = dims.z > 1 ? clamp(val, 0.0f, 1.0f) * float(dims.z - 1) : 0.0f;
    uint h0 = uint(hs) % dims.x, h1 = (h0 + 1) % dims.x; float hf = hs - floor(hs);
    uint s0 = min(uint(ss), dims.y > 1 ? dims.y - 2 : 0u), s1 = min(s0 + 1, dims.y - 1); float sf = ss - float(s0);
    uint v0 = min(uint(vs), dims.z > 1 ? dims.z - 2 : 0u), v1 = min(v0 + 1, dims.z - 1); float vf = vs - float(v0);
    float3 a0 = mix(hsv_entry(t, dims, v0, h0, s0), hsv_entry(t, dims, v0, h0, s1), sf);
    float3 b0 = mix(hsv_entry(t, dims, v0, h1, s0), hsv_entry(t, dims, v0, h1, s1), sf);
    float3 a1 = mix(hsv_entry(t, dims, v1, h0, s0), hsv_entry(t, dims, v1, h0, s1), sf);
    float3 b1 = mix(hsv_entry(t, dims, v1, h1, s0), hsv_entry(t, dims, v1, h1, s1), sf);
    return mix(mix(a0, b0, hf), mix(a1, b1, hf), vf);
}
inline float3 hsv_lookup(device const float4 *t, constant DevelopParams &p, float hue, float sat, float val) {
    float3 e = hsv_lookup_in(t, uint3(p.hueDiv, p.satDiv, p.valDiv), hue, sat, val);
    // A camera profile's two hue/saturation maps, blended by the scene light.
    if (p.profile && p.hsmWeight < 1)
        e = mix(hsv_lookup_in(t + p.hsm2Offset, uint3(p.hueDiv, p.satDiv, p.valDiv), hue, sat, val), e, p.hsmWeight);
    return e;
}

inline float3 rgb_lookup(device const float4 *t, uint n, float3 c) {
    float3 sc = clamp(c, 0.0f, 1.0f) * float(n - 1);
    uint3 i = min(uint3(sc), uint3(n - 2));
    float3 f = sc - float3(i);
    float3 out = 0;
    for (uint db = 0; db < 2; db++) {
        for (uint dg = 0; dg < 2; dg++) {
            for (uint dr = 0; dr < 2; dr++) {
                float w = (dr ? f.x : 1 - f.x) * (dg ? f.y : 1 - f.y) * (db ? f.z : 1 - f.z);
                out += w * t[((i.z + db) * n + i.y + dg) * n + i.x + dr].xyz;
            }
        }
    }
    return out;
}

inline float curve_lookup(device const float *c, uint n, float v) {
    float s = clamp(v, 0.0f, 1.0f) * float(n - 1);
    uint i = min(uint(s), n - 2);
    return mix(c[i], c[i + 1], s - float(i));
}

// Film grain, after darktable's grain module (src/iop/grain.c, GPL 3):
// three octaves of 3D simplex noise, fitted there to real grain scans,
// added to lightness through a film paper's response so it fades toward
// black and white. Grain.swift has the CPU reference and the details.
constant int grain_perm[256] = {
    151,160,137,91,90,15,131,13,201,95,96,53,194,233,7,225,140,36,103,30,69,142,8,99,37,240,21,10,23,
    190,6,148,247,120,234,75,0,26,197,62,94,252,219,203,117,35,11,32,57,177,33,88,237,149,56,87,174,20,
    125,136,171,168,68,175,74,165,71,134,139,48,27,166,77,146,158,231,83,111,229,122,60,211,133,230,220,
    105,92,41,55,46,245,40,244,102,143,54,65,25,63,161,1,216,80,73,209,76,132,187,208,89,18,169,200,196,
    135,130,116,188,159,86,164,100,109,198,173,186,3,64,52,217,226,250,124,123,5,202,38,147,118,126,255,
    82,85,212,207,206,59,227,47,16,58,17,182,189,28,42,223,183,170,213,119,248,152,2,44,154,163,70,221,
    153,101,155,167,43,172,9,129,22,39,253,19,98,108,110,79,113,224,232,178,185,112,104,218,246,97,228,
    251,34,242,193,238,210,144,12,191,179,162,241,81,51,145,235,249,14,239,107,49,192,214,31,181,199,
    106,157,184,84,204,176,115,121,50,45,127,4,150,254,138,236,205,93,222,114,67,29,24,72,243,141,128,
    195,78,66,215,61,156,180
};
constant float3 grain_grad[12] = {
    float3(1,1,0), float3(-1,1,0), float3(1,-1,0), float3(-1,-1,0), float3(1,0,1), float3(-1,0,1),
    float3(1,0,-1), float3(-1,0,-1), float3(0,1,1), float3(0,-1,1), float3(0,1,-1), float3(0,-1,-1)
};
inline int grain_p(int i) { return grain_perm[i & 255]; }

// Gustavson's 3D simplex noise, about -1...1.
inline float grain_simplex(float3 v) {
    const float F3 = 1.0f / 3.0f, G3 = 1.0f / 6.0f;
    float s = (v.x + v.y + v.z) * F3;
    float3 c = floor(v + s);
    float t = (c.x + c.y + c.z) * G3;
    float3 x0 = v - (c - t);
    float3 i1, i2;
    if (x0.x >= x0.y) {
        if (x0.y >= x0.z)      { i1 = float3(1,0,0); i2 = float3(1,1,0); }
        else if (x0.x >= x0.z) { i1 = float3(1,0,0); i2 = float3(1,0,1); }
        else                   { i1 = float3(0,0,1); i2 = float3(1,0,1); }
    } else {
        if (x0.y < x0.z)       { i1 = float3(0,0,1); i2 = float3(0,1,1); }
        else if (x0.x < x0.z)  { i1 = float3(0,1,0); i2 = float3(0,1,1); }
        else                   { i1 = float3(0,1,0); i2 = float3(1,1,0); }
    }
    float3 x1 = x0 - i1 + G3, x2 = x0 - i2 + 2.0f * G3, x3 = x0 - 1.0f + 3.0f * G3;
    int ii = int(c.x) & 255, jj = int(c.y) & 255, kk = int(c.z) & 255;
    int g0 = grain_p(ii + grain_p(jj + grain_p(kk))) % 12;
    int g1 = grain_p(ii + int(i1.x) + grain_p(jj + int(i1.y) + grain_p(kk + int(i1.z)))) % 12;
    int g2 = grain_p(ii + int(i2.x) + grain_p(jj + int(i2.y) + grain_p(kk + int(i2.z)))) % 12;
    int g3 = grain_p(ii + 1 + grain_p(jj + 1 + grain_p(kk + 1))) % 12;
    float n = 0;
    float t0 = 0.6f - dot(x0, x0); if (t0 > 0) { t0 *= t0; n += t0 * t0 * dot(grain_grad[g0], x0); }
    float t1 = 0.6f - dot(x1, x1); if (t1 > 0) { t1 *= t1; n += t1 * t1 * dot(grain_grad[g1], x1); }
    float t2 = 0.6f - dot(x2, x2); if (t2 > 0) { t2 *= t2; n += t2 * t2 * dot(grain_grad[g2], x2); }
    float t3 = 0.6f - dot(x3, x3); if (t3 > 0) { t3 *= t3; n += t3 * t3 * dot(grain_grad[g3], x3); }
    return 32.0f * n;
}

// The three octaves at a point measured in shorter sides of the photo.
inline float grain_octaves(float2 at, constant DevelopParams &p) {
    const float f[3] = {0.4910f, 0.9441f, 1.7280f}, a[3] = {0.2340f, 0.7850f, 1.2150f};
    float n = 0;
    for (int k = 0; k < 3; k++) {
        n += a[k] * grain_simplex(float3(at * (f[k] / p.grain.y) + p.grainSpace.zw, float(k)));
    }
    return n;
}

// Noise over one output pixel: `uv` its center in the scene texture,
// `footprint` its size in shorter sides. Larger than a full-size pixel, it
// averages samples spread across the pixel (about one per full-size pixel it
// covers, up to 21), so a smaller render shows the grain as a scaled-down
// full-size one would.
inline float grain_noise(float2 uv, float footprint, constant DevelopParams &p) {
    float2 at = uv * p.grainSpace.xy;
    float r = footprint / p.grain.w;
    if (r <= 1.01f) return grain_octaves(at, p);
    int count = clamp(int(ceil(r * r)), 2, 21);
    float n = 0;
    for (int l = 0; l < count; l++) {
        float s = float(l) + 0.5f;
        float2 o = float2(s / float(count), fract(s * 1.6180340f)) - 0.5f;
        n += grain_octaves(at + o * footprint, p);
    }
    return n / float(count);
}

inline float grain_paper(float e, float delta) {
    return (1 + 2 * delta) / (1 + exp(4 * (0.5f - e) / (1 + 2 * delta))) - delta;
}
inline float grain_paper_inverse(float d, float delta) {
    return -log((1 + 2 * delta) / (d + delta) - 1) * (1 + 2 * delta) / 4 + 0.5f;
}

// Linear Display P3 with grain: lightness (CIE L*, 0...1) moves by the
// noise through the paper response; the color is scaled with it.
inline float3 apply_grain(float3 d, float noise, constant DevelopParams &p) {
    float Y = max(dot(float3(0.2289746f, 0.6917385f, 0.0792869f), d), 0.0f);
    float L = (Y > 0.008856f ? 116 * pow(Y, 1 / 3.0f) - 16 : 903.3f * Y) / 100;
    float x = clamp(noise * p.grain.x, -0.5f, 0.5f);
    float L2 = clamp(grain_paper(grain_paper_inverse(clamp(L, 0.0f, 1.0f), p.grain.z) + x, p.grain.z), 0.0f, 1.0f) * 100;
    float Y2 = L2 > 8 ? pow((L2 + 16) / 116, 3.0f) : L2 / 903.3f;
    float3 out = Y > 1e-4f ? d * (Y2 / Y) : d + (Y2 - Y);
    return clamp(out, 0.0f, 1.0f);
}

// Camera RGB to linear Display P3 in [0, 1]: optional look (scene stage),
// AgX-style display transform (see DisplayTransform.swift), optional look
// (display stage). Look.swift has the CPU reference.
// Selective color (ColorMixer): hue, saturation and luminance by band of
// OKLab hue, each pixel blending the two bands around it.
constant float mixCenters[8] = { 29, 55, 105, 142, 195, 260, 295, 330 };
inline float mix_band(float4 lo, float4 hi, int i) { return i < 4 ? lo[i] : hi[i - 4]; }
// Vibrance (ColorMixer.vibranceGain): most on muted colours, half on skin.
inline float vibrance_gain(float vibrance, float chroma, float hue) {
    float v = clamp(vibrance, -100.0f, 100.0f) / 100;
    float vivid = clamp(chroma / 0.2f, 0.0f, 1.0f);
    if (v < 0) return max(0.0f, 1 + v * (0.3f + 0.7f * vivid));
    float turn = fabs(fmod(hue - 55.0f, 360.0f));
    turn = min(turn, 360 - turn);
    float near = turn < 25.0f ? pow(cos(turn / 25.0f * M_PI_F / 2), 2.0f) : 0.0f;
    float skin = near * (1 - smoothstep(0.08f, 0.14f, chroma));
    return 1 + v * (1 - vivid) * (1 - 0.5f * skin);
}

inline float3 apply_mixer(float3 c, constant DevelopParams &p) {
    float3 lms = mul3(p.p3lms0, p.p3lms1, p.p3lms2, max(c, 0.0f));
    float3 r = sign(lms) * pow(abs(lms), float3(1.0f / 3.0f));   // Metal has no cbrt
    float L = 0.2104542553f * r.x + 0.7936177850f * r.y - 0.0040720468f * r.z;
    float a = 1.9779984951f * r.x - 2.4285922050f * r.y + 0.4505937099f * r.z;
    float b = 0.0259040371f * r.x + 0.7827717662f * r.y - 0.8086757660f * r.z;
    float chroma = sqrt(a * a + b * b);
    float h = atan2(b, a) * 180.0f / M_PI_F;
    h = fmod(fmod(h, 360.0f) + 360.0f, 360.0f);
    int i = 7, j = 0;
    float t;
    if (h >= mixCenters[0] && h < mixCenters[7]) {
        for (int k = 0; k < 7; k++) {
            if (h >= mixCenters[k] && h < mixCenters[k + 1]) { i = k; j = k + 1; break; }
        }
        t = (h - mixCenters[i]) / (mixCenters[j] - mixCenters[i]);
    } else {
        float x = h < mixCenters[0] ? h + 360.0f : h;
        t = (x - mixCenters[7]) / (mixCenters[0] + 360.0f - mixCenters[7]);
    }
    float cw = cos(M_PI_F / 2 * t), wi = cw * cw, wj = 1 - wi;
    float dh = wi * mix_band(p.mixHue0, p.mixHue1, i) + wj * mix_band(p.mixHue0, p.mixHue1, j);
    float ds = wi * mix_band(p.mixSat0, p.mixSat1, i) + wj * mix_band(p.mixSat0, p.mixSat1, j);
    float dl = wi * mix_band(p.mixLum0, p.mixLum1, i) + wj * mix_band(p.mixLum0, p.mixLum1, j);
    float g = smoothstep(0.0f, 0.06f, chroma);
    h += dh / 100 * 30.0f * g;
    if (p.vibrance != 0) chroma *= vibrance_gain(p.vibrance, chroma, fmod(h + 360.0f, 360.0f));
    chroma *= max(0.0f, 1 + ds / 100) * max(0.0f, 1 + p.saturation / 100);
    L *= exp2(dl / 100 * 0.5f * g);
    a = chroma * cos(h * M_PI_F / 180.0f);
    b = chroma * sin(h * M_PI_F / 180.0f);
    float3 back = float3(L + 0.3963377774f * a + 0.2158037573f * b,
                         L - 0.1055613458f * a - 0.0638541728f * b,
                         L - 0.0894841775f * a - 1.2914855480f * b);
    return clamp(mul3(p.lmsp30, p.lmsp31, p.lmsp32, back * back * back), 0.0f, 1.0f);
}

// Split toning (SplitToning): an OKLab (a, b) push toward the shadow or
// highlight colour by lightness, fading out into pure black and white.
inline float3 apply_split(float3 c, constant DevelopParams &p) {
    float3 lms = mul3(p.p3lms0, p.p3lms1, p.p3lms2, max(c, 0.0f));
    float3 r = sign(lms) * pow(abs(lms), float3(1.0f / 3.0f));
    float L = 0.2104542553f * r.x + 0.7936177850f * r.y - 0.0040720468f * r.z;
    float a = 1.9779984951f * r.x - 2.4285922050f * r.y + 0.4505937099f * r.z;
    float b = 0.0259040371f * r.x + 0.7827717662f * r.y - 0.8086757660f * r.z;
    float4 s = p.splitShape;
    float highlight = smoothstep(s.x - s.y, s.x + s.y, L);
    float amount = smoothstep(0.0f, s.z, L) * (1 - smoothstep(s.w, 1.0f, L));
    float2 push = mix(p.splitTone.xy, p.splitTone.zw, highlight) * amount;
    a += push.x;
    b += push.y;
    float3 back = float3(L + 0.3963377774f * a + 0.2158037573f * b,
                         L - 0.1055613458f * a - 0.0638541728f * b,
                         L - 0.0894841775f * a - 1.2914855480f * b);
    return clamp(mul3(p.lmsp30, p.lmsp31, p.lmsp32, back * back * back), 0.0f, 1.0f);
}

// The tone curve (ToneCurve): 4 × 256 samples (master, red, green, blue) on
// sRGB-encoded values, read with linear interpolation.
inline float tone_lookup(device const float *t, int curve, float x) {
    float f = clamp(x, 0.0f, 1.0f) * 255.0f;
    int i = min(int(f), 254);
    float fr = f - float(i);
    return mix(t[curve * 256 + i], t[curve * 256 + i + 1], fr);
}
inline float srgb_encode(float v) {
    v = clamp(v, 0.0f, 1.0f);
    return v <= 0.0031308f ? 12.92f * v : 1.055f * pow(v, 1 / 2.4f) - 0.055f;
}
inline float srgb_decode(float v) {
    v = clamp(v, 0.0f, 1.0f);
    return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f);
}
inline float3 apply_tone_curve(float3 c, device const float *t) {
    float3 e = float3(srgb_encode(c.r), srgb_encode(c.g), srgb_encode(c.b));
    e = float3(tone_lookup(t, 0, e.r), tone_lookup(t, 0, e.g), tone_lookup(t, 0, e.b));
    e = float3(tone_lookup(t, 1, e.r), tone_lookup(t, 2, e.g), tone_lookup(t, 3, e.b));
    return float3(srgb_decode(e.r), srgb_decode(e.g), srgb_decode(e.b));
}

// sRGB encoding without the clamp, for values above white.
inline float srgb_encode_open(float v) {
    return v <= 0.0031308f ? 12.92f * v : 1.055f * pow(v, 1 / 2.4f) - 0.055f;
}
inline float srgb_decode_open(float v) {
    return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f);
}

// A camera profile's look table on linear ProPhoto (DNG rules).
inline float3 profile_table(device const float4 *t, constant DevelopParams &p, float3 x) {
    float3 c = dng_hsv(max(x, 0.0f));
    bool encoded = p.lookSRGB != 0 && c.z <= 1;
    float key = encoded ? srgb_encode(c.z) : c.z;
    float3 e = hsv_lookup_in(t, uint3(p.lookHueDiv, p.lookSatDiv, p.lookValDiv), c.x, c.y, key);
    c.x += e.x * 6.0f / 360.0f;
    c.y = min(c.y * max(e.y, 0.0f), 1.0f);
    c.z = encoded ? srgb_decode_open(key * max(e.z, 0.0f)) : c.z * max(e.z, 0.0f);
    return dng_rgb(c);
}

// Adobe's RGB tone: the curve on the largest and smallest channels, the
// middle one kept in proportion between them.
inline float profile_tone_at(device const float *curve, uint n, float x) {
    return curve_lookup(curve, n, sqrt(clamp(x, 0.0f, 1.0f)));
}
inline float3 profile_tone(device const float *curve, uint n, float3 x) {
    float hi = max(x.r, max(x.g, x.b)), lo = min(x.r, min(x.g, x.b));
    float hi2 = profile_tone_at(curve, n, hi), lo2 = profile_tone_at(curve, n, lo);
    if (hi - lo < 1e-7f) return float3(hi2);
    return lo2 + (x - lo) / (hi - lo) * (hi2 - lo2);
}

// The tone sliders with a camera profile: contrast and the four range
// sliders on the sRGB-encoded largest channel, all three scaled alike.
inline float3 profile_sliders(float3 x, constant DevelopParams &p) {
    float n = max(x.r, max(x.g, x.b));
    if (n <= 1e-6f) return x;
    const float pivot = 0.46135612f;     // middle grey, encoded
    float e = srgb_encode_open(n);
    if (p.profileContrast != 1 && e < 1) {
        e = e < pivot ? pivot * pow(e / pivot, p.profileContrast)
                      : 1 - (1 - pivot) * pow((1 - e) / (1 - pivot), p.profileContrast);
    }
    if (any(p.tones != 0)) {
        float below = clamp(e / pivot, 0.0f, 1.0f), above = clamp((e - pivot) / (1 - pivot), 0.0f, 1.0f);
        float sb = sin(M_PI_F * below), sa = sin(M_PI_F * above);
        float smoothBelow = below * below * (3 - 2 * below), smoothAbove = above * above * (3 - 2 * above);
        e += p.tones.x * sb * sb + p.tones.y * sa * sa + p.tones.z * smoothAbove + p.tones.w * (1 - smoothBelow);
    }
    return x * (srgb_decode_open(max(e, 0.0f)) / n);
}

inline float3 develop_color(float3 camera, constant DevelopParams &p,
                            device const float4 *hsvTable, device const float4 *rgbTable,
                            device const float *curve, device const float *toneTable) {
    float3 w = mul3(p.cam0, p.cam1, p.cam2, camera);

    if (p.useHSV) {
        float3 c = dng_hsv(max(mul3(p.r2p0, p.r2p1, p.r2p2, w), 0.0f));
        float v = c.z / p.white;
        // sRGB encoding: looked up and scaled on the encoded value, up to
        // display white; above it, scaled as it stands.
        bool encoded = p.hsvSRGB != 0 && v <= 1;
        float key = encoded ? srgb_encode(v) : v;
        float3 e = hsv_lookup(hsvTable, p, c.x, c.y, key);
        float scale = pow(max(e.z, 0.0f), p.amount);
        c.x += e.x * p.amount * 6.0f / 360.0f;
        c.y = min(c.y * pow(max(e.y, 0.0f), p.amount), 1.0f);
        c.z = encoded ? srgb_decode(key * scale) * p.white : c.z * scale;
        w = mul3(p.p2r0, p.p2r1, p.p2r2, dng_rgb(c));
    }

    float3 d;
    if (p.profile) {
        // A camera profile: exposure, the sliders, clip to white, the look
        // table and the tone curve, all on linear ProPhoto.
        float3 x = max(mul3(p.r2p0, p.r2p1, p.r2p2, w), 0.0f) * p.profileGain;
        if (p.profileContrast != 1 || any(p.tones != 0)) x = profile_sliders(x, p);
        x = clamp(x, 0.0f, 1.0f);
        if (p.useLookTable) x = clamp(profile_table(hsvTable + p.lookOffset, p, x), 0.0f, 1.0f);
        if (p.profileCurve) x = profile_tone(curve, p.curveSamples, x);
        d = clamp(mul3(p.p2d0, p.p2d1, p.p2d2, x), 0.0f, 1.0f);
    } else {
    // Tone: the curve on the largest channel, scaled into all three (keeps
    // saturation), blending into the curve on each channel near white.
    float3 x = min(mul3(p.ins0, p.ins1, p.ins2, w), p.white * 1e4f);
    const float grey = 0.18f;
    float floorValue = grey * exp2(p.blackEV);
    float norm = max(max(x.r, max(x.g, x.b)), floorValue);
    float3 t = (log2(max(x, floorValue) / grey) - p.blackEV) / p.range;
    float tn = (log2(norm / grey) - p.blackEV) / p.range;
    float3 separate = agx_curve(clamp(t, 0.0f, 1.0f), p);
    float keptNorm = agx_curve(float3(clamp(tn, 0.0f, 1.0f)), p).x;
    float3 kept = max(x, 0.0f) / norm * keptNorm;
    float u = clamp((log2(norm / p.white) + p.pathToWhiteStops) / p.pathToWhiteStops, 0.0f, 1.0f);
    float3 lin = mix(kept, separate, u * u * (3 - 2 * u));

    d = clamp(mul3(p.out0, p.out1, p.out2, lin), 0.0f, 1.0f);
    }
    // A look's RGB table and curve, on display values: after the display
    // transform, or on a finished image (camera profiles have neither).
    if (p.useRGB || p.useCurve) {
        float3 enc = pow(clamp(mul3(p.d2p0, p.d2p1, p.d2p2, d), 0.0f, 1.0f), 1 / 1.8f);
        float3 styled = enc;
        if (p.useCurve) {
            styled = float3(curve_lookup(curve, p.curveSamples, styled.r),
                            curve_lookup(curve, p.curveSamples, styled.g),
                            curve_lookup(curve, p.curveSamples, styled.b));
        }
        if (p.useRGB) styled = rgb_lookup(rgbTable, p.rgbSize, styled);
        float3 mixed = clamp(enc + (styled - enc) * p.amount, 0.0f, 1.0f);
        d = clamp(mul3(p.p2d0, p.p2d1, p.p2d2, pow(mixed, 1.8f)), 0.0f, 1.0f);
    }
    // Black and white, or a black and white look at any amount: Display P3
    // luminance, after Selective Color, whose luminance sliders then act as
    // colour filters.
    if (p.useMixer) d = apply_mixer(d, p);
    if (p.monochrome) d = float3(dot(d, float3(0.2289746f, 0.6917385f, 0.0792869f)));
    if (any(p.splitTone != 0)) d = apply_split(d, p);
    if (p.useToneCurve) d = apply_tone_curve(d, toneTable);
    return d;
}

// Sharpening (Sharpening): an unsharp mask on log luminance, the mean taken
// from the scene's own neighbours, four at `radius` and four diagonal,
// weighted as a Gaussian of that radius. The change scales all three
// channels alike.
inline float sharpen_lum(float3 c, constant DevelopParams &p) {
    return log2(max(dot(c, p.lumWeights.xyz), 0.0f) + p.sharpen.z);
}

inline float3 apply_sharpen(float3 c, texture2d<half, access::sample> in, float2 uv, constant DevelopParams &p) {
    constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);
    float2 t = p.sharpen.y / float2(in.get_width(), in.get_height());
    float axis = sharpen_lum(float3(in.sample(s, uv + float2(t.x, 0)).rgb), p)
               + sharpen_lum(float3(in.sample(s, uv - float2(t.x, 0)).rgb), p)
               + sharpen_lum(float3(in.sample(s, uv + float2(0, t.y)).rgb), p)
               + sharpen_lum(float3(in.sample(s, uv - float2(0, t.y)).rgb), p);
    float diagonal = sharpen_lum(float3(in.sample(s, uv + t).rgb), p)
                   + sharpen_lum(float3(in.sample(s, uv - t).rgb), p)
                   + sharpen_lum(float3(in.sample(s, uv + float2(t.x, -t.y)).rgb), p)
                   + sharpen_lum(float3(in.sample(s, uv + float2(-t.x, t.y)).rgb), p);
    const float wa = 0.60653066f, wd = 0.36787944f;   // e^-1/2, e^-1
    float centre = sharpen_lum(c, p);
    float blur = (centre + wa * axis + wd * diagonal) / (1 + 4 * wa + 4 * wd);
    return c * exp2(clamp(p.sharpen.x * (centre - blur), -p.sharpen.w, p.sharpen.w));
}

// Lens corrections: where an output point (uv on the scene image) reads the
// scene, per channel, and the gain that undoes the falloff there. Radii are
// in half-diagonals, from the centre, so the photo's orientation doesn't matter.
struct LensTaps { float2 r; float2 g; float2 b; float gain; };

inline LensTaps lens_taps(float2 uv, float2 size, constant DevelopParams &p) {
    float2 q = (uv - 0.5f) * size;
    float r = length(q) / (0.5f * length(size));
    float4 a = p.lensGeo0;
    float k = a.x + r * (a.y + r * (a.z + r * (a.w + r * p.lensGeo1.x)));
    float2 qg = q * k;
    float rd = r * k;
    float kr = p.lensRed.x + rd * (p.lensRed.y + rd * p.lensRed.z);
    float kb = p.lensBlue.x + rd * (p.lensBlue.y + rd * p.lensBlue.z);
    LensTaps t;
    t.g = qg / size + 0.5f;
    t.r = qg * kr / size + 0.5f;
    t.b = qg * kb / size + 0.5f;
    float r2 = rd * rd;
    float falloff = 1 + r2 * (p.lensVig.x + r2 * (p.lensVig.y + r2 * p.lensVig.z));
    t.gain = p.lensVig.w > 0 ? pow(max(falloff, 0.05f), -p.lensVig.w) : 1.0f;
    return t;
}

// The scene at an output point: through the lens correction when it's on.
// `at` becomes where green was read, for sharpening's neighbours; the
// falloff gain comes back separately, applied after sharpening so its
// neighbours (read without it) compare like with like.
inline float3 scene_at(texture2d<half, access::sample> in, float2 uv, constant DevelopParams &p,
                       thread float2 &at, thread float &gain) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge, coord::normalized);
    at = uv;
    gain = 1;
    if (p.lensGeo1.y <= 0) return float3(in.sample(linear, uv).rgb);
    LensTaps t = lens_taps(uv, float2(in.get_width(), in.get_height()), p);
    at = t.g;
    gain = t.gain;
    return float3(in.sample(linear, t.r).r, in.sample(linear, t.g).g, in.sample(linear, t.b).b);
}

// Export: every pixel of a scene image, sRGB-encoded to 16 bits.
kernel void develop(texture2d<half, access::sample> in [[texture(0)]],
                    device ushort *out [[buffer(1)]],
                    constant DevelopParams &p [[buffer(2)]],
                    device const float4 *hsvTable [[buffer(3)]],
                    device const float4 *rgbTable [[buffer(4)]],
                    device const float *curve [[buffer(5)]],
                    device const float *toneTable [[buffer(7)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= in.get_width() || gid.y >= in.get_height()) return;
    float3 c = float3(in.read(gid).rgb);
    float2 at = (float2(gid) + 0.5f) / float2(in.get_width(), in.get_height());
    float gain = 1;
    if (p.lensGeo1.y > 0) c = scene_at(in, at, p, at, gain);
    if (p.sharpen.x > 0) c = apply_sharpen(c, in, at, p);
    c *= gain;
    float3 d = develop_color(c, p, hsvTable, rgbTable, curve, toneTable);
    if (p.grain.x > 0) {
        float2 uv = (float2(gid) + 0.5f) / float2(in.get_width(), in.get_height());
        d = apply_grain(d, grain_noise(uv, p.grainPixel.x, p), p);
    }
    float3 enc = select(1.055f * pow(d, float3(1 / 2.4f)) - 0.055f, 12.92f * d, d <= 0.0031308f);
    uint o = (gid.y * in.get_width() + gid.x) * 3;
    out[o]     = ushort(round(enc.r * 65535));
    out[o + 1] = ushort(round(enc.g * 65535));
    out[o + 2] = ushort(round(enc.b * 65535));
}

struct ViewParams {
    float4 u; float4 v;     // drawable pixel (x, y, 1) -> scene texture coordinate
    float4 background;      // linear Display P3
    uint4 region;           // drawable pixels to write: x0, y0, x1, y1
    float4 clip;            // the drawn image (a crop's edges): x0, y0, x1, y1
};

// The develop view: one thread per drawable pixel of the region (all of it,
// or one half of a side-by-side compare). Samples the scene image in
// scene-linear light (so resampling never mixes display-encoded values), then
// develops it with the same function as export. Writes linear Display P3 to
// a float16 drawable tagged extended linear Display P3.
kernel void develop_view(texture2d<half, access::sample> in [[texture(0)]],
                         texture2d<half, access::write> out [[texture(1)]],
                         constant DevelopParams &p [[buffer(2)]],
                         device const float4 *hsvTable [[buffer(3)]],
                         device const float4 *rgbTable [[buffer(4)]],
                         device const float *curve [[buffer(5)]],
                         constant ViewParams &v [[buffer(6)]],
                         device const float *toneTable [[buffer(7)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint2 px = gid + v.region.xy;
    if (px.x >= min(v.region.z, out.get_width()) || px.y >= min(v.region.w, out.get_height())) return;
    float3 at = float3(float2(px), 1);
    float2 uv = float2(dot(v.u.xyz, at), dot(v.v.xyz, at));
    float2 centre = float2(px) + 0.5f;
    if (any(uv < 0.0f) || any(uv > 1.0f) || any(centre < v.clip.xy) || any(centre > v.clip.zw)) {
        out.write(half4(v.background), px);
        return;
    }
    float2 read;
    float gain;
    float3 c = scene_at(in, uv, p, read, gain);
    if (p.sharpen.x > 0) c = apply_sharpen(c, in, read, p);
    c *= gain;
    float3 d = develop_color(c, p, hsvTable, rgbTable, curve, toneTable);
    if (p.grain.x > 0) {
        // One drawable pixel's size on the photo, in shorter sides.
        float footprint = max(length(float2(v.u.x, v.v.x) * p.grainSpace.xy),
                              length(float2(v.u.y, v.v.y) * p.grainSpace.xy));
        d = apply_grain(d, grain_noise(uv, footprint, p), p);
    }
    out.write(half4(half3(d), 1), px);
}

// Noise reduction (NoiseReduction.swift). The noise is measured on the raw's
// photosites: differences between neighbours of one colour, in square-root
// terms (where photon noise is the same at every brightness).
struct NoiseEstimateParams {
    uint width; uint height; uint step; uint period;
    uint cols; float offset; float ceiling; float pad;
};

kernel void nr_noise(device const float *cfa [[buffer(0)]],
                     device float *out [[buffer(1)]],
                     constant NoiseEstimateParams &p [[buffer(2)]],
                     uint2 gid [[thread_position_in_grid]]) {
    uint x = gid.x * p.step, y = gid.y * p.step;
    uint o = gid.y * p.cols + gid.x;
    if (gid.x >= p.cols || x + p.period >= p.width || y >= p.height) return;
    float a = cfa[y * p.width + x], b = cfa[y * p.width + x + p.period];
    if (max(a, b) >= p.ceiling) { out[o] = -1; return; }
    out[o] = fabs(sqrt(a + p.offset) - sqrt(b + p.offset));
}

// The scene as luminance and two colour differences, all linear, so
// averaging them is unbiased: (Y, R - G, B - G).
kernel void nr_forward(texture2d<half, access::read> in [[texture(0)]],
                       texture2d<half, access::write> out [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= in.get_width() || gid.y >= in.get_height()) return;
    float3 c = float3(in.read(gid).rgb);
    out.write(half4(half((c.r + 2 * c.g + c.b) * 0.25f), half(c.r - c.g), half(c.b - c.g), 1), gid);
}

kernel void nr_inverse(texture2d<half, access::read> in [[texture(0)]],
                       texture2d<half, access::write> out [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= in.get_width() || gid.y >= in.get_height()) return;
    float3 v = float3(in.read(gid).xyz);
    float g = v.x - (v.y + v.z) * 0.25f;
    out.write(half4(half3(max(float3(v.y + g, g, v.z + g), 0.0f)), 1), gid);
}

struct NoisePassParams {
    float lumaRange;    // luminance's range, in square-root units (0: leave it)
    float chromaRange;  // the colour differences' (0: leave them)
    float edgeRange;    // how big a luminance step stops the colour averaging
    float offset;       // added before the square root, for the read noise
    int dilation;
    int pad0; int pad1; int pad2;
};

inline float nr_root(float y, float offset) { return sqrt(max(y, 0.0f) + offset); }

// One level of an edge-avoiding a-trous wavelet: a 5 x 5 B3-spline at the
// level's spacing, each neighbour weighted down by how different it is,
// measured against the noise. Luminance and colour are averaged apart:
// colour much more widely, and stopped by luminance edges too.
kernel void nr_pass(texture2d<half, access::read> in [[texture(0)]],
                    texture2d<half, access::write> out [[texture(1)]],
                    constant NoisePassParams &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int w = in.get_width(), h = in.get_height();
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float3 c0 = float3(in.read(gid).xyz);
    float s0 = nr_root(c0.x, p.offset);
    float scale = 0.5f / s0;   // linear differences to square-root units here
    const float k[5] = {1, 4, 6, 4, 1};
    float sumL = 0, weightL = 0, weightC = 0, lumaC = 0;
    float2 sumC = 0;
    float invL = p.lumaRange > 0 ? 0.5f / (p.lumaRange * p.lumaRange) : 0;
    float invC = p.chromaRange > 0 ? 0.5f / (p.chromaRange * p.chromaRange) : 0;
    float invE = 0.5f / (p.edgeRange * p.edgeRange);
    for (int j = -2; j <= 2; j++) {
        int y = mirror(int(gid.y) + j * p.dilation, h);
        for (int i = -2; i <= 2; i++) {
            int x = mirror(int(gid.x) + i * p.dilation, w);
            float3 c = float3(in.read(uint2(x, y)).xyz);
            float spline = k[i + 2] * k[j + 2];
            float ds = nr_root(c.x, p.offset) - s0;
            float wl = spline * exp(-ds * ds * invL);
            sumL += wl * c.x;
            weightL += wl;
            float2 dc = (c.yz - c0.yz) * scale;
            float wc = spline * exp(-ds * ds * invE - dot(dc, dc) * invC);
            sumC += wc * c.yz;
            lumaC += wc * max(c.x, 0.0f);
            weightC += wc;
        }
    }
    float3 o = c0;
    if (p.lumaRange > 0) o.x = sumL / weightL;
    // Colour as a share of luminance, so a dark pixel gets its
    // neighbours' hue at its own brightness, not their strength of colour.
    if (p.chromaRange > 0) o.yz = lumaC > 1e-6f ? sumC / lumaC * max(o.x, 0.0f) : sumC / weightC;
    out.write(half4(half3(o), 1), gid);
}
"""
