// The build writes the Workshop's default view into its page (scripts/prerender.mjs): built here into a directory
// of its own from the plan tool's sample plan (WORKSHOP_PLAN), then read as a browser without JavaScript would,
// and handed to prepare-vercel.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { cp, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';
import { prepareVercel } from './prepare-vercel.mjs';

const run = promisify(execFile);
const website = fileURLToPath(new URL('..', import.meta.url));
const sample = join(website, '..', 'tools', 'plan', 'test', 'fixtures', 'sample');
const parts = JSON.parse(await readFile(join(sample, 'parts.json'), 'utf8'));
const env = { ...process.env, WORKSHOP_PLAN: sample };

async function idsIn(dir, kinds) {
  const ids = [];
  for (const kind of kinds) {
    const names = await readdir(join(sample, dir, kind)).catch(() => []);
    ids.push(...names.filter((name) => name.endsWith('.json')).map((name) => name.slice(0, -'.json'.length)));
  }
  return ids;
}
const escape = (text) => text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

const dir = await mkdtemp(join(tmpdir(), 'ravine-prerender-'));
const dist = join(dir, 'dist');
test.after(() => rm(dir, { recursive: true, force: true }));

const vite = join(website, 'node_modules', 'vite', 'bin', 'vite.js');
await run(process.execPath, [vite, 'build', '--logLevel', 'error', '--outDir', dist], { cwd: website, env });
await run(process.execPath, [join(website, 'scripts', 'prerender.mjs'), dist], { cwd: website, env });
const html = await readFile(join(dist, 'workshop', 'index.html'), 'utf8');
const between = (open, close) => html.slice(html.indexOf(open) + open.length, html.indexOf(close, html.indexOf(open)));

test('the built page holds the Workshop header, the propose link to GitHub, and capability cells for the sample plan', () => {
  const root = between('<div id="workshop-root" data-prerendered>', '<noscript');
  assert.match(root, /^<div class="ws">/);
  assert.match(root, /<h1 class="ws-h1">Workshop<\/h1>/);
  assert.doesNotMatch(root, /role="tablist"/);
  assert.match(root, /<a class="ws-btn-soft ws-propose-trigger" href="https:\/\/github\.com\/amontlabs\/ravine\/issues\/new\?template=feature-proposal\.md"[^>]*>\+ Propose</);
  assert.ok(root.includes('href="https://github.com/amontlabs/ravine/issues?q=is%3Aissue+is%3Aopen+label%3Aworkshop%3Asuggestion"'), 'link to the open proposals');
  assert.doesNotMatch(root, /<button[^>]*>\+ Propose/);
  // The sample plan lacks Ravine's 13 parts, so it skips the Ravine sculpture canvas and renders fallback cells.
  assert.doesNotMatch(root, /ws-map-stage/);
  assert.match(root, /ws-pillar-grid/);
  for (const part of parts) {
    assert.match(root, new RegExp(`data-part="${part.id}"`), `cell for ${part.id}`);
    assert.ok(root.includes(escape(part.title)), `title of ${part.id}`);
  }
});

