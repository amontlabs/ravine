//! What a window shows of one computer's record: the lines held and all that is drawn or said of them,
//! which move on together at the end of a reading, and what the last check of it found.

const std = @import("std");
const engine = @import("engine");
const disk_browser = @import("disk_browser.zig");
const grain = @import("grain.zig");
const history = @import("history.zig");
const opinion_log = @import("opinion_log.zig");
const record_log = @import("record_log.zig");
const record_rows = @import("record_rows.zig");
const stratum = @import("stratum.zig");

const api = engine.api;
const Position = record_log.Position;
const RecordLog = record_log.RecordLog;

/// `RavineFeedMeta`: what changed since it was last asked, by numbers that move on.
pub const Meta = extern struct {
    log_version: u64,
    grain_version: u64,
    /// The highest number read; 0 for none.
    last_seq: u64,
    /// The first moment of every line read; the least there is for none.
    first_ns: i64,
    /// The line a check found wrong; 0 for none.
    bad_seq: u64,
    lines: u32,
    /// The reports held, but for the marks Ravine writes to itself.
    reports: u32,
    /// Moves on when lines of the inner strata came, and which the innermost was; and when a refusal came.
    pulses: u32,
    pulse_stratum: u32,
    denials: u32,
    /// Whether the last check found something wrong, or could not run.
    is_bad: bool,
    is_unchecked: bool,
    /// Older lines were let go, or one held does not read.
    may_lack_lines: bool,
    reserved: u8 = 0,
};

/// What the last check of the record found.
pub const Check = struct {
    /// It did not run to an answer: nothing is known against the record.
    is_unchecked: bool,
    /// The line it found wrong, and how many it looked at.
    bad_seq: ?u64 = null,
    checked_lines: ?u64 = null,
    /// What it failed with; null when it ran to its end.
    failure: ?api.ErrorCode = null,
};

