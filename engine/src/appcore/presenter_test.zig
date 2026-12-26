//! A presenter held to the protocol checked in `mac-app`, against an engine that answers as it is told: the
//! laws of `StoreStateMachineTests`, each step taken by the test, and the wake and the quit with its workers
//! running.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const ask = @import("presenter_ask.zig");
const presenter = @import("presenter.zig");
const presenter_engine = @import("presenter_engine.zig");
const presenter_host = @import("presenter_host.zig");
const presenter_read = @import("presenter_read.zig");
const stratum = @import("stratum.zig");

const api = engine.api;
const raw = engine.core.ids.raw;
const testing = std.testing;
const gpa = testing.allocator;
const sys = io.sys;
const Code = presenter_engine.Code;
const Presenter = presenter.Presenter;
const Projection = engine.core.projection.Projection;
const second = std.time.ns_per_s;

/// An engine in memory: its state, the lines of its records, and what it is told to fail with.
const Sim = struct {
    mu: sys.Mutex = .{},
    memory: std.heap.ArenaAllocator = .init(gpa),
    /// The engine's own state, and the one the connection follows.
    truth: *Projection,
    view: *Projection,
    pinned: api.HistoryId = @fromBackingInt(1),
    is_up: bool = true,
    is_connected: bool = false,
    is_cancelled: bool = false,
    connections: usize = 0,
    /// The events not followed yet, and those of the last poll.
    events: std.ArrayList(api.EventRecord) = .empty,
    applied: std.ArrayList(api.EventRecord) = .empty,
    /// The next poll reads the state whole.
    resyncs: bool = false,
    /// What the next calls end with in place of being carried out, and whether they are all the same.
    call_errors: std.ArrayList(presenter_engine.Error) = .empty,
    carries_out_lost: bool = false,
    drop_after_call: bool = false,
    refuses: ?api.ErrorCode = null,
    fails_status: bool = false,
    /// Operations end with their call, or when the test says.
    ends_at_once: bool = true,
    next_op: u64 = 100,
    accepted: api.Accepted = .unchanged,
    reply: *api.ReadReply,
    /// The lines of each record, one string each, numbered from 1; computer 0 is the engine's own.
    records: std.AutoArrayHashMapUnmanaged(u64, std.ArrayList([]const u8)) = .empty,
    page_lines: usize = 1_000,
    empty_record_pages: bool = false,
    /// The records that are damaged, and the reads that meet it.
    damaged: std.ArrayList(u64) = .empty,
    /// What the next check of a record is refused with.
    verify_code: ?api.ErrorCode = null,
    read_errors: std.ArrayList(struct { tag: ask.Ask.Tag, code: api.ErrorCode }) = .empty,
    next_read_error: ?presenter_engine.Error = null,
    is_stopped: bool = false,
    /// What the next job is refused with, and whether every job is answered with a preview's key.
    job_code: ?api.ErrorCode = null,
    mislabels: bool = false,
    /// The presenter it looks at the lock of as it makes a connection, and whether that was held.
    watched: ?*Presenter = null,
    was_locked: bool = false,
    /// What was asked of it, in order.
    log: std.ArrayList(u8) = .empty,
    secrets_seen: std.ArrayList([]const u8) = .empty,
    ms: i64 = 0,

    fn create() !*Sim {
        const s = try gpa.create(Sim);
        s.* = .{ .truth = try gpa.create(Projection), .view = try gpa.create(Projection), .reply = try gpa.create(api.ReadReply) };
        s.truth.history = @fromBackingInt(1);
        s.truth.seq = @fromBackingInt(1);
        inline for (.{ "computers", "secrets", "attachments", "links", "ports", "operations", "rules", "ask_lines", "extensions", "listeners", "port_grants" }) |name| @field(s.truth, name).len = 0;
        s.view.copyFrom(s.truth);
        return s;
    }

    fn destroy(s: *Sim) void {
        s.memory.deinit();
        gpa.destroy(s.truth);
        gpa.destroy(s.view);
        gpa.destroy(s.reply);
        gpa.destroy(s);
    }

    fn arena(s: *Sim) std.mem.Allocator {
        return s.memory.allocator();
    }

    fn note(s: *Sim, comptime text: []const u8, args: anytype) void {
        s.log.print(s.arena(), text ++ "\n", args) catch @panic("no memory");
    }

    fn count(s: *Sim, text: []const u8) usize {
        s.mu.lock();
        defer s.mu.unlock();
        return std.mem.count(u8, s.log.items, text);
    }

    /// Adds computer `id`, forked from another when `from` says one, whose record begins with that.
    fn addComputer(s: *Sim, id: u64, state: api.ComputerState, from: ?[2]u64) !void {
        s.mu.lock();
        defer s.mu.unlock();
        const name: api.ComputerName = try .init(try std.fmt.allocPrint(s.arena(), "c{d}", .{id}));
        try s.addLine(id, "computer_added", if (from) |f| try std.fmt.allocPrint(s.arena(), ",\"parent_computer\":{d},\"parent_checkpoint\":{d}", .{ f[0], f[1] }) else ",\"parent_computer\":null,\"parent_checkpoint\":null");
        try s.emit(.{ .computer_added = .{ .computer = @fromBackingInt(id), .name = name, .state = state, .network_mode = .open, .parent_computer = if (from) |f| @fromBackingInt(f[0]) else null, .parent_checkpoint = if (from) |f| @fromBackingInt(f[1]) else null, .op = null } });
    }

    /// Applies `event` to the engine's state, and has it followed.
    fn emit(s: *Sim, event: api.Event) !void {
        const record: api.EventRecord = .{ .seq = @fromBackingInt(raw(s.truth.seq) + 1), .ends_input = true, .event = event };
        try s.truth.apply(&record);
        try s.events.append(s.arena(), record);
    }

    /// Adds a line of an event to the record of `computer`.
    fn addLine(s: *Sim, computer: u64, kind: []const u8, rest: []const u8) !void {
        const seq = (if (s.records.get(computer)) |lines| lines.items.len else 0) + 1;
        const source = try std.fmt.allocPrint(s.arena(), "{{\"engine_event\":{d},\"history\":\"{x:0>32}\"}}", .{ seq, @as(u128, @backingInt(s.truth.history)) });
        return s.addLineFrom(computer, source, kind, try std.fmt.allocPrint(s.arena(), ",\"computer_id\":{d}{s}", .{ computer, rest }));
    }

    /// Adds a fact that `source` tells to the record of `computer`.
    fn addLineFrom(s: *Sim, computer: u64, source: []const u8, kind: []const u8, rest: []const u8) !void {
        const record = try s.records.getOrPut(s.arena(), computer);
        if (!record.found_existing) record.value_ptr.* = .empty;
        const seq = record.value_ptr.items.len + 1;
        const scope = if (computer == 0) "engine" else try std.fmt.allocPrint(s.arena(), "c{d}", .{computer});
        var time: [30]u8 = undefined;
        try record.value_ptr.append(s.arena(), try std.fmt.allocPrint(s.arena(), "{{\"v\":1,\"seq\":{d},\"prev\":\"{s}\",\"time\":\"{s}\",\"computer\":\"{s}\",\"source\":{s},\"is\":\"fact\",\"kind\":\"{s}\"{s}}}", .{
            seq, &@as([64]u8, @splat('0')), io.json.rfc3339(&time, @intCast(seq * second)), scope, source, kind, rest,
        }));
    }

    /// Adds a report that `source` inside the computer tells to the record of `computer`.
    fn addReportFrom(s: *Sim, computer: u64, source: []const u8, kind: []const u8, rest: []const u8) !void {
        const record = try s.records.getOrPut(s.arena(), computer);
        if (!record.found_existing) record.value_ptr.* = .empty;
        const seq = record.value_ptr.items.len + 1;
        const scope = if (computer == 0) "engine" else try std.fmt.allocPrint(s.arena(), "c{d}", .{computer});
        var time: [30]u8 = undefined;
        try record.value_ptr.append(s.arena(), try std.fmt.allocPrint(s.arena(), "{{\"v\":2,\"seq\":{d},\"prev\":\"{s}\",\"time\":\"{s}\",\"computer\":\"{s}\",\"source\":{s},\"is\":\"report\",\"kind\":\"{s}\"{s}}}", .{
            seq, &@as([64]u8, @splat('0')), io.json.rfc3339(&time, @intCast(seq * second)), scope, source, kind, rest,
        }));
    }

    fn setState(s: *Sim, id: u64, state: api.ComputerState) !void {
        s.mu.lock();
        defer s.mu.unlock();
        try s.emit(.{ .computer_state = .{ .computer = @fromBackingInt(id), .state = state } });
    }

    fn endOperation(s: *Sim, op: u64, outcome: api.OperationOutcome) !void {
        s.mu.lock();
        defer s.mu.unlock();
        const computer = for (s.truth.operations.constSlice()) |*row| {
            if (raw(row.id) == op) break row.computer;
        } else null;
        try s.emit(.{ .operation_finished = .{ .op = @fromBackingInt(op), .outcome = outcome, .computer = computer } });
    }

    /// The engine is built again from nothing, with a history of its own.
    fn rebuild(s: *Sim) void {
        s.mu.lock();
        defer s.mu.unlock();
        s.truth.history = @fromBackingInt(@backingInt(s.truth.history) + 1);
        s.truth.seq = @fromBackingInt(1);
        s.truth.computers.len = 0;
        s.truth.operations.len = 0;
        s.records.clearRetainingCapacity();
        s.events.clearRetainingCapacity();
        s.resyncs = true;
    }

    fn of(ctx: *anyopaque) *Sim {
        return @ptrCast(@alignCast(ctx));
    }

    fn connect(ctx: *anyopaque) presenter_engine.Error!void {
        const s = of(ctx);
        s.mu.lock();
        defer s.mu.unlock();
        if (!s.is_up or s.is_cancelled) return error.EngineUnreachable;
        s.connections += 1;
        s.note("connect", .{});
        s.is_connected = true;
        s.pinned = s.truth.history;
        s.view.copyFrom(s.truth);
        s.events.clearRetainingCapacity();
        s.resyncs = false;
    }

    fn disconnect(ctx: *anyopaque) void {
        const s = of(ctx);
        s.mu.lock();
        defer s.mu.unlock();
        s.is_connected = false;
    }

    fn cancel(ctx: *anyopaque) void {
        const s = of(ctx);
        s.mu.lock();
        defer s.mu.unlock();
        s.is_cancelled = true;
    }

    fn free(_: *anyopaque) void {}

    fn historyOf(ctx: *anyopaque) api.HistoryId {
        return of(ctx).pinned;
    }

    fn version(_: *anyopaque) u16 {
        return api.version;
    }

    fn viewOf(ctx: *anyopaque) *const Projection {
        return of(ctx).view;
    }

    fn poll(ctx: *anyopaque) presenter_engine.Error!presenter_engine.Update {
        const s = of(ctx);
        s.mu.lock();
        defer s.mu.unlock();
        if (!s.is_up) return error.EngineUnreachable;
        s.applied.clearRetainingCapacity();
        if (s.resyncs) {
            s.resyncs = false;
            s.events.clearRetainingCapacity();
            s.view.copyFrom(s.truth);
            return .resynced;
        }
        if (s.events.items.len == 0) return .none;
        for (s.events.items) |*record| s.view.apply(record) catch return error.ProtocolViolation;
        std.mem.swap(std.ArrayList(api.EventRecord), &s.applied, &s.events);
        return .events;
    }

    fn appliedOf(ctx: *anyopaque) []const api.EventRecord {
        return of(ctx).applied.items;
    }

    fn waitFd(_: *anyopaque) ?sys.Fd {
        return -1;
    }

    fn call(ctx: *anyopaque, c: *const api.MutationCall) presenter_engine.Error!presenter_engine.Called {
        const s = of(ctx);
        s.mu.lock();
        defer s.mu.unlock();
        if (s.pinned != s.truth.history) {
            s.note("not-carried-out", .{});
            return error.HistoryChanged;
        }
        s.note("call {t}", .{c.*});
        switch (api.tagOf(api.MutationCall, c)) {
            .secrets => {
                const SecretsCall = @FieldType(api.MutationCall, "secrets");
                const sec = api.constCaseOf(api.MutationCall, "secrets", c);
                switch (api.tagOf(SecretsCall, sec)) {
                    .add => {
                        const added = api.constCaseOf(SecretsCall, "add", sec);
                        s.secrets_seen.append(s.arena(), s.arena().dupe(u8, added.value.slice()) catch @panic("no memory")) catch @panic("no memory");
                    },
                    .attach, .detach, .delete => {},
                }
            },
            .computers, .network, .checkpoints, .links, .ports, .extensions => {},
        }
        const lost = s.call_errors.pop();
        if (s.drop_after_call) {
            s.drop_after_call = false;
            s.is_up = false;
        }
        if (lost != null and !s.carries_out_lost) return lost.?;
        if (s.refuses) |code| {
            s.refuses = null;
            return .{ .refused = code };
        }
        s.carryOut(c) catch @panic("no memory");
        return lost orelse .{ .accepted = &s.accepted };
    }

    fn carryOut(s: *Sim, c: *const api.MutationCall) !void {
        s.accepted = .unchanged;
        switch (c.*) {
            .network => |*n| switch (n.*) {
                .set_mode => |x| try s.emit(.{ .network_mode = x }),
                .allow_host => |x| try s.emit(.{ .host_allowed = x }),
                .read_host => |x| try s.emit(.{ .host_read = x }),
                else => {},
            },
            .secrets => |*x| switch (x.*) {
                .add => |*a| {
                    try s.emit(.{ .secret_added = .{ .secret = @fromBackingInt(7), .name = a.name } });
                    s.accepted = .{ .secret = .{ .secret = @fromBackingInt(7), .name = a.name, .allowed_hosts = a.allowed_hosts } };
                },
                .attach => |*a| {
                    try s.emit(.{ .secret_attached = a.* });
                    s.accepted = .{ .attachment = .{ .op = @fromBackingInt(s.next_op), .secret = a.secret, .computer = a.computer, .placeholder = api.placeholder(a.secret) } };
                    try s.operate(a.computer, .attach_secret, null);
                },
                else => {},
            },
            .computers => |*x| switch (x.*) {
                .start => |r| try s.operate(r.computer, .start, .running),
                .stop => |r| try s.operate(r.computer, .stop, .stopped),
                else => {},
            },
            else => {},
        }
    }

    fn operate(s: *Sim, computer: api.ComputerId, kind: api.OperationKind, state: ?api.ComputerState) !void {
        const op: api.OperationId = @fromBackingInt(s.next_op);
        s.next_op += 1;
        try s.emit(.{ .operation_started = .{ .op = op, .computer = computer, .kind = kind, .holds_computer = true } });
        switch (s.accepted) {
            .unchanged => s.accepted = .{ .op = op },
            .op, .computer, .attachment, .checkpoint, .link, .link_callback, .port, .secret, .link_denied, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => {},
        }
        if (!s.ends_at_once) return;
        if (state) |to| try s.emit(.{ .computer_state = .{ .computer = computer, .state = to } });
        try s.emit(.{ .operation_finished = .{ .op = op, .outcome = .done, .computer = computer } });
    }

    fn read(ctx: *anyopaque, c: *const api.ReadCall) presenter_engine.Error!presenter_engine.Answer {
        const s = of(ctx);
        s.mu.lock();
        defer s.mu.unlock();
        if (s.pinned != s.truth.history) return error.HistoryChanged;
        if (s.next_read_error) |err| {
            s.next_read_error = null;
            return err;
        }
        switch (c.*) {
            .engine => {
                if (s.fails_status) return error.EngineUnreachable;
                s.answer("engine_status", .{ .version = api.version, .history = s.truth.history, .event_seq = s.truth.seq, .recorder_acked_seq = s.truth.seq, .recorder_state = .running, .computers_count = 0 });
            },
            .record => |*r| switch (r.*) {
                .query => |*q| {
                    const id = if (q.computer) |x| raw(x) else 0;
                    s.note("record {d} after {d}", .{ id, q.after_seq orelse 0 });
                    s.reply.* = .{ .record_query = undefined };
                    const page = &s.reply.record_query;
                    if (s.empty_record_pages) {
                        page.lines.len = 0;
                        page.next_seq = (q.after_seq orelse 0) + 1;
                    } else {
                        const lines = if (s.records.get(id)) |of_it| of_it.items else &.{};
                        const from: usize = @intCast(@min(q.after_seq orelse 0, lines.len));
                        const to = @min(lines.len, from + @min(s.page_lines, q.limit.?));
                        page.next_seq = if (to < lines.len) to else null;
                        page.lines.len = 0;
                        for (lines[from..to]) |line| {
                            @memcpy(page.lines.bytes[page.lines.len..][0..line.len], line);
                            page.lines.bytes[page.lines.len + line.len] = '\n';
                            page.lines.len += @intCast(line.len + 1);
                        }
                    }
                },
                .verify => |q| {
                    const id = if (q.computer) |x| raw(x) else 0;
                    s.note("verify {d}", .{id});
                    if (s.verify_code) |code| {
                        s.verify_code = null;
                        s.answer("refused", code);
                        return .{ .reply = s.reply };
                    }
                    const is_bad = std.mem.indexOfScalar(u64, s.damaged.items, id) != null;
                    s.answer("record_verify", .{ .ok = !is_bad, .checked_lines = 9, .first_bad_seq = if (is_bad) 4 else null });
                },
                .opinions => |q| {
                    s.note("opinions {d}", .{raw(q.computer)});
                    s.answer("record_opinions", .{ .lines = .{}, .next_seq = null });
                },
                // No computer is numbered 0.
                .browse => |*q| if (q.computer != null and raw(q.computer.?) == 0) s.answer("refused", .unknown_computer) else s.browse(q),
                .head => {
                    s.note("read head", .{});
                    s.answer("record_head", .{ .seq = 1, .hash = @splat(0), .time_ns = 0 });
                },
            },
            .checkpoints => |*r| {
                const tag: ask.Ask.Tag = switch (r.*) {
                    .diff => .diff,
                    .list => .checkpoints,
                };
                for (s.read_errors.items) |x| if (x.tag == tag) {
                    s.answer("refused", x.code);
                    return .{ .reply = s.reply };
                };
                s.note("read {t}", .{tag});
                switch (r.*) {
                    .diff => s.answer("checkpoints_diff", .{ .rows = .{}, .next = null }),
                    .list => s.answer("checkpoints_list", .{ .rows = .{}, .next = null }),
                }
            },
            .network => {
                s.note("read hosts", .{});
                s.answer("network_list_hosts", .{ .allowed = .{}, .read = .{}, .seen = .{}, .denied = .{} });
            },
            .ports => {
                s.note("preview key", .{});
                try s.answerJob();
            },
            .receipts => |*r| switch (r.*) {
                .list => {
                    s.note("read receipts", .{});
                    s.answer("receipts_list", .{ .rows = .{}, .next = null });
                },
                .get => |of_it| {
                    switch (of_it) {
                        .by_id => |id| s.note("receipt by_id {d}", .{raw(id)}),
                        .between => |x| s.note("receipt between {d} {d}", .{ raw(x.from), raw(x.to) }),
                    }
                    s.answer("refused", .not_supported_in_mvp);
                },
                .@"export" => if (s.mislabels or s.job_code != null) try s.answerJob() else s.answer("refused", .not_supported_in_mvp),
            },
            else => s.answer("refused", .not_supported_in_mvp),
        }
        return .{ .reply = s.reply };
    }

    /// Replies a preview's key, or why there is none.
    fn answerJob(s: *Sim) error{OutOfMemory}!void {
        if (s.job_code) |code| {
            s.job_code = null;
            return s.answer("refused", code);
        }
        s.answer("ports_preview_key", .{ .key = api.PreviewKeyText.init("the-key") catch return error.OutOfMemory });
    }

    /// Replies the newest lines before the one asked before, five at most, that hold what is searched.
    fn browse(s: *Sim, q: *const api.RecordBrowse) void {
        const lines = if (s.records.get(if (q.computer) |id| raw(id) else 0)) |of_it| of_it.items else &.{};
        s.note("browse {d} before {d}", .{ q.limit.?, q.before_seq orelse 0 });
        s.reply.* = .{ .record_browse = undefined };
        const page = &s.reply.record_browse;
        page.lines.len = 0;
        page.total_lines = lines.len;
        page.report_count = 0;
        const before: usize = @intCast(@min(q.before_seq orelse lines.len + 1, lines.len + 1) - 1);
        const after: usize = @intCast(@min(q.after_seq orelse 0, before));
        const from = if (q.limit.? == 0) before else @max(before -| 5, after);
        page.next_before_seq = if (from > after and q.limit.? > 0) from + 1 else null;
        for (lines[from..before]) |line| {
            if (q.search) |*text| if (std.ascii.findIgnoreCase(line, text.slice()) == null and !io.json.holdsText(line, text.slice())) continue;
            @memcpy(page.lines.bytes[page.lines.len..][0..line.len], line);
            page.lines.bytes[page.lines.len + line.len] = '\n';
            page.lines.len += @intCast(line.len + 1);
        }
    }

    /// Replies `value`. In a frame of its own: a reply is most of a worker's stack.
    noinline fn answer(s: *Sim, comptime name: []const u8, value: @FieldType(api.ReadReply, name)) void {
        s.reply.* = @unionInit(api.ReadReply, name, undefined);
        @field(s.reply, name) = value;
    }

    fn stop(ctx: *anyopaque, _: bool, app_managed_only: bool) presenter_engine.Error!?api.ErrorCode {
        const s = of(ctx);
        s.mu.lock();
        defer s.mu.unlock();
        std.debug.assert(app_managed_only);
        for (s.truth.computers.constSlice()) |*c| switch (c.state) {
            .stopped => {},
            .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => return .computer_running,
        };
        s.is_stopped = true;
        s.note("stopped", .{});
        return null;
    }

    const vtable: presenter_engine.Engine.VTable = .{
        .connect = connect,
        .disconnect = disconnect,
        .cancel = cancel,
        .destroy = free,
        .history = historyOf,
        .version = version,
        .view = viewOf,
        .poll = poll,
        .applied = appliedOf,
        .waitFd = waitFd,
        .call = call,
        .read = read,
        .stop = stop,
    };

    fn make(ctx: ?*anyopaque, _: std.mem.Allocator, _: *const presenter_host.Config) error{OutOfMemory}!?presenter_engine.Engine {
        const s = of(ctx.?);
        if (s.watched) |p| {
            s.was_locked = !p.mu.tryLock();
            if (!s.was_locked) p.mu.unlock();
        }
        return .{ .ctx = ctx.?, .vtable = &vtable };
    }

    fn now(ctx: ?*anyopaque) error{ClockFailed}!presenter.Now {
        const s = of(ctx.?);
        return .{ .ms = s.ms, .ns = s.ms * std.time.ns_per_ms };
    }

    fn open(s: *Sim, allocator: std.mem.Allocator, has_workers: bool) !*Presenter {
        return s.openAt(allocator, "{\"hosts\":[{}]}", .{ .has_workers = has_workers, .clock = if (has_workers) .{} else .{ .ctx = s, .read = now } });
    }

    fn openAt(s: *Sim, allocator: std.mem.Allocator, config: []const u8, options: presenter.Options) !*Presenter {
        var with = options;
        with.connector = .{ .ctx = s, .make = make };
        return .open(allocator, config, with);
    }
};

