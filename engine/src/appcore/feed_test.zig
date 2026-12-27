//! What is held and shown of a record, held to the cases the app's own copy of these rules was held to
//! (`RecordLogBoundsTests`, `Wave1CoreV3Tests`, `RecordBrowseAndFoldTests`, `StoreStateMachineTests`).

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const receipts = @import("receipts");
const disk_browser = @import("disk_browser.zig");
const feeds = @import("feed.zig");
const grains = @import("grain.zig");
const opinion_log = @import("opinion_log.zig");
const Bench = @import("presenter.zig").GrainRequest;
const Presenter = @import("presenter.zig").Presenter;
const record_log = @import("record_log.zig");
const record_rows = @import("record_rows.zig");
const stratum = @import("stratum.zig");

const api = engine.api;
const testing = std.testing;
const gpa = testing.allocator;
/// For thousands of lines: the testing allocator notes a stack for each.
const bulk = std.heap.smp_allocator;
const Entry = record_log.Entry;
const Feed = feeds.Feed;
const Grain = grains.Grain;
const Reading = feeds.Reading;
const RecordLog = record_log.RecordLog;
const second = std.time.ns_per_s;

/// A line of computer 1 as the recorder writes one, seen from outside at `at` seconds; `rest` follows its
/// kind.
fn line(arena: std.mem.Allocator, seq: u64, at: i64, is: []const u8, kind: []const u8, rest: []const u8) ![]const u8 {
    return lineFrom(arena, seq, at, "{\"outside\":\"test\"}", is, kind, rest);
}

fn lineFrom(arena: std.mem.Allocator, seq: u64, at: i64, source: []const u8, is: []const u8, kind: []const u8, rest: []const u8) ![]const u8 {
    var buf: [30]u8 = undefined;
    const v: u8 = if (std.mem.indexOf(u8, source, "inside") != null) 2 else 1;
    return std.fmt.allocPrint(arena, "{{\"v\":{d},\"seq\":{d},\"prev\":\"{s}\",\"time\":\"{s}\",\"computer\":\"c1\",\"source\":{s},\"is\":\"{s}\",\"kind\":\"{s}\"{s}}}\n", .{
        v, seq, &@as([64]u8, @splat('0')), io.json.rfc3339(&buf, at * second), source, is, kind, rest,
    });
}

fn unread(arena: std.mem.Allocator, seq: u64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"seq\":{d}}}\n", .{seq});
}

const denied = ",\"denied\":true";

/// Reads `pages` as what follows the lines `f` holds, or as the whole record.
fn read(f: *Feed, is_whole: bool, now_ns: i64, pages: []const []const u8) !void {
    var reading: Reading = if (is_whole) .ofAll(now_ns) else .after(f, now_ns);
    defer reading.deinit(gpa);
    for (pages) |page| try reading.take(gpa, page);
    try f.settle(gpa, &reading);
}

fn columnsOf(g: *const Grain, comptime count: usize, t0: i64, t1: i64) [count]grains.Column {
    var out: [count]grains.Column = undefined;
    g.project(&out, t0, t1, false);
    return out;
}

fn expectCounts(comptime want: []const u64, columns: *const [want.len]grains.Column, of: usize) !void {
    var got: [want.len]u64 = undefined;
    for (&got, columns) |*to, *column| to.* = column.counts[of];
    try testing.expectEqualSlices(u64, want, &got);
}

fn expectFlags(comptime want: []const u8, columns: *const [want.len]grains.Column) !void {
    for (want, columns) |flags, *column| try testing.expectEqual(flags, column.flags);
}

const Flag = struct {
    const refused = 1;
    const control = 2;
    const unreadable = 4;
    const gap = 8;
};

test "a new page adds its own lines alone to the bench" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 0, &.{ try line(arena, 1, 1, "fact", "model_call", ""), try line(arena, 2, 2, "fact", "model_call", "") });
    try read(&f, false, 0, &.{ try line(arena, 3, 3, "fact", "tool_call", ""), try line(arena, 4, 4, "fact", "control", "") });
    const columns = columnsOf(&f.grain, 5, 0, 5 * second);
    try expectCounts(&.{ 0, 1, 1, 0, 0 }, &columns, 0);
    try expectCounts(&.{ 0, 0, 0, 1, 0 }, &columns, 1);
    try expectFlags(&.{ 0, 0, 0, 0, Flag.control }, &columns);
    // A line that does not read is marked where the one before it was written.
    try read(&f, false, 0, &.{try unread(arena, 5)});
    try expectFlags(&.{ 0, 0, 0, 0, Flag.control | Flag.unreadable }, &columnsOf(&f.grain, 5, 0, 5 * second));
}

test "bins become one with their neighbours and lose no count and no mark" {
    var g: Grain = .{};
    defer g.deinit(gpa);
    const width = g.width_ns;
    try g.reserve(gpa, Grain.bins_max + 25_006);
    for ([_]grains.Kind{ .model, .model, .denied, .control, .gap, .report }, 1..) |kind, at| g.add(kind, @as(i64, @intCast(at)) * second);
    for (0..Grain.bins_max) |i| g.add(.unreadable, @as(i64, @intCast(i)) * width);
    try testing.expect(g.bins.items.len <= Grain.bins_max);
    try testing.expectEqual(width * 2, g.width_ns);
    try testing.expectEqualSlices(i64, &.{5 * second}, g.gap_times.items);

    for (0..25_000) |_| g.add(.model, second);
    try testing.expectEqual(width * 2, g.width_ns);
    const columns = columnsOf(&g, 7, 0, 7 * second);
    try expectCounts(&.{ 0, 25_001, 1, 0, 0, 0, 0 }, &columns, 0);
    // A refusal is a mark, and no host reached.
    try expectCounts(&.{ 0, 0, 0, 0, 0, 0, 0 }, &columns, 3);
    try expectCounts(&.{ 0, 0, 0, 0, 0, 0, 1 }, &columns, 4);
    try testing.expect(columns[0].flags & Flag.unreadable != 0);
    try testing.expect(columns[3].flags & Flag.refused != 0);
    try testing.expect(columns[4].flags & Flag.control != 0);
    try testing.expect(columns[5].flags & Flag.gap != 0);

    try expectCounts(&.{ 0, 25_002 }, &columnsOf(&g, 2, std.math.minInt(i64), std.math.maxInt(i64)), 0);
}

test "a bench's ends, one moment alone, no column, and what comes after the last" {
    var g: Grain = .{};
    defer g.deinit(gpa);
    try g.reserve(gpa, 3);
    for ([_]i64{ -5, 0, 10 }) |at| g.add(.tool, at * second);
    try expectCounts(&.{ 1, 0 }, &columnsOf(&g, 2, 0, 9 * second), 1);
    try expectCounts(&.{ 1, 1 }, &columnsOf(&g, 2, 0, 10 * second), 1);
    try expectCounts(&.{ 1, 0 }, &columnsOf(&g, 2, 0, 0), 1);
    try expectCounts(&.{ 0, 0 }, &columnsOf(&g, 2, 1, 0), 1);
    g.project(&.{}, 0, 1, false);
    var later: [2]grains.Column = undefined;
    g.project(&later, 0, 9 * second, true);
    try expectCounts(&.{ 1, 1 }, &later, 1);
    // One moment, and what came after it.
    g.project(&later, 0, 0, true);
    try expectCounts(&.{ 1, 1 }, &later, 1);

    // A bin lands whole at the middle of what it holds of the time asked for.
    var bin: Grain = .{};
    defer bin.deinit(gpa);
    try bin.reserve(gpa, 2);
    for ([_]i64{ 0, 900_000 }) |at| bin.add(.model, at);
    try expectCounts(&.{ 0, 0, 0, 0, 2, 0, 0, 0, 0, 0 }, &columnsOf(&bin, 10, 0, 1_000_000), 0);
    try expectCounts(&.{ 0, 0, 0, 0, 0, 2, 0, 0, 0, 0 }, &columnsOf(&bin, 10, 0, 800_000), 0);
    try expectCounts(&.{ 0, 0, 0, 0, 2, 0, 0, 0, 0, 0 }, &columnsOf(&bin, 10, 500_000, 1_000_000), 0);

    // A grain of wider bins takes in one of narrower, and the other way round, alike.
    var wide: Grain = .{};
    defer wide.deinit(gpa);
    try wide.reserve(gpa, Grain.bins_max + 1);
    for (0..Grain.bins_max + 1) |i| wide.add(.file, @as(i64, @intCast(i)) * wide.width_ns);
    var both: [2]Grain = .{ .{}, .{} };
    defer for (&both) |*b| b.deinit(gpa);
    for (&both, [_][2]*const Grain{ .{ &wide, &g }, .{ &g, &wide } }) |*b, order| for (order) |one| {
        try b.reserve(gpa, one.bins.items.len);
        b.addAll(one);
    };
    try testing.expectEqual(wide.width_ns, both[1].width_ns);
    try testing.expect(both[0].eql(&both[1]));
}

/// What the aperture shows of a feed at `now` seconds, and `more` nanoseconds.
const Aperture = struct {
    counts: stratum.Counts,
    particles: [stratum.slots_max]stratum.Particle,
    len: usize,

    fn of(f: *const Feed, now: i64, more: i64) Aperture {
        var out: Aperture = undefined;
        out.len = f.live(now * second + more, &out.counts, &out.particles);
        return out;
    }

    fn count(a: *const Aperture, kind: grains.Kind) u32 {
        return a.counts.of_kind[@backingInt(kind)];
    }

    fn expectSeqs(a: *const Aperture, want: []const u64) !void {
        var got: [stratum.slots_max]u64 = undefined;
        for (got[0..a.len], a.particles[0..a.len]) |*seq, *p| seq.* = p.seq;
        try testing.expectEqualSlices(u64, want, got[0..a.len]);
    }
};

test "the aperture's window and its idle time end where they end, when a clock steps back too" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 0, &.{
        try line(arena, 1, 100, "fact", "model_call", ""),  try line(arena, 2, 340, "fact", "control", ""),
        try line(arena, 3, 220, "fact", "file_change", ""),
    });
    try testing.expect(!f.log.timestamps_monotonic);
    const start: Aperture = .of(&f, 400, 0);
    try testing.expectEqual(1, start.count(.model));
    try testing.expectEqual(1, start.count(.file));
    try testing.expect(!start.counts.is_idle);
    try testing.expectEqual(401 * second, start.counts.next_change_ns);

    const after_model: Aperture = .of(&f, 400, 1);
    try testing.expectEqual(0, after_model.count(.model));
    try testing.expectEqual(1, after_model.count(.file));
    try after_model.expectSeqs(&.{ 3, 1 });
    try testing.expectEqual(461 * second, after_model.counts.next_change_ns);
    try testing.expect(!Aperture.of(&f, 460, 0).counts.is_idle);
    const after_idle: Aperture = .of(&f, 460, 1);
    try testing.expect(after_idle.counts.is_idle);
    try testing.expectEqual(521 * second, after_idle.counts.next_change_ns);
    try testing.expectEqual(stratum.never, Aperture.of(&f, 640, 1).counts.next_change_ns);

    // A line in the window is found behind any number that a clock set back put out of it.
    var back: Feed = .{ .computer = 1 };
    defer back.deinit(gpa);
    try read(&back, false, 0, &.{try line(arena, 1, 1_000, "fact", "tool_call", "")});
    for (2..60) |seq| try read(&back, false, 0, &.{try line(arena, seq, 10, "fact", "model_call", "")});
    const behind: Aperture = .of(&back, 1_000, 0);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 0, 0, 0, 0, 0, 0 }, &behind.counts.of_kind);
    try testing.expectEqual(1, behind.counts.overflow);
}

