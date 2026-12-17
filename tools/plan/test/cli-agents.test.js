import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { canonicalText } from '../model/canonical.js';
import { canonicalFile, cleanup, git, run, temp } from './helpers.js';
import { clean, head, readJson, withRepo, writeJson } from './cli-helpers.js';
test('take --by agents writes the key after the verdict and commits "docs(plan): agents take <id>"; drop --by agents "docs(plan): agents drop <id>"; the check passes after', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    const taken = await run(root, ['take', 'linux-vm-engine', '--by', 'agents']);
    assert.equal(taken.code, 0, taken.out + taken.err);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): agents take linux-vm-engine');
    assert.match(taken.out, /^docs\(plan\): agents take linux-vm-engine/);
    assert.deepEqual(git(root, 'show', '--name-only', '--format=', 'HEAD').trim().split('\n').sort(), ['plan/engine/decisions/linux-vm-engine.json']);
    const file = readJson(root, 'engine/decisions/linux-vm-engine.json');
    const keys = Object.keys(file);
    assert.equal(file.verdict, 'take');
    assert.equal(keys[keys.indexOf('verdict') + 1], 'by');
    assert.equal(file.by, 'agents');
    assert.equal(readFileSync(join(root, 'plan/engine/decisions/linux-vm-engine.json'), 'utf8'), canonicalText(canonicalFile('engine/decisions/linux-vm-engine.json')(file)));
    assert.equal((await run(root, ['check'])).code, 0);

    const dropped = await run(root, ['drop', 'no-detour', '--by=agents']);
    assert.equal(dropped.code, 0, dropped.out + dropped.err);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): agents drop no-detour');
    assert.equal(readJson(root, 'record/decisions/no-detour.json').by, 'agents');
    assert.equal((await run(root, ['check'])).code, 0);
    // Without --by, both are the owner's as ever.
    assert.equal((await run(root, ['take', 'losses-show'])).code, 0);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): owner take losses-show');
    assert.equal(Object.hasOwn(readJson(root, 'record/decisions/losses-show.json'), 'by'), false);
  });
});

test('the owner\'s plain take confirms what the agents took, and the plain drop what they dropped: "docs(plan): owner take <id>", by gone, the check passes', async () => {
  await withRepo(async (root) => {
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    assert.equal((await run(root, ['take', 'linux-vm-engine', '--by', 'agents'])).code, 0);
    assert.equal((await run(root, ['drop', 'no-detour', '--by', 'agents'])).code, 0);
    const confirmed = await run(root, ['take', 'linux-vm-engine']);
    assert.equal(confirmed.code, 0, confirmed.out + confirmed.err);
    assert.match(confirmed.out, /^docs\(plan\): owner take linux-vm-engine/);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): owner take linux-vm-engine');
    assert.deepEqual(git(root, 'show', '--name-only', '--format=', 'HEAD').trim().split('\n'), ['plan/engine/decisions/linux-vm-engine.json']);
    const file = readJson(root, 'engine/decisions/linux-vm-engine.json');
    assert.equal(file.verdict, 'take');
    assert.equal(Object.hasOwn(file, 'by'), false);
    assert.equal((await run(root, ['check'])).code, 0);
    const reversed = await run(root, ['drop', 'no-detour']);
    assert.equal(reversed.code, 0, reversed.out + reversed.err);
    assert.equal(git(root, 'log', '-1', '--format=%s').trim(), 'docs(plan): owner drop no-detour');
    assert.deepEqual(readJson(root, 'record/decisions/no-detour.json').verdict, 'drop');
    assert.equal(Object.hasOwn(readJson(root, 'record/decisions/no-detour.json'), 'by'), false);
    assert.equal((await run(root, ['check'])).code, 0);
    // The owner's own verdict: nothing to do.
    const before = head(root);
    assert.match((await run(root, ['take', 'linux-vm-engine'])).out, /already taken/);
    assert.equal(head(root), before);
    // And now the agents may not touch what the owner confirmed.
    const refused = await run(root, ['drop', 'linux-vm-engine', '--by', 'agents']);
    assert.equal(refused.code, 1);
    assert.match(refused.err, /ruled on by the owner/);
    assert.equal(head(root), before);
  });
});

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
