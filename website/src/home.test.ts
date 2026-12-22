import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { VIDEO_ORDER, VIDEOS, formatClock, mountStage, videoFromQuery } from './home';

const read = (file: string) => readFileSync(join(process.cwd(), file), 'utf8');
const html = read('index.html');
const css = read('src/style.css');
const script = read('src/home.ts');
const theme = read('public/theme.js');
const workshop = read('workshop/index.html');
const filmSources = [
  read('src/trilogy/films/overview.ts'),
  read('src/trilogy/films/architecture.ts'),
  read('src/trilogy/films/announcement.ts'),
];

const HEADLINE = 'Computers for agents, built on deterministic primitives.';
const DESCRIPTION =
  'Give agents full autonomy in reproducible computers you can rewind, fork and share across Macs and Linux servers. Ravine keeps an untamperable record outside the VM and runs isolated extensions so you can build whatever you need on top.';

const parse = (source: string) => new DOMParser().parseFromString(source, 'text/html');
const doc = parse(html);
const text = (selector: string, from: Document = doc) =>
  [...from.querySelectorAll(selector)].map((node) => node.textContent?.replace(/\s+/g, ' ').trim());

afterEach(() => {
  vi.restoreAllMocks();
  window.localStorage.clear();
  document.body.innerHTML = '';
  window.history.replaceState(null, '', '/');
});

