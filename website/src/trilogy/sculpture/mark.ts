import { TAU, lerp } from './math';
import type { Painter } from './paint';
import type { RGB } from './tokens';

// =====================================================================================
// The Overhang r (R1), Ravine's mark: an architectural lowercase `r` hood in ink
// enclosing a concentric isolated core in Clay across a uniform negative-space channel.
// Coordinates live in the mark's own 64-unit box centred on (32, 32), spanning 8..56
// (half-width 24 units) so stage proportions stay constant across films.
// =====================================================================================

export const MARK_HALF = 24;
/** Nominal half-size of the inner reference node (used for closing circle scaling). */
export const MARK_CORE = 8;

type Poly = readonly (readonly [number, number])[];

// Exact R1 Overhang r mapped from [5.6..26.2] x [5.2..26.8] (height 21.6, centre 15.9, 16.0)
// cleanly onto the 48-unit span [8..56] centred on (32, 32).
const S = 48 / 21.6;
const mapX = (x: number) => 32 + (x - 15.9) * S;
const mapY = (y: number) => 32 + (y - 16.0) * S;

/** Optical centre of the inner Clay core (MARK_LOWER), in mark units relative to (32, 32). */
export const MARK_CORE_OFF = { x: (20.6 - 15.9) * S, y: (20.7 - 16.0) * S } as const;

function cubicCurve(
  p0: [number, number],
  p1: [number, number],
  p2: [number, number],
  p3: [number, number],
  steps = 12,
  skipFirst = false,
): [number, number][] {
  const pts: [number, number][] = [];
  for (let i = skipFirst ? 1 : 0; i <= steps; i++) {
    const t = i / steps;
    const m = 1 - t;
    const x = m * m * m * p0[0] + 3 * m * m * t * p1[0] + 3 * m * t * t * p2[0] + t * t * t * p3[0];
    const y = m * m * m * p0[1] + 3 * m * m * t * p1[1] + 3 * m * t * t * p2[1] + t * t * t * p3[1];
    pts.push([mapX(x), mapY(y)]);
  }
  return pts;
}

// Outer `r` hood (immovable outside boundary).
export const MARK_UPPER: Poly = [
  ...cubicCurve([5.6, 14.6], [5.6, 8.4], [9.8, 5.2], [16.0, 5.2], 14, false),
  ...cubicCurve([25.4, 5.2], [25.9, 5.2], [26.2, 5.5], [26.2, 6.0], 4, false),
  ...cubicCurve([26.2, 10.2], [26.2, 10.7], [25.9, 11.0], [25.4, 11.0], 4, false),
  ...cubicCurve([16.6, 11.0], [13.2, 11.0], [11.4, 12.6], [11.4, 15.8], 10, false),
  ...cubicCurve([11.4, 26.0], [11.4, 26.5], [11.1, 26.8], [10.6, 26.8], 4, false),
  ...cubicCurve([6.4, 26.8], [5.9, 26.8], [5.6, 26.5], [5.6, 26.0], 4, false),
];

// Inner isolated core (Clay).
export const MARK_LOWER: Poly = [
  ...cubicCurve([15.0, 17.6], [15.0, 15.8], [16.2, 14.6], [18.0, 14.6], 10, false),
  ...cubicCurve([25.4, 14.6], [25.9, 14.6], [26.2, 14.9], [26.2, 15.4], 4, false),
  ...cubicCurve([26.2, 26.0], [26.2, 26.5], [25.9, 26.8], [25.4, 26.8], 4, false),
  ...cubicCurve([15.8, 26.8], [15.3, 26.8], [15.0, 26.5], [15.0, 26.0], 4, false),
];

/** Outer silhouette hull of the R1 mark, centred on the origin (span ~-23..23 x -24..24). */
const HULL: Poly = [
  ...cubicCurve([5.6, 14.6], [5.6, 8.4], [9.8, 5.2], [16.0, 5.2], 16, false),
  ...cubicCurve([25.4, 5.2], [25.9, 5.2], [26.2, 5.5], [26.2, 6.0], 4, false),
  ...cubicCurve([26.2, 26.0], [26.2, 26.5], [25.9, 26.8], [25.4, 26.8], 4, false),
  ...cubicCurve([6.4, 26.8], [5.9, 26.8], [5.6, 26.5], [5.6, 26.0], 4, false),
].map(([x, y]) => [x - 32, y - 32] as const);

