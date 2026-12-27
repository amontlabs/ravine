//! The lines a host holds of one computer's record: its newest, within a count and a size, the oldest
//! reports let go before any fact.

const std = @import("std");
const receipts = @import("receipts");
const grain = @import("grain.zig");
const line_places = @import("line_places.zig");
const receipt_cut = @import("receipt_cut.zig");
const record_rows = @import("record_rows.zig");
const stratum = @import("stratum.zig");

const Kind = grain.Kind;
const Place = record_rows.Place;

/// The most lines held, and the most bytes of them as stored: a few lines of a megabyte each must not
/// take the memory that `lines_max` short ones would not.
pub const lines_max = 10_000;
pub const bytes_max = 64 * 1024 * 1024;
/// One part in so many of each is the reports' own. Past it the oldest report goes before any fact does: a
/// kernel reports more of one boot than a host holds, and what Ravine saw itself must not make room for it.
const report_share = 4;
/// At most one part in so many of `bytes_limit` is kept for evicted telling lines (`let_go`), so a flood of
/// `tells` lines (`checkpoint_moment` etc.) can neither grow heap unboundedly nor starve live `entries`.
const let_go_share = 4;

/// Where a line stands in its record: at its own number, or, for one that names none, after the line it
/// follows, in the order read. The recorder numbers lines from 1, so 0 is the start of the record.
pub const Position = struct {
    seq: u64,
    sub: u64 = 0,

    pub fn order(a: Position, b: Position) std.math.Order {
        return switch (std.math.order(a.seq, b.seq)) {
            .eq => std.math.order(a.sub, b.sub),
            .lt => .lt,
            .gt => .gt,
        };
    }
};

pub const Entry = struct {
    at: Position,
    /// The line as stored, then the name the aperture gives it (`stratum.nameOf`).
    text: []const u8,
    raw_len: usize,
    /// Null for a line no version of the record holds.
    line: ?Line,

    const Line = struct { row: record_rows.Row, kind: Kind };

    /// What is held of the line `stored`, read as `read`, in memory of its own.
    pub fn of(gpa: std.mem.Allocator, stored: []const u8, read: *const record_rows.Read) error{OutOfMemory}!Entry {
        switch (read.*) {
            .line => |*l| {
                const shown_as: Kind = .of(&l.row, receipts.kindOf(&l.line));
                var buf: [stratum.name_max]u8 = undefined;
                const text = try std.mem.concat(gpa, u8, &.{ stored, stratum.nameOf(&buf, shown_as, &l.line) });
                return .{ .at = .{ .seq = l.row.seq }, .text = text, .raw_len = stored.len, .line = .{ .row = l.row, .kind = shown_as } };
            },
            .none => |*none| {
                const at: Position = if (none.seq) |seq| .{ .seq = seq } else .{ .seq = none.after orelse 0, .sub = 1 + none.ordinal };
                return .{ .at = at, .text = try gpa.dupe(u8, stored), .raw_len = stored.len, .line = null };
            },
        }
    }

    pub fn raw(e: *const Entry) []const u8 {
        return e.text[0..e.raw_len];
    }

    pub fn name(e: *const Entry) []const u8 {
        return e.text[e.raw_len..];
    }

    pub fn kind(e: *const Entry) Kind {
        return if (e.line) |*l| l.kind else .unreadable;
    }

    /// Whether a program said it. One that cannot be read may be a fact, and is held as one.
    fn isReport(e: *const Entry) bool {
        return if (e.line) |*l| switch (l.row.query) {
            .report => true,
            .model_call, .tool_call, .file_change, .host_reached, .gap, .control => false,
        } else false;
    }

    fn isVisibleReport(e: *const Entry) bool {
        return e.isReport() and e.line.?.row.moment == null;
    }

    /// Whether it says where other lines belong.
    fn tells(e: *const Entry) bool {
        return if (e.line) |*l| l.row.tells != null else false;
    }
};

