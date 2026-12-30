// Shared zero-dependency Node 26 ESM library for Ravine Blood UI DevX control plane:
//   - Hardened atomic `session.json` I/O (0700 dirs, 0600 O_NOFOLLOW + fstat checks)
//   - Deterministic source digesting & Blood/Metal diagnostic parser with path remapping
//   - Rotated & partial-line-safe trace tailing/filtering (`trace.events.jsonl` + `trace.jsonl`)
//   - macOS `.ips` crash matcher & `crash-<n>.json` writer
//   - `ctl.sock` JSON-line server/client (64 KiB cap, session-ID verified liveness)
//   - Hot-reload control plane (`hot.sock` + `ctl.sock` coordination, `frame_ready`, `dump` +
//     SIGUSR1 wedged-loop detection, `query` for lint/a11y/metrics, source-hash `reload`)
//   - Reload pipeline (materials, native host, UI dylib, app launch) that counts a source as loaded
//     only once the app has shown it
//   - Engine supervisor, confirmed VM stop, and recovery of an engine left on a dev data folder
//   - Diagnostic bundle generator (`runs/<id>/bundle-<n>/`)

import { spawn, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

export const SESSION_SCHEMA_VERSION = 1;
export const SESSION_MAX_BYTES = 65_536;
export const CTL_REQ_MAX_BYTES = 65_536;
export const CTL_REPLY_MAX_BYTES = 4 * 1024 * 1024;
export const ENGINE_SOCKET_PATH_MAX = 103;
// Helper sockets live at `<data>/h/<16-hex>.sock` (+24 bytes), so `<data>` must be <= 79 bytes.
export const HELPER_DATA_DIR_MAX_BYTES = 79;
export const DEFAULT_DEV_BUNDLE_ID = 'com.amontlabs.ravine.blood.dev';
export const DEFAULT_TRACED_BUNDLE_ID = 'com.amontlabs.ravine.blood';
export const MAX_RETAINED_RUNS = 10;
// The engine gives a computer 30 s to shut down, then cuts its power and waits up to 10 s more.
export const VM_STOP_TIMEOUT_MS = 45_000;
export const VM_STOP_POLL_MS = 250;
export const DUMP_TIMEOUT_MS = 5000;
const SAMPLE_BUDGET_MS = 2500;

// eslint-disable-next-line no-control-regex
const ANSI_RE = /\x1b\[[0-9;]*[a-zA-Z]/g;

// MARK: Path, process, & filesystem hardening helpers

export function stripAnsi(text) {
  return String(text ?? '').replace(ANSI_RE, '');
}

export function isSymlink(p) {
  try {
    return fs.lstatSync(p).isSymbolicLink();
  } catch {
    return false;
  }
}

export function pidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

export function realpathNearest(p) {
  const abs = path.resolve(p);
  let cur = abs;
  const tail = [];
  while (!fs.existsSync(cur)) {
    const parent = path.dirname(cur);
    if (parent === cur) break;
    tail.unshift(path.basename(cur));
    cur = parent;
  }
  let base = cur;
  try {
    base = fs.realpathSync(cur);
  } catch {}
  return tail.length ? path.join(base, ...tail) : base;
}

export function isPathStrictlyWithin(targetPath, parentDir) {
  const resolvedParent = realpathNearest(parentDir).replace(/\/+$/, '');
  const resolvedTarget = realpathNearest(targetPath).replace(/\/+$/, '');
  if (!resolvedParent || resolvedParent === '/') return false;
  return resolvedTarget.startsWith(`${resolvedParent}${path.sep}`);
}

export function ensurePrivateDir(dirPath) {
  const abs = path.resolve(dirPath);
  if (isSymlink(abs)) {
    throw new Error(`refusing symlink directory: ${abs}`);
  }
  fs.mkdirSync(abs, { recursive: true, mode: 0o700 });
  const st = fs.lstatSync(abs);
  if (!st.isDirectory() || st.isSymbolicLink()) {
    throw new Error(`expected regular directory at ${abs}`);
  }
  if (typeof process.getuid === 'function' && st.uid !== process.getuid()) {
    throw new Error(`directory not owned by current user: ${abs}`);
  }
  if ((st.mode & 0o077) !== 0) {
    fs.chmodSync(abs, 0o700);
  }
  return abs;
}

export function devDataDirForCheckout(checkoutPath, homeDir = os.homedir()) {
  const resolved = realpathNearest(checkoutPath);
  const hash8 = crypto.createHash('sha256').update(resolved, 'utf8').digest('hex').slice(0, 8);
  const root = path.join(homeDir, '.ravine-dev');
  const dir = path.join(root, hash8);
  return { root, dir, hash: hash8, bytes: Buffer.byteLength(dir, 'utf8') };
}

export function validateDataDirLength(dataDir, { requireHelperSocket = false } = {}) {
  const dirBytes = Buffer.byteLength(dataDir, 'utf8');
  if (requireHelperSocket && dirBytes > HELPER_DATA_DIR_MAX_BYTES) {
    return {
      ok: false,
      bytes: dirBytes,
      max: HELPER_DATA_DIR_MAX_BYTES,
      error: `data directory ${dataDir} is ${dirBytes} bytes (> ${HELPER_DATA_DIR_MAX_BYTES} bytes required for helper sockets <data>/h/<16-hex>.sock <= ${ENGINE_SOCKET_PATH_MAX}): pass a shorter --data`,
    };
  }
  const engineSock = path.join(dataDir, 'run', 'engine.sock');
  const sockBytes = Buffer.byteLength(engineSock, 'utf8');
  if (sockBytes > ENGINE_SOCKET_PATH_MAX) {
    return {
      ok: false,
      bytes: sockBytes,
      max: ENGINE_SOCKET_PATH_MAX,
      error: `engine socket ${engineSock} is ${sockBytes} bytes (> ${ENGINE_SOCKET_PATH_MAX}): pass a shorter --data`,
    };
  }
  return { ok: true, bytes: dirBytes, max: requireHelperSocket ? HELPER_DATA_DIR_MAX_BYTES : ENGINE_SOCKET_PATH_MAX };
}

export function makeRunId(date = new Date()) {
  const pad = (n, w = 2) => String(n).padStart(w, '0');
  const stamp = `${date.getUTCFullYear()}${pad(date.getUTCMonth() + 1)}${pad(date.getUTCDate())}`
    + `-${pad(date.getUTCHours())}${pad(date.getUTCMinutes())}${pad(date.getUTCSeconds())}`;
  const hex = crypto.randomBytes(3).toString('hex');
  return `${stamp}-${hex}`;
}

export function pruneRuns(runsDir, keep = MAX_RETAINED_RUNS, excludeName = '') {
  if (!fs.existsSync(runsDir)) return [];
  const entries = fs.readdirSync(runsDir, { withFileTypes: true })
    .filter((ent) => ent.isDirectory() && /^\d{8}-\d{6}-[0-9a-f]{6}$/.test(ent.name))
    .map((ent) => ent.name)
    .sort()
    .reverse();

  const kept = [];
  const removed = [];
  for (const name of entries) {
    if (name === excludeName) {
      kept.push(name);
      continue;
    }
    if (kept.length < keep) {
      kept.push(name);
    } else {
      const full = path.join(runsDir, name);
      try {
        fs.rmSync(full, { recursive: true, force: true });
        removed.push(name);
      } catch {}
    }
  }
  return removed;
}

export function scriptSha256(filePath) {
  try {
    return crypto.createHash('sha256').update(fs.readFileSync(filePath)).digest('hex');
  } catch {
    return null;
  }
}

export function gitHeadSha(repoRoot) {
  const res = spawnSync('git', ['-C', repoRoot, 'rev-parse', 'HEAD'], { encoding: 'utf8' });
  return res.status === 0 ? res.stdout.trim() : null;
}

export function gitCommonParent(repoRoot) {
  const res = spawnSync('git', ['-C', repoRoot, 'rev-parse', '--path-format=absolute', '--git-common-dir'], { encoding: 'utf8' });
  if (res.status === 0 && res.stdout.trim()) {
    return path.dirname(res.stdout.trim());
  }
  return '';
}

// MARK: Atomic & Hardened JSON / session.json I/O

export function writeJsonAtomic(filePath, data, { maxBytes = 0 } = {}) {
  const parent = path.dirname(filePath);
  ensurePrivateDir(parent);
  if (isSymlink(filePath)) {
    throw new Error(`refusing to overwrite symlink: ${filePath}`);
  }
  const text = `${JSON.stringify(data, null, 2)}\n`;
  const buf = Buffer.from(text, 'utf8');
  if (maxBytes > 0 && buf.length > maxBytes) {
    throw new Error(`serialized JSON for ${filePath} is ${buf.length} bytes (> ${maxBytes})`);
  }

  const tmp = path.join(parent, `.${path.basename(filePath)}.${process.pid}.${crypto.randomBytes(6).toString('hex')}.tmp`);
  const flags = fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL | fs.constants.O_NOFOLLOW;
  let fd = -1;
  try {
    fd = fs.openSync(tmp, flags, 0o600);
    fs.fchmodSync(fd, 0o600);
    let offset = 0;
    while (offset < buf.length) {
      offset += fs.writeSync(fd, buf, offset, buf.length - offset);
    }
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = -1;
    if (isSymlink(filePath)) {
      throw new Error(`refusing to replace symlink: ${filePath}`);
    }
    fs.renameSync(tmp, filePath);
  } catch (err) {
    if (fd >= 0) {
      try { fs.closeSync(fd); } catch {}
    }
    try { fs.rmSync(tmp, { force: true }); } catch {}
    throw err;
  }
  return filePath;
}

export function createSessionRecord(fields) {
  return {
    v: SESSION_SCHEMA_VERSION,
    id: fields.id,
    kind: fields.kind,
    phase: fields.phase ?? 'starting',
    checkout: fields.checkout,
    git_sha: fields.git_sha ?? null,
    started_at: fields.started_at ?? new Date().toISOString(),
    ended_at: fields.ended_at ?? null,
    exit: fields.exit ?? null,
    orchestrator: {
      pid: fields.orchestrator?.pid ?? process.pid,
      script_sha: fields.orchestrator?.script_sha ?? null,
    },
    app: {
      pid: fields.app?.pid ?? null,
      bundle_id: fields.app?.bundle_id ?? (fields.kind === 'launch-traced' ? DEFAULT_TRACED_BUNDLE_ID : DEFAULT_DEV_BUNDLE_ID),
      bundle: fields.app?.bundle ?? null,
    },
    engine: {
      kind: fields.engine?.kind ?? 'none',
      pid: fields.engine?.pid ?? null,
      key: fields.engine?.key ?? null,
    },
    data_dir: fields.data_dir ?? null,
    live_data: Boolean(fields.live_data),
    run_dir: fields.run_dir ?? null,
    trace_file: fields.trace_file ?? null,
    events_file: fields.events_file ?? null,
    app_log: fields.app_log ?? null,
    engine_log: fields.engine_log ?? null,
    build_log: fields.build_log ?? null,
    dev_log: fields.dev_log ?? null,
    ctl_sock: fields.ctl_sock ?? null,
    last_reload_started_at_ms: fields.last_reload_started_at_ms ?? null,
  };
}

export function writeSessionAtomic(sessionPath, data) {
  if (!data || typeof data !== 'object' || data.v !== SESSION_SCHEMA_VERSION) {
    throw new Error(`session.json requires v=${SESSION_SCHEMA_VERSION}`);
  }
  return writeJsonAtomic(sessionPath, data, { maxBytes: SESSION_MAX_BYTES });
}

export function readSessionHardened(sessionPath, opts = {}) {
  const { expectedCheckout = '', requireRunDirInsideDevRuns = undefined, expectedKind = '' } = opts;
  const openFlags = fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK;

  let fd = -1;
  try {
    fd = fs.openSync(sessionPath, openFlags);
  } catch (err) {
    if (err?.code === 'ENOENT') {
      return { ok: false, code: 'not_found', error: `session file not found: ${sessionPath}` };
    }
    if (err?.code === 'ELOOP') {
      return { ok: false, code: 'unsafe_file', error: `refusing symlink session file: ${sessionPath}` };
    }
    return { ok: false, code: 'open_failed', error: `failed to open ${sessionPath}: ${err.message}` };
  }

  let rawBuf;
  try {
    const st = fs.fstatSync(fd);
    if (!st.isFile()) {
      return { ok: false, code: 'unsafe_file', error: `session file is not a regular file: ${sessionPath}` };
    }
    if (typeof process.getuid === 'function' && st.uid !== process.getuid()) {
      return { ok: false, code: 'unsafe_file', error: `session file uid ${st.uid} does not match current user ${process.getuid()}` };
    }
    if ((st.mode & 0o077) !== 0) {
      return {
        ok: false,
        code: 'unsafe_file',
        error: `session file permissions ${(st.mode & 0o777).toString(8)} expose group/other bits (must be 0600)`,
      };
    }
    if (st.nlink !== 1) {
      return { ok: false, code: 'unsafe_file', error: `session file has ${st.nlink} hard links (must be 1)` };
    }
    if (st.size <= 0 || st.size > SESSION_MAX_BYTES) {
      return { ok: false, code: 'unsafe_file', error: `session file size ${st.size} exceeds [1..${SESSION_MAX_BYTES}] bytes` };
    }

    const buf = Buffer.allocUnsafe(SESSION_MAX_BYTES + 1);
    let total = 0;
    while (total < buf.length) {
      const n = fs.readSync(fd, buf, total, buf.length - total, null);
      if (n === 0) break;
      total += n;
    }
    if (total === 0 || total > SESSION_MAX_BYTES) {
      return { ok: false, code: 'unsafe_file', error: `session file grew beyond ${SESSION_MAX_BYTES} bytes during read` };
    }
    rawBuf = buf.subarray(0, total);
  } finally {
    try { fs.closeSync(fd); } catch {}
  }

  let session;
  try {
    session = JSON.parse(rawBuf.toString('utf8'));
  } catch (err) {
    return { ok: false, code: 'invalid_json', error: `session file JSON parse failed: ${err.message}` };
  }

  if (!session || typeof session !== 'object' || Array.isArray(session)) {
    return { ok: false, code: 'invalid_schema', error: 'session file must contain a JSON object' };
  }
  if (session.v !== SESSION_SCHEMA_VERSION) {
    return { ok: false, code: 'invalid_schema', error: `unsupported session schema v=${String(session.v)}` };
  }
  if (typeof session.id !== 'string' || !session.id) {
    return { ok: false, code: 'invalid_schema', error: 'session.id must be a non-empty string' };
  }
  if (!['dev-hot', 'launch-traced'].includes(session.kind)) {
    return { ok: false, code: 'invalid_schema', error: `invalid session.kind: ${String(session.kind)}` };
  }
  if (expectedKind && session.kind !== expectedKind) {
    return { ok: false, code: 'invalid_schema', error: `expected session.kind=${expectedKind}, got ${session.kind}` };
  }
  if (!['starting', 'ready', 'ended'].includes(session.phase)) {
    return { ok: false, code: 'invalid_schema', error: `invalid session.phase: ${String(session.phase)}` };
  }
  if (typeof session.checkout !== 'string' || !path.isAbsolute(session.checkout)) {
    return { ok: false, code: 'invalid_schema', error: 'session.checkout must be an absolute path' };
  }
  if (expectedCheckout) {
    if (realpathNearest(session.checkout) !== realpathNearest(expectedCheckout)) {
      return {
        ok: false,
        code: 'checkout_mismatch',
        error: `session.checkout (${session.checkout}) does not match expected checkout (${expectedCheckout})`,
      };
    }
  }
  if (typeof session.run_dir !== 'string' || !path.isAbsolute(session.run_dir)) {
    return { ok: false, code: 'invalid_schema', error: 'session.run_dir must be an absolute path' };
  }
  if (isSymlink(session.run_dir)) {
    return { ok: false, code: 'unsafe_path', error: `session.run_dir is a symlink: ${session.run_dir}` };
  }

  const checkDevRuns = requireRunDirInsideDevRuns ?? (session.kind === 'dev-hot');
  if (checkDevRuns) {
    const devRunsRoot = path.join(expectedCheckout || session.checkout, 'ui-blood', '.blood-dev', 'runs');
    if (!isPathStrictlyWithin(session.run_dir, devRunsRoot)) {
      return {
        ok: false,
        code: 'unsafe_path',
        error: `session.run_dir (${session.run_dir}) must resolve inside ${devRunsRoot}`,
      };
    }
  }

  if (session.ctl_sock !== null && (typeof session.ctl_sock !== 'string' || !path.isAbsolute(session.ctl_sock))) {
    return { ok: false, code: 'invalid_schema', error: 'session.ctl_sock must be null or an absolute path' };
  }

  return { ok: true, session };
}

// MARK: Source Digest & Blood Diagnostic Parser

export function computeBloodSourceDigest(uiBloodDir) {
  const srcRoot = path.join(uiBloodDir, 'src');
  const files = [];

  function walk(relDir) {
    const dir = relDir ? path.join(srcRoot, relDir) : srcRoot;
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch (err) {
      if (err?.code === 'ENOENT') return;
      throw err;
    }
    for (const ent of entries) {
      if (ent.name.startsWith('.')) continue;
      const rel = relDir ? `${relDir}/${ent.name}` : ent.name;
      if (ent.isDirectory()) {
        walk(rel);
      } else if (ent.isFile() && ent.name.endsWith('.blood') && !ent.name.endsWith('_tests.blood') && ent.name !== 'zz_hot_entry.blood') {
        files.push({ rel: `src/${rel}`, full: path.join(dir, ent.name) });
      }
    }
  }

  walk('');
  files.sort((a, b) => (a.rel < b.rel ? -1 : a.rel > b.rel ? 1 : 0));

  const hash = crypto.createHash('sha256');
  let count = 0;
  for (const f of files) {
    let data = null;
    for (let attempt = 0; attempt < 2; attempt += 1) {
      try {
        data = fs.readFileSync(f.full);
        break;
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
    }
    if (data === null) continue;
    hash.update(f.rel);
    hash.update('\0');
    hash.update(data);
    hash.update('\0');
    count += 1;
  }
  return { digest: hash.digest('hex'), fileCount: count };
}

export function computeMaterialsDigest(uiBloodDir) {
  const matPath = path.join(uiBloodDir, 'mac', 'materials.metal');
  const hash = crypto.createHash('sha256');
  let present = false;
  try {
    const data = fs.readFileSync(matPath);
    hash.update('mac/materials.metal\0');
    hash.update(data);
    present = true;
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
  }
  return { digest: hash.digest('hex'), present };
}

const LARGE_FILE_BYTES = 512 * 1024;
const largeFileDigests = new Map(); // path -> { sig, digest }

/** The hash of a file's bytes, or null when there is none. A large file is read again only when its stat changes. */
export function fileContentDigest(filePath) {
  try {
    const st = fs.statSync(filePath);
    if (!st.isFile()) return null;
    const isLarge = st.size > LARGE_FILE_BYTES;
    const sig = `${st.size}:${st.mtimeMs}:${st.ctimeMs}:${st.ino}`;
    const known = isLarge ? largeFileDigests.get(filePath) : null;
    if (known?.sig === sig) return known.digest;
    const digest = crypto.createHash('sha256').update(fs.readFileSync(filePath)).digest('hex');
    if (isLarge) largeFileDigests.set(filePath, { sig, digest });
    return digest;
  } catch (err) {
    if (err?.code === 'ENOENT') return null;
    throw err;
  }
}

/**
 * What the native host is compiled from: `mac/*.{m,h}` without the tests, and the engine client header,
 * both the staged copy the host includes and the one in `engine/` it is staged from. `hostInputs` names
 * what else goes in the host or its bundle.
 */
export function computeHostDigest(uiBloodDir, { hostInputs = [] } = {}) {
  const repo = path.dirname(path.resolve(uiBloodDir));
  const macDir = path.join(repo, path.basename(uiBloodDir), 'mac');
  let names = [];
  try {
    names = fs.readdirSync(macDir);
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
  }
  const files = names
    .filter((n) => !n.startsWith('.') && (n.endsWith('.h') || (n.endsWith('.m') && !n.endsWith('_tests.m'))))
    .map((n) => path.join(macDir, n));
  files.push(
    path.join(path.dirname(macDir), 'lib', 'ravine_client.h'),
    path.join(repo, 'engine', 'include', 'ravine_client.h'),
    ...hostInputs.map((f) => path.resolve(f)),
  );

  const hash = crypto.createHash('sha256');
  let fileCount = 0;
  for (const file of [...new Set(files)].sort()) {
    const digest = fileContentDigest(file);
    if (digest === null) continue;
    hash.update(`${path.relative(repo, file)}\0${digest}\0`);
    fileCount += 1;
  }
  return { digest: hash.digest('hex'), fileCount };
}

/** The one digest of the three parts, or null while a part is not known. */
export function combineSourceDigests({ bloodDigest, materialsDigest, hostDigest }) {
  if (!bloodDigest || !materialsDigest || !hostDigest) return null;
  return crypto.createHash('sha256')
    .update(`blood:${bloodDigest}\nmaterials:${materialsDigest}\nhost:${hostDigest}\n`)
    .digest('hex');
}

export function computeWatchedSourceDigest(uiBloodDir, { hostInputs = [] } = {}) {
  const blood = computeBloodSourceDigest(uiBloodDir);
  const materials = computeMaterialsDigest(uiBloodDir);
  const host = computeHostDigest(uiBloodDir, { hostInputs });
  const parts = { bloodDigest: blood.digest, materialsDigest: materials.digest, hostDigest: host.digest };
  return {
    digest: combineSourceDigests(parts),
    ...parts,
    fileCount: blood.fileCount + (materials.present ? 1 : 0) + host.fileCount,
  };
}

export function remapBloodDiagnosticPath(rawPath, uiBloodDir = '') {
  if (!rawPath || typeof rawPath !== 'string') return rawPath;
  let p = rawPath.trim().replaceAll('\\', '/');

  // Rewrite absolute or relative `.blood-dev/dylib/src/...` back to `ui-blood/src/...`.
  const dylibSrcMatch = p.match(/(?:^|\/)\.blood-dev\/dylib\/(src\/.+)$/);
  if (dylibSrcMatch) {
    return `ui-blood/${dylibSrcMatch[1]}`;
  }
  const hostMacMatch = p.match(/(?:^|\/)\.blood-dev\/host\/(mac\/.+)$/);
  if (hostMacMatch) {
    return `ui-blood/${hostMacMatch[1]}`;
  }

  if (uiBloodDir) {
    const normUi = path.resolve(uiBloodDir).replaceAll('\\', '/').replace(/\/+$/, '');
    const realUi = realpathNearest(uiBloodDir).replaceAll('\\', '/').replace(/\/+$/, '');
    for (const prefix of [normUi, realUi]) {
      if (p.startsWith(`${prefix}/`)) {
        const rel = p.slice(prefix.length + 1);
        if (rel.startsWith('.blood-dev/dylib/src/')) return `ui-blood/${rel.slice('.blood-dev/dylib/'.length)}`;
        if (rel.startsWith('.blood-dev/host/mac/')) return `ui-blood/${rel.slice('.blood-dev/host/'.length)}`;
        return `ui-blood/${rel}`;
      }
    }
  }

  // Relative `src/...` paths reported when compiling inside `.blood-dev/dylib/`.
  if (p.startsWith('src/') && p.endsWith('.blood')) {
    return `ui-blood/${p}`;
  }
  // Relative `mac/...` paths reported when compiling inside `.blood-dev/host/` or `ui-blood/`.
  if (p.startsWith('mac/') && /\.(m|h|metal)$/.test(p)) {
    return `ui-blood/${p}`;
  }
  // Absolute path containing `/ui-blood/src/` or `/ui-blood/mac/`.
  const uiRelMatch = p.match(/\/(ui-blood\/(?:src|mac|e2e)\/.+)$/);
  if (uiRelMatch) {
    return uiRelMatch[1];
  }
  return p;
}

export function rewriteDiagnosticOutput(output, uiBloodDir = '') {
  if (!output) return '';
  let text = String(output);
  if (uiBloodDir) {
    const dylibPrefix = `${path.resolve(uiBloodDir, '.blood-dev', 'dylib', 'src')}/`;
    const realDylibPrefix = `${realpathNearest(path.join(uiBloodDir, '.blood-dev', 'dylib', 'src'))}/`;
    const hostPrefix = `${path.resolve(uiBloodDir, '.blood-dev', 'host', 'mac')}/`;
    const realHostPrefix = `${realpathNearest(path.join(uiBloodDir, '.blood-dev', 'host', 'mac'))}/`;
    for (const pref of new Set([dylibPrefix, realDylibPrefix])) {
      text = text.replaceAll(pref, 'ui-blood/src/');
    }
    for (const pref of new Set([hostPrefix, realHostPrefix])) {
      text = text.replaceAll(pref, 'ui-blood/mac/');
    }
  }
  text = text.replace(/(?:\.?\/)?\.blood-dev\/dylib\/src\//g, 'ui-blood/src/');
  text = text.replace(/(?:\.?\/)?\.blood-dev\/host\/mac\//g, 'ui-blood/mac/');
  return text;
}

export function parseBloodDiagnostics(output, { uiBloodDir = '' } = {}) {
  const clean = stripAnsi(output ?? '');
  if (!clean.trim()) return [];
  const lines = clean.split(/\r?\n/);
  const diags = [];
  let pendingHeader = null;

  const pushDiag = (entry) => {
    const file = entry.file ? remapBloodDiagnosticPath(entry.file, uiBloodDir) : null;
    diags.push({
      file,
      line: Number.isInteger(entry.line) ? entry.line : null,
      col: Number.isInteger(entry.col) ? entry.col : null,
      code: entry.code ?? null,
      message: (entry.message ?? '').trim(),
    });
  };

  for (let i = 0; i < lines.length; i += 1) {
    const rawLine = lines[i];
    const trimmed = rawLine.trim();
    if (!trimmed) continue;

    // 1. Arrow span line following a diagnostic header (or standalone):
    //    `--> .blood-dev/dylib/src/foo.blood:42:13`
    const arrowMatch = trimmed.match(/^-->\s+(.+?):(\d+)(?::(\d+))?\s*$/);
    if (arrowMatch) {
      const file = arrowMatch[1];
      const lineNo = Number.parseInt(arrowMatch[2], 10);
      const colNo = arrowMatch[3] ? Number.parseInt(arrowMatch[3], 10) : null;
      if (pendingHeader) {
        pushDiag({ file, line: lineNo, col: colNo, code: pendingHeader.code, message: pendingHeader.message });
        pendingHeader = null;
      } else {
        pushDiag({ file, line: lineNo, col: colNo, code: null, message: '' });
      }
      continue;
    }

    // 2. Single-line `at file:line:col` format (Blood compiler/lint/refusal):
    //    e.g. `[typecheck] rejected type_mismatch at .blood-dev/dylib/src/app.blood:12:5: expected i32`
    //    or   `error[E0001]: bad call at src/app.blood:12:5`
    //    or   `demo.Item at src/demo.blood:4:5: msg`
    const atMatch = trimmed.match(/^(.*?)\s+at\s+([^\s:]+(?:\.(?:blood|metal|m|h))):(\d+)(?::(\d+))?(?::\s*(.*))?$/);
    if (atMatch) {
      if (pendingHeader) {
        pushDiag({ file: null, line: null, col: null, code: pendingHeader.code, message: pendingHeader.message });
        pendingHeader = null;
      }
      const prefix = atMatch[1].trim();
      const file = atMatch[2];
      const lineNo = Number.parseInt(atMatch[3], 10);
      const colNo = atMatch[4] ? Number.parseInt(atMatch[4], 10) : null;
      const tail = (atMatch[5] || '').trim();
      let code = null;
      let message = tail;

      const stageRej = prefix.match(/^\[([a-z0-9_]+)\]\s+rejected\s+([a-z0-9_]+)(?::\s*(.*))?$/i);
      const errCode = prefix.match(/^(?:error|warning)\[([^\]]+)\]:\s*(.*)$/i);
      if (stageRej) {
        code = stageRej[2];
        message = [stageRej[3], tail].filter(Boolean).join(': ') || `${stageRej[1]} rejected ${stageRej[2]}`;
      } else if (errCode) {
        code = errCode[1];
        message = [errCode[2], tail].filter(Boolean).join(': ');
      } else {
        message = tail ? `${prefix}: ${tail}` : prefix;
      }
      pushDiag({ file, line: lineNo, col: colNo, code, message });
      continue;
    }

    // 3. Clang / Metal compiler format:
    //    `<file>:<line>:<col>: error: <message>`
    const ccMatch = trimmed.match(/^([^\s:][^:]*\.(?:metal|m|h|c|blood)):(\d+):(\d+):\s*(?:(fatal error|error|warning)):\s*(.+)$/i);
    if (ccMatch) {
      if (pendingHeader) {
        pushDiag({ file: null, line: null, col: null, code: pendingHeader.code, message: pendingHeader.message });
        pendingHeader = null;
      }
      pushDiag({
        file: ccMatch[1],
        line: Number.parseInt(ccMatch[2], 10),
        col: Number.parseInt(ccMatch[3], 10),
        code: ccMatch[4].toLowerCase().replace(/\s+/g, '_'),
        message: ccMatch[5],
      });
      continue;
    }

    // 4. Rust/Blood multi-line header:
    //    `error[E0123]: message` or `error: message` or `[stage] rejected kind: message`
    const headerCodeMatch = trimmed.match(/^(?:error|warning)\[([^\]]+)\]:\s*(.+)$/i);
    if (headerCodeMatch) {
      if (pendingHeader) {
        pushDiag({ file: null, line: null, col: null, code: pendingHeader.code, message: pendingHeader.message });
      }
      pendingHeader = { code: headerCodeMatch[1], message: headerCodeMatch[2] };
      continue;
    }
    const stageHeaderMatch = trimmed.match(/^\[([a-z0-9_]+)\]\s+rejected\s+([a-z0-9_]+)(?::\s*(.*))?$/i);
    if (stageHeaderMatch) {
      if (pendingHeader) {
        pushDiag({ file: null, line: null, col: null, code: pendingHeader.code, message: pendingHeader.message });
      }
      pendingHeader = {
        code: stageHeaderMatch[2],
        message: stageHeaderMatch[3] || `${stageHeaderMatch[1]} rejected ${stageHeaderMatch[2]}`,
      };
      continue;
    }
    const plainErrMatch = trimmed.match(/^(?:error|blood trap):\s*(.+)$/i);
    if (plainErrMatch) {
      if (pendingHeader) {
        pushDiag({ file: null, line: null, col: null, code: pendingHeader.code, message: pendingHeader.message });
      }
      // Skip aggregate footer like `error: 1 definition(s) refused` if we already parsed real diagnostics.
      if (/^\d+\s+definition\(s\)\s+refused$/i.test(plainErrMatch[1].trim()) && diags.length > 0) {
        pendingHeader = null;
        continue;
      }
      pendingHeader = {
        code: trimmed.toLowerCase().startsWith('blood trap:') ? 'blood_trap' : null,
        message: plainErrMatch[1],
      };
      continue;
    }
  }

  if (pendingHeader) {
    pushDiag({ file: null, line: null, col: null, code: pendingHeader.code, message: pendingHeader.message });
  }
  return diags;
}

// MARK: Trace tailing, filtering, & log helpers

export function parseDurationMs(spec) {
  if (typeof spec === 'number' && Number.isFinite(spec) && spec >= 0) return spec;
  if (typeof spec !== 'string') return null;
  const m = spec.trim().match(/^(\d+(?:\.\d+)?)(ms|s|m|h)$/i);
  if (!m) return null;
  const val = Number.parseFloat(m[1]);
  const unit = m[2].toLowerCase();
  if (!Number.isFinite(val) || val < 0) return null;
  if (unit === 'ms') return Math.round(val);
  if (unit === 's') return Math.round(val * 1000);
  if (unit === 'm') return Math.round(val * 60_000);
  if (unit === 'h') return Math.round(val * 3_600_000);
  return null;
}

export function readJsonlSafe(filePath, { noFollow = false } = {}) {
  if (!filePath) return { ok: true, records: [], droppedPartial: 0 };
  let raw;
  if (noFollow) {
    let fd = -1;
    try {
      fd = fs.openSync(filePath, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    } catch (err) {
      if (err?.code === 'ENOENT') return { ok: true, records: [], droppedPartial: 0 };
      if (err?.code === 'ELOOP') {
        return { ok: false, code: 'unsafe_path', error: `refusing symlink trace file: ${filePath}`, records: [], droppedPartial: 0 };
      }
      return { ok: false, code: 'open_failed', error: `failed to open ${filePath}: ${err.message}`, records: [], droppedPartial: 0 };
    }
    try {
      if (!fs.fstatSync(fd).isFile()) {
        return { ok: false, code: 'unsafe_path', error: `trace file is not a regular file: ${filePath}`, records: [], droppedPartial: 0 };
      }
      raw = fs.readFileSync(fd, 'utf8');
    } finally {
      try { fs.closeSync(fd); } catch {}
    }
  } else {
    try {
      raw = fs.readFileSync(filePath, 'utf8');
    } catch (err) {
      if (err?.code === 'ENOENT') return { ok: true, records: [], droppedPartial: 0 };
      throw err;
    }
  }
  if (!raw) return { ok: true, records: [], droppedPartial: 0 };

  const endsWithNewline = raw.endsWith('\n');
  const rawLines = raw.split(/\r?\n/);
  // Remove trailing empty element produced by terminating `\n`.
  if (endsWithNewline && rawLines.length > 0 && rawLines[rawLines.length - 1] === '') {
    rawLines.pop();
  }

  const records = [];
  let droppedPartial = 0;
  for (let i = 0; i < rawLines.length; i += 1) {
    const line = rawLines[i].trim();
    if (!line) continue;
    const isTrailingUnfinished = !endsWithNewline && i === rawLines.length - 1;
    try {
      const parsed = JSON.parse(line);
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        records.push(parsed);
      } else if (isTrailingUnfinished) {
        droppedPartial += 1;
      }
    } catch {
      if (isTrailingUnfinished) {
        droppedPartial += 1;
      }
    }
  }
  return { ok: true, records, droppedPartial };
}

export function readRotatedTraceEvents(eventsFile, { noFollow = false } = {}) {
  if (!eventsFile) return { ok: true, events: [], droppedPartial: 0, filesRead: [] };
  const rotated = `${eventsFile}.1`;
  const filesRead = [];
  const events = [];
  let droppedPartial = 0;

  for (const p of [rotated, eventsFile]) {
    let present = false;
    try {
      fs.lstatSync(p);
      present = true;
    } catch {}
    if (!present) continue;
    const res = readJsonlSafe(p, { noFollow });
    if (!res.ok) {
      return { ok: false, code: res.code, error: res.error, events: [], droppedPartial: 0, filesRead };
    }
    filesRead.push(p);
    for (const r of res.records) events.push(r);
    droppedPartial += res.droppedPartial;
  }
  return { ok: true, events, droppedPartial, filesRead };
}

function eventTimestampMs(ev) {
  if (!ev || typeof ev !== 'object') return null;
  if (typeof ev.ts_ms === 'number' && Number.isFinite(ev.ts_ms)) return ev.ts_ms;
  if (typeof ev.time_ms === 'number' && Number.isFinite(ev.time_ms)) return ev.time_ms;
  if (typeof ev.t_ms === 'number' && Number.isFinite(ev.t_ms)) return ev.t_ms;
  if (typeof ev.ts === 'number' && Number.isFinite(ev.ts)) {
    // Distinguish epoch seconds vs ms vs ns.
    if (ev.ts > 1e15) return Math.floor(ev.ts / 1e6);
    if (ev.ts > 1e11) return ev.ts;
    return ev.ts * 1000;
  }
  if (typeof ev.time_ns === 'number' && Number.isFinite(ev.time_ns)) return Math.floor(ev.time_ns / 1e6);
  const strTs = ev.at ?? ev.timestamp ?? ev.ts_iso;
  if (typeof strTs === 'string') {
    const parsed = Date.parse(strTs);
    if (Number.isFinite(parsed)) return parsed;
  }
  return null;
}

export function isFailureEvent(ev) {
  if (!ev || typeof ev !== 'object') return false;
  if (ev.ok === false || ev.failed === true || ev.broken === true) return true;
  const level = String(ev.level ?? '').toLowerCase();
  if (level === 'error' || level === 'fatal') return true;
  if (ev.error != null && ev.error !== '' && ev.error !== false) return true;
  if (ev.err != null && ev.err !== '' && ev.err !== false) return true;
  const outcome = String(ev.outcome ?? '').toLowerCase();
  if (outcome === 'refused' || outcome === 'failed' || outcome === 'error' || outcome === 'timeout') return true;
  const name = String(ev.event ?? ev.type ?? ev.kind ?? '');
  const lowerName = name.toLowerCase();
  // Recovery events (`invariant.clear` / `broken: false`) are not failures.
  if (ev.broken === false || lowerName === 'invariant.clear' || lowerName.endsWith('.clear')) return false;
  const cat = String(ev.cat ?? ev.category ?? '').toLowerCase();
  if (cat === 'invariants' || cat === 'failure' || cat === 'error') return true;
  return /\b(?:fail|failed|error|crash|crashed|refused|wedged|timeout|invariant|trap|swap_failed|materials_failed)\b/i.test(name);
}

export function filterTraceEvents(events, opts = {}) {
  const {
    cat = null,
    failures = false,
    lastMs = null,
    nowMs = Date.now(),
    sinceReload = null,
    limit = null,
  } = opts;

  let wantedCats = null;
  if (cat) {
    const rawList = Array.isArray(cat) ? cat : String(cat).split(',');
    const cleaned = rawList.map((c) => c.trim().toLowerCase()).filter(Boolean);
    if (cleaned.length > 0) wantedCats = new Set(cleaned);
  }

  let out = events;

  if (sinceReload && typeof sinceReload === 'object') {
    const { sinceSeq = null, sinceTsMs = null, sinceGen = null } = sinceReload;
    out = out.filter((ev) => {
      if (sinceSeq != null && typeof ev.seq === 'number') {
        return ev.seq >= sinceSeq;
      }
      const ts = eventTimestampMs(ev);
      if (sinceTsMs != null && ts != null) {
        return ts >= sinceTsMs;
      }
      if (sinceGen != null && typeof ev.gen === 'number') {
        return ev.gen >= sinceGen;
      }
      return true;
    });
  }

  if (lastMs != null && Number.isFinite(lastMs) && lastMs >= 0) {
    const cutoff = nowMs - lastMs;
    out = out.filter((ev) => {
      const ts = eventTimestampMs(ev);
      return ts == null ? false : ts >= cutoff;
    });
  }

  if (wantedCats) {
    out = out.filter((ev) => {
      const evCat = String(ev.cat ?? ev.category ?? '').toLowerCase();
      if (evCat && wantedCats.has(evCat)) return true;
      const evName = String(ev.event ?? ev.kind ?? '').toLowerCase();
      for (const c of wantedCats) {
        if (evName === c || evName.startsWith(`${c}.`) || evName.includes(`.${c}`)) return true;
      }
      return false;
    });
  }

  if (failures) {
    out = out.filter(isFailureEvent);
  }

  if (Number.isInteger(limit) && limit >= 0 && out.length > limit) {
    out = limit === 0 ? [] : out.slice(-limit);
  }

  return out;
}

export function findDumpByReq(traceFile, reqId) {
  if (!traceFile || !reqId) return null;
  const { records } = readJsonlSafe(traceFile);
  for (let i = records.length - 1; i >= 0; i -= 1) {
    if (records[i]?.req === reqId) return records[i];
  }
  return null;
}

export function tailTextLines(filePath, limit = 200) {
  if (!filePath) return { exists: false, lines: [] };
  let text;
  try {
    text = fs.readFileSync(filePath, 'utf8');
  } catch (err) {
    if (err?.code === 'ENOENT') return { exists: false, lines: [] };
    throw err;
  }
  return { exists: true, ...lastLines(text, limit) };
}

function lastLines(text, limit) {
  const all = text.split(/\r?\n/);
  if (all.length > 0 && all[all.length - 1] === '') all.pop();
  const lines = Number.isInteger(limit) && limit >= 0 && all.length > limit
    ? (limit === 0 ? [] : all.slice(-limit))
    : all;
  return { totalLines: all.length, lines };
}

/**
 * The last lines of a log that a session file names. The path is that file's word, so only a regular file
 * inside the session's run folder is read, and a symbolic link is refused wherever it points.
 */
export function tailRunLog(logPath, runDir, limit = 200) {
  if (!logPath) return { ok: true, exists: false, totalLines: 0, lines: [] };
  const refuse = (error) => ({ ok: false, code: 'unsafe_path', error, exists: false, totalLines: 0, lines: [] });
  if (typeof logPath !== 'string' || !path.isAbsolute(logPath)) return refuse('log path must be an absolute path');
  if (!runDir || !isPathStrictlyWithin(logPath, runDir)) {
    return refuse(`log file ${logPath} is outside run_dir ${runDir}`);
  }
  let fd = -1;
  try {
    fd = fs.openSync(logPath, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
  } catch (err) {
    if (err?.code === 'ENOENT') return { ok: true, exists: false, totalLines: 0, lines: [] };
    if (err?.code === 'ELOOP') return refuse(`refusing symlink log file: ${logPath}`);
    return { ...refuse(`failed to open ${logPath}: ${err.message}`), code: 'open_failed' };
  }
  try {
    if (!fs.fstatSync(fd).isFile()) return refuse(`log file is not a regular file: ${logPath}`);
    return { ok: true, exists: true, ...lastLines(fs.readFileSync(fd, 'utf8'), limit) };
  } finally {
    try { fs.closeSync(fd); } catch {}
  }
}

// MARK: macOS .ips crash matcher & crash-<n>.json writer

function parseIpsFile(ipsPath) {
  const text = fs.readFileSync(ipsPath, 'utf8');
  const nl = text.indexOf('\n');
  if (nl < 0) return null;
  const header = JSON.parse(text.slice(0, nl));
  const body = JSON.parse(text.slice(nl + 1));
  return { header, body };
}

export function findMatchingIpsCrash({
  pid,
  bundleId = DEFAULT_DEV_BUNDLE_ID,
  diagnosticReportsDir = path.join(os.homedir(), 'Library', 'Logs', 'DiagnosticReports'),
  sinceMs = 0,
  maxFrames = 30,
} = {}) {
  if (!Number.isInteger(pid) || pid <= 0 || !bundleId) return null;
  let names;
  try {
    names = fs.readdirSync(diagnosticReportsDir).filter((n) => n.endsWith('.ips'));
  } catch {
    return null;
  }

  const candidates = [];
  for (const name of names) {
    const full = path.join(diagnosticReportsDir, name);
    try {
      const st = fs.statSync(full);
      if (!st.isFile()) continue;
      if (sinceMs > 0 && st.mtimeMs < sinceMs - 10_000) continue;
      candidates.push({ full, mtimeMs: st.mtimeMs });
    } catch {}
  }
  candidates.sort((a, b) => b.mtimeMs - a.mtimeMs);

  for (const cand of candidates) {
    let parsed;
    try {
      parsed = parseIpsFile(cand.full);
    } catch {
      continue;
    }
    if (!parsed) continue;
    const { header, body } = parsed;
    if (body?.pid !== pid) continue;

    const ipsBundleId = body?.bundleInfo?.CFBundleIdentifier
      ?? header?.bundleID
      ?? body?.codeSigningID
      ?? null;
    if (ipsBundleId !== bundleId) continue;

    const threads = Array.isArray(body.threads) ? body.threads : [];
    const faultIdx = Number.isInteger(body.faultingThread)
      ? body.faultingThread
      : threads.findIndex((t) => t?.triggered);
    const faulting = faultIdx >= 0 ? threads[faultIdx] : null;
    const images = Array.isArray(body.usedImages) ? body.usedImages : [];
    const rawFrames = Array.isArray(faulting?.frames) ? faulting.frames.slice(0, maxFrames) : [];

    const frames = rawFrames.map((f, idx) => {
      const img = Number.isInteger(f.imageIndex) ? images[f.imageIndex] : null;
      return {
        index: idx,
        image: img?.name ?? (img?.path ? path.basename(img.path) : null),
        symbol: f.symbol ?? null,
        symbol_location: f.symbolLocation ?? null,
        image_offset: f.imageOffset ?? null,
      };
    });

    return {
      ips_path: cand.full,
      incident_id: header?.incident_id ?? body?.incident ?? null,
      capture_time: body?.captureTime ?? header?.timestamp ?? null,
      pid: body.pid,
      bundle_id: ipsBundleId,
      exception: body.exception ?? null,
      termination: body.termination ?? null,
      faulting_thread: faultIdx >= 0 ? faultIdx : null,
      frames,
    };
  }
  return null;
}

export function writeCrashReport({
  runDir,
  crashIndex,
  pid,
  bundleId = DEFAULT_DEV_BUNDLE_ID,
  code = null,
  signal = null,
  generation = null,
  uptimeMs = null,
  appLogPath = null,
  eventsFile = null,
  diagnosticReportsDir = path.join(os.homedir(), 'Library', 'Logs', 'DiagnosticReports'),
  sinceMs = 0,
}) {
  const ips = findMatchingIpsCrash({ pid, bundleId, diagnosticReportsDir, sinceMs });
  const appTailRes = tailRunLog(appLogPath, runDir, 40);
  const appTail = appTailRes.ok ? appTailRes.lines : [];
  const traceTailRes = readRotatedTraceEvents(eventsFile, { noFollow: true });
  const traceTail = traceTailRes.ok ? traceTailRes.events.slice(-50) : [];

  const report = {
    v: 1,
    index: crashIndex,
    at: new Date().toISOString(),
    pid: pid ?? null,
    bundle_id: bundleId,
    code,
    signal,
    generation,
    uptime_ms: uptimeMs,
    ips,
    app_log_tail: appTail,
    trace_tail: traceTail,
  };
  const crashPath = path.join(runDir, `crash-${crashIndex}.json`);
  writeJsonAtomic(crashPath, report);
  return { path: crashPath, report };
}

/**
 * macOS ReportCrash writes `.ips` files asynchronously (~0.4-1.5s after process exit).
 * Re-checks DiagnosticReports for an existing crash-<n>.json whose `ips` is still null
 * and atomically updates the file if a matching report has landed.
 */
export function backfillCrashIps(crashPath, {
  diagnosticReportsDir = path.join(os.homedir(), 'Library', 'Logs', 'DiagnosticReports'),
} = {}) {
  if (!crashPath) return { ok: false, updated: false, report: null, ips: null };
  let fd = -1;
  let report;
  try {
    fd = fs.openSync(crashPath, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    if (!fs.fstatSync(fd).isFile()) return { ok: false, updated: false, report: null, ips: null };
    report = JSON.parse(fs.readFileSync(fd, 'utf8'));
  } catch {
    return { ok: false, updated: false, report: null, ips: null };
  } finally {
    if (fd >= 0) {
      try { fs.closeSync(fd); } catch {}
    }
  }
  if (!report || typeof report !== 'object') return { ok: false, updated: false, report: null, ips: null };
  if (report.ips != null) return { ok: true, updated: false, report, ips: report.ips };
  if (!Number.isInteger(report.pid) || report.pid <= 0 || !report.bundle_id) {
    return { ok: true, updated: false, report, ips: null };
  }
  const atMs = Date.parse(report.at ?? '');
  const sinceMs = Number.isFinite(atMs) ? Math.max(0, atMs - (report.uptime_ms ?? 0) - 10_000) : 0;
  const ips = findMatchingIpsCrash({
    pid: report.pid,
    bundleId: report.bundle_id,
    diagnosticReportsDir,
    sinceMs,
  });
  if (!ips) return { ok: true, updated: false, report, ips: null };
  const updated = { ...report, ips };
  try {
    writeJsonAtomic(crashPath, updated);
  } catch {
    // Return the matched report even if the directory is read-only.
  }
  return { ok: true, updated: true, report: updated, ips };
}

/**
 * Unref'd background poll that retries `backfillCrashIps` after a crash so macOS's
 * asynchronous `.ips` report is attached to `crash-<n>.json` without blocking shutdown.
 */
export function scheduleCrashIpsBackfill({
  crashPath,
  diagnosticReportsDir = path.join(os.homedir(), 'Library', 'Logs', 'DiagnosticReports'),
  maxWaitMs = 4000,
  pollMs = 300,
  onMatched = () => {},
} = {}) {
  const deadline = Date.now() + Math.max(pollMs, maxWaitMs);
  let stopped = false;
  let timer = null;

  const tick = () => {
    if (stopped) return;
    const res = backfillCrashIps(crashPath, { diagnosticReportsDir });
    if (res.ips) {
      stopped = true;
      try { onMatched(res.ips, res.report); } catch {}
      return;
    }
    if (Date.now() >= deadline) {
      stopped = true;
      return;
    }
    timer = setTimeout(tick, pollMs);
    timer.unref();
  };

  timer = setTimeout(tick, pollMs);
  timer.unref();
  return {
    cancel() {
      stopped = true;
      if (timer) clearTimeout(timer);
    },
  };
}

// MARK: ctl.sock JSON-Line Protocol (Server + Client) & Liveness

export async function startCtlServer({ sockPath, sessionId, onCommand }) {
  const dir = path.dirname(sockPath);
  ensurePrivateDir(dir);
  try {
    const st = fs.lstatSync(sockPath);
    if (!st.isDirectory()) fs.unlinkSync(sockPath);
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
  }

  const connections = new Set();
  const server = net.createServer((socket) => {
    connections.add(socket);
    socket.on('error', () => {});
    socket.on('close', () => connections.delete(socket));
    const chunks = [];
    let totalBytes = 0;
    let handled = false;

    const sendAndClose = (obj) => {
      if (handled) return;
      handled = true;
      const payload = `${JSON.stringify({ v: 1, id: sessionId, ...obj })}\n`;
      try {
        socket.end(payload);
      } catch {
        try { socket.destroy(); } catch {}
      }
    };

    const idleTimer = setTimeout(() => {
      sendAndClose({ ok: false, code: 'timeout', error: 'request read timed out' });
    }, 5000);
    idleTimer.unref();

    socket.on('close', () => clearTimeout(idleTimer));

    socket.on('data', (chunk) => {
      if (handled) return;
      totalBytes += chunk.length;
      if (totalBytes > CTL_REQ_MAX_BYTES) {
        clearTimeout(idleTimer);
        sendAndClose({ ok: false, code: 'request_too_large', error: `request exceeds ${CTL_REQ_MAX_BYTES} bytes` });
        return;
      }
      chunks.push(chunk);
      const nlIdx = chunk.indexOf(0x0a);
      if (nlIdx < 0) return;

      clearTimeout(idleTimer);
      const rawLine = Buffer.concat(chunks).toString('utf8').split('\n')[0].replace(/\r$/, '');
      let req;
      try {
        req = JSON.parse(rawLine);
      } catch (err) {
        sendAndClose({ ok: false, code: 'invalid_json', error: `invalid JSON request: ${err.message}` });
        return;
      }
      if (!req || typeof req !== 'object' || Array.isArray(req) || req.v !== 1 || typeof req.cmd !== 'string') {
        sendAndClose({ ok: false, code: 'invalid_request', error: 'expected {v:1, id, cmd, args?, timeout_ms?}' });
        return;
      }
      if (req.id !== sessionId) {
        sendAndClose({ ok: false, code: 'session_id_mismatch', error: `session id mismatch (expected ${sessionId})` });
        return;
      }
      if (req.cmd === 'ping') {
        sendAndClose({ ok: true, cmd: 'ping', pid: process.pid });
        return;
      }

      Promise.resolve()
        .then(() => onCommand(req))
        .then((reply) => {
          sendAndClose(reply && typeof reply === 'object' ? reply : { ok: true, result: reply });
        })
        .catch((err) => {
          sendAndClose({ ok: false, code: 'internal_error', error: err?.message || String(err) });
        });
    });
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(sockPath, resolve);
  });
  fs.chmodSync(sockPath, 0o600);

  return {
    server,
    sockPath,
    // `server.close` waits for every open connection, and a client that says nothing never ends its own.
    close: async () => {
      const closed = new Promise((resolve) => server.close(() => resolve()));
      for (const socket of connections) socket.destroy();
      await closed;
      try { fs.rmSync(sockPath, { force: true }); } catch {}
    },
  };
}

export function sendCtlRequest({ sockPath, sessionId, cmd, args = {}, timeoutMs = 3000 }) {
  return new Promise((resolve) => {
    if (!sockPath) {
      resolve({ ok: false, code: 'no_socket', error: 'session has no ctl_sock' });
      return;
    }
    let settled = false;
    const done = (result) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { socket.destroy(); } catch {}
      resolve(result);
    };

    const socket = net.createConnection(sockPath);
    const timer = setTimeout(() => {
      done({ ok: false, code: 'timeout', timeout: true, error: `ctl.sock request '${cmd}' timed out after ${timeoutMs}ms` });
    }, Math.max(50, timeoutMs));
    timer.unref();

    const chunks = [];
    let totalBytes = 0;

    socket.on('connect', () => {
      const req = { v: 1, id: sessionId, cmd, args, timeout_ms: timeoutMs };
      try {
        socket.write(`${JSON.stringify(req)}\n`);
      } catch (err) {
        done({ ok: false, code: 'write_failed', error: err.message });
      }
    });

    socket.on('data', (chunk) => {
      totalBytes += chunk.length;
      if (totalBytes > CTL_REPLY_MAX_BYTES) {
        done({ ok: false, code: 'reply_too_large', error: `ctl.sock reply exceeded ${CTL_REPLY_MAX_BYTES} bytes` });
        return;
      }
      chunks.push(chunk);
      if (chunk.indexOf(0x0a) >= 0) {
        const line = Buffer.concat(chunks).toString('utf8').split('\n')[0].replace(/\r$/, '');
        try {
          done(JSON.parse(line));
        } catch (err) {
          done({ ok: false, code: 'protocol_error', error: `invalid JSON reply: ${err.message}` });
        }
      }
    });

    socket.on('end', () => {
      if (settled) return;
      const line = Buffer.concat(chunks).toString('utf8').trim();
      if (!line) {
        done({ ok: false, code: 'eof', error: 'ctl.sock closed without reply' });
        return;
      }
      try {
        done(JSON.parse(line));
      } catch (err) {
        done({ ok: false, code: 'protocol_error', error: `invalid JSON reply: ${err.message}` });
      }
    });

    socket.on('error', (err) => {
      done({ ok: false, code: 'connect_failed', error: err.message });
    });
  });
}

function psCommandMatches(pid, expectedSubstring) {
  if (!expectedSubstring) return true;
  const res = spawnSync('ps', ['-o', 'command=', '-p', String(pid)], { encoding: 'utf8' });
  if (res.status !== 0) return false;
  return res.stdout.includes(expectedSubstring);
}

export async function checkSessionAlive(session, { timeoutMs = 1000 } = {}) {
  if (!session || typeof session !== 'object') {
    return { alive: false, reason: 'invalid_session' };
  }
  if (session.phase === 'ended') {
    return { alive: false, reason: 'session_ended' };
  }
  if (session.ctl_sock) {
    const reply = await sendCtlRequest({
      sockPath: session.ctl_sock,
      sessionId: session.id,
      cmd: 'ping',
      timeoutMs,
    });
    if (reply && reply.ok === true && reply.id === session.id) {
      return { alive: true, reason: 'ctl_sock_ok', orchestrator_pid: reply.pid ?? session.orchestrator?.pid ?? null };
    }
    // `ctl.sock` opens only after the first builds: until then the orchestrator is the only sign of life.
    if (session.phase === 'starting' && pidAlive(session.orchestrator?.pid)) {
      return { alive: false, starting: true, reason: 'starting', error: 'session is still starting (ctl.sock not open yet)' };
    }
    return {
      alive: false,
      reason: reply?.code || 'ctl_sock_unreachable',
      error: reply?.error || 'ctl.sock did not confirm matching session id',
    };
  }
  // `launch-traced` sessions have no `ctl_sock`; verify app PID + bundle executable path.
  const appPid = session.app?.pid;
  if (!pidAlive(appPid)) {
    return { alive: false, reason: 'app_pid_dead' };
  }
  if (session.app?.bundle && !psCommandMatches(appPid, session.app.bundle)) {
    return { alive: false, reason: 'app_pid_reused' };
  }
  return { alive: true, reason: 'app_pid_alive' };
}

function listWorktrees(repoRoot) {
  const res = spawnSync('git', ['-C', repoRoot, 'worktree', 'list', '--porcelain'], { encoding: 'utf8' });
  if (res.status !== 0) return [];
  return res.stdout.split(/\r?\n/)
    .filter((line) => line.startsWith('worktree '))
    .map((line) => line.slice('worktree '.length).trim())
    .filter(Boolean);
}

/** The live sessions, of any worktree and either kind, whose data folder is `dataDir`. */
export async function findLiveSessionsOnDataDir(repoRoot, dataDir, { excludeId = '', timeoutMs = 500 } = {}) {
  const wanted = realpathNearest(dataDir);
  const live = [];
  for (const wt of new Set([repoRoot, ...listWorktrees(repoRoot)])) {
    for (const name of ['session.json', 'session-traced.json']) {
      const read = readSessionHardened(path.join(wt, 'ui-blood', '.blood-dev', name), { expectedCheckout: wt });
      if (!read.ok || read.session.id === excludeId || !read.session.data_dir) continue;
      if (realpathNearest(read.session.data_dir) !== wanted) continue;
      const check = await checkSessionAlive(read.session, { timeoutMs });
      if (check.alive || check.starting) live.push({ checkout: wt, id: read.session.id, kind: read.session.kind });
    }
  }
  return live;
}

export async function discoverWorktreeSessions(repoRoot, { excludeCheckout = repoRoot, timeoutMs = 500 } = {}) {
  const excluded = realpathNearest(excludeCheckout);
  const worktrees = listWorktrees(repoRoot).filter((wt) => realpathNearest(wt) !== excluded);

  const live = [];
  for (const wt of worktrees) {
    const sessionPath = path.join(wt, 'ui-blood', '.blood-dev', 'session.json');
    const read = readSessionHardened(sessionPath, { expectedCheckout: wt });
    if (!read.ok) continue;
    const check = await checkSessionAlive(read.session, { timeoutMs });
    if (!check.alive) continue;
    live.push({
      checkout: wt,
      id: read.session.id,
      kind: read.session.kind,
      phase: read.session.phase,
      started_at: read.session.started_at,
      engine: read.session.engine?.kind ?? 'none',
      app_pid: read.session.app?.pid ?? null,
    });
  }
  return live;
}

// MARK: Reusable Hot Control Plane (`hot.sock` + `ctl.sock` coordinator)

function parseQueryReplyPayload(rest, { allowedDirs = [] } = {}) {
  const trimmed = rest.trim();
  if (!trimmed) return { ok: true, data: null };
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    try {
      return { ok: true, data: JSON.parse(trimmed) };
    } catch (err) {
      return { ok: false, error: `invalid query_reply JSON: ${err.message}`, raw: trimmed };
    }
  }
  const fileMatch = trimmed.match(/^file=(\S+)/);
  if (fileMatch) {
    const filePath = fileMatch[1];
    if (!path.isAbsolute(filePath) || isSymlink(filePath)) {
      return { ok: false, error: `unsafe query_reply file path: ${filePath}` };
    }
    if (allowedDirs.length > 0 && !allowedDirs.some((d) => isPathStrictlyWithin(filePath, d))) {
      return { ok: false, error: `query_reply file outside allowed dirs: ${filePath}` };
    }
    try {
      const data = JSON.parse(fs.readFileSync(filePath, 'utf8'));
      return { ok: true, data };
    } catch (err) {
      return { ok: false, error: `failed reading query_reply file: ${err.message}` };
    }
  }
  return { ok: true, data: { raw: trimmed } };
}

function defaultCaptureSample(pid, outPath, timeoutMs = SAMPLE_BUDGET_MS) {
  return new Promise((resolve) => {
    const child = spawn('/usr/bin/sample', [String(pid), '1', '-file', outPath], { stdio: 'ignore' });
    let done = false;
    const finish = (ok) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      resolve({ ok: ok && fs.existsSync(outPath), path: ok && fs.existsSync(outPath) ? outPath : null });
    };
    const timer = setTimeout(() => {
      try { child.kill('SIGKILL'); } catch {}
      finish(false);
    }, Math.max(300, timeoutMs));
    timer.unref();
    child.on('error', () => finish(false));
    child.on('close', (code) => finish(code === 0));
  });
}

/** Runs its tasks one at a time, in the order they came. A task that fails leaves the lane free. */
export function createSerialLane() {
  let tail = Promise.resolve();
  let pending = 0;
  return {
    get busy() { return pending > 0; },
    run(task) {
      pending += 1;
      const done = tail.then(async () => {
        try { return await task(); } finally { pending -= 1; }
      });
      tail = done.then(() => {}, () => {});
      return done;
    },
    idle: () => tail,
  };
}

const DEADLINE_PASSED = Symbol('deadline passed');

function withDeadline(promise, ms) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => resolve(DEADLINE_PASSED), Math.max(0, ms));
    promise.then(
      (value) => { clearTimeout(timer); resolve(value); },
      (err) => { clearTimeout(timer); reject(err); },
    );
  });
}

