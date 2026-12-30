//! Bugs that are known and not fixed yet, each held by a test that reproduces it.
//!
//! `expectStillBroken` passes while the bug is there and fails with `error.QuarantineExpired` once
//! it is not: whoever fixes one then takes its reproducer out of here and its entry out of
//! `tools/ci/known-red.json`, which names who that is and the wave it is due in, and puts a test of
//! the right behaviour beside the code.
//!
//! A reproducer answers whether the bug is still there. What it cannot set up or make sense of is an
//! error, never an answer, so that a reproducer that stopped working is not taken for a bug that is
//! still there, nor for one that is gone.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const client = @import("client");
const support = @import("support");
const appcore = @import("appcore");
const adapters = @import("helper_adapters");
const daemon = @import("helper_daemon");
const runner = @import("helper_runner");
const boundary = @import("boundary");
const storage = @import("storage");

const api = engine.api;
const Projection = engine.core.projection.Projection;
const presenter = appcore.presenter;
const presenter_engine = appcore.presenter_engine;
const relay = boundary.relay;
const net = boundary.net;
const sys = io.sys;
const c = std.c;
const testing = std.testing;
const gpa = testing.allocator;

/// Whether the bug is still there.
const Reproducer = *const fn () anyerror!bool;

/// Each bug of `tools/ci/known-red.json`, by its id there.
const reproducers = struct {
    pub const B2: Reproducer = secretOnTheHeap;
    pub const B5: Reproducer = rowsReadUnderTheLock;
    pub const B6: Reproducer = changeClearedByTheFirstReader;
    pub const unread_host: Reproducer = unreadHostWidens;
};

const Quarantined = struct {
    id: []const u8,
    bug: []const u8,
    /// The files the bug is in, from the root of the repository.
    at: []const []const u8,
    owner: []const u8,
    removal_wave: []const u8,
};

const quarantine_text = @embedFile("known_red_list");

fn quarantine() !std.json.Parsed([]const Quarantined) {
    return std.json.parseFromSlice([]const Quarantined, gpa, quarantine_text, .{});
}

/// Passes while `reproducer` finds the bug `id`, which `tools/ci/known-red.json` names.
fn expectStillBroken(id: []const u8, reproducer: Reproducer) !void {
    const list = try quarantine();
    defer list.deinit();
    for (list.value) |*q| {
        if (std.mem.eql(u8, q.id, id)) break;
    } else return error.NotQuarantined;
    if (!try reproducer()) return error.QuarantineExpired;
}

test "a quarantine ends once its bug is gone, holds no bug the list does not name, and takes no failure for an answer" {
    const Answer = struct {
        fn broken() anyerror!bool {
            return true;
        }
        fn fixed() anyerror!bool {
            return false;
        }
        fn failed() anyerror!bool {
            return error.NotSetUp;
        }
    };
    const list = try quarantine();
    defer list.deinit();
    if (list.value.len > 0) {
        const id = list.value[0].id;
        try expectStillBroken(id, Answer.broken);
        try testing.expectError(error.QuarantineExpired, expectStillBroken(id, Answer.fixed));
        try testing.expectError(error.NotSetUp, expectStillBroken(id, Answer.failed));
    }
    try testing.expectError(error.NotQuarantined, expectStillBroken("no-such-bug", Answer.broken));
}

test "known-red.json names each bug held here once, with who takes it out and when, and no other" {
    const list = try quarantine();
    defer list.deinit();
    const ids = @typeInfo(reproducers).@"struct".decl_names;
    for (list.value, 0..) |*q, i| {
        errdefer std.debug.print("{s}\n", .{q.id});
        for (list.value[0..i]) |*earlier| try testing.expect(!std.mem.eql(u8, earlier.id, q.id));
        const is_held = inline for (ids) |id| {
            if (std.mem.eql(u8, id, q.id)) break true;
        } else false;
        try testing.expect(is_held);
        try testing.expect(q.bug.len > 0 and q.at.len > 0 and q.owner.len > 0 and q.removal_wave.len > 0);
    }
    try testing.expectEqual(ids.len, list.value.len);
}

test "B2: a secret's value is copied to the general heap on its way to the engine" {
    try expectStillBroken("B2", reproducers.B2);
}

test "B5: a page far down a record reads every row above it under the lock" {
    try expectStillBroken("B5", reproducers.B5);
}

