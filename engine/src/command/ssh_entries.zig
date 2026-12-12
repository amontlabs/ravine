//! `ravine ssh-entries [--data <dir>]`: this machine's computers, as another machine writes
//! their SSH entries from (`multi-host-fleet`). ssh runs it on a host for the `ravine host
//! sync-ssh` of the machine that registered it, and it prints one line a computer, in the order
//! of their ids, after a first line that names the form (`ssh/fleet.zig`):
//!
//! ```
//! ravine-ssh-entries 1
//! 3 api ravine AAAAC3NzaC1lZDI1NTE5AAAAI...
//! 5 try-bun ravine -
//! ```
//!
//! A computer's id, its name as ssh takes it, the user in it, and the host key pinned for it in
//! `{data}/computers/<id>/ssh/known_hosts`, or `-` when none is pinned yet. A host key is public,
//! and nothing else of the computer is read: no key that signs in, and no secret.
//!
//! The computers and the user are the engine's to say (`computers list`, `computers ssh_info`),
//! so the engine must run. A computer the engine gives no SSH access to has no line. It is no
//! command of the API and takes no `--json`. It prints the whole listing or nothing, and exits 0
//! when it did; 3 when no engine answers; 2 for any other failure.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const ssh = @import("ssh");
const client_mod = @import("client");
const calls = @import("calls.zig");
const table = @import("table.zig");

const api = engine.api;
const sys = io.sys;
const default_data = io.default_data;
const fleet = ssh.fleet;
const Exit = table.Exit;
const World = calls.World;
const Writer = std.Io.Writer;

/// The largest `known_hosts` of a computer that is read: one line of it is Ravine's.
const known_hosts_max = 4096;
/// How long `ssh-entries` waits for a running computer's helper to pin its host key on connect.
const pin_timeout_ms: i32 = 3_000;

const ListedItem = struct {
    id: u64,
    running: bool,

    fn lessThan(_: void, a: ListedItem, b: ListedItem) bool {
        return a.id < b.id;
    }
};

/// Carries out `ravine ssh-entries`, and returns its exit code.
pub fn run(world: *const World, data_arg: ?[]const u8) u8 {
    var data_buf: sys.PathBuf = undefined;
    const data = data_arg orelse (default_data.defaultData(&data_buf, world.env, world.darwin) catch |err| switch (err) {
        error.NameTooLong => return fail(world, "the default data directory's path is too long: give --data.", .failed),
    }) orelse return fail(world, "no data directory: give --data, or set RAVINE_DATA or HOME.", .failed);
    // Written whole once every computer is read: a listing cut short is never taken for one.
    var listing: Writer.Allocating = .init(world.gpa);
    defer listing.deinit();
    list(world, std.mem.trimEnd(u8, data, "/"), &listing.writer) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.EngineUnreachable => return fail(world, "no engine answers on the data directory's socket of this host. Start ravine-engine here, or give --data.", .engine_unreachable),
        error.VersionUnsupported => return fail(world, "the engine of this host speaks another protocol than this command's: update Ravine here.", .failed),
        error.ProtocolViolation, error.OutcomeUnknown, error.Unauthenticated, error.HistoryChanged => return fail(world, "the engine of this host did not answer as the protocol says.", .failed),
        error.SocketPathTooLong => return fail(world, "the data directory's path is too long for its socket.", .failed),
        error.Refused => return fail(world, "the engine of this host refused to list its computers.", .failed),
    };
    world.out.writeAll(listing.written()) catch |err| switch (err) {
        error.WriteFailed => return @backingInt(Exit.failed),
    };
    world.out.flush() catch |err| switch (err) {
        error.WriteFailed => return @backingInt(Exit.failed),
    };
    return 0;
}

const ListError = client_mod.Error || Writer.Error || error{Refused};

/// Writes the listing of the computers of the engine whose data is at `data`.
fn list(world: *const World, data: []const u8, w: *Writer) ListError!void {
    const rc = try client_mod.ReadClient.openAt(world.gpa, .{ .local = data }, calls.optionsFor(world, false));
    defer rc.close();
    const reply = try rc.readReply(&.{ .computers = .list });
    defer world.gpa.destroy(reply);
    const rows = switch (client_mod.replyAs(.computers_list, reply)) {
        .answer => |v| v.rows.constSlice(),
        .refused => return error.Refused,
        .other => return error.ProtocolViolation,
    };
    var items: [@FieldType(api.ComputerList, "rows").capacity]ListedItem = undefined;
    for (rows, 0..) |*row, i| {
        const running = switch (row.state) {
            .running => true,
            .setting_up, .stopped, .starting, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => false,
        };
        items[i] = .{ .id = @backingInt(row.id), .running = running };
    }
    std.mem.sort(ListedItem, items[0..rows.len], {}, ListedItem.lessThan);
    const helpers: ssh.reach.Helpers = .{ .data_dir = data, .timeout_ms = pin_timeout_ms };

    try w.writeAll(fleet.form_line ++ "\n");
    for (items[0..rows.len]) |item| {
        const id = item.id;
        const info_reply = try rc.readReply(&.{ .computers = .{ .ssh_info = .{ .computer = @fromBackingInt(@intCast(id)) } } });
        defer world.gpa.destroy(info_reply);
        const info = switch (client_mod.replyAs(.computers_ssh_info, info_reply)) {
            .answer => |v| v,
            // A computer ssh does not reach, or one dropped since it was listed, has no line.
            .refused => continue,
            .other => return error.ProtocolViolation,
        };
        const name = info.ssh_alias.slice();
        const user = info.user.slice();
        if (!ssh.names.validAlias(name) or !ssh.names.validUser(user)) continue;
        var key_buf: [known_hosts_max]u8 = undefined;
        var key = pinnedKey(&key_buf, data, id);
        if (key == null and item.running) {
            // A running computer with no pinned key yet (such as a fresh fork): trigger the
            // helper's host-key pin on port 22, close the descriptor immediately, and re-read.
            if (helpers.reach().connect(id)) |fd| {
                sys.close(fd);
            } else |err| switch (err) {
                error.Unreachable, error.Refused => {},
            }
            key = pinnedKey(&key_buf, data, id);
        }
        try fleet.writeLine(w, .{ .id = id, .name = name, .user = user, .key = key });
    }
}

