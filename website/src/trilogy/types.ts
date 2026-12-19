export type FilmId = 'overview' | 'architecture';

export type ExportFilmId = FilmId | 'announcement';

export type ThemeMode = 'light' | 'dark';

export interface SceneLine {
  index: number;
  text: string;
  start: number;
  end: number;
  localStart: number;
  localEnd: number;
  duration: number;
}

export interface SceneMeta {
  index: number;
  id: string;
  title: string;
  start: number;
  end: number;
  duration: number;
  lines: SceneLine[];
}

export interface TimelineData {
  title: string;
  scenes: SceneMeta[];
  totalDuration: number;
  audioDuration: number;
}

export interface SubtitleCue {
  index: number;
  start: number;
  end: number;
  text: string;
}

export interface StageEngineApi {
  setCamera(x: number, y: number, z: number): void;
  RAVINE_MARK(size?: number, ids?: readonly string[]): string;
}

/** Update callback invoked at each frame. `motionT` continues advancing during idle ambient preview. */
export type SceneUpdate = (localTime: number, globalTime: number, motionTime: number) => void;

export type SceneBuilder = (root: HTMLElement, meta: SceneMeta, E: StageEngineApi) => SceneUpdate;

export interface StageCanvasOptions {
  theme: ThemeMode;
  exportMode: boolean;
}

/** Smoothed pointer state over the idle poster, in logical 1920 x 1080 stage coordinates. */
export interface StagePointer {
  x: number;
  y: number;
  /** Pointer velocity in logical stage pixels per second. */
  vx: number;
  vy: number;
  /** Smooth 0..1 presence envelope (0 when pointer is away or playback is running). */
  presence: number;
}

/** A film drawn as one continuous picture on a transparent canvas, as a pure function of time. */
export interface StageCanvasController {
  /** Resolves once the typefaces the stage draws with are loaded; frames drawn after it are final. */
  readonly ready: Promise<void>;
  renderAt(t: number, motionT?: number): void;
  /** The idle hero frame shown before playback; motionT keeps it breathing. */
  renderPoster(motionT: number): void;
  /** Updates pointer coordinates over the idle poster (ignored during playback/export). */
  setPointer?(pt: { x: number; y: number } | null): void;
  /** Smoothly morphs to a new sculpture film on the same persistent canvas. */
  swapSculpture?(
    next: import('./sculpture/stage').SculptureFilm,
    opts: { showPoster: boolean; t: number; motionT: number; transitionDur: number },
  ): void;
  /** Smoothly animates from the live idle poster into playback at `t`. */
  launchFromPoster?(t: number, motionT: number, transitionDur: number): void;
  /** Smoothly morphs hero geometry and chrome from the current frame to a new timestamp `t`. */
  seekTo?(t: number, motionT: number, transitionDur: number): void;
  /** Cancels an active transition (e.g., switching from click-morph into live drag-scrubbing). */
  cancelTransition?(): void;
  /** Clears poster-launch opening continuity when seeking directly. */
  clearLaunchContinuity?(): void;
  /** True while a tab-switch, play-launch, or seek-morph animation is in progress. */
  isTransitioning?(): boolean;
  setTheme(mode: ThemeMode): void;
  setReducedMotion(reduced: boolean): void;
  /** On-screen size of the 1920 x 1080 stage, as a fraction of it, so the canvas matches real pixels. */
  setViewScale(scale: number): void;
  /** Releases shared GPU resources while the page is parked off-DOM during client navigation. */
  suspend?(): void;
  /** Re-acquires shared GPU resources and paints synchronously when the page becomes active again. */
  resume?(): void;
  dispose(): void;
}

export interface FilmModule {
  id: ExportFilmId;
  timeline: TimelineData;
  subtitles: SubtitleCue[];
  blueprint: boolean;
  xfade: number;
  /** Timestamp shown as the live idle hero frame before playback starts (when no dedicated poster is provided). */
  previewTime: number;
  /** True only when the preview frame has continuous ambient motion (avoids pointless idle rAF loops). */
  idleAnimated: boolean;
  /** Optional dedicated idle hero poster shown before playback starts (omitted in offline video exports). */
  poster?: (root: HTMLElement, E: StageEngineApi) => void;
  /** Optional continuous canvas stage; when the browser supports it, it draws the whole film instead of the scenes. */
  createStage?: (container: HTMLElement, options: StageCanvasOptions) => StageCanvasController | null;
  /** Optional sculpture instance factory enabling seamless single-canvas morphing across films. */
  createSculpture?: (options: StageCanvasOptions) => import('./sculpture/stage').SculptureFilm;
  scenes: Record<string, SceneBuilder>;
}
