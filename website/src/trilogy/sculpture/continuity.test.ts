import { describe, expect, it } from 'vitest';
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
    sum += Math.hypot(bX[i] - aX[i], bY[i] - aY[i]);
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

/**
 * Walks a film in a single monotonic pass, refining any fast interval down to 2 ms substeps
 * so real step discontinuities (which do not shrink with dt) are caught quickly while smooth
 * fast pans and spring surges pass cleanly.
 */
function measureWorstDiscontinuity(createFilm: () => SculptureFilm, endT: number, coarseDt = 1 / 20) {
  const pal = readPalette('dark');
  const painter = new Painter(makeMockCtx());
  const film = createFilm();
  let prevT = 0;
  let prev: { x: Float32Array; y: Float32Array; size: Float32Array } | null = null;
  let hasPrev = false;
  const rawSuspects: Array<[number, number]> = [];

  for (let r = 0; r <= endT; r += coarseDt) {
    painter.begin(pal, 1, 1);
    film.draw(painter, r, null, r, HERO_SKIP);
    const sw = film.capturePose?.().swarm;
    if (!sw) {
      hasPrev = false;
      prevT = r;
      continue;
    }
    if (hasPrev && prev && meanVisibleDisp(prev.x, prev.y, prev.size, sw.x, sw.y, sw.size) > 20) {
      rawSuspects.push([prevT, r]);
    }
    prev = copySwarm(sw, prev);
    hasPrev = true;
    prevT = r;
  }

  // Merge adjacent suspect windows so one single monotonic pass refines all of them in < 300 ms.
  const merged: Array<[number, number]> = [];
  for (const [a, b] of rawSuspects) {
    const last = merged[merged.length - 1];
    if (last && a <= last[1] + coarseDt) last[1] = b;
    else merged.push([a, b]);
  }

  let worstFine = 0;
  let worstT = 0;
  if (merged.length === 0) return { worstFine, worstT };

  const f = createFilm();
  let cursor = 0;
  let finePrev: { x: Float32Array; y: Float32Array; size: Float32Array } | null = null;
  for (const [a, b] of merged) {
    for (let r = cursor; r < a; r += 0.2) {
      painter.begin(pal, 1, 1);
      f.draw(painter, r, null, r, HERO_SKIP);
    }
    let hasFinePrev = false;
    for (let r = a; r <= b; r += 0.002) {
      painter.begin(pal, 1, 1);
      f.draw(painter, r, null, r, HERO_SKIP);
      const sw = f.capturePose?.().swarm;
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
    cursor = b + 0.2;
  }
  return { worstFine, worstT };
}

function measurePauseResumeJump(film: SculptureFilm, pauseAt: number, pauseDur = 2.0) {
  const pal = readPalette('dark');
  const painter = new Painter(makeMockCtx());
  for (let r = Math.max(0, pauseAt - 1.0); r <= pauseAt; r += 1 / 60) {
    painter.begin(pal, 1, 1);
    film.draw(painter, r, null, r, HERO_SKIP);
  }
  for (let a = 1 / 60; a <= pauseDur; a += 1 / 60) {
    painter.begin(pal, 1, 1);
    film.draw(painter, pauseAt, null, pauseAt + a, HERO_SKIP);
  }
  const before = film.capturePose?.().swarm;
  let prev = copySwarm(before!, null);
  let worst = 0;
  for (let k = 1; k <= 10; k++) {
    const r = pauseAt + k / 60;
    painter.begin(pal, 1, 1);
    film.draw(painter, r, null, r + pauseDur, HERO_SKIP);
    const sw = film.capturePose?.().swarm!;
    worst = Math.max(worst, meanVisibleDisp(prev.x, prev.y, prev.size, sw.x, sw.y, sw.size));
    prev = copySwarm(sw, prev);
  }
  return worst;
}

describe('sculpture live motion continuity', () => {
  it('overview has no particle jump during continuous playback across the circle split (31s..38s)', () => {
    const film = createOverviewSculpture({ theme: 'dark', exportMode: false });
    const steps: Array<[number, number]> = [];
    for (let r = 31.0; r <= 38.0; r += 1 / 60) steps.push([r, r]);
    const { worstMean, worstT } = measureWorstJump(film, steps);
    expect(worstMean, `jump of ${worstMean.toFixed(1)}px at rawT=${worstT.toFixed(3)}s`).toBeLessThan(12);
  });

  it('overview has no step discontinuities across the full film during continuous playback', () => {
    const { worstFine, worstT } = measureWorstDiscontinuity(
      () => createOverviewSculpture({ theme: 'dark', exportMode: false }),
      155.0,
    );
    expect(worstFine, `2ms jump of ${worstFine.toFixed(1)}px at rawT=${worstT.toFixed(3)}s`).toBeLessThan(8);
  });

  it('overview keeps animating smoothly across pause and resume without flashing', () => {
    for (const pauseAt of [35.4, 40.0, 125.5]) {
      const film = createOverviewSculpture({ theme: 'dark', exportMode: false });
      const jump = measurePauseResumeJump(film, pauseAt);
      expect(jump, `pause/resume jump of ${jump.toFixed(1)}px at pauseAt=${pauseAt}s`).toBeLessThan(12);
    }
  });

  it('architecture has no step discontinuities or pause/resume flashes', () => {
    const { worstFine, worstT } = measureWorstDiscontinuity(
      () => createArchitectureSculpture({ theme: 'dark', exportMode: false }),
      250.0,
      1 / 20,
    );
    expect(worstFine, `arch 2ms jump of ${worstFine.toFixed(1)}px at rawT=${worstT.toFixed(3)}s`).toBeLessThan(8);

    for (const pauseAt of [50.0, 76.5, 187.0]) {
      const film = createArchitectureSculpture({ theme: 'dark', exportMode: false });
      const jump = measurePauseResumeJump(film, pauseAt);
      expect(jump, `arch pause/resume jump of ${jump.toFixed(1)}px at pauseAt=${pauseAt}s`).toBeLessThan(12);
    }
  });

  it('captures the closing Overhang r mark cleanly at the end of both films for seamless seek/tab morphs', () => {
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
