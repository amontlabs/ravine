// Ravine Workshop: one concise public view of Ravine's features and progress, drawn from the plan built into
// the page. Proposals, their discussion and their votes are links to GitHub.
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { PLAN_URL, PROPOSE_URL } from './links';
import { buildPlan } from './plan';
import type { BuildData, Notes } from './plan';
import { ProductView } from './ProductView';
import { defaultRoute, parseRoute, toHash } from './routes';
import type { FeatureLens, RouteState } from './routes';
import { useNotes } from './useNotes';

export interface AppProps {
  data: BuildData;
  /** Lazy-loaded notes chunk (`virtual:workshop-notes`). */
  loadNotes?: () => Promise<Notes>;
  /** False while the Workshop route is parked off-DOM during client navigation. */
  active?: boolean;
  /** Monotonic counter bumped by the shell router when re-activating Workshop at a URL. */
  navTick?: number;
}

const useIsoLayoutEffect = typeof window !== 'undefined' ? useLayoutEffect : useEffect;

/** Whether a history entry was visited before: the router names each one it has shown (nav.ts). */
function visitedBefore(state: unknown): boolean {
  return Boolean((state as { ravineVisit?: unknown } | null)?.ravineVisit);
}

const noNotes = () => Promise.resolve({});

function scrollBehavior(): ScrollBehavior {
  if (typeof window !== 'undefined' && window.matchMedia?.('(prefers-reduced-motion: reduce)')?.matches) {
    return 'instant' as ScrollBehavior;
  }
  return 'smooth';
}

