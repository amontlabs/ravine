import type {
  FilmModule,
  SceneMeta,
  SceneUpdate,
  StageCanvasController,
  StageEngineApi,
  SubtitleCue,
  ThemeMode,
} from './types';

const clamp = (v: number, a = 0, b = 1) => (v < a ? a : v > b ? b : v);
const lerp = (a: number, b: number, u: number) => a + (b - a) * u;
const inv = (t: number, a: number, b: number) => (b === a ? (t >= b ? 1 : 0) : clamp((t - a) / (b - a), 0, 1));
const easeOutQuart = (x: number) => 1 - Math.pow(1 - clamp(x), 4);
const easeInOutQuart = (x: number) => {
  x = clamp(x);
  return x < 0.5 ? 8 * x * x * x * x : 1 - Math.pow(-2 * x + 2, 4) / 2;
};
const easeOutQuint = (x: number) => 1 - Math.pow(1 - clamp(x), 5);
const ramp = (t: number, s: number, d: number, fn: (x: number) => number) => fn(inv(t, s, s + d));

// The Overhang r (R1): architectural lowercase `r` hood enclosing an isolated core in Clay.
const RAVINE_MARK = (size = 48, ids: readonly string[] = []) => `
  <svg width="${size}" height="${size}" viewBox="8 8 48 48" aria-hidden="true">
    <path ${ids[0] ? `id="${ids[0]}"` : ''} d="M11.2 29.2C11.2 16.8 19.6 10.4 32 10.4H50.8C51.8 10.4 52.4 11 52.4 12V20.4C52.4 21.4 51.8 22 50.8 22H33.2C26.4 22 22.8 25.2 22.8 31.6V52C22.8 53 22.2 53.6 21.2 53.6H12.8C11.8 53.6 11.2 53 11.2 52V29.2Z" fill="currentColor" />
    <path ${ids[1] ? `id="${ids[1]}"` : ''} d="M30 35.2C30 31.6 32.4 29.2 36 29.2H50.8C51.8 29.2 52.4 29.8 52.4 30.8V52C52.4 53 51.8 53.6 50.8 53.6H31.6C30.6 53.6 30 53 30 52V35.2Z" fill="var(--accent)" />
  </svg>`;

interface BuiltScene {
  meta: SceneMeta;
  layer: HTMLDivElement;
  camEl: HTMLDivElement;
  update: SceneUpdate | null;
  visible: boolean;
}

export function activeTheme(): ThemeMode {
  return typeof document !== 'undefined' && document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
}

export function activeSubtitleAt(cues: readonly SubtitleCue[], t: number): SubtitleCue | null {
  for (let i = 0; i < cues.length; i++) {
    const c = cues[i];
    if (t >= c.start && t <= c.end) return c;
  }
  return null;
}

/** The scene playing at time `t`: the last one that has started, the first before any has. */
export function sceneAt(scenes: readonly SceneMeta[], t: number): SceneMeta | null {
  for (let i = scenes.length - 1; i >= 0; i--) {
    if (t >= scenes[i].start) return scenes[i];
  }
  return scenes[0] ?? null;
}

export class TrilogyEngine {
  readonly root: HTMLDivElement;
  private readonly stageEl: HTMLDivElement;
  private readonly exportSubEl: HTMLDivElement;

  private film: FilmModule | null = null;
  private built: BuiltScene[] = [];
  private stage: StageCanvasController | null = null;
  private stageLayer: HTMLDivElement | null = null;
  private viewScale = 1;
  private posterLayer: HTMLDivElement | null = null;
  private showingPoster = false;
  private prewarmHandle = 0;
  private prewarmIsIdle = false;
  private currentCam = { x: 960, y: 540, z: 1 };
  private theme: ThemeMode = activeTheme();
  private reducedMotion = false;
  private lastT = 0;
  private lastMotionT = 0;
  private exportMode = false;
  private showExportSubs = true;

  // Per-element dirty caches to avoid redundant DOM writes at 60/120fps
  private opCache = new WeakMap<Element, string>();
  private tfCache = new WeakMap<Element, string>();
  private textCache = new WeakMap<Element, string>();

