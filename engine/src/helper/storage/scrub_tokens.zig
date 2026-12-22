//! What a login token is to a fork's scrub (`scrub.zig`): a known program's prefix, and enough of
//! the characters that follow one, together or split as text files split them.

const std = @import("std");

/// The longest token overwritten past its prefix.
pub const token_span_max = 512;
/// The shortest token, its prefix and what follows. The tokens of every program known are of 26
/// bytes or more. Four bytes that are a prefix come by chance once in each GiB of compressed or
/// encrypted files, and zeros there would break the file: with these eight more, once in many
/// disks.
pub const token_min = 12;
/// The longest prefix of a token.
pub const prefix_max = 64;
/// The most splits looked past in one token: enough for two of a terminal's after its prefix and a
/// few of an address or a page among the characters that make `token_min`.
const splits_max = 16;

/// Whether `c` can be part of a token after its prefix.
pub fn tokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

/// The end of the token of prefix `t` that starts at `i` in `bytes`, or null when what follows the
/// prefix makes no token. The token ends where its characters stop. One of fewer than `token_min`
/// characters there is still a token when a text file splits it at that place and it goes on after:
/// without its prefix the rest is no login.
pub fn tokenEnd(bytes: []const u8, i: usize, t: []const u8) ?usize {
    const end = runEnd(bytes, i + t.len, token_span_max);
    if (end - i >= token_min or goesOn(bytes, end, end - i)) return end;
    return null;
}

/// Where the token characters from `at` stop, `most` of them at most.
fn runEnd(bytes: []const u8, at: usize, most: usize) usize {
    var end = at;
    while (end < bytes.len and end - at < most and tokenChar(bytes[end])) end += 1;
    return end;
}

/// Whether a token of `had` characters that stop at `at` goes on past what a text file puts there.
/// A backslash says so by itself: what it escapes may be any character. Past any other split there
/// must be characters enough for a token: a list of prefixes, or a program that looks for one, has
/// none.
fn goesOn(bytes: []const u8, from: usize, had: usize) bool {
    var at = from;
    var chars = had;
    var broken = false;
    for (0..splits_max) |_| {
        if (at < bytes.len and bytes[at] == '\\') return true;
        const s = splitAt(bytes[at..]) orelse return false;
        // A second end of line starts another text.
        if (s.line and broken) return false;
        broken = broken or s.line;
        at += s.len;
        const end = runEnd(bytes, at, token_min);
        chars += @intFromBool(s.stands) + (end - at);
        if (chars >= token_min) return true;
        at = end;
    }
    return false;
}

const Split = struct {
    len: usize,
    /// It stands for a character of the token.
    stands: bool = false,
    /// It is the end of a line.
    line: bool = false,
};

/// What splits a token at the start of `b`: how an address, a page or a mail writes a character, a
/// tag, a terminal's colour, the end of a line that was wrapped with the next one's indent or
/// quote marks, the quotes between two texts that are joined, or a mark of no width.
fn splitAt(b: []const u8) ?Split {
    if (b.len < 2) return null;
    switch (b[0]) {
        '%' => return if (b.len >= 3 and hex(b[1]) and hex(b[2])) .{ .len = 3, .stands = true } else null,
        '=' => {
            if (lineEnd(b[1..])) |n| return .{ .len = 1 + n, .line = true };
            return if (b.len >= 3 and hex(b[1]) and hex(b[2])) .{ .len = 3, .stands = true } else null;
        },
        '&' => {
            const end = std.mem.indexOfScalar(u8, b[0..@min(b.len, 12)], ';') orelse return null;
            for (b[1..end]) |c| if (!std.ascii.isAlphanumeric(c) and c != '#') return null;
            return .{ .len = end + 1, .stands = true };
        },
        '<' => {
            const end = std.mem.indexOfAny(u8, b[1..@min(b.len, 256)], "<>") orelse return null;
            return if (b[1 + end] == '>') .{ .len = end + 2 } else null;
        },
        // A control sequence: its parameters, then the letter that ends it.
        0x1B => {
            if (b[1] != '[') return null;
            for (b[2..@min(b.len, 32)], 3..) |c, n| switch (c) {
                0x20...0x3F => {},
                0x40...0x7E => return .{ .len = n },
                else => return null,
            };
            return null;
        },
        '\r', '\n' => {
            var n = lineEnd(b) orelse return null;
            while (n < @min(b.len, 256) and (b[n] == ' ' or b[n] == '\t' or b[n] == '>')) n += 1;
            return .{ .len = n, .line = true };
        },
        '"', '\'', '`' => {
            // Another text joined to this one, with a plus or with nothing but spaces between.
            const n = 1 + (std.mem.indexOfNone(u8, b[1..@min(b.len, 256)], " \t\r\n+") orelse return null);
            if (b[n] == '"' or b[n] == '\'' or b[n] == '`') return .{ .len = n + 1 };
            return if (n == 1) .{ .len = 1 } else null;
        },
        // UTF-8's zero-width space and joiners, and its soft hyphen.
        0xE2 => return if (b.len >= 3 and b[1] == 0x80 and b[2] >= 0x8B and b[2] <= 0x8D) .{ .len = 3 } else null,
        0xC2 => return if (b[1] == 0xAD) .{ .len = 2 } else null,
        else => return null,
    }
}

fn hex(c: u8) bool {
    return std.ascii.isHex(c);
}

/// The length of the end of a line at the start of `b`.
fn lineEnd(b: []const u8) ?usize {
    if (std.mem.startsWith(u8, b, "\r\n")) return 2;
    return if (std.mem.startsWith(u8, b, "\n")) 1 else null;
}

const testing = std.testing;

/// The shortest token each known program gives: its prefix, and how many characters follow it.
const shortest = [_]struct { []const u8, usize }{
    .{ "ghp_", 36 },        .{ "gho_", 36 },   .{ "ghu_", 36 },    .{ "ghs_", 36 },     .{ "ghr_", 36 },
    .{ "github_pat_", 82 }, .{ "glpat-", 20 }, .{ "sk-ant-", 80 }, .{ "sk-proj-", 48 }, .{ "sk-svcacct-", 48 },
    .{ "sk-admin-", 48 },   .{ "xoxb-", 29 },  .{ "xoxp-", 29 },   .{ "ya29.", 40 },
};

test "the shortest token of every known program is a token, whatever follows it" {
    const known = @import("scrub.zig").login_token_prefixes;
    try testing.expectEqual(known.len, shortest.len);
    for (known, shortest) |prefix, s| {
        try testing.expectEqualStrings(prefix, s[0]);
        var buf: [128]u8 = @splat('7');
        @memcpy(buf[0..prefix.len], prefix);
        const len = prefix.len + s[1];
        try testing.expectEqual(len, tokenEnd(buf[0..len], 0, prefix));
        for ([_]u8{ 0, '\n', '"', '\\', 0xFF }) |after| {
            buf[len] = after;
            try testing.expectEqual(len, tokenEnd(buf[0 .. len + 1], 0, prefix));
        }
    }
}
