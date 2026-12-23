//! Where a text holds characters in UTF-16 or UTF-32: each ASCII character is its byte with one
//! zero byte beside it, or three.
//!
//! The search of the bytes as they are finds no value written so, and four more readings of the
//! text do (`escaped.wide_options`). They are read of such a stretch alone: a zero byte by itself
//! says nothing, and most of what holds one (an archive, a program, a compressed file) has none.
//!
//! What counts as one is told from which bytes are zero, and never from what the others say: how
//! much text waits depends on it, and must tell nothing of a value (`redact.zig`).

const std = @import("std");
const scan = @import("scan.zig");

/// Finds each stretch of at least `min` such characters in a text that arrives in pieces.
pub const Finder = struct {
    /// The fewest characters a match can be made of.
    min: usize,
    /// How much of the text was taken.
    total: u64 = 0,
    /// The stretch under way, if it is told of: how many bytes from one character to the next.
    step: u8 = 0,
    /// How many zero bytes come before its next character.
    zeros: u8 = 0,
    runs: [steps.len]Run = @splat(.{}),
    /// The last bytes taken: a stretch is told of from its start on once it is long enough.
    tail: [tail_max]u8 = undefined,
    tail_len: usize = 0,

    const steps = [_]u8{ 2, 4 };
    const tail_max = 4 * scan.window_max;

    /// The characters in a row at the end of what was taken, when each is as far from the next.
    const Run = struct {
        start: u64 = 0,
        chars: usize = 0,
        zeros: u8 = 0,

        fn take(r: *Run, b: u8, at: u64, step: u8) void {
            const goes_on = if (r.zeros > 0) b == 0 else b != 0;
            if (r.chars > 0 and goes_on) {
                if (r.zeros > 0) {
                    r.zeros -= 1;
                    return;
                }
                r.chars += 1;
            } else if (b != 0) {
                r.* = .{ .start = at, .chars = 1 };
            } else {
                r.chars = 0;
                r.zeros = 0;
                return;
            }
            r.zeros = step - 1;
        }
    };

    pub fn isIn(f: *const Finder) bool {
        return f.step != 0;
    }

    /// Whether two characters or more of what may be a stretch were taken. One alone is taken again
    /// with the rest of its stretch: far enough before the next block that fills one (`feed`).
    fn underWay(f: *const Finder) bool {
        return for (f.runs) |r| {
            if (r.chars >= 2) break true;
        } else false;
    }

    /// Takes the next bytes. Of each stretch, `out.wideFrom(at)` is told where it starts,
    /// `out.wideText(bytes)` is given it, in as many parts as it comes in, and `out.wideEnd()` is told
    /// that it ended.
    pub fn feed(f: *Finder, bytes: []const u8, out: anytype) void {
        var i: usize = 0;
        // As far as what is looked at byte by byte goes: around what may be a stretch, and at both
        // ends of a piece.
        var until: usize = @min(bytes.len, tail_max);
        while (i < bytes.len) {
            if (f.step != 0) {
                i = f.goOn(bytes, i, out);
                until = @max(until, @min(bytes.len, i + tail_max));
                continue;
            }
            // A stretch under way goes on byte by byte: what it has so far is not looked for again.
            if (i >= until and !f.underWay()) {
                const next = @min(nextBlock(bytes, i), bytes.len);
                // Nothing of a stretch comes more than so far before the first block it fills.
                const from = @max(i, next -| tail_max);
                if (from > i) f.runs = @splat(.{});
                i = from;
                until = @min(bytes.len, next + tail_max);
                continue;
            }
            const at = f.total + i;
            for (&f.runs, steps) |*r, step| {
                r.take(bytes[i], at, step);
                if (r.chars < f.min) continue;
                f.step = step;
                f.zeros = r.zeros;
                out.wideFrom(r.start);
                const before: usize = @intCast(f.total -| r.start);
                if (before > 0) out.wideText(f.tail[f.tail_len - before .. f.tail_len]);
                out.wideText(bytes[if (before > 0) 0 else @intCast(r.start - f.total) .. i + 1]);
                f.runs = @splat(.{});
                break;
            }
            i += 1;
        }
        f.total += bytes.len;
        const keep = @min(f.tail_len, tail_max -| bytes.len);
        std.mem.copyForwards(u8, f.tail[0..keep], f.tail[f.tail_len - keep .. f.tail_len]);
        const take = @min(bytes.len, tail_max - keep);
        @memcpy(f.tail[keep..][0..take], bytes[bytes.len - take ..]);
        f.tail_len = keep + take;
    }

    /// Hands on what of `bytes[from..]` is in the stretch under way. Returns where it ends.
    fn goOn(f: *Finder, bytes: []const u8, from: usize, out: anytype) usize {
        var i = from;
        while (i < bytes.len) : (i += 1) {
            if (f.zeros > 0) {
                if (bytes[i] != 0) break;
                f.zeros -= 1;
            } else {
                if (bytes[i] == 0) break;
                f.zeros = f.step - 1;
            }
        }
        if (i > from) out.wideText(bytes[from..i]);
        if (i < bytes.len) {
            f.step = 0;
            out.wideEnd();
        }
        return i;
    }

    /// Where the next eight bytes are, from `from` on, that lie in a stretch: any stretch long
    /// enough fills some. The end of `bytes` when none do.
    fn nextBlock(bytes: []const u8, from: usize) usize {
        const V = @Vector(16, u8);
        var i = from;
        while (i + 16 <= bytes.len) : (i += 16) {
            const v: V = bytes[i..][0..16].*;
            const zeros: u16 = @bitCast(v == @as(V, @splat(0)));
            if (zeros == 0) continue;
            if (fills[zeros & 0xff]) return i;
            if (fills[zeros >> 8]) return i + 8;
        }
        return bytes.len;
    }

    /// Which zeros among eight bytes are those of a stretch.
    const fills: [256]bool = table: {
        var t: [256]bool = @splat(false);
        for ([_]u8{ 0x55, 0xaa, 0xee, 0xdd, 0xbb, 0x77 }) |zeros| t[zeros] = true;
        break :table t;
    };

    /// What is kept of the text is wiped.
    pub fn wipe(f: *Finder) void {
        std.crypto.secureZero(u8, &f.tail);
    }
};

