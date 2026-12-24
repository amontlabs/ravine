//! The exhaustive search: every state the core reaches within a bound, breadth first, and every
//! law on every transition between them.
//!
//! A random history meets what chance brings. The search leaves nothing to chance within its
//! bound: from each state it holds it makes every move of `enumerate` (every call on every row,
//! every answer a driver may give to every operation under way, every observation, the clock),
//! checks the laws on the transition, and keeps the state it reaches if it is a new one. It
//! starts from several states at once (`Root`), so that what takes many steps to build is within
//! a few moves of a start.
//!
//! Two states are one when they differ only by what no later input can tell apart (`Canon`): the
//! numbers of their ids, their sessions but for whether their table is full, their events, the
//! clock but for how old each link is. Without that every path would lead to a state of its own,
//! and no state would be met twice.
//!
//! The search holds a bounded number of states, so it says how far it is complete
//! (`Report.complete_depth`): every state within that many moves of a start is held, and every
//! move from each of them was made. Deeper, it holds only the states it met before its bound.
//!
//! What a session remembers is left out of what tells two states apart, so the search holds the
//! sessions' own laws by sending calls again (`sendAgain`): each call that leads to a new state,
//! and one in `refused_again_stride` of the calls refused with each failure.

const std = @import("std");
const engine = @import("engine");
const same = @import("same.zig");
const laws = @import("laws.zig");
const reads = @import("reads.zig");
const coverage = @import("coverage.zig");
const sim_threads = @import("threads.zig");
const Bench = @import("bench.zig").Bench;

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const limits = core.limits;
const State = core.State;
const Projection = core.projection.Projection;
const Follower = core.projection.Follower;

const host = "pypi.org";
const env_vars = [_][]const u8{ "TOKEN", "OTHER" };
const guest_port: u16 = 3000;
/// The one folder of your Mac the search imports, into the same place of every computer.
const import_spec: api.ImportSpec = .{
    .source = .{ .len = 13, .bytes = "/Users/me/app".* ++ @as([api.Path.capacity - 13]u8, @splat(0)) },
    .dest = .{ .len = 3, .bytes = "app".* ++ @as([api.GuestPath.capacity - 3]u8, @splat(0)) },
    .include_ignored = false,
    .include_env = false,
    .https_remotes = false,
};
/// The id of the one rule the search adds.
const rule_id = "r1";
/// The port of your Mac the search grants.
const service_port: u16 = 11434;
/// The fingerprint of the one request the search holds.
const held_fingerprint: [32]u8 = @splat(7);

/// The rule the search adds: `action` on the search's host.
fn rule(action: api.RuleAction) api.Rule {
    return .{ .id = text(api.RuleId, rule_id), .action = action, .host = text(api.Host, host), .method = .{}, .path = .{}, .reason = .{} };
}

/// The extension the search installs: one rule, that holds every tool on its host, under an id
/// of its own.
const extension_id = "acme";

/// The one part an install or an enable of the search's extension stages.
fn extensionPart(computer: ids.ComputerId) input.Body {
    var r = rule(.hold);
    r.id = text(api.RuleId, "acme-tools");
    r.tool = .any;
    r.extension = text(api.ExtensionId, extension_id);
    return .{ .extension_part = .{ .computer = computer, .id = text(api.ExtensionId, extension_id), .digest = @splat(0), .index = 0, .total = 1, .item = .{ .rule = r } } };
}

/// An install or an enable of the search's extension, of its one part or of none.
fn extensionChange(computer: ids.ComputerId, total: u16) api.SealedExtensionChange {
    return .{ .computer = computer, .id = text(api.ExtensionId, extension_id), .digest = @splat(0), .total = total };
}

/// The request the search holds, by the helper `helper_gen` of `computer`.
fn heldRequest(computer: ids.ComputerId, helper_gen: u32) input.Held {
    return .{
        .computer = computer,
        .helper_gen = helper_gen,
        .fingerprint = held_fingerprint,
        .host = text(api.Host, host),
        .port = 0,
        .method = text(api.RuleMethod, "GET"),
        .path = text(api.RulePath, "/"),
        .body_sha256 = null,
        .rule_version = 0,
    };
}
const callback_port: u16 = 8085;
const url = "https://example.com/auth";
/// A link whose `redirect_uri` names `callback_port` on the Mac's loopback.
const callback_url = "https://example.com/auth?redirect_uri=http://localhost:8085/cb";
/// One move of the clock: half the time a link waits, so two moves take a link past its time.
const tick_ns: u64 = limits.link_ttl_ns / 2;

fn text(comptime T: type, s: []const u8) T {
    return T.init(s) catch |err| switch (err) {
        error.TooLong => .{},
    };
}

/// The first of the ports the search's computers listen on and pre-grant.
const listen_first: u16 = 3000;

fn numbered(comptime T: type, comptime prefix: []const u8, n: u64) T {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, prefix ++ "{d}", .{n}) catch |err| switch (err) {
        error.NoSpaceLeft => prefix,
    };
    return text(T, s);
}

// ---------------------------------------------------------------------------------------------
// When two states are one
// ---------------------------------------------------------------------------------------------

/// How the search reads each field of the state to tell two states apart.
const Reading = enum {
    /// Read, with every id replaced by the place of its row.
    read,
    /// Not read: no later input can tell two states apart by it, but for what `Canon` says.
    left_out,
};

/// A field added to the state does not compile until it is read or left out here.
const readings: std.enums.EnumFieldStruct(std.meta.FieldEnum(State), Reading, null) = .{
    // One search is one history.
    .history = .left_out,
    // The number of an input, like the number of an id, only counts.
    .last_input = .left_out,
    // Only how old each link is matters, and that is read with the link.
    .awake_ns = .left_out,
    // An id is told apart from another only by being the same or not.
    .next = .left_out,
    // A session's last call changes nothing for its next one; the search sends calls again to
    // hold the session's own laws. Whether the table is full is read apart: a register then
    // pushes a session out.
    .sessions = .left_out,
    .computers = .read,
    .secrets = .read,
    .attachments = .read,
    .links = .read,
    .ports = .read,
    .operations = .read,
    .failed_checkpoints = .read,
    // A digest is only ever kept beside its secret, and the core never reads it.
    .secret_digests = .left_out,
    .computer_marks = .read,
    .holders = .read,
    .rules = .read,
    .ask_lines = .read,
    // The next line's number is a rule's id once an answer adds one, so it is read.
    .next_ask_line = .read,
    // Only how long ago a line was first and last seen matters, read with the line's times.
    .ask_times = .read,
    // Set once, at the start.
    .ask_gather_ns = .left_out,
    .extensions = .read,
    .extension_staging = .read,
    .listeners = .read,
    .port_grants = .read,
    // Whether opens are left for the next input is read from the listeners and the ports.
    .realise_due = .left_out,
    // Where the next port of your Mac is given from.
    .host_port_from = .read,
    // What was said is past: the events decide nothing.
    .ring = .left_out,
};

/// Reads a state into a hash, as `readings` says.
const Canon = struct {
    state: *const State,
    hasher: std.hash.Wyhash = .init(0xca_0e),
    buf: [1024]u8 = undefined,
    len: usize = 0,
    /// The checkpoints the state names, lowest first.
    checkpoints: [checkpoints_max]u64 = undefined,
    named: usize = 0,

    const checkpoints_max = 2 * limits.computers + limits.operations + limits.failed_checkpoints;
    const gone: u16 = std.math.maxInt(u16);

    fn hash(state: *const State) u64 {
        var c: Canon = .{ .state = state };
        // A checkpoint is told apart from another only by being the same or not, so each is
        // read as its place among those the state names.
        for (state.computers.constSlice()) |*row| {
            if (row.last_checkpoint) |id| c.name(id);
            if (row.parent_checkpoint) |id| c.name(id);
        }
        for (state.operations.constSlice()) |*op| {
            switch (op.work) {
                .fork => |*w| c.name(w.checkpoint),
                .restore => |w| c.name(w.checkpoint),
                .create_checkpoint => |*w| c.name(w.checkpoint),
                .setup, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => {},
                .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
            }
        }
        for (state.failed_checkpoints.constSlice()) |id| c.name(id);
        std.sort.insertion(u64, c.checkpoints[0..c.named], {}, std.sort.asc(u64));
        const info = @typeInfo(State).@"struct";
        inline for (info.field_names, info.field_types) |field_name, F| {
            switch (comptime @field(readings, field_name)) {
                .read => c.value(F, &@field(state, field_name)),
                .left_out => {},
            }
        }
        // Whether a checkpoint was made that the state no longer names: a restore of it is
        // accepted.
        c.put(&.{@intFromBool(state.next.checkpoint - 1 > c.named)});
        // Whether the table of sessions is full: a register then pushes one out.
        c.put(&.{@intFromBool(state.sessions.len == limits.sessions)});
        c.flush();
        return c.hasher.final();
    }

    fn name(c: *Canon, id: ids.CheckpointId) void {
        for (c.checkpoints[0..c.named]) |known| {
            if (known == ids.raw(id)) return;
        }
        c.checkpoints[c.named] = ids.raw(id);
        c.named += 1;
    }

    fn put(c: *Canon, bytes: []const u8) void {
        if (c.len + bytes.len <= c.buf.len) {
            const dst = c.buf[c.len..];
            if (bytes.len <= 16) {
                for (bytes, 0..) |b, i| dst[i] = b;
            } else {
                @memcpy(dst[0..bytes.len], bytes);
            }
            c.len += bytes.len;
            return;
        }
        c.flush();
        if (bytes.len >= c.buf.len) {
            c.hasher.update(bytes);
        } else {
            @memcpy(c.buf[0..bytes.len], bytes);
            c.len = bytes.len;
        }
    }

    fn flush(c: *Canon) void {
        if (c.len > 0) {
            c.hasher.update(c.buf[0..c.len]);
            c.len = 0;
        }
    }

    fn place(c: *Canon, at: ?usize) void {
        const n: u16 = if (at) |i| @intCast(i) else gone;
        c.put(std.mem.asBytes(&n));
    }

    fn placeIn(c: *Canon, list: anytype, id: anytype) void {
        for (list.constSlice(), 0..) |*row, i| {
            if (row.id == id) return c.place(i);
        }
        c.place(null);
    }

    fn noReading(comptime T: type) noreturn {
        @compileError("the search has no way to read a " ++ @typeName(T));
    }

    fn value(c: *Canon, comptime T: type, v: *const T) void {
        switch (T) {
            ids.ComputerId => return c.placeIn(&c.state.computers, v.*),
            ids.SecretId => return c.placeIn(&c.state.secrets, v.*),
            ids.PortId => return c.placeIn(&c.state.ports, v.*),
            ids.OperationId => return c.placeIn(&c.state.operations, v.*),
            // An approved link has left its table: its number is in no later input.
            ids.LinkId => return c.placeIn(&c.state.links, v.*),
            // An effect is its operation's.
            ids.EffectId => return,
            ids.CheckpointId => {
                for (c.checkpoints[0..c.named], 0..) |known, i| {
                    if (known == ids.raw(v.*)) return c.place(i);
                }
                return c.place(null);
            },
            // A link is read with how old it is, in moves of the clock, up to the age at which
            // its time has passed.
            api.LinkRow => {
                c.value(ids.ComputerId, &v.computer);
                c.value(?u16, &v.callback_port);
                const age: u8 = @intCast(@min((c.state.awake_ns -| v.requested_awake_ns) / tick_ns, 2));
                return c.put(&.{age});
            },
            // A line's times are read as how long ago each was, in moves of the clock, up to the
            // gathering and the rejoining windows.
            core.AskTime => {
                c.value(ids.ComputerId, &v.computer);
                c.value(u32, &v.line);
                c.value(bool, &v.shown);
                const first: u64 = @min((c.state.awake_ns -| v.first_ns) / tick_ns, limits.ask_gather_ns / tick_ns + 1);
                const last: u64 = @min((c.state.awake_ns -| v.last_ns) / tick_ns, limits.ask_rejoin_ns / tick_ns + 1);
                return c.put(std.mem.asBytes(&[2]u64{ first, last }));
            },
            // A request's fingerprint, or its body's digest: read whole.
            [32]u8 => return c.put(v),
            else => {},
        }
        if (comptime @import("gen.zig").isId(T)) noReading(T);
        switch (@typeInfo(T)) {
            .void => {},
            .bool => c.put(&.{@intFromBool(v.*)}),
            .int => c.put(std.mem.asBytes(v)),
            .@"enum" => c.put(std.mem.asBytes(&@backingInt(v.*))),
            .optional => |o| if (v.*) |*inner| {
                c.put(&.{1});
                c.value(o.child, inner);
            } else c.put(&.{0}),
            .@"struct" => |s| if (comptime core.meta.isText(T)) {
                switch (T.text_kind) {
                    // The search gives every new computer and secret a name no other has, and
                    // one label, one URL and one import to all: none tells two states apart.
                    .computer_name, .secret_name, .label, .url, .path, .guest_path => {},
                    .host, .env_var, .rule_id, .rule_method, .rule_path, .rule_reason, .tool_kind, .extension_id, .service_name, .field_key, .field_value => {
                        c.place(v.len);
                        c.put(v.slice());
                    },
                    .secret_value, .placeholder, .ssh_alias, .ssh_user, .ssh_command => noReading(T),
                    .record_lines, .record_search, .receipt_title, .fact, .chunk, .manifest, .manifest_reason, .manifest_field, .panel_id, .preview_key => noReading(T),
                }
            } else if (comptime core.meta.isList(T)) {
                c.place(v.len);
                for (v.constSlice()) |*item| c.value(T.Item, item);
            } else {
                inline for (s.field_names, s.field_types) |field_name, F| c.value(F, &@field(v.*, field_name));
            },
            .@"union" => |u| {
                const Tag = u.tag_type orelse noReading(T);
                const tag = std.meta.activeTag(v.*);
                c.put(std.mem.asBytes(&@backingInt(tag)));
                inline for (u.field_names, u.field_types) |field_name, F| {
                    if (tag == @field(Tag, field_name)) c.value(F, &@field(v.*, field_name));
                }
            },
            .array, .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noReading(T),
            .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noReading(T),
            .enum_literal, .spirv => noReading(T),
        }
    }
};

