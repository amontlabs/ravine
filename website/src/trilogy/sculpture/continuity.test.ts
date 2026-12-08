import { describe, expect, it } from 'vitest';
import { createArchitectureSculpture } from './architecture';
import { createOverviewSculpture } from './overview';
import { Painter } from './paint';
import type { SculptureFilm } from './stage';
import { readPalette } from './tokens';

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
      return { addColorStop() {} };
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

function measureWorstJump(film: SculptureFilm, steps: Array<[number, number]>) {
  const pal = readPalette('dark');
  const painter = new Painter(makeMockCtx());
  let prevX: Float32Array | null = null;
  let prevY: Float32Array | null = null;
  let prevSz: Float32Array | null = null;
  let worstMean = 0;
  let worstT = 0;

  for (const [rawT, motionT] of steps) {
    painter.begin(pal, 1, 1);
    film.draw(painter, rawT, null, motionT);
    const sw = film.capturePose?.().swarm;
    if (!sw) {
      prevX = null;
      prevY = null;
      prevSz = null;
      continue;
    }
    if (prevX && prevY && prevSz) {
      const mean = meanVisibleDisp(prevX, prevY, prevSz, sw.x, sw.y, sw.size);
      if (mean > worstMean) {
        worstMean = mean;
        worstT = rawT;
      }
    }
    prevX = new Float32Array(sw.x);
    prevY = new Float32Array(sw.y);
    prevSz = new Float32Array(sw.size);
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
  let prevX: Float32Array | null = null;
  let prevY: Float32Array | null = null;
  let prevSz: Float32Array | null = null;
  const rawSuspects: Array<[number, number]> = [];

  for (let r = 0; r <= endT; r += coarseDt) {
    painter.begin(pal, 1, 1);
    film.draw(painter, r, null, r);
    const sw = film.capturePose?.().swarm;
    if (!sw) {
      prevX = null;
      prevY = null;
      prevSz = null;
      prevT = r;
      continue;
    }
    if (prevX && prevY && prevSz && meanVisibleDisp(prevX, prevY, prevSz, sw.x, sw.y, sw.size) > 20) {
      rawSuspects.push([prevT, r]);
    }
    prevX = new Float32Array(sw.x);
    prevY = new Float32Array(sw.y);
    prevSz = new Float32Array(sw.size);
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
  for (const [a, b] of merged) {
    for (let r = cursor; r < a; r += 0.2) {
      painter.begin(pal, 1, 1);
      f.draw(painter, r, null, r);
    }
    let pX: Float32Array | null = null;
    let pY: Float32Array | null = null;
    let pSz: Float32Array | null = null;
    for (let r = a; r <= b; r += 0.002) {
      painter.begin(pal, 1, 1);
      f.draw(painter, r, null, r);
      const sw = f.capturePose?.().swarm;
      if (sw && pX && pY && pSz) {
        const d = meanVisibleDisp(pX, pY, pSz, sw.x, sw.y, sw.size);
        if (d > worstFine) {
          worstFine = d;
          worstT = r;
        }
      }
      if (sw) {
        pX = new Float32Array(sw.x);
        pY = new Float32Array(sw.y);
        pSz = new Float32Array(sw.size);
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
    film.draw(painter, r, null, r);
  }
  for (let a = 1 / 60; a <= pauseDur; a += 1 / 60) {
    painter.begin(pal, 1, 1);
    film.draw(painter, pauseAt, null, pauseAt + a);
  }
  const before = film.capturePose?.().swarm;
  const bX = new Float32Array(before!.x);
  const bY = new Float32Array(before!.y);
  const bSz = new Float32Array(before!.size);
  let worst = 0;
  let prevX = bX;
  let prevY = bY;
  let prevSz = bSz;
  for (let k = 1; k <= 10; k++) {
    const r = pauseAt + k / 60;
    painter.begin(pal, 1, 1);
    film.draw(painter, r, null, r + pauseDur);
    const sw = film.capturePose?.().swarm!;
    worst = Math.max(worst, meanVisibleDisp(prevX, prevY, prevSz, sw.x, sw.y, sw.size));
    prevX = new Float32Array(sw.x);
    prevY = new Float32Array(sw.y);
    prevSz = new Float32Array(sw.size);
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