/// A presenter of one simulated engine, whose steps the test takes.
const Bench = struct {
    s: *Sim,
    p: *Presenter,
    h: *presenter_host.Host,

    fn open() !Bench {
        return openAt("{\"hosts\":[{}]}");
    }

    fn openAt(config: []const u8) !Bench {
        const s: *Sim = try .create();
        errdefer s.destroy();
        const p = try s.openAt(gpa, config, .{ .has_workers = false, .clock = .{ .ctx = s, .read = Sim.now } });
        return .{ .s = s, .p = p, .h = p.hosts.items[0] };
    }

    fn close(b: *const Bench) void {
        _ = b.p.close(.detach, 0);
        b.s.destroy();
    }

    /// Takes steps until there is nothing to do.
    fn settle(b: *const Bench) !void {
        for (0..2_000) |_| if (b.h.step() > 0) return;
        return error.NeverSettles;
    }

    fn act(b: *const Bench, text: []const u8) struct { i32, u64 } {
        var id: u64 = 0;
        const code = b.p.act(text, &.{}, &id);
        return .{ code, id };
    }

    fn call(b: *const Bench, comptime of: []const u8) !u64 {
        const code, const id = b.act("{\"do\":{\"kind\":\"call\",\"data\":" ++ of ++ "}}");
        try testing.expectEqual(0, code);
        return id;
    }

    fn end(b: *const Bench, id: u64) ?std.meta.Tag(@TypeOf(b.h.actions.ended.items[0].end.?)) {
        for (b.h.actions.ended.items) |a| if (a.id == id) return a.end.?;
        return null;
    }

    /// Has the host do what a window that closes asks of it, a step at a time.
    fn quit(b: *const Bench, how: presenter.Quit) void {
        b.p.mu.lock();
        defer b.p.mu.unlock();
        b.h.quit = how;
        b.h.quit_from = b.p.last_id;
    }

    fn job(b: *const Bench, id: u64) *presenter.Job {
        for (b.p.jobs.items) |j| if (j.id == id) return j;
        unreachable;
    }

    /// As if the log of `computer` let the first `count` lines it holds go.
    fn letGo(b: *const Bench, computer: u64, count: usize) !void {
        const log = &b.h.records.get(computer).?.feed.log;
        const last = log.entries.list.items[count - 1].at.seq;
        for (log.entries.list.items[0..count]) |*e| {
            log.entries.bytes -= e.raw_len;
            if (e.line.?.row.tells != null) {
                try log.let_go.append(gpa, e.text);
                log.let_go_bytes += e.text.len;
            } else gpa.free(e.text);
        }
        log.entries.list.replaceRangeAssumeCapacity(0, count, &.{});
        log.facts_left_out = .{ .first = 1, .last = last, .from_ns = 0, .to_ns = @as(i64, @intCast(last)) * second };
    }

    fn show(b: *const Bench, text: []const u8) !void {
        try b.p.show(text);
        try b.settle();
    }

    /// The answer to `query`, in memory the test frees.
    fn read(b: *const Bench, query: []const u8) ![]u8 {
        var len: usize = 0;
        const code = b.p.read(query, &.{}, &len);
        switch (code) {
            @backingInt(Code.buffer_too_small) => {},
            else => return error.NotRead,
        }
        const out = try gpa.alloc(u8, len);
        errdefer gpa.free(out);
        try testing.expectEqual(0, b.p.read(query, out, &len));
        try testing.expectEqual(out.len, len);
        // It is JSON, whatever is in it.
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out, .{});
        parsed.deinit();
        return out;
    }

    fn expectRead(b: *const Bench, query: []const u8, holds: []const u8) !void {
        const out = try b.read(query);
        defer gpa.free(out);
        errdefer std.debug.print("{s}\nlacks {s}\n", .{ out, holds });
        try testing.expect(std.mem.indexOf(u8, out, holds) != null);
    }

    fn expectNotRead(b: *const Bench, query: []const u8, lacks: []const u8) !void {
        const out = try b.read(query);
        defer gpa.free(out);
        errdefer std.debug.print("{s}\nholds {s}\n", .{ out, lacks });
        try testing.expect(std.mem.indexOf(u8, out, lacks) == null);
    }

    /// Fails unless the lines `list` of the answer to `query` are those numbered `seqs`, each a row as
    /// `record_rows` writes one.
    fn expectLines(b: *const Bench, query: []const u8, list: []const u8, seqs: []const u64) !void {
        const out = try b.read(query);
        defer gpa.free(out);
        errdefer std.debug.print("{s}\n", .{out});
        const answer = try std.json.parseFromSlice(std.json.Value, gpa, out, .{});
        defer answer.deinit();
        const rows = answer.value.object.get(list).?.array.items;
        for (rows[0..@min(rows.len, seqs.len)], seqs[0..@min(rows.len, seqs.len)]) |*row, seq| {
            try testing.expectEqual(@as(i64, @intCast(seq)), row.object.get("seq").?.integer);
            for ([_][]const u8{ "sub", "row", "raw" }) |name| try testing.expect(row.object.contains(name));
        }
        try testing.expectEqual(seqs.len, rows.len);
    }
};

const set_open = "{\"kind\":\"network\",\"data\":{\"kind\":\"set_mode\",\"data\":{\"computer\":1,\"mode\":\"open\"}}}";
const set_closed = "{\"kind\":\"network\",\"data\":{\"kind\":\"set_mode\",\"data\":{\"computer\":1,\"mode\":\"closed\"}}}";
const start_one = "{\"kind\":\"computers\",\"data\":{\"kind\":\"start\",\"data\":{\"computer\":1}}}";

test "one call is under way on a key, and nothing is sent before a connection is live" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    const unreachable_code = @backingInt(api.ErrorCode.engine_unreachable);
    try testing.expectEqual(unreachable_code, b.act("{\"do\":{\"kind\":\"call\",\"data\":" ++ set_open ++ "}}")[0]);
    try b.settle();

    const first = try b.call(set_closed);
    // A second one on the same key says which is under way, and is not sent; one on another key is.
    const code, const id = b.act("{\"do\":{\"kind\":\"call\",\"data\":" ++ set_open ++ "}}");
    try testing.expectEqual(@backingInt(api.ErrorCode.operation_under_way), code);
    try testing.expectEqual(first, id);
    const other = try b.call(start_one);
    try testing.expectEqual(0, b.s.count("call"));
    try b.settle();
    try testing.expectEqual(2, b.s.count("call"));
    try testing.expectEqual(1, b.s.count("call network"));
    try testing.expectEqual(.done, b.end(first));
    try testing.expectEqual(.done, b.end(other));
    // Its key is free.
    _ = try b.call(set_open);

    // A call not sent when its connection went is never sent on another.
    b.s.is_up = false;
    _ = b.h.step();
    try testing.expectEqual(2, b.s.count("call"));
    try testing.expectEqual(0, b.h.actions.under_way.items.len);
    try testing.expectEqual(@backingInt(Code.handle_closed), b.h.actions.ended.items[2].end.?.refused);
    try testing.expectEqual(unreachable_code, b.act("{\"do\":{\"kind\":\"call\",\"data\":" ++ set_open ++ "}}")[0]);
    b.s.is_up = true;
    b.s.ms += 10_000;
    try b.settle();
    try testing.expectEqual(2, b.s.count("call"));
}

test "a call ends done only once the state shown holds what it did, and an end stays" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    // No operation: the engine took it, and the state shown is not there yet.
    const id = try b.call(set_closed);
    const before = raw(b.h.shown.?.seq);
    try testing.expectEqual(0, b.h.step());
    try testing.expectEqual(before, raw(b.h.shown.?.seq));
    try testing.expectEqual(null, b.end(id));
    try testing.expectEqual(.open, b.h.shown.?.computers.constSlice()[0].network_mode);
    _ = b.h.step();
    try testing.expectEqual(.done, b.end(id));
    try testing.expectEqual(.closed, b.h.shown.?.computers.constSlice()[0].network_mode);

    // One with an operation ends as the operation does.
    b.s.ends_at_once = false;
    const op = try b.call(start_one);
    try b.settle();
    try testing.expectEqual(null, b.end(op));
    try b.s.endOperation(100, .{ .failed = .driver_failed });
    try b.settle();
    try testing.expectEqual(.failed, b.end(op));
    try testing.expectEqual(1, b.h.failed.items.len);
    try testing.expect(b.h.failed.items[0].is_waited_for);
    try testing.expectEqual(.start, b.h.failed.items[0].kind);

    // One already so ends as soon as the state is.
    const same = try b.call(set_closed);
    try b.settle();
    try testing.expectEqual(.done, b.end(same));
    // A refusal changes nothing.
    b.s.refuses = .operation_under_way;
    const refused = try b.call(start_one);
    try b.settle();
    try testing.expectEqual(.refused, b.end(refused));

    // Nothing that comes after writes an end again: a new history neither.
    b.s.rebuild();
    try b.settle();
    try testing.expectEqual(.done, b.end(id));
    try testing.expectEqual(.failed, b.end(op));
    try testing.expectEqual(.refused, b.end(refused));
    for (b.h.actions.ended.items) |a| try testing.expect(a.is_past);
}

test "an outcome is unknown only when it is, and ends with a connection made after" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    for ([_]bool{ false, true }) |carried_out| {
        b.s.carries_out_lost = carried_out;
        try b.s.call_errors.append(b.s.arena(), error.OutcomeUnknown);
        const connections = b.s.connections;
        const id = try b.call(set_closed);
        try testing.expectEqual(0, b.h.step());
        // Not told yet: the connection it was lost on cannot say.
        try testing.expectEqual(null, b.end(id));
        try testing.expectEqual(.resyncing, b.h.phase);
        try testing.expectEqual(.outcome_unknown, b.h.reason);
        try b.settle();
        try testing.expectEqual(connections + 1, b.s.connections);
        try testing.expectEqual(.unknown, b.end(id));
        // What is shown is what happened.
        try testing.expectEqual(@as(api.NetworkMode, if (carried_out) .closed else .open), b.h.shown.?.computers.constSlice()[0].network_mode);
    }
    b.s.carries_out_lost = false;

    // The number of the engine's event could not be read: a later connection's state holds what the call did.
    b.s.fails_status = true;
    const accepted = try b.call(set_open);
    try testing.expectEqual(0, b.h.step());
    try testing.expectEqual(null, b.end(accepted));
    b.s.fails_status = false;
    try b.settle();
    try testing.expectEqual(.done, b.end(accepted));

    // An operation that began and ended in a state read whole ended, and how is not known. One that runs on
    // in it did not.
    b.s.ends_at_once = false;
    const running = try b.call(start_one);
    try testing.expectEqual(0, b.h.step());
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(null, b.end(running));
    try b.s.endOperation(100, .done);
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(.unknown, b.end(running));
}

test "a call is never carried out in another history than the one it was asked in" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    const first = "\"history\":\"00000000000000000000000000000001\"";
    // The engine was rebuilt, and the call goes before the presenter saw it.
    b.s.ends_at_once = false;
    const under_way = try b.call(start_one);
    try b.settle();
    const late = try b.call(set_closed);
    b.s.rebuild();
    b.s.resyncs = false;
    try testing.expectEqual(0, b.h.step());
    try testing.expectEqual(1, b.s.count("not-carried-out"));
    try testing.expectEqual(0, b.s.count("call network"));
    try testing.expectEqual(.refused, b.end(late));
    try b.settle();
    // What was under way in the old one can no longer be told.
    try testing.expectEqual(.unknown, b.end(under_way));
    try testing.expectEqual(2, @backingInt(b.h.shown.?.history));

    // Asked of what the person saw in the old one, a number is of another thing now; a name is not.
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    try testing.expectEqual(@backingInt(Code.history_changed), b.act("{" ++ first ++ ",\"do\":{\"kind\":\"call\",\"data\":" ++ start_one ++ "}}")[0]);
    try testing.expectEqual(0, b.act("{" ++ first ++ ",\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"computers\",\"data\":{\"kind\":\"setup\",\"data\":{\"name\":\"new\",\"network_mode\":\"open\"}}}}}")[0]);
    try b.settle();
    try testing.expectEqual(2, b.s.count("call computers"));
}

test "what is read is kept only in the history it was read in, and read again after" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.show("{\"computer\":1,\"lens\":\"network\"}");
    try b.expectRead("{\"kind\":\"network\",\"data\":{\"computer\":1}}", "\"value\":{\"v\":10,\"allowed\":[]");
    try testing.expectEqual(1, b.s.count("read hosts"));
    try testing.expect((try b.p.meta(0, 1)).lines == 1);

    // Rebuilt while a read is on its way, with another computer 1: its answer is of neither.
    b.s.rebuild();
    try b.s.addComputer(1, .stopped, null);
    // Whoever reads hears of it first.
    b.s.resyncs = false;
    b.s.events.clearRetainingCapacity();
    try b.p.show("{\"computer\":1,\"lens\":\"diff\",\"scope\":{\"from\":1,\"to\":2}}");
    try testing.expectEqual(0, b.h.step());
    try testing.expectEqual(.history_changed, b.h.reason);
    try testing.expectEqual(0, b.h.step());
    // The state of the new one is shown, and nothing read in the old one with it.
    try testing.expectEqual(2, @backingInt(b.h.shown.?.history));
    try testing.expectEqual(0, b.h.kept.items.len);
    try testing.expectEqual(0, (try b.p.meta(0, 1)).lines);
    try testing.expectEqual(0, b.h.history.rows.len);
    try b.settle();
    try b.s.addComputer(2, .stopped, null);
    try b.settle();
    try testing.expectEqual(1, (try b.p.meta(0, 1)).lines);
    try b.show("{\"computer\":1,\"lens\":\"network\"}");
    try testing.expectEqual(2, b.s.count("read hosts"));
    // An event that changes what a read answers has it read again, and one that does not leaves it.
    b.s.mu.lock();
    try b.s.emit(.{ .host_allowed = .{ .computer = @fromBackingInt(1), .host = try .init("a.dev") } });
    try b.s.emit(.{ .host_allowed = .{ .computer = @fromBackingInt(2), .host = try .init("a.dev") } });
    b.s.mu.unlock();
    try b.settle();
    try testing.expectEqual(3, b.s.count("read hosts"));
    // One no view shows is read again when one does.
    try b.show("{}");
    b.s.mu.lock();
    try b.s.emit(.{ .host_revoked = .{ .computer = @fromBackingInt(1), .host = try .init("a.dev") } });
    b.s.mu.unlock();
    try b.settle();
    try testing.expectEqual(3, b.s.count("read hosts"));
    try b.show("{\"computer\":1,\"lens\":\"network\"}");
    try testing.expectEqual(4, b.s.count("read hosts"));
}

test "what a view shows of a computer is read once there is one, and a receipt's lines once its record says them" {
    const b: Bench = try .open();
    defer b.close();
    try b.show("{\"computer\":1,\"lens\":\"network\",\"scope\":{\"to\":3}}");
    try testing.expectEqual(0, b.s.count("read hosts"));
    try b.s.addLine(1, "network_mode", ",\"mode\":\"open\"");
    try b.s.addComputer(1, .stopped, null);
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":3,\"parent\":null,\"taken\":true");
    try b.s.addLine(1, "network_mode", ",\"mode\":\"closed\"");
    try b.settle();
    try testing.expectEqual(1, b.s.count("read hosts"));
    const scope = b.h.records.get(1).?.feed.disk.scope.?;
    try testing.expectEqual(4, scope.before_seq);
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"to\":3,\"count\":9}}", "\"rows\":[{\"computer\":1,\"seq\":3,");
}

