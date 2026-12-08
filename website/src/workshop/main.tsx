import data from 'virtual:workshop-data';
import { mountChrome } from '../chrome';
import { installNavigation } from '../nav';
import { chunk } from './chunks';
import { createWorkshopRoute } from './route';
import './workshop.css';

(window as Window & { __workshopData?: unknown }).__workshopData = data;

// Keep __WORKSHOP_BUILD__ and the lazy notes import directly in the entry chunk so every build
// stamps its id and notes chunk reference into dist/workshop/index.html's primary module script.
const build = __WORKSHOP_BUILD__;
const loadNotes = chunk(() => import('virtual:workshop-notes').then((module) => module.default), build);

function mount() {
  const rootEl = document.getElementById('workshop-root');
  if (!rootEl) return;
  const main = document.querySelector<HTMLElement>('main#main') ?? rootEl.parentElement ?? document.body;
  const slot = document.getElementById('workshop-account');
  const initial = createWorkshopRoute({
    main,
    rootEl,
    accountSlot: slot,
    data,
    loadNotes,
    mountNow: true,
  });
  mountChrome(document);
  if (main.tagName === 'MAIN') {
    installNavigation({
      initial,
      loaders: {
        workshop: async () => initial,
        home: () => import('../home-route').then((m) => m.loadHomeRoute()),
      },
    });
  }
}

const params = new URLSearchParams(location.search);
if (import.meta.env.DEV && params.has('fixture')) {
  void import('./devFixture').then(({ installFixture }) => {
    installFixture(data, params);
    mount();
  });
} else mount();
