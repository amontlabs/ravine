//! Where the lines of a receipt lie in the records a host holds, cut as the engine cuts it
//! (`Engine.receiptAcross` of `loop/server.zig`): it is bounded by the lines of the checkpoints taken at
//! its ends, along the parents they name, and one that starts on a computer the last was forked from
//! holds, oldest first, that computer's lines up to the checkpoint the way down leaves it at, those of
//! every computer below it, and the last one's up to its end. A host may hold less than the engine: it lets
//! the oldest lines go, and may hold one it cannot read. What it holds then says less, never something else.

const std = @import("std");
const io = @import("io");
const receipts = @import("receipts");
const line_places = @import("line_places.zig");
const record_rows = @import("record_rows.zig");

const json = io.json;
const tap = receipts.tap;
const Causal = receipts.Causal;
const Told = line_places.Told;
const ObjectMap = std.json.ObjectMap;

pub const Answer = struct {
    v: u16 = json.form_version,
    outcome: Outcome,
    /// Of `needs_record`: whose record.
    computer: ?u64 = null,
    /// Of `cut`: oldest first.
    segments: []const Segment = &.{},

    pub const Outcome = enum {
        cut,
        /// The record of a computer is needed and not given.
        needs_record,
        /// The records given do not say.
        unknown,
        /// The receipt is none the engine makes: it starts at a checkpoint of no computer on the way, or
        /// at one taken after the way left its computer.
        not_on_the_way,
    };

    /// Answers `request`, a JSON object: the `computer` the receipt ends on, its last checkpoint `to`, the
    /// checkpoint `from` it starts at, null for the one before, and `records`, those held of the computers
    /// on the way as far as they are known to be needed.
    pub fn of(arena: std.mem.Allocator, request: []const u8) error{ Damaged, OutOfMemory }!Answer {
        const o = try json.objectOf(arena, request);
        const given = try line_places.arrayOf(o, "records");
        const records = try arena.alloc(Record, given.len);
        for (records, given) |*r, v| r.* = try .read(arena, try line_places.objectOf(v));
        return cut(arena, records, try json.reqInt(u64, o, "computer"), try line_places.optInt(o, "from"), try json.reqInt(u64, o, "to"));
    }

    /// The same, asked of `records` read already.
    pub fn cut(arena: std.mem.Allocator, records: []const Record, computer: u64, from: ?u64, to: u64) error{OutOfMemory}!Answer {
        var way: Way = .{ .arena = arena, .records = records };
        way.walk(computer, from, to) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NeedsRecord => .{ .outcome = .needs_record, .computer = way.needed },
            error.UnknownCheckpoint => .{ .outcome = .not_on_the_way },
            error.Unknown, error.Damaged, error.UnknownReceipt => .{ .outcome = .unknown },
        };
        return .{ .outcome = .cut, .segments = try way.segments() };
    }
};

/// The lines of one computer's record in the receipt: after `after`, 0 for the first, up to `through`.
pub const Segment = struct {
    computer: u64,
    after: u64,
    through: u64,
    /// Which of them, and which lines beside, when their places do not say it.
    kept: ?line_places.Kept,
};

