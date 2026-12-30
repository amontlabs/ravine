// Ravine custom material fragment shaders for Linux wgpu Vulkan (ui-blood/linux/materials.wgsl).
//
// Pixel-exact WGSL port of ui-blood/mac/shell_shim.m's Metal material shaders:
//   - slot 1: rv_raised  (raised plate with 1pt ring, satin shading, and inner top lip of strength border.x)
//   - slot 2: rv_recess  (recessed plate with 1pt ring and 2pt inner top shadow of strength border.x)
//   - slot 3: rv_ridge   (timeline ridge column with fixed-elevation contours, height-scaled fill, crisp crest)
//
// Struct layouts, packed f16x4 storage encoding (vec2<u32> via unpack2x16float), QuadVOut interface,
// and @group(0) bindings match blood-fork/pkg/ui/linux/shaders.wgsl.inc byte for byte:
//   @group(0) @binding(0) u:     FrameUniforms (uniform)
//   @group(0) @binding(1) quads: array<QuadInst> (storage, read)
//   @group(0) @binding(3) clips: array<ClipRect> (storage, read)
//
// Standard premultiplied source-over blend state (One, OneMinusSrcAlpha) matches wgpu_linux.c make_pso().

struct QuadInst {
    rect: vec4<f32>,
    clip: vec4<f32>,
    kind: u32,
    flags: u32,
    radii: vec2<u32>,
    border: vec2<u32>,
    fill: vec2<u32>,
    second_ink: vec2<u32>,
    shadow: vec2<u32>,
}

struct FrameUniforms {
    viewport_pt: vec2<f32>,
    scale: f32,
    frame_ix: u32,
}

struct ClipRect {
    rect: vec4<f32>,
    radii: vec4<f32>,
}

@group(0) @binding(0) var<uniform> u: FrameUniforms;
@group(0) @binding(1) var<storage, read> quads: array<QuadInst>;
@group(0) @binding(3) var<storage, read> clips: array<ClipRect>;

struct QuadVOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) pt: vec2<f32>,
    @location(1) @interpolate(flat) iid: u32,
}

fn f16x4(v: vec2<u32>) -> vec4<f32> {
    return vec4<f32>(unpack2x16float(v.x), unpack2x16float(v.y));
}

fn to_ndc(pt: vec2<f32>) -> vec4<f32> {
    let vp = max(u.viewport_pt, vec2<f32>(1.0));
    return vec4<f32>((pt.x / vp.x) * 2.0 - 1.0, 1.0 - (pt.y / vp.y) * 2.0, 0.0, 1.0);
}

@vertex
fn quad_vs(@builtin(vertex_index) vid: u32, @builtin(instance_index) iid: u32) -> QuadVOut {
    let q = quads[iid];
    let sh = f16x4(q.shadow);
    // Only a plain rect casts a shadow: material quads pad by 1.5pt for AA and ridge bottom edge.
    let pad = select(1.5, sh.x * 2.4 + abs(sh.y) + 2.0, q.kind == 0u && sh.x > 0.01 && sh.w > 0.001);
    let lo = q.rect.xy - vec2<f32>(pad);
    let hi = q.rect.xy + q.rect.zw + vec2<f32>(pad);
    var corners = array<vec2<f32>, 6>(
        vec2<f32>(lo.x, lo.y), vec2<f32>(hi.x, lo.y), vec2<f32>(lo.x, hi.y),
        vec2<f32>(hi.x, lo.y), vec2<f32>(hi.x, hi.y), vec2<f32>(lo.x, hi.y),
    );
    var out: QuadVOut;
    out.pt = corners[vid];
    out.pos = to_ndc(out.pt);
    out.iid = iid;
    return out;
}

// Logical point coordinates derived directly from rasterized fragment position so adjacent
// quads sharing an edge compute identical bit-for-bit coordinates (matching Metal frag_pt).
fn rv_frag_pt(pos: vec4<f32>) -> vec2<f32> {
    let s = max(u.scale, 1e-4);
    let vp = max(u.viewport_pt, vec2<f32>(1.0));
    let px = max(round(vp * s), vec2<f32>(1.0));
    return select((pos.xy * vp) / px, pos.xy / s, px == vp * s);
}

fn rv_cover(d: f32, aa: f32) -> f32 {
    return clamp(0.5 - d / (2.0 * aa), 0.0, 1.0);
}

// Half-open [x0, x1) x [y0, y1) scissor clip matching Metal clip_reject (no double-blend on shared edges).
fn rv_clip_reject(c: vec4<f32>, pt: vec2<f32>) -> bool {
    if (all(c == vec4<f32>(0.0))) { return false; }
    return !(c.z > 0.0) || !(c.w > 0.0) ||
           pt.x < c.x || pt.x >= c.x + c.z ||
           pt.y < c.y || pt.y >= c.y + c.w;
}

