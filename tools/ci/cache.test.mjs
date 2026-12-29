import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import os from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  ENGINE_SIMULATORS,
  MAX_CACHE_ENTRIES,
  SCOPES,
  batchGetCachedVerdicts,
  batchPutCachedVerdicts,
  computeEnginePlan,
  computeScopeKey,
  detectToolchain,
  getCachedVerdict,
  parseEngineBuildZig,
  parseGranularScope,
  putCachedVerdict,
  resolveExec,
  scanZigDirectives,
} from './cache.mjs';
import { classifyChangedFiles } from './ci-router.mjs';

const CACHE_CLI = fileURLToPath(new URL('./cache.mjs', import.meta.url));
const REPO_ROOT = fileURLToPath(new URL('../..', import.meta.url));
const GIT = resolveExec('git') ?? 'git';

const APP_OVERRIDE_KEYS = [
  'RAVINE_SIGN_IDENTITY',
  'RAVINE_ENGINE_PROVISIONPROFILE',
  'RAVINE_VERSION',
  'RAVINE_BUILD_NUMBER',
  'RAVINE_REQUIRE_VM_RUNTIME',
  'RAVINE_REQUIRE_LINUX_BUNDLE',
  'RAVINE_LINUX_BUNDLE_DIR',
  'RAVINE_SWIFT_BIN_DIR',
  'RAVINE_SKIP_HELPER_CODESIGN',
  'RAVINE_SKIP_ENGINE_LIB',
  'RAVINE_SKIP_SWIFT_BUILD',
];

function cleanEnv(overrides = {}) {
  const env = { ...process.env };
  delete env.RAVINE_NO_CACHE;
  delete env.WORKSHOP_PLAN;
  delete env.RAVINE_CHECK_CACHE_DIR;
  for (const key of APP_OVERRIDE_KEYS) delete env[key];
  for (const key of Object.keys(env)) {
    if (key.startsWith('RAVINE_BUNDLE_')) delete env[key];
  }
  return { ...env, ...overrides };
}

/** The folder the tests work in. */
const TMP = process.env.ATELIER_TMP?.trim() || os.tmpdir();

function makeTempRepo(fn) {
  const base = mkdtempSync(join(TMP, 'ravine-cache-test-'));
  const repo = join(base, 'repo');
  const cacheDir = join(base, 'cache');
  mkdirSync(repo, { recursive: true });
  mkdirSync(join(repo, 'tools/ci'), { recursive: true });
  mkdirSync(join(repo, 'app/Sources/RavineAppUI/DesignSystem'), { recursive: true });
  mkdirSync(join(repo, 'engine/entitlements'), { recursive: true });
  mkdirSync(join(repo, 'engine/src'), { recursive: true });
  mkdirSync(join(repo, 'engine/include'), { recursive: true });
  mkdirSync(join(repo, 'engine/test'), { recursive: true });
  mkdirSync(join(repo, 'extensions/anthropic'), { recursive: true });
  mkdirSync(join(repo, 'vm/image'), { recursive: true });
  mkdirSync(join(repo, 'website/src'), { recursive: true });
  mkdirSync(join(repo, 'plan'), { recursive: true });
  mkdirSync(join(repo, 'films'), { recursive: true });
  mkdirSync(join(repo, 'tools/plan'), { recursive: true });
  mkdirSync(join(repo, 'tools/workshop'), { recursive: true });

  writeFileSync(
    join(repo, '.gitignore'),
    'ignored.tmp\nengine/.zig-cache/\napp/.build/\napp/.vm-out/\napp/.linux-x86_64-out/\nwebsite/.env*\n',
  );
  writeFileSync(join(repo, 'README.md'), '# Ravine\nSee [engine](engine/src/main.zig).\n');
  writeFileSync(join(repo, 'app/Sources/RavineAppUI/DesignSystem/DesignConstants.swift'), '// swift\n');
  writeFileSync(join(repo, 'app/Package.swift'), '// pkg\n');
  writeFileSync(join(repo, 'engine/entitlements/ravine-helper.plist'), '<plist><dict/></plist>\n');
  writeFileSync(join(repo, 'engine/build.zig'), '// build\n');
  writeFileSync(join(repo, 'engine/build.zig.zon'), '// zon\n');
  writeFileSync(join(repo, 'engine/include/ravine_client.h'), '// header\n');
  writeFileSync(join(repo, 'engine/src/main.zig'), 'pub fn main() void {}\n');
  writeFileSync(join(repo, 'engine/test/e2e_engine.zig'), '// e2e\n');
  writeFileSync(join(repo, 'engine/test/support.zig'), '// support\n');
  writeFileSync(join(repo, 'extensions/anthropic/manifest.json'), '{}\n');
  writeFileSync(join(repo, 'vm/image/guest-setup.sh'), '#!/bin/sh\n');
  writeFileSync(join(repo, 'website/src/index.ts'), 'export const x = 1;\n');
  writeFileSync(join(repo, 'plan/README.md'), '# Plan\n');
  writeFileSync(
    join(repo, 'plan/properties.json'),
    JSON.stringify([{ id: 'sample-prop', at: ['engine/test/e2e_engine.zig::sample'] }], null, 2) + '\n',
  );
  writeFileSync(join(repo, 'tools/plan/bin.js'), '// plan\n');
  writeFileSync(join(repo, 'tools/workshop/bin.js'), '// workshop\n');
  writeFileSync(join(repo, 'tools/ci/check.sh'), '#!/bin/bash\n');
  writeFileSync(join(repo, 'tools/ci/common.sh'), '# common\n');
  writeFileSync(join(repo, 'tools/ci/cache.mjs'), '// cache\n');

  execFileSync(GIT, ['-C', repo, 'init', '-q'], { stdio: 'ignore' });
  execFileSync(GIT, ['-C', repo, 'add', '.'], { stdio: 'ignore' });

  try {
    return fn({ base, repo, cacheDir });
  } finally {
    rmSync(base, { recursive: true, force: true });
  }
}

const NODE_TC = { platform: 'Darwin arm64', node: 'v26.13.1' };
const ENGINE_TC = {
  platform: 'Darwin arm64',
  zigTarget: 'aarch64-macos.15.0',
  zig: '0.17.1',
  cc: 'Apple clang version 21.0.0',
  boundaryLibs: 'openssl=3.6.5;zstd=1.6.0;brotli=1.2.0;sdk=26.2',
};
const APP_TC = {
  ...ENGINE_TC,
  swift: 'Apple Swift version 6.4.2',
  xcodebuild: 'Xcode 27.2',
  perl: '5.034001',
  python3: 'Python 3.12.0',
  node: 'v26.13.1',
};
const BLOOD_LINUX_TC = {
  platform: 'Darwin arm64',
  os: '25.0.0',
  cc: 'Apple clang version 21.0.0',
  zig: '0.17.1',
};
const LINKS_TC = { platform: 'Darwin arm64', lychee: 'lychee 0.24.2' };

test('1-byte mutation, untracked file, rename, mode bit, and deletion invalidate scope keys while gitignored files do not', () => {
  makeTempRepo(({ repo }) => {
    const baseEngine = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    const baseApp = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    const baseWorkshop = computeScopeKey({ root: repo, scope: 'workshop-tests', toolchain: NODE_TC }).key;

    // 1-byte source edit in engine/src/main.zig invalidates engine and app, leaves workshop-tests untouched.
    writeFileSync(join(repo, 'engine/src/main.zig'), 'pub fn main() void { }\n');
    const engEdit = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    const appEdit = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    const workshopAfterEngEdit = computeScopeKey({ root: repo, scope: 'workshop-tests', toolchain: NODE_TC }).key;
    assert.notEqual(engEdit, baseEngine);
    assert.notEqual(appEdit, baseApp);
    assert.equal(workshopAfterEngEdit, baseWorkshop);

    // Editing engine/entitlements/ravine-helper.plist invalidates app (and engine).
    writeFileSync(join(repo, 'engine/entitlements/ravine-helper.plist'), '<plist><dict><key>a</key><true/></dict></plist>\n');
    const appEntitlementsEdit = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    assert.notEqual(appEntitlementsEdit, appEdit);

    // Untracked non-ignored file invalidates key.
    writeFileSync(join(repo, 'tools/workshop/untracked.js'), '// new\n');
    const workshopUntracked = computeScopeKey({ root: repo, scope: 'workshop-tests', toolchain: NODE_TC }).key;
    assert.notEqual(workshopUntracked, baseWorkshop);

    // Executable mode change on a script invalidates key.
    chmodSync(join(repo, 'vm/image/guest-setup.sh'), 0o755);
    const engMode = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    assert.notEqual(engMode, engEdit);

    // Renaming an untracked file invalidates key even with identical contents.
    writeFileSync(join(repo, 'tools/workshop/renamed.js'), '// new\n');
    unlinkSync(join(repo, 'tools/workshop/untracked.js'));
    const workshopRenamed = computeScopeKey({ root: repo, scope: 'workshop-tests', toolchain: NODE_TC }).key;
    assert.notEqual(workshopRenamed, workshopUntracked);

    // Deleting a tracked file invalidates key.
    unlinkSync(join(repo, 'extensions/anthropic/manifest.json'));
    const engDeleted = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    assert.notEqual(engDeleted, engMode);

    // Gitignored build artifacts do not invalidate keys.
    mkdirSync(join(repo, 'engine/.zig-cache'), { recursive: true });
    writeFileSync(join(repo, 'engine/.zig-cache/tmp'), 'artifact\n');
    writeFileSync(join(repo, 'ignored.tmp'), 'noise\n');
    assert.equal(computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key, engDeleted);
    assert.equal(computeScopeKey({ root: repo, scope: 'workshop-tests', toolchain: NODE_TC }).key, workshopRenamed);
  });
});

test('planted fault: TOCTOU mid-run file edits never poison the cache', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    const before = computeScopeKey({ root: repo, scope: 'workshop-tests', toolchain: NODE_TC });

    // Simulate a file edit occurring while the check was running.
    writeFileSync(join(repo, 'tools/workshop/bin.js'), '// broken-mid-run\n');

    const put = putCachedVerdict({
      root: repo,
      scope: 'workshop-tests',
      verdict: 'tools/workshop: 4 tests, 4 passed',
      testCount: 4,
      expectedKey: before.key,
      cacheDir,
      env: cleanEnv(),
      toolchain: NODE_TC,
    });
    assert.equal(put.written, false);
    assert.match(put.reason ?? '', /inputs changed during check run/);

    // Neither the post-edit state nor the pre-edit state has a poisoned receipt.
    assert.equal(getCachedVerdict({ root: repo, scope: 'workshop-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC }).hit, false);
    writeFileSync(join(repo, 'tools/workshop/bin.js'), '// workshop\n');
    assert.equal(getCachedVerdict({ root: repo, scope: 'workshop-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC }).hit, false);

    // CLI path: get --print-key -> mid-run edit -> put --expected-key exits 0 cleanly and refuses to write.
    const miss = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'workshop-tests', '--root', repo, '--cache-dir', cacheDir, '--print-key'],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(miss.status, 1);
    const cliKeyBefore = miss.stdout.trim();
    assert.match(cliKeyBefore, /^[0-9a-f]{64}$/);

    writeFileSync(join(repo, 'tools/workshop/bin.js'), '// cli-mid-run\n');
    const cliPut = spawnSync(
      process.execPath,
      [
        CACHE_CLI,
        'put',
        'workshop-tests',
        '--root',
        repo,
        '--cache-dir',
        cacheDir,
        '--expected-key',
        cliKeyBefore,
        '--verdict',
        'tools/workshop: 4 tests, 4 passed',
        '--count',
        '4',
      ],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(cliPut.status, 0, cliPut.stderr);
    assert.match(cliPut.stderr, /inputs changed during check run/);

    const afterGet = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'workshop-tests', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(afterGet.status, 1);
  });
});

test('planted fault: staging an untracked broken markdown file invalidates links cache', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    // Create an untracked broken markdown file; lychee_links only checks tracked *.md so it would pass now.
    writeFileSync(join(repo, 'broken.md'), '# Broken\nSee [missing](does-not-exist.md).\n');
    const before = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC });
    const put = putCachedVerdict({
      root: repo,
      scope: 'links',
      verdict: 'lychee 0.24.2: 2 markdown files ok',
      testCount: 2,
      expectedKey: before.key,
      cacheDir,
      env: cleanEnv(),
      toolchain: LINKS_TC,
    });
    assert.equal(put.written, true);
    assert.equal(getCachedVerdict({ root: repo, scope: 'links', cacheDir, env: cleanEnv(), toolchain: LINKS_TC }).hit, true);

    // Now stage broken.md so git ls-files '*.md' includes it: links key MUST change and miss cache.
    execFileSync(GIT, ['-C', repo, 'add', 'broken.md'], { stdio: 'ignore' });
    const after = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC });
    assert.notEqual(after.key, before.key);
    assert.equal(getCachedVerdict({ root: repo, scope: 'links', cacheDir, env: cleanEnv(), toolchain: LINKS_TC }).hit, false);
  });
});

test('links scope tracks markdown edits, target deletions, symlink dangling/retarget, and lychee config files', () => {
  makeTempRepo(({ repo }) => {
    const k0 = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;

    // Editing contents of existing .zig file does NOT invalidate links key.
    writeFileSync(join(repo, 'engine/src/main.zig'), 'pub fn main() void { _ = 1; }\n');
    const kZigEdit = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.equal(kZigEdit, k0);

    // Editing a tracked markdown file DOES invalidate links key.
    writeFileSync(join(repo, 'README.md'), '# Ravine!\nSee [engine](engine/src/main.zig).\n');
    const kMdEdit = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kMdEdit, k0);

    // Staging and editing a tracked .mdx file DOES invalidate links key.
    mkdirSync(join(repo, 'docs/src/pages'), { recursive: true });
    writeFileSync(join(repo, 'docs/src/pages/index.mdx'), '# Docs\n');
    execFileSync(GIT, ['-C', repo, 'add', 'docs/src/pages/index.mdx'], { stdio: 'ignore' });
    const kMdxAdded = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kMdxAdded, kMdEdit);
    writeFileSync(join(repo, 'docs/src/pages/index.mdx'), '# Docs\nSee [missing](/nope).\n');
    const kMdxEdit = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kMdxEdit, kMdxAdded);

    // Deleting the non-markdown target file DOES invalidate links key (catches broken relative links).
    unlinkSync(join(repo, 'engine/src/main.zig'));
    const kTargetDeleted = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kTargetDeleted, kMdxEdit);

    // Symlink in repo manifest: creating it and turning it dangling (even pointing to a gitignored target) invalidates links.
    writeFileSync(join(repo, 'ignored.tmp'), 'target\n');
    symlinkSync('ignored.tmp', join(repo, 'link-to-ignored.txt'));
    const kSymLive = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kSymLive, kTargetDeleted);
    unlinkSync(join(repo, 'ignored.tmp'));
    const kSymDangling = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kSymDangling, kSymLive);

    // Creating/modifying lychee.toml and .lycheeignore invalidates links.
    writeFileSync(join(repo, 'lychee.toml'), 'offline = true\n');
    const kToml = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kToml, kSymDangling);

    writeFileSync(join(repo, '.lycheeignore'), 'example\\.com\n');
    const kIgnore = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kIgnore, kToml);
  });
});

