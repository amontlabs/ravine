//! What a record's bench is drawn from: how many lines of each stratum came when, and where a refusal, a
//! control, a line that is none and a gap were. It holds every line ever read, those let go of since too.

const std = @import("std");
const engine = @import("engine");
const record_log = @import("record_log.zig");
const record_rows = @import("record_rows.zig");

const api = engine.api;

/// What the bench and the aperture show a line as (`RavineLineKind`).
pub const Kind = enum(u8) {
    model,
    tool,
    file,
    host,
    /// A connection Ravine refused.
    denied,
    report,
    gap,
    /// A line no version of the record holds.
    unreadable,
    /// An event of the engine's or a control of Ravine's: the computer is at work.
    control,
    /// Shown by neither.
    other,

    /// The kind of the line `row` is of, which names the kind `stored`.
    pub fn of(row: *const record_rows.Row, stored: api.StoredKind) Kind {
        return switch (row.shown) {
            .report => .report,
            .gap => .gap,
            .fact => switch (row.query) {
                .model_call => .model,
                .tool_call => .tool,
                .file_change => .file,
                .host_reached => switch (row.outcome orelse .reached) {
                    .reached => .host,
                    .refused => .denied,
                    .failed => .other,
                },
                .control, .gap, .report => switch (stored) {
                    .control, .event => .control,
                    .model_call, .tool_call, .file_change, .host_reached, .gap, .disk_gap, .silence, .report, .other, .mark, .caller, .keychain_store, .log_written_back, .first_seen_host, .lookup, .handshake_failed, .request_refused, .foreign_credential, .secret_swapped, .placeholder_seen, .request, .reply_refused, .request_body_not_read, .reply_cut, .secret_removed, .reply, .reply_rewritten, .websocket, .network, .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut, .service, .service_call, .header_set, .header_removed, .service_reconnected => .other,
                },
            },
        };
    }

    /// The layer it is shown on, from the innermost.
    pub fn stratum(kind: Kind) ?u3 {
        return switch (kind) {
            .model => 0,
            .tool => 1,
            .file => 2,
            .host, .denied => 3,
            .report => 4,
            .gap, .unreadable, .control, .other => null,
        };
    }

    /// The mark it leaves on the bench, in place of a count.
    fn flag(kind: Kind) u8 {
        return switch (kind) {
            .denied => 1,
            .control => 2,
            .unreadable => 4,
            .gap => 8,
            .model, .tool, .file, .host, .report, .other => 0,
        };
    }
};

/// A column of the bench (`RavineGrainCol`): the lines of each stratum, and the marks of `Kind.flag`.
pub const Column = extern struct { counts: [5]u64 = @splat(0), flags: u8 = 0, reserved: [7]u8 = @splat(0) };

