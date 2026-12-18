import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { canonicalText } from '../model/canonical.js';
import { canonicalFile, git, run } from './helpers.js';
import { head, readJson, withRepo } from './cli-helpers.js';
test('take --by agents writes the key after the verdict and commits "docs(plan): agents take <id>"; drop --by agents "docs(plan): agents drop <id>"; the check passes after', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const taken = await run(root, ['take', 'linux-vm-engine', '--by', 'agents']);
    assert.equal(taken.code, 0, taken.out + taken.err);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): agents take linux-vm-engine');
    assert.match(taken.out, /^docs\(plan\): agents take linux-vm-engine/);
    assert.deepEqual(git(root, 'show', '--name-only', '--format=', 'HEAD').trim().split('\n').sort(), ['plan/engine/decisions/linux-vm-engine.json']);
    const file = readJson(root, 'engine/decisions/linux-vm-engine.json');
    const keys = Object.keys(file);
    assert.equal(file.verdict, 'take');
    assert.equal(keys[keys.indexOf('verdict') + 1], 'by');
    assert.equal(file.by, 'agents');
    assert.equal(readFileSync(join(root, 'plan/engine/decisions/linux-vm-engine.json'), 'utf8'), canonicalText(canonicalFile('engine/decisions/linux-vm-engine.json')(file)));
    assert.equal((await run(root, ['check'])).code, 0);

    const dropped = await run(root, ['drop', 'no-detour', '--by=agents']);
    assert.equal(dropped.code, 0, dropped.out + dropped.err);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): agents drop no-detour');
    assert.equal(readJson(root, 'record/decisions/no-detour.json').by, 'agents');
    assert.equal((await run(root, ['check'])).code, 0);
    // Without --by, both are the owner's as ever.
    assert.equal((await run(root, ['take', 'losses-show'])).code, 0);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): owner take losses-show');
    assert.equal(Object.hasOwn(readJson(root, 'record/decisions/losses-show.json'), 'by'), false);
  });
});

test('the owner\'s plain take confirms what the agents took, and the plain drop what they dropped: "docs(plan): owner take <id>", by gone, the check passes', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    assert.equal((await run(root, ['take', 'linux-vm-engine', '--by', 'agents'])).code, 0);
    assert.equal((await run(root, ['drop', 'no-detour', '--by', 'agents'])).code, 0);
    const confirmed = await run(root, ['take', 'linux-vm-engine']);
    assert.equal(confirmed.code, 0, confirmed.out + confirmed.err);
    assert.match(confirmed.out, /^docs\(plan\): owner take linux-vm-engine/);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): owner take linux-vm-engine');
    assert.deepEqual(git(root, 'show', '--name-only', '--format=', 'HEAD').trim().split('\n'), ['plan/engine/decisions/linux-vm-engine.json']);
    const file = readJson(root, 'engine/decisions/linux-vm-engine.json');
    assert.equal(file.verdict, 'take');
    assert.equal(Object.hasOwn(file, 'by'), false);
    assert.equal((await run(root, ['check'])).code, 0);
    const reversed = await run(root, ['drop', 'no-detour']);
    assert.equal(reversed.code, 0, reversed.out + reversed.err);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): owner drop no-detour');
    assert.deepEqual(readJson(root, 'record/decisions/no-detour.json').verdict, 'drop');
    assert.equal(Object.hasOwn(readJson(root, 'record/decisions/no-detour.json'), 'by'), false);
    assert.equal((await run(root, ['check'])).code, 0);
    // The owner's own verdict: nothing to do.
    const before = head(root);
    assert.match((await run(root, ['take', 'linux-vm-engine'])).out, /already taken/);
    assert.equal(head(root), before);
    // And now the agents may not touch what the owner confirmed.
    const refused = await run(root, ['drop', 'linux-vm-engine', '--by', 'agents']);
    assert.equal(refused.code, 1);
    assert.match(refused.err, /ruled on by the owner/);
    assert.equal(head(root), before);
  });
});
