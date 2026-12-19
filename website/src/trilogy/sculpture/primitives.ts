import type { PointerReaction } from './interactive';
import { hullK, paintControlBead } from './mark';
import { TAU, clamp, eIO, eO, hash01, lerp, seg, smooth, type Pt } from './math';
import { Flex } from './membrane';
import { Painter, STAGE_H, STAGE_W } from './paint';
import type { MemSnap, SwarmSnap } from './stage';
import { NP, type SwarmFrame, type SwarmSeeds } from './swarm';
import { css, mix, type RGB } from './tokens';

// =====================================================================================
// Shared geometry, state buffers, painting primitives, physics, motion/pointer helpers,
// optics utilities, and parameterized beat helpers for the sculpture films & Workshop map.
// =====================================================================================

export interface Geo {
  x: number;
  y: number;
  R: number;
}

export type GeoKey = readonly [t0: number, t1: number, to: Geo];

export interface Rect {
  x0: number;
  y0: number;
  x1: number;
  y1: number;
}

export interface Moat {
  x: number;
  y: number;
  r: number;
  a: number;
}

export interface Amber {
  x: number;
  y: number;
  r: number;
  a: number;
  /** 1 while still the real key inside the computer (amber), 0 once Ravine's control (Clay). */
  warm: number;
  /** 0 a disc, 1 the diamond core of the mark. */
  morph: number;
}

export const lerpGeo = (a: Geo, b: Geo, u: number): Geo => ({
  x: lerp(a.x, b.x, u),
  y: lerp(a.y, b.y, u),
  R: lerp(a.R, b.R, u),
});

/** Eases from one resting layout to the next inside each key's window and holds in between. */
export function track(init: Geo, keys: readonly GeoKey[], t: number): Geo {
  let cur = init;
  for (const [t0, t1, g] of keys) {
    if (t <= t0) return cur;
    if (t < t1) return lerpGeo(cur, g, eIO(seg(t, t0, t1)));
    cur = g;
  }
  return cur;
}

/** Piecewise-linear value through [t, v] keys. */
export function curve(keys: readonly (readonly [number, number])[], t: number) {
  if (t <= keys[0][0]) return keys[0][1];
  for (let i = 1; i < keys.length; i++) {
    const [t1, v1] = keys[i];
    if (t < t1) {
      const [t0, v0] = keys[i - 1];
      return lerp(v0, v1, (t - t0) / (t1 - t0));
    }
  }
  return keys[keys.length - 1][1];
}

export const polar = (g: Pt, a: number, d: number): Pt => ({
  x: g.x + Math.cos(a) * d,
  y: g.y + Math.sin(a) * d,
});

export class SwarmBuf {
  readonly x = new Float32Array(NP);
  readonly y = new Float32Array(NP);
  readonly size = new Float32Array(NP);
  readonly col = new Uint8Array(NP); // 0 ink/base, 1 fault/bad, 2 accent, 3 ok
  on = false;
  alpha = 1;
  /** 0 keeps each agent's own size; 1 makes every point the same size (a clean dot matrix). */
  uniform = 0;
  base: RGB | null = null;
  seeds!: SwarmSeeds;
  frame!: SwarmFrame;
}

export class MemBuf {
  on = false;
  x = 0;
  y = 0;
  R = 0;
  alpha = 1;
  start = 0;
  sweep = TAU;
  readonly flex = new Flex();
  offK = 1;
  color: RGB | null = null;
  lw = 0;
  round = false;
  union = false;
  moat = true;
  /** Gap of a dashed boundary, as a share of its dash: 0 is a solid line. */
  dash = 0;
  /** 0 a circle, 1 the octagonal hull of the mark. */
  hull = 0;

  set(g: Geo) {
    this.x = g.x;
    this.y = g.y;
    this.R = g.R;
    return this;
  }

  reset(t: number) {
    this.on = false;
    this.flex.reset(t);
    this.alpha = 1;
    this.start = 0;
    this.sweep = TAU;
    this.offK = 1;
    this.color = null;
    this.lw = 0;
    this.round = false;
    this.union = false;
    this.moat = true;
    this.dash = 0;
    this.hull = 0;
  }
}

// =====================================================================================
// Painting primitives
// =====================================================================================

