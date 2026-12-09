#!/usr/bin/env node
// Verifies that every `file::test_name` check reference in `plan/` (properties, feature scenarios,
// and root stage scenarios in `plan/scenarios.json`) points to an existing, uncommented test
// declaration in the repository, and—when `--manifest <path>` is given—that every referenced test
// and every scenario `then[].id` clause (plus `contrast_checked` on `failure` scenarios) actually
// executed and passed.
//
// It also refuses a scenario bound to a test that cannot reach what the scenario says it
// exercises: a `helper`, `guest` or `boundary` scenario bound to the engine's mock tests or the
// app's fake engine, and a `guest` scenario bound to the app's unit tests. A `guest` scenario of a
// built feature or of a stage is bound to the real-VM acceptance runner under
// `engine/test/acceptance/`; the ones built before that rule are listed in `GUEST_QUARANTINE`,
// which only shrinks: a new one outside the runner fails, and so does a listed one that no longer
// needs its place.

import { readFileSync, realpathSync, statSync } from 'node:fs';
import { extname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseAt } from '../plan/model/names.js';
import { loadDir, parsePlan } from '../plan/read/index.js';

/** @typedef {{ source: string, at: string, message: string, fix: string }} VerificationError */
/**
 * @typedef {{
 *   source: string,
 *   at: string,
 *   file: string,
 *   test: string,
 *   kind: 'property' | 'use' | 'failure',
 *   clauses: string[],
 *   scenario?: { key: string, surfaces: string[], builtOrStage: boolean },
 * }} CheckRef
 */

/** The surfaces whose scenario the engine's mock tests and the app's fake engine never reach. */
export const REAL_STACK_SURFACES = Object.freeze(['helper', 'guest', 'boundary']);

/**
 * Test files that run against a stand-in for the helper and the computer (the engine's
 * `MockDriver`, the app's `FakeEngine`, or no engine at all), never the real ones. A file that
 * drives the helper's real code beside a stand-in, like `engine/test/record_stream_test.zig` with
 * the helper's record link, or that checks the app's words for the boundary against the engine's
 * contract, like `app/Tests/RavineAppTests/UIContractParityTests.swift`, is not listed.
 */
export const MOCK_ONLY_FILES = Object.freeze([
  'engine/src/core_test.zig',
  'engine/test/engine_test.zig',
  'engine/test/command_test.zig',
  'engine/test/record_reads_test.zig',
  'app/Tests/RavineAppTests/FakeEngine.swift',
  'app/Tests/RavineAppTests/StoreStateMachineTests.swift',
  'app/Tests/RavineAppTests/HistoryBuildTests.swift',
  'app/Tests/RavineAppTests/HostReadingTests.swift',
  'app/Tests/RavineAppTests/AppTracerTests.swift',
  'app/Tests/RavineAppTests/UIStateMachineTests.swift',
]);

/** The app's unit tests: none of them starts a computer, so none binds a `guest` scenario. */
export const APP_UNIT_TESTS_DIR = 'app/Tests/RavineAppTests/';

/** Where a `guest` scenario of a built feature or a stage is bound: the real-VM acceptance runner. */
export const ACCEPTANCE_DIR = 'engine/test/acceptance/';

/**
 * The `guest` scenarios of built features bound outside `ACCEPTANCE_DIR` when that rule came,
 * as `<feature>/<scenario>`. Each leaves the list when its scenario moves to the runner; the list
 * never grows.
 */
export const GUEST_QUARANTINE = Object.freeze([
  'computers-linux-main-on-a-mac/vm-boots-locked-down-without-host-shares',
  'computers-linux-main-on-a-mac/vm-setup-prepares-base-disk-and-pins-ssh',
  'processes-in-the-record/processes-drain-final-ring-reports-on-vm-exit',
  'processes-in-the-record/processes-emit-exit-code-and-structured-rename-reports',
  'processes-in-the-record/processes-file-report-flood-never-crowds-out-lifecycle',
  'secrets-held-outside/secrets-expose-only-fixed-width-placeholder-to-guest-env',
  'sign-in-from-a-computer/signin-bindfirst-holds-port-before-browser-opens',
  'sign-in-from-a-computer/signin-forwards-single-callback-to-guest',
  'sign-in-from-a-computer/signin-refuses-mismatched-state-callback',
]);

