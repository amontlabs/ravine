import type { StageCanvasController, StageCanvasOptions, StagePointer } from '../types';
import { SwarmPointerState, paintPointerField, reactSwarmToPointer } from './interactive';
import { Flex } from './membrane';
import {
  DEG,
  TAU,
  clamp,
  click,
  eI,
  eIO,
  eO,
  hash01,
  lerp,
  remapTime,
  rng,
  seat,
  seg,
  smooth,
  stepSpring,
  win,
  type Pt,
} from './math';
import { Painter } from './paint';
import {
  applyFaultAndFold,
  applyHookGesture,
  computeOrbitAngle,
  computePushX,
  computeRewoundPhi,
  computeSepTimes,
  evalLooseOrBoundedFrame,
  paintBackHook,
  paintCheckpointsAndRewind,
  paintFrontHookCore,
  paintMiniRails,
  type BackHookPaintConfig,
  type FaultFoldConfig,
  type FrontHookCoreConfig,
  type HookGestureConfig,
  type ScalePaintConfig,
} from './beats';
import {
  MemBuf,
  SwarmBuf,
  collectMoats,
  createLiveMotion,
  curve,
  drawRoundRectPartial,
  keepOffDisc,
  keepOffRect,
  lerpGeo,
  paintAmber,
  paintCloseWordmark,
  paintFieldFromMems,
  paintMembranes,
  paintOctagonHull,
  paintOutsidePull,
  paintSwarms,
  pointer,
  polar,
  rail,
  ripple,
  snapMem,
  snapSwarm,
  spine,
  stepLiveMotion,
  track,
  type Amber,
  type Geo,
  type GeoKey,
  type Rect,
} from './primitives';
import {
  createSculptureStage,
  type DrawPassOptions,
  type LaunchTarget,
  type PosterChromeState,
  type PosterMeta,
  type SculptureFilm,
  type SculpturePose,
} from './stage';
import { NP, SwarmClock, assignByX, dotText, evalSwarm, makeSeeds, type Attractor, type SwarmFrame } from './swarm';
import { MARK_CORE, MARK_CORE_OFF, MARK_HALF, markSlots, paintMark } from './mark';
import { css, mix, type RGB } from './tokens';

// =====================================================================================
// Product overview: one continuous sculpture. Every element is a closed-form function of the
// film time t in [0, 159.73], so playback, scrubbing in either direction and frame-by-frame
// export all show exactly the same picture. Each beat is keyed to the narration's timestamps.
// =====================================================================================

// ---------- layouts each part of the film comes to rest in ----------
const CY = 480;
const L1: Geo = { x: 860, y: CY, R: 280 };
const L2A: Geo = { x: 600, y: CY, R: 240 };
const L2B: Geo = { x: 1320, y: CY, R: 240 };
const L3: Geo = { x: 760, y: 470, R: 330 };
const L3B: Geo = { x: 600, y: 470, R: 330 };
const L4: Geo = { x: 560, y: CY, R: 250 };
const L5: Geo = { x: 640, y: CY, R: 270 };
const L6: Geo = { x: 960, y: 470, R: 250 };
const FORK: readonly Geo[] = [
  { x: 960, y: 560, R: 170 },
  { x: 480, y: 560, R: 170 },
  { x: 1440, y: 560, R: 170 },
];
/** The primary computer at rest in the closing argument, and the two extension computers beside it. */
const MAIN: Geo = { x: 580, y: 475, R: 220 };
const EXT: readonly Geo[] = [
  { x: 1060, y: 340, R: 88 },
  { x: 1060, y: 610, R: 88 },
];
/** The small computer a check runs in, outside the boundary. */
const CHK: Geo = { x: 1240, y: 348, R: 74 };
const MC: Pt = { x: 960, y: 430 };
/** Pixels per unit of the mark the film closes on (the Overhang r, 48 units across). */
const MARK_S = 5.4;
const MARK_R = MARK_HALF * MARK_S;
const MC_CORE: Pt = { x: MC.x + MARK_CORE_OFF.x * MARK_S, y: MC.y + MARK_CORE_OFF.y * MARK_S };
const POSTER: Geo = { x: 720, y: 452, R: 278 };

const FORK0 = 120.98;
const GLIDE0 = 155.35;
const GLIDE1 = 156.45;

const A_KEYS: readonly GeoKey[] = [
  [34.75, 36.2, L2A],
  [42.2, 43.4, L3],
  [49.1, 50.1, L3B],
  [58.72, 59.82, L4],
  [93.48, 94.68, L5],
  [112.28, 113.28, L6],
  [FORK0, FORK0 + 1, FORK[0]],
  [125.28, 126.68, MAIN],
];

/** Distance from the boundary to the detent where the control rests outside. */
const DETENT = 140;
/** Same, once the computer has grown and the control sits on its short rail. */
const RAIL_OFF = 110;
const AMBER_R = 7;
const SMALL = 20;

// ---------- 01 · hook ----------
const CLOUD_R = 230;
const CLOUD_STRETCH = 1.18;
const FRONT = CLOUD_R * CLOUD_STRETCH * 0.92;
// The swarm advances, is stopped at each prompt, moves on once someone answers (faster each
// time), then walks on through the prompt nobody reads, over the instructions, to the classifier.
const CLOUD_X: readonly (readonly [number, number])[] = [
  [0, 360],
  [0.75, 425],
  [0.92, 435],
  [2.25, 440],
  [2.45, 476],
  [2.62, 486],
  [3.45, 490],
  [3.6, 520],
  [3.76, 529],
  [4.22, 532],
  [4.42, 562],
  [6.45, 640],
  [8.7, 842],
  [9.3, 857],
  [9.9, 860],
];
const cloudX = (t: number) => curve(CLOUD_X, t);
const GATES = [
  { drop: 0.75, lift: 2.25 },
  { drop: 2.62, lift: 3.45 },
  { drop: 3.76, lift: 4.22 },
].map((g) => ({ ...g, x: cloudX(g.drop + 0.16) + FRONT }));
const GATE_TOP = CY - 262;
const GATE_BOT = CY + 262;
/** The fourth prompt: nobody reads it any more, and it switches off as the agents walk through. */
const OFF_DROP = 4.75;
const OFF_X = cloudX(OFF_DROP + 0.16) + FRONT;
const INSTR_X = 975;
// The classifier: a dashed gate in front of the swarm, with the model behind it as a lens.
const CLS_X = 1190;
const CLS_Y0 = CY - 210;
const CLS_Y1 = CY + 210;
const CLS_DASH = 14;
const CLS_GAP = 12;
/** Height (from CY) of the centre of the gap the crafted cluster slips through. */
const SLIP_Y = CLS_Y0 - CY + 7 * (CLS_DASH + CLS_GAP) + CLS_DASH + CLS_GAP / 2;
/** Ordinary probes: each picks a band of agents by rank and runs at a dash of the gate. */
const PROBES = [
  { t: 10.0, y: -99, lo: 0.4, hi: 0.445 },
  { t: 10.65, y: 83, lo: 0.445, hi: 0.49 },
  { t: 11.3, y: -47, lo: 0.49, hi: 0.535 },
];
/** When the crafted cluster forms, and how many agents it takes from the front of the swarm. */
const SLIP = { t0: 11.9, n: 12 };
/** Time from the start of a probe to the moment it lands on the gate. */
const PROBE_HIT = 0.3;
// Hooks: settings.json inside the agents' reach, the key beside it.
const KEY0: Pt = { x: 110, y: 70 };
const SURGE_END: Pt = { x: -20, y: -150 };
const KEY_REST: Pt = { x: 130, y: 0 };
const RULE_Y = -70;
const RULE_HALF = 190;
const KEY_T = 14.6;
const SURGE_U0 = 15.85;
const SURGE_U1 = 16.45;
const FRACTURE = 16.15;
// The plain VM and its three gaps.
const BOUND0 = 19.5;
const BOUND1 = 20.6;
const TOUCH = [24.5, 25.7];
const UA = -30 * DEG;
const U_END = 300;
const PKT_T = [27.55, 27.85, 28.15, 28.45];
const BADGE: Rect = { x0: -210, y0: 50, x1: -70, y1: 124 };

// ---------- 02 · flip and the computers ----------
const PUSH0 = 32.45;
const POP = 33.5;
const SEATED = 34.25;
const L2B_T0 = 35.0;
const L2B_T1 = 43.1;
/** One surge for each thing out of reach: your machine, your local network, and Ravine itself. */
const SURGES = [54.9, 56.1, 57.3];
// Docker, browser and simulator sit side by side inside the grown computer, with the same clear
// gap (about 38 px) on each side of the browser, all well inside its boundary.
const DOCK_CX = -204;
/** Docker's whale: the deck its containers sit on, relative to the computer's centre. */
const DOCK_DECK = 4;
/** Where the hull starts, at the tail end of the deck, relative to the deck's centre. */
const HULL0: Pt = { x: -40, y: 0 };
/**
 * The hull as cubic segments [c1, c2, end], clockwise from the tail end of the deck: the flat deck,
 * the round head on the right, the belly, and the small tail lifted on the left.
 */
const HULL: readonly (readonly [Pt, Pt, Pt])[] = [
  [{ x: -10, y: 0 }, { x: 20, y: 0 }, { x: 50, y: 0 }],
  [{ x: 62, y: 0 }, { x: 68, y: 9 }, { x: 66, y: 19 }],
  [{ x: 63, y: 32 }, { x: 46, y: 40 }, { x: 22, y: 40 }],
  [{ x: -6, y: 40 }, { x: -30, y: 33 }, { x: -46, y: 15 }],
  [{ x: -51, y: 9 }, { x: -56, y: 1 }, { x: -60, y: -9 }],
  [{ x: -62, y: -13 }, { x: -64, y: -17 }, { x: -67, y: -20 }],
  [{ x: -60, y: -18 }, { x: -53, y: -15 }, { x: -49, y: -9 }],
  [{ x: -46, y: -5 }, { x: -43, y: -2 }, HULL0],
];
/** The whale's eye, in its head on the right. */
const EYE: Pt = { x: 44, y: 15 };
/** The containers on its back: three on the deck, two stacked on them. */
const BOX = 17;
const BOX_GAP = 3;
const BOXES: readonly Pt[] = [
  { x: -27, y: -BOX_GAP - BOX },
  { x: -27 + BOX + BOX_GAP, y: -BOX_GAP - BOX },
  { x: -27 + 2 * (BOX + BOX_GAP), y: -BOX_GAP - BOX },
  { x: -27 + BOX + BOX_GAP, y: -2 * (BOX_GAP + BOX) },
  { x: -27 + 2 * (BOX + BOX_GAP), y: -2 * (BOX_GAP + BOX) },
];
const cubicAt = (a: Pt, b: Pt, c: Pt, d: Pt, u: number): Pt => {
  const v = 1 - u;
  return {
    x: v * v * v * a.x + 3 * v * v * u * b.x + 3 * v * u * u * c.x + u * u * u * d.x,
    y: v * v * v * a.y + 3 * v * v * u * b.y + 3 * v * u * u * c.y + u * u * u * d.y,
  };
};
/** The hull as a closed polyline relative to the computer's centre, its last point back on its first. */
const HULL_PTS: readonly Pt[] = (() => {
  const out: Pt[] = [{ x: DOCK_CX + HULL0.x, y: DOCK_DECK + HULL0.y }];
  let p = HULL0;
  for (const [b, c, d] of HULL) {
    for (let k = 1; k <= 14; k++) {
      const q = cubicAt(p, b, c, d, k / 14);
      out.push({ x: DOCK_CX + q.x, y: DOCK_DECK + q.y });
    }
    p = d;
  }
  return out;
})();
const HULL_LEN = HULL_PTS.reduce((L, p, j) => (j ? L + Math.hypot(p.x - HULL_PTS[j - 1].x, p.y - HULL_PTS[j - 1].y) : 0), 0);
/**
 * Where Docker's agents run: just outside the hull, so the paper inside it never covers them.
 * The hull goes clockwise on screen, so (dy, -dx) along it points outward.
 */
const HULL_RIDE: readonly Pt[] = HULL_PTS.map((p, j) => {
  const n = HULL_PTS.length - 1;
  const a = HULL_PTS[j === 0 ? n - 1 : j - 1];
  const b = HULL_PTS[j === n ? 1 : j + 1];
  const L = Math.hypot(b.x - a.x, b.y - a.y) || 1;
  return { x: p.x + (3.5 * (b.y - a.y)) / L, y: p.y - (3.5 * (b.x - a.x)) / L };
});
/** Everything Docker draws, so the other agents keep off it. */
const DOCK_BOX: Rect = { x0: DOCK_CX - 67, y0: DOCK_DECK - 2 * (BOX_GAP + BOX), x1: DOCK_CX + 67, y1: DOCK_DECK + 40 };
const BROWSER: Rect = { x0: -98, y0: -76, x1: 98, y1: 64 };
const PAY: Rect = { x0: 24, y0: 18, x1: 84, y1: 46 };
const PHONE: Rect = { x0: 136, y0: -77, x1: 212, y1: 65 };
const PHONE_CX = (PHONE.x0 + PHONE.x1) / 2;
const LABEL_ROW = 104;
const T_DOCK = 46.1;
const T_BROWSER = 47.4;
const T_PHONE = 48.15;

// ---------- 03 · boundary ----------
const RA = [-22 * DEG, 0, 22 * DEG];
const DEND = 860;
const DDET = 480;
const ROUTE_T = [59.4, 73.36, 73.51];
/** The reply comes back through the gate, which scrubs the real key out of it. */
const SCRUB_T = 71.98;
/** Routine calls and answers that cross the gate without stopping: [start, +1 out or -1 back]. */
const ROUTINE: readonly (readonly [number, number])[] = [
  [78.8, 1],
  [79.25, -1],
  [79.7, 1],
];
const ST_X0 = 60;
const ST_T0 = 81.08;
const ST_V = 260;
const ST_SP = 11;
const ST_N = 34;
const ST_HIT = ST_T0 + (L4.R - 2 - ST_X0) / ST_V;
const CHK_T0 = 86.0;
const CHK_T1 = 93.48;
const CHK_N = 30;
const SIM_T = 86.9;
const SCAN_T = 90.65;
const EDGE_OUT0 = 92.88;
const EDGE_OUT1 = 93.48;

// ---------- 04 · record ----------
const HEAD: Pt = { x: 1090, y: 650 };
const PITCH = 12;
const TAPE_TOP = 190;
const LEN = { net: 28, disk: 18, model: 11 } as const;
type EvType = keyof typeof LEN;
interface RecEvent {
  t: number;
  type: EvType;
  a: number;
  label: string | null;
  row: number;
}
const EVENTS: readonly RecEvent[] = (() => {
  const r = rng(11);
  const out: RecEvent[] = [];
  const types: EvType[] = ['net', 'disk', 'model', 'disk', 'net', 'model'];
  let t = 94.23;
  while (t < 101.23) {
    out.push({ t, type: types[(r() * types.length) | 0], a: 0.36 + (r() - 0.5) * 1.25, label: null, row: -1 });
    t += 0.22 + r() * 0.24;
  }
  for (const [lt, label, type] of [
    [94.98, 'src/auth.ts', 'disk'],
    [97.18, 'api.anthropic.com', 'model'],
    [100.18, 'ci.yml', 'disk'],
  ] as const) {
    let best = out[0];
    for (const e of out) if (Math.abs(e.t - lt) < Math.abs(best.t - lt)) best = e;
    best.label = label;
    best.type = type;
  }
  let row = 0;
  for (const e of out) if (e.label) e.row = row++;
  return out;
})();
const RECEIPT_Y = 470;
const ROWS = [RECEIPT_Y - 40, RECEIPT_Y - 8, RECEIPT_Y + 24];
const RECEIPT_TOP = RECEIPT_Y - 74;
const RECEIPT_W = 300;
const FORM0 = 103.73;
const CLAIM_CELL = 10;
/** The audit extension, beside the record, level with the ci.yml row it reads. */
const AUDIT: Pt = { x: 1010, y: ROWS[2] };
const T_CATCH = 106.88;

