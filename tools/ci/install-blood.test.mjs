import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, dirname, isAbsolute, join } from 'node:path';
import { after, test } from 'node:test';
import { fileURLToPath } from 'node:url';

const SCRIPT = fileURLToPath(new URL('./install-blood.sh', import.meta.url));
const REPO_ROOT = realpathSync(fileURLToPath(new URL('../..', import.meta.url)));

const tmp = realpathSync(mkdtempSync(join(tmpdir(), 'ravine-install-blood-test-')));
after(() => rmSync(tmp, { recursive: true, force: true }));

const REQUIRED_LICENSES = ['LICENSE', 'THIRD-PARTY-NOTICES.md', 'UNICODE-LICENSE.txt'];
const REQUIRED_FORK_FILES = [
  'pkg/ui/ui_clips.h',
  'pkg/ui/mac/ui_abi.h',
  'pkg/ui/mac/shell_mac.m',
  'pkg/ui/mac/metal_mac.m',
  'pkg/ui/mac/a11y_mac.m',
];

function cleanEnv(extra = {}) {
  const env = { ...process.env };
  for (const key of [
    'BLOOD',
    'BLOOD_FORK_SRC',
    'BLOOD_FORK_URL',
    'BLOOD_ARCHIVE_URL',
    'BLOOD_ARCHIVE_SHA256',
    'BLOOD_ARCHIVE_CACHE',
    'RUNNER_TOOL_CACHE',
    'GITHUB_PATH',
    'GITHUB_ENV',
  ]) {
    delete env[key];
  }
  return { ...env, ...extra };
}

function makeFakeCompiler(dir, versionLine, omitLicense = null) {
  mkdirSync(dir, { recursive: true });
  const bin = join(dir, 'blood');
  writeFileSync(bin, `#!/usr/bin/env sh\nif [ "\${1:-}" = "--version" ]; then printf '%s\\n' ${JSON.stringify(versionLine)}; exit 0; fi\nexit 0\n`);
  chmodSync(bin, 0o755);
  for (const lic of REQUIRED_LICENSES) {
    if (lic === omitLicense) continue;
    writeFileSync(join(dir, lic), `license: ${lic}\n`);
  }
  return bin;
}

function makeFakeForkRepo(dir) {
  for (const rel of REQUIRED_FORK_FILES) {
    const full = join(dir, rel);
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, `// stub ${rel}\n`);
  }
  const gitEnv = {
    ...process.env,
    GIT_AUTHOR_NAME: 'Test',
    GIT_AUTHOR_EMAIL: 'test@example.com',
    GIT_COMMITTER_NAME: 'Test',
    GIT_COMMITTER_EMAIL: 'test@example.com',
    GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_CONFIG_SYSTEM: '/dev/null',
  };
  const git = (...args) =>
    execFileSync('git', ['-C', dir, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], env: gitEnv }).trim();
  git('init', '-q', '-b', 'main');
  git('add', '-A');
  git('commit', '-q', '-m', 'feat: pinned fork commit');
  const pinnedCommit = git('rev-parse', 'HEAD');
  git('tag', '-a', 'ravine-v0.0.22-r2', '-m', 'pinned');
  writeFileSync(join(dir, 'pkg/ui/ui_clips.h'), '// unpinned tip\n');
  git('add', '-A');
  git('commit', '-q', '-m', 'feat: newer commit');
  const newerCommit = git('rev-parse', 'HEAD');
  return { pinnedCommit, newerCommit };
}

test('install-blood.sh --self-test passes hermetically even with polluted Blood env vars', () => {
  const res = spawnSync('bash', [SCRIPT, '--self-test'], {
    encoding: 'utf8',
    env: cleanEnv({
      BLOOD: '/nonexistent/blood',
      BLOOD_FORK_SRC: '/nonexistent/fork',
      RUNNER_TOOL_CACHE: '/nonexistent/cache',
    }),
  });
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stdout, /install-blood\.sh --self-test: ok/);
});

