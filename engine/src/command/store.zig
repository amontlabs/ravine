//! `ravine store status` and `ravine store grow <size-gib>`: the store a Linux host keeps its
//! computers' disks in (`fork-shares-disk-blocks-v3`). A host whose own filesystem cannot share
//! blocks, such as ext4, is set up once with a store file of a fixed size, and this is how it is
//! shown and grown while its computers run. A Mac, and a Linux host on XFS or Btrfs, share
//! blocks themselves and have no store file.
//!
//! - On this machine, `status` says what the data directory is stored on and `grow` makes its
//!   store file larger, both through `io.xfs_store`. Growing is root's alone: anyone else is
//!   refused before anything changes, and told the command to run as root.
//! - With `--host <name>`, `ravine store ...` is run on that host over ssh, as every command of
//!   a host is (`reaching-a-host`), and what it prints is printed here.
//!
//! Like `ravine proxy`, it is no action of the API and takes no `--json`. It exits 0 when done; 1
//! when what was asked is refused with nothing changed, a machine with no store file to grow, a
//! size that is not larger, a growth not run as root, or a host that is not registered; 3 when the
//! host does not answer; 2 for any other failure. With `--host` it exits with the code of the
//! command run there.

const std = @import("std");
const io = @import("io");
const calls = @import("calls.zig");
const parse = @import("parse.zig");
const self_program = @import("self.zig");
const table = @import("table.zig");

const sys = io.sys;
const hosts = io.hosts;
const remote = io.remote;
const xfs = io.xfs_store;
const default_data = io.default_data;
const Exit = table.Exit;
const World = calls.World;
const Writer = std.Io.Writer;

/// The script that makes a store file, and grows one, as root.
const setup_script = "engine/scripts/linux-setup-xfs-store.sh";

/// Carries out `ravine store ...`, and returns its exit code.
pub fn run(world: *const World, data_arg: ?[]const u8, args: parse.StoreArgs) u8 {
    var data_buf: sys.PathBuf = undefined;
    const data = calls.resolveDataDir(world, data_arg, &data_buf, "ravine store") orelse return @backingInt(Exit.failed);
    if (args.host) |name| return onHost(world, data, name, args);
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}", .{trimmed(data)}) catch |err| switch (err) {
        error.NameTooLong => return fail(world, "the data directory's path is too long.", .failed),
    };
    const code = switch (args.what) {
        .status => status(world, dir),
        .grow => |gib| grow(world, dir, gib),
    } catch |err| switch (err) {
        error.WriteFailed => return @backingInt(Exit.failed),
    };
    world.out.flush() catch |err| switch (err) {
        error.WriteFailed => return @backingInt(Exit.failed),
    };
    return code;
}

/// `data` without the slashes after it; `/` stays itself.
fn trimmed(data: []const u8) []const u8 {
    const cut = std.mem.trimEnd(u8, data, "/");
    return if (cut.len == 0 and data.len > 0) data[0..1] else cut;
}

const gib_bytes: u64 = 1 << 30;

/// A size in GiB, to one decimal, rounded down.
const Gib = struct {
    bytes: u64,

    pub fn format(self: Gib, w: *Writer) Writer.Error!void {
        try w.print("{d}.{d} GiB", .{ self.bytes / gib_bytes, (self.bytes % gib_bytes) * 10 / gib_bytes });
    }
};

fn gibOf(bytes: u64) Gib {
    return .{ .bytes = bytes };
}

/// What the directory `dir` is stored on, or the exit code once it is said why it cannot be told.
fn storedOn(world: *const World, dir: [:0]const u8) union(enum) { ok: xfs.Status, failed: u8 } {
    const found = xfs.status(dir) catch |err| switch (err) {
        error.NotFound => return .{ .failed = fail(world, "the data directory is not there. The engine makes it when it first starts; --data names another.", .failed) },
        error.Unavailable => return .{ .failed = fail(world, "the system did not say what the data directory is stored on.", .failed) },
    };
    return .{ .ok = found };
}

