import type { StageCanvasController, StageCanvasOptions, StagePointer, ThemeMode } from '../types';
import { SwarmPointerState, paintPointerField, reactSwarmToPointer } from './interactive';
import { angDiff, clamp, eIO, eO, lerp, seg, TAU, type Pt } from './math';
import { MARK_CORE, MARK_CORE_OFF, MARK_HALF, markLatticeSwarm, paintMark } from './mark';
import { Flex } from './membrane';
import { acquireOptics, acquireOpticsSync, disposeSharedOptics, opticsAllowed, type Optics, type OpticsLease } from './optics';
import { Painter, STAGE_H, STAGE_W, buildField } from './paint';
import { NP, assignByX, type SwarmSeeds } from './swarm';
import { MONO, SANS, css, mix, readPalette, type RGB, type SculpturePalette } from './tokens';

// The faces the film draws with; all are bundled with the site.
const FACES = [`400 22px ${MONO}`, `500 22px ${MONO}`, `600 64px ${SANS}`];

export interface DrawPassOptions {
  /** Skip shared hero geometry (dot field, swarms, membranes, helper collar, engine ring, amber bead) to draw chrome only. */
  skipHero?: boolean;
}

export interface MemSnap {
  x: number;
  y: number;
  R: number;
  alpha: number;
  sweep: number;
  start: number;
  lw?: number;
  round?: boolean;
  dash?: number;
  color?: RGB | null;
  hull?: number;
}

export interface CollarSnap {
  x: number;
  y: number;
  R: number;
  alpha: number;
  sweep: number;
  start: number;
  ticks: number;
  lw?: number;
  round?: boolean;
}

export interface EngineSnap {
  x: number;
  y: number;
  R: number;
  alpha: number;
  sweep: number;
  start: number;
  dbl: number;
  handAlpha: number;
  handAngle: number;
  lw?: number;
  round?: boolean;
  color?: RGB | null;
}

export interface SwarmSnap {
  x: Float32Array;
  y: Float32Array;
  size: Float32Array;
  alpha: number;
  uniform: number;
  sn: Float32Array;
  baseColor?: RGB | null;
}

export interface MarkSnap {
  x: number;
  y: number;
  R: number;
  alpha: number;
}

export interface SculpturePose {
  kind: 'poster' | 'film';
  mem: MemSnap | null;
  extraMems?: Array<MemSnap | null>;
  collar: CollarSnap | null;
  engine?: EngineSnap | null;
  label: { text: string; x: number; y: number; alpha: number } | null;
  swarm: SwarmSnap | null;
  extraSwarms?: Array<SwarmSnap | null>;
  amber: { x: number; y: number; r: number; alpha: number } | null;
  mark?: MarkSnap | null;
  fieldAlpha: number;
  moats: Array<{ x: number; y: number; r: number; a: number }>;
}

export interface PosterChromeState {
  /** 0..1 visibility and choreographed settle progress for this poster's secondary primitives. */
  progress: number;
  /** 'in' when arriving, 'out' when leaving. */
  dir: 'in' | 'out';
  /** Current primary computer geometry during morph (or resting poster geometry). */
  geo: { x: number; y: number; R: number };
  /** Current amber bead coordinates during morph (or resting poster bead). */
  amber: { x: number; y: number };
  /** Pointer focus (0..1) near this poster's outside control anchor. */
  controlFocus: number;
  /** When true, skip drawing the helper collar because the transition composites it smoothly itself. */
  skipCollar?: boolean;
}

export interface PosterMeta {
  mem: { x: number; y: number; R: number };
  collar: { R: number; ticks: number; alpha: number } | null;
  amber: { x: number; y: number; r: number };
  label: { text: string; yOff: number };
  primaryMoatR: number;
  extraMoats: Array<{ x: number; y: number; r: number; a: number }>;
  seeds: SwarmSeeds;
  controlPt: Pt;
  bulge?: { a: number; w: number; amp: number } | null;
}

export interface LaunchTarget {
  mem: MemSnap | null;
  collar: CollarSnap | null;
  label: { text: string; x: number; y: number; alpha: number } | null;
  swarmSize: Float32Array;
  swarmAlpha: number;
  seeds: SwarmSeeds;
  fieldAlpha: number;
  moats: Array<{ x: number; y: number; r: number; a: number }>;
}

export interface SculptureFilm {
  setCalm(reduced: boolean): void;
  draw(P: Painter, t: number, fieldImg: HTMLCanvasElement | null, motionT?: number, opts?: DrawPassOptions): void;
  drawPoster(
    P: Painter,
    motionT: number,
    fieldImg: HTMLCanvasElement | null,
    pointer?: StagePointer | null,
    pointerState?: SwarmPointerState | null,
  ): void;
  capturePose?(): SculpturePose;
  evalPosterPose?(motionT: number, outX: Float32Array, outY: Float32Array, ptrPresence?: number): PosterMeta;
  drawPosterChrome?(P: Painter, motionT: number, st: PosterChromeState): void;
  setLaunchedFromPoster?(live: boolean): void;
  evalLaunchTarget?(t: number, motionT: number, outX: Float32Array, outY: Float32Array): LaunchTarget;
}

interface ActiveTransition {
  kind: 'poster-morph' | 'launch' | 'film-dissolve' | 'seek-morph';
  startSec: number;
  dur: number;
  fromFilm: SculptureFilm;
  fromPose: SculpturePose;
  pair: Int16Array | null;
  extraPairs: Array<Int16Array | null>;
  /** Poster base positions at transition start so outgoing poster swarms can keep swimming smoothly. */
  fromBaseX: Float32Array | null;
  fromBaseY: Float32Array | null;
  /** Synthesized lattice swarm when unfolding out of or folding into a closing Overhang r mark. */
  fromMarkSwarm: SwarmSnap | null;
  toMarkSwarm: SwarmSnap | null;
  hasSnap: boolean;
  hasOutChrome: boolean;
  /** Last composited incoming chrome alpha (used when redirecting a seek-morph mid-flight). */
  lastInChromeA: number;
}

/** Seconds the optical chamber takes to fade in over the 2D agents it replaces. */
const OPTICS_FADE = 0.7;
/** Largest tilt of the chamber under the pointer: four degrees. */
const OPTICS_TILT = (4 * Math.PI) / 180;

const smoothstep01 = (u: number) => u * u * (3 - 2 * u);

const nowSec = () => (typeof performance !== 'undefined' ? performance.now() / 1000 : Date.now() / 1000);

function cloneSwarm(s: SwarmSnap | null | undefined): SwarmSnap | null {
  if (!s) return null;
  return {
    x: new Float32Array(s.x),
    y: new Float32Array(s.y),
    size: new Float32Array(s.size),
    alpha: s.alpha,
    uniform: s.uniform,
    sn: new Float32Array(s.sn),
    baseColor: s.baseColor ? [...s.baseColor] as RGB : null,
  };
}

function clonePose(p: SculpturePose): SculpturePose {
  return {
    kind: p.kind,
    mem: p.mem ? { ...p.mem, color: p.mem.color ? ([...p.mem.color] as RGB) : null } : null,
    extraMems: p.extraMems?.map((m) => (m ? { ...m, color: m.color ? ([...m.color] as RGB) : null } : null)),
    collar: p.collar ? { ...p.collar } : null,
    engine: p.engine ? { ...p.engine, color: p.engine.color ? ([...p.engine.color] as RGB) : null } : null,
    label: p.label ? { ...p.label } : null,
    swarm: cloneSwarm(p.swarm),
    extraSwarms: p.extraSwarms?.map((s) => cloneSwarm(s)),
    amber: p.amber ? { ...p.amber } : null,
    mark: p.mark ? { ...p.mark } : null,
    fieldAlpha: p.fieldAlpha,
    moats: p.moats.map((m) => ({ ...m })),
  };
}

function markCorePt(m: MarkSnap): Pt {
  const s = m.R / MARK_HALF;
  return { x: m.x + MARK_CORE_OFF.x * s, y: m.y + MARK_CORE_OFF.y * s };
}

function makeMarkSwarmSnap(m: MarkSnap): SwarmSnap {
  const { x, y, size, sn } = markLatticeSwarm(m.x, m.y, m.R, NP);
  return { x, y, size, alpha: m.alpha, uniform: 1, sn, baseColor: null };
}

function pairSwarms(from: SwarmSnap, to: SwarmSnap): Int16Array {
  const targets: Pt[] = new Array(NP);
  for (let i = 0; i < NP; i++) targets[i] = { x: to.x[i], y: to.y[i] };
  return assignByX(from.x, from.y, targets);
}

