#!/usr/bin/env node
// Content-addressed verdict cache for tools/ci/check.sh (`every-check-runs`, `check-must-catch-a-fault`).
//
// Subcommands:
//   cache.mjs key <scope> [--root <dir>] [--json]
//   cache.mjs get <scope> [--root <dir>] [--cache-dir <dir>] [--print-key] [--json]
//   cache.mjs put <scope> --verdict <text> --count <n> [--expected-key <hex>] [--root <dir>] [--cache-dir <dir>] [--json]
//   cache.mjs batch-get <scope1> [<scope2> ...] [--root <dir>] [--cache-dir <dir>] [--materialize-dir <dir>] [--engine-plan-out <file>] [--engine-plan-group <group>] [--json]
//   cache.mjs engine-plan <prod|tiny|tests|sims|all> [--root <dir>] [--cache-dir <dir>] [--json]
//   cache.mjs batch-put [--root <dir>] [--cache-dir <dir>] [--input <file>] [--json]
//   cache.mjs selfcheck

import { createHash } from 'node:crypto';
import { execFile, execFileSync } from 'node:child_process';
import {
  accessSync, constants, existsSync, lstatSync, mkdirSync, mkdtempSync, readdirSync,
  readFileSync, readlinkSync, realpathSync, renameSync, rmSync, statSync, unlinkSync,
  utimesSync, writeFileSync,
} from 'node:fs';
import os from 'node:os';
import { delimiter, dirname, isAbsolute, join, posix, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

export const CACHE_SCHEMA_VERSION = 1;
export const MAX_CACHE_ENTRIES = 2000;

const CI_INPUTS = Object.freeze(['tools/ci/check.sh', 'tools/ci/common.sh', 'tools/ci/cache.mjs']);
const APP_SWIFT_TESTS_LIB = 'tools/ci/lib/swift-tests.sh';
// `os` is the system's release: the tests reach the kernel, which an update changes under them.
const ENGINE_TOOLCHAIN = Object.freeze(['platform', 'os', 'zigTarget', 'zig', 'cc', 'boundaryLibs']);
const NODE_TOOLCHAIN = Object.freeze(['platform', 'node']);
// The boundary's tests read what gvproxy refuses from its patches.
const FULL_ENGINE_FALLBACK_PATHS = Object.freeze(['engine', 'extensions', 'vm/image/guest-setup.sh', 'vm/gvproxy/patches', ...CI_INPUTS]);
const WEBSITE_FULL_PATHS = Object.freeze(['website', 'plan', 'films', 'tools/plan', 'tools/workshop', ...CI_INPUTS]);

/** @type {Readonly<Record<string, { module: string, limitsProfile: 'prod' | 'tiny', optimize: 'safe' }>>} */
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
  'RAVINE_SIGN_IDENTITY', 'RAVINE_ENGINE_PROVISIONPROFILE', 'RAVINE_VERSION', 'RAVINE_BUILD_NUMBER',
  'RAVINE_REQUIRE_VM_RUNTIME', 'RAVINE_REQUIRE_LINUX_BUNDLE', 'RAVINE_LINUX_BUNDLE_DIR',
  'RAVINE_SWIFT_BIN_DIR', 'RAVINE_SKIP_HELPER_CODESIGN', 'RAVINE_SKIP_ENGINE_LIB', 'RAVINE_SKIP_SWIFT_BUILD',
]);

const APP_STAGED_DIRS = Object.freeze(['app/.vm-out', 'app/.linux-x86_64-out']);
const LYCHEE_CONFIG_FILES = Object.freeze(['lychee.toml', '.lycheeignore']);

/**
 * @typedef {{
 *   paths: readonly string[], excludePaths?: readonly string[],
 *   toolchain: (platform: string) => readonly string[],
 *   linksMode?: boolean, websiteMode?: boolean, appMode?: boolean, granularKind?: 'preflight',
 * }} ScopeSpec
 */

const ENGINE_STATIC_SCOPE = Object.freeze({ paths: FULL_ENGINE_FALLBACK_PATHS, toolchain: () => ENGINE_TOOLCHAIN });
const nodeToolchainFn = () => NODE_TOOLCHAIN;

/** @type {Record<string, ScopeSpec>} */
export const SCOPES = Object.freeze({
  engine: ENGINE_STATIC_SCOPE,
  'engine-tests': ENGINE_STATIC_SCOPE,
  'engine-sims': ENGINE_STATIC_SCOPE,
  'engine-preflight': { paths: CI_INPUTS, toolchain: () => ENGINE_TOOLCHAIN, granularKind: 'preflight' },
  app: {
    paths: [
      'app', 'design', 'tools/design', 'engine/entitlements', 'engine/include/ravine_client.h',
      'engine/src', 'engine/build.zig', 'engine/build.zig.zon', 'engine/test/e2e_engine.zig',
      'engine/test/support.zig', 'extensions', 'vm/image/guest-setup.sh', ...CI_INPUTS, APP_SWIFT_TESTS_LIB,
      // The bundle scripts' tests run vm/stage.sh on a copy of the VM runtime's sources.
      'vm/stage.sh', 'vm/kernel', 'vm/libkrun', 'vm/gvproxy',
    ],
    toolchain: (platform) =>
      platform.startsWith('Darwin ')
        ? ['platform', 'os', 'zigTarget', 'zig', 'cc', 'swift', 'xcodebuild', 'perl', 'python3', 'node', 'boundaryLibs']
        : ['platform', 'perl', 'python3'],
    appMode: true,
  },
  'website-tests': { paths: WEBSITE_FULL_PATHS, toolchain: nodeToolchainFn, websiteMode: true },
  'plan-tests': { paths: ['tools/plan', 'plan', ...CI_INPUTS], toolchain: nodeToolchainFn },
  'workshop-tests': { paths: ['tools/workshop', ...CI_INPUTS], toolchain: nodeToolchainFn },
  'vm-stage-tests': {
    paths: [
      'vm/stage.sh', 'vm/test-stage.sh', 'vm/kernel', 'vm/libkrun', 'vm/gvproxy',
      'app/Resources/THIRD_PARTY_NOTICES.txt', 'vm/release-sums.sha256', ...CI_INPUTS,
    ],
    toolchain: () => ['platform'],
  },
  'ci-checks-tests': {
    paths: ['tools/ci', 'plan', 'tools/plan', 'engine', 'extensions', 'vm/image/guest-setup.sh', '.github/workflows/ci.yml'],
    excludePaths: [APP_SWIFT_TESTS_LIB],
    toolchain: nodeToolchainFn,
  },
  'website-typecheck': {
    paths: ['website', 'tools/plan', 'tools/workshop', 'tools/design', 'tools/ci'],
    excludePaths: [APP_SWIFT_TESTS_LIB],
    toolchain: nodeToolchainFn,
  },
  'website-build': { paths: WEBSITE_FULL_PATHS, toolchain: nodeToolchainFn, websiteMode: true },
  design: { paths: ['design', 'tools/design', 'app/Sources/RavineAppUI/DesignSystem', ...CI_INPUTS], toolchain: nodeToolchainFn },
  links: { paths: CI_INPUTS, toolchain: () => ['platform', 'lychee'], linksMode: true },
});

const ZERO_TEST_PATTERNS = [
  /\b0\s+tests?\b/i, /\b0\s+pass(?:ed)?\b/i, /\b0\s+test steps?\b/i, /\bno\s+tests?\b/i, /\bwith\s+0\s+tests?\b/i,
];
const ZIG_IDENT_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;
const ENGINE_PLAN_GROUPS = new Set(['prod', 'tiny', 'tests', 'sims', 'all']);

/**
 * @typedef {{ kind: 'preflight', limitsProfile: 'prod', optimize: 'safe' }
 *   | { kind: 'test-prod' | 'test-tiny', moduleName: string, limitsProfile: 'prod' | 'tiny', optimize: 'auto' }
 *   | { kind: 'sim', simName: string, moduleName: string, limitsProfile: 'prod' | 'tiny', optimize: 'safe' }} GranularScopeDescriptor
 */

/** @param {string} scope @returns {GranularScopeDescriptor | null} */
export function parseGranularScope(scope) {
  if (scope === 'engine-preflight') return { kind: 'preflight', limitsProfile: 'prod', optimize: 'safe' };
  if (scope.startsWith('engine-test-prod:')) {
    const moduleName = scope.slice('engine-test-prod:'.length);
    return ZIG_IDENT_RE.test(moduleName) ? { kind: 'test-prod', moduleName, limitsProfile: 'prod', optimize: 'auto' } : null;
  }
  if (scope.startsWith('engine-test-tiny:')) {
    const moduleName = scope.slice('engine-test-tiny:'.length);
    return ZIG_IDENT_RE.test(moduleName) ? { kind: 'test-tiny', moduleName, limitsProfile: 'tiny', optimize: 'auto' } : null;
  }
  if (scope.startsWith('engine-sim:')) {
    const simName = scope.slice('engine-sim:'.length);
    const simDef = Object.prototype.hasOwnProperty.call(ENGINE_SIMULATORS, simName) ? ENGINE_SIMULATORS[simName] : undefined;
    return simDef ? { kind: 'sim', simName, moduleName: simDef.module, limitsProfile: simDef.limitsProfile, optimize: simDef.optimize } : null;
  }
  return null;
}

/** @param {string} scope @returns {boolean} */
const isKnownScopeSyntax = (scope) => Boolean(SCOPES[scope] || parseGranularScope(scope));

/** @param {string} scope @returns {(platform: string) => readonly string[]} */
function getScopeToolchainFn(scope) {
  const spec = SCOPES[scope];
  if (spec) return spec.toolchain;
  if (parseGranularScope(scope)) return () => ENGINE_TOOLCHAIN;
  throw new Error(`unknown cache scope: ${scope}`);
}

/** @param {string} scope @returns {string} */
function scopeDirName(scope) {
  if (!scope || scope.includes('/') || scope.includes('\\') || scope.includes('\0') || scope.includes('..')) {
    throw new Error(`invalid cache scope name: ${scope}`);
  }
  return scope.replaceAll(':', '__');
}

/**
 * @typedef {{ kind: 'missing' }
 *   | { kind: 'file', mode: '100755' | '100644', len: number, sha256: string, rel: string, suffix: string, fileLine: string }
 *   | { kind: 'symlink', ok: true, linkTarget: string, targetKind: 'file', mode: '100755' | '100644', len: number, sha256: string }
 *   | { kind: 'symlink', ok: true, linkTarget: string, targetKind: 'dangling' }
 *   | { kind: 'symlink', ok: true, linkTarget: string, targetKind: 'non-file', reason: string }
 *   | { kind: 'symlink', ok: false, linkTarget: string, reason: string }
 *   | { kind: 'gitlink', sha: string }
 *   | { kind: 'unexpected-dir' | 'unsupported', reason: string }} CachedFsEntry
 * @typedef {{ kind: 'import' | 'embedFile', target: string } | { kind: 'ambiguous', reason: string }} ZigDirective
 * @typedef {{
 *   name: string, root: string, imports: string[], libc: boolean, tested: boolean, tiny: boolean,
 *   testSafe: boolean, header: boolean, ravine_bin: boolean, native: boolean, step: string | null, about: string,
 * }} EngineModuleSpec
 * @typedef {{
 *   ok: true, modules: EngineModuleSpec[], modulesByName: Map<string, EngineModuleSpec>,
 *   suiteImports: string[], shippedExtensions: string[], shippedFiles: { ext: string, file: string, embed: string }[],
 *   anonymousImports: Map<string, string>, folderImports: Map<string, string>, fmtPaths: string[], fmtOk: boolean, fmtError?: string, boundaryCPaths: string[],
 * } | { ok: false, reason: string }} EngineBuildGraphResult
 * @typedef {{ ok: true, files: string[] } | { ok: false, reason: string }} ZigClosureResult
 * @typedef {{
 *   absRoot: string, realRoot: string, env: NodeJS.ProcessEnv,
 *   toolchainCache: Map<string, string | null>,
 *   allClosureFiles: string[] | null,
 *   trackedAll: string[] | null,
 *   untrackedAll: string[] | null,
 *   gitListCache: Map<string, string[]>,
 *   closureQueryCache: Map<string, string[]>,
 *   realDirCache: Map<string, string | null>,
 *   statCache: Map<string, import('node:fs').Stats | null>,
 *   entryCache: Map<string, CachedFsEntry>,
 *   zigDirectivesCache: Map<string, { ok: true, directives: ZigDirective[] } | { ok: false, reason: string }>,
 *   engineBuildGraph: EngineBuildGraphResult | null,
 *   moduleClosureCache: Map<string, ZigClosureResult>,
 *   planAtMemo: { chunks: string[], reasons: string[] } | null,
 * }} CacheSession
 */

/** @param {string} absRoot @param {string} realRoot @param {NodeJS.ProcessEnv} env @returns {CacheSession} */
function createCacheSession(absRoot, realRoot, env) {
  const realDirCache = new Map();
  realDirCache.set(absRoot, realRoot);
  realDirCache.set(realRoot, realRoot);
  return {
    absRoot, realRoot, env,
    toolchainCache: new Map(),
    allClosureFiles: null,
    trackedAll: null,
    untrackedAll: null,
    gitListCache: new Map(),
    closureQueryCache: new Map(),
    realDirCache,
    statCache: new Map(),
    entryCache: new Map(),
    zigDirectivesCache: new Map(),
    engineBuildGraph: null,
    moduleClosureCache: new Map(),
    planAtMemo: null,
  };
}

/** @param {NodeJS.ProcessEnv} [env] @returns {string} */
export function resolveTmpDir(env = process.env) {
  return env.ATELIER_TMP && env.ATELIER_TMP.trim() !== '' ? env.ATELIER_TMP : os.tmpdir();
}

/**
 * Resolves `bin` across `pathEnv`, skipping unreadable directories. On Darwin (when `!env.DEVELOPER_DIR`
 * and `PATH` resolves `/usr/bin/git`), prefers direct Xcode/CLT `git` to avoid `/usr/bin/git` xcrun shim overhead.
 * @param {string} bin @param {string} [pathEnv] @param {NodeJS.ProcessEnv} [env] @returns {string | null}
 */
