//! What holds of every state between two inputs, and of every state a client shows
//! (`engine-states-and-failures`). `checkState` and `checkProjection` fail, by name, on a state
//! of which it does not hold. A saved state that fails is refused as damaged, and the simulator
//! holds every state it reaches to it.
//!
//! The first part is read from the types. Every field of the state is classed below, and every
//! id written in a row has a rule that says what it has to be: the row's own id, the id of a row
//! the state holds now, or an id that was handed out. A field or an id added to the state does
//! not compile until it is classed here. The second part is what the types cannot say: the names
//! and ports that are unique, the operation that holds each computer, the room kept for what an
//! operation under way will add.
//!
//! Each failure has a violation planted for it (`Planted`), and the test at the end shows the
//! check catches every one (`check-must-catch-a-fault`).

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const state_mod = @import("state.zig");
const events = @import("events.zig");
const effects = @import("effects.zig");
const moves = @import("moves.zig");
const meta = @import("meta.zig");
const checked = @import("checked.zig");
const projection_mod = @import("projection.zig");

const State = state_mod.State;
const Projection = projection_mod.Projection;
const Operation = state_mod.Operation;
const Touch = state_mod.Touch;

pub const InvariantError = error{
    /// An id is 0, which names nothing.
    IdZero,
    /// The rows of a table are not in the order their ids were handed out, so two may share one.
    IdsOutOfOrder,
    /// An id was never handed out: its counter has not reached it.
    IdNotIssued,
    /// A list of ids names one twice.
    IdListedTwice,
    /// A row names a row the state does not hold.
    RowMissing,
    /// Two computers, or two secrets, have one name.
    NameNotUnique,
    /// A list of hosts names one twice.
    HostNotUnique,
    /// A secret is attached twice to one computer, or two are attached under one name.
    AttachmentNotUnique,
    /// Two ports hold one port of your Mac.
    HostPortNotUnique,
    /// A port holds a port of your Mac that is neither one the engine gives nor its callback's.
    HostPortOutOfRange,
    /// Two ports of one computer forward one of its ports.
    GuestPortNotUnique,
    /// A computer and the operation that holds it do not name each other, or the computer is
    /// not in the state that operation puts it in.
    ComputerHeldWrongly,
    /// An operation is under way on a computer that is being made or dropped.
    OperationRacesSetupOrDrop,
    /// Two operations under way work on the same host, attachment, secret or port.
    OperationsRace,
    /// What an operation under way will do can no longer be done, or has no room.
    OperationCannotFinish,
    /// A port is not in the state the operation on it puts it in.
    PortStateMismatch,
    /// The ring's events are not numbered one after the other up to its last, or its last
    /// event does not end an input.
    RingDamaged,
    /// A row was written at a time, or by an input, after the state's own.
    FromTheFuture,
    /// A counter, the clock or the number of the last input or event is lower than it was.
    WentBackwards,
    /// A computer names a source computer without the checkpoint it was forked from, or the
    /// other way round, or names a source that is not older than itself: a computer set up from
    /// nothing names neither, and a fork names both, and a computer that was there before it.
    ParentCheckpointWrong,
    /// A computer says why it is paused, and is in no state that keeps it.
    PauseCauseWrong,
    /// An operation under way restores or forks a checkpoint that failed, or that another
    /// operation is still making.
    CheckpointUnusable,
    /// A computer's helper confirmed a policy you never asked for, or an operation carries a
    /// policy number or helper generation its computer has not reached.
    EpochAhead,
    /// A computer that does not run holds a pending link or an open port, or a closed one holds
    /// a pending link, or a computer holds more of them than its share.
    RunOutlived,
    /// The digests of the secrets' values are not one per secret, in the secrets' order.
    DigestMismatch,
    /// The marks of the computers are not one per computer, in the computers' order.
    MarkMismatch,
    /// A computer an attachment, or one under way, gives a secret's value is not among the
    /// secret's holders, or one is listed twice.
    HolderMissing,
    /// A computer's rules name one id twice, or hold more than its share.
    RuleNotUnique,
    /// Two lines of one computer's ask hold one request, a line's number was never handed out
    /// or is listed twice, or a line is newer than its computer's ask.
    AskLineWrong,
    /// A computer holds two rows of one extension, a rule of an extension that is not enabled
    /// on it, or more rules of one extension than one change adds.
    ExtensionRowWrong,
    /// An import under way is of a computer the state does not hold, that does not run, or
    /// whose row does not name the import as what holds it (`ImportHoldsComputer`).
    ImportNotHeld,
    /// A computer's services name one port twice, a port below 1024, or a grant whose id is 0
    /// or past the computer's newest policy: a grant the computer was never given, as a fork
    /// that took its source's would hold (`ForkNeverInheritsGrant`).
    ServiceGrantWrong,
    /// A computer's listeners are not each once, lowest first and together, or are more than
    /// its share.
    ListenerWrong,
    /// A computer's pre-grants are empty ranges, overlap, or are more than its share.
    GrantWrong,
    /// A port's kind and who granted it disagree, or an open pre-granted port is one no
    /// pre-grant covers (`OpenIsWanted`).
    PortNotGranted,
    /// A computer that listens has a listener a pre-grant covers, not passed over, with no port,
    /// though the tables have room and no opening is due (`PreGrantHasRow`).
    ListenerNotOpened,
};

// ---------------------------------------------------------------------------------------------
// What every field and every id is
// ---------------------------------------------------------------------------------------------

/// What a field of the state, or of what a client shows, is.
const FieldKind = enum {
    /// One value that names no row.
    scalar,
    /// The next id of each kind.
    counters,
    /// A table of rows, or a list of ids.
    table,
    /// The ring of recent events.
    ring,
};

fn Fields(comptime Root: type) type {
    return std.enums.EnumFieldStruct(std.meta.FieldEnum(Root), FieldKind, null);
}

const state_fields: Fields(State) = .{
    .history = .scalar,
    .last_input = .scalar,
    .awake_ns = .scalar,
    .next = .counters,
    .next_ask_line = .scalar,
    .sessions = .table,
    .computers = .table,
    .secrets = .table,
    .attachments = .table,
    .links = .table,
    .ports = .table,
    .operations = .table,
    .failed_checkpoints = .table,
    .secret_digests = .table,
    .computer_marks = .table,
    .holders = .table,
    .rules = .table,
    .ask_lines = .table,
    .ask_times = .table,
    .ask_gather_ns = .scalar,
    .extensions = .table,
    .extension_staging = .table,
    .listeners = .table,
    .port_grants = .table,
    .realise_due = .scalar,
    .host_port_from = .scalar,
    .ring = .ring,
};

const projection_fields: Fields(Projection) = .{
    .history = .scalar,
    .seq = .scalar,
    .computers = .table,
    .secrets = .table,
    .attachments = .table,
    .links = .table,
    .ports = .table,
    .operations = .table,
    .rules = .table,
    .ask_lines = .table,
    .extensions = .table,
    .listeners = .table,
    .port_grants = .table,
};

/// What an id written in a row has to be.
const IdRule = enum {
    /// The row's own id: not 0, handed out, and after the id of the row before it.
    key,
    /// The id of a row the state holds now.
    live,
    /// An id that was handed out. The row it named may be gone.
    issued,
    /// What was said in the past: its ids may name rows since removed, and none is checked.
    past,
};

const Rule = struct { path: []const u8, rule: IdRule };

const state_rules = [_]Rule{
    .{ .path = "sessions.id", .rule = .key },
    .{ .path = "sessions.last", .rule = .past },
    .{ .path = "computers.id", .rule = .key },
    .{ .path = "computers.last_checkpoint", .rule = .issued },
    // A fork's source may be dropped while the fork stays.
    .{ .path = "computers.parent_computer", .rule = .issued },
    .{ .path = "computers.parent_checkpoint", .rule = .issued },
    .{ .path = "computers.op", .rule = .live },
    .{ .path = "secrets.id", .rule = .key },
    .{ .path = "attachments.secret", .rule = .live },
    .{ .path = "attachments.computer", .rule = .live },
    .{ .path = "links.id", .rule = .key },
    .{ .path = "links.computer", .rule = .live },
    .{ .path = "ports.id", .rule = .key },
    .{ .path = "ports.computer", .rule = .live },
    .{ .path = "operations.id", .rule = .key },
    // An operation that goes on to its next step takes a new effect: effects are issued and
    // never shared, but not in the order of their operations.
    .{ .path = "operations.effect", .rule = .issued },
    .{ .path = "operations.work.setup.computer", .rule = .live },
    .{ .path = "operations.work.import_files.computer", .rule = .live },
    .{ .path = "operations.work.fork.source", .rule = .live },
    .{ .path = "operations.work.fork.checkpoint", .rule = .issued },
    .{ .path = "operations.work.fork.fork", .rule = .live },
    .{ .path = "operations.work.control.computer", .rule = .live },
    .{ .path = "operations.work.control.save.checkpoint", .rule = .issued },
    .{ .path = "operations.work.restore.computer", .rule = .live },
    .{ .path = "operations.work.restore.checkpoint", .rule = .issued },
    .{ .path = "operations.work.restore.save.checkpoint", .rule = .issued },
    .{ .path = "operations.work.set_mode.change.computer", .rule = .live },
    .{ .path = "operations.work.allow_host.change.computer", .rule = .live },
    .{ .path = "operations.work.revoke_host.change.computer", .rule = .live },
    .{ .path = "operations.work.read_host.change.computer", .rule = .live },
    .{ .path = "operations.work.unread_host.change.computer", .rule = .live },
    .{ .path = "operations.work.attach_secret.change.secret", .rule = .live },
    .{ .path = "operations.work.attach_secret.change.computer", .rule = .live },
    // A narrowing is in force from the call on: the secret may be deleted since.
    .{ .path = "operations.work.detach_secret.change.secret", .rule = .issued },
    .{ .path = "operations.work.detach_secret.change.computer", .rule = .live },
    .{ .path = "operations.work.delete_secret.secret", .rule = .live },
    // A computer that held the secret may be dropped while it is being wiped.
    .{ .path = "operations.work.delete_secret.holders", .rule = .issued },
    .{ .path = "operations.work.create_checkpoint.computer", .rule = .live },
    .{ .path = "operations.work.create_checkpoint.checkpoint", .rule = .issued },
    // An approved link has left the table of pending links.
    .{ .path = "operations.work.open_link.link", .rule = .issued },
    .{ .path = "operations.work.open_link.computer", .rule = .live },
    .{ .path = "operations.work.bind_callback.link.link", .rule = .issued },
    .{ .path = "operations.work.bind_callback.link.computer", .rule = .live },
    .{ .path = "operations.work.bind_callback.port.port", .rule = .live },
    .{ .path = "operations.work.bind_callback.port.computer", .rule = .live },
    .{ .path = "operations.work.open_port.port.port", .rule = .live },
    .{ .path = "operations.work.open_port.port.computer", .rule = .live },
    .{ .path = "operations.work.close_port.port", .rule = .live },
    .{ .path = "operations.work.close_port.computer", .rule = .live },
    // The link a close makes room for may be denied, or its time pass, before the close is answered.
    .{ .path = "operations.work.close_port.then", .rule = .issued },
    .{ .path = "operations.work.change_rules.change.computer", .rule = .live },
    .{ .path = "operations.work.answer_ask.computer", .rule = .live },
    .{ .path = "operations.work.apply_extension.change.computer", .rule = .live },
    .{ .path = "operations.work.grant_service.change.computer", .rule = .live },
    .{ .path = "operations.work.revoke_service.change.computer", .rule = .live },
    .{ .path = "failed_checkpoints", .rule = .issued },
    .{ .path = "secret_digests.id", .rule = .key },
    .{ .path = "computer_marks.id", .rule = .key },
    .{ .path = "holders.secret", .rule = .live },
    .{ .path = "holders.computer", .rule = .live },
    .{ .path = "rules.computer", .rule = .live },
    .{ .path = "ask_lines.computer", .rule = .live },
    .{ .path = "ask_times.computer", .rule = .live },
    .{ .path = "extensions.computer", .rule = .live },
    // Parts staged for a computer since dropped are dropped with the next part 0, or refused
    // with the change they were staged for.
    .{ .path = "extension_staging.computer", .rule = .issued },
    .{ .path = "listeners.computer", .rule = .live },
    .{ .path = "port_grants.computer", .rule = .live },
};

const projection_rules = [_]Rule{
    .{ .path = "computers.id", .rule = .key },
    .{ .path = "computers.last_checkpoint", .rule = .issued },
    // A fork's source may be dropped while the fork stays.
    .{ .path = "computers.parent_computer", .rule = .issued },
    .{ .path = "computers.parent_checkpoint", .rule = .issued },
    .{ .path = "computers.op", .rule = .live },
    .{ .path = "secrets.id", .rule = .key },
    .{ .path = "attachments.secret", .rule = .live },
    .{ .path = "attachments.computer", .rule = .live },
    .{ .path = "links.id", .rule = .key },
    .{ .path = "links.computer", .rule = .live },
    .{ .path = "ports.id", .rule = .key },
    .{ .path = "ports.computer", .rule = .live },
    .{ .path = "operations.id", .rule = .key },
    .{ .path = "operations.computer", .rule = .live },
    .{ .path = "rules.computer", .rule = .live },
    .{ .path = "ask_lines.computer", .rule = .live },
    .{ .path = "extensions.computer", .rule = .live },
    .{ .path = "listeners.computer", .rule = .live },
    .{ .path = "port_grants.computer", .rule = .live },
};

