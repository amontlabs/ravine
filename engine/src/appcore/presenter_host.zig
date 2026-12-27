//! One engine a presenter follows. Its worker alone waits on the engine and changes what is held of it, one
//! step at a time: what came of the state first, then a call, then one page of one read, so that no call
//! waits behind more than a page. What is held is changed under the presenter's lock, which is never held
//! while the engine is waited on, and read without it by the worker alone.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const ask = @import("presenter_ask.zig");
const actions = @import("presenter_actions.zig");
const calls = @import("presenter_calls.zig");
const damage = @import("presenter_damage.zig");
const feeds = @import("feed.zig");
const history = @import("history.zig");
const lanes = @import("presenter_lanes.zig");
const opinion_log = @import("opinion_log.zig");
const presenter = @import("presenter.zig");
const presenter_engine = @import("presenter_engine.zig");
const record_log = @import("record_log.zig");
const stratum = @import("stratum.zig");

const api = engine.api;
const raw = engine.core.ids.raw;
const Ask = ask.Ask;
const Code = presenter_engine.Code;
const Error = presenter_engine.Error;
const Now = presenter.Now;
const Presenter = presenter.Presenter;
const Projection = engine.core.projection.Projection;

/// What a step fails with that is no failure of the engine.
pub const Failure = error{ OutOfMemory, ClockFailed };

/// The longest wait for the engine, or for something to do.
const idle_ms = 1_000;
const retry_first_ms = 250;
const retry_most_ms = 5_000;
const live_max = 2_000;
/// The reads kept that no view shows, and the operations that failed.
const kept_max = 64;

pub const Config = struct {
    /// A server's name; null for the engine of this Mac.
    name: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    ssh: ?struct { target: []const u8, remote_data: ?[]const u8 = null, remote_ravine: ?[]const u8 = null } = null,
};

pub const Phase = enum { disconnected, connecting, live, resyncing };
/// Why a connection takes the place of one that worked.
pub const Reason = enum { none, reconnected, outcome_unknown, history_changed, session_evicted };

/// A check of a record, made when a read meets damage or a window asks for it. The record a read crosses into
/// may be that of a computer above, so a check that a read gave cause to and that finds nothing goes up the
/// forks.
const Probe = struct {
    is_asked: bool = false,
    /// On this connection: it was made, it was made to find the line of known damage, and it found none.
    is_tried: bool = false,
    is_located: bool = false,
    is_whole: bool = false,
    /// Only what it finds is told, not that it could not run.
    is_silent: bool = false,
    /// It goes on to the computer above, once that one is known.
    walks: bool = false,
    awaits_origin: bool = false,
};

/// What is held of one computer's record.
pub const Held = struct {
    feed: feeds.Feed,
    is_stale: bool = true,
    poll_ms: i64 = 0,
    /// The `Host.epoch` it was last read to its end in.
    epoch: u64 = 0,
    /// Why the last read of it gave none.
    code: i32 = 0,
    probe: Probe = .{},
    /// The lines and the reports on the disk, as counted when the last line read was `counted_at`.
    total_lines: u64 = 0,
    total_reports: u64 = 0,
    counted_at: ?u64 = null,
    /// What its aperture last showed, and when that is another.
    counts: stratum.Counts = .{},
    opinions_stale: bool = true,
    opinions_ms: ?i64 = null,
    backoff: opinion_log.Backoff = .{},

    pub fn isBad(held: *const Held) bool {
        return if (held.feed.check) |c| !c.is_unchecked else false;
    }

    fn deinit(held: *Held, gpa: std.mem.Allocator) void {
        held.feed.deinit(gpa);
    }
};

/// One reading of a record, a page at a time.
pub const RecordReading = struct {
    computer: u64,
    r: feeds.Reading,
    /// Where the next page begins: null for the first line.
    after: ?u64,
    /// The engine may have started again since the last line taken, and mended a record that had lost lines:
    /// that line is looked at first.
    checks_last: bool,
    epoch: u64,
};

pub const Import = struct {
    computer: u64,
    op: u64,
    state: enum { copying, ended, unseen },
    ended: ?*api.FilesImported = null,
    /// What the engine left beside the computer of it: why it stopped, or went on without something.
    notes: io.import_notes.Notes = .{ .ignored = false, .words = &.{} },

    fn deinit(i: *Import, gpa: std.mem.Allocator) void {
        if (i.ended) |e| gpa.destroy(e);
        i.notes.deinit(gpa);
    }
};

/// An operation that failed, as an event told it.
pub const Failed = struct { op: u64, kind: ?api.OperationKind, computer: ?u64, code: i32, is_waited_for: bool };

/// History, each entry as the JSON a window reads.
pub const History = struct {
    memory: std.heap.ArenaAllocator.State = .init,
    rows: []const Row = &.{},
    /// The names of `history.Built`, an object with a member for each computer.
    names: []const u8 = "{}",
    /// It may miss events.
    is_partial: bool = true,

    pub const Row = struct { computer: ?u64, category: history.Category, title: []const u8, text: []const u8 };
};

