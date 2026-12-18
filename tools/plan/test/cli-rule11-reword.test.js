import { test } from 'node:test';
import assert from 'node:assert/strict';
import { basePlan, git, run } from './helpers.js';
import { readJson, withRepo, writeJson } from './cli-helpers.js';

test('rule 11: the owner\'s verdict after the change lifts the rule; a later plain edit brings it back', async () => {
  const files = basePlan();
  files['record/decisions/losses-show.json'] = { ...files['record/decisions/losses-show.json'], verdict: 'drop' };
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const name = 'record/decisions/losses-show.json';
    // On the branch: the verdict cleared and the question changed, then dropped again by the owner.
    const { verdict: _verdict, ...entry } = readJson(root, name);
    writeJson(root, name, { ...entry, asks: 'What does the record say when Ravine missed a fact?' });
    git(root, 'commit', '-q', '-am', 'Reword losses-show');
    assert.equal((await run(root, ['check'])).code, 0);
    const dropped = await run(root, ['drop', 'losses-show']);
    assert.equal(dropped.code, 0, dropped.err);
    const ok = await run(root, ['check']);
    assert.equal(ok.code, 0, ok.out + ok.err);
    // A plain edit of the text after the owner's verdict: uncommitted, then committed.
    writeJson(root, name, { ...readJson(root, name), asks: 'What does the record say when Ravine missed a report?' });
    const edited = JSON.parse((await run(root, ['check', '--json'])).out);
    assert.deepEqual(edited.errors.map((e) => `${e.file} ${e.field}`), [`plan/${name} asks`]);
    git(root, 'commit', '-q', '-am', 'Reword again');
    assert.equal((await run(root, ['check'])).code, 1);
    // A commit by the owner on another entry does not lift it.
    assert.equal((await run(root, ['drop', 'no-detour'])).code, 1);
  }, files);
});

test('rule 11: a take that moves a statement out of an entry the owner re-ruled leaves that entry exempt', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const design = 'decisions/the-design.json';
    const taken = readJson(root, design);
    // Entry B, the-design: its verdict cleared and its answer changed, then taken again by the owner.
    const { verdict: _verdict, adds: _adds, ...open } = taken;
    writeJson(root, design, { ...open, answer: `${taken.answer} Revised.` });
    git(root, 'commit', '-q', '-am', 'Revise the-design');
    writeJson(root, design, { ...taken, answer: `${taken.answer} Revised.` });
    git(root, 'commit', '-q', '-am', 'docs(plan): owner take the-design');
    const before = await run(root, ['check']);
    assert.equal(before.code, 0, before.out + before.err);
    // Entry A, linux-vm-engine, moves one of the-design's properties to the engine part.
    const vm = 'engine/decisions/linux-vm-engine.json';
    const property = readJson(root, 'record/properties.json').find((p) => p.id === 'classifier-never-acts');
    writeJson(root, vm, { ...readJson(root, vm), sets: [{ in: 'engine/properties', ...property }] });
    git(root, 'commit', '-q', '-am', 'linux-vm-engine moves classifier-never-acts');
    const take = await run(root, ['take', 'linux-vm-engine']);
    assert.equal(take.code, 0, take.err);
    assert.ok(!readJson(root, design).adds.includes('classifier-never-acts'));
    const after = await run(root, ['check']);
    assert.equal(after.code, 0, after.out + after.err);
  });
});
