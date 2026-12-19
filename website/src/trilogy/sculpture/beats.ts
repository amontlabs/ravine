import { clamp, click, eI, eIO, eIO5, eO, hash01, lerp, seg, smooth, win, type Pt } from './math';
import { Painter, type TextOptions } from './paint';
import { polar, ripple, wall, type Amber, type Geo, type SwarmBuf } from './primitives';
import { NP, SwarmClock, type SwarmFrame, type SwarmSeeds } from './swarm';
import { css, mix } from './tokens';

// =====================================================================================
// Shared parameterized beat helpers for overview.ts & announcement.ts (kept separate from
// primitives.ts so architecture.ts and Workshop never bundle overview-specific beat logic).
// =====================================================================================

export function computeSepTimes(fork0: number, forkGeo: (o: number, t: number) => Geo): number[] {
  return [0, 1, 2].map((o) => {
    if (o === 0) return Infinity;
    for (let t = fork0; t < fork0 + 2; t += 1 / 240) {
      const a = forkGeo(0, t);
      const b = forkGeo(o, t);
      if (Math.hypot(a.x - b.x, a.y - b.y) >= a.R + b.R) return t;
    }
    return Infinity;
  });
}

export function computeRewoundPhi(clock: SwarmClock, t: number, rw0: number, rw1: number, ck1: number, calm: number) {
  let p: number;
  if (t < rw0) p = clock.at(t);
  else if (t < rw1) p = lerp(clock.at(rw0), clock.at(ck1), eIO5(seg(t, rw0, rw1)));
  else p = clock.at(ck1) + clock.at(t) - clock.at(rw1);
  return p * calm;
}

export function computeFaultTime(t: number, rw0: number, rw1: number, ck1: number) {
  return t < rw0 ? t : t < rw1 ? lerp(rw0, ck1, eIO5(seg(t, rw0, rw1))) : -1;
}

export function computePushX(
  t: number,
  R: number,
  keyRestX: number,
  push0: number,
  push1: number,
  pop: number,
  seated: number,
  detent: number,
) {
  if (t < push0) return keyRestX;
  if (t < push1) return lerp(keyRestX, R - 6, eIO(seg(t, push0, push1)));
  if (t < pop) return lerp(R - 6, R + 12, eI(seg(t, push1, pop)));
  return lerp(R + 12, R + detent, click(seg(t, pop, seated)));
}

export function computeOrbitAngle(
  t: number,
  cka: readonly number[],
  ckt: readonly number[],
  stepStart: number,
  stepEnd: number,
  rw0: number,
  rw1: number,
) {
  let ang = cka[0];
  for (let j = 0; j < 2; j++) ang = lerp(ang, cka[j + 1], eIO(seg(t, ckt[j] + stepStart, ckt[j] + stepEnd)));
  if (t >= rw0) ang = lerp(cka[2], cka[1], eIO5(seg(t, rw0, rw1)));
  return ang;
}

export function evalLooseOrBoundedFrame(
  t: number,
  bound0: number,
  bound1: number,
  cloudX: number,
  cy: number,
  cloudR: number,
  cloudStretch: number,
  g: Geo,
  phi: number,
  flow: number,
): SwarmFrame {
  if (t >= bound1) return { cx: g.x, cy: g.y, R: g.R, phi, phase: 0, flow, lim: 0.965, band: 0.075, stretch: 1 };
  const u = eIO(seg(t, bound0, bound1));
  return {
    cx: lerp(cloudX, g.x, u),
    cy: lerp(cy, g.y, u),
    R: lerp(cloudR, g.R, u),
    phi,
    phase: 0,
    flow,
    lim: lerp(1.12, 0.965, u),
    band: lerp(0.34, 0.075, u),
    stretch: lerp(cloudStretch, 1, u),
  };
}