/// The base64 of the host key pinned for the computer `id` of the engine at `data`: the key of
/// the line `ravine-<id> ssh-ed25519 <base64>` of its `known_hosts`, read into `buf`. Null when
/// the file is not there, does not read, or holds no such line.
fn pinnedKey(buf: *[known_hosts_max]u8, data: []const u8, id: u64) ?[]const u8 {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/computers/c-{x:0>16}/ssh/known_hosts", .{ data, id }) catch |err| switch (err) {
        error.NameTooLong => return null,
    };
    const fd = sys.open(path, .read) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return null,
    };
    defer sys.close(fd);
    const n = sys.readFull(fd, buf) catch |err| switch (err) {
        error.ReadFailed => return null,
    };
    var name_buf: [32]u8 = undefined;
    const alias = std.fmt.bufPrint(&name_buf, "ravine-{d} ", .{id}) catch |err| switch (err) {
        error.NoSpaceLeft => return null,
    };
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, alias)) continue;
        if (ssh.clients.keyOf(line[alias.len..])) |key| return key;
    }
    return null;
}

/// Says `message` on standard error, which ssh shows on the machine that asked, and gives the
/// exit code.
fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    say: {
        world.err.print("ravine ssh-entries: {s}\n", .{message}) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(exit);
}

const testing = std.testing;

test "with no engine on the host, nothing is listed and it is said" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = default_data.Env.process };
    world.client.retries = 0;
    try testing.expectEqual(@as(u8, 3), run(&world, "/nonexistent-ravine-data"));
    try testing.expectEqualStrings("", out.written());
    try testing.expect(std.mem.startsWith(u8, err.written(), "ravine ssh-entries: no engine answers"));
}

test "a computer's pinned host key is the one of Ravine's line of its known_hosts, and no other" {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "/tmp/ravine-ssh-entries-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(data);
    var dirs: [3]sys.PathBuf = undefined;
    const computers = try sys.pathZ(&dirs[0], "{s}/computers", .{data});
    const computer = try sys.pathZ(&dirs[1], "{s}/c-0000000000000007", .{computers});
    const ssh_dir = try sys.pathZ(&dirs[2], "{s}/ssh", .{computer});
    for ([_][:0]const u8{ computers, computer, ssh_dir }) |dir| try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/known_hosts", .{ssh_dir});
    defer {
        sys.unlink(file) catch {};
        for ([_][:0]const u8{ ssh_dir, computer, computers, data }) |dir| sys.rmdir(dir) catch {};
    }
    var pair = try ssh.keygen.generateFromSeed(testing.allocator, @splat(7), 1, "");
    defer pair.deinit(testing.allocator);
    const key = ssh.clients.keyOf(pair.public_line).?;
    var buf: [known_hosts_max]u8 = undefined;
    // No file: none is pinned.
    try testing.expect(pinnedKey(&buf, data, 7) == null);
    var text_buf: [512]u8 = undefined;
    try sys.writeFileAtomic(ssh_dir, "known_hosts", try std.fmt.bufPrint(&text_buf, "ravine-7 ssh-ed25519 {s}\n", .{key}));
    try testing.expectEqualStrings(key, pinnedKey(&buf, data, 7).?);
    // The line of another computer, of a host of the user's, or one that is no key, is not it.
    try testing.expect(pinnedKey(&buf, data, 8) == null);
    try sys.writeFileAtomic(ssh_dir, "known_hosts", try std.fmt.bufPrint(&text_buf, "ravine-70 ssh-ed25519 {s}\ngithub.com ssh-ed25519 {s}\nravine-7 ssh-rsa AAAA\n", .{ key, key }));
    try testing.expect(pinnedKey(&buf, data, 7) == null);
    try sys.writeFileAtomic(ssh_dir, "known_hosts", "ravine-7 ssh-ed25519 KEPT\n");
    try testing.expect(pinnedKey(&buf, data, 7) == null);
}
