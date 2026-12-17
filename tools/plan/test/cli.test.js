import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { basePlan, cleanup, git, initRepo, run, temp, writePlan } from './helpers.js';
import { clean, readJson, withRepo } from './cli-helpers.js';
test('plan --help lists the five commands; --json too', async () => {
  const { code, out } = await run(temp(), ['--help']);
  assert.equal(code, 0);
  for (const usage of ['plan ', 'plan show <id>', 'plan take <id> [--by agents]', 'plan drop <id> [--by agents]', 'plan check']) assert.ok(out.includes(`  ${usage}`), usage);
  const json = JSON.parse((await run(temp(), ['--help', '--json'])).out);
  assert.deepEqual(json.commands.map((item) => item.usage), ['plan', 'plan show <id>', 'plan take <id> [--by agents]', 'plan drop <id> [--by agents]', 'plan check']);
});

test('wrong use exits 2', async () => {
  await withRepo(async (root) => {
    for (const argv of [['nonsense'], ['show'], ['show', 'a', 'b'], ['take'], ['drop', 'a', 'b'], ['check', 'x'], ['check', '--nope'], ['next'], ['sync'], ['status'], ['--help', 'x']]) {
      assert.equal((await run(root, argv)).code, 2, argv.join(' '));
    }
  });
});

test('outside a plan the command refuses with 1', async () => {
  const dir = temp();
  try {
    const { code, err } = await run(dir, []);
    assert.equal(code, 1);
    assert.match(err, /no plan\/ found/);
  } finally {
    cleanup(dir);
  }
});

test('a plan that is a symbolic link stops the search for the root with the reader\'s error, dangling or not: no plan higher up is used', async () => {
  const outer = writePlan(basePlan());
  const target = writePlan(basePlan());
  try {
    initRepo(outer);
    const sub = join(outer, 'sub');
    mkdirSync(sub);
    for (const link of [join(outer, 'missing'), join(target, 'plan')]) {
      symlinkSync(link, join(sub, 'plan'));
      for (const argv of [['check'], [], ['show', 'the-design'], ['take', 'losses-show']]) {
        const { code, out, err } = await run(sub, argv);
        assert.equal(code, 1, `${link} ${argv.join(' ')}: ${out}`);
        assert.match(err, /plan\/: -: a symbolic link/, `${link} ${argv.join(' ')}`);
      }
      rmSync(join(sub, 'plan'));
    }
    assert.ok(clean(outer));
    assert.equal(git(outer, 'log', '-1', '--format=%s').trim(), 'Plan');
  } finally {
    cleanup(outer);
    cleanup(target);
  }
});

test('plan: a feature whose needs are all done is ready', async () => {
  const files = basePlan();
  files['engine/decisions/linux-vm-engine.json'] = { ...files['engine/decisions/linux-vm-engine.json'], verdict: 'take' };
  await withRepo(async (root) => {
    const json = JSON.parse((await run(root, ['--json'])).out);
    assert.deepEqual(json.ready, [{ id: 'start-computer', name: 'Start a computer' }]);
    assert.deepEqual(json.waiting, []);
    assert.match((await run(root, [])).out, /^Ready to build:\n {2}start-computer {2}Start a computer$/m);
  }, files);
});

test('plan: a feature is in one list only, and the lists come in order: being built, ready to build, waiting', async () => {
  const files = basePlan();
  files['engine/decisions/linux-vm-engine.json'] = { ...files['engine/decisions/linux-vm-engine.json'], verdict: 'take' };
  // start-computer is being built, list-computers is ready (its needs are done, its build has not started),
  // stop-computer waits for list-computers. They stand in the plan in the opposite order of the lists.
  files['engine/features/start-computer.json'] = { ...files['engine/features/start-computer.json'], started: '2026-11-18' };
  files['engine/features/list-computers.json'] = { name: 'List computers', what: 'Show the computers there are.', needs: ['linux-vm-engine'], verdict: 'take' };
  files['engine/features/stop-computer.json'] = { name: 'Stop a computer', what: 'Stop a computer that runs.', needs: ['list-computers'], verdict: 'take' };
  files['order.json'] = { ...files['order.json'], stages: files['order.json'].stages.map((stage) => (stage.id === 'app' ? { ...stage, entries: ['stop-computer', 'list-computers', 'start-computer'] } : stage)) };
  await withRepo(async (root) => {
    const json = JSON.parse((await run(root, ['--json'])).out);
    assert.deepEqual(json.building, [{ id: 'start-computer', name: 'Start a computer' }]);
    assert.deepEqual(json.ready, [{ id: 'list-computers', name: 'List computers' }]);
    assert.deepEqual(json.waiting, [{ id: 'stop-computer', name: 'Stop a computer', for: ['list-computers'] }]);
    const { out } = await run(root, []);
    const at = (text) => {
      const index = out.indexOf(text);
      assert.notEqual(index, -1, `${text} is not listed:\n${out}`);
      assert.equal(out.indexOf(text, index + 1), -1, `${text} is listed twice:\n${out}`);
      return index;
    };
    const lists = ['Being built:', 'Ready to build:', 'Waiting:'].map(at);
    assert.deepEqual(lists, [...lists].sort((a, b) => a - b));
    const [building, ready, waiting] = lists;
    const [started, list, stop] = ['start-computer  Start a computer', 'list-computers  List computers', 'stop-computer  waits for list-computers'].map(at);
    assert.ok(building < started && started < ready, 'start-computer is under Being built');
    assert.ok(ready < list && list < waiting, 'list-computers is under Ready to build');
    assert.ok(waiting < stop, 'stop-computer is under Waiting');
    assert.match((await run(root, ['show', 'start-computer'])).out, /^feature start-computer \(engine\): building, /);
    assert.equal(JSON.parse((await run(root, ['show', 'start-computer', '--json'])).out).status, 'building');
  }, files);
});

