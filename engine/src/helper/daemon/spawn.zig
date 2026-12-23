//! How the helper starts gvproxy (`computers-linux-main-on-a-mac`, "The network stack", rule 13):
//!
//! - the child gets only the descriptors the spec names, each at the number it names, and none of
//!   the others the helper has open (its lock, its lease, the engine's socket, a secret's file);
//! - its own environment, the few variables the spec lists, never the helper's;
//! - signals back to their defaults and none blocked, so the child starts as a program expects;
//! - the child stays in the helper's process group, in no session of its own, and ends with the
//!   helper.
//!
//! On macOS it is `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT`, and no `POSIX_SPAWN_SETSID`
//! and no `POSIX_SPAWN_SETPGROUP`: launchd, which keeps `AbandonProcessGroup` false, ends the
//! group with the helper.
//!
//! On Linux `posix_spawn` can ask for neither, so it is `fork` and `execve`, with only system
//! calls between the two (`childLinux`): `close_range` marks every descriptor from 3 up
//! close-on-exec before the kept ones are copied into place, and `PR_SET_PDEATHSIG` has the
//! kernel send the child SIGTERM when its parent ends. The kernel counts the thread that forked
//! as the parent: a child is started by a thread that lives as long as the child is wanted, or
//! asks for no such signal (`Spec.ends_with_thread`). A kernel without `close_range` and its
//! `CLOSE_RANGE_CLOEXEC` (before Linux 5.11) starts nothing.
//!
//! The helper itself ignores SIGPIPE: a write to a peer that went away fails, it does not end the
//! helper.
//!
//! Elsewhere `spawn` fails with `Unsupported`.
//!
//! `spawnDetached` is how the engine starts what outlives it on Linux, a helper in a systemd
//! scope of its own (`systemd`): the program is no child of the process that starts it, gets no
//! signal when that process ends, and is in a session of its own, so a signal to the engine's
//! process group or a hangup of its terminal never reaches it. The child of the fork starts a
//! session, forks again and ends at once; its own child becomes the program. Only Linux has it:
//! on a Mac launchd starts what outlives the engine.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const c = std.c;

const is_darwin = builtin.os.tag.isDarwin();
const is_linux = switch (builtin.os.tag) {
    .linux => true,
    else => false,
};

/// What a spawn asks of `posix_spawn` on macOS, apart from its descriptors: what the tests hold
/// the helper to.
pub const Flags = struct {
    cloexec_default: bool,
    setsid: bool,
    setpgroup: bool,
    sigdef: bool,
    sigmask: bool,
};

/// The flags every spawn of the helper uses.
pub const flags: Flags = .{
    .cloexec_default = true,
    .setsid = false,
    .setpgroup = false,
    .sigdef = true,
    .sigmask = true,
};

/// A descriptor the child keeps: the helper's `from`, at `to` in the child.
pub const Keep = struct { from: c.fd_t, to: c.fd_t };

pub const Spec = struct {
    /// The program, by its full path: never looked up on a `PATH`.
    path: [*:0]const u8,
    /// The arguments, the program's name first, ended by null.
    argv: [*:null]const ?[*:0]const u8,
    /// The whole environment of the child, ended by null.
    env: [*:null]const ?[*:0]const u8,
    /// The descriptors the child keeps. 0, 1 and 2 not named here are `/dev/null`.
    keep: []const Keep = &.{},
    /// Whether Linux ends the child with the thread that starts it. False for one that sees by itself
    /// that the helper ended, and may be started by a thread that ends before.
    ends_with_thread: bool = true,
};

/// Descriptors a spawn keeps, at most.
pub const keep_max = 8;
/// The largest descriptor number a spawn keeps: its temporaries above it still fit.
pub const fd_max: c.fd_t = std.math.maxInt(c.fd_t) - keep_max - 1;

pub const SpawnError = error{ Unsupported, SpawnFailed, NotFound, BadSpec };

/// Variables a child's environment may hold: the names gvproxy and the tools a helper starts
/// read, the directory `systemd-run` and `systemctl` find the user's systemd in, and nothing
/// that carries what the helper was given.
pub const env_allowed = [_][]const u8{ "PATH", "HOME", "TMPDIR", "LANG", "TZ", "XDG_RUNTIME_DIR" };

