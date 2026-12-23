//! The contract a helper's control socket keeps, probe by probe (`fakes-share-contract-tests`):
//! the same probes run against a live `managed.Runner` (`runner_test.zig`) and against the
//! engine's contract fake of the helper (`test/driver_contract_test.zig`), so the fake cannot
//! answer what the helper never would.

const std = @import("std");
const c = std.c;
const io = @import("io");
const daemon = @import("helper_daemon");

const sys = io.sys;
const socket = io.socket;
const control = daemon.control;

/// What a probe of the helper's socket is answered: the reply's kind.
pub const Want = enum { ok, bad_command, refused, failed };

pub const Error = error{ ContractAnswerWrong, UnexpectedReply };

/// How long the helper has to answer: long, for a checkpoint and a fork flush files, and a disk
/// that other programs keep busy can hold a flush for half a minute. The answer ends the wait.
pub const answer_ms = 90_000;

fn replyKind(r: control.Reply) ?Want {
    return switch (r) {
        .ok => .ok,
        .err => |e| switch (e.code) {
            .bad_command => .bad_command,
            .refused => .refused,
            .failed => .failed,
            .frame_too_long => null,
        },
        .status, .link_requested, .port_finished, .paused_by_fault, .held, .yes_spent, .hold_ended, .listeners, .preview_opened => null,
    };
}

/// Sends `cmd` on a connection of its own and fails unless its answer is of kind `want`.
pub fn expectAnswer(path: []const u8, cmd: control.Command, want: Want) !void {
    var cl: control.Client = undefined;
    try cl.open(path, sys.geteuid(), answer_ms);
    defer cl.close();
    try cl.send(cmd);
    const got = replyKind(try cl.next()) orelse return error.UnexpectedReply;
    if (got != want) return error.ContractAnswerWrong;
}

/// Asks for keyed preview `id` on a connection of its own, and returns the key it is answered
/// with; null when it is refused.
fn openKeyed(path: []const u8, id: u64, host_port: u16, gen: u64) !?[64]u8 {
    var cl: control.Client = undefined;
    try cl.open(path, sys.geteuid(), answer_ms);
    defer cl.close();
    try cl.send(.{ .open_keyed_preview = .{ .port_id = id, .host_port = host_port, .helper_gen = gen } });
    switch (try cl.next()) {
        .preview_opened => |p| {
            if (control.keyOf(p.key) == null) return error.ContractAnswerWrong;
            return p.key[0..64].*;
        },
        .err => |e| switch (e.code) {
            .refused => return null,
            .bad_command, .failed, .frame_too_long => return error.ContractAnswerWrong,
        },
        .ok, .status, .link_requested, .port_finished, .paused_by_fault, .held, .yes_spent, .hold_ended, .listeners => return error.ContractAnswerWrong,
    }
}

const Keyed = struct { id: u64, host_port: u16, key: [64]u8 };

/// Opens a keyed preview at a port of the Mac nobody holds, under the first of the ids from `id`
/// that is not refused: another program may take a port first.
fn openKeyedSomewhere(path: []const u8, id: u64, gen: u64) !Keyed {
    for (0..8) |n| {
        const port = try anyPort();
        const key = try openKeyed(path, id + n, port, gen) orelse continue;
        return .{ .id = id + n, .host_port = port, .key = key };
    }
    return error.ContractAnswerWrong;
}

/// A port of the Mac's loopback that nobody held a moment ago, below those the Mac gives out by
/// itself. Taken at random, so that two probes at once seldom choose the same.
fn anyPort() !u16 {
    for (0..64) |_| {
        var rnd: [2]u8 = undefined;
        try sys.randomBytes(&rnd);
        const port = 40000 + std.mem.readInt(u16, &rnd, .little) % 9000;
        if (isFree(port)) return port;
    }
    return error.NoFreePort;
}

fn isFree(port: u16) bool {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return false;
    defer sys.close(fd);
    const addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    return c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) == 0;
}

/// Sends the raw `frame` on a connection of its own and fails unless the helper answers
/// `bad_command`.
pub fn expectBadFrame(path: []const u8, frame: []const u8) !void {
    const fd = try socket.connect(path);
    defer sys.close(fd);
    socket.setTimeouts(fd, 5000);
    try socket.sendAll(fd, frame);
    var buf: [256]u8 = undefined;
    const n = (try socket.recvSome(fd, &buf)) orelse return error.UnexpectedReply;
    if (std.mem.indexOf(u8, buf[0..n], "bad_command") == null) return error.ContractAnswerWrong;
}