test('install-blood.sh caches fork under RUNNER_TOOL_CACHE, writes GITHUB_PATH/GITHUB_ENV, and rejects mismatches', () => {
  const caseDir = join(tmp, 'runner-cache');
  const toolCache = join(caseDir, 'tool-cache');
  const forkRemote = join(caseDir, 'remote-fork');
  const { pinnedCommit, newerCommit } = makeFakeForkRepo(forkRemote);
  assert.notEqual(pinnedCommit, newerCommit);

  const pinPath = join(caseDir, 'PIN');
  writeFileSync(
    pinPath,
    [
      'BLOOD_TOOLCHAIN_VERSION=0.0.22',
      'BLOOD_FORK_REPO=amontlabs/blood',
      'BLOOD_UPSTREAM_TAG=v0.0.22',
      'BLOOD_FORK_TAG=ravine-v0.0.22-r2',
      `BLOOD_FORK_COMMIT=${pinnedCommit}`,
    ].join('\n') + '\n',
  );

  // Place compiler directly inside RUNNER_TOOL_CACHE/blood-0.0.22 so default cache resolution finds it.
  const cachedCompilerDir = join(toolCache, 'blood-0.0.22');
  const cachedBin = makeFakeCompiler(cachedCompilerDir, 'blood 0.0.22 (#609f4152, store vintage #97d9c993)');

  const githubPath = join(caseDir, 'github-path');
  const githubEnv = join(caseDir, 'github-env');
  writeFileSync(githubPath, '');
  writeFileSync(githubEnv, '');

  const run = spawnSync('bash', [SCRIPT, '--pin', pinPath, '--fork-remote', forkRemote], {
    encoding: 'utf8',
    env: cleanEnv({
      RUNNER_TOOL_CACHE: toolCache,
      GITHUB_PATH: githubPath,
      GITHUB_ENV: githubEnv,
    }),
  });
  assert.equal(run.status, 0, run.stderr);

  const expectedForkDir = join(toolCache, `blood-fork-${pinnedCommit}`);
  assert.equal(existsSync(join(expectedForkDir, 'pkg/ui/mac/shell_mac.m')), true);
  assert.equal(readFileSync(githubPath, 'utf8'), `${cachedCompilerDir}\n`);
  assert.equal(
    readFileSync(githubEnv, 'utf8'),
    `BLOOD=${cachedBin}\nBLOOD_FORK_SRC=${expectedForkDir}\n`,
  );

  // Re-verifying with --verify succeeds without network/remote.
  const verifyOk = spawnSync('bash', [SCRIPT, '--verify', '--require-fork', '--pin', pinPath], {
    encoding: 'utf8',
    env: cleanEnv({ RUNNER_TOOL_CACHE: toolCache }),
  });
  assert.equal(verifyOk.status, 0, verifyOk.stderr);

  const link = join(caseDir, 'linked-compiler');
  symlinkSync(cachedBin, link);
  const linked = spawnSync('bash', [SCRIPT, '--verify', '--compiler-only', '--print-blood', '--pin', pinPath, '--blood', link],
    { encoding: 'utf8', env: cleanEnv() });
  assert.equal(linked.status, 0, linked.stderr);
  assert.equal(linked.stdout.trim(), cachedBin);

  const fork = (...args) => spawnSync('bash', [SCRIPT, '--fork-only', '--pin', pinPath, '--cache-dir', toolCache,
    '--print-fork', ...args], { encoding: 'utf8', env: cleanEnv() });
  writeFileSync(join(expectedForkDir, 'untracked'), 'allowed');
  assert.equal(fork('--verify').status, 0);
  writeFileSync(join(expectedForkDir, REQUIRED_FORK_FILES[0]), 'dirty');
  assert.match(fork('--verify').stderr, /tracked changes/);
  const offline = fork('--fork-remote', join(caseDir, 'missing'));
  assert.notEqual(offline.status, 0);
  assert.equal(offline.stdout, '');
  assert.match(offline.stderr, /failed to fetch/);
  assert.equal(fork('--fork-remote', forkRemote).status, 0);

  // Explicit BLOOD_FORK_SRC pointing at newer unpinned commit fails closed.
  const verifyBadFork = spawnSync('bash', [SCRIPT, '--verify', '--pin', pinPath], {
    encoding: 'utf8',
    env: cleanEnv({ RUNNER_TOOL_CACHE: toolCache, BLOOD_FORK_SRC: forkRemote }),
  });
  assert.notEqual(verifyBadFork.status, 0);
  assert.match(verifyBadFork.stderr, /commit mismatch/);

  // Missing UNICODE-LICENSE.txt fails closed.
  const badLicBin = makeFakeCompiler(
    join(caseDir, 'bad-lic'),
    'blood 0.0.22 (#609f4152, store vintage #97d9c993)',
    'UNICODE-LICENSE.txt',
  );
  const verifyBadLic = spawnSync('bash', [SCRIPT, '--verify', '--pin', pinPath, '--blood', badLicBin], {
    encoding: 'utf8',
    env: cleanEnv({ RUNNER_TOOL_CACHE: toolCache }),
  });
  assert.notEqual(verifyBadLic.status, 0);
  assert.match(verifyBadLic.stderr, /UNICODE-LICENSE\.txt/);
});

