import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  DEFAULT_DEV_BUNDLE_ID,
  HELPER_DATA_DIR_MAX_BYTES,
  SESSION_MAX_BYTES,
  backfillCrashIps,
  checkSessionAlive,
  computeWatchedSourceDigest,
  createEngineSupervisor,
  createHotControlPlane,
  createReloadPipeline,
  createSessionRecord,
  devDataDirForCheckout,
  ensurePrivateDir,
  filterTraceEvents,
  findDataDirProcesses,
  findMatchingIpsCrash,
  isFailureEvent,
  makeRunId,
  parseBloodDiagnostics,
  parseDurationMs,
  pruneRuns,
  readJsonlSafe,
  readRotatedTraceEvents,
  readSessionHardened,
  remapBloodDiagnosticPath,
  rewriteDiagnosticOutput,
  scheduleCrashIpsBackfill,
  sendCtlRequest,
  startCtlServer,
  stopComputersAndConfirm,
  stopStaleEngine,
  tailRunLog,
  validateDataDirLength,
  writeCrashReport,
  writeJsonAtomic,
  writeSessionAtomic,
} from './dev-session.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const DEV_CTL_MJS = path.resolve(HERE, '..', 'dev-ctl.mjs');
const LAUNCH_TRACED_SH = path.resolve(HERE, '..', 'launch-traced.sh');

// A fake app that speaks the `hot.sock` protocol (`reload`, `materials`, `checkpoint`, `dump <req>`,
// `query <req> <verb>`, `[ravine-hot] frame_ready gen=N`, `[ravine-hot] dump_confirmed req=...`,
// `[ravine-hot] query_reply ...`), handles SIGUSR1, and records the events of a start and of a swap.
// Like `mac/hot_host.m`, it refuses for good a path that failed to load: asked again, it exits.
const FAKE_APP_SOURCE = `
import fs from 'node:fs';
import net from 'node:net';

const sockPath = process.env.RAVINE_HOT_CTL_SOCK;
const traceFile = process.env.RAVINE_TRACE_FILE;
const mode = process.env.FAKE_APP_MODE || 'normal';
let gen = Number.parseInt(process.env.FAKE_APP_GEN || '1', 10);
let dumpSeq = 0;
let eventSeq = 0;
const failedPaths = new Set();

function record(event) {
  if (!process.env.FAKE_APP_EVENTS_FILE) return;
  eventSeq += 1;
  const line = JSON.stringify({ seq: eventSeq, ts_ms: Date.now(), cat: 'hot', event, gen });
  fs.appendFileSync(process.env.FAKE_APP_EVENTS_FILE, line + '\\n');
}
record('hot.start');

process.on('SIGUSR1', () => {
  if (mode === 'wedged') return;
  fs.appendFileSync(traceFile, JSON.stringify({ event: 'ravine_mac.sigusr1', pid: process.pid, gen }) + '\\n');
});

const client = net.createConnection(sockPath, () => {
  process.stderr.write('[ravine-hot] started gen=' + gen + ' path=initial\\n');
  setTimeout(() => {
    record('hot.frame_ready');
    process.stderr.write('[ravine-hot] frame_ready gen=' + gen + '\\n');
  }, Number(process.env.FAKE_APP_FRAME_DELAY_MS || 0));
});
client.on('error', () => {});
client.on('close', () => {
  process.stderr.write('[fake-app] hot_sock_closed\\n');
});

let buf = '';
client.on('data', (chunk) => {
  buf += chunk.toString('utf8');
  let nl;
  while ((nl = buf.indexOf('\\n')) >= 0) {
    const line = buf.slice(0, nl).trim();
    buf = buf.slice(nl + 1);
    if (!line) continue;
    if (line.startsWith('reload ')) {
      const target = line.slice(7).trim();
      let spec = { gen: gen + 1, behavior: 'ok' };
      try { spec = JSON.parse(fs.readFileSync(target, 'utf8')); } catch {}
      const nextGen = spec.gen ?? (gen + 1);
      if (failedPaths.has(target)) process.exit(1);
      if (spec.behavior === 'swap_failed') {
        failedPaths.add(target);
        process.stderr.write('[ravine-hot] swap_failed path=' + target + ' fallback_gen=' + gen + '\\n');
        continue;
      }
      process.stderr.write('[ravine-hot] swap_confirmed gen=' + nextGen + ' path=' + target + '\\n');
      if (spec.behavior === 'crash_before_frame') {
        process.stderr.write('fatal: first-frame trap in gen ' + nextGen + '\\n');
        process.exit(139);
      }
      gen = nextGen;
      record('hot.swap');
      if (spec.behavior === 'no_frame') continue;
      record('hot.frame_ready');
      process.stderr.write('[ravine-hot] frame_ready gen=' + gen + '\\n');
    } else if (line.startsWith('materials ')) {
      process.stderr.write('[ravine-hot] materials_confirmed path=' + line.slice(10).trim() + '\\n');
    } else if (line === 'checkpoint') {
      process.exit(0);
    } else if (line.startsWith('dump ')) {
      if (mode === 'blocked' || mode === 'wedged') continue;
      const req = line.slice(5).trim();
      dumpSeq += 1;
      if (process.env.FAKE_APP_WRITE_DECOY === '1') {
        fs.appendFileSync(traceFile, JSON.stringify({ event: 'ravine_hot.dump', req: 'decoy_' + dumpSeq, stale: true }) + '\\n');
      }
      fs.appendFileSync(traceFile, JSON.stringify({ event: 'ravine_hot.dump', req, gen, seq: dumpSeq }) + '\\n');
      process.stderr.write('[ravine-hot] dump_confirmed req=' + req + '\\n');
    } else if (line.startsWith('query ')) {
      const parts = line.slice(6).trim().split(/\\s+/);
      const req = parts[0];
      const verb = parts[1] || 'lint';
      process.stderr.write('[ravine-hot] query_reply req=' + req + ' ' + JSON.stringify({ req, verb, ok: true, gen, findings: [] }) + '\\n');
    }
  }
});
`;

function makeTempWorkspace(prefix = 'ravine-dev-session-test-') {
  // Use /private/tmp so Unix socket paths stay short (<< 104 bytes).
  const root = fs.mkdtempSync(path.join('/private/tmp', prefix));
  const checkout = path.join(root, 'repo');
  const uiBlood = path.join(checkout, 'ui-blood');
  const srcDir = path.join(uiBlood, 'src');
  const macDir = path.join(uiBlood, 'mac');
  const devRoot = path.join(uiBlood, '.blood-dev');
  const runsDir = path.join(devRoot, 'runs');
  const runId = makeRunId();
  const runDir = path.join(runsDir, runId);
  const sockDir = path.join(root, 's');

  fs.mkdirSync(srcDir, { recursive: true });
  fs.mkdirSync(macDir, { recursive: true });
  ensurePrivateDir(devRoot);
  ensurePrivateDir(runsDir);
  ensurePrivateDir(runDir);
  ensurePrivateDir(sockDir);

  fs.writeFileSync(path.join(srcDir, 'app.blood'), 'namespace ravine.app\npub const V: i32 = 1\n');
  fs.writeFileSync(path.join(macDir, 'materials.metal'), '// v1\n');
  fs.writeFileSync(path.join(macDir, 'shell_shim.m'), '// host v1\n');

  const fakeAppPath = path.join(root, 'fake-app.mjs');
  fs.writeFileSync(fakeAppPath, FAKE_APP_SOURCE, 'utf8');

  return {
    root,
    checkout,
    uiBlood,
    srcDir,
    macDir,
    devRoot,
    runsDir,
    runId,
    runDir,
    sockDir,
    fakeAppPath,
    hotSock: path.join(sockDir, 'hot.sock'),
    ctlSock: path.join(sockDir, 'ctl.sock'),
    traceFile: path.join(runDir, 'trace.jsonl'),
    eventsFile: path.join(runDir, 'trace.events.jsonl'),
    appLog: path.join(runDir, 'app.log'),
    engineLog: path.join(runDir, 'engine.log'),
    sessionPath: path.join(devRoot, 'session.json'),
    cleanup: () => fs.rmSync(root, { recursive: true, force: true }),
  };
}

/** Waits for what a test needs next, and fails it when that does not come. */
async function until(isDone, what, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (!isDone()) {
    assert.ok(Date.now() < deadline, `no ${what} within ${timeoutMs}ms`);
    await new Promise((r) => setTimeout(r, 5));
  }
}