/// Whether `entry`, `NAME=value`, may be in a child's environment.
pub fn envAllowed(entry: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return false;
    for (env_allowed) |name| {
        if (std.mem.eql(u8, entry[0..eq], name)) return true;
    }
    return false;
}

/// What the system said the last time it would not start a program; 0 before the first.
var refusal: std.atomic.Value(c_int) = .init(0);

/// The error number of the last program the system would not start, for the helper's log.
pub fn lastRefusal() c_int {
    return refusal.load(.monotonic);
}

/// Keeps the error number a program between this one and the one it was to start met; 0 says none.
pub fn noteRefusal(code: c_int) void {
    if (code != 0) refusal.store(code, .monotonic);
}

/// The environment a child gets when its spec gives no other: a fixed `PATH` and a locale.
pub const clean_env = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C" };

/// Starts the program of `spec`. The child's pid is returned; the helper reaps it.
pub fn spawn(spec: Spec) SpawnError!c.pid_t {
    try checkSpec(spec);
    if (is_darwin) return spawnDarwin(spec);
    if (is_linux) return spawnLinux(spec, .child);
    return error.Unsupported;
}

/// Starts the program of `spec` as no child of this process, in a session of its own: it
/// outlives this process, and nothing here reaps it. Linux alone has it.
pub fn spawnDetached(spec: Spec) SpawnError!void {
    try checkSpec(spec);
    if (!is_linux) return error.Unsupported;
    // The pid is the child between the two forks, which ended and was reaped.
    _ = try spawnLinux(spec, .detached);
}

/// Whether `spec` asks only for what a spawn gives.
fn checkSpec(spec: Spec) error{BadSpec}!void {
    var i: usize = 0;
    while (spec.env[i]) |e| : (i += 1) {
        if (!envAllowed(std.mem.span(e))) return error.BadSpec;
    }
    // Any permutation of descriptors is kept (each goes through a temporary first); two onto
    // one target is not.
    if (spec.keep.len > keep_max) return error.BadSpec;
    for (spec.keep, 0..) |k, ki| {
        // Every temporary sits above every number in play, and must be a descriptor too.
        if (k.from < 0 or k.to < 0 or k.from > fd_max or k.to > fd_max) return error.BadSpec;
        for (spec.keep[ki + 1 ..]) |later| {
            if (later.to == k.to) return error.BadSpec;
        }
    }
}

/// Every signal the helper changed, which goes back to its default in the child: SIGPIPE above
/// all, which the helper ignores and an `execve` would hand on ignored.
const reset_signals = [_]std.posix.SIG{ .PIPE, .TERM, .INT, .HUP, .CHLD };

extern "c" fn getpgrp() c.pid_t;
extern "c" fn getpgid(pid: c.pid_t) c.pid_t;
extern "c" fn getsid(pid: c.pid_t) c.pid_t;
extern "c" fn pause() c_int;
extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;

