import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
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
  CACHE_SCHEMA_VERSION,
  SCOPES,
  computeScopeKey,
  detectToolchain,
  getCachedVerdict,
  putCachedVerdict,
  resolveExec,
  resolveTmpDir,
  runSelfCheck,
} from './cache.mjs';

const CACHE_CLI = fileURLToPath(new URL('./cache.mjs', import.meta.url));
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

function makeTempRepo(fn) {
  const base = mkdtempSync(join(resolveTmpDir(process.env), 'ravine-cache-test-'));
  const repo = join(base, 'repo');
  const cacheDir = join(base, 'cache');
  mkdirSync(repo, { recursive: true });
  mkdirSync(join(repo, 'design'), { recursive: true });
  mkdirSync(join(repo, 'tools/design'), { recursive: true });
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
  writeFileSync(join(repo, 'design/tokens.json'), '{"color":"clay"}\n');
  writeFileSync(join(repo, 'tools/design/sync.mjs'), '// sync\n');
  writeFileSync(join(repo, 'app/Sources/RavineAppUI/DesignSystem/GeneratedDesign.swift'), '// swift\n');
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
const LINKS_TC = { platform: 'Darwin arm64', lychee: 'lychee 0.24.2' };

test('1-byte mutation, untracked file, rename, mode bit, and deletion invalidate scope keys while gitignored files do not', () => {
  makeTempRepo(({ repo }) => {
    const baseEngine = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    const baseApp = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    const baseDesign = computeScopeKey({ root: repo, scope: 'design', toolchain: NODE_TC }).key;

    // 1-byte source edit in engine/src/main.zig invalidates engine and app, leaves design untouched.
    writeFileSync(join(repo, 'engine/src/main.zig'), 'pub fn main() void { }\n');
    const engEdit = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    const appEdit = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    const designAfterEngEdit = computeScopeKey({ root: repo, scope: 'design', toolchain: NODE_TC }).key;
    assert.notEqual(engEdit, baseEngine);
    assert.notEqual(appEdit, baseApp);
    assert.equal(designAfterEngEdit, baseDesign);

    // Editing engine/entitlements/ravine-helper.plist invalidates app (and engine).
    writeFileSync(join(repo, 'engine/entitlements/ravine-helper.plist'), '<plist><dict><key>a</key><true/></dict></plist>\n');
    const appEntitlementsEdit = computeScopeKey({ root: repo, scope: 'app', toolchain: APP_TC }).key;
    assert.notEqual(appEntitlementsEdit, appEdit);

    // Untracked non-ignored file invalidates key.
    writeFileSync(join(repo, 'design/untracked.json'), '{"new":true}\n');
    const designUntracked = computeScopeKey({ root: repo, scope: 'design', toolchain: NODE_TC }).key;
    assert.notEqual(designUntracked, baseDesign);

    // Executable mode change on a script invalidates key.
    chmodSync(join(repo, 'vm/image/guest-setup.sh'), 0o755);
    const engMode = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    assert.notEqual(engMode, engEdit);

    // Renaming an untracked file invalidates key even with identical contents.
    writeFileSync(join(repo, 'design/renamed.json'), '{"new":true}\n');
    unlinkSync(join(repo, 'design/untracked.json'));
    const designRenamed = computeScopeKey({ root: repo, scope: 'design', toolchain: NODE_TC }).key;
    assert.notEqual(designRenamed, designUntracked);

    // Deleting a tracked file invalidates key.
    unlinkSync(join(repo, 'extensions/anthropic/manifest.json'));
    const engDeleted = computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key;
    assert.notEqual(engDeleted, engMode);

    // Gitignored build artifacts do not invalidate keys.
    mkdirSync(join(repo, 'engine/.zig-cache'), { recursive: true });
    writeFileSync(join(repo, 'engine/.zig-cache/tmp'), 'artifact\n');
    writeFileSync(join(repo, 'ignored.tmp'), 'noise\n');
    assert.equal(computeScopeKey({ root: repo, scope: 'engine', toolchain: ENGINE_TC }).key, engDeleted);
    assert.equal(computeScopeKey({ root: repo, scope: 'design', toolchain: NODE_TC }).key, designRenamed);
  });
});

test('planted fault: TOCTOU mid-run file edits never poison the cache', () => {
  makeTempRepo(({ repo, cacheDir }) => {
    const before = computeScopeKey({ root: repo, scope: 'design', toolchain: NODE_TC });

    // Simulate a file edit occurring while the check was running.
    writeFileSync(join(repo, 'design/tokens.json'), '{"color":"broken-mid-run"}\n');

    const put = putCachedVerdict({
      root: repo,
      scope: 'design',
      verdict: 'design sync: ok; 4 tests, 4 passed',
      testCount: 4,
      expectedKey: before.key,
      cacheDir,
      env: cleanEnv(),
      toolchain: NODE_TC,
    });
    assert.equal(put.written, false);
    assert.match(put.reason ?? '', /inputs changed during check run/);

    // Neither the post-edit state nor the pre-edit state has a poisoned receipt.
    assert.equal(getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: cleanEnv(), toolchain: NODE_TC }).hit, false);
    writeFileSync(join(repo, 'design/tokens.json'), '{"color":"clay"}\n');
    assert.equal(getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: cleanEnv(), toolchain: NODE_TC }).hit, false);

    // CLI path: get --print-key -> mid-run edit -> put --expected-key exits 0 cleanly and refuses to write.
    const miss = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'design', '--root', repo, '--cache-dir', cacheDir, '--print-key'],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(miss.status, 1);
    const cliKeyBefore = miss.stdout.trim();
    assert.match(cliKeyBefore, /^[0-9a-f]{64}$/);

    writeFileSync(join(repo, 'design/tokens.json'), '{"color":"cli-mid-run"}\n');
    const cliPut = spawnSync(
      process.execPath,
      [
        CACHE_CLI,
        'put',
        'design',
        '--root',
        repo,
        '--cache-dir',
        cacheDir,
        '--expected-key',
        cliKeyBefore,
        '--verdict',
        'design sync: ok; 4 tests, 4 passed',
        '--count',
        '4',
      ],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(cliPut.status, 0, cliPut.stderr);
    assert.match(cliPut.stderr, /inputs changed during check run/);

    const afterGet = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'design', '--root', repo, '--cache-dir', cacheDir],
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

    // Deleting the non-markdown target file DOES invalidate links key (catches broken relative links).
    unlinkSync(join(repo, 'engine/src/main.zig'));
    const kTargetDeleted = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kTargetDeleted, kMdEdit);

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
    symlinkSync(outside, join(repo, 'design/escape.json'));
    const escGet = getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: cleanEnv(), toolchain: NODE_TC });
    const escPut = putCachedVerdict({
      root: repo,
      scope: 'design',
      verdict: 'design ok',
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
    unlinkSync(join(repo, 'design/escape.json'));

    // 2. Unexpected directory (untracked nested git repo) inside a scope fails closed.
    const nested = join(repo, 'design/nested-repo');
    mkdirSync(nested, { recursive: true });
    writeFileSync(join(nested, 'inner.json'), '{"x":1}\n');
    execFileSync(GIT, ['-C', nested, 'init', '-q'], { stdio: 'ignore' });
    const dirPut = putCachedVerdict({
      root: repo,
      scope: 'design',
      verdict: 'design ok',
      testCount: 4,
      cacheDir,
      env: cleanEnv(),
      toolchain: NODE_TC,
    });
    assert.equal(dirPut.written, false);
    assert.match(dirPut.reason ?? '', /unexpected directory/);
    const dirGet = getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: cleanEnv(), toolchain: NODE_TC });
    assert.equal(dirGet.hit, false);
    assert.equal(dirGet.cacheable, false);
  });
});