/// Lines of one record, oldest first, each place once.
pub const Entries = struct {
    list: std.ArrayList(Entry) = .empty,
    /// The bytes of them all as stored, how many cannot be read, and how many are reports a person is told
    /// of, which the marks of moments are not: a window asks as often as it draws.
    bytes: usize = 0,
    unreadable: usize = 0,
    visible_reports: usize = 0,

    pub fn deinit(e: *Entries, gpa: std.mem.Allocator) void {
        for (e.list.items) |*entry| gpa.free(entry.text);
        e.list.deinit(gpa);
        e.* = .{};
    }

    /// The index of the first that stands at `at` or after.
    pub fn from(e: *const Entries, at: Position) usize {
        return std.sort.partitionPoint(Entry, e.list.items, at, struct {
            fn isBefore(place: Position, entry: Entry) bool {
                return switch (entry.at.order(place)) {
                    .lt => true,
                    .eq, .gt => false,
                };
            }
        }.isBefore);
    }

    pub fn holds(e: *const Entries, at: Position) bool {
        const i = e.from(at);
        return i < e.list.items.len and switch (e.list.items[i].at.order(at)) {
            .eq => true,
            .lt, .gt => false,
        };
    }

    pub fn last(e: *const Entries) ?*const Entry {
        return if (e.list.items.len > 0) &e.list.items[e.list.items.len - 1] else null;
    }

    fn countIn(e: *Entries, entry: *const Entry) void {
        e.bytes += entry.raw_len;
        e.unreadable += @intFromBool(entry.line == null);
        e.visible_reports += @intFromBool(entry.isVisibleReport());
    }

    fn countOut(e: *Entries, entry: *const Entry) void {
        e.bytes -= entry.raw_len;
        e.unreadable -= @intFromBool(entry.line == null);
        e.visible_reports -= @intFromBool(entry.isVisibleReport());
    }

    /// Forgets every line, whose text is another's now.
    fn handOver(e: *Entries) void {
        e.list.clearRetainingCapacity();
        e.* = .{ .list = e.list };
    }

    /// Puts `entry` in its place, in room reserved; what stood there goes. Whether that changed anything.
    pub fn put(e: *Entries, gpa: std.mem.Allocator, entry: Entry) bool {
        e.countIn(&entry);
        const i = e.from(entry.at);
        if (i == e.list.items.len or switch (e.list.items[i].at.order(entry.at)) {
            .eq => false,
            .lt, .gt => true,
        }) {
            e.list.insertAssumeCapacity(i, entry);
            return true;
        }
        const old = e.list.items[i];
        defer gpa.free(old.text);
        e.countOut(&old);
        e.list.items[i] = entry;
        return !std.mem.eql(u8, old.raw(), entry.raw());
    }
};

/// The span that lines let go of lie in. Lines held may lie in it too: a fact stays where the reports
/// around it went.
pub const Span = struct {
    first: u64,
    last: u64,
    from_ns: i64,
    to_ns: i64,

    fn around(a: ?Span, b: Span) Span {
        const s = a orelse return b;
        return .{ .first = @min(s.first, b.first), .last = @max(s.last, b.last), .from_ns = @min(s.from_ns, b.from_ns), .to_ns = @max(s.to_ns, b.to_ns) };
    }
};