test('planted fault: website-build and website-tests invalidate on plan at-path deletion, website/.env*, and bypass WORKSHOP_PLAN', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    for (const scope of ['website-build', 'website-tests']) {
      const k0 = computeScopeKey({ root: repo, scope, toolchain: NODE_TC }).key;

      // Creating a gitignored website/.env.local file MUST invalidate website-build and website-tests.
      writeFileSync(join(repo, 'website/.env.local'), 'VITE_FLAG=1\n');
      const kEnv = computeScopeKey({ root: repo, scope, toolchain: NODE_TC }).key;
      assert.notEqual(kEnv, k0, `${scope} should invalidate on website/.env.local creation`);
      writeFileSync(join(repo, 'website/.env.local'), 'VITE_FLAG=2\n');
      const kEnvEdit = computeScopeKey({ root: repo, scope, toolchain: NODE_TC }).key;
      assert.notEqual(kEnvEdit, kEnv, `${scope} should invalidate on website/.env.local edit`);
      unlinkSync(join(repo, 'website/.env.local'));

      // Setting WORKSHOP_PLAN MUST bypass both get and put cleanly.
      const envWithPlan = cleanEnv({ WORKSHOP_PLAN: join(repo, 'plan') });
      const putBypass = putCachedVerdict({
        root: repo,
        scope,
        verdict: 'website ok',
        testCount: 2,
        cacheDir,
        env: envWithPlan,
        toolchain: NODE_TC,
      });
      assert.equal(putBypass.written, false, `${scope} put must bypass WORKSHOP_PLAN`);
      assert.match(putBypass.reason ?? '', /WORKSHOP_PLAN/);
      const getBypass = getCachedVerdict({
        root: repo,
        scope,
        cacheDir,
        env: envWithPlan,
        toolchain: NODE_TC,
      });
      assert.equal(getBypass.hit, false, `${scope} get must bypass WORKSHOP_PLAN`);
      assert.match(getBypass.reason ?? '', /WORKSHOP_PLAN/);
    }

    // Deleting a repo file referenced by plan/properties.json `at` MUST invalidate BOTH website-build and website-tests.
    const wbBefore = computeScopeKey({ root: repo, scope: 'website-build', toolchain: NODE_TC }).key;
    const wtBefore = computeScopeKey({ root: repo, scope: 'website-tests', toolchain: NODE_TC }).key;
    unlinkSync(join(repo, 'engine/test/e2e_engine.zig'));
    assert.notEqual(computeScopeKey({ root: repo, scope: 'website-build', toolchain: NODE_TC }).key, wbBefore);
    assert.notEqual(computeScopeKey({ root: repo, scope: 'website-tests', toolchain: NODE_TC }).key, wtBefore);
  });
});

test('planted fault: app bypasses signing/bundle env overrides and hashes gitignored staged runtime dirs', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    const k0 = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;

    // Every signing/bundle override env var must bypass cache (fail closed).
    for (const [envKey, envVal] of [
      ['RAVINE_SIGN_IDENTITY', 'auto'],
      ['RAVINE_ENGINE_PROVISIONPROFILE', '/tmp/test.provisionprofile'],
      ['RAVINE_VERSION', '1.2.3'],
      ['RAVINE_BUILD_NUMBER', '42'],
      ['RAVINE_REQUIRE_VM_RUNTIME', '1'],
      ['RAVINE_REQUIRE_LINUX_BUNDLE', '1'],
      ['RAVINE_LINUX_BUNDLE_DIR', '/tmp/linux-out'],
      ['RAVINE_SWIFT_BIN_DIR', '/tmp/swift-bin'],
      ['RAVINE_SKIP_HELPER_CODESIGN', '1'],
      ['RAVINE_SKIP_ENGINE_LIB', '1'],
      ['RAVINE_SKIP_SWIFT_BUILD', '1'],
      ['RAVINE_BUNDLE_GVPROXY', '/tmp/gvproxy'],
      ['RAVINE_BUNDLE_BASE_DISK', '/tmp/disk.raw'],
    ]) {
      const env = cleanEnv({ [envKey]: envVal });
      const put = putCachedVerdict({
        root: repo,
        scope: 'app',
        verdict: 'swift test: ok',
        testCount: 10,
        cacheDir,
        env,
        toolchain: APP_TC,
      });
      assert.equal(put.written, false, `app put must bypass when ${envKey} is set`);
      assert.match(put.reason ?? '', new RegExp(envKey));
      const get = getCachedVerdict({ root: repo, scope: 'app', cacheDir, env, toolchain: APP_TC });
      assert.equal(get.hit, false, `app get must bypass when ${envKey} is set`);
      assert.match(get.reason ?? '', new RegExp(envKey));
    }

    // Gitignored app/.vm-out and app/.linux-x86_64-out changes MUST invalidate app key.
    mkdirSync(join(repo, 'app/.vm-out'), { recursive: true });
    const kVmDir = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    assert.notEqual(kVmDir, k0);
    writeFileSync(join(repo, 'app/.vm-out/Image'), 'kernel-v1');
    const kVmFile = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    assert.notEqual(kVmFile, kVmDir);
    writeFileSync(join(repo, 'app/.vm-out/Image'), 'kernel-v2');
    const kVmEdit = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    assert.notEqual(kVmEdit, kVmFile);

    mkdirSync(join(repo, 'app/.linux-x86_64-out'), { recursive: true });
    const kLinuxDir = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    assert.notEqual(kLinuxDir, kVmEdit);
    writeFileSync(join(repo, 'app/.linux-x86_64-out/vmlinux'), 'elf-v1');
    const kLinuxFile = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    assert.notEqual(kLinuxFile, kLinuxDir);
  });
});

test('planted fault: symlinks escaping repo root and unexpected directories fail closed', () => {
  makeTempRepo(({ base, repo, cacheDir }) => {
    const outside = join(base, 'outside-secret.txt');
    writeFileSync(outside, 'external-data\n');

    // 1. Symlink escaping repo root inside a hashed scope fails closed.
    symlinkSync(outside, join(repo, 'tools/workshop/escape.js'));
    const escGet = getCachedVerdict({ root: repo, scope: 'workshop-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC });
    const escPut = putCachedVerdict({
      root: repo,
      scope: 'workshop-tests',
      verdict: 'workshop ok',
      testCount: 4,
      cacheDir,
      env: cleanEnv(),
      toolchain: NODE_TC,
    });
    assert.equal(escGet.hit, false);
    assert.equal(escGet.cacheable, false);
    assert.equal(escPut.written, false);
    assert.match(escPut.reason ?? '', /escapes repository root/);

    // Same escaping symlink also fails closed in links mode.
    const escLinks = putCachedVerdict({
      root: repo,
      scope: 'links',
      verdict: 'links ok',
      testCount: 2,
      cacheDir,
      env: cleanEnv(),
      toolchain: LINKS_TC,
    });
    assert.equal(escLinks.written, false);
    assert.match(escLinks.reason ?? '', /escapes repository root/);
    unlinkSync(join(repo, 'tools/workshop/escape.js'));

    // 2. Unexpected directory (untracked nested git repo) inside a scope fails closed.
    const nested = join(repo, 'tools/workshop/nested-repo');
    mkdirSync(nested, { recursive: true });
    writeFileSync(join(nested, 'inner.json'), '{"x":1}\n');
    execFileSync(GIT, ['-C', nested, 'init', '-q'], { stdio: 'ignore' });
    const dirPut = putCachedVerdict({
      root: repo,
      scope: 'workshop-tests',
      verdict: 'workshop ok',
      testCount: 4,
      cacheDir,
      env: cleanEnv(),
      toolchain: NODE_TC,
    });
    assert.equal(dirPut.written, false);
    assert.match(dirPut.reason ?? '', /unexpected directory/);
    const dirGet = getCachedVerdict({ root: repo, scope: 'workshop-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC });
    assert.equal(dirGet.hit, false);
    assert.equal(dirGet.cacheable, false);
  });
});

test('toolchain version changes, partial overrides, boundaryLibs failures, and unused scopes', () => {
  // Unused unsafe scopes must not exist.
  for (const removed of ['plan', 'tests', 'typecheck', 'build', 'design']) {
    assert.equal(removed in SCOPES, false, `unused scope '${removed}' must be removed`);
  }

  // boundaryLibs probes mark unavailable when probes fail (never system-unknown or missing).
  const linuxNoTools = detectToolchain(
    'engine',
    { PATH: '' },
    { platform: 'Linux x86_64', zigTarget: 'native', zig: '0.17.1', cc: 'gcc 14' },
  );
  assert.equal(linuxNoTools.values.boundaryLibs, 'unavailable');
  assert.ok(linuxNoTools.unavailable.includes('boundaryLibs'));

  const darwinNoHomebrew = detectToolchain(
    'engine',
    { PATH: '', HOMEBREW_PREFIX: '/nonexistent-homebrew-prefix-ravine-test' },
    { platform: 'Darwin arm64', zigTarget: 'aarch64-macos.15.0', zig: '0.17.1', cc: 'clang' },
  );
  assert.equal(darwinNoHomebrew.values.boundaryLibs, 'unavailable');
  assert.ok(darwinNoHomebrew.unavailable.includes('boundaryLibs'));

  makeTempRepo(({ repo, cacheDir }) => {
    // Partial overrides must still report unavailableToolchain and fail closed.
    const partialPut = putCachedVerdict({
      root: repo,
      scope: 'engine',
      verdict: 'engine ok',
      testCount: 5,
      cacheDir,
      env: { PATH: process.env.PATH ?? '' },
      toolchain: { ...ENGINE_TC, zig: 'unavailable' },
    });
    assert.equal(partialPut.written, false);
    assert.match(partialPut.reason ?? '', /unavailable toolchain: zig/);

    const e0 = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'engine', toolchain: { ...ENGINE_TC, zig: '0.17.2' } }).key,
      e0,
    );
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'engine', toolchain: { ...ENGINE_TC, cc: 'clang 22.0.0' } }).key,
      e0,
    );
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'engine', toolchain: { ...ENGINE_TC, boundaryLibs: 'openssl=3.7.0' } }).key,
      e0,
    );

    const a0 = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'app', toolchain: { ...APP_TC, swift: 'Apple Swift version 6.5' } }).key,
      a0,
    );
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'app', toolchain: { ...APP_TC, perl: '5.038000' } }).key,
      a0,
    );
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'app', toolchain: { ...APP_TC, python3: 'Python 3.13.0' } }).key,
      a0,
    );
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'app', toolchain: { ...APP_TC, node: 'v26.14.0' } }).key,
      a0,
    );

    const ws0 = computeScopeKey({ root: repo, scope: 'workshop-tests', toolchain: NODE_TC }).key;
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'workshop-tests', toolchain: { ...NODE_TC, node: 'v26.14.0' } }).key,
      ws0,
    );

    const w0 = computeScopeKey({ root: repo, scope: 'website-tests', toolchain: NODE_TC }).key;
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'website-tests', toolchain: { ...NODE_TC, node: 'v26.14.0' } }).key,
      w0,
    );

    const l0 = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'links', toolchain: { ...LINKS_TC, lychee: 'lychee 0.25.0' } }).key,
      l0,
    );
  });
});

