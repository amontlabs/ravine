//! `ravine host add|list|remove|status`: the hosts this machine reaches beside itself
//! (`multi-host-fleet`), kept in `hosts.json` of the data directory. A host is another machine of
//! the user's, a Linux server or a Mac that stays on, reached over ssh on a network of their own
//! (`reaching-a-host`). Registering one changes nothing on it: its engine, its secrets and its
//! record stay its own, and this machine only learns where it is.
//!
//! `ravine host sync-ssh` and `ravine host authorize-key`, which make `ssh api.devbox` reach a
//! host's computer, are in `host_ssh.zig`. `sync-ssh` is the one command here that changes
//! something on a host: the host lets this machine's public key in.
//!
//! Like `ravine proxy`, these are setup commands of this machine, not actions of the API: they
//! take no `--json`, print plain text, and say what went wrong on standard error.
//!
//! Each exits 0 when done; 1 when what was asked is refused, a name taken or not registered; 3
//! when `status` found a host that does not answer; 2 for any other failure.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const client_mod = @import("client");
const calls = @import("calls.zig");
const host_ssh = @import("host_ssh.zig");
const parse = @import("parse.zig");
const table = @import("table.zig");

const api = engine.api;
const sys = io.sys;
const hosts = io.hosts;
const remote = io.remote;
const default_data = io.default_data;
const Exit = table.Exit;
const World = calls.World;
const Writer = std.Io.Writer;

/// What is said whenever a host is registered: where its secrets are, and who else reads them.
pub const secrets_disclosure =
    \\Each host keeps its own secrets. A secret you add on a host is stored on that host, not on
    \\this machine, and is never copied between hosts. On a Linux host, the host's root user can
    \\read the secrets stored there.
    \\
;

/// Carries out `ravine host ...`, and returns its exit code.
pub fn run(world: *const World, data_arg: ?[]const u8, args: parse.HostArgs) u8 {
    var data_buf: sys.PathBuf = undefined;
    const data = data_arg orelse (default_data.defaultData(&data_buf, world.env, world.darwin) catch |err| switch (err) {
        error.NameTooLong => return fail(world, "the default data directory's path is too long: give --data.", .failed),
    }) orelse return fail(world, "no data directory: give --data, or set RAVINE_DATA or HOME.", .failed);
    switch (args) {
        // Run on a host, which need hold no list of hosts of its own.
        .authorize_key => {
            const code = host_ssh.authorizeKey(world, data) catch |err| switch (err) {
                error.WriteFailed => @backingInt(Exit.failed),
            };
            world.out.flush() catch |err| switch (err) {
                error.WriteFailed => return @backingInt(Exit.failed),
            };
            return code;
        },
        .add, .list, .remove, .status, .sync_ssh => {},
    }
    var registry = hosts.Registry.load(world.gpa, data) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.Damaged => return fail(world, "hosts.json in the data directory is no list of hosts this command reads: nothing was done, and the file is left as it is.", .failed),
        error.ReadFailed, error.NameTooLong => return fail(world, "hosts.json in the data directory could not be read.", .failed),
    };
    defer registry.deinit();
    const code = act(world, data, &registry, args) catch |err| switch (err) {
        error.WriteFailed => @backingInt(Exit.failed),
        error.OutOfMemory => fail(world, "out of memory.", .failed),
    };
    world.out.flush() catch |err| switch (err) {
        error.WriteFailed => return @backingInt(Exit.failed),
    };
    return code;
}

fn act(world: *const World, data: []const u8, registry: *hosts.Registry, args: parse.HostArgs) (Writer.Error || error{OutOfMemory})!u8 {
    return switch (args) {
        .add => |a| add(world, data, registry, a.name, a.ssh_target, a.remote_data),
        .list => list(world, registry),
        .remove => |name| remove(world, data, registry, name),
        .status => |name| status(world, data, registry, name),
        .sync_ssh => |name| host_ssh.syncSsh(world, data, registry, name),
        // `run` carries it out before the list of hosts is read.
        .authorize_key => host_ssh.authorizeKey(world, data),
    };
}

