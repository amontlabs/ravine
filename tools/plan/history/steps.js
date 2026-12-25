// Reads the steps of the plan's history from a git repository: the first-parent chain of HEAD, one
// step per commit that changed an entry's file or notes.

import { entryPath } from './paths.js';

// At most three git processes start, whatever the number of commits: is-shallow, log, cat-file.
const BUFFER = 1024 * 1024 * 1024;

/**
 * The environment of every git process that reads the history: a missing object is not fetched,
 * and neither replace refs nor grafts are followed, since either shows another history than the
 * one committed.
 */
export const HISTORY_ENV = Object.freeze({ GIT_NO_LAZY_FETCH: '1', GIT_NO_REPLACE_OBJECTS: '1', GIT_GRAFT_FILE: '/dev/null' });

/** @type {Map<string, string | null>} */
const EXEC_CACHE = new Map();

/**
 * Resolves `bin` across `pathEnv`, skipping unreadable directories, and preferring direct
 * Xcode/CLT git on Darwin when `!process.env.DEVELOPER_DIR` and PATH resolves `/usr/bin/git`.
 * @param {string} bin @param {string} [pathEnv] @returns {string | null}
 */
export function resolveExec(bin, pathEnv = process.env.PATH ?? '') {
  if (!bin) return null;
  const cacheKey = `${bin}\0${pathEnv}\0${process.env.DEVELOPER_DIR ?? ''}`;
  if (EXEC_CACHE.has(cacheKey)) return EXEC_CACHE.get(cacheKey) ?? null;
  const { accessSync, constants } = process.getBuiltinModule('node:fs');
  const { delimiter, join } = process.getBuiltinModule('node:path');
  const canExec = (/** @type {string} */ p) => {
    try {
      accessSync(p, constants.X_OK);
      return true;
    } catch {
      return false;
    }
  };
  /** @type {string | null} */
  let found = null;
  if (bin.includes('/')) {
    found = canExec(bin) ? bin : null;
  } else {
    for (const dir of pathEnv.split(delimiter)) {
      if (!dir) continue;
      const candidate = join(dir, bin);
      if (canExec(candidate)) {
        found = candidate;
        break;
      }
    }
    if (found === '/usr/bin/git' && bin === 'git' && process.platform === 'darwin' && !process.env.DEVELOPER_DIR) {
      for (const direct of ['/Applications/Xcode.app/Contents/Developer/usr/bin/git', '/Library/Developer/CommandLineTools/usr/bin/git']) {
        if (canExec(direct)) {
          found = direct;
          break;
        }
      }
    }
  }
  EXEC_CACHE.set(cacheKey, found);
  return found;
}

/**
 * Runs git on the repository at `root` with the environment of a history read, or null when there is
 * no git to run.
 * @param {string} root
 * @returns {((args: string[], input?: string) => Buffer) | null}
 */
function gitAt(root) {
  // Looked up here and not imported, so that nothing that imports this folder has a `node:` import.
  const { execFileSync } = process.getBuiltinModule('node:child_process');
  const gitBin = resolveExec('git', process.env.PATH);
  if (!gitBin) return null;
  return (args, input) =>
    execFileSync(gitBin, ['-C', root, ...args], { input, stdio: ['pipe', 'pipe', 'ignore'], maxBuffer: BUFFER, env: { ...process.env, ...HISTORY_ENV } });
}

/**
 * The type and text of each object in `ids`, read by one `cat-file` process. An object git does not
 * hold has type `missing` and no text; one past the end of a cut-off answer is left out.
 * @param {(args: string[], input?: string) => Buffer} git @param {string[]} ids
 * @returns {Map<string, { type: string, text: string }>}
 */
function readObjects(git, ids) {
  /** @type {Map<string, { type: string, text: string }>} */
  const objects = new Map();
  if (!ids.length) return objects;
  const out = git(['cat-file', '--batch'], ids.map((oid) => `${oid}\n`).join(''));
  const decoder = new TextDecoder('utf-8');
  let at = 0;
  for (const oid of ids) {
    const end = out.indexOf(10, at);
    if (end === -1) break;
    const [, type, size] = out.subarray(at, end).toString().split(' ');
    at = end + 1;
    if (type === 'missing') {
      objects.set(oid, { type, text: '' });
    } else {
      objects.set(oid, { type, text: decoder.decode(out.subarray(at, at + Number(size))) });
      at += Number(size) + 1;
    }
  }
  return objects;
}

/**
 * The steps of the repository at `root`, as of `ref` (HEAD unless given), oldest first, and whether it is a shallow clone. Each step is
 * `{ commit, date, files }`: the full hash, the committer date in UTC (`2026-11-20T12:00:00Z`), and for
 * each changed path relative to `plan/` the text before and after, null when the file did not exist.
 * A merge is one step, compared with its first parent. Makes no network call and never throws: with no
 * repository, no commit or no `plan/`, there are no steps.
 * @param {string} root @param {string} [ref]
 * @returns {{ steps: { commit: string, date: string, files: Record<string, { before: string | null, after: string | null }> }[], shallow: boolean }}
 */
