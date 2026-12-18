#!/usr/bin/env node
// Content-addressed verdict cache for tools/ci/check.sh (`every-check-runs`, `check-must-catch-a-fault`).
//
// Subcommands:
//   cache.mjs key <scope> [--root <dir>] [--json]
//   cache.mjs get <scope> [--root <dir>] [--cache-dir <dir>] [--print-key] [--json]
//   cache.mjs put <scope> --verdict <text> --count <n> [--expected-key <hex>] [--root <dir>] [--cache-dir <dir>] [--json]
//   cache.mjs batch-get <scope1> [<scope2> ...] [--root <dir>] [--cache-dir <dir>] [--json]
//   cache.mjs engine-plan <prod|tiny|tests|sims|all> [--root <dir>] [--cache-dir <dir>] [--json]
//   cache.mjs batch-put [--root <dir>] [--cache-dir <dir>] [--input <file>] [--json]
//   cache.mjs selfcheck

import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import {
  accessSync,
  constants,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  readlinkSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import os from 'node:os';
import { delimiter, dirname, isAbsolute, join, posix, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

export const CACHE_SCHEMA_VERSION = 1;
export const MAX_CACHE_ENTRIES = 2000;

const CI_INPUTS = Object.freeze([
  'tools/ci/check.sh',
  'tools/ci/common.sh',
  'tools/ci/cache.mjs',
]);

const APP_SWIFT_TESTS_LIB = 'tools/ci/lib/swift-tests.sh';

const ENGINE_TOOLCHAIN = Object.freeze(['platform', 'zigTarget', 'zig', 'cc', 'boundaryLibs']);

const FULL_ENGINE_FALLBACK_PATHS = Object.freeze([
  'engine',
  'extensions',
  'vm/image/guest-setup.sh',
  ...CI_INPUTS,
]);

/**
 * Ordered definition of Ravine's six deterministic engine simulators (`engine/build.zig`).
 * @type {Readonly<Record<string, { module: string, limitsProfile: 'prod' | 'tiny', optimize: 'safe' }>>}
 */
export const ENGINE_SIMULATORS = Object.freeze({
  sim: Object.freeze({ module: 'sim', limitsProfile: 'prod', optimize: 'safe' }),
  'sim-tiny': Object.freeze({ module: 'sim', limitsProfile: 'tiny', optimize: 'safe' }),
  'loop-sim': Object.freeze({ module: 'loop_sim', limitsProfile: 'prod', optimize: 'safe' }),
  'matcher-sim': Object.freeze({ module: 'matcher_sim', limitsProfile: 'prod', optimize: 'safe' }),
  'storage-sim': Object.freeze({ module: 'storage_sim', limitsProfile: 'prod', optimize: 'safe' }),
  'helper-sim': Object.freeze({ module: 'helper_sim', limitsProfile: 'prod', optimize: 'safe' }),
});

const ENGINE_SIMULATOR_ORDER = Object.freeze(Object.keys(ENGINE_SIMULATORS));

const APP_OVERRIDE_ENV_KEYS = Object.freeze([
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
]);

const APP_STAGED_DIRS = Object.freeze([
  'app/.vm-out',
  'app/.linux-x86_64-out',
]);

const LYCHEE_CONFIG_FILES = Object.freeze([
  'lychee.toml',
  '.lycheeignore',
]);

/**
 * @typedef {{
 *   paths: readonly string[],
 *   excludePaths?: readonly string[],
 *   toolchain: (platform: string) => readonly string[],
 *   linksMode?: boolean,
 *   websiteMode?: boolean,
 *   appMode?: boolean,
 *   granularKind?: 'preflight',
 * }} ScopeSpec
 */

/** @type {Record<string, ScopeSpec>} */
export const SCOPES = Object.freeze({
  engine: {
    paths: ['engine', 'extensions', 'vm/image/guest-setup.sh', ...CI_INPUTS],
    toolchain: () => ENGINE_TOOLCHAIN,
  },
  'engine-tests': {
    paths: ['engine', 'extensions', 'vm/image/guest-setup.sh', ...CI_INPUTS],
    toolchain: () => ENGINE_TOOLCHAIN,
  },
  'engine-sims': {
    paths: ['engine', 'extensions', 'vm/image/guest-setup.sh', ...CI_INPUTS],
    toolchain: () => ENGINE_TOOLCHAIN,
  },
  'engine-preflight': {
    paths: CI_INPUTS,
    toolchain: () => ENGINE_TOOLCHAIN,
    granularKind: 'preflight',
  },
  app: {
    paths: [
      'app',
      'design',
      'tools/design',
      'engine/entitlements',
      'engine/include/ravine_client.h',
      'engine/src',
      'engine/build.zig',
      'engine/build.zig.zon',
      'engine/test/e2e_engine.zig',
      'engine/test/support.zig',
      'extensions',
      'vm/image/guest-setup.sh',
      ...CI_INPUTS,
      APP_SWIFT_TESTS_LIB,
    ],
    toolchain: (platform) =>
      platform.startsWith('Darwin ')
        ? ['platform', 'zigTarget', 'zig', 'cc', 'swift', 'xcodebuild', 'perl', 'python3', 'node', 'boundaryLibs']
        : ['platform', 'perl', 'python3'],
    appMode: true,
  },
  'website-tests': {
    paths: ['website', 'plan', 'films', 'tools/plan', 'tools/workshop', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
    websiteMode: true,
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
    paths: ['tools/ci', 'plan', 'tools/plan', 'engine', 'extensions', 'vm/image/guest-setup.sh'],
    excludePaths: [APP_SWIFT_TESTS_LIB],
    toolchain: () => ['platform', 'node'],
  },
  'website-typecheck': {
    paths: ['website', 'tools/plan', 'tools/workshop', 'tools/design', 'tools/ci'],
    excludePaths: [APP_SWIFT_TESTS_LIB],
    toolchain: () => ['platform', 'node'],
  },
  'website-build': {
    paths: ['website', 'plan', 'films', 'tools/plan', 'tools/workshop', ...CI_INPUTS],
    toolchain: () => ['platform', 'node'],
    websiteMode: true,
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
});

const ZERO_TEST_PATTERNS = [
  /\b0\s+tests?\b/i,
  /\b0\s+pass(?:ed)?\b/i,
  /\b0\s+test steps?\b/i,
  /\bno\s+tests?\b/i,
  /\bwith\s+0\s+tests?\b/i,
];

const ZIG_IDENT_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;

/**
 * @typedef {{
 *   kind: 'preflight',
 *   limitsProfile: 'prod',
 *   optimize: 'safe',
 * } | {
 *   kind: 'test-prod',
 *   moduleName: string,
 *   limitsProfile: 'prod',
 *   optimize: 'auto',
 * } | {
 *   kind: 'test-tiny',
 *   moduleName: string,
 *   limitsProfile: 'tiny',
 *   optimize: 'auto',
 * } | {
 *   kind: 'sim',
 *   simName: string,
 *   moduleName: string,
 *   limitsProfile: 'prod' | 'tiny',
 *   optimize: 'safe',
 * }} GranularScopeDescriptor
 */

/**
 * Parses a granular engine scope string into its descriptor, or `null` if not a granular engine scope.
 * @param {string} scope
 * @returns {GranularScopeDescriptor | null}
 */
export function parseGranularScope(scope) {
  if (scope === 'engine-preflight') {
    return { kind: 'preflight', limitsProfile: 'prod', optimize: 'safe' };
  }
  if (scope.startsWith('engine-test-prod:')) {
    const moduleName = scope.slice('engine-test-prod:'.length);
    if (!ZIG_IDENT_RE.test(moduleName)) return null;
    return { kind: 'test-prod', moduleName, limitsProfile: 'prod', optimize: 'auto' };
  }
  if (scope.startsWith('engine-test-tiny:')) {
    const moduleName = scope.slice('engine-test-tiny:'.length);
    if (!ZIG_IDENT_RE.test(moduleName)) return null;
    return { kind: 'test-tiny', moduleName, limitsProfile: 'tiny', optimize: 'auto' };
  }
  if (scope.startsWith('engine-sim:')) {
    const simName = scope.slice('engine-sim:'.length);
    const simDef = Object.prototype.hasOwnProperty.call(ENGINE_SIMULATORS, simName)
      ? ENGINE_SIMULATORS[simName]
      : undefined;
    if (!simDef) return null;
    return {
      kind: 'sim',
      simName,
      moduleName: simDef.module,
      limitsProfile: simDef.limitsProfile,
      optimize: simDef.optimize,
    };
  }
  return null;
}

/**
 * Returns true if `scope` is a known static scope or syntactically valid granular engine scope.
 * @param {string} scope
 * @returns {boolean}
 */
function isKnownScopeSyntax(scope) {
  return Boolean(SCOPES[scope] || parseGranularScope(scope));
}

/**
 * Resolves the toolchain selector for static and granular scopes.
 * @param {string} scope
 * @returns {(platform: string) => readonly string[]}
 */
function getScopeToolchainFn(scope) {
  const spec = SCOPES[scope];
  if (spec) return spec.toolchain;
  if (parseGranularScope(scope)) return () => ENGINE_TOOLCHAIN;
  throw new Error(`unknown cache scope: ${scope}`);
}

/**
 * Converts a validated scope name into a filesystem-safe cache subdirectory name (portable across
 * APFS, Linux, tar, and GitHub Actions cache archives without colons in path segments).
 * @param {string} scope
 * @returns {string}
 */
function scopeDirName(scope) {
  if (!scope || scope.includes('/') || scope.includes('\\') || scope.includes('\0') || scope.includes('..')) {
    throw new Error(`invalid cache scope name: ${scope}`);
  }
  return scope.replaceAll(':', '__');
}

/**
 * @typedef {{
 *   kind: 'missing',
 * } | {
 *   kind: 'file',
 *   mode: '100755' | '100644',
 *   len: number,
 *   sha256: string,
 * } | {
 *   kind: 'symlink',
 *   ok: true,
 *   linkTarget: string,
 *   targetKind: 'file',
 *   mode: '100755' | '100644',
 *   len: number,
 *   sha256: string,
 * } | {
 *   kind: 'symlink',
 *   ok: true,
 *   linkTarget: string,
 *   targetKind: 'dangling',
 * } | {
 *   kind: 'symlink',
 *   ok: true,
 *   linkTarget: string,
 *   targetKind: 'non-file',
 *   reason: string,
 * } | {
 *   kind: 'symlink',
 *   ok: false,
 *   linkTarget: string,
 *   reason: string,
 * } | {
 *   kind: 'gitlink',
 *   sha: string,
 * } | {
 *   kind: 'unexpected-dir',
 *   reason: string,
 * } | {
 *   kind: 'unsupported',
 *   reason: string,
 * }} CachedFsEntry
 */

/**
 * @typedef {{
 *   kind: 'import' | 'embedFile',
 *   target: string,
 * } | {
 *   kind: 'ambiguous',
 *   reason: string,
 * }} ZigDirective
 */

/**
 * @typedef {{
 *   name: string,
 *   root: string,
 *   imports: string[],
 *   libc: boolean,
 *   tested: boolean,
 *   tiny: boolean,
 *   testSafe: boolean,
 *   header: boolean,
 *   ravine_bin: boolean,
 *   native: boolean,
 *   step: string | null,
 *   about: string,
 * }} EngineModuleSpec
 */

/**
 * @typedef {{
 *   ok: true,
 *   modules: EngineModuleSpec[],
 *   modulesByName: Map<string, EngineModuleSpec>,
 *   suiteImports: string[],
 *   shippedExtensions: string[],
 *   shippedFiles: { ext: string, file: string, embed: string }[],
 *   anonymousImports: Map<string, string>,
 *   fmtPaths: string[],
 *   fmtOk: boolean,
 *   fmtError?: string,
 *   boundaryCPaths: string[],
 * } | {
 *   ok: false,
 *   reason: string,
 * }} EngineBuildGraphResult
 */

/**
 * @typedef {{
 *   ok: true,
 *   files: string[],
 * } | {
 *   ok: false,
 *   reason: string,
 * }} ZigClosureResult
 */

/**
 * Per-invocation in-memory memoization context shared across batch operations.
 * @typedef {{
 *   absRoot: string,
 *   realRoot: string,
 *   env: NodeJS.ProcessEnv,
 *   toolchainCache: Map<string, string | null>,
 *   allClosureFiles: string[] | null,
 *   gitListCache: Map<string, string[]>,
 *   entryCache: Map<string, CachedFsEntry>,
 *   zigDirectivesCache: Map<string, { ok: true, directives: ZigDirective[] } | { ok: false, reason: string }>,
 *   engineBuildGraph: EngineBuildGraphResult | null,
 *   moduleClosureCache: Map<string, ZigClosureResult>,
 * }} CacheSession
 */

/**
 * Creates a fresh per-invocation memoization session.
 * @param {string} absRoot
 * @param {string} realRoot
 * @param {NodeJS.ProcessEnv} env
 * @returns {CacheSession}
 */
function createCacheSession(absRoot, realRoot, env) {
  return {
    absRoot,
    realRoot,
    env,
    toolchainCache: new Map(),
    allClosureFiles: null,
    gitListCache: new Map(),
    entryCache: new Map(),
    zigDirectivesCache: new Map(),
    engineBuildGraph: null,
    moduleClosureCache: new Map(),
  };
}

/**
 * Resolves the temporary directory, treating empty/whitespace `ATELIER_TMP` as unset.
 * @param {NodeJS.ProcessEnv} [env]
 * @returns {string}
 */
export function resolveTmpDir(env = process.env) {
  return env.ATELIER_TMP && env.ATELIER_TMP.trim() !== '' ? env.ATELIER_TMP : os.tmpdir();
}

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
 * Returns `null` when required probes fail so the caller fails closed (`unavailable`).
 * @param {string} platform
 * @param {NodeJS.ProcessEnv} env
 * @returns {string | null}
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
      /** @type {string | null} */
      let resolved = null;
      for (const prefix of prefixes) {
        const candidate = join(prefix, rel);
        try {
          accessSync(candidate, constants.F_OK);
          resolved = realpathSync(candidate);
          break;
        } catch {
          // Try next Homebrew prefix.
        }
      }
      if (!resolved) return null;
      parts.push(`${label}=${resolved}`);
    }
    const sdk = runTool('xcrun', ['--sdk', 'macosx', '--show-sdk-version'], env);
    if (!sdk) return null;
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
  return pkg ? pkg.replace(/\s+/g, ';') : null;
}

/**
 * Detects toolchain metadata required by `scope`, optionally reusing a per-invocation `session`.
 * @param {string} scope
 * @param {NodeJS.ProcessEnv} [env]
 * @param {Record<string, string>} [overrides]
 * @param {CacheSession} [session]
 * @returns {{ values: Record<string, string>, unavailable: string[] }}
 */
export function detectToolchain(scope, env = process.env, overrides = {}, session) {
  const toolchainFn = getScopeToolchainFn(scope);
  const defaultPlatform = `${os.type()} ${os.machine()}`;
  const platform = overrides.platform ?? defaultPlatform;
  const keys = toolchainFn(platform);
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
    const memoKey = `${platform}\0${key}`;
    /** @type {string | null} */
    let val = null;
    if (session && session.toolchainCache.has(memoKey)) {
      val = session.toolchainCache.get(memoKey) ?? null;
    } else {
      if (key === 'platform') {
        val = defaultPlatform;
      } else if (key === 'zigTarget') {
        const arch = platform.split(' ')[1] || os.machine();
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
      if (session) session.toolchainCache.set(memoKey, val);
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
 * Parses a NUL-separated git output buffer into a sorted unique list of relative paths.
 * @param {Buffer} raw
 * @returns {string[]}
 */
function parseNulList(raw) {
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
 * Runs `git -C root <gitArgs>` and returns parsed NUL-separated paths.
 * @param {string} root
 * @param {string[]} gitArgs
 * @param {NodeJS.ProcessEnv} [env]
 * @param {CacheSession} [session]
 * @returns {string[]}
 */
function listGitNul(root, gitArgs, env = process.env, session) {
  const cacheKey = gitArgs.join('\0');
  if (session && session.gitListCache.has(cacheKey)) {
    return session.gitListCache.get(cacheKey) ?? [];
  }
  const git = resolveExec('git', env.PATH ?? '');
  if (!git) throw new Error('git executable not found on PATH');
  const raw = execFileSync(git, ['-C', root, ...gitArgs], {
    encoding: 'buffer',
    stdio: ['ignore', 'pipe', 'pipe'],
    maxBuffer: 128 * 1024 * 1024,
    env,
  });
  const parsed = parseNulList(raw);
  if (session) session.gitListCache.set(cacheKey, parsed);
  return parsed;
}

/**
 * Returns true if `pathspec` contains git glob/magic syntax that requires git's own matcher.
 * @param {string} pathspec
 * @returns {boolean}
 */
function hasGitPathspecMagic(pathspec) {
  return /[*?[\]:]/.test(pathspec);
}

/**
 * Returns true when repo-relative path `rel` matches literal pathspec `prefix`.
 * @param {string} rel
 * @param {string} prefix
 * @returns {boolean}
 */
function pathMatchesPrefix(rel, prefix) {
  const norm = prefix.replace(/\/+$/, '');
  if (norm === '' || norm === '.') return true;
  return rel === norm || rel.startsWith(`${norm}/`);
}

/**
 * Lists tracked and untracked non-ignored files under `pathspecs` via `git ls-files`.
 * When `session` is provided and all pathspecs are literal paths, runs `git ls-files` ONCE for the
 * repository and filters in memory.
 * @param {string} root
 * @param {readonly string[]} pathspecs
 * @param {NodeJS.ProcessEnv} [env]
 * @param {CacheSession} [session]
 * @param {readonly string[]} [excludePaths]
 * @returns {string[]}
 */
export function listClosureFiles(root, pathspecs, env = process.env, session, excludePaths) {
  /** @type {string[]} */
  let files;
  if (session && pathspecs.every((p) => !hasGitPathspecMagic(p))) {
    if (session.allClosureFiles === null) {
      session.allClosureFiles = listGitNul(root, ['ls-files', '-co', '--exclude-standard', '-z'], env, session);
    }
    if (pathspecs.length === 0) {
      files = session.allClosureFiles;
    } else {
      const normalized = pathspecs.map((p) => p.replace(/\/+$/, ''));
      files = session.allClosureFiles.filter((rel) => normalized.some((p) => pathMatchesPrefix(rel, p)));
    }
  } else {
    const args = ['ls-files', '-co', '--exclude-standard', '-z'];
    if (pathspecs.length > 0) args.push('--', ...pathspecs);
    files = listGitNul(root, args, env, session);
  }
  if (!excludePaths || excludePaths.length === 0) return files;
  const exNorm = excludePaths.map((p) => p.replace(/\/+$/, ''));
  return files.filter((rel) => !exNorm.some((ex) => pathMatchesPrefix(rel, ex)));
}

/**
 * Lists tracked files under `pathspecs` via `git ls-files -z`.
 * @param {string} root
 * @param {readonly string[]} pathspecs
 * @param {NodeJS.ProcessEnv} [env]
 * @param {CacheSession} [session]
 * @returns {string[]}
 */
function listTrackedFiles(root, pathspecs, env = process.env, session) {
  const args = ['ls-files', '-z'];
  if (pathspecs.length > 0) args.push('--', ...pathspecs);
  return listGitNul(root, args, env, session);
}

/**
 * Lists untracked non-ignored files under `pathspecs` via `git ls-files -o --exclude-standard -z`.
 * @param {string} root
 * @param {readonly string[]} pathspecs
 * @param {NodeJS.ProcessEnv} [env]
 * @param {CacheSession} [session]
 * @returns {string[]}
 */
function listUntrackedFiles(root, pathspecs, env = process.env, session) {
  const args = ['ls-files', '-o', '--exclude-standard', '-z'];
  if (pathspecs.length > 0) args.push('--', ...pathspecs);
  return listGitNul(root, args, env, session);
}

/**
 * Checks whether `rel` is a clean tracked submodule gitlink (mode 160000) matching its index SHA.
 * Returns `{ sha }` only when clean and matching; otherwise `null` (caller fails closed).
 * @param {string} root
 * @param {string} rel
 * @param {NodeJS.ProcessEnv} env
 * @returns {{ sha: string } | null}
 */
function inspectCleanGitlink(root, rel, env) {
  const git = resolveExec('git', env.PATH ?? '');
  if (!git) return null;
  try {
    const stageRaw = execFileSync(git, ['-C', root, 'ls-files', '--stage', '-z', '--', rel], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      env,
    });
    const entry = stageRaw.split('\0').find((line) => line.length > 0);
    if (!entry) return null;
    const match = /^160000 ([0-9a-f]{40,64}) \d+\t(.+)$/.exec(entry);
    if (!match || match[2] !== rel) return null;
    const stagedSha = match[1];
    const subDir = join(root, rel);
    const headSha = execFileSync(git, ['-C', subDir, 'rev-parse', 'HEAD'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      env,
    }).trim();
    if (headSha !== stagedSha) return null;
    const status = execFileSync(git, ['-C', subDir, 'status', '--porcelain'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      env,
    }).trim();
    if (status.length > 0) return null;
    return { sha: stagedSha };
  } catch {
    return null;
  }
}

/**
 * @param {string} realRoot
 * @param {string} candidate
 * @returns {boolean}
 */
function isWithinRoot(realRoot, candidate) {
  const normRoot = realRoot.length > 1 && realRoot.endsWith(sep) ? realRoot.slice(0, -1) : realRoot;
  return candidate === normRoot || candidate.startsWith(normRoot + sep);
}

/**
 * Checks whether a symlink at `absLink` stays strictly inside `realRoot`.
 * @param {string} realRoot
 * @param {string} absLink
 * @returns {{ ok: true, linkTarget: string, exists: boolean, realTarget: string | null, targetStat: import('node:fs').Stats | null } | { ok: false, linkTarget: string, reason: string }}
 */
function inspectSymlink(realRoot, absLink) {
  const linkTarget = readlinkSync(absLink, 'utf8');
  let parentReal;
  try {
    parentReal = realpathSync(dirname(absLink));
  } catch {
    return { ok: false, linkTarget, reason: 'symlink parent cannot be resolved' };
  }
  if (!isWithinRoot(realRoot, parentReal)) {
    return { ok: false, linkTarget, reason: 'symlink parent escapes repository root' };
  }
  const lexical = resolve(parentReal, linkTarget);
  if (!isWithinRoot(realRoot, lexical)) {
    return { ok: false, linkTarget, reason: 'symlink escapes repository root' };
  }
  try {
    const realTarget = realpathSync(absLink);
    if (!isWithinRoot(realRoot, realTarget)) {
      return { ok: false, linkTarget, reason: 'symlink target escapes repository root' };
    }
    const targetStat = statSync(realTarget);
    return { ok: true, linkTarget, exists: true, realTarget, targetStat };
  } catch (err) {
    const code = err && typeof err === 'object' && 'code' in err ? /** @type {{ code?: unknown }} */ (err).code : null;
    if (code === 'ELOOP') {
      return { ok: false, linkTarget, reason: 'symlink loop' };
    }
    if (code !== 'ENOENT') {
      return { ok: false, linkTarget, reason: `unreadable symlink target (${String(code)})` };
    }
    // Dangling symlink: verify its deepest existing ancestor still resolves inside realRoot.
    let probe = dirname(lexical);
    while (probe.length > 0) {
      try {
        const ancestorReal = realpathSync(probe);
        if (!isWithinRoot(realRoot, ancestorReal)) {
          return { ok: false, linkTarget, reason: 'dangling symlink escapes repository root' };
        }
        return { ok: true, linkTarget, exists: false, realTarget: null, targetStat: null };
      } catch {
        const next = dirname(probe);
        if (next === probe) break;
        probe = next;
      }
    }
    return { ok: false, linkTarget, reason: 'dangling symlink ancestor could not be verified' };
  }
}

/**
 * Computes SHA-256 hex digest of a buffer.
 * @param {Buffer} buf
 * @returns {string}
 */
function sha256Buffer(buf) {
  return createHash('sha256').update(buf).digest('hex');
}

/**
 * Inspects and hashes one filesystem entry once per `session` (reusing cached digest across scopes).
 * @param {{
 *   absRoot: string,
 *   realRoot: string,
 *   rel: string,
 *   absPath: string,
 *   env: NodeJS.ProcessEnv,
 *   session?: CacheSession,
 * }} opts
 * @returns {CachedFsEntry}
 */
function inspectFsEntry({ absRoot, realRoot, rel, absPath, env, session }) {
  if (session && session.entryCache.has(absPath)) {
    return /** @type {CachedFsEntry} */ (session.entryCache.get(absPath));
  }
  /** @type {CachedFsEntry} */
  let result;
  let st;
  try {
    st = lstatSync(absPath);
  } catch {
    result = { kind: 'missing' };
    if (session) session.entryCache.set(absPath, result);
    return result;
  }
  if (st.isSymbolicLink()) {
    const sym = inspectSymlink(realRoot, absPath);
    if (!sym.ok) {
      result = { kind: 'symlink', ok: false, linkTarget: sym.linkTarget, reason: `${sym.reason}: ${rel}` };
    } else if (sym.exists && sym.targetStat && sym.realTarget) {
      if (sym.targetStat.isFile()) {
        const mode = (sym.targetStat.mode & 0o100) !== 0 ? '100755' : '100644';
        const content = readFileSync(sym.realTarget);
        result = {
          kind: 'symlink',
          ok: true,
          linkTarget: sym.linkTarget,
          targetKind: 'file',
          mode,
          len: content.length,
          sha256: sha256Buffer(content),
        };
      } else {
        result = {
          kind: 'symlink',
          ok: true,
          linkTarget: sym.linkTarget,
          targetKind: 'non-file',
          reason: `symlink resolves to non-file: ${rel}`,
        };
      }
    } else {
      result = { kind: 'symlink', ok: true, linkTarget: sym.linkTarget, targetKind: 'dangling' };
    }
  } else if (st.isFile()) {
    let realPath;
    try {
      realPath = realpathSync(absPath);
    } catch {
      result = { kind: 'unsupported', reason: `unresolvable file path in scope: ${rel}` };
      if (session) session.entryCache.set(absPath, result);
      return result;
    }
    if (!isWithinRoot(realRoot, realPath)) {
      result = { kind: 'unsupported', reason: `file path escapes repository root via symlinked parent: ${rel}` };
      if (session) session.entryCache.set(absPath, result);
      return result;
    }
    const mode = (st.mode & 0o100) !== 0 ? '100755' : '100644';
    const content = readFileSync(realPath);
    result = {
      kind: 'file',
      mode,
      len: content.length,
      sha256: sha256Buffer(content),
    };
  } else if (st.isDirectory()) {
    const gitlink = inspectCleanGitlink(absRoot, rel, env);
    if (gitlink) {
      result = { kind: 'gitlink', sha: gitlink.sha };
    } else {
      result = { kind: 'unexpected-dir', reason: `unexpected directory in scope: ${rel}` };
    }
  } else {
    result = { kind: 'unsupported', reason: `unsupported file type in scope: ${rel}` };
  }
  if (session) session.entryCache.set(absPath, result);
  return result;
}

/**
 * Hashes one filesystem entry safely; fails closed via `uncacheableReasons` on escaping symlinks,
 * unexpected directories, or special files.
 * @param {{
 *   hash: import('node:crypto').Hash,
 *   absRoot: string,
 *   realRoot: string,
 *   rel: string,
 *   absPath: string,
 *   tag: string,
 *   env: NodeJS.ProcessEnv,
 *   uncacheableReasons: string[],
 *   emitMissing?: boolean,
 *   session?: CacheSession,
 * }} opts
 * @returns {number}
 */
function hashEntry({ hash, absRoot, realRoot, rel, absPath, tag, env, uncacheableReasons, emitMissing = false, session }) {
  const entry = inspectFsEntry({ absRoot, realRoot, rel, absPath, env, session });
  if (entry.kind === 'missing') {
    if (emitMissing) hash.update(`${tag}-missing:${rel}\0`);
    return 0;
  }
  if (entry.kind === 'symlink') {
    if (!entry.ok) {
      uncacheableReasons.push(entry.reason);
      hash.update(`${tag}:${rel}\0unsafe-symlink\0`);
      return 1;
    }
    hash.update(`${tag}:${rel}\0mode:120000\0len:${Buffer.byteLength(entry.linkTarget)}\0${entry.linkTarget}\0`);
    if (entry.targetKind === 'file') {
      hash.update(`symlink-target:mode:${entry.mode}\0len:${entry.len}\0sha256:${entry.sha256}\0`);
    } else if (entry.targetKind === 'non-file') {
      uncacheableReasons.push(entry.reason);
      hash.update('symlink-target:non-file\0');
    } else {
      hash.update('symlink-target:dangling\0');
    }
    return 1;
  }
  if (entry.kind === 'file') {
    hash.update(`${tag}:${rel}\0mode:${entry.mode}\0len:${entry.len}\0sha256:${entry.sha256}\0`);
    return 1;
  }
  if (entry.kind === 'gitlink') {
    hash.update(`${tag}:${rel}\0mode:160000\0sha:${entry.sha}\0`);
    return 1;
  }
  if (entry.kind === 'unexpected-dir') {
    uncacheableReasons.push(entry.reason);
    hash.update(`${tag}:${rel}\0unexpected-dir\0`);
    return 1;
  }
  uncacheableReasons.push(entry.reason);
  hash.update(`${tag}:${rel}\0unsupported-type\0`);
  return 1;
}

// -----------------------------------------------------------------------------
// Static Zig lexer, `engine/build.zig` parser, and `@import` / `@embedFile` walker
// -----------------------------------------------------------------------------

/**
 * Decodes a Zig double-quoted string literal (including surrounding quotes).
 * Returns `null` on invalid escape, unescaped newline, NUL byte, or malformed literal.
 * @param {string} raw
 * @returns {string | null}
 */
function parseZigStringLiteral(raw) {
  if (raw.length < 2 || raw[0] !== '"' || raw[raw.length - 1] !== '"') return null;
  let out = '';
  for (let i = 1; i < raw.length - 1; i += 1) {
    const ch = raw[i];
    if (ch === '\n' || ch === '\r' || ch === '\0') return null;
    if (ch !== '\\') {
      out += ch;
      continue;
    }
    i += 1;
    if (i >= raw.length - 1) return null;
    const esc = raw[i];
    if (esc === '\\') out += '\\';
    else if (esc === '"') out += '"';
    else if (esc === "'") out += "'";
    else if (esc === 'n') out += '\n';
    else if (esc === 'r') out += '\r';
    else if (esc === 't') out += '\t';
    else if (esc === 'x') {
      const hex = raw.slice(i + 1, i + 3);
      if (!/^[0-9a-fA-F]{2}$/.test(hex)) return null;
      const code = Number.parseInt(hex, 16);
      if (code === 0) return null;
      out += String.fromCharCode(code);
      i += 2;
    } else if (esc === 'u') {
      if (raw[i + 1] !== '{') return null;
      const close = raw.indexOf('}', i + 2);
      if (close === -1 || close >= raw.length - 1) return null;
      const hex = raw.slice(i + 2, close);
      if (!/^[0-9a-fA-F]{1,6}$/.test(hex)) return null;
      const cp = Number.parseInt(hex, 16);
      if (!Number.isFinite(cp) || cp === 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return null;
      out += String.fromCodePoint(cp);
      i = close;
    } else {
      return null;
    }
  }
  return out;
}

/**
 * Returns true for ASCII identifier characters (`[A-Za-z0-9_]`).
 * @param {number} code
 * @returns {boolean}
 */
function isIdentCharCode(code) {
  return (
    (code >= 65 && code <= 90) ||
    (code >= 97 && code <= 122) ||
    (code >= 48 && code <= 57) ||
    code === 95
  );
}

/**
 * Scans a Zig source file for `@import(...)`, `@embedFile(...)`, and `@cImport(...)` directives,
 * skipping comments, regular string literals, multiline `\\` string literals, char literals, and
 * `@"..."` quoted identifiers. Any non-literal `@import`/`@embedFile`, `@cImport`, or unterminated
 * literal emits `{ kind: 'ambiguous', reason }` so callers fail closed.
 * @param {string} src
 * @returns {ZigDirective[]}
 */
export function scanZigDirectives(src) {
  /** @type {ZigDirective[]} */
  const directives = [];
  const n = src.length;
  let i = 0;

  /**
   * Skips whitespace and `//` line comments.
   */
  const skipWsAndComments = () => {
    while (i < n) {
      const ch = src[i];
      if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r') {
        i += 1;
      } else if (ch === '/' && src[i + 1] === '/') {
        i += 2;
        while (i < n && src[i] !== '\n') i += 1;
      } else {
        break;
      }
    }
  };

  while (i < n) {
    const ch = src[i];
    // Line comments (`//`, `///`, `//!`).
    if (ch === '/' && src[i + 1] === '/') {
      i += 2;
      while (i < n && src[i] !== '\n') i += 1;
      continue;
    }
    // Multiline string literal line (`\\...` to end of line).
    if (ch === '\\' && src[i + 1] === '\\') {
      i += 2;
      while (i < n && src[i] !== '\n') i += 1;
      continue;
    }
    // Double-quoted string literal.
    if (ch === '"') {
      i += 1;
      let closed = false;
      while (i < n) {
        if (src[i] === '\\') {
          i += 2;
          continue;
        }
        if (src[i] === '"') {
          i += 1;
          closed = true;
          break;
        }
        if (src[i] === '\n') break;
        i += 1;
      }
      if (!closed) {
        directives.push({ kind: 'ambiguous', reason: 'unterminated string literal' });
        return directives;
      }
      continue;
    }
    // Character literal.
    if (ch === "'") {
      i += 1;
      let closed = false;
      while (i < n) {
        if (src[i] === '\\') {
          i += 2;
          continue;
        }
        if (src[i] === "'") {
          i += 1;
          closed = true;
          break;
        }
        if (src[i] === '\n') break;
        i += 1;
      }
      if (!closed) {
        directives.push({ kind: 'ambiguous', reason: 'unterminated character literal' });
        return directives;
      }
      continue;
    }
    // Quoted identifier `@"..."`.
    if (ch === '@' && src[i + 1] === '"') {
      i += 2;
      let closed = false;
      while (i < n) {
        if (src[i] === '\\') {
          i += 2;
          continue;
        }
        if (src[i] === '"') {
          i += 1;
          closed = true;
          break;
        }
        if (src[i] === '\n') break;
        i += 1;
      }
      if (!closed) {
        directives.push({ kind: 'ambiguous', reason: 'unterminated quoted identifier' });
        return directives;
      }
      continue;
    }
    // Builtin call `@import`, `@embedFile`, `@cImport`.
    if (ch === '@') {
      const start = i;
      i += 1;
      while (i < n && isIdentCharCode(src.charCodeAt(i))) i += 1;
      const builtin = src.slice(start, i);
      if (builtin === '@cImport') {
        directives.push({ kind: 'ambiguous', reason: 'unsupported @cImport directive' });
        continue;
      }
      if (builtin !== '@import' && builtin !== '@embedFile') continue;

      skipWsAndComments();
      if (i >= n || src[i] !== '(') {
        directives.push({ kind: 'ambiguous', reason: `malformed ${builtin} without '('` });
        continue;
      }
      i += 1;
      skipWsAndComments();
      if (i >= n || src[i] !== '"') {
        directives.push({ kind: 'ambiguous', reason: `non-literal ${builtin}` });
        continue;
      }
      const strStart = i;
      i += 1;
      let closed = false;
      while (i < n) {
        if (src[i] === '\\') {
          i += 2;
          continue;
        }
        if (src[i] === '"') {
          i += 1;
          closed = true;
          break;
        }
        if (src[i] === '\n') break;
        i += 1;
      }
      if (!closed) {
        directives.push({ kind: 'ambiguous', reason: `unterminated string literal in ${builtin}` });
        return directives;
      }
      const rawLiteral = src.slice(strStart, i);
      skipWsAndComments();
      if (i < n && src[i] === ',') {
        i += 1;
        skipWsAndComments();
      }
      if (i >= n || src[i] !== ')') {
        directives.push({ kind: 'ambiguous', reason: `non-literal ${builtin} expression` });
        continue;
      }
      i += 1;
      const decoded = parseZigStringLiteral(rawLiteral);
      if (decoded === null || decoded.length === 0) {
        directives.push({ kind: 'ambiguous', reason: `invalid string literal in ${builtin}` });
        continue;
      }
      directives.push({ kind: builtin === '@import' ? 'import' : 'embedFile', target: decoded });
      continue;
    }
    i += 1;
  }

  return directives;
}

/**
 * @typedef {{ type: 'ident' | 'str' | 'builtin' | 'number' | 'char' | 'punct' | 'multiline', text: string, value?: string }} ZigToken
 */

/**
 * Tokenizes a Zig file (`engine/build.zig`) for exact structural parsing.
 * Returns `{ ok: true, tokens }` or `{ ok: false, reason }` on lexical errors.
 * @param {string} src
 * @returns {{ ok: true, tokens: ZigToken[] } | { ok: false, reason: string }}
 */
function tokenizeZig(src) {
  /** @type {ZigToken[]} */
  const tokens = [];
  const n = src.length;
  let i = 0;
  while (i < n) {
    const ch = src[i];
    if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r') {
      i += 1;
      continue;
    }
    if (ch === '/' && src[i + 1] === '/') {
      i += 2;
      while (i < n && src[i] !== '\n') i += 1;
      continue;
    }
    if (ch === '\\' && src[i + 1] === '\\') {
      const start = i;
      i += 2;
      while (i < n && src[i] !== '\n') i += 1;
      tokens.push({ type: 'multiline', text: src.slice(start, i) });
      continue;
    }
    if (ch === '"') {
      const start = i;
      i += 1;
      let closed = false;
      while (i < n) {
        if (src[i] === '\\') {
          i += 2;
          continue;
        }
        if (src[i] === '"') {
          i += 1;
          closed = true;
          break;
        }
        if (src[i] === '\n') break;
        i += 1;
      }
      if (!closed) return { ok: false, reason: 'unterminated string literal in build.zig' };
      const raw = src.slice(start, i);
      const val = parseZigStringLiteral(raw);
      if (val === null) return { ok: false, reason: `invalid string literal in build.zig: ${raw}` };
      tokens.push({ type: 'str', text: raw, value: val });
      continue;
    }
    if (ch === "'") {
      const start = i;
      i += 1;
      let closed = false;
      while (i < n) {
        if (src[i] === '\\') {
          i += 2;
          continue;
        }
        if (src[i] === "'") {
          i += 1;
          closed = true;
          break;
        }
        if (src[i] === '\n') break;
        i += 1;
      }
      if (!closed) return { ok: false, reason: 'unterminated char literal in build.zig' };
      tokens.push({ type: 'char', text: src.slice(start, i) });
      continue;
    }
    if (ch === '@' && src[i + 1] === '"') {
      const start = i;
      i += 2;
      let closed = false;
      while (i < n) {
        if (src[i] === '\\') {
          i += 2;
          continue;
        }
        if (src[i] === '"') {
          i += 1;
          closed = true;
          break;
        }
        if (src[i] === '\n') break;
        i += 1;
      }
      if (!closed) return { ok: false, reason: 'unterminated quoted identifier in build.zig' };
      const raw = src.slice(start + 1, i);
      const val = parseZigStringLiteral(raw);
      if (val === null) return { ok: false, reason: 'invalid quoted identifier in build.zig' };
      tokens.push({ type: 'ident', text: val });
      continue;
    }
    if (ch === '@') {
      const start = i;
      i += 1;
      while (i < n && /[A-Za-z0-9_]/.test(src[i])) i += 1;
      tokens.push({ type: 'builtin', text: src.slice(start, i) });
      continue;
    }
    if (/[A-Za-z_]/.test(ch)) {
      const start = i;
      i += 1;
      while (i < n && /[A-Za-z0-9_]/.test(src[i])) i += 1;
      tokens.push({ type: 'ident', text: src.slice(start, i) });
      continue;
    }
    if (/[0-9]/.test(ch)) {
      const start = i;
      i += 1;
      while (i < n && /[A-Za-z0-9_.]/.test(src[i])) i += 1;
      tokens.push({ type: 'number', text: src.slice(start, i) });
      continue;
    }
    if (ch === '+' && src[i + 1] === '+') {
      tokens.push({ type: 'punct', text: '++' });
      i += 2;
      continue;
    }
    tokens.push({ type: 'punct', text: ch });
    i += 1;
  }
  return { ok: true, tokens };
}

/**
 * Normalizes a POSIX relative path resolved from `baseRelDir` and verifies it does not escape repo root.
 * @param {string} baseRelDir
 * @param {string} relTarget
 * @returns {string | null}
 */
function normalizeRepoRelPath(baseRelDir, relTarget) {
  if (!relTarget || isAbsolute(relTarget) || relTarget.includes('\0') || relTarget.includes('\\')) return null;
  const joined = baseRelDir === '' || baseRelDir === '.' ? posix.normalize(relTarget) : posix.normalize(posix.join(baseRelDir, relTarget));
  if (joined === '' || joined === '.' || joined === '..' || joined.startsWith('../') || joined.startsWith('/')) {
    return null;
  }
  return joined;
}

/**
 * Parses `const modules`, `shipped_extensions`, `shipped_files`, `suite_imports`, anonymous imports,
 * `b.addFmt` paths, and `linkBoundary` C files directly from `engine/build.zig`.
 * Fails closed (`{ ok: false, reason }`) on missing/unparseable structure or 0 modules.
 * @param {string} absRoot
 * @param {string} realRoot
 * @param {CacheSession} [session]
 * @returns {EngineBuildGraphResult}
 */
export function parseEngineBuildZig(absRoot, realRoot, session) {
  if (session && session.engineBuildGraph) return session.engineBuildGraph;

  /** @param {EngineBuildGraphResult} res */
  const finish = (res) => {
    if (session) session.engineBuildGraph = res;
    return res;
  };

  let canonicalRoot = realRoot;
  if (!session) {
    try {
      canonicalRoot = realpathSync(realRoot);
    } catch {
      return finish({ ok: false, reason: 'unresolvable repository root' });
    }
  }

  const buildRel = 'engine/build.zig';
  const buildAbs = join(absRoot, buildRel);
  let st;
  try {
    st = lstatSync(buildAbs);
  } catch {
    return finish({ ok: false, reason: 'missing engine/build.zig' });
  }
  let readTarget = buildAbs;
  if (st.isSymbolicLink()) {
    const sym = inspectSymlink(canonicalRoot, buildAbs);
    if (!sym.ok || !sym.exists || !sym.realTarget || !sym.targetStat?.isFile()) {
      return finish({ ok: false, reason: 'unsafe or unreadable engine/build.zig symlink' });
    }
    readTarget = sym.realTarget;
  } else if (!st.isFile()) {
    return finish({ ok: false, reason: 'engine/build.zig is not a regular file' });
  } else {
    let realBuild;
    try {
      realBuild = realpathSync(buildAbs);
    } catch {
      return finish({ ok: false, reason: 'unresolvable engine/build.zig path' });
    }
    if (!isWithinRoot(canonicalRoot, realBuild)) {
      return finish({ ok: false, reason: 'engine/build.zig escapes repository root via symlinked parent' });
    }
    readTarget = realBuild;
  }

  let src;
  try {
    src = readFileSync(readTarget, 'utf8');
  } catch {
    return finish({ ok: false, reason: 'failed to read engine/build.zig' });
  }

  const lexed = tokenizeZig(src);
  if (!lexed.ok) return finish({ ok: false, reason: lexed.reason });
  const tokens = lexed.tokens;
  const len = tokens.length;

  /**
   * Finds the matching closing bracket/brace/paren index starting at `openIdx`.
   * @param {number} openIdx
   * @param {string} openCh
   * @param {string} closeCh
   * @returns {number}
   */
  const findMatching = (openIdx, openCh, closeCh) => {
    let depth = 0;
    for (let k = openIdx; k < len; k += 1) {
      if (tokens[k].type === 'punct') {
        if (tokens[k].text === openCh) depth += 1;
        else if (tokens[k].text === closeCh) {
          depth -= 1;
          if (depth === 0) return k;
        }
      }
    }
    return -1;
  };

  /**
   * Parses a Zig string array literal body between `{` and `}`.
   * @param {number} openBrace
   * @param {number} closeBrace
   * @returns {{ ok: true, items: string[] } | { ok: false, reason: string }}
   */
  const parseStringArrayBody = (openBrace, closeBrace) => {
    /** @type {string[]} */
    const items = [];
    let p = openBrace + 1;
    while (p < closeBrace) {
      const tok = tokens[p];
      if (tok.type !== 'str' || tok.value === undefined) {
        return { ok: false, reason: `expected string literal in string array, got '${tok.text}'` };
      }
      items.push(tok.value);
      p += 1;
      if (p < closeBrace) {
        if (tokens[p].type === 'punct' && tokens[p].text === ',') {
          p += 1;
        } else {
          return { ok: false, reason: `expected ',' in string array, got '${tokens[p].text}'` };
        }
      }
    }
    return { ok: true, items };
  };

  /**
   * Parses a Zig boolean literal, optionally wrapped in parentheses `(...)`.
   * @param {number} start
   * @param {number} end
   * @returns {boolean | null}
   */
  const parseBoolExpr = (start, end) => {
    let s = start;
    let e = end;
    while (s + 1 < e && tokens[s].type === 'punct' && tokens[s].text === '(' && tokens[e - 1].type === 'punct' && tokens[e - 1].text === ')') {
      if (findMatching(s, '(', ')') === e - 1) {
        s += 1;
        e -= 1;
      } else {
        break;
      }
    }
    if (e - s !== 1 || tokens[s].type !== 'ident') return null;
    if (tokens[s].text === 'true') return true;
    if (tokens[s].text === 'false') return false;
    return null;
  };

  /**
   * Parses an optional string expression (`"..."` or `null`).
   * @param {number} start
   * @param {number} end
   * @returns {{ ok: true, value: string | null } | { ok: false }}
   */
  const parseOptStringExpr = (start, end) => {
    if (end - start === 1) {
      if (tokens[start].type === 'str' && tokens[start].value !== undefined) {
        return { ok: true, value: tokens[start].value };
      }
      if (tokens[start].type === 'ident' && tokens[start].text === 'null') {
        return { ok: true, value: null };
      }
    }
    return { ok: false };
  };

  /**
   * Splits top-level comma-separated ranges inside `[start, end)`.
   * @param {number} start
   * @param {number} end
   * @returns {[number, number][]}
   */
  const splitTopLevelCommas = (start, end) => {
    /** @type {[number, number][]} */
    const ranges = [];
    let brace = 0;
    let paren = 0;
    let bracket = 0;
    let segStart = start;
    for (let k = start; k < end; k += 1) {
      const t = tokens[k];
      if (t.type === 'punct') {
        if (t.text === '{') brace += 1;
        else if (t.text === '}') brace -= 1;
        else if (t.text === '(') paren += 1;
        else if (t.text === ')') paren -= 1;
        else if (t.text === '[') bracket += 1;
        else if (t.text === ']') bracket -= 1;
        else if (t.text === ',' && brace === 0 && paren === 0 && bracket === 0) {
          if (k > segStart) ranges.push([segStart, k]);
          segStart = k + 1;
        }
      }
    }
    if (end > segStart) ranges.push([segStart, end]);
    return ranges;
  };

  /**
   * Parses a `[_][]const u8{ ... }` or `&.{ ... }` string-array initializer starting at `idx`.
   * Returns `{ items, nextIdx }` or `null`.
   * @param {number} idx
   * @param {number} limit
   * @returns {{ items: string[], nextIdx: number } | null}
   */
  const parseStringArrayLiteralAt = (idx, limit) => {
    // `&.{ ... }` or `.{ ... }`
    if (
      idx + 2 < limit &&
      tokens[idx].type === 'punct' &&
      tokens[idx].text === '&' &&
      tokens[idx + 1].type === 'punct' &&
      tokens[idx + 1].text === '.' &&
      tokens[idx + 2].type === 'punct' &&
      tokens[idx + 2].text === '{'
    ) {
      const close = findMatching(idx + 2, '{', '}');
      if (close === -1 || close >= limit) return null;
      const body = parseStringArrayBody(idx + 2, close);
      if (!body.ok) return null;
      return { items: body.items, nextIdx: close + 1 };
    }
    if (
      idx + 1 < limit &&
      tokens[idx].type === 'punct' &&
      tokens[idx].text === '.' &&
      tokens[idx + 1].type === 'punct' &&
      tokens[idx + 1].text === '{'
    ) {
      const close = findMatching(idx + 1, '{', '}');
      if (close === -1 || close >= limit) return null;
      const body = parseStringArrayBody(idx + 1, close);
      if (!body.ok) return null;
      return { items: body.items, nextIdx: close + 1 };
    }
    // `[_][]const u8{ ... }`
    if (
      idx + 7 < limit &&
      tokens[idx].text === '[' &&
      tokens[idx + 1].text === '_' &&
      tokens[idx + 2].text === ']' &&
      tokens[idx + 3].text === '[' &&
      tokens[idx + 4].text === ']' &&
      tokens[idx + 5].text === 'const' &&
      tokens[idx + 6].text === 'u8' &&
      tokens[idx + 7].text === '{'
    ) {
      const close = findMatching(idx + 7, '{', '}');
      if (close === -1 || close >= limit) return null;
      const body = parseStringArrayBody(idx + 7, close);
      if (!body.ok) return null;
      return { items: body.items, nextIdx: close + 1 };
    }
    return null;
  };

  // Pass 1: Collect top-level `const` declarations (`suite_imports`, `shipped_extensions`, `shipped_files`, `modules`, and any other string-array consts).
  /** @type {Map<string, string[]>} */
  const stringArrayConsts = new Map();
  /** @type {{ open: number, close: number } | null} */
  let modulesRange = null;
  /** @type {{ open: number, close: number } | null} */
  let shippedFilesRange = null;
  let foundShippedExtensions = false;
  let foundSuiteImports = false;

  let topBraceDepth = 0;
  for (let i = 0; i < len; i += 1) {
    const tok = tokens[i];
    if (tok.type === 'punct') {
      if (tok.text === '{') topBraceDepth += 1;
      else if (tok.text === '}') topBraceDepth -= 1;
      continue;
    }
    if (topBraceDepth !== 0) continue;
    if (tok.type === 'ident' && tok.text === 'const' && i + 2 < len && tokens[i + 1].type === 'ident') {
      const constName = tokens[i + 1].text;
      // Skip optional `: Type` annotation before `=`.
      let eqIdx = i + 2;
      if (eqIdx < len && tokens[eqIdx].type === 'punct' && tokens[eqIdx].text === ':') {
        while (eqIdx < len && !(tokens[eqIdx].type === 'punct' && (tokens[eqIdx].text === '=' || tokens[eqIdx].text === ';'))) {
          eqIdx += 1;
        }
      }
      if (eqIdx >= len || tokens[eqIdx].type !== 'punct' || tokens[eqIdx].text !== '=') continue;
      const rhsStart = eqIdx + 1;

      if (constName === 'modules') {
        // Expect `[_]Mod{ ... };`
        if (
          rhsStart + 4 < len &&
          tokens[rhsStart].text === '[' &&
          tokens[rhsStart + 1].text === '_' &&
          tokens[rhsStart + 2].text === ']' &&
          tokens[rhsStart + 3].type === 'ident' &&
          tokens[rhsStart + 3].text === 'Mod' &&
          tokens[rhsStart + 4].text === '{'
        ) {
          const close = findMatching(rhsStart + 4, '{', '}');
          if (close === -1) return finish({ ok: false, reason: 'unclosed modules array in engine/build.zig' });
          modulesRange = { open: rhsStart + 4, close };
          i = close;
          continue;
        }
        return finish({ ok: false, reason: 'unexpected modules declaration shape in engine/build.zig' });
      }

      if (constName === 'shipped_files') {
        // Expect `[_]struct { ... }{ ... };`
        if (
          rhsStart + 4 < len &&
          tokens[rhsStart].text === '[' &&
          tokens[rhsStart + 1].text === '_' &&
          tokens[rhsStart + 2].text === ']' &&
          tokens[rhsStart + 3].text === 'struct' &&
          tokens[rhsStart + 4].text === '{'
        ) {
          const structClose = findMatching(rhsStart + 4, '{', '}');
          if (structClose === -1 || structClose + 1 >= len || tokens[structClose + 1].text !== '{') {
            return finish({ ok: false, reason: 'unexpected shipped_files declaration shape in engine/build.zig' });
          }
          const arrClose = findMatching(structClose + 1, '{', '}');
          if (arrClose === -1) return finish({ ok: false, reason: 'unclosed shipped_files array in engine/build.zig' });
          shippedFilesRange = { open: structClose + 1, close: arrClose };
          i = arrClose;
          continue;
        }
        return finish({ ok: false, reason: 'unexpected shipped_files declaration in engine/build.zig' });
      }

      const arrLit = parseStringArrayLiteralAt(rhsStart, len);
      if (arrLit && arrLit.nextIdx < len && tokens[arrLit.nextIdx].text === ';') {
        stringArrayConsts.set(constName, arrLit.items);
        if (constName === 'shipped_extensions') foundShippedExtensions = true;
        if (constName === 'suite_imports') foundSuiteImports = true;
        i = arrLit.nextIdx;
        continue;
      }
      if (constName === 'shipped_extensions' || constName === 'suite_imports') {
        return finish({ ok: false, reason: `unexpected ${constName} declaration in engine/build.zig` });
      }
    }
  }

  if (!modulesRange) {
    return finish({ ok: false, reason: 'missing `const modules = [_]Mod{ ... }` in engine/build.zig' });
  }
  if (!foundShippedExtensions) {
    return finish({ ok: false, reason: 'missing `const shipped_extensions` in engine/build.zig' });
  }
  if (!shippedFilesRange) {
    return finish({ ok: false, reason: 'missing `const shipped_files` in engine/build.zig' });
  }
  if (!foundSuiteImports) {
    return finish({ ok: false, reason: 'missing `const suite_imports` in engine/build.zig' });
  }

  const shippedExtensions = stringArrayConsts.get('shipped_extensions') ?? [];
  const suiteImports = stringArrayConsts.get('suite_imports') ?? [];

  // Parse `shipped_files`.
  /** @type {{ ext: string, file: string, embed: string }[]} */
  const shippedFiles = [];
  for (const [elStart, elEnd] of splitTopLevelCommas(shippedFilesRange.open + 1, shippedFilesRange.close)) {
    if (elEnd - elStart < 3 || tokens[elStart].text !== '.' || tokens[elStart + 1].text !== '{') {
      return finish({ ok: false, reason: 'malformed entry in shipped_files in engine/build.zig' });
    }
    const elClose = findMatching(elStart + 1, '{', '}');
    if (elClose !== elEnd - 1) {
      return finish({ ok: false, reason: 'unbalanced entry in shipped_files in engine/build.zig' });
    }
    /** @type {string | null} */
    let ext = null;
    /** @type {string | null} */
    let file = null;
    /** @type {string | null} */
    let embed = null;
    for (const [fStart, fEnd] of splitTopLevelCommas(elStart + 2, elClose)) {
      if (
        fEnd - fStart !== 4 ||
        tokens[fStart].text !== '.' ||
        tokens[fStart + 1].type !== 'ident' ||
        tokens[fStart + 2].text !== '=' ||
        tokens[fStart + 3].type !== 'str' ||
        tokens[fStart + 3].value === undefined
      ) {
        return finish({ ok: false, reason: 'malformed field in shipped_files in engine/build.zig' });
      }
      const fieldName = tokens[fStart + 1].text;
      const fieldVal = tokens[fStart + 3].value;
      if (fieldVal === undefined) {
        return finish({ ok: false, reason: 'missing string value in shipped_files in engine/build.zig' });
      }
      if (fieldName === 'ext') ext = fieldVal;
      else if (fieldName === 'file') file = fieldVal;
      else if (fieldName === 'embed') embed = fieldVal;
      else return finish({ ok: false, reason: `unknown shipped_files field '${fieldName}' in engine/build.zig` });
    }
    if (!ext || !file || !embed) {
      return finish({ ok: false, reason: 'incomplete shipped_files entry in engine/build.zig' });
    }
    shippedFiles.push({ ext, file, embed });
  }

  /**
   * Parses a `.imports` expression supporting `&.{ ... }`, `&ident`, `&(a ++ b)`, and `a ++ b`.
   * @param {number} start
   * @param {number} end
   * @returns {{ ok: true, items: string[] } | { ok: false, reason: string }}
   */
  const parseImportsExpr = (start, end) => {
    let s = start;
    let e = end;
    if (s < e && tokens[s].type === 'punct' && tokens[s].text === '&') s += 1;
    while (s + 1 < e && tokens[s].type === 'punct' && tokens[s].text === '(' && tokens[e - 1].type === 'punct' && tokens[e - 1].text === ')') {
      if (findMatching(s, '(', ')') === e - 1) {
        s += 1;
        e -= 1;
      } else {
        break;
      }
    }
    if (s >= e) return { ok: false, reason: 'empty imports expression in engine/build.zig' };

    // Split by top-level `++`.
    /** @type {[number, number][]} */
    const parts = [];
    let brace = 0;
    let paren = 0;
    let bracket = 0;
    let segStart = s;
    for (let k = s; k < e; k += 1) {
      const t = tokens[k];
      if (t.type === 'punct') {
        if (t.text === '{') brace += 1;
        else if (t.text === '}') brace -= 1;
        else if (t.text === '(') paren += 1;
        else if (t.text === ')') paren -= 1;
        else if (t.text === '[') bracket += 1;
        else if (t.text === ']') bracket -= 1;
        else if (t.text === '++' && brace === 0 && paren === 0 && bracket === 0) {
          parts.push([segStart, k]);
          segStart = k + 1;
        }
      }
    }
    parts.push([segStart, e]);

    /** @type {string[]} */
    const items = [];
    for (const [ps, pe] of parts) {
      if (ps >= pe) return { ok: false, reason: 'empty operand in imports concatenation in engine/build.zig' };
      if (pe - ps === 1 && tokens[ps].type === 'ident') {
        const refName = tokens[ps].text;
        const resolved = stringArrayConsts.get(refName);
        if (!resolved) {
          return { ok: false, reason: `unknown imports identifier '${refName}' in engine/build.zig` };
        }
        items.push(...resolved);
        continue;
      }
      const lit = parseStringArrayLiteralAt(ps, pe);
      if (lit && lit.nextIdx === pe) {
        items.push(...lit.items);
        continue;
      }
      return { ok: false, reason: `unsupported imports expression in engine/build.zig starting at '${tokens[ps].text}'` };
    }
    return { ok: true, items };
  };

  // Parse `modules`.
  /** @type {EngineModuleSpec[]} */
  const modules = [];
  /** @type {Map<string, EngineModuleSpec>} */
  const modulesByName = new Map();

  for (const [rowStart, rowEnd] of splitTopLevelCommas(modulesRange.open + 1, modulesRange.close)) {
    if (rowEnd - rowStart < 3 || tokens[rowStart].text !== '.' || tokens[rowStart + 1].text !== '{') {
      return finish({ ok: false, reason: 'malformed Mod row in engine/build.zig' });
    }
    const rowClose = findMatching(rowStart + 1, '{', '}');
    if (rowClose !== rowEnd - 1) {
      return finish({ ok: false, reason: 'unbalanced Mod row in engine/build.zig' });
    }
    /** @type {string | null} */
    let name = null;
    /** @type {string | null} */
    let root = null;
    /** @type {string[] | null} */
    let imports = null;
    let libc = true;
    let tested = true;
    let tiny = true;
    let testSafe = false;
    let header = false;
    let ravine_bin = false;
    let native = false;
    /** @type {string | null} */
    let step = null;
    let about = '';

    for (const [fStart, fEnd] of splitTopLevelCommas(rowStart + 2, rowClose)) {
      if (
        fEnd - fStart < 4 ||
        tokens[fStart].text !== '.' ||
        tokens[fStart + 1].type !== 'ident' ||
        tokens[fStart + 2].text !== '='
      ) {
        return finish({ ok: false, reason: 'malformed field in Mod row in engine/build.zig' });
      }
      const fieldName = tokens[fStart + 1].text;
      const vStart = fStart + 3;
      if (fieldName === 'name') {
        if (fEnd - vStart !== 1 || tokens[vStart].type !== 'str' || !tokens[vStart].value) {
          return finish({ ok: false, reason: 'non-literal .name in Mod row in engine/build.zig' });
        }
        name = tokens[vStart].value;
      } else if (fieldName === 'root') {
        if (fEnd - vStart !== 1 || tokens[vStart].type !== 'str' || !tokens[vStart].value) {
          return finish({ ok: false, reason: 'non-literal .root in Mod row in engine/build.zig' });
        }
        root = tokens[vStart].value;
      } else if (fieldName === 'imports') {
        const parsedImp = parseImportsExpr(vStart, fEnd);
        if (!parsedImp.ok) return finish({ ok: false, reason: parsedImp.reason });
        imports = parsedImp.items;
      } else if (
        fieldName === 'libc' ||
        fieldName === 'tested' ||
        fieldName === 'tiny' ||
        fieldName === 'test_safe' ||
        fieldName === 'header' ||
        fieldName === 'ravine_bin' ||
        fieldName === 'native'
      ) {
        const bVal = parseBoolExpr(vStart, fEnd);
        if (bVal === null) {
          return finish({ ok: false, reason: `non-literal boolean .${fieldName} in Mod row in engine/build.zig` });
        }
        if (fieldName === 'libc') libc = bVal;
        else if (fieldName === 'tested') tested = bVal;
        else if (fieldName === 'tiny') tiny = bVal;
        else if (fieldName === 'test_safe') testSafe = bVal;
        else if (fieldName === 'header') header = bVal;
        else if (fieldName === 'ravine_bin') ravine_bin = bVal;
        else if (fieldName === 'native') native = bVal;
      } else if (fieldName === 'step') {
        const parsedStep = parseOptStringExpr(vStart, fEnd);
        if (!parsedStep.ok) {
          return finish({ ok: false, reason: 'non-literal .step in Mod row in engine/build.zig' });
        }
        step = parsedStep.value;
      } else if (fieldName === 'about') {
        if (fEnd - vStart !== 1 || tokens[vStart].type !== 'str' || tokens[vStart].value === undefined) {
          return finish({ ok: false, reason: 'non-literal .about in Mod row in engine/build.zig' });
        }
        about = tokens[vStart].value;
      } else {
        return finish({ ok: false, reason: `unexpected Mod field '.${fieldName}' in engine/build.zig` });
      }
    }

    if (!name || !root || imports === null) {
      return finish({ ok: false, reason: 'Mod row missing .name, .root, or .imports in engine/build.zig' });
    }
    if (!ZIG_IDENT_RE.test(name)) {
      return finish({ ok: false, reason: `invalid module name '${name}' in engine/build.zig` });
    }
    if (modulesByName.has(name)) {
      return finish({ ok: false, reason: `duplicate module name '${name}' in engine/build.zig` });
    }
    const normalizedRoot = normalizeRepoRelPath('engine', root);
    if (!normalizedRoot || !normalizedRoot.startsWith('engine/')) {
      return finish({ ok: false, reason: `invalid module root '${root}' for '${name}' in engine/build.zig` });
    }

    const spec = {
      name,
      root: normalizedRoot,
      imports,
      libc,
      tested,
      tiny,
      testSafe,
      header,
      ravine_bin,
      native,
      step,
      about,
    };
    modules.push(spec);
    modulesByName.set(name, spec);
  }

  if (modules.length === 0) {
    return finish({ ok: false, reason: 'engine/build.zig parsed 0 modules' });
  }

  for (const mod of modules) {
    for (const imp of mod.imports) {
      if (!modulesByName.has(imp)) {
        return finish({ ok: false, reason: `module '${mod.name}' imports unknown module '${imp}' in engine/build.zig` });
      }
    }
  }

  // Pass 2: Extract `addCopyFile`, literal `addAnonymousImport`, `b.addFmt`, and `linkBoundary` C paths.
  /** @type {Map<string, string>} */
  const anonymousImports = new Map();
  for (const ext of shippedExtensions) {
    const mapped = normalizeRepoRelPath('engine', `../extensions/${ext}/manifest.json`);
    if (!mapped) return finish({ ok: false, reason: `invalid shipped extension '${ext}' in engine/build.zig` });
    anonymousImports.set(`shipped_${ext.replaceAll('-', '_')}`, mapped);
  }
  for (const f of shippedFiles) {
    const mapped = normalizeRepoRelPath('engine', `../extensions/${f.ext}/${f.file}`);
    if (!mapped) return finish({ ok: false, reason: `invalid shipped file '${f.ext}/${f.file}' in engine/build.zig` });
    anonymousImports.set(f.embed, mapped);
  }

  /** @type {Map<string, string>} */
  const copyFileVars = new Map();
  /** @type {string[]} */
  const fmtPaths = [];
  let fmtOk = false;
  let fmtHadError = false;
  /** @type {string | undefined} */
  let fmtError;
  /** @type {Set<string>} */
  const boundaryCPaths = new Set(['engine/src/helper/boundary/c']);

  /**
   * Parses `b.path("<rel>")` at `idx` and returns normalized repo path + nextIdx, or null.
   * @param {number} idx
   * @param {number} limit
   * @returns {{ rel: string, nextIdx: number } | null}
   */
  const parseBPathCall = (idx, limit) => {
    if (idx + 5 >= limit) return null;
    const strTok = tokens[idx + 4];
    if (
      tokens[idx].type === 'ident' &&
      tokens[idx + 1].text === '.' &&
      tokens[idx + 2].type === 'ident' &&
      tokens[idx + 2].text === 'path' &&
      tokens[idx + 3].text === '(' &&
      strTok.type === 'str' &&
      strTok.value !== undefined &&
      tokens[idx + 5].text === ')'
    ) {
      const normalized = normalizeRepoRelPath('engine', strTok.value);
      if (!normalized) return null;
      return { rel: normalized, nextIdx: idx + 6 };
    }
    return null;
  };

  // Pass 2a: Collect all `addCopyFile` bindings first so order relative to `makeModules` does not matter.
  for (let i = 0; i < len; i += 1) {
    // `const <var> = <owner>.addCopyFile(b.path("<src>"), ...)`
    if (
      tokens[i].type === 'ident' &&
      tokens[i].text === 'const' &&
      i + 7 < len &&
      tokens[i + 1].type === 'ident' &&
      tokens[i + 2].text === '=' &&
      tokens[i + 3].type === 'ident' &&
      tokens[i + 4].text === '.' &&
      tokens[i + 5].type === 'ident' &&
      tokens[i + 5].text === 'addCopyFile' &&
      tokens[i + 6].text === '('
    ) {
      const varName = tokens[i + 1].text;
      const parsedPath = parseBPathCall(i + 7, len);
      if (parsedPath) {
        copyFileVars.set(varName, parsedPath.rel);
      }
      continue;
    }

    // `.<field> = <owner>.addCopyFile(b.path("<src>"), ...)`
    if (
      tokens[i].type === 'punct' &&
      tokens[i].text === '.' &&
      i + 7 < len &&
      tokens[i + 1].type === 'ident' &&
      tokens[i + 2].text === '=' &&
      tokens[i + 3].type === 'ident' &&
      tokens[i + 4].text === '.' &&
      tokens[i + 5].type === 'ident' &&
      tokens[i + 5].text === 'addCopyFile' &&
      tokens[i + 6].text === '('
    ) {
      const fieldName = tokens[i + 1].text;
      const parsedPath = parseBPathCall(i + 7, len);
      if (parsedPath) {
        copyFileVars.set(fieldName, parsedPath.rel);
      }
      continue;
    }
  }

  // Pass 2b: Extract literal `addAnonymousImport`, `b.addFmt`, and `linkBoundary` C paths.
  for (let i = 0; i < len; i += 1) {
    // `.addAnonymousImport("<name>", .{ .root_source_file = b.path("<rel>") | <var> | shared.<var> })`
    if (
      tokens[i].type === 'ident' &&
      tokens[i].text === 'addAnonymousImport' &&
      i + 1 < len &&
      tokens[i + 1].text === '('
    ) {
      const closeCall = findMatching(i + 1, '(', ')');
      const nameTok = tokens[i + 2];
      if (closeCall !== -1 && nameTok && nameTok.type === 'str' && nameTok.value) {
        const importName = nameTok.value;
        // Find `.root_source_file = ...` inside the call.
        for (let k = i + 3; k + 3 < closeCall; k += 1) {
          if (
            tokens[k].text === '.' &&
            tokens[k + 1].type === 'ident' &&
            tokens[k + 1].text === 'root_source_file' &&
            tokens[k + 2].text === '='
          ) {
            const vIdx = k + 3;
            const parsedPath = parseBPathCall(vIdx, closeCall);
            if (parsedPath) {
              anonymousImports.set(importName, parsedPath.rel);
            } else if (
              vIdx + 2 < closeCall &&
              tokens[vIdx].type === 'ident' &&
              tokens[vIdx + 1].text === '.' &&
              tokens[vIdx + 2].type === 'ident'
            ) {
              const target = copyFileVars.get(tokens[vIdx + 2].text);
              if (target) anonymousImports.set(importName, target);
            } else if (tokens[vIdx].type === 'ident') {
              const target = copyFileVars.get(tokens[vIdx].text);
              if (target) anonymousImports.set(importName, target);
            }
            break;
          }
        }
      }
      continue;
    }

    // `b.addFmt(.{ .paths = &.{ b.path("..."), ... }, ... })`
    if (
      tokens[i].type === 'ident' &&
      tokens[i].text === 'addFmt' &&
      i + 1 < len &&
      tokens[i + 1].text === '('
    ) {
      const closeCall = findMatching(i + 1, '(', ')');
      if (closeCall === -1) {
        fmtOk = false;
        fmtHadError = true;
        fmtError = 'unclosed b.addFmt(...) in engine/build.zig';
        continue;
      }
      let foundPaths = false;
      let parseFailed = false;
      for (let k = i + 2; k + 5 < closeCall; k += 1) {
        if (
          tokens[k].text === '.' &&
          tokens[k + 1].type === 'ident' &&
          tokens[k + 1].text === 'paths' &&
          tokens[k + 2].text === '=' &&
          tokens[k + 3].text === '&' &&
          tokens[k + 4].text === '.' &&
          tokens[k + 5].text === '{'
        ) {
          foundPaths = true;
          const closeBrace = findMatching(k + 5, '{', '}');
          if (closeBrace === -1 || closeBrace >= closeCall) {
            parseFailed = true;
            fmtError = 'unclosed .paths in b.addFmt in engine/build.zig';
            break;
          }
          for (const [pStart, pEnd] of splitTopLevelCommas(k + 6, closeBrace)) {
            const parsed = parseBPathCall(pStart, pEnd);
            if (!parsed || parsed.nextIdx !== pEnd) {
              parseFailed = true;
              fmtError = 'non-literal path in b.addFmt(.paths) in engine/build.zig';
              break;
            }
            fmtPaths.push(parsed.rel);
          }
          break;
        }
      }
      if (foundPaths && !parseFailed && fmtPaths.length > 0 && !fmtHadError) {
        fmtOk = true;
      } else {
        fmtOk = false;
        fmtHadError = true;
        if (!fmtError) fmtError = 'missing or empty .paths in b.addFmt in engine/build.zig';
      }
      continue;
    }

    // `fn linkBoundary(...) { ... }`: capture any literal `.c` / `.h` paths.
    if (
      tokens[i].type === 'ident' &&
      tokens[i].text === 'fn' &&
      i + 1 < len &&
      tokens[i + 1].type === 'ident' &&
      tokens[i + 1].text === 'linkBoundary'
    ) {
      let openBody = i + 2;
      while (openBody < len && tokens[openBody].text !== '{') openBody += 1;
      if (openBody < len) {
        const closeBody = findMatching(openBody, '{', '}');
        if (closeBody !== -1) {
          for (let k = openBody + 1; k < closeBody; k += 1) {
            const litTok = tokens[k];
            if (litTok.type === 'str' && litTok.value && (litTok.value.endsWith('.c') || litTok.value.endsWith('.h'))) {
              const norm = normalizeRepoRelPath('engine', litTok.value);
              if (norm) boundaryCPaths.add(norm);
            }
          }
        }
      }
    }
  }

  return finish({
    ok: true,
    modules,
    modulesByName,
    suiteImports,
    shippedExtensions,
    shippedFiles,
    anonymousImports,
    fmtPaths: [...new Set(fmtPaths)].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)),
    fmtOk,
    ...(fmtError ? { fmtError } : {}),
    boundaryCPaths: [...boundaryCPaths].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)),
  });
}