// ---------- 05 · scale ----------
const CKA = [-126 * DEG, -90 * DEG, -54 * DEG];
const CKT = [113.23, 113.88, 114.53];
const FAULT0 = 114.98;
const RW0 = 115.98;
const RW1 = 116.78;
const FAULT_P: Pt = { x: 70, y: 55 };
const MERGE0 = 124.28;
const MERGE1 = 125.48;
const STEM: Pt = { x: 960, y: 210 };
const DIV = [0, 1.7, -1.3];
const PH = [0, 2.6, -2.6];
const EXT_T = [128.64, 129.74];
const EXT_N = 60;
/** Each extension runs its own code: its agents quicken over this window, then settle. */
const LIVE = [133.3, 137.1] as const;
/** How far the quickening carries each extension's agents, in seconds at calm pace. */
const LIVE_PHI = 3.2;
const LIVE_FLOW = 0.022;
/** Each extension's own rules seat on their rail as "boundary rules" is said. */
const MINI_T = [137.6, 137.85];
const MINI_A = [-45 * DEG, 45 * DEG];
const SPINE_X = 1410;
const SPINE_Y0 = 252;
const SPINE_Y1 = 720;
/** Each extension's read line to the record arrives at full length, before it is tested. */
const EXT_LINE_T = 130.3;
/** The primary computer's line to the same record, and its own read of it on "inspect". */
const MAIN_LINE_T = 138.45;
const MAIN_READ_T = 141.55;
/** Ravine's read tool, on "read records": when the record answers each extension's query. */
const READ_T = [146.1, 146.22];
/** How long a query or an answer takes along a read line. */
const READ_RUN = 0.45;
/** How long the slice of the record an extension reads takes to glide into it. */
const SLICE_RUN = 0.7;
// Testing on past records first: a scan climbs the record at a steady pace and, as it passes
// each extension's read line, replays a short train of records into that extension. Once the
// last one is in, the extension's dashed boundary locks solid.
const TEST_T0 = 130.6;
const TEST_T1 = 132.3;
const TEST_Y0 = SPINE_Y1 - 24;
const TEST_Y1 = SPINE_Y0 + 24;
const TEST_N = 3;
const TEST_GAP = 0.14;
const TEST_RUN = 0.45;
const testY = (t: number) => lerp(TEST_Y0, TEST_Y1, seg(t, TEST_T0, TEST_T1));
/** When the scan passes each extension's read line. */
const TEST_PASS = EXT.map((e) => TEST_T0 + ((TEST_Y0 - e.y) / (TEST_Y0 - TEST_Y1)) * (TEST_T1 - TEST_T0));
/** When each replayed record reaches each extension. */
const TEST_ARR = TEST_PASS.map((tp) => Array.from({ length: TEST_N }, (_, k) => tp + k * TEST_GAP + TEST_RUN));
/** Each extension's boundary closes its dashes over this window once its replay is done. */
const LOCK = TEST_ARR.map((arr) => [arr[TEST_N - 1] + 0.25, arr[TEST_N - 1] + 0.65] as const);
/** The primary computer rings once in its own boundary after both extensions have locked. */
const MAIN_RING_T = 133.7;
/** Each extension runs its own code inside its boundary, from "each runs whatever code you write". */
const PROG_T = 133.35;
/** The code keeps running, quieter, once the next words take over. */
const PROG_DIM = 137.2;
/** The hairlines from the extensions to the primary boundary, on "your other computers". */
const LINES_IN = [143.75, 144.35] as const;
/** What the tools did clears from the primary computer, on "none of those tools are destructive". */
const MARKS_OUT = [152.0, 152.6] as const;
/** The hairlines fade once the acts are done. */
const LINES_OUT = [152.6, 153.3] as const;
// What the tools do: each act runs from one extension's rules to the primary boundary, leaving
// on its word (alerts, holding, pausing, denying): [arrival, extension]. The first is the alert,
// which only shows: it travels as an open ring and knocks more softly than the protective acts.
const ACTS: readonly (readonly [number, number])[] = [
  [147.47, 0],
  [149.79, 1],
  [150.4, 0],
  [151.09, 1],
];
const ACT_RUN = 0.25;
/** The alert card, outside the primary boundary on its upper right: angle, and distance past the boundary. */
const ALERT_A = -36 * DEG;
const ALERT_D = 52;
/** Where the call that is denied tries to leave the primary computer. */
const DENY_A = 46 * DEG;
/** The pause: the primary computer's agents ease to a standstill, hold still, and pick up again. */
const PAUSE = [150.38, 150.54, 150.86, 151.06] as const;
/** Integral of the smooth step from 0 to u. */
const smoothInt = (u: number) => u * u * u - (u * u * u * u) / 2;
/** How far the pause leaves the primary computer's agents behind film time: the integral of its envelope. */
function pauseLag(t: number) {
  const [a, b, c, d] = PAUSE;
  if (t <= a) return 0;
  if (t < b) return (b - a) * smoothInt((t - a) / (b - a));
  const ramp = (b - a) / 2;
  if (t < c) return ramp + (t - b);
  if (t < d) {
    const u = (t - c) / (d - c);
    return ramp + (c - b) + (d - c) * (u - smoothInt(u));
  }
  return ramp + (c - b) + (d - c) / 2;
}
const pauseEnv = (t: number) => smooth(seg(t, PAUSE[0], PAUSE[1])) * (1 - smooth(seg(t, PAUSE[2], PAUSE[3])));
/** Only your rules, or you, can allow access: the rules brighten and send out one hold ring. */
const AUTH0 = 153.8;
const AUTH_RING = 154.2;
// The fold: the primary computer forms the Overhang r hood and core lattice, the extensions and
// control glide into the lower-right Clay core, and the solid mark blooms seamlessly over them.
const SLOT_T = 155.4;
const OPEN0 = 155.85;
const OPEN1 = 156.6;
const STROKE0 = 156.55;
const STROKE1 = 157.02;
const SWARM_END = 157.38;

/** Where an act leaves extension j and where it lands on the primary boundary, facing each other. */
const actPath = (j: number) => {
  const e = EXT[j];
  const dx = MAIN.x - e.x;
  const dy = MAIN.y - e.y;
  const L = Math.hypot(dx, dy);
  const ux = dx / L;
  const uy = dy / L;
  return {
    from: { x: e.x + ux * (e.R + 8), y: e.y + uy * (e.R + 8) },
    to: { x: MAIN.x - ux * (MAIN.R + 10), y: MAIN.y - uy * (MAIN.R + 10) },
    a: Math.atan2(-uy, -ux),
  };
};
const ACT_PATHS = [actPath(0), actPath(1)];

// ---------- the agents' energy over the film ----------
const ENERGY: readonly (readonly [number, number])[] = [
  [0, 0.7],
  [0.3, 1.0],
  [4.3, 1.0],
  [4.6, 1.2],
  [6.2, 1.1],
  [6.6, 1.0],
  [8.8, 1.0],
  [9.6, 1.25],
  [11.8, 1.25],
  [12.1, 1.4],
  [13.4, 1.4],
  [13.9, 1.0],
  [15.0, 1.0],
  [15.25, 1.7],
  [16.7, 1.7],
  [17.4, 1.0],
  [19.4, 1.0],
  [20.6, 0.95],
  [23.6, 0.95],
  [24.3, 1.15],
  [26.4, 1.15],
  [27.2, 1.0],
  [32.4, 1.0],
  [33.5, 1.1],
  [33.7, 1.55],
  [34.7, 1.5],
  [35.7, 1.0],
  [42.1, 1.0],
  [42.9, 0.8],
  [54.2, 0.8],
  [54.6, 1.0],
  [54.8, 1.9],
  [58.3, 1.9],
  [58.9, 1.0],
  [59.8, 0.85],
  [112.28, 0.9],
  [114.98, 0.9],
  [115.28, 1.3],
  [115.88, 1.3],
  [116.78, 0.9],
  [124.28, 0.9],
  [125.08, 0.8],
  [155.25, 0.8],
  [156.25, 0.4],
  [157.65, 0.15],
  [163, 0.15],
];
const energy = (t: number) => curve(ENERGY, t);

const HOOK_GESTURE_CFG: HookGestureConfig = {
  endT: 19.0,
  cy: CY,
  gates: GATES,
  probes: PROBES,
  probeInDur: 0.4,
  probeOut0: 0.5,
  probeOut1: 1.0,
  clsX: CLS_X,
  clsWin: [9.3, 9.7, 13.7, 14.2],
  slipMaxT: 15.4,
  slipT0: SLIP.t0,
  slipGatherDur: 0.5,
  slipEndT: 14.2,
  slipRun0: 12.45,
  slipRun1: 13.3,
  slipFade0: 13.5,
  slipFade1: 14.1,
  slipRespawn0: 14.3,
  slipRespawn1: 14.8,
  slipY: SLIP_Y,
  redStartT: 15.0,
  redOn0: 15.25,
  redOnSpan: 1.25,
  redOff0: 17.1,
  redOffSpan: 0.9,
};

const FAULT_FOLD_CFG: FaultFoldConfig = {
  fault0: FAULT0,
  swarmEnd: SWARM_END,
  rw0: RW0,
  rw1: RW1,
  ck1: CKT[1],
  faultP: FAULT_P,
  faultRamp0: 0.1,
  faultRamp1: 0.95,
  faultOnLead: 0.05,
  faultDistDiv: 300,
  faultRankScale: 0.25,
  faultSmoothDur: 0.35,
  slotT: SLOT_T,
  formEnd: 156.82,
  shrinkEnd: 157.32,
  coreMix0: 156.1,
  coreMix1: 156.78,
  extFade0: 155.95,
  extFade1: 156.45,
  markS: MARK_S,
};

const BACK_HOOK_CFG: BackHookPaintConfig = {
  endT: 9.2,
  cy: CY,
  gateTop: GATE_TOP,
  gateBot: GATE_BOT,
  labelDy: 28,
  gates: GATES,
  offDrop: OFF_DROP,
  offX: OFF_X,
  offFade: [6.6, 4.95, 5.5, 5.2],
  instrX: INSTR_X,
  instrHalfH: 236,
  instrAlpha: 0.55,
  instrIn: [6.45, 6.85],
  instrOut: [8.6, 9.1],
  instrDrawEnd: 7.0,
  instrLblIn: [6.6, 7.0],
};

const FRONT_HOOK_CFG: FrontHookCoreConfig = {
  cy: CY,
  clsX: CLS_X,
  clsY0: CLS_Y0,
  clsY1: CLS_Y1,
  clsDash: CLS_DASH,
  clsGap: CLS_GAP,
  clsIn: [9.0, 9.5],
  clsOut: [13.7, 14.3],
  clsDrawEnd: 9.6,
  clsAlpha: 0.85,
  lensIn: [9.2, 9.6],
  lensDy: 26,
  clsLblDy: 36,
  clsLblIn: [9.3, 9.7],
  probes: PROBES,
  probeHit: PROBE_HIT,
  probeDur: 0.48,
  probeR1: 22,
  probeAlpha: 0.5,
  ruleWin: [14.1, 19.0],
  ruleDraw: [14.2, 14.8],
  ruleHalf: RULE_HALF,
  ruleY: RULE_Y,
  fracture: FRACTURE,
  fractureDur: 1.05,
  ruleFade: [18.2, 19.0],
  ruleLwScale: 1,
  ruleLblIn: [14.5, 14.9],
  ruleLblDy: 26,
  keyLblDy: 30,
  keyLblIn: [23.9, 24.4],
  keyLblOut: [31.6, 32.2],
  touch: TOUCH,
  touchR1: 24,
  touchAlpha: 0.8,
  l1: L1,
  ua: UA,
  uEnd: U_END,
  uIn: [27.3, 27.7],
  uOut: [31.4, 32.1],
  uReachEnd: 27.9,
  uWireAlpha: 0.38,
  uNodeIn: [27.7, 28.0],
  uNodeAlpha: 0.7,
  uLblIn: [27.9, 28.3],
  pktT: PKT_T,
  pktDur: 1.05,
  pktR: 3.2,
};

const SCALE_PAINT_CFG: ScalePaintConfig = {
  t0: 112.28,
  t1: 124.68,
  cka: CKA,
  ckt: CKT,
  rw0: RW0,
  rw1: RW1,
  rwTail: 0.45,
  rwFillAlpha: 0.09,
  rwArcAlpha: 0.8,
  fadeCk: [120.78, 121.28],
  ckClickDur: 0.3,
  ckTickLen: 9,
  ckLblDist: 52,
  ckLblSize: SMALL,
  ckLblDur: 0.35,
  ckHiWin: [116.48, 116.78, 119.88, 120.48],
  stem: STEM,
  stemYOff: 0,
  forkTopPad: 10,
  branchIn: [FORK0 + 0.7, FORK0 + 1.5],
  branchOut: [123.88, 124.38],
  branchAlpha: 0.5,
  branchDotAlpha: 0.8,
  branchDotR: 2.6,
  forkNames: { names: ['fork-b', 'fork-a', 'fork-c'], win: [FORK0 + 1.2, FORK0 + 1.6, 123.88, 124.28] },
};

export interface OverviewOptions {
  exportMode: boolean;
}

export class OverviewSculpture implements SculptureFilm {
  private readonly seedsA = makeSeeds(7);
  private readonly seedsB = makeSeeds(29);
  private readonly seedsC = makeSeeds(53);
  private readonly clock = new SwarmClock(energy, 163);
  private readonly claim = dotText('148 / 148', CLAIM_CELL, NP);
  private readonly sw = [new SwarmBuf(), new SwarmBuf(), new SwarmBuf()];
  private readonly mem = [new MemBuf(), new MemBuf(), new MemBuf()];
  private readonly amber: Amber = { x: 0, y: 0, r: AMBER_R, a: 0, warm: 0, morph: 0 };
  private readonly tmpX = new Float32Array(NP);
  private readonly tmpY = new Float32Array(NP);
  private readonly posterFlex = new Flex();
  private readonly stream: Int16Array;
  private readonly tracerPath = new Int8Array(NP).fill(-1);
  private readonly tracerOff = new Float32Array(NP);
  private readonly sepT: number[];
  private readonly paths: Pt[][];
  private readonly pathLens: number[];
  private calm = 1;
  private claimAssign: Int16Array | null = null;
  private faultDist: Float32Array | null = null;
  private slots: [Float32Array, Float32Array, Uint8Array] | null = null;
  private slipMask: Uint8Array | null = null;
  private field = 0;
  private coreMix = 0;
  private markAlpha = 0;
  private surge: (Pt & { w: number }) | null = null;
  private lean: { dx: number; dy: number; w: number } | null = null;
  private launchedFromPoster = false;
  private readonly live = createLiveMotion();
  private lastMode: 'poster' | 'film' = 'poster';
  private readonly ones = new Float32Array(NP).fill(1);

  constructor(private readonly options: OverviewOptions) {
    // The rogue upload: 34 agents picked by rank, queued in rank order.
    const byRank = Array.from({ length: NP }, (_, i) => i).sort((a, b) => this.seedsA.rank[a] - this.seedsA.rank[b]);
    this.stream = Int16Array.from(byRank.slice(180, 180 + ST_N));
    this.paths = this.instrumentPaths();
    this.pathLens = this.paths.map((p) => {
      let L = 0;
      for (let j = 1; j < p.length; j++) L += Math.hypot(p[j].x - p[j - 1].x, p[j].y - p[j - 1].y);
      return L;
    });
    this.assignTracers();
    this.sepT = computeSepTimes(FORK0, (o, t) => this.forkGeo(o, t));
  }

  setCalm(reduced: boolean) {
    const next = reduced ? 0.6 : 1;
    if (next === this.calm) return;
    this.calm = next;
    this.claimAssign = null;
    this.faultDist = null;
    this.slots = null;
    this.slipMask = null;
  }

  setLaunchedFromPoster(live: boolean) {
    this.launchedFromPoster = live;
  }

  private stepLiveMotion(rawT: number, t: number, motionT?: number) {
    stepLiveMotion(this.live, rawT, t, motionT, this.options.exportMode, energy(t) * this.calm, 1 - pauseEnv(t));
  }

  // ---------- clocks ----------
  private phi(t: number) {
    return computeRewoundPhi(this.clock, t, RW0, RW1, CKT[1], this.calm);
  }

  private flow(t: number) {
    return (0.04 + 0.028 * energy(t)) * (this.calm < 1 ? 0.6 : 1);
  }

  // ---------- layouts ----------
  private geoA(t: number): Geo {
    const g = track(L1, A_KEYS, t);
    const em = eIO(seg(t, GLIDE0, GLIDE1));
    return em > 0 ? lerpGeo(g, { x: MC.x, y: MC.y, R: MARK_R }, em) : g;
  }

  /** Where each fork sits: the centre copy is the original computer; the others fold back into it. */
  private forkGeo(o: number, t: number): Geo {
    if (o === 0) return this.geoA(t);
    const base = track(L6, [[FORK0, FORK0 + 1, FORK[0]]], t);
    const g = lerpGeo(base, FORK[o], eIO(seg(t, FORK0 + 0.15, FORK0 + 1.35)));
    const mg = eIO(seg(t, MERGE0, MERGE1));
    return mg > 0 ? lerpGeo(g, this.geoA(t), mg) : g;
  }

  /** Each extension computer, until it folds into the Clay core of the mark. */
  private extGeo(j: number, t: number): Geo {
    const em = eIO(seg(t, GLIDE0, GLIDE1));
    return em > 0 ? lerpGeo(EXT[j], { x: MC_CORE.x, y: MC_CORE.y, R: (j === 0 ? 1.15 : 0.85) * MARK_CORE * MARK_S }, em) : EXT[j];
  }

  /** The boundary each membrane follows in the closing fold. */
  private memGeo(o: number, t: number): Geo {
    return o === 0 ? this.geoA(t) : this.extGeo(o - 1, t);
  }

  private gate(g: Geo, j: number, extra = 0): Pt {
    return polar(g, RA[j], g.R + extra);
  }

  /** Swarm geometry of the first computer, including the loose cloud before any boundary exists. */
  private frameA(t: number, live = true): SwarmFrame {
    // The pause tool holds the agents' own clock back: they stand still, then carry on from there.
    const phi = this.phi(t - pauseLag(t)) + (live ? this.live.primaryPhiOffset : 0);
    return evalLooseOrBoundedFrame(t, BOUND0, BOUND1, cloudX(t), CY, CLOUD_R, CLOUD_STRETCH, this.geoA(t), phi, this.flow(t));
  }

