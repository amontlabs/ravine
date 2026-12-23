//! The kernel's counts, what the ring lost in each, how far the helper drained each, and the
//! moments of checkpoints and restores: everything that says whether a fact can be decided yet
//! and which gaps can reach it.
//!
//! A count opens at the boot, and at every restore and fork once the paused guest's ring is
//! drained. A restore takes the kernel's numbers back, so (count, number) names a report, and a
//! number alone does not. A count opened by a restore starts from a checkpoint of its parent: the
//! reports of the parent numbered below that checkpoint's moment are the restored guest's past.
//!
//! No loss is refused: with the table of gaps full, the two nearest gaps of a count become one that
//! covers both, which can only make more facts a gap. With the table of moments full the oldest is
//! let go, and a gap reaches the facts after it from further back, never less far. Beside its moment a
//! checkpoint leaves which inodes were reported of in the minutes before it (`past.zig`), and no report.

const std = @import("std");
const types = @import("types.zig");
const past_mod = @import("past.zig");

const Count = types.Count;
const Number = types.Number;
const Tid = types.Tid;
const Moment = types.Moment;
const limits = types.limits;
const Error = types.Error;

/// Where a count opened by a restore or a fork starts from: the moment of a checkpoint.
pub const Parent = struct {
    count: Count,
    below: Number,
    /// The last transaction begun by the moment, and the last the checkpoint's disk holds: those between
    /// the two commit in the count that starts from it.
    commit: Tid,
    held: Tid,
    /// The time of the first commits of the count from `commit` on: no act from before the moment is of a
    /// later one. Null until they come.
    time: ?u64 = null,
    /// The last connection the boundary had begun once no packet from before the moment was sent again. The
    /// boundary says a connection when it ends, so its line's own time says nothing of that. Null until a
    /// mark says it.
    packets_to: ?u64 = null,
};
/// A checkpoint taken before any commit was seen says no transaction it knows of.
const unknown = std.math.maxInt(Tid);

pub const CountInfo = struct {
    /// The count it was restored or forked from, and the kernel number at the moment it
    /// starts from: of the parent's reports, only those below it are in this count's past.
    parent: ?Parent,
    /// The kernel's number when it opened: a restore starts at the checkpoint's number.
    start: Number,
    /// Every report numbered below this has been drained, or counted lost.
    drained: Number,
    /// The last commit the disk source delivered in this count.
    commit: Tid = 0,
    /// The disk source has delivered every commit of this count up to this one: a fact of a
    /// later one can still come, given back by the comparer after a crash.
    delivered: Tid = 0,
    /// The boundary's last number delivered while this count was open.
    boundary: u64 = 0,
    /// The first transaction the disk source could not give whole: what the disk shows from it
    /// on is not known.
    disk_gap: ?Tid = null,
    /// The first number the lifecycle ring lost: from it on, who a process is is not known.
    lifecycle_gap: ?Number = null,
    /// For want of room, two gaps of it were made one, and a moment of it was let go: a gap reaches
    /// facts it would not.
    gaps_joined: bool = false,
    moments_gone: bool = false,
};

/// A run of numbers the act ring lost: [from, end).
pub const Gap = struct { count: Count, from: Number, end: Number };

pub const Counts = CountsSized(.{});