export interface HookGestureConfig {
  endT: number;
  cy: number;
  gates: ReadonlyArray<{ drop: number; lift: number; x: number }>;
  probes: ReadonlyArray<{ t: number; y: number; lo: number; hi: number }>;
  probeInDur: number;
  probeOut0: number;
  probeOut1: number;
  clsX: number;
  clsWin: readonly [number, number, number, number];
  slipMaxT: number;
  slipT0: number;
  slipGatherDur: number;
  slipEndT: number;
  slipRun0: number;
  slipRun1: number;
  slipFade0: number;
  slipFade1: number;
  slipRespawn0: number;
  slipRespawn1: number;
  slipY: number;
  redStartT: number;
  redOn0: number;
  redOnSpan: number;
  redOff0: number;
  redOffSpan: number;
}

export function applyHookGesture(
  A: SwarmBuf,
  seeds: SwarmSeeds,
  t: number,
  cfg: HookGestureConfig,
  getSlip: () => Uint8Array,
  surge: (Pt & { w: number }) | null,
) {
  if (t >= cfg.endT) return;
  const f = A.frame;
  const rank = seeds.rank;
  const sus = seeds.sus;
  for (const g of cfg.gates) {
    const gw = win(t, g.drop, g.drop + 0.08, g.lift, g.lift + 0.12);
    if (gw > 0) wall(A, g.x - 7, 26, gw, null);
  }
  for (const p of cfg.probes) {
    const w = eIO(seg(t, p.t, p.t + cfg.probeInDur)) * (1 - eIO(seg(t, p.t + cfg.probeOut0, p.t + cfg.probeOut1)));
    if (w <= 0) continue;
    for (let i = 0; i < NP; i++) {
      if (rank[i] < p.lo || rank[i] >= p.hi) continue;
      const lead = smooth(seg(A.x[i], f.cx, f.cx + f.R * f.stretch * 0.7));
      const k = clamp(w * lead * (0.55 + 0.45 * sus[i]));
      A.x[i] = lerp(A.x[i], cfg.clsX + 18 + Math.cos(i * 2.4) * 12, k);
      A.y[i] = lerp(A.y[i], cfg.cy + p.y + Math.sin(i * 2.4) * 18, k);
    }
  }
  const [c0, c1, c2, c3] = cfg.clsWin;
  const cw = win(t, c0, c1, c2, c3);
  const slip = t >= c0 && t < cfg.slipMaxT ? getSlip() : null;
  if (cw > 0) wall(A, cfg.clsX - 6, 18, cw, slip);
  if (slip && t >= cfg.slipT0) {
    const gather = t < cfg.slipEndT ? eIO(seg(t, cfg.slipT0, cfg.slipT0 + cfg.slipGatherDur)) : 0;
    const run = eIO(seg(t, cfg.slipRun0, cfg.slipRun1));
    const cx = lerp(cfg.clsX - 64, cfg.clsX + 170, run) + 30 * seg(t, cfg.slipRun1, cfg.slipEndT);
    const near = 1 - clamp(Math.abs(cx - cfg.clsX) / 60);
    const sy = lerp(13, 2.2, near);
    const spread = lerp(26, 60, near);
    const fade = 1 - seg(t, cfg.slipFade0, cfg.slipFade1);
    for (let i = 0; i < NP; i++) {
      if (!slip[i]) continue;
      const h = hash01(i + 911);
      if (t >= cfg.slipEndT) {
        A.size[i] = seg(t, cfg.slipRespawn0 + h * 0.4, cfg.slipRespawn1 + h * 0.4);
        continue;
      }
      A.x[i] = lerp(A.x[i], cx + (h - 0.5) * spread, gather);
      A.y[i] = lerp(A.y[i], cfg.cy + cfg.slipY + Math.sin(i * 2.4) * sy, gather);
      A.size[i] = fade;
      if (t >= cfg.slipT0 + 0.1) A.col[i] = 1;
    }
  }
  if (surge) {
    for (let i = 0; i < NP; i++) {
      const rk = rank[i];
      if (rk < 0.12 || rk >= 0.4) continue;
      const w = clamp(surge.w * sus[i] * 1.25);
      const tx = f.cx + surge.x * f.R * f.stretch + Math.cos(i * 2.4) * 34 * (0.4 + rk);
      const ty = f.cy + surge.y * f.R + Math.sin(i * 2.4) * 22 * (0.4 + rk);
      A.x[i] = lerp(A.x[i], tx, w);
      A.y[i] = lerp(A.y[i], ty, w);
    }
  }
  if (t > cfg.redStartT) {
    for (let i = 0; i < NP; i++) {
      const rk = rank[i];
      if (rk < 0.12 || rk >= 0.4) continue;
      const on = cfg.redOn0 + (rk - 0.12) * cfg.redOnSpan;
      const off = cfg.redOff0 + hash01(i) * cfg.redOffSpan;
      if (t >= on && t < off) A.col[i] = 1;
    }
  }
}