/// Where the rows an id names are kept, and the counter that hands it out.
const IdHome = struct { Id: type, table: ?[]const u8, counter: ?[]const u8 };

const id_homes = [_]IdHome{
    .{ .Id = ids.SessionId, .table = "sessions", .counter = "session" },
    .{ .Id = ids.ComputerId, .table = "computers", .counter = "computer" },
    .{ .Id = ids.SecretId, .table = "secrets", .counter = "secret" },
    .{ .Id = ids.LinkId, .table = "links", .counter = "link" },
    .{ .Id = ids.PortId, .table = "ports", .counter = "port" },
    .{ .Id = ids.OperationId, .table = "operations", .counter = "operation" },
    // An effect is part of its operation's row, and checkpoints are kept on disk.
    .{ .Id = ids.EffectId, .table = null, .counter = "effect" },
    .{ .Id = ids.CheckpointId, .table = null, .counter = "checkpoint" },
    // A receipt is read from the record: no state holds one.
    .{ .Id = ids.ReceiptId, .table = null, .counter = null },
};

/// The ids that name no row: a history, and the number of an event.
const ids_of_no_row = [_]type{ ids.HistoryId, ids.EventSeq };

fn homeOf(comptime T: type) ?IdHome {
    for (id_homes) |home| {
        if (home.Id == T) return home;
    }
    return null;
}

fn ruleIndex(comptime rules: []const Rule, comptime path: []const u8) ?usize {
    // A byte compared is a branch: every path against the longest name there is.
    @setEvalBranchQuota(100 * rules.len);
    for (rules, 0..) |rule, i| {
        if (std.mem.eql(u8, rule.path, path)) return i;
    }
    return null;
}

fn noRuleFor(comptime T: type, comptime path: []const u8) noreturn {
    @compileError("`" ++ path ++ "` holds a " ++ @typeName(T) ++ ", which no rule of the invariants reads");
}

/// Walks the type of a row and marks the rule of every id in it. An id with no rule does not
/// compile.
fn cover(comptime rules: []const Rule, comptime T: type, comptime path: []const u8, comptime seen: []bool) void {
    if (ruleIndex(rules, path)) |i| {
        seen[i] = true;
        return;
    }
    if (homeOf(T) != null) @compileError("no rule says what the id at `" ++ path ++ "` has to be");
    switch (@typeInfo(T)) {
        .void, .bool, .int, .@"enum" => {},
        .optional => |o| cover(rules, o.child, path, seen),
        // No rule reaches inside an array, so none may hold an id.
        .array => |a| {
            var none: [0]bool = .{};
            cover(&.{}, a.child, path, &none);
        },
        .@"struct" => |s| if (meta.isList(T)) {
            cover(rules, T.Item, path, seen);
        } else if (!meta.isText(T)) {
            for (s.field_names, s.field_types) |name, F| cover(rules, F, path ++ "." ++ name, seen);
        },
        .@"union" => |u| for (u.field_names, u.field_types) |name, F| cover(rules, F, path ++ "." ++ name, seen),
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noRuleFor(T, path),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noRuleFor(T, path),
        .enum_literal, .spirv => noRuleFor(T, path),
    }
}

/// Refuses, when compiling, a field that is not classed as what it is, an id with no rule, and
/// a rule that names no id.
fn gate(comptime Root: type, comptime fields: Fields(Root), comptime rules: []const Rule) void {
    var seen: [rules.len]bool = @splat(false);
    const info = @typeInfo(Root).@"struct";
    for (info.field_names, info.field_types) |name, F| {
        switch (@field(fields, name)) {
            .table => {
                if (!meta.isList(F)) @compileError("`" ++ name ++ "` is classed as a table and is not one");
                cover(rules, F, name, &seen);
            },
            .scalar => {
                if (meta.isList(F)) @compileError("`" ++ name ++ "` is a table and is classed as one value");
                var none: [0]bool = .{};
                cover(&.{}, F, name, &none);
            },
            .counters => if (F != state_mod.Counters) @compileError("`" ++ name ++ "` is not the counters"),
            .ring => if (F != events.Ring) @compileError("`" ++ name ++ "` is not the ring"),
        }
    }
    for (seen, rules) |was_seen, rule| {
        if (!was_seen) @compileError("a rule of the invariants names no id: " ++ rule.path);
    }
}

comptime {
    @setEvalBranchQuota(200_000);
    gate(State, state_fields, &state_rules);
    gate(Projection, projection_fields, &projection_rules);
    // Every kind of id is classed: it names rows, or it names none.
    for (@typeInfo(ids).@"struct".decl_names) |name| {
        const decl = @field(ids, name);
        if (@TypeOf(decl) != type) continue;
        var classed = homeOf(decl) != null;
        for (ids_of_no_row) |T| {
            if (T == decl) classed = true;
        }
        if (!classed) @compileError("the invariants do not say where the rows of " ++ name ++ " are");
    }
    // Every counter hands out one kind of id, and every table an id names is a table.
    for (@typeInfo(state_mod.Counters).@"struct".field_names) |counter| {
        var owners: usize = 0;
        for (id_homes) |home| {
            if (home.counter) |c| {
                if (std.mem.eql(u8, c, counter)) owners += 1;
            }
        }
        if (owners != 1) @compileError("the counter `" ++ counter ++ "` is not the counter of one kind of id");
    }
    for (id_homes) |home| {
        if (home.table) |table| {
            if (!@hasField(State, table)) @compileError("no table `" ++ table ++ "` in the state");
        }
        if (home.counter) |counter| {
            if (!@hasField(state_mod.Counters, counter)) @compileError("no counter `" ++ counter ++ "`");
        }
    }
}

const Pass = enum { keys, refs };

fn ruleInPass(rule: IdRule, pass: Pass) bool {
    return switch (pass) {
        .keys => switch (rule) {
            .key => true,
            .live, .issued, .past => false,
        },
        .refs => switch (rule) {
            .live, .issued => true,
            .key, .past => false,
        },
    };
}

fn hasRuleUnder(comptime rules: []const Rule, comptime path: []const u8, comptime pass: Pass) bool {
    for (rules) |r| {
        if (!ruleInPass(r.rule, pass)) continue;
        if (std.mem.eql(u8, r.path, path)) return true;
        if (r.path.len > path.len and std.mem.startsWith(u8, r.path, path) and r.path[path.len] == '.') return true;
    }
    return false;
}

/// Reads every id of the rows of `Root` against its rule.
fn Walker(comptime Root: type, comptime rules: []const Rule) type {
    return struct {
        const Self = @This();

        root: *const Root,
        /// The last id read under each `key` rule: the id of the row before.
        last_key: [rules.len]u64 = @splat(0),

        fn walk(self: *Self, comptime pass: Pass, comptime T: type, comptime path: []const u8, value: *const T) InvariantError!void {
            if (comptime !hasRuleUnder(rules, path, pass)) return;
            if (comptime ruleIndex(rules, path)) |index| return self.apply(T, index, value);
            switch (@typeInfo(T)) {
                .void, .bool, .int, .@"enum", .array => {},
                .optional => |o| if (value.*) |*inner| try self.walk(pass, o.child, path, inner),
                .@"struct" => |s| if (comptime meta.isList(T)) {
                    for (value.constSlice()) |*item| try self.walk(pass, T.Item, path, item);
                } else if (comptime !meta.isText(T)) {
                    inline for (s.field_names, s.field_types) |name, F| try self.walk(pass, F, path ++ "." ++ name, &@field(value.*, name));
                },
                .@"union" => |u| {
                    const Tag = checked.present(u.tag_type);
                    const tag = api.tagOf(T, value);
                    inline for (u.field_names, u.field_types) |name, F| {
                        if (tag == @field(Tag, name)) {
                            return self.walk(pass, F, path ++ "." ++ name, api.constCaseOf(T, name, value));
                        }
                    }
                },
                .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => comptime noRuleFor(T, path),
                .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => comptime noRuleFor(T, path),
                .enum_literal, .spirv => comptime noRuleFor(T, path),
            }
        }

        /// Applies a rule to what it names: an id, an id that may be absent, or a list of ids.
        fn apply(self: *Self, comptime T: type, comptime index: usize, value: *const T) InvariantError!void {
            switch (comptime rules[index].rule) {
                .past => {},
                .key, .live, .issued => switch (@typeInfo(T)) {
                    .@"enum" => try self.id(T, index, value.*),
                    .optional => |o| if (value.*) |inner| try self.id(o.child, index, inner),
                    .@"struct" => for (value.constSlice()) |item| try self.id(T.Item, index, item),
                    .void, .bool, .int, .@"union", .array => comptime noRuleFor(T, rules[index].path),
                    .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => comptime noRuleFor(T, rules[index].path),
                    .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => comptime noRuleFor(T, rules[index].path),
                    .enum_literal, .spirv => comptime noRuleFor(T, rules[index].path),
                },
            }
        }

        fn id(self: *Self, comptime Id: type, comptime index: usize, value: Id) InvariantError!void {
            const home = comptime homeOf(Id) orelse noRuleFor(Id, rules[index].path);
            const raw = ids.raw(value);
            if (raw == 0) return error.IdZero;
            switch (comptime rules[index].rule) {
                .past => {},
                .key => {
                    if (raw <= self.last_key[index]) return error.IdsOutOfOrder;
                    self.last_key[index] = raw;
                    try self.issued(home, raw);
                },
                .issued => try self.issued(home, raw),
                .live => {
                    const table = comptime home.table orelse noRuleFor(Id, rules[index].path);
                    if (state_mod.indexOf(&@field(self.root, table), value) == null) return error.RowMissing;
                },
            }
        }

        /// What a client shows has no counters: there, an id that is not 0 may have been handed
        /// out.
        fn issued(self: *const Self, comptime home: IdHome, raw: u64) InvariantError!void {
            if (comptime @hasField(Root, "next")) {
                if (comptime home.counter) |counter| {
                    if (raw >= @field(self.root.next, counter)) return error.IdNotIssued;
                }
            }
        }
    };
}

