import { test } from 'node:test';
import assert from 'node:assert/strict';
import { git, run } from './helpers.js';
import { problems, readJson, withRepo, writeJson } from './cli-helpers.js';
const EVIDENCE_NAME = 'engine/decisions/linux-vm-engine.json';

test('evidence: a take on a branch, with main editing only the suggest of the entry, still counts after the merge', async () => {
  const name = EVIDENCE_NAME;
  await withRepo(async (root) => {
    // Taken on a branch while main edits only the suggest of the same entry, then merged.
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    git(root, 'checkout', '-q', '-b', 'owner', 'main');
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    git(root, 'checkout', '-q', 'main');
    writeJson(root, name, { ...readJson(root, name), suggest: { verdict: 'take', why: 'It is the engine we know.' } });
    git(root, 'commit', '-q', '-am', 'Suggest a take');
    try {
      git(root, 'merge', '--no-commit', '--no-ff', 'owner');
    } catch {
      // The suggest and the verdict are neighbours in the file: the merge is resolved by hand below.
    }
    writeJson(root, name, { ...JSON.parse(git(root, 'show', `owner:plan/${name}`)), suggest: { verdict: 'take', why: 'It is the engine we know.' } });
    git(root, 'add', 'plan');
    git(root, 'commit', '-q', '-m', 'Merge branch owner');
    assert.equal(readJson(root, name).verdict, 'take');
    assert.equal(readJson(root, name).suggest.verdict, 'take');
    assert.deepEqual(await problems(root), []);
  });
});

test('evidence: a take still counts when the file and notes of the entry were moved to another part', async () => {
  const name = EVIDENCE_NAME;
  await withRepo(async (root) => {
    // Taken, then the file and its notes moved to another part, id and content unchanged.
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const taken = await run(root, ['take', 'linux-vm-engine']);
    assert.equal(taken.code, 0, taken.err);
    git(root, 'mv', 'plan/engine/decisions/linux-vm-engine.json', 'plan/record/decisions/linux-vm-engine.json');
    git(root, 'mv', 'plan/engine/decisions/linux-vm-engine.md', 'plan/record/decisions/linux-vm-engine.md');
    git(root, 'commit', '-q', '-m', 'Move linux-vm-engine to the record');
    assert.deepEqual(await problems(root), []);
  });
});

test('evidence: a typed take for one answer is refused when the merge is resolved to it over the take of another', async () => {
  const name = EVIDENCE_NAME;
  await withRepo(async (root) => {
    // A typed take for answer A on one branch, the owner's take of answer B on another, the merge resolved to A.
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const before = readJson(root, name);
    git(root, 'checkout', '-q', '-b', 'typed');
    writeJson(root, name, { ...before, answer: 'Answer A.', verdict: 'take' });
    git(root, 'commit', '-q', '-am', 'Plan: typed take');
    git(root, 'checkout', '-q', 'main');
    git(root, 'checkout', '-q', '-b', 'owner');
    writeJson(root, name, { ...before, answer: 'Answer B.' });
    git(root, 'commit', '-q', '-am', 'Plan: answer B');
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    git(root, 'checkout', '-q', 'main');
    git(root, 'merge', '-q', '--no-ff', '-m', 'Merge branch owner', 'owner');
    try {
      git(root, 'merge', '--no-commit', '--no-ff', 'typed');
    } catch {
      // The two branches wrote the same lines: the merge is resolved by hand below.
    }
    writeJson(root, name, { ...before, answer: 'Answer A.', verdict: 'take' });
    git(root, 'add', 'plan');
    git(root, 'commit', '-q', '-m', 'Merge branch typed');
    assert.equal(readJson(root, name).answer, 'Answer A.');
    assert.deepEqual(await problems(root), [`plan/${name} verdict`]);
  });
});

test('evidence: the ruled text edited and then put back as it was still counts', async () => {
  const name = EVIDENCE_NAME;
  await withRepo(async (root) => {
    // The owner takes, the text is edited and then put back as it was: it holds what the owner ruled on.
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    const ruled = readJson(root, name);
    writeJson(root, name, { ...ruled, answer: 'Something else.' });
    git(root, 'commit', '-q', '-am', 'Edit the answer');
    assert.ok((await problems(root)).length > 0);
    writeJson(root, name, ruled);
    git(root, 'commit', '-q', '-am', 'Put it back');
    assert.deepEqual(await problems(root), []);
  });
});