export function resolveExec(bin, pathEnv = process.env.PATH ?? '', env = process.env) {
  if (!bin) return null;
  const canExec = (/** @type {string} */ p) => {
    try {
      accessSync(p, constants.X_OK);
      return true;
    } catch {
      return false;
    }
  };
  if (bin.includes('/')) return canExec(bin) ? bin : null;
  /** @type {string | null} */
  let found = null;
  for (const dir of pathEnv.split(delimiter)) {
    if (!dir) continue;
    const candidate = join(dir, bin);
    if (canExec(candidate)) {
      found = candidate;
      break;
    }
  }
  if (found === '/usr/bin/git' && bin === 'git' && process.platform === 'darwin' && !env.DEVELOPER_DIR) {
    for (const direct of ['/Applications/Xcode.app/Contents/Developer/usr/bin/git', '/Library/Developer/CommandLineTools/usr/bin/git']) {
      if (canExec(direct)) return direct;
    }
  }
  return found;
}

/** @param {string} bin @param {string[]} args @param {NodeJS.ProcessEnv} [env] @returns {string | null} */
function runTool(bin, args, env = process.env) {
  const exe = resolveExec(bin, env.PATH ?? '', env);
  if (!exe) return null;
  try {
    return execFileSync(exe, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 16 * 1024 * 1024, env }).trim();
  } catch {
    return null;
  }
}

/** @param {string} bin @param {string[]} args @param {NodeJS.ProcessEnv} env @returns {Promise<string | null>} */
function runToolAsync(bin, args, env) {
  const exe = resolveExec(bin, env.PATH ?? '', env);
  if (!exe) return Promise.resolve(null);
  return new Promise((resolvePromise) => {
    execFile(exe, args, { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024, env }, (err, stdout) => {
      resolvePromise(err ? null : stdout.trim());
    });
  });
}

/** @param {NodeJS.ProcessEnv} env @returns {string[] | null} */
function resolveDarwinHomebrewBoundaryParts(env) {
  const prefixes = [env.HOMEBREW_PREFIX, '/opt/homebrew', '/usr/local'].filter(
    /** @returns {p is string} */ (p) => typeof p === 'string' && p.length > 0,
  );
  /** @type {string[]} */
  const parts = [];
  for (const [label, rel] of [['openssl', 'opt/openssl@3.6'], ['zstd', 'opt/zstd'], ['brotli', 'opt/brotli']]) {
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
  return parts;
}

/**
 * The commands that identify the libraries the engine links against, and what each one's output
 * stands for. The first that answers wins.
 * @param {string} platform @param {NodeJS.ProcessEnv} env
 * @returns {{ command: [string, string[]], value: (output: string) => string }[]}
 */
function boundaryLibProbes(platform, env) {
  if (platform.startsWith('Darwin ')) {
    const parts = resolveDarwinHomebrewBoundaryParts(env);
    if (!parts) return [];
    return [{ command: ['xcrun', ['--sdk', 'macosx', '--show-sdk-version']], value: (sdk) => [...parts, `sdk=${sdk}`].join(';') }];
  }
  return [
    { command: ['dpkg-query', ['-W', '-f=${Package}=${Version};', 'libssl-dev', 'libzstd-dev', 'libbrotli-dev', 'zlib1g-dev']], value: (dpkg) => dpkg },
    { command: ['pkg-config', ['--modversion', 'openssl', 'libzstd', 'libbrotlidec', 'zlib']], value: (versions) => versions.replace(/\s+/g, ';') },
  ];
}

/** @param {string} platform @param {NodeJS.ProcessEnv} env @returns {string | null} */
function detectBoundaryLibs(platform, env) {
  for (const { command, value } of boundaryLibProbes(platform, env)) {
    const output = runTool(...command, env);
    if (output) return value(output);
  }
  return null;
}

/** @param {string} platform @param {NodeJS.ProcessEnv} env @returns {Promise<string | null>} */
async function detectBoundaryLibsAsync(platform, env) {
  for (const { command, value } of boundaryLibProbes(platform, env)) {
    const output = await runToolAsync(...command, env);
    if (output) return value(output);
  }
  return null;
}

/** @param {string} key @param {NodeJS.ProcessEnv} env @returns {[string, string[]] | null} */
function toolCommandFor(key, env) {
  if (key === 'zig') return [env.ZIG || 'zig', ['version']];
  if (key === 'cc') return [env.CC || 'cc', ['--version']];
  if (key === 'swift') return ['swift', ['--version']];
  if (key === 'xcodebuild') return ['xcodebuild', ['-version']];
  if (key === 'lychee') return [env.LYCHEE || 'lychee', ['--version']];
  if (key === 'perl') return ['perl', ['-e', 'print $]']];
  if (key === 'python3') return ['python3', ['--version']];
  return null;
}

/** @param {string} key @param {string} platform @param {string} defaultPlatform @returns {string | undefined} */
function syncBuiltinToolValue(key, platform, defaultPlatform) {
  if (key === 'platform') return defaultPlatform;
  if (key === 'zigTarget') {
    const arch = platform.split(' ')[1] || os.machine();
    return platform.startsWith('Darwin ') ? (arch === 'arm64' ? 'aarch64-macos.15.0' : `${arch}-macos.15.0`) : 'native';
  }
  if (key === 'node') return process.version;
  if (key === 'os') return os.release();
  return undefined;
}

/**
 * Warms `session.toolchainCache` asynchronously in parallel for all distinct keys required by `scopes`.
 * @param {CacheSession} session @param {readonly string[]} scopes
 */
async function warmToolchainAsync(session, scopes) {
  if (session.env.RAVINE_NO_CACHE === '1') return;
  const defaultPlatform = `${os.type()} ${os.machine()}`;
  /** @type {Set<string>} */
  const needed = new Set();
  for (const s of scopes) {
    for (const k of getScopeToolchainFn(s)(defaultPlatform)) needed.add(k);
  }
  await Promise.all(
    [...needed].map(async (key) => {
      const memoKey = `${defaultPlatform}\0${key}`;
      if (session.toolchainCache.has(memoKey)) return;
      const builtin = syncBuiltinToolValue(key, defaultPlatform, defaultPlatform);
      if (builtin !== undefined) {
        session.toolchainCache.set(memoKey, builtin);
        return;
      }
      if (key === 'boundaryLibs') {
        session.toolchainCache.set(memoKey, await detectBoundaryLibsAsync(defaultPlatform, session.env));
        return;
      }
      const cmd = toolCommandFor(key, session.env);
      session.toolchainCache.set(memoKey, cmd ? await runToolAsync(cmd[0], cmd[1], session.env) : null);
    }),
  );
}

/**
 * Detects toolchain metadata required by `scope`, optionally reusing a per-invocation `session`.
 * @param {string} scope @param {NodeJS.ProcessEnv} [env] @param {Record<string, string>} [overrides] @param {CacheSession} [session]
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
      const builtin = syncBuiltinToolValue(key, platform, defaultPlatform);
      if (builtin !== undefined) val = builtin;
      else if (key === 'boundaryLibs') val = detectBoundaryLibs(platform, env);
      else {
        const cmd = toolCommandFor(key, env);
        val = cmd ? runTool(cmd[0], cmd[1], env) : null;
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

/** @param {Buffer} raw @returns {string[]} */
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

/** @param {string} root @param {string[]} gitArgs @param {NodeJS.ProcessEnv} [env] @param {CacheSession} [session] @returns {string[]} */
function listGitNul(root, gitArgs, env = process.env, session) {
  const cacheKey = gitArgs.join('\0');
  if (session && session.gitListCache.has(cacheKey)) return session.gitListCache.get(cacheKey) ?? [];
  const git = resolveExec('git', env.PATH ?? '', env);
  if (!git) throw new Error('git executable not found on PATH');
  const raw = execFileSync(git, ['-C', root, ...gitArgs], {
    encoding: 'buffer', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 128 * 1024 * 1024, env,
  });
  const parsed = parseNulList(raw);
  if (session) session.gitListCache.set(cacheKey, parsed);
  return parsed;
}

/** @param {string} pathspec @returns {boolean} */
const hasGitPathspecMagic = (pathspec) => /[*?[\]:]/.test(pathspec);

/** @param {string} prefix @returns {string} */
const normPrefix = (prefix) => prefix.replace(/\/+$/, '');

/** @param {string} rel @param {string} norm @returns {boolean} */
const pathMatchesNormPrefix = (rel, norm) => norm === '' || norm === '.' || rel === norm || rel.startsWith(`${norm}/`);

/**
 * Populates `trackedAll`, `untrackedAll`, and `allClosureFiles` from 2 git spawns (`ls-files -z` + `ls-files -o`).
 * @param {string} root @param {NodeJS.ProcessEnv} env @param {CacheSession} [session]
 */
function ensureSplitGitFiles(root, env, session) {
  const trackedAll = session?.trackedAll ?? listGitNul(root, ['ls-files', '-z'], env, session);
  const untrackedAll = session?.untrackedAll ?? listGitNul(root, ['ls-files', '-o', '--exclude-standard', '-z'], env, session);
  if (session) {
    session.trackedAll = trackedAll;
    session.untrackedAll = untrackedAll;
    if (session.allClosureFiles === null) {
      session.allClosureFiles = [...new Set([...trackedAll, ...untrackedAll])].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    }
  }
  return { trackedAll, untrackedAll };
}

/**
 * Lists tracked and untracked non-ignored files under `pathspecs` via `git ls-files`.
 * @param {string} root @param {readonly string[]} pathspecs @param {NodeJS.ProcessEnv} [env]
 * @param {CacheSession} [session] @param {readonly string[]} [excludePaths] @returns {string[]}
 */
export function listClosureFiles(root, pathspecs, env = process.env, session, excludePaths) {
  const queryKey = session ? `${pathspecs.join('\0')}\x01${excludePaths ? excludePaths.join('\0') : ''}` : '';
  if (session && session.closureQueryCache.has(queryKey)) {
    return /** @type {string[]} */ (session.closureQueryCache.get(queryKey));
  }
  /** @type {string[]} */
  let files;
  if (session && pathspecs.every((p) => !hasGitPathspecMagic(p))) {
    if (session.allClosureFiles === null) {
      session.allClosureFiles = listGitNul(root, ['ls-files', '-co', '--exclude-standard', '-z'], env, session);
    }
    if (pathspecs.length === 0) {
      files = session.allClosureFiles;
    } else {
      const normalized = pathspecs.map(normPrefix);
      files = session.allClosureFiles.filter((rel) => normalized.some((n) => pathMatchesNormPrefix(rel, n)));
    }
  } else {
    const args = ['ls-files', '-co', '--exclude-standard', '-z'];
    if (pathspecs.length > 0) args.push('--', ...pathspecs);
    files = listGitNul(root, args, env, session);
  }
  if (excludePaths && excludePaths.length > 0) {
    const exNorm = excludePaths.map(normPrefix);
    files = files.filter((rel) => !exNorm.some((ex) => pathMatchesNormPrefix(rel, ex)));
  }
  if (session) session.closureQueryCache.set(queryKey, files);
  return files;
}

/** @param {string} root @param {string} rel @param {NodeJS.ProcessEnv} env @returns {{ sha: string } | null} */
function inspectCleanGitlink(root, rel, env) {
  const git = resolveExec('git', env.PATH ?? '', env);
  if (!git) return null;
  try {
    const stageRaw = execFileSync(git, ['-C', root, 'ls-files', '--stage', '-z', '--', rel], {
      encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], env,
    });
    const entry = stageRaw.split('\0').find((line) => line.length > 0);
    if (!entry) return null;
    const match = /^160000 ([0-9a-f]{40,64}) \d+\t(.+)$/.exec(entry);
    if (!match || match[2] !== rel) return null;
    const stagedSha = match[1];
    const subDir = join(root, rel);
    const headSha = execFileSync(git, ['-C', subDir, 'rev-parse', 'HEAD'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], env }).trim();
    if (headSha !== stagedSha) return null;
    const status = execFileSync(git, ['-C', subDir, 'status', '--porcelain'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], env }).trim();
    return status.length === 0 ? { sha: stagedSha } : null;
  } catch {
    return null;
  }
}

/** @param {string} realRoot @param {string} candidate @returns {boolean} */
function isWithinRoot(realRoot, candidate) {
  const normRoot = realRoot.length > 1 && realRoot.endsWith(sep) ? realRoot.slice(0, -1) : realRoot;
  return candidate === normRoot || candidate.startsWith(normRoot + sep);
}

/** @param {string} dir @param {CacheSession} [session] @returns {string | null} */
function resolveRealDir(dir, session) {
  if (session && session.realDirCache.has(dir)) return session.realDirCache.get(dir) ?? null;
  /** @type {string | null} */
  let resolved = null;
  try {
    resolved = realpathSync(dir);
  } catch {
    resolved = null;
  }
  if (session) session.realDirCache.set(dir, resolved);
  return resolved;
}

/** @param {string} absPath @param {CacheSession} [session] @returns {import('node:fs').Stats | null} */
function cachedLstat(absPath, session) {
  if (session && session.statCache.has(absPath)) return session.statCache.get(absPath) ?? null;
  /** @type {import('node:fs').Stats | null} */
  let st = null;
  try {
    st = lstatSync(absPath);
  } catch {
    st = null;
  }
  if (session) session.statCache.set(absPath, st);
  return st;
}

/**
 * @param {string} realRoot @param {string} absLink @param {CacheSession} [session]
 * @returns {{ ok: true, linkTarget: string, exists: boolean, realTarget: string | null, targetStat: import('node:fs').Stats | null } | { ok: false, linkTarget: string, reason: string }}
 */
function inspectSymlink(realRoot, absLink, session) {
  const linkTarget = readlinkSync(absLink, 'utf8');
  const parentReal = resolveRealDir(dirname(absLink), session);
  if (!parentReal) return { ok: false, linkTarget, reason: 'symlink parent cannot be resolved' };
  if (!isWithinRoot(realRoot, parentReal)) return { ok: false, linkTarget, reason: 'symlink parent escapes repository root' };
  const lexical = resolve(parentReal, linkTarget);
  if (!isWithinRoot(realRoot, lexical)) return { ok: false, linkTarget, reason: 'symlink escapes repository root' };
  try {
    const realTarget = realpathSync(absLink);
    if (!isWithinRoot(realRoot, realTarget)) return { ok: false, linkTarget, reason: 'symlink target escapes repository root' };
    const targetStat = statSync(realTarget);
    return { ok: true, linkTarget, exists: true, realTarget, targetStat };
  } catch (err) {
    const code = err && typeof err === 'object' && 'code' in err ? /** @type {{ code?: unknown }} */ (err).code : null;
    if (code === 'ELOOP') return { ok: false, linkTarget, reason: 'symlink loop' };
    if (code !== 'ENOENT') return { ok: false, linkTarget, reason: `unreadable symlink target (${String(code)})` };
    let probe = dirname(lexical);
    while (probe.length > 0) {
      const ancestorReal = resolveRealDir(probe, session);
      if (ancestorReal !== null) {
        if (!isWithinRoot(realRoot, ancestorReal)) return { ok: false, linkTarget, reason: 'dangling symlink escapes repository root' };
        return { ok: true, linkTarget, exists: false, realTarget: null, targetStat: null };
      }
      const next = dirname(probe);
      if (next === probe) break;
      probe = next;
    }
    return { ok: false, linkTarget, reason: 'dangling symlink ancestor could not be verified' };
  }
}

