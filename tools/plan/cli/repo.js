// The checkout the command works in: its root, its plan files, git.

import { execFileSync } from 'node:child_process';
import { existsSync, lstatSync, readdirSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { dirname, join, resolve, sep } from 'node:path';
import { ruledKeysDiffer } from '../check/index.js';
import { HISTORY_ENV, decidedVerdicts, ownerVerdicts, readVersions, resolveExec } from '../history/index.js';
import { ID_PATTERN } from '../model/names.js';
import { isHidden, loadDir, loadRef } from '../read/index.js';
import { take, verdictSubject } from '../write/index.js';
import { Refused } from './args.js';

/**
 * The nearest directory, from cwd up, that holds `plan/order.json`. A `plan` that is a symbolic
 * link, dangling or not, stops the search there with the reader's error: it is never followed, and
 * a plan higher up is not the one meant.
 * @param {string} cwd @returns {string}
 */
export function findRoot(cwd) {
  let dir = resolve(cwd);
  for (;;) {
    const plan = join(dir, 'plan');
    if (isLink(plan)) {
      loadDir(plan); // throws the reader's PlanError for a link
      throw new Refused(`${plan} is a symbolic link`);
    }
    if (existsSync(join(plan, 'order.json'))) return dir;
    const up = dirname(dir);
    if (up === dir) throw new Refused(`no plan/ found in ${cwd} or above it`);
    dir = up;
  }
}

/** @param {string} path @returns {boolean} whether the path itself is a symbolic link. */
const isLink = (path) => {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
};

/** @param {string} root @returns {boolean} whether `.git` exists at `root` (directory, worktree file or link). */
const hasGitAt = (root) => {
  try {
    lstatSync(join(root, '.git'));
    return true;
  } catch {
    return false;
  }
};

/** @param {string} root @param {string[]} args @returns {string | null} git's output, or null when git fails. */
export function git(root, args) {
  const gitBin = resolveExec('git', process.env.PATH);
  if (!gitBin) return null;
  try {
    return execFileSync(gitBin, ['-C', root, ...args], { stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 64 * 1024 * 1024, env: { ...process.env, ...HISTORY_ENV } }).toString();
  } catch {
    return null;
  }
}

/**
 * The files under `engine/`, by path from the top: what git tracks there and what it would add
 * (untracked, not ignored). Outside a git checkout, every file found walking `engine/`, skipping
 * folders whose name starts with a dot and `zig-out`, the build's outputs.
 * @param {string} root @returns {string[]}
 */
export function engineFiles(root) {
  const listed = git(root, ['ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', 'engine']);
  if (listed !== null) return [...new Set(listed.split('\0').filter(Boolean))];
  if (hasGitAt(root)) throw new Refused(`git could not read ${root}; nothing changed`);
  const out = [];
  const walk = (rel) => {
    let names;
    try {
      names = readdirSync(join(root, rel), { withFileTypes: true });
    } catch {
      return;
    }
    for (const dirent of names) {
      const path = `${rel}/${dirent.name}`;
      if (dirent.isDirectory()) {
        if (!dirent.name.startsWith('.') && dirent.name !== 'zig-out') walk(path);
      } else out.push(path);
    }
  };
  walk('engine');
  return out;
}

/** @param {string} root @returns {Map<string, string>} the files of `plan/`, by path relative to it. */
export const planFiles = (root) => loadDir(join(root, 'plan'));

/**
 * Whether a path of an `at` names a regular file of the repository: it resolves, links followed, to
 * a file inside the repository's top. A directory, or a link that leads outside, is not one. The
 * check refuses absolute paths and `..` before it asks.
 * @param {string} root @returns {(path: string) => boolean}
 */
export const existsIn = (root) => {
  const top = realpathSync(root);
  /** @type {Map<string, boolean>} */
  const memo = new Map();
  return (path) => {
    const hit = memo.get(path);
    if (hit !== undefined) return hit;
    let ok = false;
    try {
      const real = realpathSync(join(top, path));
      ok = real.startsWith(top + sep) && statSync(real).isFile();
    } catch {
      ok = false;
    }
    memo.set(path, ok);
    return ok;
  };
};

/**
 * The paths under `plan/` that git sees changed, staged or untracked, as the reader would read
 * them. Untracked files are listed one by one and ignored files too, whatever the user's
 * settings; a rename counts by both its names. A path whose every part the reader reads is kept;
 * one the reader skips (a part of its name starts with a dot) is not. Throws Refused when git fails.
 * @param {string} root @returns {string[]}
 */
export function uncommitted(root) {
  const out = git(root, ['-c', 'core.fsmonitor=false', 'status', '--porcelain=v1', '-z', '--untracked-files=all', '--ignored=traditional', '--no-renames', '--ignore-submodules=none', '--', 'plan']);
  if (out === null) throw new Refused('git could not say whether plan/ has uncommitted changes; nothing changed');
  return out.split('\0').filter(Boolean).map((record) => record.slice(3)).filter((path) => !isHidden(path.slice('plan/'.length)));
}

/**
 * The files under `plan/` that git is told not to look at, with the flag that says so
 * (`plan/x.md (assume-unchanged)`): `git status` hides an edit of such a file, so a verdict would
 * read a plan git does not see. Every file counts, dot-named ones too. Throws Refused when git fails.
 * @param {string} root @returns {string[]}
 */
export function unwatched(root) {
  // `ls-files -v` tags each file: a lowercase letter is assume-unchanged, `S` or `s` skip-worktree.
  const out = git(root, ['-c', 'core.fsmonitor=false', 'ls-files', '-v', '-z', '--', 'plan']);
  if (out === null) throw new Refused('git could not say whether a file of plan/ is hidden from it; nothing changed');
  return out.split('\0').filter(Boolean).flatMap((record) => {
    const [tag, path] = [record[0], record.slice(2)];
    const flags = [];
    if (tag !== tag.toUpperCase()) flags.push('assume-unchanged');
    if (tag.toUpperCase() === 'S') flags.push('skip-worktree');
    return flags.length ? [`${path} (${flags.join(', ')})`] : [];
  });
}

/**
 * Whether the entry's file holds what the owner ruled on. Among the commits since the base, on any
 * branch that was merged, the latest whose subject is exactly a verdict on the entry, the owner's
 * (`docs(plan): owner take <id>` or `docs(plan): owner drop <id>`) or the agents' (`docs(plan): agents take <id>` or `docs(plan): agents drop <id>`;
 * with a `verdict`, only that kind) is found; no commit
 * comes before a descendant of it. In it the entry's file is found by its id, among the files the
 * commit wrote (not those it deleted), wherever it was then. The answer is yes when that version and
 * the working file, committed or not, agree on the verdict and on the text keys (asks, answer,
 * name, what, replaces, sets, removes): so a merge, a move or an edit of other keys, such as the
 * `adds` a take of another entry rewrites, changes nothing, and neither does an edit that was put
 * back. The commit's own file says who wrote the verdict (`by`) as the subject does: `docs(plan): agents` with
 * `"by": "agents"`, `docs(plan): owner` with no `by`. No such commit, or a difference: no. Rule 11 does not apply to an entry for which it is yes.
 * @param {string} root @param {string} ref the base @returns {(id: string, file: string, verdict?: string) => boolean} file: `plan/…`
 */
export const ruledByOwner = (root, ref) => {
  /** @type {{ commit: string, subject: string }[] | null | undefined} */
  let records;
  const loadRecords = () => {
    if (records === undefined) {
      const log = git(root, ['log', '-z', '--date-order', '--format=%H %s', `${ref}..HEAD`]);
      records = log === null ? null : log.split('\0').filter(Boolean).map((record) => {
        const sp = record.indexOf(' ');
        return { commit: record.slice(0, sp), subject: record.slice(sp + 1) };
      });
    }
    return records;
  };
  return (id, file, verdict) => {
    const all = loadRecords();
    if (all === null) return false;
    const kinds = verdict ? [/** @type {'take' | 'drop'} */ (verdict)] : /** @type {const} */ (['take', 'drop']);
    const subjects = [undefined, /** @type {const} */ ('agents')].flatMap((by) => kinds.map((kind) => verdictSubject(kind, id, by)));
    const found = all.find((r) => subjects.includes(r.subject));
    if (found === undefined) return false;
    const { commit, subject } = found;
    const byAgents = subject.startsWith('docs(plan): agents ');
    const changed = git(root, ['diff-tree', '-r', '--root', '--no-renames', '--diff-filter=d', '--name-only', '-z', '--no-commit-id', commit]);
    // plan/decisions/<id>.json, plan/<part>/decisions/<id>.json or plan/<part>/features/<id>.json
    const isEntryFile = (/** @type {string} */ name) => {
      const parts = name.split('/');
      return parts[0] === 'plan' && (parts.length === 3 || parts.length === 4) && parts.at(-1) === `${id}.json` && (parts.at(-2) === 'decisions' || parts.at(-2) === 'features');
    };
    const path = changed?.split('\0').find(isEntryFile);
    if (path === undefined) return false;
    let disk;
    try {
      disk = readFileSync(join(root, file), 'utf8');
    } catch {
      disk = null;
    }
    const blob = git(root, ['cat-file', 'blob', `${commit}:${path}`]);
    let by;
    try {
      by = JSON.parse(blob ?? '').by;
    } catch {
      by = undefined;
    }
    return (by === 'agents') === byAgents && !ruledKeysDiffer(blob, disk);
  };
};

const JSON_REF_FILTER = { filter: (/** @type {string} */ name) => name.endsWith('.json') };

/**
 * The files of `plan/` in the merged plan (`origin/main`, else `HEAD`), or null outside git or
 * without either ref. Fails closed when `.git` exists at `root` and git fails. A base that exists
 * but does not read (a link under `plan/`) throws.
 * @param {string} root @returns {{ ref: string, files: Map<string, string> } | null}
 */
export function baseFiles(root) {
  for (const ref of ['origin/main', 'HEAD']) {
    const sha = git(root, ['rev-parse', '--verify', '--quiet', `${ref}^{commit}`]);
    if (sha === null) continue;
    return { ref, files: loadRef(root, sha.trim(), 'plan', JSON_REF_FILTER) };
  }
  if (hasGitAt(root) && git(root, ['rev-parse', '--show-toplevel']) === null) {
    throw new Refused(`git could not read ${root}; Rule 11 cannot be skipped`);
  }
  return null;
}

/**
 * Whether the owner ever ruled on an entry: any commit reachable from HEAD or from the base `ref`
 * (the merged plan), on the first-parent chain or on a branch merged into it, wrote it a verdict
 * whose `by` is not `agents`. The history is read once, on the first ask. The answer is null,
 * unknown, when the history is not whole: a shallow or partial clone, HEAD or the base that cannot
 * be read, or git failing. A verdict by the agents is never written or accepted on that.
 * `decided()` gives every entry that any commit since the base `ref` (reachable from HEAD and not
 * from `ref`, merged branches included) gave a verdict, the owner's or the agents', or null when
 * that history is not whole: a decided entry in the base or since the base stays in the plan.
 * @param {string} root @param {string | undefined} ref the base
 * @returns {((id: string) => boolean | null) & { decided: () => Set<string> | null }}
 */
export const ownerRuledIn = (root, ref) => {
  /** @type {Set<string> | null | undefined} */
  let owner;
  /** @type {Set<string> | null | undefined} */
  let decided;
  const readOwner = () => {
    if (owner === undefined) {
      const versions = readVersions(root, [...new Set(['HEAD', ...(ref ? [ref] : [])])]);
      owner = versions === null ? null : ownerVerdicts(versions);
    }
    return owner;
  };
  const readDecided = () => {
    if (decided === undefined) {
      const versions = readVersions(root, ['HEAD'], ref ? { exclude: [ref] } : {});
      decided = versions === null ? null : decidedVerdicts(versions);
    }
    return decided;
  };
  return Object.assign((/** @type {string} */ id) => {
    const all = readOwner();
    return all === null ? null : all.has(id);
  }, { decided: () => readDecided() });
};

/**
 * The plan before and after each verified commit since the base `ref` named
 * `docs(plan): owner take <id>`, on any merged branch, parents before children: what each of the
 * owner's takes changed in the lists. "Before" is the commit's first parent (non-merge commits
 * only; a root commit's is empty). Each candidate commit is replayed with `take(before, id)`:
 * a commit is accepted only when `take(before, id)` succeeds (`status === 'done'`) and every file
 * in `take(before, id).changed` matches the commit's tree byte-for-byte, and only those exact
 * replayed changes advance the Rule 11 statement baseline (blocking hand-edited list statements
 * smuggled under a `docs(plan): owner take <id>` subject). A plan that cannot be read at one of
 * them, or git failing, gives no take, so every change since the base reads as made by hand.
 * @param {string} root @param {string} ref the base
 * @returns {{ commit: string, id: string, before: Map<string, string>, after: Map<string, string>, changedFiles: ReadonlySet<string> }[]}
 */
export function ownerTakesSince(root, ref) {
  const log = git(root, ['log', '-z', '--reverse', '--topo-order', '--format=%H %P%x09%s', `${ref}..HEAD`]);
  if (log === null) return [];
  /** @type {Map<string, Map<string, string>>} */
  const cache = new Map();
  const readAt = (/** @type {string} */ sha) => {
    let files = cache.get(sha);
    if (!files) cache.set(sha, (files = loadRef(root, sha, 'plan')));
    return files;
  };
  const takes = [];
  const prefix = 'docs(plan): owner take ';
  for (const record of log.split('\0').filter(Boolean)) {
    const tab = record.indexOf('\t');
    const [commit, ...parents] = record.slice(0, tab).split(' ').filter(Boolean);
    const subject = record.slice(tab + 1);
    if (!subject.startsWith(prefix)) continue;
    const id = subject.slice(prefix.length);
    if (!ID_PATTERN.test(id)) continue;
    // `plan take` always produces a single-parent commit, never a merge commit.
    if (parents.length > 1) continue;
    const parent = parents[0];
    try {
      const before = parent ? readAt(parent) : new Map();
      const after = readAt(commit);
      const outcome = take(before, id);
      if (outcome.status !== 'done') continue;
      let matches = true;
      for (const [name, text] of outcome.changed) {
        if (after.get(name) !== text) {
          matches = false;
          break;
        }
      }
      if (!matches) continue;
      const replayedAfter = new Map(before);
      for (const [name, text] of outcome.changed) replayedAfter.set(name, text);
      takes.push({ commit, id, before, after: replayedAfter, changedFiles: new Set(outcome.changed.keys()) });
    } catch {
      return [];
    }
  }
  return takes;
}