test "a call goes before the rest of a record that is being read" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    b.s.page_lines = 5;
    for (0..200) |_| try b.s.addLine(1, "computer_state", ",\"state\":\"running\"");
    try testing.expectEqual(0, b.h.step());
    while (b.s.count("record 1 after 5\n") == 0) try testing.expectEqual(0, b.h.step());
    const id = try b.call(set_closed);
    try testing.expectEqual(0, b.h.step());
    try testing.expectEqual(1, b.s.count("call network"));
    const read = b.s.count("record 1 after");
    try testing.expect(read < 10);
    _ = b.h.step();
    try testing.expectEqual(.done, b.end(id));
    // Nothing of a record is shown before it is read to its end.
    try testing.expectEqual(0, (try b.p.meta(0, 1)).lines);
    try b.settle();
    try testing.expectEqual(201, (try b.p.meta(0, 1)).lines);
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"first\":3,\"count\":2}}", "\"rows\":[{\"seq\":198,");
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"first\":199,\"count\":9}}", "\"seq\":1,");
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":9,\"filter\":{\"search\":\"COMPUTER_ADDED\"}}}", "\"rows\":[{\"seq\":1,");
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":9,\"filter\":{\"is\":\"report\"}}}", "\"rows\":[],\"has_more\":false");
    try b.expectRead("{\"kind\":\"record_inspector\",\"data\":{\"computer\":1,\"seq\":7}}", "\"seq\":7,\"sub\":0,\"row\":{");
}

test "a record is read on from its last line, and whole again when an engine that started again gave its lines others' numbers" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    for (0..9) |_| try b.s.addLine(1, "computer_state", ",\"state\":\"running\"");
    try b.settle();
    try b.s.addLine(1, "computer_state", ",\"state\":\"stopped\"");
    try b.s.setState(1, .stopped);
    try b.settle();
    try testing.expectEqual(1, b.s.count("record 1 after 10\n"));
    // Once the engine may have started again, the last line is looked at first.
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(1, b.s.count("record 1 after 0\n"));
    try testing.expectEqual(2, b.s.count("record 1 after 10\n"));
    try testing.expectEqual(11, (try b.p.meta(0, 1)).lines);
    const lines = b.s.records.getPtr(1).?;
    lines.items.len = 8;
    try b.s.addLine(1, "network_mode", ",\"mode\":\"closed\"");
    for (0..4) |_| try b.s.addLine(1, "computer_state", ",\"state\":\"paused\"");
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(2, b.s.count("record 1 after 0\n"));
    try testing.expectEqual(13, (try b.p.meta(0, 1)).lines);
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"first\":4,\"count\":1}}", "network_mode");
    try b.expectRead("{\"kind\":\"history_rows\",\"data\":{\"count\":50}}", "\"category\":\"boundary\"");

    // It started again while a record was being read: the pages read before are of another record too.
    b.s.page_lines = 5;
    try b.s.addComputer(2, .stopped, null);
    for (0..29) |_| try b.s.addLine(2, "computer_state", ",\"state\":\"running\"");
    while (b.s.count("record 2 after 5\n") == 0) try testing.expectEqual(0, b.h.step());
    b.s.records.getPtr(2).?.items.len = 7;
    for (0..23) |_| try b.s.addLine(2, "network_mode", ",\"mode\":\"closed\"");
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(30, (try b.p.meta(0, 2)).lines);
    try b.expectRead("{\"kind\":\"record_inspector\",\"data\":{\"computer\":2,\"seq\":8}}", "network_mode");
}

test "the lines a log let go of are read from the disk as far as the view asks" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    for (0..29) |i| try b.s.addLine(1, "computer_state", if (i == 3) ",\"state\":\"paused\"" else ",\"state\":\"running\"");
    try b.settle();
    try b.letGo(1, 20);
    try b.show("{\"computer\":1}");
    try testing.expectEqual(1, b.s.count("browse"));
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50}}", "\"total_lines\":30,");
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"first\":10,\"count\":50}}", "\"rows\":[],");
    _ = b.act("{\"do\":{\"kind\":\"read_older\",\"data\":{\"lines\":7}}}");
    try b.settle();
    try testing.expectEqual(1, b.s.count("browse 7 before 21\n"));
    try testing.expectEqual(1, b.s.count("browse 2 before 16\n"));
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"first\":10,\"count\":50}}", "\"rows\":[{\"seq\":20,");
    // A search looks through all of it.
    try b.show("{\"computer\":1,\"record\":{\"search\":\"paused\"}}");
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50,\"filter\":{\"search\":\"paused\"}}}", "\"rows\":[{\"seq\":5,");
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50,\"filter\":{\"search\":\"paused\"}}}", "\"searched_all\":true");
    // What it found says nothing of a list that is not of it: the lines between are not there.
    for ([_][]const u8{ "\"rows\":[],", "\"held\":10,", "\"searched_all\":false", "\"reached_start\":false" }) |holds| {
        try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"first\":10,\"count\":50}}", holds);
    }
    // A window that reads before the disk is looked at for what it shows is woken once it is.
    const facts = "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":1,\"filter\":{\"is\":\"fact\"}}}";
    try b.p.show("{\"computer\":1,\"record\":{\"is\":\"fact\"}}");
    const before = b.p.pollVersions().record;
    try b.expectRead(facts, "\"has_older\":false");
    try b.settle();
    try testing.expect(b.p.pollVersions().record > before);
    try b.expectRead(facts, "\"has_older\":true");
    // The same view asked again moves nothing on.
    const after = b.p.versions.record;
    b.h.view_seen = 0;
    try b.settle();
    try testing.expectEqual(after, b.p.versions.record);
}

test "a receipt lists the disk's lines that are of it, and none read for another" {
    const b: Bench = try .open();
    defer b.close();
    const disk = "{\"outside\":\"disk_tap\"}";
    try b.s.addComputer(1, .stopped, null);
    try b.s.addLineFrom(1, "{\"outside\":\"recorder\"}", "mark", ",\"mark\":\"count_open\",\"count\":{\"id\":7,\"source\":" ++ disk ++ "},\"process\":70,\"source_version\":2");
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true");
    // Both written between the two checkpoints, the first came before them.
    try b.s.addLineFrom(1, disk, "file_change", ",\"path\":\"/early\",\"count\":{\"id\":7,\"n\":1},\"since\":0");
    try b.s.addLineFrom(1, disk, "file_change", ",\"path\":\"/mine\",\"count\":{\"id\":7,\"n\":2},\"since\":1");
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":2,\"parent\":1,\"taken\":true");
    try b.s.addLine(1, "computer_state", ",\"state\":\"stopped\"");
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":3,\"parent\":2,\"taken\":true");
    try b.settle();
    try b.letGo(1, 5);
    try b.show("{\"computer\":1,\"scope\":{\"from\":1,\"to\":2}}");
    const shown = "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"from\":1,\"to\":2,\"count\":9}}";
    try b.expectRead(shown, "/mine");
    try b.expectRead(shown, "\"held\":5,");
    const rows = try b.read(shown);
    defer gpa.free(rows);
    try testing.expect(std.mem.indexOf(u8, rows, "/early") == null);
    for ([_][]const u8{
        "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"from\":2,\"to\":3,\"count\":9}}",
        "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"from\":1,\"to\":2,\"count\":9,\"filter\":{\"is\":\"fact\"}}}",
        "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":9}}",
    }) |other| try b.expectRead(other, "\"held\":3,");
    // A receipt that ends at no checkpoint is none.
    var len: usize = 0;
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_receipt), b.p.read("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"from\":1,\"count\":9}}", &.{}, &len));
}

test "a line that cannot be read is listed with why, and with its start as it can be shown" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.records.getPtr(1).?.append(b.s.arena(), "{\"v\":3,\"seq\":2,\"x\":\"\x1b\"}");
    try b.s.records.getPtr(1).?.append(b.s.arena(), "{\"v\":3,\"seq\":3}");
    try b.settle();
    const rows = "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":9}}";
    try b.expectRead(rows, "\"rows\":[{\"seq\":3,\"sub\":0,\"unreadable\":\"RecordLine: a version not read\",\"v\":3,\"text\":\"{\\\"v\\\":3,\\\"seq\\\":3}\",\"text_more\":0,\"spoken\":\"{\\\"v\\\":3,\\\"seq\\\":3}\",\"spoken_more\":0,\"raw\":");
    // It names no number, so it stands after the line before it.
    try b.expectRead(rows, "{\"seq\":1,\"sub\":1,\"unreadable\":\"RecordLine: invalid JSON\",\"text\":");
    try b.expectRead("{\"kind\":\"record_inspector\",\"data\":{\"computer\":1,\"seq\":1,\"sub\":1}}", "\"text\":\"{\\\"v\\\":3,\\\"seq\\\":2,\\\"x\\\":\\\"\\\\u{1b}\\\"}\"");
}

test "a receipt across forks reads the records of computers that are gone, one after the other" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true");
    try b.s.addLine(1, "network_mode", ",\"mode\":\"open\"");
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":11,\"parent\":1,\"taken\":true");
    try b.s.addComputer(2, .stopped, .{ 1, 11 });
    try b.s.addLine(2, "computer_checkpoint", ",\"checkpoint\":21,\"parent\":11,\"taken\":true");
    try b.s.addComputer(3, .stopped, .{ 2, 21 });
    try b.s.addLine(3, "computer_checkpoint", ",\"checkpoint\":31,\"parent\":21,\"taken\":true");
    // Gone before the presenter ever saw them.
    for ([_]u64{ 2, 1 }) |gone| try b.s.emit(.{ .computer_dropped = .{ .computer = @fromBackingInt(gone) } });
    try b.settle();
    try testing.expectEqual(0, b.s.count("record 1 ") + b.s.count("record 2 "));
    try b.show("{\"computer\":3,\"scope\":{\"from\":1,\"to\":31}}");
    const rows = "{\"kind\":\"record_rows\",\"data\":{\"computer\":3,\"from\":1,\"to\":31,\"count\":9}}";
    try b.expectRead(rows, "\"rows\":[{\"computer\":3,\"seq\":2,");
    for ([_][]const u8{ "{\"computer\":2,\"seq\":2,", "{\"computer\":1,\"seq\":3," }) |holds| try b.expectRead(rows, holds);
    var counts: stratum.Counts = undefined;
    var slots: [stratum.slots_max]stratum.Slot = undefined;
    _ = try b.p.receipt(0, 3, 1, 31, &counts, &slots);
    // Each is read once, and what no computer shown comes from is not.
    for ([_][]const u8{ "record 1 after 0\n", "record 2 after 0\n" }) |once| try testing.expectEqual(1, b.s.count(once));
}

test "a receipt from the checkpoint before is asked for by the one it ends at" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.show("{\"computer\":1,\"lens\":\"diff\",\"scope\":{\"to\":3}}");
    try testing.expectEqual(1, b.s.count("receipt by_id 3\n"));
    try testing.expectEqual(0, b.s.count("receipt between") + b.s.count("read diff"));
    try b.expectRead("{\"kind\":\"aux\",\"data\":{\"ask\":{\"kind\":\"receipt\",\"data\":{\"computer\":1,\"to\":3}}}}", "\"is_shown\":true");
    try b.show("{\"computer\":1,\"lens\":\"diff\",\"scope\":{\"from\":1,\"to\":3}}");
    try testing.expectEqual(1, b.s.count("receipt between 1 3\n"));
    try testing.expect(b.s.count("read diff") > 0);
}

test "a record whose last line is looked at again is read on, though a page holds that line alone" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    for (0..2) |_| try b.s.addLine(1, "computer_state", ",\"state\":\"stopped\"");
    b.s.page_lines = 1;
    try b.settle();
    try testing.expectEqual(3, (try b.p.meta(0, 1)).lines);
    try b.s.addLine(1, "network_mode", ",\"mode\":\"closed\"");
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(0, b.h.records.get(1).?.code);
    try testing.expectEqual(4, (try b.p.meta(0, 1)).lines);
    try testing.expectEqual(1, b.s.count("record 1 after 0\n"));
}

test "the engine's own record is browsed as no computer's, and has no opinions" {
    const b: Bench = try .open();
    defer b.close();
    for (0..3) |_| try b.s.addLine(0, "secret_deleted", ",\"secret\":7");
    try b.settle();
    try b.letGo(0, 2);
    try b.show("{\"computer\":0}");
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":0,\"count\":9}}", "\"total_lines\":3,");
    _ = b.act("{\"do\":{\"kind\":\"read_older\",\"data\":{\"lines\":7}}}");
    try b.settle();
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":0,\"count\":9}}", "\"held\":3,");
    try testing.expectEqual(0, b.s.count("opinions"));
}

test "a host waits, whatever is due that no view shows any more, and reads on what one shows again" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .running, null);
    try b.s.addComputer(2, .stopped, null);
    try b.s.addLineFrom(1, "{\"outside\":\"disk_tap\"}", "file_change", ",\"path\":\"/a\",\"count\":{\"id\":7,\"n\":1}");
    const looks_at_line = "{\"computer\":1,\"selected\":2,\"docks\":[{\"kind\":\"secrets\"}]}";
    for ([_][]const u8{
        "{\"computer\":2}",
        "{\"computer\":0}",
        "{\"poll_fleet\":true}",
        "{\"host\":1,\"computer\":1}",
        "{}",
    }) |elsewhere| {
        errdefer std.debug.print("shown: {s}\n", .{elsewhere});
        try b.show(looks_at_line);
        const held = b.h.records.get(1).?;
        // The matcher gave the line no opinion yet, and what a dock shows is to be read again too.
        try testing.expect(held.opinions_ms != null);
        for (b.h.kept.items) |kept| if (kept.ask == .secrets) {
            kept.again_ms = b.s.ms + 100;
        };
        b.s.ms += 600_000;
        try b.show(elsewhere);
        // It is due, and nothing reads it.
        try testing.expect(held.opinions_ms.? <= b.s.ms);
        const asked = b.s.log.items.len;
        for (0..5) |_| try testing.expect(b.h.step() > 0);
        try testing.expectEqual(asked, b.s.log.items.len);
    }
    // Once the line is looked at again its opinion is asked for at once, and again when that is due.
    for ([_]bool{ true, false }) |is_shown| {
        const before = b.s.count("opinions 1");
        if (is_shown) try b.show(looks_at_line) else {
            b.s.ms = b.h.records.get(1).?.opinions_ms.?;
            try b.settle();
        }
        try testing.expect(b.s.count("opinions 1") > before);
        try testing.expect(b.h.records.get(1).?.opinions_ms.? > b.s.ms);
    }
}

test "every line asked for is read, though more are asked for before the first are" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addComputer(2, .stopped, null);
    for ([_]u64{ 1, 2 }) |id| for (0..59) |_| try b.s.addLine(id, "computer_state", ",\"state\":\"running\"");
    try b.settle();
    for ([_]u64{ 1, 2 }) |id| try b.letGo(id, 50);
    try b.show("{\"computer\":1}");
    for (0..2) |_| try testing.expectEqual(0, b.act("{\"do\":{\"kind\":\"read_older\",\"data\":{\"lines\":3}}}")[0]);
    try b.settle();
    try testing.expectEqual(1, b.s.count("browse 6 before 51\n"));
    // One asked for while the disk is being read for another is read after it.
    _ = b.act("{\"do\":{\"kind\":\"read_older\",\"data\":{\"lines\":7}}}");
    while (b.s.count("browse 7 ") == 0) _ = b.h.step();
    _ = b.act("{\"do\":{\"kind\":\"read_older\",\"data\":{\"lines\":3}}}");
    try b.settle();
    try testing.expectEqual(1, b.s.count("browse 3 before 31\n"));
    // One asked for of a record shown no more is not of the next.
    _ = b.act("{\"do\":{\"kind\":\"read_older\",\"data\":{\"lines\":4}}}");
    try b.show("{\"computer\":2}");
    try testing.expectEqual(0, b.s.count("browse 4 "));
}

test "what is read of a computer's checkpoints and of its record's end is read again as they move on" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .running, null);
    try b.show("{\"docks\":[{\"kind\":\"receipts\",\"data\":{\"computer\":1}},{\"kind\":\"record_head\",\"data\":{\"computer\":1}}]}");
    // The record was read for the first time beside it.
    const heads = b.s.count("read head");
    try testing.expectEqual(1, b.s.count("read receipts"));
    b.s.mu.lock();
    try b.s.emit(.{ .computer_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(3), .parent = null, .taken = true, .label = null } });
    b.s.mu.unlock();
    try b.settle();
    try testing.expectEqual(2, b.s.count("read receipts"));
    try testing.expectEqual(heads, b.s.count("read head"));
    try b.s.addLine(1, "computer_state", ",\"state\":\"stopped\"");
    try b.s.setState(1, .stopped);
    try b.settle();
    try testing.expectEqual(heads + 1, b.s.count("read head"));
}

/// Two engines, that of this Mac and that of a server, followed by one presenter whose steps the test takes.
const Two = struct {
    sims: [2]*Sim,
    p: *Presenter,

    fn open() !Two {
        const mac: *Sim = try .create();
        errdefer mac.destroy();
        const server: *Sim = try .create();
        errdefer server.destroy();
        var sims = [_]*Sim{ mac, server };
        const config = "{\"hosts\":[{},{\"name\":\"devbox\",\"ssh\":{\"target\":\"devbox\"}}]}";
        return .{ .sims = sims, .p = try .open(gpa, config, .{ .has_workers = false, .clock = .{ .ctx = mac, .read = Sim.now }, .connector = .{ .ctx = &sims, .make = make } }) };
    }

    /// Only the presenter that opens makes one, while the two are where `open` holds them.
    fn make(ctx: ?*anyopaque, _: std.mem.Allocator, config: *const presenter_host.Config) error{OutOfMemory}!?presenter_engine.Engine {
        const sims: *[2]*Sim = @ptrCast(@alignCast(ctx.?));
        return .{ .ctx = sims[@intFromBool(config.ssh != null)], .vtable = &Sim.vtable };
    }

    fn close(two: *const Two) void {
        _ = two.p.close(.detach, 0);
        for (two.sims) |s| s.destroy();
    }

    fn settle(two: *const Two) !void {
        for (two.p.hosts.items) |h| for (0..2_000) |_| {
            if (h.step() > 0) break;
        } else return error.NeverSettles;
    }

    fn show(two: *const Two, text: []const u8) !void {
        try two.p.show(text);
        try two.settle();
    }

    /// Fails unless the checkpoints kept up to date of host `index` are those of `computers`, each read.
    fn expectWanted(two: *const Two, index: usize, computers: []const u64) !void {
        const h = two.p.hosts.items[index];
        errdefer for (h.kept.items) |kept| std.debug.print("host {d}: {t} of {?d}, is_wanted {}\n", .{ index, kept.ask, kept.ask.computer(), kept.is_wanted });
        var count: usize = 0;
        for (h.kept.items) |kept| {
            const is_cp = switch (kept.ask) {
                .checkpoints => true,
                .hosts, .ssh_info, .record_head, .receipts, .receipt, .diff, .secrets, .extensions, .extension, .panels, .panel => false,
            };
            count += @intFromBool(kept.is_wanted and is_cp);
        }
        try testing.expectEqual(computers.len, count);
        for (computers) |computer| {
            for (h.kept.items) |kept| {
                const is_cp = switch (kept.ask) {
                    .checkpoints => true,
                    .hosts, .ssh_info, .record_head, .receipts, .receipt, .diff, .secrets, .extensions, .extension, .panels, .panel => false,
                };
                if (kept.is_wanted and is_cp and kept.ask.computer() == computer) {
                    try testing.expectEqualStrings("{\"v\":10,\"rows\":[]}", kept.value);
                    break;
                }
            } else return error.NotWanted;
        }
    }
};

