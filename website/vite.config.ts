import { fileURLToPath, URL } from 'node:url';
import react from '@vitejs/plugin-react';
import type { Plugin } from 'vite';
import { defineConfig } from 'vitest/config';
import { createReadStream, readFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
import { extname, resolve, sep } from 'node:path';
import { planDir, readCheckedPlan, toBuildData, toClientNotes } from './src/workshop/data.ts';
import { clientBuildData } from './src/workshop/plan.ts';
import { FILMS_URL, filmFileFor, filmFiles, writeFilms } from './scripts/films.mjs';

const repository = fileURLToPath(new URL('..', import.meta.url));
// plan/, or the plan WORKSHOP_PLAN names: a fixture plan proves the page without the real one.
const plan = planDir(repository);

// Memoized per build (invalidated on buildStart and planWatch changes) so plan/ is checked once across data + notes.
let cachedPlan: ReturnType<typeof readCheckedPlan> | null = null;
const getCheckedPlan = () => (cachedPlan ??= readCheckedPlan(repository));
const clearCheckedPlan = () => {
  cachedPlan = null;
};

/** `virtual:workshop-data`: features and properties validated by tools/plan/check; any error stops the build. */
function workshopData(): Plugin {
  const id = 'virtual:workshop-data';
  return {
    name: 'workshop-data',
    buildStart() {
      clearCheckedPlan();
    },
    resolveId: (source) => (source === id ? `\0${id}` : null),
    load(source) {
      if (source !== `\0${id}`) return null;
      return `export default ${JSON.stringify(clientBuildData(toBuildData(getCheckedPlan())))};`;
    },
  };
}

/** `virtual:workshop-notes`: feature notes loaded on demand as a separate chunk. */
function workshopNotes(): Plugin {
  const id = 'virtual:workshop-notes';
  return {
    name: 'workshop-notes',
    resolveId: (source) => (source === id ? `\0${id}` : null),
    load(source) {
      if (source !== `\0${id}`) return null;
      return `export default ${JSON.stringify(toClientNotes(getCheckedPlan()))};`;
    },
  };
}

/**
 * The id of this build, written into the Workshop's page (`<meta name="workshop-build">`) and into its script
 * (`__WORKSHOP_BUILD__`), so a page left open can tell that the site now serves another build (src/workshop/chunks.ts).
 * A new id for every build: it is part of the script, so the script's name changes with it and a browser never holds
 * one build's script under another build's page. The dev server and the tests have none.
 */
function workshopBuild(): Plugin {
  const id = randomUUID();
  let building = false;
  return {
    name: 'workshop-build',
    config: (_config, env) => {
      building = env.command === 'build';
      return { define: { __WORKSHOP_BUILD__: JSON.stringify(building ? id : '') } };
    },
    transformIndexHtml: {
      order: 'pre',
      handler(html, context) {
        if (!building || !context.filename.endsWith(`${sep}workshop${sep}index.html`)) return html;
        return [{ tag: 'meta', attrs: { name: 'workshop-build', content: id }, injectTo: 'head-prepend' }];
      },
    },
  };
}

/** While developing, the page reloads with the new data when a file of the plan is added, changed or removed. */
function planWatch(): Plugin {
  return {
    name: 'plan-watch',
    configureServer(server) {
      server.watcher.add(plan);
      server.watcher.on('all', (_event, file) => {
        if (!file.startsWith(plan)) return;
        clearCheckedPlan();
        for (const id of ['\0virtual:workshop-data', '\0virtual:workshop-notes']) {
          const module = server.moduleGraph.getModuleById(id);
          if (module) server.moduleGraph.invalidateModule(module);
        }
        server.ws.send({ type: 'full-reload' });
      });
    },
  };
}

const FILM_TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8',
  '.mp3': 'audio/mpeg', '.otf': 'font/otf', '.ttf': 'font/ttf', '.txt': 'text/plain; charset=utf-8',
};

/**
 * The films of films/ at /films/<id>/ (scripts/films.mjs): written beside the built site, and served as they
 * are while developing. films/ is the one beside the site's root (website/), so a test can point the hook at
 * a made-up one.
 */
function films(): Plugin {
  let outDir = '';
  let filmsDir = '';
  return {
    name: 'films',
    configResolved(config) {
      outDir = resolve(config.root, config.build.outDir);
      filmsDir = resolve(config.root, '..', 'films');
    },
    async writeBundle() {
      const ids = await writeFilms(outDir, filmsDir);
      this.info(`wrote ${ids.length} films into ${outDir}/films`);
    },
    configureServer(server) {
      server.middlewares.use((request, response, next) => {
        const pathname = (request.url ?? '').split('?')[0];
        if (!pathname.startsWith(FILMS_URL)) return next();
        let decoded: string;
        try {
          decoded = decodeURIComponent(pathname);
        } catch {
          response.statusCode = 400;
          return response.end();
        }
        const file = filmFileFor(filmFiles(filmsDir).files, decoded);
        if (!file) return next();
        const type = 'text' in file ? FILM_TYPES['.html'] : FILM_TYPES[extname(file.from)] ?? 'application/octet-stream';
        response.setHeader('Content-Type', type);
        if ('text' in file) response.end(file.text);
        else createReadStream(file.from).pipe(response);
      });
    },
  };
}

