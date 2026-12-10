//! The contract a helper's control socket keeps, probe by probe (`fakes-share-contract-tests`):
//! the same probes run against a live `managed.Runner` (`runner_test.zig`) and against the
//! engine's contract fake of the helper (`test/driver_contract_test.zig`), so the fake cannot
//! answer what the helper never would.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");

const sys = io.sys;
const socket = io.socket;
const control = daemon.control;

/// What a probe of the helper's socket is answered: the reply's kind.
pub const Want = enum { ok, bad_command, refused, failed };

pub const Error = error{ ContractAnswerWrong, UnexpectedReply };

fn replyKind(r: control.Reply) ?Want {
    return switch (r) {
        .ok => .ok,
        .err => |e| switch (e.code) {
            .bad_command => .bad_command,
            .refused => .refused,
            .failed => .failed,
            .frame_too_long => null,
        },
        .status, .link_requested, .port_finished, .paused_by_fault, .held, .yes_spent, .hold_ended, .listeners => null,
    };
}

/// Sends `cmd` on a connection of its own and fails unless its answer is of kind `want`.
pub fn expectAnswer(path: []const u8, cmd: control.Command, want: Want) !void {
    var cl: control.Client = undefined;
    try cl.open(path, sys.geteuid(), 5000);
    defer cl.close();
    try cl.send(cmd);
    const got = replyKind(try cl.next()) orelse return error.UnexpectedReply;
    if (got != want) return error.ContractAnswerWrong;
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
    try cl.open(path, sys.geteuid(), 5000);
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
    try cl.open(path, sys.geteuid(), 5000);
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

    // Held by its state: a checkpoint's id is newer than the last.
    try expectAnswer(path, .{ .checkpoint = .{ .id = 40 } }, .ok);
    try expectAnswer(path, .{ .checkpoint = .{ .id = 40 } }, .failed);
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
    var rnd: [2]u8 = undefined;
    try sys.randomBytes(&rnd);
    const port: u16 = 40000 + std.mem.readInt(u16, &rnd, .little) % 20000;
    var link_buf: [128]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "https://auth.example.com/o?redirect_uri=http://127.0.0.1:{d}/cb", .{port});
    try expectAnswer(path, .{ .open_port = .{ .port_id = 41, .link_url = link } }, .ok);
    try expectAnswer(path, .{ .open_port = .{ .port_id = 41, .link_url = link } }, .refused);
    try expectAnswer(path, .{ .open_port = .{ .port_id = 42, .link_url = "not a link" } }, .refused);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 41 } }, .ok);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 41 } }, .ok);
    // A forward or a preview out of its bounds; one of another generation, and one of an id
    // closed before, which no helper binds (`GenFence`, `Tombstone`). None of them binds a port.
    try expectAnswer(path, .{ .open_forward = .{ .port_id = 0, .guest_port = 3000, .host_port = 49152, .helper_gen = 1 } }, .bad_command);
    try expectAnswer(path, .{ .open_preview = .{ .port_id = 44, .host_port = 0, .helper_gen = 1 } }, .bad_command);
    const gen = try generation(path);
    try expectAnswer(path, .{ .open_forward = .{ .port_id = 45, .guest_port = 3000, .host_port = 49152, .helper_gen = gen + 1 } }, .refused);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 46 } }, .ok);
    try expectAnswer(path, .{ .open_forward = .{ .port_id = 46, .guest_port = 3000, .host_port = 49152, .helper_gen = gen } }, .refused);
    try expectAnswer(path, .{ .open_preview = .{ .port_id = 46, .host_port = 49152, .helper_gen = gen } }, .refused);
    // A fork of a checkpoint never taken forks nothing.
    try expectAnswer(path, .{ .fork = .{ .target_id = 777, .dest_dir = "/nowhere/c-00000000000f0e09" } }, .refused);
}

/// The probes for a helper whose machine has stopped and that still serves its socket: it still
/// opens and closes a sign-in port, which it takes before it looks at its state, and refuses to
/// pause a machine that is gone.
pub fn probeStopped(path: []const u8) !void {
    var rnd: [2]u8 = undefined;
    try sys.randomBytes(&rnd);
    const port: u16 = 40000 + std.mem.readInt(u16, &rnd, .little) % 20000;
    var link_buf: [128]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "https://auth.example.com/o?redirect_uri=http://127.0.0.1:{d}/cb", .{port});
    try expectAnswer(path, .{ .open_port = .{ .port_id = 43, .link_url = link } }, .ok);
    try expectAnswer(path, .{ .open_port = .{ .port_id = 43, .link_url = link } }, .refused);
    try expectAnswer(path, .{ .close_port = .{ .port_id = 43 } }, .ok);
    try expectAnswer(path, .pause, .refused);
    try expectAnswer(path, .@"resume", .refused);
}