// ---------------------------------------------------------------------------------------------
// Where the search starts
// ---------------------------------------------------------------------------------------------

/// The states the search starts from. Each is built by calls and answers, as any state is.
pub const Root = enum {
    /// Nothing is set up.
    empty,
    /// One computer is set up, and stopped.
    one_stopped,
    /// One computer runs. Its first checkpoint was made, its second failed, its third was made,
    /// and it went back to the first.
    one_restored,
    /// A computer and a fork made from its checkpoint, both stopped. A secret is attached to
    /// both, and the fork has an open port and a pending link.
    computer_and_fork,
    /// A computer is stopped, and a fork made from its checkpoint is paused.
    fork_paused,
    /// A computer runs, with a port open on the callback's number and links pending, half their
    /// time gone: one short of a full table, up to three.
    links_and_ports,
    /// A computer, with operations under way on its mode, a host, a port, a secret and a
    /// checkpoint: one short of a full table, up to five. Two links wait for an answer, so that
    /// two more operations can be asked for at once.
    crowded,
    /// Nothing is set up, and the table of sessions is full. One session was pushed out of it
    /// already, and the search's own was used last: a register pushes another out.
    sessions_full,
    /// A computer is open and stopped, and a fork made from its checkpoint ran and is stopped: a
    /// drop of the fork is one move away, and so is another fork of the open computer.
    fork_stopped,
    /// A computer runs and asks on unlisted hosts. A rule denies a host, and its helper holds a
    /// request for your answer: each answer is one move away, and its end two.
    asked,
    /// A computer is stopped. The search's extension was installed on it and then disabled:
    /// its remove, which takes its row, is one move away.
    extension_disabled,
};

const BuildError = Bench.Error || error{RootNotBuilt};

fn accepted(reply: api.Reply) BuildError!api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => error.RootNotBuilt,
    };
}

fn setUp(b: *Bench) BuildError!ids.ComputerId {
    _ = try accepted(try b.call(.{ .computers_setup = .{ .name = text(api.ComputerName, "main"), .network_mode = .limited } }));
    try b.drive(.ok);
    return b.state.computers.items[0].id;
}

fn addSecret(b: *Bench) BuildError!ids.SecretId {
    var hosts: api.SecretHosts = .{};
    hosts.appendAssumeCapacity(text(api.Host, host));
    _ = try accepted(try b.call(.{ .secrets_add = .{ .name = text(api.SecretName, "token"), .allowed_hosts = hosts, .value_digest = @splat(0) } }));
    return b.state.secrets.items[b.state.secrets.len - 1].id;
}

fn build(root: Root, b: *Bench) BuildError!void {
    switch (root) {
        .empty => {},
        .one_stopped => _ = try setUp(b),
        .one_restored => {
            const base = try setUp(b);
            for ([_]core.effects.DriverOutcome{ .ok, .{ .failed = .disk_too_small }, .ok }) |outcome| {
                _ = try accepted(try b.call(.{ .checkpoints_create = .{ .computer = base, .label = null } }));
                try b.drive(outcome);
            }
            _ = try accepted(try b.call(.{ .checkpoints_restore = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1) } }));
            // Its save, then its swap.
            try b.drive(.ok);
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = base } }));
            try b.drive(.ok);
        },
        .computer_and_fork => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .checkpoints_create = .{ .computer = base, .label = null } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .checkpoints_fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = text(api.ComputerName, "fork") } }));
            try b.drive(.ok);
            const fork = b.state.computers.items[1].id;
            const secret = try addSecret(b);
            for ([_]ids.ComputerId{ base, fork }) |computer| {
                _ = try accepted(try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = text(api.EnvVar, env_vars[0]) } }));
                try b.drive(.ok);
            }
            // The fork runs: a callback port forwards into it, and a program inside it asks for a link.
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = fork } }));
            try b.drive(.ok);
            try b.observe(.{ .link_requested = .{ .computer = fork, .helper_gen = 1, .url = text(api.Url, callback_url) } });
            _ = try accepted(try b.call(.{ .links_approve = .{ .link = b.state.links.items[0].id } }));
            try b.drive(.ok);
            try b.drive(.ok);
            try b.observe(.{ .link_requested = .{ .computer = fork, .helper_gen = 1, .url = text(api.Url, url) } });
        },
        .fork_paused => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .checkpoints_create = .{ .computer = base, .label = null } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .checkpoints_fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = text(api.ComputerName, "fork") } }));
            try b.drive(.ok);
            const fork = b.state.computers.items[1].id;
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = fork } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .computers_pause = .{ .computer = fork } }));
            try b.drive(.ok);
        },
        .links_and_ports => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = base } }));
            try b.drive(.ok);
            try b.observe(.{ .link_requested = .{ .computer = base, .helper_gen = 1, .url = text(api.Url, callback_url) } });
            _ = try accepted(try b.call(.{ .links_approve = .{ .link = b.state.links.items[0].id } }));
            try b.drive(.ok);
            try b.drive(.ok);
            for (0..@min(limits.links - 1, 3)) |i| {
                try b.observe(.{ .link_requested = .{ .computer = base, .helper_gen = 1, .url = text(api.Url, if (i == 0) callback_url else url) } });
            }
            try b.tick(tick_ns);
        },
        .crowded => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = base } }));
            try b.drive(.ok);
            const secret = try addSecret(b);
            // The host is allowed first, and revoked beside the mode's widening: two widenings of
            // one computer are never under way at once.
            _ = try accepted(try b.call(.{ .network_allow_host = .{ .computer = base, .host = text(api.Host, host) } }));
            try b.drive(.ok);
            try b.observe(.{ .link_requested = .{ .computer = base, .helper_gen = 1, .url = text(api.Url, callback_url) } });
            const cb_link = b.state.links.items[0].id;
            const calls = [_]input.Call{
                .{ .network_set_mode = .{ .computer = base, .mode = .open } },
                .{ .network_revoke_host = .{ .computer = base, .host = text(api.Host, host) } },
                .{ .links_approve = .{ .link = cb_link } },
                .{ .secrets_attach = .{ .secret = secret, .computer = base, .env_var = text(api.EnvVar, env_vars[0]) } },
                .{ .checkpoints_create = .{ .computer = base, .label = null } },
            };
            for (calls[0..@min(limits.operations - 1, calls.len)]) |call| _ = try accepted(try b.call(call));
            for (0..2) |_| try b.observe(.{ .link_requested = .{ .computer = base, .helper_gen = 1, .url = text(api.Url, url) } });
        },
        .fork_stopped => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .network_set_mode = .{ .computer = base, .mode = .open } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .checkpoints_create = .{ .computer = base, .label = null } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .checkpoints_fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = text(api.ComputerName, "fork") } }));
            try b.drive(.ok);
            const fork = b.state.computers.items[1].id;
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = fork } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .computers_stop = .{ .computer = fork } }));
            try b.drive(.ok);
        },
        .asked => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = base } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .network_ask_unlisted = .{ .computer = base, .on = true } }));
            try b.drive(.ok);
            var deny = rule(.deny);
            deny.id = text(api.RuleId, "r2");
            deny.host = text(api.Host, "ads.example");
            _ = try accepted(try b.call(.{ .network_add_rule = .{ .computer = base, .rule = deny } }));
            try b.drive(.ok);
            try b.observe(.{ .held = heldRequest(base, b.state.computers.items[0].helper_gen) });
            // Its line is shown once its burst's time passed.
            try b.tick(b.state.awake_ns + limits.ask_gather_ns);
            if (b.state.ask_lines.len != 1 or !b.state.ask_times.items[0].shown) return error.RootNotBuilt;
        },
        .extension_disabled => {
            const base = try setUp(b);
            try b.apply(&extensionPart(base));
            _ = try accepted(try b.call(.{ .extensions_install = extensionChange(base, 1) }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .extensions_disable = .{ .computer = base, .id = text(api.ExtensionId, extension_id) } }));
            try b.drive(.ok);
            if (b.state.extensions.len != 1 or b.state.extensions.items[0].enabled or b.state.operations.len != 0) return error.RootNotBuilt;
        },
        .sessions_full => {
            // The search's session is the first of the table. Others fill it.
            for (1..limits.sessions) |_| try b.apply(&.{ .register = .{ .origin = .host } });
            // The search's session is used, so it is no longer the one used longest ago: one
            // more register pushes out the session registered after it.
            _ = try b.call(.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 1) } });
            try b.apply(&.{ .register = .{ .origin = .host } });
            if (b.state.sessions.len != limits.sessions or b.state.sessions.items[0].id != b.session) return error.RootNotBuilt;
        },
    }
}

// ---------------------------------------------------------------------------------------------
// What the search looks for on the way
// ---------------------------------------------------------------------------------------------

/// Interleavings that take several steps to set up, each told from the one transition that
/// ends it. The search says how often it met each.
pub const Race = enum {
    /// A setup failed: the computer is gone, and nothing of it stays.
    failed_setup_leaves_nothing,
    /// A fork's making failed: the fork is gone.
    failed_fork_leaves_nothing,
    /// A fork was dropped while it had an attached secret: it went with it. A computer that is
    /// dropped is stopped, and its stop already ended its ports and links.
    drop_takes_its_secrets,
    /// A drop was refused while a fork was being made from the computer.
    drop_refused_while_forked_from,
    /// A drop was refused while an import held the computer.
    drop_refused_while_importing,
    /// A port forwarded its response while it was being opened, and closed once opened.
    port_finished_before_it_opened,
    /// A port forwarded its response while it was being closed, and closed though closing failed.
    port_finished_while_its_closing_failed,
    /// A restore or a fork of a checkpoint whose creation failed was refused.
    failed_checkpoint_refused,
    /// A restore or a fork of a checkpoint still being made was refused.
    checkpoint_being_made_refused,
    /// A fork's first checkpoint names the one the fork was made from as its parent.
    fork_first_checkpoint_names_its_origin,
    /// An open computer was forked, and the fork is not open.
    fork_of_an_open_computer_is_not,
    /// A computer went back to an older checkpoint, which names the one it left as its parent.
    restore_names_the_checkpoint_left,
    /// A restore failed: the computer is in the state it was in, at the checkpoint it was at.
    failed_restore_changes_nothing,
    /// A secret's deletion was asked while it was attached: its attachments went with the call.
    deleted_secret_takes_its_attachments,
    /// A link's callback was refused: its port was taken.
    callback_port_busy,
    /// A link was approved after its time had passed, while it was still pending: refused.
    approval_after_its_time_refused,
    /// A new link pushed the oldest out of a full table, or of its computer's full share.
    full_links_push_the_oldest_out,
    /// A call was refused because no operation had room.
    no_room_for_an_operation,
    /// A computer was set up from nothing beside another set up from nothing.
    second_computer_set_up,
    /// A computer that a fork was made from was dropped, and the fork stays, naming it.
    source_dropped_while_its_fork_stays,
    /// A register pushed the session used longest ago out of a full table.
    register_pushed_a_session_out,
    /// A call of a session that was pushed out of the table was refused.
    evicted_session_refused,
    /// An answer to an ask failed to reach the helper: its line is open again.
    failed_answer_reopens_its_line,
    /// An answer given on an ask that changed since was refused.
    answer_on_an_older_ask_refused,
    /// An answer of a line whose earlier answer the helper may hold was refused: the line keeps
    /// its answer.
    refused_answer_keeps_a_taken_line,
    /// The only answer of a line you set aside was refused: the line closes.
    refused_answer_closes_a_line_set_aside,
};

/// Whether a search of this build meets `race`. A table of the size `prod` gives it does not
/// fill within the search's bound, so what only a full table shows is met with `tiny` limits.
pub fn raceIsMet(race: Race) bool {
    return switch (race) {
        .approval_after_its_time_refused, .full_links_push_the_oldest_out, .no_room_for_an_operation => switch (api.limits_profile) {
            .tiny => true,
            .prod => false,
        },
        .failed_setup_leaves_nothing, .failed_fork_leaves_nothing, .drop_takes_its_secrets => true,
        .drop_refused_while_forked_from, .drop_refused_while_importing, .port_finished_before_it_opened, .port_finished_while_its_closing_failed => true,
        .failed_checkpoint_refused, .checkpoint_being_made_refused, .fork_first_checkpoint_names_its_origin, .fork_of_an_open_computer_is_not => true,
        .restore_names_the_checkpoint_left, .failed_restore_changes_nothing, .deleted_secret_takes_its_attachments => true,
        .callback_port_busy, .register_pushed_a_session_out, .evicted_session_refused => true,
        .second_computer_set_up, .source_dropped_while_its_fork_stays => true,
        .failed_answer_reopens_its_line, .answer_on_an_older_ask_refused => true,
        .refused_answer_keeps_a_taken_line, .refused_answer_closes_a_line_set_aside => true,
    };
}

const Races = std.EnumArray(Race, u64);

fn met(races: *Races, race: Race) void {
    races.getPtr(race).* += 1;
}

fn belongsTo(list: anytype, computer: ids.ComputerId) bool {
    for (list.constSlice()) |*row| {
        if (row.computer == computer) return true;
    }
    return false;
}