export interface FaultFoldConfig {
  fault0: number;
  swarmEnd: number;
  rw0: number;
  rw1: number;
  ck1: number;
  faultP: Pt;
  faultRamp0: number;
  faultRamp1: number;
  faultOnLead: number;
  faultDistDiv: number;
  faultRankScale: number;
  faultSmoothDur: number;
  slotT: number;
  formEnd: number;
  shrinkEnd: number;
  coreMix0: number;
  coreMix1: number;
  extFade0: number;
  extFade1: number;
  markS: number;
}

export function applyFaultAndFold(
  sw: readonly SwarmBuf[],
  seedsA: SwarmSeeds,
  t: number,
  cfg: FaultFoldConfig,
  getFaultDist: () => Float32Array,
  getSlots: () => [Float32Array, Float32Array, Uint8Array],
  memGeo: (o: number, t: number) => Geo,
): number {
  if (t < cfg.fault0 || t >= cfg.swarmEnd) return 0;
  const A = sw[0];
  const ft = computeFaultTime(t, cfg.rw0, cfg.rw1, cfg.ck1);
  if (ft >= cfg.fault0) {
    const dist = getFaultDist();
    const f = A.frame;
    const fx = f.cx + cfg.faultP.x;
    const fy = f.cy + cfg.faultP.y;
    const w = 0.5 * eIO(seg(ft, cfg.fault0 + cfg.faultRamp0, cfg.fault0 + cfg.faultRamp1));
    for (let i = 0; i < NP; i++) {
      const on = cfg.fault0 + cfg.faultOnLead + dist[i] / cfg.faultDistDiv + seedsA.rank[i] * cfg.faultRankScale;
      if (ft < on) continue;
      A.col[i] = 1;
      const s = w * seedsA.sus[i] * smooth(seg(ft, on, on + cfg.faultSmoothDur));
      A.x[i] = lerp(A.x[i], fx + (A.x[i] - fx) * 0.5, s);
      A.y[i] = lerp(A.y[i], fy + (A.y[i] - fy) * 0.5, s);
    }
  }
  if (t < cfg.slotT) return 0;
  const [tx, ty, part] = getSlots();
  const form = eIO(seg(t, cfg.slotT + 0.05, cfg.formEnd));
  const shrink = 1 - eIO(seg(t, cfg.formEnd, cfg.shrinkEnd));
  const extraFade = 1 - eIO(seg(form, 0.25, 0.72));
  const coreMix = eIO(seg(t, cfg.coreMix0, cfg.coreMix1));
  const extFade = 1 - eIO(seg(t, cfg.extFade0, cfg.extFade1));
  for (let o = 0; o < 3; o++) {
    const s = sw[o];
    if (!s.on) continue;
    const g = memGeo(o, t);
    for (let i = 0; i < NP; i++) {
      if (o === 0) {
        const gx = g.x + tx[i] * cfg.markS;
        const gy = g.y + ty[i] * cfg.markS;
        s.x[i] = lerp(s.x[i], gx, form);
        s.y[i] = lerp(s.y[i], gy, form);
        if (part[i] !== 0 && coreMix > 0.003) s.col[i] = 2;
        s.size[i] *= part[i] === 2 ? extraFade * shrink : shrink;
      } else {
        s.x[i] = lerp(s.x[i], g.x, form);
        s.y[i] = lerp(s.y[i], g.y, form);
        if (coreMix > 0.003) s.col[i] = 2;
        s.size[i] *= extFade;
      }
    }
    s.uniform = form;
  }
  return coreMix;
}