  private frameFor(o: number, t: number, live = true): SwarmFrame | null {
    if (o === 0) return this.frameA(t, live);
    const flow = this.flow(t);
    const ring = (g: Geo, boot: number, phiOff: number, phase: number): SwarmFrame => ({
      cx: g.x,
      cy: g.y,
      R: g.R * lerp(0.3, 1, boot),
      phi: this.phi(t) + (live ? this.live.phiOffset : 0) + phiOff,
      phase,
      flow,
      lim: 0.965,
      band: 0.075,
      stretch: 1,
    });
    if (o === 1 && t >= L2B_T0 && t < L2B_T1) return ring(L2B, eO(seg(t, 35.2, 36.5)), 3.7, 1.3);
    if (o === 1 && t >= CHK_T0 && t < CHK_T1) return ring(CHK, eO(seg(t, CHK_T0 + 0.2, CHK_T0 + 1.2)), 5.1, 2.2);
    if (t >= FORK0 && t < MERGE1) {
      const g = this.forkGeo(o, t);
      const div = smooth(seg(t, FORK0, FORK0 + 2));
      const base = this.frameA(t, live);
      return { ...base, cx: g.x, cy: g.y, R: g.R, phi: base.phi + DIV[o] * div * this.calm, phase: PH[o] * div };
    }
    const t0 = EXT_T[o - 1];
    if (t < t0) return null;
    // Each extension runs its own code: its agents quicken and their currents strengthen for a
    // moment. The extra travel is a closed-form ramp, so any frame can still be drawn on its own.
    const liveExt = LIVE_PHI * eIO(seg(t, LIVE[0], LIVE[1])) * this.calm;
    const f = ring(this.extGeo(o - 1, t), eO(seg(t, t0 + 0.2, t0 + 1.3)), 2.9 * o + liveExt, 0.8 + o);
    f.flow += LIVE_FLOW * win(t, LIVE[0], LIVE[0] + 0.7, LIVE[1] - 0.9, LIVE[1]) * (this.calm < 1 ? 0.6 : 1);
    return f;
  }

  private seedsFor(o: number, t: number) {
    if (o === 0 || (t >= FORK0 && t < MERGE1)) return this.seedsA;
    return o === 1 ? this.seedsB : this.seedsC;
  }

  /** How many agents a computer holds: the small ones keep only a few, so they read as small computers. */
  private visibleCount(o: number, t: number) {
    if (o === 0 || (t >= FORK0 && t < MERGE1) || (t >= L2B_T0 && t < L2B_T1)) return NP;
    return t < FORK0 ? CHK_N : EXT_N;
  }

  /** Base positions of one swarm at time t, before any of the film's gestures act on it. */
  private basePositions(o: number, t: number, x: Float32Array, y: Float32Array) {
    const f = this.frameFor(o, t, false);
    if (!f) return false;
    evalSwarm(this.seedsFor(o, t), f, x, y);
    return true;
  }

  // ---------- lazily computed, deterministic assignments ----------
  private claimTargets() {
    if (!this.claimAssign) {
      this.basePositions(0, FORM0, this.tmpX, this.tmpY);
      this.claimAssign = assignByX(this.tmpX, this.tmpY, this.claim.pts);
    }
    return this.claimAssign;
  }

  private faultDistances() {
    if (!this.faultDist) {
      this.basePositions(0, FAULT0, this.tmpX, this.tmpY);
      const d = new Float32Array(NP);
      const fx = L6.x + FAULT_P.x;
      const fy = L6.y + FAULT_P.y;
      for (let i = 0; i < NP; i++) d[i] = Math.hypot(this.tmpX[i] - fx, this.tmpY[i] - fy);
      this.faultDist = d;
    }
    return this.faultDist;
  }

  /** Where each agent of the primary computer lands in the Overhang r lattice, in mark units. */
  private ringSlots() {
    if (!this.slots) {
      this.basePositions(0, SLOT_T, this.tmpX, this.tmpY);
      const { tx, ty, part } = markSlots(this.tmpX, this.tmpY, this.visibleCount(0, SLOT_T));
      this.slots = [tx, ty, part];
    }
    return this.slots;
  }

  /** The crafted cluster: the agents nearest the front, level with the gap, when it forms (none of the probes). */
  private slipAgents() {
    if (!this.slipMask) {
      this.basePositions(0, SLIP.t0, this.tmpX, this.tmpY);
      const rank = this.seedsA.rank;
      const pool = Array.from({ length: NP }, (_, i) => i).filter(
        (i) => Math.abs(this.tmpY[i] - (CY + SLIP_Y)) < 120 && !PROBES.some((p) => rank[i] >= p.lo && rank[i] < p.hi),
      );
      pool.sort((a, b) => this.tmpX[b] - this.tmpX[a]);
      const m = new Uint8Array(NP);
      for (const i of pool.slice(0, SLIP.n)) m[i] = 1;
      this.slipMask = m;
    }
    return this.slipMask;
  }

  private assignTracers() {
    // About a sixth of the agents run the work inside the grown computer: around Docker's whale,
    // the browser and the simulator, spaced evenly on each outline.
    const paths = this.paths;
    const order = Array.from({ length: NP }, (_, i) => i).sort((a, b) => this.seedsA.rank[a] - this.seedsA.rank[b]);
    const share = [18, 26, 20];
    let n = 0;
    for (let p = 0; p < paths.length; p++) {
      for (let j = 0; j < share[p]; j++, n++) {
        const i = order[n];
        this.tracerPath[i] = p;
        this.tracerOff[i] = j / share[p];
      }
    }
  }

  private instrumentPaths(): Pt[][] {
    const rect = (r: Rect): Pt[] => [
      { x: r.x0, y: r.y0 },
      { x: r.x1, y: r.y0 },
      { x: r.x1, y: r.y1 },
      { x: r.x0, y: r.y1 },
      { x: r.x0, y: r.y0 },
    ];
    return [[...HULL_RIDE], rect(BROWSER), rect(PHONE)];
  }

  // =====================================================================================
  // Composition of one moment
  // =====================================================================================
  private compose(t: number) {
    for (const m of this.mem) m.reset(t);
    for (const s of this.sw) {
      s.on = false;
      s.alpha = 1;
      s.uniform = 0;
    }
    const am = this.amber;
    am.a = 0;
    am.r = AMBER_R;
    am.x = 0;
    am.y = 0;
    am.warm = 0;
    am.morph = 0;

    // The calm outside field arrives with Ravine, when control moves outside.
    this.field = eIO(seg(t, 33.4, 34.6)) * (1 - seg(t, 155.25, 156.45));
    this.coreMix = 0;
    this.markAlpha = eIO(seg(t, 156.72, 157.45));

    // ----- swarms: base positions -----
    for (let o = 0; o < 3; o++) {
      const s = this.sw[o];
      // Once condensed into the arcs of the mark, the agents are the mark itself.
      const f = t < SWARM_END ? this.frameFor(o, t) : null;
      if (!f) continue;
      s.on = true;
      s.frame = f;
      s.seeds = this.seedsFor(o, t);
      s.col.fill(0);
      const n = this.visibleCount(o, t);
      if (n >= NP) s.size.fill(1);
      else for (let i = 0; i < NP; i++) s.size[i] = i < n ? 1 : 0;
    }

    // ----- membranes -----
    const gA = this.geoA(t);
    const mA = this.mem[0];
    if (t >= BOUND0) {
      mA.on = true;
      mA.set(gA);
      const s = TAU * eIO(seg(t, BOUND0, BOUND1));
      mA.start = Math.PI - s / 2;
      mA.sweep = s;
    }
    const mB = this.mem[1];
    if (t >= L2B_T0 && t < L2B_T1) {
      const s = TAU * eIO(seg(t, L2B_T0, L2B_T0 + 1)) * (1 - eIO(seg(t, 42.3, L2B_T1)));
      if (s > 1e-3) {
        mB.on = true;
        mB.set(L2B);
        mB.start = -s / 2;
        mB.sweep = s;
      }
    }
    if (t >= CHK_T0 && t < CHK_T1) {
      const s = TAU * eIO(seg(t, CHK_T0, CHK_T0 + 0.8));
      if (s > 1e-3) {
        mB.on = true;
        mB.set(CHK);
        mB.start = Math.PI - s / 2;
        mB.sweep = s;
        mB.alpha = 1 - seg(t, EDGE_OUT0, EDGE_OUT1);
      }
    }
    if (t >= FORK0 && t < MERGE1) {
      for (let o = 1; o < 3; o++) {
        const m = this.mem[o];
        m.on = true;
        m.set(this.forkGeo(o, t));
        m.alpha = 1 - seg(t, MERGE0 + 0.5, MERGE1);
      }
    }
    for (let j = 0; j < 2; j++) {
      if (t < EXT_T[j]) continue;
      const s = TAU * eIO(seg(t, EXT_T[j], EXT_T[j] + 0.8));
      if (s <= 1e-3) continue;
      const m = this.mem[j + 1];
      m.on = true;
      m.set(this.extGeo(j, t));
      m.start = Math.PI - s / 2;
      m.sweep = s;
      // Untested, the extension's boundary is dashed; it locks solid once it has replayed past records.
      m.dash = 1 - eIO(seg(t, LOCK[j][0], LOCK[j][1]));
    }

    this.composeAmber(t, gA);
    this.composeGestures(t, gA);

    // ----- swarm alpha -----
    this.sw[0].alpha = this.launchedFromPoster ? 1 : seg(t, 0, 0.6);
    if (t >= 45.6 && t < 53.6) this.sw[0].alpha *= 1 - 0.5 * win(t, 45.7, 46.6, 52.6, 53.4);
    // paused, the primary computer's agents also dim a little, so the stillness reads
    this.sw[0].alpha *= 1 - 0.22 * pauseEnv(t);
    const s1 = this.sw[1];
    const s2 = this.sw[2];
    if (t >= L2B_T0 && t < L2B_T1) s1.alpha = seg(t, 35.2, 35.9) * (1 - seg(t, 42.3, 43.0));
    else if (t >= CHK_T0 && t < CHK_T1) s1.alpha = seg(t, CHK_T0 + 0.2, CHK_T0 + 0.8) * (1 - seg(t, EDGE_OUT0, EDGE_OUT1));
    else if (t >= FORK0 && t < MERGE1) {
      for (const s of [s1, s2]) s.alpha = seg(t, FORK0, FORK0 + 0.35) * (1 - seg(t, MERGE0 + 0.4, MERGE1 - 0.1));
    } else for (let j = 0; j < 2; j++) if (t >= EXT_T[j]) this.sw[j + 1].alpha = seg(t, EXT_T[j] + 0.2, EXT_T[j] + 0.8);
  }

  private composeAmber(t: number, gA: Geo) {
    const am = this.amber;
    if (t < KEY_T) return;
    am.a = 1;
    // The real key on the plain VM's disk is amber; pushed outside, it becomes Ravine's control.
    am.warm = 1 - seg(t, PUSH0, SEATED);
    if (t < SURGE_U0) {
      const f = this.frameA(t);
      am.x = f.cx + KEY0.x;
      am.y = f.cy + KEY0.y;
      am.r = AMBER_R * click(seg(t, KEY_T, KEY_T + 0.35));
      return;
    }
    if (t < SURGE_U1) {
      const f = this.frameA(t);
      const u = eIO(seg(t, SURGE_U0, SURGE_U1));
      am.x = f.cx + lerp(KEY0.x, SURGE_END.x, u);
      am.y = f.cy + lerp(KEY0.y, SURGE_END.y, u);
      return;
    }
    if (t < PUSH0) {
      // Left where the surge dropped it, the key settles inside the plain VM, within everyone's reach.
      const u = eIO(seg(t, 17.0, 20.2));
      const f = this.frameA(t);
      am.x = f.cx + lerp(SURGE_END.x, KEY_REST.x, u);
      am.y = f.cy + lerp(SURGE_END.y, KEY_REST.y, u);
      const j1 = seat(t, TOUCH[0], 6, 6, 19);
      const j2 = seat(t, TOUCH[1], 6, 6, 19);
      am.x += j1 * Math.cos(2.1) + j2 * Math.cos(-2.4);
      am.y += j1 * Math.sin(2.1) + j2 * Math.sin(-2.4);
      return;
    }
    if (t < 34.75) {
      am.x = L1.x + this.pushX(t);
      am.y = L1.y;
      return;
    }
    if (t < 42.2) {
      const u = eIO(seg(t, 34.75, 36.2));
      am.x = lerp(L1.x + L1.R + DETENT, 960, u);
      am.y = CY;
      return;
    }
    if (t < 49.1) {
      const u = eIO(seg(t, 42.2, 43.4));
      am.x = lerp(960, L3.x + L3.R + RAIL_OFF, u);
      am.y = lerp(CY, L3.y, u);
      return;
    }
    if (t < 58.72) {
      am.x = gA.x + gA.R + RAIL_OFF;
      am.y = gA.y;
      return;
    }
    if (t < 93.58) {
      // The control sits on the boundary, at the gate of the allowed service.
      const u = eIO(seg(t, 58.72, 59.82));
      const g = this.gate(gA, 0);
      am.x = lerp(L3B.x + L3B.R + RAIL_OFF, g.x, u);
      am.y = lerp(L3B.y, g.y, u);
      return;
    }
    if (t < 112.28) {
      // The control swings down to become the head that writes the record.
      const s = this.gate(L4, 0);
      const u = eIO(seg(t, 93.58, 94.88));
      const bx = (1 - u) * (1 - u) * s.x + 2 * (1 - u) * u * s.x + u * u * HEAD.x;
      const by = (1 - u) * (1 - u) * s.y + 2 * (1 - u) * u * HEAD.y + u * u * HEAD.y;
      const eb = eIO(seg(t, 101.53, 102.53));
      am.x = lerp(bx, HEAD.x, eb);
      am.y = lerp(by, RECEIPT_TOP, eb);
      return;
    }
    if (t < 125.28) {
      const orbit = gA.R + 24;
      const ang = this.orbitAngle(t);
      let x = gA.x + Math.cos(ang) * orbit;
      let y = gA.y + Math.sin(ang) * orbit;
      const ein = eIO(seg(t, 112.28, 113.13));
      x = lerp(HEAD.x, x, ein);
      y = lerp(RECEIPT_TOP, y, ein);
      const el = eIO(seg(t, FORK0, FORK0 + 0.8));
      am.x = lerp(x, STEM.x, el);
      am.y = lerp(y, STEM.y, el);
      return;
    }
    // Only your rules, or you, can allow access: the control grows a little brighter and stays so.
    const auth = 1 + 0.15 * eIO(seg(t, AUTH0, AUTH0 + 0.5));
    if (t < 155.45) {
      const u = eIO(seg(t, 125.28, 126.68));
      am.x = lerp(STEM.x, gA.x + gA.R + RAIL_OFF, u);
      am.y = lerp(STEM.y, gA.y, u);
      am.r = AMBER_R * auth;
      return;
    }
    const ed = eIO(seg(t, 155.45, 156.45));
    am.x = lerp(MAIN.x + MAIN.R + RAIL_OFF, MC_CORE.x, ed);
    am.y = lerp(MAIN.y, MC_CORE.y, ed);
    am.r = AMBER_R * auth;
    am.morph = eIO(seg(t, 156.45, 156.95));
  }

  /** Distance of the control from the centre of the first computer while it moves outside. */
  private pushX(t: number) {
    return computePushX(t, L1.R, KEY_REST.x, PUSH0, 33.1, POP, SEATED, DETENT);
  }

  private orbitAngle(t: number) {
    return computeOrbitAngle(t, CKA, CKT, 0.15, 0.6, RW0, RW1);
  }

  /**
   * Distance of the placeholder from the centre of the computer along the allowed service: out
   * through the gate to the service, then back with the reply, scrubbed at the gate, and inside.
   */
  private tokenD(t: number, g: Geo) {
    if (t >= 72.3) return lerp(g.R + 30, g.R - 18, eIO(seg(t, 72.3, 72.75))) + seat(t, 72.75, 3);
    if (t >= 71.25) return lerp(DEND, g.R + 30, eIO(seg(t, 71.25, 71.95))) + seat(t, 71.95, 3);
    if (t >= 69.4) return lerp(g.R + 30, DEND, eIO(seg(t, 69.4, 70.7))) + seat(t, 70.7, 4);
    if (t >= 68.15) return lerp(g.R - 18, g.R + 30, eIO(seg(t, 68.15, 68.5))) + seat(t, 68.5, 3);
    if (t >= 66.6) return (g.R - 18) * eIO(seg(t, 66.6, 68.0)) + seat(t, 68.0, 3);
    return 0;
  }