async function launchHarness(ws, opts = {}) {
  const {
    fakeAppEnv = {},
    buildDelayMs = 0,
    nextBuildBehavior = () => 'ok',
    captureSample = async (_pid, outPath) => {
      fs.writeFileSync(outPath, 'fake sample output\n', { mode: 0o600 });
      return { ok: true, path: outPath };
    },
    dumpTimeoutMs = 250,
    probeTimeoutMs = 250,
    queryTimeoutMs = 500,
    frameReadyTimeoutMs = 3000,
    onBuildStart = null,
    buildHost = async () => ({ ok: true }),
    onRestart = null,
    extraStatus = () => ({}),
  } = opts;

  const steps = []; // what the pipeline did, in order
  let buildCount = 0;
  let appProc = null;
  let appClosed = Promise.resolve();
  let appCrashed = false;
  let lastCrashFile = null;
  let lastExit = null;
  let crashIndex = 0;
  let hotClosedCount = 0;
  let session = null;

  const readSources = () => computeWatchedSourceDigest(ws.uiBlood);
  const isAppRunning = () => Boolean(appProc && appProc.exitCode === null && appProc.signalCode === null);
  const publish = (patch) => {
    session = createSessionRecord({ ...session, ...patch });
    writeSessionAtomic(ws.sessionPath, session);
  };
  const writeDylib = (gen, behavior) => {
    const file = path.join(ws.runDir, `ui_gen${gen}.dylib`);
    fs.writeFileSync(file, JSON.stringify({ gen, behavior }), 'utf8');
    return file;
  };

  fs.writeFileSync(ws.appLog, '', { mode: 0o600 });
  session = createSessionRecord({
    id: ws.runId,
    kind: 'dev-hot',
    phase: 'starting',
    checkout: ws.checkout,
    app: { pid: null, bundle_id: DEFAULT_DEV_BUNDLE_ID, bundle: '/tmp/RavineBloodDev.app' },
    engine: { kind: 'none', pid: null, key: null },
    data_dir: path.join(ws.root, 'd'),
    live_data: false,
    run_dir: ws.runDir,
    trace_file: ws.traceFile,
    events_file: ws.eventsFile,
    app_log: ws.appLog,
    engine_log: ws.engineLog,
    build_log: path.join(ws.runDir, 'build.log'),
    dev_log: path.join(ws.runDir, 'dev.log'),
    ctl_sock: ws.ctlSock,
  });

  function launchApp({ gen }) {
    steps.push(`launch:${gen}`);
    const child = spawn(process.execPath, [ws.fakeAppPath], {
      stdio: ['ignore', 'pipe', 'pipe'],
      env: {
        ...process.env,
        RAVINE_HOT_CTL_SOCK: ws.hotSock,
        RAVINE_TRACE_FILE: ws.traceFile,
        FAKE_APP_GEN: String(gen),
        ...fakeAppEnv,
      },
    });
    appProc = child;
    appClosed = new Promise((resolve) => { child.once('close', resolve); });
    publish({ phase: 'ready', app: { ...session.app, pid: child.pid } });

    let stderrBuf = '';
    child.stderr.on('data', (chunk) => {
      fs.appendFileSync(ws.appLog, chunk);
      stderrBuf += chunk.toString('utf8');
      let nl;
      while ((nl = stderrBuf.indexOf('\n')) >= 0) {
        const line = stderrBuf.slice(0, nl).replace(/\r$/, '');
        stderrBuf = stderrBuf.slice(nl + 1);
        if (line === '[fake-app] hot_sock_closed') hotClosedCount += 1;
        controlPlane.handleAppStderrLine(line);
      }
    });
    child.on('close', (code, signal) => {
      if (stderrBuf) controlPlane.handleAppStderrLine(stderrBuf.replace(/\r$/, ''));
      stderrBuf = '';
      lastExit = { code, signal };
      const generation = pipeline.getLoaded().gen;
      if (code !== 0 && signal !== 'SIGTERM' && signal !== 'SIGKILL') {
        appCrashed = true;
        crashIndex += 1;
        const written = writeCrashReport({
          runDir: ws.runDir,
          crashIndex,
          pid: child.pid,
          code,
          signal,
          generation,
          uptimeMs: 50,
          appLogPath: ws.appLog,
          eventsFile: ws.eventsFile,
          diagnosticReportsDir: path.join(ws.root, 'no-ips'),
        });
        lastCrashFile = written.path;
        controlPlane.notifyAppClosed({ code, signal, crashFile: lastCrashFile, generation });
      } else {
        controlPlane.notifyAppClosed({ code, signal, generation });
      }
    });
    return child;
  }

  const controlPlane = createHotControlPlane({
    sessionId: ws.runId,
    hotSockPath: ws.hotSock,
    ctlSockPath: ws.ctlSock,
    runDir: ws.runDir,
    traceFile: ws.traceFile,
    eventsFile: ws.eventsFile,
    getSourceDigest: () => readSources().digest,
    getLoaded: () => pipeline.getLoaded(),
    isPipelineBusy: () => pipeline.isBusy(),
    getAppState: () => ({
      alive: isAppRunning(),
      pid: appProc?.pid ?? null,
      crashed: appCrashed,
      lastCrashFile,
      lastExit,
    }),
    captureSample,
    dumpTimeoutMs,
    probeTimeoutMs,
    queryTimeoutMs,
    onReloadStarted: ({ atMs }) => publish({ last_reload_started_at_ms: atMs }),
    onConverged: () => pipeline.noteConverged(),
    onAppClosed: () => pipeline.noteAppClosed(),
    onFrameReady: ({ gen }) => pipeline.noteFrameReady(gen),
    onSwapFailed: () => pipeline.noteSwapFailed(),
    onMaterialsConfirmed: ({ path: confirmed }) => pipeline.noteMaterialsConfirmed(confirmed),
    buildAndReload: (req) => pipeline.reload(req),
    onRestart: onRestart ?? ((req) => pipeline.restart(req)),
    onGetStatus: () => ({
      build_count: buildCount,
      app_pid: appProc?.pid ?? null,
      crashes: crashIndex,
      ...extraStatus(),
    }),
  });

  const initial = readSources();
  const pipeline = createReloadPipeline({
    hot: controlPlane,
    initial: {
      gen: 1,
      path: writeDylib(1, 'ok'),
      bloodDigest: initial.bloodDigest,
      materialsPath: path.join(ws.runDir, 'materials_1.metallib'),
      materialsDigest: initial.materialsDigest,
      hostDigest: initial.hostDigest,
    },
    readSources,
    isAppRunning,
    stopApp: async () => {
      if (!isAppRunning()) return;
      steps.push('stop');
      if (!controlPlane.sendHot('checkpoint')) appProc.kill('SIGTERM');
      await appClosed;
    },
    launchApp,
    buildHost: async (req) => {
      steps.push('host:start');
      const res = await buildHost(req);
      steps.push('host:end');
      return res;
    },
    buildDylib: async ({ gen }) => {
      steps.push(`build:${gen}`);
      buildCount += 1;
      const buildNum = buildCount;
      const { bloodDigest } = readSources();
      if (onBuildStart) onBuildStart({ buildNum, nextGen: gen });
      if (buildDelayMs > 0) await new Promise((r) => setTimeout(r, buildDelayMs));
      const behavior = nextBuildBehavior(buildNum, gen);
      if (behavior === 'compile_failed') {
        return { ok: false, error: 'compile_failed', diagnostics: [{ message: 'type mismatch' }], ms: 1 };
      }
      return { ok: true, path: writeDylib(gen, behavior), bloodDigest, ms: 1 };
    },
    compileMaterials: async () => {
      steps.push('materials');
      return { ok: true, path: path.join(ws.runDir, `materials_${Date.now()}.metallib`), ms: 1 };
    },
    frameReadyTimeoutMs,
  });

  await controlPlane.start();
  const boot = await controlPlane.requestReload({ timeoutMs: 5000 });
  assert.equal(boot.ok, true, `fake app failed to boot: ${JSON.stringify(boot)}`);
  assert.equal(buildCount, 0, 'the first launch shows what was built before it');
  steps.length = 0;

  return {
    controlPlane,
    pipeline,
    steps,
    get session() { return session; },
    getAppPid: () => appProc?.pid ?? null,
    getBuildCount: () => buildCount,
    getHotClosedCount: () => hotClosedCount,
    getLastCrashFile: () => lastCrashFile,
    ctl: (cmd, args = {}, timeoutMs = 4000) => sendCtlRequest({
      sockPath: ws.ctlSock, sessionId: ws.runId, cmd, args, timeoutMs,
    }),
    editUi: (text) => fs.writeFileSync(path.join(ws.srcDir, 'app.blood'), `namespace ravine.app\n// ${text}\n`),
    stop: async () => {
      if (isAppRunning()) {
        appProc.kill('SIGTERM');
        await appClosed;
      }
      await controlPlane.close();
    },
  };
}

// MARK: 1. Hardened session.json validation

test('1. symlinked, hard-linked, 0644, oversized, or escaped run_dir session.json is refused', () => {
  const ws = makeTempWorkspace();
  try {
    const valid = createSessionRecord({
      id: ws.runId,
      kind: 'dev-hot',
      phase: 'ready',
      checkout: ws.checkout,
      run_dir: ws.runDir,
      trace_file: ws.traceFile,
      events_file: ws.eventsFile,
      ctl_sock: ws.ctlSock,
    });
    writeSessionAtomic(ws.sessionPath, valid);

    // Valid 0600 file succeeds.
    const okRead = readSessionHardened(ws.sessionPath, { expectedCheckout: ws.checkout });
    assert.equal(okRead.ok, true);
    assert.equal(okRead.session.id, ws.runId);
    assert.equal(fs.statSync(ws.sessionPath).mode & 0o777, 0o600);

    // 0644 permissions refused.
    fs.chmodSync(ws.sessionPath, 0o644);
    const modeBad = readSessionHardened(ws.sessionPath, { expectedCheckout: ws.checkout });
    assert.equal(modeBad.ok, false);
    assert.equal(modeBad.code, 'unsafe_file');
    fs.chmodSync(ws.sessionPath, 0o600);

    // Hard-linked session.json refused (nlink === 2).
    const hardlink = path.join(ws.devRoot, 'session-hardlink.json');
    fs.linkSync(ws.sessionPath, hardlink);
    const linkBad = readSessionHardened(ws.sessionPath, { expectedCheckout: ws.checkout });
    assert.equal(linkBad.ok, false);
    assert.equal(linkBad.code, 'unsafe_file');
    fs.unlinkSync(hardlink);

    // Symlinked session.json refused (O_NOFOLLOW -> ELOOP).
    const realTarget = path.join(ws.devRoot, 'real-session.json');
    fs.renameSync(ws.sessionPath, realTarget);
    fs.symlinkSync(realTarget, ws.sessionPath);
    const symBad = readSessionHardened(ws.sessionPath, { expectedCheckout: ws.checkout });
    assert.equal(symBad.ok, false);
    assert.equal(symBad.code, 'unsafe_file');
    fs.unlinkSync(ws.sessionPath);

    // Oversized (> 65536 bytes) session.json refused.
    const huge = JSON.stringify({ ...valid, pad: 'x'.repeat(SESSION_MAX_BYTES + 100) });
    fs.writeFileSync(ws.sessionPath, huge, { mode: 0o600 });
    const sizeBad = readSessionHardened(ws.sessionPath, { expectedCheckout: ws.checkout });
    assert.equal(sizeBad.ok, false);
    assert.equal(sizeBad.code, 'unsafe_file');

    // Escaped run_dir outside `<checkout>/ui-blood/.blood-dev/runs` refused.
    const escaped = { ...valid, run_dir: '/private/tmp/outside-runs' };
    writeSessionAtomic(ws.sessionPath, escaped);
    const pathBad = readSessionHardened(ws.sessionPath, { expectedCheckout: ws.checkout });
    assert.equal(pathBad.ok, false);
    assert.equal(pathBad.code, 'unsafe_path');
  } finally {
    ws.cleanup();
  }
});

// MARK: 2. Reused PID reads as dead when ctl.sock does not match id

