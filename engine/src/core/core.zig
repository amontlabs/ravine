//! The core (`engine-shape`): it decides and touches nothing. `apply` takes the state and one
//! validated input, changes the state, and puts out numbered events, effects for the drivers and
//! at most one answer. It reads no clock, no file and no socket, starts no thread and allocates
//! nothing (`tigerstyle-by-place`).

const std = @import("std");
const api = @import("../protocol/api.zig");
const checked = @import("checked.zig");
const state_mod = @import("state.zig");
const sessions = @import("sessions.zig");

pub const ids = @import("ids.zig");
pub const limits = @import("limits.zig");
pub const input = @import("input.zig");
pub const events = @import("events.zig");
pub const effects = @import("effects.zig");
pub const moves = @import("moves.zig");
pub const projection = @import("projection.zig");
pub const invariants = @import("invariants.zig");
pub const codec = @import("codec.zig");
pub const planted = @import("planted.zig");
pub const meta = @import("meta.zig");

pub const State = state_mod.State;
pub const Operation = state_mod.Operation;
pub const Work = state_mod.Work;
pub const Touch = state_mod.Touch;
pub const Save = state_mod.Save;
pub const Binding = state_mod.Binding;
pub const ComputerMark = state_mod.ComputerMark;
pub const AskTime = state_mod.AskTime;
pub const Holder = state_mod.Holder;
pub const ExtensionStaging = state_mod.ExtensionStaging;
pub const Input = input.Input;
pub const Planted = planted.Planted;
pub const EffectRow = effects.EffectRow;
pub const Effect = effects.Effect;

/// The engine has to stop: a counter of ids or event numbers would overflow. The state is not to
/// be used after this; the engine stops and starts again from its log.
pub const Error = error{CountersExhausted};

pub const Answer = union(enum) {
    registered: ids.SessionId,
    reply: api.Reply,
};

/// The numbers of the events one input put out, from `first` to `last`.
pub const EventRange = struct { first: u64, last: u64 };

pub const Outputs = struct {
    /// Whether the input changed the state. Only such an input is written to the log.
    changed: bool = false,
    /// The events this input put out; null when it put out none.
    events: ?EventRange = null,
    effects: api.List(EffectRow, limits.effects_per_input_max) = .{},
    answer: ?Answer = null,
    /// The awake time at which the core wants the clock as an input, when it waits for one.
    deadline_awake_ns: ?u64 = null,
    /// Whether a rule of `Rules.since_v9` made of the input something else than the build before
    /// would: its slot is then of the newest format, which that build does not play again.
    by_new_rule: bool = false,
};

/// The rules an input is decided by. Those of today, but for an input of the log: that one is played
/// again by the rules of the engine that wrote it (`codec.rulesOf`).
pub const Rules = struct {
    /// The mode a fork made by the input starts in.
    forks: ForkMode,
    /// Whether these hold, which came with version 9 of a slot: a pre-granted port that a sign-in waits
    /// for is not opened (`realise`), a yes to a sign-in closes the port of the one given up, or a
    /// forward a pre-grant opened, at its port (`approveLink`), the port of a sign-in has its whole time
    /// from its bind (`bindOf`), a request that a rule decided closes its line (`holdEnded`), the
    /// oldest yes no request used makes room for a new line (`heldSeen`), and an answer adds a rule for a
    /// host with `_` in its name (`answerAsk`). Each asks `newRule` where what it makes of an input differs.
    since_v9: bool,

    pub const today: Rules = .{ .forks = .never_open, .since_v9 = true };
};

pub fn apply(state: *State, in: *const Input, out: *Outputs) Error!void {
    return applyPlanted(.none, state, in, out);
}

pub fn applyPlanted(comptime p: Planted, state: *State, in: *const Input, out: *Outputs) Error!void {
    return applyAs(p, .today, state, in, out);
}

/// Carries out an input of the log as the engine that wrote it did (`codec.replay`): the inputs
/// after it in the log, and the record, follow from what that engine made of it.
pub fn applyLogged(rules: Rules, state: *State, in: *const Input, out: *Outputs) Error!void {
    return applyAs(.none, rules, state, in, out);
}

fn applyAs(comptime p: Planted, rules: Rules, state: *State, in: *const Input, out: *Outputs) Error!void {
    comptime if (@typeInfo(Outputs).@"struct".field_names.len != 6) {
        @compileError("update applyAs header reset for Outputs fields");
    };
    out.changed = false;
    out.events = null;
    out.effects.len = 0;
    out.answer = null;
    out.deadline_awake_ns = null;
    out.by_new_rule = false;
    var ctx: Ctx = .{
        .state = state,
        .out = out,
        .input_seq = try count(state.last_input),
        .rules = rules,
    };
    const realises = switch (in.body) {
        .register => |r| blk: {
            try register(&ctx, r);
            break :blk false;
        },
        .request => |*r| try request(p, &ctx, r),
        .driver => |r| blk: {
            try driverResult(&ctx, r);
            break :blk true;
        },
        .observation => |*o| blk: {
            try observation(&ctx, o);
            break :blk true;
        },
        .clock => |c| blk: {
            try clock(&ctx, c);
            break :blk true;
        },
        .extension_part => |*part| blk: {
            extensionPart(&ctx, part);
            break :blk false;
        },
    };
    // Every pre-granted listener with room is opened by level, after whatever the input did
    // (`Level`): a refused or repeated call changes nothing more.
    if (realises) try realise(p, &ctx);
    if (out.changed) {
        state.last_input = ctx.input_seq;
        if (out.events != null) state.ring.markEnd();
    }
    out.deadline_awake_ns = deadline(state);
}

/// When the core next needs the clock: now, if something is already due, or when the next thing
/// is: a link's time, an effect's wait before it is asked again, an open one-shot port's time.
fn deadline(state: *const State) ?u64 {
    // Listeners left to open for want of events or effects in one input are opened at once.
    if (state.realise_due) return state.awake_ns;
    var next: ?u64 = null;
    for (state.links.constSlice()) |*link| {
        const due = checked.addClamped(link.requested_awake_ns, limits.link_ttl_ns);
        next = if (next) |n| @min(n, due) else due;
    }
    for (state.operations.constSlice()) |*op| {
        const due = op.waitingUntil() orelse continue;
        next = if (next) |n| @min(n, due) else due;
    }
    // A line of an ask is shown once its burst's time passed.
    for (state.ask_times.constSlice()) |*t| {
        if (t.shown) continue;
        const due = checked.addClamped(t.first_ns, state.ask_gather_ns);
        next = if (next) |n| @min(n, due) else due;
    }
    // A yes of a computer whose lines are all taken can make room for a new one once its time passed.
    for (state.ask_lines.constSlice(), 0..) |*l, at| {
        const due = yesUnusedFrom(state, at) orelse continue;
        if (due <= state.awake_ns or askLinesOf(state, l.computer) < limits.ask_lines_per_computer) continue;
        next = if (next) |n| @min(n, due) else due;
    }
    // A port whose time passed waits for room for its close: an operation's end makes it, and
    // the deadline after that end asks for the clock again.
    const room = !state.operations.isFull();
    for (state.ports.constSlice()) |*p| {
        if (!portExpires(p)) continue;
        if (!room and p.expires_awake_ns <= state.awake_ns) continue;
        next = if (next) |n| @min(n, p.expires_awake_ns) else p.expires_awake_ns;
    }
    const n = next orelse return null;
    return @max(n, state.awake_ns);
}

/// Whether `p` is an open one-shot port, which closes once its time passes.
fn portExpires(p: *const api.PortRow) bool {
    const open = switch (p.state) {
        .open => true,
        .opening, .closing => false,
    };
    return switch (p.kind) {
        .oneshot_callback => open,
        .forward, .preview => false,
    };
}

const Ctx = struct {
    state: *State,
    out: *Outputs,
    input_seq: u64,
    rules: Rules,
    /// While an operation's end is carried out: whether the helper of the computer it held
    /// exited meanwhile.
    exited: bool = false,
    /// While an operation's end is carried out: the closes a run's end retires wait until that
    /// end is told (`retireCloses`).
    ending: bool = false,
    /// What the driver's result for the operation ending said an import sent; null otherwise.
    summary: ?api.ImportSummary = null,
};

/// Whether the rules of version 9 of a slot hold. Asked only where they and the ones before make
/// something else of the input, which the outputs then say.
fn newRule(ctx: *Ctx) bool {
    if (!ctx.rules.since_v9) return false;
    ctx.out.by_new_rule = true;
    return true;
}

fn count(value: u64) Error!u64 {
    return checked.add(u64, value, 1) catch |err| switch (err) {
        error.Overflow => error.CountersExhausted,
    };
}

fn nextId(comptime Id: type, counter: *u64) Error!Id {
    const id = counter.*;
    counter.* = try count(id);
    return ids.make(Id, id);
}

fn emit(ctx: *Ctx, comptime tag: std.meta.Tag(api.Event), payload: @FieldType(api.Event, @tagName(tag))) Error!void {
    const slot = ctx.state.ring.nextSlot() catch |err| switch (err) {
        error.Overflow => return error.CountersExhausted,
    };
    slot.event = @unionInit(api.Event, @tagName(tag), payload);
    const seq = ids.raw(slot.seq);
    const first = if (ctx.out.events) |range| range.first else seq;
    // One input's events fit in one message (`limits.events_per_input_max`).
    std.debug.assert(seq - first < limits.events_per_input_max);
    ctx.out.events = .{ .first = first, .last = seq };
    ctx.out.changed = true;
}

fn refuse(code: api.ErrorCode) api.Reply {
    return .{ .refused = code };
}

fn accept(accepted: api.Accepted) api.Reply {
    return .{ .accepted = accepted };
}

/// The row an operation, a link or a port names. Nothing removes a row while something of the
/// state still names it, and `invariants.zig` holds every state to that: the row is there.
fn rowOf(list: anytype, id: anytype) *@TypeOf(list.*).Item {
    return &list.items[checked.present(state_mod.indexOf(list, id))];
}

// ---------------------------------------------------------------------------------------------
// Sessions
// ---------------------------------------------------------------------------------------------

fn register(ctx: *Ctx, r: input.Register) Error!void {
    switch (r.origin) {
        .host => {},
        // A computer has no session in MVP; it is refused and nothing changes.
        .computer => {
            ctx.out.answer = .{ .reply = refuse(.not_allowed) };
            return;
        },
    }
    const state = ctx.state;
    if (state.sessions.isFull()) {
        const evicted = sessions.oldest(state);
        const id = state.sessions.items[evicted].id;
        state.sessions.orderedRemove(evicted);
        try emit(ctx, .session_evicted, .{ .session = id });
    }
    const id = try nextId(ids.SessionId, &state.next.session);
    // A row was freed above when the table was full.
    state.sessions.appendAssumeCapacity(sessions.emptyRow(id, ctx.input_seq));
    try emit(ctx, .session_registered, .{ .session = id });
    ctx.out.answer = .{ .registered = id };
}

/// Carries out a request, and says whether it was accepted: only then may listeners open after
/// it.
fn request(comptime p: Planted, ctx: *Ctx, r: *const input.Request) Error!bool {
    // Where a call comes from is checked first: a call from inside a computer never reads or
    // uses a session of your Mac.
    switch (r.origin) {
        .host => {},
        .computer => {
            ctx.out.answer = .{ .reply = refuse(.not_allowed) };
            return false;
        },
    }
    // A session of another history is not this history's session of the same number.
    if (r.history != ctx.state.history) {
        ctx.out.answer = .{ .reply = refuse(.session_evicted) };
        return false;
    }
    const index = switch (sessions.check(p, ctx.state, r)) {
        .fresh => |i| i,
        .repeat => |reply| {
            ctx.out.answer = .{ .reply = reply.* };
            return false;
        },
        .refuse => |code| {
            ctx.out.answer = .{ .reply = refuse(code) };
            return false;
        },
    };
    const reply = try execute(ctx, &r.call);
    switch (reply) {
        .accepted => {},
        .refused => |code| try emit(ctx, .call_refused, .{ .session = r.session, .number = r.number, .code = code }),
    }
    sessions.record(ctx.state, index, r, &reply, ctx.input_seq);
    ctx.out.changed = true;
    ctx.out.answer = .{ .reply = reply };
    return switch (reply) {
        .accepted => true,
        .refused => false,
    };
}

fn execute(ctx: *Ctx, call: *const input.Call) Error!api.Reply {
    return switch (call.*) {
        .computers_setup => |*a| setup(ctx, a),
        .computers_start => |a| control(ctx, a.computer, .start),
        .computers_stop => |a| control(ctx, a.computer, .stop),
        .computers_pause => |a| control(ctx, a.computer, .pause),
        .computers_resume => |a| control(ctx, a.computer, .@"resume"),
        .computers_drop => |a| control(ctx, a.computer, .drop),
        .computers_import => |*a| importFiles(ctx, a),
        .network_set_mode => |a| setMode(ctx, a),
        .network_allow_host => |*a| addHost(.allow, ctx, a),
        .network_revoke_host => |*a| removeHost(.allow, ctx, a),
        .network_read_host => |*a| addHost(.read, ctx, a),
        .network_unread_host => |*a| removeHost(.read, ctx, a),
        .network_add_rule => |*a| changeRules(ctx, a.computer, .{ .add = a.rule }),
        .network_remove_rule => |*a| changeRules(ctx, a.computer, .{ .remove = a.id }),
        .network_ask_unlisted => |a| changeRules(ctx, a.computer, .{ .ask_unlisted = a.on }),
        .network_answer_ask => |*a| answerAsk(ctx, a),
        .network_dismiss_ask => |*a| dismissAsk(ctx, a),
        .network_grant_service => |*a| grantService(ctx, a),
        .network_revoke_service => |*a| revokeService(ctx, a),
        .secrets_add => |*a| addSecret(ctx, a),
        .secrets_attach => |*a| attachSecret(ctx, a),
        .secrets_detach => |a| detachSecret(ctx, a),
        .secrets_delete => |a| deleteSecret(ctx, a.secret),
        .checkpoints_create => |*a| createCheckpoint(ctx, a),
        .checkpoints_restore => |a| restoreCheckpoint(ctx, a),
        .checkpoints_fork => |*a| fork(ctx, a),
        .links_approve => |a| approveLink(ctx, a.link),
        .links_deny => |a| denyLink(ctx, a.link),
        .ports_open => |a| openPort(ctx, a),
        .ports_close => |a| closePort(ctx, a.port),
        .ports_grant => |a| grantPorts(ctx, a),
        .ports_revoke => |a| revokePorts(ctx, a),
        .extensions_install => |*a| changeExtension(ctx, a, .install),
        .extensions_enable => |*a| changeExtension(ctx, a, .enable),
        .extensions_disable => |*a| disableExtension(ctx, a),
        .extensions_remove => |*a| removeExtension(ctx, a),
    };
}

// ---------------------------------------------------------------------------------------------
// Operations under way
// ---------------------------------------------------------------------------------------------

fn roomForOperation(ctx: *const Ctx) bool {
    return roomForOperations(ctx, 1);
}

/// Whether `n` operations can start in this input: the table holds them, and so do the effects
/// one input puts out.
fn roomForOperations(ctx: *const Ctx, n: usize) bool {
    return ctx.state.operations.len + n <= limits.operations and ctx.out.effects.len + n <= limits.effects_per_input_max;
}

/// Starts an operation and issues its one effect. The caller checked `roomForOperation`.
fn startOperation(ctx: *Ctx, work: *const Work) Error!ids.OperationId {
    const state = ctx.state;
    std.debug.assert(!state.operations.isFull());
    std.debug.assert(!ctx.out.effects.isFull());
    const id = try nextId(ids.OperationId, &state.next.operation);
    const effect = try nextId(ids.EffectId, &state.next.effect);
    const op = &state.operations.items[state.operations.len];
    op.id = id;
    op.effect = effect;
    op.work = work.*;
    state.operations.len += 1;
    emitEffect(ctx, op);
    const held = op.holds();
    try emit(ctx, .operation_started, .{
        .op = op.id,
        .computer = op.computer(),
        .kind = op.kind(),
        .holds_computer = held != null,
    });
    if (held) |cid| rowOf(&state.computers, cid).op = op.id;
    return op.id;
}

/// Whether a checkpoint may exist: it was handed out, its creation is not under way, and it did
/// not lately fail. The catalog on disk answers for the rest.
fn knownCheckpoint(checkpoint: ids.CheckpointId, state: *const State) bool {
    const raw = ids.raw(checkpoint);
    if (raw == 0 or raw >= state.next.checkpoint) return false;
    for (state.failed_checkpoints.constSlice()) |failed| {
        if (failed == checkpoint) return false;
    }
    for (state.operations.constSlice()) |*op| {
        if (op.making()) |made| {
            if (made == checkpoint) return false;
        }
    }
    return true;
}

/// Gives `computer` the next policy number, for a change of its policy you just asked for, and
/// returns it.
fn nextEpoch(ctx: *Ctx, computer: ids.ComputerId) Error!u64 {
    const c = rowOf(&ctx.state.computers, computer);
    c.policy_epoch = try count(c.policy_epoch);
    try emitEpochs(ctx, c);
    return c.policy_epoch;
}

/// Allocates the next policy epoch for `computer` and records `last_narrowing` when `narrowing`.
fn commitPolicyEpoch(ctx: *Ctx, computer: ids.ComputerId, narrowing: bool) Error!u64 {
    const epoch = try nextEpoch(ctx, computer);
    if (narrowing) markOf(ctx.state, computer).last_narrowing = epoch;
    return epoch;
}

fn markOf(state: *State, computer: ids.ComputerId) *state_mod.ComputerMark {
    return rowOf(&state.computer_marks, computer);
}

/// The helper of `computer` applied policy change `epoch` (`done`), or failed to: the computer's
/// confirmed number then rises as far as no change before it is under way or failed.
fn policyAnswered(ctx: *Ctx, computer: ids.ComputerId, epoch: u64, done: bool) Error!void {
    const mark = markOf(ctx.state, computer);
    if (done) {
        mark.done_max = @max(mark.done_max, epoch);
    } else {
        mark.fail(epoch);
    }
    try confirm(ctx, computer);
}

/// Raises `computer`'s confirmed policy number to the highest one applied below which no change
/// is under way, nor failed since a helper read its policy whole; and to that one at least.
fn confirm(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    const state = ctx.state;
    var pending: ?u64 = null;
    for (state.operations.constSlice()) |*op| {
        const epoch = policyEpoch(op, computer) orelse continue;
        pending = if (pending) |p| @min(p, epoch) else epoch;
    }
    const c = rowOf(&state.computers, computer);
    const reached = markOf(state, computer).confirmed(pending);
    if (reached <= c.acked_epoch) return;
    c.acked_epoch = reached;
    try emitEpochs(ctx, c);
}

/// The number of the policy change `op` makes on `computer`, when it makes one.
fn policyEpoch(op: *const Operation, computer: ids.ComputerId) ?u64 {
    const p = op.work.policyInfo() orelse return null;
    return if (p.computer == computer) p.epoch else null;
}

/// A helper launched with policy `epoch` read the whole of it from the lease: every change up to
/// it is applied, a failed one among them.
fn confirmWhole(ctx: *Ctx, computer: ids.ComputerId, epoch: u64) Error!void {
    markOf(ctx.state, computer).readWhole(epoch);
    try confirm(ctx, computer);
}

