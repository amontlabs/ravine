//! `ravine store status` and `ravine store grow <size-gib>`: the store a Linux host keeps its
//! computers' disks in (`fork-shares-disk-blocks-v3`). A host whose own filesystem cannot share
//! blocks, such as ext4, is set up once with a store file of a fixed size, and this is how it is
//! shown and grown while its computers run. A Mac, and a Linux host on XFS or Btrfs, share
//! blocks themselves and have no store file.
//!
//! The command carries the request to what does the work, and prints what it says:
//!
//! - with `--host <name>`, `ravine store ...` run on that host over ssh, as every command of a
//!   host is (`reaching-a-host`);
//! - on this machine, the host's store program, `ravine-store` beside `ravine`, which the
//!   host's setup installs: `ravine-store status --data <dir>` and `ravine-store grow <size-gib>
//!   --data <dir>`. It is run by its path with its arguments as an array, and only when no one
//!   but root or the user can change it.
//!
//! Like `ravine proxy`, it is no action of the API and takes no `--json`. It exits with the code
//! of what it ran; 1 when this machine has no store to grow, or the host is not registered; 3
//! when the host does not answer; 2 for any other failure.

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");
const calls = @import("calls.zig");
const parse = @import("parse.zig");
const table = @import("table.zig");

const sys = io.sys;
const hosts = io.hosts;
const remote = io.remote;
const default_data = io.default_data;
const Exit = table.Exit;
const World = calls.World;

/// The store program's name, beside `ravine`.
pub const helper_name = "ravine-store";

/// Carries out `ravine store ...`, and returns its exit code.
pub fn run(world: *const World, data_arg: ?[]const u8, args: parse.StoreArgs) u8 {
    var data_buf: sys.PathBuf = undefined;
    const data = data_arg orelse (default_data.defaultData(&data_buf, world.env, world.darwin) catch |err| switch (err) {
        error.NameTooLong => return fail(world, "the default data directory's path is too long: give --data.", .failed),
    }) orelse return fail(world, "no data directory: give --data, or set RAVINE_DATA or HOME.", .failed);
    var gib_buf: [24]u8 = undefined;
    // The words after `ravine-store`, or after `ravine store` on a host.
    var words: [2][]const u8 = undefined;
    const request: []const []const u8 = switch (args.what) {
        .status => blk: {
            words[0] = "status";
            break :blk words[0..1];
        },
        .grow => |gib| blk: {
            words[0] = "grow";
            words[1] = std.fmt.bufPrint(&gib_buf, "{d}", .{gib}) catch |err| switch (err) {
                error.NoSpaceLeft => return fail(world, "the size is not one a store has.", .failed),
            };
            break :blk words[0..2];
        },
    };
    const session = if (args.host) |name| onHost(world, data, name, request) else here(world, data, request);
    const started = switch (session) {
        .started => |child| child,
        .ended => |code| return code,
    };
    // What it prints is printed here, as it comes.
    var buf: [4096]u8 = undefined;
    var wrote = true;
    while (true) {
        const got = sys.readSome(started.fd, &buf) catch |err| switch (err) {
            error.ReadFailed => break,
        };
        if (got == 0) break;
        if (!wrote) continue;
        world.out.writeAll(buf[0..got]) catch |err| switch (err) {
            // It is read to its end all the same, so that it is not stopped half way.
            error.WriteFailed => wrote = false,
        };
    }
    sys.close(started.fd);
    const ended = remote.wait(started.pid);
    world.out.flush() catch |err| switch (err) {
        error.WriteFailed => wrote = false,
    };
    if (!wrote) return @backingInt(Exit.failed);
    return switch (ended) {
        // ssh's own failure, 255, is a host that did not answer.
        .exited => |code| if (args.host != null and code == 255) fail(world, "the host does not answer over ssh.", .engine_unreachable) else code,
        .signalled, .gone => fail(world, "the store's command was stopped before it ended.", .failed),
    };
}

/// A command that runs, or the exit code of one that was not started.
const Session = union(enum) {
    started: remote.Child,
    ended: u8,
};