fn noteRaces(t: *const laws.Transition, races: *Races) void {
    const before = t.before;
    if (laws.endedOperation(t)) |op| {
        const failed = switch ((laws.resultOf(t) orelse return).outcome) {
            .ok => false,
            .failed, .gave_up => true,
        };
        switch (op.work) {
            .setup => if (failed) met(races, .failed_setup_leaves_nothing),
            .fork => if (failed) met(races, .failed_fork_leaves_nothing),
            .control => |w| switch (w.control) {
                .drop => if (!failed) {
                    if (belongsTo(&before.attachments, w.computer)) met(races, .drop_takes_its_secrets);
                    for (t.after.computers.constSlice()) |*c| {
                        if (c.parent_computer == w.computer) {
                            met(races, .source_dropped_while_its_fork_stays);
                            break;
                        }
                    }
                },
                .start, .stop, .pause, .@"resume" => {},
            },
            .restore => |w| if (failed) {
                met(races, .failed_restore_changes_nothing);
            } else if (laws.rowOf(&before.computers, w.computer)) |was| {
                if (was.last_checkpoint) |left| {
                    if (ids.raw(left) > ids.raw(w.checkpoint)) met(races, .restore_names_the_checkpoint_left);
                }
            },
            .create_checkpoint => |*w| if (!failed) {
                if (laws.rowOf(&before.computers, w.computer)) |was| {
                    if (was.last_checkpoint == null and was.parent_checkpoint != null) met(races, .fork_first_checkpoint_names_its_origin);
                }
            },
            .open_port => |*w| if (w.port_finished and !failed) met(races, .port_finished_before_it_opened),
            .bind_callback => |*w| if (w.port_finished and !failed) met(races, .port_finished_before_it_opened),
            .close_port => |w| if (w.port_finished and failed) met(races, .port_finished_while_its_closing_failed),
            .answer_ask => |*w| if (failed) {
                met(races, .failed_answer_reopens_its_line);
                const refused = (laws.resultOf(t) orelse return).outcome == .failed;
                for (before.ask_lines.constSlice(), before.ask_times.constSlice()) |*l, *time| {
                    if (!refused or l.computer != w.computer or l.line != w.line) continue;
                    if (time.taken) met(races, .refused_answer_keeps_a_taken_line) else if (time.set_aside) met(races, .refused_answer_closes_a_line_set_aside);
                }
            },
            .set_mode, .delete_secret, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret, .open_link => {},
            .change_rules, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        }
    }
    if (laws.carriedOut(t)) |r| {
        const reply = laws.replyOf(t) orelse return;
        if (laws.refusedWith(reply, &.{.table_full}) and before.operations.len == limits.operations) met(races, .no_room_for_an_operation);
        const asked: ?ids.CheckpointId = switch (r.call) {
            .checkpoints_restore => |a| a.checkpoint,
            .checkpoints_fork => |*a| blk: {
                if (reply.* == .accepted) if (laws.rowOf(&before.computers, a.computer)) |source| {
                    const made = &t.after.computers.items[t.after.computers.len - 1];
                    if (source.network_mode == .open and made.network_mode != .open) met(races, .fork_of_an_open_computer_is_not);
                };
                break :blk a.checkpoint;
            },
            .computers_drop => |a| blk: {
                if (laws.refusedWith(reply, &.{.operation_under_way})) {
                    for (before.operations.constSlice()) |*op| {
                        switch (op.work) {
                            .fork => |*w| if (w.source == a.computer) met(races, .drop_refused_while_forked_from),
                            .import_files => |*w| if (w.computer == a.computer) met(races, .drop_refused_while_importing),
                            .setup, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
                            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback => {},
                            .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .grant_service, .revoke_service => {},
                        }
                    }
                }
                break :blk null;
            },
            .secrets_delete => |a| blk: {
                if (reply.* == .accepted) {
                    for (before.attachments.constSlice()) |*at| {
                        if (at.secret == a.secret) {
                            met(races, .deleted_secret_takes_its_attachments);
                            break;
                        }
                    }
                }
                break :blk null;
            },
            .links_approve => blk: {
                if (laws.refusedWith(reply, &.{.port_busy})) met(races, .callback_port_busy);
                if (laws.refusedWith(reply, &.{.expired})) met(races, .approval_after_its_time_refused);
                break :blk null;
            },
            .computers_setup => blk: {
                if (reply.* == .accepted) {
                    for (before.computers.constSlice()) |*c| {
                        if (c.parent_computer == null) {
                            met(races, .second_computer_set_up);
                            break;
                        }
                    }
                }
                break :blk null;
            },
            .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_import => null,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach => null,
            .network_answer_ask => blk: {
                if (laws.refusedWith(reply, &.{.expired})) met(races, .answer_on_an_older_ask_refused);
                break :blk null;
            },
            .secrets_detach, .checkpoints_create, .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => null,
        };
        if (asked) |checkpoint| {
            if (laws.refusedWith(reply, &.{.unknown_checkpoint})) {
                for (before.failed_checkpoints.constSlice()) |failed| {
                    if (failed == checkpoint) met(races, .failed_checkpoint_refused);
                }
                for (before.operations.constSlice()) |*op| {
                    switch (op.work) {
                        .create_checkpoint => |*w| if (w.checkpoint == checkpoint) met(races, .checkpoint_being_made_refused),
                        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
                        .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                    }
                }
            }
        }
    }
}

/// The races told from an input that is no call the core carried out.
fn noteSessionsAndLinks(t: *const laws.Transition, races: *Races) void {
    const before = t.before;
    switch (t.input.*) {
        .observation => |o| switch (o) {
            .link_requested => |*l| if (t.out.changed) {
                var share: usize = 0;
                for (before.links.constSlice()) |*link| {
                    if (link.computer == l.computer) share += 1;
                }
                if (before.links.len == limits.links or share == limits.links_per_computer) met(races, .full_links_push_the_oldest_out);
            },
            .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => {},
        },
        .register => |r| switch (r.origin) {
            .host => if (before.sessions.len == limits.sessions and t.after.sessions.len == limits.sessions) met(races, .register_pushed_a_session_out),
            .computer => {},
        },
        // A session that was given and that the table no longer holds.
        .request => |*r| if (!t.out.changed and r.history == before.history and laws.rowOf(&before.sessions, r.session) == null and ids.raw(r.session) < before.next.session) {
            const reply = laws.replyOf(t) orelse return;
            if (laws.refusedWith(reply, &.{.session_evicted})) met(races, .evicted_session_refused);
        },
        .driver, .clock, .extension_part => {},
    }
}

// ---------------------------------------------------------------------------------------------
// The search
// ---------------------------------------------------------------------------------------------

pub const Options = struct {
    /// The most states the search holds. It stops taking new ones there, and still makes every
    /// move from each state it holds. It holds every start at least.
    states_max: usize = 20_000,
};

/// Of the calls refused with one failure, one in this many is sent again, the first of them
/// among those. A refused call leads to no new state, so nothing else sends it again.
pub const refused_again_stride: u64 = 32;

pub const Found = struct {
    law: laws.Law,
    detail: []const u8,
    /// How many moves from a start the failing move is.
    depth: usize,
    /// The state the failing move was made from, and which of its moves it is; null when the
    /// state itself fails, with no move.
    node: usize,
    move: ?usize,
};

pub const Report = struct {
    /// States the search held, each one of a kind.
    states: usize = 0,
    /// Moves made from them, each a transition of the core held to every law.
    transitions: u64 = 0,
    /// Moves that led to a state the search already held.
    met_again: u64 = 0,
    /// States it reached and could not hold: the bound was met.
    left_out: u64 = 0,
    /// How far the search is complete: every state within this many moves of a start is held,
    /// and every move from each of them was made. It is `max_depth` when the bound was never
    /// met: the search then held every state there is.
    complete_depth: usize = 0,
    /// The most moves from a start to a state it held. Past `complete_depth`, it held only the
    /// states it met before its bound.
    max_depth: usize = 0,
    /// Steps made beyond the moves: calls sent again, and every state settled.
    probes: u64 = 0,
    /// Calls sent again: those that led to a new state, and some of those that were refused.
    sent_again: u64 = 0,
    /// Calls the core carried out and refused, by the failure it refused them with, and how
    /// many of them were sent again.
    refused: std.EnumArray(api.ErrorCode, u64) = .initFill(0),
    refused_again: std.EnumArray(api.ErrorCode, u64) = .initFill(0),
    cov: coverage.Coverage = .{},
    races: Races = .initFill(0),
    found: ?Found = null,
};

const Node = struct {
    start: usize,
    len: u32,
    parent: u32,
    /// Which move of its parent led here.
    move: u16,
    depth: u16,
};

const no_parent: u32 = std.math.maxInt(u32);

const SeenContext = struct {
    pub fn hash(_: SeenContext, k: u64) u64 {
        return k;
    }
    pub fn eql(_: SeenContext, a: u64, b: u64) bool {
        return a == b;
    }
};
const SeenMap = std.HashMapUnmanaged(u64, void, SeenContext, std.hash_map.default_max_load_percentage);