test('toolchain version changes, partial overrides, boundaryLibs failures, unused scopes, and empty ATELIER_TMP', () => {
  // Unused unsafe scopes must not exist.
  for (const removed of ['plan', 'tests', 'typecheck', 'build']) {
    assert.equal(removed in SCOPES, false, `unused scope '${removed}' must be removed`);
  }

  // Empty ATELIER_TMP="" is treated as unset.
  assert.equal(resolveTmpDir({ ATELIER_TMP: '' }), os.tmpdir());
  assert.equal(resolveTmpDir({ ATELIER_TMP: '   ' }), os.tmpdir());
  runSelfCheck({ ...process.env, ATELIER_TMP: '' });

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
      scope: 'design',
      verdict: 'design sync: ok',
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

    const baseReceipt = {
      version: CACHE_SCHEMA_VERSION,
      scope: 'ci-checks-tests',
      key: put.key,
      status: 'passed',
      testCount: 11,
      verdict,
      createdAt: new Date().toISOString(),
    };

    const badReceipts = [
      { ...baseReceipt, version: 2 },
      { ...baseReceipt, version: undefined },
      { ...baseReceipt, scope: 'design' },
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
      writeFileSync(join(repo, 'design/tokens.json'), `{"iter":${i}}\n`);
      const res = putCachedVerdict({
        root: repo,
        scope: 'design',
        verdict: `design ok ${i}`,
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
    writeFileSync(join(repo, 'design/tokens.json'), '{"iter":0}\n');
    const hitOldest = getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: cleanEnv(), toolchain: NODE_TC });
    assert.equal(hitOldest.hit, true);

    // Put one more entry with maxEntries=3; only 3 newest receipts remain, including idx 0!
    writeFileSync(join(repo, 'design/tokens.json'), '{"iter":99}\n');
    const finalPut = putCachedVerdict({
      root: repo,
      scope: 'design',
      verdict: 'design ok 99',
      testCount: 4,
      cacheDir,
      env: cleanEnv(),
      toolchain: NODE_TC,
      maxEntries: 3,
    });
    assert.equal(finalPut.written, true);

    const remaining = readdirSync(join(cacheDir, 'design')).filter((f) => f.endsWith('.json'));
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
        scope: 'design',
        verdict: 'design ok',
        testCount: 4,
        cacheDir,
        env: cleanEnv(),
        toolchain: NODE_TC,
      });
      assert.equal(put.written, false);
      const get = getCachedVerdict({
        root: repo,
        scope: 'design',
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

test('cache.mjs CLI key, put, get, RAVINE_NO_CACHE=1, and selfcheck work end-to-end', () => {
  runSelfCheck();
  runSelfCheck({ ...process.env, RAVINE_NO_CACHE: '1' });

  makeTempRepo(({ repo, cacheDir }) => {
    const keyRes = spawnSync(process.execPath, [CACHE_CLI, 'key', 'design', '--root', repo], {
      encoding: 'utf8',
      env: cleanEnv(),
    });
    assert.equal(keyRes.status, 0, keyRes.stderr);
    assert.match(keyRes.stdout.trim(), /^[0-9a-f]{64}$/);

    const missRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'design', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(missRes.status, 1);

    const putRes = spawnSync(
      process.execPath,
      [
        CACHE_CLI,
        'put',
        'design',
        '--root',
        repo,
        '--cache-dir',
        cacheDir,
        '--expected-key',
        keyRes.stdout.trim(),
        '--verdict',
        'design sync: ok; 4 tests, 4 passed',
        '--count',
        '4',
      ],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(putRes.status, 0, putRes.stderr);

    const hitRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'design', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(hitRes.status, 0, hitRes.stderr);
    assert.match(hitRes.stdout, /cached \(design [0-9a-f]{12}\): design sync: ok; 4 tests, 4 passed/);

    const bypassRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'design', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env: cleanEnv({ RAVINE_NO_CACHE: '1' }) },
    );
    assert.equal(bypassRes.status, 1);

    const zeroPutRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'put', 'design', '--root', repo, '--cache-dir', cacheDir, '--verdict', 'ok', '--count', '0'],
      { encoding: 'utf8', env: cleanEnv() },
    );
    assert.equal(zeroPutRes.status, 1);
  });
});
