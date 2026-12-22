#!/usr/bin/env node
// Verifies that every `file::test_name` check reference in `plan/` (properties, feature scenarios,
// and root stage scenarios in `plan/scenarios.json`) points to an existing, uncommented test
// declaration in the repository, and—when `--manifest <path>` is given—that every referenced test
// and every scenario `then[].id` clause (plus `contrast_checked` on `failure` scenarios) actually
// executed and passed.
//
// Also enforces real-stack bindings for `helper`, `guest`, and `boundary` scenarios, and holds
// `GUEST_QUARANTINE` to only pre-existing built-feature `guest` scenarios outside `ACCEPTANCE_DIR`.

import { readFileSync, realpathSync, statSync } from 'node:fs';
import { extname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseAt } from '../plan/model/names.js';
import { loadDir, parsePlan } from '../plan/read/index.js';

/** @typedef {{ source: string, at: string, message: string, fix: string }} VerificationError */
/**
 * @typedef {{
 *   source: string, at: string, file: string, test: string,
 *   kind: 'property' | 'use' | 'failure', clauses: string[],
 *   scenario?: { key: string, surfaces: string[], builtOrStage: boolean },
 * }} CheckRef
 */

export const REAL_STACK_SURFACES = Object.freeze(['helper', 'guest', 'boundary']);

export const REAL_STACK_PREFIXES = Object.freeze([
  'engine/test/acceptance/',
  'engine/src/helper/',
  'engine/src/ssh/',
]);

export const REAL_STACK_FILES = Object.freeze([
  'engine/src/drivers/helper.zig',
  'engine/src/drivers/helper_test.zig',
  'engine/test/driver_contract_test.zig',
  'engine/test/record_stream_test.zig',
  'engine/test/persistence_test.zig',
]);

export const BOUNDARY_CONTRACT_FILES = Object.freeze([
  'app/Tests/RavineAppTests/UIContractParityTests.swift',
]);

/** @param {string} file @param {string[]} realSurfaces @returns {boolean} */
export function isRealStackFile(file, realSurfaces) {
  if (REAL_STACK_PREFIXES.some((prefix) => file.startsWith(prefix))) return true;
  if (REAL_STACK_FILES.includes(file)) return true;
  return BOUNDARY_CONTRACT_FILES.includes(file) && realSurfaces.every((s) => s === 'boundary');
}

export const APP_UNIT_TESTS_DIR = 'app/Tests/RavineAppTests/';
export const ACCEPTANCE_DIR = 'engine/test/acceptance/';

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
const escapeRegExp = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/**
 * Strips comments while preserving string literals using span slicing.
 * When `ext === '.zig'`, uses Zig lexical rules (`//` to `\n`, `\\` multiline string lines to `\n`,
 * `"..."`, single-line `'...'`; no `/* *\/` block comments or backticks).
 * @param {string} source @param {string} [ext]
 */
export function stripComments(source, ext = '') {
  const isZig = ext === '.zig';
  const n = source.length;
  /** @type {string[]} */
  const chunks = [];
  let segStart = 0;
  let i = 0;

  while (i < n) {
    const ch = source.charCodeAt(i);
    if (ch === 47) { // '/'
      const next = source.charCodeAt(i + 1);
      if (next === 47) {
        if (i > segStart) chunks.push(source.slice(segStart, i));
        i += 2;
        while (i < n && source.charCodeAt(i) !== 10) i += 1;
        segStart = i;
        continue;
      }
      if (!isZig && next === 42) { // '/*'
        if (i > segStart) chunks.push(source.slice(segStart, i));
        i += 2;
        let depth = 1;
        while (i < n && depth > 0) {
          const c = source.charCodeAt(i);
          if (c === 47 && source.charCodeAt(i + 1) === 42) {
            depth += 1;
            i += 2;
          } else if (c === 42 && source.charCodeAt(i + 1) === 47) {
            depth -= 1;
            if (depth === 0) chunks.push(' ');
            i += 2;
          } else {
            if (c === 10) chunks.push('\n');
            i += 1;
          }
        }
        segStart = i;
        continue;
      }
      i += 1;
      continue;
    }
    if (isZig && ch === 92 && source.charCodeAt(i + 1) === 92) { // '\\'
      i += 2;
      while (i < n && source.charCodeAt(i) !== 10) i += 1;
      continue;
    }
    if (ch === 34 || ch === 39 || (!isZig && ch === 96)) { // '"', "'", '`'
      const quote = ch;
      i += 1;
      while (i < n) {
        const c = source.charCodeAt(i);
        if (c === 92) {
          if (isZig && source.charCodeAt(i + 1) === 10) {
            i += 1;
            break;
          }
          i += 2;
          continue;
        }
        if (c === quote) {
          i += 1;
          break;
        }
        if (isZig && c === 10) break;
        i += 1;
      }
      continue;
    }
    i += 1;
  }
  if (segStart === 0) return source;
  if (segStart < n) chunks.push(source.slice(segStart, n));
  return chunks.join('');
}