/**
 * Reads a Zig source file once per `session`, populating both `entryCache` (file digest) and
 * `zigDirectivesCache` (static `@import`/`@embedFile` directives) from the same disk read.
 * @param {{
 *   absRoot: string,
 *   realRoot: string,
 *   rel: string,
 *   env: NodeJS.ProcessEnv,
 *   session?: CacheSession,
 * }} opts
 * @returns {{ ok: true, directives: ZigDirective[] } | { ok: false, reason: string }}
 */
function readAndScanZigFile({ absRoot, realRoot, rel, env, session }) {
  if (session && session.zigDirectivesCache.has(rel)) {
    return /** @type {{ ok: true, directives: ZigDirective[] } | { ok: false, reason: string }} */ (
      session.zigDirectivesCache.get(rel)
    );
  }
  const absPath = join(absRoot, rel);
  /** @param {{ ok: true, directives: ZigDirective[] } | { ok: false, reason: string }} res */
  const store = (res) => {
    if (session) session.zigDirectivesCache.set(rel, res);
    return res;
  };

  let st;
  try {
    st = lstatSync(absPath);
  } catch {
    return store({ ok: false, reason: `missing Zig source file: ${rel}` });
  }

  if (st.isSymbolicLink()) {
    const sym = inspectSymlink(realRoot, absPath);
    if (!sym.ok || !sym.exists || !sym.realTarget || !sym.targetStat?.isFile()) {
      return store({ ok: false, reason: `unsafe or unreadable Zig symlink: ${rel}` });
    }
    const content = readFileSync(sym.realTarget);
    if (session && !session.entryCache.has(absPath)) {
      const mode = (sym.targetStat.mode & 0o100) !== 0 ? '100755' : '100644';
      session.entryCache.set(absPath, {
        kind: 'symlink',
        ok: true,
        linkTarget: sym.linkTarget,
        targetKind: 'file',
        mode,
        len: content.length,
        sha256: sha256Buffer(content),
      });
    }
    return store({ ok: true, directives: scanZigDirectives(content.toString('utf8')) });
  }

  if (!st.isFile()) {
    return store({ ok: false, reason: `Zig import target is not a regular file: ${rel}` });
  }

  let realPath;
  try {
    realPath = realpathSync(absPath);
  } catch {
    return store({ ok: false, reason: `unresolvable Zig source path: ${rel}` });
  }
  if (!isWithinRoot(realRoot, realPath)) {
    return store({ ok: false, reason: `Zig source path escapes repository root via symlinked parent: ${rel}` });
  }

  const content = readFileSync(realPath);
  if (session && !session.entryCache.has(absPath)) {
    const mode = (st.mode & 0o100) !== 0 ? '100755' : '100644';
    session.entryCache.set(absPath, {
      kind: 'file',
      mode,
      len: content.length,
      sha256: sha256Buffer(content),
    });
  }
  void env;
  return store({ ok: true, directives: scanZigDirectives(content.toString('utf8')) });
}

