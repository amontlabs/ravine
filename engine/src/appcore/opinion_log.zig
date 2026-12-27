//! What a host holds of the matcher's opinions of one computer's lines: the verdict on each line the
//! opinions name, and how far their file was read. The file grows as the record does, and is read on from
//! there, never again from its start.

const std = @import("std");
const io = @import("io");
const receipts = @import("receipts");
const line_places = @import("line_places.zig");
const record_log = @import("record_log.zig");
const record_rows = @import("record_rows.zig");

const json = io.json;
const ObjectMap = std.json.ObjectMap;
const Value = std.json.Value;

/// The verdicts held of one source at least, once it has more: as many as a host holds lines of a record.
const held_min = record_log.lines_max;
/// The most bytes of heap-allocated verdict strings held across all sources of one computer's opinions.
pub const bytes_max = 8 * 1024 * 1024;

/// The sources whose lines the matcher gives opinions of.
const Source = enum { boundary, disk_tap, kernel_ring };

/// What the matcher says of a line. An opinion is never a fact: a report matched stays unverified.
pub const Verdict = union(enum) {
    /// Reports of this run account for the fact.
    fact_matched: u32,
    /// Why the fact is attributed to no run, and why a report was held against no fact.
    fact_unattributed: []const u8,
    fact_unverified_touched,
    report_matched,
    report_mismatch,
    report_unverified: []const u8,
    /// A verdict this build does not know: its word, or what else it is as JSON.
    other: []const u8,

    fn of(gpa: std.mem.Allocator, v: Value, is_report: bool) error{OutOfMemory}!Verdict {
        switch (v) {
            .string => |word| {
                if (is_report and std.mem.eql(u8, word, "matched")) return .report_matched;
                if (is_report and std.mem.eql(u8, word, "mismatch")) return .report_mismatch;
                if (!is_report and std.mem.eql(u8, word, "unverified_touched")) return .fact_unverified_touched;
                return .{ .other = try gpa.dupe(u8, word) };
            },
            .object => |o| {
                if (is_report) {
                    if (receipts.strField(o, "unverified")) |why| return .{ .report_unverified = try gpa.dupe(u8, why) };
                } else {
                    if (receipts.intField(o, "matched")) |run| if (std.math.cast(u32, run)) |id| return .{ .fact_matched = id };
                    if (receipts.strField(o, "unattributed")) |why| return .{ .fact_unattributed = try gpa.dupe(u8, why) };
                }
            },
            .null, .bool, .integer, .float, .number_string, .array => {},
        }
        return .{ .other = try std.json.Stringify.valueAlloc(gpa, v, .{}) };
    }

    fn bytes(verdict: Verdict) usize {
        return switch (verdict) {
            .fact_unattributed, .report_unverified, .other => |text| text.len,
            .fact_matched, .fact_unverified_touched, .report_matched, .report_mismatch => 0,
        };
    }

    fn free(verdict: Verdict, gpa: std.mem.Allocator) void {
        switch (verdict) {
            .fact_unattributed, .report_unverified, .other => |text| gpa.free(text),
            .fact_matched, .fact_unverified_touched, .report_matched, .report_mismatch => {},
        }
    }
};

/// A line of one source, which numbers its own in each of its counts, and the last verdict on it.
const Opinion = struct {
    line: receipts.Counted,
    verdict: Verdict,

    fn isBefore(line: receipts.Counted, o: Opinion) bool {
        return o.line.count < line.count or (o.line.count == line.count and o.line.n < line.n);
    }
};