pub const RecordLog = struct {
    entries: Entries = .{},
    /// Where the facts let go of lie, lines that cannot be read among them, and the reports.
    facts_left_out: ?Span = null,
    reports_left_out: ?Span = null,
    /// The highest number read, of a line let go of too: a read goes on after it.
    last_seq: ?u64 = null,
    /// Whether no line held was written before the one ahead of it: a clock can step back.
    timestamps_monotonic: bool = true,
    /// Of the lines let go of, those that say where others belong, each as stored, and where the computer
    /// came from. A gap, and a log written back, say nothing of another line, and a computer can make any
    /// number of them.
    let_go: std.ArrayList([]const u8) = .empty,
    /// Bytes held in `let_go`, counted together with `entries.bytes` against `bytes_limit`.
    let_go_bytes: usize = 0,
    bytes_limit: usize = bytes_max,
    origin_let_go: ?record_rows.Origin = null,

    pub fn totalBytes(log: *const RecordLog) usize {
        return log.entries.bytes + log.let_go_bytes;
    }

    pub fn deinit(log: *RecordLog, gpa: std.mem.Allocator) void {
        log.entries.deinit(gpa);
        for (log.let_go.items) |raw| gpa.free(raw);
        log.let_go.deinit(gpa);
        log.* = .{};
    }

    /// Where the lines let go of lie; null when none was.
    pub fn leftOut(log: *const RecordLog) ?Span {
        return Span.around(log.facts_left_out, log.reports_left_out orelse return log.facts_left_out);
    }

    /// Where the lines read end, whether or not the last is held; null before the first.
    pub fn end(log: *const RecordLog) ?Position {
        const held = if (log.entries.last()) |e| e.at else null;
        const read: Position = .{ .seq = log.last_seq orelse return held };
        return if (held) |at| switch (at.order(read)) {
            .gt => at,
            .lt, .eq => read,
        } else read;
    }

    /// Whether lines let go of may lie after line `after`, up to line `through`.
    pub fn isCut(log: *const RecordLog, after: u64, through: u64) bool {
        const out = log.leftOut() orelse return false;
        return log.firstRead() == null or (out.last > after and out.first <= through);
    }

    /// Whether lines of the record may be missing from those read.
    pub fn mayLackLines(log: *const RecordLog) bool {
        return log.entries.unreadable > 0 or log.leftOut() != null;
    }

    /// Where the computer came from, as its record says.
    pub fn origin(log: *const RecordLog) ?record_rows.Origin {
        if (log.origin_let_go) |o| return o;
        for (log.entries.list.items) |*e| if (e.line) |*l| if (l.row.origin) |o| return o;
        return null;
    }

    /// Whether both hold the same lines, and the same of what they let go of.
    pub fn eql(a: *const RecordLog, b: *const RecordLog) bool {
        const x = a.entries.list.items;
        const y = b.entries.list.items;
        if (x.len != y.len or !std.meta.eql(a.leftOut(), b.leftOut()) or !std.meta.eql(a.origin(), b.origin())) return false;
        for (x, y) |*e, *f| {
            const same_pos = switch (e.at.order(f.at)) {
                .eq => true,
                .lt, .gt => false,
            };
            if (!same_pos or !std.mem.eql(u8, e.raw(), f.raw())) return false;
        }
        return true;
    }

    /// One past the index of the line read that is nearest before index `i`; 0 when there is none.
    pub fn readBefore(log: *const RecordLog, i: usize) usize {
        var at = i;
        while (at > 0 and log.entries.list.items[at - 1].line == null) at -= 1;
        return at;
    }

    fn firstRead(log: *const RecordLog) ?*const Entry {
        for (log.entries.list.items) |*e| if (e.line != null) return e;
        return null;
    }

    /// When the first line read of those held was written.
    pub fn firstNs(log: *const RecordLog) ?i64 {
        return if (log.firstRead()) |e| e.line.?.row.time_ns else null;
    }

    /// When the line at index `i` was written. One that cannot be read has a place alone: its time is that of
    /// the line read before it, or else of the first. Null when no line held is read.
    pub fn timeOf(log: *const RecordLog, i: usize) ?i64 {
        const at = log.readBefore(i + 1);
        return if (at > 0) log.entries.list.items[at - 1].line.?.row.time_ns else log.firstNs();
    }

    /// Puts `entry` in its place, in room reserved, and owns it. Whether that changed anything. The bounds may
    /// be passed until `settle`.
    pub fn put(log: *RecordLog, gpa: std.mem.Allocator, entry: Entry) bool {
        const held = log.entries.list.items.len;
        const is_last = if (log.entries.last()) |l| switch (entry.at.order(l.at)) {
            .gt => true,
            .lt, .eq => false,
        } else true;
        if (is_last) if (entry.line) |*l| {
            const before = log.readBefore(held);
            if (before > 0 and log.entries.list.items[before - 1].line.?.row.time_ns > l.row.time_ns) log.timestamps_monotonic = false;
        };
        if (entry.at.sub == 0) log.last_seq = @max(log.last_seq orelse 0, entry.at.seq);
        const changed = log.entries.put(gpa, entry);
        if (!is_last and changed) log.timestamps_monotonic = log.isMonotonic();
        return changed;
    }

    fn isMonotonic(log: *const RecordLog) bool {
        var before: i64 = std.math.minInt(i64);
        for (log.entries.list.items) |*e| if (e.line) |*l| {
            if (l.row.time_ns < before) return false;
            before = l.row.time_ns;
        };
        return true;
    }

    fn telling(log: *const RecordLog) usize {
        var count: usize = 0;
        for (log.entries.list.items) |*e| count += @intFromBool(e.tells());
        return count;
    }

    /// Lets lines go until both bounds hold.
    pub fn settle(log: *RecordLog, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        try log.let_go.ensureUnusedCapacity(gpa, log.telling());
        log.leaveOut(gpa);
    }

    /// Makes room for `more`: `take` then cannot fail.
    pub fn reserve(log: *RecordLog, gpa: std.mem.Allocator, more: *const RecordLog) error{OutOfMemory}!void {
        try log.entries.list.ensureUnusedCapacity(gpa, more.entries.list.items.len);
        try log.let_go.ensureUnusedCapacity(gpa, log.telling() + more.telling() + more.let_go.items.len);
    }

    /// What lines taken in made of those held: the same, more of them, or others in their place.
    pub const Change = enum { none, added, rewritten };

    /// Takes in the lines read since, `more`, in room reserved, and leaves none there.
    pub fn take(log: *RecordLog, gpa: std.mem.Allocator, more: *RecordLog) Change {
        const was_end = log.end();
        // A line let go of on the way that stands among those held may be another now.
        var change: Change = if (more.leftOut()) |out| (if (was_end != null and out.first <= was_end.?.seq) .rewritten else .added) else .none;
        for (more.entries.list.items) |entry| if (log.put(gpa, entry)) {
            const is_new = if (was_end) |at| switch (entry.at.order(at)) {
                .gt => true,
                .lt, .eq => false,
            } else true;
            if (!is_new) change = .rewritten else switch (change) {
                .none => change = .added,
                .added, .rewritten => {},
            }
        };
        more.entries.handOver();
        switch (change) {
            .rewritten => {
                // What was let go of before says nothing of the lines there now.
                for (log.let_go.items) |raw| gpa.free(raw);
                log.let_go.clearRetainingCapacity();
                log.let_go_bytes = 0;
            },
            .none, .added => {},
        }
        log.let_go.appendSliceAssumeCapacity(more.let_go.items);
        log.let_go_bytes += more.let_go_bytes;
        more.let_go.clearRetainingCapacity();
        more.let_go_bytes = 0;
        if (more.facts_left_out) |s| log.facts_left_out = .around(log.facts_left_out, s);
        if (more.reports_left_out) |s| log.reports_left_out = .around(log.reports_left_out, s);
        if (log.origin() == null) log.origin_let_go = more.origin_let_go;
        if (more.last_seq) |seq| log.last_seq = @max(log.last_seq orelse 0, seq);
        log.leaveOut(gpa);
        return change;
    }

    /// The oldest reports go, down to their share of the bound passed, then the oldest of the rest: what is
    /// held of each is always its newest, whichever way the lines came.
    fn leaveOut(log: *RecordLog, gpa: std.mem.Allocator) void {
        const let_go_max = log.bytes_limit / let_go_share;
        var let_go_head: usize = 0;
        log.dropOldestLetGo(gpa, &let_go_head, let_go_max);
        defer if (let_go_head > 0) log.let_go.replaceRangeAssumeCapacity(0, let_go_head, &.{});
        const items = log.entries.list.items;
        var count = items.len;
        if (count <= lines_max and log.entries.bytes + log.let_go_bytes <= log.bytes_limit) return;
        var reports: usize = 0;
        var report_bytes: usize = 0;
        for (items) |*e| if (e.isReport()) {
            reports += 1;
            report_bytes += e.raw_len;
        };
        // The next of each to go: every one before it is gone.
        var next_report: usize = 0;
        var next_fact: usize = 0;
        while (count > lines_max or log.entries.bytes + log.let_go_bytes > log.bytes_limit) : (count -= 1) {
            while (next_report < items.len and !items[next_report].isReport()) next_report += 1;
            while (next_fact < items.len and items[next_fact].isReport()) next_fact += 1;
            const past_share = if (log.entries.bytes + log.let_go_bytes > log.bytes_limit) report_bytes > log.bytes_limit / report_share else reports > lines_max / report_share;
            const is_report = next_report < items.len and (past_share or next_fact == items.len);
            const next = if (is_report) &next_report else &next_fact;
            log.letGo(gpa, next.*, let_go_max);
            log.dropOldestLetGo(gpa, &let_go_head, let_go_max);
            if (is_report) {
                reports -= 1;
                report_bytes -= items[next.*].raw_len;
            }
            next.* += 1;
        }
        const reach = @max(next_report, next_fact);
        var kept: usize = 0;
        for (items[0..reach], 0..) |e, i| if (i >= if (e.isReport()) next_report else next_fact) {
            items[kept] = e;
            kept += 1;
        };
        log.entries.list.replaceRangeAssumeCapacity(kept, reach - kept, &.{});
    }

    fn dropOldestLetGo(log: *RecordLog, gpa: std.mem.Allocator, head: *usize, let_go_max: usize) void {
        while (head.* < log.let_go.items.len and (log.let_go_bytes > let_go_max or log.let_go.items.len - head.* > lines_max)) : (head.* += 1) {
            const old = log.let_go.items[head.*];
            log.let_go_bytes -= old.len;
            gpa.free(old);
        }
    }

    /// Lets go of the line at index `i`, which stays in the list, its text no more.
    fn letGo(log: *RecordLog, gpa: std.mem.Allocator, i: usize, let_go_max: usize) void {
        const items = log.entries.list.items;
        const e = &items[i];
        log.entries.countOut(e);
        const seq = e.at.seq +| @intFromBool(e.at.sub > 0);
        if (e.line) |*l| {
            const span: Span = .{ .first = seq, .last = seq, .from_ns = l.row.time_ns, .to_ns = l.row.time_ns };
            const of = if (e.isReport()) &log.reports_left_out else &log.facts_left_out;
            of.* = .around(of.*, span);
            if (log.origin_let_go == null) log.origin_let_go = l.row.origin;
        } else {
            // It lies between the times of the lines read beside it.
            const before = log.readBefore(i);
            const from: i64 = if (before > 0) items[before - 1].line.?.row.time_ns else std.math.minInt(i64);
            const to: i64 = for (items[i..]) |*after| {
                if (after.line) |*l| break l.row.time_ns;
            } else std.math.maxInt(i64);
            log.facts_left_out = .around(log.facts_left_out, .{ .first = seq, .last = seq, .from_ns = @min(from, to), .to_ns = @max(from, to) });
        }
        const is_gap = if (e.line) |*l| switch (l.row.shown) {
            .gap => true,
            .fact, .report => false,
        } else false;
        if (e.tells() and !is_gap and e.line.?.row.written_back == null and e.text.len <= let_go_max) {
            // No line that tells names anything a particle does.
            std.debug.assert(e.name().len == 0);
            log.let_go.appendAssumeCapacity(e.text);
            log.let_go_bytes += e.text.len;
        } else gpa.free(e.text);
    }

    /// The places the lines held name, and those of `beside`, in the order they are first named.
    fn places(log: *const RecordLog, arena: std.mem.Allocator, beside: []const Entry) error{OutOfMemory}![]const Place {
        var named: std.AutoArrayHashMapUnmanaged(Place, void) = .empty;
        for ([_][]const Entry{ log.entries.list.items, beside }) |entries| {
            for (entries) |*e| if (e.line) |*l| if (l.row.place) |place| try named.put(arena, place, {});
        }
        return named.keys();
    }

    /// What the lines read say of where others belong, and those of them that are held. `beside`: lines of the
    /// same record that are to be placed too (`Cut.holds`).
    fn told(log: *const RecordLog, arena: std.mem.Allocator, beside: []const Entry) error{ Damaged, OutOfMemory }!struct { line_places.Told, []const receipts.Line } {
        var lines: std.ArrayList(receipts.Line) = .empty;
        var held: std.ArrayList(receipts.Line) = .empty;
        for (log.let_go.items) |raw| try lines.appendSlice(arena, try receipts.parseLines(arena, raw));
        for (log.entries.list.items) |*e| if (e.tells()) try held.appendSlice(arena, try receipts.parseLines(arena, e.raw()));
        try lines.appendSlice(arena, held.items);
        std.mem.sort(receipts.Line, lines.items, {}, isBefore);
        return .{ try .of(arena, lines.items, try log.places(arena, beside)), held.items };
    }

    /// The log as a receipt is cut from it: the record of `computer`, which came from `from`. `beside` as `told`
    /// takes it.
    pub fn record(log: *const RecordLog, arena: std.mem.Allocator, computer: u64, from: ?record_rows.Origin, beside: []const Entry) error{ Damaged, OutOfMemory }!receipt_cut.Record {
        const said, const held = try log.told(arena, beside);
        var unreadable: std.ArrayList(receipt_cut.Record.Unread) = .empty;
        for (log.entries.list.items) |*e| {
            if (e.line == null) try unreadable.append(arena, if (e.at.sub == 0) .{ .seq = e.at.seq, .after = null } else .{ .seq = null, .after = e.at.seq });
        }
        return .{
            .computer = computer,
            .origin = from,
            .told = said,
            .held = held,
            .marks = try receipts.causalMarks(arena, held),
            .first = if (log.firstRead()) |e| e.at.seq else null,
            .let_go = if (log.leftOut()) |s| s.first else null,
            .unreadable = unreadable.items,
        };
    }

    fn isBefore(_: void, a: receipts.Line, b: receipts.Line) bool {
        return a.seq < b.seq;
    }

    /// What the lines held say of the files of the computer, which was forked at `forked_at` if at any.
    pub fn files(log: *const RecordLog, arena: std.mem.Allocator, forked_at: ?u64) error{ Damaged, OutOfMemory }!Files {
        const lines, _ = try log.told(arena, &.{});
        const said: line_places.Files = try .ofTold(arena, &lines);
        const from = if (said.at) |at| at.seq else 0;
        const since: Cut = .{ .log = log, .segment = .{ .computer = 0, .after = from, .through = std.math.maxInt(u64), .kept = said.since }, .places = lines.places };
        var changes: std.ArrayList(*const Entry) = .empty;
        var gaps: std.ArrayList(*const Entry) = .empty;
        var out: Files = .{ .checkpoint = if (said.at) |at| at.checkpoint else forked_at, .gaps = &.{}, .other_counts = said.other_counts };
        // Both are in the order of the record.
        var next_gap: usize = 0;
        for (log.entries.list.items) |*e| {
            const l = if (e.line) |*l| l else {
                out.unreadable_count += @intFromBool(since.holds(e));
                continue;
            };
            while (next_gap < said.gaps.len and said.gaps[next_gap] < e.at.seq) next_gap += 1;
            if (next_gap < said.gaps.len and said.gaps[next_gap] == e.at.seq) try gaps.append(arena, e);
            const is_change = switch (l.row.query) {
                .file_change => true,
                .model_call, .tool_call, .host_reached, .gap, .report, .control => false,
            };
            const is_gap = switch (l.row.shown) {
                .gap => true,
                .fact, .report => false,
            };
            if (!is_change and !is_gap or !since.holds(e)) continue;
            if (is_change) try changes.append(arena, e) else for (try receipts.parseLines(arena, e.raw())) |*gap| {
                out.gap_count += @intFromBool(said.mayHide(gap));
            }
        }
        out.gaps = gaps.items;
        if (out.checkpoint == null) return .{ .checkpoint = null, .gaps = out.gaps, .other_counts = said.other_counts };
        out.changes = changes.items;
        out.is_cut = log.isCut(from, std.math.maxInt(u64));
        return out;
    }
};