test "the aperture keeps places for two refusals, a gap and a line that is none" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    for (1..4) |seq| try read(&f, false, 0, &.{try line(arena, seq, @intCast(99 + seq), "fact", "host_reached", denied)});
    try read(&f, false, 0, &.{ try line(arena, 4, 103, "fact", "gap", ""), try unread(arena, 5) });
    for (6..20) |seq| try read(&f, false, 0, &.{try line(arena, seq, @intCast(110 + seq), "fact", "tool_call", "")});
    const shown: Aperture = .of(&f, 140, 0);
    try testing.expectEqualSlices(u32, &.{ 0, 14, 0, 0, 3, 0, 1, 1 }, &shown.counts.of_kind);
    try testing.expect(shown.counts.has_gap);
    try testing.expectEqual(7, shown.counts.overflow);
    try shown.expectSeqs(&.{ 5, 4, 3, 2, 19, 18, 17, 16, 15, 14, 13, 12 });
    try testing.expectEqual(1, shown.particles[0].computer);
    // Where the design's workbench puts them.
    try testing.expectApproxEqAbs(0.29364507408812646, shown.particles[2].u, 1e-14);
    try testing.expectApproxEqAbs(-0.14604115555994213, shown.particles[2].v, 1e-14);

    const aged: Aperture = .of(&f, 450, 0);
    try testing.expectEqual(0, aged.count(.gap));
    try testing.expect(aged.counts.has_gap);
    for (aged.particles[0..aged.len]) |*p| try testing.expectEqual(@backingInt(grains.Kind.tool), p.kind);
    for (20..45) |seq| try read(&f, false, 0, &.{try line(arena, seq, 450, "fact", "model_call", "")});
    try testing.expect(!Aperture.of(&f, 450, 0).counts.has_gap);
}

test "a report makes no fact and no gap, in the aperture or on the bench" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 0, &.{ try line(arena, 1, 1, "report", "gap", ""), try line(arena, 2, 2, "report", "host_reached", denied) });
    const shown: Aperture = .of(&f, 3, 0);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0, 0, 2, 0, 0 }, &shown.counts.of_kind);
    const columns = columnsOf(&f.grain, 3, 0, 3 * second);
    try expectCounts(&.{ 0, 1, 1 }, &columns, 4);
    try expectFlags(&.{ 0, 0, 0 }, &columns);
}

test "a particle names what its line names, cut and escaped, and a failed connection has none" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const long: [130]u8 = @splat('p');
    const wide: [260]u8 = @bitCast(@as([130][2]u8, @splat("\u{e9}".*)));
    for ([_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "fact", "model_call", ",\"model\":\"opus\"", "Model \u{b7} opus" },
        .{ "fact", "tool_call", "", "Tool \u{b7} #1" },
        .{ "fact", "tool_call", ",\"tool\":\"\"", "Tool \u{b7} #1" },
        .{ "fact", "file_change", ",\"path\":\"/a\\u0007\\u202eb\"", "File \u{b7} /a\\x07\\u{202e}b" },
        .{ "fact", "file_change", ",\"path\":\"" ++ long ++ "\"", "File \u{b7} " ++ long[0..120] ++ "\u{2026}" },
        .{ "fact", "file_change", ",\"path\":\"" ++ long[0..120] ++ "\"", "File \u{b7} " ++ long[0..120] },
        // Its bytes end before its characters do.
        .{ "fact", "host_reached", ",\"host\":\"" ++ wide ++ "\"", "Host reached \u{b7} " ++ wide[0..164] ++ "\u{2026}" },
        .{ "fact", "host_reached", ",\"host\":\"a.dev\",\"way\":\"refused\"", "Host refused \u{b7} a.dev" },
        .{ "report", "note", "", "Unverified report \u{b7} #1" },
        .{ "fact", "gap", "", "Gap in the record \u{b7} #1" },
    }) |case| {
        const is, const kind, const rest, const want = case;
        var f: Feed = .{ .computer = 1 };
        defer f.deinit(gpa);
        try read(&f, false, 0, &.{try line(arena, 1, 1, is, kind, rest)});
        const shown: Aperture = .of(&f, 1, 0);
        try testing.expectEqualStrings(want, shown.particles[0].summary[0..shown.particles[0].summary_len]);
    }
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 0, &.{ try line(arena, 1, 1, "fact", "host_reached", ",\"way\":\"refused\",\"why\":\"name-not-found\""), try line(arena, 2, 1, "fact", "request", "") });
    const none: Aperture = .of(&f, 1, 0);
    try testing.expectEqual(0, none.len);
    try testing.expect(none.counts.is_idle);
}

test "a record no line of which reads ages from when it was read first" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 50 * second, &.{try unread(arena, 1)});
    try read(&f, false, 60 * second, &.{"{\"seq\":\n"});
    const shown: Aperture = .of(&f, 50, 0);
    try testing.expectEqual(2, shown.count(.unreadable));
    try testing.expectEqualStrings("A line this app cannot read", shown.particles[0].summary[0..shown.particles[0].summary_len]);
    const deadline = 50 * second + stratum.window_ns + 1;
    try testing.expectEqual(50 * second + stratum.window_ns + stratum.change_step_ns, shown.counts.next_change_ns);
    try expectFlags(&.{Flag.unreadable}, &columnsOf(&f.grain, 1, 50 * second, 50 * second));
    const aged: Aperture = .of(&f, 0, deadline);
    try testing.expectEqual(0, aged.count(.unreadable));
    try testing.expectEqual(stratum.never, aged.counts.next_change_ns);
}

test "a receipt's particles share out by its lines, and with its bench keep to the cut of a fork" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var parent: Feed = .{ .computer = 1 };
    defer parent.deinit(gpa);
    try read(&parent, false, 0, &.{
        try line(arena, 1, 1, "fact", "file_change", ""), try line(arena, 2, 2, "fact", "model_call", ""),
        try line(arena, 3, 3, "fact", "model_call", ""),  try line(arena, 4, 4, "fact", "host_reached", denied),
        try line(arena, 5, 5, "fact", "gap", ""),         try line(arena, 6, 6, "fact", "model_call", ""),
    });
    var child: Feed = .{ .computer = 2 };
    defer child.deinit(gpa);
    try read(&child, false, 0, &.{
        try line(arena, 1, 7, "fact", "tool_call", ""), try unread(arena, 2),
        try line(arena, 3, 9, "fact", "tool_call", ""), try line(arena, 4, 10, "fact", "file_change", ""),
    });
    const cuts = [_]record_log.Cut{
        .{ .log = &parent.log, .segment = .{ .computer = 1, .after = 1, .through = 5, .kept = null } },
        .{ .log = &child.log, .segment = .{ .computer = 2, .after = 0, .through = 3, .kept = null } },
    };
    var counts: stratum.Counts = .{};
    var slots: [stratum.slots_max]stratum.Slot = undefined;
    try testing.expectEqual(12, stratum.receipt(&cuts, 2, 9, &counts, &slots));
    try testing.expectEqualSlices(u32, &.{ 2, 2, 0, 0, 1, 0, 1, 1 }, &counts.of_kind);
    try testing.expectEqual(7, counts.total);
    try testing.expectEqual(0, counts.overflow);
    try testing.expect(counts.has_gap);
    for ([_]grains.Kind{ .model, .model, .model, .model, .model, .tool, .tool, .tool, .tool, .denied, .gap, .unreadable }, &slots) |kind, *slot| {
        try testing.expectEqual(@backingInt(kind), slot.kind);
    }
    try testing.expectEqual(@as(f32, @floatCast(-0.3828125)), slots[0].u);
    try testing.expectEqual(@as(f32, @floatCast(-0.5458024691358024)), slots[0].v);
    // The same receipt looks the same, and another does not.
    var other: [stratum.slots_max]stratum.Slot = undefined;
    _ = stratum.receipt(&cuts, 2, 9, &counts, &other);
    try testing.expectEqual(slots, other);
    _ = stratum.receipt(&cuts, 2, 10, &counts, &other);
    try testing.expect(!std.meta.eql(slots, other));
    try testing.expectEqual(0, stratum.receipt(&.{}, 2, 9, &counts, &other));

    var g: Grain = .{};
    defer g.deinit(gpa);
    try g.reserve(gpa, 10);
    g.addCuts(&cuts);
    const columns = columnsOf(&g, 10, 0, 10 * second);
    try expectCounts(&.{ 0, 0, 1, 1, 0, 0, 0, 0, 0, 0 }, &columns, 0);
    try expectCounts(&.{ 0, 0, 0, 0, 0, 0, 0, 1, 0, 1 }, &columns, 1);
    try expectCounts(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &columns, 2);
    try expectFlags(&.{ 0, 0, 0, 0, Flag.refused, Flag.gap, 0, Flag.unreadable, 0, 0 }, &columns);
}

/// The row of a fact and of a report, for lines made without their JSON.
fn rowOf(is_report: bool) !record_rows.Row {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const text = try line(arena, 1, 1, if (is_report) "report" else "fact", "report", "");
    var reader: record_rows.Reader = .{ .after = null };
    return (try reader.next(arena, std.mem.trimEnd(u8, text, "\n"))).line.row;
}

/// An entry of `bytes` bytes, each `with`, in memory of `allocator`.
fn entryOf(allocator: std.mem.Allocator, row: ?*const record_rows.Row, at: record_log.Position, bytes: usize, with: u8) !Entry {
    const text = try allocator.alloc(u8, bytes);
    @memset(text, with);
    var out: Entry = .{ .at = at, .text = text, .raw_len = bytes, .line = null };
    if (row) |of| {
        out.line = .{ .row = of.*, .kind = .report };
        out.line.?.row.seq = at.seq;
    }
    return out;
}

/// Adds an entry of the row, place and bytes given to `log`, in memory of `allocator`.
fn add(allocator: std.mem.Allocator, log: *RecordLog, row: ?*const record_rows.Row, at: record_log.Position, bytes: usize, with: u8) !void {
    try log.entries.list.ensureUnusedCapacity(allocator, 1);
    _ = log.put(allocator, try entryOf(allocator, row, at, bytes, with));
}

/// Adds the facts numbered from `first` to `last` to `log`, whose bounds then hold no more.
fn fill(log: *RecordLog, first: u64, last: u64) !void {
    const fact = try rowOf(false);
    try log.entries.list.ensureUnusedCapacity(gpa, last - first + 1);
    for (first..last + 1) |seq| {
        var entry = try entryOf(gpa, &fact, .{ .seq = seq }, 1, 'a');
        entry.line.?.kind = .control;
        _ = log.put(gpa, entry);
    }
}

