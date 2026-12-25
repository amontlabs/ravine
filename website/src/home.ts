// Home page live walkthrough stage: native vector canvas scenes synced to stereo audio.
// Supports `?watch=architecture` (and `?watch=overview`) for direct sharing.

import './trilogy/trilogy.css';
import { mountChrome } from './chrome';
import { installNavigation, type RouteController } from './nav';
import { PlaybackClock } from './trilogy/clock';
import { activeSubtitleAt, activeTheme, sceneAt, TrilogyEngine } from './trilogy/engine';
import { FILM_ORDER, FILMS, getFilmModule, loadFilmModule } from './trilogy/registry';
import type { FilmId, FilmModule } from './trilogy/types';

export const VIDEOS = FILMS;
export const VIDEO_ORDER = FILM_ORDER;

const SPEEDS = [1, 1.25, 1.5, 2] as const;
const STORAGE_SPEED = 'ravine-trilogy-speed';
const STORAGE_CC = 'ravine-trilogy-cc';
/** How long Play waits for a film's drawing code before the film plays as scenes in words. */
const FILM_WAIT_MS = 15_000;

type FullscreenDocument = Document & {
  webkitFullscreenEnabled?: boolean;
  webkitFullscreenElement?: Element | null;
  webkitExitFullscreen?: () => Promise<void> | void;
};
type FullscreenElement = HTMLElement & {
  webkitRequestFullscreen?: () => Promise<void> | void;
};

export function videoFromQuery(search: string): FilmId {
  const param = new URLSearchParams(search).get('watch');
  return param === 'architecture' ? 'architecture' : 'overview';
}

/** A key held with Cmd, Ctrl or Alt is the browser's or the system's: Cmd+Left goes back a page. */
function hasModifier(event: KeyboardEvent): boolean {
  return event.metaKey || event.ctrlKey || event.altKey;
}

export function formatClock(seconds: number): string {
  const clamped = Math.max(0, Math.floor(Number.isFinite(seconds) ? seconds : 0));
  const mins = Math.floor(clamped / 60);
  const secs = clamped % 60;
  return `${mins}:${secs < 10 ? '0' : ''}${secs}`;
}

function readStoredString(key: string): string | null {
  try {
    return window.localStorage.getItem(key);
  } catch {
    return null;
  }
}

function writeStoredString(key: string, value: string): void {
  try {
    window.localStorage.setItem(key, value);
  } catch {
    /* Storage is optional in private or restricted environments. */
  }
}

export interface StageController {
  select(id: FilmId, options?: { autoplay?: boolean; syncUrl?: boolean }): void;
  play(): void;
  pause(): void;
  seek(seconds: number): void;
  active(): FilmId;
  /** Pauses playback/loops and releases shared GPU resources when parked off-DOM during navigation. */
  suspend(): void;
  /** Re-acquires shared GPU resources and paints synchronously when Home becomes active again. */
  resume(film?: FilmId): void;
  destroy(): void;
}