/// `ravine store status` on this machine.
fn status(world: *const World, dir: [:0]const u8) Writer.Error!u8 {
    const found = switch (storedOn(world, dir)) {
        .ok => |s| s,
        .failed => |code| return code,
    };
    try writeStatus(world.out, dir, &found);
    return 0;
}

/// Says what the data directory `dir` is stored on: its file system and where it is mounted,
/// its size and free room, whether it can share blocks, and its store file when it has one.
fn writeStatus(w: *Writer, dir: []const u8, s: *const xfs.Status) Writer.Error!void {
    try w.print("Data directory: {s}\n", .{dir});
    const type_name = if (s.type_name.len > 0) s.type_name.slice() else @tagName(s.filesystem);
    try w.print("File system: {s}", .{type_name});
    if (s.mount_point.len > 0) try w.print(", mounted at {s}", .{s.mount_point.slice()});
    if (s.source.len > 0) try w.print(" from {s}", .{s.source.slice()});
    try w.print("\nSize: {f}, {f} free\n", .{ gibOf(s.total_bytes), gibOf(s.free_bytes) });
    try w.writeAll(switch (s.filesystem.sharing()) {
        .always => "Block sharing: yes. A fork shares its source's blocks.\n",
        .when_made_so => "Block sharing: only if this XFS was made with reflink. The engine asks the file system when it starts, and does not start without it.\n",
        .never => "Block sharing: no. The engine does not start on this file system: " ++ setup_script ++ " init makes a store file that shares blocks.\n",
        .unknown => "Block sharing: not known for this file system. The engine asks it when it starts, and does not start without it.\n",
    });
    if (s.backing_file) |*file| {
        try w.print("Store file: {s}\n", .{file.slice()});
        try w.writeAll(if (s.growable())
            "Growable: yes. ravine store grow <size-gib> makes it larger while computers run, as root.\n"
        else
            "Growable: no. ravine store grow grows an XFS store file only.\n");
    } else {
        try w.writeAll("Store file: none. The computers' disks are on the file system itself, which is grown with its own tools.\n");
    }
}

/// `ravine store grow <gib>` on this machine: the store is made `gib` GiB large.
fn grow(world: *const World, dir: [:0]const u8, gib: u64) Writer.Error!u8 {
    const grown = xfs.growStore(dir, .{ .to = gib * gib_bytes }) catch |err| return growRefused(world, dir, gib, err);
    try world.out.print("The store grew from {f} to {f}. Its file grew from {f} to {f}.\n", .{
        gibOf(grown.total_before), gibOf(grown.total_after), gibOf(grown.file_before), gibOf(grown.file_after),
    });
    return 0;
}

/// Says why the store of `dir` was not grown to `gib` GiB, and what to do, and gives the exit
/// code.
fn growRefused(world: *const World, dir: [:0]const u8, gib: u64, err: xfs.GrowError) u8 {
    var text: [2 * sys.path_max + 512]u8 = undefined;
    var w: Writer = .fixed(&text);
    const exit: Exit = switch (err) {
        error.NotFound => return fail(world, "the data directory is not there. The engine makes it when it first starts; --data names another.", .failed),
        error.Unsupported => return fail(world, "this machine has no store file: a Mac shares blocks itself, and its computers' disks are in the data directory. There is nothing to grow.", .refused),
        error.NotAStoreFile => return fail(world, "the data directory is not on a store file, an XFS file system kept in one file: there is nothing to grow. A file system on a drive of its own is grown with its own tools. ravine store status says what the directory is on.", .refused),
        error.NoSpace => return fail(world, "the drive that holds the store's file has no room for it at that size. Nothing was changed.", .refused),
        error.ToolMissing => return fail(world, "losetup or xfs_growfs is not installed: install util-linux and xfsprogs, and run this again.", .failed),
        error.Failed => return fail(world, "a step of the growth failed. The store is as large as it was or larger, never smaller: run the same command again.", .failed),
        error.NotLarger => blk: {
            // The size it has, when the system still says it.
            const now: ?u64 = if (xfs.status(dir)) |s| s.total_bytes else |status_err| switch (status_err) {
                error.NotFound, error.Unavailable => null,
            };
            sayNotLarger(&w, gib, now) catch |write_err| switch (write_err) {
                // A message longer than the buffer is cut.
                error.WriteFailed => {},
            };
            break :blk .refused;
        },
        error.NeedsRoot => blk: {
            var self_buf: sys.PathBuf = undefined;
            sayNeedsRoot(&w, self_program.path(&self_buf) orelse "ravine", dir, gib) catch |write_err| switch (write_err) {
                error.WriteFailed => {},
            };
            break :blk .refused;
        },
    };
    return fail(world, w.buffered(), exit);
}

