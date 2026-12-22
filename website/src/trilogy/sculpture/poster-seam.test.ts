import { describe, expect, it } from 'vitest';
import { createArchitectureSculpture } from './architecture';
import { makeMockCtx } from './mock-canvas';
import { createOverviewSculpture } from './overview';
import { Painter } from './paint';
import { NP } from './swarm';
import { readPalette } from './tokens';

describe('poster morph seams', () => {
  it('evalPosterPose matches drawPoster particle positions during an ambient surge', () => {
    const pal = readPalette('dark');
    const cases = [
      { name: 'overview', film: createOverviewSculpture({ theme: 'dark', exportMode: false }), motionT: 0.85 },
      { name: 'architecture', film: createArchitectureSculpture({ theme: 'dark', exportMode: false }), motionT: 0.95 },
    ];

    for (const { name, film, motionT } of cases) {
      const ctx = makeMockCtx();
      const painter = new Painter(ctx);
      painter.begin(pal, 1, 1);

      film.drawPoster(painter, motionT, null, null, null);
      const drawn = film.capturePose?.().swarm;
      expect(drawn, `${name} drawn swarm`).toBeTruthy();

      const outX = new Float32Array(NP);
      const outY = new Float32Array(NP);
      film.evalPosterPose?.(motionT, outX, outY);

      let maxDelta = 0;
      for (let i = 0; i < NP; i++) {
        maxDelta = Math.max(maxDelta, Math.hypot(drawn!.x[i] - outX[i], drawn!.y[i] - outY[i]));
      }
      expect(maxDelta, `${name} max particle jump at t=${motionT}`).toBeLessThan(0.01);
    }
  });

  it('draws the web-app poster label at the same font size in both films', () => {
    const pal = readPalette('dark');
    const fonts: string[] = [];
    for (const film of [
      createOverviewSculpture({ theme: 'dark', exportMode: false }),
      createArchitectureSculpture({ theme: 'dark', exportMode: false }),
    ]) {
      const textCalls: Array<{ text: string; font: string }> = [];
      const ctx = makeMockCtx((text, font) => textCalls.push({ text, font }));
      const painter = new Painter(ctx);
      painter.begin(pal, 1, 1);
      film.drawPoster(painter, 3.0, null, null, null);
      const call = textCalls.find((c) => c.text === 'web-app');
      expect(call).toBeTruthy();
      fonts.push(call!.font);
    }
    expect(fonts[1]).toBe(fonts[0]);
  });
});
