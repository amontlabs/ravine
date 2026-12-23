//! Blocks of data written in place that no file was known to hold. ext4 gives a file its blocks in the
//! running transaction and sends the data at once, so the data lands before the transaction that says whose
//! it is. Each waits here for the transactions that can have been under way when it landed: one may be on
//! its way to the log while the next runs, so two.
//!
//! A block that lands again waits again: whoever wrote it last may be another.

const std = @import("std");

/// Blocks in a row that wait for the same.
pub const Run = struct {
    start: u64,
    len: u64,
    /// The transaction applied since they landed changed which blocks of their group are free: they can have
    /// been given to a file and taken back within it.
    given: bool = false,

    pub fn end(self: Run) u64 {
        return self.start + self.len;
    }

    fn isLike(a: Run, b: Run) bool {
        return a.given == b.given;
    }
};

/// Runs sorted by their first block, none over another.
pub const Runs = struct {
    all: []Run = &.{},
    len: usize = 0,

    pub fn slice(self: *const Runs) []const Run {
        return self.all[0..self.len];
    }

    pub fn clear(self: *Runs) void {
        self.len = 0;
    }

    /// The first run that ends past block `b`.
    pub fn from(self: *const Runs, b: u64) usize {
        return std.sort.partitionPoint(Run, self.slice(), b, struct {
            fn before(at: u64, r: Run) bool {
                return r.end() <= at;
            }
        }.before);
    }

    pub fn meets(self: *const Runs, start: u64, len: u64) bool {
        const i = self.from(start);
        return i < self.len and self.all[i].start < start +| len;
    }

    /// Adds a run past all the others. False with no room for it.
    pub fn append(self: *Runs, r: Run) bool {
        if (self.len > 0) {
            const last = &self.all[self.len - 1];
            if (last.end() == r.start and last.isLike(r)) {
                last.len += r.len;
                return true;
            }
        }
        if (self.len == self.all.len) return false;
        self.all[self.len] = r;
        self.len += 1;
        return true;
    }

    /// Adds block `b`, which has just landed. False with no room for it.
    fn add(self: *Runs, b: u64) bool {
        const one: Run = .{ .start = b, .len = 1 };
        // The next block of a file, most often.
        if (self.len == 0 or self.all[self.len - 1].end() <= b) return self.append(one);
        const i = self.from(b);
        const r = self.all[i];
        if (r.start <= b) return true;
        const joins_next = b + 1 == r.start and r.isLike(one);
        if (i > 0 and self.all[i - 1].end() == b and self.all[i - 1].isLike(one)) {
            self.all[i - 1].len += 1;
            if (!joins_next) return true;
            self.all[i - 1].len += r.len;
            std.mem.copyForwards(Run, self.all[i .. self.len - 1], self.all[i + 1 .. self.len]);
            self.len -= 1;
            return true;
        }
        if (joins_next) {
            self.all[i] = .{ .start = b, .len = r.len + 1 };
            return true;
        }
        if (self.len == self.all.len) return false;
        self.open(i, 1);
        self.all[i] = one;
        return true;
    }

    /// Makes `n` places before place `i`.
    fn open(self: *Runs, i: usize, n: usize) void {
        std.mem.copyBackwards(Run, self.all[i + n .. self.len + n], self.all[i..self.len]);
        self.len += n;
    }
};

pub const Loose = struct {
    /// Those that landed since the last transaction was applied, and those that landed before it.
    fresh: Runs = .{},
    older: Runs = .{},

    pub fn init(gpa: std.mem.Allocator, room: u32) error{OutOfMemory}!Loose {
        var self: Loose = .{};
        errdefer self.deinit(gpa);
        self.fresh.all = try gpa.alloc(Run, room);
        self.older.all = try gpa.alloc(Run, room);
        return self;
    }

    pub fn deinit(self: *Loose, gpa: std.mem.Allocator) void {
        gpa.free(self.fresh.all);
        gpa.free(self.older.all);
    }

    /// Block `b` landed. False when there is no room to have it wait.
    pub fn keep(self: *Loose, b: u64) bool {
        return self.fresh.add(b);
    }

    pub fn isEmpty(self: *const Loose) bool {
        return self.fresh.len == 0 and self.older.len == 0;
    }

    pub fn meets(self: *const Loose, start: u64, len: u64) bool {
        return self.fresh.meets(start, len) or self.older.meets(start, len);
    }
};

const testing = std.testing;

test "blocks that land wait in runs, each once, whatever order they come in" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for (0..200) |_| {
        var l = try Loose.init(testing.allocator, 64);
        defer l.deinit(testing.allocator);
        var want: [64]bool = @splat(false);
        for (0..120) |_| {
            const b = r.uintLessThan(u64, 64);
            try testing.expect(l.keep(b));
            want[b] = true;
            var at: u64 = 0;
            for (l.fresh.slice()) |x| {
                try testing.expect(x.len > 0 and x.start >= at);
                for (at..x.start) |y| try testing.expect(!want[y]);
                for (x.start..x.start + x.len) |y| try testing.expect(want[y]);
                at = x.start + x.len;
            }
            for (at..64) |y| try testing.expect(!want[y]);
            for (0..64) |y| try testing.expectEqual(want[y], l.meets(y, 1));
        }
    }
}

test "with no room for one more run a block is refused, and one beside a run is not" {
    var l = try Loose.init(testing.allocator, 2);
    defer l.deinit(testing.allocator);
    try testing.expect(l.keep(10) and l.keep(20) and !l.keep(30) and !l.keep(15));
    try testing.expect(l.keep(11) and l.keep(9) and l.keep(19) and l.keep(10));
    try testing.expectEqualSlices(Run, &.{ .{ .start = 9, .len = 3 }, .{ .start = 19, .len = 2 } }, l.fresh.slice());
    for (12..19) |b| try testing.expect(l.keep(b));
    try testing.expectEqualSlices(Run, &.{.{ .start = 9, .len = 12 }}, l.fresh.slice());
}