/** @param {Buffer} buf @returns {string} */
const sha256Buffer = (buf) => createHash('sha256').update(buf).digest('hex');

/** @param {string} rel @param {'100755' | '100644'} mode @param {Buffer} content @returns {Extract<CachedFsEntry, { kind: 'file' }>} */
function makeFileEntry(rel, mode, content) {
  const sha256 = sha256Buffer(content);
  const suffix = `\0mode:${mode}\0len:${content.length}\0sha256:${sha256}\0`;
  return { kind: 'file', mode, len: content.length, sha256, rel, suffix, fileLine: `file:${rel}${suffix}` };
}

/**
 * Inspects and hashes one filesystem entry once per `session` (reusing cached digest across scopes).
 * @param {{ absRoot: string, realRoot: string, rel: string, absPath: string, env: NodeJS.ProcessEnv, session?: CacheSession }} opts
 * @returns {CachedFsEntry}
 */
function inspectFsEntry({ absRoot, realRoot, rel, absPath, env, session }) {
  if (session && session.entryCache.has(absPath)) {
    return /** @type {CachedFsEntry} */ (session.entryCache.get(absPath));
  }
  /** @type {CachedFsEntry} */
  let result;
  const st = cachedLstat(absPath, session);
  if (!st) {
    result = { kind: 'missing' };
    if (session) session.entryCache.set(absPath, result);
    return result;
  }
  if (st.isSymbolicLink()) {
    const sym = inspectSymlink(realRoot, absPath, session);
    if (!sym.ok) {
      result = { kind: 'symlink', ok: false, linkTarget: sym.linkTarget, reason: `${sym.reason}: ${rel}` };
    } else if (sym.exists && sym.targetStat && sym.realTarget) {
      if (sym.targetStat.isFile()) {
        const mode = (sym.targetStat.mode & 0o100) !== 0 ? '100755' : '100644';
        const content = readFileSync(sym.realTarget);
        result = { kind: 'symlink', ok: true, linkTarget: sym.linkTarget, targetKind: 'file', mode, len: content.length, sha256: sha256Buffer(content) };
      } else {
        result = { kind: 'symlink', ok: true, linkTarget: sym.linkTarget, targetKind: 'non-file', reason: `symlink resolves to non-file: ${rel}` };
      }
    } else {
      result = { kind: 'symlink', ok: true, linkTarget: sym.linkTarget, targetKind: 'dangling' };
    }
  } else if (st.isFile()) {
    const parentReal = resolveRealDir(dirname(absPath), session);
    if (!parentReal) {
      result = { kind: 'unsupported', reason: `unresolvable file path in scope: ${rel}` };
    } else if (!isWithinRoot(realRoot, parentReal)) {
      result = { kind: 'unsupported', reason: `file path escapes repository root via symlinked parent: ${rel}` };
    } else {
      const mode = (st.mode & 0o100) !== 0 ? '100755' : '100644';
      result = makeFileEntry(rel, mode, readFileSync(absPath));
    }
  } else if (st.isDirectory()) {
    const gitlink = inspectCleanGitlink(absRoot, rel, env);
    result = gitlink ? { kind: 'gitlink', sha: gitlink.sha } : { kind: 'unexpected-dir', reason: `unexpected directory in scope: ${rel}` };
  } else {
    result = { kind: 'unsupported', reason: `unsupported file type in scope: ${rel}` };
  }
  if (session) session.entryCache.set(absPath, result);
  return result;
}

/**
 * Safely reads an in-repo regular file (or safe in-repo symlink to regular file) as UTF-8 while seeding `entryCache`.
 * @param {{ absRoot: string, realRoot: string, rel: string, label: string, session?: CacheSession }} opts
 * @returns {{ ok: true, text: string } | { ok: false, reason: string }}
 */
function readSafeRepoFile({ absRoot, realRoot, rel, label, session }) {
  const absPath = join(absRoot, rel);
  const st = cachedLstat(absPath, session);
  if (!st) return { ok: false, reason: `missing ${label}: ${rel}` };
  if (st.isSymbolicLink()) {
    const sym = inspectSymlink(realRoot, absPath, session);
    if (!sym.ok || !sym.exists || !sym.realTarget || !sym.targetStat?.isFile()) {
      return { ok: false, reason: `unsafe or unreadable ${label} symlink: ${rel}` };
    }
    const content = readFileSync(sym.realTarget);
    if (session && !session.entryCache.has(absPath)) {
      const mode = (sym.targetStat.mode & 0o100) !== 0 ? '100755' : '100644';
      session.entryCache.set(absPath, {
        kind: 'symlink', ok: true, linkTarget: sym.linkTarget, targetKind: 'file', mode, len: content.length, sha256: sha256Buffer(content),
      });
    }
    return { ok: true, text: content.toString('utf8') };
  }
  if (!st.isFile()) return { ok: false, reason: `${label} is not a regular file: ${rel}` };
  const parentReal = resolveRealDir(dirname(absPath), session);
  if (!parentReal) return { ok: false, reason: `unresolvable ${label} path: ${rel}` };
  if (!isWithinRoot(realRoot, parentReal)) {
    return { ok: false, reason: `${label} escapes repository root via symlinked parent: ${rel}` };
  }
  const content = readFileSync(absPath);
  if (session && !session.entryCache.has(absPath)) {
    const mode = (st.mode & 0o100) !== 0 ? '100755' : '100644';
    session.entryCache.set(absPath, makeFileEntry(rel, mode, content));
  }
  return { ok: true, text: content.toString('utf8') };
}

/**
 * @param {{
 *   hash: import('node:crypto').Hash, absRoot: string, realRoot: string, rel: string, absPath: string,
 *   tag: string, env: NodeJS.ProcessEnv, uncacheableReasons: string[], emitMissing?: boolean, session?: CacheSession,
 * }} opts
 * @returns {number}
 */