fn spawnDarwin(spec: Spec) SpawnError!c.pid_t {
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);
    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);

    const f: c.POSIX_SPAWN = .{
        .CLOEXEC_DEFAULT = flags.cloexec_default,
        .SETSID = flags.setsid,
        .SETPGROUP = flags.setpgroup,
        .SETSIGDEF = flags.sigdef,
        .SETSIGMASK = flags.sigmask,
    };
    if (c.posix_spawnattr_setflags(&attr, f) != 0) return error.SpawnFailed;
    var defaults = std.posix.sigemptyset();
    for (reset_signals) |s| std.posix.sigaddset(&defaults, s);
    if (posix_spawnattr_setsigdefault(&attr, &defaults) != 0) return error.SpawnFailed;
    const none = std.posix.sigemptyset();
    if (posix_spawnattr_setsigmask(&attr, &none) != 0) return error.SpawnFailed;

    // Each kept descriptor is first copied to a temporary above every number in play, then
    // from there to its target, and the temporary closed: a target that is another's source is
    // never written before it is copied. A descriptor `dup2` made is kept across the exec even
    // with `CLOEXEC_DEFAULT`.
    var top: c.fd_t = 2;
    for (spec.keep) |k| top = @max(top, @max(k.from, k.to));
    var std_kept = [3]bool{ false, false, false };
    for (spec.keep, 0..) |k, i| {
        const temp = top + 1 + @as(c.fd_t, @intCast(i));
        if (c.posix_spawn_file_actions_adddup2(&actions, k.from, temp) != 0) return error.SpawnFailed;
    }
    for (spec.keep, 0..) |k, i| {
        const temp = top + 1 + @as(c.fd_t, @intCast(i));
        if (k.to < 3) std_kept[@intCast(k.to)] = true;
        if (c.posix_spawn_file_actions_adddup2(&actions, temp, k.to) != 0) return error.SpawnFailed;
        if (c.posix_spawn_file_actions_addclose(&actions, temp) != 0) return error.SpawnFailed;
    }
    for (std_kept, 0..) |kept, fd| {
        if (kept) continue;
        const mode: c_int = if (fd == 0) @bitCast(c.O{ .ACCMODE = .RDONLY }) else @bitCast(c.O{ .ACCMODE = .WRONLY });
        if (c.posix_spawn_file_actions_addopen(&actions, @intCast(fd), "/dev/null", mode, 0) != 0) return error.SpawnFailed;
    }
    var pid: c.pid_t = 0;
    const rc = c.posix_spawn(&pid, spec.path, &actions, &attr, spec.argv, spec.env);
    if (rc != 0) refusal.store(rc, .monotonic);
    return switch (rc) {
        0 => pid,
        @backingInt(c.E.NOENT) => error.NotFound,
        else => error.SpawnFailed,
    };
}

/// The exit code of a child that could not start its program.
const child_failed_code = 127;

/// Whose the program of a Linux spawn is.
const Kin = enum {
    /// The child of the process that spawns it, ended by the kernel with it.
    child,
    /// No child of it: the child of a process that ended once it had forked.
    detached,
};

fn spawnLinux(spec: Spec, kin: Kin) SpawnError!c.pid_t {
    const linux = std.os.linux;
    var top: c.fd_t = 2;
    for (spec.keep) |k| top = @max(top, @max(k.from, k.to));

    // The child says what stopped it through a pipe that closes when its program starts: an end
    // of the pipe with nothing written is a program that runs. Its writing end sits above every
    // number the child copies a descriptor to.
    var pipe: [2]c.fd_t = undefined;
    if (c.pipe2(&pipe, .{ .CLOEXEC = true }) != 0) return error.SpawnFailed;
    defer _ = c.close(pipe[0]);
    const report = c.fcntl(pipe[1], c.F.DUPFD_CLOEXEC, top + 1 + @as(c.fd_t, @intCast(spec.keep.len)));
    _ = c.close(pipe[1]);
    if (report < 0) return error.SpawnFailed;

    // No signal reaches the child while it still holds the helper's handlers, which write to
    // the helper's own pipe: every one is held from before the fork until the child has put the
    // defaults back.
    const all = std.posix.sigfillset();
    var before: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.SETMASK, &all, &before);
    const parent = linux.getpid();
    const pid = io.remote.forkChild();
    if (pid == 0) childLinux(spec, top, report, parent, kin);
    if (pid < 0) refusal.store(std.c._errno().*, .monotonic);
    std.posix.sigprocmask(std.posix.SIG.SETMASK, &before, null);
    _ = c.close(report);
    if (pid < 0) return error.SpawnFailed;
    switch (kin) {
        .child => {},
        // The process between the two forks ends as soon as it has forked: it is reaped here,
        // and the pipe then tells of the program, whose process this one never waits for.
        .detached => reapFailed(pid),
    }

    var code: u32 = 0;
    const said = readWhole(pipe[0], std.mem.asBytes(&code)) catch |err| switch (err) {
        error.ReadFailed => {
            // Whether the program runs is not known: it is ended rather than left running
            // under a pid no caller holds. A detached one has no pid here to end it by.
            switch (kin) {
                .child => {
                    _ = c.kill(pid, .KILL);
                    reapFailed(pid);
                },
                .detached => {},
            }
            return error.SpawnFailed;
        },
    };
    if (said == 0) return pid;
    // The child ended without its program: it is reaped here, so no caller is handed its pid.
    switch (kin) {
        .child => reapFailed(pid),
        .detached => {},
    }
    if (said != @sizeOf(u32)) return error.SpawnFailed;
    refusal.store(@intCast(code), .monotonic);
    return switch (@as(linux.E, @fromBackingInt(@intCast(code)))) {
        .NOENT => error.NotFound,
        else => error.SpawnFailed,
    };
}

