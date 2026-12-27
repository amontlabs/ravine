import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { fileURLToPath } from 'node:url';

const TLC = fileURLToPath(new URL('./tlc', import.meta.url));
const REPO = fileURLToPath(new URL('../..', import.meta.url));
const tmp = mkdtempSync(join(tmpdir(), 'ravine-tlc-test-'));
after(() => rmSync(tmp, { recursive: true, force: true }));

function writeSpec(name, { cfgExtra = '' } = {}) {
  const tla = join(tmp, `${name}.tla`);
  const cfg = join(tmp, `${name}.cfg`);
  writeFileSync(
    tla,
    `---- MODULE ${name} ----\nEXTENDS Naturals\nVARIABLE x\nInit == x = 0\nInc == x < 2 /\\ x' = x + 1\nReset == x = 2 /\\ x' = 0\nNext == Inc \\/ Reset\nSpec == Init /\\ [][Next]_x /\\ WF_x(Next)\nTypeOK == x \\in 0..2\nLiveness == []<>(x = 0)\n====\n`,
  );
  writeFileSync(
    cfg,
    `SPECIFICATION Spec\n\\* ACTIONS: Inc Reset\nINVARIANT TypeOK\nPROPERTY Liveness\n${cfgExtra}`,
  );
  return { tla, cfg };
}

function runTlc(args, env = {}) {
  return spawnSync('bash', [TLC, ...args], {
    encoding: 'utf8',
    env: { ...process.env, ...env },
  });
}

test('F-04/B-02: refuses -continue, -tool, -generateSpecTE, and -metadir -h bypasses', () => {
  const { tla } = writeSpec('NoToolContinue');
  for (const args of [
    ['-continue', tla],
    ['-tool', tla],
    ['-tool', '-continue', tla],
    ['-generateSpecTE', tla],
    ['-generateSpecTE', 'nomonolith', tla],
    ['--fault-run', '-continue', tla],
    ['--fault-run', '-tool', tla],
    ['--fault-run', '-tool', '-continue', tla],
    ['--fault-run', '-generateSpecTE', tla],
    ['--fault-run', '-generateSpecTE', 'nomonolith', tla],
  ]) {
    const r = runTlc(args);
    assert.equal(r.status, 2, `${args.join(' ')}: ${r.stdout}${r.stderr}`);
    assert.match(r.stderr, /forbidden TLC option/);
    assert.doesNotMatch(r.stdout, /^TLC2 Version/m);
  }

  // B-02: `-metadir -h -deadlock` must NOT trigger help-mode bypass; `-h` is the value of `-metadir`.
  const rMetaHelp = runTlc(['-metadir', '-h', '-deadlock', tla]);
  assert.equal(rMetaHelp.status, 2, `${rMetaHelp.stdout}${rMetaHelp.stderr}`);
  assert.match(rMetaHelp.stderr, /-deadlock turns deadlock checking off/);
  assert.doesNotMatch(rMetaHelp.stdout, /^TLC2 Version/m);

  // B-02: real `-h` alongside other flags invokes ONLY `tlc2.TLC -h` (never runs model checking).
  // Note: `tlc2.TLC -h` itself exits 1 after printing usage.
  const rHelpWithDeadlock = runTlc(['-h', '-deadlock', tla]);
  assert.match(rHelpWithDeadlock.stdout, /SYNOPSIS/);
  assert.doesNotMatch(rHelpWithDeadlock.stdout, /^TLC2 Version|Model checking completed/m);
});

test('F-04: refuses --allow-dead-actions, unverified TLC_JAR, CONSTRAINT, and ACTION_CONSTRAINT without --fault-run', () => {
  const clean = writeSpec('Clean');
  const rDead = runTlc(['--allow-dead-actions', clean.tla]);
  assert.equal(rDead.status, 2);
  assert.match(rDead.stderr, /--allow-dead-actions skips the zero-dead-actions gate/);

  const fakeJar = join(tmp, 'unverified.jar');
  writeFileSync(fakeJar, 'not-a-verified-tla2tools-jar\n');
  const rJar = runTlc([clean.tla], { TLC_JAR: fakeJar });
  assert.equal(rJar.status, 2);
  assert.match(rJar.stderr, /expected .*tla2tools\.jar.*pass --fault-run/);

  const withConstraint = writeSpec('WithConstraint', { cfgExtra: 'CONSTRAINT TypeOK\n' });
  const rCon = runTlc([withConstraint.tla]);
  assert.equal(rCon.status, 2);
  assert.match(rCon.stderr, /sets CONSTRAINT/);

  const withActionConstraint = writeSpec('WithActionConstraint', { cfgExtra: 'ACTION_CONSTRAINT TypeOK\n' });
  const rAct = runTlc([withActionConstraint.tla]);
  assert.equal(rAct.status, 2);
  assert.match(rAct.stderr, /sets ACTION_CONSTRAINT/);
});

test('F-04: log_has_tlc_error detects tool-mode STARTMSG error frames (class :1) and ignores info frames (:0)', () => {
  const errLog = join(tmp, 'tool-err.log');
  const okLog = join(tmp, 'tool-ok.log');
  writeFileSync(errLog, '@!@!@STARTMSG 2110:1 @!@!@\nInvariant TypeOK is violated.\n@!@!@ENDMSG 2110 @!@!@\n');
  writeFileSync(okLog, '@!@!@STARTMSG 2262:0 @!@!@\nModel checking completed.\n@!@!@ENDMSG 2262 @!@!@\n');
  // Extract log_has_tlc_error definition and test directly without running main.
  const src = readFileSync(TLC, 'utf8');
  const fnMatch = src.match(/log_has_tlc_error\(\)\s*\{[\s\S]*?\n\}/);
  assert.ok(fnMatch, 'log_has_tlc_error helper exists');
  const helper = join(tmp, 'helper.sh');
  writeFileSync(helper, `${fnMatch[0]}\n`);
  assert.equal(spawnSync('bash', ['-c', `source "$1"; log_has_tlc_error "$2"`, '_', helper, errLog]).status, 0);
  assert.notEqual(spawnSync('bash', ['-c', `source "$1"; log_has_tlc_error "$2"`, '_', helper, okLog]).status, 0);
});

test('F-04: existing research/2026-12-2*-tla-* main .cfg files pass refuse_unsound_run', () => {
  const cfgs = [
    join(REPO, 'research/2026-12-26-presenter-protocol-tla/RavinePresenter.tla'),
    join(REPO, 'research/2026-12-27-tla-recorder-recovery/RecorderRecovery.tla'),
    join(REPO, 'research/2026-12-27-tla-secret-boundary/SecretBoundary.tla'),
  ];
  const src = readFileSync(TLC, 'utf8');
  const cut = src.indexOf('\nrun_tlc() {');
  assert.ok(cut > 0);
  const lib = join(tmp, 'tlc-lib.sh');
  writeFileSync(lib, `${src.slice(0, cut)}\n`);
  for (const spec of cfgs) {
    const r = spawnSync('bash', ['-c', `source "$1"; refuse_unsound_run "$2"`, '_', lib, spec], {
      encoding: 'utf8',
    });
    assert.equal(r.status, 0, `${spec} refused: ${r.stderr}`);
  }
});
