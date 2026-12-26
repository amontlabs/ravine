//! The calls a person asked for on one engine, from the moment each is asked to its end, by the protocol
//! checked in "One action under way per key" (`mac-app`). One at most is under way on a key. The state
//! shown never changes for one. An accepted call ends done only once the state shown holds what it did, or
//! as its operation ended; an end is written once.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const validate = @import("validate.zig");

const api = engine.api;
const json = io.json;
const raw = engine.core.ids.raw;
const Projection = engine.core.projection.Projection;

/// What a call acts on.
pub const Key = struct {
    what: What,
    computer: u64 = 0,
    /// A secret, a link, a port, a line of an ask, or the first and the last port of a range.
    id: u64 = 0,
    /// A name of the call's own text.
    name: []const u8 = "",

    pub const What = enum { computer, new_computer, network_mode, host, new_secret, attachment, secret, link, new_port, port, port_grant, ask_unlisted, ask_line, extension_on, extension, service, rule };

    pub fn of(call: *const api.MutationCall) Key {
        return switch (call.*) {
            .computers => |*c| switch (c.*) {
                .setup => |*x| .{ .what = .new_computer, .name = x.name.slice() },
                .import => |*x| .{ .what = .computer, .computer = raw(x.computer) },
                .start, .stop, .pause, .@"resume", .drop => |x| .{ .what = .computer, .computer = raw(x.computer) },
            },
            .checkpoints => |*c| switch (c.*) {
                .fork => |*x| .{ .what = .new_computer, .name = x.name.slice() },
                .create => |*x| .{ .what = .computer, .computer = raw(x.computer) },
                .restore => |x| .{ .what = .computer, .computer = raw(x.computer) },
            },
            .network => |*c| switch (c.*) {
                .set_mode => |x| .{ .what = .network_mode, .computer = raw(x.computer) },
                .allow_host, .revoke_host, .read_host, .unread_host => |*x| .{ .what = .host, .computer = raw(x.computer), .name = x.host.slice() },
                .add_rule => |*x| .{ .what = .rule, .computer = raw(x.computer), .name = x.rule.id.slice() },
                .remove_rule => |*x| .{ .what = .rule, .computer = raw(x.computer), .name = x.id.slice() },
                .ask_unlisted => |x| .{ .what = .ask_unlisted, .computer = raw(x.computer) },
                .answer_ask => |*x| .{ .what = .ask_line, .computer = raw(x.computer), .id = x.line },
                .dismiss_ask => |*x| .{ .what = .ask_line, .computer = raw(x.computer), .id = x.line },
                .grant_service => |*x| .{ .what = .service, .computer = raw(x.computer), .id = x.port },
                .revoke_service => |x| .{ .what = .service, .computer = raw(x.computer), .id = x.port },
            },
            .secrets => |*c| switch (c.*) {
                .add => |*x| .{ .what = .new_secret, .name = x.name.slice() },
                .attach => |*x| .{ .what = .attachment, .computer = raw(x.computer), .id = raw(x.secret) },
                .detach => |x| .{ .what = .attachment, .computer = raw(x.computer), .id = raw(x.secret) },
                .delete => |x| .{ .what = .secret, .id = raw(x.secret) },
            },
            .links => |c| switch (c) {
                .approve, .deny => |x| .{ .what = .link, .id = raw(x.link) },
            },
            .ports => |c| switch (c) {
                .open => |x| .{ .what = .new_port, .computer = raw(x.computer), .id = x.guest_port },
                .close => |x| .{ .what = .port, .id = raw(x.port) },
                .grant, .revoke => |x| .{ .what = .port_grant, .computer = raw(x.computer), .id = @as(u64, x.first) << 16 | x.last },
            },
            .extensions => |*c| switch (c.*) {
                .install, .enable => |*x| .{ .what = .extension_on, .computer = raw(x.computer), .name = x.id.slice() },
                .disable => |*x| .{ .what = .extension_on, .computer = raw(x.computer), .name = x.id.slice() },
                .remove => |*x| .{ .what = .extension, .name = x.id.slice() },
            },
        };
    }

    pub fn eql(a: *const Key, b: *const Key) bool {
        return a.what == b.what and a.computer == b.computer and a.id == b.id and std.mem.eql(u8, a.name, b.name);
    }

    /// A number that is another once what the key names is another in the state shown: what the last end
    /// on it said may then hold no more.
    fn standing(key: *const Key, p: *const Projection) u64 {
        const row = for (p.computers.constSlice()) |*c| {
            if (raw(c.id) == key.computer) break c;
        } else null;
        return switch (key.what) {
            .computer => if (row) |c| @backingInt(c.state) else 0,
            .network_mode => if (row) |c| @backingInt(c.network_mode) else 0,
            .ask_unlisted => if (row) |c| 1 + @as(u64, @intFromBool(c.ask_unlisted)) else 0,
            .host => if (row) |c| @as(u64, @intFromBool(holdsText(c.hosts.constSlice(), key.name))) << 1 | @intFromBool(holdsText(c.read_hosts.constSlice(), key.name)) else 0,
            .service => if (row) |c| for (c.services.constSlice()) |*s| {
                if (s.port == key.id) break 1 +| s.grant;
            } else 0 else 0,
            .new_computer => for (p.computers.constSlice()) |*c| {
                if (std.mem.eql(u8, c.name.slice(), key.name)) break raw(c.id);
            } else 0,
            .new_secret => for (p.secrets.constSlice()) |*s| {
                if (std.mem.eql(u8, s.name.slice(), key.name)) break raw(s.id);
            } else 0,
            .secret => for (p.secrets.constSlice()) |*s| {
                if (raw(s.id) == key.id) break 1;
            } else 0,
            .attachment => for (p.attachments.constSlice()) |*a| {
                if (raw(a.secret) == key.id and raw(a.computer) == key.computer) break 1;
            } else 0,
            .link => for (p.links.constSlice()) |*l| {
                if (raw(l.id) == key.id) break 1;
            } else 0,
            .port => for (p.ports.constSlice()) |*x| {
                if (raw(x.id) == key.id) break @backingInt(x.state);
            } else 0,
            .new_port => for (p.ports.constSlice()) |*x| {
                if (raw(x.computer) == key.computer and x.guest_port == key.id) break 1;
            } else 0,
            .port_grant => for (p.port_grants.constSlice()) |x| {
                if (raw(x.computer) == key.computer and (@as(u64, x.first) << 16 | x.last) == key.id) break 1;
            } else 0,
            .ask_line => for (p.ask_lines.constSlice()) |*l| {
                if (raw(l.computer) == key.computer and l.line == key.id) break 1 +| l.revision;
            } else 0,
            .extension_on => for (p.extensions.constSlice()) |*e| {
                if (raw(e.computer) == key.computer and std.mem.eql(u8, e.id.slice(), key.name)) break 1 + @as(u64, @intFromBool(e.enabled)) | std.mem.readInt(u64, e.digest[0..8], .little) << 2;
            } else 0,
            .extension => for (p.extensions.constSlice()) |*e| {
                if (std.mem.eql(u8, e.id.slice(), key.name)) break 1;
            } else 0,
            .rule => for (p.rules.constSlice()) |*r| {
                if (raw(r.computer) == key.computer and std.mem.eql(u8, r.rule.id.slice(), key.name)) break @backingInt(r.rule.action);
            } else 0,
        };
    }
};