test "B6: the first view to ask what changed clears it for the next" {
    try expectStillBroken("B6", reproducers.B6);
}

test "unread_host: turning reading off lets through a model call that was refused, filed as a narrowing" {
    try expectStillBroken("unread_host", reproducers.unread_host);
}

// ---------------------------------------------------------------------------------------------
// The presenter
// ---------------------------------------------------------------------------------------------

/// An allocator that knows every block it gave and that was not freed, to look for bytes in them.
const Heap = struct {
    live: std.AutoHashMapUnmanaged(usize, usize) = .empty,

    fn deinit(h: *Heap) void {
        h.live.deinit(gpa);
    }

    fn allocator(h: *Heap) std.mem.Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// How many blocks hold `bytes`.
    fn count(h: *const Heap, bytes: []const u8) usize {
        var n: usize = 0;
        var blocks = h.live.iterator();
        while (blocks.next()) |b| {
            const block = @as([*]const u8, @ptrFromInt(b.key_ptr.*))[0..b.value_ptr.*];
            if (std.mem.find(u8, block, bytes) != null) n += 1;
        }
        return n;
    }

    fn of(ctx: *anyopaque) *Heap {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, from: usize) ?[*]u8 {
        const h = of(ctx);
        h.live.ensureUnusedCapacity(gpa, 1) catch return null;
        const block = gpa.rawAlloc(len, alignment, from) orelse return null;
        h.live.putAssumeCapacity(@intFromPtr(block), len);
        return block;
    }

    fn resize(ctx: *anyopaque, block: []u8, alignment: std.mem.Alignment, len: usize, from: usize) bool {
        if (!gpa.rawResize(block, alignment, len, from)) return false;
        of(ctx).live.getPtr(@intFromPtr(block.ptr)).?.* = len;
        return true;
    }

    fn remap(ctx: *anyopaque, block: []u8, alignment: std.mem.Alignment, len: usize, from: usize) ?[*]u8 {
        const h = of(ctx);
        h.live.ensureUnusedCapacity(gpa, 1) catch return null;
        const moved = gpa.rawRemap(block, alignment, len, from) orelse return null;
        _ = h.live.remove(@intFromPtr(block.ptr));
        h.live.putAssumeCapacity(@intFromPtr(moved), len);
        return moved;
    }

    fn free(ctx: *anyopaque, block: []u8, alignment: std.mem.Alignment, from: usize) void {
        _ = of(ctx).live.remove(@intFromPtr(block.ptr));
        gpa.rawFree(block, alignment, from);
    }
};

