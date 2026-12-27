//! Safe child process spawning, waiting, and bounded output collection.
//!
//! - On Darwin, uses `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT`, `SETSIGDEF`, `SETSIGMASK`
//!   (and `SETPGROUP` or `SETSID` when requested), avoiding `fork()` overhead and fd-close loops.
//! - On Linux, forks under `fork_lock` (preventing sibling-thread writable-fd `ETXTBSY`), safely
//!   relocates any source fd `< 3` to `>= 3` before `dup2` onto 0/1/2, opens `/dev/null` only as
//!   needed, closes all descriptors `>= 3` via `close_range(3, ~0, 0)` (with `NOFILE` fallback),
//!   resets signals, optionally calls `setpgid(0, 0)` or `setsid()`, and executes `execve`.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const socket = @import("socket.zig");

const c = std.c;
const is_linux = builtin.os.tag == .linux;

pub const Pid = c.pid_t;
pub const Fd = sys.Fd;

/// Minimal clean environment for privileged or isolated helper invocations.
pub const clean_env = [_:null]?[*:0]const u8{
    "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
    "LANG=C",
};

/// Bounded zero-terminated argument vector backed by fixed buffers.
pub fn Argv(comptime max_args: usize, comptime text_cap: usize) type {
    return struct {
        ptrs: [max_args + 1]?[*:0]const u8 = @splat(null),
        len: usize = 0,
        text: [text_cap]u8 = undefined,
        used: usize = 0,

        pub fn push(self: *@This(), word: []const u8) error{ArgvFull}!void {
            if (self.len >= max_args) return error.ArgvFull;
            if (self.used + word.len + 1 > text_cap) return error.ArgvFull;
            if (std.mem.indexOfScalar(u8, word, 0) != null) return error.ArgvFull;
            @memcpy(self.text[self.used .. self.used + word.len], word);
            self.text[self.used + word.len] = 0;
            self.ptrs[self.len] = @ptrCast(self.text[self.used..].ptr);
            self.len += 1;
            self.used += word.len + 1;
        }

        pub fn get(self: *const @This(), i: usize) []const u8 {
            return std.mem.span(self.ptrs[i].?);
        }

        pub fn ptr(self: *const @This()) [*:null]const ?[*:0]const u8 {
            return @ptrCast(&self.ptrs);
        }
    };
}

/// How one standard descriptor (0, 1, or 2) is wired in the child.
pub const Stdio = union(enum) {
    inherit,
    dev_null,
    fd: Fd,
};

pub const SpawnOpts = struct {
    path: [:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    /// `null` inherits `std.c.environ`.
    env: ?[*:null]const ?[*:0]const u8 = null,
    stdin: Stdio = .inherit,
    stdout: Stdio = .inherit,
    stderr: Stdio = .inherit,
    /// Places the child in its own process group (`pgid == pid`) so `killGroup` terminates the
    /// child and any descendants it spawned.
    new_pgroup: bool = false,
    /// Places the child in its own session: no terminal and no ending of its parent's session reaches it.
    new_session: bool = false,
};

pub const SpawnError = error{
    /// Executable not found or not executable (`ENOENT`/`EACCES`/`ENOTDIR`/`ENOEXEC`).
    ExecFailed,
    SpawnFailed,
};

/// What a child process ended with: its exit code, a signal, or already reaped.
pub const Ended = union(enum) {
    exited: u8,
    signalled,
    gone,
};

/// Serializes `fork()` against test helpers that hold writable descriptors on newly created
/// executable scripts: on Linux, a child forked while another thread still has a script open for
/// writing inherits that descriptor until it closes descriptors or calls `execve`, causing the
/// sibling thread's `execve` of the script to fail with `ETXTBSY`.
pub var fork_lock: sys.Mutex = .{};

/// Forks a child process under `fork_lock`. The child (`pid == 0`) must only call async-signal-safe
/// operations and must never acquire `fork_lock`.
pub fn forkChild() Pid {
    fork_lock.lock();
    const pid = c.fork();
    if (pid != 0) fork_lock.unlock();
    return pid;
}

/// Spawns a child process according to `opts`.
pub fn spawn(opts: SpawnOpts) SpawnError!Pid {
    if (comptime sys.is_darwin) return spawnDarwin(opts);
    return spawnFork(opts);
}

extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, sigdefault: *const c.sigset_t) c_int;
extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, sigmask: *const c.sigset_t) c_int;
extern "c" fn setpgid(pid: Pid, pgid: Pid) c_int;
extern "c" fn setsid() Pid;
extern "c" fn getsid(pid: Pid) Pid;