fn add(world: *const World, data: []const u8, registry: *hosts.Registry, name: []const u8, target: []const u8, remote_data: ?[]const u8) (Writer.Error || error{OutOfMemory})!u8 {
    if (!hosts.validName(name)) return fail(world, "a host's name is 1 to 32 lowercase letters, digits and -, starting with a letter, and never local or localhost, which name this machine.", .refused);
    if (!hosts.validSshTarget(target)) return fail(world, "the ssh target is what ssh is given to reach the host, host or user@host: letters, digits, ., _ and -. A port or another option of the host goes in your SSH settings, under that name.", .refused);
    if (remote_data) |d| {
        if (!hosts.validRemoteData(d)) return fail(world, "--remote-data is the engine's data directory on the host: an absolute path of letters, digits, ., _, - and /.", .refused);
    }
    const now = sys.tryWallNs() catch |err| switch (err) {
        error.ClockFailed => return fail(world, "the clock could not be read.", .failed),
    };
    registry.add(.{ .name = name, .ssh_target = target, .remote_data_dir = remote_data, .added_at_ns = now }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Held to the same words above.
        error.Invalid => return fail(world, "the host's name, target or data directory is none a host takes.", .refused),
        error.Duplicate => return fail(world, "a host is already registered under this name: ravine host remove takes it out first.", .refused),
        error.Full => return fail(world, "the list of hosts is full.", .refused),
    };
    if (save(world, data, registry)) |code| return code;
    try world.out.print("Registered host {s}, reached over ssh as {s}. A computer of it is named <computer>.{s}, in ravine and in ssh.\n", .{ name, target, name });
    try world.out.print("Nothing was changed on the host. ravine host status says whether it answers. ravine host sync-ssh {s} sends it this machine's public SSH key and writes the SSH entries of its computers here.\n\n", .{name});
    try world.out.writeAll(secrets_disclosure);
    return 0;
}

fn remove(world: *const World, data: []const u8, registry: *hosts.Registry, name: []const u8) (Writer.Error || error{OutOfMemory})!u8 {
    if (!registry.remove(name)) return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused);
    if (save(world, data, registry)) |code| return code;
    try world.out.print("Removed host {s} from this machine's list. Nothing was changed on the host: its engine, its computers and its secrets are as they were.\n", .{name});
    // Its computers have no SSH entry here any more.
    if (host_ssh.dropHost(world, data, registry, name)) |code| return code;
    return 0;
}

/// Writes the list; the exit code when it could not be written.
fn save(world: *const World, data: []const u8, registry: *const hosts.Registry) ?u8 {
    registry.save(world.gpa, data) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.WriteFailed, error.NameTooLong => return fail(world, "hosts.json could not be written in the data directory: the list is as it was.", .failed),
    };
    return null;
}

/// A cell of a row of `list`.
fn cellOut(w: *Writer, cell: []const u8, width: usize, last: bool) Writer.Error!void {
    try w.writeAll(cell);
    if (last) return w.writeAll("\n");
    try w.splatByteAll(' ', width - cell.len + 2);
}

const columns = [_][]const u8{ "host", "ssh_target", "remote_data_dir", "os", "arch", "last_seen" };

fn cellsOf(h: *const hosts.Host, time_buf: *[30]u8) [columns.len][]const u8 {
    return .{
        h.name,
        h.ssh_target,
        h.remote_data_dir orelse "default",
        h.os orelse "-",
        h.arch orelse "-",
        if (h.last_seen_ns) |t| io.json.rfc3339(time_buf, t) else "never",
    };
}

fn list(world: *const World, registry: *const hosts.Registry) Writer.Error!u8 {
    const w = world.out;
    if (registry.hosts.items.len == 0) {
        try w.writeAll("No host is registered: every computer is this machine's. ravine host add <name> <ssh-target> registers one.\n");
        return 0;
    }
    var widths: [columns.len]usize = undefined;
    for (columns, 0..) |name, j| widths[j] = name.len;
    for (registry.hosts.items) |*h| {
        var time_buf: [30]u8 = undefined;
        for (cellsOf(h, &time_buf), 0..) |cell, j| widths[j] = @max(widths[j], cell.len);
    }
    for (columns, 0..) |name, j| try cellOut(w, name, widths[j], j + 1 == columns.len);
    for (registry.hosts.items) |*h| {
        var time_buf: [30]u8 = undefined;
        for (cellsOf(h, &time_buf), 0..) |cell, j| try cellOut(w, cell, widths[j], j + 1 == columns.len);
    }
    return 0;
}

