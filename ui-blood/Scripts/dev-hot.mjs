#!/usr/bin/env node
// Ravine Blood UI — Dev-Only Native Hot-Reload Orchestrator (Node.js 26 + FSEvents).
//
// Builds a resident `--dev --export-rt` host (`ui-blood/dist/RavineBloodDev.app`) ONCE, compiles
// `ravine.hot_run` (`@export("ravine_mac_hot_run")`) into incremental `--dev --emit dylib`
// generations under `.blood-dev/gen/`, keeps `BLOOD_DAEMON=1` warm with persistent
// `XDG_CACHE_HOME=.blood-dev/xdg-cache` (so Blood package provenance receipts stay valid without
// setting `BLOOD_PKG_CACHE`), and streams newline-delimited commands over a Unix domain socket:
//   - `src/*.blood` (non-test) -> incremental dylib build -> `reload <path>\n`
//   - `mac/materials.metal`    -> `xcrun metal` + `metallib` -> `materials <path>\n`
//   - `mac/*.{m,h}` / `lib/*`  -> `checkpoint\n` -> host rebuild -> relaunch restoring `last_state.bui1`

import { spawn, spawnSync, execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

// A terminal that closes fails every later read and write with EIO or EPIPE. Unheard, that error ends
// the process in the middle of `shutdown()` and leaves the lock, the run folder and the daemon behind.
for (const stream of [process.stdin, process.stdout, process.stderr]) stream.on('error', () => {});

/** Writes `text` for whoever still reads it: a terminal that closed is no reason to stop. */
function say(stream, text) {
  try { stream.write(text); } catch {}
}

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const UI_BLOOD = path.resolve(SCRIPT_DIR, '..');
const REPO = path.resolve(UI_BLOOD, '..');
const APP_DIR = path.join(REPO, 'app');
const ENGINE_DIR = path.join(REPO, 'engine');
const ZIG_OUT = path.join(APP_DIR, '.zig-out');

const DEV_ROOT = path.join(UI_BLOOD, '.blood-dev');
const SESSION_LOCK = path.join(DEV_ROOT, 'session.lock');
const XDG_CACHE_DIR = path.join(DEV_ROOT, 'xdg-cache');
const HOST_PKG_STAMP = path.join(DEV_ROOT, 'pkg-fetch-host.stamp');
const DYLIB_PKG_STAMP = path.join(DEV_ROOT, 'pkg-fetch-dylib.stamp');
const DB_DIR = path.join(DEV_ROOT, 'db');
const HOST_DB_DIR = path.join(DEV_ROOT, 'host-db');
const STD_STORE_DIR = path.join(DEV_ROOT, 'std-store');
const STD_STAMP_FILE = path.join(DEV_ROOT, 'std-store.pin');
const HOST_PKG_DIR = path.join(DEV_ROOT, 'host');
const DYLIB_PKG_DIR = path.join(DEV_ROOT, 'dylib');
const HOST_BIN = path.join(DEV_ROOT, 'RavineHost');
const HOST_FP_FILE = path.join(DEV_ROOT, 'host.fingerprint');
const GEN_DIR = path.join(DEV_ROOT, 'gen');
const MAT_DIR = path.join(GEN_DIR, 'mat');
const STATE_FILE = path.join(DEV_ROOT, 'last_state.bui1');
const DEV_BUNDLE = path.join(UI_BLOOD, 'dist', 'RavineBloodDev.app');
const DEV_APP_EXE = path.join(DEV_BUNDLE, 'Contents', 'MacOS', 'Ravine');

const SOCKET_PATH_MAX = 103;
const DEBOUNCE_MS = 40;
const CRASH_COOLDOWN_MS = 1500;
const STATE_CRASH_WINDOW_MS = 2000;
const BARE_FORK_MIRROR_KEY = 'eaaefa0061e05090a4a10290019013a1621ffbc69f98b12605c83dfe35514186.git';

// Exact allowlist from blood-fork `compiler/drive/daemon/wire.blood:DAEMON_ALLOWED_BLOOD_ENV`.
const DAEMON_ALLOWED_BLOOD_ENV = new Set([
  'BLOOD_AR',
  'BLOOD_BACKTRACE',
  'BLOOD_CACHE_DIR',
  'BLOOD_CC',
  'BLOOD_COLOR',
  'BLOOD_DAEMON',
  'BLOOD_DAEMON_IDLE_MS',
  'BLOOD_DAEMON_MAX_MB',
  'BLOOD_DB',
  'BLOOD_DEV_BACKEND',
  'BLOOD_JOBS',
  'BLOOD_LD',
  'BLOOD_OBJ_CACHE',
  'BLOOD_PKG_OFFICIAL_REPO',
  'BLOOD_QUERY_CACHE_MB',
  'BLOOD_STD_STORE',
  'BLOOD_SYSROOT',
  'BLOOD_TARGET',
  'BLOOD_THREADS',
  'BLOOD_WASM_LD',
  'BLOOD_WORKERS',
]);

// Variables that cause `daemon_env_digest` / `daemon_eligible` to bypass `BLOOD_DAEMON=1`.
const DAEMON_DENIED_VARS = new Set([
  'LD_AUDIT',
  'LD_LIBRARY_PATH',
  'LD_ORIGIN_PATH',
  'LD_PRELOAD',
  'CI',
  'GITHUB_ACTIONS',
  'BLOOD_DAEMON_IDLE_MS',
  'BLOOD_DB',
  'BLOOD_PKG_CACHE',
  'BLOOD_PKG_ALLOW_LOCAL',
]);

const REQUIRED_FONTS = [
  'ibm-plex-sans-400-normal.woff2',
  'ibm-plex-mono-400-normal.woff2',
  'ibm-plex-mono-500-normal.woff2',
  'ibm-plex-mono-400-italic.woff2',
  'OFL.txt',
];

const ANSI = process.stdout.isTTY
  ? { reset: '\x1b[0m', dim: '\x1b[2m', green: '\x1b[32m', yellow: '\x1b[33m', red: '\x1b[31m', cyan: '\x1b[36m', bold: '\x1b[1m' }
  : { reset: '', dim: '', green: '', yellow: '', red: '', cyan: '', bold: '' };

function log(tag, msg, color = ANSI.cyan) {
  const ts = new Date().toTimeString().slice(0, 8);
  say(process.stdout, `${ANSI.dim}${ts}${ANSI.reset} ${color}[${tag}]${ANSI.reset} ${msg}\n`);
}

function logErr(tag, msg) {
  const ts = new Date().toTimeString().slice(0, 8);
  say(process.stderr, `${ANSI.dim}${ts}${ANSI.reset} ${ANSI.red}[${tag}]${ANSI.reset} ${msg}\n`);
}

class FatalError extends Error {
  constructor(message, code = 1) {
    super(message);
    this.exitCode = code;
  }
}

function fail(msg, code = 1) {
  throw new FatalError(msg, code);
}

function usage() {
  say(process.stdout, `Usage: ui-blood/Scripts/dev-hot.sh [options]

Options:
  --engine mock|local|none   Engine to start alongside the dev app (default: none)
  --seed                     Seed sample computers into --engine mock (default for mock)
  --empty                    Start --engine mock empty without sample computers
  --data <dir>               Isolated RAVINE_DATA directory (socket path <= 103 bytes)
  --live-data                Use owner's RAVINE_DATA (incompatible with --engine mock)
  --trace <mode>             RAVINE_TRACE mode (default: debug; e.g. full, off, input,focus)
  --keep-logs                Keep the per-session /private/tmp/ravine-dev-hot-* log dir on clean exit
  --no-daemon                Disable BLOOD_DAEMON=1 for incremental dylib builds
  --clean                    Remove ui-blood/.blood-dev and RavineBloodDev.app before starting
  -h, --help                 Show this help

Interactive hotkeys (when attached to a TTY):
  r       Force UI dylib rebuild & hot reload (or relaunch after crash)
  R       Checkpoint state, rebuild --export-rt host, and relaunch
  s       Send SIGUSR1 to dump app state JSON
  q       Clean shutdown (also Ctrl-C)
`);
}

function parseArgs(argv) {
  const opts = {
    engine: 'none',
    seed: false,
    empty: false,
    shouldSeed: false,
    dataDir: '',
    liveData: false,
    trace: 'debug',
    keepLogs: false,
    noDaemon: false,
    clean: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const needVal = () => {
      if (i + 1 >= argv.length || !argv[i + 1]) fail(`${arg} requires a value`, 2);
      return argv[++i];
    };
    switch (arg) {
      case '--engine':
        opts.engine = needVal();
        if (!['mock', 'local', 'none'].includes(opts.engine)) {
          fail(`--engine must be mock, local, or none (got ${opts.engine})`, 2);
        }
        break;
      case '--seed':
        opts.seed = true;
        break;
      case '--empty':
        opts.empty = true;
        break;
      case '--data':
        opts.dataDir = needVal();
        break;
      case '--live-data':
        opts.liveData = true;
        break;
      case '--trace':
        opts.trace = needVal();
        break;
      case '--keep-logs':
        opts.keepLogs = true;
        break;
      case '--no-daemon':
        opts.noDaemon = true;
        break;
      case '--clean':
        opts.clean = true;
        break;
      case '-h':
      case '--help':
        usage();
        process.exit(0);
      default:
        usage();
        fail(`unknown argument: ${arg}`, 2);
    }
  }
  if (opts.liveData && opts.dataDir) {
    fail('--live-data and --data cannot be combined', 2);
  }
  if (opts.engine === 'mock' && opts.liveData) {
    fail('--engine mock never runs on --live-data', 2);
  }
  if (opts.seed && opts.empty) {
    fail('--seed and --empty cannot be combined', 2);
  }
  if ((opts.seed || opts.empty) && opts.engine !== 'mock') {
    fail('--seed and --empty only apply with --engine mock', 2);
  }
  opts.shouldSeed = opts.engine === 'mock' && !opts.empty;
  return opts;
}

// MARK: Filesystem, lock, & process helpers

function copyFast(src, dst) {
  fs.mkdirSync(path.dirname(dst), { recursive: true });
  try {
    fs.copyFileSync(src, dst, fs.constants.COPYFILE_FICLONE);
  } catch {
    fs.copyFileSync(src, dst);
  }
}

function isExecutable(p) {
  try {
    const st = fs.statSync(p);
    if (!st.isFile()) return false;
    fs.accessSync(p, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function isSymlink(p) {
  try {
    return fs.lstatSync(p).isSymbolicLink();
  } catch {
    return false;
  }
}

function pidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

const LOCK_GUARD = `${SESSION_LOCK}.reclaim`;
/** A lock file whose owner writes its PID late, or a guard held for a few file calls, is never older than this. */
const LOCK_SETTLE_MS = 5000;

/** Gives `file` the second name `name`, and says whether it was free. */
function linkIfFree(file, name) {
  try {
    fs.linkSync(file, name);
    return true;
  } catch (err) {
    if (err.code === 'EEXIST') return false;
    throw err;
  }
}

/** Who holds the lock file `name`: a PID, alone or as `pid` in JSON. `null` when there is no such file. */
function readLockOwner(name) {
  try {
    const text = fs.readFileSync(name, 'utf8').trim();
    const st = fs.statSync(name);
    let pid = Number(text);
    if (text.startsWith('{')) {
      try { pid = Number(JSON.parse(text).pid); } catch {}
    }
    return { pid, isEmpty: text === '', isAlive: pidAlive(pid), ageMs: Date.now() - st.mtimeMs, ino: st.ino };
  } catch (err) {
    if (err.code === 'ENOENT') return null;
    throw err;
  }
}

/**
 * Removes the guard when its launcher died under it, and says whether the name may be free now. It is
 * moved aside first, and put back when it is a newer one than was read: another launcher may have
 * retired the old one meanwhile.
 */
function retireStaleGuard() {
  const seen = readLockOwner(LOCK_GUARD);
  if (!seen) return true;
  if (seen.isAlive && seen.ageMs < LOCK_SETTLE_MS) return false;
  const aside = `${LOCK_GUARD}.${process.pid}.${crypto.randomUUID()}`;
  try {
    fs.renameSync(LOCK_GUARD, aside);
  } catch (err) {
    if (err.code === 'ENOENT') return true;
    throw err;
  }
  const isSeen = fs.statSync(aside).ino === seen.ino;
  if (!isSeen) linkIfFree(aside, LOCK_GUARD);
  fs.rmSync(aside, { force: true });
  return isSeen;
}

function failLockHeld(owner) {
  if (owner?.isEmpty) fail(`another dev-hot session is publishing its PID in ${SESSION_LOCK}`);
  const who = owner ? `pid ${owner.pid}, ` : '';
  fail(`another dev-hot session is already running in ${UI_BLOOD} (${who}lock ${SESSION_LOCK})`);
}

function acquireSessionLock() {
  fs.mkdirSync(DEV_ROOT, { recursive: true });
  const candidate = `${SESSION_LOCK}.${process.pid}.${crypto.randomUUID()}`;
  // Older launchers write the PID after creating the file.
  const isHeld = (owner) => owner.isAlive || (owner.isEmpty && owner.ageMs < LOCK_SETTLE_MS);
  try {
    // Publish the PID and the lock in one operation. Readers never see a partial write.
    fs.writeFileSync(candidate, `${process.pid}\n`, { flag: 'wx', mode: 0o600 });
    // A pass that neither takes the lock nor names its owner found a file that went meanwhile.
    for (let pass = 0; pass < 8; pass += 1) {
      if (linkIfFree(candidate, SESSION_LOCK)) {
        retireStaleGuard();
        return;
      }
      const owner = readLockOwner(SESSION_LOCK);
      if (!owner) continue;
      if (isHeld(owner)) failLockHeld(owner);

      // Only one contender may replace a dead owner's lock. The owner is read again under the guard,
      // so a second contender cannot replace the lock the first one has just published.
      if (!linkIfFree(candidate, LOCK_GUARD)) {
        if (!retireStaleGuard()) failLockHeld(readLockOwner(LOCK_GUARD));
        continue;
      }
      try {
        const dead = readLockOwner(SESSION_LOCK);
        if (!dead) continue;
        if (isHeld(dead)) failLockHeld(dead);
        fs.renameSync(candidate, SESSION_LOCK);
        return;
      } finally {
        if (readLockOwner(LOCK_GUARD)?.pid === process.pid) fs.rmSync(LOCK_GUARD, { force: true });
      }
    }
    failLockHeld(readLockOwner(SESSION_LOCK));
  } finally {
    fs.rmSync(candidate, { force: true });
  }
}

function releaseSessionLock() {
  try {
    if (!fs.existsSync(SESSION_LOCK)) return;
    const ownerPid = Number.parseInt(fs.readFileSync(SESSION_LOCK, 'utf8').trim(), 10);
    if (ownerPid === process.pid) fs.unlinkSync(SESSION_LOCK);
  } catch {}
}

function which(cmd) {
  const res = spawnSync('/usr/bin/which', [cmd], { encoding: 'utf8' });
  if (res.status === 0 && res.stdout.trim()) return res.stdout.trim();
  return '';
}

function gitCommonParent() {
  const res = spawnSync('git', ['-C', REPO, 'rev-parse', '--path-format=absolute', '--git-common-dir'], { encoding: 'utf8' });
  if (res.status === 0 && res.stdout.trim()) {
    return path.dirname(res.stdout.trim());
  }
  return '';
}

function realpathNearest(p) {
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
  try { base = fs.realpathSync(cur); } catch {}
  return tail.length ? path.join(base, ...tail) : base;
}

function isWithinOwnerData(targetPath) {
  // APFS exposes the same home directory through the Data volume and /Users.
  const comparable = (p) => realpathNearest(p).toLowerCase().replace(/^\/system\/volumes\/data(?=\/)/, '');
  const resolvedTarget = comparable(targetPath);
  const owners = [
    path.join(os.homedir(), 'Library', 'Application Support', 'Ravine'),
    ...(process.env.RAVINE_DATA ? [process.env.RAVINE_DATA] : []),
  ].map(comparable);
  return owners.some((owner) => resolvedTarget === owner || resolvedTarget.startsWith(`${owner}${path.sep}`));
}

function checkDataDirSafety(dataDir) {
  if (isWithinOwnerData(dataDir)) {
    fail(`--data ${dataDir} is inside owner data: pass --live-data instead`, 2);
  }
  for (const sub of [path.join(dataDir, 'run'), path.join(dataDir, 'run', 'engine.sock')]) {
    if (isSymlink(sub)) {
      const target = fs.readlinkSync(sub);
      fail(`--data ${dataDir} holds a symbolic link at ${path.relative(dataDir, sub)} -> ${target}: give a clean folder`, 2);
    }
    if (fs.existsSync(sub) && isWithinOwnerData(sub)) {
      fail(`--data ${dataDir}/${path.relative(dataDir, sub)} resolves inside owner data`, 2);
    }
  }
}

function checkSocketLength(dataDir) {
  const sock = path.join(dataDir, 'run', 'engine.sock');
  const bytes = Buffer.byteLength(sock, 'utf8');
  if (bytes > SOCKET_PATH_MAX) {
    fail(`engine socket ${sock} is ${bytes} bytes (> ${SOCKET_PATH_MAX}): pass a shorter --data`, 2);
  }
}

function runSyncOrFail(cmd, args, opts = {}) {
  const res = spawnSync(cmd, args, { stdio: 'inherit', ...opts });
  if (res.error) fail(`${cmd} failed to spawn: ${res.error.message}`);
  if (res.status !== 0) {
    if (res.stderr) say(process.stderr, res.stderr);
    fail(`${cmd} ${args.join(' ')} exited with status ${res.status}`);
  }
  return res;
}

const activeBuildChildren = new Set();

function runAsync(cmd, args, opts = {}) {
  return new Promise((resolve) => {
    const start = performance.now();
    const child = spawn(cmd, args, { stdio: ['ignore', 'pipe', 'pipe'], ...opts });
    activeBuildChildren.add(child);
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d.toString('utf8'); });
    child.stderr.on('data', (d) => { stderr += d.toString('utf8'); });
    child.on('error', (err) => {
      activeBuildChildren.delete(child);
      resolve({ code: -1, stdout, stderr: `${stderr}\n${err.message}`, ms: Math.round(performance.now() - start) });
    });
    child.on('close', (code) => {
      activeBuildChildren.delete(child);
      resolve({ code: code ?? 1, stdout, stderr, ms: Math.round(performance.now() - start) });
    });
  });
}

async function stopActiveBuildChildren() {
  const children = [...activeBuildChildren].filter((c) => c.pid && c.exitCode === null && c.signalCode === null);
  if (children.length === 0) return;
  await Promise.all(children.map((child) => new Promise((resolve) => {
    let done = false;
    let timer = null;
    const finish = () => {
      if (done) return;
      done = true;
      if (timer) clearTimeout(timer);
      resolve();
    };
    child.once('exit', finish);
    child.once('error', finish);
    try { child.kill('SIGTERM'); } catch { finish(); return; }
    if (!done) {
      timer = setTimeout(() => {
        if (child.exitCode === null && child.signalCode === null) {
          try { child.kill('SIGKILL'); } catch {}
        }
        setTimeout(finish, 300).unref();
      }, 1500);
    }
  })));
}

// MARK: PIN, Blood toolchain, std-store, persistent XDG_CACHE_HOME, and manifest parsing

function readPin() {
  const pinPath = path.join(UI_BLOOD, 'PIN');
  const text = fs.readFileSync(pinPath, 'utf8');
  const map = {};
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('#')) continue;
    const eq = trimmed.indexOf('=');
    if (eq > 0) map[trimmed.slice(0, eq)] = trimmed.slice(eq + 1);
  }
  for (const key of ['BLOOD_TOOLCHAIN_VERSION', 'BLOOD_FORK_REPO', 'BLOOD_FORK_TAG', 'BLOOD_FORK_COMMIT']) {
    if (!map[key]) fail(`ui-blood/PIN missing ${key}`);
  }
  return {
    version: map.BLOOD_TOOLCHAIN_VERSION,
    repo: map.BLOOD_FORK_REPO,
    tag: map.BLOOD_FORK_TAG,
    commit: map.BLOOD_FORK_COMMIT,
  };
}