/** Draws the outside dot field (scaled by P.fieldAlpha) and carves paper moats from an explicit list. */
export function paintField(
  P: Painter,
  img: HTMLCanvasElement | null,
  alpha: number,
  moats: ReadonlyArray<Moat>,
) {
  const eff = clamp(alpha * P.fieldAlpha);
  if (!img || eff <= 0.003) return;
  const c = P.ctx;
  c.save();
  c.setTransform(1, 0, 0, 1, 0, 0);
  c.globalAlpha = eff;
  c.drawImage(img, 0, 0);
  c.restore();
  if (!moats.length) return;
  c.save();
  c.globalCompositeOperation = 'destination-out';
  c.fillStyle = css(P.pal.ink);
  for (let i = 0; i < moats.length; i++) {
    const m = moats[i];
    if (m.a <= 0.003 || m.r <= 0.5) continue;
    c.globalAlpha = clamp(m.a);
    c.beginPath();
    c.arc(m.x, m.y, m.r, 0, TAU);
    c.fill();
  }
  c.restore();
}

/** Draws the outside dot field and carves paper moats directly from active membranes. */
export function paintFieldFromMems(
  P: Painter,
  img: HTMLCanvasElement | null,
  alpha: number,
  mems: readonly MemBuf[],
) {
  const eff = clamp(alpha * P.fieldAlpha);
  if (!img || eff <= 0.003) return;
  const c = P.ctx;
  c.save();
  c.setTransform(1, 0, 0, 1, 0, 0);
  c.globalAlpha = eff;
  c.drawImage(img, 0, 0);
  c.restore();
  // A moat of paper keeps the outside field off every boundary; it opens as the boundary closes.
  c.save();
  c.globalCompositeOperation = 'destination-out';
  c.fillStyle = css(P.pal.ink);
  for (let i = 0; i < mems.length; i++) {
    const m = mems[i];
    if (!m.on || !m.moat || m.sweep < 0.2) continue;
    c.globalAlpha = clamp(m.alpha) * clamp(m.sweep / TAU);
    c.beginPath();
    c.arc(m.x, m.y, m.R + 22 + Math.max(0, m.flex.max()), 0, TAU);
    c.fill();
  }
  c.restore();
}

/**
 * Draws all active swarms and forwards every dot to `P.sink` when WebGL optics are live.
 * - `fourTone = false` (overview / announcement): 3 color buckets `[ink, bad, mix(ink, accent, coreMix)]`, color-major.
 * - `fourTone = true` (architecture): 4 color buckets `[s.base ?? ink, bad, accent, ok]`, swarm-major.
 */
export function paintSwarms(P: Painter, swarms: readonly SwarmBuf[], coreMix = 0, fourTone = false) {
  const c = P.ctx;
  const pal = P.pal;
  const sink = P.sink;
  const draw2D = P.dots2D > 0.003;

  if (fourTone) {
    for (let si = 0; si < swarms.length; si++) {
      const s = swarms[si];
      if (!s.on || s.alpha <= 0.003) continue;
      const cols: RGB[] = [s.base ?? pal.ink, pal.bad, pal.accent, pal.ok];
      const sn = s.seeds.sn;
      for (let g = 0; g < 4; g++) {
        c.beginPath();
        let any = false;
        const a = s.alpha * (g === 0 ? pal.swarm : 1);
        for (let i = 0; i < NP; i++) {
          if (s.col[i] !== g) continue;
          const r = P.PR * sn[i] * s.size[i];
          if (r < 0.15) continue;
          const x = s.x[i];
          const y = s.y[i];
          if (sink) sink.dot(i, x, y, r, cols[g], a);
          if (!draw2D) continue;
          c.moveTo(x + r, y);
          c.arc(x, y, r, 0, TAU);
          any = true;
        }
        if (any) {
          c.globalAlpha = a * P.dots2D;
          c.fillStyle = css(cols[g]);
          c.fill();
        }
      }
    }
    c.globalAlpha = 1;
    return;
  }

  const accentCol = coreMix < 0.999 ? mix(pal.ink, pal.accent, coreMix) : pal.accent;
  const cols: RGB[] = [pal.ink, pal.bad, accentCol];
  for (let g = 0; g < 3; g++) {
    for (let si = 0; si < swarms.length; si++) {
      const s = swarms[si];
      if (!s.on || s.alpha <= 0.003) continue;
      c.beginPath();
      let any = false;
      const sn = s.seeds.sn;
      const a = s.alpha * (g === 0 ? pal.swarm : g === 2 ? lerp(pal.swarm, 1, coreMix) : 1);
      for (let i = 0; i < NP; i++) {
        if (s.col[i] !== g) continue;
        const r = P.PR * (sn[i] + (1 - sn[i]) * s.uniform) * s.size[i];
        if (r < 0.15) continue;
        const x = s.x[i];
        const y = s.y[i];
        if (sink) sink.dot(i, x, y, r, cols[g], a);
        if (!draw2D) continue;
        c.moveTo(x + r, y);
        c.arc(x, y, r, 0, TAU);
        any = true;
      }
      if (any) {
        c.globalAlpha = a * P.dots2D;
        c.fillStyle = css(cols[g]);
        c.fill();
      }
    }
  }
  c.globalAlpha = 1;
}