fn expectReports(log: *const RecordLog, first: u64, last: u64) !void {
    var next = first;
    for (log.entries.list.items) |*e| switch (e.line.?.row.query) {
        .report => {
            try testing.expectEqual(next, e.at.seq);
            next += 1;
        },
        .model_call, .tool_call, .file_change, .host_reached, .gap, .control => {},
    };
    try testing.expectEqual(last + 1, next);
}

test "large lines stop at the bound of bytes, and the log says that it is cut" {
    const mib = 1024 * 1024;
    const report = try rowOf(true);
    var log: RecordLog = .{};
    defer log.deinit(gpa);
    // Each is 5 MiB: the thirteenth goes past 64 MiB, so the oldest goes.
    for (1..13) |seq| {
        try add(gpa, &log, &report, .{ .seq = seq }, 5 * mib, 'a');
        try log.settle(gpa);
    }
    try testing.expectEqual(null, log.leftOut());
    try testing.expectEqual(60 * mib, log.entries.bytes);
    try add(gpa, &log, &report, .{ .seq = 13 }, 5 * mib, 'a');
    try log.settle(gpa);
    try expectReports(&log, 2, 13);
    try testing.expect(log.mayLackLines());
    try testing.expect(log.entries.bytes <= record_log.bytes_max);
    // One line larger than the bound is not held, and the read goes on past it.
    try add(gpa, &log, &report, .{ .seq = 14 }, record_log.bytes_max + 1, 'a');
    try log.settle(gpa);
    try testing.expectEqual(0, log.entries.list.items.len);
    try testing.expectEqual(0, log.entries.bytes);
    try testing.expectEqual(14, log.last_seq);
    try testing.expectEqual(record_log.Position{ .seq = 14 }, log.end());
    // Nor is a report so large after a fact, which stays: the read goes on past both.
    const fact = try rowOf(false);
    try add(gpa, &log, &fact, .{ .seq = 15 }, 1, 'a');
    try add(gpa, &log, &report, .{ .seq = 16 }, record_log.bytes_max, 'a');
    try log.settle(gpa);
    try testing.expectEqual(15, log.entries.last().?.at.seq);
    try testing.expectEqual(record_log.Position{ .seq = 16 }, log.end());
}

test "a flood of reports pushes out no fact, however the lines come" {
    const facts = [_]u64{ 1, 2, 3, 700, 9_000 };
    const rows = [_]record_rows.Row{ try rowOf(false), try rowOf(true) };
    var logs: [2]RecordLog = @splat(.{});
    defer for (&logs) |*log| log.deinit(bulk);
    for (&logs, [_]usize{ 500, 20_000 }) |*log, page| for (1..17_401) |seq| {
        const is_report = std.mem.indexOfScalar(u64, &facts, seq) == null;
        try add(bulk, log, &rows[@intFromBool(is_report)], .{ .seq = seq }, 40, 'a');
        if (seq % page == 0 or seq == 17_400) try log.settle(bulk);
    };
    var kept: usize = 0;
    for (logs[0].entries.list.items) |*e| if (e.line.?.row.query != .report) {
        try testing.expectEqual(facts[kept], e.at.seq);
        kept += 1;
    };
    try testing.expectEqual(facts.len, kept);
    try testing.expectEqual(record_log.lines_max, logs[0].entries.list.items.len);
    try testing.expectEqual(null, logs[0].facts_left_out);
    try testing.expectEqual(4, logs[0].reports_left_out.?.first);
    try testing.expectEqual(record_log.lines_max - facts.len, logs[0].entries.visible_reports);
    try testing.expect(logs[0].eql(&logs[1]));
}

test "a flood of facts leaves the newest reports" {
    const rows = [_]record_rows.Row{ try rowOf(false), try rowOf(true) };
    const share = record_log.lines_max / 4;
    var log: RecordLog = .{};
    defer log.deinit(bulk);
    for (1..share + 12_101) |seq| try add(bulk, &log, &rows[@intFromBool(seq <= share + 100)], .{ .seq = seq }, 40, 'a');
    try log.settle(bulk);
    try testing.expectEqual(record_log.lines_max, log.entries.list.items.len);
    try expectReports(&log, 101, share + 100);
    try testing.expectEqual(share + 12_100, log.entries.last().?.at.seq);
}

test "a line that does not read is held in its place, and is let go as a fact would be" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    const good = [_][]const u8{ try line(arena, 1, 1, "fact", "control", ""), try line(arena, 3, 3, "fact", "control", ""), try line(arena, 4, 4, "fact", "control", ""), try line(arena, 5, 5, "fact", "control", "") };
    try read(&f, false, 0, &.{ good[0], "{\"v\":1,\"seq\":2,\"time\":\"not a time\"}\n", "{\"seq\":\n", good[1], "\x1b[2Jnot json\n", good[2], "\xff\xfe\n", good[3] });
    const at = [_]record_log.Position{ .{ .seq = 1 }, .{ .seq = 2 }, .{ .seq = 2, .sub = 1 }, .{ .seq = 3 }, .{ .seq = 3, .sub = 1 }, .{ .seq = 4 }, .{ .seq = 4, .sub = 1 }, .{ .seq = 5 } };
    for (at, f.log.entries.list.items) |want, *e| try testing.expectEqual(want, e.at);
    try testing.expect(f.log.mayLackLines());
    try testing.expectEqual(null, f.log.leftOut());
    try testing.expectEqualStrings("\xff\xfe", f.log.entries.list.items[6].raw());
    // Its time is that of the line read before it.
    try testing.expectEqual(3 * second, f.log.timeOf(4));

    // The windows that may hold one.
    for ([_]struct { u64, u64, []const usize }{ .{ 0, 5, &.{ 0, 1, 2, 3, 4, 5, 6, 7 } }, .{ 2, 3, &.{ 2, 3 } }, .{ 3, 4, &.{ 4, 5 } }, .{ 0, 1, &.{0} } }) |case| {
        const cut: record_log.Cut = .{ .log = &f.log, .segment = .{ .computer = 1, .after = case[0], .through = case[1], .kept = null } };
        var it = cut.iterate();
        for (case[2]) |want| try testing.expectEqual(want, it.next());
        try testing.expectEqual(null, it.next());
    }

    // Left out, it gives back the bytes it has, and lies between the lines beside it.
    var log: RecordLog = .{};
    defer log.deinit(gpa);
    const fact = try rowOf(false);
    try add(gpa, &log, null, .{ .seq = 1 }, record_log.bytes_max, 'a');
    try log.settle(gpa);
    try testing.expectEqual(null, log.leftOut());
    try add(gpa, &log, &fact, .{ .seq = 2 }, 100, 'a');
    try log.settle(gpa);
    try testing.expectEqual(100, log.entries.bytes);
    try testing.expectEqual(record_log.Span{ .first = 1, .last = 1, .from_ns = std.math.minInt(i64), .to_ns = second }, log.facts_left_out);
}

test "a line read again takes its own place" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    const one = try line(arena, 1, 1, "fact", "model_call", "");
    try read(&f, false, 0, &.{ one, "bad\n" });
    try testing.expectEqual(1, f.log_version);
    // The read goes on after line 1, and gives the line with no number again. The bench keeps a line that the
    // log let go of since.
    try f.grain.reserve(gpa, 1);
    f.grain.add(.tool, 0);
    try read(&f, false, 0, &.{ "bad\n", try line(arena, 2, 2, "fact", "model_call", "") });
    try testing.expectEqual(3, f.log.entries.list.items.len);
    try testing.expectEqual(2, f.log_version);
    try expectCounts(&.{ 0, 1, 1 }, &columnsOf(&f.grain, 3, 0, 3 * second), 0);
    try expectCounts(&.{ 1, 0, 0 }, &columnsOf(&f.grain, 3, 0, 3 * second), 1);
    const grain_version = f.grain_version;
    var again: Reading = .after(&f, 0);
    defer again.deinit(gpa);
    again.reader.after = 1;
    try again.take(gpa, "bad\n");
    try f.settle(gpa, &again);
    try testing.expectEqual(2, f.log_version);
    try testing.expectEqual(grain_version, f.grain_version);

    // One that is another now has the bench drawn from what is held.
    var other: Reading = .after(&f, 0);
    defer other.deinit(gpa);
    other.reader.after = null;
    try other.take(gpa, try line(arena, 1, 1, "fact", "file_change", ""));
    try f.settle(gpa, &other);
    try testing.expectEqual(3, f.log_version);
    const drawn = columnsOf(&f.grain, 3, 0, 3 * second);
    try expectCounts(&.{ 0, 0, 1 }, &drawn, 0);
    try expectCounts(&.{ 0, 0, 0 }, &drawn, 1);
    try expectCounts(&.{ 0, 1, 0 }, &drawn, 2);

    // The whole record read again, the same, is no change; with other lines, it is one.
    try read(&f, true, 0, &.{ try line(arena, 1, 1, "fact", "file_change", ""), "bad\n", try line(arena, 2, 2, "fact", "model_call", "") });
    try testing.expectEqual(3, f.log_version);
    try testing.expectEqual(grain_version + 1, f.grain_version);
    try read(&f, true, 0, &.{one});
    try testing.expectEqual(4, f.log_version);
    try testing.expectEqual(1, f.log.entries.list.items.len);
}

test "a log that takes in lines read again hears of those let go of on the way, and counts only what it holds" {
    const fact = try rowOf(false);
    var log: RecordLog = .{};
    defer log.deinit(gpa);
    try fill(&log, 1, 3);
    // Line 1 is another now, too large to be held: what was drawn of the one before says nothing.
    var more: RecordLog = .{};
    defer more.deinit(gpa);
    try add(gpa, &more, &fact, .{ .seq = 1 }, record_log.bytes_max, 'b');
    try add(gpa, &more, &fact, .{ .seq = 2 }, 1, 'a');
    try more.settle(gpa);
    try testing.expectEqual(1, more.leftOut().?.first);
    try log.reserve(gpa, &more);
    try testing.expectEqual(.rewritten, log.take(gpa, &more));
    try testing.expectEqual(0, more.entries.list.items.len);
    try testing.expectEqual(0, more.entries.bytes);
    // Lines past those held that were let go of are only more of them.
    var later: RecordLog = .{};
    defer later.deinit(gpa);
    try add(gpa, &later, &fact, .{ .seq = 4 }, record_log.bytes_max, 'b');
    try add(gpa, &later, &fact, .{ .seq = 5 }, 1, 'a');
    try later.settle(gpa);
    try log.reserve(gpa, &later);
    try testing.expectEqual(.added, log.take(gpa, &later));
}

