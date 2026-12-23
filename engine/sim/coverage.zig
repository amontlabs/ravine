//! What a run of the simulator met (`Coverage`), and the gate that fails a run that never met
//! something it tracks (`every-check-runs`): a check that never meets its case checks nothing.
//!
//! Every list of buckets is made from a type of the protocol or of the core: the calls, the ways
//! a call is accepted, the named failures, the events, the effects, the work of an operation, the
//! cells of `moves.table`, the faults of the fault model, the laws. A case added to one of those
//! types is a new bucket, and the gate fails until a history meets it.

const std = @import("std");
const engine = @import("engine");
const laws = @import("laws.zig");
const actions = @import("actions.zig");
const reads_of_the_core = @import("reads.zig");

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const limits = core.limits;
const moves = core.moves;

/// A mutating call, by group and action: the core's own list of them.
pub const CallKind = std.meta.Tag(input.Call);

comptime {
    // The core's list of calls is the protocol's: one for each action of each group of
    // `api.MutationCall`, under the same name.
    @setEvalBranchQuota(100_000);
    var actions_of_the_protocol: usize = 0;
    const groups = @typeInfo(api.MutationCall).@"union";
    for (groups.field_names, groups.field_types) |group, Group| {
        for (@typeInfo(Group).@"union".field_names) |action| {
            actions_of_the_protocol += 1;
            if (!@hasField(input.Call, group ++ "_" ++ action)) @compileError("the core has no call `" ++ group ++ "_" ++ action ++ "`");
        }
    }
    if (actions_of_the_protocol != @typeInfo(input.Call).@"union".field_names.len) @compileError("the core has a call the protocol does not");
}

/// The reads the core's tables answer, one for each such action of each group of `api.ReadCall`
/// (`reads.answeredBy`). A read the loop alone answers has no bucket: the core's simulator
/// checks nothing of it, so it counts nothing for it.
pub const reads = struct {
    /// Whether the core's tables answer the action `action` of the group `Group`.
    fn ofTheCore(comptime group: []const u8, comptime Group: type, comptime action: []const u8) bool {
        // Only the kind of the read is read: what it asks for is left undefined.
        const call: api.ReadCall = @unionInit(api.ReadCall, group, @unionInit(Group, action, undefined));
        return switch (reads_of_the_core.answeredBy(&call)) {
            .core => true,
            .server_only => false,
        };
    }

    pub const count = blk: {
        var n: usize = 0;
        const groups = @typeInfo(api.ReadCall).@"union";
        for (groups.field_names, groups.field_types) |group, Group| {
            for (@typeInfo(Group).@"union".field_names) |action| {
                if (ofTheCore(group, Group, action)) n += 1;
            }
        }
        break :blk n;
    };

    pub const names: [count][]const u8 = blk: {
        var out: [count][]const u8 = undefined;
        var n: usize = 0;
        const groups = @typeInfo(api.ReadCall).@"union";
        for (groups.field_names, groups.field_types) |group, Group| {
            for (@typeInfo(Group).@"union".field_names) |action| {
                if (!ofTheCore(group, Group, action)) continue;
                out[n] = group ++ "." ++ action;
                n += 1;
            }
        }
        break :blk out;
    };

    /// The position of `call` in `names`, or null when the loop alone answers it.
    pub fn indexOf(call: *const api.ReadCall) ?usize {
        const groups = @typeInfo(api.ReadCall).@"union";
        comptime var base: usize = 0;
        inline for (groups.field_names, groups.field_types) |group, Group| {
            const u = @typeInfo(Group).@"union";
            const in_group = std.meta.activeTag(call.*) == @field(groups.tag_type.?, group);
            inline for (u.field_names) |action| {
                const of_the_core = comptime ofTheCore(group, Group, action);
                if (in_group and std.meta.activeTag(@field(call.*, group)) == @field(u.tag_type.?, action)) {
                    return if (of_the_core) base else null;
                }
                if (of_the_core) base += 1;
            }
        }
        // A tag is always one of the union's fields.
        return null;
    }
};