fn holdsText(items: []const api.Host, text: []const u8) bool {
    for (items) |*item| if (std.mem.eql(u8, item.slice(), text)) return true;
    return false;
}

/// The host that `rule` lets through whole, when it does.
fn hostLetThrough(rule: *const api.Rule) ?api.Host {
    const no_tool = switch (rule.tool) {
        .none => true,
        .any, .equals, .versioned_prefix => false,
    };
    const is_allow = switch (rule.action) {
        .allow => true,
        .hold, .deny => false,
    };
    const is_whole = rule.host.len > 0 and rule.method.len == 0 and rule.path.len == 0 and no_tool and rule.service == 0;
    return if (is_whole and is_allow) rule.host else null;
}

/// Whether `call` names something by its number. Numbers are of one history: in another, the same one is
/// of another thing.
pub fn namesByNumber(call: *const api.MutationCall) bool {
    return switch (Key.of(call).what) {
        .new_computer => switch (api.tagOf(api.MutationCall, call)) {
            .checkpoints => true,
            .computers, .network, .secrets, .links, .ports, .extensions => false,
        },
        .new_secret, .extension => false,
        .computer, .network_mode, .host, .attachment, .secret, .link, .new_port, .port, .port_grant, .ask_unlisted, .ask_line, .extension_on, .service, .rule => true,
    };
}

