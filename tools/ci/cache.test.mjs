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
  unlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import os from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  CACHE_SCHEMA_VERSION,
  computeScopeKey,
  getCachedVerdict,
  putCachedVerdict,
  resolveExec,
  runSelfCheck,
} from './cache.mjs';

const CACHE_CLI = fileURLToPath(new URL('./cache.mjs', import.meta.url));
const GIT = resolveExec('git') ?? 'git';

function makeTempRepo(fn) {
  const base = mkdtempSync(join(process.env.ATELIER_TMP ?? os.tmpdir(), 'ravine-cache-test-'));
  const repo = join(base, 'repo');
  const cacheDir = join(base, 'cache');
  mkdirSync(repo, { recursive: true });
  mkdirSync(join(repo, 'design'), { recursive: true });
  mkdirSync(join(repo, 'tools/design'), { recursive: true });
  mkdirSync(join(repo, 'tools/ci'), { recursive: true });
  mkdirSync(join(repo, 'app/Sources/RavineAppUI/DesignSystem'), { recursive: true });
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

  writeFileSync(join(repo, '.gitignore'), 'ignored.tmp\nengine/.zig-cache/\napp/.build/\n');
  writeFileSync(join(repo, 'README.md'), '# Ravine\nSee [engine](engine/src/main.zig).\n');
  writeFileSync(join(repo, 'design/tokens.json'), '{"color":"clay"}\n');
  writeFileSync(join(repo, 'tools/design/sync.mjs'), '// sync\n');
  writeFileSync(join(repo, 'app/Sources/RavineAppUI/DesignSystem/GeneratedDesign.swift'), '// swift\n');
  writeFileSync(join(repo, 'app/Package.swift'), '// pkg\n');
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

test('links scope invalidates on markdown edits and non-markdown path deletions, not non-markdown content edits', () => {
  makeTempRepo(({ repo }) => {
    const k0 = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;

    // Editing contents of existing .zig file does NOT invalidate links key.
    writeFileSync(join(repo, 'engine/src/main.zig'), 'pub fn main() void { _ = 1; }\n');
    const kZigEdit = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.equal(kZigEdit, k0);

    // Editing a markdown file DOES invalidate links key.
    writeFileSync(join(repo, 'README.md'), '# Ravine!\nSee [engine](engine/src/main.zig).\n');
    const kMdEdit = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kMdEdit, k0);

    // Deleting the non-markdown target file DOES invalidate links key (catches broken relative links).
    unlinkSync(join(repo, 'engine/src/main.zig'));
    const kTargetDeleted = computeScopeKey({ root: repo, scope: 'links', toolchain: LINKS_TC }).key;
    assert.notEqual(kTargetDeleted, kMdEdit);
  });
});

test('toolchain version changes invalidate cache keys', () => {
  makeTempRepo(({ repo }) => {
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
      toolchain: NODE_TC,
    });
    assert.equal(put.written, true);
    assert.ok(put.entryPath && existsSync(put.entryPath));

    // Baseline hit passes and preserves "0 skipped" without triggering zero-test rejection.
    const hit = getCachedVerdict({ root: repo, scope: 'ci-checks-tests', cacheDir, toolchain: NODE_TC });
    assert.equal(hit.hit, true);
    assert.equal(hit.receipt?.verdict, verdict);
    assert.equal(hit.receipt?.testCount, 11);

    // RAVINE_NO_CACHE=1 bypasses both get and put cleanly.
    const bypassGet = getCachedVerdict({
      root: repo,
      scope: 'ci-checks-tests',
      cacheDir,
      env: { ...process.env, RAVINE_NO_CACHE: '1' },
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
      env: { ...process.env, RAVINE_NO_CACHE: '1' },
      toolchain: NODE_TC,
    });
    assert.equal(bypassPut.written, false);

    // Corrupt JSON fails closed.
    writeFileSync(put.entryPath, '{"version":1,"status":"passed"');
    assert.equal(getCachedVerdict({ root: repo, scope: 'ci-checks-tests', cacheDir, toolchain: NODE_TC }).hit, false);

    // Non-object JSON fails closed.
    for (const raw of ['[]', 'null', '42', '"passed"']) {
      writeFileSync(put.entryPath, raw);
      assert.equal(getCachedVerdict({ root: repo, scope: 'ci-checks-tests', cacheDir, toolchain: NODE_TC }).hit, false);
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
      const res = getCachedVerdict({ root: repo, scope: 'ci-checks-tests', cacheDir, toolchain: NODE_TC });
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
    const hitOldest = getCachedVerdict({ root: repo, scope: 'design', cacheDir, toolchain: NODE_TC });
    assert.equal(hitOldest.hit, true);

    // Put one more entry with maxEntries=3; only 3 newest receipts remain, including idx 0!
    writeFileSync(join(repo, 'design/tokens.json'), '{"iter":99}\n');
    const finalPut = putCachedVerdict({
      root: repo,
      scope: 'design',
      verdict: 'design ok 99',
      testCount: 4,
      cacheDir,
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
        toolchain: NODE_TC,
      });
      assert.equal(put.written, false);
      const get = getCachedVerdict({
        root: repo,
        scope: 'design',
        cacheDir,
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

  makeTempRepo(({ repo, cacheDir }) => {
    const keyRes = spawnSync(process.execPath, [CACHE_CLI, 'key', 'design', '--root', repo], { encoding: 'utf8' });
    assert.equal(keyRes.status, 0, keyRes.stderr);
    assert.match(keyRes.stdout.trim(), /^[0-9a-f]{64}$/);

    const missRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'design', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8' },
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
        '--verdict',
        'design sync: ok; 4 tests, 4 passed',
        '--count',
        '4',
      ],
      { encoding: 'utf8' },
    );
    assert.equal(putRes.status, 0, putRes.stderr);

    const hitRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'design', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8' },
    );
    assert.equal(hitRes.status, 0, hitRes.stderr);
    assert.match(hitRes.stdout, /cached \(design [0-9a-f]{12}\): design sync: ok; 4 tests, 4 passed/);

    const bypassRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'get', 'design', '--root', repo, '--cache-dir', cacheDir],
      { encoding: 'utf8', env: { ...process.env, RAVINE_NO_CACHE: '1' } },
    );
    assert.equal(bypassRes.status, 1);

    const zeroPutRes = spawnSync(
      process.execPath,
      [CACHE_CLI, 'put', 'design', '--root', repo, '--cache-dir', cacheDir, '--verdict', 'ok', '--count', '0'],
      { encoding: 'utf8' },
    );
    assert.equal(zeroPutRes.status, 1);
  });
});
