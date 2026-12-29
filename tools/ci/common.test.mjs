import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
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

const bin = join(tmp, 'bin');
mkdirSync(bin);
writeFileSync(
  join(bin, 'pgrep'),
  `#!/bin/sh
asked=$(($(cat "$ASKED" 2>/dev/null || echo 0) + 1)); echo "$asked" >"$ASKED"
[ "$2" = "$RUNNING" ] && [ "$asked" -gt "$RUNNING_AFTER" ]
`,
  { mode: 0o755 },
);

/**
 * Runs `script` in a shell that sourced common.sh and sees one program run: `running`, or none. It
 * runs from the start, or from the first time that is asked after `after` times.
 */
function shell(script, env = {}, running = '', after = 0) {
  const asked = join(tmp, 'asked');
  rmSync(asked, { force: true });
  const run = spawnSync('bash', ['-c', `source "$0"; ${script}`, COMMON], {
    encoding: 'utf8',
    env: { PATH: `${bin}:${process.env.PATH}`, HOME: tmp, RAVINE_NO_TRAPS: '1', ASKED: asked, RUNNING: running, RUNNING_AFTER: String(after), ...env },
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

// Each look asks for two programs, zig and maker, and two looks come before the cache is read.
test('a build that starts while a Zig cache is pruned finds every output its manifests name', () => {
  for (const [name, looked] of [['while the cache is read', 2], ['while its manifests go', 3]]) {
    const cache = join(tmp, `cache ${name}`);
    entry(cache, 'o/old/exe', 3 * HOUR, 2 * 1024 * 1024);
    entry(cache, 'h/old', 3 * HOUR - 60);
    shell(`prune_zig_cache "${cache}"`, { RAVINE_ZIG_CACHE_MAX_MB: '1' }, 'zig', looked * 2);
    assert.ok(existsSync(join(cache, 'o/old/exe')), `a build that starts ${name} lost an output`);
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

/**
 * A checkout that holds check.sh and, faked, what its acceptance part runs: `vm/stage.sh --check`
 * takes a folder whose mark is this checkout's `vm/tree`, and zig writes what it was given to `ran`.
 */
function acceptanceTree(name) {
  const root = join(tmp, name);
  cpSync(dirname(COMMON), join(root, 'tools/ci'), { recursive: true });
  for (const dir of ['app/.vm-out', 'bin', 'engine/zig-out/bin', 'home', 'vm']) mkdirSync(join(root, dir), { recursive: true });
  const program = (rel, body) => {
    writeFileSync(join(root, rel), `#!/bin/bash\n${body}\n`);
    chmodSync(join(root, rel), 0o755);
  };
  for (const file of ['Image', 'libkrun.dylib', 'gvproxy']) program(`app/.vm-out/${file}`, 'exit 0');
  program('bin/uname', '[ "${1:-}" = -s ] && echo Darwin || /usr/bin/uname "$@"');
  program('bin/codesign', 'exit 0');
  program(
    'bin/zig',
    `[ "$1" != version ] || { echo 0.17.1; exit 0; }
[[ " $* " != *" acceptance "* ]] || env | grep '^RAVINE_\\(KERNEL\\|LIBKRUN\\|GVPROXY\\)=' | sort >"${root}/ran"`,
  );
  program(
    'vm/stage.sh',
    `[ "$1 $2 $3 $4" = "--target darwin-arm64 --check --out" ] || exit 64
cmp -s "$5/tree" "${root}/vm/tree" || { echo "$5 does not match" >&2; exit 1; }`,
  );
  writeFileSync(join(root, 'tools/ci/verify-checks.mjs'), '');
  writeFileSync(join(root, 'vm/tree'), 'new');
  return {
    staged: (tree) => writeFileSync(join(root, 'app/.vm-out/tree'), tree),
    vm: join(root, 'app/.vm-out'),
    run(env = {}) {
      rmSync(join(root, 'ran'), { force: true });
      const run = spawnSync('bash', [join(root, 'tools/ci/check.sh'), 'acceptance'], {
        encoding: 'utf8',
        env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, HOME: join(root, 'home'), CI: '1', ...env },
      });
      const ran = existsSync(join(root, 'ran')) ? readFileSync(join(root, 'ran'), 'utf8') : null;
      return { status: run.status, said: run.stdout + run.stderr, ran };
    },
  };
}

test('the acceptance check refuses a kernel, libkrun and gvproxy that are not of this tree', () => {
  const tree = acceptanceTree('acceptance tree');
  tree.staged('old');
  const old = tree.run();
  assert.equal(old.status, 1, old.said);
  assert.match(old.said, /does not match/);
  assert.equal(old.ran, null, 'the scenarios ran on another tree\'s programs');

  tree.staged('new');
  const now = tree.run();
  assert.equal(now.status, 0, now.said);
  assert.equal(now.ran, `RAVINE_GVPROXY=${tree.vm}/gvproxy\nRAVINE_KERNEL=${tree.vm}/Image\nRAVINE_LIBKRUN=${tree.vm}/libkrun.dylib\n`);
});

test('the acceptance check takes a program named by hand, and says what comes from another tree beside it', () => {
  const tree = acceptanceTree('acceptance by hand');
  tree.staged('old');
  const own = tree.run({ RAVINE_GVPROXY: '/built/gvproxy' });
  assert.equal(own.status, 0, own.said);
  assert.match(own.ran, /^RAVINE_GVPROXY=\/built\/gvproxy$/m);
  assert.match(own.said, /does not match/);
  const all = tree.run({ RAVINE_GVPROXY: '/built/gvproxy', RAVINE_KERNEL: '/built/Image', RAVINE_LIBKRUN: '/built/libkrun.dylib' });
  assert.equal(all.status, 0, all.said);
  assert.doesNotMatch(all.said, /does not match/);
});

test('the Blood gate refuses partial, empty and missing suites before building', () => {
  const root = join(tmp, 'blood suites');
  cpSync(dirname(COMMON), join(root, 'tools/ci'), { recursive: true });
  const dir = join(root, 'ui-blood/src');
  mkdirSync(dir, { recursive: true });
  mkdirSync(join(root, 'bin'));
  writeFileSync(join(root, 'bin/uname'), '#!/bin/sh\necho Darwin\n', { mode: 0o755 });
  for (let n = 1; n <= 14; n++) writeFileSync(join(dir, `case${n}_tests.blood`), 'test');
  const git = (...args) => assert.equal(spawnSync('git', args, { cwd: root }).status, 0);
  git('init', '-q');
  git('add', 'ui-blood');
  const reject = (shard, reason, ci = '') => {
    const run = spawnSync('bash', [join(root, 'tools/ci/check.sh'), 'blood-tests'], {
      env: { HOME: root, PATH: `${root}/bin:${process.env.PATH}`, BLOOD_TEST_SHARD: shard, CI: ci },
      encoding: 'utf8',
    });
    assert.equal(run.status, 1);
    assert.match(run.stdout + run.stderr, reason);
  };
  reject('1/2', /unexpected BLOOD_TEST_SHARD/, 'true');
  for (const shard of ['0/2', '1/0', '2/1', '1/15', '1/99999999999999999999', '1/2x']) {
    reject(shard, /invalid BLOOD_TEST_SHARD/);
  }
  const suite = join(dir, 'case1_tests.blood');
  writeFileSync(suite, '');
  reject('', /empty suite/);
  rmSync(suite);
  reject('', /missing tracked suite/);
});