pub const Phase = union(enum) {
    /// It waits for its turn, or for the engine's answer.
    sending,
    /// The engine took it, and started `op` when it says one. The engine was at event `reaching` right
    /// after; null until a state that surely holds what the call did says so.
    accepted: struct { op: ?u64, reaching: ?u64 },
    /// It may or may not have been carried out: the state of a later connection holds what happened.
    unknown_outcome,
};

pub const End = union(enum) {
    /// Carried out, and the state shown holds it.
    done,
    /// Refused before anything was changed, by a code of the engine or of `Code`.
    refused: i32,
    /// Its operation failed.
    failed: api.ErrorCode,
    /// It may or may not have been carried out. What is shown is the engine's.
    unknown,
};

pub const Action = struct {
    id: u64,
    key: Key,
    /// A secret's value is never in it.
    call: api.MutationCall,
    /// The value of a secret it adds, until it is sent.
    secret: []u8 = &.{},
    /// The connection it went on, and the engine's event of the state it was asked in.
    conn: u64 = 0,
    asked_at: u64 = 0,
    phase: Phase = .sending,
    accepted: api.Accepted = .unchanged,
    end: ?End = null,
    /// How what the key names stood at its end, and whether that is another now.
    standing: u64 = 0,
    is_past: bool = false,
    /// What the rows no longer say once the call is taken: the port of a computer that a closed one led to,
    /// and the host a removed rule let through whole.
    guest_port: ?u16 = null,
    host: ?api.Host = null,
    sequence: ?u64 = null,

    pub fn create(gpa: std.mem.Allocator, call: *const api.MutationCall, secret: []const u8) error{OutOfMemory}!*Action {
        const a = try gpa.create(Action);
        errdefer gpa.destroy(a);
        a.* = .{ .id = 0, .key = undefined, .call = call.*, .secret = try gpa.dupe(u8, secret) };
        a.key = .of(&a.call);
        return a;
    }

    pub fn destroy(a: *Action, gpa: std.mem.Allocator) void {
        a.wipe(gpa);
        gpa.destroy(a);
    }

    pub fn wipe(a: *Action, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, a.secret);
        gpa.free(a.secret);
        a.secret = &.{};
    }

    /// How the state `p`, shown on connection `conn`, ends it, if it does.
    fn settled(a: *Action, conn: u64, p: *const Projection) ?End {
        // A connection made after the one its call went on begins with a state that holds what the call did:
        // the call was answered, or given up, before the one was closed and the other made.
        const is_later = conn > a.conn;
        switch (a.phase) {
            .sending => return null,
            .unknown_outcome => return if (is_later) .unknown else null,
            .accepted => |*x| {
                const reaching = x.reaching orelse if (is_later) raw(p.seq) else return null;
                x.reaching = reaching;
                if (raw(p.seq) < reaching) return null;
                const op = x.op orelse return .done;
                for (p.operations.constSlice()) |*row| if (raw(row.id) == op) return null;
                // It ended, in events that were not handed over one by one.
                return .unknown;
            },
        }
    }

    pub fn jsonStringify(a: *const Action, jw: *json.Stringify) json.Error!void {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(a.id);
        try jw.objectField("key");
        try jw.write(a.key);
        try jw.objectField("call");
        try json.write(jw, api.MutationCall, &a.call);
        try jw.objectField("phase");
        try jw.write(@tagName(a.phase));
        switch (a.phase) {
            .accepted => |acc| {
                try jw.objectField("op");
                try jw.write(acc.op);
                try jw.objectField("accepted");
                try json.write(jw, api.Accepted, &a.accepted);
            },
            .sending, .unknown_outcome => {},
        }
        if (a.guest_port) |port| {
            try jw.objectField("guest_port");
            try jw.write(port);
        }
        if (a.host) |*host| {
            try jw.objectField("host");
            try json.write(jw, api.Host, host);
        }
        if (a.end) |end| {
            try jw.objectField("end");
            try jw.write(@tagName(end));
            const code: i32 = switch (end) {
                .refused => |code| code,
                .failed => |code| @backingInt(code),
                .done, .unknown => 0,
            };
            try jw.objectField("code");
            try jw.write(code);
            try jw.objectField("is_past");
            try jw.write(a.is_past);
        }
        try jw.endObject();
    }
};