/** @param {string} text */
function escapeRegExp(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/**
 * Strips line comments (`// ...`) and block comments (`/* ... *\/`) while preserving string
 * literals so a commented-out test declaration never satisfies a check reference.
 * @param {string} source
 */
export function stripComments(source) {
  let out = '';
  let i = 0;
  let quote = '';
  let blockDepth = 0;
  while (i < source.length) {
    const ch = source[i];
    const next = source[i + 1];
    if (blockDepth > 0) {
      if (ch === '/' && next === '*') {
        blockDepth += 1;
        i += 2;
      } else if (ch === '*' && next === '/') {
        blockDepth -= 1;
        out += ' ';
        i += 2;
      } else {
        if (ch === '\n') out += '\n';
        i += 1;
      }
      continue;
    }
    if (quote) {
      out += ch;
      if (ch === '\\' && next !== undefined) {
        out += next;
        i += 2;
        continue;
      }
      if (ch === quote) quote = '';
      i += 1;
      continue;
    }
    if (ch === '/' && next === '/') {
      while (i < source.length && source[i] !== '\n') i += 1;
      continue;
    }
    if (ch === '/' && next === '*') {
      blockDepth = 1;
      i += 2;
      continue;
    }
    if (ch === '"' || ch === '\'' || ch === '`') {
      quote = ch;
      out += ch;
      i += 1;
      continue;
    }
    out += ch;
    i += 1;
  }
  return out;
}

/**
 * Checks whether `source` (with comments stripped) declares a test named `testName` in `filePath`.
 * @param {string} filePath @param {string} source @param {string} testName @param {string} fullAt
 */
export function hasTestDeclaration(filePath, source, testName, fullAt) {
  const clean = stripComments(source);
  const ext = extname(filePath);
  const esc = escapeRegExp(testName);
  const escFull = escapeRegExp(fullAt);
  if (ext === '.zig') {
    const zigTest = new RegExp(`\\btest\\s+"${esc}"`);
    const zigSpec = new RegExp(`\\.name\\s*=\\s*"${esc}"`);
    const zigRun = new RegExp(`ScenarioRun\\.init\\s*\\(\\s*"${escFull}"`);
    return zigTest.test(clean) || zigSpec.test(clean) || zigRun.test(clean);
  }
  if (ext === '.swift') {
    const swiftAttr = new RegExp(`@Test\\s*\\(\\s*"${esc}"`);
    const swiftFunc = new RegExp(`\\bfunc\\s+${esc}\\s*\\(`);
    return swiftAttr.test(clean) || swiftFunc.test(clean);
  }
  if (['.js', '.mjs', '.cjs', '.ts', '.tsx', '.mts'].includes(ext)) {
    const jsTest = new RegExp(`\\b(?:test|it)\\s*\\(\\s*['"\`]${esc}['"\`]`);
    return jsTest.test(clean);
  }
  return new RegExp(`"${esc}"|'${esc}'`).test(clean);
}

/** @param {any} scenario @returns {string[]} */
function surfacesOf(scenario) {
  return Array.isArray(scenario.surfaces) ? scenario.surfaces.filter((x) => typeof x === 'string') : [];
}

/** @param {any} entry */
function isBuilt(entry) {
  return typeof entry.built === 'string' ? entry.built.trim() !== '' : Boolean(entry.built);
}

/**
 * Refuses scenario bindings that cannot reach the surfaces their scenario names (see the head of
 * this file), and holds `quarantine` to exactly the `guest` scenarios of built features bound
 * outside `ACCEPTANCE_DIR`.
 * @param {CheckRef[]} refs
 * @param {readonly string[]} [quarantine]
 * @returns {VerificationError[]}
 */
export function verifyScenarioBindings(refs, quarantine = GUEST_QUARANTINE) {
  /** @type {VerificationError[]} */
  const errors = [];
  const listed = new Set(quarantine);
  /** @type {Set<string>} */
  const held = new Set();
  for (const ref of refs) {
    if (!ref.scenario) continue;
    const { key, surfaces, builtOrStage } = ref.scenario;
    const real = surfaces.filter((x) => REAL_STACK_SURFACES.includes(x));
    if (real.length > 0 && MOCK_ONLY_FILES.includes(ref.file)) {
      errors.push({
        source: ref.source,
        at: ref.at,
        message: `a scenario on ${real.join(', ')} is bound to ${ref.file}, which runs against a stand-in and never reaches them`,
        fix: 'bind the scenario to a test that runs the real helper, computer or boundary',
      });
      continue;
    }
    if (!surfaces.includes('guest')) continue;
    if (ref.file.startsWith(APP_UNIT_TESTS_DIR)) {
      errors.push({
        source: ref.source,
        at: ref.at,
        message: `a guest scenario is bound to the app's unit tests (${ref.file}), which start no computer`,
        fix: `bind it to the real-VM acceptance runner under ${ACCEPTANCE_DIR}`,
      });
      continue;
    }
    if (!builtOrStage || ref.file.startsWith(ACCEPTANCE_DIR)) continue;
    if (listed.has(key)) {
      held.add(key);
      continue;
    }
    errors.push({
      source: ref.source,
      at: ref.at,
      message: `a guest scenario of a built feature or a stage is bound outside ${ACCEPTANCE_DIR}`,
      fix: `bind it to the real-VM acceptance runner under ${ACCEPTANCE_DIR}; the quarantine in tools/ci/verify-checks.mjs never grows`,
    });
  }
  for (const key of listed) {
    if (held.has(key)) continue;
    errors.push({
      source: 'tools/ci/verify-checks.mjs (GUEST_QUARANTINE)',
      at: key,
      message: `"${key}" is quarantined but is no longer a built feature's guest scenario bound outside ${ACCEPTANCE_DIR}`,
      fix: `remove "${key}" from GUEST_QUARANTINE`,
    });
  }
  return errors;
}

/**
 * Extracts all `file::test_name` check references from a parsed plan object.
 * @param {any} plan @returns {CheckRef[]}
 */
export function extractCheckRefs(plan) {
  /** @type {CheckRef[]} */
  const refs = [];
  for (const prop of plan.properties ?? []) {
    const source = prop.part ? `plan/${prop.part}/properties.json (${prop.id})` : `plan/properties.json (${prop.id})`;
    for (const raw of Array.isArray(prop.at) ? prop.at : []) {
      if (typeof raw !== 'string') continue;
      const parsed = parseAt(raw);
      if ('error' in parsed || parsed.test === null) continue;
      refs.push({ source, at: raw, file: parsed.path, test: parsed.test, kind: 'property', clauses: [] });
    }
  }
  for (const entry of Object.values(plan.entries ?? {})) {
    if (entry.kind !== 'feature' || !Array.isArray(entry.scenarios)) continue;
    const file = entry.part ? `plan/${entry.part}/features/${entry.id}.json` : `plan/features/${entry.id}.json`;
    for (const s of entry.scenarios) {
      if (!s || typeof s !== 'object' || typeof s.at !== 'string') continue;
      const parsed = parseAt(s.at);
      if ('error' in parsed || parsed.test === null) continue;
      const clauses = Array.isArray(s.then) ? s.then.map((c) => c?.id).filter((id) => typeof id === 'string') : [];
      refs.push({
        source: `${file} (${s.id})`,
        at: s.at,
        file: parsed.path,
        test: parsed.test,
        kind: s.kind === 'failure' ? 'failure' : 'use',
        clauses,
        scenario: { key: `${entry.id}/${s.id}`, surfaces: surfacesOf(s), builtOrStage: isBuilt(entry) },
      });
    }
  }
  for (const s of plan.scenarios ?? []) {
    if (!s || typeof s !== 'object' || typeof s.at !== 'string') continue;
    const parsed = parseAt(s.at);
    if ('error' in parsed || parsed.test === null) continue;
    const clauses = Array.isArray(s.then) ? s.then.map((c) => c?.id).filter((id) => typeof id === 'string') : [];
    refs.push({
      source: `plan/scenarios.json (${s.id})`,
      at: s.at,
      file: parsed.path,
      test: parsed.test,
      kind: s.kind === 'failure' ? 'failure' : 'use',
      clauses,
      scenario: { key: `${s.stage ?? 'stage'}/${s.id}`, surfaces: surfacesOf(s), builtOrStage: true },
    });
  }
  return refs;
}

/**
 * Parses an `executed-checks.jsonl` manifest into a map keyed by `at`.
 * @param {string} text
 * @returns {{ entries: Map<string, { passed: boolean, contrast_checked: boolean, clauses: Set<string> }>, errors: VerificationError[] }}
 */
export function parseManifest(text) {
  /** @type {Map<string, { passed: boolean, contrast_checked: boolean, clauses: Set<string> }>} */
  const entries = new Map();
  /** @type {VerificationError[]} */
  const errors = [];
  const lines = text.split(/\r?\n/);
  lines.forEach((line, idx) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    let obj;
    try {
      obj = JSON.parse(trimmed);
    } catch (err) {
      errors.push({
        source: `manifest:${idx + 1}`,
        at: '-',
        message: `invalid JSON in checks manifest (${/** @type {Error} */ (err).message})`,
        fix: 'emit one valid JSON object per line from the test harness',
      });
      return;
    }
    if (!obj || typeof obj !== 'object' || typeof obj.at !== 'string' || typeof obj.passed !== 'boolean') {
      errors.push({
        source: `manifest:${idx + 1}`,
        at: '-',
        message: 'manifest line must have string "at" and boolean "passed"',
        fix: 'emit {"at":"<file>::<test>","passed":true,"clauses":[...]}',
      });
      return;
    }
    const clauses = new Set(Array.isArray(obj.clauses) ? obj.clauses.filter((c) => typeof c === 'string') : []);
    entries.set(obj.at, {
      passed: obj.passed,
      contrast_checked: obj.contrast_checked === true,
      clauses,
    });
  });
  return { entries, errors };
}