/// `computer` holds no value of a secret any more: it stopped, its helper gone with them.
fn dropHolders(state: *State, computer: ids.ComputerId) void {
    meta.removeWhereComputer(&state.holders, computer);
    for (state.operations.slice()) |*op| switch (op.work) {
        .delete_secret => |*w| removeId(&w.holders, computer),
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
}

fn removeId(list: anytype, id: anytype) void {
    var items = meta.sweep(list);
    while (items.next()) |item| {
        if (item.* != id) items.keep();
    }
    items.finish();
}

fn holderIndex(state: *const State, secret: ids.SecretId, computer: ids.ComputerId) ?usize {
    for (state.holders.constSlice(), 0..) |*h, i| {
        if (h.secret == secret and h.computer == computer) return i;
    }
    return null;
}

/// The helper `computer` starts is handed every secret attached to it, or being attached: each
/// is held from now on, and a deletion under way of one wipes it there too.
fn holdAttached(state: *State, computer: ids.ComputerId) void {
    for (state.attachments.constSlice()) |*a| {
        if (a.computer == computer) hold(state, a.secret, computer);
    }
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .attach_secret => |*w| if (w.change.computer == computer) hold(state, w.change.secret, computer),
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .detach_secret, .apply_extension, .grant_service, .revoke_service => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
}

fn hold(state: *State, secret: ids.SecretId, computer: ids.ComputerId) void {
    if (holderIndex(state, secret, computer) != null) return;
    // One row per secret and computer: the table has room for every pair.
    state.holders.appendAssumeCapacity(.{ .secret = secret, .computer = computer });
    for (state.operations.slice()) |*op| switch (op.work) {
        .delete_secret => |*w| if (w.secret == secret) {
            // At most one per computer: `holders` holds no pair twice.
            w.holders.appendAssumeCapacity(computer);
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
}

/// A computer stopped: it is stopped, and its run's links, ports and secrets' values went with it.
fn stopped(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    switch (rowOf(&ctx.state.computers, computer).state) {
        .stopped => {},
        .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => try setComputerState(ctx, computer, .stopped),
    }
    try endRun(ctx, computer, .gone);
    dropHolders(ctx.state, computer);
}

fn emitEpochs(ctx: *Ctx, c: *const api.ComputerRow) Error!void {
    try emit(ctx, .computer_epochs, .{
        .computer = c.id,
        .helper_gen = c.helper_gen,
        .policy_epoch = c.policy_epoch,
        .acked_epoch = c.acked_epoch,
    });
}

/// How a computer's run ends: a stop or a restore was asked, and its helper may still hold its
/// ports; or the computer is stopped and its helper gone with them.
const RunEnd = enum { asked, gone };

/// Ends what a computer's run held for programs inside it: its pending links are cancelled.
/// Once the run is gone, its open ports went with its helper, and its listeners with it; while a
/// stop or a restore is only asked, its open ports are closed by operations of their own
/// (`closeRunPorts`, `CloseAtStop`). A port being opened or closed is left to its operation,
/// which closes it once it ends, for the computer no longer listens.
fn endRun(ctx: *Ctx, computer: ids.ComputerId, how: RunEnd) Error!void {
    try cancelLinks(ctx, computer);
    const state = ctx.state;
    switch (how) {
        .asked => {},
        .gone => {
            var ports = meta.sweep(&state.ports);
            while (ports.next()) |p| {
                const open = switch (p.state) {
                    .open => true,
                    .opening, .closing => false,
                };
                if (p.computer == computer and open) {
                    try emit(ctx, .port_closed, .{ .port = p.id, .computer = p.computer });
                } else {
                    ports.keep();
                }
            }
            ports.finish();
            try clearListeners(ctx, computer);
        },
    }
    // A request held by the helper of the run ended with it: its line waits for the same
    // request sent again.
    for (state.ask_lines.slice(), 0..) |*line, at| {
        if (line.computer != computer) continue;
        switch (line.status) {
            .held => {
                line.status = .not_answered;
                try emitCopies(ctx, at);
            },
            .not_answered, .answered => {},
        }
    }
    // A close waiting to be asked again whose helper the run took with it ends now; one the end
    // of an operation retires ends once that end is told.
    if (!ctx.ending) try retireCloses(ctx, computer);
}

fn cancelLinks(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    const state = ctx.state;
    var links = meta.sweep(&state.links);
    while (links.next()) |link| {
        if (link.computer == computer) {
            try emit(ctx, .link_resolved, .{ .link = link.id, .outcome = .cancelled, .computer = computer });
        } else {
            links.keep();
        }
    }
    links.finish();
}

fn countOf(list: anytype, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (list.constSlice()) |*row| {
        if (row.computer == computer) n += 1;
    }
    return n;
}

/// Whether a narrowing of the network mode: what `to` allows, `from` allows too, and more.
fn narrows(from: api.NetworkMode, to: api.NetworkMode) bool {
    return switch (from) {
        .open => switch (to) {
            .open => false,
            .limited, .closed => true,
        },
        .limited => switch (to) {
            .open, .limited => false,
            .closed => true,
        },
        .closed => false,
    };
}

const HostKind = enum { allow, read };

/// Operations under way on host `host` of `computer` (for `allow` or `read` lists), and how
/// many of them add a host.
fn pendingHostKind(comptime kind: HostKind, state: *const State, computer: ids.ComputerId, host: *const api.Host) struct { same: bool, adds: usize } {
    var same = false;
    var adds: usize = 0;
    for (state.operations.constSlice()) |*op| {
        switch (kind) {
            .allow => switch (state_mod.touches(&op.work)) {
                .host => |h| if (h.computer == computer) {
                    if (h.allows) adds += 1;
                    if (h.host.eql(host)) same = true;
                },
                .computer, .fork, .network_mode, .read, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => {},
            },
            .read => switch (state_mod.touches(&op.work)) {
                .read => |r| if (r.computer == computer) {
                    if (r.reads) adds += 1;
                    if (r.host.eql(host)) same = true;
                },
                .computer, .fork, .network_mode, .host, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => {},
            },
        }
    }
    return .{ .same = same, .adds = adds };
}

/// Whether a widening of `computer`'s policy is under way: an allow, a read, or a mode that
/// narrows nothing. A change of policy reaches the helper whole, built from the hosts the
/// computer has when it is asked; a second widening asked meanwhile would be built without the
/// first and, applied after it, take it back out. So one waits for the other. A narrowing never
/// waits: it is wanted from its call on.
fn pendingPolicyWidening(state: *const State, computer: ids.ComputerId) bool {
    for (state.operations.constSlice()) |*op| {
        const p = op.work.policyInfo() orelse continue;
        if (!p.is_secret and !p.narrowing and p.computer == computer) return true;
    }
    return false;
}

/// Whether `work` widens a computer's policy and a narrowing asked after it passed it: the
/// narrowing's policy left out what the widening adds, so it is never taken in
/// (`ComputerMark.last_narrowing`).
fn passedWidening(state: *State, work: *const Work) bool {
    const p = work.policyInfo() orelse return false;
    if (p.is_secret or p.narrowing) return false;
    return markOf(state, p.computer).passed(p.epoch);
}

fn pendingMode(state: *const State, computer: ids.ComputerId) bool {
    for (state.operations.constSlice()) |*op| {
        switch (state_mod.touches(&op.work)) {
            .network_mode => |id| if (id == computer) return true,
            .computer, .fork, .host, .read, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => {},
        }
    }
    return false;
}

/// A change of a secret or of one of its attachments that a call asks for.
const SecretChange = union(enum) {
    attach: *const api.Attach,
    detach: api.Detach,
    delete: ids.SecretId,
};

/// Whether an attachment under way, of `secret` to `computer`, as `env_var` when it attaches,
/// would race with `change`.
fn attachmentRaces(change: SecretChange, secret: ids.SecretId, computer: ids.ComputerId, env_var: ?*const api.EnvVar) bool {
    switch (change) {
        .attach => |a| {
            if (a.secret == secret and a.computer == computer) return true;
            // Two secrets are never attached to one computer under one name.
            const pending_env = env_var orelse return false;
            return a.computer == computer and a.env_var.eql(pending_env);
        },
        .detach => |d| return d.secret == secret and d.computer == computer,
        .delete => |id| return id == secret,
    }
}

/// Whether an operation under way would race with `change`, and how many attachments are under
/// way.
fn pendingSecret(state: *const State, change: SecretChange) struct { conflict: bool, attaches: usize } {
    const secret = switch (change) {
        .attach => |a| a.secret,
        .detach => |d| d.secret,
        .delete => |id| id,
    };
    var conflict = false;
    var attaches: usize = 0;
    for (state.operations.constSlice()) |*op| {
        switch (state_mod.touches(&op.work)) {
            .secret => |id| if (id == secret) {
                conflict = true;
            },
            .attach => |a| {
                attaches += 1;
                if (attachmentRaces(change, a.secret, a.computer, a.env_var)) conflict = true;
            },
            .detach => |d| if (attachmentRaces(change, d.secret, d.computer, null)) {
                conflict = true;
            },
            .computer, .fork, .network_mode, .host, .read, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => {},
        }
    }
    return .{ .conflict = conflict, .attaches = attaches };
}

/// Whether any operation under way works on `computer`: on it, on one of its ports, or reading
/// it to make a fork.
fn pendingOnComputer(state: *const State, computer: ids.ComputerId) bool {
    for (state.operations.constSlice()) |*op| {
        const on = switch (state_mod.touches(&op.work)) {
            .computer, .network_mode, .restore, .link => |id| id == computer,
            .extension => |e| e.computer == computer,
            .fork => |f| f.fork == computer or f.source == computer,
            .host => |h| h.computer == computer,
            .read => |r| r.computer == computer,
            .rules => |r| r.computer == computer,
            .answer => |a| a.computer == computer,
            .attach => |a| a.computer == computer,
            .detach => |d| d.computer == computer,
            .checkpoint_being_made => |c| c.computer == computer,
            .port => |p| p.computer == computer,
            .service => |v| v.computer == computer,
            .secret => false,
        };
        if (on) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------------------------
// computers
// ---------------------------------------------------------------------------------------------

fn setup(ctx: *Ctx, a: *const api.Setup) Error!api.Reply {
    const state = ctx.state;
    // Every computer is a peer: any number are set up, each under a name of its own.
    for (state.computers.constSlice()) |*c| {
        if (c.name.eql(&a.name)) return refuse(.invalid_input);
    }
    if (state.computers.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const id = try nextId(ids.ComputerId, &state.next.computer);
    comptime if (@typeInfo(api.ComputerRow).@"struct".field_names.len != 17) {
        @compileError("update setup in-place init for ComputerRow fields");
    };
    const row = &state.computers.items[state.computers.len];
    row.id = id;
    row.name = a.name;
    row.state = .setting_up;
    row.network_mode = a.network_mode;
    row.last_checkpoint = null;
    row.parent_computer = null;
    row.parent_checkpoint = null;
    row.op = null;
    row.hosts.len = 0;
    row.read_hosts.len = 0;
    row.helper_gen = 0;
    row.policy_epoch = 0;
    row.acked_epoch = 0;
    row.ask_unlisted = false;
    row.ask_revision = 0;
    row.services.len = 0;
    row.pause_cause = null;
    try finishAddComputer(ctx);
    const op = try startOperation(ctx, &.{ .setup = .{
        .computer = id,
        .name = a.name,
        .network_mode = a.network_mode,
        .copy_in = a.copy_in,
    } });
    return accept(.{ .computer = .{ .op = op, .computer = id } });
}

/// Commits the computer row initialized in place at `state.computers.items[len]`.
fn finishAddComputer(ctx: *Ctx) Error!void {
    const row = &ctx.state.computers.items[ctx.state.computers.len];
    // The event tells a client everything about the new row but these, which are empty.
    std.debug.assert(row.last_checkpoint == null);
    std.debug.assert(row.hosts.len == 0);
    std.debug.assert(row.services.len == 0);
    std.debug.assert(row.pause_cause == null);
    std.debug.assert(row.helper_gen == 0);
    std.debug.assert(row.policy_epoch == 0);
    std.debug.assert(row.acked_epoch == 0);
    ctx.state.computers.len += 1;
    // Both tables have `limits.computers` rows, one per computer.
    ctx.state.computer_marks.appendAssumeCapacity(.init(row.id));
    try emit(ctx, .computer_added, .{
        .computer = row.id,
        .name = row.name,
        .state = row.state,
        .network_mode = row.network_mode,
        .parent_computer = row.parent_computer,
        .parent_checkpoint = row.parent_checkpoint,
        .op = row.op,
    });
}

/// What a start does before its driver is asked: each start launches the helper of the next
/// generation, so what an older one says of the computer is no longer heard, and the helper
/// launched is handed every secret attached to the computer.
fn launching(ctx: *Ctx, id: ids.ComputerId) Error!void {
    const state = ctx.state;
    const c = rowOf(&state.computers, id);
    // What an older helper reported is not the next one's.
    try clearListeners(ctx, id);
    c.helper_gen = markOf(state, id).nextHelperGen() catch |err| switch (err) {
        error.Overflow => return error.CountersExhausted,
    };
    try emitEpochs(ctx, c);
    holdAttached(state, id);
}

/// The start a setup's copy-in follows up, once the computer is set up: the same start a call
/// asks for of a stopped computer, carrying the copy-in it leads to.
fn startForCopyIn(ctx: *Ctx, id: ids.ComputerId, copy_in: api.ImportSpec) Error!Work {
    // The table moves a stopped computer on a start: read when compiling, so it cannot refuse.
    const moving = comptime moves.step(.start, .stopped).moves;
    try setComputerState(ctx, id, moving.during);
    try launching(ctx, id);
    return .{ .control = .{
        .control = .start,
        .computer = id,
        .before = .stopped,
        .helper_gen = rowOf(&ctx.state.computers, id).helper_gen,
        .policy_epoch = ctx.state.rowPolicyEpoch(id),
        .save = null,
        .copy_in = copy_in,
    } };
}

/// `computers.import`: a file or a folder of your Mac copied into a running computer, once. The
/// import holds the computer until it ends, like a checkpoint being taken.
fn importFiles(ctx: *Ctx, a: *const api.ImportFiles) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state) or c.op != null) return refuse(.operation_under_way);
    switch (c.state) {
        .running => {},
        .setting_up, .stopped, .starting, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => return refuse(.invalid_state),
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, &.{ .import_files = .{ .computer = a.computer, .spec = a.spec } });
    return accept(.{ .op = op });
}

/// Whether an import holds `computer`.
fn importHolds(state: *const State, computer: *const api.ComputerRow) bool {
    const held = computer.op orelse return false;
    const op = &state.operations.items[state_mod.indexOf(&state.operations, held) orelse return false];
    return switch (op.work) {
        .import_files => true,
        .setup, .fork, .control, .restore, .create_checkpoint, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host => false,
        .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .apply_extension => false,
        .grant_service, .revoke_service => false,
    };
}

fn control(ctx: *Ctx, id: ids.ComputerId, control_kind: moves.Control) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, id) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (c.op != null) return refuse(.operation_under_way);
    switch (control_kind) {
        // A computer is dropped only with nothing under way on it.
        .drop => if (pendingOnComputer(state, id)) return refuse(.operation_under_way),
        .start, .stop, .pause, .@"resume" => {},
    }
    const moving = switch (moves.step(control_kind, c.state)) {
        .moves => |m| m,
        .refused => |code| return refuse(code),
    };
    // A stop closes each open port of the computer by an operation of its own, started with it.
    const closes = switch (control_kind) {
        .stop => openPortsOf(state, id),
        .start, .pause, .@"resume", .drop => 0,
    };
    if (!roomForOperations(ctx, 1 + closes)) return refuse(.table_full);
    const before = c.state;
    try setComputerState(ctx, id, moving.during);
    var save: ?state_mod.Save = null;
    switch (control_kind) {
        .start => try launching(ctx, id),
        .stop => try endRun(ctx, id, .asked),
        // A drop takes a checkpoint first, so the computer's last stretch ends at one.
        .drop => save = .{ .checkpoint = try nextId(ids.CheckpointId, &state.next.checkpoint), .taken = false },
        .pause, .@"resume" => {},
    }
    const op = try startOperation(ctx, &.{
        .control = .{
            .control = control_kind,
            .computer = id,
            .before = before,
            .helper_gen = c.helper_gen,
            // A widening under way is not in the row: the helper launched is given the policy the
            // row holds, and the widening applied to it after.
            .policy_epoch = ctx.state.rowPolicyEpoch(id),
            .save = save,
        },
    });
    switch (control_kind) {
        .stop => try closeRunPorts(ctx, id),
        .start, .pause, .@"resume", .drop => {},
    }
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// network
// ---------------------------------------------------------------------------------------------

/// A change of policy that narrows what a computer may do is in force from your call on, and is
/// never undone by a driver that fails (`NarrowingNotRolledBack`): the helper confirms it, or
/// its network stack is ended. One that widens is in force once the helper applied it.
fn setMode(ctx: *Ctx, a: api.SetMode) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &ctx.state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (pendingMode(ctx.state, a.computer)) return refuse(.operation_under_way);
    const narrowing = narrows(c.network_mode, a.mode);
    if (!narrowing and pendingPolicyWidening(ctx.state, a.computer)) return refuse(.operation_under_way);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    if (narrowing) {
        c.network_mode = a.mode;
        try emit(ctx, .network_mode, a);
        // A closed computer opens no link.
        switch (a.mode) {
            .closed => try cancelLinks(ctx, a.computer),
            .open, .limited => {},
        }
        try carryAskWidenings(ctx, a.computer);
    }
    const epoch = try commitPolicyEpoch(ctx, a.computer, narrowing);
    const op = try startOperation(ctx, &.{ .set_mode = .{ .change = a, .epoch = epoch, .narrowing = narrowing } });
    return accept(.{ .op = op });
}

fn addHost(comptime kind: HostKind, ctx: *Ctx, a: *const api.HostChange) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &ctx.state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    const pending = pendingHostKind(kind, ctx.state, a.computer, &a.host);
    if (pending.same) return refuse(.operation_under_way);
    const list = switch (kind) {
        .allow => &c.hosts,
        .read => &c.read_hosts,
    };
    const limit = switch (kind) {
        .allow => limits.allowed_hosts_per_computer,
        .read => limits.read_hosts_per_computer,
    };
    if (state_mod.hostIndex(list.constSlice(), &a.host) != null) return accept(.unchanged);
    if (pendingPolicyWidening(ctx.state, a.computer)) return refuse(.operation_under_way);
    // Hosts being added count against the table, so their completion always has room.
    if (list.len + pending.adds >= limit or !roomForOperation(ctx)) return refuse(.table_full);
    const epoch = try nextEpoch(ctx, a.computer);
    const work: Work = switch (kind) {
        .allow => .{ .allow_host = .{ .change = a.*, .epoch = epoch } },
        .read => .{ .read_host = .{ .change = a.*, .epoch = epoch } },
    };
    const op = try startOperation(ctx, &work);
    return accept(.{ .op = op });
}

fn removeHost(comptime kind: HostKind, ctx: *Ctx, a: *const api.HostChange) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &ctx.state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (pendingHostKind(kind, ctx.state, a.computer, &a.host).same) return refuse(.operation_under_way);
    const list = switch (kind) {
        .allow => &c.hosts,
        .read => &c.read_hosts,
    };
    const at = state_mod.hostIndex(list.constSlice(), &a.host) orelse return accept(.unchanged);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    list.orderedRemove(at);
    switch (kind) {
        .allow => try emit(ctx, .host_revoked, a.*),
        .read => try emit(ctx, .host_unread, a.*),
    }
    try carryAskWidenings(ctx, a.computer);
    const epoch = try commitPolicyEpoch(ctx, a.computer, true);
    const work: Work = switch (kind) {
        .allow => .{ .revoke_host = .{ .change = a.*, .epoch = epoch, .narrowing = true } },
        .read => .{ .unread_host = .{ .change = a.*, .epoch = epoch, .narrowing = true } },
    };
    const op = try startOperation(ctx, &work);
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// services (`host-service-channel`)
// ---------------------------------------------------------------------------------------------

/// Operations under way on service `port` of `computer`, and how many of them grant one.
fn pendingService(state: *const State, computer: ids.ComputerId, port: u16) struct { same: bool, grants: usize } {
    var same = false;
    var grants: usize = 0;
    for (state.operations.constSlice()) |*op| {
        switch (state_mod.touches(&op.work)) {
            .service => |s| if (s.computer == computer) {
                if (s.grants) grants += 1;
                if (s.port == port) same = true;
            },
            .computer, .fork, .network_mode, .host, .read, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension => {},
        }
    }
    return .{ .same = same, .grants = grants };
}

/// Grants `a.computer` a channel to `127.0.0.1:a.port` of your Mac: a widening, in the row once
/// its helper applied it, with the number of its policy as the grant's id. Only your call grants
/// one (`GrantNeedsYou`). A port below 1024, one the computer is granted already, one that is the
/// Mac side of any computer's port, or a ninth is refused.
fn grantService(ctx: *Ctx, a: *const api.ServiceGrantChange) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (a.port < input.service_port_min) return refuse(.invalid_port);
    const pending = pendingService(state, a.computer, a.port);
    if (pending.same) return refuse(.operation_under_way);
    if (state_mod.serviceIndex(c, a.port) != null) return refuse(.service_granted);
    if (hostPortTaken(state, a.port)) return refuse(.port_busy);
    if (pendingPolicyWidening(state, a.computer)) return refuse(.operation_under_way);
    // Grants under way count against the list, so their completion always has room.
    if (c.services.len + pending.grants >= api.services_max or !roomForOperation(ctx)) return refuse(.table_full);
    const epoch = try nextEpoch(ctx, a.computer);
    const op = try startOperation(ctx, &.{ .grant_service = .{ .change = a.*, .epoch = epoch } });
    return accept(.{ .op = op });
}

/// Revokes a service: a narrowing, out of the row from the call on and in force once the helper
/// cut every call the grant let through (`RevokeAckedOnlyAfterCut`).
fn revokeService(ctx: *Ctx, a: *const api.ServiceRef) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (pendingService(state, a.computer, a.port).same) return refuse(.operation_under_way);
    const at = state_mod.serviceIndex(c, a.port) orelse return refuse(.unknown_service);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    c.services.orderedRemove(at);
    try emit(ctx, .service_revoked, a.*);
    try carryAskWidenings(ctx, a.computer);
    const epoch = try commitPolicyEpoch(ctx, a.computer, true);
    const op = try startOperation(ctx, &.{ .revoke_service = .{ .change = a.*, .epoch = epoch, .narrowing = true } });
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// rules and asks (`allow-hold-or-deny`, `held-requests-and-asks`, `limited-ask-unlisted-hosts`)
// ---------------------------------------------------------------------------------------------

fn ruleIndex(state: *const State, computer: ids.ComputerId, id: *const api.RuleId) ?usize {
    for (state.rules.constSlice(), 0..) |*r, i| {
        if (r.computer == computer and r.rule.id.eql(id)) return i;
    }
    return null;
}

fn sameRule(a: *const api.Rule, b: *const api.Rule) bool {
    return a.eql(b);
}

/// Whether a rule edit narrows what the computer may do. A narrowing is in force from the call
/// on; a widening once the helper applied it. A rule on requests that holds or denies added
/// narrows. A tool rule or a service rule that denies added narrows; one that allows or holds
/// widens, as a tool or a call no rule matches is denied. A rule taken out narrows unless what it
/// held or denied can then pass (`ruleOutWidens`). Asking on unlisted hosts turned off narrows.
fn ruleEditNarrows(state: *const State, computer: ids.ComputerId, edit: *const api.RuleEdit) bool {
    return switch (edit.*) {
        .add => |*r| switch (r.action) {
            .allow => false,
            .hold => if (r.service != 0) false else switch (r.tool) {
                .none => true,
                .any, .equals, .versioned_prefix => false,
            },
            .deny => true,
        },
        .remove => |*id| if (ruleIndex(state, computer, id)) |i|
            !ruleOutWidens(state, computer, &state.rules.items[i].rule, .{ .rule = id })
        else
            false,
        .ask_unlisted => |on| !on,
    };
}

const RuleTarget = union(enum) {
    rule: *const api.RuleId,
    ask_unlisted,
    none,
};

fn ruleTarget(edit: *const api.RuleEdit) RuleTarget {
    return switch (edit.*) {
        .add => |*r| .{ .rule = &r.id },
        .remove => |*id| .{ .rule = id },
        .ask_unlisted => .ask_unlisted,
    };
}

/// Rule changes of `computer` under way: whether one touches `target`; and how many rules being
/// added, of this computer and of all, are not in the table yet. An extension's install or enable
/// under way adds the rules staged for it.
fn pendingRules(state: *const State, computer: ids.ComputerId, target: RuleTarget) struct { same: bool, adds_here: usize, adds: usize } {
    var same = false;
    var adds_here: usize = 0;
    var adds: usize = 0;
    for (state.operations.constSlice()) |*op| {
        const w = switch (op.work) {
            .change_rules => |*w| w,
            .apply_extension => |*w| {
                const staged = state.stagedOf(&w.change) orelse continue;
                for (staged.items.constSlice()) |*item| switch (item.*) {
                    .rule => |*r| {
                        adds += 1;
                        if (w.change.computer != computer) continue;
                        adds_here += 1;
                        same = same or switch (target) {
                            .rule => |id| r.id.eql(id),
                            .ask_unlisted, .none => false,
                        };
                    },
                    .host, .read_host => {},
                };
                continue;
            },
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .answer_ask, .grant_service, .revoke_service => continue,
            .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => continue,
        };
        const widening_add = !w.narrowing and switch (w.change.edit) {
            .add => true,
            .remove, .ask_unlisted => false,
        };
        if (widening_add) adds += 1;
        if (w.change.computer != computer) continue;
        if (widening_add) adds_here += 1;
        same = same or switch (target) {
            .rule => |id| switch (w.change.edit) {
                .add => |*r| r.id.eql(id),
                .remove => |*rid| rid.eql(id),
                .ask_unlisted => false,
            },
            .ask_unlisted => switch (w.change.edit) {
                .ask_unlisted => true,
                .add, .remove => false,
            },
            .none => false,
        };
    }
    return .{ .same = same, .adds_here = adds_here, .adds = adds };
}