/// What a host holds of one computer's record.
pub const Record = struct {
    computer: u64,
    /// Where the computer came from; null when nothing the host holds says so.
    origin: ?record_rows.Origin,
    told: Told,
    /// The lines of `told` that are held: the others were let go to make room.
    held: []const receipts.Line,
    /// The checkpoints taken, by the lines held.
    marks: []const Causal,
    /// The first line held, and the first let go to make room, if any was.
    first: ?u64,
    let_go: ?u64,
    unreadable: []const Unread,

    /// A line held that the host cannot read: its number, or, when it names none, that of the one before.
    pub const Unread = struct { seq: ?u64, after: ?u64 };

    fn read(arena: std.mem.Allocator, o: ObjectMap) error{ Damaged, OutOfMemory }!Record {
        const told: Told = try .read(arena, o);
        const held_from = try json.reqInt(u64, o, "held_from");
        const held = for (told.lines, 0..) |*l, i| {
            if (l.seq >= held_from) break told.lines[i..];
        } else &.{};
        const listed = try line_places.arrayOf(o, "unreadable");
        const unreadable = try arena.alloc(Unread, listed.len);
        for (unreadable, listed) |*u, v| {
            const line = try line_places.objectOf(v);
            u.* = .{ .seq = try line_places.optInt(line, "seq"), .after = try line_places.optInt(line, "after") };
        }
        return .{
            .computer = try json.reqInt(u64, o, "computer"),
            .origin = try originOf(o),
            .told = told,
            .held = held,
            .marks = try receipts.causalMarks(arena, held),
            .first = try line_places.optInt(o, "first"),
            .let_go = try line_places.optInt(o, "let_go"),
            .unreadable = unreadable,
        };
    }

    fn originOf(o: ObjectMap) error{Damaged}!?record_rows.Origin {
        const v = o.get("origin") orelse return null;
        switch (v) {
            .null => return null,
            .bool, .integer, .float, .number_string, .string, .array, .object => {},
        }
        const origin = try line_places.objectOf(v);
        if (origin.get("set_up") != null) return .set_up;
        const fork = try line_places.objectOf(origin.get("fork") orelse return error.Damaged);
        return .{ .fork = .{ .computer = try json.reqInt(u64, fork, "computer"), .checkpoint = try json.reqInt(u64, fork, "checkpoint") } };
    }

    /// Whether a line the host cannot read may lie after line `after` and before line `upto`.
    fn mayLackBetween(r: *const Record, after: u64, upto: u64) bool {
        for (r.unreadable) |u| {
            // One with no number lies just after the line it follows.
            const seq = u.seq orelse (u.after orelse 0) +| 1;
            if (seq > after and (if (u.seq != null) seq < upto else seq <= upto)) return true;
        }
        return false;
    }

    fn seqOf(r: *const Record, mark: Causal) u64 {
        return r.held[mark.mark.index].seq;
    }

    /// The line of the checkpoint `id`, held or let go; 0 when no line given says.
    fn seqOfCheckpoint(r: *const Record, id: u64) u64 {
        if (receipts.causalOf(r.marks, id)) |mark| return r.seqOf(mark);
        return if (r.told.taps.stretchOf(id)) |s| s.seq else 0;
    }
};

