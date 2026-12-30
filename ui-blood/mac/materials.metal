// Precompiled Metal fragment materials for Ravine (`rv_raised`, `rv_recess`, `rv_ridge`).
// Compiled offline by `ui-blood/Scripts/build-blood-app.sh` into
// `RavineBlood.app/Contents/Resources/ravine_materials.metallib` and loaded via
// `blood_mac_register_material_metallib` with zero runtime LLVM shader compilations.
// `shell_shim.m` says what each draws, and holds the same functions as text for a program without the metallib.
// ABI layouts below match Blood's `pkg/ui/mac/ui_types.metal.inc` and `shaders.metal.inc`.
#include <metal_stdlib>
using namespace metal;
#pragma METAL fp contract(off)

struct QuadInst {
    float4 rect;
    float4 clip;
    uint kind;
    uint flags;
    half4 radii;
    half4 border;
    half4 fill;
    half4 second_ink;
    half4 shadow;
};
static_assert(sizeof(QuadInst) == 80, "QuadInst: size");
static_assert(alignof(QuadInst) == 16, "QuadInst: align");
static_assert(__builtin_offsetof(QuadInst, rect) == 0, "QuadInst.rect: offset");
static_assert(__builtin_offsetof(QuadInst, clip) == 16, "QuadInst.clip: offset");
static_assert(__builtin_offsetof(QuadInst, kind) == 32, "QuadInst.kind: offset");
static_assert(__builtin_offsetof(QuadInst, flags) == 36, "QuadInst.flags: offset");
static_assert(__builtin_offsetof(QuadInst, radii) == 40, "QuadInst.radii: offset");
static_assert(__builtin_offsetof(QuadInst, border) == 48, "QuadInst.border: offset");
static_assert(__builtin_offsetof(QuadInst, fill) == 56, "QuadInst.fill: offset");
static_assert(__builtin_offsetof(QuadInst, second_ink) == 64, "QuadInst.second_ink: offset");
static_assert(__builtin_offsetof(QuadInst, shadow) == 72, "QuadInst.shadow: offset");

struct FrameUniforms {
    float2 viewport_pt;
    float scale;
    uint frame_ix;
};
static_assert(sizeof(FrameUniforms) == 16, "FrameUniforms: size");
static_assert(alignof(FrameUniforms) == 8, "FrameUniforms: align");
static_assert(__builtin_offsetof(FrameUniforms, viewport_pt) == 0, "FrameUniforms.viewport_pt: offset");
static_assert(__builtin_offsetof(FrameUniforms, scale) == 8, "FrameUniforms.scale: offset");
static_assert(__builtin_offsetof(FrameUniforms, frame_ix) == 12, "FrameUniforms.frame_ix: offset");

struct ClipRect {
    float4 rect;
    float4 radii;
};
static_assert(sizeof(ClipRect) == 32, "ClipRect: size");
static_assert(alignof(ClipRect) == 16, "ClipRect: align");
static_assert(__builtin_offsetof(ClipRect, rect) == 0, "ClipRect.rect: offset");
static_assert(__builtin_offsetof(ClipRect, radii) == 16, "ClipRect.radii: offset");

struct QuadVOut {
    float4 pos [[position]];
    float2 pt;
    uint   iid [[flat]];
};

struct QuadFOut {
    float4 color [[color(0), index(0)]];
    float4 mask  [[color(0), index(1)]];
};

static inline QuadFOut quad_over(float4 c) {
    return QuadFOut { c, float4(0.0f, 0.0f, 0.0f, c.a) };
}

static inline float2 frag_pt(float4 pos, float2 viewport_pt, float2 target_px, float scale) {
    float s = max(scale, 1e-4f);
    float2 vp = max(viewport_pt, float2(1.0f));
    float2 px = max(target_px, float2(1.0f));
    return select((pos.xy * vp) / px, pos.xy / s, px == vp * s);
}

static inline bool clip_reject(float4 c, float2 pt) {
    if (!any(c != 0.0f)) return false;
    return !(c.z > 0.0f) || !(c.w > 0.0f) ||
           pt.x < c.x || pt.x >= c.x + c.z ||
           pt.y < c.y || pt.y >= c.y + c.w;
}