fn checkRows(comptime Root: type, comptime fields: Fields(Root), comptime rules: []const Rule, root: *const Root) InvariantError!void {
    var walker: Walker(Root, rules) = .{ .root = root };
    const info = @typeInfo(Root).@"struct";
    // Validate `.key` sortedness of all keyed tables before any `.live` binary-search lookup.
    inline for (.{ Pass.keys, Pass.refs }) |pass| {
        inline for (info.field_names, info.field_types) |name, F| {
            switch (comptime @field(fields, name)) {
                .table => try walker.walk(pass, F, name, &@field(root, name)),
                .scalar, .counters, .ring => {},
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------
// What the types cannot say
// ---------------------------------------------------------------------------------------------

fn hostsUnique(hosts: []const api.Host) InvariantError!void {
    for (hosts, 0..) |*host, i| {
        for (hosts[0..i]) |*earlier| {
            if (earlier.eql(host)) return error.HostNotUnique;
        }
    }
}

fn checkComputers(computers: []const api.ComputerRow) InvariantError!void {
    for (computers, 0..) |*c, i| {
        // A computer set up from nothing names no source, and a fork names the computer and the
        // checkpoint it was made from. Its source was made before it, so has an older id: no
        // computer descends from itself, through any number of forks.
        if ((c.parent_computer == null) != (c.parent_checkpoint == null)) return error.ParentCheckpointWrong;
        if (c.parent_computer) |source| {
            if (ids.raw(source) >= ids.raw(c.id)) return error.ParentCheckpointWrong;
        }
        for (computers[0..i]) |*earlier| {
            if (earlier.name.eql(&c.name)) return error.NameNotUnique;
        }
        try hostsUnique(c.hosts.constSlice());
        try hostsUnique(c.read_hosts.constSlice());
        try checkServices(c);
        // Why a computer is paused is said of one that is, or that a failed operation puts back so
        // (`CauseOfAPause`).
        if (c.pause_cause != null and !moves.keepsPauseCause(c.state)) return error.PauseCauseWrong;
    }
}

/// A computer's services: each on a port a service may be granted on, no two on one port, and
/// each grant's id the number of a policy of the computer, so no two share one and a computer
/// with no policy asked, as a fork starts, holds none (`TypeOK`, `ForkNeverInheritsGrant`).
fn checkServices(c: *const api.ComputerRow) InvariantError!void {
    const grants = c.services.constSlice();
    for (grants, 0..) |*g, i| {
        if (g.port < 1024) return error.ServiceGrantWrong;
        if (g.grant == 0 or g.grant > c.policy_epoch) return error.ServiceGrantWrong;
        for (grants[0..i]) |*earlier| {
            if (earlier.port == g.port or earlier.grant == g.grant) return error.ServiceGrantWrong;
        }
    }
}

fn checkSecrets(secrets: []const api.SecretRow) InvariantError!void {
    for (secrets, 0..) |*s, i| {
        for (secrets[0..i]) |*earlier| {
            if (earlier.name.eql(&s.name)) return error.NameNotUnique;
        }
        try hostsUnique(s.hosts.constSlice());
    }
}

fn checkAttachments(attachments: []const api.AttachmentRow) InvariantError!void {
    for (attachments, 0..) |*a, i| {
        for (attachments[0..i]) |*earlier| {
            if (earlier.computer != a.computer) continue;
            if (earlier.secret == a.secret or earlier.env_var.eql(&a.env_var)) return error.AttachmentNotUnique;
        }
    }
}

fn checkPorts(ports: []const api.PortRow) InvariantError!void {
    const first: u32 = limits.host_port_first;
    const legacy_first: u32 = limits.legacy_host_port_first;
    for (ports, 0..) |*p, i| {
        // A callback is a link's, and only a link's port is one; a forward names a port of the
        // computer, and its preview none.
        const by_link = switch (p.granted_by) {
            .link => true,
            .you, .pre_grant => false,
        };
        const by_you = switch (p.granted_by) {
            .you => true,
            .link, .pre_grant => false,
        };
        const granted = switch (p.kind) {
            .oneshot_callback => by_link,
            .forward => !by_link and p.guest_port != 0,
            .preview => by_you and p.guest_port == 0,
        };
        if (!granted) return error.PortNotGranted;
        // A callback's port is the one of its `redirect_uri`, on your Mac as in the computer
        // (at or above `api.grant_port_min`); any other is one the engine gave, from the first on
        // (or from `legacy_host_port_first` for a forward carried across a v11 / protocol v8 upgrade).
        const given = p.host_port >= first and p.host_port < first + limits.host_ports;
        const legacy_forward = switch (p.kind) {
            .forward => p.host_port >= legacy_first and p.host_port < legacy_first + limits.ports,
            .oneshot_callback, .preview => false,
        };
        const callback_port = switch (p.kind) {
            .oneshot_callback => p.host_port == p.guest_port and p.host_port >= api.grant_port_min,
            .forward, .preview => false,
        };
        if (!given and !legacy_forward and !callback_port) return error.HostPortOutOfRange;
        for (ports[0..i]) |*earlier| {
            if (earlier.host_port == p.host_port) return error.HostPortNotUnique;
            if (earlier.computer == p.computer and earlier.guest_port == p.guest_port) return error.GuestPortNotUnique;
        }
    }
}

/// Each computer's listeners are together, each port once, lowest first, within its share.
fn checkListeners(computers: *const api.List(api.ComputerRow, limits.computers), listeners: []const api.ListenerRow) InvariantError!void {
    var closed: [limits.computers]bool = @splat(false);
    var cur_comp: ?ids.ComputerId = null;
    var cur_ci: usize = 0;
    var prev_port: u16 = 0;
    var mine: usize = 0;
    for (listeners) |*l| {
        if (l.port == 0) return error.ListenerWrong;
        if (cur_comp) |cc| {
            if (cc == l.computer) {
                if (prev_port >= l.port) return error.ListenerWrong;
                mine += 1;
                if (mine > limits.listeners_per_computer) return error.ListenerWrong;
                prev_port = l.port;
                continue;
            }
            closed[cur_ci] = true;
        }
        const ci = state_mod.indexOf(computers, l.computer) orelse return error.RowMissing;
        if (closed[ci]) return error.ListenerWrong;
        cur_comp = l.computer;
        cur_ci = ci;
        prev_port = l.port;
        mine = 1;
        if (mine > limits.listeners_per_computer) return error.ListenerWrong;
    }
}

/// Each pre-grant is a range of ports at or above `api.grant_port_min`, and no two of a computer overlap.
fn checkGrants(grants: []const api.PortRange) InvariantError!void {
    for (grants, 0..) |g, i| {
        if (g.first < api.grant_port_min or g.first > g.last) return error.GrantWrong;
        var mine: usize = 1;
        for (grants[0..i]) |earlier| {
            if (earlier.computer != g.computer) continue;
            mine += 1;
            if (earlier.first <= g.last and g.first <= earlier.last) return error.GrantWrong;
        }
        if (mine > limits.port_grants_per_computer) return error.GrantWrong;
    }
}

/// What a report and a pre-grant leave: listeners only of a computer whose run may go on; an
/// open pre-granted port covered by a pre-grant; and a covered listener not passed over of a
/// computer that listens has its port, unless a sign-in waits for that port, a table is full or its
/// opening is due.
fn checkReach(state: *const State) InvariantError!void {
    const ports = state.ports.constSlice();
    const grants = state.port_grants.constSlice();
    var port_counts: [limits.computers]u16 = @splat(0);
    for (ports) |*p| {
        const ci = state_mod.indexOf(&state.computers, p.computer) orelse return error.RowMissing;
        port_counts[ci] += 1;
    }
    const check_opened = !state.realise_due and !state.ports.isFull() and !state.operations.isFull();
    var missing_port = false;
    var last_comp: ?ids.ComputerId = null;
    var last_ci: usize = 0;
    var last_state: api.ComputerState = .stopped;
    for (state.listeners.constSlice()) |*l| {
        if (last_comp != l.computer) {
            last_ci = state_mod.indexOf(&state.computers, l.computer) orelse return error.RowMissing;
            last_comp = l.computer;
            last_state = state.computers.items[last_ci].state;
        }
        if (!moves.mayRun(last_state)) return error.RunOutlived;
        if (!check_opened or missing_port or l.passed or !moves.listens(last_state)) continue;
        if (port_counts[last_ci] >= limits.ports_per_computer) continue;
        if (!state_mod.coveredBy(grants, l.computer, l.port)) continue;
        var has_row = false;
        for (ports) |*p| {
            if (p.computer == l.computer and p.guest_port == l.port) {
                has_row = true;
                break;
            }
        }
        if (!has_row and !state_mod.signInWaits(state.links.constSlice(), l.computer, l.port)) missing_port = true;
    }
    for (ports) |*p| {
        switch (p.state) {
            .open => switch (p.granted_by) {
                .pre_grant => if (!state_mod.coveredBy(grants, p.computer, p.guest_port)) return error.PortNotGranted,
                .link, .you => {},
            },
            .opening, .closing => {},
        }
    }
    if (missing_port) return error.ListenerNotOpened;
}

fn checkFailedCheckpoints(state: *const State) InvariantError!void {
    const failed = state.failed_checkpoints.constSlice();
    for (failed, 0..) |checkpoint, i| {
        for (failed[0..i]) |earlier| {
            if (earlier == checkpoint) return error.IdListedTwice;
        }
    }
}

/// The state a computer is in while `op` holds it, when `op` is one that holds it and the
/// computer is one it can hold.
fn held(c: *const api.ComputerRow, op: *const Operation) bool {
    return switch (op.work) {
        .setup => c.parent_computer == null and c.parent_checkpoint == null and settingUp(c.state),
        // The fork names the computer and the checkpoint its making reads.
        .fork => |*w| settingUp(c.state) and c.parent_computer == w.source and c.parent_checkpoint == w.checkpoint,
        .control => |w| switch (moves.step(w.control, w.before)) {
            .moves => |m| c.state == m.during,
            .refused => false,
        },
        .restore => |w| restoring(c.state) and moves.observedAndSettled(w.before),
        .create_checkpoint => moves.observedAndSettled(c.state),
        .import_files => runs(c.state),
        .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret, .delete_secret => false,
        .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension => false,
        .grant_service, .revoke_service => false,
    };
}

fn runs(state: api.ComputerState) bool {
    return switch (state) {
        .running => true,
        .setting_up, .stopped, .starting, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => false,
    };
}

fn settingUp(state: api.ComputerState) bool {
    return switch (state) {
        .setting_up => true,
        .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => false,
    };
}

fn restoring(state: api.ComputerState) bool {
    return switch (state) {
        .restoring => true,
        .setting_up, .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .not_observed => false,
    };
}

/// `ImportHoldsComputer`: an import under way is of a computer that runs, whose row names the
/// import as what holds it. Nothing stops, pauses, swaps or drops what it copies into.
fn checkImports(state: *const State) InvariantError!void {
    for (state.operations.constSlice()) |*op| {
        const computer = switch (op.work) {
            .import_files => |*w| w.computer,
            .setup, .fork, .control, .restore, .create_checkpoint, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host => continue,
            .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .apply_extension => continue,
            .grant_service, .revoke_service => continue,
        };
        const index = state_mod.indexOf(&state.computers, computer) orelse return error.ImportNotHeld;
        const c = &state.computers.items[index];
        if (!runs(c.state) or c.op != op.id) return error.ImportNotHeld;
    }
}

/// Each computer and the operation that holds it name each other, and a computer no operation
/// holds is in a state it stays in.
fn checkHolds(state: *const State) InvariantError!void {
    for (state.computers.constSlice()) |*c| {
        var holder: ?*const Operation = null;
        for (state.operations.constSlice()) |*op| {
            const computer = op.holds() orelse continue;
            if (computer != c.id) continue;
            if (holder != null) return error.ComputerHeldWrongly;
            holder = op;
        }
        const op = holder orelse {
            if (c.op != null or !moves.settled(c.state)) return error.ComputerHeldWrongly;
            continue;
        };
        const named = c.op orelse return error.ComputerHeldWrongly;
        if (named != op.id or !held(c, op)) return error.ComputerHeldWrongly;
    }
}

/// The computer whose policy `op` widens, when it widens one: an allow, a read, or a mode that
/// narrows nothing.
fn widens(op: *const Operation) ?ids.ComputerId {
    const p = op.work.policyInfo() orelse return null;
    return if (!p.is_secret and !p.narrowing) p.computer else null;
}

/// The computers an operation works on, the one it reads to make a fork included.
fn computersOf(touch: Touch) [2]?ids.ComputerId {
    return switch (touch) {
        .computer, .network_mode, .restore, .link => |id| .{ id, null },
        .fork => |f| .{ f.fork, f.source },
        .host => |h| .{ h.computer, null },
        .read => |r| .{ r.computer, null },
        .attach => |a| .{ a.computer, null },
        .detach => |d| .{ d.computer, null },
        .checkpoint_being_made => |c| .{ c.computer, null },
        .port => |p| .{ p.computer, null },
        .rules => |r| .{ r.computer, null },
        .answer => |a| .{ a.computer, null },
        .extension => |e| .{ e.computer, null },
        .service => |e| .{ e.computer, null },
        .secret => .{ null, null },
    };
}

/// Whether an attachment under way, of `secret` to `computer`, as `env_var` when it attaches,
/// races with what `other` works on.
fn attachmentRaces(other: Touch, secret: ids.SecretId, computer: ids.ComputerId, env_var: ?*const api.EnvVar) bool {
    switch (other) {
        .attach => |a| {
            if (a.secret == secret and a.computer == computer) return true;
            const name = env_var orelse return false;
            return a.computer == computer and a.env_var.eql(name);
        },
        .detach => |d| return d.secret == secret and d.computer == computer,
        .secret => |id| return id == secret,
        .computer, .fork, .network_mode, .host, .read, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => return false,
    }
}

/// Whether two operations under way work on the same host, attachment, secret, mode,
/// checkpoint or port. Two that hold the same computer are told by `checkHolds`.
fn races(a: Touch, b: Touch) bool {
    switch (a) {
        .host => |x| switch (b) {
            .host => |y| return x.computer == y.computer and x.host.eql(y.host),
            .computer, .fork, .network_mode, .attach, .detach, .secret, .read, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => return false,
        },
        .read => |x| switch (b) {
            .read => |y| return x.computer == y.computer and x.host.eql(y.host),
            .computer, .fork, .network_mode, .host, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => return false,
        },
        .network_mode => |x| switch (b) {
            .network_mode => |y| return x == y,
            .computer, .fork, .host, .attach, .detach, .secret, .read, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => return false,
        },
        .attach => |x| return attachmentRaces(b, x.secret, x.computer, x.env_var),
        .detach => |x| return attachmentRaces(b, x.secret, x.computer, null),
        .secret => |x| switch (b) {
            .secret => |y| return x == y,
            .attach => |y| return y.secret == x,
            .detach => |y| return y.secret == x,
            .computer, .fork, .network_mode, .host, .read, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => return false,
        },
        .checkpoint_being_made => |x| switch (b) {
            .checkpoint_being_made => |y| return x.checkpoint == y.checkpoint,
            .computer, .fork, .network_mode, .host, .read, .attach, .detach, .secret, .restore, .link, .port, .rules, .answer, .extension, .service => return false,
        },
        .port => |x| switch (b) {
            .port => |y| return x.port == y.port,
            .computer, .fork, .network_mode, .host, .read, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .rules, .answer, .extension, .service => return false,
        },
        .rules => |x| switch (b) {
            .rules => |y| return x.computer == y.computer and sameRuleTarget(x.edit, y.edit),
            .computer, .fork, .network_mode, .host, .read, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .answer, .extension, .service => return false,
        },
        .answer => |x| switch (b) {
            // Each request held has a line of its own, and an answer is of its line: the same request
            // may be held and answered again while an answer to the one before it is under way.
            .answer => |y| return x.computer == y.computer and x.line == y.line,
            .computer, .fork, .network_mode, .host, .read, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .extension, .service => return false,
        },
        // One extension's change at a time on each computer, and one install or enable at a
        // time of every computer: its parts are staged in one place.
        .extension => |x| switch (b) {
            .extension => |y| return x.computer == y.computer or (x.stages and y.stages),
            .computer, .fork, .network_mode, .host, .read, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .service => return false,
        },
        .service => |x| switch (b) {
            .service => |y| return x.computer == y.computer and x.port == y.port,
            .computer, .fork, .network_mode, .host, .read, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension => return false,
        },
        .computer, .fork, .restore, .link => return false,
    }
}

fn computerOf(state: *const State, id: ids.ComputerId) InvariantError!*const api.ComputerRow {
    const index = state_mod.indexOf(&state.computers, id) orelse return error.RowMissing;
    return &state.computers.items[index];
}

/// Fails when `checkpoint` failed, or another operation under way is still making it: such a
/// checkpoint is never restored or forked.
fn checkpointUsable(state: *const State, checkpoint: ids.CheckpointId) InvariantError!void {
    for (state.failed_checkpoints.constSlice()) |failed| {
        if (failed == checkpoint) return error.CheckpointUnusable;
    }
    for (state.operations.constSlice()) |*op| {
        if (op.making()) |made| {
            if (made == checkpoint) return error.CheckpointUnusable;
        }
    }
}

const OpCounts = struct {
    allows: [limits.computers]u16 = @splat(0),
    reads: [limits.computers]u16 = @splat(0),
    grants: [limits.computers]u16 = @splat(0),
    rule_adds: [limits.computers]u16 = @splat(0),
    rule_adds_all: usize = 0,
    rules_per_comp: [limits.computers]u16 = @splat(0),
    rules_counted: bool = false,
    attaches: usize = 0,

    fn ensureRulesCounted(self: *OpCounts, state: *const State) void {
        if (self.rules_counted) return;
        for (state.rules.constSlice()) |*r| {
            if (state_mod.indexOf(&state.computers, r.computer)) |ci| self.rules_per_comp[ci] += 1;
        }
        self.rules_counted = true;
    }

    fn checkRuleRoom(self: *OpCounts, state: *const State, ci: usize) InvariantError!void {
        self.ensureRulesCounted(state);
        if (self.rules_per_comp[ci] + self.rule_adds[ci] > limits.rules_per_computer or state.rules.len + self.rule_adds_all > limits.rules) {
            return error.OperationCannotFinish;
        }
    }
};

/// No operation works on a computer being made or dropped but the one that makes or drops it,
/// no two work on the same thing, and each can still do what it was started to do.
fn checkOperations(state: *const State) InvariantError!void {
    const operations = state.operations.constSlice();
    var counts: OpCounts = .{};
    for (operations) |*op| {
        switch (op.work) {
            .allow_host => |*w| if (state_mod.indexOf(&state.computers, w.change.computer)) |ci| {
                counts.allows[ci] += 1;
            },
            .read_host => |*w| if (state_mod.indexOf(&state.computers, w.change.computer)) |ci| {
                counts.reads[ci] += 1;
            },
            .grant_service => |*w| if (state_mod.indexOf(&state.computers, w.change.computer)) |ci| {
                counts.grants[ci] += 1;
            },
            .attach_secret => counts.attaches += 1,
            .change_rules => |*w| if (!w.narrowing) switch (w.change.edit) {
                .add => {
                    counts.rule_adds_all += 1;
                    if (state_mod.indexOf(&state.computers, w.change.computer)) |ci| counts.rule_adds[ci] += 1;
                },
                .remove, .ask_unlisted => {},
            },
            .apply_extension => |*w| if (state.stagedOf(&w.change)) |staged| {
                const ci_opt = state_mod.indexOf(&state.computers, w.change.computer);
                for (staged.items.constSlice()) |*item| switch (item.*) {
                    .rule => {
                        counts.rule_adds_all += 1;
                        if (ci_opt) |ci| counts.rule_adds[ci] += 1;
                    },
                    .host, .read_host => {},
                };
            },
            .setup, .fork, .control, .restore, .set_mode, .revoke_host, .unread_host, .detach_secret, .delete_secret => {},
            .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .answer_ask, .import_files, .revoke_service => {},
        }
    }
    for (operations, 0..) |*op, i| {
        if (ids.raw(op.effect) == 0) return error.IdZero;
        for (operations[0..i]) |*earlier| {
            if (earlier.effect == op.effect) return error.IdListedTwice;
        }
        const touch = state_mod.touches(&op.work);
        const holds = op.holds();
        for (computersOf(touch)) |maybe| {
            const id = maybe orelse continue;
            if (holds) |own| {
                if (own == id) continue;
            }
            if (moves.beingMadeOrDropped((try computerOf(state, id)).state)) return error.OperationRacesSetupOrDrop;
        }
        for (operations[0..i]) |*earlier| {
            if (races(touch, state_mod.touches(&earlier.work))) return error.OperationsRace;
            // One widening of a computer's policy at a time: each is written whole, from the
            // hosts the computer had when it was asked.
            if (widens(op)) |computer| if (widens(earlier)) |other| {
                if (computer == other) return error.OperationsRace;
            };
        }
        switch (op.work) {
            .allow_host => |*w| {
                const ci = state_mod.indexOf(&state.computers, w.change.computer) orelse return error.RowMissing;
                const c = &state.computers.items[ci];
                if (state_mod.hostIndex(c.hosts.constSlice(), &w.change.host) != null) return error.OperationCannotFinish;
                if (c.hosts.len + counts.allows[ci] > limits.allowed_hosts_per_computer) return error.OperationCannotFinish;
            },
            // A narrowing is in force from its call on: the host and the attachment are gone.
            .revoke_host => |*w| if (state_mod.hostIndex((try computerOf(state, w.change.computer)).hosts.constSlice(), &w.change.host) != null) return error.OperationCannotFinish,
            .read_host => |*w| {
                const ci = state_mod.indexOf(&state.computers, w.change.computer) orelse return error.RowMissing;
                const c = &state.computers.items[ci];
                if (state_mod.hostIndex(c.read_hosts.constSlice(), &w.change.host) != null) return error.OperationCannotFinish;
                if (c.read_hosts.len + counts.reads[ci] > limits.read_hosts_per_computer) return error.OperationCannotFinish;
            },
            // Turning reading off is in force from its call on: the host is no longer read.
            .unread_host => |*w| if (state_mod.hostIndex((try computerOf(state, w.change.computer)).read_hosts.constSlice(), &w.change.host) != null) return error.OperationCannotFinish,
            .attach_secret => |*w| {
                for (state.attachments.constSlice()) |*row| {
                    if (row.computer != w.change.computer) continue;
                    if (row.secret == w.change.secret or row.env_var.eql(&w.change.env_var)) return error.OperationCannotFinish;
                }
            },
            .detach_secret => |w| if (state_mod.indexOfAttachment(state.attachments.constSlice(), w.change.secret, w.change.computer) != null) return error.OperationCannotFinish,
            .restore => |w| try checkpointUsable(state, w.checkpoint),
            .fork => |*w| try checkpointUsable(state, w.checkpoint),
            .change_rules => |*w| {
                const present = ruleListed(state, w.change.computer, &w.change.edit);
                switch (w.change.edit) {
                    // A narrowing is in force from its call on, a widening once it is done.
                    .add => |*r| {
                        if (present != w.narrowing) return error.OperationCannotFinish;
                        if (!w.narrowing) {
                            const ci = state_mod.indexOf(&state.computers, w.change.computer) orelse return error.RowMissing;
                            try counts.checkRuleRoom(state, ci);
                        }
                        if (present) {
                            if (!sameRuleRow(state, w.change.computer, r)) return error.OperationCannotFinish;
                        }
                    },
                    // A narrowing asked after a widening may have taken its rule out too: the
                    // extension the rule is of was turned off. The widening then takes nothing in.
                    .remove => if (present) {
                        if (w.narrowing) return error.OperationCannotFinish;
                    } else if (!w.narrowing) {
                        const at = state_mod.indexOf(&state.computer_marks, w.change.computer) orelse return error.RowMissing;
                        if (!state.computer_marks.items[at].passed(w.epoch)) return error.OperationCannotFinish;
                    },
                    // Off is in force from its call on, and on once it is done.
                    .ask_unlisted => if ((try computerOf(state, w.change.computer)).ask_unlisted) return error.OperationCannotFinish,
                }
            },
            // An answer on its way stands on a line that waits for it.
            // The helper may spend the yes before the engine hears the answer reached it, so
            // the line may be closed, or a newer one opened for the same request. While it is
            // open under its number, it is answered.
            .answer_ask => |*w| if (state_mod.askLineIndex(state.ask_lines.constSlice(), w.computer, &w.fingerprint)) |at| {
                const line = &state.ask_lines.items[at];
                if (line.line == w.line) switch (line.status) {
                    .answered => {},
                    .held, .not_answered => return error.OperationCannotFinish,
                };
            },
            .apply_extension => |*w| try extensionChangeCanFinish(state, &counts, w),
            .grant_service => |*w| {
                const ci = state_mod.indexOf(&state.computers, w.change.computer) orelse return error.RowMissing;
                const c = &state.computers.items[ci];
                if (state_mod.serviceIndex(c, w.change.port) != null) return error.OperationCannotFinish;
                if (c.services.len + counts.grants[ci] > api.services_max) return error.OperationCannotFinish;
            },
            // A revoke is in force from its call on: the service is out of the row.
            .revoke_service => |*w| if (state_mod.serviceIndex(try computerOf(state, w.change.computer), w.change.port) != null) return error.OperationCannotFinish,
            .setup, .control, .set_mode, .delete_secret, .create_checkpoint => {},
            .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
        }
    }
    // Every attachment under way has its room.
    if (state.attachments.len + counts.attaches > limits.secret_attachments) return error.OperationCannotFinish;
}

/// Whether an operation that opens a port names it as its row has it.
fn opens(o: *const effects.OpenPort, p: *const api.PortRow) bool {
    return o.computer == p.computer and o.guest_port == p.guest_port and o.host_port == p.host_port and o.kind == p.kind;
}

/// Whether the generation an opening names is the one its effect names.
fn sameGen(o: *const effects.OpenPort, helper_gen: u32) bool {
    return o.helper_gen == helper_gen;
}

/// A port is opening while an operation opens it, closing while one closes it, and open
/// otherwise, and the operation on it names the port as it is.
fn checkPortStates(state: *const State) InvariantError!void {
    for (state.ports.constSlice()) |*p| {
        var opening: usize = 0;
        var closing: usize = 0;
        for (state.operations.constSlice()) |*op| {
            switch (op.work) {
                .bind_callback => |*w| if (w.port.port == p.id) {
                    if (!opens(&w.port, p)) return error.PortStateMismatch;
                    opening += 1;
                },
                .open_port => |*w| if (w.port.port == p.id) {
                    if (!opens(&w.port, p) or !sameGen(&w.port, w.helper_gen)) return error.PortStateMismatch;
                    opening += 1;
                },
                .close_port => |w| if (w.port == p.id) {
                    if (w.computer != p.computer) return error.PortStateMismatch;
                    closing += 1;
                },
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host => {},
                .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .change_rules, .answer_ask, .apply_extension, .import_files => {},
                .grant_service, .revoke_service => {},
            }
        }
        const as_it_is = switch (p.state) {
            .opening => opening == 1 and closing == 0,
            .open => opening == 0 and closing == 0,
            .closing => opening == 0 and closing == 1,
        };
        if (!as_it_is) return error.PortStateMismatch;
    }
}

/// The policy numbers and helper generations only an accepted call hands out: no helper
/// confirmed a policy past the last one asked for, and no operation names one not handed out.
fn checkEpochs(state: *const State) InvariantError!void {
    for (state.computers.constSlice()) |*c| {
        if (c.acked_epoch > c.policy_epoch) return error.EpochAhead;
    }
    for (state.operations.constSlice()) |*op| {
        if (op.work.policyInfo()) |p| {
            const c = try computerOf(state, p.computer);
            if (p.epoch == 0 or p.epoch > c.policy_epoch) return error.EpochAhead;
            continue;
        }
        switch (op.work) {
            .control => |*w| if (w.helper_gen > (try computerOf(state, w.computer)).helper_gen) return error.EpochAhead,
            // An answer carries the rule version it was given under: the one of the rule it
            // adds, or the computer's own when it adds none, which may be 0.
            .answer_ask => |*w| if (w.version > (try computerOf(state, w.computer)).policy_epoch) return error.EpochAhead,
            .setup, .fork, .restore, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
            .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret, .change_rules, .apply_extension, .grant_service, .revoke_service => {},
        }
    }
}

/// What a computer's run holds for programs inside it ends with the run: a pending link and an
/// open port belong to a computer that listens, a pending link to one that is not closed, and
/// none holds more than its share (`NoListenerAfterStop`).
fn checkRuns(state: *const State) InvariantError!void {
    var link_counts: [limits.computers]u16 = @splat(0);
    for (state.links.constSlice()) |*link| {
        const ci = state_mod.indexOf(&state.computers, link.computer) orelse return error.RowMissing;
        const c = &state.computers.items[ci];
        if (!moves.listens(c.state)) return error.RunOutlived;
        switch (c.network_mode) {
            .closed => return error.RunOutlived,
            .open, .limited => {},
        }
        link_counts[ci] += 1;
        if (link_counts[ci] > limits.links_per_computer) return error.RunOutlived;
    }
    var port_counts: [limits.computers]u16 = @splat(0);
    for (state.ports.constSlice()) |*p| {
        const ci = state_mod.indexOf(&state.computers, p.computer) orelse return error.RowMissing;
        switch (p.state) {
            .open => if (!moves.listens(state.computers.items[ci].state)) return error.RunOutlived,
            // An operation under way opens or closes it, and closes it once it ends.
            .opening, .closing => {},
        }
        port_counts[ci] += 1;
        if (port_counts[ci] > limits.ports_per_computer) return error.RunOutlived;
    }
    // A close waiting to be asked again ends once its computer is stopped: the port went with
    // the helper (`StoppedHoldsNothing`).
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .close_port => |*w| if (op.waitingUntil() != null and !moves.mayRun((try computerOf(state, w.computer)).state)) return error.RunOutlived,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .change_rules, .answer_ask, .apply_extension => {},
        .import_files, .grant_service, .revoke_service => {},
    };
}

/// One mark per computer, in order; its policy numbers ones handed out, and an exit kept only
/// for a computer an operation holds.
fn checkMarks(state: *const State) InvariantError!void {
    if (state.computer_marks.len != state.computers.len) return error.MarkMismatch;
    for (state.computers.constSlice(), state.computer_marks.constSlice()) |*c, *m| {
        if (c.id != m.id) return error.MarkMismatch;
        if (m.done_max > c.policy_epoch) return error.EpochAhead;
        if (m.whole > c.policy_epoch) return error.EpochAhead;
        if (m.last_narrowing > c.policy_epoch) return error.EpochAhead;
        // No helper generation is ahead of the last one given out.
        if (c.helper_gen > m.last_helper_gen) return error.EpochAhead;
        for (m.failed.constSlice(), 0..) |f, i| {
            if (f <= m.whole or f > c.policy_epoch) return error.EpochAhead;
            if (i > 0 and m.failed.items[i - 1] >= f) return error.EpochAhead;
        }
        if (m.failed_beyond) |b| {
            if (b.low <= m.whole or b.low > b.high or b.high > c.policy_epoch) return error.EpochAhead;
            if (m.failed.len > 0 and b.low <= m.failed.items[m.failed.len - 1]) return error.EpochAhead;
        }
        if (m.helper_exited and c.op == null) return error.ComputerHeldWrongly;
    }
}

/// Whether a computer in `s` runs no helper and none is starting: stopped, being made, dropped
/// or restoring.
fn holdsNothingState(s: api.ComputerState) bool {
    return switch (s) {
        // A restore launches its helper with the secrets once its swap is done.
        .stopped, .setting_up, .dropping, .restoring => true,
        .starting, .running, .stopping, .pausing, .paused, .resuming, .not_observed => false,
    };
}

/// Every computer a secret is attached to, or being attached to, holds it.
fn checkHolders(state: *const State) InvariantError!void {
    var seen: [limits.holders]bool = @splat(false);
    for (state.holders.constSlice()) |*h| {
        const si = state_mod.indexOf(&state.secrets, h.secret) orelse return error.RowMissing;
        const ci = state_mod.indexOf(&state.computers, h.computer) orelse return error.RowMissing;
        const slot = si * limits.computers + ci;
        if (seen[slot]) return error.HolderMissing;
        seen[slot] = true;
    }
    // A computer that is stopped holds no value: its next start hands them out again.
    for (state.attachments.constSlice()) |*a| {
        const ci = state_mod.indexOf(&state.computers, a.computer) orelse return error.RowMissing;
        if (holdsNothingState(state.computers.items[ci].state)) continue;
        const si = state_mod.indexOf(&state.secrets, a.secret) orelse return error.RowMissing;
        if (!seen[si * limits.computers + ci]) return error.HolderMissing;
    }
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .attach_secret => |*w| {
            const ci = state_mod.indexOf(&state.computers, w.change.computer) orelse return error.RowMissing;
            if (holdsNothingState(state.computers.items[ci].state)) continue;
            const si = state_mod.indexOf(&state.secrets, w.change.secret) orelse return error.RowMissing;
            if (!seen[si * limits.computers + ci]) return error.HolderMissing;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
        .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
}

/// One id names one rule of a computer, and a computer holds no more rules than its share.
fn checkRules(computers: *const api.List(api.ComputerRow, limits.computers), rules: []const api.RuleRow) InvariantError!void {
    var counts: [limits.computers]u16 = @splat(0);
    for (rules, 0..) |*r, i| {
        const ci = state_mod.indexOf(computers, r.computer) orelse return error.RowMissing;
        counts[ci] += 1;
        if (counts[ci] > limits.rules_per_computer) return error.RuleNotUnique;
        for (rules[0..i]) |*earlier| {
            if (earlier.computer == r.computer and earlier.rule.id.eql(&r.rule.id)) return error.RuleNotUnique;
        }
    }
}

/// One line per request of a computer, each numbered once below `next` when the state's
/// counter is known, and none newer than its computer's ask.
fn checkAskLines(computers: *const api.List(api.ComputerRow, limits.computers), lines: []const api.AskLineRow, next: ?u32) InvariantError!void {
    for (lines, 0..) |*l, i| {
        if (l.line == 0) return error.AskLineWrong;
        if (next) |n| {
            if (l.line >= n) return error.AskLineWrong;
        }
        for (lines[0..i]) |*earlier| {
            if (earlier.line == l.line) return error.AskLineWrong;
            if (earlier.computer == l.computer and std.mem.eql(u8, &earlier.fingerprint, &l.fingerprint)) return error.AskLineWrong;
        }
        const ci = state_mod.indexOf(computers, l.computer) orelse return error.RowMissing;
        if (l.revision > computers.items[ci].ask_revision) return error.AskLineWrong;
    }
}

/// Each line of an ask has its times at the same index, none from the future, and no computer
/// holds more lines than its share.
fn checkAskTimes(state: *const State) InvariantError!void {
    if (state.ask_times.len != state.ask_lines.len) return error.AskLineWrong;
    var counts: [limits.computers]u16 = @splat(0);
    for (state.ask_lines.constSlice(), state.ask_times.constSlice()) |*l, *t| {
        if (t.computer != l.computer or t.line != l.line) return error.AskLineWrong;
        if (t.first_ns > t.last_ns or t.last_ns > state.awake_ns) return error.AskLineWrong;
        const ci = state_mod.indexOf(&state.computers, l.computer) orelse return error.RowMissing;
        counts[ci] += 1;
        if (counts[ci] > limits.ask_lines_per_computer) return error.AskLineWrong;
    }
}

/// Whether two rule changes of one computer change the same rule, or both asking on unlisted
/// hosts.
fn sameRuleTarget(a: *const api.RuleEdit, b: *const api.RuleEdit) bool {
    const a_id: ?*const api.RuleId = switch (a.*) {
        .add => |*r| &r.id,
        .remove => |*id| id,
        .ask_unlisted => null,
    };
    const b_id: ?*const api.RuleId = switch (b.*) {
        .add => |*r| &r.id,
        .remove => |*id| id,
        .ask_unlisted => null,
    };
    if (a_id) |x| {
        if (b_id) |y| return x.eql(y);
        return false;
    }
    return b_id == null;
}

fn ruleOf(state: *const State, computer: ids.ComputerId, id: *const api.RuleId) ?*const api.Rule {
    for (state.rules.constSlice()) |*r| {
        if (r.computer == computer and r.rule.id.eql(id)) return &r.rule;
    }
    return null;
}

/// Whether the rule a change names is in the computer's table.
fn ruleListed(state: *const State, computer: ids.ComputerId, edit: *const api.RuleEdit) bool {
    return switch (edit.*) {
        .add => |*r| ruleOf(state, computer, &r.id) != null,
        .remove => |*id| ruleOf(state, computer, id) != null,
        .ask_unlisted => false,
    };
}

fn sameRuleRow(state: *const State, computer: ids.ComputerId, rule: *const api.Rule) bool {
    const r = ruleOf(state, computer, &rule.id) orelse return false;
    return r.eql(rule);
}

/// An extension's change under way can still do what it was started to do. An install or an
/// enable has all its parts staged, none of them on the computer yet, room for them all, and
/// the row it needs: none for an install, one disabled for an enable. A disable has the row it
/// disables: in force from its call on when it narrows, its rules gone and its row disabled;
/// once applied when it widens, its row still enabled.
fn extensionChangeCanFinish(state: *const State, counts: *OpCounts, w: *const @FieldType(state_mod.Work, "apply_extension")) InvariantError!void {
    const ci = state_mod.indexOf(&state.computers, w.change.computer) orelse return error.RowMissing;
    const c = &state.computers.items[ci];
    const row_idx = state_mod.extensionRowIndex(state.extensions.constSlice(), w.change.computer, &w.change.id);
    switch (w.change.action) {
        .install, .enable => {
            if (w.narrowing) return error.OperationCannotFinish;
            switch (w.change.action) {
                .install => if (row_idx != null) return error.OperationCannotFinish,
                .enable => {
                    const at = row_idx orelse return error.OperationCannotFinish;
                    if (state.extensions.items[at].enabled) return error.OperationCannotFinish;
                },
                .disable => {},
            }
            const staged = state.stagedOf(&w.change) orelse return error.OperationCannotFinish;
            var hosts: usize = 0;
            var reads: usize = 0;
            for (staged.items.constSlice()) |*item| switch (item.*) {
                .host => |*h| {
                    if (state_mod.hostIndex(c.hosts.constSlice(), h) != null) return error.OperationCannotFinish;
                    hosts += 1;
                },
                .read_host => |*h| {
                    if (state_mod.hostIndex(c.read_hosts.constSlice(), h) != null) return error.OperationCannotFinish;
                    reads += 1;
                },
                .rule => |*r| if (ruleOf(state, w.change.computer, &r.id) != null) return error.OperationCannotFinish,
            };
            if (c.hosts.len + hosts > limits.allowed_hosts_per_computer or c.read_hosts.len + reads > limits.read_hosts_per_computer) return error.OperationCannotFinish;
            try counts.checkRuleRoom(state, ci);
        },
        .disable => {
            const at = row_idx orelse return error.OperationCannotFinish;
            const r = &state.extensions.items[at];
            if (w.narrowing) {
                if (r.enabled) return error.OperationCannotFinish;
                for (state.rules.constSlice()) |*rule| {
                    if (rule.computer == w.change.computer and rule.rule.extension.eql(&w.change.id)) return error.OperationCannotFinish;
                }
            } else if (!r.enabled) return error.OperationCannotFinish;
        },
    }
}

/// One row per extension and computer, and every rule an extension brought is on a computer
/// where that extension is enabled, no more of them than one change adds.
fn checkExtensions(rows: []const api.ExtensionRow, rules: []const api.RuleRow) InvariantError!void {
    for (rows, 0..) |*row, i| {
        for (rows[0..i]) |*earlier| {
            if (earlier.computer == row.computer and earlier.id.eql(&row.id)) return error.ExtensionRowWrong;
        }
    }
    var brought: [limits.extension_installs]u16 = @splat(0);
    for (rules) |*r| {
        if (r.rule.extension.len == 0) continue;
        const idx = state_mod.extensionRowIndex(rows, r.computer, &r.rule.extension) orelse return error.ExtensionRowWrong;
        if (!rows[idx].enabled) return error.ExtensionRowWrong;
        brought[idx] += 1;
        if (brought[idx] > limits.extension_items) return error.ExtensionRowWrong;
    }
}

fn checkDigests(state: *const State) InvariantError!void {
    if (state.secret_digests.len != state.secrets.len) return error.DigestMismatch;
    for (state.secrets.constSlice(), state.secret_digests.constSlice()) |*secret, *d| {
        if (secret.id != d.id) return error.DigestMismatch;
    }
}

fn checkClocks(state: *const State) InvariantError!void {
    for (state.links.constSlice()) |*link| {
        if (link.requested_awake_ns > state.awake_ns) return error.FromTheFuture;
    }
    for (state.sessions.constSlice()) |*session| {
        if (session.last_input > state.last_input) return error.FromTheFuture;
    }
}

fn checkRing(ring: *const events.Ring) InvariantError!void {
    if (ring.last > events.seq_max) return error.RingDamaged;
    if (ring.last == 0) return;
    var seq = ring.oldest();
    while (seq <= ring.last) : (seq += 1) {
        if (ids.raw(ring.slots[checked.ringSlot(seq, events.capacity)].seq) != seq) return error.RingDamaged;
    }
    // A state is taken between two inputs: its last event ends one.
    if (!ring.slots[checked.ringSlot(ring.last, events.capacity)].ends_input) return error.RingDamaged;
}

/// Fails unless everything that holds of a state between two inputs holds of `state`.
pub fn checkState(state: *const State) InvariantError!void {
    // A counter at 0 would hand out the id that names nothing.
    inline for (@typeInfo(state_mod.Counters).@"struct".field_names) |counter| {
        if (@field(state.next, counter) == 0) return error.IdZero;
    }
    try checkRows(State, state_fields, &state_rules, state);
    try checkComputers(state.computers.constSlice());
    try checkSecrets(state.secrets.constSlice());
    try checkAttachments(state.attachments.constSlice());
    try checkPorts(state.ports.constSlice());
    if (state.host_port_from >= limits.host_ports) return error.HostPortOutOfRange;
    try checkListeners(&state.computers, state.listeners.constSlice());
    try checkGrants(state.port_grants.constSlice());
    try checkFailedCheckpoints(state);
    try checkImports(state);
    try checkHolds(state);
    try checkOperations(state);
    try checkPortStates(state);
    try checkEpochs(state);
    try checkRuns(state);
    try checkReach(state);
    try checkDigests(state);
    try checkMarks(state);
    try checkHolders(state);
    try checkRules(&state.computers, state.rules.constSlice());
    try checkExtensions(state.extensions.constSlice(), state.rules.constSlice());
    try checkAskLines(&state.computers, state.ask_lines.constSlice(), state.next_ask_line);
    try checkAskTimes(state);
    try checkClocks(state);
    try checkRing(&state.ring);
}

/// Whether everything that holds of a state between two inputs holds of `state`.
pub fn stateHolds(state: *const State) bool {
    return passed(checkState(state));
}

/// Whether everything that holds of a state a client shows holds of `view`.
pub fn projectionHolds(view: *const Projection) bool {
    return passed(checkProjection(view));
}

/// Whether a check passed, whatever its failure: for a caller that only asks whether a state
/// holds.
fn passed(result: InvariantError!void) bool {
    result catch |err| switch (err) {
        error.IdZero, error.IdsOutOfOrder, error.IdNotIssued, error.IdListedTwice, error.RowMissing => return false,
        error.NameNotUnique, error.HostNotUnique, error.AttachmentNotUnique => return false,
        error.HostPortNotUnique, error.HostPortOutOfRange, error.GuestPortNotUnique => return false,
        error.ComputerHeldWrongly, error.OperationRacesSetupOrDrop, error.OperationsRace, error.OperationCannotFinish => return false,
        error.PortStateMismatch, error.RingDamaged, error.FromTheFuture, error.WentBackwards => return false,
        error.ParentCheckpointWrong, error.PauseCauseWrong, error.CheckpointUnusable => return false,
        error.EpochAhead, error.RunOutlived, error.DigestMismatch, error.MarkMismatch, error.HolderMissing => return false,
        error.RuleNotUnique, error.AskLineWrong, error.ExtensionRowWrong, error.ImportNotHeld, error.ServiceGrantWrong => return false,
        error.ListenerWrong, error.GrantWrong, error.PortNotGranted, error.ListenerNotOpened => return false,
    };
    return true;
}

/// The state of a computer while an operation of `kind` holds it, as a client can tell.
fn shownHeld(c: *const api.ComputerRow, kind: api.OperationKind) bool {
    const during: api.ComputerState = switch (kind) {
        .setup => if (c.parent_computer == null and c.parent_checkpoint == null) .setting_up else return false,
        .fork => if (c.parent_computer != null and c.parent_checkpoint != null) .setting_up else return false,
        .start => .starting,
        .stop => .stopping,
        .pause => .pausing,
        .@"resume" => .resuming,
        .drop => .dropping,
        .restore_checkpoint => .restoring,
        .create_checkpoint => return moves.observedAndSettled(c.state),
        .import_files => .running,
        .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret, .delete_secret => return false,
        .open_link, .open_port, .close_port => return false,
        .change_rules, .answer_ask => return false,
        .install_extension, .disable_extension, .enable_extension, .grant_service, .revoke_service => return false,
    };
    return c.state == during;
}

/// Fails unless everything that holds of a state a client shows holds of `view`. A client is
/// told less than the engine knows: of an operation, only its kind and its computer.
pub fn checkProjection(view: *const Projection) InvariantError!void {
    try checkRows(Projection, projection_fields, &projection_rules, view);
    try checkComputers(view.computers.constSlice());
    try checkSecrets(view.secrets.constSlice());
    try checkAttachments(view.attachments.constSlice());
    try checkPorts(view.ports.constSlice());
    try checkListeners(&view.computers, view.listeners.constSlice());
    try checkGrants(view.port_grants.constSlice());
    try checkRules(&view.computers, view.rules.constSlice());
    try checkExtensions(view.extensions.constSlice(), view.rules.constSlice());
    try checkAskLines(&view.computers, view.ask_lines.constSlice(), null);
    for (view.computers.constSlice()) |*c| {
        var holder: ?*const api.OperationRow = null;
        for (view.operations.constSlice()) |*op| {
            const computer = op.computer orelse continue;
            if (computer != c.id) continue;
            if (!state_mod.holdsComputer(op.kind)) {
                if (moves.beingMadeOrDropped(c.state)) return error.OperationRacesSetupOrDrop;
                continue;
            }
            if (holder != null) return error.ComputerHeldWrongly;
            holder = op;
        }
        const op = holder orelse {
            if (c.op != null or !moves.settled(c.state)) return error.ComputerHeldWrongly;
            continue;
        };
        const named = c.op orelse return error.ComputerHeldWrongly;
        if (named != op.id or !shownHeld(c, op.kind)) return error.ComputerHeldWrongly;
    }
}

/// Where a state stands in its history: what only ever grows.
pub const Marks = struct {
    history: ids.HistoryId,
    last_input: u64,
    awake_ns: u64,
    last_event: u64,
    next: state_mod.Counters,
};

pub fn marksOf(state: *const State) Marks {
    return .{
        .history = state.history,
        .last_input = state.last_input,
        .awake_ns = state.awake_ns,
        .last_event = state.ring.last,
        .next = state.next,
    };
}

/// Fails unless `after` is the state `before` was taken of, or a later one of its history: no
/// counter, clock or number went back. A state of another history starts over, and passes.
pub fn checkFollows(before: *const Marks, after: *const State) InvariantError!void {
    const now = marksOf(after);
    if (now.history != before.history) return;
    if (now.last_input < before.last_input or now.awake_ns < before.awake_ns or now.last_event < before.last_event) {
        return error.WentBackwards;
    }
    inline for (@typeInfo(state_mod.Counters).@"struct".field_names) |counter| {
        if (@field(now.next, counter) < @field(before.next, counter)) return error.WentBackwards;
    }
}

// ---------------------------------------------------------------------------------------------
// Planted violations
// ---------------------------------------------------------------------------------------------

/// A violation planted on purpose in the state `fixture` builds, to show the checks catch it.
/// None exists in the engine: they are made by `plant`, which only tests call.
pub const Planted = enum {
    id_zero,
    two_rows_with_one_id,
    id_past_its_counter,
    checkpoint_failed_twice,
    attachment_of_no_computer,
    attachment_of_no_secret,
    port_of_no_computer,
    link_of_no_computer,
    /// What a port opened on a computer whose setup then failed left behind.
    operation_on_no_port,
    operation_on_no_computer,
    computer_held_by_no_operation,
    two_secrets_with_one_name,
    two_computers_with_one_name,
    host_allowed_twice,
    host_read_twice,
    two_secrets_under_one_variable,
    two_ports_on_one_host_port,
    host_port_not_given,
    host_search_past_the_given,
    two_ports_on_one_guest_port,
    held_computer_names_no_operation,
    computer_between_states_with_no_operation,
    operation_on_a_computer_being_dropped,
    two_operations_on_one_host,
    two_widenings_of_one_computer,
    host_already_allowed,
    host_already_read,
    port_open_while_being_opened,
    ring_ends_inside_an_input,
    link_from_the_future,
    counter_went_back,
    fork_with_no_parent,
    setup_with_a_parent,
    running_computer_says_why_it_is_paused,
    fork_of_itself,
    fork_of_a_computer_never_made,
    two_forks_of_each_other,
    fork_made_from_another_source,
    fork_made_from_another_checkpoint,
    restore_of_a_failed_checkpoint,
    restore_of_a_checkpoint_being_made,
    acked_past_the_policy,
    narrowing_past_the_policy,
    operation_of_a_policy_not_asked,
    link_of_a_stopped_computer,
    port_open_on_a_stopped_computer,
    link_of_a_closed_computer,
    secret_without_its_digest,
    computer_without_its_mark,
    attachment_with_no_holder,
    exit_kept_of_a_computer_not_held,
    restore_of_its_own_save_being_taken,
    two_operations_with_one_effect,
    rule_listed_twice,
    ask_line_never_numbered,
    two_ask_lines_of_one_request,
    rule_widening_already_in_force,
    extension_installed_twice,
    extension_rule_of_a_disabled_extension,
    extension_change_without_its_parts,
    import_of_a_computer_not_running,
    service_granted_twice,
    grant_past_the_policy,
    /// A fork being started holds a grant of its source's: it was never granted one.
    fork_with_a_grant,
    service_below_1024,
    service_already_granted,
    listener_of_a_stopped_computer,
    listener_told_twice,
    pre_grants_overlap,
    open_pre_granted_port_not_covered,
    callback_port_granted_by_you,
    covered_listener_without_its_port,
    close_waiting_on_a_stopped_computer,
};

/// The failure each planted violation is caught as.
pub fn caughtAs(fault: Planted) InvariantError {
    return switch (fault) {
        .id_zero => error.IdZero,
        .two_rows_with_one_id => error.IdsOutOfOrder,
        .id_past_its_counter, .fork_of_a_computer_never_made => error.IdNotIssued,
        .checkpoint_failed_twice, .two_operations_with_one_effect => error.IdListedTwice,
        .attachment_of_no_computer, .attachment_of_no_secret, .port_of_no_computer, .link_of_no_computer => error.RowMissing,
        .operation_on_no_port, .operation_on_no_computer, .computer_held_by_no_operation => error.RowMissing,
        .two_secrets_with_one_name, .two_computers_with_one_name => error.NameNotUnique,
        .host_allowed_twice, .host_read_twice => error.HostNotUnique,
        .two_secrets_under_one_variable => error.AttachmentNotUnique,
        .two_ports_on_one_host_port => error.HostPortNotUnique,
        .host_port_not_given, .host_search_past_the_given => error.HostPortOutOfRange,
        .two_ports_on_one_guest_port => error.GuestPortNotUnique,
        .held_computer_names_no_operation, .computer_between_states_with_no_operation => error.ComputerHeldWrongly,
        .operation_on_a_computer_being_dropped => error.OperationRacesSetupOrDrop,
        .two_operations_on_one_host, .two_widenings_of_one_computer => error.OperationsRace,
        .host_already_allowed, .host_already_read => error.OperationCannotFinish,
        .port_open_while_being_opened => error.PortStateMismatch,
        .ring_ends_inside_an_input => error.RingDamaged,
        .link_from_the_future => error.FromTheFuture,
        .counter_went_back => error.WentBackwards,
        .fork_with_no_parent, .setup_with_a_parent, .fork_of_itself, .two_forks_of_each_other => error.ParentCheckpointWrong,
        .running_computer_says_why_it_is_paused => error.PauseCauseWrong,
        .fork_made_from_another_source, .fork_made_from_another_checkpoint => error.ComputerHeldWrongly,
        .restore_of_a_failed_checkpoint, .restore_of_a_checkpoint_being_made, .restore_of_its_own_save_being_taken => error.CheckpointUnusable,
        .acked_past_the_policy, .narrowing_past_the_policy, .operation_of_a_policy_not_asked => error.EpochAhead,
        .link_of_a_stopped_computer, .port_open_on_a_stopped_computer, .link_of_a_closed_computer => error.RunOutlived,
        .secret_without_its_digest => error.DigestMismatch,
        .computer_without_its_mark => error.MarkMismatch,
        .attachment_with_no_holder => error.HolderMissing,
        .exit_kept_of_a_computer_not_held => error.ComputerHeldWrongly,
        .rule_listed_twice => error.RuleNotUnique,
        .ask_line_never_numbered, .two_ask_lines_of_one_request => error.AskLineWrong,
        .rule_widening_already_in_force => error.OperationCannotFinish,
        .extension_installed_twice, .extension_rule_of_a_disabled_extension => error.ExtensionRowWrong,
        .extension_change_without_its_parts => error.OperationCannotFinish,
        .import_of_a_computer_not_running => error.ImportNotHeld,
        .service_granted_twice, .grant_past_the_policy, .fork_with_a_grant, .service_below_1024 => error.ServiceGrantWrong,
        .service_already_granted => error.OperationCannotFinish,
        .listener_of_a_stopped_computer, .close_waiting_on_a_stopped_computer => error.RunOutlived,
        .listener_told_twice => error.ListenerWrong,
        .pre_grants_overlap => error.GrantWrong,
        .open_pre_granted_port_not_covered, .callback_port_granted_by_you => error.PortNotGranted,
        .covered_listener_without_its_port => error.ListenerNotOpened,
    };
}

fn fixtureText(comptime T: type, comptime text: []const u8) T {
    var out: T = .{};
    @memcpy(out.bytes[0..text.len], text);
    out.len = text.len;
    return out;
}

fn fixtureHosts(comptime List: type, comptime hosts: []const []const u8) List {
    var out: List = .{};
    inline for (hosts) |host| out.appendAssumeCapacity(fixtureText(api.Host, host));
    return out;
}

fn fixtureEvent(ring: *events.Ring, seq: u64, session: u64) void {
    ring.slots[checked.ringSlot(seq, events.capacity)] = .{
        .seq = ids.make(ids.EventSeq, seq),
        .ends_input = true,
        .event = .{ .session_registered = .{ .session = ids.make(ids.SessionId, session) } },
    };
    ring.last = seq;
}

fn appendFixtureComputer(
    state: *State,
    id: ids.ComputerId,
    comptime name: []const u8,
    st: api.ComputerState,
    mode: api.NetworkMode,
    last_cp: ?ids.CheckpointId,
    parent_comp: ?ids.ComputerId,
    parent_cp: ?ids.CheckpointId,
    op: ?ids.OperationId,
    helper_gen: u32,
    policy_epoch: u64,
    acked_epoch: u64,
) *api.ComputerRow {
    comptime if (@typeInfo(api.ComputerRow).@"struct".field_names.len != 17) {
        @compileError("update appendFixtureComputer for ComputerRow fields");
    };
    const row = &state.computers.items[state.computers.len];
    row.id = id;
    row.name = fixtureText(api.ComputerName, name);
    row.state = st;
    row.network_mode = mode;
    row.last_checkpoint = last_cp;
    row.parent_computer = parent_comp;
    row.parent_checkpoint = parent_cp;
    row.op = op;
    row.hosts.len = 0;
    row.read_hosts.len = 0;
    row.helper_gen = helper_gen;
    row.policy_epoch = policy_epoch;
    row.acked_epoch = acked_epoch;
    row.ask_unlisted = false;
    row.ask_revision = 0;
    row.services.len = 0;
    row.pause_cause = null;
    state.computers.len += 1;
    return row;
}

/// Builds, in place, a state that holds every kind of row and of which every invariant holds:
/// a running computer set up from nothing, a fork of it being started and a stopped one, two
/// secrets, one attached, a link, a port open and one being opened, and four operations under way.
pub fn fixture(state: *State) void {
    const base = ids.make(ids.ComputerId, 1);
    const starting = ids.make(ids.ComputerId, 2);
    const stopped = ids.make(ids.ComputerId, 3);
    const github = ids.make(ids.SecretId, 1);
    const npm = ids.make(ids.SecretId, 2);
    const first_checkpoint = ids.make(ids.CheckpointId, 1);
    const opening: effects.OpenPort = .{
        .port = ids.make(ids.PortId, 2),
        .computer = base,
        .guest_port = 3000,
        .host_port = limits.host_port_first + 1,
        .kind = .oneshot_callback,
        .helper_gen = 1,
    };

    state.init(ids.make(ids.HistoryId, 1));
    state.last_input = 20;
    state.awake_ns = 1000;
    state.next = .{ .session = 3, .computer = 4, .secret = 3, .link = 2, .port = 4, .operation = 5, .effect = 5, .checkpoint = 5 };

    state.sessions.appendAssumeCapacity(.{
        .id = ids.make(ids.SessionId, 1),
        .last = .{ .number = 1, .content_hash = @splat(0), .reply = .{ .refused = .invalid_state } },
        .last_input = 5,
    });
    state.sessions.appendAssumeCapacity(.{ .id = ids.make(ids.SessionId, 2), .last = null, .last_input = 7 });

    const base_row = appendFixtureComputer(state, base, "main", .running, .limited, first_checkpoint, null, null, null, 1, 3, 2);
    base_row.hosts.appendAssumeCapacity(fixtureText(api.Host, "pypi.org"));
    base_row.read_hosts.appendAssumeCapacity(fixtureText(api.Host, "pypi.org"));
    _ = appendFixtureComputer(state, starting, "fork", .starting, .limited, null, base, first_checkpoint, ids.make(ids.OperationId, 1), 1, 0, 0);
    _ = appendFixtureComputer(state, stopped, "other", .stopped, .closed, null, base, first_checkpoint, null, 0, 1, 0);

    state.secrets.appendAssumeCapacity(.{
        .id = github,
        .name = fixtureText(api.SecretName, "github"),
        .hosts = fixtureHosts(api.SecretHosts, &.{"api.github.com"}),
    });
    state.secrets.appendAssumeCapacity(.{
        .id = npm,
        .name = fixtureText(api.SecretName, "npm"),
        .hosts = fixtureHosts(api.SecretHosts, &.{"registry.npmjs.org"}),
    });
    state.secret_digests.appendAssumeCapacity(.{ .id = github, .value_digest = @splat(1) });
    state.secret_digests.appendAssumeCapacity(.{ .id = npm, .value_digest = @splat(2) });
    state.attachments.appendAssumeCapacity(.{ .secret = github, .computer = base, .env_var = fixtureText(api.EnvVar, "GITHUB_TOKEN") });

    state.links.appendAssumeCapacity(.{
        .id = ids.make(ids.LinkId, 1),
        .computer = base,
        .url = fixtureText(api.Url, "https://example.com/auth"),
        .callback_port = null,
        .requested_awake_ns = 500,
    });

    state.ports.appendAssumeCapacity(.{
        .id = ids.make(ids.PortId, 1),
        .computer = base,
        .guest_port = 8080,
        .host_port = limits.host_port_first,
        .kind = .oneshot_callback,
        .state = .open,
        .expires_awake_ns = 5000,
        .granted_by = .link,
    });
    state.ports.appendAssumeCapacity(.{
        .id = opening.port,
        .computer = opening.computer,
        .guest_port = opening.guest_port,
        .host_port = opening.host_port,
        .kind = opening.kind,
        .state = .opening,
        .expires_awake_ns = 5000,
        .granted_by = .link,
    });
    // The base computer listens on 5173, which a pre-grant of 5000 to 5199 opened, and on 9000,
    // which no pre-grant covers.
    state.ports.appendAssumeCapacity(.{
        .id = ids.make(ids.PortId, 3),
        .computer = base,
        .guest_port = 5173,
        .host_port = limits.host_port_first + 2,
        .kind = .forward,
        .state = .open,
        .expires_awake_ns = 0,
        .granted_by = .pre_grant,
    });
    state.port_grants.appendAssumeCapacity(.{ .computer = base, .first = 5000, .last = 5199 });
    state.listeners.appendAssumeCapacity(.{ .computer = base, .port = 5173, .loopback_only = true, .passed = false });
    state.listeners.appendAssumeCapacity(.{ .computer = base, .port = 9000, .loopback_only = false, .passed = false });

    state.operations.appendAssumeCapacity(.{
        .id = ids.make(ids.OperationId, 1),
        .effect = ids.make(ids.EffectId, 1),
        .work = .{ .control = .{ .control = .start, .computer = starting, .before = .stopped, .helper_gen = 1, .policy_epoch = 0, .save = null } },
    });
    state.operations.appendAssumeCapacity(.{
        .id = ids.make(ids.OperationId, 2),
        .effect = ids.make(ids.EffectId, 2),
        .work = .{ .open_port = .{ .port = opening, .port_finished = false, .helper_gen = 1 } },
    });
    state.operations.appendAssumeCapacity(.{
        .id = ids.make(ids.OperationId, 3),
        .effect = ids.make(ids.EffectId, 3),
        .work = .{ .allow_host = .{ .change = .{ .computer = base, .host = fixtureText(api.Host, "crates.io") }, .epoch = 3 } },
    });
    state.operations.appendAssumeCapacity(.{
        .id = ids.make(ids.OperationId, 4),
        .effect = ids.make(ids.EffectId, 4),
        .work = .{ .attach_secret = .{ .change = .{ .secret = npm, .computer = stopped, .env_var = fixtureText(api.EnvVar, "NPM_TOKEN") }, .epoch = 1 } },
    });

    state.failed_checkpoints.appendAssumeCapacity(ids.make(ids.CheckpointId, 2));
    for ([_]ids.ComputerId{ base, starting, stopped }) |id| {
        var mark: state_mod.ComputerMark = .init(id);
        for (state.computers.constSlice()) |*c| {
            if (c.id == id) mark.last_helper_gen = c.helper_gen;
        }
        state.computer_marks.appendAssumeCapacity(mark);
    }
    // The secret attached to the base computer, and the one being attached to the stopped one.
    state.holders.appendAssumeCapacity(.{ .secret = github, .computer = base });
    state.holders.appendAssumeCapacity(.{ .secret = npm, .computer = stopped });
    // A rule that denies on the base computer, and one line of its ask held.
    state.rules.appendAssumeCapacity(.{ .computer = base, .rule = .{
        .id = fixtureText(api.RuleId, "no-ads"),
        .action = .deny,
        .host = fixtureText(api.Host, "ads.example"),
        .method = .{},
        .path = .{},
        .reason = fixtureText(api.RuleReason, "no ads"),
    } });
    state.computers.items[0].ask_revision = 1;
    state.next_ask_line = 2;
    state.ask_lines.appendAssumeCapacity(.{
        .computer = base,
        .fingerprint = @splat(7),
        .line = 1,
        .host = fixtureText(api.Host, "unlisted.example"),
        .port = 0,
        .method = fixtureText(api.RuleMethod, "GET"),
        .path = fixtureText(api.RulePath, "/"),
        .body_sha256 = null,
        .rule_version = 3,
        .status = .held,
        .answer = null,
        .copies = 1,
        .revision = 1,
    });
    state.ask_times.appendAssumeCapacity(.{ .computer = base, .line = 1, .first_ns = 0, .last_ns = 0, .shown = true });
    // An extension installed on the base computer, its one rule there.
    state.extensions.appendAssumeCapacity(.{ .computer = base, .id = fixtureText(api.ExtensionId, "acme"), .digest = @splat(4), .enabled = true });
    state.rules.appendAssumeCapacity(.{ .computer = base, .rule = .{
        .id = fixtureText(api.RuleId, "hold-acme-delete"),
        .action = .hold,
        .host = fixtureText(api.Host, "api.acme.dev"),
        .method = .{},
        .path = .{},
        .reason = fixtureText(api.RuleReason, "Allow a delete?"),
        .tool = .{ .versioned_prefix = fixtureText(api.ToolKind, "delete_") },
        .extension = fixtureText(api.ExtensionId, "acme"),
    } });
    // A service of your Mac granted to the base computer, by its policy 2.
    state.computers.items[0].services.appendAssumeCapacity(.{ .port = 11434, .name = fixtureText(api.ServiceName, "ollama"), .grant = 2 });
    fixtureEvent(&state.ring, 1, 1);
    fixtureEvent(&state.ring, 2, 2);
}

/// Puts `fork` back to being made, by `op`, which reads `source` at `checkpoint`.
fn makeForkFrom(fork: *api.ComputerRow, op: *Operation, source: ids.ComputerId, checkpoint: ids.CheckpointId) void {
    fork.state = .setting_up;
    op.work = .{ .fork = .{ .source = source, .checkpoint = checkpoint, .fork = fork.id, .name = fork.name } };
}

/// Plants `fault` in a state `fixture` built.
pub fn plant(state: *State, fault: Planted) void {
    const nowhere = ids.make(ids.ComputerId, 99);
    const computers = state.computers.slice();
    const ports = state.ports.slice();
    const operations = state.operations.slice();
    switch (fault) {
        .id_zero => state.secrets.items[0].id = ids.make(ids.SecretId, 0),
        .two_rows_with_one_id => computers[2].id = computers[1].id,
        .id_past_its_counter => state.next.port = 2,
        .checkpoint_failed_twice => state.failed_checkpoints.appendAssumeCapacity(state.failed_checkpoints.items[0]),
        .attachment_of_no_computer => state.attachments.items[0].computer = nowhere,
        .attachment_of_no_secret => state.attachments.items[0].secret = ids.make(ids.SecretId, 99),
        .port_of_no_computer => ports[0].computer = nowhere,
        .link_of_no_computer => state.links.items[0].computer = nowhere,
        .operation_on_no_port => state.ports.len = 1,
        .operation_on_no_computer => operations[2].work.allow_host.change.computer = nowhere,
        .computer_held_by_no_operation => computers[2].op = ids.make(ids.OperationId, 99),
        .two_secrets_with_one_name => state.secrets.items[1].name = state.secrets.items[0].name,
        .two_computers_with_one_name => computers[2].name = computers[1].name,
        .host_allowed_twice => computers[0].hosts.appendAssumeCapacity(computers[0].hosts.items[0]),
        .host_read_twice => computers[0].read_hosts.appendAssumeCapacity(computers[0].read_hosts.items[0]),
        .two_secrets_under_one_variable => state.attachments.appendAssumeCapacity(.{
            .secret = state.secrets.items[1].id,
            .computer = computers[0].id,
            .env_var = state.attachments.items[0].env_var,
        }),
        .two_ports_on_one_host_port => ports[1].host_port = ports[0].host_port,
        .host_port_not_given => ports[0].host_port = 80,
        .host_search_past_the_given => state.host_port_from = limits.host_ports,
        .two_ports_on_one_guest_port => ports[1].guest_port = ports[0].guest_port,
        .held_computer_names_no_operation => computers[1].op = null,
        .computer_between_states_with_no_operation => computers[2].state = .stopping,
        .operation_on_a_computer_being_dropped => {
            // The fork is being dropped, by the operation that holds it, while a secret is
            // still being attached to it.
            computers[1].state = .dropping;
            operations[0].work.control.control = .drop;
            operations[3].work.attach_secret.change.computer = computers[1].id;
            operations[3].work.attach_secret.epoch = 0;
            computers[1].policy_epoch = 0;
        },
        .two_widenings_of_one_computer => {
            // The base computer reads a host while a host of it is being allowed.
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = .{ .read_host = .{ .change = .{ .computer = computers[0].id, .host = fixtureText(api.Host, "pypi.org") }, .epoch = 3 } },
            });
            state.next.operation = 6;
            state.next.effect = 6;
        },
        .two_operations_on_one_host => {
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = operations[2].work,
            });
            state.next.operation = 6;
            state.next.effect = 6;
        },
        .host_already_allowed => computers[0].hosts.appendAssumeCapacity(operations[2].work.allow_host.change.host),
        .host_already_read => {
            // The host being allowed is being read instead, and is read already.
            const change = operations[2].work.allow_host.change;
            operations[2].work = .{ .read_host = .{ .change = change, .epoch = 3 } };
            computers[0].read_hosts.appendAssumeCapacity(change.host);
        },
        .port_open_while_being_opened => ports[1].state = .open,
        .ring_ends_inside_an_input => state.ring.slots[checked.ringSlot(state.ring.last, events.capacity)].ends_input = false,
        .link_from_the_future => state.links.items[0].requested_awake_ns = state.awake_ns + 1,
        .counter_went_back => state.next.checkpoint -= 1,
        .fork_with_no_parent => computers[2].parent_checkpoint = null,
        .setup_with_a_parent => computers[0].parent_checkpoint = computers[1].parent_checkpoint,
        .running_computer_says_why_it_is_paused => computers[0].pause_cause = .disk_full,
        .fork_of_itself => computers[2].parent_computer = computers[2].id,
        .fork_of_a_computer_never_made => computers[2].parent_computer = nowhere,
        .two_forks_of_each_other => {
            computers[1].parent_computer = computers[2].id;
            computers[2].parent_computer = computers[1].id;
        },
        // The fork being started is being made instead, by an operation that reads another
        // computer, or another checkpoint, than the ones its row names.
        .fork_made_from_another_source => makeForkFrom(&computers[1], &operations[0], computers[2].id, checked.present(computers[1].parent_checkpoint)),
        .fork_made_from_another_checkpoint => makeForkFrom(&computers[1], &operations[0], checked.present(computers[1].parent_computer), ids.make(ids.CheckpointId, 3)),
        .restore_of_a_failed_checkpoint => {
            // The fork being started is being restored instead, to the checkpoint that failed.
            computers[1].state = .restoring;
            operations[0].work = .{ .restore = .{ .computer = computers[1].id, .checkpoint = state.failed_checkpoints.items[0], .before = .stopped, .save = .{ .checkpoint = ids.make(ids.CheckpointId, 4), .taken = true }, .helper_gen = 1 } };
        },
        .restore_of_a_checkpoint_being_made => {
            // The base computer is taking checkpoint 4, and the fork being started is being restored to it.
            const making = ids.make(ids.CheckpointId, 4);
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = .{ .create_checkpoint = .{ .computer = computers[0].id, .checkpoint = making, .label = null, .trigger = .asked } },
            });
            state.next.operation = 6;
            state.next.effect = 6;
            computers[0].op = ids.make(ids.OperationId, 5);
            computers[1].state = .restoring;
            operations[0].work = .{ .restore = .{ .computer = computers[1].id, .checkpoint = making, .before = .stopped, .save = .{ .checkpoint = ids.make(ids.CheckpointId, 3), .taken = true }, .helper_gen = 1 } };
        },
        .restore_of_its_own_save_being_taken => {
            // The fork being started is being restored instead, to the save it is still taking.
            const save = ids.make(ids.CheckpointId, 4);
            computers[1].state = .restoring;
            operations[0].work = .{ .restore = .{ .computer = computers[1].id, .checkpoint = save, .before = .stopped, .save = .{ .checkpoint = save, .taken = false }, .helper_gen = 1 } };
        },
        .acked_past_the_policy => computers[0].acked_epoch = computers[0].policy_epoch + 1,
        .narrowing_past_the_policy => state.computer_marks.items[0].last_narrowing = computers[0].policy_epoch + 1,
        .operation_of_a_policy_not_asked => operations[2].work.allow_host.epoch = computers[0].policy_epoch + 1,
        .link_of_a_stopped_computer => state.links.items[0].computer = computers[2].id,
        .port_open_on_a_stopped_computer => ports[0].computer = computers[2].id,
        .link_of_a_closed_computer => computers[0].network_mode = .closed,
        .secret_without_its_digest => state.secret_digests.len = 1,
        .computer_without_its_mark => state.computer_marks.len = 2,
        .attachment_with_no_holder => state.holders.orderedRemove(0),
        .exit_kept_of_a_computer_not_held => state.computer_marks.items[0].helper_exited = true,
        .two_operations_with_one_effect => operations[1].effect = operations[0].effect,
        .rule_listed_twice => state.rules.appendAssumeCapacity(state.rules.items[0]),
        .ask_line_never_numbered => state.next_ask_line = state.ask_lines.items[0].line,
        .two_ask_lines_of_one_request => {
            var copy = state.ask_lines.items[0];
            copy.line = state.next_ask_line;
            state.next_ask_line += 1;
            state.ask_lines.appendAssumeCapacity(copy);
            var times = state.ask_times.items[0];
            times.line = copy.line;
            state.ask_times.appendAssumeCapacity(times);
        },
        // An allow rule being added to the stopped computer is in its table before the helper
        // applied it.
        .rule_widening_already_in_force => {
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = .{ .change_rules = .{ .change = .{ .computer = computers[2].id, .edit = .{ .add = .{
                    .id = fixtureText(api.RuleId, "docs"),
                    .action = .allow,
                    .host = fixtureText(api.Host, "docs.example"),
                    .method = .{},
                    .path = .{},
                    .reason = .{},
                } } }, .epoch = computers[2].policy_epoch, .narrowing = false } },
            });
            state.next.operation = 6;
            state.next.effect = 6;
            state.rules.appendAssumeCapacity(.{ .computer = computers[2].id, .rule = state.operations.items[4].work.change_rules.change.edit.add });
        },
        .extension_installed_twice => state.extensions.appendAssumeCapacity(state.extensions.items[0]),
        .extension_rule_of_a_disabled_extension => state.extensions.items[0].enabled = false,
        .service_granted_twice => {
            var again = computers[0].services.items[0];
            again.grant = 3;
            computers[0].services.appendAssumeCapacity(again);
        },
        .grant_past_the_policy => computers[0].services.items[0].grant = computers[0].policy_epoch + 1,
        // The fork takes its source's grant, which no policy of its own made.
        .fork_with_a_grant => computers[1].services.appendAssumeCapacity(computers[0].services.items[0]),
        .service_below_1024 => computers[0].services.items[0].port = 80,
        // A grant under way on the stopped computer of a port its row holds already.
        .service_already_granted => {
            computers[2].services.appendAssumeCapacity(.{ .port = 8080, .name = fixtureText(api.ServiceName, "web"), .grant = 1 });
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = .{ .grant_service = .{ .change = .{ .computer = computers[2].id, .port = 8080, .name = fixtureText(api.ServiceName, "web") }, .epoch = computers[2].policy_epoch } },
            });
            state.next.operation = 6;
            state.next.effect = 6;
        },
        // An install under way on the stopped computer whose parts were never staged.
        .extension_change_without_its_parts => {
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = .{ .apply_extension = .{ .change = .{
                    .computer = computers[2].id,
                    .id = fixtureText(api.ExtensionId, "acme"),
                    .digest = @splat(4),
                    .action = .install,
                }, .epoch = computers[2].policy_epoch } },
            });
            state.next.operation = 6;
            state.next.effect = 6;
        },
        // An import under way that holds the stopped computer.
        .import_of_a_computer_not_running => {
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = .{ .import_files = .{ .computer = computers[2].id, .spec = .{
                    .source = fixtureText(api.Path, "/Users/me/app"),
                    .dest = fixtureText(api.GuestPath, "app"),
                    .include_ignored = false,
                    .include_env = false,
                    .https_remotes = false,
                } } },
            });
            state.next.operation = 6;
            state.next.effect = 6;
            computers[2].op = ids.make(ids.OperationId, 5);
        },
        .listener_of_a_stopped_computer => state.listeners.items[1].computer = computers[2].id,
        .listener_told_twice => state.listeners.appendAssumeCapacity(state.listeners.items[1]),
        .pre_grants_overlap => state.port_grants.appendAssumeCapacity(.{ .computer = computers[0].id, .first = 5100, .last = 5300 }),
        .open_pre_granted_port_not_covered => state.port_grants.len = 0,
        .callback_port_granted_by_you => ports[0].granted_by = .you,
        .covered_listener_without_its_port => state.ports.orderedRemove(2),
        // A port of the stopped computer whose close waits to be asked again.
        .close_waiting_on_a_stopped_computer => {
            state.ports.appendAssumeCapacity(.{
                .id = ids.make(ids.PortId, 4),
                .computer = computers[2].id,
                .guest_port = 7000,
                .host_port = limits.host_port_first + 3,
                .kind = .forward,
                .state = .closing,
                .expires_awake_ns = 0,
                .granted_by = .you,
            });
            state.next.port = 5;
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = .{ .close_port = .{ .port = ids.make(ids.PortId, 4), .computer = computers[2].id, .port_finished = false, .helper_gen = 0, .must = true, .retry = .{ .tries = 1, .wait_until = 2000 } } },
            });
            state.next.operation = 6;
            state.next.effect = 6;
        },
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// What the simulator does after every step: the state holds, and nothing went back.
fn checkAfter(before: *const Marks, state: *const State) InvariantError!void {
    try checkState(state);
    try checkFollows(before, state);
}