test('planted fault: getCachedVerdict fails closed on corrupted JSON, schema mismatches, missing verdicts, zero-test counts, and RAVINE_NO_CACHE=1', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    const verdict = 'node: 11 tests, 11 passed, 0 skipped or todo';
    const put = putCachedVerdict({
      root: repo,
      scope: 'ci-checks-tests',
      verdict,
      testCount: 11,
      cacheDir,
      env: cleanEnv(),
      toolchain: NODE_TC,
    });
    assert.equal(put.written, true);
    assert.ok(put.entryPath && existsSync(put.entryPath));

    // Baseline hit passes and preserves "0 skipped" without triggering zero-test rejection.
    const hit = getCachedVerdict({ root: repo, scope: 'ci-checks-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC });
    assert.equal(hit.hit, true);
    assert.equal(hit.receipt?.verdict, verdict);
    assert.equal(hit.receipt?.testCount, 11);

    // RAVINE_NO_CACHE=1 bypasses both get and put cleanly.
    const bypassGet = getCachedVerdict({
      root: repo,
      scope: 'ci-checks-tests',
      cacheDir,
      env: cleanEnv({ RAVINE_NO_CACHE: '1' }),
      toolchain: NODE_TC,
    });
    assert.equal(bypassGet.hit, false);
    assert.match(bypassGet.reason ?? '', /RAVINE_NO_CACHE=1/);

    const bypassPut = putCachedVerdict({
      root: repo,
      scope: 'workshop-tests',
      verdict: 'tools/workshop: ok',
      testCount: 4,
      cacheDir,
      env: cleanEnv({ RAVINE_NO_CACHE: '1' }),
      toolchain: NODE_TC,
    });
    assert.equal(bypassPut.written, false);

    // Corrupt JSON fails closed.
    writeFileSync(put.entryPath, '{"version":1,"status":"passed"');
    assert.equal(getCachedVerdict({ root: repo, scope: 'ci-checks-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC }).hit, false);

    // Non-object JSON fails closed.
    for (const raw of ['[]', 'null', '42', '"passed"']) {
      writeFileSync(put.entryPath, raw);
      assert.equal(getCachedVerdict({ root: repo, scope: 'ci-checks-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC }).hit, false);
    }

    // The receipt that was a hit above, with one field of it wrong at a time.
    const baseReceipt = put.receipt;
    const badReceipts = [
      { ...baseReceipt, version: 2 },
      { ...baseReceipt, version: undefined },
      { ...baseReceipt, scope: 'workshop-tests' },
      { ...baseReceipt, key: '0'.repeat(64) },
      { ...baseReceipt, status: 'failed' },
      { ...baseReceipt, status: 'skipped' },
      { ...baseReceipt, verdict: '' },
      { ...baseReceipt, verdict: '   ' },
      { ...baseReceipt, verdict: undefined },
      { ...baseReceipt, verdict: 'node: 0 tests, 0 passed' },
      { ...baseReceipt, verdict: '+- run test 0 pass (1 total)' },
      { ...baseReceipt, verdict: '0 test steps' },
      { ...baseReceipt, verdict: 'no tests found' },
      { ...baseReceipt, verdict: 'Test run with 0 tests in 0 suites passed' },
      { ...baseReceipt, testCount: 0 },
      { ...baseReceipt, testCount: -1 },
      { ...baseReceipt, testCount: 1.5 },
      { ...baseReceipt, testCount: undefined },
      { ...baseReceipt, createdAt: 'not-a-date' },
      { ...baseReceipt, createdAt: undefined },
    ];
    for (const bad of badReceipts) {
      writeFileSync(put.entryPath, JSON.stringify(bad));
      const res = getCachedVerdict({ root: repo, scope: 'ci-checks-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC });
      assert.equal(res.hit, false, `expected miss for ${JSON.stringify(bad)}`);
    }

    // putCachedVerdict also refuses zero-test count or empty verdict upfront.
    assert.throws(
      () =>
        putCachedVerdict({
          root: repo,
          scope: 'ci-checks-tests',
          verdict: 'ok',
          testCount: 0,
          cacheDir,
          env: cleanEnv(),
          toolchain: NODE_TC,
        }),
      /refusing to cache invalid receipt/,
    );
    assert.throws(
      () =>
        putCachedVerdict({
          root: repo,
          scope: 'ci-checks-tests',
          verdict: '',
          testCount: 1,
          cacheDir,
          env: cleanEnv(),
          toolchain: NODE_TC,
        }),
      /refusing to cache invalid receipt/,
    );
  });
});

test('LRU/mtime pruning caps total receipts and preserves recently accessed entries', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    const keys = [];
    for (let i = 0; i < 6; i += 1) {
      writeFileSync(join(repo, 'tools/workshop/bin.js'), `// iter ${i}\n`);
      const res = putCachedVerdict({
        root: repo,
        scope: 'workshop-tests',
        verdict: `workshop ok ${i}`,
        testCount: 4,
        cacheDir,
        env: cleanEnv(),
        toolchain: NODE_TC,
        maxEntries: 10,
      });
      assert.equal(res.written, true);
      keys.push({ idx: i, key: res.key, entryPath: res.entryPath });
      const t = new Date(Date.now() - (100 - i) * 1000);
      utimesSync(res.entryPath, t, t);
    }

    // Touch oldest entry (idx 0) via get so it becomes the freshest entry.
    writeFileSync(join(repo, 'tools/workshop/bin.js'), '// iter 0\n');
    const hitOldest = getCachedVerdict({ root: repo, scope: 'workshop-tests', cacheDir, env: cleanEnv(), toolchain: NODE_TC });
    assert.equal(hitOldest.hit, true);

    // Put one more entry with maxEntries=3; only 3 newest receipts remain, including idx 0!
    writeFileSync(join(repo, 'tools/workshop/bin.js'), '// iter 99\n');
    const finalPut = putCachedVerdict({
      root: repo,
      scope: 'workshop-tests',
      verdict: 'workshop ok 99',
      testCount: 4,
      cacheDir,
      env: cleanEnv(),
      toolchain: NODE_TC,
      maxEntries: 3,
    });
    assert.equal(finalPut.written, true);

    const remaining = readdirSync(join(cacheDir, 'workshop-tests')).filter((f) => f.endsWith('.json'));
    assert.equal(remaining.length, 3);
    assert.ok(remaining.includes(`${keys[0].key}.json`), 'LRU hit entry should be retained');
    assert.ok(remaining.includes(`${finalPut.key}.json`), 'newest entry should be retained');
  });
});

test('unwritable cache directory falls back cleanly without throwing', () => {
  if (process.getuid?.() === 0) return;
  makeTempRepo(({ repo, base }) => {
    const lockedParent = join(base, 'readonly');
    mkdirSync(lockedParent, { mode: 0o555 });
    const cacheDir = join(lockedParent, 'nested-cache');
    try {
      const put = putCachedVerdict({
        root: repo,
        scope: 'workshop-tests',
        verdict: 'workshop ok',
        testCount: 4,
        cacheDir,
        env: cleanEnv(),
        toolchain: NODE_TC,
      });
      assert.equal(put.written, false);
      const get = getCachedVerdict({
        root: repo,
        scope: 'workshop-tests',
        cacheDir,
        env: cleanEnv(),
        toolchain: NODE_TC,
      });
      assert.equal(get.hit, false);
    } finally {
      chmodSync(lockedParent, 0o755);
    }
  });
});

test('cache.mjs CLI key, put, get, and RAVINE_NO_CACHE=1 work end-to-end', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    const keyRes = spawnSync(process.execPath, [CACHE_CLI, 'key', 'workshop-tests', '--root', repo], {
      encoding: 'utf8',
      env: cleanEnv(),
    });
    assert.equal(keyRes.status, 0, keyRes.stderr);
    assert.match(keyRes.stdout.trim(), /^[0-9a-f]{64}$/);

    const missRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'workshop-tests', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(missRes.status, 1);

    const putRes = spawnSync(
      process.execPath,
      [
        CACHE_CLI,
        'put',
        'workshop-tests',
        '--root',
        repo,
        '--cache-dir',
        cacheDir,
        '--expected-key',
        keyRes.stdout.trim(),
        '--verdict',
        'tools/workshop: 4 tests, 4 passed',
        '--count',
        '4',
      ],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(putRes.status, 0, putRes.stderr);

    const hitRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'workshop-tests', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(hitRes.status, 0, hitRes.stderr);
    assert.match(hitRes.stdout, /cached \(workshop-tests [0-9a-f]{12}\): tools\/workshop: 4 tests, 4 passed/);

    const bypassRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'workshop-tests', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env: cleanEnv({ RAVINE_NO_CACHE: '1' }) },
    );
    assert.equal(bypassRes.status, 1);

    const zeroPutRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'put', 'workshop-tests', '--root', repo, '--cache-dir', cacheDir, '--verdict', 'ok', '--count', '0'],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(zeroPutRes.status, 1);
  });
});

function makeGranularEngineRepo(fn) {
  return makeTempRepo(({ base, repo, cacheDir }) => {
    for (const dir of [
      'engine/src/core/sub',
      'engine/src/io',
      'engine/src/receipts/matcher',
      'engine/src/helper/storage',
      'engine/src/helper/daemon',
      'engine/src/drivers',
      'engine/src/recorder',
      'engine/src/helper/decoders',
      'engine/src/extensions',
      'engine/src/loop',
      'engine/src/command',
      'engine/src/helper/boundary/c',
      'engine/check/planted',
      'engine/sim',
      'engine/test/fixtures/record-v1',
      'extensions/anthropic',
      'extensions/local-model',
    ]) {
      mkdirSync(join(repo, dir), { recursive: true });
    }

    writeFileSync(
      join(repo, 'engine/build.zig'),
      `const std = @import("std");
const Mod = struct {
    name: []const u8,
    root: []const u8,
    imports: []const []const u8,
    libc: bool = true,
    tested: bool = true,
    tiny: bool = true,
    header: bool = false,
    ravine_bin: bool = false,
    native: bool = false,
    step: ?[]const u8 = null,
    about: []const u8 = "",
};

const modules = [_]Mod{
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{}, .libc = false, .step = "test-core" },
    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false, .step = "test-io" },
    .{ .name = "matcher", .root = "src/receipts/matcher/matcher.zig", .imports = &.{}, .libc = false, .tested = false, .tiny = false },
    .{ .name = "storage", .root = "src/helper/storage/storage.zig", .imports = &.{"matcher"}, .tiny = false, .step = "test-storage" },
    .{ .name = "helper_daemon", .root = "src/helper/daemon/daemon.zig", .imports = &.{"io"}, .tested = false, .tiny = false },
    .{ .name = "drivers", .root = "src/drivers/driver.zig", .imports = &.{ "engine", "io", "helper_daemon", "storage" }, .step = "test-drivers" },
    .{ .name = "recorder", .root = "src/recorder/recorder.zig", .imports = &.{ "engine", "io" }, .tested = false, .tiny = false },
    .{ .name = "decoders", .root = "src/helper/decoders/decoders.zig", .imports = &.{}, .libc = false, .tested = false, .tiny = false },
    .{ .name = "extensions", .root = "src/extensions/extensions.zig", .imports = &.{"decoders"}, .tested = false, .tiny = false },
    .{ .name = "loop", .root = "src/loop/server.zig", .imports = &.{ "engine", "io", "drivers", "recorder", "extensions" }, .step = "test-loop" },
    .{ .name = "command", .root = "src/command/command.zig", .imports = &.{ "engine", "io" }, .tested = false, .step = "test-command-unit" },
    .{ .name = "boundary", .root = "src/helper/boundary/boundary.zig", .imports = &.{}, .tiny = false, .native = true, .step = "test-boundary" },
    .{ .name = "source_check", .root = "check/source_check.zig", .imports = &.{}, .libc = false, .tiny = false },
    .{ .name = "sim", .root = "sim/sim.zig", .imports = &.{"engine"}, .libc = false },
    .{ .name = "matcher_sim", .root = "sim/matcher_sim.zig", .imports = &.{"matcher"}, .libc = false, .tested = false, .tiny = false },
    .{ .name = "storage_sim", .root = "sim/storage_sim.zig", .imports = &.{"storage"}, .tested = false, .tiny = false },
    .{ .name = "loop_sim", .root = "sim/loop_sim.zig", .imports = &.{ "engine", "io", "recorder", "loop" }, .step = "test-loop-sim" },
    .{ .name = "helper_sim", .root = "sim/helper_sim.zig", .imports = &.{"helper_daemon"}, .tested = false, .tiny = false },
    .{ .name = "support", .root = "test/support.zig", .imports = &.{ "engine", "io", "loop", "drivers", "recorder" }, .tested = false },
    .{ .name = "test_c_api", .root = "test/c_api_test.zig", .imports = &suite_imports, .header = true, .ravine_bin = true, .step = "test-c-api" },
    .{ .name = "test_command", .root = "test/command_test.zig", .imports = &(suite_imports ++ [_][]const u8{"storage"}), .ravine_bin = true, .step = "test-command" },
    .{ .name = "fast_suite_tests", .root = "test/fast_suite_test.zig", .imports = &suite_imports },
};

const shipped_extensions = [_][]const u8{ "anthropic", "local-model" };
const shipped_files = [_]struct { ext: []const u8, file: []const u8, embed: []const u8 }{
    .{ .ext = "anthropic", .file = "messages.rvn", .embed = "map_anthropic_messages" },
};
const suite_imports = [_][]const u8{ "engine", "io", "drivers", "recorder", "loop", "command", "support" };

pub fn build(b: *std.Build) void {
    const text_copies = b.addWriteFiles();
    const relay_text = text_copies.addCopyFile(b.path("src/helper/boundary/relay.zig"), "relay.zig.txt");
    _ = relay_text;
    const mod = b.createModule(.{ .root_source_file = b.path("src/drivers/driver.zig") });
    mod.addAnonymousImport("guest_setup_sh", .{ .root_source_file = b.path("../vm/image/guest-setup.sh") });
    mod.addAnonymousImport("boundary_relay_text", .{ .root_source_file = shared.relay_text });
    mod.addAnonymousImport("gvproxy_patches", .{ .root_source_file = gvproxyPatches(b) });
    _ = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("check"), b.path("sim"), b.path("test") },
        .check = true,
    });
}

fn gvproxyPatches(b: *std.Build) std.Build.LazyPath {
    const folder = "../vm/gvproxy/patches";
    b.dependOnDirectoryContents(b.path(folder));
    const files = b.addWriteFiles();
    return files.add("gvproxy_patches.zig", "pub const all = [_][]const u8{};");
}

fn linkBoundary() void {
    const shipped = [_][]const u8{ "src/helper/boundary/c/tlsglue.c", "src/helper/boundary/c/codec.c" };
    _ = shipped;
}
`,
    );

    writeFileSync(join(repo, 'engine/build.zig.zon'), '.{ .name = .ravine_engine, .version = "0.0.0" }\n');
    writeFileSync(join(repo, 'engine/include/ravine_client.h'), 'typedef int ravine_handle;\n');
    writeFileSync(join(repo, 'extensions/anthropic/manifest.json'), '{"id":"anthropic"}\n');
    writeFileSync(join(repo, 'extensions/anthropic/messages.rvn'), 'rule anthropic_v1\n');
    writeFileSync(join(repo, 'extensions/local-model/manifest.json'), '{"id":"local-model"}\n');
    writeFileSync(join(repo, 'vm/image/guest-setup.sh'), '#!/bin/sh\necho setup\n');
    mkdirSync(join(repo, 'vm/gvproxy/patches'), { recursive: true });
    writeFileSync(join(repo, 'vm/gvproxy/patches/0001-deny.patch'), '+one\n');

    // Core nested `@import` chain + comment/string/char-literal decoys that must NOT fail closed.
    writeFileSync(join(repo, 'engine/src/engine.zig'), 'pub const core = @import("core/core.zig");\npub const opts = @import("build_options");\n');
    writeFileSync(
      join(repo, 'engine/src/core/core.zig'),
      `// @import(comment_var)
pub const deep = @import("sub/deep.zig");
const str_decoy = "@import(string_var) @embedFile(nope)";
const quote_char: u8 = '"';
const multiline_decoy =
    \\\\const x = @import(multiline_var);
    \\\\const y = @embedFile(multiline_embed);
;
const @"import" = 42;
`,
    );
    writeFileSync(join(repo, 'engine/src/core/sub/deep.zig'), 'pub const depth: u32 = 1;\n');
    writeFileSync(join(repo, 'engine/src/io/io.zig'), 'pub const engine = @import("engine");\n');
    writeFileSync(join(repo, 'engine/src/receipts/matcher/matcher.zig'), 'pub const m: u32 = 1;\n');
    writeFileSync(join(repo, 'engine/src/helper/storage/storage.zig'), 'pub const matcher = @import("matcher");\n');
    writeFileSync(join(repo, 'engine/src/helper/daemon/daemon.zig'), 'pub const io = @import("io");\npub const gv = @import("gvproxy.zig");\n');
    writeFileSync(join(repo, 'engine/src/helper/daemon/gvproxy.zig'), 'pub const io = @import("io");\npub const g = @import("gvguard");\n');
    writeFileSync(join(repo, 'engine/src/helper/daemon/gvguard_main.zig'), 'pub const hg = @import("helper_guard");\n');
    writeFileSync(join(repo, 'engine/src/drivers/driver.zig'), 'pub const engine = @import("engine");\npub const io = @import("io");\npub const hd = @import("helper_daemon");\npub const st = @import("storage");\npub const setup = @embedFile("guest_setup_sh");\n');
    writeFileSync(join(repo, 'engine/src/recorder/recorder.zig'), 'pub const engine = @import("engine");\npub const io = @import("io");\npub const relay = @embedFile("boundary_relay_text");\n');
    writeFileSync(join(repo, 'engine/src/helper/decoders/decoders.zig'), 'pub const map = @embedFile("map_anthropic_messages");\n');
    writeFileSync(join(repo, 'engine/src/extensions/extensions.zig'), 'pub const dec = @import("decoders");\npub const ant = @embedFile("shipped_anthropic");\n');
    writeFileSync(join(repo, 'engine/src/loop/server.zig'), 'pub const engine = @import("engine");\npub const io = @import("io");\npub const drivers = @import("drivers");\npub const rec = @import("recorder");\npub const ext = @import("extensions");\n');
    writeFileSync(join(repo, 'engine/src/command/command.zig'), 'pub const engine = @import("engine");\npub const io = @import("io");\npub const info = @import("build_info");\n');
    writeFileSync(join(repo, 'engine/src/helper/boundary/boundary.zig'), 'pub const relay = @import("relay.zig");\npub const lm = @embedFile("shipped_local_model");\npub const patches = @import("gvproxy_patches");\n');
    writeFileSync(join(repo, 'engine/src/helper/boundary/relay.zig'), 'pub const relay_v: u32 = 1;\n');
    writeFileSync(join(repo, 'engine/src/helper/boundary/c/tlsglue.h'), '#define TLSGLUE_V 1\n');
    writeFileSync(join(repo, 'engine/src/helper/boundary/c/tlsglue.c'), '#include "tlsglue.h"\nint tls_v(void) { return TLSGLUE_V; }\n');
    writeFileSync(join(repo, 'engine/src/helper/boundary/c/codec.c'), 'int codec_v(void) { return 1; }\n');
    writeFileSync(join(repo, 'engine/check/source_check.zig'), 'const paths = @import("paths");\npub const ok = true;\n');
    writeFileSync(join(repo, 'engine/check/planted/sample.zig'), 'const bad = @import(planted_only);\n');
    writeFileSync(join(repo, 'engine/sim/sim.zig'), 'const engine = @import("engine");\npub const x = engine.core.deep.depth;\n');
    writeFileSync(join(repo, 'engine/sim/matcher_sim.zig'), 'const matcher = @import("matcher");\npub const x = matcher.m;\n');
    writeFileSync(join(repo, 'engine/sim/storage_sim.zig'), 'const storage = @import("storage");\npub const x = storage.matcher.m;\n');
    writeFileSync(join(repo, 'engine/sim/loop_sim.zig'), 'const engine = @import("engine");\nconst loop = @import("loop");\npub const x = engine.core.deep.depth;\n');
    writeFileSync(join(repo, 'engine/sim/helper_sim.zig'), 'const hd = @import("helper_daemon");\npub const x = hd.io.engine.core.deep.depth;\n');
    writeFileSync(join(repo, 'engine/test/support.zig'), 'pub const engine = @import("engine");\npub const loop = @import("loop");\n');
    writeFileSync(join(repo, 'engine/test/c_api_test.zig'), 'const h = @import("ravine_client_h");\nconst bin = @import("ravine_bin");\nconst support = @import("support");\n');
    writeFileSync(join(repo, 'engine/test/command_test.zig'), 'const bin = @import("ravine_bin");\nconst support = @import("support");\nconst st = @import("storage");\npub const cmd_test_v: u32 = 1;\n');
    writeFileSync(join(repo, 'engine/test/record_version_test.zig'), 'const fix = @embedFile("fixtures/record-v1/000001.ravinerec");\n');
    writeFileSync(join(repo, 'engine/test/fixtures/record-v1/000001.ravinerec'), 'record-v1-bytes\n');
    writeFileSync(join(repo, 'engine/test/fast_suite_test.zig'), 'test { _ = @import("record_version_test.zig"); }\n');

    execFileSync(GIT, ['-C', repo, 'add', '.'], { stdio: 'ignore' });
    return fn({ base, repo, cacheDir });
  });
}