test('plan: the first entry with no verdict, the features ready and those that wait', async () => {
  await withRepo(async (root) => {
    const { code, out } = await run(join(root, 'plan'), []);
    assert.equal(code, 0);
    assert.match(out, /^Next: decision nothing-without-a-reason, stage ground$/m);
    assert.match(out, /start-computer {2}waits for linux-vm-engine/);
    const json = JSON.parse((await run(root, ['--json'])).out);
    assert.equal(json.next.id, 'nothing-without-a-reason');
    assert.equal(json.next.kind, 'decision');
    assert.equal(json.next.asks, basePlan()['decisions/nothing-without-a-reason.json'].asks);
    assert.deepEqual(json.building, []);
    assert.match(out, /^Being built: none\.$/m);
    assert.deepEqual(json.ready, []);
    assert.deepEqual(json.waiting, [{ id: 'start-computer', name: 'Start a computer', for: ['linux-vm-engine'] }]);
  });
});

test('plan: the next decision with no answer shows the statements it sets; with an answer, the answer', async () => {
  const files = basePlan();
  const { answer: _answer, ...onlySets } = files['decisions/nothing-without-a-reason.json'];
  files['decisions/nothing-without-a-reason.json'] = onlySets;
  await withRepo(async (root) => {
    const { code, out } = await run(root, []);
    assert.equal(code, 0);
    assert.match(out, /^ {2}sets:\n {4}principles: least-privilege: Nothing is given without a reason: no access, no visibility, no resource\.$/m);
    assert.doesNotMatch(out, /no answer yet/);
    const json = JSON.parse((await run(root, ['--json'])).out);
    assert.deepEqual(json.next.sets, onlySets.sets);
    assert.equal(json.next.answer, undefined);
  }, files);
  await withRepo(async (root) => {
    const { out } = await run(root, []);
    assert.match(out, /^ {2}answer: Nothing without a reason/m);
    assert.doesNotMatch(out, /sets:/);
  });
});

test('show: an entry with its needs, what needs it and what binds it; a statement with who adds and keeps it; an unknown id is 1', async () => {
  await withRepo(async (root) => {
    const entry = JSON.parse((await run(root, ['show', 'start-computer', '--json'])).out);
    assert.equal(entry.kind, 'feature');
    assert.equal(entry.status, 'taken');
    assert.equal(entry.stage, 'app');
    assert.deepEqual(entry.needs, [{ id: 'engine-language', status: 'taken' }, { id: 'linux-vm-engine', status: 'answered' }]);
    assert.ok(entry.binds.principles.some((p) => p.id === 'less-sure-less-power'));
    assert.ok(entry.binds.properties.some((p) => p.id === 'precaution-grants-nothing'));
    assert.deepEqual(entry.binds.decisions.map((d) => d.id).sort(), ['engine-language', 'the-design']);
    assert.ok(entry.notes);

    const needed = JSON.parse((await run(root, ['--json', 'show', 'linux-vm-engine'])).out);
    assert.deepEqual(needed.needed_by, [{ id: 'start-computer', status: 'taken' }]);

    const text = await run(root, ['show', 'start-computer']);
    assert.equal(text.code, 0);
    assert.match(text.out, /^feature start-computer \(engine\): taken, stage app, 8 of 8$/m);

    const statement = JSON.parse((await run(root, ['show', 'precaution-grants-nothing', '--json'])).out);
    assert.equal(statement.kind, 'property');
    assert.equal(statement.list, 'record/properties');
    assert.equal(statement.added_by, 'the-design');
    assert.deepEqual(statement.kept_by, ['start-computer']);

    assert.equal((await run(root, ['show', 'nothing-here'])).code, 1);
  });
});

