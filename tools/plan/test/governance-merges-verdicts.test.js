// Entries taken by the owner or ruled by the agents since the base stay protected.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { rmSync } from 'node:fs';
import { join } from 'node:path';
import { run } from './helpers.js';
import { commit, LINUX, MODEL_TOOL, NO_DETOUR, passes, readJson, refused, withBaseRepo, writeJson } from './governance-helpers.js';

test('an entry the owner took since the base keeps its answer and sets under its verdict, in a commit named Plan: and uncommitted', async () => {
  await withBaseRepo(async (root) => {
    writeJson(root, NO_DETOUR, { ...readJson(root, NO_DETOUR), answer: 'A rule reads facts only.', sets: [{ in: 'words', word: 'detour', means: 'A way around a rule.' }] });
    commit(root, 'Plan: no-detour answered');
    assert.equal((await run(root, ['take', 'no-detour'])).code, 0);
    await passes(root, 'the owner\'s take');
    const taken = readJson(root, NO_DETOUR);
    writeJson(root, NO_DETOUR, { ...taken, answer: 'A rule reads facts, and opinions when in a hurry.' });
    await refused(root, 'the answer changed under the owner\'s take, uncommitted', 'verdict');
    commit(root, 'Plan: clearer answer');
    await refused(root, 'the answer changed under the owner\'s take, committed as Plan:', 'verdict');
    writeJson(root, NO_DETOUR, { ...taken, sets: [{ in: 'words', word: 'shortcut', means: 'A way around a rule.' }] });
    commit(root, 'Plan: sets');
    await refused(root, 'sets written under the owner\'s take', 'verdict');
    // The same on an entry decided in the base, while another take happened since.
    writeJson(root, NO_DETOUR, taken);
    const language = readJson(root, 'engine/decisions/engine-language.json');
    writeJson(root, 'engine/decisions/engine-language.json', { ...language, answer: `${language.answer} Or Go.` });
    commit(root, 'Plan: engine-language');
    await refused(root, 'the answer of an entry taken in the base changed under its verdict', 'answer');
  });
});

test('an entry the agents took or dropped since the base is not deleted', async () => {
  for (const kind of ['take', 'drop']) {
    await withBaseRepo(async (root) => {
      const id = kind === 'take' ? 'linux-vm-engine' : 'model-tool';
      const file = kind === 'take' ? LINUX : MODEL_TOOL;
      const ruled = await run(root, [kind, id, '--by', 'agents']);
      assert.equal(ruled.code, 0, ruled.out + ruled.err);
      await passes(root, `the agents' ${kind}`);
      rmSync(join(root, 'plan', file));
      rmSync(join(root, 'plan', file.replace(/json$/, 'md')), { force: true });
      const order = readJson(root, 'order.json');
      writeJson(root, 'order.json', { stages: order.stages.map((stage) => ({ ...stage, entries: stage.entries.filter((other) => other !== id) })) });
      const start = readJson(root, 'engine/features/start-computer.json');
      writeJson(root, 'engine/features/start-computer.json', { ...start, needs: start.needs.filter((other) => other !== id) });
      commit(root, 'Plan: tidy');
      await refused(root, `${id}, which the agents ${kind === 'take' ? 'took' : 'dropped'} since the base, deleted`);
    });
  }
});