test('install-blood.sh parses real repository ui-blood/PIN cleanly', () => {
  const realPin = join(REPO_ROOT, 'ui-blood/PIN');
  const pinText = readFileSync(realPin, 'utf8');
  const version = pinText.match(/^BLOOD_TOOLCHAIN_VERSION=(.+)$/m)?.[1]?.trim();
  assert.ok(version, 'ui-blood/PIN must define BLOOD_TOOLCHAIN_VERSION');

  const fakeDir = join(tmp, 'real-pin-fake-tc');
  const fakeBin = makeFakeCompiler(fakeDir, `blood ${version} (#deadbeef, store vintage #cafebabe)`);
  const res = spawnSync('bash', [SCRIPT, '--verify', '--compiler-only', '--blood', fakeBin], {
    encoding: 'utf8',
    env: cleanEnv({ RUNNER_TOOL_CACHE: join(tmp, 'empty-cache') }),
  });
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stdout, new RegExp(`Blood ${version.replaceAll('.', '\\.')}`));
});

test('install-blood.sh canonicalizes relative --cache-dir and RUNNER_TOOL_CACHE for compiler and fork', () => {
  const caseDir = join(tmp, 'relative-cache');
  const forkRemote = join(caseDir, 'remote-fork');
  const { pinnedCommit } = makeFakeForkRepo(forkRemote);
  const pinPath = join(caseDir, 'PIN');
  writeFileSync(
    pinPath,
    [
      'BLOOD_TOOLCHAIN_VERSION=0.0.22',
      'BLOOD_FORK_REPO=amontlabs/blood',
      'BLOOD_UPSTREAM_TAG=v0.0.22',
      'BLOOD_FORK_TAG=ravine-v0.0.22-r2',
      `BLOOD_FORK_COMMIT=${pinnedCommit}`,
    ].join('\n') + '\n',
  );

  const absCache = join(caseDir, 'rel-cache');
  const absCompilerDir = join(absCache, 'blood-0.0.22');
  const absCompilerBin = makeFakeCompiler(absCompilerDir, 'blood 0.0.22 (#609f4152, store vintage #97d9c993)');

  // 1. Relative `--cache-dir ./rel-cache` prints canonical absolute compiler path.
  const printedBlood = spawnSync('bash', [SCRIPT, '--verify', '--compiler-only', '--pin', pinPath, '--cache-dir', './rel-cache', '--print-blood'], {
    cwd: caseDir,
    encoding: 'utf8',
    env: cleanEnv(),
  });
  assert.equal(printedBlood.status, 0, printedBlood.stderr);
  assert.equal(printedBlood.stdout.trim(), absCompilerBin);
  assert.equal(isAbsolute(printedBlood.stdout.trim()), true);

  // 2. Relative `RUNNER_TOOL_CACHE=./rel-cache` writes canonical absolute paths to GITHUB_PATH and GITHUB_ENV.
  const githubPath = join(caseDir, 'github-path');
  const githubEnv = join(caseDir, 'github-env');
  writeFileSync(githubPath, '');
  writeFileSync(githubEnv, '');
  const run = spawnSync('bash', [SCRIPT, '--pin', pinPath, '--fork-remote', forkRemote], {
    cwd: caseDir,
    encoding: 'utf8',
    env: cleanEnv({
      RUNNER_TOOL_CACHE: './rel-cache',
      GITHUB_PATH: githubPath,
      GITHUB_ENV: githubEnv,
    }),
  });
  assert.equal(run.status, 0, run.stderr);
  const absForkDir = join(absCache, `blood-fork-${pinnedCommit}`);
  assert.equal(readFileSync(githubPath, 'utf8'), `${absCompilerDir}\n`);
  assert.equal(
    readFileSync(githubEnv, 'utf8'),
    `BLOOD=${absCompilerBin}\nBLOOD_FORK_SRC=${absForkDir}\n`,
  );
});