/// What only a table that fills, a ring that wraps or a history that goes back makes happen.
pub const Stress = enum {
    /// A call was refused for room.
    table_full,
    /// A client's next event had left the ring.
    ring_wrapped,
    /// A register pushed the session used longest ago out.
    session_evicted,
    /// The clock expired a link.
    link_expired,
    /// A checkpoint was taken of a computer that had gone back to an older one: its parent is
    /// the one restored.
    checkpoint_after_restore,
    /// A drop went on without the checkpoint it takes first, which could not be taken.
    drop_without_its_checkpoint,
    /// A fork's first checkpoint: its parent is the one the fork was made from.
    fork_first_checkpoint,
    /// A fork was made of an open computer that a rule denies or holds something: the fork takes
    /// none of its rules.
    open_computer_with_a_rule_forked,
    /// A setup's copy-in went on, through its start, to its import.
    copy_in_imported,
    /// A setup's copy-in ended failed before its import: its setup or its start failed, or the
    /// start left the computer not running.
    copy_in_failed,
    /// A call on a computer an import holds was refused as under way.
    refused_while_importing,
    /// The helper a restore's swap launches was seen gone before the swap was answered.
    swap_helper_exited,
    /// A narrowing took in the rule an Allow & add was adding, by what narrowed: each asks it of
    /// a path of its own.
    add_carried_by_a_mode,
    add_carried_by_a_host,
    add_carried_by_a_read,
    add_carried_by_a_service,
    add_carried_by_a_rule,
    add_carried_by_an_answer,
    add_carried_by_a_disable,
    /// An extension was disabled that holds a tool and allows another on one host.
    disabled_with_a_weaker_rule,
    /// A copy of a request joined a line not answered yet that another rule holds, or none: the
    /// line keeps what held it first.
    joined_under_another_rule,
};

/// What `t`'s call narrowed when it took in the rule of an Allow & add on its way.
fn carriedAnAdd(t: *const laws.Transition) ?Stress {
    const r = laws.carriedOut(t) orelse return null;
    const computer: ids.ComputerId, const by: Stress = switch (r.call) {
        .network_set_mode => |a| .{ a.computer, .add_carried_by_a_mode },
        .network_revoke_host => |*a| .{ a.computer, .add_carried_by_a_host },
        .network_unread_host => |*a| .{ a.computer, .add_carried_by_a_read },
        .network_revoke_service => |*a| .{ a.computer, .add_carried_by_a_service },
        .network_add_rule => |*a| .{ a.computer, .add_carried_by_a_rule },
        .network_remove_rule => |*a| .{ a.computer, .add_carried_by_a_rule },
        .network_ask_unlisted => |a| .{ a.computer, .add_carried_by_a_rule },
        .network_answer_ask => |*a| .{ a.computer, .add_carried_by_an_answer },
        .extensions_disable => |*a| .{ a.computer, .add_carried_by_a_disable },
        else => return null,
    };
    for (t.before.operations.constSlice()) |*was| {
        if (laws.carriedRule(t.before, computer, was) == null) continue;
        const now = laws.rowOf(&t.after.operations, was.id) orelse continue;
        switch (now.work) {
            .change_rules => |*w| if (w.narrowing) return by,
            else => {},
        }
    }
    return null;
}

/// Whether `t`'s call disables an extension that holds a tool on a host where it allows another.
fn disabledWithAWeakerRule(t: *const laws.Transition) bool {
    const r = laws.carriedOut(t) orelse return false;
    const a = switch (r.call) {
        .extensions_disable => |*a| a,
        else => return false,
    };
    if (t.after.operations.len == t.before.operations.len) return false;
    for (t.before.rules.constSlice()) |*held| {
        if (held.computer != a.computer or !held.rule.extension.eql(&a.id) or held.rule.action != .hold) continue;
        for (t.before.rules.constSlice()) |*left| {
            if (left.computer == a.computer and left.rule.extension.eql(&a.id) and left.rule.action == .allow and left.rule.host.eql(&held.rule.host)) return true;
        }
    }
    return false;
}

/// Whether `t` told of a request that joined an open line which shows another rule, or none.
fn joinedUnderAnotherRule(t: *const laws.Transition) bool {
    const h = switch (t.input.*) {
        .observation => |*o| switch (o.*) {
            .held => |*h| h,
            else => return false,
        },
        else => return false,
    };
    const c = laws.rowOf(&t.before.computers, h.computer) orelse return false;
    if (c.helper_gen != h.helper_gen or !core.moves.listens(c.state)) return false;
    for (t.before.ask_lines.constSlice()) |*was| {
        if (was.computer != h.computer or !std.mem.eql(u8, &was.fingerprint, &h.fingerprint) or was.rule.eql(&h.rule)) continue;
        switch (was.status) {
            .held, .not_answered => {},
            .answered => continue,
        }
        // The same line is still open: the copy joined it.
        for (t.after.ask_lines.constSlice()) |*now| {
            if (now.computer == was.computer and now.line == was.line) return true;
        }
    }
    return false;
}