test "a window of every host has the checkpoints of every computer, of a server too, while it shows them" {
    const two: Two = try .open();
    defer two.close();
    const mac, const server = two.sims;
    try mac.addComputer(1, .stopped, null);
    try server.addComputer(1, .running, null);
    try server.addComputer(4, .stopped, null);
    try two.settle();
    for (two.sims) |s| try testing.expectEqual(0, s.count("read checkpoints"));

    // What a dock asks is asked of the host shown alone.
    const overview = "{\"poll_fleet\":true,\"docks\":[{\"kind\":\"receipts\",\"data\":{\"computer\":1}}]}";
    try two.show(overview);
    try two.expectWanted(1, &.{ 1, 4 });
    try two.expectWanted(0, &.{1});
    try testing.expectEqual(1, mac.count("read checkpoints"));
    try testing.expectEqual(2, server.count("read checkpoints"));
    try testing.expectEqual(1, mac.count("read receipts"));
    try testing.expectEqual(0, server.count("read receipts"));

    // A checkpoint taken there is read, and so are those of a computer that comes; one that goes leaves nothing.
    server.mu.lock();
    try server.emit(.{ .computer_checkpoint = .{ .computer = @fromBackingInt(4), .checkpoint = @fromBackingInt(3), .parent = null, .taken = true, .label = null } });
    server.mu.unlock();
    try two.settle();
    try testing.expectEqual(3, server.count("read checkpoints"));
    try server.addComputer(5, .stopped, null);
    try two.settle();
    try two.expectWanted(1, &.{ 1, 4, 5 });
    server.mu.lock();
    try server.emit(.{ .computer_dropped = .{ .computer = @fromBackingInt(4) } });
    server.mu.unlock();
    try two.settle();
    try two.expectWanted(1, &.{ 1, 5 });
    try testing.expectEqual(2, two.p.hosts.items[1].kept.items.len);

    // Shown twice, it is kept once; shown no more, it is read no more.
    try two.show("{\"poll_fleet\":true,\"computer\":1,\"docks\":[{\"kind\":\"checkpoints\",\"data\":{\"computer\":1}}]}");
    try two.expectWanted(0, &.{1});
    try two.show("{\"computer\":1}");
    try two.expectWanted(0, &.{1});
    try two.expectWanted(1, &.{});
    const asked = server.count("read checkpoints");
    server.mu.lock();
    try server.emit(.{ .computer_checkpoint = .{ .computer = @fromBackingInt(5), .checkpoint = @fromBackingInt(6), .parent = null, .taken = true, .label = null } });
    server.mu.unlock();
    try two.settle();
    try testing.expectEqual(asked, server.count("read checkpoints"));
    // What came meanwhile is read once it is shown again.
    try two.show(overview);
    try two.expectWanted(1, &.{ 1, 5 });
    try testing.expectEqual(asked + 1, server.count("read checkpoints"));
}

test "an operation that began and ended in one go is told whole, and so is each import" {
    var dir = try io.testdir.make();
    defer dir.remove();
    var buf: [256]u8 = undefined;
    const b: Bench = try .openAt(try std.fmt.bufPrint(&buf, "{{\"hosts\":[{{\"data_dir\":\"{s}\"}}]}}", .{dir.path()}));
    defer b.close();
    for ([_]u64{ 1, 2 }) |id| {
        try b.s.addComputer(id, .stopped, null);
        try noteOf(dir.path(), id, 100 + id, "why");
    }
    try b.settle();
    b.s.mu.lock();
    try b.s.emit(.{ .operation_started = .{ .op = @fromBackingInt(9), .computer = @fromBackingInt(1), .kind = .start, .holds_computer = true } });
    try b.s.emit(.{ .operation_finished = .{ .op = @fromBackingInt(9), .outcome = .{ .failed = .driver_failed }, .computer = @fromBackingInt(1) } });
    for ([_]u64{ 1, 2 }) |id| try b.s.emit(.{ .files_imported = try imported(id, 100 + id) });
    b.s.mu.unlock();
    try b.settle();
    try testing.expectEqual(.start, b.h.failed.items[0].kind);
    try testing.expectEqual(2, b.h.imports.items.len);
    for (b.h.imports.items) |*i| try testing.expectEqualStrings("why", i.notes.words);
}

/// The event of the import `op` into computer `id`, which ended.
fn imported(id: u64, op: u64) !api.FilesImported {
    const spec: api.ImportSpec = .{ .source = try .init("/from"), .dest = try .init("to"), .include_ignored = false, .include_env = false, .https_remotes = false };
    return .{ .computer = @fromBackingInt(id), .op = @fromBackingInt(op), .spec = spec, .outcome = .done, .summary = null };
}

/// Leaves `words` of the import `op` into computer `id` in the data directory `data`, as the engine does.
fn noteOf(data: []const u8, id: u64, op: u64, words: []const u8) !void {
    var buf: sys.PathBuf = undefined;
    const all = try sys.pathZ(&buf, "{s}/computers", .{data});
    if (sys.stat(all)) |_| {} else |_| try sys.mkdirPrivate(all);
    try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/computers/c-{x:0>16}", .{ data, id }));
    try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/computers/c-{x:0>16}/imports", .{ data, id }));
    var name: [96]u8 = undefined;
    try io.testdir.writeFile(data, try std.fmt.bufPrint(&name, "computers/c-{x:0>16}/imports/{x:0>16}.why", .{ id, op }), words);
}

test "damage met by a read is looked for up the forks, computers that are gone among them, and once each" {
    const b: Bench = try .open();
    defer b.close();
    // 3 was forked from 2, which is gone, which was forked from 1.
    try b.s.addComputer(1, .stopped, null);
    try b.s.addComputer(2, .stopped, .{ 1, 11 });
    try b.s.addComputer(3, .stopped, .{ 2, 21 });
    try b.settle();
    b.s.mu.lock();
    try b.s.emit(.{ .computer_dropped = .{ .computer = @fromBackingInt(2) } });
    b.s.mu.unlock();
    try b.s.addComputer(4, .stopped, null);
    try b.settle();
    try testing.expectEqual(0, b.s.count("verify"));

    // What reads across the forks cannot say which of them is damaged.
    try b.s.read_errors.append(b.s.arena(), .{ .tag = .diff, .code = .log_damaged });
    try b.s.damaged.append(b.s.arena(), 1);
    const diff = "{\"computer\":3,\"lens\":\"diff\",\"scope\":{\"from\":1,\"to\":31}}";
    try b.show(diff);
    for ([_][]const u8{ "verify 3\n", "verify 2\n", "verify 1\n" }) |once| try testing.expectEqual(1, b.s.count(once));
    try testing.expectEqual(0, b.s.count("verify 4\n") + b.s.count("verify 0\n"));
    try testing.expect((try b.p.meta(0, 1)).is_bad);
    try testing.expectEqual(4, (try b.p.meta(0, 1)).bad_seq);
    try testing.expect(!(try b.p.meta(0, 3)).is_bad);
    try b.expectRead("{\"kind\":\"fleet\"}", "\"damaged_above\":1");
    // Met again, it is not looked for again.
    _ = b.act("{\"do\":{\"kind\":\"read_again\"}}");
    try b.settle();
    try testing.expectEqual(3, b.s.count("verify"));

    // Mended, and on another connection: only what was found damaged is checked, and found whole.
    b.s.damaged.clearRetainingCapacity();
    b.s.read_errors.clearRetainingCapacity();
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(4, b.s.count("verify"));
    try testing.expect(!(try b.p.meta(0, 1)).is_bad);

    // A read that does not cross looks at its own computer alone.
    try b.s.read_errors.append(b.s.arena(), .{ .tag = .checkpoints, .code = .log_damaged });
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(2, b.s.count("verify 3\n"));
    try testing.expectEqual(1, b.s.count("verify 2\n"));
}

fn asksToVerify(comptime computer: []const u8) []const u8 {
    return "{\"do\":{\"kind\":\"verify_record\",\"data\":{\"computer\":" ++ computer ++ "}}}";
}

test "a record a window asks to have checked is checked once for it, and what comes of it is told" {
    const b: Bench = try .open();
    defer b.close();
    const unreachable_code = @backingInt(api.ErrorCode.engine_unreachable);
    // There is no connection yet, nor a record to check.
    try testing.expectEqual(unreachable_code, b.act(asksToVerify("0"))[0]);
    // 3 was forked from 2, which went before it was seen.
    try b.s.addComputer(1, .stopped, null);
    try b.s.addComputer(2, .stopped, null);
    try b.s.addComputer(3, .stopped, .{ 2, 21 });
    try b.s.emit(.{ .computer_dropped = .{ .computer = @fromBackingInt(2) } });
    try b.settle();
    try testing.expectEqual(0, b.s.count("verify"));
    for ([_][]const u8{ asksToVerify("0"), asksToVerify("1"), asksToVerify("2"), asksToVerify("1") }) |text| {
        const code, const id = b.act(text);
        try testing.expectEqual(0, code);
        try testing.expectEqual(0, id);
    }
    try b.settle();
    for ([_][]const u8{ "verify 0\n", "verify 1\n", "verify 2\n" }) |once| try testing.expectEqual(1, b.s.count(once));
    try testing.expectEqual(3, b.s.count("verify"));
    try b.expectNotRead("{\"kind\":\"fleet\"}", "\"check\"");

    // Asked again, it is checked again, and a check that could not run is told of too.
    b.s.verify_code = .write_failed;
    try testing.expectEqual(0, b.act(asksToVerify("1"))[0]);
    try b.settle();
    try testing.expectEqual(2, b.s.count("verify 1\n"));
    try testing.expect((try b.p.meta(0, 1)).is_unchecked);
    try b.s.damaged.append(b.s.arena(), 1);
    try testing.expectEqual(0, b.act(asksToVerify("1"))[0]);
    try b.settle();
    try testing.expectEqual(4, (try b.p.meta(0, 1)).bad_seq);
    try b.expectRead("{\"kind\":\"fleet\"}", "\"check\":{\"is_unchecked\":false,\"bad_seq\":4,\"checked_lines\":9");

    // No record of this engine's, and one of the history seen that is no more.
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_computer), b.act(asksToVerify("9"))[0]);
    try testing.expectEqual(@backingInt(Code.history_changed), b.act("{\"history\":\"00000000000000000000000000000002\"," ++ comptime asksToVerify("1")[1..])[0]);
    try testing.expectEqual(@backingInt(Code.invalid_argument), b.act("{\"do\":{\"kind\":\"verify_record\"}}")[0]);
    try b.settle();
    try testing.expectEqual(5, b.s.count("verify"));
}

test "a check a window asked for is made on the connection that comes next, and in no other history" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    // The connection goes with the check under way.
    try testing.expectEqual(0, b.act(asksToVerify("1"))[0]);
    b.s.next_read_error = error.EngineUnreachable;
    try b.settle();
    try testing.expectEqual(2, b.s.connections);
    try testing.expectEqual(1, b.s.count("verify 1\n"));
    // The state is read whole on the same one.
    try testing.expectEqual(0, b.act(asksToVerify("1"))[0]);
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(2, b.s.count("verify 1\n"));
    b.s.resyncs = true;
    try b.settle();
    try testing.expectEqual(2, b.s.count("verify 1\n"));

    try testing.expectEqual(0, b.act(asksToVerify("1"))[0]);
    b.s.rebuild();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    try testing.expectEqual(2, b.s.count("verify 1\n"));
}

const every_entry = "{\"kind\":\"history_rows\",\"data\":{\"count\":50}}";

test "an entry of History says which line it is of, and computers that are gone keep their names" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addLine(1, "network_mode", ",\"mode\":\"open\"");
    // Gone before anything followed them: the engine's own record tells of 5, and of 7 in an earlier history.
    const added = "\"state\":\"stopped\",\"network_mode\":\"open\",\"parent_computer\":null,\"parent_checkpoint\":null";
    try b.s.addLineFrom(0, "{\"engine_event\":40,\"history\":\"00000000000000000000000000000001\"}", "computer_added", ",\"computer_id\":5,\"name\":\"gone\"," ++ added);
    try b.s.addLineFrom(0, "{\"engine_event\":41,\"history\":\"00000000000000000000000000000001\"}", "computer_dropped", ",\"computer_id\":5");
    try b.s.addLineFrom(0, "{\"engine_event\":2,\"history\":\"000000000000000000000000000000ff\"}", "computer_added", ",\"computer_id\":7,\"name\":\"other\"," ++ added);
    try b.settle();
    b.s.mu.lock();
    try b.s.emit(.{ .network_mode = .{ .computer = @fromBackingInt(1), .mode = .closed } });
    b.s.mu.unlock();
    try b.settle();
    // A line is of the engine's own record, or of a computer's.
    try b.expectRead(every_entry, "\"time_ns\":1000000000,\"line_seq\":1,\"record_of\":null,\"computer\":5,");
    try b.expectRead(every_entry, "\"time_ns\":2000000000,\"line_seq\":2,\"record_of\":1,\"computer\":1,");
    // An event no line read yet holds is of none.
    try b.expectRead(every_entry, "\"history\":\"00000000000000000000000000000001\",\"computer\":1,\"category\":\"boundary\",\"title\":\"Set the network of c1 to closed\"");
    // The numbers are those of the history shown: 7 is another computer's there, or none's.
    try b.expectRead(every_entry, "\"title\":\"Set up other\"");
    try b.expectRead(every_entry, "\"computer_names\":{\"1\":\"c1\",\"5\":\"gone\"}");
    // They are all there, whatever is listed.
    try b.expectRead("{\"kind\":\"history_rows\",\"data\":{\"count\":0}}", "\"computer_names\":{\"1\":\"c1\",\"5\":\"gone\"}");
    b.s.rebuild();
    try b.settle();
    try b.expectRead(every_entry, "\"computer_names\":{}");
}

test "History keeps a computer's record_of and line_seq when the engine's own record holds the same event" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    // Computer 1's own record has network_mode at line_seq 2 (engine_event 2).
    try b.s.addLine(1, "network_mode", ",\"mode\":\"open\"");
    // The engine's own record (0) holds the same events at different line numbers, plus an engine-only event.
    const added = "\"state\":\"stopped\",\"network_mode\":\"open\",\"parent_computer\":null,\"parent_checkpoint\":null";
    try b.s.addLineFrom(0, "{\"engine_event\":1,\"history\":\"00000000000000000000000000000001\"}", "computer_added", ",\"computer_id\":1,\"name\":\"c1\"," ++ added);
    try b.s.addLineFrom(0, "{\"engine_event\":10,\"history\":\"00000000000000000000000000000001\"}", "secret_added", ",\"secret\":7,\"name\":\"KEY\"");
    try b.s.addLineFrom(0, "{\"engine_event\":2,\"history\":\"00000000000000000000000000000001\"}", "network_mode", ",\"computer_id\":1,\"mode\":\"open\"");
    try b.settle();
    // Computer 1's record wins over record 0: record_of is 1 with computer 1's line_seq (2), not null / 3.
    try b.expectRead(every_entry, "\"seq\":2,\"history\":\"00000000000000000000000000000001\",\"time_ns\":2000000000,\"line_seq\":2,\"record_of\":1,\"computer\":1,");
    // Engine-only events still come from record 0 with record_of: null.
    try b.expectRead(every_entry, "\"seq\":10,\"history\":\"00000000000000000000000000000001\",\"time_ns\":2000000000,\"line_seq\":2,\"record_of\":null,\"computer\":null,");
}

const since_one = "{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":1}}";
const by_disk = "{\"outside\":\"disk_tap\"}";
const by_recorder = "{\"outside\":\"recorder\"}";

test "the files since the last checkpoint are those no receipt holds, and a gap counts where it may hide one" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    for ([_][]const u8{ "{\"id\":7,\"source\":" ++ by_disk ++ "}", "{\"id\":8,\"source\":{\"outside\":\"boundary\"}}" }) |opened| {
        const mark = try std.fmt.allocPrint(b.s.arena(), ",\"mark\":\"count_open\",\"count\":{s},\"process\":70,\"source_version\":2", .{opened});
        try b.s.addLineFrom(1, by_recorder, "mark", mark);
    }
    try b.s.addLineFrom(1, by_disk, "control", ",\"control\":\"checkpoint_moment\",\"since\":0,\"count\":{\"id\":7,\"n\":1}");
    try b.s.addLineFrom(1, by_disk, "file_change", ",\"path\":\"/a\",\"count\":{\"id\":7,\"n\":2},\"since\":0");
    try b.settle();
    // It never was at a checkpoint, so nothing is since one.
    try b.expectRead(since_one, "{\"v\":10,\"checkpoint\":null,\"file_changes\":[],\"file_gaps\":[],\"file_gap_count\":0,\"unreadable_count\":0,\"is_cut\":false,\"other_counts\":[8]}");

    // 6: taken. 7 came after it, of before it. The gap 8 is of before it too: it stands before the mark 9.
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true");
    try b.s.addLineFrom(1, by_disk, "file_change", ",\"path\":\"/late\",\"count\":{\"id\":7,\"n\":3},\"since\":0");
    try b.s.addLineFrom(1, by_recorder, "gap", ",\"count\":{\"id\":7},\"first\":4,\"missing\":1");
    try b.s.addLineFrom(1, by_disk, "control", ",\"control\":\"checkpoint_moment\",\"since\":1,\"count\":{\"id\":7,\"n\":5}");
    try b.s.addLineFrom(1, by_disk, "file_change", ",\"path\":\"/b\",\"count\":{\"id\":7,\"n\":6},\"since\":1");
    try b.s.addLineFrom(1, by_disk, "file_change", ",\"path\":\"/c\",\"count\":{\"id\":7,\"n\":7},\"since\":1");
    // What is missing of the network hides no file.
    try b.s.addLineFrom(1, by_recorder, "gap", ",\"count\":{\"id\":8},\"first\":1,\"missing\":2");
    b.s.resyncs = true;
    try b.settle();
    try b.expectLines(since_one, "file_changes", &.{ 10, 11 });
    try b.expectLines(since_one, "file_gaps", &.{8});
    try b.expectRead(since_one, "{\"v\":10,\"checkpoint\":1,\"file_changes\":[{\"seq\":10,\"sub\":0,\"row\":{\"seq\":10,");
    try b.expectRead(since_one, "\"file_gap_count\":0,\"unreadable_count\":0,\"is_cut\":false,\"other_counts\":[8]}");

    // 13: the disk says that it lost some; 14 names no number, and 15 no version read.
    try b.s.addLineFrom(1, by_disk, "disk_gap", ",\"since\":1,\"count\":{\"id\":7,\"n\":8}");
    const lines = b.s.records.getPtr(1).?;
    try lines.append(b.s.arena(), "{\"v\":3,\"seq\":14,\"seq\":14}");
    try lines.append(b.s.arena(), "{\"v\":3,\"seq\":15}");
    b.s.resyncs = true;
    try b.settle();
    try b.expectLines(since_one, "file_gaps", &.{ 8, 13 });
    try b.expectRead(since_one, "\"file_gap_count\":1,\"unreadable_count\":2,\"is_cut\":false,\"other_counts\":[8]}");

    // Lines let go of before the checkpoint take nothing from what is since it, and later ones may.
    try b.letGo(1, 5);
    try b.expectLines(since_one, "file_changes", &.{ 10, 11 });
    try b.expectRead(since_one, "\"is_cut\":false,\"other_counts\":[8]}");
    try b.letGo(1, 5);
    try b.expectRead(since_one, "{\"v\":10,\"checkpoint\":1,\"file_changes\":[{\"seq\":11,");
    try b.expectRead(since_one, "\"is_cut\":true,\"other_counts\":[8]}");
    var len: usize = 0;
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_computer), b.p.read("{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":4}}", &.{}, &len));
}

test "a fork's files are since the checkpoint it was forked at until it is at one of its own" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addComputer(2, .stopped, .{ 1, 11 });
    try b.s.addLineFrom(2, by_disk, "file_change", ",\"path\":\"/a\"");
    try b.settle();
    const since = "{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":2}}";
    try b.expectRead(since, "\"checkpoint\":11,");
    try b.expectLines(since, "file_changes", &.{2});
    try b.s.addLine(2, "computer_checkpoint", ",\"checkpoint\":21,\"parent\":11,\"taken\":true");
    try b.s.addLine(2, "computer_checkpoint", ",\"checkpoint\":11,\"parent\":21,\"taken\":false");
    try b.s.addLineFrom(2, by_disk, "file_change", ",\"path\":\"/b\"");
    b.s.resyncs = true;
    try b.settle();
    // It went back to that one.
    try b.expectRead(since, "\"checkpoint\":11,");
    try b.expectLines(since, "file_changes", &.{5});
}