fn sayNotLarger(w: *Writer, gib: u64, now: ?u64) Writer.Error!void {
    try w.print("{d} GiB is not larger than the store", .{gib});
    if (now) |bytes| try w.print(", which holds {f}", .{gibOf(bytes)});
    try w.writeAll(". A store only grows, by 1 MiB at least: give its new size in GiB. Nothing was changed.");
}

/// The two commands that grow the store as root: this program, by its path since root's `PATH`
/// may not hold it, and the setup script.
fn sayNeedsRoot(w: *Writer, program: []const u8, dir: []const u8, gib: u64) Writer.Error!void {
    try w.writeAll("growing a store is root's alone, and nothing was changed. Run one of:\n");
    try w.print("  sudo {s} store grow {d} --data {s}\n", .{ program, gib, dir });
    try w.print("  sudo " ++ setup_script ++ " grow {s} {d}G", .{ dir, gib });
}

/// `ravine store <request>` on the registered host `name`, over ssh: what it prints there is
/// printed here as it comes, and its exit code is this command's.
fn onHost(world: *const World, data: []const u8, name: []const u8, args: parse.StoreArgs) u8 {
    var registry = hosts.Registry.load(world.gpa, data) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.Damaged, error.ReadFailed, error.NameTooLong => return fail(world, "the list of hosts, hosts.json in the data directory, could not be read.", .failed),
    };
    defer registry.deinit();
    const h = registry.find(name) orelse return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused);
    var gib_buf: [24]u8 = undefined;
    var command: [6][]const u8 = undefined;
    command[0] = h.remote_ravine_path orelse "ravine";
    command[1] = "store";
    var n: usize = 3;
    switch (args.what) {
        .status => command[2] = "status",
        .grow => |gib| {
            command[2] = "grow";
            command[3] = std.fmt.bufPrint(&gib_buf, "{d}", .{gib}) catch |err| switch (err) {
                error.NoSpaceLeft => return fail(world, "the size is not one a store has.", .failed),
            };
            n = 4;
        },
    }
    if (h.remote_data_dir) |d| {
        command[n] = "--data";
        command[n + 1] = d;
        n += 2;
    }
    const opts = calls.optionsFor(world, true);
    const started = remote.spawn(opts.ssh_path, h.ssh_target, command[0..n], opts.ssh_connect_timeout_s) catch |err| switch (err) {
        error.BadWord, error.SpawnFailed => return fail(world, "the ssh session to the host could not be started.", .engine_unreachable),
    };
    const deadline = calls.within(switch (args.what) {
        .status => world.server_limits.ready(opts.ssh_connect_timeout_s),
        .grow => world.server_limits.finish_ms,
    });
    // All the time a connection to it may take.
    const connecting = calls.within(world.server_limits.ready(opts.ssh_connect_timeout_s));
    var pulse: remote.Pulse = .start(opts.ssh_path, h.ssh_target, opts.ssh_connect_timeout_s, world.server_limits.pulse);
    defer pulse.end();
    var said = false;
    var silent = false;
    switch (remote.first(started.fd, deadline, &pulse)) {
        .said => said = true,
        .nothing => {},
        .gone => silent = true,
    }
    // What it prints is printed here, as it comes. A session that breaks is told by its exit.
    const wrote = if (silent) true else calls.passOn(world.out, started.fd, .text, deadline) catch |err| switch (err) {
        error.ReadFailed => true,
        error.TimedOut => timed_out: {
            silent = true;
            break :timed_out true;
        },
    };
    sys.close(started.fd);
    const ended = (if (silent) null else remote.waitUntil(started.pid, deadline)) orelse {
        remote.reap(started.pid);
        return stoppedAnswering(world, args.what);
    };
    if (!wrote) return @backingInt(Exit.failed);
    // The server's own `ravine` knows no name of it to put in the commands it gives.
    switch (ended) {
        .exited => |code| switch (args.what) {
            .status => if (code == 0) say(world, calls.said_on_server ++ "\n", .{ name, calls.flagOf(name) }),
            .grow => if (code == 1) say(world, "The server {s} said this: a command it gives is run there.\n", .{name}),
        },
        .signalled, .gone => {},
    }
    return switch (ended) {
        // ssh's own failure, 255, is a host that did not answer, or, of one that had been reached, a
        // way to it that was cut: it goes on with what it was asked. Its word shows it was, or the time.
        .exited => |code| if (code != 255)
            code
        else if (said or connecting.expired())
            stoppedAnswering(world, args.what)
        else
            fail(world, "the host does not answer over ssh.", .engine_unreachable),
        .signalled, .gone => fail(world, "the store's command was stopped before it ended.", .failed),
    };
}

