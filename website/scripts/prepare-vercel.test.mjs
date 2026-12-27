// prepare-vercel packages a built site as static files and routes only (Build Output API v3): no function,
// no API path. Each test hands it a made-up build in a directory of its own.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdir, mkdtemp, readdir, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';
import { DEFAULT_OUTPUT, FILM_FRAME_HEADERS, FRAME_HEADERS, KEPT_FILES, KEPT_HEADERS, NOT_FOUND_SRC, prepareVercel } from './prepare-vercel.mjs';

const run = promisify(execFile);
const website = fileURLToPath(new URL('..', import.meta.url));

const FILES = {
  'index.html': '<!doctype html><title>Ravine</title>',
  '404.html': '<!doctype html><title>Not found</title>',
  'workshop/index.html': '<!doctype html><title>Workshop</title>',
  'assets/main-abc123.js': 'export {};',
  'fonts/ibm-plex-sans-400-normal.woff2': 'font',
  'films/engine-one-call/index.html': '<!doctype html><title>Film</title>',
  'robots.txt': 'User-agent: *\nAllow: /\n',
};

/** A made-up build in a new directory: `files` by path under dist/. */
async function fixtureSite(files = FILES) {
  // The real path: the script knows it is run as a command by comparing its own address with the one it was started by.
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'ravine-vercel-')));
  for (const [path, text] of Object.entries(files)) {
    await mkdir(join(dir, 'dist', path, '..'), { recursive: true });
    await writeFile(join(dir, 'dist', path), text);
  }
  return dir;
}

/** Every file under `dir`, by path relative to it, sorted. */
async function filesIn(dir) {
  const entries = await readdir(dir, { recursive: true, withFileTypes: true });
  return entries.filter((entry) => entry.isFile()).map((entry) => join(entry.parentPath, entry.name).slice(dir.length + 1)).sort();
}

test('the output is the built files under static/ and config.json, with no function', async () => {
  const site = await fixtureSite();
  const outputDir = join(site, '.vercel', 'output');
  try {
    assert.equal(DEFAULT_OUTPUT, join(website, '..', '.vercel', 'output'), 'the repository root, where a Git build with the repository as root directory reads it');
    const result = await prepareVercel({ distDir: join(site, 'dist'), outputDir });
    assert.deepEqual(Object.keys(result).sort(), ['config', 'outputDir', 'page']);
    assert.deepEqual((await readdir(outputDir)).sort(), ['config.json', 'static']);
    assert.deepEqual(await filesIn(join(outputDir, 'static')), Object.keys(FILES).sort());
    for (const [path, text] of Object.entries(FILES)) assert.equal(await readFile(join(outputDir, 'static', path), 'utf8'), text, path);
    assert.deepEqual(JSON.parse(await readFile(join(outputDir, 'config.json'), 'utf8')), result.config);
  } finally { await rm(site, { recursive: true, force: true }); }
});

test('an earlier output is replaced whole: a function left by an older build is gone', async () => {
  const site = await fixtureSite();
  const outputDir = join(site, '.vercel', 'output');
  try {
    const old = join(outputDir, 'functions', 'api', 'workshop', 'state.func');
    await mkdir(old, { recursive: true });
    await writeFile(join(old, '.vc-config.json'), '{}');
    await mkdir(join(outputDir, 'static'), { recursive: true });
    await writeFile(join(outputDir, 'static', 'stale.html'), 'stale');
    await prepareVercel({ distDir: join(site, 'dist'), outputDir });
    assert.deepEqual((await readdir(outputDir)).sort(), ['config.json', 'static']);
    assert.ok(!(await filesIn(join(outputDir, 'static'))).includes('stale.html'));
  } finally { await rm(site, { recursive: true, force: true }); }
});