function hashEntry({ hash, absRoot, realRoot, rel, absPath, tag, env, uncacheableReasons, emitMissing = false, session }) {
  const entry = inspectFsEntry({ absRoot, realRoot, rel, absPath, env, session });
  if (entry.kind === 'missing') {
    if (emitMissing) hash.update(`${tag}-missing:${rel}\0`);
    return 0;
  }
  if (entry.kind === 'file') {
    hash.update(tag === 'file' && entry.rel === rel ? entry.fileLine : `${tag}:${rel}${entry.suffix}`);
    return 1;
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
  if (entry.kind === 'gitlink') {
    hash.update(`${tag}:${rel}\0mode:160000\0sha:${entry.sha}\0`);
    return 1;
  }
  uncacheableReasons.push(entry.reason);
  hash.update(`${tag}:${rel}\0${entry.kind === 'unexpected-dir' ? 'unexpected-dir' : 'unsupported-type'}\0`);
  return 1;
}

/**
 * @param {readonly string[]} files
 * @param {{ hash: import('node:crypto').Hash, absRoot: string, realRoot: string, tag: string, env: NodeJS.ProcessEnv, uncacheableReasons: string[], emitMissing?: boolean, session?: CacheSession }} ctx
 */
function hashRelFiles(files, ctx) {
  let count = 0;
  for (const rel of files) {
    count += hashEntry({ ...ctx, rel, absPath: join(ctx.absRoot, rel) });
  }
  return count;
}

// -----------------------------------------------------------------------------
// Static Zig lexer, `engine/build.zig` parser, and `@import` / `@embedFile` walker
// -----------------------------------------------------------------------------

/** @param {string} raw @returns {string | null} */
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
    if (esc === '\\' || esc === '"' || esc === "'") out += esc;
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

/** @param {number} code @returns {boolean} */
const isIdentCharCode = (code) =>
  (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || (code >= 48 && code <= 57) || code === 95;

/**
 * Scans a single-line quoted Zig literal (`"..."` or `'...'`) starting at `openIdx` (pointing at opening quote).
 * Returns index immediately after closing quote, or `-1` if unterminated before newline/EOF.
 * @param {string} src @param {number} openIdx @param {string} quote @returns {number}
 */
function scanQuotedLiteral(src, openIdx, quote) {
  const n = src.length;
  let i = openIdx + 1;
  while (i < n) {
    const ch = src[i];
    if (ch === '\\') {
      if (i + 1 >= n || src[i + 1] === '\n') return -1;
      i += 2;
      continue;
    }
    if (ch === quote) return i + 1;
    if (ch === '\n') return -1;
    i += 1;
  }
  return -1;
}

/** @param {string} src @returns {ZigDirective[]} */
export function scanZigDirectives(src) {
  /** @type {ZigDirective[]} */
  const directives = [];
  const n = src.length;
  let i = 0;

  const skipWsAndComments = () => {
    while (i < n) {
      const ch = src[i];
      if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r') i += 1;
      else if (ch === '/' && src[i + 1] === '/') {
        i += 2;
        while (i < n && src[i] !== '\n') i += 1;
      } else break;
    }
  };

  while (i < n) {
    const ch = src[i];
    if ((ch === '/' && src[i + 1] === '/') || (ch === '\\' && src[i + 1] === '\\')) {
      i += 2;
      while (i < n && src[i] !== '\n') i += 1;
      continue;
    }
    if (ch === '"' || ch === "'") {
      const end = scanQuotedLiteral(src, i, ch);
      if (end === -1) {
        directives.push({ kind: 'ambiguous', reason: ch === '"' ? 'unterminated string literal' : 'unterminated character literal' });
        return directives;
      }
      i = end;
      continue;
    }
    if (ch === '@' && src[i + 1] === '"') {
      const end = scanQuotedLiteral(src, i + 1, '"');
      if (end === -1) {
        directives.push({ kind: 'ambiguous', reason: 'unterminated quoted identifier' });
        return directives;
      }
      i = end;
      continue;
    }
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
      const strEnd = scanQuotedLiteral(src, i, '"');
      if (strEnd === -1) {
        directives.push({ kind: 'ambiguous', reason: `unterminated string literal in ${builtin}` });
        return directives;
      }
      const rawLiteral = src.slice(i, strEnd);
      i = strEnd;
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
      if (!decoded) {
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

/** @typedef {{ type: 'ident' | 'str' | 'builtin' | 'number' | 'char' | 'punct' | 'multiline', text: string, value?: string }} ZigToken */

/** @param {string} src @returns {{ ok: true, tokens: ZigToken[] } | { ok: false, reason: string }} */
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
    if (ch === '"' || ch === "'") {
      const end = scanQuotedLiteral(src, i, ch);
      if (end === -1) return { ok: false, reason: `unterminated ${ch === '"' ? 'string' : 'char'} literal in build.zig` };
      const raw = src.slice(i, end);
      i = end;
      if (ch === '"') {
        const val = parseZigStringLiteral(raw);
        if (val === null) return { ok: false, reason: `invalid string literal in build.zig: ${raw}` };
        tokens.push({ type: 'str', text: raw, value: val });
      } else {
        tokens.push({ type: 'char', text: raw });
      }
      continue;
    }
    if (ch === '@' && src[i + 1] === '"') {
      const end = scanQuotedLiteral(src, i + 1, '"');
      if (end === -1) return { ok: false, reason: 'unterminated quoted identifier in build.zig' };
      const val = parseZigStringLiteral(src.slice(i + 1, end));
      if (val === null) return { ok: false, reason: 'invalid quoted identifier in build.zig' };
      tokens.push({ type: 'ident', text: val });
      i = end;
      continue;
    }
    if (ch === '@') {
      const start = i;
      i += 1;
      while (i < n && isIdentCharCode(src.charCodeAt(i))) i += 1;
      tokens.push({ type: 'builtin', text: src.slice(start, i) });
      continue;
    }
    if (/[A-Za-z_]/.test(ch)) {
      const start = i;
      i += 1;
      while (i < n && isIdentCharCode(src.charCodeAt(i))) i += 1;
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

/** @param {string} baseRelDir @param {string} relTarget @returns {string | null} */
function normalizeRepoRelPath(baseRelDir, relTarget) {
  if (!relTarget || isAbsolute(relTarget) || relTarget.includes('\0') || relTarget.includes('\\')) return null;
  const joined = baseRelDir === '' || baseRelDir === '.' ? posix.normalize(relTarget) : posix.normalize(posix.join(baseRelDir, relTarget));
  return joined === '' || joined === '.' || joined === '..' || joined.startsWith('../') || joined.startsWith('/') ? null : joined;
}

const MOD_BOOL_DEFAULTS = Object.freeze({
  libc: true, tested: true, tiny: true, test_safe: false, header: false, ravine_bin: false, native: false,
});

/**
 * Splits `[start, end)` on top-level `sepText` (`','` or `'++'`).
 * @param {ZigToken[]} tokens @param {number} start @param {number} end @param {string} sepText @param {boolean} [keepEmpty]
 * @returns {[number, number][]}
 */
function splitTopLevelTokens(tokens, start, end, sepText, keepEmpty = false) {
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
      else if (t.text === sepText && brace === 0 && paren === 0 && bracket === 0) {
        if (keepEmpty || k > segStart) ranges.push([segStart, k]);
        segStart = k + 1;
      }
    }
  }
  if (keepEmpty || end > segStart) ranges.push([segStart, end]);
  return ranges;
}

/** @param {string} absRoot @param {string} realRoot @param {CacheSession} [session] @returns {EngineBuildGraphResult} */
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

  const buildRead = readSafeRepoFile({ absRoot, realRoot: canonicalRoot, rel: 'engine/build.zig', label: 'engine/build.zig', session });
  if (!buildRead.ok) return finish({ ok: false, reason: buildRead.reason });

  const lexed = tokenizeZig(buildRead.text);
  if (!lexed.ok) return finish({ ok: false, reason: lexed.reason });
  const tokens = lexed.tokens;
  const len = tokens.length;

  /** @param {number} openIdx @param {string} openCh @param {string} closeCh */
  const findMatching = (openIdx, openCh, closeCh) => {
    let depth = 0;
    for (let k = openIdx; k < len; k += 1) {
      if (tokens[k].type === 'punct') {
        if (tokens[k].text === openCh) depth += 1;
        else if (tokens[k].text === closeCh && --depth === 0) return k;
      }
    }
    return -1;
  };

  /** @param {number} openBrace @param {number} closeBrace @returns {{ ok: true, items: string[] } | { ok: false, reason: string }} */
  const parseStringArrayBody = (openBrace, closeBrace) => {
    /** @type {string[]} */
    const items = [];
    for (let p = openBrace + 1; p < closeBrace; p += 1) {
      const tok = tokens[p];
      if (tok.type !== 'str' || tok.value === undefined) {
        return { ok: false, reason: `expected string literal in string array, got '${tok.text}'` };
      }
      items.push(tok.value);
      if (p + 1 < closeBrace) {
        if (tokens[p + 1].type !== 'punct' || tokens[p + 1].text !== ',') {
          return { ok: false, reason: `expected ',' in string array, got '${tokens[p + 1].text}'` };
        }
        p += 1;
      }
    }
    return { ok: true, items };
  };

  /** @param {number} start @param {number} end @returns {boolean | null} */
  const parseBoolExpr = (start, end) => {
    let s = start;
    let e = end;
    while (s + 1 < e && tokens[s].text === '(' && tokens[e - 1].text === ')' && findMatching(s, '(', ')') === e - 1) {
      s += 1;
      e -= 1;
    }
    if (e - s !== 1 || tokens[s].type !== 'ident') return null;
    return tokens[s].text === 'true' ? true : tokens[s].text === 'false' ? false : null;
  };

  /** @param {number} idx @param {number} limit @returns {{ items: string[], nextIdx: number } | null} */
  const parseStringArrayLiteralAt = (idx, limit) => {
    let braceIdx = -1;
    if (idx + 2 < limit && tokens[idx].text === '&' && tokens[idx + 1].text === '.' && tokens[idx + 2].text === '{') braceIdx = idx + 2;
    else if (idx + 1 < limit && tokens[idx].text === '.' && tokens[idx + 1].text === '{') braceIdx = idx + 1;
    else if (
      idx + 7 < limit && tokens[idx].text === '[' && tokens[idx + 1].text === '_' && tokens[idx + 2].text === ']' &&
      tokens[idx + 3].text === '[' && tokens[idx + 4].text === ']' && tokens[idx + 5].text === 'const' &&
      tokens[idx + 6].text === 'u8' && tokens[idx + 7].text === '{'
    ) {
      braceIdx = idx + 7;
    }
    if (braceIdx === -1) return null;
    const close = findMatching(braceIdx, '{', '}');
    if (close === -1 || close >= limit) return null;
    const body = parseStringArrayBody(braceIdx, close);
    return body.ok ? { items: body.items, nextIdx: close + 1 } : null;
  };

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
    if (topBraceDepth !== 0 || tok.type !== 'ident' || tok.text !== 'const' || i + 2 >= len || tokens[i + 1].type !== 'ident') continue;
    const constName = tokens[i + 1].text;
    let eqIdx = i + 2;
    if (eqIdx < len && tokens[eqIdx].text === ':') {
      while (eqIdx < len && !(tokens[eqIdx].type === 'punct' && (tokens[eqIdx].text === '=' || tokens[eqIdx].text === ';'))) eqIdx += 1;
    }
    if (eqIdx >= len || tokens[eqIdx].text !== '=') continue;
    const rhsStart = eqIdx + 1;

    if (constName === 'modules') {
      if (
        rhsStart + 4 < len && tokens[rhsStart].text === '[' && tokens[rhsStart + 1].text === '_' &&
        tokens[rhsStart + 2].text === ']' && tokens[rhsStart + 3].text === 'Mod' && tokens[rhsStart + 4].text === '{'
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
      if (
        rhsStart + 4 < len && tokens[rhsStart].text === '[' && tokens[rhsStart + 1].text === '_' &&
        tokens[rhsStart + 2].text === ']' && tokens[rhsStart + 3].text === 'struct' && tokens[rhsStart + 4].text === '{'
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

  if (!modulesRange) return finish({ ok: false, reason: 'missing `const modules = [_]Mod{ ... }` in engine/build.zig' });
  if (!foundShippedExtensions) return finish({ ok: false, reason: 'missing `const shipped_extensions` in engine/build.zig' });
  if (!shippedFilesRange) return finish({ ok: false, reason: 'missing `const shipped_files` in engine/build.zig' });
  if (!foundSuiteImports) return finish({ ok: false, reason: 'missing `const suite_imports` in engine/build.zig' });

  const shippedExtensions = stringArrayConsts.get('shipped_extensions') ?? [];
  const suiteImports = stringArrayConsts.get('suite_imports') ?? [];

  /** @type {{ ext: string, file: string, embed: string }[]} */
  const shippedFiles = [];
  for (const [elStart, elEnd] of splitTopLevelTokens(tokens, shippedFilesRange.open + 1, shippedFilesRange.close, ',')) {
    if (elEnd - elStart < 3 || tokens[elStart].text !== '.' || tokens[elStart + 1].text !== '{' || findMatching(elStart + 1, '{', '}') !== elEnd - 1) {
      return finish({ ok: false, reason: 'malformed entry in shipped_files in engine/build.zig' });
    }
    /** @type {Record<string, string>} */
    const fields = {};
    for (const [fStart, fEnd] of splitTopLevelTokens(tokens, elStart + 2, elEnd - 1, ',')) {
      if (fEnd - fStart !== 4 || tokens[fStart].text !== '.' || tokens[fStart + 1].type !== 'ident' || tokens[fStart + 2].text !== '=' || tokens[fStart + 3].type !== 'str' || tokens[fStart + 3].value === undefined) {
        return finish({ ok: false, reason: 'malformed field in shipped_files in engine/build.zig' });
      }
      const k = tokens[fStart + 1].text;
      if (k !== 'ext' && k !== 'file' && k !== 'embed') return finish({ ok: false, reason: `unknown shipped_files field '${k}' in engine/build.zig` });
      fields[k] = /** @type {string} */ (tokens[fStart + 3].value);
    }
    if (!fields.ext || !fields.file || !fields.embed) return finish({ ok: false, reason: 'incomplete shipped_files entry in engine/build.zig' });
    shippedFiles.push({ ext: fields.ext, file: fields.file, embed: fields.embed });
  }

  /** @param {number} start @param {number} end @returns {{ ok: true, items: string[] } | { ok: false, reason: string }} */
  const parseImportsExpr = (start, end) => {
    let s = start;
    let e = end;
    if (s < e && tokens[s].text === '&') s += 1;
    while (s + 1 < e && tokens[s].text === '(' && tokens[e - 1].text === ')' && findMatching(s, '(', ')') === e - 1) {
      s += 1;
      e -= 1;
    }
    if (s >= e) return { ok: false, reason: 'empty imports expression in engine/build.zig' };
    /** @type {string[]} */
    const items = [];
    for (const [ps, pe] of splitTopLevelTokens(tokens, s, e, '++', true)) {
      if (ps >= pe) return { ok: false, reason: 'empty operand in imports concatenation in engine/build.zig' };
      if (pe - ps === 1 && tokens[ps].type === 'ident') {
        const resolved = stringArrayConsts.get(tokens[ps].text);
        if (!resolved) return { ok: false, reason: `unknown imports identifier '${tokens[ps].text}' in engine/build.zig` };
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

  /** @type {EngineModuleSpec[]} */
  const modules = [];
  /** @type {Map<string, EngineModuleSpec>} */
  const modulesByName = new Map();

  for (const [rowStart, rowEnd] of splitTopLevelTokens(tokens, modulesRange.open + 1, modulesRange.close, ',')) {
    if (rowEnd - rowStart < 3 || tokens[rowStart].text !== '.' || tokens[rowStart + 1].text !== '{' || findMatching(rowStart + 1, '{', '}') !== rowEnd - 1) {
      return finish({ ok: false, reason: 'malformed Mod row in engine/build.zig' });
    }
    /** @type {string | null} */
    let name = null;
    /** @type {string | null} */
    let root = null;
    /** @type {string[] | null} */
    let imports = null;
    /** @type {Record<string, boolean>} */
    const bools = { ...MOD_BOOL_DEFAULTS };
    /** @type {string | null} */
    let step = null;
    let about = '';

    for (const [fStart, fEnd] of splitTopLevelTokens(tokens, rowStart + 2, rowEnd - 1, ',')) {
      if (fEnd - fStart < 4 || tokens[fStart].text !== '.' || tokens[fStart + 1].type !== 'ident' || tokens[fStart + 2].text !== '=') {
        return finish({ ok: false, reason: 'malformed field in Mod row in engine/build.zig' });
      }
      const fieldName = tokens[fStart + 1].text;
      const vStart = fStart + 3;
      if (fieldName === 'name' || fieldName === 'root') {
        if (fEnd - vStart !== 1 || tokens[vStart].type !== 'str' || !tokens[vStart].value) {
          return finish({ ok: false, reason: `non-literal .${fieldName} in Mod row in engine/build.zig` });
        }
        if (fieldName === 'name') name = tokens[vStart].value;
        else root = tokens[vStart].value;
      } else if (fieldName === 'imports') {
        const parsedImp = parseImportsExpr(vStart, fEnd);
        if (!parsedImp.ok) return finish({ ok: false, reason: parsedImp.reason });
        imports = parsedImp.items;
      } else if (Object.prototype.hasOwnProperty.call(MOD_BOOL_DEFAULTS, fieldName)) {
        const bVal = parseBoolExpr(vStart, fEnd);
        if (bVal === null) return finish({ ok: false, reason: `non-literal boolean .${fieldName} in Mod row in engine/build.zig` });
        bools[fieldName] = bVal;
      } else if (fieldName === 'step') {
        if (fEnd - vStart === 1 && tokens[vStart].type === 'str' && tokens[vStart].value !== undefined) step = tokens[vStart].value;
        else if (fEnd - vStart === 1 && tokens[vStart].type === 'ident' && tokens[vStart].text === 'null') step = null;
        else return finish({ ok: false, reason: 'non-literal .step in Mod row in engine/build.zig' });
      } else if (fieldName === 'about') {
        if (fEnd - vStart !== 1 || tokens[vStart].type !== 'str' || tokens[vStart].value === undefined) {
          return finish({ ok: false, reason: 'non-literal .about in Mod row in engine/build.zig' });
        }
        about = tokens[vStart].value;
      } else {
        return finish({ ok: false, reason: `unexpected Mod field '.${fieldName}' in engine/build.zig` });
      }
    }

    if (!name || !root || imports === null) return finish({ ok: false, reason: 'Mod row missing .name, .root, or .imports in engine/build.zig' });
    if (!ZIG_IDENT_RE.test(name)) return finish({ ok: false, reason: `invalid module name '${name}' in engine/build.zig` });
    if (modulesByName.has(name)) return finish({ ok: false, reason: `duplicate module name '${name}' in engine/build.zig` });
    const normalizedRoot = normalizeRepoRelPath('engine', root);
    if (!normalizedRoot || !normalizedRoot.startsWith('engine/')) {
      return finish({ ok: false, reason: `invalid module root '${root}' for '${name}' in engine/build.zig` });
    }
    const spec = {
      name, root: normalizedRoot, imports,
      libc: bools.libc, tested: bools.tested, tiny: bools.tiny, testSafe: bools.test_safe,
      header: bools.header, ravine_bin: bools.ravine_bin, native: bools.native, step, about,
    };
    modules.push(spec);
    modulesByName.set(name, spec);
  }

  if (modules.length === 0) return finish({ ok: false, reason: 'engine/build.zig parsed 0 modules' });
  for (const mod of modules) {
    for (const imp of mod.imports) {
      if (!modulesByName.has(imp)) return finish({ ok: false, reason: `module '${mod.name}' imports unknown module '${imp}' in engine/build.zig` });
    }
  }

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

  // A file the build writes from every file of a folder, by the folder.
  /** @type {Map<string, string>} */
  const folderImports = new Map();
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

  /** @param {number} idx @param {number} limit @returns {{ rel: string, nextIdx: number } | null} */
  const parseBPathCall = (idx, limit) => {
    if (idx + 5 >= limit) return null;
    const strTok = tokens[idx + 4];
    if (
      tokens[idx].type === 'ident' && tokens[idx + 1].text === '.' && tokens[idx + 2].text === 'path' &&
      tokens[idx + 3].text === '(' && strTok.type === 'str' && strTok.value !== undefined && tokens[idx + 5].text === ')'
    ) {
      const normalized = normalizeRepoRelPath('engine', strTok.value);
      return normalized ? { rel: normalized, nextIdx: idx + 6 } : null;
    }
    return null;
  };

  /**
   * The folder whose files the function `name` of engine/build.zig writes a Zig file from: the
   * literal `folder` it hands to `b.dependOnDirectoryContents`, or null when it does not say so.
   * @param {string} name @returns {string | null}
   */
  const folderOfGenerator = (name) => {
    const at = tokens.findIndex((t, i) => t.type === 'ident' && t.text === 'fn' && tokens[i + 1]?.text === name && tokens[i + 2]?.text === '(');
    if (at === -1) return null;
    const open = tokens.findIndex((t, i) => i > at && t.text === '{');
    const close = open === -1 ? -1 : findMatching(open, '{', '}');
    if (close === -1) return null;
    const body = tokens.slice(open, close);
    const said = body.findIndex((t, i) => t.text === 'const' && body[i + 1]?.text === 'folder' && body[i + 2]?.text === '=' && body[i + 3]?.type === 'str' && body[i + 4]?.text === ';');
    const watched = ['dependOnDirectoryContents', '(', 'b', '.', 'path', '(', 'folder', ')', ')'];
    if (said === -1 || !body.some((_, i) => watched.every((text, k) => body[i + k]?.text === text))) return null;
    return normalizeRepoRelPath('engine', /** @type {string} */ (body[said + 3].value));
  };

  for (let i = 0; i < len; i += 1) {
    const isConstBind = tokens[i].type === 'ident' && tokens[i].text === 'const';
    const isFieldBind = tokens[i].type === 'punct' && tokens[i].text === '.';
    if (
      (isConstBind || isFieldBind) && i + 7 < len && tokens[i + 1].type === 'ident' &&
      tokens[i + 2].text === '=' && tokens[i + 3].type === 'ident' && tokens[i + 4].text === '.' &&
      tokens[i + 5].text === 'addCopyFile' && tokens[i + 6].text === '('
    ) {
      const parsedPath = parseBPathCall(i + 7, len);
      if (parsedPath) copyFileVars.set(tokens[i + 1].text, parsedPath.rel);
    }
  }

  for (let i = 0; i < len; i += 1) {
    if (tokens[i].type === 'ident' && tokens[i].text === 'addAnonymousImport' && i + 1 < len && tokens[i + 1].text === '(') {
      const closeCall = findMatching(i + 1, '(', ')');
      const nameTok = tokens[i + 2];
      if (nameTok && nameTok.type === 'str') {
        if (closeCall === -1 || !nameTok.value) {
          return finish({ ok: false, reason: 'malformed literal addAnonymousImport in engine/build.zig' });
        }
        const importName = nameTok.value;
        /** @type {string | undefined} */
        let resolvedTarget;
        /** @type {string | null} */
        let folder = null;
        for (let k = i + 3; k + 3 < closeCall; k += 1) {
          if (tokens[k].text === '.' && tokens[k + 1].text === 'root_source_file' && tokens[k + 2].text === '=') {
            const vIdx = k + 3;
            const isEnd = (/** @type {number} */ idx) => idx < closeCall && (tokens[idx].text === ',' || tokens[idx].text === '}');
            const parsedPath = parseBPathCall(vIdx, closeCall);
            if (parsedPath && isEnd(parsedPath.nextIdx)) {
              resolvedTarget = parsedPath.rel;
            } else if (vIdx + 3 <= closeCall && tokens[vIdx].type === 'ident' && tokens[vIdx + 1].text === '.' && tokens[vIdx + 2].type === 'ident' && isEnd(vIdx + 3)) {
              resolvedTarget = copyFileVars.get(tokens[vIdx + 2].text);
            } else if (vIdx + 1 <= closeCall && tokens[vIdx].type === 'ident' && isEnd(vIdx + 1)) {
              resolvedTarget = copyFileVars.get(tokens[vIdx].text);
            } else if (tokens[vIdx].type === 'ident' && tokens[vIdx + 1]?.text === '(' && tokens[vIdx + 2]?.text === 'b' && tokens[vIdx + 3]?.text === ')' && isEnd(vIdx + 4)) {
              folder = folderOfGenerator(tokens[vIdx].text);
            }
            break;
          }
        }
        if (folder !== null && !anonymousImports.has(importName) && (folderImports.get(importName) ?? folder) === folder) {
          folderImports.set(importName, folder);
          continue;
        }
        if (!resolvedTarget || folderImports.has(importName)) {
          return finish({ ok: false, reason: `unresolved literal addAnonymousImport("${importName}") in engine/build.zig` });
        }
        const prev = anonymousImports.get(importName);
        if (prev !== undefined && prev !== resolvedTarget) {
          return finish({ ok: false, reason: `conflicting addAnonymousImport("${importName}") targets in engine/build.zig` });
        }
        anonymousImports.set(importName, resolvedTarget);
      }
      continue;
    }

    if (tokens[i].type === 'ident' && tokens[i].text === 'addFmt' && i + 1 < len && tokens[i + 1].text === '(') {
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
          tokens[k].text === '.' && tokens[k + 1].text === 'paths' && tokens[k + 2].text === '=' &&
          tokens[k + 3].text === '&' && tokens[k + 4].text === '.' && tokens[k + 5].text === '{'
        ) {
          foundPaths = true;
          const closeBrace = findMatching(k + 5, '{', '}');
          if (closeBrace === -1 || closeBrace >= closeCall) {
            parseFailed = true;
            fmtError = 'unclosed .paths in b.addFmt in engine/build.zig';
            break;
          }
          for (const [pStart, pEnd] of splitTopLevelTokens(tokens, k + 6, closeBrace, ',')) {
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
      if (foundPaths && !parseFailed && fmtPaths.length > 0 && !fmtHadError) fmtOk = true;
      else {
        fmtOk = false;
        fmtHadError = true;
        if (!fmtError) fmtError = 'missing or empty .paths in b.addFmt in engine/build.zig';
      }
      continue;
    }

    if (tokens[i].type === 'ident' && tokens[i].text === 'fn' && i + 1 < len && tokens[i + 1].text === 'linkBoundary') {
      let openBody = i + 2;
      while (openBody < len && tokens[openBody].text !== '{') openBody += 1;
      const closeBody = openBody < len ? findMatching(openBody, '{', '}') : -1;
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

  return finish({
    ok: true,
    modules,
    modulesByName,
    suiteImports,
    shippedExtensions,
    shippedFiles,
    anonymousImports,
    folderImports,
    fmtPaths: [...new Set(fmtPaths)].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)),
    fmtOk,
    ...(fmtError ? { fmtError } : {}),
    boundaryCPaths: [...boundaryCPaths].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)),
  });
}

/**
 * @param {{ absRoot: string, realRoot: string, rel: string, env: NodeJS.ProcessEnv, session?: CacheSession }} opts
 * @returns {{ ok: true, directives: ZigDirective[] } | { ok: false, reason: string }}
 */
function readAndScanZigFile({ absRoot, realRoot, rel, session }) {
  if (session && session.zigDirectivesCache.has(rel)) {
    return /** @type {{ ok: true, directives: ZigDirective[] } | { ok: false, reason: string }} */ (
      session.zigDirectivesCache.get(rel)
    );
  }
  const readRes = readSafeRepoFile({ absRoot, realRoot, rel, label: 'Zig source file', session });
  /** @type {{ ok: true, directives: ZigDirective[] } | { ok: false, reason: string }} */
  const res = readRes.ok ? { ok: true, directives: scanZigDirectives(readRes.text) } : { ok: false, reason: readRes.reason };
  if (session) session.zigDirectivesCache.set(rel, res);
  return res;
}

/**
 * Verifies an embedded/header file exists inside `realRoot` via `inspectFsEntry` (reusing `entryCache`).
 * @param {string} absRoot @param {string} realRoot @param {string} rel @param {NodeJS.ProcessEnv} env @param {CacheSession} [session]
 * @returns {{ ok: true } | { ok: false, reason: string }}
 */
function verifyRepoFileExists(absRoot, realRoot, rel, env, session) {
  if (!isWithinRoot(realRoot, resolve(realRoot, rel))) {
    return { ok: false, reason: `referenced file escapes repository root: ${rel}` };
  }
  const entry = inspectFsEntry({ absRoot, realRoot, rel, absPath: join(absRoot, rel), env, session });
  if (entry.kind === 'file' || (entry.kind === 'symlink' && entry.ok && entry.targetKind === 'file')) {
    return { ok: true };
  }
  if (entry.kind === 'missing') return { ok: false, reason: `referenced file missing on disk: ${rel}` };
  if (entry.kind === 'symlink') return { ok: false, reason: `unsafe or broken symlink target: ${rel}` };
  if (entry.kind === 'unsupported') return { ok: false, reason: entry.reason };
  return { ok: false, reason: `referenced path is not a regular file: ${rel}` };
}

/**
 * Walks the transitive static `@import` / `@embedFile` closure for `moduleName`, composing bottom-up
 * from `session.moduleClosureCache` for DAG dependencies while remaining cycle-safe.
 * @param {{
 *   absRoot: string, realRoot: string, buildGraph: Extract<EngineBuildGraphResult, { ok: true }>,
 *   moduleName: string, env: NodeJS.ProcessEnv, session?: CacheSession,
 * }} opts
 * @param {Set<string>} [resolving]
 * @returns {ZigClosureResult}
 */
export function resolveZigModuleClosure({ absRoot, realRoot, buildGraph, moduleName, env, session }, resolving = new Set()) {
  if (session && session.moduleClosureCache.has(moduleName)) {
    return /** @type {ZigClosureResult} */ (session.moduleClosureCache.get(moduleName));
  }
  let hitCycle = false;
  /** @param {ZigClosureResult} res */
  const store = (res) => {
    if (session && !hitCycle) session.moduleClosureCache.set(moduleName, res);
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

  resolving.add(moduleName);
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

  /** @param {string} rel */
  const addVerifiedFile = (rel) => {
    const check = verifyRepoFileExists(absRoot, canonicalRoot, rel, env, session);
    if (!check.ok) {
      failReason = check.reason;
      return false;
    }
    files.add(rel);
    return true;
  };

  /** @param {string} mName */
  const includeImportedModule = (mName) => {
    if (failReason || visitedModules.has(mName)) return;
    if (session && session.moduleClosureCache.has(mName)) {
      const cached = /** @type {ZigClosureResult} */ (session.moduleClosureCache.get(mName));
      if (!cached.ok) {
        failReason = cached.reason;
        return;
      }
      visitedModules.add(mName);
      for (const f of cached.files) files.add(f);
      return;
    }
    if (!resolving.has(mName)) {
      const sub = resolveZigModuleClosure({ absRoot, realRoot: canonicalRoot, buildGraph, moduleName: mName, env, session }, resolving);
      if (!sub.ok) {
        failReason = sub.reason;
        return;
      }
      visitedModules.add(mName);
      for (const f of sub.files) files.add(f);
      return;
    }
    hitCycle = true;
    visitModuleInline(mName);
  };

  /** @param {string} mName */
  const visitModuleInline = (mName) => {
    if (failReason || visitedModules.has(mName)) return;
    const mod = buildGraph.modulesByName.get(mName);
    if (!mod) {
      failReason = `unknown module '${mName}' referenced during closure walk`;
      return;
    }
    visitedModules.add(mName);
    if (mod.header && !addVerifiedFile('engine/include/ravine_client.h')) return;
    if (mod.ravine_bin) {
      if (!buildGraph.modulesByName.has('command')) {
        failReason = `module '${mName}' requires ravine_bin but module 'command' is missing from engine/build.zig`;
        return;
      }
      includeImportedModule('command');
      if (failReason) return;
    }
    if (mod.native) hasNative = true;
    if (mod.name === 'source_check') hasPaths = true;
    visitFile(mod.root, { name: mod.name, imports: mod.imports });
  };

  /** @param {string} rel @param {{ name: string, imports: string[] }} modCtx */
  const visitFile = (rel, modCtx) => {
    if (failReason) return;
    const key = `${modCtx.name}\0${rel}`;
    if (visitedFileCtx.has(key)) return;
    visitedFileCtx.add(key);

    if (!isWithinRoot(canonicalRoot, resolve(canonicalRoot, rel))) {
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
      if (arg === 'std' || arg === 'builtin' || arg === 'root' || arg === 'build_options' || arg === 'build_info') continue;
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
        includeImportedModule('command');
        continue;
      }
      if (arg === 'gvguard' || arg === 'runner_guard') {
        visitFile('engine/src/helper/daemon/gvguard_main.zig', { name: '__gvguard_main', imports: ['helper_guard'] });
        continue;
      }
      if (arg === 'helper_guard') {
        if (!modCtx.imports.includes('helper_guard')) {
          failReason = `undeclared @import("helper_guard") in ${rel}`;
          return;
        }
        visitFile('engine/src/helper/daemon/gvproxy.zig', { name: '__helper_guard', imports: ['io'] });
        continue;
      }
      const folder = buildGraph.folderImports.get(arg);
      if (folder) {
        const held = listClosureFiles(absRoot, [folder], env, session);
        if (held.length === 0) {
          failReason = `@import("${arg}") in ${rel} is written from ${folder}, which holds no file`;
          return;
        }
        for (const f of held) files.add(f);
        continue;
      }
      const anonMapped = buildGraph.anonymousImports.get(arg);
      if (anonMapped) {
        if (anonMapped.endsWith('.zig')) visitFile(anonMapped, { name: `__anon:${arg}`, imports: [] });
        else addVerifiedFile(anonMapped);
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
        includeImportedModule(arg);
        continue;
      }
      failReason = `unresolved @import("${arg}") in ${rel} (module ${modCtx.name})`;
      return;
    }
  };

  visitModuleInline(moduleName);
  resolving.delete(moduleName);
  if (failReason) return store({ ok: false, reason: failReason });
  if (!addVerifiedFile('engine/build.zig.zon')) return store({ ok: false, reason: failReason ?? 'missing engine/build.zig.zon' });

  if (hasNative) {
    for (const f of listClosureFiles(absRoot, buildGraph.boundaryCPaths, env, session)) files.add(f);
  }
  if (hasPaths) {
    for (const f of listClosureFiles(absRoot, ['engine/src', 'engine/test', 'engine/sim', 'engine/check'], env, session)) files.add(f);
  }
  return store({ ok: true, files: [...files].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)) });
}

// -----------------------------------------------------------------------------
// Website / App auxiliary hashers
// -----------------------------------------------------------------------------

/** @param {unknown} value @param {Set<string>} out */
function collectAtStrings(value, out) {
  if (!value || typeof value !== 'object') return;
  if (Array.isArray(value)) {
    for (const item of value) collectAtStrings(item, out);
    return;
  }
  for (const [k, v] of Object.entries(/** @type {Record<string, unknown>} */ (value))) {
    if (k === 'at') {
      const items = typeof v === 'string' ? [v] : Array.isArray(v) ? v : [];
      for (const item of items) {
        if (typeof item === 'string' && item.length > 0) {
          const sepIdx = item.indexOf('::');
          out.add(sepIdx === -1 ? item : item.slice(0, sepIdx));
        }
      }
    } else {
      collectAtStrings(v, out);
    }
  }
}

/**
 * Classifies one path for scopes that hash only that it exists, without reading it. Reuses the session's full
 * inspection when there is one. A directory not inspected yet is `dir`, so that only a caller that must tell a
 * gitlink apart pays for the git call.
 * @param {string} realRoot @param {string} absPath @param {string} rel @param {CacheSession} [session]
 * @returns {CachedFsEntry | { kind: 'dir' }
 *   | { kind: 'symlink', ok: true, linkTarget: string, targetKind: 'present' | 'dangling' } | { kind: 'file' }}
 */
function classifyPath(realRoot, absPath, rel, session) {
  const inspected = session?.entryCache.get(absPath);
  if (inspected) return inspected;
  const st = cachedLstat(absPath, session);
  if (!st) return { kind: 'missing' };
  if (st.isSymbolicLink()) {
    const sym = inspectSymlink(realRoot, absPath, session);
    if (!sym.ok) return { kind: 'symlink', ok: false, linkTarget: sym.linkTarget, reason: `${sym.reason}: ${rel}` };
    return { kind: 'symlink', ok: true, linkTarget: sym.linkTarget, targetKind: sym.exists ? 'present' : 'dangling' };
  }
  const parentReal = resolveRealDir(dirname(absPath), session);
  if (!parentReal) return { kind: 'unsupported', reason: `unresolvable file path in scope: ${rel}` };
  if (!isWithinRoot(realRoot, parentReal)) {
    return { kind: 'unsupported', reason: `file path escapes repository root via symlinked parent: ${rel}` };
  }
  return st.isDirectory() ? { kind: 'dir' } : { kind: 'file' };
}

/**
 * @param {{ hash: import('node:crypto').Hash, absRoot: string, realRoot: string, env: NodeJS.ProcessEnv, uncacheableReasons: string[], session?: CacheSession }} opts
 */
function hashPlanAtExistence({ hash, absRoot, realRoot, env, uncacheableReasons, session }) {
  if (session && session.planAtMemo) {
    for (const c of session.planAtMemo.chunks) hash.update(c);
    uncacheableReasons.push(...session.planAtMemo.reasons);
    return;
  }
  /** @type {string[]} */
  const chunks = [];
  /** @type {string[]} */
  const reasons = [];
  const planFiles = listClosureFiles(absRoot, ['plan'], env, session).filter((rel) => rel.endsWith('.json'));
  /** @type {Set<string>} */
  const atPaths = new Set();

  for (const rel of planFiles) {
    const abs = join(absRoot, rel);
    const st = cachedLstat(abs, session);
    if (!st || !st.isFile()) continue;
    try {
      collectAtStrings(JSON.parse(readFileSync(abs, 'utf8')), atPaths);
    } catch {
      chunks.push(`plan-at-parse-error:${rel}\0`);
    }
  }

  for (const relPath of [...atPaths].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0))) {
    if (!relPath || isAbsolute(relPath)) {
      chunks.push(`plan-at:${relPath}\0invalid\0`);
      continue;
    }
    if (!isWithinRoot(realRoot, resolve(realRoot, relPath))) {
      chunks.push(`plan-at:${relPath}\0outside\0`);
      continue;
    }
    const entry = classifyPath(realRoot, join(absRoot, relPath), relPath, session);
    if (entry.kind === 'missing') {
      chunks.push(`plan-at:${relPath}\0exists:0\0`);
    } else if (entry.kind === 'symlink') {
      if (!entry.ok) {
        reasons.push(entry.reason);
        chunks.push(`plan-at:${relPath}\0unsafe-symlink\0`);
      } else {
        chunks.push(`plan-at:${relPath}\0symlink:${entry.targetKind !== 'dangling' ? '1' : '0'}\0target:${entry.linkTarget}\0`);
      }
    } else if (entry.kind === 'unsupported') {
      const unsafe = entry.reason.includes('escapes repository root');
      reasons.push((unsafe ? 'plan-at path escapes repository root via symlinked parent: ' : 'unresolvable plan-at path: ') + relPath);
      chunks.push(`plan-at:${relPath}\0${unsafe ? 'unsafe-path' : 'unresolvable'}\0`);
    } else {
      chunks.push(`plan-at:${relPath}\0exists:1\0`);
    }
  }

  if (session) session.planAtMemo = { chunks, reasons };
  for (const c of chunks) hash.update(c);
  uncacheableReasons.push(...reasons);
}

/**
 * @param {{ hash: import('node:crypto').Hash, absRoot: string, realRoot: string, env: NodeJS.ProcessEnv, uncacheableReasons: string[], session?: CacheSession }} opts
 */
function hashWebsiteEnvFiles({ hash, absRoot, realRoot, env, uncacheableReasons, session }) {
  const websiteDir = join(absRoot, 'website');
  let names;
  try {
    names = readdirSync(websiteDir);
  } catch {
    return 0;
  }
  const envRels = names.filter((n) => n.startsWith('.env')).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)).map((n) => `website/${n}`);
  return hashRelFiles(envRels, { hash, absRoot, realRoot, tag: 'website-env', env, uncacheableReasons, session });
}

/**
 * @param {{ hash: import('node:crypto').Hash, absRoot: string, realRoot: string, relDir: string, env: NodeJS.ProcessEnv, uncacheableReasons: string[], session?: CacheSession }} opts
 */
function hashStagedDir({ hash, absRoot, realRoot, relDir, env, uncacheableReasons, session }) {
  const absDir = join(absRoot, relDir);
  const st = cachedLstat(absDir, session);
  if (!st) {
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
    return hashEntry({ hash, absRoot, realRoot, rel: relDir, absPath: absDir, tag: 'staged-file', env, uncacheableReasons, session });
  }
  const topReal = resolveRealDir(absDir, session);
  if (!topReal || !isWithinRoot(realRoot, topReal)) {
    uncacheableReasons.push(`staged directory escapes repository root: ${relDir}`);
    hash.update(`staged-dir:${relDir}:unsafe\0`);
    return 0;
  }
  hash.update(`staged-dir:${relDir}:present\0`);
  let count = 0;
  /** @param {string} curAbs @param {string} curRel */
  function walk(curAbs, curRel) {
    const curReal = resolveRealDir(curAbs, session);
    if (!curReal || !isWithinRoot(realRoot, curReal)) {
      uncacheableReasons.push(`staged subdirectory escapes repository root: ${curRel}`);
      hash.update(`staged-subdir:${curRel}:unsafe\0`);
      return;
    }
    /** @type {string[]} */
    let entries;
    try {
      entries = readdirSync(curAbs).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    } catch {
      uncacheableReasons.push(`unreadable staged directory: ${curRel}`);
      hash.update(`staged-subdir:${curRel}:unreadable\0`);
      return;
    }
    for (const name of entries) {
      const childAbs = join(curAbs, name);
      const childRel = `${curRel}/${name}`;
      const childSt = cachedLstat(childAbs, session);
      if (!childSt) continue;
      if (childSt.isDirectory()) {
        hash.update(`staged-subdir:${childRel}\0`);
        walk(childAbs, childRel);
      } else {
        count += hashEntry({ hash, absRoot, realRoot, rel: childRel, absPath: childAbs, tag: 'staged-file', env, uncacheableReasons, session });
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
 * @param {{ root: string, scope: string, env?: NodeJS.ProcessEnv, toolchain?: Record<string, string>, session?: CacheSession }} options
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

  const hashCtx = { hash, absRoot, realRoot, tag: 'file', env, uncacheableReasons, session };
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
            'engine/build.zig', 'engine/build.zig.zon', 'engine/include', 'engine/src',
            'engine/check', 'engine/sim', 'engine/test', ...buildGraph.fmtPaths,
            ...buildGraph.anonymousImports.values(), ...buildGraph.folderImports.values(), ...buildGraph.boundaryCPaths,
            'extensions', 'vm/image/guest-setup.sh', ...CI_INPUTS,
          ]),
        ];
        resolvedFiles = listClosureFiles(absRoot, preflightPaths, env, session);
      }
    } else {
      const mod = buildGraph.modulesByName.get(granular.moduleName);
      if (granular.kind === 'test-prod' && (!mod || !mod.tested)) throw new Error(`unknown cache scope: ${scope}`);
      if (granular.kind === 'test-tiny' && (!mod || !mod.tested || !mod.tiny)) throw new Error(`unknown cache scope: ${scope}`);
      if (granular.kind === 'sim' && !mod) {
        fallbackReason = `module '${granular.moduleName}' missing from engine/build.zig`;
      } else {
        const closure = resolveZigModuleClosure({ absRoot, realRoot, buildGraph, moduleName: granular.moduleName, env, session });
        if (!closure.ok) fallbackReason = closure.reason;
        else {
          const ciFiles = listClosureFiles(absRoot, CI_INPUTS, env, session);
          resolvedFiles = [...new Set([...closure.files, ...ciFiles])].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
        }
      }
    }

    if (fallbackReason !== null || resolvedFiles === null) {
      fallback = true;
      uncacheableReasons.push(fallbackReason ?? 'granular closure unavailable');
      hash.update('closure-fallback:full-engine\0');
      hashedCount += hashRelFiles(listClosureFiles(absRoot, FULL_ENGINE_FALLBACK_PATHS, env, session), hashCtx);
    } else {
      hashedCount += hashRelFiles(resolvedFiles, hashCtx);
    }
  } else if (staticSpec.linksMode) {
    const { trackedAll, untrackedAll } = ensureSplitGitFiles(absRoot, env, session);
    const trackedMdFiles = trackedAll.filter((p) => p.endsWith('.md'));
    hashedCount += hashRelFiles(trackedMdFiles, { ...hashCtx, tag: 'tracked-md', emitMissing: true });

    for (const cfg of LYCHEE_CONFIG_FILES) {
      const absCfg = join(absRoot, cfg);
      if (cachedLstat(absCfg, session)) {
        hashedCount += hashEntry({ ...hashCtx, rel: cfg, absPath: absCfg, tag: 'lychee-config' });
      } else {
        hash.update(`lychee-config:${cfg}:absent\0`);
      }
    }

    const trackedSet = new Set(trackedAll);
    const repoManifestPaths = session?.allClosureFiles ?? [...new Set([...trackedAll, ...untrackedAll])].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    for (const rel of repoManifestPaths) {
      const trackTag = trackedSet.has(rel) ? 'tracked' : 'untracked';
      let entry = classifyPath(realRoot, join(absRoot, rel), rel, session);
      if (entry.kind === 'dir') {
        const gitlink = inspectCleanGitlink(absRoot, rel, env);
        entry = gitlink ? { kind: 'gitlink', sha: gitlink.sha } : { kind: 'unexpected-dir', reason: `unexpected directory in scope: ${rel}` };
      }
      if (entry.kind === 'file') hash.update(`repo-path:${trackTag}:file:${rel}\0`);
      else if (entry.kind === 'gitlink') hash.update(`repo-path:${trackTag}:gitlink:${rel}\0sha:${entry.sha}\0`);
      else if (entry.kind === 'unexpected-dir') {
        uncacheableReasons.push(`unexpected directory in repo manifest: ${rel}`);
        hash.update(`repo-path:${trackTag}:unexpected-dir:${rel}\0`);
      } else if (entry.kind === 'symlink') {
        if (!entry.ok) {
          uncacheableReasons.push(entry.reason);
          hash.update(`repo-path:${trackTag}:unsafe-symlink:${rel}\0`);
        } else {
          const resolvedExists = entry.targetKind !== 'dangling' ? '1' : '0';
          hash.update(`repo-path:${trackTag}:symlink:${rel}\0target:${entry.linkTarget}\0exists:${resolvedExists}\0`);
        }
      } else if (entry.kind === 'unsupported') {
        const unsafe = entry.reason.includes('escapes repository root');
        uncacheableReasons.push((unsafe ? 'path escapes repository root via symlinked parent: ' : 'unresolvable path in repo manifest: ') + rel);
        hash.update(`repo-path:${trackTag}:${unsafe ? 'unsafe-path' : 'unresolvable'}:${rel}\0`);
      }
    }

    hashedCount += hashRelFiles(listClosureFiles(absRoot, staticSpec.paths, env, session, staticSpec.excludePaths), hashCtx);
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
        if (k.startsWith('RAVINE_BUNDLE_') && typeof env[k] === 'string' && env[k].length > 0) activeOverrides.push(k);
      }
      if (activeOverrides.length > 0) {
        uncacheableReasons.push(`app override env var set: ${activeOverrides.join(', ')}`);
        for (const k of activeOverrides) hash.update(`env:${k}\0${env[k]}\0`);
      }
      for (const relDir of APP_STAGED_DIRS) {
        hashedCount += hashStagedDir({ hash, absRoot, realRoot, relDir, env, uncacheableReasons, session });
      }
    }
    hashedCount += hashRelFiles(listClosureFiles(absRoot, staticSpec.paths, env, session, staticSpec.excludePaths), hashCtx);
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