static inline float clip_coverage(ClipRect cr, float2 pt, float aa) {
    float4 c = cr.rect;
    if (!any(c != 0.0f)) return 1.0f;
    float x0 = c.x, y0 = c.y, x1 = c.x + c.z, y1 = c.y + c.w;
    if (!(c.z > 0.0f && c.w > 0.0f && c.z < 1e9f && c.w < 1e9f) ||
        !(pt.x >= x0 && pt.x <= x1 && pt.y >= y0 && pt.y <= y1)) {
        return 0.0f;
    }
    float tl = (cr.radii.x > 0.01f && cr.radii.x < 1e9f) ? cr.radii.x : 0.0f;
    float tr = (cr.radii.y > 0.01f && cr.radii.y < 1e9f) ? cr.radii.y : 0.0f;
    float br = (cr.radii.z > 0.01f && cr.radii.z < 1e9f) ? cr.radii.z : 0.0f;
    float bl = (cr.radii.w > 0.01f && cr.radii.w < 1e9f) ? cr.radii.w : 0.0f;
    float max_r = max(max(tl, tr), max(br, bl));
    if (max_r <= 0.01f) return (pt.x < x1 && pt.y < y1) ? 1.0f : 0.0f;
    float2 qbox = float2(max(x0 - pt.x, pt.x - x1), max(y0 - pt.y, pt.y - y1));
    float d = length(max(qbox, float2(0.0f))) + min(max(qbox.x, qbox.y), 0.0f);
    if (tl > 0.0f && pt.x < x0 + tl && pt.y < y0 + tl) d = max(d, length(pt - float2(x0 + tl, y0 + tl)) - tl);
    if (tr > 0.0f && pt.x > x1 - tr && pt.y < y0 + tr) d = max(d, length(pt - float2(x1 - tr, y0 + tr)) - tr);
    if (br > 0.0f && pt.x > x1 - br && pt.y > y1 - br) d = max(d, length(pt - float2(x1 - br, y1 - br)) - br);
    if (bl > 0.0f && pt.x < x0 + bl && pt.y > y1 - bl) d = max(d, length(pt - float2(x0 + bl, y1 - bl)) - bl);
    return clamp(0.5f - d / (2.0f * aa), 0.0f, 1.0f);
}

static inline float poly_erf(float x) {
    float s = sign(x);
    float a = abs(x);
    float t = 1.0f / (1.0f + 0.3275911f * a);
    float y = 1.0f - (((((1.061405429f * t - 1.453152027f) * t) + 1.421413741f) * t - 0.284496736f) * t + 0.254829592f) * t * exp(-a * a);
    return s * y;
}

static inline float shadow_rounded_box(float2 p, float2 half_size, float r, float sigma, bool sharp) {
    float s = max(sigma * 0.5f, 0.5f);
    float inv_s = 1.0f / (1.41421356f * s);
    float2 qa = abs(p);
    if (sharp) {
        float gx = 0.5f * (poly_erf((half_size.x - qa.x) * inv_s) + poly_erf((half_size.x + qa.x) * inv_s));
        float gy = 0.5f * (poly_erf((half_size.y - qa.y) * inv_s) + poly_erf((half_size.y + qa.y) * inv_s));
        return clamp(gx * gy, 0.0f, 1.0f);
    }
    float rad = clamp(r, 0.0f, min(half_size.x, half_size.y));
    float2 q = qa - (half_size - float2(rad));
    float2 qp = max(q, float2(0.0f));
    float d = length(qp) + min(max(q.x, q.y), 0.0f) - rad;
    float base = 0.5f * (1.0f - poly_erf(d * inv_s));
    float delta = 3.0f * s * s / (2.0f * max(rad, 1e-3f));
    float arc = 0.6666667f * base + 0.3333333f * (0.5f * (1.0f - poly_erf((d + delta) * inv_s)));
    float corner_w = 0.0f;
    if (q.x > 0.0f && q.y > 0.0f) {
        corner_w = 1.0f;
    } else if (q.y > 0.0f) {
        corner_w = clamp(0.5f + q.x * (0.5f / s), 0.0f, 1.0f);
    } else if (q.x > 0.0f) {
        corner_w = clamp(0.5f + q.y * (0.5f / s), 0.0f, 1.0f);
    }
    return clamp(mix(base, arc, corner_w), 0.0f, 1.0f);
}

