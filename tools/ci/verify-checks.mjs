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

const JS_EXTS = new Set(['.js', '.mjs', '.cjs', '.ts', '.tsx', '.mts']);
const SUPPORTED_TEST_EXTS = new Set(['.zig', '.swift', ...JS_EXTS]);

const JS_REGEX_PRECEDING_KEYWORDS = new Set([
  'return', 'throw', 'case', 'delete', 'void', 'typeof', 'yield', 'await',
  'in', 'instanceof', 'of', 'new', 'else', 'do',
]);

const JS_CONTROL_PAREN_KEYWORDS = new Set(['if', 'while', 'for', 'with']);

/** @param {number} c */
const isIdentStart = (c) =>
  (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 36;
/** @param {number} c */
const isIdentPart = (c) => isIdentStart(c) || (c >= 48 && c <= 57);
/** @param {number} c */
const isAsciiAlpha = (c) => (c >= 65 && c <= 90) || (c >= 97 && c <= 122);

/**
 * Single-pass lexical scanner that strips comments and blanks string-literal (and JS/TS regex
 * literal) interiors (including Swift `"""` / `#"..."#` / nested `\(...)` with comments/raw
 * strings, and Zig `\\` multiline strings), returning:
 * - `blanked`: code with comments removed and every string/regex interior blanked (preserving newlines);
 * - `tokenized`: code with comments removed and each simple single-line string literal replaced
 *   by a `\0S<idx>\0` sentinel (and multiline/raw/interpolated strings replaced by `\0M\0`, regex
 *   literals by `\0R\0`);
 * - `strings`: array of `{ quote, content }` for each `\0S<idx>\0` sentinel.
 * @param {string} source @param {string} [ext]
 * @returns {{ blanked: string, tokenized: string, strings: { quote: string, content: string }[] }}
 */
function scanSource(source, ext = '') {
  const isZig = ext === '.zig';
  const isSwift = ext === '.swift';
  const isJs = !isZig && !isSwift;
  const n = source.length;
  /** @type {string[]} */
  const blanked = [];
  /** @type {string[]} */
  const tokenized = [];
  /** @type {{ quote: string, content: string }[]} */
  const strings = [];
  let segStart = 0;
  let i = 0;
  /** @returns {{ canRegex: boolean, afterControlKw: boolean, parenCanRegex: boolean[] }} */
  const makeJsState = () => ({ canRegex: true, afterControlKw: false, parenCanRegex: [] });
  const jsState = makeJsState();

  const flush = (end) => {
    if (end > segStart) {
      const piece = source.slice(segStart, end);
      blanked.push(piece);
      tokenized.push(piece);
    }
  };

  /** Count consecutive '#' starting at `pos`. */
  const countHashes = (pos) => {
    let k = pos;
    while (k < n && source.charCodeAt(k) === 35) k += 1;
    return k - pos;
  };

  /** Skip a nested Swift `/* ... *\/` block comment starting right after `/*`. */
  const skipSwiftBlockComment = (start) => {
    let pos = start;
    let depth = 1;
    let nl = '';
    while (pos < n && depth > 0) {
      const c = source.charCodeAt(pos);
      if (c === 47 && source.charCodeAt(pos + 1) === 42) {
        depth += 1;
        pos += 2;
      } else if (c === 42 && source.charCodeAt(pos + 1) === 47) {
        depth -= 1;
        pos += 2;
      } else {
        if (c === 10) nl += '\n';
        pos += 1;
      }
    }
    return { pos, nl };
  };

  /** Skip a Swift raw string (`#"..."#`, `#"""..."""#`) or extended regex (`#/.../#`) starting at `#`. */
  const skipSwiftRawString = (start) => {
    const hashes = countHashes(start);
    const afterHashes = start + hashes;
    const escPrefix = `\\${'#'.repeat(hashes)}`;
    if (source.startsWith('"""', afterHashes)) {
      let pos = afterHashes + 3;
      let nl = '';
      const endMark = `"""${'#'.repeat(hashes)}`;
      while (pos < n) {
        if (source.startsWith(endMark, pos)) {
          pos += endMark.length;
          break;
        }
        if (source.startsWith(escPrefix, pos)) {
          pos += escPrefix.length;
          if (pos < n && source.charCodeAt(pos) === 40) {
            const sub = skipSwiftInterp(pos + 1);
            nl += sub.nl;
            pos = sub.pos;
          } else if (pos < n) {
            if (source.charCodeAt(pos) === 10) nl += '\n';
            pos += 1;
          }
          continue;
        }
        if (source.charCodeAt(pos) === 10) nl += '\n';
        pos += 1;
      }
      return { pos, nl, hashes, kind: /** @type {const} */ ('raw-multiline') };
    }
    if (source.charCodeAt(afterHashes) === 34) {
      let pos = afterHashes + 1;
      let nl = '';
      const endMark = `"${'#'.repeat(hashes)}`;
      while (pos < n) {
        if (source.startsWith(endMark, pos)) {
          pos += endMark.length;
          break;
        }
        if (source.startsWith(escPrefix, pos)) {
          pos += escPrefix.length;
          if (pos < n && source.charCodeAt(pos) === 40) {
            const sub = skipSwiftInterp(pos + 1);
            nl += sub.nl;
            pos = sub.pos;
          } else if (pos < n && source.charCodeAt(pos) !== 10) {
            pos += 1;
          }
          continue;
        }
        if (source.charCodeAt(pos) === 10) break;
        pos += 1;
      }
      return { pos, nl, hashes, kind: /** @type {const} */ ('raw-single') };
    }
    if (source.charCodeAt(afterHashes) === 47) { // SE-0354 extended regex literal `#/.../#`
      let pos = afterHashes + 1;
      let nl = '';
      const endMark = `/${'#'.repeat(hashes)}`;
      const isMultiline =
        source.charCodeAt(pos) === 10 ||
        (source.charCodeAt(pos) === 13 && source.charCodeAt(pos + 1) === 10);
      while (pos < n) {
        if (source.startsWith(endMark, pos)) {
          pos += endMark.length;
          break;
        }
        const c = source.charCodeAt(pos);
        if (c === 92) { // '\'
          if (pos + 1 < n) {
            const next = source.charCodeAt(pos + 1);
            if (next === 10) {
              if (!isMultiline) break;
              nl += '\n';
            }
            pos += 2;
            continue;
          }
          pos += 1;
          break;
        }
        if (c === 10) {
          if (!isMultiline) break;
          nl += '\n';
        }
        pos += 1;
      }
      return { pos, nl, hashes, kind: /** @type {const} */ ('regex') };
    }
    return null;
  };

  /** Skip a Swift `"""..."""` multiline string starting at the opening `"""`. */
  const skipSwiftMultilineString = (start) => {
    let pos = start + 3;
    let nl = '';
    while (pos < n) {
      if (source.startsWith('"""', pos)) {
        pos += 3;
        break;
      }
      const c = source.charCodeAt(pos);
      if (c === 92) {
        if (source.charCodeAt(pos + 1) === 40) {
          const sub = skipSwiftInterp(pos + 2);
          nl += sub.nl;
          pos = sub.pos;
          continue;
        }
        if (source.charCodeAt(pos + 1) === 10) nl += '\n';
        pos += 2;
        continue;
      }
      if (c === 10) nl += '\n';
      pos += 1;
    }
    return { pos, nl };
  };

  /** Skip a Swift single-line `"..."` string starting at the opening `"`. */
  const skipSwiftSimpleString = (start) => {
    let pos = start + 1;
    let nl = '';
    while (pos < n) {
      const sc = source.charCodeAt(pos);
      if (sc === 92) {
        if (source.charCodeAt(pos + 1) === 40) {
          const sub = skipSwiftInterp(pos + 2);
          nl += sub.nl;
          pos = sub.pos;
          continue;
        }
        pos += 2;
        continue;
      }
      if (sc === 34) {
        pos += 1;
        break;
      }
      if (sc === 10) break;
      pos += 1;
    }
    return { pos, nl };
  };

  /**
   * Skip a balanced `(...)` interpolation inside a Swift string, handling comments (`//`, nested
   * `/* ... *\/`) and nested normal, multiline, and raw strings (`#"..."#`, `#"""..."""#`).
   */
  const skipSwiftInterp = (start) => {
    let pos = start;
    let depth = 1;
    let nl = '';
    while (pos < n && depth > 0) {
      const c = source.charCodeAt(pos);
      if (c === 10) {
        nl += '\n';
        pos += 1;
      } else if (c === 40) { // '('
        depth += 1;
        pos += 1;
      } else if (c === 41) { // ')'
        depth -= 1;
        pos += 1;
      } else if (c === 47 && source.charCodeAt(pos + 1) === 47) { // '//'
        pos += 2;
        while (pos < n && source.charCodeAt(pos) !== 10) pos += 1;
      } else if (c === 47 && source.charCodeAt(pos + 1) === 42) { // '/*'
        const sub = skipSwiftBlockComment(pos + 2);
        nl += sub.nl;
        pos = sub.pos;
      } else if (c === 35) { // '#' raw string?
        const raw = skipSwiftRawString(pos);
        if (raw) {
          nl += raw.nl;
          pos = raw.pos;
        } else {
          pos += countHashes(pos);
        }
      } else if (c === 34) { // '"""' or '"'
        if (source.startsWith('"""', pos)) {
          const sub = skipSwiftMultilineString(pos);
          nl += sub.nl;
          pos = sub.pos;
        } else {
          const sub = skipSwiftSimpleString(pos);
          nl += sub.nl;
          pos = sub.pos;
        }
      } else {
        pos += 1;
      }
    }
    return { pos, nl };
  };

  /**
   * Scans a JS/TS regex literal starting at `/` (`start`), tracking `[...]` character classes
   * and `\.` escapes. Returns the end index (including flags), or `-1` if no closing `/` exists
   * on the same line.
   */
  const scanJsRegex = (start) => {
    let p = start + 1;
    let inClass = false;
    while (p < n) {
      const c = source.charCodeAt(p);
      if (c === 10 || c === 13) return -1;
      if (c === 92) { // '\'
        if (p + 1 >= n) return -1;
        const esc = source.charCodeAt(p + 1);
        if (esc === 10 || esc === 13) return -1;
        p += 2;
        continue;
      }
      if (c === 91) { // '['
        inClass = true;
        p += 1;
        continue;
      }
      if (c === 93 && inClass) { // ']'
        inClass = false;
        p += 1;
        continue;
      }
      if (c === 47 && !inClass) { // closing '/'
        p += 1;
        while (p < n && isAsciiAlpha(source.charCodeAt(p))) p += 1;
        return p;
      }
      p += 1;
    }
    return -1;
  };

  /**
   * Advances JS/TS regex-context tracking across one non-comment/non-string/non-regex character
   * or token at `pos`, updating `state` in place and returning the next position.
   * Tracks `if`/`while`/`for`/`for await`/`with` header parentheses so `if (0) /re/` is parsed
   * as a regex literal while `(a + b) / c` stays division.
   * @param {number} pos
   * @param {{ canRegex: boolean, afterControlKw: boolean, parenCanRegex: boolean[] }} state
   */
  const stepJsToken = (pos, state) => {
    const c = source.charCodeAt(pos);
    // Whitespace preserves regex and control-keyword context.
    if (c === 32 || c === 9 || c === 10 || c === 13 || c === 12 || c === 11) {
      return pos + 1;
    }
    // Property access `.ident` is never an expression- or control-paren-preceding keyword.
    if (c === 46) { // '.'
      let p = pos + 1;
      if (p < n && isIdentStart(source.charCodeAt(p))) {
        while (p < n && isIdentPart(source.charCodeAt(p))) p += 1;
      }
      state.canRegex = false;
      state.afterControlKw = false;
      return p;
    }
    if (isIdentStart(c)) {
      let p = pos + 1;
      while (p < n && isIdentPart(source.charCodeAt(p))) p += 1;
      const word = source.slice(pos, p);
      if (JS_CONTROL_PAREN_KEYWORDS.has(word)) {
        state.afterControlKw = true;
        state.canRegex = false;
      } else if (word === 'await' && state.afterControlKw) {
        // `for await (...)` preserves control-paren expectation across `await`.
        state.canRegex = true;
      } else {
        state.afterControlKw = false;
        state.canRegex = JS_REGEX_PRECEDING_KEYWORDS.has(word);
      }
      return p;
    }
    if (c >= 48 && c <= 57) { // number literal
      let p = pos + 1;
      while (p < n && (isIdentPart(source.charCodeAt(p)) || source.charCodeAt(p) === 46)) p += 1;
      state.canRegex = false;
      state.afterControlKw = false;
      return p;
    }
    if (c === 40) { // '('
      state.parenCanRegex.push(state.afterControlKw);
      state.afterControlKw = false;
      state.canRegex = true;
      return pos + 1;
    }
    if (c === 41) { // ')'
      state.canRegex = state.parenCanRegex.length > 0 ? Boolean(state.parenCanRegex.pop()) : false;
      state.afterControlKw = false;
      return pos + 1;
    }
    if (c === 93) { // ']'
      state.canRegex = false;
      state.afterControlKw = false;
      return pos + 1;
    }
    if ((c === 43 || c === 45) && source.charCodeAt(pos + 1) === c) { // '++' or '--'
      state.afterControlKw = false;
      return pos + 2;
    }
    // Punctuators and operators that precede an expression (including `{`, `}`, `[`, `=`, etc.).
    state.afterControlKw = false;
    state.canRegex = true;
    return pos + 1;
  };

  /** Skip a balanced `${...}` expression inside a JS template literal (including regex literals). */
  const skipJsTemplateExpr = (start) => {
    let pos = start;
    let depth = 1;
    let newlines = '';
    const exprState = makeJsState();
    while (pos < n && depth > 0) {
      const c = source.charCodeAt(pos);
      if (c === 10) {
        newlines += '\n';
        pos += 1;
      } else if (c === 123) { // '{'
        depth += 1;
        exprState.canRegex = true;
        exprState.afterControlKw = false;
        pos += 1;
      } else if (c === 125) { // '}'
        depth -= 1;
        exprState.canRegex = true;
        exprState.afterControlKw = false;
        pos += 1;
      } else if (c === 34 || c === 39) { // '"' or "'"
        const q = c;
        pos += 1;
        while (pos < n) {
          const sc = source.charCodeAt(pos);
          if (sc === 92) {
            if (source.charCodeAt(pos + 1) === 10) newlines += '\n';
            pos += 2;
            continue;
          }
          if (sc === q) {
            pos += 1;
            break;
          }
          if (sc === 10) break;
          pos += 1;
        }
        exprState.canRegex = false;
        exprState.afterControlKw = false;
      } else if (c === 96) { // nested '`'
        pos += 1;
        while (pos < n) {
          const sc = source.charCodeAt(pos);
          if (sc === 92) {
            if (source.charCodeAt(pos + 1) === 10) newlines += '\n';
            pos += 2;
            continue;
          }
          if (sc === 96) {
            pos += 1;
            break;
          }
          if (sc === 36 && source.charCodeAt(pos + 1) === 123) {
            const sub = skipJsTemplateExpr(pos + 2);
            newlines += sub.newlines;
            pos = sub.pos;
            continue;
          }
          if (sc === 10) newlines += '\n';
          pos += 1;
        }
        exprState.canRegex = false;
        exprState.afterControlKw = false;
      } else if (c === 47 && source.charCodeAt(pos + 1) === 47) { // '//'
        pos += 2;
        while (pos < n && source.charCodeAt(pos) !== 10) pos += 1;
      } else if (c === 47 && source.charCodeAt(pos + 1) === 42) { // '/*'
        pos += 2;
        while (pos < n) {
          if (source.charCodeAt(pos) === 42 && source.charCodeAt(pos + 1) === 47) {
            pos += 2;
            break;
          }
          if (source.charCodeAt(pos) === 10) newlines += '\n';
          pos += 1;
        }
      } else if (c === 47 && exprState.canRegex) { // JS regex literal inside `${...}`
        const end = scanJsRegex(pos);
        if (end !== -1) {
          pos = end;
          exprState.canRegex = false;
          exprState.afterControlKw = false;
        } else {
          pos += 1;
          exprState.canRegex = true;
          exprState.afterControlKw = false;
        }
      } else {
        pos = stepJsToken(pos, exprState);
      }
    }
    return { pos, newlines };
  };

  while (i < n) {
    const ch = source.charCodeAt(i);
    if (ch === 47) { // '/'
      const next = source.charCodeAt(i + 1);
      if (next === 47) {
        flush(i);
        i += 2;
        while (i < n && source.charCodeAt(i) !== 10) i += 1;
        segStart = i;
        continue;
      }
      if (!isZig && next === 42) { // '/*'
        flush(i);
        i += 2;
        if (isSwift) {
          const sub = skipSwiftBlockComment(i);
          blanked.push(`${sub.nl} `);
          tokenized.push(`${sub.nl} `);
          i = sub.pos;
        } else {
          let nl = '';
          while (i < n) {
            if (source.charCodeAt(i) === 42 && source.charCodeAt(i + 1) === 47) {
              i += 2;
              break;
            }
            if (source.charCodeAt(i) === 10) nl += '\n';
            i += 1;
          }
          blanked.push(`${nl} `);
          tokenized.push(`${nl} `);
        }
        segStart = i;
        continue;
      }
      if (isJs && jsState.canRegex) {
        const regexEnd = scanJsRegex(i);
        if (regexEnd !== -1) {
          flush(i);
          blanked.push('/(?:)/');
          tokenized.push('\x00R\x00');
          i = regexEnd;
          segStart = i;
          jsState.canRegex = false;
          jsState.afterControlKw = false;
          continue;
        }
      }
      i += 1;
      if (isJs) {
        jsState.canRegex = true;
        jsState.afterControlKw = false;
      }
      continue;
    }

    // Zig multiline string literal: `\\...` to end of line.
    if (isZig && ch === 92 && source.charCodeAt(i + 1) === 92) {
      flush(i);
      i += 2;
      while (i < n && source.charCodeAt(i) !== 10) i += 1;
      blanked.push('\\\\');
      tokenized.push('\x00M\x00');
      segStart = i;
      continue;
    }

    // Swift raw strings (`#"..."#`, `#"""..."""#`) and extended regex literals (`#/.../#`).
    if (isSwift && ch === 35) { // '#'
      const raw = skipSwiftRawString(i);
      if (raw) {
        flush(i);
        const pad = '#'.repeat(raw.hashes);
        if (raw.kind === 'raw-multiline') {
          blanked.push(`${pad}"""${raw.nl}"""${pad}`);
        } else if (raw.kind === 'regex') {
          blanked.push(`${pad}/${raw.nl}/${pad}`);
        } else {
          blanked.push(`${pad}""${pad}`);
        }
        tokenized.push(`${raw.nl}\x00M\x00`);
        i = raw.pos;
        segStart = i;
        continue;
      }
      i += countHashes(i);
      continue;
    }

    if (isSwift && ch === 34 && source.startsWith('"""', i)) {
      flush(i);
      const sub = skipSwiftMultilineString(i);
      blanked.push(`"""${sub.nl}"""`);
      tokenized.push(`${sub.nl}\x00M\x00`);
      i = sub.pos;
      segStart = i;
      continue;
    }

    // Standard quoted strings (`"..."`, `'...'`, and non-Zig/non-Swift template literals `` `...` ``).
    if (ch === 34 || (!isSwift && ch === 39) || (isJs && ch === 96)) {
      flush(i);
      const quote = source[i];
      const contentStart = i + 1;
      i += 1;
      let hasInterp = false;
      let closed = false;
      let nl = '';
      while (i < n) {
        const c = source.charCodeAt(i);
        if (c === 92) { // '\'
          if (isSwift && ch === 34 && source.charCodeAt(i + 1) === 40) {
            hasInterp = true;
            const sub = skipSwiftInterp(i + 2);
            nl += sub.nl;
            i = sub.pos;
            continue;
          }
          if (isZig && source.charCodeAt(i + 1) === 10) {
            i += 1;
            break;
          }
          if (source.charCodeAt(i + 1) === 10) nl += '\n';
          i += 2;
          continue;
        }
        if (ch === 96 && c === 36 && source.charCodeAt(i + 1) === 123) {
          hasInterp = true;
          const sub = skipJsTemplateExpr(i + 2);
          nl += sub.newlines;
          i = sub.pos;
          continue;
        }
        if (c === ch) {
          const content = source.slice(contentStart, i);
          i += 1;
          closed = true;
          blanked.push(`${quote}${nl}${quote}`);
          if (!hasInterp && !nl && !(isZig && ch === 39)) {
            const idx = strings.length;
            strings.push({ quote, content });
            tokenized.push(`\x00S${idx}\x00`);
          } else {
            tokenized.push(`${nl}\x00M\x00`);
          }
          break;
        }
        if (c === 10) {
          if (ch === 96) {
            nl += '\n';
            i += 1;
            continue;
          }
          break;
        }
        i += 1;
      }
      if (!closed) {
        blanked.push(`${quote}${nl}${quote}`);
        tokenized.push(`${nl}\x00M\x00`);
      }
      segStart = i;
      if (isJs) {
        jsState.canRegex = false;
        jsState.afterControlKw = false;
      }
      continue;
    }

    if (isJs) {
      i = stepJsToken(i, jsState);
    } else {
      i += 1;
    }
  }

  flush(n);
  return {
    blanked: blanked.join(''),
    tokenized: tokenized.join(''),
    strings,
  };
}

/**
 * Strips comments and blanks string-literal interiors (including Swift `"""` / `#"..."#` and Zig
 * `\\` multiline strings) while preserving line structure.
 * @param {string} source @param {string} [ext]
 */
export function stripComments(source, ext = '') {
  return scanSource(source, ext).blanked;
}

// `@Test`, its arguments (parentheses to three deep), then only attributes and modifiers up to
// `func`.
const SWIFT_ARGS = String.raw`(?:\s*\((?:[^()]|\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\))*\))?`;
const SWIFT_TEST_UP_TO_FUNC = String.raw`@Test\b${SWIFT_ARGS}(?:\s+(?:@\w+${SWIFT_ARGS}|public|private|internal|fileprivate|static|final|nonisolated|mutating|override))*\s+func\s+`;

/** @param {string} tokenized @param {RegExp} re @param {{ quote: string, content: string }[]} strings @param {string} want @param {(quote: string) => boolean} quoteOk */
function matchesStringToken(tokenized, re, strings, want, quoteOk) {
  for (const m of tokenized.matchAll(re)) {
    const tok = strings[Number(m[1])];
    if (tok && quoteOk(tok.quote) && tok.content === want) return true;
  }
  return false;
}

/**
 * Whether Swift source declares a test a runner runs: one named by `@Test("...")`, a function
 * under `@Test`, or a `test...` method beside an `XCTestCase`.
 * @param {{ tokenized: string, strings: { quote: string, content: string }[] }} scanned
 * @param {string} esc the test's name, escaped for a RegExp @param {string} testName
 */
function hasSwiftTest(scanned, esc, testName) {
  const { tokenized, strings } = scanned;
  if (matchesStringToken(tokenized, /@Test\s*\(\s*\x00S(\d+)\x00/g, strings, testName, (q) => q === '"')) return true;
  // All string literals are already replaced by `\0S<idx>\0` or `\0M\0`, so parentheses inside
  // strings can never interfere with `SWIFT_ARGS` and fake declarations inside strings cannot match.
  if (new RegExp(`${SWIFT_TEST_UP_TO_FUNC}${esc}\\s*[(<]`).test(tokenized)) return true;
  return testName.startsWith('test') && /\bXCTestCase\b/.test(tokenized) && new RegExp(`\\bfunc\\s+${esc}\\s*\\(`).test(tokenized);
}

/**
 * @param {string} ext
 * @param {{ tokenized: string, strings: { quote: string, content: string }[] }} scanned
 * @param {string} testName @param {string} fullAt
 */
function hasCleanTestDeclaration(ext, scanned, testName, fullAt) {
  const { tokenized, strings } = scanned;
  const esc = escapeRegExp(testName);
  if (ext === '.zig') {
    const isDouble = (q) => q === '"';
    return (
      matchesStringToken(tokenized, /\btest\s+\x00S(\d+)\x00/g, strings, testName, isDouble) ||
      matchesStringToken(tokenized, /\.name\s*=\s*\x00S(\d+)\x00/g, strings, testName, isDouble) ||
      matchesStringToken(tokenized, /ScenarioRun\.init\s*\(\s*\x00S(\d+)\x00/g, strings, fullAt, isDouble)
    );
  }
  if (ext === '.swift') {
    return hasSwiftTest(scanned, esc, testName);
  }
  if (JS_EXTS.has(ext)) {
    return matchesStringToken(
      tokenized,
      /\b(?:test|it)\s*\(\s*\x00S(\d+)\x00/g,
      strings,
      testName,
      (q) => q === "'" || q === '"' || q === '`',
    );
  }
  // Reject unsupported extensions explicitly instead of matching arbitrary quoted strings.
  return false;
}

/**
 * Checks whether `source` (with comments stripped and string interiors isolated) declares a test
 * named `testName` in `filePath`.
 * @param {string} filePath @param {string} source @param {string} testName @param {string} fullAt
 */
export function hasTestDeclaration(filePath, source, testName, fullAt) {
  const ext = extname(filePath);
  if (!SUPPORTED_TEST_EXTS.has(ext)) return false;
  return hasCleanTestDeclaration(ext, scanSource(source, ext), testName, fullAt);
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
  /** @type {Map<string, { raw: string, scanned: ReturnType<typeof scanSource>, ext: string } | null>} */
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
          cached = { raw, scanned: scanSource(raw, ext), ext };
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
    if (!SUPPORTED_TEST_EXTS.has(cached.ext)) {
      errors.push({
        source: ref.source, at: ref.at,
        message: `unsupported test file extension "${cached.ext || '(none)'}" in ${ref.file}`,
        fix: 'bind the check to a supported Zig, Swift, or JS/TS test file',
      });
      continue;
    }
    if (!hasCleanTestDeclaration(cached.ext, cached.scanned, ref.test, ref.at)) {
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
