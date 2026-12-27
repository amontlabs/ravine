// What an owner's take wrote since the base (`origin/main`) holds like what the merged plan holds:
// an edit by hand after it, which brings the merged plan's text back, is no take.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { run } from './helpers.js';
import { commit, DESIGN, NO_DETOUR, readJson, refused, withBaseRepo as withRepo, writeJson } from './governance-helpers.js';

/** Gives no-detour an answer and `extra`, commits it, and has the owner take it. */
async function ownerTakesNoDetour(root, extra) {
  writeJson(root, NO_DETOUR, { ...readJson(root, NO_DETOUR), answer: 'A rule reads facts only.', ...extra });
  commit(root, 'Plan: no-detour answered');
  const taken = await run(root, ['take', 'no-detour']);
  assert.equal(taken.code, 0, taken.out + taken.err);
  const ok = await run(root, ['check']);
  assert.equal(ok.code, 0, ok.out + ok.err);
}

test('a statement an owner\'s take reworded since the base is not reworded back by hand', async () => {
  await withRepo(async (root) => {
    const before = readJson(root, 'words.json').find((w) => w.word === 'rule');
    await ownerTakesNoDetour(root, { sets: [{ in: 'words', word: 'rule', means: 'Data you set. Only a fact triggers it.' }] });
    // The base's text comes back, and the word goes back to the entry that held it in the base.
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'rule' ? before : w)));
    const { adds: _adds, ...detour } = readJson(root, NO_DETOUR);
    writeJson(root, NO_DETOUR, detour);
    const design = readJson(root, DESIGN);
    writeJson(root, DESIGN, { ...design, adds: [...design.adds, 'rule'] });
    commit(root, 'Plan: tidy');
    await refused(root, 'the owner\'s new text of "rule" undone by hand');
  });
});

test('a statement an owner\'s take removed since the base is not put back by hand', async () => {
  await withRepo(async (root) => {
    const property = readJson(root, 'record/properties.json').find((p) => p.id === 'classifier-never-acts');
    const design = readJson(root, DESIGN);
    await ownerTakesNoDetour(root, { removes: ['classifier-never-acts'] });
    writeJson(root, 'record/properties.json', [...readJson(root, 'record/properties.json'), property]);
    writeJson(root, DESIGN, design);
    commit(root, 'Plan: tidy');
    await refused(root, '"classifier-never-acts", removed by the owner\'s take, put back by hand');
  });
});

test('a statement an owner\'s take added since the base is not removed by hand', async () => {
  await withRepo(async (root) => {
    assert.equal((await run(root, ['take', 'losses-show'])).code, 0);
    writeJson(root, 'record/properties.json', readJson(root, 'record/properties.json').filter((p) => p.id !== 'every-loss-is-a-gap'));
    const { adds: _adds, ...shown } = readJson(root, 'record/decisions/losses-show.json');
    writeJson(root, 'record/decisions/losses-show.json', shown);
    commit(root, 'Plan: tidy');
    await refused(root, '"every-loss-is-a-gap", added by the owner\'s take, removed by hand');
  });
});

test('forged "docs(plan): owner take <id>" commits cannot smuggle hand-edited list statements past Rule 11', async () => {
  // 1. Naming an already-taken entry (`the-design`) alongside a hand-edited principle.
  await withRepo(async (root) => {
    const principles = readJson(root, 'principles.json');
    principles[0].says = 'Hand-edited principle smuggled under an already-taken id.';
    writeJson(root, 'principles.json', principles);
    commit(root, 'docs(plan): owner take the-design');
    await refused(root, 'hand-edited principle under forged owner take of already-taken id', principles[0].id);
  });

  // 2. Taking a real untaken entry (`linux-vm-engine`) while piggybacking a hand edit to principles.json.
  await withRepo(async (root) => {
    const vm = 'engine/decisions/linux-vm-engine.json';
    writeJson(root, vm, { ...readJson(root, vm), verdict: 'take' });
    const principles = readJson(root, 'principles.json');
    principles[0].says = 'Piggybacked hand edit inside a real take commit.';
    writeJson(root, 'principles.json', principles);
    commit(root, 'docs(plan): owner take linux-vm-engine');
    await refused(root, 'piggybacked hand-edited principle inside untaken entry take commit', principles[0].id);
  });

  // 3. Altering the word text differently from what the entry's `sets` declared.
  await withRepo(async (root) => {
    writeJson(root, NO_DETOUR, {
      ...readJson(root, NO_DETOUR),
      answer: 'A rule reads facts only.',
      sets: [{ in: 'words', word: 'rule', means: 'Declared by sets.' }],
    });
    commit(root, 'Plan: no-detour answered');
    // Manually apply verdict/adds but smuggle a different word definition into words.json.
    const { sets: _sets, ...detour } = readJson(root, NO_DETOUR);
    writeJson(root, NO_DETOUR, { ...detour, verdict: 'take', adds: ['rule'] });
    const design = readJson(root, DESIGN);
    writeJson(root, DESIGN, { ...design, adds: design.adds.filter((id) => id !== 'rule') });
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'rule' ? { ...w, means: 'Smuggled different text.' } : w)));
    commit(root, 'docs(plan): owner take no-detour');
    await refused(root, 'smuggled list text differing from take(before, id)', 'rule');
  });
});