test('the installer recovers orphan locks, records its caller PID and stops before git when mktemp fails', () => {
  const dir = join(tmp, 'lock failure');
  const pin = join(REPO_ROOT, 'ui-blood/PIN');
  const sha = readFileSync(pin, 'utf8').match(/^BLOOD_FORK_COMMIT=(.+)$/m)[1];
  const lock = join(dir, `blood-fork-${sha}.lock`);
  mkdirSync(lock, { recursive: true });
  utimesSync(lock, 1, 1);
  writeFileSync(join(dir, 'mktemp'), '#!/bin/sh\ncat "$LOCK/pid" >"$OWNER"\nexit 1\n', { mode: 0o755 });
  writeFileSync(join(dir, 'git'), '#!/bin/sh\ntouch "$RAN"\nexit 1\n', { mode: 0o755 });
  const env = cleanEnv({
    PATH: `${dir}${delimiter}${process.env.PATH}`, LOCK: lock, OWNER: join(dir, 'owner'), RAN: join(dir, 'ran'),
  });
  const args = [SCRIPT, '--fork-only', '--cache-dir', dir, '--print-fork'];
  const run = () => spawnSync('bash', args, { env, encoding: 'utf8', timeout: 8000 });
  const failed = run();
  assert.equal(failed.status, 1, failed.stderr);
  assert.match(failed.stderr, /cannot create temporary directory/);
  assert.equal(Number(readFileSync(env.OWNER, 'utf8')), failed.pid);
  assert.equal(existsSync(env.RAN), false);
  assert.equal(existsSync(lock), false);
  writeFileSync(lock, 'blocked');
  const blocked = run();
  assert.equal(blocked.status, 1, blocked.stderr);
  assert.match(blocked.stderr, /cannot create lock/);
});

