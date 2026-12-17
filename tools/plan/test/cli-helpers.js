import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { canonicalText } from '../model/canonical.js';
import { canonicalFile, cleanup, copyBaseRepo, FAST_GIT_ENV, git, initRepo, run, writePlan } from './helpers.js';

// The command commits with the identity and config of its environment: a fixed one, and no user config.
Object.assign(process.env, FAST_GIT_ENV);

export const readJson = (root, rel) => JSON.parse(readFileSync(join(root, 'plan', rel), 'utf8'));
export const head = (root) => git(root, 'rev-parse', 'HEAD').trim();
export const clean = (root) => git(root, 'status', '--porcelain') === '';
/** Writes a file of plan/ in canonical form. @param {string} root @param {string} rel @param {any} value */
export const writeJson = (root, rel, value) => writeFileSync(join(root, 'plan', rel), canonicalText(canonicalFile(rel)(value)));

/** The problems `plan check --json` lists, as `file field`. */
export const problems = async (root) => JSON.parse((await run(root, ['check', '--json'])).out).errors.map((e) => `${e.file} ${e.field}`);

/** A git repository holding the sample plan, removed after the body. */
export async function withRepo(body, files) {
  const root = files === undefined ? copyBaseRepo() : writePlan(files);
  try {
    if (files !== undefined) initRepo(root);
    await body(root);
  } finally {
    cleanup(root);
  }
}
