import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { dirname, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { transformWithOxc } from 'vite';
import { afterAll, describe, expect, it } from 'vitest';
import { createArchitectureSculpture } from './architecture';
import { createOverviewSculpture } from './overview';
import { Painter } from './paint';
import type { SculptureFilm } from './stage';
import { readPalette } from './tokens';

const noopGradient = { addColorStop() {} };
const HERO_SKIP = { skipHero: true } as const;

function makeMockCtx() {
  const ctx = {
    canvas: { width: 1920, height: 1080 },
    font: '',
    textAlign: 'left',
    textBaseline: 'middle',
    globalAlpha: 1,
    globalCompositeOperation: 'source-over',
    fillStyle: '',
    strokeStyle: '',
    lineWidth: 1,
    lineCap: 'butt',
    lineJoin: 'round',
    letterSpacing: '0em',
    setTransform() {},
    translate() {},
    scale() {},
    rotate() {},
    clearRect() {},
    save() {},
    restore() {},
    beginPath() {},
    closePath() {},
    moveTo() {},
    lineTo() {},
    bezierCurveTo() {},
    quadraticCurveTo() {},
    arc() {},
    ellipse() {},
    rect() {},
    roundRect() {},
    clip() {},
    stroke() {},
    fill() {},
    fillRect() {},
    strokeRect() {},
    setLineDash() {},
    strokeText() {},
    fillText() {},
    measureText(s: string) {
      return { width: s.length * 12 };
    },
    createLinearGradient() {
      return noopGradient;
    },
    drawImage() {},
  } as unknown as CanvasRenderingContext2D;
  return ctx;
}

function meanVisibleDisp(
  aX: Float32Array,
  aY: Float32Array,
  aSz: Float32Array,
  bX: Float32Array,
  bY: Float32Array,
  bSz: Float32Array,
) {
  let sum = 0;
  let visible = 0;
  for (let i = 0; i < aX.length; i++) {
    if (aSz[i] <= 0.01 && bSz[i] <= 0.01) continue;
    const dx = bX[i] - aX[i];
    const dy = bY[i] - aY[i];
    sum += Math.sqrt(dx * dx + dy * dy);
    visible++;
  }
  return visible > 0 ? sum / visible : 0;
}

function copySwarm(
  sw: { x: Float32Array; y: Float32Array; size: Float32Array },
  buf: { x: Float32Array; y: Float32Array; size: Float32Array } | null,
) {
  if (!buf || buf.x.length !== sw.x.length) {
    return { x: new Float32Array(sw.x), y: new Float32Array(sw.y), size: new Float32Array(sw.size) };
  }
  buf.x.set(sw.x);
  buf.y.set(sw.y);
  buf.size.set(sw.size);
  return buf;
}

function measureWorstJump(film: SculptureFilm, steps: Array<[number, number]>) {
  const pal = readPalette('dark');
  const painter = new Painter(makeMockCtx());
  let prev: { x: Float32Array; y: Float32Array; size: Float32Array } | null = null;
  let hasPrev = false;
  let worstMean = 0;
  let worstT = 0;

  for (const [rawT, motionT] of steps) {
    painter.begin(pal, 1, 1);
    film.draw(painter, rawT, null, motionT, HERO_SKIP);
    const sw = film.capturePose?.().swarm;
    if (!sw) {
      hasPrev = false;
      continue;
    }
    if (hasPrev && prev) {
      const mean = meanVisibleDisp(prev.x, prev.y, prev.size, sw.x, sw.y, sw.size);
      if (mean > worstMean) {
        worstMean = mean;
        worstT = rawT;
      }
    }
    prev = copySwarm(sw, prev);
    hasPrev = true;
  }
  return { worstMean, worstT };
}

type FilmKind = 'overview' | 'architecture';

type WorkerJobPayload =
  | { kind: 'coarse'; film: FilmKind; times: number[] }
  | { kind: 'fine'; film: FilmKind; windows: Array<[number, number]> }
  | { kind: 'pause'; film: FilmKind; pauseAt: number; pauseDur: number };

type WorkerJob = WorkerJobPayload & { id: number };

type WorkerReply =
  | { id: number; ok: true; suspects?: Array<[number, number]>; worstFine?: number; worstT?: number; jump?: number }
  | { id: number; ok: false; error: string };

const WORKER_SCRIPT = `
import { registerHooks } from 'node:module';
import { existsSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';

const sources = workerData.sources;
registerHooks({
  resolve(specifier, context, nextResolve) {
    if ((specifier.startsWith('./') || specifier.startsWith('../')) && !/\\.[a-z]+$/i.test(specifier) && context.parentURL?.startsWith('file:')) {
      const base = resolve(dirname(fileURLToPath(context.parentURL)), specifier);
      const url = pathToFileURL(base + '.ts').href;
      if (sources.has(url) || existsSync(base + '.ts')) return { url, shortCircuit: true };
    }
    return nextResolve(specifier, context);
  },
  load(url, context, nextLoad) {
    const code = sources.get(url);
    if (code !== undefined) return { format: 'module', source: code, shortCircuit: true };
    return nextLoad(url, context);
  },
});

const [{ Painter }, { readPalette }] = await Promise.all([
  import(workerData.paintUrl),
  import(workerData.tokensUrl),
]);

const pal = readPalette('dark');
const noopGradient = { addColorStop() {} };
const HERO_SKIP = { skipHero: true };

function makeMockCtx() {
  return {
    canvas: { width: 1920, height: 1080 },
    font: '',
    textAlign: 'left',
    textBaseline: 'middle',
    globalAlpha: 1,
    globalCompositeOperation: 'source-over',
    fillStyle: '',
    strokeStyle: '',
    lineWidth: 1,
    lineCap: 'butt',
    lineJoin: 'round',
    letterSpacing: '0em',
    setTransform() {},
    translate() {},
    scale() {},
    rotate() {},
    clearRect() {},
    save() {},
    restore() {},
    beginPath() {},
    closePath() {},
    moveTo() {},
    lineTo() {},
    bezierCurveTo() {},
    quadraticCurveTo() {},
    arc() {},
    ellipse() {},
    rect() {},
    roundRect() {},
    clip() {},
    stroke() {},
    fill() {},
    fillRect() {},
    strokeRect() {},
    setLineDash() {},
    strokeText() {},
    fillText() {},
    measureText(s) { return { width: s.length * 12 }; },
    createLinearGradient() { return noopGradient; },
    drawImage() {},
  };
}

class NoopPainter extends Painter {
  stroke() {}
  fill() {}
  line() {}
  disc() {}
  circle() {}
  font() {}
  text() {}
  flipText() {}
  typeText() {}
  check() {}
  seal() {}
  ring() {}
}

const painter = new NoopPainter(makeMockCtx());
const filmCache = new Map();
const factoryCache = new Map();

async function getFactory(kind) {
  let factory = factoryCache.get(kind);
  if (factory) return factory;
  if (kind === 'overview') {
    const mod = await import(workerData.overviewUrl);
    factory = () => mod.createOverviewSculpture({ theme: 'dark', exportMode: false });
  } else {
    const mod = await import(workerData.archUrl);
    factory = () => mod.createArchitectureSculpture({ theme: 'dark', exportMode: false });
  }
  factoryCache.set(kind, factory);
  return factory;
}

async function getReusableFilm(kind) {
  let film = filmCache.get(kind);
  if (!film) {
    const factory = await getFactory(kind);
    film = factory();
    filmCache.set(kind, film);
  }
  return film;
}

function meanVisibleDisp(aX, aY, aSz, bX, bY, bSz) {
  let sum = 0;
  let visible = 0;
  for (let i = 0; i < aX.length; i++) {
    if (aSz[i] <= 0.01 && bSz[i] <= 0.01) continue;
    const dx = bX[i] - aX[i];
    const dy = bY[i] - aY[i];
    sum += Math.sqrt(dx * dx + dy * dy);
    visible++;
  }
  return visible > 0 ? sum / visible : 0;
}

function copySwarm(sw, buf) {
  if (!buf || buf.x.length !== sw.x.length) {
    return { x: new Float32Array(sw.x), y: new Float32Array(sw.y), size: new Float32Array(sw.size) };
  }
  buf.x.set(sw.x);
  buf.y.set(sw.y);
  buf.size.set(sw.size);
  return buf;
}

parentPort.on('message', async (job) => {
  try {
    if (job.kind === 'coarse') {
      const film = await getReusableFilm(job.film);
      let prevT = 0;
      let prev = null;
      let hasPrev = false;
      const suspects = [];
      for (let i = 0; i < job.times.length; i++) {
        const r = job.times[i];
        painter.begin(pal, 1, 1);
        film.draw(painter, r, null, r, HERO_SKIP);
        const sw = film.capturePose?.().swarm;
        if (!sw) {
          hasPrev = false;
          prevT = r;
          continue;
        }
        if (hasPrev && prev && meanVisibleDisp(prev.x, prev.y, prev.size, sw.x, sw.y, sw.size) > 20) {
          suspects.push([prevT, r]);
        }
        prev = copySwarm(sw, prev);
        hasPrev = true;
        prevT = r;
      }
      parentPort.postMessage({ id: job.id, ok: true, suspects });
    } else if (job.kind === 'fine') {
      const film = await getReusableFilm(job.film);
      let worstFine = 0;
      let worstT = 0;
      let finePrev = null;
      for (const [a, b] of job.windows) {
        let hasFinePrev = false;
        for (let r = a; r <= b; r += 0.002) {
          painter.begin(pal, 1, 1);
          film.draw(painter, r, null, r, HERO_SKIP);
          const sw = film.capturePose?.().swarm;
          if (sw && hasFinePrev && finePrev) {
            const d = meanVisibleDisp(finePrev.x, finePrev.y, finePrev.size, sw.x, sw.y, sw.size);
            if (d > worstFine) {
              worstFine = d;
              worstT = r;
            }
          }
          if (sw) {
            finePrev = copySwarm(sw, finePrev);
            hasFinePrev = true;
          }
        }
      }
      parentPort.postMessage({ id: job.id, ok: true, worstFine, worstT });
    } else if (job.kind === 'pause') {
      const factory = await getFactory(job.film);
      const film = factory();
      const { pauseAt, pauseDur } = job;
      for (let r = Math.max(0, pauseAt - 1.0); r <= pauseAt; r += 1 / 60) {
        painter.begin(pal, 1, 1);
        film.draw(painter, r, null, r, HERO_SKIP);
      }
      for (let a = 1 / 60; a <= pauseDur; a += 1 / 60) {
        painter.begin(pal, 1, 1);
        film.draw(painter, pauseAt, null, pauseAt + a, HERO_SKIP);
      }
      const before = film.capturePose?.().swarm;
      let prev = copySwarm(before, null);
      let worst = 0;
      for (let k = 1; k <= 10; k++) {
        const r = pauseAt + k / 60;
        painter.begin(pal, 1, 1);
        film.draw(painter, r, null, r + pauseDur, HERO_SKIP);
        const sw = film.capturePose?.().swarm;
        worst = Math.max(worst, meanVisibleDisp(prev.x, prev.y, prev.size, sw.x, sw.y, sw.size));
        prev = copySwarm(sw, prev);
      }
      parentPort.postMessage({ id: job.id, ok: true, jump: worst });
    }
  } catch (err) {
    parentPort.postMessage({ id: job.id, ok: false, error: err instanceof Error ? err.stack ?? err.message : String(err) });
  }
});
`;

class ContinuityPool {
  private readonly workers: Worker[];
  private readonly live: Set<Worker>;
  private readonly idle: Worker[] = [];
  private readonly queue: Array<{ job: WorkerJob; resolve: (r: WorkerReply) => void; reject: (e: unknown) => void }> = [];
  private readonly inflight = new Map<number, { worker: Worker; resolve: (r: WorkerReply) => void; reject: (e: unknown) => void }>();
  private closed = false;
  private fatalError: Error | null = null;
  private closePromise: Promise<void> | null = null;
  private nextId = 1;

  constructor(workers: Worker[]) {
    this.workers = workers;
    this.live = new Set(workers);
    for (const w of workers) {
      this.idle.push(w);
      w.on('message', (reply: WorkerReply) => {
        const entry = this.inflight.get(reply.id);
        if (!entry) return;
        this.inflight.delete(reply.id);
        if (!this.closed && this.live.has(entry.worker)) {
          this.idle.push(entry.worker);
          this.drain();
        }
        if (reply.ok) entry.resolve(reply);
        else entry.reject(new Error(reply.error));
      });
      w.on('error', (err) => {
        const error = err instanceof Error ? err : new Error(String(err));
        this.failWorker(w, error);
      });
      w.on('exit', (code) => {
        this.failWorker(w, new Error(`continuity worker exited unexpectedly with code ${code}`));
      });
    }
  }

  get size() {
    return this.workers.length;
  }

  run(job: WorkerJobPayload): Promise<WorkerReply> {
    if (this.closed) {
      return Promise.reject(new Error('continuity pool is closed'));
    }
    if (this.live.size === 0) {
      return Promise.reject(this.fatalError ?? new Error('continuity pool has no live workers'));
    }
    return new Promise((resolve, reject) => {
      const fullJob: WorkerJob = { ...job, id: this.nextId++ };
      this.queue.push({ job: fullJob, resolve, reject });
      this.drain();
    });
  }

  private failWorker(w: Worker, error: Error) {
    this.live.delete(w);
    const idx = this.idle.indexOf(w);
    if (idx !== -1) this.idle.splice(idx, 1);
    if (this.closed) return;
    if (!this.fatalError) this.fatalError = error;
    for (const [id, entry] of this.inflight) {
      if (entry.worker === w) {
        this.inflight.delete(id);
        entry.reject(error);
      }
    }
    if (this.live.size === 0) {
      this.rejectQueued(this.fatalError);
    }
  }

  private rejectQueued(error: Error) {
    while (this.queue.length > 0) {
      const pending = this.queue.shift()!;
      pending.reject(error);
    }
  }

  private drain() {
    if (this.closed) return;
    while (this.idle.length > 0 && this.queue.length > 0) {
      const worker = this.idle.pop()!;
      if (!this.live.has(worker)) continue;
      const next = this.queue.shift()!;
      this.inflight.set(next.job.id, { worker, resolve: next.resolve, reject: next.reject });
      try {
        worker.postMessage(next.job);
      } catch (err) {
        const error = err instanceof Error ? err : new Error(String(err));
        this.failWorker(worker, error);
      }
    }
    if (this.live.size === 0 && this.queue.length > 0) {
      this.rejectQueued(this.fatalError ?? new Error('continuity pool has no live workers'));
    }
  }

  close(): Promise<void> {
    if (this.closePromise) return this.closePromise;
    this.closed = true;
    this.idle.length = 0;
    this.live.clear();
    const closeErr = new Error('continuity pool closed');
    this.rejectQueued(closeErr);
    for (const [id, entry] of this.inflight) {
      this.inflight.delete(id);
      entry.reject(closeErr);
    }
    this.closePromise = Promise.allSettled(this.workers.map((w) => w.terminate())).then(() => undefined);
    return this.closePromise;
  }
}

let poolPromise: Promise<ContinuityPool> | null = null;

async function getPool(): Promise<ContinuityPool> {
  if (!poolPromise) {
    poolPromise = (async () => {
      const dir = dirname(fileURLToPath(import.meta.url));
      const sources = new Map<string, string>();
      const entries = readdirSync(dir).filter((f) => f.endsWith('.ts') && !f.endsWith('.test.ts') && f !== 'announcement.ts');
      const typesPath = resolve(dir, '..', 'types.ts');
      const filePaths = entries.map((f) => resolve(dir, f));
      if (existsSync(typesPath)) filePaths.push(typesPath);
      await Promise.all(
        filePaths.map(async (full) => {
          const res = await transformWithOxc(readFileSync(full, 'utf8'), full, { lang: 'ts' });
          sources.set(pathToFileURL(full).href, res.code);
        }),
      );
      const count = Math.min(6, Math.max(2, availableParallelism() - 1));
      const workerData = {
        sources,
        paintUrl: pathToFileURL(resolve(dir, 'paint.ts')).href,
        tokensUrl: pathToFileURL(resolve(dir, 'tokens.ts')).href,
        overviewUrl: pathToFileURL(resolve(dir, 'overview.ts')).href,
        archUrl: pathToFileURL(resolve(dir, 'architecture.ts')).href,
      };
      const workers: Worker[] = [];
      try {
        for (let i = 0; i < count; i++) {
          workers.push(new Worker(WORKER_SCRIPT, { eval: true, workerData }));
        }
      } catch (err) {
        await Promise.allSettled(workers.map((w) => w.terminate()));
        throw err;
      }
      return new ContinuityPool(workers);
    })();
  }
  return poolPromise;
}

afterAll(async () => {
  const current = poolPromise;
  if (!current) return;
  try {
    const pool = await current.catch(() => null);
    await pool?.close();
  } finally {
    poolPromise = null;
  }
});

/**
 * Walks a film in monotonic chunks across worker threads, refining any fast interval down to 2 ms
 * substeps so real step discontinuities (which do not shrink with dt) are caught quickly while
 * smooth fast pans and spring surges pass cleanly.
 */
async function measureWorstDiscontinuity(film: FilmKind, endT: number, coarseDt = 1 / 20) {
  const pool = await getPool();
  const times: number[] = [];
  for (let r = 0; r <= endT; r += coarseDt) times.push(r);

  const chunks = Math.min(pool.size, Math.max(1, Math.floor(times.length / 250)));
  const chunkRanges: number[][] = [];
  for (let c = 0; c < chunks; c++) {
    const startIdx = Math.floor((c * (times.length - 1)) / chunks);
    const endIdx = Math.floor(((c + 1) * (times.length - 1)) / chunks);
    chunkRanges.push(times.slice(startIdx, endIdx + 1));
  }

  const coarseReplies = await Promise.all(
    chunkRanges.map((slice) => pool.run({ kind: 'coarse', film, times: slice })),
  );
  const rawSuspects: Array<[number, number]> = [];
  for (const rep of coarseReplies) {
    if (rep.ok && rep.suspects) rawSuspects.push(...rep.suspects);
  }

  const merged: Array<[number, number]> = [];
  for (const [a, b] of rawSuspects) {
    const last = merged[merged.length - 1];
    if (last && a <= last[1] + coarseDt) last[1] = b;
    else merged.push([a, b]);
  }

  let worstFine = 0;
  let worstT = 0;
  if (merged.length === 0) return { worstFine, worstT };

  const fineReplies = await Promise.all(
    merged.map((win) => pool.run({ kind: 'fine', film, windows: [win] })),
  );
  for (const rep of fineReplies) {
    if (rep.ok && (rep.worstFine ?? 0) > worstFine) {
      worstFine = rep.worstFine!;
      worstT = rep.worstT!;
    }
  }
  return { worstFine, worstT };
}

async function measurePauseResumeJumps(film: FilmKind, pauseAts: readonly number[], pauseDur = 2.0) {
  const pool = await getPool();
  const replies = await Promise.all(
    pauseAts.map((pauseAt) => pool.run({ kind: 'pause', film, pauseAt, pauseDur })),
  );
  return replies.map((rep, idx) => ({ pauseAt: pauseAts[idx], jump: rep.ok ? (rep.jump ?? 0) : 0 }));
}

describe('sculpture live motion continuity', () => {
  it.concurrent('overview has no particle jump during continuous playback across the circle split (31s..38s)', () => {
    const film = createOverviewSculpture({ theme: 'dark', exportMode: false });
    const steps: Array<[number, number]> = [];
    for (let r = 31.0; r <= 38.0; r += 1 / 60) steps.push([r, r]);
    const { worstMean, worstT } = measureWorstJump(film, steps);
    expect(worstMean, `jump of ${worstMean.toFixed(1)}px at rawT=${worstT.toFixed(3)}s`).toBeLessThan(12);
  });

  it.concurrent('overview has no step discontinuities across the full film during continuous playback', async () => {
    const { worstFine, worstT } = await measureWorstDiscontinuity('overview', 155.0);
    expect(worstFine, `2ms jump of ${worstFine.toFixed(1)}px at rawT=${worstT.toFixed(3)}s`).toBeLessThan(8);
  });

  it.concurrent('overview keeps animating smoothly across pause and resume without flashing', async () => {
    const results = await measurePauseResumeJumps('overview', [35.4, 40.0, 125.5]);
    for (const { pauseAt, jump } of results) {
      expect(jump, `pause/resume jump of ${jump.toFixed(1)}px at pauseAt=${pauseAt}s`).toBeLessThan(12);
    }
  });

  it.concurrent('architecture has no step discontinuities or pause/resume flashes', async () => {
    const [{ worstFine, worstT }, pauseResults] = await Promise.all([
      measureWorstDiscontinuity('architecture', 250.0, 1 / 20),
      measurePauseResumeJumps('architecture', [50.0, 76.5, 187.0]),
    ]);
    expect(worstFine, `arch 2ms jump of ${worstFine.toFixed(1)}px at rawT=${worstT.toFixed(3)}s`).toBeLessThan(8);
    for (const { pauseAt, jump } of pauseResults) {
      expect(jump, `arch pause/resume jump of ${jump.toFixed(1)}px at pauseAt=${pauseAt}s`).toBeLessThan(12);
    }
  });

  it.concurrent('captures the closing Overhang r mark cleanly at the end of both films for seamless seek/tab morphs', () => {
    const pal = readPalette('dark');
    const painter = new Painter(makeMockCtx());

    const ov = createOverviewSculpture({ theme: 'dark', exportMode: false });
    painter.begin(pal, 1, 1);
    ov.draw(painter, 158.5, null, 158.5);
    const ovPose = ov.capturePose?.();
    expect(ovPose?.mark, 'overview closing pose should capture mark').toBeTruthy();
    expect(ovPose?.mark?.alpha).toBeGreaterThan(0.99);
    expect(ovPose?.amber, 'overview dissolved control bead should not emit a ghost amber dot').toBeNull();

    const arch = createArchitectureSculpture({ theme: 'dark', exportMode: false });
    painter.begin(pal, 1, 1);
    arch.draw(painter, 256.5, null, 256.5);
    const archPose = arch.capturePose?.();
    expect(archPose?.mark, 'architecture closing pose should capture mark').toBeTruthy();
    expect(archPose?.mark?.alpha).toBeGreaterThan(0.99);
  });
});

describe('ContinuityPool lifecycle', () => {
  it('rejects inflight, queued, and subsequent jobs cleanly if all workers exit unexpectedly', async () => {
    const crashWorker = new Worker(
      "import('node:worker_threads').then(({ parentPort }) => parentPort.once('message', () => process.exit(1)))",
      { eval: true },
    );
    const pool = new ContinuityPool([crashWorker]);
    try {
      const inflightResult = expect(pool.run({ kind: 'coarse', film: 'overview', times: [0] })).rejects.toThrow(
        /exited unexpectedly with code 1/,
      );
      const queuedResult = expect(pool.run({ kind: 'coarse', film: 'overview', times: [1] })).rejects.toThrow(
        /exited unexpectedly with code 1/,
      );
      await Promise.all([inflightResult, queuedResult]);
      await expect(pool.run({ kind: 'coarse', film: 'overview', times: [2] })).rejects.toThrow(
        /exited unexpectedly with code 1/,
      );
    } finally {
      await pool.close();
    }
  });

  it('captures worker error event and rejects queued and subsequent jobs without hanging', async () => {
    const errorWorker = new Worker(
      "import('node:worker_threads').then(({ parentPort }) => parentPort.once('message', () => { throw new Error('worker boom'); }))",
      { eval: true },
    );
    const pool = new ContinuityPool([errorWorker]);
    try {
      const inflightResult = expect(pool.run({ kind: 'coarse', film: 'overview', times: [0] })).rejects.toThrow(
        /worker boom/,
      );
      const queuedResult = expect(pool.run({ kind: 'coarse', film: 'overview', times: [1] })).rejects.toThrow(
        /worker boom/,
      );
      await Promise.all([inflightResult, queuedResult]);
      await expect(pool.run({ kind: 'coarse', film: 'overview', times: [2] })).rejects.toThrow(/worker boom/);
    } finally {
      await pool.close();
    }
  });

  it('rejects pending inflight and queued jobs when closed', async () => {
    const hangingWorker = new Worker('setInterval(() => {}, 1000)', { eval: true });
    const pool = new ContinuityPool([hangingWorker]);
    const inflightResult = expect(pool.run({ kind: 'coarse', film: 'overview', times: [0] })).rejects.toThrow(
      /continuity pool closed/,
    );
    const queuedResult = expect(pool.run({ kind: 'coarse', film: 'overview', times: [1] })).rejects.toThrow(
      /continuity pool closed/,
    );
    await pool.close();
    await Promise.all([inflightResult, queuedResult]);
    await expect(pool.run({ kind: 'coarse', film: 'overview', times: [2] })).rejects.toThrow(
      /continuity pool is closed/,
    );
  });
});