/// What the lines a log holds say of the files of its computer's disk.
pub const Files = struct {
    /// The checkpoint the disk was last at, taken or gone back to, or else the one the computer was forked at.
    /// Null for a computer that never was at one: nothing is then said of what came since.
    checkpoint: ?u64,
    /// The changes since, oldest first, and how many gaps since may hide one.
    changes: []const *const Entry = &.{},
    gap_count: usize = 0,
    /// The lines since that cannot be read, and whether some since were let go of.
    unreadable_count: usize = 0,
    is_cut: bool = false,
    /// Every line that says changes of files are missing, whenever, oldest first.
    gaps: []const *const Entry,
    /// The counts whose lines, when missing, hide no file.
    other_counts: []const u64 = &.{},
};

/// The lines of `computer` that `cuts`, those of a receipt oldest first, reach over: after the first number,
/// up to the second. Null when none is of it.
pub fn boundsOf(cuts: []const Cut, computer: u64) ?[2]u64 {
    var after: ?u64 = null;
    var through: u64 = 0;
    for (cuts) |*c| if (c.segment.computer == computer) {
        if (after == null) after = c.segment.after;
        through = c.segment.through;
    };
    return .{ after orelse return null, through };
}

/// The lines a log holds of one segment of a receipt.
pub const Cut = struct {
    log: *const RecordLog,
    segment: receipt_cut.Segment,
    /// The places the segment's own are counted in (`line_places.Told.places`).
    places: []const Place = &.{},

    /// Gives the index of each, oldest first. A line that names its place is of the segment only by it; one
    /// that cannot be read, wherever it may lie in it.
    pub const Iterator = struct {
        cut: *const Cut,
        i: usize = 0,

        pub fn next(it: *Iterator) ?usize {
            const items = it.cut.log.entries.list.items;
            while (it.i < items.len) {
                defer it.i += 1;
                if (it.cut.holds(&items[it.i])) return it.i;
            }
            return null;
        }
    };

    pub fn iterate(cut: *const Cut) Iterator {
        return .{ .cut = cut };
    }

    /// Whether `e`, a line of the segment's record, is of it.
    pub fn holds(cut: *const Cut, e: *const Entry) bool {
        const s = &cut.segment;
        // One with no number lies just after the line it follows.
        if (e.at.sub > 0) return e.at.seq >= s.after and e.at.seq < s.through;
        const is_within = e.at.seq > s.after and e.at.seq <= s.through;
        const l = if (e.line) |*l| l else return is_within;
        const kept = if (s.kept) |*k| k else return is_within;
        if (l.row.moment != null) return false;
        if (l.row.place) |place| {
            for (kept.places) |of| if (std.meta.eql(cut.places[of[0]], place)) return e.at.seq >= of[1];
            return false;
        }
        if (std.mem.indexOfScalar(u64, kept.with, e.at.seq) != null) return true;
        return is_within and std.mem.indexOfScalar(u64, kept.without, e.at.seq) == null;
    }
};