/**
 * Verifies a non-Zig embedded/header file exists inside `realRoot` (regular file or safe symlink to file).
 * @param {string} absRoot
 * @param {string} realRoot
 * @param {string} rel
 * @returns {{ ok: true } | { ok: false, reason: string }}
 */
function verifyRepoFileExists(absRoot, realRoot, rel) {
  const absPath = join(absRoot, rel);
  const lexical = resolve(realRoot, rel);
  if (!isWithinRoot(realRoot, lexical)) {
    return { ok: false, reason: `referenced file escapes repository root: ${rel}` };
  }
  let st;
  try {
    st = lstatSync(absPath);
  } catch {
    return { ok: false, reason: `referenced file missing on disk: ${rel}` };
  }
  if (st.isSymbolicLink()) {
    const sym = inspectSymlink(realRoot, absPath);
    if (!sym.ok || !sym.exists || !sym.targetStat?.isFile()) {
      return { ok: false, reason: `unsafe or broken symlink target: ${rel}` };
    }
    return { ok: true };
  }
  if (!st.isFile()) {
    return { ok: false, reason: `referenced path is not a regular file: ${rel}` };
  }
  let realPath;
  try {
    realPath = realpathSync(absPath);
  } catch {
    return { ok: false, reason: `unresolvable referenced file path: ${rel}` };
  }
  if (!isWithinRoot(realRoot, realPath)) {
    return { ok: false, reason: `referenced file escapes repository root via symlinked parent: ${rel}` };
  }
  return { ok: true };
}