fn rulesOf(state: *const State, computer: ids.ComputerId) usize {
    return countOf(&state.rules, computer);
}

/// Takes a rule edit into the computer's rules, and tells it.
fn takeRuleEdit(ctx: *Ctx, computer: ids.ComputerId, edit: *const api.RuleEdit) Error!void {
    const state = ctx.state;
    switch (edit.*) {
        .add => |*r| {
            // Room was kept when the call was accepted.
            state.rules.appendAssumeCapacity(.{ .computer = computer, .rule = r.* });
            try emit(ctx, .rule_added, .{ .computer = computer, .rule = r.* });
        },
        .remove => |*id| if (ruleIndex(state, computer, id)) |i| {
            state.rules.orderedRemove(i);
            try emit(ctx, .rule_removed, .{ .computer = computer, .id = id.* });
        },
        .ask_unlisted => |on| {
            rowOf(&state.computers, computer).ask_unlisted = on;
            try emit(ctx, .ask_unlisted, .{ .computer = computer, .on = on });
        },
    }
}

/// A rule added or removed, or asking on unlisted hosts turned on or off: a policy change of its
/// own, numbered like any other (`rules-are-data`, `rule-carries-its-data`).
fn changeRules(ctx: *Ctx, computer: ids.ComputerId, edit: api.RuleEdit) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    const pending = pendingRules(state, computer, ruleTarget(&edit));
    if (pending.same) return refuse(.operation_under_way);
    switch (edit) {
        .add => |*r| if (ruleIndex(state, computer, &r.id)) |at| {
            // An id names one rule: the same rule again changes nothing, another is refused.
            return if (sameRule(&state.rules.items[at].rule, r)) accept(.unchanged) else refuse(.invalid_input);
        },
        .remove => |*id| if (ruleIndex(state, computer, id) == null) return accept(.unchanged),
        .ask_unlisted => |on| if (c.ask_unlisted == on) return accept(.unchanged),
    }
    const narrowing = ruleEditNarrows(state, computer, &edit);
    if (!narrowing and pendingPolicyWidening(state, computer)) return refuse(.operation_under_way);
    switch (edit) {
        // Rules being added count against the tables, so their completion always has room.
        .add => if (rulesOf(state, computer) + pending.adds_here >= limits.rules_per_computer or
            state.rules.len + pending.adds >= limits.rules) return refuse(.table_full),
        .remove, .ask_unlisted => {},
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    if (narrowing) {
        try carryAskWidenings(ctx, computer);
        try takeRuleEdit(ctx, computer, &edit);
    }
    const epoch = try commitPolicyEpoch(ctx, computer, narrowing);
    const op = try startOperation(ctx, &.{ .change_rules = .{ .change = .{ .computer = computer, .edit = edit }, .epoch = epoch, .narrowing = narrowing } });
    return accept(.{ .op = op });
}

/// The next number of `computer`'s open ask, which the changed line carries.
fn nextAskRevision(state: *State, computer: ids.ComputerId) Error!u64 {
    const c = rowOf(&state.computers, computer);
    c.ask_revision = try count(c.ask_revision);
    return c.ask_revision;
}

/// Tells clients a line's status changed, or that it is shown now: the computer's ask takes a
/// new revision, so an answer given on the ask before it is refused. A line not shown yet says
/// nothing.
fn emitLine(ctx: *Ctx, index: usize) Error!void {
    if (!ctx.state.ask_times.items[index].shown) {
        ctx.out.changed = true;
        return;
    }
    const line = &ctx.state.ask_lines.items[index];
    line.revision = try nextAskRevision(ctx.state, line.computer);
    try emit(ctx, .ask_line, line.*);
}

/// Tells clients a shown line changed in nothing you answer on: its copies, or whether a copy is
/// held now, either way answered the same. The ask keeps its revision, so an answer given on it
/// still holds.
fn emitCopies(ctx: *Ctx, index: usize) Error!void {
    ctx.out.changed = true;
    if (!ctx.state.ask_times.items[index].shown) return;
    try emit(ctx, .ask_line, ctx.state.ask_lines.items[index]);
}

fn closeLine(ctx: *Ctx, index: usize) Error!void {
    const state = ctx.state;
    const computer = state.ask_lines.items[index].computer;
    const fingerprint = state.ask_lines.items[index].fingerprint;
    const line_no = state.ask_lines.items[index].line;
    const shown = state.ask_times.items[index].shown;
    state.ask_lines.orderedRemove(index);
    state.ask_times.orderedRemove(index);
    ctx.out.changed = true;
    // A line never shown closes as it was: unseen.
    if (!shown) return;
    const revision = try nextAskRevision(state, computer);
    try emit(ctx, .ask_line_closed, .{ .computer = computer, .fingerprint = fingerprint, .line = line_no, .revision = revision });
}

/// Shows the lines whose gathering time passed (`asks-for-a-burst`), at most `most`, and returns
/// how many: the deadline asks for the clock again at once for the rest.
fn showGathered(ctx: *Ctx, most: usize) Error!usize {
    const state = ctx.state;
    var shown_now: usize = 0;
    for (state.ask_times.slice(), 0..) |*t, i| {
        if (shown_now == most) break;
        if (t.shown or checked.addClamped(t.first_ns, state.ask_gather_ns) > state.awake_ns) continue;
        t.shown = true;
        try emitLine(ctx, i);
        shown_now += 1;
    }
    return shown_now;
}

/// Takes in now the rules Allow & add answers are adding to `computer`, before a narrowing asked
/// after them: the narrowing's policy is built from the rows and would leave them out
/// (`ComputerMark.last_narrowing`), so an answer's rule would be lost unseen. Each is in force from
/// now on, as a narrowing's change is, and asked until it holds.
fn carryAskWidenings(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    for (ctx.state.operations.slice()) |*op| switch (op.work) {
        .change_rules => |*w| {
            if (w.narrowing or w.change.computer != computer) continue;
            switch (w.change.edit) {
                .add => |*r| {
                    if (!std.mem.startsWith(u8, r.id.slice(), "ask-") or ruleIndex(ctx.state, computer, &r.id) != null) continue;
                    try takeRuleEdit(ctx, computer, &w.change.edit);
                    w.narrowing = true;
                },
                .remove, .ask_unlisted => {},
            }
        },
        // An install or an enable under way waits no widening: none is under way beside it.
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .answer_ask, .apply_extension, .grant_service, .revoke_service => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
}

/// Sets a line of a computer's ask aside. One whose request ended unanswered closes, and the same
/// request sent again opens a new line. One answered is withdrawn: its answer becomes a Deny (an
/// Always deny stays one), sent to the helper, which uses up any yes it keeps for the line, so
/// the same request sent again is never let through unasked; the line closes once the helper
/// says so. One whose request still waits is not set aside: it waits for your answer.
fn dismissAsk(ctx: *Ctx, a: *const api.AskDismiss) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.computers, a.computer) == null) return refuse(.unknown_computer);
    const at = state_mod.askLineIndex(state.ask_lines.constSlice(), a.computer, &a.fingerprint) orelse return refuse(.expired);
    const line = &state.ask_lines.items[at];
    if (line.line != a.line or !state.ask_times.items[at].shown) return refuse(.expired);
    switch (line.status) {
        .not_answered => {},
        .held => return refuse(.operation_under_way),
        .answered => return withdrawAnswer(ctx, at, a),
    }
    try closeLine(ctx, at);
    return accept(.{ .ask_dismissed = a.* });
}

/// Withdraws the answer of the answered line at `at`, set aside by `a`: see `dismissAsk`. An
/// answer of the line on its way sends the Deny once it ends, or, refused while the helper holds
/// nothing of the line, closes it (`finish`).
fn withdrawAnswer(ctx: *Ctx, at: usize, a: *const api.AskDismiss) Error!api.Reply {
    const state = ctx.state;
    const line = &state.ask_lines.items[at];
    // A computer being made or dropped takes no answer, as `answerAsk` says.
    if (moves.beingMadeOrDropped(rowOf(&state.computers, line.computer).state)) return refuse(.operation_under_way);
    const under_way = answerUnderWay(state, line.computer, line.line);
    if (!under_way and !roomForOperation(ctx)) return refuse(.table_full);
    const action: api.AskAction = if (line.answer) |answer| switch (answer) {
        .deny, .always_deny => answer,
        .allow_once, .allow_and_add => .deny,
    } else .deny;
    if (!state.ask_times.items[at].set_aside) {
        state.ask_times.items[at].set_aside = true;
        ctx.out.changed = true;
    }
    if (line.answer != action) {
        line.answer = action;
        state.ask_times.items[at].answer_version = answerVersion(state, line.computer, line);
        try emitLine(ctx, at);
    }
    if (under_way) return accept(.{ .ask_dismissed = a.* });
    const work = answerAgain(state, at, action) orelse return accept(.{ .ask_dismissed = a.* });
    return accept(.{ .op = try startOperation(ctx, &work) });
}

/// How many lines `computer`'s ask holds.
fn askLinesOf(state: *const State, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (state.ask_lines.constSlice()) |*l| {
        if (l.computer == computer) n += 1;
    }
    return n;
}

/// The oldest line of `computer` whose request ended unanswered: the line a new one replaces
/// once the computer holds its share.
fn oldestNotAnswered(state: *const State, computer: ids.ComputerId) ?usize {
    var oldest: ?usize = null;
    for (state.ask_lines.constSlice(), state.ask_times.constSlice(), 0..) |*l, *t, i| {
        if (l.computer != computer) continue;
        switch (l.status) {
            .not_answered => {},
            .held, .answered => continue,
        }
        if (oldest) |o| {
            if (t.last_ns >= state.ask_times.items[o].last_ns) continue;
        }
        oldest = i;
    }
    return oldest;
}

/// When the yes of a line may first be taken for one no request used (`limits.ask_yes_unused_ns`); null
/// for a line that holds no Allow once, or whose answer is on its way. An Allow & add closes with its
/// rule.
fn yesUnusedFrom(state: *const State, at: usize) ?u64 {
    const line = &state.ask_lines.items[at];
    switch (line.status) {
        .answered => {},
        .held, .not_answered => return null,
    }
    switch (line.answer orelse return null) {
        .allow_once => {},
        .allow_and_add, .deny, .always_deny => return null,
    }
    if (answerUnderWay(state, line.computer, line.line)) return null;
    return checked.addClamped(state.ask_times.items[at].last_ns, limits.ask_yes_unused_ns);
}

/// The oldest line of `computer` answered Allow once whose yes no request used.
fn oldestUnusedYes(state: *const State, computer: ids.ComputerId) ?usize {
    var oldest: ?usize = null;
    for (state.ask_lines.constSlice(), state.ask_times.constSlice(), 0..) |*l, *t, i| {
        if (l.computer != computer) continue;
        if ((yesUnusedFrom(state, i) orelse continue) > state.awake_ns) continue;
        if (oldest) |o| {
            if (t.last_ns >= state.ask_times.items[o].last_ns) continue;
        }
        oldest = i;
    }
    return oldest;
}

/// Whether an answer to `line` of `computer` is on its way to the helper now.
fn answerUnderWay(state: *const State, computer: ids.ComputerId, line: u32) bool {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .answer_ask => |*w| if (w.computer == computer and w.line == line) return true,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
    return false;
}

/// The rule version an Allow once or a Deny is given under: the helper's own when it held the
/// request, or a narrowing asked since, which the helper takes before the answer
/// (`AnswerVersionFence`). A secret attached or a widening that failed raises the computer's
/// number without changing the helper's rules: the answer never waits for them.
fn answerVersion(state: *const State, computer: ids.ComputerId, line: *const api.AskLineRow) u64 {
    const c = &state.computers.items[state_mod.indexOf(&state.computers, computer) orelse return line.rule_version];
    var version = line.rule_version;
    for (state.operations.constSlice()) |*op| {
        const p = op.work.policyInfo() orelse continue;
        if (!p.is_secret and p.narrowing and p.computer == computer) version = @max(version, p.epoch);
    }
    // Never past the computer's own number, whatever a helper said.
    return @min(version, c.policy_epoch);
}

/// Sends the answer of an answered line again, the same, under the version it was given
/// under: the helper says the yes is spent, or keeps it, never applies it twice
/// (`YesSpentOnce`).
fn resendAnswer(ctx: *Ctx, at: usize, action: api.AskAction) Error!void {
    // With no room for it, it waits for the next copy.
    if (!roomForOperation(ctx)) return;
    if (answerAgain(ctx.state, at, action)) |work| {
        _ = try startOperation(ctx, &work);
    } else {
        // One on its way already sends the line's answer.
    }
}

/// The answer of the line at `at` sent again as `action`, to start once the operation that
/// ends now is told finished; none while one is on its way for the line.
fn answerAgain(state: *const State, at: usize, action: api.AskAction) ?Work {
    const line = &state.ask_lines.items[at];
    if (answerUnderWay(state, line.computer, line.line)) return null;
    return .{ .answer_ask = .{
        .computer = line.computer,
        .fingerprint = line.fingerprint,
        .line = line.line,
        .action = action,
        .version = state.ask_times.items[at].answer_version,
    } };
}

/// Withdraws at the helper the Allow & add of the line whose rule `id` names, the rule having
/// failed: a Deny of the line under the helper's own version uses up the yes it may keep
/// waiting for that rule, which a later rule change would otherwise let through. The line
/// closes once the helper says so. Returns the Deny to send, unless an answer of the line is
/// on its way: that one sends it once it ends.
fn withdrawAdd(ctx: *Ctx, computer: ids.ComputerId, id: *const api.RuleId) Error!?Work {
    const state = ctx.state;
    for (state.ask_lines.slice(), 0..) |*line, at| {
        if (line.computer != computer or !askRuleId(line.line).eql(id)) continue;
        switch (line.status) {
            .answered => {},
            .held, .not_answered => return null,
        }
        // Only an Allow & add waits on its rule; any other answer stands.
        const added = if (line.answer) |answer| switch (answer) {
            .allow_and_add => true,
            .allow_once, .deny, .always_deny => false,
        } else false;
        if (!added) return null;
        line.answer = .deny;
        state.ask_times.items[at].answer_version = answerVersion(state, computer, line);
        try emitLine(ctx, at);
        return answerAgain(state, at, .deny);
    }
    return null;
}

