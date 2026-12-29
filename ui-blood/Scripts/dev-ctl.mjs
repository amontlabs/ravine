#!/usr/bin/env node
// Ravine Blood UI DevX Control Plane CLI (`dev-ctl`).
//
// Prints ONE clean JSON object to stdout; human messages and usage go only to stderr.
// Exit codes:
//   0  ok
//   1  operation failed (compile error, swap failure, crash, unsafe session file)
//   2  usage error
//   3  no session in current checkout (lists live sessions in other worktrees, never auto-attaches)
//   4  session ended/dead or still starting (for live commands; file-based status/trace/logs/bundle still return 0)
//   5  timeout

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  DUMP_TIMEOUT_MS,
  backfillCrashIps,
  checkSessionAlive,
  createDiagnosticBundle,
  discoverWorktreeSessions,
  filterTraceEvents,
  parseDurationMs,
  readJsonlSafe,
  readRotatedTraceEvents,
  readSessionHardened,
  sendCtlRequest,
  tailRunLog,
} from './lib/dev-session.mjs';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_REPO = path.resolve(SCRIPT_DIR, '..', '..');

const EXIT_OK = 0;
const EXIT_FAIL = 1;
const EXIT_USAGE = 2;
const EXIT_NO_SESSION = 3;
const EXIT_DEAD = 4;
const EXIT_TIMEOUT = 5;

function printUsage() {
  process.stderr.write(`Usage: ui-blood/Scripts/dev-ctl.sh [--traced] [--timeout <ms>] <command> [args...]

Commands:
  status                                          Live or post-mortem session status
  dump [--lint]                                   Request-ID state dump (SIGUSR1 fallback for --traced)
  lint                                            Run live layout/contrast lint query
  a11y                                            Query live accessibility tree summary
  metrics                                         Query live frame/memory/event metrics
  reload [--force]                                Build & hot-swap watched sources, await frame_ready
  restart app|host|engine                         Restart app, host binary, or engine
  trace [--since-reload] [--last <Ns|Nm>]         Read & filter trace.events.jsonl (+ rotated .1)
        [--cat <cat>] [--failures] [-n <limit>]
  logs app|engine|build|dev [-n 200]              Tail session log file
  bundle                                          Write diagnostic bundle runs/<id>/bundle-<n>/

Global flags:
  --traced                                        Target ui-blood/.blood-dev/session-traced.json
  --timeout <ms>                                  Override request timeout
  --checkout <dir>                                Override checkout root (default: this repository)
  -h, --help                                      Show this help

Exit codes:
  0 ok | 1 op failed | 2 usage | 3 no session | 4 session ended/dead or still starting | 5 timeout
`);
}

/** Thrown by `emitJson` to end the command: nothing after a reply runs. */
class Reply {
  constructor(obj, exitCode) {
    this.text = `${JSON.stringify(obj, null, 2)}\n`;
    this.exitCode = exitCode;
  }
}

function emitJson(obj, exitCode) {
  throw new Reply(obj, exitCode);
}

/** Exits once stdout has taken the whole text: a pipe holds 64 KiB, and an exit before it drains cuts the rest. */
function writeAndExit({ text, exitCode }) {
  // A reader that closed the pipe has all it wants.
  process.stdout.on('error', () => process.exit(exitCode));
  process.stdout.write(text, () => process.exit(exitCode));
}

function failUsage(msg) {
  process.stderr.write(`dev-ctl: ${msg}\n`);
  printUsage();
  emitJson({ ok: false, code: 'usage', error: msg }, EXIT_USAGE);
}

function parseIntArg(flag, raw, min = 0) {
  const n = Number.parseInt(raw, 10);
  if (!Number.isInteger(n) || String(n) !== String(raw).trim() || n < min) {
    failUsage(`${flag} requires an integer >= ${min} (got '${raw}')`);
  }
  return n;
}

function parseCli(argv) {
  const opts = {
    traced: false,
    timeoutMs: null,
    checkout: DEFAULT_REPO,
    cmd: '',
    cmdArgs: [],
  };
  let i = 0;
  while (i < argv.length) {
    const arg = argv[i];
    if (arg === '-h' || arg === '--help') {
      printUsage();
      process.exit(0);
    }
    if (arg === '--traced') {
      opts.traced = true;
      i += 1;
      continue;
    }
    if (arg === '--timeout') {
      if (i + 1 >= argv.length) failUsage('--timeout requires a value');
      opts.timeoutMs = parseIntArg('--timeout', argv[i + 1], 50);
      i += 2;
      continue;
    }
    if (arg === '--checkout') {
      if (i + 1 >= argv.length) failUsage('--checkout requires a directory');
      opts.checkout = path.resolve(argv[i + 1]);
      i += 2;
      continue;
    }
    if (!opts.cmd && !arg.startsWith('-')) {
      opts.cmd = arg;
      opts.cmdArgs = argv.slice(i + 1);
      break;
    }
    failUsage(`unknown option or missing command: ${arg}`);
  }
  if (!opts.cmd) failUsage('missing command');
  return opts;
}