test('show on a part: its taken entries as ids, then the ones with no verdict in order with the next marked, then its properties', async () => {
  await withRepo(async (root) => {
    const json = JSON.parse((await run(root, ['show', 'engine', '--json'])).out);
    assert.equal(json.kind, 'part');
    assert.equal(json.title, 'The engine');
    assert.deepEqual(json.taken, ['engine-language', 'start-computer']);
    assert.deepEqual(json.dropped, []);
    assert.equal(json.next, 'model-tool');
    assert.deepEqual(json.open, [
      { id: 'model-tool', kind: 'decision', status: 'open', text: 'Which tool checks the model of access?' },
      { id: 'linux-vm-engine', kind: 'decision', status: 'answered', text: 'Which VM engine runs Linux computers, on a Mac and on a Linux host?' },
    ]);
    assert.deepEqual(json.properties, []);

    const { code, out } = await run(root, ['show', 'engine']);
    assert.equal(code, 0);
    assert.equal(out, [
      'part engine: The engine',
      'What runs the computers, and what it is built with.',
      '',
      'Taken: 2',
      '  engine-language, start-computer',
      '',
      'To decide, in order:',
      'next  model-tool       decision  open       Which tool checks the model of access?',
      '      linux-vm-engine  decision  answered   Which VM engine runs Linux computers, on a Mac and on a Linux host?',
      '',
      'Properties: none.',
    ].join('\n'));

    const record = JSON.parse((await run(root, ['show', 'record', '--json'])).out);
    assert.deepEqual(record.taken, []);
    assert.deepEqual(record.open.map((entry) => entry.id), ['losses-show', 'no-detour']);
    assert.deepEqual(record.properties[0], { id: 'rule-reads-only-facts', says: 'A rule reads only facts.' });
    const text = (await run(root, ['show', 'record'])).out;
    assert.match(text, /^Taken: 0\.$/m);
    assert.match(text, /^next {2}losses-show {2}decision {2}answered {3}What does the record say when Ravine missed something\?$/m);
    assert.match(text, /^Properties:\n {2}rule-reads-only-facts: A rule reads only facts\.$/m);

    assert.equal((await run(root, ['show', 'engine', '--all'])).code, 2);
  });

  // A part named by a word: plan show on the id shows the part, with the word.
  const files = basePlan();
  files['parts.json'] = [...files['parts.json'], { id: 'fork', title: 'Forks', line: 'Copies of a computer.' }];
  files['fork/README.md'] = '# Forks\n';
  await withRepo(async (root) => {
    const { code, out } = await run(root, ['show', 'fork']);
    assert.equal(code, 0, out);
    assert.match(out, /^part fork: Forks\nCopies of a computer\.\nThe word "fork": /);
    const json = JSON.parse((await run(root, ['show', 'fork', '--json'])).out);
    assert.equal(json.kind, 'part');
    assert.equal(json.word.word, 'fork');
  }, files);
});

test('show on an entry: the entry and its notes first, then what binds it, the whole product\'s decisions as ids unless --all', async () => {
  await withRepo(async (root) => {
    const { out } = await run(root, ['show', 'linux-vm-engine']);
    const binds = out.indexOf('What binds it:');
    assert.ok(binds > out.indexOf('Notes:') && out.indexOf('Notes:') > out.indexOf('asks: '), out);
    assert.ok(out.indexOf('Needed by:') < binds);
    const after = out.slice(binds);
    assert.match(after, /^ {2}principle less-sure-less-power: The less sure the trigger, the less it may do\.$/m);
    assert.doesNotMatch(after, /Asks:/);
    assert.match(after, /^ {2}decision engine-language \(engine\): Zig\./m);
    assert.match(after, /^ {2}Taken decisions of the whole product \(plan show linux-vm-engine --all prints them\):\n {4}the-design$/m);
    assert.doesNotMatch(after, /The design of 18 November/);

    const all = (await run(root, ['show', 'linux-vm-engine', '--all'])).out;
    assert.match(all, /^ {2}Taken decisions of the whole product:\n {4}decision the-design: The design of 18 November 2026/m);

    // A taken decision with no answer shows the ids it adds.
    const files = basePlan();
    const { answer: _answer, ...noAnswer } = files['decisions/the-design.json'];
    files['decisions/the-design.json'] = noAnswer;
    files['engine/decisions/linux-vm-engine.json'] = { ...files['engine/decisions/linux-vm-engine.json'], needs: ['the-design'] };
    await withRepo(async (other) => {
      const shown = (await run(other, ['show', 'linux-vm-engine'])).out;
      assert.match(shown, /^ {2}decision the-design: adds computer, fork, boundary, /m);
      assert.doesNotMatch(shown, /whole product/);
      const json = JSON.parse((await run(other, ['show', 'linux-vm-engine', '--json'])).out);
      assert.ok(json.binds.decisions.find((d) => d.id === 'the-design').adds.includes('fork'));
    }, files);
  });
});

test('check: 0 on the sample, 1 with errors, --json, and an entry changed under its verdict against HEAD', async () => {
  await withRepo(async (root) => {
    const ok = await run(root, ['check']);
    assert.equal(ok.code, 0, ok.out + ok.err);
    assert.deepEqual(JSON.parse((await run(root, ['check', '--json'])).out).errors, []);

    const file = join(root, 'plan', 'engine', 'decisions', 'engine-language.json');
    const entry = readJson(root, 'engine/decisions/engine-language.json');
    writeFileSync(file, `${JSON.stringify({ ...entry, answer: 'Rust.' }, null, 2)}\n`);
    const changed = JSON.parse((await run(root, ['check', '--json'])).out);
    assert.equal(changed.ok, false);
    assert.ok(changed.errors.some((problem) => problem.file.includes('engine-language')));
    assert.equal((await run(root, ['check'])).code, 1);
  });
});