pub fn Explorer(comptime core_fault: core.Planted) type {
    return struct {
        const Self = @This();
        const max_workers = 16;

        const Scratch = struct {
            gpa: std.mem.Allocator,
            state: *State,
            base: *State,
            back: *State,
            before: *laws.Before,
            after: *laws.Before,
            base_view: *Projection,
            follower: *Follower,
            out: core.Outputs = .{},
            moves: std.ArrayList(input.Body) = .empty,
            probe: *input.Body,
            answer_a: *reads.Answer,
            answer_b: *reads.Answer,
            encoded: []u8,
            saved_a: []u8,
            saved_b: []u8,

            fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator) !Scratch {
                return .{
                    .gpa = gpa,
                    .state = try arena.create(State),
                    .base = try arena.create(State),
                    .back = try arena.create(State),
                    .before = try arena.create(laws.Before),
                    .after = try arena.create(laws.Before),
                    .base_view = try arena.create(Projection),
                    .follower = try arena.create(Follower),
                    .probe = try arena.create(input.Body),
                    .answer_a = try arena.create(reads.Answer),
                    .answer_b = try arena.create(reads.Answer),
                    .encoded = try arena.alloc(u8, comptime api.maxEncodedSize(State)),
                    .saved_a = try arena.alloc(u8, core.codec.state_size_max),
                    .saved_b = try arena.alloc(u8, core.codec.state_size_max),
                };
            }

            fn loadBytes(s: *Scratch, encoded_bytes: []const u8) !void {
                api.decodeAll(State, encoded_bytes, s.base) catch |err| switch (err) {
                    error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.NodeDamaged,
                };
                laws.snapshot(s.before, s.base);
                same.project(s.base_view, s.base);
                same.copyState(s.state, s.base);
            }

            fn setFound(found: *?Found, law: laws.Law, detail: []const u8, depth: usize, node: usize, move: ?usize) void {
                if (found.* == null) found.* = .{ .law = law, .detail = detail, .depth = depth, .node = node, .move = move };
            }

            fn step(s: *Scratch, body: *const input.Body, before: *const laws.Before, cov: *coverage.Coverage, found: *?Found, at_node: usize, at_move: ?usize, depth: usize) !?laws.Transition {
                const in = try input.fromLog(body);
                try core.applyPlanted(core_fault, s.state, &in, &s.out);
                const t: laws.Transition = .{ .before = before, .after = s.state, .input = body, .out = &s.out };
                if (laws.checkTransition(&t, &cov.laws)) |broken| {
                    setFound(found, broken.law, broken.detail, depth, at_node, at_move);
                    return null;
                }
                return t;
            }

            fn checkNew(s: *Scratch, cov: *coverage.Coverage, found: *?Found, at_node: usize, at_move: ?usize, depth: usize) !void {
                const saved = try core.codec.encodeState(s.state, 1, s.saved_a);
                if (laws.readsBack(saved, 1, s.state, s.back, s.saved_b)) |detail| {
                    setFound(found, .saved_state_round_trips, detail, depth, at_node, at_move);
                    return;
                }
                cov.checked(.saved_state_round_trips);

                const view = s.follower.view();
                const computer = if (s.state.computers.len > 0) s.state.computers.items[0].id else ids.make(ids.ComputerId, 1);
                const asked = [_]api.ReadCall{
                    .{ .engine = .status },
                    .{ .computers = .list },
                    .{ .computers = .{ .get = .{ .computer = computer } } },
                    .{ .network = .{ .list_hosts = .{ .computer = computer } } },
                    .{ .secrets = .{ .list = .{ .after = null } } },
                    .{ .links = .{ .list_pending = .{ .after = null } } },
                    .{ .ports = .{ .list = .{ .computer = null } } },
                    .{ .ports = .{ .list = .{ .computer = computer } } },
                };
                for (&asked) |*call| {
                    const bucket = coverage.reads.indexOf(call) orelse return error.ReadNotOfTheCore;
                    if (reads.agrees(s.state, view, call, s.answer_a, s.answer_b)) |detail| {
                        setFound(found, .read_agrees_with_state, detail, depth, at_node, at_move);
                        return;
                    }
                    cov.checked(.read_agrees_with_state);
                    cov.reads[bucket] += 1;
                }
            }

            fn sendAgain(s: *Scratch, request: *const input.Request, cov: *coverage.Coverage, probes: *u64, sent_again: *u64, found: *?Found, at_node: usize, at_move: ?usize, depth: usize) !void {
                sent_again.* += 1;
                const other: input.Call = .{ .computers_start = .{ .computer = ids.make(ids.ComputerId, std.math.maxInt(u32)) } };
                const sends = [_]struct { number: u64, other_content: bool }{
                    .{ .number = request.number, .other_content = false },
                    .{ .number = request.number, .other_content = true },
                    .{ .number = request.number - 1, .other_content = false },
                    .{ .number = request.number + 2, .other_content = false },
                };
                for (sends) |send| {
                    if (send.number == 0) continue;
                    var again = request.*;
                    again.number = send.number;
                    if (send.other_content) {
                        again.call = other;
                        again.content_hash = api.digest(input.Call, &other);
                    }
                    s.probe.* = .{ .request = again };
                    laws.snapshot(s.after, s.state);
                    probes.* += 1;
                    const t = try s.step(s.probe, s.after, cov, found, at_node, at_move, depth) orelse return;
                    if (t.out.changed) {
                        setFound(found, .repeated_call_does_nothing_twice, "a call sent again changed the state", depth, at_node, at_move);
                        return;
                    }
                }
            }

            fn settle(s: *Scratch, cov: *coverage.Coverage, probes: *u64, found: *?Found, at_node: usize, depth: usize) !void {
                const under_way = s.state.operations.len != 0;
                const pending = s.state.links.len != 0;
                var answers: usize = 0;
                while (s.state.operations.len > 0 and answers < laws.bounds.drain_answers) : (answers += 1) {
                    const op = &s.state.operations.items[0];
                    s.probe.* = .{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = .ok } };
                    laws.snapshot(s.after, s.state);
                    probes.* += 1;
                    _ = try s.step(s.probe, s.after, cov, found, at_node, null, depth) orelse return;
                }
                if (laws.operationsEnded(s.state)) |detail| {
                    setFound(found, .operations_end_once_drivers_answer, detail, depth, at_node, null);
                    return;
                }
                if (under_way) cov.checked(.operations_end_once_drivers_answer);
                const awake = s.state.awake_ns + limits.link_ttl_ns;
                var ticks: usize = 0;
                while (ticks < laws.bounds.expiry_ticks) : (ticks += 1) {
                    s.probe.* = .{ .clock = .{ .awake_ns = awake } };
                    laws.snapshot(s.after, s.state);
                    probes.* += 1;
                    _ = try s.step(s.probe, s.after, cov, found, at_node, null, depth) orelse return;
                    const due = s.out.deadline_awake_ns orelse break;
                    if (due > awake) break;
                }
                if (laws.linksResolved(s.state)) |detail| {
                    setFound(found, .links_resolve_once_their_time_passed, detail, depth, at_node, null);
                    return;
                }
                if (pending) cov.checked(.links_resolve_once_their_time_passed);
            }
        };

        const CandState = struct {
            move: u16,
            is_request: bool,
            hash: u64,
            start: usize,
            len: u32,
        };

        const RefusalRec = struct {
            move: u16,
            code: api.ErrorCode,
        };

        const NodeRec = struct {
            cand_start: u32,
            cand_end: u32,
            ref_start: u32,
            ref_end: u32,
        };

        const NodeSlot = struct {
            worker: u16,
            rec: u32,
        };

        const PhaseBItem = struct {
            parent: u32,
            move: u16,
            is_new: bool,
            send_again: bool,
            refused_code: ?api.ErrorCode,
        };

        const GroupRange = struct {
            start: u32,
            end: u32,
        };

        const PhaseACtx = struct {
            nodes: []const Node,
            bytes: []const u8,
            seen: *const SeenMap,
            states_full: bool,
            batch_start: usize,
            batch_len: usize,
            node_slots: []NodeSlot,
            next_rel: std.atomic.Value(usize),
            stop_rel: std.atomic.Value(usize),
        };

        const PhaseBCtx = struct {
            nodes: []const Node,
            bytes: []const u8,
            items: []const PhaseBItem,
            groups: []const GroupRange,
            next_grp: std.atomic.Value(usize),
            stop_grp: std.atomic.Value(usize),
        };

        const WorkerSlot = struct {
            owned: bool = false,
            dbg: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init,
            arena: std.heap.ArenaAllocator = undefined,
            scratch_storage: Scratch = undefined,
            scratch: ?*Scratch = null,
            recs: std.ArrayList(NodeRec) = .empty,
            cands: std.ArrayList(CandState) = .empty,
            cand_bytes: std.ArrayList(u8) = .empty,
            refusals: std.ArrayList(RefusalRec) = .empty,
            transitions: u64 = 0,
            met_again: u64 = 0,
            left_out: u64 = 0,
            probes: u64 = 0,
            sent_again: u64 = 0,
            cov: coverage.Coverage = .{},
            races: Races = .initFill(0),
            found: ?Found = null,
            fail_item: usize = std.math.maxInt(usize),
            err: ?anyerror = null,

            fn ensureOwned(w: *WorkerSlot) !void {
                if (w.scratch != null) return;
                w.owned = true;
                const gpa = w.dbg.allocator();
                w.arena = std.heap.ArenaAllocator.init(gpa);
                errdefer w.arena.deinit();
                w.scratch_storage = try Scratch.init(gpa, w.arena.allocator());
                w.scratch = &w.scratch_storage;
            }

            fn deinitSlot(w: *WorkerSlot, main_gpa: std.mem.Allocator) bool {
                if (!w.owned) {
                    w.recs.deinit(main_gpa);
                    w.cands.deinit(main_gpa);
                    w.cand_bytes.deinit(main_gpa);
                    w.refusals.deinit(main_gpa);
                    return false;
                }
                if (w.scratch != null) {
                    const gpa = w.dbg.allocator();
                    w.recs.deinit(gpa);
                    w.cands.deinit(gpa);
                    w.cand_bytes.deinit(gpa);
                    w.refusals.deinit(gpa);
                    w.scratch_storage.moves.deinit(gpa);
                    w.arena.deinit();
                    w.scratch = null;
                }
                return w.dbg.deinit() == .leak;
            }

            fn resetWaveA(w: *WorkerSlot) void {
                w.recs.clearRetainingCapacity();
                w.cands.clearRetainingCapacity();
                w.cand_bytes.clearRetainingCapacity();
                w.refusals.clearRetainingCapacity();
                w.transitions = 0;
                w.met_again = 0;
                w.left_out = 0;
                w.probes = 0;
                w.sent_again = 0;
                w.cov = .{};
                w.races = .initFill(0);
                w.found = null;
                w.err = null;
            }

            fn resetWaveB(w: *WorkerSlot) void {
                w.probes = 0;
                w.sent_again = 0;
                w.cov = .{};
                w.found = null;
                w.fail_item = std.math.maxInt(usize);
                w.err = null;
            }

            fn runPhaseA(w: *WorkerSlot, worker_id: u16, ctx: *PhaseACtx) void {
                const s = w.scratch.?;
                while (true) {
                    const rel = ctx.next_rel.fetchAdd(1, .monotonic);
                    if (rel >= ctx.batch_len or rel >= ctx.stop_rel.load(.acquire)) return;
                    const head = ctx.batch_start + rel;
                    const node = ctx.nodes[head];
                    // Cross-branch `restored` state in BFS is per-transition; reset it per node
                    // so `Report.cov.stress.checkpoint_after_restore` never depends on worker schedule.
                    w.cov.restored.len = 0;
                    s.loadBytes(ctx.bytes[node.start..][0..node.len]) catch |err| {
                        w.err = err;
                        _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                        return;
                    };
                    s.settle(&w.cov, &w.probes, &w.found, head, node.depth) catch |err| {
                        w.err = err;
                        _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                        return;
                    };
                    if (w.found != null) {
                        _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                        return;
                    }
                    same.rewindState(s.state, s.base);

                    enumerate(s.gpa, s.base, &s.moves) catch |err| {
                        w.err = err;
                        _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                        return;
                    };
                    same.resetFollowerTo(s.follower, s.base_view);
                    var follower_dirty = false;
                    var base_view_checked = false;

                    const cand_start: u32 = @intCast(w.cands.items.len);
                    const ref_start: u32 = @intCast(w.refusals.items.len);
                    const move_depth: usize = @as(usize, node.depth) + 1;

                    for (s.moves.items, 0..) |*body, index| {
                        w.transitions += 1;
                        const t = (s.step(body, s.before, &w.cov, &w.found, head, index, move_depth) catch |err| {
                            w.err = err;
                            _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                            return;
                        }) orelse {
                            _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                            return;
                        };
                        w.cov.restored.len = 0;
                        w.cov.record(&t);
                        noteRaces(&t, &w.races);
                        noteSessionsAndLinks(&t, &w.races);
                        if (!t.out.changed) {
                            if (!base_view_checked) {
                                if (!laws.shows(s.base_view, t.after)) {
                                    Scratch.setFound(&w.found, .client_follows_every_event, "a client that applied every event shows another state than the engine's", move_depth, head, index);
                                }
                                s.base_view.check() catch |err| Scratch.setFound(&w.found, .state_holds_its_invariants, @errorName(err), move_depth, head, index);
                                base_view_checked = true;
                                if (w.found != null) {
                                    _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                                    return;
                                }
                            }
                            // `unchanged_input_leaves_no_trace` verified `s.state` equals `s.base`,
                            // whose canonical hash is already in `ctx.seen`.
                            w.met_again += 1;
                            continue;
                        }
                        if (follower_dirty) same.resetFollowerTo(s.follower, s.base_view);
                        follower_dirty = true;
                        if (laws.follow(s.follower, &t)) |detail| Scratch.setFound(&w.found, .client_follows_every_event, detail, move_depth, head, index);
                        s.follower.view().check() catch |err| Scratch.setFound(&w.found, .state_holds_its_invariants, @errorName(err), move_depth, head, index);
                        if (w.found != null) {
                            _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                            return;
                        }
                        if (t.out.events != null) w.cov.checked(.client_follows_every_event);

                        const is_request = body.* == .request;
                        const refused: ?api.ErrorCode = if (is_request) (if (laws.replyOf(&t)) |reply| laws.refusalOf(reply) else null) else null;
                        if (refused) |code| {
                            // `refusedCallChangesOnlyItsSession` verified only the caller's session
                            // changed, which `Canon` leaves out, so the state stays in `ctx.seen`.
                            w.met_again += 1;
                            w.refusals.append(s.gpa, .{ .move = @intCast(index), .code = code }) catch |err| {
                                w.err = err;
                                _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                                return;
                            };
                            same.rewindSessionOnly(s.state, s.base);
                            continue;
                        }

                        const h = Canon.hash(s.state);
                        if (ctx.states_full) {
                            if (ctx.seen.contains(h)) {
                                w.met_again += 1;
                            } else {
                                w.left_out += 1;
                            }
                        } else if (ctx.seen.contains(h)) {
                            w.met_again += 1;
                        } else {
                            const enc = api.encodeToBuffer(State, s.state, s.encoded) catch |err| {
                                w.err = err;
                                _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                                return;
                            };
                            const byte_start = w.cand_bytes.items.len;
                            w.cand_bytes.appendSlice(s.gpa, enc) catch |err| {
                                w.err = err;
                                _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                                return;
                            };
                            w.cands.append(s.gpa, .{
                                .move = @intCast(index),
                                .is_request = is_request,
                                .hash = h,
                                .start = byte_start,
                                .len = @intCast(enc.len),
                            }) catch |err| {
                                w.err = err;
                                _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                                return;
                            };
                        }
                        same.rewindState(s.state, s.base);
                    }

                    const rec_idx: u32 = @intCast(w.recs.items.len);
                    w.recs.append(s.gpa, .{
                        .cand_start = cand_start,
                        .cand_end = @intCast(w.cands.items.len),
                        .ref_start = ref_start,
                        .ref_end = @intCast(w.refusals.items.len),
                    }) catch |err| {
                        w.err = err;
                        _ = ctx.stop_rel.fetchMin(rel, .acq_rel);
                        return;
                    };
                    ctx.node_slots[rel] = .{ .worker = worker_id, .rec = rec_idx };
                }
            }

            fn runPhaseB(w: *WorkerSlot, ctx: *PhaseBCtx) void {
                const s = w.scratch.?;
                while (true) {
                    const grp_idx = ctx.next_grp.fetchAdd(1, .monotonic);
                    if (grp_idx >= ctx.groups.len or grp_idx >= ctx.stop_grp.load(.acquire)) return;
                    const grp = ctx.groups[grp_idx];
                    const items = ctx.items[grp.start..grp.end];
                    const pnode = ctx.nodes[items[0].parent];
                    s.loadBytes(ctx.bytes[pnode.start..][0..pnode.len]) catch |err| {
                        w.err = err;
                        _ = ctx.stop_grp.fetchMin(grp_idx, .acq_rel);
                        return;
                    };
                    enumerate(s.gpa, s.base, &s.moves) catch |err| {
                        w.err = err;
                        _ = ctx.stop_grp.fetchMin(grp_idx, .acq_rel);
                        return;
                    };
                    const move_depth: usize = @as(usize, pnode.depth) + 1;
                    for (items, 0..) |item, offset| {
                        const body = &s.moves.items[item.move];
                        const in = input.fromLog(body) catch |err| {
                            w.err = err;
                            _ = ctx.stop_grp.fetchMin(grp_idx, .acq_rel);
                            return;
                        };
                        core.applyPlanted(core_fault, s.state, &in, &s.out) catch |err| {
                            w.err = err;
                            _ = ctx.stop_grp.fetchMin(grp_idx, .acq_rel);
                            return;
                        };
                        if (item.is_new) {
                            same.resetFollowerTo(s.follower, s.base_view);
                            const t: laws.Transition = .{ .before = s.before, .after = s.state, .input = body, .out = &s.out };
                            if (laws.follow(s.follower, &t)) |detail| {
                                Scratch.setFound(&w.found, .client_follows_every_event, detail, move_depth, item.parent, item.move);
                            }
                            if (w.found == null) {
                                s.checkNew(&w.cov, &w.found, item.parent, item.move, move_depth) catch |err| {
                                    w.err = err;
                                    _ = ctx.stop_grp.fetchMin(grp_idx, .acq_rel);
                                    return;
                                };
                            }
                        }
                        if (w.found == null and item.send_again) {
                            s.sendAgain(&body.request, &w.cov, &w.probes, &w.sent_again, &w.found, item.parent, item.move, move_depth) catch |err| {
                                w.err = err;
                                _ = ctx.stop_grp.fetchMin(grp_idx, .acq_rel);
                                return;
                            };
                        }
                        if (w.found != null) {
                            w.fail_item = grp.start + offset;
                            _ = ctx.stop_grp.fetchMin(grp_idx, .acq_rel);
                            return;
                        }
                        if (item.is_new) {
                            same.rewindState(s.state, s.base);
                        } else {
                            same.rewindSessionOnly(s.state, s.base);
                        }
                    }
                }
            }
        };

        gpa: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        options: Options,
        report: Report = .{},
        scratch: Scratch,

        nodes: std.ArrayList(Node) = .empty,
        bytes: std.ArrayList(u8) = .empty,
        seen: SeenMap = .empty,
        /// How many moves from a start the first state left out was.
        cut_depth: ?usize = null,

        pub fn init(gpa: std.mem.Allocator, options: Options) !*Self {
            if (options.states_max < std.enums.values(Root).len or options.states_max > std.math.maxInt(u32)) return error.InvalidOptions;
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            errdefer arena_state.deinit();
            const arena = arena_state.allocator();
            const e = try arena.create(Self);
            e.* = .{
                .gpa = gpa,
                .arena = undefined,
                .options = options,
                .scratch = try Scratch.init(gpa, arena),
            };
            e.arena = arena_state;
            return e;
        }

        pub fn deinit(e: *Self) void {
            const gpa = e.gpa;
            e.scratch.moves.deinit(gpa);
            e.nodes.deinit(gpa);
            e.bytes.deinit(gpa);
            e.seen.deinit(gpa);
            var arena = e.arena;
            arena.deinit();
        }

        /// Holds `e.scratch.state` as a new node, if it is a state the search does not hold yet.
        /// Gives whether it is new.
        fn hold(e: *Self, parent: u32, move: usize, depth: usize) !bool {
            const h = Canon.hash(e.scratch.state);
            if (e.nodes.items.len >= e.options.states_max) {
                if (e.seen.contains(h)) {
                    e.report.met_again += 1;
                } else {
                    if (e.cut_depth == null) e.cut_depth = depth;
                    e.report.left_out += 1;
                }
                return false;
            }
            const entry = try e.seen.getOrPut(e.gpa, h);
            if (entry.found_existing) {
                e.report.met_again += 1;
                return false;
            }
            const encoded = try api.encodeToBuffer(State, e.scratch.state, e.scratch.encoded);
            try e.nodes.append(e.gpa, .{ .start = e.bytes.items.len, .len = @intCast(encoded.len), .parent = parent, .move = @intCast(move), .depth = @intCast(depth) });
            try e.bytes.appendSlice(e.gpa, encoded);
            e.report.max_depth = @max(e.report.max_depth, depth);
            return true;
        }

        fn deinitWorkers(slots: []WorkerSlot, main_gpa: std.mem.Allocator) bool {
            var leaked = false;
            for (slots) |*s| {
                if (s.deinitSlot(main_gpa)) leaked = true;
            }
            return leaked;
        }

        fn replayPhaseBSequential(e: *Self, items: []const PhaseBItem) !void {
            var last_parent: u32 = no_parent;
            for (items) |item| {
                if (item.parent != last_parent) {
                    const pnode = e.nodes.items[item.parent];
                    try e.scratch.loadBytes(e.bytes.items[pnode.start..][0..pnode.len]);
                    try enumerate(e.gpa, e.scratch.base, &e.scratch.moves);
                    last_parent = item.parent;
                }
                const move_depth: usize = @as(usize, e.nodes.items[item.parent].depth) + 1;
                const body = &e.scratch.moves.items[item.move];
                const in = try input.fromLog(body);
                try core.applyPlanted(core_fault, e.scratch.state, &in, &e.scratch.out);
                if (item.is_new) {
                    same.resetFollowerTo(e.scratch.follower, e.scratch.base_view);
                    const t: laws.Transition = .{ .before = e.scratch.before, .after = e.scratch.state, .input = body, .out = &e.scratch.out };
                    if (laws.follow(e.scratch.follower, &t)) |detail| {
                        Scratch.setFound(&e.report.found, .client_follows_every_event, detail, move_depth, item.parent, item.move);
                    }
                    if (e.report.found == null) {
                        try e.scratch.checkNew(&e.report.cov, &e.report.found, item.parent, item.move, move_depth);
                    }
                }
                if (item.refused_code) |code| {
                    e.report.refused_again.getPtr(code).* += 1;
                }
                if (e.report.found == null and item.send_again) {
                    try e.scratch.sendAgain(&body.request, &e.report.cov, &e.report.probes, &e.report.sent_again, &e.report.found, item.parent, item.move, move_depth);
                }
                if (e.report.found != null) break;
                if (item.is_new) {
                    same.rewindState(e.scratch.state, e.scratch.base);
                } else {
                    same.rewindSessionOnly(e.scratch.state, e.scratch.base);
                }
            }
        }

        /// Runs the search from every root.
        pub fn run(e: *Self) !*const Report {
            try e.seen.ensureTotalCapacity(e.gpa, @intCast(e.options.states_max));
            try e.nodes.ensureTotalCapacity(e.gpa, e.options.states_max);
            for (std.enums.values(Root)) |root| {
                var b = try Bench.init(e.gpa);
                defer b.deinit();
                try build(root, &b);
                same.copyState(e.scratch.state, b.state);
                if (try e.hold(no_parent, @backingInt(root), 0)) {
                    same.project(e.scratch.base_view, e.scratch.state);
                    same.resetFollowerTo(e.scratch.follower, e.scratch.base_view);
                    try e.scratch.checkNew(&e.report.cov, &e.report.found, e.nodes.items.len - 1, null, 0);
                }
            }

            const worker_cap = sim_threads.workerCount(max_workers, max_workers, 1);

            const slots = try e.gpa.alloc(WorkerSlot, worker_cap);
            defer e.gpa.free(slots);
            @memset(slots, .{});
            slots[0].scratch = &e.scratch;
            var workers_cleaned = false;
            errdefer if (!workers_cleaned) {
                _ = deinitWorkers(slots, e.gpa);
            };

            var node_slots: std.ArrayList(NodeSlot) = .empty;
            defer node_slots.deinit(e.gpa);
            var phase_b: std.ArrayList(PhaseBItem) = .empty;
            defer phase_b.deinit(e.gpa);
            var groups: std.ArrayList(GroupRange) = .empty;
            defer groups.deinit(e.gpa);

            var level_start: usize = 0;
            var level_end: usize = e.nodes.items.len;
            while (level_start < level_end and e.report.found == null) {
                const level_depth: usize = e.nodes.items[level_start].depth;
                var cursor = level_start;
                while (cursor < level_end and e.report.found == null) {
                    const states_full = e.nodes.items.len >= e.options.states_max;
                    const batch_cap: usize = if (states_full) 2048 else 256;
                    const batch_end = @min(cursor + batch_cap, level_end);
                    const batch_len = batch_end - cursor;
                    const active_a = @min(worker_cap, batch_len);

                    try node_slots.resize(e.gpa, batch_len);
                    for (1..active_a) |i| try slots[i].ensureOwned();
                    for (slots[0..active_a]) |*s| s.resetWaveA();

                    var ctx_a: PhaseACtx = .{
                        .nodes = e.nodes.items,
                        .bytes = e.bytes.items,
                        .seen = &e.seen,
                        .states_full = states_full,
                        .batch_start = cursor,
                        .batch_len = batch_len,
                        .node_slots = node_slots.items,
                        .next_rel = .init(0),
                        .stop_rel = .init(batch_len),
                    };
                    var threads: [max_workers - 1]?std.Thread = @splat(null);
                    for (1..active_a) |i| {
                        threads[i - 1] = std.Thread.spawn(.{}, WorkerSlot.runPhaseA, .{ &slots[i], @as(u16, @intCast(i)), &ctx_a }) catch null;
                    }
                    slots[0].runPhaseA(0, &ctx_a);
                    for (1..active_a) |i| {
                        if (threads[i - 1]) |th| th.join();
                    }

                    var win_found: ?Found = null;
                    for (slots[0..active_a]) |*s| {
                        if (s.err) |err| return err;
                        if (s.found) |f| {
                            if (win_found == null or f.node < win_found.?.node or (f.node == win_found.?.node and (f.move orelse 0) < (win_found.?.move orelse 0))) {
                                win_found = f;
                            }
                        }
                    }
                    if (win_found) |f| {
                        e.report.found = f;
                        break;
                    }

                    const move_depth = level_depth + 1;
                    for (slots[0..active_a]) |*s| {
                        e.report.transitions += s.transitions;
                        e.report.met_again += s.met_again;
                        e.report.left_out += s.left_out;
                        if (s.left_out > 0 and e.cut_depth == null) e.cut_depth = move_depth;
                        e.report.probes += s.probes;
                        e.report.cov.add(&s.cov);
                        for (std.enums.values(Race)) |r| e.report.races.getPtr(r).* += s.races.get(r);
                    }

                    phase_b.clearRetainingCapacity();
                    for (node_slots.items[0..batch_len], 0..) |ns, rel| {
                        const head: u32 = @intCast(cursor + rel);
                        const w = &slots[ns.worker];
                        const rec = w.recs.items[ns.rec];
                        const cands = w.cands.items[rec.cand_start..rec.cand_end];
                        const refs = w.refusals.items[rec.ref_start..rec.ref_end];
                        var ci: usize = 0;
                        var ri: usize = 0;
                        while (ci < cands.len or ri < refs.len) {
                            const take_cand = ri == refs.len or (ci < cands.len and cands[ci].move < refs[ri].move);
                            if (take_cand) {
                                const cand = cands[ci];
                                ci += 1;
                                if (e.nodes.items.len >= e.options.states_max) {
                                    if (e.seen.contains(cand.hash)) {
                                        e.report.met_again += 1;
                                    } else {
                                        if (e.cut_depth == null) e.cut_depth = move_depth;
                                        e.report.left_out += 1;
                                    }
                                } else {
                                    const entry = try e.seen.getOrPut(e.gpa, cand.hash);
                                    if (entry.found_existing) {
                                        e.report.met_again += 1;
                                    } else {
                                        try e.nodes.append(e.gpa, .{
                                            .start = e.bytes.items.len,
                                            .len = cand.len,
                                            .parent = head,
                                            .move = cand.move,
                                            .depth = @intCast(move_depth),
                                        });
                                        try e.bytes.appendSlice(e.gpa, w.cand_bytes.items[cand.start..][0..cand.len]);
                                        e.report.max_depth = @max(e.report.max_depth, move_depth);
                                        try phase_b.append(e.gpa, .{
                                            .parent = head,
                                            .move = cand.move,
                                            .is_new = true,
                                            .send_again = cand.is_request,
                                            .refused_code = null,
                                        });
                                    }
                                }
                            } else {
                                const ref = refs[ri];
                                ri += 1;
                                const cnt_ptr = e.report.refused.getPtr(ref.code);
                                cnt_ptr.* += 1;
                                if ((cnt_ptr.* - 1) % refused_again_stride == 0) {
                                    try phase_b.append(e.gpa, .{
                                        .parent = head,
                                        .move = ref.move,
                                        .is_new = false,
                                        .send_again = true,
                                        .refused_code = ref.code,
                                    });
                                }
                            }
                        }
                    }

                    if (phase_b.items.len > 0) {
                        groups.clearRetainingCapacity();
                        var gi: usize = 0;
                        while (gi < phase_b.items.len) {
                            const p = phase_b.items[gi].parent;
                            var gend = gi + 1;
                            while (gend < phase_b.items.len and phase_b.items[gend].parent == p) : (gend += 1) {}
                            try groups.append(e.gpa, .{ .start = @intCast(gi), .end = @intCast(gend) });
                            gi = gend;
                        }
                        const active_b = @min(worker_cap, groups.items.len);
                        for (1..active_b) |i| try slots[i].ensureOwned();
                        for (slots[0..active_b]) |*s| s.resetWaveB();

                        var ctx_b: PhaseBCtx = .{
                            .nodes = e.nodes.items,
                            .bytes = e.bytes.items,
                            .items = phase_b.items,
                            .groups = groups.items,
                            .next_grp = .init(0),
                            .stop_grp = .init(groups.items.len),
                        };
                        var threads_b: [max_workers - 1]?std.Thread = @splat(null);
                        for (1..active_b) |i| {
                            threads_b[i - 1] = std.Thread.spawn(.{}, WorkerSlot.runPhaseB, .{ &slots[i], &ctx_b }) catch null;
                        }
                        slots[0].runPhaseB(&ctx_b);
                        for (1..active_b) |i| {
                            if (threads_b[i - 1]) |th| th.join();
                        }

                        var min_fail_item: usize = std.math.maxInt(usize);
                        for (slots[0..active_b]) |*s| {
                            if (s.err) |err| return err;
                            if (s.found != null) min_fail_item = @min(min_fail_item, s.fail_item);
                        }
                        if (min_fail_item < phase_b.items.len) {
                            try e.replayPhaseBSequential(phase_b.items[0 .. min_fail_item + 1]);
                            break;
                        }
                        for (slots[0..active_b]) |*s| {
                            e.report.probes += s.probes;
                            e.report.sent_again += s.sent_again;
                            e.report.cov.add(&s.cov);
                        }
                        for (phase_b.items) |item| {
                            if (item.refused_code) |code| e.report.refused_again.getPtr(code).* += 1;
                        }
                    }

                    cursor = batch_end;
                }
                level_start = level_end;
                level_end = e.nodes.items.len;
            }

            workers_cleaned = true;
            if (deinitWorkers(slots, e.gpa)) return error.MemoryLeak;

            e.report.states = e.nodes.items.len;
            // Complete as far as the last depth before the first state left out; with none left
            // out, as far as the search went.
            e.report.complete_depth = if (e.cut_depth) |cut| cut - 1 else e.report.max_depth;
            return &e.report;
        }

        /// Makes the state of node `index` the one moves start from.
        fn load(e: *Self, index: usize) !void {
            const node = e.nodes.items[index];
            try e.scratch.loadBytes(e.bytes.items[node.start..][0..node.len]);
        }

        /// Prints how much the search covered.
        pub fn printSummary(e: *const Self) void {
            const report = &e.report;
            std.debug.print("explore: {d} states, {d} transitions between them, {d} of which met a state again and {d} a state past the bound\n", .{
                report.states,
                report.transitions,
                report.met_again,
                report.left_out,
            });
            if (report.left_out == 0) {
                std.debug.print("explore: complete: every state there is from the starts is held, the deepest {d} moves from a start, and every move from each was made\n", .{report.max_depth});
            } else {
                std.debug.print("explore: complete to {d} moves from a start: every state that close is held, and every move from each was made; the deepest state held is {d} moves from a start\n", .{ report.complete_depth, report.max_depth });
            }
            var refused_again: u64 = 0;
            for (std.enums.values(api.ErrorCode)) |code| refused_again += report.refused_again.get(code);
            std.debug.print("explore: {d} more steps of calls sent again and of settling; {d} calls sent again, {d} of them refused calls\n", .{ report.probes, report.sent_again, refused_again });
            for (std.enums.values(Race)) |race| {
                if (raceIsMet(race)) std.debug.print("  {s}: {d}\n", .{ @tagName(race), report.races.get(race) });
            }
        }

        /// Prints what the search found, and the moves that lead to it from a start.
        pub fn printFound(e: *Self) !void {
            const found = e.report.found orelse return;
            std.debug.print("explore: {s}: {s}\n  the law: {s}\n", .{ @tagName(found.law), found.detail, laws.registry.get(found.law).says });
            var path: std.ArrayList(u32) = .empty;
            defer path.deinit(e.gpa);
            var at: u32 = @intCast(found.node);
            while (at != no_parent) : (at = e.nodes.items[at].parent) try path.append(e.gpa, at);
            std.mem.reverse(u32, path.items);
            std.debug.print("  from the start `{s}`\n", .{@tagName(std.enums.values(Root)[e.nodes.items[path.items[0]].move])});
            for (path.items[1..]) |child| {
                const node = e.nodes.items[child];
                try e.load(node.parent);
                try enumerate(e.gpa, e.scratch.base, &e.scratch.moves);
                std.debug.print("  {d}. ", .{node.depth});
                same.print(input.Body, &e.scratch.moves.items[node.move]);
                std.debug.print("\n", .{});
            }
            try e.load(found.node);
            try enumerate(e.gpa, e.scratch.base, &e.scratch.moves);
            if (found.move) |move| {
                std.debug.print("  {d}. ", .{found.depth});
                same.print(input.Body, &e.scratch.moves.items[move]);
                std.debug.print("\n", .{});
            } else {
                std.debug.print("  then every driver answers and the clock ticks\n", .{});
            }
        }
    };
}