pub fn CountsSized(comptime size: types.Size) type {
    return struct {
        const Self = @This();

        infos: [size.counts]CountInfo = undefined,
        len: u32 = 0,
        /// Those of one count in the order of their numbers.
        gaps: [size.gaps]Gap = undefined,
        gap_len: u32 = 0,
        /// In the order they were taken.
        moments: [size.moments]Moment = undefined,
        /// By moment, the time of the first commits from its `commit` on, as `Parent.time`.
        times: [size.moments]?u64 = undefined,
        /// By moment, what was reported in the minutes before it.
        pasts: [size.moments]past_mod.Past = undefined,
        moment_len: u32 = 0,

        /// Opens a count. The first one has no parent; one opened by a restore or a fork starts from
        /// the moment of a checkpoint of its parent: the kernel's number and the disk's commit then.
        pub fn open(self: *Self, parent: ?Count, below: Number, commit: Tid) Error!Count {
            if (self.len == size.counts) return error.TooMany;
            if (parent) |p| {
                if (p >= self.len) return error.UnknownCount;
            }
            const id: Count = self.len;
            self.infos[id] = .{
                .parent = if (parent) |p| .{ .count = p, .below = below, .commit = commit, .held = commit } else null,
                .start = below,
                .drained = below,
                .commit = commit,
                .delivered = commit,
            };
            self.len += 1;
            return id;
        }

        /// Opens a count at the moment of a checkpoint.
        pub fn openAt(self: *Self, to: Moment) Error!Count {
            const c = try self.open(to.count, to.kernel, to.commit);
            const i = &self.infos[c];
            i.parent.?.held = to.held();
            i.commit = to.held();
            i.delivered = to.held();
            return c;
        }

        /// Transaction `tid` was applied in count `c`.
        pub fn applied(self: *Self, c: Count, tid: Tid) Error!void {
            const i = try self.info(c);
            i.commit = @max(i.commit, tid);
            // Of a computer restored to before any commit was seen, the kernel had at most this one and the
            // next under way.
            if (i.parent) |*p| if (p.commit == unknown) {
                p.commit = tid +| 1;
            };
        }

        /// The commits of count `c` up to `through` have the time `time`, if they had none.
        pub fn timed(self: *Self, c: Count, through: Tid, time: u64) Error!void {
            const i = try self.info(c);
            const last = @min(through, i.commit);
            if (i.parent) |*p| if (p.time == null and p.commit <= last) {
                p.time = time;
            };
            for (self.moments[0..self.moment_len], self.times[0..self.moment_len]) |*m, *t| {
                if (m.count == c and t.* == null and m.commit <= last) t.* = time;
            }
        }

        pub fn info(self: *Self, c: Count) Error!*CountInfo {
            if (c >= self.len) return error.UnknownCount;
            return &self.infos[c];
        }

        pub fn infoConst(self: *const Self, c: Count) Error!CountInfo {
            if (c >= self.len) return error.UnknownCount;
            return self.infos[c];
        }

        /// `ring` lost `len` reports from number `from` on.
        pub fn lost(self: *Self, c: Count, ring: types.Ring, from: Number, len: Number) Error!void {
            const i = try self.info(c);
            if (len == 0) return;
            switch (ring) {
                // Only the first matters: what comes after it is unknown already.
                .lifecycle => i.lifecycle_gap = if (i.lifecycle_gap) |g| @min(g, from) else from,
                .act => {
                    const end = from +| len;
                    var k = self.gap_len;
                    while (k > 0) {
                        k -= 1;
                        const g = &self.gaps[k];
                        if (g.count != c) continue;
                        if (from <= g.end and g.from <= end) {
                            g.from = @min(g.from, from);
                            g.end = @max(g.end, end);
                            return;
                        }
                        break;
                    }
                    if (self.gap_len == size.gaps) self.joinNearest();
                    self.gaps[self.gap_len] = .{ .count = c, .from = from, .end = end };
                    self.gap_len += 1;
                },
            }
        }

        /// Makes one gap of the two nearest of one count. There are more gaps than counts, so two of
        /// one count are always there.
        fn joinNearest(self: *Self) void {
            comptime std.debug.assert(size.gaps > size.counts);
            var last: [size.counts]?u32 = @splat(null);
            var best: ?struct { a: u32, b: u32, apart: Number } = null;
            for (self.gaps[0..self.gap_len], 0..) |g, i| {
                if (last[g.count]) |p| {
                    const apart = g.from -| self.gaps[p].end;
                    if (best == null or apart < best.?.apart) best = .{ .a = p, .b = @intCast(i), .apart = apart };
                }
                last[g.count] = @intCast(i);
            }
            const b = best orelse return;
            self.infos[self.gaps[b.a].count].gaps_joined = true;
            self.gaps[b.a].from = @min(self.gaps[b.a].from, self.gaps[b.b].from);
            self.gaps[b.a].end = @max(self.gaps[b.a].end, self.gaps[b.b].end);
            std.mem.copyForwards(Gap, self.gaps[b.b .. self.gap_len - 1], self.gaps[b.b + 1 .. self.gap_len]);
            self.gap_len -= 1;
        }

        /// The disk source lost transaction `commit` of count `c`, or part of it.
        pub fn diskLost(self: *Self, c: Count, commit: Tid) Error!void {
            const i = try self.info(c);
            i.disk_gap = if (i.disk_gap) |g| @min(g, commit) else commit;
        }

        /// Whether the disk source lost a transaction of `c` up to `commit`: what the disk shows at
        /// `commit` is not known. A count restored or forked from a moment inherits its parent's
        /// disk at the moment's commit, and so a gap of the parent up to it.
        pub fn diskGapUpTo(self: *const Self, c: Count, commit: Tid) bool {
            var cur = c;
            var upto = commit;
            var steps: u32 = 0;
            while (steps < size.counts) : (steps += 1) {
                if (cur >= self.len) return false;
                const i = &self.infos[cur];
                if (i.disk_gap) |g| if (g <= upto) return true;
                const p = i.parent orelse return false;
                cur = p.count;
                upto = p.commit;
            }
            return false;
        }

        /// Every report numbered below `through` in `c` has left the ring.
        pub fn drainedTo(self: *Self, c: Count, through: Number) Error!void {
            const i = try self.info(c);
            if (through > i.drained) i.drained = through;
        }

        /// Whether the ring has been drained past `mark` in `c`: no report of the act behind a fact
        /// with that mark can still be in it.
        pub fn drainedPast(self: *const Self, c: Count, mark: Number) Error!bool {
            const i = try self.infoConst(c);
            return i.drained >= mark;
        }

        /// Whether a gap of the act ring of `c` lies in [lo, hi). Lifecycle gaps are read by
        /// `lifecycleGapBefore`.
        pub fn gapIn(self: *const Self, c: Count, lo: Number, hi: Number) bool {
            if (lo >= hi) return false;
            for (self.gaps[0..self.gap_len]) |g| {
                if (g.count == c and g.from < hi and lo < g.end) return true;
            }
            return false;
        }

        /// Whether the lifecycle ring lost a report before the point (`c`, `n`), in its past: a fork
        /// or a `ptrace` attach that could change who the process at that point is. A gap numbered
        /// after the point never counts, so an opinion does not depend on when it is decided.
        pub fn lifecycleGapBefore(self: *const Self, c: Count, n: Number) bool {
            var cur = c;
            var steps: u32 = 0;
            while (steps < size.counts) : (steps += 1) {
                if (cur >= self.len) return false;
                const i = &self.infos[cur];
                if (i.lifecycle_gap) |g| {
                    if (if (cur == c) g <= n else g < self.belowOf(c, cur)) return true;
                }
                cur = (i.parent orelse return false).count;
            }
            return false;
        }

        /// The number below which the reports of `ancestor` are in the past of `c`.
        fn belowOf(self: *const Self, c: Count, ancestor: Count) Number {
            var cur = c;
            var below: Number = std.math.maxInt(Number);
            while (cur != ancestor) {
                const p = self.infos[cur].parent orelse return 0;
                below = p.below;
                cur = p.count;
            }
            return below;
        }

        /// Whether the report (`rc`, `n`) is in the past of count `c`: in `c` itself, or in a count
        /// `c` was restored or forked from, below the moment it starts from. A report of a branch
        /// a restore left is in no later count's past.
        pub fn visible(self: *const Self, c: Count, rc: Count, n: Number) bool {
            var cur = c;
            var below: Number = std.math.maxInt(Number);
            var steps: u32 = 0;
            while (steps <= self.len) : (steps += 1) {
                if (cur >= self.len) return false;
                if (cur == rc) return n < below;
                const p = self.infos[cur].parent orelse return false;
                below = p.below;
                cur = p.count;
            }
            return false;
        }

        /// Keeps a moment. A fact's window starts at the last moment it comes after, so the oldest is
        /// the one to let go: without it a window starts earlier and more gaps reach the fact. `time` is
        /// that of the last commits judged, for one no transaction was under way at. Gives the place for what
        /// was reported before it.
        pub fn addMoment(self: *Self, m: Moment, time: ?u64) Error!*past_mod.Past {
            if (m.count >= self.len) return error.UnknownCount;
            if (self.moment_len == size.moments) {
                self.infos[self.moments[0].count].moments_gone = true;
                std.mem.copyForwards(Moment, self.moments[0 .. size.moments - 1], self.moments[1..]);
                std.mem.copyForwards(?u64, self.times[0 .. size.moments - 1], self.times[1..]);
                std.mem.copyForwards(past_mod.Past, self.pasts[0 .. size.moments - 1], self.pasts[1..]);
                self.moment_len -= 1;
            }
            self.moments[self.moment_len] = m;
            self.times[self.moment_len] = if (m.commit <= self.infos[m.count].commit) time else null;
            self.moment_len += 1;
            return &self.pasts[self.moment_len - 1];
        }

        /// What was reported before moment `m`; null when it was let go, or never came.
        pub fn pastOf(self: *const Self, m: *const Moment) ?*const past_mod.Past {
            for (self.moments[0..self.moment_len], self.pasts[0..self.moment_len]) |*x, *p| {
                if (x.count == m.count and x.kernel == m.kernel and x.commit == m.commit and x.boundary == m.boundary) return p;
            }
            return null;
        }

        /// The places of the moments that the report numbered `n` of count `c` came before, whose lines came
        /// first.
        pub fn lateFor(self: *Self, c: Count, n: Number) []past_mod.Past {
            var from = self.moment_len;
            while (from > 0 and self.moments[from - 1].count == c and self.moments[from - 1].kernel > n) from -= 1;
            return self.pasts[from..self.moment_len];
        }

        /// A fact's place in its own source: its commit, or the boundary's number.
        pub const Place = union(enum) {
            commit: Tid,
            boundary: u64,

            /// Whether the fact comes after moment `m` of its count.
            pub fn isAfter(self: Place, m: *const Moment) bool {
                return switch (self) {
                    .commit => |t| t > m.commit,
                    .boundary => |n| n > m.boundary,
                };
            }
        };

        /// Where the gap window of a fact of count `c` starts: the kernel number at the moment of the
        /// last checkpoint or restore of its count that the fact comes after, by its own source. With
        /// none, the count's start. `at_line` takes the kernel number at the checkpoint's line
        /// instead: the fault `window_at_line` plants.
        pub fn windowStart(self: *const Self, c: Count, place: Place, at_line: bool) Error!Number {
            var lo = (try self.infoConst(c)).start;
            for (self.moments[0..self.moment_len]) |*m| {
                if (m.count != c or !place.isAfter(m)) continue;
                const k = if (at_line) m.kernel_at_line else m.kernel;
                if (k > lo) lo = k;
            }
            return lo;
        }
    };
}