/// Reaps a child that never ran its program. A wait that fails leaves nothing more to do: the
/// spawn already failed and says so.
fn reapFailed(pid: c.pid_t) void {
    _ = wait(pid) catch |err| switch (err) {
        error.WaitFailed => {},
    };
}

/// Reads until `buf` is full or the other end closed: the bytes read.
fn readWhole(fd: c.fd_t, buf: []u8) error{ReadFailed}!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const n = c.read(fd, buf[done..].ptr, buf.len - done);
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            else => return error.ReadFailed,
        };
        if (n == 0) break;
        done += @intCast(n);
    }
    return done;
}

/// Whether a raw system call of Linux succeeded.
fn sysOk(rc: usize) bool {
    return switch (std.os.linux.errno(rc)) {
        .SUCCESS => true,
        else => false,
    };
}

/// The child's side of `spawnLinux`, from the fork to the program. It makes system calls and
/// nothing else, no libc and no allocation: another thread of the helper may have held any lock
/// when it forked. What fails is written to `report` as the system's error, and the child exits.
fn childLinux(spec: Spec, top: c.fd_t, report: c.fd_t, parent: c.pid_t, kin: Kin) noreturn {
    const linux = std.os.linux;
    switch (kin) {
        .child => if (spec.ends_with_thread) {
            // SIGTERM once the helper ends. A helper that ended before this call sends nothing:
            // the child looks for it once, and ends itself.
            const death = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.TERM), 0, 0, 0);
            if (!sysOk(death)) childFailed(report, death);
            if (linux.getppid() != parent) linux.exit_group(child_failed_code);
        },
        .detached => {
            // A session of its own, then a fork: this process ends, and its child, which leads
            // no session and is no child of the process that spawned it, goes on to the program.
            const session = linux.setsid();
            if (!sysOk(session)) childFailed(report, session);
            const forked = linux.fork();
            if (!sysOk(forked)) childFailed(report, forked);
            if (forked != 0) linux.exit_group(0);
        },
    }

    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    for (reset_signals) |s| {
        const rc = linux.sigaction(s, &default, null);
        if (!sysOk(rc)) childFailed(report, rc);
    }

    // Every descriptor from 3 up closes when the program starts, `report` among them. A kept
    // one is then copied to a temporary above every number in play, and from there to its
    // target: a target that is another's source is never written before it is copied, and a
    // copy `dup2` made stays open in the program.
    const marked = linux.close_range(3, std.math.maxInt(c.fd_t), .{ .UNSHARE = false, .CLOEXEC = true });
    if (!sysOk(marked)) childFailed(report, marked);
    for (spec.keep, 0..) |k, i| {
        const rc = linux.dup2(k.from, top + 1 + @as(c.fd_t, @intCast(i)));
        if (!sysOk(rc)) childFailed(report, rc);
    }
    var std_kept = [3]bool{ false, false, false };
    for (spec.keep, 0..) |k, i| {
        const temp = top + 1 + @as(c.fd_t, @intCast(i));
        if (k.to < 3) std_kept[@intCast(k.to)] = true;
        const rc = linux.dup2(temp, k.to);
        if (!sysOk(rc)) childFailed(report, rc);
        _ = linux.close(temp);
    }
    for (std_kept, 0..) |kept, n| {
        if (kept) continue;
        const fd: c.fd_t = @intCast(n);
        const opened = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = if (n == 0) .RDONLY else .WRONLY }, 0);
        if (!sysOk(opened)) childFailed(report, opened);
        const got: c.fd_t = @intCast(opened);
        // A standard descriptor the helper had closed is the number the open took.
        if (got == fd) continue;
        const rc = linux.dup2(got, fd);
        if (!sysOk(rc)) childFailed(report, rc);
        _ = linux.close(got);
    }

    // The defaults are back: a signal held since the fork now does what the program expects.
    const none = linux.sigemptyset();
    const unblocked = linux.sigprocmask(linux.SIG.SETMASK, &none, null);
    if (!sysOk(unblocked)) childFailed(report, unblocked);
    childFailed(report, linux.execve(spec.path, spec.argv, spec.env));
}

