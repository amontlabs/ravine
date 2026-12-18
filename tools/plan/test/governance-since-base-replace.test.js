// Deletions and replaces since the base (`origin/main`).

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { rmSync } from 'node:fs';
import { join } from 'node:path';
import { git, run } from './helpers.js';
import { commit, readJson, refused, withBaseRepo, writeJson } from './governance-helpers.js';

test('an entry the owner took since the base is not deleted, until a removal is merged into origin/main', async () => {
  await withBaseRepo(async (root) => {
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    rmSync(join(root, 'plan', 'engine/decisions/linux-vm-engine.json'));
    rmSync(join(root, 'plan', 'engine/decisions/linux-vm-engine.md'));
    const order = readJson(root, 'order.json');
    writeJson(root, 'order.json', { stages: order.stages.map((stage) => ({ ...stage, entries: stage.entries.filter((id) => id !== 'linux-vm-engine') })) });
    const start = readJson(root, 'engine/features/start-computer.json');
    writeJson(root, 'engine/features/start-computer.json', { ...start, needs: start.needs.filter((id) => id !== 'linux-vm-engine') });
    commit(root, 'Plan: tidy');
    await refused(root, 'linux-vm-engine, taken by the owner since the base, deleted');
    // Once origin/main moves to the owner's removal, the check accepts it again.
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const ok = await run(root, ['check']);
    assert.equal(ok.code, 0, ok.out + ok.err);
  });
});

test('the owner\'s takes since the base, a replace among them, and edits of what the yes does not cover pass; a hand edit after them does not', async () => {
  await withBaseRepo(async (root) => {
    assert.equal((await run(root, ['take', 'nothing-without-a-reason'])).code, 0);
    // A new decision replaces it and sets its principle again: the take moves the id to the new entry's adds.
    writeJson(root, 'decisions/fewer-grants.json', {
      asks: 'What may a piece of Ravine be given, once more?',
      answer: 'Only what a reason names.',
      replaces: ['nothing-without-a-reason'],
      sets: [{ in: 'principles', id: 'least-privilege', says: 'Nothing is given without a reason it names.', asks: 'Which reason names it?', known_as: 'least privilege' }],
    });
    const order = readJson(root, 'order.json');
    writeJson(root, 'order.json', { stages: order.stages.map((stage, i) => (i === 0 ? { ...stage, entries: [...stage.entries, 'fewer-grants'] } : stage)) });
    commit(root, 'Plan: fewer-grants');
    const taken = await run(root, ['take', 'fewer-grants']);
    assert.equal(taken.code, 0, taken.out + taken.err);
    assert.deepEqual(readJson(root, 'decisions/fewer-grants.json').adds, ['least-privilege']);
    // What the owner's yes does not cover: a word's not, a principle's known_as and why, a property's kind, from and check.
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'rule' ? { ...w, not: ['law'] } : w)));
    writeJson(root, 'principles.json', readJson(root, 'principles.json').map((p) => (p.id === 'least-privilege' ? { ...p, known_as: 'POLA', why: 'Less to leak.' } : p)));
    writeJson(root, 'record/properties.json', readJson(root, 'record/properties.json').map((p) => (p.id === 'classifier-never-acts' ? { ...p, kind: 'safety', from: 'least-privilege', check: ['types'] } : p)));
    commit(root, 'Plan: what the yes does not cover');
    const ok = await run(root, ['check']);
    assert.equal(ok.code, 0, ok.out + ok.err);
    // The principle given back by hand to the entry the take moved it from.
    writeJson(root, 'decisions/fewer-grants.json', (({ adds: _adds, ...rest }) => rest)(readJson(root, 'decisions/fewer-grants.json')));
    writeJson(root, 'decisions/nothing-without-a-reason.json', { ...readJson(root, 'decisions/nothing-without-a-reason.json'), adds: ['least-privilege'] });
    commit(root, 'Plan: tidy');
    await refused(root, 'least-privilege given back by hand');
  });
});