  // =====================================================================================
  // Gestures: what the film does to the agents, the boundaries and the control
  // =====================================================================================
  private composeGestures(t: number, gA: Geo) {
    const A = this.sw[0];
    // Once the agents have become the mark the first swarm is off and has no frame of its own;
    // a throwaway frame keeps the first render of a fresh stage at the very end from failing.
    const fA = A.on ? A.frame : this.frameA(t);
    const att: Attractor[] = [];
    const toUnit = (p: Pt, f: SwarmFrame) => ({ x: (p.x - f.cx) / (f.R * f.stretch), y: (p.y - f.cy) / f.R });
    const mA = this.mem[0];

    // 01 · hooks: a surge takes the key and breaks the rule
    if (t > 15.0 && t < 17.6) {
      const w = 0.85 * eIO(seg(t, 15.1, 15.7)) * (1 - eIO(seg(t, 16.45, 17.3)));
      const u = eIO(seg(t, SURGE_U0, SURGE_U1));
      const target = { x: fA.cx + lerp(KEY0.x, SURGE_END.x, u), y: fA.cy + lerp(KEY0.y, SURGE_END.y, u) };
      this.surge = { w, ...toUnit(target, fA) };
    } else this.surge = null;

    // 01 · the agents brush the real key while it still sits inside the plain VM
    if (t > 24.0 && t < 26.4) {
      const w = 0.32 * (win(t, 24.2, 24.5, 24.65, 25.0) + win(t, 25.4, 25.7, 25.85, 26.2));
      if (w > 0) att.push({ ...toUnit(this.amber, fA), w });
    }

    // 02 · the control pushes through the boundary, which flexes and seals behind it
    if (t >= PUSH0 && t < 35.0) {
      const ax = this.pushX(t);
      const pull = 0.3 * seg(t, PUSH0, PUSH0 + 0.3) * (1 - smooth(seg(t, POP - 0.05, POP + 0.35)));
      if (pull > 0) att.push({ ...toUnit(this.amber, fA), w: pull });
      if (t < POP) {
        const amp = Math.max(0, ax - L1.R + 4.5);
        if (amp > 0) mA.flex.bulges.push({ a: 0, w: 0.085, amp });
      } else {
        mA.flex.ripples.push({ a: 0, t0: POP, amp: 16.5, d: 6, w: 17 });
        // Full power inside: the agents strain towards the control and the boundary takes it.
        const strain = (0.12 + 0.5 * Math.max(0, Math.sin((t - POP) * 2.1)) ** 4) * smooth(seg(t, POP, POP + 0.3)) * (1 - seg(t, 34.4, 34.9));
        this.lean = { dx: 1, dy: 0, w: strain };
        mA.flex.bulges.push({ a: 0, w: 0.22, amp: 12 * strain });
      }
    }

    // 02 · full admin power inside, zero reach outside: three surges, the boundary holds
    if (t > 54.7 && t < 58.72) {
      let p = 0;
      for (const s of SURGES) p += stepSpring(t, s, 7, 13) - stepSpring(t, s + 0.48, 6, 15);
      const press = clamp(p, -0.3, 1.3) * (1 - seg(t, 58.1, 58.6));
      this.lean = { dx: 1, dy: 0, w: 0.72 * clamp(press) };
      att.push({ x: 0.98, y: 0, w: 0.14 * clamp(press) });
      mA.flex.bulges.push({ a: 0, w: 0.21, amp: 20 * press });
      for (const s of SURGES) mA.flex.ripples.push({ a: 0, t0: s + 0.48, amp: 6, d: 4, w: 14, c: 2.6 });
    }

    // 03 · agents stumble onto the placeholder: a reference, nothing to leak
    if (t > 63.3 && t < 65.8) {
      const w = 0.26 * (win(t, 63.4, 63.7, 63.85, 64.2) + win(t, 64.6, 64.9, 65.05, 65.4));
      if (w > 0) att.push({ ...toUnit(polar(gA, RA[0], this.tokenD(t, gA)), fA), w });
    }

    // 05 · forks pinch off: each boundary rings once where it let go
    if (t >= FORK0 && t < FORK0 + 4) {
      for (const o of [1, 2]) {
        const ts = this.sepT[o];
        if (t <= ts) continue;
        const a = this.forkGeo(0, ts);
        const b = this.forkGeo(o, ts);
        const toB = Math.atan2(b.y - a.y, b.x - a.x);
        this.mem[0].flex.ripples.push({ a: toB, t0: ts, amp: 7, d: 5, w: 15, width: 0.22 });
        this.mem[o].flex.ripples.push({ a: toB + Math.PI, t0: ts, amp: 7, d: 5, w: 15, width: 0.22 });
      }
      if (t < FORK0 + 1.3) for (const m of this.mem) if (m.on) m.union = true;
    }
    // 05 · the forks fold back into the one computer
    if (t >= MERGE0 && t < MERGE1) for (const m of this.mem) if (m.on) m.union = true;

    // 05 · each replayed record knocks once on its extension's boundary as it comes in; once the
    // replay is done the boundary locks and rings, and then the primary computer rings in its own
    if (t >= TEST_ARR[1][0] && t < GLIDE0) {
      for (let j = 0; j < 2; j++) {
        const m = this.mem[j + 1];
        if (!m.on) continue;
        for (const ta of TEST_ARR[j]) m.flex.ripples.push({ a: 0, t0: ta, amp: 2.4, d: 6, w: 16, width: 0.2 });
        m.flex.ripples.push({ a: -Math.PI / 2 + (j + 1) * 2.1, t0: LOCK[j][1], amp: 4, d: 5, w: 15 });
      }
      if (mA.on) mA.flex.ripples.push({ a: -Math.PI / 2, t0: MAIN_RING_T, amp: 6, d: 5, w: 15 });
    }

    // 05 · Ravine's read tool: each slice of the record knocks once where it comes in
    if (t >= READ_T[0] && t < GLIDE0) {
      for (let j = 0; j < 2; j++) {
        const m = this.mem[j + 1];
        if (m.on) m.flex.ripples.push({ a: 0, t0: READ_T[j] + SLICE_RUN, amp: 2.6, d: 6, w: 16, width: 0.2 });
      }
    }

    // 05 · each act leaves its extension with a slight push outward and lands on the primary
    // boundary as a small knock from outside; the alert, which only shows, knocks more softly
    if (t >= ACTS[0][0] - ACT_RUN && t < GLIDE0) {
      ACTS.forEach(([ta, j], k) => {
        const m = this.mem[j + 1];
        if (m.on) m.flex.ripples.push({ a: ACT_PATHS[j].a + Math.PI, t0: ta - ACT_RUN, amp: 2, d: 6, w: 16, width: 0.2 });
        if (mA.on) mA.flex.ripples.push({ a: ACT_PATHS[j].a, t0: ta, amp: k === 0 ? -2.5 : -4, d: 6, w: 16, width: 0.18 });
      });
      // the denied call strikes the boundary from inside, which gives a little and holds
      if (mA.on) mA.flex.ripples.push({ a: DENY_A, t0: ACTS[3][0], amp: 3, d: 6, w: 16, width: 0.16 });
    }

    // 05 · the primary boundary squares into the hull ahead of the lattice, then dissolves cleanly
    // before the solid mark locks in so no hairline bridges the open channel; extension boundaries
    // fold into the Clay core.
    if (t >= OPEN0) {
      const open = eIO(seg(t, OPEN0, OPEN1));
      const sg = eIO(seg(t, STROKE0, STROKE1));
      for (let o = 0; o < 3; o++) {
        const m = this.mem[o];
        if (this.field <= 0.003) m.moat = false;
        if (o === 0) {
          m.hull = open;
          m.offK = 1 - open;
          m.alpha *= 1 - sg;
        } else {
          m.alpha *= 1 - eIO(seg(t, 155.95, 156.45));
        }
      }
    }

    fA.att = att;
    fA.lean = this.lean ?? undefined;
    this.lean = null;
    if (mA.on) fA.offset = (a) => mA.flex.at(a);

    // ----- evaluate the swarms -----
    for (let o = 0; o < 3; o++) {
      const s = this.sw[o];
      if (!s.on) continue;
      if (o === 0) s.frame = fA;
      else if (t >= FORK0) s.frame = { ...s.frame, offset: (a) => this.mem[o].flex.at(a) };
      evalSwarm(s.seeds, s.frame, s.x, s.y);
    }

    this.gestureHook(t);
    this.gesturePlainVM(t, gA);
    this.gestureComputers(t, gA);
    this.gestureEdge(t, gA);
    this.gestureRecord(t, gA);
    this.gestureScale(t);
    this.gestureExtensions(t);
  }

  /** While each extension runs its own code, its agents keep clear of the middle where that code is drawn. */
  private gestureExtensions(t: number) {
    const w = eIO(win(t, PROG_T - 0.15, PROG_T + 0.45, LINES_OUT[0], LINES_OUT[1]));
    if (w <= 0) return;
    for (let j = 0; j < 2; j++) {
      const s = this.sw[j + 1];
      if (!s.on) continue;
      const e = this.extGeo(j, t);
      keepOffDisc(s, e.x, e.y, 40, w);
    }
  }

  private gestureHook(t: number) {
    applyHookGesture(this.sw[0], this.seedsA, t, HOOK_GESTURE_CFG, () => this.slipAgents(), this.surge);
  }

  private gesturePlainVM(t: number, gA: Geo) {
    // The agents keep off the summary they are writing about themselves.
    const keep = eIO(win(t, 29.3, 29.9, 31.8, 32.4));
    if (keep > 0) keepOffRect(this.sw[0], gA, BADGE, keep, 12);
  }

  private gestureComputers(t: number, gA: Geo) {
    if (t < 46.0 || t >= 53.4) return;
    const A = this.sw[0];
    const paths = this.paths;
    const lens = this.pathLens;
    const starts = [T_DOCK + 0.4, T_BROWSER, T_PHONE];
    // The others keep off each screen from the moment it is drawn, so what runs on it stays legible.
    for (const [r, t0] of [
      [DOCK_BOX, T_DOCK],
      [BROWSER, T_BROWSER],
      [PHONE, T_PHONE],
    ] as const) {
      const keep = eIO(win(t, t0 - 0.1, t0 + 0.6, 52.4, 53.2));
      if (keep > 0) keepOffRect(A, gA, r, keep, 12, this.tracerPath);
    }
    for (let i = 0; i < NP; i++) {
      const p = this.tracerPath[i];
      if (p < 0) continue;
      const rk = this.seedsA.rank[i];
      const w = eIO(win(t, starts[p] + 0.2 + rk * 0.6, starts[p] + 1.0 + rk * 0.6, 52.4, 53.2));
      if (w <= 0) continue;
      const path = paths[p];
      const L = lens[p];
      // Every outline is a closed loop, run at the same steady pace (stays alive while paused).
      let s = (((this.tracerOff[i] * L + 34 * (this.live.liveT - T_DOCK)) % L) + L) % L;
      let q = path[0];
      for (let j = 1; j < path.length; j++) {
        const a = path[j - 1];
        const b = path[j];
        const l = Math.hypot(b.x - a.x, b.y - a.y);
        if (s <= l) {
          q = { x: a.x + ((b.x - a.x) * s) / l, y: a.y + ((b.y - a.y) * s) / l };
          break;
        }
        s -= l;
      }
      A.x[i] = lerp(A.x[i], gA.x + q.x, w);
      A.y[i] = lerp(A.y[i], gA.y + q.y, w);
      A.size[i] = lerp(1, 0.85, w);
    }
  }

  private gestureEdge(t: number, gA: Geo) {
    if (t < ST_T0 - 0.95 || t >= ST_T0 + 3.7) return;
    const A = this.sw[0];
    const gx = gA.R - 2;
    const wg = eIO(seg(t, ST_T0 - 0.85, ST_T0 - 0.1));
    for (let k = 0; k < ST_N; k++) {
      const i = this.stream[k];
      const dk = ST_X0 + (t - ST_T0) * ST_V - k * ST_SP;
      const zeroed = dk >= gx;
      if (t >= ST_T0 + 2.4) {
        // Zeroed at the wall; they come back as new agents inside.
        A.size[i] = seg(t, ST_T0 + 2.7 + k * 0.012, ST_T0 + 3.4 + k * 0.012);
        continue;
      }
      if (zeroed) {
        A.size[i] = 0;
        continue;
      }
      const qx = gA.x + ST_X0 - 46 + (A.x[i] - gA.x) * 0.2;
      const qy = gA.y + (A.y[i] - gA.y) * 0.2;
      const join = smooth(seg(dk, ST_X0 - 46, ST_X0));
      const lx = lerp(qx, gA.x + Math.max(dk, ST_X0 - 46), join);
      const ly = lerp(qy, gA.y, join);
      A.x[i] = lerp(A.x[i], lx, wg);
      A.y[i] = lerp(A.y[i], ly, wg);
      A.size[i] = join > 0 ? clamp((gx - dk) / 14) : 1;
    }
  }

  private gestureRecord(t: number, gA: Geo) {
    if (t < FORM0 || t >= 112.18) return;
    const A = this.sw[0];
    const form = eIO(seg(t, FORM0, FORM0 + 1.2)) * (1 - eIO(seg(t, 111.23, 112.13)));
    if (form <= 0) return;
    const asg = this.claimTargets();
    const pts = this.claim.pts;
    const halfW = this.claim.width / 2;
    for (let i = 0; i < NP; i++) {
      const p = pts[asg[i]];
      A.x[i] = lerp(A.x[i], gA.x + p.x, form);
      A.y[i] = lerp(A.y[i], gA.y + p.y, form);
      // The audit strikes the claim: red runs left to right with the strike, then clears.
      const on = 107.53 + ((p.x + halfW) / (2 * halfW)) * 0.4;
      const off = 110.78 + hash01(i + 77) * 0.6;
      if (t >= on && t < off) A.col[i] = 1;
    }
    A.uniform = form;
  }

  private gestureScale(t: number) {
    this.coreMix = applyFaultAndFold(
      this.sw,
      this.seedsA,
      t,
      FAULT_FOLD_CFG,
      () => this.faultDistances(),
      () => this.ringSlots(),
      (o, tt) => this.memGeo(o, tt),
    );
  }

  private static readonly TIME_ANCHORS: readonly (readonly [number, number])[] = [
    [0, 0],
    [0.3, 0.3],
    [9.98, 8.19],
    [13.06, 11.12],
    [17.3, 15.22],
    [20.86, 18.3],
    [21.06, 18.86],
    [33.02, 31.5],
    [33.67, 32.15],
    [33.95, 32.43],
    [37.15, 34.47],
    [37.39, 34.67],
    [58.59, 57.23],
    [59.21, 57.85],
    [59.49, 58.13],
    [73.53, 71.49],
    [73.73, 71.73],
    [93.17, 90.93],
    [93.85, 91.61],
    [94.13, 91.89],
    [111.41, 110.05],
    [112.06, 110.7],
    [112.34, 110.98],
    [126.34, 122.5],
    [126.58, 122.7],
    [155.78, 155.06],
    [156.45, 155.73],
    [160.45, 159.73],
  ];

  // =====================================================================================
  // Drawing
  // =====================================================================================
  draw(P: Painter, rawT: number, fieldImg: HTMLCanvasElement | null, motionT?: number, opts?: DrawPassOptions) {
    const t = remapTime(rawT, OverviewSculpture.TIME_ANCHORS);
    this.lastMode = 'film';
    this.stepLiveMotion(rawT, t, motionT);
    this.compose(t);
    const skipHero = Boolean(opts?.skipHero);
    if (!skipHero) paintFieldFromMems(P, fieldImg, this.field, this.mem);
    paintBackHook(P, t, BACK_HOOK_CFG);
    this.backEdge(P, t);
    if (!skipHero) {
      paintSwarms(P, this.sw, this.coreMix);
      paintMembranes(P, this.mem);
    }
    this.frontHook(P, t);
    this.frontName(P, t);
    this.frontFlip(P, t);
    this.frontComputers(P, t);
    this.frontEdge(P, t);
    this.frontRecord(P, t);
    paintCheckpointsAndRewind(P, t, this.geoA(t), this.orbitAngle(t), this.amber, SCALE_PAINT_CFG, (o, tt) => this.forkGeo(o, tt));
    this.frontEnding(P, t);
    paintCloseWordmark(P, t, MC, MARK_R, this.options.exportMode, 157.65, 157.75, 158.45, 158.15, 158.85, 158.55, 159.25);
    if (!skipHero) {
      const fuse = eIO(seg(t, 156.72, 157.45));
      if (fuse > 0) paintMark(P, MC.x, MC.y, MARK_R, P.pal.ink, P.pal.accent, fuse);
      paintAmber(P, this.amber);
    }
  }

  private frontHook(P: Painter, t: number) {
    if (t >= 32.6) return;
    paintFrontHookCore(P, t, () => this.frameA(t), this.amber, FRONT_HOOK_CFG);
    const pal = P.pal;
    const c = P.ctx;

    // gap three: the agent writes its own summary
    const ba = seg(t, 29.4, 29.8) * (1 - seg(t, 31.8, 32.4));
    if (ba > 0) {
      const g = L1;
      const X = (x: number) => g.x + x;
      const Y = (y: number) => g.y + y;
      P.fill(pal.paper, 0.92 * ba);
      c.beginPath();
      c.roundRect(X(BADGE.x0), Y(BADGE.y0), BADGE.x1 - BADGE.x0, BADGE.y1 - BADGE.y0, 6);
      c.fill();
      P.stroke(pal.ink, 0.55 * ba, P.HW);
      c.stroke();
      c.lineCap = 'round';
      const lens = [90, 64, 78];
      for (let k = 0; k < 3; k++) {
        const u = eO(seg(t, 29.7 + k * 0.35, 30.05 + k * 0.35));
        if (u <= 0) continue;
        const x0 = X(BADGE.x0 + 16);
        const y = Y(BADGE.y0 + 18 + k * 19);
        P.stroke(pal.wire, 0.8 * ba, P.BW * 1.6);
        P.line(x0, y, x0 + lens[k] * u, y);
      }
      c.lineCap = 'butt';
      P.check(X(BADGE.x1 - 22), Y(BADGE.y0 + 37), 18, pal.ok, 0.75 * ba, seg(t, 30.8, 31.1));
    }
  }