/// What a host says it is: the first two words of `uname -sm`, in lowercase.
const Uname = struct {
    os_buf: [hosts.meta_max]u8 = undefined,
    os_len: usize = 0,
    arch_buf: [hosts.meta_max]u8 = undefined,
    arch_len: usize = 0,

    fn os(self: *const Uname) ?[]const u8 {
        return if (self.os_len == 0) null else self.os_buf[0..self.os_len];
    }

    fn arch(self: *const Uname) ?[]const u8 {
        return if (self.arch_len == 0) null else self.arch_buf[0..self.arch_len];
    }

    /// Keeps `word` in lowercase; a word longer than the list keeps is not kept.
    fn keep(buf: *[hosts.meta_max]u8, word: []const u8) usize {
        if (word.len > buf.len) return 0;
        for (word, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
        return word.len;
    }
};

/// Runs `uname -sm` on the host over ssh. Null when ssh reaches no host, or is refused by it.
fn probeSsh(world: *const World, h: *const hosts.Host) ?Uname {
    const opts = calls.optionsFor(world, true);
    const session = remote.spawn(opts.ssh_path, h.ssh_target, &.{ "uname", "-sm" }, opts.ssh_connect_timeout_s) catch |err| switch (err) {
        error.BadWord, error.SpawnFailed => return null,
    };
    var said: [128]u8 = undefined;
    var filled: usize = 0;
    while (filled < said.len) {
        const got = sys.readSome(session.fd, said[filled..]) catch |err| switch (err) {
            error.ReadFailed => break,
        };
        if (got == 0) break;
        filled += got;
    }
    sys.close(session.fd);
    switch (remote.wait(session.pid)) {
        .exited => |code| if (code != 0) return null,
        .signalled, .gone => return null,
    }
    var out: Uname = .{};
    var words = std.mem.tokenizeAny(u8, said[0..filled], " \t\r\n");
    if (words.next()) |first| out.os_len = Uname.keep(&out.os_buf, first);
    if (words.next()) |second| out.arch_len = Uname.keep(&out.arch_buf, second);
    return out;
}

/// What the engine of a host answered.
const EngineSeen = union(enum) {
    ok: struct { version: u16, computers: u16 },
    failed: client_mod.Error,
    refused: api.ErrorCode,
};

/// Opens a connection to the host's engine through its relay, which is the protocol's
/// handshake, and reads its status.
fn probeEngine(world: *const World, h: *const hosts.Host) error{OutOfMemory}!EngineSeen {
    const rc = client_mod.ReadClient.openAt(world.gpa, calls.targetOf(h), calls.optionsFor(world, true)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return .{ .failed = e },
    };
    defer rc.close();
    const r = rc.readReply(&.{ .engine = .status }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return .{ .failed = e },
    };
    defer world.gpa.destroy(r);
    return switch (client_mod.replyAs(.engine_status, r)) {
        .answer => |v| .{ .ok = .{ .version = v.version, .computers = v.computers_count } },
        .refused => |code| .{ .refused = code },
        .other => .{ .failed = error.ProtocolViolation },
    };
}

/// Says of each host asked whether ssh reaches it and whether its engine answers, with the
/// protocol it speaks, and keeps what the host said it is. A host that does not answer is said
/// so by name, and the others are still asked.
fn status(world: *const World, data: []const u8, registry: *hosts.Registry, only: ?[]const u8) (Writer.Error || error{OutOfMemory})!u8 {
    const w = world.out;
    if (only) |name| {
        if (registry.find(name) == null) return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused);
    } else if (registry.hosts.items.len == 0) {
        try w.writeAll("No host is registered: every computer is this machine's.\n");
        return 0;
    }
    var down: usize = 0;
    var seen_any = false;
    for (registry.hosts.items) |*h| {
        if (only) |name| {
            if (!std.mem.eql(u8, h.name, name)) continue;
        }
        const uname = probeSsh(world, h) orelse {
            down += 1;
            try w.print("{s}: unreachable. ssh {s} did not answer, or refused your key.\n", .{ h.name, h.ssh_target });
            continue;
        };
        try w.print("{s}: ssh answers ({s} {s}). ", .{ h.name, uname.os() orelse "unknown", uname.arch() orelse "unknown" });
        switch (try probeEngine(world, h)) {
            .ok => |e| {
                try w.print("Its engine answers: protocol {d}, {d} computer{s}.\n", .{ e.version, e.computers, if (e.computers == 1) "" else "s" });
                const now = sys.tryWallNs() catch |err| switch (err) {
                    error.ClockFailed => continue,
                };
                try registry.seen(h.name, now, uname.os(), uname.arch());
                seen_any = true;
            },
            .failed => |err| {
                down += 1;
                switch (err) {
                    error.EngineUnreachable => try w.writeAll("No engine answers there: start ravine-engine on the host, and have ravine on the PATH ssh gives a command.\n"),
                    error.VersionUnsupported => try w.print("Its engine speaks another protocol than this command's, {d}: update Ravine on one of the two.\n", .{api.version}),
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => try w.writeAll("Its engine did not answer as the protocol says.\n"),
                }
            },
            .refused => |code| {
                down += 1;
                try w.print("Its engine refused to say its status: {s}.\n", .{@tagName(code)});
            },
        }
    }
    try w.flush();
    // What the hosts said is kept, to show while one does not answer. A list that cannot be
    // written leaves what was just printed true.
    if (seen_any) {
        if (save(world, data, registry)) |code| return code;
    }
    return if (down == 0) 0 else @backingInt(Exit.engine_unreachable);
}