/// An engine with one computer, whose record holds `lines` lines, and a presenter of it whose steps
/// the test takes.
const Window = struct {
    truth: *Projection,
    reply: *api.ReadReply,
    accepted: api.Accepted = .unchanged,
    lines: u64,
    /// What a call that adds a secret is looked for in, as it reaches the engine.
    heap: ?*const Heap = null,
    /// The secrets the engine was given with the value `secret_value`, and how many blocks of `heap`
    /// held it then.
    secrets_taken: usize = 0,
    blocks_in_call: usize = 0,
    p: *presenter.Presenter,

    fn open(memory: std.mem.Allocator, lines: u64) !*Window {
        const w = try gpa.create(Window);
        errdefer gpa.destroy(w);
        w.* = .{ .truth = try gpa.create(Projection), .reply = undefined, .lines = lines, .p = undefined };
        errdefer gpa.destroy(w.truth);
        w.reply = try gpa.create(api.ReadReply);
        errdefer gpa.destroy(w.reply);
        w.truth.history = @fromBackingInt(1);
        w.truth.seq = @fromBackingInt(1);
        inline for (.{ "computers", "secrets", "attachments", "links", "ports", "operations", "rules", "ask_lines", "extensions", "listeners", "port_grants" }) |name| @field(w.truth, name).len = 0;
        try w.truth.apply(&.{ .seq = @fromBackingInt(2), .ends_input = true, .event = .{ .computer_added = .{
            .computer = @fromBackingInt(1),
            .name = try .init("main"),
            .state = .stopped,
            .network_mode = .limited,
            .parent_computer = null,
            .parent_checkpoint = null,
            .op = null,
        } } });
        w.p = try presenter.Presenter.open(memory, "{\"hosts\":[{}]}", .{
            .connector = .{ .ctx = w, .make = make },
            .clock = .{ .ctx = w, .read = now },
            .has_workers = false,
        });
        errdefer _ = w.p.close(.detach, 0);
        try w.settle();
        return w;
    }

    fn close(w: *Window) void {
        _ = w.p.close(.detach, 0);
        gpa.destroy(w.reply);
        gpa.destroy(w.truth);
        gpa.destroy(w);
    }

    /// Takes steps until there is nothing to do.
    fn settle(w: *Window) !void {
        for (0..2_000) |_| if (w.p.hosts.items[0].step() > 0) return;
        return error.NeverSettles;
    }

    fn of(ctx: ?*anyopaque) *Window {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn make(ctx: ?*anyopaque, _: std.mem.Allocator, _: *const appcore.presenter_host.Config) error{OutOfMemory}!?presenter_engine.Engine {
        return .{ .ctx = ctx.?, .vtable = &.{
            .connect = connect,
            .disconnect = nothing,
            .cancel = nothing,
            .destroy = nothing,
            .history = historyOf,
            .version = version,
            .view = view,
            .poll = poll,
            .applied = applied,
            .waitFd = waitFd,
            .call = call,
            .read = read,
            .stop = stop,
        } };
    }

    fn now(_: ?*anyopaque) error{ClockFailed}!presenter.Now {
        return .{ .ms = 0, .ns = 0 };
    }

    fn connect(_: *anyopaque) presenter_engine.Error!void {}

    fn nothing(_: *anyopaque) void {}

    fn historyOf(ctx: *anyopaque) api.HistoryId {
        return of(ctx).truth.history;
    }

    fn version(_: *anyopaque) u16 {
        return api.version;
    }

    fn view(ctx: *anyopaque) *const Projection {
        return of(ctx).truth;
    }

    fn poll(_: *anyopaque) presenter_engine.Error!presenter_engine.Update {
        return .none;
    }

    fn applied(_: *anyopaque) []const api.EventRecord {
        return &.{};
    }

    /// A descriptor to wait on that never says anything.
    fn waitFd(_: *anyopaque) ?sys.Fd {
        return -1;
    }

    fn stop(_: *anyopaque, _: bool, _: bool) presenter_engine.Error!?api.ErrorCode {
        return null;
    }

    fn call(ctx: *anyopaque, asked: *const api.MutationCall) presenter_engine.Error!presenter_engine.Called {
        const w = of(ctx);
        switch (asked.*) {
            .secrets => |*s| switch (s.*) {
                .add => |*a| if (std.mem.eql(u8, a.value.slice(), secret_value)) {
                    w.secrets_taken += 1;
                    if (w.heap) |h| w.blocks_in_call = h.count(secret_value);
                },
                .attach, .detach, .delete => {},
            },
            .computers, .network, .checkpoints, .links, .ports, .extensions => {},
        }
        return .{ .accepted = &w.accepted };
    }

    fn read(ctx: *anyopaque, asked: *const api.ReadCall) presenter_engine.Error!presenter_engine.Answer {
        const w = of(ctx);
        switch (asked.*) {
            .engine => {
                w.reply.* = .{ .engine_status = .{ .version = api.version, .history = w.truth.history, .event_seq = w.truth.seq, .recorder_acked_seq = w.truth.seq, .recorder_state = .running, .computers_count = 1 } };
                return .{ .reply = w.reply };
            },
            .record => |*r| switch (r.*) {
                .query => |*q| {
                    w.answerLines(if (q.computer == null) 0 else w.lines, q.after_seq orelse 0, q.limit.?);
                    return .{ .reply = w.reply };
                },
                else => {},
            },
            else => {},
        }
        w.reply.* = .{ .refused = .not_supported_in_mvp };
        return .{ .reply = w.reply };
    }

    /// The lines after `after` of a record of `total`, as many as one page holds.
    fn answerLines(w: *Window, total: u64, after: u64, limit: u32) void {
        w.reply.* = .{ .record_query = undefined };
        const page = &w.reply.record_query;
        page.lines.len = 0;
        var seq = after;
        while (seq < total and seq - after < limit) : (seq += 1) {
            var time: [30]u8 = undefined;
            const room = page.lines.bytes[page.lines.len..];
            const text = std.fmt.bufPrint(room, "{{\"v\":1,\"seq\":{d},\"prev\":\"{s}\",\"time\":\"{s}\",\"computer\":\"c1\",\"source\":{{\"engine_event\":{d},\"history\":\"{x:0>32}\"}},\"is\":\"fact\",\"kind\":\"computer_state\",\"computer_id\":1,\"state\":\"running\"}}\n", .{
                seq + 1, &@as([64]u8, @splat('0')), io.json.rfc3339(&time, @intCast((seq + 1) * std.time.ns_per_s)), seq + 1, @as(u128, 1),
            }) catch break;
            page.lines.len += @intCast(text.len);
        }
        page.next_seq = if (seq < total) seq else null;
    }
};

const secret_value = "sk-known-red-0123456789-abcdefghij";

/// Adds a secret from a window, and looks for its value in every block of the presenter's allocator:
/// while the call waits to be sent, and as the engine is given it. A secret belongs in memory of its
/// own, which no swap, dump or reuse of a freed block can show.
fn secretOnTheHeap() !bool {
    var heap: Heap = .{};
    defer heap.deinit();
    const w = try Window.open(heap.allocator(), 1);
    defer w.close();
    w.heap = &heap;
    if (heap.count(secret_value) != 0) return error.FoundBeforeItWasGiven;

    var given = secret_value.*;
    var id: u64 = 0;
    try testing.expectEqual(0, w.p.act("{\"do\":{\"kind\":\"call\",\"data\":{\"kind\":\"secrets\",\"data\":{\"kind\":\"add\",\"data\":{\"name\":\"KEY\",\"allowed_hosts\":[\"a.dev\"]}}}}}", &given, &id));
    const blocks_waiting = heap.count(secret_value);
    try w.settle();
    try testing.expectEqual(1, w.secrets_taken);
    // Once sent it is wiped: what was found was the value on its way, not a trace of the test's.
    try testing.expectEqual(0, heap.count(secret_value));
    return blocks_waiting > 0 or w.blocks_in_call > 0;
}

/// Counts the rows of a list that are read while a lock is held: the memory pages wholly inside the
/// list are closed, and each read of a closed one is counted and opens it.
const PageWatch = struct {
    var first: usize = 0;
    var size: usize = 0;
    var page_size: usize = 0;
    var mu: *sys.Mutex = undefined;
    var read_locked: usize = 0;
    var read_unlocked: usize = 0;
    var before: [signals.len]std.posix.Sigaction = undefined;

    /// Reading a closed page raises the first on Linux and the second on macOS.
    const signals = [_]std.posix.SIG{ .SEGV, .BUS };

    fn start(memory: []const u8, lock: *sys.Mutex) !void {
        page_size = std.heap.pageSize();
        first = std.mem.alignForward(usize, @intFromPtr(memory.ptr), page_size);
        size = std.mem.alignBackward(usize, @intFromPtr(memory.ptr) + memory.len, page_size) -| first;
        if (size == 0) return error.ListTooSmall;
        mu = lock;
        read_locked = 0;
        read_unlocked = 0;
        for (signals, &before) |sig, *old| std.posix.sigaction(sig, &.{ .handler = .{ .sigaction = opened }, .mask = std.posix.sigemptyset(), .flags = c.SA.SIGINFO }, old);
        errdefer restore();
        if (c.mprotect(@ptrFromInt(first), size, .{}) != 0) return error.NotClosed;
    }

    fn end() void {
        _ = c.mprotect(@ptrFromInt(first), size, .{ .READ = true, .WRITE = true });
        restore();
    }

    fn restore() void {
        for (signals, &before) |sig, *old| std.posix.sigaction(sig, old, null);
    }

    fn opened(_: std.posix.SIG, info: *const std.posix.siginfo_t, _: ?*anyopaque) callconv(.c) void {
        const at = @intFromPtr(switch (builtin.os.tag) {
            .linux => info.fields.sigfault.addr,
            else => info.addr,
        });
        // A fault of something else: it is met again, and ends the test as it would have.
        if (at < first or at - first >= size) return restore();
        if (mu.tryLock()) {
            mu.unlock();
            read_unlocked += 1;
        } else read_locked += 1;
        if (c.mprotect(@ptrFromInt(std.mem.alignBackward(usize, at, page_size)), page_size, .{ .READ = true, .WRITE = true }) != 0) restore();
    }
};

/// Shows the page of 100 rows that starts at rank 9,000 of a record of 10,300 lines, and counts the
/// rows held in the memory it reads under the presenter's lock. Finding the page and reading it
/// takes the page and 512 rows at most, or the lock is held longer the further down a person looks.
///
/// The count is of whole memory pages, each of many rows, so it says how many rows were read only as
/// long as they are read in runs, as a list is walked: two memory pages are let off for the ends.
fn rowsReadUnderTheLock() !bool {
    const total = 10_300;
    const rank = 9_000;
    const page = 100;
    const w = try Window.open(gpa, total);
    defer w.close();
    const entries = w.p.hosts.items[0].records.get(1).?.feed.log.entries.list.items;
    if (entries.len < rank + page) return error.RecordNotRead;

    const out = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(out);
    var len: usize = 0;
    const query = std.fmt.comptimePrint("{{\"kind\":\"record_rows\",\"data\":{{\"computer\":1,\"first\":{d},\"count\":{d}}}}}", .{ rank, page });
    const code = read: {
        try PageWatch.start(std.mem.sliceAsBytes(entries), &w.p.mu);
        defer PageWatch.end();
        break :read w.p.read(query, out, &len);
    };
    try testing.expectEqual(0, code);
    // The newest row is of rank 0, and the page asked for is the one that came.
    try testing.expect(std.mem.find(u8, out[0..len], std.fmt.comptimePrint("\"rows\":[{{\"seq\":{d},", .{total - rank})) != null);
    try testing.expect(PageWatch.read_locked + PageWatch.read_unlocked > 0);

    const rows_in_a_memory_page = PageWatch.page_size / @sizeOf(appcore.record_log.Entry);
    return PageWatch.read_locked * rows_in_a_memory_page > page + 512 + 2 * rows_in_a_memory_page;
}

/// Changes what a window shows once, and has two views ask what changed, one after the other.
fn changeClearedByTheFirstReader() !bool {
    const w = try Window.open(gpa, 1);
    defer w.close();
    _ = w.p.pollVersions();
    try testing.expectEqual(0, w.p.pollVersions().dirty_mask);

    try w.p.show("{\"computer\":1}");
    const first = w.p.pollVersions();
    const second = w.p.pollVersions();
    if (first.dirty_mask == 0) return error.NothingChanged;
    // Nothing else happened between the two.
    try testing.expectEqual(first.total, second.total);
    return second.dirty_mask & first.dirty_mask != first.dirty_mask;
}

// ---------------------------------------------------------------------------------------------
// The boundary
// ---------------------------------------------------------------------------------------------

/// A live engine with one limited computer, driven by the helper driver with no helper running: each
/// change of its policy is written to the computer's lease, which a helper reads whole.
const Bench = struct {
    tmp: support.TmpDir,
    base_buf: sys.PathBuf = undefined,
    driver: *drivers.HelperDriver,
    running: *support.Running,
    calls: *client.Client,
    computer: api.ComputerId,

    fn make(b: *Bench) !void {
        b.tmp = try support.TmpDir.make("known-red");
        errdefer b.tmp.remove();
        const image = try gpa.alloc(u8, 40 * storage.image.block_size);
        defer gpa.free(image);
        try storage.image.format(image, true);
        try sys.writeFileAtomic(b.tmp.path(), "base.raw", image);
        b.driver = try drivers.HelperDriver.init(gpa, .{
            .data_dir = b.tmp.path(),
            .helper_bin = "/usr/bin/false",
            .base_disk_path = try b.tmp.sub(&b.base_buf, "base.raw"),
            .start_timeout_ms = 2_000,
            .cmd_timeout_ms = 2_000,
            .poll_ms = 5,
            .workers = 2,
        });
        errdefer b.driver.deinit();
        b.running = try support.Running.start(gpa, .{ .data = b.tmp.path(), .driver = b.driver.driver(), .clock_interval_ms = 3_600_000 });
        errdefer b.running.stop(gpa) catch {};
        b.calls = try client.Client.open(gpa, b.tmp.path(), .{});
        errdefer b.calls.close();
        b.computer = (try b.accept(.{ .computers = .{ .setup = .{ .name = try .init("main"), .network_mode = .limited } } })).computer.computer;
    }

    fn deinit(b: *Bench) void {
        b.calls.close();
        b.running.stop(gpa) catch |err| std.debug.print("stop: {t}\n", .{err});
        b.driver.deinit();
        b.tmp.remove();
    }

    /// Makes a call the engine takes, and waits until every operation it started is done.
    fn accept(b: *Bench, asked: api.MutationCall) !api.Accepted {
        const reply = try b.calls.call(&asked);
        try support.waitIdle(b.tmp.path());
        return support.accepted(reply);
    }

    fn policy(b: *Bench) !daemon.lease.Policy {
        var name: [18]u8 = undefined;
        var buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&buf, "{s}/computers/{s}", .{ b.tmp.path(), daemon.lease.folderName(&name, @backingInt(b.computer)) });
        return (try daemon.lease.read(dir)).policy;
    }

    /// Ends the engine's loop, and says whether it filed the policy change `epoch` as a narrowing. No
    /// call can be made after it.
    fn wasNarrowing(b: *Bench, epoch: u64) !bool {
        b.running.engine.requestStop();
        // Its state is the loop's own until the loop has returned.
        if (!b.running.returnedWithin(10_000)) return error.StillRunning;
        for (b.running.engine.state().computer_marks.constSlice()) |*mark| {
            if (mark.id == b.computer) return mark.last_narrowing == epoch;
        }
        return error.UnknownComputer;
    }
};