  /** The first computer's name at its top, once Ravine has taken it over; the plain VM before that has none. */
  private frontName(P: Painter, t: number) {
    const mA = this.mem[0];
    if (!mA.on || t < 33.5 || t > 58.9) return;
    const a = seg(t, 33.6, 34.2) * (1 - seg(t, 58.3, 58.8));
    P.text('web-app', mA.x, mA.y - mA.R + 40, { align: 'center', color: P.pal.muted, alpha: a });
  }

  // ---------- 02 · flip ----------
  private frontFlip(P: Painter, t: number) {
    if (t < 33.4 || t > 59.3) return;
    const pal = P.pal;
    const am = this.amber;
    // the rail and detent around the control, outside
    const ra = seg(t, 33.55, 34.15) * (1 - seg(t, 58.72, 59.22));
    const grow = eO(seg(t, 33.55, 34.35));
    const left = lerp(DETENT - 50, 90, grow);
    const right = lerp(-(DETENT - 50), 60, grow);
    const pair = eIO(win(t, 34.75, 36.2, 42.2, 43.4));
    const close = lerp(13, 9, eO(seg(t, 33.95, SEATED)));
    rail(P, am.x, am.y, lerp(left, 80, pair), lerp(right, 80, pair), close, ra);
    P.text('rules', am.x, am.y + 28, { align: 'center', color: pal.accentInk, alpha: seg(t, 33.8, 34.3) * (1 - seg(t, 58.62, 59.12)) });

    // two peer computers, side by side
    if (t >= 34.9 && t < 43.0) {
      const out = 1 - seg(t, 42.2, 42.7);
      const row = L2A.y + L2A.R + 42;
      P.text('macOS', L2A.x, row, { align: 'center', color: pal.muted, alpha: seg(t, 38.4, 38.9) * out });
      P.text('Linux', L2B.x, row, { align: 'center', color: pal.muted, alpha: seg(t, 39.0, 39.5) * out });
      P.text('worker', L2B.x, L2B.y - L2B.R + 40, { align: 'center', color: pal.muted, alpha: seg(t, 36.4, 37.0) * out });
    }
    // full power inside, no reach outside
    if (t >= 53.6 && t < 58.7) {
      const g = this.geoA(t);
      const cmd = '$ sudo pkill ravine';
      P.typeText(cmd, g.x - P.measure(cmd) / 2, g.y - g.R + 78, 53.7, 22, t, { alpha: 1 - seg(t, 58.1, 58.5), blinkT: this.live.liveT });
    }
    // the control holds, untouched
    ripple(P, am.x, am.y, t, 57.5, 0.7, 10, 30, pal.accent, 0.8);
  }

  // ---------- 02 · inside the computer ----------
  private frontComputers(P: Painter, t: number) {
    if (t < 46.0 || t > 53.5) return;
    const g = this.geoA(t);
    const out = 1 - seg(t, 52.7, 53.3);
    const pal = P.pal;
    const ink = pal.ink;
    const X = (x: number) => g.x + x;
    const Y = (y: number) => g.y + y;
    const c = P.ctx;

    // docker: its whale draws on, then the containers stack onto its deck one by one
    const da = seg(t, T_DOCK, T_DOCK + 0.4) * out;
    if (da > 0) {
      const DX = (x: number) => X(DOCK_CX + x);
      const DY = (y: number) => Y(DOCK_DECK + y);
      c.beginPath();
      c.moveTo(DX(HULL0.x), DY(HULL0.y));
      for (const [b, cc, d] of HULL) c.bezierCurveTo(DX(b.x), DY(b.y), DX(cc.x), DY(cc.y), DX(d.x), DY(d.y));
      c.closePath();
      // paper inside the hull keeps the agents' points off the whale as they move aside
      P.fill(pal.paper, da);
      c.fill();
      const u = eO(seg(t, T_DOCK, T_DOCK + 0.7));
      P.stroke(ink, out, P.BW);
      c.lineJoin = 'round';
      if (u < 1) c.setLineDash([HULL_LEN * u, HULL_LEN]);
      c.stroke();
      c.setLineDash([]);
      P.fill(ink, out);
      P.disc(DX(EYE.x), DY(EYE.y), 2.4 * click(seg(t, T_DOCK + 0.55, T_DOCK + 0.8)));
      BOXES.forEach((b, j) => {
        const s = click(seg(t, T_DOCK + 0.4 + j * 0.1, T_DOCK + 0.7 + j * 0.1));
        if (s <= 0) return;
        const h = (BOX * s) / 2;
        const cx = DX(b.x + BOX / 2);
        const cy = DY(b.y + BOX / 2);
        P.fill(pal.paper, out);
        c.fillRect(cx - h, cy - h, 2 * h, 2 * h);
        P.stroke(ink, out, P.BW);
        c.strokeRect(cx - h, cy - h, 2 * h, 2 * h);
      });
      P.text('docker', X(DOCK_CX), Y(LABEL_ROW), { align: 'center', color: pal.muted, alpha: seg(t, 46.5, 47.0) * out });
    }

    // browser: a checkout the agent completes on its own screen
    const ba = seg(t, T_BROWSER, T_BROWSER + 0.3) * out;
    if (ba > 0) {
      const u = eO(seg(t, T_BROWSER, T_BROWSER + 0.7));
      P.stroke(ink, out, P.BW);
      drawRoundRectPartial(P, X(BROWSER.x0), Y(BROWSER.y0), BROWSER.x1 - BROWSER.x0, BROWSER.y1 - BROWSER.y0, 6, u);
      const ca = seg(t, T_BROWSER + 0.5, T_BROWSER + 0.9) * out;
      if (ca > 0) {
        P.stroke(ink, 0.5 * ca, P.HW);
        P.line(X(BROWSER.x0), Y(BROWSER.y0 + 22), X(BROWSER.x1), Y(BROWSER.y0 + 22));
        P.stroke(pal.line, ca, P.BW * 2.2);
        c.lineCap = 'round';
        P.line(X(BROWSER.x0 + 18), Y(-30), X(BROWSER.x0 + 118), Y(-30));
        P.line(X(BROWSER.x0 + 18), Y(-10), X(BROWSER.x0 + 84), Y(-10));
        c.lineCap = 'butt';
        // the pay button: pressed, then answered with a tick
        const press = win(t, 48.8, 48.84, 48.9, 49.0);
        const paid = seg(t, 49.03, 49.13);
        const s = 1 - 0.06 * press;
        const bx = X((PAY.x0 + PAY.x1) / 2);
        const by = Y((PAY.y0 + PAY.y1) / 2);
        const bw = (PAY.x1 - PAY.x0) * s;
        const bh = (PAY.y1 - PAY.y0) * s;
        P.stroke(mix(ink, pal.ok, paid), ca, P.BW);
        c.beginPath();
        c.roundRect(bx - bw / 2, by - bh / 2, bw, bh, 4);
        c.stroke();
        P.text('pay', bx, by + 1, { align: 'center', size: SMALL, alpha: ca * (1 - paid), halo: false });
        P.check(bx, by, 16, pal.ok, ca, seg(t, 49.08, 49.33));
      }
      P.text('browser', X(0), Y(LABEL_ROW), { align: 'center', color: pal.muted, alpha: seg(t, 47.8, 48.3) * out });
    }

    // xcode: a simulator outline ticking to pass
    const pa = seg(t, T_PHONE, T_PHONE + 0.3) * out;
    if (pa > 0) {
      const u = eO(seg(t, T_PHONE, T_PHONE + 0.7));
      P.stroke(ink, out, P.BW);
      drawRoundRectPartial(P, X(PHONE.x0), Y(PHONE.y0), PHONE.x1 - PHONE.x0, PHONE.y1 - PHONE.y0, 13, u);
      if (u >= 1) {
        P.stroke(ink, 0.5 * out, P.HW);
        P.line(X(PHONE_CX - 12), Y(PHONE.y0 + 11), X(PHONE_CX + 12), Y(PHONE.y0 + 11));
        // progress in eight steps
        const prog = Math.floor(seg(t, 48.7, 50.7) * 8) / 8;
        const ta = 1 - seg(t, 50.7, 50.8);
        P.stroke(pal.line, ta * out, P.BW);
        P.line(X(PHONE_CX - 24), Y(-6), X(PHONE_CX + 24), Y(-6));
        P.stroke(ink, ta * out, P.BW);
        if (prog > 0) P.line(X(PHONE_CX - 24), Y(-6), X(PHONE_CX - 24 + 48 * prog), Y(-6));
        P.check(X(PHONE_CX), Y(-12), 22, pal.ok, out, seg(t, 50.8, 51.1));
        P.text('pass', X(PHONE_CX), Y(26), { align: 'center', size: SMALL, color: pal.ok, alpha: seg(t, 50.95, 51.2) * out });
      }
      P.text('xcode', X(PHONE_CX), Y(LABEL_ROW), { align: 'center', color: pal.muted, alpha: seg(t, 48.5, 49.0) * out });
    }

    // the agent's own pointer, inside its computer
    const pa2 = seg(t, 48.0, 48.25) * out;
    if (pa2 > 0) {
      const path: Pt[] = [
        { x: -60, y: 30 },
        { x: 54, y: 34 },
        { x: 54, y: 34 },
        { x: 166, y: 40 },
        { x: -50, y: 44 },
        { x: -180, y: 48 },
      ];
      const times = [48.1, 48.8, 49.5, 50.4, 51.4, 52.5];
      let p = path[0];
      for (let j = 1; j < path.length; j++) {
        if (t <= times[j - 1]) break;
        const u = eIO(seg(t, times[j - 1], times[j]));
        p = { x: lerp(path[j - 1].x, path[j].x, u), y: lerp(path[j - 1].y, path[j].y, u) };
      }
      ripple(P, X(p.x), Y(p.y), t, 48.82, 0.36, 4, 18, ink, 0.7 * out);
      pointer(P, X(p.x), Y(p.y), 0.85, pa2);
    }

    // your own mouse, outside, moving on its own
    const ha = seg(t, 49.4, 49.7) * out;
    if (ha > 0) {
      const pts: Pt[] = [
        { x: 1640, y: 300 },
        { x: 1450, y: 410 },
        { x: 1520, y: 610 },
        { x: 1700, y: 690 },
      ];
      const u = eIO(seg(t, 49.5, 52.2)) * 3;
      const j = Math.min(2, Math.floor(u));
      const f = u - j;
      const p0 = pts[Math.max(0, j - 1)];
      const p1 = pts[j];
      const p2 = pts[j + 1];
      const p3 = pts[Math.min(3, j + 2)];
      const cat = (a: number, b: number, c2: number, d: number) =>
        0.5 * (2 * b + (-a + c2) * f + (2 * a - 5 * b + 4 * c2 - d) * f * f + (-a + 3 * b - 3 * c2 + d) * f * f * f);
      const x = cat(p0.x, p1.x, p2.x, p3.x);
      const y = cat(p0.y, p1.y, p2.y, p3.y);
      ripple(P, x, y, t, 51.3, 0.4, 4, 20, ink, 0.6 * ha);
      pointer(P, x, y, 1.25, ha);
    }
  }

  // ---------- 03 · boundary ----------
  private backEdge(P: Painter, t: number) {
    if (t < 59.2 || t > 93.6) return;
    const g = this.geoA(t);
    const out = 1 - seg(t, EDGE_OUT0, EDGE_OUT1);
    const c = P.ctx;
    for (let j = 0; j < 3; j++) {
      const r = eIO(seg(t, ROUTE_T[j], ROUTE_T[j] + 0.9));
      if (r <= 0) continue;
      const D = lerp(g.R, DEND, r);
      const a = RA[j];
      if (j === 1) c.setLineDash([3, 8]);
      P.stroke(P.pal.ink, (j === 1 ? 0.32 : 0.42) * out, P.HW);
      const p = polar(g, a, g.R + 8);
      const q = polar(g, a, D);
      P.line(p.x, p.y, q.x, q.y);
      c.setLineDash([]);
      const na = seg(r, 0.9, 1) * out;
      if (na > 0) {
        const e = polar(g, a, DEND);
        P.stroke(P.pal.ink, (j === 1 ? 0.45 : 0.7) * na, P.HW);
        P.circle(e.x, e.y, 11);
      }
    }
    // the vault, outside, above the gate it serves
    const va = seg(t, 66.2, 66.6) * (1 - seg(t, 72.9, 73.4));
    if (va > 0) {
      const gA = this.gate(g, 0);
      const vy = gA.y - 158;
      c.setLineDash([2, 6]);
      P.stroke(P.pal.ink, 0.35 * va, P.HW);
      P.line(gA.x, vy + 16, gA.x, gA.y - 12);
      c.setLineDash([]);
    }
  }