export function App({ data, loadNotes = noNotes, active = true, navTick = 0 }: AppProps) {
  const plan = useMemo(() => buildPlan(data), [data]);

  const [route, setRoute] = useState<RouteState>(() => {
    if (typeof window === 'undefined') return defaultRoute();
    return parseRoute(window.location.hash, plan);
  });

  const [openRows, setOpenRows] = useState<ReadonlySet<string>>(() =>
    route.openKey ? new Set([route.openKey]) : new Set(),
  );
  const [featSearch, setFeatSearch] = useState('');

  const notes = useNotes(loadNotes);
  const routeRef = useRef(route);
  routeRef.current = route;

  const updateRoute = useCallback((next: RouteState, push = false) => {
    setRoute(next);
    if (typeof window === 'undefined') return;
    const hash = toHash(next);
    const target = `${window.location.pathname}${window.location.search}${hash}`;
    const current = `${window.location.pathname}${window.location.search}${window.location.hash}`;
    if (target === current) return;
    if (push) window.history.pushState(null, '', target);
    else window.history.replaceState(null, '', target);
  }, []);

  // Scroll deep-linked rows (#area/<id>/<feature>) or the proposals links (#proposed) into view once per navigation.
  const lastScrolledKeyRef = useRef<string | null>(null);
  const lastScrolledTargetRef = useRef<string | null>(null);

  // Takes the page's address as the route, opening the row it names. A page come `back` to stays where the browser or
  // the router puts it, the place it was left at; any other goes to what the address names.
  const readAddress = useCallback((back: boolean) => {
    const parsed = parseRoute(window.location.hash, plan);
    // A search typed since would stand over the view this address names.
    const shown = routeRef.current;
    if (parsed.area !== shown.area || parsed.lens !== shown.lens || parsed.openKey !== shown.openKey) setFeatSearch('');
    if (back) {
      lastScrolledKeyRef.current = parsed.openKey;
      lastScrolledTargetRef.current = parsed.scrollTo;
    } else if (parsed.scrollTo !== shown.scrollTo) {
      lastScrolledTargetRef.current = null;
    }
    routeRef.current = parsed;
    setRoute(parsed);
    const key = parsed.openKey;
    if (key) setOpenRows((cur) => (cur.has(key) ? cur : new Set(cur).add(key)));
  }, [plan]);

  // Re-sync route state synchronously when returning to Workshop via client navigation.
  const prevNavTickRef = useRef(navTick);
  useIsoLayoutEffect(() => {
    if (!active) return;
    if (navTick === prevNavTickRef.current) return;
    prevNavTickRef.current = navTick;
    if (typeof window !== 'undefined') readAddress(visitedBefore(window.history.state));
  }, [active, navTick, readAddress]);

  // Keep route synchronized with browser Back/Forward and hash changes while active.
  useEffect(() => {
    if (!active) return;
    const sync = (back: boolean) => {
      if (window.location.pathname === '/' && document.querySelector('.page-shell')) return;
      readAddress(back);
    };
    // The event holds the entry's state as it was on arriving, before the router names a new one.
    const onPopState = (event: PopStateEvent) => sync(visitedBefore(event.state));
    // Follows the popstate of the same step, whose address has been taken by then.
    const onHashChange = () => sync(false);
    window.addEventListener('hashchange', onHashChange);
    window.addEventListener('popstate', onPopState);
    return () => {
      window.removeEventListener('hashchange', onHashChange);
      window.removeEventListener('popstate', onPopState);
    };
  }, [active, readAddress]);

  // "Skip to content" moves the keyboard to the page without following its own `#main`, which reads here as the
  // address of the whole plan.
  useEffect(() => {
    if (!active) return;
    const skip = (event: MouseEvent) => {
      if (!(event.target instanceof Element) || !event.target.closest('.skip-link')) return;
      const main = document.getElementById('main');
      if (!main) return;
      event.preventDefault();
      main.tabIndex = -1;
      main.focus({ preventScroll: true });
      // What the link would have scrolled to on its own, clear of the header (`scroll-padding-top`).
      main.scrollIntoView?.({ block: 'start' });
    };
    document.addEventListener('click', skip);
    return () => document.removeEventListener('click', skip);
  }, [active]);

  useEffect(() => {
    if (!active || typeof document === 'undefined') return;
    if (route.openKey) {
      if (lastScrolledKeyRef.current === route.openKey) return;
      const key = route.openKey;
      const id = requestAnimationFrame(() => {
        const el = document.getElementById(key);
        if (el) {
          lastScrolledKeyRef.current = key;
          el.scrollIntoView?.({ behavior: 'auto', block: 'center' });
        }
      });
      return () => cancelAnimationFrame(id);
    }
    lastScrolledKeyRef.current = null;
    if (route.scrollTo) {
      const targetKey = route.scrollTo;
      if (lastScrolledTargetRef.current === targetKey) return;
      const id = requestAnimationFrame(() => {
        lastScrolledTargetRef.current = targetKey;
        document.getElementById('ws-proposals')?.scrollIntoView?.({ behavior: scrollBehavior(), block: 'start' });
      });
      return () => cancelAnimationFrame(id);
    }
    lastScrolledTargetRef.current = null;
  }, [active, route.openKey, route.scrollTo, route.area]);

  const selectArea = (areaId: string | null) => {
    // Preserve status lens (All / Built / Planned) orthogonally across area transitions.
    const nextLens = route.lens === 'proposed' ? 'all' : route.lens;
    updateRoute({ area: areaId, lens: nextLens, scrollTo: null, openKey: null }, true);
  };

  const openLens = (lens: FeatureLens) => {
    updateRoute({ ...route, lens, scrollTo: lens === 'proposed' ? 'proposals' : null, openKey: null }, true);
  };

  const toggleRow = (key: string) => {
    setOpenRows((cur) => {
      const next = new Set(cur);
      if (next.has(key)) next.delete(key);
      else next.add(key);
      return next;
    });
  };

  return (
    <div className="ws">
      {/* Single calm Workshop bar: title, concise status counts, walkthrough link, and + Propose */}
      <header className="ws-head">
        <div className="ws-head-left">
          <h1 className="ws-h1">Workshop</h1>
          <p className="ws-telemetry">
            <span><strong>{plan.builtFeatures.length}</strong><span className="ws-wide"> of </span><span className="ws-mob-only">/</span>{plan.activeFeatures.length} built</span>
          </p>
        </div>
        <div className="ws-head-actions">
          <a className="ws-overview-link" href="/?watch=overview">
            <svg className="ws-play-icon" viewBox="0 0 12 12" aria-hidden="true">
              <path d="M3 2.2 10 6 3 9.8Z" fill="currentColor" />
            </svg>
            <span>Overview</span>
            <span className="ws-overview-dur">2:40</span>
          </a>
          <a
            className="ws-btn-soft ws-propose-trigger"
            href={PROPOSE_URL}
            target="_blank"
            rel="noopener noreferrer"
            aria-label="Propose a feature on GitHub"
          >
            + Propose<svg className="out" aria-hidden="true"><use href="#out" /></svg>
          </a>
        </div>
      </header>

      <div className="ws-body">
        <ProductView
          plan={plan}
          areaId={route.area}
          lens={route.lens}
          search={featSearch}
          openRows={openRows}
          active={active}
          onSelectArea={selectArea}
          onLens={openLens}
          onSearch={setFeatSearch}
          onToggleRow={toggleRow}
          notes={notes}
        />
      </div>

      {/* Footer-register walkthroughs and full plan/decisions link directly above site-footer */}
      <div className="ws-bottom">
        <div className="ws-video-links">
          <span className="ws-video-label">Walkthroughs:</span>
          <a href="/?watch=overview">Product overview (2:40)</a>
          <span className="ws-video-sep" aria-hidden="true">·</span>
          <a href="/?watch=architecture">Technical overview (4:19)</a>
        </div>
        <a className="ws-ext-link" href={PLAN_URL} target="_blank" rel="noopener noreferrer">
          Full plan, properties &amp; decisions on GitHub<svg className="out" aria-hidden="true"><use href="#out" /></svg>
        </a>
      </div>
    </div>
  );
}
