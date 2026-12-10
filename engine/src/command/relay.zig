//! `ravine engine relay` and `ravine proxy-vm <computer>`: the two commands ssh runs on a host
//! for a `ravine` or an app of another machine (`reaching-a-host`, `main-on-several-devices`).
//! Each carries one connection on its standard input and output, byte for byte, until either
//! side ends, and prints nothing there: no port of the host listens, and no socket file is
//! forwarded. They are no commands of the API: they take no `--json`, and say what went wrong on
//! standard error, which ssh shows on the machine that asked.
//!
//! `engine relay` connects to the engine's socket of this host, as a client here does, and the
//! other machine's client speaks the protocol through it. `proxy-vm` asks the computer's helper
//! for a connection to its SSH server, as `ravine proxy` does here. It checks nothing of the ssh
//! that asked: that ssh runs on the other machine, whose `ravine proxy` made the check there
//! before it opened the session.
//!
//! Each exits 0 when the connection was carried to its end; 3 when no engine, or no computer,
//! answers; 2 for any other failure.

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");
const calls = @import("calls.zig");
const table = @import("table.zig");

const sys = io.sys;
const socket = io.socket;
const default_data = io.default_data;
const Exit = table.Exit;
const World = calls.World;

/// The data directory `--data` gave, or the default one; or what to say when there is none.
fn dataOf(world: *const World, data_arg: ?[]const u8, buf: *sys.PathBuf) union(enum) { ok: []const u8, missing: []const u8 } {
    if (data_arg) |d| return .{ .ok = d };
    const found = default_data.defaultData(buf, world.env, world.darwin) catch |err| switch (err) {
        error.NameTooLong => return .{ .missing = "the default data directory's path is too long: give --data." },
    };
    return if (found) |d| .{ .ok = d } else .{ .missing = "no data directory: give --data, or set RAVINE_DATA or HOME." };
}

/// Carries out `ravine engine relay`, and returns its exit code.
pub fn runEngine(world: *const World, data_arg: ?[]const u8) u8 {
    const name = "ravine engine relay";
    var data_buf: sys.PathBuf = undefined;
    const data = switch (dataOf(world, data_arg, &data_buf)) {
        .ok => |d| d,
        .missing => |why| return fail(world, name, why, .failed),
    };
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/run/engine.sock", .{std.mem.trimEnd(u8, data, "/")}) catch |err| switch (err) {
        error.NameTooLong => return fail(world, name, "the data directory's path is too long for its socket.", .failed),
    };
    // A write to a side that closed is an error to read, not the end of the process.
    ssh.proxy.ignoreSigpipe();
    const conn = socket.connect(path) catch |err| switch (err) {
        error.SocketPathTooLong => return fail(world, name, "the data directory's path is too long for its socket.", .failed),
        error.EngineUnreachable => return fail(world, name, "no engine answers on the data directory's socket of this host. Start ravine-engine here, or give --data.", .engine_unreachable),
    };
    defer sys.close(conn);
    // The engine is this user's, as the kernel says, before one byte of the other machine
    // reaches it: another user's socket is never written to.
    if (!socket.peerIs(conn, sys.geteuid())) return fail(world, name, "the socket's other end is not an engine of your user: nothing was sent to it.", .failed);
    ssh.proxy.relay(.{ .stdin = world.stdin, .stdout = world.stdout }, conn) catch |err| switch (err) {
        error.RelayFailed => return fail(world, name, "the connection to the engine broke.", .failed),
    };
    return 0;
}

/// Carries out `ravine proxy-vm <computer>`, and returns its exit code.
pub fn runComputer(world: *const World, data_arg: ?[]const u8, computer: u64) u8 {
    const name = "ravine proxy-vm";
    var data_buf: sys.PathBuf = undefined;
    const data = switch (dataOf(world, data_arg, &data_buf)) {
        .ok => |d| d,
        .missing => |why| return fail(world, name, why, .failed),
    };
    ssh.proxy.ignoreSigpipe();
    const helpers: ssh.reach.Helpers = .{ .data_dir = data };
    const conn = helpers.reach().connect(computer) catch |err| switch (err) {
        error.Unreachable => return fail(world, name, "no computer answers on this host: it is not running, or its helper is gone.", .engine_unreachable),
        error.Refused => return fail(world, name, "the computer's helper gave no connection to its SSH server.", .failed),
    };
    defer sys.close(conn);
    ssh.proxy.relay(.{ .stdin = world.stdin, .stdout = world.stdout }, conn) catch |err| switch (err) {
        error.RelayFailed => return fail(world, name, "the connection to the computer broke.", .failed),
    };
    return 0;
}