fn spawnDarwin(opts: SpawnOpts) SpawnError!Pid {
    // Relocate any caller-supplied source fd < 3 to >= 3 (CLOEXEC) so file actions executed in
    // order for 0, 1, 2 can never clobber a source fd needed by a later slot.
    var temp_dups: [3]Fd = .{ -1, -1, -1 };
    defer for (temp_dups) |d| if (d >= 0) sys.close(d);

    const targets = [3]Stdio{ opts.stdin, opts.stdout, opts.stderr };
    var resolved: [3]Stdio = targets;
    for (targets, 0..) |st, idx| {
        switch (st) {
            .fd => |src| {
                if (src < 3 and src != @as(Fd, @intCast(idx))) {
                    const duped = c.fcntl(src, c.F.DUPFD_CLOEXEC, @as(c_int, 3));
                    if (duped < 0) return error.SpawnFailed;
                    temp_dups[idx] = duped;
                    resolved[idx] = .{ .fd = duped };
                }
            },
            .inherit, .dev_null => {},
        }
    }

    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);

    for (resolved, 0..) |st, idx| {
        const dst: Fd = @intCast(idx);
        const rc: c_int = switch (st) {
            .inherit => if (sys.isOpen(dst)) c.posix_spawn_file_actions_addinherit_np(&actions, dst) else 0,
            .dev_null => blk: {
                const oflag: c_int = @bitCast(c.O{ .ACCMODE = if (dst == 0) .RDONLY else .WRONLY });
                break :blk c.posix_spawn_file_actions_addopen(&actions, dst, "/dev/null", oflag, 0);
            },
            .fd => |src| if (src == dst)
                c.posix_spawn_file_actions_addinherit_np(&actions, dst)
            else
                c.posix_spawn_file_actions_adddup2(&actions, src, dst),
        };
        if (rc != 0) return error.SpawnFailed;
    }

    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);

    const flags: c.POSIX_SPAWN = .{
        .CLOEXEC_DEFAULT = true,
        .SETSIGDEF = true,
        .SETSIGMASK = true,
        .SETPGROUP = opts.new_pgroup,
        .SETSID = opts.new_session,
    };
    if (c.posix_spawnattr_setflags(&attr, flags) != 0) return error.SpawnFailed;
    if (opts.new_pgroup) {
        if (c.posix_spawnattr_setpgroup(&attr, 0) != 0) return error.SpawnFailed;
    }
    var empty_mask: c.sigset_t = 0;
    if (posix_spawnattr_setsigmask(&attr, &empty_mask) != 0) return error.SpawnFailed;
    // A program that ignores one leaves it so to those it starts: with SIGCHLD ignored, none could wait for
    // its own.
    const every_signal = ~@as(c.sigset_t, 0);
    if (posix_spawnattr_setsigdefault(&attr, &every_signal) != 0) return error.SpawnFailed;

    var pid: Pid = -1;
    const envp = opts.env orelse c.environ;
    const rc = c.posix_spawn(&pid, opts.path.ptr, &actions, &attr, opts.argv, envp);
    if (rc != 0) return spawnErrorOf(@fromBackingInt(@intCast(rc)));
    return pid;
}

/// Why a program was not started, from the error its start gave.
fn spawnErrorOf(e: c.E) SpawnError {
    return switch (e) {
        .NOENT, .ACCES, .PERM, .NOTDIR, .NOEXEC, .ISDIR, .LOOP, .NAMETOOLONG => error.ExecFailed,
        else => error.SpawnFailed,
    };
}

fn spawnFork(opts: SpawnOpts) SpawnError!Pid {
    // The child says on this pipe why its program was not started. A program that starts closes it.
    var ends: [2]Fd = undefined;
    if (c.pipe2(&ends, .{ .CLOEXEC = true }) != 0) return error.SpawnFailed;
    defer sys.close(ends[0]);
    const pid = forkChild();
    if (pid == 0) childExec(opts, ends[1]);
    sys.close(ends[1]);
    if (pid < 0) return error.SpawnFailed;
    var said: [@sizeOf(c_int)]u8 = undefined;
    const n = sys.readFull(ends[0], &said) catch {
        // Whether it runs is not known: it is ended, so that no program runs that no one follows.
        _ = c.kill(pid, c.SIG.KILL);
        _ = wait(pid);
        return error.SpawnFailed;
    };
    if (n < said.len) return pid;
    _ = wait(pid);
    return spawnErrorOf(@fromBackingInt(@intCast(std.mem.readInt(c_int, &said, .native))));
}