/// The way of a receipt, from its end back.
const Way = struct {
    arena: std.mem.Allocator,
    records: []const Record,
    /// Newest first.
    parts: std.ArrayList(Part) = .empty,
    needed: u64 = 0,

    const Error = receipts.AlongError || error{ NeedsRecord, Unknown };

    /// Lines of one record that follow one another, and the stretches they are, oldest first.
    const Part = struct { record: *const Record, after: u64, through: u64, stretches: []const tap.Stretch };

    fn walk(w: *Way, computer: u64, from: ?u64, to: u64) Error!void {
        var record = try w.recordOf(computer);
        const end = receipts.causalOf(record.marks, to) orelse return error.Unknown;
        const start = from orelse return w.addLast(record, end);
        if (receipts.causalOf(record.marks, start)) |mark| return w.addSteps(record, mark, end);

        // Its line may be older than those held, or on a computer this one was forked from.
        var walked: std.ArrayList(u64) = .empty;
        try walked.append(w.arena, computer);
        var top = try w.addWay(record, end);
        // The checkpoint the computer was forked at, when the one above did not take it: that one holds it
        // from another above, which it was forked from at that checkpoint or a later one, since checkpoints
        // are numbered in the order they are taken.
        var through: ?u64 = null;
        while (top != start) {
            const fork = if (record.origin) |origin| switch (origin) {
                .set_up => null,
                .fork => |f| f,
            } else null;
            // The way goes on among the computer's own older lines, not up to where it was forked.
            if (top) |t| if (fork == null or fork.?.checkpoint != t) return w.addOlder(record);
            // At the top of the lineage, `start` was not on the way.
            const above = fork orelse return if (record.origin == null) error.Unknown else error.UnknownCheckpoint;
            if (through) |cp| if (cp > above.checkpoint) return error.UnknownCheckpoint;
            const held = through orelse above.checkpoint;
            if (std.mem.indexOfScalar(u64, walked.items, above.computer) != null) return error.Unknown;
            try walked.append(w.arena, above.computer);
            const parent = try w.recordOf(above.computer);
            if (held == start) return;
            const start_mark = receipts.causalOf(parent.marks, start);
            if (receipts.causalOf(parent.marks, held)) |fork_mark| {
                if (start_mark) |mark| return w.addSteps(parent, mark, fork_mark);
                top = try w.addWay(parent, fork_mark);
                through = null;
            } else {
                // The checkpoint's line is older than those held, which all come after it.
                if (parent.let_go != null and parent.unreadable.len == 0 and start_mark == null) return w.addOlder(parent);
                if (parent.let_go != null or parent.unreadable.len > 0) return error.Unknown;
                // None of its lines is on the way, and a checkpoint it took is after.
                if (start_mark != null) return error.UnknownCheckpoint;
                top = null;
                through = held;
            }
            record = parent;
        }
    }

    fn recordOf(w: *Way, computer: u64) error{NeedsRecord}!*const Record {
        for (w.records) |*r| if (r.computer == computer) return r;
        w.needed = computer;
        return error.NeedsRecord;
    }

    /// Adds the stretch that ends at `end`, from its parent.
    fn addLast(w: *Way, record: *const Record, end: Causal) Error!void {
        // The first checkpoint held may not be the record's first, when older lines were let go.
        if (end.parent == null and record.let_go != null) return error.Unknown;
        const part = try w.partOf(record, end, if (end.parent) |p| record.seqOfCheckpoint(p) else 0);
        if (record.mayLackBetween(part.after, part.through)) return error.Unknown;
        try w.parts.append(w.arena, part);
    }

    /// Adds the stretches from `start`, or from the record's first line, to `end`. Those that follow one
    /// another are one.
    fn addSteps(w: *Way, record: *const Record, start: ?Causal, end: Causal) Error!void {
        const first = w.parts.items.len;
        for (try receipts.stepsTo(w.arena, record.marks, start, end)) |step| {
            const part = try w.partOf(record, step.end, if (step.previous) |p| record.seqOf(p) else 0);
            if (w.parts.items.len > first) {
                const last = &w.parts.items[w.parts.items.len - 1];
                if (last.after == part.through) {
                    last.after = part.after;
                    last.stretches = try std.mem.concat(w.arena, tap.Stretch, &.{ part.stretches, last.stretches });
                    continue;
                }
            }
            try w.parts.append(w.arena, part);
        }
    }

    /// Adds the stretches from the record's first line to `end`, as far back as the lines held say them. The
    /// checkpoint the oldest begins at when its line is older than those held; null when every line of the
    /// way is.
    fn addWay(w: *Way, record: *const Record, end: Causal) Error!?u64 {
        if (record.let_go == null) {
            // The line that cannot be read may be a checkpoint, or say that the computer went back to one.
            if (record.unreadable.len > 0) return error.Unknown;
            w.addSteps(record, null, end) catch |err| switch (err) {
                error.UnknownCheckpoint, error.UnknownReceipt, error.Damaged => return error.Unknown,
                error.OutOfMemory, error.NeedsRecord, error.Unknown => |e| return e,
            };
            return null;
        }
        var at = end;
        for (record.marks) |_| {
            // The oldest checkpoint held names no parent: nothing says what came before.
            const parent = at.parent orelse return error.Unknown;
            const part = try w.partOf(record, at, record.seqOfCheckpoint(parent));
            try w.parts.append(w.arena, part);
            at = receipts.causalOf(record.marks, parent) orelse {
                return if (record.mayLackBetween(part.after, record.seqOf(end))) error.Unknown else parent;
            };
        }
        return error.Unknown;
    }

    /// Adds, for a way that goes on into lines of `record` older than those held, a stretch of the lines let
    /// go: none of its lines is held, which says that lines are missing there.
    fn addOlder(w: *Way, record: *const Record) Error!void {
        const first = record.first orelse return error.Unknown;
        if (first == 0) return error.Unknown;
        const let_go = record.let_go orelse 0;
        // An older report may be held before the first line let go.
        const through = if (let_go > first) let_go else first - 1;
        try w.parts.append(w.arena, .{ .record = record, .after = if (let_go > first) let_go - 1 else 0, .through = through, .stretches = &.{} });
    }

    /// The stretch up to `end`, after line `previous`, or from the line that says the computer went back.
    fn partOf(w: *Way, record: *const Record, end: Causal, previous: u64) Error!Part {
        const through = record.seqOf(end);
        if (previous >= through) return error.Unknown;
        const restored = if (end.restored_at) |i| record.held[i].seq -| 1 else 0;
        const stretch = record.told.taps.stretchOf(end.mark.checkpoint);
        const stretches = try w.arena.dupe(tap.Stretch, if (stretch) |*s| s[0..1] else &.{});
        return .{ .record = record, .after = @max(previous, restored), .through = through, .stretches = stretches };
    }

    /// The parts as the answer gives them, oldest first.
    fn segments(w: *Way) error{OutOfMemory}![]const Segment {
        const out = try w.arena.alloc(Segment, w.parts.items.len);
        var before: ?tap.Stretch = null;
        for (out, 0..) |*segment, i| {
            const part = &w.parts.items[w.parts.items.len - 1 - i];
            if (i > 0 and out[i - 1].computer != part.record.computer) before = null;
            segment.* = .{
                .computer = part.record.computer,
                .after = part.after,
                .through = part.through,
                .kept = try part.record.told.kept(w.arena, part.stretches, before, part.after, part.through),
            };
            if (part.stretches.len > 0) before = part.stretches[part.stretches.len - 1];
        }
        return out;
    }
};