pub const Feed = struct {
    computer: u64,
    /// Whether a reading ever ended: what the first brings is no news.
    is_read: bool = false,
    log: RecordLog = .{},
    log_version: u64 = 0,
    grain: grain.Grain = .{},
    grain_version: u64 = 0,
    /// What History is built from: the events of the lines read last, those let go of since too.
    events: std.ArrayList(history.Item) = .empty,
    opinions: opinion_log.OpinionLog = .{},
    disk: disk_browser.Browser = .{},
    pulses: u32 = 0,
    pulse_stratum: u3 = 0,
    denials: u32 = 0,
    /// When the lines held were read, while none of them says when it was written.
    unplaced_ns: ?i64 = null,
    /// Null once a check found the record whole, and before the first.
    check: ?Check = null,

    pub fn deinit(f: *Feed, gpa: std.mem.Allocator) void {
        f.log.deinit(gpa);
        f.grain.deinit(gpa);
        for (f.events.items) |*item| item.deinit(gpa);
        f.events.deinit(gpa);
        f.opinions.deinit(gpa);
        f.disk.deinit(gpa);
        f.* = undefined;
    }

    /// Forgets the record: the engine has another history, or the computer is gone. Nothing shown takes a
    /// number it had before for that of something new.
    pub fn clear(f: *Feed, gpa: std.mem.Allocator) void {
        const old = f.*;
        f.deinit(gpa);
        f.* = .{ .computer = old.computer, .log_version = old.log_version + 1, .grain_version = old.grain_version + 1, .pulses = old.pulses, .denials = old.denials };
        f.disk.version = old.disk.version + 1;
    }

    /// Takes in what `reading` read to its end. One that failed is never given: its lines come again.
    pub fn settle(f: *Feed, gpa: std.mem.Allocator, reading: *Reading) error{OutOfMemory}!void {
        reading.placeUnread(reading.observed_ns);
        if (!reading.is_whole) {
            try f.log.reserve(gpa, &reading.log);
            // For what comes, or for every line held, when one of them is another now.
            try f.grain.reserve(gpa, f.log.entries.list.items.len + reading.log.entries.list.items.len + reading.grain.bins.items.len + reading.grain.gap_times.items.len);
        }
        try f.events.ensureUnusedCapacity(gpa, reading.events.items.len);

        const shown = f.log.end();
        const change: RecordLog.Change = if (reading.is_whole) whole: {
            const is_other = !reading.log.eql(&f.log);
            std.mem.swap(RecordLog, &f.log, &reading.log);
            for (f.events.items) |*item| item.deinit(gpa);
            f.events.clearRetainingCapacity();
            break :whole if (is_other) .rewritten else .none;
        } else f.log.take(gpa, &reading.log);
        f.settleGrain(reading, change);
        for (reading.events.items) |item| f.addEvent(gpa, item);
        reading.events.clearRetainingCapacity();
        keepNewest(gpa, &f.events);

        const is_unplaced = f.log.entries.list.items.len > 0 and f.log.firstNs() == null;
        f.unplaced_ns = if (is_unplaced) f.unplaced_ns orelse reading.observed_ns else null;
        switch (change) {
            .none => {},
            .added, .rewritten => {
                f.log_version += 1;
                if (f.is_read) f.tellArrivals(shown);
            },
        }
        f.is_read = true;
    }

    fn settleGrain(f: *Feed, reading: *Reading, change: RecordLog.Change) void {
        if (reading.is_whole) {
            if (reading.grain.eql(&f.grain)) return;
            std.mem.swap(grain.Grain, &f.grain, &reading.grain);
        } else switch (change) {
            .rewritten => {
                // Only the lines held say what there is now.
                f.grain.bins.clearRetainingCapacity();
                f.grain.gap_times.clearRetainingCapacity();
                f.grain.width_ns = (grain.Grain{}).width_ns;
                for (f.log.entries.list.items, 0..) |*e, i| f.grain.add(e.kind(), f.log.timeOf(i) orelse reading.observed_ns);
            },
            .none, .added => if (reading.grain.bins.items.len > 0) f.grain.addAll(&reading.grain) else return,
        }
        f.grain_version += 1;
    }

    /// Keeps the events in the order of their lines, one for each.
    fn addEvent(f: *Feed, gpa: std.mem.Allocator, item: history.Item) void {
        var i = f.events.items.len;
        while (i > 0 and f.events.items[i - 1].line.?.seq > item.line.?.seq) i -= 1;
        if (i > 0 and f.events.items[i - 1].line.?.seq == item.line.?.seq) {
            f.events.items[i - 1].deinit(gpa);
            f.events.items[i - 1] = item;
        } else f.events.insertAssumeCapacity(i, item);
    }

    /// Whether the computer took `checkpoint`, as the lines read say.
    pub fn took(f: *const Feed, checkpoint: u64) bool {
        for (f.events.items) |*item| switch (item.event) {
            .computer_checkpoint => |e| if (e.taken and e.checkpoint == checkpoint) return true,
            else => {},
        };
        return false;
    }

    /// Says that the lines held after `shown` came.
    fn tellArrivals(f: *Feed, shown: ?Position) void {
        const items = f.log.entries.list.items;
        var i = items.len;
        var innermost: ?u3 = null;
        var is_denied = false;
        while (i > 0 and if (shown) |at| switch (items[i - 1].at.order(at)) {
            .gt => true,
            .lt, .eq => false,
        } else true) {
            i -= 1;
            const kind = items[i].kind();
            is_denied = is_denied or switch (kind) {
                .denied => true,
                .model, .tool, .file, .host, .report, .gap, .unreadable, .control, .other => false,
            };
            // The strata a refusal and a report are on do not pulse.
            if (kind.stratum()) |s| if (s < 3) {
                innermost = @min(innermost orelse s, s);
            };
        }
        if (innermost) |s| {
            f.pulse_stratum = s;
            f.pulses +%= 1;
        }
        f.denials +%= @intFromBool(is_denied);
    }

    /// Notes what a check of the record found.
    pub fn settleCheck(f: *Feed, answer: union(enum) { checked: api.RecordVerify, failed: api.ErrorCode }) void {
        const before = f.check orelse Check{ .is_unchecked = true };
        switch (answer) {
            .checked => |v| f.check = if (v.ok) null else .{ .is_unchecked = false, .bad_seq = v.first_bad_seq, .checked_lines = v.checked_lines },
            .failed => |code| switch (code) {
                .log_damaged, .state_damaged => {
                    // It says nothing of the line that the last whole check found wrong.
                    f.check = .{ .is_unchecked = false, .bad_seq = before.bad_seq, .checked_lines = before.checked_lines, .failure = code };
                },
                else => if (before.is_unchecked) {
                    // A check that did not run takes nothing back from the last one that did.
                    f.check = .{ .is_unchecked = true, .failure = code };
                },
            },
        }
    }

    pub fn meta(f: *const Feed) Meta {
        return .{
            .log_version = f.log_version,
            .grain_version = f.grain_version,
            .last_seq = f.log.last_seq orelse 0,
            .first_ns = if (f.grain.bins.items.len > 0) f.grain.bins.items[0].first else std.math.minInt(i64),
            .bad_seq = if (f.check) |c| c.bad_seq orelse 0 else 0,
            .lines = @intCast(f.log.entries.list.items.len),
            .reports = @intCast(f.log.entries.visible_reports),
            .pulses = f.pulses,
            .pulse_stratum = f.pulse_stratum,
            .denials = f.denials,
            .is_bad = if (f.check) |c| !c.is_unchecked else false,
            .is_unchecked = if (f.check) |c| c.is_unchecked else false,
            .may_lack_lines = f.log.mayLackLines(),
        };
    }

    /// What the aperture shows at `now_ns` (`stratum.live`).
    pub fn live(f: *const Feed, now_ns: i64, counts: *stratum.Counts, out: *[stratum.slots_max]stratum.Particle) usize {
        return stratum.live(&f.log, f.computer, now_ns, f.unplaced_ns, counts, out);
    }
};