/** Draws all active membranes, supporting union outline clipping, dashed lock-in, and mark hull morphing. */
export function paintMembranes(P: Painter, mems: readonly MemBuf[]) {
  const c = P.ctx;
  let hasUnion = false;
  for (let i = 0; i < mems.length; i++) {
    if (mems[i].on && mems[i].union) {
      hasUnion = true;
      break;
    }
  }
  const unions = hasUnion ? mems.filter((m) => m.on && m.union) : null;
  for (let o = 0; o < mems.length; o++) {
    const m = mems[o];
    if (!m.on || m.alpha <= 0.003 || m.sweep <= 1e-3) continue;
    const clipped = Boolean(m.union && unions);
    if (clipped || m.dash > 0.002) c.save();
    if (clipped && unions) {
      // Union outline while copies overlap: hide the part of each boundary inside the others.
      for (let j = 0; j < unions.length; j++) {
        const other = unions[j];
        if (other === m) continue;
        const rr = other.R + (j < o ? 0.5 : -0.5);
        c.beginPath();
        c.rect(0, 0, STAGE_W, STAGE_H);
        c.arc(other.x, other.y, Math.max(0.1, rr), 0, TAU);
        c.clip('evenodd');
      }
    }
    P.stroke(m.color ?? P.pal.ink, m.alpha, m.lw > P.BW ? m.lw : P.BW);
    c.lineCap = m.round ? 'round' : 'butt';
    // A dashed boundary locks by closing its gaps until the line is whole.
    if (m.dash > 0.002) c.setLineDash([7, 7 * m.dash]);
    P.ring(m.x, m.y, m.R, m.start, m.sweep, m.flex, m.offK, m.hull);
    c.stroke();
    if (clipped || m.dash > 0.002) c.restore();
  }
  c.lineCap = 'butt';
  c.globalAlpha = 1;
}

export function paintAmber(P: Painter, am: Amber) {
  if (am.a <= 0.003 || am.r <= 0.05) return;
  const color = am.warm > 0 ? mix(P.pal.accent, P.pal.warn, am.warm) : P.pal.accent;
  paintControlBead(P, am.x, am.y, am.r, am.morph, color, am.a);
}

/** Short rail with a calibrated detent around the control, outside the computer. */
export function rail(P: Painter, x: number, y: number, left: number, right: number, close: number, alpha: number) {
  if (alpha <= 0.003) return;
  P.stroke(P.pal.ink, alpha * 0.75, P.HW);
  P.line(x - left, y, x + right, y);
  P.stroke(P.pal.ink, alpha, P.BW);
  for (const sgn of [-1, 1]) {
    const xx = x + sgn * close;
    P.line(xx, y - 8, xx, y + 8);
  }
}

/** Expanding ring: a touch, a click or a flash at one moment. */
export function ripple(
  P: Painter,
  x: number,
  y: number,
  t: number,
  t0: number,
  dur: number,
  r0: number,
  r1: number,
  color: RGB,
  alpha: number,
) {
  const u = seg(t, t0, t0 + dur);
  if (u <= 0 || u >= 1 || alpha <= 0.003) return;
  P.stroke(color, (1 - u) * alpha, color === P.pal.accent ? P.BW : P.HW);
  P.circle(x, y, lerp(r0, r1, eO(u)));
}

