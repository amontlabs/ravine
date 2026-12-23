//! The core's state: flat tables of fixed size that refer to each other by typed ids
//! (`tigerstyle-by-place`). Growing history, such as the catalog of checkpoints and the record,
//! lives outside it, on disk.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const events = @import("events.zig");
const effects = @import("effects.zig");
const moves = @import("moves.zig");
const invariants = @import("invariants.zig");
const input = @import("input.zig");

/// A session's last request and its reply, kept to answer a repeat of it.
pub const LastCall = struct {
    number: u64,
    content_hash: [32]u8,
    reply: api.Reply,
};

/// A caller's session (`call-ids`).
pub const Session = struct {
    id: ids.SessionId,
    /// Null before the session's first request.
    last: ?LastCall,
    /// The input that last used this session; the session used longest ago is evicted first.
    last_input: u64,
};

/// A save a restore or a drop takes first: the checkpoint, and whether it is taken. Until it
/// is, the operation's effect takes it; once it is, the operation's effect does the rest.
pub const Save = struct {
    checkpoint: ids.CheckpointId,
    taken: bool,
};

/// A control under way: the state its computer goes back to if the driver fails, and the
/// generation of the helper it concerns: the one a start launches, or the one running.
pub const Controlling = struct {
    control: moves.Control,
    computer: ids.ComputerId,
    before: api.ComputerState,
    helper_gen: u32,
    /// The policy a start's helper is launched with; the computer's current one for any other.
    policy_epoch: u64,
    /// A drop's `before_drop` checkpoint; null for every other control.
    save: ?Save,
    /// A start that a setup's copy-in follows up: once the computer runs, the copy is imported.
    /// Null for every other control.
    copy_in: ?api.ImportSpec = null,
};

/// A setup under way, and the copy-in that follows it once the computer is set up and started.
pub const SettingUp = struct {
    computer: ids.ComputerId,
    name: api.ComputerName,
    network_mode: api.NetworkMode,
    copy_in: ?api.ImportSpec,
};

/// A restore under way: the state its computer is in again once the driver has answered, and
/// the `before_restore` checkpoint it takes before its disk is swapped.
pub const Restoring = struct {
    computer: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    before: api.ComputerState,
    save: Save,
    /// The generation of the helper the computer runs under until the swap runs; once the save is
    /// taken, of a computer that ran or was paused, the new one the swap launches. The computer
    /// takes it only once the swap ran.
    helper_gen: u32,
};

/// An approved link with a callback: its port is bound first, and the link is opened only once
/// the port is (`BindFirst`). A bind that fails is tried again until the link's time passes
/// (`RetryBind`). `port_finished`: the one-shot port already forwarded its one response, so it
/// closes whatever the driver answers.
pub const Binding = struct {
    link: effects.OpenLink,
    port: effects.OpenPort,
    /// When the link was asked for: a bind is tried again only before its time passes.
    requested_awake_ns: u64,
    port_finished: bool,
    /// The generation of the helper whose program asked: the browser is sent only while it runs.
    helper_gen: u32,
    retry: effects.Retry = .{},
    /// A try gave up: the port may be bound, and is closed should the bind end unwanted.
    maybe_bound: bool = false,
};

pub const OpeningPort = struct {
    port: effects.OpenPort,
    port_finished: bool,
    /// The generation of the helper the port forwards into: opened once another runs, it closes.
    helper_gen: u32,
};

/// Policy numbers from `low` to `high`.
pub const EpochRange = struct { low: u64, high: u64 };

/// What the core keeps of a computer beside its row, never shown to a client: the highest policy
/// number its helper confirmed, the highest a helper read whole when it started, the changes
/// above that one its helper failed to apply, and whether its current helper exited while an
/// operation held it, which the operation's end then takes in.
/// When a line of an ask was raised and last joined by a copy of its request, in awake time,
/// and whether it is shown: a line waits `ask_gather_ns` before it is, so that a burst of copies
/// shows as one line.
pub const AskTime = struct {
    computer: ids.ComputerId,
    line: u32,
    first_ns: u64,
    last_ns: u64,
    shown: bool,
    /// The rule version the line's answer was given under, sent again the same with it: an
    /// Allow & add or an Always deny carries the number of the rule it added.
    answer_version: u64 = 0,
    /// Whether the helper may hold an answer of the line: it took one, or the reply to one was
    /// lost. A later answer the helper refuses then says nothing of that one, and the line is
    /// never reopened for another answer that could meet it (`YesSpentOnce`).
    taken: bool = false,
    /// Whether you set the answered line aside: it closes once the helper holds nothing of it.
    set_aside: bool = false,
};

