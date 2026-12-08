// Decides whether the optical chamber may load, and keeps one shared WebGL2 chamber warm across
// Home and Workshop switches so shaders compile once per visit and never stall navigation.
// Kept apart from threeStage.ts so the check itself never pulls three.js into the first bundle.
import type { Optics, OpticsView } from './threeStage';

export type { Optics, OpticsFrame, OpticsView } from './threeStage';
export { FLEX_SAMPLES } from './flexSamples';

export interface OpticsLease {
  readonly optics: Optics;
  /** True when reusing an already-compiled WebGL2 chamber (zero compile stall, ready on frame 0). */
  readonly warm: boolean;
  /** Detaches the canvas from the host without destroying the WebGL2 context. */
  release(): void;
}

interface SharedOptics {
  optics: Optics;
  owner: symbol | null;
  onLost: (() => void) | null;
}

let webgl2Supported: boolean | null = null;
let shared: SharedOptics | null = null;
let inflight: Promise<Optics | null> | null = null;

/**
 * The chamber runs only where it can stay invisible when it is missing: a WebGL2 context, motion
 * allowed, and never in an offline export, which must stay frame-exact on the 2D canvas alone.
 */
export function opticsAllowed(exportMode: boolean): boolean {
  if (exportMode || typeof window === 'undefined' || typeof document === 'undefined') return false;
  if (typeof WebGL2RenderingContext === 'undefined') return false;
  if (window.matchMedia?.('(prefers-reduced-motion: reduce)').matches) return false;
  if (webgl2Supported !== null) return webgl2Supported;
  try {
    const probe = document.createElement('canvas');
    const gl = probe.getContext('webgl2');
    if (!gl) {
      webgl2Supported = false;
      return false;
    }
    gl.getExtension('WEBGL_lose_context')?.loseContext();
    webgl2Supported = true;
    return true;
  } catch {
    webgl2Supported = false;
    return false;
  }
}

/** Fetches three.js and builds a standalone chamber on the given canvas; null if anything fails. */
export function loadOptics(canvas: HTMLCanvasElement, view: OpticsView): Promise<Optics | null> {
  return import('./threeStage').then((m) => m.createOptics(canvas, view)).catch(() => null);
}

function mountShared(
  entry: SharedOptics,
  host: HTMLElement,
  before: Node | null,
  className: string,
  warm: boolean,
  onLost: () => void,
): OpticsLease {
  const token = Symbol('optics-lease');
  entry.owner = token;
  entry.onLost = onLost;
  const { canvas } = entry.optics;
  canvas.className = className;
  canvas.setAttribute('aria-hidden', 'true');
  if (before && before.parentNode === host) {
    if (canvas.parentNode !== host || canvas.nextSibling !== before) host.insertBefore(canvas, before);
  } else if (canvas.parentNode !== host) {
    host.appendChild(canvas);
  }
  return {
    optics: entry.optics,
    warm,
    release() {
      if (shared !== entry || entry.owner !== token) return;
      entry.owner = null;
      entry.onLost = null;
      canvas.remove();
    },
  };
}

/**
 * Synchronously claims the shared WebGL2 chamber if it has already compiled. Returns null on cold
 * first load before three.js has been fetched, letting callers paint 2D immediately and upgrade.
 */
export function acquireOpticsSync(
  host: HTMLElement,
  before: Node | null,
  className: string,
  onLost: () => void,
): OpticsLease | null {
  if (!shared) return null;
  return mountShared(shared, host, before, className, true, onLost);
}

/**
 * Claims the shared WebGL2 chamber, lazily loading three.js on first use. On subsequent route
 * switches the already-compiled chamber attaches immediately without recreating the WebGL context.
 */
export async function acquireOptics(
  host: HTMLElement,
  before: Node | null,
  className: string,
  view: OpticsView,
  onLost: () => void,
): Promise<OpticsLease | null> {
  if (shared) return mountShared(shared, host, before, className, true, onLost);
  if (!inflight) {
    const canvas = document.createElement('canvas');
    inflight = loadOptics(canvas, view).then((created) => {
      inflight = null;
      if (!created) return null;
      const entry: SharedOptics = { optics: created, owner: null, onLost: null };
      created.onLost(() => {
        if (shared === entry) shared = null;
        const notify = entry.onLost;
        entry.owner = null;
        entry.onLost = null;
        created.canvas.remove();
        created.dispose();
        notify?.();
      });
      shared = entry;
      return created;
    });
  }
  const created = await inflight;
  const entry = shared as SharedOptics | null;
  if (!created || !entry || entry.optics !== created) return null;
  return mountShared(entry, host, before, className, false, onLost);
}

/** Disposes the shared WebGL2 chamber (e.g. when reduced motion is enabled or in tests). */
export function disposeSharedOptics(): void {
  const entry = shared;
  shared = null;
  if (!entry) return;
  entry.owner = null;
  entry.onLost = null;
  entry.optics.canvas.remove();
  entry.optics.dispose();
}
