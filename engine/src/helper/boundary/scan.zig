//! Finds, in a stream of bytes, every window of `w` bytes that is one of a set of windows.
//!
//! The set is cut from patterns: every window of each pattern, or only its first. The patterns are
//! secret, and who sends the haystack may time the search. So its work is the same whatever the
//! haystack holds, short of a whole window of the set: every window is hashed whole, with keys
//! drawn at random for the table, and its hash is held against one bucket of the table, all of it.
//! No step is left out, or added, for a window that shares some bytes with one of the set, two in
//! a row or `w - 1`, and which bucket is read tells of the haystack and the keys alone.
//! A window whose hash is there is held against the windows themselves. Those are the windows of
//! the set, and by chance one of some billions of others.
//! The table is built once, when the secrets of a host are known, and is read-only afterwards.

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net.zig");

pub const window_min = 8;
pub const window_max = 24;

pub const Gram = struct {
    bytes: [window_max]u8,
    /// The pattern the window is cut from, and where in it.
    pattern: u32,
    offset: u32,
    /// The next window with the same bytes, cut from another place: index + 1, or 0.
    next: u32 = 0,
};

pub const Which = enum {
    /// Every window of every pattern: a match is any `w` bytes in a row of a pattern.
    every_window,
    /// The first window of every pattern: a match is the start of a whole pattern.
    first_window,
};

/// What the searches of this thread did, counted in tests alone: a search of a right guess at a
/// secret must do what the search of a wrong one does.
pub const Work = struct {
    /// Windows hashed and held against their bucket.
    windows: u64 = 0,
    /// Windows held against the windows of a set.
    compared: u64 = 0,
};
pub threadlocal var work: if (builtin.is_test) Work else void = if (builtin.is_test) .{} else {};