/// Tells the parent which error of the system stopped the child, and ends the child.
fn childFailed(report: c.fd_t, rc: usize) noreturn {
    const linux = std.os.linux;
    const code: u32 = @backingInt(linux.errno(rc));
    _ = linux.write(report, std.mem.asBytes(&code), @sizeOf(u32));
    linux.exit_group(child_failed_code);
}

/// Makes a write to a peer that went away fail rather than end the helper.
pub fn ignoreSigpipe() void {
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &act, null);
}

/// How a child ended.
pub const Exit = union(enum) {
    code: u8,
    signal: u32,
};

pub const WaitError = error{WaitFailed};

/// Whether child `pid` ended, without waiting: null while it runs. Until the helper reaps it,
/// the pid stays the child's, so a kill before then never reaches another process.
pub fn reap(pid: c.pid_t) WaitError!?Exit {
    var status: c_int = 0;
    while (true) {
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        if (rc == 0) return null;
        if (rc == pid) break;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const s: u32 = @bitCast(status);
    if (c.W.IFEXITED(s)) return .{ .code = c.W.EXITSTATUS(s) };
    return .{ .signal = @backingInt(c.W.TERMSIG(s)) };
}

/// Waits for child `pid` to end.
pub fn wait(pid: c.pid_t) WaitError!Exit {
    var status: c_int = 0;
    while (true) {
        const rc = c.waitpid(pid, &status, 0);
        if (rc == pid) break;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const s: u32 = @bitCast(status);
    if (c.W.IFEXITED(s)) return .{ .code = c.W.EXITSTATUS(s) };
    return .{ .signal = @backingInt(c.W.TERMSIG(s)) };
}

/// Sends SIGKILL to the helper's own child `pid`, which it has not reaped.
pub fn killChild(pid: c.pid_t) error{KillFailed}!void {
    if (c.kill(pid, .KILL) != 0) return error.KillFailed;
}

const testing = std.testing;

test "a child keeps no descriptor of the helper, gets a clean environment and stays in its group" {
    try testing.expect(flags.cloexec_default);
    try testing.expect(!flags.setsid);
    try testing.expect(!flags.setpgroup);
    try testing.expect(envAllowed("PATH=/bin"));
    try testing.expect(!envAllowed("RAVINE_SECRET=x"));
    try testing.expect(!envAllowed("PATH"));
    const leaky = [_:null]?[*:0]const u8{"DYLD_INSERT_LIBRARIES=/x"};
    try testing.expectError(error.BadSpec, spawn(.{ .path = "/bin/sh", .argv = &[_:null]?[*:0]const u8{"sh"}, .env = &leaky }));

    // A descriptor the helper holds without close-on-exec: the child must still not have it.
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    var script_buf: [256]u8 = undefined;
    // The child exits 0 only when the pipe's descriptor is closed in it and its environment
    // holds nothing but `clean_env`. It reads its standard input first, so that the helper can
    // ask its process group while it runs.
    const script = try std.fmt.bufPrintSentinel(&script_buf, "read _; [ ! -e /dev/fd/{d} ] && [ -z \"$HOME\" ] && [ \"$LANG\" = C ]", .{fds[1]}, 0);
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", script.ptr };
    var gate: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&gate));
    defer _ = c.close(gate[1]);
    const pid = try spawn(.{ .path = "/bin/sh", .argv = &argv, .env = &clean_env, .keep = &.{.{ .from = gate[0], .to = 0 }} });
    _ = c.close(gate[0]);
    // The child is in the helper's process group: no `setsid`, no `setpgroup`.
    try testing.expectEqual(getpgrp(), getpgid(pid));
    try testing.expectEqual(@as(isize, 1), c.write(gate[1], "\n", 1));
    const exit = try wait(pid);
    try testing.expectEqual(Exit{ .code = 0 }, exit);
}