pub const ComputerMark = struct {
    id: ids.ComputerId,
    done_max: u64,
    whole: u64,
    /// Failed changes above `whole`, by number, lowest first.
    failed: api.List(u64, limits.policy_failures_kept),
    /// When more failed than `failed` holds: the lowest and highest of those let go, each above
    /// every one it holds.
    failed_beyond: ?EpochRange,
    helper_exited: bool,
    /// While a restore's swap is out: whether the helper it launches exited. A swap that runs
    /// leaves the computer under that helper.
    swap_exited: bool,
    /// The last helper generation given out for the computer: never given again, even by a swap
    /// that failed, so what a helper says is always of one generation alone.
    last_helper_gen: u32,
    /// The number of the last narrowing of the computer's policy asked for. A widening numbered
    /// below it was asked before it, and the narrowing's policy, built from the computer's hosts,
    /// left it out: it is never taken in.
    last_narrowing: u64,

    pub fn init(id: ids.ComputerId) ComputerMark {
        return .{ .id = id, .done_max = 0, .whole = 0, .failed = .{}, .failed_beyond = null, .helper_exited = false, .swap_exited = false, .last_helper_gen = 0, .last_narrowing = 0 };
    }

    /// Whether a widening numbered `epoch` was passed by a narrowing asked after it.
    pub fn passed(m: *const ComputerMark, epoch: u64) bool {
        return m.last_narrowing > epoch;
    }

    /// Gives out the next helper generation.
    pub fn nextHelperGen(m: *ComputerMark) error{Overflow}!u32 {
        if (m.last_helper_gen == std.math.maxInt(u32)) return error.Overflow;
        m.last_helper_gen += 1;
        return m.last_helper_gen;
    }

    /// The helper failed to apply change `epoch`. A change a helper already read whole, at or
    /// below `whole`, is in force all the same: its failure says nothing.
    pub fn fail(m: *ComputerMark, epoch: u64) void {
        if (epoch <= m.whole) return;
        for (m.failed.constSlice()) |f| {
            if (f == epoch) return;
        }
        // At or above the failures let go: it joins them, so every one kept stays below them.
        if (m.failed_beyond) |b| if (epoch >= b.low) {
            m.letGo(epoch);
            return;
        };
        var kept = epoch;
        if (m.failed.isFull()) {
            const highest = m.failed.items[m.failed.len - 1];
            if (epoch > highest) {
                m.letGo(epoch);
                return;
            }
            m.failed.orderedRemove(m.failed.len - 1);
            m.letGo(highest);
            kept = epoch;
        }
        m.failed.appendAssumeCapacity(kept);
        // Kept lowest first: the one appended moves down to its place.
        var i: usize = m.failed.len - 1;
        while (i > 0 and m.failed.items[i - 1] > m.failed.items[i]) : (i -= 1) {
            const swap = m.failed.items[i - 1];
            m.failed.items[i - 1] = m.failed.items[i];
            m.failed.items[i] = swap;
        }
    }

    fn letGo(m: *ComputerMark, epoch: u64) void {
        m.failed_beyond = if (m.failed_beyond) |b| .{ .low = @min(b.low, epoch), .high = @max(b.high, epoch) } else .{ .low = epoch, .high = epoch };
    }

    /// A helper started with policy `epoch` read every change up to it whole: those are in force,
    /// a failed one among them, and a failure above it still counts.
    pub fn readWhole(m: *ComputerMark, epoch: u64) void {
        m.whole = @max(m.whole, epoch);
        m.done_max = @max(m.done_max, epoch);
        while (m.failed.len > 0 and m.failed.items[0] <= m.whole) m.failed.orderedRemove(0);
        if (m.failed_beyond) |b| {
            if (b.high <= m.whole) {
                m.failed_beyond = null;
            } else if (b.low <= m.whole) {
                // Which of those let go were at or below it is not known: the lowest that may
                // still count is the one just above it.
                m.failed_beyond = .{ .low = m.whole + 1, .high = b.high };
            }
        }
    }

    /// The lowest failed change that still counts, when one does.
    pub fn lowestFailed(m: *const ComputerMark) ?u64 {
        const kept: ?u64 = if (m.failed.len > 0) m.failed.items[0] else null;
        const beyond: ?u64 = if (m.failed_beyond) |b| b.low else null;
        if (kept) |k| return if (beyond) |b| @min(k, b) else k;
        return beyond;
    }

    /// The highest policy number the helper is confirmed to apply: the highest applied below the
    /// first change under way, `pending`, or failed, and at least the one read whole.
    pub fn confirmed(m: *const ComputerMark, pending: ?u64) u64 {
        var limit: u64 = std.math.maxInt(u64);
        if (m.lowestFailed()) |f| limit = f - 1;
        if (pending) |p| limit = @min(limit, p - 1);
        return @max(@min(m.done_max, limit), m.whole);
    }
};

