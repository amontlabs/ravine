//! The lines of a record a host reads from its disk beside those its log holds: older ones a page at a
//! time, and every one a search finds, so that nobody is kept within the log's window.

const std = @import("std");
const engine = @import("engine");
const record_log = @import("record_log.zig");
const record_rows = @import("record_rows.zig");

const api = engine.api;
const Entry = record_log.Entry;
const Entries = record_log.Entries;

/// The most lines held of the disk's, and the most bytes of them.
pub const lines_max = 20_000;
const bytes_max = record_log.bytes_max;
/// How many lines a search looks for, and how many answers it and a page wait for at most: the engine
/// looks through some of the disk for each.
const search_lines = 500;
const search_asks = 512;
const page_asks = 24;

pub const Browser = struct {
    /// What is browsed: a record, or the part of it after `after_seq` and before `before_seq`, and which of
    /// its lines. Null before the first.
    scope: ?api.RecordBrowse = null,
    /// The lines read from the disk, oldest first.
    extra: Entries = .{},
    /// Moves on whenever those are others.
    version: u64 = 0,
    /// The line before which the next older page ends; null when there is none to read.
    next: ?u64 = null,
    /// Lines the log let go of since the disk was read up to `covered`.
    gap: ?Gap = null,
    /// The line up to which the disk was read, itself left out.
    covered: ?u64 = null,
    /// Every line back to the start of the scope was looked at, and by a search from its end.
    reached_start: bool = false,
    searched_all: bool = false,
    /// No more lines are held, though the disk has more.
    is_full: bool = false,
    /// The engine is one that cannot read its disk so.
    is_unavailable: bool = false,
    pass: ?Pass = null,

    /// After line `after`, before line `before`.
    pub const Gap = struct { after: u64, before: u64 };

    /// Asks of the disk that follow one another, until enough lines came.
    const Pass = struct {
        reads: enum { gap, older, search },
        after: ?u64,
        before: ?u64,
        /// The line up to which it covers the disk, itself left out.
        top: ?u64,
        wanted: u32,
        asks_left: u32,
    };

    pub fn deinit(b: *Browser, gpa: std.mem.Allocator) void {
        b.extra.deinit(gpa);
        b.* = .{};
    }

    /// Browses `scope` from now on: what was read of another is let go at once, connected or not. Whether it
    /// browsed another.
    pub fn show(b: *Browser, gpa: std.mem.Allocator, scope: *const api.RecordBrowse) bool {
        if (b.scope) |*shown| if (std.meta.eql(shown.*, scope.*)) return false;
        const version = b.version + @intFromBool(b.extra.list.items.len > 0);
        b.deinit(gpa);
        b.version = version;
        b.scope = scope.*;
        return true;
    }

    /// Notes that the log lacks lines of the scope, those before line `at`, and reads the disk at once for a
    /// search, and for the first of a receipt's.
    pub fn lacks(b: *Browser, at: u64) void {
        const scope = if (b.scope) |*s| s else return;
        if (b.is_unavailable or b.is_full) return;
        if (b.covered) |covered| {
            // The log let go of lines since: none is lost between the two.
            const gap: Gap = b.gap orelse .{ .after = covered -| 1, .before = 0 };
            if (at > covered) b.gap = .{ .after = gap.after, .before = @max(at, gap.before) };
            return;
        }
        if (b.pass != null or b.reached_start) return;
        const is_first = b.next == null;
        if (at > b.next orelse 0) b.next = at;
        if (scope.search != null) {
            if (b.extra.list.items.len > 0) return;
            // One that starts at the record's end looks at more than what the log lacks, and covers that.
            b.pass = .{ .reads = .search, .after = scope.after_seq, .before = scope.before_seq, .top = scope.before_seq orelse at, .wanted = search_lines, .asks_left = search_asks };
        } else if (is_first and (scope.before_seq != null or scope.until_ns != null)) b.readOlder(search_lines);
    }

    pub fn mayReadMore(b: *const Browser) bool {
        return !b.is_unavailable and !b.is_full and (b.gap != null or b.next != null);
    }

    /// Reads the next `lines` older ones, those of a gap first.
    pub fn readOlder(b: *Browser, lines: u32) void {
        if (b.pass != null or b.scope == null or !b.mayReadMore()) return;
        const after = b.scope.?.after_seq;
        if (b.gap) |gap| {
            b.pass = .{ .reads = .gap, .after = @max(after orelse 0, gap.after), .before = gap.before, .top = gap.before, .wanted = lines, .asks_left = page_asks };
        } else {
            b.covered = b.covered orelse b.next;
            b.pass = .{ .reads = .older, .after = after, .before = b.next, .top = b.next, .wanted = lines, .asks_left = page_asks };
        }
    }

    /// What to ask the engine next; null while nothing is being read.
    pub fn ask(b: *const Browser) ?api.RecordBrowse {
        const pass = b.pass orelse return null;
        var query = b.scope.?;
        query.after_seq = pass.after;
        query.before_seq = pass.before;
        query.limit = pass.wanted;
        return query;
    }

    /// Takes the answer to `ask`: lines as stored, oldest first, and the line before which older ones may be.
    pub fn take(b: *Browser, gpa: std.mem.Allocator, lines: []const u8, next_before: ?u64) error{OutOfMemory}!void {
        const pass = if (b.pass) |*p| p else return;
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const arena = state.allocator();
        var read: std.ArrayList(struct { []const u8, record_rows.Read }) = .empty;
        var reader: record_rows.Reader = .{ .after = null };
        var it = std.mem.tokenizeScalar(u8, lines, '\n');
        while (it.next()) |raw| try read.append(arena, .{ raw, try reader.next(arena, raw) });
        try b.extra.list.ensureUnusedCapacity(gpa, read.items.len);

        // The newest first, so that those held follow one another when there is no room for all.
        var added: u32 = 0;
        var i = read.items.len;
        while (i > 0) {
            i -= 1;
            const raw, const line = read.items[i];
            switch (line) {
                .line => |*l| if (l.row.moment != null) continue,
                .none => {},
            }
            if (b.extra.list.items.len == lines_max or b.extra.bytes + raw.len > bytes_max) {
                b.is_full = true;
                break;
            }
            const entry: Entry = try .of(gpa, raw, &line);
            if (b.extra.holds(entry.at)) {
                gpa.free(entry.text);
                continue;
            }
            _ = b.extra.put(gpa, entry);
            added += 1;
        }
        if (added > 0) b.version += 1;

        pass.wanted -|= added;
        pass.asks_left -= 1;
        pass.before = next_before;
        if (b.is_full or next_before == null or pass.wanted == 0 or pass.asks_left == 0) b.end(pass.*);
    }

    fn end(b: *Browser, pass: Pass) void {
        b.pass = null;
        switch (pass.reads) {
            .gap => {
                const gap = b.gap.?;
                if (pass.before) |before| {
                    b.gap = .{ .after = gap.after, .before = before };
                    return;
                }
                const top = pass.top.?;
                b.covered = @max(b.covered orelse 0, top);
                b.gap = if (gap.before > top) .{ .after = top -| 1, .before = gap.before } else null;
                if (pass.wanted > 0) b.readOlder(pass.wanted);
                return;
            },
            .older, .search => {},
        }
        if (pass.top) |top| b.covered = @max(b.covered orelse 0, top);
        b.next = pass.before;
        if (pass.before != null or b.is_full) return;
        b.reached_start = true;
        switch (pass.reads) {
            .search => b.searched_all = true,
            .gap, .older => {},
        }
    }

    /// Ends what was being read, which failed; for good when the engine cannot read its disk so.
    pub fn fail(b: *Browser, is_unsupported: bool) void {
        b.pass = null;
        if (!is_unsupported) return;
        b.is_unavailable = true;
        b.next = null;
        b.gap = null;
    }
};

