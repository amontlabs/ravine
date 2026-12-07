// Decides whether the optical chamber may load, and loads it. Kept apart from threeStage.ts so the
// check itself never pulls three.js into the page's first bundle.
import type { Optics, OpticsView } from './threeStage';

export type { Optics, OpticsFrame, OpticsView } from './threeStage';
export { FLEX_SAMPLES } from './flexSamples';

/**
 * The chamber runs only where it can stay invisible when it is missing: a WebGL2 context, motion
 * allowed, and never in an offline export, which must stay frame-exact on the 2D canvas alone.
 */
export function opticsAllowed(exportMode: boolean): boolean {
  if (exportMode || typeof window === 'undefined' || typeof document === 'undefined') return false;
  if (typeof WebGL2RenderingContext === 'undefined') return false;
  if (window.matchMedia?.('(prefers-reduced-motion: reduce)').matches) return false;
  try {
    const probe = document.createElement('canvas');
    const gl = probe.getContext('webgl2');
    if (!gl) return false;
    gl.getExtension('WEBGL_lose_context')?.loseContext();
    return true;
  } catch {
    return false;
  }
}

/** Fetches three.js and builds the chamber on the canvas; null if anything fails on the way. */
export function loadOptics(canvas: HTMLCanvasElement, view: OpticsView): Promise<Optics | null> {
  return import('./threeStage').then((m) => m.createOptics(canvas, view)).catch(() => null);
}
