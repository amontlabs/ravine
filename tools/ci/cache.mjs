#!/usr/bin/env node
// Content-addressed verdict cache for tools/ci/check.sh (`every-check-runs`, `check-must-catch-a-fault`).
//
// Subcommands:
//   cache.mjs key <scope> [--root <dir>] [--json]
//   cache.mjs get <scope> [--root <dir>] [--cache-dir <dir>] [--json]
//   cache.mjs put <scope> --verdict <text> --count <n> [--root <dir>] [--cache-dir <dir>] [--json]
//   cache.mjs selfcheck

import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import {
  accessSync,
  constants,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  readlinkSync,
  realpathSync,
  renameSync,
  rmSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import os from 'node:os';
import { delimiter, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export const CACHE_SCHEMA_VERSION = 1;
export const MAX_CACHE_ENTRIES = 200;

const CI_INPUTS = Object.freeze([
  'tools/ci/check.sh',
  'tools/ci/common.sh',
  'tools/ci/cache.mjs',
]);

/**
 * @typedef {{
 *   paths: readonly string[],
 *   toolchain: (platform: string) => readonly string[],
 *   linksMode?: boolean,
 * }} ScopeSpec
 */

/** @type {Record<string, ScopeSpec>} */
export const SCOPES = Object.freeze({
  engine: {
    paths: ['engine', 'extensions', 'vm/image/guest-setup.sh', ...CI_INPUTS],
    toolchain: () => ['platform', 'zigTarget', 'zig', 'cc', 'boundaryLibs'],
  },
  'engine-tests': {
    paths: ['engine', 'extensions', 'vm/image/guest-setup.sh', ...CI_INPUTS],
    toolchain: () => ['platform', 'zigTarget', 'zig', 'cc', 'boundaryLibs'],
  },
  'engine-sims': {
    paths: ['engine', 'extensions', 'vm/image/guest-setup.sh', ...CI_INPUTS],
    toolchain: () => ['platform', 'zigTarget', 'zig', 'cc', 'boundaryLibs'],
  },
  app: {
    paths: [
      'app',
      'design',
      'tools/design',
      'engine/include/ravine_client.h',
      'engine/src',
      'engine/build.zig',
      'engine/build.zig.zon',
      'engine/test/e2e_engine.zig',
      'engine/test/support.zig',
      'extensions',
      'vm/image/guest-setup.sh',
      ...CI_INPUTS,
    ],
    toolchain: (platform) =>
      platform.startsWith('Darwin ')
        ? ['platform', 'zigTarget', 'zig', 'cc', 'swift', 'xcodebuild', 'boundaryLibs']
        : ['platform', 'perl', 'python3'],
  },
  tests: {
    paths: ['website', 'plan', 'films', 'tools/plan', 'tools/workshop', 'tools/ci', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
  },
  'website-tests': {
    paths: ['website', 'plan', 'films', 'tools/plan', 'tools/workshop', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
  },
  'plan-tests': {
    paths: ['tools/plan', 'plan', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
  },
  'workshop-tests': {
    paths: ['tools/workshop', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
  },
  'ci-checks-tests': {
    paths: ['tools/ci', 'plan', 'tools/plan'],
    toolchain: () => ['platform', 'node'],
  },
  'website-typecheck': {
    paths: ['website', 'tools/plan', 'tools/workshop', 'tools/design', 'tools/ci'],
    toolchain: () => ['platform', 'node'],
  },
  typecheck: {
    paths: ['website', 'tools/plan', 'tools/workshop', 'tools/design', 'tools/ci'],
    toolchain: () => ['platform', 'node'],
  },
  'website-build': {
    paths: ['website', 'plan', 'films', 'tools/plan', 'tools/workshop', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
  },
  build: {
    paths: ['website', 'plan', 'films', 'tools/plan', 'tools/workshop', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
  },
  design: {
    paths: ['design', 'tools/design', 'app/Sources/RavineAppUI/DesignSystem', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
  },
  links: {
    paths: CI_INPUTS,
    toolchain: () => ['platform', 'lychee'],
    linksMode: true,
  },
  plan: {
    paths: ['plan', 'tools/plan', 'tools/ci/verify-checks.mjs', 'engine', 'app/Tests', 'tools', 'website'],
    toolchain: () => ['platform', 'node'],
  },
});

const ZERO_TEST_PATTERNS = [
  /\b0\s+tests?\b/i,
  /\b0\s+pass(?:ed)?\b/i,
  /\b0\s+test steps?\b/i,
  /\bno\s+tests?\b/i,
  /\bwith\s+0\s+tests?\b/i,
];

/**
 * Resolves `bin` across `pathEnv`, skipping unreadable directories (e.g. inside a sandbox).
 * @param {string} bin
 * @param {string} [pathEnv]
 * @returns {string | null}
 */
export function resolveExec(bin, pathEnv = process.env.PATH ?? '') {
  if (!bin) return null;
  if (bin.includes('/')) {
    try {
      accessSync(bin, constants.X_OK);
      return bin;
    } catch {
      return null;
    }
  }
  for (const dir of pathEnv.split(delimiter)) {
    if (!dir) continue;
    const candidate = join(dir, bin);
    try {
      accessSync(candidate, constants.X_OK);
      return candidate;
    } catch {
      // Skip missing or sandbox-inaccessible PATH entries.
    }
  }
  return null;
}

/**
 * Runs a command safely via `resolveExec` and returns trimmed stdout or `null` on failure.
 * @param {string} bin
 * @param {string[]} args
 * @param {NodeJS.ProcessEnv} [env]
 * @returns {string | null}
 */
function runTool(bin, args, env = process.env) {
  const exe = resolveExec(bin, env.PATH ?? '');
  if (!exe) return null;
  try {
    return execFileSync(exe, args, {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      maxBuffer: 16 * 1024 * 1024,
      env,
    }).trim();
  } catch {
    return null;
  }
}

/**
 * Fingerprints the C boundary libraries linked by `engine/build.zig` (`linkBoundary`).
 * @param {string} platform
 * @param {NodeJS.ProcessEnv} env
 * @returns {string}
 */
function detectBoundaryLibs(platform, env) {
  if (platform.startsWith('Darwin ')) {
    const prefixes = [env.HOMEBREW_PREFIX, '/opt/homebrew', '/usr/local'].filter(
      /** @returns {p is string} */ (p) => typeof p === 'string' && p.length > 0,
    );
    /** @type {string[]} */
    const parts = [];
    for (const [label, rel] of [
      ['openssl', 'opt/openssl@3.6'],
      ['zstd', 'opt/zstd'],
      ['brotli', 'opt/brotli'],
    ]) {
      let resolved = 'missing';
      for (const prefix of prefixes) {
        const candidate = join(prefix, rel);
        try {
          accessSync(candidate, constants.F_OK);
          resolved = runTool('realpath', [candidate], env) ?? readlinkSafe(candidate);
          break;
        } catch {
          // Try next Homebrew prefix.
        }
      }
      parts.push(`${label}=${resolved}`);
    }
    const sdk = runTool('xcrun', ['--sdk', 'macosx', '--show-sdk-version'], env) ?? 'unknown';
    parts.push(`sdk=${sdk}`);
    return parts.join(';');
  }
  const dpkg = runTool(
    'dpkg-query',
    ['-W', '-f=${Package}=${Version};', 'libssl-dev', 'libzstd-dev', 'libbrotli-dev', 'zlib1g-dev'],
    env,
  );
  if (dpkg) return dpkg;
  const pkg = runTool('pkg-config', ['--modversion', 'openssl', 'libzstd', 'libbrotlidec', 'zlib'], env);
  return pkg ? pkg.replace(/\s+/g, ';') : 'system-unknown';
}

/**
 * @param {string} target
 * @returns {string}
 */
function readlinkSafe(target) {
  try {
    return readlinkSync(target, 'utf8');
  } catch {
    return target;
  }
}

/**
 * Detects toolchain metadata required by `scope`.
 * @param {string} scope
 * @param {NodeJS.ProcessEnv} [env]
 * @param {Record<string, string>} [overrides]
 * @returns {{ values: Record<string, string>, unavailable: string[] }}
 */
export function detectToolchain(scope, env = process.env, overrides = {}) {
  const spec = SCOPES[scope];
  if (!spec) throw new Error(`unknown cache scope: ${scope}`);
  const defaultPlatform = `${os.type()} ${os.machine()}`;
  const platform = overrides.platform ?? defaultPlatform;
  const keys = spec.toolchain(platform);
  /** @type {Record<string, string>} */
  const values = {};
  /** @type {string[]} */
  const unavailable = [];

  for (const key of keys) {
    if (overrides[key] !== undefined) {
      values[key] = overrides[key];
      if (values[key] === 'unavailable') unavailable.push(key);
      continue;
    }
    /** @type {string | null} */
    let val = null;
    if (key === 'platform') {
      val = defaultPlatform;
    } else if (key === 'zigTarget') {
      const arch = os.machine();
      val = platform.startsWith('Darwin ') ? (arch === 'arm64' ? 'aarch64-macos.15.0' : `${arch}-macos.15.0`) : 'native';
    } else if (key === 'node') {
      val = process.version;
    } else if (key === 'zig') {
      val = runTool(env.ZIG || 'zig', ['version'], env);
    } else if (key === 'cc') {
      val = runTool(env.CC || 'cc', ['--version'], env);
    } else if (key === 'swift') {
      val = runTool('swift', ['--version'], env);
    } else if (key === 'xcodebuild') {
      val = runTool('xcodebuild', ['-version'], env);
    } else if (key === 'lychee') {
      val = runTool(env.LYCHEE || 'lychee', ['--version'], env);
    } else if (key === 'perl') {
      val = runTool('perl', ['-e', 'print $]'], env);
    } else if (key === 'python3') {
      val = runTool('python3', ['--version'], env);
    } else if (key === 'boundaryLibs') {
      val = detectBoundaryLibs(platform, env);
    }
    if (val === null) {
      values[key] = 'unavailable';
      unavailable.push(key);
    } else {
      values[key] = val;
    }
  }
  return { values, unavailable };
}

/**
 * Lists tracked and untracked non-ignored files under `pathspecs` via `git ls-files`.
 * @param {string} root
 * @param {readonly string[]} pathspecs
 * @param {NodeJS.ProcessEnv} [env]
 * @returns {string[]}
 */
export function listClosureFiles(root, pathspecs, env = process.env) {
  const git = resolveExec('git', env.PATH ?? '');
  if (!git) throw new Error('git executable not found on PATH');
  const args = ['-C', root, 'ls-files', '-co', '--exclude-standard', '-z'];
  if (pathspecs.length > 0) args.push('--', ...pathspecs);
  const raw = execFileSync(git, args, {
    encoding: 'buffer',
    stdio: ['ignore', 'pipe', 'pipe'],
    maxBuffer: 128 * 1024 * 1024,
    env,
  });
  /** @type {Set<string>} */
  const unique = new Set();
  let start = 0;
  for (let i = 0; i < raw.length; i += 1) {
    if (raw[i] === 0) {
      if (i > start) unique.add(raw.subarray(start, i).toString('utf8'));
      start = i + 1;
    }
  }
  if (start < raw.length) unique.add(raw.subarray(start).toString('utf8'));
  return [...unique].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
}

/**
 * Computes the deterministic SHA-256 content-addressed cache key for `scope`.
 * @param {{
 *   root: string,
 *   scope: string,
 *   env?: NodeJS.ProcessEnv,
 *   toolchain?: Record<string, string>,
 * }} options
 * @returns {{
 *   scope: string,
 *   key: string,
 *   fileCount: number,
 *   toolchain: Record<string, string>,
 *   unavailableToolchain: string[],
 * }}
 */
export function computeScopeKey({ root, scope, env = process.env, toolchain: overrides }) {
  const spec = SCOPES[scope];
  if (!spec) throw new Error(`unknown cache scope: ${scope}`);
  const absRoot = resolve(root);
  const { values: toolchain, unavailable } = detectToolchain(scope, env, overrides);

  /** @type {string[]} */
  let files;
  /** @type {string[] | null} */
  let repoManifestPaths = null;

  if (spec.linksMode) {
    const allRepoFiles = listClosureFiles(absRoot, [], env);
    repoManifestPaths = allRepoFiles;
    const mdFiles = allRepoFiles.filter((rel) => rel.endsWith('.md'));
    const extraFiles = listClosureFiles(absRoot, spec.paths, env);
    files = [...new Set([...mdFiles, ...extraFiles])].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  } else {
    files = listClosureFiles(absRoot, spec.paths, env);
  }

  const hash = createHash('sha256');
  hash.update(`ravine-check-cache-v${CACHE_SCHEMA_VERSION}\0`);
  hash.update(`scope:${scope}\0`);

  for (const k of Object.keys(toolchain).sort()) {
    hash.update(`toolchain:${k}\0${toolchain[k]}\0`);
  }

  if (repoManifestPaths) {
    for (const rel of repoManifestPaths) {
      const abs = join(absRoot, rel);
      try {
        lstatSync(abs);
        hash.update(`repo-path:${rel}\0`);
      } catch {
        // Deleted tracked file does not exist in working tree.
      }
    }
  }

  let hashedCount = 0;
  for (const rel of files) {
    const abs = join(absRoot, rel);
    let st;
    try {
      st = lstatSync(abs);
    } catch {
      // Tracked file deleted in working tree; omit so working tree == committed deletion.
      continue;
    }
    if (st.isSymbolicLink()) {
      const target = readlinkSync(abs, 'utf8');
      hash.update(`file:${rel}\0mode:120000\0len:${Buffer.byteLength(target)}\0${target}\0`);
      hashedCount += 1;
    } else if (st.isFile()) {
      const mode = (st.mode & 0o100) !== 0 ? '100755' : '100644';
      const content = readFileSync(abs);
      hash.update(`file:${rel}\0mode:${mode}\0len:${content.length}\0`);
      hash.update(content);
      hash.update('\0');
      hashedCount += 1;
    }
  }

  return {
    scope,
    key: hash.digest('hex'),
    fileCount: hashedCount,
    toolchain,
    unavailableToolchain: overrides ? [] : unavailable,
  };
}

/**
 * Resolves the verdict cache directory.
 * @param {NodeJS.ProcessEnv} [env]
 * @param {string} [explicitDir]
 * @returns {string}
 */
export function resolveCacheDir(env = process.env, explicitDir) {
  if (explicitDir && explicitDir.trim() !== '') return resolve(explicitDir);
  if (env.RAVINE_CHECK_CACHE_DIR && env.RAVINE_CHECK_CACHE_DIR.trim() !== '') {
    return resolve(env.RAVINE_CHECK_CACHE_DIR);
  }
  const xdg = env.XDG_CACHE_HOME && env.XDG_CACHE_HOME.trim() !== ''
    ? env.XDG_CACHE_HOME
    : join(env.HOME || os.homedir(), '.cache');
  return join(xdg, 'ravine', 'check-cache');
}

/**
 * Validates a parsed receipt object strictly (fail-closed).
 * @param {unknown} raw
 * @param {string} expectedScope
 * @param {string} expectedKey
 * @returns {{ ok: true, receipt: { version: number, scope: string, key: string, status: 'passed', testCount: number, verdict: string, createdAt: string } } | { ok: false, reason: string }}
 */
export function validateReceipt(raw, expectedScope, expectedKey) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return { ok: false, reason: 'receipt is not a JSON object' };
  }
  const obj = /** @type {Record<string, unknown>} */ (raw);
  if (obj.version !== CACHE_SCHEMA_VERSION) {
    return { ok: false, reason: `unexpected receipt version: ${String(obj.version)}` };
  }
  if (obj.scope !== expectedScope) {
    return { ok: false, reason: `scope mismatch: expected ${expectedScope}, got ${String(obj.scope)}` };
  }
  if (typeof obj.key !== 'string' || !/^[0-9a-f]{64}$/.test(obj.key) || obj.key !== expectedKey) {
    return { ok: false, reason: 'cache key mismatch' };
  }
  if (obj.status !== 'passed') {
    return { ok: false, reason: `status is not passed: ${String(obj.status)}` };
  }
  if (typeof obj.verdict !== 'string' || obj.verdict.trim().length === 0) {
    return { ok: false, reason: 'missing or empty verdict' };
  }
  for (const pat of ZERO_TEST_PATTERNS) {
    if (pat.test(obj.verdict)) {
      return { ok: false, reason: `verdict reports zero tests: ${obj.verdict}` };
    }
  }
  if (typeof obj.testCount !== 'number' || !Number.isInteger(obj.testCount) || obj.testCount < 1) {
    return { ok: false, reason: `invalid or zero testCount: ${String(obj.testCount)}` };
  }
  if (typeof obj.createdAt !== 'string' || !Number.isFinite(Date.parse(obj.createdAt))) {
    return { ok: false, reason: 'missing or invalid createdAt timestamp' };
  }
  return {
    ok: true,
    receipt: {
      version: CACHE_SCHEMA_VERSION,
      scope: obj.scope,
      key: obj.key,
      status: 'passed',
      testCount: obj.testCount,
      verdict: obj.verdict.trim(),
      createdAt: obj.createdAt,
    },
  };
}

/**
 * Looks up a cached verdict receipt; fails closed on miss, bypass, corruption, or schema mismatch.
 * @param {{
 *   root: string,
 *   scope: string,
 *   cacheDir?: string,
 *   env?: NodeJS.ProcessEnv,
 *   toolchain?: Record<string, string>,
 * }} options
 */
export function getCachedVerdict({ root, scope, cacheDir, env = process.env, toolchain }) {
  if (env.RAVINE_NO_CACHE === '1') {
    return { hit: false, reason: 'bypassed by RAVINE_NO_CACHE=1' };
  }
  const computed = computeScopeKey({ root, scope, env, toolchain });
  if (computed.unavailableToolchain.length > 0) {
    return {
      hit: false,
      key: computed.key,
      reason: `unavailable toolchain: ${computed.unavailableToolchain.join(', ')}`,
    };
  }
  const dir = resolveCacheDir(env, cacheDir);
  const entryPath = join(dir, scope, `${computed.key}.json`);
  let text;
  try {
    text = readFileSync(entryPath, 'utf8');
  } catch {
    return { hit: false, key: computed.key, reason: 'cache miss' };
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    return { hit: false, key: computed.key, reason: 'corrupted receipt JSON' };
  }
  const check = validateReceipt(parsed, scope, computed.key);
  if (!check.ok) {
    return { hit: false, key: computed.key, reason: check.reason };
  }
  try {
    const now = new Date();
    utimesSync(entryPath, now, now);
  } catch {
    // Ignore read-only/sandbox utime failure on cache hit.
  }
  return { hit: true, key: computed.key, entryPath, receipt: check.receipt };
}

/**
 * Prunes oldest cached receipts when total `.json` files under `cacheDir` exceed `maxEntries`.
 * @param {string} cacheDir
 * @param {number} [maxEntries]
 */
export function pruneCacheDir(cacheDir, maxEntries = MAX_CACHE_ENTRIES) {
  /** @type {{ path: string, mtimeMs: number }[]} */
  const files = [];
  let scopeDirs;
  try {
    scopeDirs = readdirSync(cacheDir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const dirent of scopeDirs) {
    if (!dirent.isDirectory()) continue;
    const subDir = join(cacheDir, dirent.name);
    let children;
    try {
      children = readdirSync(subDir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const child of children) {
      if (!child.isFile()) continue;
      if (!child.name.endsWith('.json')) continue;
      const full = join(subDir, child.name);
      try {
        const st = lstatSync(full);
        files.push({ path: full, mtimeMs: st.mtimeMs });
      } catch {
        // Ignore concurrent deletion.
      }
    }
  }
  if (files.length <= maxEntries) return;
  files.sort((a, b) => (b.mtimeMs !== a.mtimeMs ? b.mtimeMs - a.mtimeMs : a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
  for (const victim of files.slice(maxEntries)) {
    try {
      unlinkSync(victim.path);
    } catch {
      // Ignore concurrent deletion / permission error.
    }
  }
}

/**
 * @param {unknown} err
 * @returns {boolean}
 */
function isUnwritableFsError(err) {
  if (!err || typeof err !== 'object' || !('code' in err)) return false;
  const code = /** @type {{ code?: unknown }} */ (err).code;
  return code === 'EACCES' || code === 'EPERM' || code === 'EROFS';
}

/**
 * Atomically writes a verified passing verdict receipt to the cache.
 * @param {{
 *   root: string,
 *   scope: string,
 *   verdict: string,
 *   testCount: number,
 *   cacheDir?: string,
 *   env?: NodeJS.ProcessEnv,
 *   toolchain?: Record<string, string>,
 *   maxEntries?: number,
 * }} options
 */
export function putCachedVerdict({
  root,
  scope,
  verdict,
  testCount,
  cacheDir,
  env = process.env,
  toolchain,
  maxEntries = MAX_CACHE_ENTRIES,
}) {
  if (env.RAVINE_NO_CACHE === '1') {
    return { written: false, reason: 'bypassed by RAVINE_NO_CACHE=1' };
  }
  const computed = computeScopeKey({ root, scope, env, toolchain });
  if (computed.unavailableToolchain.length > 0) {
    return {
      written: false,
      key: computed.key,
      reason: `unavailable toolchain: ${computed.unavailableToolchain.join(', ')}`,
    };
  }
  const candidate = {
    version: CACHE_SCHEMA_VERSION,
    scope,
    key: computed.key,
    status: /** @type {const} */ ('passed'),
    testCount,
    verdict: verdict.trim(),
    createdAt: new Date().toISOString(),
  };
  const check = validateReceipt(candidate, scope, computed.key);
  if (!check.ok) {
    throw new Error(`refusing to cache invalid receipt: ${check.reason}`);
  }
  const dir = resolveCacheDir(env, cacheDir);
  const scopeDir = join(dir, scope);
  const entryPath = join(scopeDir, `${computed.key}.json`);
  const tmpPath = `${entryPath}.tmp.${process.pid}.${Date.now()}`;
  try {
    mkdirSync(scopeDir, { recursive: true });
    writeFileSync(tmpPath, `${JSON.stringify(check.receipt, null, 2)}\n`, { encoding: 'utf8', mode: 0o644 });
    renameSync(tmpPath, entryPath);
    pruneCacheDir(dir, maxEntries);
    return { written: true, key: computed.key, entryPath, receipt: check.receipt };
  } catch (err) {
    try {
      unlinkSync(tmpPath);
    } catch {
      // Ignore missing temp file.
    }
    if (isUnwritableFsError(err)) {
      return { written: false, key: computed.key, reason: 'cache directory is not writable' };
    }
    throw err;
  }
}

/**
 * Self-check verifying key invalidation, fail-closed receipt validation, and RAVINE_NO_CACHE=1.
 * @param {NodeJS.ProcessEnv} [env]
 */
export function runSelfCheck(env = process.env) {
  const base = mkdtempSync(join(env.ATELIER_TMP ?? os.tmpdir(), 'ravine-cache-selfcheck-'));
  const repo = join(base, 'repo');
  const cacheDir = join(base, 'cache');
  const git = resolveExec('git', env.PATH ?? '');
  if (!git) throw new Error('git executable not found');
  try {
    mkdirSync(join(repo, 'design'), { recursive: true });
    mkdirSync(join(repo, 'tools', 'ci'), { recursive: true });
    mkdirSync(join(repo, 'tools', 'design'), { recursive: true });
    writeFileSync(join(repo, '.gitignore'), 'ignored.txt\n');
    writeFileSync(join(repo, 'design', 'tokens.json'), '{"a":1}\n');
    writeFileSync(join(repo, 'tools', 'design', 'sync.mjs'), '// sync\n');
    for (const f of CI_INPUTS) writeFileSync(join(repo, f), '// ci\n');
    execFileSync(git, ['-C', repo, 'init', '-q'], { stdio: 'ignore' });
    execFileSync(git, ['-C', repo, 'add', '.gitignore', 'design/tokens.json', 'tools/'], { stdio: 'ignore' });

    const tc1 = { platform: 'Darwin arm64', node: 'v26.13.1' };
    const k1 = computeScopeKey({ root: repo, scope: 'design', env, toolchain: tc1 }).key;

    // 1. 1-byte source mutation invalidates key.
    writeFileSync(join(repo, 'design', 'tokens.json'), '{"a":2}\n');
    const k2 = computeScopeKey({ root: repo, scope: 'design', env, toolchain: tc1 }).key;
    if (k1 === k2) throw new Error('1-byte source mutation did not change key');

    // 2. Untracked non-ignored file invalidates key.
    writeFileSync(join(repo, 'design', 'extra.json'), '{"b":1}\n');
    const k3 = computeScopeKey({ root: repo, scope: 'design', env, toolchain: tc1 }).key;
    if (k2 === k3) throw new Error('untracked file did not change key');

    // 3. Gitignored file leaves key unchanged.
    writeFileSync(join(repo, 'ignored.txt'), 'noise\n');
    const k3Ignored = computeScopeKey({ root: repo, scope: 'design', env, toolchain: tc1 }).key;
    if (k3 !== k3Ignored) throw new Error('gitignored file changed key');

    // 4. Toolchain version change invalidates key.
    const k4 = computeScopeKey({ root: repo, scope: 'design', env, toolchain: { platform: 'Darwin arm64', node: 'v26.14.0' } }).key;
    if (k3 === k4) throw new Error('toolchain change did not change key');

    // 5. put + get hit.
    const putRes = putCachedVerdict({
      root: repo,
      scope: 'design',
      verdict: 'design sync: ok (5 files up to date); node: 4 tests, 4 passed, 0 skipped or todo',
      testCount: 4,
      cacheDir,
      env,
      toolchain: tc1,
    });
    if (!putRes.written || !putRes.entryPath) throw new Error('putCachedVerdict failed to write');
    const hit = getCachedVerdict({ root: repo, scope: 'design', cacheDir, env, toolchain: tc1 });
    if (!hit.hit) throw new Error(`expected cache hit, got: ${hit.reason}`);

    // 6. RAVINE_NO_CACHE=1 bypasses cache.
    const bypass = getCachedVerdict({
      root: repo,
      scope: 'design',
      cacheDir,
      env: { ...env, RAVINE_NO_CACHE: '1' },
      toolchain: tc1,
    });
    if (bypass.hit) throw new Error('RAVINE_NO_CACHE=1 returned a cache hit');

    // 7. Corrupted receipt JSON, wrong status, missing verdict, and zero tests all fail closed.
    writeFileSync(putRes.entryPath, '{truncated');
    if (getCachedVerdict({ root: repo, scope: 'design', cacheDir, env, toolchain: tc1 }).hit) {
      throw new Error('corrupted JSON receipt returned hit');
    }
    for (const bad of [
      { ...putRes.receipt, status: 'failed' },
      { ...putRes.receipt, verdict: '' },
      { ...putRes.receipt, testCount: 0 },
      { ...putRes.receipt, verdict: 'node: 0 tests, 0 passed' },
    ]) {
      writeFileSync(putRes.entryPath, JSON.stringify(bad));
      if (getCachedVerdict({ root: repo, scope: 'design', cacheDir, env, toolchain: tc1 }).hit) {
        throw new Error(`invalid receipt returned hit: ${JSON.stringify(bad)}`);
      }
    }
  } finally {
    rmSync(base, { recursive: true, force: true });
  }
}

/**
 * @param {string[]} argv
 * @returns {number}
 */
function cli(argv) {
  const cmd = argv[0];
  if (!cmd || cmd === '--help' || cmd === '-h') {
    process.stderr.write(
      'usage: cache.mjs <key|get|put|selfcheck> [<scope>] [--root <dir>] [--cache-dir <dir>] [--verdict <text>] [--count <n>] [--json]\n',
    );
    return cmd ? 0 : 2;
  }

  if (cmd === 'selfcheck') {
    try {
      runSelfCheck();
      process.stdout.write('cache selfcheck: ok\n');
      return 0;
    } catch (err) {
      process.stderr.write(`cache selfcheck failed: ${err instanceof Error ? err.message : String(err)}\n`);
      return 1;
    }
  }

  const scope = argv[1];
  if (!scope || scope.startsWith('-')) {
    process.stderr.write('error: missing <scope>\n');
    return 2;
  }
  if (!SCOPES[scope]) {
    process.stderr.write(`error: unknown cache scope '${scope}'\n`);
    return 2;
  }

  let root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
  /** @type {string | undefined} */
  let cacheDir;
  /** @type {string | undefined} */
  let verdict;
  /** @type {number | undefined} */
  let testCount;
  let jsonOut = false;

  for (let i = 2; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--root') root = resolve(argv[++i] ?? '');
    else if (arg === '--cache-dir') cacheDir = argv[++i];
    else if (arg === '--verdict') verdict = argv[++i];
    else if (arg === '--count' || arg === '--tests') {
      const raw = argv[++i];
      const n = Number(raw);
      if (!Number.isInteger(n) || n < 0) {
        process.stderr.write(`error: invalid integer for ${arg}: ${String(raw)}\n`);
        return 2;
      }
      testCount = n;
    } else if (arg === '--json') jsonOut = true;
    else {
      process.stderr.write(`error: unknown option '${arg}'\n`);
      return 2;
    }
  }

  if (cmd === 'key') {
    const res = computeScopeKey({ root, scope });
    if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
    else process.stdout.write(`${res.key}\n`);
    return 0;
  }

  if (cmd === 'get') {
    const res = getCachedVerdict({ root, scope, cacheDir });
    if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
    if (!res.hit || !res.receipt) return 1;
    if (!jsonOut) {
      process.stdout.write(`cached (${scope} ${res.key.slice(0, 12)}): ${res.receipt.verdict}\n`);
    }
    return 0;
  }

  if (cmd === 'put') {
    if (verdict === undefined || testCount === undefined) {
      process.stderr.write('error: put requires --verdict <text> and --count <n>\n');
      return 2;
    }
    try {
      const res = putCachedVerdict({ root, scope, verdict, testCount, cacheDir });
      if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      else if (res.written && res.key) {
        process.stdout.write(`cached (${scope} ${res.key.slice(0, 12)}): stored\n`);
      } else if (res.reason) {
        process.stderr.write(`cache note (${scope}): ${res.reason}\n`);
      }
      return 0;
    } catch (err) {
      process.stderr.write(`error: ${err instanceof Error ? err.message : String(err)}\n`);
      return 1;
    }
  }

  process.stderr.write(`error: unknown subcommand '${cmd}'\n`);
  return 2;
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  process.exit(cli(process.argv.slice(2)));
}