test('install-blood.sh atomically locks concurrent fork & archive installs without nesting or displacing valid dirs', async () => {
  const caseDir = join(tmp, 'atomic-concurrency');
  const forkRemote = join(caseDir, 'remote-fork');
  const { pinnedCommit } = makeFakeForkRepo(forkRemote);
  const pinPath = join(caseDir, 'PIN');
  writeFileSync(
    pinPath,
    [
      'BLOOD_TOOLCHAIN_VERSION=0.0.22',
      'BLOOD_FORK_REPO=amontlabs/blood',
      'BLOOD_UPSTREAM_TAG=v0.0.22',
      'BLOOD_FORK_TAG=ravine-v0.0.22-r2',
      `BLOOD_FORK_COMMIT=${pinnedCommit}`,
    ].join('\n') + '\n',
  );

  const runAsync = (args, env, cwd = caseDir) =>
    new Promise((resolvePromise) => {
      const child = spawn('bash', [SCRIPT, ...args], { cwd, env, stdio: ['ignore', 'pipe', 'pipe'] });
      let stdout = '';
      let stderr = '';
      child.stdout.on('data', (d) => { stdout += d.toString(); });
      child.stderr.on('data', (d) => { stderr += d.toString(); });
      child.on('close', (status) => resolvePromise({ status, stdout, stderr }));
    });

  // 1. Concurrent fork fetches against an empty cache: all succeed, zero nesting, zero lock/temp leftovers.
  const emptyCache = join(caseDir, 'concurrent-empty-cache');
  const results = await Promise.all(
    Array.from({ length: 4 }, () =>
      runAsync(['--fork-only', '--pin', pinPath, '--fork-remote', forkRemote, '--cache-dir', emptyCache, '--print-fork'], cleanEnv()),
    ),
  );
  const expectedForkDir = join(emptyCache, `blood-fork-${pinnedCommit}`);
  for (const res of results) {
    assert.equal(res.status, 0, res.stderr);
    assert.equal(res.stdout.trim(), expectedForkDir);
  }
  const cacheEntries = readdirSync(emptyCache);
  assert.deepEqual(cacheEntries, [`blood-fork-${pinnedCommit}`], `unexpected cache leftovers: ${cacheEntries.join(', ')}`);
  const forkEntries = readdirSync(expectedForkDir);
  assert.equal(
    forkEntries.some((name) => name.startsWith('.blood-fork-fetch')),
    false,
    `nested temp dir found inside target fork dir: ${forkEntries.join(', ')}`,
  );

  // 2. Pre-existing valid target directory is NEVER rm -rf'd or replaced (inode preserved).
  const beforeIno = statSync(expectedForkDir).ino;
  const reuse = spawnSync('bash', [SCRIPT, '--fork-only', '--pin', pinPath, '--fork-remote', forkRemote, '--cache-dir', emptyCache, '--print-fork'], {
    encoding: 'utf8',
    env: cleanEnv(),
  });
  assert.equal(reuse.status, 0, reuse.stderr);
  assert.equal(statSync(expectedForkDir).ino, beforeIno, 'valid fork cache dir must not be replaced');

  // 3. Pre-existing corrupt managed fork directory is cleanly replaced without nesting.
  const corruptCache = join(caseDir, 'corrupt-cache');
  const corruptTarget = join(corruptCache, `blood-fork-${pinnedCommit}`);
  mkdirSync(corruptTarget, { recursive: true });
  writeFileSync(join(corruptTarget, 'junk.txt'), 'corrupt\n');
  const healed = spawnSync('bash', [SCRIPT, '--fork-only', '--pin', pinPath, '--fork-remote', forkRemote, '--cache-dir', corruptCache, '--print-fork'], {
    encoding: 'utf8',
    env: cleanEnv(),
  });
  assert.equal(healed.status, 0, healed.stderr);
  assert.equal(healed.stdout.trim(), corruptTarget);
  assert.equal(existsSync(join(corruptTarget, 'junk.txt')), false);
  assert.equal(existsSync(join(corruptTarget, 'pkg/ui/mac/shell_mac.m')), true);
  assert.deepEqual(readdirSync(corruptCache), [`blood-fork-${pinnedCommit}`]);

  // 4. Concurrent archive compiler installs via fake curl: atomic placement, canonical path, no nesting, valid dir preserved.
  const stageDir = join(caseDir, 'archive-stage');
  makeFakeCompiler(join(stageDir, 'blood-0.0.22'), 'blood 0.0.22 (#609f4152, store vintage #97d9c993)');
  const tarball = join(caseDir, 'blood-0.0.22.tar.gz');
  execFileSync('tar', ['-czf', tarball, '-C', stageDir, 'blood-0.0.22']);
  const tarSha = createHash('sha256').update(readFileSync(tarball)).digest('hex');

  const fakeBinDir = join(caseDir, 'fake-bin');
  mkdirSync(fakeBinDir, { recursive: true });
  const fakeCurl = join(fakeBinDir, 'curl');
  writeFileSync(
    fakeCurl,
    `#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    *) shift ;;
  esac
done
cp ${JSON.stringify(tarball)} "$out"
`,
  );
  chmodSync(fakeCurl, 0o755);

  const archiveCacheRel = './archive-cache';
  const archiveCacheAbs = join(caseDir, 'archive-cache');
  const archives = join(caseDir, 'archives');
  const archiveEnv = cleanEnv({
    BLOOD_ARCHIVE_CACHE: archives,
    PATH: `${fakeBinDir}${delimiter}${process.env.PATH}`,
    BLOOD_ARCHIVE_URL: 'https://blood.example/blood-0.0.22.tar.gz',
    BLOOD_ARCHIVE_SHA256: tarSha,
  });
  const archResults = await Promise.all(
    Array.from({ length: 3 }, () =>
      runAsync(['--compiler-only', '--pin', pinPath, '--cache-dir', archiveCacheRel, '--print-blood'], archiveEnv, caseDir),
    ),
  );
  const expectedBloodBin = join(archiveCacheAbs, 'blood-0.0.22/blood');
  for (const res of archResults) {
    assert.equal(res.status, 0, res.stderr);
    assert.equal(res.stdout.trim(), expectedBloodBin);
    assert.equal(isAbsolute(res.stdout.trim()), true);
  }
  assert.deepEqual(readdirSync(archiveCacheAbs), ['blood-0.0.22']);
  assert.equal(existsSync(join(archiveCacheAbs, 'blood-0.0.22/blood-0.0.22')), false, 'must never nest blood-0.0.22 inside blood-0.0.22');

  // Each runner starts without an unpacked toolchain. A warm cache must work offline,
  // and a different but valid tarball must never be unpacked in place of the pinned one.
  const restore = cache => spawnSync('bash', [
    SCRIPT, '--compiler-only', '--pin', pinPath, '--cache-dir', join(caseDir, cache), '--print-blood',
  ], { env: archiveEnv, encoding: 'utf8' });
  assert.deepEqual(readFileSync(join(archives, tarSha)), readFileSync(tarball));
  writeFileSync(fakeCurl, '#!/bin/sh\nexit 1\n');
  const warm = restore('warm');
  assert.equal(warm.status, 0, warm.stderr);
  rmSync(join(caseDir, 'warm/blood-0.0.22/LICENSE'));
  const repaired = restore('warm');
  assert.equal(repaired.status, 0, repaired.stderr);
  assert.ok(existsSync(join(caseDir, 'warm/blood-0.0.22/LICENSE')));

  // A tar implementation can leave a complete-looking binary behind and still fail.
  writeFileSync(join(fakeBinDir, 'tar'), '#!/bin/sh\n/usr/bin/tar "$@"\nexit 2\n', { mode: 0o755 });
  assert.notEqual(restore('partial').status, 0);
  assert.deepEqual(readdirSync(join(caseDir, 'partial')), []);
  rmSync(join(fakeBinDir, 'tar'));

  writeFileSync(join(stageDir, 'blood-0.0.22', 'LICENSE'), 'changed\n');
  execFileSync('tar', ['-czf', join(archives, tarSha), '-C', stageDir, 'blood-0.0.22']);
  const tampered = restore('tampered');
  assert.equal(tampered.status, 1);
  assert.match(tampered.stderr, /failed to download/);
  assert.equal(existsSync(join(caseDir, 'tampered/blood-0.0.22/blood')), false);
});