export interface BackHookPaintConfig {
  endT: number;
  cy: number;
  gateTop: number;
  gateBot: number;
  labelDy: number;
  labelSize?: number;
  gates: ReadonlyArray<{ drop: number; lift: number; x: number }>;
  offDrop: number;
  offX: number;
  offDissolve?: readonly [number, number, number];
  offFade?: readonly [number, number, number, number];
  instrX: number;
  instrHalfH: number;
  instrAlpha: number;
  instrIn: readonly [number, number];
  instrOut: readonly [number, number];
  instrDrawEnd: number;
  instrLblIn: readonly [number, number];
}

export function paintBackHook(P: Painter, t: number, cfg: BackHookPaintConfig) {
  if (t >= cfg.endT) return;
  const pal = P.pal;
  const c = P.ctx;
  const txt = (str: string, x: number, y: number, o: TextOptions = {}) =>
    P.text(str, x, y, cfg.labelSize !== undefined ? { size: cfg.labelSize, ...o } : o);
  const measW = cfg.labelSize !== undefined ? P.measure('Allow? [Y/n]', cfg.labelSize) : P.measure('Allow? [Y/n]');

  for (const g of cfg.gates) {
    const drop = eO(seg(t, g.drop, g.drop + 0.12));
    const lift = eIO(seg(t, g.lift, g.lift + 0.14));
    if (drop <= 0 || lift >= 1) continue;
    P.stroke(pal.ink, 1, P.BW);
    P.line(g.x, lerp(cfg.gateTop, cfg.gateBot, lift), g.x, lerp(cfg.gateTop, cfg.gateBot, drop));
    const la = seg(t, g.drop + 0.04, g.drop + 0.16) * (1 - seg(t, g.lift, g.lift + 0.12));
    txt('Allow? [Y/n]', g.x, cfg.gateTop - cfg.labelDy, { align: 'center', alpha: la });
    if (t > g.lift - 0.24) txt('y', g.x + measW / 2 + 14, cfg.gateTop - cfg.labelDy, { color: pal.muted, alpha: la });
  }

  const od = eO(seg(t, cfg.offDrop, cfg.offDrop + 0.12));
  if (cfg.offDissolve) {
    const [d0, d1, l1] = cfg.offDissolve;
    const dis = seg(t, d0, d1);
    if (od > 0 && dis < 1) {
      const gap = lerp(0, 16, eO(dis));
      if (gap > 0.2) c.setLineDash([Math.max(1.5, 16 - gap), gap]);
      P.stroke(pal.ink, 1 - eI(dis), P.BW);
      P.line(cfg.offX, cfg.gateTop, cfg.offX, lerp(cfg.gateTop, cfg.gateBot, od));
      c.setLineDash([]);
      txt('Allow? [Y/n]', cfg.offX, cfg.gateTop - cfg.labelDy, {
        align: 'center',
        alpha: seg(t, cfg.offDrop + 0.04, cfg.offDrop + 0.16) * (1 - seg(t, d0, l1)),
      });
    }
  } else if (cfg.offFade) {
    const [endT, f0, f1, l1] = cfg.offFade;
    if (od > 0 && t < endT) {
      P.stroke(pal.ink, 1 - seg(t, f0, f1), P.BW);
      P.line(cfg.offX, cfg.gateTop, cfg.offX, lerp(cfg.gateTop, cfg.gateBot, od));
      txt('Allow? [Y/n]', cfg.offX, cfg.gateTop - cfg.labelDy, {
        align: 'center',
        alpha: seg(t, cfg.offDrop + 0.04, cfg.offDrop + 0.16) * (1 - seg(t, f0, l1)),
      });
    }
  }

  const ia = seg(t, cfg.instrIn[0], cfg.instrIn[1]) * (1 - seg(t, cfg.instrOut[0], cfg.instrOut[1]));
  if (ia > 0) {
    const draw = eO(seg(t, cfg.instrIn[0], cfg.instrDrawEnd));
    c.setLineDash([3, 7]);
    P.stroke(pal.ink, cfg.instrAlpha * ia, P.HW);
    P.line(cfg.instrX, cfg.cy - cfg.instrHalfH, cfg.instrX, lerp(cfg.cy - cfg.instrHalfH, cfg.cy + cfg.instrHalfH, draw));
    c.setLineDash([]);
    txt('AGENTS.md', cfg.instrX, cfg.gateTop - cfg.labelDy, {
      align: 'center',
      color: pal.muted,
      alpha: ia * seg(t, cfg.instrLblIn[0], cfg.instrLblIn[1]),
    });
  }
}