/// Says that a server which had been reached is there no more, and gives the exit code.
fn stoppedAnswering(world: *const World, what: @FieldType(parse.StoreArgs, "what")) u8 {
    return fail(world, switch (what) {
        .status => "the server stopped answering.",
        .grow => "the server stopped answering, and its store may have grown: ravine store status with the same --server says how large it is.",
    }, .engine_unreachable);
}

/// Says on standard error what is no failure: that it cannot be written changes nothing.
fn say(world: *const World, comptime fmt: []const u8, args: anytype) void {
    world.err.print(fmt, args) catch return;
    world.err.flush() catch return;
}

/// Says `message` on standard error, and gives the exit code.
fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    return calls.failMsg(world, "ravine store", message, exit);
}

const testing = std.testing;

const Ran = struct {
    code: u8,
    out: []u8,
    err: []u8,

    fn deinit(self: *const Ran) void {
        testing.allocator.free(self.out);
        testing.allocator.free(self.err);
    }
};

fn runStore(data: []const u8, args: parse.StoreArgs, ssh_path: ?[:0]const u8) !Ran {
    return runStoreWithin(data, args, ssh_path, null);
}

/// As `runStore`, waiting `limit_ms` for each step of a server when it is given.
fn runStoreWithin(data: []const u8, args: parse.StoreArgs, ssh_path: ?[:0]const u8, limit_ms: ?u32) !Ran {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = default_data.Env.process };
    if (ssh_path) |p| world.client.ssh_path = p;
    if (limit_ms) |ms| world.server_limits = .{ .ready_ms = ms, .stall_ms = ms, .finish_ms = ms, .build_ms = ms };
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

fn textOf(bytes: []const u8) xfs.Text {
    var t: xfs.Text = .{};
    @memcpy(t.buf[0..bytes.len], bytes);
    t.len = bytes.len;
    return t;
}

