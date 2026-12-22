//! The process that listens on a helper's control socket, held so that a kill reaches it or
//! nobody (`computers-linux-main-on-a-mac`, rules 1 and 9).
//!
//! A helper outlives an engine that ended, and the next engine did not start it: it has no child
//! to kill, and a pid it remembered could be another program's by now. So the process is asked of
//! the kernel, on a connection to the helper's own socket, and kept as what names that one process
//! for good, never as a pid:
//!
//! - on a Mac, as the peer's audit token (`LOCAL_PEERTOKEN`), which names one run of one process:
//!   the kernel signals it (`proc_signal_with_audittoken`) only while the pid still is that run's;
//! - on Linux, as a pidfd, which is one process for as long as it is held. The kernel gives the
//!   peer's (`SO_PEERPIDFD`, Linux 6.5); before, one is opened by the peer's pid and kept only if
//!   the connection still stands after, which it does not once that process ended. That rests on
//!   nothing but the helper holding its listening socket: it is close-on-exec, and every program
//!   the helper forks is executed at once. A copy of it in another process would keep the
//!   connection standing with the helper gone, and its pid given to another.
//!
//! It is asked on the connection the driver holds to a helper from the first (`of`), for a helper
//! that hangs takes no new one once its queue of them is full; on a connection of its own (`at`)
//! only without one.
//!
//! The caller checks that the computer's lock is still held once it has the process, and signals
//! after: a helper that ended meanwhile is not there to signal, and one started since is another
//! process.

const std = @import("std");
const io = @import("io");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const linux = std.os.linux;

const Token = extern struct {
    val: [8]u32,

    fn pid(t: *const Token) c.pid_t {
        return @bitCast(t.val[5]);
    }
};
const local_peertoken: c_int = 6;
const sol_local: c_int = 0;
extern "c" fn proc_signal_with_audittoken(token: *Token, sig: c_int) c_int;

const so_peerpidfd: u32 = 77;
const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

/// The pid of the process that listens at `path`, whose user is `uid`, to compare with that of a
/// child not reaped yet, which no other process can have; null when none can be told.
pub fn pidAt(path: []const u8, uid: sys.Uid) ?c.pid_t {
    const conn = socket.connectStarted(path) catch return null;
    defer sys.close(conn.fd);
    if (conn.pending or !socket.peerIs(conn.fd, uid)) return null;
    if (!sys.is_darwin) return credPid(conn.fd);
    const token = tokenOf(conn.fd) orelse return null;
    return token.pid();
}

/// The audit token of the peer of `fd`, on a Mac.
fn tokenOf(fd: sys.Fd) ?Token {
    var token: Token = undefined;
    var len: c.socklen_t = @sizeOf(Token);
    if (c.getsockopt(fd, sol_local, local_peertoken, &token, &len) != 0 or len != @sizeOf(Token)) return null;
    return token;
}

/// The pid of the peer of `fd`, on Linux.
fn credPid(fd: sys.Fd) ?c.pid_t {
    var cred: Ucred = undefined;
    var len: c.socklen_t = @sizeOf(Ucred);
    if (c.getsockopt(fd, c.SOL.SOCKET, linux.SO.PEERCRED, &cred, &len) != 0) return null;
    return if (cred.pid > 0) cred.pid else null;
}

