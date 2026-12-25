import { describe, expect, it } from 'vitest';
import { makeMockCtx } from './mock-canvas';
import { Painter } from './paint';
import { readPalette } from './tokens';

describe('a text that flips into another', () => {
  it('starts as the one and ends as the other, whichever is longer', () => {
    const texts = [['ravine_ref_9f2a', 'ghp_••••••94a'], ['ghp_••••••94a', 'ravine_ref_9f2a'], ['hold', 'deny']];
    for (const [from, to] of texts) {
      let drawn = '';
      const painter = new Painter(makeMockCtx((text) => (drawn += text)));
      painter.begin(readPalette('light'), 1, 1);
      const at = (t: number) => {
        drawn = '';
        painter.flipText(from, to, 0, 0, 1, t, { alpha: 1, from: painter.pal.ink, to: painter.pal.accentInk });
        return drawn;
      };
      expect(at(1)).toBe(from);
      expect(at(5)).toBe(to);
    }
  });
});