test "a log written back is no line a host keeps once it let it go" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 0, &.{
        try lineFrom(arena, 1, 1, "{\"outside\":\"disk_tap\"}", "fact", "disk_gap", ",\"reason\":\"written_back\""),
        try lineFrom(arena, 2, 1, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true"),
    });
    try fill(&f.log, 3, record_log.lines_max + 1);
    try read(&f, false, 0, &.{try line(arena, record_log.lines_max + 2, 1, "fact", "control", "")});
    try testing.expectEqual(2, f.log.leftOut().?.last);
    try testing.expectEqual(1, f.log.let_go.items.len);
    try testing.expect(std.mem.indexOf(u8, f.log.let_go.items[0], "computer_checkpoint") != null);
}

test "a reading of a whole record holds the events of its newest lines, as many as a feed does" {
    var state: std.heap.ArenaAllocator = .init(bulk);
    defer state.deinit();
    const arena = state.allocator();
    var reading: Reading = .ofAll(0);
    defer reading.deinit(bulk);
    const extra = 7;
    var page: std.ArrayList(u8) = .empty;
    for (1..record_log.lines_max + extra + 1) |seq| {
        try page.appendSlice(arena, try lineFrom(arena, seq, 1, by_engine, "fact", "computer_dropped", ",\"computer_id\":1"));
        if (seq % 1_000 != 0 and seq != record_log.lines_max + extra) continue;
        try reading.take(bulk, page.items);
        page.clearRetainingCapacity();
        try testing.expect(reading.events.items.len <= record_log.lines_max);
    }
    try testing.expectEqual(record_log.lines_max, reading.events.items.len);
    try testing.expectEqual(1 + extra, reading.events.items[0].line.?.seq);
}

/// An allocator that changes the size of no block, and has none of the size a page's scratch memory is cut
/// back to: what a page reads next is found elsewhere.
const KeepsNone = struct {
    refused: usize = 0,

    const kept = record_rows.line_memory;

    fn allocator(k: *KeepsNone) std.mem.Allocator {
        return .{ .ptr = k, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const k: *KeepsNone = @ptrCast(@alignCast(ctx));
        if (len >= kept and len < kept + 64) {
            k.refused += 1;
            return null;
        }
        return bulk.rawAlloc(len, alignment, ra);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        bulk.rawFree(memory, alignment, ra);
    }
};

test "a page is read whole wherever its memory comes from, though none is kept from one line to the next" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const Page = struct { sizes: []const usize, is_cut: bool };
    for ([_]Page{ .{ .sizes = &.{ 200, 10 * 1024 }, .is_cut = false }, .{ .sizes = &.{ 200, 100 * 1024, 200, 300 * 1024, 40, 10 * 1024 }, .is_cut = true } }) |of| {
        var page: std.ArrayList(u8) = .empty;
        for (of.sizes, 1..) |size, seq| {
            const long = try arena.alloc(u8, size);
            @memset(long, 'x');
            try page.appendSlice(arena, try line(arena, seq, 1, "fact", "file_change", try std.fmt.allocPrint(arena, ",\"path\":\"{s}\"", .{long})));
        }
        var keeps_none: KeepsNone = .{};
        for ([_]std.mem.Allocator{ std.heap.c_allocator, keeps_none.allocator() }) |allocator| {
            var reading: Reading = .ofAll(0);
            defer reading.deinit(allocator);
            try reading.take(allocator, page.items);
            try testing.expectEqual(of.sizes.len, reading.log.entries.list.items.len);
            var rows: std.Io.Writer.Allocating = .init(arena);
            try record_rows.write(allocator, &rows.writer, page.items, null);
            try testing.expectEqual(of.sizes.len, std.mem.count(u8, rows.written(), "\n"));
        }
        try testing.expectEqual(of.is_cut, keeps_none.refused > 0);
    }
}

test "random reads hold both bounds, and what a plain model of the log holds" {
    var random: std.Random.DefaultPrng = .init(0x5110_2012);
    const r = random.random();
    const rows = [_]record_rows.Row{ try rowOf(false), try rowOf(true) };
    const Held = struct { at: record_log.Position, bytes: usize, with: u8, is_report: bool };
    var model: std.ArrayList(Held) = .empty;
    defer model.deinit(gpa);
    var log: RecordLog = .{};
    defer log.deinit(gpa);
    var is_cut = false;
    var next: u64 = 1;
    for (0..120) |step| {
        var more: RecordLog = .{};
        defer more.deinit(gpa);
        for (0..r.uintLessThan(usize, 40)) |_| {
            const roll = r.uintLessThan(u32, 100);
            const seq = if (roll < 15 and next > 1) r.intRangeLessThan(u64, 1, next) else seq: {
                next += 1;
                break :seq next - 1;
            };
            const is_unread = roll % 11 == 0;
            const new: Held = .{
                .at = .{ .seq = seq, .sub = if (is_unread) r.uintLessThan(u64, 2) else 0 },
                .bytes = if (r.uintLessThan(u32, 50) == 0) (r.uintLessThan(usize, 12) + 1) * 1024 * 1024 else 300,
                .with = r.int(u8),
                .is_report = !is_unread and r.uintLessThan(u32, 3) > 0,
            };
            try add(gpa, &more, if (is_unread) null else &rows[@intFromBool(new.is_report)], new.at, new.bytes, new.with);
            const i = for (model.items, 0..) |*held, i| {
                if (held.at.order(new.at) != .lt) break i;
            } else model.items.len;
            if (i < model.items.len and model.items[i].at.order(new.at) == .eq) model.items[i] = new else try model.insert(gpa, i, new);
        }
        try log.reserve(gpa, &more);
        _ = log.take(gpa, &more);

        var bytes: usize = 0;
        var report_bytes: usize = 0;
        var reports: usize = 0;
        for (model.items) |*held| {
            bytes += held.bytes;
            if (held.is_report) reports += 1;
            if (held.is_report) report_bytes += held.bytes;
        }
        while (model.items.len > record_log.lines_max or bytes > record_log.bytes_max) {
            const past = if (bytes > record_log.bytes_max) report_bytes > record_log.bytes_max / 4 else reports > record_log.lines_max / 4;
            const gone = model.orderedRemove(for (model.items, 0..) |*held, i| {
                if (held.is_report == past) break i;
            } else 0);
            bytes -= gone.bytes;
            if (gone.is_report) reports -= 1;
            if (gone.is_report) report_bytes -= gone.bytes;
            is_cut = true;
        }
        errdefer std.debug.print("step {d}\n", .{step});
        try testing.expectEqual(model.items.len, log.entries.list.items.len);
        for (model.items, log.entries.list.items) |*held, *e| {
            try testing.expectEqual(held.at, e.at);
            try testing.expectEqual(held.with, e.raw()[0]);
            try testing.expectEqual(held.bytes, e.raw_len);
        }
        try testing.expectEqual(bytes, log.entries.bytes);
        try testing.expectEqual(is_cut, log.leftOut() != null);
        // What is counted as lines come and go is what a look at each says.
        var unreadable: usize = 0;
        for (log.entries.list.items) |*e| unreadable += @intFromBool(e.line == null);
        try testing.expectEqual(reports, log.entries.visible_reports);
        try testing.expectEqual(unreadable, log.entries.unreadable);
    }
    try testing.expect(is_cut);
}

test "a mark of a moment is no report a person is told of" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 0, &.{
        try lineFrom(arena, 1, 1, "{\"inside\":\"kernel_ring\"}", "report", "control", ",\"control\":\"checkpoint_moment\""),
        try lineFrom(arena, 2, 1, "{\"inside\":\"kernel_ring\"}", "report", "file", ",\"op\":\"write\""),
    });
    try testing.expectEqual(1, f.meta().reports);
    var rows: [4]*const Entry = undefined;
    var newest: disk_browser.Newest = .{ .log = f.log.entries.list.items, .extra = &.{} };
    const shown = newest.window(0, &rows);
    try testing.expectEqual(1, shown.len);
    try testing.expectEqual(2, shown[0].at.seq);
}

test "lines that come pulse the innermost stratum they are of, and a first reading does not" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 0, &.{ try line(arena, 1, 1, "fact", "model_call", ""), try line(arena, 2, 1, "fact", "host_reached", denied) });
    try testing.expectEqual(0, f.pulses + f.denials);
    try read(&f, false, 0, &.{ try line(arena, 3, 1, "fact", "file_change", ""), try line(arena, 4, 1, "fact", "tool_call", "") });
    try testing.expectEqual(1, f.pulses);
    try testing.expectEqual(1, f.pulse_stratum);
    try read(&f, false, 0, &.{ try line(arena, 5, 1, "fact", "host_reached", denied), try line(arena, 6, 1, "report", "note", "") });
    try testing.expectEqual(1, f.pulses);
    try testing.expectEqual(1, f.denials);
    // Nothing new.
    const before = f.meta();
    try read(&f, false, 0, &.{});
    try testing.expectEqual(before, f.meta());
    try testing.expectEqual(6, before.last_seq);
    try testing.expectEqual(second, before.first_ns);

    // A reading that fails is let go of, and nothing of it is shown.
    var failed: Reading = .after(&f, 0);
    try failed.take(gpa, try line(arena, 7, 1, "fact", "gap", ""));
    failed.deinit(gpa);
    try testing.expectEqual(before, f.meta());

    f.clear(gpa);
    try testing.expect(f.meta().log_version > before.log_version);
    try testing.expectEqual(0, f.meta().lines);
    try read(&f, false, 0, &.{try line(arena, 1, 1, "fact", "model_call", "")});
    try testing.expectEqual(1, f.pulses);
}

test "History keeps the events of lines let go of, one for each, and a whole reading replaces them" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const event = "{\"engine_event\":9,\"history\":\"000000000000000000000000000000ab\"}";
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    const dropped = try lineFrom(arena, 1, 1, event, "fact", "computer_dropped", ",\"computer_id\":1");
    try read(&f, false, 0, &.{ dropped, "bad\n" });
    try testing.expectEqual(1, f.events.items.len);
    try fill(&f.log, 3, record_log.lines_max + 1);
    try read(&f, false, 0, &.{ "bad\n", try line(arena, record_log.lines_max + 3, 1, "fact", "control", "") });
    try testing.expect(!f.log.entries.holds(.{ .seq = 1 }));
    try testing.expectEqual(1, f.events.items.len);
    try testing.expectEqual(9, f.events.items[0].seq);
    const second_line = try line(arena, 2, 1, "fact", "control", "");
    try read(&f, true, 0, &.{ dropped, second_line });
    try testing.expectEqual(1, f.events.items.len);
    try read(&f, true, 0, &.{second_line});
    try testing.expectEqual(0, f.events.items.len);
}

