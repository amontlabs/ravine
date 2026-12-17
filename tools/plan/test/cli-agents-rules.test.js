import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { basePlan, cleanup, git, run, writePlan } from './helpers.js';
import { clean, head, readJson, withRepo, writeJson } from './cli-helpers.js';
test('--by agents refuses a feature, and the check refuses a hand-written agents\' verdict on one', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const before = head(root);
    for (const kind of ['take', 'drop']) {
      const refused = await run(root, [kind, 'start-computer', '--by', 'agents']);
      assert.equal(refused.code, 1, kind);
      assert.match(refused.err, /a feature is the owner's to decide/);
      assert.equal(head(root), before);
      assert.ok(clean(root));
    }
    const name = 'engine/features/start-computer.json';
    writeJson(root, name, { ...readJson(root, name), verdict: 'take', by: 'agents' });
    git(root, 'commit', '-q', '-am', 'docs(plan): agents take start-computer');
    const checked = JSON.parse((await run(root, ['check', '--json'])).out);
    assert.ok(checked.errors.some((e) => e.file === `plan/${name}` && e.field === 'by' && /on a feature/.test(e.message)), JSON.stringify(checked.errors));
  });
});

test('--by agents refuses an entry that sets a principle, a property or a word, and the check refuses a hand-written agents\' verdict on one', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const before = head(root);
    for (const argv of [['take', 'losses-show', '--by', 'agents'], ['drop', 'losses-show', '--by', 'agents'], ['take', 'nothing-without-a-reason', '--by', 'agents']]) {
      const refused = await run(root, argv);
      assert.equal(refused.code, 1, argv.join(' '));
      assert.match(refused.err, /principles, properties or words: those are the owner's/);
      assert.equal(head(root), before);
      assert.ok(clean(root));
    }
    // A drop the agents wrote by hand keeps the sets: the check refuses it.
    const name = 'record/decisions/losses-show.json';
    writeJson(root, name, { ...readJson(root, name), verdict: 'drop', by: 'agents' });
    git(root, 'commit', '-q', '-am', 'docs(plan): agents drop losses-show');
    const checked = JSON.parse((await run(root, ['check', '--json'])).out);
    assert.ok(checked.errors.some((e) => e.file === `plan/${name}` && e.field === 'by' && /principles, properties or words/.test(e.message)), JSON.stringify(checked.errors));
    // The owner may.
    git(root, 'reset', '-q', '--hard', before);
    assert.equal((await run(root, ['drop', 'losses-show'])).code, 0);
  });
});

test('drop --by agents on an entry the owner took is refused and writes nothing; a --by other than agents is wrong use', async () => {
  await withRepo(async (root) => {
    const before = head(root);
    const refused = await run(root, ['drop', 'engine-language', '--by', 'agents']);
    assert.equal(refused.code, 1);
    assert.match(refused.err, /ruled on by the owner/);
    assert.equal(head(root), before);
    assert.ok(clean(root));
    for (const argv of [['take', 'linux-vm-engine', '--by', 'owner'], ['drop', 'linux-vm-engine', '--by', ''], ['take', 'linux-vm-engine', '--by'], ['take', 'linux-vm-engine', '--by', 'agents', '--by', 'agents']]) {
      assert.equal((await run(root, argv)).code, 2, argv.join(' '));
    }
    assert.equal(head(root), before);
    assert.equal((await run(root, ['take', '--by', 'agents', 'linux-vm-engine'])).code, 0);
  });
});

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

test('plan check refuses a TLA+ model file under engine/, committed or not, and ignores one git ignores', async () => {
  await withRepo(async (root) => {
    mkdirSync(join(root, 'engine', 'src'), { recursive: true });
    writeFileSync(join(root, 'engine', 'src', 'main.zig'), 'pub fn main() void {}\n');
    assert.equal((await run(root, ['check'])).code, 0);
    writeFileSync(join(root, 'engine', '.gitignore'), '.zig-cache/\n');
    mkdirSync(join(root, 'engine', '.zig-cache'), { recursive: true });
    writeFileSync(join(root, 'engine', '.zig-cache', 'x.cfg'), 'x\n');
    assert.equal((await run(root, ['check'])).code, 0);
    writeFileSync(join(root, 'engine', 'src', 'Loop.tla'), '---- MODULE Loop ----\n====\n');
    const untracked = await run(root, ['check']);
    assert.equal(untracked.code, 1);
    assert.match(untracked.out, /^engine\/src\/Loop\.tla: -: a TLA\+ model file under engine\//m);
    git(root, 'add', '-A');
    git(root, 'commit', '-q', '-m', 'model');
    assert.equal((await run(root, ['check'])).code, 1);
  });
  // Outside git, the folder is walked.
  const root = writePlan(basePlan());
  try {
    mkdirSync(join(root, 'engine', 'spec'), { recursive: true });
    writeFileSync(join(root, 'engine', 'spec', 'Loop.cfg'), 'x\n');
    const outside = await run(root, ['check']);
    assert.equal(outside.code, 1);
    assert.match(outside.out, /^engine\/spec\/Loop\.cfg: -: a TLA\+ model file under engine\//m);
  } finally {
    cleanup(root);
  }
});