/** Classic arrow pointer glyph drawn in vector coordinates. */
export function pointer(P: Painter, x: number, y: number, s: number, alpha: number) {
  const c = P.ctx;
  c.save();
  c.translate(x, y);
  c.scale(s, s);
  c.beginPath();
  c.moveTo(0, 0);
  c.lineTo(0, 20);
  c.lineTo(5, 15);
  c.lineTo(8.6, 22.6);
  c.lineTo(11.8, 21.2);
  c.lineTo(8.2, 13.8);
  c.lineTo(14.6, 13.8);
  c.closePath();
  P.fill(P.pal.paper, alpha);
  c.fill();
  P.stroke(P.pal.ink, alpha, P.BW / s);
  c.lineJoin = 'round';
  c.stroke();
  c.restore();
}

/** A rounded rectangle drawn on from its top-left corner, clockwise; u goes 0 to 1. */
export function drawRoundRectPartial(P: Painter, x: number, y: number, w: number, h: number, r: number, u: number) {
  const c = P.ctx;
  if (u >= 1) {
    c.beginPath();
    c.roundRect(x, y, w, h, r);
    c.stroke();
    return;
  }
  const per = 2 * (w + h);
  c.setLineDash([per * u, per]);
  c.beginPath();
  c.roundRect(x, y, w, h, r);
  c.stroke();
  c.setLineDash([]);
}

/** A vertical hairline that fades in at both ends: the outside record. */
export function spine(P: Painter, x: number, y0: number, y1: number, alpha: number, peak = 0.5, stop = 0.12) {
  if (alpha <= 0.003 || y1 - y0 < 1) return;
  const c = P.ctx;
  const ink = P.pal.ink;
  const gr = c.createLinearGradient(0, y0, 0, y1);
  gr.addColorStop(0, css(ink, 0));
  gr.addColorStop(stop, css(ink, peak * alpha));
  gr.addColorStop(1 - stop, css(ink, peak * alpha));
  gr.addColorStop(1, css(ink, 0));
  c.globalAlpha = 1;
  c.strokeStyle = gr;
  c.lineWidth = P.HW;
  P.line(x, y0, x, y1);
}

/**
 * A rigid hairline collar around a VM, with a vernier of ticks every 5 degrees.
 * `fracture` breaks it into twelve pieces that spring apart in red, then rejoin.
 */
export function collar(
  P: Painter,
  g: Geo,
  alpha: number,
  o: { start?: number; sweep?: number; ticks?: number; fracture?: number; lw?: number; color?: RGB; round?: boolean } = {},
) {
  if (alpha <= 0.003 || g.R <= 1) return;
  const c = P.ctx;
  const pal = P.pal;
  const start = o.start ?? 0;
  const sweep = o.sweep ?? TAU;
  if (sweep <= 1e-3) return;
  const f = o.fracture ?? 0;
  const color = o.color ?? mix(pal.ink, pal.bad, clamp(f * 1.4));
  if (f > 0.002) {
    P.stroke(color, alpha, P.HW * 1.15);
    for (let j = 0; j < 12; j++) {
      const a0 = start + (sweep * j) / 12 + 0.06 * f;
      const a1 = start + (sweep * (j + 1)) / 12 - 0.06 * f;
      const push = f * (5 + 8 * hash01(j + 31));
      const mid = (a0 + a1) / 2;
      const ox = Math.cos(mid) * push;
      const oy = Math.sin(mid) * push;
      c.beginPath();
      c.arc(g.x + ox, g.y + oy, g.R, a0, a1);
      c.stroke();
    }
  } else {
    P.stroke(color, alpha, o.lw && o.lw > P.HW ? o.lw : P.HW);
    c.lineCap = o.round ? 'round' : 'butt';
    c.beginPath();
    c.arc(g.x, g.y, g.R, start, start + sweep);
    c.stroke();
    c.lineCap = 'butt';
  }
  const ta = (o.ticks ?? 0) * alpha * (1 - f);
  if (ta > 0.004) {
    P.stroke(pal.ink, ta, P.HW * 0.85);
    c.beginPath();
    const n = 72;
    for (let k = 0; k < n; k++) {
      const a = (k * TAU) / n;
      let rel = (a - start) % TAU;
      if (rel < 0) rel += TAU;
      if (rel > sweep) continue;
      const len = k % 6 === 0 ? 10 : 5;
      c.moveTo(g.x + Math.cos(a) * (g.R + 4), g.y + Math.sin(a) * (g.R + 4));
      c.lineTo(g.x + Math.cos(a) * (g.R + 4 + len), g.y + Math.sin(a) * (g.R + 4 + len));
    }
    c.stroke();
  }
  c.globalAlpha = 1;
}