// Exact 4-corner CSG rounded clip coverage in [0, 1] with half-open sharp-rect fast path.
fn rv_clip_coverage(cr: ClipRect, pt: vec2<f32>, aa: f32) -> f32 {
    let c = cr.rect;
    if (all(c == vec4<f32>(0.0))) { return 1.0; }
    let x0 = c.x;
    let y0 = c.y;
    let x1 = c.x + c.z;
    let y1 = c.y + c.w;
    if (!(c.z > 0.0 && c.w > 0.0 && c.z < 1e9 && c.w < 1e9) ||
        !(pt.x >= x0 && pt.x <= x1 && pt.y >= y0 && pt.y <= y1)) {
        return 0.0;
    }
    let tl = select(0.0, cr.radii.x, cr.radii.x > 0.01 && cr.radii.x < 1e9);
    let tr = select(0.0, cr.radii.y, cr.radii.y > 0.01 && cr.radii.y < 1e9);
    let br = select(0.0, cr.radii.z, cr.radii.z > 0.01 && cr.radii.z < 1e9);
    let bl = select(0.0, cr.radii.w, cr.radii.w > 0.01 && cr.radii.w < 1e9);
    let max_r = max(max(tl, tr), max(br, bl));
    if (max_r <= 0.01) {
        return select(0.0, 1.0, pt.x < x1 && pt.y < y1);
    }
    let qbox = vec2<f32>(max(x0 - pt.x, pt.x - x1), max(y0 - pt.y, pt.y - y1));
    var d = length(max(qbox, vec2<f32>(0.0))) + min(max(qbox.x, qbox.y), 0.0);
    if (tl > 0.0 && pt.x < x0 + tl && pt.y < y0 + tl) { d = max(d, length(pt - vec2<f32>(x0 + tl, y0 + tl)) - tl); }
    if (tr > 0.0 && pt.x > x1 - tr && pt.y < y0 + tr) { d = max(d, length(pt - vec2<f32>(x1 - tr, y0 + tr)) - tr); }
    if (br > 0.0 && pt.x > x1 - br && pt.y > y1 - br) { d = max(d, length(pt - vec2<f32>(x1 - br, y1 - br)) - br); }
    if (bl > 0.0 && pt.x < x0 + bl && pt.y > y1 - bl) { d = max(d, length(pt - vec2<f32>(x0 + bl, y1 - bl)) - bl); }
    return clamp(0.5 - d / (2.0 * aa), 0.0, 1.0);
}

fn rv_clip_of(q: QuadInst, pt: vec2<f32>, aa: f32) -> f32 {
    if ((q.flags & 32u) == 0u) {
        return select(1.0, 0.0, rv_clip_reject(q.clip, pt));
    }
    let slot = q.flags >> 16u;
    if (slot < 16384u && slot < arrayLength(&clips)) {
        return rv_clip_coverage(clips[slot], pt, aa);
    }
    return 0.0;
}

// Abramowitz & Stegun 7.1.26 polynomial erf (max error < 1.5e-7) matching shaders.wgsl.inc.
fn rv_poly_erf(x: f32) -> f32 {
    let s = sign(x);
    let a = abs(x);
    let t = 1.0 / (1.0 + 0.3275911 * a);
    let y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-a * a);
    return s * y;
}

// Analytical Gaussian-convolved rounded box shadow matching shaders.wgsl.inc and shaders.metal.inc.
fn rv_shadow_rounded_box(p: vec2<f32>, half_size: vec2<f32>, r: f32, sigma: f32, sharp: bool) -> f32 {
    let s = max(sigma * 0.5, 0.5);
    let inv_s = 1.0 / (1.41421356 * s);
    let qa = abs(p);
    if (sharp) {
        let gx = 0.5 * (rv_poly_erf((half_size.x - qa.x) * inv_s) + rv_poly_erf((half_size.x + qa.x) * inv_s));
        let gy = 0.5 * (rv_poly_erf((half_size.y - qa.y) * inv_s) + rv_poly_erf((half_size.y + qa.y) * inv_s));
        return clamp(gx * gy, 0.0, 1.0);
    }
    let rad = clamp(r, 0.0, min(half_size.x, half_size.y));
    let q = qa - (half_size - vec2<f32>(rad));
    let qp = max(q, vec2<f32>(0.0));
    let d = length(qp) + min(max(q.x, q.y), 0.0) - rad;
    let base = 0.5 * (1.0 - rv_poly_erf(d * inv_s));
    let delta = 3.0 * s * s / (2.0 * max(rad, 1e-3));
    let arc = 0.6666667 * base + 0.3333333 * (0.5 * (1.0 - rv_poly_erf((d + delta) * inv_s)));
    var corner_w = 0.0;
    if (q.x > 0.0 && q.y > 0.0) {
        corner_w = 1.0;
    } else if (q.y > 0.0) {
        corner_w = clamp(0.5 + q.x * (0.5 / s), 0.0, 1.0);
    } else if (q.x > 0.0) {
        corner_w = clamp(0.5 + q.y * (0.5 / s), 0.0, 1.0);
    }
    return clamp(mix(base, arc, corner_w), 0.0, 1.0);
}

