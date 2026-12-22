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

/// Whether `text` holds a whole key of a known program, by the length and the characters of the
/// keys it gives. A name of words that only starts like one holds none.
pub fn holdsKey(text: []const u8, tokens: []const []const u8) bool {
    for (tokens) |t| {
        var at: usize = 0;
        // Each turn looks at one place the prefix is at, past the last.
        while (std.mem.indexOfPos(u8, text, at, t)) |i| : (at = i + 1) {
            if (isKey(text, i, t)) return true;
        }
    }
    return false;
}

/// Whether what follows prefix `t` at `i` makes a whole key. Of a prefix that is none of the known
/// programs', any token is one.
fn isKey(text: []const u8, i: usize, t: []const u8) bool {
    const rest = text[i + t.len ..];
    // The characters of base64 as an address writes it: no dot.
    const dense = rest[0 .. std.mem.indexOfNone(u8, rest, letters ++ capitals ++ digits ++ "-_") orelse rest.len];
    const is = struct {
        fn any(prefix: []const u8, of: []const []const u8) bool {
            for (of) |o| if (std.mem.eql(u8, prefix, o)) return true;
            return false;
        }
    }.any;
    if (is(t, &.{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" })) {
        if (plain(dense) >= 36) return true;
        // An app's token of its number and a signed text, since 2026.
        const number = std.mem.indexOfNone(u8, dense, digits) orelse return false;
        return number > 0 and std.mem.startsWith(u8, dense[number..], "_eyJ");
    }
    if (is(t, &.{"github_pat_"})) return plain(dense) == 22 and dense.len > 23 and dense[22] == '_' and plain(dense[23..]) >= 59;
    if (is(t, &.{"glpat-"})) return dense.len >= 20 and std.mem.indexOfAny(u8, dense, capitals ++ digits) != null;
    if (is(t, &.{"sk-ant-"})) {
        // The kind of key and its version: `api03-`, `oat01-`.
        const kind = std.mem.indexOfScalar(u8, dense, '-') orelse return false;
        return kind >= 3 and std.ascii.isDigit(dense[kind - 1]) and std.ascii.isDigit(dense[kind - 2]) and dense.len - kind > 80;
    }
    if (is(t, &.{ "sk-proj-", "sk-svcacct-", "sk-admin-" })) {
        // "OpenAI" in base64, in the middle of each of its keys.
        const mark = std.mem.indexOf(u8, dense, "T3BlbkFJ") orelse return false;
        return mark >= 20 and dense.len - mark >= 28;
    }
    if (is(t, &.{ "xoxb-", "xoxp-" })) {
        const workspace = std.mem.indexOfNone(u8, dense, digits) orelse return false;
        return workspace >= 8 and dense[workspace] == '-' and dense.len - workspace > 18;
    }
    if (is(t, &.{"ya29."})) {
        const all = text[i + t.len .. runEnd(text, i + t.len, token_span_max)];
        return all.len >= 40 and std.mem.indexOfAny(u8, all, capitals) != null and std.mem.indexOfAny(u8, all, digits) != null;
    }
    return tokenEnd(text, i, t) != null;
}

const letters = "abcdefghijklmnopqrstuvwxyz";
const capitals = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
const digits = "0123456789";

/// How many letters and digits `bytes` starts with.
fn plain(bytes: []const u8) usize {
    return std.mem.indexOfNone(u8, bytes, letters ++ capitals ++ digits) orelse bytes.len;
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

test "a name of words that starts like a key holds none, and a key in a name is one" {
    const known = @import("scrub.zig").login_token_prefixes;
    const words = [_][]const u8{
        "task-admin-list.tsx",
        "risk-admin-2026-Q1-report-for-the-finance-department-final-version.pdf",
        "task-ant-colony-optimization-with-a-very-long-name-that-goes-on-and-on-and-on-and-on-and-on.py",
        "ghp_helper_module_for_the_pages_of_every_repository_2.rb",
        "glpat-rotation-helper-script.sh",
        "disk-project-x",
        "maya29.scene-of-the-castle-at-night-with-more-light-in-it.mb",
        "xoxb-tokens-and-how-they-are-made-in-2026.md",
    };
    for (words) |w| {
        errdefer std.debug.print("taken for a key: {s}\n", .{w});
        try testing.expect(!holdsKey(w, &known));
    }
    const a36 = "0123456789abcdefghijABCDEFGHIJ012345";
    const a59 = a36 ++ "0123456789abcdefghijABC";
    const keys = [_][]const u8{
        "token-ghp_" ++ a36 ++ ".txt",               "gho_" ++ a36,                                                  "ghu_" ++ a36,
        "ghs_" ++ a36,                               "ghs_1234567_eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiIxMjM0NTY3In0.sig", "ghr_" ++ a36 ++ a36,
        "github_pat_11ABCDEFG0123456789abc_" ++ a59, "glpat-abcDEF0123456789-_xy",                                   "sk-ant-api03-" ++ a36 ++ "-_" ++ a59,
        "sk-ant-oat01-" ++ a36 ++ "-_" ++ a59,       "sk-proj-0123456789abcdefghijT3BlbkFJ0123456789abcdefghij",     "sk-svcacct-" ++ a59 ++ "T3BlbkFJ" ++ a59,
        "sk-admin-" ++ a59 ++ "T3BlbkFJ" ++ a59,     "xoxb-012345678901-0123456789012-abcdefghijABCDEFGHIJ0123",     "xoxp-0123456789-abcdefghijABCDEFGHIJ",
        "ya29.a0" ++ a59,
    };
    for (keys) |k| {
        errdefer std.debug.print("not taken for a key: {s}\n", .{k});
        try testing.expect(holdsKey(k, &known));
    }
    for (known) |prefix| {
        for (keys) |k| {
            if (std.mem.indexOf(u8, k, prefix) != null) break;
        } else return error.TestUnexpectedResult;
    }
}