test('the routes: canonical host, frame headers, the Workshop and film pages, kept files, and 404 for every other path', async () => {
  const site = await fixtureSite();
  try {
    const { config } = await prepareVercel({ distDir: join(site, 'dist'), outputDir: join(site, '.vercel', 'output') });
    assert.deepEqual(config, { version: 3, routes: [
      { src: '^/(.*)$', has: [{ type: 'host', value: 'www.ravine.sh' }], status: 308, headers: { Location: 'https://ravine.sh/$1' } },
      { src: '^/(?!films/).*$', caseSensitive: true, headers: { 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'strict-origin-when-cross-origin', 'Content-Security-Policy': "base-uri 'self'; object-src 'none'; frame-ancestors 'none'", 'X-Frame-Options': 'DENY' }, continue: true },
      { src: '^/films/.*$', caseSensitive: true, headers: { 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'strict-origin-when-cross-origin', 'Content-Security-Policy': "base-uri 'self'; object-src 'none'; frame-ancestors 'self'", 'X-Frame-Options': 'SAMEORIGIN' }, continue: true },
      { src: '^/workshop/?$', dest: '/workshop/index.html' },
      { src: '^/films/([a-z0-9][a-z0-9-]*)/?$', caseSensitive: true, dest: '/films/$1/index.html' },
      { handle: 'filesystem' },
      { handle: 'hit' },
      { src: '^/(assets/.*|fonts/.*\\.woff2)$', headers: { 'Cache-Control': 'public, max-age=31536000, immutable' }, continue: true },
      { handle: 'error' },
      { src: '^/.*$', status: 404, dest: '/404.html' },
    ] });
    assert.deepEqual([FRAME_HEADERS, FILM_FRAME_HEADERS, KEPT_FILES, KEPT_HEADERS, NOT_FOUND_SRC], [config.routes[1].headers, config.routes[2].headers, config.routes[7].src, config.routes[7].headers, config.routes[9].src]);

    // Nothing names a function or an API path.
    assert.doesNotMatch(JSON.stringify(config), /api|functions|\.func/);

    // The redirect: only on the www host, to the same path on the canonical one.
    const [redirect, ...siteRoutes] = config.routes;
    assert.deepEqual(redirect.has, [{ type: 'host', value: 'www.ravine.sh' }]);
    assert.equal('/workshop/x?y=1'.replace(new RegExp(redirect.src), redirect.headers.Location), 'https://ravine.sh/workshop/x?y=1');
    assert.ok(siteRoutes.every((route) => !route.has));

    // A path with no file gets the 404 page with the status 404, whatever the path: there is no API to except.
    const errorRoutes = config.routes.slice(config.routes.findIndex((r) => r.handle === 'error') + 1);
    assert.equal(errorRoutes.length, 1);
    assert.deepEqual([errorRoutes[0].status, errorRoutes[0].dest], [404, '/404.html']);
    const notFound = new RegExp(errorRoutes[0].src, 'i');
    for (const path of ['/', '/nope', '/nope/', '/films/missing/x', '/workshop/x', '/apikey', '/api/', '/api/workshop/state', '/api/workshop/login']) assert.match(path, notFound);

    // The headers each path gets, as Vercel applies the routes before `filesystem` in order: a route's src matches
    // without regard to case unless caseSensitive is set, and a later route's header replaces an earlier one's.
    const headersOf = (path) => {
      const headers = {};
      for (const route of siteRoutes.slice(0, siteRoutes.findIndex((r) => r.handle))) {
        if (route.headers && new RegExp(route.src, route.caseSensitive ? '' : 'i').test(path)) Object.assign(headers, route.headers);
      }
      return headers;
    };
    const strict = { 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'strict-origin-when-cross-origin', 'Content-Security-Policy': "base-uri 'self'; object-src 'none'; frame-ancestors 'none'", 'X-Frame-Options': 'DENY' };
    const loose = { 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'strict-origin-when-cross-origin', 'Content-Security-Policy': "base-uri 'self'; object-src 'none'; frame-ancestors 'self'", 'X-Frame-Options': 'SAMEORIGIN' };
    for (const path of ['/', '/workshop', '/workshop/', '/films', '/FILMS/a/', '/Films/a/index.html', '/x/films/a/', '/assets/x.js', '/api/workshop/state', '/nope']) assert.deepEqual(headersOf(path), strict, path);
    for (const path of ['/films/a/', '/films/a', '/films/a/index.html', '/films/player/kit.js']) assert.deepEqual(headersOf(path), loose, path);
    // Every path gets one of the two: none is served without a frame rule.
    for (const path of ['/', '/a', '/films/', '/films/a', '/%2e%2e/x', '/workshop/index.html']) assert.ok(headersOf(path)['X-Frame-Options'], path);

    // The Workshop page at /workshop and /workshop/, and nothing else.
    const workshop = siteRoutes.find((route) => route.dest === '/workshop/index.html');
    for (const path of ['/workshop', '/workshop/']) assert.match(path, new RegExp(workshop.src));
    for (const path of ['/workshops', '/workshop/x', '/api/workshop', '/x/workshop']) assert.doesNotMatch(path, new RegExp(workshop.src));

    // A film's page, with or without the closing slash; its other files are found as files.
    const film = siteRoutes.find((route) => route.dest === '/films/$1/index.html');
    assert.equal(film.caseSensitive, true);
    for (const path of ['/films/engine-one-call', '/films/engine-one-call/']) assert.equal(path.replace(new RegExp(film.src), film.dest), '/films/engine-one-call/index.html');
    for (const path of ['/films/', '/films/a/voice/b.mp3', '/films/a/explainer.js', '/films/A/', '/films/-a/', '/films/../x']) assert.doesNotMatch(path, new RegExp(film.src));

    // Only what never changes under its name is kept by the browser, and only when the file exists: the rule
    // comes after `hit` and before `error`.
    const order = config.routes.map((route) => route.handle ?? route.src);
    assert.ok(order.indexOf('filesystem') < order.indexOf('hit'));
    assert.ok(order.indexOf('hit') < order.indexOf(KEPT_FILES) && order.indexOf(KEPT_FILES) < order.indexOf('error'));
    const kept = new RegExp(KEPT_FILES);
    for (const path of ['/assets/main-abc123.js', '/assets/a/b.css', '/fonts/ibm-plex-sans-400-normal.woff2']) assert.match(path, kept);
    for (const path of ['/', '/index.html', '/workshop/index.html', '/fonts/fonts.css', '/films/a/explainer.js', '/x/assets/a.js', '/og.png']) assert.doesNotMatch(path, kept);
  } finally { await rm(site, { recursive: true, force: true }); }
});