/// Lets go of the oldest of `events`, down to as many as a feed holds.
fn keepNewest(gpa: std.mem.Allocator, events: *std.ArrayList(history.Item)) void {
    const extra = events.items.len -| record_log.lines_max;
    for (events.items[0..extra]) |*item| item.deinit(gpa);
    events.replaceRangeAssumeCapacity(0, extra, &.{});
}

/// One reading of a record, a page at a time, kept apart until its end: nothing of one that fails is shown.
pub const Reading = struct {
    /// It reads the whole record, whose lines then take the place of those held.
    is_whole: bool,
    observed_ns: i64,
    /// It is asked for the lines after `reader.after`.
    reader: record_rows.Reader,
    /// Where the last line taken stands, of those held before too.
    through: ?Position = null,
    /// When the last line read was written, and whether one that cannot be read came before any.
    last_ns: ?i64 = null,
    has_unread: bool = false,
    log: RecordLog = .{},
    grain: grain.Grain = .{},
    events: std.ArrayList(history.Item) = .empty,

    /// One of what follows the lines `f` read.
    pub fn after(f: *const Feed, observed_ns: i64) Reading {
        const held = f.log.entries.list.items.len;
        const read = f.log.readBefore(held);
        return .{
            .is_whole = false,
            .observed_ns = observed_ns,
            .reader = .{ .after = f.log.last_seq },
            .through = f.log.end(),
            .last_ns = if (read > 0) f.log.timeOf(read - 1) else null,
        };
    }

    /// One of the whole record.
    pub fn ofAll(observed_ns: i64) Reading {
        return .{ .is_whole = true, .observed_ns = observed_ns, .reader = .{ .after = null } };
    }

    pub fn deinit(r: *Reading, gpa: std.mem.Allocator) void {
        r.log.deinit(gpa);
        r.grain.deinit(gpa);
        for (r.events.items) |*item| item.deinit(gpa);
        r.events.deinit(gpa);
    }

    /// Takes the next lines of the record, as stored, one per line.
    pub fn take(r: *Reading, gpa: std.mem.Allocator, page: []const u8) error{OutOfMemory}!void {
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        var lines = std.mem.tokenizeScalar(u8, page, '\n');
        while (lines.next()) |raw| {
            try r.log.entries.list.ensureUnusedCapacity(gpa, 1);
            try r.events.ensureUnusedCapacity(gpa, 1);
            // The line's own mark, and that of those before it that had no time.
            try r.grain.reserve(gpa, 2);
            // False when no memory could be kept for the next line, which finds its own.
            _ = state.reset(.{ .retain_with_limit = record_rows.line_memory });
            const read = try r.reader.next(state.allocator(), raw);
            const entry: record_log.Entry = try .of(gpa, raw, &read);
            _ = r.log.put(gpa, entry);
            switch (read) {
                .line => |*l| if (try history.Item.ofLine(gpa, &l.line, l.scope)) |item| r.events.appendAssumeCapacity(item),
                .none => {},
            }
            // One read before is on the bench already.
            if (r.through) |at| switch (entry.at.order(at)) {
                .lt, .eq => continue,
                .gt => {},
            };
            r.through = entry.at;
            if (entry.line) |*l| {
                r.placeUnread(l.row.time_ns);
                r.grain.add(l.kind, l.row.time_ns);
                r.last_ns = l.row.time_ns;
            } else if (r.last_ns) |at| r.grain.add(.unreadable, at) else {
                r.has_unread = true;
            }
        }
        try r.log.settle(gpa);
        keepNewest(gpa, &r.events);
    }

    /// Marks the lines that cannot be read and came before any other at `time_ns`: a mark says that there are
    /// some, and not how many.
    fn placeUnread(r: *Reading, time_ns: i64) void {
        if (r.has_unread) r.grain.add(.unreadable, time_ns);
        r.has_unread = false;
    }
};