test "a check that could not run says nothing against the record, and takes nothing back" {
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    f.settleCheck(.{ .failed = .engine_unreachable });
    try testing.expect(f.check.?.is_unchecked);
    try testing.expect(!f.meta().is_bad);
    f.settleCheck(.{ .checked = .{ .ok = false, .checked_lines = 16, .first_bad_seq = 9 } });
    const found: feeds.Check = .{ .is_unchecked = false, .bad_seq = 9, .checked_lines = 16 };
    try testing.expectEqual(found, f.check);
    f.settleCheck(.{ .failed = .engine_unreachable });
    try testing.expectEqual(found, f.check);
    // An error of the record itself says nothing of the line found.
    f.settleCheck(.{ .failed = .log_damaged });
    try testing.expectEqual(feeds.Check{ .is_unchecked = false, .bad_seq = 9, .checked_lines = 16, .failure = .log_damaged }, f.check);
    try testing.expectEqual(9, f.meta().bad_seq);
    try testing.expect(f.meta().is_bad);
    f.settleCheck(.{ .checked = .{ .ok = true, .checked_lines = 20, .first_bad_seq = null } });
    try testing.expectEqual(null, f.check);
}

/// The line of the opinions' file that says the disk's line `n` was made by `run`.
fn opinionText(arena: std.mem.Allocator, n: usize, run: usize) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":{d},\"fact_line\":{d},\"fact_count\":3,\"fact_source\":\"disk_tap\",\"opinion\":{{\"matched\":{d}}}}}", .{ n, n, run });
}

/// Line `n` of the disk's, of the kind and with the fields given.
fn diskLine(arena: std.mem.Allocator, n: usize) !receipts.Line {
    const rest = try std.fmt.allocPrint(arena, ",\"count\":{{\"id\":3,\"n\":{d}}}", .{n});
    return (try receipts.parseLines(arena, try lineFrom(arena, 1, 1, "{\"outside\":\"disk_tap\"}", "fact", "file_change", rest)))[0];
}

/// The run each of the disk's lines 1 to `want.len` is said to be of, 0 for none.
fn expectRuns(log: *const opinion_log.OpinionLog, want: []const u32) !void {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    for (want, 1..) |run, n| {
        const verdict = log.about(&try diskLine(state.allocator(), n));
        errdefer std.debug.print("line {d}\n", .{n});
        try testing.expectEqual(run, if (verdict) |v| v.fact_matched else 0);
    }
}

/// Answers an ask as the engine does: the lines after the one asked, those that are empty left out.
fn answerOf(arena: std.mem.Allocator, file: []const []const u8, ask: opinion_log.Reading.Ask) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const from: usize = @min(ask.after_line, file.len);
    for (file[from..@min(from + ask.limit, file.len)]) |text| if (text.len > 0) {
        try out.appendSlice(arena, text);
        try out.append(arena, '\n');
    };
    return out.items;
}

/// Reads `file` on from what `held` holds. The lines asked after, in order.
fn readOpinions(arena: std.mem.Allocator, held: *opinion_log.OpinionLog, file: []const []const u8, sizes: opinion_log.Reading.Sizes) ![]const u64 {
    var asked: std.ArrayList(u64) = .empty;
    var reading: opinion_log.Reading = try .begin(gpa, held, sizes);
    defer reading.deinit(gpa);
    while (reading.ask()) |ask| {
        try asked.append(arena, ask.after_line);
        try reading.take(gpa, try answerOf(arena, file, ask));
    }
    _ = try held.settle(gpa, &reading);
    return asked.items;
}

test "opinions are read on from the last line held, and let go of when it is there no more" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var held: opinion_log.OpinionLog = .{};
    defer held.deinit(gpa);
    var file: std.ArrayList([]const u8) = .empty;
    for (1..11) |n| try file.append(arena, try opinionText(arena, n, 1));
    _ = try readOpinions(arena, &held, file.items, .{});
    try expectRuns(&held, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0 });

    // Nothing new: one line is read. Then two more lines.
    try testing.expectEqualSlices(u64, &.{9}, try readOpinions(arena, &held, file.items, .{}));
    try testing.expectEqual(10, held.lines);
    try file.appendSlice(arena, &.{ try opinionText(arena, 11, 1), try opinionText(arena, 12, 1) });
    try testing.expectEqualSlices(u64, &.{9}, try readOpinions(arena, &held, file.items, .{}));
    try expectRuns(&held, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0 });

    // The last line was cut off, and another written in its place. Then three, and two written.
    file.items[11] = try opinionText(arena, 13, 2);
    _ = try readOpinions(arena, &held, file.items, .{});
    try expectRuns(&held, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 2 });
    file.shrinkRetainingCapacity(9);
    try file.appendSlice(arena, &.{ try opinionText(arena, 10, 3), try opinionText(arena, 12, 3) });
    _ = try readOpinions(arena, &held, file.items, .{});
    try expectRuns(&held, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 3, 0, 3, 0 });
    // The file is shorter, and then gone.
    _ = try readOpinions(arena, &held, file.items[0..4], .{});
    try expectRuns(&held, &.{ 1, 1, 1, 1, 0 });
    _ = try readOpinions(arena, &held, &.{}, .{});
    try expectRuns(&held, &.{ 0, 0, 0, 0 });

    // An empty line is numbered and left out: what follows is found all the same.
    var odd = [_][]const u8{ file.items[0], "", file.items[1], "not an opinion", file.items[2] };
    _ = try readOpinions(arena, &held, odd[0..3], .{});
    _ = try readOpinions(arena, &held, &odd, .{});
    try expectRuns(&held, &.{ 1, 1, 1, 0 });

    // An engine that says there is always more is not asked for ever.
    var endless: opinion_log.Reading = try .begin(gpa, &.{}, .{});
    defer endless.deinit(gpa);
    var asks: usize = 0;
    while (endless.ask()) |_| : (asks += 1) {
        endless.take(gpa, "x\n") catch |err| {
            try testing.expectEqual(error.ProtocolViolation, err);
            break;
        };
    }
    try testing.expectEqual(@as(?opinion_log.Reading.Ask, null), endless.ask());
    try testing.expect(asks < 200);

    // Its end is found to the line, however near it is asked for.
    var exact: opinion_log.Reading = try .begin(gpa, &.{}, .{ .page = 4, .first = 2, .end_within = 0 });
    defer exact.deinit(gpa);
    asks = 0;
    while (exact.ask()) |ask| : (asks += 1) {
        if (asks == 200) return error.NeverEnds;
        try exact.take(gpa, try answerOf(arena, &odd, ask));
    }

    // A reading that is let go of half way leaves what was held.
    var failed: opinion_log.Reading = try .begin(gpa, &held, .{});
    try failed.take(gpa, "another file\n");
    failed.deinit(gpa);
    try expectRuns(&held, &.{ 1, 1, 1, 0 });
}

test "a long file of opinions is read from near its end, and the newest are held" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const sizes: opinion_log.Reading.Sizes = .{ .page = 64, .first = 512, .end_within = 16 };
    const file = try arena.alloc([]const u8, 3_125);
    for (file, 1..) |*text, n| text.* = try opinionText(arena, n, 1);
    var held: opinion_log.OpinionLog = .{};
    defer held.deinit(gpa);
    const asked = try readOpinions(arena, &held, file, sizes);
    // Twice as far until there is none, then half way between, then page after page.
    try testing.expectEqualSlices(u64, &.{ 512, 1_024, 2_048, 4_096, 3_072, 3_584, 3_328, 3_200, 3_136, 3_104, 3_120 }, asked[0..11]);
    try testing.expectEqualSlices(u64, &.{ 2_608, 2_671, 2_734, 2_797, 2_860, 2_923, 2_986, 3_049, 3_112 }, asked[11..]);
    try testing.expectEqual(3_125, held.lines);
    try testing.expectEqual(null, held.about(&try diskLine(arena, 2_608)));
    try testing.expect(held.about(&try diskLine(arena, 2_609)) != null);

    // As many as a host holds lines stay, once twice as many came.
    const max = record_log.lines_max;
    const of_disk = held.opinions.getPtr(.disk_tap);
    of_disk.clearRetainingCapacity();
    for (1..2 * max) |n| try of_disk.append(gpa, .{ .line = .{ .count = 3, .n = n }, .verdict = .fact_unverified_touched });
    const next = try std.mem.concat(arena, []const u8, &.{ file, &.{try opinionText(arena, 2 * max, 1)} });
    _ = try readOpinions(arena, &held, next, sizes);
    try testing.expectEqual(max, of_disk.items.len);
    try testing.expectEqual(null, held.about(&try diskLine(arena, max)));
    try testing.expect(held.about(&try diskLine(arena, max + 1)) != null);
    try testing.expectEqual(1, held.about(&try diskLine(arena, 2 * max)).?.fact_matched);
}

test "the opinions held are those of the file, whatever is written and cut off between two asks" {
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    const Line = struct { n: usize, run: u32, text: []const u8 };
    const sizes: opinion_log.Reading.Sizes = .{ .page = 5, .first = 16, .end_within = 2 };
    for (0..150) |_| {
        var state: std.heap.ArenaAllocator = .init(bulk);
        defer state.deinit();
        const arena = state.allocator();
        var held: opinion_log.OpinionLog = .{};
        defer held.deinit(bulk);
        var file: std.ArrayList(Line) = .empty;
        var number: usize = 0;
        var run: u32 = 0;
        for (0..13) |round| {
            const is_last = round == 12;
            var reading: opinion_log.Reading = try .begin(bulk, &held, sizes);
            defer reading.deinit(bulk);
            var is_first = !is_last;
            while (reading.ask()) |ask| {
                if (is_first or (!is_last and r.boolean())) {
                    is_first = false;
                    run += 1;
                    if (r.uintLessThan(u8, 4) == 0) {
                        const cut = @min(r.intRangeAtMost(usize, 1, 3), file.items.len);
                        file.shrinkRetainingCapacity(file.items.len - cut);
                        number -|= cut;
                    }
                    for (0..r.uintLessThan(usize, 4)) |_| {
                        number += 1;
                        try file.append(arena, .{ .n = number, .run = run, .text = try opinionText(arena, number, run) });
                    }
                }
                const texts = try arena.alloc([]const u8, file.items.len);
                for (texts, file.items) |*text, l| text.* = l.text;
                try reading.take(bulk, try answerOf(arena, texts, ask));
            }
            _ = try held.settle(bulk, &reading);
        }
        // From some line on, near the end, each verdict held is the file's.
        const want = try arena.alloc(u32, number + 4);
        @memset(want, 0);
        for (file.items) |l| want[l.n - 1] = l.run;
        const from = for (want, 0..) |_, i| {
            if (held.about(&try diskLine(arena, i + 1)) != null) break i;
        } else number;
        try testing.expect(from <= number -| 6);
        @memset(want[0..from], 0);
        try expectRuns(&held, want);
    }
}

