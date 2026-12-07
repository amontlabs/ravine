// Live interactive Ravine architecture sculpture built from the home page's shared
// particle, membrane, pointer-physics, and Overhang r primitives (src/trilogy/sculpture/).
import { useEffect, useRef } from 'react';
import type { KeyboardEvent } from 'react';
import type { StagePointer, ThemeMode } from '../trilogy/types';
import { reactSwarmToPointer, SwarmPointerState } from '../trilogy/sculpture/interactive';
import { paintMark } from '../trilogy/sculpture/mark';
import { angDiff, DEG, TAU, clamp, eIO, eO, lerp, seg, smooth } from '../trilogy/sculpture/math';
import { Flex } from '../trilogy/sculpture/membrane';
import type { Ripple } from '../trilogy/sculpture/membrane';
import { loadOptics, opticsAllowed } from '../trilogy/sculpture/optics';
import type { Optics } from '../trilogy/sculpture/optics';
import { Painter } from '../trilogy/sculpture/paint';
import { evalSwarm, makeSeeds } from '../trilogy/sculpture/swarm';
import type { SwarmSeeds } from '../trilogy/sculpture/swarm';
import { css, mix, readPalette } from '../trilogy/sculpture/tokens';
import type { SculpturePalette } from '../trilogy/sculpture/tokens';
import { DotMeter } from './DotMeter';
import type { PillarGroup, Plan, Row } from './plan';
import type { FeatureLens } from './routes';

const MAIN_N = 240;
const EXT_N = 44;
const FORK_N = 28;
const COMPACT_BP = 600;
/** The chamber's tilt toward a focused area, and under the pointer when nothing is focused. */
const FOCUS_TILT = (4 * Math.PI) / 180;
const POINTER_TILT = (1.6 * Math.PI) / 180;
/** Seconds the optical chamber takes to fade in under the 2D map. */
const OPTICS_FADE = 0.7;

const ZONE_IDS = ['compute', 'record', 'rules', 'checkpoints', 'extensions', 'surfaces', 'core'] as const;
type ZoneId = (typeof ZONE_IDS)[number];

interface SceneGeo {
  compact: boolean;
  w: number;
  h: number;
  pitch: number;
  portAng: number;
  vm: { x: number; y: number; R: number };
  collarR: number;
  port: { x: number; y: number };
  app: { x: number; y: number; markX: number; markY: number; markS: number };
  rules: { x: number; y: number };
  hold: { x: number; y: number };
  vault: { x: number; y: number };
  lanX: number;
  api: { x: number; y: number };
  ext: { x: number; y: number; R: number };
  spine: { x: number; top: number; bot: number; tickYs: readonly [number, number, number] };
  ck: { y: number; x0: number; x1: number; startX: number; step: number; count: number; ck1Idx: number; ck2Idx: number };
  fork: { x: number; y: number; R: number };
  core: { x: number; y: number; R: number };
  tags: Record<ZoneId, { x: number; y: number; size: number }>;
}

const DESK_PORT_ANG = -42 * DEG;
const DESK_PORT_X = 450 + 152 * Math.cos(DESK_PORT_ANG);
const DESK_PORT_Y = 312 + 152 * Math.sin(DESK_PORT_ANG);

const DESKTOP_GEO: SceneGeo = {
  compact: false,
  w: 1440,
  h: 620,
  pitch: 28,
  portAng: DESK_PORT_ANG,
  vm: { x: 450, y: 312, R: 128 },
  collarR: 152,
  port: { x: DESK_PORT_X, y: DESK_PORT_Y },
  app: { x: 148, y: 312, markX: 148, markY: 250, markS: 21 },
  rules: { x: 718, y: 312 },
  hold: { x: 818, y: 312 },
  vault: { x: DESK_PORT_X, y: 128 },
  lanX: 714,
  api: { x: 866, y: DESK_PORT_Y },
  ext: { x: 718, y: 454, R: 40 },
  spine: { x: 1196, top: 134, bot: 278, tickYs: [168, 208, 248] },
  ck: { y: 368, x0: 1138, x1: 1284, startX: 1150, step: 25.5, count: 5, ck1Idx: 1, ck2Idx: 4 },
  fork: { x: 1252, y: 454, R: 32 },
  core: { x: 972, y: 454, R: 42 },
  tags: {
    compute: { x: 450, y: 502, size: 20 },
    record: { x: 1246, y: 82, size: 20 },
    rules: { x: 796, y: 82, size: 20 },
    checkpoints: { x: 1252, y: 548, size: 20 },
    extensions: { x: 718, y: 548, size: 20 },
    surfaces: { x: 148, y: 426, size: 20 },
    core: { x: 972, y: 548, size: 20 },
  },
};

const MOB_PORT_ANG = -46 * DEG;
const MOB_PORT_X = 170 + 92 * Math.cos(MOB_PORT_ANG);
const MOB_PORT_Y = 234 + 92 * Math.sin(MOB_PORT_ANG);

const COMPACT_GEO: SceneGeo = {
  compact: true,
  w: 680,
  h: 620,
  pitch: 24,
  portAng: MOB_PORT_ANG,
  vm: { x: 170, y: 234, R: 76 },
  collarR: 92,
  port: { x: MOB_PORT_X, y: MOB_PORT_Y },
  app: { x: 86, y: 68, markX: 56, markY: 68, markS: 14 },
  rules: { x: 382, y: 234 },
  hold: { x: 492, y: 234 },
  vault: { x: MOB_PORT_X, y: 98 },
  lanX: 356,
  api: { x: 454, y: MOB_PORT_Y },
  ext: { x: 382, y: 338, R: 29 },
  spine: { x: 44, top: 444, bot: 548, tickYs: [464, 496, 528] },
  ck: { y: 456, x0: 496, x1: 616, startX: 506, step: 28, count: 4, ck1Idx: 1, ck2Idx: 3 },
  fork: { x: 590, y: 520, R: 23 },
  core: { x: 304, y: 504, R: 27 },
  tags: {
    compute: { x: 170, y: 356, size: 18 },
    record: { x: 100, y: 588, size: 16 },
    rules: { x: 462, y: 50, size: 18 },
    checkpoints: { x: 544, y: 588, size: 16 },
    extensions: { x: 382, y: 396, size: 17 },
    surfaces: { x: 86, y: 108, size: 16 },
    core: { x: 304, y: 588, size: 16 },
  },
};

function isZoneId(id: string | null): id is ZoneId {
  return id !== null && (ZONE_IDS as readonly string[]).includes(id);
}

function currentThemeMode(): ThemeMode {
  if (typeof document === 'undefined') return 'light';
  return document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
}

function inBox(x: number, y: number, x1: number, y1: number, x2: number, y2: number): boolean {
  return x >= x1 && x <= x2 && y >= y1 && y <= y2;
}

/**
 * Complete, gapless hit test covering every visual element AND every zone label
 * so moving across a mechanism or its title never flickers through `null`.
 */
function hitTestZone(sx: number, sy: number, g: SceneGeo): ZoneId | null {
  if (g.compact) {
    if (inBox(sx, sy, 12, 34, 176, 136)) return 'surfaces';
    if (inBox(sx, sy, 12, 424, 214, 612)) return 'record';
    if (inBox(sx, sy, 216, 424, 430, 612)) return 'core';
    if (inBox(sx, sy, 432, 424, 672, 612)) return 'checkpoints';
    if (inBox(sx, sy, 290, 266, 480, 418)) return 'extensions';
    if (inBox(sx, sy, 76, 326, 264, 384)) return 'compute';
    const dVm = Math.hypot(sx - g.vm.x, sy - g.vm.y);
    if (dVm < g.vm.R - 3) return 'compute';
    if (inBox(sx, sy, 180, 24, 668, 266) || dVm <= g.collarR + 14) return 'rules';
    return null;
  }

  // 06 App & CLI (left outside field: mark + receipt + label)
  if (inBox(sx, sy, 36, 170, 270, 470)) return 'surfaces';

  // 07 Engine & checks (verified header + engine ring + label)
  if (Math.hypot(sx - g.core.x, sy - g.core.y) < 74 || inBox(sx, sy, 864, 348, 1084, 588)) {
    return 'core';
  }

  // 05 Extensions (opinion precaution drop + isolated extension vm + label)
  if (Math.hypot(sx - g.ext.x, sy - g.ext.y) < 60 || inBox(sx, sy, 620, 344, 834, 588)) {
    return 'extensions';
  }

  // 02 Record (top-right: label + record spine)
  if (inBox(sx, sy, 1118, 46, 1396, 306)) return 'record';

  // 04 Checkpoints & forks (bottom-right: checkpoint ruler + CoW fork + label)
  if (inBox(sx, sy, 1106, 316, 1396, 588)) return 'checkpoints';

  // 01 Computers (inner swarm + bottom label) checked before 03 rules/secrets collar
  if (inBox(sx, sy, 348, 468, 552, 536)) return 'compute';
  const dVm = Math.hypot(sx - g.vm.x, sy - g.vm.y);
  if (dVm < g.vm.R - 4) return 'compute';

  // 03 Rules & secrets (collar + vault + LAN stop + api.anthropic.com + rules bead + hold gate)
  if (
    inBox(sx, sy, 495, 46, 1075, 258)
    || inBox(sx, sy, 608, 258, 896, 344)
    || dVm <= g.collarR + 20
  ) {
    return 'rules';
  }

  return null;
}

