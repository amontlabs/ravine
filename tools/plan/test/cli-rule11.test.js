import { test } from 'node:test';
import assert from 'node:assert/strict';
import { rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { basePlan, git, run } from './helpers.js';
import { clean, head, readJson, withRepo, writeJson } from './cli-helpers.js';
test('rule 11 in the command reads origin/main when it exists, else HEAD', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const entry = readJson(root, 'engine/decisions/engine-language.json');
    writeJson(root, 'engine/decisions/engine-language.json', { ...entry, answer: 'Rust.' });
    git(root, 'commit', '-q', '-am', 'Rust');
    // HEAD holds the change: only a base of origin/main sees it.
    const changed = JSON.parse((await run(root, ['check', '--json'])).out);
    assert.deepEqual(changed.errors.map((e) => `${e.file} ${e.field}`), ['plan/engine/decisions/engine-language.json answer']);
    // A verdict on another entry is refused while the plan fails rule 11, and names the base.
    const taken = await run(root, ['take', 'losses-show']);
    assert.equal(taken.code, 1);
    assert.match(taken.err, /against origin\/main/);
    git(root, 'update-ref', '-d', 'refs/remotes/origin/main');
    assert.equal((await run(root, ['check'])).code, 0);
  });
});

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

test('rule 11 covers replaces: a change under the verdict is refused, and the owner\'s verdict after it lifts the rule', async () => {
  const files = basePlan();
  files['engine/decisions/zig-tooling.json'] = { asks: 'Which build tool?', answer: 'zig build.', verdict: 'take' };
  files['engine/decisions/zig-again.json'] = { asks: 'Which language now?', answer: 'Zig, still.', replaces: ['engine-language'], verdict: 'drop' };
  files['order.json'] = structuredClone(files['order.json']);
  files['order.json'].stages.at(-1).entries.push('zig-tooling', 'zig-again');
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const name = 'engine/decisions/zig-again.json';
    writeJson(root, name, { ...readJson(root, name), replaces: ['zig-tooling'] });
    const changed = JSON.parse((await run(root, ['check', '--json'])).out);
    assert.deepEqual(changed.errors.map((e) => `${e.file} ${e.field}`), [`plan/${name} replaces`]);
    // The verdict cleared with the change, then the owner's no again: the rule no longer applies.
    const { verdict: _verdict, ...entry } = readJson(root, name);
    writeJson(root, name, entry);
    git(root, 'commit', '-q', '-am', 'Plan: zig-again replaces zig-tooling');
    const dropped = await run(root, ['drop', 'zig-again']);
    assert.equal(dropped.code, 0, dropped.err);
    assert.equal((await run(root, ['check'])).code, 0);
  }, files);
});

test('a file under plan/ marked assume-unchanged or skip-worktree stops take and drop, which name it', async () => {
  await withRepo(async (root) => {
    const before = head(root);
    writeFileSync(join(root, 'plan', 'engine', 'README.md'), 'Edited, hidden from git status.\n');
    git(root, 'update-index', '--assume-unchanged', 'plan/engine/README.md');
    assert.ok(clean(root), 'git status no longer shows the edit');
    const assumed = await run(root, ['take', 'losses-show']);
    assert.equal(assumed.code, 1);
    assert.match(assumed.err, /plan\/engine\/README\.md/);
    assert.match(assumed.err, /assume-unchanged/);
    assert.equal(head(root), before);
    git(root, 'update-index', '--no-assume-unchanged', 'plan/engine/README.md');
    git(root, 'checkout', '--', 'plan/engine/README.md');

    writeFileSync(join(root, 'plan', 'record', 'README.md'), 'Edited, hidden from git status.\n');
    git(root, 'update-index', '--skip-worktree', 'plan/record/README.md');
    assert.ok(clean(root), 'git status no longer shows the edit');
    const skipped = await run(root, ['drop', 'no-detour']);
    assert.equal(skipped.code, 1);
    assert.match(skipped.err, /plan\/record\/README\.md/);
    assert.match(skipped.err, /skip-worktree/);
    assert.equal(head(root), before);
    git(root, 'update-index', '--no-skip-worktree', 'plan/record/README.md');
    git(root, 'checkout', '--', 'plan/record/README.md');
    assert.equal((await run(root, ['drop', 'no-detour'])).code, 0);
  });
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