const testing = std.testing;

test "a report is in the past of a restored count only below the moment it starts from" {
    var c: Counts = .{};
    const boot = try c.open(null, 0, 0);
    const restored = try c.open(boot, 5, 0);
    try testing.expect(c.visible(restored, boot, 4));
    try testing.expect(!c.visible(restored, boot, 5));
    try testing.expect(c.visible(restored, restored, 9));
    try testing.expect(!c.visible(boot, restored, 0));
    const again = try c.open(restored, 7, 0);
    try testing.expect(c.visible(again, boot, 4));
    try testing.expect(!c.visible(again, boot, 6));
    try testing.expect(c.visible(again, restored, 6));
}

test "a gap reaches a window only when it lies in it, in the same count" {
    var c: Counts = .{};
    const boot = try c.open(null, 0, 0);
    const other = try c.open(boot, 0, 0);
    try c.lost(boot, .act, 3, 2);
    try testing.expect(c.gapIn(boot, 0, 4));
    try testing.expect(c.gapIn(boot, 4, 9));
    try testing.expect(!c.gapIn(boot, 5, 9));
    // Nothing is numbered in a window that ends where it starts.
    try testing.expect(!c.gapIn(boot, 4, 4));
    try testing.expect(!c.gapIn(boot, 0, 3));
    try testing.expect(!c.gapIn(other, 0, 9));
}