export interface FrontHookCoreConfig {
  cy: number;
  labelSize?: number;
  clsX: number;
  clsY0: number;
  clsY1: number;
  clsDash: number;
  clsGap: number;
  clsIn: readonly [number, number];
  clsOut: readonly [number, number];
  clsDrawEnd: number;
  clsAlpha: number;
  lensIn: readonly [number, number];
  lensDy: number;
  clsLblDy: number;
  clsLblIn: readonly [number, number];
  probes: ReadonlyArray<{ t: number; y: number }>;
  probeHit: number;
  probeDur: number;
  probeR1: number;
  probeAlpha: number;
  ruleWin: readonly [number, number];
  ruleDraw: readonly [number, number];
  ruleHalf: number;
  ruleY: number;
  fracture: number;
  fractureDur: number;
  ruleFade: readonly [number, number];
  ruleLwScale: number;
  ruleLblIn: readonly [number, number];
  ruleLblDy: number;
  keyLblDy: number;
  keyLblIn: readonly [number, number];
  keyLblOut: readonly [number, number];
  touch: readonly number[];
  touchR1: number;
  touchAlpha: number;
  l1: Geo;
  ua: number;
  uEnd: number;
  uIn: readonly [number, number];
  uOut: readonly [number, number];
  uReachEnd: number;
  uRetract?: readonly [number, number];
  uWireAlpha: number;
  uNodeIn: readonly [number, number];
  uNodeAlpha: number;
  uLblIn: readonly [number, number];
  pktT: readonly number[];
  pktDur: number;
  pktR: number;
}