/**
 * Walks the exact transitive static `@import` / `@embedFile` closure for a module declared in
 * `engine/build.zig`. Fails closed (`{ ok: false, reason }`) on any non-literal directive,
 * unresolved module/file, escaping path, or missing file on disk.
 * @param {{
 *   absRoot: string,
 *   realRoot: string,
 *   buildGraph: Extract<EngineBuildGraphResult, { ok: true }>,
 *   moduleName: string,
 *   env: NodeJS.ProcessEnv,
 *   session?: CacheSession,
 * }} opts
 * @returns {ZigClosureResult}
 */
export function resolveZigModuleClosure({ absRoot, realRoot, buildGraph, moduleName, env, session }) {
  if (session && session.moduleClosureCache.has(moduleName)) {
    return /** @type {ZigClosureResult} */ (session.moduleClosureCache.get(moduleName));
  }

  /** @param {ZigClosureResult} res */
  const store = (res) => {
    if (session) session.moduleClosureCache.set(moduleName, res);
    return res;
  };

  if (!buildGraph.modulesByName.has(moduleName)) {
    return store({ ok: false, reason: `module '${moduleName}' not found in engine/build.zig` });
  }

  let canonicalRoot = realRoot;
  if (!session) {
    try {
      canonicalRoot = realpathSync(realRoot);
    } catch {
      return store({ ok: false, reason: 'unresolvable repository root' });
    }
  }

  /** @type {Set<string>} */
  const files = new Set(['engine/build.zig', 'engine/build.zig.zon']);
  /** @type {Set<string>} */
  const visitedFileCtx = new Set();
  /** @type {Set<string>} */
  const visitedModules = new Set();
  let hasNative = false;
  let hasPaths = false;
  /** @type {string | null} */
  let failReason = null;

  /**
   * @param {string} rel
   * @returns {boolean}
   */
  const addVerifiedFile = (rel) => {
    const check = verifyRepoFileExists(absRoot, canonicalRoot, rel);
    if (!check.ok) {
      failReason = check.reason;
      return false;
    }
    files.add(rel);
    return true;
  };

  /**
   * @param {string} mName
   */
  const visitModule = (mName) => {
    if (failReason || visitedModules.has(mName)) return;
    const mod = buildGraph.modulesByName.get(mName);
    if (!mod) {
      failReason = `unknown module '${mName}' referenced during closure walk`;
      return;
    }
    visitedModules.add(mName);
    if (mod.header) {
      if (!addVerifiedFile('engine/include/ravine_client.h')) return;
    }
    if (mod.ravine_bin) {
      if (!buildGraph.modulesByName.has('command')) {
        failReason = `module '${mName}' requires ravine_bin but module 'command' is missing from engine/build.zig`;
        return;
      }
      visitModule('command');
      if (failReason) return;
    }
    if (mod.native) hasNative = true;
    if (mod.name === 'source_check') hasPaths = true;
    visitFile(mod.root, { name: mod.name, imports: mod.imports });
  };

  const visitGvguard = () => {
    visitFile('engine/src/helper/daemon/gvguard_main.zig', {
      name: '__gvguard_main',
      imports: ['helper_guard'],
    });
  };

  /**
   * @param {string} rel
   * @param {{ name: string, imports: string[] }} modCtx
   */
  const visitFile = (rel, modCtx) => {
    if (failReason) return;
    const key = `${modCtx.name}\0${rel}`;
    if (visitedFileCtx.has(key)) return;
    visitedFileCtx.add(key);

    const lexical = resolve(canonicalRoot, rel);
    if (!isWithinRoot(canonicalRoot, lexical)) {
      failReason = `Zig source path escapes repository root: ${rel}`;
      return;
    }

    const scanned = readAndScanZigFile({ absRoot, realRoot: canonicalRoot, rel, env, session });
    if (!scanned.ok) {
      failReason = scanned.reason;
      return;
    }
    files.add(rel);

    const relDir = posix.dirname(rel);
    for (const dir of scanned.directives) {
      if (failReason) return;
      if (dir.kind === 'ambiguous') {
        failReason = `${dir.reason} in ${rel}`;
        return;
      }
      const arg = dir.target;
      if (dir.kind === 'embedFile') {
        const mapped = buildGraph.anonymousImports.get(arg);
        if (mapped) {
          addVerifiedFile(mapped);
          continue;
        }
        const resolvedRel = normalizeRepoRelPath(relDir, arg);
        if (!resolvedRel) {
          failReason = `@embedFile("${arg}") escapes repository root in ${rel}`;
          return;
        }
        addVerifiedFile(resolvedRel);
        continue;
      }

      // `@import("...")`
      if (arg === 'std' || arg === 'builtin' || arg === 'root' || arg === 'build_options' || arg === 'build_info') {
        continue;
      }
      if (arg === 'paths') {
        hasPaths = true;
        continue;
      }
      if (arg === 'ravine_client_h') {
        addVerifiedFile('engine/include/ravine_client.h');
        continue;
      }
      if (arg === 'ravine_bin') {
        if (!buildGraph.modulesByName.has('command')) {
          failReason = `@import("ravine_bin") in ${rel} requires module 'command'`;
          return;
        }
        visitModule('command');
        continue;
      }
      if (arg === 'gvguard' || arg === 'runner_guard') {
        visitGvguard();
        continue;
      }
      if (arg === 'helper_guard') {
        if (!modCtx.imports.includes('helper_guard')) {
          failReason = `undeclared @import("helper_guard") in ${rel}`;
          return;
        }
        visitFile('engine/src/helper/daemon/gvproxy.zig', {
          name: '__helper_guard',
          imports: ['io'],
        });
        continue;
      }
      const anonMapped = buildGraph.anonymousImports.get(arg);
      if (anonMapped) {
        if (anonMapped.endsWith('.zig')) {
          visitFile(anonMapped, { name: `__anon:${arg}`, imports: [] });
        } else {
          addVerifiedFile(anonMapped);
        }
        continue;
      }
      if (arg.endsWith('.zig')) {
        const resolvedRel = normalizeRepoRelPath(relDir, arg);
        if (!resolvedRel) {
          failReason = `@import("${arg}") escapes repository root in ${rel}`;
          return;
        }
        visitFile(resolvedRel, modCtx);
        continue;
      }
      if (modCtx.imports.includes(arg) && buildGraph.modulesByName.has(arg)) {
        visitModule(arg);
        continue;
      }
      failReason = `unresolved @import("${arg}") in ${rel} (module ${modCtx.name})`;
      return;
    }
  };

  visitModule(moduleName);
  if (failReason) return store({ ok: false, reason: failReason });

  // Verify `engine/build.zig.zon` exists too (always part of every engine closure).
  if (!addVerifiedFile('engine/build.zig.zon')) {
    return store({ ok: false, reason: failReason ?? 'missing engine/build.zig.zon' });
  }

  if (hasNative) {
    const boundaryFiles = listClosureFiles(absRoot, buildGraph.boundaryCPaths, env, session);
    for (const f of boundaryFiles) files.add(f);
  }
  if (hasPaths) {
    const sourceCheckTree = listClosureFiles(absRoot, ['engine/src', 'engine/test', 'engine/sim', 'engine/check'], env, session);
    for (const f of sourceCheckTree) files.add(f);
  }

  return store({
    ok: true,
    files: [...files].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)),
  });
}

