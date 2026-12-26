import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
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