const testing = std.testing;

/// Every stretch of a text, found byte by byte.
const Seen = struct {
    /// For each byte of the text, whether it was handed on.
    in: []bool,
    text: []const u8,
    at: u64 = 0,
    open: bool = false,
    failed: bool = false,

    pub fn wideFrom(s: *Seen, at: u64) void {
        if (s.open) s.failed = true;
        s.open = true;
        s.at = at;
    }
    pub fn wideText(s: *Seen, bytes: []const u8) void {
        const from: usize = @intCast(s.at);
        if (!s.open or !std.mem.eql(u8, s.text[from..][0..bytes.len], bytes)) s.failed = true;
        @memset(s.in[from..][0..bytes.len], true);
        s.at += bytes.len;
    }
    pub fn wideEnd(s: *Seen) void {
        if (!s.open) s.failed = true;
        s.open = false;
    }
};

test "a stretch under way where the finder would step over text is found" {
    const gpa = testing.allocator;
    const min = 12;
    // Each place a stretch may start around the first such place, in each width.
    for ([_]usize{ 2, 4 }) |width| for (0..Finder.tail_max + 32) |from| {
        errdefer std.debug.print("from {d}, {d} bytes to a character\n", .{ from, width });
        var text: [700]u8 = @splat('x');
        for (0..min) |k| {
            @memset(text[from + width * k ..][0..width], 0);
            text[from + width * k] = 'A' + @as(u8, @intCast(k));
        }
        const in = try gpa.alloc(bool, text.len);
        defer gpa.free(in);
        @memset(in, false);
        var seen: Seen = .{ .in = in, .text = &text };
        var f: Finder = .{ .min = min };
        f.feed(&text, &seen);
        try testing.expect(in[from]);
    };
}

test "every stretch of characters in UTF-16 or UTF-32 is found, however the text is cut, and nothing else is" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x81de);
    const rnd = prng.random();
    const min = 12;
    var found: usize = 0;
    for (0..4000) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        // Which characters are in a stretch long enough.
        var chars: std.ArrayList(usize) = .empty;
        defer chars.deinit(gpa);
        while (text.items.len < 600) switch (rnd.uintLessThan(u8, 4)) {
            0 => for (0..rnd.uintLessThan(usize, 120)) |_| try text.append(gpa, rnd.int(u8) | 1),
            1 => for (0..rnd.uintLessThan(usize, 30)) |_| try text.append(gpa, if (rnd.boolean()) 0 else 'a'),
            else => {
                // Two bytes that are none beside it, so that its end is known.
                try text.appendSlice(gpa, "xy");
                const width: usize = if (rnd.boolean()) 2 else 4;
                const n = rnd.uintLessThan(usize, 40);
                try text.appendNTimes(gpa, 0, if (rnd.boolean()) width - 1 else 0);
                for (0..n) |k| {
                    if (n >= min) try chars.append(gpa, text.items.len);
                    try text.append(gpa, 'A' + @as(u8, @intCast(k)));
                    try text.appendNTimes(gpa, 0, width - 1);
                }
                try text.appendSlice(gpa, "xy");
            },
        };
        const in = try gpa.alloc(bool, text.items.len);
        defer gpa.free(in);
        @memset(in, false);
        var seen: Seen = .{ .in = in, .text = text.items };
        var f: Finder = .{ .min = min };
        const most = ([_]usize{ 1, 9, 100, 1000 })[rnd.uintLessThan(usize, 4)];
        var at: usize = 0;
        while (at < text.items.len) {
            const n = @min(text.items.len - at, 1 + rnd.uintLessThan(usize, most));
            f.feed(text.items[at..][0..n], &seen);
            at += n;
        }
        try testing.expect(!seen.failed);
        for (chars.items) |k| try testing.expect(in[k]);
        found += chars.items.len;
        // What was handed on has a zero byte beside every other.
        for (in, 0..) |is, k| {
            if (is and text.items[k] != 0) try testing.expect((k > 0 and text.items[k - 1] == 0) or (k + 1 < in.len and text.items[k + 1] == 0));
        }
    }
    try testing.expect(found > 10_000);
}