function seedAllEngineScopes(repo, cacheDir, env = cleanEnv()) {
  const plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
  assert.equal(plan.uncacheable, false, `unexpected uncacheable plan: ${JSON.stringify(plan)}`);
  assert.equal(plan.hits.length, 0);
  const entries = plan.misses.map((m) => ({
    scope: m.scope,
    verdict: `${m.scope}: ok (1 test passed)`,
    testCount: 1,
    expectedKey: m.key,
  }));
  const putRes = batchPutCachedVerdicts({ root: repo, entries, cacheDir, env, toolchain: ENGINE_TC });
  assert.equal(putRes.written, plan.total);
  assert.equal(putRes.skipped, 0);
  return plan;
}

test('planted fault: 1-byte mutation in engine/test/command_test.zig invalidates ONLY test_command (and tree-scanning source_check/preflight), keeping all 6 sims and unrelated prod tests HIT', () => {
  makeGranularEngineRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();
    seedAllEngineScopes(repo, cacheDir, env);

    const warm = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(warm.misses.length, 0);
    assert.equal(warm.hits.length, warm.total);

    // 1-byte mutation in engine/test/command_test.zig.
    writeFileSync(
      join(repo, 'engine/test/command_test.zig'),
      'const bin = @import("ravine_bin");\nconst support = @import("support");\nconst st = @import("storage");\npub const cmd_test_v: u32 = 2;\n',
    );

    const after = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(after.uncacheable, false);
    const missed = new Set(after.misses.map((m) => m.scope));
    const hit = new Set(after.hits.map((h) => h.scope));

    assert.ok(missed.has('engine-test-prod:test_command'), 'test_command (prod) must miss');
    assert.ok(missed.has('engine-test-tiny:test_command'), 'test_command (tiny) must miss');
    assert.ok(missed.has('engine-test-prod:source_check'), 'source_check reads engine/test/ via paths and must miss');
    assert.ok(missed.has('engine-preflight'), 'engine-preflight checks fmt/source-check over engine/test/ and must miss');
    assert.equal(missed.size, 4, `unexpected extra invalidated scopes: ${[...missed].join(', ')}`);

    // ALL 6 simulators MUST remain HIT.
    for (const simName of Object.keys(ENGINE_SIMULATORS)) {
      assert.ok(hit.has(`engine-sim:${simName}`), `engine-sim:${simName} must stay HIT`);
    }
    // Unrelated prod tests MUST remain HIT.
    for (const unrelated of [
      'engine-test-prod:engine',
      'engine-test-prod:io',
      'engine-test-prod:storage',
      'engine-test-prod:drivers',
      'engine-test-prod:loop',
      'engine-test-prod:boundary',
      'engine-test-prod:sim',
      'engine-test-prod:loop_sim',
      'engine-test-prod:test_c_api',
      'engine-test-prod:fast_suite_tests',
    ]) {
      assert.ok(hit.has(unrelated), `${unrelated} must stay HIT`);
    }
  });
});

test('planted fault: 1-byte mutation in deeply nested @import of engine/src/core/ invalidates sim, sim-tiny, loop-sim, and engine while leaving storage-sim and matcher-sim HIT', () => {
  makeGranularEngineRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();
    seedAllEngineScopes(repo, cacheDir, env);

    // 1-byte mutation in deeply nested engine/src/core/sub/deep.zig.
    writeFileSync(join(repo, 'engine/src/core/sub/deep.zig'), 'pub const depth: u32 = 2;\n');

    const after = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(after.uncacheable, false);
    const missed = new Set(after.misses.map((m) => m.scope));
    const hit = new Set(after.hits.map((h) => h.scope));

    for (const mustMiss of [
      'engine-sim:sim',
      'engine-sim:sim-tiny',
      'engine-sim:loop-sim',
      'engine-sim:helper-sim',
      'engine-test-prod:engine',
      'engine-test-tiny:engine',
      'engine-preflight',
    ]) {
      assert.ok(missed.has(mustMiss), `${mustMiss} must miss on core deep.zig edit`);
    }

    for (const mustHit of [
      'engine-sim:storage-sim',
      'engine-sim:matcher-sim',
      'engine-test-prod:storage',
      'engine-test-prod:boundary',
    ]) {
      assert.ok(hit.has(mustHit), `${mustHit} must stay HIT on core deep.zig edit`);
    }
  });
});

test('planted fault: 1-byte mutation in @embedFile, boundary C files, ravine_client.h, ravine_bin, and gvguard invalidates dependent scopes while leaving engine-sim:sim HIT', () => {
  makeGranularEngineRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();
    seedAllEngineScopes(repo, cacheDir, env);

    // 1. Anonymous @embedFile from shipped_files (extensions/anthropic/messages.rvn).
    writeFileSync(join(repo, 'extensions/anthropic/messages.rvn'), 'rule anthropic_v2\n');
    let plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    let missed = new Set(plan.misses.map((m) => m.scope));
    let hit = new Set(plan.hits.map((h) => h.scope));
    assert.ok(missed.has('engine-test-prod:loop'));
    assert.ok(missed.has('engine-sim:loop-sim'));
    assert.ok(missed.has('engine-preflight'));
    assert.ok(hit.has('engine-sim:sim'));
    assert.ok(hit.has('engine-sim:storage-sim'));
    assert.ok(hit.has('engine-sim:matcher-sim'));
    writeFileSync(join(repo, 'extensions/anthropic/messages.rvn'), 'rule anthropic_v1\n');

    // 2. Relative @embedFile fixture (engine/test/fixtures/record-v1/000001.ravinerec).
    writeFileSync(join(repo, 'engine/test/fixtures/record-v1/000001.ravinerec'), 'record-v1-mutat\n');
    plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    missed = new Set(plan.misses.map((m) => m.scope));
    hit = new Set(plan.hits.map((h) => h.scope));
    assert.ok(missed.has('engine-test-prod:fast_suite_tests'));
    assert.ok(hit.has('engine-sim:sim'));
    assert.ok(hit.has('engine-sim:loop-sim'));
    writeFileSync(join(repo, 'engine/test/fixtures/record-v1/000001.ravinerec'), 'record-v1-bytes\n');

    // 3. Anonymous @embedFile("guest_setup_sh") (vm/image/guest-setup.sh).
    writeFileSync(join(repo, 'vm/image/guest-setup.sh'), '#!/bin/sh\necho setup2\n');
    plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    missed = new Set(plan.misses.map((m) => m.scope));
    hit = new Set(plan.hits.map((h) => h.scope));
    assert.ok(missed.has('engine-test-prod:drivers'));
    assert.ok(missed.has('engine-sim:loop-sim'));
    assert.ok(hit.has('engine-sim:sim'));
    writeFileSync(join(repo, 'vm/image/guest-setup.sh'), '#!/bin/sh\necho setup\n');

    // A generated import of a folder's files (vm/gvproxy/patches): one changed, and one added.
    for (const [name, text] of [['0001-deny.patch', '+two\n'], ['0002-more.patch', '+one\n']]) {
      const path = join(repo, 'vm/gvproxy/patches', name);
      const was = existsSync(path) ? readFileSync(path) : null;
      writeFileSync(path, text);
      plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
      missed = new Set(plan.misses.map((m) => m.scope));
      hit = new Set(plan.hits.map((h) => h.scope));
      assert.ok(missed.has('engine-test-prod:boundary'), `${name}: the boundary's tests read it`);
      assert.ok(missed.has('engine-preflight'), name);
      assert.ok(hit.has('engine-sim:sim') && hit.has('engine-test-prod:drivers'), name);
      if (was === null) rmSync(path);
      else writeFileSync(path, was);
    }

    // 4. linkBoundary C header (engine/src/helper/boundary/c/tlsglue.h).
    writeFileSync(join(repo, 'engine/src/helper/boundary/c/tlsglue.h'), '#define TLSGLUE_V 2\n');
    plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    missed = new Set(plan.misses.map((m) => m.scope));
    hit = new Set(plan.hits.map((h) => h.scope));
    assert.ok(missed.has('engine-test-prod:boundary'));
    assert.ok(hit.has('engine-sim:sim'));
    writeFileSync(join(repo, 'engine/src/helper/boundary/c/tlsglue.h'), '#define TLSGLUE_V 1\n');

    // 5. C header (engine/include/ravine_client.h) -> invalidates test_c_api (prod & tiny) and preflight.
    writeFileSync(join(repo, 'engine/include/ravine_client.h'), 'typedef long ravine_handle;\n');
    plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    missed = new Set(plan.misses.map((m) => m.scope));
    hit = new Set(plan.hits.map((h) => h.scope));
    assert.ok(missed.has('engine-test-prod:test_c_api'));
    assert.ok(missed.has('engine-test-tiny:test_c_api'));
    assert.ok(missed.has('engine-preflight'));
    assert.ok(hit.has('engine-sim:sim'));
    writeFileSync(join(repo, 'engine/include/ravine_client.h'), 'typedef int ravine_handle;\n');

    // 6. ravine_bin dependency (engine/src/command/command.zig) -> invalidates test_c_api & test_command.
    writeFileSync(join(repo, 'engine/src/command/command.zig'), 'pub const engine = @import("engine");\npub const io = @import("io");\npub const info = @import("build_info");\npub const v: u8 = 2;\n');
    plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    missed = new Set(plan.misses.map((m) => m.scope));
    hit = new Set(plan.hits.map((h) => h.scope));
    assert.ok(missed.has('engine-test-prod:test_c_api'));
    assert.ok(missed.has('engine-test-prod:test_command'));
    assert.ok(hit.has('engine-sim:sim'));
    writeFileSync(join(repo, 'engine/src/command/command.zig'), 'pub const engine = @import("engine");\npub const io = @import("io");\npub const info = @import("build_info");\n');

    // 7. gvguard dependency (engine/src/helper/daemon/gvguard_main.zig) -> invalidates helper-sim & drivers.
    writeFileSync(join(repo, 'engine/src/helper/daemon/gvguard_main.zig'), 'pub const hg = @import("helper_guard");\npub const v: u8 = 2;\n');
    plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    missed = new Set(plan.misses.map((m) => m.scope));
    hit = new Set(plan.hits.map((h) => h.scope));
    assert.ok(missed.has('engine-sim:helper-sim'));
    assert.ok(missed.has('engine-test-prod:drivers'));
    assert.ok(hit.has('engine-sim:sim'));
  });
});