pub const Table = struct {
    w: u8,
    grams: []Gram,
    /// The table: of each window of the set, 32 bits of its hash (`tags`) and its gram's index + 1
    /// (`places`), in the bucket that the top bits of the hash name. A place not taken is 0 in both.
    tags: []Tags,
    places: [][bucket_len]u32,
    bucket_shift: u6,
    keys: [3]u64,

    const bucket_len = 8;
    const Tags = @Vector(bucket_len, u32);
    /// How many windows are searched before it is asked whether one of them was found.
    const block = 16;

    pub const Error = error{ OutOfMemory, WindowOutOfRange, PatternShorterThanWindow, TooManyWindows };

    pub fn init(gpa: std.mem.Allocator, w: usize, patterns: []const []const u8, which: Which) Error!Table {
        if (w < window_min or w > window_max) return error.WindowOutOfRange;
        var count: usize = 0;
        for (patterns) |p| {
            if (p.len < w) return error.PatternShorterThanWindow;
            count += switch (which) {
                .every_window => p.len - w + 1,
                .first_window => 1,
            };
        }
        if (count > 1 << 24) return error.TooManyWindows;

        const grams = try gpa.alloc(Gram, count);
        errdefer {
            std.crypto.secureZero(Gram, grams);
            gpa.free(grams);
        }
        var n: usize = 0;
        for (patterns, 0..) |p, pi| {
            const last = switch (which) {
                .every_window => p.len - w,
                .first_window => 0,
            };
            for (0..last + 1) |off| {
                grams[n] = .{ .bytes = @splat(0), .pattern = @intCast(pi), .offset = @intCast(off) };
                @memcpy(grams[n].bytes[0..w], p[off..][0..w]);
                n += 1;
            }
        }
        // One bucket for each window, or up to twice as many. More windows in one than it takes is
        // rare: the keys are drawn again then, and the table is twice as large.
        var buckets = std.math.ceilPowerOfTwo(usize, @max(16, count)) catch return error.TooManyWindows;
        while (true) : (buckets *= 2) {
            var t = try initBuckets(gpa, w, grams, buckets);
            if (t.insertAll()) return t;
            t.freeBuckets(gpa);
        }
    }

    fn initBuckets(gpa: std.mem.Allocator, w: usize, grams: []Gram, buckets: usize) error{OutOfMemory}!Table {
        const tags = try gpa.alloc(Tags, buckets);
        errdefer gpa.free(tags);
        const places = try gpa.alloc([bucket_len]u32, buckets);
        @memset(tags, @splat(0));
        @memset(places, @splat(0));
        var t: Table = .{
            .w = @intCast(w),
            .grams = grams,
            .tags = tags,
            .places = places,
            .bucket_shift = @intCast(@as(usize, 64) - std.math.log2_int(usize, buckets)),
            .keys = undefined,
        };
        net.entropy(std.mem.asBytes(&t.keys));
        return t;
    }

    fn freeBuckets(t: *Table, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(Tags, t.tags);
        std.crypto.secureZero([bucket_len]u32, t.places);
        std.crypto.secureZero(u64, &t.keys);
        gpa.free(t.tags);
        gpa.free(t.places);
    }

    pub fn deinit(t: *Table, gpa: std.mem.Allocator) void {
        t.freeBuckets(gpa);
        std.crypto.secureZero(Gram, t.grams);
        gpa.free(t.grams);
        t.* = undefined;
    }

    /// Puts every gram in its bucket. False when one does not take them all.
    fn insertAll(t: *Table) bool {
        for (t.grams) |*g| g.next = 0;
        for (t.grams, 0..) |*g, i| {
            const window = g.bytes[0..t.w];
            if (t.lookup(window)) |first| {
                // The same bytes cut from another place: chained behind the first.
                var tail = &t.grams[first];
                while (tail.next != 0) tail = &t.grams[tail.next - 1];
                tail.next = @intCast(i + 1);
                continue;
            }
            const h = t.hashAny(window.ptr);
            const at: usize = @intCast(h >> t.bucket_shift);
            const lane = for (t.places[at], 0..) |place, lane| {
                if (place == 0) break lane;
            } else return false;
            t.places[at][lane] = @intCast(i + 1);
            var tags: [bucket_len]u32 = t.tags[at];
            tags[lane] = @truncate(h);
            t.tags[at] = tags;
        }
        return true;
    }

    fn load(from: [*]const u8) u64 {
        return std.mem.readInt(u64, from[0..8], .little);
    }

    /// Both halves of a product, one over the other: each bit of it hangs on every bit of both.
    fn fold(a: u64, b: u64) u64 {
        const product = @as(u128, a) * b;
        return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
    }

    /// The hash of the whole window at `at`. `long`: it is of more than 16 bytes, which its first
    /// eight and its last eight do not cover.
    inline fn hash(t: *const Table, comptime long: bool, at: [*]const u8) u64 {
        const h = fold(load(at) ^ t.keys[0], load(at + t.w - 8) ^ t.keys[1]);
        return if (long) fold(h ^ load(at + 8), t.keys[2]) else h;
    }

    fn hashAny(t: *const Table, at: [*]const u8) u64 {
        return if (t.w > 16) t.hash(true, at) else t.hash(false, at);
    }

    /// The first gram whose bytes are `window`, if any. The others follow by `next`.
    pub fn lookup(t: *const Table, window: []const u8) ?u32 {
        std.debug.assert(window.len == t.w);
        const h = t.hashAny(window.ptr);
        const at: usize = @intCast(h >> t.bucket_shift);
        const tags: [bucket_len]u32 = t.tags[at];
        for (tags, t.places[at]) |tag, place| {
            if (place == 0 or tag != @as(u32, @truncate(h))) continue;
            if (std.mem.eql(u8, t.grams[place - 1].bytes[0..t.w], window)) return place - 1;
        }
        return null;
    }

    /// Calls `sink.hit(end, gram)` for every window of `hay` that is in the set, in order. `end`
    /// is the index in `hay` of the window's last byte, and `gram` the first gram with its bytes.
    pub fn scan(t: *const Table, hay: []const u8, sink: anytype) void {
        if (hay.len < t.w) return;
        if (t.w > 16) t.scanWindows(true, hay, sink) else t.scanWindows(false, hay, sink);
    }

    fn scanWindows(t: *const Table, comptime long: bool, hay: []const u8, sink: anytype) void {
        const windows = hay.len - t.w + 1;
        // A copy, which no call of `sink` can change: the loop need not read the table's fields again.
        const own = t.*;
        var from: usize = 0;
        while (from < windows) {
            const n = @min(block, windows - from);
            var met: Tags = @splat(0);
            for (0..n) |k| {
                const h = own.hash(long, hay.ptr + from + k);
                const tag: Tags = @splat(@truncate(h));
                const same = own.tags.ptr[@intCast(h >> own.bucket_shift)] == tag;
                met |= @select(u32, same, @as(Tags, @splat(std.math.maxInt(u32))), @as(Tags, @splat(0)));
            }
            if (builtin.is_test) work.windows += n;
            // Kept out of the loop: inlined, it slows every window.
            if (@reduce(.Or, met) != 0) @call(.never_inline, compare, .{ t, hay, from, n, sink });
            from += n;
        }
    }

    /// Tells `sink` which of the `n` windows of `hay` from `from` on are in the set.
    fn compare(t: *const Table, hay: []const u8, from: usize, n: usize, sink: anytype) void {
        if (builtin.is_test) work.compared += n;
        for (from..from + n) |at| {
            if (t.lookup(hay[at..][0..t.w])) |g| sink.hit(at + t.w - 1, g);
        }
    }
};

const testing = std.testing;

const Collect = struct {
    ends: std.ArrayList(usize) = .empty,
    grams: std.ArrayList(u32) = .empty,
    failed: bool = false,

    fn hit(c: *Collect, end: usize, gram: u32) void {
        c.ends.append(testing.allocator, end) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
        c.grams.append(testing.allocator, gram) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }

    fn deinit(c: *Collect) void {
        c.ends.deinit(testing.allocator);
        c.grams.deinit(testing.allocator);
    }
};