/// A request held for your answer: it opens a line of the computer's ask, or joins the open line
/// of its fingerprint, so a burst of copies is one line (`ApprovalBindsExactBody`). The helper
/// counts the copies it holds, so a request told again after the engine's connection came back
/// changes nothing.
fn heldSeen(ctx: *Ctx, index: usize, h: *const input.Held) Error!void {
    const state = ctx.state;
    const c = &state.computers.items[index];
    // A request an older helper holds, or one held while the computer does not listen, says
    // nothing of the run there is now.
    if (h.helper_gen != c.helper_gen or !moves.listens(c.state)) return;
    if (state_mod.askLineIndex(state.ask_lines.constSlice(), h.computer, &h.fingerprint)) |at| {
        const line = &state.ask_lines.items[at];
        const t = &state.ask_times.items[at];
        const stale = switch (line.status) {
            .not_answered => checked.subClamped(state.awake_ns, t.last_ns) >= limits.ask_rejoin_ns,
            .held, .answered => false,
        };
        if (!stale) {
            const time_changed = t.last_ns != state.awake_ns;
            t.last_ns = state.awake_ns;
            const more = h.copies > line.copies;
            if (more) line.copies = h.copies;
            switch (line.status) {
                .not_answered => {
                    line.status = .held;
                    return emitCopies(ctx, at);
                },
                .held, .answered => {},
            }
            if (more) {
                try emitCopies(ctx, at);
            } else if (time_changed) {
                ctx.out.changed = true;
            }
            switch (line.status) {
                // Your answer is on its way, or its yes was never confirmed spent: it is sent
                // again, and the helper says which.
                .answered => if (line.answer) |action| try resendAnswer(ctx, at, action),
                .held, .not_answered => {},
            }
            return;
        }
        // A line left unanswered long ago is not this request's any more: it closes, and the
        // copy opens a new one.
        try closeLine(ctx, at);
    }
    // A computer holding its share makes room with its oldest line not answered, or else with its
    // oldest yes no request used, which is taken back at the helper: the same request sent again is
    // asked about again. One whose lines all wait shows no new line. A helper that is told `taken` says
    // the request again until there is room (`fateOf`); one of an older helper ends at Ravine's limit.
    var taken_back: ?Work = null;
    if (askLinesOf(state, h.computer) >= limits.ask_lines_per_computer) {
        if (oldestNotAnswered(state, h.computer)) |oldest| {
            try closeLine(ctx, oldest);
        } else if (oldestUnusedYes(state, h.computer)) |unused| {
            if (!roomForOperation(ctx) or !newRule(ctx)) return;
            const line = &state.ask_lines.items[unused];
            state.ask_times.items[unused].answer_version = answerVersion(state, h.computer, line);
            taken_back = answerAgain(state, unused, .deny);
            try closeLine(ctx, unused);
        } else {
            return;
        }
    }
    // A full table shows no new line either.
    if (state.ask_lines.isFull()) return;
    const line_no = state.next_ask_line;
    state.next_ask_line = checked.add(u32, line_no, 1) catch |err| switch (err) {
        error.Overflow => return error.CountersExhausted,
    };
    state.ask_lines.appendAssumeCapacity(.{
        .computer = h.computer,
        .fingerprint = h.fingerprint,
        .line = line_no,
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
    // Shown at once when nothing is gathered; else once the burst's time passed (`showGathered`).
    state.ask_times.appendAssumeCapacity(.{ .computer = h.computer, .line = line_no, .first_ns = state.awake_ns, .last_ns = state.awake_ns, .shown = state.ask_gather_ns == 0 });
    try emitLine(ctx, state.ask_lines.len - 1);
    // Should this Deny never reach the helper, the yes it keeps lets one exact copy through, as you said.
    if (taken_back) |*work| _ = try startOperation(ctx, work);
}

/// The yes of a line was spent, or a deny used it up: the line is done and closes.
fn yesSpent(ctx: *Ctx, at: usize, y: *const input.YesSpent) Error!void {
    // The yes of a line before this one changes nothing of this one, and an older helper says
    // nothing of the run there is now (`StaleAnswerIgnored`).
    if (ctx.state.ask_lines.items[at].line != y.line) return;
    if (!helperIs(ctx.state, y.computer, y.helper_gen)) return;
    try closeLine(ctx, at);
}

/// Whether `gen` is `computer`'s helper now.
fn helperIs(state: *const State, computer: ids.ComputerId, gen: u32) bool {
    const c = &state.computers.items[state_mod.indexOf(&state.computers, computer) orelse return false];
    return c.helper_gen == gen;
}

/// A held request ended unanswered: its line stays open, so the same request sent again passes
/// once you allow it.
fn holdEnded(ctx: *Ctx, at: usize, e: *const input.HoldEnded) Error!void {
    const state = ctx.state;
    if (!helperIs(state, e.computer, e.helper_gen)) return;
    switch (e.how) {
        .limit, .closed, .stopped => {},
        // A rule decides the request, now and the next time it is sent: there is nothing left to ask
        // about. Of a line you answered, the yes it used up closes it.
        .rule => switch (state.ask_lines.items[at].status) {
            .held => {
                if (newRule(ctx)) try closeLine(ctx, at);
                return;
            },
            .not_answered, .answered => return,
        },
        // The yes your deny used up closes the line. Another copy went on with the yes.
        .you, .other_copy => return,
    }
    const line = &state.ask_lines.items[at];
    switch (line.status) {
        .held => {
            line.status = .not_answered;
            try emitCopies(ctx, at);
        },
        .not_answered, .answered => {},
    }
}

/// The id of the rule an answer adds for the line's host: one per line, never given twice.
fn askRuleId(line: u32) api.RuleId {
    var buf: [api.RuleId.capacity]u8 = undefined;
    // "ask-" and at most ten digits fit the id's bound, so neither failure is met.
    const text = std.fmt.bufPrint(&buf, "ask-{d}", .{line}) catch |err| switch (err) {
        error.NoSpaceLeft => return .{},
    };
    return api.RuleId.init(text) catch |err| switch (err) {
        error.TooLong => .{},
    };
}

fn ruleReason(comptime text: []const u8) api.RuleReason {
    comptime std.debug.assert(text.len <= api.RuleReason.capacity);
    var r: api.RuleReason = .{};
    @memcpy(r.bytes[0..text.len], text);
    r.len = text.len;
    return r;
}

/// Your answer to one line of a computer's ask, given on the ask as you saw it (`ask_revision`):
/// an answer to an older one is refused. Allow & add and Always deny add a rule for the host, and
/// the answer carries that rule's number, so the helper takes it only under that rule
/// (`AnswerVersionFence`).
/// The rule an answer to `line` adds: `ask-<line>`, of `action`, on its host. A line a tool
/// rule holds names the tool: Always deny denies that tool on the host, and the host's other
/// calls go on. A kind no rule can name (`input.validToolKind`), or one whose bytes were replaced
/// (`?`) or masked of a secret (`*`), is denied as any tool of the host so the deny never misses.
fn askRule(line: *const api.AskLineRow, action: api.RuleAction) api.Rule {
    const tool: api.ToolMatch = if (line.tool.len == 0)
        .none
    else if (input.validToolKind(line.tool.slice()) and std.mem.indexOfAny(u8, line.tool.slice(), "?*") == null)
        .{ .equals = line.tool }
    else
        .any;
    return .{
        .id = askRuleId(line.line),
        .action = action,
        .host = line.host,
        .method = .{},
        .path = .{},
        .reason = switch (action) {
            .allow => ruleReason("allowed from an ask"),
            .hold, .deny => ruleReason("always denied from an ask"),
        },
        .tool = tool,
    };
}

fn answerAsk(ctx: *Ctx, a: *const api.AskAnswer) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    const at = state_mod.askLineIndex(state.ask_lines.constSlice(), a.computer, &a.fingerprint) orelse return refuse(.expired);
    if (state.ask_lines.items[at].line != a.line or a.revision != c.ask_revision) return refuse(.expired);
    // A line not shown yet was answered on no ask anyone saw.
    if (!state.ask_times.items[at].shown) return refuse(.expired);
    switch (state.ask_lines.items[at].status) {
        .held, .not_answered => {},
        .answered => return refuse(.operation_under_way),
    }
    // A held call to a service is answered once: no rule is added from it
    // (`operation-of-a-request`), and none from a host whose name no rule can hold.
    switch (a.action) {
        .allow_and_add, .always_deny => {
            const host = state.ask_lines.items[at].host.slice();
            if (state.ask_lines.items[at].service != 0 or !input.validHost(host)) return refuse(.once_only);
            if (!input.olderTakesHost(host) and !newRule(ctx)) return refuse(.once_only);
        },
        .allow_once, .deny => {},
    }
    // Allow & add lists a host that asking on unlisted hosts held. On a line a rule holds, the
    // allow it adds would never win over that hold (`deny-beats-hold-beats-allow`): refused.
    switch (a.action) {
        .allow_and_add => if (state.ask_lines.items[at].rule.len > 0) return refuse(.invalid_input),
        .allow_once, .deny, .always_deny => {},
    }
    var adds: ?api.RuleAction = switch (a.action) {
        .allow_and_add => .allow,
        .always_deny => .deny,
        .allow_once, .deny => null,
    };
    // A line answered again, its first answer lost on the way, may hold its rule already: the
    // same rule again changes nothing, and another is refused, as a rule's id names one rule.
    if (adds) |action| {
        const id = askRuleId(state.ask_lines.items[at].line);
        if (ruleIndex(state, a.computer, &id)) |r| {
            if (state.rules.items[r].rule.action != action) return refuse(.invalid_input);
            adds = null;
        }
    }
    var version = answerVersion(state, a.computer, &state.ask_lines.items[at]);
    // The change of the rules an Allow & add waits for. It is what the caller is told to follow: when
    // it fails the host is not added and the request is refused, though the helper took the answer.
    var rule_op: ?ids.OperationId = null;
    if (adds) |action| {
        const line = &state.ask_lines.items[at];
        const rule = askRule(line, action);
        const edit: api.RuleEdit = .{ .add = rule };
        const pending = pendingRules(state, a.computer, .{ .rule = &rule.id });
        if (pending.same) return refuse(.operation_under_way);
        const narrowing = ruleEditNarrows(state, a.computer, &edit);
        if (!narrowing and pendingPolicyWidening(state, a.computer)) return refuse(.operation_under_way);
        if (rulesOf(state, a.computer) + pending.adds_here >= limits.rules_per_computer or state.rules.len + pending.adds >= limits.rules) return refuse(.table_full);
        // Two operations: the rule's change and the answer.
        if (state.operations.len + 2 > limits.operations or ctx.out.effects.len + 2 > limits.effects_per_input_max) return refuse(.table_full);
        if (narrowing) {
            try carryAskWidenings(ctx, a.computer);
            try takeRuleEdit(ctx, a.computer, &edit);
        }
        version = try commitPolicyEpoch(ctx, a.computer, narrowing);
        const op = try startOperation(ctx, &.{ .change_rules = .{ .change = .{ .computer = a.computer, .edit = edit }, .epoch = version, .narrowing = narrowing } });
        if (!narrowing) rule_op = op;
    } else if (!roomForOperation(ctx)) return refuse(.table_full);
    const line = &state.ask_lines.items[at];
    line.status = .answered;
    line.answer = a.action;
    state.ask_times.items[at].answer_version = version;
    try emitLine(ctx, at);
    const op = try startOperation(ctx, &.{ .answer_ask = .{
        .computer = a.computer,
        .fingerprint = a.fingerprint,
        .line = a.line,
        .action = a.action,
        .version = version,
    } });
    return accept(.{ .op = rule_op orelse op });
}

// ---------------------------------------------------------------------------------------------
// extensions (`importing-an-extension`, `import-then-install`)
// ---------------------------------------------------------------------------------------------

/// Whether an install or an enable is under way, on any computer: it holds the parts staged in
/// the one place they are staged (`stagedOf`), so no other part is staged and no other install
/// or enable starts until it is done. A disable stages nothing.
fn stagingInUse(state: *const State) bool {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .apply_extension => |*w| switch (w.change.action) {
            .install, .enable => return true,
            .disable => {},
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .grant_service, .revoke_service => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
    return false;
}

/// Whether an extension's change of `computer` is under way: one at a time on each computer. A
/// narrowing disable is asked again while its computer may run, and holds back no other
/// computer.
fn extensionChangeOn(state: *const State, computer: ids.ComputerId) bool {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .apply_extension => |*w| if (w.change.computer == computer) return true,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .grant_service, .revoke_service => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
    return false;
}

pub const stagedOf = State.stagedOf;

fn resetStaging(state: *State, computer: ids.ComputerId, id: *const api.ExtensionId, digest: *const [32]u8, total: u16) void {
    const s = &state.extension_staging.items[0];
    s.computer = computer;
    s.id = id.*;
    s.digest = digest.*;
    s.total = total;
    s.items.len = 0;
    state.extension_staging.len = 1;
}

/// Stages one part of an extension's install or enable. Part 0 starts the staging again; any
/// other is taken only as the next part of the staging it names, and dropped otherwise, as is
/// every part while an install or an enable is under way, whose parts stay as they were staged,
/// and every part for a computer the state does not hold.
fn extensionPart(ctx: *Ctx, p: *const input.ExtensionPart) void {
    const state = ctx.state;
    if (stagingInUse(state) or state_mod.indexOf(&state.computers, p.computer) == null) return;
    if (p.index == 0) resetStaging(state, p.computer, &p.id, &p.digest, p.total);
    if (state.extension_staging.len == 0) return;
    const s = &state.extension_staging.items[0];
    if (!state_mod.stagingNames(s, p.computer, &p.id, &p.digest) or s.total != p.total or s.items.len != p.index) return;
    // Validation keeps `index` below `total`, and `total` at most the list's room.
    s.items.appendAssumeCapacity(p.item);
    ctx.out.changed = true;
}

fn emitExtensionRow(ctx: *Ctx, index: usize) Error!void {
    try emit(ctx, .extension_row, ctx.state.extensions.items[index]);
}

/// An install or an enable: what was staged for it, the hosts, read hosts and rules of the
/// extension that the computer lacks, is asked for as one policy change, a widening, in force
/// once the helper applied it. Nothing of it is taken in before.
fn changeExtension(ctx: *Ctx, a: *const api.SealedExtensionChange, activation: Activation) Error!api.Reply {
    const state = ctx.state;
    const ci = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[ci];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (stagingInUse(state) or extensionChangeOn(state, a.computer)) return refuse(.operation_under_way);
    const row = state_mod.extensionRowIndex(state.extensions.constSlice(), a.computer, &a.id);
    const action: effects.ExtensionAction = switch (activation) {
        .install => if (row != null) return refuse(.extension_installed) else .install,
        .enable => blk: {
            const at = row orelse return refuse(.extension_not_installed);
            if (state.extensions.items[at].enabled) return refuse(.extension_enabled);
            break :blk .enable;
        },
    };
    if (pendingPolicyWidening(state, a.computer)) return refuse(.operation_under_way);
    // The change takes what was staged for it, all of it, and nothing else.
    var staged: ?*const state_mod.ExtensionStaging = null;
    if (a.total > 0) {
        if (state.extension_staging.len == 0) return refuse(.invalid_input);
        const s = &state.extension_staging.items[0];
        if (!state_mod.stagingNames(s, a.computer, &a.id, &a.digest) or s.total != a.total or s.items.len != a.total) return refuse(.invalid_input);
        staged = s;
    }
    var hosts: usize = 0;
    var reads: usize = 0;
    var rules: usize = 0;
    if (staged) |s| for (s.items.constSlice(), 0..) |*item, i| {
        for (s.items.constSlice()[0..i]) |*earlier| {
            if (sameItem(earlier, item)) return refuse(.invalid_input);
        }
        switch (item.*) {
            // A host a revoke or an unread under way took out stays out until it is done, as
            // for an allow or a read of it (`addHost`).
            .host => |*h| {
                if (state_mod.hostIndex(c.hosts.constSlice(), h) != null) return refuse(.invalid_input);
                if (pendingHostKind(.allow, state, a.computer, h).same) return refuse(.operation_under_way);
                hosts += 1;
            },
            .read_host => |*h| {
                if (state_mod.hostIndex(c.read_hosts.constSlice(), h) != null) return refuse(.invalid_input);
                if (pendingHostKind(.read, state, a.computer, h).same) return refuse(.operation_under_way);
                reads += 1;
            },
            .rule => |*r| {
                if (!r.extension.eql(&a.id)) return refuse(.invalid_input);
                if (ruleIndex(state, a.computer, &r.id) != null) return refuse(.rule_id_taken);
                if (pendingRules(state, a.computer, .{ .rule = &r.id }).same) return refuse(.operation_under_way);
                rules += 1;
            },
        }
    };
    const pending = pendingRules(state, a.computer, .none);
    // Everything it adds counts against the tables now, so its end always has room.
    if (c.hosts.len + hosts > limits.allowed_hosts_per_computer or c.read_hosts.len + reads > limits.read_hosts_per_computer) return refuse(.table_full);
    if (rulesOf(state, a.computer) + pending.adds_here + rules > limits.rules_per_computer or state.rules.len + pending.adds + rules > limits.rules) return refuse(.table_full);
    switch (action) {
        .install => if (state.extensions.isFull()) return refuse(.table_full),
        .enable, .disable => {},
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    // A change with nothing to add stages nothing: its staging is empty, and named.
    if (a.total == 0) resetStaging(state, a.computer, &a.id, &a.digest, 0);
    const epoch = try nextEpoch(ctx, a.computer);
    const op = try startOperation(ctx, &.{ .apply_extension = .{
        .change = .{ .computer = a.computer, .id = a.id, .digest = a.digest, .action = action },
        .epoch = epoch,
    } });
    return accept(.{ .op = op });
}

/// What an install or an enable is: a first activation on a computer, or one again.
const Activation = enum { install, enable };

/// Whether two staged parts add the same thing: one host twice, or two rules of one id.
fn sameItem(a: *const input.ExtensionItem, b: *const input.ExtensionItem) bool {
    return switch (a.*) {
        .host => |*x| switch (b.*) {
            .host => |*y| x.eql(y),
            .read_host, .rule => false,
        },
        .read_host => |*x| switch (b.*) {
            .read_host => |*y| x.eql(y),
            .host, .rule => false,
        },
        .rule => |*x| switch (b.*) {
            .rule => |*y| x.id.eql(&y.id),
            .host, .read_host => false,
        },
    };
}

/// Takes an install or an enable in, once its helper applied it: every staged host, read host
/// and rule, and the extension's row, enabled, under the digest installed.
fn takeExtension(ctx: *Ctx, change: *const effects.ExtensionChange) Error!void {
    const state = ctx.state;
    const c = rowOf(&state.computers, change.computer);
    if (state.stagedOf(change)) |s| for (s.items.constSlice()) |*item| switch (item.*) {
        // Room was kept when the call was accepted, and no other change took the same thing
        // meanwhile: every widening waited, and a narrowing adds none of them.
        .host => |*h| if (state_mod.hostIndex(c.hosts.constSlice(), h) == null) {
            c.hosts.appendAssumeCapacity(h.*);
            try emit(ctx, .host_allowed, .{ .computer = change.computer, .host = h.* });
        },
        .read_host => |*h| if (state_mod.hostIndex(c.read_hosts.constSlice(), h) == null) {
            c.read_hosts.appendAssumeCapacity(h.*);
            try emit(ctx, .host_read, .{ .computer = change.computer, .host = h.* });
        },
        .rule => |*r| if (ruleIndex(state, change.computer, &r.id) == null) {
            state.rules.appendAssumeCapacity(.{ .computer = change.computer, .rule = r.* });
            try emit(ctx, .rule_added, .{ .computer = change.computer, .rule = r.* });
        },
    };
    const at = state_mod.extensionRowIndex(state.extensions.constSlice(), change.computer, &change.id) orelse blk: {
        state.extensions.appendAssumeCapacity(.{ .computer = change.computer, .id = change.id, .digest = change.digest, .enabled = true });
        break :blk state.extensions.len - 1;
    };
    const row = &state.extensions.items[at];
    row.digest = change.digest;
    row.enabled = true;
    try emitExtensionRow(ctx, at);
}

/// Whether disabling extension `id` on `computer` narrows what the computer may do, so that it
/// is in force from the call on. Taking out a rule that allows always narrows. Taking out a rule
/// that holds or denies requests widens, as what it held or denied may then pass. Taking out one
/// that holds or denies tools narrows only when no tool rule left on its host is weaker: one
/// that allows, or one that holds where a deny is taken out; a tool no rule matches is denied.
/// One rule taken out that widens makes the whole change a widening, in force once applied.
pub fn disableNarrows(state: *const State, computer: ids.ComputerId, id: *const api.ExtensionId) bool {
    for (state.rules.constSlice()) |*row| {
        if (row.computer != computer or !row.rule.extension.eql(id)) continue;
        if (ruleOutWidens(state, computer, &row.rule, .{ .extension = id })) return false;
    }
    return true;
}

/// The rules a change takes out of a computer together: one rule, or every rule of an extension.
const RulesOut = union(enum) {
    rule: *const api.RuleId,
    extension: *const api.ExtensionId,

    fn has(out: RulesOut, r: *const api.Rule) bool {
        return switch (out) {
            .rule => |id| r.id.eql(id),
            .extension => |id| r.extension.eql(id),
        };
    }
};

fn leftWidensTaken(left: *const api.Rule, taken: *const api.Rule) bool {
    if (left.service != taken.service) return false;
    if (taken.service == 0) {
        if (!left.host.eql(&taken.host)) return false;
        switch (left.tool) {
            .none => return false,
            .any, .equals, .versioned_prefix => {},
        }
    }
    return switch (left.action) {
        .allow => true,
        .hold => switch (taken.action) {
            .deny => true,
            .allow, .hold => false,
        },
        .deny => false,
    };
}

/// Whether taking rule `taken` out of `computer`, with the rules of `out`, can let through what
/// it held or denied. A rule that allows never can. One that holds or denies requests always
/// can. One that holds or denies tools can only when a tool rule left on its host is weaker:
/// one that allows, or one that holds where a deny is taken out; a tool no rule matches is
/// denied. One that holds or denies calls to a service likewise, by the rules left on that
/// service: a call no rule matches is denied.
fn ruleOutWidens(state: *const State, computer: ids.ComputerId, taken: *const api.Rule, out: RulesOut) bool {
    switch (taken.action) {
        .allow => return false,
        .hold, .deny => {},
    }
    if (taken.service == 0) switch (taken.tool) {
        .none => return true,
        .any, .equals, .versioned_prefix => {},
    };
    for (state.rules.constSlice()) |*left| {
        if (left.computer != computer or out.has(&left.rule)) continue;
        if (leftWidensTaken(&left.rule, taken)) return true;
    }
    return false;
}

/// Takes the rules of extension `id` out of `computer`, and marks its row disabled.
fn takeDisable(ctx: *Ctx, computer: ids.ComputerId, id: *const api.ExtensionId) Error!void {
    const state = ctx.state;
    var rules = meta.sweep(&state.rules);
    while (rules.next()) |r| {
        if (r.computer == computer and r.rule.extension.eql(id)) {
            try emit(ctx, .rule_removed, .{ .computer = computer, .id = r.rule.id });
        } else {
            rules.keep();
        }
    }
    rules.finish();
    // A disable is accepted only of an installed extension, and nothing removes the row while
    // the disable is under way: a remove waits for it, and so does a drop of its computer.
    const at = checked.present(state_mod.extensionRowIndex(state.extensions.constSlice(), computer, id));
    state.extensions.items[at].enabled = false;
    try emitExtensionRow(ctx, at);
}

/// A disable: the computer's rules of the extension are taken out, its hosts and read hosts
/// stay, and its row stays, disabled, for an enable. In force from the call on when it narrows
/// (`disableNarrows`), once applied when it widens.
fn disableExtension(ctx: *Ctx, a: *const api.ExtensionOnComputer) Error!api.Reply {
    const state = ctx.state;
    const ci = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(state.computers.items[ci].state)) return refuse(.operation_under_way);
    if (extensionChangeOn(state, a.computer)) return refuse(.operation_under_way);
    const at = state_mod.extensionRowIndex(state.extensions.constSlice(), a.computer, &a.id) orelse return refuse(.extension_not_installed);
    if (!state.extensions.items[at].enabled) return accept(.unchanged);
    const narrowing = disableNarrows(state, a.computer, &a.id);
    if (!narrowing and pendingPolicyWidening(state, a.computer)) return refuse(.operation_under_way);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const digest = state.extensions.items[at].digest;
    if (narrowing) {
        try carryAskWidenings(ctx, a.computer);
        try takeDisable(ctx, a.computer, &a.id);
    }
    const epoch = try commitPolicyEpoch(ctx, a.computer, narrowing);
    const op = try startOperation(ctx, &.{ .apply_extension = .{
        .change = .{ .computer = a.computer, .id = a.id, .digest = digest, .action = .disable },
        .epoch = epoch,
        .narrowing = narrowing,
    } });
    return accept(.{ .op = op });
}

/// A remove: the extension is installed nowhere any more. One enabled on a computer, or whose
/// change is under way, is refused: it is disabled first. Its disabled rows go; the engine then
/// lets the manifest go from its store.
fn removeExtension(ctx: *Ctx, a: *const api.ExtensionRemove) Error!api.Reply {
    const state = ctx.state;
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .apply_extension => |*w| if (w.change.id.eql(&a.id)) return refuse(.extension_enabled),
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .grant_service, .revoke_service => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
    for (state.extensions.constSlice()) |*row| {
        if (row.id.eql(&a.id) and row.enabled) return refuse(.extension_enabled);
    }
    var rows = meta.sweep(&state.extensions);
    while (rows.next()) |row| {
        if (row.id.eql(&a.id)) {
            try emit(ctx, .extension_row_removed, .{ .computer = row.computer, .id = row.id });
        } else {
            rows.keep();
        }
    }
    rows.finish();
    // Parts staged for it are of an extension no longer kept.
    if (state.extension_staging.len > 0 and state.extension_staging.items[0].id.eql(&a.id)) state.extension_staging.len = 0;
    return accept(.{ .extension_removed = a.* });
}

// ---------------------------------------------------------------------------------------------
// secrets
// ---------------------------------------------------------------------------------------------

fn addSecret(ctx: *Ctx, a: *const input.SecretMeta) Error!api.Reply {
    const state = ctx.state;
    for (state.secrets.constSlice()) |*s| {
        if (s.name.eql(&a.name)) return refuse(.duplicate_secret_name);
    }
    if (a.allowed_hosts.len == 0) return refuse(.empty_hosts);
    if (state.secrets.isFull()) return refuse(.table_full);
    const id = try nextId(ids.SecretId, &state.next.secret);
    const row = &state.secrets.items[state.secrets.len];
    row.id = id;
    row.name = a.name;
    meta.copyList(&row.hosts, &a.allowed_hosts);
    state.secrets.len += 1;
    // Both tables have `limits.secrets` rows, one per secret.
    state.secret_digests.appendAssumeCapacity(.{ .id = id, .value_digest = a.value_digest });
    try emit(ctx, .secret_added, .{ .secret = id, .name = a.name });
    for (a.allowed_hosts.constSlice()) |*host| {
        try emit(ctx, .secret_host, .{ .secret = id, .host = host.* });
    }
    return accept(.{ .secret = .{ .secret = id, .name = a.name, .allowed_hosts = a.allowed_hosts } });
}

/// Whether `a`, a call not answered yet that names a secret and a computer there are, asks for one
/// secret more than a computer holds (`limits.secrets_per_computer`), those being attached counted.
/// The engine refuses it before it reaches the log, and `attachSecret` does not: a log may hold one
/// that an earlier build took, and is replayed to the state that build had.
pub fn attachPastShare(state: *const State, a: *const api.Attach) bool {
    if (state_mod.indexOf(&state.secrets, a.secret) == null or state_mod.indexOf(&state.computers, a.computer) == null) return false;
    var n: usize = 0;
    for (state.attachments.constSlice()) |*row| {
        if (row.computer != a.computer) continue;
        // Refused for that, whatever the computer holds.
        if (row.secret == a.secret or row.env_var.eql(&a.env_var)) return false;
        n += 1;
    }
    for (state.operations.constSlice()) |*op| switch (state_mod.touches(&op.work)) {
        .attach => |w| if (w.computer == a.computer) {
            n += 1;
        },
        .computer, .fork, .network_mode, .host, .read, .detach, .secret, .checkpoint_being_made, .restore, .link, .port, .rules, .answer, .extension, .service => {},
    };
    return n >= limits.secrets_per_computer;
}

fn attachSecret(ctx: *Ctx, a: *const api.Attach) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, a.secret) == null) return refuse(.unknown_secret);
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    const pending = pendingSecret(state, .{ .attach = a });
    if (pending.conflict) return refuse(.operation_under_way);
    for (state.attachments.constSlice()) |*row| {
        if (row.computer == a.computer and (row.secret == a.secret or row.env_var.eql(&a.env_var))) {
            return refuse(.invalid_input);
        }
    }
    // Attachments under way count against the table, so their completion always has room.
    if (state.attachments.len + pending.attaches >= limits.secret_attachments or !roomForOperation(ctx)) return refuse(.table_full);
    const epoch = try nextEpoch(ctx, a.computer);
    // From now on a helper that runs in the computer may hold the value: until a detach is
    // confirmed, or it stops. One that does not run is handed it when it starts.
    if (mayRun(state, a.computer) and holderIndex(state, a.secret, a.computer) == null) state.holders.appendAssumeCapacity(.{ .secret = a.secret, .computer = a.computer });
    const op = try startOperation(ctx, &.{ .attach_secret = .{ .change = a.*, .epoch = epoch } });
    return accept(.{ .attachment = .{
        .op = op,
        .secret = a.secret,
        .computer = a.computer,
        .placeholder = api.placeholder(a.secret),
    } });
}

fn detachSecret(ctx: *Ctx, a: api.Detach) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, a.secret) == null) return refuse(.unknown_secret);
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    if (pendingSecret(state, .{ .detach = a }).conflict) return refuse(.operation_under_way);
    const at = state_mod.indexOfAttachment(state.attachments.constSlice(), a.secret, a.computer) orelse return refuse(.invalid_input);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    state.attachments.orderedRemove(at);
    try emit(ctx, .secret_detached, a);
    // A detach takes the secret out and leaves the policy as it is: a widening under way stays
    // in the policy the lease and the helper apply, so it is not passed.
    const epoch = try nextEpoch(ctx, a.computer);
    const op = try startOperation(ctx, &.{ .detach_secret = .{ .change = a, .epoch = epoch, .narrowing = true } });
    return accept(.{ .op = op });
}

/// A secret is deleted once every helper that holds it wiped it (`DeleteConverges`). A driver
/// that fails is asked again: a deletion is never undone. From the call on the secret is
/// attached nowhere, so no helper launched while it is deleted is handed it.
fn deleteSecret(ctx: *Ctx, secret: ids.SecretId) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, secret) == null) return refuse(.unknown_secret);
    if (pendingSecret(state, .{ .delete = secret }).conflict) return refuse(.operation_under_way);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    var rows = meta.sweep(&state.attachments);
    while (rows.next()) |row| {
        if (row.secret == secret) {
            try emit(ctx, .secret_detached, .{ .secret = secret, .computer = row.computer });
        } else {
            rows.keep();
        }
    }
    rows.finish();
    var holders: api.List(ids.ComputerId, limits.computers) = .{};
    for (state.holders.constSlice()) |*row| {
        // A computer may hold a secret once: holders are unique by secret and computer.
        if (row.secret == secret) holders.appendAssumeCapacity(row.computer);
    }
    const op = try startOperation(ctx, &.{ .delete_secret = .{ .secret = secret, .holders = holders } });
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// checkpoints
// ---------------------------------------------------------------------------------------------

