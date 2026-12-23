import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ensureSymbols, installNavigation, routeForPath } from './nav';
import type { NavigationHandle, RouteController } from './nav';

const read = (file: string) => readFileSync(join(process.cwd(), file), 'utf8');

function mountShell(initialPage: 'home' | 'workshop' = 'home'): {
  shell: HTMLElement;
  main: HTMLElement;
  homeLink: HTMLAnchorElement;
  workshopLink: HTMLAnchorElement;
  githubLink: HTMLAnchorElement;
  filmLink: HTMLAnchorElement;
  themeMenu: HTMLElement;
  themeTrigger: HTMLButtonElement;
} {
  document.head.innerHTML = `
    <title>${initialPage === 'home' ? 'Ravine' : 'Workshop — Ravine'}</title>
    <meta name="description" content="initial" />
    <meta property="og:title" content="initial" />
    <meta property="og:description" content="initial" />
    <meta property="og:url" content="https://ravine.sh/" />
    <link rel="canonical" href="https://ravine.sh/" />
  `;
  document.body.innerHTML = `
    <svg class="symbols" xmlns="http://www.w3.org/2000/svg"><defs><symbol id="theme-auto" viewBox="0 0 24 24"></symbol></defs></svg>
    <div class="page-shell ${initialPage === 'home' ? 'home-shell' : 'workshop-shell'}">
      <header class="site-header">
        <a class="brand" href="/">Ravine</a>
        <div class="header-right">
          <nav>
            <a href="/workshop"${initialPage === 'workshop' ? ' aria-current="page"' : ''}>Workshop</a>
            <a href="https://github.com/amontlabs/ravine"${initialPage === 'workshop' ? ' class="source-nav"' : ''}>GitHub</a>
          </nav>
          <div class="header-actions">
            <div class="theme-switch">
              <button type="button" data-theme-trigger aria-expanded="false">Theme</button>
              <div id="theme-menu" hidden></div>
            </div>
          </div>
        </div>
      </header>
      <main id="main" class="${initialPage}">
        <a id="film-link" href="/films/sandbox-is-a-computer/">Film</a>
        <a id="hash-link" href="#model">Model</a>
      </main>
      <footer class="site-footer">Footer</footer>
    </div>
  `;
  return {
    shell: document.querySelector<HTMLElement>('.page-shell')!,
    main: document.querySelector<HTMLElement>('main')!,
    homeLink: document.querySelector<HTMLAnchorElement>('a.brand')!,
    workshopLink: document.querySelector<HTMLAnchorElement>('nav a[href="/workshop"]')!,
    githubLink: document.querySelector<HTMLAnchorElement>('nav a[href*="github.com"]')!,
    filmLink: document.querySelector<HTMLAnchorElement>('#film-link')!,
    themeMenu: document.getElementById('theme-menu')!,
    themeTrigger: document.querySelector<HTMLButtonElement>('[data-theme-trigger]')!,
  };
}

function makeController(page: 'home' | 'workshop', existingMain?: HTMLElement): {
  controller: RouteController;
  events: string[];
  lastUrl: () => URL | null;
} {
  const main = existingMain ?? document.createElement('main');
  main.id = 'main';
  main.dataset.page = page;
  const events: string[] = [];
  let url: URL | null = null;
  return {
    events,
    lastUrl: () => url,
    controller: {
      page,
      main,
      meta: {
        title: page === 'home' ? 'Ravine' : 'Workshop — Ravine',
        description: `${page} description`,
        canonical: page === 'home' ? 'https://ravine.sh/' : 'https://ravine.sh/workshop',
      },
      activate(nextUrl) {
        events.push(`activate:${page}`);
        url = nextUrl;
      },
      suspend() {
        events.push(`suspend:${page}`);
      },
    },
  };
}

let activeNav: NavigationHandle | null = null;