test('a build whose Workshop page is workshop.html is routed to it; a build with no Workshop page or no 404 page is refused, and nothing is written', async () => {
  const { 'workshop/index.html': page, ...rest } = FILES;
  const flat = await fixtureSite({ ...rest, 'workshop.html': page });
  try {
    const result = await prepareVercel({ distDir: join(flat, 'dist'), outputDir: join(flat, '.vercel', 'output') });
    assert.equal(result.page, '/workshop.html');
    assert.equal(result.config.routes.find((r) => r.src === '^/workshop/?$').dest, '/workshop.html');
  } finally { await rm(flat, { recursive: true, force: true }); }

  const { '404.html': _gone, ...without404 } = FILES;
  for (const [files, message] of [[rest, /no Workshop page/], [without404, /no 404 page/]]) {
    const site = await fixtureSite(files);
    try {
      await assert.rejects(prepareVercel({ distDir: join(site, 'dist'), outputDir: join(site, '.vercel', 'output') }), message);
      assert.deepEqual((await readdir(site)).sort(), ['dist']);
    } finally { await rm(site, { recursive: true, force: true }); }
  }
});

test('packaging refuses an output directory that does not end in .vercel/output, and deletes nothing', async () => {
  const site = await fixtureSite();
  try {
    const precious = join(site, 'precious');
    await mkdir(precious);
    await writeFile(join(precious, 'keep.txt'), 'keep');
    for (const outputDir of [precious, join(site, 'output'), join(site, '.vercel'), join(site, 'x.vercel', 'output'), '/']) {
      await assert.rejects(prepareVercel({ distDir: join(site, 'dist'), outputDir }), /must end in \.vercel\/output/);
    }
    assert.equal(await readFile(join(precious, 'keep.txt'), 'utf8'), 'keep');
    assert.deepEqual((await readdir(site)).sort(), ['dist', 'precious']);
  } finally { await rm(site, { recursive: true, force: true }); }
});

test('the script loads no file of its own beyond Node\'s modules, and names no server, function or credential', async () => {
  const source = await readFile(join(website, 'scripts', 'prepare-vercel.mjs'), 'utf8');
  const imports = [...source.matchAll(/from '([^']+)'/g)].map((match) => match[1]);
  assert.ok(imports.length > 0);
  assert.ok(imports.every((name) => name.startsWith('node:')), imports.join(', '));
  assert.doesNotMatch(source, /functions|\.func|ENDPOINTS|loadedFiles|functionFiles|WORKSHOP_|\/api\//);
});

test('run as a command with --out, it writes the same output', async () => {
  const site = await fixtureSite();
  const outputDir = join(site, '.vercel', 'output');
  try {
    // The command packages website/dist: the made-up build is put there by pointing a copy of the script at it.
    const script = join(site, 'scripts', 'prepare-vercel.mjs');
    await mkdir(join(site, 'scripts'));
    await writeFile(script, await readFile(join(website, 'scripts', 'prepare-vercel.mjs'), 'utf8'));
    await run(process.execPath, [script, '--out', outputDir], { cwd: site });
    assert.deepEqual((await readdir(outputDir)).sort(), ['config.json', 'static']);
    assert.deepEqual(await filesIn(join(outputDir, 'static')), Object.keys(FILES).sort());
    const config = JSON.parse(await readFile(join(outputDir, 'config.json'), 'utf8'));
    assert.equal(config.version, 3);
    assert.equal(config.routes.at(-1).dest, '/404.html');
  } finally { await rm(site, { recursive: true, force: true }); }
});