fn createCheckpoint(ctx: *Ctx, a: *const api.CheckpointCreate) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state) or c.op != null) return refuse(.operation_under_way);
    if (!moves.observedAndSettled(c.state)) return refuse(.invalid_state);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const checkpoint = try nextId(ids.CheckpointId, &state.next.checkpoint);
    const op = try startOperation(ctx, &.{ .create_checkpoint = .{
        .computer = a.computer,
        .checkpoint = checkpoint,
        .label = a.label,
        .trigger = .asked,
    } });
    return accept(.{ .checkpoint = .{ .op = op, .checkpoint = checkpoint } });
}

fn restoreCheckpoint(ctx: *Ctx, a: api.Restore) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state) or c.op != null) return refuse(.operation_under_way);
    if (!knownCheckpoint(a.checkpoint, state)) return refuse(.unknown_checkpoint);
    if (!moves.observedAndSettled(c.state)) return refuse(.invalid_state);
    // A restore closes each open port of the computer as a stop does.
    if (!roomForOperations(ctx, 1 + openPortsOf(state, a.computer))) return refuse(.table_full);
    const before = c.state;
    try setComputerState(ctx, a.computer, .restoring);
    // The run the restore ends holds nothing for programs inside it any more.
    try endRun(ctx, a.computer, .asked);
    // The restore takes a checkpoint of where the computer is first, and swaps its disk only
    // once that is taken (`PreRestoreSaveHolds`).
    const save: state_mod.Save = .{ .checkpoint = try nextId(ids.CheckpointId, &state.next.checkpoint), .taken = false };
    const op = try startOperation(ctx, &.{ .restore = .{
        .computer = a.computer,
        .checkpoint = a.checkpoint,
        .before = before,
        .save = save,
        .helper_gen = c.helper_gen,
    } });
    try closeRunPorts(ctx, a.computer);
    return accept(.{ .op = op });
}

/// How each field of a fork's row starts. None is copied from its source: a fork has only what it
/// is given.
const ForkPolicy = enum {
    /// The fork starts with none: no checkpoint, no allowed host.
    reset,
    /// The fork's own, given when it is made.
    fresh,
};

/// The policy of every field of a computer's row. A field added to the row does not compile
/// until it has its line here.
const fork_policy: std.enums.EnumFieldStruct(std.meta.FieldEnum(api.ComputerRow), ForkPolicy, null) = .{
    .id = .fresh,
    .name = .fresh,
    .state = .fresh,
    // Read from the source's by `forkNetworkMode`, and never wider.
    .network_mode = .fresh,
    .last_checkpoint = .reset,
    .parent_computer = .fresh,
    .parent_checkpoint = .fresh,
    .op = .reset,
    .hosts = .reset,
    .read_hosts = .reset,
    // A fork has helpers of its own, and its policy numbers count from its own start.
    .helper_gen = .reset,
    .policy_epoch = .reset,
    .acked_epoch = .reset,
    // A fork starts with no rules, as with no hosts, and asks on nothing.
    .ask_unlisted = .reset,
    .ask_revision = .reset,
    // A fork reaches no service of your Mac it was not granted itself, by its own name
    // (`ForkNeverInheritsGrant`).
    .services = .reset,
    // A fork starts stopped, on a disk of its own.
    .pause_cause = .reset,
};

/// What a fork is given when it is made: every field whose policy is `fresh`.
const ForkFresh = struct {
    id: ids.ComputerId,
    name: api.ComputerName,
    state: api.ComputerState,
    network_mode: api.NetworkMode,
    parent_computer: ?ids.ComputerId,
    parent_checkpoint: ?ids.CheckpointId,
};

comptime {
    for (@typeInfo(api.ComputerRow).@"struct".field_names) |name| {
        const in_event = @hasField(api.ComputerAdded, name) or std.mem.eql(u8, name, "id");
        switch (@field(fork_policy, name)) {
            .fresh => if (!@hasField(ForkFresh, name)) @compileError("a fork is not given its own " ++ name),
            .reset => if (@hasField(ForkFresh, name)) @compileError("a fork both resets and is given " ++ name),
        }
        // A client learns of a new computer from `computer_added`: what the event does not
        // carry, the client takes as empty, so the fork starts with it empty.
        if (!in_event) switch (@field(fork_policy, name)) {
            .reset => {},
            .fresh => @compileError("`computer_added` does not carry " ++ name ++ ", which a fork does not start empty"),
        };
    }
}

/// The network mode a fork starts in, given its source's.
pub const ForkMode = enum {
    /// Every fork made now. The rules that deny or hold what an open computer reaches stay with
    /// it, so an open fork would reach what its source does not: it starts limited, with no host,
    /// and reaches nothing until you allow it. A closed computer's fork is closed.
    never_open,
    /// The source's own mode: a fork in a slot of the log before format 8
    /// (`codec.rulesOf`).
    as_source,
};

fn forkNetworkMode(forks: ForkMode, source: api.NetworkMode) api.NetworkMode {
    return switch (source) {
        .open => switch (forks) {
            .never_open => .limited,
            .as_source => .open,
        },
        .limited => .limited,
        .closed => .closed,
    };
}

/// Resets a field a fork starts without, in place.
fn resetField(comptime F: type, dst: *F) void {
    switch (@typeInfo(F)) {
        .optional => dst.* = null,
        .@"struct" => if (comptime meta.isList(F)) {
            dst.len = 0;
        } else @compileError("no empty value for " ++ @typeName(F)),
        // A number that counts from 0: a fork's helper generation and policy numbers.
        .int => dst.* = 0,
        .bool => dst.* = false,
        .void, .@"enum", .@"union", .array => @compileError("no empty value for " ++ @typeName(F)),
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => @compileError("no empty value for " ++ @typeName(F)),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => @compileError("no empty value for " ++ @typeName(F)),
        .enum_literal, .spirv => @compileError("no empty value for " ++ @typeName(F)),
    }
}

/// Writes the row of a fork in place, field by field as `fork_policy` says.
fn initForkRow(dst: *api.ComputerRow, fresh: ForkFresh) void {
    inline for (@typeInfo(api.ComputerRow).@"struct".field_names, @typeInfo(api.ComputerRow).@"struct".field_types) |name, F| {
        switch (comptime @field(fork_policy, name)) {
            .reset => resetField(F, &@field(dst, name)),
            .fresh => @field(dst, name) = @field(fresh, name),
        }
    }
}

fn fork(ctx: *Ctx, a: *const api.Fork) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    // A fork reads its source: never one that is being made or dropped. A fork of a fork starts
    // only from one recorded made (`GrandchildIsolation`): a fork being made is `setting_up`.
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    // Nor one an import is copying into: a fork waits for the copy to end.
    if (importHolds(state, &state.computers.items[i])) return refuse(.operation_under_way);
    // Nor one whose disk is being swapped, nor one a helper the engine lost sight of may write.
    switch (state.computers.items[i].state) {
        .restoring => return refuse(.operation_under_way),
        .not_observed => return refuse(.invalid_state),
        .setting_up, .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping => {},
    }
    if (!knownCheckpoint(a.checkpoint, state)) return refuse(.unknown_checkpoint);
    for (state.computers.constSlice()) |*c| {
        if (c.name.eql(&a.name)) return refuse(.invalid_input);
    }
    if (state.computers.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const id = try nextId(ids.ComputerId, &state.next.computer);
    initForkRow(&state.computers.items[state.computers.len], .{
        .id = id,
        .name = a.name,
        .state = .setting_up,
        .network_mode = forkNetworkMode(ctx.rules.forks, state.computers.items[i].network_mode),
        .parent_computer = a.computer,
        .parent_checkpoint = a.checkpoint,
    });
    try finishAddComputer(ctx);
    const op = try startOperation(ctx, &.{ .fork = .{
        .source = a.computer,
        .checkpoint = a.checkpoint,
        .fork = id,
        .name = a.name,
    } });
    return accept(.{ .computer = .{ .op = op, .computer = id } });
}

// ---------------------------------------------------------------------------------------------
// links and ports
// ---------------------------------------------------------------------------------------------

fn expired(state: *const State, link: *const api.LinkRow) bool {
    return checked.subClamped(state.awake_ns, link.requested_awake_ns) >= limits.link_ttl_ns;
}

fn portBusy(state: *const State, computer: ids.ComputerId, guest_port: u16) bool {
    for (state.ports.constSlice()) |*p| {
        if (p.computer == computer and p.guest_port == guest_port) return true;
    }
    return false;
}

/// Whether any port, of any computer, holds `host_port` on your Mac.
fn hostPortTaken(state: *const State, host_port: u16) bool {
    for (state.ports.constSlice()) |*p| {
        if (p.host_port == host_port) return true;
    }
    return false;
}

/// Whether a port other than `but`, or a service, holds `host_port` on your Mac.
fn hostPortHeldBesides(state: *const State, host_port: u16, but: ids.PortId) bool {
    for (state.ports.constSlice()) |*p| {
        if (p.host_port == host_port and p.id != but) return true;
    }
    return servicePortTaken(state, host_port);
}

/// Whether any computer is granted `port` of your Mac as a service, or has a grant or a revoke
/// of it under way: the boundary still dials it until a revoke is cut, so a port opened there
/// would be what the computer reaches.
fn servicePortTaken(state: *const State, port: u16) bool {
    for (state.computers.constSlice()) |*c| {
        if (state_mod.serviceIndex(c, port) != null) return true;
    }
    for (state.operations.constSlice()) |*op| switch (state_mod.touches(&op.work)) {
        .service => |s| if (s.port == port) return true,
        .computer, .fork, .restore, .network_mode, .host, .read, .attach, .detach, .secret => {},
        .checkpoint_being_made, .link, .port, .rules, .answer, .extension => {},
    };
    return false;
}

/// Adds the row of a port being opened. The caller checked the table has room.
fn addPort(ctx: *Ctx, computer: ids.ComputerId, guest_port: u16, host_port: u16, kind: api.PortKind, expires_awake_ns: u64, granted_by: api.PortGrantedBy) Error!effects.OpenPort {
    const state = ctx.state;
    const id = try nextId(ids.PortId, &state.next.port);
    const row: api.PortRow = .{
        .id = id,
        .computer = computer,
        .guest_port = guest_port,
        .host_port = host_port,
        .kind = kind,
        .state = .opening,
        .expires_awake_ns = expires_awake_ns,
        .granted_by = granted_by,
    };
    state.ports.appendAssumeCapacity(row);
    try emit(ctx, .port_opening, row);
    return .{ .port = id, .computer = computer, .guest_port = guest_port, .host_port = row.host_port, .kind = kind, .helper_gen = rowOf(&state.computers, computer).helper_gen };
}

fn markHostPort(taken: *[limits.host_ports]bool, port: u16) void {
    if (port >= limits.host_port_first and port - limits.host_port_first < limits.host_ports) {
        taken[port - limits.host_port_first] = true;
    }
}

/// The first port the engine gives that no row holds and no computer is granted as a service,
/// nor has a grant or a revoke of under way, from `State.host_port_from` on and around: a forward
/// there would take the port the boundary dials for that service. There is one whenever the
/// table has room, for no more rows and services than the given ports hold.
fn freeHostPort(state: *const State) ?u16 {
    // The given ports end below 49152 (`limits.zig`).
    const first_port = limits.host_port_first + state.host_port_from;
    if (!hostPortTaken(state, first_port) and !servicePortTaken(state, first_port)) return first_port;
    var taken: [limits.host_ports]bool = @splat(false);
    for (state.ports.constSlice()) |*p| markHostPort(&taken, p.host_port);
    for (state.computers.constSlice()) |*c| {
        for (c.services.constSlice()) |*s| markHostPort(&taken, s.port);
    }
    for (state.operations.constSlice()) |*op| switch (state_mod.touches(&op.work)) {
        .service => |s| markHostPort(&taken, s.port),
        .computer, .fork, .restore, .network_mode, .host, .read, .attach, .detach, .secret => {},
        .checkpoint_being_made, .link, .port, .rules, .answer, .extension => {},
    };
    var k: u16 = 1;
    while (k < limits.host_ports) : (k += 1) {
        const idx = (state.host_port_from + k) % limits.host_ports;
        if (!taken[idx]) return limits.host_port_first + idx;
    }
    return null;
}

/// After your Mac refused `host_port` as busy, the search for a free port starts just past it,
/// so the next port given is another while one is free.
fn passBusyHostPort(ctx: *Ctx, host_port: u16) void {
    const state = ctx.state;
    if (host_port < limits.host_port_first or host_port - limits.host_port_first >= limits.host_ports) return;
    const from: u16 = (host_port - limits.host_port_first + 1) % limits.host_ports;
    if (state.host_port_from == from) return;
    state.host_port_from = from;
    ctx.out.changed = true;
}

/// Whether a port of `computer` can be added: the table, the computer's share and the operations
/// have room for it and the operation that opens it.
fn roomForPort(ctx: *const Ctx, computer: ids.ComputerId) bool {
    const state = ctx.state;
    return !state.ports.isFull() and countOf(&state.ports, computer) < limits.ports_per_computer and roomForOperation(ctx);
}

fn approveLink(ctx: *Ctx, id: ids.LinkId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.links, id) orelse return refuse(.unknown_link);
    const link = &state.links.items[i];
    const c = rowOf(&state.computers, link.computer);
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (expired(state, link)) return refuse(.expired);
    // A link whose callback port is being bound, or waits for the port before it to close, is answered
    // already.
    if (answered(state, id)) return refuse(.operation_under_way);
    // A pending link belongs to a computer that listens and is not closed: one that stops, is
    // restored or closed cancels its links.
    std.debug.assert(moves.listens(c.state));
    // The browser on your Mac is sent back to `localhost` at the port of the `redirect_uri`, so
    // the callback port is that same port on your Mac, held by one computer at a time.
    if (link.callback_port) |port| {
        if (openCallback(state, link.computer, port)) |in_the_way| if (!hostPortHeldBesides(state, port, in_the_way) and newRule(ctx)) {
            // Only one program of a computer waits on a port at a time: a new link for it says that the
            // sign-in before is over, and that a forward opened there in advance leads to that program.
            // The port closes first, whatever becomes of the new link.
            if (!roomForOperation(ctx)) return refuse(.table_full);
            const op = try startClose(ctx, in_the_way, .{ .must = true, .then = id });
            return accept(.{ .link = .{ .op = op, .link = id } });
        };
        if (portBusy(state, link.computer, port) or hostPortTaken(state, port) or servicePortTaken(state, port)) return refuse(.port_busy);
        if (state.ports.isFull() or countOf(&state.ports, link.computer) >= limits.ports_per_computer) return refuse(.table_full);
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const open: effects.OpenLink = .{ .link = id, .computer = link.computer, .url = link.url };
    if (link.callback_port) |callback| {
        const bind = try bindOf(ctx, link, callback);
        const port = &bind.port;
        const op = try startOperation(ctx, &.{ .bind_callback = bind });
        return accept(.{ .link_callback = .{ .op = op, .link = id, .port = port.port, .host_port = port.host_port } });
    }
    state.links.orderedRemove(i);
    try emit(ctx, .link_resolved, .{ .link = id, .outcome = .approved, .computer = open.computer });
    const op = try startOperation(ctx, &.{ .open_link = open });
    return accept(.{ .link = .{ .op = op, .link = id } });
}

/// The bind of the callback port `callback` of `link`, whose port row it adds. The caller checked there
/// is room for both. The port is bound first; the link stays pending, and is approved and opened only
/// once the port is (`BindFirst`). The port's time counts from its bind: what the link had left to wait
/// for your yes says nothing of the time a sign-in takes in the browser.
fn bindOf(ctx: *Ctx, link: *const api.LinkRow, callback: u16) Error!state_mod.Binding {
    const from_ask = checked.addClamped(link.requested_awake_ns, limits.link_ttl_ns);
    const from_bind = checked.addClamped(ctx.state.awake_ns, limits.link_ttl_ns);
    const due = if (from_bind != from_ask and newRule(ctx)) from_bind else from_ask;
    const port = try addPort(ctx, link.computer, callback, callback, .oneshot_callback, due, .link);
    return .{
        .link = .{ .link = link.id, .computer = link.computer, .url = link.url },
        .port = port,
        .requested_awake_ns = link.requested_awake_ns,
        .port_finished = false,
        .helper_gen = port.helper_gen,
    };
}

/// What follows the close `w`, its port's row gone: the bind of the link it made room for, while that
/// link waits, its time has not passed, and the run that asked goes on, not closed. Null for a close
/// that made room for none, for a link that ended meanwhile, and for one whose port of your Mac another
/// took meanwhile: a forward holds another number there than its own, so its close keeps none for the
/// link. That link waits for your next yes.
fn bindAfter(ctx: *Ctx, w: *const state_mod.ClosingPort) Error!?Work {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.links, w.then orelse return null) orelse return null;
    const link = &state.links.items[i];
    const c = rowOf(&state.computers, link.computer);
    if (expired(state, link) or c.helper_gen != w.helper_gen or !moves.listens(c.state)) return null;
    switch (c.network_mode) {
        .closed => return null,
        .open, .limited => {},
    }
    const callback = link.callback_port orelse return null;
    if (hostPortTaken(state, callback) or servicePortTaken(state, callback)) return null;
    return .{ .bind_callback = try bindOf(ctx, link, callback) };
}

/// Whether you said yes to link `link`: its callback port is being bound, or the port of the sign-in
/// before it closes first.
fn answered(state: *const State, link: ids.LinkId) bool {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .bind_callback => |*w| if (w.link.link == link) return true,
        .close_port => |*w| if (w.then == link) return true,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => {},
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .import_files => {},
    };
    return false;
}

/// The open port of `computer` at `port` that a yes to a new sign-in there closes: the callback port of a
/// sign-in whose browser was sent and has not come back, or a forward a pre-grant opened. One you opened
/// yourself stays.
fn openCallback(state: *const State, computer: ids.ComputerId, port: u16) ?ids.PortId {
    for (state.ports.constSlice()) |*p| {
        if (p.computer != computer or p.guest_port != port) continue;
        switch (p.granted_by) {
            .link, .pre_grant => {},
            .you => continue,
        }
        switch (p.state) {
            .open => return p.id,
            .opening, .closing => {},
        }
    }
    return null;
}

fn denyLink(ctx: *Ctx, id: ids.LinkId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.links, id) orelse return refuse(.unknown_link);
    const computer = state.links.items[i].computer;
    if (moves.beingMadeOrDropped(rowOf(&state.computers, computer).state)) return refuse(.operation_under_way);
    state.links.orderedRemove(i);
    try emit(ctx, .link_resolved, .{ .link = id, .outcome = .denied, .computer = computer });
    return accept(.{ .link_denied = id });
}

/// You open a port of the computer to your Mac (`ports-reached-from-your-mac`): a forward to one
/// of its ports, or its preview proxy. Nothing needs to listen there: a port with nothing
/// listening refuses connections. The port of your Mac is the lowest the engine gives that is
/// free.
fn openPort(ctx: *Ctx, a: api.PortOpen) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    switch (a.kind) {
        // A sign-in's callback port opens only with the link you approve (`BindFirst`).
        .oneshot_callback => return refuse(.not_allowed),
        .forward, .preview => {},
    }
    if (!moves.listens(c.state)) return refuse(.invalid_state);
    // A computer forwards each of its ports once, and has one preview.
    if (portBusy(state, a.computer, a.guest_port)) return refuse(.port_busy);
    if (!roomForPort(ctx, a.computer)) return refuse(.table_full);
    const host_port = freeHostPort(state) orelse return refuse(.table_full);
    const port = try addPort(ctx, a.computer, a.guest_port, host_port, a.kind, 0, .you);
    const op = try startOperation(ctx, &.{ .open_port = .{ .port = port, .port_finished = false, .helper_gen = port.helper_gen } });
    return accept(.{ .port = .{ .op = op, .port = port.port, .host_port = host_port } });
}

fn closePort(ctx: *Ctx, id: ids.PortId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.ports, id) orelse return refuse(.unknown_port);
    const p = &state.ports.items[i];
    if (moves.beingMadeOrDropped(rowOf(&state.computers, p.computer).state)) return refuse(.operation_under_way);
    switch (p.state) {
        .open => {},
        .opening, .closing => return refuse(.operation_under_way),
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    // You closed it: no pre-grant opens its port again until you grant it again.
    switch (p.kind) {
        .forward => try passListener(ctx, p.computer, p.guest_port),
        .oneshot_callback, .preview => {},
    }
    return accept(.{ .op = try startClose(ctx, id, .{ .must = false }) });
}

const Close = struct {
    /// A close you did not ask for, which holds (`MustClose`).
    must: bool,
    /// The link whose port is bound once this one is closed.
    then: ?ids.LinkId = null,
};

/// Turns the open port `id` closing, with the operation that closes it. The caller checked there is
/// room.
fn startClose(ctx: *Ctx, id: ids.PortId, close: Close) Error!ids.OperationId {
    const state = ctx.state;
    const row = rowOf(&state.ports, id);
    const computer = row.computer;
    try setPortState(ctx, id, .closing);
    return try startOperation(ctx, &.{ .close_port = .{
        .port = id,
        .computer = computer,
        .port_finished = false,
        .helper_gen = rowOf(&state.computers, computer).helper_gen,
        .must = close.must,
        .then = close.then,
    } });
}

/// How many of `computer`'s ports are open.
fn openPortsOf(state: *const State, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (state.ports.constSlice()) |*p| {
        if (p.computer != computer) continue;
        switch (p.state) {
            .open => n += 1,
            .opening, .closing => {},
        }
    }
    return n;
}

/// A stop or a restore asked of `computer`: each of its open ports is closed by an operation of
/// its own, asked of the helper it runs under, and asked again while that helper may hold it
/// (`CloseAtStop`). The caller checked there is room for them.
fn closeRunPorts(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    const state = ctx.state;
    var i: usize = 0;
    while (i < state.ports.len) : (i += 1) {
        const p = &state.ports.items[i];
        if (p.computer != computer) continue;
        switch (p.state) {
            .open => _ = try startClose(ctx, p.id, .{ .must = true }),
            .opening, .closing => {},
        }
    }
}

