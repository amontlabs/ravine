//! For tests: a text as a stranger could have written it, made from a good one by a few changes.
//! The same seed gives the same texts, so a failure is seen again.

const std = @import("std");

/// What is put into a text: the signs JSON and a reading map are made of, where one too many or
/// one of the wrong kind changes what everything after it is, and values at the edges.
const pieces = [_][]const u8{
    "{",  "}",  "[",           "]",     ",",             ":",       "\"",       "\\",           "\\u",            "\n",
    "(",  ")",  "=",           "#",     ".",             "*",       "|",        "\x00",         "\x1b[2J",        "\xff",
    "é",
    "1",  "-",  "1e999",       "null",  "true",          "\"v\":1", "\"v\":1,", "\"id\":\"a\"", "[1}",            "{\"a\"",
    "{}", "[]", "\"\\ud800\"", "65536", "when x = last", "if ",     "else ",    "\"\"",         "[[[[[[[[[[[[[[",
};

/// One changed copy of `text`, in `out`.
pub fn mutate(random: std.Random, gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, text);
    for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
        const at = random.uintAtMost(usize, out.items.len);
        const n = @min(random.intRangeAtMost(usize, 1, 24), out.items.len - at);
        switch (random.uintLessThan(u8, 8)) {
            0, 1, 2 => try out.insertSlice(gpa, at, pieces[random.uintLessThan(usize, pieces.len)]),
            3, 4 => {
                const piece = pieces[random.uintLessThan(usize, pieces.len)];
                try out.replaceRange(gpa, at, @min(piece.len, out.items.len - at), piece);
            },
            5 => try out.replaceRange(gpa, at, n, ""),
            6 => {
                // The same part twice: a name given again.
                const again = try gpa.dupe(u8, out.items[at..][0..n]);
                defer gpa.free(again);
                try out.insertSlice(gpa, at, again);
            },
            else => if (random.uintLessThan(u8, 4) == 0) out.shrinkRetainingCapacity(at),
        }
    }
}