/**
 * Coordinates the dedicated `hot.sock` channel (for the app alone), the separate `ctl.sock`
 * channel (for agents / `dev-ctl`), request-ID matched `dump` & `query` (`lint`/`a11y`/`metrics`),
 * SIGUSR1 wedged-loop detection (`loop: "blocked"` vs `"wedged"`), and source-hash-verified
 * `reload` awaiting `[ravine-hot] frame_ready gen=N`.
 *
 * What the app shows is not kept here: `getLoaded` answers with its generation and the digest of the
 * sources it was built from (`createReloadPipeline`), null while no frame of it has been seen.
 */
export function createHotControlPlane(opts) {
  const {
    sessionId,
    hotSockPath,
    ctlSockPath,
    runDir,
    traceFile,
    eventsFile = path.join(runDir, 'trace.events.jsonl'),
    getSourceDigest,
    getAppState,
    getLoaded,
    isPipelineBusy = () => false,
    buildAndReload,
    onRestart = async () => ({ ok: false, error: 'restart not implemented' }),
    onGetStatus = () => ({}),
    onConverged = () => {},
    onReloadStarted = () => {},
    onSwapConfirmed = () => {},
    onSwapFailed = () => {},
    onFrameReady = () => {},
    onAppClosed = () => {},
    onMaterialsConfirmed = () => {},
    onMaterialsFailed = () => {},
    sendSigusr1 = (pid) => process.kill(pid, 'SIGUSR1'),
    captureSample = defaultCaptureSample,
    dumpTimeoutMs = 1500,
    probeTimeoutMs = 600,
    queryTimeoutMs = 2000,
    frameReadyTimeoutMs = 15_000,
    allowedReplyDirs = [runDir],
  } = opts;

  let hotServer = null;
  let hotClient = null;
  const hotConnections = new Set();
  let ctlHandle = null;
  let queuedHotLines = [];

  let frameReadyGen = 0; // 0 while no generation of the running app has drawn a frame
  let lastReloadAtMs = null;
  let lastReloadStartedAtMs = null;
  let sampleCounter = 0;

  let inFlightReload = null; // { promise, force }
  const dumpWaiters = new Map(); // reqId -> { resolve, timer }
  const queryWaiters = new Map(); // reqId -> { resolve, timer }
  const frameWaiters = []; // { minGen, resolve, timer }
  const materialsWaiters = new Set(); // (result) => void
  let pendingSwapMeta = null; // { gen, sentAt }
  let pendingMaterialsMeta = null; // { gen, sentAt }

  function sendHot(line) {
    if (!hotClient || hotClient.destroyed) return false;
    try {
      hotClient.write(`${line}\n`);
      return true;
    } catch {
      return false;
    }
  }

  function sendHotOrQueue(line) {
    if (sendHot(line)) return true;
    queuedHotLines.push(line);
    return false;
  }

  // Taken before the new code runs, so that what it records from its first line on is after this time.
  function markReloadStarted() {
    lastReloadStartedAtMs = Date.now();
    onReloadStarted({ atMs: lastReloadStartedAtMs });
  }

  function sendSwap({ gen, path: dylibPath }) {
    markReloadStarted();
    pendingSwapMeta = { gen, sentAt: performance.now() };
    return sendHotOrQueue(`reload ${dylibPath}`);
  }

  function sendMaterials({ path: metallibPath }) {
    markReloadStarted();
    pendingMaterialsMeta = { sentAt: performance.now() };
    return sendHotOrQueue(`materials ${metallibPath}`);
  }

  function beginLaunch() {
    markReloadStarted();
    queuedHotLines = [];
    pendingSwapMeta = null;
    pendingMaterialsMeta = null;
    frameReadyGen = 0;
  }

  function waitForMaterials(timeoutMs) {
    return new Promise((resolve) => {
      const settle = (result) => {
        clearTimeout(timer);
        materialsWaiters.delete(settle);
        resolve(result);
      };
      const timer = setTimeout(() => {
        settle({ ok: false, timeout: true, error: 'timed out waiting for materials_confirmed' });
      }, Math.max(100, timeoutMs));
      timer.unref();
      materialsWaiters.add(settle);
    });
  }

  function resolveMaterialsWaiters(result) {
    for (const settle of [...materialsWaiters]) settle(result);
  }

  function waitForFrameReady(targetGen, timeoutMs = frameReadyTimeoutMs) {
    if (frameReadyGen >= targetGen) {
      return Promise.resolve({ ok: true, gen: frameReadyGen });
    }
    return new Promise((resolve) => {
      const waiter = {
        minGen: targetGen,
        resolve: (res) => {
          clearTimeout(waiter.timer);
          resolve(res);
        },
        timer: null,
      };
      waiter.timer = setTimeout(() => {
        const idx = frameWaiters.indexOf(waiter);
        if (idx >= 0) frameWaiters.splice(idx, 1);
        resolve({ ok: false, timeout: true, error: `timed out waiting for frame_ready gen=${targetGen}` });
      }, Math.max(100, timeoutMs));
      waiter.timer.unref();
      frameWaiters.push(waiter);
    });
  }

  function resolveFrameWaiters(res, matchFn = () => true) {
    for (let i = frameWaiters.length - 1; i >= 0; i -= 1) {
      const w = frameWaiters[i];
      if (!matchFn(w)) continue;
      frameWaiters.splice(i, 1);
      w.resolve(res);
    }
  }

  function notifyAppClosed({ code, signal, crashFile = null, generation = getLoaded().gen }) {
    frameReadyGen = 0;
    onAppClosed({ code, signal });
    for (const [reqId, w] of dumpWaiters.entries()) {
      dumpWaiters.delete(reqId);
      clearTimeout(w.timer);
      w.resolve({ ok: false, app: 'crashed', error: 'app_exited', code, signal, crash_file: crashFile });
    }
    for (const [reqId, w] of queryWaiters.entries()) {
      queryWaiters.delete(reqId);
      clearTimeout(w.timer);
      w.resolve({ ok: false, app: 'crashed', error: 'app_exited', code, signal, crash_file: crashFile });
    }
    resolveFrameWaiters({
      ok: false,
      error: 'first_frame_crash',
      app: 'crashed',
      gen: generation,
      exit: { code, signal },
      crash_file: crashFile,
    });
    resolveMaterialsWaiters({ ok: false, error: 'app_exited', app: 'crashed', exit: { code, signal }, crash_file: crashFile });
    pendingSwapMeta = null;
    pendingMaterialsMeta = null;
  }

  function handleAppStderrLine(line) {
    if (!line || !line.startsWith('[ravine-hot] ')) return false;

    const frameMatch = line.match(/^\[ravine-hot\] frame_ready\b.*\bgen=(\d+)\b/);
    if (frameMatch) {
      const g = Number.parseInt(frameMatch[1], 10);
      frameReadyGen = Math.max(frameReadyGen, g);
      lastReloadAtMs = Date.now();
      const elapsedMs = pendingSwapMeta && pendingSwapMeta.gen === g
        ? Math.round(performance.now() - pendingSwapMeta.sentAt)
        : null;
      if (pendingSwapMeta && pendingSwapMeta.gen <= g) pendingSwapMeta = null;
      onFrameReady({ gen: g, elapsedMs, line });
      resolveFrameWaiters({ ok: true, gen: g, elapsed_ms: elapsedMs }, (w) => g >= w.minGen);
      return true;
    }

    const swapMatch = line.match(/^\[ravine-hot\] swap_confirmed\b.*\bgen=(\d+)\b/);
    if (swapMatch) {
      const g = Number.parseInt(swapMatch[1], 10);
      const elapsedMs = pendingSwapMeta && pendingSwapMeta.gen === g
        ? Math.round(performance.now() - pendingSwapMeta.sentAt)
        : null;
      onSwapConfirmed({ gen: g, elapsedMs, line });
      return true;
    }

    if (line.startsWith('[ravine-hot] swap_failed')) {
      pendingSwapMeta = null;
      const detail = line.slice('[ravine-hot] '.length);
      onSwapFailed({ detail, line });
      resolveFrameWaiters({ ok: false, error: 'swap_failed', detail });
      return true;
    }

    if (line.startsWith('[ravine-hot] materials_confirmed')) {
      const elapsedMs = pendingMaterialsMeta
        ? Math.round(performance.now() - pendingMaterialsMeta.sentAt)
        : null;
      pendingMaterialsMeta = null;
      onMaterialsConfirmed({ elapsedMs, line, path: line.match(/\bpath=(.+)$/)?.[1].trim() ?? null });
      resolveMaterialsWaiters({ ok: true, elapsed_ms: elapsedMs });
      return true;
    }

    if (line.startsWith('[ravine-hot] materials_failed')) {
      pendingMaterialsMeta = null;
      const detail = line.slice('[ravine-hot] '.length);
      onMaterialsFailed({ detail, line });
      resolveMaterialsWaiters({ ok: false, error: 'materials_failed', detail });
      return true;
    }

    const dumpMatch = line.match(/^\[ravine-hot\] dump_confirmed\b.*\breq=([^\s]+)/);
    if (dumpMatch) {
      const reqId = dumpMatch[1];
      const waiter = dumpWaiters.get(reqId);
      if (waiter) {
        dumpWaiters.delete(reqId);
        clearTimeout(waiter.timer);
        waiter.resolve({ ok: true, req: reqId });
      }
      return true;
    }

    const dumpFailMatch = line.match(/^\[ravine-hot\] dump_failed\b.*\breq=([^\s]+)/);
    if (dumpFailMatch) {
      const reqId = dumpFailMatch[1];
      const waiter = dumpWaiters.get(reqId);
      if (waiter) {
        dumpWaiters.delete(reqId);
        clearTimeout(waiter.timer);
        waiter.resolve({ ok: false, failed: true, req: reqId, error: 'dump_failed' });
      }
      return true;
    }

    if (line.startsWith('[ravine-hot] query_reply ')) {
      const rest = line.slice('[ravine-hot] query_reply '.length).trim();
      let reqId = null;
      let payloadRest = rest;
      const reqPrefix = rest.match(/^req=([^\s]+)(?:\s+(.*))?$/);
      if (reqPrefix) {
        reqId = reqPrefix[1];
        payloadRest = reqPrefix[2] ?? '';
        const parsed = parseQueryReplyPayload(payloadRest, { allowedDirs: allowedReplyDirs });
        const waiter = queryWaiters.get(reqId);
        if (waiter) {
          queryWaiters.delete(reqId);
          clearTimeout(waiter.timer);
          waiter.resolve(parsed.ok ? { ok: true, req: reqId, data: parsed.data } : { ok: false, req: reqId, error: parsed.error });
        }
      } else if (rest.startsWith('{')) {
        const parsed = parseQueryReplyPayload(rest, { allowedDirs: allowedReplyDirs });
        if (parsed.ok && parsed.data && typeof parsed.data.req === 'string') {
          const waiter = queryWaiters.get(parsed.data.req);
          if (waiter) {
            queryWaiters.delete(parsed.data.req);
            clearTimeout(waiter.timer);
            waiter.resolve({ ok: true, req: parsed.data.req, data: parsed.data });
          }
        }
      }
      return true;
    }

    return false;
  }

  // The default leaves `sample` its own budget once `hot.sock` and SIGUSR1 have both had theirs.
  async function requestDump({ timeoutMs = DUMP_TIMEOUT_MS } = {}) {
    const startedAt = Date.now();
    const app = getAppState();
    if (!app?.alive || !app?.pid) {
      return {
        ok: false,
        app: app?.crashed ? 'crashed' : 'stopped',
        error: app?.crashed ? 'app_crashed' : 'app_not_running',
        crash_file: app?.lastCrashFile ?? null,
        exit: app?.lastExit ?? null,
      };
    }

    const reqId = `req_${Date.now().toString(36)}_${crypto.randomBytes(4).toString('hex')}`;
    const effDumpTimeout = Math.max(80, Math.min(dumpTimeoutMs, Math.floor(timeoutMs * 0.45)));

    const waitConfirm = new Promise((resolve) => {
      const timer = setTimeout(() => {
        dumpWaiters.delete(reqId);
        resolve({ ok: false, timeout: true });
      }, effDumpTimeout);
      timer.unref();
      dumpWaiters.set(reqId, { resolve, timer });
    });

    const sent = sendHot(`dump ${reqId}`);
    if (!sent) {
      const w = dumpWaiters.get(reqId);
      if (w) {
        dumpWaiters.delete(reqId);
        clearTimeout(w.timer);
      }
      return { ok: false, error: 'hot_sock_not_connected' };
    }

    const confirmed = await waitConfirm;
    if (confirmed.ok) {
      // Allow a brief flush window if dump_confirmed arrived just before trace file buffer flush.
      let dump = findDumpByReq(traceFile, reqId);
      if (!dump) {
        for (let i = 0; i < 6 && !dump; i += 1) {
          await new Promise((r) => setTimeout(r, 20));
          dump = findDumpByReq(traceFile, reqId);
        }
      }
      if (!dump) {
        return { ok: false, req: reqId, error: 'dump_confirmed_missing_trace_line', trace_file: traceFile };
      }
      return { ok: true, req: reqId, source: 'hot.sock', dump };
    }

    if (confirmed.app === 'crashed' || confirmed.failed) {
      return confirmed;
    }

    // No `dump_confirmed` within deadline -> probe SIGUSR1 to distinguish blocked vs wedged!
    const appNow = getAppState();
    if (!appNow?.alive || !appNow?.pid) {
      return {
        ok: false,
        app: 'crashed',
        error: 'app_exited',
        crash_file: appNow?.lastCrashFile ?? null,
        exit: appNow?.lastExit ?? null,
      };
    }

    const beforeRecords = readJsonlSafe(traceFile).records;
    const beforeCount = beforeRecords.length;
    try {
      sendSigusr1(appNow.pid);
    } catch (err) {
      const afterErrApp = getAppState();
      return {
        ok: false,
        app: afterErrApp?.alive ? 'running' : 'crashed',
        error: `sigusr1_probe_failed: ${err.message}`,
        crash_file: afterErrApp?.lastCrashFile ?? null,
      };
    }

    const elapsed1 = Date.now() - startedAt;
    const remainingForProbe = Math.max(80, Math.min(probeTimeoutMs, Math.floor((timeoutMs - elapsed1) * 0.45)));
    const probeDeadline = Date.now() + remainingForProbe;
    let sigusr1Line = null;
    while (Date.now() < probeDeadline) {
      const curApp = getAppState();
      if (!curApp?.alive) {
        return {
          ok: false,
          app: 'crashed',
          error: 'app_exited',
          crash_file: curApp?.lastCrashFile ?? null,
          exit: curApp?.lastExit ?? null,
        };
      }
      const { records } = readJsonlSafe(traceFile);
      if (records.length > beforeCount) {
        sigusr1Line = records[records.length - 1];
        break;
      }
      await new Promise((r) => setTimeout(r, 25));
    }

    if (sigusr1Line) {
      return {
        ok: false,
        timeout: true,
        code: 'timeout',
        loop: 'blocked',
        req: reqId,
        error: 'hot poll loop did not answer dump within timeout, but main thread answered SIGUSR1',
        sigusr1_dump: sigusr1Line,
      };
    }

    // Main thread did not answer SIGUSR1 either -> wedged! Capture bounded sample.
    const elapsed2 = Date.now() - startedAt;
    const sampleBudget = Math.max(0, timeoutMs - elapsed2 - 150);
    let sampleFile = null;
    if (sampleBudget >= 100 && getAppState()?.alive) {
      sampleCounter += 1;
      const outPath = path.join(runDir, `sample-${sampleCounter}.txt`);
      const sampleRes = await captureSample(appNow.pid, outPath, Math.min(SAMPLE_BUDGET_MS, sampleBudget));
      if (sampleRes?.ok && sampleRes.path) sampleFile = sampleRes.path;
    }

    const finalApp = getAppState();
    if (!finalApp?.alive) {
      return {
        ok: false,
        app: 'crashed',
        error: 'app_exited',
        crash_file: finalApp?.lastCrashFile ?? null,
        exit: finalApp?.lastExit ?? null,
      };
    }

    return {
      ok: false,
      timeout: true,
      code: 'timeout',
      loop: 'wedged',
      req: reqId,
      error: 'app did not answer dump or SIGUSR1 probe (main thread wedged)',
      sample_file: sampleFile,
    };
  }

  async function requestQuery(verb, { timeoutMs = 2000 } = {}) {
    if (!['lint', 'a11y', 'metrics'].includes(verb)) {
      return { ok: false, error: `unsupported query verb: ${verb}` };
    }
    const app = getAppState();
    if (!app?.alive || !app?.pid) {
      return {
        ok: false,
        app: app?.crashed ? 'crashed' : 'stopped',
        error: app?.crashed ? 'app_crashed' : 'app_not_running',
        crash_file: app?.lastCrashFile ?? null,
      };
    }

    const reqId = `qry_${Date.now().toString(36)}_${crypto.randomBytes(4).toString('hex')}`;
    const effTimeout = Math.max(100, Math.min(queryTimeoutMs, timeoutMs));

    const waitReply = new Promise((resolve) => {
      const timer = setTimeout(() => {
        queryWaiters.delete(reqId);
        resolve({ ok: false, timeout: true, code: 'timeout', req: reqId, verb, error: `query '${verb}' timed out after ${effTimeout}ms` });
      }, effTimeout);
      timer.unref();
      queryWaiters.set(reqId, { resolve, timer });
    });

    if (!sendHot(`query ${reqId} ${verb}`)) {
      const w = queryWaiters.get(reqId);
      if (w) {
        queryWaiters.delete(reqId);
        clearTimeout(w.timer);
      }
      return { ok: false, verb, error: 'hot_sock_not_connected' };
    }

    return waitReply;
  }

  // A pass that says it is done is held to what the app has shown: its generation on screen, and the
  // sources it built from loaded.
  async function runSingleBuildPass({ force }) {
    const startDigest = getSourceDigest();
    let res;
    try {
      res = await buildAndReload({ force });
    } catch (err) {
      res = { ok: false, error: 'reload_error', detail: err?.message || String(err) };
    }
    const builtDigest = res?.digest ?? startDigest;
    if (res?.ok) {
      const loaded = getLoaded();
      if (loaded.digest !== builtDigest || frameReadyGen === 0 || frameReadyGen < (res.gen ?? loaded.gen)) {
        return { ...res, ok: false, error: 'frame_not_ready', frame_ready_gen: frameReadyGen, builtDigest };
      }
      return { ...res, ok: true, builtDigest };
    }
    return { ok: false, error: 'reload_failed', ...res, builtDigest };
  }

  function isConverged() {
    const loaded = getLoaded();
    return Boolean(getAppState()?.alive && loaded.digest && loaded.digest === getSourceDigest()
      && frameReadyGen > 0 && frameReadyGen >= loaded.gen);
  }

  /**
   * Answers once the app shows what is on disk, or says why it does not. A pass belongs to the session and
   * not to the caller: one that arrives meanwhile joins it, and a caller whose time is up leaves it running.
   */
  async function requestReload({ force = false, timeoutMs = 60_000 } = {}) {
    const deadline = Date.now() + Math.max(500, timeoutMs);
    if (!force && !inFlightReload && !isPipelineBusy() && isConverged()) {
      onConverged();
      const { gen, digest } = getLoaded();
      return { ok: true, already: true, gen, digest };
    }

    let mustForce = force;
    for (let pass = 0; pass < 8; pass += 1) {
      const remaining = deadline - Date.now();
      let res = DEADLINE_PASSED;
      if (remaining > 0) {
        if (!inFlightReload) {
          const flight = { force: mustForce, promise: null };
          inFlightReload = flight;
          flight.promise = runSingleBuildPass({ force: mustForce }).finally(() => {
            if (inFlightReload === flight) inFlightReload = null;
          });
        }
        if (inFlightReload.force) mustForce = false;
        res = await withDeadline(inFlightReload.promise, remaining);
      }
      if (res === DEADLINE_PASSED) {
        return { ok: false, timeout: true, code: 'timeout', error: 'reload timed out waiting for source convergence' };
      }
      if (mustForce) continue;

      // An edit that landed during the build is in the next pass, whether this one succeeded or not.
      const isCurrent = getSourceDigest() === res.builtDigest;
      if (!res.ok) {
        if (!isCurrent) continue;
        return res;
      }
      if (!isCurrent) continue;
      if (isConverged()) return { ...res, already: Boolean(res.already) };
      const app = getAppState();
      return { ...res, ok: false, app: 'crashed', error: 'app_exited', crash_file: app?.lastCrashFile ?? null, exit: app?.lastExit ?? null };
    }

    return { ok: false, error: 'reload_exceeded_convergence_passes' };
  }

  async function handleCtlCommand(req) {
    const args = req.args && typeof req.args === 'object' ? req.args : {};
    const defaultMs = req.cmd === 'dump' ? DUMP_TIMEOUT_MS : 3000;
    const timeoutMs = Number.isInteger(req.timeout_ms) && req.timeout_ms > 0 ? req.timeout_ms : defaultMs;

    switch (req.cmd) {
      case 'status': {
        const curDigest = getSourceDigest();
        const loaded = getLoaded();
        const iso = (ms) => (ms ? new Date(ms).toISOString() : null);
        return {
          ok: true,
          gen: loaded.gen,
          frame_ready_gen: frameReadyGen,
          loaded_digest: loaded.digest,
          current_digest: curDigest,
          dirty: curDigest !== loaded.digest,
          last_reload_at: iso(lastReloadAtMs),
          last_reload_at_ms: lastReloadAtMs,
          last_reload_started_at: iso(lastReloadStartedAtMs),
          last_reload_started_at_ms: lastReloadStartedAtMs,
          hot_connected: Boolean(hotClient && !hotClient.destroyed),
          build_in_flight: Boolean(inFlightReload) || isPipelineBusy(),
          ...onGetStatus(),
        };
      }
      case 'dump': {
        const dumpRes = await requestDump({ timeoutMs });
        if (!dumpRes.ok || !args.lint) return dumpRes;
        const lintRes = await requestQuery('lint', { timeoutMs: Math.min(2000, timeoutMs) });
        return { ...dumpRes, lint: lintRes.ok ? lintRes.data : { ok: false, error: lintRes.error } };
      }
      case 'lint':
        return requestQuery('lint', { timeoutMs });
      case 'a11y':
        return requestQuery('a11y', { timeoutMs });
      case 'metrics':
        return requestQuery('metrics', { timeoutMs });
      case 'reload':
        return requestReload({ force: Boolean(args.force), timeoutMs: Math.max(timeoutMs, 1000) });
      case 'restart':
        return onRestart({ target: args.target, timeoutMs });
      case 'bundle': {
        const statusData = await handleCtlCommand({ cmd: 'status', args: {}, timeout_ms: 1500 });
        const dumpMs = Math.max(1000, Math.min(DUMP_TIMEOUT_MS, timeoutMs - 2500));
        const dumpData = await requestDump({ timeoutMs: dumpMs });
        const lintData = await requestQuery('lint', { timeoutMs: Math.min(2000, timeoutMs) });
        return createDiagnosticBundle({
          runDir,
          session: statusData.session ?? null,
          status: statusData,
          dump: dumpData,
          lint: lintData,
          traceFile,
          eventsFile,
          appLog: statusData.session?.app_log ?? path.join(runDir, 'app.log'),
          engineLog: statusData.session?.engine_log ?? path.join(runDir, 'engine.log'),
        });
      }
      default:
        return { ok: false, code: 'unknown_cmd', error: `unknown ctl command: ${req.cmd}` };
    }
  }

  async function start() {
    ensurePrivateDir(path.dirname(hotSockPath));
    try { fs.rmSync(hotSockPath, { force: true }); } catch {}

    hotServer = net.createServer((socket) => {
      hotConnections.add(socket);
      if (hotClient && !hotClient.destroyed) hotClient.destroy();
      hotClient = socket;
      socket.on('error', () => {});
      socket.on('close', () => {
        hotConnections.delete(socket);
        if (hotClient === socket) hotClient = null;
      });
      if (queuedHotLines.length > 0) {
        const pending = queuedHotLines;
        queuedHotLines = [];
        for (const line of pending) sendHot(line);
      }
    });

    await new Promise((resolve, reject) => {
      hotServer.once('error', reject);
      hotServer.listen(hotSockPath, resolve);
    });
    fs.chmodSync(hotSockPath, 0o600);

    ctlHandle = await startCtlServer({
      sockPath: ctlSockPath,
      sessionId,
      onCommand: handleCtlCommand,
    });
  }

  async function close() {
    notifyAppClosed({ code: null, signal: 'SHUTDOWN' });
    if (hotServer) {
      const closed = new Promise((resolve) => hotServer.close(() => resolve()));
      for (const socket of hotConnections) socket.destroy();
      await closed;
      hotServer = null;
    }
    hotClient = null;
    try { fs.rmSync(hotSockPath, { force: true }); } catch {}
    if (ctlHandle) {
      await ctlHandle.close();
      ctlHandle = null;
    }
  }

  return {
    start,
    close,
    sendHot,
    sendSwap,
    sendMaterials,
    beginLaunch,
    handleAppStderrLine,
    notifyAppClosed,
    waitForFrameReady,
    waitForMaterials,
    requestDump,
    requestQuery,
    requestReload,
    getState: () => ({
      frameReadyGen,
      lastReloadAtMs,
      lastReloadStartedAtMs,
      hotConnected: Boolean(hotClient && !hotClient.destroyed),
      buildInFlight: Boolean(inFlightReload) || isPipelineBusy(),
    }),
  };
}