function resolveBlood(pinnedVersion) {
  const candidates = [];
  if (process.env.BLOOD) {
    candidates.push(isExecutable(process.env.BLOOD) ? process.env.BLOOD : which(process.env.BLOOD));
  }
  const cacheRoot = process.env.RUNNER_TOOL_CACHE || path.join(os.homedir(), '.cache', 'ravine-tools');
  candidates.push(path.join(cacheRoot, `blood-${pinnedVersion}`, 'blood'));
  const onPath = which('blood');
  if (onPath) candidates.push(onPath);
  const mainRoot = gitCommonParent();
  if (mainRoot) candidates.push(path.join(mainRoot, '.worktrees', 'toolchain', `blood-${pinnedVersion}`, 'blood'));
  candidates.push(path.join(path.dirname(REPO), 'toolchain', `blood-${pinnedVersion}`, 'blood'));

  for (const bin of candidates) {
    if (!bin || !isExecutable(bin)) continue;
    const ver = spawnSync(bin, ['--version'], { encoding: 'utf8' });
    const out = `${ver.stdout || ''}${ver.stderr || ''}`.trim();
    if (out.startsWith(`blood ${pinnedVersion} `)) return bin;
  }
  fail(`no Blood ${pinnedVersion} compiler found: put blood on PATH or set BLOOD`);
}

function resolveForkCheckout(pin) {
  const installer = path.join(REPO, 'tools', 'ci', 'install-blood.sh');
  const result = spawnSync(installer, ['--fork-only', '--print-fork'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] });
  const dir = result.stdout?.trim();
  if (result.status !== 0 || !dir) fail(`could not resolve pinned Blood fork ${pin.tag} (${pin.commit})`);
  return dir;
}

function resolveZig() {
  const candidates = [
    process.env.ZIG || '',
    which('zig'),
    path.join(os.homedir(), '.zvm', 'bin', 'zig'),
  ].filter(Boolean);
  for (const bin of candidates) {
    if (isExecutable(bin)) return bin;
  }
  return 'zig';
}

function stageClientLibIfNeeded() {
  const stagedLib = path.join(UI_BLOOD, 'lib', 'libravine_client.a');
  const stagedHdr = path.join(UI_BLOOD, 'lib', 'ravine_client.h');
  const builtLib = path.join(ZIG_OUT, 'lib', 'libravine_client.a');

  let needStage = !fs.existsSync(stagedLib) || !fs.existsSync(stagedHdr);
  if (!needStage && fs.existsSync(builtLib)) {
    const builtMtime = fs.statSync(builtLib).mtimeMs;
    const stagedMtime = fs.statSync(stagedLib).mtimeMs;
    if (builtMtime > stagedMtime) needStage = true;
  }
  if (needStage) {
    log('stage', 'staging ui-blood/lib/libravine_client.a via build-blood-app.sh --stage-only...');
    const stageEnv = { ...process.env, ZIG: resolveZig() };
    runSyncOrFail(path.join(SCRIPT_DIR, 'build-blood-app.sh'), ['--stage-only'], { cwd: REPO, env: stageEnv });
  }
}

// Build a clean environment guaranteed to pass `blood`'s `daemon_env_digest` + `daemon_eligible`
// checks while keeping persistent `XDG_CACHE_HOME` (allowlisted by `DAEMON_HASHED_HOST_ENV`) and
// absolute `BLOOD_STD_STORE` (allowlisted by `DAEMON_ALLOWED_BLOOD_ENV`).
function makeDaemonEnv(stdStorePath, useDaemon, allowLocalFileUrls = false) {
  const env = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (v === undefined) continue;
    if (k.startsWith('DYLD_')) continue;
    if (DAEMON_DENIED_VARS.has(k)) continue;
    if (k.startsWith('BLOOD_') && !DAEMON_ALLOWED_BLOOD_ENV.has(k)) continue;
    // Strip relative BLOOD_OBJ_CACHE / BLOOD_PKG_OFFICIAL_REPO paths that trigger daemon bypass.
    if (k === 'BLOOD_OBJ_CACHE') {
      const trimmed = v.trim();
      if (trimmed && !['0', 'off', 'none'].includes(trimmed) && !trimmed.startsWith('/')) continue;
    }
    if (k === 'BLOOD_PKG_OFFICIAL_REPO') {
      if (v && !v.includes('://') && !v.startsWith('/')) continue;
    }
    env[k] = v;
  }
  env.XDG_CACHE_HOME = path.resolve(XDG_CACHE_DIR);
  delete env.BLOOD_PKG_CACHE;
  if (allowLocalFileUrls) {
    env.BLOOD_PKG_ALLOW_LOCAL = '1';
    env.BLOOD_DAEMON = '0';
  } else {
    delete env.BLOOD_PKG_ALLOW_LOCAL;
    env.BLOOD_DAEMON = useDaemon ? '1' : '0';
  }
  if (stdStorePath) {
    env.BLOOD_STD_STORE = path.resolve(stdStorePath);
  } else {
    delete env.BLOOD_STD_STORE;
  }
  return env;
}

