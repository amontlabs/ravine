#!/usr/bin/env node
// Path-aware CI job router for `.github/workflows/ci.yml`.
//
// Determines which CI jobs (`fast`, `engine-tests`, `engine-sims`, `app-macos`, `blood-macos`, `blood-linux`)
// must run for a given GitHub Actions event and commit range, failing closed whenever git history
// is missing, unreachable, or invalid.
//
// Usage:
//   node tools/ci/ci-router.mjs --event <push|pull_request|schedule|workflow_dispatch> \
//     --base <sha> --head <sha> [--root <dir>] [--github-output <path>] [--force-all] [--json]

import { execFileSync } from 'node:child_process';
import { accessSync, appendFileSync, constants } from 'node:fs';
import { delimiter, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const DEFAULT_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

export const VALID_EVENTS = Object.freeze([
  'push',
  'pull_request',
  'schedule',
  'workflow_dispatch',
]);

/** Events eligible to run the macOS `app-macos` job (`push` to `main` is gated locally first). */
export const APP_MACOS_EVENTS = Object.freeze([
  'pull_request',
  'schedule',
  'workflow_dispatch',
]);

export const ENGINE_TESTS_PREFIXES = Object.freeze([
  'engine/',
  'extensions/',
  'tools/ci/',
  // The boundary's tests read what gvproxy refuses from its patches.
  'vm/gvproxy/patches/',
]);

export const ENGINE_TESTS_EXACT = Object.freeze([
  'vm/image/guest-setup.sh',
  '.github/workflows/ci.yml',
  '.nvmrc',
]);

/**
 * Transitive non-test source closure of all 6 simulators wired into `sims` in `engine/build.zig`
 * (`sim`, `sim-tiny`, `loop-sim`, `matcher-sim`, `storage-sim`, `helper-sim`), plus build/CI files.
 * Verified against `engine/build.zig` by `tools/ci/ci-router.test.mjs`.
 */
export const ENGINE_SIMS_PREFIXES = Object.freeze([
  'engine/sim/',
  'engine/src/core/',
  'engine/src/protocol/',
  'engine/src/io/',
  'engine/src/recorder/',
  'engine/src/receipts/',
  'engine/src/loop/',
  'engine/src/helper/daemon/',
  'engine/src/helper/storage/',
  'tools/ci/',
]);

export const ENGINE_SIMS_EXACT = Object.freeze([
  'engine/src/engine.zig',
  'engine/build.zig',
  'engine/build.zig.zon',
  '.github/workflows/ci.yml',
  '.nvmrc',
]);

export const APP_MACOS_PREFIXES = Object.freeze([
  'app/',
  'engine/src/',
  'engine/include/',
  'engine/entitlements/',
  'extensions/',
  'tools/ci/',
  'vm/kernel/',
  'vm/libkrun/',
  'vm/gvproxy/',
]);

export const APP_MACOS_EXACT = Object.freeze([
  'engine/test/e2e_engine.zig',
  'engine/test/support.zig',
  'vm/image/guest-setup.sh',
  'vm/stage.sh',
  '.github/workflows/ci.yml',
  '.nvmrc',
]);

export const BLOOD_MACOS_PREFIXES = Object.freeze([
  'ui-blood/',
  'engine/',
  'app/Resources/',
  'app/Sources/RavineAppUI/Resources/Fonts/',
  'extensions/',
  'tools/ci/',
]);

export const BLOOD_MACOS_EXACT = Object.freeze([
  'app/Scripts/build-engine-lib.sh',
  'app/Scripts/signing-common.sh',
  'vm/image/guest-setup.sh',
  '.github/workflows/ci.yml',
  '.nvmrc',
]);

export const BLOOD_LINUX_PREFIXES = Object.freeze([
  'ui-blood/linux/',
  'tools/ci/',
]);

export const BLOOD_LINUX_EXACT = Object.freeze([
  'engine/include/ravine_client.h',
  '.github/workflows/ci.yml',
  '.nvmrc',
]);

const ENGINE_BUILD_ZIG_PATTERN = /^engine\/build\.zig[^/]*$/;
const ZERO_SHA_PATTERN = /^0+$/;

/**
 * @typedef {{
 *   run_fast: boolean,
 *   run_engine_tests: boolean,
 *   run_engine_sims: boolean,
 *   run_app_macos: boolean,
 *   run_blood_macos: boolean,
 *   run_blood_linux: boolean,
 * }} JobSelection
 */

/**
 * @typedef {{
 *   forceAll?: boolean,
 * }} ClassifyOptions
 */

/**
 * @typedef {{
 *   event: string,
 *   base?: string,
 *   head?: string,
 *   root?: string,
 *   forceAll?: boolean,
 *   env?: NodeJS.ProcessEnv,
 * }} DecideOptions
 */

/**
 * @typedef {JobSelection & {
 *   event: string,
 *   reason: string,
 *   fallback: boolean,
 *   changedFiles: string[],
 *   error?: string,
 * }} CiDecision
 */

/**
 * Normalizes a repository-relative file path to POSIX separators without leading `./` or `/`.
 * @param {string} filePath
 * @returns {string}
 */
export function normalizeRepoPath(filePath) {
  return filePath
    .replace(/\\/g, '/')
    .replace(/^(?:\.\/|\/)+/, '')
    .trim();
}

/**
 * @param {string} path
 * @returns {boolean}
 */
export function matchesEngineTests(path) {
  if (ENGINE_TESTS_EXACT.includes(path)) return true;
  return ENGINE_TESTS_PREFIXES.some((prefix) => path.startsWith(prefix));
}

/**
 * @param {string} path
 * @returns {boolean}
 */
export function matchesEngineSims(path) {
  if (ENGINE_SIMS_EXACT.includes(path)) return true;
  return ENGINE_SIMS_PREFIXES.some((prefix) => path.startsWith(prefix));
}

/**
 * @param {string} path
 * @returns {boolean}
 */
export function matchesAppMacos(path) {
  if (APP_MACOS_EXACT.includes(path)) return true;
  if (ENGINE_BUILD_ZIG_PATTERN.test(path)) return true;
  return APP_MACOS_PREFIXES.some((prefix) => path.startsWith(prefix));
}

/**
 * @param {string} path
 * @returns {boolean}
 */
export function matchesBloodMacos(path) {
  if (BLOOD_MACOS_EXACT.includes(path)) return true;
  return BLOOD_MACOS_PREFIXES.some((prefix) => path.startsWith(prefix));
}

/**
 * @param {string} path
 * @returns {boolean}
 */
export function matchesBloodLinux(path) {
  if (BLOOD_LINUX_EXACT.includes(path)) return true;
  return BLOOD_LINUX_PREFIXES.some((prefix) => path.startsWith(prefix));
}

/**
 * Returns the conservative fail-closed job selection when diffing cannot proceed safely.
 * On `push` without `forceAll`, macOS jobs stay skipped (local merge gate already ran macOS);
 * on `pull_request`, `schedule`, `workflow_dispatch`, or any unknown event, all 6 jobs run.
 * @param {string} event
 * @param {boolean} [forceAll]
 * @returns {JobSelection}
 */
export function failClosedSelection(event, forceAll = false) {
  const runMacos = Boolean(forceAll) || event !== 'push';
  return {
    run_fast: true,
    run_engine_tests: true,
    run_engine_sims: true,
    run_app_macos: runMacos,
    run_blood_macos: runMacos,
    run_blood_linux: true,
  };
}

/**
 * Pure classification of changed repository-relative file paths for a GitHub Actions event.
 * @param {readonly string[]} files
 * @param {string} event
 * @param {ClassifyOptions} [opts]
 * @returns {JobSelection}
 */
export function classifyChangedFiles(files, event, opts = {}) {
  const normalizedEvent = typeof event === 'string' ? event.trim() : '';
  const forceAll = Boolean(opts?.forceAll);

  if (forceAll) {
    return {
      run_fast: true,
      run_engine_tests: true,
      run_engine_sims: true,
      run_app_macos: true,
      run_blood_macos: true,
      run_blood_linux: true,
    };
  }

  if (!VALID_EVENTS.includes(normalizedEvent)) {
    return failClosedSelection(normalizedEvent, false);
  }

  const normalizedFiles = files.map(normalizeRepoPath).filter(Boolean);
  const allowMacos = APP_MACOS_EVENTS.includes(normalizedEvent);

  return {
    run_fast: true,
    run_engine_tests: normalizedFiles.some(matchesEngineTests),
    run_engine_sims: normalizedFiles.some(matchesEngineSims),
    run_app_macos: allowMacos && normalizedFiles.some(matchesAppMacos),
    run_blood_macos: allowMacos && normalizedFiles.some(matchesBloodMacos),
    run_blood_linux: normalizedFiles.some(matchesBloodLinux),
  };
}

/**
 * Checks whether a git ref/SHA string is syntactically safe to pass to git commands.
 * @param {string} ref
 * @returns {boolean}
 */
function isSafeGitRef(ref) {
  if (!ref || ref.startsWith('-')) return false;
  return !/[\s\0]/.test(ref);
}

/**
 * Parses a NUL-separated git output buffer into sorted unique normalized paths.
 * @param {Buffer} raw
 * @returns {string[]}
 */
function parseNulPaths(raw) {
  /** @type {Set<string>} */
  const unique = new Set();
  let start = 0;
  for (let i = 0; i < raw.length; i += 1) {
    if (raw[i] === 0) {
      if (i > start) {
        const entry = normalizeRepoPath(raw.subarray(start, i).toString('utf8'));
        if (entry) unique.add(entry);
      }
      start = i + 1;
    }
  }
  if (start < raw.length) {
    const entry = normalizeRepoPath(raw.subarray(start).toString('utf8'));
    if (entry) unique.add(entry);
  }
  return [...unique].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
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
 * Returns changed files between `base` and `head` in `root` using `--no-renames` so both sides
 * of a rename or move trigger affected jobs. Throws if either commit is unreachable or git fails.
 * @param {string} root
 * @param {string} base
 * @param {string} head
 * @param {NodeJS.ProcessEnv} [env]
 * @returns {string[]}
 */
export function getChangedFiles(root, base, head, env = process.env) {
  const gitBin = resolveExec('git', env.PATH ?? '') ?? 'git';
  const execOpts = {
    cwd: root,
    stdio: /** @type {['ignore', 'pipe', 'pipe']} */ (['ignore', 'pipe', 'pipe']),
    maxBuffer: 32 * 1024 * 1024,
    env,
  };
  execFileSync(gitBin, ['-C', root, 'cat-file', '-e', `${base}^{commit}`], execOpts);
  execFileSync(gitBin, ['-C', root, 'cat-file', '-e', `${head}^{commit}`], execOpts);
  const raw = execFileSync(
    gitBin,
    ['-C', root, 'diff', '--name-only', '--no-renames', '-z', base, head, '--'],
    execOpts,
  );
  return parseNulPaths(raw);
}

/**
 * Decides which CI jobs to run for an event and commit range, failing closed on any git error.
 * @param {DecideOptions} options
 * @returns {CiDecision}
 */
export function decideCiJobs(options) {
  const event = typeof options?.event === 'string' ? options.event.trim() : '';
  const forceAll = Boolean(options?.forceAll);
  const base = typeof options?.base === 'string' ? options.base.trim() : '';
  const head = typeof options?.head === 'string' ? options.head.trim() : '';
  const root = options?.root ? resolve(options.root) : DEFAULT_ROOT;

  if (forceAll) {
    return {
      ...failClosedSelection(event, true),
      event,
      reason: 'force-all',
      fallback: false,
      changedFiles: [],
    };
  }

  if (!VALID_EVENTS.includes(event)) {
    return {
      ...failClosedSelection(event, false),
      event,
      reason: 'unknown-event',
      fallback: true,
      changedFiles: [],
      error: `unrecognized event: ${JSON.stringify(event)}`,
    };
  }

  if (event === 'schedule') {
    return {
      run_fast: true,
      run_engine_tests: true,
      run_engine_sims: true,
      run_app_macos: true,
      run_blood_macos: true,
      run_blood_linux: true,
      event,
      reason: 'schedule',
      fallback: false,
      changedFiles: [],
    };
  }

  if (!base || ZERO_SHA_PATTERN.test(base)) {
    return {
      ...failClosedSelection(event, false),
      event,
      reason: 'missing-or-zero-base',
      fallback: true,
      changedFiles: [],
      error: `missing or all-zero base commit: ${JSON.stringify(base)}`,
    };
  }

  if (!head || ZERO_SHA_PATTERN.test(head)) {
    return {
      ...failClosedSelection(event, false),
      event,
      reason: 'missing-or-zero-head',
      fallback: true,
      changedFiles: [],
      error: `missing or all-zero head commit: ${JSON.stringify(head)}`,
    };
  }

  if (!isSafeGitRef(base) || !isSafeGitRef(head)) {
    return {
      ...failClosedSelection(event, false),
      event,
      reason: 'invalid-git-ref',
      fallback: true,
      changedFiles: [],
      error: `invalid git ref: base=${JSON.stringify(base)} head=${JSON.stringify(head)}`,
    };
  }

  try {
    const changedFiles = getChangedFiles(root, base, head, options?.env);
    const selection = classifyChangedFiles(changedFiles, event, { forceAll: false });
    return {
      ...selection,
      event,
      reason: 'diff',
      fallback: false,
      changedFiles,
    };
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    return {
      ...failClosedSelection(event, false),
      event,
      reason: 'git-diff-failed',
      fallback: true,
      changedFiles: [],
      error: message,
    };
  }
}

/**
 * Formats job selection flags as `key=value` lines suitable for `$GITHUB_OUTPUT`.
 * @param {JobSelection} selection
 * @returns {string}
 */
export function formatGithubOutput(selection) {
  return [
    `run_fast=${selection.run_fast ? 'true' : 'false'}`,
    `run_engine_tests=${selection.run_engine_tests ? 'true' : 'false'}`,
    `run_engine_sims=${selection.run_engine_sims ? 'true' : 'false'}`,
    `run_app_macos=${selection.run_app_macos ? 'true' : 'false'}`,
    `run_blood_macos=${selection.run_blood_macos ? 'true' : 'false'}`,
    `run_blood_linux=${selection.run_blood_linux ? 'true' : 'false'}`,
  ].join('\n') + '\n';
}

/**
 * @typedef {{
 *   event: string,
 *   base: string,
 *   head: string,
 *   root: string,
 *   githubOutput: string | null,
 *   forceAll: boolean,
 *   json: boolean,
 *   help: boolean,
 * }} CliArgs
 */

/**
 * Parses CLI arguments. Throws on unknown flags or missing required values.
 * @param {readonly string[]} argv
 * @returns {CliArgs}
 */
export function parseCliArgs(argv) {
  /** @type {CliArgs} */
  const parsed = {
    event: '',
    base: '',
    head: '',
    root: DEFAULT_ROOT,
    githubOutput: null,
    forceAll: false,
    json: false,
    help: false,
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--help' || arg === '-h') {
      parsed.help = true;
    } else if (arg === '--force-all') {
      parsed.forceAll = true;
    } else if (arg === '--json') {
      parsed.json = true;
    } else if (arg === '--event') {
      if (i + 1 >= argv.length) throw new Error('--event requires a value');
      parsed.event = argv[++i];
    } else if (arg === '--base') {
      if (i + 1 >= argv.length) throw new Error('--base requires a value');
      parsed.base = argv[++i];
    } else if (arg === '--head') {
      if (i + 1 >= argv.length) throw new Error('--head requires a value');
      parsed.head = argv[++i];
    } else if (arg === '--root') {
      if (i + 1 >= argv.length) throw new Error('--root requires a value');
      parsed.root = resolve(argv[++i]);
    } else if (arg === '--github-output') {
      if (i + 1 >= argv.length) throw new Error('--github-output requires a value');
      parsed.githubOutput = argv[++i];
    } else {
      throw new Error(`unknown argument: ${arg}`);
    }
  }

  return parsed;
}

const USAGE = `Usage: ci-router.mjs --event <push|pull_request|schedule|workflow_dispatch> --base <sha> --head <sha> [--root <dir>] [--github-output <path>] [--force-all] [--json]`;

/** @param {readonly string[]} argv */
function main(argv) {
  let args;
  try {
    args = parseCliArgs(argv);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    process.stderr.write(`ci-router: ${msg}\n${USAGE}\n`);
    process.exit(2);
  }

  if (args.help) {
    process.stdout.write(`${USAGE}\n`);
    return;
  }

  const decision = decideCiJobs({
    event: args.event,
    base: args.base,
    head: args.head,
    root: args.root,
    forceAll: args.forceAll,
  });

  if (args.githubOutput) {
    appendFileSync(args.githubOutput, formatGithubOutput(decision), 'utf8');
  }

  if (args.json) {
    process.stdout.write(`${JSON.stringify(decision, null, 2)}\n`);
    return;
  }

  process.stdout.write(
    `ci-router: event=${decision.event || '<empty>'} reason=${decision.reason} fallback=${decision.fallback} files=${decision.changedFiles.length}\n`,
  );
  if (decision.error) {
    process.stderr.write(`ci-router: fail-closed (${decision.reason}): ${decision.error}\n`);
  }
  process.stdout.write(formatGithubOutput(decision));
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2));
}
