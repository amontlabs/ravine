import { test } from 'node:test';
import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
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

test('plan check fails closed when .git exists at root and git cannot run (never silently skips rule 11)', async () => {
  await withRepo(async (root) => {
    const entry = readJson(root, 'engine/decisions/engine-language.json');
    writeJson(root, 'engine/decisions/engine-language.json', { ...entry, answer: 'Rust.' });
    const prevPath = process.env.PATH;
    process.env.PATH = '';
    try {
      const res = await run(root, ['check']);
      assert.equal(res.code, 1);
      assert.match(res.err, /git could not read/);
    } finally {
      process.env.PATH = prevPath;
    }
  });
});