// Rounded rectangle SDF matching shaders.wgsl.inc and shaders.metal.inc.
fn rv_sdf_rrect(p: vec2<f32>, half_size: vec2<f32>, r: f32, squircle: bool) -> f32 {
    let min_half = min(half_size.x, half_size.y);
    let rad = min(r, min_half);
    let q = abs(p) - (half_size - vec2<f32>(rad));
    let qp = max(q, vec2<f32>(0.0));
    var outer: f32;
    if (squircle && rad > 1.5 && rad < min_half * 0.95 && qp.x > 0.0 && qp.y > 0.0) {
        let ratio = rad / max(min_half, 1e-4);
        let exp_p = mix(2.7, 2.0, smoothstep(0.55, 0.95, ratio));
        let n = qp / rad;
        outer = pow(pow(n.x, exp_p) + pow(n.y, exp_p), 1.0 / exp_p) * rad;
    } else {
        outer = length(qp);
    }
    return outer + min(max(q.x, q.y), 0.0) - rad;
}

struct RvSlab {
    p: vec2<f32>,
    h: vec2<f32>,
    r: f32,
    aa: f32,
    d: f32,
    cov: f32,
    clip: f32,
}

fn rv_slab_of(pos: vec4<f32>, q: QuadInst) -> RvSlab {
    var s: RvSlab;
    if (!(q.rect.z > 0.0 && q.rect.w > 0.0)) {
        s.cov = 0.0;
        s.clip = 0.0;
        return s;
    }
    let pt = rv_frag_pt(pos);
    let end = q.rect.xy + q.rect.zw;
    s.aa = 0.5 / max(u.scale, 1.0);
    s.clip = rv_clip_of(q, pt, s.aa);
    s.h = q.rect.zw * 0.5;
    s.p = pt - (q.rect.xy + s.h);
    s.r = max(f16x4(q.radii).x, 0.0);
    s.d = rv_sdf_rrect(s.p, s.h, s.r, false);
    let in_box = all(pt >= q.rect.xy) && all(pt < end);
    s.cov = select(select(0.0, 1.0, in_box), rv_cover(s.d, s.aa), s.r > 0.01);
    return s;
}

fn rv_ringed(s: RvSlab, c: vec4<f32>, ink: vec4<f32>) -> vec4<f32> {
    let k = ink * clamp(s.cov - rv_cover(s.d + 1.0, s.aa), 0.0, 1.0);
    return (k + c * max(s.cov - k.a, 0.0)) * s.clip;
}

// How much of its light a raised face keeps `t` of the way down: the foot of a dark face is 9% darker on screen
// than its top, that of a light one 5.5%.
fn rv_satin(c: vec4<f32>, t: f32) -> f32 {
    let luma = dot(c.rgb / max(c.a, 0.0005), vec3<f32>(0.2126, 0.7152, 0.0722));
    return pow(1.0 - mix(0.09, 0.055, smoothstep(0.05, 0.5, luma)) * t, 2.2);
}

// Slot 1: Raised plate with 1pt hairline ring (second_ink), satin shading, and inner top lip (border.x).
@fragment
fn rv_raised(in: QuadVOut) -> @location(0) vec4<f32> {
    let q = quads[in.iid];
    let s = rv_slab_of(in.pos, q);
    if (s.cov * s.clip <= 0.0005) { discard; }
    var c = f16x4(q.fill);
    let lit = f16x4(q.border).x;
    if (lit > 0.0) {
        let t = clamp((s.p.y + s.h.y) / max(2.0 * s.h.y, 1.0), 0.0, 1.0);
        var rgb = c.rgb * rv_satin(c, t);
        let ih = max(s.h - vec2<f32>(1.0), vec2<f32>(0.0));
        let ir = max(s.r - 1.0, 0.0);
        let below = rv_cover(rv_sdf_rrect(s.p - vec2<f32>(0.0, 1.0), ih, ir, false), s.aa);
        let lip = rv_cover(s.d + 1.0, s.aa) * (1.0 - below) * lit;
        rgb = rgb * (1.0 - lip) + vec3<f32>(lip * c.a);
        c = vec4<f32>(rgb, c.a);
    }
    return rv_ringed(s, c, f16x4(q.second_ink));
}