describe('the home page', () => {
  it('leads with the headline and metadata without a hero caption, and is titled Ravine', () => {
    expect(text('h1')).toEqual([HEADLINE]);
    expect(doc.querySelector('.hero-copy .pitch, .hero-copy p')).toBeNull();
    expect(doc.querySelector('meta[name="description"]')?.getAttribute('content')).toBe(DESCRIPTION);
    expect(doc.querySelector('meta[property="og:description"]')?.getAttribute('content')).toBe(DESCRIPTION);
    expect(doc.title).toBe('Ravine');
    expect(doc.querySelector('meta[property="og:title"]')?.getAttribute('content')).toBe('Ravine');
  });

  it('uses an open editorial shell sharing the 1136px measure with Workshop and one two-column band rhythm', () => {
    expect(doc.querySelector('body > .page-shell.home-shell > header.site-header:not(.joint)')).not.toBeNull();
    expect(doc.querySelector('body > .page-shell.home-shell > footer.site-footer:not(.joint)')).not.toBeNull();
    expect(css).not.toMatch(/\.home-shell\s*\{[^}]*(?:max-width|margin):/);
    const blocks = [...doc.querySelectorAll('main > *')].map((node) => `${node.tagName}.${node.className}`);
    expect(blocks).toEqual([
      'SECTION.hero',
      'SECTION.band-two premise',
      'SECTION.prims',
      'SECTION.band-two core-band',
      'SECTION.band-two closing',
    ]);
    expect(doc.querySelector('.strip, .band, .spec-strip, .explorer, [data-instrument], .axis, .steps, .compare-stage, .prim-deck, .core-canvas, .sides')).toBeNull();
    // the walkthrough switcher sits above the stage viewport, and playback utilities start hidden on idle
    const stageChildren = [...doc.querySelectorAll('[data-video-stage] > *')].map((node) => node.className);
    expect(stageChildren[0]).toContain('reel-tabs');
    expect(stageChildren[1]).toBe('stage-frame');
    expect(stageChildren[2]).toBe('stage-dock');
    expect(doc.querySelector('[data-stage-controls]')?.getAttribute('aria-hidden')).toBe('true');
    // the hero's stage keeps its own canvas; nothing below docks it
    expect(doc.querySelectorAll('[data-stage-canvas]')).toHaveLength(1);
    expect(doc.querySelector('[data-video-stage] [data-stage-viewport] [data-stage-canvas]')).not.toBeNull();
    expect([...doc.querySelectorAll('script[type="module"]')].map((node) => node.getAttribute('src'))).toEqual(['/src/home.ts']);
  });

  it('ships all walkthrough audio tracks in public/audio/ with no legacy MP4 embeds', () => {
    for (const id of VIDEO_ORDER) {
      const entry = VIDEOS[id];
      expect(existsSync(join(process.cwd(), 'public', entry.audioSrc)), entry.audioSrc).toBe(true);
    }
    expect(existsSync(join(process.cwd(), 'public/audio/ravine-announcement.m4a'))).toBe(true);
    expect(doc.querySelector('video')).toBeNull();
    const audio = doc.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    expect(audio.getAttribute('src')).toBe(VIDEOS.overview.audioSrc);
    expect(text('[data-video-tab] .reel-name')).toEqual(['Product overview', 'Technical overview']);
    expect(text('[data-video-tab] .reel-time')).toEqual(['2:40', '4:19']);
  });

  it('frames why inside controls fail without repeating the primitives summary or eyebrow badges', () => {
    expect(text('#premise-title')).toEqual(['Stop asking agents to police themselves']);
    expect(text('#model .premise-body')).toEqual([
      'Prompt instructions rely on self-policing. Auto-mode classifiers guess what to allow, interrupt work and can still be tricked. Hooks, allowlists, logs and keys live in the system the agent controls, so it can read, tamper with or bypass them.',
    ]);
    expect(text('#model .premise-body b')).toEqual(['self-policing', 'guess', 'tricked', 'read, tamper with or bypass']);
    expect(doc.querySelector('#model a, .position-tag')).toBeNull();
  });

  it('lists the four primitives in a 2x2 hairline grid followed by the peer core and extensions band', () => {
    expect(text('#prim-title')).toEqual(['The four primitives']);
    expect(doc.querySelectorAll('.prim-cell .prim-glyph-wrap svg.prim-glyph')).toHaveLength(4);
    expect(text('.prim-cell .prim-name')).toEqual(['Computers', 'Outside record', 'Rules & secrets', 'Rewind & forks']);
    expect(doc.querySelectorAll('#features b')).toHaveLength(0);
    expect(text('#core-title')).toEqual(['Small composable core, isolated extensions']);
    expect(doc.querySelector('#core svg')).toBeNull();
    const coreText = doc.querySelector('#core .prose')?.textContent ?? '';
    expect(coreText).toMatch(/spend budgets/i);
    expect(coreText).toMatch(/testing deploys/i);
  });

  it('ends on one early-preview status band that links to what is built in the Workshop, with dark-safe shadows', () => {
    expect(text('#status-title')).toEqual(['Early preview']);
    expect(doc.querySelector('#status-title > .notice-dot[aria-hidden="true"]')).not.toBeNull();
    expect(text('#status .prose')).toEqual([
      'Ravine is in active development and has not had an outside security audit yet. Expect breaking changes without migrations between versions, and back up anything you keep in it. See what is built and planned in the Workshop.',
    ]);
    const links = [...doc.querySelectorAll('#status a')];
    expect(links.map((link) => [link.textContent, link.getAttribute('href')])).toEqual([['in the Workshop', '/workshop#built']]);
    expect(doc.querySelector('#status .button, #status svg, #deeper, .notice, .closing-cta')).toBeNull();
    expect(doc.querySelector('main')?.textContent).not.toMatch(/no security guarantees|heavy development/i);
    expect(css).not.toMatch(/warn-wash/);
    // shadows come from tokens that stay dark in both themes, never from the ink colour
    expect(css).not.toMatch(/box-shadow:[^;]*var\(--ink\)/);
  });

  it('has the shared header on Home and Workshop, and the flush footer navigation with the Legal link on every page', () => {
    const links = [...doc.querySelectorAll('.site-header nav a')];
    expect(links.map((link) => link.textContent?.trim())).toEqual(['Workshop', 'GitHub']);
    expect(links.map((link) => link.getAttribute('href'))).toEqual(['/workshop', 'https://github.com/amontlabs/ravine']);
    const wsDoc = parse(workshop);
    expect(wsDoc.querySelector('main.workshop:not(.joint)')).not.toBeNull();
    for (const pageDoc of [doc, wsDoc, parse(read('404.html'))]) {
      expect(pageDoc.querySelector('footer.site-footer:not(.joint)')).not.toBeNull();
      expect(text('.site-footer .footer-meta a', pageDoc)).toEqual(['Amont Labs', 'Apache-2.0 License']);
      expect(text('.site-footer nav a', pageDoc)).toEqual(['Security', 'Report an issue', 'Legal']);
      const legal = pageDoc.querySelector('.site-footer nav a:last-child');
      expect(legal?.getAttribute('href')).toBe('https://amontlabs.com/legal');
      expect(legal?.querySelector('svg.out[aria-hidden="true"] use')?.getAttribute('href')).toBe('#out');
    }
  });

  it('uses only bundled glyphs and avoids discouraged marketing terms in main', () => {
    expect(html).not.toMatch(/[↗↑→✓≥]/);
    const bodyText = doc.querySelector('main')?.textContent ?? '';
    expect(bodyText).not.toMatch(/sandbox|\bsafe\b|\bsecure\b|\bproven\b|dashboard|monitor|observab|operating system for agents/i);
  });

  it('takes every colour in main, style.css, home.ts and trilogy films from theme CSS variables', () => {
    const mainMarkup = html.slice(html.indexOf('<main'));
    expect(mainMarkup).not.toMatch(/(?:fill|stroke|style)="[^"]*#[0-9a-f]{3,8}/i);
    expect(script).not.toMatch(/#[0-9a-f]{3,8}\b|rgba?\(/i);
    expect(css.replace(/\/\*[\s\S]*?\*\//g, '')).not.toMatch(/#[0-9a-f]{3,8}\b|rgba?\(|hsla?\(/i);
    for (const src of filmSources) {
      expect(src).not.toMatch(/(?:fill|stroke|color|background|stop-color|border[^:]*)\s*[:=]\s*["']?[^"']*#[0-9a-f]{3,8}\b|rgba?\(/i);
      expect(src).not.toMatch(/corner-mark|corner-tag/i);
    }
  });

  it('keeps no unused class or id selectors in src/style.css', () => {
    const usedClasses = new Set([
      ...[...html.matchAll(/class="([^"]*)"/g)].flatMap((match) => match[1].split(/\s+/)),
      ...[...script.matchAll(/['"`.]([a-z][\w-]*)/g)].map((match) => match[1]),
      'has-js',
    ]);
    const usedIds = new Set([...html.matchAll(/id="([^"]*)"/g)].map((match) => match[1]));
    const selectors = css.replace(/\/\*[\s\S]*?\*\//g, '').match(/[^{}]+(?=\{)/g) ?? [];
    const unused = selectors
      .filter((selector) => !selector.trim().startsWith('@'))
      .flatMap((selector) => [...selector.matchAll(/([.#])([A-Za-z][\w-]*)/g)])
      .filter(([, kind, name]) => (kind === '.' ? !usedClasses.has(name) : !usedIds.has(name)))
      .map(([whole]) => whole);
    expect([...new Set(unused)]).toEqual([]);
  });

  it('gives a shared link a valid 1200 x 630 PNG share image', () => {
    const content = (selector: string) => doc.querySelector(selector)?.getAttribute('content');
    expect(content('meta[property="og:image"]')).toBe('https://ravine.sh/og.png');
    expect(content('meta[name="twitter:card"]')).toBe('summary_large_image');
    const image = readFileSync(join(process.cwd(), 'public/og.png'));
    expect(image.subarray(1, 4).toString('latin1')).toBe('PNG');
    expect([image.readUInt32BE(16), image.readUInt32BE(20)]).toEqual([1200, 630]);
    expect([content('meta[property="og:image:width"]'), content('meta[property="og:image:height"]')]).toEqual(['1200', '630']);
  });

  it('gives the Workshop its own 1200 x 630 PNG share image, not the home page one', () => {
    const doc = new DOMParser().parseFromString(workshop, 'text/html');
    const content = (selector: string) => doc.querySelector(selector)?.getAttribute('content');
    const image = content('meta[property="og:image"]');
    expect(image).toBe('https://ravine.sh/og-workshop.png');
    const file = readFileSync(join(process.cwd(), 'public', new URL(image!).pathname));
    expect(file.subarray(1, 4).toString('latin1')).toBe('PNG');
    expect([file.readUInt32BE(16), file.readUInt32BE(20)]).toEqual([1200, 630]);
    expect([content('meta[property="og:image:width"]'), content('meta[property="og:image:height"]')]).toEqual(['1200', '630']);
    expect(content('meta[property="og:image:alt"]')).toContain('Workshop');
  });

  it('never hides the page while fonts load, and preloads only the faces it shows first', () => {
    for (const page of [html, workshop]) {
      expect(page).not.toMatch(/fonts-pending|visibility:\s*hidden/);
      const preloaded = [...parse(page).querySelectorAll('link[rel="preload"][as="font"]')].map((link) => link.getAttribute('href') as string);
      expect([...preloaded].sort()).toEqual([
        '/fonts/ibm-plex-mono-400-normal.woff2',
        '/fonts/ibm-plex-sans-400-normal.woff2',
        '/fonts/ibm-plex-serif-400-italic.woff2',
      ]);
      for (const href of preloaded) expect(existsSync(join(process.cwd(), 'public', href))).toBe(true);
    }
    const faces = read('public/fonts/fonts.css');
    expect(faces).toMatch(/font-display: swap/);
    expect(faces).toMatch(/Plex Serif Fallback/);
    expect(css).toMatch(/\.hero h1 \{\s*font: italic 400 clamp\(30px, 3\.4vw, 42px\)\/1\.12 var\(--serif\);/);
  });

  it('draws the Overhang r mark, with its inner core in the theme accent, on both pages and as the icon', () => {
    for (const page of [html, workshop]) {
      const symbol = parse(page).querySelector('symbol#ravine');
      expect(symbol?.getAttribute('viewBox')).toBe('8 8 48 48');
      expect(symbol?.querySelectorAll('path')).toHaveLength(2);
      expect(symbol?.querySelector('path.brand-core')?.getAttribute('d')).toContain('M30 35.2C30 31.6');
      expect(symbol?.innerHTML ?? '').not.toMatch(/#[0-9a-f]{3,8}/i);
    }
    const icon = read('public/favicon.svg');
    expect(icon).toContain('M11.2 29.2C11.2 16.8');
    expect(icon).toContain('prefers-color-scheme: dark');
  });

  it('links the SVG icon, the ICO and the touch icon from every page, and the files exist', () => {
    for (const page of [html, workshop, read('404.html')]) {
      const links = [...parse(page).querySelectorAll('link[rel~="icon"], link[rel="apple-touch-icon"]')].map((link) => [link.getAttribute('rel'), link.getAttribute('href'), link.getAttribute('sizes') ?? link.getAttribute('type')]);
      expect(links).toEqual([
        ['icon', '/favicon.ico', '32x32'],
        ['icon', '/favicon.svg', 'image/svg+xml'],
        ['apple-touch-icon', '/apple-touch-icon.png', null],
      ]);
    }
    const png = readFileSync(join(process.cwd(), 'public/apple-touch-icon.png'));
    expect(png.subarray(1, 4).toString()).toBe('PNG');
    expect([png.readUInt32BE(16), png.readUInt32BE(20)]).toEqual([180, 180]);
    expect(png[25]).toBe(2); // RGB, no alpha: iOS fills a transparent touch icon with black.
    expect(existsSync(join(process.cwd(), 'public/apple-touch-icon-precomposed.png'))).toBe(true);
    const ico = readFileSync(join(process.cwd(), 'public/favicon.ico'));
    expect([ico.readUInt16LE(2), ico.readUInt16LE(4), ico[6], ico[22]]).toEqual([1, 2, 16, 32]);
  });

  it('robots.txt names the sitemap and allows every path; the sitemap lists the home page and the Workshop only', () => {
    expect(read('public/robots.txt').split('\n').filter(Boolean)).toEqual([
      'User-agent: *', 'Allow: /', 'Sitemap: https://ravine.sh/sitemap.xml',
    ]);
    const sitemap = parse(read('public/sitemap.xml').replace(/<\?xml[^>]*\?>/, ''));
    expect([...sitemap.querySelectorAll('loc')].map((loc) => loc.textContent)).toEqual(['https://ravine.sh/', 'https://ravine.sh/workshop']);
  });

  it('keeps the theme picker consistent with the Workshop page', () => {
    expect(theme).not.toMatch(/iframe|postMessage|data-dark-source/);
    expect(html).toContain('data-theme-picker');
    expect(workshop).toContain('data-theme-picker');
  });
});

describe('live trilogy stage', () => {
  const setup = (search = '') => {
    window.history.replaceState(null, '', `/${search}`);
    document.body.innerHTML = parse(html).body.innerHTML;
    const audio = document.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    const playSpy = vi.spyOn(audio, 'play').mockImplementation(() => Promise.resolve());
    const pauseSpy = vi.spyOn(audio, 'pause').mockImplementation(() => {});
    const loadSpy = vi.spyOn(audio, 'load').mockImplementation(() => {});
    const scrollSpy = vi.fn();
    document.querySelector<HTMLElement>('[data-video-stage]')!.scrollIntoView = scrollSpy;
    const controller = mountStage(document.body)!;
    return { controller, audio, playSpy, pauseSpy, loadSpy, scrollSpy };
  };

  it('formats playback timestamps and parses ?watch= safely', () => {
    expect(formatClock(0)).toBe('0:00');
    expect(formatClock(59.8)).toBe('0:59');
    expect(formatClock(308)).toBe('5:08');
    expect(videoFromQuery('')).toBe('overview');
    expect(videoFromQuery('?watch=overview')).toBe('overview');
    expect(videoFromQuery('?watch=architecture')).toBe('architecture');
    expect(videoFromQuery('?watch=unknown')).toBe('overview');
  });

  it('mounts the live vector stage with zero corner watermarks and opens on ?watch=', () => {
    const { controller, audio } = setup('?watch=architecture');
    expect(controller.active()).toBe('architecture');
    expect(audio.getAttribute('src')).toBe(VIDEOS.architecture.audioSrc);
    expect(document.querySelector('.trilogy-root.is-blueprint')).toBeNull();
    expect(document.querySelector('.st-scene-layer.is-active')).not.toBeNull();
    expect(document.querySelector('#corner-mark, #corner-tag')).toBeNull();
    expect(document.querySelector('#tab-architecture')?.getAttribute('aria-selected')).toBe('true');
    expect(document.querySelector('#tab-overview')?.getAttribute('aria-selected')).toBe('false');
    controller.destroy();
  });

  it('shows the chosen film\'s own scenes when its sculpture chunk cannot be loaded', async () => {
    vi.resetModules();
    vi.doMock('./trilogy/sculpture/architecture', () => {
      throw new Error('chunk gone');
    });
    // A 2D context that accepts every call, so the overview draws on a canvas stage as it does in a browser.
    const context: CanvasRenderingContext2D = new Proxy({} as CanvasRenderingContext2D, {
      get: (target, key) =>
        key in target
          ? Reflect.get(target, key)
          : () => ({ width: 0, addColorStop: () => {} }),
    });
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue(context as never);
    vi.stubGlobal('CanvasRenderingContext2D', class {});
    const fresh = await import('./home');
    window.history.replaceState(null, '', '/');
    document.body.innerHTML = parse(html).body.innerHTML;
    const audio = document.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    vi.spyOn(audio, 'pause').mockImplementation(() => {});
    const controller = fresh.mountStage(document.body)!;
    expect(document.querySelector('.st-canvas-layer')).not.toBeNull();

    document.querySelector<HTMLButtonElement>('#tab-architecture')!.click();
    await vi.waitFor(() => expect(document.querySelector('.st-canvas-layer')).toBeNull());
    expect(controller.active()).toBe('architecture');
    expect(document.querySelectorAll('.st-scene-layer[data-scene="proofs"]')).toHaveLength(1);
    controller.destroy();
    vi.doUnmock('./trilogy/sculpture/architecture');
    vi.unstubAllGlobals();
  });

  it('switches films on tab click and keyboard arrows and keeps the URL in sync', () => {
    const { controller, audio } = setup();
    document.querySelector<HTMLButtonElement>('#tab-architecture')!.click();
    expect(controller.active()).toBe('architecture');
    expect(audio.getAttribute('src')).toBe(VIDEOS.architecture.audioSrc);
    expect(window.location.search).toBe('?watch=architecture');
    expect(document.querySelectorAll('.stage-tick').length).toBeGreaterThan(5);

    document.querySelector<HTMLButtonElement>('#tab-architecture')!.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }));
    expect(controller.active()).toBe('overview');
    expect(window.location.search).toBe('');

    document.querySelector<HTMLButtonElement>('#tab-overview')!.dispatchEvent(new KeyboardEvent('keydown', { key: 'End', bubbles: true }));
    expect(controller.active()).toBe('architecture');
    expect(window.location.search).toBe('?watch=architecture');

    document.querySelector<HTMLButtonElement>('#tab-architecture')!.dispatchEvent(new KeyboardEvent('keydown', { key: 'Home', bubbles: true }));
    expect(controller.active()).toBe('overview');
    expect(window.location.search).toBe('');
    controller.destroy();
  });

  it('drives play, seek, subtitles, speed, mute and end-card advance cleanly', () => {
    const { controller, audio, playSpy } = setup();
    const stage = document.querySelector<HTMLElement>('[data-video-stage]')!;
    const ended = document.querySelector<HTMLElement>('[data-video-ended]')!;
    const nextBtn = document.querySelector<HTMLButtonElement>('[data-video-next]')!;
    const workshopLink = document.querySelector<HTMLAnchorElement>('[data-video-workshop]')!;
    const sub = document.querySelector<HTMLElement>('[data-stage-subtitle]')!;
    const ccBtn = document.querySelector<HTMLButtonElement>('[data-stage-cc]')!;
    const speedBtn = document.querySelector<HTMLButtonElement>('[data-stage-speed]')!;
    const muteBtn = document.querySelector<HTMLButtonElement>('[data-stage-mute]')!;

    document.querySelector<HTMLButtonElement>('[data-video-play]')!.click();
    expect(stage.classList.contains('is-playing')).toBe(true);
    expect(document.querySelector('[data-stage-controls]')?.getAttribute('aria-hidden')).toBe('false');
    expect(playSpy).toHaveBeenCalledTimes(1);

    controller.seek(11.0);
    expect(sub.textContent).toBe('Prompt instructions rely on self-policing.');
    expect(sub.classList.contains('is-visible')).toBe(true);

    ccBtn.click();
    expect(ccBtn.getAttribute('aria-pressed')).toBe('false');
    expect(sub.classList.contains('is-visible')).toBe(false);

    speedBtn.click();
    expect(speedBtn.textContent).toBe('1.25x');
    expect(audio.playbackRate).toBe(1.25);
    expect(audio.defaultPlaybackRate).toBe(1.25);

    // Clicking the already-active tab does not interrupt playback or reset position
    document.querySelector<HTMLButtonElement>('#tab-overview')!.click();
    expect(stage.classList.contains('is-playing')).toBe(true);

    // Chapter menu opens and jumps to a chosen chapter
    const chapterBtn = document.querySelector<HTMLButtonElement>('[data-stage-chapter-btn]')!;
    const chapterMenu = document.querySelector<HTMLElement>('[data-stage-chapter-menu]')!;
    chapterBtn.click();
    expect(chapterMenu.hidden).toBe(false);
    const items = [...chapterMenu.querySelectorAll<HTMLButtonElement>('.stage-chapter-item')];
    expect(items.length).toBe(5);
    items[2].click();
    expect(chapterMenu.hidden).toBe(true);
    expect(document.querySelector('[data-stage-scrub]')?.getAttribute('aria-valuetext')).toContain('Rules and secrets');

    // Slider PageDown/PageUp jumps chapters cleanly
    const scrub = document.querySelector<HTMLElement>('[data-stage-scrub]')!;
    scrub.dispatchEvent(new KeyboardEvent('keydown', { key: 'PageUp', bubbles: true }));
    expect(scrub.getAttribute('aria-valuetext')).toContain('Outside record');

    // Transcript drawer opens and lets clicking a line jump straight there
    ccBtn.click(); // re-enable subtitles before verifying caption cue on transcript jump
    const transcriptBtn = document.querySelector<HTMLButtonElement>('[data-stage-transcript-btn]')!;
    const transcriptEl = document.querySelector<HTMLElement>('[data-stage-transcript]')!;
    transcriptBtn.click();
    expect(transcriptEl.hidden).toBe(false);
    const lines = [...transcriptEl.querySelectorAll<HTMLButtonElement>('.stage-transcript-line')];
    expect(lines.length).toBeGreaterThan(6);
    lines[2].click();
    expect(sub.textContent).toBe('With Ravine, control lives outside the VM.');

    muteBtn.click();
    expect(audio.muted).toBe(true);
    expect(muteBtn.getAttribute('aria-pressed')).toBe('true');

    audio.dispatchEvent(new Event('ended'));
    expect(stage.classList.contains('is-ended')).toBe(true);
    expect(ended.hidden).toBe(false);
    expect(nextBtn.hidden).toBe(false);
    expect(workshopLink.hidden).toBe(true);

    nextBtn.click();
    expect(controller.active()).toBe('architecture');
    expect(stage.classList.contains('is-playing')).toBe(true);
    expect(transcriptEl.hidden).toBe(false);
    // Speed persists across film switch (both playbackRate and defaultPlaybackRate)
    expect(audio.playbackRate).toBe(1.25);
    expect(audio.defaultPlaybackRate).toBe(1.25);
    expect(playSpy).toHaveBeenCalledTimes(2);

    // Switching tabs manually back to idle closes the transcript and hides controls from assistive tech
    document.querySelector<HTMLButtonElement>('#tab-overview')!.click();
    expect(stage.classList.contains('is-idle')).toBe(true);
    expect(transcriptEl.hidden).toBe(true);
    expect(document.querySelector('[data-stage-controls]')?.getAttribute('aria-hidden')).toBe('true');

    nextBtn.hidden = false;
    controller.select('architecture', { autoplay: true });
    audio.dispatchEvent(new Event('ended'));
    expect(nextBtn.hidden).toBe(true);
    expect(workshopLink.hidden).toBe(false);
    controller.destroy();
  });

  it('falls back to visual clock with captions forced on if audio fails', async () => {
    window.history.replaceState(null, '', '/');
    document.body.innerHTML = parse(html).body.innerHTML;
    const audio = document.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    vi.spyOn(audio, 'play').mockImplementation(() => Promise.reject(new Error('decode failed')));
    vi.spyOn(audio, 'pause').mockImplementation(() => {});
    const controller = mountStage(document.body)!;

    const ccBtn = document.querySelector<HTMLButtonElement>('[data-stage-cc]')!;
    const muteBtn = document.querySelector<HTMLButtonElement>('[data-stage-mute]')!;
    const stage = document.querySelector<HTMLElement>('[data-video-stage]')!;

    // Turn captions off first, then trigger audio error + play
    ccBtn.click();
    expect(ccBtn.getAttribute('aria-pressed')).toBe('false');
    audio.dispatchEvent(new Event('error'));
    document.querySelector<HTMLButtonElement>('[data-video-play]')!.click();
    await Promise.resolve();

    expect(stage.classList.contains('is-playing')).toBe(true);
    expect(ccBtn.getAttribute('aria-pressed')).toBe('true');
    expect(muteBtn.disabled).toBe(true);
    controller.destroy();
  });

  it('preserves a seek position across play() while audio metadata has not loaded yet', () => {
    const { controller, audio } = setup();
    const sub = document.querySelector<HTMLElement>('[data-stage-subtitle]')!;
    // Simulate Safari/WebKit where readyState is 0 before metadata loads and setting currentTime leaves it at 0
    Object.defineProperty(audio, 'readyState', { configurable: true, get: () => 0 });
    Object.defineProperty(audio, 'currentTime', {
      configurable: true,
      get: () => 0,
      set: () => {},
    });

    controller.play();
    controller.seek(40.0);
    expect(sub.classList.contains('is-visible')).toBe(true);
    expect(sub.textContent).toContain('isolated macOS or Linux computer');

    // Resuming play(), toggling speed, or receiving an audio pause while metadata has not loaded
    // must not snap visualTime back to audio.currentTime (0)
    controller.play();
    expect(sub.classList.contains('is-visible')).toBe(true);
    expect(document.querySelector('[data-stage-scrub]')?.getAttribute('aria-valuenow')).toBe('40');

    document.querySelector<HTMLButtonElement>('[data-stage-speed]')!.click();
    expect(document.querySelector('[data-stage-scrub]')?.getAttribute('aria-valuenow')).toBe('40');

    Object.defineProperty(audio, 'paused', { configurable: true, get: () => true });
    audio.dispatchEvent(new Event('pause'));
    expect(document.querySelector('[data-stage-scrub]')?.getAttribute('aria-valuenow')).toBe('40');
    controller.destroy();
  });
});