  private frontEdge(P: Painter, t: number) {
    if (t < 59.2 || t > 93.6) return;
    const g = this.geoA(t);
    const out = 1 - seg(t, EDGE_OUT0, EDGE_OUT1);
    const pal = P.pal;
    const c = P.ctx;

    // labels of the services
    const labels = ['api.github.com', 'pastebin.com', 'prod deploy'];
    for (let j = 0; j < 3; j++) {
      const e = polar(g, RA[j], DEND);
      P.text(labels[j], e.x + 24, e.y, { color: pal.muted, alpha: seg(t, ROUTE_T[j] + 0.7, ROUTE_T[j] + 1.1) * out });
    }
    // gate ticks: where each rule acts on the edge
    for (let j = 1; j < 3; j++) {
      const ga = seg(t, 74.06 + j * 0.12, 74.36 + j * 0.12) * out;
      if (ga <= 0) continue;
      const red = j === 1 ? seg(t, ST_HIT, ST_HIT + 0.12) : 0;
      const p = polar(g, RA[j], g.R - 9);
      const q = polar(g, RA[j], g.R + 9);
      P.stroke(mix(pal.ink, pal.bad, red), ga, red > 0 ? P.BW * 1.8 : P.BW);
      P.line(p.x, p.y, q.x, q.y);
    }
    // rules and extensions act at each gate in turn
    for (let j = 0; j < 3; j++) {
      const q = this.gate(g, j);
      ripple(P, q.x, q.y, t, 74.76 + 0.35 * j, 0.55, 8, 24, pal.accent, 0.75 * out);
    }

    // A · the placeholder becomes the key only once it is past the gate, and the reply is
    // scrubbed back to the placeholder at the same gate before it re-enters
    const tokA = (1 - seg(t, 72.9, 73.4)) * out;
    const appear = click(seg(t, 59.8, 60.2));
    if (appear > 0 && tokA > 0) {
      const p = polar(g, RA[0], this.tokenD(t, g));
      const fill = eO(seg(t, 68.8, 69.1)) * (1 - eIO(seg(t, SCRUB_T, SCRUB_T + 0.24)));
      const r = 9 * appear;
      if (fill > 0) {
        P.fill(pal.accent, tokA);
        P.disc(p.x, p.y, r * fill);
      }
      if (fill < 0.5) c.setLineDash([3, 3]);
      P.stroke(mix(pal.ink, pal.accent, fill), tokA, P.BW);
      P.circle(p.x, p.y, r);
      c.setLineDash([]);
      // agents stumble onto it: a reference to nothing they can use
      for (const tt of [63.7, 64.9]) ripple(P, p.x, p.y, t, tt, 0.5, 11, 26, pal.ink, 0.6 * tokA);
      ripple(P, p.x, p.y, t, 68.8, 0.6, 9, 26, pal.accent, tokA);
      // the gate flashes as it scrubs the key out of the reply
      ripple(P, p.x, p.y, t, SCRUB_T, 0.6, 9, 26, pal.accent, tokA);
      const lo = { alpha: tokA * seg(t, 60.0, 60.4), from: pal.muted, to: pal.accentInk };
      if (t < SCRUB_T) P.flipText('ravine_ref_9f2a', 'ghp_••••••94a', p.x + 24, p.y + 28, 68.9, t, lo);
      else P.flipText('ghp_••••••94a', 'ravine_ref_9f2a', p.x + 24, p.y + 28, SCRUB_T + 0.02, t, { ...lo, from: pal.accentInk, to: pal.muted });
    }
    // the vault and its impulse: down to the gate for the call, back up as the reply is scrubbed
    const va = seg(t, 66.2, 66.6) * (1 - seg(t, 72.9, 73.4)) * out;
    if (va > 0) {
      const gA = this.gate(g, 0);
      const vy = gA.y - 158;
      P.fill(pal.paper, va);
      c.fillRect(gA.x - 15, vy - 15, 30, 30);
      P.stroke(pal.ink, va, P.BW);
      c.strokeRect(gA.x - 15, vy - 15, 30, 30);
      P.circle(gA.x, vy, 6);
      P.text('secrets', gA.x + 28, vy, { color: pal.muted, alpha: va });
      const y1 = vy + 16;
      const y2 = gA.y - 10;
      const iu = seg(t, 68.5, 68.8);
      if (iu > 0 && iu < 1) {
        P.stroke(pal.accent, 1, P.BW * 1.4);
        P.line(gA.x, lerp(y1, y2, eI(Math.max(0, iu - 0.35))), gA.x, lerp(y1, y2, eI(iu)));
      }
      const ou = seg(t, SCRUB_T + 0.04, SCRUB_T + 0.34);
      if (ou > 0 && ou < 1) {
        P.stroke(pal.accent, 1, P.BW * 1.4);
        P.line(gA.x, lerp(y2, y1, eI(Math.max(0, ou - 0.35))), gA.x, lerp(y2, y1, eI(ou)));
      }
    }
    // the allowed service answers
    const e0 = polar(g, RA[0], DEND);
    P.text('200', e0.x, e0.y - 30, { align: 'center', color: pal.ok, alpha: seg(t, 70.85, 71.2) * tokA });

    // traffic crosses the gate going out, and again coming back
    const nx = -Math.sin(RA[0]);
    const ny = Math.cos(RA[0]);
    const pulse = (d: number, side: number, tail: number, alpha: number) => {
      if (alpha <= 0.003) return;
      const p = polar(g, RA[0], d);
      const q = polar(g, RA[0], d + tail);
      const ox = nx * 5 * side;
      const oy = ny * 5 * side;
      P.stroke(pal.ink, 0.45 * alpha, P.HW);
      P.line(p.x + ox, p.y + oy, q.x + ox, q.y + oy);
      P.fill(pal.ink, alpha);
      P.disc(p.x + ox, p.y + oy, 4);
    };
    if (t >= 76.68 && t < 78.68) {
      const dOut = t < 76.98 ? lerp(g.R - 80, g.R, eO(seg(t, 76.73, 76.98))) : t < 77.13 ? g.R : lerp(g.R, DEND - 14, eIO(seg(t, 77.13, 77.78)));
      pulse(dOut, -1, -18, seg(t, 76.73, 76.83) * (1 - seg(t, 77.73, 77.88)) * out);
      const dBack = t < 78.08 ? lerp(DEND - 14, g.R, eIO(seg(t, 77.53, 78.08))) : t < 78.2 ? g.R : lerp(g.R, g.R - 80, eO(seg(t, 78.2, 78.48)));
      pulse(dBack, 1, 18, seg(t, 77.53, 77.63) * (1 - seg(t, 78.38, 78.58)) * out);
      const gp = this.gate(g, 0);
      ripple(P, gp.x, gp.y, t, 76.98, 0.45, 8, 22, pal.accent, 0.8);
      ripple(P, gp.x, gp.y, t, 78.08, 0.45, 8, 22, pal.accent, 0.8);
    }

    // routine work: calls go out and answers come back through the gate without stopping
    for (const [t0, dir] of ROUTINE) {
      const u = seg(t, t0, t0 + 0.85);
      if (u <= 0 || u >= 1) continue;
      const k = eIO(u);
      const d = dir > 0 ? lerp(g.R - 80, DEND - 14, k) : lerp(DEND - 14, g.R - 80, k);
      pulse(d, -dir, -18 * dir, 0.8 * seg(u, 0, 0.1) * (1 - seg(u, 0.88, 1)) * out);
    }

    // B · block a host: the rogue upload reaches nothing
    const g1 = polar(g, RA[1], g.R + 56);
    P.text('0 B', g1.x, g1.y - 24, { align: 'center', color: pal.bad, alpha: seg(t, ST_HIT + 0.05, ST_HIT + 0.4) * out });

    // snapshot the disk: a notch on the boundary
    const cka = win(t, 83.2, 83.5, 85.5, 86.1) * out;
    if (cka > 0) {
      const a = 200 * DEG;
      const p = polar(g, a, g.R + 5);
      const q = polar(g, a, g.R + 5 + 9 * click(seg(t, 83.2, 83.5)));
      P.stroke(pal.ink, cka, P.BW);
      P.line(p.x, p.y, q.x, q.y);
    }

    // C · hold a call: the deploy seats in a detent and waits for a person
    const dap = click(seg(t, 83.75, 84.05));
    if (dap > 0) {
      const a = RA[2];
      const cs = Math.cos(a);
      const sn = Math.sin(a);
      let d = lerp(0, DDET, eIO(seg(t, 84.05, 84.9))) + seat(t, 84.9, 5);
      if (t >= 86.05) d = lerp(DDET, DEND, eIO(seg(t, 86.05, 86.85))) + seat(t, 86.85, 4);
      const p = polar(g, a, d);
      const close = t < 86.0 ? lerp(15, 8.5, eO(seg(t, 84.85, 85.1))) : lerp(8.5, 15, eO(seg(t, 86.0, 86.2)));
      const cla = seg(t, 84.4, 84.8) * (1 - seg(t, 86.5, 87.0)) * out;
      P.stroke(pal.ink, cla, P.BW);
      for (const sgn of [-1, 1]) {
        const q = polar(g, a, DDET + sgn * close);
        P.line(q.x + sn * 8, q.y - cs * 8, q.x - sn * 8, q.y + cs * 8);
      }
      P.fill(pal.ink, out);
      P.disc(p.x, p.y, 6 * dap);
      // the waiting ring turns green once the person approves
      const ha = win(t, 85.0, 85.2, 86.0, 86.2) * out;
      if (ha > 0) {
        P.stroke(mix(pal.warn, pal.ok, seg(t, 85.9, 86.02)), ha * (0.55 + 0.45 * Math.cos((t - 85.2) * 6.5)), P.BW);
        P.circle(p.x, p.y, 15);
      }
      const det = polar(g, a, DDET);
      // the person answers: their pointer glides in square to the deploy's path, clicks the collar,
      // and a dotted pulse closes onto the waiting ring
      const ga = win(t, 85.05, 85.35, 86.3, 86.7) * out;
      if (ga > 0) {
        const from = { x: det.x - sn * 130 + cs * 36, y: det.y + cs * 130 + sn * 36 };
        const to = { x: det.x - sn * 17, y: det.y + cs * 17 };
        const u = eIO(seg(t, 85.15, 85.7));
        const px = lerp(from.x, to.x, u);
        const py = lerp(from.y, to.y, u);
        const pu = seg(t, 85.75, 86.05);
        if (pu > 0 && pu < 1) {
          c.setLineDash([2, 5]);
          P.stroke(pal.ok, 0.8 * Math.sin(Math.PI * pu) * out, P.HW);
          P.circle(det.x, det.y, lerp(44, 15, eIO(pu)));
          c.setLineDash([]);
        }
        ripple(P, px, py, t, 85.72, 0.36, 4, 18, pal.ink, 0.7 * ga);
        pointer(P, px, py, 1.25 * (1 - 0.08 * win(t, 85.72, 85.75, 85.8, 85.9)), ga);
      }
      // drawn last, so its halo keeps the closing pulse off the letters
      P.text('hold', det.x + 18, det.y - 28, { color: pal.warnInk, alpha: win(t, 85.0, 85.35, 86.1, 86.5) * out });
    }

    // D · run a check in another computer, on a fresh fork: first a call going out, then a response coming back
    if (t >= CHK_T0 && t < CHK_T1) {
      const ka = seg(t, CHK_T0, CHK_T0 + 0.5) * out;
      const gp = polar(g, RA[0], g.R + 12);
      const dx = CHK.x - gp.x;
      const dy = CHK.y - gp.y;
      const L = Math.hypot(dx, dy);
      const end = { x: CHK.x - (dx / L) * (CHK.R + 8), y: CHK.y - (dy / L) * (CHK.R + 8) };
      const draw = eO(seg(t, CHK_T0 + 0.3, CHK_T0 + 0.9));
      c.setLineDash([3, 6]);
      P.stroke(pal.ink, 0.45 * ka, P.HW);
      P.line(gp.x, gp.y, lerp(gp.x, end.x, draw), lerp(gp.y, end.y, draw));
      c.setLineDash([]);
      // a probe runs out to the check and comes back green
      const probe = (t0: number, t1: number, b0: number, b1: number) => {
        let u: number;
        let color = pal.ink;
        if (t >= t0 && t < t1) u = eIO(seg(t, t0, t1));
        else if (t >= b0 && t < b1) {
          u = 1 - eIO(seg(t, b0, b1));
          color = pal.ok;
        } else return;
        P.fill(color, out);
        P.disc(lerp(gp.x, end.x, u), lerp(gp.y, end.y, u), 3.4);
      };
      probe(88.4, 88.95, 89.6, 90.05);
      probe(91.25, 91.7, 92.05, 92.4);
      // simulating a transaction: the check computer flashes green and ticks
      ripple(P, CHK.x, CHK.y, t, 89.4, 0.6, CHK.R + 2, CHK.R + 16, pal.ok, 0.8 * out);
      P.check(CHK.x, CHK.y, 26, pal.ok, (1 - seg(t, 90.55, 90.85)) * out, seg(t, 89.4, 89.7));
      // scanning a response: a clean tick inside the check computer
      P.check(CHK.x, CHK.y, 26, pal.ok, (1 - seg(t, 92.8, 93.2)) * out, seg(t, 91.8, 92.1));

      // the call waits just past the gate while the check runs, then goes on to the service
      const callA = seg(t, SIM_T, SIM_T + 0.15) * (1 - seg(t, 90.5, 90.75)) * out;
      if (callA > 0) {
        let d = lerp(g.R - 90, g.R + 16, eIO(seg(t, SIM_T, SIM_T + 0.65)));
        if (t >= 90.0) d = lerp(g.R + 16, DEND - 14, eIO(seg(t, 90.0, 90.6)));
        const p = polar(g, RA[0], d);
        P.fill(pal.ink, callA);
        P.disc(p.x, p.y, 5);
        const wa = win(t, 87.55, 87.75, 89.85, 90.05) * callA;
        if (wa > 0) {
          P.stroke(pal.ink, wa * (0.35 + 0.25 * Math.cos((t - 87.55) * 6.5)), P.HW);
          P.circle(p.x, p.y, 13);
        }
      }
      // the response waits outside the gate while it is scanned, then crosses inside
      const respA = seg(t, SCAN_T, SCAN_T + 0.15) * (1 - seg(t, 92.85, 93.15)) * out;
      if (respA > 0) {
        let d = lerp(DEND - 14, g.R + 16, eIO(seg(t, SCAN_T, 91.2)));
        if (t >= 92.4) d = lerp(g.R + 16, g.R - 90, eIO(seg(t, 92.4, 92.9)));
        const p = polar(g, RA[0], d);
        P.fill(pal.ink, respA);
        P.disc(p.x, p.y, 5);
        const sa = win(t, 91.2, 91.4, 92.15, 92.35) * respA;
        if (sa > 0) {
          c.setLineDash([4, 4]);
          c.lineDashOffset = -t * 30;
          P.stroke(pal.ink, 0.6 * sa, P.HW);
          P.circle(p.x, p.y, 13);
          c.setLineDash([]);
          c.lineDashOffset = 0;
        }
      }
    }
  }

  // ---------- 04 · record ----------
  private entryY(j: number, t: number) {
    const ta = EVENTS[j].t + 0.3;
    let y = HEAD.y - 10 * eO(seg(t, ta, ta + 0.16));
    for (let m = j + 1; m < EVENTS.length; m++) {
      const tm = EVENTS[m].t + 0.3;
      if (tm > t) break;
      y -= PITCH * eO(seg(t, tm, tm + 0.16));
    }
    return y;
  }

  private frontRecord(P: Painter, t: number) {
    if (t < 94.08 || t > 112.78) return;
    const pal = P.pal;
    const g = this.geoA(t);
    const al = 1 - seg(t, 112.08, 112.68);
    const c = P.ctx;
    // each crossing travels to the head of the record
    for (const e of EVENTS) {
      if (t < e.t || t > e.t + 0.6) continue;
      const u = seg(t, e.t, e.t + 0.3);
      const fa = 1 - seg(t, e.t, e.t + 0.6);
      const s0 = polar(g, e.a, g.R);
      const s1 = polar(g, e.a, g.R + 8);
      P.stroke(pal.ink, 0.22 * fa, P.HW);
      P.line(s0.x, s0.y, HEAD.x, HEAD.y);
      P.stroke(pal.ink, 0.8 * fa, P.BW);
      P.line(s0.x, s0.y, s1.x, s1.y);
      if (u < 1) {
        const k = eIO(u);
        P.fill(pal.ink, 1);
        P.disc(lerp(s0.x, HEAD.x, k), lerp(s0.y, HEAD.y, k), 2.6);
      }
    }
    // the tape
    const toReceipt = eIO(seg(t, 101.53, 102.43));
    const loose = 1 - seg(t, 101.43, 101.93);
    const grow = eIO(seg(t, 94.08, 95.28));
    const spineA = (1 - seg(t, 101.53, 102.03)) * al;
    if (spineA > 0 && grow > 0) {
      const yTop = lerp(HEAD.y, TAPE_TOP, grow);
      const yBot = HEAD.y + 26 * grow;
      const gr = c.createLinearGradient(0, yTop, 0, yBot);
      gr.addColorStop(0, css(pal.ink, 0));
      gr.addColorStop(0.3, css(pal.ink, 0.5 * spineA));
      gr.addColorStop(1, css(pal.ink, 0.5 * spineA));
      c.globalAlpha = 1;
      c.strokeStyle = gr;
      c.lineWidth = P.HW;
      P.line(HEAD.x, yTop, HEAD.x, yBot);
    }
    for (let j = 0; j < EVENTS.length; j++) {
      const e = EVENTS[j];
      const ta = e.t + 0.3;
      if (t < ta) break;
      let y = this.entryY(j, t);
      let len = LEN[e.type] * click(seg(t, ta, ta + 0.32));
      let a = al;
      if (e.label) y = lerp(y, ROWS[e.row], toReceipt);
      else {
        len *= loose;
        a *= loose;
        if (a <= 0.01) continue;
      }
      a *= seg(y, TAPE_TOP, TAPE_TOP + 70);
      P.stroke(pal.ink, a * (e.label ? 1 : 0.6), e.label ? P.BW : P.HW);
      P.line(HEAD.x, y, HEAD.x + len, y);
      if (e.label) P.text(e.label, HEAD.x + 46, y, { color: mix(pal.muted, pal.ink, toReceipt), alpha: a * seg(t, ta + 0.1, ta + 0.4) });
    }
    // receipt: a top rule, and the same rule below that closes it
    const rr = eIO(seg(t, 101.93, 102.53));
    if (rr > 0) {
      P.stroke(pal.ink, al, P.BW);
      P.line(HEAD.x, RECEIPT_TOP, lerp(HEAD.x, HEAD.x + RECEIPT_W, rr), RECEIPT_TOP);
    }
    const tr = eIO(seg(t, 102.13, 102.73));
    if (tr > 0) {
      P.stroke(pal.ink, al, P.BW);
      P.line(HEAD.x, RECEIPT_Y + 52, lerp(HEAD.x, HEAD.x + RECEIPT_W, tr), RECEIPT_Y + 52);
    }

    // an audit extension reads ci.yml on the record and catches what the claim leaves out
    const aa = click(seg(t, 104.28, 104.63));
    if (aa > 0) {
      const caught = seg(t, T_CATCH, T_CATCH + 0.12);
      const rd = eO(seg(t, 105.18, 105.78));
      if (rd > 0) {
        c.setLineDash([3, 5]);
        P.stroke(mix(pal.ink, pal.bad, caught), 0.5 * al, P.HW);
        P.line(AUDIT.x + 14, AUDIT.y, lerp(AUDIT.x + 14, HEAD.x - 6, rd), AUDIT.y);
        c.setLineDash([]);
      }
      const ru = seg(t, 105.88, 106.58);
      if (ru > 0 && ru < 1) {
        P.fill(pal.ink, al);
        P.disc(lerp(HEAD.x - 6, AUDIT.x + 14, eIO(ru)), AUDIT.y, 2.6);
      }
      P.fill(pal.paper, al);
      P.disc(AUDIT.x, AUDIT.y, 12 * aa);
      P.stroke(mix(pal.ink, pal.bad, caught), al, P.BW);
      P.circle(AUDIT.x, AUDIT.y, 12 * aa);
      P.fill(mix(pal.ink, pal.bad, caught), al);
      P.disc(AUDIT.x, AUDIT.y, 3.6 * aa);
    }
    // the red trace runs to the claim and strikes it through, left to right
    const va = 1 - seg(t, 110.68, 111.18);
    const vg = eIO(seg(t, 106.93, 107.53));
    if (vg > 0 && va > 0) {
      const ex = g.x + this.claim.width / 2 + 16;
      const x1 = AUDIT.x - 14;
      const x2 = lerp(x1, ex, vg);
      const y2 = lerp(AUDIT.y, g.y, vg);
      P.stroke(pal.bad, va * al, P.HW);
      P.line(x1, AUDIT.y, x2, y2);
      P.fill(pal.bad, va * al);
      P.disc(x2, y2, 3);
      const sg = eIO(seg(t, 107.53, 107.93));
      if (sg > 0) {
        const xa = g.x - this.claim.width / 2 - 12;
        const xb = g.x + this.claim.width / 2 + 12;
        P.stroke(pal.bad, va * al, P.BW * 1.3);
        P.line(xa, g.y, lerp(xa, xb, sg), g.y);
      }
    }
  }