pub const Grain = struct {
    pub const bins_max = 4_096;

    /// Oldest first, none empty: neighbours become one, twice as wide, when there are more than `bins_max`.
    bins: std.ArrayList(Bin) = .empty,
    width_ns: i64 = 1_000_000,
    /// When the last gaps were, `bins_max` of them: a bin says it to its width alone.
    gap_times: std.ArrayList(i64) = .empty,

    const Bin = struct {
        /// Its place, in widths from 1970.
        index: i64,
        counts: [5]u64 = @splat(0),
        flags: u8 = 0,
        /// When its first line and its last were.
        first: i64,
        last: i64,

        fn take(b: *Bin, other: *const Bin) void {
            for (&b.counts, other.counts) |*count, more| count.* += more;
            b.flags |= other.flags;
            b.first = @min(b.first, other.first);
            b.last = @max(b.last, other.last);
        }
    };

    pub fn deinit(g: *Grain, gpa: std.mem.Allocator) void {
        g.bins.deinit(gpa);
        g.gap_times.deinit(gpa);
        g.* = .{};
    }

    /// Makes room for `more` lines, or for those of a grain of as many bins and gaps: what adds them then
    /// cannot fail.
    pub fn reserve(g: *Grain, gpa: std.mem.Allocator, more: usize) error{OutOfMemory}!void {
        // One bin past the most is there until two become one.
        try g.bins.ensureTotalCapacity(gpa, @min(g.bins.items.len + more, bins_max + 1));
        try g.gap_times.ensureTotalCapacity(gpa, @min(g.gap_times.items.len + more, bins_max));
    }

    /// Adds a line of `kind` written at `time_ns`, in room reserved.
    pub fn add(g: *Grain, kind: Kind, time_ns: i64) void {
        var bin: Bin = .{ .index = @divFloor(time_ns, g.width_ns), .flags = kind.flag(), .first = time_ns, .last = time_ns };
        if (bin.flags == 0) bin.counts[kind.stratum() orelse return] = 1;
        switch (kind) {
            .gap => g.addGap(time_ns),
            .model, .tool, .file, .host, .denied, .report, .unreadable, .control, .other => {},
        }
        g.put(&bin);
    }

    /// Adds the lines of `more`, in room reserved.
    pub fn addAll(g: *Grain, more: *const Grain) void {
        while (g.width_ns < more.width_ns) g.widen();
        for (more.bins.items) |bin| {
            var wider = bin;
            wider.index = @divFloor(bin.index, @divExact(g.width_ns, more.width_ns));
            g.put(&wider);
        }
        for (more.gap_times.items) |time_ns| g.addGap(time_ns);
    }

    /// Adds the lines held of `cuts`, in room reserved for as many.
    pub fn addCuts(g: *Grain, cuts: []const record_log.Cut) void {
        for (cuts) |*cut| {
            var entries = cut.iterate();
            while (entries.next()) |i| if (cut.log.timeOf(i)) |time_ns| g.add(cut.log.entries.list.items[i].kind(), time_ns);
        }
    }

    fn addGap(g: *Grain, time_ns: i64) void {
        if (g.gap_times.items.len == bins_max) _ = g.gap_times.orderedRemove(0);
        g.gap_times.appendAssumeCapacity(time_ns);
    }

    fn put(g: *Grain, bin: *const Bin) void {
        const at = std.sort.partitionPoint(Bin, g.bins.items, bin.index, struct {
            fn isBefore(index: i64, b: Bin) bool {
                return b.index < index;
            }
        }.isBefore);
        if (at < g.bins.items.len and g.bins.items[at].index == bin.index) return g.bins.items[at].take(bin);
        g.bins.insertAssumeCapacity(at, bin.*);
        while (g.bins.items.len > bins_max) g.widen();
    }

    fn widen(g: *Grain) void {
        var kept: usize = 0;
        for (g.bins.items) |bin| {
            var wider = bin;
            wider.index = @divFloor(bin.index, 2);
            if (kept > 0 and g.bins.items[kept - 1].index == wider.index) {
                g.bins.items[kept - 1].take(&wider);
            } else {
                g.bins.items[kept] = wider;
                kept += 1;
            }
        }
        g.bins.shrinkRetainingCapacity(kept);
        g.width_ns *= 2;
    }

    /// Whether both say the same.
    pub fn eql(a: *const Grain, b: *const Grain) bool {
        if (a.width_ns != b.width_ns or a.bins.items.len != b.bins.items.len) return false;
        for (a.bins.items, b.bins.items) |x, y| if (!std.meta.eql(x, y)) return false;
        return std.mem.eql(i64, a.gap_times.items, b.gap_times.items);
    }

    /// Fills `columns` with the lines from `t0` to `t1`, both included. A bin lands whole at the middle of
    /// what it holds of that time: where a column cuts one, the bench is as exact as the bin is wide. With
    /// `keeps_later`, the last column holds what came after `t1` too.
    pub fn project(g: *const Grain, columns: []Column, t0: i64, t1: i64, keeps_later: bool) void {
        @memset(columns, .{});
        if (columns.len == 0 or t1 < t0) return;
        const span: u64 = @bitCast(t1 -% t0);
        for (g.bins.items) |*bin| {
            if (bin.last < t0 or (!keeps_later and bin.first > t1)) continue;
            const start: u64 = @bitCast(@max(bin.first, t0) -% t0);
            const end: u64 = @bitCast((if (keeps_later) bin.last else @min(bin.last, t1)) -% t0);
            const middle = start + (end - start) / 2;
            const at: usize = if (span == 0 and middle == 0) 0 else if (middle >= span) columns.len - 1 else @intCast(@as(u128, middle) * columns.len / span);
            for (&columns[at].counts, bin.counts) |*count, more| count.* += more;
            columns[at].flags |= bin.flags;
        }
    }
};
