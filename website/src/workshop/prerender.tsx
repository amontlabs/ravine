// The Workshop's markup for the plain address, written into the built page so it is drawn before its script
// arrives. Runs at build time, without a browser (scripts/prerender.mjs), and in the tests that compare it with
// the first render.
import { renderToString } from 'react-dom/server';
import { App } from './App';
import { Boundary } from './Boundary';
import { NoScript } from './NoScript';
import { clientBuildData } from './plan';
import type { BuildData } from './plan';

export interface Prerendered {
  /** What goes into `#workshop-root`. */
  root: string;
  /** What goes into the page's <noscript>: the line that says what needs JavaScript, and every part's rows as a plain list. */
  noscript: string;
}

export function prerender(data: BuildData): Prerendered {
  const client = clientBuildData(data);
  return {
    root: renderToString(<Boundary data={client}><App data={client} /></Boundary>),
    noscript: renderToString(<NoScript data={data} />),
  };
}

const ROOT = '<div id="workshop-root"></div>';
/** The page's <noscript>, which holds the line alone until the build writes the list into it. */
const NOSCRIPT = /<noscript id="workshop-noscript">[\s\S]*?<\/noscript>/g;

/**
 * The built page with the markup in place. The root is marked `data-prerendered` until the script has taken over
 * (see takeover.ts and workshop.css). Throws when the page no longer has the empty containers.
 */
export function inject(html: string, parts: Prerendered): string {
  if (html.split(ROOT).length !== 2 || (html.match(NOSCRIPT) ?? []).length !== 1) {
    throw new Error(`the Workshop page must hold ${ROOT} and <noscript id="workshop-noscript"> once each`);
  }
  return html
    .replace(NOSCRIPT, () => `<noscript id="workshop-noscript">${parts.noscript}</noscript>`)
    .replace(ROOT, () => `<div id="workshop-root" data-prerendered>${parts.root}</div>`);
}
