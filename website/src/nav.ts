// Persistent client-side shell router between Home (/) and Workshop (/workshop).
// Keeps the document, fonts, sticky header, theme and shared WebGL2 optical chamber alive across
// route switches while leaving both HTML entry points statically prerendered for direct visits.
import { syncChrome } from './chrome';

export type SitePage = 'home' | 'workshop';

export interface RouteMetadata {
  title: string;
  description: string;
  canonical: string;
}

export interface RouteController {
  readonly page: SitePage;
  readonly meta: RouteMetadata;
  /** The route's `<main>` element, kept alive in memory when parked off-DOM. */
  readonly main: HTMLElement;
  /** Activates the route synchronously after `main` is attached into `.page-shell`. */
  activate(url: URL): void;
  /** Suspends animations, audio and shared GPU leases right before `main` is detached. */
  suspend(): void;
}

export type RouteLoader = () => Promise<RouteController>;

export interface NavigationOptions {
  initial: RouteController;
  loaders: Record<SitePage, RouteLoader>;
  doc?: Document;
  win?: Window;
  /** Disables idle prewarm timers (useful in unit tests). */
  prewarmOnIdle?: boolean;
}

type ViewTransitionLike = {
  ready?: Promise<unknown>;
  updateCallbackDone?: Promise<unknown>;
  finished: Promise<unknown>;
  skipTransition?: () => void;
};

type ViewTransitionDocument = Document & {
  startViewTransition?: (update: () => void) => ViewTransitionLike;
};

type NetworkInfo = { saveData?: boolean };

export function routeForPath(pathname: string): SitePage | null {
  if (pathname === '/' || pathname === '/index.html') return 'home';
  // The site's route to the Workshop takes any case (scripts/prepare-vercel.mjs); a file only its own name.
  if (/^\/workshop\/?$/i.test(pathname) || pathname === '/workshop/index.html') return 'workshop';
  return null;
}

/** Merges any `<symbol id="...">` definitions from `svgMarkup` that are missing from the current document. */
export function ensureSymbols(doc: Document, svgMarkup: string): void {
  const host = doc.querySelector<SVGElement>('svg.symbols defs');
  if (!host) return;
  const parsed = new DOMParser().parseFromString(svgMarkup, 'image/svg+xml');
  for (const symbol of parsed.querySelectorAll('symbol[id]')) {
    const id = symbol.getAttribute('id');
    if (!id || doc.getElementById(id)) continue;
    host.appendChild(doc.importNode(symbol, true));
  }
}

function closeThemeMenu(doc: Document): void {
  const menu = doc.getElementById('theme-menu');
  const trigger = doc.querySelector<HTMLElement>('[data-theme-trigger]');
  if (menu && !menu.hidden) {
    menu.hidden = true;
    trigger?.setAttribute('aria-expanded', 'false');
  }
}

function syncHeadMeta(doc: Document, meta: RouteMetadata): void {
  doc.title = meta.title;
  doc.querySelector('meta[name="description"]')?.setAttribute('content', meta.description);
  doc.querySelector('meta[property="og:title"]')?.setAttribute('content', meta.title);
  doc.querySelector('meta[property="og:description"]')?.setAttribute('content', meta.description);
  doc.querySelector('meta[property="og:url"]')?.setAttribute('content', meta.canonical);
  doc.querySelector('link[rel="canonical"]')?.setAttribute('href', meta.canonical);
}

function syncShellChrome(doc: Document, page: SitePage): void {
  const shell = doc.querySelector<HTMLElement>('.page-shell');
  if (shell) {
    shell.classList.toggle('home-shell', page === 'home');
    shell.classList.toggle('workshop-shell', page === 'workshop');
  }
  const workshopNav = doc.querySelector<HTMLAnchorElement>('.site-header nav a[href="/workshop"]');
  if (workshopNav) {
    if (page === 'workshop') workshopNav.setAttribute('aria-current', 'page');
    else workshopNav.removeAttribute('aria-current');
  }
  const githubNav = doc.querySelector<HTMLAnchorElement>('.site-header nav a[href*="github.com"]');
  if (githubNav) {
    githubNav.classList.toggle('source-nav', page === 'workshop');
  }
  // Ensure `.has-js` is active even when entering from /workshop (which only sets it in index.html).
  doc.documentElement.classList.add('has-js');
  if (page === 'home') doc.documentElement.classList.remove('ws-hold');

}