async function ensureStdStore(bloodBin, pin, forkSrc) {
  const sysroot = path.join(STD_STORE_DIR, 'sysroot.k2');
  if (fs.existsSync(sysroot) && fs.existsSync(STD_STAMP_FILE)) {
    const stamp = fs.readFileSync(STD_STAMP_FILE, 'utf8').trim();
    if (stamp === pin.commit) {
      return path.resolve(STD_STORE_DIR);
    }
  }
  log('std', `sealing pinned fork std/ (${pin.commit.slice(0, 8)}) into .blood-dev/std-store...`);
  const tmpDir = fs.mkdtempSync(path.join(DEV_ROOT, 'std-build-'));
  try {
    const stdSrc = path.join(tmpDir, 'src');
    const stdDb = path.join(tmpDir, 'db');
    const stdOut = path.join(tmpDir, 'store');
    fs.mkdirSync(stdSrc, { recursive: true });
    const tarball = path.join(tmpDir, 'std.tar');
    const archive = await runAsync('git', ['-C', forkSrc, 'archive', '-o', tarball, pin.commit, 'std', 'package.blood']);
    if (archive.code !== 0) fail(`git archive failed for ${pin.commit} in ${forkSrc}: ${archive.stderr}`);
    const untar = await runAsync('tar', ['-xf', tarball, '-C', stdSrc]);
    if (untar.code !== 0) fail(`tar extract of fork std/ failed: ${untar.stderr}`);
    fs.writeFileSync(path.join(stdSrc, 'workspace.blood'), 'Workspace { members: ["std"] }\n');

    const env = makeDaemonEnv('', false, false);
    env.BLOOD_STD_STORE = '0';
    const build = await runAsync(bloodBin, ['--db', stdDb, 'build', '--std-store', stdOut], { cwd: stdSrc, env });
    if (build.code !== 0) fail(`failed to seal pinned std-store: ${build.stderr || build.stdout || build.code}`);
    if (!fs.existsSync(path.join(stdOut, 'sysroot.k2'))) {
      fail('failed to seal std-store: missing sysroot.k2');
    }
    fs.rmSync(STD_STORE_DIR, { recursive: true, force: true });
    fs.renameSync(stdOut, STD_STORE_DIR);
    fs.writeFileSync(STD_STAMP_FILE, `${pin.commit}\n`);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
  return path.resolve(STD_STORE_DIR);
}

function lockUsesLocalFileUrls(pkgDir) {
  const lockPath = path.join(pkgDir, 'package.lock');
  if (!fs.existsSync(lockPath)) return false;
  return /\burl\s*:\s*"file:\/\//.test(fs.readFileSync(lockPath, 'utf8'));
}

function lockDigest(pkgDir) {
  const lockPath = path.join(pkgDir, 'package.lock');
  if (!fs.existsSync(lockPath)) return '';
  return crypto.createHash('sha256').update(fs.readFileSync(lockPath)).digest('hex');
}

function lockHashesMissing(pkgDir) {
  const pkgsDir = path.join(pkgDir, '.blood', 'pkgs');
  const lockPath = path.join(pkgDir, 'package.lock');
  if (!fs.existsSync(pkgsDir) || !fs.existsSync(lockPath)) return true;
  const lockText = fs.readFileSync(lockPath, 'utf8');
  const re = /\bhash\s*:\s*"blake3:([0-9a-f]{64})"/g;
  let seen = 0;
  let m;
  while ((m = re.exec(lockText)) !== null) {
    seen += 1;
    if (!fs.existsSync(path.join(pkgsDir, m[1]))) return true;
  }
  return seen === 0;
}

// Seed the persistent XDG cache (`$XDG_CACHE_HOME/blood/pkgs/git/<mirror-key>`) from the local
// fork checkout so `blood pkg fetch --offline` writes genuine provenance receipts directly into
// the active `$XDG_CACHE_HOME/blood/pkgs` cache (without setting `BLOOD_PKG_CACHE`).
function ensureXdgForkMirror(pin, forkSrc) {
  fs.mkdirSync(path.join(XDG_CACHE_DIR, 'blood', 'pkgs', 'git'), { recursive: true });
  if (!forkSrc || pin.repo !== 'amontlabs/blood') return false;

  const mirror = path.join(XDG_CACHE_DIR, 'blood', 'pkgs', 'git', BARE_FORK_MIRROR_KEY);
  const hasCommit = fs.existsSync(mirror)
    && spawnSync('git', ['-C', mirror, 'rev-parse', '--verify', '--quiet', `${pin.commit}^{commit}`], { stdio: 'ignore' }).status === 0;
  if (!hasCommit) {
    fs.rmSync(mirror, { recursive: true, force: true });
    runSyncOrFail('git', ['clone', '--bare', '--quiet', '--', forkSrc, mirror]);
    runSyncOrFail('git', ['-C', mirror, 'remote', 'set-url', '--', 'origin', `https://github.com/${pin.repo}.git`]);
  }
  return true;
}

function ensurePackagesFetchedFor(pkgDir, stampFile, bloodBin, pin, forkSrc) {
  const wantStamp = `${pin.commit}:${lockDigest(pkgDir)}:${path.resolve(XDG_CACHE_DIR)}`;
  const gotStamp = fs.existsSync(stampFile) ? fs.readFileSync(stampFile, 'utf8').trim() : '';
  const xdgPkgsDir = path.join(XDG_CACHE_DIR, 'blood', 'pkgs');
  if (gotStamp === wantStamp && !lockHashesMissing(pkgDir) && fs.existsSync(xdgPkgsDir)) {
    return;
  }

  const localUrls = lockUsesLocalFileUrls(pkgDir);
  const env = makeDaemonEnv('', false, localUrls);
  const label = pkgDir === UI_BLOOD
    ? 'ui-blood'
    : pkgDir === DYLIB_PKG_DIR
      ? '.blood-dev/dylib'
      : '.blood-dev/host';
  if (localUrls) {
    log('pkg', `fetching ${label} packages (local file:// lock)...`);
    runSyncOrFail(bloodBin, ['pkg', 'fetch'], { cwd: pkgDir, env });
  } else if (ensureXdgForkMirror(pin, forkSrc)) {
    log('pkg', `fetching ${label} packages & provenance receipts into .blood-dev/xdg-cache...`);
    runSyncOrFail(bloodBin, ['pkg', 'fetch', '--offline'], { cwd: pkgDir, env });
  } else {
    log('pkg', `fetching ${label} packages...`);
    runSyncOrFail(bloodBin, ['pkg', 'fetch'], { cwd: pkgDir, env });
  }
  fs.writeFileSync(stampFile, `${wantStamp}\n`);
}

// Balanced bracket extractor that skips `//` line comments and string literals BEFORE matching
// `keyRegex`, so a commented-out `// deps: [...]` can never match.
function stripLineCommentsPreservingStrings(src) {
  let out = '';
  let inStr = false;
  let escaped = false;
  for (let i = 0; i < src.length; i++) {
    const c = src[i];
    if (inStr) {
      out += c;
      if (escaped) { escaped = false; continue; }
      if (c === '\\') { escaped = true; continue; }
      if (c === '"') inStr = false;
      continue;
    }
    if (c === '/' && src[i + 1] === '/') {
      while (i < src.length && src[i] !== '\n') {
        out += ' ';
        i++;
      }
      if (i < src.length) out += '\n';
      continue;
    }
    if (c === '"') inStr = true;
    out += c;
  }
  return out;
}

function extractBalancedSection(src, keyRegex, openCh, closeCh) {
  const clean = stripLineCommentsPreservingStrings(src);
  const match = keyRegex.exec(clean);
  if (!match) return '';
  let i = match.index + match[0].length;
  while (i < clean.length && clean[i] !== openCh) i++;
  if (i >= clean.length) return '';
  const start = i;
  let depth = 0;
  let inStr = false;
  let escaped = false;
  for (; i < clean.length; i++) {
    const c = clean[i];
    if (inStr) {
      if (escaped) { escaped = false; continue; }
      if (c === '\\') { escaped = true; continue; }
      if (c === '"') inStr = false;
      continue;
    }
    if (c === '"') { inStr = true; continue; }
    if (c === openCh) depth++;
    else if (c === closeCh) {
      depth--;
      if (depth === 0) return src.slice(start, i + 1);
    }
  }
  return '';
}

function parseStringList(block, fieldName) {
  const list = extractBalancedSection(block, new RegExp(`\\b${fieldName}\\s*:`), '[', ']');
  if (!list) return [];
  const clean = stripLineCommentsPreservingStrings(list);
  const items = [];
  const re = /"((?:\\.|[^"\\])*)"/g;
  let m;
  while ((m = re.exec(clean)) !== null) items.push(m[1]);
  return items;
}

function parseUiBloodManifest() {
  const manifestText = fs.readFileSync(path.join(UI_BLOOD, 'package.blood'), 'utf8');
  const clean = stripLineCommentsPreservingStrings(manifestText);
  const tcMatch = clean.match(/^\s*toolchain\s*:\s*"([^"]+)"/m);
  const toolchain = tcMatch ? tcMatch[1] : '0.0.22';
  const depsBlock = extractBalancedSection(manifestText, /\bdeps\s*:/, '[', ']');
  const testDepsBlock = extractBalancedSection(manifestText, /\btest_deps\s*:/, '[', ']');
  const macosBlock = extractBalancedSection(manifestText, /\bmacos\s*:\s*Link\b/, '{', '}');
  if (!depsBlock || !macosBlock) {
    fail('failed to parse deps or ffi.macos from ui-blood/package.blood');
  }
  return {
    toolchain,
    depsBlock,
    testDepsBlock,
    cSources: parseStringList(macosBlock, 'c_sources'),
    includeDirs: parseStringList(macosBlock, 'include_dirs'),
    cFlags: parseStringList(macosBlock, 'c_flags'),
    libDirs: parseStringList(macosBlock, 'lib_dirs'),
    libs: parseStringList(macosBlock, 'libs'),
    frameworks: parseStringList(macosBlock, 'frameworks'),
  };
}

// MARK: Metal shader compilation & Dev bundle assembly

