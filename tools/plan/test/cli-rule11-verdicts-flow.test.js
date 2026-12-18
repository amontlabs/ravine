import { test } from 'node:test';
import assert from 'node:assert/strict';
import { git, run } from './helpers.js';
import { problems, readJson, withRepo, writeJson } from './cli-helpers.js';

test('plan take and plan drop leave the check passing, also after the entry was edited by hand and a verdict typed in', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const name = 'engine/decisions/linux-vm-engine.json';
    writeJson(root, name, { ...readJson(root, name), verdict: 'take', answer: 'Firecracker.' });
    git(root, 'commit', '-q', '-am', 'Plan: typed take');
    assert.deepEqual(await problems(root), [`plan/${name} verdict`]);
    // Cleared by hand and the text edited, then ruled on by the command.
    const { verdict: _verdict, ...open } = readJson(root, name);
    writeJson(root, name, { ...open, answer: 'Cloud Hypervisor.' });
    git(root, 'commit', '-q', '-am', 'Plan: clear it');
    const ruled = await run(root, ['take', 'linux-vm-engine']);
    assert.equal(ruled.code, 0, ruled.err);
    assert.deepEqual(await problems(root), []);
    // A drop, which writes its own verdict.
    const dropped = await run(root, ['drop', 'no-detour']);
    assert.equal(dropped.code, 0, dropped.err);
    assert.deepEqual(await problems(root), []);
    // The take of another entry rewrites adds and replaced_by in files it does not rule on.
    assert.equal((await run(root, ['take', 'losses-show'])).code, 0);
    assert.deepEqual(await problems(root), []);
    // A typed verdict after the owner's, in a later commit, is refused again.
    const vm = readJson(root, name);
    writeJson(root, name, { ...vm, verdict: 'drop' });
    git(root, 'commit', '-q', '-am', 'Plan: flip it');
    assert.ok((await problems(root)).includes(`plan/${name} verdict`));
  });
});