const JS_EXTS = new Set(['.js', '.mjs', '.cjs', '.ts', '.tsx', '.mts']);

// `@Test`, its arguments (parentheses to three deep), then only attributes and modifiers up to
// `func`.
const SWIFT_ARGS = String.raw`(?:\s*\((?:[^()]|\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\))*\))?`;
const SWIFT_TEST_UP_TO_FUNC = String.raw`@Test\b${SWIFT_ARGS}(?:\s+(?:@\w+${SWIFT_ARGS}|public|private|internal|fileprivate|static|final|nonisolated|mutating|override))*\s+func\s+`;

/**
 * Whether Swift source declares a test a runner runs: one named by `@Test("...")`, a function
 * under `@Test`, or a `test...` method beside an `XCTestCase`.
 * @param {string} clean @param {string} esc the test's name, escaped for a RegExp @param {string} testName
 */
function hasSwiftTest(clean, esc, testName) {
  if (new RegExp(`@Test\\s*\\(\\s*"${esc}"`).test(clean)) return true;
  // A string among the arguments may hold a parenthesis.
  const noStrings = clean.replace(/"(?:\\.|[^"\\\n])*"/g, '""');
  if (new RegExp(`${SWIFT_TEST_UP_TO_FUNC}${esc}\\s*[(<]`).test(noStrings)) return true;
  return testName.startsWith('test') && /\bXCTestCase\b/.test(noStrings) && new RegExp(`\\bfunc\\s+${esc}\\s*\\(`).test(noStrings);
}

/** @param {string} ext @param {string} clean @param {string} testName @param {string} fullAt */
function hasCleanTestDeclaration(ext, clean, testName, fullAt) {
  const esc = escapeRegExp(testName);
  if (ext === '.zig') {
    const escFull = escapeRegExp(fullAt);
    return (
      new RegExp(`\\btest\\s+"${esc}"`).test(clean) ||
      new RegExp(`\\.name\\s*=\\s*"${esc}"`).test(clean) ||
      new RegExp(`ScenarioRun\\.init\\s*\\(\\s*"${escFull}"`).test(clean)
    );
  }
  if (ext === '.swift') {
    return hasSwiftTest(clean, esc, testName);
  }
  if (JS_EXTS.has(ext)) {
    return new RegExp(`\\b(?:test|it)\\s*\\(\\s*['"\`]${esc}['"\`]`).test(clean);
  }
  return new RegExp(`"${esc}"|'${esc}'`).test(clean);
}

/**
 * Checks whether `source` (with comments stripped) declares a test named `testName` in `filePath`.
 * @param {string} filePath @param {string} source @param {string} testName @param {string} fullAt
 */
export function hasTestDeclaration(filePath, source, testName, fullAt) {
  const ext = extname(filePath);
  return hasCleanTestDeclaration(ext, stripComments(source, ext), testName, fullAt);
}

/** @param {any} scenario @returns {string[]} */
const surfacesOf = (scenario) =>
  Array.isArray(scenario.surfaces) ? scenario.surfaces.filter((x) => typeof x === 'string') : [];

/** @param {any} entry */
const isBuilt = (entry) => (typeof entry.built === 'string' ? entry.built.trim() !== '' : Boolean(entry.built));