/** @param {NodeJS.ProcessEnv} [env] @param {string} [explicitDir] @returns {string} */
export function resolveCacheDir(env = process.env, explicitDir) {
  if (explicitDir && explicitDir.trim() !== '') return resolve(explicitDir);
  if (env.RAVINE_CHECK_CACHE_DIR && env.RAVINE_CHECK_CACHE_DIR.trim() !== '') return resolve(env.RAVINE_CHECK_CACHE_DIR);
  const xdg = env.XDG_CACHE_HOME && env.XDG_CACHE_HOME.trim() !== '' ? env.XDG_CACHE_HOME : join(env.HOME || os.homedir(), '.cache');
  return join(xdg, 'ravine', 'check-cache');
}

/**
 * @typedef {{ version: number, scope: string, key: string, status: 'passed', testCount: number, verdict: string, createdAt: string }} CacheReceipt
 * @typedef {{ written: true, key: string, entryPath: string, receipt: CacheReceipt }
 *   | { written: false, key?: string, expectedKey?: string, reason: string }} PutCachedVerdictResult
 */

/** @param {unknown} raw @param {string} expectedScope @param {string} expectedKey @returns {{ ok: true, receipt: CacheReceipt } | { ok: false, reason: string }} */
export function validateReceipt(raw, expectedScope, expectedKey) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return { ok: false, reason: 'receipt is not a JSON object' };
  const obj = /** @type {Record<string, unknown>} */ (raw);
  if (obj.version !== CACHE_SCHEMA_VERSION) return { ok: false, reason: `unexpected receipt version: ${String(obj.version)}` };
  if (obj.scope !== expectedScope) return { ok: false, reason: `scope mismatch: expected ${expectedScope}, got ${String(obj.scope)}` };
  if (typeof obj.key !== 'string' || !/^[0-9a-f]{64}$/.test(obj.key) || obj.key !== expectedKey) return { ok: false, reason: 'cache key mismatch' };
  if (obj.status !== 'passed') return { ok: false, reason: `status is not passed: ${String(obj.status)}` };
  if (typeof obj.verdict !== 'string' || obj.verdict.trim().length === 0) return { ok: false, reason: 'missing or empty verdict' };
  for (const pat of ZERO_TEST_PATTERNS) {
    if (pat.test(obj.verdict)) return { ok: false, reason: `verdict reports zero tests: ${obj.verdict}` };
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
 * @param {{ root: string, scope: string, cacheDir?: string, env?: NodeJS.ProcessEnv, toolchain?: Record<string, string>, session?: CacheSession }} options
 */
export function getCachedVerdict({ root, scope, cacheDir, env = process.env, toolchain, session }) {
  if (env.RAVINE_NO_CACHE === '1') return { hit: false, cacheable: false, reason: 'bypassed by RAVINE_NO_CACHE=1' };
  const computed = computeScopeKey({ root, scope, env, toolchain, session });
  if (computed.unavailableToolchain.length > 0) {
    return { hit: false, cacheable: false, key: computed.key, fileCount: computed.fileCount, reason: `unavailable toolchain: ${computed.unavailableToolchain.join(', ')}` };
  }
  if (computed.uncacheableReasons.length > 0) {
    return { hit: false, cacheable: false, key: computed.key, fileCount: computed.fileCount, reason: computed.uncacheableReasons.join('; ') };
  }
  const entryPath = join(resolveCacheDir(env, cacheDir), scopeDirName(scope), `${computed.key}.json`);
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
  if (!check.ok) return { hit: false, cacheable: true, key: computed.key, fileCount: computed.fileCount, reason: check.reason };
  try {
    const now = new Date();
    utimesSync(entryPath, now, now);
  } catch {
    // Ignore read-only/sandbox utime failure on cache hit.
  }
  return { hit: true, cacheable: true, key: computed.key, fileCount: computed.fileCount, entryPath, receipt: check.receipt };
}

/** @param {string} cacheDir @param {number} [maxEntries] */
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
      if (!child.isFile() || !child.name.endsWith('.json')) continue;
      const full = join(subDir, child.name);
      try {
        files.push({ path: full, mtimeMs: lstatSync(full).mtimeMs });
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

/** @param {unknown} err @returns {boolean} */
function isUnwritableFsError(err) {
  if (!err || typeof err !== 'object' || !('code' in err)) return false;
  const code = /** @type {{ code?: unknown }} */ (err).code;
  return code === 'EACCES' || code === 'EPERM' || code === 'EROFS';
}

/** @param {{ dir: string, scope: string, receipt: CacheReceipt }} opts @returns {PutCachedVerdictResult} */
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
    if (isUnwritableFsError(err)) return { written: false, key: receipt.key, reason: 'cache directory is not writable' };
    throw err;
  }
}