test "on this machine status says what the data directory is stored on, asked of the system itself" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    // A slash after the directory names the same one.
    var slash_buf: sys.PathBuf = undefined;
    for ([_][]const u8{ data, try sys.pathZ(&slash_buf, "{s}/", .{data}) }) |given| {
        const ran = try runStore(given, .{ .what = .status }, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try testing.expectEqualStrings("", ran.err);
        var want_buf: [sys.path_max + 32]u8 = undefined;
        try testing.expect(std.mem.startsWith(u8, ran.out, try std.fmt.bufPrint(&want_buf, "Data directory: {s}\nFile system: ", .{data})));
        for ([_][]const u8{ ", mounted at /", "\nSize: ", " GiB free\n", "\nBlock sharing: ", "\nStore file: " }) |part| {
            try testing.expect(std.mem.indexOf(u8, ran.out, part) != null);
        }
        if (sys.is_darwin) {
            try testing.expect(std.mem.indexOf(u8, ran.out, "File system: apfs, ") != null);
            try testing.expect(std.mem.indexOf(u8, ran.out, "Block sharing: yes.") != null);
            try testing.expect(std.mem.indexOf(u8, ran.out, "Store file: none.") != null);
        }
    }
    // A directory that is not there is said so, and nothing is printed of it.
    const ran = try runStore("/nonexistent-ravine-data", .{ .what = .status }, null);
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 2), ran.code);
    try testing.expectEqualStrings("", ran.out);
    try testing.expect(std.mem.startsWith(u8, ran.err, "ravine store: the data directory is not there."));
}

test "status names a store file and says it grows, and says of ext4 that the engine does not start on it" {
    var buf: [2048]u8 = undefined;
    var store: xfs.Status = .{
        .filesystem = .xfs,
        .total_bytes = 64 * gib_bytes - (64 << 20),
        .free_bytes = 51 * gib_bytes + gib_bytes / 4,
        .mount_point = textOf("/home/u/.local/share/ravine"),
        .source = textOf("/dev/loop7"),
        .type_name = textOf("xfs"),
        .backing_file = textOf("/home/u/.local/share/ravine.xfs"),
    };
    {
        var w: Writer = .fixed(&buf);
        try writeStatus(&w, "/home/u/.local/share/ravine", &store);
        try testing.expectEqualStrings(
            \\Data directory: /home/u/.local/share/ravine
            \\File system: xfs, mounted at /home/u/.local/share/ravine from /dev/loop7
            \\Size: 63.9 GiB, 51.2 GiB free
            \\Block sharing: only if this XFS was made with reflink. The engine asks the file system when it starts, and does not start without it.
            \\Store file: /home/u/.local/share/ravine.xfs
            \\Growable: yes. ravine store grow <size-gib> makes it larger while computers run, as root.
            \\
        , w.buffered());
    }
    // The same file under another file system is no store this command grows.
    store.filesystem = .btrfs;
    store.type_name = textOf("btrfs");
    {
        var w: Writer = .fixed(&buf);
        try writeStatus(&w, "/d", &store);
        try testing.expect(std.mem.indexOf(u8, w.buffered(), "Block sharing: yes.") != null);
        try testing.expect(std.mem.indexOf(u8, w.buffered(), "Growable: no.") != null);
    }
    const ext4: xfs.Status = .{ .filesystem = .ext4, .total_bytes = 2 * gib_bytes, .free_bytes = 0, .mount_point = textOf("/"), .source = textOf("/dev/sda6"), .type_name = textOf("ext4") };
    var w: Writer = .fixed(&buf);
    try writeStatus(&w, "/home/u/.local/share/ravine", &ext4);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "File system: ext4, mounted at / from /dev/sda6\nSize: 2.0 GiB, 0.0 GiB free\n") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "Block sharing: no. The engine does not start on this file system: engine/scripts/linux-setup-xfs-store.sh init") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "Store file: none.") != null);
}

