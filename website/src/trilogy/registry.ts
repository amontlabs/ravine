import { architectureFilm } from './films/architecture';
import { overviewFilm } from './films/overview';
import type { ExportFilmId, FilmId, FilmModule } from './types';

export interface FilmCatalogEntry {
  id: FilmId;
  title: string;
  duration: string;
  durationSpoken: string;
  playLabel: string;
  audioSrc: string;
  nextId?: FilmId;
  nextLabel?: string;
}

export const FILMS: Record<FilmId, FilmCatalogEntry> = {
  overview: {
    id: 'overview',
    title: 'Product overview',
    duration: '2:40',
    durationSpoken: '2 minutes 40 seconds',
    playLabel: 'Play product overview',
    audioSrc: '/audio/ravine-overview.m4a',
    nextId: 'architecture',
    nextLabel: 'Watch technical overview (4:19)',
  },
  architecture: {
    id: 'architecture',
    title: 'Technical overview',
    duration: '4:19',
    durationSpoken: '4 minutes 19 seconds',
    playLabel: 'Play technical overview',
    audioSrc: '/audio/ravine-architecture.m4a',
  },
};

export const FILM_ORDER: readonly FilmId[] = ['overview', 'architecture'];

let archLoaded: FilmModule | null = null;
let archPromise: Promise<FilmModule> | null = null;

/** Synchronous film module (overview is ready immediately; architecture upgrades once its sculpture chunk loads). */
export function getFilmModule(id: FilmId): FilmModule {
  if (id === 'overview') return overviewFilm;
  return archLoaded ?? architectureFilm;
}

/** Lazily loads the Technical overview sculpture chunk on tab hover, idle prefetch, or selection. */
export function loadFilmModule(id: FilmId): Promise<FilmModule> {
  if (id === 'overview') return Promise.resolve(overviewFilm);
  if (archLoaded) return Promise.resolve(archLoaded);
  if (!archPromise) {
    archPromise = import('./sculpture/architecture')
      .then(({ createArchitectureSculpture, createArchitectureStage }) => {
        archLoaded = {
          ...architectureFilm,
          createStage: createArchitectureStage,
          createSculpture: createArchitectureSculpture,
        };
        return archLoaded;
      })
      .catch((err) => {
        archPromise = null;
        throw err;
      });
  }
  return archPromise;
}

/** Loads any export film, keeping the announcement renderer out of the home page bundle. */
export async function loadExportFilm(id: ExportFilmId): Promise<FilmModule> {
  if (id === 'overview') return overviewFilm;
  if (id === 'architecture') return loadFilmModule('architecture');
  const { announcementFilm } = await import('./films/announcement');
  return announcementFilm;
}