test('main and linked worktrees share verified Blood tools without overriding explicit paths or caches', () => {
  const root = join(tmp, 'main checkout');
  const linked = join(tmp, 'elsewhere', 'linked');
  const tools = join(root, '.worktrees');
  const compiler = makeFakeCompiler(join(tools, 'toolchain/blood-0.0.22'), 'blood 0.0.22 (local)');
  const fork = join(tools, 'blood-fork');
  const { pinnedCommit, newerCommit } = makeFakeForkRepo(fork);
  execFileSync('git', ['-C', fork, 'checkout', '-q', '--detach', pinnedCommit]);
  mkdirSync(join(root, 'tools/ci'), { recursive: true });
  mkdirSync(join(root, 'ui-blood'));
  writeFileSync(join(root, 'tools/ci/install-blood.sh'), readFileSync(SCRIPT));
  writeFileSync(join(root, 'ui-blood/PIN'), [
    'BLOOD_TOOLCHAIN_VERSION=0.0.22',
    'BLOOD_FORK_REPO=amontlabs/blood',
    'BLOOD_UPSTREAM_TAG=v0.0.22',
    'BLOOD_FORK_TAG=ravine-v0.0.22-r2',
    `BLOOD_FORK_COMMIT=${pinnedCommit}`,
  ].join('\n') + '\n');
  const git = (...args) => execFileSync('git', ['-C', root, ...args]);
  git('init', '-q');
  git('add', 'tools', 'ui-blood');
  git('-c', 'user.name=Test', '-c', 'user.email=test@example.com', 'commit', '-qm', 'test: fixture');
  git('worktree', 'add', '-q', '--detach', linked);
  const home = join(tmp, 'empty home');
  const verify = (dir, ...args) => spawnSync('bash', [join(dir, 'tools/ci/install-blood.sh'), '--verify', ...args], {
    cwd: tmp, env: { HOME: home, PATH: '/usr/bin:/bin' }, encoding: 'utf8',
  });
  for (const dir of [root, linked]) {
    const res = verify(dir, '--require-fork');
    assert.equal(res.status, 0, res.stderr);
    assert.ok(res.stdout.includes(compiler));
    assert.ok(res.stdout.includes(fork));
  }
  assert.equal(verify(linked, '--blood', join(tmp, 'missing')).status, 1);
  assert.equal(verify(linked, '--fork-only', '--fork-dir', join(tmp, 'missing')).status, 1);
  const cache = join(home, '.cache/ravine-tools');
  assert.equal(verify(linked, '--compiler-only', '--cache-dir', cache).status, 1);
  assert.equal(verify(linked, '--fork-only', '--cache-dir', cache).status, 1);
  const optional = ['--compiler-only', '--if-installed', '--print-blood', '--cache-dir', cache];
  const absent = verify(linked, ...optional);
  assert.equal(absent.status, 0, absent.stderr);
  assert.equal(absent.stdout, '');
  makeFakeCompiler(join(cache, 'blood-0.0.22'), 'blood 0.0.23 (wrong version)');
  assert.match(verify(linked, ...optional).stderr, /version mismatch/);
  const cached = makeFakeCompiler(join(cache, 'blood-0.0.22'), 'blood 0.0.22 (cached)');
  assert.equal(verify(linked, '--compiler-only', '--print-blood').stdout.trim(), cached);
  execFileSync('git', ['-C', fork, 'checkout', '-q', '--detach', newerCommit]);
  assert.match(verify(linked, '--fork-only').stderr, /commit mismatch/);
  const staged = spawnSync('bash', [join(linked, 'tools/ci/install-blood.sh'), '--fork-only', '--print-fork'], {
    cwd: tmp, env: { HOME: home, PATH: '/usr/bin:/bin', BLOOD_FORK_URL: join(tmp, 'offline') }, encoding: 'utf8',
  });
  assert.equal(staged.status, 0, staged.stderr);
  const head = dir => execFileSync('git', ['-C', dir, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
  assert.equal(head(staged.stdout.trim()), pinnedCommit);
  assert.equal(head(fork), newerCommit);
  assert.match(verify(linked, '--fork-only', '--fork-dir', fork).stderr, /commit mismatch/);
});
