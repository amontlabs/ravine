// Decides whether the optical chamber may load, and keeps one shared WebGL2 chamber warm across
// Home and Workshop switches so shaders compile once per visit and never stall navigation.
// Kept apart from chamber.ts so the check itself never pulls WebGL shaders into the first bundle.
import type { Optics, OpticsView } from './chamber';

export type { Optics, OpticsFrame, OpticsView } from './chamber';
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
let generation = 0;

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

/** Loads the raw WebGL2 chamber chunk and builds a standalone chamber on the given canvas; null if anything fails. */
export function loadOptics(canvas: HTMLCanvasElement, view: OpticsView): Promise<Optics | null> {
  return import('./chamber').then((m) => m.createOptics(canvas, view)).catch(() => null);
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
 * first load before the chamber's chunk has been fetched, letting callers paint 2D immediately and upgrade.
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
 * Claims the shared WebGL2 chamber, lazily loading the shader chunk on first use. On subsequent route
 * switches the already-compiled chamber attaches immediately without recreating the WebGL context.
 *
 * `wanted` is asked when the chamber arrives: a page left meanwhile must not take the one canvas from the page shown.
 */
export async function acquireOptics(
  host: HTMLElement,
  before: Node | null,
  className: string,
  view: OpticsView,
  onLost: () => void,
  wanted: () => boolean,
): Promise<OpticsLease | null> {
  if (shared) return mountShared(shared, host, before, className, true, onLost);
  const gen = generation;
  if (!inflight) {
    const canvas = document.createElement('canvas');
    const p = loadOptics(canvas, view).then((created) => {
      if (inflight === p) inflight = null;
      if (!created) return null;
      if (gen !== generation) {
        created.canvas.remove();
        created.dispose();
        return null;
      }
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
    inflight = p;
  }
  const created = await inflight;
  if (gen !== generation || !wanted()) return null;
  const entry = shared as SharedOptics | null;
  if (!created || !entry || entry.optics !== created) return null;
  return mountShared(entry, host, before, className, false, onLost);
}

/** Disposes the shared WebGL2 chamber (e.g. when reduced motion is enabled or in tests). */
export function disposeSharedOptics(): void {
  generation++;
  const entry = shared;
  shared = null;
  inflight = null;
  if (!entry) return;
  entry.owner = null;
  entry.onLost = null;
  entry.optics.canvas.remove();
  entry.optics.dispose();
}

export function opticsViewEqual(a: OpticsView | null, b: OpticsView): boolean {
  return (
    a !== null &&
    a.w === b.w &&
    a.h === b.h &&
    a.bw === b.bw &&
    a.bh === b.bh &&
    a.scale === b.scale &&
    a.offX === b.offX &&
    a.offY === b.offY
  );
}

/** Updates optics viewport only when geometry/backing dimensions actually changed. */
export function syncOpticsView(o: Optics, last: OpticsView | null, next: OpticsView): OpticsView {
  if (opticsViewEqual(last, next)) return last!;
  o.setView(next);
  return { ...next };
}