const testing = std.testing;

/// A record written line by line, as a host keeps it.
const Script = struct {
    arena: std.mem.Allocator,
    computer: u64,
    lines: std.ArrayList([]const u8) = .empty,
    last: ?u64 = null,
    /// What the host reads of each line, and the places they name, each once.
    rows: []const std.json.Value = &.{},
    places: []const []const u8 = &.{},

    fn add(s: *Script, source: []const u8, is: []const u8, comptime rest: []const u8, args: anytype) !void {
        const seq = s.lines.items.len + 1;
        const head = try std.fmt.allocPrint(s.arena, "{{\"v\":{s},\"seq\":{d},\"prev\":\"{s}\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c{d}\",\"source\":{s},\"is\":\"{s}\",\"kind\":", .{
            if (std.mem.startsWith(u8, source, "{\"inside\"")) "2" else "1", seq, &@as([64]u8, @splat('0')), s.computer, source, is,
        });
        try s.lines.append(s.arena, try std.mem.concat(s.arena, u8, &.{ head, try std.fmt.allocPrint(s.arena, rest, args), "}" }));
    }

    fn event(s: *Script, comptime rest: []const u8, args: anytype) !void {
        return s.add("{\"engine_event\":1}", "fact", rest, args);
    }

    fn recorder(s: *Script, comptime rest: []const u8, args: anytype) !void {
        return s.add("{\"outside\":\"recorder\"}", "fact", rest, args);
    }

    fn of(s: *Script, w: tap.Which, comptime rest: []const u8, args: anytype) !void {
        const is: []const u8 = switch (w) {
            .boundary, .disk_tap => "fact",
            .kernel_ring, .program_account => "report",
        };
        return s.add(w.json(), is, rest, args);
    }

    fn checkpoint(s: *Script, id: u64, taken: bool, again: bool) !void {
        const parent = if (s.last) |p| try std.fmt.allocPrint(s.arena, "{d}", .{p}) else "null";
        try s.event("\"computer_checkpoint\",\"checkpoint\":{d},\"parent\":{s},\"taken\":{}{s}", .{ id, parent, taken, if (again) ",\"written_again\":true" else "" });
        s.last = id;
    }

    /// Reads the lines, once they are all written.
    fn read(s: *Script) !void {
        var out: std.Io.Writer.Allocating = .init(s.arena);
        try record_rows.write(s.arena, &out.writer, try std.mem.join(s.arena, "\n", s.lines.items), null);
        var rows: std.ArrayList(std.json.Value) = .empty;
        var places: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, out.written(), '\n');
        while (it.next()) |text| {
            const row = try std.json.parseFromSliceLeaky(std.json.Value, s.arena, text, .{});
            try rows.append(s.arena, row);
            const place = try std.json.Stringify.valueAlloc(s.arena, row.object.get("place") orelse continue, .{});
            if (indexOfText(places.items, place) == null) try places.append(s.arena, place);
        }
        s.rows = rows.items;
        s.places = places.items;
    }

    fn indexOfText(texts: []const []const u8, text: []const u8) ?usize {
        for (texts, 0..) |t, i| if (std.mem.eql(u8, t, text)) return i;
        return null;
    }

    /// The record as a host gives it, once it let the lines before `held_from` go.
    fn record(s: *const Script, origin: []const u8, held_from: u64) ![]const u8 {
        var telling: std.ArrayList([]const u8) = .empty;
        for (s.rows, s.lines.items) |row, line| if (row.object.contains("tells")) try telling.append(s.arena, line);
        return std.fmt.allocPrint(s.arena, "{{\"computer\":{d},\"origin\":{s},\"held_from\":{d},\"first\":{d},\"let_go\":{s},\"unreadable\":[],\"lines\":[{s}],\"places\":[{s}]}}", .{
            s.computer, origin, held_from, held_from, if (held_from > 1) "1" else "null", try std.mem.join(s.arena, ",", telling.items), try std.mem.join(s.arena, ",", s.places),
        });
    }

    /// The lines of `segment`, as a host lists them by what the answer says.
    fn linesIn(s: *const Script, out: *std.ArrayList(u64), segment: *const Segment) !void {
        for (s.rows, 1..) |row, seq| {
            const is_in = seq > segment.after and seq <= segment.through;
            const held = if (segment.kept) |*kept| held: {
                if (row.object.contains("moment")) break :held false;
                if (row.object.get("place")) |place| {
                    const at = indexOfText(s.places, try std.json.Stringify.valueAlloc(s.arena, place, .{})).?;
                    for (kept.places) |p| if (p[0] == at) break :held seq >= p[1];
                    break :held false;
                }
                if (std.mem.indexOfScalar(u64, kept.with, seq) != null) break :held true;
                break :held is_in and std.mem.indexOfScalar(u64, kept.without, seq) == null;
            } else is_in;
            if (held) try out.append(s.arena, seq);
        }
    }
};