interface SmallSwarmState {
  ox: Float32Array;
  oy: Float32Array;
  ovx: Float32Array;
  ovy: Float32Array;
  bulgeAmp: number;
  bulgeAngle: number;
  hasAngle: boolean;
  active: boolean;
}

function createSmallSwarmState(n: number): SmallSwarmState {
  return {
    ox: new Float32Array(n),
    oy: new Float32Array(n),
    ovx: new Float32Array(n),
    ovy: new Float32Array(n),
    bulgeAmp: 0,
    bulgeAngle: 0,
    hasAngle: false,
    active: false,
  };
}

/**
 * Radius-proportional pointer reaction for small secondary circles (`extension vm`, `0 B fork`).
 * Keeps membrane flex strictly within ~2.6% of R so small circles stay crisp and never deform.
 */
function reactSmallSwarm(
  cx: number,
  cy: number,
  R: number,
  xs: Float32Array,
  ys: Float32Array,
  seeds: SwarmSeeds,
  flex: Flex,
  ptr: StagePointer | null,
  n: number,
  st: SmallSwarmState,
  dt: number,
) {
  const hasPtr = Boolean(ptr && ptr.presence > 0.001);
  if (!hasPtr && !st.active) return;

  let insideW = 0;
  let targetBulge = 0;
  let angle = st.bulgeAngle;

  if (hasPtr && ptr) {
    const dxC = ptr.x - cx;
    const dyC = ptr.y - cy;
    const distC = Math.hypot(dxC, dyC);
    const prox = (1 - smooth(seg(distC, R * 0.9, R + 58))) * ptr.presence;
    if (prox > 0.002) {
      angle = Math.atan2(dyC, dxC);
      const outBlend = smooth(seg(distC, R * 0.72, R * 1.1));
      insideW = (1 - outBlend) * ptr.presence;
      const outsideW = smooth(seg(distC, R * 0.85, R * 1.15)) * prox;
      // Strictly capped (~2.6% of R -> <= 1.05px on ext, <= 0.85px on fork)
      const maxBulge = R * 0.026;
      targetBulge = maxBulge * (0.4 * insideW + outsideW);
    }
  }

  if (dt > 0) {
    const k = 1 - Math.exp(-dt * 9);
    st.bulgeAmp += (targetBulge - st.bulgeAmp) * k;
    if (targetBulge > 0.02) {
      if (!st.hasAngle || st.bulgeAmp < 0.04) {
        st.bulgeAngle = angle;
        st.hasAngle = true;
      } else {
        st.bulgeAngle += angDiff(angle, st.bulgeAngle) * (1 - Math.exp(-dt * 10));
      }
    }
  }

  if (st.bulgeAmp > 0.015) {
    flex.bulges.push({ a: st.bulgeAngle, w: 0.36, amp: st.bulgeAmp });
  }

  const inflR = R * 0.76;
  const softCore = Math.max(8, R * 0.26);
  const fScale = R / 42;
  const kSpring = 28;
  const cDamp = 11.5;
  const sub = dt > 0.022 ? 2 : dt > 0 ? 1 : 0;
  const h = sub > 0 ? dt / sub : 0;
  let maxEnergy = st.bulgeAmp * 2;

  for (let i = 0; i < n; i++) {
    const bx = xs[i];
    const by = ys[i];
    let dx = st.ox[i];
    let dy = st.oy[i];
    let vx = st.ovx[i];
    let vy = st.ovy[i];

    for (let s = 0; s < sub; s++) {
      let ax = -kSpring * dx - cDamp * vx;
      let ay = -kSpring * dy - cDamp * vy;
      if (insideW > 0.002 && ptr) {
        const ddx = bx + dx - ptr.x;
        const ddy = by + dy - ptr.y;
        const d = Math.hypot(ddx, ddy);
        if (d < inflR) {
          const u = 1 - d / inflR;
          const u2 = u * u;
          const softD = Math.hypot(d, softCore);
          const nx = ddx / softD;
          const ny = ddy / softD;
          const keen = 0.7 + 0.4 * seeds.sus[i];
          const fPush = 140 * fScale * u2 * insideW * keen;
          const spin = seeds.rank[i] > 0.5 ? 1 : -1;
          const fSwirl = 60 * fScale * u2 * insideW * keen * spin;
          ax += nx * fPush - ny * fSwirl;
          ay += ny * fPush + nx * fSwirl;
        }
      }
      vx += ax * h;
      vy += ay * h;
      dx += vx * h;
      dy += vy * h;
    }

    let tx = bx + dx;
    let ty = by + dy;
    const rx = tx - cx;
    const ry = ty - cy;
    const rr = Math.hypot(rx, ry);
    const maxR = R * 0.94 + flex.at(Math.atan2(ry, rx));
    if (rr > maxR && rr > 1e-4) {
      const kClamp = maxR / rr;
      tx = cx + rx * kClamp;
      ty = cy + ry * kClamp;
      dx = tx - bx;
      dy = ty - by;
      vx *= 0.4;
      vy *= 0.4;
    }

    st.ox[i] = dx;
    st.oy[i] = dy;
    st.ovx[i] = vx;
    st.ovy[i] = vy;
    xs[i] = tx;
    ys[i] = ty;

    const e = Math.abs(dx) + Math.abs(dy) + (Math.abs(vx) + Math.abs(vy)) * 0.05;
    if (e > maxEnergy) maxEnergy = e;
  }

  st.active = hasPtr || maxEnergy > 0.02;
  if (!st.active) {
    st.ox.fill(0);
    st.oy.fill(0);
    st.ovx.fill(0);
    st.ovy.fill(0);
    st.bulgeAmp = 0;
    st.hasAngle = false;
  }
}

function buildOutsideField(
  target: HTMLCanvasElement,
  w: number,
  h: number,
  k: number,
  pal: SculpturePalette,
  stageW: number,
  stageH: number,
  pitch: number,
) {
  target.width = Math.max(1, w);
  target.height = Math.max(1, h);
  const g = target.getContext('2d');
  if (!g) return;
  g.setTransform(1, 0, 0, 1, 0, 0);
  g.clearRect(0, 0, target.width, target.height);
  g.fillStyle = css(pal.ink);
  const cx = stageW / 2;
  const cy = stageH / 2;
  const dot = Math.max(1, Math.round(1.4 * k));
  for (let y = cy - Math.ceil(cy / pitch) * pitch; y < stageH; y += pitch) {
    for (let x = cx - Math.ceil(cx / pitch) * pitch; x < stageW; x += pitch) {
      const dx = (x - cx) / (stageW * 0.5);
      const dy = (y - cy) / (stageH * 0.54);
      const a = 1 - seg(Math.hypot(dx, dy), 0.38, 0.98);
      if (a <= 0.01) continue;
      g.globalAlpha = a * a * pal.field * 0.92;
      g.fillRect(Math.round(x * k - dot / 2), Math.round(y * k - dot / 2), dot, dot);
    }
  }
  g.globalAlpha = 1;
}

interface PulseRing {
  x: number;
  y: number;
  r0: number;
  r1: number;
  t0: number;
  dur: number;
  kind: 'accent' | 'ok' | 'opinion';
}

export interface SculptureMapProps {
  plan: Plan;
  selectedArea: string | null;
  hoveredArea: string | null;
  lens: FeatureLens;
  onSelectArea: (areaId: string | null) => void;
  onHoverArea: (areaId: string | null, immediate?: boolean) => void;
  /** Opens one feature from its dot in an area's meter. */
  onOpenFeature?: (areaId: string, rowKey: string) => void;
}

/** Where each area sits in the scene, for the chamber to lean toward it. */
function zoneCenter(zone: ZoneId, g: SceneGeo): { x: number; y: number } {
  switch (zone) {
    case 'compute':
      return g.vm;
    case 'rules':
      return g.rules;
    case 'record':
      return { x: g.spine.x, y: (g.spine.top + g.spine.bot) / 2 };
    case 'checkpoints':
      return g.fork;
    case 'extensions':
      return g.ext;
    case 'surfaces':
      return g.app;
    case 'core':
      return g.core;
  }
}

