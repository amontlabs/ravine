// Workshop route controller shared by direct /workshop loads (main.tsx) and client navigation from /.
// Keeps the React tree and live GitHub state warm in memory when parked off-DOM while pausing
// SculptureMap and handing back the shared WebGL2 optical chamber synchronously on swap.
import { StrictMode } from 'react';
import { flushSync } from 'react-dom';
import type { Root } from 'react-dom/client';
import data from 'virtual:workshop-data';
import { ensureSymbols, type RouteController, type RouteMetadata } from '../nav';
import { App } from './App';
import { Boundary } from './Boundary';
import { chunk } from './chunks';
import type { BuildData, Notes } from './plan';
import { takeOver } from './takeover';
import './workshop.css';

const WORKSHOP_SYMBOLS = `<svg class="symbols" xmlns="http://www.w3.org/2000/svg"><defs><symbol id="github-icon" viewBox="0 0 24 24"><path d="M9 19c-4 1-4-2-6-2m14 5v-4a3.5 3.5 0 0 0-1-3c3-.3 6-1.5 6-6a4.5 4.5 0 0 0-1.2-3.2A4 4 0 0 0 20.7 2S19.5 1.7 17 3a12 12 0 0 0-6 0C8.5 1.7 7.3 2 7.3 2a4 4 0 0 0-.1 3.8A4.5 4.5 0 0 0 6 9c0 4.5 3 5.7 6 6a3.5 3.5 0 0 0-1 3v4" transform="translate(-2)" /></symbol></defs></svg>`;

export const WORKSHOP_META: RouteMetadata = {
  title: 'Workshop — Ravine',
  description: "Explore Ravine's features, what is built and planned, properties checked in code, and community feature proposals.",
  canonical: 'https://ravine.amontlabs.com/workshop',
};

export interface WorkshopRouteOptions {
  main: HTMLElement;
  rootEl: HTMLElement;
  accountSlot: HTMLElement | null;
  data: BuildData;
  loadNotes: () => Promise<Notes>;
  /** Mount immediately (direct /workshop load); false delays mount until first activate (hover prewarm). */
  mountNow: boolean;
}

export function createWorkshopRoute(options: WorkshopRouteOptions): RouteController {
  const { main, rootEl, data: buildData, loadNotes } = options;
  let slot: HTMLElement | null = options.accountSlot;
  let reactRoot: Root | null = null;
  let navTick = 0;

  const renderTree = (active: boolean) => (
    <StrictMode>
      <Boundary data={buildData}>
        <App data={buildData} loadNotes={loadNotes} accountSlot={slot} active={active} navTick={navTick} />
      </Boundary>
    </StrictMode>
  );

  if (options.mountNow) {
    reactRoot = takeOver(rootEl, slot, renderTree(true));
  }

  return {
    page: 'workshop',
    meta: WORKSHOP_META,
    main,
    activate(_url, ctx) {
      ensureSymbols(document, WORKSHOP_SYMBOLS);
      if (ctx.accountSlot !== undefined) slot = ctx.accountSlot;
      navTick += 1;
      if (!reactRoot) {
        reactRoot = takeOver(rootEl, slot, renderTree(true));
        return;
      }
      flushSync(() => reactRoot!.render(renderTree(true)));
    },
    suspend() {
      if (!reactRoot) return;
      flushSync(() => reactRoot!.render(renderTree(false)));
    },
  };
}

/** Lazy route entry used when starting on / and navigating to /workshop. */
export function loadWorkshopRoute(): RouteController {
  (window as Window & { __workshopData?: unknown }).__workshopData = data;
  const loadNotes = chunk(() => import('virtual:workshop-notes').then((module) => module.default), __WORKSHOP_BUILD__);
  const main = document.createElement('main');
  main.id = 'main';
  main.className = 'workshop';
  const rootEl = document.createElement('div');
  rootEl.id = 'workshop-root';
  main.appendChild(rootEl);

  return createWorkshopRoute({
    main,
    rootEl,
    accountSlot: null,
    data,
    loadNotes,
    mountNow: false,
  });
}