// ---------------------------------------------------------------------------------------------
// Every move from a state
// ---------------------------------------------------------------------------------------------

const Moves = struct {
    gpa: std.mem.Allocator,
    list: *std.ArrayList(input.Body),
    state: *const State,
    number: u64,

    fn add(m: *Moves, body: input.Body) !void {
        try m.list.append(m.gpa, body);
    }

    fn callAs(m: *Moves, origin: api.CallerOrigin, history: ids.HistoryId, session: ids.SessionId, number: u64, c: input.Call) !void {
        const slot = try m.list.addOne(m.gpa);
        slot.* = .{ .request = .{
            .origin = origin,
            .history = history,
            .session = session,
            .number = number,
            .content_hash = api.digest(input.Call, &c),
            .call = c,
        } };
    }

    /// A call of the search's session, under its next number.
    fn call(m: *Moves, origin: api.CallerOrigin, c: input.Call) !void {
        try m.callAs(origin, m.state.history, m.state.sessions.items[0].id, m.number, c);
    }

    /// A computer the state does not hold.
    fn nowhere(m: *const Moves) ids.ComputerId {
        return ids.make(ids.ComputerId, m.state.next.computer);
    }

    /// A session the table does not hold: the first that was given and pushed out, or else the
    /// next one, never given.
    fn sessionNotHeld(m: *const Moves) ids.SessionId {
        var raw: u64 = 1;
        while (raw < m.state.next.session) : (raw += 1) {
            if (laws.rowOf(&m.state.sessions, ids.make(ids.SessionId, raw)) == null) break;
        }
        return ids.make(ids.SessionId, raw);
    }

    /// The calls the core refuses before it reads them: one from inside a computer, one of a
    /// session the table does not hold, and one of a session of another history.
    fn callsOfNoSession(m: *Moves) !void {
        const start: input.Call = .{ .computers_start = .{ .computer = m.nowhere() } };
        try m.call(.computer, start);
        try m.callAs(.host, m.state.history, m.sessionNotHeld(), 1, start);
        try m.callAs(.host, ids.make(ids.HistoryId, ids.raw(m.state.history) + 1), m.state.sessions.items[0].id, m.number, start);
    }

    /// Every call of `kind` the search makes: on every row it can name, and for each table one
    /// call on a row the state does not hold. A call added to the core does not compile until it
    /// has its moves here.
    fn calls(m: *Moves, comptime kind: coverage.CallKind) !void {
        const state = m.state;
        const the_host = text(api.Host, host);
        var hosts: api.SecretHosts = .{};
        hosts.appendAssumeCapacity(the_host);
        switch (kind) {
            // A name no computer has, beside any other computer, and the name a computer has. The
            // state is read without its names, so neither answer may hang on which text a name is.
            .computers_setup => {
                try m.call(.host, .{ .computers_setup = .{ .name = numbered(api.ComputerName, "c", state.next.computer), .network_mode = .limited } });
                if (state.computers.len > 0) try m.call(.host, .{ .computers_setup = .{ .name = state.computers.items[0].name, .network_mode = .limited } });
            },
            .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {
                if (kind == .computers_start) try m.call(.host, .{ .computers_start = .{ .computer = m.nowhere() } });
                for (state.computers.constSlice()) |*c| try m.call(.host, @unionInit(input.Call, @tagName(kind), .{ .computer = c.id }));
            },
            // One import of the same folder into every computer, and into one the state does not
            // hold.
            .computers_import => {
                try m.call(.host, .{ .computers_import = .{ .computer = m.nowhere(), .spec = import_spec } });
                for (state.computers.constSlice()) |*c| try m.call(.host, .{ .computers_import = .{ .computer = c.id, .spec = import_spec } });
            },
            .network_set_mode => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_set_mode = .{ .computer = c.id, .mode = nextMode(c.network_mode) } });
            },
            .network_allow_host => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_allow_host = .{ .computer = c.id, .host = the_host } });
            },
            .network_revoke_host => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_revoke_host = .{ .computer = c.id, .host = the_host } });
            },
            .network_read_host => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_read_host = .{ .computer = c.id, .host = the_host } });
            },
            .network_unread_host => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_unread_host = .{ .computer = c.id, .host = the_host } });
            },
            .secrets_add => {
                try m.call(.host, .{ .secrets_add = .{ .name = numbered(api.SecretName, "s", state.next.secret), .allowed_hosts = hosts, .value_digest = @splat(0) } });
                // No host, and a name another secret has.
                try m.call(.host, .{ .secrets_add = .{ .name = numbered(api.SecretName, "none", state.next.secret), .allowed_hosts = .{}, .value_digest = @splat(0) } });
                if (state.secrets.len > 0) try m.call(.host, .{ .secrets_add = .{ .name = state.secrets.items[0].name, .allowed_hosts = hosts, .value_digest = @splat(0) } });
            },
            .secrets_attach => for (state.secrets.constSlice()) |*s| {
                for (state.computers.constSlice()) |*c| {
                    for (env_vars) |env_var| {
                        try m.call(.host, .{ .secrets_attach = .{ .secret = s.id, .computer = c.id, .env_var = text(api.EnvVar, env_var) } });
                    }
                }
            },
            .secrets_detach => for (state.secrets.constSlice()) |*s| {
                for (state.computers.constSlice()) |*c| try m.call(.host, .{ .secrets_detach = .{ .secret = s.id, .computer = c.id } });
            },
            .secrets_delete => {
                try m.call(.host, .{ .secrets_delete = .{ .secret = ids.make(ids.SecretId, state.next.secret) } });
                for (state.secrets.constSlice()) |*s| try m.call(.host, .{ .secrets_delete = .{ .secret = s.id } });
            },
            .checkpoints_create => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .checkpoints_create = .{ .computer = c.id, .label = null } });
            },
            .checkpoints_restore => for (state.computers.constSlice()) |*c| {
                const checkpoints = checkpointsFor(state, c);
                for (checkpoints.constSlice()) |checkpoint| try m.call(.host, .{ .checkpoints_restore = .{ .computer = c.id, .checkpoint = checkpoint } });
            },
            .checkpoints_fork => {
                for (state.computers.constSlice()) |*c| {
                    const checkpoints = checkpointsFor(state, c);
                    for (checkpoints.constSlice()) |checkpoint| {
                        try m.call(.host, .{ .checkpoints_fork = .{ .computer = c.id, .checkpoint = checkpoint, .name = numbered(api.ComputerName, "f", state.next.computer) } });
                    }
                }
                // A name another computer has.
                if (state.computers.len > 0) {
                    const first = &state.computers.items[0];
                    try m.call(.host, .{ .checkpoints_fork = .{ .computer = first.id, .checkpoint = checkpointsFor(state, first).items[0], .name = first.name } });
                }
            },
            .links_approve => for (state.links.constSlice()) |*link| {
                try m.call(.host, .{ .links_approve = .{ .link = link.id } });
            },
            .links_deny => {
                try m.call(.host, .{ .links_deny = .{ .link = ids.make(ids.LinkId, state.next.link) } });
                for (state.links.constSlice()) |*link| try m.call(.host, .{ .links_deny = .{ .link = link.id } });
            },
            // A forward of a port listened on, the preview, and a callback, which opens only with
            // its link.
            .ports_open => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .ports_open = .{ .computer = c.id, .guest_port = guest_port, .kind = .oneshot_callback } });
                try m.call(.host, .{ .ports_open = .{ .computer = c.id, .guest_port = listen_first, .kind = .forward } });
                try m.call(.host, .{ .ports_open = .{ .computer = c.id, .guest_port = 0, .kind = .preview } });
            },
            // A pre-grant of the ports listened on.
            .ports_grant => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .ports_grant = .{ .computer = c.id, .first = listen_first, .last = listen_first + 1 } });
            },
            .ports_revoke => for (state.port_grants.constSlice()) |g| {
                try m.call(.host, .{ .ports_revoke = g });
            },
            .ports_close => {
                try m.call(.host, .{ .ports_close = .{ .port = ids.make(ids.PortId, state.next.port) } });
                for (state.ports.constSlice()) |*port| try m.call(.host, .{ .ports_close = .{ .port = port.id } });
            },
            // Rules are of one computer: the first. A rule that denies the host, a narrowing; one
            // that holds it, another rule under the same id; and one that allows it, a widening.
            .network_add_rule => if (state.computers.len > 0) {
                const c = &state.computers.items[0];
                try m.call(.host, .{ .network_add_rule = .{ .computer = c.id, .rule = rule(.deny) } });
                try m.call(.host, .{ .network_add_rule = .{ .computer = c.id, .rule = rule(.hold) } });
                var allow = rule(.allow);
                allow.id = text(api.RuleId, "r3");
                try m.call(.host, .{ .network_add_rule = .{ .computer = c.id, .rule = allow } });
            },
            // Each rule there is, and of the first computer the search's, there or not.
            .network_remove_rule => {
                if (state.computers.len > 0) try m.call(.host, .{ .network_remove_rule = .{ .computer = state.computers.items[0].id, .id = text(api.RuleId, rule_id) } });
                for (state.rules.constSlice()) |*row| try m.call(.host, .{ .network_remove_rule = .{ .computer = row.computer, .id = row.rule.id } });
            },
            .network_ask_unlisted => if (state.computers.len > 0) {
                const c = &state.computers.items[0];
                try m.call(.host, .{ .network_ask_unlisted = .{ .computer = c.id, .on = !c.ask_unlisted } });
            },
            // A grant of the search's port to each computer, and one of a port below 1024 to the
            // first.
            .network_grant_service => {
                for (state.computers.constSlice()) |*c| {
                    try m.call(.host, .{ .network_grant_service = .{ .computer = c.id, .port = service_port, .name = text(api.ServiceName, "ollama") } });
                }
                if (state.computers.len > 0) try m.call(.host, .{ .network_grant_service = .{ .computer = state.computers.items[0].id, .port = 80, .name = text(api.ServiceName, "ollama") } });
            },
            // A revoke of the search's port of each computer, granted or not.
            .network_revoke_service => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_revoke_service = .{ .computer = c.id, .port = service_port } });
            },
            // Each answer to each line open, on the ask as it is now; and one on the ask before it.
            .network_answer_ask => for (state.ask_lines.constSlice()) |*l| {
                const revision = if (laws.rowOf(&state.computers, l.computer)) |c| c.ask_revision else 0;
                switch (l.status) {
                    .held, .not_answered => for (std.enums.values(api.AskAction)) |action| {
                        try m.call(.host, .{ .network_answer_ask = .{ .computer = l.computer, .fingerprint = l.fingerprint, .line = l.line, .action = action, .revision = revision } });
                    },
                    .answered => try m.call(.host, .{ .network_answer_ask = .{ .computer = l.computer, .fingerprint = l.fingerprint, .line = l.line, .action = .deny, .revision = revision } }),
                }
                if (revision > 0) {
                    try m.call(.host, .{ .network_answer_ask = .{ .computer = l.computer, .fingerprint = l.fingerprint, .line = l.line, .action = .allow_once, .revision = revision - 1 } });
                }
            },
            // Each line set aside, and a line number it no longer has.
            .network_dismiss_ask => for (state.ask_lines.constSlice()) |*l| {
                try m.call(.host, .{ .network_dismiss_ask = .{ .computer = l.computer, .fingerprint = l.fingerprint, .line = l.line } });
                try m.call(.host, .{ .network_dismiss_ask = .{ .computer = l.computer, .fingerprint = l.fingerprint, .line = l.line + 1 } });
            },
            // The search's extension on the first computer: of its one part, staged or not.
            .extensions_install => if (state.computers.len > 0) {
                try m.call(.host, .{ .extensions_install = extensionChange(state.computers.items[0].id, 1) });
            },
            .extensions_enable => if (state.computers.len > 0) {
                try m.call(.host, .{ .extensions_enable = extensionChange(state.computers.items[0].id, 1) });
            },
            .extensions_disable => if (state.computers.len > 0) {
                try m.call(.host, .{ .extensions_disable = .{ .computer = state.computers.items[0].id, .id = text(api.ExtensionId, extension_id) } });
            },
            .extensions_remove => try m.call(.host, .{ .extensions_remove = .{ .id = text(api.ExtensionId, extension_id) } }),
        }
    }

    /// Every observation of `kind` the search makes: of every row, and of one the state does not
    /// hold. An observation added to the core does not compile until it has its moves here.
    fn observations(m: *Moves, comptime kind: std.meta.Tag(input.Observation)) !void {
        const state = m.state;
        switch (kind) {
            // Of the computer's current helper and of the one before it, with a callback or not.
            .link_requested => {
                const plain = text(api.Url, url);
                const callback = text(api.Url, callback_url);
                for (state.computers.constSlice()) |*c| {
                    for ([_]u32{ c.helper_gen, c.helper_gen -| 1 }) |helper_gen| {
                        try m.add(.{ .observation = .{ .link_requested = .{ .computer = c.id, .helper_gen = helper_gen, .url = plain, .callback_port = null } } });
                        try m.add(.{ .observation = .{ .link_requested = .{ .computer = c.id, .helper_gen = helper_gen, .url = callback, .callback_port = callback_port } } });
                    }
                }
                try m.add(.{ .observation = .{ .link_requested = .{ .computer = m.nowhere(), .helper_gen = 1, .url = plain, .callback_port = null } } });
            },
            // The current helper of each computer exits, or the one before it.
            .computer_exited => {
                for (state.computers.constSlice()) |*c| {
                    try m.add(.{ .observation = .{ .computer_exited = .{ .computer = c.id, .helper_gen = c.helper_gen } } });
                    if (c.helper_gen > 0) try m.add(.{ .observation = .{ .computer_exited = .{ .computer = c.id, .helper_gen = c.helper_gen - 1 } } });
                }
                try m.add(.{ .observation = .{ .computer_exited = .{ .computer = m.nowhere(), .helper_gen = 1 } } });
            },
            .port_finished => {
                try m.add(.{ .observation = .{ .port_finished = .{ .port = ids.make(ids.PortId, state.next.port) } } });
                for (state.ports.constSlice()) |*port| try m.add(.{ .observation = .{ .port_finished = .{ .port = port.id } } });
            },
            // The first computer's current helper holds a request, or the one before it does.
            .held => if (state.computers.len > 0) {
                const c = &state.computers.items[0];
                try m.add(.{ .observation = .{ .held = heldRequest(c.id, c.helper_gen) } });
                if (c.helper_gen > 0) try m.add(.{ .observation = .{ .held = heldRequest(c.id, c.helper_gen - 1) } });
            },
            // The yes of each line spent, by the current helper; and one of a line not raised.
            .yes_spent => {
                for (state.ask_lines.constSlice()) |*l| {
                    const helper_gen = if (laws.rowOf(&state.computers, l.computer)) |c| c.helper_gen else 1;
                    try m.add(.{ .observation = .{ .yes_spent = .{ .computer = l.computer, .helper_gen = helper_gen, .fingerprint = l.fingerprint, .line = l.line } } });
                }
                if (state.computers.len > 0) {
                    const c = &state.computers.items[0];
                    try m.add(.{ .observation = .{ .yes_spent = .{ .computer = c.id, .helper_gen = c.helper_gen, .fingerprint = held_fingerprint, .line = state.next_ask_line } } });
                }
            },
            // Each held line's request ends without going on.
            .hold_ended => for (state.ask_lines.constSlice()) |*l| {
                const helper_gen = if (laws.rowOf(&state.computers, l.computer)) |c| c.helper_gen else 1;
                try m.add(.{ .observation = .{ .hold_ended = .{ .computer = l.computer, .helper_gen = helper_gen, .fingerprint = l.fingerprint, .how = .limit } } });
            },
            // The engine reaches each computer's current helper again, or the one before it.
            .helper_listening => for (state.computers.constSlice()) |*c| {
                for ([_]u32{ c.helper_gen, c.helper_gen -| 1 }) |helper_gen| {
                    try m.add(.{ .observation = .{ .helper_listening = .{ .computer = c.id, .helper_gen = helper_gen } } });
                }
            },
            // The current helper of each computer holds it paused, for a full disk; or the one before
            // it did.
            .computer_paused => for (state.computers.constSlice()) |*c| {
                // An older helper does not say why.
                try m.add(.{ .observation = .{ .computer_paused = .{ .computer = c.id, .helper_gen = c.helper_gen, .cause = null } } });
                for ([_]u32{ c.helper_gen, c.helper_gen -| 1 }) |helper_gen| {
                    try m.add(.{ .observation = .{ .computer_paused = .{ .computer = c.id, .helper_gen = helper_gen, .cause = .disk_full } } });
                }
            },
            // Of the computer's current helper: nothing, and a port a pre-grant may cover; of the
            // one before it, that port.
            .listeners_seen => for (state.computers.constSlice()) |*c| {
                var seen: input.ListenersSeen = .{ .computer = c.id, .helper_gen = c.helper_gen, .listeners = .{} };
                try m.add(.{ .observation = .{ .listeners_seen = seen } });
                seen.listeners.appendAssumeCapacity(.{ .port = listen_first, .loopback_only = true });
                try m.add(.{ .observation = .{ .listeners_seen = seen } });
                seen.helper_gen = c.helper_gen -| 1;
                try m.add(.{ .observation = .{ .listeners_seen = seen } });
            },
        }
    }

    /// Every answer a driver may give to every operation under way, and answers that end
    /// nothing. A way to answer added to the core does not compile until it has its moves here.
    fn results(m: *Moves) !void {
        const state = m.state;
        for (state.operations.constSlice()) |*op| {
            inline for (comptime std.enums.values(std.meta.Tag(core.effects.DriverOutcome))) |outcome| {
                switch (outcome) {
                    .ok => try m.add(.{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = .ok } }),
                    .gave_up => try m.add(.{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = .gave_up } }),
                    .failed => for (std.enums.values(core.effects.DriverFailure)) |failure| {
                        try m.add(.{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = .{ .failed = failure } } });
                    },
                }
            }
        }
        try m.add(.{ .driver = .{ .effect = ids.make(ids.EffectId, state.next.effect), .op = ids.make(ids.OperationId, state.next.operation), .outcome = .ok } });
        if (state.operations.len > 0) {
            const op = &state.operations.items[0];
            try m.add(.{ .driver = .{ .effect = op.effect, .op = ids.make(ids.OperationId, state.next.operation), .outcome = .ok } });
        }
    }
};