fn cutOf(arena: std.mem.Allocator, computer: u64, from: ?u64, to: u64, records: []const []const u8) !Answer {
    const start = if (from) |f| try std.fmt.allocPrint(arena, "{d}", .{f}) else "null";
    return .of(arena, try std.fmt.allocPrint(arena, "{{\"computer\":{d},\"from\":{s},\"to\":{d},\"records\":[{s}]}}", .{ computer, start, to, try std.mem.join(arena, ",", records) }));
}

const set_up = "{\"set_up\":{}}";

/// Writes a history of one computer: its helpers and their sources' counts, lost and opened again, files
/// and requests, marks, gaps, lines the record lost, checkpoints, and going back to them.
fn randomHistory(s: *Script, random: std.Random) !void {
    try s.event("\"computer_added\",\"parent_computer\":null,\"parent_checkpoint\":null", .{});
    try s.event("\"computer_state\",\"state\":\"running\"", .{});
    var process: u64 = 70;
    var count: u64 = 0;
    var opened: [2]?u64 = @splat(null);
    var n: u64 = 1;
    var newest: u64 = 0;
    for (0..random.intRangeAtMost(usize, 8, 60)) |_| {
        const which: usize = random.uintLessThan(usize, 2);
        const w: tap.Which = if (which == 0) .disk_tap else .boundary;
        const since = newest -| random.uintLessThan(u64, 2);
        n += 1;
        switch (random.uintLessThan(u8, 20)) {
            0, 1, 16, 17 => {
                count += 1;
                opened[which] = count;
                try s.recorder("\"mark\",\"mark\":\"count_open\",\"count\":{{\"id\":{d},\"source\":{s}}},\"process\":{d},\"source_version\":2", .{ count, w.json(), process });
            },
            2, 3, 4, 18, 19 => if (opened[which]) |c| try s.of(w, "\"file_change\",\"count\":{{\"id\":{d},\"n\":{d}}},\"since\":{d}", .{ c, n, since }),
            5, 12, 13, 14, 15 => if (opened[which]) |c| try s.of(w, "\"control\",\"control\":\"checkpoint_moment\",\"since\":{d},\"count\":{{\"id\":{d},\"n\":{d}}},\"unread\":{}", .{ newest, c, n, random.boolean() }),
            6, 7 => if (opened[which]) |c| try s.recorder("\"gap\",\"count\":{{\"id\":{d}}},\"first\":{d},\"missing\":{s}", .{ c, n, if (random.boolean()) "2" else "null" }),
            8 => {
                try s.event("\"operation_started\",\"operation_kind\":\"create_checkpoint\"", .{});
                newest += 1;
                try s.checkpoint(newest, true, false);
            },
            9 => {
                newest += 1;
                try s.checkpoint(newest, true, false);
            },
            10 => if (newest > 1) {
                // A restore: what is there is saved first.
                try s.event("\"operation_started\",\"operation_kind\":\"restore_checkpoint\"", .{});
                newest += 1;
                try s.checkpoint(newest, true, false);
                try s.checkpoint(random.intRangeLessThan(u64, 1, newest), false, false);
                process += 1;
            },
            11 => {
                // The record lost its last lines, a checkpoint's among them: the engine writes that again.
                try s.recorder("\"gap\",\"named\":\"segment\",\"first_line\":{d}", .{s.lines.items.len + 1});
                newest += 1;
                try s.checkpoint(newest, true, true);
            },
            else => unreachable,
        }
    }
    newest += 1;
    try s.checkpoint(newest, true, false);
}