/// Whether `t` is the exit of a helper a restore's swap launches, kept until the swap is answered.
fn swapHelperExited(t: *const laws.Transition) bool {
    for (t.before.computer_marks.constSlice(), t.after.computer_marks.constSlice()) |*was, *now| {
        if (was.id == now.id and !was.swap_exited and now.swap_exited) return true;
    }
    return false;
}

/// How a call ended.
pub const Answered = enum { accepted, refused };

pub const Coverage = struct {
    steps: u64 = 0,
    /// Inputs the core took and that stayed: one lost in a stop of the engine is not counted.
    inputs: u64 = 0,
    calls: std.EnumArray(CallKind, std.EnumArray(Answered, u64)) = .initFill(.initFill(0)),
    accepted: std.EnumArray(std.meta.Tag(api.Accepted), u64) = .initFill(0),
    /// Replies that refused, by failure.
    refused: std.EnumArray(api.ErrorCode, u64) = .initFill(0),
    /// Operations that ended failed, by failure.
    failed: std.EnumArray(api.ErrorCode, u64) = .initFill(0),
    /// Inputs validation refused, by failure.
    invalid: std.EnumArray(api.ErrorCode, u64) = .initFill(0),
    malformed: std.EnumArray(actions.Malformed, u64) = .initFill(0),
    events: std.EnumArray(std.meta.Tag(api.Event), u64) = .initFill(0),
    effects: std.EnumArray(std.meta.Tag(core.Effect), u64) = .initFill(0),
    /// Operations that ended, by what they did and how their driver answered.
    works: std.EnumArray(std.meta.Tag(core.Work), std.EnumArray(moves.Outcome, u64)) = .initFill(.initFill(0)),
    failures: std.EnumArray(core.effects.DriverFailure, u64) = .initFill(0),
    cells: std.EnumArray(moves.Control, std.EnumArray(laws.Origin, std.EnumArray(api.ComputerState, std.EnumArray(laws.Met, u64)))) = .initFill(.initFill(.initFill(.initFill(0)))),
    stress: std.EnumArray(Stress, u64) = .initFill(0),
    faults: std.EnumArray(actions.Fault, u64) = .initFill(0),
    reads: [reads.count]u64 = @splat(0),
    /// How many times each law was checked.
    laws: laws.Counts = .initFill(0),
    /// The computers whose checkpoint was reached by a restore, so the next one taken of them
    /// descends from an older one.
    restored: api.List(ids.ComputerId, limits.computers) = .{},

    pub fn fault(cov: *Coverage, kind: actions.Fault) void {
        cov.faults.getPtr(kind).* += 1;
    }

    pub fn met(cov: *Coverage, what: Stress) void {
        cov.stress.getPtr(what).* += 1;
    }

    pub fn checked(cov: *Coverage, law: laws.Law) void {
        cov.laws.getPtr(law).* += 1;
    }

    /// A new history holds none of the computers of the one before.
    pub fn newHistory(cov: *Coverage) void {
        cov.restored.len = 0;
    }

    fn forgetRestored(cov: *Coverage, computer: ids.ComputerId) bool {
        for (cov.restored.constSlice(), 0..) |id, i| {
            if (id == computer) {
                cov.restored.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    /// Whether `computer` is open and a rule of it denies or holds something.
    fn openedAndNarrowed(before: *const laws.Before, computer: ids.ComputerId) bool {
        const c = laws.rowOf(&before.computers, computer) orelse return false;
        if (c.network_mode != .open) return false;
        for (before.rules.constSlice()) |*r| {
            if (r.computer == computer and r.rule.action != .allow) return true;
        }
        return false;
    }

    /// Counts what one transition of the core met.
    pub fn record(cov: *Coverage, t: *const laws.Transition) void {
        cov.inputs += 1;
        if (carriedAnAdd(t)) |by| cov.met(by);
        if (disabledWithAWeakerRule(t)) cov.met(.disabled_with_a_weaker_rule);
        switch (t.input.*) {
            .observation => {
                if (swapHelperExited(t)) cov.met(.swap_helper_exited);
                if (joinedUnderAnotherRule(t)) cov.met(.joined_under_another_rule);
            },
            .register, .request, .driver, .clock, .extension_part => {},
        }
        if (t.out.answer) |*answer| {
            switch (answer.*) {
                .registered => {},
                .reply => |*reply| {
                    const how: Answered = switch (reply.*) {
                        .accepted => |*a| blk: {
                            cov.accepted.getPtr(std.meta.activeTag(a.*)).* += 1;
                            break :blk .accepted;
                        },
                        .refused => |code| blk: {
                            cov.refused.getPtr(code).* += 1;
                            switch (code) {
                                .table_full => {
                                    cov.met(.table_full);
                                    cov.fault(.table_full);
                                },
                                .operation_under_way => if (laws.speaksOf(.import_holds_its_computer, t) and laws.requestOf(t) != null) cov.met(.refused_while_importing),
                                .engine_unreachable, .version_unsupported, .unauthenticated, .invalid_input, .session_evicted, .number_too_low, .changed_since_shown, .unknown_extension, .shipped_with_ravine, .extension_enabled, .manifest_refused, .already_imported, .extension_installed, .extension_not_installed, .rule_id_taken, .port_grant_overlaps, .unknown_port_grant => {},
                                .content_differs, .source_full, .record_behind, .outcome_unknown, .not_allowed => {},
                                .disk_too_small, .unknown_computer, .invalid_state => {},
                                .computer_running, .invalid_host, .duplicate_secret_name, .empty_hosts, .unknown_secret => {},
                                .unknown_checkpoint, .unknown_link, .port_busy, .expired, .unknown_port, .not_supported_in_mvp => {},
                                .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .driver_failed => {},
                                .unknown_panel, .panel_refused, .invalid_port, .service_granted, .unknown_service, .once_only => {},
                                .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import => {},
                            }
                            break :blk .refused;
                        },
                    };
                    switch (t.input.*) {
                        // A call the core carried out: its session took it as its next number.
                        .request => |*r| if (t.out.changed) {
                            cov.calls.getPtr(std.meta.activeTag(r.call)).getPtr(how).* += 1;
                        },
                        .register, .driver, .observation, .clock, .extension_part => {},
                    }
                },
            }
        }
        for (t.out.effects.constSlice()) |*row| cov.effects.getPtr(std.meta.activeTag(row.effect)).* += 1;
        if (laws.cellMet(t)) |cell| cov.cells.getPtr(cell.control).getPtr(cell.origin).getPtr(cell.state).getPtr(cell.met).* += 1;

        const ended: ?*const core.Operation = switch (t.input.*) {
            .driver => |d| blk: {
                for (t.before.operations.constSlice()) |*op| {
                    if (op.effect == d.effect and op.id == d.op) {
                        const outcome: moves.Outcome = switch (d.outcome) {
                            .ok => .done,
                            .failed => |failure| failed: {
                                cov.failures.getPtr(failure).* += 1;
                                break :failed .failed;
                            },
                            .gave_up => .gave_up,
                        };
                        cov.works.getPtr(std.meta.activeTag(op.work)).getPtr(outcome).* += 1;
                        if (laws.unsavedDrop(op, d.outcome) != null) cov.met(.drop_without_its_checkpoint);
                        break :blk op;
                    }
                }
                break :blk null;
            },
            .register, .request, .observation, .clock, .extension_part => null,
        };

        if (t.out.events) |range| {
            var seq = range.first;
            while (seq <= range.last) : (seq += 1) {
                const record_of_it = t.after.ring.get(seq) orelse break;
                cov.events.getPtr(std.meta.activeTag(record_of_it.event)).* += 1;
                switch (record_of_it.event) {
                    .session_evicted => {
                        cov.met(.session_evicted);
                        cov.fault(.sessions_full);
                    },
                    .link_resolved => |e| switch (e.outcome) {
                        .expired => switch (t.input.*) {
                            .clock => cov.met(.link_expired),
                            .observation => cov.fault(.links_full),
                            .register, .request, .driver, .extension_part => {},
                        },
                        .approved, .denied, .cancelled => {},
                    },
                    .operation_finished => |e| switch (e.outcome) {
                        .done => {},
                        .failed => |code| cov.failed.getPtr(code).* += 1,
                    },
                    .computer_dropped => |e| _ = cov.forgetRestored(e.computer),
                    .computer_checkpoint => |e| {
                        const op = ended orelse continue;
                        switch (op.work) {
                            .restore => {
                                _ = cov.forgetRestored(e.computer);
                                cov.restored.append(e.computer) catch |err| switch (err) {
                                    // One entry for each computer the state holds.
                                    error.Full => {},
                                };
                            },
                            .create_checkpoint => {
                                if (cov.forgetRestored(e.computer)) cov.met(.checkpoint_after_restore);
                                for (t.before.computers.constSlice()) |*was| {
                                    if (was.id == e.computer and was.last_checkpoint == null and was.parent_checkpoint != null) cov.met(.fork_first_checkpoint);
                                }
                            },
                            .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
                            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                        }
                    },
                    .computer_added => |*e| if (e.parent_computer) |source| {
                        if (openedAndNarrowed(t.before, source)) cov.met(.open_computer_with_a_rule_forked);
                    },
                    .session_registered, .call_refused, .computer_state, .network_mode => {},
                    .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
                    .operation_started => |e| switch (e.kind) {
                        .import_files => switch (t.input.*) {
                            .driver => cov.met(.copy_in_imported),
                            .register, .request, .observation, .clock, .extension_part => {},
                        },
                        else => {},
                    },
                    .files_imported => {
                        const op = ended orelse continue;
                        switch (op.work) {
                            .setup, .control => cov.met(.copy_in_failed),
                            else => {},
                        }
                    },
                    .secret_deleted, .link_requested, .port_opening, .port_state, .port_closed => {},
                    .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
                }
            }
        }
    }

    /// Adds what another run met.
    pub fn add(total: *Coverage, more: *Coverage) void {
        var walk_total: Walk = .{ .cov = total };
        var walk_more: Walk = .{ .cov = more };
        while (walk_total.next()) |into| {
            const from = walk_more.next() orelse return;
            into.hits.* += from.hits.*;
        }
        total.steps += more.steps;
        total.inputs += more.inputs;
    }

    /// The buckets the gate tracks that no history met.
    pub fn holes(cov: *Coverage) Holes {
        var out: Holes = .{};
        var walk: Walk = .{ .cov = cov };
        while (walk.next()) |bucket| {
            if (!bucket.tracked) continue;
            out.tracked += 1;
            if (bucket.hits.* != 0) continue;
            if (out.first == null) out.first = bucket.name;
            out.count += 1;
        }
        return out;
    }

    /// Prints every tracked bucket no history met.
    pub fn printHoles(cov: *Coverage) void {
        var walk: Walk = .{ .cov = cov };
        while (walk.next()) |bucket| {
            if (bucket.tracked and bucket.hits.* == 0) std.debug.print("  never met: {s}\n", .{bucket.name.slice()});
        }
    }

    /// Prints, for each list of buckets, how many the gate tracks, their hits and the fewest
    /// hits among them.
    pub fn printSummary(cov: *Coverage) void {
        for (std.enums.values(Family)) |family| {
            var tracked: usize = 0;
            var fewest: u64 = std.math.maxInt(u64);
            var total: u64 = 0;
            var i: usize = 0;
            while (bucketAt(cov, family, i)) |bucket| : (i += 1) {
                if (!bucket.tracked) continue;
                tracked += 1;
                fewest = @min(fewest, bucket.hits.*);
                total += bucket.hits.*;
            }
            std.debug.print("  {s}: {d} buckets, {d} hits, fewest {d}\n", .{ familyName(family), tracked, total, if (tracked == 0) 0 else fewest });
        }
    }

    /// How many buckets of `family` the gate tracks.
    pub fn trackedIn(cov: *Coverage, family: Family) usize {
        var count: usize = 0;
        var i: usize = 0;
        while (bucketAt(cov, family, i)) |bucket| : (i += 1) {
            if (bucket.tracked) count += 1;
        }
        return count;
    }
};

pub const Name = struct {
    bytes: [96]u8 = undefined,
    len: usize = 0,

    pub fn slice(name: *const Name) []const u8 {
        return name.bytes[0..name.len];
    }

    fn of(comptime format: []const u8, args: anytype) Name {
        var name: Name = .{};
        const written = std.fmt.bufPrint(&name.bytes, format, args) catch |err| switch (err) {
            // A name that does not fit is cut.
            error.NoSpaceLeft => name.bytes[0..],
        };
        name.len = written.len;
        return name;
    }
};

pub const Holes = struct {
    /// How many buckets the gate tracks.
    tracked: usize = 0,
    /// How many of them no history met.
    count: usize = 0,
    first: ?Name = null,
};

/// The lists of buckets.
pub const Family = enum {
    calls,
    accepted,
    refused,
    failed,
    invalid,
    malformed,
    events,
    effects,
    works,
    failures,
    cells,
    stress,
    faults,
    reads,
    laws,
};

fn familyName(family: Family) []const u8 {
    return switch (family) {
        .calls => "calls accepted and refused",
        .accepted => "ways a call is accepted",
        .refused => "failures a call is refused with",
        .failed => "failures an operation ends with",
        .invalid => "failures validation refuses with",
        .malformed => "malformed inputs",
        .events => "events",
        .effects => "effects",
        .works => "work ended done and failed",
        .failures => "driver failures",
        .cells => "cells of the moves table",
        .stress => "stress",
        .faults => "faults",
        .reads => "reads",
        .laws => "laws checked",
    };
}

pub const Bucket = struct {
    family: Family,
    name: Name,
    hits: *u64,
    /// Whether the gate fails when no history met it.
    tracked: bool,
};

/// Walks every bucket, family by family.
const Walk = struct {
    cov: *Coverage,
    family: usize = 0,
    index: usize = 0,

    fn next(w: *Walk) ?Bucket {
        const all = std.enums.values(Family);
        while (w.family < all.len) {
            if (bucketAt(w.cov, all[w.family], w.index)) |bucket| {
                w.index += 1;
                return bucket;
            }
            w.family += 1;
            w.index = 0;
        }
        return null;
    }
};

/// The bucket at `i` of `family`, or null past its last.
pub fn bucketAt(cov: *Coverage, family: Family, i: usize) ?Bucket {
    switch (family) {
        .calls => {
            const kinds = std.enums.values(CallKind);
            const hows = std.enums.values(Answered);
            if (i >= kinds.len * hows.len) return null;
            const kind = kinds[i / hows.len];
            const how = hows[i % hows.len];
            return .{ .family = family, .name = .of("{s} {s}", .{ @tagName(kind), @tagName(how) }), .hits = cov.calls.getPtr(kind).getPtr(how), .tracked = true };
        },
        .accepted => {
            const tags = std.enums.values(std.meta.Tag(api.Accepted));
            if (i >= tags.len) return null;
            const tag = tags[i];
            return .{ .family = family, .name = .of("{s}", .{@tagName(tag)}), .hits = cov.accepted.getPtr(tag), .tracked = tag != .port };
        },
        .refused => return namedFailure(family, &cov.refused, i),
        .failed => return namedFailure(family, &cov.failed, i),
        .invalid => return namedFailure(family, &cov.invalid, i),
        .malformed => return plain(family, &cov.malformed, i),
        .events => return plain(family, &cov.events, i),
        .effects => return plain(family, &cov.effects, i),
        .works => {
            const works = std.enums.values(std.meta.Tag(core.Work));
            const outcomes = std.enums.values(moves.Outcome);
            if (i >= works.len * outcomes.len) return null;
            const work = works[i / outcomes.len];
            const outcome = outcomes[i % outcomes.len];
            // Manual `ports.open` work waits for `ports-reached-from-your-mac` after MVP (B13).
            return .{ .family = family, .name = .of("{s} {s}", .{ @tagName(work), @tagName(outcome) }), .hits = cov.works.getPtr(work).getPtr(outcome), .tracked = work != .open_port };
        },
        .failures => return plain(family, &cov.failures, i),
        .cells => {
            const controls = std.enums.values(moves.Control);
            const origins = std.enums.values(laws.Origin);
            const states = std.enums.values(api.ComputerState);
            const mets = std.enums.values(laws.Met);
            if (i >= controls.len * origins.len * states.len * mets.len) return null;
            const cell: laws.Cell = .{
                .control = controls[i / (origins.len * states.len * mets.len)],
                .origin = origins[i / (states.len * mets.len) % origins.len],
                .state = states[i / mets.len % states.len],
                .met = mets[i % mets.len],
            };
            return .{
                .family = family,
                .name = .of("{s} of a computer {s} that is {s}: {s}", .{ @tagName(cell.control), @tagName(cell.origin), @tagName(cell.state), @tagName(cell.met) }),
                .hits = cov.cells.getPtr(cell.control).getPtr(cell.origin).getPtr(cell.state).getPtr(cell.met),
                .tracked = laws.cellCanBeMet(cell),
            };
        },
        .stress => return plain(family, &cov.stress, i),
        .faults => return plain(family, &cov.faults, i),
        .reads => {
            if (i >= reads.count) return null;
            return .{ .family = family, .name = .of("{s}", .{reads.names[i]}), .hits = &cov.reads[i], .tracked = true };
        },
        .laws => return plain(family, &cov.laws, i),
    }
}

fn plain(family: Family, array: anytype, i: usize) ?Bucket {
    const keys = std.enums.values(@TypeOf(array.*).Key);
    if (i >= keys.len) return null;
    return .{ .family = family, .name = .of("{s}", .{@tagName(keys[i])}), .hits = array.getPtr(keys[i]), .tracked = true };
}

/// A named failure, tracked when `laws.reach` says the family's giver gives it.
fn namedFailure(family: Family, array: *std.EnumArray(api.ErrorCode, u64), i: usize) ?Bucket {
    const codes = std.enums.values(api.ErrorCode);
    if (i >= codes.len) return null;
    const r = laws.reach.get(codes[i]);
    return .{
        .family = family,
        .name = .of("{s}", .{@tagName(codes[i])}),
        .hits = array.getPtr(codes[i]),
        .tracked = switch (family) {
            .refused => r.reply,
            .failed => r.operation,
            .invalid => r.validation,
            .calls, .accepted, .malformed, .events, .effects, .works, .failures, .cells, .stress, .faults, .reads, .laws => false,
        },
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// Meets every bucket once.
fn meetAll(cov: *Coverage) void {
    var walk: Walk = .{ .cov = cov };
    while (walk.next()) |bucket| bucket.hits.* += 1;
}

test "the gate fails on one bucket no history met, and names it" {
    var cov: Coverage = .{};
    // A run that met nothing has every tracked bucket as a hole.
    const empty = cov.holes();
    try testing.expect(empty.tracked > 150);
    try testing.expectEqual(empty.tracked, empty.count);

    meetAll(&cov);
    try testing.expectEqual(@as(usize, 0), cov.holes().count);

    // Planted: one bucket of each list is left at 0. The gate fails and names it.
    const planted = [_]struct { hits: *u64, name: []const u8 }{
        .{ .hits = cov.calls.getPtr(.ports_close).getPtr(.refused), .name = "ports_close refused" },
        .{ .hits = cov.accepted.getPtr(.link_callback), .name = "link_callback" },
        .{ .hits = cov.refused.getPtr(.expired), .name = "expired" },
        .{ .hits = cov.failed.getPtr(.disk_too_small), .name = "disk_too_small" },
        .{ .hits = cov.invalid.getPtr(.invalid_host), .name = "invalid_host" },
        .{ .hits = cov.malformed.getPtr(.wrong_checksum), .name = "wrong_checksum" },
        .{ .hits = cov.effects.getPtr(.open_port), .name = "open_port" },
        .{ .hits = cov.events.getPtr(.host_revoked), .name = "host_revoked" },
        .{ .hits = cov.works.getPtr(.restore).getPtr(.failed), .name = "restore failed" },
        .{ .hits = cov.failures.getPtr(.port_busy), .name = "port_busy" },
        .{ .hits = cov.cells.getPtr(.drop).getPtr(.set_up).getPtr(.running).getPtr(.refused), .name = "drop of a computer set_up that is running: refused" },
        .{ .hits = cov.stress.getPtr(.checkpoint_after_restore), .name = "checkpoint_after_restore" },
        .{ .hits = cov.faults.getPtr(.write_torn), .name = "write_torn" },
        .{ .hits = &cov.reads[reads.count - 1], .name = reads.names[reads.count - 1] },
        .{ .hits = cov.laws.getPtr(.clients_catch_up), .name = "clients_catch_up" },
    };
    try testing.expectEqual(std.enums.values(Family).len, planted.len);
    for (planted) |hole| {
        hole.hits.* = 0;
        const found = cov.holes();
        try testing.expectEqual(@as(usize, 1), found.count);
        try testing.expectEqualStrings(hole.name, found.first.?.slice());
        hole.hits.* = 1;
    }
    try testing.expectEqual(@as(usize, 0), cov.holes().count);
}

test "a bucket no history can meet is not tracked" {
    var cov: Coverage = .{};
    meetAll(&cov);
    // A failure the core never refuses a call with, and a cell the core never reads.
    cov.refused.getPtr(.engine_unreachable).* = 0;
    cov.failed.getPtr(.unknown_link).* = 0;
    cov.cells.getPtr(.start).getPtr(.forked).getPtr(.setting_up).getPtr(.refused).* = 0;
    cov.cells.getPtr(.start).getPtr(.forked).getPtr(.stopped).getPtr(.refused).* = 0;
    try testing.expectEqual(@as(usize, 0), cov.holes().count);
    // 68 cells of the table can be met: every control of a settled computer, set up or forked,
    // refused, or moving and then done, failed or given up. A computer being made or dropped,
    // or held by an operation, is refused before the table is read.
    try testing.expectEqual(@as(usize, 68), cov.trackedIn(.cells));
    try testing.expect(laws.cellCanBeMet(.{ .control = .drop, .origin = .set_up, .state = .stopped, .met = .done }));
    try testing.expect(!laws.cellCanBeMet(.{ .control = .drop, .origin = .set_up, .state = .setting_up, .met = .refused }));
    try testing.expect(!laws.cellCanBeMet(.{ .control = .drop, .origin = .forked, .state = .dropping, .met = .refused }));
}

test "two runs add up" {
    var a: Coverage = .{};
    var b: Coverage = .{};
    meetAll(&a);
    meetAll(&b);
    b.steps = 5;
    a.add(&b);
    try testing.expectEqual(@as(u64, 2), a.events.get(.port_closed));
    try testing.expectEqual(@as(u64, 2), a.laws.get(.links_resolve_once));
    try testing.expectEqual(@as(u64, 5), a.steps);
}

test "every read the core's tables answer has its bucket, and no read the loop alone answers has one" {
    try testing.expectEqual(@as(usize, 9), reads.count);
    try testing.expectEqual(@as(?usize, 0), reads.indexOf(&.{ .engine = .status }));
    try testing.expectEqualStrings("computers.get", reads.names[reads.indexOf(&.{ .computers = .{ .get = .{ .computer = ids.make(ids.ComputerId, 1) } } }).?]);
    try testing.expectEqualStrings("ports.list", reads.names[reads.count - 1]);
    try testing.expectEqual(@as(?usize, reads.count - 1), reads.indexOf(&.{ .ports = .{ .list = .{ .computer = null } } }));
    // What the loop alone answers: the whole state, a computer's helper, the catalog, the record
    // and the receipts.
    const of_the_loop = [_]api.ReadCall{
        .{ .engine = .snapshot },
        .{ .computers = .{ .ssh_info = .{ .computer = ids.make(ids.ComputerId, 1) } } },
        .{ .ports = .{ .preview_key = .{ .port = ids.make(ids.PortId, 1) } } },
        .{ .checkpoints = .{ .list = .{ .computer = ids.make(ids.ComputerId, 1), .after = null } } },
        .{ .record = .{ .head = .{ .computer = ids.make(ids.ComputerId, 1) } } },
        .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = ids.make(ids.ReceiptId, 1) }, .format = .jsonl, .include_record = false, .include_diffs = false, .dest_path = null } } },
    };
    for (&of_the_loop) |*call| try testing.expectEqual(@as(?usize, null), reads.indexOf(call));
    var cov: Coverage = .{};
    try testing.expectEqual(@as(usize, 9), cov.trackedIn(.reads));
    for (reads.names) |name| {
        try testing.expect(!std.mem.startsWith(u8, name, "record.") and !std.mem.startsWith(u8, name, "receipts.") and !std.mem.startsWith(u8, name, "checkpoints."));
    }
}