static inline float sdf_rrect(float2 p, float2 half_size, float r, bool squircle) {
    float min_half = min(half_size.x, half_size.y);
    float rad = min(r, min_half);
    float2 q = abs(p) - (half_size - float2(rad));
    float2 qp = max(q, float2(0.0f));
    float outer;
    if (squircle && rad > 1.5f && rad < min_half * 0.95f && qp.x > 0.0f && qp.y > 0.0f) {
        float ratio = rad / max(min_half, 1e-4f);
        float exp_p = mix(2.7f, 2.0f, smoothstep(0.55f, 0.95f, ratio));
        float2 u = qp / rad;
        outer = pow(pow(u.x, exp_p) + pow(u.y, exp_p), 1.0f / exp_p) * rad;
    } else {
        outer = length(qp);
    }
    return outer + min(max(q.x, q.y), 0.0f) - rad;
}

static float cover(float d, float aa) {
    return clamp(0.5f - d / (2.0f * aa), 0.0f, 1.0f);
}

static float clip_of(device const QuadInst &q, device const ClipRect *clips, float2 pt, float aa) {
    if ((q.flags & 32u) == 0u) return clip_reject(q.clip, pt) ? 0.0f : 1.0f;
    uint slot = q.flags >> 16u;
    return slot < 16384u ? clip_coverage(clips[slot], pt, aa) : 0.0f;
}

struct Slab {
    float2 p, h;
    float r, aa, d, cov, clip;
};

static Slab slab_of(float4 pos, device const QuadInst &q, constant FrameUniforms &u,
                    device const ClipRect *clips, float2 target_px) {
    Slab s;
    if (!(q.rect.z > 0.0f && q.rect.w > 0.0f)) {
        s.p = float2(0.0f);
        s.h = float2(0.0f);
        s.r = 0.0f;
        s.aa = 1.0f;
        s.d = 1.0f;
        s.cov = 0.0f;
        s.clip = 0.0f;
        return s;
    }
    float2 pt = frag_pt(pos, u.viewport_pt, target_px, u.scale), end = q.rect.xy + q.rect.zw;
    s.aa = 0.5f / max(u.scale, 1.0f);
    s.clip = clip_of(q, clips, pt, s.aa);
    s.h = q.rect.zw * 0.5f;
    s.p = pt - (q.rect.xy + s.h);
    s.r = max(float(q.radii.x), 0.0f);
    s.d = sdf_rrect(s.p, s.h, s.r, false);
    s.cov = s.r > 0.01f ? cover(s.d, s.aa) : float(all(pt >= q.rect.xy) && all(pt < end));
    return s;
}

static QuadFOut ringed(Slab s, float4 c, float4 ink) {
    float4 k = ink * clamp(s.cov - cover(s.d + 1.0f, s.aa), 0.0f, 1.0f);
    return quad_over((k + c * max(s.cov - k.a, 0.0f)) * s.clip);
}

static float3 rv_lin_to_srgb(float3 c) {
    c = clamp(c, 0.0f, 1.0f);
    return select(1.055f * pow(max(c, 0.0031308f), 1.0f / 2.4f) - 0.055f, c * 12.92f, c <= 0.0031308f);
}

static float3 rv_srgb_to_lin(float3 c) {
    c = clamp(c, 0.0f, 1.0f);
    return select(pow(max(c + 0.055f, 0.09545f) / 1.055f, 2.4f), c / 12.92f, c <= 0.04045f);
}

// How much of its light a raised face keeps `t` of the way down: the foot of a dark face is 9% darker on screen than
// its top, that of a light one 5.5%. A share of the level on screen is that share to the power 2.2 of the light.
static float satin(float4 c, float t) {
    float luma = dot(c.rgb / max(c.a, 0.0005f), float3(0.2126f, 0.7152f, 0.0722f));
    return pow(1.0f - mix(0.09f, 0.055f, smoothstep(0.05f, 0.5f, luma)) * t, 2.2f);
}