/// Async-signal-safe child setup after `fork()`. An `execve` that fails gives its error on `report`.
fn childExec(opts: SpawnOpts, report_end: Fd) noreturn {
    // Out of the way of 0, 1 and 2, which are wired below.
    const report = if (report_end >= 3) report_end else c.fcntl(report_end, c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (report < 0) c._exit(126);
    if (opts.new_pgroup) {
        if (setpgid(0, 0) != 0) c._exit(126);
    }
    if (opts.new_session and setsid() < 0) c._exit(126);

    // Relocate any caller-supplied fd < 3 to >= 3 so dup2 onto 0/1/2 never clobbers a source fd.
    var srcs = [3]Stdio{ opts.stdin, opts.stdout, opts.stderr };
    for (&srcs) |*st| {
        switch (st.*) {
            .fd => |src| {
                if (src < 3) {
                    const moved = c.fcntl(src, c.F.DUPFD, @as(c_int, 3));
                    if (moved < 0) c._exit(126);
                    st.* = .{ .fd = moved };
                }
            },
            .inherit, .dev_null => {},
        }
    }

    // Wire all explicit fd targets first while 0/1/2 are clear of source descriptors.
    for (srcs, 0..) |st, idx| {
        switch (st) {
            .fd => |src| {
                if (c.dup2(src, @intCast(idx)) < 0) c._exit(126);
            },
            .inherit, .dev_null => {},
        }
    }

    // Open `/dev/null` for any `.dev_null` slots (ensuring the opened fd is relocated >= 3 if it
    // landed on a different low slot, or directly dup2'd to its target).
    var null_rd: Fd = -1;
    var null_wr: Fd = -1;
    for (srcs, 0..) |st, idx| {
        const dst: Fd = @intCast(idx);
        switch (st) {
            .dev_null => {
                if (dst == 0) {
                    if (null_rd < 0) {
                        null_rd = openDevNullHigh(.RDONLY);
                    }
                    if (c.dup2(null_rd, 0) < 0) c._exit(126);
                } else {
                    if (null_wr < 0) {
                        null_wr = openDevNullHigh(.WRONLY);
                    }
                    if (c.dup2(null_wr, dst) < 0) c._exit(126);
                }
            },
            .inherit, .fd => {},
        }
    }

    // Everything past the three and the report is closed, and the report when the program starts.
    if (report != 3 and c.dup3(report, 3, @bitCast(c.O{ .CLOEXEC = true })) < 0) c._exit(126);
    closeFrom(4);
    resetSignalsChild();

    const envp = opts.env orelse c.environ;
    const failed: c_int = @intCast(@backingInt(c.errno(c.execve(opts.path.ptr, opts.argv, envp))));
    _ = c.write(3, std.mem.asBytes(&failed), @sizeOf(c_int));
    c._exit(127);
}

fn openDevNullHigh(accmode: std.posix.ACCMODE) Fd {
    const fd = c.open("/dev/null", .{ .ACCMODE = accmode }, @as(c.mode_t, 0));
    if (fd < 0) c._exit(126);
    if (fd >= 3) return fd;
    const high = c.fcntl(fd, c.F.DUPFD, @as(c_int, 3));
    if (high < 0) c._exit(126);
    _ = c.close(fd);
    return high;
}

fn closeFrom(first: Fd) void {
    if (comptime is_linux) {
        const rc = std.os.linux.syscall3(.close_range, @intCast(first), ~@as(usize, 0), 0);
        if (std.os.linux.errno(rc) == .SUCCESS) return;
    }
    var limit: c.rlimit = .{ .cur = 1024, .max = 1024 };
    const max_fd: Fd = if (c.getrlimit(.NOFILE, &limit) == 0)
        @intCast(@min(limit.cur, 65536))
    else
        1024;
    var fd: Fd = first;
    while (fd < max_fd) : (fd += 1) _ = c.close(fd);
}

fn resetSignalsChild() void {
    const dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    // No program changes what SIGKILL and SIGSTOP do.
    for (1..32) |sig| if (sig != @backingInt(c.SIG.KILL) and sig != @backingInt(c.SIG.STOP)) {
        std.posix.sigaction(@fromBackingInt(@intCast(sig)), &dfl, null);
    };
    const empty = std.posix.sigemptyset();
    std.posix.sigprocmask(c.SIG.SETMASK, &empty, null);
}

fn endedOf(status: c_int) Ended {
    const st: u32 = @bitCast(status);
    if (c.W.IFEXITED(st)) return .{ .exited = c.W.EXITSTATUS(st) };
    return .signalled;
}

/// Waits for `pid` to end, retrying across `EINTR`.
pub fn wait(pid: Pid) Ended {
    var status: c_int = 0;
    while (true) {
        const rc = c.waitpid(pid, &status, 0);
        if (rc == pid) return endedOf(status);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return .gone,
        };
    }
}

