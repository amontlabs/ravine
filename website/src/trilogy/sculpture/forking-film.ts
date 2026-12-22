// What the overview and announcement films share: a computer that forks, takes extensions and folds into
// the mark, with the agents inside it. Each film gives its own times and places (FilmCut) and draws its
// own picture around them.
import {
  applyFaultAndFold,
  applyHookGesture,
  computeRewoundPhi,
  computeSepTimes,
  type FaultFoldConfig,
  type HookGestureConfig,
} from './beats';
import { eIO, seg, TAU, type Pt } from './math';
import { MARK_CORE, MARK_CORE_OFF, MARK_HALF, markSlots } from './mark';
import { MemBuf, SwarmBuf, lerpGeo, polar, track, type Amber, type Geo, type GeoKey } from './primitives';
import { NP, SwarmClock, evalSwarm, makeSeeds, type SwarmFrame } from './swarm';

/** Pixels per unit of the mark a film closes on (the Overhang r, 48 units across). */
export const MARK_S = 5.4;
export const MARK_R = MARK_HALF * MARK_S;

export interface FilmCut {
  /** Film time the agents' clock is tabulated to. */
  clockEnd: number;
  /** The agents' energy at film time t. */
  energy: (t: number) => number;
  /** Where the computer starts, and its moves from there. */
  home: Geo;
  homeKeys: readonly GeoKey[];
  /** Where it stands when it forks, and where the copies go. */
  forkFrom: Geo;
  forks: readonly Geo[];
  forkAt: number;
  merge: readonly [number, number];
  /** The second computer of the early beat. */
  secondComputer: readonly [number, number];
  checkpointAgents: number;
  extensions: readonly Geo[];
  extensionAt: readonly number[];
  extensionAgents: number;
  /** The closing fold: where the mark forms, and when the computers glide into it. */
  mark: Pt;
  glide: readonly [number, number];
  slotAt: number;
  /** Bearings of the two services. */
  gates: readonly number[];
  amberRadius: number;
  /** Agents in the blocked upload and in the crafted cluster. */
  streamAgents: number;
  slipAgents: number;
  hook: HookGestureConfig;
  fold: FaultFoldConfig;
}

export abstract class ForkingFilm {
  protected readonly seedsA = makeSeeds(7);
  protected readonly seedsB = makeSeeds(29);
  protected readonly seedsC = makeSeeds(53);
  private readonly clock: SwarmClock;
  protected readonly sw = [new SwarmBuf(), new SwarmBuf(), new SwarmBuf()];
  protected readonly mem = [new MemBuf(), new MemBuf(), new MemBuf()];
  protected readonly amber: Amber;
  protected readonly tmpX = new Float32Array(NP);
  protected readonly tmpY = new Float32Array(NP);
  protected readonly stream: Int16Array;
  protected readonly sepT: number[];
  protected calm = 1;
  protected claimAssign: Int16Array | null = null;
  private faultDist: Float32Array | null = null;
  private slots: [Float32Array, Float32Array, Uint8Array] | null = null;
  private slipMask: Uint8Array | null = null;
  protected field = 0;
  protected coreMix = 0;
  protected markAlpha = 0;
  protected surge: (Pt & { w: number }) | null = null;
  protected lean: { dx: number; dy: number; w: number } | null = null;
  protected lastMode: 'poster' | 'film' = 'poster';