fn nextMode(mode: api.NetworkMode) api.NetworkMode {
    return switch (mode) {
        .open => .limited,
        .limited => .closed,
        .closed => .open,
    };
}

/// Whether the core may take `checkpoint` for one that exists.
fn mayExist(state: *const State, checkpoint: u64) bool {
    for (state.failed_checkpoints.constSlice()) |failed| {
        if (ids.raw(failed) == checkpoint) return false;
    }
    for (state.operations.constSlice()) |*op| {
        switch (op.work) {
            .create_checkpoint => |*w| if (ids.raw(w.checkpoint) == checkpoint) return false,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        }
    }
    return true;
}

/// The checkpoints a restore or a fork of `computer` is tried with: the one it is at, another
/// that may exist, and one the core has to refuse.
fn checkpointsFor(state: *const State, computer: *const api.ComputerRow) api.List(ids.CheckpointId, 3) {
    var out: api.List(ids.CheckpointId, 3) = .{};
    const at = computer.last_checkpoint orelse computer.parent_checkpoint;
    if (at) |checkpoint| out.appendAssumeCapacity(checkpoint);
    var raw: u64 = 1;
    while (raw < state.next.checkpoint) : (raw += 1) {
        if (at) |checkpoint| {
            if (ids.raw(checkpoint) == raw) continue;
        }
        if (mayExist(state, raw)) {
            out.appendAssumeCapacity(ids.make(ids.CheckpointId, raw));
            break;
        }
    }
    // One whose creation failed, or one being made, or one never handed out.
    var refused: u64 = state.next.checkpoint;
    for (state.operations.constSlice()) |*op| {
        switch (op.work) {
            .create_checkpoint => |*w| refused = ids.raw(w.checkpoint),
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        }
    }
    if (state.failed_checkpoints.len > 0) refused = ids.raw(state.failed_checkpoints.items[0]);
    out.appendAssumeCapacity(ids.make(ids.CheckpointId, refused));
    return out;
}

