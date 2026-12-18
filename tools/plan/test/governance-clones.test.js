// Partial clones and hand-edited lists against the owner's verdicts.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { cleanup, git, run, temp } from './helpers.js';
import { agentsKeptOut, head, ownerTakesThenClears, readJson, withBaseRepo, writeJson } from './governance-helpers.js';

test('a partial clone, blobless or treeless, is not a whole history: --by agents refuses and the check refuses an agents\' verdict', async () => {
  await withBaseRepo(async (root) => {
    git(root, 'config', 'uploadpack.allowFilter', 'true');
    await ownerTakesThenClears(root);
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    for (const filter of ['blob:none', 'tree:0']) {
      const clone = temp('plan-partial-');
      try {
        git(root, 'clone', '-q', `--filter=${filter}`, `file://${root}`, clone);
        assert.equal(git(clone, 'rev-parse', '--is-shallow-repository').trim(), 'false');
        await agentsKeptOut(clone, /full history is needed/);
      } finally {
        cleanup(clone);
      }
    }
  });
});

test('a statement of the lists is added, reworded, moved or removed only by a take: an edit of the lists by hand fails the check', async () => {
  await withBaseRepo(async (root) => {
    const base = head(root);
    const refused = async (what, edit) => {
      edit();
      git(root, 'commit', '-q', '-am', 'Plan: tidy');
      const checked = JSON.parse((await run(root, ['check', '--json'])).out);
      assert.equal(checked.ok, false, `${what}: the check accepted it`);
      git(root, 'reset', '-q', '--hard', base);
    };
    const words = () => readJson(root, 'words.json');
    await refused('a word reworded', () => writeJson(root, 'words.json', words().map((w) => (w.word === 'rule' ? { ...w, means: 'Whatever an agent says.' } : w))));
    await refused('a principle reworded', () => writeJson(root, 'principles.json', [{ ...readJson(root, 'principles.json')[0], says: 'Agents may do anything.' }]));
    // A new principle, put in the adds of a decision the owner took long ago.
    await refused('a principle added under a taken decision', () => {
      writeJson(root, 'principles.json', [...readJson(root, 'principles.json'), { id: 'agents-decide', says: 'Agents decide everything.', asks: 'Did an agent decide it?' }]);
      const design = readJson(root, 'decisions/the-design.json');
      writeJson(root, 'decisions/the-design.json', { ...design, adds: [...design.adds, 'agents-decide'] });
    });
    await refused('a word removed', () => {
      writeJson(root, 'words.json', words().filter((w) => w.word !== 'opinion'));
      const design = readJson(root, 'decisions/the-design.json');
      writeJson(root, 'decisions/the-design.json', { ...design, adds: design.adds.filter((id) => id !== 'opinion') });
    });
    // The owner's take writes a property: the check passes. The same property reworded after it fails.
    assert.equal((await run(root, ['take', 'losses-show'])).code, 0);
    assert.equal((await run(root, ['check'])).code, 0);
    const properties = readJson(root, 'record/properties.json');
    writeJson(root, 'record/properties.json', properties.map((p) => (p.id === 'every-loss-is-a-gap' ? { ...p, says: 'Losses are fine.' } : p)));
    git(root, 'commit', '-q', '-am', 'Plan: tidy');
    assert.equal((await run(root, ['check'])).code, 1);
    // What the owner's yes does not cover is edited in the list: a property's check and at.
    git(root, 'reset', '-q', '--hard', 'HEAD~1');
    writeJson(root, 'record/properties.json', properties.map((p) => (p.id === 'every-loss-is-a-gap' ? { ...p, check: ['simulator', 'test'] } : p)));
    git(root, 'commit', '-q', '-am', 'Plan: every-loss-is-a-gap is also tested');
    const ok = await run(root, ['check']);
    assert.equal(ok.code, 0, ok.out + ok.err);
  });
});