// -----------------------------------------------------------------------------
// Website / App auxiliary hashers
// -----------------------------------------------------------------------------

/**
 * Recursively collects all `at` path prefixes referenced by JSON objects inside `plan/`.
 * @param {unknown} value
 * @param {Set<string>} out
 */
function collectAtStrings(value, out) {
  if (!value || typeof value !== 'object') return;
  if (Array.isArray(value)) {
    for (const item of value) collectAtStrings(item, out);
    return;
  }
  const obj = /** @type {Record<string, unknown>} */ (value);
  for (const [k, v] of Object.entries(obj)) {
    if (k === 'at') {
      if (typeof v === 'string' && v.length > 0) {
        const sepIdx = v.indexOf('::');
        out.add(sepIdx === -1 ? v : v.slice(0, sepIdx));
      } else if (Array.isArray(v)) {
        for (const item of v) {
          if (typeof item === 'string' && item.length > 0) {
            const sepIdx = item.indexOf('::');
            out.add(sepIdx === -1 ? item : item.slice(0, sepIdx));
          }
        }
      }
    } else {
      collectAtStrings(v, out);
    }
  }
}

/**
 * Hashes the existence of every repository path referenced by `plan/` `at` fields (matching
 * `website/src/workshop/data.ts`'s `existsSync(join(repository, path))` check).
 * @param {{
 *   hash: import('node:crypto').Hash,
 *   absRoot: string,
 *   realRoot: string,
 *   env: NodeJS.ProcessEnv,
 *   uncacheableReasons: string[],
 *   session?: CacheSession,
 * }} opts
 */