test('planted fault: non-literal @import(var), @embedFile(var), @cImport, missing/escaping targets, and broken build.zig fail closed', () => {
  makeGranularEngineRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();
    seedAllEngineScopes(repo, cacheDir, env);

    // 1. Non-literal `@import(var)` in core fails closed for dependent scopes and falls back to full engine/.
    writeFileSync(join(repo, 'engine/src/core/sub/deep.zig'), 'pub fn load(comptime p: []const u8) type { return @import(p); }\n');
    const simKey1 = computeScopeKey({ root: repo, scope: 'engine-sim:sim', env, toolchain: ENGINE_TC });
    assert.equal(simKey1.fallback, true);
    assert.ok(simKey1.uncacheableReasons.some((r) => /non-literal @import/.test(r)));

    // Because it fell back to full engine/, mutating an unrelated file in engine/ MUST change its fallback key.
    writeFileSync(join(repo, 'engine/src/receipts/matcher/matcher.zig'), 'pub const m: u32 = 99;\n');
    const simKey2 = computeScopeKey({ root: repo, scope: 'engine-sim:sim', env, toolchain: ENGINE_TC });
    assert.notEqual(simKey2.key, simKey1.key);
    writeFileSync(join(repo, 'engine/src/receipts/matcher/matcher.zig'), 'pub const m: u32 = 1;\n');

    const simGet = getCachedVerdict({ root: repo, scope: 'engine-sim:sim', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(simGet.hit, false);
    assert.equal(simGet.cacheable, false);
    const simPut = putCachedVerdict({
      root: repo,
      scope: 'engine-sim:sim',
      verdict: 'sim ok',
      testCount: 1,
      cacheDir,
      env,
      toolchain: ENGINE_TC,
    });
    assert.equal(simPut.written, false);

    // Unrelated scope that never touches deep.zig stays cacheable and HIT.
    const matcherGet = getCachedVerdict({ root: repo, scope: 'engine-sim:matcher-sim', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(matcherGet.hit, true);
    assert.equal(matcherGet.cacheable, true);

    // 2. Non-literal @embedFile(var), @cImport, missing file, and repo-escaping path all fail closed.
    for (const [label, source] of [
      ['non-literal @embedFile', 'pub const b = @embedFile(dyn_path);\n'],
      ['@cImport', 'const c = @cImport({ @cInclude("stdio.h"); });\n'],
      ['missing relative import', 'const missing = @import("does_not_exist.zig");\n'],
      ['escaping relative import', 'const esc = @import("../../../../../../outside.zig");\n'],
      ['undeclared module import', 'const bad = @import("storage");\n'],
    ]) {
      writeFileSync(join(repo, 'engine/src/core/sub/deep.zig'), source);
      const res = getCachedVerdict({ root: repo, scope: 'engine-sim:sim', cacheDir, env, toolchain: ENGINE_TC });
      assert.equal(res.hit, false, `${label} must not hit`);
      assert.equal(res.cacheable, false, `${label} must fail closed`);
    }

    // Restore valid deep.zig and break engine/build.zig (0 modules) -> engine-plan fails closed.
    writeFileSync(join(repo, 'engine/src/core/sub/deep.zig'), 'pub const depth: u32 = 1;\n');
    writeFileSync(
      join(repo, 'engine/build.zig'),
      'const modules = [_]Mod{};\nconst shipped_extensions = [_][]const u8{};\nconst shipped_files = [_]struct { ext: []const u8, file: []const u8, embed: []const u8 }{};\nconst suite_imports = [_][]const u8{};\n',
    );
    const parsed = parseEngineBuildZig(repo, repo);
    assert.equal(parsed.ok, false);
    const brokenPlan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(brokenPlan.uncacheable, true);
    assert.equal(brokenPlan.total, 0);
    const brokenGet = getCachedVerdict({ root: repo, scope: 'engine-sim:sim', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(brokenGet.hit, false);
    assert.equal(brokenGet.cacheable, false);
  });
});

test('batch-get, engine-plan, and batch-put match single-scope keys identically, separate profiles/optimize, and reject TOCTOU mid-run edits', () => {
  assert.equal(MAX_CACHE_ENTRIES, 2000);

  makeGranularEngineRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();
    const planAll = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(planAll.uncacheable, false);
    assert.equal(planAll.hits.length, 0);
    assert.equal(planAll.misses.length, planAll.total);

    // Every scope key in engine-plan and batch-get matches single-scope computeScopeKey identically.
    const allScopes = planAll.misses.map((m) => m.scope);
    const batchGet = batchGetCachedVerdicts({ root: repo, scopes: allScopes, cacheDir, env, toolchain: ENGINE_TC });
    for (const item of planAll.misses) {
      const single = computeScopeKey({ root: repo, scope: item.scope, env, toolchain: ENGINE_TC });
      assert.equal(item.key, single.key, `engine-plan key mismatch for ${item.scope}`);
      assert.equal(batchGet.scopes[item.scope].key, single.key, `batch-get key mismatch for ${item.scope}`);
    }

    // Distinct keys for prod vs tiny; removed redundant engine-capi-debug scope is rejected.
    const byScope = new Map(planAll.misses.map((m) => [m.scope, m.key]));
    assert.notEqual(byScope.get('engine-test-prod:engine'), byScope.get('engine-test-tiny:engine'));
    assert.notEqual(byScope.get('engine-sim:sim'), byScope.get('engine-sim:sim-tiny'));
    assert.equal(parseGranularScope('engine-capi-debug'), null);
    assert.equal('engine-capi-debug' in SCOPES, false);
    assert.throws(
      () => computeScopeKey({ root: repo, scope: 'engine-capi-debug', env, toolchain: ENGINE_TC }),
      /unknown cache scope/,
    );

    // Group subsets partition `all` cleanly (prod + tiny === tests; tests + sims === all).
    const planProd = computeEnginePlan({ root: repo, group: 'prod', cacheDir, env, toolchain: ENGINE_TC });
    const planTiny = computeEnginePlan({ root: repo, group: 'tiny', cacheDir, env, toolchain: ENGINE_TC });
    const planTests = computeEnginePlan({ root: repo, group: 'tests', cacheDir, env, toolchain: ENGINE_TC });
    const planSims = computeEnginePlan({ root: repo, group: 'sims', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(planSims.total, 6);
    assert.ok(planProd.misses[0].scope === 'engine-preflight');
    assert.equal(planTests.total, planProd.total + planTiny.total);
    assert.equal(planTests.total + planSims.total, planAll.total);
    assert.deepEqual(
      planTests.misses.map((m) => [m.scope, m.kind, m.key]),
      [...planProd.misses, ...planTiny.misses].map((m) => [m.scope, m.kind, m.key]),
    );
    assert.equal(
      planTests.misses.some((m) => m.kind === 'sim'),
      false,
      'engine-plan tests must not include simulators',
    );

    // Simulate mid-run edit to matcher.zig before batch-put: matcher-sim MUST be rejected (TOCTOU) while sim & storage-sim?
    // (storage-sim imports matcher too, so edit engine/sim/matcher_sim.zig to isolate matcher-sim only!)
    const preSimKey = byScope.get('engine-sim:sim');
    const preMatcherKey = byScope.get('engine-sim:matcher-sim');
    const preStorageKey = byScope.get('engine-sim:storage-sim');
    writeFileSync(join(repo, 'engine/sim/matcher_sim.zig'), 'const matcher = @import("matcher");\npub const x = matcher.m + 1;\n');

    const batchPut = batchPutCachedVerdicts({
      root: repo,
      entries: [
        { scope: 'engine-sim:sim', verdict: 'sim: 48 seeds ok', testCount: 48, expectedKey: preSimKey },
        { scope: 'engine-sim:matcher-sim', verdict: 'matcher-sim: 64 seeds ok', testCount: 64, expectedKey: preMatcherKey },
        { scope: 'engine-sim:storage-sim', verdict: 'storage-sim: 64 seeds ok', testCount: 64, expectedKey: preStorageKey },
      ],
      cacheDir,
      env,
      toolchain: ENGINE_TC,
    });
    assert.equal(batchPut.written, 2);
    assert.equal(batchPut.skipped, 1);
    const matcherPut = batchPut.results.find((r) => r.scope === 'engine-sim:matcher-sim');
    assert.equal(matcherPut?.written, false);
    assert.match(matcherPut?.reason ?? '', /inputs changed during check run/);

    // Verify sim & storage-sim hit, and matcher-sim misses BOTH post-edit and if reverted (never poisoned).
    const postBatch = batchGetCachedVerdicts({
      root: repo,
      scopes: ['engine-sim:sim', 'engine-sim:matcher-sim', 'engine-sim:storage-sim'],
      cacheDir,
      env,
      toolchain: ENGINE_TC,
    });
    assert.equal(postBatch.scopes['engine-sim:sim'].hit, true);
    assert.equal(postBatch.scopes['engine-sim:storage-sim'].hit, true);
    assert.equal(postBatch.scopes['engine-sim:matcher-sim'].hit, false);
    writeFileSync(join(repo, 'engine/sim/matcher_sim.zig'), 'const matcher = @import("matcher");\npub const x = matcher.m;\n');
    assert.equal(
      getCachedVerdict({ root: repo, scope: 'engine-sim:matcher-sim', cacheDir, env, toolchain: ENGINE_TC }).hit,
      false,
    );

    // Malformed batch with zero-test verdict throws upfront without writing earlier entries.
    assert.throws(
      () =>
        batchPutCachedVerdicts({
          root: repo,
          entries: [
            { scope: 'engine-sim:helper-sim', verdict: 'helper-sim ok', testCount: 300 },
            { scope: 'engine-sim:matcher-sim', verdict: 'node: 0 tests, 0 passed', testCount: 1 },
          ],
          cacheDir,
          env,
          toolchain: ENGINE_TC,
        }),
      /refusing to cache invalid receipt/,
    );
    assert.equal(
      getCachedVerdict({ root: repo, scope: 'engine-sim:helper-sim', cacheDir, env, toolchain: ENGINE_TC }).hit,
      false,
    );

    // CLI end-to-end: batch-get, engine-plan, batch-put (--input and stdin).
    const cliPlan = spawnSync(
      process.execPath,
      [CACHE_CLI, 'engine-plan', 'sims', '--root', repo, '--cache-dir', cacheDir, '--json'],
      { encoding: 'utf8', env },
    );
    assert.equal(cliPlan.status, 0, cliPlan.stderr);
    const parsedCliPlan = JSON.parse(cliPlan.stdout);
    assert.equal(parsedCliPlan.group, 'sims');
    assert.equal(parsedCliPlan.total, 6);

    const cliTestsPlan = spawnSync(
      process.execPath,
      [CACHE_CLI, 'engine-plan', 'tests', '--root', repo, '--cache-dir', cacheDir, '--json'],
      { encoding: 'utf8', env },
    );
    assert.equal(cliTestsPlan.status, 0, cliTestsPlan.stderr);
    const parsedCliTestsPlan = JSON.parse(cliTestsPlan.stdout);
    assert.equal(parsedCliTestsPlan.group, 'tests');
    assert.equal(parsedCliTestsPlan.total, planTests.total);
    assert.equal(parsedCliTestsPlan.misses[0]?.scope, 'engine-preflight');

    const cliBatchGet = spawnSync(
      process.execPath,
      [CACHE_CLI, 'batch-get', 'workshop-tests', 'plan-tests', '--root', repo, '--cache-dir', cacheDir, '--json'],
      { encoding: 'utf8', env },
    );
    assert.equal(cliBatchGet.status, 0, cliBatchGet.stderr);
    const bgJson = JSON.parse(cliBatchGet.stdout);
    assert.equal(bgJson.scopes['workshop-tests'].hit, false);
    assert.match(bgJson.scopes['workshop-tests'].key, /^[0-9a-f]{64}$/);
    assert.match(bgJson.scopes['plan-tests'].key, /^[0-9a-f]{64}$/);

    // batch-put via --input file
    const inputPath = join(repo, 'batch-entries.json');
    writeFileSync(
      inputPath,
      JSON.stringify([
        { scope: 'workshop-tests', verdict: 'tools/workshop: 4 tests, 4 passed', testCount: 4, expectedKey: bgJson.scopes['workshop-tests'].key },
      ]),
    );
    const cliBatchPutFile = spawnSync(
      process.execPath,
      [CACHE_CLI, 'batch-put', '--root', repo, '--cache-dir', cacheDir, '--input', inputPath, '--json'],
      { encoding: 'utf8', env },
    );
    assert.equal(cliBatchPutFile.status, 0, cliBatchPutFile.stderr);
    assert.equal(JSON.parse(cliBatchPutFile.stdout).written, 1);

    // batch-put via stdin
    const cliBatchPutStdin = spawnSync(
      process.execPath,
      [CACHE_CLI, 'batch-put', '--root', repo, '--cache-dir', cacheDir, '--json'],
      {
        encoding: 'utf8',
        env,
        input: JSON.stringify([
          { scope: 'plan-tests', verdict: 'tools/plan: 5 tests, 5 passed', testCount: 5, expectedKey: bgJson.scopes['plan-tests'].key },
        ]),
      },
    );
    assert.equal(cliBatchPutStdin.status, 0, cliBatchPutStdin.stderr);
    assert.equal(JSON.parse(cliBatchPutStdin.stdout).written, 1);

    const cliBatchGetHit = spawnSync(
      process.execPath,
      [CACHE_CLI, 'batch-get', 'workshop-tests', 'plan-tests', '--root', repo, '--cache-dir', cacheDir, '--json'],
      { encoding: 'utf8', env },
    );
    assert.equal(cliBatchGetHit.status, 0, cliBatchGetHit.stderr);
    const bgHitJson = JSON.parse(cliBatchGetHit.stdout);
    assert.equal(bgHitJson.scopes['workshop-tests'].hit, true);
    assert.equal(bgHitJson.scopes['plan-tests'].hit, true);
  });
});

test('CI_INPUTS blast radius: swift-tests.sh isolates to app only; ci-router.mjs and verify-checks.mjs isolate away from engine, app, and non-CI scopes', () => {
  makeGranularEngineRepo(({ repo }) => {
    const env = cleanEnv();
    const snapshot = () => ({
      engine: computeScopeKey({ root: repo, scope: 'engine', env, toolchain: ENGINE_TC }).key,
      preflight: computeScopeKey({ root: repo, scope: 'engine-preflight', env, toolchain: ENGINE_TC }).key,
      sim: computeScopeKey({ root: repo, scope: 'engine-sim:sim', env, toolchain: ENGINE_TC }).key,
      app: computeScopeKey({ root: repo, scope: 'app', env, toolchain: APP_TC }).key,
      planTests: computeScopeKey({ root: repo, scope: 'plan-tests', env, toolchain: NODE_TC }).key,
      workshopTests: computeScopeKey({ root: repo, scope: 'workshop-tests', env, toolchain: NODE_TC }).key,
      websiteTests: computeScopeKey({ root: repo, scope: 'website-tests', env, toolchain: NODE_TC }).key,
      websiteBuild: computeScopeKey({ root: repo, scope: 'website-build', env, toolchain: NODE_TC }).key,
      websiteTypecheck: computeScopeKey({ root: repo, scope: 'website-typecheck', env, toolchain: NODE_TC }).key,
      ciChecks: computeScopeKey({ root: repo, scope: 'ci-checks-tests', env, toolchain: NODE_TC }).key,
      bloodLinuxShim: computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: BLOOD_LINUX_TC }).key,
      links: computeScopeKey({ root: repo, scope: 'links', env, toolchain: LINKS_TC }).key,
    });

    // Baseline works cleanly even when tools/ci/lib/ does not exist yet.
    const k0 = snapshot();

    // 1. Creating and editing tools/ci/lib/swift-tests.sh invalidates ONLY app (and links repo manifest when created, not on edit).
    mkdirSync(join(repo, 'tools/ci/lib'), { recursive: true });
    writeFileSync(join(repo, 'tools/ci/lib/swift-tests.sh'), '#!/usr/bin/env bash\n# v1\n');
    const kSwift1 = snapshot();
    assert.notEqual(kSwift1.app, k0.app, 'app must invalidate when tools/ci/lib/swift-tests.sh is created');
    for (const s of ['engine', 'preflight', 'sim', 'planTests', 'workshopTests', 'websiteTests', 'websiteBuild', 'websiteTypecheck', 'ciChecks', 'bloodLinuxShim']) {
      assert.equal(kSwift1[s], k0[s], `${s} must NOT invalidate on tools/ci/lib/swift-tests.sh creation`);
    }
    writeFileSync(join(repo, 'tools/ci/lib/swift-tests.sh'), '#!/usr/bin/env bash\n# v2\n');
    const kSwift2 = snapshot();
    assert.notEqual(kSwift2.app, kSwift1.app, 'app must invalidate on tools/ci/lib/swift-tests.sh edit');
    for (const s of ['engine', 'preflight', 'sim', 'planTests', 'workshopTests', 'websiteTests', 'websiteBuild', 'websiteTypecheck', 'ciChecks', 'bloodLinuxShim', 'links']) {
      assert.equal(kSwift2[s], kSwift1[s], `${s} must NOT invalidate on tools/ci/lib/swift-tests.sh edit`);
    }

    // 2. Creating/editing tools/ci/ci-router.mjs and tools/ci/verify-checks.mjs isolates to ci-checks-tests (+ website-typecheck).
    writeFileSync(join(repo, 'tools/ci/ci-router.mjs'), 'export const v = 1;\n');
    writeFileSync(join(repo, 'tools/ci/verify-checks.mjs'), 'export const v = 1;\n');
    const kRouter1 = snapshot();
    writeFileSync(join(repo, 'tools/ci/ci-router.mjs'), 'export const v = 2;\n');
    const kRouter2 = snapshot();
    assert.notEqual(kRouter2.ciChecks, kRouter1.ciChecks);
    assert.notEqual(kRouter2.websiteTypecheck, kRouter1.websiteTypecheck);
    for (const s of ['engine', 'preflight', 'sim', 'app', 'planTests', 'workshopTests', 'websiteTests', 'websiteBuild', 'bloodLinuxShim', 'links']) {
      assert.equal(kRouter2[s], kRouter1[s], `${s} must NOT invalidate on tools/ci/ci-router.mjs edit`);
    }

    writeFileSync(join(repo, 'tools/ci/verify-checks.mjs'), 'export const v = 2;\n');
    const kVerify2 = snapshot();
    assert.notEqual(kVerify2.ciChecks, kRouter2.ciChecks);
    assert.notEqual(kVerify2.websiteTypecheck, kRouter2.websiteTypecheck);
    for (const s of ['engine', 'preflight', 'sim', 'app', 'planTests', 'workshopTests', 'websiteTests', 'websiteBuild', 'bloodLinuxShim', 'links']) {
      assert.equal(kVerify2[s], kRouter2[s], `${s} must NOT invalidate on tools/ci/verify-checks.mjs edit`);
    }

    mkdirSync(join(repo, '.atelier'), { recursive: true });
    writeFileSync(join(repo, '.atelier/atelier.toml'), 'mode = "changed"');
    const kAtelier = snapshot();
    assert.notEqual(kAtelier.ciChecks, kVerify2.ciChecks);

    // 3. Editing engine/, extensions/, or vm/image/guest-setup.sh invalidates ci-checks-tests (live tests read them).
    writeFileSync(join(repo, 'engine/src/core/sub/deep.zig'), 'pub const depth: u32 = 42;\n');
    const kEngForCi = snapshot();
    assert.notEqual(kEngForCi.ciChecks, kAtelier.ciChecks, 'ci-checks-tests must invalidate on engine/src/ edit');

    writeFileSync(join(repo, 'extensions/anthropic/manifest.json'), '{"id":"anthropic","v":2}\n');
    const kExtForCi = snapshot();
    assert.notEqual(kExtForCi.ciChecks, kEngForCi.ciChecks, 'ci-checks-tests must invalidate on extensions/ edit');

    writeFileSync(join(repo, 'vm/image/guest-setup.sh'), '#!/bin/sh\necho setup-v2\n');
    const kVmForCi = snapshot();
    assert.notEqual(kVmForCi.ciChecks, kExtForCi.ciChecks, 'ci-checks-tests must invalidate on vm/image/guest-setup.sh edit');

    // 4. Creating and editing ui-blood/PIN invalidates ci-checks-tests (install-blood.test.mjs reads it) without busting unrelated scopes.
    mkdirSync(join(repo, 'ui-blood'), { recursive: true });
    writeFileSync(join(repo, 'ui-blood/PIN'), 'BLOOD_TOOLCHAIN_VERSION=0.0.22\n');
    const kPin1 = snapshot();
    assert.notEqual(kPin1.ciChecks, kVmForCi.ciChecks, 'ci-checks-tests must invalidate when ui-blood/PIN is created');
    writeFileSync(join(repo, 'ui-blood/PIN'), 'BLOOD_TOOLCHAIN_VERSION=0.0.23\n');
    const kPin2 = snapshot();
    assert.notEqual(kPin2.ciChecks, kPin1.ciChecks, 'ci-checks-tests must invalidate on ui-blood/PIN edit');
    for (const s of ['engine', 'preflight', 'sim', 'app', 'planTests', 'workshopTests', 'websiteTests', 'websiteBuild', 'websiteTypecheck', 'bloodLinuxShim', 'links']) {
      assert.equal(kPin2[s], kPin1[s], `${s} must NOT invalidate on ui-blood/PIN edit`);
    }

    // 5. Creating and editing ui-blood/linux/ invalidates ONLY blood-linux-shim-tests without busting unrelated scopes.
    mkdirSync(join(repo, 'ui-blood/linux'), { recursive: true });
    writeFileSync(join(repo, 'ui-blood/linux/shell_shim_linux.c'), '/* v1 */\n');
    writeFileSync(join(repo, 'ui-blood/linux/materials.wgsl'), '// wgsl v1\n');
    const kLinux1 = snapshot();
    assert.notEqual(kLinux1.bloodLinuxShim, kPin2.bloodLinuxShim, 'blood-linux-shim-tests must invalidate when ui-blood/linux/ files are created');
    writeFileSync(join(repo, 'ui-blood/linux/materials.wgsl'), '// wgsl v2\n');
    const kLinux2 = snapshot();
    assert.notEqual(kLinux2.bloodLinuxShim, kLinux1.bloodLinuxShim, 'blood-linux-shim-tests must invalidate on ui-blood/linux/materials.wgsl edit');
    for (const s of ['engine', 'preflight', 'sim', 'app', 'planTests', 'workshopTests', 'websiteTests', 'websiteBuild', 'websiteTypecheck', 'ciChecks', 'links']) {
      assert.equal(kLinux2[s], kLinux1[s], `${s} must NOT invalidate on ui-blood/linux/ edit`);
    }

    // 6. Editing core tools/ci/common.sh invalidates all check.sh-driven scopes.
    writeFileSync(join(repo, 'tools/ci/common.sh'), '# common v2\n');
    const kCommon2 = snapshot();
    for (const s of Object.keys(kCommon2)) {
      assert.notEqual(kCommon2[s], kLinux2[s], `${s} must invalidate on tools/ci/common.sh edit`);
    }
  });
});

test('blood-linux-shim-tests scope tracks ui-blood/linux/*, engine/include/ravine_client.h, cc, and zig, and round-trips verdicts', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();
    mkdirSync(join(repo, 'ui-blood/linux'), { recursive: true });
    mkdirSync(join(repo, 'ui-blood/src'), { recursive: true });
    writeFileSync(join(repo, 'ui-blood/linux/ravine_linux.h'), '/* h v1 */\n');
    writeFileSync(join(repo, 'ui-blood/linux/shell_shim_linux.c'), '/* c v1 */\n');
    writeFileSync(join(repo, 'ui-blood/linux/materials.wgsl'), '// wgsl v1\n');
    writeFileSync(join(repo, 'ui-blood/src/app.blood'), '// app v1\n');

    const k0 = computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: BLOOD_LINUX_TC }).key;

    assert.notEqual(computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests',
      env: { ...env, C_INCLUDE_PATH: '/other/headers' }, toolchain: BLOOD_LINUX_TC }).key, k0);
    // Editing ui-blood/src/app.blood does NOT invalidate blood-linux-shim-tests.
    writeFileSync(join(repo, 'ui-blood/src/app.blood'), '// app v2\n');
    assert.equal(computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: BLOOD_LINUX_TC }).key, k0);

    // 1-byte mutation in ui-blood/linux/shell_shim_linux.c, materials.wgsl, ravine_linux.h, or engine/include/ravine_client.h invalidates key.
    writeFileSync(join(repo, 'ui-blood/linux/shell_shim_linux.c'), '/* c v2 */\n');
    const kC = computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: BLOOD_LINUX_TC }).key;
    assert.notEqual(kC, k0);

    writeFileSync(join(repo, 'ui-blood/linux/materials.wgsl'), '// wgsl v2\n');
    const kWgsl = computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: BLOOD_LINUX_TC }).key;
    assert.notEqual(kWgsl, kC);

    writeFileSync(join(repo, 'ui-blood/linux/ravine_linux.h'), '/* h v2 */\n');
    const kHdr = computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: BLOOD_LINUX_TC }).key;
    assert.notEqual(kHdr, kWgsl);

    writeFileSync(join(repo, 'engine/include/ravine_client.h'), '// header v2\n');
    const kClientHdr = computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: BLOOD_LINUX_TC }).key;
    assert.notEqual(kClientHdr, kHdr);

    // Toolchain version changes (cc, zig) invalidate blood-linux-shim-tests.
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: { ...BLOOD_LINUX_TC, cc: 'clang 22.0.0' } }).key,
      kClientHdr,
    );
    assert.notEqual(
      computeScopeKey({ root: repo, scope: 'blood-linux-shim-tests', env, toolchain: { ...BLOOD_LINUX_TC, zig: '0.17.2' } }).key,
      kClientHdr,
    );

    // Verdict put/get round-trip succeeds cleanly.
    const put = putCachedVerdict({
      root: repo,
      scope: 'blood-linux-shim-tests',
      verdict: 'blood-linux-shim-tests: 4 native passes (1200 checks, 0 failed) + 2 musl static ELFs ok',
      testCount: 1200,
      cacheDir,
      env,
      toolchain: BLOOD_LINUX_TC,
    });
    assert.equal(put.written, true);
    const hit = getCachedVerdict({ root: repo, scope: 'blood-linux-shim-tests', cacheDir, env, toolchain: BLOOD_LINUX_TC });
    assert.equal(hit.hit, true);
    assert.equal(hit.receipt?.testCount, 1200);
  });
});

