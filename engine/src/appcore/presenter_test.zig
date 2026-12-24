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
    /// The records that are damaged, and the reads that meet it.
    damaged: std.ArrayList(u64) = .empty,
    read_errors: std.ArrayList(struct { tag: ask.Ask.Tag, code: api.ErrorCode }) = .empty,
    next_read_error: ?presenter_engine.Error = null,
    is_stopped: bool = false,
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
        const record = try s.records.getOrPut(s.arena(), computer);
        if (!record.found_existing) record.value_ptr.* = .empty;
        const seq = record.value_ptr.items.len + 1;
        const scope = if (computer == 0) "engine" else try std.fmt.allocPrint(s.arena(), "c{d}", .{computer});
        var time: [30]u8 = undefined;
        try record.value_ptr.append(s.arena(), try std.fmt.allocPrint(s.arena(), "{{\"v\":1,\"seq\":{d},\"prev\":\"{s}\",\"time\":\"{s}\",\"computer\":\"{s}\",\"source\":{{\"engine_event\":{d},\"history\":\"{x:0>32}\"}},\"is\":\"fact\",\"kind\":\"{s}\",\"computer_id\":{d}{s}}}", .{
            seq, &@as([64]u8, @splat('0')), io.json.rfc3339(&time, @intCast(seq * second)), scope, seq, @as(u128, @backingInt(s.truth.history)), kind, computer, rest,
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
        if (c.* == .secrets and c.secrets == .add) s.secrets_seen.append(s.arena(), s.arena().dupe(u8, c.secrets.add.value.slice()) catch @panic("no memory")) catch @panic("no memory");
        const lost = s.call_errors.pop();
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
        if (s.accepted == .unchanged) s.accepted = .{ .op = op };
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
                    const lines = if (s.records.get(id)) |of_it| of_it.items else &.{};
                    const from: usize = @intCast(@min(q.after_seq orelse 0, lines.len));
                    const to = @min(lines.len, from + @min(s.page_lines, q.limit.?));
                    s.reply.* = .{ .record_query = undefined };
                    const page = &s.reply.record_query;
                    page.next_seq = if (to < lines.len) to else null;
                    page.lines.len = 0;
                    for (lines[from..to]) |line| {
                        @memcpy(page.lines.bytes[page.lines.len..][0..line.len], line);
                        page.lines.bytes[page.lines.len + line.len] = '\n';
                        page.lines.len += @intCast(line.len + 1);
                    }
                },
                .verify => |q| {
                    const id = if (q.computer) |x| raw(x) else 0;
                    s.note("verify {d}", .{id});
                    const is_bad = std.mem.indexOfScalar(u64, s.damaged.items, id) != null;
                    s.answer("record_verify", .{ .ok = !is_bad, .checked_lines = 9, .first_bad_seq = if (is_bad) 4 else null });
                },
                .opinions => s.answer("record_opinions", .{ .lines = .{}, .next_seq = null }),
                .browse => |*q| s.browse(q),
                .head => s.answer("refused", .not_supported_in_mvp),
            },
            .checkpoints => |*r| {
                const tag: ask.Ask.Tag = if (r.* == .diff) .diff else .checkpoints;
                for (s.read_errors.items) |x| if (x.tag == tag) {
                    s.answer("refused", x.code);
                    return .{ .reply = s.reply };
                };
                s.note("read {t}", .{tag});
                if (r.* == .diff) s.answer("checkpoints_diff", .{ .rows = .{}, .next = null }) else s.answer("checkpoints_list", .{ .rows = .{}, .next = null });
            },
            .network => {
                s.note("read hosts", .{});
                s.answer("network_list_hosts", .{ .allowed = .{}, .read = .{}, .seen = .{}, .denied = .{} });
            },
            .ports => s.answer("ports_preview_key", .{ .key = api.PreviewKeyText.init("the-key") catch return error.OutOfMemory }),
            else => s.answer("refused", .not_supported_in_mvp),
        }
        return .{ .reply = s.reply };
    }

    /// Replies the newest lines before the one asked before, five at most, that hold what is searched.
    fn browse(s: *Sim, q: *const api.RecordBrowse) void {
        const lines = s.records.get(raw(q.computer.?)).?.items;
        s.note("browse {d} before {d}", .{ q.limit.?, q.before_seq orelse 0 });
        s.reply.* = .{ .record_browse = undefined };
        const page = &s.reply.record_browse;
        page.lines.len = 0;
        page.total_lines = lines.len;
        page.report_count = 0;
        const before: usize = @intCast(@min(q.before_seq orelse lines.len + 1, lines.len + 1) - 1);
        const from = if (q.limit.? == 0) before else before -| 5;
        page.next_before_seq = if (from > 0 and q.limit.? > 0) from + 1 else null;
        for (lines[from..before]) |line| {
            if (q.search) |*text| if (std.mem.indexOf(u8, line, text.slice()) == null) continue;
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
        for (s.truth.computers.constSlice()) |*c| if (c.state != .stopped) return .computer_running;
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
        return .{ .ctx = ctx.?, .vtable = &vtable };
    }

    fn now(ctx: ?*anyopaque) error{ClockFailed}!presenter.Now {
        const s = of(ctx.?);
        return .{ .ms = s.ms, .ns = s.ms * std.time.ns_per_ms };
    }

    fn open(s: *Sim, allocator: std.mem.Allocator, has_workers: bool) !*Presenter {
        return .open(allocator, "{\"hosts\":[{}]}", .{ .connector = .{ .ctx = s, .make = make }, .clock = if (has_workers) .{} else .{ .ctx = s, .read = now }, .has_workers = has_workers });
    }
};

