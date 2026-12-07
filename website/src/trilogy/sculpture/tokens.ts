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
  /** Clay: Ravine and its outside control. Never a hairline: strokes of at least 1.9 px, or filled shapes. */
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
    paper: [245, 245, 243],
    surface: [255, 255, 255],
    ink: [17, 19, 24],
    muted: [85, 92, 104],
    line: [223, 226, 231],
    wire: [136, 145, 160],
    accent: [200, 79, 34],
    accentInk: [171, 64, 24],
    warn: [180, 83, 9],
    warnInk: [146, 64, 14],
    bad: [220, 38, 38],
    ok: [21, 128, 61],
    opinion: [109, 40, 217],
    opinionInk: [91, 33, 182],
  },
  dark: {
    paper: [11, 12, 14],
    surface: [18, 20, 24],
    ink: [243, 245, 248],
    muted: [139, 147, 162],
    line: [33, 34, 36],
    wire: [65, 65, 67],
    accent: [240, 118, 71],
    accentInk: [245, 150, 111],
    warn: [255, 159, 10],
    warnInk: [255, 189, 92],
    bad: [248, 113, 113],
    ok: [52, 211, 153],
    opinion: [139, 124, 246],
    opinionInk: [180, 169, 255],
  },
};

/** A colour and its alpha; a translucent token (a dark-theme hairline) is later laid over the paper. */
type RGBA = readonly [number, number, number, number];

function parseColor(raw: string): RGBA | null {
  const s = raw.trim();
  if (s.startsWith('#')) {
    const h = s.slice(1);
    if (h.length === 3) return [parseInt(h[0] + h[0], 16), parseInt(h[1] + h[1], 16), parseInt(h[2] + h[2], 16), 1];
    if (h.length === 6 || h.length === 8) {
      const n = parseInt(h.slice(0, 6), 16);
      const a = h.length === 8 ? parseInt(h.slice(6, 8), 16) / 255 : 1;
      return [(n >> 16) & 255, (n >> 8) & 255, n & 255, a];
    }
    return null;
  }
  const m = s.match(/rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)(?:[\s,/]+([\d.]+%?))?/i);
  if (!m) return null;
  const alpha = m[4] === undefined ? 1 : m[4].endsWith('%') ? parseFloat(m[4]) / 100 : parseFloat(m[4]);
  return [Math.round(+m[1]), Math.round(+m[2]), Math.round(+m[3]), Number.isFinite(alpha) ? alpha : 1];
}

export function readPalette(mode: ThemeMode): SculpturePalette {
  const style = typeof document !== 'undefined' ? getComputedStyle(document.documentElement) : null;
  const out = { mode, field: mode === 'dark' ? 0.36 : 0.5, swarm: mode === 'dark' ? 0.9 : 0.84 } as SculpturePalette;
  const raw = (key: ColorKey) => (style ? parseColor(style.getPropertyValue(CSS_VARS[key])) : null);
  const paperRaw = raw('paper');
  const paper: RGB = paperRaw ? [paperRaw[0], paperRaw[1], paperRaw[2]] : FALLBACK[mode].paper;
  for (const key of Object.keys(CSS_VARS) as ColorKey[]) {
    const parsed = key === 'paper' ? paperRaw : raw(key);
    // The canvas draws opaque colours: a translucent token becomes what it looks like on the paper.
    (out as unknown as Record<ColorKey, RGB>)[key] = parsed
      ? parsed[3] >= 1
        ? [parsed[0], parsed[1], parsed[2]]
        : mix(paper, [parsed[0], parsed[1], parsed[2]], parsed[3])
      : FALLBACK[mode][key];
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
