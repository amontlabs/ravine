import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { after, test } from 'node:test';
import { fileURLToPath } from 'node:url';

const COMMON = fileURLToPath(new URL('./common.sh', import.meta.url));
const tmp = mkdtempSync(join(tmpdir(), 'ravine common '));
after(() => rmSync(tmp, { recursive: true, force: true }));

const HOUR = 3600;
const DAY = 24 * HOUR;

/** Writes `rel` under `root` and sets it and its folder `age` seconds back. */
function entry(root, rel, age, bytes = 16) {
  const path = join(root, rel);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, Buffer.alloc(bytes));
  const when = new Date(Date.now() - age * 1000);
  utimesSync(path, when, when);
  if (dirname(rel).includes('/')) utimesSync(dirname(path), when, when);
}

/** Runs `script` in a shell that sourced common.sh and sees one program run: `running`, or none. */
function shell(script, env = {}, running = '') {
  const run = spawnSync('bash', ['-c', `source "$0"; pgrep() { [ "$2" = "${running}" ]; }; ${script}`, COMMON], {
    encoding: 'utf8',
    env: { PATH: process.env.PATH, HOME: tmp, RAVINE_NO_TRAPS: '1', ...env },
  });
  assert.equal(run.status, 0, run.stderr);
  return run.stdout;
}

const prune = (cache, maxMb) => shell(`prune_zig_cache "${cache}"`, { RAVINE_ZIG_CACHE_MAX_MB: String(maxMb) });

// A Zig manifest (`h/`) names outputs under `o/` that nothing outside Zig can tell, and Zig fails
// on a manifest whose output is gone instead of building it again.
test('pruning an old Zig cache keeps every output a surviving manifest may name', () => {
  const cache = join(tmp, 'age cache');
  entry(cache, 'o/unchanged-module/test', 30 * DAY);
  entry(cache, 'h/read-yesterday', DAY);
  entry(cache, 'h/last-month', 30 * DAY);
  entry(cache, 'tmp/abandoned', 30 * DAY);
  entry(cache, 'z/old-zir', 30 * DAY);
  prune(cache, 1024);
  assert.ok(existsSync(join(cache, 'o/unchanged-module/test')), 'the output of a surviving manifest went');
  assert.deepEqual(readdirSync(join(cache, 'h')), ['read-yesterday']);
  assert.deepEqual(readdirSync(join(cache, 'tmp')), []);
  assert.deepEqual(readdirSync(join(cache, 'z')), []);
});

// While tests run, the compiler is gone and only `zig build` itself is left, as `maker`.
test('a Zig cache is not pruned while a build runs, nor while that build runs its tests', () => {
  const cache = join(tmp, 'busy cache');
  for (const running of ['zig', 'maker']) {
    entry(cache, 'o/old/exe', 3 * HOUR, 2 * 1024 * 1024);
    entry(cache, 'h/old', 3 * HOUR - 60);
    shell(`prune_zig_cache "${cache}"`, { RAVINE_ZIG_CACHE_MAX_MB: '1' }, running);
    assert.ok(existsSync(join(cache, 'o/old/exe')) && existsSync(join(cache, 'h/old')), running);
  }
});

test('pruning a Zig cache over its size leaves no manifest beside the outputs it removed', () => {
  const cache = join(tmp, 'size cache');
  entry(cache, 'o/old/exe', 3 * HOUR, 2 * 1024 * 1024);
  entry(cache, 'h/old', 3 * HOUR - 60);
  entry(cache, 'h/just-written', 60);
  entry(cache, 'o/just-built/exe', 60);
  prune(cache, 1);
  assert.deepEqual(readdirSync(join(cache, 'o')), ['just-built'], 'an output of the last hour stays');
  assert.deepEqual(readdirSync(join(cache, 'h')), [], 'a manifest may name the removed output');
});

test('a Zig cache within its size keeps its manifests', () => {
  const cache = join(tmp, 'small cache');
  entry(cache, 'o/old/exe', 3 * HOUR);
  entry(cache, 'h/old', 3 * HOUR - 60);
  prune(cache, 1024);
  assert.ok(existsSync(join(cache, 'o/old/exe')));
  assert.ok(existsSync(join(cache, 'h/old')));
});

test('the gate runs with no variable that narrows a test or has it write what it compares', () => {
  const names = ['RAVINE_OOM_STEPS', 'RAVINE_WRITE_FIXTURES', 'RAVINE_WRITE_RECORD_FIXTURE'];
  const env = Object.fromEntries(names.map((name) => [name, '1']));
  assert.deepEqual(
    shell(`env | grep -oE '^(${names.join('|')})' || true`, env).split('\n').filter(Boolean),
    [],
  );
});