test "a child that runs is not reaped, and one killed is reaped once" {
    ignoreSigpipe();
    const pid = try spawn(.{ .path = "/bin/sleep", .argv = &[_:null]?[*:0]const u8{ "sleep", "30" }, .env = &clean_env });
    try testing.expectEqual(@as(?Exit, null), try reap(pid));
    try killChild(pid);
    try testing.expectEqual(Exit{ .signal = 9 }, try wait(pid));
}

test "two descriptors onto one target are refused" {
    const argv = [_:null]?[*:0]const u8{"true"};
    try testing.expectError(error.BadSpec, spawn(.{ .path = "/usr/bin/true", .argv = &argv, .env = &clean_env, .keep = &.{ .{ .from = 6, .to = 3 }, .{ .from = 7, .to = 3 } } }));
}

test "descriptors kept at each other's numbers reach the child swapped, not clobbered" {
    var a: [2]c.fd_t = undefined;
    var b: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&a));
    try testing.expectEqual(@as(c_int, 0), c.pipe(&b));
    defer for ([_]c.fd_t{ a[0], b[0] }) |fd| {
        _ = c.close(fd);
    };
    _ = c.write(a[1], "a\n", 2);
    _ = c.write(b[1], "b\n", 2);
    _ = c.close(a[1]);
    _ = c.close(b[1]);
    var script_buf: [128]u8 = undefined;
    // In the child, a's number holds b's pipe and b's number holds a's.
    const script = try std.fmt.bufPrintSentinel(&script_buf, "read x <&{d}; read y <&{d}; [ \"$x\" = b ] && [ \"$y\" = a ]", .{ a[0], b[0] }, 0);
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", script.ptr };
    const pid = try spawn(.{ .path = "/bin/sh", .argv = &argv, .env = &clean_env, .keep = &.{ .{ .from = a[0], .to = b[0] }, .{ .from = b[0], .to = a[0] } } });
    try testing.expectEqual(Exit{ .code = 0 }, try wait(pid));
}

test "a descriptor number too large for a temporary is refused, not overflowed" {
    const argv = [_:null]?[*:0]const u8{"true"};
    try testing.expectError(error.BadSpec, spawn(.{ .path = "/usr/bin/true", .argv = &argv, .env = &clean_env, .keep = &.{.{ .from = 0, .to = std.math.maxInt(c.fd_t) }} }));
    try testing.expectError(error.BadSpec, spawn(.{ .path = "/usr/bin/true", .argv = &argv, .env = &clean_env, .keep = &.{.{ .from = std.math.maxInt(c.fd_t) - 1, .to = 3 }} }));
}

test "a program that is not there is said not found" {
    const argv = [_:null]?[*:0]const u8{"nothing"};
    try testing.expectError(error.NotFound, spawn(.{ .path = "/nowhere-at-all/nothing", .argv = &argv, .env = &clean_env }));
    if (is_darwin or is_linux) try testing.expectEqual(@as(c_int, @backingInt(c.E.NOENT)), lastRefusal());
}

test "a child ignores no signal the helper ignores, and holds none blocked" {
    ignoreSigpipe();
    // The shell sends itself SIGPIPE, which the helper ignores: it ends by it only when the
    // signal has its default again and is not blocked.
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", "kill -PIPE $$" };
    const pid = try spawn(.{ .path = "/bin/sh", .argv = &argv, .env = &clean_env });
    try testing.expectEqual(Exit{ .signal = @backingInt(std.posix.SIG.PIPE) }, try wait(pid));
}