// MARK: Reload pipeline (materials -> native host -> UI dylib -> swap or launch)

/**
 * Brings the running app to the sources on disk, one step at a time in one lane: reloads and restarts of
 * the app and of the host never overlap.
 *
 * It keeps two things apart. `dylib`, `materials` and `hostDigest` are what the last good builds left on
 * disk. `loaded` is what the app runs: the host and the shaders it was launched with, and the UI only from
 * its `frame_ready` on. Between a launch or a swap and that frame no UI counts as loaded, so a build that
 * compiled and was never shown is built again by the next reload.
 *
 * `hot` is the control plane. The effects do the work: `readSources`, `isAppRunning`, `stopApp`,
 * `launchApp`, `beforeLaunch`, `buildHost`, `buildDylib` and `compileMaterials`. A build effect may answer
 * with the digest of the very sources it read (`bloodDigest`, `hostDigest`), when it reads them later
 * than the pass did.
 */
export function createReloadPipeline({
  hot,
  initial,
  readSources,
  isAppRunning,
  stopApp,
  launchApp,
  beforeLaunch = async () => {},
  buildHost,
  buildDylib,
  compileMaterials,
  isStopping = () => false,
  frameReadyTimeoutMs = 15_000,
  materialsTimeoutMs = 5000,
}) {
  const NOTHING = { gen: null, bloodDigest: null, materialsDigest: null, hostDigest: null };
  const lane = createSerialLane();

  let buildCount = initial.gen; // numbers every build, good or not
  let dylib = { gen: initial.gen, path: initial.path, bloodDigest: initial.bloodDigest };
  let materials = { path: initial.materialsPath, digest: initial.materialsDigest };
  let hostDigest = initial.hostDigest;
  let hostBuildFailed = false;

  let loaded = NOTHING;
  let awaited = null; // { gen, bloodDigest } of the generation whose first frame is to come
  let fallback = null; // what the app returns to when the swap under way fails: { loaded, dylib }

  const stopping = () => ({ ok: false, error: 'session_stopping' });

  function noteFrameReady(gen) {
    if (awaited?.gen !== gen) return;
    loaded = { ...loaded, bloodDigest: awaited.bloodDigest };
    awaited = null;
    fallback = null;
  }

  // The app runs the generation from before the swap again, and its dylib is the last one known to load.
  function noteSwapFailed() {
    if (!fallback) return;
    ({ loaded, dylib } = fallback);
    awaited = null;
    fallback = null;
  }

  function noteMaterialsConfirmed(metallibPath) {
    if (metallibPath && path.basename(metallibPath) !== path.basename(materials.path)) return;
    if (loaded.gen !== null) loaded = { ...loaded, materialsDigest: materials.digest };
  }

  function noteAppClosed() {
    loaded = NOTHING;
    awaited = null;
    fallback = null;
  }

  /** Shows the last good dylib in a new process of the last good host. */
  async function launchBuilt() {
    await beforeLaunch();
    if (isStopping()) return stopping();
    hot.beginLaunch();
    const { gen, path: dylibPath, bloodDigest } = dylib;
    loaded = { gen, bloodDigest: null, materialsDigest: materials.digest, hostDigest };
    awaited = { gen, bloodDigest };
    fallback = null;
    if (!launchApp({ gen, path: dylibPath })) {
      noteAppClosed();
      return { ok: false, error: 'app_launch_failed', gen };
    }
    return { ...await hot.waitForFrameReady(gen, frameReadyTimeoutMs), gen };
  }

  /** Shows the dylib just built in the running app. */
  async function swapTo(next) {
    fallback = { loaded, dylib };
    awaited = { gen: next.gen, bloodDigest: next.bloodDigest };
    loaded = { ...loaded, gen: next.gen, bloodDigest: null };
    dylib = next;
    hot.sendSwap(next);
    return { ...await hot.waitForFrameReady(next.gen, frameReadyTimeoutMs), gen: next.gen };
  }

  async function rebuildHost() {
    const source = readSources().hostDigest;
    await stopApp({ checkpoint: true });
    if (isStopping()) return stopping();
    let res;
    try {
      res = await buildHost({ materialsPath: materials.path });
    } catch (err) {
      res = { ok: false, detail: err?.message || String(err), diagnostics: [] };
    }
    hostBuildFailed = !res.ok;
    if (!res.ok) return { ...res, error: 'host_build_failed' };
    hostDigest = res.hostDigest ?? source;
    return res;
  }

  async function converge({ force, hasWaited }) {
    const want = readSources();
    const wanted = () => combineSourceDigests(want);
    const needHost = hostBuildFailed || want.hostDigest !== hostDigest;
    let hostMs = null;

    if (want.materialsDigest !== materials.digest) {
      const res = await compileMaterials({ skipBundle: needHost });
      if (!res.ok) return { ...res, error: 'materials_compile_failed', digest: wanted() };
      materials = { path: res.path, digest: want.materialsDigest };
    }
    if (isStopping()) return stopping();

    if (needHost) {
      const res = await rebuildHost();
      if (!res.ok) return { ...res, digest: wanted() };
      want.hostDigest = hostDigest;
      hostMs = res.ms ?? null;
    }

    const isRunning = isAppRunning();
    let materialsRes = { ok: true };
    let sentMaterials = false;
    if (isRunning && want.materialsDigest !== loaded.materialsDigest) {
      sentMaterials = true;
      hot.sendMaterials(materials);
      materialsRes = await hot.waitForMaterials(materialsTimeoutMs);
    }

    // The app is compared with what it shows, not with what is built: the host refuses a path that failed
    // to load before, so a dylib that was built and never shown is built again under a new number.
    const shownBlood = isRunning ? loaded.bloodDigest : dylib.bloodDigest;
    let built = null;
    if (force || want.bloodDigest !== shownBlood || !fs.existsSync(dylib.path)) {
      if (isStopping()) return stopping();
      buildCount += 1;
      const gen = buildCount;
      built = await buildDylib({ gen });
      if (!built.ok) return { error: 'compile_failed', ...built, gen, digest: wanted() };
      want.bloodDigest = built.bloodDigest ?? want.bloodDigest;
    }
    if (isStopping()) return stopping();

    const next = built && { gen: buildCount, path: built.path, bloodDigest: want.bloodDigest };
    const timings = { build_ms: built?.ms ?? null, host_ms: hostMs };
    let isUnchanged = false;
    let shown;
    if (!isAppRunning()) {
      if (next) dylib = next;
      shown = await launchBuilt();
    } else if (next) {
      shown = await swapTo(next);
    } else {
      isUnchanged = true;
      shown = { ok: true, gen: loaded.gen };
    }
    if (!shown.ok) return { ...shown, ...timings, digest: wanted() };
    if (!materialsRes.ok && loaded.materialsDigest !== want.materialsDigest) {
      return { ...materialsRes, gen: shown.gen, ...timings, digest: wanted() };
    }
    return {
      ok: true,
      gen: shown.gen,
      digest: wanted(),
      ...timings,
      elapsed_ms: shown.elapsed_ms ?? materialsRes.elapsed_ms ?? null,
      materials_reloaded: sentMaterials,
      host_rebuilt: needHost,
      // A pass that found its work done by the one it waited for did not find it done already.
      already: isUnchanged && !sentMaterials && !hasWaited,
    };
  }

  function reload({ force = false } = {}) {
    const hasWaited = lane.busy;
    return lane.run(() => (isStopping() ? stopping() : converge({ force, hasWaited })));
  }

  /**
   * Restarts the app, or rebuilds the host and then restarts the app, on the last dylib that was built:
   * sources that do not compile keep nobody from a restart. A restart whose caller has given up by the
   * time its turn comes is not done.
   */
  function restart({ target, timeoutMs = 30_000 }) {
    const deadline = Date.now() + timeoutMs;
    const late = { ok: false, target, timeout: true, code: 'timeout', error: `restart ${target} timed out` };
    const task = lane.run(async () => {
      if (isStopping()) return { ...stopping(), target };
      if (Date.now() >= deadline) return late;
      let host = null;
      if (target === 'host') {
        host = await rebuildHost();
        if (!host.ok) return { ...host, target };
      } else {
        await stopApp({ checkpoint: true });
      }
      const shown = await launchBuilt();
      return { ...shown, target, ...(host ? { ms: host.ms ?? null } : {}) };
    });
    return withDeadline(task, timeoutMs).then((res) => (res === DEADLINE_PASSED ? late : res));
  }

  function noteConverged() {
    if (hostBuildFailed && readSources().hostDigest === hostDigest) {
      hostBuildFailed = false;
    }
  }

  return {
    reload,
    restart,
    noteFrameReady,
    noteSwapFailed,
    noteMaterialsConfirmed,
    noteAppClosed,
    noteConverged,
    isBusy: () => lane.busy,
    getLoaded: () => ({ gen: loaded.gen, digest: combineSourceDigests(loaded) }),
    getState: () => ({
      buildCount,
      latestDylibGen: dylib.gen,
      latestDylib: dylib.path,
      hostBuildFailed,
      loaded: { ...loaded },
    }),
  };
}