/// Says `message` on standard error, and gives the exit code.
fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    say: {
        world.err.print("ravine host: {s}\n", .{message}) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(exit);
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

fn runHost(data: []const u8, args: parse.HostArgs, ssh_path: ?[:0]const u8) !Ran {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = default_data.Env.process };
    if (ssh_path) |p| world.client.ssh_path = p;
    const code = run(&world, data, args);
    const o = try out.toOwnedSlice();
    errdefer testing.allocator.free(o);
    return .{ .code = code, .out = o, .err = try err.toOwnedSlice() };
}

fn tmpData(buf: *sys.PathBuf) ![:0]const u8 {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const p = try sys.pathZ(buf, "/tmp/ravine-host-{x}", .{std.mem.readInt(u64, &rnd, .little)});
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

test "a host is added once, listed, and removed, and adding one says who reads its secrets" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    {
        const none = try runHost(data, .list, null);
        defer none.deinit();
        try testing.expectEqual(@as(u8, 0), none.code);
        try testing.expect(std.mem.startsWith(u8, none.out, "No host is registered"));
    }
    {
        const added = try runHost(data, .{ .add = .{ .name = "devbox", .ssh_target = "me@devbox.ts.net", .remote_data = "/srv/ravine" } }, null);
        defer added.deinit();
        try testing.expectEqual(@as(u8, 0), added.code);
        try testing.expectEqualStrings("", added.err);
        try testing.expect(std.mem.indexOf(u8, added.out, "Registered host devbox, reached over ssh as me@devbox.ts.net.") != null);
        try testing.expect(std.mem.indexOf(u8, added.out, "<computer>.devbox") != null);
        // Said in plain words, every time a host is registered.
        try testing.expect(std.mem.indexOf(u8, added.out, "On a Linux host, the host's root user can\nread the secrets stored there.") != null);
        try testing.expect(std.mem.indexOf(u8, added.out, "is stored on that host, not on\nthis machine") != null);
    }
    {
        const again = try runHost(data, .{ .add = .{ .name = "devbox", .ssh_target = "other", .remote_data = null } }, null);
        defer again.deinit();
        try testing.expectEqual(@as(u8, 1), again.code);
        try testing.expectEqualStrings("", again.out);
        try testing.expect(std.mem.startsWith(u8, again.err, "ravine host: a host is already registered under this name"));
    }
    // A name, a target or a directory that is none a host takes is refused, and nothing is kept.
    const refused = [_]parse.HostArgs{
        .{ .add = .{ .name = "local", .ssh_target = "h", .remote_data = null } },
        .{ .add = .{ .name = "localhost", .ssh_target = "h", .remote_data = null } },
        .{ .add = .{ .name = "Dev", .ssh_target = "h", .remote_data = null } },
        .{ .add = .{ .name = "a.b", .ssh_target = "h", .remote_data = null } },
        .{ .add = .{ .name = "ok", .ssh_target = "-oProxyCommand=evil", .remote_data = null } },
        .{ .add = .{ .name = "ok", .ssh_target = "h; id", .remote_data = null } },
        .{ .add = .{ .name = "ok", .ssh_target = "h", .remote_data = "/a b" } },
        .{ .add = .{ .name = "ok", .ssh_target = "h", .remote_data = "relative" } },
        .{ .remove = "mini" },
        .{ .status = "mini" },
    };
    for (refused) |args| {
        const ran = try runHost(data, args, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 1), ran.code);
        try testing.expectEqualStrings("", ran.out);
        try testing.expect(std.mem.startsWith(u8, ran.err, "ravine host: "));
    }
    {
        const listed = try runHost(data, .list, null);
        defer listed.deinit();
        try testing.expectEqualStrings(
            \\host    ssh_target        remote_data_dir  os  arch  last_seen
            \\devbox  me@devbox.ts.net  /srv/ravine      -   -     never
            \\
        , listed.out);
    }
    {
        const removed = try runHost(data, .{ .remove = "devbox" }, null);
        defer removed.deinit();
        try testing.expectEqual(@as(u8, 0), removed.code);
        try testing.expect(std.mem.startsWith(u8, removed.out, "Removed host devbox"));
        var reg = try hosts.Registry.load(testing.allocator, data);
        defer reg.deinit();
        try testing.expectEqual(@as(usize, 0), reg.hosts.items.len);
    }
}