test "a lost process report reaches what comes after it, in its count and in those restored past it" {
    var c: Counts = .{};
    const boot = try c.open(null, 0, 0);
    try c.lost(boot, .lifecycle, 5, 1);
    try c.lost(boot, .lifecycle, 9, 1);
    try testing.expect(!c.lifecycleGapBefore(boot, 4));
    try testing.expect(c.lifecycleGapBefore(boot, 6));
    const before = try c.open(boot, 5, 0);
    const after = try c.open(boot, 6, 0);
    try testing.expect(!c.lifecycleGapBefore(before, 100));
    try testing.expect(c.lifecycleGapBefore(after, 6));
    const child = try c.open(after, 8, 0);
    try testing.expect(c.lifecycleGapBefore(child, 8));
}

test "with every gap taken the nearest two become one, and no loss is refused or forgotten" {
    var c: Counts = .{};
    const boot = try c.open(null, 0, 0);
    // Gaps 100 apart, but for two that are 3 apart, then as many again as the table holds.
    var at: Number = 0;
    var lost: [2 * limits.gaps]Number = undefined;
    for (&lost, 0..) |*l, i| {
        at += if (i == 40) 3 else 100;
        l.* = at;
        try c.lost(boot, .act, at, 1);
        if (i == limits.gaps - 1) try testing.expect(!c.gapIn(boot, lost[39] + 1, lost[40]));
        if (i == limits.gaps) {
            try testing.expect(c.gapIn(boot, lost[39] + 1, lost[40]));
            try testing.expect(!c.gapIn(boot, lost[40] + 1, lost[41]));
        }
    }
    try testing.expectEqual(@as(u32, limits.gaps), c.gap_len);
    for (lost) |l| try testing.expect(c.gapIn(boot, l, l + 1));
    try testing.expect(!c.gapIn(boot, 0, lost[0]));
    try testing.expect(!c.gapIn(boot, at + 1, at + 100));
    // Losses side by side are one gap.
    const n = c.gap_len;
    try c.lost(boot, .act, at + 1, 4);
    try testing.expectEqual(n, c.gap_len);
    try testing.expect(c.gapIn(boot, at + 4, at + 5));
}