const HULL_STEPS = 720;
const HULL_R = new Float32Array(HULL_STEPS + 1);
for (let k = 0; k <= HULL_STEPS; k++) {
  const a = (k / HULL_STEPS) * TAU;
  const dx = Math.cos(a);
  const dy = Math.sin(a);
  let best = 1e9;
  for (let i = 0; i < HULL.length; i++) {
    const [x1, y1] = HULL[i];
    const [x2, y2] = HULL[(i + 1) % HULL.length];
    const ex = x2 - x1;
    const ey = y2 - y1;
    const den = -dx * ey + ex * dy;
    if (Math.abs(den) < 1e-9) continue;
    const t = (-x1 * ey + ex * y1) / den;
    const u = (dx * y1 - dy * x1) / den;
    if (t > 0 && u >= -1e-6 && u <= 1 + 1e-6 && t < best) best = t;
  }
  HULL_R[k] = best;
}

/** Distance from the centre to the R1 outer hull along angle a, as a share of the half-width. */
export function hullK(a: number) {
  const u = ((((a % TAU) + TAU) % TAU) / TAU) * HULL_STEPS;
  const k = Math.floor(u);
  return lerp(HULL_R[k], HULL_R[Math.min(HULL_STEPS, k + 1)], u - k) / MARK_HALF;
}

const CIRCLE_KAPPA = 0.5522847498;
const HULL_HW = ((26.2 - 15.9) * S) / MARK_HALF; // 22.889 / 24
const HULL_R_SM = (0.8 * S) / MARK_HALF; // 1.778 / 24 (the 3 tight corners)
const HULL_TL_X = ((16.0 - 5.6) * S) / MARK_HALF; // 23.111 / 24
const HULL_TL_Y = ((14.6 - 5.2) * S) / MARK_HALF; // 20.889 / 24

const CORE_HW = (5.6 * S) / MARK_HALF; // 12.444 / 24 (half-width of MARK_LOWER)
const CORE_HH = (6.1 * S) / MARK_HALF; // 13.556 / 24 (half-height of MARK_LOWER)
const CORE_TL = (3.0 * S) / MARK_HALF; // 6.667 / 24 (top-left rounded arch of MARK_LOWER)

/**
 * Traces a smooth, strictly convex morph from a true circle (hull = 0) into the exact R1 outer
 * hull (hull = 1) by tightening each corner's fillet radius directly, avoiding polar-lerp kinks.
 */
export function traceMarkHull(c: CanvasRenderingContext2D, cx: number, cy: number, R: number, hull: number) {
  const hw = lerp(R, R * HULL_HW, hull);
  const hh = R;
  const x0 = cx - hw;
  const x1 = cx + hw;
  const y0 = cy - hh;
  const y1 = cy + hh;

  const r = lerp(R, R * HULL_R_SM, hull);
  const kr = r * CIRCLE_KAPPA;

  const tlx = lerp(R, R * HULL_TL_X, hull);
  const tly = lerp(R, R * HULL_TL_Y, hull);
  const kTLx = lerp(CIRCLE_KAPPA, (16.0 - 9.8) / (16.0 - 5.6), hull);
  const kTLy = lerp(CIRCLE_KAPPA, (14.6 - 8.4) / (14.6 - 5.2), hull);

  c.beginPath();
  // Top-left sweeping arch (matches MARK_UPPER outer cubic at hull = 1)
  c.moveTo(x0, y0 + tly);
  c.bezierCurveTo(x0, y0 + tly * (1 - kTLy), x0 + tlx * (1 - kTLx), y0, x0 + tlx, y0);
  // Top edge -> top-right corner
  c.lineTo(x1 - r, y0);
  c.bezierCurveTo(x1 - r + kr, y0, x1, y0 + r - kr, x1, y0 + r);
  // Right edge -> bottom-right corner
  c.lineTo(x1, y1 - r);
  c.bezierCurveTo(x1, y1 - r + kr, x1 - r + kr, y1, x1 - r, y1);
  // Bottom edge -> bottom-left corner
  c.lineTo(x0 + r, y1);
  c.bezierCurveTo(x0 + r - kr, y1, x0, y1 - r + kr, x0, y1 - r);
  c.closePath();
}

/**
 * Traces a smooth, strictly convex morph from a circle of radius `R` (morph = 0) into the exact
 * MARK_LOWER Clay inner core silhouette at mark half-width `markR` (morph = 1).
 */
