// Shared page chrome for Home and the Workshop: the header's hairline once the page scrolls, the
// frame joints of the row in view, the cursor-lit hairlines, and the one sliding calibration bar
// every selector uses. Everything here is decoration on top of markup that already works without it.

const ACTIVE = ':scope > [aria-selected="true"], :scope > [aria-pressed="true"], :scope > .is-active';

/** Moves a track's Clay bar under its chosen item, or hides it when nothing is chosen. */
export function placeCalibration(track: HTMLElement): void {
  const bar = track.querySelector<HTMLElement>(':scope > .cal-bar');
  if (!bar) return;
  const active = track.querySelector<HTMLElement>(ACTIVE);
  if (!active || active.offsetWidth === 0) {
    // Class writes only when the state changes: each one is a mutation the observer below would see.
    if (track.classList.contains('has-cal')) track.classList.remove('has-cal');
    return;
  }
  track.style.setProperty('--cal-x', `${active.offsetLeft}px`);
  track.style.setProperty('--cal-w', `${active.offsetWidth}px`);
  track.style.setProperty('--cal-y', `${active.offsetTop}px`);
  track.style.setProperty('--cal-h', `${active.offsetHeight}px`);
  if (!track.classList.contains('has-cal')) track.classList.add('has-cal');
  // The first placement lands without sliding in from the left edge.
  if (!track.classList.contains('cal-ready')) requestAnimationFrame(() => track.classList.add('cal-ready'));
}

/** Synchronously updates the header scroll state and all calibration bars after a client route swap. */
export function syncChrome(doc: Document = document): void {
  const win = doc.defaultView;
  const header = doc.querySelector<HTMLElement>('.site-header');
  if (header && win) {
    const scrolled = win.scrollY > 4;
    if (header.classList.contains('is-scrolled') !== scrolled) header.classList.toggle('is-scrolled', scrolled);
  }
  for (const track of doc.querySelectorAll<HTMLElement>('.cal-track')) {
    track.classList.remove('cal-ready');
    placeCalibration(track);
  }
}