/// Non-blocking check for whether `pid` has ended.
pub fn tryWait(pid: Pid) ?Ended {
    var status: c_int = 0;
    while (true) {
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        if (rc == pid) return endedOf(status);
        if (rc == 0) return null;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return .gone,
        }
    }
}

/// Sends `sig` to `pid`'s process group (`-pid`), falling back to `pid` if the group does not exist.
pub fn killGroup(pid: Pid, sig: c.SIG) void {
    if (pid <= 0) return;
    if (c.kill(-pid, sig) != 0) _ = c.kill(pid, sig);
}

/// Waits for `pid` to end until `deadline`: how it ended, or null when it is still running.
pub fn waitUntil(pid: Pid, deadline: socket.Deadline) ?Ended {
    // A process that closed its streams is most often ending already: the first pauses are short.
    var pause_ms: u32 = 1;
    while (true) {
        if (tryWait(pid)) |ended| return ended;
        if (deadline.expired()) return null;
        sys.sleepMs(pause_ms);
        pause_ms = @min(pause_ms * 2, 8);
    }
}

/// Stops `pid` (or its process group when `kill_group` is true) with `SIGTERM`, waits up to
/// `wait_ms`, then sends `SIGKILL` and reaps.
pub fn reap(pid: Pid, wait_ms: u32, kill_group: bool) void {
    if (kill_group) killGroup(pid, c.SIG.TERM) else _ = c.kill(pid, c.SIG.TERM);
    if (socket.Deadline.afterMs(wait_ms)) |deadline| {
        if (waitUntil(pid, deadline) != null) return;
    } else |err| switch (err) {
        error.ClockFailed => {},
    }
    if (kill_group) killGroup(pid, c.SIG.KILL) else _ = c.kill(pid, c.SIG.KILL);
    _ = wait(pid);
}

pub const CollectError = error{
    OutputTooLarge,
    TimedOut,
    ReadFailed,
};

/// Reads `fd` until EOF into `out`, bounded by `timeout_ms` total wall/awake time.
/// Returns `OutputTooLarge` if the child writes more than `out.len` bytes.
pub fn collectFixed(fd: Fd, out: []u8, timeout_ms: u32) CollectError![]const u8 {
    const deadline = socket.Deadline.afterMs(timeout_ms) catch return error.ReadFailed;
    var filled: usize = 0;
    while (true) {
        const rem = deadline.remainingMs() catch return error.ReadFailed;
        if (rem == 0) return error.TimedOut;
        var fds = [1]socket.PollFd{.{ .fd = fd, .events = socket.poll_in, .revents = 0 }};
        const ready = socket.pollMany(&fds, rem) catch return error.ReadFailed;
        if (ready == 0) continue;
        if (filled == out.len) {
            var one: [1]u8 = undefined;
            const n = sys.readSome(fd, &one) catch return error.ReadFailed;
            return if (n == 0) out[0..filled] else error.OutputTooLarge;
        }
        const n = sys.readSome(fd, out[filled..]) catch return error.ReadFailed;
        if (n == 0) return out[0..filled];
        filled += n;
    }
}

const testing = std.testing;