test "a verdict is read as the matcher writes it, of the lines the matcher gives one" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const by = "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,";
    const named = "\"fact_line\":2,\"fact_count\":3,\"fact_source\":\"boundary\",\"opinion\":";
    const fact = by ++ "\"fact_index\":1," ++ named;
    const report = by ++ "\"report_index\":1,\"report_n\":2,\"report_count\":3,\"report_source\":\"kernel_ring\",\"opinion\":";
    const connection = "{\"outside\":\"boundary\"}";
    const kernel = "{\"inside\":\"kernel_ring\"}";
    const of_line = ",\"count\":{\"id\":3,\"n\":2}";
    const Verdict = opinion_log.Verdict;
    for ([_]struct { []const u8, []const u8, ?Verdict }{
        .{ fact, "{\"matched\":7}", .{ .fact_matched = 7 } },
        .{ fact, "{\"unattributed\":\"no_report\"}", .{ .fact_unattributed = "no_report" } },
        .{ fact, "\"unverified_touched\"", .fact_unverified_touched },
        // A word that means nothing of a fact.
        .{ fact, "\"matched\"", .{ .other = "matched" } },
        .{ report, "\"matched\"", .report_matched },
        .{ report, "\"mismatch\"", .report_mismatch },
        .{ report, "{\"unverified\":\"no_fact\"}", .{ .report_unverified = "no_fact" } },
        .{ report, "{\"later\":[1]}", .{ .other = "{\"later\":[1]}" } },
        .{ report, "\"later\"", .{ .other = "later" } },
        .{ fact, "{\"matched\":4294967296}", .{ .other = "{\"matched\":4294967296}" } },
        .{ by ++ "\"fact_index\":1,\"fact_line\":0,\"fact_count\":3,\"fact_source\":\"boundary\",\"opinion\":", "{\"matched\":7}", null },
        .{ by ++ "\"fact_index\":1,\"fact_line\":2,\"fact_source\":\"boundary\",\"opinion\":", "{\"matched\":7}", null },
        .{ by ++ named, "{\"matched\":7}", null },
        // What says no classifier, of what version, or run by what, is no opinion; nor is one of a line past
        // what the matcher counts.
        .{ "{\"version\":1,\"process\":7,\"fact_index\":1," ++ named, "{\"matched\":7}", null },
        .{ "{\"classifier\":\"matcher\",\"process\":7,\"fact_index\":1," ++ named, "{\"matched\":7}", null },
        .{ "{\"classifier\":\"matcher\",\"version\":4294967296,\"process\":7,\"fact_index\":1," ++ named, "{\"matched\":7}", null },
        .{ "{\"classifier\":\"matcher\",\"version\":1,\"fact_index\":1," ++ named, "{\"matched\":7}", null },
        .{ "{\"classifier\":\"matcher\",\"version\":1,\"process\":18446744073709551615,\"fact_index\":1," ++ named, "{\"matched\":7}", .{ .fact_matched = 7 } },
        .{ by ++ "\"fact_index\":4294967296," ++ named, "{\"matched\":7}", null },
    }) |case| {
        const head, const said, const want = case;
        var held: opinion_log.OpinionLog = .{};
        defer held.deinit(gpa);
        const text = try std.fmt.allocPrint(arena, "{s}{s}}}", .{ head, said });
        _ = try readOpinions(arena, &held, &.{text}, .{});
        const is_report = std.mem.eql(u8, head, report);
        const lines = try receipts.parseLines(arena, try lineFrom(arena, 1, 1, if (is_report) kernel else connection, if (is_report) "report" else "fact", "host_reached", of_line));
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expectEqualDeep(want, held.about(&lines[0]));
        try testing.expect(opinion_log.mayBeAbout(&lines[0]));
    }
    for ([_]struct { []const u8, []const u8, []const u8, []const u8, bool }{
        .{ "{\"outside\":\"disk_tap\"}", "fact", "file_change", of_line, true },
        .{ "{\"outside\":\"disk_tap\"}", "fact", "file_change", "", false },
        .{ "{\"outside\":\"disk_tap\"}", "fact", "disk_gap", of_line, false },
        .{ connection, "fact", "request", of_line, false },
        .{ connection, "fact", "host_reached", of_line ++ ",\"way\":\"passed\"", true },
        .{ connection, "fact", "host_reached", of_line ++ ",\"way\":\"refused\"", false },
        .{ connection, "fact", "host_reached", of_line ++ ",\"way\":\"closed\"", false },
        .{ kernel, "report", "file", of_line, true },
        .{ "{\"inside\":\"cli_report\"}", "report", "file", of_line, false },
        .{ "{\"engine_event\":1}", "fact", "computer_dropped", of_line, false },
    }) |case| {
        const lines = try receipts.parseLines(arena, try lineFrom(arena, 1, 1, case[0], case[1], case[2], case[3]));
        try testing.expectEqual(case[4], opinion_log.mayBeAbout(&lines[0]));
    }
    var backoff: opinion_log.Backoff = .{};
    for ([_]u32{ 500, 1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000 }) |wait| try testing.expectEqual(wait, backoff.next());
}

/// A record on disk, browsed as the engine browses it: `find` is looked for in its lines, a few of the
/// disk's for each ask.
const Disk = struct {
    lines: []const []const u8,
    /// How many lines the engine looks through for one ask.
    step: u64 = 40,

    /// Answers every ask of `b`, until it asks none. How many there were.
    fn serve(d: *const Disk, b: *disk_browser.Browser) !usize {
        var asks: usize = 0;
        while (b.ask()) |query| : (asks += 1) {
            var state: std.heap.ArenaAllocator = .init(gpa);
            defer state.deinit();
            const arena = state.allocator();
            var found: std.ArrayList([]const u8) = .empty;
            var seq = @min(query.before_seq orelse std.math.maxInt(u64), d.lines.len + 1);
            const stop = @max(query.after_seq orelse 0, seq - 1 -| d.step);
            while (seq - 1 > stop and found.items.len < query.limit.?) {
                seq -= 1;
                const text = d.lines[seq - 1];
                if (query.search) |*search| if (std.mem.indexOf(u8, text, search.slice()) == null) continue;
                try found.append(arena, text);
            }
            std.mem.reverse([]const u8, found.items);
            const is_whole = seq - 1 <= query.after_seq orelse 0;
            try b.take(gpa, try std.mem.concat(arena, u8, found.items), if (is_whole) null else seq);
        }
        return asks;
    }
};

const all_lines: api.RecordBrowse = .{ .computer = @fromBackingInt(1), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null, .before_seq = null, .search = null };

fn expectExtra(b: *const disk_browser.Browser, first: u64, last: u64) !void {
    try testing.expectEqual(last - first + 1, b.extra.list.items.len);
    for (b.extra.list.items, first..) |*e, seq| try testing.expectEqual(seq, e.at.seq);
}

test "older lines are read from the disk a page at a time, and a search looks through it all" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const lines = try arena.alloc([]const u8, 100);
    for (lines, 1..) |*text, seq| text.* = try line(arena, seq, 1, "fact", "host_reached", if (seq == 6) ",\"host\":\"early\"" else "");
    const disk: Disk = .{ .lines = lines };
    var b: disk_browser.Browser = .{};
    defer b.deinit(gpa);

    _ = b.show(gpa, &all_lines);
    try testing.expect(!b.mayReadMore());
    b.lacks(61);
    // Live, nothing is read until it is asked for.
    try testing.expectEqual(null, b.ask());
    try testing.expect(b.mayReadMore());
    b.readOlder(5);
    try testing.expectEqual(1, try disk.serve(&b));
    try expectExtra(&b, 56, 60);
    b.readOlder(50);
    // Each ask looks through some of the disk, so one page can take several.
    try testing.expectEqual(2, try disk.serve(&b));
    try expectExtra(&b, 6, 60);
    b.readOlder(50);
    _ = try disk.serve(&b);
    try expectExtra(&b, 1, 60);
    try testing.expect(b.reached_start);
    try testing.expect(!b.mayReadMore());
    // The same said again asks for nothing.
    _ = b.show(gpa, &all_lines);
    b.lacks(61);
    try testing.expect(!b.mayReadMore());

    var searched = all_lines;
    searched.search = try .init("early");
    const version = b.version;
    _ = b.show(gpa, &searched);
    try testing.expectEqual(0, b.extra.list.items.len);
    try testing.expect(b.version > version);
    b.lacks(61);
    try testing.expectEqual(3, try disk.serve(&b));
    try expectExtra(&b, 6, 6);
    try testing.expect(b.searched_all);

    // The first page of a receipt's lines that the log lacks is read at once, and no line outside of it.
    var receipt = all_lines;
    receipt.after_seq = 30;
    receipt.before_seq = 51;
    _ = b.show(gpa, &receipt);
    b.lacks(45);
    _ = try disk.serve(&b);
    try expectExtra(&b, 31, 44);

    _ = b.show(gpa, &all_lines);
    b.lacks(61);
    b.readOlder(5);
    b.fail(false);
    try testing.expect(b.mayReadMore());
    b.readOlder(5);
    b.fail(true);
    b.lacks(70);
    try testing.expect(!b.mayReadMore());
}

test "a search that finds nothing looks through the disk once, and goes on from where it stopped" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const lines = try arena.alloc([]const u8, 600);
    for (lines, 1..) |*text, seq| text.* = try line(arena, seq, 1, "fact", "host_reached", "");
    const disk: Disk = .{ .lines = lines, .step = 1 };
    var b: disk_browser.Browser = .{};
    defer b.deinit(gpa);
    var searched = all_lines;
    searched.search = try .init("nowhere");
    _ = b.show(gpa, &searched);
    b.lacks(501);
    // As many asks as a search has, and lines are left.
    const asks = try disk.serve(&b);
    try testing.expect(asks > 100);
    try testing.expect(!b.reached_start);
    const next = b.next.?;
    try testing.expect(next < 501);
    // The log let go of the same lines, as each reading says, and then of more.
    b.lacks(501);
    try testing.expectEqual(null, b.ask());
    b.lacks(511);
    try testing.expectEqual(null, b.ask());
    try testing.expectEqual(next, b.next);
    try testing.expectEqual(disk_browser.Browser.Gap{ .after = 500, .before = 511 }, b.gap);
    while (b.mayReadMore()) {
        b.readOlder(500);
        _ = try disk.serve(&b);
    }
    try testing.expect(b.reached_start);
}