/** `virtual:home-main`: extracts Home's <main> and SVG symbols from index.html as one source of truth for client nav. */
function homeTemplate(): Plugin {
  const id = 'virtual:home-main';
  const indexPath = fileURLToPath(new URL('./index.html', import.meta.url));
  return {
    name: 'home-template',
    resolveId: (source) => (source === id ? `\0${id}` : null),
    load(source) {
      if (source !== `\0${id}`) return null;
      const html = readFileSync(indexPath, 'utf8');
      const main = html.match(/<main\b[^>]*>[\s\S]*?<\/main>/)?.[0];
      const symbols = html.match(/<svg class="symbols"[\s\S]*?<\/svg>/)?.[0];
      const title = html.match(/<title>([^<]*)<\/title>/)?.[1] ?? 'Ravine';
      const description = html.match(/<meta\s+name="description"\s+content="([^"]*)"/s)?.[1] ?? '';
      const canonical = html.match(/<link\s+rel="canonical"\s+href="([^"]*)"/)?.[1] ?? 'https://ravine.sh/';
      if (!main || !symbols) throw new Error('index.html must contain <main> and <svg class="symbols">');
      return `export default ${JSON.stringify({ title, description, canonical, symbols, main })};`;
    },
    configureServer(server) {
      server.watcher.on('change', (file) => {
        if (file !== indexPath) return;
        const mod = server.moduleGraph.getModuleById(`\0${id}`);
        if (mod) server.moduleGraph.invalidateModule(mod);
      });
    },
  };
}

/**
 * Inlines public/fonts/fonts.css into built HTML (rewriting relative font URLs to /fonts/) so initial
 * cold loads never wait on an extra uncached blocking stylesheet round-trip before discovering @font-face.
 * Also rewrites /workshop in dev server to /workshop/index.html, matching Vercel's clean-URL route.
 */
function siteHtml(): Plugin {
  const fontsCssPath = fileURLToPath(new URL('./public/fonts/fonts.css', import.meta.url));
  let building = false;
  return {
    name: 'site-html',
    config: (_config, env) => {
      building = env.command === 'build';
    },
    transformIndexHtml: {
      order: 'pre',
      handler(html) {
        if (!building) return html;
        const link = '<link rel="stylesheet" href="/fonts/fonts.css" />';
        if (!html.includes(link)) return html;
        const raw = readFileSync(fontsCssPath, 'utf8')
          .replace(/\/\*[\s\S]*?\*\//g, '')
          .replace(/url\(\.\/([^)]+)\)/g, 'url(/fonts/$1)')
          .replace(/\s+/g, ' ')
          .replace(/\s*([{}:;,])\s*/g, '$1')
          .trim();
        return html.replace(link, `<style>${raw}</style>`);
      },
    },
    configureServer(server) {
      server.middlewares.use((request, _response, next) => {
        if (request.url) {
          const [pathname, query] = request.url.split('?');
          if (pathname === '/workshop' || pathname === '/workshop/') {
            request.url = `/workshop/index.html${query ? `?${query}` : ''}`;
          }
        }
        next();
      });
    },
  };
}

const jsdomTsTests = [
  'src/chrome.test.ts',
  'src/home.test.ts',
  'src/nav.test.ts',
  'src/trilogy/sculpture/optics.test.ts',
  'src/workshop/chunks.test.ts',
];

export default defineConfig({
  // website/, wherever Vite is started from: films/ is found beside it.
  root: fileURLToPath(new URL('.', import.meta.url)),
  plugins: [react(), workshopBuild(), workshopData(), workshopNotes(), homeTemplate(), siteHtml(), planWatch(), films()],
  // The page imports the plan's model from tools/plan/model, outside website/.
  server: { fs: { allow: [repository] } },
  build: {
    rolldownOptions: {
      input: {
        main: fileURLToPath(new URL('./index.html', import.meta.url)),
        workshop: fileURLToPath(new URL('./workshop/index.html', import.meta.url)),
        notFound: fileURLToPath(new URL('./404.html', import.meta.url)),
      },
    },
  },
  test: {
    projects: [
      {
        extends: true,
        test: {
          name: 'node',
          environment: 'node',
          include: ['src/**/*.test.ts'],
          exclude: jsdomTsTests,
        },
      },
      {
        extends: true,
        test: {
          name: 'jsdom',
          environment: 'jsdom',
          include: ['src/**/*.test.tsx', ...jsdomTsTests],
          setupFiles: ['src/workshop/test-setup.ts'],
        },
      },
    ],
  },
});