/**
 * Shared receipt validation + TOCTOU key planning for `putCachedVerdict` and `batchPutCachedVerdicts`.
 * @param {{
 *   root: string, scope: string, verdict: string, testCount: number, expectedKey?: string | null,
 *   env: NodeJS.ProcessEnv, toolchain?: Record<string, string>, session?: CacheSession, errPrefix: string,
 *   namesCount: boolean,
 * }} opts
 * @returns {{ action: 'skip', result: Extract<PutCachedVerdictResult, { written: false }> } | { action: 'write', receipt: CacheReceipt }}
 */
function planReceiptWrite({ root, scope, verdict, testCount, expectedKey, env, toolchain, session, errPrefix, namesCount }) {
  if (typeof verdict !== 'string' || verdict.trim().length === 0) throw new Error(`${errPrefix}: missing or empty verdict`);
  for (const pat of ZERO_TEST_PATTERNS) {
    if (pat.test(verdict)) throw new Error(`${errPrefix}: verdict reports zero tests: ${verdict}`);
  }
  if (typeof testCount !== 'number' || !Number.isInteger(testCount) || testCount < 1) {
    throw new Error(`${errPrefix}: invalid or zero testCount${namesCount ? `: ${String(testCount)}` : ''}`);
  }
  if (env.RAVINE_NO_CACHE === '1') {
    computeScopeKey({ root, scope, env, toolchain, session });
    return { action: 'skip', result: { written: false, reason: 'bypassed by RAVINE_NO_CACHE=1' } };
  }
  const computed = computeScopeKey({ root, scope, env, toolchain, session });
  if (expectedKey === null) return { action: 'skip', result: { written: false, reason: 'uncacheable (null expectedKey)' } };
  if (computed.unavailableToolchain.length > 0) {
    return { action: 'skip', result: { written: false, key: computed.key, reason: `unavailable toolchain: ${computed.unavailableToolchain.join(', ')}` } };
  }
  if (computed.uncacheableReasons.length > 0) {
    return { action: 'skip', result: { written: false, key: computed.key, reason: computed.uncacheableReasons.join('; ') } };
  }
  if (expectedKey !== undefined && computed.key !== expectedKey) {
    return {
      action: 'skip',
      result: {
        written: false, key: computed.key, expectedKey,
        reason: `inputs changed during check run (expected ${expectedKey.slice(0, 12) || 'none'}, got ${computed.key.slice(0, 12)}); refusing to cache`,
      },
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
  if (!check.ok) throw new Error(`${errPrefix}: ${check.reason}`);
  return { action: 'write', receipt: check.receipt };
}

/**
 * @param {{
 *   root: string, scope: string, verdict: string, testCount: number, expectedKey?: string | null,
 *   cacheDir?: string, env?: NodeJS.ProcessEnv, toolchain?: Record<string, string>,
 *   maxEntries?: number, session?: CacheSession, skipPrune?: boolean,
 * }} options
 * @returns {PutCachedVerdictResult}
 */
export function putCachedVerdict({
  root, scope, verdict, testCount, expectedKey, cacheDir, env = process.env,
  toolchain, maxEntries = MAX_CACHE_ENTRIES, session, skipPrune = false,
}) {
  if (env.RAVINE_NO_CACHE === '1') return { written: false, reason: 'bypassed by RAVINE_NO_CACHE=1' };
  const planned = planReceiptWrite({
    root, scope, verdict, testCount, expectedKey, env, toolchain, session, errPrefix: 'refusing to cache invalid receipt', namesCount: true,
  });
  if (planned.action === 'skip') return planned.result;
  const dir = resolveCacheDir(env, cacheDir);
  const written = writeVerifiedReceipt({ dir, scope, receipt: planned.receipt });
  if (written.written && !skipPrune) pruneCacheDir(dir, maxEntries);
  return written;
}

/**
 * @param {{ root: string, scopes: readonly string[], cacheDir?: string, env?: NodeJS.ProcessEnv, toolchain?: Record<string, string>, session?: CacheSession }} options
 */
export function batchGetCachedVerdicts({ root, scopes, cacheDir, env = process.env, toolchain, session: existingSession }) {
  const absRoot = existingSession ? existingSession.absRoot : resolve(root);
  const realRoot = existingSession ? existingSession.realRoot : realpathSync(absRoot);
  const session = existingSession ?? createCacheSession(absRoot, realRoot, env);
  if (env.RAVINE_NO_CACHE !== '1' && scopes.includes('links')) {
    ensureSplitGitFiles(absRoot, env, session);
  }
  /** @type {Record<string, ReturnType<typeof getCachedVerdict>>} */
  const out = {};
  for (const scope of scopes) {
    out[scope] = getCachedVerdict({ root: absRoot, scope, cacheDir, env, toolchain, session });
  }
  return { scopes: out };
}

/**
 * @param {{ root: string, group: 'prod' | 'tiny' | 'tests' | 'sims' | 'all', cacheDir?: string, env?: NodeJS.ProcessEnv, toolchain?: Record<string, string>, session?: CacheSession }} options
 */
export function computeEnginePlan({ root, group, cacheDir, env = process.env, toolchain, session: existingSession }) {
  if (!ENGINE_PLAN_GROUPS.has(group)) throw new Error(`unknown engine-plan group: ${String(group)}`);
  const absRoot = existingSession ? existingSession.absRoot : resolve(root);
  const realRoot = existingSession ? existingSession.realRoot : realpathSync(absRoot);
  const session = existingSession ?? createCacheSession(absRoot, realRoot, env);

  const buildGraph = parseEngineBuildZig(absRoot, realRoot, session);
  if (!buildGraph.ok) {
    return {
      group, graphOk: false, hits: [], misses: [], total: 0, uncacheable: true,
      reason: `failed to parse engine/build.zig: ${buildGraph.reason}`,
    };
  }

  /** @type {{ scope: string, kind: 'preflight' | 'test-prod' | 'test-tiny' | 'sim', name: string, step: string | null }[]} */
  const items = [];
  if (group === 'prod' || group === 'tests' || group === 'all') {
    items.push({ scope: 'engine-preflight', kind: 'preflight', name: 'preflight', step: null });
    for (const m of buildGraph.modules) {
      if (m.tested) items.push({ scope: `engine-test-prod:${m.name}`, kind: 'test-prod', name: m.name, step: m.step });
    }
  }
  if (group === 'tiny' || group === 'tests' || group === 'all') {
    for (const m of buildGraph.modules) {
      if (m.tested && m.tiny) items.push({ scope: `engine-test-tiny:${m.name}`, kind: 'test-tiny', name: m.name, step: m.step });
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
        scope: item.scope, kind: item.kind, name: item.name, step: item.step, key: res.key,
        fileCount: res.fileCount ?? 0, verdict: res.receipt.verdict, testCount: res.receipt.testCount, entryPath: res.entryPath,
      });
    } else {
      misses.push({
        scope: item.scope, kind: item.kind, name: item.name, step: item.step,
        key: res.cacheable ? (res.key ?? null) : null,
        ...(res.fileCount !== undefined ? { fileCount: res.fileCount } : {}),
        cacheable: res.cacheable,
        ...(res.reason ? { reason: res.reason } : {}),
      });
    }
  }

  return { group, graphOk: true, hits, misses, total: items.length, uncacheable };
}