const model_host = "api.anthropic.com";
const search_body = "{\"model\":\"m\",\"max_tokens\":5,\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}],\"messages\":[]}";
/// A model call that has Anthropic search the web, which reaches past the computer's list of hosts.
const search_call = std.fmt.comptimePrint("POST /v1/messages HTTP/1.1\r\nHost: " ++ model_host ++ "\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{search_body.len}) ++ search_body;

/// Whether the boundary, reading the host under `policy`, refuses `search_call` before the host gets
/// any of it.
fn readCallIsRefused(policy: *const daemon.lease.Policy) !bool {
    var adapter = adapters.decoders_adapter.Adapter.init(gpa);
    const cfg = try runner.managed_net.configOf(gpa, "00000000000000aa", "r", 1, policy, &.{}, &.{});
    var host_buf: [2048]u8 = undefined;
    var program_buf: [2048]u8 = undefined;
    var record_buf: [4096]u8 = undefined;
    const got = try relay.testing_probe.once(cfg, adapter.decoders(), model_host, search_call, &host_buf, &program_buf, &record_buf);
    if (got.host.len > 0) return false;
    // 403 when no rule lets the tool through, 400 when one denies it.
    try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 4"));
    try testing.expect(std.mem.find(u8, got.record, "\"kind\":\"request-refused\"") != null);
    return true;
}

/// Whether what a program sends to the model host under `policy`, which does not read it, reaches the
/// host: through the boundary's listener, as the network stack hands it a connection. A program
/// encrypts what follows its hello, and the boundary passes those bytes on without a look at them.
fn unreadCallReachesTheHost(policy: *const daemon.lease.Policy) !bool {
    var adapter = adapters.decoders_adapter.Adapter.init(gpa);
    const h = try relay.Harness.create("{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"closed\",\"roots\":\"r\"}", adapter.decoders());
    defer h.destroy();
    // The host stands on this machine's loopback, where no resolver of Ravine's placed it.
    h.shared.dial = .{ .test_unchecked = true };
    h.shared.test_any_resolved = true;
    try h.shared.policies.apply(try runner.managed_net.configOf(gpa, "c1", "r", 2, policy, &.{}, &.{}), 5_000);

    const host = try net.listenTcp(net.Address.loopback(0));
    defer net.close(host);
    var path_buf: [128]u8 = undefined;
    const path = try relay.testSocketPath(&path_buf, "known-red");
    var listener: relay.HandoffListener = undefined;
    try listener.start(h.shared, path, .{});
    defer listener.stop();

    const program = try relay.connectUnix(path);
    defer net.close(program);
    var sent: std.ArrayList(u8) = .empty;
    defer sent.deinit(gpa);
    try sent.appendSlice(gpa, &handoffTo(net.Address.loopback(net.boundPort(host))));
    try boundary.clienthello.build(gpa, &sent, .{ .server_name = model_host });
    try sent.appendSlice(gpa, search_call);
    try writeAll(program, sent.items);

    // Either the host is dialed, or the program is told that it is not: with an alert, or a close.
    var waits = [_]c.pollfd{
        .{ .fd = host, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = program, .events = c.POLL.IN, .revents = 0 },
    };
    if (c.poll(&waits, waits.len, 10_000) <= 0) return error.NothingHappened;
    if (waits[0].revents == 0) {
        try testing.expect(std.mem.find(u8, try h.lines(), "\"way\":\"refused\"") != null);
        return false;
    }
    const taken = net.accept(host) orelse return error.NotAccepted;
    defer net.close(taken);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    while (std.mem.find(u8, got.items, search_call) == null) {
        var ready = [_]c.pollfd{.{ .fd = taken, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&ready, 1, 10_000) <= 0) return error.CallCutShort;
        var buf: [4096]u8 = undefined;
        const n = c.read(taken, &buf, buf.len);
        if (n <= 0) return error.CallCutShort;
        try got.appendSlice(gpa, buf[0..@intCast(n)]);
    }
    return true;
}

fn writeAll(fd: net.Fd, bytes: []const u8) !void {
    var left = bytes;
    while (left.len > 0) {
        const n = c.write(fd, left.ptr, left.len);
        if (n <= 0) return error.WriteFailed;
        left = left[@intCast(n)..];
    }
}

/// What the network stack writes before a connection it hands over: where it goes, in version 2 of
/// the PROXY protocol.
fn handoffTo(dst: net.Address) [28]u8 {
    var head: [28]u8 = undefined;
    @memcpy(head[0..12], "\r\n\r\n\x00\r\nQUIT\n");
    head[12] = 0x21;
    head[13] = 0x11;
    std.mem.writeInt(u16, head[14..16], 12, .big);
    head[16..20].* = .{ 10, 0, 2, 15 };
    head[20..24].* = @bitCast(dst.ip);
    std.mem.writeInt(u16, head[24..26], 50000, .big);
    std.mem.writeInt(u16, head[26..28], dst.port, .big);
    return head;
}

/// On a limited computer that reads the model host, a model call that has the provider search the web
/// is refused, with no rule of yours and with one that denies the tool. Then reading is turned off:
/// the same call reaches the host, as what is not read cannot be refused by what it says. More gets
/// through than before, so the change is a widening, which waits until it is applied and is asked for
/// as one. The engine files it as a narrowing.
///
/// A deny of the call's path is the contrast. It names something Ravine no longer sees either, and it
/// refuses the whole host then.
fn unreadHostWidens() !bool {
    const Case = struct { rule: ?api.Rule, is_refused_unread: bool = false };
    const host = try api.Host.init(model_host);
    const reason = try api.RuleReason.init("no");
    const cases = [_]Case{
        .{ .rule = null },
        .{ .rule = .{ .id = try .init("deny-search"), .action = .deny, .host = host, .method = .{}, .path = .{}, .reason = reason, .tool = .{ .versioned_prefix = try .init("web_search_") } } },
        .{ .rule = .{ .id = try .init("deny-messages"), .action = .deny, .host = host, .method = .{}, .path = try .init("/v1/messages"), .reason = reason }, .is_refused_unread = true },
    };
    var is_widening_filed_as_narrowing = false;
    for (&cases, 0..) |*case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var b: Bench = undefined;
        try b.make();
        defer b.deinit();
        const change: api.HostChange = .{ .computer = b.computer, .host = host };
        _ = try b.accept(.{ .network = .{ .allow_host = change } });
        _ = try b.accept(.{ .network = .{ .read_host = change } });
        if (case.rule) |rule| _ = try b.accept(.{ .network = .{ .add_rule = .{ .computer = b.computer, .rule = rule } } });
        const read_policy = try b.policy();
        if (!try readCallIsRefused(&read_policy)) return error.NotRefusedWhileRead;

        _ = try b.accept(.{ .network = .{ .unread_host = change } });
        const unread_policy = try b.policy();
        try testing.expect(unread_policy.epoch > read_policy.epoch);
        const reaches = try unreadCallReachesTheHost(&unread_policy);
        try testing.expectEqual(!case.is_refused_unread, reaches);
        if (reaches and try b.wasNarrowing(unread_policy.epoch)) is_widening_filed_as_narrowing = true;
    }
    return is_widening_filed_as_narrowing;
}