let cachedMetalTools = null;
function resolveMetalTools() {
  if (cachedMetalTools) return cachedMetalTools;
  const findTool = (name) => execFileSync('xcrun', ['--find', name], { encoding: 'utf8' }).trim();
  const sdk = execFileSync('xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { encoding: 'utf8' }).trim();
  cachedMetalTools = { metal: findTool('metal'), metallib: findTool('metallib'), sdk };
  return cachedMetalTools;
}

async function compileMaterialsAsync(outMetallib) {
  const { metal, metallib, sdk } = resolveMetalTools();
  const src = path.join(UI_BLOOD, 'mac', 'materials.metal');
  const air = `${outMetallib}.air`;
  fs.mkdirSync(path.dirname(outMetallib), { recursive: true });
  const t0 = performance.now();
  const r1 = await runAsync(metal, [
    '-isysroot', sdk, '-std=metal3.2', '-mmacosx-version-min=15.0',
    '-fmetal-math-mode=safe', '-Wall', '-Werror', '-c', src, '-o', air,
  ]);
  if (r1.code !== 0) {
    fs.rmSync(air, { force: true });
    return { ok: false, stderr: r1.stderr || r1.stdout, ms: Math.round(performance.now() - t0) };
  }
  const tmpLib = `${outMetallib}.tmp`;
  const r2 = await runAsync(metallib, [air, '-o', tmpLib]);
  fs.rmSync(air, { force: true });
  if (r2.code !== 0) {
    fs.rmSync(tmpLib, { force: true });
    return { ok: false, stderr: r2.stderr || r2.stdout, ms: Math.round(performance.now() - t0) };
  }
  fs.renameSync(tmpLib, outMetallib);
  return { ok: true, stderr: '', ms: Math.round(performance.now() - t0) };
}

const bundleInputs = [
  ...['Info.plist', 'RavineEngine-Info.plist', 'AppIcon.icns'].map((name) => path.join(APP_DIR, 'Resources', name)),
  ...REQUIRED_FONTS.map((name) => path.join(UI_BLOOD, 'resources', 'Fonts', name)),
  path.join(ENGINE_DIR, 'entitlements', 'ravine-helper.plist'),
];

function computeHostFingerprint(manifest) {
  const hash = crypto.createHash('sha256');
  const addFile = (p, hashBody = true) => {
    hash.update(p);
    hash.update('\0');
    if (fs.existsSync(p)) {
      const st = fs.statSync(p);
      hash.update(`${st.size}:${Math.trunc(st.mtimeMs)}`);
      if (hashBody && st.size <= 512 * 1024) hash.update(fs.readFileSync(p));
    }
    hash.update('\n');
  };
  for (const file of bundleInputs) addFile(file);
  addFile(path.join(UI_BLOOD, 'PIN'));
  addFile(path.join(UI_BLOOD, 'package.blood'));
  addFile(path.join(UI_BLOOD, 'package.lock'));
  addFile(path.join(UI_BLOOD, 'lib', 'libravine_client.a'), false);
  addFile(path.join(UI_BLOOD, 'lib', 'ravine_client.h'));
  const macDir = path.join(UI_BLOOD, 'mac');
  for (const name of fs.readdirSync(macDir).sort()) {
    if (name.endsWith('.h') || (name.endsWith('.m') && !name.endsWith('_tests.m'))) {
      addFile(path.join(macDir, name));
    }
  }
  // Include staged engine/helper/CLI/VM asset metadata so reused RavineBloodDev.app stays fresh.
  for (const rel of [
    path.join(ZIG_OUT, 'bin', 'ravine-engine'),
    path.join(ZIG_OUT, 'bin', 'ravine-helper'),
    path.join(ZIG_OUT, 'bin', 'ravine'),
    path.join(APP_DIR, '.vm-out', 'libkrun.dylib'),
    path.join(APP_DIR, '.vm-out', 'gvproxy'),
    path.join(APP_DIR, '.vm-out', 'Image'),
  ]) {
    addFile(rel, false);
  }
  hash.update('hot-host-v2\n');
  hash.update(JSON.stringify(manifest));
  return hash.digest('hex');
}

function generateHostPackage(manifest, bloodBin, pin, forkSrc) {
  const hostMac = path.join(HOST_PKG_DIR, 'mac');
  const hostLib = path.join(HOST_PKG_DIR, 'lib');
  const hostSrc = path.join(HOST_PKG_DIR, 'src');
  // Prune stale `.h`/`.m` files in `.blood-dev/host/mac/` before copying fresh ones.
  fs.rmSync(hostMac, { recursive: true, force: true });
  fs.mkdirSync(hostMac, { recursive: true });
  fs.mkdirSync(hostLib, { recursive: true });
  fs.mkdirSync(hostSrc, { recursive: true });

  // Copy native C/ObjC sources + headers into confined host package dir (Blood rejects `..` in Link paths).
  const sources = [...manifest.cSources];
  if (!sources.includes('mac/hot_host.m')) sources.push('mac/hot_host.m');
  for (const rel of sources) {
    copyFast(path.join(UI_BLOOD, rel), path.join(HOST_PKG_DIR, rel));
  }
  for (const name of fs.readdirSync(path.join(UI_BLOOD, 'mac'))) {
    if (name.endsWith('.h')) {
      copyFast(path.join(UI_BLOOD, 'mac', name), path.join(hostMac, name));
    }
  }
  copyFast(path.join(UI_BLOOD, 'lib', 'libravine_client.a'), path.join(hostLib, 'libravine_client.a'));
  copyFast(path.join(UI_BLOOD, 'lib', 'ravine_client.h'), path.join(hostLib, 'ravine_client.h'));

  const fmtList = (xs) => `[${xs.map((s) => JSON.stringify(s)).join(', ')}]`;
  const testDepsSection = manifest.testDepsBlock ? `\n    test_deps: ${manifest.testDepsBlock}` : '';
  const pkgBlood = `/// Generated dev-only hot-reload host package (do not commit).
Package {
    name: "ravine_hot_host"
    entry: "ravine_hot_host.main"
    toolchain: ${JSON.stringify(manifest.toolchain)}
    caps: [.Fs]
    ffi: Ffi {
        symbols: ["ravine_presenter_*", "ravine_mac_*"]
        macos: Link {
            c_sources: ${fmtList(sources)}
            include_dirs: ${fmtList(manifest.includeDirs.length ? manifest.includeDirs : ['mac'])}
            c_flags: ${fmtList(manifest.cFlags.length ? manifest.cFlags : ['-std=c23', '-fobjc-arc', '-Wall', '-Wextra', '-Werror'])}
            lib_dirs: ${fmtList(manifest.libDirs.length ? manifest.libDirs : ['lib'])}
            libs: ${fmtList(manifest.libs.length ? manifest.libs : ['ravine_client'])}
            frameworks: ${fmtList(manifest.frameworks)}
        }
    }
    deps: ${manifest.depsBlock}${testDepsSection}
}
`;
  const mainBlood = `namespace ravine_hot_host

extern service HotHost {
    fn main_loop() -> i32 = "ravine_mac_hot_host_main"
}

pub fn main() -> u8 {
    provide { HotHost } {
        if HotHost.main_loop() == 0 { 0u8 } else { 1u8 }
    }
}
`;
  fs.writeFileSync(path.join(HOST_PKG_DIR, 'package.blood'), pkgBlood);
  fs.writeFileSync(path.join(hostSrc, 'main.blood'), mainBlood);

  // Sync package.lock and materialize host `.blood/pkgs` + provenance receipts via `blood pkg fetch`.
  const srcLock = path.join(UI_BLOOD, 'package.lock');
  const dstLock = path.join(HOST_PKG_DIR, 'package.lock');
  const lockChanged = !fs.existsSync(dstLock)
    || fs.readFileSync(srcLock, 'utf8') !== fs.readFileSync(dstLock, 'utf8');
  if (lockChanged) copyFast(srcLock, dstLock);

  ensurePackagesFetchedFor(HOST_PKG_DIR, HOST_PKG_STAMP, bloodBin, pin, forkSrc);
}

const HOT_ENTRY_FILENAME = 'zz_hot_entry.blood';
const HOT_ENTRY_SOURCE = `/// Generated dev-only hot-reload dylib entry (do not commit).
/// Lives inside gitignored \`.blood-dev/dylib/\` so \`ui-blood/src/\` holds zero \`@export\`
/// definitions and Blood's FFI \`native_callbacks\` scanner never roots \`HotSys\` into
/// \`blood test\` or production \`RavineBlood.app\` builds.
namespace ravine

@export("ravine_mac_hot_run")
pub fn hot_run() -> i32 {
    provide {
        ui.WindowHost, ravine.presenter.PresenterSys, ravine.presenter.MacSys, ravine.presenter.HotSys
        ravine.presenter.PresenterApi.Hot, ravine.presenter.MacShellApi.Live, ravine.presenter.HotHostApi.Live
        ui.desktop.DesktopSys, ui.desktop.Host.Live, std.sys.Host
    } {
        ravine.hot.run_session()
    }
}
`;

function writeFileIfChanged(filePath, content) {
  const next = Buffer.isBuffer(content) ? content : Buffer.from(content, 'utf8');
  try {
    const prev = fs.readFileSync(filePath);
    if (prev.equals(next)) return false;
  } catch {}
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, next);
  return true;
}

// Incrementally mirror non-test `ui-blood/src/**/*.blood` into `.blood-dev/dylib/src/`, touching
// ONLY files whose bytes changed (and pruning deleted files/dirs) so `BLOOD_DAEMON=1` keeps warm
// shard caches. Tolerates atomic-save `ENOENT` races during rapid editor writes.
function syncDylibSources() {
  const srcRoot = path.join(UI_BLOOD, 'src');
  const dstRoot = path.join(DYLIB_PKG_DIR, 'src');
  fs.mkdirSync(dstRoot, { recursive: true });

  const wantedRel = new Set([HOT_ENTRY_FILENAME]);

  function walkCopy(relDir) {
    const srcDir = relDir ? path.join(srcRoot, relDir) : srcRoot;
    const dstDir = relDir ? path.join(dstRoot, relDir) : dstRoot;
    let entries;
    try {
      entries = fs.readdirSync(srcDir, { withFileTypes: true });
    } catch (err) {
      if (err?.code === 'ENOENT') return;
      throw err;
    }
    for (const ent of entries) {
      if (ent.name.startsWith('.')) continue;
      const rel = relDir ? path.join(relDir, ent.name) : ent.name;
      if (ent.isDirectory()) {
        walkCopy(rel);
        continue;
      }
      if (!ent.isFile()) continue;
      if (!ent.name.endsWith('.blood') || ent.name.endsWith('_tests.blood')) continue;
      if (rel === HOT_ENTRY_FILENAME) continue;
      const srcPath = path.join(srcDir, ent.name);
      let data;
      try {
        data = fs.readFileSync(srcPath);
      } catch (err) {
        if (err?.code === 'ENOENT') continue;
        throw err;
      }
      wantedRel.add(rel);
      writeFileIfChanged(path.join(dstDir, ent.name), data);
    }
  }

  walkCopy('');
  writeFileIfChanged(path.join(dstRoot, HOT_ENTRY_FILENAME), HOT_ENTRY_SOURCE);

  function pruneExtra(relDir) {
    const dstDir = relDir ? path.join(dstRoot, relDir) : dstRoot;
    let entries;
    try {
      entries = fs.readdirSync(dstDir, { withFileTypes: true });
    } catch (err) {
      if (err?.code === 'ENOENT') return false;
      throw err;
    }
    let keptAny = false;
    for (const ent of entries) {
      const rel = relDir ? path.join(relDir, ent.name) : ent.name;
      const full = path.join(dstDir, ent.name);
      if (ent.isDirectory()) {
        if (!pruneExtra(rel)) {
          fs.rmSync(full, { recursive: true, force: true });
        } else {
          keptAny = true;
        }
      } else if (!wantedRel.has(rel)) {
        fs.rmSync(full, { recursive: true, force: true });
      } else {
        keptAny = true;
      }
    }
    return keptAny;
  }

  pruneExtra('');
}

// Prepare/refresh `.blood-dev/dylib/`: manifest (without `c_sources` since `--emit dylib` skips
// native inputs and resolves host FFI dynamically), lockfile, verified `.blood/pkgs`, and
// incremental `src/**/*.blood` mirror + generated `@export("ravine_mac_hot_run")` entry.
function syncDylibPackage(bloodBin, pin, forkSrc) {
  const manifest = parseUiBloodManifest();
  fs.mkdirSync(path.join(DYLIB_PKG_DIR, 'src'), { recursive: true });

  const testDepsSection = manifest.testDepsBlock ? `\n    test_deps: ${manifest.testDepsBlock}` : '';
  const pkgBlood = `/// Generated dev-only hot-reload dylib package (do not commit).
Package {
    name: "ravine"
    entry: "ravine.main"
    toolchain: ${JSON.stringify(manifest.toolchain)}
    caps: [.Fs]
    ffi: Ffi {
        symbols: ["ravine_presenter_*", "ravine_mac_*"]
    }
    deps: ${manifest.depsBlock}${testDepsSection}
}
`;
  writeFileIfChanged(path.join(DYLIB_PKG_DIR, 'package.blood'), pkgBlood);
  writeFileIfChanged(
    path.join(DYLIB_PKG_DIR, 'package.lock'),
    fs.readFileSync(path.join(UI_BLOOD, 'package.lock')),
  );
  ensurePackagesFetchedFor(DYLIB_PKG_DIR, DYLIB_PKG_STAMP, bloodBin, pin, forkSrc);
  syncDylibSources();
}

function adhocSign(target, identifier, entitlements = '') {
  const args = ['--force', '--sign', '-', '--identifier', identifier];
  if (entitlements && fs.existsSync(entitlements)) {
    args.push('--entitlements', entitlements);
  }
  args.push(target);
  const res = spawnSync('codesign', args, { encoding: 'utf8', stdio: ['ignore', 'ignore', 'pipe'] });
  if (res.error) fail(`codesign failed to spawn: ${res.error.message}`);
  if (res.status !== 0) {
    if (res.stderr) say(process.stderr, res.stderr);
    fail(`codesign failed for ${target} (exit ${res.status})`);
  }
}

function assembleDevBundle(metallibPath) {
  const parent = path.dirname(DEV_BUNDLE);
  fs.mkdirSync(parent, { recursive: true });
  const stage = fs.mkdtempSync(path.join(parent, '.ravine-dev-'));
  try {
    const bundle = path.join(stage, path.basename(DEV_BUNDLE));
    signDevBundle(bundle, metallibPath);
    runSyncOrFail('codesign', ['--verify', '--deep', '--strict', bundle]);
    runSyncOrFail('/bin/bash', ['-ec', 'source "$1"; publish_app_bundle "$2" "$3"', 'dev-hot',
      path.join(APP_DIR, 'Scripts', 'signing-common.sh'), bundle, DEV_BUNDLE]);
  } finally {
    fs.rmSync(stage, { recursive: true, force: true });
  }
}