test('2. reused live PID reads as dead when ctl.sock is missing or serves a different session id', async () => {
  const ws = makeTempWorkspace();
  try {
    // Use our own LIVE process.pid to simulate PID reuse after an orchestrator died!
    const stale = createSessionRecord({
      id: 'session-old-dead',
      kind: 'dev-hot',
      phase: 'ready',
      checkout: ws.checkout,
      orchestrator: { pid: process.pid, script_sha: 'abc' },
      run_dir: ws.runDir,
      ctl_sock: ws.ctlSock,
    });

    // Case A: ctl.sock does not exist -> dead even though orchestrator.pid is alive.
    const missing = await checkSessionAlive(stale, { timeoutMs: 300 });
    assert.equal(missing.alive, false);

    // Case B: ctl.sock exists and answers, but belongs to a DIFFERENT session id -> still dead!
    const otherServer = await startCtlServer({
      sockPath: ws.ctlSock,
      sessionId: 'session-different-id',
      onCommand: () => ({ ok: true }),
    });
    try {
      const mismatch = await checkSessionAlive(stale, { timeoutMs: 500 });
      assert.equal(mismatch.alive, false);

      // Matching session id reads as alive.
      const matching = await checkSessionAlive({ ...stale, id: 'session-different-id' }, { timeoutMs: 500 });
      assert.equal(matching.alive, true);
    } finally {
      await otherServer.close();
    }
  } finally {
    ws.cleanup();
  }
});

// MARK: 3. dump returns exact request-ID matched line (never a stale line)

test('3. dump returns exact request-ID matched line and ignores stale/decoy lines', async () => {
  const ws = makeTempWorkspace();
  // Pre-seed trace.jsonl with stale dump lines before launching!
  fs.writeFileSync(ws.traceFile, [
    JSON.stringify({ event: 'ravine_hot.dump', req: 'old_req_1', stale: true }),
    JSON.stringify({ event: 'ravine_mac.sigusr1', stale: true }),
  ].join('\n') + '\n', { mode: 0o600 });

  const h = await launchHarness(ws, { fakeAppEnv: { FAKE_APP_WRITE_DECOY: '1' } });
  try {
    const reply = await sendCtlRequest({
      sockPath: ws.ctlSock,
      sessionId: ws.runId,
      cmd: 'dump',
      timeoutMs: 2500,
    });
    assert.equal(reply.ok, true, JSON.stringify(reply));
    assert.equal(typeof reply.req, 'string');
    assert.equal(reply.dump.req, reply.req);
    assert.equal(reply.dump.stale, undefined);
    assert.equal(reply.dump.gen, 1);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 4. Half-written trailing trace lines ignored + rotated trace filtering

test('4. half-written trailing trace lines are safely ignored and rotated trace filtering works', () => {
  const ws = makeTempWorkspace();
  try {
    const now = 1_750_000_000_000;
    const rotated = `${ws.eventsFile}.1`;
    fs.writeFileSync(rotated, [
      JSON.stringify({ seq: 1, ts_ms: now - 120_000, cat: 'input', event: 'input.click', ok: true, gen: 1 }),
      JSON.stringify({ seq: 2, ts_ms: now - 90_000, cat: 'store', event: 'store.error', ok: false, error: 'timeout', gen: 1 }),
    ].join('\n') + '\n');
    // Current file ends with an incomplete, half-written JSON line without newline!
    fs.writeFileSync(ws.eventsFile, [
      JSON.stringify({ seq: 3, ts_ms: now - 20_000, cat: 'hot', event: 'hot.frame_ready', ok: true, gen: 2 }),
      JSON.stringify({ seq: 4, ts_ms: now - 5_000, cat: 'focus', event: 'focus.lost', ok: true, gen: 2 }),
      JSON.stringify({ seq: 5, ts_ms: now - 1_000, cat: 'invariants', event: 'invariant.broken', ok: false, gen: 2 }),
      '{"seq":6,"ts_ms":1750000000000,"cat":"hot","truncated":',
    ].join('\n'));

    const single = readJsonlSafe(ws.eventsFile);
    assert.equal(single.records.length, 3);
    assert.equal(single.droppedPartial, 1);

    const rotatedRead = readRotatedTraceEvents(ws.eventsFile);
    assert.equal(rotatedRead.events.length, 5);
    assert.equal(rotatedRead.droppedPartial, 1);
    assert.deepEqual(rotatedRead.events.map((e) => e.seq), [1, 2, 3, 4, 5]);

    assert.deepEqual(
      filterTraceEvents(rotatedRead.events, { failures: true }).map((e) => e.seq),
      [2, 5],
    );
    assert.deepEqual(
      filterTraceEvents(rotatedRead.events, { cat: 'focus,hot' }).map((e) => e.seq),
      [3, 4],
    );
    assert.deepEqual(
      filterTraceEvents(rotatedRead.events, { lastMs: parseDurationMs('30s'), nowMs: now }).map((e) => e.seq),
      [3, 4, 5],
    );
    assert.deepEqual(
      filterTraceEvents(rotatedRead.events, { sinceReload: { sinceGen: 2 }, limit: 2 }).map((e) => e.seq),
      [4, 5],
    );
  } finally {
    ws.cleanup();
  }
});

// MARK: 5. Source-hash reload: already:true, join in-flight, edit during build 1 waits for build 2

test('5. source-hash reload returns already:true when unchanged, joins in-flight, and waits for build 2 if edited mid-build', async () => {
  const ws = makeTempWorkspace();
  let editTriggered = false;
  const h = await launchHarness(ws, {
    buildDelayMs: 120,
    onBuildStart: ({ buildNum }) => {
      if (buildNum === 1 && !editTriggered) {
        editTriggered = true;
        // Simulate developer editing a source file 30ms into build 1!
        setTimeout(() => {
          fs.writeFileSync(path.join(ws.srcDir, 'app.blood'), 'namespace ravine.app\npub const V: i32 = 3\n');
        }, 30);
      }
    },
  });

  try {
    // A. No edit yet -> already: true, 0 builds!
    const r0 = await sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'reload', timeoutMs: 3000 });
    assert.equal(r0.ok, true);
    assert.equal(r0.already, true);
    assert.equal(h.getBuildCount(), 0);

    // B. Edit source file -> trigger two concurrent reload calls; second joins in-flight build,
    //    AND mid-build edit forces build 2 before either resolves!
    fs.writeFileSync(path.join(ws.srcDir, 'app.blood'), 'namespace ravine.app\npub const V: i32 = 2\n');
    const [r1, r2] = await Promise.all([
      sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'reload', timeoutMs: 5000 }),
      new Promise((resolve) => setTimeout(() => {
        resolve(sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'reload', timeoutMs: 5000 }));
      }, 20)),
    ]);

    const finalDigest = computeWatchedSourceDigest(ws.uiBlood).digest;
    assert.equal(r1.ok, true, JSON.stringify(r1));
    assert.equal(r2.ok, true, JSON.stringify(r2));
    assert.equal(r1.already, false);
    assert.equal(r1.digest, finalDigest);
    assert.equal(r2.digest, finalDigest);
    assert.equal(r1.gen, 3);
    assert.equal(h.getBuildCount(), 2);

    // C. Subsequent reload with no further edits returns already: true at gen 3!
    const r3 = await sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'reload', timeoutMs: 3000 });
    assert.equal(r3.ok, true);
    assert.equal(r3.already, true);
    assert.equal(r3.gen, 3);
    assert.equal(h.getBuildCount(), 2);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 6. First-frame crash causes reload to return structured failure

