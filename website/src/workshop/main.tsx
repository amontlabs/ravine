import data from 'virtual:workshop-data';
import { mountChrome } from '../chrome';
import { installNavigation } from '../nav';
import { createWorkshopRoute } from './route';
import './workshop.css';

(window as Window & { __workshopData?: unknown }).__workshopData = data;

const loadNotes = () => import('virtual:workshop-notes').then((module) => module.default);

function mount() {
  const rootEl = document.getElementById('workshop-root');
  if (!rootEl) return;
  const main = document.querySelector<HTMLElement>('main#main') ?? rootEl.parentElement ?? document.body;
  const initial = createWorkshopRoute({
    main,
    rootEl,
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

mount();
