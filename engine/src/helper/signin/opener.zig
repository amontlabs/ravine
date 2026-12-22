//! Opens a sign-in link in the browser on the Mac, with the owner's yes already given
//! (`sign-in-from-a-computer`).
//!
//! - **`BindFirst`:** `openLink` takes the listener whose port must be bound already, and refuses
//!   when it is not: the browser is never sent before the port waits for it, so the callback
//!   cannot reach the port before Ravine holds it, and a bind that fails ends the sign-in before the
//!   browser has a link.
//! - The listener must be the link's own: the link is read again (`url.parse`), and the family,
//!   port, path and `state` of its `redirect_uri` must be those the listener holds. A link whose
//!   redirect names another port is refused, so the browser is never sent to answer a port that
//!   waits for another sign-in.
//! - The link is checked again at the last moment as `url.checkOuter` does: `https`, a host
//!   written as a public one, no user, no fragment, no control byte. That is a check of syntax
//!   and of the addresses the link writes. It does not resolve the host: the browser does that
//!   itself, and what it finds is outside this check. The ask showed the host.
//! - It runs `/usr/bin/open -- <link>` as one program started with no shell, so the link is one
//!   argument and never read as anything else, and `--` so that a link cannot be read as an
//!   option. The program has no environment, `/dev/null` for its three standard streams, and no
//!   other descriptor, whatever the number: on the Mac `posix_spawn` closes every descriptor
//!   that is not named, elsewhere `fork` and `close_range`. It has a time to finish, after which
//!   it is killed and waited for.
//!
//! What runs the program is a `Runner`, so a test sees the arguments without opening a browser.

const std = @import("std");
const builtin = @import("builtin");
const url = @import("url.zig");
const listener = @import("listener.zig");
const c = std.c;

const is_darwin = builtin.os.tag.isDarwin();
const is_linux = switch (builtin.os.tag) {
    .linux => true,
    else => false,
};

pub const open_path = "/usr/bin/open";

pub const RunError = error{
    /// The program could not be started, or ran and did not exit with 0.
    Failed,
    /// It did not finish in its time, and was killed.
    TimedOut,
};

/// Runs one program with its arguments, argument 0 being `path`.
pub const Runner = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, path: []const u8, args: []const []const u8) RunError!void,
};

pub const OpenError = error{
    /// The listener's port is not bound.
    NotBound,
    /// The link is not one to open.
    LinkRefused,
    /// The link is one to open, for a port other than the one the listener holds.
    LinkMismatch,
    /// The browser was not opened.
    OpenFailed,
};

/// Opens `link` in the browser, once `bound` holds its callback port.
pub fn openLink(link: []const u8, bound: *const listener.Listener, runner: Runner) OpenError!void {
    if (!bound.isOpen()) return error.NotBound;
    _ = url.checkOuter(link) catch return error.LinkRefused;
    const parsed = url.parse(link) catch return error.LinkRefused;
    if (!bound.matchesLink(&parsed)) return error.LinkMismatch;
    const args = [_][]const u8{ "--", link };
    runner.run(runner.ctx, open_path, &args) catch |err| switch (err) {
        error.Failed, error.TimedOut => return error.OpenFailed,
    };
}

const reset_signals = [_]std.posix.SIG{ .PIPE, .TERM, .INT, .HUP, .CHLD };
extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;