/// A computer that may hold a secret's value: one it was attached to, until a detach of it is
/// confirmed, or the computer stops or is dropped.
pub const Holder = struct {
    secret: ids.SecretId,
    computer: ids.ComputerId,
};

pub const ClosingPort = struct {
    port: ids.PortId,
    computer: ids.ComputerId,
    port_finished: bool,
    /// The generation of the helper the port is in: a close that fails while a stop or a restore
    /// holds the computer is asked again while that helper may still be the computer's.
    helper_gen: u32,
    /// A close you did not ask for: of a stop, a restore, a revoke, or of a port opened when it
    /// was no longer wanted. It is asked again while the helper may hold the port, and never
    /// leaves the port open (`MustClose`).
    must: bool,
    /// The link you said yes to that waits for this port: one of the same computer, whose sign-in was
    /// given up. Its own port is bound as this one is closed (`CloseFirst`).
    then: ?ids.LinkId = null,
    retry: effects.Retry = .{},
};

/// What an operation under way does, with what it needs to end. Its effect, its kind and its
/// computer are all read from this one value, so they cannot disagree.
pub const Work = union(enum(u8)) {
    setup: SettingUp = 1,
    fork: effects.ForkComputer = 2,
    control: Controlling = 3,
    restore: Restoring = 4,
    set_mode: effects.Policy(api.SetMode) = 5,
    allow_host: effects.Policy(api.HostChange) = 6,
    revoke_host: effects.Policy(api.HostChange) = 7,
    attach_secret: effects.Policy(api.Attach) = 8,
    detach_secret: effects.Policy(api.Detach) = 9,
    delete_secret: effects.DeleteSecret = 10,
    create_checkpoint: effects.CreateCheckpoint = 11,
    open_link: effects.OpenLink = 12,
    bind_callback: Binding = 13,
    open_port: OpeningPort = 14,
    close_port: ClosingPort = 15,
    read_host: effects.Policy(api.HostChange) = 16,
    unread_host: effects.Policy(api.HostChange) = 17,
    change_rules: effects.Policy(api.RulesChange) = 18,
    answer_ask: effects.AnswerAsk = 19,
    apply_extension: effects.Policy(effects.ExtensionChange) = 20,
    import_files: effects.ImportFiles = 21,
    /// A grant of a service: in the row once applied, its id the policy's number.
    grant_service: effects.Policy(api.ServiceGrantChange) = 22,
    /// A revoke of a service: out of the row from the call on, asked until applied.
    revoke_service: effects.Policy(api.ServiceRef) = 23,

    /// Metadata of a policy-epoch operation: the computer, epoch, whether it narrows, and whether
    /// it is a secret attach/detach (which carries an epoch without rewriting network/rule policy).
    pub const PolicyInfo = struct {
        computer: ids.ComputerId,
        epoch: u64,
        narrowing: bool,
        is_secret: bool,
    };

    pub fn policyInfo(self: *const Work) ?PolicyInfo {
        return switch (self.*) {
            .set_mode => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = w.narrowing, .is_secret = false },
            .allow_host, .read_host => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = false, .is_secret = false },
            .revoke_host, .unread_host => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = true, .is_secret = false },
            .grant_service => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = false, .is_secret = false },
            .revoke_service => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = true, .is_secret = false },
            .change_rules => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = w.narrowing, .is_secret = false },
            .apply_extension => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = w.narrowing, .is_secret = false },
            .attach_secret => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = false, .is_secret = true },
            .detach_secret => |*w| .{ .computer = w.change.computer, .epoch = w.epoch, .narrowing = true, .is_secret = true },
            .setup, .fork, .control, .restore, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .answer_ask, .import_files => null,
        };
    }
};