test "since_checkpoint reports non-disk other_counts with and without a checkpoint and after eviction" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    for ([_][]const u8{
        "{\"id\":7,\"source\":" ++ by_disk ++ "}",
        "{\"id\":8,\"source\":{\"outside\":\"boundary\"}}",
        "{\"id\":9,\"source\":{\"inside\":\"kernel_ring\"}}",
    }) |opened| {
        const mark = try std.fmt.allocPrint(b.s.arena(), ",\"mark\":\"count_open\",\"count\":{s},\"process\":70,\"source_version\":2", .{opened});
        try b.s.addLineFrom(1, by_recorder, "mark", mark);
    }
    try b.settle();
    // Before any checkpoint, non-disk counts (8 and 9) are reported, excluding disk_tap (7).
    try b.expectRead(since_one, "\"checkpoint\":null,");
    try b.expectRead(since_one, "\"other_counts\":[8,9]");

    // Evicting count_open lines into let_go before any checkpoint still preserves other_counts.
    try b.letGo(1, 3);
    try b.expectRead(since_one, "\"checkpoint\":null,");
    try b.expectRead(since_one, "\"other_counts\":[8,9]");

    // After a checkpoint is taken and the remaining count_open is evicted, other_counts is still reported.
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true");
    b.s.resyncs = true;
    try b.settle();
    try b.expectRead(since_one, "\"checkpoint\":1,");
    try b.expectRead(since_one, "\"other_counts\":[8,9]");
    try b.letGo(1, 1);
    try b.expectRead(since_one, "\"checkpoint\":1,");
    try b.expectRead(since_one, "\"other_counts\":[8,9]");
}

test "since_checkpoint rejects computer 0 even when the engine record holds checkpoints" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addLineFrom(0, "{\"engine_event\":3,\"history\":\"00000000000000000000000000000001\"}", "computer_checkpoint", ",\"computer_id\":1,\"checkpoint\":1,\"parent\":null,\"taken\":true");
    try b.settle();
    var out: [4096]u8 = undefined;
    var len: usize = 0;
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_computer), b.p.read("{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":0}}", &out, &len));
    try testing.expectEqual(@backingInt(Code.invalid_argument), b.p.read("{\"kind\":\"since_checkpoint\",\"data\":{\"host\":1,\"computer\":0}}", &out, &len));
}

test "the times of a record's gaps are read whole" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    const gaps = "{\"kind\":\"grain_gaps\",\"data\":{\"computer\":1}}";
    try b.expectRead(gaps, "{\"v\":10,\"gap_times\":[]}");
    for (0..2) |_| try b.s.addLineFrom(1, by_recorder, "gap", ",\"first\":3,\"missing\":2");
    try b.s.addLine(1, "network_mode", ",\"mode\":\"open\"");
    try b.s.addLineFrom(1, by_disk, "disk_gap", "");
    b.s.resyncs = true;
    try b.settle();
    try b.expectRead(gaps, "{\"v\":10,\"gap_times\":[2000000000,3000000000,5000000000]}");
    // Those of lines let go of too.
    try b.letGo(1, 3);
    try b.expectRead(gaps, "[2000000000,3000000000,5000000000]");
    var len: usize = 0;
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_computer), b.p.read("{\"kind\":\"grain_gaps\",\"data\":{\"computer\":4}}", &.{}, &len));
    try testing.expectEqual(@backingInt(Code.invalid_argument), b.p.read("{\"kind\":\"grain_gaps\",\"data\":{\"host\":1,\"computer\":1}}", &.{}, &len));
}

fn receiptRows(comptime computer: []const u8, comptime from: []const u8, comptime to: []const u8) []const u8 {
    return "{\"kind\":\"record_rows\",\"data\":{\"computer\":" ++ computer ++ ",\"from\":" ++ from ++ ",\"to\":" ++ to ++ ",\"count\":9}}";
}

test "a receipt's rows say how it is cut, or why it is not" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true");
    try b.s.addLine(1, "network_mode", ",\"mode\":\"open\"");
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":11,\"parent\":1,\"taken\":true");
    try b.s.addLine(1, "computer_checkpoint", ",\"checkpoint\":12,\"parent\":11,\"taken\":true");
    // 2 went before it was seen: its own record names it.
    const named = ",\"computer_id\":2,\"name\":\"above\",\"state\":\"stopped\",\"network_mode\":\"open\",\"parent_computer\":1,\"parent_checkpoint\":11";
    try b.s.addLineFrom(2, "{\"engine_event\":9,\"history\":\"00000000000000000000000000000001\"}", "computer_added", named);
    try b.s.addLine(2, "computer_checkpoint", ",\"checkpoint\":21,\"parent\":11,\"taken\":true");
    try b.s.addComputer(3, .stopped, .{ 2, 21 });
    try b.s.addLine(3, "computer_checkpoint", ",\"checkpoint\":31,\"parent\":21,\"taken\":true");
    try b.settle();

    const across = receiptRows("3", "1", "31");
    try b.expectRead(across, "{\"v\":10,\"rows\":[],\"has_more\":false,");
    try b.expectRead(across, "\"receipt_status\":\"needs_record\",\"needs_computer\":2,\"segments\":[]}");
    try b.show("{\"computer\":3,\"scope\":{\"from\":1,\"to\":31}}");
    const last = "{\"computer\":3,\"name\":\"c3\",\"after\":0,\"through\":2,\"is_cut\":false,\"forked_at\":21}]}";
    const above = "{\"computer\":2,\"name\":\"above\",\"after\":0,\"through\":2,\"is_cut\":false,\"forked_at\":11},";
    try b.expectRead(across, "\"receipt_status\":\"cut\",\"segments\":[{\"computer\":1,\"name\":\"c1\",\"after\":2,\"through\":4,\"is_cut\":false,\"forked_at\":null}," ++ above ++ last);
    try b.expectNotRead(across, "needs_computer");
    // Lines let go of may be of the stretch they lie in, and of no other.
    try b.letGo(1, 2);
    try b.expectRead(across, "\"segments\":[{\"computer\":1,\"name\":\"c1\",\"after\":2,\"through\":4,\"is_cut\":false,\"forked_at\":null}," ++ above ++ last);
    try b.letGo(1, 1);
    try b.expectRead(across, "\"through\":4,\"is_cut\":true,\"forked_at\":null}," ++ above ++ last);

    // From a checkpoint taken above once the fork was made, and to one no line held names.
    try b.expectRead(receiptRows("3", "12", "31"), "\"receipt_status\":\"not_on_the_way\",\"segments\":[]}");
    try b.expectRead(receiptRows("3", "0", "99"), "{\"v\":10,\"rows\":[],\"has_more\":false,");
    try b.expectRead(receiptRows("3", "0", "99"), "\"receipt_status\":\"unknown\",\"segments\":[]}");
    // The record as it goes on is no receipt.
    try b.expectNotRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":3,\"count\":9}}", "receipt_status");
    try b.expectNotRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":3,\"count\":9}}", "segments");
}

/// Line `line` of the ask of `computer`.
fn askLine(computer: u64, line: u8, status: api.AskLineStatus) !api.AskLineRow {
    return .{
        .computer = @fromBackingInt(computer),
        .fingerprint = @splat(line),
        .line = line,
        .host = try .init("a.dev"),
        .port = 443,
        .method = try .init("GET"),
        .path = try .init("/x"),
        .body_sha256 = null,
        .rule_version = 1,
        .status = status,
        .answer = switch (status) {
            .answered => .allow_once,
            .held, .not_answered => null,
        },
        .copies = 1,
        .revision = line,
    };
}

test "the fleet lists the requests that wait for an answer on each host, and counts each computer's" {
    const b: Bench = try .open();
    defer b.close();
    try b.expectNotRead("{\"kind\":\"fleet\"}", "held_asks");
    try b.s.addComputer(1, .stopped, null);
    try b.s.addComputer(2, .stopped, null);
    try b.settle();
    try b.expectRead("{\"kind\":\"fleet\"}", "\"held_asks\":[]");
    b.s.mu.lock();
    for ([_]api.AskLineStatus{ .held, .answered, .held, .not_answered }, 1..) |status, line| try b.s.emit(.{ .ask_line = try askLine(1, @intCast(line), status) });
    b.s.mu.unlock();
    try b.settle();
    const fleet = try b.read("{\"kind\":\"fleet\"}");
    defer gpa.free(fleet);
    const projection = try b.read("{\"kind\":\"projection\",\"data\":{}}");
    defer gpa.free(projection);
    const said = try std.json.parseFromSlice(std.json.Value, gpa, fleet, .{});
    defer said.deinit();
    const host = said.value.object.get("hosts").?.array.items[0].object;
    const held = host.get("held_asks").?.array.items;
    try testing.expectEqual(2, held.len);
    for (held, [_]i64{ 1, 3 }) |*row, line| {
        try testing.expectEqual(line, row.object.get("line").?.integer);
        // As the state itself lists it.
        const text = try std.json.Stringify.valueAlloc(gpa, row.*, .{});
        defer gpa.free(text);
        try testing.expect(std.mem.indexOf(u8, projection, text) != null);
    }
    for (host.get("computers").?.array.items, [_]i64{ 2, 0 }) |*computer, count| {
        try testing.expectEqual(count, computer.object.get("waiting_asks").?.integer);
    }
}

test "fleet exposes each computer's ask_revision as it advances beyond older held asks" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addComputer(2, .stopped, null);
    try b.settle();

    // Two asks open (revisions 1 and 2), then line 2 closes at revision 5: line 1 stays held at revision 1
    // while computer 1's ask_revision advances to 5.
    const second_ask = try askLine(1, 2, .held);
    b.s.mu.lock();
    try b.s.emit(.{ .ask_line = try askLine(1, 1, .held) });
    try b.s.emit(.{ .ask_line = second_ask });
    try b.s.emit(.{ .ask_line_closed = .{ .computer = @fromBackingInt(1), .fingerprint = second_ask.fingerprint, .line = second_ask.line, .revision = 5 } });
    b.s.mu.unlock();
    try b.settle();

    const fleet = try b.read("{\"kind\":\"fleet\"}");
    defer gpa.free(fleet);
    const said = try std.json.parseFromSlice(std.json.Value, gpa, fleet, .{});
    defer said.deinit();
    const host = said.value.object.get("hosts").?.array.items[0].object;
    const held = host.get("held_asks").?.array.items;
    try testing.expectEqual(1, held.len);
    try testing.expectEqual(@as(i64, 1), held[0].object.get("revision").?.integer);
    const computers = host.get("computers").?.array.items;
    try testing.expectEqual(@as(i64, 5), (computers[0].object.get("ask_revision") orelse return error.MissingAskRevision).integer);
    try testing.expectEqual(@as(i64, 0), (computers[1].object.get("ask_revision") orelse return error.MissingAskRevision).integer);
}

const key_of_port = "\"do\":{\"kind\":\"preview_key\",\"data\":{\"port\":3}}}";
const first_history = "\"history\":\"00000000000000000000000000000001\",";

test "a job is done in the history it was asked in, by an engine that is there, or ends" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    // Asked, and the engine goes before its turn.
    const code, const id = b.act("{" ++ first_history ++ key_of_port);
    try testing.expectEqual(0, code);
    b.s.is_up = false;
    _ = b.p.pollVersions();
    const jobs = b.p.versions.jobs;
    _ = b.h.step();
    try testing.expectEqual(.disconnected, b.h.phase);
    try testing.expectEqual(.ended, b.job(id).state);
    try testing.expectEqual(@backingInt(Code.handle_closed), b.job(id).code);
    try testing.expectEqual(jobs + 1, b.p.versions.jobs);
    try testing.expectEqual(0, b.h.jobs.items.len);
    b.s.is_up = true;
    b.s.ms += 10_000;
    try b.settle();
    try testing.expectEqual(0, b.s.count("preview key"));

    // The engine was rebuilt since the person saw it: port 3 is another now.
    b.s.rebuild();
    try b.settle();
    try testing.expectEqual(2, @backingInt(b.h.shown.?.history));
    const other, const none = b.act("{" ++ first_history ++ key_of_port);
    try testing.expectEqual(@backingInt(Code.history_changed), other);
    try testing.expectEqual(0, none);
    // One a host followed no more would never take up is not queued.
    try testing.expectEqual(0, b.act("{\"do\":{\"kind\":\"unfollow_host\"}}")[0]);
    try testing.expectEqual(@backingInt(api.ErrorCode.engine_unreachable), b.act("{" ++ key_of_port)[0]);
    try b.settle();
    try testing.expectEqual(0, b.s.count("preview key"));
}

test "a job that shows its connection is no good has another made, and one that meets damage has it looked for" {
    const export_one = "{\"do\":{\"kind\":\"export_receipt\",\"data\":{\"target\":{\"kind\":\"between\",\"data\":{\"computer\":1,\"from\":1,\"to\":3}},\"format\":\"markdown\",\"include_record\":false,\"include_diffs\":false,\"dest_path\":null}}}";
    const export_by_id = "{\"do\":{\"kind\":\"export_receipt\",\"data\":{\"target\":{\"kind\":\"by_id\",\"data\":3},\"format\":\"markdown\",\"include_record\":false,\"include_diffs\":false,\"dest_path\":null}}}";
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addComputer(2, .stopped, null);
    try b.s.addLine(2, "computer_checkpoint", ",\"checkpoint\":3,\"parent\":null,\"taken\":true");
    try b.settle();
    // An answer to something else is none to it, and hands out nothing.
    b.s.mislabels = true;
    const wrong, const other = b.act(export_one);
    try testing.expectEqual(0, wrong);
    try b.settle();
    try testing.expectEqual(@backingInt(Code.protocol_violation), b.job(other).code);
    try testing.expectEqual(0, b.job(other).result.len);
    b.s.mislabels = false;

    var connections = b.s.connections;
    b.s.job_code = .session_evicted;
    try testing.expectEqual(0, b.act("{" ++ key_of_port)[0]);
    while (b.s.job_code != null) _ = b.h.step();
    try testing.expectEqual(.session_evicted, b.h.reason);
    try b.settle();
    try testing.expectEqual(connections + 1, b.s.connections);
    for ([_]presenter_engine.Error{ error.Unauthenticated, error.VersionUnsupported, error.SocketPathTooLong, error.EngineUnreachable, error.OutcomeUnknown }) |err| {
        errdefer std.debug.print("{t}\n", .{err});
        connections = b.s.connections;
        const code, const id = b.act("{" ++ key_of_port);
        try testing.expectEqual(0, code);
        b.s.next_read_error = err;
        try b.settle();
        try testing.expectEqual(presenter_engine.codeOf(err), b.job(id).code);
        try testing.expectEqual(connections + 1, b.s.connections);
    }

    try testing.expectEqual(0, b.s.count("verify"));
    b.s.job_code = .log_damaged;
    _ = b.act(export_one);
    try b.settle();
    try testing.expectEqual(1, b.s.count("verify 1\n"));
    // A receipt named by its last checkpoint is of the computer that took it.
    b.s.job_code = .log_damaged;
    _ = b.act(export_by_id);
    try b.settle();
    try testing.expectEqual(1, b.s.count("verify 2\n"));
    try testing.expectEqual(2, b.s.count("verify"));
}

test "the jobs that ended and nobody read are let go of, the first to end first" {
    const b: Bench = try .open();
    defer b.close();
    try b.settle();
    var ids: [100]u64 = undefined;
    for (&ids) |*id| {
        const code, id.* = b.act("{" ++ key_of_port);
        try testing.expectEqual(0, code);
        try b.settle();
    }
    try testing.expect(b.p.jobs.items.len <= 64);
    try testing.expectEqual(ids[ids.len - 1], b.p.jobs.items[b.p.jobs.items.len - 1].id);
    for (b.p.jobs.items) |j| try testing.expectEqualStrings("{\"v\":10,\"kind\":\"key\",\"data\":\"the-key\"}", j.result);
    // One that ends last is kept, though it was asked first.
    const first = b.act("{\"do\":{\"kind\":\"local\",\"data\":{\"op\":\"none\",\"args\":{}}}}")[1];
    for (0..100) |_| {
        _ = b.act("{" ++ key_of_port);
        try b.settle();
    }
    try testing.expectEqual(.queued, b.job(first).state);
    _ = b.p.stepLocally();
    try testing.expectEqual(.ended, b.job(first).state);
}

test "what asks for more than a window needs is refused before anything of it is done" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    const invalid = @backingInt(Code.invalid_argument);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for ([_]usize{ 32, 33 }) |steps| {
        text.clearRetainingCapacity();
        try text.appendSlice(gpa, "{\"do\":{\"kind\":\"sequence\",\"data\":[");
        for (0..steps) |i| try text.appendSlice(gpa, if (i == 0) set_open else "," ++ set_open);
        try text.appendSlice(gpa, "]}}");
        try testing.expectEqual(if (steps > 32) invalid else 0, b.act(text.items)[0]);
        try b.settle();
    }
    try testing.expectEqual(32, b.s.count("call"));
    for ([_][]const u8{ "[]", "1", "null", "\"a\"" }) |args| {
        text.clearRetainingCapacity();
        try text.print(gpa, "{{\"do\":{{\"kind\":\"local\",\"data\":{{\"op\":\"hosts_read\",\"args\":{s}}}}}}}", .{args});
        try testing.expectEqual(invalid, b.act(text.items)[0]);
    }
    // The whole of it nests 64 deep at most.
    for ([_]usize{ 40, 65, 20_000 }) |depth| {
        text.clearRetainingCapacity();
        try text.appendSlice(gpa, "{\"do\":{\"kind\":\"local\",\"data\":{\"op\":\"none\",\"args\":{\"x\":");
        try text.appendNTimes(gpa, '[', depth);
        try text.appendNTimes(gpa, ']', depth);
        try text.appendSlice(gpa, "}}}}");
        try testing.expectEqual(if (depth > 64) invalid else 0, b.act(text.items)[0]);
    }
}

test "steps are planned on the state of an engine that is there, and all sent in the history they were asked in" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();
    const attach = "\"do\":{\"kind\":\"attach\",\"data\":{\"secret\":7,\"computer\":1,\"env_var\":\"KEY\"}}}";
    const preview = "\"do\":{\"kind\":\"preview\",\"data\":{\"computer\":1,\"guest_port\":80}}}";
    const nothing = "\"do\":{\"kind\":\"sequence\",\"data\":[]}}";
    try testing.expectEqual(0, b.act("{" ++ nothing)[0]);
    // Asked of what the person saw before the engine was rebuilt. Its computer 1 has both ports open, so a
    // preview of it would take no step.
    b.s.rebuild();
    try b.s.addComputer(1, .stopped, null);
    for ([_]api.PortKind{ .forward, .preview }, [_]u16{ 80, 0 }, 1..) |kind, guest_port, id| {
        try b.s.emit(.{ .port_opening = .{ .id = @fromBackingInt(id), .computer = @fromBackingInt(1), .guest_port = guest_port, .host_port = 4000, .kind = kind, .state = .opening, .expires_awake_ns = 0, .granted_by = .you } });
    }
    try b.settle();
    try testing.expectEqual(2, @backingInt(b.h.shown.?.history));
    const history_changed = @backingInt(Code.history_changed);
    inline for (.{ attach, preview }) |of| try testing.expectEqual(history_changed, b.act("{" ++ first_history ++ of)[0]);
    // The first step names no number, and the second one is of the history before.
    const setup = "{\"kind\":\"computers\",\"data\":{\"kind\":\"setup\",\"data\":{\"name\":\"new\",\"network_mode\":\"open\"}}}";
    try testing.expectEqual(0, b.act("{" ++ preview)[0]);
    const code, const id = b.act("{" ++ first_history ++ "\"do\":{\"kind\":\"sequence\",\"data\":[" ++ setup ++ "," ++ start_one ++ "]}}");
    try testing.expectEqual(0, code);
    try b.settle();
    const s = for (b.h.actions.sequences.items) |*s| {
        if (s.id == id) break s;
    } else unreachable;
    try testing.expectEqual(.stopped, s.state);
    try testing.expectEqual(1, s.at);
    try testing.expectEqual(history_changed, s.code);
    try testing.expectEqual(1, b.s.count("call computers"));

    // An engine that went away takes nothing, though what it last showed is still there.
    b.s.is_up = false;
    _ = b.h.step();
    const kept = b.h.actions.sequences.items.len;
    inline for (.{ attach, preview, nothing }) |of| {
        const why, const none = b.act("{" ++ of);
        try testing.expectEqual(@backingInt(api.ErrorCode.engine_unreachable), why);
        try testing.expectEqual(0, none);
    }
    try testing.expectEqual(kept, b.h.actions.sequences.items.len);
}