/// Calls sent one at a time, each once the one before it ended done.
pub const Sequence = struct {
    id: u64,
    /// That of the state the steps were planned on: each is sent in no other.
    history: api.HistoryId,
    steps: usize,
    /// The step under way, or the one it stopped at.
    at: usize = 0,
    /// The action of that step, once it was started; those not yet started are in `rest`, the last first.
    action: u64 = 0,
    rest: std.ArrayList(*Action) = .empty,
    state: enum { running, done, stopped } = .running,
    /// Why the step it stopped at was not started; 0 for one that was and did not end done.
    code: i32 = 0,

    fn deinit(s: *Sequence, gpa: std.mem.Allocator) void {
        for (s.rest.items) |a| a.destroy(gpa);
        s.rest.deinit(gpa);
    }

    pub fn stop(s: *Sequence, gpa: std.mem.Allocator, code: i32) void {
        s.state = .stopped;
        s.code = code;
        s.deinit(gpa);
        s.rest = .empty;
    }
};

pub const Actions = struct {
    /// Oldest first.
    under_way: std.ArrayList(*Action) = .empty,
    ended: std.ArrayList(*Action) = .empty,
    sequences: std.ArrayList(Sequence) = .empty,

    /// How many ends, and sequences that ended, are kept.
    pub const ends_max = 256;
    const sequences_max = 64;

    pub fn deinit(all: *Actions, gpa: std.mem.Allocator) void {
        for (all.under_way.items) |a| a.destroy(gpa);
        for (all.ended.items) |a| a.destroy(gpa);
        for (all.sequences.items) |*s| s.deinit(gpa);
        all.under_way.deinit(gpa);
        all.ended.deinit(gpa);
        all.sequences.deinit(gpa);
    }

    pub fn on(all: *const Actions, key: *const Key) ?*Action {
        for (all.under_way.items) |a| if (a.key.eql(key)) return a;
        return null;
    }

    /// Makes room for one more under way, for its end, and for a sequence: none of them fails after.
    pub fn reserve(all: *Actions, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        try all.under_way.ensureUnusedCapacity(gpa, 1);
        try all.ended.ensureTotalCapacity(gpa, ends_max + 1);
        try all.sequences.ensureUnusedCapacity(gpa, 1);
    }

    /// Puts `a` under way, in room reserved. Nothing is on its key.
    pub fn start(all: *Actions, a: *Action, shown: *const Projection) void {
        std.debug.assert(all.on(&a.key) == null);
        a.asked_at = raw(shown.seq);
        for (all.ended.items) |old| if (old.key.eql(&a.key)) {
            old.is_past = true;
        };
        switch (api.tagOf(api.MutationCall, &a.call)) {
            .ports => {
                const PortsCall = @FieldType(api.MutationCall, "ports");
                const c = api.constCaseOf(api.MutationCall, "ports", &a.call);
                switch (api.tagOf(PortsCall, c)) {
                    .close => {
                        const close = api.constCaseOf(PortsCall, "close", c);
                        for (shown.ports.constSlice()) |*row| if (row.id == close.port) {
                            a.guest_port = row.guest_port;
                        };
                    },
                    .open, .grant, .revoke => {},
                }
            },
            .network => {
                const c = api.constCaseOf(api.MutationCall, "network", &a.call);
                switch (api.tagOf(@FieldType(api.MutationCall, "network"), c)) {
                    .remove_rule => for (shown.rules.constSlice()) |*row| {
                        if (raw(row.computer) == a.key.computer and std.mem.eql(u8, row.rule.id.slice(), a.key.name)) a.host = hostLetThrough(&row.rule);
                    },
                    .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .add_rule, .ask_unlisted, .answer_ask, .dismiss_ask, .grant_service, .revoke_service => {},
                }
            },
            .computers, .secrets, .checkpoints, .links, .extensions => {},
        }
        all.under_way.appendAssumeCapacity(a);
    }

    /// Keeps `s`, in room reserved, and lets go of the oldest that ended.
    pub fn keep(all: *Actions, gpa: std.mem.Allocator, s: Sequence) void {
        all.sequences.appendAssumeCapacity(s);
        if (all.sequences.items.len <= sequences_max) return;
        for (all.sequences.items, 0..) |*old, i| switch (old.state) {
            .running => {},
            .done, .stopped => {
                old.deinit(gpa);
                _ = all.sequences.orderedRemove(i);
                return;
            },
        };
    }

    /// Ends `a`, which is under way. The step of a sequence to send next, when it was one that ended done.
    pub fn finish(all: *Actions, gpa: std.mem.Allocator, a: *Action, end: End, shown: ?*const Projection) ?*Sequence {
        std.debug.assert(a.end == null);
        _ = all.under_way.orderedRemove(std.mem.indexOfScalar(*Action, all.under_way.items, a).?);
        a.wipe(gpa);
        a.end = end;
        a.standing = if (shown) |p| a.key.standing(p) else 0;
        if (all.ended.items.len == ends_max) all.ended.orderedRemove(0).destroy(gpa);
        all.ended.appendAssumeCapacity(a);
        const of = a.sequence orelse return null;
        const s = for (all.sequences.items) |*s| {
            if (s.id == of) break s;
        } else return null;
        switch (end) {
            .done => {},
            .refused, .failed, .unknown => {
                s.stop(gpa, 0);
                return null;
            },
        }
        if (s.rest.items.len > 0) return s;
        s.state = .done;
        return null;
    }

    /// The first action that the state `p`, shown on connection `conn`, ends, and how.
    pub fn next(all: *const Actions, conn: u64, p: *const Projection) ?struct { *Action, End } {
        for (all.under_way.items) |a| if (a.settled(conn, p)) |end| return .{ a, end };
        return null;
    }

    /// The action that waits for the operation `op`.
    pub fn waitingFor(all: *const Actions, op: u64) ?*Action {
        for (all.under_way.items) |a| switch (a.phase) {
            .accepted => |x| if (x.op == op) return a,
            .sending, .unknown_outcome => {},
        };
        return null;
    }

    /// The state shown is `p` now: what the last end on a key said of another is past. Every end is, in a
    /// new history, whose numbers are of other things.
    pub fn age(all: *Actions, p: *const Projection, is_new_history: bool) void {
        for (all.ended.items) |a| if (is_new_history or a.key.standing(p) != a.standing) {
            a.is_past = true;
        };
    }
};

