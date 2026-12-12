//! Shared host SSH sync, entry cleanup and platform inspection used by both `ravine host`
//! (`command/host_ssh.zig`, `command/host.zig`) and `libravine_client` (`client/c.zig`), so the
//! Mac app and the CLI write the exact same `remote.conf`, pinned keys and refusals.

const std = @import("std");
const io = @import("io");
const clients = @import("clients.zig");
const fleet = @import("fleet.zig");

const sys = io.sys;
const hosts = io.hosts;
const remote = io.remote;

/// How an SSH session to a host is spawned.
pub const RunOpts = struct {
    ssh_path: [:0]const u8 = remote.ssh_default,
    connect_timeout_s: u16 = 10,
};

/// What a command run on a host printed, and how it ended.
pub const Said = struct {
    text: []u8,
    /// Whether it printed more than was read: what was read is then no whole answer.
    cut: bool,
    /// Whether it was given its whole input.
    sent: bool,
    ended: remote.Ended,
};

/// How a command run on a host went.
pub const Went = enum { done, unreachable_host, failed };

pub fn wentOf(said: *const Said) Went {
    return switch (said.ended) {
        // ssh's own failure, 255, is a host that did not answer.
        .exited => |code| switch (code) {
            0 => if (said.cut or !said.sent) .failed else .done,
            255 => .unreachable_host,
            1...254 => .failed,
        },
        .signalled, .gone => .failed,
    };
}

/// The words of `<ravine> <words...> [--data <dir>]` as run on `h`, in `out`.
pub fn commandOn(out: *[6][]const u8, h: *const hosts.Host, words: []const []const u8) []const []const u8 {
    out[0] = h.remote_ravine_path orelse "ravine";
    var n: usize = 1;
    for (words) |word| {
        out[n] = word;
        n += 1;
    }
    if (h.remote_data_dir) |d| {
        out[n] = "--data";
        out[n + 1] = d;
        n += 2;
    }
    return out[0..n];
}

/// Runs `command` on the host `h` over ssh, gives it `input` on its standard input, and reads
/// what it prints, `max` bytes of it at most. Null when the session could not be started.
pub fn runOn(
    gpa: std.mem.Allocator,
    opts: RunOpts,
    h: *const hosts.Host,
    command: []const []const u8,
    input: []const u8,
    max: usize,
) error{OutOfMemory}!?Said {
    const session = remote.spawn(opts.ssh_path, h.ssh_target, command, opts.connect_timeout_s) catch |err| switch (err) {
        error.BadWord, error.SpawnFailed => return null,
    };
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var cut = false;
    // A session that ended before it read its input says so by how it ended.
    var sent = true;
    if (input.len > 0) sys.writeAll(session.fd, input) catch |err| switch (err) {
        error.WriteFailed => sent = false,
    };
    var buf: [4096]u8 = undefined;
    while (sent) {
        const got = sys.readSome(session.fd, &buf) catch |err| switch (err) {
            error.ReadFailed => break,
        };
        if (got == 0) break;
        const room = max - text.items.len;
        if (got > room) cut = true;
        text.appendSlice(gpa, buf[0..@min(got, room)]) catch |err| switch (err) {
            error.OutOfMemory => {
                sys.close(session.fd);
                remote.reap(session.pid);
                return error.OutOfMemory;
            },
        };
    }
    sys.close(session.fd);
    const ended = remote.wait(session.pid);
    return .{ .text = try text.toOwnedSlice(gpa), .cut = cut, .sent = sent, .ended = ended };
}