  readonly api: StageEngineApi;

  constructor(container: HTMLElement, options: { exportMode?: boolean; showExportSubs?: boolean } = {}) {
    this.exportMode = Boolean(options.exportMode);
    this.showExportSubs = options.showExportSubs ?? true;

    this.root = document.createElement('div');
    this.root.className = this.exportMode ? 'trilogy-root is-export' : 'trilogy-root';
    // Glow gradients already fade to transparent; keep them outside the masked grid so the mask never re-composites.
    this.root.innerHTML = `
      <div class="st-atmosphere" aria-hidden="true">
        <div class="st-bg-grid"></div>
      </div>
      <div class="st-bg-glow-a" aria-hidden="true"></div>
      <div class="st-bg-glow-b" aria-hidden="true"></div>
      <div class="st-stage"></div>
      <div class="st-export-sub" aria-hidden="true"></div>
    `;

    this.stageEl = this.root.querySelector<HTMLDivElement>('.st-stage')!;
    this.exportSubEl = this.root.querySelector<HTMLDivElement>('.st-export-sub')!;

    container.replaceChildren(this.root);

    this.api = {
      setCamera: (x, y, z) => {
        this.currentCam = { x, y, z };
      },
      RAVINE_MARK,
    };
  }

  private setOp(el: Element | null, v: number) {
    if (!el) return;
    const s = clamp(v).toFixed(4);
    if (this.opCache.get(el) === s) return;
    this.opCache.set(el, s);
    (el as HTMLElement | SVGElement).style.opacity = s;
  }

  private setTf(el: HTMLElement | SVGElement | null, s: string) {
    if (!el) return;
    if (this.tfCache.get(el) === s) return;
    this.tfCache.set(el, s);
    el.style.transform = s;
  }

  private setText(el: Element | null, text: string) {
    if (!el) return;
    if (this.textCache.get(el) === text) return;
    this.textCache.set(el, text);
    el.textContent = text;
  }

  private cancelPrewarm() {
    if (!this.prewarmHandle) return;
    if (this.prewarmIsIdle && typeof cancelIdleCallback === 'function') {
      cancelIdleCallback(this.prewarmHandle);
    } else {
      clearTimeout(this.prewarmHandle);
    }
    this.prewarmHandle = 0;
    this.prewarmIsIdle = false;
  }

  private ensureBuilt(b: BuiltScene): SceneUpdate {
    if (b.update) return b.update;
    const builder = this.film?.scenes[b.meta.id];
    b.update = builder ? builder(b.camEl, b.meta, this.api) : () => {};
    return b.update;
  }

  private disposeStage() {
    if (this.stage) {
      this.stage.dispose();
      this.stage = null;
    }
    if (this.stageLayer) {
      this.stageLayer.remove();
      this.stageLayer = null;
    }
    this.root.classList.remove('is-canvas');
  }

  private schedulePrewarm() {
    if (this.exportMode || this.prewarmHandle || this.stage) return;
    const nextUnbuilt = this.built.find((b) => !b.update);
    if (!nextUnbuilt) return;
    const run = () => {
      this.prewarmHandle = 0;
      this.prewarmIsIdle = false;
      const target = this.built.find((b) => !b.update);
      if (!target || !this.film) return;
      this.ensureBuilt(target);
      this.schedulePrewarm();
    };
    if (typeof requestIdleCallback === 'function') {
      this.prewarmIsIdle = true;
      this.prewarmHandle = requestIdleCallback(run);
    } else {
      this.prewarmIsIdle = false;
      this.prewarmHandle = window.setTimeout(run, 150);
    }
  }