/// A presenter of one simulated engine, whose steps the test takes.
const Bench = struct {
    s: *Sim,
    p: *Presenter,
    h: *presenter_host.Host,

    fn open() !Bench {
        const s: *Sim = try .create();
        errdefer s.destroy();
        const p = try s.open(gpa, false);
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

    fn show(b: *const Bench, text: []const u8) !void {
        try b.p.show(text);
        try b.settle();
    }

    /// The answer to `query`, in memory the test frees.
    fn read(b: *const Bench, query: []const u8) ![]u8 {
        var len: usize = 0;
        const code = b.p.read(query, &.{}, &len);
        if (code != @backingInt(Code.buffer_too_small)) return error.NotRead;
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
    // As if the log held the last ten alone.
    const log = &b.h.records.get(1).?.feed.log;
    for (log.entries.list.items[0..20]) |*e| gpa.free(e.text);
    log.entries.list.replaceRangeAssumeCapacity(0, 20, &.{});
    log.facts_left_out = .{ .first = 1, .last = 20, .from_ns = 0, .to_ns = 20 * second };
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
    try b.expectRead("{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"count\":50}}", "\"searched_all\":true");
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
fn followedWhole(allocator: std.mem.Allocator) !void {
    const s: *Sim = try .create();
    defer s.destroy();
    try s.addComputer(1, .stopped, null);
    try s.addComputer(2, .stopped, .{ 1, 11 });
    try s.addLine(0, "secret_added", ",\"secret\":7,\"name\":\"KEY\"");
    try s.read_errors.append(s.arena(), .{ .tag = .diff, .code = .log_damaged });
    try s.damaged.append(s.arena(), 1);
    const p = s.open(allocator, false) catch |err| return if (err == error.OutOfMemory) {} else err;
    defer _ = p.close(.detach, 0);
    const h = p.hosts.items[0];
    const texts = [_][]const u8{
        "{\"do\":{\"kind\":\"call\",\"data\":" ++ set_closed ++ "}}",
        "{\"do\":{\"kind\":\"sequence\",\"data\":[" ++ start_one ++ "," ++ set_open ++ "]}}",
        "{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"secrets\",\"data\":{\"kind\":\"add\",\"data\":{\"name\":\"KEY\",\"allowed_hosts\":[]}}}}}",
        "{\"do\":{\"kind\":\"preview_key\",\"data\":{\"port\":3}}}",
    };
    var asked: usize = 0;
    for (0..400) |i| {
        if (h.step() > 0) s.ms += 300;
        if (i == 4) p.show("{\"computer\":2,\"lens\":\"diff\",\"scope\":{\"from\":1,\"to\":2},\"docks\":[{\"kind\":\"secrets\"}]}") catch |err| if (err != error.OutOfMemory) return err;
        if (i > 20 and asked < texts.len and h.isLive()) {
            var id: u64 = 0;
            var secret = "TOPSECRET".*;
            const code = p.act(texts[asked], if (asked == 2) &secret else &.{}, &id);
            if (code != 0 and code != @backingInt(Code.out_of_memory)) return error.Refused;
            asked += 1;
        }
    }
    const last = "{\"computer\":2}";
    p.show(last) catch |err| if (err == error.OutOfMemory) try p.show(last) else return err;
    for (0..200) |_| if (h.step() > 0) {
        s.ms += 300;
    };
    try testing.expect(h.isLive());
    try testing.expectEqual(s.truth.seq, h.shown.?.seq);
    try testing.expectEqual(0, h.actions.under_way.items.len);
    try testing.expectEqual(1, (try p.meta(0, 1)).lines);
    try testing.expectEqual(1, (try p.meta(0, 2)).lines);
    try testing.expect(h.history.rows.len > 0);
    for (p.jobs.items) |job| try testing.expect(job.state == .ended);
    try testing.expect(!h.is_calling);
}

test "whatever allocation fails, a presenter goes on, and ends with all of it" {
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: FailsOnce = .{ .fail_at = at };
        followedWhole(failing.allocator()) catch |err| {
            std.debug.print("allocation {d} failed alone: {t}\n", .{ at, err });
            return err;
        };
        try testing.expectEqual(0, failing.live);
        if (failing.at <= at) break;
    }
    try testing.expect(at > 100);
}