function canUseViewTransition(doc: Document, win: Window): boolean {
  if (typeof (doc as ViewTransitionDocument).startViewTransition !== 'function') return false;
  if (win.matchMedia?.('(prefers-reduced-motion: reduce)').matches) return false;
  return true;
}

function instantScroll(win: Window, top: number): void {
  try {
    win.scrollTo({ top, left: 0, behavior: 'instant' as ScrollBehavior });
  } catch {
    win.scrollTo(0, top);
  }
}

export interface NavigationHandle {
  navigate(href: string, opts?: { replace?: boolean }): Promise<void>;
  prewarm(page: SitePage): void;
  current(): SitePage;
  destroy(): void;
}

const INSTALLED = Symbol('ravine-nav');

export function installNavigation({
  initial,
  loaders,
  doc = document,
  win = window,
  prewarmOnIdle = true,
}: NavigationOptions): NavigationHandle {
  const guardedWin = win as Window & { [INSTALLED]?: NavigationHandle };
  if (guardedWin[INSTALLED]) return guardedWin[INSTALLED]!;

  const controllers = new Map<SitePage, RouteController>([[initial.page, initial]]);
  const inflight = new Map<SitePage, Promise<RouteController>>();
  // By visit, which is a history entry and not an address: two visits to Home are two places.
  const savedScroll = new Map<string, number>();

  let current = initial;
  let navSeq = 0;
  let activeTransition: ViewTransitionLike | null = null;
  let idleHandle: number | null = null;
  let idleViaTimeout = false;

  const historyKey = () => `${win.location.pathname}${win.location.search}${win.location.hash}`;
  /** The name of the current history entry, which carries it in its own state. */
  const visit = (): string => {
    const state = win.history.state as { ravineVisit?: string } | null;
    if (state?.ravineVisit) return state.ravineVisit;
    const name = Math.random().toString(36).slice(2);
    win.history.replaceState({ ...state, ravineVisit: name }, '');
    return name;
  };
  // Where the shown page is. A back or forward step changes the address and the entry, and the scroll with them,
  // before the page: what is read then belongs to the page on its way, not to this one.
  const remember = () => {
    if (routeForPath(win.location.pathname) === current.page) savedScroll.set(visit(), win.scrollY);
  };

  const loadRoute = (page: SitePage): Promise<RouteController> => {
    const ready = controllers.get(page);
    if (ready) return Promise.resolve(ready);
    const pending = inflight.get(page);
    if (pending) return pending;
    const promise = loaders[page]()
      .then((controller) => {
        controllers.set(page, controller);
        inflight.delete(page);
        return controller;
      })
      .catch((error) => {
        inflight.delete(page);
        throw error;
      });
    inflight.set(page, promise);
    return promise;
  };

  const prewarm = (page: SitePage) => {
    if (controllers.has(page) || inflight.has(page)) return;
    void loadRoute(page).catch(() => {});
  };

  const commitSwap = (
    next: RouteController,
    targetUrl: URL,
    mode: 'push' | 'replace' | 'pop',
  ) => {
    const shell = doc.querySelector<HTMLElement>('.page-shell');
    const footer = shell?.querySelector<HTMLElement>(':scope > .site-footer') ?? null;
    if (!shell) return;

    closeThemeMenu(doc);
    // After a back or forward step, the place left was recorded as it was scrolled to.
    if (mode !== 'pop') remember();

    const nextHref = `${targetUrl.pathname}${targetUrl.search}${targetUrl.hash}`;
    if (mode !== 'pop') {
      const curHref = historyKey();
      // The brand link pressed on Home goes to the top of the page shown: it is no step to come back from.
      const toTop = next === current && next.page === 'home' && nextHref === '/';
      if (nextHref !== curHref) {
        if (mode === 'replace' || toTop) win.history.replaceState(win.history.state, '', nextHref);
        else win.history.pushState(null, '', nextHref);
      }
    }

    const switchingPage = next !== current;
    if (switchingPage) {
      current.suspend();
      if (current.main.parentNode === shell) {
        shell.replaceChild(next.main, current.main);
      } else if (footer) {
        shell.insertBefore(next.main, footer);
      } else {
        shell.appendChild(next.main);
      }
      current = next;
    }

    syncShellChrome(doc, next.page);
    syncHeadMeta(doc, next.meta);
    // Looked up before the route is activated, so that nothing it does to the entry arrived at can hide the place.
    const left = mode === 'pop' ? savedScroll.get(visit()) : undefined;
    next.activate(targetUrl);

    if (mode === 'pop') {
      instantScroll(win, left ?? 0);
    } else if (next.page === 'home' && targetUrl.hash.length > 1) {
      const anchor = doc.getElementById(targetUrl.hash.slice(1));
      if (anchor) anchor.scrollIntoView({ behavior: 'auto', block: 'start' });
      else instantScroll(win, 0);
    } else {
      instantScroll(win, 0);
    }
    remember();

    syncChrome(doc);
  };

  /** Ends the transition under way: what the reader asks for now is shown at once. */
  const endTransition = () => {
    if (!activeTransition) return;
    try { activeTransition.skipTransition?.(); } catch { /* Optional in older implementations. */ }
    activeTransition = null;
    doc.documentElement.classList.remove('is-navigating');
  };

  const navigateTo = async (targetUrl: URL, mode: 'push' | 'replace' | 'pop'): Promise<void> => {
    const targetPage = routeForPath(targetUrl.pathname);
    if (!targetPage) {
      if (mode !== 'pop') win.location.assign(targetUrl.href);
      return;
    }

    const seq = ++navSeq;
    let next: RouteController;
    try {
      next = await loadRoute(targetPage);
    } catch {
      if (seq !== navSeq) return;
      // Stale deployment chunk or transient load failure: fall back to a real browser navigation. A back or forward
      // step has already changed the address, and assigning it again would only move to its fragment.
      if (mode === 'pop') win.location.reload();
      else win.location.assign(targetUrl.href);
      return;
    }
    if (seq !== navSeq) return;
    endTransition();

    const switchingPage = next !== current;
    if (!switchingPage) {
      const sameHref = `${targetUrl.pathname}${targetUrl.search}${targetUrl.hash}` === historyKey();
      if (sameHref && mode !== 'pop') {
        if (win.scrollY > 4) win.scrollTo({ top: 0, behavior: win.matchMedia?.('(prefers-reduced-motion: reduce)').matches ? ('instant' as ScrollBehavior) : 'smooth' });
        return;
      }
      commitSwap(next, targetUrl, mode);
      return;
    }

    if (canUseViewTransition(doc, win)) {
      doc.documentElement.classList.add('is-navigating');
      try {
        const vt = (doc as ViewTransitionDocument).startViewTransition!(() => {
          // The browser asks a frame or more later, also for a transition skipped by then. A newer step has won.
          if (seq !== navSeq) return;
          commitSwap(next, targetUrl, mode);
        });
        activeTransition = vt;
        // Rapid clicks call skipTransition(), which rejects ready/finished with AbortError.
        vt.ready?.catch(() => {});
        vt.updateCallbackDone?.catch(() => {});
        void vt.finished
          .catch(() => {})
          .finally(() => {
            if (activeTransition === vt) {
              activeTransition = null;
              doc.documentElement.classList.remove('is-navigating');
            }
          });
        return;
      } catch {
        doc.documentElement.classList.remove('is-navigating');
      }
    }

    commitSwap(next, targetUrl, mode);
  };

  const linkTarget = (target: EventTarget | null): { anchor: HTMLAnchorElement; url: URL; page: SitePage } | null => {
    const el = target instanceof Element ? target : null;
    const anchor = el?.closest<HTMLAnchorElement>('a[href]');
    if (!anchor) return null;
    if (anchor.target && anchor.target !== '_self') return null;
    if (anchor.hasAttribute('download')) return null;
    const rawHref = anchor.getAttribute('href');
    if (!rawHref || rawHref.startsWith('#') || rawHref.startsWith('mailto:') || rawHref.startsWith('tel:')) return null;
    let url: URL;
    try {
      url = new URL(anchor.href, win.location.href);
    } catch {
      return null;
    }
    if (url.origin !== win.location.origin) return null;
    const page = routeForPath(url.pathname);
    if (!page) return null;
    return { anchor, url, page };
  };

  const onClick = (event: MouseEvent) => {
    if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
      return;
    }
    const hit = linkTarget(event.target);
    if (!hit) return;
    // Allow plain same-page hash jumps (e.g. #model on Home) to scroll natively.
    if (hit.page === current.page && hit.url.pathname === win.location.pathname && hit.url.search === win.location.search && hit.url.hash) {
      return;
    }
    event.preventDefault();
    void navigateTo(hit.url, 'push');
  };

  const onPrewarmEvent = (event: Event) => {
    const hit = linkTarget(event.target);
    if (!hit || hit.page === current.page) return;
    prewarm(hit.page);
  };

  const onPopState = () => {
    const url = new URL(win.location.href);
    const targetPage = routeForPath(url.pathname);
    // Whatever was still loading is no longer what the reader wants.
    navSeq++;
    endTransition();
    if (targetPage === current.page) {
      remember();
      // Another entry of Home may name another walkthrough. The Workshop follows its addresses by itself.
      if (targetPage === 'home') current.activate(url);
      return;
    }
    if (!targetPage) return;
    void navigateTo(url, 'pop');
  };

  doc.addEventListener('click', onClick);
  doc.addEventListener('pointerover', onPrewarmEvent, { passive: true });
  doc.addEventListener('focusin', onPrewarmEvent, { passive: true });
  win.addEventListener('popstate', onPopState);
  win.addEventListener('scroll', remember, { passive: true });
  remember();

  if (prewarmOnIdle) {
    const other: SitePage = initial.page === 'home' ? 'workshop' : 'home';
    const saveData = Boolean((win.navigator as Navigator & { connection?: NetworkInfo }).connection?.saveData);
    if (!saveData) {
      const ric = (win as Window & { requestIdleCallback?: (cb: () => void, opts?: { timeout: number }) => number }).requestIdleCallback;
      if (typeof ric === 'function') {
        idleHandle = ric(() => {
          idleHandle = null;
          prewarm(other);
        }, { timeout: 1400 });
      } else {
        idleViaTimeout = true;
        idleHandle = win.setTimeout(() => {
          idleHandle = null;
          prewarm(other);
        }, 1000);
      }
    }
  }

  const handle: NavigationHandle = {
    navigate(href, opts) {
      return navigateTo(new URL(href, win.location.href), opts?.replace ? 'replace' : 'push');
    },
    prewarm,
    current: () => current.page,
    destroy() {
      doc.removeEventListener('click', onClick);
      doc.removeEventListener('pointerover', onPrewarmEvent);
      doc.removeEventListener('focusin', onPrewarmEvent);
      win.removeEventListener('popstate', onPopState);
      win.removeEventListener('scroll', remember);
      if (idleHandle !== null) {
        if (idleViaTimeout) win.clearTimeout(idleHandle);
        else (win as Window & { cancelIdleCallback?: (id: number) => void }).cancelIdleCallback?.(idleHandle);
        idleHandle = null;
      }
      if (guardedWin[INSTALLED] === handle) delete guardedWin[INSTALLED];
    },
  };

  guardedWin[INSTALLED] = handle;
  return handle;
}