test "a host's receipt holds the lines the engine's does, whatever two checkpoints it is between" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var cuts: usize = 0;
    var gaps: usize = 0;
    var again: usize = 0;
    for (0..60) |seed| {
        _ = state.reset(.retain_capacity);
        const arena = state.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        var s: Script = .{ .arena = arena, .computer = 1 };
        try randomHistory(&s, prng.random());
        try s.read();
        const lines = try receipts.parseLines(arena, try std.mem.join(arena, "\n", s.lines.items));
        const all = try receipts.causalMarks(arena, lines);
        const record = try s.record(set_up, 1);
        for (all) |to| for (0..all.len + 1) |f| {
            const from: ?u64 = if (f == 0) null else all[f - 1].mark.checkpoint;
            const answer = try cutOf(arena, 1, from, to.mark.checkpoint, &.{record});
            errdefer std.debug.print("seed {d}, from {?d} to {d}\n", .{ seed, from, to.mark.checkpoint });
            const engine = receipts.receiptAlong(arena, "c1", lines, all, from, to.mark.checkpoint) catch |err| {
                try testing.expectEqual(error.UnknownCheckpoint, err);
                try testing.expectEqual(.not_on_the_way, answer.outcome);
                continue;
            };
            try testing.expectEqual(.cut, answer.outcome);
            var mine: std.ArrayList(u64) = .empty;
            for (answer.segments) |*segment| {
                try s.linesIn(&mine, segment);
                const kept = segment.kept orelse continue;
                gaps += kept.with.len + kept.without.len;
                for (kept.places) |place| again += @intFromBool(place[1] > 0);
            }
            var its: std.ArrayList(u64) = .empty;
            for (engine.lines) |l| try its.append(arena, l.seq);
            std.mem.sort(u64, mine.items, {}, std.sort.asc(u64));
            std.mem.sort(u64, its.items, {}, std.sort.asc(u64));
            try testing.expectEqualSlices(u64, its.items, mine.items);
            cuts += 1;
        };
    }
    // Gaps told elsewhere than where their lines are came, and lines sent again among those of a place.
    try testing.expect(cuts > 500 and gaps > 50 and again > 20);
}