/** Whisper-thin octagonal mark aperture hull around a poster boundary, opening on the right. */
export function paintOctagonHull(P: Painter, cx: number, cy: number, hullR: number, open: number, color: RGB, alpha: number) {
  if (alpha <= 0.003) return;
  const c = P.ctx;
  const sweep = TAU - open;
  P.stroke(color, alpha, P.HW);
  c.beginPath();
  for (let j = 0; j <= 180; j++) {
    const a = open / 2 + (sweep * j) / 180;
    const r = hullR * hullK(a);
    const x = cx + Math.cos(a) * r;
    const y = cy + Math.sin(a) * r;
    if (j) c.lineTo(x, y);
    else c.moveTo(x, y);
  }
  c.stroke();
}

/** Accent contact highlight arc when an outside pointer pulls a swarm against its boundary. */
export function paintOutsidePull(
  P: Painter,
  cx: number,
  cy: number,
  R: number,
  flex: Flex,
  rxn: PointerReaction,
  alphaScale: number,
  lwScale: number,
) {
  if (rxn.outsidePull <= 0.04) return;
  const c = P.ctx;
  c.lineCap = 'round';
  P.stroke(P.pal.accent, rxn.outsidePull * alphaScale, P.BW * lwScale);
  P.ring(cx, cy, R, rxn.contactAngle - 0.24, 0.48, flex, 1);
  c.stroke();
  c.lineCap = 'butt';
}

// =====================================================================================
// Swarm displacement & pose-snapshot helpers
// =====================================================================================

/** A wall at x: every agent (except skipped ones) crowds softly against it. */
export function wall(s: SwarmBuf, x: number, band: number, w: number, skip: Uint8Array | null) {
  const x0 = x - band;
  for (let i = 0; i < NP; i++) {
    if (skip && skip[i]) continue;
    const X = s.x[i];
    if (X <= x0) continue;
    s.x[i] = lerp(X, x0 + band * Math.tanh((X - x0) / band), w);
  }
}

/** Pushes agents of a swarm off a rectangle (relative to g), so what is drawn there stays legible. */
export function keepOffRect(
  s: SwarmBuf,
  g: Pt,
  r: Rect,
  w: number,
  pad: number,
  skipMask?: Int8Array | null,
) {
  const x0 = g.x + r.x0 - pad;
  const x1 = g.x + r.x1 + pad;
  const y0 = g.y + r.y0 - pad;
  const y1 = g.y + r.y1 + pad;
  for (let i = 0; i < NP; i++) {
    if (skipMask && skipMask[i] >= 0) continue;
    const x = s.x[i];
    const y = s.y[i];
    if (x <= x0 || x >= x1 || y <= y0 || y >= y1) continue;
    const up = y - y0;
    const down = y1 - y;
    const left = x - x0;
    const right = x1 - x;
    const m = Math.min(up, down, left, right);
    if (m === up) s.y[i] = lerp(y, y0, w);
    else if (m === down) s.y[i] = lerp(y, y1, w);
    else if (m === left) s.x[i] = lerp(x, x0, w);
    else s.x[i] = lerp(x, x1, w);
    // An agent deep inside fades rather than jumping across the middle.
    s.size[i] *= 1 - clamp(w * 8) * smooth(seg(m, 6, 18));
  }
}

/** Pushes agents of a swarm out of a disc, spreading them just outside its edge. */
export function keepOffDisc(s: SwarmBuf, cx: number, cy: number, r: number, w: number) {
  for (let i = 0; i < NP; i++) {
    const dx = s.x[i] - cx;
    const dy = s.y[i] - cy;
    const d = Math.hypot(dx, dy);
    if (d >= r) continue;
    const k = d > 1e-6 ? (r + 6 * (d / r)) / d : 0;
    s.x[i] = lerp(s.x[i], cx + dx * k, w);
    s.y[i] = lerp(s.y[i], cy + dy * k, w);
    s.size[i] *= 1 - clamp(w * 8) * smooth(seg(r - d, 6, 18));
  }
}