/// `ravine store <request>` on the registered host `name`, over ssh.
fn onHost(world: *const World, data: []const u8, name: []const u8, request: []const []const u8) Session {
    var registry = hosts.Registry.load(world.gpa, data) catch |err| switch (err) {
        error.OutOfMemory => return .{ .ended = fail(world, "out of memory.", .failed) },
        error.Damaged, error.ReadFailed, error.NameTooLong => return .{ .ended = fail(world, "the list of hosts, hosts.json in the data directory, could not be read.", .failed) },
    };
    defer registry.deinit();
    const h = registry.find(name) orelse return .{ .ended = fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused) };
    var command: [6][]const u8 = undefined;
    command[0] = "ravine";
    command[1] = "store";
    var n: usize = 2;
    for (request) |word| {
        command[n] = word;
        n += 1;
    }
    if (h.remote_data_dir) |d| {
        command[n] = "--data";
        command[n + 1] = d;
        n += 2;
    }
    const opts = calls.optionsFor(world, true);
    const child = remote.spawn(opts.ssh_path, h.ssh_target, command[0..n], opts.ssh_connect_timeout_s) catch |err| switch (err) {
        error.BadWord, error.SpawnFailed => return .{ .ended = fail(world, "the ssh session to the host could not be started.", .engine_unreachable) },
    };
    return .{ .started = child };
}

/// The path of this program as the system names it, links resolved; null when it cannot say.
fn selfPath(buf: *sys.PathBuf) ?[]const u8 {
    var raw: sys.PathBuf = undefined;
    if (sys.is_darwin) {
        var size: u32 = raw.len;
        if (std.c._NSGetExecutablePath(&raw, &size) != 0) return null;
    } else {
        const n = std.c.readlink("/proc/self/exe", &raw, raw.len);
        if (n <= 0 or n >= raw.len) return null;
        raw[@intCast(n)] = 0;
    }
    const given = std.mem.sliceTo(&raw, 0);
    return sys.realpath(raw[0..given.len :0], buf) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => null,
    };
}

/// The store program of this machine: the one the world names, or `ravine-store` beside this
/// program. Null when there is none, or it is a file someone else could have changed.
fn helperPath(world: *const World, buf: *sys.PathBuf) ?[:0]const u8 {
    const path: [:0]const u8 = world.store_helper orelse blk: {
        var self_buf: sys.PathBuf = undefined;
        const self = selfPath(&self_buf) orelse return null;
        const dir = std.fs.path.dirname(self) orelse return null;
        break :blk sys.pathZ(buf, "{s}/{s}", .{ dir, helper_name }) catch |err| switch (err) {
            error.NameTooLong => return null,
        };
    };
    return if (ssh.proxy.trustedBinary(path)) path else null;
}

/// `ravine-store <request> --data <data>` on this machine.
fn here(world: *const World, data: []const u8, request: []const []const u8) Session {
    var path_buf: sys.PathBuf = undefined;
    const path = helperPath(world, &path_buf) orelse {
        const none = "this machine has no store file: " ++ helper_name ++ ", which a Linux host whose own filesystem cannot share blocks is set up with, is not installed beside ravine. A Mac, and a Linux host on XFS or Btrfs, share blocks themselves.";
        if (request.len > 1) return .{ .ended = fail(world, none ++ " There is nothing to grow.", .refused) };
        say: {
            world.out.writeAll("This machine has no store file: " ++ helper_name ++ ", which a Linux host whose own filesystem cannot share blocks is set up with, is not installed beside ravine. A Mac, and a Linux host on XFS or Btrfs, share blocks themselves: the computers' disks are in the data directory.\n") catch break :say;
            world.out.flush() catch break :say;
        }
        return .{ .ended = 0 };
    };
    // Each argument ended by a zero byte, in memory this call holds until the program runs.
    var text: [sys.path_max + 64]u8 = undefined;
    var argv: [6]?[*:0]const u8 = @splat(null);
    var used: usize = 0;
    var n: usize = 1;
    argv[0] = path.ptr;
    const tail = [_][]const u8{ "--data", std.mem.trimEnd(u8, data, "/") };
    for ([_][]const []const u8{ request, &tail }) |part| {
        for (part) |word| {
            if (used + word.len + 1 > text.len) return .{ .ended = fail(world, "the data directory's path is too long.", .failed) };
            @memcpy(text[used .. used + word.len], word);
            text[used + word.len] = 0;
            argv[n] = @ptrCast(text[used..].ptr);
            used += word.len + 1;
            n += 1;
        }
    }
    const child = remote.run(path, @ptrCast(&argv)) catch |err| switch (err) {
        error.SpawnFailed => return .{ .ended = fail(world, "the store's program could not be started.", .failed) },
    };
    return .{ .started = child };
}

/// Says `message` on standard error, and gives the exit code.
fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    say: {
        world.err.print("ravine store: {s}\n", .{message}) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(exit);
}