afterEach(() => {
  activeNav?.destroy();
  activeNav = null;
  document.documentElement.className = '';
  document.body.innerHTML = '';
  document.head.innerHTML = '';
  window.history.replaceState(null, '', '/');
  vi.restoreAllMocks();
});

describe('persistent shell router (nav.ts)', () => {
  it('maps Home and Workshop paths and leaves films and unknown paths for native navigation', () => {
    expect(routeForPath('/')).toBe('home');
    expect(routeForPath('/index.html')).toBe('home');
    expect(routeForPath('/workshop')).toBe('workshop');
    expect(routeForPath('/workshop/')).toBe('workshop');
    expect(routeForPath('/workshop/index.html')).toBe('workshop');
    expect(routeForPath('/films/sandbox-is-a-computer/')).toBeNull();
    expect(routeForPath('/api/state')).toBeNull();
  });

  it('merges missing SVG symbols once without duplicating existing definitions', () => {
    mountShell('home');
    const markup =
      '<svg class="symbols" xmlns="http://www.w3.org/2000/svg"><defs>' +
      '<symbol id="theme-auto" viewBox="0 0 24 24"><circle /></symbol>' +
      '<symbol id="github-icon" viewBox="0 0 24 24"><path d="M0 0" /></symbol>' +
      '</defs></svg>';
    ensureSymbols(document, markup);
    ensureSymbols(document, markup);
    expect(document.querySelectorAll('svg.symbols symbol[id="theme-auto"]')).toHaveLength(1);
    expect(document.querySelectorAll('svg.symbols symbol[id="github-icon"]')).toHaveLength(1);
  });

  it('keeps .theme-switch alone in .header-actions on both HTML entries, with no account slot', () => {
    for (const file of ['index.html', 'workshop/index.html']) {
      const parsed = new DOMParser().parseFromString(read(file), 'text/html');
      const actions = parsed.querySelector('.site-header .header-actions');
      expect([...(actions?.children ?? [])].map((node) => node.className), file).toEqual(['theme-switch']);
      expect(parsed.getElementById('workshop-account'), file).toBeNull();
      const themeMeta = parsed.head.querySelector('meta[name="theme-color"]');
      const firstScript = parsed.head.querySelector('script');
      expect(themeMeta && firstScript && Boolean(themeMeta.compareDocumentPosition(firstScript) & Node.DOCUMENT_POSITION_FOLLOWING), file).toBe(true);
    }
  });

  it('swaps Home and Workshop in place, preserves DOM instances, syncs chrome/meta and suspends before attaching', async () => {
    const dom = mountShell('home');
    const log: string[] = [];
    const home = makeController('home', dom.main);
    const workshop = makeController('workshop');
    const origHomeSuspend = home.controller.suspend;
    const origWsActivate = workshop.controller.activate;
    home.controller.suspend = () => {
      log.push('suspend:home');
      origHomeSuspend();
    };
    workshop.controller.activate = (u) => {
      log.push('activate:workshop');
      origWsActivate(u);
    };

    const loadWorkshop = vi.fn(async () => workshop.controller);
    activeNav = installNavigation({
      initial: home.controller,
      loaders: { home: async () => home.controller, workshop: loadWorkshop },
      prewarmOnIdle: false,
    });

    // Open the theme menu first so we verify navigation closes it.
    dom.themeMenu.hidden = false;
    dom.themeTrigger.setAttribute('aria-expanded', 'true');

    dom.workshopLink.click();
    await vi.waitFor(() => expect(activeNav?.current()).toBe('workshop'));

    expect(log).toEqual(['suspend:home', 'activate:workshop']);
    expect(loadWorkshop).toHaveBeenCalledTimes(1);
    expect(window.location.pathname).toBe('/workshop');
    expect(dom.shell.classList.contains('workshop-shell')).toBe(true);
    expect(dom.shell.classList.contains('home-shell')).toBe(false);
    expect(dom.workshopLink.getAttribute('aria-current')).toBe('page');
    expect(dom.githubLink.classList.contains('source-nav')).toBe(true);
    expect(document.title).toBe('Workshop — Ravine');
    expect(document.querySelector('link[rel="canonical"]')?.getAttribute('href')).toBe('https://ravine.sh/workshop');
    expect(dom.shell.querySelector('main')).toBe(workshop.controller.main);
    expect(dom.themeMenu.hidden).toBe(true);
    expect(dom.themeTrigger.getAttribute('aria-expanded')).toBe('false');

    // Return to Home: reuses the exact same Home <main> node.
    dom.homeLink.click();
    await vi.waitFor(() => expect(activeNav?.current()).toBe('home'));

    expect(window.location.pathname).toBe('/');
    expect(dom.shell.querySelector('main')).toBe(home.controller.main);
    expect(dom.shell.classList.contains('home-shell')).toBe(true);
    expect(dom.workshopLink.getAttribute('aria-current')).toBeNull();
    expect(dom.githubLink.classList.contains('source-nav')).toBe(false);
    expect(document.title).toBe('Ravine');
    expect(home.events).toEqual(['suspend:home', 'activate:home']);
    expect(workshop.events).toEqual(['activate:workshop', 'suspend:workshop']);
  });

  it('prewarms the target route on hover/focus once and ignores modified, external, hash, and /films/ clicks', async () => {
    const dom = mountShell('home');
    const home = makeController('home', dom.main);
    const workshop = makeController('workshop');
    const loadWorkshop = vi.fn(async () => workshop.controller);

    activeNav = installNavigation({
      initial: home.controller,
      loaders: { home: async () => home.controller, workshop: loadWorkshop },
      prewarmOnIdle: false,
    });

    dom.workshopLink.dispatchEvent(new Event('pointerover', { bubbles: true }));
    dom.workshopLink.dispatchEvent(new FocusEvent('focusin', { bubbles: true }));
    expect(loadWorkshop).toHaveBeenCalledTimes(1);

    // Modified click stays unhandled so browser opens a new tab natively.
    const metaClick = new MouseEvent('click', { bubbles: true, cancelable: true, metaKey: true });
    dom.workshopLink.dispatchEvent(metaClick);
    expect(metaClick.defaultPrevented).toBe(false);

    // /films/ link is NOT intercepted.
    const filmClick = new MouseEvent('click', { bubbles: true, cancelable: true });
    dom.filmLink.dispatchEvent(filmClick);
    expect(filmClick.defaultPrevented).toBe(false);

    // External GitHub link is NOT intercepted.
    const extClick = new MouseEvent('click', { bubbles: true, cancelable: true });
    dom.githubLink.dispatchEvent(extClick);
    expect(extClick.defaultPrevented).toBe(false);
  });

  it('uses View Transitions when supported and clears html.is-navigating when finished', async () => {
    const dom = mountShell('home');
    const home = makeController('home', dom.main);
    const workshop = makeController('workshop');
    let finishVt!: () => void;
    const finished = new Promise<void>((resolve) => {
      finishVt = resolve;
    });
    const startViewTransition = vi.fn((update: () => void) => {
      expect(document.documentElement.classList.contains('is-navigating')).toBe(true);
      update();
      return {
        finished,
        ready: Promise.resolve(),
        updateCallbackDone: Promise.resolve(),
        skipTransition: vi.fn(),
        types: new Set<string>(),
      } as unknown as ViewTransition;
    });
    Object.defineProperty(document, 'startViewTransition', {
      value: startViewTransition,
      configurable: true,
      writable: true,
    });

    activeNav = installNavigation({
      initial: home.controller,
      loaders: { home: async () => home.controller, workshop: async () => workshop.controller },
      prewarmOnIdle: false,
    });

    await activeNav.navigate('/workshop');
    expect(startViewTransition).toHaveBeenCalledTimes(1);
    expect(document.documentElement.classList.contains('is-navigating')).toBe(true);

    finishVt();
    await finished;
    await Promise.resolve();
    expect(document.documentElement.classList.contains('is-navigating')).toBe(false);

    // Rapid second navigation calls skipTransition() and rejects ready/finished without unhandled rejections.
    let rejectFirstReady!: (err: unknown) => void;
    let rejectFirstFinished!: (err: unknown) => void;
    let finishSecond!: () => void;
    let calls = 0;
    const rapidVt = vi.fn((update: () => void) => {
      calls += 1;
      update();
      if (calls === 1) {
        const ready = new Promise<void>((_, reject) => { rejectFirstReady = reject; });
        const fin = new Promise<void>((_, reject) => { rejectFirstFinished = reject; });
        return {
          ready,
          finished: fin,
          updateCallbackDone: Promise.resolve(),
          skipTransition: () => {
            rejectFirstReady(new DOMException('Transition was skipped.', 'AbortError'));
            rejectFirstFinished(new DOMException('Transition was skipped.', 'AbortError'));
          },
          types: new Set<string>(),
        } as unknown as ViewTransition;
      }
      return {
        ready: Promise.resolve(),
        finished: new Promise<void>((resolve) => { finishSecond = resolve; }),
        updateCallbackDone: Promise.resolve(),
        skipTransition: vi.fn(),
        types: new Set<string>(),
      } as unknown as ViewTransition;
    });
    Object.defineProperty(document, 'startViewTransition', {
      value: rapidVt,
      configurable: true,
      writable: true,
    });
    await activeNav.navigate('/');
    await activeNav.navigate('/workshop');
    expect(rapidVt).toHaveBeenCalledTimes(2);
    expect(document.documentElement.classList.contains('is-navigating')).toBe(true);
    finishSecond();
    await new Promise((r) => setTimeout(r, 0));
    expect(document.documentElement.classList.contains('is-navigating')).toBe(false);
    Reflect.deleteProperty(document, 'startViewTransition');
  });

  it('handles browser popstate back/forward and forwards query params like ?watch=architecture', async () => {
    const dom = mountShell('workshop');
    window.history.replaceState(null, '', '/workshop');
    const workshop = makeController('workshop', dom.main);
    const home = makeController('home');
    const scrollTo = vi.spyOn(window, 'scrollTo').mockImplementation(() => {});

    activeNav = installNavigation({
      initial: workshop.controller,
      loaders: { home: async () => home.controller, workshop: async () => workshop.controller },
      prewarmOnIdle: false,
    });

    await activeNav.navigate('/?watch=architecture');
    expect(activeNav.current()).toBe('home');
    expect(home.lastUrl()?.search).toBe('?watch=architecture');
    expect(window.location.search).toBe('?watch=architecture');

    // Simulate browser Back to /workshop.
    window.history.replaceState(null, '', '/workshop');
    window.dispatchEvent(new PopStateEvent('popstate'));
    await vi.waitFor(() => expect(activeNav?.current()).toBe('workshop'));
    expect(scrollTo).toHaveBeenCalled();
  });

  /**
   * A home and a Workshop on a page whose scroll is followed, with real back and forward steps. As on the real page,
   * a home that kept the Technical walkthrough names it in an address that names none.
   */
  const visits = () => {
    // Every test starts at the Workshop's address (test-setup.ts).
    window.history.replaceState(null, '', '/');
    const dom = mountShell('home');
    let y = 0;
    vi.spyOn(window, 'scrollY', 'get').mockImplementation(() => y);
    vi.spyOn(window, 'scrollTo').mockImplementation(((to: ScrollToOptions) => { y = to.top ?? 0; }) as typeof window.scrollTo);
    const home = makeController('home', dom.main).controller;
    const workshop = makeController('workshop').controller;
    const stage = { kept: 'overview' };
    const name = (film: string) => {
      stage.kept = film;
      window.history.replaceState(window.history.state, '', `/?watch=${film}`);
    };
    home.activate = (url) => {
      stage.kept = url.searchParams.get('watch') ?? stage.kept;
      if (!url.searchParams.has('watch') && stage.kept === 'architecture') name(stage.kept);
    };
    activeNav = installNavigation({ initial: home, loaders: { home: async () => home, workshop: async () => workshop }, prewarmOnIdle: false });
    const settle = () => new Promise((done) => setTimeout(done, 0));
    return {
      ...dom,
      settle,
      name,
      y: () => y,
      scrollBy: (to: number) => {
        y = to;
        window.dispatchEvent(new Event('scroll'));
      },
      go: async (href: string) => {
        await activeNav!.navigate(href);
        await settle();
      },
      /** A back or forward step. The browser moves the scroll, here to `restored`, before the page hears of it. */
      step: async (by: -1 | 1, restored = 33) => {
        const arrived = new Promise<void>((done) => {
          window.addEventListener('popstate', () => {
            window.dispatchEvent(new Event('scroll'));
            done();
          }, { once: true });
        });
        y = restored;
        window.history.go(by);
        await arrived;
        await settle();
      },
    };
  };

  it('brings each page back where it was left, though the browser moves the scroll before the page changes', async () => {
    const page = visits();
    page.scrollBy(700);
    page.workshopLink.click();
    await page.settle();
    // The Workshop moves between its own addresses without asking the router.
    window.history.pushState(null, '', '/workshop#area/rules');
    page.scrollBy(500);
    page.homeLink.click();
    await page.settle();
    page.scrollBy(120);

    await page.step(-1, 500);
    expect(page.y()).toBe(500);
    page.scrollBy(300);
    await page.step(1, 120);
    expect(page.y()).toBe(120);
    await page.step(-1, 120);
    expect(page.y()).toBe(300);
  });

  it('keeps the places of two visits apart, though both have the same address', async () => {
    const page = visits();
    page.name('architecture');
    page.scrollBy(700);
    await page.go('/workshop');
    // The brand link: a new visit, which the stage names like the first one.
    await page.go('/');
    expect(window.location.search).toBe('?watch=architecture');
    expect(page.y()).toBe(0);
    await page.step(-1);
    await page.step(1);
    expect(page.y()).toBe(0);
    await page.step(-1);
    await page.step(-1);
    expect(page.y()).toBe(700);
  });

  it('finds the place left under the address it was left at, though Home renames it on arriving', async () => {
    const page = visits();
    page.scrollBy(700);
    await page.go('/workshop');
    await page.go('/?watch=architecture');
    await page.step(-1);
    await page.step(-1);
    expect(window.location.search).toBe('?watch=architecture');
    expect(page.y()).toBe(700);
  });

  it('does the same going forward to a home entry the stage renames', async () => {
    const page = visits();
    page.scrollBy(50);
    await page.go('/workshop');
    await page.go('/');
    page.scrollBy(700);
    await page.step(-1);
    await page.step(-1);
    // The Technical walkthrough is chosen on the first visit: the later one still says just `/`.
    page.name('architecture');
    await page.step(1);
    await page.step(1);
    expect(window.location.search).toBe('?watch=architecture');
    expect(page.y()).toBe(700);
  });

  it('gives up a page still loading when Back or Forward is used meanwhile', async () => {
    const { shell, workshopLink } = mountShell('home');
    vi.spyOn(window, 'scrollTo').mockImplementation(() => {});
    const home = makeController('home', document.querySelector('main')!).controller;
    let arrive!: (controller: RouteController) => void;
    activeNav = installNavigation({
      initial: home,
      loaders: { home: async () => home, workshop: () => new Promise((done) => { arrive = done; }) },
      prewarmOnIdle: false,
    });
    workshopLink.click();
    window.history.replaceState(null, '', '/?watch=architecture');
    window.dispatchEvent(new PopStateEvent('popstate'));
    arrive(makeController('workshop').controller);
    await new Promise((done) => setTimeout(done, 0));
    expect(shell.querySelector('main')).toBe(home.main);
    expect(window.location.pathname).toBe('/');
  });

  it('does not send the browser to a page given up when its load then fails', async () => {
    const { workshopLink, homeLink } = mountShell('home');
    const assign = vi.fn();
    // The window as it is, with a location whose full navigations are only recorded.
    const location = new Proxy({} as Location, {
      get: (_, key) => (key === 'assign' ? assign : Reflect.get(window.location, key)),
    });
    const win = new Proxy(window, {
      get: (target, key) => {
        if (key === 'location') return location;
        const value = Reflect.get(target, key);
        return typeof value === 'function' ? value.bind(target) : value;
      },
      set: (target, key, value) => Reflect.set(target, key, value),
    });
    const home = makeController('home', document.querySelector('main')!).controller;
    let fail!: (error: Error) => void;
    activeNav = installNavigation({
      initial: home,
      loaders: { home: async () => home, workshop: () => new Promise((_, reject) => { fail = reject; }) },
      prewarmOnIdle: false,
      win,
    });
    workshopLink.click();
    homeLink.click();
    await new Promise((done) => setTimeout(done, 0));
    fail(new Error('the chunk is gone'));
    await new Promise((done) => setTimeout(done, 0));
    expect(assign).not.toHaveBeenCalled();
    // The page asked for last still gets the full navigation when its load fails.
    workshopLink.click();
    fail(new Error('the chunk is gone'));
    await new Promise((done) => setTimeout(done, 0));
    expect(assign).toHaveBeenCalledTimes(1);
  });

  it('knows the Workshop in any case, as the site serves it', async () => {
    expect(routeForPath('/Workshop')).toBe('workshop');
    expect(routeForPath('/WORKSHOP/')).toBe('workshop');
    // Files are served by their exact name.
    expect(routeForPath('/INDEX.HTML')).toBeNull();

    const dom = mountShell('workshop');
    window.history.replaceState(null, '', '/Workshop');
    const workshop = makeController('workshop', dom.main);
    const home = makeController('home');
    vi.spyOn(window, 'scrollTo').mockImplementation(() => {});
    activeNav = installNavigation({
      initial: workshop.controller,
      loaders: { home: async () => home.controller, workshop: async () => workshop.controller },
      prewarmOnIdle: false,
    });
    await activeNav.navigate('/');
    expect(activeNav.current()).toBe('home');
    window.history.back();
    await vi.waitFor(() => expect(window.location.pathname).toBe('/Workshop'));
    await vi.waitFor(() => expect(activeNav?.current()).toBe('workshop'));
  });

  it('tells Home the address of a back step between two of its own entries', async () => {
    const dom = mountShell('home');
    window.history.replaceState(null, '', '/?watch=architecture');
    const home = makeController('home', dom.main);
    const workshop = makeController('workshop');
    activeNav = installNavigation({
      initial: home.controller,
      loaders: { home: async () => home.controller, workshop: async () => workshop.controller },
      prewarmOnIdle: false,
    });
    window.history.pushState(null, '', '/');
    window.history.back();
    await vi.waitFor(() => expect(home.lastUrl()?.search).toBe('?watch=architecture'));
    // The page never left the document.
    expect(home.events).toEqual(['activate:home']);
  });

  it('goes to the top of Home from its own brand link, and adds no step to come back from', async () => {
    const page = mountShell('home');
    window.history.replaceState(null, '', '/?watch=architecture');
    const home = makeController('home', page.main);
    // Home writes the walkthrough on its stage into a plain address, as it does when it is shown again.
    const activate = home.controller.activate;
    home.controller.activate = (url, ...rest) => {
      activate.call(home.controller, url, ...rest);
      if (!url.search) window.history.replaceState(window.history.state, '', '/?watch=architecture');
    };
    activeNav = installNavigation({
      initial: home.controller,
      loaders: { home: async () => home.controller, workshop: async () => makeController('workshop').controller },
      prewarmOnIdle: false,
    });
    const steps = window.history.length;
    for (let press = 0; press < 3; press += 1) {
      page.homeLink.click();
      await vi.waitFor(() => expect(home.events).toHaveLength(press + 1));
    }
    expect(window.history.length).toBe(steps);
    expect(window.location.search).toBe('?watch=architecture');
  });

  it('loads the document again when the page a back step leads to cannot be loaded', async () => {
    const page = mountShell('home');
    window.history.replaceState(null, '', '/workshop#built');
    window.history.pushState(null, '', '/');
    const asked: string[] = [];
    // jsdom lets nobody replace the real ones, so the router is given a window that passes on everything else.
    const location = new Proxy({} as Location, {
      get: (_none, key) => (key === 'assign' || key === 'reload'
        ? (href?: string) => { asked.push(`${key}${href ? ` ${href}` : ''} at ${window.location.pathname}${window.location.hash}`); }
        : Reflect.get(window.location, key)),
    });
    const win = new Proxy({} as Window, {
      get: (_none, key) => {
        if (key === 'location') return location;
        const value = Reflect.get(window, key);
        return typeof value === 'function' ? value.bind(window) : value;
      },
    });
    const home = makeController('home', page.main);
    activeNav = installNavigation({
      initial: home.controller,
      loaders: { home: async () => home.controller, workshop: async () => { throw new Error('chunk gone'); } },
      prewarmOnIdle: false,
      win,
    });
    window.history.back();
    // The address is already the Workshop's: assigning it again would only move inside the document.
    await vi.waitFor(() => expect(asked).toEqual(['reload at /workshop#built']));

    // A click has not changed the address yet: the browser goes there.
    window.history.replaceState(null, '', '/');
    asked.length = 0;
    await activeNav.navigate('/workshop#built');
    expect(asked).toEqual([`assign ${window.location.origin}/workshop#built at /`]);
  });

  it('drops a page whose view transition had not drawn it yet when Forward, Back or a link asks for another', async () => {
    window.history.replaceState(null, '', '/');
    const dom = mountShell('home');
    vi.spyOn(window, 'scrollTo').mockImplementation(() => {});
    const home = makeController('home', dom.main).controller;
    const workshop = makeController('workshop').controller;
    // A browser asks for the new page a frame or more later, also when the transition was skipped meanwhile.
    const asked: Array<() => void> = [];
    Object.defineProperty(document, 'startViewTransition', {
      configurable: true,
      value: (update: () => void) => {
        asked.push(update);
        return { finished: new Promise(() => {}), skipTransition: () => {} };
      },
    });
    const draw = () => { for (const update of asked.splice(0)) update(); };
    const step = async (by: -1 | 1) => {
      const arrived = new Promise((done) => { window.addEventListener('popstate', done, { once: true }); });
      window.history.go(by);
      await arrived;
      await new Promise((done) => setTimeout(done, 0));
    };
    try {
      activeNav = installNavigation({
        initial: home,
        loaders: { home: async () => home, workshop: async () => workshop },
        prewarmOnIdle: false,
      });
      const shown = () => [window.location.pathname, document.querySelector('main')?.dataset.page, activeNav!.current()];
      await activeNav.navigate('/workshop');
      draw();
      expect(shown()).toEqual(['/workshop', 'workshop', 'workshop']);

      // Back, and Forward before Home was drawn.
      await step(-1);
      await step(1);
      draw();
      expect(shown()).toEqual(['/workshop', 'workshop', 'workshop']);

      // The brand link, then the Workshop's before Home was drawn.
      await activeNav.navigate('/');
      await activeNav.navigate('/workshop');
      draw();
      expect(shown()).toEqual(['/workshop', 'workshop', 'workshop']);
      expect(document.documentElement.classList.contains('is-navigating')).toBe(false);
    } finally {
      Reflect.deleteProperty(document, 'startViewTransition');
    }
  });

  it('over random walks, ends on the page its address names, at the walkthrough it names', async () => {
    // A small generator with a seed, so that a walk that fails can be taken again.
    const random = (seed: number) => () => {
      seed = (seed + 0x6d2b79f5) | 0;
      let v = Math.imul(seed ^ (seed >>> 15), 1 | seed);
      v = (v + Math.imul(v ^ (v >>> 7), 61 | v)) ^ v;
      return ((v ^ (v >>> 14)) >>> 0) / 4294967296;
    };
    const tick = () => new Promise((done) => setTimeout(done, 0));
    const asked: Array<() => void> = [];
    Object.defineProperty(document, 'startViewTransition', {
      configurable: true,
      value: (update: () => void) => {
        asked.push(update);
        return { finished: Promise.resolve(), skipTransition: () => {} };
      },
    });
    vi.spyOn(window, 'scrollTo').mockImplementation(() => {});
    try {
      for (let walk = 0; walk < 25; walk += 1) {
        const next = random(walk);
        window.history.pushState(null, '', '/');
        const dom = mountShell('home');
        const home = makeController('home', dom.main).controller;
        const workshop = makeController('workshop').controller;
        const stage = { film: 'overview' };
        home.activate = (url) => { stage.film = url.searchParams.get('watch') ?? stage.film; };
        // The other page's code comes when the walk says so.
        let arrive!: () => void;
        const code = new Promise<void>((done) => { arrive = done; });
        activeNav = installNavigation({
          initial: home,
          loaders: { home: async () => home, workshop: () => code.then(() => workshop) },
          prewarmOnIdle: false,
        });
        const taken: string[] = [];
        const does: Record<string, () => unknown> = {
          home: () => void activeNav!.navigate('/?watch=overview'),
          technical: () => void activeNav!.navigate('/?watch=architecture'),
          workshop: () => void activeNav!.navigate('/workshop'),
          built: () => void activeNav!.navigate('/workshop#built'),
          back: () => window.history.back(),
          forward: () => window.history.forward(),
          arrive: () => arrive(),
          draw: () => asked.shift()?.(),
          wait: tick,
        };
        const names = Object.keys(does);
        for (let step = 0; step < 24; step += 1) {
          const name = names[Math.floor(next() * names.length)];
          taken.push(name);
          await does[name]();
        }
        arrive();
        for (let rest = 0; rest < 8; rest += 1) {
          await tick();
          for (const update of asked.splice(0)) update();
        }
        const { pathname, search } = window.location;
        const said = `walk ${walk}: ${taken.join(' ')}`;
        expect(document.querySelectorAll('main'), said).toHaveLength(1);
        expect(document.querySelector('main')!.dataset.page, said).toBe(routeForPath(pathname));
        expect(activeNav.current(), said).toBe(routeForPath(pathname));
        const film = new URLSearchParams(search).get('watch');
        if (pathname === '/' && film) expect(stage.film, said).toBe(film);
        activeNav.destroy();
        activeNav = null;
      }
    } finally {
      Reflect.deleteProperty(document, 'startViewTransition');
    }
  });

  it('drops stale in-flight navigations when a newer click arrives before the first resolves', async () => {
    const dom = mountShell('home');
    const home = makeController('home', dom.main);
    const workshop = makeController('workshop');
    let resolveWs!: (c: RouteController) => void;
    const loadWorkshop = vi.fn(
      () =>
        new Promise<RouteController>((resolve) => {
          resolveWs = resolve;
        }),
    );

    activeNav = installNavigation({
      initial: home.controller,
      loaders: { home: async () => home.controller, workshop: loadWorkshop },
      prewarmOnIdle: false,
    });

    const first = activeNav.navigate('/workshop');
    const second = activeNav.navigate('/');
    await second;
    resolveWs(workshop.controller);
    await first;

    expect(activeNav.current()).toBe('home');
    expect(workshop.events).toEqual([]);
  });
});