function signDevBundle(bundle, metallibPath) {
  const appExe = path.join(bundle, 'Contents', 'MacOS', 'Ravine');
  const engineBundle = path.join(bundle, 'Contents', 'Helpers', 'RavineEngine.app');
  fs.mkdirSync(path.join(bundle, 'Contents', 'MacOS'), { recursive: true });
  fs.mkdirSync(path.join(bundle, 'Contents', 'Helpers'), { recursive: true });
  fs.mkdirSync(path.join(bundle, 'Contents', 'Resources', 'Fonts'), { recursive: true });

  copyFast(HOST_BIN, appExe);
  fs.chmodSync(appExe, 0o755);

  if (metallibPath && fs.existsSync(metallibPath)) {
    copyFast(metallibPath, path.join(bundle, 'Contents', 'Resources', 'ravine_materials.metallib'));
  }

  // Info.plist & icon
  const plistDst = path.join(bundle, 'Contents', 'Info.plist');
  copyFast(path.join(APP_DIR, 'Resources', 'Info.plist'), plistDst);
  runSyncOrFail('plutil', ['-replace', 'CFBundleIdentifier', '-string', 'com.amontlabs.ravine.blood.dev', plistDst]);
  runSyncOrFail('plutil', ['-replace', 'CFBundleName', '-string', 'RavineBloodDev', plistDst]);
  runSyncOrFail('plutil', ['-replace', 'CFBundleDisplayName', '-string', 'RavineBloodDev', plistDst]);
  runSyncOrFail('plutil', ['-replace', 'RavineConfiguration', '-string', 'dev-hot', plistDst]);

  const iconSrc = path.join(APP_DIR, 'Resources', 'AppIcon.icns');
  if (fs.existsSync(iconSrc)) {
    copyFast(iconSrc, path.join(bundle, 'Contents', 'Resources', 'AppIcon.icns'));
  }

  for (const fontFile of REQUIRED_FONTS) {
    const src = path.join(UI_BLOOD, 'resources', 'Fonts', fontFile);
    copyFast(src, path.join(bundle, 'Contents', 'Resources', 'Fonts', fontFile));
  }

  // Optional engine/helper/CLI binaries (APFS CoW)
  const zigBin = path.join(ZIG_OUT, 'bin');
  const helperBin = path.join(zigBin, 'ravine-helper');
  const engineBin = path.join(zigBin, 'ravine-engine');
  const cliBin = path.join(zigBin, 'ravine');

  if (isExecutable(cliBin)) {
    const dst = path.join(bundle, 'Contents', 'Helpers', 'ravine');
    copyFast(cliBin, dst);
    fs.chmodSync(dst, 0o755);
    adhocSign(dst, 'com.amontlabs.ravine.cli');
  }
  if (isExecutable(engineBin)) {
    fs.mkdirSync(path.join(engineBundle, 'Contents', 'MacOS'), { recursive: true });
    const dst = path.join(engineBundle, 'Contents', 'MacOS', 'ravine-engine');
    copyFast(engineBin, dst);
    fs.chmodSync(dst, 0o755);
    copyFast(path.join(APP_DIR, 'Resources', 'RavineEngine-Info.plist'), path.join(engineBundle, 'Contents', 'Info.plist'));
    adhocSign(engineBundle, 'com.amontlabs.ravine.engine');
  }
  if (isExecutable(helperBin)) {
    const dst = path.join(bundle, 'Contents', 'MacOS', 'ravine-helper');
    copyFast(helperBin, dst);
    fs.chmodSync(dst, 0o755);
    adhocSign(dst, 'com.amontlabs.ravine.helper', path.join(ENGINE_DIR, 'entitlements', 'ravine-helper.plist'));
  }

  // Optional VM runtime assets (APFS CoW)
  const vmOut = path.join(APP_DIR, '.vm-out');
  const libkrun = path.join(vmOut, 'libkrun.dylib');
  const gvproxy = path.join(vmOut, 'gvproxy');
  const kernel = path.join(vmOut, 'Image');
  if (fs.existsSync(libkrun)) {
    const dst = path.join(bundle, 'Contents', 'Frameworks', 'libkrun.dylib');
    copyFast(libkrun, dst);
    fs.chmodSync(dst, 0o755);
    runSyncOrFail('install_name_tool', ['-id', '@executable_path/../Frameworks/libkrun.dylib', dst]);
    adhocSign(dst, 'com.amontlabs.ravine.libkrun');
  }
  if (isExecutable(gvproxy)) {
    const dst = path.join(bundle, 'Contents', 'MacOS', 'gvproxy');
    copyFast(gvproxy, dst);
    fs.chmodSync(dst, 0o755);
    adhocSign(dst, 'com.amontlabs.ravine.gvproxy');
  }
  if (fs.existsSync(kernel)) {
    copyFast(kernel, path.join(bundle, 'Contents', 'Resources', 'Image'));
  }

  adhocSign(bundle, 'com.amontlabs.ravine.blood.dev');
}

async function buildHostIfNeeded(bloodBin, pin, forkSrc, stdStorePath, metallibPath, force = false, allowLocalFileUrls = false) {
  const manifest = parseUiBloodManifest();
  const fp = computeHostFingerprint(manifest);
  const cachedFp = fs.existsSync(HOST_FP_FILE) ? fs.readFileSync(HOST_FP_FILE, 'utf8').trim() : '';

  if (!force && fp === cachedFp && isExecutable(DEV_APP_EXE) && isExecutable(HOST_BIN)) {
    const installed = path.join(DEV_BUNDLE, 'Contents', 'Resources', 'ravine_materials.metallib');
    if (!fs.existsSync(installed) || !fs.readFileSync(installed).equals(fs.readFileSync(metallibPath))) {
      assembleDevBundle(metallibPath);
    }
    log('host', 'reusing up-to-date RavineBloodDev.app');
    return true;
  }

  log('host', 'building --dev --export-rt host (RavineBloodDev.app)...');
  generateHostPackage(manifest, bloodBin, pin, forkSrc);
  const env = makeDaemonEnv(stdStorePath, false, allowLocalFileUrls);
  const res = await runAsync(bloodBin, [
    '--db', HOST_DB_DIR, 'build', 'ravine_hot_host.main', '--dev', '--export-rt', '-o', HOST_BIN,
  ], { cwd: HOST_PKG_DIR, env });

  if (res.code !== 0) {
    logErr('host', `host build failed (${res.ms} ms):`);
    if (res.stdout) say(process.stderr, res.stdout);
    if (res.stderr) say(process.stderr, res.stderr);
    return false;
  }

  assembleDevBundle(metallibPath);
  fs.writeFileSync(HOST_FP_FILE, `${fp}\n`);
  log('host', `ready in ${res.ms} ms (${DEV_BUNDLE})`, ANSI.green);
  return true;
}

// MARK: Optional engine child (--engine mock|local)

function findEngineProgram(name) {
  for (const dir of [path.join(ZIG_OUT, 'bin'), path.join(ENGINE_DIR, 'zig-out', 'bin')]) {
    const p = path.join(dir, name);
    if (isExecutable(p)) return p;
  }
  return '';
}

function buildMockEngine() {
  log('engine', 'building ravine-e2e-engine...');
  const zig = resolveZig();
  runSyncOrFail(zig, ['build', 'e2e-engine', '--prefix', '../app/.zig-out'], { cwd: ENGINE_DIR });
}

function ensureRavineCli() {
  let cli = findEngineProgram('ravine');
  if (cli) return cli;
  log('seed', 'building ravine CLI (zig build server-bins)...');
  const zig = resolveZig();
  runSyncOrFail(zig, ['build', 'server-bins', '--prefix', '../app/.zig-out'], { cwd: ENGINE_DIR });
  cli = findEngineProgram('ravine');
  if (!cli) fail('ravine CLI not found after zig build server-bins');
  return cli;
}

function runRavineCli(cliBin, dataDir, args, stdinText = null) {
  const env = { ...process.env };
  delete env.RAVINE_DATA;
  const fullArgs = ['--data', dataDir, ...args];
  const res = spawnSync(cliBin, fullArgs, {
    encoding: 'utf8',
    input: stdinText ?? undefined,
    stdio: [stdinText !== null ? 'pipe' : 'ignore', 'pipe', 'pipe'],
    env,
    timeout: 15_000,
  });
  if (res.error) fail(`ravine ${args.join(' ')} failed to spawn: ${res.error.message}`);
  if (res.status !== 0) {
    fail(`ravine ${args.join(' ')} failed (exit ${res.status}): ${(res.stderr || res.stdout || '').trim()}`);
  }
  return res.stdout || '';
}

async function seedMockEngine(engineObj, dataDir) {
  const cli = ensureRavineCli();

  // Skip seeding if --data already contains computers (e.g. reused --data directory).
  const existingOut = runRavineCli(cli, dataDir, ['--json', 'computers', 'list']).trim();
  if (existingOut.length > 0) {
    log('seed', 'data directory already contains computers; skipping mock seed');
    return;
  }

  log('seed', 'seeding realistic sample fleet into ravine-e2e-engine...');
  const cliStep = (args, stdinText = null) => runRavineCli(cli, dataDir, args, stdinText);

  // 1. Two active computers: `api` (limited) and `web` (open).
  cliStep(['computers', 'setup', 'api', 'limited']);
  cliStep(['computers', 'start', 'api']);
  cliStep(['network', 'allow-host', 'api', 'api.anthropic.com']);
  cliStep(['network', 'read-host', 'api', 'api.anthropic.com']);
  cliStep(['network', 'allow-host', 'api', 'api.github.com']);
  cliStep(['network', 'allow-host', 'api', 'pypi.org']);
  cliStep(['network', 'ask-unlisted', 'api', 'on']);
  cliStep(['network', 'grant-service', 'api', '11434', '--name', 'ollama']);
  cliStep(['ports', 'open', 'api', '3000', 'forward']);
  cliStep(['checkpoints', 'create', 'api', '--label', 'initial']);

  cliStep(['computers', 'setup', 'web', 'open']);
  cliStep(['computers', 'start', 'web']);
  cliStep(['network', 'allow-host', 'web', 'registry.npmjs.org']);
  cliStep(['checkpoints', 'create', 'web', '--label', 'scaffold']);

  // Resolve exact numeric computer IDs from live engine projection.
  const listed = cliStep(['--json', 'computers', 'list'])
    .trim()
    .split(/\r?\n/)
    .filter(Boolean)
    .map((line) => JSON.parse(line));
  const idOf = (name) => {
    const row = listed.find((c) => c.name === name);
    if (!row || !row.id) fail(`seeded computer '${name}' not found in computers list`);
    return row.id;
  };
  const apiId = idOf('api');
  const webId = idOf('web');

  // 2. Sample secrets (clearly synthetic placeholder values) + attach to `api`.
  cliStep(['secrets', 'add', 'ANTHROPIC_API_KEY', '--host', 'api.anthropic.com', '--value-stdin'], 'mock-dev-anthropic-placeholder\n');
  cliStep(['secrets', 'add', 'GITHUB_TOKEN', '--host', 'api.github.com', '--value-stdin'], 'mock-dev-github-placeholder\n');
  const secrets = cliStep(['--json', 'secrets', 'list'])
    .trim()
    .split(/\r?\n/)
    .filter(Boolean)
    .map((line) => JSON.parse(line));
  const anthropicSec = secrets.find((s) => s.name === 'ANTHROPIC_API_KEY');
  if (anthropicSec && anthropicSec.id) {
    cliStep(['secrets', 'attach', String(anthropicSec.id), 'api', 'ANTHROPIC_API_KEY']);
  }

  // 3. Inject realistic outside facts (model_call, tool_call, file_change, host_reached, gap)
  //    and inside reports via ravine-e2e-engine stdin protocol.
  await engineObj.sendCmd(`record ${apiId} fact model_call {"model":"claude-opus-4-6","status":200,"ms":1420,"bytes_out":18240,"bytes_in":6420,"tokens_in":3120,"tokens_out":840,"conversation":"c1","request":1}`);
  await engineObj.sendCmd(`record ${apiId} fact tool_call {"tool":"bash","command":"pytest -q tests/test_auth.py","ms":640,"conversation":"c1","request":1}`);
  await engineObj.sendCmd(`record ${apiId} fact file_change {"op":"write","path":"/home/ravine/src/app/auth/oauth.py","bytes":3210}`);
  await engineObj.sendCmd(`record ${apiId} fact host_reached {"host":"api.anthropic.com","bytes_out":18240,"bytes_in":6420}`);
  await engineObj.sendCmd(`record ${apiId} fact host_reached {"host":"api.github.com","bytes_out":1240,"bytes_in":9820}`);
  await engineObj.sendCmd(`record ${apiId} fact host_reached {"host":"telemetry.example.com","denied":true}`);
  await engineObj.sendCmd(`record ${apiId} report agent_note {"text":"Updated OAuth token verification and added unit tests"}`);

  // Second checkpoint on `api` (creates a rich receipt span) + stopped forked history computer `api-fork`.
  cliStep(['checkpoints', 'create', 'api', '--label', 'auth-tests']);
  cliStep(['checkpoints', 'fork', 'api', '1', 'api-fork']);

  // Post-checkpoint activity on `api` (shows in Record, Diff "since checkpoint", Network, Traffic).
  await engineObj.sendCmd(`record ${apiId} fact file_change {"op":"write","path":"/home/ravine/src/app/server/routes.py","bytes":4820}`);
  await engineObj.sendCmd(`record ${apiId} fact model_call {"model":"claude-opus-4-6","status":200,"ms":1180,"bytes_out":14100,"bytes_in":5120,"tokens_in":2480,"tokens_out":690,"conversation":"c1","request":2}`);
  await engineObj.sendCmd(`record ${apiId} fact tool_call {"tool":"read","path":"/home/ravine/src/app/server/routes.py","ms":38,"conversation":"c1","request":2}`);
  await engineObj.sendCmd(`record ${apiId} fact gap {"missing":2}`);

  // Waiting permission ask + pending sign-in link on `api`.
  await engineObj.sendCmd(`held ${apiId} api.openai.com 443 POST /v1/responses`);
  await engineObj.sendCmd(`link ${apiId} https://github.com/login/device?user_code=DEV-4242`);

  // Activity on `web`.
  await engineObj.sendCmd(`record ${webId} fact model_call {"model":"claude-sonnet-4-6","status":200,"ms":890,"bytes_out":9600,"bytes_in":3400,"tokens_in":1820,"tokens_out":510,"conversation":"w1","request":1}`);
  await engineObj.sendCmd(`record ${webId} fact file_change {"op":"write","path":"/home/ravine/web/src/App.tsx","bytes":2140}`);
  await engineObj.sendCmd(`record ${webId} fact host_reached {"host":"registry.npmjs.org","bytes_out":640,"bytes_in":412000}`);
  await engineObj.sendCmd(`record ${webId} report agent_note {"text":"Built responsive overview layout"}`);

  log('seed', 'seeded mock engine: api (running + waiting ask/link), web (running), api-fork (stopped fork), 2 secrets', ANSI.green);
}