/// Why the engine would refuse `attach` in the state `p` (`core.attachSecret`); null when it takes it.
pub fn attachRefusal(p: *const Projection, attach: *const api.Attach) ?api.ErrorCode {
    for (p.secrets.constSlice()) |*s| {
        if (s.id == attach.secret) break;
    } else return .unknown_secret;
    const row = for (p.computers.constSlice()) |*c| {
        if (c.id == attach.computer) break c;
    } else return .unknown_computer;
    switch (row.state) {
        .setting_up, .dropping => return .operation_under_way,
        .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .restoring, .not_observed => {},
    }
    var attaching: usize = 0;
    // The row of an operation names no secret: one that may be of this one is waited for.
    for (p.operations.constSlice()) |*op| switch (op.kind) {
        .attach_secret => {
            if (op.computer == row.id) return .operation_under_way;
            attaching += 1;
        },
        .detach_secret => if (op.computer == row.id) return .operation_under_way,
        .delete_secret => return .operation_under_way,
        else => {},
    };
    if (validate.textRefusal(.env_var, attach.env_var.slice()) != null) return .invalid_input;
    var held: usize = 0;
    for (p.attachments.constSlice()) |*a| if (a.computer == row.id) {
        if (a.secret == attach.secret or a.env_var.eql(&attach.env_var)) return .invalid_input;
        held += 1;
    };
    return if (validate.attachRefusal(held, p.attachments.len + attaching, p.operations.len) == null) null else .table_full;
}