test('real repository engine/build.zig parses cleanly and computes narrow granular closures for all simulators and test roots', () => {
  const parsed = parseEngineBuildZig(REPO_ROOT, REPO_ROOT);
  assert.equal(parsed.ok, true, parsed.ok ? '' : parsed.reason);
  assert.ok(parsed.ok && parsed.modules.length > 0);
  assert.equal(parsed.fmtOk, true);

  // CI runs the engine's tests on a change to any file or folder its build names by hand.
  for (const path of [...parsed.anonymousImports.values(), ...[...parsed.folderImports.values()].map((dir) => `${dir}/a file`)]) {
    assert.equal(classifyChangedFiles([path], 'pull_request').run_engine_tests, true, path);
  }

  const plan = computeEnginePlan({
    root: REPO_ROOT,
    group: 'all',
    cacheDir: join(TMP, 'ravine-nonexistent-cache-test-dir'),
    env: cleanEnv(),
    toolchain: ENGINE_TC,
  });
  assert.equal(plan.uncacheable, false, 'every real engine granular scope must be cacheable without fallback');
  assert.equal(plan.hits.length, 0);
  assert.equal(plan.misses.length, plan.total);

  const testsPlan = computeEnginePlan({
    root: REPO_ROOT,
    group: 'tests',
    cacheDir: join(TMP, 'ravine-nonexistent-cache-test-dir'),
    env: cleanEnv(),
    toolchain: ENGINE_TC,
  });
  assert.equal(testsPlan.uncacheable, false);
  assert.equal(testsPlan.total, plan.total - 6);
  assert.equal(testsPlan.misses.filter((m) => m.kind === 'preflight').length, 1);
  assert.equal(testsPlan.misses.filter((m) => m.kind === 'sim').length, 0);
  assert.deepEqual(
    testsPlan.misses.map((m) => [m.scope, m.key]),
    plan.misses.filter((m) => m.kind !== 'sim').map((m) => [m.scope, m.key]),
  );

  const byScope = new Map(plan.misses.map((m) => [m.scope, m]));
  const preflight = byScope.get('engine-preflight');
  const matcherSim = byScope.get('engine-sim:matcher-sim');
  const coreSim = byScope.get('engine-sim:sim');
  const engineTest = byScope.get('engine-test-prod:engine');
  assert.ok(preflight && matcherSim && coreSim && engineTest);
  assert.ok((matcherSim.fileCount ?? 0) < 30, `expected small matcher-sim closure, got ${matcherSim.fileCount}`);
  assert.ok((coreSim.fileCount ?? 0) < 60, `expected small sim closure, got ${coreSim.fileCount}`);
  assert.ok((engineTest.fileCount ?? 0) < 40, `expected small engine test closure, got ${engineTest.fileCount}`);
  assert.ok((preflight.fileCount ?? 0) > 200, `expected full preflight closure, got ${preflight.fileCount}`);

  // Verify single-scope key matches engine-plan key identically on real repo, and optimize matches `.test_safe`.
  for (const [s, expectedOpt] of [
    ['engine-preflight', 'safe'],
    ['engine-sim:sim', 'safe'],
    ['engine-sim:matcher-sim', 'safe'],
    ['engine-test-prod:engine', 'safe'],
    ['engine-test-tiny:engine', 'safe'],
    ['engine-test-prod:boundary', 'safe'],
    ['engine-test-prod:test_c_api', 'debug'],
    ['engine-test-tiny:test_c_api', 'debug'],
    ['engine-test-prod:test_command', 'debug'],
    ['engine-test-tiny:test_command', 'debug'],
  ]) {
    const single = computeScopeKey({ root: REPO_ROOT, scope: s, env: cleanEnv(), toolchain: ENGINE_TC });
    assert.equal(single.key, byScope.get(s)?.key, `single-scope key must match engine-plan for ${s}`);
    assert.equal(single.optimize, expectedOpt, `unexpected optimize mode for ${s}`);
  }

  // Verify scanZigDirectives unit edge cases.
  const dirs = scanZigDirectives(`
    // @import(ignored_comment)
    const a = @import("foo.zig");
    const b = @embedFile("bar.txt",);
    const c = "@import(in_string)";
    const q = '"';
    const d =
        \\\\@import(in_multiline)
    ;
  `);
  assert.deepEqual(dirs, [
    { kind: 'import', target: 'foo.zig' },
    { kind: 'embedFile', target: 'bar.txt' },
  ]);
});

