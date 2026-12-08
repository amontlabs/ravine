// Ravine Workshop: one concise public view of Ravine's features, progress,
// and community feature proposals backed by GitHub issues.
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { repoAddress } from '../../../tools/workshop/model/index.js';
import { loginUrl } from './api';
import type { Me } from './api';
import { buildPlan } from './plan';
import type { BuildData, Notes } from './plan';
import { ProductView } from './ProductView';
import { ProposeSheet, REOPEN_PROPOSE_KEY } from './ProposeSheet';
import { defaultRoute, parseRoute, toHash } from './routes';
import type { FeatureLens, RouteState } from './routes';
import { useWorkshop } from './useWorkshop';

export interface AppProps {
  data: BuildData;
  /** Lazy-loaded notes chunk (`virtual:workshop-notes`). */
  loadNotes?: () => Promise<Notes>;
  /**
   * Element in the site header that holds sign-in / signed-in login;
   * `false` during build-time prerender (prerender.tsx renders Account into the header separately).
   */
  accountSlot?: Element | null | false;
  /** False while the Workshop route is parked off-DOM during client navigation. */
  active?: boolean;
  /** Monotonic counter bumped by the shell router when re-activating Workshop at a URL. */
  navTick?: number;
}

const useIsoLayoutEffect = typeof window !== 'undefined' ? useLayoutEffect : useEffect;

const ACCOUNT_WIDTH = 'ravine-workshop-account-width';
const noNotes = () => Promise.resolve({});

function scrollBehavior(): ScrollBehavior {
  if (typeof window !== 'undefined' && window.matchMedia?.('(prefers-reduced-motion: reduce)')?.matches) {
    return 'instant' as ScrollBehavior;
  }
  return 'smooth';
}

export function Account({
  me,
  signIn,
  onSignOut,
}: {
  me: Me | null | undefined;
  signIn: string;
  onSignOut?: () => void;
}) {
  if (me === undefined) return <span key="placeholder" className="ws-ph ws-ph-account" aria-hidden="true" />;
  if (me) {
    return (
      <span key="account" className="ws-account">
        <span className="ws-login" title={me.login}>{me.login}</span>
        <button type="button" className="ws-link" onClick={onSignOut}>Sign out</button>
      </span>
    );
  }
  return (
    <span key="signin" className="ws-signin-wrap">
      <a className="button small" href={signIn}>
        <span>Sign in<span className="ws-wide"> with GitHub</span></span>
      </a>
    </span>
  );
}