// MARK: Engine supervisor, VM shutdown, & stale engine recovery

/**
 * Holds the session's one engine. Starts and restarts take turns, and an engine is `current` only once
 * `start` says it is ready: until then, and after it exits, there is none. `start` is given `isCancelled`
 * and must leave no process behind when it throws.
 */
export function createEngineSupervisor({ start, stop }) {
  const lane = createSerialLane();
  let current = null;
  let isStarting = false;
  let hasRun = false;
  let isClosing = false;
  let lastExit = null;

  async function boot() {
    if (isClosing) throw new Error('session is stopping');
    isStarting = true;
    try {
      const engine = await start({ isCancelled: () => isClosing });
      current = engine;
      hasRun = true;
      return engine;
    } finally {
      isStarting = false;
    }
  }

  return {
    get current() { return current; },
    get lastExit() { return lastExit; },
    /** Whether an engine was ready once: VMs may be running even with no engine now. */
    get hasRun() { return hasRun; },
    state: () => {
      if (current) return 'running';
      if (isStarting) return 'starting';
      return hasRun ? 'dead' : 'stopped';
    },
    start: () => lane.run(boot),
    restart: ({ prepare = async () => {} } = {}) => lane.run(async () => {
      if (isClosing) throw new Error('session is stopping');
      await prepare();
      const old = current;
      if (old) {
        await stop(old);
        if (current === old) current = null;
      }
      return boot();
    }),
    /** Records that `engine` ended by itself. Answers whether it was the current one. */
    noteExit(engine, exit) {
      if (current !== engine) return false;
      current = null;
      lastExit = exit;
      return true;
    },
    /** Lets no engine start any more, waits for a start or restart under way, and hands over what runs. */
    close: async () => {
      isClosing = true;
      await lane.idle();
      const engine = current;
      current = null;
      return engine;
    },
  };
}