  // ---------- 05 · primitives and extensions ----------
  private frontEnding(P: Painter, t: number) {
    if (t < 125.78 || t > 155.75) return;
    const pal = P.pal;
    const c = P.ctx;
    const fade = 1 - seg(t, 155.05, 155.55);
    const am = this.amber;

    // the primary computer's own rules, back on their rail
    rail(P, am.x, am.y, 80, 60, 9, seg(t, 126.08, 126.68) * fade);

    // only your rules, or you, can allow access: the control brightens and sends out one calm,
    // wide hold ring, drawn under the label so its halo keeps the ring off the letters
    const auth = eIO(seg(t, AUTH0, AUTH0 + 0.5)) * fade;
    if (auth > 0) {
      P.fill(pal.accent, 0.16 * auth);
      P.disc(am.x, am.y, AMBER_R + 10);
    }
    const hu = seg(t, AUTH_RING, AUTH_RING + 1.4);
    if (hu > 0 && hu < 1) {
      P.stroke(pal.accent, 0.85 * (1 - hu) ** 1.3 * fade, P.BW);
      P.circle(am.x, am.y, lerp(AMBER_R + 5, 54, eO(hu)));
    }
    P.text('rules', am.x, am.y + 28, { align: 'center', color: pal.accentInk, alpha: seg(t, 126.28, 126.78) * fade });

    // the outside record nothing inside can edit; while past records are replayed, a scan climbs
    // it and each record it passes lights up
    const sa = seg(t, 126.28, 127.08) * fade;
    const scanA = seg(t, TEST_T0 - 0.15, TEST_T0 + 0.1) * (1 - seg(t, TEST_T1, TEST_T1 + 0.25)) * fade;
    const sy = testY(t);
    if (sa > 0) {
      spine(P, SPINE_X, SPINE_Y0, SPINE_Y1, sa, 0.42, 0.12);
      for (let k = 0; k < 19; k++) {
        const ty = SPINE_Y0 + 18 + k * 24;
        const len = (9 + hash01(k + 400) * 16) * click(seg(t, 126.38 + k * 0.05, 126.68 + k * 0.05));
        if (len <= 0) continue;
        const breathe = 0.75 + 0.25 * Math.sin(this.live.liveT * 1.1 - k * 0.75);
        const lit = scanA * (1 - clamp(Math.abs(ty - sy) / 20));
        P.stroke(pal.ink, Math.min(1, 0.5 * sa * breathe + 0.5 * lit), lit > 0.05 ? P.BW : P.HW);
        P.line(SPINE_X, ty, SPINE_X + len, ty);
      }
      P.text('record', SPINE_X, SPINE_Y0 - 28, { align: 'center', color: pal.muted, alpha: seg(t, 126.68, 127.18) * fade });
    }
    if (scanA > 0) {
      P.fill(pal.ink, scanA);
      P.disc(SPINE_X, sy, 3.6);
    }

    // extensions, each in its own isolated computer
    P.text('spend budget', EXT[0].x, EXT[0].y - EXT[0].R - 30, { align: 'center', color: pal.muted, alpha: seg(t, 129.24, 129.74) * fade });
    P.text('request check', EXT[1].x, EXT[1].y + EXT[1].R + 32, { align: 'center', color: pal.muted, alpha: seg(t, 130.34, 130.84) * fade });
    this.extensionCode(P, t, fade);

    // each with its own rules, on its own rail
    paintMiniRails(P, t, EXT, MINI_T, MINI_A, fade, 4.6, ACTS, ACT_RUN);

    // what the tools do: an alert, then holding, pausing and denying, each a pulse along a
    // hairline to the primary boundary; none of them touches the rules, which alone can allow
    const hl = seg(t, LINES_IN[0], LINES_IN[1]) * (1 - seg(t, LINES_OUT[0], LINES_OUT[1])) * fade;
    if (hl > 0) {
      for (const ap of ACT_PATHS) {
        P.stroke(pal.ink, 0.32 * hl, P.HW);
        P.line(ap.from.x, ap.from.y, ap.to.x, ap.to.y);
      }
    }
    // each act travels in the colour of what it does: the alert an open ring, the hold amber, the
    // pause ink, the denial red
    const actColor = [pal.ink, pal.warn, pal.ink, pal.bad];
    ACTS.forEach(([ta, j], k) => {
      const ap = ACT_PATHS[j];
      this.pulse(P, ap.from, ap.to, seg(t, ta - ACT_RUN, ta), fade, 3, k === 0, actColor[k]);
      ripple(P, ap.to.x, ap.to.y, t, ta, 0.45, 4, 16, pal.ink, (k === 0 ? 0.42 : 0.6) * fade);
    });
    this.toolMarks(P, t, fade);

    // the same record, read by the extensions and by the primary computer: each connector spans
    // its whole length from the start, so it always ends on the record. The extensions' lines
    // arrive first: the records they are tested on come in along them. Later each reader sends a
    // query along its line and the record answers: the primary on "inspect", the extensions when
    // Ravine's read tool is named.
    const reads: { a: Pt; line: number; query: number; tap: number }[] = [
      { a: { x: EXT[0].x + EXT[0].R + 8, y: EXT[0].y }, line: EXT_LINE_T, query: READ_T[0] - READ_RUN - 0.15, tap: TEST_PASS[0] },
      { a: { x: EXT[1].x + EXT[1].R + 8, y: EXT[1].y }, line: EXT_LINE_T, query: READ_T[1] - READ_RUN - 0.15, tap: TEST_PASS[1] },
      { a: { x: MAIN.x + MAIN.R + RAIL_OFF + 68, y: MAIN.y }, line: MAIN_LINE_T, query: MAIN_READ_T, tap: MAIN_READ_T + READ_RUN - 0.05 },
    ];
    const bx = SPINE_X - 4;
    reads.forEach(({ a, line, query, tap }, j) => {
      const ca = seg(t, line, line + 0.4) * fade;
      if (ca <= 0) return;
      c.setLineDash([3, 6]);
      P.stroke(pal.ink, 0.45 * ca, P.HW);
      P.line(a.x, a.y, bx, a.y);
      c.setLineDash([]);
      // test: the scan replays a short train of past records into the extension
      if (j < 2) {
        for (const ta of TEST_ARR[j]) {
          const tu = seg(t, ta - TEST_RUN, ta);
          if (tu <= 0 || tu >= 1) continue;
          P.fill(pal.ink, fade);
          P.disc(lerp(bx, a.x, eIO(tu)), a.y, 2.6);
        }
      }
      // read: the query runs out to the record, its row flashes, and the answer comes back crisp
      const qu = seg(t, query, query + READ_RUN);
      if (qu > 0 && qu < 1) {
        P.fill(pal.ink, fade);
        P.disc(lerp(a.x, bx, eIO(qu)), a.y, 2.6);
      }
      P.fill(pal.ink, 0.8 * fade * seg(t, tap, tap + 0.2));
      P.disc(SPINE_X, a.y, 3);
      ripple(P, SPINE_X, a.y, t, query + READ_RUN, 0.4, 3, 13, pal.ink, 0.7 * fade);
      const answer = query + READ_RUN + 0.15;
      if (j === 2) {
        this.pulse(P, { x: bx, y: a.y }, a, seg(t, answer, answer + READ_RUN), fade, 3);
        return;
      }
      // the read tool: a bracket closes on the row the extension asked for, and a copy of that
      // slice glides along the read line into the extension, leaving the record as it was
      const close = click(seg(t, answer - 0.15, answer + 0.05));
      if (close <= 0) return;
      const u = seg(t, answer, answer + SLICE_RUN);
      const x0 = SPINE_X + 10;
      const x = lerp(x0, a.x + 24, eO(u));
      const away = seg(x0 - x, 4, 20);
      this.recordSlice(P, x, a.y, lerp(1.35, 1, close) * lerp(1, 0.72, eO(u)), (1 - seg(u, 0.82, 1)) * fade, away);
    });
  }

  /** A slice of the record in a bracket: on the record itself (away 0), or carried off with its row (away 1). */
  private recordSlice(P: Painter, x: number, y: number, s: number, alpha: number, away: number) {
    if (alpha <= 0.003) return;
    const pal = P.pal;
    const c = P.ctx;
    const w = 18 * s;
    const h = 11 * s;
    const arm = 5 * s;
    // paper behind it only once it has left the record, so the record itself is never covered
    if (away > 0) {
      P.fill(pal.paper, alpha * away);
      c.fillRect(x - w - 2, y - h - 2, 2 * w + 4, 2 * h + 4);
    }
    P.stroke(pal.ink, alpha, P.HW);
    for (const sgn of [-1, 1]) {
      c.beginPath();
      c.moveTo(x + sgn * (w - arm), y - h);
      c.lineTo(x + sgn * w, y - h);
      c.lineTo(x + sgn * w, y + h);
      c.lineTo(x + sgn * (w - arm), y + h);
      c.stroke();
    }
    if (away > 0) {
      P.stroke(pal.ink, alpha * away, P.BW);
      P.line(x - 9 * s, y, x + 9 * s, y);
    }
  }

  /**
   * Each extension runs its own code inside its own computer: the spend budget a meter climbing
   * under its cap, the request check a scan passing over a request between brackets.
   */
  private extensionCode(P: Painter, t: number, fade: number) {
    const a = seg(t, PROG_T, PROG_T + 0.4) * lerp(1, 0.6, seg(t, PROG_DIM, PROG_DIM + 0.6)) * (1 - seg(t, LINES_OUT[0], LINES_OUT[1])) * fade;
    if (a <= 0.003) return;
    const pal = P.pal;
    const c = P.ctx;

    // spend budget: a baseline, a dashed cap, and four bars rising under it, each ticking as it runs
    const e0 = EXT[0];
    const draw = eO(seg(t, PROG_T, PROG_T + 0.45));
    P.stroke(pal.ink, 0.55 * a, P.HW);
    P.line(e0.x - 24, e0.y + 15, e0.x - 24 + 48 * draw, e0.y + 15);
    c.setLineDash([3, 4]);
    P.stroke(pal.ink, 0.45 * a, P.HW);
    P.line(e0.x - 24, e0.y - 16, e0.x - 24 + 48 * draw, e0.y - 16);
    c.setLineDash([]);
    const H = [8, 13, 18, 23];
    P.stroke(pal.ink, a, P.BW);
    for (let k = 0; k < 4; k++) {
      const rise = click(seg(t, PROG_T + 0.2 + k * 0.16, PROG_T + 0.5 + k * 0.16));
      if (rise <= 0) continue;
      const tick = Math.round(2 + 2 * Math.sin(t * 2.3 + k * 1.7)) / 4;
      const h = (H[k] - 3 + 3 * tick) * rise;
      const x = e0.x - 15 + k * 10;
      P.line(x, e0.y + 15, x, e0.y + 15 - h);
    }

    // request check: brackets around a request, and a scan that passes over it again and again
    const e1 = EXT[1];
    const br = click(seg(t, PROG_T + 0.15, PROG_T + 0.45));
    if (br <= 0) return;
    const bw = 24 * lerp(1.3, 1, br);
    const bh = 13;
    P.stroke(pal.ink, 0.8 * a, P.BW);
    for (const sgn of [-1, 1]) {
      c.beginPath();
      c.moveTo(e1.x + sgn * (bw - 6), e1.y - bh);
      c.lineTo(e1.x + sgn * bw, e1.y - bh);
      c.lineTo(e1.x + sgn * bw, e1.y + bh);
      c.lineTo(e1.x + sgn * (bw - 6), e1.y + bh);
      c.stroke();
    }
    const ph = (t - PROG_T - 0.4) / 1.1;
    const su = seg(ph - Math.floor(ph), 0.1, 0.8);
    const sx = lerp(e1.x - 16, e1.x + 16, eIO(su));
    const lit = t > PROG_T + 0.4 ? 1 - clamp(Math.abs(sx - e1.x) / 9) : 0;
    P.stroke(pal.ink, lerp(0.55, 1, lit) * a, P.BW);
    P.line(e1.x - 7, e1.y, e1.x + 7, e1.y);
    if (t > PROG_T + 0.4) {
      P.stroke(pal.ink, 0.75 * Math.sin(Math.PI * su) * a, P.HW);
      P.line(sx, e1.y - 9, sx, e1.y + 9);
    }
  }

  /**
   * What each tool does to the primary computer as its act lands: an alert card shows beside it, a
   * call leaving it is held in a collar on its edge, its agents pause, and a call is stopped at its
   * boundary. Each mark clears again, leaving the computer as it was.
   */
  private toolMarks(P: Painter, t: number, fade: number) {
    if (t < ACTS[0][0] - 0.2) return;
    const pal = P.pal;
    const c = P.ctx;
    const out = (1 - seg(t, MARKS_OUT[0], MARKS_OUT[1])) * fade;
    if (out <= 0.003) return;
    const R = MAIN.R;

    // show alerts: a small card pops out on the upper right, an amber dot and two short lines
    const tA = ACTS[0][0];
    const pop = click(seg(t, tA - 0.04, tA + 0.26));
    if (pop > 0) {
      const aa = lerp(1, 0.5, seg(t, 149.2, 149.7)) * out;
      const p = polar(MAIN, ALERT_A, R + ALERT_D);
      const w = 58 * lerp(0.55, 1, pop);
      const h = 26 * lerp(0.55, 1, pop);
      c.beginPath();
      c.roundRect(p.x - w / 2, p.y - h / 2, w, h, h / 2);
      P.fill(pal.paper, aa);
      c.fill();
      P.stroke(pal.ink, aa, P.BW);
      c.stroke();
      const inner = seg(t, tA + 0.06, tA + 0.26) * aa;
      P.fill(pal.warn, inner);
      P.disc(p.x - w / 2 + 13, p.y, 4);
      P.stroke(pal.ink, 0.65 * inner, P.HW);
      c.lineCap = 'round';
      P.line(p.x - w / 2 + 25, p.y - 4, p.x - w / 2 + 45, p.y - 4);
      P.line(p.x - w / 2 + 25, p.y + 4, p.x - w / 2 + 38, p.y + 4);
      c.lineCap = 'butt';
    }

    // holding: a call heading out stops on the edge, held in an amber collar where the hold lands
    const tH = ACTS[1][0];
    const hA = ACT_PATHS[1].a;
    const ha = seg(t, tH - 0.55, tH - 0.4) * out;
    if (ha > 0) {
      const cs = Math.cos(hA);
      const sn = Math.sin(hA);
      const d = t < tH ? lerp(R - 86, R, eO(seg(t, tH - 0.55, tH - 0.02))) : R + seat(t, tH, 2.5);
      const p = polar(MAIN, hA, d);
      const col = seg(t, tH - 0.22, tH) * out;
      if (col > 0) {
        const calm = lerp(1, 0.45, seg(t, 150.6, 151.0));
        P.fill(pal.warn, 0.14 * col);
        P.disc(p.x, p.y, 17);
        P.stroke(pal.warn, col * (0.6 + 0.4 * calm * Math.cos((t - tH) * 6.5)), P.HW * 1.2);
        P.circle(p.x, p.y, 15);
        const close = lerp(15, 9, eO(seg(t, tH - 0.12, tH + 0.12)));
        P.stroke(pal.ink, col, P.BW);
        for (const sgn of [-1, 1]) {
          const q = polar(MAIN, hA, R + sgn * close);
          P.line(q.x + sn * 7, q.y - cs * 7, q.x - sn * 7, q.y + cs * 7);
        }
      }
      P.fill(pal.ink, ha);
      P.disc(p.x, p.y, 4.5);
    }

    // pausing: a pause sign settles on the edge as the act lands, while the agents stand still
    const tP = ACTS[2][0];
    const pA = ACT_PATHS[0].a;
    const pp = eO(seg(t, tP - 0.03, tP + 0.15)) * (1 - seg(t, PAUSE[2] + 0.04, PAUSE[3] + 0.1)) * out;
    if (pp > 0) {
      const p = polar(MAIN, pA, R);
      const s = lerp(0.7, 1, pp);
      P.fill(pal.paper, pp);
      P.disc(p.x, p.y, 15 * s);
      P.stroke(pal.ink, pp, P.BW * 1.6);
      for (const sgn of [-1, 1]) P.line(p.x + sgn * 4.2 * s, p.y - 8 * s, p.x + sgn * 4.2 * s, p.y + 8 * s);
    }

    // denying: a red call heading out meets a stop bar on the boundary, bounces back and is gone
    const tD = ACTS[3][0];
    const bar = click(seg(t, tD - 0.2, tD + 0.02));
    if (bar > 0) {
      const cs = Math.cos(DENY_A);
      const sn = Math.sin(DENY_A);
      const q = polar(MAIN, DENY_A, R);
      const ba = lerp(1, 0.55, seg(t, tD + 0.6, tD + 1.0)) * out;
      const half = 13 * bar;
      P.stroke(pal.bad, ba, P.BW * 1.6);
      P.line(q.x + sn * half, q.y - cs * half, q.x - sn * half, q.y + cs * half);
      ripple(P, q.x, q.y, t, tD, 0.45, 4, 18, pal.bad, 0.8 * out);
    }
    const ca = seg(t, tD - 0.5, tD - 0.38) * (1 - seg(t, tD + 0.12, tD + 0.45)) * out;
    if (ca > 0) {
      const d = t < tD ? lerp(R - 92, R - 6, eIO(seg(t, tD - 0.5, tD))) : lerp(R - 6, R - 44, eO(seg(t, tD, tD + 0.45)));
      const p = polar(MAIN, DENY_A, d);
      P.fill(pal.bad, ca);
      P.disc(p.x, p.y, 4.5);
    }
  }

