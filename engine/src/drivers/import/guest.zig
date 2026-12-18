//! The computer's side of an import: two POSIX shell scripts the engine runs in the computer over
//! ssh, how their arguments are written, what their exit codes say, and the ways of running
//! them: `SshGuest`, the computer's own ssh session; `LocalGuest`, the scripts run on this
//! machine under a home of a test's; `RemoteGuest`, the scripts run on a Linux machine of a
//! test's over plain ssh.
//!
//! - The stage script (`<effect> <nonce> <dest> <bytes>`) refuses a destination that exists,
//!   removes stale stages and other imports' markers (no other import is under way: the engine
//!   holds the computer), checks the free space, and extracts the archive from its standard input
//!   into `~/.ravine/import/<effect>.<nonce>.stage`. A cut archive leaves no stage: tar fails at
//!   the end of its input and the script removes its own stage. It prints `staged` only once the
//!   archive ended whole and the stage is flushed to the computer's disk.
//! - The commit script (`<effect> <nonce> <dest>`) ignores a hang-up, says `done` when the
//!   import's `done` marker is there, finishes a rename a hang-up cut short (`committing` with no
//!   stage), and otherwise writes `committing`, renames the stage onto the destination without
//!   replacing anything (GNU `mv -n -T`, which is `renameat2` with `RENAME_NOREPLACE`), flushes
//!   the rename, and writes `done`, flushed too. A destination that something made meanwhile
//!   fails the rename and stays as it was. What fails it before the rename, its item still in
//!   the stage, answers 77: nothing was placed.
//!
//! A redirection that fails on a special built-in, as `:` and `exec` are, ends a POSIX shell at
//! once with the shell's own status (dash, the `sh` of Ubuntu, answers 2), before the script can
//! answer with its code. So the commit script makes its two marks with `true > file`, never
//! `: > file`, and the lock's file is opened by `true` before `exec` holds it.
//!
//! Both hold `flock -w 30` on `~/.ravine/import/lock`, so that the scripts of a retry never run
//! beside those of the try before, need GNU `mv`, and refuse a destination on another device
//! than their folder: the commit must be one `rename(2)`. A computer without them answers 70.
//! Only `RAVINE_IMPORT_PORTABLE=1`, which `LocalGuest` sets on a Mac and nothing else sets, lets
//! them run without `flock`, with BSD `mv -n` checked after, and with BSD `stat`. Both run their
//! programs with `LC_ALL=C`, so that what tar says reads the same in any language of the
//! computer's.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const ssh = @import("ssh");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const Writer = std.Io.Writer;

pub const Fd = sys.Fd;

/// What each exit code of the scripts says. ssh's own failure is 255.
pub const exit_internal = 70;
pub const exit_destination_exists = 73;
pub const exit_extract_failed = 74;
pub const exit_disk_full = 75;
pub const exit_no_stage = 76;
/// The commit refused before its rename, with the stage's item still in the stage: nothing was
/// placed.
pub const exit_not_placed = 77;
pub const exit_ssh = 255;

/// The name the scripts run under, `$0`.
pub const script_name = "ravine-import";