test "a list of hosts that does not read is never written over" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    try sys.writeFileAtomic(data, hosts.file_name, "not a list");
    for ([_]parse.HostArgs{ .list, .{ .add = .{ .name = "devbox", .ssh_target = "h", .remote_data = null } }, .{ .remove = "devbox" }, .{ .status = null } }) |args| {
        const ran = try runHost(data, args, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 2), ran.code);
        try testing.expectEqualStrings("", ran.out);
    }
    var file_buf: sys.PathBuf = undefined;
    const kept = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&file_buf, "{s}/{s}", .{ data, hosts.file_name }), 4096);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("not a list", kept);
}

test "status says a host ssh does not reach is unreachable, and one with no engine has none" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    {
        const added = try runHost(data, .{ .add = .{ .name = "devbox", .ssh_target = "devbox", .remote_data = null } }, null);
        added.deinit();
    }
    // An ssh that reaches nothing: the host is said unreachable, by name, and nothing is kept.
    var down_buf: sys.PathBuf = undefined;
    const down = try remote.writeFakeSsh(data, "ssh-down", "exit 255", &down_buf);
    {
        const ran = try runHost(data, .{ .status = null }, down);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 3), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.out, "devbox: unreachable."));
    }
    // An ssh that reaches the host, where no ravine answers: ssh is said to answer, the engine not.
    var up_buf: sys.PathBuf = undefined;
    const up = try remote.writeFakeSsh(data, "ssh-up", "if [ \"$1\" = uname ]; then echo 'Linux x86_64'; exit 0; fi\nexit 127", &up_buf);
    {
        const ran = try runHost(data, .{ .status = "devbox" }, up);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 3), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.out, "devbox: ssh answers (linux x86_64). No engine answers there"));
    }
    var reg = try hosts.Registry.load(testing.allocator, data);
    defer reg.deinit();
    try testing.expectEqual(@as(?i64, null), reg.find("devbox").?.last_seen_ns);
}