test "the fixture holds, and so does what a client sees of it" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    fixture(state);
    try checkState(state);
    try checkFollows(&marksOf(state), state);
    const view = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(view);
    view.fill(state);
    try checkProjection(view);
    // A new history holds too, with every table empty.
    state.init(ids.make(ids.HistoryId, 2));
    try checkState(state);
    view.fill(state);
    try checkProjection(view);

    // B2 & B3: non-callback host_port == guest_port, callback below grant_port_min, and grant below grant_port_min are refused.
    fixture(state);
    state.ports.items[2].host_port = state.ports.items[2].guest_port;
    try testing.expectError(error.HostPortOutOfRange, checkState(state));
    fixture(state);
    state.ports.items[0].guest_port = 80;
    state.ports.items[0].host_port = 80;
    try testing.expectError(error.HostPortOutOfRange, checkState(state));
    fixture(state);
    state.port_grants.items[0].first = api.grant_port_min - 1;
    try testing.expectError(error.GrantWrong, checkState(state));
}

test "every planted violation is caught, by its name" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    fixture(state);
    const before = marksOf(state);
    for (std.enums.values(Planted)) |fault| {
        fixture(state);
        plant(state, fault);
        testing.expectError(caughtAs(fault), checkAfter(&before, state)) catch |err| {
            std.debug.print("planted {s}\n", .{@tagName(fault)});
            return err;
        };
    }
}