test('parseEngineBuildZig supports .test_safe boolean, keeps rejecting unknown Mod fields, and resolves copyFileVars regardless of order', () => {
  makeGranularEngineRepo(({ repo }) => {
    // 1. Place makeModules BEFORE build() (so shared.relay_text is referenced before addCopyFile)
    // and include .test_safe = true / .test_safe = false on Mod rows.
    const buildWithTestSafe = `const std = @import("std");
const Mod = struct {
    name: []const u8,
    root: []const u8,
    imports: []const []const u8,
    libc: bool = true,
    tested: bool = true,
    tiny: bool = true,
    test_safe: bool = false,
    header: bool = false,
    ravine_bin: bool = false,
    native: bool = false,
    step: ?[]const u8 = null,
    about: []const u8 = "",
};

const modules = [_]Mod{
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{}, .libc = false, .test_safe = true, .step = "test-core" },
    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false, .test_safe = false, .step = "test-io" },
    .{ .name = "recorder", .root = "src/recorder/recorder.zig", .imports = &.{ "engine", "io" }, .step = "test-recorder" },
    .{ .name = "sim", .root = "sim/sim.zig", .imports = &.{"engine"}, .libc = false },
};

const shipped_extensions = [_][]const u8{ "anthropic" };
const shipped_files = [_]struct { ext: []const u8, file: []const u8, embed: []const u8 }{};
const suite_imports = [_][]const u8{ "engine", "io" };

fn makeModules(b: *std.Build, shared: anytype) void {
    const mod = b.createModule(.{ .root_source_file = b.path("src/recorder/recorder.zig") });
    mod.addAnonymousImport("boundary_relay_text", .{ .root_source_file = shared.relay_text });
    mod.addAnonymousImport("anon_zig_mod", .{ .root_source_file = b.path("src/anon_root.zig") });
}

pub fn build(b: *std.Build) void {
    const text_copies = b.addWriteFiles();
    const relay_text = text_copies.addCopyFile(b.path("src/helper/boundary/relay.zig"), "relay.zig.txt");
    _ = relay_text;
    _ = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("sim") },
        .check = true,
    });
}
`;
    writeFileSync(join(repo, 'engine/build.zig'), buildWithTestSafe);
    writeFileSync(join(repo, 'engine/src/anon_root.zig'), 'pub const dep = @import("anon_dep.zig");\n');
    writeFileSync(join(repo, 'engine/src/anon_dep.zig'), 'pub const val: u32 = 1;\n');
    writeFileSync(
      join(repo, 'engine/src/recorder/recorder.zig'),
      'pub const engine = @import("engine");\npub const io = @import("io");\npub const relay = @embedFile("boundary_relay_text");\npub const anon = @import("anon_zig_mod");\n',
    );

    const parsed = parseEngineBuildZig(repo, repo);
    assert.equal(parsed.ok, true, parsed.ok ? '' : parsed.reason);
    assert.equal(parsed.modulesByName.get('engine')?.testSafe, true);
    assert.equal(parsed.modulesByName.get('io')?.testSafe, false);
    assert.equal(parsed.modulesByName.get('recorder')?.testSafe, false);
    assert.equal(parsed.anonymousImports.get('boundary_relay_text'), 'engine/src/helper/boundary/relay.zig');
    assert.equal(parsed.anonymousImports.get('anon_zig_mod'), 'engine/src/anon_root.zig');

    // Transitive `@import` inside an anonymous `.zig` import (`anon_root.zig` -> `anon_dep.zig`) MUST be walked,
    // out-of-order `copyFileVars` (`boundary_relay_text` -> `relay.zig`) MUST invalidate `recorder`,
    // and `engine-test-prod:*` / `engine-test-tiny:*` MUST derive `optimize` accurately from `.test_safe`.
    const env = cleanEnv();
    assert.equal(computeScopeKey({ root: repo, scope: 'engine-test-prod:engine', env, toolchain: ENGINE_TC }).optimize, 'safe');
    assert.equal(computeScopeKey({ root: repo, scope: 'engine-test-tiny:engine', env, toolchain: ENGINE_TC }).optimize, 'safe');
    assert.equal(computeScopeKey({ root: repo, scope: 'engine-test-prod:io', env, toolchain: ENGINE_TC }).optimize, 'debug');
    const recKey0 = computeScopeKey({ root: repo, scope: 'engine-test-prod:recorder', env, toolchain: ENGINE_TC });
    const recTiny0 = computeScopeKey({ root: repo, scope: 'engine-test-tiny:recorder', env, toolchain: ENGINE_TC });
    assert.equal(recKey0.uncacheableReasons.length, 0);
    assert.equal(recKey0.optimize, 'debug');
    assert.equal(recTiny0.optimize, 'debug');

    // Toggling `.test_safe` on `recorder` flips resolved optimize from `'debug'` to `'safe'` and invalidates both profiles.
    writeFileSync(
      join(repo, 'engine/build.zig'),
      buildWithTestSafe.replace(
        '.{ .name = "recorder", .root = "src/recorder/recorder.zig", .imports = &.{ "engine", "io" }, .step = "test-recorder" }',
        '.{ .name = "recorder", .root = "src/recorder/recorder.zig", .imports = &.{ "engine", "io" }, .test_safe = true, .step = "test-recorder" }',
      ),
    );
    const recKeySafe = computeScopeKey({ root: repo, scope: 'engine-test-prod:recorder', env, toolchain: ENGINE_TC });
    const recTinySafe = computeScopeKey({ root: repo, scope: 'engine-test-tiny:recorder', env, toolchain: ENGINE_TC });
    assert.equal(recKeySafe.optimize, 'safe');
    assert.equal(recTinySafe.optimize, 'safe');
    assert.notEqual(recKeySafe.key, recKey0.key);
    assert.notEqual(recTinySafe.key, recTiny0.key);
    writeFileSync(join(repo, 'engine/build.zig'), buildWithTestSafe);

    writeFileSync(join(repo, 'engine/src/anon_dep.zig'), 'pub const val: u32 = 2;\n');
    const recKeyAnonDep = computeScopeKey({ root: repo, scope: 'engine-test-prod:recorder', env, toolchain: ENGINE_TC });
    assert.notEqual(recKeyAnonDep.key, recKey0.key, 'mutating transitive dep of anonymous .zig import must invalidate key');

    writeFileSync(join(repo, 'engine/src/helper/boundary/relay.zig'), 'pub const relay_v: u32 = 99;\n');
    const recKeyRelay = computeScopeKey({ root: repo, scope: 'engine-test-prod:recorder', env, toolchain: ENGINE_TC });
    assert.notEqual(recKeyRelay.key, recKeyAnonDep.key, 'mutating out-of-order copyFileVars target must invalidate key');

    // Non-literal `.test_safe` fails closed.
    writeFileSync(join(repo, 'engine/build.zig'), buildWithTestSafe.replace('.test_safe = true', '.test_safe = dynamic_flag'));
    const badBool = parseEngineBuildZig(repo, repo);
    assert.equal(badBool.ok, false);
    assert.match(badBool.reason, /non-literal boolean \.test_safe/);

    // Genuinely unknown `Mod` field still fails closed.
    writeFileSync(join(repo, 'engine/build.zig'), buildWithTestSafe.replace('.test_safe = true', '.unknown_mod_field = true'));
    const unknownField = parseEngineBuildZig(repo, repo);
    assert.equal(unknownField.ok, false);
    assert.match(unknownField.reason, /unexpected Mod field '\.unknown_mod_field'/);
  });
});

test('planted fault: symlinked parent directory escaping repo root (engine/src/core/extdir -> outside) fails closed across Zig imports, @embedFile, and static scopes', () => {
  makeGranularEngineRepo(({ base, repo, cacheDir }) => {
    const env = cleanEnv();
    seedAllEngineScopes(repo, cacheDir, env);

    const outsideDir = join(base, 'outside-dir');
    mkdirSync(outsideDir, { recursive: true });
    writeFileSync(join(outsideDir, 'evil.zig'), 'pub const secret: u32 = 7;\n');
    writeFileSync(join(outsideDir, 'secret.txt'), 'top-secret\n');

    symlinkSync(outsideDir, join(repo, 'engine/src/core/extdir'));

    // 1. `@import("extdir/evil.zig")` through symlinked parent dir MUST fail closed.
    writeFileSync(
      join(repo, 'engine/src/core/core.zig'),
      'pub const deep = @import("sub/deep.zig");\npub const evil = @import("extdir/evil.zig");\n',
    );
    const importGet = getCachedVerdict({ root: repo, scope: 'engine-sim:sim', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(importGet.hit, false);
    assert.equal(importGet.cacheable, false);
    assert.match(importGet.reason ?? '', /escapes repository root via symlinked parent/);
    const importPut = putCachedVerdict({
      root: repo,
      scope: 'engine-sim:sim',
      verdict: 'sim ok',
      testCount: 48,
      cacheDir,
      env,
      toolchain: ENGINE_TC,
    });
    assert.equal(importPut.written, false);
    assert.match(importPut.reason ?? '', /escapes repository root via symlinked parent/);

    // 2. `@embedFile("extdir/secret.txt")` through symlinked parent dir MUST fail closed.
    writeFileSync(
      join(repo, 'engine/src/core/core.zig'),
      'pub const deep = @import("sub/deep.zig");\npub const secret = @embedFile("extdir/secret.txt");\n',
    );
    const embedGet = getCachedVerdict({ root: repo, scope: 'engine-sim:sim', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(embedGet.hit, false);
    assert.equal(embedGet.cacheable, false);
    assert.match(embedGet.reason ?? '', /escapes repository root via symlinked parent/);

    // 3. Static scope (`engine`) containing the escaping symlinked directory also fails closed.
    const staticGet = getCachedVerdict({ root: repo, scope: 'engine', cacheDir, env, toolchain: ENGINE_TC });
    assert.equal(staticGet.hit, false);
    assert.equal(staticGet.cacheable, false);
    assert.match(staticGet.reason ?? '', /escapes repository root/);

    // 4. `inspectFsEntry` (`st.isFile()` reached through a symlinked parent dir escaping root) fails closed.
    rmSync(join(repo, 'website'), { recursive: true, force: true });
    symlinkSync(outsideDir, join(repo, 'website'));
    writeFileSync(join(outsideDir, '.env.local'), 'VITE_SECRET=1\n');
    const envParentEscGet = getCachedVerdict({ root: repo, scope: 'website-build', cacheDir, env, toolchain: NODE_TC });
    assert.equal(envParentEscGet.hit, false);
    assert.equal(envParentEscGet.cacheable, false);
    assert.match(envParentEscGet.reason ?? '', /escapes repository root via symlinked parent/);
  });
});

test('engine-plan exits non-zero on broken buildGraph or 0 scopes, and exits 0 with null-key misses when toolchain is unavailable', () => {
  makeGranularEngineRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();

    // 1. Unavailable zig toolchain: graphOk is true, total > 0, every scope is a miss with key: null, CLI exits 0.
    const noZigEnv = cleanEnv({ ZIG: '/nonexistent-zig-binary-ravine-test' });
    const noZigPlan = spawnSync(
      process.execPath,
      [CACHE_CLI, 'engine-plan', 'sims', '--root', repo, '--cache-dir', cacheDir, '--json'],
      { encoding: 'utf8', env: noZigEnv },
    );
    assert.equal(noZigPlan.status, 0, noZigPlan.stderr);
    const noZigJson = JSON.parse(noZigPlan.stdout);
    assert.equal(noZigJson.graphOk, true);
    assert.equal(noZigJson.uncacheable, true);
    assert.equal(noZigJson.total, 6);
    assert.equal(noZigJson.hits.length, 0);
    assert.equal(noZigJson.misses.length, 6);
    for (const m of noZigJson.misses) {
      assert.equal(m.key, null, `uncacheable miss for ${m.scope} must have null key`);
      assert.equal(m.cacheable, false);
    }

    // 2. Broken engine/build.zig -> graphOk: false, total: 0, CLI exits 1 (with JSON on stdout and error on stderr).
    writeFileSync(
      join(repo, 'engine/build.zig'),
      'const modules = [_]Mod{};\nconst shipped_extensions = [_][]const u8{};\nconst shipped_files = [_]struct { ext: []const u8, file: []const u8, embed: []const u8 }{};\nconst suite_imports = [_][]const u8{};\n',
    );
    const brokenCliJson = spawnSync(
      process.execPath,
      [CACHE_CLI, 'engine-plan', 'all', '--root', repo, '--cache-dir', cacheDir, '--json'],
      { encoding: 'utf8', env },
    );
    assert.equal(brokenCliJson.status, 1);
    assert.match(brokenCliJson.stderr, /error:/);
    const brokenJson = JSON.parse(brokenCliJson.stdout);
    assert.equal(brokenJson.graphOk, false);
    assert.equal(brokenJson.total, 0);
    assert.equal(brokenJson.uncacheable, true);

    const brokenCliText = spawnSync(
      process.execPath,
      [CACHE_CLI, 'engine-plan', 'all', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env },
    );
    assert.equal(brokenCliText.status, 1);
    assert.match(brokenCliText.stderr, /error:/);

    // 3. Valid graph with 0 scopes in requested group (`tiny` when all tested modules have `.tiny = false`) -> exits 1.
    writeFileSync(
      join(repo, 'engine/build.zig'),
      `const std = @import("std");
const modules = [_]Mod{
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{}, .libc = false, .tiny = false },
};
const shipped_extensions = [_][]const u8{};
const shipped_files = [_]struct { ext: []const u8, file: []const u8, embed: []const u8 }{};
const suite_imports = [_][]const u8{};
pub fn build(b: *std.Build) void {
    _ = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("src") }, .check = true });
}
`,
    );
    const emptyTinyCli = spawnSync(
      process.execPath,
      [CACHE_CLI, 'engine-plan', 'tiny', '--root', repo, '--cache-dir', cacheDir, '--json'],
      { encoding: 'utf8', env },
    );
    assert.equal(emptyTinyCli.status, 1);
    assert.match(emptyTinyCli.stderr, /produced 0 scopes/);
    const emptyTinyJson = JSON.parse(emptyTinyCli.stdout);
    assert.equal(emptyTinyJson.graphOk, true);
    assert.equal(emptyTinyJson.total, 0);
  });
});

test('batchPutCachedVerdicts validates semantic scope validity upfront before any write, handles expectedKey: null cleanly, and batch-get TSV omits uncacheable keys', () => {
  makeGranularEngineRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();

    // 1. Semantically invalid scope (`engine-test-tiny:io`, where io has `.tiny = false`) later in the batch
    // MUST throw upfront BEFORE writing earlier valid entries (`engine-sim:helper-sim`).
    assert.throws(
      () =>
        batchPutCachedVerdicts({
          root: repo,
          entries: [
            { scope: 'engine-sim:helper-sim', verdict: 'helper-sim: 300 seeds ok', testCount: 300 },
            { scope: 'engine-test-tiny:io', verdict: 'io: 1 test passed', testCount: 1 },
          ],
          cacheDir,
          env,
          toolchain: ENGINE_TC,
        }),
      /unknown cache scope: engine-test-tiny:io/,
    );
    assert.equal(
      getCachedVerdict({ root: repo, scope: 'engine-sim:helper-sim', cacheDir, env, toolchain: ENGINE_TC }).hit,
      false,
      'failed semantic validation in pass 1 must not half-write earlier batch entries',
    );

    // Same atomic rejection via CLI (`batch-put` exits 2 and writes nothing).
    const cliBadBatch = spawnSync(
      process.execPath,
      [CACHE_CLI, 'batch-put', '--root', repo, '--cache-dir', cacheDir, '--json'],
      {
        encoding: 'utf8',
        env,
        input: JSON.stringify([
          { scope: 'workshop-tests', verdict: 'tools/workshop: 4 tests, 4 passed', testCount: 4 },
          { scope: 'engine-test-tiny:io', verdict: 'io: 1 test passed', testCount: 1 },
        ]),
      },
    );
    assert.equal(cliBadBatch.status, 2);
    assert.match(cliBadBatch.stderr, /unknown cache scope: engine-test-tiny:io/);
    assert.equal(
      getCachedVerdict({ root: repo, scope: 'workshop-tests', cacheDir, env, toolchain: NODE_TC }).hit,
      false,
      'CLI batch-put must not write earlier valid entry when a later entry is semantically invalid',
    );

    // 2. `expectedKey: null` (forwarded from an uncacheable engine-plan miss) does NOT throw:
    // skips that item with 'uncacheable (null expectedKey)' while writing valid cacheable items.
    const simKey = computeScopeKey({ root: repo, scope: 'engine-sim:sim', env, toolchain: ENGINE_TC }).key;
    const mixedPut = batchPutCachedVerdicts({
      root: repo,
      entries: [
        { scope: 'engine-sim:sim', verdict: 'sim: 48 seeds ok', testCount: 48, expectedKey: simKey },
        { scope: 'engine-sim:matcher-sim', verdict: 'matcher-sim: 64 seeds ok', testCount: 64, expectedKey: null },
      ],
      cacheDir,
      env,
      toolchain: ENGINE_TC,
    });
    assert.equal(mixedPut.written, 1);
    assert.equal(mixedPut.skipped, 1);
    assert.equal(mixedPut.results[0].written, true);
    assert.equal(mixedPut.results[1].written, false);
    assert.equal(mixedPut.results[1].reason, 'uncacheable (null expectedKey)');
    assert.equal(
      getCachedVerdict({ root: repo, scope: 'engine-sim:sim', cacheDir, env, toolchain: ENGINE_TC }).hit,
      true,
    );
    assert.equal(
      getCachedVerdict({ root: repo, scope: 'engine-sim:matcher-sim', cacheDir, env, toolchain: ENGINE_TC }).hit,
      false,
    );

    // CLI batch-put with `expectedKey: null` exits 0 and writes valid sibling entries.
    const workshopKey = computeScopeKey({ root: repo, scope: 'workshop-tests', env }).key;
    const cliNullKeyPut = spawnSync(
      process.execPath,
      [CACHE_CLI, 'batch-put', '--root', repo, '--cache-dir', cacheDir, '--json'],
      {
        encoding: 'utf8',
        env,
        input: JSON.stringify([
          { scope: 'workshop-tests', verdict: 'tools/workshop: 4 tests, 4 passed', testCount: 4, expectedKey: workshopKey },
          { scope: 'plan-tests', verdict: 'tools/plan: 5 tests, 5 passed', testCount: 5, expectedKey: null },
        ]),
      },
    );
    assert.equal(cliNullKeyPut.status, 0, cliNullKeyPut.stderr);
    const cliNullJson = JSON.parse(cliNullKeyPut.stdout);
    assert.equal(cliNullJson.written, 1);
    assert.equal(cliNullJson.skipped, 1);
    assert.equal(cliNullJson.results[1].reason, 'uncacheable (null expectedKey)');

    // 3. `batch-get` non-JSON TSV mode prints empty string in the key column whenever `!entry.cacheable`.
    // Make `engine-sim:sim` uncacheable via non-literal `@import(p)` while `workshop-tests` stays cacheable.
    writeFileSync(join(repo, 'engine/src/core/sub/deep.zig'), 'pub fn load(comptime p: []const u8) type { return @import(p); }\n');
    const tsvRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'batch-get', 'workshop-tests', 'engine-sim:sim', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env },
    );
    assert.equal(tsvRes.status, 0, tsvRes.stderr);
    const lines = tsvRes.stdout.trim().split('\n').map((l) => l.split('\t'));
    assert.equal(lines.length, 2);
    assert.equal(lines[0][0], 'workshop-tests');
    assert.match(lines[0][2], /^[0-9a-f]{64}$/, 'cacheable scope must print its 64-hex key in TSV');
    assert.equal(lines[1][0], 'engine-sim:sim');
    assert.equal(lines[1][1], 'miss');
    assert.equal(lines[1][2], '', 'uncacheable scope must print empty string in TSV key column');
  });
});