pub const Peer = struct {
    handle: if (sys.is_darwin) Token else sys.Fd,

    /// The process that listens at `path`, whose user is `uid`; null when none does, when it is
    /// another user's, and when it is this process, which never ends itself so.
    pub fn at(path: []const u8, uid: sys.Uid) ?Peer {
        // A helper that hangs has its queue of connections full before long: a wait for room in
        // it would have no end.
        const conn = socket.connectStarted(path) catch return null;
        defer sys.close(conn.fd);
        if (conn.pending) return null;
        return of(conn.fd, uid);
    }

    /// The process that listens at the other end of the connection `fd`, whether it took the
    /// connection yet or not; null as in `at`.
    pub fn of(fd: sys.Fd, uid: sys.Uid) ?Peer {
        if (!socket.peerIs(fd, uid)) return null;
        return if (sys.is_darwin) ofMac(fd) else ofLinux(fd);
    }

    /// The same process, held once more; null when no descriptor is left.
    pub fn copy(p: *const Peer) ?Peer {
        if (sys.is_darwin) return p.*;
        const held = c.fcntl(p.handle, c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        return if (held < 0) null else .{ .handle = held };
    }

    fn ofMac(fd: sys.Fd) ?Peer {
        const token = tokenOf(fd) orelse return null;
        if (token.pid() == c.getpid()) return null;
        return .{ .handle = token };
    }

    fn ofLinux(fd: sys.Fd) ?Peer {
        const pid = credPid(fd) orelse return null;
        if (pid == c.getpid()) return null;
        var held: c_int = -1;
        var len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, c.SOL.SOCKET, so_peerpidfd, &held, &len) == 0 and held >= 0) return .{ .handle = held };
        return byPid(fd, pid);
    }

    /// The process `pid` that the kernel named as the peer of `fd`, on a Linux that gives no pidfd
    /// of it.
    fn byPid(fd: sys.Fd, pid: i32) ?Peer {
        const opened = linux.pidfd_open(pid, 0);
        switch (linux.errno(opened)) {
            .SUCCESS => {},
            else => return null,
        }
        const pidfd: sys.Fd = @intCast(opened);
        // The connection stands: the process was there while its pidfd was opened.
        var fds = [_]socket.PollFd{.{ .fd = fd, .events = 0, .revents = 0 }};
        if (c.poll(&fds, 1, 0) != 0) {
            sys.close(pidfd);
            return null;
        }
        return .{ .handle = pidfd };
    }

    /// Sends the process SIGKILL: whether it was there to get it. One that ended gets nothing,
    /// and neither does any other.
    pub fn kill(p: *const Peer) bool {
        if (sys.is_darwin) {
            var token = p.handle;
            return proc_signal_with_audittoken(&token, @backingInt(c.SIG.KILL)) == 0;
        }
        return switch (linux.errno(linux.pidfd_send_signal(p.handle, c.SIG.KILL, null, 0))) {
            .SUCCESS => true,
            else => false,
        };
    }

    pub fn close(p: *Peer) void {
        if (!sys.is_darwin) sys.close(p.handle);
        p.* = undefined;
    }
};

const testing = std.testing;

test "nobody listening, and this process itself, are no one to kill" {
    const helper_daemon = @import("helper_daemon");
    const dir = try helper_daemon.lock.TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/s", .{dir.path()});
    try testing.expect(Peer.at(path, sys.geteuid()) == null);
    var listener = try helper_daemon.control.Listener.open(path);
    try testing.expect(Peer.at(path, sys.geteuid()) == null);
    listener.close();
    try testing.expect(Peer.at(path, sys.geteuid()) == null);
}

test "a kill ends the process that listens, once, and a process that ended takes nobody with it" {
    const helper_daemon = @import("helper_daemon");
    const dir = try helper_daemon.lock.TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/s", .{dir.path()});
    defer sys.unlink(path) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    const script = "import socket, sys, time\ns = socket.socket(socket.AF_UNIX)\ns.bind(sys.argv[1])\ns.listen(8)\ntime.sleep(60)\n";
    const argv = [_:null]?[*:0]const u8{ "python3", "-I", "-c", script, path.ptr };
    const pid = try helper_daemon.spawn.spawn(.{ .path = "/usr/bin/python3", .argv = &argv, .env = &helper_daemon.spawn.clean_env });
    var peer = for (0..10_000) |_| {
        if (Peer.at(path, sys.geteuid())) |p| break p;
        sys.sleepMs(1);
    } else return error.TestUnexpectedResult;
    defer peer.close();
    // Another user's process is not one to kill.
    try testing.expect(Peer.at(path, sys.geteuid() + 1) == null);
    if (!sys.is_darwin) {
        // An older kernel's way holds the same process, and nobody once it ended.
        const conn = try socket.connectStarted(path);
        defer sys.close(conn.fd);
        var older = Peer.byPid(conn.fd, pid) orelse return error.TestUnexpectedResult;
        defer older.close();
        try testing.expect(older.kill());
        try testing.expectEqual(@as(u32, 9), (try helper_daemon.spawn.wait(pid)).signal);
        try testing.expect(Peer.byPid(conn.fd, c.getpid()) == null);
        return testing.expect(!peer.kill());
    }
    var again = peer.copy() orelse return error.TestUnexpectedResult;
    defer again.close();
    try testing.expect(again.kill());
    const how = try helper_daemon.spawn.wait(pid);
    try testing.expectEqual(@as(u32, 9), how.signal);
    try testing.expect(!peer.kill());
}