  /** A crisp pulse running from p to q: a dot, or a small open ring, with a short fading tail. */
  private pulse(P: Painter, p: Pt, q: Pt, u: number, alpha: number, r: number, open = false, color: RGB = P.pal.ink) {
    if (u <= 0 || u >= 1 || alpha <= 0.003) return;
    const pal = P.pal;
    const c = P.ctx;
    const k = eIO(u);
    const x = lerp(p.x, q.x, k);
    const y = lerp(p.y, q.y, k);
    const L = Math.hypot(q.x - p.x, q.y - p.y);
    const tail = Math.min(28, L * k);
    if (tail > 1) {
      const tx = x - ((q.x - p.x) / L) * tail;
      const ty = y - ((q.y - p.y) / L) * tail;
      const gr = c.createLinearGradient(tx, ty, x, y);
      gr.addColorStop(0, css(color, 0));
      gr.addColorStop(1, css(color, 0.6 * alpha));
      c.globalAlpha = 1;
      c.strokeStyle = gr;
      c.lineWidth = P.HW;
      P.line(tx, ty, x, y);
    }
    if (open) {
      P.fill(pal.paper, alpha);
      P.disc(x, y, r + 1);
      P.stroke(color, alpha, P.BW);
      P.circle(x, y, r + 1);
      return;
    }
    P.fill(color, alpha);
    P.disc(x, y, r);
  }

  // =====================================================================================
  // Morph & launch hooks: shared pose capture, parametric poster chrome, and live targets.
  // =====================================================================================
  capturePose(): SculpturePose {
    const am = this.amber;
    const isPoster = this.lastMode === 'poster';
    const amA = am.a * (1 - am.morph);
    return {
      kind: this.lastMode,
      mem: snapMem(this.mem[0]),
      extraMems: [snapMem(this.mem[1]), snapMem(this.mem[2])],
      collar: null,
      engine: null,
      label: isPoster ? { text: 'web-app', x: POSTER.x, y: POSTER.y - POSTER.R + 40, alpha: 1 } : null,
      swarm: snapSwarm(this.sw[0]),
      extraSwarms: [snapSwarm(this.sw[1]), snapSwarm(this.sw[2])],
      amber: amA > 0.003 && am.r > 0.05 ? { x: am.x, y: am.y, r: am.r * (1 - 0.35 * am.morph), alpha: amA } : null,
      mark: !isPoster && this.markAlpha > 0.003 ? { x: MC.x, y: MC.y, R: MARK_R, alpha: this.markAlpha } : null,
      fieldAlpha: isPoster ? 1 : this.field,
      moats: collectMoats(this.mem),
    };
  }

  private evalPosterSwarm(motionT: number, ptrPresence: number, outX: Float32Array, outY: Float32Array, flex: Flex) {
    // Calm ambient surge toward the outside control fades smoothly aside while the mouse interacts.
    const period = 5.6;
    const local = motionT - Math.floor(motionT / period) * period;
    const ambient = 1 - ptrPresence * 0.85;
    const lean = Math.max(0, Math.sin(Math.min(1, local / 1.7) * Math.PI)) ** 2 * ambient;
    flex.reset(motionT);
    const bulge = lean > 0.004 ? { a: 0, w: 0.2, amp: 4.8 * lean } : null;
    if (bulge) flex.bulges.push(bulge);
    const frame: SwarmFrame = {
      cx: POSTER.x,
      cy: POSTER.y,
      R: POSTER.R,
      phi: motionT * 0.56 * this.calm,
      phase: 0,
      flow: 0.062,
      lim: 0.965,
      band: 0.075,
      stretch: 1,
      lean: { dx: 1, dy: 0, w: 0.28 * lean },
      offset: (a) => flex.at(a),
    };
    evalSwarm(this.seedsA, frame, outX, outY);
    return { frame, bulge };
  }

  evalPosterPose(motionT: number, outX: Float32Array, outY: Float32Array, ptrPresence = 0): PosterMeta {
    const ax = POSTER.x + POSTER.R + DETENT;
    const { bulge } = this.evalPosterSwarm(motionT, ptrPresence, outX, outY, this.posterFlex);
    return {
      mem: { ...POSTER },
      collar: null,
      amber: { x: ax, y: POSTER.y, r: AMBER_R },
      label: { text: 'web-app', yOff: 40 },
      primaryMoatR: POSTER.R + 22,
      extraMoats: [],
      seeds: this.seedsA,
      controlPt: { x: ax, y: POSTER.y },
      bulge,
    };
  }

  evalLaunchTarget(rawT: number, motionT: number, outX: Float32Array, outY: Float32Array): LaunchTarget {
    const t = remapTime(rawT, OverviewSculpture.TIME_ANCHORS);
    this.stepLiveMotion(rawT, t, motionT);
    const f = this.frameA(t, true);
    evalSwarm(this.seedsA, f, outX, outY);
    return {
      mem: null,
      collar: null,
      label: null,
      swarmSize: this.ones,
      swarmAlpha: 1,
      seeds: this.seedsA,
      fieldAlpha: 0,
      moats: [],
    };
  }

  drawPosterChrome(P: Painter, motionT: number, st: PosterChromeState) {
    const p = clamp(st.progress);
    if (p <= 0.003) return;
    const pal = P.pal;
    const c = P.ctx;
    const m = motionT;
    const geo = st.geo;
    const ax = st.amber.x;
    const ay = st.amber.y;
    const focus = st.controlFocus;
    const drift = (1 - p) * (st.dir === 'out' ? -24 : 26);

    // 2. A whisper-thin octagonal hull around the boundary, the aperture of the mark, opening on the
    // side of the control.
    const guardBoost = focus * 0.22;
    const hullR = geo.R + 40 - focus * 6 - (1 - p) * 12;
    const open = 0.5 * (1 - p) + 0.42;
    paintOctagonHull(P, geo.x, geo.y, hullR, open, mix(pal.wire, pal.ink, focus * 0.5), (0.2 + guardBoost) * p);

    // 3. Three quiet outside boundary primitives balanced across the right half of the frame.
    // 3a. Upper conduit: vault swap at the boundary rim -> api.github.com.
    const portTop = polar(geo, -32 * DEG, geo.R);
    const ghNode: Pt = { x: 1470 + drift, y: 242 };
    const vaultPt: Pt = { x: portTop.x + 28, y: portTop.y - 122 - (1 - p) * 14 };

    P.stroke(pal.wire, 0.45 * p, P.HW);
    P.line(portTop.x, portTop.y, lerp(portTop.x, ghNode.x - 10, p), lerp(portTop.y, ghNode.y, p));
    P.stroke(pal.wire, 0.52 * p, P.HW);
    P.circle(ghNode.x, ghNode.y, 9.5 * lerp(0.6, 1, p));
    P.text('api.github.com', ghNode.x + 20, ghNode.y, { size: SMALL, color: pal.muted, alpha: 0.85 * p });

    // Vault square-dot above the upper port with vertical hairline link.
    P.stroke(pal.wire, 0.36 * p, P.HW);
    c.setLineDash([2.5, 4]);
    P.line(vaultPt.x, vaultPt.y + 13, portTop.x, portTop.y - 8);
    c.setLineDash([]);
    P.fill(pal.paper, 0.96 * p);
    c.fillRect(vaultPt.x - 12, vaultPt.y - 12, 24, 24);
    P.stroke(pal.ink, 0.68 * p, P.HW);
    c.strokeRect(vaultPt.x - 12, vaultPt.y - 12, 24, 24);
    P.circle(vaultPt.x, vaultPt.y, 3.8 * lerp(0.5, 1, p));
    P.text('secrets', vaultPt.x + 22, vaultPt.y, { size: SMALL, color: pal.muted, alpha: 0.78 * p });

    // Gentle cycling placeholder-to-key pulse gliding from the rim to api.github.com.
    const cyc = (m * 0.145) % 1;
    const dockPulse = seg(cyc, 0.0, 0.16) * (1 - seg(cyc, 0.24, 0.38));
    const glide = eIO(seg(cyc, 0.14, 0.78));
    const tokX = lerp(portTop.x, ghNode.x - 12, glide);
    const tokY = lerp(portTop.y, ghNode.y, glide);
    const tokA = seg(cyc, 0.04, 0.14) * (1 - seg(cyc, 0.8, 0.92)) * p;
    if (tokA > 0.01) {
      P.fill(pal.accent, tokA);
      P.disc(tokX, tokY, 4.4);
      if (dockPulse > 0.01) {
        P.stroke(pal.accent, dockPulse * 0.65 * p, P.BW);
        P.circle(portTop.x, portTop.y, 8 + 14 * (1 - dockPulse));
      }
    }
    const okPulse = seg(cyc, 0.76, 0.84) * (1 - seg(cyc, 0.9, 0.99)) * p;
    if (okPulse > 0.01) {
      P.stroke(pal.ok, okPulse * 0.8, P.HW);
      P.circle(ghNode.x, ghNode.y, 9.5 + 8 * (1 - okPulse));
      P.text('200', ghNode.x, ghNode.y - 24, { align: 'center', size: 17, color: pal.ok, alpha: okPulse * 0.85 });
    }
    P.fill(pal.accent, 0.9 * p);
    P.disc(portTop.x, portTop.y, 4.2 * lerp(0.5, 1, p));

    // 3b. Middle-right: calm immutable outside record spine behind/beyond the rules rail.
    const spineX = 1368 + drift;
    const spineTop = 368;
    const spineBot = 540;
    spine(P, spineX, spineTop, spineBot, p, 0.36, 0.2);

    P.text('record', spineX, spineTop - 18, { align: 'center', size: SMALL, color: pal.muted, alpha: 0.78 * p });
    const ticks: readonly [number, number, string | null, boolean][] = [
      [392, 14, null, false],
      [414, 24, 'src/auth.ts', false],
      [434, 11, null, false],
      [454, 20, 'api.anthropic.com', false],
      [476, 13, null, false],
      [498, 22, 'ci.yml', true],
      [518, 12, null, false],
    ];
    for (let i = 0; i < ticks.length; i++) {
      const [ty, len, lbl, warn] = ticks[i];
      const breathe = 0.72 + 0.28 * Math.sin(m * 1.1 - i * 0.75);
      P.stroke(warn ? pal.bad : pal.ink, (lbl ? 0.7 : 0.36) * breathe * p, lbl ? P.BW * 0.85 : P.HW);
      P.line(spineX, ty, spineX + len * p, ty);
      if (lbl) {
        P.text(lbl, spineX + 34, ty, {
          size: 18,
          color: warn ? pal.bad : pal.muted,
          alpha: (warn ? 0.82 : 0.72) * (0.85 + 0.15 * breathe) * p,
        });
      }
    }

    // 3c. Lower conduit: deterministic hold collar on prod deploy.
    const portBot = polar(geo, 32 * DEG, geo.R);
    const depNode: Pt = { x: 1470 + drift, y: 662 };
    const holdPt: Pt = { x: lerp(portBot.x, depNode.x, 0.48), y: lerp(portBot.y, depNode.y, 0.48) };
    P.stroke(pal.wire, 0.38 * p, P.HW);
    P.line(portBot.x, portBot.y, holdPt.x - 14, holdPt.y - 3);
    c.setLineDash([3, 5]);
    P.stroke(pal.wire, 0.26 * p, P.HW);
    P.line(holdPt.x + 14, holdPt.y + 3, lerp(holdPt.x + 14, depNode.x - 10, p), lerp(holdPt.y + 3, depNode.y, p));
    c.setLineDash([]);
    P.stroke(pal.wire, 0.44 * p, P.HW);
    P.circle(depNode.x, depNode.y, 9.5 * lerp(0.6, 1, p));
    P.text('prod deploy', depNode.x + 20, depNode.y, { size: SMALL, color: pal.muted, alpha: 0.76 * p });
    // Amber hold collar: the deploy waits for you
    P.fill(pal.paper, 0.96 * p);
    P.disc(holdPt.x, holdPt.y, 13 * lerp(0.55, 1, p));
    P.stroke(pal.warn, 0.82 * p, P.HW * 1.1);
    P.circle(holdPt.x, holdPt.y, 13 * lerp(0.55, 1, p));
    P.fill(pal.ink, 0.85 * p);
    P.disc(holdPt.x, holdPt.y, 4.2 * lerp(0.55, 1, p));
    P.text('hold', holdPt.x + 20, holdPt.y - 20, { size: 18, color: pal.warnInk, alpha: 0.82 * p });

    // 3d. Lower-left boundary checkpoint ticks (ck-01 / ck-02) echoing rewind.
    const ckAngles = [142 * DEG, 160 * DEG];
    for (let j = 0; j < ckAngles.length; j++) {
      const a = ckAngles[j];
      const p0 = polar(geo, a, geo.R + 6);
      const p1 = polar(geo, a, geo.R + (j === 1 ? 18 : 12) * p);
      P.stroke(pal.ink, (j === 1 ? 0.72 : 0.34) * p, j === 1 ? P.BW * 0.9 : P.HW);
      P.line(p0.x, p0.y, p1.x, p1.y);
    }
    const ckLbl = polar(geo, 160 * DEG, geo.R + 78);
    P.text('ck-02', ckLbl.x, ckLbl.y, { align: 'center', size: SMALL, color: pal.muted, alpha: 0.72 * p });

    // 5. Center outside control rail + `rules` label.
    const railStart = geo.x + geo.R + 10;
    const railEnd = ax - 48;
    if (railEnd > railStart + 4) {
      P.stroke(pal.wire, (0.24 + focus * 0.35) * p, P.HW);
      c.setLineDash([3, 5]);
      P.line(railStart, ay, railEnd, ay);
      c.setLineDash([]);
    }
    rail(P, ax, ay, 92 * p, 60 * p, 9, p);
    if (focus > 0.02) {
      P.stroke(pal.accent, focus * 0.7 * p, P.BW);
      P.circle(ax, ay, AMBER_R + 11 + 5 * Math.sin(m * 3.5) * focus);
    }
    P.text('rules', ax, ay + 30, { align: 'center', color: pal.accentInk, alpha: p });
  }

  // =====================================================================================
  // The idle hero thumbnail: the living swarm inside its boundary, subtle 3:2:1 guard
  // echoes, the amber control locked outside, and three quiet boundary primitives
  // (vault swap, outside record, held deploy) — reacting fluidly to the mouse before play.
  // =====================================================================================
  drawPoster(
    P: Painter,
    motionT: number,
    fieldImg: HTMLCanvasElement | null,
    pointer?: StagePointer | null,
    pointerState?: SwarmPointerState | null,
  ) {
    this.lastMode = 'poster';
    this.launchedFromPoster = false;
    const pal = P.pal;
    const m = motionT;
    const ptrPresence = pointer ? pointer.presence : 0;

    for (const mb of this.mem) mb.reset(m);
    for (const s of this.sw) s.on = false;

    const mem = this.mem[0];
    mem.on = true;
    mem.set(POSTER);

    const ax = POSTER.x + POSTER.R + DETENT;
    const controlPt: Pt = { x: ax, y: POSTER.y };

    const s = this.sw[0];
    s.on = true;
    s.alpha = 1;
    s.uniform = 0;
    s.seeds = this.seedsA;
    s.size.fill(1);
    s.col.fill(0);
    s.frame = this.evalPosterSwarm(m, ptrPresence, s.x, s.y, mem.flex).frame;

    // Interactive biological cursor physics: swirl inside, curious surge + bulge outside, tauten on rules.
    const rxn = reactSwarmToPointer(POSTER.x, POSTER.y, POSTER.R, s.x, s.y, s.seeds, mem.flex, pointer, controlPt, NP, pointerState);

    // 1. Calm fixed outside field + optical cursor dot spotlight (clipped outside the computer moat).
    paintFieldFromMems(P, fieldImg, 1, this.mem);
    paintPointerField(P, pointer, [{ x: POSTER.x, y: POSTER.y, R: POSTER.R }], rxn.controlFocus);

    // 2 & 3. Outer guard arcs, boundary primitives, and control rail.
    this.drawPosterChrome(P, m, {
      progress: 1,
      dir: 'in',
      geo: POSTER,
      amber: controlPt,
      controlFocus: rxn.controlFocus,
    });

    // 4. Living biological swarm & flexing computer membrane.
    paintSwarms(P, this.sw, this.coreMix);
    paintMembranes(P, this.mem);

    // Subtle membrane contact highlight when an outside cursor pulls the swarm against the wall.
    paintOutsidePull(P, POSTER.x, POSTER.y, POSTER.R, mem.flex, rxn, 0.65, 1.35);

    P.text('web-app', POSTER.x, POSTER.y - POSTER.R + 40, { align: 'center', color: pal.muted });

    this.amber.x = ax;
    this.amber.y = POSTER.y;
    this.amber.r = AMBER_R + rxn.controlFocus * 1.4;
    this.amber.a = 1;
    paintAmber(P, this.amber);
  }
}

/** Raw sculpture instance for seamless single-canvas switching in TrilogyEngine. */
export function createOverviewSculpture(options: StageCanvasOptions): SculptureFilm {
  return new OverviewSculpture({ exportMode: options.exportMode });
}

/** The Product overview stage: one transparent 2D canvas over the page's own paper. */
export function createOverviewStage(container: HTMLElement, options: StageCanvasOptions): StageCanvasController | null {
  return createSculptureStage(container, options, createOverviewSculpture(options));
}