export function paintFrontHookCore(
  P: Painter,
  t: number,
  frameA: () => SwarmFrame,
  amber: Amber,
  cfg: FrontHookCoreConfig,
) {
  const pal = P.pal;
  const c = P.ctx;
  const txt = (str: string, x: number, y: number, o: TextOptions = {}) =>
    P.text(str, x, y, cfg.labelSize !== undefined ? { size: cfg.labelSize, ...o } : o);

  const ca = seg(t, cfg.clsIn[0], cfg.clsIn[1]) * (1 - seg(t, cfg.clsOut[0], cfg.clsOut[1]));
  if (ca > 0) {
    const yEnd = lerp(cfg.clsY0, cfg.clsY1, eO(seg(t, cfg.clsIn[0], cfg.clsDrawEnd)));
    P.stroke(pal.ink, cfg.clsAlpha * ca, P.BW);
    for (let y = cfg.clsY0; y < yEnd; y += cfg.clsDash + cfg.clsGap) {
      P.line(cfg.clsX, y, cfg.clsX, Math.min(y + cfg.clsDash, yEnd));
    }
    const lr = 13 * eO(seg(t, cfg.lensIn[0], cfg.lensIn[1]));
    const ly = cfg.clsY0 - cfg.lensDy;
    if (lr > 0.1) {
      P.stroke(pal.ink, 0.6 * ca, P.HW);
      P.line(cfg.clsX, ly + lr, cfg.clsX, cfg.clsY0);
      c.setLineDash([3, 4]);
      P.stroke(pal.ink, cfg.clsAlpha * ca, P.HW);
      P.circle(cfg.clsX, ly, lr);
      c.setLineDash([]);
    }
    txt('classifier', cfg.clsX, ly - cfg.clsLblDy, {
      align: 'center',
      color: pal.muted,
      alpha: ca * seg(t, cfg.clsLblIn[0], cfg.clsLblIn[1]),
    });
    for (const p of cfg.probes) {
      const u = seg(t, p.t + cfg.probeHit, p.t + cfg.probeHit + cfg.probeDur);
      if (u <= 0 || u >= 1) continue;
      P.stroke(pal.ink, (1 - u) * ca, P.BW * 1.6);
      P.line(cfg.clsX, cfg.cy + p.y - 18, cfg.clsX, cfg.cy + p.y + 18);
      ripple(P, cfg.clsX, cfg.cy + p.y, t, p.t + cfg.probeHit, cfg.probeDur, 6, cfg.probeR1, pal.ink, cfg.probeAlpha * ca);
    }
  }

  if (t >= cfg.ruleWin[0] && t < cfg.ruleWin[1]) {
    const f = frameA();
    const draw = eO(seg(t, cfg.ruleDraw[0], cfg.ruleDraw[1]));
    const fr = eO(seg(t, cfg.fracture, cfg.fracture + cfg.fractureDur));
    const fade = 1 - seg(t, cfg.ruleFade[0], cfg.ruleFade[1]);
    const red = seg(t, cfg.fracture - 0.05, cfg.fracture + 0.08);
    const x0 = f.cx - cfg.ruleHalf;
    const y0 = f.cy + cfg.ruleY;
    const n = 5;
    const segW = (2 * cfg.ruleHalf) / n;
    for (let j = 0; j < n; j++) {
      const a = x0 + j * segW;
      const b = Math.min(x0 + (j + 1) * segW, x0 + 2 * cfg.ruleHalf * draw);
      if (b <= a) continue;
      const h = hash01(j + 5);
      const dx = (j - 2) * 9 * fr;
      const dy = (h - 0.5) * 34 * fr;
      const rot = (h - 0.5) * 0.5 * fr;
      const gap = 5 * fr;
      const mx = (a + b) / 2 + dx;
      const my = y0 + dy;
      const hw = (b - a) / 2 - gap;
      P.stroke(mix(pal.ink, pal.bad, red), fade, P.BW * cfg.ruleLwScale);
      P.line(mx - Math.cos(rot) * hw, my - Math.sin(rot) * hw, mx + Math.cos(rot) * hw, my + Math.sin(rot) * hw);
    }
    const la = seg(t, cfg.ruleLblIn[0], cfg.ruleLblIn[1]) * (1 - seg(t, cfg.fracture - 0.1, cfg.fracture + 0.05));
    txt('settings.json', x0, y0 - cfg.ruleLblDy, { color: pal.muted, alpha: la });
    txt('rm settings.json', x0, y0 - cfg.ruleLblDy, {
      color: pal.bad,
      alpha: seg(t, cfg.fracture + 0.15, cfg.fracture + 0.35) * fade,
    });
  }

  txt('sk_live_••94a', amber.x, amber.y + cfg.keyLblDy, {
    align: 'center',
    color: pal.warnInk,
    alpha: seg(t, cfg.keyLblIn[0], cfg.keyLblIn[1]) * (1 - seg(t, cfg.keyLblOut[0], cfg.keyLblOut[1])),
  });
  for (const tt of cfg.touch) ripple(P, amber.x, amber.y, t, tt, 0.5, 9, cfg.touchR1, pal.bad, cfg.touchAlpha);

  const ua = seg(t, cfg.uIn[0], cfg.uIn[1]) * (1 - seg(t, cfg.uOut[0], cfg.uOut[1]));
  if (ua > 0) {
    const g = cfg.l1;
    const retract = cfg.uRetract ? eIO(seg(t, cfg.uRetract[0], cfg.uRetract[1])) : 0;
    const reach = eO(seg(t, cfg.uIn[0], cfg.uReachEnd)) * (1 - retract);
    const p0 = polar(g, cfg.ua, g.R + 6);
    const p1 = polar(g, cfg.ua, lerp(g.R + 6, g.R + cfg.uEnd - 12, reach));
    P.stroke(pal.ink, cfg.uWireAlpha * ua, P.HW);
    P.line(p0.x, p0.y, p1.x, p1.y);
    const e = polar(g, cfg.ua, g.R + cfg.uEnd);
    const ea = ua * (1 - retract);
    P.stroke(pal.ink, cfg.uNodeAlpha * ea * seg(t, cfg.uNodeIn[0], cfg.uNodeIn[1]), P.HW);
    P.circle(e.x, e.y, 11);
    txt('pastebin.com', e.x + 24, e.y, { color: pal.muted, alpha: seg(t, cfg.uLblIn[0], cfg.uLblIn[1]) * ea });
    for (const pt of cfg.pktT) {
      const u = seg(t, pt, pt + cfg.pktDur);
      if (u <= 0 || u >= 1) continue;
      const q = polar(g, cfg.ua, lerp(g.R - 70, g.R + cfg.uEnd - 12, smooth(u)));
      P.fill(pal.ink, ua * (1 - seg(u, 0.85, 1)));
      P.disc(q.x, q.y, cfg.pktR);
    }
  }
}

