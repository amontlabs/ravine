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

const HEADLINE = 'Isolated computers for agents, built on deterministic primitives.';
const DESCRIPTION =
  'Ravine handles isolation, boundary enforcement, and an untamperable record outside the VM, so agents work with approval prompts off in reproducible computers you can rewind, fork, and share across Macs and Linux servers. On top of that core, its API and isolated extensions let teams build custom workflows without starting from scratch.';

const parse = (source: string) => new DOMParser().parseFromString(source, 'text/html');
const doc = parse(html);
const text = (selector: string, from: Document = doc) =>
  [...from.querySelectorAll(selector)].map((node) => node.textContent?.replace(/\s+/g, ' ').trim());

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.doUnmock('./trilogy/sculpture/architecture');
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
      'Prompt instructions rely on self-policing. Auto-mode classifiers guess what to allow, interrupt work and can still be tricked. Hooks, allowlists, logs and keys live in the system the agent controls, so it can read, tamper with or bypass them. Ravine moves the agent into a computer of its own, with nothing of yours inside unless you put it there. You turn approval prompts off and write rules only for what leaves that computer.',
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

  it('holds the Workshop back until its script has run only at an address that names a view of its own', () => {
    vi.useFakeTimers();
    const scripts = [...parse(workshop).querySelectorAll('head script:not([src])')].map((node) => node.textContent!);
    const hold = new Function(scripts.find((source) => source.includes('ws-hold'))!);
    const held = (address: string) => {
      window.history.replaceState(null, '', address);
      hold();
      return document.documentElement.classList.contains('ws-hold');
    };
    try {
      // A link shared elsewhere comes back with a query that says where from.
      for (const address of ['/workshop', '/workshop?utm_source=x', '/workshop?fbclid=1']) expect(held(address), address).toBe(false);
      for (const address of ['/workshop#built', '/workshop?utm_source=x#area/computers']) {
        expect(held(address), address).toBe(true);
        document.documentElement.classList.remove('ws-hold');
      }
    } finally {
      document.documentElement.classList.remove('ws-hold');
      vi.useRealTimers();
    }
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

  // The build links the Workshop's stylesheet before site.css, and the dev server and a visit from Home after it:
  // a rule that only wins by coming later holds in some of those and not in others.
  it('gives the Workshop no override of a shared rule that depends on which stylesheet comes first', () => {
    const declarations = (source: string) => {
      const style = document.head.appendChild(document.createElement('style'));
      style.textContent = source;
      const out = new Set<string>();
      const walk = (rules: CSSRuleList) => {
        for (const rule of rules) {
          if (rule instanceof CSSStyleRule) {
            // A selector list splits at the commas outside brackets.
            for (const selector of rule.selectorText.split(/,(?![^(]*\))/)) {
              for (const property of rule.style) out.add(`${selector.trim()} { ${property} }`);
            }
          } else if ('cssRules' in rule) walk((rule as CSSGroupingRule).cssRules);
        }
      };
      walk(style.sheet!.cssRules);
      style.remove();
      return out;
    };
    const shared = declarations(read('src/site.css'));
    expect(shared.size).toBeGreaterThan(100);
    expect([...declarations(read('src/workshop/workshop.css'))].filter((d) => shared.has(d))).toEqual([]);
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

  it('hands the keyboard to Pause when the button it was on leaves with the start', () => {
    const { controller, audio } = setup();
    const q = (selector: string) => document.querySelector<HTMLElement>(selector)!;
    const toggle = q('[data-stage-toggle]');
    for (const start of ['[data-video-play]', '[data-video-replay]', '[data-video-next]']) {
      if (start !== '[data-video-play]') audio.dispatchEvent(new Event('ended'));
      q(start).focus();
      q(start).click();
      expect(document.activeElement, start).toBe(toggle);
    }
    // Focus that is elsewhere stays where it is.
    controller.select('overview');
    q('#tab-overview').focus();
    controller.play();
    expect(document.activeElement).toBe(q('#tab-overview'));
    controller.destroy();
  });

  it('never scrolls the page with a focus it gives', () => {
    const { controller, audio } = setup();
    const q = (selector: string) => document.querySelector<HTMLElement>(selector)!;
    // The test moves the focus with the browser's own method, so that only the page's calls are recorded.
    const own = HTMLElement.prototype.focus;
    const given = vi.spyOn(HTMLElement.prototype, 'focus');
    const start = (selector: string) => {
      own.call(q(selector));
      q(selector).click();
    };
    const key = (name: string) =>
      document.activeElement!.dispatchEvent(new KeyboardEvent('keydown', { key: name, bubbles: true, cancelable: true }));
    start('[data-video-play]');
    audio.dispatchEvent(new Event('ended'));
    start('[data-video-replay]');
    q('[data-stage-chapter-btn]').click();
    for (const name of ['ArrowDown', 'ArrowUp', 'End', 'Home', 'Escape']) key(name);
    q('[data-stage-chapter-btn]').click();
    (document.activeElement as HTMLElement).click();
    audio.dispatchEvent(new Event('ended'));
    start('[data-video-next]');
    controller.select('overview');
    own.call(q('#tab-overview'));
    key('ArrowRight');
    // Play, the end card twice, Replay, both menus and their arrows, Escape, the chosen chapter, next, the tab.
    expect(given.mock.calls.length).toBeGreaterThanOrEqual(12);
    for (const call of given.mock.calls) expect(call).toEqual([{ preventScroll: true }]);
    controller.destroy();
  });

  it('scrolls the chapter menu itself to the chapter it moves to', () => {
    const { controller } = setup();
    controller.play();
    const menu = document.querySelector<HTMLElement>('[data-stage-chapter-menu]')!;
    const items = [...menu.querySelectorAll<HTMLElement>('.stage-chapter-item')];
    // The menu shows three of its chapters at a time.
    Object.defineProperty(menu, 'clientHeight', { configurable: true, get: () => 108 });
    items.forEach((item, i) => {
      Object.defineProperty(item, 'offsetTop', { configurable: true, get: () => 4 + i * 34 });
      Object.defineProperty(item, 'offsetHeight', { configurable: true, get: () => 34 });
    });
    // It opens on the chapter the film is in.
    controller.seek(150);
    document.querySelector<HTMLElement>('[data-stage-chapter-btn]')!.click();
    expect(document.activeElement).toBe(items[items.length - 1]);
    expect(menu.scrollTop).toBe(4 + items.length * 34 - 108);
    const key = (name: string) =>
      document.activeElement!.dispatchEvent(new KeyboardEvent('keydown', { key: name, bubbles: true, cancelable: true }));
    key('Home');
    expect(menu.scrollTop).toBe(4);
    key('ArrowDown');
    expect(menu.scrollTop).toBe(4);
    key('End');
    expect(menu.scrollTop).toBe(4 + items.length * 34 - 108);
    controller.destroy();
  });

  it('closes the chapter menu when the keyboard leaves it, and not for a press that only drops focus', () => {
    const { controller } = setup();
    const q = (selector: string) => document.querySelector<HTMLElement>(selector)!;
    controller.play();
    const button = q('[data-stage-chapter-btn]');
    const menu = q('[data-stage-chapter-menu]');
    button.click();
    // Shift+Tab goes back to the menu's own button.
    button.focus();
    expect(menu.hidden).toBe(false);
    // Safari drops focus on a press on a button, the menu's own included, before the click arrives.
    button.blur();
    expect(menu.hidden).toBe(false);
    q('.stage-chapter-item').focus();
    q('[data-stage-transcript-btn]').focus();
    expect(menu.hidden).toBe(true);
    expect(button.getAttribute('aria-expanded')).toBe('false');
    expect(document.activeElement).toBe(q('[data-stage-transcript-btn]'));
    controller.destroy();
  });

  it('leaves the timeline alone on a right or middle press', () => {
    const { controller, pauseSpy } = setup();
    controller.play();
    pauseSpy.mockClear();
    const scrub = document.querySelector<HTMLElement>('[data-stage-scrub]')!;
    for (const button of [1, 2]) scrub.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true, button }));
    expect(pauseSpy).not.toHaveBeenCalled();
    expect(scrub.classList.contains('is-scrubbing')).toBe(false);
    controller.destroy();
  });

  it('leaves the browser its own key combinations on the tabs, the timeline and the chapter menu', () => {
    const { controller } = setup();
    controller.play();
    controller.seek(40);
    const scrub = document.querySelector<HTMLElement>('[data-stage-scrub]')!;
    const tab = document.querySelector<HTMLElement>('#tab-overview')!;
    document.querySelector<HTMLElement>('[data-stage-chapter-btn]')!.click();
    const item = document.querySelector<HTMLElement>('.stage-chapter-item')!;
    for (const target of [scrub, tab, item]) {
      for (const modifier of ['metaKey', 'ctrlKey', 'altKey']) {
        for (const key of ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End']) {
          const event = new KeyboardEvent('keydown', { key, [modifier]: true, bubbles: true, cancelable: true });
          target.dispatchEvent(event);
          expect(event.defaultPrevented, `${modifier}+${key} on ${target.className}`).toBe(false);
        }
      }
    }
    expect(controller.active()).toBe('overview');
    expect(scrub.getAttribute('aria-valuenow')).toBe('40');
    controller.destroy();
  });

  it('does not start a film chosen while the timeline is being dragged', () => {
    const { controller, playSpy } = setup();
    controller.play();
    playSpy.mockClear();
    const scrub = document.querySelector<HTMLElement>('[data-stage-scrub]')!;
    scrub.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true }));
    // A second finger taps the other walkthrough before the first lets go.
    document.querySelector<HTMLButtonElement>('#tab-architecture')!.click();
    scrub.dispatchEvent(new MouseEvent('pointerup', { bubbles: true }));
    expect(playSpy).not.toHaveBeenCalled();
    expect(document.querySelector('[data-video-stage]')!.classList.contains('is-idle')).toBe(true);
    expect(scrub.classList.contains('is-scrubbing')).toBe(false);
    controller.destroy();
  });

  it('keeps the address naming the walkthrough on the stage when Home is shown again', () => {
    const { controller } = setup('?watch=architecture');
    controller.suspend();
    // The brand link leads to the plain address; the stage keeps the walkthrough it had.
    window.history.pushState(null, '', '/');
    controller.resume();
    expect(controller.active()).toBe('architecture');
    expect(window.location.search).toBe('?watch=architecture');
    // An address that names one is left as it was written.
    controller.suspend();
    window.history.pushState(null, '', '/?watch=architecture&from=a-share');
    controller.resume('architecture');
    expect(window.location.search).toBe('?watch=architecture&from=a-share');
    controller.select('overview', { syncUrl: false });
    controller.suspend();
    window.history.pushState(null, '', '/?watch=overview');
    controller.resume('overview');
    expect(window.location.search).toBe('?watch=overview');
    controller.destroy();
  });

  it('keeps what the history entry carries when it names the walkthrough in the address', () => {
    const { controller } = setup();
    const carried = { ravineVisit: 'this-visit' };
    window.history.replaceState(carried, '', '/');
    document.querySelector<HTMLButtonElement>('#tab-architecture')!.click();
    expect(window.location.search).toBe('?watch=architecture');
    expect(window.history.state).toEqual(carried);
    controller.suspend();
    window.history.pushState(carried, '', '/');
    controller.resume();
    expect(window.location.search).toBe('?watch=architecture');
    expect(window.history.state).toEqual(carried);
    controller.destroy();
  });

  it('keeps the keyboard on the chapter button after a chapter is chosen', () => {
    const { controller } = setup();
    controller.play();
    const button = document.querySelector<HTMLElement>('[data-stage-chapter-btn]')!;
    button.click();
    const item = document.querySelectorAll<HTMLElement>('.stage-chapter-item')[2];
    item.focus();
    item.click();
    expect(document.activeElement).toBe(button);
    controller.destroy();
  });

  it('stays silent when a media key asks for sound while Home is off the page', () => {
    const { controller, audio, pauseSpy } = setup();
    controller.play();
    controller.suspend();
    pauseSpy.mockClear();
    Object.defineProperty(audio, 'paused', { configurable: true, get: () => false });
    audio.dispatchEvent(new Event('play'));
    expect(pauseSpy).toHaveBeenCalled();
    expect(document.querySelector('[data-video-stage]')!.classList.contains('is-paused')).toBe(true);
    controller.destroy();
  });

  it('closes the chapter menu with Escape from its own button too', () => {
    const { controller } = setup();
    controller.play();
    const button = document.querySelector<HTMLElement>('[data-stage-chapter-btn]')!;
    button.click();
    button.focus();
    const event = new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true });
    button.dispatchEvent(event);
    expect(document.querySelector<HTMLElement>('[data-stage-chapter-menu]')!.hidden).toBe(true);
    expect(event.defaultPrevented).toBe(true);
    expect(document.activeElement).toBe(button);
    controller.destroy();
  });

  it('closes the chapter menu on the Tab key, wherever the browser takes focus next', () => {
    const { controller } = setup();
    controller.play();
    const button = document.querySelector<HTMLElement>('[data-stage-chapter-btn]')!;
    const menu = document.querySelector<HTMLElement>('[data-stage-chapter-menu]')!;
    // Safari's Tab may leave the page for its own controls, and then no element takes focus.
    for (const from of ['.stage-chapter-item', '[data-stage-chapter-btn]']) {
      button.click();
      const target = document.querySelector<HTMLElement>(from)!;
      target.focus();
      const event = new KeyboardEvent('keydown', { key: 'Tab', bubbles: true, cancelable: true });
      target.dispatchEvent(event);
      expect(menu.hidden, from).toBe(true);
      // The browser still moves on, from the menu's button.
      expect(event.defaultPrevented, from).toBe(false);
      expect(document.activeElement, from).toBe(button);
    }
    controller.destroy();
  });

  it('keeps the sound when the timeline is dragged before it has loaded', async () => {
    const { controller, audio, playSpy, pauseSpy } = setup();
    // As browsers do, pause() rejects the play() still waiting for data.
    let interrupt: ((reason: unknown) => void) | null = null;
    playSpy.mockImplementation(() => new Promise<void>((_resolve, reject) => { interrupt = reject; }));
    pauseSpy.mockImplementation(() => {
      interrupt?.(new DOMException('interrupted by a call to pause()', 'AbortError'));
      interrupt = null;
    });
    const cc = document.querySelector<HTMLButtonElement>('[data-stage-cc]')!;
    const scrub = document.querySelector<HTMLElement>('[data-stage-scrub]')!;
    cc.click();
    document.querySelector<HTMLButtonElement>('[data-video-play]')!.click();
    scrub.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true }));
    await Promise.resolve();
    scrub.dispatchEvent(new MouseEvent('pointerup', { bubbles: true }));
    // A film that had given up on its sound would have forced the captions on.
    expect(cc.getAttribute('aria-pressed')).toBe('false');
    const sought: number[] = [];
    Object.defineProperty(audio, 'readyState', { configurable: true, get: () => 4 });
    Object.defineProperty(audio, 'currentTime', { configurable: true, get: () => sought.at(-1) ?? 0, set: (v: number) => sought.push(v) });
    controller.seek(100);
    expect(sought).toEqual([100]);
    controller.destroy();
  });

  /** Animation frames that run one at a time, when the test asks. */
  const steppedFrames = () => {
    const asked = new Map<number, FrameRequestCallback>();
    let id = 0;
    let now = performance.now();
    vi.stubGlobal('requestAnimationFrame', (run: FrameRequestCallback) => { asked.set(++id, run); return id; });
    vi.stubGlobal('cancelAnimationFrame', (which: number) => { asked.delete(which); });
    return () => {
      const due = [...asked.values()];
      asked.clear();
      now += 16;
      for (const run of due) run(now);
    };
  };

  it('keeps the sign of waiting while the sound has run dry, until data is back', () => {
    // Before the stage, whose first frame is asked for as it mounts.
    const nextFrame = steppedFrames();
    const { controller, audio } = setup();
    const stage = document.querySelector<HTMLElement>('[data-video-stage]')!;
    let ready = 4;
    const frames = (count: number) => Array.from({ length: count }, () => {
      nextFrame();
      return stage.classList.contains('is-buffering');
    });
    Object.defineProperty(audio, 'readyState', { configurable: true, get: () => ready });
    Object.defineProperty(audio, 'paused', { configurable: true, get: () => false });
    controller.play();
    expect(frames(5)).not.toContain(true);

    // Only the moment shown is there: the sound stands still, and the element says so once.
    ready = 2;
    audio.dispatchEvent(new Event('waiting'));
    expect(frames(60)).not.toContain(false);
    // A seek that lands where nothing further has loaded waits too.
    audio.dispatchEvent(new Event('seeked'));
    expect(frames(5)).not.toContain(false);

    ready = 3;
    audio.dispatchEvent(new Event('canplay'));
    expect(frames(5)).not.toContain(true);
    controller.destroy();
  });

  it('shows that it waits from Play until the sound can go on, not only until its first moment is there', () => {
    // Before the stage, whose first frame is asked for as it mounts.
    const nextFrame = steppedFrames();
    const { controller, audio } = setup();
    const stage = document.querySelector<HTMLElement>('[data-video-stage]')!;
    let ready = 0;
    Object.defineProperty(audio, 'readyState', { configurable: true, get: () => ready });
    Object.defineProperty(audio, 'paused', { configurable: true, get: () => false });
    controller.play();
    nextFrame();
    expect(stage.classList.contains('is-buffering')).toBe(true);
    ready = 2;
    nextFrame();
    nextFrame();
    expect(stage.classList.contains('is-buffering')).toBe(true);
    ready = 3;
    audio.dispatchEvent(new Event('playing'));
    expect(stage.classList.contains('is-buffering')).toBe(false);
    controller.destroy();
  });

  it('leaves the keys to the page when Home comes back with the film out of sight', () => {
    // As browsers do, it reports once for a target it is newly given, and then only what changes.
    let visible = true;
    const watching = new Map<Element, boolean | null>();
    let report: IntersectionObserverCallback = () => {};
    vi.stubGlobal('IntersectionObserver', class {
      constructor(callback: IntersectionObserverCallback) { report = callback; }
      observe(target: Element) { if (!watching.has(target)) watching.set(target, null); }
      unobserve(target: Element) { watching.delete(target); }
      disconnect() { watching.clear(); }
    });
    const rendered = () => {
      for (const [target, told] of watching) {
        if (told === visible) continue;
        watching.set(target, visible);
        report([{ target, isIntersecting: visible } as unknown as IntersectionObserverEntry], {} as IntersectionObserver);
      }
    };
    const { controller, playSpy } = setup();
    const space = () => {
      const event = new KeyboardEvent('keydown', { key: ' ', bubbles: true, cancelable: true });
      document.body.dispatchEvent(event);
      return event.defaultPrevented;
    };
    rendered();
    controller.play();
    controller.pause();
    visible = false;
    rendered();
    playSpy.mockClear();
    expect(space()).toBe(false);

    controller.suspend();
    rendered();
    controller.resume();
    rendered();
    expect(space()).toBe(false);
    expect(playSpy).not.toHaveBeenCalled();

    // Back in sight, the keys are the film's again.
    visible = true;
    rendered();
    expect(space()).toBe(true);
    controller.destroy();
  });

  it('offers no transcript over a fullscreen film, and never keeps the height of the screen for the page', () => {
    const { controller } = setup();
    const stage = document.querySelector<HTMLElement>('[data-video-stage]')!;
    const hero = stage.closest<HTMLElement>('.hero')!;
    const transcript = document.querySelector<HTMLButtonElement>('[data-stage-transcript-btn]')!;
    vi.spyOn(document.querySelector('.stage-frame')!, 'getBoundingClientRect')
      .mockImplementation(() => new DOMRect(0, 0, 980, stage.classList.contains('is-fullscreen') ? 1010 : 480));
    controller.play();
    stage.classList.add('is-fullscreen');
    transcript.click();
    expect(hero.style.getPropertyValue('--stage-open-h')).toBe('');
    transcript.click();
    stage.classList.remove('is-fullscreen');
    transcript.click();
    expect(hero.style.getPropertyValue('--stage-open-h')).toBe('480px');
    // The transcript is not shown over a fullscreen film, so neither is its button.
    expect(css).toMatch(/\.stage\.is-fullscreen \.stage-transcript,\s*\.stage\.is-fullscreen \[data-stage-transcript-btn\]\s*\{\s*display: none;/);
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

// In fullscreen the controls and the pointer go after a moment without use, and stay for a keyboard moving through them.
describe('the controls over a fullscreen film', () => {
  let shown: Element | null = null;

  afterEach(() => {
    vi.useRealTimers();
    shown = null;
    Reflect.deleteProperty(document, 'fullscreenEnabled');
    Reflect.deleteProperty(document, 'fullscreenElement');
    Reflect.deleteProperty(HTMLElement.prototype, 'requestFullscreen');
  });

  const open = () => {
    Object.defineProperty(document, 'fullscreenEnabled', { configurable: true, value: true });
    Object.defineProperty(document, 'fullscreenElement', { configurable: true, get: () => shown });
    Object.defineProperty(HTMLElement.prototype, 'requestFullscreen', {
      configurable: true,
      value(this: HTMLElement) {
        shown = this;
        document.dispatchEvent(new Event('fullscreenchange'));
        return Promise.resolve();
      },
    });
    document.body.innerHTML = parse(html).body.innerHTML;
    const audio = document.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    vi.spyOn(audio, 'play').mockImplementation(() => Promise.resolve());
    vi.spyOn(audio, 'pause').mockImplementation(() => {});
    const controller = mountStage(document.body)!;
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    const q = <T extends HTMLElement = HTMLElement>(selector: string) => document.querySelector<T>(selector)!;
    const stage = q('[data-video-stage]');
    const focused = () => (document.activeElement ?? document.body) as HTMLElement;
    const key = (name: string) => {
      const target = focused();
      const event = new KeyboardEvent('keydown', { key: name, bubbles: true, cancelable: true });
      target.dispatchEvent(event);
      // A browser clicks the button that Enter or Space is pressed on.
      if ((name === 'Enter' || name === ' ') && target.tagName === 'BUTTON' && !event.defaultPrevented) target.click();
    };
    return {
      controller,
      audio,
      q,
      stage,
      focused,
      key,
      /** Tab moves the focus to `el`. */
      tabTo: (el: HTMLElement) => {
        key('Tab');
        el.focus();
      },
      click: (el: HTMLElement) => {
        el.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true }));
        el.focus();
        el.dispatchEvent(new MouseEvent('pointerup', { bubbles: true }));
        el.click();
      },
      end: () => audio.dispatchEvent(new Event('ended')),
      wait: () => vi.advanceTimersByTime(3000),
      hidden: () => stage.classList.contains('is-fs-quiet'),
    };
  };
  type Page = ReturnType<typeof open>;

  const goFullAndPlay = (p: Page) => {
    p.click(p.q('[data-video-play]'));
    p.click(p.q('[data-stage-fullscreen]'));
  };
  const rows: Array<[string, (p: Page) => void]> = [
    ['Play was clicked and F pressed', (p) => {
      p.click(p.q('[data-video-play]'));
      p.key('f');
    }],
    ['Enter was pressed on Play, then F', (p) => {
      p.tabTo(p.q('[data-video-play]'));
      p.key('Enter');
      p.key('f');
    }],
    ['the end card moved on to the Technical overview', (p) => {
      goFullAndPlay(p);
      p.end();
      p.click(p.q('[data-video-next]'));
    }],
    ['Replay was clicked', (p) => {
      goFullAndPlay(p);
      p.end();
      p.click(p.q('[data-video-replay]'));
    }],
    ['a chapter was chosen with the mouse', (p) => {
      goFullAndPlay(p);
      p.click(p.q('[data-stage-chapter-btn]'));
      p.click(document.querySelectorAll<HTMLElement>('.stage-chapter-item')[2]);
    }],
  ];
  for (const [name, visit] of rows) {
    it(`hides them after ${name}`, () => {
      const p = open();
      visit(p);
      expect(p.stage.classList.contains('is-fullscreen')).toBe(true);
      expect(p.stage.classList.contains('is-playing')).toBe(true);
      expect(p.hidden()).toBe(false);
      p.wait();
      expect(p.hidden()).toBe(true);
      p.controller.destroy();
    });
  }

  // What is clicked leaves the page at once, so the second click lands on the picture.
  for (const button of ['[data-video-play]', '[data-video-replay]', '[data-video-next]', '.stage-chapter-item']) {
    it(`plays on, out of full screen, after a double click on ${button}`, () => {
      const p = open();
      if (button !== '[data-video-play]') p.click(p.q('[data-video-play]'));
      if (button === '.stage-chapter-item') p.click(p.q('[data-stage-chapter-btn]'));
      else if (button !== '[data-video-play]') p.end();
      const picture = p.q('[data-stage-viewport]');
      const press = (el: HTMLElement, type: string, detail: number) => el.dispatchEvent(new MouseEvent(type, { bubbles: true, detail }));
      press(p.q(button), 'click', 1);
      press(picture, 'click', 2);
      press(picture, 'dblclick', 2);
      expect(p.stage.classList.contains('is-playing')).toBe(true);
      expect(p.stage.classList.contains('is-fullscreen')).toBe(false);
      // One on the picture itself pauses, plays on and fills the screen.
      press(picture, 'click', 1);
      expect(p.stage.classList.contains('is-playing')).toBe(false);
      press(picture, 'click', 2);
      press(picture, 'dblclick', 2);
      expect(p.stage.classList.contains('is-playing')).toBe(true);
      expect(p.stage.classList.contains('is-fullscreen')).toBe(true);
      p.controller.destroy();
    });
  }

  it('fills the screen on a double click whose first click only brought the window back', () => {
    const p = open();
    p.click(p.q('[data-video-play]'));
    window.dispatchEvent(new Event('blur'));
    p.q('[data-stage-viewport]').dispatchEvent(new MouseEvent('dblclick', { bubbles: true, detail: 2 }));
    expect(p.stage.classList.contains('is-fullscreen')).toBe(true);
    p.controller.destroy();
  });

  it('keeps them for a keyboard moving through them, until the mouse is used', () => {
    const p = open();
    goFullAndPlay(p);
    for (const control of ['[data-stage-toggle]', '[data-stage-speed]', '[data-stage-scrub]']) {
      p.tabTo(p.q(control));
      p.wait();
      expect(p.hidden(), control).toBe(false);
    }
    // Acting on the control the keyboard is on leaves it there.
    p.tabTo(p.q('[data-stage-speed]'));
    p.key('Enter');
    p.wait();
    expect(p.hidden()).toBe(false);
    // Escape takes the keyboard from the chapter menu back to its button.
    p.tabTo(p.q('[data-stage-chapter-btn]'));
    p.key('Enter');
    p.key('Escape');
    p.wait();
    expect(p.hidden()).toBe(false);
    p.stage.dispatchEvent(new MouseEvent('pointermove', { bubbles: true }));
    p.wait();
    expect(p.hidden()).toBe(true);
    p.tabTo(p.q('[data-stage-toggle]'));
    p.click(p.q('[data-stage-cc]'));
    p.wait();
    expect(p.hidden()).toBe(true);
    p.controller.destroy();
  });

  it('keeps them for a focus that lands on them with no press and no key', () => {
    const p = open();
    goFullAndPlay(p);
    p.wait();
    expect(p.hidden()).toBe(true);
    // A screen reader's cursor, or voice or switch control: the page hears no key and no press.
    p.q('[data-stage-speed]').focus();
    expect(p.hidden()).toBe(false);
    p.wait();
    expect(p.hidden()).toBe(false);
    // A tap moves the focus after the finger has left.
    const mute = p.q('[data-stage-mute]');
    mute.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true }));
    mute.dispatchEvent(new MouseEvent('pointerup', { bubbles: true }));
    mute.focus();
    mute.click();
    p.wait();
    expect(p.hidden()).toBe(true);
    // Coming back to the window, the browser gives the control its focus again: nothing moved it.
    window.dispatchEvent(new FocusEvent('blur'));
    mute.blur();
    mute.focus();
    p.wait();
    expect(p.hidden()).toBe(true);
    // From there, a move to another control is one.
    p.q('[data-stage-cc]').focus();
    p.wait();
    expect(p.hidden()).toBe(false);
    p.controller.destroy();
  });

  it('brings them back before a key acts, wherever the focus is', () => {
    const p = open();
    goFullAndPlay(p);
    const scrub = p.q('[data-stage-scrub]');
    let seenHidden: boolean | null = null;
    scrub.addEventListener('keydown', () => {
      seenHidden = p.hidden();
    });
    p.click(scrub);
    p.wait();
    expect(p.hidden()).toBe(true);
    p.key('ArrowRight');
    expect(seenHidden).toBe(false);
    expect(p.hidden()).toBe(false);
    // A click on the film leaves the focus on the page itself, outside the stage.
    p.focused().blur();
    p.wait();
    expect(p.hidden()).toBe(true);
    p.key('m');
    expect(p.hidden()).toBe(false);
    p.wait();
    expect(p.hidden()).toBe(true);
    p.controller.destroy();
  });

  it('over random use, hides them unless the keyboard put the focus on one', () => {
    const controls = ['[data-stage-toggle]', '[data-stage-chapter-btn]', '[data-stage-speed]', '[data-stage-cc]', '[data-stage-mute]', '[data-stage-scrub]'];
    for (let seed = 1; seed <= 200; seed++) {
      let state = seed * 2654435761;
      const random = (n: number) => {
        state = (Math.imul(state ^ (state >>> 15), 2246822507) + 0x6d2b79f5) >>> 0;
        return state % n;
      };
      const p = open();
      goFullAndPlay(p);
      // The reference: whether the keyboard was the last to put the focus where it is.
      let byKeyboard = false;
      const is = (name: string) => p.stage.classList.contains(`is-${name}`);
      const menu = () => p.q('[data-stage-chapter-menu]');
      const items = () => [...document.querySelectorAll<HTMLElement>('.stage-chapter-item')];
      const trace: string[] = [];
      for (let step = 0; step < 30; step++) {
        const control = controls[random(controls.length)];
        const moves: Array<[string, () => void]> = [];
        if (!menu().hidden) {
          const item = items()[random(items().length)];
          moves.push(['Enter on a chapter', () => { item.focus(); p.key('Enter'); byKeyboard = false; }]);
          moves.push(['click a chapter', () => { p.click(item); byKeyboard = false; }]);
          moves.push(['Escape', () => { p.key('Escape'); byKeyboard = true; }]);
          moves.push(['Tab from the menu', () => { p.key('Tab'); byKeyboard = true; }]);
        } else if (is('ended')) {
          const button = items().length && p.q('[data-video-next]').hidden ? '[data-video-replay]' : ['[data-video-replay]', '[data-video-next]'][random(2)];
          moves.push([`click ${button}`, () => { p.click(p.q(button)); byKeyboard = false; }]);
          moves.push([`Enter on ${button}`, () => { p.tabTo(p.q(button)); p.key('Enter'); byKeyboard = false; }]);
        } else {
          moves.push([`Tab to ${control}`, () => { p.tabTo(p.q(control)); byKeyboard = true; }]);
          moves.push([`click ${control}`, () => { p.click(p.q(control)); byKeyboard = false; }]);
          moves.push(['move the mouse', () => { p.stage.dispatchEvent(new MouseEvent('pointermove', { bubbles: true })); byKeyboard = false; }]);
          moves.push(['Enter', () => { p.key('Enter'); }]);
          moves.push([`a screen reader moves to ${control}`, () => {
            const target = p.q(control);
            if (p.focused() === target) return;
            target.focus();
            byKeyboard = true;
          }]);
          moves.push(['the window goes and comes back', () => {
            const held = p.focused();
            if (held === document.body) return;
            window.dispatchEvent(new FocusEvent('blur'));
            held.blur();
            held.focus();
          }]);
          moves.push(['a shortcut', () => { p.key(['k', 'm', 'c', 'ArrowRight'][random(4)]); }]);
          if (is('playing')) moves.push(['the end', () => { p.end(); byKeyboard = false; }]);
        }
        const [name, move] = moves[random(moves.length)];
        trace.push(name);
        move();
        // Long enough for a film's code to be given up on, which starts the wait again.
        vi.advanceTimersByTime(20_000);
        const inControls = p.q('[data-stage-controls]').contains(document.activeElement);
        const expected = is('playing') && menu().hidden && !(byKeyboard && inControls);
        expect(p.hidden(), `seed ${seed}: ${trace.join(', ')}`).toBe(expected);
      }
      p.controller.destroy();
      vi.useRealTimers();
    }
  }, 60_000);
});