test "a receipt across a fork holds the lines of each computer on the way, and asks for the records it needs" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var base: Script = .{ .arena = arena, .computer = 1 };
    for (1..4) |id| {
        try base.checkpoint(id, true, false);
        try base.event("\"computer_state\",\"state\":\"running\"", .{});
    }
    try base.read();
    // Forked at #2, from which the base went on to #3.
    var fork: Script = .{ .arena = arena, .computer = 2, .last = 2 };
    try fork.event("\"computer_state\",\"state\":\"running\"", .{});
    try fork.checkpoint(4, true, false);
    try fork.read();
    const above = try base.record(set_up, 1);
    const own = try fork.record("{\"fork\":{\"computer\":1,\"checkpoint\":2}}", 1);

    try testing.expectEqualDeep(Answer{ .outcome = .needs_record, .computer = 2 }, try cutOf(arena, 2, 1, 4, &.{}));
    try testing.expectEqualDeep(Answer{ .outcome = .needs_record, .computer = 1 }, try cutOf(arena, 2, 1, 4, &.{own}));
    const from_fork: Segment = .{ .computer = 2, .after = 0, .through = 2, .kept = null };
    try testing.expectEqualDeep(Answer{ .outcome = .cut, .segments = &.{ .{ .computer = 1, .after = 1, .through = 3, .kept = null }, from_fork } }, try cutOf(arena, 2, 1, 4, &.{ own, above }));
    try testing.expectEqualDeep(Answer{ .outcome = .cut, .segments = &.{from_fork} }, try cutOf(arena, 2, 2, 4, &.{ own, above }));
    // Taken of the base after the fork; of no computer on the way; and of a computer nothing says the origin of.
    for ([_]u64{ 3, 9 }) |from| try testing.expectEqual(.not_on_the_way, (try cutOf(arena, 2, from, 4, &.{ own, above })).outcome);
    try testing.expectEqual(.unknown, (try cutOf(arena, 2, 1, 4, &.{ try fork.record("null", 1), above })).outcome);
    try testing.expectEqual(.unknown, (try cutOf(arena, 2, null, 9, &.{own})).outcome);

    // The base let the lines of #1 and #2 go: what it holds of the way is none, and it says so.
    const short = try base.record(set_up, 4);
    try testing.expectEqualDeep(Answer{ .outcome = .cut, .segments = &.{ .{ .computer = 1, .after = 0, .through = 3, .kept = null }, from_fork } }, try cutOf(arena, 2, 1, 4, &.{ own, short }));
    // Its own receipt still begins at #2, whose line it read before.
    try testing.expectEqualDeep(Answer{ .outcome = .cut, .segments = &.{.{ .computer = 1, .after = 3, .through = 5, .kept = null }} }, try cutOf(arena, 1, null, 3, &.{short}));
    // A line it cannot read may be a checkpoint, on the way or after it.
    for ([_]struct { []const u8, Answer.Outcome }{ .{ "{\"seq\":4,\"after\":null}", .unknown }, .{ "{\"seq\":null,\"after\":4}", .unknown }, .{ "{\"seq\":6,\"after\":null}", .cut } }) |case| {
        const unread = try std.mem.replaceOwned(u8, arena, above, "\"unreadable\":[]", try std.fmt.allocPrint(arena, "\"unreadable\":[{s}]", .{case[0]}));
        try testing.expectEqual(case[1], (try cutOf(arena, 1, null, 3, &.{unread})).outcome);
    }
    for ([_][]const u8{ "", "[]", "{}", "{\"computer\":1,\"to\":1,\"records\":[{}]}", "{\"computer\":1,\"to\":-1,\"records\":[]}" }) |bad| {
        try testing.expectError(error.Damaged, Answer.of(arena, bad));
    }
}