test "lines the log lets go of after the disk was read are read too, once each" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const lines = try arena.alloc([]const u8, 100);
    for (lines, 1..) |*text, seq| text.* = switch (seq) {
        5 => try unread(arena, seq),
        8 => try lineFrom(arena, seq, 1, "{\"inside\":\"kernel_ring\"}", "report", "control", ",\"control\":\"checkpoint_moment\""),
        else => try line(arena, seq, 1, "fact", "host_reached", ""),
    };
    const disk: Disk = .{ .lines = lines };
    var b: disk_browser.Browser = .{};
    defer b.deinit(gpa);
    _ = b.show(gpa, &all_lines);
    // More goes before the first page is asked for: it is read from the latest.
    b.lacks(11);
    b.lacks(21);
    try testing.expectEqual(21, b.next);
    b.readOlder(50);
    _ = try disk.serve(&b);
    // A mark of a moment is not held; a line that does not read is.
    try testing.expectEqual(19, b.extra.list.items.len);
    try testing.expectEqual(null, b.extra.list.items[4].line);
    try testing.expect(b.reached_start);

    b.lacks(31);
    b.lacks(41);
    try testing.expectEqual(disk_browser.Browser.Gap{ .after = 20, .before = 41 }, b.gap);
    b.readOlder(5);
    _ = try disk.serve(&b);
    try testing.expectEqual(disk_browser.Browser.Gap{ .after = 20, .before = 36 }, b.gap);
    // More goes while the gap is read: that is a gap of its own then.
    b.readOlder(50);
    b.lacks(51);
    _ = try disk.serve(&b);
    try testing.expectEqual(null, b.gap);
    try testing.expectEqual(49, b.extra.list.items.len);
    try testing.expectEqual(51, b.covered);

    // Beside a log that holds 45 on, each line shows once, newest first.
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(gpa);
    try read(&f, false, 0, lines[44..]);
    var rows: [8]*const Entry = undefined;
    for ([_]struct { usize, []const u64 }{ .{ 0, &.{ 100, 99, 98, 97, 96, 95, 94, 93 } }, .{ 52, &.{ 48, 47, 46, 45, 44, 43, 42, 41 } }, .{ 92, &.{ 7, 6, 5, 4, 3, 2, 1 } }, .{ 99, &.{} }, .{ 500, &.{} } }) |case| {
        var newest: disk_browser.Newest = .{ .log = f.log.entries.list.items, .extra = b.extra.list.items };
        const shown = newest.window(case[0], &rows);
        try testing.expectEqual(case[1].len, shown.len);
        for (case[1], shown) |seq, e| try testing.expectEqual(seq, e.at.seq);
    }
}

test "the disk's lines held stop at a count, the newest of them kept" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var b: disk_browser.Browser = .{};
    defer b.deinit(bulk);
    _ = b.show(bulk, &all_lines);
    b.lacks(disk_browser.lines_max + 100);
    const fact = try rowOf(false);
    try b.extra.list.ensureUnusedCapacity(bulk, disk_browser.lines_max);
    for (0..disk_browser.lines_max - 3) |i| _ = b.extra.put(bulk, try entryOf(bulk, &fact, .{ .seq = 100 + i }, 1, 'a'));
    b.next = 100;
    b.readOlder(10);
    var page: std.ArrayList(u8) = .empty;
    for (90..100) |seq| try page.appendSlice(arena, try line(arena, seq, 1, "fact", "control", ""));
    try b.take(bulk, page.items, 90);
    try testing.expect(b.is_full);
    try testing.expectEqual(97, b.extra.list.items[0].at.seq);
    try testing.expectEqual(null, b.ask());
    try testing.expect(!b.mayReadMore());
    try testing.expect(!b.reached_start);
}

const by_engine = "{\"engine_event\":1,\"history\":\"000000000000000000000000000000ab\"}";

/// Computer 1, set up, with a checkpoint 1 at line 3 and 2 at line 6, and computer 2, forked from it at 1,
/// with a checkpoint 3 at line 3.
fn forked(p: *Presenter, allocator: std.mem.Allocator) !void {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const pages = [_][]const []const u8{ &.{
        try lineFrom(arena, 1, 1, by_engine, "fact", "computer_added", ",\"computer_id\":1,\"name\":\"a\",\"state\":\"running\",\"network_mode\":\"open\",\"parent_computer\":null,\"parent_checkpoint\":null"),
        try line(arena, 2, 2, "fact", "model_call", ",\"model\":\"opus\""),
        try lineFrom(arena, 3, 3, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true"),
        try line(arena, 4, 4, "fact", "tool_call", ""),
        try unread(arena, 5),
        try lineFrom(arena, 6, 6, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":2,\"parent\":1,\"taken\":true"),
    }, &.{
        try lineFrom(arena, 1, 7, by_engine, "fact", "computer_added", ",\"parent_computer\":1,\"parent_checkpoint\":1"),
        try line(arena, 2, 8, "fact", "file_change", ""),
        try lineFrom(arena, 3, 9, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":3,\"parent\":1,\"taken\":true"),
    } };
    for (pages, [_][]const u8{ "\"c1\"", "\"c2\"" }, 1..) |lines, scope, computer| {
        const f = try p.feedFor(0, computer);
        var reading: Reading = .after(f, 0);
        defer reading.deinit(allocator);
        for (lines) |page| try reading.take(allocator, try std.mem.replaceOwned(u8, arena, page, "\"c1\"", scope));
        try f.settle(allocator, &reading);
    }
}

test "a presenter gives a record's bench and aperture, and a receipt's, cut across a fork" {
    const p: *Presenter = try .open(gpa, "{\"hosts\":[{}]}", .{ .has_workers = false });
    defer _ = p.close(.detach, 0);
    try forked(p, gpa);
    try testing.expectEqual(6, (try p.meta(0, 1)).lines);
    try testing.expect((try p.meta(0, 1)).may_lack_lines);

    var columns: [10]grains.Column = undefined;
    try p.project(&.{ .computer = 1, .t0_ns = 0, .t1_ns = 10 * second, .from_checkpoint = 0, .to_checkpoint = 0, .host = 0, .keeps_later = false }, &columns);
    try expectCounts(&.{ 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 }, &columns, 0);
    try expectCounts(&.{ 0, 0, 0, 0, 1, 0, 0, 0, 0, 0 }, &columns, 1);
    // From the fork's own first line to its checkpoint.
    try p.project(&.{ .computer = 2, .t0_ns = 0, .t1_ns = 10 * second, .from_checkpoint = 1, .to_checkpoint = 3, .host = 0, .keeps_later = false }, &columns);
    try expectCounts(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 0 }, &columns, 2);
    try expectCounts(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &columns, 0);

    var counts: stratum.Counts = undefined;
    var particles: [stratum.slots_max]stratum.Particle = undefined;
    try testing.expectEqual(3, try p.live(0, 1, 10 * second, &counts, &particles));
    try testing.expectEqual(5, particles[0].seq);
    var slots: [stratum.slots_max]stratum.Slot = undefined;
    try testing.expectEqual(12, try p.receipt(0, 1, 0, 1, &counts, &slots));
    try testing.expectEqualSlices(u32, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &counts.of_kind);

    try testing.expectError(error.UnknownComputer, p.meta(0, 3));
    try testing.expectError(error.UnknownComputer, p.meta(1, 1));
    // A line of the stretch does not read, so nothing says where it was cut; and there is no checkpoint 9.
    try testing.expectError(error.UnknownReceipt, p.receipt(0, 1, 0, 9, &counts, &slots));
    for ([_][]const u8{ "", "[]", "{}", "{\"hosts\":{}}", "{\"hosts\":[1]}" }) |bad| try testing.expectError(error.Damaged, Presenter.open(gpa, bad, .{}));
}

test "a receipt that needs a record not held is one whose cut is not known, and one to no checkpoint is none" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const p: *Presenter = try .open(gpa, "{\"hosts\":[{}]}", .{ .has_workers = false });
    defer _ = p.close(.detach, 0);
    const f = try p.feedFor(0, 2);
    for ([_][]const u8{
        try lineFrom(arena, 1, 7, by_engine, "fact", "computer_added", ",\"parent_computer\":1,\"parent_checkpoint\":1"),
        try lineFrom(arena, 2, 9, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":3,\"parent\":1,\"taken\":true"),
    }) |text| try read(f, false, 0, &.{try std.mem.replaceOwned(u8, arena, text, "\"c1\"", "\"c2\"")});
    var counts: stratum.Counts = undefined;
    var slots: [stratum.slots_max]stratum.Slot = undefined;
    var columns: [2]grains.Column = undefined;
    const asked: Bench = .{ .computer = 2, .t0_ns = 0, .t1_ns = 10 * second, .from_checkpoint = 1, .to_checkpoint = 3, .host = 0, .keeps_later = false };
    try testing.expectError(error.UnknownReceipt, p.receipt(0, 2, 1, 3, &counts, &slots));
    try testing.expectError(error.UnknownReceipt, p.project(&asked, &columns));
    var nowhere = asked;
    nowhere.to_checkpoint = 0;
    try testing.expectError(error.UnknownReceipt, p.project(&nowhere, &columns));
    try testing.expectError(error.UnknownReceipt, p.receipt(0, 2, 1, 0, &counts, &slots));
    // Of no computer held, whatever else is wrong.
    try testing.expectError(error.UnknownComputer, p.receipt(0, 9, 1, 0, &counts, &slots));
    try testing.expectError(error.UnknownComputer, p.receipt(4, 2, 1, 3, &counts, &slots));
}

test "a receipt is cut from the lines a log let go of too, by the places its lines name" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const p: *Presenter = try .open(gpa, "{\"hosts\":[{}]}", .{ .has_workers = false });
    defer _ = p.close(.detach, 0);
    const f = try p.feedFor(0, 1);
    const disk = "{\"outside\":\"disk_tap\"}";
    try read(f, false, 0, &.{
        try lineFrom(arena, 1, 1, "{\"outside\":\"recorder\"}", "fact", "mark", ",\"mark\":\"count_open\",\"count\":{\"id\":7,\"source\":" ++ disk ++ "},\"process\":70,\"source_version\":2"),
        try lineFrom(arena, 2, 1, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true"),
    });
    const last = record_log.lines_max;
    try fill(&f.log, 3, last - 1);
    try read(f, false, 0, &.{
        try lineFrom(arena, last, 1, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":2,\"parent\":1,\"taken\":true"),
        // Written after the checkpoint, one change came before it.
        try lineFrom(arena, last + 1, 1, disk, "fact", "file_change", ",\"count\":{\"id\":7,\"n\":1},\"since\":1"),
        try lineFrom(arena, last + 2, 1, disk, "fact", "file_change", ",\"count\":{\"id\":7,\"n\":2},\"since\":2"),
    });
    try testing.expectEqual(2, f.log.let_go.items.len);
    try testing.expectEqual(2, f.log.leftOut().?.last);

    var counts: stratum.Counts = undefined;
    var slots: [stratum.slots_max]stratum.Slot = undefined;
    _ = try p.receipt(0, 1, 0, 2, &counts, &slots);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 1, 0, 0, 0, 0, 0 }, &counts.of_kind);
}

test "a report let go of takes no fact held before it from a receipt" {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const p: *Presenter = try .open(gpa, "{\"hosts\":[{}]}", .{ .has_workers = false });
    defer _ = p.close(.detach, 0);
    const f = try p.feedFor(0, 1);
    try read(f, false, 0, &.{
        try lineFrom(arena, 1, 1, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":1,\"parent\":null,\"taken\":true"),
        try lineFrom(arena, 2, 1, by_engine, "fact", "computer_checkpoint", ",\"checkpoint\":2,\"parent\":1,\"taken\":true"),
        try lineFrom(arena, 3, 1, "{\"inside\":\"kernel_ring\"}", "report", "control", ",\"control\":\"checkpoint_moment\",\"since\":2"),
    });
    const report = try rowOf(true);
    var more: RecordLog = .{};
    defer more.deinit(gpa);
    for (4..record_log.lines_max + 2) |seq| try add(gpa, &more, &report, .{ .seq = seq }, 1, 'a');
    try f.log.reserve(gpa, &more);
    _ = f.log.take(gpa, &more);
    try testing.expectEqual(1, f.log.let_go.items.len);
    try testing.expect(f.log.entries.holds(.{ .seq = 1 }) and !f.log.entries.holds(.{ .seq = 3 }));
    // It still tells where others belong, and is not among those held.
    const record = try f.log.record(arena, 1, null, &.{});
    try testing.expectEqual(3, record.told.lines.len);
    try testing.expectEqual(2, record.held.len);
    for (record.held, 1..) |*l, seq| try testing.expectEqual(seq, l.seq);

    var counts: stratum.Counts = undefined;
    var slots: [stratum.slots_max]stratum.Slot = undefined;
    _ = try p.receipt(0, 1, 1, 2, &counts, &slots);
}

