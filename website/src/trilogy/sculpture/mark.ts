import { TAU, hash01, lerp } from './math';
import type { Painter } from './paint';
import type { RGB } from './tokens';

// =====================================================================================
// The Fault Interlock (5A), Skerne's mark: a machined rounded square cleaved along a
// stepped NW->SE boundary into two interlocking halves — upper half in ink, lower half
// in Signal Vermilion. Coordinates are in the mark's own 64-unit box centred on (32, 32),
// spanning 8..56 (half-width 24 units) so stage proportions stay constant across films.
// =====================================================================================

export const MARK_HALF = 24;
/** Nominal half-size of the inner reference node (used for closing circle scaling). */
export const MARK_CORE = 8;

type Poly = readonly (readonly [number, number])[];

// Exact 5A Fault Interlock mapped from [11..53] (span 42, r=5) onto [8..56] (span 48, r=40/7).
const R_CORNER = 40 / 7;
const S = 48 / 42;
const mapX = (x: number) => 32 + (x - 32) * S;
const mapY = (y: number) => 32 + (y - 32) * S;

function cornerArc(cx: number, cy: number, a0: number, a1: number, steps = 8): [number, number][] {
  const pts: [number, number][] = [];
  for (let i = 0; i <= steps; i++) {
    const a = lerp(a0, a1, i / steps);
    pts.push([cx + Math.cos(a) * R_CORNER, cy + Math.sin(a) * R_CORNER]);
  }
  return pts;
}

// Upper slab: top-left arc -> top-right arc -> right edge -> shear step NW -> left edge.
export const MARK_UPPER: Poly = [
  ...cornerArc(8 + R_CORNER, 8 + R_CORNER, Math.PI, Math.PI * 1.5),
  ...cornerArc(56 - R_CORNER, 8 + R_CORNER, Math.PI * 1.5, TAU),
  [56, mapY(35)],
  [mapX(39.24), mapY(35)],
  [mapX(27.24), mapY(23)],
  [8, mapY(23)],
];

// Lower slab: left edge -> shear step SE -> right edge -> bottom-right arc -> bottom-left arc.
export const MARK_LOWER: Poly = [
  [8, mapY(29)],
  [mapX(24.76), mapY(29)],
  [mapX(36.76), mapY(41)],
  [56, mapY(41)],
  ...cornerArc(56 - R_CORNER, 56 - R_CORNER, 0, Math.PI * 0.5),
  ...cornerArc(8 + R_CORNER, 56 - R_CORNER, Math.PI * 0.5, Math.PI),
];

/** Rounded-square outer hull of the mark, centred on the origin (span -24..24). */
const HULL: Poly = [
  ...cornerArc(24 - R_CORNER, 24 - R_CORNER, 0, Math.PI * 0.5, 10),
  ...cornerArc(-24 + R_CORNER, 24 - R_CORNER, Math.PI * 0.5, Math.PI, 10),
  ...cornerArc(-24 + R_CORNER, -24 + R_CORNER, Math.PI, Math.PI * 1.5, 10),
  ...cornerArc(24 - R_CORNER, -24 + R_CORNER, Math.PI * 1.5, TAU, 10),
];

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

/** Distance from the centre to the rounded-square hull along angle a, as a share of the half-width (1 on the axes). */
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

/** n points spread evenly over one slab, in units relative to the mark's centre. */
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
 * Where each agent lands when a swarm folds into the mark. The upper half of the crowd takes the
 * upper slab and the lower half takes the lower slab, sorted left-to-right so paths stay calm.
 * x and y are the agents' positions at the moment the fold starts; the result is in mark units.
 */
export function markSlots(x: Float32Array, y: Float32Array, n: number) {
  let cache = targetCache.get(n);
  if (!cache) {
    const half = Math.floor(n / 2);
    cache = { upper: fillPoly(MARK_UPPER, half), lower: fillPoly(MARK_LOWER, n - half) };
    targetCache.set(n, cache);
  }
  const tx = new Float32Array(x.length);
  const ty = new Float32Array(x.length);
  const idx = Array.from({ length: n }, (_, i) => i).sort((a, b) => y[a] - y[b]);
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
 * Signal Vermilion lower slab as morph reaches 1 during the closing fold.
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

/** The full Fault Interlock mark: upper slab in ink, lower slab in Signal Vermilion. r is half-width in pixels. */
export function paintMark(P: Painter, cx: number, cy: number, r: number, ink: RGB, accent: RGB, alpha: number) {
  const s = r / MARK_HALF;
  paintPoly(P, cx, cy, s, MARK_UPPER, ink, alpha);
  paintPoly(P, cx, cy, s, MARK_LOWER, accent, alpha);
}
