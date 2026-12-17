import { test } from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { canonicalText } from '../model/canonical.js';
import { basePlan, canonicalFile, cleanup, git, initRepo, run, temp, writePlan } from './helpers.js';
import { clean, head, readJson, withRepo } from './cli-helpers.js';
test('a symbolic link under plan/ stops every command, and take writes nothing outside plan/', async () => {
  const outside = temp('plan-outside-');
  const files = basePlan();
  const properties = canonicalText(canonicalFile('record/properties.json')(files['record/properties.json']));
  delete files['record/properties.json'];
  const root = writePlan(files);
  try {
    writeFileSync(join(outside, 'properties.json'), properties);
    symlinkSync(join(outside, 'properties.json'), join(root, 'plan', 'record', 'properties.json'));
    initRepo(root);
    const before = head(root);
    const taken = await run(root, ['take', 'losses-show']);
    assert.equal(taken.code, 1);
    assert.match(taken.err, /plan\/record\/properties\.json: -: a symbolic link/);
    assert.equal(readFileSync(join(outside, 'properties.json'), 'utf8'), properties);
    assert.equal(head(root), before);
    assert.ok(clean(root));
    for (const argv of [['check'], [], ['drop', 'no-detour'], ['show', 'the-design']]) assert.equal((await run(root, argv)).code, 1, argv.join(' '));
  } finally {
    cleanup(root);
    cleanup(outside);
  }
});

test('uncommitted changes are found whatever the settings: untracked files hidden by config', async () => {
  await withRepo(async (root) => {
    const before = head(root);
    git(root, 'config', 'status.showUntrackedFiles', 'no');
    writeFileSync(join(root, 'plan', 'engine', 'decisions', 'engine-language.md'), 'Notes, never committed.\n');
    const untracked = await run(root, ['take', 'losses-show']);
    assert.equal(untracked.code, 1);
    assert.match(untracked.err, /uncommitted changes \(plan\/engine\/decisions\/engine-language\.md\)/);
    assert.equal(head(root), before);
  });
});

test('uncommitted changes are found: a rename from a dot-named file to a file the reader reads', async () => {
  await withRepo(async (root) => {
    // Committed under a dot name, which the reader skips, then staged as a file it reads.
    writeFileSync(join(root, 'plan', '.draft'), 'Notes for the engine language.\n');
    git(root, 'add', 'plan/.draft');
    git(root, 'commit', '-q', '-m', 'Draft');
    git(root, 'mv', 'plan/.draft', 'plan/engine/decisions/engine-language.md');
    const before = head(root);
    const renamed = await run(root, ['take', 'losses-show']);
    assert.equal(renamed.code, 1);
    assert.match(renamed.err, /uncommitted changes \(plan\/engine\/decisions\/engine-language\.md\)/);
    assert.equal(head(root), before);
    // A dot-named file alone, which the reader skips too, does not count.
    git(root, 'mv', 'plan/engine/decisions/engine-language.md', 'plan/.draft');
    writeFileSync(join(root, 'plan', '.DS_Store'), 'x');
    assert.equal((await run(root, ['take', 'losses-show'])).code, 0);
  });
});

test('when git cannot say whether plan/ is clean, the verdict is refused', async () => {
  await withRepo(async (root) => {
    const before = head(root);
    writeFileSync(join(root, '.git', 'index'), 'not an index');
    const { code, err } = await run(root, ['take', 'losses-show']);
    assert.equal(code, 1);
    assert.match(err, /could not say whether plan\/ has uncommitted changes/);
    assert.equal(git(root, 'rev-parse', 'HEAD').trim(), before);
    assert.equal(readJson(root, 'record/decisions/losses-show.json').verdict, undefined);
    assert.equal(readJson(root, 'record/properties.json').length, 4);
  });
});

test('the files of a verdict are written all or none: when one cannot be written, the earlier ones are put back', async () => {
  await withRepo(async (root) => {
    const before = head(root);
    // take losses-show writes record/properties.json, then the entry: the entry cannot be written.
    const entry = join(root, 'plan', 'record', 'decisions', 'losses-show.json');
    chmodSync(entry, 0o444);
    try {
      const { code, err } = await run(root, ['take', 'losses-show']);
      assert.equal(code, 1);
      assert.match(err, /could not write plan\/record\/decisions\/losses-show\.json/);
      assert.match(err, /nothing changed/);
    } finally {
      chmodSync(entry, 0o644);
    }
    assert.equal(head(root), before);
    assert.ok(clean(root), git(root, 'status', '--porcelain'));
  });
});

test('rule 9 in the repository: an at that is a directory, or a link that leads outside, is an error', async () => {
  const outside = temp('plan-outside-');
  const files = basePlan();
  files['record/properties.json'][0].at = ['engine'];
  files['record/properties.json'][1].at = ['engine/out.zig'];
  files['record/properties.json'][2].at = ['engine/in.zig'];
  files['record/properties.json'][3].at = ['engine/real.zig'];
  const root = writePlan(files);
  try {
    writeFileSync(join(outside, 'out.zig'), 'x');
    mkdirSync(join(root, 'engine'));
    writeFileSync(join(root, 'engine', 'real.zig'), 'x');
    symlinkSync(join(outside, 'out.zig'), join(root, 'engine', 'out.zig'));
    symlinkSync('real.zig', join(root, 'engine', 'in.zig'));
    initRepo(root);
    const { code, out } = await run(root, ['check', '--json']);
    assert.equal(code, 1);
    assert.deepEqual(JSON.parse(out).errors.map((e) => `${e.field}: ${e.message}`), [
      '[0].at[0]: "engine" is not a regular file of the repository',
      '[1].at[0]: "engine/out.zig" is not a regular file of the repository',
    ]);
  } finally {
    cleanup(root);
    cleanup(outside);
  }
});
