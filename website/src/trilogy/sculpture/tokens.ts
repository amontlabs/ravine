import type { ThemeMode } from '../types';

export type RGB = readonly [number, number, number];

export interface SculpturePalette {
  mode: ThemeMode;
  paper: RGB;
  surface: RGB;
  ink: RGB;
  muted: RGB;
  line: RGB;
  wire: RGB;
  /** Signal Vermilion: Skerne and its outside control. Never a hairline: strokes of at least 1.9 px, or filled shapes. */
  accent: RGB;
  accentInk: RGB;
  /** Amber: what waits for you, a hold, a gap, a host seen for the first time. */
  warn: RGB;
  warnInk: RGB;
  bad: RGB;
  ok: RGB;
  /** Indigo: an opinion, an extension. */
  opinion: RGB;
  opinionInk: RGB;
  /** Opacity of the fixed outside field of points: lighter on dark paper so it stays quiet. */
  field: number;
  /** Opacity of the points of a swarm. */
  swarm: number;
}

type ColorKey = Exclude<keyof SculpturePalette, 'mode' | 'field' | 'swarm'>;

// Each colour is read live from the page's own custom properties, so the stage follows the
// theme picker exactly and never introduces a colour of its own.
const CSS_VARS: Record<ColorKey, string> = {
  paper: '--paper',
  surface: '--surface',
  ink: '--ink',
  muted: '--muted',
  line: '--line',
  wire: '--wire',
  accent: '--accent',
  accentInk: '--accent-ink',
  warn: '--warn',
  warnInk: '--warn-ink',
  bad: '--bad',
  ok: '--ok',
  opinion: '--opinion',
  opinionInk: '--opinion-ink',
};

// Used only where no stylesheet is attached (a detached document, a test runner).
const FALLBACK: Record<ThemeMode, Record<ColorKey, RGB>> = {
  light: {
    paper: [247, 247, 244],
    surface: [252, 252, 250],
    ink: [26, 28, 30],
    muted: [92, 96, 102],
    line: [223, 224, 219],
    wire: [134, 138, 142],
    accent: [209, 73, 34],
    accentInk: [176, 58, 24],
    warn: [192, 122, 12],
    warnInk: [135, 82, 0],
    bad: [184, 37, 58],
    ok: [23, 128, 74],
    opinion: [90, 79, 196],
    opinionInk: [74, 63, 174],
  },
  dark: {
    paper: [17, 17, 15],
    surface: [24, 24, 22],
    ink: [238, 236, 231],
    muted: [154, 156, 158],
    line: [43, 44, 42],
    wire: [104, 107, 109],
    accent: [237, 100, 59],
    accentInk: [244, 134, 100],
    warn: [227, 160, 58],
    warnInk: [240, 191, 108],
    bad: [240, 98, 120],
    ok: [61, 214, 140],
    opinion: [169, 156, 255],
    opinionInk: [195, 185, 255],
  },
};

function parseColor(raw: string): RGB | null {
  const s = raw.trim();
  if (s.startsWith('#')) {
    const h = s.slice(1);
    if (h.length === 3) return [parseInt(h[0] + h[0], 16), parseInt(h[1] + h[1], 16), parseInt(h[2] + h[2], 16)];
    if (h.length === 6 || h.length === 8) {
      const n = parseInt(h.slice(0, 6), 16);
      return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
    }
    return null;
  }
  const m = s.match(/rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)/i);
  return m ? [Math.round(+m[1]), Math.round(+m[2]), Math.round(+m[3])] : null;
}

export function readPalette(mode: ThemeMode): SculpturePalette {
  const style = typeof document !== 'undefined' ? getComputedStyle(document.documentElement) : null;
  const out = { mode, field: mode === 'dark' ? 0.36 : 0.5, swarm: mode === 'dark' ? 0.9 : 0.84 } as SculpturePalette;
  for (const key of Object.keys(CSS_VARS) as ColorKey[]) {
    const parsed = style ? parseColor(style.getPropertyValue(CSS_VARS[key])) : null;
    (out as unknown as Record<ColorKey, RGB>)[key] = parsed ?? FALLBACK[mode][key];
  }
  return out;
}

export const css = (c: RGB, a = 1) => (a >= 1 ? `rgb(${c[0]},${c[1]},${c[2]})` : `rgba(${c[0]},${c[1]},${c[2]},${a < 0 ? 0 : a})`);

export const mix = (a: RGB, b: RGB, u: number): RGB => [
  Math.round(a[0] + (b[0] - a[0]) * u),
  Math.round(a[1] + (b[1] - a[1]) * u),
  Math.round(a[2] + (b[2] - a[2]) * u),
];

export const MONO = '"IBM Plex Mono", ui-monospace, monospace';
export const SANS = '"IBM Plex Sans", Arial, sans-serif';
