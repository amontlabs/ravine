import { test } from 'node:test';
import assert from 'node:assert/strict';
import { copyFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { cleanup, git, run, temp } from './helpers.js';
import { clean, head, readJson, withRepo, writeJson } from './cli-helpers.js';

test('--by agents refuses an entry the owner ever ruled on, even after its verdict was edited out; the check refuses a hand-written agents\' verdict on it', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const name = 'engine/decisions/linux-vm-engine.json';
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    // An edit clears the owner's verdict; the history still says the owner ruled.
    const { verdict: _verdict, ...bare } = readJson(root, name);
    writeJson(root, name, bare);
    git(root, 'commit', '-q', '-am', 'Clear the verdict');
    const before = head(root);
    for (const kind of ['take', 'drop']) {
      const refused = await run(root, [kind, 'linux-vm-engine', '--by', 'agents']);
      assert.equal(refused.code, 1, kind);
      assert.match(refused.err, /linux-vm-engine was ruled on by the owner/);
      assert.match(refused.err, /a new decision that names linux-vm-engine in its replaces/);
      assert.equal(head(root), before);
      assert.ok(clean(root));
    }
    // The same by hand, under the agents' subject: the check refuses it.
    writeJson(root, name, { ...bare, verdict: 'take', by: 'agents' });
    git(root, 'commit', '-q', '-am', 'docs(plan): agents take linux-vm-engine');
    const checked = JSON.parse((await run(root, ['check', '--json'])).out);
    assert.equal(checked.ok, false);
    assert.ok(checked.errors.some((e) => e.field === 'by' && /the owner ruled on it before/.test(e.message)), JSON.stringify(checked.errors));
    // The owner's own take puts it right.
    git(root, 'reset', '-q', '--hard', before);
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    assert.equal((await run(root, ['check'])).code, 0);
  });
});

test('--by agents refuses an entry the owner ruled on when another entry\'s file once held the same bytes', async () => {
  await withRepo(async (root) => {
    const name = 'engine/decisions/linux-vm-engine.json';
    const copy = join(root, 'plan', 'engine/decisions/started-from-a-copy.json');
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    copyFileSync(join(root, 'plan', name), copy);
    git(root, 'add', copy);
    git(root, 'commit', '-q', '-m', 'Start a decision from a copy');
    git(root, 'rm', '-q', copy);
    git(root, 'commit', '-q', '-m', 'Drop the copy');
    const { verdict: _verdict, ...bare } = readJson(root, name);
    writeJson(root, name, bare);
    git(root, 'commit', '-q', '-am', 'Clear the verdict');
    // All of it is merged, so only the owner's ruling itself stands in the way.
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const before = head(root);
    const refused = await run(root, ['take', 'linux-vm-engine', '--by', 'agents']);
    assert.equal(refused.code, 1, refused.out);
    assert.match(refused.err, /linux-vm-engine was ruled on by the owner/);
    assert.equal(head(root), before);
  });
});

test('a shallow clone: --by agents refuses and the check refuses an agents\' verdict it cannot verify; a full clone accepts both', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    writeFileSync(join(root, 'NOTES.md'), 'more history\n');
    git(root, 'add', 'NOTES.md');
    git(root, 'commit', '-q', '-m', 'Notes');
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const dirs = [temp('plan-shallow-'), temp('plan-full-'), temp('plan-shallow-')];
    try {
      const [shallow, full, withVerdict] = dirs;
      git(root, 'clone', '-q', '--depth', '1', `file://${root}`, shallow);
      git(root, 'clone', '-q', `file://${root}`, full);
      assert.equal(git(shallow, 'rev-parse', '--is-shallow-repository').trim(), 'true');
      // The agents' command refuses on the shallow clone and writes nothing.
      const before = head(shallow);
      for (const kind of ['take', 'drop']) {
        const refused = await run(shallow, [kind, 'no-detour', '--by', 'agents']);
        assert.equal(refused.code, 1, kind);
        assert.match(refused.err, /full history is needed/);
        assert.equal(head(shallow), before);
        assert.ok(clean(shallow));
      }
      // The owner's own verdict needs no history.
      assert.equal((await run(shallow, ['drop', 'no-detour'])).code, 0);
      // The full clone accepts it.
      const accepted = await run(full, ['drop', 'no-detour', '--by', 'agents']);
      assert.equal(accepted.code, 0, accepted.out + accepted.err);
      assert.equal(git(full, 'log', '-1', '--format=%s').trim(), 'docs(plan): agents drop no-detour');

      // The check refuses an agents' verdict on a shallow clone, and accepts it on a full one.
      assert.equal((await run(root, ['take', 'linux-vm-engine', '--by', 'agents'])).code, 0);
      writeFileSync(join(root, 'NOTES.md'), 'and more\n');
      git(root, 'commit', '-q', '-am', 'Notes again');
      git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
      assert.equal((await run(root, ['check'])).code, 0);
      git(root, 'clone', '-q', '--depth', '1', `file://${root}`, withVerdict);
      const checked = JSON.parse((await run(withVerdict, ['check', '--json'])).out);
      assert.equal(checked.ok, false);
      assert.ok(checked.errors.some((e) => e.field === 'by' && /history.*not whole/.test(e.message)), JSON.stringify(checked.errors));
      git(withVerdict, 'fetch', '-q', '--unshallow');
      assert.equal((await run(withVerdict, ['check'])).code, 0);
    } finally {
      for (const dir of dirs) cleanup(dir);
    }
  });
});