fragment QuadFOut rv_raised(QuadVOut in [[stage_in]], device const QuadInst *qs [[buffer(0)]],
                            constant FrameUniforms &u [[buffer(1)]], device const ClipRect *clips [[buffer(2)]],
                            constant float2 &target_px [[buffer(4)]]) {
    device const QuadInst &q = qs[in.iid];
    Slab s = slab_of(in.pos, q, u, clips, target_px);
    if (s.cov * s.clip <= 0.0005f) discard_fragment();
    float4 c = float4(q.fill);
    float lit = float(q.border.x);
    if (lit > 0.0f) {
        float t = clamp((s.p.y + s.h.y) / max(2.0f * s.h.y, 1.0f), 0.0f, 1.0f);
        c.rgb *= satin(c, t);
        float below = cover(sdf_rrect(s.p - float2(0.0f, 1.0f), max(s.h - 1.0f, 0.0f), max(s.r - 1.0f, 0.0f), false), s.aa);
        float lip = cover(s.d + 1.0f, s.aa) * (1.0f - below) * lit;
        c.rgb = c.rgb * (1.0f - lip) + lip * c.a;
    }
    return ringed(s, c, float4(q.second_ink));
}

fragment QuadFOut rv_recess(QuadVOut in [[stage_in]], device const QuadInst *qs [[buffer(0)]],
                            constant FrameUniforms &u [[buffer(1)]], device const ClipRect *clips [[buffer(2)]],
                            constant float2 &target_px [[buffer(4)]]) {
    device const QuadInst &q = qs[in.iid];
    Slab s = slab_of(in.pos, q, u, clips, target_px);
    if (s.cov * s.clip <= 0.0005f) discard_fragment();
    float r = max(s.r - 1.0f, 0.0f);
    float dim = (1.0f - shadow_rounded_box(s.p - float2(0.0f, 1.0f), max(s.h - 1.0f, 0.0f), r, 2.0f, r <= 0.01f)) * float(q.border.x);
    float4 c = float4(q.fill);
    return ringed(s, float4(c.rgb * (1.0f - dim), c.a), float4(q.second_ink));
}

fragment QuadFOut rv_ridge(QuadVOut in [[stage_in]], device const QuadInst *qs [[buffer(0)]],
                           constant FrameUniforms &u [[buffer(1)]], device const ClipRect *clips [[buffer(2)]],
                           constant float2 &target_px [[buffer(4)]]) {
    device const QuadInst &q = qs[in.iid];
    float2 pt = frag_pt(in.pos, u.viewport_pt, target_px, u.scale);
    float w = q.rect.z, y = q.rect.y + q.rect.w - pt.y;
    if (!(w > 0.0f && q.rect.w > 0.0f) || pt.x < q.rect.x || pt.x >= q.rect.x + w || y < -1.0f || y > q.rect.w) discard_fragment();
    float aa = 0.5f / max(u.scale, 1.0f), clip = clip_of(q, clips, pt, aa);
    float h0 = float(q.radii.x), h1 = float(q.border.x), h = mix(h0, h1, (pt.x - q.rect.x) / w), m = (h1 - h0) / w;
    if (clip <= 0.0005f || h < 0.05f) discard_fragment();
    float a = mix(0.05f, 0.24f, clamp(h / max(q.rect.w, 1.0f), 0.0f, 1.0f)) * cover(y - h, aa) * step(0.0f, y);
    float gap = max(q.rect.w / 8.0f, 2.0f), k = clamp(round(y / gap), 1.0f, 7.0f), deep = (h - y) / sqrt(1.0f + m * m);
    float line = cover(abs(y - k * gap) - 0.46f, aa) * smoothstep(0.8f, 2.0f, deep) * (0.32f + 0.056f * (8.0f - k));
    a = line + a * (1.0f - line);
    float crest = cover(abs(deep) - 0.46f, aa) * 0.96f;
    a = crest + a * (1.0f - crest);
    float4 ink = float4(q.fill), under = float4(q.second_ink);
    if (under.a <= 0.0005f) return quad_over(ink * (a * clip));
    float fade = clamp(ink.a, 0.0f, 1.0f);
    if (a <= 0.0005f || fade <= 0.0005f) discard_fragment();
    float3 fg = rv_lin_to_srgb(ink.rgb / max(ink.a, 0.0005f)), bg = rv_lin_to_srgb(under.rgb / under.a);
    return quad_over(float4(rv_srgb_to_lin(mix(bg, fg, a)) * (fade * clip), fade * clip));
}