export function readSteps(root, ref = 'HEAD') {
  const git = gitAt(root);
  if (!git) return { steps: [], shallow: false };
  try {
    const shallow = git(['rev-parse', '--is-shallow-repository']).toString().trim() === 'true';
    // `-z` keeps a path with a newline or a quote whole; `--no-renames` turns a move into a delete and an add.
    const log = git(['log', '--first-parent', '-m', '--raw', '-z', '--no-abbrev', '--no-renames', '--no-relative', '--root', '--format=%x01%H %ct', ref, '--', ':(top)plan']).toString('utf8');
    /** @type {{ commit: string, date: string, changes: { path: string, status: string, old: string, now: string }[] }[]} */
    const commits = [];
    const tokens = log.split('\0');
    for (let i = 0; i < tokens.length; i += 1) {
      const token = tokens[i].replace(/^\n/, '');
      const at = token.indexOf('\x01');
      if (at !== -1) {
        const [commit, time] = token.slice(at + 1).split(' ');
        commits.push({ commit, date: new Date(Number(time) * 1000).toISOString().replace('.000Z', 'Z'), changes: [] });
      } else if (token.startsWith(':') && commits.length) {
        const [oldMode, newMode, old, now, status] = token.slice(1).split(' ');
        const path = tokens[(i += 1)];
        // A symbolic link or a submodule is no file of the plan.
        if (typeof path === 'string' && path.startsWith('plan/') && entryPath(path.slice(5)) && !/^1[26]0000$/.test(oldMode) === !/^1[26]0000$/.test(newMode)) {
          /** @type {(typeof commits)[number]} */ (commits.at(-1)).changes.push({ path: path.slice(5), status, old, now });
        }
      }
    }
    const isNone = (/** @type {string} */ oid) => /^0+$/.test(oid);
    const wanted = [...new Set(commits.flatMap((c) => c.changes.flatMap(({ old, now }) => [old, now])).filter((oid) => !isNone(oid)))];
    const objects = readObjects(git, wanted);
    const text = (/** @type {string} */ oid) => (isNone(oid) ? null : (objects.get(oid)?.text ?? ''));
    const steps = commits.reverse().filter((c) => c.changes.length).map(({ commit, date, changes }) => ({
      commit,
      date,
      files: Object.fromEntries(changes.map(({ path, old, now }) => [path, { before: text(old), after: text(now) }])),
    }));
    return { steps, shallow };
  } catch {
    return { steps: [], shallow: false };
  }
}

/**
 * Every text an entry's file held in a commit reachable from any of `refs` (and not reachable from
 * any of `exclude`), on every branch that was merged and not only the first-parent chain, as
 * `{ path, text }` with the path relative to `plan/`. Notes and files that are not regular files
 * are left out. Null when that history cannot be read whole: a shallow clone, a partial clone (an
 * object it does not hold), a ref that does not resolve, or git failing. Never throws.
 * @param {string} root @param {string[]} refs @param {{ exclude?: string[] }} [options]
 * @returns {{ path: string, text: string }[] | null}
 */
export function readVersions(root, refs, { exclude = [] } = {}) {
  const git = gitAt(root);
  if (!git) return null;
  try {
    if (git(['rev-parse', '--is-shallow-repository']).toString().trim() !== 'false') return null;
    const resolveRef = (/** @type {string} */ ref) => git(['rev-parse', '--verify', '--quiet', `${ref}^{commit}`]).toString().trim();
    const excludedShas = new Set(exclude.map(resolveRef));
    const commits = [...new Set(refs.map(resolveRef))].filter((sha) => !excludedShas.has(sha));
    if (!commits.length) return [];
    const excluded = [...excludedShas].map((sha) => `^${sha}`);
    const log = git(['log', '--full-history', '-m', '--raw', '-z', '--no-abbrev', '--no-renames', '--no-relative', '--root', '--format=%x01%H', ...commits, ...excluded, '--', ':(top)plan']).toString('utf8');
    /** @type {Map<string, Set<string>>} the paths each wanted object was found at, by its id: two entries' files may have held the same bytes */
    const wanted = new Map();
    const tokens = log.split('\0');
    for (let i = 0; i < tokens.length; i += 1) {
      const token = tokens[i].replace(/^\n/, '');
      if (!token.startsWith(':')) continue;
      const [, newMode, , now] = token.slice(1).split(' ');
      const path = tokens[(i += 1)];
      if (typeof path !== 'string' || !path.startsWith('plan/') || !/^1006[0-7]{2}$/.test(newMode) || /^0+$/.test(now)) continue;
      const info = entryPath(path.slice(5));
      if (info && !info.notes) wanted.set(now, (wanted.get(now) ?? new Set()).add(path.slice(5)));
    }
    const objects = readObjects(git, [...wanted.keys()]);
    const versions = [];
    for (const [oid, paths] of wanted) {
      const object = objects.get(oid);
      if (object?.type !== 'blob') return null;
      for (const path of paths) versions.push({ path, text: object.text });
    }
    return versions;
  } catch {
    return null;
  }
}