/// Whether port row `p` is still wanted: one you or a link granted, or one a pre-grant still
/// covers.
fn portWanted(state: *const State, p: *const api.PortRow) bool {
    return switch (p.granted_by) {
        .link, .you => true,
        .pre_grant => state_mod.coveredBy(state.port_grants.constSlice(), p.computer, p.guest_port),
    };
}

/// You pre-grant ports `first` to `last` of a computer: each the computer listens on, now or
/// later, is opened to your Mac without a click. A grant made again clears what passed over a
/// listener it covers.
fn grantPorts(ctx: *Ctx, a: api.PortRange) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    for (state.port_grants.constSlice()) |g| {
        if (g.computer == a.computer and g.first <= a.last and a.first <= g.last) return refuse(.port_grant_overlaps);
    }
    if (state.port_grants.isFull() or countOf(&state.port_grants, a.computer) >= limits.port_grants_per_computer) return refuse(.table_full);
    state.port_grants.appendAssumeCapacity(a);
    try emit(ctx, .port_granted, a);
    var cleared = false;
    for (state.listeners.slice()) |*l| {
        if (l.computer != a.computer or !l.passed or l.port < a.first or l.port > a.last) continue;
        l.passed = false;
        cleared = true;
    }
    if (cleared) try retellListeners(ctx, a.computer);
    return accept(.{ .ports_granted = a });
}

/// You revoke a pre-grant, named exactly. Each open port it opened that no other pre-grant
/// covers closes, by a close that holds; one still opening closes once its open ends.
fn revokePorts(ctx: *Ctx, a: api.PortRange) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    const at = grantIndex(state, a) orelse return refuse(.unknown_port_grant);
    const grant = state.port_grants.items[at];
    // The ports it alone covers once it is gone.
    var marked: [limits.ports_per_computer]ids.PortId = undefined;
    var n: usize = 0;
    for (state.ports.constSlice()) |*p| {
        if (!revokeCloses(state, &grant, p, at)) continue;
        marked[n] = p.id;
        n += 1;
    }
    if (!roomForOperations(ctx, n)) return refuse(.table_full);
    state.port_grants.orderedRemove(at);
    try emit(ctx, .port_revoked, a);
    for (marked[0..n]) |id| _ = try startClose(ctx, id, .{ .must = true });
    return accept(.{ .ports_revoked = a });
}

fn grantIndex(state: *const State, a: api.PortRange) ?usize {
    for (state.port_grants.constSlice(), 0..) |g, i| {
        if (g.computer == a.computer and g.first == a.first and g.last == a.last) return i;
    }
    return null;
}

/// Whether revoking the pre-grant at `at`, `grant`, closes port row `p`: an open one it opened
/// that no other pre-grant of the computer covers.
fn revokeCloses(state: *const State, grant: *const api.PortRange, p: *const api.PortRow, at: usize) bool {
    if (p.computer != grant.computer or p.guest_port < grant.first or p.guest_port > grant.last) return false;
    switch (p.granted_by) {
        .pre_grant => {},
        .link, .you => return false,
    }
    switch (p.state) {
        .open => {},
        .opening, .closing => return false,
    }
    for (state.port_grants.constSlice(), 0..) |g, k| {
        if (k == at or g.computer != p.computer) continue;
        if (g.first <= p.guest_port and p.guest_port <= g.last) return false;
    }
    return true;
}

/// Tells `computer`'s listeners again, whole: its rows move after every other computer's, as
/// every client moves them.
fn retellListeners(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    const state = ctx.state;
    var set: api.ListenerSet = .{ .computer = computer, .rows = .{} };
    var listeners = meta.sweep(&state.listeners);
    while (listeners.next()) |l| {
        if (l.computer == computer) {
            set.rows.appendAssumeCapacity(.{ .port = l.port, .loopback_only = l.loopback_only, .passed = l.passed });
        } else {
            listeners.keep();
        }
    }
    listeners.finish();
    for (set.rows.constSlice()) |*l| state.listeners.appendAssumeCapacity(.{ .computer = computer, .port = l.port, .loopback_only = l.loopback_only, .passed = l.passed });
    try emit(ctx, .listeners_changed, set);
}

/// `computer`'s listener on `port`, when it has one, is passed over: no pre-grant opens it again
/// until you grant it again, or the computer stops listening there.
fn passListener(ctx: *Ctx, computer: ids.ComputerId, port: u16) Error!void {
    for (ctx.state.listeners.slice()) |*l| {
        if (l.computer != computer or l.port != port) continue;
        if (l.passed) return;
        l.passed = true;
        return retellListeners(ctx, computer);
    }
}

/// `computer` holds no listener any more: its run is gone, or its helper is another.
fn clearListeners(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    if (countOf(&ctx.state.listeners, computer) == 0) return;
    meta.removeWhereComputer(&ctx.state.listeners, computer);
    try emit(ctx, .listeners_changed, .{ .computer = computer, .rows = .{} });
}

/// A computer's helper reported the ports it listens on. Taken only from the computer's current
/// helper while its run may go on, starting included (`KeepReports`); a port still reported
/// keeps whether it was passed over. A report holds at most the computer's share, which the
/// table holds whatever the other computers hold (`limits.zig`). Nothing opens from the report
/// itself.
fn listenersSeen(ctx: *Ctx, l: *const input.ListenersSeen) Error!void {
    const state = ctx.state;
    if (!helperMayHold(state, l.computer, l.helper_gen)) return;
    // Each computer's listeners are contiguous and sorted by port (`checkListeners`).
    var old_start: u16 = 0;
    while (old_start < state.listeners.len and state.listeners.items[old_start].computer != l.computer) : (old_start += 1) {}
    var old_end: u16 = old_start;
    while (old_end < state.listeners.len and state.listeners.items[old_end].computer == l.computer) : (old_end += 1) {}
    const old = state.listeners.items[old_start..old_end];
    var set: api.ListenerSet = .{ .computer = l.computer, .rows = .{} };
    var oi: usize = 0;
    for (l.listeners.constSlice()) |seen| {
        while (oi < old.len and old[oi].port < seen.port) : (oi += 1) {}
        const passed = oi < old.len and old[oi].port == seen.port and old[oi].passed;
        set.rows.appendAssumeCapacity(.{ .port = seen.port, .loopback_only = seen.loopback_only, .passed = passed });
    }
    // The same set told again changes nothing.
    var same = old.len == set.rows.len;
    if (same) {
        for (old, set.rows.constSlice()) |*was, *now| {
            if (was.port != now.port or was.loopback_only != now.loopback_only or was.passed != now.passed) {
                same = false;
                break;
            }
        }
    }
    if (same) return;
    if (old_start < old_end) {
        const tail = state.listeners.items[old_end..state.listeners.len];
        std.mem.copyForwards(api.ListenerRow, state.listeners.items[old_start .. old_start + tail.len], tail);
        state.listeners.len -= old_end - old_start;
    }
    for (set.rows.constSlice()) |*r| state.listeners.appendAssumeCapacity(.{ .computer = l.computer, .port = r.port, .loopback_only = r.loopback_only, .passed = r.passed });
    try emit(ctx, .listeners_changed, set);
}

/// The events one input put out so far.
fn eventsSoFar(ctx: *const Ctx) u64 {
    const range = ctx.out.events orelse return 0;
    return range.last - range.first + 1;
}

/// Opens every pre-granted listener of a computer that listens that is not passed over, for which no
/// sign-in waits and whose port has no row, lowest port first, while the tables have room (`Realise`): the only
/// way a report opens a port, and only through a pre-grant of yours
/// (`grant-needs-a-fact-or-you`). What one input's events and effects cannot hold is opened by
/// the next, at once (`State.realise_due`).
fn realise(comptime p: Planted, ctx: *Ctx) Error!void {
    const state = ctx.state;
    var due = false;
    const need_grant = switch (p) {
        // Planted for the simulator: a report alone opens a port.
        .realise_uncovered => false,
        .none, .repeat_runs_again, .content_differs_ignored, .ring_skips_seq_check, .history_not_checked, .replay_drops_last_slot => true,
    };
    if (state.listeners.len > 0 and (!need_grant or state.port_grants.len > 0) and !state.ports.isFull() and !state.operations.isFull()) {
        var last_comp_id: ?ids.ComputerId = null;
        var last_comp_listens = false;
        var li: usize = 0;
        scan: while (li < state.listeners.len) : (li += 1) {
            const l = state.listeners.items[li];
            if (l.passed) continue;
            if (last_comp_id != l.computer) {
                last_comp_id = l.computer;
                last_comp_listens = moves.listens(rowOf(&state.computers, l.computer).state);
            }
            if (!last_comp_listens) continue;
            const grants = !need_grant or state_mod.coveredBy(state.port_grants.constSlice(), l.computer, l.port);
            if (!grants or portBusy(state, l.computer, l.port)) continue;
            if (countOf(&state.ports, l.computer) >= limits.ports_per_computer) continue;
            if (state_mod.signInWaits(state.links.constSlice(), l.computer, l.port) and newRule(ctx)) continue;
            if (ctx.out.effects.isFull() or eventsSoFar(ctx) + limits.realised_events > limits.events_per_input_max) {
                due = true;
                break :scan;
            }
            const host_port = freeHostPort(state) orelse continue;
            const port = try addPort(ctx, l.computer, l.port, host_port, .forward, 0, .pre_grant);
            _ = try startOperation(ctx, &.{ .open_port = .{ .port = port, .port_finished = false, .helper_gen = port.helper_gen } });
            if (state.ports.isFull() or state.operations.isFull()) break :scan;
        }
    }
    if (state.realise_due != due) {
        state.realise_due = due;
        ctx.out.changed = true;
    }
}

// ---------------------------------------------------------------------------------------------
// Driver results
// ---------------------------------------------------------------------------------------------

/// The position of the operation whose effect is `effect`, if it is under way.
fn operationOfEffect(state: *const State, effect: ids.EffectId) ?usize {
    for (state.operations.constSlice(), 0..) |*op, i| {
        if (op.effect == effect) return i;
    }
    return null;
}

fn driverResult(ctx: *Ctx, r: effects.DriverResult) Error!void {
    const state = ctx.state;
    if (operationOfEffect(state, r.effect)) |i| {
        // A result for another operation than the one under way changes nothing.
        if (state.operations.items[i].id != r.op) return;
        // A port of your Mac refused as busy is held by another program: the next port given
        // is another.
        switch (r.outcome) {
            .failed => |f| switch (f) {
                .port_busy => switch (state.operations.items[i].work) {
                    .open_port => |*w| switch (w.port.kind) {
                        .forward, .preview => passBusyHostPort(ctx, w.port.host_port),
                        .oneshot_callback => {},
                    },
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension => {},
                    .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .close_port => {},
                    .import_files, .grant_service, .revoke_service => {},
                },
                .failed, .disk_too_small, .unknown_checkpoint, .cannot_save, .checkpoints_full => {},
                .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import => {},
            },
            .ok, .gave_up => {},
        }
        if (try dropUnsaved(ctx, i, r.outcome)) return;
        // An effect waiting to be asked again is not out with its driver: an answer to it is to
        // an engine that handed it out before it started again, and is taken all the same.
        const outcome: moves.Outcome = switch (r.outcome) {
            .ok => .done,
            .failed => .failed,
            .gave_up => .gave_up,
        };
        switch (outcome) {
            .done, .gave_up => answerTaken(state, &state.operations.items[i].work),
            .failed => {},
        }
        // An operation of more than one step goes on with its next effect, in the same row.
        if (try advance(ctx, i, outcome)) return;
        var finished: api.OperationOutcome = switch (r.outcome) {
            .ok => .done,
            .failed => |f| .{ .failed = f.code() },
            .gave_up => .{ .failed = .outcome_unknown },
        };
        // A bind one of whose tries gave up may have bound its port, whatever its last try
        // says: it ends as one that gave up, its port closed.
        var ending = outcome;
        switch (state.operations.items[i].work) {
            .bind_callback => |*w| if (w.maybe_bound) switch (outcome) {
                .failed => {
                    ending = .gave_up;
                    finished = .{ .failed = .outcome_unknown };
                },
                .done, .gave_up => {},
            },
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => {},
            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port, .import_files => {},
        }
        // A widening a narrowing passed is not taken in, however its driver answered.
        if (passedWidening(state, &state.operations.items[i].work)) finished = .{ .failed = .operation_under_way };
        ctx.summary = r.summary;
        defer ctx.summary = null;
        try endOperation(ctx, i, ending, finished);
    } else {
        // A result for an effect no longer under way changes nothing: a driver may answer
        // twice, or answer an engine that has since started again.
    }
}

/// Ends the operation at `index` as `outcome` says, told as `finished`, and starts what follows
/// from it.
fn endOperation(ctx: *Ctx, index: usize, outcome: moves.Outcome, finished: api.OperationOutcome) Error!void {
    const state = ctx.state;
    {
        const i = index;
        const op = state.operations.items[i];
        state.operations.orderedRemove(i);
        if (op.holds()) |id| rowOf(&state.computers, id).op = null;
        // A helper that exited while the operation held its computer: the computer is stopped
        // once the operation ends, whatever it would have left.
        if (op.holds()) |id| {
            const mark = markOf(state, id);
            ctx.exited = mark.helper_exited;
            mark.helper_exited = false;
        }
        const outer = ctx.ending;
        ctx.ending = true;
        const follow_up = try finish(ctx, &op.work, outcome);
        ctx.ending = outer;
        ctx.exited = false;
        // What a swap kept of the helper it replaced ends with it.
        if (op.holds()) |id| if (state_mod.indexOf(&state.computer_marks, id)) |m| {
            state.computer_marks.items[m].swap_exited = false;
        };
        try importEnded(ctx, &op, outcome, finished, follow_up != null);
        try emit(ctx, .operation_finished, .{ .op = op.id, .outcome = finished, .computer = op.computer() });
        // Started once the operation before it is told finished, so a client never holds more
        // operations than the table does.
        if (follow_up) |*work| _ = try startOperation(ctx, work);
        if (op.holds()) |id| if (state_mod.indexOf(&state.computers, id) != null) try retireCloses(ctx, id);
    }
}

/// Tells the end of an import, once and before the end of its operation: an import that ended,
/// as its driver answered and with what it sent; or a copy-in whose setup or start ended without
/// a next step, failed with that step's failure, or `invalid_state` when its computer does not
/// run or the step's outcome is not known, with nothing sent (`copyInEnd`).
fn importEnded(ctx: *Ctx, op: *const Operation, outcome: moves.Outcome, finished: api.OperationOutcome, followed: bool) Error!void {
    const told = importLine(op, outcome, finished, followed, ctx.summary);
    if (told) |line| try emit(ctx, .files_imported, line);
}

/// The line `importEnded` tells for `op`, when it tells one.
fn importLine(op: *const Operation, outcome: moves.Outcome, finished: api.OperationOutcome, followed: bool, summary: ?api.ImportSummary) ?api.FilesImported {
    const computer, const spec = switch (op.work) {
        .import_files => |*w| return .{ .computer = w.computer, .op = op.id, .spec = w.spec, .outcome = finished, .summary = summary },
        .setup => |*w| .{ w.computer, w.copy_in },
        .control => |*w| .{ w.computer, w.copy_in },
        .fork, .restore, .create_checkpoint, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules => return null,
        .answer_ask, .attach_secret, .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port, .apply_extension => return null,
        .grant_service, .revoke_service => return null,
    };
    const copy_in = spec orelse return null;
    if (followed) return null;
    return .{ .computer = computer, .op = op.id, .spec = copy_in, .outcome = copyInEnd(outcome, finished), .summary = null };
}

/// How a copy-in whose setup or start ended as `outcome`, told `finished`, with no next step is
/// told. No import was ever issued, so nothing was copied: a step that ended done left its
/// computer not running, and one that gave up is told as not running as well, never as a copy
/// that may be in place. One that failed is told by its own failure, but for the plain one: of an
/// import that says the copy failed, and here none was tried.
fn copyInEnd(outcome: moves.Outcome, finished: api.OperationOutcome) api.OperationOutcome {
    const not_running: api.OperationOutcome = .{ .failed = .invalid_state };
    switch (outcome) {
        .done, .gave_up => return not_running,
        .failed => {},
    }
    return switch (finished) {
        .done => finished,
        .failed => |code| switch (code) {
            .driver_failed => not_running,
            .engine_unreachable, .version_unsupported, .unauthenticated, .invalid_input, .session_evicted, .number_too_low, .content_differs, .source_full, .table_full, .record_behind, .outcome_unknown, .not_allowed => finished,
            .disk_too_small, .unknown_computer, .invalid_state, .operation_under_way, .computer_running, .invalid_host, .duplicate_secret_name, .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy => finished,
            .expired, .unknown_port, .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .changed_since_shown, .unknown_extension, .shipped_with_ravine, .extension_enabled, .manifest_refused => finished,
            .already_imported, .extension_installed, .extension_not_installed, .rule_id_taken, .unknown_panel, .panel_refused, .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import => finished,
            .invalid_port, .service_granted, .unknown_service, .once_only, .port_grant_overlaps, .unknown_port_grant => finished,
        },
    };
}

/// Ends at once every close of `computer`'s ports waiting to be asked again whose helper is no
/// longer the computer's, once the stop or the swap that held it ran: the port went with that
/// helper, and its row and operation would only hold up what is asked next. A close out with
/// its driver ends when the driver answers.
fn retireCloses(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    const state = ctx.state;
    var i: usize = 0;
    while (i < state.operations.len) {
        const op = &state.operations.items[i];
        const gone = switch (op.work) {
            .close_port => |*w| w.computer == computer and op.waitingUntil() != null and !helperMayHold(state, computer, w.helper_gen),
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => false,
            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .import_files => false,
        };
        if (gone) {
            try endOperation(ctx, i, .failed, .{ .failed = .driver_failed });
        } else {
            i += 1;
        }
    }
}

/// Where a computer whose holding operation ends lands: `to`, or stopped when its helper exited
/// meanwhile and `to` would show it running, paused or not observed.
fn landing(ctx: *const Ctx, to: api.ComputerState) api.ComputerState {
    return if (ctx.exited and showsAHelper(to)) .stopped else to;
}

/// Whether a computer in `state` is shown with a helper that runs, or may.
fn showsAHelper(state: api.ComputerState) bool {
    return switch (state) {
        .running, .paused, .not_observed => true,
        .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => false,
    };
}

/// After a holding operation's end put `computer` where `landing` says: when its helper exited,
/// nothing of its run stays.
fn endExited(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    if (!ctx.exited) return;
    switch (rowOf(&ctx.state.computers, computer).state) {
        .stopped => {
            try endRun(ctx, computer, .gone);
            dropHolders(ctx.state, computer);
        },
        .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => {},
    }
}

/// The wait before try `tries` of an effect asked again: `limits.retry_first_ns`, doubled at
/// each try, and never longer than `limits.retry_wait_max_ns`.
fn backoff(tries: u8) u64 {
    var wait: u64 = limits.retry_first_ns;
    var i: u8 = 0;
    while (i < tries and wait < limits.retry_wait_max_ns) : (i += 1) wait = checked.addClamped(wait, wait);
    return @min(wait, limits.retry_wait_max_ns);
}

/// Whether the helper of generation `gen` is, or may still be, `computer`'s.
fn helperMayHold(state: *const State, computer: ids.ComputerId, gen: u32) bool {
    const i = state_mod.indexOf(&state.computers, computer) orelse return false;
    const c = &state.computers.items[i];
    return c.helper_gen == gen and moves.mayRun(c.state);
}

/// Whether a helper may run in `computer`, and so must apply a narrowing of its policy. One that
/// does not run reads the whole policy when it starts.
fn mayRun(state: *const State, computer: ids.ComputerId) bool {
    const i = state_mod.indexOf(&state.computers, computer) orelse return false;
    return moves.mayRun(state.computers.items[i].state);
}

