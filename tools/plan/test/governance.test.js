// The owner's verdicts against an agent that tries to get past them: the history the agents' verdict
// is checked against must be the whole merged history, and a decided entry stays in the plan.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { checkChange } from '../check/index.js';
import { basePlan, filesOf, git } from './helpers.js';
import { agentsKeptOut, head, LINUX as NAME, ownerTakesThenClears, withBaseRepo as withRepo } from './governance-helpers.js';

test('an owner\'s verdict on a merged branch, edited out on that branch before the merge, still keeps the agents out', async () => {
  await withRepo(async (root) => {
    git(root, 'checkout', '-q', '-b', 'side');
    await ownerTakesThenClears(root);
    git(root, 'checkout', '-q', 'main');
    git(root, 'merge', '-q', '--no-ff', '-m', 'Merge branch side', 'side');
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    await agentsKeptOut(root, /linux-vm-engine was ruled on by the owner/);
  });
});

test('a replace ref or a graft that hides the owner\'s commit does not let the agents in', async () => {
  await withRepo(async (root) => {
    const base = head(root);
    const owner = await ownerTakesThenClears(root);
    // A stand-in for the owner's commit, with the same subject and the base's tree.
    const fake = git(root, 'commit-tree', `${base}^{tree}`, '-p', base, '-m', 'docs(plan): owner take linux-vm-engine').trim();
    git(root, 'replace', owner, fake);
    await agentsKeptOut(root, /linux-vm-engine was ruled on by the owner/);
    git(root, 'replace', '-d', owner);
    // A graft that makes the edit's parent the base, so the owner's commit is skipped.
    writeFileSync(join(root, '.git', 'info', 'grafts'), `${head(root)} ${base}\n`);
    await agentsKeptOut(root, /linux-vm-engine was ruled on by the owner/);
  });
});

test('an entry that has a verdict in the merged plan may not be deleted: its file stays, and what it settled changes through a new decision', () => {
  const plan = basePlan();
  for (const verdict of ['take', 'drop']) {
    const base = { ...plan, [NAME]: { ...plan[NAME], verdict } };
    const now = { ...base, [NAME]: undefined, 'engine/decisions/linux-vm-engine.md': undefined };
    now['order.json'] = { stages: base['order.json'].stages.map((stage) => ({ ...stage, entries: stage.entries.filter((id) => id !== 'linux-vm-engine') })) };
    const { errors } = checkChange(filesOf(now), filesOf(base), {});
    assert.ok(errors.some((e) => e.file === `plan/${NAME}` && /linux-vm-engine/.test(e.message)), `${verdict}: ${JSON.stringify(errors)}`);
    // An entry with no verdict may still be removed, and a move to another part is no removal.
    const open = { ...plan };
    const without = { ...open, [NAME]: undefined, 'engine/decisions/linux-vm-engine.md': undefined, 'order.json': now['order.json'] };
    assert.deepEqual(checkChange(filesOf(without), filesOf(open), {}).errors, []);
    const moved = { ...base, [NAME]: undefined, 'record/decisions/linux-vm-engine.json': base[NAME] };
    assert.deepEqual(checkChange(filesOf(moved), filesOf(base), {}).errors, []);
  }
});