test('6. first-frame crash before frame_ready causes reload to fail with structured crash_file', async () => {
  const ws = makeTempWorkspace();
  const h = await launchHarness(ws, {
    nextBuildBehavior: () => 'crash_before_frame',
  });

  try {
    fs.writeFileSync(path.join(ws.srcDir, 'app.blood'), 'namespace ravine.app\npub const V: i32 = 99\n');
    const reply = await sendCtlRequest({
      sockPath: ws.ctlSock,
      sessionId: ws.runId,
      cmd: 'reload',
      timeoutMs: 4000,
    });
    assert.equal(reply.ok, false);
    assert.equal(reply.error, 'first_frame_crash');
    assert.equal(reply.app, 'crashed');
    assert.equal(reply.exit.code, 139);
    assert.ok(reply.crash_file && fs.existsSync(reply.crash_file), 'crash-1.json must be written');
    const crashDoc = JSON.parse(fs.readFileSync(reply.crash_file, 'utf8'));
    assert.equal(crashDoc.code, 139);
    assert.ok(crashDoc.app_log_tail.some((l) => l.includes('first-frame trap')));
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 7. Wedged app returns structured timeout before deadline (blocked vs wedged)

test('7a. blocked hot loop (answers SIGUSR1) returns loop:blocked before deadline', async () => {
  const ws = makeTempWorkspace();
  const h = await launchHarness(ws, {
    fakeAppEnv: { FAKE_APP_MODE: 'blocked' },
    dumpTimeoutMs: 200,
    probeTimeoutMs: 400,
  });

  try {
    const t0 = Date.now();
    const reply = await sendCtlRequest({
      sockPath: ws.ctlSock,
      sessionId: ws.runId,
      cmd: 'dump',
      timeoutMs: 2500,
    });
    const elapsed = Date.now() - t0;
    assert.equal(reply.ok, false);
    assert.equal(reply.timeout, true);
    assert.equal(reply.loop, 'blocked');
    assert.equal(reply.sigusr1_dump?.event, 'ravine_mac.sigusr1');
    assert.ok(elapsed < 2200, `expected response before deadline, took ${elapsed}ms`);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

test('7b. wedged main thread (ignores dump and SIGUSR1) returns loop:wedged with sample_file before deadline', async () => {
  const ws = makeTempWorkspace();
  const h = await launchHarness(ws, {
    fakeAppEnv: { FAKE_APP_MODE: 'wedged' },
    dumpTimeoutMs: 180,
    probeTimeoutMs: 200,
  });

  try {
    const t0 = Date.now();
    const reply = await sendCtlRequest({
      sockPath: ws.ctlSock,
      sessionId: ws.runId,
      cmd: 'dump',
      timeoutMs: 2500,
    });
    const elapsed = Date.now() - t0;
    assert.equal(reply.ok, false);
    assert.equal(reply.timeout, true);
    assert.equal(reply.loop, 'wedged');
    assert.ok(reply.sample_file && fs.existsSync(reply.sample_file));
    assert.ok(elapsed < 2200, `expected response before deadline, took ${elapsed}ms`);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 8. Agent connecting to ctl.sock NEVER evicts the app's hot.sock

test('8. concurrent ctl.sock agent requests never evict or disrupt hot.sock', async () => {
  const ws = makeTempWorkspace();
  const h = await launchHarness(ws);

  try {
    const cmds = ['ping', 'status', 'dump', 'lint', 'a11y', 'metrics', 'dump', 'lint', 'status', 'metrics'];
    const replies = await Promise.all(
      cmds.map((cmd) => sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd, timeoutMs: 3000 })),
    );
    for (let i = 0; i < cmds.length; i += 1) {
      assert.equal(replies[i].ok, true, `cmd ${cmds[i]} failed: ${JSON.stringify(replies[i])}`);
    }
    assert.equal(h.getHotClosedCount(), 0, 'app hot.sock must never be closed by ctl.sock clients');
    assert.equal(h.controlPlane.getState().hotConnected, true);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 9. Blood diagnostic parser & path remapping

test('9. Blood diagnostic parser extracts locations and remaps .blood-dev/dylib/src/... to ui-blood/src/...', () => {
  const uiBlood = '/Users/dev/repo/ui-blood';
  assert.equal(remapBloodDiagnosticPath('.blood-dev/dylib/src/foo.blood', uiBlood), 'ui-blood/src/foo.blood');
  assert.equal(remapBloodDiagnosticPath(`${uiBlood}/.blood-dev/dylib/src/sub/bar.blood`, uiBlood), 'ui-blood/src/sub/bar.blood');
  assert.equal(remapBloodDiagnosticPath('src/workspace.blood', uiBlood), 'ui-blood/src/workspace.blood');
  assert.equal(remapBloodDiagnosticPath(`${uiBlood}/.blood-dev/host/mac/hot_host.m`, uiBlood), 'ui-blood/mac/hot_host.m');

  const compilerOut = [
    '\x1b[31merror[E0308]\x1b[0m: mismatched types',
    `  --> ${uiBlood}/.blood-dev/dylib/src/foo.blood:42:13`,
    '   |',
    '42 |     let x: i32 = "hi"',
    '[typecheck] rejected cannot_mutate_immutable_borrow at .blood-dev/dylib/src/workspace.blood:118:9: cannot mutate read parameter',
    `${uiBlood}/mac/materials.metal:77:5: error: use of undeclared identifier 'bad'`,
  ].join('\n');

  const diags = parseBloodDiagnostics(compilerOut, { uiBloodDir: uiBlood });
  assert.equal(diags.length, 3);
  assert.deepEqual(diags[0], {
    file: 'ui-blood/src/foo.blood',
    line: 42,
    col: 13,
    code: 'E0308',
    message: 'mismatched types',
  });
  assert.deepEqual(diags[1], {
    file: 'ui-blood/src/workspace.blood',
    line: 118,
    col: 9,
    code: 'cannot_mutate_immutable_borrow',
    message: 'cannot mutate read parameter',
  });
  assert.deepEqual(diags[2], {
    file: 'ui-blood/mac/materials.metal',
    line: 77,
    col: 5,
    code: 'error',
    message: "use of undeclared identifier 'bad'",
  });

  const rewritten = rewriteDiagnosticOutput(compilerOut, uiBlood);
  assert.ok(!rewritten.includes('.blood-dev/dylib/src/'));
  assert.ok(rewritten.includes('ui-blood/src/foo.blood:42:13'));
});

// MARK: 10. .ips crash matcher, crash-<n>.json, data-dir length, run pruning, & dev-ctl CLI

test('10. .ips crash matcher matches exact pid + bundle_id and crash report captures log/trace tails', () => {
  const ws = makeTempWorkspace();
  try {
    const diagDir = path.join(ws.root, 'DiagnosticReports');
    fs.mkdirSync(diagDir, { recursive: true });

    const makeIps = (name, pid, bundleId, sym) => {
      const header = { app_name: 'Ravine', timestamp: '2026-12-29 12:00:00.00 +0000', bundleID: bundleId, incident_id: `INC-${pid}` };
      const body = {
        pid,
        bundleInfo: { CFBundleIdentifier: bundleId },
        exception: { type: 'EXC_BAD_ACCESS', signal: 'SIGSEGV' },
        faultingThread: 0,
        usedImages: [{ name: 'ui_gen2.dylib', path: '/tmp/ui_gen2.dylib' }],
        threads: [{ triggered: true, frames: [{ imageIndex: 0, symbol: sym, symbolLocation: 16, imageOffset: 4096 }] }],
      };
      fs.writeFileSync(path.join(diagDir, name), `${JSON.stringify(header)}\n${JSON.stringify(body)}\n`);
    };

    // Wrong bundle ID with same pid, wrong pid with right bundle ID, and exact match.
    makeIps('wrong-bundle.ips', 4242, 'com.other.app', 'wrong_sym');
    makeIps('wrong-pid.ips', 9999, DEFAULT_DEV_BUNDLE_ID, 'other_pid_sym');
    makeIps('right.ips', 4242, DEFAULT_DEV_BUNDLE_ID, 'ravine_hot_crash_fn');

    const matched = findMatchingIpsCrash({
      pid: 4242,
      bundleId: DEFAULT_DEV_BUNDLE_ID,
      diagnosticReportsDir: diagDir,
    });
    assert.ok(matched);
    assert.equal(matched.pid, 4242);
    assert.equal(matched.bundle_id, DEFAULT_DEV_BUNDLE_ID);
    assert.equal(matched.frames[0].symbol, 'ravine_hot_crash_fn');
    assert.equal(matched.frames[0].image, 'ui_gen2.dylib');

    // Write 60 app.log lines and 70 trace events; crash report must cap at 40 and 50.
    fs.writeFileSync(ws.appLog, Array.from({ length: 60 }, (_, i) => `log line ${i + 1}`).join('\n') + '\n');
    fs.writeFileSync(ws.eventsFile, Array.from({ length: 70 }, (_, i) => JSON.stringify({ seq: i + 1, event: 'tick' })).join('\n') + '\n');

    const { path: crashPath, report } = writeCrashReport({
      runDir: ws.runDir,
      crashIndex: 1,
      pid: 4242,
      bundleId: DEFAULT_DEV_BUNDLE_ID,
      code: null,
      signal: 'SIGSEGV',
      generation: 2,
      uptimeMs: 123,
      appLogPath: ws.appLog,
      eventsFile: ws.eventsFile,
      diagnosticReportsDir: diagDir,
    });
    assert.ok(fs.existsSync(crashPath));
    assert.equal(report.app_log_tail.length, 40);
    assert.equal(report.app_log_tail[0], 'log line 21');
    assert.equal(report.trace_tail.length, 50);
    assert.equal(report.trace_tail[0].seq, 21);
    assert.equal(report.ips.frames[0].symbol, 'ravine_hot_crash_fn');
  } finally {
    ws.cleanup();
  }
});

test('11. helper data dir 79-byte validation, checkout dev dir, and pruneRuns(10)', () => {
  const ws = makeTempWorkspace();
  try {
    const devDir = devDataDirForCheckout(ws.checkout, '/Users/dev');
    assert.match(devDir.dir, /^\/Users\/dev\/\.ravine-dev\/[0-9a-f]{8}$/);
    assert.equal(validateDataDirLength(devDir.dir, { requireHelperSocket: true }).ok, true);

    const tooLong = `/${'a'.repeat(HELPER_DATA_DIR_MAX_BYTES)}`; // 80 bytes
    assert.equal(validateDataDirLength(tooLong, { requireHelperSocket: true }).ok, false);
    assert.equal(validateDataDirLength(tooLong, { requireHelperSocket: false }).ok, true);

    // Create 13 timestamped run folders; pruneRuns keeps 10 newest + excluded current run.
    for (let i = 1; i <= 13; i += 1) {
      const id = `202612${String(i).padStart(2, '0')}-120000-abcdef`;
      fs.mkdirSync(path.join(ws.runsDir, id), { recursive: true });
    }
    const removed = pruneRuns(ws.runsDir, 10, ws.runId);
    assert.ok(removed.length >= 3);
    assert.ok(fs.existsSync(ws.runDir));
  } finally {
    ws.cleanup();
  }
});

function runCtlAsync(checkout, ...args) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [DEV_CTL_MJS, '--checkout', checkout, ...args], {
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d.toString('utf8'); });
    child.stderr.on('data', (d) => { stderr += d.toString('utf8'); });
    const timer = setTimeout(() => {
      try { child.kill('SIGKILL'); } catch {}
    }, 5000);
    timer.unref();
    child.on('close', (status) => {
      clearTimeout(timer);
      resolve({ status, stdout, stderr });
    });
  });
}

test('12. dev-ctl CLI exit codes (0, 2, 3, 4, 5), post-mortem inspection, --traced SIGUSR1 dump, and bundle output', async () => {
  const ws = makeTempWorkspace();
  const runCtl = (...args) => runCtlAsync(ws.checkout, ...args);

  try {
    // Exit 2: usage error.
    const badUsage = await runCtl('bogus-cmd');
    assert.equal(badUsage.status, 2);
    assert.equal(JSON.parse(badUsage.stdout).code, 'usage');

    // Exit 3: no session in checkout.
    const noSess = await runCtl('status');
    assert.equal(noSess.status, 3);
    const noSessJson = JSON.parse(noSess.stdout);
    assert.equal(noSessJson.code, 'no_session');
    assert.ok(Array.isArray(noSessJson.other_worktree_sessions));

    // Start live harness -> status, dump, lint, bundle all exit 0 with single JSON object on stdout.
    const h = await launchHarness(ws);
    try {
      fs.writeFileSync(ws.eventsFile, JSON.stringify({ seq: 1, cat: 'hot', event: 'hot.frame_ready', ok: true, gen: 1 }) + '\n');
      fs.writeFileSync(ws.engineLog, 'engine ready\n');
      writeJsonAtomic(path.join(ws.runDir, 'build-last.json'), { v: 1, kind: 'dylib', ok: true, gen: 1, ms: 42 });

      const st = await runCtl('status');
      assert.equal(st.status, 0, st.stderr);
      assert.equal(JSON.parse(st.stdout).alive, true);

      const dp = await runCtl('dump', '--lint');
      assert.equal(dp.status, 0, dp.stderr);
      const dpJson = JSON.parse(dp.stdout);
      assert.equal(dpJson.ok, true);
      assert.equal(dpJson.dump.req, dpJson.req);
      assert.equal(dpJson.lint.verb, 'lint');

      const bd = await runCtl('bundle');
      assert.equal(bd.status, 0, bd.stderr);
      const bdJson = JSON.parse(bd.stdout);
      assert.equal(bdJson.ok, true);
      for (const f of ['status', 'dump', 'lint', 'trace_tail', 'app_tail', 'engine_tail', 'build_last', 'summary']) {
        assert.ok(bdJson.files[f] && fs.existsSync(bdJson.files[f]), `bundle missing ${f}`);
      }

      // Test `--traced` session-traced.json with ctl_sock: null -> `dump` falls back to SIGUSR1!
      const tracedSessionPath = path.join(ws.devRoot, 'session-traced.json');
      const tracedRunDir = path.join(ws.root, 'traced-run');
      ensurePrivateDir(tracedRunDir);
      const tracedRec = createSessionRecord({
        id: 'ravine-blood-traced-test',
        kind: 'launch-traced',
        phase: 'ready',
        checkout: ws.checkout,
        app: { pid: h.session.app.pid, bundle_id: 'com.amontlabs.ravine.blood', bundle: null },
        engine: { kind: 'none', pid: null, key: null },
        data_dir: path.join(tracedRunDir, 'd'),
        live_data: false,
        run_dir: tracedRunDir,
        trace_file: ws.traceFile,
        events_file: ws.eventsFile,
        app_log: ws.appLog,
        engine_log: null,
        build_log: null,
        dev_log: null,
        ctl_sock: null,
      });
      writeSessionAtomic(tracedSessionPath, tracedRec);

      const trSt = await runCtl('--traced', 'status');
      assert.equal(trSt.status, 0, trSt.stderr);
      assert.equal(JSON.parse(trSt.stdout).alive, true);

      const trDump = await runCtl('--traced', 'dump');
      assert.equal(trDump.status, 0, trDump.stderr);
      const trDumpJson = JSON.parse(trDump.stdout);
      assert.equal(trDumpJson.ok, true);
      assert.equal(trDumpJson.source, 'sigusr1');
      assert.equal(trDumpJson.dump.event, 'ravine_mac.sigusr1');
    } finally {
      await h.stop();
    }

    // Mark session ended -> file commands (status, trace, logs, bundle) STILL exit 0; live commands exit 4!
    const ended = createSessionRecord({
      ...JSON.parse(fs.readFileSync(ws.sessionPath, 'utf8')),
      phase: 'ended',
      ended_at: new Date().toISOString(),
      exit: { code: 0, signal: null },
    });
    writeSessionAtomic(ws.sessionPath, ended);

    assert.equal((await runCtl('status')).status, 0);
    assert.equal(JSON.parse((await runCtl('status')).stdout).alive, false);
    assert.equal((await runCtl('trace', '-n', '10')).status, 0);
    assert.equal((await runCtl('logs', 'app', '-n', '10')).status, 0);
    assert.equal((await runCtl('bundle')).status, 0);
    assert.equal((await runCtl('reload')).status, 4);
    assert.equal((await runCtl('dump')).status, 4);

    // Timeout exit code 5 on wedged app!
    const ws2 = makeTempWorkspace('ravine-dev-ctl-timeout-');
    const h2 = await launchHarness(ws2, {
      fakeAppEnv: { FAKE_APP_MODE: 'blocked' },
      dumpTimeoutMs: 150,
      probeTimeoutMs: 200,
    });
    try {
      const to = await runCtlAsync(ws2.checkout, '--timeout', '1500', 'dump');
      assert.equal(to.status, 5, `expected exit 5 on dump timeout, got ${to.status}: ${to.stdout}`);
      assert.equal(JSON.parse(to.stdout).loop, 'blocked');
    } finally {
      await h2.stop();
      ws2.cleanup();
    }
  } finally {
    ws.cleanup();
  }
});

// MARK: 13. A reload says ok only for a generation that drew a frame

test('13. a failed swap or build never counts as loaded, and the next reload builds again under a new number', async () => {
  const ws = makeTempWorkspace();
  const behaviors = ['swap_failed', 'ok', 'compile_failed', 'ok', 'no_frame', 'ok'];
  const h = await launchHarness(ws, {
    nextBuildBehavior: (buildNum) => behaviors[buildNum - 1],
    frameReadyTimeoutMs: 300,
  });
  const digestOnDisk = () => computeWatchedSourceDigest(ws.uiBlood).digest;

  try {
    const pid = h.getAppPid();
    const digest1 = (await h.ctl('status')).loaded_digest;
    assert.equal(digest1, digestOnDisk());

    // The host refuses the new dylib and keeps generation 1. A second caller hears of the failure too.
    h.editUi('two');
    const [failed, joined] = await Promise.all([h.ctl('reload'), h.ctl('reload')]);
    for (const reply of [failed, joined]) {
      assert.equal(reply.ok, false, JSON.stringify(reply));
      assert.equal(reply.error, 'swap_failed');
    }
    const afterFail = await h.ctl('status');
    assert.equal(afterFail.loaded_digest, digest1);
    assert.equal(afterFail.gen, 1);
    assert.equal(afterFail.dirty, true);

    // Same sources: not `already`, and never the refused path again, which would end the app.
    const builds = h.getBuildCount();
    const retried = await h.ctl('reload');
    assert.equal(retried.ok, true, JSON.stringify(retried));
    assert.equal(retried.already, false);
    assert.equal(h.getBuildCount(), builds + 1);
    assert.equal(retried.gen, builds + 2);
    assert.equal(retried.digest, digestOnDisk());
    assert.equal(h.getAppPid(), pid);
    const digest2 = (await h.ctl('status')).loaded_digest;
    assert.equal(digest2, digestOnDisk());

    // Sources that do not compile leave what is loaded as it was.
    h.editUi('three');
    const broken = await h.ctl('reload');
    assert.equal(broken.ok, false);
    assert.equal(broken.error, 'compile_failed');
    assert.equal((await h.ctl('status')).loaded_digest, digest2);
    assert.equal((await h.ctl('reload')).ok, true);
    assert.equal((await h.ctl('status')).loaded_digest, digestOnDisk());

    // A swap that is confirmed and draws nothing is not loaded.
    h.editUi('four');
    const frameless = await h.ctl('reload');
    assert.equal(frameless.ok, false);
    assert.equal(frameless.timeout, true);
    assert.equal((await h.ctl('status')).loaded_digest, null);
    assert.equal((await h.ctl('reload')).ok, true);
    assert.equal((await h.ctl('status')).dirty, false);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 14. Native host sources

test('14. native host sources are watched, and a reload waits for the host build, the relaunch and its frame', async () => {
  const ws = makeTempWorkspace();
  let finishHost = null;
  let hostResult = { ok: true };
  const h = await launchHarness(ws, {
    fakeAppEnv: { FAKE_APP_FRAME_DELAY_MS: '40' },
    buildHost: () => new Promise((resolve) => { finishHost = () => resolve(hostResult); }),
  });
  const shim = path.join(ws.macDir, 'shell_shim.m');
  const waitForHostBuild = () => until(() => finishHost, 'host build');

  try {
    const before = computeWatchedSourceDigest(ws.uiBlood);
    fs.writeFileSync(path.join(ws.macDir, 'shim_tests.m'), '// tests\n');
    fs.writeFileSync(path.join(ws.macDir, 'notes.txt'), 'notes\n');
    assert.deepEqual(computeWatchedSourceDigest(ws.uiBlood), before);
    for (const header of [
      path.join(ws.uiBlood, 'lib', 'ravine_client.h'),
      path.join(ws.checkout, 'engine', 'include', 'ravine_client.h'),
    ]) {
      const old = computeWatchedSourceDigest(ws.uiBlood);
      fs.mkdirSync(path.dirname(header), { recursive: true });
      fs.writeFileSync(header, '// abi\n');
      assert.notEqual(computeWatchedSourceDigest(ws.uiBlood).hostDigest, old.hostDigest);
      fs.rmSync(header);
    }

    fs.writeFileSync(shim, '// host v2\n');
    const after = computeWatchedSourceDigest(ws.uiBlood);
    assert.notEqual(after.hostDigest, before.hostDigest);
    assert.notEqual(after.digest, before.digest);
    assert.equal(after.bloodDigest, before.bloodDigest);
    assert.equal(after.materialsDigest, before.materialsDigest);

    const oldPid = h.getAppPid();
    let settled = 0;
    const first = h.ctl('reload').finally(() => { settled += 1; });
    await waitForHostBuild();
    const second = h.ctl('reload').finally(() => { settled += 1; });
    await new Promise((r) => setTimeout(r, 120));
    assert.equal(settled, 0, 'no reload may answer while the host builds');
    finishHost();
    for (const reply of await Promise.all([first, second])) {
      assert.equal(reply.ok, true, JSON.stringify(reply));
      assert.equal(reply.already, false);
      assert.equal(reply.digest, after.digest);
    }
    assert.deepEqual(h.steps, ['stop', 'host:start', 'host:end', 'launch:1']);
    assert.notEqual(h.getAppPid(), oldPid);
    assert.equal((await h.ctl('reload')).already, true);
    assert.equal(h.pipeline.getState().hostBuildFailed, false);

    // A host that does not build is said, and tried again without an edit.
    finishHost = null;
    hostResult = { ok: false, diagnostics: [{ message: 'expected ;' }] };
    fs.writeFileSync(shim, '// host v3\n');
    const failing = h.ctl('reload');
    await waitForHostBuild();
    finishHost();
    const failed = await failing;
    assert.equal(failed.ok, false);
    assert.equal(failed.error, 'host_build_failed');
    assert.equal(h.pipeline.getState().hostBuildFailed, true);
    assert.equal((await h.ctl('status')).dirty, true);

    finishHost = null;
    hostResult = { ok: true };
    const retrying = h.ctl('reload');
    await waitForHostBuild();
    finishHost();
    assert.equal((await retrying).ok, true);
    assert.equal(h.pipeline.getState().hostBuildFailed, false);
    assert.equal((await h.ctl('status')).dirty, false);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 15. Restarts

test('15. restart app and restart host launch the last dylib that was built, not the last number given out', async () => {
  const ws = makeTempWorkspace();
  const h = await launchHarness(ws, {
    nextBuildBehavior: (buildNum) => (buildNum === 1 ? 'ok' : 'compile_failed'),
  });

  try {
    h.editUi('good');
    assert.equal((await h.ctl('reload')).gen, 2);
    h.editUi('broken');
    const broken = await h.ctl('reload');
    assert.equal(broken.error, 'compile_failed');
    assert.deepEqual(broken.diagnostics, [{ message: 'type mismatch' }]);
    assert.equal(h.pipeline.getState().buildCount, 3);
    assert.equal(h.pipeline.getState().latestDylibGen, 2);
    assert.equal(h.pipeline.getState().hostBuildFailed, false, 'a UI build that fails is no host failure');

    for (const target of ['app', 'host']) {
      h.steps.length = 0;
      const pid = h.getAppPid();
      const reply = await h.ctl('restart', { target });
      assert.equal(reply.ok, true, JSON.stringify(reply));
      assert.equal(reply.gen, 2);
      assert.notEqual(h.getAppPid(), pid);
      assert.deepEqual(h.steps, target === 'app'
        ? ['stop', 'launch:2']
        : ['stop', 'host:start', 'host:end', 'launch:2']);
    }
    assert.equal((await h.ctl('status')).dirty, true, 'the sources on disk are still not what the app shows');
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

test('16. restarts and reloads asked together take turns, and an engine is current only once it is ready', async () => {
  const ws = makeTempWorkspace();
  const h = await launchHarness(ws, {
    buildHost: async () => {
      await new Promise((r) => setTimeout(r, 80));
      return { ok: true };
    },
  });
  try {
    h.editUi('two');
    const replies = await Promise.all([
      h.pipeline.restart({ target: 'host', timeoutMs: 4000 }),
      h.pipeline.restart({ target: 'app', timeoutMs: 4000 }),
      h.controlPlane.requestReload({ timeoutMs: 4000 }),
      h.pipeline.restart({ target: 'app', timeoutMs: 4000 }),
    ]);
    for (const reply of replies) assert.equal(reply.ok, true, JSON.stringify(reply));
    assert.deepEqual(h.steps, [
      'stop', 'host:start', 'host:end', 'launch:1',
      'stop', 'launch:1',
      'build:2',
      'stop', 'launch:2',
    ]);
  } finally {
    await h.stop();
    ws.cleanup();
  }

  const events = [];
  let ready = null;
  let count = 0;
  const engines = createEngineSupervisor({
    start: async ({ isCancelled }) => {
      count += 1;
      const engine = { n: count };
      events.push(`start:${engine.n}`);
      await new Promise((resolve, reject) => { ready = { resolve, reject }; });
      if (isCancelled()) throw new Error('session is stopping');
      events.push(`ready:${engine.n}`);
      return engine;
    },
    stop: async (engine) => { events.push(`stop:${engine.n}`); },
  });
  const settle = async (how, value) => {
    await until(() => ready, 'engine start');
    const waiting = ready;
    ready = null;
    waiting[how](value);
  };

  const starting = engines.start();
  await new Promise((r) => setTimeout(r, 5));
  assert.equal(engines.current, null);
  assert.equal(engines.state(), 'starting');
  await settle('resolve');
  await starting;
  assert.equal(engines.current.n, 1);

  const [second, third] = [engines.restart(), engines.restart()];
  await settle('resolve');
  await settle('resolve');
  await Promise.all([second, third]);
  assert.deepEqual(events, ['start:1', 'ready:1', 'stop:1', 'start:2', 'ready:2', 'stop:2', 'start:3', 'ready:3']);

  // A restart that fails leaves no engine behind, and the next one starts.
  const failing = engines.restart();
  await settle('reject', new Error('not ready'));
  await assert.rejects(failing, /not ready/);
  assert.equal(engines.current, null);
  assert.equal(engines.state(), 'dead');
  const recovering = engines.restart();
  await settle('resolve');
  const fifth = await recovering;
  assert.equal(engines.noteExit({ n: 1 }, { code: 0 }), false, 'the exit of an engine replaced since is not news');
  assert.equal(engines.current, fifth);
  assert.equal(engines.noteExit(fifth, { code: 1 }), true);
  assert.equal(engines.current, null);

  // A quit waits for the start under way, which then gives up.
  const late = engines.restart();
  const refused = assert.rejects(late, /stopping/);
  await until(() => ready, 'engine start');
  const closing = engines.close();
  await settle('resolve');
  assert.equal(await closing, null);
  await refused;
  await assert.rejects(engines.start(), /stopping/);
});

// MARK: 17. dev-ctl stdout

/** Runs `dev-ctl` into a pipe that is read only after a while, and full by then. */
function runCtlSlowReader(checkout, ...args) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [DEV_CTL_MJS, '--checkout', checkout, ...args], {
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    const chunks = [];
    child.stdout.on('data', (d) => chunks.push(d));
    child.stdout.pause();
    setTimeout(() => child.stdout.resume(), 600);
    child.on('close', (status) => resolve({ status, stdout: Buffer.concat(chunks).toString('utf8') }));
  });
}

test('17. dev-ctl writes a reply over 100 KiB whole into a slow pipe', async () => {
  const ws = makeTempWorkspace();
  const notes = Array.from({ length: 2000 }, (_, i) => `note ${i} ${'x'.repeat(80)}`);
  const h = await launchHarness(ws, { extraStatus: () => ({ notes }) });
  try {
    const lines = Array.from({ length: 4000 }, (_, i) => `line ${i} ${'y'.repeat(60)}`);
    fs.writeFileSync(ws.appLog, `${lines.join('\n')}\n`);

    const [status, logs] = await Promise.all([
      runCtlSlowReader(ws.checkout, 'status'),
      runCtlSlowReader(ws.checkout, 'logs', 'app', '-n', '4000'),
    ]);
    assert.equal(status.status, 0);
    assert.ok(status.stdout.length > 100 * 1024);
    assert.deepEqual(JSON.parse(status.stdout).notes, notes);
    assert.equal(logs.status, 0);
    assert.ok(logs.stdout.length > 100 * 1024);
    assert.deepEqual(JSON.parse(logs.stdout).lines, lines);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 18. trace --since-reload

test('18. trace --since-reload begins where the last swap or launch began, before its first frame', async () => {
  const ws = makeTempWorkspace();
  const h = await launchHarness(ws, {
    fakeAppEnv: { FAKE_APP_EVENTS_FILE: ws.eventsFile, FAKE_APP_FRAME_DELAY_MS: '60' },
  });
  const sinceReload = async () => {
    const res = await runCtlAsync(ws.checkout, 'trace', '--since-reload');
    assert.equal(res.status, 0, res.stderr);
    return JSON.parse(res.stdout).events.map((ev) => `${ev.event} ${ev.gen}`);
  };

  try {
    assert.deepEqual(await sinceReload(), ['hot.start 1', 'hot.frame_ready 1']);

    h.editUi('two');
    assert.equal((await h.ctl('reload')).ok, true);
    assert.deepEqual(await sinceReload(), ['hot.swap 2', 'hot.frame_ready 2']);

    assert.equal((await h.ctl('restart', { target: 'app' })).ok, true);
    assert.deepEqual(await sinceReload(), ['hot.start 2', 'hot.frame_ready 2']);
    const status = await h.ctl('status');
    const events = readJsonlSafe(ws.eventsFile).records;
    assert.equal(events.length, 6);
    assert.ok(status.last_reload_started_at_ms <= events[4].ts_ms, 'taken before the new process records anything');
    assert.ok(status.last_reload_started_at_ms < status.last_reload_at_ms);
    await h.stop();

    // The session file keeps the time for after the end.
    writeSessionAtomic(ws.sessionPath, { ...h.session, phase: 'ended', ended_at: new Date().toISOString() });
    assert.deepEqual(await sinceReload(), ['hot.start 2', 'hot.frame_ready 2']);

    // Without a time, the last start is found by its place: `seq` begins again in each process.
    writeSessionAtomic(ws.sessionPath, { ...h.session, phase: 'ended', last_reload_started_at_ms: null });
    fs.writeFileSync(ws.eventsFile, [
      { seq: 900, event: 'hot.start', gen: 1 },
      { seq: 1, event: 'hot.start', gen: 2 },
      { seq: 2, event: 'store.load', gen: 2 },
    ].map((ev) => JSON.stringify(ev)).join('\n') + '\n');
    assert.deepEqual(await sinceReload(), ['hot.start 2', 'store.load 2']);
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 19. ctl.sock close

test('19. closing ctl.sock ends a client that says nothing at once', async () => {
  const ws = makeTempWorkspace();
  const server = await startCtlServer({ sockPath: ws.ctlSock, sessionId: ws.runId, onCommand: () => ({ ok: true }) });
  const silent = net.createConnection(ws.ctlSock);
  silent.on('error', () => {});
  try {
    await new Promise((resolve) => silent.once('connect', resolve));
    // An answered request proves the server has taken the connection made before it.
    await sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'ping' });

    let isClosed = false;
    void server.close().then(() => { isClosed = true; });
    // Well under the 5 s after which the server gives up on a request that does not come.
    await until(() => isClosed && silent.destroyed, 'close', 1000);
    assert.equal(fs.existsSync(ws.ctlSock), false);
  } finally {
    silent.destroy();
    ws.cleanup();
  }
});

// MARK: 20. Log paths

test('20. logs reads only regular files inside the run folder', async () => {
  const ws = makeTempWorkspace();
  const secret = 'do-not-print-me';
  const outside = path.join(ws.root, 'outside');
  fs.mkdirSync(outside);
  fs.writeFileSync(path.join(outside, 'secret.log'), `${secret}\n`);
  fs.writeFileSync(path.join(ws.runDir, 'real.log'), 'one\ntwo\n');
  fs.symlinkSync(path.join(outside, 'secret.log'), path.join(ws.runDir, 'link-out.log'));
  fs.symlinkSync(path.join(ws.runDir, 'real.log'), path.join(ws.runDir, 'link-in.log'));
  fs.symlinkSync(outside, path.join(ws.runDir, 'dir'));

  try {
    const paths = {
      app_log: path.join(ws.runDir, 'link-out.log'),
      engine_log: path.join(ws.runDir, 'link-in.log'),
      build_log: path.join(ws.runDir, 'dir', 'secret.log'),
      dev_log: path.join(ws.runDir, '..', '..', '..', '..', '..', 'outside', 'secret.log'),
    };
    const session = createSessionRecord({
      id: ws.runId, kind: 'dev-hot', phase: 'ended', checkout: ws.checkout, run_dir: ws.runDir, ...paths,
    });
    writeSessionAtomic(ws.sessionPath, session);
    for (const target of ['app', 'engine', 'build', 'dev']) {
      const res = await runCtlAsync(ws.checkout, 'logs', target);
      assert.equal(res.status, 1, `${target}: ${res.stdout}`);
      assert.equal(JSON.parse(res.stdout).code, 'unsafe_path');
      assert.ok(!res.stdout.includes(secret) && !res.stderr.includes(secret));
    }

    // A bundle reads the same logs, under the same rule.
    const bundle = await runCtlAsync(ws.checkout, 'bundle');
    assert.equal(bundle.status, 0, bundle.stderr);
    const { files } = JSON.parse(bundle.stdout);
    for (const file of Object.values(files).flat()) assert.ok(!fs.readFileSync(file, 'utf8').includes(secret), file);

    writeSessionAtomic(ws.sessionPath, { ...session, app_log: path.join(ws.runDir, 'real.log') });
    const good = JSON.parse((await runCtlAsync(ws.checkout, 'logs', 'app', '-n', '1')).stdout);
    assert.deepEqual([good.total_lines, good.lines], [2, ['two']]);
    assert.equal(tailRunLog(path.join(ws.runDir, 'none.log'), ws.runDir).exists, false);
    assert.equal(tailRunLog(ws.runDir, ws.runDir).code, 'unsafe_path');
  } finally {
    ws.cleanup();
  }
});

// MARK: 21. VM shutdown

/** An engine as `ravine --json computers` shows it: a stop is accepted at once and done `stopAfterMs` later. */
function fakeEngineCli(computers) {
  const calls = [];
  const rows = computers.map((c, i) => ({ host: 'local', id: i + 1, op: null, ...c }));
  const runCli = async (args) => {
    calls.push(args.filter((a) => a !== '--json').join(' '));
    if (args.includes('list')) {
      const shown = rows.map(({ stopAfterMs, refusals, endsAs, ...row }) => JSON.stringify(row));
      return { ok: true, stdout: `${shown.join('\n')}\n`, stderr: '' };
    }
    const row = rows.find((r) => String(r.id) === args.at(-1));
    if (row.refusals > 0) {
      row.refusals -= 1;
      return { ok: false, stdout: '', stderr: '{"error":"operation_under_way"}\n' };
    }
    row.state = 'stopping';
    row.op = 7;
    if (Number.isFinite(row.stopAfterMs)) {
      setTimeout(() => {
        row.state = row.endsAs ?? 'stopped';
        row.op = null;
      }, row.stopAfterMs);
    }
    return { ok: true, stdout: '{"kind":"op","id":7}\n', stderr: '' };
  };
  return { runCli, rows, calls };
}

test('21. a quit says a computer is stopped only once the engine does, and names each one that is not', async () => {
  const say = [];
  const warned = [];
  const opts = { log: (m) => say.push(m), warn: (m) => warned.push(m), pollMs: 5 };

  const good = fakeEngineCli([
    { name: 'slow', state: 'running', stopAfterMs: 120 },
    { name: 'booting', state: 'starting', stopAfterMs: 20, refusals: 2 },
    { name: 'already', state: 'stopping', stopAfterMs: 0 },
    { name: 'off', state: 'stopped' },
    { name: 'elsewhere', state: 'running', host: 'linux' },
  ]);
  setTimeout(() => { good.rows[2].state = 'stopped'; }, 30);
  const done = await stopComputersAndConfirm({ runCli: good.runCli, timeoutMs: 3000, ...opts });
  assert.equal(done.ok, true, JSON.stringify(done));
  assert.deepEqual([...done.stopped].sort(), ['already', 'booting', 'slow']);
  assert.equal(good.rows[0].state, 'stopped');
  assert.equal(good.rows[4].state, 'running', 'a computer of another host is not this session\'s to stop');
  assert.deepEqual(good.calls.filter((c) => c.startsWith('computers stop')).sort(),
    ['computers stop 1', 'computers stop 2', 'computers stop 2', 'computers stop 2']);
  assert.deepEqual(warned, []);

  const bad = fakeEngineCli([
    { name: 'hung', state: 'running' },
    { name: 'back', state: 'running', stopAfterMs: 10, endsAs: 'running' },
  ]);
  say.length = 0;
  const failed = await stopComputersAndConfirm({ runCli: bad.runCli, timeoutMs: 200, ...opts });
  assert.equal(failed.ok, false);
  assert.deepEqual(failed.failed.map((f) => f.name).sort(), ['back', 'hung']);
  assert.ok(!say.some((m) => m.startsWith('stopped computer')), say.join('\n'));
  assert.ok(warned.some((m) => m.includes('hung') && m.includes('stopping')), warned.join('\n'));

  warned.length = 0;
  const gone = await stopComputersAndConfirm({
    runCli: async () => ({ ok: false, stdout: '', stderr: '{"error":"engine_unreachable"}' }), ...opts,
  });
  assert.deepEqual([gone.ok, gone.listed], [false, false]);
  assert.match(warned.join('\n'), /engine_unreachable.*may still be running/);
});

// MARK: 22. Stale engines

test('22. an engine left on a dev data folder is stopped, forced only when its computers run, and waited for', async () => {
  const ws = makeTempWorkspace();
  const dataDir = path.join(ws.root, 'd');
  const sock = path.join(dataDir, 'run', 'engine.sock');
  fs.mkdirSync(path.dirname(sock), { recursive: true });
  const listen = async () => {
    const server = net.createServer((c) => c.destroy());
    await new Promise((resolve) => server.listen(sock, resolve));
    return server;
  };

  try {
    let server = await listen();
    let isHeld = true;
    const calls = [];
    const runCli = async (args) => {
      calls.push(args.join(' '));
      if (!args.includes('--force')) return { ok: false, stdout: '', stderr: '{"error":"computer_running"}\n' };
      setTimeout(() => server.close(), 40);
      setTimeout(() => { isHeld = false; }, 120);
      return { ok: true, stdout: '{"kind":"ok"}\n', stderr: '' };
    };
    const stopped = await stopStaleEngine({
      runCli, dataDir, timeoutMs: 3000, pollMs: 5, findEngines: () => (isHeld ? [4242] : []),
    });
    assert.deepEqual(stopped, { ok: true, forced: true });
    assert.equal(isHeld, false, 'the folder is free only when the process has ended');
    assert.deepEqual(calls, ['--json engine stop', '--json engine stop --force']);

    server = await listen();
    const held = await stopStaleEngine({
      runCli: async () => ({ ok: true, stdout: '', stderr: '' }), dataDir, timeoutMs: 120, pollMs: 5, findEngines: () => [4242],
    });
    assert.equal(held.ok, false);
    assert.match(held.error, /still holds/);
    await new Promise((resolve) => server.close(resolve));

    const refused = await stopStaleEngine({
      runCli: async () => ({ ok: false, stdout: '', stderr: '{"error":"engine_unreachable"}' }), dataDir, timeoutMs: 120, findEngines: () => [],
    });
    assert.equal(refused.ok, false);
    assert.match(refused.error, /engine_unreachable/);

    const ps = [
      `  101 /opt/app/ravine-engine --data ${dataDir} --driver helper`,
      `  102 /opt/app/ravine-engine --data ${dataDir}2 --driver helper`,
      `  103 vim /notes/ravine-engine --data ${dataDir}`,
      `  104 /opt/app/ravine-helper --data ${dataDir} --id 3`,
    ].join('\n');
    assert.deepEqual(findDataDirProcesses('ravine-engine', dataDir, ps), [101]);
    assert.deepEqual(findDataDirProcesses('ravine-helper', dataDir, ps), [104]);
  } finally {
    ws.cleanup();
  }
});

// MARK: 23. Starting sessions & dump budget

test('23. a session that is still starting is not post-mortem, and a default dump leaves sample its 2.5 s', async () => {
  const ws = makeTempWorkspace();
  const session = createSessionRecord({
    id: ws.runId, kind: 'dev-hot', phase: 'starting', checkout: ws.checkout, run_dir: ws.runDir, ctl_sock: ws.ctlSock,
  });
  try {
    writeSessionAtomic(ws.sessionPath, session);
    const starting = JSON.parse((await runCtlAsync(ws.checkout, 'status')).stdout);
    assert.deepEqual([starting.alive, starting.starting, starting.post_mortem], [false, true, false]);
    const reload = await runCtlAsync(ws.checkout, 'reload');
    assert.equal(reload.status, 4);
    assert.equal(JSON.parse(reload.stdout).code, 'session_starting');

    // The same file from an orchestrator that is gone.
    const gone = spawn('/usr/bin/true');
    await new Promise((resolve) => gone.once('close', resolve));
    writeSessionAtomic(ws.sessionPath, { ...session, orchestrator: { ...session.orchestrator, pid: gone.pid } });
    const dead = JSON.parse((await runCtlAsync(ws.checkout, 'status')).stdout);
    assert.deepEqual([dead.alive, dead.starting, dead.post_mortem], [false, false, true]);

    let budget = 0;
    const h = await launchHarness(ws, {
      fakeAppEnv: { FAKE_APP_MODE: 'wedged' },
      dumpTimeoutMs: 1500,
      probeTimeoutMs: 600,
      captureSample: async (_pid, _out, ms) => {
        budget = ms;
        return { ok: false, path: null };
      },
    });
    try {
      assert.equal((await h.controlPlane.requestDump()).loop, 'wedged');
      assert.equal(budget, 2500);
    } finally {
      await h.stop();
    }
  } finally {
    ws.cleanup();
  }
});

// MARK: 24. launch-traced.sh

test('24. launch-traced.sh names the events file after the trace file, and says what it started even with no session file', {
  skip: process.platform !== 'darwin' && 'the script starts a macOS app',
}, async () => {
  const ws = makeTempWorkspace('rvlt-');
  const scripts = path.join(ws.uiBlood, 'Scripts');
  const macos = path.join(ws.uiBlood, 'dist', 'RavineBlood.app', 'Contents', 'MacOS');
  fs.mkdirSync(path.join(scripts, 'lib'), { recursive: true });
  fs.mkdirSync(macos, { recursive: true });
  fs.copyFileSync(LAUNCH_TRACED_SH, path.join(scripts, 'launch-traced.sh'));
  fs.copyFileSync(path.join(HERE, 'dev-session.mjs'), path.join(scripts, 'lib', 'dev-session.mjs'));
  fs.writeFileSync(path.join(macos, 'Ravine'), '#!/bin/sh\nexec /bin/sleep 60\n', { mode: 0o755 });

  const launch = (...args) => new Promise((resolve) => {
    const child = spawn('/bin/bash', [path.join(scripts, 'launch-traced.sh'), '--no-build', ...args], {
      stdio: ['ignore', 'pipe', 'pipe'],
      env: { ...process.env, ATELIER_TMP: ws.root, NODE: process.execPath },
    });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d; });
    child.stderr.on('data', (d) => { stderr += d; });
    child.on('close', (status) => {
      const out = Object.fromEntries(stdout.trim().split('\n').map((l) => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
      if (Number(out.app_pid) > 0) {
        try { process.kill(Number(out.app_pid), 'SIGKILL'); } catch {}
      }
      resolve({ status, out, stderr });
    });
  });

  try {
    for (const [traceFile, eventsFile] of [['one.jsonl', 'one.events.jsonl'], ['two.log', 'two.log.events.jsonl']]) {
      const run = await launch('--trace-file', path.join(ws.root, traceFile));
      assert.equal(run.status, 0, run.stderr);
      assert.equal(run.out.events_file, path.join(ws.root, eventsFile));
      const traced = readSessionHardened(run.out.session_file, { expectedKind: 'launch-traced' });
      assert.equal(traced.ok, true, traced.error);
      assert.equal(traced.session.events_file, run.out.events_file);
      assert.equal(traced.session.app.pid, Number(run.out.app_pid));
    }

    // Nothing can be written where a file stands in the folder's place.
    fs.rmSync(ws.devRoot, { recursive: true, force: true });
    fs.writeFileSync(ws.devRoot, '');
    const run = await launch();
    assert.equal(run.status, 0, run.stderr);
    assert.ok(Number(run.out.app_pid) > 0);
    assert.ok(run.out.stop_cmd && run.out.cleanup_cmd);
    assert.match(run.stderr, /warning: could not write/);
  } finally {
    ws.cleanup();
  }
});

// MARK: 25. Invariant recovery events are not failures

test('25. isFailureEvent counts broken invariants as failures and invariant.clear recoveries as non-failures', () => {
  assert.equal(isFailureEvent({ cat: 'invariants', event: 'invariant.broken', kind: 'slow_turn', broken: true }), true);
  assert.equal(isFailureEvent({ cat: 'invariants', event: 'invariant.broken', name: 'native_orphan', broken: true }), true);
  assert.equal(isFailureEvent({ cat: 'invariants', event: 'invariant.clear', kind: 'slow_turn', broken: false }), false);
  assert.equal(isFailureEvent({ cat: 'invariants', event: 'invariant.clear', name: 'native_orphan', broken: false }), false);
  assert.equal(isFailureEvent({ cat: 'invariants', event: 'invariant.clear' }), false);
  assert.equal(isFailureEvent({ cat: 'invariants', event: 'native_orphan', broken: false }), false);
  assert.equal(isFailureEvent({ cat: 'invariants', event: 'focus_never_came' }), true);
  assert.equal(isFailureEvent({ cat: 'store', event: 'action.ended', ok: false }), true);
  assert.equal(isFailureEvent({ cat: 'hot', event: 'hot.frame_ready', ok: true }), false);
});

// MARK: 26. Async .ips crash backfill & lazy backfill

test('26. delayed macOS .ips crash reports are backfilled asynchronously and lazily on read', async () => {
  const ws = makeTempWorkspace();
  const diagDir = path.join(ws.root, 'DiagnosticReports');
  fs.mkdirSync(diagDir, { recursive: true });
  try {
    const written = writeCrashReport({
      runDir: ws.runDir,
      crashIndex: 1,
      pid: 77777,
      bundleId: DEFAULT_DEV_BUNDLE_ID,
      code: null,
      signal: 'SIGSEGV',
      generation: 2,
      uptimeMs: 1200,
      appLogPath: ws.appLog,
      eventsFile: ws.eventsFile,
      diagnosticReportsDir: diagDir,
      sinceMs: Date.now() - 2000,
    });
    assert.equal(written.report.ips, null);

    let matched = null;
    const handle = scheduleCrashIpsBackfill({
      crashPath: written.path,
      diagnosticReportsDir: diagDir,
      maxWaitMs: 1500,
      pollMs: 25,
      onMatched: (ips) => { matched = ips; },
    });

    // Simulate ReportCrash writing the .ips file 80ms after process exit.
    await new Promise((r) => setTimeout(r, 80));
    const ipsFile = path.join(diagDir, 'RavineBloodDev-2026-12-29-235500.ips');
    const hdr = JSON.stringify({ app_name: 'RavineBloodDev', bug_type: '309', bundleID: DEFAULT_DEV_BUNDLE_ID });
    const body = JSON.stringify({
      pid: 77777,
      bundleInfo: { CFBundleIdentifier: DEFAULT_DEV_BUNDLE_ID },
      procName: 'RavineBloodDev',
      exception: { type: 'EXC_BAD_ACCESS', signal: 'SIGSEGV' },
      termination: { indicator: 'Segmentation fault: 11' },
      faultingThread: 0,
      usedImages: [{ name: 'Ravine' }],
      threads: [{ frames: [{ imageIndex: 0, symbol: 'boom', imageOffset: 16 }] }],
    });
    fs.writeFileSync(ipsFile, `${hdr}\n${body}\n`);

    await until(() => matched !== null, 'delayed .ips backfill', 1500);
    handle.cancel();
    assert.equal(matched.ips_path, ipsFile);
    const reloaded = JSON.parse(fs.readFileSync(written.path, 'utf8'));
    assert.equal(reloaded.ips?.ips_path, ipsFile);
    assert.equal(reloaded.ips?.exception?.signal, 'SIGSEGV');

    // Lazy backfill also fills a crash file that had no background watcher.
    const written2 = writeCrashReport({
      runDir: ws.runDir,
      crashIndex: 2,
      pid: 88888,
      bundleId: DEFAULT_DEV_BUNDLE_ID,
      signal: 'SIGABRT',
      diagnosticReportsDir: diagDir,
    });
    assert.equal(written2.report.ips, null);
    const ipsFile2 = path.join(diagDir, 'RavineBloodDev-2026-12-29-235501.ips');
    fs.writeFileSync(ipsFile2, `${hdr}\n${JSON.stringify({
      pid: 88888,
      bundleInfo: { CFBundleIdentifier: DEFAULT_DEV_BUNDLE_ID },
      exception: { type: 'EXC_CRASH', signal: 'SIGABRT' },
      faultingThread: 0,
      usedImages: [{ name: 'Ravine' }],
      threads: [{ frames: [{ imageIndex: 0, symbol: 'abort', imageOffset: 4 }] }],
    })}\n`);
    const lazy = backfillCrashIps(written2.path, { diagnosticReportsDir: diagDir });
    assert.equal(lazy.ok, true);
    assert.equal(lazy.updated, true);
    assert.equal(lazy.ips?.ips_path, ipsFile2);
  } finally {
    ws.cleanup();
  }
});

// MARK: 27. Successful reload has no error field, and reverting a broken .m clears host_build_failed

test('27. successful reload never carries error:reload_failed, and reverting .m after restart clears host_build_failed', async () => {
  const ws = makeTempWorkspace();
  const hostFile = path.join(ws.uiBlood, 'mac', 'shell_shim.m');
  fs.mkdirSync(path.dirname(hostFile), { recursive: true });
  fs.writeFileSync(hostFile, '// good host\n');
  let hostOk = true;
  const h = await launchHarness(ws, {
    buildHost: async () => (hostOk ? { ok: true, ms: 5 } : { ok: false, error: 'host_build_failed', diagnostics: [] }),
    extraStatus: () => ({ host_build_failed: h.pipeline.getState().hostBuildFailed }),
  });
  try {
    // Real UI edit reload must return ok:true with NO error property.
    fs.writeFileSync(path.join(ws.uiBlood, 'src', 'app.blood'), 'pub fn main() { /* v2 */ }\n');
    const r1 = await sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'reload' });
    assert.equal(r1.ok, true, JSON.stringify(r1));
    assert.equal('error' in r1, false, `unexpected error field on ok reload: ${JSON.stringify(r1)}`);

    // Break .m -> reload fails and sets host_build_failed=true.
    hostOk = false;
    fs.writeFileSync(hostFile, '// broken host\n');
    const rFail = await sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'reload' });
    assert.equal(rFail.ok, false);
    assert.equal(h.pipeline.getState().hostBuildFailed, true);

    // Restart app on old host, then revert .m back to the running host source -> reload converges and clears host_build_failed.
    const restarted = await sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'restart', target: 'app' });
    assert.equal(restarted.ok, true, JSON.stringify(restarted));
    hostOk = true;
    fs.writeFileSync(hostFile, '// good host\n');
    const rRevert = await sendCtlRequest({ sockPath: ws.ctlSock, sessionId: ws.runId, cmd: 'reload' });
    assert.equal(rRevert.ok, true, JSON.stringify(rRevert));
    assert.equal(rRevert.already, true);
    assert.equal('error' in rRevert, false);
    assert.equal(h.pipeline.getState().hostBuildFailed, false, 'host_build_failed must clear once sources match running host');
  } finally {
    await h.stop();
    ws.cleanup();
  }
});

// MARK: 28. Symlinked trace events refused by trace and withheld with warning by bundle

test('28. dev-ctl trace refuses symlinked events_file and bundle withholds content with warning', async () => {
  const ws = makeTempWorkspace();
  try {
    const outside = path.join(ws.root, 'outside-trace.jsonl');
    const secret = 'TOP_SECRET_TRACE_SENTINEL_28';
    fs.writeFileSync(outside, `${JSON.stringify({ seq: 1, ts_ms: Date.now(), cat: 'store', event: secret })}\n`);
    const linkEvents = path.join(ws.runDir, 'events-link.jsonl');
    fs.symlinkSync(outside, linkEvents);

    const session = createSessionRecord({
      id: ws.runId,
      kind: 'dev-hot',
      phase: 'ended',
      checkout: ws.checkout,
      run_dir: ws.runDir,
      trace_file: ws.traceFile,
      events_file: linkEvents,
      app_log: ws.appLog,
      engine_log: ws.engineLog,
    });
    writeSessionAtomic(ws.sessionPath, session);

    const tr = await runCtlAsync(ws.checkout, 'trace');
    assert.equal(tr.status, 1, tr.stdout);
    const trJson = JSON.parse(tr.stdout);
    assert.equal(trJson.ok, false);
    assert.equal(trJson.code, 'unsafe_path');
    assert.ok(!tr.stdout.includes(secret) && !tr.stderr.includes(secret));

    const b = await runCtlAsync(ws.checkout, 'bundle');
    assert.equal(b.status, 0, b.stderr);
    const bJson = JSON.parse(b.stdout);
    assert.ok(Array.isArray(bJson.warnings) && bJson.warnings.some((w) => w.includes('events_file')), JSON.stringify(bJson));
    for (const file of Object.values(bJson.files).flat()) {
      assert.ok(!fs.readFileSync(file, 'utf8').includes(secret), file);
    }
  } finally {
    ws.cleanup();
  }
});