/// Everything a host does with a record that takes memory, in memory of `allocator`.
fn heldAndShown(allocator: std.mem.Allocator) !void {
    const p: *Presenter = try .open(allocator, "{\"hosts\":[{}]}", .{ .has_workers = false });
    defer _ = p.close(.detach, 0);
    try forked(p, allocator);
    const f = try p.feedFor(0, 1);

    var again: Reading = .ofAll(0);
    defer again.deinit(allocator);
    try again.take(allocator, "bad\n");
    try f.settle(allocator, &again);
    try testing.expectEqual(1, f.log.entries.list.items.len);

    var opinions: opinion_log.Reading = try .begin(allocator, &f.opinions, .{ .page = 2, .first = 1, .end_within = 1 });
    defer opinions.deinit(allocator);
    const by = "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,";
    const said = [_][]const u8{ by ++ "\"fact_index\":1,\"fact_line\":1,\"fact_count\":3,\"fact_source\":\"disk_tap\",\"opinion\":{\"unattributed\":\"gap\"}}", by ++ "\"report_index\":1,\"report_n\":1,\"report_count\":3,\"report_source\":\"kernel_ring\",\"opinion\":{\"later\":1}}" };
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    while (opinions.ask()) |ask| try opinions.take(allocator, try answerOf(state.allocator(), &said, ask));
    _ = try f.opinions.settle(allocator, &opinions);

    _ = f.disk.show(allocator, &all_lines);
    f.disk.lacks(9);
    f.disk.readOlder(2);
    try f.disk.take(allocator, "bad\nworse\n", null);
    try testing.expectEqual(2, f.disk.extra.list.items.len);

    var counts: stratum.Counts = undefined;
    var slots: [stratum.slots_max]stratum.Slot = undefined;
    _ = try p.receipt(0, 2, 1, 3, &counts, &slots);
    var columns: [2]grains.Column = undefined;
    try p.project(&.{ .computer = 2, .t0_ns = 0, .t1_ns = 10 * second, .from_checkpoint = 1, .to_checkpoint = 3, .host = 0, .keeps_later = false }, &columns);
}

test "what is held and shown of a record, every allocation failed" {
    try testing.checkAllAllocationFailures(gpa, heldAndShown, .{});
}

test "opinion_log hostile find_end and read do not overflow u64" {
    // 1. Always returning non-empty during find_end terminates with ProtocolViolation at maxInt(u64).
    var r: opinion_log.Reading = try .begin(gpa, &.{}, .{});
    defer r.deinit(gpa);
    var probes: usize = 0;
    var got_violation = false;
    while (r.ask() != null and r.step == .find_end) : (probes += 1) {
        if (probes > 200) return error.NeverEnds;
        r.take(gpa, "x\n") catch |err| {
            try testing.expectEqual(error.ProtocolViolation, err);
            got_violation = true;
            break;
        };
    }
    try testing.expect(got_violation);
    try testing.expectEqual(@as(?opinion_log.Reading.Ask, null), r.ask());

    // 2. If find_end stops cleanly near maxInt(u64) and read receives full pages that would wrap u64,
    // takeLines catches overflow cleanly with ProtocolViolation instead of panicking.
    var r2: opinion_log.Reading = try .begin(gpa, &.{}, .{});
    defer r2.deinit(gpa);
    probes = 0;
    while (r2.ask()) |ask| : (probes += 1) {
        if (probes > 200) return error.NeverEnds;
        if (r2.step != .find_end) break;
        const reply: []const u8 = if (ask.after_line == std.math.maxInt(u64)) "" else "x\n";
        try r2.take(gpa, reply);
    }
    var page: [4096 * 2]u8 = undefined;
    for (0..4096) |i| {
        page[2 * i] = 'x';
        page[2 * i + 1] = '\n';
    }
    got_violation = false;
    for (0..12) |_| {
        if (r2.ask() == null) break;
        r2.take(gpa, &page) catch |err| {
            try testing.expectEqual(error.ProtocolViolation, err);
            got_violation = true;
            break;
        };
    }
    try testing.expect(got_violation);
    try testing.expectEqual(@as(?opinion_log.Reading.Ask, null), r2.ask());
}

test "opinion_log caps aggregate heap verdict string bytes" {
    var state: std.heap.ArenaAllocator = .init(bulk);
    defer state.deinit();
    const arena = state.allocator();
    var held: opinion_log.OpinionLog = .{};
    defer held.deinit(bulk);
    const pad = try arena.alloc(u8, 60 * 1024);
    @memset(pad, 'z');
    var page: std.ArrayList(u8) = .empty;
    // 200 opinions * ~60 KiB = ~12 MiB of heap-allocated .other strings.
    for (1..201) |n| {
        const text = try std.fmt.allocPrint(
            arena,
            "{{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":{d},\"fact_line\":{d},\"fact_count\":3,\"fact_source\":\"disk_tap\",\"opinion\":\"{s}\"}}\n",
            .{ n, n, pad },
        );
        try page.appendSlice(arena, text);
    }
    var r: opinion_log.Reading = try .begin(bulk, &held, .{ .page = 256, .first = 256, .end_within = 16 });
    defer r.deinit(bulk);
    // Drive directly past find_end into read.
    try r.take(bulk, "");
    try r.take(bulk, page.items);
    _ = try held.settle(bulk, &r);
    var total_bytes: usize = 0;
    for (&held.opinions.values) |*of| {
        for (of.items) |o| switch (o.verdict) {
            .fact_unattributed, .report_unverified, .other => |s| total_bytes += s.len,
            .fact_matched, .fact_unverified_touched, .report_matched, .report_mismatch => {},
        };
    }
    try testing.expect(total_bytes <= 8 * 1024 * 1024);
}

test "record_log caps total bytes even under tells-only checkpoint_moment flood" {
    var state: std.heap.ArenaAllocator = .init(bulk);
    defer state.deinit();
    const arena = state.allocator();
    const pad: [32 * 1024]u8 = @splat('Z');
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(bulk);
    // Stream 2,200 telling checkpoint_moment lines (~70 MiB total > 64 MiB bytes_max).
    var page: std.ArrayList(u8) = .empty;
    defer page.deinit(bulk);
    var seq: u64 = 1;
    while (seq <= 2_200) : (seq += 1) {
        const rest = try std.fmt.allocPrint(
            arena,
            ",\"control\":\"checkpoint_moment\",\"since\":1,\"count\":{{\"id\":1,\"n\":{d}}},\"pad\":\"{s}\"",
            .{ seq, &pad },
        );
        try page.appendSlice(bulk, try lineFrom(arena, seq, @intCast(seq), "{\"outside\":\"disk_tap\"}", "fact", "control", rest));
        if (seq % 100 == 0) {
            var reading: Reading = .after(&f, 0);
            defer reading.deinit(bulk);
            try reading.take(bulk, page.items);
            try f.settle(bulk, &reading);
            page.clearRetainingCapacity();
            _ = state.reset(.retain_capacity);
        }
    }
    var let_go_bytes: usize = 0;
    for (f.log.let_go.items) |raw| let_go_bytes += raw.len;
    try testing.expectEqual(let_go_bytes, f.log.let_go_bytes);
    try testing.expect(f.log.totalBytes() <= record_log.bytes_max);
    try testing.expect(f.log.entries.list.items.len > 0);
    try testing.expect(f.log.let_go.items.len > 0);

    // Also verify strictly bounded total bytes under a tiny bytes_limit budget.
    var tiny: RecordLog = .{ .bytes_limit = 4096 };
    defer tiny.deinit(gpa);
    var reader: record_rows.Reader = .{ .after = null };
    for (1..120) |tseq| {
        const text = try lineFrom(arena, tseq, @intCast(tseq), "{\"outside\":\"disk_tap\"}", "fact", "control", ",\"control\":\"checkpoint_moment\",\"since\":1,\"count\":{\"id\":1,\"n\":1}");
        const raw = std.mem.trimEnd(u8, text, "\n");
        const parsed = try reader.next(arena, raw);
        try tiny.entries.list.ensureUnusedCapacity(gpa, 1);
        _ = tiny.put(gpa, try Entry.of(gpa, raw, &parsed));
        try tiny.settle(gpa);
        try testing.expect(tiny.totalBytes() <= 4096);
    }
    try testing.expect(tiny.entries.list.items.len > 0);
    try testing.expect(tiny.let_go.items.len > 0);
    try testing.expect(tiny.let_go_bytes <= 1024);
}

test "aperture next_change_ns coalesces dense 65-line/s bursts to at most 2 wakeups/s" {
    var state: std.heap.ArenaAllocator = .init(bulk);
    defer state.deinit();
    const arena = state.allocator();
    var f: Feed = .{ .computer = 1 };
    defer f.deinit(bulk);
    // 10 seconds at 65 lines/sec (650 lines spaced ~15.384ms apart starting at t = 100s).
    const base_ns: i64 = 100 * second;
    const step_ns: i64 = @divTrunc(second, 65);
    var page: std.ArrayList(u8) = .empty;
    for (0..650) |i| {
        var time_buf: [30]u8 = undefined;
        const ts = io.json.rfc3339(&time_buf, base_ns + @as(i64, @intCast(i)) * step_ns);
        const text = try std.fmt.allocPrint(
            arena,
            "{{\"v\":1,\"seq\":{d},\"prev\":\"{s}\",\"time\":\"{s}\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"model_call\",\"model\":\"m\"}}\n",
            .{ i + 1, &@as([64]u8, @splat('0')), ts },
        );
        try page.appendSlice(arena, text);
    }
    var reading: Reading = .ofAll(base_ns);
    defer reading.deinit(bulk);
    try reading.take(bulk, page.items);
    try f.settle(bulk, &reading);

    // Walk wakeups as lines cross the 5-minute cutoff across the 10-second burst.
    var now_ns: i64 = base_ns + stratum.window_ns;
    var wakeups: usize = 0;
    var counts: stratum.Counts = undefined;
    var particles: [stratum.slots_max]stratum.Particle = undefined;
    while (true) {
        _ = f.live(now_ns, &counts, &particles);
        if (counts.next_change_ns == stratum.never) break;
        try testing.expect(counts.next_change_ns > now_ns);
        now_ns = counts.next_change_ns;
        wakeups += 1;
        if (wakeups > 1_000) return error.TooManyWakeups;
    }
    try testing.expectEqual(@as(u64, 0), counts.total);
    try testing.expect(wakeups <= 20);
}