export function SculptureMap({
  plan,
  selectedArea,
  hoveredArea,
  lens,
  onSelectArea,
  onHoverArea,
  onOpenFeature,
}: SculptureMapProps) {
  const stageRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const opticsRef = useRef<HTMLCanvasElement | null>(null);
  const tabRefs = useRef<(HTMLButtonElement | null)[]>([]);
  const lastCaptionRef = useRef<{ num: string; title: string; built: number; total: number } | null>(null);

  // Live reactive refs read by the animation loop without tearing down the canvas on state change.
  const stateRef = useRef({
    selectedArea,
    hoveredArea,
    lens,
    plan,
    onSelectArea,
    onHoverArea,
  });
  stateRef.current = { selectedArea, hoveredArea, lens, plan, onSelectArea, onHoverArea };

  const clockRef = useRef(0);
  const geoRef = useRef<SceneGeo>(DESKTOP_GEO);
  const mainRipplesRef = useRef<Ripple[]>([]);
  const extRipplesRef = useRef<Ripple[]>([]);
  const forkRipplesRef = useRef<Ripple[]>([]);
  const pulseRingsRef = useRef<PulseRing[]>([]);
  const requestRedrawRef = useRef<(() => void) | null>(null);

  const triggerZoneFeedback = (zone: ZoneId | null, clickAngle?: number) => {
    const g = geoRef.current;
    const t0 = clockRef.current;
    const push = (list: Ripple[], a: number, amp: number) => {
      list.push({ a, t0, amp });
      if (list.length > 5) list.shift();
    };
    const addRing = (ring: Omit<PulseRing, 't0'>) => {
      pulseRingsRef.current.push({ ...ring, t0 });
      if (pulseRingsRef.current.length > 6) pulseRingsRef.current.shift();
    };

    const s = g.compact ? 0.65 : 1;
    if (zone === 'compute') {
      push(mainRipplesRef.current, clickAngle ?? 0, 3.2 * s);
    } else if (zone === 'rules') {
      push(mainRipplesRef.current, clickAngle ?? g.portAng, 2.8 * s);
      addRing({ x: g.vm.x, y: g.vm.y, r0: g.collarR, r1: g.collarR + 18 * s, dur: 0.65, kind: 'accent' });
      addRing({ x: g.rules.x, y: g.rules.y, r0: 7, r1: 24 * s + 4, dur: 0.55, kind: 'accent' });
    } else if (zone === 'extensions') {
      push(extRipplesRef.current, clickAngle ?? -Math.PI / 2, 1.2 * s);
      addRing({ x: g.ext.x, y: g.ext.y, r0: g.ext.R, r1: g.ext.R + 12 * s, dur: 0.55, kind: 'opinion' });
    } else if (zone === 'checkpoints') {
      push(forkRipplesRef.current, clickAngle ?? Math.PI, 0.9 * s);
      addRing({ x: g.fork.x, y: g.fork.y, r0: g.fork.R, r1: g.fork.R + 12 * s, dur: 0.55, kind: 'accent' });
    } else if (zone === 'record') {
      addRing({ x: g.spine.x, y: g.spine.tickYs[1], r0: 7, r1: 24 * s, dur: 0.55, kind: 'accent' });
    } else if (zone === 'core') {
      const vOff = g.compact ? 10 : 12;
      addRing({ x: g.core.x, y: g.core.y, r0: g.core.R + vOff, r1: g.core.R + vOff + 14 * s, dur: 0.6, kind: 'ok' });
    } else if (zone === 'surfaces') {
      addRing({ x: g.app.markX, y: g.app.markY, r0: g.app.markS, r1: g.app.markS + 16 * s, dur: 0.55, kind: 'accent' });
    } else if (clickAngle !== undefined) {
      push(mainRipplesRef.current, clickAngle, 2.4 * s);
    }
    requestRedrawRef.current?.();
  };

  // Trigger a redraw when external React state changes under reduced motion.
  useEffect(() => {
    requestRedrawRef.current?.();
  }, [selectedArea, hoveredArea, lens, plan.validatedCount, plan.guarantees.length]);

  // On mobile horizontal rail, smoothly keep the selected area tab visible when tapping the sculpture.
  useEffect(() => {
    if (!selectedArea) return;
    const idx = plan.pillars.findIndex((p) => p.id === selectedArea);
    if (idx < 0) return;
    const el = tabRefs.current[idx];
    if (el && typeof el.scrollIntoView === 'function' && window.innerWidth <= COMPACT_BP) {
      el.scrollIntoView({ behavior: 'smooth', inline: 'nearest', block: 'nearest' });
    }
  }, [selectedArea, plan.pillars]);

  useEffect(() => {
    const stage = stageRef.current;
    const canvas = canvasRef.current;
    if (!stage || !canvas) return;
    let ctx: CanvasRenderingContext2D | null = null;
    try {
      ctx = canvas.getContext('2d');
    } catch {
      ctx = null;
    }
    if (!ctx) return;

    const P = new Painter(ctx);
    const fieldCanvas = document.createElement('canvas');
    const seedsMain = makeSeeds(1013);
    const seedsExt = makeSeeds(2029);
    const seedsFork = makeSeeds(3037);
    const mainX = new Float32Array(MAIN_N);
    const mainY = new Float32Array(MAIN_N);
    const extX = new Float32Array(EXT_N);
    const extY = new Float32Array(EXT_N);
    const forkX = new Float32Array(FORK_N);
    const forkY = new Float32Array(FORK_N);
    const mainFlex = new Flex();
    const extFlex = new Flex();
    const forkFlex = new Flex();
    const mainPtrState = new SwarmPointerState();
    const extPtrState = createSmallSwarmState(EXT_N);
    const forkPtrState = createSmallSwarmState(FORK_N);

    // Monotonically integrated phase clocks — hover speedups accelerate smoothly with ZERO phase jumps.
    let mainPhi = 1.6;
    let extPhi = 2.4;
    let forkPhi = 1.1;
    let edgePhase = 0.14;
    let recordPhase = 0.8;
    let receiptPhase = 0.5;
    let corePhase = 0.4;

    const zoneAlpha: Record<ZoneId, number> = {
      compute: 1, record: 1, rules: 1, checkpoints: 1, extensions: 1, surfaces: 1, core: 1,
    };
    const zoneFocus: Record<ZoneId, number> = {
      compute: 0, record: 0, rules: 0, checkpoints: 0, extensions: 0, surfaces: 0, core: 0,
    };

    const pointer: StagePointer & { inside: boolean; rawX: number; rawY: number; seeded: boolean } = {
      x: DESKTOP_GEO.w / 2, y: DESKTOP_GEO.h / 2, vx: 0, vy: 0, presence: 0, inside: false, rawX: 0, rawY: 0, seeded: false,
    };

    let pal = readPalette(currentThemeMode());
    let rebuildField = true;
    let disposed = false;

    // The optical chamber under the map: lenses for the three computers, depth for their agents and a
    // recessed grid that leans toward the focused area. The 2D canvas keeps every label and hit test.
    const opticsCanvas = opticsRef.current;
    let optics: Optics | null = null;
    let opticsBorn = 0;
    let tiltX = 0;
    let tiltY = 0;
    let spotAmt = 0;
    let spotX = DESKTOP_GEO.w / 2;
    let spotY = DESKTOP_GEO.h / 2;
    const dropOptics = () => {
      const o = optics;
      optics = null;
      P.sink = null;
      if (opticsCanvas) opticsCanvas.style.opacity = '0';
      o?.dispose();
    };
    const startOptics = () => {
      if (!opticsCanvas || optics || disposed || !opticsAllowed(false)) return;
      const r = stage.getBoundingClientRect();
      const g0 = r.width < COMPACT_BP ? COMPACT_GEO : DESKTOP_GEO;
      void loadOptics(opticsCanvas, { w: g0.w, h: g0.h, bw: 1, bh: 1, scale: 1, offX: 0, offY: 0 }).then((o) => {
        if (!o) return;
        if (disposed || reducedMotion) {
          o.dispose();
          return;
        }
        optics = o;
        o.setPalette(pal);
        o.onLost(() => dropOptics());
        opticsBorn = performance.now() / 1000;
      });
    };
    let rafId = 0;
    let lastT: number | null = null;
    let canvasHit: ZoneId | null = null;
    const motionQuery = typeof window.matchMedia === 'function'
      ? window.matchMedia('(prefers-reduced-motion: reduce)')
      : null;
    let reducedMotion = motionQuery?.matches ?? false;

    const layoutForWidth = (width: number): SceneGeo => (width < COMPACT_BP ? COMPACT_GEO : DESKTOP_GEO);
    if (!reducedMotion) requestAnimationFrame(() => startOptics());

    const toStage = (clientX: number, clientY: number) => {
      const r = stage.getBoundingClientRect();
      const g = layoutForWidth(r.width);
      geoRef.current = g;
      const scale = Math.min(r.width / g.w, r.height / g.h);
      const offX = (r.width - g.w * scale) / 2;
      const offY = (r.height - g.h * scale) / 2;
      return {
        x: (clientX - r.left - offX) / Math.max(0.01, scale),
        y: (clientY - r.top - offY) / Math.max(0.01, scale),
        g,
      };
    };

    const drawZoneTag = (num: string, label: string, zId: ZoneId, g: SceneGeo) => {
      const a = zoneAlpha[zId];
      const f = zoneFocus[zId];
      const { x, y, size } = g.tags[zId];
      const gap = g.compact ? 3 : 4;
      const numW = P.measure(`${num} `, size, 500, 'mono');
      const lblW = P.measure(label, size, 500, 'mono');
      const totalW = numW + lblW + gap;
      const x0 = x - totalW / 2;
      const lblColor = mix(pal.muted, pal.ink, clamp(f));
      P.text(num, x0, y, {
        size, weight: 500, align: 'left', color: mix(pal.muted, pal.ink, clamp(f)), alpha: a * lerp(0.86, 1, f),
      });
      P.text(label, x0 + numW + gap, y, {
        size, weight: 500, align: 'left', color: lblColor, alpha: a * lerp(0.86, 1, f),
      });
      if (f > 0.005) {
        const span = totalW * eO(clamp(f));
        const cx = x0 + totalW / 2;
        P.stroke(pal.accent, clamp(f) * 0.92 * a, g.compact ? 2.0 : 2.3);
        P.line(cx - span / 2, y + (g.compact ? 14 : 16), cx + span / 2, y + (g.compact ? 14 : 16));
      }
    };

    const syncRipples = (flex: Flex, list: Ripple[], m: number) => {
      flex.reset(m);
      for (let i = list.length - 1; i >= 0; i--) {
        if (m - list[i].t0 > 3.2) list.splice(i, 1);
        else flex.ripples.push(list[i]);
      }
    };

    const renderFrame = (nowMs: number) => {
      if (disposed) return;
      const now = nowMs / 1000;
      const rawDt = lastT === null ? 1 / 60 : now - lastT;
      const dt = rawDt <= 0 ? 0 : Math.min(0.05, rawDt);
      lastT = now;
      clockRef.current = now;

      const rect = stage.getBoundingClientRect();
      if (rect.width > 10 && rect.height > 10) {
        const g = layoutForWidth(rect.width);
        if (g !== geoRef.current) {
          geoRef.current = g;
          rebuildField = true;
          mainPtrState.reset();
        }
        const dpr = Math.min(2, window.devicePixelRatio || 1);
        const bw = Math.round(rect.width * dpr);
        const bh = Math.round(rect.height * dpr);
        if (canvas.width !== bw || canvas.height !== bh) {
          canvas.width = bw;
          canvas.height = bh;
          rebuildField = true;
        }

        const scale = Math.min(bw / g.w, bh / g.h);
        const offX = (bw - g.w * scale) / 2;
        const offY = (bh - g.h * scale) / 2;
        const viewScale = scale / dpr;

        if (rebuildField) {
          buildOutsideField(fieldCanvas, Math.ceil(g.w * scale), Math.ceil(g.h * scale), scale, pal, g.w, g.h, g.pitch);
          rebuildField = false;
        }

        // Smooth pointer presence & low-pass filtered velocity (exact model from stage.ts)
        if (!reducedMotion && dt > 0) {
          const targetP = pointer.inside ? 1 : 0;
          const kp = 1 - Math.exp(-dt * (targetP > pointer.presence ? 9.5 : 4.5));
          pointer.presence += (targetP - pointer.presence) * kp;
          if (pointer.inside) {
            if (!pointer.seeded) {
              pointer.x = pointer.rawX;
              pointer.y = pointer.rawY;
              pointer.vx = 0;
              pointer.vy = 0;
              pointer.seeded = true;
            } else {
              const kpos = 1 - Math.exp(-dt * 19);
              const nx = pointer.x + (pointer.rawX - pointer.x) * kpos;
              const ny = pointer.y + (pointer.rawY - pointer.y) * kpos;
              let ivx = (nx - pointer.x) / dt;
              let ivy = (ny - pointer.y) / dt;
              const mag = Math.hypot(ivx, ivy);
              if (mag > 1200) {
                const s = 1200 / mag;
                ivx *= s;
                ivy *= s;
              }
              const kv = 1 - Math.exp(-dt * 10);
              pointer.vx += (ivx - pointer.vx) * kv;
              pointer.vy += (ivy - pointer.vy) * kv;
              pointer.x = nx;
              pointer.y = ny;
            }
          } else {
            const decay = Math.exp(-dt * 9);
            pointer.vx *= decay;
            pointer.vy *= decay;
            if (pointer.presence < 0.008) pointer.seeded = false;
          }
        } else if (reducedMotion) {
          pointer.presence = 0;
          pointer.vx = 0;
          pointer.vy = 0;
        }
        const activePtr: StagePointer | null = !reducedMotion && pointer.presence > 0.002 ? pointer : null;

        // Calm, asymmetric hover & selection spotlight (no harsh strobing on hover)
        const { selectedArea: sel, hoveredArea: hov, lens: curLens, plan: curPlan } = stateRef.current;
        const selZone = isZoneId(sel) ? sel : null;
        const hovZone = isZoneId(hov) ? hov : null;
        const builtOnly = curLens === 'built';
        const byId = new Map(curPlan.pillars.map((p) => [p.id, p]));

        for (const zId of ZONE_IDS) {
          const p = byId.get(zId);
          let targetA = 1;
          let targetF = 0;
          if (selZone) {
            if (zId === selZone) {
              targetA = 1;
              targetF = 1;
            } else if (hovZone && zId === hovZone) {
              targetA = 0.78;
              targetF = 0.52;
            } else {
              targetA = 0.24;
              targetF = 0;
            }
          } else if (hovZone) {
            if (zId === hovZone) {
              targetA = 1;
              targetF = 1;
            } else {
              targetA = 0.62;
              targetF = 0;
            }
          } else if (builtOnly && (!p || p.built === 0)) {
            targetA = 0.24;
          }

          if (reducedMotion || dt === 0) {
            zoneAlpha[zId] = targetA;
            zoneFocus[zId] = targetF;
          } else {
            const kA = 1 - Math.exp(-dt * (targetA > zoneAlpha[zId] ? 10 : 5.5));
            const kF = 1 - Math.exp(-dt * (targetF > zoneFocus[zId] ? 11 : 5.5));
            zoneAlpha[zId] += (targetA - zoneAlpha[zId]) * kA;
            zoneFocus[zId] += (targetF - zoneFocus[zId]) * kF;
          }
        }

        // Advance continuous phase accumulators monotonically (zero phase jumps!)
        if (!reducedMotion && dt > 0) {
          mainPhi += dt * (0.62 + 0.14 * zoneFocus.compute);
          extPhi += dt * (0.58 + 0.30 * zoneFocus.extensions);
          forkPhi += dt * (0.48 + 0.30 * zoneFocus.checkpoints);
          edgePhase = (edgePhase + dt * (0.16 + 0.07 * zoneFocus.rules)) % 1;
          recordPhase += dt * (1.1 + 0.55 * Math.max(zoneFocus.record, zoneFocus.checkpoints));
          receiptPhase += dt * (1.2 + 0.45 * zoneFocus.surfaces);
          corePhase += dt * (1.2 + 0.45 * zoneFocus.core);
        }
        const m = reducedMotion ? 2.4 : now;

        // Prepare membranes + active ripples
        syncRipples(mainFlex, mainRipplesRef.current, m);
        syncRipples(extFlex, extRipplesRef.current, m);
        syncRipples(forkFlex, forkRipplesRef.current, m);

        const vm = g.vm;
        const mainN = g.compact ? 145 : MAIN_N;
        const extN = g.compact ? 28 : EXT_N;
        const forkN = g.compact ? 20 : FORK_N;

        evalSwarm(
          seedsMain,
          {
            cx: vm.x, cy: vm.y, R: vm.R, phi: mainPhi, phase: 0, flow: 0.14, lim: 0.96, band: 0.09, stretch: 1,
            offset: (th) => mainFlex.at(th),
          },
          mainX, mainY, mainN,
        );

        // Mask pointer presence smoothly with distance so hovering distant zones doesn't tug the VM
        let mainPtr: StagePointer | null = null;
        if (activePtr) {
          const dVmPtr = Math.hypot(activePtr.x - vm.x, activePtr.y - vm.y);
          const nearVm = 1 - smooth(seg(dVmPtr, vm.R + (g.compact ? 45 : 85), vm.R + (g.compact ? 120 : 210)));
          if (nearVm > 0.002) {
            mainPtr = { ...activePtr, presence: activePtr.presence * nearVm };
          }
        }
        const reaction = reducedMotion
          ? { controlFocus: 0, outsidePull: 0, contactAngle: 0 }
          : reactSwarmToPointer(
              vm.x, vm.y, vm.R, mainX, mainY, seedsMain, mainFlex, mainPtr, g.rules, mainN, mainPtrState,
            );
        // Scale main membrane bulge proportionally from home page's R=278 down to vm.R (~2.8% max)
        if (mainFlex.bulges.length > 0) {
          const bulgeScale = (vm.R / 278) * 0.92;
          for (const b of mainFlex.bulges) {
            b.amp = Math.min(vm.R * 0.028, b.amp * bulgeScale);
          }
          for (let i = 0; i < mainN; i++) {
            const rx = mainX[i] - vm.x;
            const ry = mainY[i] - vm.y;
            const rr = Math.hypot(rx, ry);
            const limR = vm.R * 0.96 + mainFlex.at(Math.atan2(ry, rx));
            if (rr > limR && rr > 1e-4) {
              const k = limR / rr;
              mainX[i] = vm.x + rx * k;
              mainY[i] = vm.y + ry * k;
            }
          }
        }

        evalSwarm(
          seedsExt,
          {
            cx: g.ext.x, cy: g.ext.y, R: g.ext.R,
            phi: extPhi, phase: 1.9, flow: 0.14, lim: 0.94, band: 0.09, stretch: 1,
            offset: (th) => extFlex.at(th),
          },
          extX, extY, extN,
        );
        if (!reducedMotion) {
          reactSmallSwarm(
            g.ext.x, g.ext.y, g.ext.R, extX, extY, seedsExt, extFlex, activePtr, extN, extPtrState, dt,
          );
        }

        evalSwarm(
          seedsFork,
          {
            cx: g.fork.x, cy: g.fork.y, R: g.fork.R,
            phi: forkPhi, phase: 3.1, flow: 0.11, lim: 0.94, band: 0.09, stretch: 1,
            offset: (th) => forkFlex.at(th),
          },
          forkX, forkY, forkN,
        );
        if (!reducedMotion) {
          reactSmallSwarm(
            g.fork.x, g.fork.y, g.fork.R, forkX, forkY, seedsFork, forkFlex, activePtr, forkN, forkPtrState, dt,
          );
        }

        // The chamber takes the field, the agents and the glass over as it fades in.
        const live = optics;
        const share = live ? smooth(clamp((now - opticsBorn) / OPTICS_FADE)) : 0;
        if (opticsCanvas) opticsCanvas.style.opacity = live ? String(share) : '0';
        P.sink = live;
        live?.begin();
        const agents = (xs: Float32Array, ys: Float32Array, n: number, base: number, radius: (i: number) => number, alpha: number) => {
          if (live) for (let i = 0; i < n; i++) live.dot(base + i, xs[i], ys[i], radius(i), pal.ink, alpha);
          const a2 = alpha * (1 - share);
          if (a2 <= 0.003) return;
          P.fill(pal.ink, a2);
          for (let i = 0; i < n; i++) P.disc(xs[i], ys[i], radius(i));
        };

        // Begin frame with shared Painter
        P.begin(pal, scale, viewScale);
        const HW = P.HW;
        const BW = Math.max(P.BW, g.compact ? 1.8 : 2.0);
        const PR = g.compact ? Math.max(1.7, P.PR * 0.8) : Math.max(2.1, P.PR * 0.95);

        // Stamp cached outside field and punch clean transparent moats around each vessel
        ctx.setTransform(1, 0, 0, 1, 0, 0);
        if (share < 1) {
          ctx.globalAlpha = 1 - share;
          ctx.drawImage(fieldCanvas, offX, offY);
          ctx.globalAlpha = 1;
        }
        ctx.setTransform(scale, 0, 0, scale, offX, offY);

        const moats = [
          { x: vm.x, y: vm.y, r: g.collarR + (g.compact ? 12 : 18) },
          { x: g.ext.x, y: g.ext.y, r: g.ext.R + (g.compact ? 11 : 15) },
          { x: g.core.x, y: g.core.y, r: g.core.R + (g.compact ? 14 : 20) },
          { x: g.fork.x, y: g.fork.y, r: g.fork.R + (g.compact ? 10 : 13) },
        ];
        ctx.save();
        ctx.globalCompositeOperation = 'destination-out';
        ctx.fillStyle = '#000';
        for (const mt of moats) {
          ctx.beginPath();
          ctx.arc(mt.x, mt.y, mt.r, 0, TAU);
          ctx.fill();
        }
        ctx.restore();

        // Quiet optical outside field glow under cursor (the chamber draws it on its own grid once live)
        if (activePtr && share < 1) {
          const pitch = g.pitch;
          const rad = g.compact ? 110 : 160;
          const cx = g.w / 2;
          const cy = g.h / 2;
          const x0 = cx + Math.floor((Math.max(0, activePtr.x - rad) - cx) / pitch) * pitch;
          const y0 = cy + Math.floor((Math.max(0, activePtr.y - rad) - cy) / pitch) * pitch;
          ctx.fillStyle = css(mix(pal.ink, pal.accentInk, clamp(reaction.controlFocus * 0.85)));
          for (let y = y0; y <= Math.min(g.h, activePtr.y + rad); y += pitch) {
            for (let x = x0; x <= Math.min(g.w, activePtr.x + rad); x += pitch) {
              const dp = Math.hypot(x - activePtr.x, y - activePtr.y);
              if (dp >= rad) continue;
              let fade = 1;
              for (const mt of moats) fade *= seg(Math.hypot(x - mt.x, y - mt.y), mt.r - 4, mt.r + 16);
              if (fade <= 0.01) continue;
              const u = 1 - dp / rad;
              const glow = u * u * activePtr.presence * fade;
              ctx.globalAlpha = clamp(glow * (pal.mode === 'dark' ? 0.54 : 0.46)) * (1 - share);
              ctx.beginPath();
              ctx.arc(x, y, 1.1 + 1.35 * glow, 0, TAU);
              ctx.fill();
            }
          }
          ctx.globalAlpha = 1;
        }

        // 06 App & CLI
        {
          const a = zoneAlpha.surfaces;
          const f = zoneFocus.surfaces;
          paintMark(P, g.app.markX, g.app.markY, g.app.markS + 1.2 * f, pal.ink, pal.accent, a);

          if (g.compact) {
            // Compact: mark beside 3-row receipt at top-left + subtle dashed stem toward VM collar
            const rx = g.app.markX + 26;
            const ry0 = g.app.markY - 16;
            P.stroke(pal.ink, (0.48 + 0.2 * f) * a, HW);
            P.line(rx, ry0, rx, ry0 + 34);
            const rows: readonly [number, number, boolean][] = [
              [6, 24, false],
              [17, 32, true],
              [28, 20, false],
            ];
            rows.forEach(([dy, len, acc], i) => {
              const pulse = reducedMotion ? 0.92 : 0.78 + 0.22 * Math.sin(receiptPhase - i * 0.9);
              P.stroke(acc ? pal.accent : pal.ink, (acc ? 0.92 : 0.56) * pulse * a, acc ? BW : HW);
              P.line(rx, ry0 + dy, rx + len, ry0 + dy);
            });
            P.stroke(pal.wire, (0.36 + 0.18 * f) * a, HW);
            ctx.setLineDash([3, 5]);
            P.line(106, 130, 122, 152);
            ctx.setLineDash([]);
          } else {
            const ax = g.app.x;
            const ay = g.app.y;
            P.stroke(pal.wire, (0.38 + 0.18 * f) * a, HW);
            ctx.setLineDash([3, 5]);
            P.line(ax + 40, ay, vm.x - g.collarR - 14, ay);
            ctx.setLineDash([]);

            const rx = ax - 24;
            const ry0 = ay - 16;
            P.stroke(pal.ink, (0.48 + 0.2 * f) * a, HW);
            P.line(rx, ry0, rx, ry0 + 54);
            const rows: readonly [number, number, boolean][] = [
              [11, 38, false],
              [27, 50, true],
              [43, 32, false],
            ];
            rows.forEach(([dy, len, acc], i) => {
              const pulse = reducedMotion ? 0.92 : 0.78 + 0.22 * Math.sin(receiptPhase - i * 0.9);
              P.stroke(acc ? pal.accent : pal.ink, (acc ? 0.92 : 0.56) * pulse * a, acc ? BW : HW);
              P.line(rx, ry0 + dy, rx + len, ry0 + dy);
            });
            P.text('receipt', ax, ry0 + 74, { size: 15.5, align: 'center', color: mix(pal.muted, pal.ink, f * 0.5), alpha: 0.84 * a });
          }
          drawZoneTag('06', 'App & CLI', 'surfaces', g);
        }

        // 03 Rules & secrets (helper collar + vault + blocked LAN + direct provider wire + rules/hold)
        {
          const a = zoneAlpha.rules;
          const f = zoneFocus.rules;
          P.stroke(mix(pal.ink, pal.accent, f * 0.65), (0.42 + 0.44 * f) * a, HW * (1 + 0.35 * f));
          P.circle(vm.x, vm.y, g.collarR);

          const tickCount = g.compact ? 48 : 60;
          P.stroke(mix(pal.ink, pal.accent, f * 0.4), (0.26 + 0.32 * f) * a, HW * 0.85);
          ctx.beginPath();
          for (let k = 0; k < tickCount; k++) {
            const ang = (k * TAU) / tickCount;
            const len = k % 4 === 0 ? (g.compact ? 6.5 : 8) : (g.compact ? 3.2 : 4);
            ctx.moveTo(vm.x + Math.cos(ang) * g.collarR, vm.y + Math.sin(ang) * g.collarR);
            ctx.lineTo(vm.x + Math.cos(ang) * (g.collarR + len), vm.y + Math.sin(ang) * (g.collarR + len));
          }
          ctx.stroke();

          const portX = g.port.x;
          const portY = g.port.y;

          // Single clean horizontal wire: swap port -> api.anthropic.com
          P.stroke(pal.ink, (0.52 + 0.3 * f) * a, HW * (1 + 0.15 * f));
          P.line(portX, portY, g.api.x - 9, g.api.y);

          // Vertical vault feed straight into the swap port
          const vHalf = g.compact ? 9.5 : 11;
          ctx.setLineDash([2.5, 4]);
          P.stroke(pal.wire, (0.55 + 0.2 * f) * a, HW);
          P.line(g.vault.x, g.vault.y + vHalf + 2, portX, portY - 6);
          ctx.setLineDash([]);

          P.fill(pal.paper, 0.96 * a);
          ctx.fillRect(g.vault.x - vHalf, g.vault.y - vHalf, vHalf * 2, vHalf * 2);
          P.stroke(pal.ink, (0.76 + 0.18 * f) * a, HW);
          ctx.strokeRect(g.vault.x - vHalf, g.vault.y - vHalf, vHalf * 2, vHalf * 2);
          P.circle(g.vault.x, g.vault.y, g.compact ? 2.8 : 3.2);
          P.text('vault', g.compact ? g.vault.x + vHalf + 7 : g.vault.x - (vHalf + 6), g.vault.y, {
            size: g.compact ? 15.5 : 16.5, align: g.compact ? 'left' : 'right', color: mix(pal.muted, pal.ink, f * 0.5), alpha: 0.88 * a,
          });

          // Blocked LAN probe branching vertically off the wire midpoint
          const stubX = g.lanX;
          const stubH = g.compact ? 36 : 42;
          ctx.setLineDash([2, 4]);
          P.stroke(pal.wire, 0.48 * a, HW);
          P.line(stubX, portY - 4, stubX, portY - stubH);
          ctx.setLineDash([]);
          P.stroke(pal.bad, 0.88 * a, BW);
          P.line(stubX - 8, portY - stubH - 4, stubX + 8, portY - stubH - 4);
          P.text('LAN ✕', stubX, portY - stubH - 22, {
            size: g.compact ? 15 : 15.5, align: 'center', color: pal.bad, alpha: 0.88 * a,
          });

          P.stroke(pal.wire, (0.72 + 0.18 * f) * a, HW);
          P.circle(g.api.x, g.api.y, g.compact ? 5.5 : 6);
          P.text('api.anthropic.com', g.api.x + 12, g.api.y, {
            size: g.compact ? 15.5 : 16, color: mix(pal.muted, pal.ink, f * 0.5), alpha: 0.88 * a,
          });

          // Placeholder exits VM radially -> swaps to real secret at collar port -> rides straight to api.anthropic.com
          const cyc = edgePhase;
          const innerX = vm.x + Math.cos(g.portAng) * (vm.R - 14);
          const innerY = vm.y + Math.sin(g.portAng) * (vm.R - 14);
          const tokA = seg(cyc, 0.02, 0.1) * (1 - seg(cyc, 0.86, 0.96)) * a;
          if (tokA > 0.01) {
            let tx: number;
            let ty: number;
            let swapped = false;
            if (cyc < 0.28) {
              const u = eIO(seg(cyc, 0.02, 0.28));
              tx = lerp(innerX, portX, u);
              ty = lerp(innerY, portY, u);
            } else {
              const u = eIO(seg(cyc, 0.30, 0.84));
              tx = lerp(portX, g.api.x - 8, u);
              ty = portY;
              swapped = true;
            }
            if (swapped) {
              P.fill(pal.accent, tokA);
              P.disc(tx, ty, g.compact ? 4.0 : 4.6);
            } else {
              P.stroke(pal.ink, tokA, BW * 0.9);
              P.circle(tx, ty, g.compact ? 3.8 : 4.2);
            }
            const sw = seg(cyc, 0.27, 0.32) * (1 - seg(cyc, 0.36, 0.52)) * a;
            if (sw > 0.01) {
              P.stroke(pal.accent, 0.8 * sw, BW);
              P.circle(portX, portY, 6 + 12 * (1 - sw));
            }
            const ok = seg(cyc, 0.81, 0.86) * (1 - seg(cyc, 0.9, 0.99)) * a;
            if (ok > 0.01) {
              P.stroke(pal.ok, 0.88 * ok, HW * 1.25);
              P.circle(g.api.x, g.api.y, 5.5 + 8 * (1 - ok));
              P.text('200', g.api.x, g.api.y - 18, { size: 15, align: 'center', color: pal.ok, alpha: ok * 0.92 });
            }
          }

          P.fill(pal.accent, 0.94 * a);
          P.disc(portX, portY, (g.compact ? 3.8 : 4.3) + 0.5 * f);

          // Level deterministic rules -> hold gate on the centerline
          const rx = g.rules.x;
          const ry = g.rules.y;
          const arm = g.compact ? 22 : 26;
          ctx.setLineDash([3, 5]);
          P.stroke(pal.wire, (0.44 + 0.34 * Math.max(reaction.controlFocus, f * 0.6)) * a, HW);
          P.line(vm.x + g.collarR + 6, ry, rx - arm - 2, ry);
          ctx.setLineDash([]);

          P.stroke(pal.ink, (0.56 + 0.22 * f) * a, HW);
          P.line(rx - arm, ry, rx + arm, ry);
          P.line(rx, ry - 11, rx, ry + 11);

          const glow = Math.max(reaction.controlFocus, f);
          if (glow > 0.005) {
            const haloR = lerp(8.5, 13.5, glow) + (reducedMotion ? 0 : 1.8 * glow * Math.sin(corePhase * 2.1));
            P.stroke(pal.accent, 0.7 * glow * a, BW);
            P.circle(rx, ry, haloR);
          }
          P.fill(pal.accent, a);
          P.disc(rx, ry, (g.compact ? 5.4 : 6) + f * 1.1);
          P.text('rules', rx, ry - 25, { size: g.compact ? 16 : 17, align: 'center', color: pal.accentInk, alpha: a });

          const hx = g.hold.x;
          const hy = g.hold.y;
          const hR = g.compact ? 10.5 : 11.5;
          P.stroke(pal.wire, (0.48 + 0.2 * f) * a, HW);
          P.line(rx + arm + 2, ry, hx - hR - 1, hy);
          P.fill(pal.paper, 0.96 * a);
          P.disc(hx, hy, hR);
          P.stroke(pal.warn, 0.9 * a, BW * 0.92);
          P.circle(hx, hy, hR);
          P.fill(pal.ink, 0.88 * a);
          P.disc(hx, hy, 3.4);
          P.text('hold', hx + hR + 7, hy, { size: 15.5, color: pal.warnInk, alpha: 0.9 * a });

          drawZoneTag('03', 'Rules & secrets', 'rules', g);
        }

        // 02 Record (clean hash-chained outside record spine: disk writes, model calls, flags)
        {
          const a = zoneAlpha.record;
          const f = zoneFocus.record;
          const sx = g.spine.x;
          const top = g.spine.top;
          const bot = g.spine.bot;

          const gr = ctx.createLinearGradient(0, top, 0, bot);
          gr.addColorStop(0, css(pal.ink, 0));
          gr.addColorStop(0.18, css(pal.ink, (0.52 + 0.24 * f) * a));
          gr.addColorStop(0.82, css(pal.ink, (0.52 + 0.24 * f) * a));
          gr.addColorStop(1, css(pal.ink, 0));
          ctx.strokeStyle = gr;
          ctx.globalAlpha = 1;
          ctx.lineWidth = HW * (1 + 0.25 * f);
          P.line(sx, top, sx, bot);

          const ticks: readonly [number, number, string, boolean][] = [
            [g.spine.tickYs[0], g.compact ? 16 : 22, 'src/auth.ts', false],
            [g.spine.tickYs[1], g.compact ? 14 : 20, 'model call', false],
            [g.spine.tickYs[2], g.compact ? 16 : 22, 'ci.yml', true],
          ];
          const arcR = g.compact ? 8 : 9.5;
          const arcMid = (g.spine.tickYs[1] - g.spine.tickYs[0]) / 2;
          ticks.forEach(([ty, len, lbl, isWarn], i) => {
            const br = reducedMotion ? 0.92 : 0.78 + 0.22 * Math.sin(recordPhase - i * 0.9);
            P.stroke(isWarn ? pal.bad : pal.ink, 0.82 * br * a, BW * 0.85);
            P.line(sx, ty, sx + len, ty);
            if (i > 0) {
              P.stroke(pal.ink, 0.24 * a, HW);
              ctx.beginPath();
              ctx.arc(sx - 1, ty - arcMid, arcR, Math.PI / 2, Math.PI * 1.5);
              ctx.stroke();
            }
            P.text(lbl, sx + (g.compact ? 22 : 30), ty, {
              size: g.compact ? 15.5 : 16, color: isWarn ? pal.bad : mix(pal.muted, pal.ink, f * 0.5), alpha: 0.88 * a,
            });
          });

          drawZoneTag('02', 'Record', 'record', g);
        }

        // 04 Checkpoints & forks (checkpoint ruler + straight vertical 0 B CoW fork)
        {
          const a = zoneAlpha.checkpoints;
          const f = zoneFocus.checkpoints;
          const ck = g.ck;
          P.stroke(pal.ink, (0.56 + 0.22 * f) * a, HW);
          P.line(ck.x0, ck.y, ck.x1, ck.y);
          for (let k = 0; k < ck.count; k++) {
            const tx = ck.startX + k * ck.step;
            const tall = k === ck.ck1Idx || k === ck.ck2Idx;
            const sweep = reducedMotion ? 1 : lerp(1, 0.76 + 0.24 * Math.sin(recordPhase * 1.6 + k * 0.8), f);
            const col = tall ? mix(pal.ink, pal.accent, f) : pal.ink;
            P.stroke(col, (tall ? 0.9 : 0.4) * sweep * a, tall ? BW : HW);
            P.line(tx, ck.y - (tall ? 9.5 : 4.5), tx, ck.y + (tall ? 9.5 : 4.5));
          }
          const ck1X = ck.startX + ck.ck1Idx * ck.step;
          const ck2X = ck.startX + ck.ck2Idx * ck.step;
          P.text('ck-01', ck1X, ck.y - 21, { size: 15, align: 'center', color: pal.muted, alpha: 0.84 * a });
          P.text('ck-02', ck2X, ck.y - 21, { size: 15, align: 'center', color: pal.ink, alpha: 0.9 * a });

          // Straight vertical dashed fork drop from ck-02 directly into 0 B fork
          ctx.setLineDash([2.5, 4]);
          P.stroke(pal.wire, (0.65 + 0.2 * f) * a, HW);
          P.line(g.fork.x, ck.y + 11, g.fork.x, g.fork.y - g.fork.R - 5);
          ctx.setLineDash([]);

          agents(forkX, forkY, forkN, 600, () => PR * 0.68, pal.swarm * 0.76 * a);
          P.stroke(mix(pal.ink, pal.accent, f), (0.64 + 0.32 * f) * a, HW * (1.2 + 0.2 * f));
          P.ring(g.fork.x, g.fork.y, g.fork.R, 0, TAU, forkFlex);
          ctx.stroke();
          if (!g.compact) {
            P.text('0 B fork', g.fork.x, g.fork.y + g.fork.R + 20, { size: 15, align: 'center', color: pal.muted, alpha: 0.84 * a });
          }
          drawZoneTag('04', 'Checkpoints & forks', 'checkpoints', g);
        }

        // 05 Extensions (protective precaution stem + opinion diamond + isolated extension vm)
        {
          const a = zoneAlpha.extensions;
          const f = zoneFocus.extensions;
          const rx = g.rules.x;
          const ry = g.rules.y;

          // Straight vertical dashed precaution line from rules to isolated extension vm
          ctx.setLineDash([4.5, 4]);
          P.stroke(pal.opinion, (0.72 + 0.24 * f) * a, HW * 1.25);
          P.line(rx, ry + 14, g.ext.x, g.ext.y - g.ext.R - 5);
          ctx.setLineDash([]);

          // Hollow opinion diamond centered cleanly on the vertical stem
          const dmX = rx;
          const dmY = Math.round((ry + 14 + g.ext.y - g.ext.R - 5) / 2);
          const dmS = g.compact ? 6 : 7;
          P.fill(pal.paper, a);
          P.stroke(pal.opinion, 0.92 * a, 2);
          ctx.beginPath();
          ctx.moveTo(dmX, dmY - dmS);
          ctx.lineTo(dmX + dmS, dmY);
          ctx.lineTo(dmX, dmY + dmS);
          ctx.lineTo(dmX - dmS, dmY);
          ctx.closePath();
          ctx.fill();
          ctx.stroke();

          agents(extX, extY, extN, 400, (i) => PR * 0.7 * seedsExt.sn[i], pal.swarm * 0.84 * a);
          P.stroke(pal.opinion, (0.82 + 0.18 * f) * a, BW * (1 + 0.15 * f));
          P.ring(g.ext.x, g.ext.y, g.ext.R, 0, TAU, extFlex);
          ctx.stroke();
          if (!g.compact) {
            P.text('extension vm', g.ext.x, g.ext.y + g.ext.R + 20, {
              size: 15, align: 'center', color: pal.opinion, alpha: 0.86 * a,
            });
          }
          drawZoneTag('05', 'Extensions', 'extensions', g);
        }

        // 07 Engine & checks (cleanly detached Zig core + live verified-guarantees arc)
        {
          const a = zoneAlpha.core;
          const f = zoneFocus.core;
          const cx = g.core.x;
          const cy = g.core.y;
          const cR = g.core.R;
          const rail = g.compact ? 14 : 19;

          P.stroke(pal.ink, (0.8 + 0.18 * f) * a, HW * (1.2 + 0.2 * f));
          P.circle(cx, cy, cR);
          P.stroke(pal.ink, 0.52 * a, HW);
          P.line(cx - rail, cy, cx + rail, cy);
          P.fill(pal.accent, a);
          P.disc(cx + (reducedMotion ? 0 : 1.5 * Math.sin(corePhase * 0.75)), cy, (g.compact ? 4 : 5) + 0.5 * f);

          const vR = cR + (g.compact ? 10 : 12);
          const totalG = curPlan.guarantees.length;
          const valG = curPlan.validatedCount;
          const ratio = totalG > 0 ? valG / totalG : 0;

          P.stroke(pal.line, 0.72 * a, 2.2);
          P.circle(cx, cy, vR);
          if (ratio > 0) {
            const sweepStart = -Math.PI / 2 + (reducedMotion ? 0 : 0.06 * f * Math.sin(corePhase * 1.4));
            P.stroke(pal.ok, (0.9 + 0.1 * f) * a, (g.compact ? 2.8 : 3.2) + 0.35 * f);
            ctx.lineCap = 'round';
            ctx.beginPath();
            ctx.arc(cx, cy, vR, sweepStart, sweepStart + TAU * ratio);
            ctx.stroke();
            ctx.lineCap = 'butt';
          }

          P.text(`${valG} / ${totalG} verified`, cx, cy - vR - (g.compact ? 17 : 18), {
            size: 15, align: 'center', color: pal.ok, alpha: 0.9 * a,
          });
          drawZoneTag('07', 'Engine & checks', 'core', g);
        }

        // 01 Computers & agents (main particle swarm + flexing membrane)
        {
          const a = zoneAlpha.compute;
          const f = zoneFocus.compute;
          agents(mainX, mainY, mainN, 0, (i) => PR * seedsMain.sn[i], pal.swarm * a);

          P.stroke(pal.ink, (0.9 + 0.1 * f) * a, BW * (1 + 0.16 * f));
          P.ring(vm.x, vm.y, vm.R, 0, TAU, mainFlex);
          ctx.stroke();

          if (reaction.outsidePull > 0.005) {
            const pull = clamp(reaction.outsidePull);
            const span = 0.32 + 0.2 * pull;
            ctx.lineCap = 'round';
            P.stroke(pal.accent, pull * 0.74 * a, BW * (1.15 + 0.3 * pull));
            P.ring(vm.x, vm.y, vm.R, reaction.contactAngle - span / 2, span, mainFlex);
            ctx.stroke();
            ctx.lineCap = 'butt';
          }
          drawZoneTag('01', 'Computers', 'compute', g);
        }

        // Transient click confirmation pulse rings (smooth eO expand + fade)
        if (!reducedMotion && pulseRingsRef.current.length > 0) {
          const rings = pulseRingsRef.current;
          for (let i = rings.length - 1; i >= 0; i--) {
            const rg = rings[i];
            const u = (m - rg.t0) / rg.dur;
            if (u >= 1) {
              rings.splice(i, 1);
              continue;
            }
            if (u <= 0) continue;
            const e = eO(u);
            const col = rg.kind === 'ok' ? pal.ok : rg.kind === 'opinion' ? pal.opinion : pal.accent;
            P.stroke(col, (1 - e) * 0.65, BW * (1 - 0.35 * e));
            P.circle(rg.x, rg.y, lerp(rg.r0, rg.r1, e));
          }
        }
      }

      if (optics && P.sink === optics && rect.width > 10 && rect.height > 10) {
        const g = geoRef.current;
        const dpr = Math.min(2, window.devicePixelRatio || 1);
        const bw = Math.round(rect.width * dpr);
        const bh = Math.round(rect.height * dpr);
        const scale = Math.min(bw / g.w, bh / g.h);
        const { selectedArea: sel, hoveredArea: hov } = stateRef.current;
        const focus = isZoneId(hov) ? hov : isZoneId(sel) ? sel : null;
        let tx = 0;
        let ty = 0;
        let focusTarget = 0;
        if (focus) {
          const c = zoneCenter(focus, g);
          spotX = c.x;
          spotY = c.y;
          ty = clamp((c.x - g.w / 2) / (g.w / 2), -1, 1) * FOCUS_TILT;
          tx = -clamp((c.y - g.h / 2) / (g.h / 2), -1, 1) * FOCUS_TILT;
          focusTarget = 1;
        } else if (pointer.presence > 0.002) {
          ty = clamp((pointer.x - g.w / 2) / (g.w / 2), -1, 1) * POINTER_TILT * pointer.presence;
          tx = -clamp((pointer.y - g.h / 2) / (g.h / 2), -1, 1) * POINTER_TILT * pointer.presence;
        }
        // A calm lean: about half a second to settle, never a snap.
        const kT = 1 - Math.exp(-(1 / 60) * 5);
        tiltX += (tx - tiltX) * kT;
        tiltY += (ty - tiltY) * kT;
        spotAmt += (focusTarget - spotAmt) * kT;
        optics.setView({ w: g.w, h: g.h, bw, bh, scale, offX: (bw - g.w * scale) / 2, offY: (bh - g.h * scale) / 2 });
        const vm = g.vm;
        optics.render({
          time: now,
          depth: 1,
          dust: 0.55,
          field: { cx: g.w / 2, cy: g.h / 2, pitch: g.pitch, rx: g.w * 0.5, ry: g.h * 0.54, alpha: 0.92, dot: 1.4 },
          moats: [
            { x: vm.x, y: vm.y, r: g.collarR + (g.compact ? 12 : 18), a: 1 },
            { x: g.ext.x, y: g.ext.y, r: g.ext.R + (g.compact ? 11 : 15), a: 1 },
            { x: g.core.x, y: g.core.y, r: g.core.R + (g.compact ? 14 : 20), a: 1 },
            { x: g.fork.x, y: g.fork.y, r: g.fork.R + (g.compact ? 10 : 13), a: 1 },
          ],
          pointer: pointer.presence > 0.002 ? { x: pointer.x, y: pointer.y, presence: pointer.presence, focus: 0 } : null,
          tiltX,
          tiltY,
          spot: spotAmt > 0.002 ? { x: spotX, y: spotY, r: g.h * 0.5, amount: spotAmt * 0.85 } : null,
        });
      }

      if (!reducedMotion) {
        rafId = requestAnimationFrame(renderFrame);
      } else {
        rafId = 0;
      }
    };

    const scheduleSingle = () => {
      if (disposed || rafId) return;
      rafId = requestAnimationFrame(renderFrame);
    };
    requestRedrawRef.current = () => {
      if (reducedMotion) scheduleSingle();
    };

    const onPointerMove = (e: PointerEvent) => {
      // Touch taps shouldn't leave a lingering hover spotlight after lifting a finger
      if (e.pointerType === 'touch') return;
      const pt = toStage(e.clientX, e.clientY);
      pointer.rawX = pt.x;
      pointer.rawY = pt.y;
      pointer.inside = true;
      const hit = hitTestZone(pt.x, pt.y, pt.g);
      stage.style.cursor = hit ? 'pointer' : 'default';
      if (hit !== canvasHit) {
        canvasHit = hit;
        stateRef.current.onHoverArea(hit, hit !== null);
      }
    };

    const onPointerLeave = () => {
      pointer.inside = false;
      stage.style.cursor = 'default';
      if (canvasHit !== null) {
        canvasHit = null;
        stateRef.current.onHoverArea(null, false);
      }
    };

    const onClick = (e: MouseEvent) => {
      if ((e.target as HTMLElement | null)?.closest('.ws-map-reset')) return;
      const pt = toStage(e.clientX, e.clientY);
      const g = pt.g;
      const hit = hitTestZone(pt.x, pt.y, g);
      if (hit) {
        const next = stateRef.current.selectedArea === hit ? null : hit;
        const angle = hit === 'extensions'
          ? Math.atan2(pt.y - g.ext.y, pt.x - g.ext.x)
          : hit === 'checkpoints'
            ? Math.atan2(pt.y - g.fork.y, pt.x - g.fork.x)
            : Math.atan2(pt.y - g.vm.y, pt.x - g.vm.x);
        triggerZoneFeedback(hit, angle);
        stateRef.current.onSelectArea(next);
      } else if (stateRef.current.selectedArea !== null) {
        triggerZoneFeedback(null, Math.atan2(pt.y - g.vm.y, pt.x - g.vm.x));
        stateRef.current.onSelectArea(null);
      } else {
        triggerZoneFeedback(null, Math.atan2(pt.y - g.vm.y, pt.x - g.vm.x));
      }
    };

    stage.addEventListener('pointermove', onPointerMove);
    stage.addEventListener('pointerleave', onPointerLeave);
    stage.addEventListener('click', onClick);

    const resizeObserver = typeof ResizeObserver !== 'undefined'
      ? new ResizeObserver(() => {
          rebuildField = true;
          if (reducedMotion) scheduleSingle();
        })
      : null;
    resizeObserver?.observe(stage);

    const themeObserver = typeof MutationObserver !== 'undefined'
      ? new MutationObserver(() => {
          pal = readPalette(currentThemeMode());
          optics?.setPalette(pal);
          rebuildField = true;
          if (reducedMotion) scheduleSingle();
        })
      : null;
    themeObserver?.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });

    const onMotionChange = (ev: MediaQueryListEvent) => {
      reducedMotion = ev.matches;
      if (reducedMotion) dropOptics();
      else startOptics();
      if (!reducedMotion && !rafId) {
        lastT = null;
        rafId = requestAnimationFrame(renderFrame);
      } else if (reducedMotion) {
        scheduleSingle();
      }
    };
    motionQuery?.addEventListener('change', onMotionChange);

    rafId = requestAnimationFrame(renderFrame);

    return () => {
      disposed = true;
      dropOptics();
      requestRedrawRef.current = null;
      if (rafId) cancelAnimationFrame(rafId);
      stage.removeEventListener('pointermove', onPointerMove);
      stage.removeEventListener('pointerleave', onPointerLeave);
      stage.removeEventListener('click', onClick);
      resizeObserver?.disconnect();
      themeObserver?.disconnect();
      motionQuery?.removeEventListener('change', onMotionChange);
    };
  }, []);

  const activeZoneId = hoveredArea ?? selectedArea;
  const activePillar: PillarGroup | null = activeZoneId
    ? plan.pillars.find((p) => p.id === activeZoneId) ?? null
    : null;
  if (activePillar) {
    lastCaptionRef.current = {
      num: activePillar.num,
      title: activePillar.title,
      built: activePillar.built,
      total: activePillar.total,
    };
  }
  const captionData = activePillar ?? lastCaptionRef.current;
  const builtOnly = lens === 'built';

  const onTabKeyDown = (index: number, e: KeyboardEvent<HTMLButtonElement>) => {
    const count = plan.pillars.length;
    if (!count) return;
    let nextIdx: number | null = null;
    if (e.key === 'ArrowRight') nextIdx = (index + 1) % count;
    else if (e.key === 'ArrowLeft') nextIdx = (index - 1 + count) % count;
    else if (e.key === 'Home') nextIdx = 0;
    else if (e.key === 'End') nextIdx = count - 1;
    else if (e.key === 'Escape' && selectedArea !== null) {
      e.preventDefault();
      onSelectArea(null);
      return;
    }
    if (nextIdx !== null) {
      e.preventDefault();
      tabRefs.current[nextIdx]?.focus();
    }
  };

  return (
    <section className="ws-map-band joint" aria-label="Ravine interactive architecture sculpture">
      <div className="ws-map-stage" ref={stageRef}>
        <canvas className="ws-map-optics" ref={opticsRef} aria-hidden="true" />
        <canvas
          className="ws-map-canvas"
          ref={canvasRef}
          aria-hidden="true"
        />
        <div className="ws-map-overlay">
          <span
            className={`ws-map-caption${activePillar ? ' is-visible' : ''}`}
            aria-live="polite"
            aria-hidden={!activePillar}
          >
            {captionData ? (
              <>
                <b>{captionData.num} {captionData.title}</b>
                {' · '}
                {captionData.built} / {captionData.total} built
              </>
            ) : null}
          </span>
          <button
            type="button"
            className={`ws-map-reset${selectedArea ? ' is-visible' : ''}`}
            tabIndex={selectedArea ? 0 : -1}
            aria-hidden={!selectedArea}
            onClick={() => onSelectArea(null)}
          >
            All {plan.pillars.length} areas
          </button>
        </div>
      </div>

      <div className="ws-zone-strip cal-track" role="tablist" aria-label="Ravine architecture areas">
        <span className="cal-bar" aria-hidden="true" />
        {plan.pillars.map((pillar, index) => {
          const isSelected = selectedArea === pillar.id;
          const isHovered = hoveredArea === pillar.id && !isSelected;
          const isDim = !selectedArea && builtOnly && pillar.built === 0;
          return (
            <button
              key={pillar.id}
              ref={(el) => { tabRefs.current[index] = el; }}
              type="button"
              role="tab"
              data-area={pillar.id}
              className={`ws-zone-tab${isSelected ? ' is-active' : ''}${isHovered ? ' is-hovered' : ''}${isDim ? ' is-dim' : ''}`}
              aria-selected={isSelected}
              onMouseEnter={() => onHoverArea(pillar.id, true)}
              onMouseLeave={() => onHoverArea(null, false)}
              onFocus={() => onHoverArea(pillar.id, true)}
              onBlur={() => onHoverArea(null, false)}
              onKeyDown={(e) => onTabKeyDown(index, e)}
              onClick={(event) => {
                // A dot in the meter opens its own feature; anywhere else on the tab focuses the area.
                const dot = event.target instanceof Element ? event.target.closest<HTMLElement>('[data-feature]') : null;
                const key = dot?.dataset.feature;
                if (key && onOpenFeature) {
                  onOpenFeature(pillar.id, key);
                  return;
                }
                if (isZoneId(pillar.id)) triggerZoneFeedback(pillar.id);
                onSelectArea(isSelected ? null : pillar.id);
              }}
            >
              <span className="ws-zt-top">
                <span className="ws-zt-num">{pillar.num}</span>
                <span className={`ws-counter${pillar.built > 0 ? ' is-hot' : ''}`}>
                  <b>{String(pillar.built).padStart(2, '0')}</b>
                  <span>/{pillar.total}</span>
                </span>
              </span>
              <span className="ws-zt-name">{pillar.short}</span>
              <DotMeter rows={pillar.features as Row[]} label={`${pillar.built} of ${pillar.total} built`} />
            </button>
          );
        })}
      </div>
    </section>
  );
}