/// A job of this Mac that goes on until the presenter closes, and how many were begun.
const Lasting = struct {
    var begun: std.atomic.Value(u32) = .init(0);

    fn run(_: std.mem.Allocator, _: []const u8, _: *const std.json.ObjectMap, progress: *const presenter.Local.Progress) error{OutOfMemory}!presenter.Local.Answer {
        _ = begun.fetchAdd(1, .acq_rel);
        while (true) {
            progress.p.mu.lock();
            const is_closing = progress.p.is_closing;
            progress.p.mu.unlock();
            if (is_closing) return .{ .code = 0, .text = &.{} };
            sys.sleepMs(1);
        }
    }
};

test "a presenter that closes begins no job of this Mac" {
    const local = "{\"do\":{\"kind\":\"local\",\"data\":{\"op\":\"any\",\"args\":{}}}}";
    const s: *Sim = try .create();
    defer s.destroy();
    Lasting.begun.store(0, .release);
    const p = try s.openAt(gpa, "{\"hosts\":[{}]}", .{ .local = .{ .run = Lasting.run } });
    var id: u64 = 0;
    for (0..4) |_| try testing.expectEqual(0, p.act(local, &.{}, &id));
    while (Lasting.begun.load(.acquire) == 0) sys.sleepMs(1);
    try testing.expectEqual(0, p.close(.detach, 1_000));
    try testing.expectEqual(1, Lasting.begun.load(.acquire));

    const b: Bench = try .open();
    defer b.close();
    const code, const queued = b.act(local);
    try testing.expectEqual(0, code);
    b.p.is_closing = true;
    _ = b.p.stepLocally();
    try testing.expectEqual(.ended, b.job(queued).state);
    try testing.expectEqual(@backingInt(Code.handle_closed), b.job(queued).code);
}

test "the Linux image is read as soon as a computer is being set up, and nothing written of it before" {
    var dir = try io.testdir.make();
    defer dir.remove();
    var path: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&path, "{s}/base", .{dir.path()}));
    const status = "{{\"state\":\"{s}\",\"downloaded_bytes\":0,\"total_bytes\":0,\"image\":\"\",\"message\":\"\"}}";
    var buf: [256]u8 = undefined;
    try io.testdir.writeFile(dir.path(), "base/status.json", std.fmt.comptimePrint(status, .{"failed"}));
    sys.sleepMs(5);
    const b: Bench = try .openAt(try std.fmt.bufPrint(&buf, "{{\"hosts\":[{{\"data_dir\":\"{s}\"}}]}}", .{dir.path()}));
    defer b.close();
    b.s.ms = @intCast(@divFloor(try sys.tryWallNs(), std.time.ns_per_ms));
    try b.settle();
    try testing.expectEqual(60_000, b.p.stepLocally());
    const kick = b.p.local_kick;
    kick.drain();

    // Asked for here: the worker that waits for a minute is woken, and what failed before is not told.
    const setup = "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"computers\",\"data\":{\"kind\":\"setup\",\"data\":{\"name\":\"new\",\"network_mode\":\"open\"}}}}}";
    try testing.expectEqual(0, b.act(setup)[0]);
    try testing.expect(try io.socket.pollReadable(kick.ends[0], 0));
    try testing.expectEqual(250, b.p.stepLocally());
    try testing.expectEqualStrings("", b.p.image);
    sys.sleepMs(5);
    try io.testdir.writeFile(dir.path(), "base/status.json", std.fmt.comptimePrint(status, .{"downloading"}));
    _ = b.p.stepLocally();
    try testing.expect(std.mem.indexOf(u8, b.p.image, "downloading") != null);
    try b.settle();
    _ = b.p.stepLocally();
    try testing.expectEqualStrings("", b.p.image);

    // Set up by another program: what was written since the state was last looked at is told.
    b.s.ms = @intCast(@divFloor(try sys.tryWallNs(), std.time.ns_per_ms));
    try b.settle();
    kick.drain();
    try testing.expectEqual(60_000, b.p.stepLocally());
    sys.sleepMs(5);
    try io.testdir.writeFile(dir.path(), "base/status.json", std.fmt.comptimePrint(status, .{"converting"}));
    b.s.ms += 1_000;
    try b.s.addComputer(5, .setting_up, null);
    try b.settle();
    try testing.expect(try io.socket.pollReadable(kick.ends[0], 0));
    _ = b.p.stepLocally();
    try testing.expect(std.mem.indexOf(u8, b.p.image, "converting") != null);
}

test "a host is made with nothing locked, and one followed no more gives back what it held" {
    const s: *Sim = try .create();
    defer s.destroy();
    try s.addComputer(1, .stopped, null);
    try s.addLine(1, "network_mode", ",\"mode\":\"closed\"");
    const p = try s.open(gpa, true);
    defer _ = p.close(.detach, 0);
    const h = p.hosts.items[0];
    try p.show("{\"computer\":1,\"lens\":\"network\"}");
    for (0..5_000) |_| {
        p.mu.lock();
        const is_there = h.kept.items.len > 0 and h.history.rows.len > 0 and h.records.count() == 2;
        p.mu.unlock();
        if (is_there) break;
        sys.sleepMs(1);
    } else return error.NeverRead;
    s.watched = p;
    var id: u64 = 0;
    try testing.expectEqual(0, p.act("{\"do\":{\"kind\":\"follow_host\",\"data\":{\"name\":\"dev\"}}}", &.{}, &id));
    try testing.expectEqual(1, id);
    try testing.expect(!s.was_locked);
    for ([_][]const u8{ "{\"do\":{\"kind\":\"unfollow_host\"}}", "{\"host\":1,\"do\":{\"kind\":\"unfollow_host\"}}" }) |text| try testing.expectEqual(0, p.act(text, &.{}, &id));
    for (0..5_000) |_| {
        p.mu.lock();
        const is_empty = h.records.count() == 0;
        p.mu.unlock();
        if (is_empty) break;
        sys.sleepMs(1);
    } else return error.NeverGivenBack;
    p.mu.lock();
    defer p.mu.unlock();
    try testing.expectEqual(0, h.kept.items.len);
    try testing.expectEqual(0, h.history.rows.len);
    try testing.expectEqual(.disconnected, h.phase);
}

test "a secret goes to the engine once, and is in nothing that is read" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .running, null);
    try b.settle();
    const add = "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"secrets\",\"data\":{\"kind\":\"add\",\"data\":{\"name\":\"KEY\",\"allowed_hosts\":[\"a.dev\",\"b.dev\"]}}}}}";
    var id: u64 = 0;
    var value = "TOPSECRET".*;
    try testing.expectEqual(0, b.p.act(add, &value, &id));
    try testing.expect(std.mem.allEqual(u8, &value, 0));
    const before = try b.read("{\"kind\":\"actions\",\"data\":{}}");
    defer gpa.free(before);
    try testing.expect(std.mem.indexOf(u8, before, "TOPSECRET") == null);
    try b.settle();
    try testing.expectEqualStrings("TOPSECRET", b.s.secrets_seen.items[0]);
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(b.h.call.?), 0));
    try testing.expectEqual(.done, b.end(id));
    // It is wiped when nothing is sent too, whatever was wrong.
    for ([_][]const u8{ "", "{", "{\"do\":{\"kind\":\"reconnect\"}}", "{\"host\":9,\"do\":{\"kind\":\"reconnect\"}}", add }) |text| {
        value = "TOPSECRET".*;
        b.s.is_up = b.s.is_up and text.ptr != add.ptr;
        _ = b.h.step();
        try testing.expect(b.p.act(text, &value, &id) != 0);
        try testing.expect(std.mem.allEqual(u8, &value, 0));
    }
}

test "steps go one at a time, and the first that does not end done is the last" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .running, null);
    b.s.mu.lock();
    try b.s.emit(.{ .secret_added = .{ .secret = @fromBackingInt(7), .name = try .init("KEY") } });
    for ([_][]const u8{ "a.dev", "b.dev" }) |host| try b.s.emit(.{ .secret_host = .{ .secret = @fromBackingInt(7), .host = try .init(host) } });
    try b.s.emit(.{ .network_mode = .{ .computer = @fromBackingInt(1), .mode = .limited } });
    b.s.mu.unlock();
    try b.settle();
    const attach = "{\"do\":{\"kind\":\"attach\",\"data\":{\"secret\":7,\"computer\":1,\"env_var\":\"KEY\",\"allows_hosts\":true,\"reads_hosts\":true}}}";
    const code, const id = b.act(attach);
    try testing.expectEqual(0, code);
    try testing.expectEqual(1, b.h.actions.under_way.items.len);
    try b.settle();
    const s = &b.h.actions.sequences.items[0];
    try testing.expectEqual(id, s.id);
    try testing.expectEqual(5, s.steps);
    try testing.expectEqual(.done, s.state);
    try testing.expectEqual(1, b.s.count("call network\ncall network\ncall network\ncall network\ncall secrets"));
    // One the engine would refuse sends nothing at all.
    const calls = b.s.count("call");
    try testing.expectEqual(@backingInt(api.ErrorCode.invalid_input), b.act(attach)[0]);
    try testing.expectEqual(calls, b.s.count("call"));

    const both = "{\"do\":{\"kind\":\"sequence\",\"data\":[" ++ set_open ++ "," ++ start_one ++ "]}}";
    b.s.refuses = .invalid_state;
    try testing.expectEqual(0, b.act(both)[0]);
    try b.settle();
    try testing.expectEqual(calls + 1, b.s.count("call"));
    try testing.expectEqual(.stopped, b.h.actions.sequences.items[1].state);
    try testing.expectEqual(0, b.h.actions.sequences.items[1].at);
    // A step whose thing is held by another call stops there.
    b.s.ends_at_once = false;
    _ = try b.call(start_one);
    try testing.expectEqual(0, b.act(both)[0]);
    try b.settle();
    try testing.expectEqual(.stopped, b.h.actions.sequences.items[2].state);
    try testing.expectEqual(1, b.h.actions.sequences.items[2].at);
    try testing.expectEqual(@backingInt(api.ErrorCode.operation_under_way), b.h.actions.sequences.items[2].code);
}

test "a job's result is handed out once, whole, and a key is left nowhere" {
    const b: Bench = try .open();
    defer b.close();
    try b.settle();
    const code, const id = b.act("{\"do\":{\"kind\":\"preview_key\",\"data\":{\"port\":3}}}");
    try testing.expectEqual(0, code);
    var buf: [64]u8 = undefined;
    const query = try std.fmt.bufPrint(&buf, "{{\"kind\":\"job_result\",\"data\":{{\"id\":{d}}}}}", .{id});
    // Asked before it ended, it is not forgotten.
    try b.expectRead(query, "\"state\":\"queued\"");
    try b.settle();
    var small: [80]u8 = undefined;
    var len: usize = 0;
    try testing.expectEqual(@backingInt(Code.buffer_too_small), b.p.read(query, &small, &len));
    try testing.expect(std.mem.allEqual(u8, &small, 0));
    var out: [256]u8 = undefined;
    const needed = len;
    try testing.expectEqual(0, b.p.read(query, out[0..needed], &len));
    try testing.expectEqual(needed, len);
    try testing.expect(std.mem.indexOf(u8, out[0..len], "\"data\":\"the-key\"") != null);
    try testing.expectEqual(@backingInt(Code.invalid_argument), b.p.read(query, &out, &len));
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(b.s.reply)[0..64], "the-key") == null);
}

test "an aperture whose lines grow old wakes the window when no line comes" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.s.addLine(1, "computer_state", ",\"state\":\"running\"");
    b.s.ms = 100_000;
    try b.settle();
    _ = b.p.pollVersions();
    const before = b.p.versions.record;
    try b.settle();
    try testing.expectEqual(before, b.p.versions.record);
    b.s.ms = 400_000;
    b.h.status_ms = std.math.maxInt(i64);
    try b.settle();
    try testing.expect(b.p.versions.record > before);
    try testing.expect(b.p.is_wake_pending);
}

test "a connection that fails is made again after longer each time, or at once when asked" {
    const b: Bench = try .open();
    defer b.close();
    b.s.is_up = false;
    try testing.expectEqual(0, b.h.step());
    try testing.expectEqual(.disconnected, b.h.phase);
    try testing.expectEqual(@backingInt(api.ErrorCode.engine_unreachable), b.h.code);
    try testing.expectEqual(250, b.h.step());
    b.s.ms += 250;
    try testing.expectEqual(0, b.h.step());
    try testing.expectEqual(500, b.h.step());
    b.s.is_up = true;
    try testing.expectEqual(500, b.h.step());
    _ = b.act("{\"do\":{\"kind\":\"reconnect\"}}");
    try testing.expectEqual(0, b.h.step());
    try testing.expectEqual(.live, b.h.phase);
}

test "no wake is lost, however many threads raise it" {
    const s: *Sim = try .create();
    defer s.destroy();
    const p = try s.open(gpa, true);
    defer _ = p.close(.detach, 0);
    const raises = 20_000;
    const threads = 4;
    const Raiser = struct {
        fn run(of: *Presenter) void {
            for (0..raises) |i| {
                of.mu.lock();
                of.bump(if (i % 2 == 0) .record else .jobs);
                of.mu.unlock();
            }
        }
    };
    var raisers: [threads]std.Thread = undefined;
    for (&raisers) |*t| t.* = try std.Thread.spawn(.{}, Raiser.run, .{p});
    // The window waits on the descriptor alone, and asks what moved on: it hears of the last of them.
    var last: presenter.Versions = .{};
    var masks: u64 = 0;
    while (last.jobs < threads * raises / 2 or last.record < threads * raises / 2) {
        if (!try io.socket.pollReadable(p.wakeFd(), 5_000)) return error.WakeLost;
        const next = p.pollVersions();
        try testing.expect(next.total >= last.total);
        masks |= next.dirty_mask;
        last = next;
    }
    for (raisers) |t| t.join();
    _ = p.pollVersions();
    try testing.expect(masks & 1 << @backingInt(presenter.Topic.jobs) != 0);
    // Once asked, the descriptor is quiet until something moves on again.
    while (try io.socket.pollReadable(p.wakeFd(), 0)) _ = p.pollVersions();
    p.mu.lock();
    p.bump(.aux);
    p.mu.unlock();
    try testing.expect(try io.socket.pollReadable(p.wakeFd(), 0));
}