/// Every move the search makes from `state`: the inputs of every kind. Each list of kinds is
/// walked whole, and each kind is handled by a switch with no other case: a kind of input, a
/// call (`coverage.CallKind` holds the core's calls to those of `api.MutationCall`), an
/// observation or a driver's answer added to the core does not compile until it has its moves.
fn enumerate(gpa: std.mem.Allocator, state: *const State, list: *std.ArrayList(input.Body)) !void {
    list.clearRetainingCapacity();
    const session = &state.sessions.items[0];
    var m: Moves = .{ .gpa = gpa, .list = list, .state = state, .number = if (session.last) |last| last.number + 1 else 1 };
    inline for (comptime std.enums.values(std.meta.Tag(input.Body))) |kind| {
        switch (kind) {
            // Sessions, from your Mac and from inside a computer.
            .register => {
                try m.add(.{ .register = .{ .origin = .host } });
                try m.add(.{ .register = .{ .origin = .computer } });
            },
            .request => {
                try m.callsOfNoSession();
                inline for (comptime std.enums.values(coverage.CallKind)) |call| try m.calls(call);
            },
            .driver => try m.results(),
            .observation => inline for (comptime std.enums.values(std.meta.Tag(input.Observation))) |seen| try m.observations(seen),
            // The clock: one move on, and a reading older than the last.
            .clock => {
                try m.add(.{ .clock = .{ .awake_ns = state.awake_ns + tick_ns } });
                if (state.awake_ns > 0) try m.add(.{ .clock = .{ .awake_ns = state.awake_ns - 1 } });
            },
            // The one part of the search's extension, staged for the first computer.
            .extension_part => if (state.computers.len > 0) try m.add(extensionPart(state.computers.items[0].id)),
        }
    }
}

fn sumOf(counts: *const std.EnumArray(api.ErrorCode, u64)) u64 {
    var sum: u64 = 0;
    for (std.enums.values(api.ErrorCode)) |code| sum += counts.get(code);
    return sum;
}

/// Checks the accounting invariants that hold for every completed search with no broken law,
/// whatever `states_max` it ran with.
fn verifyReportAccounting(report: *const Report, expected_states: usize, log: bool) !void {
    if (report.found != null) return error.ViolationFound;
    if (report.states != expected_states) {
        if (log) std.debug.print("explore: held {d} states, expected {d}\n", .{ report.states, expected_states });
        return error.StatesMismatch;
    }
    if (report.cov.laws.get(.state_holds_its_invariants) < report.transitions) {
        if (log) std.debug.print("explore: state_holds_its_invariants checked {d} times, fewer than {d} transitions\n", .{
            report.cov.laws.get(.state_holds_its_invariants),
            report.transitions,
        });
        return error.InvariantCountTooLow;
    }
    // A law of calls is counted once for each call it speaks of, and for no other move: the law
    // of sessions for each register from your Mac, the laws of accepted and of refused calls for
    // each call the core carried out, one or the other.
    if (report.cov.laws.get(.sessions_evict_the_one_used_longest_ago) != report.states) {
        if (log) std.debug.print("explore: sessions_evict_the_one_used_longest_ago checked {d} times, expected {d}\n", .{
            report.cov.laws.get(.sessions_evict_the_one_used_longest_ago),
            report.states,
        });
        return error.SessionEvictionCountMismatch;
    }
    var accepted_calls: u64 = 0;
    var refused_calls: u64 = 0;
    for (std.enums.values(coverage.CallKind)) |kind| {
        accepted_calls += report.cov.calls.get(kind).get(.accepted);
        refused_calls += report.cov.calls.get(kind).get(.refused);
    }
    if (report.cov.laws.get(.accepted_call_does_what_it_answers) != accepted_calls) {
        if (log) std.debug.print("explore: accepted_call_does_what_it_answers checked {d} times, expected {d}\n", .{
            report.cov.laws.get(.accepted_call_does_what_it_answers),
            accepted_calls,
        });
        return error.AcceptedLawCountMismatch;
    }
    if (report.cov.laws.get(.refused_call_changes_only_its_session) != refused_calls) {
        if (log) std.debug.print("explore: refused_call_changes_only_its_session checked {d} times, expected {d}\n", .{
            report.cov.laws.get(.refused_call_changes_only_its_session),
            refused_calls,
        });
        return error.RefusedLawCountMismatch;
    }
    if (report.cov.laws.get(.call_is_refused_for_a_reason_that_holds) != accepted_calls + refused_calls) {
        if (log) std.debug.print("explore: call_is_refused_for_a_reason_that_holds checked {d} times, expected {d}\n", .{
            report.cov.laws.get(.call_is_refused_for_a_reason_that_holds),
            accepted_calls + refused_calls,
        });
        return error.ReasonLawCountMismatch;
    }
    if (sumOf(&report.refused) != refused_calls) {
        if (log) std.debug.print("explore: refused total {d}, expected {d}\n", .{ sumOf(&report.refused), refused_calls });
        return error.RefusedTotalMismatch;
    }

    // Every failure a call was refused with: a call refused with it was sent again.
    for (std.enums.values(api.ErrorCode)) |code| {
        if (report.refused.get(code) != 0 and report.refused_again.get(code) == 0) {
            if (log) std.debug.print("explore: no call refused with {s} was sent again\n", .{@tagName(code)});
            return error.RefusedNotRetried;
        }
    }
    if (report.refused_again.get(.unknown_computer) == 0 or
        report.refused.get(.unknown_computer) <= refused_again_stride * (report.refused_again.get(.unknown_computer) - 1))
    {
        if (log) std.debug.print("explore: refused_again stride check failed for unknown_computer ({d} refused, {d} sent again)\n", .{
            report.refused.get(.unknown_computer),
            report.refused_again.get(.unknown_computer),
        });
        return error.RefusedStrideMismatch;
    }
    if (report.sent_again <= report.states) {
        if (log) std.debug.print("explore: sent_again {d} did not exceed {d} states\n", .{ report.sent_again, report.states });
        return error.SentAgainTooLow;
    }
}

/// Verifies every bound, race, law, accounting, and coverage gate on a full default-bound
/// (`Options{}`) search report, under both `prod` and `tiny` limits profiles.
pub fn verifyFullReport(report: *const Report) !void {
    return verifyFullReportInner(report, true);
}