function readBuildLast(runDir) {
  if (!runDir) return null;
  const p = path.join(runDir, 'build-last.json');
  if (!fs.existsSync(p)) return null;
  try {
    return JSON.parse(fs.readFileSync(p, 'utf8'));
  } catch {
    return null;
  }
}

function listCrashReports(runDir) {
  if (!runDir || !fs.existsSync(runDir)) return [];
  const crashes = [];
  for (const name of fs.readdirSync(runDir).sort()) {
    const m = name.match(/^crash-(\d+)\.json$/);
    if (!m) continue;
    const full = path.join(runDir, name);
    try {
      const bf = backfillCrashIps(full);
      const data = bf.report ?? JSON.parse(fs.readFileSync(full, 'utf8'));
      crashes.push({
        index: Number.parseInt(m[1], 10),
        path: full,
        at: data.at ?? null,
        code: data.code ?? null,
        signal: data.signal ?? null,
        generation: data.generation ?? null,
        ips_path: data.ips?.ips_path ?? null,
      });
    } catch {
      crashes.push({ index: Number.parseInt(m[1], 10), path: full });
    }
  }
  return crashes;
}

async function dumpViaSigusr1(session, timeoutMs = 1500) {
  const pid = session.app?.pid;
  const traceFile = session.trace_file;
  if (!Number.isInteger(pid) || pid <= 0) {
    return { ok: false, code: 'no_app_pid', error: 'session has no app pid' };
  }
  if (!traceFile) {
    return { ok: false, code: 'no_trace_file', error: 'session has no trace_file' };
  }

  const before = readJsonlSafe(traceFile).records.length;
  try {
    process.kill(pid, 'SIGUSR1');
  } catch (err) {
    return { ok: false, code: 'sigusr1_failed', error: `kill -USR1 ${pid} failed: ${err.message}` };
  }

  const deadline = Date.now() + Math.max(200, timeoutMs);
  while (Date.now() < deadline) {
    const { records } = readJsonlSafe(traceFile);
    if (records.length > before) {
      return { ok: true, source: 'sigusr1', dump: records[records.length - 1] };
    }
    await new Promise((r) => setTimeout(r, 30));
  }
  return {
    ok: false,
    timeout: true,
    code: 'timeout',
    error: `SIGUSR1 dump to pid ${pid} did not append to ${traceFile} within ${timeoutMs}ms`,
  };
}

function exitCodeForCtlReply(reply) {
  if (!reply || typeof reply !== 'object') return EXIT_FAIL;
  if (reply.ok === true) return EXIT_OK;
  if (reply.timeout === true || reply.code === 'timeout') return EXIT_TIMEOUT;
  return EXIT_FAIL;
}