async function stopEngine(engine) {
  if (!engine) return;
  const { child, isMock, logStream } = engine;
  child.stdin?.end();
  // Mock helpers can survive their leader. Never signal the group of a local engine.
  const signal = (sig) => {
    if (!child.pid || (!isMock && (child.exitCode !== null || child.signalCode !== null))) return false;
    try {
      process.kill(isMock ? -child.pid : child.pid, sig);
      return true;
    } catch (err) {
      if (err.code !== 'ESRCH') logErr('engine', err.message);
      return false;
    }
  };
  if (signal('SIGTERM')) {
    const deadline = Date.now() + 2000;
    while (signal(0) && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 40));
    if (signal(0)) signal('SIGKILL');
  }
  await new Promise((resolve) => logStream.end(resolve));
}

async function startEngine(kind, dataDir, liveData, runDir, state, shouldSeed, shutdown) {
  if (kind === 'none') return null;

  let exe = '';
  let readyMarker = '';
  if (kind === 'mock') {
    exe = findEngineProgram('ravine-e2e-engine');
    if (!exe) {
      buildMockEngine();
      exe = findEngineProgram('ravine-e2e-engine');
    }
    if (!exe) fail('ravine-e2e-engine not found after build');
    readyMarker = 'ravine-e2e-engine: ready ';
  } else {
    exe = findEngineProgram('ravine-engine');
    if (!exe) fail('ravine-engine not found: run app/Scripts/build-engine-lib.sh safe first');
    readyMarker = 'ravine-engine: running, data at ';
  }

  const args = ['--data', dataDir];
  if (kind === 'local' && !liveData) args.push('--keychain-in-memory');

  const logPath = path.join(runDir, 'engine.log');
  const logStream = fs.createWriteStream(logPath, { flags: 'w' });
  const env = { ...process.env };
  delete env.RAVINE_DATA;

  const isMock = kind === 'mock';
  if (isMock) args.push('--exit-on-eof');
  const child = spawn(exe, args, { detached: isMock, stdio: [isMock ? 'pipe' : 'ignore', 'pipe', 'pipe'], env });
  let spawnErr = null;
  child.on('error', (err) => { spawnErr = err; });
  if (child.stdin) child.stdin.on('error', () => {});

  // Line-buffered reply reader for ravine-e2e-engine stdout (`ok` / `err <reason>`).
  const replyQueue = [];
  const replyWaiters = [];
  let stdoutLineBuf = '';
  const pushReply = (line) => {
    if (replyWaiters.length > 0) {
      const waiter = replyWaiters.shift();
      waiter.resolve(line);
    } else {
      replyQueue.push(line);
    }
  };
  child.once('exit', (code, signal) => {
    if (!state.shuttingDown && ready) {
      state.hadAbnormalExit = true;
      logErr('engine', `${path.basename(exe)} exited unexpectedly (${signal ?? `status ${code}`}), see ${logPath}`);
      void shutdown(1);
    }
    while (replyWaiters.length > 0) {
      const waiter = replyWaiters.shift();
      waiter.reject(new Error('ravine-e2e-engine exited before answering command'));
    }
  });

  const sendCmd = async (line, timeoutMs = 5000) => {
    if (!isMock || !child.stdin || child.stdin.destroyed) {
      fail(`cannot send command to ${path.basename(exe)}: stdin unavailable`);
    }
    const replyPromise = replyQueue.length > 0
      ? Promise.resolve(replyQueue.shift())
      : new Promise((resolve, reject) => {
          const timer = setTimeout(() => {
            const idx = replyWaiters.findIndex((w) => w.resolve === wrappedResolve);
            if (idx >= 0) replyWaiters.splice(idx, 1);
            reject(new Error(`timed out waiting for ravine-e2e-engine reply to: ${line}`));
          }, timeoutMs);
          const wrappedResolve = (val) => { clearTimeout(timer); resolve(val); };
          const wrappedReject = (err) => { clearTimeout(timer); reject(err); };
          replyWaiters.push({ resolve: wrappedResolve, reject: wrappedReject });
        });
    child.stdin.write(`${line}\n`);
    const reply = (await replyPromise).trim();
    if (reply !== 'ok') {
      fail(`ravine-e2e-engine rejected '${line}' with '${reply}'`);
    }
  };

  state.engine = { child, isMock, logStream, logPath, sendCmd };

  let ready = false;
  let buf = '';
  const onStderrData = (d) => {
    logStream.write(d);
    if (!ready) {
      buf += d.toString('utf8');
      if (buf.length > 64 * 1024) buf = buf.slice(-16 * 1024);
    }
  };
  const onStdoutData = (d) => {
    logStream.write(d);
    if (isMock) {
      stdoutLineBuf += d.toString('utf8');
      let nl;
      while ((nl = stdoutLineBuf.indexOf('\n')) >= 0) {
        const line = stdoutLineBuf.slice(0, nl);
        stdoutLineBuf = stdoutLineBuf.slice(nl + 1);
        pushReply(line);
      }
    } else if (!ready) {
      buf += d.toString('utf8');
      if (buf.length > 64 * 1024) buf = buf.slice(-16 * 1024);
    }
  };
  child.stdout.on('data', onStdoutData);
  child.stderr.on('data', onStderrData);

  const deadline = Date.now() + 10_000;
  while (Date.now() < deadline) {
    if (spawnErr) {
      fail(`${path.basename(exe)} failed to spawn: ${spawnErr.message}`);
    }
    if (buf.includes(readyMarker)) {
      ready = true;
      buf = '';
      log('engine', `${path.basename(exe)} ready (pid ${child.pid}, log ${logPath})`, ANSI.green);
      if (isMock && shouldSeed) {
        await seedMockEngine(state.engine, dataDir);
      }
      return state.engine;
    }
    if (child.exitCode !== null || child.signalCode !== null) {
      fail(`${path.basename(exe)} exited (${child.exitCode ?? child.signalCode}) before ready; see ${logPath}\n${buf.slice(-1000)}`);
    }
    await new Promise((r) => setTimeout(r, 80));
  }
  fail(`${path.basename(exe)} did not become ready within 10s; see ${logPath}`);
}