  protected constructor(private readonly cut: FilmCut) {
    this.clock = new SwarmClock(cut.energy, cut.clockEnd);
    this.amber = { x: 0, y: 0, r: cut.amberRadius, a: 0, warm: 0, morph: 0 };
    // The blocked upload: agents picked by rank, queued in rank order.
    const byRank = Array.from({ length: NP }, (_, i) => i).sort((a, b) => this.seedsA.rank[a] - this.seedsA.rank[b]);
    this.stream = Int16Array.from(byRank.slice(180, 180 + cut.streamAgents));
    this.sepT = computeSepTimes(cut.forkAt, (o, t) => this.forkGeo(o, t));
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

  // ---------- clocks ----------
  protected phi(t: number) {
    const { rw0, rw1, ck1 } = this.cut.fold;
    return computeRewoundPhi(this.clock, t, rw0, rw1, ck1, this.calm);
  }

  protected flow(t: number) {
    return (0.04 + 0.028 * this.cut.energy(t)) * (this.calm < 1 ? 0.6 : 1);
  }

  // ---------- layouts ----------
  protected geoA(t: number): Geo {
    const { home, homeKeys, glide, mark } = this.cut;
    const g = track(home, homeKeys, t);
    const em = eIO(seg(t, glide[0], glide[1]));
    return em > 0 ? lerpGeo(g, { x: mark.x, y: mark.y, R: MARK_R }, em) : g;
  }

  /** Where each fork sits: the centre copy is the original computer; the others fold back into it. */
  protected forkGeo(o: number, t: number): Geo {
    if (o === 0) return this.geoA(t);
    const { forkAt, forkFrom, forks, merge } = this.cut;
    const base = track(forkFrom, [[forkAt, forkAt + 1, forks[0]]], t);
    const g = lerpGeo(base, forks[o], eIO(seg(t, forkAt + 0.15, forkAt + 1.35)));
    const mg = eIO(seg(t, merge[0], merge[1]));
    return mg > 0 ? lerpGeo(g, this.geoA(t), mg) : g;
  }

  protected extGeo(j: number, t: number): Geo {
    const { glide, mark, extensions } = this.cut;
    const em = eIO(seg(t, glide[0], glide[1]));
    if (em <= 0) return extensions[j];
    const core = { x: mark.x + MARK_CORE_OFF.x * MARK_S, y: mark.y + MARK_CORE_OFF.y * MARK_S };
    return lerpGeo(extensions[j], { x: core.x, y: core.y, R: (j === 0 ? 1.15 : 0.85) * MARK_CORE * MARK_S }, em);
  }

  protected memGeo(o: number, t: number): Geo {
    return o === 0 ? this.geoA(t) : this.extGeo(o - 1, t);
  }

  protected gate(g: Geo, j: number, extra = 0): Pt {
    return polar(g, this.cut.gates[j], g.R + extra);
  }

  // ---------- agents ----------
  /** The bounds computer `o`'s agents swim in at time t; `live` adds the offsets of a playing poster. */
  protected abstract frameFor(o: number, t: number, live?: boolean): SwarmFrame | null;

  private forking(t: number) {
    return t >= this.cut.forkAt && t < this.cut.merge[1];
  }

  protected seedsFor(o: number, t: number) {
    if (o === 0 || this.forking(t)) return this.seedsA;
    return o === 1 ? this.seedsB : this.seedsC;
  }

  protected visibleCount(o: number, t: number) {
    const { secondComputer, forkAt, checkpointAgents, extensionAgents } = this.cut;
    if (o === 0 || this.forking(t) || (t >= secondComputer[0] && t < secondComputer[1])) return NP;
    return t < forkAt ? checkpointAgents : extensionAgents;
  }

  protected basePositions(o: number, t: number, x: Float32Array, y: Float32Array) {
    const f = this.frameFor(o, t, false);
    if (!f) return false;
    evalSwarm(this.seedsFor(o, t), f, x, y);
    return true;
  }

  private faultDistances() {
    if (!this.faultDist) {
      const { fault0, faultP } = this.cut.fold;
      this.basePositions(0, fault0, this.tmpX, this.tmpY);
      const d = new Float32Array(NP);
      const fx = this.cut.forkFrom.x + faultP.x;
      const fy = this.cut.forkFrom.y + faultP.y;
      for (let i = 0; i < NP; i++) d[i] = Math.hypot(this.tmpX[i] - fx, this.tmpY[i] - fy);
      this.faultDist = d;
    }
    return this.faultDist;
  }

  /** Where each agent of the primary computer lands in the Overhang r lattice, in mark units. */
  private ringSlots() {
    if (!this.slots) {
      const { slotAt } = this.cut;
      this.basePositions(0, slotAt, this.tmpX, this.tmpY);
      const { tx, ty, part } = markSlots(this.tmpX, this.tmpY, this.visibleCount(0, slotAt));
      this.slots = [tx, ty, part];
    }
    return this.slots;
  }

  /** The crafted cluster: the agents nearest the front, level with the gap, when it forms (none of the probes). */
  private slipAgents() {
    if (!this.slipMask) {
      const { slipT0, cy, slipY, probes } = this.cut.hook;
      this.basePositions(0, slipT0, this.tmpX, this.tmpY);
      const rank = this.seedsA.rank;
      const pool = Array.from({ length: NP }, (_, i) => i).filter(
        (i) => Math.abs(this.tmpY[i] - (cy + slipY)) < 120 && !probes.some((p) => rank[i] >= p.lo && rank[i] < p.hi),
      );
      pool.sort((a, b) => this.tmpX[b] - this.tmpX[a]);
      const m = new Uint8Array(NP);
      for (const i of pool.slice(0, this.cut.slipAgents)) m[i] = 1;
      this.slipMask = m;
    }
    return this.slipMask;
  }

  // ---------- composition ----------
  /** Clears the frame's buffers before time t is composed into them. */
  protected resetFrame(t: number) {
    for (const m of this.mem) m.reset(t);
    for (const s of this.sw) {
      s.on = false;
      s.alpha = 1;
      s.uniform = 0;
    }
    const am = this.amber;
    am.a = 0;
    am.r = this.cut.amberRadius;
    am.x = 0;
    am.y = 0;
    am.warm = 0;
    am.morph = 0;
  }

  /** Gives each computer's agents their bounds, seeds and number. */
  protected placeSwarms(t: number) {
    for (let o = 0; o < 3; o++) {
      const s = this.sw[o];
      // Once condensed into the arcs of the mark, the agents are the mark itself.
      const f = t < this.cut.fold.swarmEnd ? this.frameFor(o, t) : null;
      if (!f) continue;
      s.on = true;
      s.frame = f;
      s.seeds = this.seedsFor(o, t);
      s.col.fill(0);
      const n = this.visibleCount(o, t);
      if (n >= NP) s.size.fill(1);
      else for (let i = 0; i < NP; i++) s.size[i] = i < n ? 1 : 0;
    }
  }

  /** The boundaries of the forks and of the extensions. */
  protected composeSatellites(t: number) {
    const { merge, extensionAt } = this.cut;
    if (this.forking(t)) {
      for (let o = 1; o < 3; o++) {
        const m = this.mem[o];
        m.on = true;
        m.set(this.forkGeo(o, t));
        m.alpha = 1 - seg(t, merge[0] + 0.5, merge[1]);
      }
    }
    for (let j = 0; j < 2; j++) {
      if (t < extensionAt[j]) continue;
      const s = TAU * eIO(seg(t, extensionAt[j], extensionAt[j] + 0.8));
      if (s <= 1e-3) continue;
      const m = this.mem[j + 1];
      m.on = true;
      m.set(this.extGeo(j, t));
      m.start = Math.PI - s / 2;
      m.sweep = s;
      this.styleExtension(m, j, t);
    }
  }

  /** What a film adds to extension `j`'s boundary once it is drawn. */
  protected styleExtension(_m: MemBuf, _j: number, _t: number) {}

  // ---------- gestures ----------
  protected gestureHook(t: number) {
    applyHookGesture(this.sw[0], this.seedsA, t, this.cut.hook, () => this.slipAgents(), this.surge);
  }

  protected gestureScale(t: number) {
    this.coreMix = applyFaultAndFold(
      this.sw,
      this.seedsA,
      t,
      this.cut.fold,
      () => this.faultDistances(),
      () => this.ringSlots(),
      (o, tt) => this.memGeo(o, tt),
    );
  }
}