/**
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
    if (real.length > 0 && !isRealStackFile(ref.file, real)) {
      if (surfaces.includes('guest') && ref.file.startsWith(APP_UNIT_TESTS_DIR)) {
        errors.push({
          source: ref.source, at: ref.at,
          message: `a guest scenario is bound to the app's unit tests (${ref.file}), which start no computer`,
          fix: `bind it to the real-VM acceptance runner under ${ACCEPTANCE_DIR}`,
        });
      } else {
        errors.push({
          source: ref.source, at: ref.at,
          message: `a scenario on ${real.join(', ')} is bound to ${ref.file}, which is not a real-stack test suite`,
          fix: 'bind the scenario to a test that runs the real helper, computer or boundary',
        });
      }
      continue;
    }
    if (!surfaces.includes('guest') || !builtOrStage || ref.file.startsWith(ACCEPTANCE_DIR)) continue;
    if (listed.has(key)) {
      held.add(key);
      continue;
    }
    errors.push({
      source: ref.source, at: ref.at,
      message: `a guest scenario of a built feature or a stage is bound outside ${ACCEPTANCE_DIR}`,
      fix: `bind it to the real-VM acceptance runner under ${ACCEPTANCE_DIR}; the quarantine in tools/ci/verify-checks.mjs never grows`,
    });
  }
  for (const key of listed) {
    if (!held.has(key)) {
      errors.push({
        source: 'tools/ci/verify-checks.mjs (GUEST_QUARANTINE)', at: key,
        message: `"${key}" is quarantined but is no longer a built feature's guest scenario bound outside ${ACCEPTANCE_DIR}`,
        fix: `remove "${key}" from GUEST_QUARANTINE`,
      });
    }
  }
  return errors;
}

/** @param {any} plan @returns {CheckRef[]} */
export function extractCheckRefs(plan) {
  /** @type {CheckRef[]} */
  const refs = [];
  const pushScenario = (/** @type {any} */ s, /** @type {string} */ source, /** @type {string} */ key, /** @type {boolean} */ builtOrStage) => {
    if (!s || typeof s !== 'object' || typeof s.at !== 'string') return;
    const parsed = parseAt(s.at);
    if ('error' in parsed || parsed.test === null) return;
    const clauses = Array.isArray(s.then) ? s.then.map((c) => c?.id).filter((id) => typeof id === 'string') : [];
    refs.push({
      source, at: s.at, file: parsed.path, test: parsed.test,
      kind: s.kind === 'failure' ? 'failure' : 'use', clauses,
      scenario: { key, surfaces: surfacesOf(s), builtOrStage },
    });
  };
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
    const built = isBuilt(entry);
    for (const s of entry.scenarios) pushScenario(s, `${file} (${s?.id})`, `${entry.id}/${s?.id}`, built);
  }
  for (const s of plan.scenarios ?? []) {
    pushScenario(s, `plan/scenarios.json (${s?.id})`, `${s?.stage ?? 'stage'}/${s?.id}`, true);
  }
  return refs;
}

/**
 * Parses an `executed-checks.jsonl` manifest into a map keyed by `at`, conservatively merging duplicates.
 * @param {string} text
 * @returns {{ entries: Map<string, { passed: boolean, contrast_checked: boolean, clauses: Set<string> }>, errors: VerificationError[] }}
 */
export function parseManifest(text) {
  /** @type {Map<string, { passed: boolean, contrast_checked: boolean, clauses: Set<string> }>} */
  const entries = new Map();
  /** @type {VerificationError[]} */
  const errors = [];
  text.split(/\r?\n/).forEach((line, idx) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    let obj;
    try {
      obj = JSON.parse(trimmed);
    } catch (err) {
      errors.push({
        source: `manifest:${idx + 1}`, at: '-',
        message: `invalid JSON in checks manifest (${/** @type {Error} */ (err).message})`,
        fix: 'emit one valid JSON object per line from the test harness',
      });
      return;
    }
    if (!obj || typeof obj !== 'object' || typeof obj.at !== 'string' || typeof obj.passed !== 'boolean') {
      errors.push({
        source: `manifest:${idx + 1}`, at: '-',
        message: 'manifest line must have string "at" and boolean "passed"',
        fix: 'emit {"at":"<file>::<test>","passed":true,"clauses":[...]}',
      });
      return;
    }
    const clauses = new Set(Array.isArray(obj.clauses) ? obj.clauses.filter((c) => typeof c === 'string') : []);
    const prev = entries.get(obj.at);
    if (prev) {
      prev.passed = prev.passed && obj.passed;
      prev.contrast_checked = prev.contrast_checked && obj.contrast_checked === true;
      for (const c of prev.clauses) {
        if (!clauses.has(c)) prev.clauses.delete(c);
      }
    } else {
      entries.set(obj.at, { passed: obj.passed, contrast_checked: obj.contrast_checked === true, clauses });
    }
  });
  return { entries, errors };
}