test "a growth that is refused says why and what to run, with nothing changed" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    const Case = struct { err: xfs.GrowError, code: u8, says: []const u8 };
    for ([_]Case{
        .{ .err = error.NeedsRoot, .code = 1, .says = "ravine store: growing a store is root's alone, and nothing was changed. Run one of:\n  sudo /" },
        .{ .err = error.NotLarger, .code = 1, .says = "ravine store: 80 GiB is not larger than the store, which holds " },
        .{ .err = error.NotAStoreFile, .code = 1, .says = "ravine store: the data directory is not on a store file" },
        .{ .err = error.Unsupported, .code = 1, .says = "ravine store: this machine has no store file" },
        .{ .err = error.NoSpace, .code = 1, .says = "ravine store: the drive that holds the store's file has no room" },
        .{ .err = error.ToolMissing, .code = 2, .says = "ravine store: losetup or xfs_growfs is not installed" },
        .{ .err = error.Failed, .code = 2, .says = "ravine store: a step of the growth failed." },
        .{ .err = error.NotFound, .code = 2, .says = "ravine store: the data directory is not there." },
    }) |case| {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        const world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = default_data.Env.process };
        try testing.expectEqual(case.code, growRefused(&world, data, 80, case.err));
        try testing.expectEqualStrings("", out.written());
        try testing.expect(std.mem.startsWith(u8, err.written(), case.says));
    }
    // The two commands that grow it as root name the size and the data directory.
    var text: [1024]u8 = undefined;
    var w: Writer = .fixed(&text);
    try sayNeedsRoot(&w, "/usr/local/bin/ravine", "/home/u/.local/share/ravine", 80);
    try testing.expectEqualStrings(
        \\growing a store is root's alone, and nothing was changed. Run one of:
        \\  sudo /usr/local/bin/ravine store grow 80 --data /home/u/.local/share/ravine
        \\  sudo engine/scripts/linux-setup-xfs-store.sh grow /home/u/.local/share/ravine 80G
    , w.buffered());
    w = .fixed(&text);
    try sayNotLarger(&w, 32, 64 * gib_bytes);
    try testing.expectEqualStrings("32 GiB is not larger than the store, which holds 64.0 GiB. A store only grows, by 1 MiB at least: give its new size in GiB. Nothing was changed.", w.buffered());
}

test "a machine whose data directory is on no store file grows nothing, and says which it is" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    const ran = try runStore(data, .{ .what = .{ .grow = 10 } }, null);
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 1), ran.code);
    try testing.expectEqualStrings("", ran.out);
    // A Mac has no store file at all; a Linux machine's temporary files are on none.
    const says = if (sys.is_darwin) "ravine store: this machine has no store file" else "ravine store: the data directory is not on a store file";
    try testing.expect(std.mem.startsWith(u8, ran.err, says));
    const gone = try runStore("/nonexistent-ravine-data", .{ .what = .{ .grow = 10 } }, null);
    defer gone.deinit();
    try testing.expectEqual(@as(u8, if (sys.is_darwin) 1 else 2), gone.code);
}

test "with --host the request is run as ravine store on that host, over ssh, with its data directory" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    var reg: hosts.Registry = .init(testing.allocator);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "me@devbox", .remote_data_dir = "/srv/ravine", .added_at_ns = 1 });
    try reg.add(.{ .name = "custom", .ssh_target = "me@custom", .remote_data_dir = "/srv/ravine", .remote_ravine_path = "/opt/ravine/bin/ravine", .added_at_ns = 2 });
    try reg.add(.{ .name = "mini", .ssh_target = "mini", .added_at_ns = 3 });
    try reg.save(testing.allocator, data);
    var ssh_buf: sys.PathBuf = undefined;
    const fake = try remote.writeFakeSsh(data, "ssh", "[ \"$RAVINE_TARGET\" = mini ] && exit 255\necho \"$RAVINE_TARGET: $*\"\ncase \"$*\" in *' grow 81 '*) exit 1;; esac\nexit 0", &ssh_buf);
    {
        // The commands of a refused growth are root's, on the server.
        const ran = try runStore(data, .{ .what = .{ .grow = 81 }, .host = "devbox" }, fake);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 1), ran.code);
        try testing.expectEqualStrings("The server devbox said this: a command it gives is run there.\n", ran.err);
    }
    {
        const ran = try runStore(data, .{ .what = .{ .grow = 80 }, .host = "devbox" }, fake);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try testing.expectEqualStrings("me@devbox: ravine store grow 80 --data /srv/ravine\n", ran.out);
    }
    {
        const ran = try runStore(data, .{ .what = .status, .host = "custom" }, fake);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try testing.expectEqualStrings("me@custom: /opt/ravine/bin/ravine store status --data /srv/ravine\n", ran.out);
        try testing.expectEqualStrings("The server custom said this: a ravine command it gives is run here with --server custom.\n", ran.err);
    }
    {
        // A host ssh does not reach: said so, with the exit of a host that does not answer.
        const ran = try runStore(data, .{ .what = .status, .host = "mini" }, fake);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 3), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.err, "ravine store: the host does not answer over ssh."));
    }
    const ran = try runStore(data, .{ .what = .status, .host = "nowhere" }, fake);
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 1), ran.code);
    try testing.expect(std.mem.startsWith(u8, ran.err, "ravine store: no host is registered under this name"));
}