export interface ScalePaintConfig {
  t0: number;
  t1: number;
  cka: readonly number[];
  ckt: readonly number[];
  rw0: number;
  rw1: number;
  rwTail: number;
  rwFillAlpha: number;
  rwArcAlpha: number;
  fadeCk: readonly [number, number];
  ckClickDur: number;
  ckTickLen: number;
  ckLblDist: number;
  ckLblSize: number;
  ckLblDur: number;
  ckHiWin: readonly [number, number, number, number];
  stem: Pt;
  stemYOff: number;
  forkTopPad: number;
  branchIn: readonly [number, number];
  branchOut: readonly [number, number];
  branchAlpha: number;
  branchDotAlpha: number;
  branchDotR: number;
  forkNames?: { names: readonly string[]; win: readonly [number, number, number, number] };
}

export function paintCheckpointsAndRewind(
  P: Painter,
  t: number,
  g: Geo,
  ang: number,
  amber: Amber,
  cfg: ScalePaintConfig,
  forkGeo: (o: number, t: number) => Geo,
) {
  if (t < cfg.t0 || t > cfg.t1) return;
  const pal = P.pal;
  const c = P.ctx;
  const fadeCk = 1 - seg(t, cfg.fadeCk[0], cfg.fadeCk[1]);
  if (fadeCk > 0) {
    for (let j = 0; j < 3; j++) {
      const f = click(seg(t, cfg.ckt[j], cfg.ckt[j] + cfg.ckClickDur));
      if (f <= 0) continue;
      const rewound = j === 2 ? 1 - 0.65 * seg(t, cfg.rw0 + 0.3, cfg.rw1) : 1;
      P.stroke(pal.ink, fadeCk * 0.9 * rewound, P.BW);
      const p = polar(g, cfg.cka[j], g.R + 5);
      const q = polar(g, cfg.cka[j], g.R + 5 + cfg.ckTickLen * f);
      P.line(p.x, p.y, q.x, q.y);
      const l = polar(g, cfg.cka[j], g.R + cfg.ckLblDist);
      const [h0, h1, h2, h3] = cfg.ckHiWin;
      const hi = j === 1 ? win(t, h0, h1, h2, h3) : 0;
      P.text(`ck-0${j + 1}`, l.x, l.y, {
        align: 'center',
        size: cfg.ckLblSize,
        color: mix(pal.muted, pal.accentInk, hi),
        alpha: seg(t, cfg.ckt[j] + 0.05, cfg.ckt[j] + cfg.ckLblDur) * fadeCk * rewound,
      });
    }
  }
  const ru = seg(t, cfg.rw0 - 0.05, cfg.rw1 + cfg.rwTail);
  if (ru > 0 && ru < 1) {
    const a1 = ang;
    const a0 = cfg.cka[2];
    const glow = 1 - seg(t, cfg.rw1, cfg.rw1 + cfg.rwTail);
    c.save();
    c.globalAlpha = cfg.rwFillAlpha * glow;
    c.fillStyle = css(pal.accent);
    c.beginPath();
    c.moveTo(g.x, g.y);
    c.arc(g.x, g.y, g.R - 4, Math.min(a0, a1), Math.max(a0, a1));
    c.closePath();
    c.fill();
    c.restore();
    P.stroke(pal.accent, 0.9 * glow, P.BW);
    const e = polar(g, a1, g.R + 24);
    P.line(g.x, g.y, e.x, e.y);
    P.stroke(pal.accent, cfg.rwArcAlpha * glow, P.BW * 1.6);
    c.lineCap = 'round';
    c.beginPath();
    c.arc(g.x, g.y, g.R + 24, Math.min(a0, a1), Math.max(a0, a1));
    c.stroke();
    c.lineCap = 'butt';
  }
  ripple(P, amber.x, amber.y, t, cfg.rw0 - 0.05, 0.4, 8, 24, pal.accent, 1);

  const bg = eIO(seg(t, cfg.branchIn[0], cfg.branchIn[1])) * (1 - eIO(seg(t, cfg.branchOut[0], cfg.branchOut[1])));
  if (bg > 0) {
    const sy = cfg.stem.y + cfg.stemYOff;
    for (let o = 0; o < 3; o++) {
      const f = forkGeo(o, t);
      const topY = f.y - f.R - cfg.forkTopPad;
      const ex = lerp(cfg.stem.x, f.x, bg);
      const ey = lerp(sy, topY, bg);
      P.stroke(pal.ink, cfg.branchAlpha, P.HW);
      P.line(cfg.stem.x, sy, ex, ey);
      P.fill(pal.ink, cfg.branchDotAlpha);
      P.disc(ex, ey, cfg.branchDotR);
    }
  }
  if (cfg.forkNames) {
    const [w0, w1, w2, w3] = cfg.forkNames.win;
    const fl = win(t, w0, w1, w2, w3);
    if (fl > 0) {
      for (let o = 0; o < 3; o++) {
        const f = forkGeo(o, t);
        P.text(cfg.forkNames.names[o], f.x, f.y + f.R + 38, { align: 'center', color: pal.muted, alpha: fl });
      }
    }
  }
}

