import { cp, mkdir, rm, stat, writeFile } from 'node:fs/promises';
import { join, resolve, sep } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

// Packages the built site with Vercel's Build Output API v3: the static files in static/ and the routes
// in config.json. The site has no function: every path is answered by a file, a redirect or the 404 page.
// The routes serve the Workshop page at /workshop and /workshop/, each film's page at /films/<id>/, and
// the 404 page (404.html) for a path with no file.

const website = fileURLToPath(new URL('..', import.meta.url));
// Vercel's Git build reads .vercel/output in the project's root directory, the repository root.
export const DEFAULT_OUTPUT = join(website, '..', '.vercel', 'output');

async function exists(path) {
  return stat(path).then(() => true, () => false);
}

// Response headers for every path: prevent MIME sniffing, keep cross-origin referrers minimal,
// block plugin/base-tag injection, and prevent framing except for film pages (/films/) on the
// same origin.
const BASE_SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
};
export const FRAME_HEADERS = {
  ...BASE_SECURITY_HEADERS,
  'Content-Security-Policy': "base-uri 'self'; object-src 'none'; frame-ancestors 'none'",
  'X-Frame-Options': 'DENY',
};
export const FILM_FRAME_HEADERS = {
  ...BASE_SECURITY_HEADERS,
  'Content-Security-Policy': "base-uri 'self'; object-src 'none'; frame-ancestors 'self'",
  'X-Frame-Options': 'SAMEORIGIN',
};

// Files whose name changes when their content does (Vite's hashed assets), and the font files, which are
// never edited in place: a new font gets a new name. A browser keeps them and does not ask again. The
// header is added in the `hit` phase, so only to a file that exists: a 404 for a file of another
// deployment is never kept.
export const KEPT_FILES = '^/(assets/.*|fonts/.*\\.woff2)$';
export const KEPT_HEADERS = { 'Cache-Control': 'public, max-age=31536000, immutable' };

// Every path: nothing but files is served, so a path with no file gets the site's 404 page.
export const NOT_FOUND_SRC = '^/.*$';

export async function prepareVercel({ siteDir = website, distDir = join(siteDir, 'dist'), outputDir = DEFAULT_OUTPUT } = {}) {
  outputDir = resolve(outputDir);
  if (!outputDir.endsWith(`${sep}.vercel${sep}output`)) throw new Error('The output directory must end in .vercel/output; nothing was written.');
  const page = (await exists(join(distDir, 'workshop', 'index.html'))) ? '/workshop/index.html'
    : (await exists(join(distDir, 'workshop.html'))) ? '/workshop.html' : null;
  if (!page) throw new Error('The build has no Workshop page (workshop/index.html or workshop.html).');
  if (!(await exists(join(distDir, '404.html')))) throw new Error('The build has no 404 page (404.html).');

  await rm(outputDir, { recursive: true, force: true });
  await mkdir(outputDir, { recursive: true });
  await cp(distDir, join(outputDir, 'static'), { recursive: true });

  const config = {
    version: 3,
    routes: [
      // Permanent redirect from www to the canonical domain.
      { src: '^/(.*)$', has: [{ type: 'host', value: 'www.ravine.sh' }], status: 308, headers: { Location: 'https://ravine.sh/$1' } },
      // A route's src matches without regard to case unless caseSensitive is set: /FILMS/ must not get the looser rule.
      { src: '^/(?!films/).*$', caseSensitive: true, headers: FRAME_HEADERS, continue: true },
      { src: '^/films/.*$', caseSensitive: true, headers: FILM_FRAME_HEADERS, continue: true },
      { src: '^/workshop/?$', dest: page },
      // A film's page (scripts/films.mjs), with or without the closing slash: it names its files by absolute paths.
      { src: '^/films/([a-z0-9][a-z0-9-]*)/?$', caseSensitive: true, dest: '/films/$1/index.html' },
      { handle: 'filesystem' },
      { handle: 'hit' },
      { src: KEPT_FILES, headers: KEPT_HEADERS, continue: true },
      // A path with no file answers with the site's own page and the status 404.
      { handle: 'error' },
      { src: NOT_FOUND_SRC, status: 404, dest: '/404.html' },
    ],
  };
  await writeFile(join(outputDir, 'config.json'), JSON.stringify(config, null, 2) + '\n');
  return { outputDir, page, config };
}

// `--out <dir>` writes the output elsewhere.
if (import.meta.url === pathToFileURL(process.argv[1] || '').href) {
  const index = process.argv.indexOf('--out');
  await prepareVercel(index > 0 ? { outputDir: resolve(process.argv[index + 1]) } : {});
}