fn verifyFullReportInner(report: *const Report, log: bool) !void {
    const default_states_max = (Options{}).states_max;
    try verifyReportAccounting(report, default_states_max, log);

    // Thousands of states, each one of a kind, and every move from each of them.
    if (report.transitions <= 800_000) {
        if (log) std.debug.print("explore: transitions {d}, expected > 800000\n", .{report.transitions});
        return error.TransitionsTooLow;
    }
    if (report.met_again <= 500_000 or report.left_out == 0) {
        if (log) std.debug.print("explore: met_again {d}, left_out {d} (expected > 500000 and > 0)\n", .{ report.met_again, report.left_out });
        return error.MetAgainOrLeftOutTooLow;
    }
    // Complete to two moves from a start, and it holds states one move deeper: the bound was
    // met among those.
    if (report.complete_depth != 2 or report.max_depth != 3) {
        if (log) std.debug.print("explore: complete_depth {d}, max_depth {d} (expected 2 and 3)\n", .{ report.complete_depth, report.max_depth });
        return error.DepthMismatch;
    }
    if (report.probes <= 50_000) {
        if (log) std.debug.print("explore: probes {d}, expected > 50000\n", .{report.probes});
        return error.ProbesTooLow;
    }
    for (std.enums.values(Race)) |race| {
        if (raceIsMet(race) and report.races.get(race) == 0) {
            if (log) std.debug.print("explore: never met: {s}\n", .{@tagName(race)});
            return error.RaceNotMet;
        }
    }
    // Every law read from one transition met a move that is one of its cases, and the one that
    // reads every state was counted on every move.
    for (laws.transition_laws) |entry| {
        if (report.cov.laws.get(entry.law) == 0) {
            if (log) std.debug.print("explore: no move was a case of: {s}\n", .{@tagName(entry.law)});
            return error.TransitionLawNotMet;
        }
    }
    if (report.refused_again.get(.unknown_computer) <= 100) {
        if (log) std.debug.print("explore: refused_again.unknown_computer {d}, expected > 100\n", .{report.refused_again.get(.unknown_computer)});
        return error.UnknownComputerRetriesTooLow;
    }

    // Every cell of the moves table, every event, the eviction of a session among them, every
    // effect, every way a call is accepted and every end of every operation: all that a history
    // can meet of these lists, the search met.
    var cov = report.cov;
    if (cov.events.get(.session_evicted) == 0) {
        if (log) std.debug.print("explore: never met: session_evicted\n", .{});
        return error.SessionEvictedNotMet;
    }
    var missing: usize = 0;
    inline for (.{ coverage.Family.cells, .events, .effects, .works, .failures, .accepted, .failed }) |family| {
        var i: usize = 0;
        while (coverage.bucketAt(&cov, family, i)) |bucket| : (i += 1) {
            if (bucket.tracked and bucket.hits.* == 0) {
                if (log) std.debug.print("explore: never met: {s}\n", .{bucket.name.slice()});
                missing += 1;
            }
        }
    }
    if (missing != 0) return error.CoverageBucketNotMet;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "the search holds its smoke bound, every law holds on every move, and report accounting holds" {
    // Full 20,000-state search and `verifyFullReport` run in `zig build sim` (`prod`) and
    // `zig build sim-tiny` (`tiny`); this unit test bounds the search to a fast smoke budget
    // so `zig build test` proves transition laws, settling, retries, and report accounting
    // without repeating the full 20,000-state BFS.
    const e = try Explorer(.none).init(testing.allocator, .{ .states_max = 500 });
    defer e.deinit();
    const report = try e.run();
    if (report.found != null) {
        try e.printFound();
        return error.TestUnexpectedResult;
    }
    try verifyReportAccounting(report, e.options.states_max, true);
    try testing.expect(report.transitions > 10_000);
    try testing.expect(report.met_again > 5_000 and report.left_out > 0);
    try testing.expect(report.complete_depth >= 1);
    try testing.expect(report.max_depth >= 2);
    try testing.expect(report.probes > 1_000);
    try testing.expect(report.cov.events.get(.session_evicted) > 0);
}

test "verifyFullReport accepts a complete report and rejects missing races, laws, coverage, or accounting" {
    var r: Report = .{
        .states = (Options{}).states_max,
        .transitions = 900_000,
        .met_again = 600_000,
        .left_out = 1,
        .complete_depth = 2,
        .max_depth = 3,
        .probes = 60_000,
        .sent_again = (Options{}).states_max + 1,
    };
    for (std.enums.values(Race)) |race| {
        if (raceIsMet(race)) r.races.set(race, 1);
    }
    for (laws.transition_laws) |entry| r.cov.laws.set(entry.law, 1);
    r.cov.laws.set(.state_holds_its_invariants, r.transitions);
    r.cov.laws.set(.sessions_evict_the_one_used_longest_ago, r.states);
    r.cov.calls.getPtr(.computers_setup).set(.accepted, 10);
    r.cov.calls.getPtr(.computers_setup).set(.refused, 4_000);
    r.cov.laws.set(.accepted_call_does_what_it_answers, 10);
    r.cov.laws.set(.refused_call_changes_only_its_session, 4_000);
    r.cov.laws.set(.call_is_refused_for_a_reason_that_holds, 4_010);
    r.refused.set(.unknown_computer, 4_000);
    r.refused_again.set(.unknown_computer, 101);
    r.cov.events.set(.session_evicted, 1);
    inline for (.{ coverage.Family.cells, .events, .effects, .works, .failures, .accepted, .failed }) |family| {
        var i: usize = 0;
        while (coverage.bucketAt(&r.cov, family, i)) |bucket| : (i += 1) {
            if (bucket.tracked) bucket.hits.* = 1;
        }
    }
    try verifyFullReport(&r);

    // Planted faults: each gate in `verifyFullReport` and `verifyReportAccounting` must reject its
    // own missing case with its distinct error (never masked by an earlier check).
    {
        var bad = r;
        bad.found = .{ .law = .state_holds_its_invariants, .detail = "planted", .depth = 1, .node = 0, .move = 0 };
        try testing.expectError(error.ViolationFound, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.states -= 1;
        try testing.expectError(error.StatesMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.cov.laws.set(.state_holds_its_invariants, r.transitions - 1);
        try testing.expectError(error.InvariantCountTooLow, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.cov.laws.set(.sessions_evict_the_one_used_longest_ago, r.states - 1);
        try testing.expectError(error.SessionEvictionCountMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.cov.laws.set(.accepted_call_does_what_it_answers, 9);
        try testing.expectError(error.AcceptedLawCountMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.cov.laws.set(.refused_call_changes_only_its_session, 3_999);
        try testing.expectError(error.RefusedLawCountMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.cov.laws.set(.call_is_refused_for_a_reason_that_holds, 4_009);
        try testing.expectError(error.ReasonLawCountMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.refused.set(.unknown_computer, 3_999);
        try testing.expectError(error.RefusedTotalMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.refused_again.set(.unknown_computer, 0);
        try testing.expectError(error.RefusedNotRetried, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        // refused = 4000, stride = 32: 32 * (126 - 1) = 4000 -> fails `<=`.
        bad.refused_again.set(.unknown_computer, 126);
        try testing.expectError(error.RefusedStrideMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.sent_again = r.states;
        try testing.expectError(error.SentAgainTooLow, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.transitions = 800_000;
        bad.cov.laws.set(.state_holds_its_invariants, bad.transitions);
        try testing.expectError(error.TransitionsTooLow, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.met_again = 500_000;
        try testing.expectError(error.MetAgainOrLeftOutTooLow, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.left_out = 0;
        try testing.expectError(error.MetAgainOrLeftOutTooLow, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.complete_depth = 1;
        try testing.expectError(error.DepthMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.max_depth = 2;
        try testing.expectError(error.DepthMismatch, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.probes = 50_000;
        try testing.expectError(error.ProbesTooLow, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.races.set(.failed_setup_leaves_nothing, 0);
        try testing.expectError(error.RaceNotMet, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        // Pick a transition law not checked earlier by `verifyReportAccounting`.
        bad.cov.laws.set(laws.transition_laws[1].law, 0);
        try testing.expectError(error.TransitionLawNotMet, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.refused_again.set(.unknown_computer, 100);
        try testing.expectError(error.UnknownComputerRetriesTooLow, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        bad.cov.events.set(.session_evicted, 0);
        try testing.expectError(error.SessionEvictedNotMet, verifyFullReportInner(&bad, false));
    }
    {
        var bad = r;
        var cleared = false;
        var i: usize = 0;
        while (coverage.bucketAt(&bad.cov, .cells, i)) |bucket| : (i += 1) {
            if (bucket.tracked) {
                bucket.hits.* = 0;
                cleared = true;
                break;
            }
        }
        try testing.expect(cleared);
        try testing.expectError(error.CoverageBucketNotMet, verifyFullReportInner(&bad, false));
    }
}

test "planted in the core: the search finds a repeat that runs again, and one with other content that is not refused" {
    inline for (.{ core.Planted.repeat_runs_again, core.Planted.content_differs_ignored }) |fault| {
        const e = try Explorer(fault).init(testing.allocator, .{ .states_max = 200 });
        defer e.deinit();
        const report = try e.run();
        const found = report.found orelse return error.TestUnexpectedResult;
        try testing.expectEqual(laws.Law.repeated_call_does_nothing_twice, found.law);
        try testing.expectEqual(@as(usize, 1), found.depth);
    }
}

test "the search says how far it is complete, and a bound it never meets leaves it complete" {
    // A bound met among the states one move from a start: complete to no move at all.
    const small = try Explorer(.none).init(testing.allocator, .{ .states_max = 40 });
    defer small.deinit();
    const cut = try small.run();
    try testing.expect(cut.found == null and cut.left_out > 0);
    try testing.expectEqual(@as(usize, 40), cut.states);
    try testing.expectEqual(@as(usize, 0), cut.complete_depth);
    try testing.expectEqual(@as(usize, 1), cut.max_depth);
    // Fewer states than there are starts hold not even those.
    try testing.expectError(error.InvalidOptions, Explorer(.none).init(testing.allocator, .{ .states_max = std.enums.values(Root).len - 1 }));
}

test "the search pushes sessions out of a full table, uses one that was pushed out, and sends refused calls again" {
    // Few states are enough: the start whose table of sessions is full is one of them, and each
    // start refuses calls.
    const e = try Explorer(.none).init(testing.allocator, .{ .states_max = 60 });
    defer e.deinit();
    const report = try e.run();
    if (report.found != null) {
        try e.printFound();
        return error.TestUnexpectedResult;
    }
    // A register from the start with a full table pushed a session out, and the law of sessions
    // read it; a call of the session pushed out before was refused.
    try testing.expect(report.races.get(.register_pushed_a_session_out) > 0);
    try testing.expect(report.races.get(.evicted_session_refused) > 0);
    try testing.expect(report.cov.events.get(.session_evicted) > 0);
    try testing.expect(report.cov.stress.get(.session_evicted) > 0);
    try testing.expect(report.cov.refused.get(.session_evicted) > 0);
    try testing.expect(report.cov.laws.get(.sessions_evict_the_one_used_longest_ago) > 0);
    // Refused calls were sent again, and each time the law of repeats read the four sends.
    var refused_again: u64 = 0;
    for (std.enums.values(api.ErrorCode)) |code| refused_again += report.refused_again.get(code);
    try testing.expect(refused_again > 0);
    try testing.expect(report.refused_again.get(.unknown_computer) > 0);
    try testing.expect(report.cov.laws.get(.repeated_call_does_nothing_twice) >= 3 * report.sent_again);
}

test "planted: a core that runs a repeat again is found by a refused call sent again" {
    // From the start where nothing is set up, with no state to lead to, every call but a setup
    // and a new secret is refused: the search finds the fault with a refused call.
    const e = try Explorer(.repeat_runs_again).init(testing.allocator, .{ .states_max = std.enums.values(Root).len });
    defer e.deinit();
    const report = try e.run();
    const found = report.found orelse return error.TestUnexpectedResult;
    try testing.expectEqual(laws.Law.repeated_call_does_nothing_twice, found.law);
    try testing.expectEqual(@as(usize, 0), report.sent_again - sumOf(&report.refused_again));
}

test "two states that differ only by the numbers of their ids are one state" {
    const gpa = testing.allocator;
    var plain = try Bench.init(gpa);
    defer plain.deinit();
    _ = try setUp(&plain);

    // The same, after a setup that failed, a call that was refused and a tick: other ids, other
    // events, another clock.
    var other = try Bench.init(gpa);
    defer other.deinit();
    _ = try accepted(try other.call(.{ .computers_setup = .{ .name = text(api.ComputerName, "main"), .network_mode = .limited } }));
    try other.drive(.{ .failed = .failed });
    _ = try other.call(.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 9) } });
    try other.tick(5 * tick_ns);
    _ = try setUp(&other);
    try testing.expect(other.state.computers.items[0].id != plain.state.computers.items[0].id);
    try testing.expectEqual(Canon.hash(plain.state), Canon.hash(other.state));

    // Another state of the computer, another mode, one more secret or an older link: another.
    const base = Canon.hash(plain.state);
    plain.state.computers.items[0].network_mode = .open;
    try testing.expect(base != Canon.hash(plain.state));
    plain.state.computers.items[0].network_mode = .limited;
    // A computer that runs, and then one that runs and has a link pending.
    _ = try accepted(try plain.call(.{ .computers_start = .{ .computer = plain.state.computers.items[0].id } }));
    try plain.drive(.ok);
    const running = Canon.hash(plain.state);
    try testing.expect(base != running);
    try plain.observe(.{ .link_requested = .{ .computer = plain.state.computers.items[0].id, .helper_gen = plain.state.computers.items[0].helper_gen, .url = text(api.Url, url) } });
    const with_link = Canon.hash(plain.state);
    try testing.expect(running != with_link);
    try plain.tick(plain.state.awake_ns + tick_ns);
    try testing.expect(with_link != Canon.hash(plain.state));
    // A checkpoint that was made and that nothing names any more is still one a restore finds.
    _ = try accepted(try other.call(.{ .checkpoints_create = .{ .computer = other.state.computers.items[0].id, .label = null } }));
    try other.drive(.ok);
    const at_first = Canon.hash(other.state);
    other.state.computers.items[0].last_checkpoint = null;
    try testing.expect(at_first != Canon.hash(other.state));
    try testing.expect(Canon.hash(other.state) != base);
}

test "every start of the search is built, and every one is a state of its own" {
    var hashes: [std.enums.values(Root).len]u64 = undefined;
    for (std.enums.values(Root), 0..) |root, i| {
        var b = try Bench.init(testing.allocator);
        defer b.deinit();
        try build(root, &b);
        try b.state.check();
        hashes[i] = Canon.hash(b.state);
        for (hashes[0..i]) |earlier| try testing.expect(earlier != hashes[i]);
    }
}