test "quitting stops every computer, then the engine, and leaves both when told to" {
    const Case = struct { quit: presenter.Quit, running: bool, stops: bool, code: i32 };
    for ([_]Case{
        .{ .quit = .detach, .running = true, .stops = false, .code = 0 },
        .{ .quit = .stop_idle, .running = true, .stops = false, .code = 0 },
        .{ .quit = .stop_idle, .running = false, .stops = true, .code = 0 },
        .{ .quit = .stop_all, .running = true, .stops = true, .code = 0 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        const s: *Sim = try .create();
        defer s.destroy();
        try s.addComputer(1, if (case.running) .running else .stopped, null);
        try s.addComputer(2, if (case.running) .paused else .stopped, null);
        const p = try s.open(gpa, true);
        while (s.count("connect") == 0) sys.sleepMs(1);
        try testing.expectEqual(case.code, p.close(case.quit, 5_000));
        try testing.expectEqual(case.stops, s.is_stopped);
        try testing.expectEqual(@as(usize, if (case.quit == .stop_all) 2 else 0), s.count("call computers"));
        try testing.expect(!s.is_connected);
    }
    // A computer that does not stop is told of, and nothing waits for ever.
    const s: *Sim = try .create();
    defer s.destroy();
    try s.addComputer(1, .running, null);
    s.refuses = .driver_failed;
    try testing.expectEqual(@backingInt(api.ErrorCode.driver_failed), (try s.open(gpa, true)).close(.stop_all, 5_000));
    try testing.expect(!s.is_stopped);
    // One that another holds is asked again once the state is another, and waited for no longer than told.
    s.is_cancelled = false;
    s.refuses = .operation_under_way;
    try testing.expectEqual(@backingInt(api.ErrorCode.operation_under_way), (try s.open(gpa, true)).close(.stop_all, 100));
    s.is_cancelled = false;
    s.refuses = .operation_under_way;
    const p = try s.open(gpa, true);
    const Other = struct {
        fn run(of: *Sim) void {
            while (of.count("call computers") < 3) sys.sleepMs(1);
            of.setState(1, .running) catch @panic("no memory");
        }
    };
    const other = try std.Thread.spawn(.{}, Other.run, .{s});
    try testing.expectEqual(0, p.close(.stop_all, 5_000));
    other.join();
    try testing.expect(s.is_stopped);
}

test "a quit that cannot end is told of at once, and is never of another history" {
    const under_way = @backingInt(api.ErrorCode.operation_under_way);
    {
        // A computer being set up stops for nobody.
        const b: Bench = try .open();
        defer b.close();
        try b.s.addComputer(1, .running, null);
        try b.s.addComputer(2, .setting_up, null);
        try b.settle();
        b.quit(.stop_all);
        try b.settle();
        try testing.expect(b.h.is_quit_done);
        try testing.expectEqual(under_way, b.h.quit_code);
        try testing.expect(!b.s.is_stopped);
    }
    // A stop that began and failed is no computer moved by another, whatever it failed with.
    for ([_]api.ErrorCode{ .invalid_state, .operation_under_way, .unknown_computer }) |code| {
        const b: Bench = try .open();
        defer b.close();
        try b.s.addComputer(1, .running, null);
        b.s.ends_at_once = false;
        try b.settle();
        b.quit(.stop_all);
        try b.settle();
        try b.s.endOperation(100, .{ .failed = code });
        try b.settle();
        try testing.expect(b.h.is_quit_done);
        try testing.expectEqual(@backingInt(code), b.h.quit_code);
        try testing.expectEqual(1, b.s.count("call computers"));
    }
    {
        // Nor is one whose outcome is not known.
        const b: Bench = try .open();
        defer b.close();
        try b.s.addComputer(1, .running, null);
        try b.settle();
        try b.s.call_errors.append(b.s.arena(), error.OutcomeUnknown);
        b.quit(.stop_all);
        try b.settle();
        try testing.expect(b.h.is_quit_done);
        try testing.expectEqual(@backingInt(api.ErrorCode.outcome_unknown), b.h.quit_code);
        try testing.expectEqual(1, b.s.count("call computers"));
    }
    {
        // The engine was rebuilt while its computers stopped: those of the new one are others.
        const b: Bench = try .open();
        defer b.close();
        try b.s.addComputer(1, .running, null);
        b.s.ends_at_once = false;
        try b.settle();
        b.quit(.stop_all);
        try b.settle();
        b.s.rebuild();
        try b.s.addComputer(1, .running, null);
        try b.settle();
        try testing.expectEqual(2, @backingInt(b.h.shown.?.history));
        try testing.expect(b.h.is_quit_done);
        try testing.expectEqual(@backingInt(Code.history_changed), b.h.quit_code);
        try testing.expectEqual(1, b.s.count("call computers"));
        try testing.expect(!b.s.is_stopped);
    }
}

test "a quit needs no engine that is not there to be idle, and reaches at once for one whose computers stop" {
    const s: *Sim = try .create();
    defer s.destroy();
    try s.addComputer(1, .running, null);
    for ([_]presenter.Quit{ .stop_idle, .stop_all }) |quit| {
        s.is_up = false;
        s.is_cancelled = false;
        // No time passes by its clock: nothing tries again unless told to.
        const p = try s.openAt(gpa, "{\"hosts\":[{}]}", .{ .clock = .{ .ctx = s, .read = Sim.now } });
        while (true) {
            p.mu.lock();
            const phase = p.hosts.items[0].phase;
            p.mu.unlock();
            if (phase == .disconnected) break;
            sys.sleepMs(1);
        }
        if (quit == .stop_idle) {
            try testing.expectEqual(0, p.close(quit, 0));
            continue;
        }
        s.is_up = true;
        try testing.expectEqual(0, p.close(quit, 5_000));
        try testing.expect(s.is_stopped);
    }
}

/// An allocator that fails one allocation, the one numbered `fail_at`, and no other.
const FailsOnce = struct {
    fail_at: usize,
    at: usize = 0,
    live: usize = 0,

    fn allocator(f: *FailsOnce) std.mem.Allocator {
        return .{ .ptr = f, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = freeOne } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const f: *FailsOnce = @ptrCast(@alignCast(ctx));
        defer f.at += 1;
        if (f.at == f.fail_at) return null;
        const got = std.heap.smp_allocator.rawAlloc(len, alignment, ra) orelse return null;
        f.live += 1;
        return got;
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn freeOne(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const f: *FailsOnce = @ptrCast(@alignCast(ctx));
        f.live -= 1;
        std.heap.smp_allocator.rawFree(memory, alignment, ra);
    }
};

/// All a host does, on an engine of its own, in memory of `allocator`: whatever fails, it ends showing the
/// engine's state and its records whole.
fn followedWhole(allocator: std.mem.Allocator, config: []const u8) !void {
    const s: *Sim = try .create();
    defer s.destroy();
    try s.addComputer(1, .stopped, null);
    try s.addComputer(2, .stopped, .{ 1, 11 });
    try s.addLine(0, "secret_added", ",\"secret\":7,\"name\":\"KEY\"");
    try s.read_errors.append(s.arena(), .{ .tag = .diff, .code = .log_damaged });
    try s.damaged.append(s.arena(), 1);
    const p = s.openAt(allocator, config, .{ .has_workers = false, .clock = .{ .ctx = s, .read = Sim.now } }) catch |err| return switch (err) {
        error.OutOfMemory => {},
        else => err,
    };
    defer _ = p.close(.detach, 0);
    const h = p.hosts.items[0];
    const texts = [_][]const u8{
        "{\"do\":{\"kind\":\"call\",\"data\":" ++ set_closed ++ "}}",
        "{\"do\":{\"kind\":\"sequence\",\"data\":[" ++ start_one ++ "," ++ set_open ++ "]}}",
        "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"secrets\",\"data\":{\"kind\":\"add\",\"data\":{\"name\":\"KEY\",\"allowed_hosts\":[]}}}}}",
        "{\"do\":{\"kind\":\"preview_key\",\"data\":{\"port\":3}}}",
        asksToVerify("2"),
    };
    var asked: usize = 0;
    for (0..400) |i| {
        if (h.step() > 0) s.ms += 300;
        if (i == 4) p.show("{\"computer\":2,\"lens\":\"diff\",\"scope\":{\"from\":1,\"to\":2},\"docks\":[{\"kind\":\"secrets\"}]}") catch |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        };
        if (i == 200) {
            for ([_]u64{ 1, 2 }) |id| try s.emit(.{ .files_imported = try imported(id, 100 + id) });
            try s.emit(.{ .ask_line = try askLine(2, 1, .held) });
        }
        if (i > 20 and asked < texts.len and h.isLive()) {
            var id: u64 = 0;
            var secret = "TOPSECRET".*;
            const code = p.act(texts[asked], if (asked == 2) &secret else &.{}, &id);
            switch (code) {
                0, @backingInt(Code.out_of_memory) => {},
                else => return error.Refused,
            }
            asked += 1;
        }
    }
    const last = "{\"computer\":2}";
    p.show(last) catch |err| switch (err) {
        error.OutOfMemory => try p.show(last),
        else => return err,
    };
    for (0..200) |_| if (h.step() > 0) {
        s.ms += 300;
    };
    try testing.expect(h.isLive());
    try testing.expectEqual(s.truth.seq, h.shown.?.seq);
    try testing.expectEqual(0, h.actions.under_way.items.len);
    try testing.expectEqual(1, (try p.meta(0, 1)).lines);
    try testing.expectEqual(1, (try p.meta(0, 2)).lines);
    try testing.expect(h.history.rows.len > 0);
    for (p.jobs.items) |job| switch (job.state) {
        .ended => {},
        .queued, .under_way => return error.TestUnexpectedResult,
    };
    try testing.expect(!h.is_calling);
    try testing.expectEqual(0, h.checks_asked.items.len);
    var out: [16 << 10]u8 = undefined;
    for ([_][2][]const u8{
        .{ "{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":2}}", "\"checkpoint\":11,\"file_changes\":[" },
        .{ "{\"kind\":\"grain_gaps\",\"data\":{\"computer\":2}}", "\"gap_times\":[]" },
        .{ receiptRows("2", "0", "99"), "\"receipt_status\":\"unknown\"" },
        .{ every_entry, "\"computer_names\":{\"1\":\"c1\",\"2\":\"c2\"}" },
        .{ "{\"kind\":\"fleet\"}", "\"waiting_asks\":1," },
        .{ "{\"kind\":\"fleet\"}", "\"held_asks\":[{\"computer\":2,\"fingerprint\":\"0101" },
    }) |case| {
        var len: usize = 0;
        // One read that finds no memory changes nothing: the next one is answered.
        const code = p.read(case[0], &out, &len);
        switch (code) {
            @backingInt(Code.out_of_memory) => try testing.expectEqual(0, p.read(case[0], &out, &len)),
            else => try testing.expectEqual(0, code),
        }
        errdefer std.debug.print("{s}\nlacks {s}\n", .{ out[0..len], case[1] });
        try testing.expect(std.mem.indexOf(u8, out[0..len], case[1]) != null);
    }
}

test "whatever allocation fails, a presenter goes on, and ends with all of it" {
    var dir = try io.testdir.make();
    defer dir.remove();
    for ([_]u64{ 1, 2 }) |id| try noteOf(dir.path(), id, 100 + id, "why");
    var buf: [256]u8 = undefined;
    const config = try std.fmt.bufPrint(&buf, "{{\"hosts\":[{{\"data_dir\":\"{s}\"}}]}}", .{dir.path()});
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: FailsOnce = .{ .fail_at = at };
        followedWhole(failing.allocator(), config) catch |err| {
            std.debug.print("allocation {d} failed alone: {t}\n", .{ at, err });
            return err;
        };
        try testing.expectEqual(0, failing.live);
        if (failing.at <= at) break;
    }
    try testing.expect(at > 100);
}

test "a list whose pages hold more than an answer may is no answer, and one that just fits is" {
    const reply = try gpa.create(api.ReadReply);
    defer gpa.destroy(reply);
    const Case = struct { over: usize, is_last: bool, want: ask.Reading.Taken };
    for ([_]Case{
        .{ .over = 0, .is_last = false, .want = .more },
        .{ .over = 0, .is_last = true, .want = .ended },
        .{ .over = 1, .is_last = false, .want = .unknown },
        .{ .over = 1, .is_last = true, .want = .unknown },
    }) |case| {
        var kept: ask.Kept = .{ .ask = .{ .checkpoints = .{ .computer = @fromBackingInt(1) } } };
        var r: ask.Reading = .begin(gpa, &kept);
        defer r.deinit();
        var page_len: usize = 0;
        // The page is taken once to know its length, then again after as much as leaves it that room.
        for ([_]u64{ 1, 2, 3 }) |id| {
            const is_measured = id < 3;
            reply.* = .{ .checkpoints_list = .{ .rows = .{}, .next = if (is_measured or !case.is_last) @fromBackingInt(id) else null } };
            try reply.checkpoints_list.rows.append(.{ .id = @fromBackingInt(id), .created_at_ns = 5, .trigger = .asked, .label = null, .parent = null });
            const before = r.out.written().len;
            if (!is_measured) {
                const end: usize = if (case.is_last) "]}".len else 0;
                try r.out.writer.splatByteAll(' ', api.answer_size_max + case.over - before - page_len - end);
            }
            const taken = try r.take(gpa, .{ .reply = reply });
            if (is_measured) {
                try testing.expectEqual(.more, taken);
                page_len = r.out.written().len - before;
            } else try testing.expectEqual(case.want, taken);
        }
    }
}

test "empty-page record.query continuation fails with protocol_violation and does not starve buildHistory" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .running, null);
    b.s.empty_record_pages = true;
    try b.settle();
    try testing.expectEqual(@as(?presenter_host.RecordReading, null), b.h.reading);
    try testing.expectEqual(@backingInt(Code.protocol_violation), b.h.records.get(1).?.code);
    try testing.expect(!b.h.is_history_stale);
    try b.expectRead("{\"kind\":\"history_rows\",\"data\":{\"count\":20}}", "\"computer_names\":{\"1\":\"c1\"}");
}

test "mislabeled ports_preview_key reply on export_receipt is wiped from reply buffer" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .running, null);
    try b.settle();
    b.s.mislabels = true;
    const code, const id = b.act("{\"do\":{\"kind\":\"export_receipt\",\"data\":{\"target\":{\"kind\":\"by_id\",\"data\":1},\"format\":\"jsonl\",\"include_record\":false,\"include_diffs\":false,\"dest_path\":null}}}");
    try testing.expectEqual(0, code);
    try b.settle();
    try testing.expectEqual(@backingInt(Code.protocol_violation), b.job(id).code);
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(b.s.reply), "the-key") == null);
}

test "seq >= 2^63 works consistently across record_rows, record_inspector, and since_checkpoint" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .running, null);
    const lines = b.s.records.getPtr(1).?;
    lines.clearRetainingCapacity();
    try lines.append(
        b.s.arena(),
        "{\"v\":1,\"seq\":9223372036854775808,\"prev\":\"" ++ &@as([64]u8, @splat('0')) ++ "\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"model_call\",\"model\":\"opus\"}",
    );
    try b.settle();
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":10}}", "\"seq\":9223372036854775808");
    try b.expectRead("{\"kind\":\"record_inspector\",\"data\":{\"computer\":1,\"seq\":9223372036854775808}}", "\"seq\":9223372036854775808");
    try b.expectRead("{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":1}}", "\"file_changes\":[]");
}

test "starting a local job bumps the jobs topic before it finishes" {
    const Observe = struct {
        var saw_bump: bool = false;
        var before: u64 = 0;
        fn run(_: std.mem.Allocator, _: []const u8, _: *const std.json.ObjectMap, progress: *const presenter.Local.Progress) error{OutOfMemory}!presenter.Local.Answer {
            progress.p.mu.lock();
            saw_bump = progress.p.versions.jobs > before;
            progress.p.mu.unlock();
            return .{ .code = 0, .text = &.{} };
        }
    };
    const s: *Sim = try .create();
    defer s.destroy();
    const p = try s.openAt(gpa, "{\"hosts\":[{}]}", .{ .has_workers = false, .local = .{ .run = Observe.run } });
    defer _ = p.close(.detach, 0);
    var id: u64 = 0;
    try testing.expectEqual(0, p.act("{\"do\":{\"kind\":\"local\",\"data\":{\"op\":\"any\",\"args\":{}}}}", &.{}, &id));
    Observe.saw_bump = false;
    Observe.before = p.versions.jobs;
    _ = p.stepLocally();
    try testing.expect(Observe.saw_bump);
}

test "record search matches multiword commands and escaped quotes or backslashes across live and disk-fetched rows" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    const kernel = "{\"inside\":\"kernel_ring\"}";
    // seq 5 will be evicted to disk via letGo(1, 20); seq 25 stays in live f.log.
    for (0..29) |i| {
        if (i == 3) {
            try b.s.addReportFrom(1, kernel, "process", ",\"argv\":[\"npm\",\"install\",\"--disk-only\",\"flag\",\"\",\"say \\\"hi\\\"\",\"C:\\\\tmp\"],\"op\":\"exec\",\"pid\":5");
        } else if (i == 23) {
            try b.s.addReportFrom(1, kernel, "process", ",\"argv\":[\"npm\",\"install\",\"--prefix\",\"my app\",\"\",\"say \\\"hi\\\"\",\"C:\\\\tmp\"],\"op\":\"exec\",\"pid\":25");
        } else {
            try b.s.addLine(1, "computer_state", ",\"state\":\"running\"");
        }
    }
    try b.settle();
    try b.letGo(1, 20);

    const Case = struct { search_json: []const u8, seqs: []const u64 };
    for ([_]Case{
        // Multiword argv across both live (25) and disk-fetched (5) rows, case-insensitively.
        .{ .search_json = "npm install", .seqs = &.{ 25, 5 } },
        .{ .search_json = "NPM Install", .seqs = &.{ 25, 5 } },
        // Live-only and disk-only multiword matches.
        .{ .search_json = "--prefix my app", .seqs = &.{25} },
        .{ .search_json = "--disk-only flag", .seqs = &.{5} },
        // Escaped quote and backslash in typed search across both live and disk-fetched rows.
        .{ .search_json = "say \\\"hi\\\"", .seqs = &.{ 25, 5 } },
        .{ .search_json = "c:\\\\TMP", .seqs = &.{ 25, 5 } },
        // Stored JSON form still matches.
        .{ .search_json = "\\\"argv\\\":[\\\"npm\\\",\\\"install\\\"", .seqs = &.{ 25, 5 } },
        // Non-matching queries match neither live nor disk rows.
        .{ .search_json = "npm  install", .seqs = &.{} },
        .{ .search_json = "install npm", .seqs = &.{} },
    }) |case| {
        const show_q = try std.fmt.allocPrint(gpa, "{{\"computer\":1,\"record\":{{\"search\":\"{s}\"}}}}", .{case.search_json});
        defer gpa.free(show_q);
        const read_q = try std.fmt.allocPrint(gpa, "{{\"kind\":\"record_rows\",\"data\":{{\"computer\":1,\"count\":50,\"filter\":{{\"search\":\"{s}\"}}}}}}", .{case.search_json});
        defer gpa.free(read_q);
        try b.show(show_q);
        try b.expectLines(read_q, "rows", case.seqs);
        try b.expectRead(read_q, "\"searched_all\":true");
    }
}

test "record_rows treats until_ns as an exclusive upper bound across live and disk-fetched rows" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    // seqs 2..29 have timestamps 2s..29s; seq 30 sits at i64 max to verify until_ns == null still admits it.
    for (0..28) |_| try b.s.addLine(1, "computer_state", ",\"state\":\"running\"");
    const lines = b.s.records.getPtr(1).?;
    try lines.append(
        b.s.arena(),
        "{\"v\":1,\"seq\":30,\"prev\":\"" ++ &@as([64]u8, @splat('0')) ++ "\",\"time\":\"2262-04-11T23:47:16.854775807Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":30,\"history\":\"00000000000000000000000000000001\"},\"is\":\"fact\",\"kind\":\"computer_state\",\"computer_id\":1,\"state\":\"running\"}",
    );
    try b.settle();
    try b.letGo(1, 20);

    // Live f.log rows: [22s, 25s) includes seq 22 (time == since_ns) and excludes seq 25 (time == until_ns).
    try b.expectLines(
        "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50,\"filter\":{\"since_ns\":22000000000,\"until_ns\":25000000000}}}",
        "rows",
        &.{ 24, 23, 22 },
    );

    // Disk-fetched disk.extra rows: [5s, 8s) includes seq 5 and excludes seq 8 (time == until_ns).
    try b.show("{\"computer\":1,\"record\":{\"since_ns\":5000000000,\"until_ns\":8000000000}}");
    try b.expectLines(
        "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50,\"filter\":{\"since_ns\":5000000000,\"until_ns\":8000000000}}}",
        "rows",
        &.{ 7, 6, 5 },
    );

    // until_ns == null permits std.math.maxInt(i64); explicit until_ns == maxInt(i64) excludes it.
    try b.expectLines(
        "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50,\"filter\":{\"since_ns\":9223372036854775807}}}",
        "rows",
        &.{30},
    );
    try b.expectLines(
        "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50,\"filter\":{\"since_ns\":9223372036854775807,\"until_ns\":9223372036854775807}}}",
        "rows",
        &.{},
    );
}

test "record_rows refuses filter.search longer than RecordSearchText.capacity as Damaged" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();

    const max_search: [api.RecordSearchText.capacity]u8 = @splat('a');
    const over_search: [api.RecordSearchText.capacity + 1]u8 = @splat('a');
    const ok_q = try std.fmt.allocPrint(gpa, "{{\"kind\":\"record_rows\",\"data\":{{\"computer\":1,\"count\":10,\"filter\":{{\"search\":\"{s}\"}}}}}}", .{&max_search});
    defer gpa.free(ok_q);
    const bad_q = try std.fmt.allocPrint(gpa, "{{\"kind\":\"record_rows\",\"data\":{{\"computer\":1,\"count\":10,\"filter\":{{\"search\":\"{s}\"}}}}}}", .{&over_search});
    defer gpa.free(bad_q);

    try b.expectLines(ok_q, "rows", &.{});
    var len: usize = 0;
    try testing.expectError(error.Damaged, presenter_read.answer(b.p, bad_q, &.{}, &len));
    try testing.expectEqual(@backingInt(Code.invalid_argument), b.p.read(bad_q, &.{}, &len));
}

/// Allocator wrapper that records when a watched secret buffer is freed and checks it holds no plaintext key.
const FreeWatchAllocator = struct {
    backing: std.mem.Allocator,
    mu: sys.Mutex = .{},
    watched_ptr: ?[*]const u8 = null,
    watched_len: usize = 0,
    freed: bool = false,
    saw_plaintext_on_free: bool = false,

    fn allocator(w: *FreeWatchAllocator) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = freeOne } };
    }

    fn watch(w: *FreeWatchAllocator, slice: []const u8) void {
        w.mu.lock();
        defer w.mu.unlock();
        w.watched_ptr = slice.ptr;
        w.watched_len = slice.len;
        w.freed = false;
        w.saw_plaintext_on_free = false;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *FreeWatchAllocator = @ptrCast(@alignCast(ctx));
        return w.backing.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const w: *FreeWatchAllocator = @ptrCast(@alignCast(ctx));
        return w.backing.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const w: *FreeWatchAllocator = @ptrCast(@alignCast(ctx));
        return w.backing.rawRemap(memory, alignment, new_len, ra);
    }

    fn freeOne(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const w: *FreeWatchAllocator = @ptrCast(@alignCast(ctx));
        {
            w.mu.lock();
            defer w.mu.unlock();
            if (w.watched_ptr) |ptr| if (memory.ptr == ptr and memory.len == w.watched_len) {
                w.freed = true;
                if (std.mem.indexOf(u8, memory, "the-key") != null) w.saw_plaintext_on_free = true;
                w.watched_ptr = null;
                w.watched_len = 0;
            };
        }
        w.backing.rawFree(memory, alignment, ra);
    }
};