/// The lines of a record newest first, those its log holds and those read from the disk beside, each once.
/// The marks of moments, which Ravine writes to itself, are left out.
pub const Newest = struct {
    log: []const Entry,
    extra: []const Entry,
    /// Only those of this segment of a receipt.
    of: ?*const record_log.Cut = null,

    pub fn next(n: *Newest) ?*const Entry {
        while (n.log.len > 0 or n.extra.len > 0) {
            const order: std.math.Order = if (n.extra.len == 0) .gt else if (n.log.len == 0) .lt else n.log[n.log.len - 1].at.order(n.extra[n.extra.len - 1].at);
            const e = switch (order) {
                .lt => blk: {
                    const out = &n.extra[n.extra.len - 1];
                    n.extra.len -= 1;
                    break :blk out;
                },
                .eq => blk: {
                    const out = &n.log[n.log.len - 1];
                    n.log.len -= 1;
                    n.extra.len -= 1;
                    break :blk out;
                },
                .gt => blk: {
                    const out = &n.log[n.log.len - 1];
                    n.log.len -= 1;
                    break :blk out;
                },
            };
            if (e.line) |*l| if (l.row.moment != null) continue;
            if (n.of) |cut| if (!cut.holds(e)) continue;
            return e;
        }
        return null;
    }

    /// Fills `rows` with the lines after the `skipped` newest ones, as many as there are.
    pub fn window(n: *Newest, skipped: usize, rows: []*const Entry) []*const Entry {
        for (0..skipped) |_| if (n.next() == null) return rows[0..0];
        for (rows, 0..) |*row, i| row.* = n.next() orelse return rows[0..i];
        return rows;
    }
};