test('planted fault: 1-byte mutations to check-bitrot files, anonymousImports, and boundaryCPaths invalidate engine-preflight', () => {
  makeGranularEngineRepo(({ repo, cacheDir }) => {
    const env = cleanEnv();

    // Add check-bitrot harness files plus an external anonymous import and external boundary C file
    // outside engine/src/ and extensions/ so we prove preflight hashes buildGraph.anonymousImports
    // and buildGraph.boundaryCPaths directly.
    mkdirSync(join(repo, 'engine/test/acceptance'), { recursive: true });
    mkdirSync(join(repo, 'shared-assets'), { recursive: true });
    mkdirSync(join(repo, 'external-c'), { recursive: true });
    writeFileSync(join(repo, 'engine/test/acceptance/acceptance_runner.zig'), 'pub fn main() void {}\n');
    writeFileSync(join(repo, 'engine/test/read_bench.zig'), 'pub const bench_v: u32 = 1;\n');
    writeFileSync(join(repo, 'shared-assets/embedded.txt'), 'asset-v1\n');
    writeFileSync(join(repo, 'external-c/extra_glue.c'), 'int extra_glue(void) { return 1; }\n');

    const origBuild = readFileSync(join(repo, 'engine/build.zig'), 'utf8');
    const updatedBuild = origBuild
      .replace(
        'mod.addAnonymousImport("guest_setup_sh", .{ .root_source_file = b.path("../vm/image/guest-setup.sh") });',
        'mod.addAnonymousImport("guest_setup_sh", .{ .root_source_file = b.path("../vm/image/guest-setup.sh") });\n    mod.addAnonymousImport("extra_asset", .{ .root_source_file = b.path("../shared-assets/embedded.txt") });',
      )
      .replace(
        'const shipped = [_][]const u8{ "src/helper/boundary/c/tlsglue.c", "src/helper/boundary/c/codec.c" };',
        'const shipped = [_][]const u8{ "src/helper/boundary/c/tlsglue.c", "src/helper/boundary/c/codec.c", "../external-c/extra_glue.c" };',
      );
    assert.notEqual(updatedBuild, origBuild);
    writeFileSync(join(repo, 'engine/build.zig'), updatedBuild);
    execFileSync(GIT, ['-C', repo, 'add', '.'], { stdio: 'ignore' });

    seedAllEngineScopes(repo, cacheDir, env);
    const baseline = computeScopeKey({ root: repo, scope: 'engine-preflight', env, toolchain: ENGINE_TC }).key;

    // 1. 1-byte mutation to check-bitrot target `engine/test/acceptance/acceptance_runner.zig`.
    writeFileSync(join(repo, 'engine/test/acceptance/acceptance_runner.zig'), 'pub fn main() void { }\n');
    let plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    assert.ok(plan.misses.some((m) => m.scope === 'engine-preflight'), 'acceptance_runner.zig edit must miss engine-preflight');
    assert.ok(plan.hits.some((h) => h.scope === 'engine-sim:sim'), 'unrelated sim must remain HIT');
    writeFileSync(join(repo, 'engine/test/acceptance/acceptance_runner.zig'), 'pub fn main() void {}\n');

    // 2. 1-byte mutation to check-bitrot target `engine/test/read_bench.zig`.
    writeFileSync(join(repo, 'engine/test/read_bench.zig'), 'pub const bench_v: u32 = 2;\n');
    plan = computeEnginePlan({ root: repo, group: 'all', cacheDir, env, toolchain: ENGINE_TC });
    assert.ok(plan.misses.some((m) => m.scope === 'engine-preflight'), 'read_bench.zig edit must miss engine-preflight');
    assert.ok(plan.hits.some((h) => h.scope === 'engine-sim:sim'), 'unrelated sim must remain HIT');
    writeFileSync(join(repo, 'engine/test/read_bench.zig'), 'pub const bench_v: u32 = 1;\n');

    // 3. 1-byte mutation to anonymousImport outside engine/ and extensions/.
    writeFileSync(join(repo, 'shared-assets/embedded.txt'), 'asset-v2\n');
    const afterAnon = computeScopeKey({ root: repo, scope: 'engine-preflight', env, toolchain: ENGINE_TC }).key;
    assert.notEqual(afterAnon, baseline, 'anonymousImports mutation must invalidate engine-preflight');
    writeFileSync(join(repo, 'shared-assets/embedded.txt'), 'asset-v1\n');

    // 4. 1-byte mutation to linkBoundary C path outside engine/src/.
    writeFileSync(join(repo, 'external-c/extra_glue.c'), 'int extra_glue(void) { return 2; }\n');
    const afterBoundaryC = computeScopeKey({ root: repo, scope: 'engine-preflight', env, toolchain: ENGINE_TC }).key;
    assert.notEqual(afterBoundaryC, baseline, 'boundaryCPaths mutation must invalidate engine-preflight');
  });
});

test('CLI flag bounds check, batch-get --materialize-dir/--engine-plan-out, unresolved addAnonymousImport, and hashStagedDir containment', () => {
  for (const args of [
    ['get', 'plan-tests', '--root'],
    ['get', 'plan-tests', '--cache-dir'],
    ['put', 'plan-tests', '--verdict'],
    ['put', 'plan-tests', '--verdict', 'ok', '--count'],
    ['put', 'plan-tests', '--verdict', 'ok', '--count', '1', '--expected-key'],
    ['batch-put', '--input'],
    ['batch-get', 'plan-tests', '--materialize-dir'],
    ['batch-get', 'plan-tests', '--engine-plan-out'],
    ['batch-get', 'plan-tests', '--engine-plan-group'],
  ]) {
    const r = spawnSync(process.execPath, [CACHE_CLI, ...args], { encoding: 'utf8' });
    assert.equal(r.status, 2, `expected exit 2 for [${args.join(' ')}], got ${r.status}`);
  }

  makeGranularEngineRepo(({ base, repo, cacheDir }) => {
    const env = cleanEnv();
    // Materialize + engine-plan-out in one batch-get call.
    putCachedVerdict({
      root: repo,
      scope: 'plan-tests',
      verdict: 'tools/plan: node: 4 tests, 4 passed, 0 skipped or todo',
      testCount: 4,
      cacheDir,
      env,
    });
    const matDir = join(base, 'materialized');
    const epOut = join(base, 'ep.json');
    const bg = spawnSync(
      process.execPath,
      [CACHE_CLI, 'batch-get', 'plan-tests', 'workshop-tests', '--root', repo, '--cache-dir', cacheDir, '--materialize-dir', matDir, '--engine-plan-out', epOut, '--engine-plan-group', 'sims'],
      { encoding: 'utf8', env },
    );
    assert.equal(bg.status, 0, bg.stderr);
    assert.match(readFileSync(join(matDir, 'plan-tests.hit'), 'utf8'), /^cached \(plan-tests [0-9a-f]{12}\): tools\/plan: node:/);
    assert.match(readFileSync(join(matDir, 'workshop-tests.miss'), 'utf8'), /^[0-9a-f]{64}\n$/);
    const ep = JSON.parse(readFileSync(epOut, 'utf8'));
    assert.equal(ep.group, 'sims');
    assert.equal(ep.graphOk, true);
    assert.equal(ep.total, 6);

    // Unresolved literal-named addAnonymousImport fails closed in parseEngineBuildZig.
    const origBuild = readFileSync(join(repo, 'engine/build.zig'), 'utf8');
    const badAnon = origBuild.replace(
      'mod.addAnonymousImport("guest_setup_sh", .{ .root_source_file = b.path("../vm/image/guest-setup.sh") });',
      'mod.addAnonymousImport("guest_setup_sh", .{ .root_source_file = gen_step.getOutput() });',
    );
    writeFileSync(join(repo, 'engine/build.zig'), badAnon);
    const badGraph = parseEngineBuildZig(repo, repo);
    assert.equal(badGraph.ok, false);
    if (!badGraph.ok) assert.match(badGraph.reason, /unresolved literal addAnonymousImport\("guest_setup_sh"\)/);
    writeFileSync(join(repo, 'engine/build.zig'), origBuild);

    // hashStagedDir fails closed when parent symlink escapes repo root.
    const outsideApp = join(base, 'outside-app');
    mkdirSync(join(outsideApp, '.vm-out'), { recursive: true });
    writeFileSync(join(outsideApp, '.vm-out/Image'), 'kernel');
    rmSync(join(repo, 'app'), { recursive: true, force: true });
    symlinkSync(outsideApp, join(repo, 'app'));
    const escapedApp = getCachedVerdict({ root: repo, scope: 'app', cacheDir, env, toolchain: { platform: 'Linux x86_64', perl: '5', python3: '3' } });
    assert.equal(escapedApp.cacheable, false);
    assert.match(escapedApp.reason ?? '', /staged directory escapes repository root/);
  });
});

test('the engine and app verdicts are keyed on the release of the system they ran on', () => {
  for (const [scope, platform] of [['engine-preflight', 'Linux x86_64'], ['engine-test-prod:io', 'Darwin arm64'], ['app', 'Darwin arm64']]) {
    assert.equal(detectToolchain(scope, process.env, { platform }).values.os, os.release(), scope);
  }
});

test('planted fault: ui-blood dev-session, dev-ctl, and launch-traced scripts invalidate ci-checks-tests', () => {
  makeTempRepo(({ repo }) => {
    mkdirSync(join(repo, 'ui-blood/Scripts/lib'), { recursive: true });
    writeFileSync(join(repo, 'ui-blood/Scripts/lib/dev-session.mjs'), '// v1\n');
    writeFileSync(join(repo, 'ui-blood/Scripts/dev-ctl.mjs'), '// v1\n');
    writeFileSync(join(repo, 'ui-blood/Scripts/launch-traced.sh'), '#!/bin/bash\n# v1\n');
    const base = computeScopeKey({ root: repo, scope: 'ci-checks-tests', toolchain: NODE_TC }).key;

    for (const rel of [
      'ui-blood/Scripts/lib/dev-session.mjs',
      'ui-blood/Scripts/dev-ctl.mjs',
      'ui-blood/Scripts/launch-traced.sh',
    ]) {
      const prev = readFileSync(join(repo, rel), 'utf8');
      writeFileSync(join(repo, rel), `${prev}// planted-fault\n`);
      const next = computeScopeKey({ root: repo, scope: 'ci-checks-tests', toolchain: NODE_TC }).key;
      assert.notEqual(next, base, `mutating ${rel} must invalidate ci-checks-tests`);
      writeFileSync(join(repo, rel), prev);
    }
  });
});