export function mountChrome(doc: Document = document): () => void {
  const win = doc.defaultView;
  if (!win) return () => {};
  const cleanups: Array<() => void> = [];

  // Header hairline after the first few pixels of scroll.
  const header = doc.querySelector<HTMLElement>('.site-header');
  if (header) {
    let raf = 0;
    const sync = () => {
      raf = 0;
      const scrolled = win.scrollY > 4;
      if (header.classList.contains('is-scrolled') !== scrolled) header.classList.toggle('is-scrolled', scrolled);
    };
    const onScroll = () => {
      if (!raf) raf = win.requestAnimationFrame(sync);
    };
    sync();
    win.addEventListener('scroll', onScroll, { passive: true });
    cleanups.push(() => {
      win.removeEventListener('scroll', onScroll);
      if (raf) {
        win.cancelAnimationFrame(raf);
        raf = 0;
      }
    });
  }

  // The joints of the row most in view fill with ink. Rows the page renders later join in.
  const seen = new Map<HTMLElement, number>();
  let io: IntersectionObserver | null = null;
  if (typeof win.IntersectionObserver !== 'undefined') {
    io = new win.IntersectionObserver(
      (entries) => {
        for (const e of entries) seen.set(e.target as HTMLElement, e.isIntersecting ? e.intersectionRect.height : 0);
        let best: HTMLElement | null = null;
        let most = 0;
        for (const [el, h] of seen) {
          if (!el.isConnected) {
            seen.delete(el);
            continue;
          }
          if (h > most) {
            most = h;
            best = el;
          }
        }
        for (const el of seen.keys()) {
          if (el.classList.contains('is-lit') !== (el === best)) el.classList.toggle('is-lit', el === best);
        }
      },
      { threshold: [0, 0.1, 0.25, 0.5, 0.75, 1], rootMargin: '-48px 0px 0px 0px' },
    );
    cleanups.push(() => io?.disconnect());
  }
  const scanJoints = () => {
    if (!io) return;
    for (const el of doc.querySelectorAll<HTMLElement>('main .joint, main.joint')) {
      if (seen.has(el)) continue;
      seen.set(el, 0);
      io.observe(el);
    }
  };
  scanJoints();

  // Cursor-lit hairlines: the pointer position, relative to the hovered card, drives its glint.
  let litRaf = 0;
  let litEvent: PointerEvent | null = null;
  const applyLit = () => {
    litRaf = 0;
    const e = litEvent;
    if (!e) return;
    const target = e.target instanceof Element ? e.target : null;
    const host = target?.closest<HTMLElement>('.lit-edge, [data-lit]');
    if (!host) return;
    const box = host.getBoundingClientRect();
    host.style.setProperty('--mx', `${Math.round(e.clientX - box.left)}px`);
    host.style.setProperty('--my', `${Math.round(e.clientY - box.top)}px`);
  };
  const onPointerMove = (e: PointerEvent) => {
    if (e.pointerType === 'touch') return;
    litEvent = e;
    if (!litRaf) litRaf = win.requestAnimationFrame(applyLit);
  };
  doc.addEventListener('pointermove', onPointerMove, { passive: true });
  cleanups.push(() => doc.removeEventListener('pointermove', onPointerMove));

  // Calibration bars follow their selection, their size and any track the page adds later.
  const placeAll = () => {
    for (const track of doc.querySelectorAll<HTMLElement>('.cal-track')) placeCalibration(track);
    scanJoints();
  };
  placeAll();
  let calRaf = 0;
  const schedule = () => {
    if (!calRaf) {
      calRaf = win.requestAnimationFrame(() => {
        calRaf = 0;
        placeAll();
      });
    }
  };
  if (typeof win.MutationObserver !== 'undefined' && doc.body) {
    const observedTracks = new WeakSet<HTMLElement>();
    const trackMo = new win.MutationObserver((records) => {
      for (const r of records) {
        if (r.type === 'childList' || !(r.target instanceof Element && r.target.classList.contains('cal-track'))) {
          schedule();
          return;
        }
      }
    });
    const observeTrack = (track: HTMLElement) => {
      if (observedTracks.has(track)) return;
      observedTracks.add(track);
      // characterData: a label whose number changes resizes its item without any other change in the track.
      trackMo.observe(track, { childList: true, characterData: true, subtree: true, attributes: true, attributeFilter: ['aria-selected', 'aria-pressed', 'class'] });
    };
    for (const track of doc.querySelectorAll<HTMLElement>('.cal-track')) observeTrack(track);

    const treeMo = new win.MutationObserver((records) => {
      let relevant = false;
      for (const r of records) {
        for (const node of r.addedNodes) {
          if (node.nodeType !== 1) continue;
          const el = node as HTMLElement;
          if (el.classList.contains('cal-track')) {
            observeTrack(el);
            relevant = true;
          }
          for (const track of el.querySelectorAll<HTMLElement>('.cal-track')) {
            observeTrack(track);
            relevant = true;
          }
          if (!relevant && (el.classList.contains('joint') || el.querySelector('.joint'))) {
            relevant = true;
          }
        }
      }
      if (relevant) schedule();
    });
    treeMo.observe(doc.body, { subtree: true, childList: true });
    cleanups.push(() => {
      trackMo.disconnect();
      treeMo.disconnect();
    });
  }
  win.addEventListener('resize', schedule);
  cleanups.push(() => win.removeEventListener('resize', schedule));
  doc.fonts?.ready.then(schedule).catch(() => {});

  // "/" focuses the page's search field when typing is not already going somewhere.
  const onKey = (e: KeyboardEvent) => {
    if (e.key !== '/' || e.metaKey || e.ctrlKey || e.altKey) return;
    const t = e.target instanceof HTMLElement ? e.target : null;
    if (t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName))) return;
    const field = doc.querySelector<HTMLInputElement>('[data-slash-focus]');
    if (!field) return;
    e.preventDefault();
    field.focus();
  };
  doc.addEventListener('keydown', onKey);
  cleanups.push(() => doc.removeEventListener('keydown', onKey));

  return () => {
    for (const fn of cleanups) fn();
    if (litRaf) win.cancelAnimationFrame(litRaf);
    if (calRaf) win.cancelAnimationFrame(calRaf);
  };
}
