//! The laws the simulator holds the core to: one named list (`Law`), each law said in one
//! sentence (`says`).
//!
//! A safety law holds after every step. Most are read from one transition of the core: the state
//! before an input, the input, what the core put out and the state after (`transition_laws`).
//! They are pure, so the random histories and the exhaustive search both check the same ones. The
//! others need what only the loop around the core has (its log, its clients), and the simulator's
//! world checks them where it holds those.
//!
//! A liveness law holds once the faults stop, within its number (`liveness-has-a-number`):
//! `bounds` holds each number.
//!
//! Every law has a fault planted for it (`Planted`), and no law compiles without one
//! (`check-must-catch-a-fault`).

const std = @import("std");
const engine = @import("engine");
const same = @import("same.zig");

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const limits = core.limits;
const moves = core.moves;
const State = core.State;
const Operation = core.Operation;
const Projection = core.projection.Projection;
const Follower = core.projection.Follower;

pub const Kind = enum {
    /// Holds after every step.
    safety,
    /// Holds once the faults stop, within its number.
    liveness,
};

pub const Law = enum {
    state_holds_its_invariants,
    events_are_numbered_in_order,
    unchanged_input_leaves_no_trace,
    every_input_gets_its_answer,
    repeated_call_does_nothing_twice,
    sessions_evict_the_one_used_longest_ago,
    refused_call_changes_only_its_session,
    operations_start_and_finish_once,
    computers_move_by_the_table,
    computers_are_peers,
    checkpoints_keep_their_lineage,
    ports_are_unique_and_none_leaks,
    secrets_and_attachments_hold_together,
    links_resolve_once,
    rows_keep_their_identity,
    failures_are_the_ones_classed,
    call_is_refused_for_a_reason_that_holds,
    accepted_call_does_what_it_answers,
    operation_ends_as_its_work_says,
    client_follows_every_event,
    app_shows_only_real_states,
    saved_state_round_trips,
    restart_rebuilds_the_same_state,
    refused_input_never_reaches_the_core,
    read_agrees_with_state,
    operations_end_once_drivers_answer,
    links_resolve_once_their_time_passed,
    clients_catch_up,
    narrowing_not_rolled_back,
    stale_answer_ignored,
    ask_lines_follow_the_helper,
    dead_helper_never_shown_alive,
    pause_seen_lands,
    delete_converges,
    restore_swaps_only_after_its_save,
    restored_disk_is_the_checkpoint,
    fork_holds_its_source,
    grandchild_holds_its_source,
    fork_never_reaches_more_than_its_source,
    checkpoints_read_back_as_taken,
    ports_end_once_their_time_passed,
    policy_converges,
    a_fault_free_sign_in_completes,
    checkpoint_work_settles,
    operations_succeed_without_faults,
    parts_are_staged_in_order,
    import_only_asked,
    imports_recorded_once,
    import_holds_its_computer,
    every_import_ends,
    a_fault_free_import_is_done,
    grant_given_by_name,
    revoke_in_force_once_applied,
    report_alone_opens_nothing,
    port_opens_only_when_bound,
    no_binding_without_a_row,
    covered_listener_opens,
    busy_host_port_passed,
};

pub const Entry = struct {
    kind: Kind,
    says: []const u8,
};

/// What each law says. A law added to `Law` does not compile until it is said here.
pub const registry: std.EnumArray(Law, Entry) = .init(.{
    .state_holds_its_invariants = .{ .kind = .safety, .says = "Every state between two inputs holds `State.check()`, what a client would be sent of it holds `Projection.check()`, and no counter, clock or number went back." },
    .events_are_numbered_in_order = .{ .kind = .safety, .says = "The events of an input take the next numbers, one by one, and only the last one ends the input." },
    .unchanged_input_leaves_no_trace = .{ .kind = .safety, .says = "An input the core says changed nothing changed no byte of the state, and put out no event and no effect." },
    .every_input_gets_its_answer = .{ .kind = .safety, .says = "A request gets a reply, a register a session or a refusal, and nothing else gets an answer." },
    .repeated_call_does_nothing_twice = .{ .kind = .safety, .says = "A session's last number sent again with the same content gets its first reply and changes nothing; with other content, an older number or a skipped one it is refused and changes nothing." },
    .sessions_evict_the_one_used_longest_ago = .{ .kind = .safety, .says = "A register gives the next session, and a full table first evicts the session used longest ago and no other." },
    .refused_call_changes_only_its_session = .{ .kind = .safety, .says = "A refused call changes only what its session remembers of it, and puts out only `call_refused`." },
    .operations_start_and_finish_once = .{ .kind = .safety, .says = "An operation is under way from its `operation_started`, with its one effect, to its one `operation_finished`, which only its driver's result brings; any other result changes nothing." },
    .computers_move_by_the_table = .{ .kind = .safety, .says = "A control is refused or moves its computer as `moves.table` says, and the computer ends where the table says for what its driver answered." },
    .computers_are_peers = .{ .kind = .safety, .says = "Any number of computers are set up, each under a name no other holds; one set up names no source, a fork names the computer and checkpoint it was made from, and nothing removes a computer but its drop or the failure of what was making it." },
    .checkpoints_keep_their_lineage = .{ .kind = .safety, .says = "A computer is at the checkpoint last taken of it or last restored, each such step names the checkpoint it came from, a fork starts from the one it was made from, and a checkpoint that failed is never restored or forked." },
    .ports_are_unique_and_none_leaks = .{ .kind = .safety, .says = "No two ports hold one port of your Mac, a new one takes the first free from where the search starts or its callback's, and nothing of a removed computer stays." },
    .secrets_and_attachments_hold_together = .{ .kind = .safety, .says = "Every attachment names a secret and a computer the state holds, once per computer and per variable, and a deleted secret leaves none." },
    .links_resolve_once = .{ .kind = .safety, .says = "A link is resolved once, by the answer, the clock or the full table that its resolution names, and never approved once its time has passed." },
    .rows_keep_their_identity = .{ .kind = .safety, .says = "What makes a row itself never changes: a computer's name and the computer and checkpoint it was made from, a secret's name and hosts, a port's numbers, a link." },
    .failures_are_the_ones_classed = .{ .kind = .safety, .says = "The core gives only the named failures `reach` says it gives." },
    .call_is_refused_for_a_reason_that_holds = .{ .kind = .safety, .says = "A call is refused only with a failure whose reason holds in the state before it, and is accepted only when no reason to refuse it holds." },
    .accepted_call_does_what_it_answers = .{ .kind = .safety, .says = "An accepted call answers what its call and the state before it decide, starts the one operation of its work or none, changes nothing else, and its events say exactly that; it answers `unchanged` only when the state already is what it asks for." },
    .operation_ends_as_its_work_says = .{ .kind = .safety, .says = "The end of an operation changes exactly what its work does for what its driver answered, done or failed, and its events say exactly that." },
    .client_follows_every_event = .{ .kind = .safety, .says = "A client that applies every event shows the engine's state after each input, and the state before it until the input's last event." },
    .app_shows_only_real_states = .{ .kind = .safety, .says = "A client that follows late, is left behind or is cut inside an input shows only a state the engine had." },
    .saved_state_round_trips = .{ .kind = .safety, .says = "A saved state reads back as the same state and is written again as the same bytes. Of an event no client is given any more, why its computer was paused may be left out." },
    .restart_rebuilds_the_same_state = .{ .kind = .safety, .says = "The saved state and the log rebuild the state the engine was in, and each logged input puts out the same when applied again." },
    .refused_input_never_reaches_the_core = .{ .kind = .safety, .says = "An input validation refuses changes neither the state nor the log, and a valid input is never refused." },
    .read_agrees_with_state = .{ .kind = .safety, .says = "A read answered from what a client holds is the read answered from the engine's state." },
    .operations_end_once_drivers_answer = .{ .kind = .liveness, .says = "Once every driver answers, within three answers per operation under way no operation is under way, no computer is between two states and no port is opening or closing." },
    .links_resolve_once_their_time_passed = .{ .kind = .liveness, .says = "Once a link's time has passed, within `bounds.expiry_ticks` ticks of the clock the core asked for, no link is pending." },
    .clients_catch_up = .{ .kind = .liveness, .says = "A connected client that keeps reading holds the engine's last event within `bounds.follow_reads` reads." },
    .narrowing_not_rolled_back = .{ .kind = .safety, .says = "A computer's mode widens, a host is allowed or a secret attached only when its driver applied that change: a narrowing in force is never undone by anything else." },
    .stale_answer_ignored = .{ .kind = .safety, .says = "A link asked for or an exit told by a helper of another generation than the computer's current one changes nothing." },
    .ask_lines_follow_the_helper = .{ .kind = .safety, .says = "A request the current helper of a computer that listens holds opens one line of its ask, or joins the open line of its fingerprint; a yes spent closes the line of its number; a hold that ends at Ravine's limit, by its program or by a stop leaves its held line not answered; each change takes the computer's next ask revision, and nothing else changes." },
    .dead_helper_never_shown_alive = .{ .kind = .safety, .says = "Once the current helper of a computer is seen gone, the computer is stopped at once, or, held by an operation, once that operation ends: never running, paused or not observed." },
    .pause_seen_lands = .{ .kind = .safety, .says = "The word of a computer's current helper that it holds the computer paused shows one paused that was shown running with no operation holding it, gives one shown paused the cause it lacks, and changes nothing else; any other word of a pause changes nothing." },
    .delete_converges = .{ .kind = .safety, .says = "A deletion asks every computer that may hold the secret to wipe it; while it is under way the secret is attached nowhere and held only where it wipes it; and it ends done only with no holder and no attachment of it left." },
    .restore_swaps_only_after_its_save = .{ .kind = .safety, .says = "A restore's swap is asked of a driver only once its save is taken." },
    .restored_disk_is_the_checkpoint = .{ .kind = .safety, .says = "A restore that ends done leaves its computer at the checkpoint it restored, gone back to it." },
    .fork_holds_its_source = .{ .kind = .safety, .says = "A fork is made only of a source that is not being made, dropped or restored, and whose state is known." },
    .grandchild_holds_its_source = .{ .kind = .safety, .says = "A fork of a fork is made only once that fork is made." },
    .fork_never_reaches_more_than_its_source = .{ .kind = .safety, .says = "A fork starts in a mode no wider than its source's and never open, for the rules that deny or hold stay with its source, and with no host, no service, no rule and no asking on unlisted hosts: it reaches nothing until you allow it something." },
    .checkpoints_read_back_as_taken = .{ .kind = .safety, .says = "A computer is never at a checkpoint whose creation failed, and a checkpoint is told taken only when its driver made it." },
    .ports_end_once_their_time_passed = .{ .kind = .liveness, .says = "Once a one-shot port's time has passed, within `bounds.expiry_ticks` ticks of the clock it is closing or gone." },
    .policy_converges = .{ .kind = .liveness, .says = "Once every driver answers done, within `bounds.drain_answers` answers no policy change is under way and each computer's confirmed policy number is its last one, or the one before its first change that failed." },
    .a_fault_free_sign_in_completes = .{ .kind = .liveness, .says = "Once every driver answers done, within `bounds.drain_answers` answers a link whose callback port was being bound while it was wanted has sent the browser to it." },
    .checkpoint_work_settles = .{ .kind = .liveness, .says = "Once every driver answers done, within `bounds.drain_answers` answers no checkpoint is being made and no computer is being restored." },
    .operations_succeed_without_faults = .{ .kind = .liveness, .says = "Once every driver answers done, every checkpoint, restore and fork it answers ends done, unless the catalog does not hold what it asks for; every forward or preview it opens of a computer that still listens with the helper that bound it ends open and bound, or closing as no longer wanted; and every port it closes is gone and bound by no helper." },
    .grant_given_by_name = .{ .kind = .safety, .says = "A computer holds a service only once its driver applied a grant of that port asked of that computer by name, under the number of that grant's policy: a computer made, a fork among them, holds none (`GrantNeedsYou`, `ForkNeverInheritsGrant`)." },
    .revoke_in_force_once_applied = .{ .kind = .safety, .says = "A revoked service is out of its computer's row from the call on, and while the revoke is under way the computer's confirmed policy number stays below the revoke's, unless a helper started since read a policy that holds it whole: no revoke is counted in force that no helper applied (`RevokeAckedOnlyAfterCut`, `ConfirmFence`)." },
    .report_alone_opens_nothing = .{ .kind = .safety, .says = "A port is added only by your `ports.open`, by a link you approve, or by a pre-grant of the state that covers a port its computer reports it listens on, not passed over: what a computer reports never opens a port by itself." },
    .port_opens_only_when_bound = .{ .kind = .safety, .says = "A port is open only once the driver answered its open done, or a close you asked for of it failed: a port never shows open that no helper bound." },
    .no_binding_without_a_row = .{ .kind = .safety, .says = "Every port a computer's current helper binds, by what the drivers were answered, is a port of the state with the same port of your Mac." },
    .covered_listener_opens = .{ .kind = .liveness, .says = "Once every driver answers done, within `bounds.drain_answers` answers and `bounds.expiry_ticks` ticks every port a pre-grant opened is open or gone, and every listener of a running computer a pre-grant covers, not passed over, has an open port, unless a table is full." },
    .busy_host_port_passed = .{ .kind = .safety, .says = "The search for a free port of your Mac starts just past the last port given that your Mac refused as busy, and moves on nothing else: a port another program holds is never given again while another is free." },
    .parts_are_staged_in_order = .{ .kind = .safety, .says = "A part of an extension's install or enable changes nothing but the staging: part 0 starts it again, the next part of the staging it names is added to it, and any other part, any part for a computer the state does not hold, and any part while an extension's change is under way is dropped; none is answered or tells anything." },
    .import_only_asked = .{ .kind = .safety, .says = "An import starts only from `computers.import`, or from the end of a setup's copy-in start that left its computer running, and copies what was asked into the computer named; a copy-in's start follows only the setup that carries it (`ImportOnlyAsked`)." },
    .imports_recorded_once = .{ .kind = .safety, .says = "Each import, and each copy-in whose setup or start ended with no next step, is told by exactly one `files_imported` just before the end of its operation, with that end's outcome and what the driver said it sent; no other input tells one (`RecordedOnce`)." },
    .import_holds_its_computer = .{ .kind = .safety, .says = "While an import holds a computer, the computer runs, and a start, stop, pause, resume, drop, checkpoint, restore, fork or import of it is refused as under way (`ImportHoldsComputer`)." },
    .every_import_ends = .{ .kind = .liveness, .says = "Once every driver answers, within `bounds.drain_answers` answers no import is under way, and each one that was is told by its line (`EveryImportEnds`)." },
    .a_fault_free_import_is_done = .{ .kind = .liveness, .says = "Once every driver answers done, every import and setup's copy-in under way whose computer's helper did not exit ends done: its line says done (`NoFaultProgress`)." },
});

// ---------------------------------------------------------------------------------------------
// Files imported from your Mac
// ---------------------------------------------------------------------------------------------

fn sameSpec(a: *const api.ImportSpec, b: *const api.ImportSpec) bool {
    return same.eql(api.ImportSpec, a, b);
}

/// The copy-in a start or a setup carries, when it carries one.
fn copyInOf(op: *const Operation) ?api.ImportSpec {
    return switch (op.work) {
        .setup => |*w| w.copy_in,
        .control => |*w| w.copy_in,
        else => null,
    };
}

/// Whether the input started an operation on `computer` that a copy-in goes on with: the start
/// after its setup, or the import after its start.
fn followedOn(t: *const Transition, computer: ids.ComputerId) bool {
    for (t.after.operations.constSlice()) |*op| {
        if (rowOf(&t.before.operations, op.id) != null) continue;
        switch (op.work) {
            .import_files => |*w| if (w.computer == computer) return true,
            .control => |*w| if (w.computer == computer and w.copy_in != null) return true,
            else => {},
        }
    }
    return false;
}

fn importOnlyAsked(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.operations.constSlice()) |*op| {
        if (rowOf(&t.before.operations, op.id) != null) continue;
        switch (op.work) {
            .import_files => |*w| {
                its_case.* = true;
                switch (t.input.*) {
                    .request => |*r| switch (r.call) {
                        .computers_import => |*a| if (a.computer != w.computer or !sameSpec(&a.spec, &w.spec)) return "an import copies something else, or into another computer, than its call asked",
                        else => return "an import started from a call that asks for none",
                    },
                    .driver => {
                        const ended = endedOperation(t) orelse return "an import started with no call and no copy-in's start ending";
                        const start = switch (ended.work) {
                            .control => |*c| c,
                            else => return "an import started from the end of an operation that is no copy-in's start",
                        };
                        const copy_in = start.copy_in orelse return "an import started from the end of a start that carries no copy-in";
                        if (start.control != .start or start.computer != w.computer or !sameSpec(&copy_in, &w.spec)) return "an import copies something else, or into another computer, than its copy-in";
                        const now = rowOf(&t.after.computers, w.computer) orelse return "an import started into a computer the state does not hold";
                        if (now.state != .running) return "an import started into a computer that does not run";
                    },
                    .register, .observation, .clock, .extension_part => return "an import started from an input that is neither a call nor a driver's answer",
                }
            },
            // A copy-in's start follows only the setup that carries the same copy-in.
            .control => |*w| if (w.copy_in) |copy_in| {
                its_case.* = true;
                const ended = endedOperation(t) orelse return "a copy-in's start began with no setup ending";
                const setup = switch (ended.work) {
                    .setup => |*s| s,
                    else => return "a copy-in's start began from the end of something else than a setup",
                };
                const asked = setup.copy_in orelse return "a copy-in's start began after a setup with no copy-in";
                if (setup.computer != w.computer or !sameSpec(&asked, &copy_in) or w.control != .start or w.before != .stopped) return "a copy-in's start is not the start its setup asked for";
            },
            else => {},
        }
    }
    return null;
}

/// How a copy-in whose setup or start ended with no next step is told: nothing was copied, so a
/// step done, one whose outcome is not known, or one that failed with nothing more to say, is told
/// `invalid_state`; any other failure as the step failed.
fn copyInTold(finished: api.OperationOutcome) api.OperationOutcome {
    return switch (finished) {
        .done => .{ .failed = .invalid_state },
        .failed => |code| switch (code) {
            .outcome_unknown, .driver_failed => .{ .failed = .invalid_state },
            else => finished,
        },
    };
}

fn importsRecordedOnce(t: *const Transition, its_case: *bool) ?[]const u8 {
    // The line the operation the input ends must tell, when it must tell one.
    var want: ?api.FilesImported = null;
    if (endedOperation(t)) |op| if (resultOf(t)) |result| {
        const finished = endedAs(t.before, op, result);
        switch (op.work) {
            .import_files => |*w| want = .{ .computer = w.computer, .op = op.id, .spec = w.spec, .outcome = finished, .summary = result.summary },
            .setup, .control => if (copyInOf(op)) |copy_in| {
                const computer = op.computer() orelse return "a copy-in's step names no computer";
                if (!followedOn(t, computer)) want = .{ .computer = computer, .op = op.id, .spec = copy_in, .outcome = copyInTold(finished), .summary = null };
            },
            else => {},
        }
    };
    if (want != null) its_case.* = true;
    var told: usize = 0;
    var line_before = false;
    var it = eventsOf(t);
    while (it.next()) |record| {
        if (line_before) {
            switch (record.event) {
                .operation_finished => |e| if (e.op != want.?.op) return "an import's line is not followed by the end of its operation",
                else => return "an import's line is not followed by the end of its operation",
            }
            line_before = false;
        }
        switch (record.event) {
            .files_imported => |*e| {
                its_case.* = true;
                told += 1;
                if (told > 1) return "an import is told by two lines";
                const line = want orelse return "a line tells an import no operation's end calls for";
                if (!same.eql(api.FilesImported, e, &line)) return "an import's line does not say how its operation ended, or what its driver said it sent";
                line_before = true;
            },
            else => {},
        }
    }
    if (line_before) return "an import's line is not followed by the end of its operation";
    if (want != null and told == 0) return "an import, or a copy-in, ended with no line";
    return null;
}

fn importHoldsItsComputer(t: *const Transition, its_case: *bool) ?[]const u8 {
    // A computer an import holds stays running while it does.
    for (t.before.operations.constSlice()) |*was| {
        const w = switch (was.work) {
            .import_files => |*w| w,
            else => continue,
        };
        its_case.* = true;
        if (rowOf(&t.after.operations, was.id) == null) continue;
        const now = rowOf(&t.after.computers, w.computer) orelse return "a computer an import holds is gone";
        if (now.state != .running) return "a computer an import holds is not running";
        if (now.op == null or now.op.? != was.id) return "a computer an import is under way on is not held by it";
    }
    const r = carriedOut(t) orelse return null;
    const named: ids.ComputerId = switch (r.call) {
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => |a| a.computer,
        .computers_import => |*a| a.computer,
        .checkpoints_create => |*a| a.computer,
        .checkpoints_restore => |a| a.computer,
        .checkpoints_fork => |*a| a.computer,
        else => return null,
    };
    const was = rowOf(&t.before.computers, named) orelse return null;
    if (!importHoldsBefore(t.before, was)) return null;
    its_case.* = true;
    const reply = replyOf(t) orelse return "a call on a computer an import holds got no reply";
    if (!refusedWith(reply, &.{.operation_under_way})) return "a call that would stop, pause, swap, copy, fork or import again a computer an import holds was not refused as under way";
    return null;
}

/// Every import under way after every driver answered, as `every_import_ends` reads it: none.
pub fn importsEnded(state: *const State) ?[]const u8 {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .import_files => return "an import is still under way after every driver answered",
        else => {},
    };
    return null;
}

/// What a settle remembers of an import or a copy-in under way when it begins: the computer it
/// copies into, whether it was an import already, and the line it came to be told by.
pub const ImportWatched = struct {
    computer: ids.ComputerId,
    import: bool,
    /// Its helper exited before the faults stopped: its start may leave it stopped.
    exited: bool,
    told: ?api.OperationOutcome = null,
};
pub const ImportsWatched = api.List(ImportWatched, limits.operations);

/// The imports, and the copy-ins, under way in `state`.
pub fn importsUnderWay(state: *const State) ImportsWatched {
    var out: ImportsWatched = .{};
    for (state.operations.constSlice()) |*op| {
        const computer = switch (op.work) {
            .import_files => |*w| w.computer,
            .setup => |*w| if (w.copy_in != null) w.computer else continue,
            .control => |*w| if (w.copy_in != null) w.computer else continue,
            else => continue,
        };
        var exited = false;
        for (state.computer_marks.constSlice()) |*m| {
            if (m.id == computer) exited = m.helper_exited or m.swap_exited;
        }
        out.appendAssumeCapacity(.{ .computer = computer, .import = switch (op.work) {
            .import_files => true,
            else => false,
        }, .exited = exited });
    }
    return out;
}

/// Takes in the lines of imports the events from `after` on tell.
pub fn watchImports(state: *const State, watched: *ImportsWatched, after: u64) void {
    var seq = after + 1;
    while (seq <= state.ring.last) : (seq += 1) {
        const record = state.ring.get(seq) orelse continue;
        switch (record.event) {
            .files_imported => |*e| for (watched.slice()) |*w| {
                if (w.computer == e.computer and w.told == null) w.told = e.outcome;
            },
            else => {},
        }
    }
}

/// `every_import_ends`: each import that was under way is told by its line.
pub fn importsTold(watched: *const ImportsWatched) ?[]const u8 {
    for (watched.constSlice()) |*w| {
        if (w.import and w.told == null) return "an import under way when the faults stopped was never told by its line";
    }
    return null;
}

/// `a_fault_free_import_is_done`: each import and copy-in whose computer's helper did not exit
/// is told done.
pub fn importsDone(watched: *const ImportsWatched) ?[]const u8 {
    for (watched.constSlice()) |*w| {
        if (w.exited) continue;
        const told = w.told orelse return "an import or a copy-in under way when the faults stopped was never told by its line";
        switch (told) {
            .done => {},
            .failed => return "an import or a copy-in ended failed though every driver answered done",
        }
    }
    return null;
}

/// The number of each liveness law.
pub const bounds = struct {
    /// Driver answers until no operation is under way, each answer done: a restore or a drop
    /// takes its save then does its work, a bound callback port then opens its link, and a setup
    /// with a copy-in goes on to its start and then to its import, so each operation under way
    /// needs at most three.
    pub const drain_answers: usize = 3 * limits.operations;
    /// Ticks of the clock until no link is pending and no due one-shot port is still open: each
    /// tick expires up to `link_expiries_per_tick` links and starts closing up to
    /// `tick_effects_max` due one-shot ports, the most effects one tick puts out.
    pub const expiry_ticks: usize = @max(
        (limits.links + limits.link_expiries_per_tick - 1) / limits.link_expiries_per_tick,
        (limits.ports + limits.tick_effects_max - 1) / limits.tick_effects_max,
    ) + 1;
    /// Reads of the ring until a client holds the last event: a start from the whole state, then
    /// reads that each hand out at least one whole input.
    pub const follow_reads: usize = limits.events / (limits.read_events_max - limits.events_per_input_max + 1) + 2;
};

pub const Violation = struct {
    law: Law,
    detail: []const u8,
};

/// How many times each law was checked.
pub const Counts = std.EnumArray(Law, u64);

// ---------------------------------------------------------------------------------------------
// One transition of the core
// ---------------------------------------------------------------------------------------------

/// The state before an input: every table of it, and the number of its last event. The events
/// themselves are not kept.
pub const Before = struct {
    history: @FieldType(State, "history"),
    last_input: @FieldType(State, "last_input"),
    awake_ns: @FieldType(State, "awake_ns"),
    next: @FieldType(State, "next"),
    sessions: @FieldType(State, "sessions"),
    computers: @FieldType(State, "computers"),
    secrets: @FieldType(State, "secrets"),
    attachments: @FieldType(State, "attachments"),
    links: @FieldType(State, "links"),
    ports: @FieldType(State, "ports"),
    operations: @FieldType(State, "operations"),
    failed_checkpoints: @FieldType(State, "failed_checkpoints"),
    secret_digests: @FieldType(State, "secret_digests"),
    computer_marks: @FieldType(State, "computer_marks"),
    holders: @FieldType(State, "holders"),
    next_ask_line: @FieldType(State, "next_ask_line"),
    rules: @FieldType(State, "rules"),
    ask_lines: @FieldType(State, "ask_lines"),
    ask_times: @FieldType(State, "ask_times"),
    ask_gather_ns: @FieldType(State, "ask_gather_ns"),
    extensions: @FieldType(State, "extensions"),
    extension_staging: @FieldType(State, "extension_staging"),
    listeners: @FieldType(State, "listeners"),
    port_grants: @FieldType(State, "port_grants"),
    realise_due: @FieldType(State, "realise_due"),
    host_port_from: @FieldType(State, "host_port_from"),
    last_event: u64,
};

comptime {
    // A field added to the state is kept here too, or no law would see it change.
    for (@typeInfo(State).@"struct".field_names, @typeInfo(State).@"struct".field_types) |name, F| {
        if (F == core.events.Ring) continue;
        if (!@hasField(Before, name)) @compileError("the state before an input does not keep `" ++ name ++ "`");
    }
    if (@typeInfo(Before).@"struct".field_names.len != @typeInfo(State).@"struct".field_names.len) {
        @compileError("the state before an input keeps a field the state does not have");
    }
}

/// Keeps `state` as the state before the next input.
pub fn snapshot(before: *Before, state: *const State) void {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == core.events.Ring) {
            before.last_event = @field(state, name).last;
        } else if (comptime core.meta.isList(F)) {
            same.copyTable(&@field(before, name), &@field(state, name));
        } else {
            @field(before, name) = @field(state, name);
        }
    }
}

pub const Transition = struct {
    before: *const Before,
    after: *const State,
    input: *const input.Body,
    out: *const core.Outputs,
};

/// The events an input put out, in order.
pub const Events = struct {
    ring: *const core.events.Ring,
    seq: u64,
    last: u64,

    pub fn next(self: *Events) ?*const api.EventRecord {
        if (self.seq > self.last) return null;
        const record = self.ring.get(self.seq) orelse {
            self.seq = self.last + 1;
            return null;
        };
        self.seq += 1;
        return record;
    }
};

pub fn eventsOf(t: *const Transition) Events {
    const range = t.out.events orelse return .{ .ring = &t.after.ring, .seq = 1, .last = 0 };
    return .{ .ring = &t.after.ring, .seq = range.first, .last = range.last };
}

/// The row of `list` whose id is `id`.
pub fn rowOf(list: anytype, id: anytype) ?*const @TypeOf(list.*).Item {
    for (list.constSlice()) |*row| {
        if (row.id == id) return row;
    }
    return null;
}

/// The reply to the input, when it got one.
pub fn replyOf(t: *const Transition) ?*const api.Reply {
    if (t.out.answer) |*answer| {
        switch (answer.*) {
            .reply => |*reply| return reply,
            .registered => return null,
        }
    }
    return null;
}

/// The request the input is, when it is one.
pub fn requestOf(t: *const Transition) ?*const input.Request {
    return switch (t.input.*) {
        .request => |*r| r,
        .register, .driver, .observation, .clock, .extension_part => null,
    };
}

/// The request the input is, when it is one the core carried out: its session took it as its
/// next number.
pub fn carriedOut(t: *const Transition) ?*const input.Request {
    const r = requestOf(t) orelse return null;
    return if (t.out.changed) r else null;
}

/// The code a reply refuses with, when it refuses.
pub fn refusalOf(reply: *const api.Reply) ?api.ErrorCode {
    return switch (reply.*) {
        .refused => |code| code,
        .accepted => null,
    };
}

/// The driver's result the input is, when it is one.
pub fn resultOf(t: *const Transition) ?core.effects.DriverResult {
    return switch (t.input.*) {
        .driver => |d| d,
        .register, .request, .observation, .clock, .extension_part => null,
    };
}

/// The operation under way whose effect the input answers, when it is the result of its driver.
pub fn answeredOperation(t: *const Transition) ?*const Operation {
    const result = resultOf(t) orelse return null;
    for (t.before.operations.constSlice()) |*op| {
        if (op.effect == result.effect and op.id == result.op) return op;
    }
    return null;
}

/// The operation under way that the input ends, when it is the result of its driver.
pub fn endedOperation(t: *const Transition) ?*const Operation {
    const op = answeredOperation(t) orelse return null;
    if (rowOf(&t.after.operations, op.id) != null) return null;
    return op;
}

/// The operation under way that the input moves to its next step, with an effect of its own:
/// a save taken, a bind or a deletion asked again.
pub fn advancedOperation(t: *const Transition) ?*const Operation {
    const op = answeredOperation(t) orelse return null;
    if (rowOf(&t.after.operations, op.id) == null) return null;
    return op;
}

pub fn outcomeOf(result: core.effects.DriverResult) moves.Outcome {
    return switch (result.outcome) {
        .ok => .done,
        .failed => .failed,
        .gave_up => .gave_up,
    };
}

/// What the core tells of how an operation ended, for what its driver said.
/// How `op` ends once its driver answered `result` and it does not go on: as the answer says, but
/// a bind one of whose tries gave up, whose last try failed, ends as one that gave up.
fn endedAs(before: *const Before, op: *const Operation, result: core.effects.DriverResult) api.OperationOutcome {
    // A widening a narrowing passed is not taken in, however its driver answered.
    if (passedWidening(before, op)) return .{ .failed = .operation_under_way };
    if (endedMoved(op, outcomeOf(result)) != outcomeOf(result)) return .{ .failed = .outcome_unknown };
    return finishedAs(result);
}

/// The number of the newest policy the row of `c` holds whole: the one before a widening of it
/// still under way that no narrowing passed, or its last. A start launches its helper with it.
fn rowEpochOf(before: *const Before, c: *const api.ComputerRow) u64 {
    var epoch = c.policy_epoch;
    for (before.operations.constSlice()) |*op| {
        const on = switch (op.work) {
            .allow_host, .read_host => |*w| w.change.computer,
            .grant_service => |*w| w.change.computer,
            .set_mode => |w| w.change.computer,
            .change_rules => |*w| w.change.computer,
            .apply_extension => |*w| w.change.computer,
            else => continue,
        };
        if (on != c.id or passedWidening(before, op)) continue;
        const widening = switch (op.work) {
            .allow_host, .read_host => |*w| w.epoch,
            .grant_service => |*w| w.epoch,
            .set_mode => |w| if (w.narrowing) continue else w.epoch,
            .change_rules => |*w| if (w.narrowing) continue else w.epoch,
            .apply_extension => |*w| if (w.narrowing) continue else w.epoch,
            else => continue,
        };
        if (widening - 1 < epoch) epoch = widening - 1;
    }
    return epoch;
}

/// Whether `op` widens a computer's policy and a narrowing asked after it passed it: the
/// narrowing's policy left out what it adds.
fn passedWidening(before: *const Before, op: *const Operation) bool {
    const computer, const epoch = switch (op.work) {
        .allow_host, .read_host => |*w| .{ w.change.computer, w.epoch },
        .grant_service => |*w| .{ w.change.computer, w.epoch },
        .set_mode => |w| if (w.narrowing) return false else .{ w.change.computer, w.epoch },
        .change_rules => |*w| if (w.narrowing) return false else .{ w.change.computer, w.epoch },
        .apply_extension => |*w| if (w.narrowing) return false else .{ w.change.computer, w.epoch },
        else => return false,
    };
    const mark = markOfBefore(before, computer) orelse return false;
    return mark.last_narrowing > epoch;
}

fn endedMoved(op: *const Operation, moved: moves.Outcome) moves.Outcome {
    return switch (op.work) {
        .bind_callback => |*w| if (w.maybe_bound and moved == .failed) .gave_up else moved,
        else => moved,
    };
}

pub fn finishedAs(result: core.effects.DriverResult) api.OperationOutcome {
    return switch (result.outcome) {
        .ok => .done,
        .failed => |failure| .{ .failed = failure.code() },
        .gave_up => .{ .failed = .outcome_unknown },
    };
}

/// Whether the reply is a refusal with one of `codes`.
pub fn refusedWith(reply: *const api.Reply, codes: []const api.ErrorCode) bool {
    const code = refusalOf(reply) orelse return false;
    return std.mem.indexOfScalar(api.ErrorCode, codes, code) != null;
}

/// Whether every field of the state but `skip` is what it was before the input.
fn sameBut(t: *const Transition, comptime skip: []const []const u8) bool {
    comptime for (skip) |name| {
        if (!@hasField(Before, name)) @compileError("the state before an input has no `" ++ name ++ "`");
    };
    const info = @typeInfo(Before).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const skipped = comptime for (skip) |s| {
            if (std.mem.eql(u8, s, name)) break true;
        } else false;
        if (!skipped) {
            if (comptime std.mem.eql(u8, name, "last_event")) {
                if (t.before.last_event != t.after.ring.last) return false;
            } else {
                if (!same.eql(F, &@field(t.before, name), &@field(t.after, name))) return false;
            }
        }
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// The named failures the core gives
// ---------------------------------------------------------------------------------------------

/// Who gives a named failure.
pub const Reach = struct {
    /// The core refuses a call with it.
    reply: bool = false,
    /// An operation ends with it, as its driver said.
    operation: bool = false,
    /// A widening of a computer's policy ends with it, whatever its driver said, when a
    /// narrowing asked after it passed it.
    passed: bool = false,
    /// Validation refuses an input with it, before the core.
    validation: bool = false,
    /// Who gives it, when neither the core nor validation does.
    outside: ?[]const u8 = null,
};

/// Every named failure of the protocol, and who gives it. A failure added to the protocol does
/// not compile until it is classed here.
pub const reach: std.EnumArray(api.ErrorCode, Reach) = .init(.{
    .engine_unreachable = .{ .outside = "the client, when no engine answers" },
    .version_unsupported = .{ .validation = true },
    .unauthenticated = .{ .outside = "the transport, before a message is read" },
    .invalid_input = .{ .reply = true, .validation = true },
    .session_evicted = .{ .reply = true },
    .number_too_low = .{ .reply = true },
    .content_differs = .{ .reply = true },
    .source_full = .{ .outside = "the loop, when an answer is too large to send" },
    .table_full = .{ .reply = true, .operation = true },
    .record_behind = .{ .outside = "the loop, of the record" },
    .outcome_unknown = .{ .operation = true },
    .not_allowed = .{ .reply = true },
    .disk_too_small = .{ .operation = true },
    .unknown_computer = .{ .reply = true },
    .invalid_state = .{ .reply = true },
    .operation_under_way = .{ .reply = true, .passed = true },
    .computer_running = .{ .reply = true },
    .invalid_host = .{ .validation = true },
    .duplicate_secret_name = .{ .reply = true },
    .empty_hosts = .{ .reply = true },
    .unknown_secret = .{ .reply = true },
    .unknown_checkpoint = .{ .reply = true, .operation = true },
    .unknown_link = .{ .reply = true },
    .port_busy = .{ .reply = true, .operation = true },
    .expired = .{ .reply = true },
    .unknown_port = .{ .reply = true },
    .not_supported_in_mvp = .{ .outside = "the loop, for a read its driver cannot answer" },
    .unknown_receipt = .{ .outside = "the loop, of the receipts" },
    .write_failed = .{ .outside = "the loop, when the disk refuses a write" },
    .state_damaged = .{ .outside = "the loop, when the saved state does not read" },
    .log_damaged = .{ .outside = "the loop, when the log does not read" },
    .driver_failed = .{ .operation = true },
    .changed_since_shown = .{ .outside = "the loop, when the manifest is not the one whose grants were shown" },
    .unknown_extension = .{ .outside = "the loop, of the extensions it holds" },
    .shipped_with_ravine = .{ .outside = "the loop, of the extensions Ravine ships" },
    .extension_enabled = .{ .reply = true },
    .manifest_refused = .{ .outside = "the loop, when an imported manifest is refused" },
    .already_imported = .{ .outside = "the loop, of the extensions it holds" },
    .extension_installed = .{ .reply = true },
    .extension_not_installed = .{ .reply = true },
    .rule_id_taken = .{ .reply = true },
    .port_grant_overlaps = .{ .reply = true },
    .unknown_port_grant = .{ .reply = true },
    .unknown_panel = .{ .outside = "the loop, of the panels it serves" },
    .panel_refused = .{ .outside = "the loop, of a panel's spec" },
    .source_unreadable = .{ .operation = true },
    .destination_exists = .{ .operation = true },
    .import_too_large = .{ .operation = true },
    .source_changed = .{ .operation = true },
    .guest_disk_full = .{ .operation = true },
    .nothing_to_import = .{ .operation = true },
    .invalid_port = .{ .reply = true },
    .service_granted = .{ .reply = true },
    .unknown_service = .{ .reply = true },
    .once_only = .{ .reply = true },
});

comptime {
    @setEvalBranchQuota(100_000);
    for (std.enums.values(api.ErrorCode)) |code| {
        const r = reach.get(code);
        const inside = r.reply or r.operation or r.validation;
        if (inside == (r.outside != null)) @compileError("`" ++ @tagName(code) ++ "` is given by the core or by something else, not both and not neither");
    }
    // An operation ends with exactly the failures a driver may report, and `outcome_unknown`
    // when its driver gave up.
    for (std.enums.values(api.ErrorCode)) |code| {
        var reported = code == .outcome_unknown;
        for (std.enums.values(core.effects.DriverFailure)) |failure| {
            if (failure.code() == code) reported = true;
        }
        if (reported != reach.get(code).operation) @compileError("`" ++ @tagName(code) ++ "` is classed against what a driver may report");
        // One failure ends a widening a narrowing passed, and no driver reports it.
        if (reach.get(code).passed != (code == .operation_under_way)) @compileError("`" ++ @tagName(code) ++ "` is classed against the end of a widening passed");
    }
    // Validation refuses with exactly the failures its errors name.
    for (std.enums.values(api.ErrorCode)) |code| {
        var named = false;
        for (@typeInfo(input.ValidationError).error_set.error_names.?) |name| {
            const err: input.ValidationError = @errorCast(@field(anyerror, name));
            if (input.refusal(err) == code) named = true;
        }
        if (named != reach.get(code).validation) @compileError("`" ++ @tagName(code) ++ "` is classed against what validation refuses with");
    }
}

// ---------------------------------------------------------------------------------------------
// Safety laws read from one transition
// ---------------------------------------------------------------------------------------------

const TransitionLaw = struct {
    law: Law,
    /// What is wrong with the transition, or null when the law holds of it. It sets the flag
    /// when the transition is a case the law speaks of: a law that held of no such case was not
    /// checked (`every-check-runs`).
    holds: *const fn (*const Transition, *bool) ?[]const u8,
};

/// The laws read from one transition, in the order they are checked.
pub const transition_laws = [_]TransitionLaw{
    .{ .law = .state_holds_its_invariants, .holds = stateHoldsItsInvariants },
    .{ .law = .events_are_numbered_in_order, .holds = eventsAreNumberedInOrder },
    .{ .law = .unchanged_input_leaves_no_trace, .holds = unchangedInputLeavesNoTrace },
    .{ .law = .every_input_gets_its_answer, .holds = everyInputGetsItsAnswer },
    .{ .law = .repeated_call_does_nothing_twice, .holds = repeatedCallDoesNothingTwice },
    .{ .law = .sessions_evict_the_one_used_longest_ago, .holds = sessionsEvictTheOneUsedLongestAgo },
    .{ .law = .refused_call_changes_only_its_session, .holds = refusedCallChangesOnlyItsSession },
    .{ .law = .operations_start_and_finish_once, .holds = operationsStartAndFinishOnce },
    .{ .law = .computers_move_by_the_table, .holds = computersMoveByTheTable },
    .{ .law = .computers_are_peers, .holds = computersArePeers },
    .{ .law = .checkpoints_keep_their_lineage, .holds = checkpointsKeepTheirLineage },
    .{ .law = .ports_are_unique_and_none_leaks, .holds = portsAreUniqueAndNoneLeaks },
    .{ .law = .secrets_and_attachments_hold_together, .holds = secretsAndAttachmentsHoldTogether },
    .{ .law = .links_resolve_once, .holds = linksResolveOnce },
    .{ .law = .rows_keep_their_identity, .holds = rowsKeepTheirIdentity },
    .{ .law = .failures_are_the_ones_classed, .holds = failuresAreTheOnesClassed },
    .{ .law = .call_is_refused_for_a_reason_that_holds, .holds = callIsRefusedForAReasonThatHolds },
    .{ .law = .accepted_call_does_what_it_answers, .holds = acceptedCallDoesWhatItAnswers },
    .{ .law = .operation_ends_as_its_work_says, .holds = operationEndsAsItsWorkSays },
    .{ .law = .narrowing_not_rolled_back, .holds = narrowingNotRolledBack },
    .{ .law = .stale_answer_ignored, .holds = staleAnswerIgnored },
    .{ .law = .ask_lines_follow_the_helper, .holds = askLinesFollowTheHelper },
    .{ .law = .dead_helper_never_shown_alive, .holds = deadHelperNeverShownAlive },
    .{ .law = .pause_seen_lands, .holds = pauseSeenLands },
    .{ .law = .delete_converges, .holds = deleteConverges },
    .{ .law = .restore_swaps_only_after_its_save, .holds = restoreSwapsOnlyAfterItsSave },
    .{ .law = .restored_disk_is_the_checkpoint, .holds = restoredDiskIsTheCheckpoint },
    .{ .law = .fork_holds_its_source, .holds = forkHoldsItsSource },
    .{ .law = .grandchild_holds_its_source, .holds = grandchildHoldsItsSource },
    .{ .law = .fork_never_reaches_more_than_its_source, .holds = forkNeverReachesMoreThanItsSource },
    .{ .law = .checkpoints_read_back_as_taken, .holds = checkpointsReadBackAsTaken },
    .{ .law = .parts_are_staged_in_order, .holds = partsAreStagedInOrder },
    .{ .law = .import_only_asked, .holds = importOnlyAsked },
    .{ .law = .imports_recorded_once, .holds = importsRecordedOnce },
    .{ .law = .import_holds_its_computer, .holds = importHoldsItsComputer },
    .{ .law = .grant_given_by_name, .holds = grantGivenByName },
    .{ .law = .revoke_in_force_once_applied, .holds = revokeInForceOnceApplied },
    .{ .law = .report_alone_opens_nothing, .holds = reportAloneOpensNothing },
    .{ .law = .port_opens_only_when_bound, .holds = portOpensOnlyWhenBound },
    .{ .law = .busy_host_port_passed, .holds = busyHostPortPassed },
};

/// What is wrong with the transition under `law`, or null when the law holds of it.
pub fn holds(law: Law, t: *const Transition) ?[]const u8 {
    var its_case = false;
    inline for (transition_laws) |entry| {
        if (entry.law == law) return entry.holds(t, &its_case);
    }
    return null;
}

/// Whether the transition is a case `law` speaks of.
pub fn speaksOf(law: Law, t: *const Transition) bool {
    var its_case = false;
    inline for (transition_laws) |entry| {
        if (entry.law == law) _ = entry.holds(t, &its_case);
    }
    return its_case;
}

/// Checks every law read from one transition, and gives the first that fails. A law is counted
/// in `ran` when it held of a transition that is one of its cases.
pub fn checkTransition(t: *const Transition, ran: *Counts) ?Violation {
    inline for (transition_laws) |entry| {
        var its_case = false;
        if (entry.holds(t, &its_case)) |detail| return .{ .law = entry.law, .detail = detail };
        if (its_case) ran.getPtr(entry.law).* += 1;
    }
    return null;
}

fn stateHoldsItsInvariants(t: *const Transition, its_case: *bool) ?[]const u8 {
    // Every state between two inputs.
    its_case.* = true;
    t.after.check() catch |err| return @errorName(err);
    const marks: core.invariants.Marks = .{
        .history = t.before.history,
        .last_input = t.before.last_input,
        .awake_ns = t.before.awake_ns,
        .last_event = t.before.last_event,
        .next = t.before.next,
    };
    core.invariants.checkFollows(&marks, t.after) catch |err| return @errorName(err);
    return null;
}

fn eventsAreNumberedInOrder(t: *const Transition, its_case: *bool) ?[]const u8 {
    const range = t.out.events orelse {
        if (t.after.ring.last != t.before.last_event) return "the ring took an event the outputs do not tell";
        return null;
    };
    its_case.* = true;
    if (!t.out.changed) return "an input that changed nothing put out events";
    if (range.first != t.before.last_event +| 1) return "the first event of an input does not follow the last event before it";
    if (range.last < range.first or range.last != t.after.ring.last) return "the last event of an input is not the ring's last";
    if (range.last - range.first >= limits.events_per_input_max) return "one input put out more events than one message holds";
    var seq = range.first;
    while (seq <= range.last) : (seq += 1) {
        const record = t.after.ring.get(seq) orelse return "an event of the input is not in the ring under its number";
        if (record.ends_input != (seq == range.last)) return "the end of an input is marked on another event than its last";
    }
    return null;
}

fn unchangedInputLeavesNoTrace(t: *const Transition, its_case: *bool) ?[]const u8 {
    if (t.out.changed) {
        if (t.after.last_input != t.before.last_input +| 1) return "an input that changed the state did not take the next number";
        return null;
    }
    its_case.* = true;
    if (t.out.effects.len != 0) return "an input that changed nothing put out an effect";
    if (t.out.events != null) return "an input that changed nothing put out an event";
    if (!sameBut(t, &.{})) return "an input the core says changed nothing changed the state";
    return null;
}

fn everyInputGetsItsAnswer(t: *const Transition, its_case: *bool) ?[]const u8 {
    // Every input: it gets an answer, or has to get none.
    its_case.* = true;
    switch (t.input.*) {
        .register => |r| {
            const answer = t.out.answer orelse return "a register got no answer";
            switch (r.origin) {
                .host => switch (answer) {
                    .registered => {},
                    .reply => return "a register from your Mac got a reply instead of a session",
                },
                .computer => switch (answer) {
                    .registered => return "a register from inside a computer got a session",
                    .reply => {},
                },
            }
        },
        .request => if (replyOf(t) == null) return "a request got no reply",
        .driver, .observation, .clock, .extension_part => if (t.out.answer != null) return "an input that is not a call got an answer",
    }
    return null;
}

/// Null when the reply refuses with `code` and the input changed nothing; `detail` otherwise.
fn refusedUnchanged(t: *const Transition, reply: *const api.Reply, code: api.ErrorCode, detail: []const u8) ?[]const u8 {
    if (t.out.changed) return detail;
    if (!refusedWith(reply, &.{code})) return detail;
    return null;
}

fn repeatedCallDoesNothingTwice(t: *const Transition, its_case: *bool) ?[]const u8 {
    const r = requestOf(t) orelse {
        switch (t.input.*) {
            .register => |reg| switch (reg.origin) {
                .host => {},
                // A register from inside a computer opens no session.
                .computer => {
                    its_case.* = true;
                    const reply = replyOf(t) orelse return "a register from inside a computer was not refused";
                    return refusedUnchanged(t, reply, .not_allowed, "a register from inside a computer was not refused");
                },
            },
            // What a session remembers changes only by its own calls.
            .driver, .observation, .clock, .extension_part => if (!same.eql(@TypeOf(t.before.sessions), &t.before.sessions, &t.after.sessions)) return "an input that is no call changed a session",
            .request => {},
        }
        return null;
    };
    const reply = replyOf(t) orelse return "a request got no reply";
    // The cases of the law: every call but the next one of a session the table holds.
    its_case.* = true;
    switch (r.origin) {
        .host => {},
        .computer => return refusedUnchanged(t, reply, .not_allowed, "a call from inside a computer was not refused"),
    }
    if (r.history != t.before.history) return refusedUnchanged(t, reply, .session_evicted, "a call of a session of another history was not refused");
    const session = rowOf(&t.before.sessions, r.session) orelse {
        return refusedUnchanged(t, reply, .session_evicted, "a call of a session the table does not hold was not refused");
    };
    if (session.last) |*last| {
        if (r.number < last.number) return refusedUnchanged(t, reply, .number_too_low, "an older number was not refused");
        if (r.number == last.number) {
            if (!std.mem.eql(u8, &last.content_hash, &r.content_hash)) {
                return refusedUnchanged(t, reply, .content_differs, "a repeated number with other content was not refused");
            }
            if (t.out.changed) return "a repeated call ran again";
            if (!same.eql(api.Reply, reply, &last.reply)) return "a repeated call got another reply than its first";
            return null;
        }
        if (r.number - last.number > 1) return refusedUnchanged(t, reply, .invalid_input, "a number that skips one was not refused");
    } else if (r.number != 1) {
        return refusedUnchanged(t, reply, .invalid_input, "a first request under another number than 1 was not refused");
    }
    // The session's next number: the call is carried out, and the session keeps its reply. That
    // is the bookkeeping the law rests on, and no case of it.
    its_case.* = false;
    if (!t.out.changed) return "a new call was not carried out";
    const kept = rowOf(&t.after.sessions, r.session) orelse return "the session of a call that was carried out is gone";
    if (kept.last) |*now| {
        if (now.number != r.number or !std.mem.eql(u8, &now.content_hash, &r.content_hash)) return "the session does not keep its last call";
        if (!same.eql(api.Reply, &now.reply, reply)) return "the session keeps another reply than the one it gave";
    } else return "the session does not keep its last call";
    if (kept.last_input != t.after.last_input) return "the session does not keep when it was last used";
    if (t.after.sessions.len != t.before.sessions.len) return "a call added or removed a session";
    for (t.before.sessions.constSlice(), t.after.sessions.constSlice()) |*was, *now| {
        if (was.id != now.id) return "a call changed the table of sessions";
        if (was.id != r.session and !same.eql(@TypeOf(was.*), was, now)) return "a call changed another session than its own";
    }
    return null;
}

fn sessionsEvictTheOneUsedLongestAgo(t: *const Transition, its_case: *bool) ?[]const u8 {
    const origin = switch (t.input.*) {
        .register => |r| r.origin,
        .request, .driver, .observation, .clock, .extension_part => return null,
    };
    switch (origin) {
        .host => {},
        .computer => return null,
    }
    its_case.* = true;
    if (!t.out.changed) return "a register changed nothing";
    const given = switch (t.out.answer orelse return "a register got no answer") {
        .registered => |id| id,
        .reply => return "a register from your Mac got a reply instead of a session",
    };
    if (ids.raw(given) != t.before.next.session) return "a register did not give the next session";
    const before = t.before.sessions.constSlice();
    const after = t.after.sessions.constSlice();
    var evicted: ?usize = null;
    if (before.len == limits.sessions) {
        var oldest: usize = 0;
        for (before, 0..) |*row, i| {
            if (row.last_input < before[oldest].last_input) oldest = i;
        }
        evicted = oldest;
    }
    var kept: usize = 0;
    for (before, 0..) |*row, i| {
        if (evicted) |gone| {
            if (gone == i) continue;
        }
        if (kept >= after.len or !same.eql(@TypeOf(row.*), row, &after[kept])) return "a register changed or evicted a session other than the one used longest ago";
        kept += 1;
    }
    if (after.len != kept + 1) return "a register did not add exactly one session";
    const added = &after[kept];
    if (added.id != given or added.last != null or added.last_input != t.after.last_input) return "a new session does not start empty";
    // The events: the eviction, when there is one, then the session.
    var it = eventsOf(t);
    if (evicted) |gone| {
        const first = it.next() orelse return "an eviction put out no `session_evicted`";
        switch (first.event) {
            .session_evicted => |e| if (e.session != before[gone].id) return "`session_evicted` names another session than the one evicted",
            .session_registered, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => return "an eviction put out no `session_evicted`",
            .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => return "an eviction put out no `session_evicted`",
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => return "an eviction put out no `session_evicted`",
            .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => return "an eviction put out no `session_evicted`",
        }
    }
    const last = it.next() orelse return "a register put out no `session_registered`";
    switch (last.event) {
        .session_registered => |e| if (e.session != given) return "`session_registered` names another session than the one given",
        .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => return "a register put out no `session_registered`",
        .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => return "a register put out no `session_registered`",
        .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => return "a register put out no `session_registered`",
        .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => return "a register put out no `session_registered`",
    }
    if (it.next() != null) return "a register put out more than its session's events";
    return null;
}

fn refusedCallChangesOnlyItsSession(t: *const Transition, its_case: *bool) ?[]const u8 {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    const code = refusalOf(reply) orelse return null;
    its_case.* = true;
    if (t.out.effects.len != 0) return "a refused call put out an effect";
    if (!sameBut(t, &.{ "sessions", "last_input", "last_event" })) return "a refused call changed more than its session";
    for (t.before.sessions.constSlice(), 0..) |*row, i| {
        if (i >= t.after.sessions.len) return "a refused call removed a session";
        const now = &t.after.sessions.items[i];
        if (row.id != now.id) return "a refused call changed the table of sessions";
        if (row.id == r.session) continue;
        if (!same.eql(@TypeOf(row.*), row, now)) return "a refused call changed another session than its own";
    }
    if (t.after.sessions.len != t.before.sessions.len) return "a refused call added a session";
    var it = eventsOf(t);
    const record = it.next() orelse return "a refused call put out no `call_refused`";
    switch (record.event) {
        .call_refused => |e| if (e.session != r.session or e.number != r.number or e.code != code) return "`call_refused` names another call or failure than the one refused",
        .session_registered, .session_evicted, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => return "a refused call put out another event than `call_refused`",
        .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => return "a refused call put out another event than `call_refused`",
        .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => return "a refused call put out another event than `call_refused`",
        .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => return "a refused call put out another event than `call_refused`",
    }
    if (it.next() != null) return "a refused call put out more than `call_refused`";
    return null;
}

/// The computer whose current helper the input says the engine reaches again.
fn relistened(t: *const Transition) ?ids.ComputerId {
    const l = switch (t.input.*) {
        .observation => |*o| switch (o.*) {
            .helper_listening => |*l| l,
            .link_requested, .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .listeners_seen, .computer_paused => return null,
        },
        .register, .request, .driver, .clock, .extension_part => return null,
    };
    const row = rowOf(&t.before.computers, l.computer) orelse return null;
    // A computer being made or dropped takes no operation but the one that makes or drops it.
    if (moves.beingMadeOrDropped(row.state)) return null;
    return if (row.helper_gen == l.helper_gen) l.computer else null;
}

/// Whether an operation under way is what it was. Only two things of it ever change: that its
/// one-shot port forwarded its response, when the input is the observation that says so, and
/// its next step, when the input is its driver's answer that calls for one.
fn sameOperation(t: *const Transition, was: *const Operation, now: *const Operation) bool {
    if (same.eql(Operation, was, now)) return true;
    if (advancedOperation(t)) |op| {
        if (op.id == was.id) return now.id == was.id and same.eql(core.Work, &nextStep(t, was).work, &now.work) and
            ids.raw(now.effect) >= t.before.next.effect;
    }
    // An Allow & add answer's rule a narrowing took in: the change goes on as a narrowing.
    if (was.computer()) |computer| if (carriedRule(t.before, computer, was)) |r| {
        var expected = was.*;
        switch (expected.work) {
            .change_rules => |*w| w.narrowing = true,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .answer_ask => {},
            .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        }
        const taken = for (t.after.rules.constSlice()) |*row| {
            if (row.computer == computer and row.rule.id.eql(&r.id)) break true;
        } else false;
        if (taken and same.eql(Operation, &expected, now)) return true;
    };
    // A wait that passed: the effect goes out again, as it was.
    if (reissued(t, was)) {
        var expected = was.*;
        clearWait(&expected);
        if (same.eql(Operation, &expected, now)) return true;
    }
    // An answer to a helper the engine reaches again: its tries count from zero, and one
    // waiting out its pause goes at once.
    if (relistened(t)) |computer| switch (was.work) {
        .answer_ask => |*w| if (w.computer == computer) {
            var expected = was.*;
            expected.work.answer_ask.retry.tries = 0;
            if (w.retry.wait_until != null) expected.work.answer_ask.retry.wait_until = t.before.awake_ns;
            if (same.eql(Operation, &expected, now)) return true;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    // A deletion leaves out a computer that stopped or was dropped: it holds the value no more.
    switch (was.work) {
        .delete_secret => |*w| {
            var expected = was.*;
            var holders = w.holders;
            var k: usize = 0;
            while (k < holders.len) {
                if (stillHolds(t, holders.items[k])) k += 1 else holders.orderedRemove(k);
            }
            // And takes in a computer handed the secret since: it starts, or comes back from a
            // restore with a helper.
            for (t.after.holders.constSlice()) |*h| {
                if (h.secret != w.secret) continue;
                const was_held = for (t.before.holders.constSlice()) |*b| {
                    if (b.secret == h.secret and b.computer == h.computer) break true;
                } else false;
                if (!was_held) holders.append(h.computer) catch return false;
            }
            expected.work.delete_secret.holders = holders;
            if (same.eql(Operation, &expected, now)) return true;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    }
    const port = switch (t.input.*) {
        .observation => |o| switch (o) {
            .port_finished => |ref| ref.port,
            .link_requested, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => return false,
        },
        .register, .request, .driver, .clock, .extension_part => return false,
    };
    var expected = was.*;
    switch (expected.work) {
        .bind_callback => |*w| if (w.port.port == port) {
            w.port_finished = true;
        },
        .open_port => |*w| if (w.port.port == port) {
            w.port_finished = true;
        },
        .close_port => |*w| if (w.port == port) {
            w.port_finished = true;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    }
    return same.eql(Operation, &expected, now);
}

/// The bind or close under way before the input, `id`, that a tick ends as its last try did: its
/// wait passed, and its link is no longer wanted once the tick expired what it expires, or its
/// helper is no longer the computer's.
fn endedOnTick(t: *const Transition, id: ids.OperationId) ?*const Operation {
    switch (t.input.*) {
        .clock => {},
        // A close waiting to be asked again ends with the stop or the swap that held its
        // computer, once its helper is no longer the computer's.
        .driver => {
            const held = (endedOperation(t) orelse return null).holds() orelse return null;
            const was = rowOf(&t.before.operations, id) orelse return null;
            if (was.waitingUntil() == null) return null;
            return switch (was.work) {
                .close_port => |w| if (w.computer != held) null else if (rowOf(&t.after.computers, w.computer)) |c| (if (c.helper_gen == w.helper_gen and mayRun(c.state)) null else was) else was,
                else => null,
            };
        },
        // Or with a helper's exit that ends the run of a computer no operation holds.
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                const was = rowOf(&t.before.operations, id) orelse return null;
                if (was.waitingUntil() == null) return null;
                return switch (was.work) {
                    .close_port => |w| if (w.computer != e.computer) null else if (rowOf(&t.after.computers, w.computer)) |c| (if (c.helper_gen == w.helper_gen and mayRun(c.state)) null else was) else was,
                    else => null,
                };
            },
            .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => return null,
        },
        .register, .request, .extension_part => return null,
    }
    const was = rowOf(&t.before.operations, id) orelse return null;
    const wait = was.waitingUntil() orelse return null;
    if (wait > t.after.awake_ns) return null;
    return switch (was.work) {
        .bind_callback => |*w| if (!w.port_finished and stillWanted(t.after, w)) null else was,
        // A close whose port already forwarded or whose helper is gone, stopped or replaced by a swap.
        .close_port => |w| if (w.port_finished) was else if (rowOf(&t.after.computers, w.computer)) |c| (if (c.helper_gen == w.helper_gen and mayRun(c.state)) null else was) else was,
        else => null,
    };
}

/// Whether `was`, under way before the input, is a close the change ends with the operation that
/// held its computer: it waits to be asked again, and its helper is no longer the computer's
/// once the change is made.
fn retired(t: *const Transition, c: *const Change, was: *const Operation) bool {
    const computer = c.retires orelse return false;
    const w = switch (was.work) {
        .close_port => |w| w,
        else => return false,
    };
    if (w.computer != computer or was.waitingUntil() == null) return false;
    const row = rowOf(&t.before.computers, computer) orelse return false;
    const state = c.state orelse row.state;
    const gen = c.helper_gen orelse row.helper_gen;
    return !(gen == w.helper_gen and mayRun(state));
}

/// The close the port `port` of the state before is ended by, when `c` retires it.
fn retiredPort(t: *const Transition, c: *const Change, port: ids.PortId) bool {
    for (t.before.operations.constSlice()) |*was| switch (was.work) {
        .close_port => |w| if (w.port == port and retired(t, c, was)) return true,
        else => {},
    };
    return false;
}

/// Whether the browser may still be sent to a bind's link in `state`, as the core reads it on a
/// tick: the link waits, its time has not passed, and the run that asked goes on, not closed.
fn stillWanted(state: *const State, w: *const core.Binding) bool {
    if (state.awake_ns >= w.requested_awake_ns +| limits.link_ttl_ns) return false;
    if (rowOf(&state.links, w.link.link) == null) return false;
    const c = rowOf(&state.computers, w.port.computer) orelse return false;
    return c.helper_gen == w.helper_gen and moves.listens(c.state) and c.network_mode != .closed;
}

/// Whether the input is a tick of the clock that puts `op`'s waiting effect out again.
fn reissued(t: *const Transition, op: *const Operation) bool {
    switch (t.input.*) {
        .clock => {},
        .register, .request, .driver, .observation, .extension_part => return false,
    }
    const wait = op.waitingUntil() orelse return false;
    return wait <= t.after.awake_ns;
}

fn clearWait(op: *Operation) void {
    if (op.retry()) |r| r.wait_until = null;
}

/// Whether `computer` still may hold a secret's value after the input: it was not dropped, and
/// is not now stopped where it was not before.
fn stillHolds(t: *const Transition, computer: ids.ComputerId) bool {
    const now = rowOf(&t.after.computers, computer) orelse return false;
    const was = rowOf(&t.before.computers, computer) orelse return true;
    return now.state != .stopped or was.state == .stopped;
}

/// What an operation is once its driver's answer moved it to its next step: a save taken, or
/// the same work asked again.
fn nextStep(t: *const Transition, was: *const Operation) Operation {
    var next = was.*;
    const result = resultOf(t) orelse return next;
    const ok = switch (result.outcome) {
        .ok => true,
        .failed, .gave_up => false,
    };
    switch (next.work) {
        .restore => |*w| if (ok) {
            w.save.taken = true;
            // The swap launches a helper of its own in a computer that ran, of the next
            // generation never given out.
            if (w.before == .running or w.before == .paused) {
                if (markOfBefore(t.before, w.computer)) |m| w.helper_gen = m.last_helper_gen + 1;
            }
        },
        .control => |*w| if (w.save) |*save| if (ok) {
            save.taken = true;
        } else if (unsavedDrop(was, result.outcome) != null) {
            w.save = null;
        },
        .set_mode => |*w| waits(&w.retry, t.before.awake_ns),
        .revoke_host => |*w| waits(&w.retry, t.before.awake_ns),
        .unread_host => |*w| waits(&w.retry, t.before.awake_ns),
        .revoke_service => |*w| waits(&w.retry, t.before.awake_ns),
        .detach_secret => |*w| waits(&w.retry, t.before.awake_ns),
        .delete_secret => |*w| waits(&w.retry, t.before.awake_ns),
        .bind_callback => |*w| {
            waits(&w.retry, t.before.awake_ns);
            if (result.outcome == .gave_up) w.maybe_bound = true;
        },
        .close_port => |*w| waits(&w.retry, t.before.awake_ns),
        .change_rules => |*w| waits(&w.retry, t.before.awake_ns),
        .apply_extension => |*w| waits(&w.retry, t.before.awake_ns),
        .answer_ask => |*w| waits(&w.retry, t.before.awake_ns),
        .setup, .fork, .allow_host, .read_host, .attach_secret, .grant_service => {},
        .create_checkpoint, .open_link, .open_port, .import_files => {},
    }
    return next;
}

/// A failed effect asked again: one more try, counted up to `limits.retries_max`, out once the
/// clock reaches `now` plus the try's wait, the first `limits.retry_first_ns`, each one twice the
/// one before, and none longer than `limits.retry_wait_max_ns`.
fn waits(r: *core.effects.Retry, now: u64) void {
    var wait: u64 = limits.retry_first_ns;
    for (0..r.tries) |_| wait +|= wait;
    r.wait_until = now +| @min(wait, limits.retry_wait_max_ns);
    if (r.tries < limits.retries_max) r.tries += 1;
}

/// Whether a helper may run in `computer` before the input: a narrowing of its policy is asked
/// of it until it applies it.
fn mayRunIn(before: *const Before, computer: ids.ComputerId) bool {
    const row = rowOf(&before.computers, computer) orelse return false;
    return mayRun(row.state);
}

/// Whether the browser may still be sent to a bind's link: it waits, its time has not passed,
/// and the run that asked goes on, not closed.
fn bindWanted(before: *const Before, w: *const core.Binding) bool {
    if (before.awake_ns >= w.requested_awake_ns +| limits.link_ttl_ns) return false;
    if (rowOf(&before.links, w.link.link) == null) return false;
    const c = rowOf(&before.computers, w.port.computer) orelse return false;
    return c.helper_gen == w.helper_gen and moves.listens(c.state) and c.network_mode != .closed;
}

/// Whether the driver's answer to `op`, in the state before it, moves it to a next step rather
/// than ending it: a save taken, or one a drop goes on without; a narrowing while a helper may
/// run, or a deletion, that failed; a bind still wanted that failed, within its tries.
pub fn goesOn(before: *const Before, op: *const Operation, result: *const core.effects.DriverResult) bool {
    if (unsavedDrop(op, result.outcome) != null) return true;
    const outcome = outcomeOf(result.*);
    const failed = outcome != .done;
    return switch (op.work) {
        .restore => |w| !w.save.taken and outcome == .done,
        .control => |w| if (w.save) |save| !save.taken and outcome == .done else false,
        .set_mode => |w| failed and w.narrowing and mayRunIn(before, w.change.computer),
        .change_rules => |*w| failed and w.narrowing and mayRunIn(before, w.change.computer),
        .apply_extension => |*w| failed and w.narrowing and mayRunIn(before, w.change.computer),
        .revoke_host => |*w| failed and mayRunIn(before, w.change.computer),
        .unread_host => |*w| failed and mayRunIn(before, w.change.computer),
        .revoke_service => |*w| failed and mayRunIn(before, w.change.computer),
        .detach_secret => |w| failed and mayRunIn(before, w.change.computer),
        .delete_secret => failed,
        .bind_callback => |*w| failed and w.retry.tries < limits.retries_max and !w.port_finished and bindWanted(before, w),
        // A close while a stop or a restore holds the computer, whose helper may outlive it.
        .close_port => |w| failed and !w.port_finished and closeKept(before, &w),
        .setup, .fork, .allow_host, .read_host, .attach_secret, .grant_service => false,
        .create_checkpoint, .open_link, .open_port, .import_files => false,
        .answer_ask => |*w| outcome == .gave_up and w.retry.tries < limits.retries_max and answerResent(before, w),
    };
}

/// The checkpoint that `outcome` says cannot be taken before the drop `op`, which goes on without
/// it: only a failure of that name does so, and only of a drop whose save is still to be taken.
pub fn unsavedDrop(op: *const Operation, outcome: core.effects.DriverOutcome) ?ids.CheckpointId {
    switch (outcome) {
        .failed => |f| if (f != .cannot_save) return null,
        .ok, .gave_up => return null,
    }
    return switch (op.work) {
        .control => |w| if (w.save) |save| (if (save.taken) null else save.checkpoint) else null,
        .setup, .fork, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => null,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => null,
    };
}

/// Whether a close of a port in the helper of `w.helper_gen` is asked again: that helper is
/// still the computer's and may hold the port, and the close must hold: the computer does not
/// listen, nobody asked for the close, or no pre-grant covers the port it opened (`MustClose`).
fn closeKept(before: *const Before, w: *const @FieldType(core.Work, "close_port")) bool {
    const row = rowOf(&before.computers, w.computer) orelse return false;
    if (row.helper_gen != w.helper_gen or !mayRun(row.state)) return false;
    const port = rowOf(&before.ports, w.port) orelse return false;
    return !moves.listens(row.state) or w.must or !portWanted(before, port);
}

/// Whether a port row is still wanted: yours or a link's, or one a pre-grant still covers.
fn portWanted(before: *const Before, p: *const api.PortRow) bool {
    return switch (p.granted_by) {
        .link, .you => true,
        .pre_grant => coveredIn(before.port_grants.constSlice(), p.computer, p.guest_port),
    };
}

/// Whether going on, `op` puts its next effect out at once: a save taken does, an effect asked
/// again waits for the clock.
fn goesOnAtOnce(op: *const Operation) bool {
    return switch (op.work) {
        .restore, .control => true,
        .setup, .fork, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => false,
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => false,
    };
}

fn operationsStartAndFinishOnce(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ended = endedOperation(t);
    const advanced = advancedOperation(t);
    if (answeredOperation(t)) |op| {
        const result = resultOf(t) orelse return null;
        if (goesOn(t.before, op, &result) != (advanced != null)) return "an operation went on to a next step, or ended, against what its work and its driver's answer say";
    }
    var at_once: usize = 0;
    if (advanced) |op| {
        const now = rowOf(&t.after.operations, op.id) orelse return "an operation that went on is not under way";
        if (now.effect == op.effect) return "an operation went on with the effect its driver already answered";
        const row = now.effectRow();
        var issued = false;
        for (t.out.effects.constSlice()) |*effect| {
            if (same.eql(core.EffectRow, effect, &row)) issued = true;
        }
        if (goesOnAtOnce(op)) {
            if (!issued) return "an operation went on without its next effect";
            at_once = 1;
        } else if (issued or now.waitingUntil() == null) return "an effect asked again went out before its wait";
    }
    // Each effect a tick puts out again is of an operation whose wait passed, and it is out.
    var again: usize = 0;
    for (t.before.operations.constSlice()) |*was| {
        if (!reissued(t, was)) continue;
        const now = rowOf(&t.after.operations, was.id) orelse continue;
        if (now.waitingUntil() != null) continue;
        const row = now.effectRow();
        for (t.out.effects.constSlice()) |*effect| {
            if (same.eql(core.EffectRow, effect, &row)) again += 1;
        }
    }
    var started: usize = 0;
    var finished: usize = 0;
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .operation_started => |e| {
                started += 1;
                if (rowOf(&t.before.operations, e.op) != null) return "an operation under way started again";
                if (ids.raw(e.op) < t.before.next.operation) return "an operation started under a number already given";
                const op = rowOf(&t.after.operations, e.op) orelse return "an operation that started is not under way";
                const computer = op.computer();
                if (e.kind != op.kind() or !same.eql(?ids.ComputerId, &e.computer, &computer) or e.holds_computer != (op.holds() != null)) {
                    return "`operation_started` tells another operation than the one under way";
                }
                const row = op.effectRow();
                var issued = false;
                for (t.out.effects.constSlice()) |*effect| {
                    if (same.eql(core.EffectRow, effect, &row)) issued = true;
                }
                if (!issued) return "an operation started without its effect";
            },
            .operation_finished => |e| {
                // A bind waiting to be asked again whose link is no longer wanted ends on the
                // tick, as its last try did.
                if (endedOnTick(t, e.op)) |op| {
                    const about = op.computer();
                    if (!same.eql(?ids.ComputerId, &e.computer, &about)) return "an operation finished names another computer than the one it was about";
                    if (rowOf(&t.after.operations, e.op) != null) return "an operation that finished is still under way";
                    const maybe_bound = switch (op.work) {
                        .bind_callback => |*w| w.maybe_bound,
                        else => false,
                    };
                    const expected: api.OperationOutcome = .{ .failed = if (maybe_bound) .outcome_unknown else .driver_failed };
                    if (!same.eql(api.OperationOutcome, &e.outcome, &expected)) return "a bind no longer wanted did not end as its last try did";
                    continue;
                }
                finished += 1;
                const op = ended orelse return "an operation finished that no driver's result names";
                if (op.id != e.op) return "another operation finished than the one its driver answered";
                const about = op.computer();
                if (!same.eql(?ids.ComputerId, &e.computer, &about)) return "an operation finished names another computer than the one it was about";
                if (rowOf(&t.after.operations, e.op) != null) return "an operation that finished is still under way";
                const result = resultOf(t) orelse return "an operation finished that no driver's result names";
                const expected = endedAs(t.before, op, result);
                if (!same.eql(api.OperationOutcome, &e.outcome, &expected)) return "an operation did not end as its driver said";
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host => {},
            .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved => {},
            .port_opening, .port_state, .port_closed, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
        }
    }
    // An operation started or finished, or a driver said something of one.
    if (started != 0 or finished != 0 or resultOf(t) != null) its_case.* = true;
    if (t.out.effects.len != started + at_once + again) return "an effect was put out for no operation that started, went on or waited";
    if (finished > 1) return "an operation finished twice";
    if (ended) |_| {
        if (finished != 1) return "the result of an operation's driver did not end it";
    } else if (advanced != null) {
        if (finished != 0) return "an operation that went on finished";
    } else if (resultOf(t) != null and t.out.changed) {
        return "a driver's result for no operation under way changed the state";
    }
    // Both tables are in the order their operations started: what is only in the first finished,
    // what is only in the second started.
    const before = t.before.operations.constSlice();
    const after = t.after.operations.constSlice();
    var i: usize = 0;
    var j: usize = 0;
    var gone: usize = 0;
    var new: usize = 0;
    while (i < before.len or j < after.len) {
        if (j == after.len or (i < before.len and ids.raw(before[i].id) < ids.raw(after[j].id))) {
            if (endedOnTick(t, before[i].id) != null) {
                i += 1;
                continue;
            }
            const op = ended orelse return "an operation is no longer under way and did not finish";
            if (op.id != before[i].id) return "an operation is no longer under way and did not finish";
            gone += 1;
            i += 1;
        } else if (i == before.len or ids.raw(after[j].id) < ids.raw(before[i].id)) {
            new += 1;
            j += 1;
        } else {
            if (!sameOperation(t, &before[i], &after[j])) return "an operation under way changed";
            i += 1;
            j += 1;
        }
    }
    if (gone != finished) return "an operation is no longer under way and did not finish";
    if (new != started) return "an operation is under way and never started";
    return null;
}

const Controlled = struct { control: moves.Control, computer: ids.ComputerId };

/// The control a call is, when it is one.
fn controlOf(call: *const input.Call) ?Controlled {
    return switch (call.*) {
        .computers_start => |a| .{ .control = .start, .computer = a.computer },
        .computers_stop => |a| .{ .control = .stop, .computer = a.computer },
        .computers_pause => |a| .{ .control = .pause, .computer = a.computer },
        .computers_resume => |a| .{ .control = .@"resume", .computer = a.computer },
        .computers_drop => |a| .{ .control = .drop, .computer = a.computer },
        .computers_setup, .computers_import, .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove => null,
        .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete => null,
        .checkpoints_create, .checkpoints_restore, .checkpoints_fork => null,
        .links_approve, .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => null,
    };
}

/// Whether any event of the input is the removal of `computer`.
pub fn dropped(t: *const Transition, computer: ids.ComputerId) bool {
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .computer_dropped => |e| if (e.computer == computer) return true,
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_checkpoint => {},
            .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
            .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
        }
    }
    return false;
}

fn computersMoveByTheTable(t: *const Transition, its_case: *bool) ?[]const u8 {
    if (carriedOut(t)) |r| {
        if (controlOf(&r.call)) |c| {
            const reply = replyOf(t) orelse return null;
            its_case.* = true;
            const was = rowOf(&t.before.computers, c.computer) orelse {
                if (!refusedWith(reply, &.{.unknown_computer})) return "a control of a computer the state does not hold was not refused";
                return null;
            };
            if (refusedWith(reply, &.{.unknown_computer})) return "a control of a computer the state holds was refused as of one it does not hold";
            // Something is under way on the computer: the core says so before it reads the
            // table. Nothing is: the table alone decides.
            if (underWay(t.before, &r.call)) {
                if (!refusedWith(reply, &.{.operation_under_way})) return "a control of a computer with something under way on it was not refused";
                return null;
            }
            if (refusedWith(reply, &.{.operation_under_way})) return "a control was refused as under way with nothing under way on its computer";
            switch (moves.step(c.control, was.state)) {
                .refused => |code| if (!refusedWith(reply, &.{code})) return "a control the table refuses was not refused with its failure",
                .moves => |m| switch (reply.*) {
                    .refused => |code| switch (code) {
                        // A stop starts the close of each open port with itself.
                        .table_full => if (!noRoom(t.before, &r.call)) return "a control was refused for room while there was room",
                        .engine_unreachable, .version_unsupported, .unauthenticated, .invalid_input, .session_evicted, .number_too_low, .changed_since_shown, .unknown_extension, .shipped_with_ravine, .extension_enabled, .manifest_refused, .already_imported, .extension_installed, .extension_not_installed, .rule_id_taken, .port_grant_overlaps, .unknown_port_grant => return "a control the table lets through was refused with a failure that is not its own",
                        .content_differs, .source_full, .record_behind, .outcome_unknown, .not_allowed => return "a control the table lets through was refused with a failure that is not its own",
                        .disk_too_small, .unknown_computer, .invalid_state, .operation_under_way, .computer_running, .invalid_host => return "a control the table lets through was refused with a failure that is not its own",
                        .duplicate_secret_name, .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy => return "a control the table lets through was refused with a failure that is not its own",
                        .expired, .unknown_port, .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged => return "a control the table lets through was refused with a failure that is not its own",
                        .log_damaged, .driver_failed, .unknown_panel, .panel_refused, .invalid_port, .service_granted, .unknown_service, .once_only => return "a control the table lets through was refused with a failure that is not its own",
                        .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import => return "a control the table lets through was refused with a failure that is not its own",
                    },
                    .accepted => {
                        if (was.op != null) return "a control started on a computer an operation holds";
                        const now = rowOf(&t.after.computers, c.computer) orelse return "a control removed its computer before its driver answered";
                        if (now.state != m.during) return "a control did not put its computer in the state the table says";
                        const holder = now.op orelse return "a control does not hold its computer";
                        const op = rowOf(&t.after.operations, holder) orelse return "a control does not hold its computer";
                        switch (op.work) {
                            .control => |w| if (w.control != c.control or w.computer != c.computer or w.before != was.state) return "a control does not keep the state its computer was in",
                            .setup, .fork, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => return "a control started another operation than itself",
                            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback => return "a control started another operation than itself",
                            .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => return "a control started another operation than itself",
                        }
                    },
                },
            }
        }
    }
    // The end of an operation that holds a computer: where the table says, for what its driver
    // answered.
    const op = endedOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    const outcome = outcomeOf(result);
    const held = op.holds() orelse return null;
    its_case.* = true;
    const was = rowOf(&t.before.computers, held) orelse return "an operation held a computer the state did not hold";
    const end: moves.End = switch (op.work) {
        // A computer set up with a copy-in starts at once.
        .setup => |*w| switch (outcome) {
            .done => .{ .state = if (w.copy_in != null) .starting else .stopped },
            .failed, .gave_up => .removed,
        },
        .fork => switch (outcome) {
            .done => .{ .state = .stopped },
            .failed, .gave_up => .removed,
        },
        .control => |w| moves.end(w.control, w.before, outcome),
        // Restored or not, the computer is in the state it was in; a swap that gave up, of a
        // computer it would start again, leaves it not observed.
        .restore => |w| switch (outcome) {
            .done, .failed => .{ .state = w.before },
            .gave_up => .{ .state = if (swapRan(&w, outcome)) .not_observed else w.before },
        },
        .create_checkpoint, .import_files => .{ .state = was.state },
        .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret, .delete_secret => return null,
        .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .grant_service, .revoke_service => return null,
    };
    switch (end) {
        .removed => {
            if (rowOf(&t.after.computers, held) != null) return "a computer the table removes is still there";
            if (!dropped(t, held)) return "a computer was removed and no `computer_dropped` says so";
        },
        .state => |to| {
            // A helper that exited while the operation held the computer leaves it stopped.
            const exited = exitedAtEnd(t.before, op, if (resultOf(t)) |r| outcomeOf(r) else .done);
            const state = if (exited and showsAHelper(to)) api.ComputerState.stopped else to;
            const now = rowOf(&t.after.computers, held) orelse return "a computer the table keeps was removed";
            if (now.state != state) return "a computer did not end in the state the table says";
            // Held from now on only by the step a copy-in goes on with, which the input starts.
            if (now.op) |holder| if (ids.raw(holder) < t.before.next.operation) return "a computer is still held by an operation that ended";
        },
    }
    return null;
}

/// Whether the input is the end of an operation that removes `computer`: its drop, done, or
/// its setup or fork, failed, which never made it.
fn removedByItsOperation(t: *const Transition, computer: ids.ComputerId) bool {
    const op = endedOperation(t) orelse return false;
    const result = resultOf(t) orelse return false;
    const outcome = outcomeOf(result);
    return switch (op.work) {
        .setup => |*w| w.computer == computer and outcome != .done,
        .fork => |*w| w.fork == computer and outcome != .done,
        .control => |w| w.computer == computer and w.control == .drop and outcome == .done,
        .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret, .delete_secret, .apply_extension, .grant_service, .revoke_service => false,
        .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .import_files => false,
    };
}

fn computersArePeers(t: *const Transition, its_case: *bool) ?[]const u8 {
    // Nothing removes a computer but its own drop, or the failure of what was making it.
    for (t.before.computers.constSlice()) |*was| {
        if (rowOf(&t.after.computers, was.id) != null) continue;
        its_case.* = true;
        if (!removedByItsOperation(t, was.id)) return "a computer was removed by something else than its drop, or its setup or fork that failed";
    }
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    switch (r.call) {
        // Any number of computers are set up, each under a name no other computer holds.
        .computers_setup => |*a| {
            its_case.* = true;
            const taken = for (t.before.computers.constSlice()) |*c| {
                if (c.name.eql(&a.name)) break true;
            } else false;
            if (refusalOf(reply)) |code| {
                if (code == .invalid_input) {
                    if (!taken) return "a setup was refused under a name no computer holds";
                } else if (code != .table_full) return "a setup was refused for another reason than its name or room";
            } else if (taken) return "a setup was accepted under a name a computer holds";
        },
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove => {},
        .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach => {},
        .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork => {},
        .links_approve, .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => {},
    }
    // A computer set up names no source; a fork names the computer and the checkpoint it was
    // made from.
    for (t.after.computers.constSlice()) |*now| {
        if (rowOf(&t.before.computers, now.id) != null) continue;
        its_case.* = true;
        switch (r.call) {
            .computers_setup => if (now.parent_computer != null or now.parent_checkpoint != null) return "a computer set up from nothing names a source",
            .checkpoints_fork => |*a| {
                const source = now.parent_computer orelse return "a fork names no computer it was made from";
                if (source != a.computer) return "a fork names another computer than the one it was made from";
                const parent = now.parent_checkpoint orelse return "a fork names no checkpoint it was made from";
                if (parent != a.checkpoint) return "a fork names another checkpoint than the one it was made from";
            },
            .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => {},
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach => {},
            .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore => {},
            .links_approve, .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => {},
        }
    }
    return null;
}

/// Whether `checkpoint` is one the core has to refuse: never handed out, being made, or one
/// whose creation it remembers failed.
fn checkpointRefused(before: *const Before, checkpoint: ids.CheckpointId) bool {
    if (ids.raw(checkpoint) == 0 or ids.raw(checkpoint) >= before.next.checkpoint) return true;
    for (before.failed_checkpoints.constSlice()) |failed| {
        if (failed == checkpoint) return true;
    }
    for (before.operations.constSlice()) |*op| {
        switch (op.work) {
            .create_checkpoint => |*w| if (w.checkpoint == checkpoint) return true,
            // A save a restore or a drop is still taking.
            .restore => |*w| if (!w.save.taken and w.save.checkpoint == checkpoint) return true,
            .control => |*w| if (w.save) |save| {
                if (!save.taken and save.checkpoint == checkpoint) return true;
            },
            .setup, .fork, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        }
    }
    return false;
}

fn checkpointsKeepTheirLineage(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ended = endedOperation(t);
    var reached: ?api.ComputerCheckpoint = null;
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .computer_checkpoint => |e| {
                its_case.* = true;
                if (reached != null) return "one input took a computer to two checkpoints";
                reached = e;
                const was = rowOf(&t.before.computers, e.computer) orelse return "a computer the state did not hold reached a checkpoint";
                const now = rowOf(&t.after.computers, e.computer) orelse return "a computer reached a checkpoint and is gone";
                // A fork that has no checkpoint of its own yet is at the one it was made from.
                const parent = was.last_checkpoint orelse was.parent_checkpoint;
                if (!same.eql(?ids.CheckpointId, &e.parent, &parent)) return "`computer_checkpoint` names another parent than the checkpoint the computer was at";
                const at = now.last_checkpoint orelse return "a computer that reached a checkpoint is at none";
                if (at != e.checkpoint) return "a computer is not at the checkpoint it reached";
                const op = answeredOperation(t) orelse return "a computer reached a checkpoint no driver made or restored";
                const result = resultOf(t) orelse return "a computer reached a checkpoint no driver made or restored";
                switch (result.outcome) {
                    .ok => {},
                    .failed, .gave_up => return "a computer reached a checkpoint its driver failed to make or restore",
                }
                switch (op.work) {
                    .create_checkpoint => |*w| {
                        if (w.computer != e.computer or w.checkpoint != e.checkpoint) return "a computer reached another checkpoint than the one made";
                        if (!e.taken or !same.eql(?api.Label, &e.label, &w.label)) return "a checkpoint made is not told taken, with the label it was asked for";
                    },
                    // A restore's save, taken before its swap, then the checkpoint it goes back to.
                    .restore => |w| if (w.save.taken) {
                        if (w.computer != e.computer or w.checkpoint != e.checkpoint) return "a computer reached another checkpoint than the one restored";
                        if (e.taken or e.label != null) return "a checkpoint gone back to is told taken, or with a label";
                    } else {
                        if (w.computer != e.computer or w.save.checkpoint != e.checkpoint) return "a restore's save is another checkpoint than the one it takes";
                        if (!e.taken or e.label != null) return "a restore's save is not told taken, with no label";
                    },
                    // A drop's save, taken before the drop.
                    .control => |w| {
                        const save = w.save orelse return "a computer reached a checkpoint no driver made or restored";
                        if (save.taken or w.computer != e.computer or save.checkpoint != e.checkpoint) return "a drop's save is another checkpoint than the one it takes";
                        if (!e.taken or e.label != null) return "a drop's save is not told taken, with no label";
                    },
                    .setup, .fork, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => return "a computer reached a checkpoint no driver made or restored",
                    .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => return "a computer reached a checkpoint no driver made or restored",
                }
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
            .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
        }
    }
    for (t.after.computers.constSlice()) |*now| {
        if (rowOf(&t.before.computers, now.id)) |was| {
            if (same.eql(?ids.CheckpointId, &was.last_checkpoint, &now.last_checkpoint)) continue;
            const e = reached orelse return "a computer is at another checkpoint and no `computer_checkpoint` says so";
            if (e.computer != now.id) return "a computer is at another checkpoint and no `computer_checkpoint` says so";
        } else {
            // A new computer: one set up starts from nothing, a fork from the checkpoint it was made of.
            its_case.* = true;
            if (now.last_checkpoint != null) return "a new computer has a checkpoint of its own";
            const r = carriedOut(t) orelse return "a computer was added by no call";
            switch (r.call) {
                .computers_setup => if (now.parent_checkpoint != null) return "a computer set up from nothing has a parent checkpoint",
                .checkpoints_fork => |*a| {
                    const parent = now.parent_checkpoint orelse return "a fork has no parent checkpoint";
                    if (parent != a.checkpoint) return "a fork's parent is another checkpoint than the one it was made from";
                    if (checkpointRefused(t.before, a.checkpoint)) return "a fork was made from a checkpoint that failed, is being made or was never made";
                    if (rowOf(&t.before.computers, a.computer) == null) return "a fork was made from a computer the state does not hold";
                },
                .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return "a computer was added by a call that makes none",
                .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach => return "a computer was added by a call that makes none",
                .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore, .links_approve => return "a computer was added by a call that makes none",
                .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return "a computer was added by a call that makes none",
            }
        }
    }
    // The checkpoints the core remembers failed: only a creation that failed adds one.
    const failed_now = t.after.failed_checkpoints.constSlice();
    const failed_creation: ?ids.CheckpointId = blk: {
        const result = resultOf(t) orelse break :blk null;
        // The save a drop goes on without.
        if (advancedOperation(t)) |op| break :blk unsavedDrop(op, result.outcome);
        const op = ended orelse break :blk null;
        switch (result.outcome) {
            .ok => break :blk null,
            .failed, .gave_up => {},
        }
        // A creation that failed, or the save of a restore or a drop that was not taken.
        break :blk switch (op.work) {
            .create_checkpoint => |*w| w.checkpoint,
            .restore => |w| if (w.save.taken) null else w.save.checkpoint,
            .control => |w| if (w.save) |save| (if (save.taken) null else save.checkpoint) else null,
            .setup, .fork, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => null,
            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => null,
        };
    };
    if (failed_creation) |checkpoint| {
        its_case.* = true;
        // It is remembered after those remembered before it, the oldest of which a full table
        // forgets.
        if (!rememberedAs(t.before.failed_checkpoints.constSlice(), failed_now, checkpoint)) return "a checkpoint that failed is not remembered as failed, after those that failed before it";
    } else if (!rememberedAs(t.before.failed_checkpoints.constSlice(), failed_now, null)) {
        return "the checkpoints remembered as failed changed with no creation failing";
    }
    // A restore or a fork of a checkpoint the core has to refuse is refused for it, and of no
    // other checkpoint. The core says first that the computer is not held, then that something
    // is under way on it: each only when it is so.
    if (carriedOut(t)) |r| {
        const reply = replyOf(t) orelse return null;
        const asked: ids.CheckpointId, const computer: ids.ComputerId = switch (r.call) {
            .checkpoints_restore => |a| .{ a.checkpoint, a.computer },
            .checkpoints_fork => |*a| .{ a.checkpoint, a.computer },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return null,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return null,
            .secrets_delete, .checkpoints_create, .links_approve, .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return null,
        };
        its_case.* = true;
        const held = rowOf(&t.before.computers, computer) != null;
        const under_way = underWay(t.before, &r.call);
        const refused = checkpointRefused(t.before, asked);
        if (refusedWith(reply, &.{.unknown_computer}) and held) return "a restore or a fork of a computer the state holds was refused as of one it does not hold";
        if (refusedWith(reply, &.{.operation_under_way}) and !under_way) return "a restore or a fork was refused as under way with nothing under way on its computer";
        if (refusedWith(reply, &.{.unknown_checkpoint}) and !refused) return "a restore or a fork of a checkpoint that was made was refused as of one that was not";
        if (!refused) return null;
        // A fork of a computer not observed is refused for that first.
        const unobserved = if (rowOf(&t.before.computers, computer)) |c| c.state == .not_observed and r.call == .checkpoints_fork else false;
        if (!held) {
            if (!refusedWith(reply, &.{.unknown_computer})) return "a restore or a fork of a computer the state does not hold was not refused";
        } else if (unobserved and refusedWith(reply, &.{.invalid_state})) {
            return null;
        } else if (under_way) {
            if (!refusedWith(reply, &.{.operation_under_way})) return "a restore or a fork of a computer with something under way on it was not refused";
        } else if (!refusedWith(reply, &.{.unknown_checkpoint})) {
            return "a restore or a fork of a checkpoint that failed, is being made or was never made was not refused";
        }
    }
    return null;
}

/// Whether `after` holds the checkpoints remembered as failed in `before`, then `failed` when
/// one just failed. A full table forgets its oldest to remember a new one.
fn rememberedAs(before: []const ids.CheckpointId, after: []const ids.CheckpointId, failed: ?ids.CheckpointId) bool {
    const new = failed orelse return std.mem.eql(ids.CheckpointId, before, after);
    const kept = if (before.len == limits.failed_checkpoints) before[1..] else before;
    if (after.len != kept.len + 1) return false;
    return std.mem.eql(ids.CheckpointId, kept, after[0..kept.len]) and after[kept.len] == new;
}

/// The first port the engine gives, from `from` past `limits.host_port_first` and around, that
/// none of `ports` holds and no computer of `computers` is granted as a service, nor has a grant
/// or a revoke of under way in `operations`; past the given ones when all are held.
fn freeHostPort(ports: []const api.PortRow, computers: []const api.ComputerRow, operations: []const Operation, from: u16) u16 {
    var k: usize = 0;
    while (k < limits.host_ports) : (k += 1) {
        const port: u16 = @intCast(limits.host_port_first + (from + k) % limits.host_ports);
        var taken = false;
        for (ports) |*held| {
            if (held.host_port == port) taken = true;
        }
        if (!taken and !serviceOfAny(computers, operations, port)) return port;
    }
    return limits.host_port_first + limits.host_ports;
}

/// Whether a computer of `computers` is granted `port` of your Mac as a service, or one of
/// `operations` grants or revokes it.
fn serviceOfAny(computers: []const api.ComputerRow, operations: []const Operation, port: u16) bool {
    for (computers) |*c| {
        if (grantOf(c, port) != null) return true;
    }
    for (operations) |*op| switch (op.work) {
        .grant_service => |*w| if (w.change.port == port) return true,
        .revoke_service => |*w| if (w.change.port == port) return true,
        else => {},
    };
    return false;
}

/// Where the search for a free port of your Mac starts once `t`'s input is taken in: just past
/// the given port of a forward or a preview whose open the driver answered as refused busy, else
/// where it started before.
fn hostPortFromAfter(t: *const Transition) u16 {
    const busy = busyHostPort(t) orelse return t.before.host_port_from;
    return @intCast((busy - limits.host_port_first + 1) % limits.host_ports);
}

/// The given port of your Mac whose open `t`'s input answers as refused busy, when it does.
fn busyHostPort(t: *const Transition) ?u16 {
    const result = resultOf(t) orelse return null;
    const op = answeredOperation(t) orelse return null;
    switch (result.outcome) {
        .failed => |f| if (f != .port_busy) return null,
        .ok, .gave_up => return null,
    }
    const w = switch (op.work) {
        .open_port => |*w| w,
        else => return null,
    };
    switch (w.port.kind) {
        .forward, .preview => {},
        .oneshot_callback => return null,
    }
    if (w.port.host_port < limits.host_port_first or w.port.host_port - limits.host_port_first >= limits.host_ports) return null;
    return w.port.host_port;
}

/// The computer an operation works on or reads, as far as a removed computer is concerned.
fn worksOn(op: *const Operation, computer: ids.ComputerId) bool {
    if (op.computer()) |id| {
        if (id == computer) return true;
    }
    return switch (op.work) {
        .fork => |*w| w.source == computer,
        .setup, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .apply_extension, .grant_service, .revoke_service => false,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback => false,
        .open_port, .close_port, .change_rules, .answer_ask, .import_files => false,
    };
}

fn portsAreUniqueAndNoneLeaks(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ports = t.after.ports.constSlice();
    // A state that holds a port, or an input that removes a computer.
    if (ports.len != 0) its_case.* = true;
    // An event about a port names the computer the port belongs to.
    var it = eventsOf(t);
    while (it.next()) |record| {
        const port: ids.PortId, const computer: ids.ComputerId = switch (record.event) {
            .port_state => |e| .{ e.port, e.computer },
            .port_closed => |e| .{ e.port, e.computer },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => continue,
            .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host => continue,
            .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening => continue,
            .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => continue,
        };
        its_case.* = true;
        // A port opened by this input may close in it: its open ended at once.
        const was = rowOf(&t.before.ports, port) orelse rowOf(&t.after.ports, port) orelse continue;
        if (was.computer != computer) return "an event about a port names another computer than the port's";
    }
    for (ports, 0..) |*p, i| {
        for (ports[0..i]) |*earlier| {
            if (earlier.host_port == p.host_port) return "two ports hold one port of your Mac";
        }
        if (rowOf(&t.after.computers, p.computer) == null) return "a port belongs to a computer the state does not hold";
        if (rowOf(&t.before.ports, p.id) != null) continue;
        // A new port: its callback's own number, or the lowest one no port held when it was
        // made. A pre-grant opens one at the end of any input; you and links only by a call.
        const call: ?*const input.Call = switch (t.input.*) {
            .request => |*r| &r.call,
            .register, .driver, .observation, .clock, .extension_part => null,
        };
        switch (p.granted_by) {
            .link => if ((call == null or call.?.* != .links_approve) and !madeRoomFor(t, p)) return "a link's port was opened by another input than its approval, or the end of the close it waited for",
            .you => if (call == null or call.?.* != .ports_open) return "a port of yours was opened by another input than `ports.open`",
            .pre_grant => {},
        }
        switch (p.kind) {
            .oneshot_callback => if (p.host_port != p.guest_port) return "a callback's port is not its own number on your Mac",
            // The search starts where this input leaves it: past a port refused busy now.
            .forward, .preview => if (p.host_port != freeHostPort(ports[0..i], t.after.computers.constSlice(), t.after.operations.constSlice(), t.after.host_port_from)) return "a new port did not take the first free port of your Mac",
        }
    }
    // Nothing of a removed computer stays.
    for (t.before.computers.constSlice()) |*was| {
        if (rowOf(&t.after.computers, was.id) != null) continue;
        its_case.* = true;
        for (ports) |*p| {
            if (p.computer == was.id) return "a port of a removed computer stays";
        }
        for (t.after.links.constSlice()) |*link| {
            if (link.computer == was.id) return "a link of a removed computer stays";
        }
        for (t.after.attachments.constSlice()) |*a| {
            if (a.computer == was.id) return "an attachment of a removed computer stays";
        }
        for (t.after.operations.constSlice()) |*op| {
            if (worksOn(op, was.id)) return "an operation on a removed computer stays under way";
        }
        if (!dropped(t, was.id)) return "a computer was removed and no `computer_dropped` says so";
    }
    return null;
}

/// Whether an operation under way works on `secret`: attaches it, detaches it or deletes it.
fn worksOnSecret(op: *const Operation, secret: ids.SecretId) bool {
    return switch (op.work) {
        .attach_secret => |*w| w.change.secret == secret,
        .detach_secret => |w| w.change.secret == secret,
        .delete_secret => |*w| w.secret == secret,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .create_checkpoint => false,
        .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => false,
    };
}

fn secretsAndAttachmentsHoldTogether(t: *const Transition, its_case: *bool) ?[]const u8 {
    const attachments = t.after.attachments.constSlice();
    // A state that holds an attachment, a secret that is removed, or a call on a secret.
    if (attachments.len != 0) its_case.* = true;
    for (attachments, 0..) |*a, i| {
        if (rowOf(&t.after.secrets, a.secret) == null) return "an attachment names a secret the state does not hold";
        if (rowOf(&t.after.computers, a.computer) == null) return "an attachment names a computer the state does not hold";
        for (attachments[0..i]) |*earlier| {
            if (earlier.computer != a.computer) continue;
            if (earlier.secret == a.secret) return "a secret is attached twice to one computer";
            if (earlier.env_var.eql(&a.env_var)) return "two secrets are attached to one computer under one variable";
        }
    }
    for (t.before.secrets.constSlice()) |*was| {
        if (rowOf(&t.after.secrets, was.id) != null) continue;
        // A deleted secret: only its driver's answer deletes it, and nothing of it stays.
        its_case.* = true;
        const op = endedOperation(t) orelse return "a secret was removed and no driver deleted it";
        switch (op.work) {
            .delete_secret => |w| if (w.secret != was.id) return "another secret was removed than the one deleted",
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .apply_extension, .grant_service, .revoke_service => return "a secret was removed and no driver deleted it",
            .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .import_files => return "a secret was removed and no driver deleted it",
        }
        for (t.after.operations.constSlice()) |*other| {
            if (worksOnSecret(other, was.id)) return "an operation on a deleted secret stays under way";
        }
    }
    if (carriedOut(t)) |r| {
        const reply = replyOf(t) orelse return null;
        switch (r.call) {
            // A secret is not deleted, attached or detached while an operation works on it.
            .secrets_delete => |a| {
                its_case.* = true;
                for (t.before.operations.constSlice()) |*op| {
                    if (!worksOnSecret(op, a.secret)) continue;
                    if (!refusedWith(reply, &.{.operation_under_way})) return "a secret was deleted while an operation works on it";
                }
            },
            .secrets_attach => |*a| {
                its_case.* = true;
                switch (reply.*) {
                    .refused => {},
                    .accepted => for (t.before.attachments.constSlice()) |*row| {
                        if (row.computer != a.computer) continue;
                        if (row.secret == a.secret or row.env_var.eql(&a.env_var)) return "an attachment was accepted over one the computer already has";
                    },
                }
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => {},
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_detach => {},
            .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => {},
            .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => {},
        }
    }
    return null;
}

fn due(awake_ns: u64, link: *const api.LinkRow) bool {
    return awake_ns -| link.requested_awake_ns >= limits.link_ttl_ns;
}

/// Whether the link `link` is the one a new link of `computer` pushes out: the computer's oldest
/// when it has its share pending, or else the oldest of a full table.
fn pushedOut(before: *const Before, computer: ids.ComputerId, link: ids.LinkId) bool {
    var count: usize = 0;
    var oldest: ?ids.LinkId = null;
    for (before.links.constSlice()) |*row| {
        if (row.computer != computer) continue;
        count += 1;
        if (oldest == null) oldest = row.id;
    }
    if (count >= limits.links_per_computer) return oldest == link;
    return before.links.len == limits.links and before.links.items[0].id == link;
}

/// Whether the input ends the run of `computer`, and with it what the run held: a stop or a
/// restore of it accepted, its close accepted, or its current helper seen gone while it ran.
pub fn endsRunOf(t: *const Transition, computer: ids.ComputerId) bool {
    switch (t.input.*) {
        .request => |*r| {
            const reply = replyOf(t) orelse return false;
            if (refusalOf(reply) != null) return false;
            return switch (r.call) {
                .computers_stop => |a| a.computer == computer,
                .checkpoints_restore => |a| a.computer == computer,
                .network_set_mode => |a| a.computer == computer and a.mode == .closed,
                .computers_setup, .computers_start, .computers_pause, .computers_resume, .computers_drop, .computers_import => false,
                .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => false,
                .secrets_delete, .checkpoints_create, .checkpoints_fork, .links_approve, .links_deny => false,
                .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => false,
            };
        },
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                const c = rowOf(&t.before.computers, computer) orelse return false;
                return e.computer == computer and e.helper_gen == c.helper_gen and moves.exited(c.state) == .stopped and c.op == null;
            },
            .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => return false,
        },
        // The end of an operation that held the computer while its helper exited.
        .driver => {
            const op = endedOperation(t) orelse return false;
            const held = op.holds() orelse return false;
            if (held != computer) return false;
            const result = resultOf(t) orelse return false;
            const now = rowOf(&t.after.computers, computer) orelse return false;
            return exitedAtEnd(t.before, op, outcomeOf(result)) and now.state == .stopped;
        },
        .register, .clock, .extension_part => return false,
    }
}

/// Whether the tick ended a waiting bind of `link`.
fn bindEnded(t: *const Transition, link: ids.LinkId) bool {
    for (t.before.operations.constSlice()) |*op| switch (op.work) {
        .bind_callback => |*w| if (w.link.link == link and endedOnTick(t, op.id) != null and rowOf(&t.after.operations, op.id) == null) return true,
        else => {},
    };
    return false;
}

fn linksResolveOnce(t: *const Transition, its_case: *bool) ?[]const u8 {
    var expired: usize = 0;
    var with_their_bind: usize = 0;
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .link_resolved => |e| {
                its_case.* = true;
                const was = rowOf(&t.before.links, e.link) orelse return "a link that was not pending was resolved";
                if (e.computer != was.computer) return "a resolved link names another computer than its own";
                if (rowOf(&t.after.links, e.link) != null) return "a resolved link is still pending";
                // The bind of a link's callback port ending: it approves the link, or lets it
                // expire.
                const by_bind = if (endedOperation(t)) |op| switch (op.work) {
                    .bind_callback => |*w| w.link.link == e.link,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => false,
                    .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => false,
                } else false;
                if (by_bind) switch (e.outcome) {
                    .approved, .expired => {
                        if (e.outcome == .approved and due(t.before.awake_ns, was)) return "a link was approved after its time had passed";
                        continue;
                    },
                    .denied, .cancelled => return "a bind ended its link otherwise than approved or expired",
                };
                // A waiting bind whose callback port already forwarded ends on the tick and expires its link.
                const by_bind_tick = blk: {
                    for (t.before.operations.constSlice()) |*op| switch (op.work) {
                        .bind_callback => |*w| if (w.link.link == e.link and w.port_finished and endedOnTick(t, op.id) != null and rowOf(&t.after.operations, op.id) == null) break :blk true,
                        else => {},
                    };
                    break :blk false;
                };
                if (by_bind_tick and !due(t.after.awake_ns, was)) switch (e.outcome) {
                    .expired => continue,
                    .approved, .denied, .cancelled => return "a bind ended its link otherwise than approved or expired",
                };
                switch (e.outcome) {
                    .approved => {
                        const r = carriedOut(t) orelse return "a link was approved by no call";
                        switch (r.call) {
                            .links_approve => |a| if (a.link != e.link) return "another link was approved than the one the call names",
                            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return "a link was approved by another call than `links.approve`",
                            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return "a link was approved by another call than `links.approve`",
                            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_deny => return "a link was approved by another call than `links.approve`",
                            .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return "a link was approved by another call than `links.approve`",
                        }
                        if (due(t.before.awake_ns, was)) return "a link was approved after its time had passed";
                    },
                    .denied => {
                        const r = carriedOut(t) orelse return "a link was denied by no call";
                        switch (r.call) {
                            .links_deny => |a| if (a.link != e.link) return "another link was denied than the one the call names",
                            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return "a link was denied by another call than `links.deny`",
                            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return "a link was denied by another call than `links.deny`",
                            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve => return "a link was denied by another call than `links.deny`",
                            .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return "a link was denied by another call than `links.deny`",
                        }
                    },
                    .expired => {
                        expired += 1;
                        if (bindEnded(t, e.link)) with_their_bind += 1;
                        switch (t.input.*) {
                            // Its time has passed.
                            .clock => if (!due(t.after.awake_ns, was)) return "the clock expired a link whose time had not passed",
                            // The oldest pending link makes room for a new one.
                            // The oldest pending link of the computer at its share, or of a full
                            // table, makes room for a new one.
                            .observation => |o| switch (o) {
                                .link_requested => |*l| if (!pushedOut(t.before, l.computer, e.link)) return "a new link pushed out another link than the oldest of its computer at its share, or of a full table",
                                .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => return "a link expired on an observation that asks for none",
                            },
                            .register, .request, .driver, .extension_part => return "a link expired on an input that is neither the clock nor a new link",
                        }
                    },
                    // The run that asked ended: its computer stopped, was restored, exited or
                    // was closed.
                    .cancelled => if (!endsRunOf(t, was.computer)) return "a link was cancelled by an input that ends no run of its computer",
                }
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host => {},
            .secret_attached, .secret_detached, .secret_deleted, .link_requested, .port_opening, .port_state => {},
            .port_closed, .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
        }
    }
    for (t.after.links.constSlice()) |*link| {
        if (rowOf(&t.before.links, link.id) != null) continue;
        // A new link: asked by the current helper of a computer that runs and is not closed,
        // with the callback port its URL names.
        its_case.* = true;
        if (ids.raw(link.id) < t.before.next.link) return "a link is pending under a number already given";
        const asked = switch (t.input.*) {
            .observation => |*o| switch (o.*) {
                .link_requested => |*l| l,
                .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => return "a link is pending that no program asked for",
            },
            .register, .request, .driver, .clock, .extension_part => return "a link is pending that no program asked for",
        };
        const c = rowOf(&t.before.computers, link.computer) orelse return "a link is pending of a computer the state did not hold";
        if (asked.helper_gen != c.helper_gen) return "a link an older helper asked for was kept";
        if (!moves.listens(c.state) or c.network_mode == .closed) return "a link of a computer that does not run, or is closed, was kept";
        const port = input.callbackPort(link.url.slice()) catch return "a link whose URL names no port the engine binds was kept";
        if (!same.eql(?u16, &port, &link.callback_port)) return "a link's callback port is not the one its URL names";
    }
    switch (t.input.*) {
        .clock => |c| {
            // A tick while a link is pending: it expires those whose time has passed.
            if (t.before.links.len != 0) its_case.* = true;
            // Lines of asks shown by the tick share its bound with the links.
            var shown: usize = 0;
            for (t.after.ask_times.constSlice()) |*now| {
                for (t.before.ask_times.constSlice()) |*was| {
                    if (was.computer == now.computer and was.line == now.line and !was.shown and now.shown) shown += 1;
                }
            }
            // The binds the tick ends have a bound of their own, and each may take its link with it.
            const by_binds: usize = @min(with_their_bind, limits.waits_ended_per_tick);
            if (expired + shown > limits.link_expiries_per_tick + by_binds) return "one tick expired more links than its bound";
            // A reading older than the state's clock is not a tick: it changes nothing.
            if (c.awake_ns >= t.before.awake_ns and expired + shown < limits.link_expiries_per_tick) {
                for (t.after.links.constSlice()) |*link| {
                    if (due(t.after.awake_ns, link)) return "a tick left pending a link whose time had passed, with room to expire it";
                }
            }
        },
        .request => |*r| if (t.out.changed) {
            const reply = replyOf(t) orelse return null;
            const named: ?ids.LinkId = switch (r.call) {
                .links_approve => |a| a.link,
                .links_deny => |a| a.link,
                .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => null,
                .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => null,
                .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => null,
            };
            if (named) |link| {
                its_case.* = true;
                // A link that was resolved, by anything, is never resolved again.
                if (rowOf(&t.before.links, link) == null and !refusedWith(reply, &.{.unknown_link})) return "an answer to a link that is not pending was not refused";
            }
        },
        .register, .driver, .observation, .extension_part => {},
    }
    return null;
}

fn rowsKeepTheirIdentity(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.computers.constSlice()) |*now| {
        const was = rowOf(&t.before.computers, now.id) orelse continue;
        // A row the state holds before the input and after it.
        its_case.* = true;
        if (!was.name.eql(&now.name)) return "a computer changed its name";
        if (!same.eql(?ids.ComputerId, &was.parent_computer, &now.parent_computer)) return "a computer changed the computer it was made from";
        if (!same.eql(?ids.CheckpointId, &was.parent_checkpoint, &now.parent_checkpoint)) return "a computer changed the checkpoint it was made from";
    }
    for (t.after.secrets.constSlice()) |*now| {
        const was = rowOf(&t.before.secrets, now.id) orelse continue;
        its_case.* = true;
        if (!same.eql(api.SecretRow, was, now)) return "a secret changed its name or its hosts";
    }
    for (t.after.links.constSlice()) |*now| {
        const was = rowOf(&t.before.links, now.id) orelse continue;
        its_case.* = true;
        if (!same.eql(api.LinkRow, was, now)) return "a pending link changed";
    }
    for (t.after.ports.constSlice()) |*now| {
        const was = rowOf(&t.before.ports, now.id) orelse continue;
        its_case.* = true;
        if (was.computer != now.computer or was.guest_port != now.guest_port or was.host_port != now.host_port or was.kind != now.kind) {
            return "a port changed its computer, its numbers or its kind";
        }
    }
    for (t.after.attachments.constSlice()) |*now| {
        for (t.before.attachments.constSlice()) |*was| {
            if (was.secret != now.secret or was.computer != now.computer) continue;
            its_case.* = true;
            if (!was.env_var.eql(&now.env_var)) return "an attachment changed its variable";
        }
    }
    return null;
}

fn failuresAreTheOnesClassed(t: *const Transition, its_case: *bool) ?[]const u8 {
    if (replyOf(t)) |reply| {
        if (refusalOf(reply)) |code| {
            its_case.* = true;
            if (!reach.get(code).reply) return "the core refused a call with a failure it is not classed as giving";
        }
    }
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .call_refused => |e| {
                its_case.* = true;
                if (!reach.get(e.code).reply) return "`call_refused` carries a failure the core is not classed as giving";
            },
            .operation_finished => |e| switch (e.outcome) {
                .done => {},
                .failed => |code| {
                    its_case.* = true;
                    if (!reach.get(code).operation and !reach.get(code).passed) return "an operation ended with a failure no driver reports";
                },
            },
            .session_registered, .session_evicted, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => {},
            .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
            // An import ends as its driver said; a copy-in whose computer did not come to run
            // ends `invalid_state`, a failure of a step before it, or the outcome of its start.
            .files_imported => |*e| switch (e.outcome) {
                .done => {},
                .failed => |code| {
                    its_case.* = true;
                    if (!reach.get(code).operation and code != .invalid_state) return "an import's line carries a failure no driver reports";
                },
            },
            .operation_started => {},
        }
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// The laws of helpers, policies, secrets, restores and forks
// ---------------------------------------------------------------------------------------------

fn modeRank(mode: api.NetworkMode) u8 {
    return switch (mode) {
        .open => 2,
        .limited => 1,
        .closed => 0,
    };
}

/// The mode a fork of a computer in `source` mode starts in, for the calls' own law: closed when
/// its source is, and limited otherwise.
fn forkedMode(source: api.NetworkMode) api.NetworkMode {
    return switch (source) {
        .closed => .closed,
        .limited, .open => .limited,
    };
}

/// Whether an install or an enable under way staged `host` as one of `tag`.
fn stagesHost(before: *const Before, change: *const core.effects.ExtensionChange, host: *const api.Host, comptime tag: std.meta.Tag(input.ExtensionItem)) bool {
    const staged = stagedBefore(before, change) orelse return false;
    for (staged.items.constSlice()) |*item| {
        if (std.meta.activeTag(item.*) == tag and @field(item.*, @tagName(tag)).eql(host)) return true;
    }
    return false;
}

fn narrowingNotRolledBack(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ended = endedOperation(t);
    const applied = if (resultOf(t)) |r| r.outcome == .ok else false;
    for (t.after.computers.constSlice()) |*now| {
        const was = rowOf(&t.before.computers, now.id) orelse continue;
        if (modeRank(now.network_mode) > modeRank(was.network_mode)) {
            its_case.* = true;
            const op = ended orelse return "a computer's mode widened with no driver applying it";
            switch (op.work) {
                .set_mode => |w| if (!applied or w.change.computer != now.id or w.change.mode != now.network_mode) return "a computer's mode widened with no driver applying it",
                .setup, .fork, .control, .restore, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret, .apply_extension, .grant_service, .revoke_service => return "a computer's mode widened with no driver applying it",
                .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .import_files => return "a computer's mode widened with no driver applying it",
            }
        }
        for (now.hosts.constSlice()) |*host| {
            if (holdsHost(was, host)) continue;
            its_case.* = true;
            const op = ended orelse return "a host was allowed with no driver applying it";
            switch (op.work) {
                .allow_host => |*w| if (!applied or w.change.computer != now.id or !w.change.host.eql(host)) return "a host was allowed with no driver applying it",
                .apply_extension => |*w| if (!applied or w.change.computer != now.id or !stagesHost(t.before, &w.change, host, .host)) return "a host was allowed with no driver applying it",
                .setup, .fork, .control, .restore, .set_mode, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => return "a host was allowed with no driver applying it",
                .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .import_files, .grant_service, .revoke_service => return "a host was allowed with no driver applying it",
            }
        }
        for (now.read_hosts.constSlice()) |*host| {
            if (readsHost(was, host)) continue;
            its_case.* = true;
            const op = ended orelse return "a host was read with no driver applying it";
            switch (op.work) {
                .read_host => |*w| if (!applied or w.change.computer != now.id or !w.change.host.eql(host)) return "a host was read with no driver applying it",
                .apply_extension => |*w| if (!applied or w.change.computer != now.id or !stagesHost(t.before, &w.change, host, .read_host)) return "a host was read with no driver applying it",
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .unread_host, .attach_secret, .detach_secret => return "a host was read with no driver applying it",
                .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .import_files, .grant_service, .revoke_service => return "a host was read with no driver applying it",
            }
        }
    }
    for (t.after.attachments.constSlice()) |*a| {
        const had = for (t.before.attachments.constSlice()) |*b| {
            if (b.secret == a.secret and b.computer == a.computer) break true;
        } else false;
        if (had) continue;
        its_case.* = true;
        const op = ended orelse return "a secret was attached with no driver applying it";
        switch (op.work) {
            .attach_secret => |*w| if (!applied or w.change.secret != a.secret or w.change.computer != a.computer) return "a secret was attached with no driver applying it",
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .detach_secret => return "a secret was attached with no driver applying it",
            .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => return "a secret was attached with no driver applying it",
        }
    }
    // A narrowing asked for is in force at once.
    if (carriedOut(t)) |r| if (replyOf(t)) |reply| if (refusalOf(reply) == null) switch (r.call) {
        .network_revoke_host => |*a| {
            its_case.* = true;
            if (rowOf(&t.after.computers, a.computer)) |now| if (holdsHost(now, &a.host)) return "a revoked host is still allowed after the call";
        },
        .network_unread_host => |*a| {
            its_case.* = true;
            if (rowOf(&t.after.computers, a.computer)) |now| if (readsHost(now, &a.host)) return "a host whose reading was turned off is still read after the call";
        },
        .network_set_mode => |a| if (rowOf(&t.after.computers, a.computer)) |now| {
            its_case.* = true;
            if (modeRank(now.network_mode) > modeRank(a.mode)) return "a narrowed mode is not in force after the call";
        },
        else => {},
    };
    return null;
}

fn forkNeverReachesMoreThanItsSource(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.computers.constSlice()) |*now| {
        if (rowOf(&t.before.computers, now.id) != null) continue;
        const parent = now.parent_computer orelse continue;
        its_case.* = true;
        const source = rowOf(&t.before.computers, parent) orelse return "a fork was made from a computer the state does not hold";
        if (modeRank(now.network_mode) > modeRank(source.network_mode)) return "a fork starts in a wider mode than its source's";
        switch (now.network_mode) {
            .open => return "a fork starts open, with none of the rules that narrow its source",
            .limited, .closed => {},
        }
        if (now.hosts.len != 0 or now.read_hosts.len != 0) return "a fork starts with a host";
        if (now.services.len != 0) return "a fork starts with a service";
        if (now.ask_unlisted) return "a fork starts asking on unlisted hosts";
        for (t.after.rules.constSlice()) |*r| {
            if (r.computer == now.id) return "a fork starts with a rule";
        }
    }
    return null;
}

fn grantGivenByName(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ended = endedOperation(t);
    const applied = if (resultOf(t)) |r| r.outcome == .ok else false;
    for (t.after.computers.constSlice()) |*now| {
        const was = rowOf(&t.before.computers, now.id) orelse {
            its_case.* = true;
            if (now.services.len != 0) return "a computer was made holding a service";
            continue;
        };
        for (now.services.constSlice()) |*g| {
            if (grantOf(was, g.port)) |had| if (had.grant == g.grant) continue;
            its_case.* = true;
            const op = ended orelse return "a service was granted with no driver applying its grant";
            switch (op.work) {
                .grant_service => |*w| if (!applied or w.change.computer != now.id or w.change.port != g.port or w.epoch != g.grant or !w.change.name.eql(&g.name)) return "a service was granted with no driver applying its grant",
                else => return "a service was granted with no driver applying its grant",
            }
        }
    }
    return null;
}

fn revokeInForceOnceApplied(t: *const Transition, its_case: *bool) ?[]const u8 {
    if (carriedOut(t)) |r| if (replyOf(t)) |reply| if (refusalOf(reply) == null) switch (r.call) {
        .network_revoke_service => |*a| {
            its_case.* = true;
            if (rowOf(&t.after.computers, a.computer)) |now| if (grantOf(now, a.port) != null) return "a revoked service is still granted after the call";
        },
        else => {},
    };
    for (t.after.operations.constSlice()) |*op| switch (op.work) {
        .revoke_service => |*w| {
            its_case.* = true;
            const c = rowOf(&t.after.computers, w.change.computer) orelse continue;
            const mark = rowOf(&t.after.computer_marks, w.change.computer) orelse continue;
            if (c.acked_epoch >= w.epoch and mark.whole < w.epoch) return "a revoke is counted in force before any helper applied it";
        },
        else => {},
    };
    return null;
}

fn staleAnswerIgnored(t: *const Transition, its_case: *bool) ?[]const u8 {
    const computer: ids.ComputerId, const helper_gen: u32 = switch (t.input.*) {
        .observation => |o| switch (o) {
            .link_requested => |*l| .{ l.computer, l.helper_gen },
            .computer_exited => |e| .{ e.computer, e.helper_gen },
            .computer_paused => |p| .{ p.computer, p.helper_gen },
            .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen => return null,
        },
        .register, .request, .driver, .clock, .extension_part => return null,
    };
    const was = rowOf(&t.before.computers, computer) orelse return null;
    if (was.helper_gen == helper_gen) return null;
    its_case.* = true;
    // The exit of the helper a restore's swap replaces is kept, and nothing else: it counts only
    // if the swap fails, and leaves the computer under that helper.
    const exit = switch (t.input.*) {
        .observation => |o| switch (o) {
            .computer_exited => true,
            .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => false,
        },
        .register, .request, .driver, .clock, .extension_part => false,
    };
    if (exit and swapLaunches(t.before, computer, helper_gen)) {
        if (t.out.events != null) return "the exit of the helper a swap launches was told";
        for (t.after.computer_marks.constSlice()) |*m| {
            if (m.id == computer and !m.swap_exited) return "the exit of the helper a swap launches was not kept";
        }
        return null;
    }
    if (t.out.changed or t.out.events != null) return "what a helper of another generation told changed the state";
    return null;
}

fn askLinesFollowTheHelper(t: *const Transition, its_case: *bool) ?[]const u8 {
    const obs = switch (t.input.*) {
        .observation => |*o| o,
        .register, .request, .driver, .clock, .extension_part => return null,
    };
    switch (obs.*) {
        .held => |*h| {
            // A request held by a helper that is not the computer's current one, or while
            // the computer does not listen, changes nothing.
            const was = rowOf(&t.before.computers, h.computer) orelse return changedAs(t, &empty_change);
            if (was.helper_gen != h.helper_gen or !moves.listens(was.state)) return changedAs(t, &empty_change);
        },
        .yes_spent => |*y| {
            const was = rowOf(&t.before.computers, y.computer) orelse return changedAs(t, &empty_change);
            if (was.helper_gen != y.helper_gen) return changedAs(t, &empty_change);
        },
        .hold_ended => |*e| {
            const was = rowOf(&t.before.computers, e.computer) orelse return changedAs(t, &empty_change);
            if (was.helper_gen != e.helper_gen) return changedAs(t, &empty_change);
        },
        .helper_listening => |*l| {
            const was = rowOf(&t.before.computers, l.computer) orelse return changedAs(t, &empty_change);
            if (was.helper_gen != l.helper_gen or moves.beingMadeOrDropped(was.state)) return changedAs(t, &empty_change);
        },
        .link_requested, .port_finished, .computer_exited, .listeners_seen, .computer_paused => return null,
    }
    its_case.* = true;
    const c = freshChange();
    switch (obs.*) {
        .held => |*h| {
            c.computer = h.computer;
            c.ask = .{ .held = h.* };
            // A copy of a request whose line you answered sends the answer again.
            switch (joinsLine(t.before, h)) {
                .joins => if (askLineBefore(t.before, h.computer, &h.fingerprint)) |line| switch (line.status) {
                    .answered => if (line.answer) |action| {
                        if (!answerUnderWayBefore(t.before, h.computer, line.line) and !t.before.operations.isFull()) {
                            c.started = .{ .answer_ask = .{
                                .computer = h.computer,
                                .fingerprint = h.fingerprint,
                                .line = line.line,
                                .action = action,
                                .version = keptAnswerVersion(t.before, line),
                            } };
                        }
                    },
                    .held, .not_answered => {},
                },
                // The yes a new line takes the place of is taken back at the helper.
                .none => if (yesMakingRoom(t.before, h.computer)) |line| {
                    c.started = .{ .answer_ask = .{
                        .computer = h.computer,
                        .fingerprint = line.fingerprint,
                        .line = line.line,
                        .action = .deny,
                        .version = answerVersionOf(t.before, h.computer, line),
                    } };
                },
                .stale => {},
            }
        },
        // An older helper's word says nothing of the run there is now.
        .yes_spent => |*y| {
            c.computer = y.computer;
            c.ask = .{ .closed = .{ .fingerprint = y.fingerprint, .line = y.line } };
        },
        .hold_ended => |*e| {
            c.computer = e.computer;
            c.ask = .{ .ended = .{ .fingerprint = e.fingerprint, .how = e.how } };
        },
        // The engine reaches a computer's current helper again: every answer it has not
        // confirmed goes to it, unless the computer is being made or dropped.
        .helper_listening => |*l| {
            c.computer = l.computer;
            c.relistens = l.computer;
        },
        .link_requested, .port_finished, .computer_exited, .listeners_seen, .computer_paused => unreachable,
    }
    return changedAs(t, c);
}

fn deadHelperNeverShownAlive(t: *const Transition, its_case: *bool) ?[]const u8 {
    switch (t.input.*) {
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                const was = rowOf(&t.before.computers, e.computer) orelse return null;
                if (was.helper_gen != e.helper_gen) return null;
                const now = rowOf(&t.after.computers, e.computer) orelse return null;
                switch (moves.exited(was.state)) {
                    .ignored => return null,
                    .stopped, .held => {},
                }
                its_case.* = true;
                if (was.op != null) {
                    const m = for (t.after.computer_marks.constSlice()) |*m| {
                        if (m.id == e.computer) break m;
                    } else return "a computer whose helper exited has no mark";
                    if (!m.helper_exited) return "the exit of a held computer's helper was not kept";
                } else if (now.state != .stopped) return "a computer whose helper exited is not stopped";
            },
            .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => {},
        },
        .driver => {
            const op = endedOperation(t) orelse return null;
            const held = op.holds() orelse return null;
            const result = resultOf(t) orelse return null;
            if (!exitedAtEnd(t.before, op, outcomeOf(result))) return null;
            its_case.* = true;
            const now = rowOf(&t.after.computers, held) orelse return null;
            if (showsAHelper(now.state)) return "a computer whose helper exited is shown with one once its operation ended";
        },
        .register, .request, .clock, .extension_part => {},
    }
    return null;
}

fn pauseSeenLands(t: *const Transition, its_case: *bool) ?[]const u8 {
    const p = switch (t.input.*) {
        .observation => |*o| switch (o.*) {
            .computer_paused => |*p| p,
            .link_requested, .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen => return null,
        },
        .register, .request, .driver, .clock, .extension_part => return null,
    };
    const was = rowOf(&t.before.computers, p.computer) orelse return changedAs(t, &empty_change);
    if (was.helper_gen != p.helper_gen or was.op != null) return changedAs(t, &empty_change);
    switch (was.state) {
        .running => {},
        // A computer paused already takes the cause it lacks, and never loses the one it has.
        .paused => if (p.cause == null or was.pause_cause != null) return changedAs(t, &empty_change),
        .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => return changedAs(t, &empty_change),
    }
    its_case.* = true;
    const c = freshChange();
    c.computer = p.computer;
    c.state = .paused;
    c.cause = .{ .now = p.cause };
    return changedAs(t, c);
}

fn deleteConverges(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.operations.constSlice()) |*op| {
        if (rowOf(&t.before.operations, op.id) != null) continue;
        switch (op.work) {
            .delete_secret => |*w| {
                its_case.* = true;
                for (t.before.holders.constSlice()) |*h| {
                    if (h.secret != w.secret) continue;
                    if (std.mem.indexOfScalar(ids.ComputerId, w.holders.constSlice(), h.computer) == null) return "a deletion leaves out a computer that may hold the secret";
                }
            },
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
            .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        }
    }
    // While a deletion is under way, its secret is attached nowhere, so no helper launched is
    // handed it, and every computer that may hold it is one the deletion wipes.
    for (t.after.operations.constSlice()) |*op| switch (op.work) {
        .delete_secret => |*w| {
            its_case.* = true;
            for (t.after.attachments.constSlice()) |*a| if (a.secret == w.secret) return "a secret being deleted is still attached";
            for (t.after.holders.constSlice()) |*h| {
                if (h.secret != w.secret) continue;
                if (std.mem.indexOfScalar(ids.ComputerId, w.holders.constSlice(), h.computer) == null) return "a computer holds a secret being deleted that its deletion does not wipe";
            }
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    const op = endedOperation(t) orelse return null;
    switch (op.work) {
        .delete_secret => |*w| {
            its_case.* = true;
            const result = resultOf(t) orelse return null;
            if (result.outcome != .ok) return null;
            for (t.after.holders.constSlice()) |*h| if (h.secret == w.secret) return "a secret deleted is still held";
            for (t.after.attachments.constSlice()) |*a| if (a.secret == w.secret) return "a secret deleted is still attached";
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .apply_extension, .grant_service, .revoke_service => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .import_files => {},
    }
    return null;
}

fn restoreSwapsOnlyAfterItsSave(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.out.effects.constSlice()) |*row| switch (row.effect) {
        .restore_checkpoint => {
            its_case.* = true;
            const op = rowOf(&t.after.operations, row.op) orelse return "a swap was asked of no restore under way";
            switch (op.work) {
                .restore => |w| if (!w.save.taken) return "a swap was asked before its restore's save was taken",
                .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => return "a swap was asked of no restore under way",
                .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => return "a swap was asked of no restore under way",
            }
        },
        else => {},
    };
    return null;
}

fn restoredDiskIsTheCheckpoint(t: *const Transition, its_case: *bool) ?[]const u8 {
    const op = endedOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    switch (op.work) {
        .restore => |w| {
            if (result.outcome != .ok) return null;
            its_case.* = true;
            const now = rowOf(&t.after.computers, w.computer) orelse return "a restored computer is gone";
            const at = now.last_checkpoint orelse return "a restored computer is at no checkpoint";
            if (at != w.checkpoint) return "a restored computer is at another checkpoint than the one restored";
        },
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    }
    return null;
}

/// The source of an accepted fork, as it was before the call.
fn forkedSource(t: *const Transition) ?*const api.ComputerRow {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    if (refusalOf(reply) != null) return null;
    return switch (r.call) {
        .checkpoints_fork => |*a| rowOf(&t.before.computers, a.computer),
        else => null,
    };
}

fn forkHoldsItsSource(t: *const Transition, its_case: *bool) ?[]const u8 {
    const source = forkedSource(t) orelse return null;
    its_case.* = true;
    return switch (source.state) {
        .setting_up, .dropping, .restoring, .not_observed => "a fork was made of a source being made, dropped or restored, or not observed",
        .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming => null,
    };
}

fn grandchildHoldsItsSource(t: *const Transition, its_case: *bool) ?[]const u8 {
    const source = forkedSource(t) orelse return null;
    if (source.parent_computer == null) return null;
    its_case.* = true;
    if (source.state == .setting_up) return "a fork was made of a fork not made yet";
    return null;
}

fn partsAreStagedInOrder(t: *const Transition, its_case: *bool) ?[]const u8 {
    const p = switch (t.input.*) {
        .extension_part => |*p| p,
        .register, .request, .driver, .observation, .clock => return null,
    };
    its_case.* = true;
    if (t.out.answer != null or t.out.events != null or t.out.effects.len != 0) return "a staged part was answered, told something or asked a driver for something";
    if (!sameBut(t, &.{ "extension_staging", "last_input" })) return "a staged part changed more than the staging";
    var want = t.before.extension_staging;
    var kept = !stagingBefore(t.before) and rowOf(&t.before.computers, p.computer) != null;
    if (kept and p.index == 0) {
        want.len = 0;
        want.appendAssumeCapacity(.{ .computer = p.computer, .id = p.id, .digest = p.digest, .total = p.total, .items = .{} });
    }
    if (kept) kept = want.len == 1 and want.items[0].computer == p.computer and want.items[0].id.eql(&p.id) and
        std.mem.eql(u8, &want.items[0].digest, &p.digest) and want.items[0].total == p.total and want.items[0].items.len == p.index;
    if (kept) want.items[0].items.append(p.item) catch return "a part was staged past the room of its staging";
    if (kept != t.out.changed) return "a part was dropped that the staging takes next, or taken that it does not";
    if (!kept) want = t.before.extension_staging;
    if (!same.eql(@TypeOf(want), &want, &t.after.extension_staging)) return "the staging is not the one before the part with the part in its place";
    return null;
}

fn checkpointsReadBackAsTaken(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.computers.constSlice()) |*c| {
        const at = c.last_checkpoint orelse continue;
        its_case.* = true;
        for (t.after.failed_checkpoints.constSlice()) |failed| {
            if (failed == at) return "a computer is at a checkpoint whose creation failed";
        }
        if (ids.raw(at) >= t.after.next.checkpoint) return "a computer is at a checkpoint never handed out";
    }
    var it = eventsOf(t);
    while (it.next()) |record| switch (record.event) {
        .computer_checkpoint => |e| if (e.taken) {
            const result = resultOf(t) orelse return "a checkpoint was told taken by no driver";
            if (result.outcome != .ok) return "a checkpoint was told taken by a driver that did not make it";
        },
        else => {},
    };
    return null;
}

// ---------------------------------------------------------------------------------------------
// The reason of each refusal
// ---------------------------------------------------------------------------------------------

fn holdsHost(computer: *const api.ComputerRow, host: *const api.Host) bool {
    for (computer.hosts.constSlice()) |*held| {
        if (held.eql(host)) return true;
    }
    return false;
}

fn readsHost(computer: *const api.ComputerRow, host: *const api.Host) bool {
    for (computer.read_hosts.constSlice()) |*read| {
        if (read.eql(host)) return true;
    }
    return false;
}

/// Whether the state holds `computer` and it is being made or dropped: no call starts anything
/// on it.
fn beingMadeOrDropped(before: *const Before, computer: ids.ComputerId) bool {
    const row = rowOf(&before.computers, computer) orelse return false;
    return moves.beingMadeOrDropped(row.state);
}

/// Whether an operation holds `computer`.
/// Whether an import under way holds `computer`.
pub fn importHoldsBefore(before: *const Before, computer: *const api.ComputerRow) bool {
    const held = computer.op orelse return false;
    const op = rowOf(&before.operations, held) orelse return false;
    return switch (op.work) {
        .import_files => true,
        else => false,
    };
}

fn heldByAnOperation(before: *const Before, computer: ids.ComputerId) bool {
    const row = rowOf(&before.computers, computer) orelse return false;
    return row.op != null;
}

/// Whether a widening of `computer`'s policy is under way: an allow, a read, or a mode that
/// narrows nothing. Each is written to the helper whole, so a second waits for the first.
fn ruleBefore(before: *const Before, computer: ids.ComputerId, id: *const api.RuleId) ?*const api.Rule {
    for (before.rules.constSlice()) |*r| {
        if (r.computer == computer and r.rule.id.eql(id)) return &r.rule;
    }
    return null;
}

fn sameRule(a: *const api.Rule, b: *const api.Rule) bool {
    return same.eql(api.Rule, a, b);
}

fn rulesOfBefore(before: *const Before, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (before.rules.constSlice()) |*r| {
        if (r.computer == computer) n += 1;
    }
    return n;
}

/// The id a rule edit names, or null for asking on unlisted hosts.
fn editId(edit: *const api.RuleEdit) ?*const api.RuleId {
    return switch (edit.*) {
        .add => |*r| &r.id,
        .remove => |*id| id,
        .ask_unlisted => null,
    };
}

/// Whether an allow or a revoke of `host` on `computer` is under way, or, with `reads`, a read
/// or an unread of it.
fn hostChangeUnderWay(before: *const Before, computer: ids.ComputerId, host: *const api.Host, comptime reads: bool) bool {
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .allow_host, .revoke_host => |*w| if (!reads and w.change.computer == computer and w.change.host.eql(host)) return true,
        .read_host, .unread_host => |*w| if (reads and w.change.computer == computer and w.change.host.eql(host)) return true,
        .setup, .fork, .control, .restore, .set_mode, .attach_secret, .detach_secret, .delete_secret, .create_checkpoint => {},
        .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    return false;
}

/// Whether a rule change of `computer` under way names the same rule as `edit`, or asking on
/// unlisted hosts too.
fn ruleEditUnderWay(before: *const Before, computer: ids.ComputerId, edit: *const api.RuleEdit) bool {
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .change_rules => |*w| if (w.change.computer == computer) {
            const a = editId(&w.change.edit);
            const b = editId(edit);
            if (a) |x| {
                if (b) |y| if (x.eql(y)) return true;
            } else if (b == null) return true;
        },
        // A rule staged for an install or an enable under way is one being added.
        .apply_extension => |*w| if (w.change.computer == computer) {
            const staged = stagedBefore(before, &w.change) orelse continue;
            const b = editId(edit) orelse continue;
            for (staged.items.constSlice()) |*item| switch (item.*) {
                .rule => |*r| if (r.id.eql(b)) return true,
                .host, .read_host => {},
            };
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .answer_ask, .import_files => {},
        .grant_service, .revoke_service => {},
    };
    return false;
}

/// Rules being added and not in the table yet: of `computer`, and of all.
fn ruleAddsUnderWay(before: *const Before, computer: ids.ComputerId) struct { here: usize, all: usize } {
    var here: usize = 0;
    var all: usize = 0;
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .change_rules => |*w| if (!w.narrowing) switch (w.change.edit) {
            .add => {
                all += 1;
                if (w.change.computer == computer) here += 1;
            },
            .remove, .ask_unlisted => {},
        },
        .apply_extension => |*w| if (stagedBefore(before, &w.change)) |staged| for (staged.items.constSlice()) |*item| switch (item.*) {
            .rule => {
                all += 1;
                if (w.change.computer == computer) here += 1;
            },
            .host, .read_host => {},
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .answer_ask, .import_files => {},
        .grant_service, .revoke_service => {},
    };
    return .{ .here = here, .all = all };
}

/// Whether adding a rule to `computer` finds no room, counting the rules being added.
fn noRoomForRule(before: *const Before, computer: ids.ComputerId) bool {
    const adds = ruleAddsUnderWay(before, computer);
    return rulesOfBefore(before, computer) + adds.here >= limits.rules_per_computer or before.rules.len + adds.all >= limits.rules;
}

/// What a rule edit does to the state before it: changes it, changes nothing, or names an id
/// another rule holds.
const EditEffect = enum { changes, unchanged, conflicts };

fn ruleEditEffect(before: *const Before, computer: ids.ComputerId, edit: *const api.RuleEdit) EditEffect {
    const c = rowOf(&before.computers, computer) orelse return .unchanged;
    return switch (edit.*) {
        .add => |*r| if (ruleBefore(before, computer, &r.id)) |held| (if (sameRule(held, r)) .unchanged else .conflicts) else .changes,
        .remove => |*id| if (ruleBefore(before, computer, id) == null) .unchanged else .changes,
        .ask_unlisted => |on| if (c.ask_unlisted == on) .unchanged else .changes,
    };
}

/// Whether a rule edit narrows what `computer` may do: a deny added, a hold on requests added,
/// a rule taken out that lets nothing more through once gone (`ruleOutWidensBefore`), asking on
/// unlisted hosts turned off. A tool rule that allows or holds, added, widens: a tool no rule
/// matches is denied.
fn ruleEditNarrows(before: *const Before, computer: ids.ComputerId, edit: *const api.RuleEdit) bool {
    return switch (edit.*) {
        // A hold on a service, as on tools, widens: a call no service rule matches is denied.
        .add => |*r| r.action == .deny or (r.action == .hold and r.tool == .none and r.service == 0),
        .remove => |*id| if (ruleBefore(before, computer, id)) |r|
            !ruleOutWidensBefore(before, computer, r, .{ .rule = id })
        else
            false,
        .ask_unlisted => |on| !on,
    };
}

/// Whether taking rule `taken` out of `computer`, with the others of `out`, lets more through:
/// never for an allow; always for a hold or deny on requests; for a hold or deny on tools, when
/// a tool rule left on its host is weaker, as a tool no rule matches is denied; for a hold or
/// deny on a service, when a rule left on that service is weaker, as a call no rule matches is
/// denied.
fn ruleOutWidensBefore(before: *const Before, computer: ids.ComputerId, taken: *const api.Rule, out: union(enum) { rule: *const api.RuleId, extension: *const api.ExtensionId }) bool {
    if (taken.action == .allow) return false;
    if (taken.tool == .none and taken.service == 0) return true;
    for (before.rules.constSlice()) |*left| {
        const gone = switch (out) {
            .rule => |id| left.rule.id.eql(id),
            .extension => |id| left.rule.extension.eql(id),
        };
        if (left.computer != computer or gone or left.rule.service != taken.service) continue;
        if (taken.service == 0 and (!left.rule.host.eql(&taken.host) or left.rule.tool == .none)) continue;
        if (left.rule.action == .allow) return true;
        if (left.rule.action == .hold and taken.action == .deny) return true;
    }
    return false;
}

/// The row of extension `id` on `computer` before the input.
fn extensionRowBefore(before: *const Before, computer: ids.ComputerId, id: *const api.ExtensionId) ?*const api.ExtensionRow {
    for (before.extensions.constSlice()) |*row| {
        if (row.computer == computer and row.id.eql(id)) return row;
    }
    return null;
}

/// Whether an install or an enable is under way, on any computer: its parts are staged in one
/// place, so one at a time. A disable stages nothing.
fn stagingBefore(before: *const Before) bool {
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .apply_extension => |*w| if (w.change.action != .disable) return true,
        else => {},
    };
    return false;
}

/// Whether an extension's change of `computer` is under way: one at a time on each computer.
fn extensionChangeOnBefore(before: *const Before, computer: ids.ComputerId) bool {
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .apply_extension => |*w| if (w.change.computer == computer) return true,
        else => {},
    };
    return false;
}

/// The parts staged before the input for an install or an enable, when they are all there under
/// its computer, extension and digest.
fn stagedBefore(before: *const Before, change: *const core.effects.ExtensionChange) ?*const core.ExtensionStaging {
    switch (change.action) {
        .install, .enable => {},
        .disable => return null,
    }
    if (before.extension_staging.len == 0) return null;
    const s = &before.extension_staging.items[0];
    if (s.computer != change.computer or !s.id.eql(&change.id) or !std.mem.eql(u8, &s.digest, &change.digest)) return null;
    if (s.items.len != s.total) return null;
    return s;
}

/// The parts an install or an enable call takes, when it names some: the staging holds all of
/// them, under its computer, extension, digest and count.
fn stagedForCall(before: *const Before, a: *const api.SealedExtensionChange) ?*const core.ExtensionStaging {
    if (a.total == 0 or before.extension_staging.len == 0) return null;
    const s = &before.extension_staging.items[0];
    if (s.computer != a.computer or !s.id.eql(&a.id) or !std.mem.eql(u8, &s.digest, &a.digest)) return null;
    if (s.total != a.total or s.items.len != a.total) return null;
    return s;
}

/// Whether two staged parts add the same thing: one host twice, or two rules of one id.
fn sameStagedItem(a: *const input.ExtensionItem, b: *const input.ExtensionItem) bool {
    return switch (a.*) {
        .host => |*x| switch (b.*) {
            .host => |*y| x.eql(y),
            else => false,
        },
        .read_host => |*x| switch (b.*) {
            .read_host => |*y| x.eql(y),
            else => false,
        },
        .rule => |*x| switch (b.*) {
            .rule => |*y| x.id.eql(&y.id),
            else => false,
        },
    };
}

/// Whether an install or an enable names parts it cannot take: none staged when it counts
/// some, one thing twice, a host already allowed or read, a rule of another extension.
fn stagedWrongly(before: *const Before, a: *const api.SealedExtensionChange) bool {
    if (a.total == 0) return false;
    const s = stagedForCall(before, a) orelse return true;
    const c = rowOf(&before.computers, a.computer) orelse return false;
    for (s.items.constSlice(), 0..) |*item, i| {
        for (s.items.constSlice()[0..i]) |*earlier| {
            if (sameStagedItem(earlier, item)) return true;
        }
        switch (item.*) {
            .host => |*h| if (holdsHost(c, h)) return true,
            .read_host => |*h| if (readsHost(c, h)) return true,
            .rule => |*r| if (!r.extension.eql(&a.id)) return true,
        }
    }
    return false;
}

/// How many hosts, read hosts and rules an install or an enable call adds.
fn stagedCounts(before: *const Before, a: *const api.SealedExtensionChange) struct { hosts: usize, reads: usize, rules: usize } {
    var hosts: usize = 0;
    var reads: usize = 0;
    var rules: usize = 0;
    if (stagedForCall(before, a)) |s| for (s.items.constSlice()) |*item| switch (item.*) {
        .host => hosts += 1,
        .read_host => reads += 1,
        .rule => rules += 1,
    };
    return .{ .hosts = hosts, .reads = reads, .rules = rules };
}

/// Whether disabling extension `id` on `computer` narrows what it may do: no rule it takes out
/// lets more through once gone. A rule that allows never does; one that holds or denies
/// requests always does; one that holds or denies tools does when a tool rule left on its host
/// is weaker, as a tool no rule matches is denied.
fn disableNarrowsBefore(before: *const Before, computer: ids.ComputerId, id: *const api.ExtensionId) bool {
    for (before.rules.constSlice()) |*taken| {
        if (taken.computer != computer or !taken.rule.extension.eql(id)) continue;
        switch (taken.rule.action) {
            .allow => continue,
            .hold, .deny => {},
        }
        switch (taken.rule.tool) {
            .none => return false,
            .any, .equals, .versioned_prefix => {},
        }
        for (before.rules.constSlice()) |*left| {
            if (left.computer != computer or left.rule.extension.eql(id) or !left.rule.host.eql(&taken.rule.host)) continue;
            switch (left.rule.tool) {
                .none => continue,
                .any, .equals, .versioned_prefix => {},
            }
            switch (left.rule.action) {
                .allow => return false,
                .hold => switch (taken.rule.action) {
                    .deny => return false,
                    .allow, .hold => {},
                },
                .deny => {},
            }
        }
    }
    return true;
}

const RuleCall = struct { computer: ids.ComputerId, edit: api.RuleEdit };

fn ruleCallOf(call: *const input.Call) ?RuleCall {
    return switch (call.*) {
        .network_add_rule => |*a| .{ .computer = a.computer, .edit = .{ .add = a.rule } },
        .network_remove_rule => |*a| .{ .computer = a.computer, .edit = .{ .remove = a.id } },
        .network_ask_unlisted => |a| .{ .computer = a.computer, .edit = .{ .ask_unlisted = a.on } },
        else => null,
    };
}

fn askLineBefore(before: *const Before, computer: ids.ComputerId, fingerprint: *const [32]u8) ?*const api.AskLineRow {
    for (before.ask_lines.constSlice()) |*l| {
        if (l.computer == computer and std.mem.eql(u8, &l.fingerprint, fingerprint)) return l;
    }
    return null;
}

/// The line an answer names, when the ask it was given on is the computer's ask now.
fn answeredLine(before: *const Before, a: *const api.AskAnswer) ?*const api.AskLineRow {
    const c = rowOf(&before.computers, a.computer) orelse return null;
    const line = askLineBefore(before, a.computer, &a.fingerprint) orelse return null;
    if (line.line != a.line or a.revision != c.ask_revision or !lineShown(before, line)) return null;
    return line;
}

/// Whether a line of the state before is shown: one still gathered was seen on no ask.
fn dismissedLine(before: *const Before, a: *const api.AskDismiss) ?*const api.AskLineRow {
    const line = askLineBefore(before, a.computer, &a.fingerprint) orelse return null;
    if (line.line != a.line or !lineShown(before, line)) return null;
    return line;
}

/// The version the answer of `line` was given under, which every copy of it sent again carries.
fn keptAnswerVersion(before: *const Before, line: *const api.AskLineRow) u64 {
    for (before.ask_lines.constSlice(), before.ask_times.constSlice()) |*l, *t| {
        if (l == line) return t.answer_version;
    }
    return 0;
}

fn lineShown(before: *const Before, line: *const api.AskLineRow) bool {
    for (before.ask_lines.constSlice(), before.ask_times.constSlice()) |*l, *t| {
        if (l == line) return t.shown;
    }
    return false;
}

/// The rule of an Allow & add answer on its way to `computer`, not in force yet: a narrowing
/// asked now takes it in first, and the change goes on as a narrowing (`carryAskWidenings`).
pub fn carriedRule(before: *const Before, computer: ids.ComputerId, op: *const Operation) ?api.Rule {
    switch (op.work) {
        .change_rules => |*w| {
            if (w.narrowing or w.change.computer != computer) return null;
            switch (w.change.edit) {
                .add => |r| {
                    if (!std.mem.startsWith(u8, r.id.slice(), "ask-") or ruleBefore(before, computer, &r.id) != null) return null;
                    return r;
                },
                .remove, .ask_unlisted => return null,
            }
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .answer_ask => return null,
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => return null,
    }
}

/// The version an Allow once or a Deny goes out under, as the core gives it: the line's, or a
/// narrowing asked since, never past the computer's number.
fn answerVersionOf(before: *const Before, computer: ids.ComputerId, line: *const api.AskLineRow) u64 {
    const row = rowOf(&before.computers, computer) orelse return line.rule_version;
    var version = line.rule_version;
    for (before.operations.constSlice()) |*op| {
        const on, const epoch, const narrowing = switch (op.work) {
            .set_mode => |w| .{ w.change.computer, w.epoch, w.narrowing },
            .change_rules => |w| .{ w.change.computer, w.epoch, w.narrowing },
            .apply_extension => |w| .{ w.change.computer, w.epoch, w.narrowing },
            .revoke_host, .unread_host => |*w| .{ w.change.computer, w.epoch, true },
            .revoke_service => |*w| .{ w.change.computer, w.epoch, true },
            .setup, .fork, .control, .restore, .allow_host, .read_host, .grant_service, .answer_ask => continue,
            .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => continue,
        };
        if (on == computer and narrowing) version = @max(version, epoch);
    }
    return @min(version, row.policy_epoch);
}

/// Whether an answer to line `line` of `computer` is under way.
fn answerUnderWayBefore(before: *const Before, computer: ids.ComputerId, line: u32) bool {
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .answer_ask => |*w| if (w.computer == computer and w.line == line) return true,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    return false;
}

/// Whether the answer `w` is sent again after its reply was lost: its line still waits for it,
/// answered under that number, and a helper may run to take it.
fn answerResent(before: *const Before, w: *const @FieldType(core.Work, "answer_ask")) bool {
    if (!mayRunIn(before, w.computer)) return false;
    const line = askLineBefore(before, w.computer, &w.fingerprint) orelse return false;
    if (line.line != w.line or line.answer != w.action) return false;
    return switch (line.status) {
        .answered => true,
        .held, .not_answered => false,
    };
}

/// How many answers are sent again to `computer`'s helper once the engine reaches it again: one for
/// each answered line with no answer on its way, while the table and the input have room.
fn resentOnListeningCount(before: *const Before, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (before.ask_lines.constSlice()) |*line| {
        if (line.computer != computer) continue;
        switch (line.status) {
            .answered => {},
            .held, .not_answered => continue,
        }
        if (line.answer == null) continue;
        if (n == limits.effects_per_input_max or before.operations.len + n >= limits.operations) break;
        if (answerUnderWayBefore(before, computer, line.line)) continue;
        n += 1;
    }
    return n;
}

/// The answer of the line an ending answer named, sent again when the line was answered
/// otherwise while it was on its way: an Allow & add withdrawn as a Deny.
fn answerChangedSince(before: *const Before, op: *const Operation, w: *const @FieldType(core.Work, "answer_ask")) ?core.Work {
    for (before.ask_lines.constSlice(), before.ask_times.constSlice()) |*line, *time| {
        if (line.computer != w.computer or !std.mem.eql(u8, &line.fingerprint, &w.fingerprint) or line.line != w.line) continue;
        switch (line.status) {
            .answered => {},
            .held, .not_answered => return null,
        }
        const now = line.answer orelse return null;
        if (now == w.action) return null;
        for (before.operations.constSlice()) |*other| switch (other.work) {
            .answer_ask => |*o| if (other.id != op.id and o.computer == w.computer and o.line == w.line) return null,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules => {},
            .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        };
        return .{ .answer_ask = .{ .computer = w.computer, .fingerprint = w.fingerprint, .line = w.line, .action = now, .version = time.answer_version } };
    }
    return null;
}

/// Whether the helper may hold an answer of the line `w` answers (`AskTime.taken`).
fn lineTaken(before: *const Before, w: *const @FieldType(core.Work, "answer_ask")) bool {
    for (before.ask_lines.constSlice(), before.ask_times.constSlice()) |*line, *time| {
        if (line.computer == w.computer and std.mem.eql(u8, &line.fingerprint, &w.fingerprint) and line.line == w.line) return time.taken;
    }
    return false;
}

/// The Allow & add a failed widening of `computer` adding rule `id` withdraws: its line is
/// answered Deny under the version a Deny goes out under now, sent unless an answer of the
/// line is on its way.
fn withdrawnAdd(before: *const Before, c: *Change, computer: ids.ComputerId, id: *const api.RuleId) void {
    for (before.ask_lines.constSlice()) |*line| {
        if (line.computer != computer or !askRuleId(line.line).eql(id)) continue;
        switch (line.status) {
            .answered => {},
            .held, .not_answered => return,
        }
        const answer = line.answer orelse return;
        switch (answer) {
            .allow_and_add => {},
            .allow_once, .deny, .always_deny => return,
        }
        const version = answerVersionOf(before, computer, line);
        c.computer = computer;
        c.ask = .{ .answered = .{ .fingerprint = line.fingerprint, .action = .deny, .version = version } };
        if (!answerUnderWayBefore(before, computer, line.line)) c.started = .{ .answer_ask = .{
            .computer = computer,
            .fingerprint = line.fingerprint,
            .line = line.line,
            .action = .deny,
            .version = version,
        } };
        return;
    }
}

/// The id of the rule an answer adds for its line's host, as the core writes it.
fn askRuleId(line: u32) api.RuleId {
    var id: api.RuleId = .{};
    const text = std.fmt.bufPrint(&id.bytes, "ask-{d}", .{line}) catch id.bytes[0..0];
    id.len = @intCast(text.len);
    return id;
}

fn askReason(comptime text: []const u8) api.RuleReason {
    var r: api.RuleReason = .{};
    @memcpy(r.bytes[0..text.len], text);
    r.len = text.len;
    return r;
}

/// What an answer does to the rules: adds the rule for its line's host, adds nothing, or cannot
/// add it (`conflicts`): that rule held with another action, or an Allow & add on a line a rule
/// holds, whose allow would never win over that hold.
const AnswerRule = union(enum) { none, adds: api.Rule, conflicts };

fn answerRule(before: *const Before, a: *const api.AskAnswer, line: *const api.AskLineRow) AnswerRule {
    const action: api.RuleAction = switch (a.action) {
        .allow_and_add => .allow,
        .always_deny => .deny,
        .allow_once, .deny => return .none,
    };
    if (action == .allow and line.rule.len > 0) return .conflicts;
    const id = askRuleId(line.line);
    if (ruleBefore(before, a.computer, &id)) |held| return if (held.action == action) .none else .conflicts;
    return .{
        .adds = .{
            .id = id,
            .action = action,
            .host = line.host,
            .method = .{},
            .path = .{},
            .reason = switch (action) {
                .allow => askReason("allowed from an ask"),
                .hold, .deny => askReason("always denied from an ask"),
            },
            // A line a tool rule holds: the rule names its tool, or any tool of the host when no
            // rule can name its kind or its shown bytes were replaced (`?`) or masked (`*`).
            .tool = if (line.tool.len == 0) .none else if (input.validToolKind(line.tool.slice()) and std.mem.indexOfAny(u8, line.tool.slice(), "?*") == null) .{ .equals = line.tool } else .any,
        },
    };
}

fn wideningUnderWay(before: *const Before, computer: ids.ComputerId) bool {
    for (before.operations.constSlice()) |*op| {
        const on = switch (op.work) {
            .allow_host, .read_host => |*w| w.change.computer,
            .grant_service => |*w| w.change.computer,
            .set_mode => |w| if (w.narrowing) continue else w.change.computer,
            .change_rules => |*w| if (w.narrowing) continue else w.change.computer,
            .apply_extension => |*w| if (w.narrowing) continue else w.change.computer,
            .revoke_host, .unread_host, .revoke_service, .attach_secret, .detach_secret, .delete_secret => continue,
            .setup, .fork, .control, .restore, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .answer_ask, .import_files => continue,
        };
        if (on == computer) return true;
    }
    return false;
}

/// Whether something is under way on what `call` names, so that the call would race with it:
/// the computer is being made or dropped, an operation holds it, or one is under way on the
/// same mode, host, attachment, secret or port.
pub fn underWay(before: *const Before, call: *const input.Call) bool {
    const ops = before.operations.constSlice();
    switch (call.*) {
        .computers_setup, .secrets_add => return false,
        .computers_start, .computers_stop, .computers_pause, .computers_resume => |a| return beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer),
        .computers_import => |*a| return beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer),
        // A computer is dropped only with nothing under way on it.
        .computers_drop => |a| {
            if (beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer)) return true;
            for (ops) |*op| {
                if (worksOn(op, a.computer)) return true;
            }
            return false;
        },
        .network_set_mode => |a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    .set_mode => |w| if (w.change.computer == a.computer) return true,
                    .setup, .fork, .control, .restore, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => {},
                    .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                }
            }
            // A mode that narrows nothing is a widening: it waits for one under way.
            const was = rowOf(&before.computers, a.computer) orelse return false;
            return !narrower(was.network_mode, a.mode) and wideningUnderWay(before, a.computer);
        },
        .network_allow_host, .network_revoke_host => |*a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    .allow_host, .revoke_host => |*w| if (w.change.computer == a.computer and w.change.host.eql(&a.host)) return true,
                    .setup, .fork, .control, .restore, .set_mode, .read_host, .unread_host, .attach_secret, .detach_secret, .delete_secret => {},
                    .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                }
            }
            // An allow that changes something is a widening: it waits for one under way.
            switch (call.*) {
                .network_allow_host => {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return !holdsHost(was, &a.host) and wideningUnderWay(before, a.computer);
                },
                else => return false,
            }
        },
        // Reading a host is its own setting: it races only with reading that host.
        .network_read_host, .network_unread_host => |*a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    .read_host, .unread_host => |*w| if (w.change.computer == a.computer and w.change.host.eql(&a.host)) return true,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => {},
                    .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                }
            }
            // A read that changes something is a widening: it waits for one under way.
            switch (call.*) {
                .network_read_host => {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return !readsHost(was, &a.host) and wideningUnderWay(before, a.computer);
                },
                else => return false,
            }
        },
        .secrets_attach => |*a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    // The same attachment, or another secret under the same variable.
                    .attach_secret => |*w| if (w.change.computer == a.computer and (w.change.secret == a.secret or w.change.env_var.eql(&a.env_var))) return true,
                    .detach_secret => |w| if (w.change.computer == a.computer and w.change.secret == a.secret) return true,
                    .delete_secret => |*w| if (w.secret == a.secret) return true,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .create_checkpoint => {},
                    .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                }
            }
            return false;
        },
        .secrets_detach => |a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    .attach_secret => |*w| if (w.change.computer == a.computer and w.change.secret == a.secret) return true,
                    .detach_secret => |w| if (w.change.computer == a.computer and w.change.secret == a.secret) return true,
                    .delete_secret => |*w| if (w.secret == a.secret) return true,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .create_checkpoint => {},
                    .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                }
            }
            return false;
        },
        .secrets_delete => |a| {
            for (ops) |*op| {
                if (worksOnSecret(op, a.secret)) return true;
            }
            return false;
        },
        .checkpoints_create => |*a| return beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer),
        .checkpoints_restore => |a| return beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer),
        // A fork reads its source: never one that is being made, dropped or restored.
        .checkpoints_fork => |*a| {
            const source = rowOf(&before.computers, a.computer) orelse return false;
            // Nor one an import is copying into.
            return beingMadeOrDropped(before, a.computer) or source.state == .restoring or importHoldsBefore(before, source);
        },
        // A link whose callback port is being bound is answered already.
        .links_approve => |a| {
            const link = rowOf(&before.links, a.link) orelse return false;
            if (beingMadeOrDropped(before, link.computer)) return true;
            for (ops) |*op| switch (op.work) {
                .bind_callback => |*w| if (w.link.link == a.link) return true,
                // Nor one that waits for the port before it to close.
                .close_port => |*w| if (w.then == a.link) return true,
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
                .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
            };
            return false;
        },
        .links_deny => |a| {
            const link = rowOf(&before.links, a.link) orelse return false;
            return beingMadeOrDropped(before, link.computer);
        },
        .ports_open => |a| return beingMadeOrDropped(before, a.computer),
        .ports_grant, .ports_revoke => |a| return beingMadeOrDropped(before, a.computer),
        .ports_close => |a| {
            const port = rowOf(&before.ports, a.port) orelse return false;
            if (beingMadeOrDropped(before, port.computer)) return true;
            return switch (port.state) {
                .open => false,
                .opening, .closing => true,
            };
        },
        // A change of the same rule, or of asking on unlisted hosts, under way; or a widening
        // that changes something while one is under way.
        .network_add_rule, .network_remove_rule, .network_ask_unlisted => {
            const rc = ruleCallOf(call) orelse return false;
            if (beingMadeOrDropped(before, rc.computer)) return true;
            if (ruleEditUnderWay(before, rc.computer, &rc.edit)) return true;
            return switch (ruleEditEffect(before, rc.computer, &rc.edit)) {
                .changes => !ruleEditNarrows(before, rc.computer, &rc.edit) and wideningUnderWay(before, rc.computer),
                .unchanged, .conflicts => false,
            };
        },
        // A line answered already, or the rule its answer adds under way, or that rule a
        // widening while one is under way.
        .network_answer_ask => |*a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            const line = answeredLine(before, a) orelse return false;
            switch (line.status) {
                .answered => return true,
                .held, .not_answered => {},
            }
            const rule = switch (answerRule(before, a, line)) {
                .adds => |r| r,
                .none, .conflicts => return false,
            };
            const edit: api.RuleEdit = .{ .add = rule };
            if (ruleEditUnderWay(before, a.computer, &edit)) return true;
            return !ruleEditNarrows(before, a.computer, &edit) and wideningUnderWay(before, a.computer);
        },
        // A line whose request still waits for your answer, or one answered of a computer
        // being made or dropped, which takes no answer.
        .network_dismiss_ask => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return false;
            const line = dismissedLine(before, a) orelse return false;
            return switch (line.status) {
                .held => true,
                .answered => moves.beingMadeOrDropped(was.state),
                .not_answered => false,
            };
        },
        // An install or an enable of any computer under way, an extension's change of this one,
        // a widening of this one, or a change under way of a host, a host read or a rule it
        // stages.
        .extensions_install, .extensions_enable => |*a| {
            if (beingMadeOrDropped(before, a.computer) or stagingBefore(before) or extensionChangeOnBefore(before, a.computer) or wideningUnderWay(before, a.computer)) return true;
            const staged = stagedForCall(before, a) orelse return false;
            for (staged.items.constSlice()) |*item| switch (item.*) {
                .rule => |*r| if (ruleEditUnderWay(before, a.computer, &.{ .add = r.* })) return true,
                .host => |*h| if (hostChangeUnderWay(before, a.computer, h, false)) return true,
                .read_host => |*h| if (hostChangeUnderWay(before, a.computer, h, true)) return true,
            };
            return false;
        },
        // An extension's change of this computer under way; a disable that widens waits for a
        // widening under way.
        .extensions_disable => |*a| {
            if (beingMadeOrDropped(before, a.computer) or extensionChangeOnBefore(before, a.computer)) return true;
            const row = extensionRowBefore(before, a.computer, &a.id) orelse return false;
            return row.enabled and !disableNarrowsBefore(before, a.computer, &a.id) and wideningUnderWay(before, a.computer);
        },
        .extensions_remove => return false,
        // A grant or a revoke of the same port of the computer under way; a grant waits for a
        // widening under way.
        .network_grant_service => |*a| return beingMadeOrDropped(before, a.computer) or serviceChangeUnderWay(before, a.computer, a.port) or wideningUnderWay(before, a.computer),
        .network_revoke_service => |*a| return beingMadeOrDropped(before, a.computer) or serviceChangeUnderWay(before, a.computer, a.port),
    }
}

/// The grant of `port` in `computer`'s row, when it has one.
fn grantOf(computer: *const api.ComputerRow, port: u16) ?*const api.ServiceGrant {
    for (computer.services.constSlice()) |*g| {
        if (g.port == port) return g;
    }
    return null;
}

/// Whether a grant or a revoke of `port` of `computer` is under way.
fn serviceChangeUnderWay(before: *const Before, computer: ids.ComputerId, port: u16) bool {
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .grant_service => |*w| if (w.change.computer == computer and w.change.port == port) return true,
        .revoke_service => |*w| if (w.change.computer == computer and w.change.port == port) return true,
        else => {},
    };
    return false;
}

/// Whether a computer is granted `port` of your Mac as a service, or a grant or a revoke of it is
/// under way: the boundary dials it until the revoke is cut, so no callback is bound there.
fn servicePortHeld(before: *const Before, port: u16) bool {
    for (before.computers.constSlice()) |*c| {
        for (c.services.constSlice()) |*g| {
            if (g.port == port) return true;
        }
    }
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .grant_service => |*w| if (w.change.port == port) return true,
        .revoke_service => |*w| if (w.change.port == port) return true,
        else => {},
    };
    return false;
}

/// How many grants of `computer` are under way.
fn grantsUnderWay(before: *const Before, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .grant_service => |*w| if (w.change.computer == computer) {
            n += 1;
        },
        else => {},
    };
    return n;
}

fn portsOf(before: *const Before, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (before.ports.constSlice()) |*p| {
        if (p.computer == computer) n += 1;
    }
    return n;
}

/// Whether `call` asks for one more row or one more operation than the tables have room for.
fn noRoom(before: *const Before, call: *const input.Call) bool {
    const no_operation = before.operations.len == limits.operations;
    switch (call.*) {
        .computers_setup, .checkpoints_fork => return before.computers.len == limits.computers or no_operation,
        .computers_start, .computers_pause, .computers_resume, .computers_drop, .computers_import => return no_operation,
        // A stop and a restore start the close of each open port with them.
        .computers_stop => |a| return before.operations.len + 1 + openPortsBefore(before, a.computer).len > limits.operations,
        .checkpoints_restore => |a| return before.operations.len + 1 + openPortsBefore(before, a.computer).len > limits.operations,
        .network_set_mode, .secrets_detach, .secrets_delete, .checkpoints_create, .ports_close => return no_operation,
        .ports_grant => |a| {
            var mine: usize = 0;
            for (before.port_grants.constSlice()) |g| {
                if (g.computer == a.computer) mine += 1;
            }
            return before.port_grants.len == limits.port_grants or mine >= limits.port_grants_per_computer;
        },
        .ports_revoke => |a| return before.operations.len + revokedPorts(before, a).len > limits.operations,
        // A host that is already allowed asks for nothing. Hosts being allowed count against
        // the computer's table, so that each has its row when its driver answers.
        .network_allow_host => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            if (holdsHost(computer, &a.host)) return false;
            var being_allowed: usize = 0;
            for (before.operations.constSlice()) |*op| {
                switch (op.work) {
                    .allow_host => |*w| if (w.change.computer == a.computer) {
                        being_allowed += 1;
                    },
                    .setup, .fork, .control, .restore, .set_mode, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => {},
                    .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                }
            }
            return computer.hosts.len + being_allowed >= limits.allowed_hosts_per_computer or no_operation;
        },
        // A host that is not allowed asks for nothing.
        .network_revoke_host => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            return holdsHost(computer, &a.host) and no_operation;
        },
        // A host already read asks for nothing. Hosts being read count against the computer's
        // table, so that each has its row when its driver answers.
        .network_read_host => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            if (readsHost(computer, &a.host)) return false;
            var being_read: usize = 0;
            for (before.operations.constSlice()) |*op| {
                switch (op.work) {
                    .read_host => |*w| if (w.change.computer == a.computer) {
                        being_read += 1;
                    },
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .unread_host, .attach_secret, .detach_secret => {},
                    .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                }
            }
            return computer.read_hosts.len + being_read >= limits.read_hosts_per_computer or no_operation;
        },
        // A host that is not read asks for nothing.
        .network_unread_host => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            return readsHost(computer, &a.host) and no_operation;
        },
        .secrets_add => return before.secrets.len == limits.secrets,
        // Attachments under way count against the table too.
        .secrets_attach => {
            var being_attached: usize = 0;
            for (before.operations.constSlice()) |*op| {
                switch (op.work) {
                    .attach_secret => being_attached += 1,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .detach_secret => {},
                    .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
                }
            }
            return before.attachments.len + being_attached >= limits.secret_attachments or no_operation;
        },
        .links_approve => |a| {
            const link = rowOf(&before.links, a.link) orelse return false;
            // The port of a sign-in given up only closes: its row makes room for the new one's.
            if (link.callback_port) |callback| if (openCallbackBefore(before, link.computer, callback) != null) return no_operation;
            return (link.callback_port != null and (before.ports.len == limits.ports or portsOf(before, link.computer) >= limits.ports_per_computer)) or no_operation;
        },
        // A denial starts no operation.
        .links_deny => return false,
        .ports_open => |a| return before.ports.len == limits.ports or portsOf(before, a.computer) >= limits.ports_per_computer or no_operation,
        // A change that changes nothing asks for nothing; a rule added needs its row too.
        .network_add_rule, .network_remove_rule, .network_ask_unlisted => {
            const rc = ruleCallOf(call) orelse return false;
            switch (ruleEditEffect(before, rc.computer, &rc.edit)) {
                .changes => {},
                .unchanged, .conflicts => return false,
            }
            return switch (rc.edit) {
                .add => noRoomForRule(before, rc.computer),
                .remove, .ask_unlisted => false,
            } or no_operation;
        },
        // An answer that adds a rule starts two operations: the rule's change and the answer.
        .network_answer_ask => |*a| {
            const line = answeredLine(before, a) orelse return false;
            return switch (answerRule(before, a, line)) {
                .adds => noRoomForRule(before, a.computer) or before.operations.len + 2 > limits.operations,
                .none => no_operation,
                .conflicts => false,
            };
        },
        // An answered line is withdrawn by an answer of its own, unless one is on its way.
        .network_dismiss_ask => |*a| {
            const line = dismissedLine(before, a) orelse return false;
            return switch (line.status) {
                .answered => !answerUnderWayBefore(before, a.computer, line.line) and no_operation,
                .held, .not_answered => false,
            };
        },
        // Everything an install or an enable adds counts against the tables from its call on,
        // and an install needs a row of its own.
        .extensions_install, .extensions_enable => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            const counts = stagedCounts(before, a);
            const adds = ruleAddsUnderWay(before, a.computer);
            if (computer.hosts.len + counts.hosts > limits.allowed_hosts_per_computer or computer.read_hosts.len + counts.reads > limits.read_hosts_per_computer) return true;
            if (rulesOfBefore(before, a.computer) + adds.here + counts.rules > limits.rules_per_computer or before.rules.len + adds.all + counts.rules > limits.rules) return true;
            const installs = switch (call.*) {
                .extensions_install => true,
                else => false,
            };
            return (installs and before.extensions.len == limits.extension_installs) or no_operation;
        },
        .extensions_disable => |*a| {
            const row = extensionRowBefore(before, a.computer, &a.id) orelse return false;
            return row.enabled and no_operation;
        },
        .extensions_remove => return false,
        // Grants under way count against the computer's list, so that each has its place when
        // its driver answers.
        .network_grant_service => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            return computer.services.len + grantsUnderWay(before, a.computer) >= api.services_max or no_operation;
        },
        // A port that is not granted asks for nothing.
        .network_revoke_service => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            return grantOf(computer, a.port) != null and no_operation;
        },
    }
}

/// Whether the core has reason to refuse `call` with `code` in the state before it. A call may
/// have several reasons to be refused; which one the core gives first is said by the laws of
/// what it is about, where it matters.
pub fn reasonHolds(before: *const Before, call: *const input.Call, code: api.ErrorCode) bool {
    switch (code) {
        // What a session, the place a call comes from, validation, a driver or the loop gives:
        // never a reason to refuse a call the core carries out.
        .engine_unreachable, .version_unsupported, .unauthenticated, .session_evicted, .number_too_low, .content_differs => return false,
        .source_full, .record_behind, .outcome_unknown, .disk_too_small, .invalid_host => return false,
        // A sign-in's callback opens only with its link.
        .not_allowed => switch (call.*) {
            .ports_open => |a| return a.kind == .oneshot_callback,
            else => return false,
        },
        .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .driver_failed => return false,
        // What the engine reads of its extensions, before the core sees the call.
        .changed_since_shown, .unknown_extension, .shipped_with_ravine, .manifest_refused, .already_imported => return false,
        .extension_installed => switch (call.*) {
            .extensions_install => |*a| return extensionRowBefore(before, a.computer, &a.id) != null,
            else => return false,
        },
        .extension_not_installed => switch (call.*) {
            .extensions_enable => |*a| return extensionRowBefore(before, a.computer, &a.id) == null,
            .extensions_disable => |*a| return extensionRowBefore(before, a.computer, &a.id) == null,
            else => return false,
        },
        // Enabled already; or, to be removed, enabled on a computer or changing on one.
        .extension_enabled => switch (call.*) {
            .extensions_enable => |*a| return if (extensionRowBefore(before, a.computer, &a.id)) |row| row.enabled else false,
            .extensions_remove => |*a| {
                for (before.operations.constSlice()) |*op| switch (op.work) {
                    .apply_extension => |*w| if (w.change.id.eql(&a.id)) return true,
                    else => {},
                };
                for (before.extensions.constSlice()) |*row| {
                    if (row.id.eql(&a.id) and row.enabled) return true;
                }
                return false;
            },
            else => return false,
        },
        // A rule it stages has the id of a rule the computer holds.
        .rule_id_taken => switch (call.*) {
            .extensions_install, .extensions_enable => |*a| {
                const staged = stagedForCall(before, a) orelse return false;
                for (staged.items.constSlice()) |*item| switch (item.*) {
                    .rule => |*r| if (ruleBefore(before, a.computer, &r.id) != null) return true,
                    .host, .read_host => {},
                };
                return false;
            },
            else => return false,
        },
        .unknown_panel, .panel_refused => return false,
        // What an import's driver ends it with: never a reason to refuse a call.
        .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import => return false,
        // A grant of a port below 1024, where only a privileged program listens.
        .invalid_port => switch (call.*) {
            .network_grant_service => |*a| return a.port < input.service_port_min,
            else => return false,
        },
        // A grant of a port the computer holds already.
        .service_granted => switch (call.*) {
            .network_grant_service => |*a| return if (rowOf(&before.computers, a.computer)) |c| grantOf(c, a.port) != null else false,
            else => return false,
        },
        // A revoke of a port the computer is not granted.
        .unknown_service => switch (call.*) {
            .network_revoke_service => |*a| return if (rowOf(&before.computers, a.computer)) |c| grantOf(c, a.port) == null else false,
            else => return false,
        },
        // An answer of a held call to a service that would add a rule.
        .once_only => switch (call.*) {
            .network_answer_ask => |*a| {
                const line = answeredLine(before, a) orelse return false;
                return line.service != 0 and switch (a.action) {
                    .allow_and_add, .always_deny => true,
                    .allow_once, .deny => false,
                };
            },
            else => return false,
        },
        .port_grant_overlaps => switch (call.*) {
            .ports_grant => |a| {
                for (before.port_grants.constSlice()) |g| {
                    if (g.computer == a.computer and g.first <= a.last and a.first <= g.last) return true;
                }
                return false;
            },
            else => return false,
        },
        .unknown_port_grant => switch (call.*) {
            .ports_revoke => |a| {
                for (before.port_grants.constSlice()) |g| {
                    if (std.meta.eql(g, a)) return false;
                }
                return true;
            },
            else => return false,
        },
        .table_full => return noRoom(before, call),
        .operation_under_way => return underWay(before, call),
        .invalid_input => switch (call.*) {
            // A name another computer has.
            .computers_setup => |*a| {
                for (before.computers.constSlice()) |*c| {
                    if (c.name.eql(&a.name)) return true;
                }
                return false;
            },
            .checkpoints_fork => |*a| {
                for (before.computers.constSlice()) |*c| {
                    if (c.name.eql(&a.name)) return true;
                }
                return false;
            },
            // The computer already has this secret, or another under this variable.
            .secrets_attach => |*a| {
                for (before.attachments.constSlice()) |*row| {
                    if (row.computer == a.computer and (row.secret == a.secret or row.env_var.eql(&a.env_var))) return true;
                }
                return false;
            },
            // The secret is not attached to the computer.
            .secrets_detach => |a| {
                for (before.attachments.constSlice()) |*row| {
                    if (row.computer == a.computer and row.secret == a.secret) return false;
                }
                return true;
            },
            .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_delete => return false,
            .checkpoints_create, .checkpoints_restore, .links_approve, .links_deny, .ports_open, .ports_close, .ports_grant, .ports_revoke, .network_remove_rule, .network_ask_unlisted => return false,
            // Another rule holds the id.
            .network_add_rule => |*a| return ruleEditEffect(before, a.computer, &.{ .add = a.rule }) == .conflicts,
            // The rule the answer adds is held with another action.
            .network_answer_ask => |*a| {
                const line = answeredLine(before, a) orelse return false;
                return switch (line.status) {
                    .held, .not_answered => answerRule(before, a, line) == .conflicts,
                    .answered => false,
                };
            },
            .network_dismiss_ask, .network_grant_service, .network_revoke_service => return false,
            // Parts it cannot take: none staged when it counts some, one thing twice, a host
            // already allowed or read, a rule of another extension.
            .extensions_install, .extensions_enable => |*a| return stagedWrongly(before, a),
            .extensions_disable, .extensions_remove => return false,
        },
        .unknown_computer => {
            const named: ids.ComputerId = switch (call.*) {
                .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => |a| a.computer,
                .computers_import => |*a| a.computer,
                .network_set_mode => |a| a.computer,
                .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host => |*a| a.computer,
                .secrets_attach => |*a| a.computer,
                .secrets_detach => |a| a.computer,
                .checkpoints_create => |*a| a.computer,
                .checkpoints_restore => |a| a.computer,
                .checkpoints_fork => |*a| a.computer,
                .ports_open => |a| a.computer,
                .ports_grant, .ports_revoke => |a| a.computer,
                .network_add_rule => |*a| a.computer,
                .network_remove_rule => |*a| a.computer,
                .network_ask_unlisted => |a| a.computer,
                .network_answer_ask => |*a| a.computer,
                .network_dismiss_ask => |*a| a.computer,
                .network_grant_service => |*a| a.computer,
                .network_revoke_service => |*a| a.computer,
                .extensions_install, .extensions_enable => |*a| a.computer,
                .extensions_disable => |*a| a.computer,
                .computers_setup, .secrets_add, .secrets_delete, .links_approve, .links_deny, .ports_close, .extensions_remove => return false,
            };
            return rowOf(&before.computers, named) == null;
        },
        // What `moves.table` refuses a control with.
        .invalid_state, .computer_running => {
            if (controlOf(call)) |c| {
                const was = rowOf(&before.computers, c.computer) orelse return false;
                return switch (moves.step(c.control, was.state)) {
                    .refused => |refusal| refusal == code,
                    .moves => false,
                };
            }
            // A checkpoint is taken or restored only of a computer whose state is known and not
            // between two; a port is opened only into a computer that runs.
            if (code != .invalid_state) return false;
            switch (call.*) {
                .checkpoints_create => |*a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return !moves.observedAndSettled(was.state);
                },
                .checkpoints_restore => |a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return !moves.observedAndSettled(was.state);
                },
                .ports_open => |a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return !moves.listens(was.state);
                },
                // Nothing is forked of a computer a helper the engine lost sight of may write.
                .checkpoints_fork => |*a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return was.state == .not_observed;
                },
                // Files are imported only into a computer that runs.
                .computers_import => |*a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return was.state != .running;
                },
                .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove => return false,
                .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
                .secrets_delete, .links_approve, .links_deny, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return false,
            }
        },
        .duplicate_secret_name => switch (call.*) {
            .secrets_add => |*a| {
                for (before.secrets.constSlice()) |*s| {
                    if (s.name.eql(&a.name)) return true;
                }
                return false;
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve => return false,
            .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return false,
        },
        .empty_hosts => switch (call.*) {
            .secrets_add => |*a| return a.allowed_hosts.len == 0,
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve => return false,
            .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return false,
        },
        .unknown_secret => {
            const named: ids.SecretId = switch (call.*) {
                .secrets_attach => |*a| a.secret,
                .secrets_detach => |a| a.secret,
                .secrets_delete => |a| a.secret,
                .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
                .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .checkpoints_create => return false,
                .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return false,
            };
            return rowOf(&before.secrets, named) == null;
        },
        .unknown_checkpoint => switch (call.*) {
            .checkpoints_restore => |a| return checkpointRefused(before, a.checkpoint),
            .checkpoints_fork => |*a| return checkpointRefused(before, a.checkpoint),
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .links_approve, .links_deny, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return false,
        },
        .unknown_link => switch (call.*) {
            .links_approve, .links_deny => |a| return rowOf(&before.links, a.link) == null,
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return false,
        },
        .port_busy => switch (call.*) {
            // A callback takes its own number on your Mac, which no port of any computer holds,
            // and in its computer, where no port of that computer holds it.
            .links_approve => |a| {
                const link = rowOf(&before.links, a.link) orelse return false;
                const callback = link.callback_port orelse return false;
                if (openCallbackBefore(before, link.computer, callback) != null) return false;
                if (servicePortHeld(before, callback)) return true;
                for (before.ports.constSlice()) |*p| {
                    if (p.host_port == callback or (p.computer == link.computer and p.guest_port == callback)) return true;
                }
                return false;
            },
            .ports_open => |a| {
                for (before.ports.constSlice()) |*p| {
                    if (p.computer == a.computer and p.guest_port == a.guest_port) return true;
                }
                return false;
            },
            // The port of your Mac a port of any computer holds.
            .network_grant_service => |*a| {
                for (before.ports.constSlice()) |*p| {
                    if (p.host_port == a.port) return true;
                }
                return false;
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_deny, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_revoke_service, .ports_grant, .ports_revoke => return false,
        },
        .expired => switch (call.*) {
            .links_approve => |a| {
                const link = rowOf(&before.links, a.link) orelse return false;
                return due(before.awake_ns, link);
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_deny, .ports_open => return false,
            .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove => return false,
            .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return false,
            // The ask changed since the answer was given on it, or holds no such line.
            .network_answer_ask => |*a| return rowOf(&before.computers, a.computer) != null and answeredLine(before, a) == null,
            // No such shown line.
            .network_dismiss_ask => |*a| return rowOf(&before.computers, a.computer) != null and dismissedLine(before, a) == null,
        },
        .unknown_port => switch (call.*) {
            .ports_close => |a| return rowOf(&before.ports, a.port) == null,
            .ports_grant, .ports_revoke => return false,
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => return false,
            .ports_open, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service => return false,
        },
        .not_supported_in_mvp => switch (call.*) {
            .ports_open, .ports_grant, .ports_revoke => return false,
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => return false,
            .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service => return false,
        },
    }
}

fn callIsRefusedForAReasonThatHolds(t: *const Transition, its_case: *bool) ?[]const u8 {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    its_case.* = true;
    switch (reply.*) {
        .refused => |code| if (!reasonHolds(t.before, &r.call, code)) return "a call was refused with a failure whose reason does not hold",
        .accepted => for (std.enums.values(api.ErrorCode)) |code| {
            if (reasonHolds(t.before, &r.call, code)) return "a call was accepted while a reason to refuse it holds";
        },
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// What an accepted call and the end of an operation change
// ---------------------------------------------------------------------------------------------

/// A computer that a call adds, as far as the call decides it: it starts being made, at no
/// checkpoint, with no allowed host, held by the operation that makes it.
const NewComputer = struct {
    name: api.ComputerName,
    network_mode: api.NetworkMode,
    parent_computer: ?ids.ComputerId,
    parent_checkpoint: ?ids.CheckpointId,
};

/// Whether the input changes which operation holds the computer it works on.
const Hold = enum {
    as_it_was,
    /// The operation the input starts holds it.
    taken,
    /// The operation the input ends held it.
    released,
};

/// What an accepted call, or the end of an operation, changes of the state. Each field names one
/// thing that differs from the state before the input, and what no field names is as it was.
/// The events of the input say the same things, one event for each, in the order of `tells`.
const Change = struct {
    /// A link that is resolved, and how.
    link: ?api.LinkResolved = null,
    /// A computer that is added.
    added: ?NewComputer = null,
    /// A computer that is removed, with every row that belongs to it.
    removed: ?ids.ComputerId = null,
    /// The computer whose row changes, then each thing that changes of it.
    computer: ?ids.ComputerId = null,
    state: ?api.ComputerState = null,
    /// Why it is paused, when the input gives or takes it by itself; otherwise its state does.
    cause: union(enum) { by_state, now: ?api.PauseCause } = .by_state,
    checkpoint: ?ids.CheckpointId = null,
    /// Of the checkpoint reached: whether it was just taken, and the label it was asked for with.
    checkpoint_taken: bool = false,
    checkpoint_label: ?api.Label = null,
    checkpoint_trigger: ?api.CheckpointTrigger = null,
    network_mode: ?api.NetworkMode = null,
    host_allowed: ?*const api.Host = null,
    host_revoked: ?*const api.Host = null,
    host_read: ?*const api.Host = null,
    host_unread: ?*const api.Host = null,
    /// A service granted to `computer`, with its grant's id, and one revoked, by its port.
    service_granted: ?api.ServiceGrant = null,
    service_revoked: ?u16 = null,
    hold: Hold = .as_it_was,
    secret_added: ?*const input.SecretMeta = null,
    attached: ?*const api.Attach = null,
    detached: ?api.Detach = null,
    /// A secret being deleted: attached nowhere from the call on, each attachment told gone.
    unattached: ?ids.SecretId = null,
    /// The computer a holding operation that ended held: its closes waiting to be asked again
    /// whose helper is no longer its own end with it (`retired`).
    retires: ?ids.ComputerId = null,
    secret_deleted: ?ids.SecretId = null,
    /// A port that is added, being opened.
    port_added: ?api.PortRow = null,
    port_state: ?api.PortStateChanged = null,
    port_closed: ?api.PortClosed = null,
    /// A checkpoint is handed out, to be made.
    checkpoint_handed_out: bool = false,
    /// A checkpoint whose creation failed is remembered.
    checkpoint_failed: ?ids.CheckpointId = null,
    /// The computer's helper generation and policy numbers, when they change.
    helper_gen: ?u32 = null,
    policy_epoch: ?u64 = null,
    acked_epoch: ?u64 = null,
    /// A computer whose run ends: its pending links are cancelled, and, when `ports`, its open
    /// ports closed.
    run_ended: ?RunEnded = null,
    /// The work of the operation that starts.
    started: ?core.Work = null,
    /// The operation that ends, and how.
    ended: ?api.OperationFinished = null,
    /// The operation the input moves to its next step, as it is after it.
    went_on: ?Operation = null,
    /// The mark of `computer` as the input leaves it.
    mark: ?core.ComputerMark = null,
    /// A computer that may hold a secret from now on, and one that no longer does.
    holder_added: ?core.Holder = null,
    holder_removed: ?core.Holder = null,
    /// A computer that holds no secret's value any more: it stopped.
    holders_gone: ?ids.ComputerId = null,
    /// A computer that starts, handed every secret attached to it, or being attached.
    holders_restored: ?ids.ComputerId = null,
    /// A change of `computer`'s rules taken in: a narrowing from its call on, a widening once
    /// applied.
    rule_edit: ?api.RuleEdit = null,
    /// What the input does to a line of `computer`'s ask.
    ask: AskChange = .none,
    /// A second operation, started after `started`: an answer after the rule it adds.
    also_started: ?core.Work = null,
    /// A computer whose helper the engine reaches again: its answers on their way are asked again
    /// with their tries counted from zero, and its answered lines with none on its way are sent
    /// again (`resentOnListeningCount`).
    relistens: ?ids.ComputerId = null,
    /// A narrowing of `computer`: the rules Allow & add answers are adding to it are taken in
    /// first (`carriedRule`).
    carries: bool = false,
    /// An extension's change of `computer` taken in: an install or an enable adds what was
    /// staged for it and enables its row; a disable takes its rules out and disables its row.
    taken_in: ?core.effects.ExtensionChange = null,
    /// An extension removed: its rows go.
    extension_removed: ?api.ExtensionId = null,
    /// The staging as the input leaves it.
    staging: Staging = .as_it_was,
    /// The line of an import that ends, or of a copy-in whose setup or start ended with no next
    /// step: told just before the end of its operation.
    imported: ?api.FilesImported = null,
    /// Open ports turned closing, each with a close that must hold, started in this order after
    /// any other operation the input starts: a stop's, a restore's or a revoke's.
    closings: api.List(ids.PortId, limits.ports_per_computer) = .{},
    /// A pre-grant added, or removed.
    grant_added: ?api.PortRange = null,
    grant_removed: ?api.PortRange = null,
    /// A computer's listeners as the input tells them, whole: its rows move after every other
    /// computer's.
    listeners: ?api.ListenerSet = null,
};

const empty_change: Change = .{};

/// Returns a thread-local `Change` reset to its defaults without zeroing large optional payloads
/// or unused `closings` slots on every transition check.
fn freshChange() *Change {
    const S = struct {
        threadlocal var buf: Change = .{};
    };
    const c = &S.buf;
    const info = @typeInfo(Change).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (comptime core.meta.isList(F)) {
            @field(c, name).len = 0;
        } else if (comptime @typeInfo(F) == .optional) {
            @field(c, name) = null;
        } else {
            @field(c, name) = @field(empty_change, name);
        }
    }
    return c;
}

/// What an input does to the parts staged for an extension's install or enable.
const Staging = union(enum) {
    as_it_was,
    cleared,
    empty: struct { computer: ids.ComputerId, id: api.ExtensionId, digest: [32]u8 },
};

const LineRef = struct { fingerprint: [32]u8, line: u32 };

/// What an input does to a line of a computer's ask, as the core decides it.
const AskChange = union(enum) {
    none,
    /// A request held: it opens a line, or joins the open line of its fingerprint.
    held: input.Held,
    /// Your answer to a line, on its way to the helper.
    answered: struct { fingerprint: [32]u8, action: api.AskAction, version: u64 },
    /// An answer the helper took, or whose reply was lost: the helper may hold it.
    taken: LineRef,
    /// An answer the helper refused, or that had no helper to take it: unless the helper may
    /// hold an earlier one, the line closes when you set it aside, and else waits for another.
    refused: LineRef,
    /// An answered line you set aside: its answer becomes a Deny under `deny`, when set.
    withdrawn: struct { fingerprint: [32]u8, line: u32, deny: ?u64 },
    /// A yes spent, or a deny used up: the line closes.
    closed: LineRef,
    /// A line you set aside: it closes.
    dismissed: LineRef,
    /// A held request ended at Ravine's limit, by its program or by a stop: its held line is not
    /// answered.
    ended: struct { fingerprint: [32]u8, how: input.HoldEnd },
};

/// The secrets a starting `computer` is handed that it was not holding, in the order the core
/// takes them: its attachments, then the attachments under way to it.
fn restoredHolders(before: *const Before, computer: ids.ComputerId, out: *[limits.holders]core.Holder) []const core.Holder {
    var n: usize = 0;
    const held = struct {
        fn listed(b: *const Before, list: []const core.Holder, secret: ids.SecretId, c: ids.ComputerId) bool {
            for (b.holders.constSlice()) |*h| if (h.secret == secret and h.computer == c) return true;
            for (list) |*h| if (h.secret == secret and h.computer == c) return true;
            return false;
        }
    }.listed;
    for (before.attachments.constSlice()) |*a| {
        if (a.computer != computer or held(before, out[0..n], a.secret, computer)) continue;
        out[n] = .{ .secret = a.secret, .computer = computer };
        n += 1;
    }
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .attach_secret => |*w| if (w.change.computer == computer and !held(before, out[0..n], w.change.secret, computer)) {
            out[n] = .{ .secret = w.change.secret, .computer = computer };
            n += 1;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .detach_secret, .apply_extension, .grant_service, .revoke_service => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .import_files => {},
    };
    return out[0..n];
}

/// A computer whose run ends (`ports`): its pending links cancelled and what its helper held of
/// its ask let go. Once the run is gone (`gone`), its open ports went with its helper, and its
/// listeners with it; while a stop or a restore is only asked, its open ports are closing.
const RunEnded = struct { computer: ids.ComputerId, ports: bool, gone: bool = true };

fn linkEnds(c: *const Change, link: *const api.LinkRow) bool {
    const ended = c.run_ended orelse return false;
    return ended.computer == link.computer;
}

fn portEnds(c: *const Change, port: *const api.PortRow) bool {
    const ended = c.run_ended orelse return false;
    if (!ended.ports or !ended.gone or ended.computer != port.computer) return false;
    return switch (port.state) {
        .open => true,
        .opening, .closing => false,
    };
}

/// The rules as the input leaves them: those of a computer removed gone, and the change of
/// `c.computer`'s rules taken in.
fn rulesAre(t: *const Transition, c: *const Change) bool {
    const edit_modifies = if (c.rule_edit) |e| e != .ask_unlisted else false;
    if (c.removed == null and !c.carries and !edit_modifies and c.taken_in == null) {
        return same.eql(@TypeOf(t.before.rules), &t.before.rules, &t.after.rules);
    }
    return rulesAreChanged(t, c);
}

fn rulesAreChanged(t: *const Transition, c: *const Change) bool {
    const after = t.after.rules.constSlice();
    const remove_id: ?*const api.RuleId = if (c.rule_edit) |*edit| switch (edit.*) {
        .remove => |*id| id,
        .add, .ask_unlisted => null,
    } else null;
    const disable_change: ?*const core.effects.ExtensionChange = if (c.taken_in) |*change| switch (change.action) {
        .disable => change,
        .install, .enable => null,
    } else null;

    var j: usize = 0;
    var removed_edit = false;
    var removed_before_count: usize = 0;
    var disabled_before_count: usize = 0;
    for (t.before.rules.constSlice()) |*row| {
        if (c.removed) |gone| {
            if (row.computer == gone) continue;
        }
        if (remove_id) |id| {
            if (!removed_edit and c.computer != null and row.computer == c.computer.? and row.rule.id.eql(id)) {
                removed_edit = true;
                removed_before_count += 1;
                continue;
            }
        }
        if (disable_change) |ch| {
            if (row.computer == ch.computer and row.rule.extension.eql(&ch.id)) {
                disabled_before_count += 1;
                continue;
            }
        }
        if (j == after.len or !same.eql(api.RuleRow, row, &after[j])) return false;
        j += 1;
    }

    if (c.carries) {
        const computer = c.computer orelse return false;
        // Original order adds carried rules before `rule_edit` and `taken_in == .disable`.
        var pre_edit_len = j + removed_before_count + disabled_before_count;
        for (t.before.operations.constSlice()) |*op| {
            const r = carriedRule(t.before, computer, op) orelse continue;
            if (pre_edit_len >= limits.rules) return false;
            pre_edit_len += 1;
            if (remove_id) |id| {
                if (!removed_edit and r.id.eql(id)) {
                    removed_edit = true;
                    continue;
                }
            }
            if (disable_change) |ch| {
                if (computer == ch.computer and r.extension.eql(&ch.id)) continue;
            }
            if (j == after.len) return false;
            const want: api.RuleRow = .{ .computer = computer, .rule = r };
            if (!same.eql(api.RuleRow, &want, &after[j])) return false;
            j += 1;
        }
    }

    if (c.rule_edit) |*edit| switch (edit.*) {
        .add => |*r| {
            const computer = c.computer orelse return false;
            if (j == after.len) return false;
            const want: api.RuleRow = .{ .computer = computer, .rule = r.* };
            if (!same.eql(api.RuleRow, &want, &after[j])) return false;
            j += 1;
        },
        .remove, .ask_unlisted => {},
    };

    if (c.taken_in) |*change| switch (change.action) {
        .install, .enable => if (stagedBefore(t.before, change)) |staged| for (staged.items.constSlice()) |*item| switch (item.*) {
            .rule => |*r| {
                const present = for (after[0..j]) |*row| {
                    if (row.computer == change.computer and row.rule.id.eql(&r.id)) break true;
                } else false;
                if (!present) {
                    if (j == after.len) return false;
                    const want: api.RuleRow = .{ .computer = change.computer, .rule = r.* };
                    if (!same.eql(api.RuleRow, &want, &after[j])) return false;
                    j += 1;
                }
            },
            .host, .read_host => {},
        },
        .disable => {},
    };
    return j == after.len;
}

/// The extensions installed as the input leaves them: those of a computer removed gone, the
/// change taken in, and those of an extension removed gone.
fn extensionsAre(t: *const Transition, c: *const Change) bool {
    if (c.removed == null and c.extension_removed == null and c.taken_in == null) {
        return same.eql(@TypeOf(t.before.extensions), &t.before.extensions, &t.after.extensions);
    }
    const after = t.after.extensions.constSlice();
    var j: usize = 0;
    var seen_taken = false;
    for (t.before.extensions.constSlice()) |*row| {
        const gone = if (c.removed) |computer| row.computer == computer else false;
        const removed = if (c.extension_removed) |*id| row.id.eql(id) else false;
        if (gone or removed) continue;
        if (j == after.len) return false;
        if (c.taken_in) |*change| {
            if (!seen_taken and row.computer == change.computer and row.id.eql(&change.id)) {
                seen_taken = true;
                var want = row.*;
                switch (change.action) {
                    .install, .enable => {
                        want.digest = change.digest;
                        want.enabled = true;
                    },
                    .disable => want.enabled = false,
                }
                if (!same.eql(api.ExtensionRow, &want, &after[j])) return false;
                j += 1;
                continue;
            }
        }
        if (!same.eql(api.ExtensionRow, row, &after[j])) return false;
        j += 1;
    }
    if (c.taken_in) |*change| if (!seen_taken) switch (change.action) {
        .install, .enable => {
            if (j == after.len) return false;
            const want: api.ExtensionRow = .{ .computer = change.computer, .id = change.id, .digest = change.digest, .enabled = true };
            if (!same.eql(api.ExtensionRow, &want, &after[j])) return false;
            j += 1;
        },
        .disable => {},
    };
    return j == after.len;
}

/// The staging as the input leaves it.
fn stagingAre(t: *const Transition, c: *const Change) bool {
    return switch (c.staging) {
        .as_it_was => same.eql(@FieldType(State, "extension_staging"), &t.before.extension_staging, &t.after.extension_staging),
        .cleared => t.after.extension_staging.len == 0,
        .empty => |*e| blk: {
            if (t.after.extension_staging.len != 1) break :blk false;
            const row = &t.after.extension_staging.items[0];
            break :blk row.computer == e.computer and row.id.eql(&e.id) and std.mem.eql(u8, &row.digest, &e.digest) and row.total == 0 and row.items.len == 0;
        },
    };
}

/// Tells what an extension's change taken in did: each staged thing added, then its row; or each
/// of its rules taken out, then its row.
fn tellTaken(t: *const Transition, told: *Told, change: *const core.effects.ExtensionChange) void {
    switch (change.action) {
        .install, .enable => {
            const was = rowOf(&t.before.computers, change.computer) orelse {
                told.as_told = false;
                return;
            };
            if (stagedBefore(t.before, change)) |staged| {
                const items = staged.items.constSlice();
                var host_len: usize = was.hosts.len;
                var read_len: usize = was.read_hosts.len;
                for (items, 0..) |*item, i| switch (item.*) {
                    .host => |*h| {
                        const in_was = for (was.hosts.constSlice()) |*x| {
                            if (x.eql(h)) break true;
                        } else false;
                        const earlier = for (items[0..i]) |*e| switch (e.*) {
                            .host => |*x| if (x.eql(h)) break true,
                            .read_host, .rule => {},
                        } else false;
                        if (!in_was and !earlier) {
                            if (host_len == @TypeOf(was.hosts).capacity) {
                                told.as_told = false;
                                return;
                            }
                            host_len += 1;
                            told.next(.{ .host_allowed = .{ .computer = change.computer, .host = h.* } });
                        }
                    },
                    .read_host => |*h| {
                        const in_was = for (was.read_hosts.constSlice()) |*r| {
                            if (r.eql(h)) break true;
                        } else false;
                        const earlier = for (items[0..i]) |*e| switch (e.*) {
                            .read_host => |*x| if (x.eql(h)) break true,
                            .host, .rule => {},
                        } else false;
                        if (!in_was and !earlier) {
                            if (read_len == @TypeOf(was.read_hosts).capacity) {
                                told.as_told = false;
                                return;
                            }
                            read_len += 1;
                            told.next(.{ .host_read = .{ .computer = change.computer, .host = h.* } });
                        }
                    },
                    .rule => |*r| {
                        const earlier = for (items[0..i]) |*e| switch (e.*) {
                            .rule => |*x| if (x.id.eql(&r.id)) break true,
                            .host, .read_host => {},
                        } else false;
                        if (!earlier and ruleBefore(t.before, change.computer, &r.id) == null) told.next(.{ .rule_added = .{ .computer = change.computer, .rule = r.* } });
                    },
                };
            }
            told.next(.{ .extension_row = .{ .computer = change.computer, .id = change.id, .digest = change.digest, .enabled = true } });
        },
        .disable => {
            for (t.before.rules.constSlice()) |*r| {
                if (r.computer == change.computer and r.rule.extension.eql(&change.id)) told.next(.{ .rule_removed = .{ .computer = change.computer, .id = r.rule.id } });
            }
            if (extensionRowBefore(t.before, change.computer, &change.id)) |row| {
                var now = row.*;
                now.enabled = false;
                told.next(.{ .extension_row = now });
            }
        },
    }
}

/// The lines of the asks as an input leaves them, the events that tell it, and the ask revision
/// of the computer whose lines change.
const AskModel = struct {
    lines: @FieldType(State, "ask_lines"),
    times: @FieldType(State, "ask_times"),
    next_line: u32,
    computer: ?ids.ComputerId = null,
    revision: u64 = 0,
    /// A line closed to make room, then the line changed.
    events: [2]api.Event = undefined,
    told: usize = 0,

    fn revisionOf(m: *const AskModel, was: *const api.ComputerRow) u64 {
        return if (m.computer) |id| (if (id == was.id) m.revision else was.ask_revision) else was.ask_revision;
    }

    fn index(m: *const AskModel, computer: ids.ComputerId, fingerprint: *const [32]u8) ?usize {
        for (m.lines.constSlice(), 0..) |*l, at| {
            if (l.computer == computer and std.mem.eql(u8, &l.fingerprint, fingerprint)) return at;
        }
        return null;
    }

    fn tell(m: *AskModel, event: api.Event) void {
        m.events[m.told] = event;
        m.told += 1;
    }

    /// The line at `at` changed: once shown, it takes the computer's next revision, and is told.
    fn told_line(m: *AskModel, at: usize) void {
        if (!m.times.items[at].shown) return;
        m.revision += 1;
        m.lines.items[at].revision = m.revision;
        m.tell(.{ .ask_line = m.lines.items[at] });
    }

    /// The line at `at` closes: told, with the next revision, once it was shown.
    fn close(m: *AskModel, at: usize) void {
        const line = m.lines.items[at];
        const shown = m.times.items[at].shown;
        m.lines.orderedRemove(at);
        m.times.orderedRemove(at);
        if (!shown) return;
        m.revision += 1;
        m.tell(.{ .ask_line_closed = .{ .computer = line.computer, .fingerprint = line.fingerprint, .line = line.line, .revision = m.revision } });
    }

    fn linesOf(m: *const AskModel, computer: ids.ComputerId) usize {
        var n: usize = 0;
        for (m.lines.constSlice()) |*l| n += @intFromBool(l.computer == computer);
        return n;
    }

    /// The line of `computer` not answered that was last seen longest ago.
    fn oldestNotAnswered(m: *const AskModel, computer: ids.ComputerId) ?usize {
        var oldest: ?usize = null;
        for (m.lines.constSlice(), m.times.constSlice(), 0..) |*l, *t, i| {
            if (l.computer != computer) continue;
            switch (l.status) {
                .not_answered => {},
                .held, .answered => continue,
            }
            if (oldest) |o| if (t.last_ns >= m.times.items[o].last_ns) continue;
            oldest = i;
        }
        return oldest;
    }
};

/// What a held request does to the line of its fingerprint before the input: it joins it, or
/// the line is left long unanswered and the request opens a new one.
const Joins = enum { none, joins, stale };

fn joinsLine(before: *const Before, h: *const input.Held) Joins {
    for (before.ask_lines.constSlice(), before.ask_times.constSlice()) |*l, *t| {
        if (l.computer != h.computer or !std.mem.eql(u8, &l.fingerprint, &h.fingerprint)) continue;
        return switch (l.status) {
            .not_answered => if (before.awake_ns -| t.last_ns >= limits.ask_rejoin_ns) .stale else .joins,
            .held, .answered => .joins,
        };
    }
    return .none;
}

/// The line whose yes a new request of `computer` takes the place of: the computer holds its share of
/// lines and none is not answered, an operation has room to take the yes back, and of its lines
/// answered Allow once, with no answer on its way, it was seen longest ago, `limits.ask_yes_unused_ns`
/// or more.
fn yesMakingRoom(before: *const Before, computer: ids.ComputerId) ?*const api.AskLineRow {
    if (before.operations.isFull()) return null;
    var share: usize = 0;
    var oldest: ?*const api.AskLineRow = null;
    var oldest_ns: u64 = 0;
    for (before.ask_lines.constSlice(), before.ask_times.constSlice()) |*l, *t| {
        if (l.computer != computer) continue;
        share += 1;
        switch (l.status) {
            .not_answered => return null,
            .held => continue,
            .answered => {},
        }
        if (l.answer != .allow_once or answerUnderWayBefore(before, computer, l.line)) continue;
        if (before.awake_ns -| t.last_ns < limits.ask_yes_unused_ns) continue;
        if (oldest != null and t.last_ns >= oldest_ns) continue;
        oldest = l;
        oldest_ns = t.last_ns;
    }
    return if (share >= limits.ask_lines_per_computer) oldest else null;
}

fn initAskModel(m: *AskModel, t: *const Transition, c: *const Change) void {
    same.copyTable(&m.lines, &t.before.ask_lines);
    same.copyTable(&m.times, &t.before.ask_times);
    m.next_line = t.before.next_ask_line;
    m.computer = null;
    m.revision = 0;
    m.told = 0;
    // A computer removed takes its lines with it: its drop tells it.
    if (c.removed) |gone| {
        var k: usize = 0;
        while (k < m.lines.len) {
            if (m.lines.items[k].computer == gone) {
                m.lines.orderedRemove(k);
                m.times.orderedRemove(k);
            } else k += 1;
        }
    }
    // Only a run that ends ends its holds; a switch to closed only cancels its links.
    const run_ended: ?RunEnded = if (c.run_ended) |e| (if (e.ports) e else null) else null;
    const id: ids.ComputerId = if (run_ended) |e| e.computer else switch (c.ask) {
        .none => return,
        .held, .answered, .taken, .refused, .withdrawn, .closed, .dismissed, .ended => c.computer orelse return,
    };
    const row = rowOf(&t.before.computers, id) orelse return;
    m.computer = id;
    m.revision = row.ask_revision;
    // A request held by the helper of a run that ended waits for the same request sent again.
    if (run_ended != null) for (m.lines.slice()) |*l| {
        if (l.computer != id) continue;
        switch (l.status) {
            .held => l.status = .not_answered,
            .not_answered, .answered => {},
        }
    };
    const now = t.before.awake_ns;
    switch (c.ask) {
        .none => {},
        .held => |*h| {
            if (m.index(id, &h.fingerprint)) |at| switch (joinsLine(t.before, h)) {
                .none => {},
                .joins => {
                    const l = &m.lines.items[at];
                    m.times.items[at].last_ns = now;
                    const more = h.copies > l.copies;
                    if (more) l.copies = h.copies;
                    switch (l.status) {
                        .not_answered => {
                            l.status = .held;
                            if (m.times.items[at].shown) m.tell(.{ .ask_line = l.* });
                            return;
                        },
                        .held, .answered => {},
                    }
                    // More copies are told on the revision the ask has.
                    if (more and m.times.items[at].shown) m.tell(.{ .ask_line = l.* });
                    return;
                },
                .stale => m.close(at),
            };
            if (m.linesOf(id) >= limits.ask_lines_per_computer) {
                const makes_room = m.oldestNotAnswered(id) orelse at: {
                    const line = yesMakingRoom(t.before, id) orelse return;
                    break :at m.index(id, &line.fingerprint) orelse return;
                };
                m.close(makes_room);
            }
            if (m.lines.isFull()) return;
            m.lines.appendAssumeCapacity(.{
                .computer = id,
                .fingerprint = h.fingerprint,
                .line = m.next_line,
                .host = h.host,
                .port = h.port,
                .method = h.method,
                .path = h.path,
                .body_sha256 = h.body_sha256,
                .rule_version = h.rule_version,
                .status = .held,
                .answer = null,
                .copies = @max(h.copies, 1),
                .revision = 0,
                .rule = h.rule,
                .tool = h.tool,
                .service = h.service,
            });
            m.times.appendAssumeCapacity(.{ .computer = id, .line = m.next_line, .first_ns = now, .last_ns = now, .shown = t.before.ask_gather_ns == 0 });
            m.next_line += 1;
            m.told_line(m.lines.len - 1);
        },
        .answered => |a| if (m.index(id, &a.fingerprint)) |at| {
            m.lines.items[at].status = .answered;
            m.lines.items[at].answer = a.action;
            m.times.items[at].answer_version = a.version;
            m.told_line(at);
        },
        .taken => |r| if (m.index(id, &r.fingerprint)) |at| {
            if (m.lines.items[at].line == r.line) switch (m.lines.items[at].status) {
                .answered => m.times.items[at].taken = true,
                .held, .not_answered => {},
            };
        },
        .refused => |r| if (m.index(id, &r.fingerprint)) |at| {
            const l = &m.lines.items[at];
            const time = &m.times.items[at];
            if (l.line == r.line) switch (l.status) {
                .answered => if (time.taken) {} else if (time.set_aside) m.close(at) else {
                    l.status = .not_answered;
                    l.answer = null;
                    m.told_line(at);
                },
                .held, .not_answered => {},
            };
        },
        .withdrawn => |r| if (m.index(id, &r.fingerprint)) |at| if (m.lines.items[at].line == r.line) {
            m.times.items[at].set_aside = true;
            if (r.deny) |version| {
                m.lines.items[at].answer = .deny;
                m.times.items[at].answer_version = version;
                m.told_line(at);
            }
        },
        .closed, .dismissed => |r| if (m.index(id, &r.fingerprint)) |at| if (m.lines.items[at].line == r.line) m.close(at),
        .ended => |e| if (m.index(id, &e.fingerprint)) |at| switch (e.how) {
            .limit, .closed, .stopped => switch (m.lines.items[at].status) {
                .held => {
                    m.lines.items[at].status = .not_answered;
                    if (m.times.items[at].shown) m.tell(.{ .ask_line = m.lines.items[at] });
                },
                .not_answered, .answered => {},
            },
            // What a rule decides is asked about no more.
            .rule => switch (m.lines.items[at].status) {
                .held => m.close(at),
                .not_answered, .answered => {},
            },
            .you, .other_copy => {},
        },
    }
}

fn askLinesSimpleAre(t: *const Transition, gone: ?ids.ComputerId) bool {
    const comp = gone orelse return same.eql(@FieldType(State, "ask_lines"), &t.before.ask_lines, &t.after.ask_lines);
    const after = t.after.ask_lines.constSlice();
    var j: usize = 0;
    for (t.before.ask_lines.constSlice()) |*row| {
        if (row.computer == comp) continue;
        if (j == after.len or !same.eql(api.AskLineRow, row, &after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

fn askTimesSimpleAre(t: *const Transition, gone: ?ids.ComputerId) bool {
    const comp = gone orelse return same.eql(@FieldType(State, "ask_times"), &t.before.ask_times, &t.after.ask_times);
    const after = t.after.ask_times.constSlice();
    var j: usize = 0;
    for (t.before.ask_lines.constSlice(), t.before.ask_times.constSlice()) |*line, *row| {
        if (line.computer == comp) continue;
        if (j == after.len or !same.eql(core.AskTime, row, &after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

/// What is wrong with the transition against `c`, or null when the state after is the state
/// before with exactly what `c` names, and the events say exactly that. A field added to the
/// state does not compile until it is read here.
fn changedAs(t: *const Transition, c: *const Change) ?[]const u8 {
    const has_ask_effect = (if (c.run_ended) |e| e.ports else false) or c.ask != .none;
    if (!has_ask_effect) return changedAsWith(t, c, null);
    return changedAsWithAsk(t, c);
}

noinline fn changedAsWithAsk(t: *const Transition, c: *const Change) ?[]const u8 {
    const S = struct {
        threadlocal var buf: AskModel = undefined;
    };
    initAskModel(&S.buf, t, c);
    return changedAsWith(t, c, &S.buf);
}

fn changedAsWith(t: *const Transition, c: *const Change, ask: ?*const AskModel) ?[]const u8 {
    inline for (comptime std.enums.values(std.meta.FieldEnum(Before))) |field| {
        const ok = switch (field) {
            // The laws of sessions and of inputs say what a call does to these.
            .sessions, .last_input => true,
            .history => t.after.history == t.before.history,
            .awake_ns => t.after.awake_ns == t.before.awake_ns,
            .next => nextIs(t, c),
            .computers => computersAre(t, c, ask),
            .secrets => secretsAre(t, c),
            .attachments => attachmentsAre(t, c),
            .links => linksAre(t, c),
            .ports => portsAre(t, c),
            .operations => operationsAre(t, c),
            .failed_checkpoints => rememberedAs(t.before.failed_checkpoints.constSlice(), t.after.failed_checkpoints.constSlice(), c.checkpoint_failed),
            .computer_marks => marksAre(t, c),
            .holders => holdersAre(t, c),
            .secret_digests => digestsAre(t, c),
            .rules => rulesAre(t, c),
            .ask_lines => if (ask) |m| same.eql(@FieldType(State, "ask_lines"), &m.lines, &t.after.ask_lines) else askLinesSimpleAre(t, c.removed),
            .ask_times => if (ask) |m| same.eql(@FieldType(State, "ask_times"), &m.times, &t.after.ask_times) else askTimesSimpleAre(t, c.removed),
            .ask_gather_ns => t.after.ask_gather_ns == t.before.ask_gather_ns,
            .next_ask_line => t.after.next_ask_line == (if (ask) |m| m.next_line else t.before.next_ask_line),
            .extensions => extensionsAre(t, c),
            .extension_staging => stagingAre(t, c),
            .listeners => listenersAre(t, c),
            .port_grants => grantsAre(t, c),
            .realise_due => realisedAs(t, c),
            .host_port_from => t.after.host_port_from == hostPortFromAfter(t),
            .last_event => tells(t, c, ask),
        };
        if (!ok) return comptime notAs(field);
    }
    return null;
}

/// What `changedAs` says of a field of the state that is not what the input leaves of it.
pub fn notAs(comptime field: std.meta.FieldEnum(Before)) []const u8 {
    return switch (field) {
        .sessions, .last_input => "",
        .history, .awake_ns => "an accepted call or the end of an operation changed the clock or the history",
        .next => "the next ids are not those before the input, with one more for each row it made",
        .computers => "the computers are not those before the input with what it does to them",
        .secrets => "the secrets are not those before the input with what it does to them",
        .attachments => "the attachments are not those before the input with what it does to them",
        .links => "the pending links are not those before the input with what it does to them",
        .ports => "the ports are not those before the input with what it does to them",
        .operations => "the operations under way are not those before the input with the one it starts or ends",
        .failed_checkpoints => "the checkpoints remembered as failed are not those before the input with the one that just failed",
        .secret_digests => "the digests of the secrets' values are not those before the input with what it does to them",
        .computer_marks => "the marks of the computers are not those before the input with what it does to them",
        .holders => "the holders of the secrets are not those before the input with what it does to them",
        .rules => "the rules are not those before the input with the one it adds or removes",
        .ask_lines => "the lines of the asks are not those before the input with what it does to them",
        .ask_times => "the times of the lines of the asks are not those before the input with what it does to them",
        .ask_gather_ns => "an input changed how long lines of asks are gathered",
        .next_ask_line => "the next ask line is not the one before the input, with one more for each line it opened",
        .extensions => "the extensions installed are not those before the input with what it does to them",
        .extension_staging => "the parts staged for an extension are not those before the input with what it does to them",
        .listeners => "the listeners are not those before the input with what it does to them",
        .port_grants => "the pre-grants are not those before the input with the one it adds or removes",
        .realise_due => "the ports pre-grants opened at the end of the input are not every listener they cover with room, first free port first",
        .host_port_from => "the search for a free port of your Mac does not start just past the last one refused as busy",
        .last_event => "the events of the input do not say exactly what it did",
    };
}

fn nextIs(t: *const Transition, c: *const Change) bool {
    var want = t.before.next;
    if (c.added != null) want.computer += 1;
    if (c.secret_added != null) want.secret += 1;
    if (c.port_added != null) want.port += 1;
    if (c.checkpoint_handed_out) want.checkpoint += 1;
    if (c.started != null) {
        want.operation += 1;
        want.effect += 1;
    }
    if (c.also_started != null) {
        want.operation += 1;
        want.effect += 1;
    }
    if (c.went_on != null) want.effect += 1;
    if (c.relistens) |computer| {
        const resent = resentOnListeningCount(t.before, computer);
        want.operation += resent;
        want.effect += resent;
    }
    want.operation += c.closings.len;
    want.effect += c.closings.len;
    const k = realisedCount(t, c);
    want.port += k;
    want.operation += k;
    want.effect += k;
    return same.eql(@TypeOf(want), &want, &t.after.next);
}

/// Whether a run that ends gone takes `computer`'s listeners with it.
fn runGone(c: *const Change, computer: ids.ComputerId) bool {
    const ended = c.run_ended orelse return false;
    return ended.ports and ended.gone and ended.computer == computer;
}

/// The listeners the input tells, whole: the set it gives a computer, or the rows of a computer
/// whose run is gone, cleared.
fn listenersTold(t: *const Transition, c: *const Change) ?api.ListenerSet {
    if (c.listeners) |set| return set;
    const ended = c.run_ended orelse return null;
    if (!ended.ports or !ended.gone) return null;
    for (t.before.listeners.constSlice()) |*l| {
        if (l.computer == ended.computer) return .{ .computer = ended.computer, .rows = .{} };
    }
    return null;
}

fn listenersAre(t: *const Transition, c: *const Change) bool {
    const run_ended_gone = if (c.run_ended) |e| (e.ports and e.gone) else false;
    if (c.removed == null and !run_ended_gone and c.listeners == null) {
        return same.eql(@TypeOf(t.before.listeners), &t.before.listeners, &t.after.listeners);
    }
    const after = t.after.listeners.constSlice();
    var j: usize = 0;
    for (t.before.listeners.constSlice()) |*l| {
        const gone = (c.removed != null and c.removed.? == l.computer) or runGone(c, l.computer) or (c.listeners != null and c.listeners.?.computer == l.computer);
        if (gone) continue;
        if (j == after.len or !same.eql(api.ListenerRow, l, &after[j])) return false;
        j += 1;
    }
    if (c.listeners) |*set| for (set.rows.constSlice()) |r| {
        const want: api.ListenerRow = .{ .computer = set.computer, .port = r.port, .loopback_only = r.loopback_only, .passed = r.passed };
        if (j == after.len or !same.eql(api.ListenerRow, &want, &after[j])) return false;
        j += 1;
    };
    return j == after.len;
}

fn grantsAre(t: *const Transition, c: *const Change) bool {
    if (c.removed == null and c.grant_removed == null and c.grant_added == null) {
        return same.eql(@TypeOf(t.before.port_grants), &t.before.port_grants, &t.after.port_grants);
    }
    const after = t.after.port_grants.constSlice();
    var j: usize = 0;
    for (t.before.port_grants.constSlice()) |*g| {
        const gone = (c.removed != null and c.removed.? == g.computer) or (c.grant_removed != null and std.meta.eql(c.grant_removed.?, g.*));
        if (gone) continue;
        if (j == after.len or !std.meta.eql(g.*, after[j])) return false;
        j += 1;
    }
    if (c.grant_added) |g| {
        if (j == after.len or !std.meta.eql(g, after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

/// `computer`'s listeners as they are before the input, whole, with `port` passed over; null
/// when it has no listener there, or one passed over already.
fn passedOver(before: *const Before, computer: ids.ComputerId, port: u16) ?api.ListenerSet {
    var set: api.ListenerSet = .{ .computer = computer, .rows = .{} };
    var changed = false;
    for (before.listeners.constSlice()) |*l| {
        if (l.computer != computer) continue;
        var row: api.ListenerState = .{ .port = l.port, .loopback_only = l.loopback_only, .passed = l.passed };
        if (l.port == port and !l.passed) {
            row.passed = true;
            changed = true;
        }
        set.rows.append(row) catch return null;
    }
    return if (changed) set else null;
}

/// `computer`'s listeners whole, when it has any.
fn listenersCleared(before: *const Before, computer: ids.ComputerId) ?api.ListenerSet {
    for (before.listeners.constSlice()) |*l| {
        if (l.computer == computer) return .{ .computer = computer, .rows = .{} };
    }
    return null;
}

/// The open ports of `computer`, in the table's order.
fn openPortsBefore(before: *const Before, computer: ids.ComputerId) api.List(ids.PortId, limits.ports_per_computer) {
    var out: api.List(ids.PortId, limits.ports_per_computer) = .{};
    for (before.ports.constSlice()) |*p| {
        if (p.computer == computer and p.state == .open) out.append(p.id) catch return out;
    }
    return out;
}

/// The open ports a revoke of `g` closes: those it opened that no other pre-grant covers.
fn revokedPorts(before: *const Before, g: api.PortRange) api.List(ids.PortId, limits.ports_per_computer) {
    var out: api.List(ids.PortId, limits.ports_per_computer) = .{};
    for (before.ports.constSlice()) |*p| {
        if (p.computer != g.computer or p.state != .open or p.granted_by != .pre_grant) continue;
        if (p.guest_port < g.first or p.guest_port > g.last) continue;
        var other = false;
        for (before.port_grants.constSlice()) |o| {
            if (std.meta.eql(o, g) or o.computer != g.computer) continue;
            if (o.first <= p.guest_port and p.guest_port <= o.last) other = true;
        }
        if (!other) out.append(p.id) catch return out;
    }
    return out;
}

fn marksAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.computer_marks.constSlice();
    var j: usize = 0;
    for (t.before.computer_marks.constSlice()) |*was| {
        if (c.removed) |gone| {
            if (gone == was.id) continue;
        }
        var want = was.*;
        if (c.mark) |m| {
            if (m.id == was.id) want = m;
        }
        if (j == after.len or !same.eql(core.ComputerMark, &want, &after[j])) return false;
        j += 1;
    }
    if (c.added != null) {
        if (j == after.len) return false;
        const new: core.ComputerMark = .init(ids.make(ids.ComputerId, t.before.next.computer));
        if (!same.eql(core.ComputerMark, &new, &after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

fn holdersAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.holders.constSlice();
    var j: usize = 0;
    var present = false;
    for (t.before.holders.constSlice()) |*was| {
        if (c.removed) |gone| if (gone == was.computer) continue;
        if (c.holders_gone) |gone| if (gone == was.computer) continue;
        if (c.secret_deleted) |gone| if (gone == was.secret) continue;
        if (c.holder_removed) |gone| if (gone.secret == was.secret and gone.computer == was.computer) continue;
        if (c.holder_added) |new| if (new.secret == was.secret and new.computer == was.computer) {
            present = true;
        };
        if (j == after.len or !same.eql(core.Holder, was, &after[j])) return false;
        j += 1;
    }
    if (c.holder_added) |new| if (!present) {
        if (j == after.len or !same.eql(core.Holder, &new, &after[j])) return false;
        j += 1;
    };
    if (c.holders_restored) |computer| {
        var buf: [limits.holders]core.Holder = undefined;
        for (restoredHolders(t.before, computer, &buf)) |*new| {
            if (j == after.len or !same.eql(core.Holder, new, &after[j])) return false;
            j += 1;
        }
    }
    return j == after.len;
}

fn digestsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.secret_digests.constSlice();
    var j: usize = 0;
    for (t.before.secret_digests.constSlice()) |*was| {
        if (c.secret_deleted) |gone| {
            if (gone == was.id) continue;
        }
        if (j == after.len or !same.eql(@TypeOf(was.*), was, &after[j])) return false;
        j += 1;
    }
    if (c.secret_added) |new| {
        if (j == after.len) return false;
        const now = &after[j];
        if (ids.raw(now.id) != t.before.next.secret or !std.mem.eql(u8, &now.value_digest, &new.value_digest)) return false;
        j += 1;
    }
    return j == after.len;
}

fn computersAre(t: *const Transition, c: *const Change, ask: ?*const AskModel) bool {
    const after = t.after.computers.constSlice();
    var j: usize = 0;
    // How many of the computers the change names the state before held.
    var named: usize = 0;
    for (t.before.computers.constSlice()) |*was| {
        if (c.removed) |gone| {
            if (gone == was.id) {
                named += 1;
                continue;
            }
        }
        if (j == after.len) return false;
        const now = &after[j];
        j += 1;
        if (c.computer) |changed| {
            if (changed == was.id) {
                named += 1;
                if (!computerIs(t, c, ask, was, now)) return false;
                continue;
            }
        }
        if (!same.eql(api.ComputerRow, was, now)) return false;
    }
    if (c.added) |*new| {
        if (j == after.len or !newComputerIs(t, new, &after[j])) return false;
        j += 1;
    }
    return j == after.len and named == @as(usize, @intFromBool(c.removed != null)) + @intFromBool(c.computer != null);
}

/// Whether `now` is `was` with what `c` changes of it. A field added to a computer's row does
/// not compile until it is read here.
fn computerIs(t: *const Transition, c: *const Change, ask: ?*const AskModel, was: *const api.ComputerRow, now: *const api.ComputerRow) bool {
    inline for (comptime std.enums.values(std.meta.FieldEnum(api.ComputerRow))) |field| {
        const ok = switch (field) {
            // What makes a computer itself.
            .id => now.id == was.id,
            .name => now.name.eql(&was.name),
            .parent_computer => same.eql(?ids.ComputerId, &now.parent_computer, &was.parent_computer),
            .parent_checkpoint => same.eql(?ids.CheckpointId, &now.parent_checkpoint, &was.parent_checkpoint),
            .state => now.state == (c.state orelse was.state),
            .network_mode => now.network_mode == (c.network_mode orelse was.network_mode),
            .last_checkpoint => blk: {
                const want: ?ids.CheckpointId = c.checkpoint orelse was.last_checkpoint;
                break :blk same.eql(?ids.CheckpointId, &now.last_checkpoint, &want);
            },
            .op => blk: {
                const want: ?ids.OperationId = switch (c.hold) {
                    .as_it_was => was.op,
                    .taken => ids.make(ids.OperationId, t.before.next.operation),
                    .released => null,
                };
                break :blk same.eql(?ids.OperationId, &now.op, &want);
            },
            .hosts => if (takenStaged(t.before, c)) |staged| takesStaged(&was.hosts, &now.hosts, staged, .host) else listChangedAs(&was.hosts, &now.hosts, c.host_allowed, c.host_revoked),
            .read_hosts => if (takenStaged(t.before, c)) |staged| takesStaged(&was.read_hosts, &now.read_hosts, staged, .read_host) else listChangedAs(&was.read_hosts, &now.read_hosts, c.host_read, c.host_unread),
            .helper_gen => now.helper_gen == (c.helper_gen orelse was.helper_gen),
            .policy_epoch => now.policy_epoch == (c.policy_epoch orelse was.policy_epoch),
            .acked_epoch => now.acked_epoch == (c.acked_epoch orelse was.acked_epoch),
            .ask_unlisted => now.ask_unlisted == if (c.rule_edit) |e| switch (e) {
                .ask_unlisted => |on| on,
                .add, .remove => was.ask_unlisted,
            } else was.ask_unlisted,
            .ask_revision => now.ask_revision == (if (ask) |m| m.revisionOf(was) else was.ask_revision),
            .services => servicesChangedAs(&was.services, &now.services, c.service_granted, c.service_revoked),
            .pause_cause => same.eql(?api.PauseCause, &now.pause_cause, &causeAfter(c, was)),
        };
        if (!ok) return false;
    }
    return true;
}

/// Why computer `was` is paused after what `c` changes of it: a pause nobody asked for keeps its
/// cause through what may fail and put it back, and no other state has one.
fn causeAfter(c: *const Change, was: *const api.ComputerRow) ?api.PauseCause {
    switch (c.cause) {
        .now => |cause| return cause,
        .by_state => {},
    }
    return switch (c.state orelse return was.pause_cause) {
        .paused, .resuming, .stopping, .restoring => was.pause_cause,
        .setting_up, .stopped, .starting, .running, .pausing, .dropping, .not_observed => null,
    };
}

/// The parts an install or an enable taken in by the input adds.
fn takenStaged(before: *const Before, c: *const Change) ?*const core.ExtensionStaging {
    const change = c.taken_in orelse return null;
    return stagedBefore(before, &change);
}

/// Whether the host list `now` is `was` with each staged host of `tag` it lacks put at its end,
/// in the order staged.
fn takesStaged(was: anytype, now: anytype, staged: *const core.ExtensionStaging, comptime tag: std.meta.Tag(input.ExtensionItem)) bool {
    const after = now.constSlice();
    if (after.len < was.len) return false;
    for (was.constSlice(), after[0..was.len]) |*a, *b| {
        if (!a.eql(b)) return false;
    }
    var j: usize = was.len;
    for (staged.items.constSlice()) |*item| {
        if (std.meta.activeTag(item.*) != tag) continue;
        const host = &@field(item.*, @tagName(tag));
        const present = for (after[0..j]) |*h| {
            if (h.eql(host)) break true;
        } else false;
        if (!present) {
            if (j == after.len) return false;
            if (!host.eql(&after[j])) return false;
            j += 1;
        }
    }
    return j == after.len;
}

/// Whether the host list `now` is `was` with `removed` taken out and `added` put at its end.
fn listChangedAs(was: anytype, now: anytype, added: ?*const api.Host, removed: ?*const api.Host) bool {
    const after = now.constSlice();
    var j: usize = 0;
    var revoked = false;
    for (was.constSlice()) |*host| {
        if (removed) |gone| {
            if (!revoked and gone.eql(host)) {
                revoked = true;
                continue;
            }
        }
        if (j == after.len or !host.eql(&after[j])) return false;
        j += 1;
    }
    if (removed != null and !revoked) return false;
    if (added) |new| {
        if (j == after.len or !new.eql(&after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

/// Whether the services `now` are `was` with the grant of `removed` taken out and `added` put at
/// their end.
fn servicesChangedAs(was: anytype, now: anytype, added: ?api.ServiceGrant, removed: ?u16) bool {
    const after = now.constSlice();
    var j: usize = 0;
    var revoked = false;
    for (was.constSlice()) |*g| {
        if (removed) |port| {
            if (!revoked and g.port == port) {
                revoked = true;
                continue;
            }
        }
        if (j == after.len or !g.eql(&after[j])) return false;
        j += 1;
    }
    if (removed != null and !revoked) return false;
    if (added) |*new| {
        if (j == after.len or !new.eql(&after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

/// Whether `now` is the row of the computer `new` describes, as a call adds it.
fn newComputerIs(t: *const Transition, new: *const NewComputer, now: *const api.ComputerRow) bool {
    inline for (comptime std.enums.values(std.meta.FieldEnum(api.ComputerRow))) |field| {
        const ok = switch (field) {
            .id => ids.raw(now.id) == t.before.next.computer,
            .name => now.name.eql(&new.name),
            .state => now.state == .setting_up,
            .network_mode => now.network_mode == new.network_mode,
            .last_checkpoint => now.last_checkpoint == null,
            .parent_computer => same.eql(?ids.ComputerId, &now.parent_computer, &new.parent_computer),
            .parent_checkpoint => same.eql(?ids.CheckpointId, &now.parent_checkpoint, &new.parent_checkpoint),
            // The operation that makes it holds it.
            .op => if (now.op) |holder| ids.raw(holder) == t.before.next.operation else false,
            .hosts => now.hosts.len == 0,
            .read_hosts => now.read_hosts.len == 0,
            // A new computer has launched no helper and asked for no policy yet.
            .helper_gen => now.helper_gen == 0,
            .policy_epoch => now.policy_epoch == 0,
            .acked_epoch => now.acked_epoch == 0,
            // Nor asks on unlisted hosts, nor held a request: a fork takes neither of its source.
            .ask_unlisted => !now.ask_unlisted,
            .ask_revision => now.ask_revision == 0,
            // Nor any service: a fork is granted none of its source's (`ForkNeverInheritsGrant`).
            .services => now.services.len == 0,
            .pause_cause => now.pause_cause == null,
        };
        if (!ok) return false;
    }
    return true;
}

fn secretsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.secrets.constSlice();
    var j: usize = 0;
    var deleted = false;
    for (t.before.secrets.constSlice()) |*was| {
        if (c.secret_deleted) |gone| {
            if (gone == was.id) {
                deleted = true;
                continue;
            }
        }
        if (j == after.len or !same.eql(api.SecretRow, was, &after[j])) return false;
        j += 1;
    }
    if (c.secret_deleted != null and !deleted) return false;
    if (c.secret_added) |new| {
        if (j == after.len) return false;
        const now = &after[j];
        if (ids.raw(now.id) != t.before.next.secret or !now.name.eql(&new.name) or !same.eql(api.SecretHosts, &now.hosts, &new.allowed_hosts)) return false;
        j += 1;
    }
    return j == after.len;
}

fn attachmentsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.attachments.constSlice();
    var j: usize = 0;
    var detached = false;
    for (t.before.attachments.constSlice()) |*was| {
        // What a removed computer and a deleted secret take with them.
        if (c.removed) |gone| {
            if (gone == was.computer) continue;
        }
        if (c.secret_deleted) |gone| {
            if (gone == was.secret) continue;
        }
        if (c.unattached) |gone| {
            if (gone == was.secret) continue;
        }
        if (c.detached) |gone| {
            if (gone.secret == was.secret and gone.computer == was.computer) {
                detached = true;
                continue;
            }
        }
        if (j == after.len or !same.eql(api.AttachmentRow, was, &after[j])) return false;
        j += 1;
    }
    if (c.detached != null and !detached) return false;
    if (c.attached) |new| {
        if (j == after.len) return false;
        const now = &after[j];
        if (now.secret != new.secret or now.computer != new.computer or !now.env_var.eql(&new.env_var)) return false;
        j += 1;
    }
    return j == after.len;
}

fn linksAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.links.constSlice();
    var j: usize = 0;
    var resolved = false;
    for (t.before.links.constSlice()) |*was| {
        if (c.removed) |gone| {
            if (gone == was.computer) continue;
        }
        if (c.link) |gone| {
            if (gone.link == was.id) {
                resolved = true;
                continue;
            }
        }
        if (linkEnds(c, was)) continue;
        if (j == after.len or !same.eql(api.LinkRow, was, &after[j])) return false;
        j += 1;
    }
    if (c.link != null and !resolved) return false;
    return j == after.len;
}

fn portsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.ports.constSlice();
    var j: usize = 0;
    // How many of the ports the change names the state before held.
    var named: usize = 0;
    for (t.before.ports.constSlice()) |*was| {
        if (c.removed) |gone| {
            if (gone == was.computer) continue;
        }
        if (c.port_closed) |gone| {
            if (gone.port == was.id) {
                named += 1;
                continue;
            }
        }
        if (portEnds(c, was)) continue;
        if (retiredPort(t, c, was.id)) continue;
        if (j == after.len) return false;
        var want = was.*;
        if (c.port_state) |changed| {
            if (changed.port == was.id) {
                named += 1;
                want.state = changed.state;
            }
        }
        for (c.closings.constSlice()) |closing| {
            if (closing == was.id) want.state = .closing;
        }
        if (!same.eql(api.PortRow, &want, &after[j])) return false;
        j += 1;
    }
    if (c.port_added) |*new| {
        if (j == after.len or !same.eql(api.PortRow, new, &after[j])) return false;
        j += 1;
    }
    // The ports pre-grants opened at the end of the input follow (`realisedAs`).
    return j + realisedCount(t, c) == after.len and named == @as(usize, @intFromBool(c.port_closed != null)) + @intFromBool(c.port_state != null);
}

fn operationWasExpected(t: *const Transition, c: *const Change, was: *const Operation) ?Operation {
    const needs_copy = c.relistens != null or c.carries or
        (std.meta.activeTag(was.work) == .delete_secret and (c.removed != null or c.holders_gone != null or c.holders_restored != null));
    if (!needs_copy) return null;
    var want = if (c.went_on != null and c.went_on.?.id == was.id) c.went_on.? else was.*;
    if (c.relistens) |computer| switch (want.work) {
        .answer_ask => |*w| if (w.computer == computer) {
            w.retry.tries = 0;
            if (w.retry.wait_until != null) w.retry.wait_until = t.before.awake_ns;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
    if (c.carries) if (c.computer) |computer| if (carriedRule(t.before, computer, was) != null) switch (want.work) {
        .change_rules => |*w| w.narrowing = true,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .answer_ask => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    // A deletion leaves out a computer that stopped or was dropped.
    switch (want.work) {
        .delete_secret => |*w| for ([_]?ids.ComputerId{ c.removed, c.holders_gone }) |maybe| {
            const gone = maybe orelse continue;
            var k: usize = 0;
            while (k < w.holders.len) {
                if (w.holders.items[k] == gone) w.holders.orderedRemove(k) else k += 1;
            }
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    }
    // A deletion under way wipes a secret handed to a computer that starts.
    if (c.holders_restored) |computer| switch (want.work) {
        .delete_secret => |*w| {
            var buf: [limits.holders]core.Holder = undefined;
            for (restoredHolders(t.before, computer, &buf)) |*new| {
                if (new.secret == w.secret) w.holders.append(computer) catch {
                    var broken = want;
                    broken.id = ids.make(ids.OperationId, 0);
                    return broken;
                };
            }
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    return want;
}

fn operationsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.operations.constSlice();
    var j: usize = 0;
    var ended = false;
    for (t.before.operations.constSlice()) |*was| {
        if (c.ended) |gone| {
            if (gone.op == was.id) {
                ended = true;
                continue;
            }
        }
        if (retired(t, c, was)) continue;
        if (operationWasExpected(t, c, was)) |want| {
            if (ids.raw(want.id) == 0 and ids.raw(was.id) != 0) return false;
            if (j == after.len or !same.eql(Operation, &want, &after[j])) return false;
        } else {
            const want: *const Operation = if (c.went_on) |*next| (if (next.id == was.id) next else was) else was;
            if (j == after.len or !same.eql(Operation, want, &after[j])) return false;
        }
        j += 1;
    }
    if (c.ended != null and !ended) return false;
    if (c.started) |work| {
        const want: Operation = .{
            .id = ids.make(ids.OperationId, t.before.next.operation),
            .effect = ids.make(ids.EffectId, t.before.next.effect),
            .work = work,
        };
        if (j == after.len or !same.eql(Operation, &want, &after[j])) return false;
        j += 1;
    }
    if (c.also_started) |work| {
        const want: Operation = .{
            .id = ids.make(ids.OperationId, t.before.next.operation + 1),
            .effect = ids.make(ids.EffectId, t.before.next.effect + 1),
            .work = work,
        };
        if (j == after.len or !same.eql(Operation, &want, &after[j])) return false;
        j += 1;
    }
    if (c.relistens) |computer| {
        var n: usize = 0;
        for (t.before.ask_lines.constSlice(), t.before.ask_times.constSlice()) |*line, *time| {
            if (line.computer != computer) continue;
            switch (line.status) {
                .answered => {},
                .held, .not_answered => continue,
            }
            const action = line.answer orelse continue;
            if (n == limits.effects_per_input_max or t.before.operations.len + n >= limits.operations) break;
            if (answerUnderWayBefore(t.before, computer, line.line)) continue;
            const want: Operation = .{
                .id = ids.make(ids.OperationId, t.before.next.operation + n),
                .effect = ids.make(ids.EffectId, t.before.next.effect + n),
                .work = .{ .answer_ask = .{
                    .computer = computer,
                    .fingerprint = line.fingerprint,
                    .line = line.line,
                    .action = action,
                    .version = time.answer_version,
                } },
            };
            if (j == after.len or !same.eql(Operation, &want, &after[j])) return false;
            j += 1;
            n += 1;
        }
    }
    if (c.closings.len > 0) {
        const first = startedBefore(t, c);
        for (c.closings.constSlice(), 0..) |port, i| {
            const row = rowOf(&t.before.ports, port).?;
            const owner = rowOf(&t.before.computers, row.computer).?;
            const want: Operation = .{
                .id = ids.make(ids.OperationId, t.before.next.operation + first + i),
                .effect = ids.make(ids.EffectId, t.before.next.effect + first + i),
                .work = .{ .close_port = .{ .port = port, .computer = row.computer, .port_finished = false, .helper_gen = owner.helper_gen, .must = true } },
            };
            if (j == after.len or !same.eql(Operation, &want, &after[j])) return false;
            j += 1;
        }
    }
    return j + realisedCount(t, c) == after.len;
}

/// The operations an input starts before its closes: the one it starts, the one after it, and
/// the answers it sends again.
fn startedBefore(t: *const Transition, c: *const Change) usize {
    var n: usize = @as(usize, @intFromBool(c.started != null)) + @intFromBool(c.also_started != null);
    if (c.relistens) |computer| n += resentOnListeningCount(t.before, computer);
    return n;
}

/// How many ports pre-grants opened at the end of the input: the rows at the end of the table
/// made after every other the input made, each opened by a pre-grant.
fn realisedCount(t: *const Transition, c: *const Change) usize {
    const after = t.after.ports.constSlice();
    const base = t.before.next.port + @intFromBool(c.port_added != null);
    var k: usize = 0;
    while (k < after.len) : (k += 1) {
        const row = &after[after.len - 1 - k];
        if (ids.raw(row.id) < base or row.granted_by != .pre_grant) break;
    }
    return k;
}

/// `Realise`: the ports the input opened last are, in order, every pre-granted listener of a
/// computer that listens, not passed over, that no link waits at and with no port, while the tables have room, each at
/// the first free port of your Mac, with the open that binds it; as many as the input's events
/// and effects still hold, and the rest due at once.
fn realisedAs(t: *const Transition, c: *const Change) bool {
    const k = realisedCount(t, c);
    const ports = t.after.ports.constSlice();
    const ops = t.after.operations.constSlice();
    if (ops.len < k) return false;
    const mid_ports = ports.len - k;
    const mid_ops = ops.len - k;
    const range = t.out.events;
    const events_all: usize = if (range) |r| @intCast(r.last - r.first + 1) else 0;
    if (events_all < limits.realised_events * k or t.out.effects.len < k) return false;
    var events_used = events_all - limits.realised_events * k;
    var effects_used = t.out.effects.len - k;
    var made: usize = 0;
    var left = false;
    for (t.after.listeners.constSlice()) |*l| {
        if (l.passed or !coveredIn(t.after.port_grants.constSlice(), l.computer, l.port)) continue;
        const owner = rowOf(&t.after.computers, l.computer) orelse return false;
        if (!moves.listens(owner.state)) continue;
        const for_a_link = for (t.after.links.constSlice()) |*link| {
            if (link.computer == l.computer and link.callback_port == l.port) break true;
        } else false;
        if (for_a_link) continue;
        var mine: usize = 0;
        var busy = false;
        for (ports[0 .. mid_ports + made]) |*p| {
            if (p.computer != l.computer) continue;
            mine += 1;
            if (p.guest_port == l.port) busy = true;
        }
        if (busy) continue;
        if (mid_ports + made == limits.ports or mid_ops + made == limits.operations or mine >= limits.ports_per_computer) continue;
        if (effects_used == limits.effects_per_input_max or events_used + limits.realised_events > limits.events_per_input_max) {
            left = true;
            break;
        }
        if (made == k) return false;
        const row = &ports[mid_ports + made];
        const want: core.effects.OpenPort = .{ .port = ids.make(ids.PortId, t.after.next.port - k + made), .computer = l.computer, .guest_port = l.port, .host_port = freeHostPort(ports[0 .. mid_ports + made], t.after.computers.constSlice(), t.after.operations.constSlice(), hostPortFromAfter(t)), .kind = .forward, .helper_gen = owner.helper_gen };
        var want_row = openingPort(want, 0);
        want_row.granted_by = .pre_grant;
        if (!same.eql(api.PortRow, &want_row, row)) return false;
        const want_op: Operation = .{
            .id = ids.make(ids.OperationId, t.after.next.operation - k + made),
            .effect = ids.make(ids.EffectId, t.after.next.effect - k + made),
            .work = .{ .open_port = .{ .port = want, .port_finished = false, .helper_gen = owner.helper_gen } },
        };
        if (!same.eql(Operation, &want_op, &ops[mid_ops + made])) return false;
        made += 1;
        events_used += limits.realised_events;
        effects_used += 1;
    }
    return made == k and t.after.realise_due == left;
}

/// The events an input has to put out, held against those it put out, one by one.
const Told = struct {
    events: Events,
    as_told: bool = true,

    fn next(told: *Told, event: api.Event) void {
        const record = told.events.next() orelse {
            told.as_told = false;
            return;
        };
        if (!same.eql(api.Event, &record.event, &event)) told.as_told = false;
    }
};

fn workKind(work: *const core.Work) api.OperationKind {
    return switch (work.*) {
        .setup => .setup,
        .fork => .fork,
        .control => |w| switch (w.control) {
            .start => .start,
            .stop => .stop,
            .pause => .pause,
            .@"resume" => .@"resume",
            .drop => .drop,
        },
        .restore => .restore_checkpoint,
        .set_mode => .set_mode,
        .allow_host => .allow_host,
        .revoke_host => .revoke_host,
        .read_host => .read_host,
        .unread_host => .unread_host,
        .change_rules => .change_rules,
        .answer_ask => .answer_ask,
        .grant_service => .grant_service,
        .revoke_service => .revoke_service,
        .apply_extension => |*w| switch (w.change.action) {
            .install => .install_extension,
            .disable => .disable_extension,
            .enable => .enable_extension,
        },
        .attach_secret => .attach_secret,
        .detach_secret => .detach_secret,
        .delete_secret => .delete_secret,
        .create_checkpoint => .create_checkpoint,
        .open_link => .open_link,
        .bind_callback, .open_port => .open_port,
        .close_port => .close_port,
        .import_files => .import_files,
    };
}

fn workComputer(work: *const core.Work) ?ids.ComputerId {
    return switch (work.*) {
        .setup => |*w| w.computer,
        .fork => |*w| w.fork,
        .control => |w| w.computer,
        .restore => |w| w.computer,
        .set_mode => |w| w.change.computer,
        .allow_host, .revoke_host, .read_host, .unread_host => |*w| w.change.computer,
        .grant_service => |*w| w.change.computer,
        .revoke_service => |*w| w.change.computer,
        .change_rules => |*w| w.change.computer,
        .apply_extension => |*w| w.change.computer,
        .answer_ask => |*w| w.computer,
        .attach_secret => |*w| w.change.computer,
        .detach_secret => |w| w.change.computer,
        .delete_secret => null,
        .create_checkpoint => |*w| w.computer,
        .open_link => |*w| w.computer,
        .bind_callback => |*w| w.port.computer,
        .open_port => |*w| w.port.computer,
        .close_port => |w| w.computer,
        .import_files => |*w| w.computer,
    };
}

fn workHolds(work: *const core.Work) bool {
    return switch (work.*) {
        .setup, .fork, .control, .restore, .create_checkpoint, .import_files => true,
        .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => false,
        .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .grant_service, .revoke_service => false,
    };
}

/// Whether the events of the input are those that say what `c` names, each once, in this order,
/// and no other.
fn tells(t: *const Transition, c: *const Change, ask: ?*const AskModel) bool {
    var told: Told = .{ .events = eventsOf(t) };
    if (c.link) |resolved| told.next(.{ .link_resolved = resolved });
    if (c.added) |*new| told.next(.{
        .computer_added = .{
            .computer = ids.make(ids.ComputerId, t.before.next.computer),
            .name = new.name,
            .state = .setting_up,
            .network_mode = new.network_mode,
            .parent_computer = new.parent_computer,
            .parent_checkpoint = new.parent_checkpoint,
            // Who holds it is told by `operation_started`.
            .op = null,
        },
    });
    if (c.removed) |computer| told.next(.{ .computer_dropped = .{ .computer = computer } });
    if (c.computer) |computer| {
        if (c.state) |state| {
            const was = rowOf(&t.before.computers, computer) orelse return false;
            told.next(.{ .computer_state = .{ .computer = computer, .state = state, .pause_cause = causeAfter(c, was) } });
        }
        if (c.checkpoint) |checkpoint| {
            // A fork that has no checkpoint of its own yet is at the one it was made from.
            const parent: ?ids.CheckpointId = if (rowOf(&t.before.computers, computer)) |was| was.last_checkpoint orelse was.parent_checkpoint else null;
            told.next(.{ .computer_checkpoint = .{ .computer = computer, .checkpoint = checkpoint, .parent = parent, .taken = c.checkpoint_taken, .label = c.checkpoint_label, .trigger = c.checkpoint_trigger } });
        }
        if (c.network_mode) |mode| told.next(.{ .network_mode = .{ .computer = computer, .mode = mode } });
    }
    if (c.grant_added) |g| told.next(.{ .port_granted = g });
    if (c.grant_removed) |g| told.next(.{ .port_revoked = g });
    if (c.run_ended) |ended| {
        for (t.before.links.constSlice()) |*link| {
            if (linkEnds(c, link)) told.next(.{ .link_resolved = .{ .link = link.id, .outcome = .cancelled, .computer = ended.computer } });
        }
        for (t.before.ports.constSlice()) |*port| {
            if (portEnds(c, port)) told.next(.{ .port_closed = .{ .port = port.id, .computer = ended.computer } });
        }
    }
    if (listenersTold(t, c)) |set| told.next(.{ .listeners_changed = set });
    if (c.run_ended) |ended| if (ended.ports) {
        if (rowOf(&t.before.computers, ended.computer) != null) {
            for (t.before.ask_lines.constSlice(), t.before.ask_times.constSlice()) |*l, *time| {
                if (c.removed) |gone| if (l.computer == gone) continue;
                if (l.computer != ended.computer) continue;
                switch (l.status) {
                    .held => if (time.shown) {
                        var row = l.*;
                        row.status = .not_answered;
                        told.next(.{ .ask_line = row });
                    },
                    .not_answered, .answered => {},
                }
            }
        }
    };
    if (c.computer) |computer| {
        if (c.host_allowed) |host| told.next(.{ .host_allowed = .{ .computer = computer, .host = host.* } });
        if (c.host_revoked) |host| told.next(.{ .host_revoked = .{ .computer = computer, .host = host.* } });
        if (c.host_read) |host| told.next(.{ .host_read = .{ .computer = computer, .host = host.* } });
        if (c.host_unread) |host| told.next(.{ .host_unread = .{ .computer = computer, .host = host.* } });
        if (c.service_granted) |grant| told.next(.{ .service_granted = .{ .computer = computer, .grant = grant } });
        if (c.service_revoked) |port| told.next(.{ .service_revoked = .{ .computer = computer, .port = port } });
        if (c.carries) for (t.before.operations.constSlice()) |*op| {
            const r = carriedRule(t.before, computer, op) orelse continue;
            told.next(.{ .rule_added = .{ .computer = computer, .rule = r } });
        };
        if (c.rule_edit) |*edit| switch (edit.*) {
            .add => |*r| told.next(.{ .rule_added = .{ .computer = computer, .rule = r.* } }),
            .remove => |*id| if (ruleBefore(t.before, computer, id) != null) told.next(.{ .rule_removed = .{ .computer = computer, .id = id.* } }),
            .ask_unlisted => |on| told.next(.{ .ask_unlisted = .{ .computer = computer, .on = on } }),
        };
        if (c.taken_in) |*change| tellTaken(t, &told, change);
    }
    if (c.extension_removed) |*id| for (t.before.extensions.constSlice()) |*row| {
        if (row.id.eql(id)) told.next(.{ .extension_row_removed = .{ .computer = row.computer, .id = row.id } });
    };
    if (c.secret_added) |new| {
        const secret = ids.make(ids.SecretId, t.before.next.secret);
        told.next(.{ .secret_added = .{ .secret = secret, .name = new.name } });
        for (new.allowed_hosts.constSlice()) |*host| told.next(.{ .secret_host = .{ .secret = secret, .host = host.* } });
    }
    if (c.attached) |new| told.next(.{ .secret_attached = new.* });
    if (c.detached) |gone| told.next(.{ .secret_detached = gone });
    if (c.unattached) |secret| for (t.before.attachments.constSlice()) |*a| {
        if (a.secret == secret) told.next(.{ .secret_detached = .{ .secret = secret, .computer = a.computer } });
    };
    if (c.secret_deleted) |secret| told.next(.{ .secret_deleted = .{ .secret = secret } });
    if (c.helper_gen != null or c.policy_epoch != null or c.acked_epoch != null) {
        if (c.computer) |computer| {
            if (rowOf(&t.before.computers, computer)) |was| told.next(.{ .computer_epochs = .{
                .computer = computer,
                .helper_gen = c.helper_gen orelse was.helper_gen,
                .policy_epoch = c.policy_epoch orelse was.policy_epoch,
                .acked_epoch = c.acked_epoch orelse was.acked_epoch,
            } }) else told.as_told = false;
        } else told.as_told = false;
    }
    // A port closed makes room for the one added.
    if (c.port_closed) |closed| told.next(.{ .port_closed = closed });
    if (c.port_added) |new| told.next(.{ .port_opening = new });
    if (c.port_state) |changed| told.next(.{ .port_state = changed });
    // An answer's line is told before the answer starts, after the rule it adds.
    if (c.also_started == null) if (ask) |m| for (m.events[0..m.told]) |event| told.next(event);
    // An operation an ending one leads to starts once that one is told finished.
    if (c.ended != null and c.started != null) {
        if (c.imported) |line| told.next(.{ .files_imported = line });
        told.next(.{ .operation_finished = c.ended.? });
    }
    if (c.started) |*work| told.next(.{ .operation_started = .{
        .op = ids.make(ids.OperationId, t.before.next.operation),
        .computer = workComputer(work),
        .kind = workKind(work),
        .holds_computer = workHolds(work),
    } });
    if (c.also_started) |*work| {
        if (ask) |m| for (m.events[0..m.told]) |event| told.next(event);
        told.next(.{ .operation_started = .{
            .op = ids.make(ids.OperationId, t.before.next.operation + 1),
            .computer = workComputer(work),
            .kind = workKind(work),
            .holds_computer = workHolds(work),
        } });
    }
    if (c.started == null) {
        if (c.ended) |ended| {
            if (c.imported) |line| told.next(.{ .files_imported = line });
            told.next(.{ .operation_finished = ended });
        }
    }
    // A line of an import is told only with the end of its operation.
    if (c.ended == null and c.imported != null) told.as_told = false;
    if (c.relistens) |computer| {
        var n: usize = 0;
        for (t.before.ask_lines.constSlice()) |*line| {
            if (line.computer != computer) continue;
            switch (line.status) {
                .answered => {},
                .held, .not_answered => continue,
            }
            if (line.answer == null) continue;
            if (n == limits.effects_per_input_max or t.before.operations.len + n >= limits.operations) break;
            if (answerUnderWayBefore(t.before, computer, line.line)) continue;
            told.next(.{ .operation_started = .{
                .op = ids.make(ids.OperationId, t.before.next.operation + n),
                .computer = computer,
                .kind = .answer_ask,
                .holds_computer = false,
            } });
            n += 1;
        }
    }
    // The closes it starts: each port closing, then its close.
    if (c.closings.len > 0) {
        const first = startedBefore(t, c);
        for (c.closings.constSlice(), 0..) |port, i| {
            const row = rowOf(&t.before.ports, port).?;
            told.next(.{ .port_state = .{ .port = port, .state = .closing, .computer = row.computer } });
            told.next(.{ .operation_started = .{
                .op = ids.make(ids.OperationId, t.before.next.operation + first + i),
                .computer = row.computer,
                .kind = .close_port,
                .holds_computer = false,
            } });
        }
    }
    // The closes it retires end after it, each its port closed first.
    for (t.before.operations.constSlice()) |*was| {
        if (!retired(t, c, was)) continue;
        const w = was.work.close_port;
        told.next(.{ .port_closed = .{ .port = w.port, .computer = w.computer } });
        told.next(.{ .operation_finished = .{ .op = was.id, .outcome = .{ .failed = .driver_failed }, .computer = w.computer } });
    }
    // Last, the ports pre-grants opened: each port, then its open.
    const k = realisedCount(t, c);
    const rows = t.after.ports.constSlice();
    const ops = t.after.operations.constSlice();
    if (ops.len < k) return false;
    for (rows[rows.len - k ..], ops[ops.len - k ..]) |row, *op| {
        told.next(.{ .port_opening = row });
        told.next(.{ .operation_started = .{ .op = op.id, .computer = op.computer(), .kind = op.kind(), .holds_computer = false } });
    }
    return told.as_told and told.events.next() == null;
}

/// Starts the bind of `link`'s callback port `callback` in `c`, for the helper of generation
/// `helper_gen`, and returns the port.
fn bindsLink(before: *const Before, c: *Change, link: *const api.LinkRow, callback: u16, helper_gen: u32) core.effects.OpenPort {
    const port: core.effects.OpenPort = .{
        .port = ids.make(ids.PortId, before.next.port),
        .computer = link.computer,
        .guest_port = callback,
        .host_port = callback,
        .kind = .oneshot_callback,
        .helper_gen = helper_gen,
    };
    c.port_added = openingPort(port, before.awake_ns +| limits.link_ttl_ns);
    c.started = .{ .bind_callback = .{
        .link = .{ .link = link.id, .computer = link.computer, .url = link.url },
        .port = port,
        .requested_awake_ns = link.requested_awake_ns,
        .port_finished = false,
        .helper_gen = helper_gen,
    } };
    return port;
}

/// The open port of `computer` that a yes to a sign-in at `callback` closes first: one that waits there for
/// the browser of a sign-in, or a forward a pre-grant opened there. None when another port or a service
/// holds `callback` on your Mac: the sign-in could not be bound after it.
fn openCallbackBefore(before: *const Before, computer: ids.ComputerId, callback: u16) ?ids.PortId {
    for (before.ports.constSlice()) |*p| {
        if (p.computer != computer or p.guest_port != callback or p.state != .open or p.granted_by == .you) continue;
        return if (macPortHeldBesides(before, callback, p.id)) null else p.id;
    }
    return null;
}

/// Whether a port other than `but`, or a service, holds `host_port` on your Mac.
fn macPortHeldBesides(before: *const Before, host_port: u16, but: ids.PortId) bool {
    for (before.ports.constSlice()) |*p| {
        if (p.id != but and p.host_port == host_port) return true;
    }
    return servicePortHeld(before, host_port);
}

/// The row of a port being opened as `port` says.
fn openingPort(port: core.effects.OpenPort, expires_awake_ns: u64) api.PortRow {
    return .{
        .id = port.port,
        .computer = port.computer,
        .guest_port = port.guest_port,
        .host_port = port.host_port,
        .kind = port.kind,
        .state = .opening,
        .expires_awake_ns = expires_awake_ns,
        .granted_by = switch (port.kind) {
            .oneshot_callback => .link,
            .forward, .preview => .you,
        },
    };
}

/// Whether a mode allows less than another: open, then limited, then closed.
fn narrower(from: api.NetworkMode, to: api.NetworkMode) bool {
    const rank = struct {
        fn of(mode: api.NetworkMode) u8 {
            return switch (mode) {
                .open => 0,
                .limited => 1,
                .closed => 2,
            };
        }
    }.of;
    return rank(to) > rank(from);
}

/// What `call`, accepted, has to answer, and into `c` what it has to change, from the call and
/// the state before it. Null when the state before holds no row the call can be carried out on.
fn acceptedAs(before: *const Before, call: *const input.Call, c: *Change) ?api.Accepted {
    const op = ids.make(ids.OperationId, before.next.operation);
    switch (call.*) {
        .computers_setup => |*a| {
            const computer = ids.make(ids.ComputerId, before.next.computer);
            c.added = .{ .name = a.name, .network_mode = a.network_mode, .parent_computer = null, .parent_checkpoint = null };
            c.started = .{ .setup = .{ .computer = computer, .name = a.name, .network_mode = a.network_mode, .copy_in = a.copy_in } };
            return .{ .computer = .{ .op = op, .computer = computer } };
        },
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {
            const control = controlOf(call) orelse return null;
            const was = rowOf(&before.computers, control.computer) orelse return null;
            const moving = switch (moves.step(control.control, was.state)) {
                .moves => |m| m,
                .refused => return null,
            };
            c.computer = was.id;
            c.state = moving.during;
            c.hold = .taken;
            var helper_gen = was.helper_gen;
            var save: ?core.Save = null;
            switch (control.control) {
                // A start launches the helper of the next generation, handed the secrets.
                .start => {
                    var mark = markOfBefore(before, was.id) orelse return null;
                    helper_gen = mark.last_helper_gen + 1;
                    mark.last_helper_gen = helper_gen;
                    c.mark = mark;
                    c.helper_gen = helper_gen;
                    c.holders_restored = was.id;
                    c.listeners = listenersCleared(before, was.id);
                },
                // A stop ends what the run held for programs inside, and closes each open port
                // by a close that holds.
                .stop => {
                    c.run_ended = .{ .computer = was.id, .ports = true, .gone = false };
                    c.closings = openPortsBefore(before, was.id);
                },
                // A drop takes its checkpoint first.
                .drop => {
                    c.checkpoint_handed_out = true;
                    save = .{ .checkpoint = ids.make(ids.CheckpointId, before.next.checkpoint), .taken = false };
                },
                .pause, .@"resume" => {},
            }
            c.started = .{ .control = .{ .control = control.control, .computer = was.id, .before = was.state, .helper_gen = helper_gen, .policy_epoch = rowEpochOf(before, was), .save = save } };
            return .{ .op = op };
        },
        // An import holds the running computer it copies into until it ends.
        .computers_import => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = was.id;
            c.hold = .taken;
            c.started = .{ .import_files = .{ .computer = a.computer, .spec = a.spec } };
            return .{ .op = op };
        },
        // A narrowing is in force from the call on, and a close cancels the pending links; each
        // change of policy takes the next number.
        .network_set_mode => |a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            const narrowing = narrower(was.network_mode, a.mode);
            if (narrowing) {
                c.network_mode = a.mode;
                if (a.mode == .closed) c.run_ended = .{ .computer = a.computer, .ports = false };
            }
            c.policy_epoch = was.policy_epoch + 1;
            // A narrowing is the last one asked of its computer from now on.
            if (narrowing) {
                var mark = markOfBefore(before, a.computer) orelse return null;
                mark.last_narrowing = was.policy_epoch + 1;
                c.carries = true;
                c.mark = mark;
            }
            c.started = .{ .set_mode = .{ .change = a, .epoch = was.policy_epoch + 1, .narrowing = narrowing } };
            return .{ .op = op };
        },
        // A host that is already allowed stays so, and one that is not stays out: nothing starts.
        .network_allow_host => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            if (holdsHost(was, &a.host)) return .unchanged;
            c.computer = a.computer;
            c.policy_epoch = was.policy_epoch + 1;
            c.started = .{ .allow_host = .{ .change = a.*, .epoch = was.policy_epoch + 1 } };
            return .{ .op = op };
        },
        .network_revoke_host => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            if (!holdsHost(was, &a.host)) return .unchanged;
            c.computer = a.computer;
            c.host_revoked = &a.host;
            c.policy_epoch = was.policy_epoch + 1;
            // A narrowing is the last one asked of its computer from now on.
            {
                var mark = markOfBefore(before, a.computer) orelse return null;
                mark.last_narrowing = was.policy_epoch + 1;
                c.carries = true;
                c.mark = mark;
            }
            c.started = .{ .revoke_host = .{ .change = a.*, .epoch = was.policy_epoch + 1, .narrowing = true } };
            return .{ .op = op };
        },
        // Reading is set apart from allowing: a host already read stays so, one not read stays
        // unread, and turning it off is in force from the call on.
        .network_read_host => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            if (readsHost(was, &a.host)) return .unchanged;
            c.computer = a.computer;
            c.policy_epoch = was.policy_epoch + 1;
            c.started = .{ .read_host = .{ .change = a.*, .epoch = was.policy_epoch + 1 } };
            return .{ .op = op };
        },
        .network_unread_host => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            if (!readsHost(was, &a.host)) return .unchanged;
            c.computer = a.computer;
            c.host_unread = &a.host;
            c.policy_epoch = was.policy_epoch + 1;
            // A narrowing is the last one asked of its computer from now on.
            {
                var mark = markOfBefore(before, a.computer) orelse return null;
                mark.last_narrowing = was.policy_epoch + 1;
                c.carries = true;
                c.mark = mark;
            }
            c.started = .{ .unread_host = .{ .change = a.*, .epoch = was.policy_epoch + 1, .narrowing = true } };
            return .{ .op = op };
        },
        // A grant is a widening, in the row once applied; a revoke a narrowing, out of the row
        // from the call on.
        .network_grant_service => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            c.policy_epoch = was.policy_epoch + 1;
            c.started = .{ .grant_service = .{ .change = a.*, .epoch = was.policy_epoch + 1 } };
            return .{ .op = op };
        },
        .network_revoke_service => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            c.service_revoked = a.port;
            c.policy_epoch = was.policy_epoch + 1;
            // A narrowing is the last one asked of its computer from now on.
            {
                var mark = markOfBefore(before, a.computer) orelse return null;
                mark.last_narrowing = was.policy_epoch + 1;
                c.carries = true;
                c.mark = mark;
            }
            c.started = .{ .revoke_service = .{ .change = a.*, .epoch = was.policy_epoch + 1, .narrowing = true } };
            return .{ .op = op };
        },
        // A change that changes nothing starts nothing; a narrowing is in force from the call on.
        .network_add_rule, .network_remove_rule, .network_ask_unlisted => {
            const rc = ruleCallOf(call) orelse return null;
            const was = rowOf(&before.computers, rc.computer) orelse return null;
            switch (ruleEditEffect(before, rc.computer, &rc.edit)) {
                .changes => {},
                .unchanged => return .unchanged,
                .conflicts => return null,
            }
            const narrowing = ruleEditNarrows(before, rc.computer, &rc.edit);
            const epoch = was.policy_epoch + 1;
            c.computer = rc.computer;
            c.policy_epoch = epoch;
            if (narrowing) {
                c.rule_edit = rc.edit;
                c.carries = true;
                var mark = markOfBefore(before, rc.computer) orelse return null;
                mark.last_narrowing = epoch;
                c.mark = mark;
            }
            c.started = .{ .change_rules = .{ .change = .{ .computer = rc.computer, .edit = rc.edit }, .epoch = epoch, .narrowing = narrowing } };
            return .{ .op = op };
        },
        // A line set aside closes.
        // A line whose request ended unanswered closes. One answered is withdrawn: its answer
        // a Deny (an Always deny stays one), sent unless an answer of it is on its way.
        .network_dismiss_ask => |*a| {
            c.computer = a.computer;
            const line = dismissedLine(before, a) orelse return null;
            switch (line.status) {
                .not_answered => {
                    c.ask = .{ .dismissed = .{ .fingerprint = a.fingerprint, .line = a.line } };
                    return .{ .ask_dismissed = a.* };
                },
                .held => return null,
                .answered => {},
            }
            const was = line.answer orelse return null;
            const denies = switch (was) {
                .deny, .always_deny => true,
                .allow_once, .allow_and_add => false,
            };
            const action: api.AskAction = if (denies) was else .deny;
            const version = if (denies) keptAnswerVersion(before, line) else answerVersionOf(before, a.computer, line);
            c.ask = .{ .withdrawn = .{ .fingerprint = a.fingerprint, .line = a.line, .deny = if (denies) null else version } };
            if (answerUnderWayBefore(before, a.computer, line.line)) return .{ .ask_dismissed = a.* };
            c.started = .{ .answer_ask = .{ .computer = a.computer, .fingerprint = a.fingerprint, .line = a.line, .action = action, .version = version } };
            return .{ .op = op };
        },
        // An answer starts on its way; Allow & add and Always deny first add the rule for the
        // line's host, and the answer carries that rule's number. An Allow & add answers with the
        // operation of its rule, which may fail; the rule of an Always deny is in force already.
        .network_answer_ask => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            const line = answeredLine(before, a) orelse return null;
            var version = answerVersionOf(before, a.computer, line);
            var answer_op = op;
            switch (answerRule(before, a, line)) {
                .conflicts => return null,
                .none => {},
                .adds => |rule| {
                    const edit: api.RuleEdit = .{ .add = rule };
                    const narrowing = ruleEditNarrows(before, a.computer, &edit);
                    version = was.policy_epoch + 1;
                    c.policy_epoch = version;
                    if (narrowing) {
                        c.rule_edit = edit;
                        c.carries = true;
                        var mark = markOfBefore(before, a.computer) orelse return null;
                        mark.last_narrowing = version;
                        c.mark = mark;
                    }
                    c.started = .{ .change_rules = .{ .change = .{ .computer = a.computer, .edit = edit }, .epoch = version, .narrowing = narrowing } };
                    if (narrowing) answer_op = ids.make(ids.OperationId, before.next.operation + 1);
                },
            }
            const work: core.Work = .{ .answer_ask = .{ .computer = a.computer, .fingerprint = a.fingerprint, .line = a.line, .action = a.action, .version = version } };
            if (c.started == null) c.started = work else c.also_started = work;
            c.computer = a.computer;
            c.ask = .{ .answered = .{ .fingerprint = a.fingerprint, .action = a.action, .version = version } };
            return .{ .op = answer_op };
        },
        .secrets_add => |*a| {
            c.secret_added = a;
            return .{ .secret = .{ .secret = ids.make(ids.SecretId, before.next.secret), .name = a.name, .allowed_hosts = a.allowed_hosts } };
        },
        .secrets_attach => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            c.policy_epoch = was.policy_epoch + 1;
            // Only a computer a helper may run in holds the value from the call on.
            if (mayRun(was.state)) c.holder_added = .{ .secret = a.secret, .computer = a.computer };
            c.started = .{ .attach_secret = .{ .change = a.*, .epoch = was.policy_epoch + 1 } };
            return .{ .attachment = .{ .op = op, .secret = a.secret, .computer = a.computer, .placeholder = api.placeholder(a.secret) } };
        },
        // A detachment is a narrowing: in force from the call on.
        .secrets_detach => |a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            c.detached = a;
            c.policy_epoch = was.policy_epoch + 1;
            // It leaves the policy as it is: a widening under way is not passed.
            c.started = .{ .detach_secret = .{ .change = a, .epoch = was.policy_epoch + 1, .narrowing = true } };
            return .{ .op = op };
        },
        // Every computer that may hold the secret wipes it.
        .secrets_delete => |a| {
            var holders: @FieldType(core.effects.DeleteSecret, "holders") = .{};
            for (before.holders.constSlice()) |*row| {
                if (row.secret == a.secret) holders.append(row.computer) catch return null;
            }
            c.unattached = a.secret;
            c.started = .{ .delete_secret = .{ .secret = a.secret, .holders = holders } };
            return .{ .op = op };
        },
        .checkpoints_create => |*a| {
            if (rowOf(&before.computers, a.computer) == null) return null;
            const checkpoint = ids.make(ids.CheckpointId, before.next.checkpoint);
            c.computer = a.computer;
            c.hold = .taken;
            c.checkpoint_handed_out = true;
            c.started = .{ .create_checkpoint = .{ .computer = a.computer, .checkpoint = checkpoint, .label = a.label, .trigger = .asked } };
            return .{ .checkpoint = .{ .op = op, .checkpoint = checkpoint } };
        },
        // A restore ends the run, and takes its save first.
        .checkpoints_restore => |a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            c.state = .restoring;
            c.hold = .taken;
            c.run_ended = .{ .computer = a.computer, .ports = true, .gone = false };
            c.closings = openPortsBefore(before, a.computer);
            c.checkpoint_handed_out = true;
            const save: core.Save = .{ .checkpoint = ids.make(ids.CheckpointId, before.next.checkpoint), .taken = false };
            // Until its save is taken the computer is under the helper it ran under.
            c.started = .{ .restore = .{ .computer = a.computer, .checkpoint = a.checkpoint, .before = was.state, .save = save, .helper_gen = was.helper_gen } };
            return .{ .op = op };
        },
        // A fork takes nothing of its source but a closed network: any other one starts limited.
        .checkpoints_fork => |*a| {
            const source = rowOf(&before.computers, a.computer) orelse return null;
            const computer = ids.make(ids.ComputerId, before.next.computer);
            c.added = .{ .name = a.name, .network_mode = forkedMode(source.network_mode), .parent_computer = a.computer, .parent_checkpoint = a.checkpoint };
            c.started = .{ .fork = .{ .source = a.computer, .checkpoint = a.checkpoint, .fork = computer, .name = a.name } };
            return .{ .computer = .{ .op = op, .computer = computer } };
        },
        .links_approve => |a| {
            const link = rowOf(&before.links, a.link) orelse return null;
            const open: core.effects.OpenLink = .{ .link = link.id, .computer = link.computer, .url = link.url };
            // A callback takes its own number on your Mac; its link waits until it is bound.
            if (link.callback_port) |callback| {
                const owner = rowOf(&before.computers, link.computer) orelse return null;
                // The port of a sign-in of this computer given up, or a pre-granted forward, closes first.
                if (openCallbackBefore(before, link.computer, callback)) |given_up| {
                    c.port_state = .{ .port = given_up, .state = .closing, .computer = link.computer };
                    c.started = .{ .close_port = .{ .port = given_up, .computer = link.computer, .port_finished = false, .helper_gen = owner.helper_gen, .must = true, .then = link.id } };
                    return .{ .link = .{ .op = op, .link = a.link } };
                }
                const port = bindsLink(before, c, link, callback, owner.helper_gen);
                return .{ .link_callback = .{ .op = op, .link = a.link, .port = port.port, .host_port = port.host_port } };
            }
            c.link = .{ .link = a.link, .outcome = .approved, .computer = link.computer };
            c.started = .{ .open_link = open };
            return .{ .link = .{ .op = op, .link = a.link } };
        },
        .links_deny => |a| {
            const link = rowOf(&before.links, a.link) orelse return null;
            c.link = .{ .link = a.link, .outcome = .denied, .computer = link.computer };
            return .{ .link_denied = a.link };
        },
        .ports_open => |a| {
            const owner = rowOf(&before.computers, a.computer) orelse return null;
            const port: core.effects.OpenPort = .{
                .port = ids.make(ids.PortId, before.next.port),
                .computer = a.computer,
                .guest_port = a.guest_port,
                .host_port = freeHostPort(before.ports.constSlice(), before.computers.constSlice(), before.operations.constSlice(), before.host_port_from),
                .kind = a.kind,
                .helper_gen = owner.helper_gen,
            };
            c.port_added = openingPort(port, 0);
            c.started = .{ .open_port = .{ .port = port, .port_finished = false, .helper_gen = owner.helper_gen } };
            return .{ .port = .{ .op = op, .port = port.port, .host_port = port.host_port } };
        },
        // You close it: its listener, if any, is passed over.
        .ports_close => |a| {
            const port = rowOf(&before.ports, a.port) orelse return null;
            c.port_state = .{ .port = a.port, .state = .closing, .computer = port.computer };
            const owner = rowOf(&before.computers, port.computer) orelse return null;
            if (port.kind == .forward) c.listeners = passedOver(before, port.computer, port.guest_port);
            c.started = .{ .close_port = .{ .port = a.port, .computer = port.computer, .port_finished = false, .helper_gen = owner.helper_gen, .must = false } };
            return .{ .op = op };
        },
        // A pre-grant clears what passed over a listener it covers.
        .ports_grant => |a| {
            _ = rowOf(&before.computers, a.computer) orelse return null;
            c.grant_added = a;
            var set: api.ListenerSet = .{ .computer = a.computer, .rows = .{} };
            var cleared = false;
            for (before.listeners.constSlice()) |*l| {
                if (l.computer != a.computer) continue;
                var row: api.ListenerState = .{ .port = l.port, .loopback_only = l.loopback_only, .passed = l.passed };
                if (l.passed and a.first <= l.port and l.port <= a.last) {
                    row.passed = false;
                    cleared = true;
                }
                set.rows.append(row) catch return null;
            }
            if (cleared) c.listeners = set;
            return .{ .ports_granted = a };
        },
        // A revoke closes each open port it alone opened, by a close that holds.
        .ports_revoke => |a| {
            _ = rowOf(&before.computers, a.computer) orelse return null;
            c.grant_removed = a;
            c.closings = revokedPorts(before, a);
            return .{ .ports_revoked = a };
        },
        // A widening, of what was staged for it: nothing is taken in before it is applied. One
        // with nothing to add names its staging, empty.
        .extensions_install, .extensions_enable => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            const action: core.effects.ExtensionAction = switch (call.*) {
                .extensions_install => .install,
                else => .enable,
            };
            const epoch = was.policy_epoch + 1;
            c.computer = a.computer;
            c.policy_epoch = epoch;
            if (a.total == 0) c.staging = .{ .empty = .{ .computer = a.computer, .id = a.id, .digest = a.digest } };
            c.started = .{ .apply_extension = .{ .change = .{ .computer = a.computer, .id = a.id, .digest = a.digest, .action = action }, .epoch = epoch } };
            return .{ .op = op };
        },
        // A disabled extension stays as it is; a disable that narrows is in force from the call
        // on.
        .extensions_disable => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            const row = extensionRowBefore(before, a.computer, &a.id) orelse return null;
            if (!row.enabled) return .unchanged;
            const narrowing = disableNarrowsBefore(before, a.computer, &a.id);
            const epoch = was.policy_epoch + 1;
            const change: core.effects.ExtensionChange = .{ .computer = a.computer, .id = a.id, .digest = row.digest, .action = .disable };
            c.computer = a.computer;
            c.policy_epoch = epoch;
            if (narrowing) {
                c.taken_in = change;
                c.carries = true;
                var mark = markOfBefore(before, a.computer) orelse return null;
                mark.last_narrowing = epoch;
                c.mark = mark;
            }
            c.started = .{ .apply_extension = .{ .change = change, .epoch = epoch, .narrowing = narrowing } };
            return .{ .op = op };
        },
        // Its disabled rows go, and parts staged for it.
        .extensions_remove => |*a| {
            c.extension_removed = a.id;
            if (before.extension_staging.len > 0 and before.extension_staging.items[0].id.eql(&a.id)) c.staging = .cleared;
            return .{ .extension_removed = a.* };
        },
    }
}

fn acceptedCallDoesWhatItAnswers(t: *const Transition, its_case: *bool) ?[]const u8 {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    const answered = switch (reply.*) {
        .accepted => |*a| a,
        .refused => return null,
    };
    its_case.* = true;
    const change = freshChange();
    const decided = acceptedAs(t.before, &r.call, change) orelse return "a call was accepted that the state before it gives nothing to do";
    if (!same.eql(api.Accepted, answered, &decided)) return "an accepted call answers something else than what its call and the state before it decide";
    return changedAs(t, change);
}

fn markOfBefore(before: *const Before, computer: ids.ComputerId) ?core.ComputerMark {
    for (before.computer_marks.constSlice()) |*m| {
        if (m.id == computer) return m.*;
    }
    return null;
}

/// The policy numbers of `computer` once its helper answered change `epoch` of `op`, done or
/// not: its mark, and the highest number below which no change is under way or failed.
fn answeredPolicy(before: *const Before, c: *Change, op: *const Operation, computer: ids.ComputerId, epoch: u64, done: bool) void {
    const was = rowOf(&before.computers, computer) orelse return;
    var mark = c.mark orelse (markOfBefore(before, computer) orelse return);
    if (done) {
        mark.done_max = @max(mark.done_max, epoch);
    } else {
        mark.fail(epoch);
    }
    c.computer = computer;
    c.mark = mark;
    var pending_min: ?u64 = null;
    for (before.operations.constSlice()) |*other| {
        if (other.id == op.id) continue;
        const pending: ?u64 = switch (other.work) {
            .set_mode => |w| if (w.change.computer == computer) w.epoch else null,
            .allow_host, .revoke_host, .read_host, .unread_host => |*w| if (w.change.computer == computer) w.epoch else null,
            .grant_service => |*w| if (w.change.computer == computer) w.epoch else null,
            .revoke_service => |*w| if (w.change.computer == computer) w.epoch else null,
            .attach_secret => |*w| if (w.change.computer == computer) w.epoch else null,
            .detach_secret => |w| if (w.change.computer == computer) w.epoch else null,
            .change_rules => |*w| if (w.change.computer == computer) w.epoch else null,
            .apply_extension => |*w| if (w.change.computer == computer) w.epoch else null,
            .setup, .fork, .control, .restore, .delete_secret, .create_checkpoint => null,
            .open_link, .bind_callback, .open_port, .close_port, .answer_ask, .import_files => null,
        };
        if (pending) |e| pending_min = if (pending_min) |p| @min(p, e) else e;
    }
    const reached = mark.confirmed(pending_min);
    const acked = c.acked_epoch orelse was.acked_epoch;
    if (reached > acked) c.acked_epoch = reached;
}

/// Whether a restore's swap of `computer` is out, launching its helper of generation `gen`.
fn swapLaunches(before: *const Before, computer: ids.ComputerId, gen: u32) bool {
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .restore => |w| if (w.computer == computer and w.save.taken and (w.before == .running or w.before == .paused)) return w.helper_gen == gen,
        else => {},
    };
    return false;
}

/// Whether `w`, a restore that ended this way, had a swap that ran, or may have, in a computer
/// that ran.
fn swapRan(w: *const @FieldType(core.Work, "restore"), outcome: moves.Outcome) bool {
    return w.save.taken and outcome != .failed and (w.before == .running or w.before == .paused);
}

/// Whether the helper `op`'s computer is under once `op` ends this way exited while `op` held
/// it: the one a restore's swap that failed leaves, or else the computer's current one.
fn exitedAtEnd(before: *const Before, op: *const Operation, outcome: moves.Outcome) bool {
    const held = op.holds() orelse return false;
    const m = markOfBefore(before, held) orelse return false;
    switch (op.work) {
        .restore => |*w| if (swapRan(w, outcome)) return m.swap_exited,
        else => {},
    }
    return m.helper_exited;
}

/// Whether a computer in `state` is shown with a helper that runs, or may.
fn showsAHelper(state: api.ComputerState) bool {
    return switch (state) {
        .running, .paused, .not_observed => true,
        .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => false,
    };
}

/// A port whose opening ended and is not to stay open: closed by an operation of its own when it
/// is bound into the helper of generation `helper_gen` while that helper still is, or may be,
/// the computer's, its row gone otherwise.
fn portUnwanted(before: *const Before, c: *Change, port: ids.PortId, computer: ids.ComputerId, helper_gen: u32, port_finished: bool, outcome: core.effects.DriverOutcome) void {
    const bound = switch (outcome) {
        .ok, .gave_up => true,
        .failed => false,
    };
    const its_helper = if (rowOf(&before.computers, computer)) |row| row.helper_gen == helper_gen and mayRun(row.state) else false;
    if (bound and !port_finished and its_helper) {
        c.port_state = .{ .port = port, .state = .closing, .computer = computer };
        c.started = .{ .close_port = .{ .port = port, .computer = computer, .port_finished = false, .helper_gen = helper_gen, .must = true } };
    } else {
        c.port_closed = .{ .port = port, .computer = computer };
    }
}

/// Whether a helper may run in a computer in `state`: one that must apply a narrowing, and may
/// hold a port bound into it.
fn mayRun(state: api.ComputerState) bool {
    return switch (state) {
        .setting_up, .stopped, .dropping => false,
        .starting, .running, .stopping, .pausing, .paused, .resuming, .restoring, .not_observed => true,
    };
}

/// What the driver's answer to `op` has to change: its next step, or its end. False when the
/// state before holds no computer the work names.
fn endsAs(before: *const Before, op: *const Operation, outcome: core.effects.DriverOutcome, summary: ?api.ImportSummary, c: *Change) bool {
    const result: core.effects.DriverResult = .{ .effect = op.effect, .op = op.id, .outcome = outcome, .summary = summary };
    const moved = outcomeOf(result);
    const done = moved == .done;
    if (goesOn(before, op, &result)) {
        c.went_on = op.*;
        const next = &c.went_on.?;
        next.effect = ids.make(ids.EffectId, before.next.effect);
        switch (next.work) {
            .restore => |*w| {
                w.save.taken = true;
                c.computer = w.computer;
                c.checkpoint = w.save.checkpoint;
                c.checkpoint_taken = true;
                c.checkpoint_trigger = .before_restore;
                // A computer that ran comes back from the swap under a helper of its own, of a
                // generation never given out; it takes it once the swap ran.
                if (w.before == .running or w.before == .paused) {
                    var mark = markOfBefore(before, w.computer) orelse return false;
                    w.helper_gen = mark.last_helper_gen + 1;
                    mark.last_helper_gen = w.helper_gen;
                    c.mark = mark;
                }
            },
            .control => |*w| if (unsavedDrop(op, outcome)) |checkpoint| {
                w.save = null;
                c.checkpoint_failed = checkpoint;
            } else if (w.save) |*save| {
                save.taken = true;
                c.computer = w.computer;
                c.checkpoint = save.checkpoint;
                c.checkpoint_taken = true;
                c.checkpoint_trigger = .before_drop;
            },
            // Asked again once its wait passed.
            .set_mode => |*w| waits(&w.retry, before.awake_ns),
            .revoke_host => |*w| waits(&w.retry, before.awake_ns),
            .unread_host => |*w| waits(&w.retry, before.awake_ns),
            .revoke_service => |*w| waits(&w.retry, before.awake_ns),
            .detach_secret => |*w| waits(&w.retry, before.awake_ns),
            .delete_secret => |*w| waits(&w.retry, before.awake_ns),
            .bind_callback => |*w| {
                waits(&w.retry, before.awake_ns);
                if (outcome == .gave_up) w.maybe_bound = true;
            },
            .close_port => |*w| waits(&w.retry, before.awake_ns),
            .change_rules => |*w| waits(&w.retry, before.awake_ns),
            .apply_extension => |*w| waits(&w.retry, before.awake_ns),
            // Its reply lost: the helper may hold it.
            .answer_ask => |*w| {
                waits(&w.retry, before.awake_ns);
                c.computer = w.computer;
                c.ask = .{ .taken = .{ .fingerprint = w.fingerprint, .line = w.line } };
            },
            .setup, .fork, .allow_host, .read_host, .attach_secret, .grant_service => {},
            .create_checkpoint, .open_link, .open_port, .import_files => {},
        }
        return true;
    }
    const ended_outcome = endedAs(before, op, result);
    c.ended = .{ .op = op.id, .outcome = ended_outcome, .computer = op.computer() };
    // The closes of its computer waiting to be asked again whose helper the end leaves behind
    // end with it.
    c.retires = op.holds();
    // A helper that exited while the operation held its computer: stopped once it ends, when it
    // would be shown with a helper.
    const exited = exitedAtEnd(before, op, moved);
    if (op.holds()) |held| if (markOfBefore(before, held)) |m| {
        if (m.helper_exited or m.swap_exited) {
            var cleared = m;
            cleared.helper_exited = false;
            cleared.swap_exited = false;
            c.mark = cleared;
        }
    };
    const land = struct {
        fn at(gone: bool, to: api.ComputerState) api.ComputerState {
            return if (gone and showsAHelper(to)) .stopped else to;
        }
    }.at;
    switch (op.work) {
        // A computer that was made is stopped; one that was not is gone. One made with a copy-in
        // starts at once, and a copy-in whose computer was not made ends failed.
        .setup => |*w| if (w.copy_in) |copy_in| {
            if (done) {
                const was = rowOf(&before.computers, w.computer) orelse return false;
                var mark = c.mark orelse (markOfBefore(before, w.computer) orelse return false);
                const helper_gen = mark.last_helper_gen + 1;
                mark.last_helper_gen = helper_gen;
                c.mark = mark;
                c.computer = w.computer;
                c.state = .starting;
                c.hold = .taken;
                c.helper_gen = helper_gen;
                c.holders_restored = w.computer;
                c.started = .{ .control = .{ .control = .start, .computer = w.computer, .before = .stopped, .helper_gen = helper_gen, .policy_epoch = rowEpochOf(before, was), .save = null, .copy_in = copy_in } };
            } else {
                c.removed = w.computer;
                c.imported = .{ .computer = w.computer, .op = op.id, .spec = copy_in, .outcome = copyInTold(ended_outcome), .summary = null };
            }
        } else madeOrGone(c, w.computer, done),
        .fork => |*w| madeOrGone(c, w.fork, done),
        .control => |w| {
            if (rowOf(&before.computers, w.computer) == null) return false;
            // A drop whose save was not taken, and that did not go on without it, drops nothing.
            if (w.save) |save| if (!save.taken) {
                c.checkpoint_failed = save.checkpoint;
            };
            switch (moves.end(w.control, w.before, moved)) {
                .state => |to| {
                    const state = land(exited, to);
                    c.computer = w.computer;
                    c.state = state;
                    c.hold = .released;
                    if (state == .stopped) {
                        c.holders_gone = w.computer;
                        c.run_ended = .{ .computer = w.computer, .ports = true };
                    }
                    // A copy-in's start that left its computer running goes on with the import,
                    // which holds it; one that did not ends the copy-in, failed.
                    if (w.copy_in) |copy_in| {
                        if (done and state == .running) {
                            c.hold = .taken;
                            c.started = .{ .import_files = .{ .computer = w.computer, .spec = copy_in } };
                        } else c.imported = .{ .computer = w.computer, .op = op.id, .spec = copy_in, .outcome = copyInTold(ended_outcome), .summary = null };
                    }
                    // A start's helper read the whole policy it was launched with.
                    if (w.control == .start and done) {
                        var mark = c.mark orelse (markOfBefore(before, w.computer) orelse return false);
                        mark.readWhole(w.policy_epoch);
                        c.mark = mark;
                        const was = rowOf(&before.computers, w.computer) orelse return false;
                        // As far as no change under way or failed holds it below.
                        var pending_min: ?u64 = null;
                        for (before.operations.constSlice()) |*other| {
                            if (other.id == op.id) continue;
                            const pending: ?u64 = switch (other.work) {
                                .set_mode => |p| if (p.change.computer == w.computer) p.epoch else null,
                                .allow_host, .revoke_host, .read_host, .unread_host => |*p| if (p.change.computer == w.computer) p.epoch else null,
                                .grant_service => |*p| if (p.change.computer == w.computer) p.epoch else null,
                                .revoke_service => |*p| if (p.change.computer == w.computer) p.epoch else null,
                                .attach_secret => |*p| if (p.change.computer == w.computer) p.epoch else null,
                                .detach_secret => |p| if (p.change.computer == w.computer) p.epoch else null,
                                .change_rules => |*p| if (p.change.computer == w.computer) p.epoch else null,
                                .apply_extension => |*p| if (p.change.computer == w.computer) p.epoch else null,
                                .setup, .fork, .control, .restore, .delete_secret, .create_checkpoint => null,
                                .open_link, .bind_callback, .open_port, .close_port, .answer_ask, .import_files => null,
                            };
                            if (pending) |e| pending_min = if (pending_min) |p| @min(p, e) else e;
                        }
                        const reached = mark.confirmed(pending_min);
                        if (reached > was.acked_epoch) c.acked_epoch = reached;
                    }
                },
                .removed => c.removed = w.computer,
            }
        },
        // Restored or not, the computer is in the state it was in; a swap that gave up, of a
        // computer it would start again, leaves it not observed.
        .restore => |w| {
            c.computer = w.computer;
            c.hold = .released;
            const to: api.ComputerState = if (moved == .gave_up and swapRan(&w, moved)) .not_observed else w.before;
            // A swap that ran, or may have, leaves the computer under the helper it launched, and
            // nothing the helper it replaced reported.
            if (swapRan(&w, moved)) {
                c.helper_gen = w.helper_gen;
                c.listeners = listenersCleared(before, w.computer);
                // What paused the machine it replaced says nothing of the new one.
                c.cause = .{ .now = null };
            }
            c.state = land(exited, to);
            // A computer left stopped holds no secret's value, and nothing of its run.
            if (c.state.? == .stopped) {
                c.holders_gone = w.computer;
                c.run_ended = .{ .computer = w.computer, .ports = true };
            }
            if (showsAHelper(c.state.?)) c.holders_restored = w.computer;
            if (!w.save.taken) c.checkpoint_failed = w.save.checkpoint;
            if (done) c.checkpoint = w.checkpoint;
        },
        // A widening is in force once applied; a narrowing was from the call on.
        .set_mode => |w| {
            if (done and !passedWidening(before, op)) if (rowOf(&before.computers, w.change.computer)) |was| {
                if (was.network_mode != w.change.mode) c.network_mode = w.change.mode;
            };
            answeredPolicy(before, c, op, w.change.computer, w.epoch, done);
        },
        .allow_host => |*w| {
            if (done and !passedWidening(before, op)) c.host_allowed = &w.change.host;
            answeredPolicy(before, c, op, w.change.computer, w.epoch, done);
        },
        .revoke_host => |*w| answeredPolicy(before, c, op, w.change.computer, w.epoch, done),
        .read_host => |*w| {
            if (done and !passedWidening(before, op)) c.host_read = &w.change.host;
            answeredPolicy(before, c, op, w.change.computer, w.epoch, done);
        },
        .unread_host => |*w| answeredPolicy(before, c, op, w.change.computer, w.epoch, done),
        // A grant is in the row once applied, under the number of its policy, unless a
        // narrowing passed it.
        .grant_service => |*w| {
            if (done and !passedWidening(before, op)) c.service_granted = .{ .port = w.change.port, .name = w.change.name, .grant = w.epoch };
            answeredPolicy(before, c, op, w.change.computer, w.epoch, done);
        },
        .revoke_service => |*w| answeredPolicy(before, c, op, w.change.computer, w.epoch, done),
        // A widening is taken in once applied, unless a narrowing passed it.
        .change_rules => |*w| {
            if (done and !passedWidening(before, op)) {
                if (!w.narrowing) c.rule_edit = w.change.edit;
            }
            answeredPolicy(before, c, op, w.change.computer, w.epoch, done);
            // A widening an Allow & add made that failed: its answer is withdrawn.
            if (!done and !w.narrowing) switch (w.change.edit) {
                .add => |*r| withdrawnAdd(before, c, w.change.computer, &r.id),
                .remove, .ask_unlisted => {},
            };
        },
        // A widening is taken in once applied, unless a narrowing passed it; its parts are spent
        // either way.
        .apply_extension => |*w| {
            if (done and !w.narrowing and !passedWidening(before, op)) c.taken_in = w.change;
            answeredPolicy(before, c, op, w.change.computer, w.epoch, done);
            switch (w.change.action) {
                .install, .enable => c.staging = .cleared,
                .disable => {},
            }
        },
        // An answer the helper refused, or that had no helper to take it, leaves its line
        // waiting for another, or closes the line you set aside, unless the helper may hold an
        // earlier answer of it. One whose reply was lost stays answered: the same answer goes
        // again, or the line is set aside.
        .answer_ask => |*w| {
            c.computer = w.computer;
            if (moved == .failed) {
                c.ask = .{ .refused = .{ .fingerprint = w.fingerprint, .line = w.line } };
                // An answer withdrawn while this one was on its way goes now, when the helper may
                // hold an earlier one.
                if (lineTaken(before, w)) c.started = answerChangedSince(before, op, w);
            } else {
                c.ask = .{ .taken = .{ .fingerprint = w.fingerprint, .line = w.line } };
                // An answer withdrawn while this one was on its way goes now.
                c.started = answerChangedSince(before, op, w);
            }
        },
        .attach_secret => |*w| {
            if (done) c.attached = &w.change;
            answeredPolicy(before, c, op, w.change.computer, w.epoch, done);
        },
        // Only a confirmed detach takes the value out of the computer.
        .detach_secret => |w| {
            if (done) c.holder_removed = .{ .secret = w.change.secret, .computer = w.change.computer };
            answeredPolicy(before, c, op, w.change.computer, w.epoch, done);
        },
        .delete_secret => |*w| if (done) {
            c.secret_deleted = w.secret;
        },
        // A checkpoint that was made is the one its computer is at; one that was not is
        // remembered as failed.
        .create_checkpoint => |*w| {
            c.computer = w.computer;
            c.hold = .released;
            if (exited) if (rowOf(&before.computers, w.computer)) |was| if (showsAHelper(was.state)) {
                c.state = .stopped;
                c.holders_gone = w.computer;
                c.run_ended = .{ .computer = w.computer, .ports = true };
            };
            if (done) {
                c.checkpoint = w.checkpoint;
                c.checkpoint_taken = true;
                c.checkpoint_label = w.label;
                c.checkpoint_trigger = .asked;
            } else c.checkpoint_failed = w.checkpoint;
        },
        // An import changes nothing the engine holds but its hold of the computer, and leaves
        // its line, with what the driver said it sent.
        .import_files => |*w| {
            c.computer = w.computer;
            c.hold = .released;
            if (exited) if (rowOf(&before.computers, w.computer)) |was| if (showsAHelper(was.state)) {
                c.state = .stopped;
                c.holders_gone = w.computer;
                c.run_ended = .{ .computer = w.computer, .ports = true };
            };
            c.imported = .{ .computer = w.computer, .op = op.id, .spec = w.spec, .outcome = ended_outcome, .summary = summary };
        },
        // The link left its table when it was approved.
        .open_link => {},
        // The browser is sent to the link only once its port is bound, while it is wanted; else
        // a link still waiting expires with it, and the port is not kept.
        .bind_callback => |*w| {
            const link = rowOf(&before.links, w.link.link);
            if (done and bindWanted(before, w) and !w.port_finished) {
                c.link = .{ .link = w.link.link, .outcome = .approved, .computer = w.link.computer };
                c.port_state = .{ .port = w.port.port, .state = .open, .computer = w.port.computer };
                c.started = .{ .open_link = w.link };
            } else {
                if (link) |l| c.link = .{ .link = l.id, .outcome = .expired, .computer = l.computer };
                // A bind one of whose tries gave up ends as one that gave up, its port maybe bound.
                const as_ended: core.effects.DriverOutcome = if (endedMoved(op, moved) == .gave_up) .gave_up else outcome;
                portUnwanted(before, c, w.port.port, w.port.computer, w.helper_gen, w.port_finished, as_ended);
            }
        },
        // Open only in the run that asked, while still wanted; an open of this run that ends
        // otherwise passes its listener over.
        .open_port => |*w| {
            const same_run = if (rowOf(&before.computers, w.port.computer)) |row| row.helper_gen == w.helper_gen and moves.listens(row.state) else false;
            const row = rowOf(&before.ports, w.port.port) orelse return false;
            if (done and same_run and portWanted(before, row) and !w.port_finished) {
                c.port_state = .{ .port = w.port.port, .state = .open, .computer = w.port.computer };
            } else {
                if (same_run and w.port.kind == .forward) c.listeners = passedOver(before, w.port.computer, w.port.guest_port);
                portUnwanted(before, c, w.port.port, w.port.computer, w.helper_gen, w.port_finished, outcome);
            }
        },
        // A port that already forwarded its one response closes all the same, and so does one
        // whose helper is gone; one you asked to close, still wanted, of a computer that
        // listens, stays open.
        .close_port => |w| {
            const listening = if (rowOf(&before.computers, w.computer)) |row| row.helper_gen == w.helper_gen and moves.listens(row.state) else false;
            if (done or w.port_finished or !listening) {
                c.port_closed = .{ .port = w.port, .computer = w.computer };
                // The link it made room for has its port bound now, while it waits, the run goes on and no
                // other took its port of your Mac.
                if (w.then) |then| if (rowOf(&before.links, then)) |link| {
                    const open = if (rowOf(&before.computers, w.computer)) |row| row.network_mode != .closed else false;
                    const callback = link.callback_port orelse return false;
                    if (listening and open and !due(before.awake_ns, link) and !macPortHeldBesides(before, callback, w.port)) _ = bindsLink(before, c, link, callback, w.helper_gen);
                };
            } else {
                c.port_state = .{ .port = w.port, .state = .open, .computer = w.computer };
            }
        },
    }
    return true;
}

fn madeOrGone(c: *Change, computer: ids.ComputerId, done: bool) void {
    if (done) {
        c.computer = computer;
        c.state = .stopped;
        c.hold = .released;
    } else {
        c.removed = computer;
    }
}

fn operationEndsAsItsWorkSays(t: *const Transition, its_case: *bool) ?[]const u8 {
    const op = answeredOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    its_case.* = true;
    const change = freshChange();
    if (!endsAs(t.before, op, result.outcome, result.summary, change)) return "an operation ended on a computer the state did not hold";
    return changedAs(t, change);
}

// ---------------------------------------------------------------------------------------------
// Where a control stands in `moves.table`
// ---------------------------------------------------------------------------------------------

/// How a cell of the table was met: the control was refused by it, or it moved the computer and
/// the driver then answered.
pub const Met = enum { refused, done, failed, gave_up };

/// How a computer came to be. Every computer is a peer and the table holds of both alike, so a
/// history meets each cell for a computer of each.
pub const Origin = enum { set_up, forked };

pub fn originOf(c: *const api.ComputerRow) Origin {
    return if (c.parent_computer == null) .set_up else .forked;
}

pub const Cell = struct {
    control: moves.Control,
    origin: Origin,
    state: api.ComputerState,
    met: Met,
};

/// Whether a history can meet `cell`. The core reads the table only for a computer that is not
/// being made or dropped; one in a state it does not stay in is held by an operation, and is
/// refused before the table is read.
pub fn cellCanBeMet(cell: Cell) bool {
    if (!moves.settled(cell.state)) return false;
    return switch (moves.step(cell.control, cell.state)) {
        .refused => switch (cell.met) {
            .refused => true,
            .done, .failed, .gave_up => false,
        },
        .moves => switch (cell.met) {
            .refused => false,
            .done, .failed, .gave_up => true,
        },
    };
}

/// The cell of the table the transition met, when it met one.
pub fn cellMet(t: *const Transition) ?Cell {
    if (carriedOut(t)) |r| {
        const c = controlOf(&r.call) orelse return null;
        const was = rowOf(&t.before.computers, c.computer) orelse return null;
        const reply = replyOf(t) orelse return null;
        const code = refusalOf(reply) orelse return null;
        // As the core does: nothing of the table for a computer being made or dropped.
        if (moves.beingMadeOrDropped(was.state)) return null;
        return switch (moves.step(c.control, was.state)) {
            .refused => |refusal| if (refusal == code) .{ .control = c.control, .origin = originOf(was), .state = was.state, .met = .refused } else null,
            .moves => null,
        };
    }
    const op = endedOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    switch (op.work) {
        .control => |w| {
            const was = rowOf(&t.before.computers, w.computer) orelse return null;
            return .{ .control = w.control, .origin = originOf(was), .state = w.before, .met = switch (outcomeOf(result)) {
                .done => .done,
                .failed => .failed,
                .gave_up => .gave_up,
            } };
        },
        .setup, .fork, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => return null,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback => return null,
        .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => return null,
    }
}

// ---------------------------------------------------------------------------------------------
// Laws the loop around the core checks with these
// ---------------------------------------------------------------------------------------------

/// Whether `view` is what a client is sent of `state`: its tables, and of each operation its
/// kind and its computer. Every field of the view is compared, one added later included.
pub fn shows(view: *const Projection, state: *const State) bool {
    const info = @typeInfo(Projection).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const same_there = switch (@field(std.meta.FieldEnum(Projection), name)) {
            .seq => ids.raw(view.seq) == state.ring.last,
            .ask_lines => showsAskLines(view, state),
            .operations => showsOperations(view, state),
            else => same.eql(F, &@field(view, name), &@field(state, name)),
        };
        if (!same_there) return false;
    }
    return true;
}

/// Whether `view` holds every ask line of `state` but those still gathered, on no ask yet.
fn showsAskLines(view: *const Projection, state: *const State) bool {
    var shown: usize = 0;
    for (state.ask_lines.constSlice(), state.ask_times.constSlice()) |*row, *t| {
        if (!t.shown) continue;
        if (shown >= view.ask_lines.len) return false;
        if (!same.eql(api.AskLineRow, &view.ask_lines.items[shown], row)) return false;
        shown += 1;
    }
    return shown == view.ask_lines.len;
}

fn showsOperations(view: *const Projection, state: *const State) bool {
    if (view.operations.len != state.operations.len) return false;
    for (view.operations.constSlice(), state.operations.constSlice()) |*row, *op| {
        const told: api.OperationRow = .{ .id = op.id, .computer = op.computer(), .kind = op.kind() };
        if (!same.eql(api.OperationRow, row, &told)) return false;
    }
    return true;
}

/// `client_follows_every_event`: hands `follower`, which shows the state before the input, the
/// input's events one at a time, as a transport may cut them. It shows the state before until the
/// last one, and the state after from then on.
pub fn follow(follower: *Follower, t: *const Transition) ?[]const u8 {
    var it = eventsOf(t);
    while (it.next()) |record| {
        follower.receive(t.after.history, record) catch |err| return @errorName(err);
        const seq = ids.raw(follower.view().seq);
        if (record.ends_input) {
            if (seq != ids.raw(record.seq)) return "a client that got the last event of an input does not show it";
        } else if (seq != t.before.last_event) {
            return "a client shows an input of which it got only a part";
        }
    }
    if (!shows(follower.view(), t.after)) return "a client that applied every event shows another state than the engine's";
    return null;
}

/// `saved_state_round_trips`, of a whole saved state: `bytes`, the state `state` saved as number
/// `save`, read back into `back` as the same state, which is written again into `again` as the
/// same bytes.
pub fn readsBack(bytes: []const u8, save: u64, state: *const State, back: *State, again: []u8) ?[]const u8 {
    const saved = core.codec.decodeState(bytes, back) catch |err| return @errorName(err);
    if (saved.save != save) return "a saved state reads back under another number";
    if (!same.eqlStateSince(state, back, 0)) return "a saved state reads back as another state";
    const rewritten = core.codec.encodeState(back, save, again) catch |err| return @errorName(err);
    if (!std.mem.eql(u8, bytes, rewritten)) return "a state read back is written again as other bytes";
    return null;
}

/// `saved_state_round_trips`, of what one input changed: every table of `state` that differs from
/// `before`, and every event after its last, is encoded into `buf` and reads back the same. A
/// saved state is these same encodings one after the other, so this holds every state to the law
/// at the cost of its changed rows. Each table that reads back is kept in `before`, which is then
/// the state before the next input.
pub fn changedReadBack(before: *Before, state: *const State, back: *State, buf: []u8) ?[]const u8 {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == core.events.Ring) {
            var seq = @max(before.last_event +| 1, state.ring.oldest());
            while (seq <= state.ring.last) : (seq += 1) {
                const record = state.ring.get(seq) orelse return "an event is not in the ring under its number";
                const bytes = api.encodeToBuffer(api.EventRecord, record, buf) catch |err| return @errorName(err);
                var read: api.EventRecord = undefined;
                api.decodeAll(api.EventRecord, bytes, &read) catch |err| return @errorName(err);
                if (!same.eql(api.EventRecord, record, &read)) return "an event reads back as another event";
            }
            before.last_event = state.ring.last;
        } else {
            if (!same.eql(F, &@field(state, name), &@field(before, name))) {
                const bytes = api.encodeToBuffer(F, &@field(state, name), buf) catch |err| return @errorName(err);
                api.decodeAll(F, bytes, &@field(back, name)) catch |err| return @errorName(err);
                if (!same.eql(F, &@field(state, name), &@field(back, name))) return "a part of the state reads back as another";
                same.copyValue(F, &@field(before, name), &@field(state, name));
            }
        }
    }
    return null;
}

/// `operations_end_once_drivers_answer`, once every driver has answered.
pub fn operationsEnded(state: *const State) ?[]const u8 {
    if (state.operations.len != 0) return "an operation is still under way after every driver answered";
    for (state.computers.constSlice()) |*c| {
        if (c.op != null or !moves.settled(c.state)) return "a computer is still between two states after every driver answered";
    }
    for (state.ports.constSlice()) |*p| {
        switch (p.state) {
            .open => {},
            .opening, .closing => return "a port is still opening or closing after every driver answered",
        }
    }
    return null;
}

/// `links_resolve_once_their_time_passed`, once the clock ticked as often as the core asked.
pub fn linksResolved(state: *const State) ?[]const u8 {
    if (state.links.len != 0) return "a link is still pending after its time passed";
    return null;
}

/// `checkpoint_work_settles`, once every driver answered done.
pub fn checkpointWorkSettled(state: *const State) ?[]const u8 {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .create_checkpoint => return "a checkpoint is still being made after every driver answered",
        .restore => return "a restore is still under way after every driver answered",
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => {},
        .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    for (state.computers.constSlice()) |*c| switch (c.state) {
        .restoring => return "a computer is still being restored after every driver answered",
        .setting_up, .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .not_observed => {},
    };
    return null;
}

/// What a computer's drivers answered of its policy, as the world keeps it, apart from the
/// core: the highest change applied, the highest a helper read whole when it started, and every
/// change that failed above that one.
pub const ToldPolicy = struct {
    done_max: u64 = 0,
    whole: u64 = 0,
    failed: std.ArrayList(u64) = .empty,

    /// The highest policy number the answers allow to be confirmed: the highest applied below
    /// the first change that failed above the one read whole, and that one at least.
    pub fn confirmed(p: *const ToldPolicy) u64 {
        var limit: u64 = std.math.maxInt(u64);
        for (p.failed.items) |f| {
            if (f > p.whole) limit = @min(limit, f - 1);
        }
        return @max(@min(p.done_max, limit), p.whole);
    }
};

/// `policy_converges`, once every driver answered done: no policy change is under way, and no
/// computer's confirmed policy number is above what its drivers answered allows, `told`, nor
/// below it, unless the core let go of failures it could not keep, and then confirms less.
pub fn policyConverged(state: *const State, told: *const std.AutoHashMapUnmanaged(u64, ToldPolicy)) ?[]const u8 {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret, .apply_extension => return "a policy change is still under way after every driver answered",
        .grant_service, .revoke_service => return "a policy change is still under way after every driver answered",
        .setup, .fork, .control, .restore, .delete_secret, .create_checkpoint => {},
        .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .import_files => {},
    };
    for (state.computers.constSlice()) |*c| {
        const p = told.getPtr(ids.raw(c.id)) orelse continue;
        const allowed = p.confirmed();
        if (c.acked_epoch > allowed) return "a computer's confirmed policy number is above what its drivers answered after every driver answered";
        const mark = rowOf(&state.computer_marks, c.id) orelse return "a computer has no mark";
        if (mark.failed_beyond == null and c.acked_epoch < allowed) return "a computer's confirmed policy number is short of what its drivers answered after every driver answered";
    }
    return null;
}

/// Whether the browser may still be sent to the link `w` binds a port for: the link waits, its
/// time has not passed, and the run that asked goes on, not closed.
pub fn signInWanted(state: *const State, w: *const core.Binding) bool {
    if (state.awake_ns >= w.requested_awake_ns +| limits.link_ttl_ns) return false;
    if (rowOf(&state.links, w.link.link) == null) return false;
    const c = rowOf(&state.computers, w.port.computer) orelse return false;
    if (c.helper_gen != w.helper_gen or !moves.listens(c.state) or w.port_finished) return false;
    return switch (c.network_mode) {
        .closed => false,
        .open, .limited => true,
    };
}

/// The links whose callback port is being bound while they are wanted.
pub const Wanted = api.List(ids.LinkId, limits.operations);

pub fn wantedSignIns(state: *const State) Wanted {
    var out: Wanted = .{};
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .bind_callback => |*w| if (signInWanted(state, w)) out.appendAssumeCapacity(w.link.link),
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    return out;
}

/// `a_fault_free_sign_in_completes`: each link of `wanted` was approved among the events after
/// `after`, and none is pending.
pub fn signInsCompleted(state: *const State, wanted: *const Wanted, after: u64) ?[]const u8 {
    for (wanted.constSlice()) |link| {
        if (rowOf(&state.links, link) != null) return "a link whose port was bound while it was wanted is still pending";
        var approved = false;
        var seq = after + 1;
        while (seq <= state.ring.last) : (seq += 1) {
            const record = state.ring.get(seq) orelse continue;
            switch (record.event) {
                .link_resolved => |r| if (r.link == link) switch (r.outcome) {
                    .approved => approved = true,
                    else => {},
                },
                else => {},
            }
        }
        if (!approved) return "a link whose port was bound while it was wanted never sent the browser to it";
    }
    return null;
}

/// `ports_end_once_their_time_passed`, once the clock ticked as often as the core asked: no
/// one-shot port whose time passed by `now`, the clock outside the engine, is still open.
pub fn portsEnded(state: *const State, now: u64) ?[]const u8 {
    for (state.ports.constSlice()) |*p| {
        switch (p.kind) {
            .forward, .preview => continue,
            .oneshot_callback => {},
        }
        switch (p.state) {
            .open => if (p.expires_awake_ns <= now) return "a one-shot port whose time passed is still open",
            .opening, .closing => {},
        }
    }
    return null;
}

/// `dead_helper_never_shown_alive`, once every driver answered: a computer whose helper, the
/// one its drivers last launched in it, was seen gone is not shown with one.
pub fn deadHelperGone(state: *const State, computer: ids.ComputerId) ?[]const u8 {
    const c = rowOf(&state.computers, computer) orelse return null;
    return switch (c.state) {
        .running, .paused, .not_observed => "a computer whose helper exited is shown with one after every driver answered",
        .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => null,
    };
}

/// `clients_catch_up`, once a client read as often as its bound.
pub fn caughtUp(view: *const Projection, state: *const State) ?[]const u8 {
    if (!shows(view, state)) return "a client that kept reading does not hold the engine's last event";
    return null;
}

// ---------------------------------------------------------------------------------------------
// Planted faults
// ---------------------------------------------------------------------------------------------

/// A fault planted on purpose, to show its law catches it (`check-must-catch-a-fault`). None
/// exists in the engine. The first group is planted in a transition (`plant`); the others are
/// planted where the simulator's world checks their law, and its tests plant them there.
pub const Planted = enum {
    counter_went_back,
    event_skipped,
    silent_change,
    request_left_unanswered,
    repeat_changed_the_state,
    another_session_evicted,
    refused_call_changed_a_computer,
    operation_vanished,
    control_left_its_computer_in_place,
    computer_removed,
    checkpoint_names_another_parent,
    port_of_a_dropped_computer_stays,
    attachment_of_a_deleted_secret_stays,
    link_resolved_and_still_pending,
    port_changed_its_number,
    failure_of_another_layer,
    refused_as_under_way_on_an_idle_computer,
    unchanged_answered_to_a_change,
    deleted_secret_left_behind,
    failed_checkpoint_forgotten,
    second_computer_refused,
    narrowing_undone,
    stale_exit_heard,
    held_request_lost,
    dead_helper_shown_running,
    holder_left_out_of_delete,
    deleting_secret_still_attached,
    dead_helper_running_after_its_operation,
    /// A computer its helper holds paused stays shown running.
    pause_seen_shown_running,
    /// A pause lands on a computer an operation holds.
    pause_lands_under_an_operation,
    /// A word of a pause that does not say why takes the cause from a computer that has one.
    pause_cause_forgotten,
    swap_before_save,
    restored_elsewhere,
    fork_of_a_source_being_restored,
    grandchild_of_a_fork_being_made,
    fork_of_an_open_computer_starts_open,
    fork_of_a_closed_computer_starts_limited,
    failed_checkpoint_read_back,
    import_started_unasked,
    import_recorded_twice,
    stop_taken_while_importing,
    fork_takes_its_source_grant,
    revoke_counted_in_force_unapplied,
    // Planted in the loop around the core.
    event_not_delivered,
    client_shown_half_an_input,
    saved_byte_changed,
    replay_dropped_a_slot,
    malformed_input_let_through,
    malformed_input_refused_as_another,
    refused_input_changed_the_state,
    view_differs_from_the_state,
    driver_never_answers,
    clock_stands_still,
    client_stops_reading,
    clock_never_read,
    policy_never_answered,
    bind_never_answered,
    checkpoint_never_answered,
    checkpoint_driver_fails,
    part_staged_twice,
    import_never_answered,
    import_driver_fails,
    port_opened_unbound,
    port_opened_by_a_report,
    port_of_yours_opened_by_a_report,
    busy_host_port_given_again,
    // Planted in the world's drivers.
    close_never_reaches_the_helper,
    open_never_reaches_the_helper,
    forward_never_answered,
    // Planted in the core itself (`core.Planted`).
    core_repeat_runs_again,
    core_content_differs_ignored,
    core_ring_skips_seq_check,
    core_history_not_checked,
    core_replay_drops_last_slot,
    core_realise_uncovered,
};

/// The law each planted fault is caught by.
pub fn caughtBy(fault: Planted) Law {
    return switch (fault) {
        .counter_went_back => .state_holds_its_invariants,
        .event_skipped => .events_are_numbered_in_order,
        .silent_change => .unchanged_input_leaves_no_trace,
        .request_left_unanswered => .every_input_gets_its_answer,
        .repeat_changed_the_state, .core_repeat_runs_again, .core_content_differs_ignored => .repeated_call_does_nothing_twice,
        .another_session_evicted => .sessions_evict_the_one_used_longest_ago,
        .refused_call_changed_a_computer => .refused_call_changes_only_its_session,
        .operation_vanished => .operations_start_and_finish_once,
        .control_left_its_computer_in_place => .computers_move_by_the_table,
        .computer_removed, .second_computer_refused => .computers_are_peers,
        .narrowing_undone => .narrowing_not_rolled_back,
        .stale_exit_heard => .stale_answer_ignored,
        .held_request_lost => .ask_lines_follow_the_helper,
        .dead_helper_shown_running => .dead_helper_never_shown_alive,
        .holder_left_out_of_delete, .deleting_secret_still_attached => .delete_converges,
        .dead_helper_running_after_its_operation => .dead_helper_never_shown_alive,
        .pause_seen_shown_running, .pause_lands_under_an_operation, .pause_cause_forgotten => .pause_seen_lands,
        .swap_before_save => .restore_swaps_only_after_its_save,
        .restored_elsewhere => .restored_disk_is_the_checkpoint,
        .fork_of_a_source_being_restored => .fork_holds_its_source,
        .grandchild_of_a_fork_being_made => .grandchild_holds_its_source,
        .fork_of_an_open_computer_starts_open, .fork_of_a_closed_computer_starts_limited => .fork_never_reaches_more_than_its_source,
        .failed_checkpoint_read_back => .checkpoints_read_back_as_taken,
        .part_staged_twice => .parts_are_staged_in_order,
        .fork_takes_its_source_grant => .grant_given_by_name,
        .revoke_counted_in_force_unapplied => .revoke_in_force_once_applied,
        .checkpoint_names_another_parent, .failed_checkpoint_forgotten => .checkpoints_keep_their_lineage,
        .port_of_a_dropped_computer_stays => .ports_are_unique_and_none_leaks,
        .attachment_of_a_deleted_secret_stays => .secrets_and_attachments_hold_together,
        .link_resolved_and_still_pending => .links_resolve_once,
        .port_changed_its_number => .rows_keep_their_identity,
        .failure_of_another_layer => .failures_are_the_ones_classed,
        .refused_as_under_way_on_an_idle_computer => .call_is_refused_for_a_reason_that_holds,
        .unchanged_answered_to_a_change => .accepted_call_does_what_it_answers,
        .deleted_secret_left_behind => .operation_ends_as_its_work_says,
        .event_not_delivered => .client_follows_every_event,
        .client_shown_half_an_input, .core_ring_skips_seq_check, .core_history_not_checked => .app_shows_only_real_states,
        .saved_byte_changed => .saved_state_round_trips,
        .replay_dropped_a_slot, .core_replay_drops_last_slot => .restart_rebuilds_the_same_state,
        .malformed_input_let_through, .malformed_input_refused_as_another, .refused_input_changed_the_state => .refused_input_never_reaches_the_core,
        .view_differs_from_the_state => .read_agrees_with_state,
        .driver_never_answers => .operations_end_once_drivers_answer,
        .clock_stands_still => .links_resolve_once_their_time_passed,
        .client_stops_reading => .clients_catch_up,
        .clock_never_read => .ports_end_once_their_time_passed,
        .policy_never_answered => .policy_converges,
        .bind_never_answered => .a_fault_free_sign_in_completes,
        .checkpoint_never_answered => .checkpoint_work_settles,
        .checkpoint_driver_fails => .operations_succeed_without_faults,
        .import_started_unasked => .import_only_asked,
        .import_recorded_twice => .imports_recorded_once,
        .stop_taken_while_importing => .import_holds_its_computer,
        .import_never_answered => .every_import_ends,
        .import_driver_fails => .a_fault_free_import_is_done,
        .core_realise_uncovered => .report_alone_opens_nothing,
        .port_opened_unbound => .port_opens_only_when_bound,
        .port_opened_by_a_report, .port_of_yours_opened_by_a_report => .report_alone_opens_nothing,
        .busy_host_port_given_again => .busy_host_port_passed,
        .close_never_reaches_the_helper => .no_binding_without_a_row,
        .open_never_reaches_the_helper => .operations_succeed_without_faults,
        .forward_never_answered => .covered_listener_opens,
    };
}

comptime {
    @setEvalBranchQuota(100_000);
    // No law without a fault planted for it.
    for (std.enums.values(Law)) |law| {
        var planted = false;
        for (std.enums.values(Planted)) |fault| {
            if (caughtBy(fault) == law) planted = true;
        }
        if (!planted) @compileError("no fault is planted for the law `" ++ @tagName(law) ++ "`");
    }
}

/// Plants `fault` in the last transition of `b`, which `reachFor` built for it.
pub fn plant(fault: Planted, b: *Bench) void {
    const state = b.state;
    switch (fault) {
        .counter_went_back => state.awake_ns = b.before.awake_ns - 1,
        .event_skipped => b.out.events.?.first += 1,
        .silent_change => state.awake_ns += 1,
        .request_left_unanswered => b.out.answer = null,
        .repeat_changed_the_state => b.out.changed = true,
        // The session used longest ago stays, and the one after it goes.
        .another_session_evicted => state.sessions.items[0] = b.before.sessions.items[0],
        .refused_call_changed_a_computer => state.computers.items[0].network_mode = .open,
        .operation_vanished => state.operations.len = 0,
        .control_left_its_computer_in_place => state.computers.items[0].state = .stopped,
        .computer_removed => state.computers.len = 0,
        .checkpoint_names_another_parent => {
            const range = b.out.events.?;
            var seq = range.first;
            while (seq <= range.last) : (seq += 1) {
                const slot = &state.ring.slots[@intCast(seq % core.events.capacity)];
                switch (slot.event) {
                    .computer_checkpoint => |*e| e.parent = null,
                    .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
                    .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
                    .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
                    .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed => {},
                    .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
                }
            }
        },
        // The port the dropped fork had while it ran.
        .port_of_a_dropped_computer_stays => state.ports.appendAssumeCapacity(.{
            .id = ids.make(ids.PortId, 1),
            .computer = b.before.computers.items[1].id,
            .guest_port = 3000,
            .host_port = limits.host_port_first,
            .kind = .oneshot_callback,
            .state = .open,
            .expires_awake_ns = limits.link_ttl_ns,
            .granted_by = .link,
        }),
        .attachment_of_a_deleted_secret_stays => state.attachments.appendAssumeCapacity(b.before.attachments.items[0]),
        .link_resolved_and_still_pending => state.links.appendAssumeCapacity(b.before.links.items[0]),
        .port_changed_its_number => state.ports.items[0].guest_port += 1,
        .failure_of_another_layer => b.out.answer = .{ .reply = .{ .refused = .unauthenticated } },
        // The computer is stopped, and nothing is under way on it.
        .refused_as_under_way_on_an_idle_computer => answerAs(b, .{ .refused = .operation_under_way }),
        // The call started a change of the computer's mode.
        .unchanged_answered_to_a_change => answerAs(b, .{ .accepted = .unchanged }),
        // Its driver deleted the secret, and the state still holds it.
        .deleted_secret_left_behind => state.secrets.appendAssumeCapacity(b.before.secrets.items[0]),
        // The second failure is remembered. The first no longer is: a checkpoint that was made,
        // and that the computer has left, is remembered in its place.
        .failed_checkpoint_forgotten => state.failed_checkpoints.items[0] = ids.make(ids.CheckpointId, 2),
        // The second computer is refused as if its name were taken.
        .second_computer_refused => answerAs(b, .{ .refused = .invalid_input }),
        // The host revoked comes back with no driver applying anything.
        .narrowing_undone => state.computers.items[0].hosts.appendAssumeCapacity(api.Host.init("pypi.org") catch unreachable),
        .stale_exit_heard => b.out.changed = true,
        // The line the held request opened is gone, though its event says it is there.
        .held_request_lost => state.ask_lines.len = 0,
        .dead_helper_shown_running => state.computers.items[0].state = .running,
        .holder_left_out_of_delete => state.operations.items[state.operations.len - 1].work.delete_secret.holders.len = 0,
        // The secret being deleted keeps its attachment, and a helper launched would be handed it.
        .deleting_secret_still_attached => state.attachments.appendAssumeCapacity(b.before.attachments.items[0]),
        // The checkpoint that held the computer ends, and the computer is shown running.
        .dead_helper_running_after_its_operation => state.computers.items[0].state = .running,
        .pause_seen_shown_running => state.computers.items[0].state = .running,
        .pause_lands_under_an_operation => state.computers.items[0].state = .paused,
        .pause_cause_forgotten => state.computers.items[0].pause_cause = null,
        // The swap is asked with the save.
        .swap_before_save => {
            const op = &state.operations.items[state.operations.len - 1];
            const w = op.work.restore;
            b.out.effects.items[0].effect = .{ .restore_checkpoint = .{ .computer = w.computer, .checkpoint = w.checkpoint, .save = w.save.checkpoint, .helper_gen = w.helper_gen } };
        },
        .restored_elsewhere => state.computers.items[0].last_checkpoint = ids.make(ids.CheckpointId, 2),
        .fork_of_a_source_being_restored, .grandchild_of_a_fork_being_made => answerAs(b, .{ .accepted = .{ .computer = .{ .op = ids.make(ids.OperationId, 99), .computer = ids.make(ids.ComputerId, 99) } } }),
        .failed_checkpoint_read_back => state.computers.items[0].last_checkpoint = state.failed_checkpoints.items[state.failed_checkpoints.len - 1],
        // The fork takes the mode of its source, whose rules it has none of.
        .fork_of_an_open_computer_starts_open => state.computers.items[1].network_mode = state.computers.items[0].network_mode,
        .fork_of_a_closed_computer_starts_limited => state.computers.items[1].network_mode = .limited,
        // The fork is made with the grant its source holds.
        .fork_takes_its_source_grant => state.computers.items[1].services = state.computers.items[0].services,
        // The revoke just asked is counted in force, though no helper applied it.
        .revoke_counted_in_force_unapplied => state.computers.items[0].acked_epoch = state.computers.items[0].policy_epoch,
        // The part is staged, and staged again after it.
        .part_staged_twice => {
            const staging = &state.extension_staging.items[0];
            staging.items.appendAssumeCapacity(staging.items.items[0]);
        },
        // The checkpoint the call asked for is an import of the computer instead, which no call
        // asked for.
        .import_started_unasked => {
            const op = &state.operations.items[state.operations.len - 1];
            const computer = op.work.create_checkpoint.computer;
            op.work = .{ .import_files = .{ .computer = computer, .spec = testSpec() } };
        },
        // The import's line is told again in place of the end of its operation.
        .import_recorded_twice => {
            const range = b.out.events.?;
            const line = state.ring.slots[@intCast((range.last - 1) % core.events.capacity)].event;
            state.ring.slots[@intCast(range.last % core.events.capacity)].event = line;
        },
        // The stop of the computer an import holds is accepted.
        .stop_taken_while_importing => answerAs(b, .{ .accepted = .{ .op = ids.make(ids.OperationId, 99) } }),
        // The port you just asked to open shows open before any helper bound it.
        .port_opened_unbound => state.ports.items[state.ports.len - 1].state = .open,
        // A port the computer reports it listens on is opened, though no pre-grant covers it.
        .port_opened_by_a_report => {
            const computer = state.computers.items[0].id;
            state.ports.appendAssumeCapacity(.{
                .id = ids.make(ids.PortId, state.next.port),
                .computer = computer,
                .guest_port = 3000,
                .host_port = limits.host_port_first,
                .kind = .forward,
                .state = .opening,
                .expires_awake_ns = 0,
                .granted_by = .pre_grant,
            });
            state.next.port += 1;
        },
        // A port the computer reports it listens on is opened as yours, with no call of yours.
        .port_of_yours_opened_by_a_report => {
            const computer = state.computers.items[0].id;
            state.ports.appendAssumeCapacity(.{
                .id = ids.make(ids.PortId, state.next.port),
                .computer = computer,
                .guest_port = 3000,
                .host_port = limits.host_port_first,
                .kind = .forward,
                .state = .opening,
                .expires_awake_ns = 0,
                .granted_by = .you,
            });
            state.next.port += 1;
        },
        // The port your Mac just refused as busy is where the search for a free one starts.
        .busy_host_port_given_again => state.host_port_from = b.before.host_port_from,
        .close_never_reaches_the_helper, .forward_never_answered, .open_never_reaches_the_helper, .core_realise_uncovered => {},
        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => {},
        .malformed_input_let_through, .malformed_input_refused_as_another, .refused_input_changed_the_state => {},
        .view_differs_from_the_state, .driver_never_answers, .clock_stands_still => {},
        .client_stops_reading, .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => {},
        .core_history_not_checked, .core_replay_drops_last_slot => {},
        .clock_never_read, .policy_never_answered, .bind_never_answered, .checkpoint_never_answered, .checkpoint_driver_fails => {},
        .import_never_answered, .import_driver_fails => {},
    }
}

/// What the scripted histories import: a folder of your Mac into the computer's home.
fn testSpec() api.ImportSpec {
    return .{
        .source = api.Path.init("/Users/me/app") catch unreachable,
        .dest = api.GuestPath.init("app") catch unreachable,
        .include_ignored = false,
        .include_env = false,
        .https_remotes = false,
    };
}

/// Makes `reply` the answer to the call that is the last input of `b`, the way a core that gave
/// it would: the reply, what the call's session keeps of it, and the failure `call_refused`
/// tells. Nothing but the answer itself is then wrong.
pub fn answerAs(b: *Bench, reply: api.Reply) void {
    b.out.answer = .{ .reply = reply };
    for (b.state.sessions.slice()) |*session| {
        if (session.id != b.session) continue;
        if (session.last) |*last| last.reply = reply;
    }
    const code = refusalOf(&reply) orelse return;
    const range = b.out.events orelse return;
    var seq = range.first;
    while (seq <= range.last) : (seq += 1) {
        const slot = &b.state.ring.slots[@intCast(seq % core.events.capacity)];
        switch (slot.event) {
            .call_refused => |*e| e.code = code,
            .session_registered, .session_evicted, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => {},
            .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
            .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed => {},
            .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
        }
    }
}

/// Where a fault is planted.
pub const Where = enum {
    /// In one transition of the core, by `plant`.
    transition,
    /// In the loop around the core: the simulator's world plants it.
    loop,
    /// In the core itself, when compiling (`core.Planted`).
    core,
};

pub fn plantedIn(fault: Planted) Where {
    return switch (fault) {
        .counter_went_back, .event_skipped, .silent_change, .request_left_unanswered, .repeat_changed_the_state => .transition,
        .another_session_evicted, .refused_call_changed_a_computer, .operation_vanished => .transition,
        .control_left_its_computer_in_place, .computer_removed, .checkpoint_names_another_parent => .transition,
        .port_of_a_dropped_computer_stays, .attachment_of_a_deleted_secret_stays, .link_resolved_and_still_pending => .transition,
        .port_changed_its_number, .failure_of_another_layer => .transition,
        .refused_as_under_way_on_an_idle_computer, .unchanged_answered_to_a_change, .deleted_secret_left_behind => .transition,
        .failed_checkpoint_forgotten, .second_computer_refused => .transition,
        .narrowing_undone => .transition,
        .stale_exit_heard => .transition,
        .held_request_lost => .transition,
        .dead_helper_shown_running => .transition,
        .holder_left_out_of_delete, .deleting_secret_still_attached => .transition,
        .dead_helper_running_after_its_operation => .transition,
        .pause_seen_shown_running, .pause_lands_under_an_operation, .pause_cause_forgotten => .transition,
        .swap_before_save => .transition,
        .restored_elsewhere => .transition,
        .fork_of_a_source_being_restored => .transition,
        .grandchild_of_a_fork_being_made => .transition,
        .fork_of_an_open_computer_starts_open, .fork_of_a_closed_computer_starts_limited => .transition,
        .failed_checkpoint_read_back => .transition,
        .part_staged_twice => .transition,
        .import_started_unasked, .import_recorded_twice, .stop_taken_while_importing => .transition,
        .fork_takes_its_source_grant, .revoke_counted_in_force_unapplied => .transition,
        .port_opened_unbound, .port_opened_by_a_report, .port_of_yours_opened_by_a_report, .busy_host_port_given_again => .transition,
        .close_never_reaches_the_helper, .forward_never_answered, .open_never_reaches_the_helper => .loop,
        .core_realise_uncovered => .core,

        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => .loop,
        .malformed_input_let_through, .malformed_input_refused_as_another, .refused_input_changed_the_state => .loop,
        .view_differs_from_the_state, .driver_never_answers, .clock_stands_still, .client_stops_reading => .loop,
        .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => .core,
        .core_history_not_checked, .core_replay_drops_last_slot => .core,
        .clock_never_read, .policy_never_answered, .bind_never_answered, .checkpoint_never_answered, .checkpoint_driver_fails => .loop,
        .import_never_answered, .import_driver_fails => .loop,
    };
}

/// Whether `fault` is planted in a transition, by `plant`.
pub fn plantedInTransition(fault: Planted) bool {
    return switch (plantedIn(fault)) {
        .transition => true,
        .loop, .core => false,
    };
}

/// Runs a short history on `b` whose last input is the transition `fault` is planted in.
pub fn reachFor(fault: Planted, b: *Bench) Bench.Error!void {
    const name = api.ComputerName.init("main") catch |err| switch (err) {
        error.TooLong => return error.InvalidInput,
    };
    const nowhere = ids.make(ids.ComputerId, 99);
    switch (fault) {
        .counter_went_back => {
            try b.tick(1000);
            try b.tick(2000);
        },
        .event_skipped => try b.apply(&.{ .register = .{ .origin = .host } }),
        .silent_change => try b.apply(&.{ .driver = .{ .effect = ids.make(ids.EffectId, 7), .op = ids.make(ids.OperationId, 7), .outcome = .ok } }),
        .request_left_unanswered, .failure_of_another_layer => _ = try b.call(.{ .computers_start = .{ .computer = nowhere } }),
        .repeat_changed_the_state => {
            const again: input.Call = .{ .computers_start = .{ .computer = nowhere } };
            _ = try b.call(again);
            try b.apply(&b.request(b.number, &again));
        },
        .another_session_evicted => for (0..limits.sessions) |_| try b.apply(&.{ .register = .{ .origin = .host } }),
        .refused_call_changed_a_computer, .operation_vanished => {
            _ = try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } });
            _ = try b.call(.{ .computers_start = .{ .computer = nowhere } });
        },
        .control_left_its_computer_in_place => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
        },
        .computer_removed => {
            _ = try setUp(b, name);
            try b.tick(1000);
        },
        .checkpoint_names_another_parent => {
            const computer = try setUp(b, name);
            for (0..2) |_| {
                _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
                try b.drive(.ok);
            }
        },
        .port_of_a_dropped_computer_stays => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
            try b.drive(.ok);
            const fork_name = api.ComputerName.init("fork") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = ids.make(ids.CheckpointId, 1), .name = fork_name } });
            const fork = b.state.computers.items[1].id;
            try b.drive(.ok);
            // The fork ran with a callback port, was stopped, and is dropped: its save, then its drop.
            _ = try b.call(.{ .computers_start = .{ .computer = fork } });
            try b.drive(.ok);
            const cb_url = api.Url.init("https://example.com/auth?redirect_uri=http://127.0.0.1:3000/cb") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            try b.observe(.{ .link_requested = .{ .computer = fork, .helper_gen = 1, .url = cb_url } });
            _ = try b.call(.{ .links_approve = .{ .link = b.state.links.items[0].id } });
            try b.drive(.ok);
            try b.drive(.ok);
            // The stop closes the open callback port by an operation of its own: the close, then
            // the stop.
            _ = try b.call(.{ .computers_stop = .{ .computer = fork } });
            try b.drive(.ok);
            try b.drive(.ok);
            _ = try b.call(.{ .computers_drop = .{ .computer = fork } });
            try b.drive(.ok);
            try b.drive(.ok);
        },
        .attachment_of_a_deleted_secret_stays, .deleted_secret_left_behind => {
            const computer = try setUp(b, name);
            var hosts: api.SecretHosts = .{};
            hosts.appendAssumeCapacity(api.Host.init("pypi.org") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            });
            const secret_name = api.SecretName.init("token") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .secrets_add = .{ .name = secret_name, .allowed_hosts = hosts, .value_digest = @splat(0) } });
            const secret = b.state.secrets.items[0].id;
            const env_var = api.EnvVar.init("TOKEN") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = env_var } });
            try b.drive(.ok);
            _ = try b.call(.{ .secrets_delete = .{ .secret = secret } });
            try b.drive(.ok);
        },
        .link_resolved_and_still_pending => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            const url = api.Url.init("https://example.com/auth") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            try b.observe(.{ .link_requested = .{ .computer = computer, .helper_gen = 1, .url = url } });
            _ = try b.call(.{ .links_deny = .{ .link = b.state.links.items[0].id } });
        },
        .port_changed_its_number => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            const cb_url = api.Url.init("https://example.com/auth?redirect_uri=http://127.0.0.1:3000/cb") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            try b.observe(.{ .link_requested = .{ .computer = computer, .helper_gen = 1, .url = cb_url } });
            _ = try b.call(.{ .links_approve = .{ .link = b.state.links.items[0].id } });
            try b.drive(.ok);
            try b.drive(.ok);
        },
        // A stop of a computer that is stopped: the table refuses it.
        .refused_as_under_way_on_an_idle_computer => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_stop = .{ .computer = computer } });
        },
        .unchanged_answered_to_a_change => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .network_set_mode = .{ .computer = computer, .mode = .open } });
        },
        // The first checkpoint of the computer fails, its second and its third are made, its fourth
        // fails.
        .failed_checkpoint_forgotten => {
            const computer = try setUp(b, name);
            for ([_]core.effects.DriverOutcome{ .{ .failed = .disk_too_small }, .ok, .ok, .{ .failed = .disk_too_small } }) |outcome| {
                _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
                try b.drive(outcome);
            }
        },
        // A second computer set up beside the first, under a name of its own.
        .second_computer_refused => {
            _ = try setUp(b, name);
            const second = api.ComputerName.init("second") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .computers_setup = .{ .name = second, .network_mode = .limited } });
        },
        .narrowing_undone => {
            const computer = try setUp(b, name);
            const host = api.Host.init("pypi.org") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .network_allow_host = .{ .computer = computer, .host = host } });
            try b.drive(.ok);
            _ = try b.call(.{ .network_revoke_host = .{ .computer = computer, .host = host } });
        },
        // An exit of the helper before the one a start launched.
        .stale_exit_heard, .dead_helper_shown_running => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            const gen: u32 = if (fault == .stale_exit_heard) 0 else 1;
            try b.observe(.{ .computer_exited = .{ .computer = computer, .helper_gen = gen } });
        },
        // A request the helper a start launched holds for your answer.
        .held_request_lost => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            try b.observe(.{ .held = heldOf(computer, api.Host.init("pypi.org") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            }) });
        },
        .pause_seen_shown_running, .pause_lands_under_an_operation, .pause_cause_forgotten => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            // A checkpoint holds a computer that runs.
            if (fault == .pause_lands_under_an_operation) _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
            try b.observe(.{ .computer_paused = .{ .computer = computer, .helper_gen = 1, .cause = .disk_full } });
            if (fault == .pause_cause_forgotten) try b.observe(.{ .computer_paused = .{ .computer = computer, .helper_gen = 1, .cause = null } });
        },
        .dead_helper_running_after_its_operation => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
            try b.observe(.{ .computer_exited = .{ .computer = computer, .helper_gen = 1 } });
            try b.drive(.ok);
        },
        .holder_left_out_of_delete, .deleting_secret_still_attached => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            const secret = try reachSecret(b);
            const env = api.EnvVar.init("TOKEN") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = env } });
            try b.drive(.ok);
            _ = try b.call(.{ .secrets_delete = .{ .secret = secret } });
        },
        .swap_before_save, .restored_elsewhere => {
            const computer = try setUp(b, name);
            const first = try reachCheckpoint(b, computer);
            _ = try reachCheckpoint(b, computer);
            _ = try b.call(.{ .checkpoints_restore = .{ .computer = computer, .checkpoint = first } });
            if (fault == .restored_elsewhere) {
                try b.drive(.ok);
                try b.drive(.ok);
            }
        },
        .fork_of_a_source_being_restored, .grandchild_of_a_fork_being_made => {
            const computer = try setUp(b, name);
            const checkpoint = try reachCheckpoint(b, computer);
            const fork_name = api.ComputerName.init("fork") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            const grand = api.ComputerName.init("grand") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            if (fault == .fork_of_a_source_being_restored) {
                _ = try b.call(.{ .checkpoints_restore = .{ .computer = computer, .checkpoint = checkpoint } });
                _ = try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = fork_name } });
            } else {
                _ = try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = fork_name } });
                const fork = b.state.computers.items[b.state.computers.len - 1].id;
                _ = try b.call(.{ .checkpoints_fork = .{ .computer = fork, .checkpoint = checkpoint, .name = grand } });
            }
        },
        .failed_checkpoint_read_back => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
            try b.drive(.{ .failed = .disk_too_small });
        },
        // The first of two parts of an install.
        .part_staged_twice => {
            const computer = try setUp(b, name);
            try b.apply(&testPart(computer, 0, 2));
        },
        // A checkpoint of a computer that runs.
        .import_started_unasked => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
        },
        // An import into a computer that runs, done.
        .import_recorded_twice => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            _ = try b.call(.{ .computers_import = .{ .computer = computer, .spec = testSpec() } });
            try b.drive(.ok);
        },
        // A stop of a computer an import holds.
        .stop_taken_while_importing => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            _ = try b.call(.{ .computers_import = .{ .computer = computer, .spec = testSpec() } });
            _ = try b.call(.{ .computers_stop = .{ .computer = computer } });
        },
        // A computer opened with a rule that denies a host, or closed, then a fork of it.
        .fork_of_an_open_computer_starts_open, .fork_of_a_closed_computer_starts_limited => {
            const computer = try setUp(b, name);
            const mode: api.NetworkMode = if (fault == .fork_of_an_open_computer_starts_open) .open else .closed;
            _ = try reachAccepted(try b.call(.{ .network_set_mode = .{ .computer = computer, .mode = mode } }));
            try b.drive(.ok);
            _ = try reachAccepted(try b.call(.{ .network_add_rule = .{ .computer = computer, .rule = try reachDeny() } }));
            try b.drive(.ok);
            const checkpoint = try reachCheckpoint(b, computer);
            const fork_name = api.ComputerName.init("fork") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try reachAccepted(try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = fork_name } }));
        },
        // A service granted to the computer, then a fork of it.
        .fork_takes_its_source_grant => {
            const computer = try setUp(b, name);
            _ = try reachAccepted(try b.call(.{ .network_grant_service = .{ .computer = computer, .port = 11434, .name = try reachServiceName() } }));
            try b.drive(.ok);
            const checkpoint = try reachCheckpoint(b, computer);
            const fork_name = api.ComputerName.init("fork") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try reachAccepted(try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = fork_name } }));
        },
        // A service granted to the running computer, then revoked.
        .revoke_counted_in_force_unapplied => {
            const computer = try setUp(b, name);
            _ = try reachAccepted(try b.call(.{ .computers_start = .{ .computer = computer } }));
            try b.drive(.ok);
            _ = try reachAccepted(try b.call(.{ .network_grant_service = .{ .computer = computer, .port = 11434, .name = try reachServiceName() } }));
            try b.drive(.ok);
            _ = try reachAccepted(try b.call(.{ .network_revoke_service = .{ .computer = computer, .port = 11434 } }));
        },
        .port_opened_unbound => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            _ = try b.call(.{ .ports_open = .{ .computer = computer, .guest_port = 3000, .kind = .forward } });
        },
        .port_opened_by_a_report, .port_of_yours_opened_by_a_report => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            var seen: input.ListenersSeen = .{ .computer = computer, .helper_gen = 1, .listeners = .{} };
            seen.listeners.appendAssumeCapacity(.{ .port = 3000, .loopback_only = true });
            try b.apply(&.{ .observation = .{ .listeners_seen = seen } });
        },
        // Your Mac refuses the port your forward was given: another program holds it.
        .busy_host_port_given_again => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            _ = try b.call(.{ .ports_open = .{ .computer = computer, .guest_port = 3000, .kind = .forward } });
            try b.drive(.{ .failed = .port_busy });
        },
        .close_never_reaches_the_helper, .forward_never_answered, .open_never_reaches_the_helper, .core_realise_uncovered => {},
        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => {},
        .malformed_input_let_through, .malformed_input_refused_as_another, .refused_input_changed_the_state => {},
        .view_differs_from_the_state, .driver_never_answers, .clock_stands_still => {},
        .client_stops_reading, .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => {},
        .core_history_not_checked, .core_replay_drops_last_slot => {},
        .clock_never_read, .policy_never_answered, .bind_never_answered, .checkpoint_never_answered, .checkpoint_driver_fails => {},
        .import_never_answered, .import_driver_fails => {},
    }
}

// ---------------------------------------------------------------------------------------------
// Ports reached from your Mac (`ports-reached-from-your-mac`)
// ---------------------------------------------------------------------------------------------

fn coveredIn(grants: []const api.PortRange, computer: ids.ComputerId, port: u16) bool {
    for (grants) |g| {
        if (g.computer == computer and g.first <= port and port <= g.last) return true;
    }
    return false;
}

/// `report_alone_opens_nothing`: every port an input adds or tells opening is yours from
/// `ports.open`, a link's from its approval, or one a pre-grant of the state covers on a port
/// its computer reports, not passed over (`NoGrantFromReport`). Whatever it claims, a port a
/// report opens is held to the last.
fn reportAloneOpensNothing(t: *const Transition, its_case: *bool) ?[]const u8 {
    switch (t.input.*) {
        .observation => |*o| switch (o.*) {
            .listeners_seen => its_case.* = true,
            .link_requested, .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .computer_paused => {},
        },
        .register, .request, .driver, .clock, .extension_part => {},
    }
    const call: ?*const input.Call = if (requestOf(t)) |r| &r.call else null;
    var it = eventsOf(t);
    while (it.next()) |record| switch (record.event) {
        .port_opening => |*row| {
            its_case.* = true;
            if (openedWithoutCause(t, call, row)) |detail| return detail;
        },
        .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
        .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host => {},
        .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_state, .port_closed => {},
        .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed => {},
        .listeners_changed, .port_granted, .port_revoked, .files_imported, .service_granted, .service_revoked => {},
    };
    for (t.after.ports.constSlice()) |*p| {
        if (rowOf(&t.before.ports, p.id) != null) continue;
        its_case.* = true;
        if (openedWithoutCause(t, call, p)) |detail| return detail;
    }
    return null;
}

/// Whether the input ended the close of the port that held `p`'s place, which the link of `p` you had
/// approved waited for.
fn madeRoomFor(t: *const Transition, p: *const api.PortRow) bool {
    for (t.before.operations.constSlice()) |*op| switch (op.work) {
        .close_port => |*w| {
            const link = rowOf(&t.before.links, w.then orelse continue) orelse continue;
            const was = rowOf(&t.before.ports, w.port) orelse continue;
            if (link.computer != p.computer or link.callback_port != p.guest_port) continue;
            if (was.computer == p.computer and was.guest_port == p.guest_port and rowOf(&t.after.operations, op.id) == null) return true;
        },
        else => {},
    };
    return false;
}

/// What is wrong with the port `p` that `t`'s input opened, when its input is not what opens a
/// port of its kind.
fn openedWithoutCause(t: *const Transition, call: ?*const input.Call, p: *const api.PortRow) ?[]const u8 {
    switch (p.granted_by) {
        .you => return if (call != null and call.?.* == .ports_open) null else "a port of yours was opened by another input than `ports.open`",
        .link => return if ((call != null and call.?.* == .links_approve) or madeRoomFor(t, p)) null else "a link's port was opened by another input than its approval, or the end of the close it waited for",
        .pre_grant => {},
    }
    if (!coveredIn(t.after.port_grants.constSlice(), p.computer, p.guest_port)) return "a port was opened that no pre-grant covers";
    var reported = false;
    for (t.after.listeners.constSlice()) |*l| {
        if (l.computer == p.computer and l.port == p.guest_port and !l.passed) reported = true;
    }
    if (!reported) return "a pre-grant opened a port its computer does not report, or that was passed over";
    if (p.kind != .forward) return "a pre-grant opened something else than a forward";
    return null;
}

/// `busy_host_port_passed`: the search for a free port of your Mac moves just past a given port
/// refused as busy, and on nothing else.
fn busyHostPortPassed(t: *const Transition, its_case: *bool) ?[]const u8 {
    if (busyHostPort(t) != null) its_case.* = true;
    if (t.after.host_port_from != hostPortFromAfter(t)) {
        return if (its_case.*) "a port of your Mac refused as busy is where the search for a free one starts again" else "the search for a free port of your Mac moved, and no port was refused as busy";
    }
    return null;
}

/// Whether the operation `op`'s effect is the one `result` answers.
fn answeredBy(op: *const Operation, result: core.effects.DriverResult) bool {
    return op.effect == result.effect and op.id == result.op;
}

/// `port_opens_only_when_bound`: a port shows open only on the done of its open, or the failure
/// of a close you asked for of it (`OpenIsWanted`).
fn portOpensOnlyWhenBound(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.ports.constSlice()) |*p| {
        switch (p.state) {
            .open => {},
            .opening, .closing => continue,
        }
        if (rowOf(&t.before.ports, p.id)) |was| switch (was.state) {
            .open => continue,
            .opening, .closing => {},
        };
        its_case.* = true;
        const result = resultOf(t) orelse return "a port shows open, and no driver answered";
        const op = answeredOperation(t) orelse return "a port shows open, and no operation was answered";
        if (!answeredBy(op, result)) return "a port shows open, and the answer was another operation's";
        switch (op.work) {
            .open_port => |*w| if (w.port.port != p.id or result.outcome != .ok) return "a port shows open, and its open was not done",
            .bind_callback => |*w| if (w.port.port != p.id or result.outcome != .ok) return "a port shows open, and its bind was not done",
            .close_port => |w| {
                if (w.port != p.id or result.outcome == .ok) return "a port shows open, and its close was done";
                if (w.must) return "a port shows open again after a close that must hold failed";
            },
            else => return "a port shows open, and the operation answered neither opens nor closes it",
        }
    }
    return null;
}

/// A port a computer's helper binds, as the world's drivers answered: the computer, the
/// generation of the helper that bound it, the port's id and its port of your Mac.
pub const Binding = struct { computer: ids.ComputerId, helper_gen: u32, port: ids.PortId, host_port: u16 };

/// `no_binding_without_a_row`: a binding of the helper that runs in a computer whose run may go
/// on is a row of the state with its port of your Mac. `live_gen` is the generation the world's
/// drivers launched and that runs.
pub fn bindingWithoutRow(state: *const State, b: *const Binding, live_gen: ?u32) ?[]const u8 {
    const gen = live_gen orelse return null;
    if (gen != b.helper_gen) return null;
    const c = rowOf(&state.computers, b.computer) orelse return null;
    if (!mayRun(c.state) or c.helper_gen != gen) return null;
    const p = rowOf(&state.ports, b.port) orelse return "a helper holds a port the engine has no row for";
    if (p.host_port != b.host_port or p.computer != b.computer) return "a helper holds a port at another port of your Mac than its row's";
    return null;
}

/// `covered_listener_opens`, once every driver answered done: every listener of a running
/// computer a pre-grant covers, not passed over, has an open port, unless a table is full.
pub fn listenersOpened(state: *const State) ?[]const u8 {
    // Every port a pre-grant opened is open by now, or gone with its run.
    for (state.ports.constSlice()) |*p| {
        if (p.granted_by == .pre_grant and p.state != .open) return "a port a pre-grant opened is not open once every driver answered";
    }
    if (state.ports.isFull() or state.operations.isFull()) return null;
    for (state.listeners.constSlice()) |*l| {
        if (l.passed or !coveredIn(state.port_grants.constSlice(), l.computer, l.port)) continue;
        const c = rowOf(&state.computers, l.computer) orelse continue;
        switch (c.state) {
            .running => {},
            else => continue,
        }
        var mine: usize = 0;
        var open = false;
        for (state.ports.constSlice()) |*p| {
            if (p.computer != l.computer) continue;
            mine += 1;
            if (p.guest_port == l.port and p.state == .open) open = true;
        }
        if (!open and mine < limits.ports_per_computer) return "a pre-granted listener of a running computer has no open port";
    }
    return null;
}

/// Sets a computer up and lets its driver finish: it is stopped. It is the first computer.
/// The reply of a call `reachFor` needs accepted; a refusal is invalid input.
fn reachAccepted(reply: api.Reply) Bench.Error!api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => error.InvalidInput,
    };
}

/// The label of the service `reachFor` grants.
fn reachServiceName() Bench.Error!api.ServiceName {
    return api.ServiceName.init("ollama") catch |err| switch (err) {
        error.TooLong => return error.InvalidInput,
    };
}

/// A rule that denies a host, for `reachFor`.
fn reachDeny() Bench.Error!api.Rule {
    return .{
        .id = api.RuleId.init("no-pastebin") catch return error.InvalidInput,
        .action = .deny,
        .host = api.Host.init("pastebin.com") catch return error.InvalidInput,
        .method = .{},
        .path = .{},
        .reason = .{},
    };
}

/// Takes a checkpoint of `computer` and lets its driver make it, for `reachFor`.
fn reachCheckpoint(b: *Bench, computer: ids.ComputerId) Bench.Error!ids.CheckpointId {
    const made = try reachAccepted(try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } }));
    try b.drive(.ok);
    return made.checkpoint.checkpoint;
}

/// Adds a secret that one host may be sent, for `reachFor`.
fn reachSecret(b: *Bench) Bench.Error!ids.SecretId {
    var hosts: api.SecretHosts = .{};
    hosts.appendAssumeCapacity(api.Host.init("pypi.org") catch return error.InvalidInput);
    const name = api.SecretName.init("token") catch return error.InvalidInput;
    const added = try reachAccepted(try b.call(.{ .secrets_add = .{ .name = name, .allowed_hosts = hosts, .value_digest = @splat(0) } }));
    return added.secret.secret;
}

/// Part `index` of `total` of an install of the test's extension on `computer`: its host, then
/// its rule, which holds every tool on it.
fn testPart(computer: ids.ComputerId, index: u16, total: u16) input.Body {
    const id = api.ExtensionId.init("acme") catch api.ExtensionId{};
    const host = api.Host.init("api.acme.dev") catch api.Host{};
    const item: input.ExtensionItem = if (index == 0) .{ .host = host } else .{ .rule = .{
        .id = api.RuleId.init("acme-tools") catch .{},
        .action = .hold,
        .host = host,
        .method = .{},
        .path = .{},
        .reason = api.RuleReason.init("Allow its tools?") catch .{},
        .tool = .any,
        .extension = id,
    } };
    return .{ .extension_part = .{ .computer = computer, .id = id, .digest = @splat(4), .index = index, .total = total, .item = item } };
}

fn setUp(b: *Bench, name: api.ComputerName) Bench.Error!ids.ComputerId {
    _ = try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } });
    try b.drive(.ok);
    return b.state.computers.items[0].id;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const Bench = @import("bench.zig").Bench;
const testing = std.testing;

test "every fault planted in a transition is caught by its law, and the same transition holds without it" {
    var caught: usize = 0;
    for (std.enums.values(Planted)) |fault| {
        if (!plantedInTransition(fault)) continue;
        var b = try Bench.init(testing.allocator);
        defer b.deinit();
        try reachFor(fault, &b);
        if (b.check()) |violation| {
            std.debug.print("before {s} is planted: {s}: {s}\n", .{ @tagName(fault), @tagName(violation.law), violation.detail });
            return error.TestUnexpectedResult;
        }
        plant(fault, &b);
        if (holds(caughtBy(fault), &b.transition()) == null) {
            std.debug.print("planted {s}: not caught by {s}\n", .{ @tagName(fault), @tagName(caughtBy(fault)) });
            return error.TestUnexpectedResult;
        }
        // The whole list catches it too, whichever law reads it first.
        try testing.expect(b.check() != null);
        caught += 1;
    }
    try testing.expectEqual(@as(usize, 48), caught);
}

test "a port of your Mac refused as busy moves the next open to another, and every law holds" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    const computer = try setUp(&b, try api.ComputerName.init("main"));
    _ = try b.call(.{ .computers_start = .{ .computer = computer } });
    try b.drive(.ok);
    const open: input.Call = .{ .ports_open = .{ .computer = computer, .guest_port = 3000, .kind = .forward } };
    _ = try b.call(open);
    try testing.expectEqual(limits.host_port_first, b.state.ports.items[0].host_port);
    try b.drive(.{ .failed = .port_busy });
    try testing.expect(b.check() == null);
    try testing.expectEqual(@as(u64, 1), b.ran.get(.busy_host_port_passed));
    _ = try b.call(open);
    try testing.expect(b.check() == null);
    try testing.expectEqual(limits.host_port_first + 1, b.state.ports.items[0].host_port);
}

test "a yes to a sign-in closes the forward a pre-grant opened at its port and then binds, or binds nothing where another took the port of your Mac, and every law holds" {
    const Way = enum { bound, taken_meanwhile, taken_before, opened_by_you };
    for (std.enums.values(Way)) |way| {
        errdefer std.debug.print("way {t}\n", .{way});
        var b = try Bench.init(testing.allocator);
        defer b.deinit();
        const every_law = struct {
            fn hold(bench: *Bench) !void {
                const violation = bench.check() orelse return;
                std.debug.print("{t}: {s}\n", .{ violation.law, violation.detail });
                return error.TestUnexpectedResult;
            }
        }.hold;
        const callback_url = "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb";
        var both: [2]ids.ComputerId = undefined;
        for (&both, [_][]const u8{ "main", "other" }, 0..) |*computer, name, i| {
            _ = try b.call(.{ .computers_setup = .{ .name = try api.ComputerName.init(name), .network_mode = .limited } });
            try b.drive(.ok);
            computer.* = b.state.computers.items[i].id;
            _ = try b.call(.{ .computers_start = .{ .computer = computer.* } });
            try b.drive(.ok);
        }
        if (way == .opened_by_you) {
            _ = try b.call(.{ .ports_open = .{ .computer = both[0], .guest_port = 8085, .kind = .forward } });
        } else {
            _ = try b.call(.{ .ports_grant = .{ .computer = both[0], .first = 8080, .last = 8090 } });
            var seen: input.ListenersSeen = .{ .computer = both[0], .helper_gen = 1, .listeners = .{} };
            seen.listeners.appendAssumeCapacity(.{ .port = 8085, .loopback_only = true });
            try b.observe(.{ .listeners_seen = seen });
        }
        try b.drive(.ok);
        for (both) |computer| {
            try b.observe(.{ .link_requested = .{ .computer = computer, .helper_gen = 1, .url = try api.Url.init(callback_url) } });
            try every_law(&b);
        }
        const mine = b.state.links.items[0].id;
        const theirs = b.state.links.items[1].id;
        if (way == .taken_before) {
            _ = try b.call(.{ .links_approve = .{ .link = theirs } });
            try every_law(&b);
        }
        const said = try b.call(.{ .links_approve = .{ .link = mine } });
        try every_law(&b);
        switch (way) {
            .taken_before, .opened_by_you => {
                try testing.expectEqual(api.ErrorCode.port_busy, said.refused);
                continue;
            },
            .bound, .taken_meanwhile => _ = try reachAccepted(said),
        }
        const close = b.state.operations.items[0].effectRow();
        if (way == .taken_meanwhile) {
            _ = try b.call(.{ .links_approve = .{ .link = theirs } });
            try every_law(&b);
        }
        try b.apply(&.{ .driver = .{ .effect = close.id, .op = close.op, .outcome = .ok } });
        try every_law(&b);
        try testing.expectEqual(@as(usize, 1), b.state.ports.len);
        try testing.expectEqual(if (way == .bound) both[0] else both[1], b.state.ports.items[0].computer);
        try testing.expectEqual(api.PortKind.oneshot_callback, b.state.ports.items[0].kind);
    }
}

test "a new request takes the place of the oldest Allow once no request used, which is taken back at the helper, and every law holds" {
    for ([_]bool{ false, true }) |unused_long| {
        errdefer std.debug.print("unused long {}\n", .{unused_long});
        var b = try Bench.init(testing.allocator);
        defer b.deinit();
        _ = try b.call(.{ .computers_setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } });
        try b.drive(.ok);
        const computer = b.state.computers.items[0].id;
        _ = try b.call(.{ .computers_start = .{ .computer = computer } });
        try b.drive(.ok);
        for (0..limits.ask_lines_per_computer + 1) |i| {
            const newest = i == limits.ask_lines_per_computer;
            if (newest and unused_long) try b.tick(b.state.awake_ns + limits.ask_yes_unused_ns);
            var name_buf: [32]u8 = undefined;
            var held = heldOf(computer, try api.Host.init(try std.fmt.bufPrint(&name_buf, "host-{d}.example.com", .{i})));
            held.fingerprint = @splat(@intCast(i + 1));
            try b.observe(.{ .held = held });
            if (b.check()) |violation| {
                std.debug.print("{t}: {s}\n", .{ violation.law, violation.detail });
                return error.TestUnexpectedResult;
            }
            if (newest) break;
            try b.tick(b.state.awake_ns + b.state.ask_gather_ns);
            const line = b.state.ask_lines.items[i];
            _ = try b.call(.{ .network_answer_ask = .{ .computer = computer, .fingerprint = line.fingerprint, .line = line.line, .action = .allow_once, .revision = b.state.computers.items[0].ask_revision } });
            try b.drive(.ok);
        }
        try testing.expectEqual(@as(usize, limits.ask_lines_per_computer), b.state.ask_lines.len);
        try testing.expectEqual(@as(usize, @intFromBool(unused_long)), b.state.operations.len);
        try testing.expectEqual(@as(u8, if (unused_long) 2 else 1), b.state.ask_lines.items[0].fingerprint[0]);
    }
}

test "a tick that expires all the links it may also ends a waiting bind, whose link expires with it, and every law holds" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    const count = limits.link_expiries_per_tick + 1;
    var computer: ids.ComputerId = undefined;
    for (0..count) |i| {
        if (i % limits.links_per_computer == 0) {
            var name_buf: [16]u8 = undefined;
            const name = try api.ComputerName.init(try std.fmt.bufPrint(&name_buf, "box-{d}", .{i}));
            _ = try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } });
            try b.drive(.ok);
            computer = b.state.computers.items[b.state.computers.len - 1].id;
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
        }
        // The last link, past those the tick expires by itself, names a port to bind.
        var url_buf: [96]u8 = undefined;
        const url = if (i + 1 < count) try std.fmt.bufPrint(&url_buf, "https://example.com/{d}", .{i}) else "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb";
        try b.observe(.{ .link_requested = .{ .computer = computer, .helper_gen = 1, .url = try api.Url.init(url) } });
        try testing.expect(b.check() == null);
    }
    const last = b.state.links.items[count - 1].id;
    _ = try b.call(.{ .links_approve = .{ .link = last } });
    try b.drive(.{ .failed = .port_busy });
    try testing.expect(b.check() == null);
    try testing.expectEqual(@as(u16, 1), b.state.operations.len);
    try b.tick(limits.link_ttl_ns);
    try testing.expectEqual(@as(u16, 0), b.state.links.len);
    if (b.check()) |violation| {
        std.debug.print("{t}: {s}\n", .{ violation.law, violation.detail });
        return error.TestUnexpectedResult;
    }
}

test "every law read from one transition has its own planted fault" {
    for (transition_laws) |entry| {
        var planted: usize = 0;
        for (std.enums.values(Planted)) |fault| {
            if (caughtBy(fault) == entry.law and plantedInTransition(fault)) planted += 1;
        }
        try testing.expect(planted > 0);
    }
}

test "each liveness law has a number of its own" {
    try testing.expect(bounds.drain_answers > 0 and bounds.expiry_ticks > 1 and bounds.follow_reads > 2);
    for (std.enums.values(Law)) |law| try testing.expect(registry.get(law).says.len > 0);
}

const WorkKind = std.meta.Tag(core.Work);
const CallKind = std.meta.Tag(input.Call);

fn acceptedOf(reply: api.Reply) !api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => error.TestUnexpectedResult,
    };
}

/// Takes a checkpoint of `computer` and lets its driver make it.
fn checkpointOf(b: *Bench, computer: ids.ComputerId) !ids.CheckpointId {
    const made = try acceptedOf(try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } }));
    try b.drive(.ok);
    return made.checkpoint.checkpoint;
}

/// Adds a secret that one host may be sent.
fn secretOf(b: *Bench) !ids.SecretId {
    var hosts: api.SecretHosts = .{};
    hosts.appendAssumeCapacity(try api.Host.init("pypi.org"));
    const added = try acceptedOf(try b.call(.{ .secrets_add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value_digest = @splat(0) } }));
    return added.secret.secret;
}

/// A link a computer asks to open, with a callback or without. A computer that does not run is
/// started first: only one that runs asks.
fn linkOf(b: *Bench, computer: ids.ComputerId, callback_port: ?u16) !ids.LinkId {
    const row = rowOf(&b.state.computers, computer) orelse return error.TestUnexpectedResult;
    if (row.state == .stopped) {
        _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
        try b.drive(.ok);
    }
    const helper_gen = (rowOf(&b.state.computers, computer) orelse return error.TestUnexpectedResult).helper_gen;
    var buf: [128]u8 = undefined;
    const url = if (callback_port) |port|
        try std.fmt.bufPrint(&buf, "https://example.com/auth?redirect_uri=http://localhost:{d}/cb", .{port})
    else
        "https://example.com/auth";
    try b.observe(.{ .link_requested = .{ .computer = computer, .helper_gen = helper_gen, .url = try api.Url.init(url) } });
    return b.state.links.items[b.state.links.len - 1].id;
}

/// Runs a short history on `b` whose last input starts an operation of `work`. The computer set up
/// first is the one it works on. A work added to the core does not compile until it has its
/// history here.
/// A computer set up and started: a port forwards only into a computer that runs.
fn running(b: *Bench, name: api.ComputerName) !ids.ComputerId {
    const computer = try setUp(b, name);
    _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
    try b.drive(.ok);
    return computer;
}

/// A request to `host` the first helper of `computer` holds for your answer.
fn heldOf(computer: ids.ComputerId, host: api.Host) input.Held {
    return .{
        .computer = computer,
        .helper_gen = 1,
        .fingerprint = @splat(7),
        .host = host,
        .port = 0,
        .method = .{},
        .path = .{},
        .body_sha256 = null,
        .rule_version = 0,
    };
}

/// An install or an enable of the test's extension on `computer`, of `total` parts.
fn testInstall(computer: ids.ComputerId, total: u16) api.SealedExtensionChange {
    return .{ .computer = computer, .id = api.ExtensionId.init("acme") catch .{}, .digest = @splat(4), .total = total };
}

fn startWork(b: *Bench, work: WorkKind) !void {
    const name = try api.ComputerName.init("main");
    const host = try api.Host.init("pypi.org");
    const env_var = try api.EnvVar.init("TOKEN");
    const started: api.Reply = switch (work) {
        .setup => try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } }),
        .fork => blk: {
            const computer = try setUp(b, name);
            const checkpoint = try checkpointOf(b, computer);
            break :blk try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = try api.ComputerName.init("fork") } });
        },
        .control => try b.call(.{ .computers_start = .{ .computer = try setUp(b, name) } }),
        // The computer is at its second checkpoint, and goes back to its first: its save is
        // taken, and its swap is what is answered next.
        .restore => blk: {
            const computer = try setUp(b, name);
            const first = try checkpointOf(b, computer);
            _ = try checkpointOf(b, computer);
            const reply = try b.call(.{ .checkpoints_restore = .{ .computer = computer, .checkpoint = first } });
            try b.drive(.ok);
            break :blk reply;
        },
        .set_mode => try b.call(.{ .network_set_mode = .{ .computer = try setUp(b, name), .mode = .open } }),
        .allow_host => try b.call(.{ .network_allow_host = .{ .computer = try setUp(b, name), .host = host } }),
        // A narrowing is asked again only of a computer a helper runs in.
        .revoke_host => blk: {
            const computer = try running(b, name);
            _ = try acceptedOf(try b.call(.{ .network_allow_host = .{ .computer = computer, .host = host } }));
            try b.drive(.ok);
            break :blk try b.call(.{ .network_revoke_host = .{ .computer = computer, .host = host } });
        },
        .read_host => try b.call(.{ .network_read_host = .{ .computer = try setUp(b, name), .host = host } }),
        .unread_host => blk: {
            const computer = try running(b, name);
            _ = try acceptedOf(try b.call(.{ .network_read_host = .{ .computer = computer, .host = host } }));
            try b.drive(.ok);
            break :blk try b.call(.{ .network_unread_host = .{ .computer = computer, .host = host } });
        },
        .attach_secret, .detach_secret, .delete_secret => blk: {
            const computer = switch (work) {
                .detach_secret => try running(b, name),
                else => try setUp(b, name),
            };
            const secret = try secretOf(b);
            const attach: input.Call = .{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = env_var } };
            switch (work) {
                .attach_secret => break :blk try b.call(attach),
                .detach_secret, .delete_secret => {},
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .create_checkpoint => return error.TestUnexpectedResult,
                .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => return error.TestUnexpectedResult,
            }
            _ = try acceptedOf(try b.call(attach));
            try b.drive(.ok);
            break :blk switch (work) {
                .detach_secret => try b.call(.{ .secrets_detach = .{ .secret = secret, .computer = computer } }),
                .delete_secret => try b.call(.{ .secrets_delete = .{ .secret = secret } }),
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .attach_secret => return error.TestUnexpectedResult,
                .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => return error.TestUnexpectedResult,
            };
        },
        .create_checkpoint => try b.call(.{ .checkpoints_create = .{ .computer = try setUp(b, name), .label = null } }),
        .open_link => blk: {
            const computer = try setUp(b, name);
            break :blk try b.call(.{ .links_approve = .{ .link = try linkOf(b, computer, null) } });
        },
        // Its link's time then passes: a bind that fails is not tried again.
        .bind_callback => blk: {
            const computer = try setUp(b, name);
            const reply = try b.call(.{ .links_approve = .{ .link = try linkOf(b, computer, 8085) } });
            try b.tick(b.state.awake_ns + limits.link_ttl_ns);
            break :blk reply;
        },
        .open_port => return error.TestUnexpectedResult,
        .close_port => blk: {
            const computer = try setUp(b, name);
            const opened = try acceptedOf(try b.call(.{ .links_approve = .{ .link = try linkOf(b, computer, 3000) } }));
            try b.drive(.ok);
            try b.drive(.ok);
            break :blk try b.call(.{ .ports_close = .{ .port = opened.link_callback.port } });
        },
        // A rule that allows: a widening, taken in once done.
        .change_rules => try b.call(.{ .network_add_rule = .{ .computer = try setUp(b, name), .rule = .{
            .id = try api.RuleId.init("r1"),
            .action = .allow,
            .host = host,
            .method = .{},
            .path = .{},
            .reason = .{},
        } } }),
        // A yes, once, to a request the computer's helper holds.
        .answer_ask => blk: {
            const computer = try running(b, name);
            b.state.ask_gather_ns = 0;
            try b.observe(.{ .held = heldOf(computer, host) });
            const line = b.state.ask_lines.items[0];
            const revision = (rowOf(&b.state.computers, computer) orelse return error.TestUnexpectedResult).ask_revision;
            break :blk try b.call(.{ .network_answer_ask = .{ .computer = computer, .fingerprint = line.fingerprint, .line = line.line, .action = .allow_once, .revision = revision } });
        },
        .grant_service => try b.call(.{ .network_grant_service = .{ .computer = try setUp(b, name), .port = 11434, .name = try api.ServiceName.init("ollama") } }),
        // A narrowing is asked again only of a computer a helper runs in.
        .revoke_service => blk: {
            const computer = try running(b, name);
            _ = try acceptedOf(try b.call(.{ .network_grant_service = .{ .computer = computer, .port = 11434, .name = try api.ServiceName.init("ollama") } }));
            try b.drive(.ok);
            break :blk try b.call(.{ .network_revoke_service = .{ .computer = computer, .port = 11434 } });
        },
        // An install of the test's extension: its host and its rule, staged.
        .apply_extension => blk: {
            const computer = try setUp(b, name);
            try b.apply(&testPart(computer, 0, 2));
            try b.apply(&testPart(computer, 1, 2));
            break :blk try b.call(.{ .extensions_install = testInstall(computer, 2) });
        },
        .import_files => try b.call(.{ .computers_import = .{ .computer = try running(b, name), .spec = testSpec() } }),
    };
    _ = try acceptedOf(started);
    try testing.expectEqual(work, std.meta.activeTag(b.state.operations.items[b.state.operations.len - 1].work));
}

/// The part of the state that differs between an operation of `work` done and the same one
/// failed, as `changedAs` reads the state: the first it reads that is not the same.
fn doneDiffersIn(work: WorkKind) std.meta.FieldEnum(Before) {
    return switch (work) {
        // A change of policy done is confirmed on its computer's row.
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .read_host, .create_checkpoint => .computers,
        .attach_secret => .computers,
        // A narrowing or a deletion that fails is asked again, with an effect of its own.
        .revoke_host, .unread_host, .detach_secret, .delete_secret => .next,
        // A bind done once its link's time passed is closed by an operation of its own.
        .bind_callback => .next,
        // A rule done is confirmed on its computer's row; an answer that failed opens its line
        // again, under the computer's next ask revision.
        .change_rules, .answer_ask => .computers,
        // An install done adds its host to its computer's row; a grant done, its service.
        .apply_extension, .grant_service => .computers,
        .revoke_service => .next,
        .open_port, .close_port => .ports,
        // An opened link, and an import, leave nothing in the state: only their events say how
        // they ended.
        .open_link, .import_files => .last_event,
    };
}

/// Fails unless a law said exactly `expected` of a transition a fault was planted in.
fn expectDetail(expected: []const u8, said: ?[]const u8) !void {
    const detail = said orelse {
        std.debug.print("planted, and not caught: {s}\n", .{expected});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqualStrings(expected, detail);
}

fn printBroken(what: []const u8, name: []const u8, violation: ?Violation) void {
    const v = violation orelse return;
    std.debug.print("{s} {s}: {s}: {s}\n", .{ what, name, @tagName(v.law), v.detail });
}

test "every work ends as it says, done and failed, and the state the other answer leaves is caught" {
    const gpa = testing.allocator;
    const answers = [_]core.effects.DriverOutcome{ .ok, .{ .failed = .failed } };
    var ended: usize = 0;
    for (std.enums.values(WorkKind)) |work| {
        if (work == .open_port) continue;
        for (answers, 0..) |answer, i| {
            var b = try Bench.init(gpa);
            defer b.deinit();
            try startWork(&b, work);
            try b.drive(answer);
            printBroken("the end of", @tagName(work), b.check());
            try testing.expect(b.check() == null);
            const law: Law = .operation_ends_as_its_work_says;
            try testing.expect(speaksOf(law, &b.transition()));

            // Planted: the driver answered one way, and the state is the one its other answer
            // leaves. Done, with nothing done; failed, with the work carried out all the same.
            var other = try Bench.init(gpa);
            defer other.deinit();
            try startWork(&other, work);
            try other.drive(answers[1 - i]);
            const planted: Transition = .{ .before = b.before, .after = other.state, .input = b.body, .out = &b.out };
            const differs = doneDiffersIn(work);
            const expected: []const u8 = switch (differs) {
                inline else => |field| notAs(field),
            };
            const detail = holds(law, &planted) orelse {
                std.debug.print("planted {s}, answered {s}: the other answer's state is not caught\n", .{ @tagName(work), @tagName(answer) });
                return error.TestUnexpectedResult;
            };
            try testing.expectEqualStrings(expected, detail);

            // Planted: the state is right, and an event that says what was done names another
            // operation. A deletion asked again tells nothing.
            ended += 1;
            const range = b.out.events orelse continue;
            // The operation's end is its last event, or the one before what it leads to.
            var seq = range.last;
            while (b.state.ring.slots[@intCast(seq % core.events.capacity)].event != .operation_finished) seq -= 1;
            const slot = &b.state.ring.slots[@intCast(seq % core.events.capacity)];
            slot.event.operation_finished.op = ids.make(ids.OperationId, ids.raw(slot.event.operation_finished.op) + 1);
            try expectDetail(notAs(.last_event), holds(law, &b.transition()));
        }
    }
    try testing.expectEqual(@as(usize, 44), ended);
}

/// Runs a short history on `b` after which `kind` is accepted, and gives the call. `second`
/// asks for the other way the call is accepted, when it has one; null when it has none. A call
/// added to the core does not compile until it has its history here.
fn acceptedCall(b: *Bench, kind: CallKind, second: bool) !?input.Call {
    const name = try api.ComputerName.init("main");
    const host = try api.Host.init("pypi.org");
    const env_var = try api.EnvVar.init("TOKEN");
    switch (kind) {
        .computers_setup => return if (second) null else .{ .computers_setup = .{ .name = name, .network_mode = .limited } },
        .secrets_add => {
            if (second) return null;
            var hosts: api.SecretHosts = .{};
            hosts.appendAssumeCapacity(host);
            return .{ .secrets_add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value_digest = @splat(0) } };
        },
        // An extension kept nowhere, and one installed nowhere: its rows, if any, go.
        .extensions_remove => return .{ .extensions_remove = .{ .id = try api.ExtensionId.init(if (second) "other" else "acme") } },
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import, .network_set_mode => {},
        .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_attach, .secrets_detach, .secrets_delete, .checkpoints_create => {},
        .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny, .ports_open, .ports_close, .ports_grant, .ports_revoke, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask => {},
        .extensions_install, .extensions_disable, .extensions_enable, .network_grant_service, .network_revoke_service => {},
    }
    const computer = try setUp(b, name);
    switch (kind) {
        // A host that is allowed already, and one that is not: nothing to do.
        .network_allow_host => {
            if (second) {
                _ = try acceptedOf(try b.call(.{ .network_allow_host = .{ .computer = computer, .host = host } }));
                try b.drive(.ok);
            }
            return .{ .network_allow_host = .{ .computer = computer, .host = host } };
        },
        // A host that is read already, and one that is not: nothing to do.
        .network_read_host => {
            if (second) {
                _ = try acceptedOf(try b.call(.{ .network_read_host = .{ .computer = computer, .host = host } }));
                try b.drive(.ok);
            }
            return .{ .network_read_host = .{ .computer = computer, .host = host } };
        },
        .network_unread_host => {
            if (!second) {
                _ = try acceptedOf(try b.call(.{ .network_read_host = .{ .computer = computer, .host = host } }));
                try b.drive(.ok);
            }
            return .{ .network_unread_host = .{ .computer = computer, .host = host } };
        },
        .network_revoke_host => {
            if (!second) {
                _ = try acceptedOf(try b.call(.{ .network_allow_host = .{ .computer = computer, .host = host } }));
                try b.drive(.ok);
            }
            return .{ .network_revoke_host = .{ .computer = computer, .host = host } };
        },
        // A link with a callback, and one without.
        .links_approve => return .{ .links_approve = .{ .link = try linkOf(b, computer, if (second) 8085 else null) } },
        // A rule that denies, and the same rule again once it is in force: nothing to do.
        .network_add_rule => {
            const rule: api.Rule = .{ .id = try api.RuleId.init("r1"), .action = .deny, .host = host, .method = .{}, .path = .{}, .reason = .{} };
            if (second) {
                _ = try acceptedOf(try b.call(.{ .network_add_rule = .{ .computer = computer, .rule = rule } }));
                try b.drive(.ok);
            }
            return .{ .network_add_rule = .{ .computer = computer, .rule = rule } };
        },
        // A rule that is there, and one that is not: nothing to do.
        .network_remove_rule => {
            const id = try api.RuleId.init("r1");
            if (!second) {
                const rule: api.Rule = .{ .id = id, .action = .allow, .host = host, .method = .{}, .path = .{}, .reason = .{} };
                _ = try acceptedOf(try b.call(.{ .network_add_rule = .{ .computer = computer, .rule = rule } }));
                try b.drive(.ok);
            }
            return .{ .network_remove_rule = .{ .computer = computer, .id = id } };
        },
        // Asking turned on, and asked on again once it is: nothing to do.
        .network_ask_unlisted => {
            if (second) {
                _ = try acceptedOf(try b.call(.{ .network_ask_unlisted = .{ .computer = computer, .on = true } }));
                try b.drive(.ok);
            }
            return .{ .network_ask_unlisted = .{ .computer = computer, .on = true } };
        },
        // A yes, once, to a request the computer's helper holds; and a yes that adds a rule.
        .network_answer_ask => {
            _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
            try b.drive(.ok);
            b.state.ask_gather_ns = 0;
            try b.observe(.{ .held = heldOf(computer, host) });
            const line = b.state.ask_lines.items[0];
            const revision = (rowOf(&b.state.computers, computer) orelse return error.TestUnexpectedResult).ask_revision;
            const action: api.AskAction = if (second) .allow_and_add else .allow_once;
            return .{ .network_answer_ask = .{ .computer = computer, .fingerprint = line.fingerprint, .line = line.line, .action = action, .revision = revision } };
        },
        // A line whose request ended unanswered, set aside.
        .network_dismiss_ask => {
            if (second) return null;
            _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
            try b.drive(.ok);
            b.state.ask_gather_ns = 0;
            const held = heldOf(computer, host);
            try b.observe(.{ .held = held });
            try b.observe(.{ .hold_ended = .{ .computer = computer, .helper_gen = held.helper_gen, .fingerprint = held.fingerprint, .how = .limit } });
            const line = b.state.ask_lines.items[0];
            return .{ .network_dismiss_ask = .{ .computer = computer, .fingerprint = line.fingerprint, .line = line.line } };
        },
        // An install of its two parts staged, and one with nothing to add.
        .extensions_install => {
            if (second) return .{ .extensions_install = testInstall(computer, 0) };
            try b.apply(&testPart(computer, 0, 2));
            try b.apply(&testPart(computer, 1, 2));
            return .{ .extensions_install = testInstall(computer, 2) };
        },
        // A disable that narrows, of an extension installed; and one of an extension disabled
        // already: nothing to do.
        .extensions_disable => {
            try b.apply(&testPart(computer, 0, 2));
            try b.apply(&testPart(computer, 1, 2));
            _ = try acceptedOf(try b.call(.{ .extensions_install = testInstall(computer, 2) }));
            try b.drive(.ok);
            const disable: input.Call = .{ .extensions_disable = .{ .computer = computer, .id = try api.ExtensionId.init("acme") } };
            if (second) {
                _ = try acceptedOf(try b.call(disable));
                try b.drive(.ok);
            }
            return disable;
        },
        .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => {},
        .network_set_mode, .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete, .checkpoints_create => {},
        // Of a computer that runs: a forward and the preview; a pre-grant, and one more beside
        // it; a revoke.
        .ports_open, .ports_grant, .ports_revoke => {
            _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
            try b.drive(.ok);
            const range: api.PortRange = .{ .computer = computer, .first = 3000, .last = 3009 };
            switch (kind) {
                .ports_open => return .{ .ports_open = .{ .computer = computer, .guest_port = if (second) 0 else 3000, .kind = if (second) .preview else .forward } },
                .ports_grant => {
                    if (second) _ = try acceptedOf(try b.call(.{ .ports_grant = .{ .computer = computer, .first = 1024, .last = 1033 } }));
                    return .{ .ports_grant = range };
                },
                else => {
                    if (second) return null;
                    _ = try acceptedOf(try b.call(.{ .ports_grant = range }));
                    return .{ .ports_revoke = range };
                },
            }
        },
        .checkpoints_restore, .checkpoints_fork, .links_deny, .ports_close => {},
        .extensions_enable, .extensions_remove, .network_grant_service, .network_revoke_service => {},
    }
    if (second) return null;
    switch (kind) {
        .computers_start => return .{ .computers_start = .{ .computer = computer } },
        .computers_stop, .computers_pause, .computers_resume => {
            _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
            try b.drive(.ok);
            switch (kind) {
                .computers_stop => return .{ .computers_stop = .{ .computer = computer } },
                .computers_pause => return .{ .computers_pause = .{ .computer = computer } },
                .computers_resume => {},
                .computers_setup, .computers_start, .computers_drop, .computers_import, .network_set_mode, .network_allow_host => return error.TestUnexpectedResult,
                .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete => return error.TestUnexpectedResult,
                .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => return error.TestUnexpectedResult,
                .ports_open, .ports_close, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .network_grant_service, .network_revoke_service, .ports_grant, .ports_revoke => return error.TestUnexpectedResult,
                .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove => return error.TestUnexpectedResult,
            }
            _ = try acceptedOf(try b.call(.{ .computers_pause = .{ .computer = computer } }));
            try b.drive(.ok);
            return .{ .computers_resume = .{ .computer = computer } };
        },
        // A fork, stopped once it is made.
        .computers_drop => {
            const checkpoint = try checkpointOf(b, computer);
            const made = try acceptedOf(try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = try api.ComputerName.init("fork") } }));
            try b.drive(.ok);
            return .{ .computers_drop = .{ .computer = made.computer.computer } };
        },
        .network_set_mode => return .{ .network_set_mode = .{ .computer = computer, .mode = .open } },
        // An import into the computer once it runs.
        .computers_import => {
            _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
            try b.drive(.ok);
            return .{ .computers_import = .{ .computer = computer, .spec = testSpec() } };
        },
        .secrets_attach => return .{ .secrets_attach = .{ .secret = try secretOf(b), .computer = computer, .env_var = env_var } },
        .secrets_detach => {
            const secret = try secretOf(b);
            _ = try acceptedOf(try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = env_var } }));
            try b.drive(.ok);
            return .{ .secrets_detach = .{ .secret = secret, .computer = computer } };
        },
        .secrets_delete => return .{ .secrets_delete = .{ .secret = try secretOf(b) } },
        .checkpoints_create => return .{ .checkpoints_create = .{ .computer = computer, .label = null } },
        .checkpoints_restore => return .{ .checkpoints_restore = .{ .computer = computer, .checkpoint = try checkpointOf(b, computer) } },
        .checkpoints_fork => return .{ .checkpoints_fork = .{ .computer = computer, .checkpoint = try checkpointOf(b, computer), .name = try api.ComputerName.init("fork") } },
        .links_deny => return .{ .links_deny = .{ .link = try linkOf(b, computer, null) } },
        // A grant, and a revoke of a port granted.
        .network_grant_service => return .{ .network_grant_service = .{ .computer = computer, .port = 11434, .name = try api.ServiceName.init("ollama") } },
        .network_revoke_service => {
            _ = try acceptedOf(try b.call(.{ .network_grant_service = .{ .computer = computer, .port = 11434, .name = try api.ServiceName.init("ollama") } }));
            try b.drive(.ok);
            return .{ .network_revoke_service = .{ .computer = computer, .port = 11434 } };
        },
        // Manual `ports.open` is not supported in MVP (B13); callback ports open via `links.approve`.
        .ports_open, .ports_grant, .ports_revoke => return error.TestUnexpectedResult,
        .ports_close => {
            const opened = try acceptedOf(try b.call(.{ .links_approve = .{ .link = try linkOf(b, computer, 3000) } }));
            try b.drive(.ok);
            try b.drive(.ok);
            return .{ .ports_close = .{ .port = opened.link_callback.port } };
        },
        // An enable of an extension installed and disabled: its rule staged again.
        .extensions_enable => {
            try b.apply(&testPart(computer, 0, 2));
            try b.apply(&testPart(computer, 1, 2));
            _ = try acceptedOf(try b.call(.{ .extensions_install = testInstall(computer, 2) }));
            try b.drive(.ok);
            _ = try acceptedOf(try b.call(.{ .extensions_disable = .{ .computer = computer, .id = try api.ExtensionId.init("acme") } }));
            try b.drive(.ok);
            // Only the rule is missing now: the host stayed.
            var rule_part = testPart(computer, 1, 2);
            rule_part.extension_part.index = 0;
            rule_part.extension_part.total = 1;
            try b.apply(&rule_part);
            return .{ .extensions_enable = testInstall(computer, 1) };
        },
        .computers_setup, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host, .secrets_add, .links_approve => return error.TestUnexpectedResult,
        .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask => return error.TestUnexpectedResult,
        .extensions_install, .extensions_disable, .extensions_remove => return error.TestUnexpectedResult,
    }
}

/// Another answer of the same kind than `accepted`: one id or number of it is another. A way to
/// accept a call added to the protocol does not compile until it has its other answer here.
fn anotherAnswer(accepted: api.Accepted) api.Accepted {
    return switch (accepted) {
        .unchanged => .{ .op = ids.make(ids.OperationId, 1) },
        .op => |op| .{ .op = ids.make(ids.OperationId, ids.raw(op) + 1) },
        .computer => |a| .{ .computer = .{ .op = a.op, .computer = ids.make(ids.ComputerId, ids.raw(a.computer) + 1) } },
        .secret => |a| .{ .secret = .{ .secret = ids.make(ids.SecretId, ids.raw(a.secret) + 1), .name = a.name, .allowed_hosts = a.allowed_hosts } },
        .attachment => |a| .{ .attachment = .{ .op = a.op, .secret = a.secret, .computer = a.computer, .placeholder = api.placeholder(ids.make(ids.SecretId, ids.raw(a.secret) + 1)) } },
        .checkpoint => |a| .{ .checkpoint = .{ .op = a.op, .checkpoint = ids.make(ids.CheckpointId, ids.raw(a.checkpoint) + 1) } },
        .link => |a| .{ .link = .{ .op = a.op, .link = ids.make(ids.LinkId, ids.raw(a.link) + 1) } },
        .link_callback => |a| .{ .link_callback = .{ .op = a.op, .link = a.link, .port = a.port, .host_port = a.host_port + 1 } },
        .link_denied => |link| .{ .link_denied = ids.make(ids.LinkId, ids.raw(link) + 1) },
        .port => |a| .{ .port = .{ .op = a.op, .port = a.port, .host_port = a.host_port + 1 } },
        .ask_dismissed => |a| .{ .ask_dismissed = .{ .computer = a.computer, .fingerprint = a.fingerprint, .line = a.line + 1 } },
        .extension_removed => .{ .extension_removed = .{ .id = api.ExtensionId.init("another") catch .{} } },
        .ports_granted => |a| .{ .ports_granted = .{ .computer = a.computer, .first = a.first, .last = a.last + 1 } },
        .ports_revoked => |a| .{ .ports_revoked = .{ .computer = a.computer, .first = a.first, .last = a.last + 1 } },
    };
}

test "every call is accepted as its call decides, in every way a call is accepted, and another answer or a lost operation is caught" {
    const gpa = testing.allocator;
    const law: Law = .accepted_call_does_what_it_answers;
    const another = "an accepted call answers something else than what its call and the state before it decide";
    var ways: std.EnumArray(std.meta.Tag(api.Accepted), usize) = .initFill(0);
    var accepted_calls: usize = 0;
    for (std.enums.values(CallKind)) |kind| {
        for ([_]bool{ false, true }) |second| {
            var b = try Bench.init(gpa);
            defer b.deinit();
            const call = try acceptedCall(&b, kind, second) orelse continue;
            const operations = b.state.operations.len;
            const accepted = try acceptedOf(try b.call(call));
            printBroken("accepted", @tagName(kind), b.check());
            try testing.expect(b.check() == null);
            try testing.expect(speaksOf(law, &b.transition()));
            ways.getPtr(std.meta.activeTag(accepted)).* += 1;
            accepted_calls += 1;

            // Planted: an answer of the same kind that names another row or another number, and
            // `unchanged` for a call that changed something or an operation for one that did not.
            answerAs(&b, .{ .accepted = anotherAnswer(accepted) });
            try expectDetail(another, holds(law, &b.transition()));
            switch (accepted) {
                .unchanged => {},
                .op, .computer, .secret, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => {
                    answerAs(&b, .{ .accepted = .unchanged });
                    try expectDetail(another, holds(law, &b.transition()));
                    // The answer is all that is wrong: the session keeps it, and no other law
                    // reads what an accepted call answers against what it did.
                    try testing.expectEqual(law, b.check().?.law);
                },
            }
            answerAs(&b, .{ .accepted = accepted });
            try testing.expect(b.check() == null);

            // Planted: the call answers that it started an operation, and none is under way.
            if (b.state.operations.len == operations) continue;
            b.state.operations.len -= 1;
            try expectDetail(notAs(.operations), holds(law, &b.transition()));
        }
    }
    try testing.expectEqual(@as(usize, 50), accepted_calls);
    for (std.enums.values(std.meta.Tag(api.Accepted))) |way| {
        if (way == .port) continue;
        if (ways.get(way) == 0) {
            std.debug.print("never accepted as: {s}\n", .{@tagName(way)});
            return error.TestUnexpectedResult;
        }
    }
}

/// Makes the reply of the last input of `b` a refusal with `code`, and gives what `law` says of
/// it.
fn refusedAs(b: *Bench, code: api.ErrorCode, law: Law) ?[]const u8 {
    answerAs(b, .{ .refused = code });
    return holds(law, &b.transition());
}

test "planted: a call refused as under way, or as of an unknown computer, when neither is so, is caught" {
    const gpa = testing.allocator;
    const name = try api.ComputerName.init("main");
    const reasons: Law = .call_is_refused_for_a_reason_that_holds;
    const table: Law = .computers_move_by_the_table;
    const lineage: Law = .checkpoints_keep_their_lineage;
    const no_reason = "a call was refused with a failure whose reason does not hold";
    {
        // The computer is stopped and nothing is under way on it: the table refuses a stop.
        var b = try Bench.init(gpa);
        defer b.deinit();
        const computer = try setUp(&b, name);
        try testing.expectEqualDeep(api.Reply{ .refused = .invalid_state }, try b.call(.{ .computers_stop = .{ .computer = computer } }));
        try testing.expect(b.check() == null);
        try expectDetail("a control was refused as under way with nothing under way on its computer", refusedAs(&b, .operation_under_way, table));
        try expectDetail(no_reason, refusedAs(&b, .operation_under_way, reasons));
        try expectDetail("a control of a computer the state holds was refused as of one it does not hold", refusedAs(&b, .unknown_computer, table));
        try expectDetail(no_reason, refusedAs(&b, .unknown_computer, reasons));
        try testing.expect(refusedAs(&b, .invalid_state, table) == null and refusedAs(&b, .invalid_state, reasons) == null);

        // The table lets a start through: it is not under way either.
        _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
        try testing.expect(b.check() == null);
        try expectDetail("a control was refused as under way with nothing under way on its computer", refusedAs(&b, .operation_under_way, table));
        try expectDetail(no_reason, refusedAs(&b, .operation_under_way, reasons));

        // The computer is starting: a second start is under way, and no other failure says so.
        try testing.expectEqualDeep(api.Reply{ .refused = .operation_under_way }, try b.call(.{ .computers_start = .{ .computer = computer } }));
        try testing.expect(b.check() == null);
        try expectDetail("a control of a computer with something under way on it was not refused", refusedAs(&b, .invalid_state, table));

        // A computer the state does not hold is unknown, and nothing is under way on it.
        try testing.expectEqualDeep(api.Reply{ .refused = .unknown_computer }, try b.call(.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 99) } }));
        try testing.expect(b.check() == null);
        try expectDetail("a control of a computer the state does not hold was not refused", refusedAs(&b, .operation_under_way, table));
        try expectDetail(no_reason, refusedAs(&b, .operation_under_way, reasons));
    }
    inline for (.{ "checkpoints_restore", "checkpoints_fork" }) |call_name| {
        // A checkpoint of the computer fails; it is stopped again, with nothing under way on it.
        var b = try Bench.init(gpa);
        defer b.deinit();
        const computer = try setUp(&b, name);
        const made = try checkpointOf(&b, computer);
        const failed = (try acceptedOf(try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } }))).checkpoint.checkpoint;
        try b.drive(.{ .failed = .disk_too_small });
        const of_failed: input.Call = if (comptime std.mem.eql(u8, call_name, "checkpoints_restore"))
            .{ .checkpoints_restore = .{ .computer = computer, .checkpoint = failed } }
        else
            .{ .checkpoints_fork = .{ .computer = computer, .checkpoint = failed, .name = try api.ComputerName.init("fork") } };
        try testing.expectEqualDeep(api.Reply{ .refused = .unknown_checkpoint }, try b.call(of_failed));
        try testing.expect(b.check() == null);
        try expectDetail("a restore or a fork was refused as under way with nothing under way on its computer", refusedAs(&b, .operation_under_way, lineage));
        try expectDetail(no_reason, refusedAs(&b, .operation_under_way, reasons));
        try expectDetail("a restore or a fork of a computer the state holds was refused as of one it does not hold", refusedAs(&b, .unknown_computer, lineage));
        try expectDetail(no_reason, refusedAs(&b, .unknown_computer, reasons));

        // The checkpoint that was made is known: a refusal that says it is not is caught.
        const of_made: input.Call = if (comptime std.mem.eql(u8, call_name, "checkpoints_restore"))
            .{ .checkpoints_restore = .{ .computer = computer, .checkpoint = made } }
        else
            .{ .checkpoints_fork = .{ .computer = computer, .checkpoint = made, .name = try api.ComputerName.init("fork") } };
        _ = try acceptedOf(try b.call(of_made));
        try testing.expect(b.check() == null);
        try expectDetail("a restore or a fork of a checkpoint that was made was refused as of one that was not", refusedAs(&b, .unknown_checkpoint, lineage));
        try expectDetail(no_reason, refusedAs(&b, .unknown_checkpoint, reasons));
    }
    {
        // Planted: a second setup under the name the first holds is accepted.
        var b = try Bench.init(gpa);
        defer b.deinit();
        _ = try setUp(&b, name);
        try testing.expectEqualDeep(api.Reply{ .refused = .invalid_input }, try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } }));
        try testing.expect(b.check() == null);
        answerAs(&b, .{ .accepted = .unchanged });
        try expectDetail("a call was accepted while a reason to refuse it holds", holds(reasons, &b.transition()));
        try expectDetail("a setup was accepted under a name a computer holds", holds(.computers_are_peers, &b.transition()));
    }
}

test "a full table of failed checkpoints forgets its oldest, and one that forgets another is caught" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    const computer = try setUp(&b, try api.ComputerName.init("main"));
    for (0..limits.failed_checkpoints + 1) |_| {
        _ = try acceptedOf(try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } }));
        try b.drive(.{ .failed = .disk_too_small });
        try testing.expect(b.check() == null);
    }
    // The table was full: the first failure is forgotten, and every other is still remembered.
    try testing.expectEqual(@as(usize, limits.failed_checkpoints), b.state.failed_checkpoints.len);
    try testing.expectEqual(ids.make(ids.CheckpointId, 2), b.state.failed_checkpoints.items[0]);
    const law: Law = .checkpoints_keep_their_lineage;
    const forgotten = "a checkpoint that failed is not remembered as failed, after those that failed before it";
    // Planted: the oldest is kept, and the one after it forgotten in its place.
    b.state.failed_checkpoints.items[0] = b.before.failed_checkpoints.items[0];
    try expectDetail(forgotten, holds(law, &b.transition()));
    try expectDetail(notAs(.failed_checkpoints), holds(.operation_ends_as_its_work_says, &b.transition()));
    // Planted: the new failure is remembered, and nothing was forgotten for it.
    b.state.failed_checkpoints.items[0] = ids.make(ids.CheckpointId, 2);
    try testing.expect(holds(law, &b.transition()) == null);
    b.state.failed_checkpoints.len -= 1;
    try expectDetail(forgotten, holds(law, &b.transition()));
}

test "a law is counted only for a transition that is one of its cases" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    // A tick of the clock, with nothing in the state: no call, no operation, no row.
    try b.tick(1000);
    var ran: Counts = .initFill(0);
    try testing.expect(checkTransition(&b.transition(), &ran) == null);
    for (std.enums.values(Law)) |law| {
        const counted: u64 = switch (law) {
            .state_holds_its_invariants, .every_input_gets_its_answer => 1,
            .events_are_numbered_in_order, .unchanged_input_leaves_no_trace, .repeated_call_does_nothing_twice => 0,
            .sessions_evict_the_one_used_longest_ago, .refused_call_changes_only_its_session, .operations_start_and_finish_once => 0,
            .computers_move_by_the_table, .computers_are_peers, .checkpoints_keep_their_lineage => 0,
            .ports_are_unique_and_none_leaks, .secrets_and_attachments_hold_together, .links_resolve_once => 0,
            .rows_keep_their_identity, .failures_are_the_ones_classed, .call_is_refused_for_a_reason_that_holds => 0,
            .accepted_call_does_what_it_answers, .operation_ends_as_its_work_says, .client_follows_every_event => 0,
            .app_shows_only_real_states, .saved_state_round_trips, .restart_rebuilds_the_same_state => 0,
            .refused_input_never_reaches_the_core, .read_agrees_with_state, .operations_end_once_drivers_answer => 0,
            .links_resolve_once_their_time_passed, .clients_catch_up => 0,
            .narrowing_not_rolled_back, .stale_answer_ignored, .dead_helper_never_shown_alive, .pause_seen_lands, .delete_converges => 0,
            .ask_lines_follow_the_helper => 0,
            .restore_swaps_only_after_its_save, .restored_disk_is_the_checkpoint, .fork_holds_its_source => 0,
            .grandchild_holds_its_source, .checkpoints_read_back_as_taken, .ports_end_once_their_time_passed => 0,
            .fork_never_reaches_more_than_its_source => 0,
            .policy_converges, .a_fault_free_sign_in_completes, .checkpoint_work_settles => 0,
            .operations_succeed_without_faults, .parts_are_staged_in_order, .grant_given_by_name, .revoke_in_force_once_applied => 0,
            .import_only_asked, .imports_recorded_once, .import_holds_its_computer, .every_import_ends, .a_fault_free_import_is_done => 0,
            .report_alone_opens_nothing, .port_opens_only_when_bound, .no_binding_without_a_row, .covered_listener_opens => 0,
            .busy_host_port_passed => 0,
        };
        try testing.expectEqual(counted, ran.get(law));
    }
    // A register: the law of sessions now has its case, and so has the law of events.
    try b.apply(&.{ .register = .{ .origin = .host } });
    try testing.expect(checkTransition(&b.transition(), &ran) == null);
    try testing.expectEqual(@as(u64, 1), ran.get(.sessions_evict_the_one_used_longest_ago));
    try testing.expectEqual(@as(u64, 1), ran.get(.events_are_numbered_in_order));
    try testing.expectEqual(@as(u64, 2), ran.get(.state_holds_its_invariants));
    // A call that is refused, sent again: the law of refusals, then the law of repeats.
    _ = try b.call(.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 9) } });
    try testing.expect(checkTransition(&b.transition(), &ran) == null);
    try testing.expectEqual(@as(u64, 1), ran.get(.refused_call_changes_only_its_session));
    try testing.expectEqual(@as(u64, 1), ran.get(.call_is_refused_for_a_reason_that_holds));
    try testing.expectEqual(@as(u64, 0), ran.get(.repeated_call_does_nothing_twice));
    try b.apply(&b.request(b.number, &.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 9) } }));
    try testing.expect(checkTransition(&b.transition(), &ran) == null);
    try testing.expectEqual(@as(u64, 1), ran.get(.repeated_call_does_nothing_twice));
    try testing.expectEqual(@as(u64, 1), ran.get(.refused_call_changes_only_its_session));
}

test "policy_converges reads a confirmed number short of, or above, what the drivers answered" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    const computer = try setUp(&b, try api.ComputerName.init("main"));
    _ = try b.call(.{ .computers_start = .{ .computer = computer } });
    try b.drive(.ok);
    _ = try b.call(.{ .network_allow_host = .{ .computer = computer, .host = try api.Host.init("pypi.org") } });
    try b.drive(.ok);
    // What the drivers answered: change 1 applied.
    var told: std.AutoHashMapUnmanaged(u64, ToldPolicy) = .empty;
    defer told.deinit(testing.allocator);
    try told.put(testing.allocator, ids.raw(computer), .{ .done_max = 1 });
    try testing.expect(policyConverged(b.state, &told) == null);
    // Planted: the core confirms less than its helper applied.
    b.state.computers.items[0].acked_epoch = 0;
    try expectDetail("a computer's confirmed policy number is short of what its drivers answered after every driver answered", policyConverged(b.state, &told));
    // Planted: the core confirms a change its helper failed to apply.
    b.state.computers.items[0].acked_epoch = 1;
    told.getPtr(ids.raw(computer)).?.done_max = 0;
    try expectDetail("a computer's confirmed policy number is above what its drivers answered after every driver answered", policyConverged(b.state, &told));
}

test "a client view that lacks a row of any one table, or has one too many, is told from the state" {
    const view = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(view);
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    state.init(ids.make(ids.HistoryId, 1));
    same.project(view, state);
    try testing.expect(shows(view, state));
    inline for (@typeInfo(Projection).@"struct".field_names) |name| {
        if (@FieldType(Projection, name) == ids.HistoryId or @FieldType(Projection, name) == ids.EventSeq) continue;
        const table = &@field(view, name);
        // The rows differ in number alone, so what the added one holds is not read.
        table.len = 1;
        testing.expect(!shows(view, state)) catch |err| {
            std.debug.print("a view with a row too many in `{s}` passes\n", .{name});
            return err;
        };
        table.len = 0;
    }
    try testing.expect(shows(view, state));
}