/**
 * @param {{
 *   root: string, entries: readonly { scope: string, verdict: string, testCount: number, expectedKey?: string | null }[],
 *   cacheDir?: string, env?: NodeJS.ProcessEnv, toolchain?: Record<string, string>, maxEntries?: number,
 * }} options
 */
export function batchPutCachedVerdicts({ root, entries, cacheDir, env = process.env, toolchain, maxEntries = MAX_CACHE_ENTRIES }) {
  if (!Array.isArray(entries)) throw new Error('batch-put entries must be a JSON array');
  const absRoot = resolve(root);
  const realRoot = realpathSync(absRoot);
  const session = createCacheSession(absRoot, realRoot, env);

  /** @type {({ scope: string } & ReturnType<typeof planReceiptWrite>)[]} */
  const plan = [];
  for (let idx = 0; idx < entries.length; idx += 1) {
    const item = entries[idx];
    if (!item || typeof item !== 'object' || Array.isArray(item)) throw new Error(`batch-put entry ${idx} must be a JSON object`);
    if (typeof item.scope !== 'string' || !isKnownScopeSyntax(item.scope)) throw new Error(`unknown cache scope: ${String(item.scope)}`);
    if (item.expectedKey !== undefined && item.expectedKey !== null && typeof item.expectedKey !== 'string') {
      throw new Error(`batch-put entry ${idx} (${item.scope}) has non-string expectedKey`);
    }
    plan.push({
      scope: item.scope,
      ...planReceiptWrite({
        root: absRoot, scope: item.scope, verdict: item.verdict, testCount: item.testCount, expectedKey: item.expectedKey,
        env, toolchain, session, errPrefix: `refusing to cache invalid receipt for ${item.scope}`, namesCount: false,
      }),
    });
  }

  const dir = resolveCacheDir(env, cacheDir);
  /** @type {(PutCachedVerdictResult & { scope: string })[]} */
  const results = [];
  let written = 0;
  let skipped = 0;
  for (const step of plan) {
    if (step.action === 'skip') {
      results.push({ scope: step.scope, ...step.result });
      skipped += 1;
    } else {
      const res = writeVerifiedReceipt({ dir, scope: step.scope, receipt: step.receipt });
      results.push({ scope: step.scope, ...res });
      if (res.written) written += 1;
      else skipped += 1;
    }
  }
  if (written > 0) pruneCacheDir(dir, maxEntries);
  return { written, skipped, results };
}

/** @param {string} outDir @param {Record<string, ReturnType<typeof getCachedVerdict>>} scopesObj */
function materializeBatchGet(outDir, scopesObj) {
  mkdirSync(outDir, { recursive: true });
  for (const [scope, entry] of Object.entries(scopesObj)) {
    const safe = scopeDirName(scope);
    if (entry && entry.hit && entry.receipt && typeof entry.key === 'string') {
      writeFileSync(join(outDir, `${safe}.hit`), `cached (${scope} ${entry.key.slice(0, 12)}): ${entry.receipt.verdict}\n`, 'utf8');
    } else {
      const key = entry && entry.cacheable && typeof entry.key === 'string' && /^[0-9a-f]{64}$/.test(entry.key) ? entry.key : '';
      writeFileSync(join(outDir, `${safe}.miss`), key ? `${key}\n` : '', 'utf8');
    }
  }
}

