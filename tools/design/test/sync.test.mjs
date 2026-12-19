import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { REPO_ROOT, buildOutputs, parseShadow, syncDesign } from '../sync.mjs';

const SYNC_CLI = fileURLToPath(new URL('../sync.mjs', import.meta.url));

function copyDesignInto(tmpDir) {
  fs.mkdirSync(path.join(tmpDir, 'design'), { recursive: true });
  for (const name of ['tokens.json', 'geometry.json', 'copy.json', 'fixtures/scenarios.json']) {
    fs.mkdirSync(path.dirname(path.join(tmpDir, 'design', name)), { recursive: true });
    fs.copyFileSync(path.join(REPO_ROOT, 'design', name), path.join(tmpDir, 'design', name));
  }
}

test('syncDesign writes all 5 generated outputs and passes --check', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ravine-design-sync-'));
  try {
    copyDesignInto(dir);
    const first = syncDesign({ root: dir, check: false });
    assert.equal(first.drifted.length, 5);

    const verified = syncDesign({ root: dir, check: true });
    assert.deepEqual(verified.drifted, []);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('syncDesign --check catches drift in both HTML and Swift outputs', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ravine-design-drift-'));
  try {
    copyDesignInto(dir);
    syncDesign({ root: dir, check: false });

    const cssPath = path.join(dir, 'design/workbench/generated/tokens.css');
    fs.appendFileSync(cssPath, '\n/* hand edit */\n');
    const cssCheck = syncDesign({ root: dir, check: true });
    assert.deepEqual(cssCheck.drifted, ['design/workbench/generated/tokens.css']);

    syncDesign({ root: dir, check: false });

    const swiftPath = path.join(dir, 'app/Sources/RavineAppUI/DesignSystem/GeneratedDesign.swift');
    fs.appendFileSync(swiftPath, '\n// drifted\n');
    const swiftCheck = syncDesign({ root: dir, check: true });
    assert.deepEqual(swiftCheck.drifted, ['app/Sources/RavineAppUI/DesignSystem/GeneratedDesign.swift']);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('buildOutputs rejects mismatched dark/light color keys and invalid gate angles', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ravine-design-invalid-'));
  try {
    copyDesignInto(dir);
    const tokPath = path.join(dir, 'design/tokens.json');
    const tok = JSON.parse(fs.readFileSync(tokPath, 'utf8'));
    delete tok.colors.light.clay;
    fs.writeFileSync(tokPath, JSON.stringify(tok));
    assert.throws(() => buildOutputs(dir), /Dark and light color keys differ/);

    copyDesignInto(dir);
    const geomPath = path.join(dir, 'design/geometry.json');
    const geom = JSON.parse(fs.readFileSync(geomPath, 'utf8'));
    geom.aperture.gateAnglesDeg.limited = 120;
    fs.writeFileSync(geomPath, JSON.stringify(geom));
    assert.throws(() => buildOutputs(dir), /Invalid aperture gate angles/);

    copyDesignInto(dir);
    const badOv = JSON.parse(fs.readFileSync(geomPath, 'utf8'));
    badOv.overviewTimeline.railOffsetPt = badOv.overviewTimeline.laneHeightPt;
    fs.writeFileSync(geomPath, JSON.stringify(badOv));
    assert.throws(() => buildOutputs(dir), /Invalid overviewTimeline geometry/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checked-in generated files match design/*.json', () => {
  const res = syncDesign({ root: REPO_ROOT, check: true });
  assert.deepEqual(res.drifted, [], `Out of sync: ${res.drifted.join(', ')}`);
});

test('CLI rejects unknown arguments with exit code 2 and parseShadow rejects invalid rgba/offsets', () => {
  const badCli = spawnSync(process.execPath, [SYNC_CLI, '--unknown-flag'], { encoding: 'utf8' });
  assert.equal(badCli.status, 2);
  assert.throws(() => parseShadow('0 2px 4px rgba(300,0,0,0.5)', {}, 's'), /Out-of-range rgba/);
  assert.throws(() => parseShadow('0 2px 4px rgba(0,0,0,1.5)', {}, 's'), /Out-of-range rgba/);
  assert.throws(() => parseShadow('0 2px 4px rgba(0,0,0,1..2)', {}, 's'), /Out-of-range rgba/);
  assert.throws(() => parseShadow('0 2px -4px #000000', {}, 's'), /Invalid shadow offsets/);
  assert.throws(() => parseShadow('1..2px 2px #000000', {}, 's'), /Unsupported shadow layer/);
});