/**
 * @param {string} repoRoot @param {any} plan
 * @param {{ manifestText?: string, manifestScope?: string, quarantine?: readonly string[] }} [options]
 * @returns {{ ok: boolean, checked: number, errors: VerificationError[] }}
 */
export function verifyChecks(repoRoot, plan, options = {}) {
  const top = realpathSync(repoRoot);
  const refs = extractCheckRefs(plan);
  /** @type {VerificationError[]} */
  const errors = verifyScenarioBindings(refs, options.quarantine);
  /** @type {Map<string, { raw: string, clean: string, ext: string } | null>} */
  const fileCache = new Map();

  for (const ref of refs) {
    let cached = fileCache.get(ref.file);
    if (cached === undefined) {
      try {
        const real = realpathSync(join(top, ref.file));
        if (!real.startsWith(top + sep) || !statSync(real).isFile()) {
          cached = null;
        } else {
          const raw = readFileSync(real, 'utf8');
          const ext = extname(ref.file);
          cached = { raw, clean: stripComments(raw, ext), ext };
        }
      } catch {
        cached = null;
      }
      fileCache.set(ref.file, cached);
    }
    if (cached === null) {
      errors.push({
        source: ref.source, at: ref.at,
        message: `target file "${ref.file}" does not exist as a regular file inside the repository`,
        fix: `create ${ref.file} or update at to an existing repository test file`,
      });
      continue;
    }
    if (!hasCleanTestDeclaration(cached.ext, cached.clean, ref.test, ref.at)) {
      errors.push({
        source: ref.source, at: ref.at,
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
        source: 'manifest', at: scope,
        message: `manifest scope "${scope}" matched zero check references in plan/`,
        fix: 'pass a valid repository file or directory prefix referenced by plan/ at fields',
      });
    }
    for (const ref of manifestRefs) {
      const rec = parsed.entries.get(ref.at);
      if (!rec) {
        errors.push({
          source: ref.source, at: ref.at,
          message: `test "${ref.at}" did not run in the checks manifest`,
          fix: 'run the test suite with RAVINE_CHECKS_MANIFEST enabled so every contract test records execution',
        });
        continue;
      }
      if (!rec.passed) {
        errors.push({
          source: ref.source, at: ref.at,
          message: `test "${ref.at}" failed in the checks manifest`,
          fix: 'fix the failing test and re-run the suite',
        });
      }
      for (const cid of ref.clauses) {
        if (!rec.clauses.has(cid)) {
          errors.push({
            source: ref.source, at: ref.at,
            message: `scenario clause "${cid}" was not verified by "${ref.at}"`,
            fix: `assert and record clause "${cid}" in ${ref.file}`,
          });
        }
      }
      if (ref.kind === 'failure' && !rec.contrast_checked) {
        errors.push({
          source: ref.source, at: ref.at,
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
    if (arg === '--root' || arg === '--manifest' || arg === '--manifest-scope') {
      if (i + 1 >= argv.length) {
        process.stderr.write(`error: ${arg} requires a value\n`);
        return 2;
      }
      const val = argv[++i];
      if (arg === '--root') root = resolve(val);
      else if (arg === '--manifest') manifestPath = val;
      else manifestScope = val;
    } else if (arg === '--json') {
      jsonOut = true;
    } else {
      process.stderr.write('usage: verify-checks.mjs [--root <dir>] [--manifest <file>] [--manifest-scope <path>] [--json]\n');
      return 2;
    }
  }

  const files = loadDir(join(root, 'plan'));
  const { plan, problems } = parsePlan(files);
  if (problems.length) {
    for (const p of problems) process.stderr.write(`${p.file}: ${p.field}: ${p.message}\n`);
    return 1;
  }
  /** @type {string | undefined} */
  let manifestText;
  if (manifestPath !== undefined) {
    try {
      manifestText = readFileSync(manifestPath, 'utf8');
    } catch (err) {
      process.stderr.write(`verify-checks: failed to read manifest "${manifestPath}": ${err instanceof Error ? err.message : String(err)}\n`);
      return 1;
    }
  }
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