test "on Linux a child gets SIGTERM when the process that started it ends" {
    if (!is_linux) return;
    // A process in the middle starts `sleep` and is killed. The sleep holds the writing end of
    // `alive`: its reading end closes only once the sleep itself has ended.
    var alive: [2]c.fd_t = undefined;
    var started: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&alive));
    try testing.expectEqual(@as(c_int, 0), c.pipe(&started));
    defer _ = c.close(alive[0]);
    defer _ = c.close(started[0]);
    const middle = c.fork();
    try testing.expect(middle >= 0);
    if (middle == 0) {
        const argv = [_:null]?[*:0]const u8{ "sleep", "30" };
        _ = spawn(.{ .path = "/bin/sleep", .argv = &argv, .env = &clean_env, .keep = &.{.{ .from = alive[1], .to = 3 }} }) catch c._exit(1);
        _ = c.close(alive[1]);
        _ = c.write(started[1], "s", 1);
        while (true) _ = pause();
    }
    _ = c.close(alive[1]);
    _ = c.close(started[1]);
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), c.read(started[0], &b, 1));
    try testing.expectEqual(@as(c_int, 0), c.kill(middle, .KILL));
    try testing.expectEqual(Exit{ .signal = 9 }, try wait(middle));
    // Well before its 30 seconds: the kernel ended the sleep with its parent.
    var fds = [1]c.pollfd{.{ .fd = alive[0], .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), c.poll(&fds, 1, 5000));
    try testing.expectEqual(@as(isize, 0), c.read(alive[0], &b, 1));
}

test "on Linux a detached program is in a session of its own, is no child of what started it, and outlives it" {
    if (!is_linux) {
        const argv = [_:null]?[*:0]const u8{"true"};
        try testing.expectError(error.Unsupported, spawnDetached(.{ .path = "/usr/bin/true", .argv = &argv, .env = &clean_env }));
        return;
    }
    // A process in the middle starts the program detached and is killed. The program says its
    // pid, then sleeps holding the writing end of `alive`: its reading end closes only once the
    // program itself has ended.
    var alive: [2]c.fd_t = undefined;
    var said: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&alive));
    try testing.expectEqual(@as(c_int, 0), c.pipe(&said));
    defer _ = c.close(alive[0]);
    defer _ = c.close(said[0]);
    const middle = c.fork();
    try testing.expect(middle >= 0);
    if (middle == 0) {
        const argv = [_:null]?[*:0]const u8{ "sh", "-c", "echo $$ >&4; exec sleep 30" };
        spawnDetached(.{ .path = "/bin/sh", .argv = &argv, .env = &clean_env, .keep = &.{ .{ .from = alive[1], .to = 3 }, .{ .from = said[1], .to = 4 } } }) catch c._exit(1);
        // The process between the two forks was reaped by the spawn: nothing is left to wait for.
        var status: c_int = 0;
        if (c.waitpid(-1, &status, c.W.NOHANG) != -1) c._exit(2);
        while (true) _ = pause();
    }
    _ = c.close(alive[1]);
    _ = c.close(said[1]);
    // The pid, as the shell wrote it, up to the end of its line.
    var text: [16]u8 = undefined;
    var len: usize = 0;
    while (len < text.len) {
        const n = c.read(said[0], text[len..].ptr, 1);
        try testing.expectEqual(@as(isize, 1), n);
        if (text[len] == '\n') break;
        len += 1;
    }
    const pid = try std.fmt.parseInt(c.pid_t, text[0..len], 10);
    // A session that is neither the starter's nor one it leads: no terminal's hangup or
    // interrupt reaches it, and it can take no terminal of its own.
    const session = getsid(pid);
    try testing.expect(session > 0);
    try testing.expect(session != getsid(0));
    try testing.expect(session != pid);
    try testing.expect(getpgid(pid) != getpgrp());

    try testing.expectEqual(@as(c_int, 0), c.kill(middle, .KILL));
    try testing.expectEqual(Exit{ .signal = 9 }, try wait(middle));
    // The starter ended, and nothing reached the program: its end of `alive` is still open.
    var fds = [1]c.pollfd{.{ .fd = alive[0], .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), c.poll(&fds, 1, 300));
    // Ended by the test, it lets go of the pipe.
    try testing.expectEqual(@as(c_int, 0), c.kill(pid, .KILL));
    try testing.expectEqual(@as(c_int, 1), c.poll(&fds, 1, 5000));
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), c.read(alive[0], &b, 1));
}

test "on Linux a detached program that is not there is said not found" {
    if (!is_linux) return;
    const argv = [_:null]?[*:0]const u8{"nothing"};
    try testing.expectError(error.NotFound, spawnDetached(.{ .path = "/nowhere-at-all/nothing", .argv = &argv, .env = &clean_env }));
}