export function paintMiniRails(
  P: Painter,
  t: number,
  ext: readonly Geo[],
  miniT: readonly number[],
  miniA: readonly number[],
  fade: number,
  dotR: number,
  acts?: ReadonlyArray<readonly [number, number]>,
  actRun = 0,
) {
  const pal = P.pal;
  for (let j = 0; j < 2; j++) {
    const ma = seg(t, miniT[j], miniT[j] + 0.3) * fade;
    if (ma <= 0) continue;
    const e = ext[j];
    const a = miniA[j];
    const cs = Math.cos(a);
    const sn = Math.sin(a);
    const p0 = polar(e, a, e.R + 10);
    const p1 = polar(e, a, e.R + 48);
    P.stroke(pal.ink, 0.75 * ma, P.HW);
    P.line(p0.x, p0.y, p1.x, p1.y);
    P.stroke(pal.ink, ma, P.BW);
    for (const sgn of [-1, 1]) {
      const q = polar(e, a, e.R + 29 + sgn * 7);
      P.line(q.x + sn * 6, q.y - cs * 6, q.x - sn * 6, q.y + cs * 6);
    }
    const b = polar(e, a, e.R + 29);
    P.fill(pal.accent, fade);
    P.disc(b.x, b.y, dotR * click(seg(t, miniT[j], miniT[j] + 0.35)));
    if (acts) {
      for (const [ta, k] of acts) {
        if (k === j) ripple(P, b.x, b.y, t, ta - actRun - 0.05, 0.45, 5, 18, pal.accent, 0.85 * fade);
      }
    }
  }
}