/// The calls that attach a secret: each of its hosts the computer may not reach allowed first, then each it
/// does not read read, when asked, then the attach.
pub fn attachSteps(arena: std.mem.Allocator, p: *const Projection, attach: *const api.Attach, allows: bool, reads: bool) error{OutOfMemory}![]const api.MutationCall {
    var out: std.ArrayList(api.MutationCall) = .empty;
    for (p.computers.constSlice()) |*c| if (c.id == attach.computer) for (p.secrets.constSlice()) |*s| if (s.id == attach.secret) {
        const is_limited = switch (c.network_mode) {
            .limited => true,
            .closed, .open => false,
        };
        if (allows and is_limited) for (s.hosts.constSlice()) |*host| {
            const is_reached = for (p.rules.constSlice()) |*row| {
                if (row.computer == c.id) if (hostLetThrough(&row.rule)) |of| if (of.eql(host)) break true;
            } else holdsText(c.hosts.constSlice(), host.slice());
            if (!is_reached) try out.append(arena, .{ .network = .{ .allow_host = .{ .computer = c.id, .host = host.* } } });
        };
        if (reads) for (s.hosts.constSlice()) |*host| if (!holdsText(c.read_hosts.constSlice(), host.slice())) {
            try out.append(arena, .{ .network = .{ .read_host = .{ .computer = c.id, .host = host.* } } });
        };
    };
    try out.append(arena, .{ .secrets = .{ .attach = attach.* } });
    return out.items;
}

/// The calls that previewing `guest_port` of `computer` takes: a forward of the port, then the computer's
/// preview proxy, each unless there is one.
pub fn previewSteps(arena: std.mem.Allocator, p: *const Projection, computer: api.ComputerId, guest_port: u16) error{OutOfMemory}![]const api.MutationCall {
    var out: std.ArrayList(api.MutationCall) = .empty;
    for ([_]api.PortKind{ .forward, .preview }) |kind| {
        const is_preview = switch (kind) {
            .preview => true,
            .forward, .oneshot_callback => false,
        };
        const port = if (is_preview) 0 else guest_port;
        for (p.ports.constSlice()) |*row| {
            if (row.computer == computer and row.kind == kind and (is_preview or row.guest_port == port)) break;
        } else try out.append(arena, .{ .ports = .{ .open = .{ .computer = computer, .guest_port = port, .kind = kind } } });
    }
    return out.items;
}