/// The policy epoch the helper's `status` says it applies.
pub fn policyEpoch(path: []const u8) !u64 {
    var cl: control.Client = undefined;
    try cl.open(path, sys.geteuid(), answer_ms);
    defer cl.close();
    try cl.send(.status);
    return switch (try cl.next()) {
        .status => |s| s.policy_epoch,
        else => error.UnexpectedReply,
    };
}

/// The generation the helper's `status` says it is.
pub fn generation(path: []const u8) !u64 {
    var cl: control.Client = undefined;
    try cl.open(path, sys.geteuid(), answer_ms);
    defer cl.close();
    try cl.send(.status);
    return switch (try cl.next()) {
        .status => |s| s.generation,
        else => error.UnexpectedReply,
    };
}

/// Runs every probe on the helper whose socket is at `path`: a frame that is no command, and
/// every command out of its bounds, is `bad_command`; a resource that is not there, an operation
/// done twice, or a command the helper's state forbids, is refused or failed; each is set beside
/// the valid command it differs from, answered ok. The helper must be running, with no checkpoint
/// at or past id 40 and a policy applied older than epoch 50.
pub fn probe(path: []const u8) !void {
    // Not a command at all, and a command the protocol no longer has: the engine restores a
    // checkpoint's disk itself and starts a new helper.
    try expectBadFrame(path, "{\"no_such_command\":{}}\n");
    try expectBadFrame(path, "{\"restore\":{\"checkpoint_id\":1}}\n");
    // Out of their bounds, refused by the session before any target sees them.
    try expectAnswer(path, .{ .checkpoint = .{ .id = 0 } }, .bad_command);
    try expectAnswer(path, .{ .detach_secret = .{ .id = 0 } }, .bad_command);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 0 } }, .bad_command);
    try expectAnswer(path, .{ .fork = .{ .target_id = 1, .dest_dir = "relative/fork" } }, .bad_command);
    try expectAnswer(path, .{ .attach_secret = .{ .id = 9, .value = "v", .hosts = &.{"api.openai.com"}, .env_var = "lower_case" } }, .bad_command);
    try expectAnswer(path, .{ .apply_policy = .{ .epoch = 5, .mode = .limited, .hosts = &.{"not a host"} } }, .bad_command);
    try expectAnswer(path, .{ .open_port = .{ .port_id = 7, .link_url = "https://a.example/\x01" } }, .bad_command);

    // Held by its state: a checkpoint's id is newer than the last. Asked again for one it made, by an
    // engine that did not hear so, it says so again.
    for (0..2) |_| try expectAnswer(path, .{ .checkpoint = .{ .id = 40 } }, .ok);
    try expectAnswer(path, .{ .checkpoint = .{ .id = 39 } }, .failed);
    // A policy older than the one applied: a widening fails, a narrowing is already in force.
    try expectAnswer(path, .{ .apply_policy = .{ .epoch = 50, .mode = .limited } }, .ok);
    try expectAnswer(path, .{ .apply_policy = .{ .epoch = 49, .mode = .open, .narrowing = false } }, .failed);
    try expectAnswer(path, .{ .apply_policy = .{ .epoch = 49, .mode = .closed, .narrowing = true } }, .ok);
    // A policy at the epoch applied: a repeat is ok; one that would widen it is failed and
    // applies only what both allow; one that only takes away is applied and ok.
    try expectAnswer(path, .{ .apply_policy = .{ .epoch = 50, .mode = .limited } }, .ok);
    try expectAnswer(path, .{ .apply_policy = .{ .epoch = 50, .mode = .limited, .hosts = &.{"api.example.com"}, .narrowing = false } }, .failed);
    try expectAnswer(path, .{ .apply_policy = .{ .epoch = 50, .mode = .closed, .narrowing = true } }, .ok);
    try expectAnswer(path, .{ .apply_policy = .{ .epoch = 50, .mode = .limited } }, .failed);
    if (try policyEpoch(path) != 50) return error.ContractAnswerWrong;
    // A sign-in port opens once, on a link that parses, on a port of its own.
    const port = try anyPort();
    var link_buf: [128]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "https://auth.example.com/o?redirect_uri=http://127.0.0.1:{d}/cb", .{port});
    // Asked again for one it opened, it says so again; for another link, or once closed, it does not.
    for (0..2) |_| try expectAnswer(path, .{ .open_port = .{ .port_id = 41, .link_url = link } }, .ok);
    var other_buf: [128]u8 = undefined;
    const other = try std.fmt.bufPrint(&other_buf, "https://auth.example.com/o?redirect_uri=http://127.0.0.1:{d}/cb2", .{port});
    try expectAnswer(path, .{ .open_port = .{ .port_id = 41, .link_url = other } }, .refused);
    try expectAnswer(path, .{ .open_port = .{ .port_id = 42, .link_url = "not a link" } }, .refused);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 41 } }, .ok);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 41 } }, .ok);
    try expectAnswer(path, .{ .open_port = .{ .port_id = 41, .link_url = link } }, .refused);
    // A forward or a preview out of its bounds; one of another generation, and one of an id
    // closed before, which no helper binds (`GenFence`, `Tombstone`). None of them binds a port.
    try expectAnswer(path, .{ .open_forward = .{ .port_id = 0, .guest_port = 3000, .host_port = 49152, .helper_gen = 1 } }, .bad_command);
    try expectAnswer(path, .{ .open_preview = .{ .port_id = 44, .host_port = 0, .helper_gen = 1 } }, .bad_command);
    const gen = try generation(path);
    try expectAnswer(path, .{ .open_forward = .{ .port_id = 45, .guest_port = 3000, .host_port = 49152, .helper_gen = gen + 1 } }, .refused);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 46 } }, .ok);
    try expectAnswer(path, .{ .open_forward = .{ .port_id = 46, .guest_port = 3000, .host_port = 49152, .helper_gen = gen } }, .refused);
    try expectAnswer(path, .{ .open_preview = .{ .port_id = 46, .host_port = 49152, .helper_gen = gen } }, .refused);
    try expectAnswer(path, .{ .open_keyed_preview = .{ .port_id = 44, .host_port = 0, .helper_gen = gen } }, .bad_command);
    try expectAnswer(path, .{ .open_keyed_preview = .{ .port_id = 47, .host_port = 49152, .helper_gen = gen + 1 } }, .refused);
    try expectAnswer(path, .{ .open_keyed_preview = .{ .port_id = 46, .host_port = 49152, .helper_gen = gen } }, .refused);
    // A keyed preview is answered with its key: the same one each time it is asked while it is
    // open, never as a preview with no key, and another one once it was closed and one is opened
    // again.
    const preview = try openKeyedSomewhere(path, 50, gen);
    const same = try openKeyed(path, preview.id, preview.host_port, gen) orelse return error.ContractAnswerWrong;
    if (!std.mem.eql(u8, &preview.key, &same)) return error.ContractAnswerWrong;
    try expectAnswer(path, .{ .open_preview = .{ .port_id = preview.id, .host_port = preview.host_port, .helper_gen = gen } }, .refused);
    try expectAnswer(path, .{ .close_port = .{ .port_id = preview.id } }, .ok);
    if (try openKeyed(path, preview.id, preview.host_port, gen) != null) return error.ContractAnswerWrong;
    const next = try openKeyedSomewhere(path, 60, gen);
    if (std.mem.eql(u8, &preview.key, &next.key)) return error.ContractAnswerWrong;
    try expectAnswer(path, .{ .close_port = .{ .port_id = next.id } }, .ok);
    // A fork of a checkpoint never taken forks nothing.
    try expectAnswer(path, .{ .fork = .{ .target_id = 777, .dest_dir = "/nowhere/c-00000000000f0e09" } }, .refused);
}

/// The probes for a helper whose machine has stopped and that still serves its socket: it still
/// opens and closes a sign-in port, which it takes before it looks at its state, and refuses to
/// pause a machine that is gone.
pub fn probeStopped(path: []const u8) !void {
    const port = try anyPort();
    var link_buf: [128]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "https://auth.example.com/o?redirect_uri=http://127.0.0.1:{d}/cb", .{port});
    for (0..2) |_| try expectAnswer(path, .{ .open_port = .{ .port_id = 43, .link_url = link } }, .ok);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 43 } }, .ok);
    try expectAnswer(path, .pause, .refused);
    try expectAnswer(path, .@"resume", .refused);
}