const prelude =
    \\set -u
    \\umask 022
    \\LC_ALL=C
    \\export LC_ALL
    \\case $1 in ''|*[!0-9a-f]*) exit 70;; esac
    \\case $2 in ''|*[!0-9a-f]*) exit 70;; esac
    \\case $3 in ''|/*|-*) exit 70;; esac
    \\portable=${RAVINE_IMPORT_PORTABLE:-0}
    \\root="$HOME/.ravine/import"
    \\mkdir -p "$root" || exit 70
    \\if command -v flock >/dev/null 2>&1; then
    \\  true >>"$root/lock" || exit 70
    \\  exec 9>"$root/lock" || exit 70
    \\  flock -w 30 9 || exit 70
    \\elif [ "$portable" != 1 ]; then
    \\  exit 70
    \\fi
    \\if [ "$portable" != 1 ]; then
    \\  mv --version >/dev/null 2>&1 || exit 70
    \\fi
    \\devof() {
    \\  if [ "$portable" = 1 ]; then stat -f %d "$1"; else stat -c %d "$1"; fi
    \\}
    \\samedevice() {
    \\  above=$(dirname "$dest")
    \\  while [ ! -d "$above" ]; do above=$(dirname "$above"); done
    \\  r=$(devof "$root") && a=$(devof "$above") && [ -n "$r" ] && [ "$r" = "$a" ]
    \\}
    \\flush() { sync -f "$1" 2>/dev/null || sync; }
    \\dest="$HOME/$3"
    \\stage="$root/$1.$2.stage"
    \\
;

/// Arguments: `<effect> <nonce> <dest> <bytes>`, the archive on standard input.
pub const stage_script = "[ $# -eq 4 ] || exit 70\n" ++ prelude ++
    \\case $4 in ''|*[!0-9]*) exit 70;; esac
    \\if [ -e "$dest" ] || [ -L "$dest" ]; then exit 73; fi
    \\samedevice || exit 70
    \\for old in "$root"/*.stage; do
    \\  if [ -e "$old" ] || [ -L "$old" ]; then rm -rf "$old" || exit 70; fi
    \\done
    \\for old in "$root"/*.done "$root"/*.committing; do
    \\  case $old in "$root/$1".*) continue;; esac
    \\  if [ -e "$old" ] || [ -L "$old" ]; then rm -f "$old" || exit 70; fi
    \\done
    \\free=$(df -Pk "$root" | awk 'NR==2 {print $4}')
    \\case $free in ''|*[!0-9]*) exit 70;; esac
    \\[ "$free" -ge $(( $4 / 1024 + 1024 )) ] || exit 75
    \\mkdir "$stage" || exit 70
    \\if err=$(tar -x -f - -C "$stage" --no-same-owner 2>&1); then :; else
    \\  rm -rf "$stage"
    \\  case $err in *"No space left"*) exit 75;; esac
    \\  exit 74
    \\fi
    \\if [ ! -e "$stage/item" ] && [ ! -L "$stage/item" ]; then rm -rf "$stage"; exit 74; fi
    \\flush "$stage"
    \\echo staged
    \\
;

/// Arguments: `<effect> <nonce> <dest>`.
pub const commit_script = "[ $# -eq 3 ] || exit 70\ntrap '' HUP\n" ++ prelude ++
    \\marked="$root/$1.$2.done"
    \\committing="$root/$1.$2.committing"
    \\finish() { flush "$root"; true > "$marked" || exit 70; flush "$root"; rm -f "$committing"; rm -rf "$stage"; echo done; exit 0; }
    \\hasitem() { [ -e "$stage/item" ] || [ -L "$stage/item" ]; }
    \\if [ -e "$marked" ]; then echo done; exit 0; fi
    \\if [ -e "$committing" ] && ! hasitem; then finish; fi
    \\if ! hasitem; then
    \\  if [ -e "$marked" ]; then echo done; exit 0; fi
    \\  if [ -e "$committing" ]; then finish; fi
    \\  exit 76
    \\fi
    \\if [ -e "$dest" ] || [ -L "$dest" ]; then exit 73; fi
    \\mkdir -p "$(dirname "$dest")" || exit 77
    \\samedevice || exit 77
    \\true > "$committing" || exit 77
    \\if [ "$portable" = 1 ]; then mv -n "$stage/item" "$dest"; else mv -n -T "$stage/item" "$dest"; fi
    \\if hasitem; then
    \\  rm -f "$committing"
    \\  if [ -e "$dest" ] || [ -L "$dest" ]; then exit 73; fi
    \\  exit 70
    \\fi
    \\finish
    \\
;

pub const Step = enum { stage, commit };

fn scriptOf(step: Step) []const u8 {
    return switch (step) {
        .stage => stage_script,
        .commit => commit_script,
    };
}

/// Writes `arg` for a POSIX shell as one word: in single quotes, each `'` written `'\''`. Nothing
/// inside single quotes is special, so the word arrives byte for byte.
pub fn quote(w: *Writer, arg: []const u8) Writer.Error!void {
    try w.writeByte('\'');
    for (arg) |ch| {
        if (ch == '\'') try w.writeAll("'\\''") else try w.writeByte(ch);
    }
    try w.writeByte('\'');
}

/// The command line the computer's shell runs: `sh -c '<script>' ravine-import 'a1' 'a2' ...`.
pub fn commandLine(gpa: std.mem.Allocator, script: []const u8, args: []const []const u8) error{OutOfMemory}![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    build(&out.writer, script, args) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn build(w: *Writer, script: []const u8, args: []const []const u8) Writer.Error!void {
    try w.writeAll("sh -c ");
    try quote(w, script);
    try w.writeAll(" " ++ script_name);
    for (args) |a| {
        try w.writeByte(' ');
        try quote(w, a);
    }
}

/// How a child ended.
pub const Exit = union(enum) {
    code: u8,
    signal: u32,
};

pub const StartError = error{ SpawnFailed, OutOfMemory, BadArgument };

/// A send to a peer that left is an error, never SIGPIPE: on Linux by its flag, on a Mac by the
/// socket's option.
pub const send_flags: u32 = switch (builtin.os.tag) {
    .linux => std.os.linux.MSG.NOSIGNAL,
    else => 0,
};

extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;

/// A program the engine started in a process group of its own, so that killing the group ends
/// it and whatever it started (ssh's proxy command). Its standard input is a socket the engine
/// writes, so that a write after it left is an error, never SIGPIPE; its standard output is a
/// pipe the engine reads; its standard error is `/dev/null`. It holds no other descriptor of the
/// engine's, and its environment is the one given, nothing else.
pub const Process = struct {
    pid: c.pid_t,
    input: ?Fd,
    output: ?Fd,
    reaped: bool = false,

    /// Starts `path` with `argv` (its name first) and the whole environment `env`.
    pub fn start(gpa: std.mem.Allocator, path: [:0]const u8, argv: []const []const u8, env: []const []const u8) StartError!Process {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cargv = try zList(arena, argv);
        const cenv = try zList(arena, env);

        var pair: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return error.SpawnFailed;
        var pipe_fds: [2]c.fd_t = undefined;
        if (c.pipe(&pipe_fds) != 0) {
            sys.close(pair[0]);
            sys.close(pair[1]);
            return error.SpawnFailed;
        }
        const all = [_]c.fd_t{ pair[0], pair[1], pipe_fds[0], pipe_fds[1] };
        var keep_mine = false;
        defer {
            sys.close(pair[1]);
            sys.close(pipe_fds[1]);
            if (!keep_mine) {
                sys.close(pair[0]);
                sys.close(pipe_fds[0]);
            }
        }
        for (all) |fd| {
            // No program another thread starts meanwhile keeps a copy of an end: a copy of the
            // write end of the output would keep its read from ending. And every end sits above
            // the standard three, which the child's are copied onto.
            if (fd < 3) return error.SpawnFailed;
            if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return error.SpawnFailed;
        }
        if (sys.is_darwin) {
            const one: c_int = 1;
            if (c.setsockopt(pair[0], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int)) != 0) return error.SpawnFailed;
        }
        socket.setNonBlocking(pair[0]) catch return error.SpawnFailed;
        socket.setNonBlocking(pipe_fds[0]) catch return error.SpawnFailed;
        const pid = if (sys.is_darwin)
            try spawnDarwin(path, cargv, cenv, pair[1], pipe_fds[1])
        else
            try forkExec(path, cargv, cenv, pair[1], pipe_fds[1]);
        keep_mine = true;
        return .{ .pid = pid, .input = pair[0], .output = pipe_fds[0] };
    }

    /// Ends the child's input: it reads the end of its standard input.
    pub fn closeInput(p: *Process) void {
        if (p.input) |fd| sys.close(fd);
        p.input = null;
    }

    /// Kills the child's whole process group.
    pub fn kill(p: *Process) void {
        if (p.reaped) return;
        _ = c.kill(-p.pid, .KILL);
        _ = c.kill(p.pid, .KILL);
    }

    /// Whether the child ended, without waiting; reaps it when it did.
    pub fn reap(p: *Process) error{WaitFailed}!?Exit {
        if (p.reaped) return error.WaitFailed;
        var status: c_int = 0;
        while (true) {
            const rc = c.waitpid(p.pid, &status, c.W.NOHANG);
            if (rc == 0) return null;
            if (rc == p.pid) break;
            switch (c.errno(rc)) {
                .INTR => continue,
                else => return error.WaitFailed,
            }
        }
        p.reaped = true;
        p.closeAll();
        return exitOf(status);
    }

    /// Waits for the child and closes what is left open.
    pub fn wait(p: *Process) error{WaitFailed}!Exit {
        p.closeAll();
        if (p.reaped) return error.WaitFailed;
        var status: c_int = 0;
        while (true) {
            const rc = c.waitpid(p.pid, &status, 0);
            if (rc == p.pid) break;
            switch (c.errno(rc)) {
                .INTR => continue,
                else => return error.WaitFailed,
            }
        }
        p.reaped = true;
        return exitOf(status);
    }

    fn closeAll(p: *Process) void {
        p.closeInput();
        if (p.output) |fd| sys.close(fd);
        p.output = null;
    }
};

fn exitOf(status: c_int) Exit {
    const s: u32 = @bitCast(status);
    if (c.W.IFEXITED(s)) return .{ .code = c.W.EXITSTATUS(s) };
    return .{ .signal = @backingInt(c.W.TERMSIG(s)) };
}

fn zList(arena: std.mem.Allocator, items: []const []const u8) StartError![*:null]const ?[*:0]const u8 {
    const list = try arena.alloc(?[*:0]const u8, items.len + 1);
    for (items, 0..) |item, i| {
        if (std.mem.indexOfScalar(u8, item, 0) != null) return error.BadArgument;
        list[i] = try arena.dupeSentinel(u8, item, 0);
    }
    list[items.len] = null;
    return list[0..items.len :null].ptr;
}

/// `posix_spawn` with no descriptor but the three given (`POSIX_SPAWN_CLOEXEC_DEFAULT`), in a new
/// process group, with every signal at its default and none blocked.
fn spawnDarwin(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8, in_fd: c.fd_t, out_fd: c.fd_t) StartError!c.pid_t {
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);
    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    const flags: c.POSIX_SPAWN = .{ .CLOEXEC_DEFAULT = true, .SETPGROUP = true, .SETSIGDEF = true, .SETSIGMASK = true };
    if (c.posix_spawnattr_setflags(&attr, flags) != 0) return error.SpawnFailed;
    if (c.posix_spawnattr_setpgroup(&attr, 0) != 0) return error.SpawnFailed;
    var defaults = std.posix.sigemptyset();
    for ([_]std.posix.SIG{ .PIPE, .TERM, .INT, .HUP, .CHLD }) |s| std.posix.sigaddset(&defaults, s);
    if (posix_spawnattr_setsigdefault(&attr, &defaults) != 0) return error.SpawnFailed;
    const none = std.posix.sigemptyset();
    if (posix_spawnattr_setsigmask(&attr, &none) != 0) return error.SpawnFailed;
    if (c.posix_spawn_file_actions_adddup2(&actions, in_fd, 0) != 0) return error.SpawnFailed;
    if (c.posix_spawn_file_actions_adddup2(&actions, out_fd, 1) != 0) return error.SpawnFailed;
    const wronly: c_int = @bitCast(c.O{ .ACCMODE = .WRONLY });
    if (c.posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", wronly, 0) != 0) return error.SpawnFailed;
    var pid: c.pid_t = 0;
    if (c.posix_spawn(&pid, path, &actions, &attr, argv, env) != 0) return error.SpawnFailed;
    return pid;
}

/// Starts a child off a Mac: `fork`, then in the child only calls that are safe between `fork`
/// and `exec`.
fn forkExec(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8, in_fd: c.fd_t, out_fd: c.fd_t) StartError!c.pid_t {
    const pid = c.fork();
    if (pid < 0) return error.SpawnFailed;
    if (pid == 0) {
        _ = c.setpgid(0, 0);
        const null_err = c.open("/dev/null", .{ .ACCMODE = .WRONLY });
        if (null_err < 0) c._exit(126);
        if (c.dup2(in_fd, 0) < 0 or c.dup2(out_fd, 1) < 0 or c.dup2(null_err, 2) < 0) c._exit(126);
        var fd: c.fd_t = 3;
        while (fd < 1024) : (fd += 1) _ = c.close(fd);
        // A signal the engine ignores stays ignored across `exec`; the child starts with all at
        // their defaults and none blocked, as a program expects.
        var act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        for ([_]std.posix.SIG{ .PIPE, .TERM, .INT, .HUP, .CHLD }) |s| std.posix.sigaction(s, &act, null);
        var none = std.posix.sigemptyset();
        _ = c.sigprocmask(c.SIG.SETMASK, &none, null);
        _ = c.execve(path.ptr, argv, env);
        c._exit(127);
    }
    // In the parent too, so the group exists before any kill of it.
    _ = c.setpgid(pid, pid);
    return pid;
}

/// The engine's own clock on a session: each wait ends. Only what the engine sees the child
/// take, and the end of its input, move the clock on; what the child prints never does, so a
/// computer cannot hold a session open by printing.
pub const Deadlines = struct {
    /// Until the child first takes input after the engine waited on it: ssh's connection and
    /// sign-in.
    first_ms: u32 = 30_000,
    /// With nothing taken once it has, and from the end of its input to its end.
    stall_ms: u32 = 60_000,
    /// The whole session.
    total_ms: u32 = 60_000,
};

/// The clock of a stage's session, whose whole bound grows with what the plan says it sends: a
/// fixed base, the bytes at the slowest rate a computer that works takes them, and a time per
/// entry for what tar does for each.
pub const StageDeadlines = struct {
    first_ms: u32 = 30_000,
    stall_ms: u32 = 60_000,
    base_ms: u32 = 10 * 60_000,
    /// 1 MiB a second: a computer's disk and its ssh take the archive far faster.
    bytes_per_s: u64 = 1 << 20,
    ms_per_entry: u32 = 5,

    /// The deadlines of a stage that sends `bytes` in `entries`. The whole bound saturates at
    /// what a `u32` of milliseconds holds, some 49 days.
    pub fn of(d: StageDeadlines, bytes: u64, entries: u64) Deadlines {
        const for_bytes = (bytes *| std.time.ms_per_s) / @max(d.bytes_per_s, 1);
        const total = @as(u64, d.base_ms) +| for_bytes +| (entries *| d.ms_per_entry);
        return .{ .first_ms = d.first_ms, .stall_ms = d.stall_ms, .total_ms = @intCast(@min(total, std.math.maxInt(u32))) };
    }
};

/// The most of a script's standard output kept: its one word.
pub const answer_max = 64;

/// How a session ended.
pub const Ended = struct {
    exit: Exit,
    /// The start of what the child printed, at most `answer_max` bytes.
    answer: []const u8,
};

/// One run of a script: the archive written to it, its answer read, and an end the engine's
/// teardown or its clock can force at any time.
pub const Session = struct {
    proc: Process,
    stopping: *const std.atomic.Value(bool),
    deadlines: Deadlines = .{},
    started_ns: u64 = 0,
    last_ns: u64 = 0,
    /// Whether the child took input after the engine waited on it.
    alive: bool = false,
    answer_buf: [answer_max]u8 = undefined,
    answer_len: usize = 0,
    output_done: bool = false,
    /// Why the last write failed.
    failure: ?Failure = null,

    pub const Failure = enum {
        /// The teardown asked the import to end.
        stopping,
        /// The child no longer reads: it ended, or its session did.
        closed,
        /// A deadline passed.
        timed_out,
    };

    /// How long one wait lasts before `stopping` and the clock are looked at again.
    const poll_ms = 50;

    pub fn begin(proc: Process, stopping: *const std.atomic.Value(bool), deadlines: Deadlines) Session {
        const now = sys.tryAwakeNs() catch 0;
        return .{ .proc = proc, .stopping = stopping, .deadlines = deadlines, .started_ns = now, .last_ns = now };
    }

    fn expired(s: *const Session) bool {
        // A clock that cannot be read ends the wait: nothing waits without a bound.
        const now = sys.tryAwakeNs() catch return true;
        const ms = std.time.ns_per_ms;
        if (now -| s.started_ns > @as(u64, s.deadlines.total_ms) * ms) return true;
        if (!s.alive) return now -| s.started_ns > @as(u64, s.deadlines.first_ms) * ms;
        return now -| s.last_ns > @as(u64, s.deadlines.stall_ms) * ms;
    }

    /// The child took input: `alive` when it took it after the engine waited on it, which says
    /// it reads, where bytes taken at once may only have filled the socket's buffer.
    fn progress(s: *Session, alive: bool) void {
        s.last_ns = sys.tryAwakeNs() catch s.last_ns;
        if (alive) s.alive = true;
    }

    /// Writes all of `bytes` to the child's input, reading its output meanwhile so that neither
    /// side waits on the other.
    pub fn writeAll(s: *Session, bytes: []const u8) error{WriteFailed}!void {
        var done: usize = 0;
        var waited = false;
        while (done < bytes.len) {
            if (s.stopping.load(.acquire)) return s.fail(.stopping);
            if (s.expired()) return s.fail(.timed_out);
            const fd = s.proc.input orelse return s.fail(.closed);
            var fds = [2]socket.PollFd{
                .{ .fd = fd, .events = socket.poll_out, .revents = 0 },
                .{ .fd = s.proc.output orelse -1, .events = socket.poll_in, .revents = 0 },
            };
            const n_fds: usize = if (s.output_done or s.proc.output == null) 1 else 2;
            _ = socket.pollMany(fds[0..n_fds], poll_ms) catch return s.fail(.closed);
            if (n_fds == 2 and fds[1].revents != 0) s.readOutput();
            if (fds[0].revents & (socket.poll_out | socket.poll_hup | socket.poll_err) == 0) {
                waited = true;
                continue;
            }
            const rc = c.send(fd, bytes[done..].ptr, bytes.len - done, send_flags);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                .AGAIN => {
                    waited = true;
                    continue;
                },
                else => return s.fail(.closed),
            };
            done += @intCast(rc);
            s.progress(waited);
        }
    }

    fn fail(s: *Session, why: Failure) error{WriteFailed} {
        s.failure = why;
        return error.WriteFailed;
    }

    /// Reads what the child printed that is ready, keeping the start.
    fn readOutput(s: *Session) void {
        const fd = s.proc.output orelse return;
        var buf: [4096]u8 = undefined;
        while (true) {
            const rc = c.read(fd, &buf, buf.len);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return,
                else => {
                    s.output_done = true;
                    return;
                },
            };
            if (rc == 0) {
                s.output_done = true;
                return;
            }
            // Kept as the answer, and nothing else: printing moves no deadline on.
            const n: usize = @intCast(rc);
            const keep = @min(n, s.answer_buf.len - s.answer_len);
            @memcpy(s.answer_buf[s.answer_len..][0..keep], buf[0..keep]);
            s.answer_len += keep;
        }
    }

    pub const FinishError = error{ Stopping, TimedOut, WaitFailed };

    /// Ends the input, reads the output to its end and reaps the child, under the deadlines.
    /// `stopping` set or a deadline passed meanwhile kills it and says so. The end of the input
    /// starts the stall's wait again: what the child does with the end of its input (tar's last
    /// entries, the flush of its disk) has `stall_ms` of its own, and the whole bound still holds.
    pub fn finish(s: *Session) FinishError!Ended {
        s.proc.closeInput();
        s.last_ns = sys.tryAwakeNs() catch s.last_ns;
        while (true) {
            if (s.stopping.load(.acquire)) {
                s.abort();
                return error.Stopping;
            }
            if (s.expired()) {
                s.abort();
                return error.TimedOut;
            }
            if (!s.output_done) {
                if (s.proc.output) |out| {
                    var fds = [1]socket.PollFd{.{ .fd = out, .events = socket.poll_in, .revents = 0 }};
                    const ready = socket.pollMany(&fds, poll_ms) catch |err| switch (err) {
                        // A poll that fails reads as a ready descriptor: the read says what it is.
                        error.PollFailed => 1,
                    };
                    if (ready > 0) s.readOutput();
                    continue;
                }
            }
            if (try s.proc.reap()) |exit| return .{ .exit = exit, .answer = s.answer_buf[0..s.answer_len] };
            sys.sleepMs(10);
        }
    }

    /// Kills the child's group and reaps it.
    pub fn abort(s: *Session) void {
        s.proc.kill();
        _ = s.proc.wait() catch |err| switch (err) {
            // Reaped already: nothing is left to end.
            error.WaitFailed => {},
        };
    }

    /// A writer over the session: what the walk writes goes to the child.
    pub const StreamWriter = struct {
        session: *Session,
        interface: Writer,

        pub fn init(session: *Session, buffer: []u8) StreamWriter {
            return .{ .session = session, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
        }

        fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
            const self: *StreamWriter = @alignCast(@fieldParentPtr("interface", w));
            try self.session.writeAll(w.buffered());
            w.end = 0;
            var n: usize = 0;
            for (data[0 .. data.len - 1]) |d| {
                try self.session.writeAll(d);
                n += d.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| {
                try self.session.writeAll(last);
                n += last.len;
            }
            return n;
        }
    };
};

/// Where the scripts run.
pub const Guest = union(enum) {
    ssh: SshGuest,
    local: LocalGuest,
    remote: RemoteGuest,

    /// Starts the script of `step` with `args`.
    pub fn start(g: *const Guest, gpa: std.mem.Allocator, step: Step, args: []const []const u8) StartError!Process {
        return switch (g.*) {
            .ssh => |*s| s.start(gpa, step, args),
            .local => |*l| l.start(gpa, step, args),
            .remote => |*r| r.start(gpa, step, args),
        };
    }
};

/// The computer's ssh session, run as the managed entry of `ssh/config.zig` would run it, every
/// option on the command line and no file read, so that `ravine proxy` checks the session as it
/// checks any other, and passes it.
pub const SshGuest = struct {
    /// The system's ssh.
    ssh_path: [:0]const u8 = "/usr/bin/ssh",
    /// The `ravine` program the proxy command runs.
    ravine: []const u8,
    /// The data directory the proxy is given, when the engine does not run in the default one.
    data_dir: ?[]const u8 = null,
    /// The computer's folder: its `ssh/id_ed25519` and `ssh/known_hosts` are used.
    dir: []const u8,
    computer: u64,
    user: []const u8,
    /// `HOME` for ssh and the proxy, which finds the default data directory by it.
    home: ?[]const u8 = null,

    pub const ArgvError = error{ OutOfMemory, BadArgument };

    /// The options of an import's session beyond the managed entry's own: no forwarding of any
    /// kind, nothing asked of a person, no escape character in a stream of bytes, a keepalive
    /// that ends a session to a computer that stopped, and no host key but the computer's.
    pub const session_options = [_][]const u8{
        "ProxyUseFdpass=yes",
        "BatchMode=yes",
        "ClearAllForwardings=yes",
        "PermitLocalCommand=no",
        "RequestTTY=no",
        "EscapeChar=none",
        "ServerAliveInterval=5",
        "ServerAliveCountMax=6",
        "ConnectTimeout=15",
        "LogLevel=ERROR",
        "GlobalKnownHostsFile=/dev/null",
    };

    /// The whole argument list of ssh for `command`, the program's name first: the managed
    /// entry's options (`ssh.config.fixed_options`), then `session_options`, then the computer's
    /// own. Every text goes through `ssh.names`, as the managed entry's do.
    pub fn argv(g: *const SshGuest, arena: std.mem.Allocator, command: []const u8) ArgvError![]const []const u8 {
        if (!ssh.names.validPath(g.ravine) or !ssh.names.validPath(g.dir)) return error.BadArgument;
        if (g.data_dir) |d| if (!ssh.names.validPath(d)) return error.BadArgument;
        if (!ssh.names.validUser(g.user) or g.computer == 0) return error.BadArgument;
        var list: std.ArrayList([]const u8) = .empty;
        try list.append(arena, g.ssh_path);
        try list.appendSlice(arena, &.{ "-F", "/dev/null" });
        for (ssh.config.fixed_options) |line| {
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return error.BadArgument;
            try list.appendSlice(arena, &.{ "-o", try std.fmt.allocPrint(arena, "{s}={s}", .{ line[0..sp], line[sp + 1 ..] }) });
        }
        for (session_options) |o| try list.appendSlice(arena, &.{ "-o", o });
        try list.appendSlice(arena, &.{ "-o", try std.fmt.allocPrint(arena, "User={s}", .{g.user}) });
        try list.appendSlice(arena, &.{ "-o", try std.fmt.allocPrint(arena, "HostKeyAlias=ravine-{d}", .{g.computer}) });
        try list.appendSlice(arena, &.{ "-i", try std.fmt.allocPrint(arena, "{s}/ssh/id_ed25519", .{g.dir}) });
        try list.appendSlice(arena, &.{ "-o", try std.fmt.allocPrint(arena, "UserKnownHostsFile=\"{s}/ssh/known_hosts\"", .{g.dir}) });
        const proxy = if (g.data_dir) |d|
            try std.fmt.allocPrint(arena, "ProxyCommand=\"{s}\" proxy {d} --data \"{s}\"", .{ g.ravine, g.computer, d })
        else
            try std.fmt.allocPrint(arena, "ProxyCommand=\"{s}\" proxy {d}", .{ g.ravine, g.computer });
        try list.appendSlice(arena, &.{ "-o", proxy });
        try list.append(arena, try std.fmt.allocPrint(arena, "ravine-{d}", .{g.computer}));
        try list.append(arena, command);
        return list.toOwnedSlice(arena);
    }

    fn start(g: *const SshGuest, gpa: std.mem.Allocator, step: Step, args: []const []const u8) StartError!Process {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        return g.run(gpa, try commandLine(arena_state.allocator(), scriptOf(step), args));
    }

    /// Starts ssh running `command` in the computer, in the session `argv` describes.
    pub fn run(g: *const SshGuest, gpa: std.mem.Allocator, command: []const u8) StartError!Process {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const list = g.argv(arena, command) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadArgument => return error.BadArgument,
        };
        var env: std.ArrayList([]const u8) = .empty;
        try env.appendSlice(arena, &.{ "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C" });
        if (g.home) |h| try env.append(arena, try std.fmt.allocPrint(arena, "HOME={s}", .{h}));
        return Process.start(gpa, g.ssh_path, list, env.items);
    }
};

/// The scripts run on this machine, for tests: `/bin/sh -c '<command line>'` as sshd runs a
/// command through the user's shell, with `HOME` the test's guest home and `PATH=/usr/bin:/bin`,
/// so the real scripts run with the real tar. On a Mac it sets `RAVINE_IMPORT_PORTABLE=1`.
pub const LocalGuest = struct {
    home: []const u8,
    /// Whether the scripts may run without `flock` and GNU `mv`: on a Mac, unless a test says.
    portable: bool = sys.is_darwin,
    /// A session lost after the script ran: ssh's 255 in place of the script's answer.
    lost_after: ?Step = null,
    /// A session lost before the script ran: ssh's 255, and its input read to its end.
    lost_before: ?Step = null,
    /// A computer that takes the whole input, then prints a byte every 50 ms and never ends.
    chatter: ?Step = null,
    /// Optional folder prepended to `PATH` for tests (for example, a no-op `sync` stub so local
    /// tests do not stall on host-wide `sync(2)`). Never used by `SshGuest` or `RemoteGuest`.
    path_prefix: ?[]const u8 = null,

    fn start(g: *const LocalGuest, gpa: std.mem.Allocator, step: Step, args: []const []const u8) StartError!Process {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const line = try commandLine(arena, scriptOf(step), args);
        const lost_before = if (g.lost_before) |s| s == step else false;
        const lost_after = if (g.lost_after) |s| s == step else false;
        const chatter = if (g.chatter) |s| s == step else false;
        const run = if (chatter)
            "cat >/dev/null; while :; do printf x; sleep 0.05; done"
        else if (lost_before)
            "cat >/dev/null; exit 255"
        else if (lost_after)
            try std.fmt.allocPrint(arena, "( {s} ) >/dev/null; exit 255", .{line})
        else
            line;
        const path_env = if (g.path_prefix) |prefix|
            try std.fmt.allocPrint(arena, "PATH={s}:/usr/bin:/bin", .{prefix})
        else
            "PATH=/usr/bin:/bin";
        var env: std.ArrayList([]const u8) = .empty;
        try env.appendSlice(arena, &.{ try std.fmt.allocPrint(arena, "HOME={s}", .{g.home}), path_env, "LANG=C" });
        if (g.portable) try env.append(arena, "RAVINE_IMPORT_PORTABLE=1");
        return Process.start(gpa, "/bin/sh", &.{ "sh", "-c", run }, env.items);
    }
};

/// The scripts run on a Linux machine over plain ssh, for tests: the user's own ssh settings
/// reach `host`, and `HOME` there is a folder of the test's.
pub const RemoteGuest = struct {
    host: []const u8,
    home: []const u8,
    /// The environment ssh gets: `HOME` and the agent's socket of the user running the tests.
    local_home: ?[]const u8 = null,
    auth_sock: ?[]const u8 = null,

    /// The ssh command line for `command`, run in the remote shell.
    pub fn argv(g: *const RemoteGuest, arena: std.mem.Allocator, command: []const u8) error{OutOfMemory}![]const []const u8 {
        return arena.dupe([]const u8, &.{ "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-e", "none", "-T", g.host, command });
    }

    pub fn env(g: *const RemoteGuest, arena: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(arena, &.{ "PATH=/usr/bin:/bin", "LANG=C" });
        if (g.local_home) |h| try list.append(arena, try std.fmt.allocPrint(arena, "HOME={s}", .{h}));
        if (g.auth_sock) |a| try list.append(arena, try std.fmt.allocPrint(arena, "SSH_AUTH_SOCK={s}", .{a}));
        return list.items;
    }

    fn start(g: *const RemoteGuest, gpa: std.mem.Allocator, step: Step, args: []const []const u8) StartError!Process {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const line = try commandLine(arena, scriptOf(step), args);
        var full: Writer.Allocating = .init(arena);
        full.writer.writeAll("HOME=") catch return error.OutOfMemory;
        quote(&full.writer, g.home) catch return error.OutOfMemory;
        full.writer.print(" {s}", .{line}) catch return error.OutOfMemory;
        return Process.start(gpa, "/usr/bin/ssh", try g.argv(arena, full.written()), try g.env(arena));
    }
};

const testing = std.testing;
const fixture = @import("fixture_test.zig");

test "quoted arguments reach the script byte for byte through /bin/sh" {
    const gpa = testing.allocator;
    const hostile = [_][]const u8{
        "plain",
        "with space",
        "it's",
        "''",
        "'\\''",
        "new\nline",
        "$(touch /tmp/ravine-never)",
        "`id`",
        "-n",
        "--",
        "*",
        "a\\b",
        "\"dq\"",
        ";exit 3",
        "",
        "\t\x01\x7f\xc3\xa9",
    };
    // The script prints each argument ended by a zero byte, so that nothing is lost or merged.
    const script = "for a in \"$@\"; do printf '%s\\000' \"$a\"; done";
    const line = try commandLine(gpa, script, &hostile);
    defer gpa.free(line);
    const got = try fixture.run(gpa, &.{ "/bin/sh", "-c", line }, "", null);
    defer gpa.free(got.out);
    try testing.expectEqual(@as(u8, 0), got.code);
    var it = std.mem.splitScalar(u8, got.out, 0);
    for (hostile) |want| try testing.expectEqualStrings(want, it.next().?);
    try testing.expectEqualStrings("", it.next().?);
    try testing.expect(it.next() == null);
}

/// Sets `flag` once `ms` passed, unless the test ended first: the bound of a test whose wait
/// would otherwise have none.
pub const Watchdog = struct {
    flag: *std.atomic.Value(bool),
    ms: u32,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn start(w: *Watchdog) !void {
        w.thread = try std.Thread.spawn(.{}, watch, .{w});
    }

    pub fn stop(w: *Watchdog) void {
        w.done.store(true, .release);
        if (w.thread) |t| t.join();
        w.thread = null;
    }

    fn watch(w: *Watchdog) void {
        var waited: u32 = 0;
        while (waited < w.ms) : (waited += 1) {
            if (w.done.load(.acquire)) return;
            sys.sleepMs(1);
        }
        w.flag.store(true, .release);
    }
};

/// A small archive: `item/` with `item/f` holding `body`.
pub fn smallArchive(gpa: std.mem.Allocator, body: []const u8) ![]u8 {
    const tar = @import("tar.zig");
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try tar.writeHeader(w, .{ .path = "item", .kind = .directory, .mode = 0o755, .mtime = 1_700_000_000 });
    try tar.writeHeader(w, .{ .path = "item/f", .kind = .file, .mode = 0o644, .mtime = 1_700_000_000, .size = body.len });
    try w.writeAll(body);
    try tar.pad(w, body.len);
    try tar.finish(w);
    return out.toOwnedSlice();
}

fn stageThenCommit(b: *fixture.GuestBox) !void {
    const archive = try smallArchive(testing.allocator, "hello\n");
    defer testing.allocator.free(archive);
    const s = try b.step(.stage, &.{ "a1", "00ff", "app", "1000" }, archive);
    try testing.expectEqual(@as(u8, 0), s.code);
    try testing.expectEqualStrings("staged\n", s.answer());
    try testing.expect(try b.exists(".ravine/import/a1.00ff.stage/item/f"));
    const c1 = try b.step(.commit, &.{ "a1", "00ff", "app" }, "");
    try testing.expectEqual(@as(u8, 0), c1.code);
    try testing.expectEqualStrings("done\n", c1.answer());
    try testing.expect(try b.exists("app/f"));
    try testing.expect(!try b.exists(".ravine/import/a1.00ff.stage"));
    try testing.expect(try b.exists(".ravine/import/a1.00ff.done"));
    const c2 = try b.step(.commit, &.{ "a1", "00ff", "app" }, "");
    try testing.expectEqual(@as(u8, 0), c2.code);
    try testing.expectEqualStrings("done\n", c2.answer());
    // A destination in a folder that is not there yet: the folder is made.
    const s2 = try b.step(.stage, &.{ "a2", "01", "deep/er/app", "1000" }, archive);
    try testing.expectEqual(@as(u8, 0), s2.code);
    // The stage of another effect took the first one's marker away.
    try testing.expect(!try b.exists(".ravine/import/a1.00ff.done"));
    const c3 = try b.step(.commit, &.{ "a2", "01", "deep/er/app" }, "");
    try testing.expectEqual(@as(u8, 0), c3.code);
    try testing.expect(try b.exists("deep/er/app/f"));
}

fn destinationBefore(b: *fixture.GuestBox) !void {
    try b.shOk("mkdir app && ln -s nowhere lnk");
    const archive = try smallArchive(testing.allocator, "x");
    defer testing.allocator.free(archive);
    const s = try b.step(.stage, &.{ "a1", "01", "app", "10" }, archive);
    try testing.expectEqual(@as(u8, exit_destination_exists), s.code);
    try testing.expect(!try b.exists(".ravine/import/a1.01.stage"));
    // A link at the destination, even one to nowhere, is a destination that exists.
    const s2 = try b.step(.stage, &.{ "a1", "02", "lnk", "10" }, archive);
    try testing.expectEqual(@as(u8, exit_destination_exists), s2.code);
}

fn destinationMadeMeanwhile(b: *fixture.GuestBox) !void {
    const archive = try smallArchive(testing.allocator, "mine");
    defer testing.allocator.free(archive);
    const s = try b.step(.stage, &.{ "a1", "01", "app", "10" }, archive);
    try testing.expectEqual(@as(u8, 0), s.code);
    // An agent in the computer makes the destination now.
    try b.shOk("mkdir app && printf theirs > app/theirs");
    const c1 = try b.step(.commit, &.{ "a1", "01", "app" }, "");
    try testing.expectEqual(@as(u8, exit_destination_exists), c1.code);
    try testing.expect(try b.exists("app/theirs"));
    try testing.expect(!try b.exists("app/f"));
    try testing.expect(!try b.exists("app/item"));
    try testing.expect(!try b.exists(".ravine/import/a1.01.done"));
    try testing.expect(!try b.exists(".ravine/import/a1.01.committing"));
    // A file made there, too.
    const s2 = try b.step(.stage, &.{ "a2", "01", "file", "10" }, archive);
    try testing.expectEqual(@as(u8, 0), s2.code);
    try b.shOk("printf theirs > file");
    const c2 = try b.step(.commit, &.{ "a2", "01", "file" }, "");
    try testing.expectEqual(@as(u8, exit_destination_exists), c2.code);
    try b.shOk("[ \"$(cat file)\" = theirs ]");
}

fn diskFull(b: *fixture.GuestBox) !void {
    const archive = try smallArchive(testing.allocator, "x");
    defer testing.allocator.free(archive);
    const s = try b.step(.stage, &.{ "a1", "01", "app", "1000000000000000000" }, archive);
    try testing.expectEqual(@as(u8, exit_disk_full), s.code);
    try testing.expect(!try b.exists(".ravine/import/a1.01.stage"));
    try testing.expect(!try b.exists("app"));
}

fn cutArchive(b: *fixture.GuestBox) !void {
    const archive = try smallArchive(testing.allocator, fixture.rep("y", 3000));
    defer testing.allocator.free(archive);
    // The archive cut in the middle of the file's data.
    const s = try b.step(.stage, &.{ "a1", "01", "app", "10" }, archive[0..2048]);
    try testing.expectEqual(@as(u8, exit_extract_failed), s.code);
    try testing.expect(!try b.exists(".ravine/import/a1.01.stage"));
    try testing.expect(!try b.exists("app"));
    // A commit then finds no stage: 76, and nothing is placed.
    const c1 = try b.step(.commit, &.{ "a1", "01", "app" }, "");
    try testing.expectEqual(@as(u8, exit_no_stage), c1.code);
    try testing.expect(!try b.exists("app"));
    // An archive with no `item` in it is no stage either.
    const zeros: [20 * 512]u8 = @splat(0);
    const s2 = try b.step(.stage, &.{ "a1", "02", "app", "10" }, &zeros);
    try testing.expectEqual(@as(u8, exit_extract_failed), s2.code);
    try testing.expect(!try b.exists(".ravine/import/a1.02.stage"));
}

fn hangUpBetweenRenameAndMark(b: *fixture.GuestBox) !void {
    const archive = try smallArchive(testing.allocator, "z");
    defer testing.allocator.free(archive);
    const s = try b.step(.stage, &.{ "a1", "01", "app", "10" }, archive);
    try testing.expectEqual(@as(u8, 0), s.code);
    // What a hang-up between the rename and the mark leaves: `committing`, and the stage's item
    // at the destination.
    try b.shOk(": > .ravine/import/a1.01.committing && mv .ravine/import/a1.01.stage/item app");
    const c1 = try b.step(.commit, &.{ "a1", "01", "app" }, "");
    try testing.expectEqual(@as(u8, 0), c1.code);
    try testing.expectEqualStrings("done\n", c1.answer());
    try testing.expect(try b.exists("app/f"));
    try testing.expect(try b.exists(".ravine/import/a1.01.done"));
    try testing.expect(!try b.exists(".ravine/import/a1.01.committing"));
    try testing.expect(!try b.exists(".ravine/import/a1.01.stage"));
}

fn markNotWritten(b: *fixture.GuestBox) !void {
    const archive = try smallArchive(testing.allocator, "z");
    defer testing.allocator.free(archive);
    const s = try b.step(.stage, &.{ "a1", "01", "app", "10" }, archive);
    try testing.expectEqual(@as(u8, 0), s.code);
    // What a hang-up between the rename and the mark leaves, in a folder that takes no new
    // file: the commit finishes the rename and cannot write its `done`.
    try b.shOk(": > .ravine/import/a1.01.committing && mv .ravine/import/a1.01.stage/item app && chmod 555 .ravine/import");
    const c1 = try b.step(.commit, &.{ "a1", "01", "app" }, "");
    try b.shOk("chmod 755 .ravine/import");
    try testing.expectEqual(@as(u8, exit_internal), c1.code);
    try testing.expect(!try b.exists(".ravine/import/a1.01.done"));
    try testing.expect(try b.exists(".ravine/import/a1.01.committing"));
    // Once the folder takes the mark, the same commit ends done.
    const c2 = try b.step(.commit, &.{ "a1", "01", "app" }, "");
    try testing.expectEqual(@as(u8, 0), c2.code);
    try testing.expectEqualStrings("done\n", c2.answer());
    try testing.expect(try b.exists("app/f"));
    try testing.expect(try b.exists(".ravine/import/a1.01.done"));
}

fn lockNotOpened(b: *fixture.GuestBox) !void {
    // Only a computer with `flock` takes the lock: the portable run on a Mac holds none.
    const has = try b.sh("command -v flock >/dev/null 2>&1");
    defer testing.allocator.free(has.out);
    if (has.code != 0) return;
    const archive = try smallArchive(testing.allocator, "z");
    defer testing.allocator.free(archive);
    // A folder where the lock's file would be.
    try b.shOk("mkdir -p .ravine/import/lock");
    const s1 = try b.step(.stage, &.{ "a1", "01", "app", "10" }, archive);
    try testing.expectEqual(@as(u8, exit_internal), s1.code);
    try testing.expect(!try b.exists(".ravine/import/a1.01.stage"));
    // Once the lock opens, the same stage is taken.
    try b.shOk("rmdir .ravine/import/lock");
    const s2 = try b.step(.stage, &.{ "a1", "01", "app", "10" }, archive);
    try testing.expectEqual(@as(u8, 0), s2.code);
    try testing.expect(try b.exists(".ravine/import/a1.01.stage/item/f"));
}

fn staleStages(b: *fixture.GuestBox) !void {
    const archive = try smallArchive(testing.allocator, "w");
    defer testing.allocator.free(archive);
    const s = try b.step(.stage, &.{ "a1", "01", "app", "10" }, archive);
    try testing.expectEqual(@as(u8, 0), s.code);
    try b.shOk("mkdir .ravine/import/a0.99.stage && : > .ravine/import/a0.99.committing && : > .ravine/import/a1.07.committing");
    const s2 = try b.step(.stage, &.{ "a1", "02", "app", "10" }, archive);
    try testing.expectEqual(@as(u8, 0), s2.code);
    try testing.expect(!try b.exists(".ravine/import/a1.01.stage"));
    try testing.expect(!try b.exists(".ravine/import/a0.99.stage"));
    // Another effect's marker goes; this effect's own stay.
    try testing.expect(!try b.exists(".ravine/import/a0.99.committing"));
    try testing.expect(try b.exists(".ravine/import/a1.07.committing"));
    try testing.expect(try b.exists(".ravine/import/a1.02.stage/item/f"));
    // The old nonce's commit finds no stage.
    const c1 = try b.step(.commit, &.{ "a1", "01", "app" }, "");
    try testing.expectEqual(@as(u8, exit_no_stage), c1.code);
}

fn badArguments(b: *fixture.GuestBox) !void {
    for ([_][3][]const u8{ .{ "A1", "01", "app" }, .{ "a1", "", "app" }, .{ "a1", "01", "/etc" }, .{ "a1", "01", "-rf" } }) |args| {
        const c1 = try b.step(.commit, &args, "");
        try testing.expectEqual(@as(u8, exit_internal), c1.code);
    }
    const s = try b.step(.stage, &.{ "a1", "01", "app", "12k" }, "");
    try testing.expectEqual(@as(u8, exit_internal), s.code);
}

test "a stage's whole bound grows with what it sends, fits 16 GiB at the floor rate, and saturates" {
    const d: StageDeadlines = .{};
    try testing.expectEqual(d.base_ms, d.of(0, 0).total_ms);
    const big = d.of(16 << 30, 200_000);
    try testing.expect(big.total_ms >= d.base_ms + 16 * 1024 * 1000 + 200_000 * d.ms_per_entry);
    try testing.expect(big.total_ms < std.math.maxInt(u32));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), d.of(std.math.maxInt(u64), std.math.maxInt(u64)).total_ms);
    try testing.expectEqual(d.stall_ms, big.stall_ms);
}

/// A guest home and a folder of programs that go first on the scripts' PATH, for a script run
/// on this machine with an environment of the test's.
const Bin = struct {
    tmp: fixture.Tmp,
    home: [:0]const u8,
    bin: [:0]const u8,

    fn make() !Bin {
        var tmp = try fixture.Tmp.make();
        errdefer tmp.remove();
        const home = try tmp.mkdir("home");
        const bin = try tmp.mkdir("bin");
        return .{ .tmp = tmp, .home = home, .bin = bin };
    }

    fn deinit(b: *Bin) void {
        b.tmp.remove();
    }

    /// Puts the program `name`, a shell script, in the folder.
    fn program(b: *Bin, name: []const u8, text: []const u8) !void {
        const p = try b.tmp.writeFile(try std.fmt.allocPrint(b.tmp.arena.allocator(), "bin/{s}", .{name}), text);
        try sys.chmod(p, 0o755);
    }

    /// Runs the script of `step` with `args` and `input`, and `env` beside `HOME` and `PATH`.
    fn run(b: *Bin, step: Step, args: []const []const u8, input: []const u8, env: []const []const u8) !fixture.Ran {
        const a = b.tmp.arena.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        try list.append(a, try std.fmt.allocPrint(a, "HOME={s}", .{b.home}));
        try list.append(a, try std.fmt.allocPrint(a, "PATH={s}:/usr/bin:/bin", .{b.bin}));
        if (sys.is_darwin) try list.append(a, "RAVINE_IMPORT_PORTABLE=1");
        try list.appendSlice(a, env);
        const line = try commandLine(a, scriptOf(step), args);
        return fixture.runEnv(testing.allocator, "/bin/sh", &.{ "sh", "-c", line }, input, list.items);
    }

    fn exists(b: *Bin, rel: []const u8) !bool {
        return fixture.lexists(try std.fmt.allocPrint(b.tmp.arena.allocator(), "{s}/{s}", .{ b.home, rel }));
    }
};

fn refusedBeforeRename(b: *fixture.GuestBox) !void {
    const archive = try smallArchive(testing.allocator, "mine");
    defer testing.allocator.free(archive);
    const s = try b.step(.stage, &.{ "a1", "01", "blocked/app", "10" }, archive);
    try testing.expectEqual(@as(u8, 0), s.code);
    // A file where the destination's folder would be made.
    try b.shOk("printf theirs > blocked");
    const c1 = try b.step(.commit, &.{ "a1", "01", "blocked/app" }, "");
    try testing.expectEqual(@as(u8, exit_not_placed), c1.code);
    try b.shOk("[ \"$(cat blocked)\" = theirs ]");
    try testing.expect(try b.exists(".ravine/import/a1.01.stage/item/f"));
    try testing.expect(!try b.exists(".ravine/import/a1.01.committing"));
    // A `committing` mark that cannot be written.
    try b.shOk("rm blocked && mkdir .ravine/import/a1.01.committing");
    const c2 = try b.step(.commit, &.{ "a1", "01", "blocked/app" }, "");
    try testing.expectEqual(@as(u8, exit_not_placed), c2.code);
    try testing.expect(try b.exists(".ravine/import/a1.01.stage/item/f"));
    try testing.expect(!try b.exists("blocked/app"));
    // The stage is still whole: once the way is clear, the commit places it.
    try b.shOk("rmdir .ravine/import/a1.01.committing");
    const c3 = try b.step(.commit, &.{ "a1", "01", "blocked/app" }, "");
    try testing.expectEqual(@as(u8, 0), c3.code);
    try testing.expect(try b.exists("blocked/app/f"));
}

test "guest stage, commit, deadline and safety checks run concurrently" {
    const Cases = struct {
        fn runEach(comptime f: *const fn (*fixture.GuestBox) anyerror!void) fn () anyerror!void {
            return struct {
                fn go() anyerror!void {
                    try fixture.eachGuest(f);
                }
            }.go;
        }

        fn sessionDeadlines() !void {
            var stop: std.atomic.Value(bool) = .init(false);
            // A child that never reads and never prints, with a grandchild in its group.
            const proc = try Process.start(testing.allocator, "/bin/sh", &.{ "sh", "-c", "sleep 30 & sleep 30" }, &.{"PATH=/usr/bin:/bin"});
            var s = Session.begin(proc, &stop, .{ .first_ms = 60, .stall_ms = 60 });
            try testing.expectError(error.TimedOut, s.finish());
            // Nothing of the group is left.
            var left: usize = 0;
            while (left < 50 and c.kill(-proc.pid, @fromBackingInt(@intCast(0))) == 0) : (left += 1) sys.sleepMs(1);
            try testing.expect(c.kill(-proc.pid, @fromBackingInt(@intCast(0))) != 0);
            // A child that reads nothing: the stream's writes end at the first deadline.
            const proc2 = try Process.start(testing.allocator, "/bin/sh", &.{ "sh", "-c", "sleep 30" }, &.{"PATH=/usr/bin:/bin"});
            var s2 = Session.begin(proc2, &stop, .{ .first_ms = 60, .stall_ms = 60 });
            const big = try testing.allocator.alloc(u8, 4 << 20);
            defer testing.allocator.free(big);
            @memset(big, 0);
            try testing.expectError(error.WriteFailed, s2.writeAll(big));
            try testing.expectEqual(Session.Failure.timed_out, s2.failure.?);
            s2.abort();
            // `stopping` ends a session at once.
            const proc3 = try Process.start(testing.allocator, "/bin/sh", &.{ "sh", "-c", "sleep 30" }, &.{"PATH=/usr/bin:/bin"});
            var s3 = Session.begin(proc3, &stop, .{});
            stop.store(true, .release);
            try testing.expectError(error.Stopping, s3.finish());
        }

        fn chatterDeadlines() !void {
            var stop: std.atomic.Value(bool) = .init(false);
            var dog: Watchdog = .{ .flag = &stop, .ms = 10_000 };
            try dog.start();
            defer dog.stop();
            const chatter = "while :; do printf x; sleep 0.01; done";
            // While the stream is written: what the child prints never moves the clock on.
            const proc = try Process.start(testing.allocator, "/bin/sh", &.{ "sh", "-c", chatter }, &.{"PATH=/usr/bin:/bin"});
            var s = Session.begin(proc, &stop, .{ .first_ms = 80, .stall_ms = 80 });
            const big = try testing.allocator.alloc(u8, 4 << 20);
            defer testing.allocator.free(big);
            @memset(big, 0);
            try testing.expectError(error.WriteFailed, s.writeAll(big));
            try testing.expectEqual(Session.Failure.timed_out, s.failure.?);
            s.abort();
            // Once the input is closed, waiting for its end: the same.
            const proc2 = try Process.start(testing.allocator, "/bin/sh", &.{ "sh", "-c", "cat >/dev/null; " ++ chatter }, &.{"PATH=/usr/bin:/bin"});
            var s2 = Session.begin(proc2, &stop, .{ .first_ms = 80, .stall_ms = 80 });
            try testing.expectError(error.TimedOut, s2.finish());
            try testing.expect(!stop.load(.acquire));
        }

        fn slowTotalBound() !void {
            var stop: std.atomic.Value(bool) = .init(false);
            var dog: Watchdog = .{ .flag = &stop, .ms = 10_000 };
            try dog.start();
            defer dog.stop();
            const slow = "while :; do dd bs=4096 count=1 of=/dev/null 2>/dev/null; sleep 0.01; done";
            const proc = try Process.start(testing.allocator, "/bin/sh", &.{ "sh", "-c", slow }, &.{"PATH=/usr/bin:/bin"});
            var s = Session.begin(proc, &stop, .{ .first_ms = 400, .stall_ms = 400, .total_ms = 120 });
            const big = try testing.allocator.alloc(u8, 16 << 20);
            defer testing.allocator.free(big);
            @memset(big, 0);
            try testing.expectError(error.WriteFailed, s.writeAll(big));
            try testing.expectEqual(Session.Failure.timed_out, s.failure.?);
            s.abort();
            try testing.expect(!stop.load(.acquire));
        }

        fn sshCommandLine() !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const g: SshGuest = .{
                .ravine = "/usr/local/bin/ravine",
                .dir = "/Users/me/Library/Application Support/Ravine/computers/c-0000000000000007",
                .computer = 7,
                .user = "ravine",
            };
            const list = try g.argv(arena, "sh -c 'true' ravine-import");
            try testing.expectEqualStrings("/usr/bin/ssh", list[0]);
            try testing.expectEqualStrings("-F", list[1]);
            try testing.expectEqualStrings("/dev/null", list[2]);
            try testing.expectEqualStrings("ravine-7", list[list.len - 2]);
            try testing.expectEqualStrings("sh -c 'true' ravine-import", list[list.len - 1]);
            const has = struct {
                fn f(l: []const []const u8, want: []const u8) bool {
                    for (l) |a| if (std.mem.eql(u8, a, want)) return true;
                    return false;
                }
            }.f;
            for ([_][]const u8{ "ProxyCommand=\"/usr/local/bin/ravine\" proxy 7", "ProxyUseFdpass=yes", "HostKeyAlias=ravine-7", "StrictHostKeyChecking=yes", "BatchMode=yes", "ClearAllForwardings=yes", "ForwardAgent=no", "ControlMaster=no", "ControlPath=none", "ServerAliveInterval=5", "ServerAliveCountMax=6", "ConnectTimeout=15", "GlobalKnownHostsFile=/dev/null", "User=ravine", "UserKnownHostsFile=\"/Users/me/Library/Application Support/Ravine/computers/c-0000000000000007/ssh/known_hosts\"" }) |want| {
                try testing.expect(has(list, want));
            }
            // ssh itself reads the command line as `ravine proxy` will: allowed, for computer 7 only.
            var out: [65536]u8 = undefined;
            const got = try ssh.effective.run(testing.allocator, &out, "/usr/bin/ssh", list[1..]);
            switch (ssh.guard.judge(got, .{ .computer = 7 })) {
                .allowed => |f| try testing.expect(f.fdpass),
                .refused => |r| {
                    std.debug.print("refused: {s} {s}\n", .{ r.key, r.value });
                    return error.TestUnexpectedResult;
                },
            }
            switch (ssh.guard.judge(got, .{ .computer = 8 })) {
                .allowed => return error.TestUnexpectedResult,
                .refused => |r| try testing.expectEqual(ssh.guard.Reason.other_computer, r.reason),
            }
            // The same command line with the data directory given to the proxy.
            const with_data: SshGuest = .{ .ravine = g.ravine, .dir = g.dir, .computer = 7, .user = "ravine", .data_dir = "/Users/me/ravine data" };
            const list2 = try with_data.argv(arena, "true");
            const got2 = try ssh.effective.run(testing.allocator, &out, "/usr/bin/ssh", list2[1..]);
            switch (ssh.guard.judge(got2, .{ .computer = 7 })) {
                .allowed => {},
                .refused => return error.TestUnexpectedResult,
            }
            // A text that would break out of the quotes of the options is refused.
            const bad: SshGuest = .{ .ravine = "/usr/local/bin/ravine\" -oProxyCommand=x", .dir = "/x", .computer = 7, .user = "ravine" };
            try testing.expectError(error.BadArgument, bad.argv(arena, "true"));
        }

        fn refuseWithoutFlockOrGnuMv() !void {
            // A Mac has no `flock` and no GNU `mv`: without the portable relaxation, both scripts answer 70.
            if (!sys.is_darwin) return;
            var box = try fixture.GuestBox.local(.{ .portable = false });
            defer box.deinit();
            const archive = try smallArchive(testing.allocator, "x");
            defer testing.allocator.free(archive);
            const s = try box.step(.stage, &.{ "a1", "01", "app", "10" }, archive);
            try testing.expectEqual(@as(u8, exit_internal), s.code);
            const c1 = try box.step(.commit, &.{ "a1", "01", "app" }, "");
            try testing.expectEqual(@as(u8, exit_internal), c1.code);
        }

        fn diskFullLocale() !void {
            var b = try Bin.make();
            defer b.deinit();
            // A tar that fails as on a full disk, in the language its environment asks for.
            try b.program("tar",
                \\#!/bin/sh
                \\cat >/dev/null
                \\if [ "${LC_ALL:-}" = C ]; then echo 'tar: item/f: Cannot write: No space left on device' >&2
                \\else echo 'tar: item/f: Ecriture impossible: plus de place sur le disque' >&2; fi
                \\exit 2
                \\
            );
            const archive = try smallArchive(testing.allocator, "x");
            defer testing.allocator.free(archive);
            const french = [_][]const u8{ "LANG=fr_FR.UTF-8", "LC_ALL=fr_FR.UTF-8", "LC_MESSAGES=fr_FR.UTF-8" };
            const r = try b.run(.stage, &.{ "a1", "01", "app", "10" }, archive, &french);
            defer testing.allocator.free(r.out);
            try testing.expectEqual(@as(u8, exit_disk_full), r.code);
            try testing.expect(!try b.exists(".ravine/import/a1.01.stage"));
        }

        fn stageAndCommitFlushed() !void {
            var b = try Bin.make();
            defer b.deinit();
            // A sync that records what was on the disk when it ran.
            try b.program("sync",
                \\#!/bin/sh
                \\{ printf sync
                \\  [ -e "$HOME/.ravine/import/a1.01.stage/item/f" ] && printf ' staged'
                \\  [ -e "$HOME/app/f" ] && printf ' placed'
                \\  [ -e "$HOME/.ravine/import/a1.01.done" ] && printf ' marked'
                \\  echo; } >> "$HOME/synced"
                \\
            );
            const archive = try smallArchive(testing.allocator, "x");
            defer testing.allocator.free(archive);
            const s = try b.run(.stage, &.{ "a1", "01", "app", "10" }, archive, &.{});
            defer testing.allocator.free(s.out);
            try testing.expectEqual(@as(u8, 0), s.code);
            try testing.expectEqualStrings("staged\n", s.out);
            const c1 = try b.run(.commit, &.{ "a1", "01", "app" }, "", &.{});
            defer testing.allocator.free(c1.out);
            try testing.expectEqual(@as(u8, 0), c1.code);
            try testing.expectEqualStrings("done\n", c1.out);
            const synced = try b.tmp.readFile(testing.allocator, "home", "synced");
            defer testing.allocator.free(synced);
            try testing.expectEqualStrings("sync staged\nsync placed\nsync placed marked\n", synced);
            // Each flush comes before the word that says it is done.
            const before = struct {
                fn f(text: []const u8, first: []const u8, then: []const u8) bool {
                    const a = std.mem.indexOf(u8, text, first) orelse return false;
                    const z = std.mem.indexOf(u8, text, then) orelse return false;
                    return a < z;
                }
            }.f;
            try testing.expect(before(stage_script, "flush \"$stage\"", "echo staged"));
            try testing.expect(before(commit_script, "finish() { flush", "true > \"$marked\""));
            try testing.expect(before(commit_script, "true > \"$marked\" || exit 70; flush", "echo done; exit 0; }"));
        }
    };

    const CaseFn = *const fn () anyerror!void;
    const cases = [_]CaseFn{
        Cases.chatterDeadlines,
        Cases.sessionDeadlines,
        Cases.slowTotalBound,
        Cases.runEach(stageThenCommit),
        Cases.runEach(destinationMadeMeanwhile),
        Cases.runEach(refusedBeforeRename),
        Cases.runEach(markNotWritten),
        Cases.runEach(staleStages),
        Cases.runEach(cutArchive),
        Cases.runEach(hangUpBetweenRenameAndMark),
        Cases.runEach(destinationBefore),
        Cases.runEach(badArguments),
        Cases.runEach(diskFull),
        Cases.runEach(lockNotOpened),
        Cases.sshCommandLine,
        Cases.stageAndCommitFlushed,
        Cases.diskFullLocale,
        Cases.refuseWithoutFlockOrGnuMv,
    };
    const workers_max = 8;
    const cpus = std.Thread.getCpuCount() catch 4;
    const n_workers: usize = if (fixture.linuxHost() != null) 1 else @min(workers_max, @min(cases.len, @max(cpus, @as(usize, 1))));
    var next_case: std.atomic.Value(usize) = .init(0);
    var stop_workers: std.atomic.Value(bool) = .init(false);
    const Worker = struct {
        next: *std.atomic.Value(usize),
        stop: *std.atomic.Value(bool),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                const idx = self.next.fetchAdd(1, .monotonic);
                if (idx >= cases.len) return;
                cases[idx]() catch |e| {
                    self.err = e;
                    self.stop.store(true, .release);
                    return;
                };
            }
        }
    };
    var workers: [workers_max]Worker = undefined;
    var threads: [workers_max]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop_workers.store(true, .release);
        for (threads[0..spawned]) |*t| t.join();
    }
    for (0..n_workers) |i| {
        workers[i] = .{ .next = &next_case, .stop = &stop_workers };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (threads[0..spawned]) |*t| t.join();
    spawned = 0;
    for (workers[0..n_workers]) |w| if (w.err) |e| return e;
}
