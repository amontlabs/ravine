import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadDir, parsePlan } from '../plan/read/index.js';
import {
  GUEST_QUARANTINE,
  extractCheckRefs,
  hasTestDeclaration,
  parseManifest,
  stripComments,
  verifyChecks as verifyChecksWith,
  verifyScenarioBindings,
} from './verify-checks.mjs';

const VERIFY_CLI = fileURLToPath(new URL('./verify-checks.mjs', import.meta.url));

// The sample plans hold none of the quarantined scenarios of the real plan, so their runs hold an
// empty quarantine; the tests of the quarantine pass their own.
const verifyChecks = (root, plan, options = {}) => verifyChecksWith(root, plan, { quarantine: [], ...options });

function withTempRepo(fn) {
  const dir = mkdtempSync(join(process.env.ATELIER_TMP ?? tmpdir(), 'ravine-verify-checks-'));
  try {
    return fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function samplePlan(overrides = {}) {
  return {
    properties: [
      {
        id: 'secret-never-inside',
        part: 'boundary',
        at: ['engine/test/boundary_test.zig::secret stays out'],
      },
    ],
    entries: {
      'open-limited-or-closed': {
        id: 'open-limited-or-closed',
        kind: 'feature',
        part: 'boundary',
        scenarios: [
          {
            id: 'limited-blocks-unlisted',
            kind: 'failure',
            then: [
              { id: 'connection-refused', check: 'Unlisted host refused.' },
              { id: 'fact-logged', check: 'Denied attempt fact logged.' },
            ],
            at: 'engine/test/acceptance/acceptance_runner.zig::limited blocks unlisted',
          },
          {
            id: 'ui-mode-toggle',
            kind: 'use',
            then: [{ id: 'mode-updated', check: 'Mode updates.' }],
            at: 'app/Tests/RavineAppTests/ModeTests.swift::modeToggleWorks',
          },
        ],
      },
    },
    scenarios: [
      {
        id: 'mvp-stage-journey',
        stage: 'mvp',
        kind: 'use',
        then: [{ id: 'end-to-end-ok', check: 'Full stack ok.' }],
        at: 'tools/plan/test/sample.test.mjs::mvp stage journey',
      },
    ],
    ...overrides,
  };
}

function writeValidFiles(root) {
  mkdirSync(join(root, 'engine/test/acceptance'), { recursive: true });
  mkdirSync(join(root, 'app/Tests/RavineAppTests'), { recursive: true });
  mkdirSync(join(root, 'tools/plan/test'), { recursive: true });
  writeFileSync(join(root, 'engine/test/boundary_test.zig'), 'test "secret stays out" {}\n');
  writeFileSync(
    join(root, 'engine/test/acceptance/acceptance_runner.zig'),
    'pub const s = .{ .name = "limited blocks unlisted" };\n',
  );
  writeFileSync(
    join(root, 'app/Tests/RavineAppTests/ModeTests.swift'),
    '@Test func modeToggleWorks() {}\n',
  );
  writeFileSync(
    join(root, 'tools/plan/test/sample.test.mjs'),
    "test('mvp stage journey', () => {});\n",
  );
}

function validManifest() {
  return [
    JSON.stringify({ at: 'engine/test/boundary_test.zig::secret stays out', passed: true, clauses: [] }),
    JSON.stringify({
      at: 'engine/test/acceptance/acceptance_runner.zig::limited blocks unlisted',
      passed: true,
      contrast_checked: true,
      clauses: ['connection-refused', 'fact-logged'],
    }),
    JSON.stringify({
      at: 'app/Tests/RavineAppTests/ModeTests.swift::modeToggleWorks',
      passed: true,
      clauses: ['mode-updated'],
    }),
    JSON.stringify({
      at: 'tools/plan/test/sample.test.mjs::mvp stage journey',
      passed: true,
      clauses: ['end-to-end-ok'],
    }),
  ].join('\n');
}

test('verifyChecks passes when all Zig, Swift, and JS test references and manifest clauses match', () => {
  withTempRepo((root) => {
    writeValidFiles(root);
    const staticRes = verifyChecks(root, samplePlan());
    assert.equal(staticRes.ok, true);
    assert.equal(staticRes.checked, 4);

    const dynRes = verifyChecks(root, samplePlan(), { manifestText: validManifest() });
    assert.equal(dynRes.ok, true);
    assert.equal(dynRes.errors.length, 0);
  });
});

test('planted fault: a Swift function that no runner runs is not a test', () => {
  const declared = (source, name = 'theCase') => hasTestDeclaration('a.swift', source, name, `a.swift::${name}`);
  assert.equal(declared('@Suite struct S {\n    func theCase() {}\n}\n'), false, 'a function with no @Test');
  assert.equal(declared('@Test func other() {}\nprivate func theCase(_ x: Int) {}\n'), false, 'a helper after a test');
  for (const source of [
    '@Test func theCase() {}\n',
    '    @Test @MainActor\n    func theCase() async throws {}\n',
    '@Test(arguments: [(1, "a)"), (f(g(2)), "{")])\nfunc theCase(x: Int, y: String) {}\n',
    '@MainActor @Test("a name", .timeLimit(.minutes(1))) private static func theCase() {}\n',
  ]) {
    assert.equal(declared(source), true, source);
  }
  assert.equal(declared('@Test("the case") func f() {}\n', 'the case'), true, 'named by its display name');
  assert.equal(declared('final class S: XCTestCase {\n    func testCase() {}\n}\n', 'testCase'), true);
});

test('planted fault: commented-out test declaration is rejected', () => {
  const commentedZig = '// test "secret stays out" {}\n';
  assert.equal(hasTestDeclaration('a.zig', commentedZig, 'secret stays out', 'a.zig::secret stays out'), false);
  const commentedSwift = '// @Test func modeToggleWorks() {}\n/* @Test func modeToggleWorks() {} */\n';
  assert.equal(hasTestDeclaration('a.swift', commentedSwift, 'modeToggleWorks', 'a.swift::modeToggleWorks'), false);
  const stripped = stripComments('const x = "// not comment"; const y = 1; // real comment\n', '.mjs');
  assert.equal(stripped.includes('const y = 1;'), true, 'comment delimiter inside string does not swallow code after string');
  assert.equal(stripped.includes('// not comment'), false, 'string-literal interior is blanked');
  assert.equal(stripped.includes('real comment'), false, 'line comment is stripped');

  // Zig-specific lexical rules: multiline `\\` strings with unbalanced quotes/backticks/`/*` do not corrupt following `//` comments or real tests.
  const zigMultiline = [
    'const s = \\\\unbalanced " and \' and ` and /* inside zig multiline',
    '// test "commented after multiline" {}',
    'test "active after multiline" {}',
  ].join('\n');
  assert.equal(hasTestDeclaration('a.zig', zigMultiline, 'commented after multiline', 'a.zig::commented after multiline'), false);
  assert.equal(hasTestDeclaration('a.zig', zigMultiline, 'active after multiline', 'a.zig::active after multiline'), true);

  withTempRepo((root) => {
    writeValidFiles(root);
    writeFileSync(join(root, 'engine/test/boundary_test.zig'), commentedZig);
    const res = verifyChecks(root, samplePlan());
    assert.equal(res.ok, false);
    assert.match(res.errors[0].message, /no uncommented test named "secret stays out"/);
  });
});

test('planted fault (F-06): fake test declarations inside string literals and unsupported extensions are rejected', () => {
  // JS/TS: single, double, and template string literals containing fake test()/it() calls.
  assert.equal(hasTestDeclaration('a.mjs', 'const s = "test(\'foo\', () => {})";\n', 'foo', 'a.mjs::foo'), false);
  assert.equal(hasTestDeclaration('a.ts', "const s = 'it(\"foo\", () => {})';\n", 'foo', 'a.ts::foo'), false);
  assert.equal(hasTestDeclaration('a.mjs', 'const s = `test("foo", () => {})`;\n', 'foo', 'a.mjs::foo'), false);
  assert.equal(hasTestDeclaration('a.mjs', 'test(`real template test`, () => {});\n', 'real template test', 'a.mjs::real template test'), true);

  // Zig: fake declarations inside double-quoted and multiline `\\` strings.
  assert.equal(hasTestDeclaration('a.zig', 'const s = "test \\"foo\\" {}";\n', 'foo', 'a.zig::foo'), false);
  assert.equal(hasTestDeclaration('a.zig', 'const s = \\\\test "foo" {}\n;\n', 'foo', 'a.zig::foo'), false);
  assert.equal(hasTestDeclaration('a.zig', 'const s = \\\\.name = "foo"\n;\n', 'foo', 'a.zig::foo'), false);

  // Swift: fake declarations inside "...", """...""", #"..."#, and #"""..."""#.
  assert.equal(hasTestDeclaration('a.swift', 'let s = "@Test func foo() {}"\n', 'foo', 'a.swift::foo'), false);
  assert.equal(hasTestDeclaration('a.swift', 'let s = """\n@Test func foo() {}\n"""\n', 'foo', 'a.swift::foo'), false);
  assert.equal(hasTestDeclaration('a.swift', 'let s = #"@Test("foo") func x() {}"#\n', 'foo', 'a.swift::foo'), false);
  assert.equal(hasTestDeclaration('a.swift', 'let s = #"""\nfinal class C: XCTestCase { func testFoo() {} }\n"""#\n', 'testFoo', 'a.swift::testFoo'), false);
  // Real Swift test after raw/multiline strings with unbalanced quotes still matches.
  const swiftAfterRaw = [
    'let r = #"unbalanced " quote and /* comment"#',
    'let m = """',
    '  @Test func fakeInsideMultiline() {}',
    '"""',
    '@Test func realAfterStrings() {}',
  ].join('\n');
  assert.equal(hasTestDeclaration('a.swift', swiftAfterRaw, 'fakeInsideMultiline', 'a.swift::fakeInsideMultiline'), false);
  assert.equal(hasTestDeclaration('a.swift', swiftAfterRaw, 'realAfterStrings', 'a.swift::realAfterStrings'), true);

  // Unsupported extension: never falls back to raw quoted-string matching.
  assert.equal(hasTestDeclaration('a.txt', 'just "foo" in a text file\n', 'foo', 'a.txt::foo'), false);
  assert.equal(hasTestDeclaration('a.md', '"foo"\n', 'foo', 'a.md::foo'), false);
});

test('planted fault (B-03): Swift interpolation comments/raw strings and JS regex literals do not desynchronize lexer', () => {
  // Swift: comments and raw/multiline strings inside `\(...)` cannot break out of string blanking.
  assert.equal(
    hasTestDeclaration('a.swift', 'let s = "\\(1 /* )" */) @Test func smuggled() {}"\n', 'smuggled', 'a.swift::smuggled'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.swift', 'let s = "\\(#"a")"#) @Test func smuggled() {}"\n', 'smuggled', 'a.swift::smuggled'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.swift', 'let s = "\\(1 // )"\n) @Test func smuggled() {}"\n', 'smuggled', 'a.swift::smuggled'),
    false,
  );
  assert.equal(
    hasTestDeclaration(
      'a.swift',
      'let s = "\\(1 /* )" */) \\(#"a")"#)"\n@Test func realAfterInterp() {}\n',
      'realAfterInterp',
      'a.swift::realAfterInterp',
    ),
    true,
  );

  // JS/TS: regex literals containing `}`, backticks, quotes, or `\/` inside `${...}` and statements.
  assert.equal(
    hasTestDeclaration('a.mjs', "const s = `${ /}`/ } test('smuggled', () => {})`;\n", 'smuggled', 'a.mjs::smuggled'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.mjs', "const r = /`/;\ntest('realAfterBacktickRegex', () => {});\n", 'realAfterBacktickRegex', 'a.mjs::realAfterBacktickRegex'),
    true,
  );
  assert.equal(
    hasTestDeclaration('a.mjs', "const r = /a\\/*b/;\ntest('realAfterEscapedSlashStar', () => {});\n", 'realAfterEscapedSlashStar', 'a.mjs::realAfterEscapedSlashStar'),
    true,
  );
  assert.equal(
    hasTestDeclaration('a.mjs', "const r = /[/`\"']/;\ntest('realAfterCharClass', () => {});\n", 'realAfterCharClass', 'a.mjs::realAfterCharClass'),
    true,
  );
  // Division is not misclassified as a regex literal.
  assert.equal(
    hasTestDeclaration('a.mjs', "const x = a / b; const y = obj.return / 2;\ntest('realAfterDivision', () => {});\n", 'realAfterDivision', 'a.mjs::realAfterDivision'),
    true,
  );
});

test('planted fault (B-03r): JS control-header regexes and Swift extended regex literals (#/.../#) preserve parity', () => {
  // JS/TS: `if`/`while`/`for`/`for await`/`with` header `(...)` followed by `/regex/`.
  assert.equal(
    hasTestDeclaration('a.mjs', "if (0) /`/.test(`\ntest('smuggledFakeJsTest', () => {});\n`);\n", 'smuggledFakeJsTest', 'a.mjs::smuggledFakeJsTest'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.mjs', "while (0) /`/.test(`\ntest('smuggledWhile', () => {});\n`);\n", 'smuggledWhile', 'a.mjs::smuggledWhile'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.mjs', "for await (const x of y) /`/.test(`\ntest('smuggledForAwait', () => {});\n`);\n", 'smuggledForAwait', 'a.mjs::smuggledForAwait'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.mjs', "const s = `${ (() => { if (0) /}`/.test('x'); })() } test('smuggledInTemplateControl', () => {})`;\n", 'smuggledInTemplateControl', 'a.mjs::smuggledInTemplateControl'),
    false,
  );
  // Real test after control-header regex or normal call-paren division still matches.
  assert.equal(
    hasTestDeclaration('a.mjs', "if ((a + b) / c) /`/.test('x');\nconst q = fn(1) / 2;\ntest('realAfterControlRegex', () => {});\n", 'realAfterControlRegex', 'a.mjs::realAfterControlRegex'),
    true,
  );

  // Swift 5.7+/6 SE-0354 `#/.../#` and `##/.../##` extended regex literals (single-line, multiline, and inside `\(...)`).
  assert.equal(
    hasTestDeclaration('a.swift', 'let r = #/"/# ; let s = "@Test func smuggledFakeSwiftTest() {}"\n', 'smuggledFakeSwiftTest', 'a.swift::smuggledFakeSwiftTest'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.swift', 'let r = #/"""/#\nlet s = """\n@Test func smuggledMultiline() {}\n"""\n', 'smuggledMultiline', 'a.swift::smuggledMultiline'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.swift', 'let s = "\\(#/) "/#) @Test func smuggledInterpRegex() {}"\n', 'smuggledInterpRegex', 'a.swift::smuggledInterpRegex'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.swift', 'let r = ##/\n  "quote" /# not end\n  @Test func smuggledMultiExtRegex() {}\n/##\n@Test func realAfterSwiftExtRegex() {}\n', 'smuggledMultiExtRegex', 'a.swift::smuggledMultiExtRegex'),
    false,
  );
  assert.equal(
    hasTestDeclaration('a.swift', 'let r = ##/\n  "quote" /# not end\n  @Test func smuggledMultiExtRegex() {}\n/##\n@Test func realAfterSwiftExtRegex() {}\n', 'realAfterSwiftExtRegex', 'a.swift::realAfterSwiftExtRegex'),
    true,
  );
});

test('CLI flag bounds check exits 2 on missing flag value and parseManifest conservatively merges duplicate at records', () => {
  for (const flag of ['--root', '--manifest', '--manifest-scope']) {
    const r = spawnSync(process.execPath, [VERIFY_CLI, flag], { encoding: 'utf8' });
    assert.equal(r.status, 2, `expected exit 2 for dangling ${flag}`);
  }
  const dupFailThenPass = [
    JSON.stringify({ at: 'a.zig::t', passed: false, contrast_checked: true, clauses: ['c1'] }),
    JSON.stringify({ at: 'a.zig::t', passed: true, contrast_checked: true, clauses: ['c1'] }),
  ].join('\n');
  assert.equal(parseManifest(dupFailThenPass).entries.get('a.zig::t')?.passed, false);
});

test('planted fault: missing target file or missing test name fails static verification', () => {
  withTempRepo((root) => {
    writeValidFiles(root);
    rmSync(join(root, 'app/Tests/RavineAppTests/ModeTests.swift'));
    writeFileSync(join(root, 'tools/plan/test/sample.test.mjs'), "test('different test', () => {});\n");
    const res = verifyChecks(root, samplePlan());
    assert.equal(res.ok, false);
    assert.equal(res.errors.length, 2);
    assert.match(res.errors[0].message, /does not exist/);
    assert.match(res.errors[1].message, /no uncommented test named "mvp stage journey"/);
  });
});

test('planted fault: dynamic manifest catches missing test, failed test, missing clause, and missing failure contrast', () => {
  withTempRepo((root) => {
    writeValidFiles(root);

    // 1. Missing one clause ID (`fact-logged`) on a passing test.
    const missingClause = validManifest().replace('"fact-logged"', '"other-clause"');
    const r1 = verifyChecks(root, samplePlan(), { manifestText: missingClause });
    assert.equal(r1.ok, false);
    assert.match(r1.errors[0].message, /clause "fact-logged" was not verified/);

    // 2. Failure scenario ran without checking its non-vacuous contrast.
    const noContrast = validManifest().replace('"contrast_checked":true', '"contrast_checked":false');
    const r2 = verifyChecks(root, samplePlan(), { manifestText: noContrast });
    assert.equal(r2.ok, false);
    assert.match(r2.errors[0].message, /did not verify its non-vacuous contrast/);

    // 3. Test ran and failed (`passed: false`).
    const failedTest = validManifest().replace('::modeToggleWorks","passed":true', '::modeToggleWorks","passed":false');
    const r3 = verifyChecks(root, samplePlan(), { manifestText: failedTest });
    assert.equal(r3.ok, false);
    assert.match(r3.errors[0].message, /failed in the checks manifest/);

    // 4. Test missing from manifest entirely.
    const omitted = validManifest().split('\n').slice(0, 3).join('\n');
    const r4 = verifyChecks(root, samplePlan(), { manifestText: omitted });
    assert.equal(r4.ok, false);
    assert.match(r4.errors[0].message, /did not run in the checks manifest/);

    // 5. Malformed manifest JSON fails loudly.
    const badJson = `${validManifest()}\n{not-json}\n`;
    const r5 = verifyChecks(root, samplePlan(), { manifestText: badJson });
    assert.equal(r5.ok, false);
    assert.match(r5.errors[0].message, /invalid JSON/);
  });
});

test('manifestScope enforces manifest proof on scoped runner refs while statically checking all refs', () => {
  withTempRepo((root) => {
    writeValidFiles(root);
    const scopedManifest = JSON.stringify({
      at: 'engine/test/acceptance/acceptance_runner.zig::limited blocks unlisted',
      passed: true,
      contrast_checked: true,
      clauses: ['connection-refused', 'fact-logged'],
    });
    const okRes = verifyChecks(root, samplePlan(), {
      manifestText: scopedManifest,
      manifestScope: 'engine/test/acceptance/acceptance_runner.zig',
    });
    assert.equal(okRes.ok, true);
    assert.equal(okRes.checked, 4);

    // Planted fault: missing contrast inside the scoped file still fails.
    const badContrast = scopedManifest.replace('"contrast_checked":true', '"contrast_checked":false');
    const badRes = verifyChecks(root, samplePlan(), {
      manifestText: badContrast,
      manifestScope: 'engine/test/acceptance/acceptance_runner.zig',
    });
    assert.equal(badRes.ok, false);
    assert.match(badRes.errors[0].message, /did not verify its non-vacuous contrast/);

    // Planted fault: an empty scope matching zero refs fails loudly.
    const emptyRes = verifyChecks(root, samplePlan(), {
      manifestText: scopedManifest,
      manifestScope: 'engine/test/acceptance/nonexistent.zig',
    });
    assert.equal(emptyRes.ok, false);
    assert.match(emptyRes.errors[0].message, /matched zero check references/);
  });
});

const REPO = fileURLToPath(new URL('../..', import.meta.url));

function realPlan() {
  const { plan, problems } = parsePlan(loadDir(join(REPO, 'plan')));
  assert.deepEqual(problems, []);
  return plan;
}

/** A plan of one feature, built or not, holding `scenarios`, and of the stage `scenarios`. */
function bindingPlan(scenarios, { built = '2026-12-09', stage = [] } = {}) {
  return {
    properties: [],
    entries: { f: { id: 'f', kind: 'feature', part: 'p', built, scenarios } },
    scenarios: stage,
  };
}

function scenario(id, surfaces, at, kind = 'use') {
  return { id, kind, surfaces, then: [], at };
}

function bindingErrors(plan, quarantine = []) {
  return verifyScenarioBindings(extractCheckRefs(plan), quarantine).map((e) => `${e.at}: ${e.message}`);
}

test('the real plan holds every scenario binding, with exactly the nine quarantined guest scenarios', () => {
  assert.equal(GUEST_QUARANTINE.length, 9);
  assert.equal(new Set(GUEST_QUARANTINE).size, 9);
  assert.deepEqual(bindingErrors(realPlan(), GUEST_QUARANTINE), []);
});

test('planted fault: helper, guest and boundary scenarios bound to mock-only tests are refused', () => {
  const ok = bindingPlan([
    scenario('engine-on-core', ['engine'], 'engine/src/core_test.zig::a'),
    scenario('app-on-fake', ['app', 'engine'], 'app/Tests/RavineAppTests/FakeEngine.swift::b'),
    scenario('app-boundary-lens', ['app', 'boundary'], 'app/Tests/RavineAppTests/UIContractParityTests.swift::c'),
    scenario('record-over-helper-link', ['engine', 'helper'], 'engine/test/record_stream_test.zig::e'),
    scenario('engine-on-mock', ['engine', 'cli'], 'engine/test/engine_test.zig::f'),
    scenario('store-on-fake', ['app'], 'app/Tests/RavineAppTests/StoreStateMachineTests.swift::g'),
    scenario('guest-on-runner', ['helper', 'guest'], 'engine/test/acceptance/acceptance_runner.zig::d'),
  ]);
  assert.deepEqual(bindingErrors(ok), []);

  const cases = [
    [['helper'], 'engine/src/core_test.zig::x', /helper is bound to engine\/src\/core_test\.zig/],
    [['engine', 'boundary'], 'engine/src/core_test.zig::x', /boundary is bound to engine\/src\/core_test\.zig/],
    [['app', 'boundary'], 'app/Tests/RavineAppTests/FakeEngine.swift::x', /boundary is bound to app\/Tests\/RavineAppTests\/FakeEngine\.swift/],
    [['guest'], 'app/Tests/RavineAppTests/FakeEngine.swift::x', /guest scenario is bound to the app's unit tests \(app\/Tests\/RavineAppTests\/FakeEngine\.swift\)/],
    [['app', 'guest'], 'app/Tests/RavineAppTests/StoreTests.swift::x', /guest scenario is bound to the app's unit tests/],
    [['engine', 'helper'], 'engine/test/engine_test.zig::x', /helper is bound to engine\/test\/engine_test\.zig/],
    [['guest'], 'engine/test/engine_test.zig::x', /guest is bound to engine\/test\/engine_test\.zig/],
    [['app', 'boundary'], 'app/Tests/RavineAppTests/StoreStateMachineTests.swift::x', /boundary is bound to app\/Tests\/RavineAppTests\/StoreStateMachineTests\.swift/],
    [['app', 'helper'], 'app/Tests/RavineAppTests/StoreStateMachineTests.swift::x', /helper is bound to app\/Tests\/RavineAppTests\/StoreStateMachineTests\.swift/],
    [['app', 'helper'], 'app/Tests/RavineAppTests/UIContractParityTests.swift::x', /helper is bound to app\/Tests\/RavineAppTests\/UIContractParityTests\.swift/],
    [['engine', 'helper'], 'engine/test/auth_hostile.zig::x', /helper is bound to engine\/test\/auth_hostile\.zig/],
    [['engine', 'helper'], 'engine/test/c_api_test.zig::x', /helper is bound to engine\/test\/c_api_test\.zig/],
    [['engine', 'helper'], 'engine/test/e2e_engine.zig::x', /helper is bound to engine\/test\/e2e_engine\.zig/],
    [['engine', 'helper'], 'engine/test/oom_test.zig::x', /helper is bound to engine\/test\/oom_test\.zig/],
    [['engine', 'helper'], 'engine/test/server_oom_test.zig::x', /helper is bound to engine\/test\/server_oom_test\.zig/],
    [['engine', 'helper'], 'app/Tests/RavineE2ETests/MockEngineTests.swift::x', /helper is bound to app\/Tests\/RavineE2ETests\/MockEngineTests\.swift/],
    [['boundary'], 'engine/test/future_mock_suite.zig::x', /boundary is bound to engine\/test\/future_mock_suite\.zig/],
  ];
  for (const [surfaces, at, message] of cases) {
    for (const built of ['2026-12-09', null]) {
      const errors = bindingErrors(bindingPlan([scenario('s', surfaces, at, 'failure')], { built }));
      assert.equal(errors.length, 1, `${surfaces} on ${at}, built ${built}: ${errors}`);
      assert.match(errors[0], message);
    }
  }
});

test('planted fault: a guest scenario of a built feature or a stage outside the acceptance runner is refused unless quarantined', () => {
  const outside = 'engine/src/helper/runner/runner_test.zig::t';
  // Not yet built: not held to the runner.
  assert.deepEqual(bindingErrors(bindingPlan([scenario('s', ['helper', 'guest'], outside)], { built: null })), []);
  // Not a guest scenario: not held to the runner.
  assert.deepEqual(bindingErrors(bindingPlan([scenario('s', ['helper'], outside)])), []);

  const built = bindingPlan([scenario('s', ['helper', 'guest'], outside)]);
  assert.match(bindingErrors(built)[0], /bound outside engine\/test\/acceptance\//);
  assert.deepEqual(bindingErrors(built, ['f/s']), []);

  const stage = bindingPlan([], { stage: [{ ...scenario('j', ['guest'], outside), stage: 'mvp' }] });
  assert.match(bindingErrors(stage)[0], /bound outside engine\/test\/acceptance\//);
});

test('planted fault: the quarantine expires: a listed scenario moved, unbuilt, no longer guest or gone fails until it leaves the list', () => {
  const outside = 'engine/src/helper/runner/runner_test.zig::t';
  const plans = {
    moved: bindingPlan([scenario('s', ['helper', 'guest'], 'engine/test/acceptance/acceptance_runner.zig::t')]),
    unbuilt: bindingPlan([scenario('s', ['helper', 'guest'], outside)], { built: null }),
    'no longer guest': bindingPlan([scenario('s', ['helper'], outside)]),
    gone: bindingPlan([]),
  };
  for (const [name, plan] of Object.entries(plans)) {
    const errors = bindingErrors(plan, ['f/s']);
    assert.equal(errors.length, 1, `${name}: ${errors}`);
    assert.match(errors[0], /"f\/s" is quarantined but is no longer/);
    assert.deepEqual(bindingErrors(plan, []), [], name);
  }
});

test('planted fault: on the real plan, a tenth guest scenario outside the runner or one of the nine migrated fails', () => {
  const tenth = realPlan();
  const feature = tenth.entries['sign-in-from-a-computer'];
  feature.scenarios = [
    ...feature.scenarios,
    scenario('signin-tenth', ['helper', 'guest'], 'engine/src/helper/signin/listener_test.zig::tenth'),
  ];
  const added = bindingErrors(tenth, GUEST_QUARANTINE);
  assert.equal(added.length, 1, String(added));
  assert.match(added[0], /bound outside engine\/test\/acceptance\//);

  const migrated = realPlan();
  const [featureId, scenarioId] = GUEST_QUARANTINE[0].split('/');
  const moved = migrated.entries[featureId].scenarios.find((s) => s.id === scenarioId);
  moved.at = 'engine/test/acceptance/acceptance_runner.zig::moved';
  const expired = bindingErrors(migrated, GUEST_QUARANTINE);
  assert.equal(expired.length, 1, String(expired));
  assert.match(expired[0], /is quarantined but is no longer/);
});

test('planted fault: on the real plan, a scenario bound to engine_test.zig that claims the helper fails', () => {
  const plan = realPlan();
  const feature = Object.values(plan.entries).find(
    (e) => e.kind === 'feature' && (e.scenarios ?? []).some((s) => s.at?.startsWith('engine/test/engine_test.zig::')),
  );
  assert.ok(feature, 'the real plan binds a scenario to engine/test/engine_test.zig');
  const bound = feature.scenarios.find((s) => s.at.startsWith('engine/test/engine_test.zig::'));
  bound.surfaces = [...(bound.surfaces ?? []), 'helper'];
  const errors = bindingErrors(plan, GUEST_QUARANTINE);
  assert.equal(errors.length, 1, String(errors));
  assert.match(errors[0], /helper is bound to engine\/test\/engine_test\.zig/);
});