/** @param {NodeJS.ProcessEnv} [env] */
export function runSelfCheck(env = process.env) {
  const checkEnv = { ...env };
  delete checkEnv.RAVINE_NO_CACHE;
  delete checkEnv.WORKSHOP_PLAN;
  delete checkEnv.RAVINE_CHECK_CACHE_DIR;
  const base = mkdtempSync(join(resolveTmpDir(checkEnv), 'ravine-cache-selfcheck-'));
  const repo = join(base, 'repo');
  const cacheDir = join(base, 'cache');
  const git = resolveExec('git', checkEnv.PATH ?? '', checkEnv);
  if (!git) throw new Error('git executable not found');
  try {
    for (const rel of ['design', 'tools/ci', 'tools/design', 'engine/src/core', 'engine/sim', 'engine/test', 'engine/check', 'engine/include', 'extensions/anthropic', 'vm/image']) {
      mkdirSync(join(repo, rel), { recursive: true });
    }
    writeFileSync(join(repo, '.gitignore'), 'ignored.txt\n');
    writeFileSync(join(repo, 'design/tokens.json'), '{"a":1}\n');
    writeFileSync(join(repo, 'tools/design/sync.mjs'), '// sync\n');
    writeFileSync(join(repo, 'extensions/anthropic/manifest.json'), '{}\n');
    writeFileSync(join(repo, 'vm/image/guest-setup.sh'), '#!/bin/sh\n');
    writeFileSync(join(repo, 'engine/include/ravine_client.h'), '// header\n');
    writeFileSync(join(repo, 'engine/build.zig.zon'), '.{ .version = "0.0.0" }\n');
    writeFileSync(
      join(repo, 'engine/build.zig'),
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
    writeFileSync(join(repo, 'engine/src/engine.zig'), 'pub const core = @import("core/state.zig");\n');
    writeFileSync(join(repo, 'engine/src/core/state.zig'), 'pub const v: u8 = 1;\n');
    writeFileSync(join(repo, 'engine/src/matcher.zig'), 'pub const m: u8 = 1;\n');
    writeFileSync(join(repo, 'engine/sim/sim.zig'), 'const engine = @import("engine"); pub const x = engine.core.v;\n');
    writeFileSync(join(repo, 'engine/sim/matcher_sim.zig'), 'const matcher = @import("matcher"); pub const y = matcher.m;\n');
    for (const f of CI_INPUTS) writeFileSync(join(repo, f), '// ci\n');
    execFileSync(git, ['-C', repo, 'init', '-q'], { stdio: 'ignore' });
    execFileSync(git, ['-C', repo, 'add', '.'], { stdio: 'ignore' });

    const tc1 = { platform: 'Darwin arm64', node: 'v26.13.1' };
    const engTc = { platform: 'Darwin arm64', zigTarget: 'aarch64-macos.15.0', zig: '0.17.1', cc: 'clang 21', boundaryLibs: 'openssl=3.6' };
    const k1 = computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: tc1 }).key;

    writeFileSync(join(repo, 'design/tokens.json'), '{"a":2}\n');
    const k2 = computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: tc1 }).key;
    if (k1 === k2) throw new Error('1-byte source mutation did not change key');

    writeFileSync(join(repo, 'design/extra.json'), '{"b":1}\n');
    const k3 = computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: tc1 }).key;
    if (k2 === k3) throw new Error('untracked file did not change key');

    writeFileSync(join(repo, 'ignored.txt'), 'noise\n');
    if (k3 !== computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: tc1 }).key) {
      throw new Error('gitignored file changed key');
    }

    if (k3 === computeScopeKey({ root: repo, scope: 'design', env: checkEnv, toolchain: { platform: 'Darwin arm64', node: 'v26.14.0' } }).key) {
      throw new Error('toolchain change did not change key');
    }

    const toctouRes = putCachedVerdict({
      root: repo, scope: 'design', verdict: 'design sync: ok; 4 tests, 4 passed', testCount: 4, expectedKey: k2, cacheDir, env: checkEnv, toolchain: tc1,
    });
    if (toctouRes.written || getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: checkEnv, toolchain: tc1 }).hit) {
      throw new Error('TOCTOU mismatch wrote or hit a poisoned receipt');
    }

    const putRes = putCachedVerdict({
      root: repo, scope: 'design', verdict: 'design sync: ok (5 files up to date); node: 4 tests, 4 passed, 0 skipped or todo',
      testCount: 4, expectedKey: k3, cacheDir, env: checkEnv, toolchain: tc1,
    });
    if (!putRes.written || !putRes.entryPath) throw new Error('putCachedVerdict failed to write');
    const hit = getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: checkEnv, toolchain: tc1 });
    if (!hit.hit) throw new Error(`expected cache hit, got: ${hit.reason}`);

    if (getCachedVerdict({ root: repo, scope: 'design', cacheDir, env: { ...checkEnv, RAVINE_NO_CACHE: '1' }, toolchain: tc1 }).hit) {
      throw new Error('RAVINE_NO_CACHE=1 returned a cache hit');
    }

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

    const simBefore = computeScopeKey({ root: repo, scope: 'engine-sim:sim', env: checkEnv, toolchain: engTc }).key;
    const matcherBefore = computeScopeKey({ root: repo, scope: 'engine-sim:matcher-sim', env: checkEnv, toolchain: engTc }).key;
    writeFileSync(join(repo, 'engine/src/core/state.zig'), 'pub const v: u8 = 2;\n');
    if (computeScopeKey({ root: repo, scope: 'engine-sim:sim', env: checkEnv, toolchain: engTc }).key === simBefore) {
      throw new Error('core mutation did not invalidate engine-sim:sim');
    }
    if (computeScopeKey({ root: repo, scope: 'engine-sim:matcher-sim', env: checkEnv, toolchain: engTc }).key !== matcherBefore) {
      throw new Error('core mutation unexpectedly invalidated engine-sim:matcher-sim');
    }
    writeFileSync(join(repo, 'engine/src/core/state.zig'), 'const dyn = @import(target_var);\n');
    const dynGet = getCachedVerdict({ root: repo, scope: 'engine-sim:sim', cacheDir, env: checkEnv, toolchain: engTc });
    if (dynGet.cacheable || dynGet.hit) throw new Error('non-literal @import(var) did not fail closed');
  } finally {
    rmSync(base, { recursive: true, force: true });
  }
}

/** @param {() => number | Promise<number>} fn @returns {Promise<number>} */
async function handleCliErrors(fn) {
  try {
    return await fn();
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    process.stderr.write(`error: ${msg}\n`);
    return msg.startsWith('unknown cache scope:') ? 2 : 1;
  }
}

/**
 * Bounds-checked CLI flag parser across all `cache.mjs` subcommands.
 * @param {string[]} argv @param {number} startIdx @param {Set<string>} allowedFlags
 */
function parseCliFlags(argv, startIdx, allowedFlags) {
  const VALUE_FLAGS = new Set([
    '--root', '--cache-dir', '--input', '--verdict', '--expected-key',
    '--count', '--tests', '--materialize-dir', '--engine-plan-out', '--engine-plan-group',
  ]);
  /** @type {Record<string, string>} */
  const values = {};
  /** @type {Set<string>} */
  const bools = new Set();
  /** @type {string[]} */
  const positional = [];
  for (let i = startIdx; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg.startsWith('-')) {
      if (!allowedFlags.has(arg)) return { error: `unknown option '${arg}'` };
      if (VALUE_FLAGS.has(arg)) {
        if (i + 1 >= argv.length) return { error: `${arg} requires a value` };
        values[arg] = argv[++i];
      } else {
        bools.add(arg);
      }
    } else {
      positional.push(arg);
    }
  }
  return { values, bools, positional };
}

/** @param {string[]} argv @returns {Promise<number>} */
async function cli(argv) {
  const cmd = argv[0];
  if (!cmd || cmd === '--help' || cmd === '-h') {
    process.stderr.write(
      [
        'usage:',
        '  cache.mjs key <scope> [--root <dir>] [--json]',
        '  cache.mjs get <scope> [--root <dir>] [--cache-dir <dir>] [--print-key] [--json]',
        '  cache.mjs put <scope> --verdict <text> --count <n> [--expected-key <hex>] [--root <dir>] [--cache-dir <dir>] [--json]',
        '  cache.mjs batch-get <scope1> [<scope2> ...] [--root <dir>] [--cache-dir <dir>] [--materialize-dir <dir>] [--engine-plan-out <file>] [--engine-plan-group <group>] [--json]',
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

  const defaultRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

  if (cmd === 'batch-get') {
    const parsed = parseCliFlags(
      argv, 1,
      new Set(['--root', '--cache-dir', '--json', '--materialize-dir', '--engine-plan-out', '--engine-plan-group']),
    );
    if ('error' in parsed) {
      process.stderr.write(`error: ${parsed.error}\n`);
      return 2;
    }
    const scopes = parsed.positional;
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
    const enginePlanOut = parsed.values['--engine-plan-out'];
    const enginePlanGroup = /** @type {'prod' | 'tiny' | 'tests' | 'sims' | 'all'} */ (
      parsed.values['--engine-plan-group'] ?? 'all'
    );
    if (parsed.values['--engine-plan-group'] !== undefined && !ENGINE_PLAN_GROUPS.has(enginePlanGroup)) {
      process.stderr.write(`error: invalid --engine-plan-group '${enginePlanGroup}'\n`);
      return 2;
    }
    const root = parsed.values['--root'] !== undefined ? resolve(parsed.values['--root']) : defaultRoot;
    const cacheDir = parsed.values['--cache-dir'];
    const materializeDir = parsed.values['--materialize-dir'];
    const jsonOut = parsed.bools.has('--json');

    return handleCliErrors(async () => {
      const absRoot = resolve(root);
      const realRoot = realpathSync(absRoot);
      const session = createCacheSession(absRoot, realRoot, process.env);
      const warmScopes = enginePlanOut ? [...scopes, 'engine-preflight'] : scopes;
      await warmToolchainAsync(session, warmScopes);
      const res = batchGetCachedVerdicts({ root: absRoot, scopes, cacheDir, session });
      if (materializeDir) materializeBatchGet(materializeDir, res.scopes);
      if (enginePlanOut) {
        const ep = computeEnginePlan({ root: absRoot, group: enginePlanGroup, cacheDir, session });
        if (ep.graphOk && ep.total > 0) {
          mkdirSync(dirname(resolve(enginePlanOut)), { recursive: true });
          writeFileSync(enginePlanOut, `${JSON.stringify(ep, null, 2)}\n`, 'utf8');
        } else {
          try {
            unlinkSync(enginePlanOut);
          } catch {
            // Leave absent on engine-plan graph failure so caller falls back cleanly.
          }
        }
      }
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
    });
  }

  if (cmd === 'engine-plan') {
    const parsed = parseCliFlags(argv, 1, new Set(['--root', '--cache-dir', '--json']));
    if ('error' in parsed) {
      process.stderr.write(`error: ${parsed.error}\n`);
      return 2;
    }
    if (parsed.positional.length > 1) {
      process.stderr.write(`error: unexpected argument '${parsed.positional[1]}'\n`);
      return 2;
    }
    const group = /** @type {'prod' | 'tiny' | 'tests' | 'sims' | 'all'} */ (parsed.positional[0]);
    if (!ENGINE_PLAN_GROUPS.has(group)) {
      process.stderr.write(`error: engine-plan requires group <prod|tiny|tests|sims|all> (got '${String(group ?? '')}')\n`);
      return 2;
    }
    const root = parsed.values['--root'] !== undefined ? resolve(parsed.values['--root']) : defaultRoot;
    const cacheDir = parsed.values['--cache-dir'];
    const jsonOut = parsed.bools.has('--json');

    return handleCliErrors(async () => {
      const absRoot = resolve(root);
      const realRoot = realpathSync(absRoot);
      const session = createCacheSession(absRoot, realRoot, process.env);
      await warmToolchainAsync(session, ['engine-preflight']);
      const res = computeEnginePlan({ root: absRoot, group, cacheDir, session });
      if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      else {
        process.stdout.write(
          `engine-plan (${res.group}): ${res.hits.length} hit, ${res.misses.length} miss, ${res.total} total${res.uncacheable ? ' [uncacheable]' : ''}\n`,
        );
      }
      if (!res.graphOk || res.total === 0) {
        process.stderr.write(`error: ${res.reason ?? `engine-plan (${res.group}) produced 0 scopes`}\n`);
        return 1;
      }
      return 0;
    });
  }

  if (cmd === 'batch-put') {
    const parsed = parseCliFlags(argv, 1, new Set(['--root', '--cache-dir', '--input', '--json']));
    if ('error' in parsed || parsed.positional.length > 0) {
      process.stderr.write(`error: ${'error' in parsed ? parsed.error : `unknown option '${parsed.positional[0]}'`}\n`);
      return 2;
    }
    const root = parsed.values['--root'] !== undefined ? resolve(parsed.values['--root']) : defaultRoot;
    const cacheDir = parsed.values['--cache-dir'];
    const inputFile = parsed.values['--input'];
    const jsonOut = parsed.bools.has('--json');

    let rawText;
    try {
      rawText = inputFile ? readFileSync(inputFile, 'utf8') : readFileSync(0, 'utf8');
    } catch (err) {
      process.stderr.write(`error: failed to read batch-put input: ${err instanceof Error ? err.message : String(err)}\n`);
      return 2;
    }
    let entries;
    try {
      entries = JSON.parse(rawText);
    } catch (err) {
      process.stderr.write(`error: invalid JSON for batch-put: ${err instanceof Error ? err.message : String(err)}\n`);
      return 2;
    }
    if (!Array.isArray(entries)) {
      process.stderr.write('error: batch-put input must be a JSON array\n');
      return 2;
    }
    return handleCliErrors(() => {
      const res = batchPutCachedVerdicts({ root, entries, cacheDir });
      if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      else {
        for (const r of res.results) {
          if (r.written) process.stdout.write(`cached (${r.scope} ${r.key.slice(0, 12)}): stored\n`);
          else if (r.reason) process.stderr.write(`cache note (${r.scope}): ${r.reason}\n`);
        }
      }
      return 0;
    });
  }

  if (cmd !== 'key' && cmd !== 'get' && cmd !== 'put') {
    process.stderr.write(`error: unknown subcommand '${cmd}'\n`);
    return 2;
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

  const parsed = parseCliFlags(
    argv, 2,
    new Set(['--root', '--cache-dir', '--verdict', '--expected-key', '--print-key', '--count', '--tests', '--json']),
  );
  if ('error' in parsed || parsed.positional.length > 0) {
    process.stderr.write(`error: ${'error' in parsed ? parsed.error : `unknown option '${parsed.positional[0]}'`}\n`);
    return 2;
  }
  const root = parsed.values['--root'] !== undefined ? resolve(parsed.values['--root']) : defaultRoot;
  const cacheDir = parsed.values['--cache-dir'];
  const verdict = parsed.values['--verdict'];
  const expectedKey = parsed.values['--expected-key'];
  const printKey = parsed.bools.has('--print-key');
  const jsonOut = parsed.bools.has('--json');
  /** @type {number | undefined} */
  let testCount;
  const countFlag = parsed.values['--count'] !== undefined ? '--count' : parsed.values['--tests'] !== undefined ? '--tests' : null;
  if (countFlag) {
    const raw = parsed.values[countFlag];
    const n = Number(raw);
    if (!Number.isInteger(n) || n < 0) {
      process.stderr.write(`error: invalid integer for ${countFlag}: ${String(raw)}\n`);
      return 2;
    }
    testCount = n;
  }

  if (cmd === 'put' && (verdict === undefined || testCount === undefined)) {
    process.stderr.write('error: put requires --verdict <text> and --count <n>\n');
    return 2;
  }

  return handleCliErrors(async () => {
    const absRoot = resolve(root);
    const realRoot = realpathSync(absRoot);
    const session = createCacheSession(absRoot, realRoot, process.env);
    await warmToolchainAsync(session, [scope]);

    if (cmd === 'key') {
      const res = computeScopeKey({ root: absRoot, scope, session });
      process.stdout.write(jsonOut ? `${JSON.stringify(res, null, 2)}\n` : `${res.key}\n`);
      return 0;
    }
    if (cmd === 'get') {
      const res = getCachedVerdict({ root: absRoot, scope, cacheDir, session });
      if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      if (!res.hit || !res.receipt) {
        if (printKey && !jsonOut && res.cacheable && res.key) process.stdout.write(`${res.key}\n`);
        return 1;
      }
      if (!jsonOut) process.stdout.write(`cached (${scope} ${res.key.slice(0, 12)}): ${res.receipt.verdict}\n`);
      return 0;
    }
    const res = putCachedVerdict({
      root: absRoot, scope, verdict: /** @type {string} */ (verdict),
      testCount: /** @type {number} */ (testCount), expectedKey, cacheDir, session,
    });
    if (jsonOut) process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
    else if (res.written) process.stdout.write(`cached (${scope} ${res.key.slice(0, 12)}): stored\n`);
    else if (res.reason) process.stderr.write(`cache note (${scope}): ${res.reason}\n`);
    return 0;
  });
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  cli(process.argv.slice(2)).then((code) => process.exit(code));
}