test "every window of a pattern is found where it lies, and nothing else" {
    const pattern = "0123456789abcdefghijklmnopqrstuvwxyz";
    var t = try Table.init(testing.allocator, 12, &.{pattern}, .every_window);
    defer t.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, pattern.len - 11), t.grams.len);

    const hay = "xx" ++ pattern[5..20] ++ "yy" ++ pattern ++ "zz";
    var c: Collect = .{};
    defer c.deinit();
    t.scan(hay, &c);
    // 15 bytes of the pattern hold 4 windows, the whole pattern 25.
    try testing.expectEqual(@as(usize, 4 + 25), c.ends.items.len);
    try testing.expectEqual(@as(usize, 2 + 11), c.ends.items[0]);
    try testing.expectEqual(@as(u32, 5), t.grams[c.grams.items[0]].offset);
    try testing.expectEqual(@as(usize, 2 + 15 + 2 + 11), c.ends.items[4]);
    try testing.expectEqual(@as(u32, 0), t.grams[c.grams.items[4]].offset);
}

test "the scan agrees with a plain search on random haystacks" {
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    const alphabet = "ab";
    var pattern: [40]u8 = undefined;
    for (&pattern) |*b| b.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
    var t = try Table.init(testing.allocator, 8, &.{&pattern}, .every_window);
    defer t.deinit(testing.allocator);

    var hay: [600]u8 = undefined;
    for (0..300) |_| {
        for (&hay) |*b| b.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        var c: Collect = .{};
        defer c.deinit();
        t.scan(&hay, &c);
        var want: usize = 0;
        var i: usize = 7;
        while (i < hay.len) : (i += 1) {
            if (std.mem.find(u8, &pattern, hay[i - 7 .. i + 1]) != null) {
                try testing.expect(want < c.ends.items.len);
                try testing.expectEqual(i, c.ends.items[want]);
                want += 1;
            }
        }
        try testing.expectEqual(want, c.ends.items.len);
    }
}

test "every length of window is told whole: a byte changed anywhere in it is no match" {
    var prng = std.Random.DefaultPrng.init(12);
    const rnd = prng.random();
    var pattern: [64]u8 = undefined;
    rnd.bytes(&pattern);
    for (window_min..window_max + 1) |w| {
        var t = try Table.init(testing.allocator, w, &.{&pattern}, .every_window);
        defer t.deinit(testing.allocator);
        for (0..w) |changed| {
            var hay: [window_max]u8 = undefined;
            @memcpy(hay[0..w], pattern[20..][0..w]);
            var c: Collect = .{};
            defer c.deinit();
            t.scan(hay[0..w], &c);
            try testing.expectEqualSlices(usize, &.{w - 1}, c.ends.items);
            hay[changed] ^= 1;
            t.scan(hay[0..w], &c);
            try testing.expectEqual(@as(usize, 1), c.ends.items.len);
        }
    }
}

test "every window of the haystack is searched, and none compared short of a match, whatever it holds" {
    const pattern = "Kq7mXw2RzLp9TnYs4HjGv6UcBd8NfWe3ZtMx5QyA";
    var t = try Table.init(testing.allocator, 12, &.{pattern}, .every_window);
    defer t.deinit(testing.allocator);
    var c: Collect = .{};
    defer c.deinit();
    // The longest part that is no match, from each place, repeated, for each length of the end.
    for (0..pattern.len - 11) |from| for (1000..1000 + Table.block) |len| {
        var hay: [1000 + Table.block]u8 = undefined;
        for (hay[0..len], 0..) |*b, i| b.* = if (i % 13 < 11) pattern[from + i % 13] else ' ';
        work = .{};
        t.scan(hay[0..len], &c);
        try testing.expectEqual(Work{ .windows = len - 11 }, work);
    };
    try testing.expectEqual(@as(usize, 0), c.ends.items.len);
}

test "a table of many windows, some of them many times over, finds each" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(4);
    const rnd = prng.random();
    const pattern = try gpa.alloc(u8, 40_000);
    defer gpa.free(pattern);
    rnd.bytes(pattern);
    @memset(pattern[1000..2000], 'a');
    var t = try Table.init(gpa, 12, &.{pattern}, .every_window);
    defer t.deinit(gpa);
    for (0..pattern.len - 11) |at| {
        var next = (t.lookup(pattern[at..][0..12]) orelse return error.TestUnexpectedResult) + 1;
        while (next != 0 and t.grams[next - 1].offset != at) next = t.grams[next - 1].next;
        try testing.expect(next != 0);
    }
}

test "the first window only, and windows out of range" {
    var t = try Table.init(testing.allocator, 12, &.{ "aaaaaaaaaaaaaaaaaaaaaaaa", "the-second-pattern-here" }, .first_window);
    defer t.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), t.grams.len);
    try testing.expectError(error.WindowOutOfRange, Table.init(testing.allocator, 4, &.{"abcdefgh"}, .every_window));
    try testing.expectError(error.PatternShorterThanWindow, Table.init(testing.allocator, 12, &.{"abcdefgh"}, .every_window));
}
