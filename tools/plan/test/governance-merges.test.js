// The verdicts given since the base (`origin/main`) hold wherever they were made: an owner's take on
// a branch merged into HEAD as its second parent, an owner's drop, and the agents' take or drop. An
// entry taken since the base keeps its answer and sets under its verdict.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { rmSync } from 'node:fs';
import { join } from 'node:path';
import { git, run } from './helpers.js';
import { commit, DESIGN, LINUX, MODEL_TOOL, NO_DETOUR, passes, readJson, refused, withBaseRepo as withRepo, writeJson } from './governance-helpers.js';

/** On a branch `side`, no-detour gets an answer and a new text for "rule", and the owner takes it; main moves on, then merges side as its second parent. */
async function takeOnSideBranchMerged(root) {
  git(root, 'checkout', '-q', '-b', 'side');
  writeJson(root, NO_DETOUR, { ...readJson(root, NO_DETOUR), answer: 'A rule reads facts only.', sets: [{ in: 'words', word: 'rule', means: 'Data you set. Only a fact triggers it.' }] });
  commit(root, 'Plan: no-detour answered');
  const taken = await run(root, ['take', 'no-detour']);
  assert.equal(taken.code, 0, taken.out + taken.err);
  git(root, 'checkout', '-q', 'main');
  writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'fact' ? { ...w, not: ['claim'] } : w)));
  commit(root, 'Plan: what the yes does not cover');
  git(root, 'merge', '-q', '--no-ff', '--no-edit', 'side');
  assert.equal(git(root, 'rev-list', '--parents', '-n', '1', 'HEAD').trim().split(' ').length, 3, 'HEAD is a merge');
}

test('an owner\'s take on a branch merged as the second parent counts, and a hand edit after the merge that undoes it does not', async () => {
  await withRepo(async (root) => {
    const before = readJson(root, 'words.json').find((w) => w.word === 'rule');
    await takeOnSideBranchMerged(root);
    await passes(root, 'the merge of the owner\'s take');
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'rule' ? before : w)));
    const { adds: _adds, ...detour } = readJson(root, NO_DETOUR);
    writeJson(root, NO_DETOUR, detour);
    const design = readJson(root, DESIGN);
    writeJson(root, DESIGN, { ...design, adds: [...design.adds, 'rule'] });
    commit(root, 'Plan: tidy');
    await refused(root, 'the merged take\'s text of "rule" undone by hand', 'rule');
  });
});

test('an owner\'s take on a branch that started before the base counts once merged', async () => {
  await withRepo(async (root) => {
    // The branch starts at the first commit; the base moves past it before the merge.
    git(root, 'branch', 'side');
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'fact' ? { ...w, not: ['claim'] } : w)));
    commit(root, 'Plan: what the yes does not cover');
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    git(root, 'checkout', '-q', 'side');
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    git(root, 'checkout', '-q', 'main');
    git(root, 'merge', '-q', '--no-ff', '--no-edit', 'side');
    await passes(root, 'the merge of a take made on an older branch');
    rmSync(join(root, 'plan', LINUX));
    rmSync(join(root, 'plan', LINUX.replace(/json$/, 'md')));
    const order = readJson(root, 'order.json');
    writeJson(root, 'order.json', { stages: order.stages.map((stage) => ({ ...stage, entries: stage.entries.filter((id) => id !== 'linux-vm-engine') })) });
    const start = readJson(root, 'engine/features/start-computer.json');
    writeJson(root, 'engine/features/start-computer.json', { ...start, needs: start.needs.filter((id) => id !== 'linux-vm-engine') });
    commit(root, 'Plan: tidy');
    await refused(root, 'linux-vm-engine, taken on a merged branch, deleted');
  });
});

test('an entry the owner dropped since the base is not deleted, given the agents\' verdict, or given a verdict typed in', async () => {
  await withRepo(async (root) => {
    assert.equal((await run(root, ['drop', 'model-tool'])).code, 0);
    await passes(root, 'the owner\'s drop');
    const dropped = readJson(root, MODEL_TOOL);
    // Turned into a take by hand, with the owner's mark and with the agents'.
    writeJson(root, MODEL_TOOL, { ...dropped, verdict: 'take' });
    await refused(root, 'the owner\'s drop turned into a take by hand', 'verdict');
    writeJson(root, MODEL_TOOL, { ...dropped, verdict: 'take', by: 'agents' });
    await refused(root, 'the owner\'s drop turned into the agents\' take', 'by');
    writeJson(root, MODEL_TOOL, { ...dropped, by: 'agents' });
    await refused(root, 'the owner\'s drop marked as the agents\'', 'by');
    // Deleted.
    rmSync(join(root, 'plan', MODEL_TOOL));
    rmSync(join(root, 'plan', MODEL_TOOL.replace(/json$/, 'md')), { force: true });
    const order = readJson(root, 'order.json');
    writeJson(root, 'order.json', { stages: order.stages.map((stage) => ({ ...stage, entries: stage.entries.filter((id) => id !== 'model-tool') })) });
    commit(root, 'Plan: tidy');
    await refused(root, 'model-tool, dropped by the owner since the base, deleted');
  });
});