/// Says `message` on standard error, which ssh shows on the machine that asked, and gives the
/// exit code.
fn fail(world: *const World, name: []const u8, message: []const u8, exit: Exit) u8 {
    say: {
        world.err.print("{s}: {s}\n", .{ name, message }) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(exit);
}

const testing = std.testing;
const c = std.c;

fn testWorld(err_w: *std.Io.Writer, out_w: *std.Io.Writer, stdin: sys.Fd, stdout: sys.Fd) World {
    return .{ .gpa = testing.allocator, .out = out_w, .err = err_w, .env = default_data.Env.process, .stdin = stdin, .stdout = stdout };
}

test "with no engine and no computer on the host, the relays carry nothing and say so" {
    var err_buf: [512]u8 = undefined;
    var out_buf: [16]u8 = undefined;
    var ends: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    defer sys.close(ends[0]);
    {
        var err_w: std.Io.Writer = .fixed(&err_buf);
        var out_w: std.Io.Writer = .fixed(&out_buf);
        const world = testWorld(&err_w, &out_w, ends[1], ends[1]);
        try testing.expectEqual(@as(u8, 3), runEngine(&world, "/nonexistent-ravine-data"));
        try testing.expect(std.mem.startsWith(u8, err_w.buffered(), "ravine engine relay: no engine answers"));
        try testing.expectEqual(@as(usize, 0), out_w.buffered().len);
    }
    {
        var err_w: std.Io.Writer = .fixed(&err_buf);
        var out_w: std.Io.Writer = .fixed(&out_buf);
        const world = testWorld(&err_w, &out_w, ends[1], ends[1]);
        try testing.expectEqual(@as(u8, 3), runComputer(&world, "/nonexistent-ravine-data", 4));
        try testing.expect(std.mem.startsWith(u8, err_w.buffered(), "ravine proxy-vm: no computer answers"));
        try testing.expectEqual(@as(usize, 0), out_w.buffered().len);
    }
    // Nothing was written to the session either.
    sys.close(ends[1]);
    var one: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try sys.readFull(ends[0], &one));
}

const ComputerRun = struct {
    world: *const World,
    data: []const u8,
    code: u8 = 255,

    fn go(self: *ComputerRun) void {
        self.code = runComputer(self.world, self.data, 7);
    }
};

test "proxy-vm carries the computer's SSH connection, as its helper gives it, both ways to its end" {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "/tmp/ravine-relay-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(data);
    var dir_buf: sys.PathBuf = undefined;
    const helpers_dir = try sys.pathZ(&dir_buf, "{s}/h", .{data});
    try sys.mkdirPrivate(helpers_dir);
    var sock_buf: [socket.path_len_max + 1]u8 = undefined;
    const sock_path = try socket.helperSocketPath(&sock_buf, data, 7);
    defer {
        sys.unlink(sock_path) catch {};
        sys.rmdir(helpers_dir) catch {};
        sys.rmdir(data) catch {};
    }
    // The computer's SSH server, and the helper that passes the connection to it.
    var computer: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &computer));
    var helper: ssh.reach.FakeHelper = .{ .listen_fd = -1, .give = computer[1] };
    try helper.start(sock_path);
    defer helper.finish();

    // The session's two pipes: what ssh writes to the relay, and what the relay writes back.
    var in: [2]sys.Fd = undefined;
    var out: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&in));
    try testing.expectEqual(@as(c_int, 0), c.pipe(&out));
    var err_buf: [256]u8 = undefined;
    var out_buf: [16]u8 = undefined;
    var err_w: std.Io.Writer = .fixed(&err_buf);
    var out_w: std.Io.Writer = .fixed(&out_buf);
    const world = testWorld(&err_w, &out_w, in[0], out[1]);
    var run: ComputerRun = .{ .world = &world, .data = data };
    const t = try std.Thread.spawn(.{}, ComputerRun.go, .{&run});
    try sys.writeAll(in[1], "SSH-2.0-mac\r\n");
    var buf: [13]u8 = undefined;
    try testing.expectEqual(@as(usize, 13), try sys.readFull(computer[0], &buf));
    try testing.expectEqualStrings("SSH-2.0-mac\r\n", &buf);
    try sys.writeAll(computer[0], "SSH-2.0-box\r\n");
    try testing.expectEqual(@as(usize, 13), try sys.readFull(out[0], &buf));
    try testing.expectEqualStrings("SSH-2.0-box\r\n", &buf);
    // The helper was asked for the computer's SSH server, and the session's end ends the relay.
    try testing.expectEqualStrings(ssh.reach.request, helper.got[0..helper.got_len]);
    sys.close(computer[1]);
    sys.close(computer[0]);
    t.join();
    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expectEqual(@as(usize, 0), err_w.buffered().len);
    try testing.expectEqual(@as(usize, 0), out_w.buffered().len);
    for ([_]sys.Fd{ in[0], in[1], out[0], out[1] }) |fd| sys.close(fd);
}