async function stopBloodDaemon(bloodBin, dbDir, env, timeoutMs = 3000) {
  if (!bloodBin || !dbDir) return;
  const cwd = fs.existsSync(DYLIB_PKG_DIR) ? DYLIB_PKG_DIR : UI_BLOOD;
  return new Promise((resolve) => {
    let settled = false;
    let killTimer = null;
    const child = spawn(bloodBin, ['--db', dbDir, 'daemon', 'stop'], {
      cwd,
      env: env || process.env,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    const finish = (ok, note) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      if (killTimer) clearTimeout(killTimer);
      resolve({ ok, note });
    };
    const timer = setTimeout(() => {
      if (child.exitCode === null && child.signalCode === null) {
        try { child.kill('SIGTERM'); } catch {}
        killTimer = setTimeout(() => {
          if (child.exitCode === null && child.signalCode === null) {
            try { child.kill('SIGKILL'); } catch {}
          }
          finish(false, 'timed out');
        }, 500);
        killTimer.unref();
      } else {
        finish(true, '');
      }
    }, timeoutMs);
    timer.unref();
    child.on('error', (err) => finish(false, err.message));
    child.on('close', (code) => finish(code === 0, code === 0 ? '' : `exit ${code}`));
  });
}

// MARK: Main session

function firstErrorSummary(output, fallback) {
  const lines = output.split(/\r?\n/).map((l) => l.replace(/\x1b\[[0-9;]*m/g, '').trim()).filter(Boolean);
  const interesting = lines.find((l) => /\berror\b|failed|refused|rejected/i.test(l)) || lines[0] || fallback;
  return interesting.replace(/[\r\n\0]/g, ' ').slice(0, 240);
}

async function main() {
  // Shutdown can interrupt startup before the daemon or app exists.
  const state = {
    shuttingDown: false,
    lockAcquired: false,
    sealing: null,
    rawModeActive: false,
    debounceTimer: null,
    watchers: [],
    ctlServer: null,
    ctlClient: null,
    ctlSock: '',
    runDir: '',
    keepLogs: false,
    hadAbnormalExit: false,
    daemonActive: false,
    bloodBin: '',
    daemonEnv: null,
    pendingSwap: null,
    pendingMaterialsSwap: null,
    appProc: null,
    engine: null,
    intentionalStop: false,
  };

  async function stopAppGracefully(checkpointFirst = false) {
    const child = state.appProc;
    if (!child || !child.pid || child.exitCode !== null || child.signalCode !== null) return;
    state.intentionalStop = true;

    const exited = new Promise((resolve) => {
      let settled = false;
      const onDone = (info) => {
        if (settled) return;
        settled = true;
        child.off('exit', onExit);
        child.off('error', onError);
        resolve(info);
      };
      const onExit = (code, signal) => onDone({ code, signal });
      const onError = (err) => onDone({ code: -1, signal: null, err });
      child.once('exit', onExit);
      child.once('error', onError);
    });

    let waitCheckpoint = false;
    if (checkpointFirst) {
      waitCheckpoint = sendCtl('checkpoint');
    }

    if (waitCheckpoint) {
      const winner = await Promise.race([
        exited,
        new Promise((resolve) => setTimeout(() => resolve('timeout'), 4000)),
      ]);
      if (winner !== 'timeout' || child.exitCode !== null || child.signalCode !== null) return;
    }

    // Send SIGTERM once, wait up to 2 s, then escalate to SIGKILL.
    if (child.exitCode === null && child.signalCode === null) {
      try { child.kill('SIGTERM'); } catch {}
    }
    const w2 = await Promise.race([
      exited,
      new Promise((resolve) => setTimeout(() => resolve('timeout'), 2000)),
    ]);
    if (w2 === 'timeout' && child.exitCode === null && child.signalCode === null) {
      try { child.kill('SIGKILL'); } catch {}
      await exited;
    }
  }

  function sendCtl(line) {
    if (!state.ctlClient || state.ctlClient.destroyed) return false;
    try {
      state.ctlClient.write(`${line}\n`);
      return true;
    } catch {
      return false;
    }
  }

  function sendToast(msg) {
    const clean = msg.replace(/[\r\n\0]/g, ' ').trim().slice(0, 512);
    if (clean) sendCtl(`toast ${clean}`);
  }

  async function shutdown(code, cleanStateFile = false) {
    if (state.shuttingDown) return;
    state.shuttingDown = true;
    if (state.debounceTimer) clearTimeout(state.debounceTimer);
    if (state.rawModeActive && process.stdin.isTTY) {
      try { process.stdin.setRawMode(false); } catch {}
      state.rawModeActive = false;
    }
    for (const w of state.watchers) {
      try { w.close(); } catch {}
    }
    state.watchers.length = 0;

    await stopAppGracefully(false);
    await stopActiveBuildChildren();
    // Child exit can precede pipe closure and ensureStdStore's finally block.
    if (state.sealing) await state.sealing.catch(() => {});

    if (state.daemonActive && state.bloodBin) {
      state.daemonActive = false;
      const stopRes = await stopBloodDaemon(state.bloodBin, DB_DIR, state.daemonEnv, 3000);
      if (stopRes?.ok) {
        log('daemon', `stopped blood daemon (${DB_DIR})`);
      } else if (stopRes?.note) {
        log('daemon', `blood daemon stop: ${stopRes.note}`, ANSI.yellow);
      }
    }

    if (state.ctlClient && !state.ctlClient.destroyed) state.ctlClient.destroy();
    if (state.ctlServer) {
      await new Promise((resolve) => state.ctlServer.close(() => resolve()));
      state.ctlServer = null;
    }
    if (state.ctlSock) {
      fs.rmSync(state.ctlSock, { force: true });
    }
    if (cleanStateFile) {
      fs.rmSync(STATE_FILE, { force: true });
    }

    await stopEngine(state.engine);

    if (state.lockAcquired) {
      releaseSessionLock();
      state.lockAcquired = false;
    }

    if (state.runDir && fs.existsSync(state.runDir)) {
      const keepBecauseError = code !== 0 || state.hadAbnormalExit;
      if (state.keepLogs || keepBecauseError) {
        log('logs', `preserved session logs in ${state.runDir}`, keepBecauseError ? ANSI.yellow : ANSI.cyan);
      } else {
        fs.rmSync(state.runDir, { recursive: true, force: true });
      }
    }
    process.exit(code);
  }

  // Install signal handlers immediately before creating any resources or spawning children.
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(signal, () => void shutdown(0, true));
  }

  try {
    const opts = parseArgs(process.argv.slice(2));
    state.keepLogs = opts.keepLogs;

    if (opts.clean && isSymlink(DEV_ROOT)) fail(`cannot clean a symbolic link: ${DEV_ROOT}`);
    acquireSessionLock();
    state.lockAcquired = true;

    if (opts.clean) {
      log('clean', 'clearing .blood-dev and removing RavineBloodDev.app...');
      for (const name of fs.readdirSync(DEV_ROOT)) {
        if (name === 'session.lock' || name.startsWith('session.lock.')) continue;
        fs.rmSync(path.join(DEV_ROOT, name), { recursive: true, force: true });
      }
      fs.rmSync(DEV_BUNDLE, { recursive: true, force: true });
    }

    fs.mkdirSync(GEN_DIR, { recursive: true });
    fs.mkdirSync(MAT_DIR, { recursive: true });

    // Fresh session isolation: never inherit a stale BUI1 checkpoint from an earlier dev-hot run.
    fs.rmSync(STATE_FILE, { force: true });

    // Short run directory under /private/tmp so Unix socket paths stay well under 104 bytes.
    state.runDir = fs.mkdtempSync('/private/tmp/ravine-dev-hot-');
    fs.chmodSync(state.runDir, 0o700);

    let dataDir = '';
    if (opts.liveData) {
      dataDir = realpathNearest(process.env.RAVINE_DATA || path.join(os.homedir(), 'Library', 'Application Support', 'Ravine'));
    } else if (opts.dataDir) {
      const resolved = realpathNearest(opts.dataDir);
      checkDataDirSafety(resolved);
      dataDir = resolved;
      const existed = fs.existsSync(dataDir);
      fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
      if (!existed) fs.chmodSync(dataDir, 0o700);
      checkDataDirSafety(dataDir);
    } else {
      dataDir = path.join(state.runDir, 'd');
      fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
      fs.chmodSync(dataDir, 0o700);
    }
    checkSocketLength(dataDir);

    const traceFile = path.join(state.runDir, 'trace.jsonl');
    state.ctlSock = path.join(state.runDir, 'hot.sock');

    // Attach watchers BEFORE initial build/launch so edits made during bootstrap are queued, not missed.
    let starting = true;
    let pendingHost = false;
    let pendingMaterials = false;
    let pendingBlood = false;
    let hostBuildFailed = false;
    let inFlight = false;

    function scheduleWork(kind) {
      if (state.shuttingDown) return;
      if (kind === 'host') pendingHost = true;
      else if (kind === 'materials') pendingMaterials = true;
      else if (kind === 'blood') pendingBlood = true;
      if (starting) return;

      if (state.debounceTimer) clearTimeout(state.debounceTimer);
      state.debounceTimer = setTimeout(() => {
        state.debounceTimer = null;
        void drainQueue();
      }, DEBOUNCE_MS);
    }

    function addWatch(dir, handler) {
      if (!fs.existsSync(dir)) return;
      const w = fs.watch(dir, { recursive: true }, (_event, filename) => {
        if (!filename) return;
        const base = path.basename(filename);
        if (base.startsWith('.') || base.endsWith('~') || base.endsWith('.tmp') || base.endsWith('.swp')) return;
        handler(filename, base);
      });
      w.on('error', (err) => logErr('watch', `${dir}: ${err.message}`));
      state.watchers.push(w);
    }

    addWatch(path.join(UI_BLOOD, 'src'), (_rel, base) => {
      if (base.endsWith('.blood') && !base.endsWith('_tests.blood')) {
        scheduleWork('blood');
      }
    });
    addWatch(path.join(UI_BLOOD, 'mac'), (_rel, base) => {
      if (base === 'materials.metal') {
        scheduleWork('materials');
      } else if ((base.endsWith('.m') && !base.endsWith('_tests.m')) || base.endsWith('.h')) {
        scheduleWork('host');
      }
    });

    for (const dir of new Set(bundleInputs.map((file) => path.dirname(file)))) {
      addWatch(dir, (rel) => {
        if (bundleInputs.includes(path.join(dir, rel))) scheduleWork('host');
      });
    }

    const pin = readPin();
    const bloodBin = resolveBlood(pin.version);
    const forkSrc = resolveForkCheckout(pin);

    stageClientLibIfNeeded();
    // Attach lib/ watcher after stageClientLibIfNeeded() so lib/ exists on fresh checkouts.
    // Snapshot initial mtimes/sizes so macOS FSEvents replay of the just-staged files does not
    // enqueue a redundant startup host rebuild.
    const libDir = path.join(UI_BLOOD, 'lib');
    const libSig = (name) => {
      try {
        const st = fs.statSync(path.join(libDir, name));
        return `${st.size}:${st.mtimeMs}:${st.ctimeMs}:${st.ino}`;
      } catch {
        return '';
      }
    };
    const seenLibSig = new Map([
      ['libravine_client.a', libSig('libravine_client.a')],
      ['ravine_client.h', libSig('ravine_client.h')],
    ]);
    addWatch(libDir, (_rel, base) => {
      if (base === 'libravine_client.a' || base === 'ravine_client.h') {
        const next = libSig(base);
        if (next && next === seenLibSig.get(base)) return;
        seenLibSig.set(base, next);
        scheduleWork('host');
      }
    });
    state.sealing = ensureStdStore(bloodBin, pin, forkSrc);
    const stdStorePath = await state.sealing;
    state.sealing = null;
    if (state.shuttingDown) return;
    syncDylibPackage(bloodBin, pin, forkSrc);

    const localFileUrls = lockUsesLocalFileUrls(DYLIB_PKG_DIR);
    const useDaemon = !opts.noDaemon && !localFileUrls;
    if (localFileUrls) {
      log('daemon', 'package.lock uses local file:// URLs; enabling BLOOD_PKG_ALLOW_LOCAL=1 (daemon disabled)', ANSI.yellow);
    }
    const daemonEnv = makeDaemonEnv(stdStorePath, useDaemon, localFileUrls);
    if (useDaemon) {
      state.bloodBin = bloodBin;
      state.daemonEnv = daemonEnv;
      state.daemonActive = true;
      const startRes = await runAsync(bloodBin, ['--db', DB_DIR, 'daemon', 'start'], { cwd: DYLIB_PKG_DIR, env: daemonEnv });
      if (state.shuttingDown) return;
      if (startRes.code === 0) {
        log('daemon', `blood daemon warm (${DB_DIR})`, ANSI.green);
      } else {
        log('daemon', `blood daemon start returned ${startRes.code}; builds will fall back if needed`, ANSI.yellow);
      }
    }

    // Prune stale metallib files & stale dylib generations from prior sessions.
    for (const name of fs.readdirSync(MAT_DIR)) {
      if (/^ravine_materials_\d+\.metallib(\.air|\.tmp)?$/.test(name)) {
        fs.rmSync(path.join(MAT_DIR, name), { force: true });
      }
    }
    for (const name of fs.readdirSync(GEN_DIR)) {
      if (/^ui_gen\d+\.dylib$/.test(name)) fs.rmSync(path.join(GEN_DIR, name), { force: true });
    }

    // Initial Metal materials compile.
    let matGen = 1;
    const initialMetallib = path.join(MAT_DIR, `ravine_materials_${matGen}.metallib`);
    const matInit = await compileMaterialsAsync(initialMetallib);
    if (!matInit.ok) {
      fail(`initial mac/materials.metal compile failed:\n${matInit.stderr}`);
    }
    let lastMetallib = initialMetallib;
    log('metal', `compiled initial materials.metallib (${matInit.ms} ms)`);

    // Build --export-rt host ONCE (or reuse cached build).
    const hostOk = await buildHostIfNeeded(bloodBin, pin, forkSrc, stdStorePath, initialMetallib, false, localFileUrls);
    if (!hostOk) fail('initial host build failed');

    // Build Gen 1 UI dylib from `.blood-dev/dylib/`.
    syncDylibSources();
    let gen = 1;
    let latestDylib = path.join(GEN_DIR, `ui_gen${gen}.dylib`);
    log('build', `building gen ${gen} (${useDaemon ? 'BLOOD_DAEMON=1' : 'in-process'})...`);
    const gen1 = await runAsync(bloodBin, [
      '--db', DB_DIR, 'build', 'ravine.hot_run', '--dev', '--emit', 'dylib', '-o', latestDylib,
    ], { cwd: DYLIB_PKG_DIR, env: daemonEnv });
    if (gen1.code !== 0) {
      if (gen1.stdout) say(process.stderr, gen1.stdout);
      if (gen1.stderr) say(process.stderr, gen1.stderr);
      fail(`initial ravine.hot_run dylib build failed (${gen1.ms} ms)`);
    }
    log('build', `gen ${gen} built in ${gen1.ms} ms`, ANSI.green);

    // Start optional engine (and seed realistic sample data by default for --engine mock).
    await startEngine(opts.engine, dataDir, opts.liveData, state.runDir, state, opts.shouldSeed, shutdown);
    if (state.shuttingDown) return;

    // Pre-connect control queue: if a build finishes before the app connects on UDS, flush on connect.
    let queuedReload = null;
    let queuedMaterials = null;

    // Start Unix domain socket control server.
    state.ctlServer = net.createServer((socket) => {
      if (state.ctlClient && !state.ctlClient.destroyed) state.ctlClient.destroy();
      state.ctlClient = socket;
      socket.on('error', () => {});
      socket.on('close', () => {
        if (state.ctlClient === socket) state.ctlClient = null;
      });
      if (queuedMaterials) {
        const m = queuedMaterials;
        queuedMaterials = null;
        if (sendCtl(`materials ${m.path}`)) {
          state.pendingMaterialsSwap = { gen: m.gen, sentAt: performance.now() };
          log('metal', `materials sent (gen ${m.gen})`, ANSI.cyan);
        }
      }
      if (queuedReload) {
        const r = queuedReload;
        queuedReload = null;
        if (sendCtl(`reload ${r.path}`)) {
          state.pendingSwap = { gen: r.gen, sentAt: performance.now() };
          log('reload', `swap sent (gen ${r.gen})`, ANSI.cyan);
        }
      }
    });
    await new Promise((resolve, reject) => {
      state.ctlServer.once('error', reject);
      state.ctlServer.listen(state.ctlSock, resolve);
    });
    fs.chmodSync(state.ctlSock, 0o600);

    let awaitingRecovery = false;
    let lastLaunchAt = 0;
    let launchedWithStateFile = false;

    function handleAppStderrLine(line) {
      if (!line.startsWith('[ravine-hot] ')) return;
      const swapMatch = line.match(/^\[ravine-hot\] swap_confirmed gen=(\d+)\b/);
      if (swapMatch) {
        const confirmedGen = Number.parseInt(swapMatch[1], 10);
        if (state.pendingSwap && state.pendingSwap.gen === confirmedGen) {
          const elapsedMs = Math.round(performance.now() - state.pendingSwap.sentAt);
          state.pendingSwap = null;
          log('reload', `live swap confirmed (gen ${confirmedGen}, ${elapsedMs}ms)`, ANSI.green);
        } else {
          if (state.pendingSwap && state.pendingSwap.gen <= confirmedGen) state.pendingSwap = null;
          log('reload', `live swap confirmed (gen ${confirmedGen})`, ANSI.green);
        }
        return;
      }
      if (line.startsWith('[ravine-hot] swap_failed ')) {
        state.pendingSwap = null;
        logErr('reload', `live swap failed (${line.slice('[ravine-hot] '.length)})`);
        return;
      }
      if (line.startsWith('[ravine-hot] materials_confirmed')) {
        if (state.pendingMaterialsSwap) {
          const elapsedMs = Math.round(performance.now() - state.pendingMaterialsSwap.sentAt);
          state.pendingMaterialsSwap = null;
          log('metal', `materials reload confirmed (${elapsedMs}ms)`, ANSI.green);
        } else {
          log('metal', 'materials reload confirmed', ANSI.green);
        }
        return;
      }
      if (line.startsWith('[ravine-hot] materials_failed')) {
        state.pendingMaterialsSwap = null;
        logErr('metal', `materials reload failed (${line.slice('[ravine-hot] '.length)})`);
      }
    }

    function launchApp(initialDylib) {
      if (state.shuttingDown || state.appProc) return;
      lastLaunchAt = Date.now();
      launchedWithStateFile = fs.existsSync(STATE_FILE);
      awaitingRecovery = false;
      state.intentionalStop = false;
      state.pendingSwap = null;
      state.pendingMaterialsSwap = null;
      queuedReload = null;
      queuedMaterials = null;

      const appEnv = {
        ...process.env,
        RAVINE_DATA: dataDir,
        RAVINE_TRACE: opts.trace,
        RAVINE_TRACE_FILE: traceFile,
        // Always prevent the dev app from auto-starting a bundled engine (matching launch-traced.sh).
        RAVINE_NO_AUTOSTART_ENGINE: '1',
        RAVINE_HOT_CTL_SOCK: state.ctlSock,
        RAVINE_HOT_GEN_DIR: GEN_DIR,
        RAVINE_HOT_STATE_FILE: STATE_FILE,
        RAVINE_HOT_INITIAL_DYLIB: initialDylib,
      };
      delete appEnv.RAVINE_HOT_CTL_FD;

      const child = spawn(DEV_APP_EXE, [], { stdio: ['ignore', 'inherit', 'pipe'], env: appEnv });
      state.appProc = child;
      log('app', `launched RavineBloodDev (pid ${child.pid}, data ${dataDir}, trace ${opts.trace})`, ANSI.green);

      let stderrLineBuf = '';
      child.stderr.on('data', (chunk) => {
        say(process.stderr, chunk);
        stderrLineBuf += chunk.toString('utf8');
        let nl;
        while ((nl = stderrLineBuf.indexOf('\n')) >= 0) {
          const line = stderrLineBuf.slice(0, nl).replace(/\r$/, '');
          stderrLineBuf = stderrLineBuf.slice(nl + 1);
          handleAppStderrLine(line);
        }
      });

      child.on('error', (err) => {
        if (state.appProc === child) state.appProc = null;
        state.pendingSwap = null;
        state.pendingMaterialsSwap = null;
        state.hadAbnormalExit = true;
        awaitingRecovery = true;
        logErr('app', `failed to launch RavineBloodDev: ${err.message}`);
      });

      child.on('exit', (code, signal) => {
        if (stderrLineBuf.length > 0) {
          handleAppStderrLine(stderrLineBuf.replace(/\r$/, ''));
          stderrLineBuf = '';
        }
        if (state.appProc === child) state.appProc = null;
        state.pendingSwap = null;
        state.pendingMaterialsSwap = null;
        if (state.shuttingDown || state.intentionalStop) return;
        if (code === 0) {
          log('app', 'exited cleanly (0); shutting down dev-hot.');
          void shutdown(0, true);
          return;
        }
        // A terminal that closes hangs up on the app as well, whose end may be heard of first.
        if (signal === 'SIGHUP') {
          void shutdown(0, true);
          return;
        }
        state.hadAbnormalExit = true;
        awaitingRecovery = true;
        const lifetimeMs = Date.now() - lastLaunchAt;
        logErr('app', `exited abnormally (code=${code ?? 'null'}, signal=${signal ?? 'none'}, uptime=${lifetimeMs} ms).`);
        if (launchedWithStateFile && lifetimeMs < STATE_CRASH_WINDOW_MS && fs.existsSync(STATE_FILE)) {
          const aside = `${STATE_FILE}.corrupt`;
          try {
            fs.renameSync(STATE_FILE, aside);
            log('recover', `rapid crash after state restore; moved checkpoint aside to ${aside} to avoid crash-loop.`, ANSI.yellow);
          } catch {}
        }
        log('recover', `save a file to rebuild & relaunch, or press 'r' to relaunch now (q to quit).`, ANSI.yellow);
      });
    }

    async function rebuildUiDylib() {
      syncDylibPackage(bloodBin, pin, forkSrc);
      gen += 1;
      const outPath = path.join(GEN_DIR, `ui_gen${gen}.dylib`);
      const res = await runAsync(bloodBin, [
        '--db', DB_DIR, 'build', 'ravine.hot_run', '--dev', '--emit', 'dylib', '-o', outPath,
      ], { cwd: DYLIB_PKG_DIR, env: daemonEnv });

      if (res.code !== 0) {
        fs.rmSync(outPath, { force: true });
        logErr('build', `gen ${gen} failed (${res.ms} ms):`);
        if (res.stdout) say(process.stderr, res.stdout);
        if (res.stderr) say(process.stderr, res.stderr);
        sendToast(`Compile error: ${firstErrorSummary(`${res.stderr}\n${res.stdout}`, 'build failed')}`);
        return null;
      }

      latestDylib = outPath;
      log('build', `gen ${gen} built in ${res.ms} ms`, ANSI.green);
      return outPath;
    }

    async function drainQueue() {
      if (inFlight || state.shuttingDown) return;
      inFlight = true;
      try {
        while (!state.shuttingDown && (pendingHost || hostBuildFailed || pendingMaterials || pendingBlood)) {
          if (pendingHost || hostBuildFailed) {
            pendingHost = false;
            hostBuildFailed = true;
            awaitingRecovery = true;
            log('host', 'native change detected -> checkpointing & rebuilding host...');
            let ok = false;
            try {
              await stopAppGracefully(true);
              ok = await buildHostIfNeeded(bloodBin, pin, forkSrc, stdStorePath, lastMetallib, true, localFileUrls);
            } catch (err) {
              logErr('host', `host rebuild error: ${err?.message || err}`);
              ok = false;
            }
            if (!ok) {
              hostBuildFailed = true;
              awaitingRecovery = true;
              // Retain pendingBlood so edits saved before/during a broken native edit are not lost.
              logErr('host', 'host rebuild failed; fix native code and save again.');
              if (pendingHost) continue;
              break;
            }
            hostBuildFailed = false;
            const needDylib = pendingBlood || !fs.existsSync(latestDylib);
            if (needDylib) {
              pendingBlood = false;
              const built = await rebuildUiDylib();
              if (!built) {
                awaitingRecovery = true;
                continue;
              }
            }
            launchApp(latestDylib);
          } else if (pendingMaterials) {
            pendingMaterials = false;
            matGen += 1;
            const prevMat = lastMetallib;
            const nextMat = path.join(MAT_DIR, `ravine_materials_${matGen}.metallib`);
            const res = await compileMaterialsAsync(nextMat);
            if (!res.ok) {
              logErr('metal', `shader error (${res.ms} ms):\n${res.stderr}`);
              sendToast(`Shader error: ${firstErrorSummary(res.stderr, 'materials.metal failed')}`);
              continue;
            }
            assembleDevBundle(nextMat);
            lastMetallib = nextMat;
            if (sendCtl(`materials ${nextMat}`)) {
              state.pendingMaterialsSwap = { gen: matGen, sentAt: performance.now() };
              log('metal', `materials sent (gen ${matGen}, compiled in ${res.ms} ms)`, ANSI.cyan);
            } else if (state.appProc) {
              queuedMaterials = { gen: matGen, path: nextMat };
              log('metal', `compiled materials shader in ${res.ms} ms (queued until app connects)`);
            } else {
              log('metal', `compiled materials shader in ${res.ms} ms (app stopped)`);
            }
            if (prevMat && prevMat !== nextMat) {
              setTimeout(() => fs.rmSync(prevMat, { force: true }), 1000).unref();
            }
          } else if (pendingBlood) {
            pendingBlood = false;
            const built = await rebuildUiDylib();
            if (!built) {
              if (!state.appProc) awaitingRecovery = true;
              continue;
            }

            if (state.appProc) {
              if (sendCtl(`reload ${built}`)) {
                state.pendingSwap = { gen, sentAt: performance.now() };
                log('reload', `swap sent (gen ${gen})`, ANSI.cyan);
              } else {
                queuedReload = { gen, path: built };
                log('reload', `gen ${gen} queued (waiting for app control socket connection)`);
              }
            } else if (!hostBuildFailed) {
              const since = Date.now() - lastLaunchAt;
              if (awaitingRecovery && since < CRASH_COOLDOWN_MS) {
                await new Promise((r) => setTimeout(r, CRASH_COOLDOWN_MS - since));
              }
              log('recover', `launching gen ${gen}...`, ANSI.green);
              launchApp(built);
            }
          }
        }
      } catch (err) {
        logErr('watch', `rebuild queue error (keeping session alive): ${err?.message || err}`);
      } finally {
        inFlight = false;
      }
    }

    // Launch initial generation, then flush any saves that arrived during startup!
    launchApp(latestDylib);
    starting = false;
    if (pendingHost || pendingMaterials || pendingBlood) {
      scheduleWork(pendingHost ? 'host' : pendingMaterials ? 'materials' : 'blood');
    }
    log('watch', 'watching ui-blood/{src,mac,lib} — keys: [r] reload  [R] rebuild host  [s] SIGUSR1 dump  [q] quit');

    // Interactive TTY hotkeys.
    if (process.stdin.isTTY) {
      try {
        process.stdin.setRawMode(true);
        state.rawModeActive = true;
        process.stdin.resume();
        process.stdin.setEncoding('utf8');
        // The terminal is gone. It sends SIGHUP only to the session it controls.
        for (const event of ['end', 'close']) process.stdin.on(event, () => void shutdown(0, true));
        process.stdin.on('data', (key) => {
          if (key === '\x03' || key === 'q') {
            void shutdown(0, true);
          } else if (key === 'r') {
            if (inFlight) {
              log('key', 'build already in flight; ignoring manual relaunch', ANSI.yellow);
              return;
            }
            if (!state.appProc && awaitingRecovery && !hostBuildFailed) {
              const since = Date.now() - lastLaunchAt;
              if (since < CRASH_COOLDOWN_MS) {
                log('recover', 'cooling down briefly before relaunch...', ANSI.yellow);
                return;
              }
              if (fs.existsSync(latestDylib)) {
                log('recover', `manual relaunch with ${path.basename(latestDylib)}...`);
                launchApp(latestDylib);
              } else {
                scheduleWork('blood');
              }
            } else {
              log('key', 'manual UI reload requested');
              scheduleWork('blood');
            }
          } else if (key === 'R') {
            log('key', 'manual host rebuild requested');
            scheduleWork('host');
          } else if (key === 's') {
            if (!state.appProc) {
              log('dump', 'app is not running', ANSI.yellow);
              return;
            }
            try {
              process.kill(state.appProc.pid, 'SIGUSR1');
              log('dump', `sent SIGUSR1 to pid ${state.appProc.pid} (trace: ${traceFile})`);
              setTimeout(() => {
                try {
                  if (fs.existsSync(traceFile)) {
                    const lines = fs.readFileSync(traceFile, 'utf8').trim().split(/\r?\n/);
                    const last = lines[lines.length - 1];
                    if (last) say(process.stdout, `${ANSI.dim}${last}${ANSI.reset}\n`);
                  }
                } catch {}
              }, 150).unref();
            } catch (err) {
              logErr('dump', `SIGUSR1 failed: ${err.message}`);
            }
          }
        });
      } catch {}
    }
  } catch (err) {
    // A signal that ended a build step is heard here only once the event loop turns.
    await new Promise((resolve) => setTimeout(resolve, 20));
    if (state.shuttingDown) return;
    const code = err instanceof FatalError ? err.exitCode : 1;
    logErr('dev-hot', err instanceof FatalError ? err.message : (err?.stack || String(err)));
    await shutdown(code, false);
  }
}

void main();