test "a checkpoint past the last the table holds moves the window's start as any other" {
    const c = try testing.allocator.create(Counts);
    defer testing.allocator.destroy(c);
    c.len = 0;
    c.moment_len = 0;
    const boot = try c.open(null, 0, 0);
    for (1..limits.moments + 10) |i| {
        _ = try c.addMoment(.{ .count = boot, .kernel = i * 10, .kernel_at_line = i * 10, .commit = @intCast(i), .boundary = i }, null);
    }
    try testing.expectEqual(@as(Number, (limits.moments + 9) * 10), try c.windowStart(boot, .{ .commit = limits.moments + 10 }, false));
}

test "a count restored or forked from a moment at or after a disk gap inherits it" {
    var c: Counts = .{};
    const root = try c.open(null, 0, 0);
    try c.diskLost(root, 10);
    // A fork at commit 10, the first transaction missing: its disk is not known.
    const at_gap = try c.open(root, 5, 10);
    try std.testing.expect(c.diskGapUpTo(at_gap, 0));
    // A fork at commit 9 starts from a disk the source read whole.
    const before = try c.open(root, 5, 9);
    try std.testing.expect(!c.diskGapUpTo(before, 9));
    try std.testing.expect(c.diskGapUpTo(root, 10));
    try std.testing.expect(!c.diskGapUpTo(root, 9));
}