test "every failure of the checks has a violation planted for it" {
    for (@typeInfo(InvariantError).error_set.error_names.?) |name| {
        var planted = false;
        for (std.enums.values(Planted)) |fault| {
            if (std.mem.eql(u8, @errorName(caughtAs(fault)), name)) planted = true;
        }
        if (!planted) {
            std.debug.print("no violation is planted for {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "what a client sees is held to the same: every violation planted in it is caught" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    fixture(state);
    const base = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(base);
    base.fill(state);
    const view = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(view);
    const Fault = enum { id_zero, two_rows_with_one_id, attachment_of_no_computer, computer_names_no_operation, fork_of_itself, two_forks_of_each_other, fork_with_no_parent, two_ports_on_one_host_port, held_computer_names_no_operation, held_computer_in_another_state, operation_on_a_computer_being_dropped };
    for (std.enums.values(Fault)) |fault| {
        view.copyFrom(base);
        const expected: InvariantError = switch (fault) {
            .id_zero => blk: {
                view.links.items[0].id = ids.make(ids.LinkId, 0);
                break :blk error.IdZero;
            },
            .two_rows_with_one_id => blk: {
                view.operations.items[1].id = view.operations.items[0].id;
                break :blk error.IdsOutOfOrder;
            },
            .attachment_of_no_computer => blk: {
                view.attachments.items[0].computer = ids.make(ids.ComputerId, 99);
                break :blk error.RowMissing;
            },
            .computer_names_no_operation => blk: {
                view.computers.items[2].op = ids.make(ids.OperationId, 99);
                break :blk error.RowMissing;
            },
            .fork_of_itself => blk: {
                view.computers.items[2].parent_computer = view.computers.items[2].id;
                break :blk error.ParentCheckpointWrong;
            },
            .two_forks_of_each_other => blk: {
                view.computers.items[1].parent_computer = view.computers.items[2].id;
                view.computers.items[2].parent_computer = view.computers.items[1].id;
                break :blk error.ParentCheckpointWrong;
            },
            .fork_with_no_parent => blk: {
                view.computers.items[2].parent_checkpoint = null;
                break :blk error.ParentCheckpointWrong;
            },
            .two_ports_on_one_host_port => blk: {
                view.ports.items[1].host_port = view.ports.items[0].host_port;
                break :blk error.HostPortNotUnique;
            },
            .held_computer_names_no_operation => blk: {
                view.computers.items[1].op = null;
                break :blk error.ComputerHeldWrongly;
            },
            .held_computer_in_another_state => blk: {
                view.computers.items[1].state = .stopping;
                break :blk error.ComputerHeldWrongly;
            },
            .operation_on_a_computer_being_dropped => blk: {
                view.computers.items[1].state = .dropping;
                view.operations.items[0].kind = .drop;
                view.operations.items[3].computer = view.computers.items[1].id;
                break :blk error.OperationRacesSetupOrDrop;
            },
        };
        testing.expectError(expected, checkProjection(view)) catch |err| {
            std.debug.print("planted in the view: {s}\n", .{@tagName(fault)});
            return err;
        };
    }
}

test "an operation holds its computer exactly when its kind says so" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    fixture(state);
    for (state.operations.constSlice()) |*op| {
        try testing.expectEqual(state_mod.holdsComputer(op.kind()), op.holds() != null);
    }
}