/**
 * Verifies every `file::test_name` reference in `plan` against files under `repoRoot`,
 * and optionally against an executed-checks manifest text. When `manifestScope` is given,
 * manifest execution/clause verification applies to references whose file equals or sits under
 * `manifestScope` (failing loudly if zero references match the scope), while static declaration
 * verification still covers every reference in the plan.
 * @param {string} repoRoot
 * @param {any} plan
 * `quarantine` replaces `GUEST_QUARANTINE`, for tests.
 * @param {{ manifestText?: string, manifestScope?: string, quarantine?: readonly string[] }} [options]
 * @returns {{ ok: boolean, checked: number, errors: VerificationError[] }}
 */
export function verifyChecks(repoRoot, plan, options = {}) {
  const top = realpathSync(repoRoot);
  const refs = extractCheckRefs(plan);
  /** @type {VerificationError[]} */
  const errors = verifyScenarioBindings(refs, options.quarantine);
  /** @type {Map<string, string | null>} */
  const fileCache = new Map();

  for (const ref of refs) {
    let content = fileCache.get(ref.file);
    if (content === undefined) {
      try {
        const real = realpathSync(join(top, ref.file));
        if (!real.startsWith(top + sep) || !statSync(real).isFile()) {
          content = null;
        } else {
          content = readFileSync(real, 'utf8');
        }
      } catch {
        content = null;
      }
      fileCache.set(ref.file, content);
    }
    if (content === null) {
      errors.push({
        source: ref.source,
        at: ref.at,
        message: `target file "${ref.file}" does not exist as a regular file inside the repository`,
        fix: `create ${ref.file} or update at to an existing repository test file`,
      });
      continue;
    }
    if (!hasTestDeclaration(ref.file, content, ref.test, ref.at)) {
      errors.push({
        source: ref.source,
        at: ref.at,
        message: `no uncommented test named "${ref.test}" found in ${ref.file}`,
        fix: `declare an active test "${ref.test}" in ${ref.file} or update the at reference`,
      });
    }
  }

  if (options.manifestText !== undefined) {
    const parsed = parseManifest(options.manifestText);
    errors.push(...parsed.errors);
    const scope = options.manifestScope?.replace(/\/+$/, '');
    const manifestRefs = scope
      ? refs.filter((ref) => ref.file === scope || ref.file.startsWith(`${scope}/`))
      : refs;
    if (scope && manifestRefs.length === 0) {
      errors.push({
        source: 'manifest',
        at: scope,
        message: `manifest scope "${scope}" matched zero check references in plan/`,
        fix: 'pass a valid repository file or directory prefix referenced by plan/ at fields',
      });
    }
    for (const ref of manifestRefs) {
      const rec = parsed.entries.get(ref.at);
      if (!rec) {
        errors.push({
          source: ref.source,
          at: ref.at,
          message: `test "${ref.at}" did not run in the checks manifest`,
          fix: 'run the test suite with RAVINE_CHECKS_MANIFEST enabled so every contract test records execution',
        });
        continue;
      }
      if (!rec.passed) {
        errors.push({
          source: ref.source,
          at: ref.at,
          message: `test "${ref.at}" failed in the checks manifest`,
          fix: 'fix the failing test and re-run the suite',
        });
      }
      for (const cid of ref.clauses) {
        if (!rec.clauses.has(cid)) {
          errors.push({
            source: ref.source,
            at: ref.at,
            message: `scenario clause "${cid}" was not verified by "${ref.at}"`,
            fix: `assert and record clause "${cid}" in ${ref.file}`,
          });
        }
      }
      if (ref.kind === 'failure' && !rec.contrast_checked) {
        errors.push({
          source: ref.source,
          at: ref.at,
          message: `failure scenario "${ref.at}" did not verify its non-vacuous contrast`,
          fix: `exercise and record contrast via recordContrast(true) in ${ref.file}`,
        });
      }
    }
  }

  return { ok: errors.length === 0, checked: refs.length, errors };
}