test "spawn runs a program with dev_null stdio, captures stdout, and closes extra fds" {
    var pipe_fds: [2]Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&pipe_fds));
    defer sys.close(pipe_fds[0]);
    for (pipe_fds) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    // Also open an extra non-CLOEXEC fd to verify the child never inherits it.
    var extra: [2]Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&extra));
    defer sys.close(extra[0]);
    defer sys.close(extra[1]);

    var argv: Argv(8, 256) = .{};
    try argv.push("/bin/sh");
    try argv.push("-c");
    var cmd_buf: [128]u8 = undefined;
    const cmd = try std.fmt.bufPrint(&cmd_buf, "printf hello; if [ -e /dev/fd/{d} ] 2>/dev/null; then printf LEAK; fi", .{extra[1]});
    try argv.push(cmd);

    const pid = try spawn(.{
        .path = "/bin/sh",
        .argv = argv.ptr(),
        .stdin = .dev_null,
        .stdout = .{ .fd = pipe_fds[1] },
        .stderr = .dev_null,
        .new_pgroup = true,
    });
    sys.close(pipe_fds[1]);

    var out: [64]u8 = undefined;
    const got = try collectFixed(pipe_fds[0], &out, 5000);
    const ended = wait(pid);
    try testing.expectEqual(Ended{ .exited = 0 }, ended);
    try testing.expectEqualStrings("hello", got);
}

test "spawn reports ExecFailed for a program that is not there or cannot be run" {
    for ([_][:0]const u8{ "/nonexistent/ravine-no-such-binary", "/dev/null", "/" }) |path| {
        var argv: Argv(4, 128) = .{};
        try argv.push(path);
        try testing.expectError(error.ExecFailed, spawn(.{
            .path = path,
            .argv = argv.ptr(),
            .stdin = .dev_null,
            .stdout = .dev_null,
            .stderr = .dev_null,
        }));
    }
}

test "reap with kill_group terminates process group descendants on timeout" {
    var pipe_fds: [2]Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&pipe_fds));
    defer sys.close(pipe_fds[0]);
    for (pipe_fds) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    var argv: Argv(4, 128) = .{};
    try argv.push("/bin/sh");
    try argv.push("-c");
    try argv.push("sleep 30 & wait");

    const pid = try spawn(.{
        .path = "/bin/sh",
        .argv = argv.ptr(),
        .stdin = .dev_null,
        .stdout = .{ .fd = pipe_fds[1] },
        .stderr = .dev_null,
        .new_pgroup = true,
    });
    sys.close(pipe_fds[1]);

    var out: [32]u8 = undefined;
    try testing.expectError(error.TimedOut, collectFixed(pipe_fds[0], &out, 80));
    reap(pid, 50, true);
    // Because the descendant `sleep 30` was in the same process group and killed, the pipe hits EOF immediately.
    var probe: [8]u8 = undefined;
    const rem = try collectFixed(pipe_fds[0], &probe, 1000);
    try testing.expectEqual(@as(usize, 0), rem.len);
}

test "a program in a session of its own leads it, and one that is not is in its parent's" {
    for ([_]bool{ true, false }) |own| {
        var argv: Argv(4, 64) = .{};
        try argv.push("/bin/sleep");
        try argv.push("30");
        const pid = try spawn(.{ .path = "/bin/sleep", .argv = argv.ptr(), .stdin = .dev_null, .stdout = .dev_null, .stderr = .dev_null, .new_session = own });
        defer reap(pid, 0, false);
        try testing.expectEqual(if (own) pid else getsid(0), getsid(pid));
    }
}

test "a program started takes every signal as a new one does, whatever its parent ignores" {
    const ignored = [_]c.SIG{ .CHLD, .USR1, .USR2, .TSTP, .TTIN, .TTOU, .WINCH };
    var before: [ignored.len]std.posix.Sigaction = undefined;
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for (ignored, &before) |sig, *was| std.posix.sigaction(sig, &ignore, was);
    const ends = try sys.pipe();
    defer sys.close(ends[0]);
    // The shell lists the signals it traps, and cannot trap one that was ignored as it started.
    var argv: Argv(4, 256) = .{};
    for ([_][]const u8{ "/bin/bash", "-c", "for s in CHLD USR1 USR2 TSTP TTIN TTOU WINCH; do trap : $s; done; trap" }) |word| try argv.push(word);
    const started = spawn(.{ .path = "/bin/bash", .argv = argv.ptr(), .stdin = .dev_null, .stdout = .{ .fd = ends[1] }, .stderr = .dev_null });
    for (ignored, &before) |sig, *was| std.posix.sigaction(sig, was, null);
    sys.close(ends[1]);
    const pid = try started;
    defer _ = wait(pid);
    var out: [256]u8 = undefined;
    try testing.expectEqual(ignored.len, std.mem.count(u8, try collectFixed(ends[0], &out, 5000), "\n"));
}