/// An operation under way, and the one effect it issued. One row holds both, so there is never
/// an operation without its effect, nor an effect without its operation.
pub const Operation = struct {
    id: ids.OperationId,
    effect: ids.EffectId,
    work: Work,

    pub fn kind(self: *const Operation) api.OperationKind {
        return switch (self.work) {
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

    /// The computer the operation is about, if it is about one.
    pub fn computer(self: *const Operation) ?ids.ComputerId {
        return switch (self.work) {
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

    /// The computer the operation holds until it ends, if it holds one: no other operation that
    /// holds a computer starts on it meanwhile.
    pub fn holds(self: *const Operation) ?ids.ComputerId {
        return switch (self.work) {
            .setup => |*w| w.computer,
            .fork => |*w| w.fork,
            .control => |w| w.computer,
            .restore => |w| w.computer,
            .create_checkpoint => |*w| w.computer,
            // An import holds its computer running: nothing stops or swaps what it copies into.
            .import_files => |*w| w.computer,
            .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => null,
            .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .grant_service, .revoke_service => null,
        };
    }

    /// The checkpoint this operation is making, while it makes one: one asked for, or the save a
    /// restore or a drop takes first.
    pub fn making(self: *const Operation) ?ids.CheckpointId {
        return switch (self.work) {
            .create_checkpoint => |*w| w.checkpoint,
            .restore => |*w| if (w.save.taken) null else w.save.checkpoint,
            .control => |*w| if (w.save) |save| (if (save.taken) null else save.checkpoint) else null,
            .setup, .fork, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => null,
            .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => null,
        };
    }

    fn RetryPtr(comptime SelfPtr: type) type {
        return if (@typeInfo(SelfPtr).pointer.attrs.@"const") ?*const effects.Retry else ?*effects.Retry;
    }

    fn retryOf(self: anytype) RetryPtr(@TypeOf(self)) {
        return switch (self.work) {
            .set_mode => |*w| &w.retry,
            .revoke_host => |*w| &w.retry,
            .unread_host => |*w| &w.retry,
            .revoke_service => |*w| &w.retry,
            // A narrowing of the rules, and an answer, are asked until they hold.
            .change_rules => |*w| if (w.narrowing) &w.retry else null,
            .apply_extension => |*w| if (w.narrowing) &w.retry else null,
            .answer_ask => |*w| &w.retry,
            .detach_secret => |*w| &w.retry,
            .delete_secret => |*w| &w.retry,
            .bind_callback => |*w| &w.retry,
            .close_port => |*w| &w.retry,
            .setup, .fork, .control, .restore, .allow_host, .read_host, .attach_secret, .create_checkpoint => null,
            // An import is never asked again by the core: a copy that may have been placed is
            // told as such (`outcome_unknown`), never placed twice.
            .open_link, .open_port, .import_files, .grant_service => null,
        };
    }

    /// How often this operation's effect was asked again, when its work is one asked again: a
    /// narrowing, a deletion, a bind, a close.
    pub fn retry(self: *Operation) ?*effects.Retry {
        return retryOf(self);
    }

    /// The awake time until which this operation's effect waits before it is asked again; null
    /// while the effect is out with its driver.
    pub fn waitingUntil(self: *const Operation) ?u64 {
        const r = retryOf(self) orelse return null;
        return r.wait_until;
    }

    /// Writes what a driver is asked to do for this operation directly into `out`.
    pub fn writeEffectRow(self: *const Operation, out: *effects.EffectRow) void {
        out.id = self.effect;
        out.op = self.id;
        writeEffectOf(&self.work, &out.effect);
    }

    /// What a driver is asked to do for this operation.
    pub fn effectRow(self: *const Operation) effects.EffectRow {
        var out: effects.EffectRow = undefined;
        self.writeEffectRow(&out);
        return out;
    }
};

fn writeEffectOf(work: *const Work, out: *effects.Effect) void {
    switch (work.*) {
        .setup => |*w| out.* = .{ .setup_computer = .{ .computer = w.computer, .name = w.name, .network_mode = w.network_mode } },
        .fork => |*w| out.* = .{ .fork_computer = w.* },
        .control => |*w| if (w.save) |save| (if (save.taken)
            controlEffect(w, out)
        else {
            out.* = .{ .create_checkpoint = .{ .computer = w.computer, .checkpoint = save.checkpoint, .label = null, .trigger = .before_drop } };
        }) else controlEffect(w, out),
        .restore => |*w| out.* = if (w.save.taken)
            .{ .restore_checkpoint = .{ .computer = w.computer, .checkpoint = w.checkpoint, .save = w.save.checkpoint, .helper_gen = w.helper_gen } }
        else
            .{ .create_checkpoint = .{ .computer = w.computer, .checkpoint = w.save.checkpoint, .label = null, .trigger = .before_restore } },
        .set_mode => |*w| out.* = .{ .update_network_mode = w.* },
        .allow_host => |*w| out.* = .{ .allow_host = w.* },
        .revoke_host => |*w| out.* = .{ .revoke_host = w.* },
        .read_host => |*w| out.* = .{ .read_host = w.* },
        .unread_host => |*w| out.* = .{ .unread_host = w.* },
        .change_rules => |*w| out.* = .{ .change_rules = w.* },
        .apply_extension => |*w| out.* = .{ .apply_extension = w.* },
        .grant_service => |*w| out.* = .{ .grant_service = w.* },
        .revoke_service => |*w| out.* = .{ .revoke_service = w.* },
        .answer_ask => |*w| out.* = .{ .answer_ask = w.* },
        .attach_secret => |*w| out.* = .{ .attach_secret = w.* },
        .detach_secret => |*w| out.* = .{ .detach_secret = w.* },
        .delete_secret => |*w| out.* = .{ .delete_secret = w.* },
        .create_checkpoint => |*w| out.* = .{ .create_checkpoint = w.* },
        .open_link => |*w| out.* = .{ .open_link = w.* },
        .bind_callback => |*w| out.* = .{ .open_port = w.port },
        .open_port => |*w| out.* = .{ .open_port = w.port },
        .close_port => |*w| out.* = .{ .close_port = .{ .port = w.port } },
        .import_files => |*w| out.* = .{ .import_files = w.* },
    }
}

fn controlEffect(w: *const Controlling, out: *effects.Effect) void {
    const ref: api.ComputerRef = .{ .computer = w.computer };
    out.* = switch (w.control) {
        .start => .{ .start_computer = .{ .computer = w.computer, .helper_gen = w.helper_gen, .policy_epoch = w.policy_epoch } },
        .stop => .{ .stop_computer = ref },
        .pause => .{ .pause_computer = ref },
        .@"resume" => .{ .resume_computer = ref },
        .drop => .{ .drop_computer = ref },
    };
}

/// Whether an operation of `kind` holds its computer until it ends. A client is told the kind
/// of an operation, and learns from it what the operation holds.
pub fn holdsComputer(kind: api.OperationKind) bool {
    return switch (kind) {
        .setup, .start, .stop, .pause, .@"resume", .drop, .create_checkpoint, .restore_checkpoint, .fork, .import_files => true,
        .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => false,
        .open_link, .open_port, .close_port => false,
        .install_extension, .disable_extension, .enable_extension, .grant_service, .revoke_service => false,
    };
}

/// What an operation under way works on, to refuse a call that would race with it.
pub const Touch = union(enum) {
    /// A computer's own state: its setup, a control of it.
    computer: ids.ComputerId,
    /// A fork being made, and the computer it is made from, which it reads.
    fork: struct { fork: ids.ComputerId, source: ids.ComputerId },
    network_mode: ids.ComputerId,
    host: struct { computer: ids.ComputerId, host: *const api.Host, allows: bool },
    /// Reading of a host's traffic being turned on (`reads`) or off.
    read: struct { computer: ids.ComputerId, host: *const api.Host, reads: bool },
    attach: struct { computer: ids.ComputerId, secret: ids.SecretId, env_var: *const api.EnvVar },
    detach: struct { computer: ids.ComputerId, secret: ids.SecretId },
    /// A secret being deleted.
    secret: ids.SecretId,
    checkpoint_being_made: struct { computer: ids.ComputerId, checkpoint: ids.CheckpointId },
    restore: ids.ComputerId,
    link: ids.ComputerId,
    port: struct { computer: ids.ComputerId, port: ids.PortId },
    /// A computer's rules, or asking on its unlisted hosts, being changed.
    rules: struct { computer: ids.ComputerId, edit: *const api.RuleEdit },
    /// An answer to a line of a computer's ask on its way.
    answer: struct { computer: ids.ComputerId, fingerprint: *const [32]u8, line: u32 },
    /// An extension's change of a computer under way: one at a time on each computer, and one
    /// install or enable at a time of every computer, as it holds the parts staged in one place.
    extension: struct { computer: ids.ComputerId, stages: bool },
    /// A service of a computer being granted (`grants`) or revoked, by its port.
    service: struct { computer: ids.ComputerId, port: u16, grants: bool },
};

pub fn touches(work: *const Work) Touch {
    return switch (work.*) {
        .setup => |*w| .{ .computer = w.computer },
        .fork => |*w| .{ .fork = .{ .fork = w.fork, .source = w.source } },
        .control => |w| .{ .computer = w.computer },
        .import_files => |*w| .{ .computer = w.computer },
        .restore => |w| .{ .restore = w.computer },
        .set_mode => |w| .{ .network_mode = w.change.computer },
        .allow_host => |*w| .{ .host = .{ .computer = w.change.computer, .host = &w.change.host, .allows = true } },
        .revoke_host => |*w| .{ .host = .{ .computer = w.change.computer, .host = &w.change.host, .allows = false } },
        .read_host => |*w| .{ .read = .{ .computer = w.change.computer, .host = &w.change.host, .reads = true } },
        .unread_host => |*w| .{ .read = .{ .computer = w.change.computer, .host = &w.change.host, .reads = false } },
        .attach_secret => |*w| .{ .attach = .{ .computer = w.change.computer, .secret = w.change.secret, .env_var = &w.change.env_var } },
        .detach_secret => |w| .{ .detach = .{ .computer = w.change.computer, .secret = w.change.secret } },
        .delete_secret => |w| .{ .secret = w.secret },
        .create_checkpoint => |*w| .{ .checkpoint_being_made = .{ .computer = w.computer, .checkpoint = w.checkpoint } },
        .open_link => |*w| .{ .link = w.computer },
        .bind_callback => |*w| .{ .port = .{ .computer = w.port.computer, .port = w.port.port } },
        .open_port => |*w| .{ .port = .{ .computer = w.port.computer, .port = w.port.port } },
        .close_port => |w| .{ .port = .{ .computer = w.computer, .port = w.port } },
        .change_rules => |*w| .{ .rules = .{ .computer = w.change.computer, .edit = &w.change.edit } },
        .answer_ask => |*w| .{ .answer = .{ .computer = w.computer, .fingerprint = &w.fingerprint, .line = w.line } },
        .apply_extension => |*w| .{ .extension = .{ .computer = w.change.computer, .stages = switch (w.change.action) {
            .install, .enable => true,
            .disable => false,
        } } },
        .grant_service => |*w| .{ .service = .{ .computer = w.change.computer, .port = w.change.port, .grants = true } },
        .revoke_service => |*w| .{ .service = .{ .computer = w.change.computer, .port = w.change.port, .grants = false } },
    };
}

/// The parts staged for an extension's install or enable (`input.ExtensionPart`): the computer,
/// the extension and the digest of the manifest they were read from, how many there are to be,
/// and those staged so far, in order. One at a time, for every computer: the next part 0 starts
/// it again, and it is kept while the install or enable it was staged for is under way.
pub const ExtensionStaging = struct {
    computer: ids.ComputerId,
    id: api.ExtensionId,
    digest: [32]u8,
    total: u16,
    items: api.List(input.ExtensionItem, limits.extension_items),
};

/// The digest of a secret's value (`api.secretValueDigest`), kept by the secret's id.
pub const SecretDigest = struct {
    id: ids.SecretId,
    value_digest: [32]u8,
};

/// The next id of each kind. Counters only grow.
pub const Counters = struct {
    session: u64 = 1,
    computer: u64 = 1,
    secret: u64 = 1,
    link: u64 = 1,
    port: u64 = 1,
    operation: u64 = 1,
    effect: u64 = 1,
    checkpoint: u64 = 1,
};

pub const State = struct {
    history: ids.HistoryId,
    /// The number of the last input that changed this state.
    last_input: u64,
    /// The awake time of the last clock input.
    awake_ns: u64,
    next: Counters,
    /// The number of the next ask line, of any computer: a line's number is never given twice,
    /// so a yes the helper spent is never taken for one given later.
    next_ask_line: u32,
    sessions: api.List(Session, limits.sessions),
    computers: api.List(api.ComputerRow, limits.computers),
    secrets: api.List(api.SecretRow, limits.secrets),
    attachments: api.List(api.AttachmentRow, limits.secret_attachments),
    links: api.List(api.LinkRow, limits.links),
    ports: api.List(api.PortRow, limits.ports),
    /// The operations under way, each with its effect.
    operations: api.List(Operation, limits.operations),
    /// Checkpoints whose creation failed lately, so a restore or a fork of one is refused. The
    /// catalog on disk is the authority for older ones.
    failed_checkpoints: api.List(ids.CheckpointId, limits.failed_checkpoints),
    /// The digest of each secret's value, in the order of `secrets`: the engine checks the values
    /// its store gives back at start against them. Clients never see them.
    secret_digests: api.List(SecretDigest, limits.secrets),
    /// One mark per computer, in the order of `computers`.
    computer_marks: api.List(ComputerMark, limits.computers),
    /// Every computer that may hold a secret's value.
    holders: api.List(Holder, limits.holders),
    /// Every computer's rules (`allow-hold-or-deny`).
    rules: api.List(api.RuleRow, limits.rules),
    /// The lines of every computer's open ask (`held-requests-and-asks`).
    ask_lines: api.List(api.AskLineRow, limits.ask_lines),
    /// When each line of `ask_lines`, at the same index, was raised and last joined, and whether
    /// it is shown yet: the engine's own, never sent to a client.
    ask_times: api.List(AskTime, limits.ask_lines),
    /// How long a new line waits before it is shown (`limits.ask_gather_ns`).
    ask_gather_ns: u64,
    /// The extensions installed on each computer, enabled or disabled
    /// (`importing-an-extension`).
    extensions: api.List(api.ExtensionRow, limits.extension_installs),
    /// The parts staged for the next install or enable, or for the one under way: at most one.
    extension_staging: api.List(ExtensionStaging, 1),
    /// What each computer whose run may go on last reported it listens on, with whether each
    /// was passed over (`ports-reached-from-your-mac`). A computer's rows are together, in the
    /// order of its last report.
    listeners: api.List(api.ListenerRow, limits.listeners),
    /// The ranges of ports you pre-granted on each computer: kept while the computer is, across
    /// its stops and starts.
    port_grants: api.List(api.PortRange, limits.port_grants),
    /// Whether a pre-granted listener still waits to be opened though there is room: one input
    /// opens as many as its events and effects hold, and the clock is asked for at once for the
    /// rest.
    realise_due: bool,
    /// Where the search for a free port of your Mac starts, as an offset from
    /// `limits.host_port_first`: just past the last given port your Mac refused as busy, so a
    /// port another program holds is not given again while another is free.
    host_port_from: u16,
    ring: events.Ring,

    /// The number of the newest policy of `computer` its row holds whole: its last number, or
    /// the one before a widening still under way that no narrowing passed, whose host or mode
    /// the row takes in only once it is applied. A helper launched from the row is given this
    /// number, so that the widening's own policy, numbered above it, is still applied to it.
    pub fn rowPolicyEpoch(self: *const State, computer: ids.ComputerId) u64 {
        const c = &self.computers.items[indexOf(&self.computers, computer) orelse return 0];
        const mark = &self.computer_marks.items[indexOf(&self.computer_marks, computer) orelse return c.policy_epoch];
        var epoch = c.policy_epoch;
        for (self.operations.constSlice()) |*op| {
            const p = op.work.policyInfo() orelse continue;
            if (p.is_secret or p.narrowing or p.computer != computer or mark.passed(p.epoch)) continue;
            epoch = @min(epoch, p.epoch - 1);
        }
        return epoch;
    }

    /// The parts staged for `change`, an install or an enable under way: the staging names its
    /// computer, its extension and its digest, and holds every part. Null for a disable.
    pub fn stagedOf(self: *const State, change: *const effects.ExtensionChange) ?*const ExtensionStaging {
        switch (change.action) {
            .install, .enable => {},
            .disable => return null,
        }
        if (self.extension_staging.len == 0) return null;
        const s = &self.extension_staging.items[0];
        if (!stagingNames(s, change.computer, &change.id, &change.digest)) return null;
        if (s.items.len != s.total) return null;
        return s;
    }

    /// Sets up the state of a new history, in place: the state is too large for the stack.
    pub fn init(self: *State, history: ids.HistoryId) void {
        self.history = history;
        self.last_input = 0;
        self.awake_ns = 0;
        self.next = .{};
        self.next_ask_line = 1;
        self.sessions.len = 0;
        self.computers.len = 0;
        self.secrets.len = 0;
        self.attachments.len = 0;
        self.links.len = 0;
        self.ports.len = 0;
        self.operations.len = 0;
        self.failed_checkpoints.len = 0;
        self.secret_digests.len = 0;
        self.computer_marks.len = 0;
        self.holders.len = 0;
        self.rules.len = 0;
        self.ask_lines.len = 0;
        self.ask_times.len = 0;
        self.ask_gather_ns = limits.ask_gather_ns;
        self.extensions.len = 0;
        self.extension_staging.len = 0;
        self.listeners.len = 0;
        self.port_grants.len = 0;
        self.realise_due = false;
        self.host_port_from = 0;
        self.ring.last = 0;
        self.ring.clients_from = 0;
    }

    pub fn lastEvent(self: *const State) ids.EventSeq {
        return ids.make(ids.EventSeq, self.ring.last);
    }

    /// Fails unless everything that holds of a state between two inputs holds of this one
    /// (`invariants.zig`).
    pub fn check(self: *const State) invariants.InvariantError!void {
        return invariants.checkState(self);
    }
};

pub fn stagingNames(s: *const ExtensionStaging, computer: ids.ComputerId, id: *const api.ExtensionId, digest: *const [32]u8) bool {
    return s.computer == computer and s.id.eql(id) and std.mem.eql(u8, &s.digest, digest);
}

/// The position of the row whose id is `id`, if the table holds one. Every keyed table is kept
/// strictly sorted by `id` (`IdsOutOfOrder`), so binary search finds it in O(log n).
pub fn indexOf(list: anytype, id: anytype) ?usize {
    const target = ids.raw(id);
    const items = list.constSlice();
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const cur = ids.raw(items[mid].id);
        if (cur == target) return mid;
        if (cur < target) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return null;
}

pub fn indexOfAttachment(attachments: []const api.AttachmentRow, secret: ids.SecretId, computer: ids.ComputerId) ?usize {
    for (attachments, 0..) |*row, i| {
        if (row.secret == secret and row.computer == computer) return i;
    }
    return null;
}

pub fn hostIndex(hosts: []const api.Host, host: *const api.Host) ?usize {
    for (hosts, 0..) |*h, i| {
        if (h.eql(host)) return i;
    }
    return null;
}

pub fn serviceIndex(c: *const api.ComputerRow, port: u16) ?usize {
    for (c.services.constSlice(), 0..) |*g, i| {
        if (g.port == port) return i;
    }
    return null;
}

pub fn askLineIndex(lines: []const api.AskLineRow, computer: ids.ComputerId, fingerprint: *const [32]u8) ?usize {
    for (lines, 0..) |*row, i| {
        if (row.computer == computer and std.mem.eql(u8, &row.fingerprint, fingerprint)) return i;
    }
    return null;
}

pub fn extensionRowIndex(rows: []const api.ExtensionRow, computer: ids.ComputerId, id: *const api.ExtensionId) ?usize {
    for (rows, 0..) |*row, i| {
        if (row.computer == computer and row.id.eql(id)) return i;
    }
    return null;
}

/// Whether one of `links` that waits for your yes is to come back at `port` of `computer`: what listens
/// there is the program of that sign-in, and the port of your Mac it needs is that same one.
pub fn signInWaits(links: []const api.LinkRow, computer: ids.ComputerId, port: u16) bool {
    for (links) |*link| {
        if (link.computer == computer and link.callback_port == port) return true;
    }
    return false;
}

pub fn coveredBy(grants: []const api.PortRange, computer: ids.ComputerId, port: u16) bool {
    for (grants) |g| {
        if (g.computer == computer and g.first <= port and port <= g.last) return true;
    }
    return false;
}