// A film's drawing code arrives over the network. These hold it back, so the wait can be looked at.
describe('a walkthrough whose drawing code has not arrived', () => {
  type Code = { arrive(): void; fail(): void; requests: number };

  /** A fresh home page whose canvas stages only record which film they draw, and whose Technical code waits. */
  const open = async (search = '') => {
    vi.resetModules();
    let arrive!: () => void;
    let fail!: () => void;
    const gate = new Promise<void>((resolve, reject) => {
      arrive = resolve;
      fail = () => reject(new Error('chunk gone'));
    });
    gate.catch(() => {});
    const code: Code = { arrive: () => arrive(), fail: () => fail(), requests: 0 };
    const stageOf = (film: string) => (container: HTMLElement) => {
      const canvas = document.createElement('canvas');
      canvas.dataset.film = film;
      container.replaceChildren(canvas);
      return {
        ready: Promise.resolve(),
        renderAt: () => {},
        renderPoster: () => {},
        launchFromPoster: () => {},
        seekTo: () => {},
        swapSculpture: (next: { film: string }) => {
          canvas.dataset.film = next.film;
        },
        setTheme: () => {},
        setReducedMotion: () => {},
        setViewScale: () => {},
        dispose: () => canvas.remove(),
      };
    };
    vi.doMock('./trilogy/sculpture/overview', () => ({
      createOverviewStage: stageOf('overview'),
      createOverviewSculpture: () => ({ film: 'overview' }),
    }));
    vi.doMock('./trilogy/sculpture/architecture', async () => {
      code.requests++;
      await gate;
      return { createArchitectureStage: stageOf('architecture'), createArchitectureSculpture: () => ({ film: 'architecture' }) };
    });
    const fresh = await import('./home');
    window.history.replaceState(null, '', `/${search}`);
    document.body.innerHTML = parse(html).body.innerHTML;
    const audio = document.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    // Sound as a browser gives it: play() and pause() flip `paused` at once and report it in a later task.
    const sound = { paused: true, plays: 0, events: [] as string[] };
    const play = vi.spyOn(audio, 'play').mockImplementation(() => {
      sound.paused = false;
      sound.plays++;
      sound.events.push('play');
      return Promise.resolve();
    });
    vi.spyOn(audio, 'pause').mockImplementation(() => {
      if (sound.paused) return;
      sound.paused = true;
      sound.events.push('pause');
    });
    Object.defineProperty(audio, 'paused', { configurable: true, get: () => sound.paused });
    const controller = fresh.mountStage(document.body)!;
    const q = <T extends HTMLElement = HTMLElement>(selector: string) => document.querySelector<T>(selector)!;
    const stage = q('[data-video-stage]');
    return {
      controller,
      audio,
      play,
      sound,
      code,
      q,
      stage,
      deliver: () => sound.events.splice(0).forEach((name) => audio.dispatchEvent(new Event(name))),
      drawn: () => document.querySelector<HTMLCanvasElement>('.st-canvas-layer canvas')?.dataset.film ?? null,
      shown: () => [...document.querySelectorAll<HTMLElement>('.st-scene-layer.is-active')].map((el) => el.dataset.scene),
      settle: () => vi.dynamicImportSettled(),
    };
  };

  afterEach(() => {
    vi.useRealTimers();
    vi.doUnmock('./trilogy/sculpture/overview');
    vi.doUnmock('./trilogy/sculpture/architecture');
  });

  it('shows the chosen film\'s own still picture, not the film before it', async () => {
    const t = await open();
    expect(t.drawn()).toBe('overview');
    t.q('#tab-architecture').click();
    expect(t.drawn()).toBeNull();
    expect(t.shown()).toEqual(['poster']);
    expect(t.q('.st-scene-layer[data-scene="poster"]').textContent).toContain('Technical overview');
    t.code.arrive();
    await t.settle();
    expect(t.drawn()).toBe('architecture');
    expect(t.stage.classList.contains('is-idle')).toBe(true);
    expect(t.play).not.toHaveBeenCalled();
    t.controller.destroy();
  });

  it('keeps the sound waiting after Play, then starts picture and sound together', async () => {
    const t = await open('?watch=architecture');
    t.q('[data-video-play]').click();
    // The element is played inside the click, which lets a browser start it later, and is silent at once.
    expect(t.play).toHaveBeenCalledTimes(1);
    expect(t.sound.paused).toBe(true);
    t.deliver();
    expect(t.stage.classList.contains('is-playing')).toBe(true);
    expect(t.stage.classList.contains('is-buffering')).toBe(true);
    expect(t.shown()).toEqual(['poster']);
    expect(t.q('[data-stage-subtitle]').classList.contains('is-visible')).toBe(false);
    t.code.arrive();
    await t.settle();
    expect(t.drawn()).toBe('architecture');
    expect(t.sound.paused).toBe(false);
    expect(t.stage.classList.contains('is-playing')).toBe(true);
    t.controller.destroy();
  });

  it('keeps showing that it waits, whatever the sound reports meanwhile', async () => {
    const t = await open('?watch=architecture');
    // The sound's details are there, so putting it at the start is answered by `seeked`.
    Object.defineProperty(t.audio, 'readyState', { configurable: true, get: () => 4 });
    t.q('[data-video-play]').click();
    t.deliver();
    for (const event of ['loadedmetadata', 'loadeddata', 'seeked', 'canplay', 'playing', 'play', 'pause', 'waiting', 'stalled', 'ended', 'error']) {
      t.audio.dispatchEvent(new Event(event));
      expect(t.stage.classList.contains('is-buffering'), event).toBe(true);
    }
    // Pause ends the wait, and its sign with it.
    t.q('[data-stage-toggle]').click();
    expect(t.stage.classList.contains('is-buffering')).toBe(false);
    t.controller.destroy();
  });

  it('waits the same way when the end card moves on to the Technical overview', async () => {
    const t = await open();
    t.q('[data-video-play]').click();
    t.sound.paused = true;
    t.audio.dispatchEvent(new Event('ended'));
    t.sound.events.length = 0;
    t.q('[data-video-next]').click();
    t.deliver();
    expect(t.controller.active()).toBe('architecture');
    expect(t.drawn()).toBeNull();
    expect(t.sound.paused).toBe(true);
    expect(t.stage.classList.contains('is-playing')).toBe(true);
    t.code.arrive();
    await t.settle();
    expect(t.drawn()).toBe('architecture');
    expect(t.sound.paused).toBe(false);
    t.controller.destroy();
  });

  it('keeps the still picture through a seek, and starts from the chosen place', async () => {
    const t = await open('?watch=architecture');
    t.q('[data-video-play]').click();
    t.controller.seek(100);
    t.deliver();
    expect(t.shown()).toEqual(['poster']);
    expect(t.sound.paused).toBe(true);
    expect(t.stage.classList.contains('is-buffering')).toBe(true);
    t.code.arrive();
    await t.settle();
    expect(t.sound.paused).toBe(false);
    expect(t.q('[data-stage-scrub]').getAttribute('aria-valuenow')).toBe('100');
    t.controller.destroy();
  });

  it('ends the film when the end was chosen during the wait', async () => {
    const t = await open('?watch=architecture');
    t.q('[data-video-play]').click();
    t.controller.seek(10_000);
    t.deliver();
    t.code.arrive();
    await t.settle();
    expect(t.stage.classList.contains('is-ended')).toBe(true);
    expect(t.sound.paused).toBe(true);
    t.controller.destroy();
  });

  it('starts nothing when Pause was pressed during the wait', async () => {
    const t = await open('?watch=architecture');
    t.q('[data-video-play]').click();
    t.q('[data-stage-toggle]').click();
    t.deliver();
    expect(t.stage.classList.contains('is-paused')).toBe(true);
    expect(t.stage.classList.contains('is-buffering')).toBe(false);
    t.code.arrive();
    await t.settle();
    expect(t.drawn()).toBe('architecture');
    expect(t.stage.classList.contains('is-paused')).toBe(true);
    expect(t.sound.paused).toBe(true);
    t.controller.destroy();
  });

  it('starts nothing for a film the visitor has left', async () => {
    const t = await open('?watch=architecture');
    t.q('[data-video-play]').click();
    t.q('#tab-overview').click();
    t.deliver();
    t.code.arrive();
    await t.settle();
    expect(t.drawn()).toBe('overview');
    expect(t.sound.paused).toBe(true);
    expect(t.stage.classList.contains('is-idle')).toBe(true);
    t.controller.destroy();
  });

  it('plays the scenes in words with the sound when the code cannot be had', async () => {
    const t = await open('?watch=architecture');
    t.q('[data-video-play]').click();
    t.deliver();
    t.code.fail();
    await t.settle();
    await vi.waitFor(() => expect(t.shown()).toEqual(['proofs']));
    expect(t.sound.paused).toBe(false);
    expect(t.stage.classList.contains('is-playing')).toBe(true);
    t.controller.destroy();
  });

  it('stops waiting for code that never answers, and takes it if it comes after all', async () => {
    const t = await open('?watch=architecture');
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    t.q('[data-video-play]').click();
    t.deliver();
    vi.advanceTimersByTime(14_000);
    expect(t.sound.paused).toBe(true);
    vi.advanceTimersByTime(2_000);
    expect(t.shown()).toEqual(['proofs']);
    expect(t.sound.paused).toBe(false);
    vi.useRealTimers();
    t.code.arrive();
    await t.settle();
    expect(t.drawn()).toBe('architecture');
    expect(t.stage.classList.contains('is-playing')).toBe(true);
    t.controller.destroy();
  });

  it('fetches the code as soon as the keyboard reaches the walkthrough tabs', async () => {
    const t = await open();
    expect(t.code.requests).toBe(0);
    t.q('#tab-overview').focus();
    await vi.waitFor(() => expect(t.code.requests).toBe(1));
    t.controller.destroy();
  });

  it('over random visits, never draws another film and never sounds before the chosen film is drawn', async () => {
    for (let seed = 1; seed <= 120; seed++) {
      let state = seed * 2654435761;
      const random = (n: number) => {
        state = (Math.imul(state ^ (state >>> 15), 2246822507) + 0x6d2b79f5) >>> 0;
        return state % n;
      };
      const t = await open(random(2) ? '?watch=architecture' : '');
      // Sound whose details are there answers a change of place with `seeked`; without them the change is kept back.
      const readyState = random(2) ? 4 : 0;
      Object.defineProperty(t.audio, 'readyState', { configurable: true, get: () => readyState });
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      let answer: 'none' | 'arrived' | 'failed' = 'none';
      // Whether the chosen film may show its scenes in words: its code failed, or Play waited out its deadline.
      let inWords = false;
      let chosen = t.controller.active();
      const is = (name: string) => t.stage.classList.contains(`is-${name}`);
      const waiting = () => chosen === 'architecture' && answer !== 'arrived' && !inWords;
      const trace: string[] = [];
      let away = false;
      for (let step = 0; step < 40; step++) {
        // A page parked behind the Workshop takes no click and no key.
        const moves: Array<[string, () => void]> = away ? [['come back', () => { away = false; t.controller.resume(); }]] : [
          ['tab overview', () => t.q('#tab-overview').click()],
          ['tab architecture', () => t.q('#tab-architecture').click()],
          ['toggle', () => t.q('[data-stage-toggle]').click()],
          ['play', () => t.controller.play()],
          ['pause', () => t.controller.pause()],
          ['seek', () => t.controller.seek(random(300))],
          ['the sound reports', () => {
            for (const report of ['loadeddata', 'canplay', 'seeked', 'stalled']) t.audio.dispatchEvent(new Event(report));
          }],
          ['chapter', () => {
            const items = document.querySelectorAll<HTMLButtonElement>('.stage-chapter-item');
            items[random(items.length)].click();
          }],
          ['media key', () => {
            if (!t.sound.paused) return;
            void t.audio.play();
          }],
          ['leave', () => { away = true; t.controller.suspend(); }],
        ];
        if (!away && is('playing') && !t.sound.paused) {
          moves.push(['the end', () => {
            t.sound.paused = true;
            t.audio.dispatchEvent(new Event('ended'));
          }]);
        }
        if (!away && is('ended')) {
          moves.push(['next', () => t.q(chosen === 'overview' ? '[data-video-next]' : '[data-video-replay]').click()]);
        }
        if (answer === 'none') {
          moves.push(['code arrives', () => { answer = 'arrived'; t.code.arrive(); }]);
          moves.push(['code fails', () => { answer = 'failed'; t.code.fail(); }]);
          moves.push(['deadline', () => {
            if (waiting() && is('playing')) inWords = true;
            vi.advanceTimersByTime(16_000);
          }]);
        }
        const [name, move] = moves[random(moves.length)];
        trace.push(name);
        move();
        if (t.controller.active() !== chosen) {
          chosen = t.controller.active();
          inWords = false;
          // Loading another source pauses the element and drops what it had still to report.
          t.sound.events.length = 0;
        }
        if (answer !== 'none') {
          await t.settle();
          await new Promise((done) => setImmediate(done));
          if (answer === 'failed') inWords = chosen === 'architecture';
        }
        // A browser reports sound a moment later; sometimes the visitor is quicker.
        if (name !== 'play' || random(2)) t.deliver();
        if (t.sound.events.length) continue;
        const where = `seed ${seed}: ${trace.join(', ')}`;
        expect([chosen, null], where).toContain(t.drawn());
        if (waiting()) {
          expect(t.drawn(), where).toBeNull();
          expect(t.shown(), where).toEqual(['poster']);
          expect(t.sound.paused, where).toBe(true);
          if (is('playing')) expect(is('buffering'), where).toBe(true);
        } else {
          expect(t.sound.paused, where).toBe(!is('playing'));
        }
      }
      t.controller.destroy();
      vi.useRealTimers();
    }
  }, 60_000);
});