  load(
    film: FilmModule,
    initialTime = film.previewTime,
    options: { showPoster?: boolean; motionT?: number; transitionDur?: number } = {},
  ) {
    this.cancelPrewarm();
    const canSwap = Boolean(!this.exportMode && this.stage?.swapSculpture && this.stageLayer && film.createSculpture);
    if (!canSwap) {
      this.disposeStage();
    }
    this.film = film;
    this.theme = activeTheme();
    this.root.classList.toggle('is-blueprint', film.blueprint);

    if (canSwap) {
      for (const b of this.built) b.layer.remove();
      this.posterLayer?.remove();
    } else {
      this.stageEl.innerHTML = '';
    }
    this.posterLayer = null;
    this.showingPoster = false;

    this.opCache = new WeakMap();
    this.tfCache = new WeakMap();
    this.textCache = new WeakMap();

    if (!canSwap && film.createStage) {
      const layer = document.createElement('div');
      layer.className = 'st-canvas-layer';
      this.stageEl.appendChild(layer);
      const ctrl = film.createStage(layer, { theme: this.theme, exportMode: this.exportMode });
      if (ctrl) {
        this.stage = ctrl;
        this.stageLayer = layer;
        this.root.classList.add('is-canvas');
        ctrl.setReducedMotion(this.reducedMotion);
        ctrl.setViewScale(this.viewScale);
      } else {
        layer.remove();
      }
    }

    this.built = film.timeline.scenes.map((meta) => {
      const layer = document.createElement('div');
      layer.className = 'st-scene-layer';
      layer.dataset.scene = meta.id;
      const camEl = document.createElement('div');
      camEl.className = 'st-scene-cam';
      layer.appendChild(camEl);
      this.stageEl.appendChild(layer);
      return { meta, layer, camEl, update: null, visible: false };
    });

    const showPoster = Boolean(!this.exportMode && options.showPoster && (film.poster || this.stage));
    const motionT = options.motionT ?? initialTime;
    const transitionDur = this.reducedMotion ? 0 : options.transitionDur ?? 0.62;

    if (showPoster) {
      const layer = document.createElement('div');
      layer.className = 'st-scene-layer is-active';
      layer.dataset.scene = 'poster';
      const camEl = document.createElement('div');
      camEl.className = 'st-scene-cam';
      layer.appendChild(camEl);
      this.stageEl.appendChild(layer);
      if (canSwap && this.stage?.swapSculpture && film.createSculpture) {
        this.stage.swapSculpture(film.createSculpture({ theme: this.theme, exportMode: false }), {
          showPoster: true,
          t: initialTime,
          motionT,
          transitionDur,
        });
      } else if (this.stage) {
        this.stage.renderPoster(motionT);
      } else if (film.poster) {
        film.poster(camEl, this.api);
      }
      this.setOp(layer, 1);
      this.setTf(layer, 'translate3d(0, 0, 0)');
      this.posterLayer = layer;
      this.showingPoster = true;
      this.lastT = initialTime;
      this.lastMotionT = motionT;
    } else if (canSwap && this.stage?.swapSculpture && film.createSculpture) {
      const t = clamp(initialTime, 0, film.timeline.totalDuration);
      this.stage.swapSculpture(film.createSculpture({ theme: this.theme, exportMode: false }), {
        showPoster: false,
        t,
        motionT,
        transitionDur: this.reducedMotion ? 0 : options.transitionDur ?? 0.4,
      });
      this.syncCanvasSceneLayer(t);
      this.lastT = t;
      this.lastMotionT = motionT;
    } else {
      // Build only the initial active scene synchronously so film switching stays under 16ms;
      // remaining scenes pre-warm one-by-one during idle time (or right before they enter).
      this.renderAt(initialTime, motionT);
    }
    this.schedulePrewarm();
  }

  private syncCanvasSceneLayer(t: number) {
    const activeMeta = this.film && sceneAt(this.film.timeline.scenes, t);
    for (let i = 0; i < this.built.length; i++) {
      const b = this.built[i];
      const isCurrent = activeMeta ? b.meta.id === activeMeta.id : i === 0;
      if (isCurrent && !b.visible) {
        b.layer.classList.add('is-active');
        this.setOp(b.layer, 1);
        b.visible = true;
      } else if (!isCurrent && b.visible) {
        b.layer.classList.remove('is-active');
        this.setOp(b.layer, 0);
        b.visible = false;
      }
    }
  }

  hasCanvasStage(): boolean {
    return Boolean(this.stage);
  }

