import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { hasTestDeclaration, stripComments, verifyChecks } from './verify-checks.mjs';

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

test('planted fault: commented-out test declaration is rejected', () => {
  const commentedZig = '// test "secret stays out" {}\n/* test "secret stays out" {} */\n';
  assert.equal(hasTestDeclaration('a.zig', commentedZig, 'secret stays out', 'a.zig::secret stays out'), false);
  assert.equal(stripComments('const x = "// not comment"; // real comment\n').includes('// not comment'), true);

  withTempRepo((root) => {
    writeValidFiles(root);
    writeFileSync(join(root, 'engine/test/boundary_test.zig'), commentedZig);
    const res = verifyChecks(root, samplePlan());
    assert.equal(res.ok, false);
    assert.match(res.errors[0].message, /no uncommented test named "secret stays out"/);
  });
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