export function App({ data, loadNotes = noNotes, accountSlot, active = true, navTick = 0 }: AppProps) {
  const [route, setRoute] = useState<RouteState>(() => {
    const initialPlan = buildPlan(data, null);
    if (typeof window === 'undefined') return defaultRoute();
    return parseRoute(window.location.hash, initialPlan);
  });

  const [openRows, setOpenRows] = useState<ReadonlySet<string>>(() =>
    route.openKey ? new Set([route.openKey]) : new Set(),
  );
  const [proposeOpen, setProposeOpen] = useState(false);
  const [featSearch, setFeatSearch] = useState('');

  const workshop = useWorkshop(data, openRows, loadNotes);
  const { plan } = workshop;

  const returnHash = useMemo(() => toHash(route), [route]);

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

  // Reopen the Propose dialog when returning from GitHub sign-in; clear stale key if auth resolved signed-out.
  useEffect(() => {
    if (typeof window === 'undefined' || workshop.me === undefined) return;
    try {
      const saved = sessionStorage.getItem(REOPEN_PROPOSE_KEY);
      if (!saved) return;
      sessionStorage.removeItem(REOPEN_PROPOSE_KEY);
      if (workshop.me) setProposeOpen(true);
    } catch {
      // Storage is optional.
    }
  }, [workshop.me]);

  // Scroll deep-linked rows (#area/<id>/<feature>, #suggested/<n>) or sections (#checked, #proposed) into view once per navigation.
  const lastScrolledKeyRef = useRef<string | null>(null);
  const lastScrolledTargetRef = useRef<string | null>(null);
  const focusOpenKeyRef = useRef<string | null>(null);

  // Re-sync route state synchronously when returning to Workshop via client navigation.
  const prevNavTickRef = useRef(navTick);
  useIsoLayoutEffect(() => {
    if (!active) {
      setProposeOpen(false);
      return;
    }
    if (navTick === prevNavTickRef.current) return;
    prevNavTickRef.current = navTick;
    if (typeof window === 'undefined') return;
    const parsed = parseRoute(window.location.hash, plan);
    lastScrolledTargetRef.current = null;
    setRoute(parsed);
    if (parsed.openKey) {
      setOpenRows((cur) => (cur.has(parsed.openKey!) ? cur : new Set(cur).add(parsed.openKey!)));
    }
  }, [active, navTick, plan]);

  // Keep route synchronized with browser Back/Forward and hash changes while active.
  useEffect(() => {
    if (!active) return;
    const sync = () => {
      if (window.location.pathname === '/' && document.querySelector('.page-shell')) return;
      const parsed = parseRoute(window.location.hash, plan);
      lastScrolledTargetRef.current = null;
      setRoute(parsed);
      if (parsed.openKey) {
        setOpenRows((cur) => (cur.has(parsed.openKey!) ? cur : new Set(cur).add(parsed.openKey!)));
      }
    };
    window.addEventListener('hashchange', sync);
    window.addEventListener('popstate', sync);
    return () => {
      window.removeEventListener('hashchange', sync);
      window.removeEventListener('popstate', sync);
    };
  }, [active, plan]);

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
          if (focusOpenKeyRef.current === key) {
            focusOpenKeyRef.current = null;
            el.querySelector<HTMLElement>('.ws-row-btn')?.focus({ preventScroll: true });
          }
        }
      });
      return () => cancelAnimationFrame(id);
    }
    lastScrolledKeyRef.current = null;
    if (route.scrollTo) {
      const targetKey = route.scrollTo;
      if (lastScrolledTargetRef.current === targetKey) return;
      const target = route.scrollTo;
      const id = requestAnimationFrame(() => {
        lastScrolledTargetRef.current = targetKey;
        const behavior = scrollBehavior();
        if (target === 'proposals') {
          document.getElementById('ws-proposals')?.scrollIntoView?.({ behavior, block: 'start' });
        }
      });
      return () => cancelAnimationFrame(id);
    }
    lastScrolledTargetRef.current = null;
  }, [active, route.openKey, route.scrollTo, route.area, plan.featureProposals.length]);

  // Keep account slot attributes and remembered width synchronized with site header.
  useEffect(() => {
    if (!active || !accountSlot) return;
    if (workshop.me === undefined) {
      accountSlot.removeAttribute('data-account');
      accountSlot.setAttribute('aria-busy', 'true');
    } else {
      accountSlot.setAttribute('data-account', workshop.me ? 'in' : 'out');
      accountSlot.removeAttribute('aria-busy');
    }
    if (!workshop.me) return;
    const login = accountSlot.querySelector<HTMLElement>('.ws-login');
    const out = accountSlot.querySelector<HTMLElement>('.ws-link');
    if (!login || !out || login.scrollWidth <= 0 || out.offsetWidth <= 0) return;
    const width = Math.min(200, Math.ceil(login.scrollWidth + 12 + out.offsetWidth));
    try {
      localStorage.setItem(ACCOUNT_WIDTH, String(width));
    } catch {
      // Storage is optional.
    }
  }, [active, accountSlot, workshop.me]);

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

  const handleProposalSubmitted = (issueNumber: number) => {
    const key = `issue-${issueNumber}`;
    focusOpenKeyRef.current = key;
    setProposeOpen(false);
    setOpenRows((cur) => new Set(cur).add(key));
    setFeatSearch('');
    updateRoute({ area: null, lens: 'all', scrollTo: 'proposals', openKey: key }, true);
  };

  const repoUrl = repoAddress(workshop.live.state?.repo ?? 'amontlabs/ravine');

  const account = (
    <Account
      me={workshop.me}
      signIn={loginUrl(returnHash)}
      onSignOut={() => void workshop.signOut()}
    />
  );

  return (
    <div className="ws">
      {accountSlot ? createPortal(account, accountSlot) : accountSlot === false ? null : (
        <div className="ws-inline-account">{account}</div>
      )}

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
          <button
            type="button"
            className="ws-btn-soft ws-propose-trigger"
            aria-haspopup="dialog"
            aria-expanded={proposeOpen}
            onClick={() => setProposeOpen((open) => !open)}
          >
            + Propose
          </button>
        </div>
      </header>

      {/* Quiet inline status banners */}
      {workshop.signinFailed ? (
        <div className="ws-banner" role="status">
          Sign-in did not complete. Try signing in again, or comment directly on GitHub.
        </div>
      ) : null}
      {workshop.notice ? (
        <div className="ws-banner" role="status">{workshop.notice}</div>
      ) : null}
      {workshop.offline && !workshop.liveOk ? (
        <div className="ws-banner" role="status">
          <span>Showing the built plan without live GitHub counts.</span>
          <button type="button" className="ws-inline-link" onClick={workshop.retry}>Retry</button>
        </div>
      ) : null}

      {/* Accessible single-form proposal dialog */}
      {proposeOpen ? (
        <ProposeSheet
          onClose={() => setProposeOpen(false)}
          onSubmitted={handleProposalSubmitted}
          workshop={workshop}
          returnHash={returnHash}
        />
      ) : null}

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
          onOpenPropose={() => setProposeOpen(true)}
          workshop={workshop}
          returnHash={returnHash}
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
        <a className="ws-ext-link" href={`${repoUrl}/tree/main/plan`} target="_blank" rel="noopener noreferrer">
          Full plan, properties &amp; decisions on GitHub<svg className="out" aria-hidden="true"><use href="#out" /></svg>
        </a>
      </div>

      <span className="sr-only" aria-live="polite">{workshop.announce}</span>
    </div>
  );
}