// Slot 2: Recessed plate with 1pt hairline ring (second_ink) and 2pt inner top shadow (border.x).
@fragment
fn rv_recess(in: QuadVOut) -> @location(0) vec4<f32> {
    let q = quads[in.iid];
    let s = rv_slab_of(in.pos, q);
    if (s.cov * s.clip <= 0.0005) { discard; }
    let edge = f16x4(q.border).x;
    let ih = max(s.h - vec2<f32>(1.0), vec2<f32>(0.0));
    let ir = max(s.r - 1.0, 0.0);
    let dim = (1.0 - rv_shadow_rounded_box(s.p - vec2<f32>(0.0, 1.0), ih, ir, 2.0, ir <= 0.01)) * edge;
    let c = f16x4(q.fill);
    return rv_ringed(s, vec4<f32>(c.rgb * (1.0 - dim), c.a), f16x4(q.second_ink));
}

fn rv_lin_to_srgb(c: vec3<f32>) -> vec3<f32> {
    let cc = clamp(c, vec3<f32>(0.0), vec3<f32>(1.0));
    let hi = 1.055 * pow(max(cc, vec3<f32>(0.0031308)), vec3<f32>(1.0 / 2.4)) - vec3<f32>(0.055);
    let lo = cc * 12.92;
    return select(hi, lo, cc <= vec3<f32>(0.0031308));
}

fn rv_srgb_to_lin(c: vec3<f32>) -> vec3<f32> {
    let cc = clamp(c, vec3<f32>(0.0), vec3<f32>(1.0));
    let hi = pow(max(cc + vec3<f32>(0.055), vec3<f32>(0.09545)) / 1.055, vec3<f32>(2.4));
    let lo = cc / 12.92;
    return select(hi, lo, cc <= vec3<f32>(0.04045));
}

// Slot 3: Timeline ridge column, crest interpolating radii.x -> border.x points above the bottom,
// rendered with fixed-elevation contour steps, height-scaled fill, and a crisp crest. Blends in sRGB over second_ink when opaque, else linear.
@fragment
fn rv_ridge(in: QuadVOut) -> @location(0) vec4<f32> {
    let q = quads[in.iid];
    let pt = rv_frag_pt(in.pos);
    let w = q.rect.z;
    let y = q.rect.y + q.rect.w - pt.y;
    if (!(w > 0.0 && q.rect.w > 0.0) || pt.x < q.rect.x || pt.x >= q.rect.x + w || y < -1.0 || y > q.rect.w) {
        discard;
    }
    let aa = 0.5 / max(u.scale, 1.0);
    let clip = rv_clip_of(q, pt, aa);
    let h0 = f16x4(q.radii).x;
    let h1 = f16x4(q.border).x;
    let h = mix(h0, h1, (pt.x - q.rect.x) / w);
    let m = (h1 - h0) / w;
    if (clip <= 0.0005 || h < 0.05) { discard; }
    var a = mix(0.05, 0.24, clamp(h / max(q.rect.w, 1.0), 0.0, 1.0)) * rv_cover(y - h, aa) * step(0.0, y);
    let gap = max(q.rect.w / 8.0, 2.0);
    let k = clamp(round(y / gap), 1.0, 7.0);
    let deep = (h - y) / sqrt(1.0 + m * m);
    let line = rv_cover(abs(y - k * gap) - 0.46, aa) * smoothstep(0.8, 2.0, deep) * (0.32 + 0.056 * (8.0 - k));
    a = line + a * (1.0 - line);
    let crest = rv_cover(abs(deep) - 0.46, aa) * 0.96;
    a = crest + a * (1.0 - crest);
    let ink = f16x4(q.fill);
    let under = f16x4(q.second_ink);
    if (under.a <= 0.0005) {
        return ink * (a * clip);
    }
    let fade = clamp(ink.a, 0.0, 1.0);
    if (a <= 0.0005 || fade <= 0.0005) { discard; }
    let fg = rv_lin_to_srgb(ink.rgb / max(ink.a, 0.0005));
    let bg = rv_lin_to_srgb(under.rgb / under.a);
    return vec4<f32>(rv_srgb_to_lin(mix(bg, fg, a)) * (fade * clip), fade * clip);
}