pub const Host = struct {
    p: *Presenter,
    index: u32 = 0,
    memory: std.heap.ArenaAllocator,
    config: Config,
    engine: ?presenter_engine.Engine,
    kick: presenter.Kick,
    thread: ?std.Thread = null,
    is_stopping: bool = false,

    phase: Phase = .connecting,
    reason: Reason = .none,
    /// Why the last connection ended.
    code: i32 = 0,
    conn: u64 = 0,
    /// Moves on each time the whole state is read.
    epoch: u64 = 0,
    retry_ms: i64 = 0,
    /// The person asked for a connection now, for older lines of the record shown, and for what is shown again.
    is_hurried: bool = false,
    older_lines: u32 = 0,
    reads_again: bool = false,
    /// The records a window asked to have checked, until the worker takes them up.
    checks_asked: std.ArrayList(u64) = .empty,
    delay_ms: u32 = retry_first_ms,
    /// The state shown, and the memory of the next.
    shown: ?*Projection = null,
    spare: ?*Projection = null,
    status: ?api.EngineStatus = null,
    status_ms: i64 = 0,

    records: std.AutoArrayHashMapUnmanaged(u64, *Held) = .empty,
    actions: actions.Actions = .{},
    jobs: std.ArrayList(*presenter.Job) = .empty,
    kept: std.ArrayList(*ask.Kept) = .empty,
    names: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    imports: std.ArrayList(Import) = .empty,
    failed: std.ArrayList(Failed) = .empty,
    /// The events followed, and the last one that is not among them.
    live: std.ArrayList(history.Item) = .empty,
    skipped_to: u64 = 0,
    history: History = .{},
    is_history_stale: bool = false,

    /// A call is being carried out.
    is_calling: bool = false,
    quit: ?presenter.Quit = null,
    is_quit_done: bool = false,
    quit_code: i32 = 0,
    /// The last number given before, and the history whose computers stop.
    quit_from: u64 = 0,
    quit_history: ?api.HistoryId = null,
    /// When a computer began to be made from the Linux image, while one is; null when that is not known.
    setup_since_ns: ?i64 = null,

    // The worker's own.
    /// When the engine's state was last looked at.
    looked_ns: ?i64 = null,
    /// The `Presenter.view_version` it reads for; 0 to look at the view again.
    view_seen: u64 = 0,
    /// The computer the view before showed, and whether it polled the fleet.
    viewed: struct { computer: ?u64 = null, polls: bool = false } = .{},
    lane: usize = 0,
    call: ?*api.MutationCall = null,
    read: ?*api.ReadCall = null,
    reading: ?RecordReading = null,
    asking: ?ask.Reading = null,
    opinions: ?struct { computer: u64, r: opinion_log.Reading } = null,

    pub fn create(p: *Presenter, config: *const Config) error{ OutOfMemory, OpenFailed }!*Host {
        const h = try p.gpa.create(Host);
        errdefer p.gpa.destroy(h);
        var memory: std.heap.ArenaAllocator = .init(p.gpa);
        errdefer memory.deinit();
        const arena = memory.allocator();
        var own: Config = .{
            .name = if (config.name) |name| try arena.dupe(u8, name) else null,
            .data_dir = if (config.data_dir) |dir| try arena.dupe(u8, dir) else null,
        };
        if (config.ssh) |s| own.ssh = .{
            .target = try arena.dupe(u8, s.target),
            .remote_data = if (s.remote_data) |dir| try arena.dupe(u8, dir) else null,
            .remote_ravine = if (s.remote_ravine) |path| try arena.dupe(u8, path) else null,
        };
        const kick: presenter.Kick = try .open();
        errdefer kick.close();
        h.* = .{ .p = p, .memory = memory, .config = own, .kick = kick, .engine = null };
        errdefer h.freeBuffers();
        if (try p.options.connector.make(p.options.connector.ctx, p.gpa, &h.config)) |to| {
            errdefer to.vtable.destroy(to.ctx);
            h.shown = try p.gpa.create(Projection);
            h.shown.?.history = @fromBackingInt(0);
            h.spare = try p.gpa.create(Projection);
            h.call = try p.gpa.create(api.MutationCall);
            h.read = try p.gpa.create(api.ReadCall);
            h.engine = to;
        }
        return h;
    }

    fn freeBuffers(h: *Host) void {
        const gpa = h.p.gpa;
        if (h.shown) |x| gpa.destroy(x);
        if (h.spare) |x| gpa.destroy(x);
        if (h.call) |x| gpa.destroy(x);
        if (h.read) |x| gpa.destroy(x);
    }

    /// Lets go of all that was read of the engine.
    fn letGo(h: *Host) void {
        const gpa = h.p.gpa;
        h.abandonReads();
        for (h.records.values()) |held| {
            held.deinit(gpa);
            gpa.destroy(held);
        }
        h.records.clearAndFree(gpa);
        for (h.kept.items) |kept| kept.destroy(gpa);
        h.kept.clearAndFree(gpa);
        h.history.memory.promote(gpa).deinit();
        h.history = .{};
    }

    pub fn destroy(h: *Host) void {
        const gpa = h.p.gpa;
        h.letGo();
        if (h.engine) |to| to.vtable.destroy(to.ctx);
        h.actions.deinit(gpa);
        h.jobs.deinit(gpa);
        h.dropNames();
        h.names.deinit(gpa);
        for (h.imports.items) |*i| i.deinit(gpa);
        h.imports.deinit(gpa);
        h.failed.deinit(gpa);
        h.checks_asked.deinit(gpa);
        for (h.live.items) |*item| item.deinit(gpa);
        h.live.deinit(gpa);
        h.freeBuffers();
        h.kick.close();
        h.memory.deinit();
        gpa.destroy(h);
    }

    /// The state shown; null before the first.
    pub fn state(h: *const Host) ?*const Projection {
        return if (h.epoch > 0) h.shown.? else null;
    }

    pub fn isLive(h: *const Host) bool {
        return switch (h.phase) {
            .live => true,
            .disconnected, .connecting, .resyncing => false,
        };
    }

    /// Whether what a person asks for now is carried out: the engine is there, and goes on being followed.
    pub fn isTaking(h: *const Host) bool {
        return h.isLive() and !h.is_stopping;
    }

    /// Whether a computer is being made from the Linux image, or was asked for.
    pub fn isSettingUp(h: *const Host) bool {
        for (h.actions.under_way.items) |a| switch (api.tagOf(api.MutationCall, &a.call)) {
            .computers => switch (api.tagOf(@FieldType(api.MutationCall, "computers"), api.constCaseOf(api.MutationCall, "computers", &a.call))) {
                .setup => return true,
                .import, .start, .stop, .pause, .@"resume", .drop => {},
            },
            .network, .secrets, .checkpoints, .links, .ports, .extensions => {},
        };
        const p = h.state() orelse return false;
        for (p.computers.constSlice()) |*c| switch (c.state) {
            .setting_up => if (c.parent_computer == null) return true,
            .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => {},
        };
        return false;
    }

    /// Has how far the Linux image is read at once, where a computer is being made from it and `was` says that
    /// none was: what the engine wrote of the image before `since_ns` was of another. With the lock held.
    pub fn noteSetup(h: *Host, was: bool, since_ns: ?i64) void {
        if (was or !h.isSettingUp()) return;
        h.setup_since_ns = since_ns;
        h.p.local_kick.raise();
    }

    pub fn row(h: *const Host, computer: u64) ?*const api.ComputerRow {
        const p = h.state() orelse return null;
        for (p.computers.constSlice()) |*c| if (raw(c.id) == computer) return c;
        return null;
    }

    pub fn hold(h: *Host, computer: u64) error{OutOfMemory}!*Held {
        const gpa = h.p.gpa;
        const of = try h.records.getOrPut(gpa, computer);
        if (of.found_existing) return of.value_ptr.*;
        errdefer _ = h.records.pop();
        of.value_ptr.* = try gpa.create(Held);
        of.value_ptr.*.* = .{ .feed = .{ .computer = computer } };
        return of.value_ptr.*;
    }

    // -------------------------------------------------------------------------------------------
    // The worker
    // -------------------------------------------------------------------------------------------

    pub fn isStopping(h: *Host) bool {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        return h.is_stopping;
    }

    pub fn work(h: *Host) void {
        const to = h.engine.?;
        while (true) {
            if (h.isStopping()) break;
            const wait_ms = h.step();
            if (h.isStopping()) break;
            if (wait_ms > 0) h.kick.wait(if (h.isLive()) to.vtable.waitFd(to.ctx) else null, wait_ms);
        }
        to.vtable.disconnect(to.ctx);
        h.p.mu.lock();
        defer h.p.mu.unlock();
        h.phase = .disconnected;
        h.reason = .none;
        h.code = @backingInt(Code.handle_closed);
        h.refuseUnsent();
        h.drainUnderWay();
        h.p.wipeEndedPreviewKeysForHost(h.index, .handle_closed);
        h.letGo();
        for ([_]presenter.Topic{ .fleet, .actions, .record, .history, .aux }) |topic| h.p.bump(topic);
    }

    /// Does the next thing there is to do, one wait on the engine at most. How long to wait before the next,
    /// unless something comes.
    pub fn step(h: *Host) u31 {
        return h.tryStep() catch |err| switch (err) {
            error.ClockFailed => idle_ms,
            // What was held of the engine is read again whole.
            error.OutOfMemory => {
                h.lose(error.OutOfMemory, 0);
                return idle_ms;
            },
        };
    }

    fn tryStep(h: *Host) Failure!u31 {
        if (h.isStopping()) return idle_ms;
        const now = try h.p.options.clock.now();
        if (!h.isLive()) return h.connect(now);
        try h.applyView();
        try h.follow(now);
        if (!h.isLive()) return 0;
        if (h.isStopping()) return idle_ms;
        if (try h.carryOut(now)) return 0;
        if (h.isStopping()) return idle_ms;
        for (0..lanes.all.len) |_| {
            const lane = lanes.all[h.lane];
            h.lane = (h.lane + 1) % lanes.all.len;
            if (try lane(h, now)) return 0;
        }
        return h.untilNext(now);
    }

    /// How long until something is due. Only what a lane then does counts: anything else would stay due, and the
    /// worker would never wait again.
    fn untilNext(h: *Host, now: Now) error{OutOfMemory}!u31 {
        if (h.engine.?.vtable.waitFd(h.engine.?.ctx) == null) return 0;
        var next: i64 = now.ms + idle_ms;
        for (h.kept.items) |kept| if (kept.is_wanted) {
            next = @min(next, kept.again_ms orelse next);
        };
        h.p.mu.lock();
        defer h.p.mu.unlock();
        if (h.opinionsHeld()) |held| next = @min(next, held.opinions_ms orelse next);
        for (h.records.keys(), h.records.values()) |computer, held| {
            if (h.pollEvery(computer) != null) next = @min(next, held.poll_ms);
            // The particles of the last minutes go as time passes, with no line come.
            if (held.counts.next_change_ns <= now.ns) h.countLive(held, now);
            if (held.counts.next_change_ns != stratum.never) next = @min(next, now.ms +| @divFloor(held.counts.next_change_ns -| now.ns, std.time.ns_per_ms) +| 1);
        }
        return @intCast(std.math.clamp(next - now.ms, 0, idle_ms));
    }

    /// Notes what the aperture of `held` shows now. With the lock held.
    pub fn countLive(h: *Host, held: *Held, now: Now) void {
        const before = held.counts;
        var particles: [stratum.slots_max]stratum.Particle = undefined;
        _ = held.feed.live(now.ns, &held.counts, &particles);
        h.p.bump(.record);
        const denied = @backingInt(@import("grain.zig").Kind.denied);
        if (before.of_kind[denied] != held.counts.of_kind[denied] or before.has_gap != held.counts.has_gap) h.p.bump(.fleet);
    }

    pub fn enter(h: *Host, phase: Phase, reason: Reason, code: i32) void {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        h.phase = phase;
        h.reason = reason;
        h.code = code;
        switch (phase) {
            .live => {},
            .disconnected, .connecting, .resyncing => h.refuseUnsent(),
        }
        switch (reason) {
            .history_changed => h.p.wipeEndedPreviewKeysForHost(h.index, .history_changed),
            .none, .reconnected, .outcome_unknown, .session_evicted => {},
        }
        h.p.bump(.fleet);
    }

    /// Ends the calls not sent yet and the jobs not begun, as their connection is gone: none is ever carried
    /// out later than the person asked for it, on a state they did not see. With the lock held.
    fn refuseUnsent(h: *Host) void {
        h.p.refuseJobs(&h.jobs, .handle_closed);
        var i: usize = 0;
        while (i < h.actions.under_way.items.len) {
            const a = h.actions.under_way.items[i];
            switch (a.phase) {
                .sending => h.finish(a, .{ .refused = @backingInt(Code.handle_closed) }),
                .accepted, .unknown_outcome => i += 1,
            }
        }
    }

    /// Ends every remaining action under way whose outcome can no longer be learned. With the lock held.
    fn drainUnderWay(h: *Host) void {
        while (h.actions.under_way.items.len > 0) h.finish(h.actions.under_way.items[0], .unknown);
    }

    fn connect(h: *Host, now: Now) Failure!u31 {
        h.p.mu.lock();
        const is_hurried = h.is_hurried;
        h.is_hurried = false;
        h.p.mu.unlock();
        if (!is_hurried and now.ms < h.retry_ms) return @intCast(@min(h.retry_ms - now.ms, idle_ms));
        const to = h.engine.?;
        to.vtable.connect(to.ctx) catch |err| {
            h.lose(err, now.ms);
            return 0;
        };
        // The state is the engine's, which may have been rebuilt while the two were made.
        if (to.vtable.view(to.ctx).history != to.vtable.history(to.ctx)) {
            h.replace(.history_changed, now);
            return 0;
        }
        h.delay_ms = retry_first_ms;
        h.status_ms = 0;
        try h.commitWhole(true);
        h.looked_ns = now.ns;
        return 0;
    }

    /// The connection failed with `err`: another is made after a while, or at once where the engine is there.
    pub fn lose(h: *Host, err: Error, now_ms: i64) void {
        h.abandonReads();
        h.engine.?.vtable.disconnect(h.engine.?.ctx);
        h.retry_ms = now_ms + h.delay_ms;
        h.delay_ms = @min(h.delay_ms * 2, retry_most_ms);
        h.enter(.disconnected, .none, presenter_engine.codeOf(err));
    }

    /// Makes another connection at once in place of the one that works.
    pub fn replace(h: *Host, reason: Reason, now: Now) void {
        h.abandonReads();
        h.engine.?.vtable.disconnect(h.engine.?.ctx);
        h.retry_ms = now.ms;
        h.enter(.resyncing, reason, 0);
    }

    /// Drops every read under way. What was read stays, and is read again.
    pub fn abandonReads(h: *Host) void {
        const gpa = h.p.gpa;
        if (h.reading) |*x| x.r.deinit(gpa);
        if (h.asking) |*x| {
            x.kept.is_stale = true;
            x.deinit();
        }
        if (h.opinions) |*x| x.r.deinit(gpa);
        h.reading = null;
        h.asking = null;
        h.opinions = null;
    }

    // -------------------------------------------------------------------------------------------
    // The state
    // -------------------------------------------------------------------------------------------

    fn follow(h: *Host, now: Now) Failure!void {
        const to = h.engine.?;
        const update = to.vtable.poll(to.ctx) catch |err| return h.lose(err, now.ms);
        switch (update) {
            .none => {},
            .events, .resynced => {
                if (to.vtable.view(to.ctx).history != to.vtable.history(to.ctx)) return h.replace(.history_changed, now);
                if (raw(to.vtable.view(to.ctx).seq) < raw(h.shown.?.seq)) return;
                // The engine may have started again meanwhile, its connection for calls gone with it.
                switch (update) {
                    .events => try h.commitEvents(),
                    .resynced => try h.commitWhole(false),
                    .none => unreachable,
                }
            },
        }
        h.looked_ns = now.ns;
    }

    /// Shows the state read whole: a connection's first, or one read again on the same.
    fn commitWhole(h: *Host, is_new: bool) error{OutOfMemory}!void {
        const view = h.engine.?.vtable.view(h.engine.?.ctx);
        h.spare.?.copyFrom(view);
        h.p.mu.lock();
        defer h.p.mu.unlock();
        const is_other = h.epoch == 0 or h.shown.?.history != view.history;
        const was_setting_up = !is_other and h.isSettingUp();
        if (is_other) h.forgetHistory(view) else if (raw(view.seq) > raw(h.shown.?.seq)) h.skipped_to = raw(view.seq);
        std.mem.swap(?*Projection, &h.shown, &h.spare);
        h.epoch += 1;
        if (is_new) h.conn = h.p.nextId();
        h.phase = .live;
        h.reason = .none;
        h.code = 0;
        for (h.records.values()) |held| damage.lookAgain(held);
        _ = try h.hold(0);
        for (h.shown.?.computers.constSlice()) |*c| _ = try h.hold(raw(c.id));
        for (h.records.values()) |held| held.is_stale = true;
        for (h.kept.items) |kept| kept.is_stale = true;
        h.view_seen = 0;
        try h.stateChanged();
        h.noteSetup(was_setting_up, if (is_other) null else h.looked_ns);
        h.is_history_stale = true;
    }

    /// Shows the state the events since the last one lead to.
    fn commitEvents(h: *Host) error{OutOfMemory}!void {
        const gpa = h.p.gpa;
        const to = h.engine.?;
        const view = to.vtable.view(to.ctx);
        const records = to.vtable.applied(to.ctx);
        const from = raw(h.shown.?.seq);
        h.spare.?.copyFrom(view);
        const live_before = h.live.items.len;
        for (records) |*record| if (raw(record.seq) > from) {
            const item = try history.Item.ofEvent(gpa, record, view.history) orelse continue;
            h.p.mu.lock();
            defer h.p.mu.unlock();
            h.live.append(gpa, item) catch |err| {
                var lost = item;
                lost.deinit(gpa);
                return err;
            };
        };
        var notes: std.ArrayList(Notes) = .empty;
        defer {
            for (notes.items) |*n| n.of.deinit(gpa);
            notes.deinit(gpa);
        }
        try h.readNotes(records, from, &notes);
        h.p.mu.lock();
        defer h.p.mu.unlock();
        const was_setting_up = h.isSettingUp();
        if (h.live.items.len > live_before) h.is_history_stale = true;
        const extra = h.live.items.len -| live_max;
        if (extra > 0) {
            h.skipped_to = h.live.items[extra - 1].seq;
            for (h.live.items[0..extra]) |*item| item.deinit(gpa);
            h.live.replaceRangeAssumeCapacity(0, extra, &.{});
            (try h.hold(0)).is_stale = true;
        }
        std.mem.swap(?*Projection, &h.shown, &h.spare);
        for (records) |*record| if (raw(record.seq) > from) try h.noteEvent(record, records);
        // What no import shown is of goes with the rest.
        for (notes.items) |*n| for (h.imports.items) |*i| if (i.op == n.op) std.mem.swap(io.import_notes.Notes, &i.notes, &n.of);
        try h.stateChanged();
        h.noteSetup(was_setting_up, h.looked_ns);
    }

    /// What the engine left beside a computer of the import `op`.
    const Notes = struct { op: u64, of: io.import_notes.Notes };

    /// Reads into `out` what the engine of this Mac left of each import `records` tell of. Without the lock.
    fn readNotes(h: *Host, records: []const api.EventRecord, from: u64, out: *std.ArrayList(Notes)) error{OutOfMemory}!void {
        const data = h.config.data_dir orelse return;
        for (records) |*record| if (raw(record.seq) > from) switch (api.tagOf(api.Event, &record.event)) {
            .files_imported => {
                const line = api.constCaseOf(api.Event, "files_imported", &record.event);
                try out.ensureUnusedCapacity(h.p.gpa, 1);
                out.appendAssumeCapacity(.{ .op = raw(line.op), .of = try io.import_notes.read(h.p.gpa, data, line) });
            },
            else => {},
        };
    }

    /// What follows from any other state shown. With the lock held.
    fn stateChanged(h: *Host) error{OutOfMemory}!void {
        const gpa = h.p.gpa;
        const p = h.shown.?;
        h.actions.age(p, false);
        while (h.actions.next(h.conn, p)) |x| h.finish(x[0], x[1]);
        for (p.computers.constSlice()) |*c| {
            const of = try h.names.getOrPut(gpa, raw(c.id));
            if (of.found_existing and std.mem.eql(u8, of.value_ptr.*, c.name.slice())) continue;
            errdefer if (!of.found_existing) {
                _ = h.names.remove(raw(c.id));
            };
            const name = try gpa.dupe(u8, c.name.slice());
            if (of.found_existing) gpa.free(of.value_ptr.*);
            of.value_ptr.* = name;
        }
        for (h.imports.items) |*i| switch (i.state) {
            .copying => {
                // Its end was in events not handed over one by one.
                for (p.operations.constSlice()) |*op| {
                    if (raw(op.id) == i.op) break;
                } else i.state = .unseen;
            },
            .ended, .unseen => {},
        };
        h.prune();
        for ([_]presenter.Topic{ .projection, .actions, .fleet }) |topic| h.p.bump(topic);
    }

    /// Lets go of what was read of computers that are gone, but for the records of those a computer shown
    /// was forked from: a receipt that starts on one is cut from its record.
    fn prune(h: *Host) void {
        const gpa = h.p.gpa;
        var i: usize = 0;
        while (i < h.records.count()) {
            const computer = h.records.keys()[i];
            if (h.keeps(computer)) {
                i += 1;
                continue;
            }
            h.dropReadsOf(computer);
            const held = h.records.values()[i];
            h.records.orderedRemoveAt(i);
            held.deinit(gpa);
            gpa.destroy(held);
        }
        i = 0;
        while (i < h.kept.items.len) {
            const of = h.kept.items[i].ask.computer();
            if (of == null or h.row(of.?) != null) i += 1 else h.dropKept(i);
        }
        i = 0;
        while (i < h.imports.items.len) {
            if (h.row(h.imports.items[i].computer) != null) {
                i += 1;
                continue;
            }
            h.imports.items[i].deinit(gpa);
            _ = h.imports.orderedRemove(i);
        }
    }

    fn dropReadsOf(h: *Host, computer: u64) void {
        const gpa = h.p.gpa;
        if (h.reading) |*x| if (x.computer == computer) {
            x.r.deinit(gpa);
            h.reading = null;
        };
        if (h.opinions) |*x| if (x.computer == computer) {
            x.r.deinit(gpa);
            h.opinions = null;
        };
    }

    pub fn dropKept(h: *Host, i: usize) void {
        const kept = h.kept.orderedRemove(i);
        if (h.asking) |*x| if (x.kept == kept) {
            x.deinit();
            h.asking = null;
        };
        kept.destroy(h.p.gpa);
    }

    /// The engine has another history: nothing of the one before holds in it, and its numbers are of other
    /// things. With the lock held.
    fn forgetHistory(h: *Host, view: *const Projection) void {
        const gpa = h.p.gpa;
        h.drainUnderWay();
        h.p.refuseJobs(&h.jobs, .history_changed);
        h.p.wipeEndedPreviewKeysForHost(h.index, .history_changed);
        h.actions.age(view, true);
        for (h.records.values()) |held| {
            held.feed.clear(gpa);
            const feed = held.feed;
            held.* = .{ .feed = feed };
        }
        while (h.kept.items.len > 0) h.dropKept(h.kept.items.len - 1);
        h.dropNames();
        for (h.imports.items) |*i| i.deinit(gpa);
        h.imports.clearRetainingCapacity();
        h.failed.clearRetainingCapacity();
        h.checks_asked.clearRetainingCapacity();
        for (h.live.items) |*item| item.deinit(gpa);
        h.live.clearRetainingCapacity();
        h.skipped_to = 0;
        h.history.memory.promote(gpa).deinit();
        h.history = .{};
        h.status = null;
        for ([_]presenter.Topic{ .record, .history, .aux }) |topic| h.p.bump(topic);
    }

    fn dropNames(h: *Host) void {
        var names = h.names.valueIterator();
        while (names.next()) |name| h.p.gpa.free(name.*);
        h.names.clearRetainingCapacity();
    }

    /// Takes what `record`, one of `records`, says besides the state: how an operation ended, and what is to be
    /// read again. With the lock held.
    fn noteEvent(h: *Host, record: *const api.EventRecord, records: []const api.EventRecord) error{OutOfMemory}!void {
        switch (record.event) {
            .computer_added => |*e| {
                (try h.hold(raw(e.computer))).is_stale = true;
                // A view may show it already.
                h.view_seen = 0;
            },
            .computer_checkpoint => |*e| for ([_]Ask.Tag{ .checkpoints, .receipts }) |tag| h.staleKept(tag, raw(e.computer)),
            .host_allowed, .host_revoked, .host_read, .host_unread => |*e| h.staleReach(raw(e.computer)),
            .network_mode => |e| h.staleReach(raw(e.computer)),
            .rule_added => |*e| h.staleReach(raw(e.computer)),
            .rule_removed => |*e| h.staleReach(raw(e.computer)),
            // No operation ends with it, and nothing else reads the record of a computer that does not run:
            // its last lines are in it by now.
            .computer_state => |e| switch (e.state) {
                .stopped, .paused => h.staleRecord(raw(e.computer)),
                .setting_up, .starting, .running, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => {},
            },
            .port_granted, .port_revoked => |e| h.staleRecord(raw(e.computer)),
            .secret_added, .secret_deleted => {
                h.staleRecord(0);
                h.staleKept(.secrets, null);
            },
            // Its own record is not read any more, and the engine's holds this too.
            .computer_dropped => h.staleRecord(0),
            .extension_row => |*e| h.staleExtensions(raw(e.computer)),
            .extension_row_removed => |*e| h.staleExtensions(raw(e.computer)),
            .operation_started => |*e| switch (e.kind) {
                .import_files => if (e.computer) |c| {
                    try h.noteImport(.{ .computer = raw(c), .op = raw(e.op), .state = .copying });
                },
                else => {},
            },
            .files_imported => |*e| {
                const ended = try h.p.gpa.create(api.FilesImported);
                errdefer h.p.gpa.destroy(ended);
                ended.* = e.*;
                try h.noteImport(.{ .computer = raw(e.computer), .op = raw(e.op), .state = .ended, .ended = ended });
            },
            .operation_finished => |*e| {
                const waiting = h.actions.waitingFor(raw(e.op));
                switch (e.outcome) {
                    .done => if (waiting) |a| h.finish(a, .done),
                    .failed => |code| {
                        if (h.failed.items.len == kept_max) _ = h.failed.orderedRemove(0);
                        // The state before still has its row, unless it began since.
                        const kind = for (h.spare.?.operations.constSlice()) |*op| {
                            if (op.id == e.op) break op.kind;
                        } else for (records) |*other| {
                            switch (api.tagOf(api.Event, &other.event)) {
                                .operation_started => {
                                    const started = api.constCaseOf(api.Event, "operation_started", &other.event);
                                    if (started.op == e.op) break started.kind;
                                },
                                else => {},
                            }
                        } else null;
                        try h.failed.append(h.p.gpa, .{ .op = raw(e.op), .kind = kind, .computer = if (e.computer) |c| raw(c) else null, .code = @backingInt(code), .is_waited_for = waiting != null });
                        if (waiting) |a| h.finish(a, .{ .failed = code });
                    },
                }
                if (e.computer) |c| h.staleRecord(raw(c));
                // A computer made or dropped has its entry in this Mac's settings written or gone by now.
                if (h.config.ssh == null) h.staleKept(.ssh_info, null);
            },
            else => {},
        }
    }

    fn noteImport(h: *Host, new: Import) error{OutOfMemory}!void {
        for (h.imports.items) |*i| if (i.computer == new.computer) {
            i.deinit(h.p.gpa);
            i.* = new;
            return;
        };
        try h.imports.append(h.p.gpa, new);
    }

    /// Puts away an import of `computer` that ended. With the lock held.
    pub fn dismissImport(h: *Host, computer: u64) void {
        for (h.imports.items, 0..) |*i, at| if (i.computer == computer) switch (i.state) {
            .copying => {},
            .ended, .unseen => {
                i.deinit(h.p.gpa);
                _ = h.imports.orderedRemove(at);
                h.p.bump(.actions);
                return;
            },
        };
    }

    pub fn staleRecord(h: *Host, computer: u64) void {
        if (h.records.get(computer)) |held| held.is_stale = true;
    }

    fn staleReach(h: *Host, computer: u64) void {
        h.staleKept(.hosts, computer);
        h.staleKept(.extension, computer);
    }

    fn staleExtensions(h: *Host, computer: u64) void {
        h.staleKept(.extensions, null);
        h.staleKept(.panels, null);
        h.staleKept(.extension, computer);
    }

    pub fn staleKept(h: *Host, tag: Ask.Tag, computer: ?u64) void {
        for (h.kept.items) |kept| {
            if (kept.ask == tag and (computer == null or kept.ask.computer() == computer)) kept.is_stale = true;
        }
    }

    // The calls, the reads and the checks are in files of their own.
    pub const start = calls.start;
    pub const finish = calls.finish;
    pub const carryOut = calls.carryOut;
    pub const fetch = lanes.fetch;
    pub const reply = lanes.reply;
    pub const pollEvery = lanes.pollEvery;
    pub const opinionsHeld = lanes.opinionsHeld;
    pub const keeps = damage.keeps;
    pub const damagedAbove = damage.damagedAbove;
    pub const noteDamage = damage.noteDamage;
    pub const walkAbove = damage.walkAbove;
    pub const askCheck = damage.askCheck;

    // -------------------------------------------------------------------------------------------
    // The view and History
    // -------------------------------------------------------------------------------------------

    /// Has what the view shows of this host read, and nothing else kept up to date.
    fn applyView(h: *Host) error{OutOfMemory}!void {
        const gpa = h.p.gpa;
        h.p.mu.lock();
        defer h.p.mu.unlock();
        if (h.view_seen == h.p.view_version) return;
        const view = &h.p.view;
        for (h.kept.items) |kept| {
            kept.is_wanted = false;
            if (h.reads_again) kept.is_stale = true;
        }
        h.reads_again = false;
        if (view.host == h.index) {
            try h.want(view);
            if (view.computer) |computer| if (h.records.get(computer)) |held| {
                const f = &held.feed;
                const bounds = if (view.scope) |of| try h.boundsOf(computer, of.from, of.to) else null;
                // A view with a text longer than the engine looks for is not shown.
                const scope = view.record.browse(computer, bounds).?;
                // What a window read of the list since it showed it said nothing of the disk.
                if (f.disk.show(gpa, &scope)) h.p.bump(.record);
                if (f.log.leftOut()) |out| f.disk.lacks(@min(out.last +| 1, scope.before_seq orelse std.math.maxInt(u64)));
                held.opinions_stale = true;
                if (h.viewed.computer != computer) held.is_stale = true;
            };
        }
        if (view.poll_fleet) for (h.shown.?.computers.constSlice()) |*c| try h.wantOne(&.{ .checkpoints = .{ .computer = c.id } });
        if (view.poll_fleet and !h.viewed.polls) for (h.records.values()) |held| {
            held.poll_ms = 0;
        };
        h.viewed = .{ .computer = if (view.host == h.index) view.computer else null, .polls = view.poll_fleet };
        // The oldest that no view shows go.
        var unshown: usize = 0;
        for (h.kept.items) |kept| unshown += @intFromBool(!kept.is_wanted);
        var i: usize = 0;
        while (unshown > kept_max) {
            if (h.kept.items[i].is_wanted) {
                i += 1;
                continue;
            }
            h.dropKept(i);
            unshown -= 1;
        }
        h.view_seen = h.p.view_version;
    }

    /// The lines of `computer` in the receipt from `from` to `to`, as far as those held say. The record of a
    /// computer it was forked from that is gone is read from then on, when it is one the receipt needs.
    fn boundsOf(h: *Host, computer: u64, from: u64, to: u64) error{OutOfMemory}!?[2]u64 {
        var memory: std.heap.ArenaAllocator = .init(h.p.gpa);
        defer memory.deinit();
        const said = h.p.wayOf(memory.allocator(), &.{ .host = h.index, .computer = computer, .from = from, .to = to }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownComputer => return null,
        };
        switch (said) {
            .cut => |cuts| return record_log.boundsOf(cuts, computer),
            .needs_record => |above| if (h.keeps(above)) {
                _ = try h.hold(above);
            },
            .unknown, .not_on_the_way => {},
        }
        return null;
    }

    fn want(h: *Host, view: *const presenter.View) error{OutOfMemory}!void {
        if (view.computer) |id| if (h.row(id) != null) {
            const of: ask.OfComputer = .{ .computer = @fromBackingInt(id) };
            try h.wantOne(&.{ .checkpoints = of });
            try h.wantOne(&.{ .ssh_info = of });
            switch (view.lens) {
                .network => try h.wantOne(&.{ .hosts = of }),
                .traffic => try h.wantOne(&.panels),
                .record, .diff => {},
            }
            if (view.scope) |s| {
                const to: api.CheckpointId = @fromBackingInt(s.to);
                const from: ?api.CheckpointId = if (s.from > 0) @fromBackingInt(s.from) else null;
                try h.wantOne(&.{ .receipt = .{ .computer = of.computer, .from = from, .to = to } });
                switch (view.lens) {
                    .diff => if (from != null) try h.wantOne(&.{ .diff = .{ .computer = of.computer, .from = from.?, .to = to } }),
                    .record, .network, .traffic => {},
                }
            }
            for (view.visible_panels) |*panel| try h.wantOne(&.{ .panel = .{ .computer = of.computer, .extension = panel.extension, .panel = panel.panel } });
        };
        for (view.docks) |*dock| if (dock.computer() == null or h.row(dock.computer().?) != null) try h.wantOne(dock);
    }

    fn wantOne(h: *Host, of: *const Ask) error{OutOfMemory}!void {
        const gpa = h.p.gpa;
        for (h.kept.items) |kept| if (kept.ask.eql(of)) {
            kept.is_wanted = true;
            return;
        };
        const kept = try gpa.create(ask.Kept);
        errdefer gpa.destroy(kept);
        kept.* = .{ .ask = of.* };
        try h.kept.append(gpa, kept);
    }

    /// Builds History again once what it is built from is another, and no record is being read.
    pub fn buildHistory(h: *Host, now: Now) Failure!bool {
        _ = now;
        if (!h.is_history_stale or h.reading != null) return false;
        const gpa = h.p.gpa;
        var memory: std.heap.ArenaAllocator = .init(gpa);
        errdefer memory.deinit();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const p = h.shown.?;
        const own = h.records.get(0).?;
        const own_is_whole = own.feed.is_read and !own.feed.log.mayLackLines();
        // The engine's own record holds every event, those not handed over one by one too.
        const engine_events = own.feed.events.items;
        const holds_skipped = h.skipped_to == 0 or (engine_events.len > 0 and engine_events[engine_events.len - 1].seq >= h.skipped_to);
        var is_partial = !holds_skipped or !own_is_whole or own.code != 0;
        // Put computer records before the engine's own so events held in both keep their computer's `record_of` and `line_seq`.
        const items = try arena.alloc([]const history.Item, h.records.count());
        var whole: std.ArrayList(u64) = .empty;
        var next: usize = 0;
        for (h.records.keys(), h.records.values()) |computer, held| {
            if (computer == 0) continue;
            items[next] = held.feed.events.items;
            next += 1;
            const is_whole = held.feed.is_read and !held.feed.log.mayLackLines();
            if (is_whole) try whole.append(arena, computer);
            if (h.row(computer) != null and (!is_whole or held.code != 0)) is_partial = true;
        }
        items[next] = engine_events;
        std.debug.assert(next + 1 == items.len);
        var names = h.names.keyIterator();
        if (own_is_whole) while (names.next()) |computer| try whole.append(arena, computer.*);
        const told: history.Told = .{ .records = items, .live = h.live.items, .shown = p, .names = h.names, .whole = whole.items, .server = h.config.name };
        const built = try history.build(arena, &told);
        const entries = built.entries;
        if (try history.lacksEvents(arena, &told)) is_partial = true;
        const rows = try memory.allocator().alloc(History.Row, entries.len);
        for (rows, entries) |*to, *entry| {
            to.* = .{
                .computer = entry.computer,
                .category = entry.category,
                .title = try memory.allocator().dupe(u8, entry.title),
                .text = std.json.Stringify.valueAlloc(memory.allocator(), entry, .{}) catch return error.OutOfMemory,
            };
        }
        const names_text = try namesText(arena, memory.allocator(), &built.names);
        h.is_history_stale = false;
        h.p.mu.lock();
        defer h.p.mu.unlock();
        h.history.memory.promote(gpa).deinit();
        h.history = .{ .memory = memory.state, .rows = rows, .names = names_text, .is_partial = is_partial };
        h.p.bump(.history);
        return true;
    }

    /// `names` as JSON in memory of `out`, by the computers' numbers.
    fn namesText(arena: std.mem.Allocator, out: std.mem.Allocator, names: *const std.AutoHashMapUnmanaged(u64, []const u8)) error{OutOfMemory}![]const u8 {
        const computers = try arena.alloc(u64, names.count());
        var it = names.keyIterator();
        for (computers) |*computer| computer.* = it.next().?.*;
        std.mem.sort(u64, computers, {}, std.sort.asc(u64));
        var text: std.Io.Writer.Allocating = .init(out);
        var jw: io.json.Stringify = .{ .writer = &text.writer };
        writeNames(arena, &jw, computers, names) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        };
        return text.written();
    }

    fn writeNames(arena: std.mem.Allocator, jw: *io.json.Stringify, computers: []const u64, names: *const std.AutoHashMapUnmanaged(u64, []const u8)) (error{OutOfMemory} || io.json.Error)!void {
        try jw.beginObject();
        for (computers) |computer| {
            try jw.objectField(try std.fmt.allocPrint(arena, "{d}", .{computer}));
            try io.json.writeString(jw, names.get(computer).?, null);
        }
        try jw.endObject();
    }
};
