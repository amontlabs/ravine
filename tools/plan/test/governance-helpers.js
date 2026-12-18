import assert from 'node:assert/strict';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { canonicalText } from '../model/canonical.js';
import { canonicalFile, cleanup, copyBaseRepo, FAST_GIT_ENV, git, headHash, run } from './helpers.js';

// The command commits with the identity and config of its environment: a fixed one, and no user config.
Object.assign(process.env, FAST_GIT_ENV);

export const LINUX = 'engine/decisions/linux-vm-engine.json';
export const NO_DETOUR = 'record/decisions/no-detour.json';
export const MODEL_TOOL = 'engine/decisions/model-tool.json';
export const DESIGN = 'decisions/the-design.json';

export const readJson = (root, rel) => JSON.parse(readFileSync(join(root, 'plan', rel), 'utf8'));
export const writeJson = (root, rel, value) => writeFileSync(join(root, 'plan', rel), canonicalText(canonicalFile(rel)(value)));
export const head = (root) => headHash(root);
export const commit = (root, subject) => {
  git(root, 'add', '-A');
  git(root, 'commit', '-q', '-m', subject);
};

/** A git repository holding the sample plan, with origin/main at its first commit, removed after the body. */
export async function withBaseRepo(body) {
  const root = copyBaseRepo();
  try {
    mkdirSync(join(root, '.git', 'refs', 'remotes', 'origin'), { recursive: true });
    writeFileSync(join(root, '.git', 'refs', 'remotes', 'origin', 'main'), `${head(root)}\n`);
    await body(root);
  } finally {
    cleanup(root);
  }
}

/** The owner takes linux-vm-engine, then an edit takes the verdict away; returns the owner's commit. */
export async function ownerTakesThenClears(root) {
  assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
  const owner = head(root);
  const { verdict: _verdict, ...bare } = readJson(root, LINUX);
  writeJson(root, LINUX, { ...bare, answer: 'libkrun.' });
  git(root, 'commit', '-q', '-am', 'Plan: reword linux-vm-engine');
  return owner;
}

/** --by agents is refused on linux-vm-engine, and an agents' verdict written by hand fails the check with `message`. */
export async function agentsKeptOut(root, message) {
  const before = head(root);
  for (const kind of ['take', 'drop']) {
    const refused = await run(root, [kind, 'linux-vm-engine', '--by', 'agents']);
    assert.equal(refused.code, 1, `${kind}: ${refused.out}${refused.err}`);
    assert.match(refused.err, message);
    assert.equal(head(root), before);
  }
  writeJson(root, LINUX, { ...readJson(root, LINUX), verdict: 'take', by: 'agents' });
  git(root, 'commit', '-q', '-am', 'docs(plan): agents take linux-vm-engine');
  const checked = JSON.parse((await run(root, ['check', '--json'])).out);
  assert.equal(checked.ok, false, 'the check accepted an agents\' verdict on an entry the owner ruled on');
  assert.ok(checked.errors.some((e) => e.field === 'by'), JSON.stringify(checked.errors));
  git(root, 'reset', '-q', '--hard', before);
}

export async function checked(root) {
  const result = await run(root, ['check', '--json']);
  return JSON.parse(result.out);
}

export async function passes(root, what) {
  const result = await checked(root);
  assert.equal(result.ok, true, `${what}: ${JSON.stringify(result.errors)}`);
}

export async function refused(root, what, field) {
  const result = await checked(root);
  assert.equal(result.ok, false, `${what}: the check accepted it`);
  if (field) assert.ok(result.errors.some((e) => e.field === field), `${what}: no error on ${field}: ${JSON.stringify(result.errors)}`);
}