function cli(argv) {
  let root = resolve(fileURLToPath(new URL('../..', import.meta.url)));
  /** @type {string | undefined} */
  let manifestPath;
  /** @type {string | undefined} */
  let manifestScope;
  let jsonOut = false;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--root') root = resolve(argv[++i] ?? '');
    else if (arg === '--manifest') manifestPath = argv[++i];
    else if (arg === '--manifest-scope') manifestScope = argv[++i];
    else if (arg === '--json') jsonOut = true;
    else {
      process.stderr.write(`usage: verify-checks.mjs [--root <dir>] [--manifest <file>] [--manifest-scope <path>] [--json]\n`);
      return 2;
    }
  }

  const files = loadDir(join(root, 'plan'));
  const { plan, problems } = parsePlan(files);
  if (problems.length) {
    for (const p of problems) process.stderr.write(`${p.file}: ${p.field}: ${p.message}\n`);
    return 1;
  }
  const manifestText = manifestPath !== undefined ? readFileSync(manifestPath, 'utf8') : undefined;
  const result = verifyChecks(root, plan, { manifestText, manifestScope });
  if (jsonOut) {
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
  } else if (result.ok) {
    process.stdout.write(`verify-checks: ok (${result.checked} test reference${result.checked === 1 ? '' : 's'} verified${manifestPath ? ' + manifest' : ''})\n`);
  } else {
    for (const e of result.errors) {
      process.stderr.write(`${e.source}: ${e.at}: ${e.message}. Fix: ${e.fix}\n`);
    }
    process.stderr.write(`verify-checks: ${result.errors.length} error${result.errors.length === 1 ? '' : 's'}\n`);
  }
  return result.ok ? 0 : 1;
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  process.exit(cli(process.argv.slice(2)));
}