  isTransitioning(): boolean {
    return Boolean(this.stage?.isTransitioning?.());
  }

  /** Smoothly launches playback from the live idle poster into `t` with a quick geometric settle. */
  launchFromPoster(rawT: number, rawMotionT?: number, transitionDur = 0.38) {
    const film = this.film;
    if (!film) return;
    if (!this.showingPoster || !this.stage?.launchFromPoster || this.exportMode) {
      this.renderAt(rawT, rawMotionT);
      return;
    }
    if (this.posterLayer) {
      this.posterLayer.classList.remove('is-active');
      this.setOp(this.posterLayer, 0);
    }
    this.showingPoster = false;
    const t = clamp(rawT, 0, film.timeline.totalDuration);
    const motionT = rawMotionT !== undefined ? t + (rawMotionT - rawT) : t;
    this.lastT = t;
    this.lastMotionT = motionT;
    this.stage.launchFromPoster(t, motionT, this.reducedMotion ? 0 : transitionDur);
    this.syncCanvasSceneLayer(t);
  }

  /** Smoothly morphs the live canvas from the current frame to a new timestamp `rawT`. */
  seekSmooth(rawT: number, rawMotionT?: number, transitionDur = 0.36) {
    const film = this.film;
    if (!film) return;
    if (!this.stage?.seekTo || this.exportMode) {
      this.renderAt(rawT, rawMotionT);
      return;
    }
    if (this.showingPoster && this.posterLayer) {
      this.posterLayer.classList.remove('is-active');
      this.setOp(this.posterLayer, 0);
      this.showingPoster = false;
    }
    const t = clamp(rawT, 0, film.timeline.totalDuration);
    const motionT = rawMotionT !== undefined ? t + (rawMotionT - rawT) : t;
    this.lastT = t;
    this.lastMotionT = motionT;
    this.stage.seekTo(t, motionT, this.reducedMotion ? 0 : transitionDur);
    this.syncCanvasSceneLayer(t);
  }

  cancelTransition() {
    this.stage?.cancelTransition?.();
  }

  clearLaunchContinuity() {
    this.stage?.clearLaunchContinuity?.();
  }

  suspend() {
    this.stage?.suspend?.();
  }

  resume() {
    this.stage?.resume?.();
  }

  destroy() {
    this.cancelPrewarm();
    this.disposeStage();
  }

  /** Resolves when the active film's canvas stage, if any, has its typefaces and draws final frames. */
  whenReady(): Promise<void> {
    return this.stage ? this.stage.ready : Promise.resolve();
  }

  /** Idle frame before playback: keeps a canvas poster breathing, or animates the preview scene. */
  renderIdle(motionT: number) {
    const film = this.film;
    if (!film) return;
    if (this.showingPoster) {
      if (this.stage) this.stage.renderPoster(motionT);
      this.lastMotionT = motionT;
      return;
    }
    this.renderAt(film.previewTime, motionT);
  }

  /** Streams pointer position over the idle hero stage so idle particles can respond to the mouse. */
  setIdlePointer(pt: { x: number; y: number } | null) {
    if (!this.showingPoster || this.exportMode) {
      this.stage?.setPointer?.(null);
      return;
    }
    this.stage?.setPointer?.(pt);
  }

  setTheme(mode: ThemeMode) {
    if (this.theme === mode) return;
    this.theme = mode;
    if (this.stage) {
      this.stage.setTheme(mode);
      return;
    }
    if (this.film && !this.showingPoster) this.renderAt(this.lastT, this.lastMotionT);
  }

  setReducedMotion(reduced: boolean) {
    if (this.reducedMotion === reduced) return;
    this.reducedMotion = reduced;
    if (this.stage) {
      this.stage.setReducedMotion(reduced);
      return;
    }
    if (this.film && !this.showingPoster) this.renderAt(this.lastT, this.lastMotionT);
  }

  setScale(scale: number) {
    const safe = Number.isFinite(scale) && scale > 0 ? scale : 1;
    this.setTf(this.root, `scale(${safe.toFixed(6)})`);
    this.viewScale = safe;
    this.stage?.setViewScale(safe);
  }