test "a session cut while the server grows its store is not told as a server never reached" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    var reg: hosts.Registry = .init(testing.allocator);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "me@devbox", .added_at_ns = 1 });
    try reg.save(testing.allocator, data);
    // ssh ends with 255 for a session cut before the server said a word, and for one cut after.
    for ([_]struct { body: []const u8, within_ms: u32 }{
        .{ .body = "sleep 0.3\nexit 255", .within_ms = 100 },
        .{ .body = "echo 'The store'\nexit 255", .within_ms = 60_000 },
    }, 0..) |case, i| {
        var name_buf: [16]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const fake = try remote.writeFakeSsh(data, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{i}), case.body, &ssh_buf);
        var out: Writer.Discarding = .init(&.{});
        var err: Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        var world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = default_data.Env.process };
        world.client.ssh_path = fake;
        world.server_limits.ready_ms = case.within_ms;
        try testing.expectEqual(@as(u8, 3), run(&world, data, .{ .what = .{ .grow = 80 }, .host = "devbox" }));
        try testing.expect(std.mem.startsWith(u8, err.written(), "ravine store: the server stopped answering, and its store may have grown"));
    }
}

test "what a host prints reaches the terminal as text, never as a command to it" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    var reg: hosts.Registry = .init(testing.allocator);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "me@devbox", .added_at_ns = 1 });
    try reg.save(testing.allocator, data);
    var ssh_buf: sys.PathBuf = undefined;
    // The pause parts the two bytes of the last `é` between two reads.
    const fake = try remote.writeFakeSsh(data, "ssh", "printf 'Size: \\033[2J\\033]0;owned\\007\\302\\233 caf\\303\\251\\n\\303'\nsleep 0.2\nprintf '\\251\\n\\303'", &ssh_buf);
    const ran = try runStore(data, .{ .what = .status, .host = "devbox" }, fake);
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 0), ran.code);
    try testing.expectEqualStrings("Size: \\x1b[2J\\x1b]0;owned\\x07\\u{9b} café\né\n\\xc3", ran.out);
}

test "a server that stays connected and says nothing, or only noise, is left once its time passed" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    var reg: hosts.Registry = .init(testing.allocator);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "me@devbox", .added_at_ns = 1 });
    try reg.save(testing.allocator, data);
    // Silent; talking without an end; and one whose streams end while its ssh does not.
    for ([_][]const u8{ "exec sleep 6", "i=0; while [ $i -lt 120 ]; do echo noise; sleep 0.05; i=$((i+1)); done", "exec </dev/null >/dev/null\nexec sleep 6" }, 0..) |body, i| {
        var name_buf: [16]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const fake = try remote.writeFakeSsh(data, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{i}), body, &ssh_buf);
        for ([_]parse.StoreArgs{ .{ .what = .status, .host = "devbox" }, .{ .what = .{ .grow = 80 }, .host = "devbox" } }) |args| {
            const deadline = try io.socket.Deadline.afterMs(4_000);
            const ran = try runStoreWithin(data, args, fake, 200);
            defer ran.deinit();
            try testing.expect(!deadline.expired());
            try testing.expectEqual(@as(u8, 3), ran.code);
            try testing.expect(std.mem.startsWith(u8, ran.err, "ravine store: the server stopped answering"));
        }
    }
}