/// Whether the operation at `index`, whose effect failed or gave up, is asked again: a
/// narrowing while a helper may run in its computer, and a deletion, until they hold
/// (`NarrowingNotRolledBack`, `DeleteConverges`); a bind whose link still waits for it, up to
/// `limits.retries_max` times.
fn retried(state: *const State, op: *const Operation, outcome: moves.Outcome) bool {
    if (op.work.policyInfo()) |p| return p.narrowing and mayRun(state, p.computer);
    switch (op.work) {
        // An answer whose reply was lost may be written: it is sent again, the same, up to
        // `limits.retries_max` times while a helper may run and its line waits for it, never
        // reopened for a second answer that could meet the first (`YesSpentOnce`). One the
        // helper refused is not. Past the tries the line stays answered: the next copy of its
        // request, or the helper reached again, sends the answer again (`heldSeen`,
        // `helperListening`), and you may withdraw it by setting the line aside (`dismissAsk`).
        .answer_ask => |*w| {
            switch (outcome) {
                .gave_up => {},
                .done, .failed => return false,
            }
            if (w.retry.tries >= limits.retries_max or !mayRun(state, w.computer)) return false;
            const at = state_mod.askLineIndex(state.ask_lines.constSlice(), w.computer, &w.fingerprint) orelse return false;
            const line = &state.ask_lines.items[at];
            if (line.line != w.line or line.answer != w.action) return false;
            switch (line.status) {
                .answered => {},
                .held, .not_answered => return false,
            }
        },
        .delete_secret => {},
        // A close is asked again while its helper may hold the port, unless you asked it of a
        // port still wanted while the computer listens: that port stays open (`MustClose`). One
        // of a pre-granted port no pre-grant covers any more holds, whoever asked it.
        .close_port => |*w| {
            if (w.port_finished) return false;
            const ci = state_mod.indexOf(&state.computers, w.computer) orelse return false;
            const c = &state.computers.items[ci];
            if (c.helper_gen != w.helper_gen or !moves.mayRun(c.state)) return false;
            const pi = state_mod.indexOf(&state.ports, w.port) orelse return false;
            if (moves.listens(c.state) and !w.must and portWanted(state, &state.ports.items[pi])) return false;
        },
        // `RetryBind`: another program may hold the port for a while; it is tried again while the
        // link waits for it, its time has not passed and the run that asked goes on.
        .bind_callback => |*w| {
            if (w.retry.tries >= limits.retries_max or w.port_finished) return false;
            if (!bindStillWanted(state, w)) return false;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service => return false,
        .attach_secret, .detach_secret, .create_checkpoint, .open_link, .open_port, .import_files => return false,
    }
    return true;
}

/// Whether the browser may still be sent to a bind's link: the link waits, its time has not
/// passed, and the run that asked for it goes on, not closed.
fn bindStillWanted(state: *const State, w: *const state_mod.Binding) bool {
    const due = checked.addClamped(w.requested_awake_ns, limits.link_ttl_ns);
    if (state.awake_ns >= due) return false;
    if (state_mod.indexOf(&state.links, w.link.link) == null) return false;
    const ci = state_mod.indexOf(&state.computers, w.port.computer) orelse return false;
    const c = &state.computers.items[ci];
    if (c.helper_gen != w.helper_gen or !moves.listens(c.state)) return false;
    return switch (c.network_mode) {
        .closed => false,
        .open, .limited => true,
    };
}

/// Marks the line an answer that the helper took, or whose reply was lost, was sent for: the
/// helper may hold it (`AskTime.taken`).
fn answerTaken(state: *State, work: *const Work) void {
    const w = switch (work.*) {
        .answer_ask => |*w| w,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service => return,
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => return,
    };
    if (state_mod.askLineIndex(state.ask_lines.constSlice(), w.computer, &w.fingerprint)) |at| {
        if (state.ask_lines.items[at].line != w.line) return;
        switch (state.ask_lines.items[at].status) {
            .answered => state.ask_times.items[at].taken = true,
            .held, .not_answered => {},
        }
    } else {
        // A line already closed holds nothing to mark.
    }
}

/// Goes on with the drop at `index` when its driver says that the checkpoint a drop takes first
/// cannot be taken, and says whether it did. The drop deletes that checkpoint with the computer's
/// others: going on loses nothing more, and only the record's last stretch ends at none. A
/// computer whose disk is full, damaged or gone can so be removed. A driver that gave up is not
/// taken so: a helper may still write that disk.
fn dropUnsaved(ctx: *Ctx, index: usize, outcome: effects.DriverOutcome) Error!bool {
    const state = ctx.state;
    switch (outcome) {
        .failed => |f| switch (f) {
            .cannot_save => {},
            .failed, .disk_too_small, .unknown_checkpoint, .port_busy, .checkpoints_full => return false,
            .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import => return false,
        },
        .ok, .gave_up => return false,
    }
    const op = &state.operations.items[index];
    switch (op.work) {
        .control => |*w| {
            const save = w.save orelse return false;
            if (save.taken) return false;
            checkpointFailed(state, save.checkpoint);
            w.save = null;
        },
        .setup, .fork, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => return false,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => return false,
    }
    op.effect = try nextId(ids.EffectId, &state.next.effect);
    emitEffect(ctx, op);
    ctx.out.changed = true;
    return true;
}

/// Moves the operation at `index` to its next step when its driver's answer calls for one, and
/// says whether it did: the save of a restore or a drop is taken and its main effect follows; a
/// narrowing, a deletion or a bind that failed waits, and is asked again once the clock passes
/// its wait. The step gets an effect of its own, so an answer to the one before changes nothing.
fn advance(ctx: *Ctx, index: usize, outcome: moves.Outcome) Error!bool {
    const state = ctx.state;
    const op = &state.operations.items[index];
    switch (op.work) {
        .restore => |*w| if (!w.save.taken) switch (outcome) {
            .done => {
                w.save.taken = true;
                try reachCheckpoint(ctx, w.computer, w.save.checkpoint, .{ .taken = .{ .label = null, .trigger = .before_restore } });
                // A computer that ran comes back from the swap under a helper of its own, of a
                // generation never given before. The computer takes it once the swap ran: until
                // then the helper it ran under is the one heard (`StaleAnswerIgnored`).
                switch (w.before) {
                    .running, .paused => w.helper_gen = markOf(state, w.computer).nextHelperGen() catch |err| switch (err) {
                        error.Overflow => return error.CountersExhausted,
                    },
                    // A restore starts only from a state `observedAndSettled` takes: these leave
                    // the helper as it is.
                    .stopped, .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => {},
                }
            },
            .failed, .gave_up => return false,
        } else return false,
        .control => |*w| {
            const save = if (w.save) |*save| save else return false;
            if (save.taken) return false;
            switch (outcome) {
                .done => {
                    save.taken = true;
                    try reachCheckpoint(ctx, w.computer, save.checkpoint, .{ .taken = .{ .label = null, .trigger = .before_drop } });
                },
                .failed, .gave_up => return false,
            }
        },
        .set_mode, .revoke_host, .unread_host, .revoke_service, .change_rules, .apply_extension, .detach_secret, .delete_secret, .bind_callback, .close_port, .answer_ask => {
            switch (outcome) {
                .done => return false,
                .failed, .gave_up => if (!retried(state, op, outcome)) return false,
            }
            switch (op.work) {
                .bind_callback => |*w| switch (outcome) {
                    .gave_up => w.maybe_bound = true,
                    .done, .failed => {},
                },
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => {},
                .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port, .import_files => {},
            }
            const r = checked.present(op.retry());
            r.wait_until = checked.addClamped(state.awake_ns, backoff(r.tries));
            // The count stops at `limits.retries_max`: past it, a bind ends and the wait of any
            // other is at its longest.
            if (r.tries < limits.retries_max) r.tries += 1;
            // The row's effect is replaced; it goes out once the clock passes its wait.
            op.effect = try nextId(ids.EffectId, &state.next.effect);
            ctx.out.changed = true;
            return true;
        },
        .setup, .fork, .allow_host, .read_host, .attach_secret, .grant_service => return false,
        .create_checkpoint, .open_link, .open_port, .import_files => return false,
    }
    // The row's effect is replaced: the answer to the step before no longer finds it.
    op.effect = try nextId(ids.EffectId, &state.next.effect);
    emitEffect(ctx, op);
    ctx.out.changed = true;
    return true;
}

fn emitEffect(ctx: *Ctx, op: *const Operation) void {
    std.debug.assert(!ctx.out.effects.isFull());
    op.writeEffectRow(&ctx.out.effects.items[ctx.out.effects.len]);
    ctx.out.effects.len += 1;
}

/// Moves computer `id` to `to`. Why it is paused, when nobody asked for it, stays with it through
/// an operation that puts it back paused when it fails, and goes with every other state.
fn setComputerState(ctx: *Ctx, id: ids.ComputerId, to: api.ComputerState) Error!void {
    const c = rowOf(&ctx.state.computers, id);
    if (!moves.keepsPauseCause(to)) c.pause_cause = null;
    c.state = to;
    try emit(ctx, .computer_state, .{ .computer = id, .state = to, .pause_cause = c.pause_cause });
}

/// The helper of `c` holds it paused, for `cause` when it names one, and nobody asked for that: the
/// row says so, once. A computer paused already takes the cause it lacks, and never loses one.
fn pauseLands(ctx: *Ctx, c: *api.ComputerRow, cause: ?api.PauseCause) Error!void {
    switch (c.state) {
        .running => {
            c.pause_cause = cause;
            try setComputerState(ctx, c.id, .paused);
        },
        .paused => if (c.pause_cause == null and cause != null) {
            c.pause_cause = cause;
            try setComputerState(ctx, c.id, .paused);
        },
        // None of the states a pause lands on (`moves.pauses`).
        .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => {},
    }
}

/// Removes a computer and every row that belongs to it.
fn removeComputer(ctx: *Ctx, id: ids.ComputerId) Error!void {
    const state = ctx.state;
    state.computers.orderedRemove(checked.present(state_mod.indexOf(&state.computers, id)));
    state.computer_marks.orderedRemove(checked.present(state_mod.indexOf(&state.computer_marks, id)));
    meta.removeWhereComputer(&state.attachments, id);
    meta.removeWhereComputer(&state.links, id);
    meta.removeWhereComputer(&state.ports, id);
    meta.removeWhereComputer(&state.rules, id);
    meta.removeWhereComputer(&state.ask_lines, id);
    meta.removeWhereComputer(&state.ask_times, id);
    // Its extensions' rows go with it, as its rules do, and so do its listeners and the ports
    // you pre-granted on it.
    meta.removeWhereComputer(&state.extensions, id);
    meta.removeWhereComputer(&state.listeners, id);
    meta.removeWhereComputer(&state.port_grants, id);
    dropHolders(state, id);
    try emit(ctx, .computer_dropped, .{ .computer = id });
}

fn removePort(ctx: *Ctx, id: ids.PortId) Error!void {
    const index = checked.present(state_mod.indexOf(&ctx.state.ports, id));
    const computer = ctx.state.ports.items[index].computer;
    ctx.state.ports.orderedRemove(index);
    try emit(ctx, .port_closed, .{ .port = id, .computer = computer });
}

fn setPortState(ctx: *Ctx, id: ids.PortId, to: api.PortState) Error!void {
    const row = rowOf(&ctx.state.ports, id);
    row.state = to;
    try emit(ctx, .port_state, .{ .port = id, .state = to, .computer = row.computer });
}

/// How a computer reached a checkpoint: it was taken, asked for with a label or none, or the
/// computer went back to it.
const Reached = union(enum) {
    taken: struct { label: ?api.Label, trigger: api.CheckpointTrigger },
    gone_back,
};

/// A computer is now at `checkpoint`: one just taken of it, or one it went back to.
fn reachCheckpoint(ctx: *Ctx, computer: ids.ComputerId, checkpoint: ids.CheckpointId, how: Reached) Error!void {
    const c = rowOf(&ctx.state.computers, computer);
    // A fork that has no checkpoint of its own yet is at the one it was made from.
    const parent = c.last_checkpoint orelse c.parent_checkpoint;
    c.last_checkpoint = checkpoint;
    const reached: api.ComputerCheckpoint = switch (how) {
        .taken => |t| .{ .computer = computer, .checkpoint = checkpoint, .parent = parent, .taken = true, .label = t.label, .trigger = t.trigger },
        .gone_back => .{ .computer = computer, .checkpoint = checkpoint, .parent = parent, .taken = false, .label = null, .trigger = null },
    };
    try emit(ctx, .computer_checkpoint, reached);
}

/// A checkpoint that was never made is never restored or forked.
fn checkpointFailed(state: *State, checkpoint: ids.CheckpointId) void {
    if (state.failed_checkpoints.isFull()) state.failed_checkpoints.orderedRemove(0);
    state.failed_checkpoints.appendAssumeCapacity(checkpoint);
}

/// Carries out what a driver's answer means for the operation that did `work`. Every row the
/// work names is there: no call starts on a computer being made or dropped, and none races
/// with an operation under way on the same host, attachment, secret or port. A narrowing was in
/// force from the call on, and an answer never undoes it.
fn finish(ctx: *Ctx, work: *const Work, outcome: moves.Outcome) Error!?Work {
    const state = ctx.state;
    switch (work.*) {
        .setup => |*w| switch (outcome) {
            .done => {
                // A copy-in goes on with a start, then with its import once the computer runs:
                // the computer set up goes from being made to starting.
                if (w.copy_in) |copy_in| return try startForCopyIn(ctx, w.computer, copy_in);
                try setComputerState(ctx, w.computer, .stopped);
            },
            .failed, .gave_up => try removeComputer(ctx, w.computer),
        },
        .fork => |*w| switch (outcome) {
            .done => try setComputerState(ctx, w.fork, .stopped),
            .failed, .gave_up => try removeComputer(ctx, w.fork),
        },
        .control => |w| {
            // A drop whose save was not taken, and that did not go on without it (`dropUnsaved`),
            // drops nothing: the computer is where it was.
            if (w.save) |save| if (!save.taken) checkpointFailed(state, save.checkpoint);
            switch (moves.end(w.control, w.before, outcome)) {
                .state => |to| {
                    const s = landing(ctx, to);
                    try setComputerState(ctx, w.computer, s);
                    try endExited(ctx, w.computer);
                    switch (w.control) {
                        // A start's helper read the whole policy it was launched with.
                        .start => switch (outcome) {
                            .done => try confirmWhole(ctx, w.computer, w.policy_epoch),
                            .failed, .gave_up => {},
                        },
                        .stop, .pause, .@"resume", .drop => {},
                    }
                    // A computer stopped, or a start that failed, holds no secret's value, and
                    // no port a close that failed while it stopped kept.
                    switch (s) {
                        .stopped => {
                            dropHolders(state, w.computer);
                            try endRun(ctx, w.computer, .gone);
                        },
                        .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => {},
                    }
                    // A setup's copy-in is imported once its start left the computer running.
                    if (w.copy_in) |copy_in| switch (s) {
                        .running => switch (outcome) {
                            .done => return .{ .import_files = .{ .computer = w.computer, .spec = copy_in } },
                            .failed, .gave_up => {},
                        },
                        .setting_up, .stopped, .starting, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => {},
                    };
                },
                .removed => try removeComputer(ctx, w.computer),
            }
        },
        .restore => |w| {
            if (!w.save.taken) checkpointFailed(state, w.save.checkpoint);
            // A swap that ran, or may have, leaves the computer under the helper it launched:
            // that one's exit is the one that counts.
            const swapped = swapRan(&w, outcome);
            if (swapped) {
                ctx.exited = markOf(state, w.computer).swap_exited;
                // What paused the machine the swap replaced says nothing of the new one.
                rowOf(&state.computers, w.computer).pause_cause = null;
            }
            switch (outcome) {
                .done => {
                    // The swap took place once the save was taken; the computer goes back to
                    // the state it was in, at the checkpoint.
                    try setComputerState(ctx, w.computer, landing(ctx, w.before));
                    try reachCheckpoint(ctx, w.computer, w.checkpoint, .gone_back);
                },
                .failed => try setComputerState(ctx, w.computer, landing(ctx, w.before)),
                // A swap that gave up may or may not have run, and a restart may have
                // followed: where the computer is is not known. A computer that was not
                // running or paused is restarted by none, and stays as it was.
                .gave_up => try setComputerState(ctx, w.computer, landing(ctx, if (swapped) .not_observed else w.before)),
            }
            try endExited(ctx, w.computer);
            // A computer left running or not observed has, or may have, a helper handed its
            // secrets; one left stopped holds none.
            switch (rowOf(&state.computers, w.computer).state) {
                .running, .paused, .not_observed => holdAttached(state, w.computer),
                .stopped => {
                    dropHolders(state, w.computer);
                    try endRun(ctx, w.computer, .gone);
                },
                .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => {},
            }
            if (swapped) {
                // What the helper the swap replaced reported is not the new one's.
                try clearListeners(ctx, w.computer);
                const c = rowOf(&state.computers, w.computer);
                c.helper_gen = w.helper_gen;
                try emitEpochs(ctx, c);
            }
        },
        .set_mode => |w| switch (outcome) {
            .done => {
                const c = rowOf(&state.computers, w.change.computer);
                if (!markOf(state, w.change.computer).passed(w.epoch) and c.network_mode != w.change.mode) {
                    c.network_mode = w.change.mode;
                    try emit(ctx, .network_mode, w.change);
                }
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
        },
        .allow_host => |*w| try finishHostAdd(.allow, ctx, w, outcome),
        // A narrowing is asked again while a helper may run: one that failed once none runs
        // holds the computer's confirmed number below it until a helper is launched with it.
        .revoke_host, .unread_host => |*w| try finishNarrowing(ctx, w.change.computer, w.epoch, outcome),
        .change_rules => |*w| switch (outcome) {
            .done => {
                // A widening is taken in once applied, unless a narrowing passed it: that one's
                // policy left it out (`ComputerMark.last_narrowing`).
                if (!w.narrowing and !markOf(state, w.change.computer).passed(w.epoch)) try takeRuleEdit(ctx, w.change.computer, &w.change.edit);
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => {
                try policyAnswered(ctx, w.change.computer, w.epoch, false);
                // A widening an Allow & add made that failed: its answer is withdrawn.
                if (!w.narrowing) switch (w.change.edit) {
                    .add => |*r| return withdrawAdd(ctx, w.change.computer, &r.id),
                    .remove, .ask_unlisted => {},
                };
            },
        },
        // Applied: the line closes once its yes is spent. Refused by the helper, or no helper to
        // take it, when the helper holds no answer of the line: you may answer again, or the
        // line you set aside closes. A reply lost on the way says nothing of whether the helper
        // wrote it: the line stays answered, its answer sent again while a helper runs
        // (`retried`), or withdrawn as a Deny when you set it aside (`dismissAsk`). So does a
        // refusal once the helper may hold an earlier answer (`AskTime.taken`): the answer goes
        // again with the next copy of the request, once the helper is reached again, or when you
        // set the line aside again.
        .answer_ask => |*w| switch (outcome) {
            // An answer withdrawn while this one was on its way, by a failed Allow & add or by
            // you setting the line aside, goes now.
            .done, .gave_up => if (state_mod.askLineIndex(state.ask_lines.constSlice(), w.computer, &w.fingerprint)) |at| {
                const line = &state.ask_lines.items[at];
                if (line.line == w.line) if (line.answer) |now| if (now != w.action) switch (line.status) {
                    .answered => return answerAgain(state, at, now),
                    .held, .not_answered => {},
                };
            },
            .failed => if (state_mod.askLineIndex(state.ask_lines.constSlice(), w.computer, &w.fingerprint)) |at| {
                const line = &state.ask_lines.items[at];
                const t = &state.ask_times.items[at];
                if (line.line == w.line) switch (line.status) {
                    .answered => if (t.taken) {
                        // An answer withdrawn while this one was on its way goes now.
                        if (line.answer) |now| if (now != w.action) return answerAgain(state, at, now);
                    } else if (t.set_aside) {
                        try closeLine(ctx, at);
                    } else {
                        line.status = .not_answered;
                        line.answer = null;
                        try emitLine(ctx, at);
                    },
                    .held, .not_answered => {},
                };
            },
        },
        .read_host => |*w| try finishHostAdd(.read, ctx, w, outcome),
        .grant_service => |*w| switch (outcome) {
            .done => {
                const c = rowOf(&state.computers, w.change.computer);
                std.debug.assert(state_mod.serviceIndex(c, w.change.port) == null);
                // Room was kept when the call was accepted. A narrowing that passed it applied a
                // policy without the grant after it: the service stays out. The grant's id is the
                // number of the policy that made it.
                if (!markOf(state, w.change.computer).passed(w.epoch)) {
                    const grant: api.ServiceGrant = .{ .port = w.change.port, .name = w.change.name, .grant = w.epoch };
                    c.services.appendAssumeCapacity(grant);
                    try emit(ctx, .service_granted, .{ .computer = w.change.computer, .grant = grant });
                }
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
        },
        // A revoke is a narrowing, out of the row from its call on, and asked again until the
        // helper cut what the grant let through.
        .revoke_service => |*w| try finishNarrowing(ctx, w.change.computer, w.epoch, outcome),
        .attach_secret => |*w| switch (outcome) {
            .done => {
                std.debug.assert(state_mod.indexOfAttachment(state.attachments.constSlice(), w.change.secret, w.change.computer) == null);
                // Room was kept when the call was accepted.
                state.attachments.appendAssumeCapacity(.{ .secret = w.change.secret, .computer = w.change.computer, .env_var = w.change.env_var });
                try emit(ctx, .secret_attached, w.change);
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
        },
        .detach_secret => |w| switch (outcome) {
            // Only a confirmed detach takes the value out of the computer.
            .done => {
                if (holderIndex(state, w.change.secret, w.change.computer)) |h| state.holders.orderedRemove(h);
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
        },
        // A deletion ends only once every helper that held the secret wiped it.
        .delete_secret => |*w| switch (outcome) {
            .done => {
                const index = checked.present(state_mod.indexOf(&state.secrets, w.secret));
                state.secrets.orderedRemove(index);
                state.secret_digests.orderedRemove(index);
                // Its attachments went with the call (`deleteSecret`).
                var holders = meta.sweep(&state.holders);
                while (holders.next()) |h| {
                    if (h.secret != w.secret) holders.keep();
                }
                holders.finish();
                try emit(ctx, .secret_deleted, .{ .secret = w.secret });
            },
            // A deletion is asked again until it holds (`retried`): no driver's failure ends it.
            .failed, .gave_up => {},
        },
        .create_checkpoint => |*w| {
            if (ctx.exited and showsAHelper(rowOf(&state.computers, w.computer).state)) try setComputerState(ctx, w.computer, .stopped);
            switch (outcome) {
                .done => try reachCheckpoint(ctx, w.computer, w.checkpoint, .{ .taken = .{ .label = w.label, .trigger = .asked } }),
                .failed, .gave_up => checkpointFailed(state, w.checkpoint),
            }
            try endExited(ctx, w.computer);
        },
        .apply_extension => |*w| {
            const computer = w.change.computer;
            switch (outcome) {
                .done => {
                    // A widening is taken in once applied, unless a narrowing passed it: that
                    // one's policy left it out (`ComputerMark.last_narrowing`). A narrowing was
                    // taken in at its call.
                    if (!w.narrowing and !markOf(state, computer).passed(w.epoch)) switch (w.change.action) {
                        .install, .enable => try takeExtension(ctx, &w.change),
                        .disable => try takeDisable(ctx, computer, &w.change.id),
                    };
                    try policyAnswered(ctx, computer, w.epoch, true);
                },
                .failed, .gave_up => try policyAnswered(ctx, computer, w.epoch, false),
            }
            // Its parts are spent, taken in or not.
            switch (w.change.action) {
                .install, .enable => state.extension_staging.len = 0,
                .disable => {},
            }
        },
        .open_link => {},
        // An import changes nothing the engine holds: what it placed is in the computer, and
        // its line in the record (`importEnded`). A helper that exited meanwhile stops the
        // computer now.
        .import_files => |*w| {
            if (ctx.exited and showsAHelper(rowOf(&state.computers, w.computer).state)) try setComputerState(ctx, w.computer, .stopped);
            try endExited(ctx, w.computer);
        },
        .bind_callback => |*w| {
            // The browser is sent to the link only once its port is bound, while the link waits,
            // its time has not passed, and the run that asked goes on, not closed. The bind's row
            // is gone, so there is room for what follows.
            const wanted = bindStillWanted(state, w);
            const link_index = state_mod.indexOf(&state.links, w.link.link);
            switch (outcome) {
                .done => if (wanted and !w.port_finished) {
                    try resolveLink(ctx, checked.present(link_index), .approved);
                    try setPortState(ctx, w.port.port, .open);
                    return .{ .open_link = w.link };
                },
                .failed, .gave_up => {},
            }
            // Bound or not, no browser is sent: a link still waiting expires with it.
            if (link_index) |i| try resolveLink(ctx, i, .expired);
            return try portUnwanted(ctx, w.port.port, w.helper_gen, w.port_finished, outcome);
        },
        .open_port => |*w| {
            const c = rowOf(&state.computers, w.port.computer);
            const same_run = c.helper_gen == w.helper_gen and moves.listens(c.state);
            const wanted = portWanted(state, rowOf(&state.ports, w.port.port));
            switch (outcome) {
                .done => if (same_run and wanted and !w.port_finished) {
                    try setPortState(ctx, w.port.port, .open);
                    return null;
                },
                .failed, .gave_up => {},
            }
            // An open asked in this run that ended without the port open passes its listener
            // over: no pre-grant asks it again in this run.
            switch (w.port.kind) {
                .forward => if (same_run) try passListener(ctx, w.port.computer, w.port.guest_port),
                .oneshot_callback, .preview => {},
            }
            return try portUnwanted(ctx, w.port.port, w.helper_gen, w.port_finished, outcome);
        },
        .close_port => |*w| switch (outcome) {
            .done => {
                try removePort(ctx, w.port);
                return try bindAfter(ctx, w);
            },
            // A port that already forwarded its one response closes all the same, and so does
            // one whose helper is gone or no longer listens; one that still listens stays open.
            // While a stop or a restore holds the computer and its helper may outlive it, the
            // close is asked again (`retried`) rather than ending here.
            .failed, .gave_up => {
                const c = rowOf(&state.computers, w.computer);
                if (w.port_finished or c.helper_gen != w.helper_gen or !moves.listens(c.state)) {
                    try removePort(ctx, w.port);
                    return try bindAfter(ctx, w);
                } else {
                    try setPortState(ctx, w.port, .open);
                }
            },
        },
    }
    return null;
}

/// A port whose opening ended and that is not to stay open: one bound into the helper of
/// generation `helper_gen`, while that helper still is, or may be, the computer's, is closed by
/// an operation of its own, even while a stop or a restore holds the computer, since its helper
/// may outlive them; the row of any other goes. A one-shot port that already forwarded its
/// response needs no operation: its driver has it closed once that is in the log.
fn portUnwanted(ctx: *Ctx, port: ids.PortId, helper_gen: u32, port_finished: bool, outcome: moves.Outcome) Error!?Work {
    const state = ctx.state;
    const row = rowOf(&state.ports, port);
    const bound = switch (outcome) {
        .done, .gave_up => true,
        .failed => false,
    };
    const computer = row.computer;
    const c = rowOf(&state.computers, computer);
    if (bound and !port_finished and c.helper_gen == helper_gen and mayRun(state, computer)) {
        try setPortState(ctx, port, .closing);
        // Nobody asked for this close: it holds.
        return .{ .close_port = .{ .port = port, .computer = computer, .port_finished = false, .helper_gen = helper_gen, .must = true } };
    }
    try removePort(ctx, port);
    return null;
}

fn finishHostAdd(comptime kind: HostKind, ctx: *Ctx, w: *const effects.Policy(api.HostChange), outcome: moves.Outcome) Error!void {
    const state = ctx.state;
    switch (outcome) {
        .done => {
            const c = rowOf(&state.computers, w.change.computer);
            const list = switch (kind) {
                .allow => &c.hosts,
                .read => &c.read_hosts,
            };
            std.debug.assert(state_mod.hostIndex(list.constSlice(), &w.change.host) == null);
            // Room was kept when the call was accepted. A narrowing that passed it applied a
            // policy without the host after it: the host stays out.
            if (!markOf(state, w.change.computer).passed(w.epoch)) {
                list.appendAssumeCapacity(w.change.host);
                switch (kind) {
                    .allow => try emit(ctx, .host_allowed, w.change),
                    .read => try emit(ctx, .host_read, w.change),
                }
            }
            try policyAnswered(ctx, w.change.computer, w.epoch, true);
        },
        .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
    }
}

fn finishNarrowing(ctx: *Ctx, computer: ids.ComputerId, epoch: u64, outcome: moves.Outcome) Error!void {
    try policyAnswered(ctx, computer, epoch, switch (outcome) {
        .done => true,
        .failed, .gave_up => false,
    });
}

fn resolveLink(ctx: *Ctx, index: usize, outcome: api.LinkOutcome) Error!void {
    const id = ctx.state.links.items[index].id;
    const computer = ctx.state.links.items[index].computer;
    ctx.state.links.orderedRemove(index);
    try emit(ctx, .link_resolved, .{ .link = id, .outcome = outcome, .computer = computer });
}

// ---------------------------------------------------------------------------------------------
// Observations and the clock
// ---------------------------------------------------------------------------------------------

/// What comes of something a helper says until it is told that the engine has it.
pub const Fate = enum {
    /// It is taken in, as `observation` takes it.
    now,
    /// Not in the state the computer is in, and it may be once that passed: the helper says it again.
    later,
    /// The engine has it, or will never take it.
    settled,
};

/// The fate of a link, of a held request, of its yes spent and of its end, in `state` as it is
/// between two inputs. Anything else a helper says is `now`.
pub fn fateOf(state: *const State, o: *const input.Observation) Fate {
    switch (o.*) {
        .link_requested => |*l| {
            const c = &state.computers.items[state_mod.indexOf(&state.computers, l.computer) orelse return .settled];
            switch (c.network_mode) {
                .closed => return .settled,
                .open, .limited => {},
            }
            switch (fateInRun(c, l.helper_gen)) {
                .now => {},
                .later, .settled => |fate| return fate,
            }
            for (state.links.constSlice()) |*row| {
                if (row.computer == l.computer and std.mem.eql(u8, row.url.slice(), l.url.slice())) return .settled;
            }
            return if (takesOnlyLink(state, l.computer)) .later else .now;
        },
        .held => |*h| {
            const c = &state.computers.items[state_mod.indexOf(&state.computers, h.computer) orelse return .settled];
            switch (fateInRun(c, h.helper_gen)) {
                .now => {},
                .later, .settled => |fate| return fate,
            }
            if (state_mod.askLineIndex(state.ask_lines.constSlice(), h.computer, &h.fingerprint) != null) return .now;
            return if (roomForLine(state, h.computer)) .now else .later;
        },
        inline .yes_spent, .hold_ended => |*e| {
            const c = &state.computers.items[state_mod.indexOf(&state.computers, e.computer) orelse return .settled];
            if (e.helper_gen != c.helper_gen) return if (e.helper_gen > c.helper_gen) .later else .settled;
            return .now;
        },
        .port_finished, .computer_exited, .helper_listening, .listeners_seen, .computer_paused => return .now,
    }
}

/// Whether a new link of `computer`, which has one waiting already, would push out the only link of
/// another computer: a full table makes room with the oldest link of all (`observation`). Such a link
/// waits until a place is free, so that programs that ask for many never take the one you are to
/// answer. What makes room is left as it is: the engine's log is played again by it.
fn takesOnlyLink(state: *const State, computer: ids.ComputerId) bool {
    if (!state.links.isFull()) return false;
    const oldest = state.links.items[0].computer;
    if (oldest == computer or countOf(&state.links, oldest) > 1) return false;
    const own = countOf(&state.links, computer);
    // At its share, its own oldest makes room.
    return own > 0 and own < limits.links_per_computer;
}

/// The fate of what a program of `c`, in the run of its helper of generation `gen`, asks of you.
fn fateInRun(c: *const api.ComputerRow, gen: u32) Fate {
    // The helper a restore launches speaks before the restore is done.
    if (gen != c.helper_gen) return if (gen > c.helper_gen) .later else .settled;
    return switch (c.state) {
        .running, .pausing, .paused, .resuming => .now,
        // An operation that fails leaves the computer to the run it had.
        .setting_up, .starting, .stopping, .restoring, .not_observed => .later,
        .stopped, .dropping => .settled,
    };
}

/// Whether a held request of `computer` can have a line of its own (`heldSeen`): one is left of its
/// share and of the table, or its oldest line not answered or its oldest yes no request used makes room.
fn roomForLine(state: *const State, computer: ids.ComputerId) bool {
    if (askLinesOf(state, computer) >= limits.ask_lines_per_computer) {
        if (oldestNotAnswered(state, computer) != null) return true;
        return !state.operations.isFull() and oldestUnusedYes(state, computer) != null;
    }
    return !state.ask_lines.isFull();
}

fn observation(ctx: *Ctx, o: *const input.Observation) Error!void {
    const state = ctx.state;
    switch (o.*) {
        .link_requested => |*l| if (state_mod.indexOf(&state.computers, l.computer)) |index| {
            // What a driver saw of a helper of another generation, of a computer that does not
            // run or of one that is closed changes nothing: a closed computer opens no link.
            const c = &state.computers.items[index];
            if (l.helper_gen != c.helper_gen or !moves.listens(c.state)) return;
            switch (c.network_mode) {
                .closed => return,
                .open, .limited => {},
            }
            if (countOf(&state.links, l.computer) >= limits.links_per_computer) {
                // The computer's oldest pending link makes room, and says so.
                try resolveLink(ctx, checked.present(oldestLinkOf(state, l.computer)), .expired);
            } else if (state.links.isFull()) {
                // The oldest pending link makes room, and says so.
                try resolveLink(ctx, 0, .expired);
            }
            const row: api.LinkRow = .{
                .id = try nextId(ids.LinkId, &state.next.link),
                .computer = l.computer,
                .url = l.url,
                .callback_port = l.callback_port,
                .requested_awake_ns = state.awake_ns,
            };
            state.links.appendAssumeCapacity(row);
            try emit(ctx, .link_requested, row);
        } else {
            // What a driver saw of a computer the engine no longer holds changes nothing.
        },
        .port_finished => |ref| if (state_mod.indexOf(&state.ports, ref.port)) |index| {
            const p = &state.ports.items[index];
            switch (p.kind) {
                .oneshot_callback => {},
                .forward, .preview => return,
            }
            switch (p.state) {
                .open => try removePort(ctx, ref.port),
                // The driver's answer about the port is still to come: once it comes, the port
                // closes.
                .opening, .closing => {
                    // A port that is opening or closing has the operation that does it.
                    const finished: *bool = checked.present(portFinished(state, ref.port));
                    if (finished.*) return;
                    finished.* = true;
                    ctx.out.changed = true;
                },
            }
        } else {
            // What a driver saw of a port the engine no longer holds changes nothing.
        },
        .computer_exited => |e| if (state_mod.indexOf(&state.computers, e.computer)) |index| {
            const c = &state.computers.items[index];
            // An older helper's exit says nothing of the one launched since
            // (`StaleAnswerIgnored`).
            if (e.helper_gen != c.helper_gen) {
                // The helper a restore's swap launches: its exit counts once the swap ran.
                if (swapLaunches(state, e.computer, e.helper_gen)) {
                    const mark = markOf(state, e.computer);
                    if (mark.swap_exited) return;
                    mark.swap_exited = true;
                    ctx.out.changed = true;
                }
                return;
            }
            // A checkpoint being taken holds a computer that runs: its end takes the exit in.
            const exit: moves.Exit = switch (moves.exited(c.state)) {
                .stopped => if (c.op != null) .held else .stopped,
                .held, .ignored => |x| x,
            };
            switch (exit) {
                .stopped => try stopped(ctx, e.computer),
                // An operation holds the computer: it is stopped once that ends, whatever the
                // operation's driver says (`app-shows-only-real-states`).
                .held => {
                    const mark = markOf(state, e.computer);
                    if (mark.helper_exited) return;
                    mark.helper_exited = true;
                    ctx.out.changed = true;
                },
                .ignored => {},
            }
        } else {
            // The exit of a computer the engine no longer holds changes nothing.
        },
        .held => |*h| if (state_mod.indexOf(&state.computers, h.computer)) |index| {
            try heldSeen(ctx, index, h);
        } else {
            // A request held in a computer the engine no longer holds changes nothing.
        },
        .yes_spent => |*y| if (state_mod.askLineIndex(state.ask_lines.constSlice(), y.computer, &y.fingerprint)) |at| {
            try yesSpent(ctx, at, y);
        } else {
            // The yes of a line already closed, or of a computer dropped, changes nothing.
        },
        .hold_ended => |*e| if (state_mod.askLineIndex(state.ask_lines.constSlice(), e.computer, &e.fingerprint)) |at| {
            try holdEnded(ctx, at, e);
        } else {
            // A hold of a line already closed, or of a computer dropped, changes nothing.
        },
        .helper_listening => |*l| try helperListening(ctx, l),
        .listeners_seen => |*l| try listenersSeen(ctx, l),
        .computer_paused => |*p| if (state_mod.indexOf(&state.computers, p.computer)) |index| {
            const c = &state.computers.items[index];
            // An older helper says nothing of the run there is now, and an operation that holds the
            // computer says at its end where it is: the driver asks the helper again after it.
            if (p.helper_gen != c.helper_gen or c.op != null) return;
            switch (moves.pauseSeen(c.state)) {
                .lands => try pauseLands(ctx, c, p.cause),
                .ignored => {},
            }
        } else {
            // A computer the engine no longer holds changes nothing.
        },
    }
}

/// The engine reaches `l.computer`'s helper again: every answer it has not confirmed is sent to
/// it now, each with its retries counted from zero, so an answer given while the helper was away
/// reaches it however long it was away, and a line whose confirmation was lost closes.
fn helperListening(ctx: *Ctx, l: *const input.HelperListening) Error!void {
    const state = ctx.state;
    if (!helperIs(state, l.computer, l.helper_gen)) return;
    // A computer being made or dropped takes no operation but the one that makes or drops it: an
    // answer of its lines goes nowhere.
    if (moves.beingMadeOrDropped(rowOf(&state.computers, l.computer).state)) return;
    for (state.operations.slice()) |*op| switch (op.work) {
        .answer_ask => |*w| if (w.computer == l.computer) {
            const was = w.retry;
            w.retry.tries = 0;
            // One waiting out its pause is sent at once.
            if (w.retry.wait_until != null) w.retry.wait_until = state.awake_ns;
            if (was.tries != w.retry.tries or was.wait_until != w.retry.wait_until) ctx.out.changed = true;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
    for (state.ask_lines.constSlice(), 0..) |*line, at| {
        if (line.computer != l.computer) continue;
        switch (line.status) {
            .answered => if (line.answer) |action| try resendAnswer(ctx, at, action),
            .held, .not_answered => {},
        }
    }
}

/// Whether `w`, a restore that ended this way, had a swap that ran, or may have, in a computer
/// that ran: the computer is then under the helper the swap launched.
fn swapRan(w: *const state_mod.Restoring, outcome: moves.Outcome) bool {
    if (!w.save.taken) return false;
    switch (outcome) {
        .done, .gave_up => {},
        .failed => return false,
    }
    return switch (w.before) {
        .running, .paused => true,
        .stopped, .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => false,
    };
}

/// Whether a restore's swap of `computer` is out, launching its helper of generation `gen`.
fn swapLaunches(state: *const State, computer: ids.ComputerId, gen: u32) bool {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .restore => |w| if (w.computer == computer and w.save.taken) switch (w.before) {
            .running, .paused => return w.helper_gen == gen,
            .stopped, .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => return false,
        },
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .apply_extension, .grant_service, .revoke_service => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
    };
    return false;
}

fn oldestLinkOf(state: *const State, computer: ids.ComputerId) ?usize {
    for (state.links.constSlice(), 0..) |*link, i| {
        if (link.computer == computer) return i;
    }
    return null;
}

/// Whether the port `port` already forwarded its response, as the operation under way that
/// opens or closes it holds it; null when no operation does.
fn portFinished(state: *State, port: ids.PortId) ?*bool {
    for (state.operations.slice()) |*op| {
        switch (op.work) {
            .bind_callback => |*w| if (w.port.port == port) return &w.port_finished,
            .open_port => |*w| if (w.port.port == port) return &w.port_finished,
            .close_port => |*w| if (w.port == port) return &w.port_finished,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .apply_extension, .grant_service, .revoke_service => {},
            .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .import_files => {},
        }
    }
    return null;
}

fn clock(ctx: *Ctx, c: input.Clock) Error!void {
    const state = ctx.state;
    if (c.awake_ns < state.awake_ns) return;
    if (c.awake_ns > state.awake_ns) {
        state.awake_ns = c.awake_ns;
        ctx.out.changed = true;
    }
    // At most `link_expiries_per_tick` lines of asks show and links expire per tick; the
    // deadline asks for the clock again at once when more are due.
    var expired_now: usize = try showGathered(ctx, limits.link_expiries_per_tick);
    var i: usize = 0;
    while (i < state.links.len and expired_now < limits.link_expiries_per_tick) {
        if (expired(state, &state.links.items[i])) {
            try resolveLink(ctx, i, .expired);
            expired_now += 1;
        } else {
            i += 1;
        }
    }
    // Effects whose wait passed go out again, and open one-shot ports whose time passed close
    // (`PortTTL`), up to what one input puts out; the deadline asks again for the rest.
    var o: usize = 0;
    var ended_now: usize = 0;
    while (o < state.operations.len) {
        if (ctx.out.effects.len >= limits.tick_effects_max) break;
        const op = &state.operations.items[o];
        const wait = op.waitingUntil() orelse {
            o += 1;
            continue;
        };
        if (wait > state.awake_ns) {
            o += 1;
            continue;
        }
        // A bind whose link is no longer wanted or whose port already forwarded is not asked
        // again: it ends, its port closed where its last try may have bound it. Nor is a close
        // whose port already forwarded or whose helper is gone, stopped or replaced by a swap:
        // its port went with it.
        const unwanted: ?moves.Outcome = switch (op.work) {
            .bind_callback => |*w| if (!w.port_finished and bindStillWanted(state, w)) null else if (w.maybe_bound) .gave_up else .failed,
            .close_port => |*w| if (!w.port_finished and helperMayHold(state, w.computer, w.helper_gen)) null else .failed,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => null,
            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .import_files => null,
        };
        if (unwanted) |outcome| {
            // At most `limits.waits_ended_per_tick` end per tick: the deadline asks for the clock
            // again at once for the rest, their wait passed.
            if (ended_now == limits.waits_ended_per_tick) {
                o += 1;
                continue;
            }
            ended_now += 1;
            // It ends as its last try did: failed, or not known to have bound its port.
            const finished: api.OperationOutcome = switch (outcome) {
                .gave_up => .{ .failed = .outcome_unknown },
                .done, .failed => .{ .failed = .driver_failed },
            };
            try endOperation(ctx, o, outcome, finished);
            ctx.out.changed = true;
            continue;
        }
        checked.present(op.retry()).wait_until = null;
        emitEffect(ctx, op);
        ctx.out.changed = true;
        o += 1;
    }
    var p: usize = 0;
    while (p < state.ports.len and roomForOperation(ctx) and ctx.out.effects.len < limits.tick_effects_max) : (p += 1) {
        const port = &state.ports.items[p];
        if (!portExpires(port) or port.expires_awake_ns > state.awake_ns) continue;
        // Its time passed: nobody asked for this close, and it holds.
        _ = try startClose(ctx, port.id, .{ .must = true });
    }
}

test "B4: heldSeen at full share and same-timestamp repeat leave changed false" {
    const testing = std.testing;
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const out = try testing.allocator.create(Outputs);
    defer testing.allocator.destroy(out);
    invariants.fixture(st);
    const comp = st.computers.items[0].id;
    const gen = st.computers.items[0].helper_gen;

    // Repeating an existing held line at the same awake_ns with no new hold is a no-op.
    const existing = st.ask_lines.items[0];
    st.ask_times.items[0].last_ns = st.awake_ns;
    const rep_body: input.Body = .{ .observation = .{ .held = .{
        .computer = comp,
        .helper_gen = gen,
        .fingerprint = existing.fingerprint,
        .host = existing.host,
        .port = existing.port,
        .method = existing.method,
        .path = existing.path,
        .body_sha256 = existing.body_sha256,
        .rule_version = st.computers.items[0].policy_epoch,
        .copies = existing.copies,
        .rule = existing.rule,
        .tool = existing.tool,
        .service = existing.service,
    } } };
    const rep_in = try input.fromLog(&rep_body);
    try apply(st, &rep_in, out);
    try testing.expect(!out.changed);

    // Fill the computer's ask-line share, then send a brand-new fingerprint: must be a no-op.
    while (countOf(&st.ask_lines, comp) < limits.ask_lines_per_computer) {
        var fp: [32]u8 = @splat(0);
        fp[0] = @truncate(st.ask_lines.len + 10);
        var line = existing;
        line.line = st.next_ask_line;
        line.fingerprint = fp;
        st.ask_lines.appendAssumeCapacity(line);
        st.ask_times.appendAssumeCapacity(.{ .computer = comp, .line = st.next_ask_line, .first_ns = st.awake_ns, .last_ns = st.awake_ns, .shown = true });
        st.next_ask_line += 1;
    }
    var full_body = rep_body;
    full_body.observation.held.fingerprint = @splat(0xff);
    const full_in = try input.fromLog(&full_body);
    try apply(st, &full_in, out);
    try testing.expect(!out.changed);
}

test "B5: clock ends waiting bind_callback and close_port once port_finished is set" {
    const testing = std.testing;
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const out = try testing.allocator.create(Outputs);
    defer testing.allocator.destroy(out);
    invariants.fixture(st);

    // Replace fixture op 2 (open_port on port 2) with a waiting bind_callback whose port_finished is true.
    const link = st.links.items[0];
    const open_port = st.operations.items[1].work.open_port.port;
    st.operations.items[1].work = .{ .bind_callback = .{
        .link = .{ .link = link.id, .computer = link.computer, .url = link.url },
        .port = open_port,
        .requested_awake_ns = link.requested_awake_ns,
        .port_finished = true,
        .helper_gen = st.computers.items[0].helper_gen,
        .retry = .{ .tries = 1, .wait_until = st.awake_ns },
    } };
    const tick_body: input.Body = .{ .clock = .{ .awake_ns = st.awake_ns } };
    const tick_in = try input.fromLog(&tick_body);
    try apply(st, &tick_in, out);
    try testing.expectEqual(@as(u16, 0), out.effects.len);
    try testing.expect(state_mod.indexOf(&st.operations, ids.make(ids.OperationId, 2)) == null);
    try testing.expect(state_mod.indexOf(&st.ports, open_port.port) == null);

    // Same for a waiting close_port with port_finished = true.
    invariants.fixture(st);
    const comp = st.computers.items[0].id;
    const port_id = st.ports.items[0].id;
    st.ports.items[0].state = .closing;
    const close_op_id = ids.make(ids.OperationId, st.next.operation);
    st.next.operation += 1;
    const close_eff_id = ids.make(ids.EffectId, st.next.effect);
    st.next.effect += 1;
    st.operations.appendAssumeCapacity(.{
        .id = close_op_id,
        .effect = close_eff_id,
        .work = .{ .close_port = .{
            .port = port_id,
            .computer = comp,
            .port_finished = true,
            .helper_gen = st.computers.items[0].helper_gen,
            .must = true,
            .retry = .{ .tries = 1, .wait_until = st.awake_ns },
        } },
    });
    try apply(st, &tick_in, out);
    try testing.expectEqual(@as(u16, 0), out.effects.len);
    try testing.expect(state_mod.indexOf(&st.operations, close_op_id) == null);
    try testing.expect(state_mod.indexOf(&st.ports, port_id) == null);
}

test {
    // The files of the core: their tests run with it.
    _ = checked;
    _ = state_mod;
    _ = sessions;
    _ = ids;
    _ = limits;
    _ = input;
    _ = events;
    _ = effects;
    _ = moves;
    _ = projection;
    _ = invariants;
    _ = codec;
    _ = planted;
    _ = meta;
}
