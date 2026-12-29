import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  DEFAULT_DEV_BUNDLE_ID,
  HELPER_DATA_DIR_MAX_BYTES,
  SESSION_MAX_BYTES,
  checkSessionAlive,
  computeWatchedSourceDigest,
  createHotControlPlane,
  createSessionRecord,
  devDataDirForCheckout,
  ensurePrivateDir,
  filterTraceEvents,
  findMatchingIpsCrash,
  makeRunId,
  parseBloodDiagnostics,
  parseDurationMs,
  pruneRuns,
  readJsonlSafe,
  readRotatedTraceEvents,
  readSessionHardened,
  remapBloodDiagnosticPath,
  rewriteDiagnosticOutput,
  sendCtlRequest,
  startCtlServer,
  validateDataDirLength,
  writeCrashReport,
  writeJsonAtomic,
  writeSessionAtomic,
} from './dev-session.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const DEV_CTL_MJS = path.resolve(HERE, '..', 'dev-ctl.mjs');

// ~60-line fake app speaking the exact `hot.sock` protocol (`reload`, `materials`, `checkpoint`,
// `dump <req>`, `query <req> <verb>`, `[ravine-hot] frame_ready gen=N`,
// `[ravine-hot] dump_confirmed req=...`, `[ravine-hot] query_reply ...`) + SIGUSR1 handler.
const FAKE_APP_SOURCE = `
import fs from 'node:fs';
import net from 'node:net';

const sockPath = process.env.RAVINE_HOT_CTL_SOCK;
const traceFile = process.env.RAVINE_TRACE_FILE;
const mode = process.env.FAKE_APP_MODE || 'normal';
let gen = Number.parseInt(process.env.FAKE_APP_GEN || '1', 10);
let dumpSeq = 0;

process.on('SIGUSR1', () => {
  if (mode === 'wedged') return;
  fs.appendFileSync(traceFile, JSON.stringify({ event: 'ravine_mac.sigusr1', pid: process.pid, gen }) + '\\n');
});

const client = net.createConnection(sockPath, () => {
  process.stderr.write('[ravine-hot] started gen=' + gen + ' path=initial\\n');
  process.stderr.write('[ravine-hot] frame_ready gen=' + gen + '\\n');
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
      if (spec.behavior === 'swap_failed') {
        process.stderr.write('[ravine-hot] swap_failed path=' + target + ' fallback_gen=' + gen + '\\n');
        continue;
      }
      process.stderr.write('[ravine-hot] swap_confirmed gen=' + nextGen + ' path=' + target + '\\n');
      if (spec.behavior === 'crash_before_frame') {
        process.stderr.write('fatal: first-frame trap in gen ' + nextGen + '\\n');
        process.exit(139);
      }
      gen = nextGen;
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
    onBuildStart = null,
  } = opts;

  let gen = 1;
  let buildCount = 0;
  let appProc = null;
  let appCrashed = false;
  let lastCrashFile = null;
  let lastExit = null;
  let crashIndex = 0;
  let hotClosedCount = 0;

  const controlPlane = createHotControlPlane({
    sessionId: ws.runId,
    hotSockPath: ws.hotSock,
    ctlSockPath: ws.ctlSock,
    runDir: ws.runDir,
    traceFile: ws.traceFile,
    eventsFile: ws.eventsFile,
    getSourceDigest: () => computeWatchedSourceDigest(ws.uiBlood).digest,
    getAppState: () => ({
      alive: Boolean(appProc && appProc.exitCode === null && appProc.signalCode === null),
      pid: appProc?.pid ?? null,
      crashed: appCrashed,
      lastCrashFile,
      lastExit,
    }),
    captureSample,
    dumpTimeoutMs,
    probeTimeoutMs,
    queryTimeoutMs,
    buildAndReload: async ({ targetDigest, timeoutMs, waitForFrameReady, markSwapSent, sendHot }) => {
      buildCount += 1;
      const thisBuild = buildCount;
      gen += 1;
      const nextGen = gen;
      if (onBuildStart) onBuildStart({ buildNum: thisBuild, nextGen, targetDigest });
      if (buildDelayMs > 0) {
        await new Promise((r) => setTimeout(r, buildDelayMs));
      }
      const dylibFile = path.join(ws.runDir, `ui_gen${nextGen}.dylib`);
      const behavior = nextBuildBehavior(thisBuild, nextGen);
      fs.writeFileSync(dylibFile, JSON.stringify({ gen: nextGen, behavior }), 'utf8');

      const frameWait = waitForFrameReady(nextGen, Math.min(timeoutMs, 3000));
      markSwapSent(nextGen);
      sendHot(`reload ${dylibFile}`);
      const ready = await frameWait;
      if (!ready.ok) return { ...ready, gen: nextGen, digest: targetDigest };
      return { ok: true, gen: nextGen, digest: targetDigest, build_num: thisBuild };
    },
    onGetStatus: () => ({
      build_count: buildCount,
      app_pid: appProc?.pid ?? null,
      crashes: crashIndex,
    }),
  });

  await controlPlane.start();
  const initialDigest = computeWatchedSourceDigest(ws.uiBlood).digest;
  controlPlane.setLoadedState({ gen: 1, digest: initialDigest, frameReady: false });

  fs.writeFileSync(ws.appLog, '', { mode: 0o600 });
  const startWait = controlPlane.waitForFrameReady(1, 3000);
  appProc = spawn(process.execPath, [ws.fakeAppPath], {
    stdio: ['ignore', 'pipe', 'pipe'],
    env: {
      ...process.env,
      RAVINE_HOT_CTL_SOCK: ws.hotSock,
      RAVINE_TRACE_FILE: ws.traceFile,
      FAKE_APP_GEN: '1',
      ...fakeAppEnv,
    },
  });

  let stderrBuf = '';
  appProc.stderr.on('data', (chunk) => {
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
  appProc.on('close', (code, signal) => {
    if (stderrBuf) {
      controlPlane.handleAppStderrLine(stderrBuf.replace(/\r$/, ''));
      stderrBuf = '';
    }
    lastExit = { code, signal };
    if (code !== 0 && signal !== 'SIGTERM' && signal !== 'SIGKILL') {
      appCrashed = true;
      crashIndex += 1;
      const written = writeCrashReport({
        runDir: ws.runDir,
        crashIndex,
        pid: appProc.pid,
        code,
        signal,
        generation: gen,
        uptimeMs: 50,
        appLogPath: ws.appLog,
        eventsFile: ws.eventsFile,
        diagnosticReportsDir: path.join(ws.root, 'no-ips'),
      });
      lastCrashFile = written.path;
      controlPlane.notifyAppClosed({ code, signal, crashFile: lastCrashFile, generation: gen });
    } else {
      controlPlane.notifyAppClosed({ code, signal, generation: gen });
    }
  });

  const boot = await startWait;
  assert.equal(boot.ok, true, `fake app failed to boot: ${JSON.stringify(boot)}`);

  const session = createSessionRecord({
    id: ws.runId,
    kind: 'dev-hot',
    phase: 'ready',
    checkout: ws.checkout,
    app: { pid: appProc.pid, bundle_id: DEFAULT_DEV_BUNDLE_ID, bundle: '/tmp/RavineBloodDev.app' },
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
  writeSessionAtomic(ws.sessionPath, session);

  return {
    controlPlane,
    session,
    getBuildCount: () => buildCount,
    getHotClosedCount: () => hotClosedCount,
    getLastCrashFile: () => lastCrashFile,
    stop: async () => {
      if (appProc && appProc.exitCode === null && appProc.signalCode === null) {
        appProc.kill('SIGTERM');
        await new Promise((r) => appProc.once('close', r));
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