function hashPlanAtExistence({ hash, absRoot, realRoot, env, uncacheableReasons, session }) {
  const planFiles = listClosureFiles(absRoot, ['plan'], env, session).filter((rel) => rel.endsWith('.json'));
  /** @type {Set<string>} */
  const atPaths = new Set();
  /** @type {string[]} */
  const parseErrors = [];

  for (const rel of planFiles) {
    const abs = join(absRoot, rel);
    let st;
    try {
      st = lstatSync(abs);
    } catch {
      continue;
    }
    if (!st.isFile()) continue;
    try {
      const parsed = JSON.parse(readFileSync(abs, 'utf8'));
      collectAtStrings(parsed, atPaths);
    } catch {
      parseErrors.push(rel);
    }
  }

  for (const rel of parseErrors) {
    hash.update(`plan-at-parse-error:${rel}\0`);
  }

  const sortedPaths = [...atPaths].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  for (const relPath of sortedPaths) {
    if (!relPath || isAbsolute(relPath)) {
      hash.update(`plan-at:${relPath}\0invalid\0`);
      continue;
    }
    const lexical = resolve(realRoot, relPath);
    if (!isWithinRoot(realRoot, lexical)) {
      hash.update(`plan-at:${relPath}\0outside\0`);
      continue;
    }
    const abs = join(absRoot, relPath);
    /** @type {import('node:fs').Stats | null} */
    let st = null;
    try {
      st = lstatSync(abs);
    } catch {
      // Missing on disk.
    }
    if (st && st.isSymbolicLink()) {
      const sym = inspectSymlink(realRoot, abs);
      if (!sym.ok) {
        uncacheableReasons.push(`${sym.reason}: ${relPath}`);
        hash.update(`plan-at:${relPath}\0unsafe-symlink\0`);
        continue;
      }
      hash.update(`plan-at:${relPath}\0symlink:${sym.exists ? '1' : '0'}\0target:${sym.linkTarget}\0`);
      continue;
    }
    if (st) {
      let realTarget;
      try {
        realTarget = realpathSync(abs);
      } catch {
        uncacheableReasons.push(`unresolvable plan-at path: ${relPath}`);
        hash.update(`plan-at:${relPath}\0unresolvable\0`);
        continue;
      }
      if (!isWithinRoot(realRoot, realTarget)) {
        uncacheableReasons.push(`plan-at path escapes repository root via symlinked parent: ${relPath}`);
        hash.update(`plan-at:${relPath}\0unsafe-path\0`);
        continue;
      }
    }
    const present = existsSync(abs);
    hash.update(`plan-at:${relPath}\0exists:${present ? '1' : '0'}\0`);
  }
}

/**
 * Hashes gitignored `website/.env*` files read automatically by Vite and Vitest.
 * @param {{
 *   hash: import('node:crypto').Hash,
 *   absRoot: string,
 *   realRoot: string,
 *   env: NodeJS.ProcessEnv,
 *   uncacheableReasons: string[],
 *   session?: CacheSession,
 * }} opts
 * @returns {number}
 */
function hashWebsiteEnvFiles({ hash, absRoot, realRoot, env, uncacheableReasons, session }) {
  const websiteDir = join(absRoot, 'website');
  let names;
  try {
    names = readdirSync(websiteDir);
  } catch {
    return 0;
  }
  const envNames = names.filter((n) => n.startsWith('.env')).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  let count = 0;
  for (const name of envNames) {
    count += hashEntry({
      hash,
      absRoot,
      realRoot,
      rel: `website/${name}`,
      absPath: join(websiteDir, name),
      tag: 'website-env',
      env,
      uncacheableReasons,
      session,
    });
  }
  return count;
}

/**
 * Hashes a gitignored staged directory (`app/.vm-out`, `app/.linux-x86_64-out`) when present.
 * @param {{
 *   hash: import('node:crypto').Hash,
 *   absRoot: string,
 *   realRoot: string,
 *   relDir: string,
 *   env: NodeJS.ProcessEnv,
 *   uncacheableReasons: string[],
 *   session?: CacheSession,
 * }} opts
 * @returns {number}
 */
function hashStagedDir({ hash, absRoot, realRoot, relDir, env, uncacheableReasons, session }) {
  const absDir = join(absRoot, relDir);
  let st;
  try {
    st = lstatSync(absDir);
  } catch {
    hash.update(`staged-dir:${relDir}:absent\0`);
    return 0;
  }
  if (st.isSymbolicLink()) {
    uncacheableReasons.push(`staged directory is a symlink: ${relDir}`);
    hash.update(`staged-dir:${relDir}:symlink\0`);
    return 0;
  }
  if (!st.isDirectory()) {
    hash.update(`staged-dir:${relDir}:non-dir\0`);
    return hashEntry({
      hash,
      absRoot,
      realRoot,
      rel: relDir,
      absPath: absDir,
      tag: 'staged-file',
      env,
      uncacheableReasons,
      session,
    });
  }
  hash.update(`staged-dir:${relDir}:present\0`);
  let count = 0;
  /**
   * @param {string} curAbs
   * @param {string} curRel
   */
  function walk(curAbs, curRel) {
    const entries = readdirSync(curAbs).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    for (const name of entries) {
      const childAbs = join(curAbs, name);
      const childRel = `${curRel}/${name}`;
      let childSt;
      try {
        childSt = lstatSync(childAbs);
      } catch {
        continue;
      }
      if (childSt.isDirectory()) {
        hash.update(`staged-subdir:${childRel}\0`);
        walk(childAbs, childRel);
      } else {
        count += hashEntry({
          hash,
          absRoot,
          realRoot,
          rel: childRel,
          absPath: childAbs,
          tag: 'staged-file',
          env,
          uncacheableReasons,
          session,
        });
      }
    }
  }
  walk(absDir, relDir);
  return count;
}

// -----------------------------------------------------------------------------
// Scope key computation, receipt storage, and batch / engine-plan orchestration
// -----------------------------------------------------------------------------

/**
 * Computes the deterministic SHA-256 content-addressed cache key for `scope`.
 * @param {{
 *   root: string,
 *   scope: string,
 *   env?: NodeJS.ProcessEnv,
 *   toolchain?: Record<string, string>,
 *   session?: CacheSession,
 * }} options
 * @returns {{
 *   scope: string,
 *   key: string,
 *   fileCount: number,
 *   toolchain: Record<string, string>,
 *   unavailableToolchain: string[],
 *   uncacheableReasons: string[],
 *   optimize?: 'safe' | 'debug' | 'unknown',
 *   fallback?: boolean,
 * }}
 */
export function computeScopeKey({ root, scope, env = process.env, toolchain: overrides, session }) {
  const staticSpec = SCOPES[scope];
  const granular = parseGranularScope(scope);
  if (!staticSpec && !granular) throw new Error(`unknown cache scope: ${scope}`);

  const absRoot = session ? session.absRoot : resolve(root);
  const realRoot = session ? session.realRoot : realpathSync(absRoot);
  const { values: toolchain, unavailable } = detectToolchain(scope, env, overrides, session);
  /** @type {string[]} */
  const uncacheableReasons = [];
  let fallback = false;
  /** @type {'safe' | 'debug' | 'unknown' | undefined} */
  let resolvedOptimize;

  const hash = createHash('sha256');
  hash.update(`ravine-check-cache-v${CACHE_SCHEMA_VERSION}\0`);
  hash.update(`scope:${scope}\0`);

  for (const k of Object.keys(toolchain).sort()) {
    hash.update(`toolchain:${k}\0${toolchain[k]}\0`);
  }

  let hashedCount = 0;

  if (granular) {
    hash.update(`limitsProfile:${granular.limitsProfile}\0`);

    const buildGraph = parseEngineBuildZig(absRoot, realRoot, session);
    /** @type {'safe' | 'debug' | 'unknown'} */
    let effectiveOptimize = granular.optimize === 'auto' ? 'unknown' : granular.optimize;
    if (buildGraph.ok && (granular.kind === 'test-prod' || granular.kind === 'test-tiny')) {
      const optMod = buildGraph.modulesByName.get(granular.moduleName);
      if (optMod) effectiveOptimize = optMod.testSafe ? 'safe' : 'debug';
    }
    resolvedOptimize = effectiveOptimize;
    hash.update(`optimize:${effectiveOptimize}\0`);
    /** @type {string[] | null} */
    let resolvedFiles = null;
    /** @type {string | null} */
    let fallbackReason = null;

    if (!buildGraph.ok) {
      fallbackReason = `failed to parse engine/build.zig: ${buildGraph.reason}`;
    } else if (granular.kind === 'preflight') {
      if (!buildGraph.fmtOk) {
        fallbackReason = `failed to parse b.addFmt in engine/build.zig: ${buildGraph.fmtError ?? 'unknown error'}`;
      } else {
        const preflightPaths = [
          ...new Set([
            'engine/build.zig',
            'engine/build.zig.zon',
            'engine/include',
            'engine/src',
            'engine/check',
            'engine/sim',
            'engine/test',
            ...buildGraph.fmtPaths,
            ...buildGraph.anonymousImports.values(),
            ...buildGraph.boundaryCPaths,
            'extensions',
            'vm/image/guest-setup.sh',
            ...CI_INPUTS,
          ]),
        ];
        resolvedFiles = listClosureFiles(absRoot, preflightPaths, env, session);
      }
    } else {
      const mod = buildGraph.modulesByName.get(granular.moduleName);
      if (granular.kind === 'test-prod' && (!mod || !mod.tested)) {
        throw new Error(`unknown cache scope: ${scope}`);
      }
      if (granular.kind === 'test-tiny' && (!mod || !mod.tested || !mod.tiny)) {
        throw new Error(`unknown cache scope: ${scope}`);
      }
      if (granular.kind === 'sim' && !mod) {
        fallbackReason = `module '${granular.moduleName}' missing from engine/build.zig`;
      } else {
        const closure = resolveZigModuleClosure({
          absRoot,
          realRoot,
          buildGraph,
          moduleName: granular.moduleName,
          env,
          session,
        });
        if (!closure.ok) {
          fallbackReason = closure.reason;
        } else {
          const ciFiles = listClosureFiles(absRoot, CI_INPUTS, env, session);
          resolvedFiles = [...new Set([...closure.files, ...ciFiles])].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
        }
      }
    }

    if (fallbackReason !== null || resolvedFiles === null) {
      fallback = true;
      uncacheableReasons.push(fallbackReason ?? 'granular closure unavailable');
      hash.update('closure-fallback:full-engine\0');
      const fullFiles = listClosureFiles(absRoot, FULL_ENGINE_FALLBACK_PATHS, env, session);
      for (const rel of fullFiles) {
        hashedCount += hashEntry({
          hash,
          absRoot,
          realRoot,
          rel,
          absPath: join(absRoot, rel),
          tag: 'file',
          env,
          uncacheableReasons,
          session,
        });
      }
    } else {
      for (const rel of resolvedFiles) {
        hashedCount += hashEntry({
          hash,
          absRoot,
          realRoot,
          rel,
          absPath: join(absRoot, rel),
          tag: 'file',
          env,
          uncacheableReasons,
          session,
        });
      }
    }
  } else if (staticSpec.linksMode) {
    // 1. Tracked `.md` files scanned by `lychee_links` (`git ls-files -z -- '*.md'`).
    const trackedMdFiles = listTrackedFiles(absRoot, ['*.md'], env, session);
    for (const rel of trackedMdFiles) {
      hashedCount += hashEntry({
        hash,
        absRoot,
        realRoot,
        rel,
        absPath: join(absRoot, rel),
        tag: 'tracked-md',
        env,
        uncacheableReasons,
        emitMissing: true,
        session,
      });
    }

    // 2. Lychee configuration files at repo root (`lychee.toml`, `.lycheeignore`), even if gitignored.
    for (const cfg of LYCHEE_CONFIG_FILES) {
      const absCfg = join(absRoot, cfg);
      try {
        lstatSync(absCfg);
        hashedCount += hashEntry({
          hash,
          absRoot,
          realRoot,
          rel: cfg,
          absPath: absCfg,
          tag: 'lychee-config',
          env,
          uncacheableReasons,
          session,
        });
      } catch {
        hash.update(`lychee-config:${cfg}:absent\0`);
      }
    }

    // 3. Target-existence manifest with explicit tracked vs untracked tags and resolved symlink existence.
    const trackedAll = listTrackedFiles(absRoot, [], env, session);
    const trackedSet = new Set(trackedAll);
    const untrackedAll = listUntrackedFiles(absRoot, [], env, session);
    const repoManifestPaths = [...new Set([...trackedAll, ...untrackedAll])].sort((a, b) =>
      a < b ? -1 : a > b ? 1 : 0,
    );
    for (const rel of repoManifestPaths) {
      const abs = join(absRoot, rel);
      let st;
      try {
        st = lstatSync(abs);
      } catch {
        // Deleted tracked file does not exist in working tree.
        continue;
      }
      const trackTag = trackedSet.has(rel) ? 'tracked' : 'untracked';
      if (st.isSymbolicLink()) {
        const sym = inspectSymlink(realRoot, abs);
        if (!sym.ok) {
          uncacheableReasons.push(`${sym.reason}: ${rel}`);
          hash.update(`repo-path:${trackTag}:unsafe-symlink:${rel}\0`);
        } else {
          const resolvedExists = existsSync(abs) ? '1' : '0';
          hash.update(`repo-path:${trackTag}:symlink:${rel}\0target:${sym.linkTarget}\0exists:${resolvedExists}\0`);
        }
      } else if (st.isDirectory()) {
        const gitlink = inspectCleanGitlink(absRoot, rel, env);
        if (gitlink) {
          hash.update(`repo-path:${trackTag}:gitlink:${rel}\0sha:${gitlink.sha}\0`);
        } else {
          uncacheableReasons.push(`unexpected directory in repo manifest: ${rel}`);
          hash.update(`repo-path:${trackTag}:unexpected-dir:${rel}\0`);
        }
      } else {
        let realTarget;
        try {
          realTarget = realpathSync(abs);
        } catch {
          uncacheableReasons.push(`unresolvable path in repo manifest: ${rel}`);
          hash.update(`repo-path:${trackTag}:unresolvable:${rel}\0`);
          continue;
        }
        if (!isWithinRoot(realRoot, realTarget)) {
          uncacheableReasons.push(`path escapes repository root via symlinked parent: ${rel}`);
          hash.update(`repo-path:${trackTag}:unsafe-path:${rel}\0`);
        } else {
          hash.update(`repo-path:${trackTag}:file:${rel}\0`);
        }
      }
    }

    // 4. CI script inputs.
    const ciFiles = listClosureFiles(absRoot, staticSpec.paths, env, session, staticSpec.excludePaths);
    for (const rel of ciFiles) {
      hashedCount += hashEntry({
        hash,
        absRoot,
        realRoot,
        rel,
        absPath: join(absRoot, rel),
        tag: 'file',
        env,
        uncacheableReasons,
        session,
      });
    }
  } else {
    if (staticSpec.websiteMode) {
      if (typeof env.WORKSHOP_PLAN === 'string' && env.WORKSHOP_PLAN.trim() !== '') {
        uncacheableReasons.push('WORKSHOP_PLAN is set');
        hash.update(`env:WORKSHOP_PLAN\0${env.WORKSHOP_PLAN}\0`);
      }
      hashPlanAtExistence({ hash, absRoot, realRoot, env, uncacheableReasons, session });
      hashedCount += hashWebsiteEnvFiles({ hash, absRoot, realRoot, env, uncacheableReasons, session });
    }

    if (staticSpec.appMode) {
      /** @type {string[]} */
      const activeOverrides = [];
      for (const k of APP_OVERRIDE_ENV_KEYS) {
        if (typeof env[k] === 'string' && env[k].length > 0) activeOverrides.push(k);
      }
      for (const k of Object.keys(env).sort()) {
        if (k.startsWith('RAVINE_BUNDLE_') && typeof env[k] === 'string' && env[k].length > 0) {
          activeOverrides.push(k);
        }
      }
      if (activeOverrides.length > 0) {
        uncacheableReasons.push(`app override env var set: ${activeOverrides.join(', ')}`);
        for (const k of activeOverrides) {
          hash.update(`env:${k}\0${env[k]}\0`);
        }
      }
      for (const relDir of APP_STAGED_DIRS) {
        hashedCount += hashStagedDir({ hash, absRoot, realRoot, relDir, env, uncacheableReasons, session });
      }
    }

    const files = listClosureFiles(absRoot, staticSpec.paths, env, session, staticSpec.excludePaths);
    for (const rel of files) {
      hashedCount += hashEntry({
        hash,
        absRoot,
        realRoot,
        rel,
        absPath: join(absRoot, rel),
        tag: 'file',
        env,
        uncacheableReasons,
        session,
      });
    }
  }

  return {
    scope,
    key: hash.digest('hex'),
    fileCount: hashedCount,
    toolchain,
    unavailableToolchain: unavailable,
    uncacheableReasons,
    ...(resolvedOptimize !== undefined ? { optimize: resolvedOptimize } : {}),
    ...(fallback ? { fallback: true } : {}),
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
 *   session?: CacheSession,
 * }} options
 */