export function traceMarkCore(c: CanvasRenderingContext2D, cx: number, cy: number, R: number, markR: number, morph: number) {
  const hw = lerp(R, markR * CORE_HW, morph);
  const hh = lerp(R, markR * CORE_HH, morph);
  const x0 = cx - hw;
  const x1 = cx + hw;
  const y0 = cy - hh;
  const y1 = cy + hh;

  const r = lerp(R, markR * HULL_R_SM, morph);
  const kr = r * CIRCLE_KAPPA;

  const tl = lerp(R, markR * CORE_TL, morph);
  const kTL = lerp(CIRCLE_KAPPA, 0.6, morph);

  c.beginPath();
  c.moveTo(x0, y0 + tl);
  c.bezierCurveTo(x0, y0 + tl * (1 - kTL), x0 + tl * (1 - kTL), y0, x0 + tl, y0);
  c.lineTo(x1 - r, y0);
  c.bezierCurveTo(x1 - r + kr, y0, x1, y0 + r - kr, x1, y0 + r);
  c.lineTo(x1, y1 - r);
  c.bezierCurveTo(x1, y1 - r + kr, x1 - r + kr, y1, x1 - r, y1);
  c.lineTo(x0 + r, y1);
  c.bezierCurveTo(x0 + r - kr, y1, x0, y1 - r + kr, x0, y1 - r);
  c.closePath();
}

const inPoly = (x: number, y: number, P: Poly) => {
  let c = false;
  for (let i = 0, j = P.length - 1; i < P.length; j = i++) {
    const [xi, yi] = P[i];
    const [xj, yj] = P[j];
    if (yi > y !== yj > y && x < ((xj - xi) * (y - yi)) / (yj - yi) + xi) c = !c;
  }
  return c;
};

const distToPolySq = (x: number, y: number, P: Poly) => {
  let best = Infinity;
  for (let i = 0, j = P.length - 1; i < P.length; j = i++) {
    const [ax, ay] = P[j];
    const [bx, by] = P[i];
    const ex = bx - ax;
    const ey = by - ay;
    const lenSq = ex * ex + ey * ey;
    const u = lenSq > 1e-9 ? Math.max(0, Math.min(1, ((x - ax) * ex + (y - ay) * ey) / lenSq)) : 0;
    const dx = x - (ax + ex * u);
    const dy = y - (ay + ey * u);
    const d2 = dx * dx + dy * dy;
    if (d2 < best) best = d2;
  }
  return best;
};

/**
 * Uniform inset dot-matrix samples across both halves of the mark at identical spacing `d`.
 * Every point stays at least `inset` mark units inside its polygon edge (zero edge overhang),
 * and no interior dots are randomly dropped (zero moth-eaten holes).
 */
function sampleMarkGrid(d: number, inset: number) {
  const insetSq = inset * inset;
  const upper: [number, number][] = [];
  const lower: [number, number][] = [];
  // Centre the grid cleanly on (32, 32) so both outer hood and inner core share one exact lattice.
  const kMax = Math.ceil(24 / d);
  for (let ky = -kMax; ky <= kMax; ky++) {
    const y = 32 + ky * d;
    if (y < 8 || y > 56) continue;
    for (let kx = -kMax; kx <= kMax; kx++) {
      const x = 32 + kx * d;
      if (x < 8 || x > 56) continue;
      if (inPoly(x, y, MARK_UPPER) && distToPolySq(x, y, MARK_UPPER) >= insetSq) {
        upper.push([x - 32, y - 32]);
      } else if (inPoly(x, y, MARK_LOWER) && distToPolySq(x, y, MARK_LOWER) >= insetSq) {
        lower.push([x - 32, y - 32]);
      }
    }
  }
  return { upper, lower };
}

const targetCache = new Map<number, { upper: [number, number][]; lower: [number, number][] }>();

/**
 * Where each agent lands when a swarm folds into the Overhang r mark.
 * Returns target coordinates (tx, ty) in mark units and `part`:
 *   0 = outer `r` hood (ink), 1 = inner core (Clay), 2 = surplus agent tucked cleanly into the core.
 */