  currentFilm(): FilmModule | null {
    return this.film;
  }

  renderAt(rawT: number, rawMotionT?: number) {
    const film = this.film;
    if (!film) return;
    if (this.showingPoster && this.posterLayer) {
      this.posterLayer.classList.remove('is-active');
      this.setOp(this.posterLayer, 0);
      this.showingPoster = false;
    }
    const t = clamp(rawT, 0, film.timeline.totalDuration);
    const motionT = rawMotionT !== undefined ? t + (rawMotionT - rawT) : t;
    this.lastT = t;
    this.lastMotionT = motionT;

    // Export-only burned-in subtitle bar (for offline MP4 renders)
    if (this.exportMode) {
      const cue = this.showExportSubs ? activeSubtitleAt(film.subtitles, t) : null;
      if (cue) {
        this.setText(this.exportSubEl, cue.text);
        const fIn = ramp(t, cue.start, 0.085, easeOutQuart);
        const fOut = 1 - ramp(t, cue.end - 0.085, 0.085, easeInOutQuart);
        this.setOp(this.exportSubEl, clamp(fIn * fOut));
      } else {
        this.setOp(this.exportSubEl, 0);
      }
    }

    if (this.stage) {
      this.stage.renderAt(t, motionT);
      this.syncCanvasSceneLayer(t);
      return;
    }

    const XF = film.xfade;
    const preIn = XF * 0.34;
    const postOut = XF * 0.30;

    for (let i = 0; i < this.built.length; i++) {
      const b = this.built[i];
      const { start, end } = b.meta;

      const uIn = i === 0 ? 1 : ramp(t, start - preIn, XF, easeOutQuint);
      const opIn = i === 0 ? 1 : ramp(t, start - preIn, XF * 0.72, easeOutQuart);
      const uOut = i === this.built.length - 1 ? 0 : ramp(t, end - XF * 0.68, XF, easeInOutQuart);
      const alpha = clamp(opIn * (1 - uOut));

      const vis = alpha > 0.001 && t >= start - preIn - 0.05 && t <= end + postOut + 0.08;
      if (vis) {
        const update = this.ensureBuilt(b);
        if (!b.visible) {
          b.layer.classList.add('is-active');
          b.visible = true;
        }
        this.setOp(b.layer, alpha);

        if (this.reducedMotion) {
          this.setTf(b.layer, 'translate3d(0, 0, 0)');
        } else if (this.exportMode) {
          const ty = (i === 0 ? 0 : lerp(24, 0, uIn)) + lerp(0, -18, uOut);
          const sc = (i === 0 ? 1 : lerp(0.968, 1.0, uIn)) * lerp(1.0, 1.028, uOut);
          this.setTf(b.layer, `translate3d(0, ${ty.toFixed(3)}px, 0) scale(${sc.toFixed(4)})`);
        } else {
          // Pure GPU translate crossfade without scale so live text and 1px borders never pixel-snap.
          const ty = (i === 0 ? 0 : lerp(18, 0, uIn)) + lerp(0, -14, uOut);
          this.setTf(b.layer, Math.abs(ty) < 0.01 ? 'translate3d(0, 0, 0)' : `translate3d(0, ${ty.toFixed(3)}px, 0)`);
        }

        this.currentCam = { x: 960, y: 540, z: 1 };
        update(t - start, t, motionT - start);
        if (this.exportMode && !this.reducedMotion) {
          const tx = (960 - this.currentCam.x) * this.currentCam.z;
          const cty = (540 - this.currentCam.y) * this.currentCam.z;
          this.setTf(b.camEl, `translate3d(${tx.toFixed(3)}px, ${cty.toFixed(3)}px, 0) scale(${this.currentCam.z.toFixed(4)})`);
        } else {
          // Keep live DOM scenes un-zoomed so continuous slow Ken-Burns scale never snaps typography by 1px.
          this.setTf(b.camEl, 'none');
        }
      } else if (b.visible) {
        b.layer.classList.remove('is-active');
        this.setOp(b.layer, 0);
        b.visible = false;
      }
    }
  }
}
