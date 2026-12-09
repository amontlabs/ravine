// The tools typecheck (tsconfig.tools.json) refuses each fault planted in scripts/fixtures/typecheck,
// checked with the same compiler options through a config that extends it.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const website = join(import.meta.dirname, '..');
const fixture = join(website, 'scripts', 'fixtures', 'typecheck');
const tsc = join(website, 'node_modules', 'typescript', 'bin', 'tsc');

test('the tools typecheck refuses a missing import, a null dereference, a misspelled property and a wrong arity', () => {
  assert.equal(JSON.parse(readFileSync(join(fixture, 'tsconfig.json'), 'utf8')).extends, '../../../tsconfig.tools.json');
  const run = spawnSync(process.execPath, [tsc, '-p', join(fixture, 'tsconfig.json')], { cwd: website, encoding: 'utf8' });
  assert.notEqual(run.status, 0, run.stdout);
  const codes = [...run.stdout.matchAll(/fault\.mjs\((\d+),\d+\): error (TS\d+)/g)].map((m) => `${m[1]} ${m[2]}`);
  assert.deepEqual(codes, ['3 TS2307', '11 TS2531', '13 TS2551', '15 TS2554']);
});
