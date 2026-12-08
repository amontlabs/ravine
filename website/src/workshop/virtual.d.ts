/// <reference types="vite/client" />

declare const __WORKSHOP_BUILD__: string;

declare module 'virtual:workshop-data' {
  import type { BuildData } from './plan';
  const data: BuildData;
  export default data;
}

declare module 'virtual:workshop-notes' {
  import type { Notes } from './plan';
  const notes: Notes;
  export default notes;
}

declare module 'virtual:home-main' {
  export interface HomeTemplate {
    title: string;
    description: string;
    canonical: string;
    symbols: string;
    main: string;
  }
  const template: HomeTemplate;
  export default template;
}