/// Connector serving independent simulated engines for a two-host presenter test.
const TwoSims = struct {
    sims: [2]*Sim,

    fn make(ctx: ?*anyopaque, _: std.mem.Allocator, config: *const presenter_host.Config) error{OutOfMemory}!?presenter_engine.Engine {
        const pair: *TwoSims = @ptrCast(@alignCast(ctx.?));
        const idx: usize = if (config.name) |name| (if (std.mem.eql(u8, name, "h1")) 1 else 0) else 0;
        return .{ .ctx = pair.sims[idx], .vtable = &Sim.vtable };
    }
};

fn readPresenterJson(p: *Presenter, query: []const u8) ![]u8 {
    var len: usize = 0;
    const probe = p.read(query, &.{}, &len);
    switch (probe) {
        @backingInt(Code.buffer_too_small) => {},
        else => return error.NotRead,
    }
    const out = try gpa.alloc(u8, len);
    errdefer gpa.free(out);
    try testing.expectEqual(0, p.read(query, out, &len));
    try testing.expectEqual(out.len, len);
    return out;
}

fn findJob(p: *Presenter, id: u64) ?*presenter.Job {
    for (p.jobs.items) |j| if (j.id == id) return j;
    return null;
}

test "ended preview_key job is wiped on H1->H2 rebuild and never served under H2" {
    var watch: FreeWatchAllocator = .{ .backing = gpa };
    const alloc = watch.allocator();
    const s0: *Sim = try .create();
    defer s0.destroy();
    const s1: *Sim = try .create();
    defer s1.destroy();
    var pair: TwoSims = .{ .sims = .{ s0, s1 } };
    const p = try Presenter.open(alloc, "{\"hosts\":[{\"name\":\"h0\"},{\"name\":\"h1\"}]}", .{
        .has_workers = false,
        .clock = .{ .ctx = s0, .read = Sim.now },
        .connector = .{ .ctx = &pair, .make = TwoSims.make },
    });
    defer _ = p.close(.detach, 0);

    const h0 = p.hosts.items[0];
    const h1 = p.hosts.items[1];
    for (0..2_000) |_| if (h0.step() > 0) break;
    for (0..2_000) |_| if (h1.step() > 0) break;
    try testing.expectEqual(1, @backingInt(h0.shown.?.history));
    try testing.expectEqual(1, @backingInt(h1.shown.?.history));

    var id0: u64 = 0;
    var id1: u64 = 0;
    try testing.expectEqual(0, p.act("{\"host\":0," ++ first_history ++ key_of_port, &.{}, &id0));
    try testing.expectEqual(0, p.act("{\"host\":1," ++ first_history ++ key_of_port, &.{}, &id1));
    for (0..2_000) |_| if (h0.step() > 0) break;
    for (0..2_000) |_| if (h1.step() > 0) break;

    const job0 = findJob(p, id0).?;
    const job1 = findJob(p, id1).?;
    try testing.expectEqual(.ended, job0.state);
    try testing.expectEqual(0, job0.code);
    try testing.expect(std.mem.indexOf(u8, job0.result, "the-key") != null);
    try testing.expectEqual(.ended, job1.state);
    try testing.expectEqual(0, job1.code);

    // Watch the H1 preview key allocation of host 0 before host 0 rebuilds H1 -> H2.
    watch.watch(job0.result);
    const jobs_before = p.versions.jobs;
    s0.rebuild();
    // Even on the first step that notices history_changed (before H2 connects), the H1 key is wiped.
    _ = h0.step();
    try testing.expectEqual(.resyncing, h0.phase);
    try testing.expectEqual(.history_changed, h0.reason);
    try testing.expectEqual(0, job0.result.len);
    try testing.expectEqual(@backingInt(Code.history_changed), job0.code);
    try testing.expect(watch.freed);
    try testing.expect(!watch.saw_plaintext_on_free);
    try testing.expect(p.versions.jobs > jobs_before);

    // Finish reconnecting host 0 onto H2; id0 stays wiped with history_changed.
    for (0..2_000) |_| if (h0.step() > 0) break;
    try testing.expectEqual(2, @backingInt(h0.shown.?.history));
    try testing.expectEqual(0, job0.result.len);
    try testing.expectEqual(@backingInt(Code.history_changed), job0.code);

    // actionsOf and job_result must report history_changed and zero plaintext key bytes for id0.
    var code_buf: [32]u8 = undefined;
    const expected_code = try std.fmt.bufPrint(&code_buf, "\"code\":{d}", .{@backingInt(Code.history_changed)});
    const actions0 = try readPresenterJson(p, "{\"kind\":\"actions\",\"data\":{\"host\":0}}");
    defer gpa.free(actions0);
    try testing.expect(std.mem.indexOf(u8, actions0, expected_code) != null);

    var q_buf: [64]u8 = undefined;
    const q0 = try std.fmt.bufPrint(&q_buf, "{{\"kind\":\"job_result\",\"data\":{{\"id\":{d}}}}}", .{id0});
    const res0 = try readPresenterJson(p, q0);
    defer gpa.free(res0);
    try testing.expect(std.mem.indexOf(u8, res0, expected_code) != null);
    try testing.expect(std.mem.indexOf(u8, res0, "the-key") == null);
    try testing.expect(std.mem.indexOf(u8, res0, "\"result\"") == null);

    // Host 1 was not rebuilt: its H1 preview key stays valid and readable.
    const q1 = try std.fmt.bufPrint(&q_buf, "{{\"kind\":\"job_result\",\"data\":{{\"id\":{d}}}}}", .{id1});
    const res1 = try readPresenterJson(p, q1);
    defer gpa.free(res1);
    try testing.expect(std.mem.indexOf(u8, res1, "\"code\":0") != null);
    try testing.expect(std.mem.indexOf(u8, res1, "\"data\":\"the-key\"") != null);

    // A fresh preview_key job requested on host 0 under H2 succeeds normally, and forgetHistory also wipes
    // when a host rebuilds while disconnected (connecting directly onto H3 without replace(.history_changed)).
    var id_h2: u64 = 0;
    try testing.expectEqual(0, p.act("{\"host\":0,\"history\":\"00000000000000000000000000000002\"," ++ key_of_port, &.{}, &id_h2));
    for (0..2_000) |_| if (h0.step() > 0) break;
    const job_h2 = findJob(p, id_h2).?;
    try testing.expectEqual(0, job_h2.code);
    watch.watch(job_h2.result);
    s0.is_up = false;
    _ = h0.step();
    try testing.expectEqual(.disconnected, h0.phase);
    // Still same history on temporary disconnect: key stays readable until history actually changes.
    try testing.expect(!watch.freed);
    s0.rebuild();
    s0.is_up = true;
    s0.ms += 10_000;
    for (0..2_000) |_| if (h0.step() > 0) break;
    try testing.expectEqual(3, @backingInt(h0.shown.?.history));
    try testing.expectEqual(0, job_h2.result.len);
    try testing.expectEqual(@backingInt(Code.history_changed), job_h2.code);
    try testing.expect(watch.freed);
    try testing.expect(!watch.saw_plaintext_on_free);

    // In-flight preview_key job finishing via endJob after host history moved H3 -> H4 wipes immediately.
    var id_race: u64 = 0;
    try testing.expectEqual(0, p.act("{\"host\":0,\"history\":\"00000000000000000000000000000003\"," ++ key_of_port, &.{}, &id_race));
    p.mu.lock();
    const job_race = h0.jobs.orderedRemove(0);
    job_race.state = .under_way;
    p.mu.unlock();
    s0.rebuild();
    for (0..2_000) |_| if (h0.step() > 0) break;
    try testing.expectEqual(4, @backingInt(h0.shown.?.history));
    const late_key = try alloc.dupe(u8, "{\"v\":10,\"kind\":\"key\",\"data\":\"the-key\"}");
    watch.watch(late_key);
    p.endJob(job_race, 0, late_key, false);
    try testing.expectEqual(0, job_race.result.len);
    try testing.expectEqual(@backingInt(Code.history_changed), job_race.code);
    try testing.expect(watch.freed);
    try testing.expect(!watch.saw_plaintext_on_free);
}

test "ended preview_key job is wiped on unfollow_host and in-flight endJob wipes on stopping" {
    var watch: FreeWatchAllocator = .{ .backing = gpa };
    const alloc = watch.allocator();
    const s0: *Sim = try .create();
    defer s0.destroy();
    const s1: *Sim = try .create();
    defer s1.destroy();
    try s0.addComputer(1, .stopped, null);
    try s1.addComputer(1, .stopped, null);
    var pair: TwoSims = .{ .sims = .{ s0, s1 } };
    const p = try Presenter.open(alloc, "{\"hosts\":[{\"name\":\"h0\"},{\"name\":\"h1\"}]}", .{
        .has_workers = true,
        .connector = .{ .ctx = &pair, .make = TwoSims.make },
    });
    defer _ = p.close(.detach, 0);

    const h0 = p.hosts.items[0];
    const h1 = p.hosts.items[1];
    for (0..5_000) |_| {
        p.mu.lock();
        const ready = h0.isLive() and h1.isLive() and h0.records.count() > 0 and h1.records.count() > 0;
        p.mu.unlock();
        if (ready) break;
        sys.sleepMs(1);
    } else return error.NeverLive;

    var id0: u64 = 0;
    var id1: u64 = 0;
    try testing.expectEqual(0, p.act("{\"host\":0," ++ first_history ++ key_of_port, &.{}, &id0));
    try testing.expectEqual(0, p.act("{\"host\":1," ++ first_history ++ key_of_port, &.{}, &id1));
    for (0..5_000) |_| {
        p.mu.lock();
        const j0 = findJob(p, id0);
        const j1 = findJob(p, id1);
        const done = j0 != null and j1 != null and j0.?.state == .ended and j1.?.state == .ended;
        p.mu.unlock();
        if (done) break;
        sys.sleepMs(1);
    } else return error.NeverEnded;

    var jobs_before: u64 = 0;
    {
        p.mu.lock();
        defer p.mu.unlock();
        const j0 = findJob(p, id0).?;
        try testing.expectEqual(0, j0.code);
        try testing.expect(std.mem.indexOf(u8, j0.result, "the-key") != null);
        watch.watch(j0.result);
        jobs_before = p.versions.jobs;
    }

    var ignored: u64 = 0;
    try testing.expectEqual(0, p.act("{\"host\":0,\"do\":{\"kind\":\"unfollow_host\"}}", &.{}, &ignored));
    for (0..5_000) |_| {
        p.mu.lock();
        const torn_down = h0.records.count() == 0 and h0.phase == .disconnected;
        p.mu.unlock();
        if (torn_down) break;
        sys.sleepMs(1);
    } else return error.NeverTornDown;

    {
        p.mu.lock();
        defer p.mu.unlock();
        const j0 = findJob(p, id0).?;
        try testing.expectEqual(0, j0.result.len);
        try testing.expectEqual(@backingInt(Code.handle_closed), j0.code);
        try testing.expect(watch.freed);
        try testing.expect(!watch.saw_plaintext_on_free);
        try testing.expect(p.versions.jobs > jobs_before);
    }

    var code_buf: [32]u8 = undefined;
    const expected_code = try std.fmt.bufPrint(&code_buf, "\"code\":{d}", .{@backingInt(Code.handle_closed)});
    var q_buf: [64]u8 = undefined;
    const q0 = try std.fmt.bufPrint(&q_buf, "{{\"kind\":\"job_result\",\"data\":{{\"id\":{d}}}}}", .{id0});
    const res0 = try readPresenterJson(p, q0);
    defer gpa.free(res0);
    try testing.expect(std.mem.indexOf(u8, res0, expected_code) != null);
    try testing.expect(std.mem.indexOf(u8, res0, "the-key") == null);
    try testing.expect(std.mem.indexOf(u8, res0, "\"result\"") == null);

    // Host 1 remains followed: its preview key is untouched and readable.
    const q1 = try std.fmt.bufPrint(&q_buf, "{{\"kind\":\"job_result\",\"data\":{{\"id\":{d}}}}}", .{id1});
    const res1 = try readPresenterJson(p, q1);
    defer gpa.free(res1);
    try testing.expect(std.mem.indexOf(u8, res1, "\"code\":0") != null);
    try testing.expect(std.mem.indexOf(u8, res1, "\"data\":\"the-key\"") != null);

    // In-flight preview_key finishing via endJob after unfollow_host set is_stopping must wipe immediately.
    const s_race: *Sim = try .create();
    defer s_race.destroy();
    const p_race = try s_race.openAt(alloc, "{\"hosts\":[{}]}", .{ .has_workers = false, .clock = .{ .ctx = s_race, .read = Sim.now } });
    defer _ = p_race.close(.detach, 0);
    const h_race = p_race.hosts.items[0];
    for (0..2_000) |_| if (h_race.step() > 0) break;
    var id_race: u64 = 0;
    try testing.expectEqual(0, p_race.act("{" ++ first_history ++ key_of_port, &.{}, &id_race));
    p_race.mu.lock();
    const job_race = h_race.jobs.orderedRemove(0);
    job_race.state = .under_way;
    p_race.mu.unlock();
    try testing.expectEqual(0, p_race.act("{\"do\":{\"kind\":\"unfollow_host\"}}", &.{}, &ignored));
    const late_key = try alloc.dupe(u8, "{\"v\":10,\"kind\":\"key\",\"data\":\"the-key\"}");
    watch.watch(late_key);
    p_race.endJob(job_race, 0, late_key, false);
    try testing.expectEqual(0, job_race.result.len);
    try testing.expectEqual(@backingInt(Code.handle_closed), job_race.code);
    try testing.expect(watch.freed);
    try testing.expect(!watch.saw_plaintext_on_free);
}

test "unfollow_host drains accepted and unknown_outcome actions and settles running sequences" {
    // Part A: action reaches .accepted inside a 2-step Sequence, then unfollow_host exits Host.work.
    {
        const s: *Sim = try .create();
        defer s.destroy();
        try s.addComputer(1, .stopped, null);
        s.ends_at_once = false;
        const p = try s.open(gpa, true);
        defer _ = p.close(.detach, 0);
        const h = p.hosts.items[0];

        for (0..5_000) |_| {
            p.mu.lock();
            const ready = h.isLive() and h.records.count() == 2;
            p.mu.unlock();
            if (ready) break;
            sys.sleepMs(1);
        } else return error.NeverLive;

        var seq_id: u64 = 0;
        try testing.expectEqual(0, p.act("{\"do\":{\"kind\":\"sequence\",\"data\":[" ++ start_one ++ "," ++ set_closed ++ "]}}", &.{}, &seq_id));
        for (0..5_000) |_| {
            p.mu.lock();
            const is_accepted = h.actions.under_way.items.len == 1 and switch (h.actions.under_way.items[0].phase) {
                .accepted => true,
                .sending, .unknown_outcome => false,
            };
            p.mu.unlock();
            if (is_accepted) break;
            sys.sleepMs(1);
        } else return error.NeverAccepted;

        p.mu.lock();
        const actions_before = p.versions.actions;
        p.mu.unlock();

        var ignored: u64 = 0;
        try testing.expectEqual(0, p.act("{\"do\":{\"kind\":\"unfollow_host\"}}", &.{}, &ignored));
        for (0..5_000) |_| {
            p.mu.lock();
            const exited = h.records.count() == 0 and h.phase == .disconnected;
            p.mu.unlock();
            if (exited) break;
            sys.sleepMs(1);
        } else return error.NeverExited;

        {
            p.mu.lock();
            defer p.mu.unlock();
            try testing.expectEqual(0, h.actions.under_way.items.len);
            try testing.expectEqual(1, h.actions.ended.items.len);
            try testing.expectEqual(.unknown, h.actions.ended.items[0].end.?);
            try testing.expectEqual(1, h.actions.sequences.items.len);
            try testing.expectEqual(seq_id, h.actions.sequences.items[0].id);
            try testing.expectEqual(.stopped, h.actions.sequences.items[0].state);
            try testing.expectEqual(0, h.actions.sequences.items[0].rest.items.len);
            try testing.expect(p.versions.actions > actions_before);
        }

        const out = try readPresenterJson(p, "{\"kind\":\"actions\",\"data\":{\"host\":0}}");
        defer gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "\"under_way\":[]") != null);
        try testing.expect(std.mem.indexOf(u8, out, "\"end\":\"unknown\"") != null);
        try testing.expect(std.mem.indexOf(u8, out, "\"state\":\"stopped\"") != null);
    }

    // Part B: action reaches .unknown_outcome while disconnected, then unfollow_host exits Host.work.
    {
        const s: *Sim = try .create();
        defer s.destroy();
        try s.addComputer(1, .stopped, null);
        const p = try s.open(gpa, true);
        defer _ = p.close(.detach, 0);
        const h = p.hosts.items[0];

        for (0..5_000) |_| {
            p.mu.lock();
            const ready = h.isLive() and h.records.count() == 2;
            p.mu.unlock();
            if (ready) break;
            sys.sleepMs(1);
        } else return error.NeverLive;

        s.mu.lock();
        try s.call_errors.append(s.arena(), error.OutcomeUnknown);
        s.drop_after_call = true;
        s.mu.unlock();

        var act_id: u64 = 0;
        try testing.expectEqual(0, p.act("{\"do\":{\"kind\":\"call\",\"data\":" ++ set_closed ++ "}}", &.{}, &act_id));
        for (0..5_000) |_| {
            p.mu.lock();
            const is_unknown = h.phase == .disconnected and h.actions.under_way.items.len == 1 and switch (h.actions.under_way.items[0].phase) {
                .unknown_outcome => true,
                .sending, .accepted => false,
            };
            p.mu.unlock();
            if (is_unknown) break;
            sys.sleepMs(1);
        } else return error.NeverUnknownOutcome;

        var ignored: u64 = 0;
        try testing.expectEqual(0, p.act("{\"do\":{\"kind\":\"unfollow_host\"}}", &.{}, &ignored));
        for (0..5_000) |_| {
            p.mu.lock();
            const exited = h.records.count() == 0;
            p.mu.unlock();
            if (exited) break;
            sys.sleepMs(1);
        } else return error.NeverExited;

        p.mu.lock();
        defer p.mu.unlock();
        try testing.expectEqual(0, h.actions.under_way.items.len);
        try testing.expectEqual(1, h.actions.ended.items.len);
        try testing.expectEqual(act_id, h.actions.ended.items[0].id);
        try testing.expectEqual(.unknown, h.actions.ended.items[0].end.?);
    }
}

test "unfollow_host prevents Host.step and carryOut from sending queued actions or jobs" {
    const b: Bench = try .open();
    defer b.close();
    try b.s.addComputer(1, .stopped, null);
    try b.settle();

    const act_id = try b.call(set_closed);
    const job_code, const job_id = b.act("{" ++ first_history ++ key_of_port);
    try testing.expectEqual(0, job_code);
    try testing.expectEqual(0, b.act("{\"do\":{\"kind\":\"unfollow_host\"}}")[0]);

    // Neither step() nor carryOut() may dispatch queued actions/jobs after is_stopping is set.
    try testing.expect(!try b.h.carryOut(.{ .ms = b.s.ms, .ns = b.s.ms * std.time.ns_per_ms }));
    _ = b.h.step();
    try testing.expectEqual(0, b.s.count("call"));
    try testing.expectEqual(0, b.s.count("preview key"));
    try testing.expectEqual(1, b.h.actions.under_way.items.len);
    try testing.expectEqual(act_id, b.h.actions.under_way.items[0].id);
    try testing.expectEqual(.sending, b.h.actions.under_way.items[0].phase);
    try testing.expectEqual(.queued, b.job(job_id).state);
}