/** The name of the error a failed `ravine --json` command printed, or ''. */
export function cliErrorCode(res) {
  for (const line of `${res?.stdout ?? ''}\n${res?.stderr ?? ''}`.split('\n')) {
    if (!line.startsWith('{')) continue;
    try {
      const code = JSON.parse(line).error;
      if (typeof code === 'string') return code;
    } catch {}
  }
  return '';
}

function cliFailure(res) {
  return cliErrorCode(res) || (res?.stderr || res?.stdout || res?.error || `exit ${res?.status ?? 'unknown'}`).trim();
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/**
 * Stops every computer of this Mac that runs, or may, and waits until the engine says each is `stopped`:
 * `computers stop` answers when the stop starts, and a computer has 30 s to shut down.
 *
 * `runCli(args, timeoutMs)` runs `ravine` on the data folder and answers `{ ok, stdout, stderr }`.
 * Answers `{ ok, stopped, failed }`, where `failed` holds `{ name, reason }` for each computer that may
 * still run, and `ok` is false when there is one or when the computers could not be listed.
 */
export async function stopComputersAndConfirm({
  runCli,
  log = () => {},
  warn = () => {},
  isEngineAlive = () => true,
  timeoutMs = VM_STOP_TIMEOUT_MS,
  pollMs = VM_STOP_POLL_MS,
}) {
  const list = async () => {
    const res = await runCli(['--json', 'computers', 'list'], 5000);
    if (!res.ok) return { ok: false, reason: cliFailure(res) };
    const rows = [];
    for (const line of res.stdout.split(/\r?\n/)) {
      try {
        const row = JSON.parse(line);
        if (row && (!row.host || row.host === 'local')) rows.push(row);
      } catch {}
    }
    return { ok: true, rows };
  };
  const stateOf = (row) => String(row.state ?? '').toLowerCase();

  let listed = await list();
  if (!listed.ok) {
    warn(`could not list the dev computers (${listed.reason}): VMs may still be running under ravine-helper`);
    return { ok: false, listed: false, stopped: [], failed: [] };
  }

  // These states have no helper, so no VM.
  const waiting = new Map(listed.rows
    .filter((row) => !['stopped', 'setting_up', 'dropping'].includes(stateOf(row)))
    .map((row) => [row.id, { id: row.id, name: row.name ?? String(row.id), asked: false, state: stateOf(row), reason: '' }]));
  const stopped = [];
  const failed = [];
  if (waiting.size === 0) return { ok: true, listed: true, stopped, failed };

  log(`stopping ${waiting.size} running dev computer(s), up to ${Math.round(timeoutMs / 1000)}s...`);
  const giveUp = (vm, reason) => {
    waiting.delete(vm.id);
    failed.push({ name: vm.name, reason });
    warn(`computer ${vm.name} was not stopped: ${reason}`);
  };

  const deadline = Date.now() + timeoutMs;
  for (;;) {
    for (const vm of listed.ok ? [...waiting.values()] : []) {
      const row = listed.rows.find((r) => r.id === vm.id);
      if (row) vm.state = stateOf(row);
      if (!row || vm.state === 'stopped') {
        waiting.delete(vm.id);
        stopped.push(vm.name);
        log(`stopped computer ${vm.name}`);
      } else if (vm.state === 'stopping') {
        vm.asked = true;
      } else if (vm.asked && row.op == null) {
        giveUp(vm, `the engine shows it ${vm.state} again after the stop`);
      } else if (!vm.asked) {
        const res = await runCli(['--json', 'computers', 'stop', String(vm.id)], 15_000);
        vm.asked = res.ok;
        vm.reason = res.ok ? '' : cliFailure(res);
      }
    }
    if (waiting.size === 0) break;
    const isAlive = isEngineAlive();
    if (!isAlive || Date.now() >= deadline) {
      const why = isAlive ? `after ${Math.round(timeoutMs / 1000)}s` : 'when ravine-engine exited';
      for (const vm of [...waiting.values()]) {
        giveUp(vm, `still ${vm.state} ${why}${vm.reason ? ` (last refusal: ${vm.reason})` : ''}`);
      }
      break;
    }
    await sleep(pollMs);
    listed = await list();
  }
  return { ok: failed.length === 0, listed: true, stopped, failed };
}

/** The pids of the processes of `program` that work on `dataDir`, or null when `ps` does not answer. */
export function findDataDirProcesses(program, dataDir, psOutput = null) {
  let text = psOutput;
  if (text === null) {
    const res = spawnSync('ps', ['-axww', '-o', 'pid=,command='], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
    if (res.status !== 0) return null;
    text = res.stdout;
  }
  const dirs = [...new Set([path.resolve(dataDir), realpathNearest(dataDir)])];
  const executable = new RegExp(`^(?:/.*/)?${program} `);
  const pids = [];
  for (const line of text.split('\n')) {
    const m = line.match(/^\s*(\d+)\s+(.*)$/);
    if (!m) continue;
    const command = `${m[2]} `;
    // A shell or an editor may name the program and the folder too: only the program's own process counts.
    if (!executable.test(command.split(' -')[0].concat(' '))) continue;
    if (dirs.some((dir) => command.includes(` --data ${dir} `) || command.includes(` ${dir}/`))) pids.push(Number(m[1]));
  }
  return pids;
}

function socketAnswers(sockPath, timeoutMs = 500) {
  return new Promise((resolve) => {
    const socket = net.createConnection(sockPath);
    const finish = (answers) => {
      clearTimeout(timer);
      socket.destroy();
      resolve(answers);
    };
    const timer = setTimeout(() => finish(true), timeoutMs);
    socket.on('connect', () => finish(true));
    socket.on('error', () => finish(false));
  });
}

/**
 * Stops the engine that a killed session left on a dev data folder, and waits until it let go of it. An
 * engine whose computers run refuses a plain stop, so it is then told to leave them to their helpers,
 * where the next engine takes them over.
 */
export async function stopStaleEngine({
  runCli,
  dataDir,
  timeoutMs = 5000,
  pollMs = 100,
  findEngines = () => findDataDirProcesses('ravine-engine', dataDir),
}) {
  const deadline = Date.now() + timeoutMs;
  let forced = false;
  let res = await runCli(['--json', 'engine', 'stop'], timeoutMs);
  if (!res.ok && ['computer_running', 'operation_under_way'].includes(cliErrorCode(res))) {
    forced = true;
    res = await runCli(['--json', 'engine', 'stop', '--force'], timeoutMs);
  }
  if (!res.ok) return { ok: false, forced, error: `it did not take the stop: ${cliFailure(res)}` };
  for (;;) {
    // The socket closes before the process ends and lets go of the folder's lock.
    const isListening = await socketAnswers(path.join(dataDir, 'run', 'engine.sock'));
    if (!isListening && !findEngines()?.length) return { ok: true, forced };
    if (Date.now() >= deadline) return { ok: false, forced, error: `it still holds the folder after ${timeoutMs}ms` };
    await sleep(pollMs);
  }
}

// MARK: Diagnostic Bundle Writer

export function createDiagnosticBundle({
  runDir,
  session = null,
  status = null,
  dump = null,
  lint = null,
  traceFile = null,
  eventsFile = null,
  appLog = null,
  engineLog = null,
}) {
  if (!runDir || !fs.existsSync(runDir) || isSymlink(runDir)) {
    return { ok: false, error: `run directory missing or invalid: ${runDir}` };
  }
  const existing = fs.readdirSync(runDir)
    .map((n) => n.match(/^bundle-(\d+)$/))
    .filter(Boolean)
    .map((m) => Number.parseInt(m[1], 10));
  const nextIndex = existing.length > 0 ? Math.max(...existing) + 1 : 1;
  const bundleDir = path.join(runDir, `bundle-${nextIndex}`);
  ensurePrivateDir(bundleDir);

  const effTraceFile = traceFile ?? session?.trace_file ?? path.join(runDir, 'trace.jsonl');
  const effEventsFile = eventsFile ?? session?.events_file ?? path.join(runDir, 'trace.events.jsonl');
  const effAppLog = appLog ?? session?.app_log ?? path.join(runDir, 'app.log');
  const effEngineLog = engineLog ?? session?.engine_log ?? path.join(runDir, 'engine.log');

  const files = {};
  const warnings = [];

  const statusPath = path.join(bundleDir, 'status.json');
  writeJsonAtomic(statusPath, status ?? { session });
  files.status = statusPath;

  let resolvedDump = dump;
  if (!resolvedDump && effTraceFile) {
    let tracePresent = false;
    try { fs.lstatSync(effTraceFile); tracePresent = true; } catch {}
    if (tracePresent) {
      const traceRead = readJsonlSafe(effTraceFile, { noFollow: true });
      if (!traceRead.ok) {
        warnings.push(`trace_file: ${traceRead.error}`);
      } else if (traceRead.records.length > 0) {
        resolvedDump = { ok: true, source: 'trace.jsonl', dump: traceRead.records[traceRead.records.length - 1] };
      }
    }
  }
  const dumpPath = path.join(bundleDir, 'dump.json');
  writeJsonAtomic(dumpPath, resolvedDump ?? null);
  files.dump = dumpPath;

  const lintPath = path.join(bundleDir, 'lint.json');
  writeJsonAtomic(lintPath, lint ?? null);
  files.lint = lintPath;

  const rotated = readRotatedTraceEvents(effEventsFile, { noFollow: true });
  if (!rotated.ok) warnings.push(`events_file: ${rotated.error}`);
  const traceTail = rotated.events.slice(-200);
  const traceTailPath = path.join(bundleDir, 'trace-tail.jsonl');
  fs.writeFileSync(traceTailPath, traceTail.map((e) => JSON.stringify(e)).join('\n') + (traceTail.length ? '\n' : ''), { mode: 0o600 });
  files.trace_tail = traceTailPath;

  const appTail = tailRunLog(effAppLog, runDir, 200);
  if (!appTail.ok) warnings.push(`app_log: ${appTail.error}`);
  const appTailPath = path.join(bundleDir, 'app-tail.log');
  fs.writeFileSync(appTailPath, appTail.lines.join('\n') + (appTail.lines.length ? '\n' : ''), { mode: 0o600 });
  files.app_tail = appTailPath;

  const engineTail = tailRunLog(effEngineLog, runDir, 200);
  if (!engineTail.ok) warnings.push(`engine_log: ${engineTail.error}`);
  const engineTailPath = path.join(bundleDir, 'engine-tail.log');
  fs.writeFileSync(engineTailPath, engineTail.lines.join('\n') + (engineTail.lines.length ? '\n' : ''), { mode: 0o600 });
  files.engine_tail = engineTailPath;

  const buildLastSrc = path.join(runDir, 'build-last.json');
  let buildLast = null;
  if (fs.existsSync(buildLastSrc)) {
    try {
      buildLast = JSON.parse(fs.readFileSync(buildLastSrc, 'utf8'));
      const buildLastDst = path.join(bundleDir, 'build-last.json');
      writeJsonAtomic(buildLastDst, buildLast);
      files.build_last = buildLastDst;
    } catch {}
  }

  const crashFiles = [];
  for (const name of fs.readdirSync(runDir).sort()) {
    if (/^crash-\d+\.json$/.test(name)) {
      const src = path.join(runDir, name);
      const dst = path.join(bundleDir, name);
      try {
        backfillCrashIps(src);
        fs.copyFileSync(src, dst);
        fs.chmodSync(dst, 0o600);
        crashFiles.push(dst);
      } catch {}
    }
  }
  files.crashes = crashFiles;

  const failureEvents = rotated.events.filter(isFailureEvent);
  const summaryLines = [
    `# Ravine Dev Diagnostic Bundle #${nextIndex}`,
    '',
    `- **Session ID:** \`${session?.id ?? 'unknown'}\``,
    `- **Kind:** \`${session?.kind ?? 'unknown'}\` | **Phase:** \`${session?.phase ?? 'unknown'}\``,
    `- **Engine:** \`${session?.engine?.kind ?? 'none'}\` (pid \`${session?.engine?.pid ?? 'none'}\`)`,
    `- **App PID:** \`${session?.app?.pid ?? 'none'}\` (\`${session?.app?.bundle_id ?? ''}\`)`,
    `- **Data dir:** \`${session?.data_dir ?? ''}\` (live_data=${Boolean(session?.live_data)})`,
    `- **Generation:** \`${status?.gen ?? 'n/a'}\` (frame_ready=\`${status?.frame_ready_gen ?? 'n/a'}\`)`,
    `- **Last build:** ${buildLast ? `${buildLast.kind} ${buildLast.ok ? 'ok' : 'FAILED'} (${buildLast.ms}ms)` : 'none'}`,
    `- **Crashes recorded:** ${crashFiles.length}`,
    `- **Trace events (total / failures):** ${rotated.events.length} / ${failureEvents.length}`,
    ...(warnings.length ? ['', '## Warnings', ...warnings.map((w) => `- ${w}`)] : []),
    '',
    '## Files',
    `- \`status.json\``,
    `- \`dump.json\``,
    `- \`lint.json\``,
    `- \`trace-tail.jsonl\` (${rotated.ok ? `${traceTail.length} events` : rotated.error})`,
    `- \`app-tail.log\` (${appTail.error ?? `${appTail.lines.length} lines`})`,
    `- \`engine-tail.log\` (${engineTail.error ?? `${engineTail.lines.length} lines`})`,
    ...(files.build_last ? ['- `build-last.json`'] : []),
    ...crashFiles.map((c) => `- \`${path.basename(c)}\``),
    '',
  ];
  const summaryText = summaryLines.join('\n');
  const summaryPath = path.join(bundleDir, 'summary.md');
  fs.writeFileSync(summaryPath, summaryText, { mode: 0o600 });
  files.summary = summaryPath;

  return {
    ok: true,
    bundle_dir: bundleDir,
    index: nextIndex,
    files,
    ...(warnings.length ? { warnings } : {}),
    summary: {
      crashes: crashFiles.length,
      trace_events: rotated.events.length,
      trace_failures: failureEvents.length,
      app_log_lines: appTail.lines.length,
      engine_log_lines: engineTail.lines.length,
      last_build_ok: buildLast?.ok ?? null,
    },
  };
}
