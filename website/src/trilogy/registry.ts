import { announcementFilm } from './films/announcement';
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

export const FILM_MODULES: Record<FilmId, FilmModule> = {
  overview: overviewFilm,
  architecture: architectureFilm,
};

export const EXPORT_FILM_MODULES: Record<ExportFilmId, FilmModule> = {
  overview: overviewFilm,
  architecture: architectureFilm,
  announcement: announcementFilm,
};