/** Opens a soft round clearing of radius r about c in a swarm. */
export function clearDisc(s: SwarmBuf, c: Pt, r: number, w: number) {
  for (let i = 0; i < NP; i++) {
    const dx = s.x[i] - c.x;
    const dy = s.y[i] - c.y;
    const d = Math.hypot(dx, dy);
    if (d >= r) continue;
    if (d < 1e-6) {
      s.size[i] *= 1 - clamp(w * 8);
      continue;
    }
    const to = r + 16 * (1 - d / r);
    const k = lerp(d, to, w) / d;
    s.x[i] = c.x + dx * k;
    s.y[i] = c.y + dy * k;
    s.size[i] *= 1 - clamp(w * 8) * (1 - smooth(seg(d, r * 0.25, r * 0.6)));
  }
}

export function snapMem(m: MemBuf): MemSnap | null {
  return m.on && m.alpha > 0.003 && m.sweep > 1e-3
    ? {
        x: m.x,
        y: m.y,
        R: m.R,
        alpha: m.alpha,
        sweep: m.sweep,
        start: m.start,
        lw: m.lw,
        round: m.round,
        dash: m.dash,
        color: m.color,
        hull: m.hull,
      }
    : null;
}

export function snapSwarm(s: SwarmBuf): SwarmSnap | null {
  return s.on && s.alpha > 0.003
    ? {
        x: s.x,
        y: s.y,
        size: s.size,
        alpha: s.alpha,
        uniform: s.uniform,
        sn: s.seeds.sn,
        baseColor: s.base,
      }
    : null;
}

export function collectMoats(mems: readonly MemBuf[]): Moat[] {
  const moats: Moat[] = [];
  for (let i = 0; i < mems.length; i++) {
    const m = mems[i];
    if (!m.on || !m.moat || m.sweep < 0.2) continue;
    moats.push({ x: m.x, y: m.y, r: m.R + 22, a: clamp(m.alpha) * clamp(m.sweep / TAU) });
  }
  return moats;
}

// =====================================================================================
// Live motion, pointer smoothing & optics helpers
// =====================================================================================

export interface LiveMotionState {
  liveT: number;
  phiOffset: number;
  primaryPhiOffset: number;
  lastAmbientDelta: number;
}

export function createLiveMotion(): LiveMotionState {
  return { liveT: 0, phiOffset: 0, primaryPhiOffset: 0, lastAmbientDelta: 0 };
}

/** Integrates ambient pause-motion phi offsets smoothly without discontinuities across play/pause. */
export function stepLiveMotion(
  st: LiveMotionState,
  rawT: number,
  t: number,
  motionT: number | undefined,
  exportMode: boolean,
  rate: number,
  primaryScale: number,
) {
  const amb = motionT !== undefined ? Math.max(0, motionT - rawT) : 0;
  st.liveT = t + amb;
  if (exportMode) {
    st.phiOffset = 0;
    st.primaryPhiOffset = 0;
    st.lastAmbientDelta = 0;
    return;
  }
  if (amb + 1e-6 < st.lastAmbientDelta) {
    st.phiOffset = 0;
    st.primaryPhiOffset = 0;
  } else if (amb > st.lastAmbientDelta) {
    const dAmb = Math.min(0.1, amb - st.lastAmbientDelta);
    const step = dAmb * rate;
    st.phiOffset += step;
    st.primaryPhiOffset += step * primaryScale;
  }
  st.lastAmbientDelta = amb;
}

export function paintCloseWordmark(
  P: Painter,
  t: number,
  mc: Pt,
  markR: number,
  exportMode: boolean,
  tStart: number,
  tName0: number,
  tName1: number,
  tSub0: number,
  tSub1: number,
  tUrl0: number,
  tUrl1: number,
) {
  if (t < tStart) return;
  const pal = P.pal;
  const base = mc.y + markR + 10;
  P.text('Ravine', mc.x, base + 82, {
    align: 'center',
    face: 'sans',
    size: 64,
    weight: 600,
    ls: -0.01,
    alpha: eO(seg(t, tName0, tName1)),
    halo: false,
  });
  P.text('Open source · Apache-2.0', mc.x, base + 142, {
    align: 'center',
    size: 24,
    color: pal.muted,
    alpha: eO(seg(t, tSub0, tSub1)),
    halo: false,
  });
  if (exportMode) {
    P.text('ravine.sh', mc.x, base + 186, {
      align: 'center',
      size: 24,
      color: pal.accentInk,
      alpha: eO(seg(t, tUrl0, tUrl1)),
      halo: false,
    });
  }
}