test('the built page has no sign-in, no account slot, no cookie read and no API address', async () => {
  assert.doesNotMatch(html, /Sign in|workshop-account|ws-account|workshop-hint|document\.cookie|\/api\//);
  // The same holds for every script and stylesheet the build wrote.
  const assets = await readdir(join(dist, 'assets'));
  assert.ok(assets.some((name) => name.endsWith('.js')) && assets.some((name) => name.endsWith('.css')));
  for (const name of assets) {
    if (!/\.(js|css)$/.test(name)) continue;
    assert.doesNotMatch(await readFile(join(dist, 'assets', name), 'utf8'), /api\/workshop|workshop-hint|workshop-account|document\.cookie/, name);
  }
});

test('without JavaScript every part shows its active entries and whole-product decisions inside noscript', async () => {
  const noscript = between('<noscript id="workshop-noscript">', '</noscript>');
  assert.match(noscript, /^<div class="ws-noscript"><p class="ws-quiet">Searching, reading notes, and choosing a color theme need JavaScript\.<\/p>/);
  const section = (id) => noscript.slice(noscript.indexOf(`<section data-part="${id}">`), noscript.indexOf('</section>', noscript.indexOf(`<section data-part="${id}">`)));
  for (const part of parts) {
    const rows = section(part.id);
    assert.ok(rows.includes(`<h2>${escape(part.title)}</h2>`), `title of ${part.id}`);
    const ids = await idsIn(part.id, ['decisions', 'features']);
    assert.ok(ids.length > 0, `sample ${part.id} has entries`);
    assert.ok(ids.some((id) => rows.includes(`<code>${id}</code>`)), `at least one active entry of ${part.id} appears`);
  }
  const product = section('product');
  assert.match(product, /<h2>Whole product decisions<\/h2>/);
  for (const id of await idsIn('.', ['decisions'])) {
    const raw = JSON.parse(await readFile(join(sample, 'decisions', `${id}.json`), 'utf8'));
    if (raw.verdict === 'drop' || raw.replaced_by) continue;
    assert.match(product, new RegExp(`<li><code>${id}</code> `), `${id} in whole product decisions`);
  }
  assert.doesNotMatch(between('<div id="workshop-root" data-prerendered>', '<noscript'), /ws-noscript/);
});

test('the page never waits on fonts, and preloads the serif, sans and mono faces', () => {
  for (const face of ['serif-400-italic', 'sans-400-normal', 'mono-400-normal']) {
    assert.match(html, new RegExp(`<link rel="preload" href="/fonts/ibm-plex-${face}.woff2" as="font"`), face);
  }
  assert.doesNotMatch(html, /fonts-pending|document\.fonts\.load/);
  assert.doesNotMatch(html, /DOMContentLoaded/);
});

test('prepare-vercel takes the new build output: static files only, the canonical-host redirect and the 404 page', async () => {
  const outputDir = join(dir, '.vercel', 'output');
  const { config } = await prepareVercel({ distDir: dist, outputDir });
  const served = await readFile(join(outputDir, 'static', 'workshop', 'index.html'), 'utf8');
  assert.equal(served, html);
  assert.deepEqual((await readdir(outputDir)).sort(), ['config.json', 'static']);
  assert.equal(config.routes.at(-1).dest, '/404.html');
  assert.match(await readFile(join(outputDir, 'static', '404.html'), 'utf8'), /<a href="https:\/\/amontlabs\.com\/legal">Legal</);
  for (const host of ['www.ravine.sh']) {
    const rule = config.routes.find((r) => r.status === 308 && r.has?.some((h) => h.type === 'host' && h.value === host));
    assert.ok(rule, `308 redirect for ${host}`);
    assert.equal(rule.headers.Location, 'https://ravine.sh/$1');
  }
});

test('a prerender that cannot place the markup fails, and leaves the page as it was', async () => {
  const broken = join(dir, 'broken');
  await cp(dist, broken, { recursive: true });
  const page = join(broken, 'workshop', 'index.html');
  await writeFile(page, '<!doctype html><title>Workshop</title><main></main>');
  await assert.rejects(run(process.execPath, [join(website, 'scripts', 'prerender.mjs'), broken], { cwd: website, env }), /must hold/);
  assert.equal(await readFile(page, 'utf8'), '<!doctype html><title>Workshop</title><main></main>');
});

test('identical Workshop builds keep asset names stable, and a notes-only change invalidates the referenced assets', async () => {
  const entryAssets = (pageHtml) => [...pageHtml.matchAll(/(?:src|href)="(\/assets\/[^"]+)"/g)].map((m) => m[1]).sort();

  const distSame = join(dir, 'dist-same');
  await run(process.execPath, [vite, 'build', '--logLevel', 'error', '--outDir', distSame], { cwd: website, env });
  const htmlSame = await readFile(join(distSame, 'workshop', 'index.html'), 'utf8');
  assert.deepEqual(entryAssets(htmlSame), entryAssets(html));

  const mutatedPlan = join(dir, 'sample-mutated');
  await cp(sample, mutatedPlan, { recursive: true });
  const notePath = join(mutatedPlan, 'engine', 'features', 'start-computer.md');
  const prevNote = await readFile(notePath, 'utf8');
  await writeFile(notePath, `${prevNote}\nCache-busting test note.\n`);

  const distMutated = join(dir, 'dist-mutated');
  const envMutated = { ...process.env, WORKSHOP_PLAN: mutatedPlan };
  await run(process.execPath, [vite, 'build', '--logLevel', 'error', '--outDir', distMutated], { cwd: website, env: envMutated });
  const htmlMutated = await readFile(join(distMutated, 'workshop', 'index.html'), 'utf8');
  assert.notDeepEqual(entryAssets(htmlMutated), entryAssets(html));
  const assetsOrig = (await readdir(join(dist, 'assets'))).filter((n) => n.includes('workshop-notes')).sort();
  const assetsMutated = (await readdir(join(distMutated, 'assets'))).filter((n) => n.includes('workshop-notes')).sort();
  assert.ok(assetsOrig.length > 0 && assetsMutated.length > 0);
  assert.notDeepEqual(assetsMutated, assetsOrig);
});
