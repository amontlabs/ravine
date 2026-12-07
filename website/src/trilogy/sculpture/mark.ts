import { TAU, hash01, lerp } from './math';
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

const inPoly = (x: number, y: number, P: Poly) => {
  let c = false;
  for (let i = 0, j = P.length - 1; i < P.length; j = i++) {
    const [xi, yi] = P[i];
    const [xj, yj] = P[j];
    if (yi > y !== yj > y && x < ((xj - xi) * (y - yi)) / (yj - yi) + xi) c = !c;
  }
  return c;
};

/** n points spread evenly over one part of the mark, in units relative to the mark's centre. */
function fillPoly(P: Poly, n: number): [number, number][] {
  const grid = (d: number) => {
    const out: [number, number][] = [];
    for (let y = 8 + d / 2; y < 56; y += d) for (let x = 8 + d / 2; x < 56; x += d) if (inPoly(x, y, P)) out.push([x - 32, y - 32]);
    return out;
  };
  let lo = 0.4;
  let hi = 6;
  for (let k = 0; k < 28; k++) {
    const d = (lo + hi) / 2;
    if (grid(d).length >= n) lo = d;
    else hi = d;
  }
  const pts = grid(lo);
  let h = 1;
  while (pts.length > n) pts.splice(Math.floor(hash01(h++ * 7919) * pts.length), 1);
  return pts;
}

const targetCache = new Map<number, { upper: [number, number][]; lower: [number, number][] }>();

/**
 * Where each agent lands when a swarm folds into the mark. Roughly 60% take the outer `r` hood
 * and 40% take the isolated inner core (matching their area ratio so density stays even).
 */
export function markSlots(x: Float32Array, y: Float32Array, n: number) {
  let cache = targetCache.get(n);
  if (!cache) {
    const outerCount = Math.round(n * 0.6);
    cache = { upper: fillPoly(MARK_UPPER, outerCount), lower: fillPoly(MARK_LOWER, n - outerCount) };
    targetCache.set(n, cache);
  }
  const tx = new Float32Array(x.length);
  const ty = new Float32Array(x.length);
  // Agents closer to upper-left take the outer `r` hood; lower-right take the inner core.
  const idx = Array.from({ length: n }, (_, i) => i).sort((a, b) => (x[a] + y[a]) - (x[b] + y[b]));
  const halves = [idx.slice(0, cache.upper.length), idx.slice(cache.upper.length)];
  [cache.upper, cache.lower].forEach((T, h) => {
    const pts = halves[h].sort((a, b) => x[a] - x[b]);
    const tg = T.slice().sort((a, b) => a[0] - b[0] || a[1] - b[1]);
    pts.forEach((i, k) => {
      tx[i] = tg[k][0];
      ty[i] = tg[k][1];
    });
  });
  return { tx, ty };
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

/** The full Overhang r mark: outer hood in ink, inner core in Clay. r is half-width in pixels. */
export function paintMark(P: Painter, cx: number, cy: number, r: number, ink: RGB, accent: RGB, alpha: number) {
  const s = r / MARK_HALF;
  paintPoly(P, cx, cy, s, MARK_UPPER, ink, alpha);
  paintPoly(P, cx, cy, s, MARK_LOWER, accent, alpha);
}