/// What `uname -sm` answered on a host: the first two words, in lowercase.
pub const Uname = struct {
    os_buf: [hosts.meta_max]u8 = undefined,
    os_len: usize = 0,
    arch_buf: [hosts.meta_max]u8 = undefined,
    arch_len: usize = 0,

    pub fn os(self: *const Uname) ?[]const u8 {
        return if (self.os_len == 0) null else self.os_buf[0..self.os_len];
    }

    pub fn arch(self: *const Uname) ?[]const u8 {
        return if (self.arch_len == 0) null else self.arch_buf[0..self.arch_len];
    }

    fn keep(buf: *[hosts.meta_max]u8, word: []const u8) usize {
        if (word.len > buf.len) return 0;
        for (word, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
        return word.len;
    }
};

/// Runs `uname -sm` on `ssh_target` over ssh. Null when ssh reaches no host or fails.
pub fn probePlatform(opts: RunOpts, ssh_target: []const u8) ?Uname {
    const session = remote.spawn(opts.ssh_path, ssh_target, &.{ "uname", "-sm" }, opts.connect_timeout_s) catch |err| switch (err) {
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

/// Ensures this machine has its SSH identity in `{real_data}/base/` and writes the public key
/// line ending in `'\n'` into `buf`.
pub fn ensureIdentityLine(gpa: std.mem.Allocator, real_data: []const u8, buf: *[clients.line_len + 1]u8) clients.IdentityError![]const u8 {
    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{real_data});
    const key = try clients.ensureIdentity(gpa, base, buf[0..clients.line_len]);
    buf[key.len] = '\n';
    return buf[0 .. key.len + 1];
}

/// What syncing one host over SSH produced.
pub const HostSyncResult = union(enum) {
    done: struct {
        kept: fleet.Kept,
        /// Output printed by `ravine host authorize-key` on the host; owned by caller.
        authorize_text: []u8,
    },
    spawn_failed,
    unreachable_host,
    authorize_failed,
    entries_failed,
    unknown_form,
    damaged_listing,
    write_failed,
};

/// Sends this machine's public key `key_line` to `h`, fetches `ssh-entries`, and keeps what `h`
/// listed in `{real_data}/ssh/remote/<host>/`.
pub fn syncHost(
    gpa: std.mem.Allocator,
    opts: RunOpts,
    real_data: []const u8,
    h: *const hosts.Host,
    key_line: []const u8,
) error{OutOfMemory}!HostSyncResult {
    var words: [6][]const u8 = undefined;
    const auth_said = try runOn(gpa, opts, h, commandOn(&words, h, &.{ "host", "authorize-key" }), key_line, 4096) orelse {
        return .spawn_failed;
    };
    errdefer gpa.free(auth_said.text);
    switch (wentOf(&auth_said)) {
        .done => {},
        .unreachable_host => {
            gpa.free(auth_said.text);
            return .unreachable_host;
        },
        .failed => {
            gpa.free(auth_said.text);
            return .authorize_failed;
        },
    }
    const entries_said = try runOn(gpa, opts, h, commandOn(&words, h, &.{"ssh-entries"}), "", fleet.listing_max) orelse {
        gpa.free(auth_said.text);
        return .spawn_failed;
    };
    defer gpa.free(entries_said.text);
    switch (wentOf(&entries_said)) {
        .done => {},
        .unreachable_host => {
            gpa.free(auth_said.text);
            return .unreachable_host;
        },
        .failed => {
            gpa.free(auth_said.text);
            return .entries_failed;
        },
    }
    const kept = fleet.keep(gpa, real_data, h.name, entries_said.text) catch |err| {
        gpa.free(auth_said.text);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnknownForm => .unknown_form,
            error.Damaged, error.TooMany => .damaged_listing,
            error.BadHost, error.WriteFailed, error.ReadFailed, error.NameTooLong => .write_failed,
        };
    };
    return .{ .done = .{ .kept = kept, .authorize_text = auth_said.text } };
}

/// Writes `{real_data}/ssh/remote.conf` for every registered host of `registry` (optionally
/// excluding `skip_host`).
pub fn writeRemoteConf(
    gpa: std.mem.Allocator,
    real_data: []const u8,
    registry: *const hosts.Registry,
    skip_host: ?[]const u8,
    ravine_path: []const u8,
    user_config: ?[:0]const u8,
) fleet.ConfError!fleet.Written {
    var names: [hosts.hosts_max][]const u8 = undefined;
    var n: usize = 0;
    for (registry.hosts.items) |*h| {
        if (skip_host) |skip| if (std.mem.eql(u8, h.name, skip)) continue;
        names[n] = h.name;
        n += 1;
    }
    return fleet.writeConf(gpa, real_data, names[0..n], ravine_path, user_config);
}

const testing = std.testing;
const testdir = @import("testdir.zig");

test "commandOn uses configured remote_ravine_path and remote_data_dir when set" {
    var words: [6][]const u8 = undefined;
    const plain: hosts.Host = .{ .name = "devbox", .ssh_target = "me@devbox", .added_at_ns = 1 };
    const w1 = commandOn(&words, &plain, &.{"ssh-entries"});
    try testing.expectEqual(@as(usize, 2), w1.len);
    try testing.expectEqualStrings("ravine", w1[0]);
    try testing.expectEqualStrings("ssh-entries", w1[1]);

    const custom: hosts.Host = .{
        .name = "devbox",
        .ssh_target = "me@devbox",
        .remote_data_dir = "/srv/ravine",
        .remote_ravine_path = "/home/u/.local/bin/ravine",
        .added_at_ns = 1,
    };
    const w2 = commandOn(&words, &custom, &.{ "host", "authorize-key" });
    try testing.expectEqual(@as(usize, 5), w2.len);
    try testing.expectEqualStrings("/home/u/.local/bin/ravine", w2[0]);
    try testing.expectEqualStrings("host", w2[1]);
    try testing.expectEqualStrings("authorize-key", w2[2]);
    try testing.expectEqualStrings("--data", w2[3]);
    try testing.expectEqualStrings("/srv/ravine", w2[4]);
}

test "probePlatform parses uname -sm in lowercase and returns null on failure" {
    var td = try testdir.make();
    defer td.remove();
    var ok_buf: sys.PathBuf = undefined;
    const ok_ssh = try remote.writeFakeSsh(td.path(), "ssh-mac", "echo 'Darwin arm64'", &ok_buf);
    const mac = probePlatform(.{ .ssh_path = ok_ssh }, "me@mini").?;
    try testing.expectEqualStrings("darwin", mac.os().?);
    try testing.expectEqualStrings("arm64", mac.arch().?);

    var fail_buf: sys.PathBuf = undefined;
    const fail_ssh = try remote.writeFakeSsh(td.path(), "ssh-fail", "exit 255", &fail_buf);
    try testing.expect(probePlatform(.{ .ssh_path = fail_ssh }, "me@mini") == null);
}