export function mountStage(root: HTMLElement = document.body): StageController | null {
  const stage = root.querySelector<HTMLElement>('[data-video-stage]');
  const hero = stage?.closest<HTMLElement>('.hero') ?? null;
  const stagePanel = stage?.querySelector<HTMLElement>('.stage-frame') ?? null;
  const viewport = stage?.querySelector<HTMLElement>('[data-stage-viewport]');
  const canvasHost = stage?.querySelector<HTMLElement>('[data-stage-canvas]');
  const audio = stage?.querySelector<HTMLAudioElement>('[data-stage-audio]');
  const subtitleEl = stage?.querySelector<HTMLElement>('[data-stage-subtitle]');
  const playBtn = stage?.querySelector<HTMLButtonElement>('[data-video-play]');
  const playTitle = stage?.querySelector<HTMLElement>('[data-video-play-title]');
  const controlsEl = stage?.querySelector<HTMLElement>('[data-stage-controls]');
  const toggleBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-toggle]');
  const timeNowEl = stage?.querySelector<HTMLElement>('[data-stage-time-now]');
  const timeTotalEl = stage?.querySelector<HTMLElement>('[data-stage-time-total]');
  const chapterWrap = stage?.querySelector<HTMLElement>('[data-stage-chapter-wrap]');
  const chapterBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-chapter-btn]');
  const chapterEl = stage?.querySelector<HTMLElement>('[data-stage-chapter]');
  const chapterMenu = stage?.querySelector<HTMLElement>('[data-stage-chapter-menu]');
  const scrubEl = stage?.querySelector<HTMLElement>('[data-stage-scrub]');
  const scrubFill = stage?.querySelector<HTMLElement>('[data-stage-scrub-fill]');
  const scrubHover = stage?.querySelector<HTMLElement>('[data-stage-scrub-hover]');
  const scrubThumb = stage?.querySelector<HTMLElement>('[data-stage-scrub-thumb]');
  const scrubTicks = stage?.querySelector<HTMLElement>('[data-stage-ticks]');
  const scrubTip = stage?.querySelector<HTMLElement>('[data-stage-tip]');
  const transcriptBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-transcript-btn]');
  const transcriptEl = stage?.querySelector<HTMLElement>('[data-stage-transcript]');
  const ccBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-cc]');
  const speedBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-speed]');
  const muteBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-mute]');
  const fsBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-fullscreen]');
  const endedBox = stage?.querySelector<HTMLElement>('[data-video-ended]');
  const nextBtn = stage?.querySelector<HTMLButtonElement>('[data-video-next]');
  const nextLabel = stage?.querySelector<HTMLElement>('[data-video-next-label]');
  const workshopLink = stage?.querySelector<HTMLAnchorElement>('[data-video-workshop]');
  const replayBtn = stage?.querySelector<HTMLButtonElement>('[data-video-replay]');
  const tabs = [...(stage?.querySelectorAll<HTMLButtonElement>('[data-video-tab]') ?? [])];

  if (!stage || !viewport || !canvasHost || !audio || !playBtn || !endedBox || !tabs.length) {
    return null;
  }

  const engine = new TrilogyEngine(canvasHost);
  let current: FilmId = videoFromQuery(window.location.search);
  let activeModule: FilmModule = getFilmModule(current);
  let initialized = false;
  let state: 'idle' | 'playing' | 'paused' | 'ended' = 'idle';

  // Restore saved CC and playback speed preferences
  const storedCc = readStoredString(STORAGE_CC);
  let captionsOn = storedCc === '0' ? false : true;
  const storedSpeed = Number(readStoredString(STORAGE_SPEED));
  let speedIndex = Math.max(0, SPEEDS.indexOf(storedSpeed as (typeof SPEEDS)[number]));
  let muted = false;

  let rafId = 0;
  let seekFlushRaf = 0;
  let prefetchHandle = 0;
  let prefetchIsIdle = false;
  let pendingAudioSeek: number | null = null;
  let deferredAudioSeek: number | null = null;
  let destroyed = false;
  let suspended = false;
  let inView = true;

  let scrubRect: DOMRect | null = null;
  let stageRootRect: DOMRect | null = null;
  let lastScrubTipText = '';
  let cachedScrubTipWidth = 0;

  const invalidateRects = () => {
    scrubRect = null;
    stageRootRect = null;
    cachedScrubTipWidth = 0;
  };
  const getScrubRect = (): DOMRect | null => {
    if (!scrubEl) return null;
    if (!scrubRect) scrubRect = scrubEl.getBoundingClientRect();
    return scrubRect;
  };
  const activeSceneAt = (t: number) => sceneAt(activeModule.timeline.scenes, t);
  const cancelPrefetch = () => {
    if (!prefetchHandle) return;
    if (prefetchIsIdle && typeof cancelIdleCallback === 'function') {
      cancelIdleCallback(prefetchHandle);
    } else {
      window.clearTimeout(prefetchHandle);
    }
    prefetchHandle = 0;
    prefetchIsIdle = false;
  };
  const prefetchFilm = (id: FilmId) => {
    if (id === 'overview' || destroyed) return;
    void loadFilmModule(id).catch(() => {});
  };

  // Audio playback resilience state
  let buffering = false;
  let startingFromIdle = false;
  let fallbackClock = false;
  let audioUnavailable = false;
  // The chosen film's drawing code is on its way: the stage keeps that film's still picture, and Play waits.
  let filmPending = false;
  let startHeld = false;
  let holdTimer = 0;
  let selection = 0;

  // Monotonic jitter-free 60/120fps visual clock softly slewed to fresh audio ticks
  const clock = new PlaybackClock();
  let visualTime = 0;
  // Continuous monotonic idle clock preserved across tab switches so poster motion & pointer physics never jump.
  const idleOriginPerf = performance.now();
  const idleClock = (now = performance.now()) => 36 + (now - idleOriginPerf) / 1000;
  // Cumulative ambient time added while paused so living motion continues smoothly across pause/resume.
  let ambientOffset = 0;
  let lastAmbientPerf = Number.NaN;
  const liveMotionT = (t: number) => t + ambientOffset;

  // Cached DOM state to eliminate per-frame attribute/text churn
  let lastSubtitleText = '';
  let lastChapterIndex = -1;
  let lastChapterTitle = '';
  let lastClockText = '';
  let lastAriaNow = '';
  let lastAriaMax = '';
  let lastAriaText = '';
  let lastTranscriptIdx = -1;

  let scrubbing = false;
  let scrubDragged = false;
  let scrubDownX = 0;
  let scrubTargetT = 0;
  let scrubDisplayT = 0;
  let lastScrubPerf = Number.NaN;
  let scrubHovered = false;
  let scrubFocused = false;
  let wasPlayingBeforeScrub = false;
  let chapterMenuOpen = false;
  let transcriptOpen = false;
  let fsQuietTimer = 0;
  // Whether the keyboard was the last to move the focus. Only then do the controls it is on stay over a fullscreen
  // film: a click, or a focus the page gives, does not hold them.
  let keyboardFocus = false;
  // What tells those two apart from a focus moved with no key at all, by a screen reader, voice or switch control:
  // the press under way, the page moving the focus, and the window coming back to where the focus was.
  let pressed: Node | null = null;
  let givingFocus = false;
  let focusLeftAt: Element | null = null;

  /** Moves the focus for the page, which scrolls nothing. */
  const giveFocus = (el: HTMLElement | null | undefined) => {
    givingFocus = true;
    el?.focus({ preventScroll: true });
    givingFocus = false;
  };

  let chapterButtons: HTMLButtonElement[] = [];
  let transcriptLineButtons: { btn: HTMLButtonElement; start: number; end: number }[] = [];

  // Cached prefers-reduced-motion query
  const motionQuery = typeof window !== 'undefined' ? window.matchMedia?.('(prefers-reduced-motion: reduce)') ?? null : null;
  let reducedMotion = Boolean(motionQuery?.matches);
  engine.setReducedMotion(reducedMotion);

  const fsDoc = document as FullscreenDocument;
  const fsStage = stage as FullscreenElement;
  const fsSupported = Boolean(
    (fsDoc.fullscreenEnabled || fsDoc.webkitFullscreenEnabled) &&
      (fsStage.requestFullscreen || fsStage.webkitRequestFullscreen),
  );
  if (fsBtn && !fsSupported) fsBtn.hidden = true;

  const duration = () => activeModule.timeline.totalDuration;

  /** Draws the film at `t`, unless its still picture is standing in until its code arrives. */
  const drawAt = (t: number) => {
    if (!filmPending) engine.renderAt(t, liveMotionT(t));
  };

  const syncScrubActive = () => {
    const active = scrubHovered || scrubFocused || scrubbing;
    stage.classList.toggle('is-scrub-active', active);
    if (active && scrubThumb) {
      const total = duration();
      const displayT = state === 'idle' ? 0 : Math.max(0, Math.min(total, visualTime));
      const ratio = total > 0 ? displayT / total : 0;
      scrubThumb.style.left = `${(ratio * 100).toFixed(3)}%`;
    }
  };

  const setBuffering = (next: boolean) => {
    // While a Play waits for the film's code, the sign stays whatever the sound reports: releaseHold() ends it.
    if (buffering === next || (!next && startHeld)) return;
    buffering = next;
    stage.classList.toggle('is-buffering', next);
  };

  const syncCcUi = () => {
    if (!ccBtn) return;
    ccBtn.setAttribute('aria-pressed', String(captionsOn));
    ccBtn.classList.toggle('is-on', captionsOn);
  };

  const syncSpeedUi = () => {
    const rate = SPEEDS[speedIndex];
    audio.defaultPlaybackRate = rate;
    audio.playbackRate = rate;
    if (speedBtn) {
      speedBtn.textContent = `${rate}x`;
      speedBtn.setAttribute('aria-label', `Playback speed ${rate}x`);
    }
  };

  const syncMuteUi = () => {
    if (!muteBtn) return;
    if (audioUnavailable) {
      muteBtn.disabled = true;
      muteBtn.classList.add('is-muted');
      muteBtn.setAttribute('aria-pressed', 'true');
      muteBtn.title = 'Audio unavailable (showing subtitles)';
      return;
    }
    muteBtn.disabled = false;
    muteBtn.setAttribute('aria-pressed', String(muted));
    muteBtn.classList.toggle('is-muted', muted);
    muteBtn.title = muted ? 'Unmute (M)' : 'Mute (M)';
  };

  const enterFallbackClock = (permanentError: boolean) => {
    fallbackClock = true;
    startingFromIdle = false;
    setBuffering(false);
    if (permanentError) audioUnavailable = true;
    captionsOn = true;
    syncCcUi();
    syncMuteUi();
    syncAnchor(visualTime);
    updateSubtitle(visualTime);
  };

  const updateScale = () => {
    invalidateRects();
    const width = viewport.clientWidth;
    if (width > 0) engine.setScale(width / 1920);
  };

  const hideSubtitle = () => {
    if (!subtitleEl) return;
    if (lastSubtitleText !== '') {
      lastSubtitleText = '';
      subtitleEl.textContent = '';
    }
    subtitleEl.classList.remove('is-visible');
  };

  const clearFsQuiet = () => {
    if (fsQuietTimer) {
      window.clearTimeout(fsQuietTimer);
      fsQuietTimer = 0;
    }
    stage.classList.remove('is-fs-quiet');
  };

  const scheduleFsQuiet = () => {
    clearFsQuiet();
    const isFs = stage.classList.contains('is-fullscreen');
    if (!isFs || state !== 'playing' || scrubbing || chapterMenuOpen) return;
    fsQuietTimer = window.setTimeout(() => {
      if (
        !destroyed &&
        stage.classList.contains('is-fullscreen') &&
        state === 'playing' &&
        !scrubbing &&
        !chapterMenuOpen &&
        !(keyboardFocus && controlsEl?.contains(document.activeElement))
      ) {
        stage.classList.add('is-fs-quiet');
      }
    }, 2500);
  };

  const closeChapterMenu = (returnFocus = false) => {
    if (!chapterMenuOpen) return;
    chapterMenuOpen = false;
    if (chapterMenu) chapterMenu.hidden = true;
    if (chapterBtn) {
      chapterBtn.setAttribute('aria-expanded', 'false');
      if (returnFocus) giveFocus(chapterBtn);
    }
    scheduleFsQuiet();
  };

  /** Moves to a chapter in the menu. The menu scrolls itself to it, and the page stays where it is. */
  const focusChapter = (item: HTMLButtonElement | undefined) => {
    if (!item || !chapterMenu) return;
    giveFocus(item);
    const bottom = item.offsetTop + item.offsetHeight;
    if (item.offsetTop < chapterMenu.scrollTop) chapterMenu.scrollTop = item.offsetTop;
    else if (bottom > chapterMenu.scrollTop + chapterMenu.clientHeight) chapterMenu.scrollTop = bottom - chapterMenu.clientHeight;
  };

  const openChapterMenu = () => {
    if (!chapterMenu || !chapterBtn || !chapterButtons.length) return;
    chapterMenuOpen = true;
    chapterMenu.hidden = false;
    chapterBtn.setAttribute('aria-expanded', 'true');
    clearFsQuiet();
    focusChapter(chapterButtons[Math.max(0, lastChapterIndex)] ?? chapterButtons[0]);
  };

  const setTranscriptOpen = (next: boolean) => {
    if (!transcriptEl || transcriptOpen === next) return;
    transcriptOpen = next;
    // The page keeps the frame's height beside the transcript. In fullscreen the frame has the screen's.
    if (transcriptOpen && stagePanel && hero && !stage.classList.contains('is-fullscreen')) {
      const currentH = stagePanel.getBoundingClientRect().height;
      if (currentH > 0) hero.style.setProperty('--stage-open-h', `${Math.round(currentH)}px`);
    }
    transcriptEl.hidden = !transcriptOpen;
    hero?.classList.toggle('is-transcript-open', transcriptOpen);
    transcriptBtn?.setAttribute('aria-expanded', String(transcriptOpen));
    transcriptBtn?.classList.toggle('is-on', transcriptOpen);
    if (transcriptOpen) highlightTranscript(state === 'idle' ? 0 : visualTime);
    requestAnimationFrame(updateScale);
  };

  const setState = (next: 'idle' | 'playing' | 'paused' | 'ended') => {
    const focused = document.activeElement;
    const focusInsideStage = stage.contains(focused);
    // Play and the end card's buttons leave the screen with the start they ask for.
    const focusLeaves = (next === 'playing' || next === 'paused') && (focused === playBtn || endedBox.contains(focused));
    state = next;
    stage.classList.toggle('is-idle', next === 'idle');
    stage.classList.toggle('is-playing', next === 'playing');
    stage.classList.toggle('is-paused', next === 'paused');
    stage.classList.toggle('is-ended', next === 'ended');
    hero?.classList.toggle('is-playing', next === 'playing');
    controlsEl?.setAttribute('aria-hidden', String(next === 'idle'));
    endedBox.hidden = next !== 'ended';
    if (toggleBtn) {
      toggleBtn.setAttribute('aria-label', next === 'playing' ? 'Pause' : 'Play');
      toggleBtn.title = next === 'playing' ? 'Pause (Space)' : 'Play (Space)';
    }
    if (next !== 'playing') {
      setBuffering(false);
      startingFromIdle = false;
      clearFsQuiet();
    } else {
      scheduleFsQuiet();
    }
    if (next !== 'idle') {
      engine.setIdlePointer(null);
    }
    if (next === 'idle' || next === 'ended') {
      hideSubtitle();
      closeChapterMenu();
    }
    if (focusLeaves) {
      keyboardFocus = false;
      giveFocus(toggleBtn);
    }
    if (next === 'ended' && focusInsideStage) {
      keyboardFocus = false;
      const target = nextBtn && !nextBtn.hidden ? nextBtn : workshopLink;
      giveFocus(target);
    }
  };

  const updateSubtitle = (t: number) => {
    if (!subtitleEl) return;
    if (!captionsOn || state === 'idle' || state === 'ended' || startingFromIdle || startHeld) {
      hideSubtitle();
      return;
    }
    const cue = activeSubtitleAt(activeModule.subtitles, t);
    if (cue) {
      if (lastSubtitleText !== cue.text) {
        lastSubtitleText = cue.text;
        subtitleEl.textContent = cue.text;
      }
      subtitleEl.classList.add('is-visible');
    } else {
      subtitleEl.classList.remove('is-visible');
    }
  };

  const highlightTranscript = (t: number) => {
    if (!transcriptOpen || !transcriptLineButtons.length) return;
    let activeIdx = -1;
    if (state !== 'idle') {
      for (let i = 0; i < transcriptLineButtons.length; i++) {
        const item = transcriptLineButtons[i];
        if (t >= item.start && t <= item.end) {
          activeIdx = i;
          break;
        }
      }
    }
    if (activeIdx === lastTranscriptIdx) return;
    if (lastTranscriptIdx >= 0) transcriptLineButtons[lastTranscriptIdx]?.btn.classList.remove('is-current');
    if (activeIdx >= 0) transcriptLineButtons[activeIdx]?.btn.classList.add('is-current');
    lastTranscriptIdx = activeIdx;
  };

  const updateChrome = (t: number) => {
    const total = duration();
    const clamped = Math.max(0, Math.min(total, t));
    const displayT = state === 'idle' ? 0 : clamped;
    const ratio = total > 0 ? displayT / total : 0;

    if (scrubFill) scrubFill.style.transform = `scaleX(${ratio.toFixed(5)})`;
    // Only touch layout property `left` on the thumb while it is actually visible (hovered/focused/scrubbing).
    if (scrubThumb && (scrubHovered || scrubFocused || scrubbing)) {
      scrubThumb.style.left = `${(ratio * 100).toFixed(3)}%`;
    }

    const scene = activeSceneAt(displayT);
    const chapter = scene?.title ?? '';
    const chapterIdx = scene?.index ?? 0;

    if (scrubEl) {
      const maxStr = String(Math.round(total));
      const nowStr = String(Math.round(displayT));
      const valueText = chapter
        ? `${formatClock(displayT)} of ${FILMS[current].duration}, ${chapter}`
        : `${formatClock(displayT)} of ${FILMS[current].duration}`;
      if (maxStr !== lastAriaMax) {
        lastAriaMax = maxStr;
        scrubEl.setAttribute('aria-valuemax', maxStr);
      }
      if (nowStr !== lastAriaNow) {
        lastAriaNow = nowStr;
        scrubEl.setAttribute('aria-valuenow', nowStr);
      }
      if (valueText !== lastAriaText) {
        lastAriaText = valueText;
        scrubEl.setAttribute('aria-valuetext', valueText);
      }
    }

    const nowText = state === 'idle' ? FILMS[current].duration : formatClock(displayT);
    const totalText = state === 'idle' ? '' : ` / ${FILMS[current].duration}`;
    const clockText = `${nowText}${totalText}`;
    if (clockText !== lastClockText) {
      lastClockText = clockText;
      if (timeNowEl) timeNowEl.textContent = nowText;
      if (timeTotalEl) timeTotalEl.textContent = totalText;
    }

    if (chapterEl && chapter !== lastChapterTitle) {
      lastChapterTitle = chapter;
      chapterEl.textContent = chapter;
    }
    const activeBtnIdx = Math.min(chapterIdx, chapterButtons.length - 1);
    if (activeBtnIdx !== lastChapterIndex) {
      if (lastChapterIndex >= 0) chapterButtons[lastChapterIndex]?.classList.remove('is-current');
      if (activeBtnIdx >= 0) chapterButtons[activeBtnIdx]?.classList.add('is-current');
      lastChapterIndex = activeBtnIdx;
    }

    highlightTranscript(displayT);
  };

  const positionScrubTip = (ratio: number, t: number) => {
    if (!scrubEl || !scrubTip) return;
    const rect = getScrubRect();
    const scene = activeSceneAt(t);
    const nextText = scene ? `${formatClock(t)} · ${scene.title}` : formatClock(t);
    if (nextText !== lastScrubTipText) {
      lastScrubTipText = nextText;
      scrubTip.textContent = nextText;
      cachedScrubTipWidth = scrubTip.offsetWidth;
    } else if (!cachedScrubTipWidth) {
      cachedScrubTipWidth = scrubTip.offsetWidth;
    }
    if (!rect || rect.width <= 0) {
      scrubTip.style.left = `${(ratio * 100).toFixed(2)}%`;
      return;
    }
    const half = (cachedScrubTipWidth || 120) / 2;
    const pad = 8;
    const rawX = ratio * rect.width;
    const minX = Math.min(rect.width / 2, half + pad);
    const maxX = Math.max(rect.width / 2, rect.width - half - pad);
    const clampedX = Math.max(minX, Math.min(maxX, rawX));
    scrubTip.style.left = `${clampedX.toFixed(1)}px`;
  };

  const renderChapterControls = (mod: FilmModule) => {
    const total = mod.timeline.totalDuration;
    if (scrubTicks) {
      scrubTicks.innerHTML = mod.timeline.scenes
        .slice(1)
        .map((s) => `<span class="stage-tick" style="left:${((s.start / total) * 100).toFixed(3)}%"></span>`)
        .join('');
    }
    chapterButtons = [];
    lastChapterIndex = -1;
    if (chapterMenu) {
      chapterMenu.replaceChildren();
      for (const s of mod.timeline.scenes) {
        if (!s.lines.length) continue;
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'stage-chapter-item';
        btn.setAttribute('role', 'menuitem');
        btn.tabIndex = -1;
        const timeSpan = document.createElement('span');
        timeSpan.className = 'stage-chapter-item-time';
        timeSpan.textContent = formatClock(s.start);
        const titleSpan = document.createElement('span');
        titleSpan.textContent = s.title;
        btn.append(timeSpan, titleSpan);
        btn.addEventListener('click', () => {
          keyboardFocus = false;
          closeChapterMenu(chapterMenu.contains(document.activeElement));
          seek(s.start);
          if (state !== 'playing') play();
        });
        chapterMenu.appendChild(btn);
        chapterButtons.push(btn);
      }
    }
  };

  const renderTranscript = (mod: FilmModule) => {
    transcriptLineButtons = [];
    lastTranscriptIdx = -1;
    if (!transcriptEl) return;
    transcriptEl.replaceChildren();
    for (const scene of mod.timeline.scenes) {
      if (!scene.lines.length) continue;
      const group = document.createElement('div');
      group.className = 'stage-transcript-group';
      const heading = document.createElement('p');
      heading.className = 'stage-transcript-heading';
      heading.textContent = `${formatClock(scene.start)} · ${scene.title}`;
      group.appendChild(heading);

      for (const line of scene.lines) {
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'stage-transcript-line';
        const timeSpan = document.createElement('span');
        timeSpan.className = 'stage-transcript-time';
        timeSpan.textContent = formatClock(line.start);
        const textSpan = document.createElement('span');
        textSpan.textContent = line.text;
        btn.append(timeSpan, textSpan);
        btn.addEventListener('click', () => {
          seek(line.start);
          if (state !== 'playing') play();
        });
        group.appendChild(btn);
        transcriptLineButtons.push({ btn, start: line.start, end: line.end });
      }
      transcriptEl.appendChild(group);
    }
  };

  const syncQuery = (id: FilmId) => {
    try {
      const url = new URL(window.location.href);
      if (id === 'overview') url.searchParams.delete('watch');
      else url.searchParams.set('watch', id);
      // The entry keeps its state: the router names the visit in it.
      window.history.replaceState(window.history.state, '', url.pathname + url.search + url.hash);
    } catch {
      /* History updates are optional in restricted environments. */
    }
  };

  const canTrustAudioTime = () =>
    !fallbackClock && audio.readyState >= 2 && deferredAudioSeek === null && !audio.seeking && Number.isFinite(audio.currentTime);

  const syncAnchor = (t: number) => {
    visualTime = t;
    clock.reset(t);
  };

  const stopLoop = () => {
    lastAmbientPerf = Number.NaN;
    if (rafId) {
      cancelAnimationFrame(rafId);
      rafId = 0;
    }
  };

  const canAnimateAmbient = () => !suspended && !reducedMotion && inView && !document.hidden;

  const finishPlayback = () => {
    stopLoop();
    const total = duration();
    syncAnchor(total);
    drawAt(total);
    setState('ended');
    updateChrome(total);
  };

  const tick = (now: number) => {
    rafId = 0;
    if (destroyed || suspended) return;
    // Only the idle poster moves while the film's code is pending.
    if (filmPending && (scrubbing || state !== 'idle')) return;

    if (scrubbing && scrubDragged) {
      const dtSec = Number.isNaN(lastScrubPerf) ? 1 / 60 : Math.min(0.05, Math.max(0, (now - lastScrubPerf) / 1000));
      lastScrubPerf = now;
      if (reducedMotion) {
        scrubDisplayT = scrubTargetT;
      } else {
        const k = 1 - Math.exp(-dtSec * 22);
        scrubDisplayT += (scrubTargetT - scrubDisplayT) * k;
        if (Math.abs(scrubTargetT - scrubDisplayT) < 0.004) scrubDisplayT = scrubTargetT;
      }
      engine.renderAt(scrubDisplayT, liveMotionT(scrubDisplayT));
      rafId = requestAnimationFrame(tick);
      return;
    }

    if (state === 'idle') {
      lastAmbientPerf = Number.NaN;
      if (canAnimateAmbient() && (activeModule.idleAnimated || engine.isTransitioning())) {
        engine.renderIdle(idleClock(now));
        rafId = requestAnimationFrame(tick);
      }
      return;
    }

    if (state === 'paused') {
      if (canAnimateAmbient() && (engine.hasCanvasStage() || engine.isTransitioning())) {
        if (!Number.isNaN(lastAmbientPerf)) {
          const dtSec = Math.min(0.05, Math.max(0, (now - lastAmbientPerf) / 1000));
          ambientOffset += dtSec;
        }
        lastAmbientPerf = now;
        engine.renderAt(visualTime, liveMotionT(visualTime));
        rafId = requestAnimationFrame(tick);
      } else {
        lastAmbientPerf = Number.NaN;
      }
      return;
    }

    if (state === 'playing') {
      const rate = SPEEDS[speedIndex];

      if (fallbackClock) {
        lastAmbientPerf = Number.NaN;
        visualTime = clock.step(now, rate, null, true);
        if (visualTime >= duration()) {
          finishPlayback();
          return;
        }
        engine.renderAt(visualTime, liveMotionT(visualTime));
        updateChrome(visualTime);
        updateSubtitle(visualTime);
        rafId = requestAnimationFrame(tick);
        return;
      }

      const audioT =
        deferredAudioSeek !== null || audio.seeking
          ? null
          : Number.isFinite(audio.currentTime)
            ? audio.currentTime
            : visualTime;
      if (startingFromIdle && audio.readyState < 2 && audioT === 0) {
        // Run the launch settle immediately and keep particles alive at t = 0 while initial audio buffers.
        if (!Number.isNaN(lastAmbientPerf)) {
          const dtSec = Math.min(0.05, Math.max(0, (now - lastAmbientPerf) / 1000));
          ambientOffset += dtSec;
        }
        lastAmbientPerf = now;
        engine.renderAt(0, liveMotionT(0));
        rafId = requestAnimationFrame(tick);
        return;
      }

      if (deferredAudioSeek !== null || audio.seeking) {
        setBuffering(true);
        if (!Number.isNaN(lastAmbientPerf)) {
          const dtSec = Math.min(0.05, Math.max(0, (now - lastAmbientPerf) / 1000));
          ambientOffset += dtSec;
        }
        lastAmbientPerf = now;
        clock.reset(visualTime);
        engine.renderAt(visualTime, liveMotionT(visualTime));
        updateChrome(visualTime);
        updateSubtitle(visualTime);
        rafId = requestAnimationFrame(tick);
        return;
      }

      lastAmbientPerf = Number.NaN;
      if (startingFromIdle) {
        startingFromIdle = false;
        if (audioT !== null) syncAnchor(audioT);
      }

      const audioAdvancing = !audio.paused && audio.readyState >= 2;
      // With only the moment shown at hand (readyState 2) the sound stands still, though it is not paused.
      if (audioAdvancing && audio.readyState >= 3) setBuffering(false);
      visualTime = clock.step(now, rate, audioAdvancing ? audioT : null, audioAdvancing);

      const total = duration();
      if (visualTime >= total) visualTime = total;

      engine.renderAt(visualTime, liveMotionT(visualTime));
      updateChrome(visualTime);
      updateSubtitle(visualTime);
      rafId = requestAnimationFrame(tick);
    }
  };

  const ensureLoop = () => {
    if (destroyed || suspended || rafId || startHeld) return;
    if (
      state === 'playing' ||
      (scrubbing && scrubDragged) ||
      (canAnimateAmbient() &&
        ((state === 'idle' && (activeModule.idleAnimated || engine.isTransitioning())) ||
          (state === 'paused' && (engine.hasCanvasStage() || engine.isTransitioning()))))
    ) {
      rafId = requestAnimationFrame(tick);
    }
  };

  const applyAudioSeek = (target: number) => {
    if (audio.readyState < 2) {
      deferredAudioSeek = target;
      return;
    }
    deferredAudioSeek = null;
    try {
      audio.currentTime = target;
      if (!audio.seeking && Math.abs(audio.currentTime - target) > 0.5) {
        deferredAudioSeek = target;
      }
    } catch {
      deferredAudioSeek = target;
    }
  };

  const flushAudioSeek = () => {
    seekFlushRaf = 0;
    if (pendingAudioSeek === null || fallbackClock) return;
    const target = pendingAudioSeek;
    pendingAudioSeek = null;
    applyAudioSeek(target);
  };

  const seek = (
    seconds: number,
    { throttleAudio = false, animate = true }: { throttleAudio?: boolean; animate?: boolean } = {},
  ) => {
    const total = duration();
    const target = Math.max(0, Math.min(total, seconds));
    const fromIdleOrEnded = state === 'idle' || state === 'ended';
    const shouldMorph =
      animate && !reducedMotion && engine.hasCanvasStage() && (fromIdleOrEnded || Math.abs(target - visualTime) >= 0.08);
    startingFromIdle = false;
    setBuffering(false);
    engine.clearLaunchContinuity();
    if (fromIdleOrEnded) {
      lastAmbientPerf = performance.now();
      setState('paused');
    }
    if (!fallbackClock) {
      if (throttleAudio) {
        pendingAudioSeek = target;
        if (!seekFlushRaf) seekFlushRaf = requestAnimationFrame(flushAudioSeek);
      } else {
        pendingAudioSeek = null;
        applyAudioSeek(target);
      }
    }
    syncAnchor(target);
    if (shouldMorph) {
      engine.seekSmooth(target, liveMotionT(target), 0.36);
    } else {
      drawAt(target);
    }
    updateChrome(target);
    updateSubtitle(target);
    ensureLoop();
  };

  const releaseHold = () => {
    startHeld = false;
    window.clearTimeout(holdTimer);
    setBuffering(false);
  };

  /** Keeps the Play just asked for until the film's code arrives, or is given up on. */
  const holdStart = () => {
    if (startHeld) return;
    if (state === 'idle' || state === 'ended') {
      ambientOffset = 0;
      deferredAudioSeek = null;
      try {
        audio.currentTime = 0;
      } catch {
        /* Seeking before metadata is optional. */
      }
      syncAnchor(0);
    }
    stopLoop();
    startHeld = true;
    setState('playing');
    setBuffering(true);
    hideSubtitle();
    updateChrome(visualTime);
    // A browser lets sound start only from a click. Playing the element inside this one, and pausing it before
    // anything is heard, lets the play() that follows the code's arrival make sound.
    if (!audioUnavailable) {
      const unlock = audio.play?.();
      audio.pause?.();
      unlock?.catch?.(() => {});
    }
    holdTimer = window.setTimeout(filmGivenUp, FILM_WAIT_MS);
  };

  const play = () => {
    if (filmPending) holdStart();
    else start(state);
  };

  /** Starts or resumes playback, `from` being how the stage stands. */
  const start = (from: typeof state) => {
    const fromIdle = from === 'idle';
    const fromEnded = from === 'ended';
    const fromIdleOrEnded = fromIdle || fromEnded;
    if (fromIdleOrEnded) {
      ambientOffset = 0;
      lastAmbientPerf = Number.NaN;
      deferredAudioSeek = null;
      if (!fallbackClock) {
        try {
          audio.currentTime = 0;
        } catch {
          /* Seeking before metadata is optional. */
        }
      }
      syncAnchor(0);
    } else {
      lastAmbientPerf = Number.NaN;
      syncAnchor(canTrustAudioTime() ? audio.currentTime : visualTime);
    }

    const rate = SPEEDS[speedIndex];
    const launchDur = Math.min(0.42, 0.38 / rate);

    if (audioUnavailable) {
      enterFallbackClock(true);
      setState('playing');
      if (fromIdle) engine.launchFromPoster(0, liveMotionT(0), launchDur);
      else if (fromEnded) engine.seekSmooth(0, liveMotionT(0), 0.4);
      else drawAt(visualTime);
      updateChrome(visualTime);
      updateSubtitle(visualTime);
      ensureLoop();
      return;
    }

    const needsInitialBuffer = fromIdleOrEnded && audio.readyState < 2 && !fallbackClock;
    startingFromIdle = needsInitialBuffer;
    setState('playing');
    if (fromIdle) {
      if (needsInitialBuffer) {
        setBuffering(true);
        lastAmbientPerf = performance.now();
      }
      engine.launchFromPoster(0, liveMotionT(0), launchDur);
      updateChrome(visualTime);
      updateSubtitle(visualTime);
    } else if (fromEnded) {
      if (needsInitialBuffer) {
        setBuffering(true);
        lastAmbientPerf = performance.now();
      }
      engine.seekSmooth(0, liveMotionT(0), 0.4);
      updateChrome(visualTime);
      updateSubtitle(visualTime);
    } else if (needsInitialBuffer) {
      setBuffering(true);
      lastAmbientPerf = performance.now();
    } else {
      drawAt(visualTime);
      updateChrome(visualTime);
      updateSubtitle(visualTime);
    }

    const attempt = audio.play?.();
    if (attempt && typeof attempt.catch === 'function') {
      attempt.catch((error: unknown) => {
        // A pause, or another source, cut this play short: the sound has not failed.
        if ((error as { name?: unknown } | null)?.name === 'AbortError') return;
        if (!destroyed && state === 'playing' && !filmPending) {
          enterFallbackClock(false);
          drawAt(visualTime);
          updateChrome(visualTime);
          updateSubtitle(visualTime);
          ensureLoop();
        }
      });
    }
    ensureLoop();
  };

  const pause = () => {
    const wasHeld = startHeld;
    if (wasHeld) releaseHold();
    audio.pause?.();
    if (state === 'playing') {
      const t = !wasHeld && canTrustAudioTime() ? audio.currentTime : visualTime;
      syncAnchor(t);
      lastAmbientPerf = performance.now();
      setState('paused');
      drawAt(t);
      updateChrome(t);
      updateSubtitle(t);
    }
    if (state === 'paused' && canAnimateAmbient() && (engine.hasCanvasStage() || engine.isTransitioning())) {
      ensureLoop();
    } else {
      stopLoop();
    }
  };

  const togglePlay = () => {
    if (state === 'playing') pause();
    else play();
  };

  /** Starts a Play that waited for the film's code, or ends the film if its end was chosen meanwhile. */
  const startWaited = (from: 'idle' | 'paused') => {
    if (visualTime >= duration()) finishPlayback();
    else start(from);
  };

  /** The film's code is here: its stage takes the still picture's place, and a held Play starts. */
  const filmArrived = (fullMod: FilmModule) => {
    if (activeModule === fullMod) return;
    const held = startHeld;
    if (held) releaseHold();
    filmPending = false;
    activeModule = fullMod;
    // resume() loads it when the page comes back.
    if (suspended) return;
    const fromStart = held && !scrubbing && visualTime === 0;
    const showPoster = state === 'idle' || fromStart;
    engine.load(fullMod, state === 'idle' ? fullMod.previewTime : visualTime, {
      showPoster,
      motionT: showPoster ? idleClock(performance.now()) : liveMotionT(visualTime),
    });
    updateScale();
    // A drag that is still going keeps the sound waiting; letting go of it plays.
    if (held && !scrubbing) startWaited(fromStart ? 'idle' : 'paused');
    else ensureLoop();
  };

  /** The film's code did not come: its scenes in words take the still picture's place. */
  const filmGivenUp = () => {
    if (!filmPending) return;
    const held = startHeld;
    if (held) releaseHold();
    filmPending = false;
    if (suspended) return;
    if (held && !scrubbing) startWaited(visualTime === 0 ? 'idle' : 'paused');
    else {
      if (state !== 'idle') drawAt(visualTime);
      ensureLoop();
    }
  };

  const triggerCrossfade = () => {
    if (reducedMotion || !initialized) return;
    canvasHost.classList.add('is-fading');
    requestAnimationFrame(() => {
      if (!destroyed) canvasHost.classList.remove('is-fading');
    });
  };

  /** Forgets a drag of the timeline still under way: its release then does nothing. */
  const dropScrub = () => {
    if (!scrubbing) return;
    scrubbing = false;
    scrubDragged = false;
    lastScrubPerf = Number.NaN;
    scrubEl?.classList.remove('is-scrubbing');
    syncScrubActive();
  };

  const select = (id: FilmId, { autoplay = false, syncUrl = true }: { autoplay?: boolean; syncUrl?: boolean } = {}) => {
    if (initialized && id === current && !autoplay) return;

    const entry = FILMS[id];
    const mod = getFilmModule(id);
    const changed = !initialized || current !== id || audio.getAttribute('src') !== entry.audioSrc;
    current = id;
    activeModule = mod;
    stage.dataset.active = id;

    for (const tab of tabs) {
      const selected = tab.dataset.videoTab === id;
      tab.classList.toggle('is-active', selected);
      tab.setAttribute('aria-selected', String(selected));
      tab.tabIndex = selected ? 0 : -1;
    }
    stagePanel?.setAttribute('aria-labelledby', `tab-${id}`);

    playBtn.setAttribute('aria-label', `Play ${entry.title}, ${entry.durationSpoken}`);
    if (playTitle) playTitle.textContent = entry.playLabel;

    if (nextBtn && workshopLink) {
      if (entry.nextId && entry.nextLabel) {
        nextBtn.hidden = false;
        workshopLink.hidden = true;
        if (nextLabel) nextLabel.textContent = entry.nextLabel;
      } else {
        nextBtn.hidden = true;
        workshopLink.hidden = false;
      }
    }

    const seq = ++selection;
    dropScrub();
    if (startHeld) releaseHold();
    // A film without a stage of its own yet is one whose drawing code is still to be fetched.
    filmPending = !mod.createStage;
    fallbackClock = false;
    audioUnavailable = false;
    syncMuteUi();

    const rate = SPEEDS[speedIndex];
    audio.defaultPlaybackRate = rate;
    audio.muted = muted;
    audio.preload = 'metadata';

    if (changed) {
      audio.pause?.();
      if (audio.getAttribute('src') !== entry.audioSrc) {
        audio.setAttribute('src', entry.audioSrc);
      }
      audio.playbackRate = rate;
    } else if (!autoplay) {
      audio.pause?.();
      try {
        audio.currentTime = 0;
      } catch {
        /* Seeking before metadata is optional. */
      }
    }

    if (syncUrl) syncQuery(id);

    ambientOffset = 0;
    lastAmbientPerf = Number.NaN;
    pendingAudioSeek = null;
    deferredAudioSeek = null;
    lastClockText = '';
    lastChapterTitle = '';
    lastAriaNow = '';
    lastAriaMax = '';
    lastAriaText = '';
    renderChapterControls(mod);
    renderTranscript(mod);
    if (!engine.hasCanvasStage()) triggerCrossfade();
    const showPoster = (!autoplay || filmPending) && Boolean(mod.poster || mod.createStage);
    const loadMotionT = showPoster ? idleClock(performance.now()) : 0;
    const transitionDur = initialized ? (autoplay ? 0.42 : 0.62) : 0;
    engine.load(mod, autoplay && !filmPending ? 0 : mod.previewTime, {
      showPoster,
      motionT: loadMotionT,
      transitionDur,
    });
    updateScale();
    if (filmPending) {
      void loadFilmModule(id).then(
        (fullMod) => {
          if (!destroyed && seq === selection) filmArrived(fullMod);
        },
        () => {
          if (!destroyed && seq === selection) filmGivenUp();
        },
      );
    }
    initialized = true;

    if (autoplay) {
      syncAnchor(0);
      setState('idle');
      play();
    } else {
      syncAnchor(0);
      setTranscriptOpen(false);
      setState('idle');
      updateChrome(0);
      ensureLoop();
    }
  };

  // --- Event listeners ---

  playBtn.addEventListener('click', (event) => {
    event.stopPropagation();
    play();
  });

  toggleBtn?.addEventListener('click', () => togglePlay());

  const onStart = (event: MouseEvent) => (event.target as Element).closest('[data-video-ended], [data-video-play]') !== null;
  // Whether the last single click was beside the picture: on what starts a film, or in the menu of its chapters. Both leave
  // the page as they are clicked, so the second click of a double click lands on the picture, and is theirs.
  let clickedBeside = false;
  const onPicture = (event: MouseEvent) => !onStart(event) && !(clickedBeside && event.detail > 1);

  viewport.addEventListener('click', (event) => {
    if (onPicture(event)) togglePlay();
  });

  viewport.addEventListener('dblclick', (event) => {
    if (fsSupported && onPicture(event)) toggleFullscreen();
  });

  viewport.addEventListener('pointerenter', () => {
    if (state !== 'idle' || reducedMotion) return;
    stageRootRect = engine.root.getBoundingClientRect();
  });

  viewport.addEventListener('pointermove', (event) => {
    if (state !== 'idle' || reducedMotion || event.pointerType === 'touch') return;
    const rect = stageRootRect ?? (stageRootRect = engine.root.getBoundingClientRect());
    if (rect.width <= 0 || rect.height <= 0) return;
    engine.setIdlePointer({
      x: ((event.clientX - rect.left) / rect.width) * 1920,
      y: ((event.clientY - rect.top) / rect.height) * 1080,
    });
  });

  viewport.addEventListener('pointerleave', () => {
    stageRootRect = null;
    engine.setIdlePointer(null);
  });

  viewport.addEventListener('pointercancel', () => {
    stageRootRect = null;
    engine.setIdlePointer(null);
  });

  const flushDeferredAudioSeek = () => {
    if (fallbackClock || deferredAudioSeek === null) return;
    applyAudioSeek(deferredAudioSeek);
  };
  audio.addEventListener('loadedmetadata', flushDeferredAudioSeek);
  audio.addEventListener('loadeddata', flushDeferredAudioSeek);

  audio.addEventListener('play', () => {
    // The event arrives after the fact: an element paused again since then has nothing to report.
    if (audio.paused) return;
    if (suspended) {
      // A media key or the system's controls, with Home off the document: nothing on screen could stop the sound.
      audio.pause?.();
      return;
    }
    if (fallbackClock) return;
    if (filmPending) {
      // A media key or the system's controls started the sound during the wait: it waits like Play.
      audio.pause?.();
      play();
      return;
    }
    if (state !== 'playing') {
      syncAnchor(canTrustAudioTime() ? audio.currentTime : visualTime);
      setState('playing');
      ensureLoop();
    }
  });

  audio.addEventListener('playing', () => {
    if (fallbackClock || filmPending) return;
    const wasStarting = startingFromIdle;
    startingFromIdle = false;
    if (deferredAudioSeek !== null && audio.readyState >= 2) {
      applyAudioSeek(deferredAudioSeek);
    }
    const trusted = canTrustAudioTime();
    if (trusted) setBuffering(false);
    const t = trusted ? audio.currentTime : visualTime;
    if (wasStarting || (trusted && Math.abs(t - visualTime) > 0.15)) {
      syncAnchor(t);
    }
    if (state === 'playing') {
      drawAt(visualTime);
      updateChrome(visualTime);
      updateSubtitle(visualTime);
    }
  });

  audio.addEventListener('canplay', () => {
    if (fallbackClock) return;
    flushDeferredAudioSeek();
    if (deferredAudioSeek === null && !audio.seeking) setBuffering(false);
  });

  audio.addEventListener('waiting', () => {
    if (state === 'playing' && !fallbackClock) setBuffering(true);
  });

  audio.addEventListener('stalled', () => {
    if (state === 'playing' && !fallbackClock && audio.readyState < 3) setBuffering(true);
  });

  audio.addEventListener('error', () => {
    if (destroyed) return;
    if (state === 'playing' && !filmPending) {
      enterFallbackClock(true);
      drawAt(visualTime);
      updateChrome(visualTime);
      updateSubtitle(visualTime);
      ensureLoop();
    } else {
      audioUnavailable = true;
      syncMuteUi();
    }
  });

  audio.addEventListener('pause', () => {
    if (state === 'playing' && audio.paused && !scrubbing && !audio.ended && !fallbackClock && !filmPending) {
      syncAnchor(canTrustAudioTime() ? audio.currentTime : visualTime);
      lastAmbientPerf = performance.now();
      setState('paused');
      if (canAnimateAmbient() && (engine.hasCanvasStage() || engine.isTransitioning())) {
        ensureLoop();
      } else {
        stopLoop();
      }
    }
  });

  audio.addEventListener('ended', () => {
    if (fallbackClock || filmPending) return;
    finishPlayback();
  });

  audio.addEventListener('seeked', () => {
    if (scrubbing || fallbackClock) return;
    if (deferredAudioSeek !== null) {
      flushDeferredAudioSeek();
      return;
    }
    // The place is there, but maybe nothing after it: `canplay` or `playing` tells when the sound can go on.
    if (state !== 'playing' || audio.readyState >= 3) setBuffering(false);
    const t = Number.isFinite(audio.currentTime) ? audio.currentTime : visualTime;
    syncAnchor(t);
    if (state !== 'idle') {
      drawAt(t);
      updateChrome(t);
      updateSubtitle(t);
    }
  });

  replayBtn?.addEventListener('click', () => {
    if (!fallbackClock) {
      try {
        audio.currentTime = 0;
      } catch {
        /* Ignore seek errors in non-media environments. */
      }
    }
    syncAnchor(0);
    play();
  });

  nextBtn?.addEventListener('click', () => {
    const next = FILMS[current].nextId;
    if (!next) return;
    const focused = document.activeElement === nextBtn;
    select(next, { autoplay: true });
    // Between the two films the stage is idle for a moment, so the start itself does not see this button.
    if (focused) {
      keyboardFocus = false;
      giveFocus(toggleBtn);
    }
  });

  ccBtn?.addEventListener('click', () => {
    captionsOn = !captionsOn;
    writeStoredString(STORAGE_CC, captionsOn ? '1' : '0');
    syncCcUi();
    updateSubtitle(visualTime);
  });

  speedBtn?.addEventListener('click', () => {
    speedIndex = (speedIndex + 1) % SPEEDS.length;
    const rate = SPEEDS[speedIndex];
    writeStoredString(STORAGE_SPEED, String(rate));
    syncSpeedUi();
    if (state === 'playing' && !startHeld) {
      syncAnchor(canTrustAudioTime() ? audio.currentTime : visualTime);
    }
  });

  muteBtn?.addEventListener('click', () => {
    if (audioUnavailable) return;
    muted = !muted;
    audio.muted = muted;
    syncMuteUi();
  });

  const syncFullscreen = () => {
    const fsEl = fsDoc.fullscreenElement ?? fsDoc.webkitFullscreenElement ?? null;
    const isFs = fsEl === stage;
    stage.classList.toggle('is-fullscreen', isFs);
    if (fsBtn) {
      fsBtn.setAttribute('aria-pressed', String(isFs));
      fsBtn.title = isFs ? 'Exit fullscreen (F)' : 'Fullscreen (F)';
    }
    if (isFs) scheduleFsQuiet();
    else clearFsQuiet();
    requestAnimationFrame(updateScale);
  };

  const toggleFullscreen = () => {
    if (!fsSupported) return;
    const fsEl = fsDoc.fullscreenElement ?? fsDoc.webkitFullscreenElement ?? null;
    if (fsEl === stage) {
      const exit = fsDoc.exitFullscreen ?? fsDoc.webkitExitFullscreen;
      void Promise.resolve(exit?.call(fsDoc)).catch(() => {});
    } else {
      const enter = fsStage.requestFullscreen ?? fsStage.webkitRequestFullscreen;
      void Promise.resolve(enter?.call(fsStage)).catch(() => {});
    }
  };

  fsBtn?.addEventListener('click', toggleFullscreen);
  document.addEventListener('fullscreenchange', syncFullscreen);
  document.addEventListener('webkitfullscreenchange', syncFullscreen);

  const onFsActivity = () => {
    if (stage.classList.contains('is-fullscreen')) scheduleFsQuiet();
  };
  const onFsPointer = () => {
    keyboardFocus = false;
    onFsActivity();
  };
  stage.addEventListener('pointermove', onFsPointer);
  stage.addEventListener('pointerdown', onFsPointer);
  // A press lasts to its click: a tap moves the focus only after the finger has left.
  stage.addEventListener('pointerdown', (event) => {
    pressed = event.target as Node;
  });
  stage.addEventListener('click', (event) => {
    pressed = null;
    if (event.detail < 2) clickedBeside = onStart(event) || !viewport.contains(event.target as Node);
  }, true);
  const onWindowBlur = () => {
    clickedBeside = false;
    focusLeftAt = document.activeElement;
  };
  window.addEventListener('blur', onWindowBlur);
  controlsEl?.addEventListener('focusin', (event) => {
    const target = event.target as Element;
    const cameBack = target === focusLeftAt;
    focusLeftAt = null;
    if (givingFocus || cameBack || (pressed && target.contains(pressed))) return;
    keyboardFocus = true;
    onFsActivity();
  });
  // Heard before the key acts, wherever the focus is: hidden controls come back first.
  const onFsKey = (event: KeyboardEvent) => {
    // A press that ended with no click is over once a key is used.
    pressed = null;
    if (event.key === 'Tab' && !event.metaKey && !event.ctrlKey) keyboardFocus = true;
    onFsActivity();
  };
  document.addEventListener('keydown', onFsKey, true);

  // Chapter menu interactions
  chapterBtn?.addEventListener('click', (event) => {
    event.stopPropagation();
    if (chapterMenuOpen) closeChapterMenu();
    else openChapterMenu();
  });

  chapterBtn?.addEventListener('keydown', (event) => {
    if (!chapterMenuOpen) return;
    if (event.key === 'Escape') {
      event.preventDefault();
      keyboardFocus = true;
      closeChapterMenu(true);
    } else if (event.key === 'Tab') closeChapterMenu();
  });

  chapterMenu?.addEventListener('keydown', (event) => {
    if (hasModifier(event)) return;
    const idx = chapterButtons.indexOf(document.activeElement as HTMLButtonElement);
    if (event.key === 'Escape') {
      event.preventDefault();
      keyboardFocus = true;
      closeChapterMenu(true);
    } else if (event.key === 'Tab') {
      // Not prevented: the browser moves on from the button.
      closeChapterMenu(true);
    } else if (event.key === 'ArrowDown') {
      event.preventDefault();
      focusChapter(chapterButtons[(idx + 1) % chapterButtons.length]);
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      focusChapter(chapterButtons[(idx - 1 + chapterButtons.length) % chapterButtons.length]);
    } else if (event.key === 'Home') {
      event.preventDefault();
      focusChapter(chapterButtons[0]);
    } else if (event.key === 'End') {
      event.preventDefault();
      focusChapter(chapterButtons[chapterButtons.length - 1]);
    }
  });

  // Tab leaves the menu: it closes behind the keyboard. A press is for onDocPointerDown and the button: Safari
  // takes focus from the menu without giving it to what was pressed.
  chapterWrap?.addEventListener('focusout', (event) => {
    if (event.relatedTarget && !chapterWrap.contains(event.relatedTarget as Node)) closeChapterMenu();
  });

  const onDocPointerDown = (event: PointerEvent) => {
    if (chapterMenuOpen && chapterWrap && !chapterWrap.contains(event.target as Node)) {
      closeChapterMenu();
    }
  };
  document.addEventListener('pointerdown', onDocPointerDown);

  // Transcript drawer toggle
  transcriptBtn?.addEventListener('click', () => {
    setTranscriptOpen(!transcriptOpen);
  });

  // Interactive chapter scrubber with snap, hover preview fill, thumb & pixel-clamped tooltip
  const timeFromPointer = (clientX: number, snapToChapter = false) => {
    const rect = getScrubRect();
    if (!rect || rect.width <= 0) return { ratio: 0, time: 0 };
    let ratio = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
    const total = duration();
    if (snapToChapter && total > 0) {
      const snapRatio = 6 / rect.width;
      for (const s of activeModule.timeline.scenes) {
        const sRatio = s.start / total;
        if (Math.abs(ratio - sRatio) <= snapRatio) {
          ratio = sRatio;
          break;
        }
      }
    }
    return { ratio, time: ratio * total };
  };

  const jumpChapter = (delta: -1 | 1) => {
    const scenes = activeModule.timeline.scenes;
    const t = state === 'idle' ? 0 : visualTime;
    const currentScene = activeSceneAt(t);
    const idx = currentScene?.index ?? 0;
    let targetTime = 0;
    if (delta > 0) {
      const next = scenes[Math.min(scenes.length - 1, idx + 1)];
      targetTime = next ? next.start : duration();
    } else {
      if (currentScene && t - currentScene.start > 2) {
        targetTime = currentScene.start;
      } else {
        const prev = scenes[Math.max(0, idx - 1)];
        targetTime = prev ? prev.start : 0;
      }
    }
    seek(targetTime);
    const total = duration();
    positionScrubTip(total > 0 ? targetTime / total : 0, targetTime);
  };

  if (scrubEl) {
    scrubEl.addEventListener('pointerenter', () => {
      scrubRect = scrubEl.getBoundingClientRect();
      scrubHovered = true;
      syncScrubActive();
    });
    scrubEl.addEventListener('pointerleave', () => {
      scrubHovered = false;
      syncScrubActive();
    });
    scrubEl.addEventListener('focus', () => {
      scrubRect = scrubEl.getBoundingClientRect();
      scrubFocused = true;
      syncScrubActive();
      const t = state === 'idle' ? 0 : visualTime;
      const total = duration();
      positionScrubTip(total > 0 ? t / total : 0, t);
    });
    scrubEl.addEventListener('blur', () => {
      scrubFocused = false;
      syncScrubActive();
    });
    scrubEl.addEventListener('pointerdown', (event) => {
      // Only the main button drags: a right or middle press belongs to the browser.
      if (event.button !== 0) return;
      scrubRect = scrubEl.getBoundingClientRect();
      scrubbing = true;
      scrubDragged = false;
      scrubDownX = event.clientX;
      scrubEl.classList.add('is-scrubbing');
      syncScrubActive();
      wasPlayingBeforeScrub = state === 'playing';
      if (wasPlayingBeforeScrub && !fallbackClock) audio.pause?.();
      scrubEl.setPointerCapture?.(event.pointerId);
      const { ratio, time } = timeFromPointer(event.clientX, true);
      scrubTargetT = time;
      scrubDisplayT = time;
      seek(time, { throttleAudio: true, animate: true });
      if (scrubHover) scrubHover.style.transform = `scaleX(${ratio.toFixed(5)})`;
      positionScrubTip(ratio, time);
    });
    scrubEl.addEventListener('pointermove', (event) => {
      const { ratio, time } = timeFromPointer(event.clientX, scrubbing);
      if (scrubHover) scrubHover.style.transform = `scaleX(${ratio.toFixed(5)})`;
      positionScrubTip(ratio, time);
      if (!scrubbing) return;
      if (!scrubDragged) {
        if (Math.abs(event.clientX - scrubDownX) <= 4) return;
        scrubDragged = true;
        scrubDisplayT = visualTime;
        lastScrubPerf = performance.now();
        engine.cancelTransition();
      }
      scrubTargetT = time;
      if (!fallbackClock) {
        pendingAudioSeek = time;
        if (!seekFlushRaf) seekFlushRaf = requestAnimationFrame(flushAudioSeek);
      }
      syncAnchor(time);
      updateChrome(time);
      updateSubtitle(time);
      ensureLoop();
    });
    const finishScrub = () => {
      if (!scrubbing) return;
      const wasDragged = scrubDragged;
      scrubbing = false;
      scrubDragged = false;
      lastScrubPerf = Number.NaN;
      scrubEl.classList.remove('is-scrubbing');
      syncScrubActive();
      if (pendingAudioSeek !== null) flushAudioSeek();
      if (wasDragged) {
        if (Math.abs(visualTime - scrubDisplayT) > 0.12 && !reducedMotion && engine.hasCanvasStage()) {
          engine.seekSmooth(visualTime, liveMotionT(visualTime), 0.16);
        } else {
          drawAt(visualTime);
        }
      }
      if (wasPlayingBeforeScrub) play();
      else {
        scheduleFsQuiet();
        ensureLoop();
      }
    };
    scrubEl.addEventListener('pointerup', finishScrub);
    scrubEl.addEventListener('pointercancel', finishScrub);
    scrubEl.addEventListener('keydown', (event) => {
      if (hasModifier(event)) return;
      const step = event.shiftKey ? 15 : 5;
      let target: number | null = null;
      if (event.key === 'ArrowRight' || event.key === 'ArrowUp') {
        target = (state === 'idle' ? 0 : visualTime) + step;
      } else if (event.key === 'ArrowLeft' || event.key === 'ArrowDown') {
        target = (state === 'idle' ? 0 : visualTime) - step;
      } else if (event.key === 'Home') {
        target = 0;
      } else if (event.key === 'End') {
        target = duration();
      } else if (event.key === 'PageUp') {
        event.preventDefault();
        jumpChapter(1);
        return;
      } else if (event.key === 'PageDown') {
        event.preventDefault();
        jumpChapter(-1);
        return;
      }
      if (target === null) return;
      event.preventDefault();
      const clamped = Math.max(0, Math.min(duration(), target));
      seek(clamped);
      const total = duration();
      positionScrubTip(total > 0 ? clamped / total : 0, clamped);
    });
  }

  const handleShortcut = (event: KeyboardEvent, target: HTMLElement | null) => {
    if (target?.closest('[role="tablist"], [role="menu"]')) return;
    if (hasModifier(event)) return;
    const key = event.key.toLowerCase();
    if ((key === ' ' && target?.tagName !== 'BUTTON' && target?.tagName !== 'A') || key === 'k') {
      event.preventDefault();
      togglePlay();
    } else if (key === 'm') {
      event.preventDefault();
      muteBtn?.click();
    } else if (key === 'c') {
      event.preventDefault();
      ccBtn?.click();
    } else if (key === 'f' && fsSupported) {
      event.preventDefault();
      toggleFullscreen();
    } else if (event.key === 'ArrowRight' && target !== scrubEl) {
      event.preventDefault();
      seek((state === 'idle' ? 0 : visualTime) + 5);
    } else if (event.key === 'ArrowLeft' && target !== scrubEl) {
      event.preventDefault();
      seek((state === 'idle' ? 0 : visualTime) - 5);
    }
  };

  stage.addEventListener('keydown', (event) => {
    handleShortcut(event, event.target as HTMLElement | null);
  });

  const onDocKeyDown = (event: KeyboardEvent) => {
    if (suspended || event.defaultPrevented) return;
    if (document.activeElement !== document.body) return;
    if (!inView || (state !== 'playing' && state !== 'paused')) return;
    handleShortcut(event, null);
  };
  document.addEventListener('keydown', onDocKeyDown);

  for (const tab of tabs) {
    tab.addEventListener('pointerenter', () => prefetchFilm(tab.dataset.videoTab as FilmId));
    // From any tab the keyboard is one arrow from the Technical one.
    tab.addEventListener('focus', () => prefetchFilm('architecture'));
    tab.addEventListener('click', () => {
      const id = tab.dataset.videoTab as FilmId;
      if (id in FILMS && id !== current) select(id, { autoplay: false });
    });
    tab.addEventListener('keydown', (event) => {
      if (hasModifier(event)) return;
      const index = tabs.indexOf(tab);
      let target: number | null = null;
      if (event.key === 'ArrowRight') target = (index + 1) % tabs.length;
      else if (event.key === 'ArrowLeft') target = (index - 1 + tabs.length) % tabs.length;
      else if (event.key === 'Home') target = 0;
      else if (event.key === 'End') target = tabs.length - 1;
      if (target === null) return;
      event.preventDefault();
      const nextTab = tabs[target];
      giveFocus(nextTab);
      const id = nextTab.dataset.videoTab as FilmId;
      if (id in FILMS && id !== current) select(id, { autoplay: false });
    });
  }

  const resizeObserver = typeof ResizeObserver !== 'undefined' ? new ResizeObserver(() => updateScale()) : null;
  resizeObserver?.observe(viewport);
  window.addEventListener('resize', updateScale);
  window.addEventListener('scroll', invalidateRects, { passive: true });

  const intersectionObserver =
    typeof IntersectionObserver !== 'undefined'
      ? new IntersectionObserver(
          (entries) => {
            if (suspended) return;
            inView = entries.some((entry) => entry.isIntersecting);
            if (!inView && (state === 'idle' || state === 'paused')) stopLoop();
            else if (inView) {
              if (state === 'paused') lastAmbientPerf = performance.now();
              ensureLoop();
            }
          },
          { threshold: 0.01 },
        )
      : null;
  intersectionObserver?.observe(stage);

  const themeObserver =
    typeof MutationObserver !== 'undefined'
      ? new MutationObserver(() => {
          if (!suspended) engine.setTheme(activeTheme());
        })
      : null;
  themeObserver?.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });

  const onMotionChange = (event: MediaQueryListEvent) => {
    reducedMotion = event.matches;
    engine.setReducedMotion(reducedMotion);
    if (suspended) return;
    if (reducedMotion && (state === 'idle' || state === 'paused')) stopLoop();
    else {
      if (state === 'paused') lastAmbientPerf = performance.now();
      ensureLoop();
    }
  };
  motionQuery?.addEventListener?.('change', onMotionChange);

  const onVisibility = () => {
    if (suspended) return;
    if (document.hidden && (state === 'idle' || state === 'paused')) stopLoop();
    else if (!document.hidden) {
      if (state === 'paused') lastAmbientPerf = performance.now();
      ensureLoop();
    }
  };
  document.addEventListener('visibilitychange', onVisibility);

  syncCcUi();
  syncSpeedUi();
  syncMuteUi();
  select(current, { autoplay: false, syncUrl: false });
  if (current === 'overview') {
    const runPrefetch = () => {
      prefetchHandle = 0;
      prefetchIsIdle = false;
      prefetchFilm('architecture');
    };
    if (typeof requestIdleCallback === 'function') {
      prefetchIsIdle = true;
      prefetchHandle = requestIdleCallback(runPrefetch, { timeout: 2500 });
    } else {
      prefetchIsIdle = false;
      prefetchHandle = window.setTimeout(runPrefetch, 1500);
    }
  }

  return {
    select,
    play,
    pause,
    seek,
    active: () => current,
    suspend() {
      if (suspended || destroyed) return;
      suspended = true;
      if (state === 'playing') pause();
      if (seekFlushRaf) {
        cancelAnimationFrame(seekFlushRaf);
        seekFlushRaf = 0;
      }
      pendingAudioSeek = null;
      clearFsQuiet();
      dropScrub();
      closeChapterMenu();
      stopLoop();
      engine.setIdlePointer(null);
      engine.suspend();
    },
    resume(nextFilm?: FilmId) {
      if (destroyed) return;
      suspended = false;
      inView = true;
      // An observer reports changes only: a stage as far out of sight as it was before would never be heard of.
      // Watched anew, it is always reported once.
      intersectionObserver?.unobserve(stage);
      intersectionObserver?.observe(stage);
      invalidateRects();
      engine.setTheme(activeTheme());
      updateScale();
      if (nextFilm && nextFilm !== current) {
        engine.resume();
        select(nextFilm, { autoplay: false, syncUrl: false });
        return;
      }
      engine.resume();
      // An address that names no walkthrough takes the name of the one the stage kept.
      if (!nextFilm) syncQuery(current);
      if (engine.currentFilm() !== activeModule && activeModule.createStage) {
        const isIdle = state === 'idle';
        engine.load(activeModule, isIdle ? activeModule.previewTime : visualTime, {
          showPoster: isIdle,
          motionT: isIdle ? idleClock(performance.now()) : liveMotionT(visualTime),
          transitionDur: 0,
        });
        updateScale();
      } else if (state === 'idle') {
        engine.renderIdle(idleClock(performance.now()));
      } else {
        drawAt(visualTime);
      }
      if (state === 'paused') lastAmbientPerf = performance.now();
      ensureLoop();
    },
    destroy() {
      destroyed = true;
      suspended = true;
      cancelPrefetch();
      stopLoop();
      clearFsQuiet();
      if (startHeld) releaseHold();
      audio.pause?.();
      pendingAudioSeek = null;
      engine.destroy();
      if (seekFlushRaf) {
        cancelAnimationFrame(seekFlushRaf);
        seekFlushRaf = 0;
      }
      resizeObserver?.disconnect();
      intersectionObserver?.disconnect();
      themeObserver?.disconnect();
      motionQuery?.removeEventListener?.('change', onMotionChange);
      window.removeEventListener('resize', updateScale);
      window.removeEventListener('scroll', invalidateRects);
      window.removeEventListener('blur', onWindowBlur);
      document.removeEventListener('fullscreenchange', syncFullscreen);
      document.removeEventListener('webkitfullscreenchange', syncFullscreen);
      document.removeEventListener('pointerdown', onDocPointerDown);
      document.removeEventListener('keydown', onFsKey, true);
      document.removeEventListener('keydown', onDocKeyDown);
      document.removeEventListener('visibilitychange', onVisibility);
    },
  };
}

if (typeof document !== 'undefined' && document.querySelector('[data-video-stage]')) {
  const main = document.querySelector<HTMLElement>('main#main') ?? document.body;
  const controller = mountStage(main);
  mountChrome(document);
  if (main.tagName === 'MAIN' && controller) {
    const initial: RouteController = {
      page: 'home',
      meta: {
        title: document.title || 'Ravine',
        description: document.querySelector('meta[name="description"]')?.getAttribute('content') ?? '',
        canonical: document.querySelector('link[rel="canonical"]')?.getAttribute('href') ?? 'https://ravine.sh/',
      },
      main,
      activate(url) {
        const requested = new URLSearchParams(url.search).has('watch') ? videoFromQuery(url.search) : undefined;
        controller.resume(requested);
      },
      suspend() {
        controller.suspend();
      },
    };
    installNavigation({
      initial,
      loaders: {
        home: async () => initial,
        workshop: () => import('./workshop/route').then((m) => m.loadWorkshopRoute()),
      },
    });
  }
}