function paintFieldWithMoats(
  P: Painter,
  img: HTMLCanvasElement | null,
  alpha: number,
  moats: ReadonlyArray<{ x: number; y: number; r: number; a: number }>,
) {
  if (!img || alpha <= 0.003) return;
  const c = P.ctx;
  c.save();
  c.setTransform(1, 0, 0, 1, 0, 0);
  c.globalAlpha = clamp(alpha);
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

function paintMemSnap(P: Painter, m: MemSnap) {
  if (m.alpha <= 0.003 || m.sweep <= 1e-3 || m.R <= 0.5) return;
  const c = P.ctx;
  const lw = m.lw && m.lw > P.BW ? m.lw : P.BW;
  P.stroke(m.color ?? P.pal.ink, m.alpha, lw);
  c.lineCap = m.round ? 'round' : 'butt';
  if (m.dash && m.dash > 0.002) c.setLineDash([7, 7 * m.dash]);
  P.ring(m.x, m.y, m.R, m.start, m.sweep, null, 0, m.hull ?? 0);
  c.stroke();
  c.setLineDash([]);
  c.lineCap = 'butt';
  c.globalAlpha = 1;
}

function paintCollarSnap(P: Painter, col: CollarSnap) {
  if (col.alpha <= 0.003 || col.sweep <= 1e-3 || col.R <= 1) return;
  const c = P.ctx;
  P.stroke(P.pal.ink, col.alpha, col.lw && col.lw > P.HW ? col.lw : P.HW);
  c.lineCap = col.round ? 'round' : 'butt';
  c.beginPath();
  c.arc(col.x, col.y, col.R, col.start, col.start + col.sweep);
  c.stroke();
  c.lineCap = 'butt';
  const ta = col.ticks * col.alpha;
  if (ta > 0.004) {
    P.stroke(P.pal.ink, ta, P.HW * 0.85);
    c.beginPath();
    const n = 72;
    for (let k = 0; k < n; k++) {
      const a = (k * TAU) / n;
      let rel = (a - col.start) % TAU;
      if (rel < 0) rel += TAU;
      if (rel > col.sweep) continue;
      const len = k % 6 === 0 ? 10 : 5;
      c.moveTo(col.x + Math.cos(a) * (col.R + 4), col.y + Math.sin(a) * (col.R + 4));
      c.lineTo(col.x + Math.cos(a) * (col.R + 4 + len), col.y + Math.sin(a) * (col.R + 4 + len));
    }
    c.stroke();
  }
  c.globalAlpha = 1;
}

function paintEngineSnap(P: Painter, eng: EngineSnap) {
  if (eng.alpha <= 0.003 || eng.sweep <= 1e-3 || eng.R <= 0.5) return;
  const c = P.ctx;
  const baseLw = eng.lw && eng.lw > P.HW * 1.2 ? eng.lw : P.HW * 1.2;
  P.stroke(eng.color ?? P.pal.ink, eng.alpha, baseLw);
  c.lineCap = eng.round ? 'round' : 'butt';
  c.beginPath();
  c.arc(eng.x, eng.y, eng.R, eng.start, eng.start + eng.sweep);
  c.stroke();
  c.lineCap = 'butt';
  if (eng.dbl > 0.003) {
    P.stroke(P.pal.ink, 0.6 * eng.alpha * eng.dbl, P.HW);
    c.beginPath();
    c.arc(eng.x, eng.y, Math.max(1, eng.R - 8 * eng.dbl), eng.start, eng.start + eng.sweep);
    c.stroke();
    if (eng.handAlpha > 0.004) {
      P.stroke(P.pal.ink, 0.8 * eng.handAlpha, P.BW);
      const r1 = eng.R - 8 * eng.dbl - 9;
      const r0 = Math.max(2, r1 - 13);
      if (r1 > r0) {
        P.line(
          eng.x + Math.cos(eng.handAngle) * r0,
          eng.y + Math.sin(eng.handAngle) * r0,
          eng.x + Math.cos(eng.handAngle) * r1,
          eng.y + Math.sin(eng.handAngle) * r1,
        );
      }
    }
  }
  c.globalAlpha = 1;
}

function paintSwarmDots(
  P: Painter,
  xs: Float32Array,
  ys: Float32Array,
  sn: Float32Array,
  sizes: Float32Array | null,
  alpha: number,
  uniform = 0,
  color?: RGB | null,
) {
  if (alpha <= 0.003) return;
  const c = P.ctx;
  const sink = P.sink;
  const draw2D = P.dots2D > 0.003;
  const col = color ?? P.pal.ink;
  c.beginPath();
  let any = false;
  for (let i = 0; i < NP; i++) {
    const sz = sizes ? sizes[i] : 1;
    const r = P.PR * (sn[i] + (1 - sn[i]) * uniform) * sz;
    if (r < 0.15) continue;
    const x = xs[i];
    const y = ys[i];
    if (sink) sink.dot(i, x, y, r, col, clamp(alpha) * P.pal.swarm);
    if (!draw2D) continue;
    c.moveTo(x + r, y);
    c.arc(x, y, r, 0, TAU);
    any = true;
  }
  if (any) {
    c.globalAlpha = clamp(alpha) * P.pal.swarm * P.dots2D;
    c.fillStyle = css(color ?? P.pal.ink);
    c.fill();
  }
  c.globalAlpha = 1;
}

function lerpArc(aStart: number, aSweep: number, bStart: number, bSweep: number, u: number): { start: number; sweep: number } {
  const aFull = aSweep >= TAU - 1e-3;
  const bFull = bSweep >= TAU - 1e-3;
  if (aFull && bFull) return { start: 0, sweep: TAU };
  const s0 = aFull ? bStart : aStart;
  const s1 = bFull ? aStart : bStart;
  return {
    start: s0 + angDiff(s1, s0) * u,
    sweep: lerp(aSweep, bSweep, u),
  };
}

function morphMem(a: MemSnap | null | undefined, b: MemSnap | null | undefined, u: number, e: number, pal: SculpturePalette): MemSnap | null {
  if (a && b) {
    const arc = lerpArc(a.start, a.sweep, b.start, b.sweep, e);
    const colA = a.color ?? pal.ink;
    const colB = b.color ?? pal.ink;
    return {
      x: lerp(a.x, b.x, e),
      y: lerp(a.y, b.y, e),
      R: lerp(a.R, b.R, e),
      alpha: lerp(a.alpha, b.alpha, e),
      start: arc.start,
      sweep: arc.sweep,
      lw: lerp(a.lw ?? 0, b.lw ?? 0, e),
      round: Boolean((e < 0.5 ? a.round : b.round) || (a.round && b.round)),
      dash: lerp(a.dash ?? 0, b.dash ?? 0, e),
      color: a.color || b.color ? mix(colA, colB, e) : null,
      hull: lerp(a.hull ?? 0, b.hull ?? 0, e),
    };
  }
  if (a) {
    const outU = eIO(seg(u, 0, 0.54));
    const sw = a.sweep * (1 - outU);
    return {
      ...a,
      sweep: sw,
      start: a.start + (a.sweep - sw) * 0.5,
      alpha: a.alpha * (1 - eO(seg(u, 0.1, 0.56))),
    };
  }
  if (b) {
    const inU = eIO(seg(u, 0.16, 0.9));
    const sw = b.sweep * inU;
    return {
      ...b,
      sweep: sw,
      start: b.start + (b.sweep - sw) * 0.5,
      alpha: b.alpha * eO(seg(u, 0.14, 0.8)),
    };
  }
  return null;
}

/**
 * Shared sculpture stage host: one persistent transparent 2D canvas over the page's own paper,
 * sized to exact device pixels. Handles smoothed pointer physics on the idle poster, seamless
 * single-canvas geometric morphing across films, launch, and timeline skips, and continuous
 * ambient motion when paused — while offline export remains 100% deterministic.
 */
export function createSculptureStage(
  container: HTMLElement,
  options: StageCanvasOptions,
  initialFilm: SculptureFilm,
): StageCanvasController | null {
  // No 2D canvas (a test runner without one): the film falls back to its typographic scenes.
  if (typeof document === 'undefined' || typeof CanvasRenderingContext2D === 'undefined') return null;
  const canvas = document.createElement('canvas');
  canvas.className = 'st-canvas';
  const ctx = canvas.getContext('2d', { alpha: true });
  if (!ctx) return null;
  container.replaceChildren(canvas);

  let film = initialFilm;
  const field = document.createElement('canvas');
  const snapCanvas = document.createElement('canvas');
  const snapCtx = snapCanvas.getContext('2d', { alpha: true });
  const outChromeCanvas = document.createElement('canvas');
  const outChromeCtx = outChromeCanvas.getContext('2d', { alpha: true });
  const inChromeCanvas = document.createElement('canvas');
  const inChromeCtx = inChromeCanvas.getContext('2d', { alpha: true });

  const painter = new Painter(ctx);
  const outChromePainter = outChromeCtx ? new Painter(outChromeCtx) : null;
  const inChromePainter = inChromeCtx ? new Painter(inChromeCtx) : null;

  let pal: SculpturePalette = readPalette(options.theme);
  let viewScale = 1;
  let k = 1;
  let fieldDirty = true;
  let disposed = false;
  let reduced = false;
  let last: { poster: boolean; t: number; motionT: number } | null = null;

  // The optical chamber (threeStage.ts): shared across Home and Workshop so switching routes
  // reattaches the already-compiled WebGL2 layer on frame 0 without a shader-compile stall.
  let opticsLease: OpticsLease | null = null;
  let optics: Optics | null = null;
  let opticsLoading = false;
  let suspended = false;
  let opticsBorn = 0;
  let opticsDepth = 0;
  let opticsDust = 0;
  let opticsLast = 0;
  let opticsFadeRaf = 0;
  let fieldFade = 1;

  // Shared pointer physics carried smoothly across idle poster switches.
  const pointerState = new SwarmPointerState();
  let rawPtr: { x: number; y: number } | null = null;
  let wasRawInside = false;
  let lastPosterT: number | null = null;
  const ptr: StagePointer = { x: STAGE_W / 2, y: 470, vx: 0, vy: 0, presence: 0 };

  // Scratch buffers for zero-allocation morph frames.
  const toX = new Float32Array(NP);
  const toY = new Float32Array(NP);
  const fromLiveX = new Float32Array(NP);
  const fromLiveY = new Float32Array(NP);
  const curX = new Float32Array(NP);
  const curY = new Float32Array(NP);
  const curSize = new Float32Array(NP);
  const curSn = new Float32Array(NP);
  const exX = [new Float32Array(NP), new Float32Array(NP)];
  const exY = [new Float32Array(NP), new Float32Array(NP)];
  const exSize = [new Float32Array(NP), new Float32Array(NP)];
  const exSn = [new Float32Array(NP), new Float32Array(NP)];
  const morphFlex = new Flex();

  let transition: ActiveTransition | null = null;
  let lastMorphedPose: SculpturePose | null = null;

  const resetPointer = () => {
    rawPtr = null;
    wasRawInside = false;
    lastPosterT = null;
    ptr.vx = 0;
    ptr.vy = 0;
    ptr.presence = 0;
    pointerState.reset();
  };

  const stepPointer = (motionT: number): StagePointer | null => {
    if (options.exportMode || reduced) {
      ptr.presence = 0;
      ptr.vx = 0;
      ptr.vy = 0;
      lastPosterT = motionT;
      pointerState.reset();
      return null;
    }
    const rawDt = lastPosterT === null ? 1 / 60 : motionT - lastPosterT;
    const dt = rawDt <= 0 ? 0 : Math.min(0.05, rawDt);
    lastPosterT = motionT;
    if (dt > 0) {
      const targetP = rawPtr ? 1 : 0;
      const kp = 1 - Math.exp(-dt * (targetP > ptr.presence ? 9.5 : 4.5));
      ptr.presence += (targetP - ptr.presence) * kp;
      if (rawPtr) {
        const kpos = 1 - Math.exp(-dt * 19);
        const nx = ptr.x + (rawPtr.x - ptr.x) * kpos;
        const ny = ptr.y + (rawPtr.y - ptr.y) * kpos;
        let ivx = (nx - ptr.x) / dt;
        let ivy = (ny - ptr.y) / dt;
        const mag = Math.hypot(ivx, ivy);
        if (mag > 1200) {
          const s = 1200 / mag;
          ivx *= s;
          ivy *= s;
        }
        const kv = 1 - Math.exp(-dt * 10);
        ptr.vx += (ivx - ptr.vx) * kv;
        ptr.vy += (ivy - ptr.vy) * kv;
        ptr.x = nx;
        ptr.y = ny;
      } else {
        const decay = Math.exp(-dt * 9);
        ptr.vx *= decay;
        ptr.vy *= decay;
      }
    }
    return ptr.presence > 0.002 ? ptr : null;
  };

  const sizeBacking = () => {
    const dpr = typeof window !== 'undefined' ? window.devicePixelRatio || 1 : 1;
    const ratio = Math.min(2, Math.max(0.25, viewScale * dpr));
    const w = Math.round(STAGE_W * ratio);
    const h = Math.round(STAGE_H * ratio);
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
      field.width = w;
      field.height = h;
      fieldDirty = true;
    }
    k = w / STAGE_W;
  };

  const ensureChromeBacking = () => {
    sizeBacking();
    if (outChromeCanvas.width !== canvas.width || outChromeCanvas.height !== canvas.height) {
      outChromeCanvas.width = canvas.width;
      outChromeCanvas.height = canvas.height;
    }
    if (inChromeCanvas.width !== canvas.width || inChromeCanvas.height !== canvas.height) {
      inChromeCanvas.width = canvas.width;
      inChromeCanvas.height = canvas.height;
    }
  };

  const captureSnap = (): boolean => {
    if (!snapCtx || canvas.width <= 0 || canvas.height <= 0) return false;
    snapCanvas.width = canvas.width;
    snapCanvas.height = canvas.height;
    snapCtx.setTransform(1, 0, 0, 1, 0, 0);
    snapCtx.clearRect(0, 0, snapCanvas.width, snapCanvas.height);
    snapCtx.drawImage(canvas, 0, 0);
    return true;
  };

  const currentPose = (): SculpturePose | null => {
    if (transition && lastMorphedPose) return clonePose(lastMorphedPose);
    return film.capturePose ? clonePose(film.capturePose()) : null;
  };

  const drawPosterMorph = (tr: ActiveTransition, u: number, motionT: number, activePtr: StagePointer | null) => {
    if (!film.evalPosterPose || !film.drawPosterChrome) return false;
    const e = eIO(u);
    const ptrPresence = activePtr ? activePtr.presence : 0;
    const toMeta = film.evalPosterPose(motionT, toX, toY, ptrPresence);
    const fromMark = tr.fromPose.mark ?? null;
    const fromMem =
      tr.fromPose.mem ??
      (fromMark
        ? { x: fromMark.x, y: fromMark.y, R: fromMark.R, alpha: 0, sweep: TAU, start: 0, hull: 1 }
        : {
            x: toMeta.mem.x,
            y: toMeta.mem.y,
            R: toMeta.mem.R * 0.88,
            alpha: 0,
            sweep: TAU,
            start: 0,
            hull: 0,
          });

    const curGeo = {
      x: lerp(fromMem.x, toMeta.mem.x, e),
      y: lerp(fromMem.y, toMeta.mem.y, e),
      R: lerp(fromMem.R, toMeta.mem.R, e),
    };
    const curMemAlpha = fromMark && !tr.fromPose.mem ? eO(seg(u, 0.08, 0.5)) : lerp(fromMem.alpha, 1, eO(seg(u, 0, 0.48)));
    const curMemSweep = lerp(fromMem.sweep, TAU, eIO(seg(u, 0, 0.58)));
    const curMemStart = curMemSweep >= TAU - 1e-3 ? 0 : fromMem.start;
    const curMemHull = lerp(fromMem.hull ?? 0, 0, eIO(seg(u, 0.06, 0.66)));

    const fromAmber = tr.fromPose.amber;
    const markCore = fromMark ? markCorePt(fromMark) : null;
    const curAmber = fromAmber
      ? {
          x: lerp(fromAmber.x, toMeta.amber.x, e),
          y: lerp(fromAmber.y, toMeta.amber.y, e),
          r: lerp(fromAmber.r, toMeta.amber.r, e),
          alpha: lerp(fromAmber.alpha, 1, eO(seg(u, 0, 0.5))),
        }
      : markCore
        ? {
            x: lerp(markCore.x, toMeta.amber.x, e),
            y: lerp(markCore.y, toMeta.amber.y, e),
            r: toMeta.amber.r * lerp(0.75, 1, eO(seg(u, 0.14, 0.65))),
            alpha: eO(seg(u, 0.14, 0.58)),
          }
        : {
            x: toMeta.amber.x,
            y: toMeta.amber.y,
            r: toMeta.amber.r * eO(seg(u, 0.3, 0.92)),
            alpha: eO(seg(u, 0.3, 0.92)),
          };

    const fromSwarm = tr.fromPose.swarm ?? tr.fromMarkSwarm;
    const unfoldingMarkSwarm = !tr.fromPose.swarm && Boolean(tr.fromMarkSwarm);
    const pair = tr.pair;
    const hasLiveOutgoing = Boolean(
      fromSwarm && tr.fromPose.kind === 'poster' && tr.fromFilm.evalPosterPose && tr.fromBaseX && tr.fromBaseY,
    );
    const fromMeta =
      hasLiveOutgoing && tr.fromFilm.evalPosterPose ? tr.fromFilm.evalPosterPose(motionT, fromLiveX, fromLiveY, ptrPresence) : null;

    const toSn = toMeta.seeds.sn;
    for (let i = 0; i < NP; i++) {
      const dst = pair ? pair[i] : i;
      const tx = toX[dst];
      const ty = toY[dst];
      if (fromSwarm) {
        const fx =
          hasLiveOutgoing && tr.fromBaseX ? fromSwarm.x[i] + (fromLiveX[i] - tr.fromBaseX[i]) : fromSwarm.x[i];
        const fy =
          hasLiveOutgoing && tr.fromBaseY ? fromSwarm.y[i] + (fromLiveY[i] - tr.fromBaseY[i]) : fromSwarm.y[i];
        curX[dst] = lerp(fx, tx, e);
        curY[dst] = lerp(fy, ty, e);
        curSize[dst] = lerp(fromSwarm.size[i], 1, e);
        curSn[dst] = lerp(fromSwarm.sn[i], toSn[dst], e);
      } else {
        curX[dst] = tx;
        curY[dst] = ty;
        curSize[dst] = 1;
        curSn[dst] = toSn[dst];
      }
    }

    morphFlex.reset(motionT);
    if (fromMeta?.bulge && 1 - e > 0.004) {
      morphFlex.bulges.push({ a: fromMeta.bulge.a, w: fromMeta.bulge.w, amp: fromMeta.bulge.amp * (1 - e) });
    }
    if (toMeta.bulge && e > 0.004) {
      morphFlex.bulges.push({ a: toMeta.bulge.a, w: toMeta.bulge.w, amp: toMeta.bulge.amp * e });
    }
    const rxn = reactSwarmToPointer(
      curGeo.x,
      curGeo.y,
      curGeo.R,
      curX,
      curY,
      toMeta.seeds,
      morphFlex,
      activePtr,
      curAmber,
      NP,
      pointerState,
    );

    const fromPrimaryMoat = tr.fromPose.moats[0]?.r ?? fromMem.R + 22;
    const moats: Array<{ x: number; y: number; r: number; a: number }> = [
      {
        x: curGeo.x,
        y: curGeo.y,
        r: lerp(fromPrimaryMoat, toMeta.primaryMoatR, e),
        a: clamp(curMemAlpha),
      },
    ];
    const outMoatA = 1 - eO(seg(u, 0, 0.5));
    if (outMoatA > 0.01) {
      for (let i = 1; i < tr.fromPose.moats.length; i++) {
        const m = tr.fromPose.moats[i];
        moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.5, 1, outMoatA), a: m.a * outMoatA });
      }
    }
    const inMoatA = eO(seg(u, 0.2, 0.85));
    if (inMoatA > 0.01) {
      for (let i = 0; i < toMeta.extraMoats.length; i++) {
        const m = toMeta.extraMoats[i];
        moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.5, 1, inMoatA), a: m.a * inMoatA });
      }
    }

    const fieldAlpha = lerp(tr.fromPose.fieldAlpha, 1, eO(seg(u, 0, 0.45)));
    paintFieldWithMoats(painter, field, fieldAlpha, moats);

    const ptrZones = [{ x: curGeo.x, y: curGeo.y, R: moats[0].r - 22 }];
    for (let i = 0; i < toMeta.extraMoats.length; i++) {
      if (inMoatA > 0.25) ptrZones.push({ x: toMeta.extraMoats[i].x, y: toMeta.extraMoats[i].y, R: toMeta.extraMoats[i].r - 20 });
    }
    paintPointerField(painter, activePtr, ptrZones, rxn.controlFocus);

    const outP = 1 - eO(seg(u, 0, 0.48));
    if (outP > 0.004) {
      if (tr.fromPose.kind === 'poster' && tr.fromFilm.drawPosterChrome) {
        tr.fromFilm.drawPosterChrome(painter, motionT, {
          progress: outP,
          dir: 'out',
          geo: curGeo,
          amber: curAmber,
          controlFocus: rxn.controlFocus * outP,
        });
      } else if (tr.hasOutChrome && outChromeCanvas.width > 0) {
        const c = painter.ctx;
        c.save();
        c.setTransform(1, 0, 0, 1, 0, 0);
        c.globalAlpha = 1 - eO(seg(u, 0, 0.34));
        c.drawImage(outChromeCanvas, 0, 0, canvas.width, canvas.height);
        c.restore();
      } else if (tr.hasSnap && snapCanvas.width > 0) {
        const c = painter.ctx;
        c.save();
        c.setTransform(1, 0, 0, 1, 0, 0);
        c.globalAlpha = (1 - eO(seg(u, 0, 0.36))) * 0.85;
        c.drawImage(snapCanvas, 0, 0, canvas.width, canvas.height);
        c.restore();
      }
    }

    const inP = eIO(seg(u, 0.14, 0.96));
    if (inP > 0.004) {
      film.drawPosterChrome(painter, motionT, {
        progress: inP,
        dir: 'in',
        geo: curGeo,
        amber: curAmber,
        controlFocus: rxn.controlFocus * inP,
      });
    }

    const swAlpha = unfoldingMarkSwarm
      ? eO(seg(u, 0.06, 0.34))
      : fromSwarm
        ? lerp(fromSwarm.alpha, 1, eO(seg(u, 0, 0.45)))
        : eO(seg(u, 0.1, 0.6));
    const swUniform = fromSwarm ? lerp(fromSwarm.uniform, 0, e) : 0;
    const swCol = fromSwarm?.baseColor ? mix(fromSwarm.baseColor, pal.ink, e) : null;
    paintSwarmDots(painter, curX, curY, curSn, curSize, swAlpha, swUniform, swCol);

    if (curMemAlpha > 0.003 && curMemSweep > 1e-3) {
      const c = painter.ctx;
      painter.stroke(pal.ink, curMemAlpha, painter.BW);
      painter.ring(curGeo.x, curGeo.y, curGeo.R, curMemStart, curMemSweep, morphFlex, 1 - curMemHull, curMemHull);
      c.stroke();
      if (rxn.outsidePull > 0.04 && curMemHull < 0.05) {
        c.lineCap = 'round';
        painter.stroke(pal.accent, rxn.outsidePull * 0.62 * curMemAlpha, painter.BW * 1.32);
        painter.ring(curGeo.x, curGeo.y, curGeo.R, rxn.contactAngle - 0.24, 0.48, morphFlex, 1);
        c.stroke();
        c.lineCap = 'butt';
      }
    }

    let morphedMark: MarkSnap | null = null;
    if (fromMark) {
      const mA = fromMark.alpha * (1 - eIO(seg(u, 0, 0.44)));
      if (mA > 0.003) {
        const mx = lerp(fromMark.x, toMeta.mem.x, e * 0.22);
        const my = lerp(fromMark.y, toMeta.mem.y, e * 0.22);
        const mR = lerp(fromMark.R, toMeta.mem.R, e * 0.14);
        paintMark(painter, mx, my, mR, pal.ink, pal.accent, mA);
        morphedMark = { x: mx, y: my, R: mR, alpha: mA };
      }
    }

    const fromLblA = tr.fromPose.label?.alpha ?? 0;
    const lblA = lerp(fromLblA, 1, eO(seg(u, 0, 0.5)));
    if (lblA > 0.004) {
      painter.text(toMeta.label.text, curGeo.x, curGeo.y - curGeo.R + toMeta.label.yOff, {
        align: 'center',
        color: pal.muted,
        alpha: lblA,
      });
    }

    if (curAmber.alpha > 0.003 && curAmber.r > 0.05) {
      painter.fill(pal.accent, curAmber.alpha);
      painter.disc(curAmber.x, curAmber.y, curAmber.r + rxn.controlFocus * 1.3);
      painter.ctx.globalAlpha = 1;
    }

    lastMorphedPose = {
      kind: 'poster',
      mem: { ...curGeo, alpha: curMemAlpha, sweep: curMemSweep, start: curMemStart, hull: curMemHull },
      collar: toMeta.collar
        ? {
            x: curGeo.x,
            y: curGeo.y,
            R: curGeo.R + (toMeta.collar.R - toMeta.mem.R),
            alpha: toMeta.collar.alpha * inP,
            sweep: TAU * eIO(seg(inP, 0, 0.85)),
            start: -Math.PI / 2 - (TAU * eIO(seg(inP, 0, 0.85))) / 2,
            ticks: toMeta.collar.ticks * inP,
          }
        : null,
      label: { text: toMeta.label.text, x: curGeo.x, y: curGeo.y - curGeo.R + toMeta.label.yOff, alpha: lblA },
      swarm: {
        x: new Float32Array(curX),
        y: new Float32Array(curY),
        size: new Float32Array(curSize),
        alpha: swAlpha,
        uniform: swUniform,
        sn: new Float32Array(curSn),
        baseColor: swCol,
      },
      amber: { ...curAmber },
      mark: morphedMark,
      fieldAlpha,
      moats,
    };

    return true;
  };

  const drawLaunchMorph = (tr: ActiveTransition, u: number, t: number, motionT: number) => {
    if (!film.evalLaunchTarget || !film.drawPosterChrome) return false;
    const e = eIO(u);
    const target = film.evalLaunchTarget(t, motionT, toX, toY);
    const fromMem = tr.fromPose.mem;
    const toMem = target.mem;

    let curGeo: { x: number; y: number; R: number };
    let memAlpha = 0;
    let memSweep = 0;
    let memStart = 0;
    if (fromMem && toMem) {
      curGeo = {
        x: lerp(fromMem.x, toMem.x, e),
        y: lerp(fromMem.y, toMem.y, e),
        R: lerp(fromMem.R, toMem.R, e),
      };
      memAlpha = lerp(fromMem.alpha, toMem.alpha, e);
      memSweep = TAU;
      memStart = 0;
    } else if (fromMem) {
      const openU = eIO(seg(u, 0, 0.62));
      curGeo = {
        x: fromMem.x - 18 * openU,
        y: fromMem.y,
        R: fromMem.R + 12 * openU,
      };
      memSweep = fromMem.sweep * (1 - openU);
      memStart = Math.PI - memSweep / 2;
      memAlpha = fromMem.alpha * (1 - eO(seg(u, 0.14, 0.64)));
    } else if (toMem) {
      curGeo = { x: toMem.x, y: toMem.y, R: toMem.R };
      memSweep = toMem.sweep * e;
      memStart = toMem.start;
      memAlpha = toMem.alpha * e;
    } else {
      curGeo = { x: STAGE_W / 2, y: 470, R: 240 };
    }

    const fieldAlpha = lerp(tr.fromPose.fieldAlpha, target.fieldAlpha, eO(seg(u, 0, 0.52)));
    const moats: Array<{ x: number; y: number; r: number; a: number }> = [];
    if (target.moats.length && tr.fromPose.moats.length) {
      const fm0 = tr.fromPose.moats[0];
      const tm0 = target.moats[0];
      moats.push({
        x: lerp(fm0.x, tm0.x, e),
        y: lerp(fm0.y, tm0.y, e),
        r: lerp(fm0.r, tm0.r, e),
        a: lerp(fm0.a, tm0.a, e),
      });
      const outMoatA = 1 - eO(seg(u, 0, 0.5));
      if (outMoatA > 0.01) {
        for (let i = 1; i < tr.fromPose.moats.length; i++) {
          const m = tr.fromPose.moats[i];
          moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.5, 1, outMoatA), a: m.a * outMoatA });
        }
      }
    } else if (tr.fromPose.moats.length) {
      const outA = 1 - eO(seg(u, 0, 0.52));
      for (let i = 0; i < tr.fromPose.moats.length; i++) {
        const m = tr.fromPose.moats[i];
        moats.push({ x: m.x, y: m.y, r: m.r, a: m.a * outA });
      }
    }
    paintFieldWithMoats(painter, field, fieldAlpha, moats);

    const outP = 1 - eO(seg(u, 0, 0.54));
    const hasContinuousCollar = Boolean(tr.fromPose.collar && target.collar);
    if (outP > 0.004) {
      film.drawPosterChrome(painter, motionT, {
        progress: outP,
        dir: 'out',
        geo: curGeo,
        amber: tr.fromPose.amber ?? { x: curGeo.x + curGeo.R + 140, y: curGeo.y },
        controlFocus: 0,
        skipCollar: hasContinuousCollar,
      });
    }

    let curCollar: CollarSnap | null = null;
    if (hasContinuousCollar && tr.fromPose.collar && target.collar) {
      const fc = tr.fromPose.collar;
      const tc = target.collar;
      curCollar = {
        x: lerp(fc.x, tc.x, e),
        y: lerp(fc.y, tc.y, e),
        R: lerp(fc.R, tc.R, e),
        alpha: lerp(fc.alpha, tc.alpha, e),
        sweep: TAU,
        start: 0,
        ticks: lerp(fc.ticks, tc.ticks, e),
      };
      paintCollarSnap(painter, curCollar);
    }

    const fromSwarm = tr.fromPose.swarm;
    const pair = tr.pair;
    const toSn = target.seeds.sn;
    for (let i = 0; i < NP; i++) {
      const dst = pair ? pair[i] : i;
      if (fromSwarm) {
        curX[i] = lerp(fromSwarm.x[i], toX[dst], e);
        curY[i] = lerp(fromSwarm.y[i], toY[dst], e);
        curSize[i] = lerp(fromSwarm.size[i], target.swarmSize[dst], e);
        curSn[i] = lerp(fromSwarm.sn[i], toSn[dst], e);
      } else {
        curX[i] = toX[dst];
        curY[i] = toY[dst];
        curSize[i] = target.swarmSize[dst];
        curSn[i] = toSn[dst];
      }
    }
    const swAlpha = fromSwarm ? lerp(fromSwarm.alpha, target.swarmAlpha, e) : target.swarmAlpha * e;
    paintSwarmDots(painter, curX, curY, curSn, curSize, swAlpha, 0);

    if (memAlpha > 0.003 && memSweep > 1e-3) {
      painter.stroke(pal.ink, memAlpha, painter.BW);
      painter.ring(curGeo.x, curGeo.y, curGeo.R, memStart, memSweep, null, 0);
      painter.ctx.stroke();
    }

    if (tr.fromPose.label && target.label) {
      painter.text(target.label.text, lerp(tr.fromPose.label.x, target.label.x, e), lerp(tr.fromPose.label.y, target.label.y, e), {
        align: 'center',
        color: pal.muted,
        alpha: lerp(tr.fromPose.label.alpha, target.label.alpha, e),
      });
    } else if (tr.fromPose.label) {
      const a = tr.fromPose.label.alpha * (1 - eO(seg(u, 0, 0.44)));
      if (a > 0.004) {
        painter.text(tr.fromPose.label.text, curGeo.x, curGeo.y - curGeo.R + 40, {
          align: 'center',
          color: pal.muted,
          alpha: a,
        });
      }
    }

    if (tr.fromPose.amber) {
      const shrink = 1 - eO(seg(u, 0, 0.42));
      const r = tr.fromPose.amber.r * shrink;
      if (r > 0.08) {
        painter.fill(pal.accent, tr.fromPose.amber.alpha * shrink);
        painter.disc(tr.fromPose.amber.x, tr.fromPose.amber.y, r);
        painter.ctx.globalAlpha = 1;
      }
    }

    lastMorphedPose = {
      kind: 'film',
      mem: memAlpha > 0.01 ? { ...curGeo, alpha: memAlpha, sweep: memSweep, start: memStart } : null,
      collar: curCollar,
      label: target.label
        ? {
            text: target.label.text,
            x: tr.fromPose.label ? lerp(tr.fromPose.label.x, target.label.x, e) : target.label.x,
            y: tr.fromPose.label ? lerp(tr.fromPose.label.y, target.label.y, e) : target.label.y,
            alpha: tr.fromPose.label ? lerp(tr.fromPose.label.alpha, target.label.alpha, e) : target.label.alpha * e,
          }
        : null,
      swarm: {
        x: new Float32Array(curX),
        y: new Float32Array(curY),
        size: new Float32Array(curSize),
        alpha: swAlpha,
        uniform: 0,
        sn: new Float32Array(curSn),
      },
      amber: null,
      fieldAlpha,
      moats,
    };

    return true;
  };

  const drawSeekMorph = (tr: ActiveTransition, u: number, t: number, motionT: number) => {
    if (!film.capturePose || !inChromePainter || !outChromeCtx) return false;
    ensureChromeBacking();
    const e = eIO(u);

    // Evaluate live target state + paint incoming scene chrome only into inChromeCanvas.
    inChromePainter.begin(pal, k, viewScale);
    film.draw(inChromePainter, t, null, motionT, { skipHero: true });
    const toPose = film.capturePose();
    const fromPose = tr.fromPose;

    // 1. Shared outside dot field + smoothly morphing paper moats.
    const fieldAlpha = lerp(fromPose.fieldAlpha, toPose.fieldAlpha, eO(seg(u, 0, 0.56)));
    const moats: Array<{ x: number; y: number; r: number; a: number }> = [];
    if (fromPose.moats.length && toPose.moats.length) {
      const fm0 = fromPose.moats[0];
      const tm0 = toPose.moats[0];
      moats.push({
        x: lerp(fm0.x, tm0.x, e),
        y: lerp(fm0.y, tm0.y, e),
        r: lerp(fm0.r, tm0.r, e),
        a: lerp(fm0.a, tm0.a, e),
      });
    } else if (fromPose.moats.length) {
      const outA = 1 - eO(seg(u, 0, 0.5));
      const fm0 = fromPose.moats[0];
      moats.push({ x: fm0.x, y: fm0.y, r: fm0.r, a: fm0.a * outA });
    } else if (toPose.moats.length) {
      const inA = eO(seg(u, 0.16, 0.85));
      const tm0 = toPose.moats[0];
      moats.push({ x: tm0.x, y: tm0.y, r: tm0.r, a: tm0.a * inA });
    }
    const outMoatA = 1 - eO(seg(u, 0, 0.48));
    if (outMoatA > 0.01) {
      for (let i = 1; i < fromPose.moats.length; i++) {
        const m = fromPose.moats[i];
        moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.55, 1, outMoatA), a: m.a * outMoatA });
      }
    }
    const inMoatA = eO(seg(u, 0.2, 0.88));
    if (inMoatA > 0.01) {
      for (let i = 1; i < toPose.moats.length; i++) {
        const m = toPose.moats[i];
        moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.55, 1, inMoatA), a: m.a * inMoatA });
      }
    }
    // Keep a moving paper moat around a gliding engine / Zig core ring too.
    if (fromPose.engine && toPose.engine) {
      const fe = fromPose.engine;
      const te = toPose.engine;
      moats.push({
        x: lerp(fe.x, te.x, e),
        y: lerp(fe.y, te.y, e),
        r: lerp(fe.R, te.R, e) + 18,
        a: lerp(fe.alpha, te.alpha, e),
      });
    }
    paintFieldWithMoats(painter, field, fieldAlpha, moats);

    // 2. Outgoing chrome recedes crisply right as the geometry launches (zero ghost membranes/particles).
    const outChromeA = 1 - eO(seg(u, 0, 0.36));
    if (outChromeA > 0.004 && outChromeCanvas.width > 0) {
      const c = painter.ctx;
      c.save();
      c.setTransform(1, 0, 0, 1, 0, 0);
      c.globalAlpha = outChromeA;
      c.drawImage(outChromeCanvas, 0, 0, canvas.width, canvas.height);
      c.restore();
    }

    // 3. Primary swarm + secondary swarms morphing smoothly in place (including unfolding/folding the closing mark).
    const fromMark = fromPose.mark ?? null;
    const toMark = toPose.mark ?? null;
    let morphedPrimarySwarm: SwarmSnap | null = null;
    const fSw = fromPose.swarm ?? tr.fromMarkSwarm;
    const tSw = toPose.swarm ?? tr.toMarkSwarm;
    const unfoldingMarkSwarm = !fromPose.swarm && Boolean(tr.fromMarkSwarm);
    const foldingMarkSwarm = !toPose.swarm && Boolean(tr.toMarkSwarm);
    if (fSw && tSw) {
      const pair = tr.pair;
      for (let i = 0; i < NP; i++) {
        const dst = pair ? pair[i] : i;
        curX[i] = lerp(fSw.x[i], tSw.x[dst], e);
        curY[i] = lerp(fSw.y[i], tSw.y[dst], e);
        curSize[i] = lerp(fSw.size[i], tSw.size[dst], e);
        curSn[i] = lerp(fSw.sn[i], tSw.sn[dst], e);
      }
      const swAlpha =
        unfoldingMarkSwarm && !foldingMarkSwarm
          ? tSw.alpha * eO(seg(u, 0.06, 0.34))
          : foldingMarkSwarm && !unfoldingMarkSwarm
            ? fSw.alpha * (1 - eIO(seg(u, 0.56, 0.86)))
            : lerp(fSw.alpha, tSw.alpha, e);
      const swUniform = lerp(fSw.uniform, tSw.uniform, e);
      const swCol = fSw.baseColor || tSw.baseColor ? mix(fSw.baseColor ?? pal.ink, tSw.baseColor ?? pal.ink, e) : null;
      paintSwarmDots(painter, curX, curY, curSn, curSize, swAlpha, swUniform, swCol);
      morphedPrimarySwarm = {
        x: new Float32Array(curX),
        y: new Float32Array(curY),
        size: new Float32Array(curSize),
        alpha: swAlpha,
        uniform: swUniform,
        sn: new Float32Array(curSn),
        baseColor: swCol,
      };
    } else if (fSw) {
      const a = fSw.alpha * (1 - eO(seg(u, 0, 0.46)));
      paintSwarmDots(painter, fSw.x, fSw.y, fSw.sn, fSw.size, a, fSw.uniform, fSw.baseColor);
      if (a > 0.01) morphedPrimarySwarm = { ...fSw, alpha: a };
    } else if (tSw) {
      const a = tSw.alpha * eO(seg(u, 0.2, 0.9));
      paintSwarmDots(painter, tSw.x, tSw.y, tSw.sn, tSw.size, a, tSw.uniform, tSw.baseColor);
      if (a > 0.01) morphedPrimarySwarm = { ...tSw, alpha: a };
    }

    const morphedExtraSwarms: Array<SwarmSnap | null> = [];
    for (let j = 0; j < 2; j++) {
      const fa = fromPose.extraSwarms?.[j] ?? null;
      const tb = toPose.extraSwarms?.[j] ?? null;
      if (fa && tb) {
        const ep = tr.extraPairs[j];
        const rx = exX[j];
        const ry = exY[j];
        const rs = exSize[j];
        const rsn = exSn[j];
        for (let i = 0; i < NP; i++) {
          const dst = ep ? ep[i] : i;
          rx[i] = lerp(fa.x[i], tb.x[dst], e);
          ry[i] = lerp(fa.y[i], tb.y[dst], e);
          rs[i] = lerp(fa.size[i], tb.size[dst], e);
          rsn[i] = lerp(fa.sn[i], tb.sn[dst], e);
        }
        const a = lerp(fa.alpha, tb.alpha, e);
        paintSwarmDots(painter, rx, ry, rsn, rs, a, lerp(fa.uniform, tb.uniform, e), null);
        morphedExtraSwarms.push({
          x: new Float32Array(rx),
          y: new Float32Array(ry),
          size: new Float32Array(rs),
          alpha: a,
          uniform: lerp(fa.uniform, tb.uniform, e),
          sn: new Float32Array(rsn),
        });
      } else if (fa) {
        const a = fa.alpha * (1 - eO(seg(u, 0, 0.46)));
        paintSwarmDots(painter, fa.x, fa.y, fa.sn, fa.size, a, fa.uniform, fa.baseColor);
        morphedExtraSwarms.push(a > 0.01 ? { ...fa, alpha: a } : null);
      } else if (tb) {
        const a = tb.alpha * eO(seg(u, 0.22, 0.9));
        paintSwarmDots(painter, tb.x, tb.y, tb.sn, tb.size, a, tb.uniform, tb.baseColor);
        morphedExtraSwarms.push(a > 0.01 ? { ...tb, alpha: a } : null);
      } else {
        morphedExtraSwarms.push(null);
      }
    }

    // 4. Primary + secondary computer membranes morphing cleanly (including un-squaring from / squaring into the mark).
    let morphedMem: MemSnap | null;
    if (!fromPose.mem && fromMark && toPose.mem) {
      const tm = toPose.mem;
      const arc = lerpArc(0, TAU, tm.start, tm.sweep, e);
      morphedMem = {
        x: lerp(fromMark.x, tm.x, e),
        y: lerp(fromMark.y, tm.y, e),
        R: lerp(fromMark.R, tm.R, e),
        alpha: tm.alpha * eO(seg(u, 0.08, 0.46)),
        start: arc.start,
        sweep: arc.sweep,
        lw: tm.lw,
        round: tm.round,
        dash: tm.dash ? tm.dash * e : 0,
        color: tm.color,
        hull: lerp(1, tm.hull ?? 0, eIO(seg(u, 0.06, 0.68))),
      };
    } else if (fromPose.mem && !toPose.mem && toMark) {
      const fm = fromPose.mem;
      const arc = lerpArc(fm.start, fm.sweep, 0, TAU, e);
      morphedMem = {
        x: lerp(fm.x, toMark.x, e),
        y: lerp(fm.y, toMark.y, e),
        R: lerp(fm.R, toMark.R, e),
        alpha: fm.alpha * (1 - eIO(seg(u, 0.52, 0.82))),
        start: arc.start,
        sweep: arc.sweep,
        lw: fm.lw,
        round: fm.round,
        dash: fm.dash ? fm.dash * (1 - e) : 0,
        color: fm.color,
        hull: lerp(fm.hull ?? 0, 1, eIO(seg(u, 0.16, 0.66))),
      };
    } else {
      morphedMem = morphMem(fromPose.mem, toPose.mem, u, e, pal);
    }
    if (morphedMem) paintMemSnap(painter, morphedMem);

    const morphedExtraMems: Array<MemSnap | null> = [];
    for (let j = 0; j < 2; j++) {
      const mm = morphMem(fromPose.extraMems?.[j] ?? null, toPose.extraMems?.[j] ?? null, u, e, pal);
      if (mm) paintMemSnap(painter, mm);
      morphedExtraMems.push(mm);
    }

    // 5. Helper collar (Technical overview) gliding & resizing smoothly.
    let morphedCollar: CollarSnap | null = null;
    if (fromPose.collar && toPose.collar) {
      const fc = fromPose.collar;
      const tc = toPose.collar;
      const arc = lerpArc(fc.start, fc.sweep, tc.start, tc.sweep, e);
      morphedCollar = {
        x: lerp(fc.x, tc.x, e),
        y: lerp(fc.y, tc.y, e),
        R: lerp(fc.R, tc.R, e),
        alpha: lerp(fc.alpha, tc.alpha, e),
        start: arc.start,
        sweep: arc.sweep,
        ticks: lerp(fc.ticks, tc.ticks, e),
        lw: lerp(fc.lw ?? 0, tc.lw ?? 0, e),
        round: Boolean((e < 0.5 ? fc.round : tc.round) || (fc.round && tc.round)),
      };
      paintCollarSnap(painter, morphedCollar);
    } else if (fromPose.collar) {
      const fc = fromPose.collar;
      const outU = eIO(seg(u, 0, 0.52));
      const sw = fc.sweep * (1 - outU);
      morphedCollar = {
        ...fc,
        sweep: sw,
        start: fc.start + (fc.sweep - sw) * 0.5,
        alpha: fc.alpha * (1 - eO(seg(u, 0.1, 0.54))),
      };
      paintCollarSnap(painter, morphedCollar);
    } else if (toPose.collar) {
      const tc = toPose.collar;
      const inU = eIO(seg(u, 0.16, 0.9));
      const sw = tc.sweep * inU;
      morphedCollar = {
        ...tc,
        sweep: sw,
        start: tc.start + (tc.sweep - sw) * 0.5,
        alpha: tc.alpha * eO(seg(u, 0.14, 0.8)),
      };
      paintCollarSnap(painter, morphedCollar);
    }

    // 6. Engine / Zig core ring (Technical overview) gliding & blooming smoothly.
    let morphedEngine: EngineSnap | null = null;
    if (fromPose.engine && toPose.engine) {
      const fe = fromPose.engine;
      const te = toPose.engine;
      const arc = lerpArc(fe.start, fe.sweep, te.start, te.sweep, e);
      morphedEngine = {
        x: lerp(fe.x, te.x, e),
        y: lerp(fe.y, te.y, e),
        R: lerp(fe.R, te.R, e),
        alpha: lerp(fe.alpha, te.alpha, e),
        start: arc.start,
        sweep: arc.sweep,
        dbl: lerp(fe.dbl, te.dbl, e),
        handAlpha: lerp(fe.handAlpha, te.handAlpha, e),
        handAngle: te.handAngle,
        lw: lerp(fe.lw ?? 0, te.lw ?? 0, e),
        round: Boolean((e < 0.5 ? fe.round : te.round) || (fe.round && te.round)),
        color: fe.color || te.color ? mix(fe.color ?? pal.ink, te.color ?? pal.ink, e) : null,
      };
      paintEngineSnap(painter, morphedEngine);
    } else if (fromPose.engine && toMark) {
      const fe = fromPose.engine;
      const core = markCorePt(toMark);
      const coreR = 1.15 * MARK_CORE * (toMark.R / MARK_HALF);
      const outA = 1 - eIO(seg(u, 0.52, 0.82));
      morphedEngine = {
        ...fe,
        x: lerp(fe.x, core.x, e),
        y: lerp(fe.y, core.y, e),
        R: lerp(fe.R, coreR, e),
        alpha: fe.alpha * outA,
        dbl: fe.dbl * (1 - eIO(seg(u, 0, 0.45))),
        handAlpha: fe.handAlpha * (1 - eO(seg(u, 0, 0.35))),
        color: mix(fe.color ?? pal.ink, pal.accent, eIO(seg(u, 0.2, 0.72))),
      };
      paintEngineSnap(painter, morphedEngine);
    } else if (fromPose.engine) {
      const fe = fromPose.engine;
      const outA = 1 - eO(seg(u, 0, 0.48));
      morphedEngine = { ...fe, R: fe.R * lerp(0.65, 1, outA), alpha: fe.alpha * outA, handAlpha: fe.handAlpha * outA };
      paintEngineSnap(painter, morphedEngine);
    } else if (toPose.engine && fromMark) {
      const te = toPose.engine;
      const core = markCorePt(fromMark);
      const coreR = 1.15 * MARK_CORE * (fromMark.R / MARK_HALF);
      const inA = eO(seg(u, 0.12, 0.52));
      morphedEngine = {
        ...te,
        x: lerp(core.x, te.x, e),
        y: lerp(core.y, te.y, e),
        R: lerp(coreR, te.R, e),
        alpha: te.alpha * inA,
        dbl: te.dbl * eIO(seg(u, 0.35, 0.9)),
        handAlpha: te.handAlpha * eO(seg(u, 0.45, 0.95)),
        color: mix(pal.accent, te.color ?? pal.ink, eIO(seg(u, 0.18, 0.72))),
      };
      paintEngineSnap(painter, morphedEngine);
    } else if (toPose.engine) {
      const te = toPose.engine;
      const inA = eO(seg(u, 0.2, 0.92));
      morphedEngine = { ...te, R: te.R * lerp(0.65, 1, inA), alpha: te.alpha * inA, handAlpha: te.handAlpha * inA };
      paintEngineSnap(painter, morphedEngine);
    }

    // 7. Incoming scene chrome blooms cleanly onto the arriving rings once geometry settles in.
    const inChromeA = eO(seg(u, 0.44, 0.96));
    tr.lastInChromeA = inChromeA;
    if (inChromeA > 0.004 && inChromeCanvas.width > 0) {
      const c = painter.ctx;
      c.save();
      c.setTransform(1, 0, 0, 1, 0, 0);
      c.globalAlpha = inChromeA;
      c.drawImage(inChromeCanvas, 0, 0, canvas.width, canvas.height);
      c.restore();
    }

    // 8. Closing Overhang r mark folding in or unfolding out cleanly.
    let morphedMark: MarkSnap | null = null;
    if (fromMark && toMark) {
      morphedMark = {
        x: lerp(fromMark.x, toMark.x, e),
        y: lerp(fromMark.y, toMark.y, e),
        R: lerp(fromMark.R, toMark.R, e),
        alpha: lerp(fromMark.alpha, toMark.alpha, e),
      };
    } else if (fromMark) {
      const mA = fromMark.alpha * (1 - eIO(seg(u, 0, 0.44)));
      if (mA > 0.003) {
        const dest = toPose.mem ?? toPose.engine ?? fromMark;
        morphedMark = {
          x: lerp(fromMark.x, dest.x, e * 0.22),
          y: lerp(fromMark.y, dest.y, e * 0.22),
          R: lerp(fromMark.R, dest.R, e * 0.14),
          alpha: mA,
        };
      }
    } else if (toMark) {
      const mA = toMark.alpha * eIO(seg(u, 0.44, 0.94));
      if (mA > 0.003) {
        morphedMark = { x: toMark.x, y: toMark.y, R: toMark.R, alpha: mA };
      }
    }
    if (morphedMark && morphedMark.alpha > 0.003) {
      paintMark(painter, morphedMark.x, morphedMark.y, morphedMark.R, pal.ink, pal.accent, morphedMark.alpha);
    }

    // 9. Amber control bead glides smoothly on top (emerging from or entering the mark's Clay core).
    let morphedAmber: { x: number; y: number; r: number; alpha: number } | null = null;
    if (fromPose.amber && toPose.amber) {
      morphedAmber = {
        x: lerp(fromPose.amber.x, toPose.amber.x, e),
        y: lerp(fromPose.amber.y, toPose.amber.y, e),
        r: lerp(fromPose.amber.r, toPose.amber.r, e),
        alpha: lerp(fromPose.amber.alpha, toPose.amber.alpha, e),
      };
    } else if (fromPose.amber && toMark) {
      const core = markCorePt(toMark);
      const s = 1 - eIO(seg(u, 0.44, 0.82));
      morphedAmber = {
        x: lerp(fromPose.amber.x, core.x, e),
        y: lerp(fromPose.amber.y, core.y, e),
        r: fromPose.amber.r * lerp(0.75, 1, s),
        alpha: fromPose.amber.alpha * s,
      };
    } else if (fromPose.amber) {
      const s = 1 - eO(seg(u, 0, 0.44));
      morphedAmber = { ...fromPose.amber, r: fromPose.amber.r * s, alpha: fromPose.amber.alpha * s };
    } else if (toPose.amber && fromMark) {
      const core = markCorePt(fromMark);
      const s = eO(seg(u, 0.14, 0.56));
      morphedAmber = {
        x: lerp(core.x, toPose.amber.x, e),
        y: lerp(core.y, toPose.amber.y, e),
        r: toPose.amber.r * lerp(0.75, 1, s),
        alpha: toPose.amber.alpha * s,
      };
    } else if (toPose.amber) {
      const s = eO(seg(u, 0.28, 0.88));
      morphedAmber = { ...toPose.amber, r: toPose.amber.r * s, alpha: toPose.amber.alpha * s };
    }
    if (morphedAmber && morphedAmber.alpha > 0.003 && morphedAmber.r > 0.05) {
      painter.fill(pal.accent, morphedAmber.alpha);
      painter.disc(morphedAmber.x, morphedAmber.y, morphedAmber.r);
      painter.ctx.globalAlpha = 1;
    }

    lastMorphedPose = {
      kind: 'film',
      mem: morphedMem,
      extraMems: morphedExtraMems,
      collar: morphedCollar,
      engine: morphedEngine,
      label: toPose.label,
      swarm: morphedPrimarySwarm,
      extraSwarms: morphedExtraSwarms,
      amber: morphedAmber,
      mark: morphedMark,
      fieldAlpha,
      moats,
    };

    return true;
  };

  const trProgress = (tr: ActiveTransition) => (tr.dur <= 0 ? 1 : clamp((nowSec() - tr.startSec) / tr.dur));

  const opticsView = () => ({ w: STAGE_W, h: STAGE_H, bw: canvas.width, bh: canvas.height, scale: k, offX: 0, offY: 0 });

  const releaseOptics = (destroy = false) => {
    if (opticsFadeRaf) cancelAnimationFrame(opticsFadeRaf);
    opticsFadeRaf = 0;
    const lease = opticsLease;
    opticsLease = null;
    optics = null;
    painter.sink = null;
    painter.dots2D = 1;
    lease?.release();
    if (destroy) disposeSharedOptics();
    if (fieldFade !== 1) {
      fieldFade = 1;
      fieldDirty = true;
    }
  };

  const onOpticsLost = () => {
    releaseOptics(false);
    paint();
  };

  const attachOptics = (lease: OpticsLease, paintNow: boolean) => {
    opticsLease = lease;
    optics = lease.optics;
    lease.optics.setPalette(pal);
    opticsLast = nowSec();
    opticsBorn = lease.warm ? opticsLast - OPTICS_FADE - 1 : opticsLast;
    opticsDepth = last?.poster ? 1 : 0;
    opticsDust = opticsDepth;
    lease.optics.canvas.style.opacity = lease.warm ? '' : '0';
    if (!paintNow) return;
    if (lease.warm) {
      paint();
      return;
    }
    // Repaint through the cold-load cross-fade even when the page's own loop is idle.
    const step = () => {
      opticsFadeRaf = 0;
      if (!optics || disposed || suspended) return;
      if (paint() < 1) opticsFadeRaf = requestAnimationFrame(step);
    };
    step();
  };

  const enableOptics = () => {
    if (suspended || optics || opticsLoading || disposed || reduced || !opticsAllowed(options.exportMode)) return;
    const warm = acquireOpticsSync(container, canvas, 'st-optics', onOpticsLost);
    if (warm) {
      attachOptics(warm, Boolean(last));
      return;
    }
    opticsLoading = true;
    sizeBacking();
    void acquireOptics(container, canvas, 'st-optics', opticsView(), onOpticsLost).then((lease) => {
      opticsLoading = false;
      if (!lease) return;
      if (disposed || reduced || suspended) {
        lease.release();
        return;
      }
      attachOptics(lease, Boolean(last));
    });
  };

  const renderOptics = (o: Optics, share: number) => {
    if (!last) return;
    const now = nowSec();
    const dt = Math.min(0.1, Math.max(0, now - opticsLast));
    opticsLast = now;
    const launching = transition?.kind === 'launch';
    const target = last.poster && !launching ? 1 : 0;
    opticsDepth += (target - opticsDepth) * (1 - Math.exp(-dt * (target > opticsDepth ? 2.2 : 5)));
    opticsDust += (target - opticsDust) * (1 - Math.exp(-dt * (target > opticsDust ? 1.4 : 6)));
    const pose = transition && lastMorphedPose ? lastMorphedPose : film.capturePose?.() ?? null;
    const p = last.poster && ptr.presence > 0.002 ? ptr : null;
    const nx = p ? clamp((p.x - STAGE_W / 2) / (STAGE_W / 2), -1, 1) : 0;
    const ny = p ? clamp((p.y - STAGE_H / 2) / (STAGE_H / 2), -1, 1) : 0;
    const pres = p ? p.presence : 0;
    o.canvas.style.opacity = share >= 1 ? '' : String(share);
    o.setView(opticsView());
    o.render({
      time: last.motionT,
      depth: opticsDepth,
      dust: opticsDust,
      field: { cx: STAGE_W / 2, cy: 470, pitch: 30, rx: STAGE_W * 0.5, ry: STAGE_H * 0.54, alpha: (pose?.fieldAlpha ?? 1) * share, dot: 1.5 },
      moats: pose?.moats ?? [],
      pointer: p ? { x: p.x, y: p.y, presence: p.presence, focus: painter.pointerFocus } : null,
      tiltX: -ny * OPTICS_TILT * pres,
      tiltY: nx * OPTICS_TILT * pres,
      spot: null,
    });
  };

  /** Draws the current frame; returns how far the chamber has taken over (0 without it, 1 once faded in). */
  const paint = (): number => {
    if (!last || disposed) return 1;
    const live = optics && !options.exportMode && !reduced ? optics : null;
    const share = live ? smoothstep01(clamp((nowSec() - opticsBorn) / OPTICS_FADE)) : 0;
    painter.sink = live;
    painter.dots2D = 1 - share;
    painter.pointerFocus = 0;
    live?.begin();
    paintFrame();
    if (live) renderOptics(live, share);
    return live ? share : 1;
  };

  const paintFrame = () => {
    if (!last || disposed) return;
    sizeBacking();
    const fade = 1 - (optics ? smoothstep01(clamp((nowSec() - opticsBorn) / OPTICS_FADE)) : 0);
    if (fade !== fieldFade) {
      fieldFade = fade;
      fieldDirty = true;
    }
    if (fieldDirty) {
      buildField(field, k, pal, fieldFade);
      fieldDirty = false;
    }
    painter.begin(pal, k, viewScale);
    // On a phone-sized poster, labels that would render under 7 px are left out rather than drawn as specks.
    painter.minTextPx = last.poster && !options.exportMode ? 7 : 0;

    if (transition && !options.exportMode && !reduced) {
      const u = trProgress(transition);
      if (u < 1) {
        if (transition.kind === 'poster-morph' && last.poster) {
          const activePtr = stepPointer(last.motionT);
          if (drawPosterMorph(transition, u, last.motionT, activePtr)) return;
        } else if (transition.kind === 'launch' && !last.poster) {
          if (drawLaunchMorph(transition, u, last.t, last.motionT)) return;
        } else if (transition.kind === 'seek-morph' && !last.poster) {
          if (drawSeekMorph(transition, u, last.t, last.motionT)) return;
        } else if (transition.kind === 'film-dissolve' && !last.poster) {
          film.draw(painter, last.t, field, last.motionT);
          if (transition.hasSnap && snapCanvas.width > 0) {
            const c = painter.ctx;
            c.save();
            c.setTransform(1, 0, 0, 1, 0, 0);
            c.globalAlpha = 1 - eO(u);
            c.drawImage(snapCanvas, 0, 0, canvas.width, canvas.height);
            c.restore();
          }
          return;
        }
      }
      transition = null;
      lastMorphedPose = null;
    }

    if (last.poster) {
      film.drawPoster(painter, last.motionT, field, stepPointer(last.motionT), pointerState);
    } else {
      film.draw(painter, last.t, field, last.motionT);
    }
  };

  // Labels drawn before the faces arrive would use a fallback; draw again once they are in.
  const ready: Promise<void> =
    typeof document.fonts?.load === 'function'
      ? Promise.all(FACES.map((f) => document.fonts.load(f).catch(() => [])))
          .then(() => document.fonts.ready)
          .then(() => {
            paint();
          })
      : Promise.resolve();

  // If the shared optical chamber is already warm (e.g. arriving from Workshop), attach it now so
  // frame 0 paints with 3D optics immediately; otherwise fetch three.js after frame 0 paints in 2D.
  if (!options.exportMode && !reduced && opticsAllowed(options.exportMode)) {
    const warm = acquireOpticsSync(container, canvas, 'st-optics', onOpticsLost);
    if (warm) attachOptics(warm, false);
    else if (typeof requestAnimationFrame === 'function') requestAnimationFrame(() => enableOptics());
  }

  return {
    ready,
    renderAt(t: number, motionT?: number) {
      if (transition && transition.kind === 'poster-morph') {
        transition = null;
        lastMorphedPose = null;
      }
      if (!transition) resetPointer();
      last = { poster: false, t, motionT: motionT ?? t };
      paint();
    },
    renderPoster(motionT: number) {
      if (transition && transition.kind !== 'poster-morph') {
        transition = null;
        lastMorphedPose = null;
      }
      last = { poster: true, t: motionT, motionT };
      paint();
    },
    swapSculpture(next: SculptureFilm, opts: { showPoster: boolean; t: number; motionT: number; transitionDur: number }) {
      const prevFilm = film;
      const prevPose = currentPose();
      const prevLast = last;
      const prevTr = transition;
      const canAnimate = !options.exportMode && !reduced && opts.transitionDur > 0 && Boolean(prevPose);
      const canOutChrome = Boolean(
        canAnimate && prevPose?.kind === 'film' && prevFilm.capturePose && outChromePainter && outChromeCtx,
      );
      let hasOutChrome = false;
      if (canOutChrome && outChromePainter && outChromeCtx) {
        ensureChromeBacking();
        if (prevTr && prevTr.kind === 'seek-morph' && inChromeCanvas.width > 0) {
          const prevInA = prevTr.lastInChromeA;
          outChromeCtx.setTransform(1, 0, 0, 1, 0, 0);
          outChromeCtx.clearRect(0, 0, outChromeCanvas.width, outChromeCanvas.height);
          if (prevInA > 0.02) {
            outChromeCtx.globalAlpha = prevInA;
            outChromeCtx.drawImage(inChromeCanvas, 0, 0);
            outChromeCtx.globalAlpha = 1;
            hasOutChrome = true;
          }
        } else if (prevLast && !prevLast.poster) {
          outChromePainter.begin(pal, k, viewScale);
          prevFilm.draw(outChromePainter, prevLast.t, null, prevLast.motionT, { skipHero: true });
          hasOutChrome = true;
        }
      }
      const hasSnap = canAnimate && !hasOutChrome && (!opts.showPoster || prevPose?.kind === 'film') ? captureSnap() : false;

      next.setCalm(reduced);
      film = next;
      transition = null;
      lastMorphedPose = null;

      if (canAnimate && prevPose) {
        if (opts.showPoster && next.evalPosterPose && next.drawPosterChrome) {
          let pair: Int16Array | null = null;
          let fromBaseX: Float32Array | null = null;
          let fromBaseY: Float32Array | null = null;
          const fromMarkSwarm = !prevPose.swarm && prevPose.mark ? makeMarkSwarmSnap(prevPose.mark) : null;
          const effFromSwarm = prevPose.swarm ?? fromMarkSwarm;
          if (effFromSwarm) {
            const prevPtrPresence = ptr.presence;
            const prevMotionT = prevLast?.motionT ?? opts.motionT;
            next.evalPosterPose(opts.motionT, toX, toY, prevPtrPresence);
            const targets: Pt[] = new Array(NP);
            for (let i = 0; i < NP; i++) targets[i] = { x: toX[i], y: toY[i] };
            pair = assignByX(effFromSwarm.x, effFromSwarm.y, targets);
            // prevPose.swarm already bakes in any live pointer offsets at u = 0; clear offsets so we never double-apply.
            pointerState.clearOffsets();
            if (prevPose.kind === 'poster' && prevFilm.evalPosterPose) {
              fromBaseX = new Float32Array(NP);
              fromBaseY = new Float32Array(NP);
              prevFilm.evalPosterPose(prevMotionT, fromBaseX, fromBaseY, prevPtrPresence);
            }
          } else {
            pointerState.reset();
          }
          transition = {
            kind: 'poster-morph',
            startSec: nowSec(),
            dur: opts.transitionDur,
            fromFilm: prevFilm,
            fromPose: prevPose,
            pair,
            extraPairs: [],
            fromBaseX,
            fromBaseY,
            fromMarkSwarm,
            toMarkSwarm: null,
            hasSnap,
            hasOutChrome,
            lastInChromeA: 0,
          };
        } else if (!opts.showPoster && next.capturePose && outChromePainter && inChromePainter && outChromeCtx) {
          resetPointer();
          ensureChromeBacking();
          if (!hasOutChrome) {
            outChromeCtx.setTransform(1, 0, 0, 1, 0, 0);
            outChromeCtx.clearRect(0, 0, outChromeCanvas.width, outChromeCanvas.height);
          }
          inChromePainter.begin(pal, k, viewScale);
          next.draw(inChromePainter, opts.t, null, opts.motionT, { skipHero: true });
          const toPose = next.capturePose();

          const fromMarkSwarm = !prevPose.swarm && prevPose.mark && toPose.swarm ? makeMarkSwarmSnap(prevPose.mark) : null;
          const toMarkSwarm = !toPose.swarm && toPose.mark && prevPose.swarm ? makeMarkSwarmSnap(toPose.mark) : null;
          const effFromSwarm = prevPose.swarm ?? fromMarkSwarm;
          const effToSwarm = toPose.swarm ?? toMarkSwarm;
          const pair = effFromSwarm && effToSwarm ? pairSwarms(effFromSwarm, effToSwarm) : null;
          const extraPairs: Array<Int16Array | null> = [];
          for (let j = 0; j < 2; j++) {
            const fa = prevPose.extraSwarms?.[j] ?? null;
            const tb = toPose.extraSwarms?.[j] ?? null;
            extraPairs.push(fa && tb ? pairSwarms(fa, tb) : null);
          }
          transition = {
            kind: 'seek-morph',
            startSec: nowSec(),
            dur: opts.transitionDur,
            fromFilm: prevFilm,
            fromPose: prevPose,
            pair,
            extraPairs,
            fromBaseX: null,
            fromBaseY: null,
            fromMarkSwarm,
            toMarkSwarm,
            hasSnap: false,
            hasOutChrome,
            lastInChromeA: 0,
          };
        } else if (!opts.showPoster && hasSnap) {
          resetPointer();
          transition = {
            kind: 'film-dissolve',
            startSec: nowSec(),
            dur: opts.transitionDur,
            fromFilm: prevFilm,
            fromPose: prevPose,
            pair: null,
            extraPairs: [],
            fromBaseX: null,
            fromBaseY: null,
            fromMarkSwarm: null,
            toMarkSwarm: null,
            hasSnap: true,
            hasOutChrome: false,
            lastInChromeA: 0,
          };
        }
      } else {
        if (!opts.showPoster) resetPointer();
      }

      last = { poster: opts.showPoster, t: opts.t, motionT: opts.motionT };
      paint();
    },
    launchFromPoster(t: number, motionT: number, transitionDur: number) {
      const prevPose = currentPose();
      const canAnimate =
        !options.exportMode &&
        !reduced &&
        transitionDur > 0 &&
        Boolean(prevPose) &&
        Boolean(film.evalLaunchTarget) &&
        Boolean(film.drawPosterChrome);

      if (canAnimate && prevPose && film.evalLaunchTarget) {
        film.setLaunchedFromPoster?.(true);
        let pair: Int16Array | null = null;
        if (prevPose.swarm) {
          film.evalLaunchTarget(t, motionT, toX, toY);
          const targets: Pt[] = new Array(NP);
          for (let i = 0; i < NP; i++) targets[i] = { x: toX[i], y: toY[i] };
          pair = assignByX(prevPose.swarm.x, prevPose.swarm.y, targets);
        }
        resetPointer();
        transition = {
          kind: 'launch',
          startSec: nowSec(),
          dur: transitionDur,
          fromFilm: film,
          fromPose: prevPose,
          pair,
          extraPairs: [],
          fromBaseX: null,
          fromBaseY: null,
          fromMarkSwarm: null,
          toMarkSwarm: null,
          hasSnap: false,
          hasOutChrome: false,
          lastInChromeA: 0,
        };
      } else {
        film.setLaunchedFromPoster?.(false);
        resetPointer();
        transition = null;
        lastMorphedPose = null;
      }
      last = { poster: false, t, motionT };
      paint();
    },
    seekTo(t: number, motionT: number, transitionDur: number) {
      const prevPose = currentPose();
      const prevLast = last;
      const prevTr = transition;
      const canAnimate =
        !options.exportMode &&
        !reduced &&
        transitionDur > 0 &&
        Boolean(prevPose) &&
        Boolean(film.capturePose) &&
        Boolean(outChromePainter) &&
        Boolean(inChromePainter) &&
        Boolean(outChromeCtx);

      film.setLaunchedFromPoster?.(false);
      resetPointer();

      if (canAnimate && prevPose && film.capturePose && outChromePainter && inChromePainter && outChromeCtx) {
        ensureChromeBacking();

        // Capture pure outgoing chrome (zero hero membranes/swarms/beads -> zero double-vision).
        if (prevTr && prevTr.kind === 'seek-morph' && inChromeCanvas.width > 0) {
          const prevInA = prevTr.lastInChromeA;
          outChromeCtx.setTransform(1, 0, 0, 1, 0, 0);
          outChromeCtx.clearRect(0, 0, outChromeCanvas.width, outChromeCanvas.height);
          if (prevInA > 0.02) {
            outChromeCtx.globalAlpha = prevInA;
            outChromeCtx.drawImage(inChromeCanvas, 0, 0);
            outChromeCtx.globalAlpha = 1;
          }
        } else if (prevPose.kind === 'poster' && film.drawPosterChrome && prevPose.mem) {
          outChromePainter.begin(pal, k, viewScale);
          film.drawPosterChrome(outChromePainter, prevLast?.motionT ?? motionT, {
            progress: 1,
            dir: 'out',
            geo: prevPose.mem,
            amber: prevPose.amber ?? { x: prevPose.mem.x + prevPose.mem.R + 140, y: prevPose.mem.y },
            controlFocus: 0,
            skipCollar: true,
          });
        } else if (prevLast && !prevLast.poster) {
          outChromePainter.begin(pal, k, viewScale);
          film.draw(outChromePainter, prevLast.t, null, prevLast.motionT, { skipHero: true });
        } else {
          outChromeCtx.setTransform(1, 0, 0, 1, 0, 0);
          outChromeCtx.clearRect(0, 0, outChromeCanvas.width, outChromeCanvas.height);
        }

        // Compose target pose once to compute crisp 1-to-1 particle pairings.
        inChromePainter.begin(pal, k, viewScale);
        film.draw(inChromePainter, t, null, motionT, { skipHero: true });
        const toPose = film.capturePose();

        const fromMarkSwarm = !prevPose.swarm && prevPose.mark && toPose.swarm ? makeMarkSwarmSnap(prevPose.mark) : null;
        const toMarkSwarm = !toPose.swarm && toPose.mark && prevPose.swarm ? makeMarkSwarmSnap(toPose.mark) : null;
        const effFromSwarm = prevPose.swarm ?? fromMarkSwarm;
        const effToSwarm = toPose.swarm ?? toMarkSwarm;
        const pair = effFromSwarm && effToSwarm ? pairSwarms(effFromSwarm, effToSwarm) : null;
        const extraPairs: Array<Int16Array | null> = [];
        for (let j = 0; j < 2; j++) {
          const fa = prevPose.extraSwarms?.[j] ?? null;
          const tb = toPose.extraSwarms?.[j] ?? null;
          extraPairs.push(fa && tb ? pairSwarms(fa, tb) : null);
        }

        transition = {
          kind: 'seek-morph',
          startSec: nowSec(),
          dur: transitionDur,
          fromFilm: film,
          fromPose: prevPose,
          pair,
          extraPairs,
          fromBaseX: null,
          fromBaseY: null,
          fromMarkSwarm,
          toMarkSwarm,
          hasSnap: false,
          hasOutChrome: true,
          lastInChromeA: 0,
        };
      } else {
        transition = null;
        lastMorphedPose = null;
      }

      last = { poster: false, t, motionT };
      paint();
    },
    cancelTransition() {
      transition = null;
      lastMorphedPose = null;
    },
    clearLaunchContinuity() {
      film.setLaunchedFromPoster?.(false);
      if (transition && transition.kind === 'launch') {
        transition = null;
        lastMorphedPose = null;
      }
    },
    isTransitioning() {
      if (!transition) return false;
      if (trProgress(transition) >= 1) return false;
      return true;
    },
    setPointer(pt: { x: number; y: number } | null) {
      if (pt) {
        const jumpDist = Math.hypot(pt.x - ptr.x, pt.y - ptr.y);
        if (!wasRawInside && (ptr.presence < 0.14 || jumpDist > 200)) {
          ptr.x = pt.x;
          ptr.y = pt.y;
          ptr.vx = 0;
          ptr.vy = 0;
          ptr.presence = Math.min(ptr.presence, 0.02);
        }
        wasRawInside = true;
        rawPtr = { x: pt.x, y: pt.y };
      } else {
        wasRawInside = false;
        rawPtr = null;
      }
    },
    setTheme(mode: ThemeMode) {
      pal = readPalette(mode);
      optics?.setPalette(pal);
      fieldDirty = true;
      paint();
    },
    setReducedMotion(nextReduced: boolean) {
      reduced = nextReduced;
      film.setCalm(nextReduced);
      if (nextReduced) {
        transition = null;
        lastMorphedPose = null;
        resetPointer();
        releaseOptics(true);
      }
      paint();
      if (!nextReduced) enableOptics();
    },
    setViewScale(scale: number) {
      const next = Number.isFinite(scale) && scale > 0 ? scale : 1;
      if (next === viewScale) return;
      viewScale = next;
      paint();
    },
    suspend() {
      suspended = true;
      resetPointer();
      releaseOptics(false);
    },
    resume() {
      if (!suspended || disposed) return;
      suspended = false;
      enableOptics();
      paint();
    },
    dispose() {
      disposed = true;
      releaseOptics(false);
      transition = null;
      lastMorphedPose = null;
      canvas.width = 0;
      canvas.height = 0;
      field.width = 0;
      field.height = 0;
      snapCanvas.width = 0;
      snapCanvas.height = 0;
      outChromeCanvas.width = 0;
      outChromeCanvas.height = 0;
      inChromeCanvas.width = 0;
      inChromeCanvas.height = 0;
      canvas.remove();
    },
  };
}
