import { test } from 'node:test';
import assert from 'node:assert/strict';
import { git, run } from './helpers.js';
import { readJson, withRepo, writeJson } from './cli-helpers.js';

test('the check reads "docs(plan): agents take" as the evidence of a verdict with by agents, and nothing else: a by typed in, or a subject that does not match, fails', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    assert.equal((await run(root, ['take', 'linux-vm-engine', '--by', 'agents'])).code, 0);
    assert.equal((await run(root, ['check'])).code, 0);
    const name = 'engine/decisions/linux-vm-engine.json';
    const file = readJson(root, name);
    // The same file under the owner's subject: who wrote it is not the owner.
    git(root, 'commit', '-q', '--amend', '-m', 'docs(plan): owner take linux-vm-engine');
    assert.equal((await run(root, ['check'])).code, 1);
    git(root, 'commit', '-q', '--amend', '-m', 'docs(plan): agents take linux-vm-engine');
    assert.equal((await run(root, ['check'])).code, 0);
    // A file without by under the agents' subject.
    const { by: _by, ...owner } = file;
    writeJson(root, name, owner);
    git(root, 'commit', '-q', '-am', 'docs(plan): agents take linux-vm-engine');
    assert.equal((await run(root, ['check'])).code, 1);
  });
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    // by typed into a verdict the owner wrote, with no command.
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const name = 'engine/decisions/linux-vm-engine.json';
    writeJson(root, name, { ...readJson(root, name), by: 'agents' });
    const typed = JSON.parse((await run(root, ['check', '--json'])).out);
    assert.deepEqual(typed.errors.map((e) => `${e.file} ${e.field}`), [`plan/${name} by`]);
    // by with no verdict, and a by that is not agents.
    writeJson(root, name, { ...readJson(root, name), verdict: undefined, by: 'agents' });
    assert.match((await run(root, ['check'])).out, /by without a verdict/);
    writeJson(root, name, { ...readJson(root, name), verdict: 'take', by: 'owner' });
    assert.match((await run(root, ['check'])).out, /"owner" is not a value of by/);
  });
});