export function markSlots(x: Float32Array, y: Float32Array, n: number) {
  let cache = targetCache.get(n);
  if (!cache) {
    const inset = 1.25;
    // Find the tightest complete lattice whose total points fit cleanly within `n` (zero holes).
    let lo = 0.8;
    let hi = 6;
    for (let k = 0; k < 28; k++) {
      const d = (lo + hi) / 2;
      const g = sampleMarkGrid(d, inset);
      if (g.upper.length + g.lower.length <= n) hi = d;
      else lo = d;
    }
    cache = sampleMarkGrid(hi, inset);
    targetCache.set(n, cache);
  }
  const tx = new Float32Array(x.length);
  const ty = new Float32Array(x.length);
  const part = new Uint8Array(x.length).fill(2);

  // Partition agents spatially: upper-left fill the `r` hood, lower-right fill the Clay core,
  // and the few surplus agents glide quietly into the Clay core centre and shrink away.
  const idx = Array.from({ length: n }, (_, i) => i).sort((a, b) => (x[a] + y[a]) - (x[b] + y[b]));
  const upperIdx = idx.slice(0, cache.upper.length);
  const lowerIdx = idx.slice(cache.upper.length, cache.upper.length + cache.lower.length);
  const extraIdx = idx.slice(cache.upper.length + cache.lower.length);

  const assignGroup = (indices: number[], targets: [number, number][], tag: number) => {
    const pts = indices.slice().sort((a, b) => x[a] - x[b] || y[a] - y[b]);
    const tg = targets.slice().sort((a, b) => a[0] - b[0] || a[1] - b[1]);
    pts.forEach((i, k) => {
      tx[i] = tg[k][0];
      ty[i] = tg[k][1];
      part[i] = tag;
    });
  };
  assignGroup(upperIdx, cache.upper, 0);
  assignGroup(lowerIdx, cache.lower, 1);
  for (const i of extraIdx) {
    tx[i] = MARK_CORE_OFF.x;
    ty[i] = MARK_CORE_OFF.y;
    part[i] = 2;
  }
  return { tx, ty, part };
}

function paintPoly(P: Painter, cx: number, cy: number, s: number, poly: Poly, color: RGB, alpha: number) {
  if (alpha <= 0.003 || s <= 0) return;
  const c = P.ctx;
  P.fill(color, alpha);
  c.beginPath();
  poly.forEach(([ux, uy], k) => {
    const px = cx + (ux - 32) * s;
    const py = cy + (uy - 32) * s;
    if (k) c.lineTo(px, py);
    else c.moveTo(px, py);
  });
  c.closePath();
  c.fill();
  c.globalAlpha = 1;
}

/**
 * The outside control bead: a filled disc of radius r during the film, dissolving smoothly into the
 * Clay inner core as morph reaches 1 during the closing fold.
 */
export function paintControlBead(P: Painter, x: number, y: number, r: number, morph: number, color: RGB, alpha: number) {
  const a = alpha * (1 - morph);
  if (a <= 0.003 || r <= 0.05) return;
  const c = P.ctx;
  P.fill(color, a);
  c.beginPath();
  c.arc(x, y, Math.max(0.01, r * (1 - 0.35 * morph)), 0, TAU);
  c.fill();
  c.globalAlpha = 1;
}

/** Generates a clean static Overhang r lattice of `n` points centred at `(cx, cy)` with half-size `R`. */
export function markLatticeSwarm(cx: number, cy: number, R: number, n: number) {
  let cache = targetCache.get(n);
  if (!cache) {
    const inset = 1.25;
    let lo = 0.8;
    let hi = 6;
    for (let k = 0; k < 28; k++) {
      const d = (lo + hi) / 2;
      const g = sampleMarkGrid(d, inset);
      if (g.upper.length + g.lower.length <= n) hi = d;
      else lo = d;
    }
    cache = sampleMarkGrid(hi, inset);
    targetCache.set(n, cache);
  }
  const s = R / MARK_HALF;
  const x = new Float32Array(n);
  const y = new Float32Array(n);
  const size = new Float32Array(n);
  const sn = new Float32Array(n).fill(1);
  let k = 0;
  for (const [ux, uy] of cache.upper) {
    x[k] = cx + ux * s;
    y[k] = cy + uy * s;
    size[k] = 1;
    k++;
  }
  for (const [ux, uy] of cache.lower) {
    x[k] = cx + ux * s;
    y[k] = cy + uy * s;
    size[k] = 1;
    k++;
  }
  while (k < n) {
    x[k] = cx + MARK_CORE_OFF.x * s;
    y[k] = cy + MARK_CORE_OFF.y * s;
    size[k] = 0;
    k++;
  }
  return { x, y, size, sn };
}

/** The full Overhang r mark: outer hood in ink, inner core in Clay. r is half-width in pixels. */
export function paintMark(P: Painter, cx: number, cy: number, r: number, ink: RGB, accent: RGB, alpha: number) {
  const s = r / MARK_HALF;
  paintPoly(P, cx, cy, s, MARK_UPPER, ink, alpha);
  paintPoly(P, cx, cy, s, MARK_LOWER, accent, alpha);
}