const testing = std.testing;
const Writer = std.Io.Writer;

const Ran = struct {
    code: u8,
    out: []u8,
    err: []u8,

    fn deinit(self: *const Ran) void {
        testing.allocator.free(self.out);
        testing.allocator.free(self.err);
    }
};

fn runStore(data: []const u8, args: parse.StoreArgs, helper: ?[:0]const u8, ssh_path: ?[:0]const u8) !Ran {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = default_data.Env.process, .store_helper = helper };
    if (ssh_path) |p| world.client.ssh_path = p;
    const code = run(&world, data, args);
    const o = try out.toOwnedSlice();
    errdefer testing.allocator.free(o);
    return .{ .code = code, .out = o, .err = try err.toOwnedSlice() };
}

fn tmpData(buf: *sys.PathBuf) ![:0]const u8 {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const p = try sys.pathZ(buf, "/tmp/ravine-store-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(p);
    return p;
}

fn removeData(dir: [:0]const u8) void {
    const found = sys.listDir(testing.allocator, dir) catch return;
    defer sys.freeNames(testing.allocator, found);
    for (found) |name| {
        var buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        sys.unlink(child) catch continue;
    }
    sys.rmdir(dir) catch return;
}

fn script(dir: [:0]const u8, name: []const u8, body: []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    const path = try sys.pathZ(buf, "{s}/{s}", .{ dir, name });
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, "#!/bin/sh\n");
    try sys.writeAll(fd, body);
    try sys.chmod(path, 0o700);
    return path;
}

test "on this machine the store's program is run with the request and the data directory, and its exit is the command's" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    var helper_buf: sys.PathBuf = undefined;
    const helper = try script(data, "ravine-store", "echo \"store $*\"\n[ \"$1\" = grow ] && exit 5\nexit 0\n", &helper_buf);
    {
        const ran = try runStore(data, .{ .what = .status }, helper, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        var want: [sys.path_max + 64]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "store status --data {s}\n", .{data}), ran.out);
    }
    {
        const ran = try runStore(data, .{ .what = .{ .grow = 40 } }, helper, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 5), ran.code);
        var want: [sys.path_max + 64]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "store grow 40 --data {s}\n", .{data}), ran.out);
    }
    // A program others could have changed is not run: the machine has no store to grow.
    try sys.chmod(helper, 0o722);
    const ran = try runStore(data, .{ .what = .{ .grow = 40 } }, helper, null);
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 1), ran.code);
    try testing.expectEqualStrings("", ran.out);
}

test "a machine with no store program says it has no store file, and grows nothing" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    const none: [:0]const u8 = "/nonexistent/ravine-store";
    {
        const ran = try runStore(data, .{ .what = .status }, none, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.out, "This machine has no store file"));
    }
    const ran = try runStore(data, .{ .what = .{ .grow = 10 } }, none, null);
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 1), ran.code);
    try testing.expectEqualStrings("", ran.out);
    try testing.expect(std.mem.startsWith(u8, ran.err, "ravine store: this machine has no store file"));
    try testing.expect(std.mem.endsWith(u8, ran.err, "There is nothing to grow.\n"));
}

test "with --host the request is run as ravine store on that host, over ssh, with its data directory" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    var reg: hosts.Registry = .init(testing.allocator);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "me@devbox", .remote_data_dir = "/srv/ravine", .added_at_ns = 1 });
    try reg.add(.{ .name = "mini", .ssh_target = "mini", .added_at_ns = 2 });
    try reg.save(testing.allocator, data);
    var ssh_buf: sys.PathBuf = undefined;
    const fake = try remote.writeFakeSsh(data, "ssh", "echo \"$RAVINE_TARGET: $*\"\n[ \"$RAVINE_TARGET\" = mini ] && exit 255\nexit 0", &ssh_buf);
    {
        const ran = try runStore(data, .{ .what = .{ .grow = 80 }, .host = "devbox" }, null, fake);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try testing.expectEqualStrings("me@devbox: ravine store grow 80 --data /srv/ravine\n", ran.out);
    }
    {
        // A host ssh does not reach: said so, with the exit of a host that does not answer.
        const ran = try runStore(data, .{ .what = .status, .host = "mini" }, null, fake);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 3), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.err, "ravine store: the host does not answer over ssh."));
    }
    const ran = try runStore(data, .{ .what = .status, .host = "nowhere" }, null, fake);
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 1), ran.code);
    try testing.expect(std.mem.startsWith(u8, ran.err, "ravine store: no host is registered under this name"));
}