export function getCachedVerdict({ root, scope, cacheDir, env = process.env, toolchain, session }) {
  if (env.RAVINE_NO_CACHE === '1') {
    return { hit: false, cacheable: false, reason: 'bypassed by RAVINE_NO_CACHE=1' };
  }
  const computed = computeScopeKey({ root, scope, env, toolchain, session });
  if (computed.unavailableToolchain.length > 0) {
    return {
      hit: false,
      cacheable: false,
      key: computed.key,
      fileCount: computed.fileCount,
      reason: `unavailable toolchain: ${computed.unavailableToolchain.join(', ')}`,
    };
  }
  if (computed.uncacheableReasons.length > 0) {
    return {
      hit: false,
      cacheable: false,
      key: computed.key,
      fileCount: computed.fileCount,
      reason: computed.uncacheableReasons.join('; '),
    };
  }
  const dir = resolveCacheDir(env, cacheDir);
  const entryPath = join(dir, scopeDirName(scope), `${computed.key}.json`);
  let text;
  try {
    text = readFileSync(entryPath, 'utf8');
  } catch {
    return { hit: false, cacheable: true, key: computed.key, fileCount: computed.fileCount, reason: 'cache miss' };
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    return { hit: false, cacheable: true, key: computed.key, fileCount: computed.fileCount, reason: 'corrupted receipt JSON' };
  }
  const check = validateReceipt(parsed, scope, computed.key);
  if (!check.ok) {
    return { hit: false, cacheable: true, key: computed.key, fileCount: computed.fileCount, reason: check.reason };
  }
  try {
    const now = new Date();
    utimesSync(entryPath, now, now);
  } catch {
    // Ignore read-only/sandbox utime failure on cache hit.
  }
  return { hit: true, cacheable: true, key: computed.key, fileCount: computed.fileCount, entryPath, receipt: check.receipt };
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
 * @typedef {{
 *   version: number,
 *   scope: string,
 *   key: string,
 *   status: 'passed',
 *   testCount: number,
 *   verdict: string,
 *   createdAt: string,
 * }} CacheReceipt
 */

/**
 * @typedef {{
 *   written: true,
 *   key: string,
 *   entryPath: string,
 *   receipt: CacheReceipt,
 * } | {
 *   written: false,
 *   key?: string,
 *   expectedKey?: string,
 *   reason: string,
 * }} PutCachedVerdictResult
 */

/**
 * Atomically writes a validated receipt file to disk.
 * @param {{
 *   dir: string,
 *   scope: string,
 *   receipt: CacheReceipt,
 * }} opts
 * @returns {PutCachedVerdictResult}
 */
function writeVerifiedReceipt({ dir, scope, receipt }) {
  const scopeDir = join(dir, scopeDirName(scope));
  const entryPath = join(scopeDir, `${receipt.key}.json`);
  const tmpPath = `${entryPath}.tmp.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2, 8)}`;
  try {
    mkdirSync(scopeDir, { recursive: true });
    writeFileSync(tmpPath, `${JSON.stringify(receipt, null, 2)}\n`, { encoding: 'utf8', mode: 0o644 });
    renameSync(tmpPath, entryPath);
    return { written: true, key: receipt.key, entryPath, receipt };
  } catch (err) {
    try {
      unlinkSync(tmpPath);
    } catch {
      // Ignore missing temp file.
    }
    if (isUnwritableFsError(err)) {
      return { written: false, key: receipt.key, reason: 'cache directory is not writable' };
    }
    throw err;
  }
}

/**
 * Atomically writes a verified passing verdict receipt to the cache.
 * When `expectedKey` is provided, recomputes the scope key and refuses to write if inputs changed
 * during the check run (prevents TOCTOU cache poisoning without failing a passing run).
 * @param {{
 *   root: string,
 *   scope: string,
 *   verdict: string,
 *   testCount: number,
 *   expectedKey?: string | null,
 *   cacheDir?: string,
 *   env?: NodeJS.ProcessEnv,
 *   toolchain?: Record<string, string>,
 *   maxEntries?: number,
 *   session?: CacheSession,
 *   skipPrune?: boolean,
 * }} options
 * @returns {PutCachedVerdictResult}
 */
export function putCachedVerdict({
  root,
  scope,
  verdict,
  testCount,
  expectedKey,
  cacheDir,
  env = process.env,
  toolchain,
  maxEntries = MAX_CACHE_ENTRIES,
  session,
  skipPrune = false,
}) {
  if (env.RAVINE_NO_CACHE === '1') {
    return { written: false, reason: 'bypassed by RAVINE_NO_CACHE=1' };
  }
  const computed = computeScopeKey({ root, scope, env, toolchain, session });
  if (expectedKey === null) {
    return { written: false, reason: 'uncacheable (null expectedKey)' };
  }
  if (computed.unavailableToolchain.length > 0) {
    return {
      written: false,
      key: computed.key,
      reason: `unavailable toolchain: ${computed.unavailableToolchain.join(', ')}`,
    };
  }
  if (computed.uncacheableReasons.length > 0) {
    return {
      written: false,
      key: computed.key,
      reason: computed.uncacheableReasons.join('; '),
    };
  }
  if (expectedKey !== undefined && computed.key !== expectedKey) {
    return {
      written: false,
      key: computed.key,
      expectedKey,
      reason: `inputs changed during check run (expected ${expectedKey.slice(0, 12) || 'none'}, got ${computed.key.slice(0, 12)}); refusing to cache`,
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
  const written = writeVerifiedReceipt({ dir, scope, receipt: check.receipt });
  if (written.written && !skipPrune) {
    pruneCacheDir(dir, maxEntries);
  }
  return written;
}

/**
 * Looks up multiple scopes in one memoized pass (computing git ls-files, toolchain probes, and
 * file content hashes once per file).
 * @param {{
 *   root: string,
 *   scopes: readonly string[],
 *   cacheDir?: string,
 *   env?: NodeJS.ProcessEnv,
 *   toolchain?: Record<string, string>,
 * }} options
 */
export function batchGetCachedVerdicts({ root, scopes, cacheDir, env = process.env, toolchain }) {
  const absRoot = resolve(root);
  const realRoot = realpathSync(absRoot);
  const session = createCacheSession(absRoot, realRoot, env);
  /** @type {Record<string, ReturnType<typeof getCachedVerdict>>} */
  const out = {};
  for (const scope of scopes) {
    out[scope] = getCachedVerdict({ root: absRoot, scope, cacheDir, env, toolchain, session });
  }
  return { scopes: out };
}

/**
 * Computes keys and checks cache receipts for every granular scope in an engine group
 * (`prod`, `tiny`, `tests`, `sims`, or `all`) inside ONE memoized pass.
 * @param {{
 *   root: string,
 *   group: 'prod' | 'tiny' | 'tests' | 'sims' | 'all',
 *   cacheDir?: string,
 *   env?: NodeJS.ProcessEnv,
 *   toolchain?: Record<string, string>,
 * }} options
 */
export function computeEnginePlan({ root, group, cacheDir, env = process.env, toolchain }) {
  if (group !== 'prod' && group !== 'tiny' && group !== 'tests' && group !== 'sims' && group !== 'all') {
    throw new Error(`unknown engine-plan group: ${String(group)}`);
  }
  const absRoot = resolve(root);
  const realRoot = realpathSync(absRoot);
  const session = createCacheSession(absRoot, realRoot, env);

  const buildGraph = parseEngineBuildZig(absRoot, realRoot, session);
  if (!buildGraph.ok) {
    return {
      group,
      graphOk: false,
      hits: [],
      misses: [],
      total: 0,
      uncacheable: true,
      reason: `failed to parse engine/build.zig: ${buildGraph.reason}`,
    };
  }

  /** @type {{ scope: string, kind: 'preflight' | 'test-prod' | 'test-tiny' | 'sim', name: string, step: string | null }[]} */
  const items = [];
  if (group === 'prod' || group === 'tests' || group === 'all') {
    items.push({ scope: 'engine-preflight', kind: 'preflight', name: 'preflight', step: null });
    for (const m of buildGraph.modules) {
      if (m.tested) {
        items.push({ scope: `engine-test-prod:${m.name}`, kind: 'test-prod', name: m.name, step: m.step });
      }
    }
  }
  if (group === 'tiny' || group === 'tests' || group === 'all') {
    for (const m of buildGraph.modules) {
      if (m.tested && m.tiny) {
        items.push({ scope: `engine-test-tiny:${m.name}`, kind: 'test-tiny', name: m.name, step: m.step });
      }
    }
  }
  if (group === 'sims' || group === 'all') {
    for (const simName of ENGINE_SIMULATOR_ORDER) {
      items.push({ scope: `engine-sim:${simName}`, kind: 'sim', name: simName, step: simName });
    }
  }

  /** @type {{ scope: string, kind: string, name: string, step: string | null, key: string, fileCount: number, verdict: string, testCount: number, entryPath: string }[]} */
  const hits = [];
  /** @type {{ scope: string, kind: string, name: string, step: string | null, key: string | null, fileCount?: number, cacheable: boolean, reason?: string }[]} */
  const misses = [];
  let uncacheable = false;

  for (const item of items) {
    const res = getCachedVerdict({ root: absRoot, scope: item.scope, cacheDir, env, toolchain, session });
    if (!res.cacheable) uncacheable = true;
    if (res.hit && res.receipt && res.key && res.entryPath) {
      hits.push({
        scope: item.scope,
        kind: item.kind,
        name: item.name,
        step: item.step,
        key: res.key,
        fileCount: res.fileCount ?? 0,
        verdict: res.receipt.verdict,
        testCount: res.receipt.testCount,
        entryPath: res.entryPath,
      });
    } else {
      misses.push({
        scope: item.scope,
        kind: item.kind,
        name: item.name,
        step: item.step,
        key: res.cacheable ? (res.key ?? null) : null,
        ...(res.fileCount !== undefined ? { fileCount: res.fileCount } : {}),
        cacheable: res.cacheable,
        ...(res.reason ? { reason: res.reason } : {}),
      });
    }
  }

  return {
    group,
    graphOk: true,
    hits,
    misses,
    total: items.length,
    uncacheable,
  };
}

/**
 * Verifies TOCTOU keys and writes a batch of passing verdict receipts atomically in ONE memoized
 * pass, pruning the cache directory once at the end.
 * @param {{
 *   root: string,
 *   entries: readonly { scope: string, verdict: string, testCount: number, expectedKey?: string | null }[],
 *   cacheDir?: string,
 *   env?: NodeJS.ProcessEnv,
 *   toolchain?: Record<string, string>,
 *   maxEntries?: number,
 * }} options
 */
export function batchPutCachedVerdicts({
  root,
  entries,
  cacheDir,
  env = process.env,
  toolchain,
  maxEntries = MAX_CACHE_ENTRIES,
}) {
  if (!Array.isArray(entries)) {
    throw new Error('batch-put entries must be a JSON array');
  }
  const absRoot = resolve(root);
  const realRoot = realpathSync(absRoot);
  const session = createCacheSession(absRoot, realRoot, env);

  // Pass 1: Validate shape, receipt invariants, and full semantic scope validity (via computeScopeKey)
  // for EVERY entry BEFORE writing ANY receipt file to disk, so a malformed batch never half-writes.
  /**
   * @type {(
   *   | { scope: string, action: 'skip', result: { written: false, key?: string, expectedKey?: string, reason: string } }
   *   | { scope: string, action: 'write', receipt: { version: number, scope: string, key: string, status: 'passed', testCount: number, verdict: string, createdAt: string } }
   * )[]}
   */
  const plan = [];
  for (let idx = 0; idx < entries.length; idx += 1) {
    const item = entries[idx];
    if (!item || typeof item !== 'object' || Array.isArray(item)) {
      throw new Error(`batch-put entry ${idx} must be a JSON object`);
    }
    if (typeof item.scope !== 'string' || !isKnownScopeSyntax(item.scope)) {
      throw new Error(`unknown cache scope: ${String(item.scope)}`);
    }
    if (typeof item.verdict !== 'string' || item.verdict.trim().length === 0) {
      throw new Error(`refusing to cache invalid receipt for ${item.scope}: missing or empty verdict`);
    }
    for (const pat of ZERO_TEST_PATTERNS) {
      if (pat.test(item.verdict)) {
        throw new Error(`refusing to cache invalid receipt for ${item.scope}: verdict reports zero tests: ${item.verdict}`);
      }
    }
    if (typeof item.testCount !== 'number' || !Number.isInteger(item.testCount) || item.testCount < 1) {
      throw new Error(`refusing to cache invalid receipt for ${item.scope}: invalid or zero testCount`);
    }
    if (item.expectedKey !== undefined && item.expectedKey !== null && typeof item.expectedKey !== 'string') {
      throw new Error(`batch-put entry ${idx} (${item.scope}) has non-string expectedKey`);
    }

    const computed = computeScopeKey({ root: absRoot, scope: item.scope, env, toolchain, session });

    if (env.RAVINE_NO_CACHE === '1') {
      plan.push({
        scope: item.scope,
        action: 'skip',
        result: { written: false, reason: 'bypassed by RAVINE_NO_CACHE=1' },
      });
      continue;
    }
    if (item.expectedKey === null) {
      plan.push({
        scope: item.scope,
        action: 'skip',
        result: { written: false, reason: 'uncacheable (null expectedKey)' },
      });
      continue;
    }
    if (computed.unavailableToolchain.length > 0) {
      plan.push({
        scope: item.scope,
        action: 'skip',
        result: {
          written: false,
          key: computed.key,
          reason: `unavailable toolchain: ${computed.unavailableToolchain.join(', ')}`,
        },
      });
      continue;
    }
    if (computed.uncacheableReasons.length > 0) {
      plan.push({
        scope: item.scope,
        action: 'skip',
        result: {
          written: false,
          key: computed.key,
          reason: computed.uncacheableReasons.join('; '),
        },
      });
      continue;
    }
    if (item.expectedKey !== undefined && computed.key !== item.expectedKey) {
      plan.push({
        scope: item.scope,
        action: 'skip',
        result: {
          written: false,
          key: computed.key,
          expectedKey: item.expectedKey,
          reason: `inputs changed during check run (expected ${item.expectedKey.slice(0, 12) || 'none'}, got ${computed.key.slice(0, 12)}); refusing to cache`,
        },
      });
      continue;
    }

    const candidate = {
      version: CACHE_SCHEMA_VERSION,
      scope: item.scope,
      key: computed.key,
      status: /** @type {const} */ ('passed'),
      testCount: item.testCount,
      verdict: item.verdict.trim(),
      createdAt: new Date().toISOString(),
    };
    const check = validateReceipt(candidate, item.scope, computed.key);
    if (!check.ok) {
      throw new Error(`refusing to cache invalid receipt for ${item.scope}: ${check.reason}`);
    }
    plan.push({ scope: item.scope, action: 'write', receipt: check.receipt });
  }

  // Pass 2: Perform atomic receipt writes now that every entry in the batch is validated.
  const dir = resolveCacheDir(env, cacheDir);
  /** @type {(PutCachedVerdictResult & { scope: string })[]} */
  const results = [];
  let written = 0;
  let skipped = 0;

  for (const step of plan) {
    if (step.action === 'skip') {
      results.push({ scope: step.scope, ...step.result });
      skipped += 1;
      continue;
    }
    const res = writeVerifiedReceipt({ dir, scope: step.scope, receipt: step.receipt });
    results.push({ scope: step.scope, ...res });
    if (res.written) written += 1;
    else skipped += 1;
  }

  if (written > 0) {
    pruneCacheDir(dir, maxEntries);
  }

  return { written, skipped, results };
}

/**
 * Self-check verifying key invalidation, granular Zig closure isolation, fail-closed non-literal
 * `@import`, TOCTOU refusal, fail-closed receipt validation, and RAVINE_NO_CACHE=1.
 * @param {NodeJS.ProcessEnv} [env]
 */
export function runSelfCheck(env = process.env) {
  const checkEnv = { ...env };
  delete checkEnv.RAVINE_NO_CACHE;
  delete checkEnv.WORKSHOP_PLAN;
  delete checkEnv.RAVINE_CHECK_CACHE_DIR;
  const base = mkdtempSync(join(resolveTmpDir(checkEnv), 'ravine-cache-selfcheck-'));
  const repo = join(base, 'repo');
  const cacheDir = join(base, 'cache');
  const git = resolveExec('git', checkEnv.PATH ?? '');
  if (!git) throw new Error('git executable not found');
  try {
    mkdirSync(join(repo, 'design'), { recursive: true });
    mkdirSync(join(repo, 'tools', 'ci'), { recursive: true });
    mkdirSync(join(repo, 'tools', 'design'), { recursive: true });
    mkdirSync(join(repo, 'engine', 'src', 'core'), { recursive: true });
    mkdirSync(join(repo, 'engine', 'sim'), { recursive: true });
    mkdirSync(join(repo, 'engine', 'test'), { recursive: true });
    mkdirSync(join(repo, 'engine', 'check'), { recursive: true });
    mkdirSync(join(repo, 'engine', 'include'), { recursive: true });
    mkdirSync(join(repo, 'extensions', 'anthropic'), { recursive: true });
    mkdirSync(join(repo, 'vm', 'image'), { recursive: true });
    writeFileSync(join(repo, '.gitignore'), 'ignored.txt\n');
    writeFileSync(join(repo, 'design', 'tokens.json'), '{"a":1}\n');
    writeFileSync(join(repo, 'tools', 'design', 'sync.mjs'), '// sync\n');
    writeFileSync(join(repo, 'extensions', 'anthropic', 'manifest.json'), '{}\n');
    writeFileSync(join(repo, 'vm', 'image', 'guest-setup.sh'), '#!/bin/sh\n');
    writeFileSync(join(repo, 'engine', 'include', 'ravine_client.h'), '// header\n');
    writeFileSync(join(repo, 'engine', 'build.zig.zon'), '.{ .version = "0.0.0" }\n');
    writeFileSync(
      join(repo, 'engine', 'build.zig'),
      [
        'const std = @import("std");',
        'const modules = [_]Mod{',
        '    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{}, .libc = false },',
        '    .{ .name = "matcher", .root = "src/matcher.zig", .imports = &.{}, .libc = false, .tested = false, .tiny = false },',
        '    .{ .name = "sim", .root = "sim/sim.zig", .imports = &.{"engine"}, .libc = false },',
        '    .{ .name = "matcher_sim", .root = "sim/matcher_sim.zig", .imports = &.{"matcher"}, .libc = false, .tested = false, .tiny = false },',
        '};',
        'const shipped_extensions = [_][]const u8{ "anthropic" };',
        'const shipped_files = [_]struct { ext: []const u8, file: []const u8, embed: []const u8 }{};',
        'const suite_imports = [_][]const u8{ "engine" };',
        'pub fn build(b: *std.Build) void {',
        '    _ = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("src"), b.path("sim"), b.path("test"), b.path("check") }, .check = true });',
        '}',
      ].join('\n') + '\n',
    );
    writeFileSync(join(repo, 'engine', 'src', 'engine.zig'), 'pub const core = @import("core/state.zig");\n');
    writeFileSync(join(repo, 'engine', 'src', 'core', 'state.zig'), 'pub const v: u8 = 1;\n');
    writeFileSync(join(repo, 'engine', 'src', 'matcher.zig'), 'pub const m: u8 = 1;\n');
    writeFileSync(join(repo, 'engine', 'sim', 'sim.zig'), 'const engine = @import("engine"); pub const x = engine.core.v;\n');
    writeFileSync(join(repo, 'engine', 'sim', 'matcher_sim.zig'), 'const matcher = @import("matcher"); pub const y = matcher.m;\n');
    for (const f of CI_INPUTS) writeFileSync(join(repo, f), '// ci\n');
    execFileSync(git, ['-C', repo, 'init', '-q'], { stdio: 'ignore' });
    execFileSync(git, ['-C', repo, 'add', '.'], { stdio: 'ignore' });

    const tc1 = { platform: 'Darwin arm64', node: 'v26.13.1' };
    const engTc = {
      platform: 'Darwin arm64',
      zigTarget: 'aarch64-macos.15.0',
      zig: '0.17.1',
      cc: 'clang 21',
      boundaryLibs: 'openssl=3.6',
    };
    const k1 = computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: tc1 }).key;

    // 1. 1-byte source mutation invalidates key.
    writeFileSync(join(repo, 'design', 'tokens.json'), '{"a":2}\n');
    const k2 = computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: tc1 }).key;
    if (k1 === k2) throw new Error('1-byte source mutation did not change key');

    // 2. Untracked non-ignored file invalidates key.
    writeFileSync(join(repo, 'design', 'extra.json'), '{"b":1}\n');
    const k3 = computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: tc1 }).key;
    if (k2 === k3) throw new Error('untracked file did not change key');

    // 3. Gitignored file leaves key unchanged.
    writeFileSync(join(repo, 'ignored.txt'), 'noise\n');
    const k3Ignored = computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: tc1 }).key;
    if (k3 !== k3Ignored) throw new Error('gitignored file changed key');

    // 4. Toolchain version change invalidates key.
    const k4 = computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: { platform: 'Darwin arm64', node: 'v26.14.0' } }).key;
    if (k3 === k4) throw new Error('toolchain change did not change key');

    // 5. TOCTOU refusal: mid-run edit after computing expectedKey refuses to write without throwing.
    const toctouRes = putCachedVerdict({
      root: repo,
      scope: 'design',
      verdict: 'design sync: ok; 4 tests, 4 passed',
      testCount: 4,
      expectedKey: k2,
      cacheDir,
      env: checkEnv,
      toolchain: tc1,
    });
    if (toctouRes.written) throw new Error('TOCTOU mismatch wrote a poisoned receipt');
    if (getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: checkEnv, toolchain: tc1 }).hit) {
      throw new Error('TOCTOU refused write still produced a cache hit');
    }

    // 6. put + get hit with matching expectedKey.
    const putRes = putCachedVerdict({
      root: repo,
      scope: 'design',
      verdict: 'design sync: ok (5 files up to date); node: 4 tests, 4 passed, 0 skipped or todo',
      testCount: 4,
      expectedKey: k3,
      cacheDir,
      env: checkEnv,
      toolchain: tc1,
    });
    if (!putRes.written || !putRes.entryPath) throw new Error('putCachedVerdict failed to write');
    const hit = getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: checkEnv, toolchain: tc1 });
    if (!hit.hit) throw new Error(`expected cache hit, got: ${hit.reason}`);

    // 7. RAVINE_NO_CACHE=1 bypasses cache.
    const bypass = getCachedVerdict({
      root: repo,
      scope: 'design',
      cacheDir,
      env: { ...checkEnv, RAVINE_NO_CACHE: '1' },
      toolchain: tc1,
    });
    if (bypass.hit) throw new Error('RAVINE_NO_CACHE=1 returned a cache hit');

    // 8. Corrupted receipt JSON, wrong status, missing verdict, and zero tests all fail closed.
    writeFileSync(putRes.entryPath, '{truncated');
    if (getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: checkEnv, toolchain: tc1 }).hit) {
      throw new Error('corrupted JSON receipt returned hit');
    }
    for (const bad of [
      { ...putRes.receipt, status: 'failed' },
      { ...putRes.receipt, verdict: '' },
      { ...putRes.receipt, testCount: 0 },
      { ...putRes.receipt, verdict: 'node: 0 tests, 0 passed' },
    ]) {
      writeFileSync(putRes.entryPath, JSON.stringify(bad));
      if (getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: checkEnv, toolchain: tc1 }).hit) {
        throw new Error(`invalid receipt returned hit: ${JSON.stringify(bad)}`);
      }
    }

    // 9. Granular Zig closure isolation + fail-closed on non-literal @import(var).
    const simBefore = computeScopeKey({ root: repo, scope: 'engine-sim:sim', env: checkEnv, toolchain: engTc }).key;
    const matcherBefore = computeScopeKey({ root: repo, scope: 'engine-sim:matcher-sim', env: checkEnv, toolchain: engTc }).key;
    writeFileSync(join(repo, 'engine', 'src', 'core', 'state.zig'), 'pub const v: u8 = 2;\n');
    if (computeScopeKey({ root: repo, scope: 'engine-sim:sim', env: checkEnv, toolchain: engTc }).key === simBefore) {
      throw new Error('core mutation did not invalidate engine-sim:sim');
    }
    if (computeScopeKey({ root: repo, scope: 'engine-sim:matcher-sim', env: checkEnv, toolchain: engTc }).key !== matcherBefore) {
      throw new Error('core mutation unexpectedly invalidated engine-sim:matcher-sim');
    }
    writeFileSync(join(repo, 'engine', 'src', 'core', 'state.zig'), 'const dyn = @import(target_var);\n');
    const dynGet = getCachedVerdict({ root: repo, scope: 'engine-sim:sim', cacheDir, env: checkEnv, toolchain: engTc });
    if (dynGet.cacheable || dynGet.hit) throw new Error('non-literal @import(var) did not fail closed');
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
      [
        'usage:',
        '  cache.mjs key <scope> [--root <dir>] [--json]',
        '  cache.mjs get <scope> [--root <dir>] [--cache-dir <dir>] [--print-key] [--json]',
        '  cache.mjs put <scope> --verdict <text> --count <n> [--expected-key <hex>] [--root <dir>] [--cache-dir <dir>] [--json]',
        '  cache.mjs batch-get <scope1> [<scope2> ...] [--root <dir>] [--cache-dir <dir>] [--json]',
        '  cache.mjs engine-plan <prod|tiny|tests|sims|all> [--root <dir>] [--cache-dir <dir>] [--json]',
        '  cache.mjs batch-put [--root <dir>] [--cache-dir <dir>] [--input <file>] [--json]',
        '  cache.mjs selfcheck',
      ].join('\n') + '\n',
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

  let root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
  /** @type {string | undefined} */
  let cacheDir;
  let jsonOut = false;

  if (cmd === 'batch-get') {
    /** @type {string[]} */
    const scopes = [];
    for (let i = 1; i < argv.length; i += 1) {
      const arg = argv[i];
      if (arg === '--root') root = resolve(argv[++i] ?? '');
      else if (arg === '--cache-dir') cacheDir = argv[++i];
      else if (arg === '--json') jsonOut = true;
      else if (arg.startsWith('-')) {
        process.stderr.write(`error: unknown option '${arg}'\n`);
        return 2;
      } else {
        scopes.push(arg);
      }
    }
    if (scopes.length === 0) {
      process.stderr.write('error: batch-get requires at least one <scope>\n');
      return 2;
    }
    for (const s of scopes) {
      if (!isKnownScopeSyntax(s)) {
        process.stderr.write(`error: unknown cache scope '${s}'\n`);
        return 2;
      }
    }
    try {
      const res = batchGetCachedVerdicts({ root, scopes, cacheDir });
      if (jsonOut) {
        process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      } else {
        for (const s of scopes) {
          const entry = res.scopes[s];
          const status = entry.hit ? 'hit' : 'miss';
          const keyCol = entry.cacheable && entry.key ? entry.key : '';
          const detail = entry.hit && entry.receipt ? entry.receipt.verdict : (entry.reason ?? 'cache miss');
          process.stdout.write(`${s}\t${status}\t${keyCol}\t${detail}\n`);
        }
      }
      return 0;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      process.stderr.write(`error: ${msg}\n`);
      return msg.startsWith('unknown cache scope:') ? 2 : 1;
    }
  }

  if (cmd === 'engine-plan') {
    /** @type {string | undefined} */
    let group;
    for (let i = 1; i < argv.length; i += 1) {
      const arg = argv[i];
      if (arg === '--root') root = resolve(argv[++i] ?? '');
      else if (arg === '--cache-dir') cacheDir = argv[++i];
      else if (arg === '--json') jsonOut = true;
      else if (arg.startsWith('-')) {
        process.stderr.write(`error: unknown option '${arg}'\n`);
        return 2;
      } else if (!group) {
        group = arg;
      } else {
        process.stderr.write(`error: unexpected argument '${arg}'\n`);
        return 2;
      }
    }
    if (group !== 'prod' && group !== 'tiny' && group !== 'tests' && group !== 'sims' && group !== 'all') {
      process.stderr.write(`error: engine-plan requires group <prod|tiny|tests|sims|all> (got '${String(group ?? '')}')\n`);
      return 2;
    }
    try {
      const res = computeEnginePlan({ root, group, cacheDir });
      if (jsonOut) {
        process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      } else {
        process.stdout.write(
          `engine-plan (${res.group}): ${res.hits.length} hit, ${res.misses.length} miss, ${res.total} total${res.uncacheable ? ' [uncacheable]' : ''}\n`,
        );
      }
      if (!res.graphOk || res.total === 0) {
        process.stderr.write(`error: ${res.reason ?? `engine-plan (${res.group}) produced 0 scopes`}\n`);
        return 1;
      }
      return 0;
    } catch (err) {
      process.stderr.write(`error: ${err instanceof Error ? err.message : String(err)}\n`);
      return 1;
    }
  }

  if (cmd === 'batch-put') {
    /** @type {string | undefined} */
    let inputFile;
    for (let i = 1; i < argv.length; i += 1) {
      const arg = argv[i];
      if (arg === '--root') root = resolve(argv[++i] ?? '');
      else if (arg === '--cache-dir') cacheDir = argv[++i];
      else if (arg === '--input') {
        if (i + 1 >= argv.length) {
          process.stderr.write('error: --input requires a file path\n');
          return 2;
        }
        inputFile = argv[++i];
      } else if (arg === '--json') jsonOut = true;
      else {
        process.stderr.write(`error: unknown option '${arg}'\n`);
        return 2;
      }
    }
    let rawText;
    try {
      rawText = inputFile ? readFileSync(inputFile, 'utf8') : readFileSync(0, 'utf8');
    } catch (err) {
      process.stderr.write(`error: failed to read batch-put input: ${err instanceof Error ? err.message : String(err)}\n`);
      return 2;
    }
    let parsed;
    try {
      parsed = JSON.parse(rawText);
    } catch (err) {
      process.stderr.write(`error: invalid JSON for batch-put: ${err instanceof Error ? err.message : String(err)}\n`);
      return 2;
    }
    if (!Array.isArray(parsed)) {
      process.stderr.write('error: batch-put input must be a JSON array\n');
      return 2;
    }
    try {
      const res = batchPutCachedVerdicts({ root, entries: parsed, cacheDir });
      if (jsonOut) {
        process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      } else {
        for (const r of res.results) {
          if (r.written) {
            process.stdout.write(`cached (${r.scope} ${r.key.slice(0, 12)}): stored\n`);
          } else if (r.reason) {
            process.stderr.write(`cache note (${r.scope}): ${r.reason}\n`);
          }
        }
      }
      return 0;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      process.stderr.write(`error: ${msg}\n`);
      return msg.startsWith('unknown cache scope:') ? 2 : 1;
    }
  }

  const scope = argv[1];
  if (!scope || scope.startsWith('-')) {
    process.stderr.write('error: missing <scope>\n');
    return 2;
  }
  if (!isKnownScopeSyntax(scope)) {
    process.stderr.write(`error: unknown cache scope '${scope}'\n`);
    return 2;
  }

  /** @type {string | undefined} */
  let verdict;
  /** @type {number | undefined} */
  let testCount;
  /** @type {string | undefined} */
  let expectedKey;
  let printKey = false;

  for (let i = 2; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--root') root = resolve(argv[++i] ?? '');
    else if (arg === '--cache-dir') cacheDir = argv[++i];
    else if (arg === '--verdict') verdict = argv[++i];
    else if (arg === '--expected-key') expectedKey = argv[++i] ?? '';
    else if (arg === '--print-key') printKey = true;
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
    try {
      const res = computeScopeKey({ root, scope });
      if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      else process.stdout.write(`${res.key}\n`);
      return 0;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      process.stderr.write(`error: ${msg}\n`);
      return msg.startsWith('unknown cache scope:') ? 2 : 1;
    }
  }

  if (cmd === 'get') {
    try {
      const res = getCachedVerdict({ root, scope, cacheDir });
      if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      if (!res.hit || !res.receipt) {
        if (printKey && !jsonOut && res.cacheable && res.key) {
          process.stdout.write(`${res.key}\n`);
        }
        return 1;
      }
      if (!jsonOut) {
        process.stdout.write(`cached (${scope} ${res.key.slice(0, 12)}): ${res.receipt.verdict}\n`);
      }
      return 0;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      process.stderr.write(`error: ${msg}\n`);
      return msg.startsWith('unknown cache scope:') ? 2 : 1;
    }
  }

  if (cmd === 'put') {
    if (verdict === undefined || testCount === undefined) {
      process.stderr.write('error: put requires --verdict <text> and --count <n>\n');
      return 2;
    }
    try {
      const res = putCachedVerdict({ root, scope, verdict, testCount, expectedKey, cacheDir });
      if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      else if (res.written) {
        process.stdout.write(`cached (${scope} ${res.key.slice(0, 12)}): stored\n`);
      } else if (res.reason) {
        process.stderr.write(`cache note (${scope}): ${res.reason}\n`);
      }
      return 0;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      process.stderr.write(`error: ${msg}\n`);
      return msg.startsWith('unknown cache scope:') ? 2 : 1;
    }
  }

  process.stderr.write(`error: unknown subcommand '${cmd}'\n`);
  return 2;
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  process.exit(cli(process.argv.slice(2)));
}