/// The real runner: the program started with no shell, signals reset and unmasked, `/dev/null` on
/// standard streams, and every other descriptor closed (`daemon/spawn.zig` invariants).
pub const Exec = struct {
    /// How long the program may take before it is killed.
    timeout_ms: u32 = 10_000,
    /// `waitpid` without waiting; a test's own holds back a program that ended.
    reap: *const fn (pid: c.pid_t, status: *c_int) c.pid_t = reapNow,

    fn reapNow(pid: c.pid_t, status: *c_int) c.pid_t {
        return c.waitpid(pid, status, c.W.NOHANG);
    }

    pub fn runner(self: *Exec) Runner {
        return .{ .ctx = self, .run = run };
    }

    const argv_max = 8;
    const storage_len = url.link_len_max + 256;

    fn run(ctx: *anyopaque, path: []const u8, args: []const []const u8) RunError!void {
        const self: *Exec = @ptrCast(@alignCast(ctx));
        if (args.len + 1 > argv_max) return error.Failed;
        var storage: [storage_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &storage);
        var argv: [argv_max:null]?[*:0]const u8 = @splat(null);
        var used: usize = 0;
        for (0..args.len + 1) |i| {
            const text = if (i == 0) path else args[i - 1];
            if (std.mem.indexOfScalar(u8, text, 0) != null or used + text.len + 1 > storage.len) return error.Failed;
            @memcpy(storage[used..][0..text.len], text);
            storage[used + text.len] = 0;
            argv[i] = @ptrCast(&storage[used]);
            used += text.len + 1;
        }
        const path_z: [*:0]const u8 = @ptrCast(&storage[0]);
        const envp = [_:null]?[*:0]const u8{};
        const pid = if (is_darwin)
            try spawnDarwin(path_z, &argv, &envp)
        else if (is_linux)
            try spawnLinux(path_z, &argv, &envp)
        else
            return error.Failed;
        return self.wait(pid);
    }

    /// `posix_spawn` with every descriptor close-on-exec by default: only the three opened on
    /// `/dev/null` are the program's.
    fn spawnDarwin(path_z: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) RunError!c.pid_t {
        var attr: c.posix_spawnattr_t = undefined;
        if (c.posix_spawnattr_init(&attr) != 0) return error.Failed;
        defer _ = c.posix_spawnattr_destroy(&attr);
        var actions: c.posix_spawn_file_actions_t = undefined;
        if (c.posix_spawn_file_actions_init(&actions) != 0) return error.Failed;
        defer _ = c.posix_spawn_file_actions_destroy(&actions);
        if (c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true, .SETSIGDEF = true, .SETSIGMASK = true }) != 0) return error.Failed;
        var defaults = std.posix.sigemptyset();
        for (reset_signals) |s| std.posix.sigaddset(&defaults, s);
        if (posix_spawnattr_setsigdefault(&attr, &defaults) != 0) return error.Failed;
        const none = std.posix.sigemptyset();
        if (posix_spawnattr_setsigmask(&attr, &none) != 0) return error.Failed;
        for (0..3) |fd| {
            const mode: c_int = if (fd == 0) @bitCast(c.O{ .ACCMODE = .RDONLY }) else @bitCast(c.O{ .ACCMODE = .WRONLY });
            if (c.posix_spawn_file_actions_addopen(&actions, @intCast(fd), "/dev/null", mode, 0) != 0) return error.Failed;
        }
        var pid: c.pid_t = 0;
        if (c.posix_spawn(&pid, path_z, &actions, &attr, argv, envp) != 0) return error.Failed;
        return pid;
    }

    fn linuxOk(rc: usize) bool {
        return switch (std.os.linux.errno(rc)) {
            .SUCCESS => true,
            else => false,
        };
    }

    /// `fork` and `execve`, with only system calls between the two: another thread may have held any
    /// lock when this one forked. A byte on the pipe is a program that did not start; the pipe
    /// closes with nothing written once one did.
    fn spawnLinux(path_z: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) RunError!c.pid_t {
        const linux = std.os.linux;
        var pipe: [2]c.fd_t = undefined;
        if (c.pipe2(&pipe, .{ .CLOEXEC = true }) != 0) return error.Failed;
        defer _ = c.close(pipe[0]);
        const report = c.fcntl(pipe[1], c.F.DUPFD_CLOEXEC, @as(c_int, 3));
        _ = c.close(pipe[1]);
        if (report < 0) return error.Failed;

        const all = std.posix.sigfillset();
        var before: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &all, &before);
        const pid: c.pid_t = @intCast(@as(isize, @bitCast(linux.fork())));
        if (pid == 0) {
            const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
            for (reset_signals) |s| _ = linux.sigaction(s, &default, null);
            if (!linuxOk(linux.close_range(3, std.math.maxInt(c.fd_t), .{ .UNSHARE = false, .CLOEXEC = true }))) childFail(report);
            for (0..3) |n| {
                const fd: c.fd_t = @intCast(n);
                const opened = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = if (n == 0) .RDONLY else .WRONLY }, 0);
                if (!linuxOk(opened)) childFail(report);
                const got: c.fd_t = @intCast(opened);
                if (got != fd) {
                    if (!linuxOk(linux.dup2(got, fd))) childFail(report);
                    _ = linux.close(got);
                }
            }
            const none = linux.sigemptyset();
            if (!linuxOk(linux.sigprocmask(linux.SIG.SETMASK, &none, null))) childFail(report);
            _ = linux.execve(path_z, argv, envp);
            childFail(report);
        }
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &before, null);
        _ = c.close(report);
        if (pid < 0) return error.Failed;
        var b: [1]u8 = undefined;
        const rc = while (true) {
            const n = c.read(pipe[0], &b, 1);
            if (n < 0) switch (c.errno(n)) {
                .INTR => continue,
                else => {},
            };
            break n;
        };
        if (rc == 0) return pid;
        killAndWait(pid);
        return error.Failed;
    }

    fn childFail(report: c.fd_t) noreturn {
        const b = [1]u8{1};
        _ = std.os.linux.write(report, &b, 1);
        std.os.linux.exit_group(127);
    }

    fn wait(self: *const Exec, pid: c.pid_t) RunError!void {
        const deadline = (listener.nowNs() catch return reapTimedOut(pid)) + @as(u64, self.timeout_ms) * std.time.ns_per_ms;
        const kq: c.fd_t = if (is_darwin) blk: {
            const fd = c.kqueue();
            if (fd >= 0) {
                var ev: c.Kevent = .{ .ident = @intCast(pid), .filter = c.EVFILT.PROC, .flags = c.EV.ADD | c.EV.ONESHOT, .fflags = c.NOTE.EXIT, .data = 0, .udata = 0 };
                if (c.kevent(fd, @ptrCast(&ev), 1, &.{}, 0, null) < 0) {
                    _ = c.close(fd);
                    break :blk -1;
                }
            }
            break :blk fd;
        } else -1;
        defer if (is_darwin and kq >= 0) {
            _ = c.close(kq);
        };
        // The kernel tells the end once, and may tell it before the program can be waited for: from
        // then on the wait is short looks, since no second word of it comes.
        var told = false;
        while (true) {
            var status: c_int = 0;
            const rc = self.reap(pid, &status);
            if (rc == pid) {
                const s: u32 = @bitCast(status);
                return if (c.W.IFEXITED(s) and c.W.EXITSTATUS(s) == 0) {} else error.Failed;
            }
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                else => return error.Failed,
            };
            const now = listener.nowNs() catch return reapTimedOut(pid);
            if (now >= deadline) return reapTimedOut(pid);
            const left_ns = deadline - now;
            if (is_darwin and kq >= 0 and !told) {
                var out: [1]c.Kevent = undefined;
                const ts: c.timespec = .{ .sec = @intCast(left_ns / std.time.ns_per_s), .nsec = @intCast(left_ns % std.time.ns_per_s) };
                told = c.kevent(kq, &.{}, 0, &out, 1, &ts) > 0;
            } else {
                const ts: c.timespec = .{ .sec = 0, .nsec = @intCast(@min(left_ns, 5 * std.time.ns_per_ms)) };
                _ = c.nanosleep(&ts, null);
            }
        }
    }

    /// Kills the program and waits until it is gone, so that it leaves no zombie.
    fn reapTimedOut(pid: c.pid_t) RunError!void {
        killAndWait(pid);
        return error.TimedOut;
    }

    fn killAndWait(pid: c.pid_t) void {
        _ = c.kill(pid, .KILL);
        var ignored: c_int = 0;
        while (c.waitpid(pid, &ignored, 0) < 0) {
            switch (c.errno(@as(c_int, -1))) {
                .INTR => continue,
                else => break,
            }
        }
    }
};

test {
    _ = @import("opener_test.zig");
}