test "the files since the last checkpoint are those that name it, and a gap counts where it reaches" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var s: Script = .{ .arena = arena, .computer = 1 };
    try s.event("\"computer_state\",\"state\":\"running\"", .{});
    for ([_]struct { u64, tap.Which }{ .{ 7, .disk_tap }, .{ 8, .boundary } }) |count| {
        try s.recorder("\"mark\",\"mark\":\"count_open\",\"count\":{{\"id\":{d},\"source\":{s}}},\"process\":70,\"source_version\":2", .{ count[0], count[1].json() });
    }
    try s.of(.disk_tap, "\"control\",\"control\":\"checkpoint_moment\",\"since\":0,\"count\":{{\"id\":7,\"n\":1}}", .{});
    try s.of(.disk_tap, "\"file_change\",\"since\":0,\"count\":{{\"id\":7,\"n\":2}}", .{});
    try s.event("\"operation_started\",\"operation_kind\":\"create_checkpoint\"", .{});
    try s.checkpoint(1, true, false);
    // The gap stands after the checkpoint and before its mark: what is missing is from before it.
    try s.recorder("\"gap\",\"count\":{{\"id\":7}},\"first\":3,\"missing\":2", .{});
    try s.of(.disk_tap, "\"control\",\"control\":\"checkpoint_moment\",\"since\":1,\"count\":{{\"id\":7,\"n\":5}}", .{});
    try s.of(.disk_tap, "\"file_change\",\"since\":1,\"count\":{{\"id\":7,\"n\":6}}", .{});
    try s.recorder("\"gap\",\"count\":{{\"id\":8}},\"first\":1,\"missing\":2", .{});
    try s.read();
    const files: line_places.Files = try .of(arena, try s.record(set_up, 1));
    try testing.expectEqualDeep(line_places.Files{
        .at = .{ .checkpoint = 1, .seq = 7 },
        .since = .{ .places = &.{.{ 1, 0 }}, .with = &.{}, .without = &.{8} },
        .gaps = &.{8},
        .other_counts = &.{8},
    }, files);
    // Nothing said yet: every line is where it stands.
    var none: Script = .{ .arena = arena, .computer = 1 };
    try none.read();
    try testing.expectEqualDeep(line_places.Files{ .at = null, .since = null, .gaps = &.{}, .other_counts = &.{} }, try line_places.Files.of(arena, try none.record(set_up, 1)));
}

test "a receipt from the first of all lines, numbered 0, starts at the record's start" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const zeros: [64]u8 = @splat('0');
    const line = "{{\"v\":1,\"seq\":{d},\"prev\":\"{s}\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"engine_event\":1}},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":{d},\"parent\":1,\"taken\":{}}}";
    const record = try std.fmt.allocPrint(arena, "{{\"computer\":1,\"origin\":{{\"set_up\":{{}}}},\"held_from\":0,\"first\":0,\"let_go\":null,\"unreadable\":[],\"lines\":[" ++ line ++ "," ++ line ++ "],\"places\":[]}}", .{ 0, &zeros, 1, false, 1, &zeros, 2, true });
    const answer = try cutOf(arena, 1, null, 2, &.{record});
    try testing.expectEqual(Answer.Outcome.cut, answer.outcome);
    try testing.expectEqual(0, answer.segments[0].after);
}