/// The object the JSON `text` is; null for any other, and for one with a `record_rows.faultOf`, which are no
/// opinions.
fn objectOf(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?ObjectMap {
    const o = json.objectOf(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Damaged => return null,
    };
    return if (record_rows.faultOf(.{ .object = o }, record_rows.depth_max) == null) o else null;
}

/// Whether `o` holds a number of type `T` under `key`.
fn holdsInt(comptime T: type, o: ObjectMap, key: []const u8) bool {
    return if (json.reqInt(T, o, key)) |_| true else |err| switch (err) {
        error.Damaged => false,
    };
}

/// Whose line `l` is, by the name its source gives.
fn sourceOf(l: *const receipts.Line) ?Source {
    const source = line_places.objectOf(l.object.get("source") orelse return null) catch return null;
    return std.meta.stringToEnum(Source, receipts.strField(source, "outside") orelse receipts.strField(source, "inside") orelse return null);
}

/// Whether the matcher gives lines like `l` an opinion: changes on the disk, connections, and what the
/// kernel in the computer reports. A connection refused, and the end of one, are held against no report.
pub fn mayBeAbout(l: *const receipts.Line) bool {
    if (l.object.get("count") == null) return false;
    return switch (sourceOf(l) orelse return false) {
        .disk_tap => l.is_fact and std.mem.eql(u8, l.kind, "file_change"),
        .boundary => {
            if (!l.is_fact or !std.mem.eql(u8, l.kind, "host_reached")) return false;
            const way = receipts.strField(l.object, "way") orelse return true;
            return !std.mem.eql(u8, way, "refused") and !std.mem.eql(u8, way, "closed");
        },
        .kernel_ring => !l.is_fact,
    };
}

pub const OpinionLog = struct {
    /// In the order the lines of each source were numbered.
    opinions: std.EnumArray(Source, std.ArrayList(Opinion)) = .initFill(.empty),
    /// Heap bytes held in verdict strings per source and in aggregate.
    source_bytes: std.EnumArray(Source, usize) = .initFill(0),
    verdict_bytes: usize = 0,
    verdict_bytes_max: usize = bytes_max,
    /// The lines of the file up to where it was read, those that do not read among them.
    lines: u64 = 0,
    /// The last of them as stored, none when empty: the engine leaves empty lines out. The file still goes
    /// on from there only while that line is in its place: what the helper could not write whole is taken
    /// off.
    last: []const u8 = "",

    pub fn deinit(log: *OpinionLog, gpa: std.mem.Allocator) void {
        for (&log.opinions.values) |*of| {
            for (of.items) |o| o.verdict.free(gpa);
            of.deinit(gpa);
        }
        gpa.free(log.last);
        log.* = .{};
    }

    /// The matcher's verdict on `l`, a line of the computer whose opinions these are.
    pub fn about(log: *const OpinionLog, l: *const receipts.Line) ?Verdict {
        const line = receipts.countedOf(l) orelse return null;
        const held = log.opinions.getPtrConst(sourceOf(l) orelse return null).items;
        const i = std.sort.partitionPoint(Opinion, held, line, Opinion.isBefore);
        return if (i < held.len and std.meta.eql(held[i].line, line)) held[i].verdict else null;
    }

    /// Adds the opinion the line `text` of the file is, when it says whose it is and names the line it is
    /// about. A later one of a line takes the place of the one before.
    fn add(log: *OpinionLog, gpa: std.mem.Allocator, arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!void {
        const o = try objectOf(arena, text) orelse return;
        if (receipts.strField(o, "classifier") == null or !holdsInt(u32, o, "version") or !holdsInt(u64, o, "process")) return;
        const is_report = holdsInt(u32, o, "report_index");
        if (!is_report and !holdsInt(u32, o, "fact_index")) return;
        const source, const count, const number = if (is_report) .{ "report_source", "report_count", "report_n" } else .{ "fact_source", "fact_count", "fact_line" };
        const of = std.meta.stringToEnum(Source, receipts.strField(o, source) orelse return) orelse return;
        const line: receipts.Counted = .{ .count = receipts.intField(o, count) orelse return, .n = receipts.intField(o, number) orelse return };
        if (line.n == 0) return;
        const held = log.opinions.getPtr(of);
        try held.ensureUnusedCapacity(gpa, 1);
        log.put(of, gpa, .{ .line = line, .verdict = try .of(gpa, o.get("opinion") orelse return, is_report) });
    }

    fn put(log: *OpinionLog, of: Source, gpa: std.mem.Allocator, new: Opinion) void {
        const new_bytes = new.verdict.bytes();
        if (new_bytes > log.verdict_bytes_max) {
            new.verdict.free(gpa);
            return;
        }
        const held = log.opinions.getPtr(of);
        const i = std.sort.partitionPoint(Opinion, held.items, new.line, Opinion.isBefore);
        if (i < held.items.len and std.meta.eql(held.items[i].line, new.line)) {
            const old_bytes = held.items[i].verdict.bytes();
            log.source_bytes.getPtr(of).* -= old_bytes;
            log.verdict_bytes -= old_bytes;
            held.items[i].verdict.free(gpa);
            held.items[i] = new;
        } else held.insertAssumeCapacity(i, new);
        log.source_bytes.getPtr(of).* += new_bytes;
        log.verdict_bytes += new_bytes;
        // The oldest go once twice as many are held as are kept, so that the rest move few times.
        if (held.items.len >= 2 * held_min) {
            var freed: usize = 0;
            for (held.items[0..held_min]) |o| {
                freed += o.verdict.bytes();
                o.verdict.free(gpa);
            }
            log.source_bytes.getPtr(of).* -= freed;
            log.verdict_bytes -= freed;
            held.replaceRangeAssumeCapacity(0, held_min, &.{});
        }
        log.trimBytes(gpa);
    }

    fn trimBytes(log: *OpinionLog, gpa: std.mem.Allocator) void {
        while (log.verdict_bytes > log.verdict_bytes_max) {
            var victim_source: Source = .boundary;
            var max_bytes: usize = 0;
            for (std.enums.values(Source)) |s| {
                const b = log.source_bytes.get(s);
                if (b > max_bytes) {
                    max_bytes = b;
                    victim_source = s;
                }
            }
            if (max_bytes == 0) break;
            const victim = log.opinions.getPtr(victim_source);
            var freed: usize = 0;
            var drop: usize = 0;
            while (drop < victim.items.len and log.verdict_bytes - freed > log.verdict_bytes_max) : (drop += 1) {
                freed += victim.items[drop].verdict.bytes();
                victim.items[drop].verdict.free(gpa);
            }
            log.source_bytes.getPtr(victim_source).* -= freed;
            log.verdict_bytes -= freed;
            victim.replaceRangeAssumeCapacity(0, drop, &.{});
        }
    }

    /// Takes in what `reading` read to its end, and leaves nothing there. Whether there was anything.
    pub fn settle(log: *OpinionLog, gpa: std.mem.Allocator, reading: *Reading) error{OutOfMemory}!bool {
        const read = &reading.log;
        if (reading.replaces) {
            const changed = log.lines > 0 or read.lines > 0;
            std.mem.swap(OpinionLog, log, read);
            return changed;
        }
        if (read.lines == log.lines) return false;
        for (&log.opinions.values, &read.opinions.values) |*held, *new| try held.ensureUnusedCapacity(gpa, new.items.len);
        for (std.enums.values(Source)) |s| {
            const new = read.opinions.getPtr(s);
            for (new.items) |o| log.put(s, gpa, o);
            new.clearRetainingCapacity();
            read.source_bytes.set(s, 0);
        }
        read.verdict_bytes = 0;
        log.lines = read.lines;
        std.mem.swap([]const u8, &log.last, &read.last);
        return true;
    }
};

/// One reading of a computer's opinions, from what is held of them to the end of their file, some lines at
/// a time so that other reads go in between. A file read for the first time is read from near its end: a
/// host holds the record's newest lines alone.
pub const Reading = struct {
    /// What was read: what follows the lines held, or, when it `replaces` them, all there is to hold.
    log: OpinionLog,
    replaces: bool,
    step: Step,
    sizes: Sizes,
    starts: u8 = 1,

    pub const Sizes = struct {
        /// The lines of one ask.
        page: u32 = 4_096,
        /// About how many lines before the file's end a first reading starts, and how near the end is found.
        first: u64 = 32_768,
        end_within: u64 = 1_024,
    };
    /// A file that is another one each time it is looked at is let go of after so many times.
    const starts_max = 4;

    pub const Ask = struct { after_line: u64, limit: u32 };

    const Step = union(enum) {
        /// The file has a line after line `has`, and none after line `lacks`, when that was seen.
        find_end: struct { has: u64 = 0, lacks: ?u64 = null },
        read,
        ended,
    };

    pub fn begin(gpa: std.mem.Allocator, held: *const OpinionLog, sizes: Sizes) error{OutOfMemory}!Reading {
        const is_first = held.last.len == 0;
        return .{
            .log = .{ .lines = held.lines, .last = try gpa.dupe(u8, held.last), .verdict_bytes_max = held.verdict_bytes_max },
            .replaces = is_first,
            .step = if (is_first) .{ .find_end = .{} } else .read,
            .sizes = sizes,
        };
    }

    pub fn deinit(r: *Reading, gpa: std.mem.Allocator) void {
        r.log.deinit(gpa);
    }

    /// What to ask next; null once the file was read to its end.
    pub fn ask(r: *const Reading) ?Ask {
        return switch (r.step) {
            .find_end => .{ .after_line = r.probed(), .limit = 1 },
            // The last line held comes first in the answer, which shows that the file is still the same.
            .read => .{ .after_line = r.log.lines -| @intFromBool(r.log.last.len > 0), .limit = r.sizes.page },
            .ended => null,
        };
    }

    /// The line to look past for the file's end: twice as far until there is none, then half way between
    /// the two.
    fn probed(r: *const Reading) u64 {
        return switch (r.step) {
            .find_end => |f| if (f.lacks) |lacks| f.has + (lacks - f.has) / 2 else @max(f.has *| 2, r.sizes.first),
            .read, .ended => 0,
        };
    }

    /// Takes the answer to `ask`: lines as stored, one per line.
    pub fn take(r: *Reading, gpa: std.mem.Allocator, page: []const u8) error{ OutOfMemory, ProtocolViolation }!void {
        switch (r.step) {
            .ended => {},
            .find_end => |*f| {
                const at = r.probed();
                if (page.len == 0) {
                    f.lacks = at;
                } else {
                    // A peer claiming lines exist past the last u64 line number violates the protocol.
                    if (at == std.math.maxInt(u64)) {
                        r.step = .ended;
                        return error.ProtocolViolation;
                    }
                    f.has = at;
                }
                const end = f.lacks orelse return;
                // Nothing is half way between two lines that follow one another.
                if (f.has > 0 and end - f.has > @max(r.sizes.end_within, 1)) return;
                r.log.lines = f.has -| r.sizes.first;
                r.step = .read;
            },
            .read => try r.takeLines(gpa, page),
        }
    }

    fn takeLines(r: *Reading, gpa: std.mem.Allocator, page: []const u8) error{ OutOfMemory, ProtocolViolation }!void {
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        // The engine numbers an empty line and leaves it out, so lines before the last held can come first.
        var follows = r.log.last.len == 0;
        var last: []const u8 = "";
        var count: usize = 0;
        var new: u64 = 0;
        var lines = std.mem.tokenizeScalar(u8, page, '\n');
        while (lines.next()) |line| : (count += 1) {
            if (follows) {
                _ = state.reset(.free_all);
                try r.log.add(gpa, state.allocator(), line);
                last = line;
                new += 1;
            } else follows = std.mem.eql(u8, line, r.log.last);
        }
        if (!follows) return r.startOver(gpa);
        if (new > 0) {
            const next_lines = std.math.add(u64, r.log.lines, new) catch |err| switch (err) {
                error.Overflow => {
                    r.step = .ended;
                    return error.ProtocolViolation;
                },
            };
            const kept = try gpa.dupe(u8, last);
            gpa.free(r.log.last);
            r.log.last = kept;
            r.log.lines = next_lines;
        }
        if (count < r.sizes.page or new == 0) r.step = .ended;
    }

    /// The file no longer holds the line read last: the end of it was taken off, and others may have been
    /// written since. What was read of it says nothing now.
    fn startOver(r: *Reading, gpa: std.mem.Allocator) void {
        const max_bytes = r.log.verdict_bytes_max;
        r.log.deinit(gpa);
        r.log.verdict_bytes_max = max_bytes;
        r.replaces = true;
        r.step = if (r.starts == starts_max) .ended else .{ .find_end = .{} };
        r.starts += 1;
    }
};

/// How long to wait before what is not all there yet is read again: longer each time.
pub const Backoff = struct {
    wait_ms: u32 = 500,

    const most_ms = 60_000;

    pub fn next(b: *Backoff) u32 {
        defer b.wait_ms = @min(b.wait_ms * 2, most_ms);
        return b.wait_ms;
    }
};
