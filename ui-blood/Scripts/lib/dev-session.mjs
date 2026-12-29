// Shared zero-dependency Node 26 ESM library for Ravine Blood UI DevX control plane:
//   - Hardened atomic `session.json` I/O (0700 dirs, 0600 O_NOFOLLOW + fstat checks)
//   - Deterministic source digesting & Blood/Metal diagnostic parser with path remapping
//   - Rotated & partial-line-safe trace tailing/filtering (`trace.events.jsonl` + `trace.jsonl`)
//   - macOS `.ips` crash matcher & `crash-<n>.json` writer
//   - `ctl.sock` JSON-line server/client (64 KiB cap, session-ID verified liveness)
//   - Hot-reload control plane (`hot.sock` + `ctl.sock` coordination, `frame_ready`, `dump` +
//     SIGUSR1 wedged-loop detection, `query` for lint/a11y/metrics, source-hash `reload`)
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

export function computeWatchedSourceDigest(uiBloodDir) {
  const blood = computeBloodSourceDigest(uiBloodDir);
  const materials = computeMaterialsDigest(uiBloodDir);
  const hash = crypto.createHash('sha256');
  hash.update(`blood:${blood.digest}\nmaterials:${materials.digest}\n`);
  return {
    digest: hash.digest('hex'),
    bloodDigest: blood.digest,
    materialsDigest: materials.digest,
    fileCount: blood.fileCount + (materials.present ? 1 : 0),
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

export function readJsonlSafe(filePath) {
  if (!filePath) return { records: [], droppedPartial: 0 };
  let raw;
  try {
    raw = fs.readFileSync(filePath, 'utf8');
  } catch (err) {
    if (err?.code === 'ENOENT') return { records: [], droppedPartial: 0 };
    throw err;
  }
  if (!raw) return { records: [], droppedPartial: 0 };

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
  return { records, droppedPartial };
}

export function readRotatedTraceEvents(eventsFile) {
  if (!eventsFile) return { events: [], droppedPartial: 0, filesRead: [] };
  const rotated = `${eventsFile}.1`;
  const filesRead = [];
  const events = [];
  let droppedPartial = 0;

  for (const p of [rotated, eventsFile]) {
    if (!fs.existsSync(p)) continue;
    const { records, droppedPartial: dp } = readJsonlSafe(p);
    filesRead.push(p);
    for (const r of records) events.push(r);
    droppedPartial += dp;
  }
  return { events, droppedPartial, filesRead };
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
  if (ev.ok === false || ev.failed === true) return true;
  const level = String(ev.level ?? '').toLowerCase();
  if (level === 'error' || level === 'fatal') return true;
  if (ev.error != null && ev.error !== '' && ev.error !== false) return true;
  if (ev.err != null && ev.err !== '' && ev.err !== false) return true;
  const outcome = String(ev.outcome ?? '').toLowerCase();
  if (outcome === 'refused' || outcome === 'failed' || outcome === 'error' || outcome === 'timeout') return true;
  const cat = String(ev.cat ?? ev.category ?? '').toLowerCase();
  if (cat === 'invariants' || cat === 'failure' || cat === 'error') return true;
  const name = String(ev.event ?? ev.type ?? ev.kind ?? '');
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
  const all = text.split(/\r?\n/);
  if (all.length > 0 && all[all.length - 1] === '') all.pop();
  const lines = Number.isInteger(limit) && limit >= 0 && all.length > limit
    ? (limit === 0 ? [] : all.slice(-limit))
    : all;
  return { exists: true, totalLines: all.length, lines };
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
  const appTail = tailTextLines(appLogPath, 40).lines;
  const traceTail = readRotatedTraceEvents(eventsFile).events.slice(-50);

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

  const server = net.createServer((socket) => {
    socket.on('error', () => {});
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
    close: async () => {
      await new Promise((resolve) => server.close(() => resolve()));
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

export async function discoverWorktreeSessions(repoRoot, { excludeCheckout = repoRoot, timeoutMs = 500 } = {}) {
  const res = spawnSync('git', ['-C', repoRoot, 'worktree', 'list', '--porcelain'], { encoding: 'utf8' });
  if (res.status !== 0) return [];
  const excluded = realpathNearest(excludeCheckout);
  const worktrees = [];
  for (const line of res.stdout.split(/\r?\n/)) {
    if (line.startsWith('worktree ')) {
      const wt = line.slice('worktree '.length).trim();
      if (wt && realpathNearest(wt) !== excluded) worktrees.push(wt);
    }
  }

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

function defaultCaptureSample(pid, outPath, timeoutMs = 2500) {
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

/**
 * Coordinates the dedicated `hot.sock` channel (for the app alone), the separate `ctl.sock`
 * channel (for agents / `dev-ctl`), request-ID matched `dump` & `query` (`lint`/`a11y`/`metrics`),
 * SIGUSR1 wedged-loop detection (`loop: "blocked"` vs `"wedged"`), and source-hash-verified
 * `reload` awaiting `[ravine-hot] frame_ready gen=N`.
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
    buildAndReload,
    onRestart = async () => ({ ok: false, error: 'restart not implemented' }),
    onGetStatus = () => ({}),
    onSwapConfirmed = () => {},
    onSwapFailed = () => {},
    onFrameReady = () => {},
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
  let ctlHandle = null;
  let queuedHotLines = [];

  let activeGen = 1;
  let frameReadyGen = 0;
  let loadedDigest = null;
  let lastReloadAtMs = null;
  let sampleCounter = 0;

  let inFlightReload = null; // { promise }
  const dumpWaiters = new Map(); // reqId -> { resolve, timer }
  const queryWaiters = new Map(); // reqId -> { resolve, timer }
  const frameWaiters = []; // { minGen, resolve, timer }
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

  function setLoadedState({ gen, digest, frameReady = false }) {
    if (Number.isInteger(gen) && gen > 0) activeGen = gen;
    if (digest) loadedDigest = digest;
    if (frameReady && Number.isInteger(gen)) {
      frameReadyGen = Math.max(frameReadyGen, gen);
      lastReloadAtMs = Date.now();
    }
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

  function notifyAppClosed({ code, signal, crashFile = null, generation = activeGen }) {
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
    pendingSwapMeta = null;
    pendingMaterialsMeta = null;
  }

  function handleAppStderrLine(line) {
    if (!line || !line.startsWith('[ravine-hot] ')) return false;

    const frameMatch = line.match(/^\[ravine-hot\] frame_ready\b.*\bgen=(\d+)\b/);
    if (frameMatch) {
      const g = Number.parseInt(frameMatch[1], 10);
      frameReadyGen = Math.max(frameReadyGen, g);
      activeGen = Math.max(activeGen, g);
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
      onMaterialsConfirmed({ elapsedMs, line });
      return true;
    }

    if (line.startsWith('[ravine-hot] materials_failed')) {
      pendingMaterialsMeta = null;
      onMaterialsFailed({ detail: line.slice('[ravine-hot] '.length), line });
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

  function markSwapSent(gen) {
    pendingSwapMeta = { gen, sentAt: performance.now() };
  }

  function markMaterialsSent(gen) {
    pendingMaterialsMeta = { gen, sentAt: performance.now() };
  }

  async function requestDump({ timeoutMs = 3000 } = {}) {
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
      const sampleRes = await captureSample(appNow.pid, outPath, Math.min(2000, sampleBudget));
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

  async function runSingleBuildPass({ force = false, timeoutMs = 60_000 } = {}) {
    const startDigest = getSourceDigest();
    const res = await buildAndReload({
      force,
      targetDigest: startDigest,
      timeoutMs,
      waitForFrameReady,
      markSwapSent,
      markMaterialsSent,
      sendHot,
      sendHotOrQueue,
    });
    if (res && res.ok) {
      loadedDigest = res.digest ?? startDigest;
      if (Number.isInteger(res.gen)) activeGen = Math.max(activeGen, res.gen);
    }
    return { ...res, builtDigest: res?.digest ?? startDigest };
  }

  async function requestReload({ force = false, timeoutMs = 60_000 } = {}) {
    const deadline = Date.now() + Math.max(500, timeoutMs);
    const app = getAppState();
    const initialDigest = getSourceDigest();

    if (!force && !inFlightReload && app?.alive && loadedDigest && initialDigest === loadedDigest && frameReadyGen >= activeGen) {
      return { ok: true, already: true, gen: activeGen, digest: loadedDigest };
    }

    let forcedThisCycle = force;
    let lastResult = null;
    for (let pass = 0; pass < 8; pass += 1) {
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        return { ok: false, timeout: true, code: 'timeout', error: 'reload timed out waiting for source convergence' };
      }

      if (inFlightReload) {
        lastResult = await inFlightReload.promise;
      } else {
        const currentDigest = getSourceDigest();
        const curApp = getAppState();
        if (!forcedThisCycle && curApp?.alive && loadedDigest && currentDigest === loadedDigest && frameReadyGen >= activeGen) {
          return lastResult
            ? { ...lastResult, ok: true, digest: loadedDigest }
            : { ok: true, already: true, gen: activeGen, digest: loadedDigest };
        }
        const passForce = forcedThisCycle;
        forcedThisCycle = false;
        const p = runSingleBuildPass({ force: passForce, timeoutMs: remaining });
        inFlightReload = { promise: p };
        try {
          lastResult = await p;
        } finally {
          if (inFlightReload?.promise === p) inFlightReload = null;
        }
      }

      if (!lastResult || !lastResult.ok) {
        const postDigest = getSourceDigest();
        if (lastResult?.builtDigest && postDigest && postDigest !== lastResult.builtDigest) {
          continue;
        }
        return lastResult ?? { ok: false, error: 'reload_failed' };
      }

      // Check if an edit landed during the build!
      const postDigest = getSourceDigest();
      if (postDigest === loadedDigest && postDigest === lastResult.builtDigest) {
        return { ...lastResult, ok: true, already: false, digest: loadedDigest };
      }
      // Sources changed while build was in flight -> loop and wait for build 2!
    }

    return { ok: false, error: 'reload_exceeded_convergence_passes' };
  }

  async function handleCtlCommand(req) {
    const args = req.args && typeof req.args === 'object' ? req.args : {};
    const timeoutMs = Number.isInteger(req.timeout_ms) && req.timeout_ms > 0 ? req.timeout_ms : 3000;

    switch (req.cmd) {
      case 'status': {
        const curDigest = getSourceDigest();
        return {
          ok: true,
          gen: activeGen,
          frame_ready_gen: frameReadyGen,
          loaded_digest: loadedDigest,
          current_digest: curDigest,
          dirty: Boolean(loadedDigest && curDigest !== loadedDigest),
          last_reload_at: lastReloadAtMs ? new Date(lastReloadAtMs).toISOString() : null,
          last_reload_at_ms: lastReloadAtMs,
          hot_connected: Boolean(hotClient && !hotClient.destroyed),
          build_in_flight: Boolean(inFlightReload),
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
        return onRestart({ target: args.target, timeoutMs, waitForFrameReady });
      case 'bundle': {
        const statusData = await handleCtlCommand({ cmd: 'status', args: {}, timeout_ms: 1500 });
        const dumpData = await requestDump({ timeoutMs: Math.min(2500, timeoutMs) });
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
      if (hotClient && !hotClient.destroyed) hotClient.destroy();
      hotClient = socket;
      socket.on('error', () => {});
      socket.on('close', () => {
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
    if (hotClient && !hotClient.destroyed) hotClient.destroy();
    hotClient = null;
    if (hotServer) {
      await new Promise((resolve) => hotServer.close(() => resolve()));
      hotServer = null;
    }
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
    sendHotOrQueue,
    handleAppStderrLine,
    notifyAppClosed,
    setLoadedState,
    markSwapSent,
    markMaterialsSent,
    waitForFrameReady,
    requestDump,
    requestQuery,
    requestReload,
    getState: () => ({
      activeGen,
      frameReadyGen,
      loadedDigest,
      lastReloadAtMs,
      hotConnected: Boolean(hotClient && !hotClient.destroyed),
      buildInFlight: Boolean(inFlightReload),
    }),
    clearQueuedHotLines: () => { queuedHotLines = []; },
    resetForAppLaunch: () => {
      queuedHotLines = [];
      pendingSwapMeta = null;
      pendingMaterialsMeta = null;
      frameReadyGen = 0;
    },
  };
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

  const statusPath = path.join(bundleDir, 'status.json');
  writeJsonAtomic(statusPath, status ?? { session });
  files.status = statusPath;

  let resolvedDump = dump;
  if (!resolvedDump && effTraceFile && fs.existsSync(effTraceFile)) {
    const { records } = readJsonlSafe(effTraceFile);
    resolvedDump = records.length > 0 ? { ok: true, source: 'trace.jsonl', dump: records[records.length - 1] } : null;
  }
  const dumpPath = path.join(bundleDir, 'dump.json');
  writeJsonAtomic(dumpPath, resolvedDump ?? null);
  files.dump = dumpPath;

  const lintPath = path.join(bundleDir, 'lint.json');
  writeJsonAtomic(lintPath, lint ?? null);
  files.lint = lintPath;

  const rotated = readRotatedTraceEvents(effEventsFile);
  const traceTail = rotated.events.slice(-200);
  const traceTailPath = path.join(bundleDir, 'trace-tail.jsonl');
  fs.writeFileSync(traceTailPath, traceTail.map((e) => JSON.stringify(e)).join('\n') + (traceTail.length ? '\n' : ''), { mode: 0o600 });
  files.trace_tail = traceTailPath;

  const appTail = tailTextLines(effAppLog, 200);
  const appTailPath = path.join(bundleDir, 'app-tail.log');
  fs.writeFileSync(appTailPath, appTail.lines.join('\n') + (appTail.lines.length ? '\n' : ''), { mode: 0o600 });
  files.app_tail = appTailPath;

  const engineTail = tailTextLines(effEngineLog, 200);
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
    '',
    '## Files',
    `- \`status.json\``,
    `- \`dump.json\``,
    `- \`lint.json\``,
    `- \`trace-tail.jsonl\` (${traceTail.length} events)`,
    `- \`app-tail.log\` (${appTail.lines.length} lines)`,
    `- \`engine-tail.log\` (${engineTail.lines.length} lines)`,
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