async function main() {
  const opts = parseCli(process.argv.slice(2));

  const validCmds = new Set(['status', 'dump', 'lint', 'a11y', 'metrics', 'reload', 'restart', 'trace', 'logs', 'bundle']);
  if (!validCmds.has(opts.cmd)) {
    failUsage(`unknown command: ${opts.cmd}`);
  }

  // Parse subcommand-specific flags before touching session files so usage errors always exit 2!
  const sub = {};
  const args = opts.cmdArgs;
  if (opts.cmd === 'status' || opts.cmd === 'lint' || opts.cmd === 'a11y' || opts.cmd === 'metrics' || opts.cmd === 'bundle') {
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === '-h' || args[i] === '--help') { printUsage(); process.exit(0); }
      if (args[i] === '--traced') { opts.traced = true; continue; }
      if (args[i] === '--timeout' && i + 1 < args.length) { opts.timeoutMs = parseIntArg('--timeout', args[++i], 50); continue; }
      failUsage(`${opts.cmd} takes no argument '${args[i]}'`);
    }
  } else if (opts.cmd === 'dump') {
    sub.lint = false;
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === '-h' || args[i] === '--help') { printUsage(); process.exit(0); }
      if (args[i] === '--lint') sub.lint = true;
      else if (args[i] === '--traced') opts.traced = true;
      else if (args[i] === '--timeout' && i + 1 < args.length) opts.timeoutMs = parseIntArg('--timeout', args[++i], 50);
      else failUsage(`dump: unknown option '${args[i]}'`);
    }
  } else if (opts.cmd === 'reload') {
    sub.force = false;
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === '-h' || args[i] === '--help') { printUsage(); process.exit(0); }
      if (args[i] === '--force') sub.force = true;
      else if (args[i] === '--traced') opts.traced = true;
      else if (args[i] === '--timeout' && i + 1 < args.length) opts.timeoutMs = parseIntArg('--timeout', args[++i], 50);
      else failUsage(`reload: unknown option '${args[i]}'`);
    }
  } else if (opts.cmd === 'restart') {
    sub.target = '';
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === '-h' || args[i] === '--help') { printUsage(); process.exit(0); }
      if (args[i] === '--traced') opts.traced = true;
      else if (args[i] === '--timeout' && i + 1 < args.length) opts.timeoutMs = parseIntArg('--timeout', args[++i], 50);
      else if (!sub.target && !args[i].startsWith('-')) sub.target = args[i];
      else failUsage(`restart: unexpected argument '${args[i]}'`);
    }
    if (!['app', 'host', 'engine'].includes(sub.target)) {
      failUsage('restart requires target: app | host | engine');
    }
  } else if (opts.cmd === 'trace') {
    sub.sinceReload = false;
    sub.lastMs = null;
    sub.cat = null;
    sub.failures = false;
    sub.limit = 50;
    for (let i = 0; i < args.length; i += 1) {
      const a = args[i];
      if (a === '-h' || a === '--help') { printUsage(); process.exit(0); }
      if (a === '--since-reload') sub.sinceReload = true;
      else if (a === '--failures') sub.failures = true;
      else if (a === '--traced') opts.traced = true;
      else if (a === '--last') {
        if (i + 1 >= args.length) failUsage('--last requires a duration (e.g. 60s, 5m)');
        const ms = parseDurationMs(args[++i]);
        if (ms === null) failUsage(`invalid duration for --last: '${args[i]}' (expected e.g. 60s, 5m, 500ms)`);
        sub.lastMs = ms;
      } else if (a === '--cat') {
        if (i + 1 >= args.length) failUsage('--cat requires a category');
        sub.cat = args[++i];
      } else if (a === '-n' || a === '--limit') {
        if (i + 1 >= args.length) failUsage(`${a} requires a limit`);
        sub.limit = parseIntArg(a, args[++i], 0);
      } else if (a === '--timeout' && i + 1 < args.length) {
        opts.timeoutMs = parseIntArg('--timeout', args[++i], 50);
      } else {
        failUsage(`trace: unknown option '${a}'`);
      }
    }
  } else if (opts.cmd === 'logs') {
    sub.target = '';
    sub.limit = 200;
    for (let i = 0; i < args.length; i += 1) {
      const a = args[i];
      if (a === '-h' || a === '--help') { printUsage(); process.exit(0); }
      if (a === '--traced') opts.traced = true;
      else if (a === '-n' || a === '--lines') {
        if (i + 1 >= args.length) failUsage(`${a} requires a line count`);
        sub.limit = parseIntArg(a, args[++i], 0);
      } else if (a === '--timeout' && i + 1 < args.length) {
        opts.timeoutMs = parseIntArg('--timeout', args[++i], 50);
      } else if (!sub.target && !a.startsWith('-')) {
        sub.target = a;
      } else {
        failUsage(`logs: unexpected argument '${a}'`);
      }
    }
    if (!['app', 'engine', 'build', 'dev'].includes(sub.target)) {
      failUsage('logs requires target: app | engine | build | dev');
    }
  }

  const sessionFilename = opts.traced ? 'session-traced.json' : 'session.json';
  const sessionPath = path.join(opts.checkout, 'ui-blood', '.blood-dev', sessionFilename);
  const read = readSessionHardened(sessionPath, {
    expectedCheckout: opts.checkout,
    expectedKind: opts.traced ? 'launch-traced' : 'dev-hot',
  });

  if (!read.ok) {
    if (read.code === 'not_found') {
      const others = await discoverWorktreeSessions(opts.checkout, { excludeCheckout: opts.checkout });
      if (others.length > 0) {
        process.stderr.write(`dev-ctl: no session in ${opts.checkout} (${others.length} live session(s) found in other worktrees; refusing auto-attach)\n`);
      } else {
        process.stderr.write(`dev-ctl: no session found at ${sessionPath}\n`);
      }
      emitJson({
        ok: false,
        code: 'no_session',
        error: `no ${opts.traced ? 'launch-traced' : 'dev-hot'} session in ${opts.checkout}`,
        checkout: opts.checkout,
        session_file: sessionPath,
        other_worktree_sessions: others,
      }, EXIT_NO_SESSION);
    }
    process.stderr.write(`dev-ctl: refused session file ${sessionPath}: ${read.error}\n`);
    emitJson({
      ok: false,
      code: read.code,
      error: read.error,
      session_file: sessionPath,
    }, EXIT_FAIL);
  }

  const session = read.session;
  const aliveCheck = await checkSessionAlive(session, { timeoutMs: 1000 });
  const alive = aliveCheck.alive;
  const starting = Boolean(aliveCheck.starting);
  const postMortem = !alive && !starting;

  // File-based commands work both live AND post-mortem (ended/dead)!
  if (opts.cmd === 'status') {
    if (alive && session.ctl_sock) {
      const reply = await sendCtlRequest({
        sockPath: session.ctl_sock,
        sessionId: session.id,
        cmd: 'status',
        timeoutMs: opts.timeoutMs ?? 3000,
      });
      if (reply.ok) {
        emitJson({ ...reply, alive: true, post_mortem: false, session_file: sessionPath }, EXIT_OK);
      }
      emitJson({ ...reply, alive: false, session, session_file: sessionPath }, exitCodeForCtlReply(reply));
    }
    emitJson({
      ok: true,
      alive,
      alive_reason: aliveCheck.reason,
      starting,
      post_mortem: postMortem,
      session_file: sessionPath,
      session,
      last_build: readBuildLast(session.run_dir),
      crashes: listCrashReports(session.run_dir),
    }, EXIT_OK);
  }

  if (opts.cmd === 'trace') {
    const eventsFile = session.events_file;
    const rotated = readRotatedTraceEvents(eventsFile, { noFollow: true });
    if (!rotated.ok) {
      process.stderr.write(`dev-ctl: refused trace events file: ${rotated.error}\n`);
      emitJson({ ok: false, code: rotated.code, error: rotated.error, events_file: eventsFile }, EXIT_FAIL);
    }
    let events = rotated.events;
    let sinceReload = null;
    if (sub.sinceReload) {
      if (alive && session.ctl_sock) {
        const st = await sendCtlRequest({
          sockPath: session.ctl_sock,
          sessionId: session.id,
          cmd: 'status',
          timeoutMs: Math.min(opts.timeoutMs ?? 2000, 2000),
        });
        if (st.ok) {
          sinceReload = {
            sinceTsMs: st.last_reload_started_at_ms ?? null,
            sinceGen: st.gen ?? null,
          };
        }
      }
      if (!sinceReload && Number.isFinite(session.last_reload_started_at_ms)) {
        sinceReload = { sinceTsMs: session.last_reload_started_at_ms };
      }
      if (!sinceReload) {
        // Without a recorded time, the last generation begins at its `hot.start`. Events are cut by place:
        // each process counts `seq` from 1 again, and all of them write to one file.
        const isStart = (ev) => /^hot\.start$|frame_ready|swap_confirmed|reload/i.test(String(ev.event ?? ev.kind ?? ''));
        const startIndex = events.findLastIndex(isStart);
        if (startIndex >= 0) {
          events = events.slice(startIndex);
        } else {
          const lastBuild = readBuildLast(session.run_dir);
          const builtAt = Date.parse(lastBuild?.at ?? '');
          sinceReload = {
            sinceTsMs: Number.isFinite(builtAt) ? builtAt : null,
            sinceGen: Number.isInteger(lastBuild?.gen) ? lastBuild.gen : null,
          };
        }
      }
    }
    const matched = filterTraceEvents(events, {
      cat: sub.cat,
      failures: sub.failures,
      lastMs: sub.lastMs,
      sinceReload,
    });
    const filtered = filterTraceEvents(matched, { limit: sub.limit });
    emitJson({
      ok: true,
      alive,
      post_mortem: postMortem,
      events_file: eventsFile,
      files_read: rotated.filesRead,
      dropped_partial: rotated.droppedPartial,
      total_scanned: rotated.events.length,
      matched: matched.length,
      count: filtered.length,
      events: filtered,
    }, EXIT_OK);
  }

  if (opts.cmd === 'logs') {
    const pathMap = {
      app: session.app_log,
      engine: session.engine_log,
      build: session.build_log,
      dev: session.dev_log,
    };
    const logPath = pathMap[sub.target] ?? null;
    const tail = tailRunLog(logPath, session.run_dir, sub.limit);
    if (!tail.ok) {
      process.stderr.write(`dev-ctl: refused ${sub.target} log: ${tail.error}\n`);
      emitJson({ ok: false, code: tail.code, error: tail.error, target: sub.target, path: logPath }, EXIT_FAIL);
    }
    emitJson({
      ok: true,
      alive,
      post_mortem: postMortem,
      target: sub.target,
      path: logPath,
      exists: tail.exists,
      total_lines: tail.totalLines,
      line_count: tail.lines.length,
      lines: tail.lines,
    }, EXIT_OK);
  }

  if (opts.cmd === 'bundle') {
    if (alive && session.ctl_sock) {
      const reply = await sendCtlRequest({
        sockPath: session.ctl_sock,
        sessionId: session.id,
        cmd: 'bundle',
        timeoutMs: opts.timeoutMs ?? 8000,
      });
      if (reply.ok) {
        emitJson({ ...reply, alive: true, post_mortem: false }, EXIT_OK);
      }
      // Fall through to offline bundle creation if live bundle timed out/failed.
    }
    let dumpData = null;
    if (alive && !session.ctl_sock) {
      dumpData = await dumpViaSigusr1(session, Math.min(opts.timeoutMs ?? 1500, 1500));
    }
    const bundleRes = createDiagnosticBundle({
      runDir: session.run_dir,
      session,
      status: {
        ok: true,
        alive,
        alive_reason: aliveCheck.reason,
        post_mortem: postMortem,
        session,
        last_build: readBuildLast(session.run_dir),
        crashes: listCrashReports(session.run_dir),
      },
      dump: dumpData,
      lint: null,
      traceFile: session.trace_file,
      eventsFile: session.events_file,
      appLog: session.app_log,
      engineLog: session.engine_log,
    });
    emitJson({ ...bundleRes, alive, post_mortem: postMortem }, bundleRes.ok ? EXIT_OK : EXIT_FAIL);
  }

  // Live-only commands require an alive session!
  if (starting) {
    process.stderr.write(`dev-ctl: session ${session.id} is still starting; try again once its status is alive\n`);
    emitJson({
      ok: false,
      code: 'session_starting',
      alive: false,
      starting: true,
      error: aliveCheck.error,
      session,
    }, EXIT_DEAD);
  }
  if (!alive) {
    process.stderr.write(`dev-ctl: session ${session.id} is not alive (${aliveCheck.reason}); file commands (status, trace, logs, bundle) still work\n`);
    emitJson({
      ok: false,
      code: 'session_ended',
      alive: false,
      alive_reason: aliveCheck.reason,
      error: `session ${session.id} is ended or unreachable (${aliveCheck.reason})`,
      session,
    }, EXIT_DEAD);
  }

  // `--traced` sessions have no `ctl_sock`: `dump` falls back to SIGUSR1; other live commands fail cleanly.
  if (!session.ctl_sock) {
    if (opts.cmd === 'dump') {
      const dumpRes = await dumpViaSigusr1(session, opts.timeoutMs ?? 1500);
      if (sub.lint) {
        dumpRes.lint = null;
        dumpRes.lint_note = 'live lint query requires dev-hot ctl.sock';
      }
      emitJson({ ...dumpRes, alive: true }, exitCodeForCtlReply(dumpRes));
    }
    process.stderr.write(`dev-ctl: '${opts.cmd}' requires a live dev-hot session with ctl.sock\n`);
    emitJson({
      ok: false,
      code: 'requires_dev_hot',
      alive: true,
      error: `'${opts.cmd}' is not supported on launch-traced sessions (no ctl.sock)`,
    }, EXIT_FAIL);
  }

  const defaultTimeouts = {
    dump: DUMP_TIMEOUT_MS,
    lint: 2500,
    a11y: 2500,
    metrics: 2500,
    reload: 60_000,
    restart: sub.target === 'host' ? 90_000 : 30_000,
  };
  const timeoutMs = opts.timeoutMs ?? defaultTimeouts[opts.cmd] ?? 3000;
  const ctlArgs = opts.cmd === 'dump'
    ? { lint: sub.lint }
    : opts.cmd === 'reload'
      ? { force: sub.force }
      : opts.cmd === 'restart'
        ? { target: sub.target }
        : {};

  const reply = await sendCtlRequest({
    sockPath: session.ctl_sock,
    sessionId: session.id,
    cmd: opts.cmd,
    args: ctlArgs,
    timeoutMs,
  });
  emitJson({ ...reply, alive: true }, exitCodeForCtlReply(reply));
}

try {
  await main();
} catch (err) {
  if (!(err instanceof Reply)) throw err;
  writeAndExit(err);
}
