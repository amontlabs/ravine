//! What everyone knows of a key: how each kind of key starts, and what stands at one place in every
//! key of its kind (`secret-values-v2`: "12-character runs, excluding known public prefixes").
//!
//! A search for runs of a value answers a guess. A host that gives back what it is sent shows a
//! program 12 characters either as it wrote them or masked, so one that knows 11 of them in a row
//! learns the next with 64 guesses, and then all that follow. In base64, 12 characters hold 9 bytes,
//! and 8 known ones are enough. So nothing public of a value is searched for: a first guess is then
//! of 12 characters nobody knows.
//!
//! What is public may stand in a reply: it is no part of the secret. A start this file does not know
//! is searched for with the rest.

const std = @import("std");

/// How many bytes in a row of a value a search for runs of it replaces (`match.Options.window`).
pub const run_len = 12;

/// What of a key that begins with a known start is public besides that start.
const Then = union(enum) {
    nothing,
    /// The next such byte, when it comes soon, and all before it.
    through_next: u8,
    /// The last such byte and all before it.
    through_last: u8,
    /// This many bytes more.
    more: usize,
    /// All but this many bytes at the end.
    all_but: usize,
};

const Kind = struct { []const u8, Then };

/// The longest `through_next` looks.
const next_max = 24;

/// The first that fits a value says what is public of it, so a longer start stands before a shorter
/// one it begins with.
const kinds = [_]Kind{
    // The kind of the key and its version: `api03-`, `oat01-`.
    .{ "sk-ant-", .{ .through_next = '-' } },
    .{ "sk-proj-", .nothing },
    .{ "sk-svcacct-", .nothing },
    .{ "sk-admin-", .nothing },
    .{ "sk-or-v1-", .nothing },
    .{ "sk-lf-", .nothing },
    // The number of the account, which its publishable key shows too: 16 characters after the 5.
    .{ "sk_live_5", .{ .more = 16 } },
    .{ "sk_test_5", .{ .more = 16 } },
    .{ "rk_live_5", .{ .more = 16 } },
    .{ "rk_test_5", .{ .more = 16 } },
    .{ "sk_live_", .nothing },
    .{ "sk_test_", .nothing },
    .{ "rk_live_", .nothing },
    .{ "rk_test_", .nothing },
    .{ "sk-", .nothing },
    // The first part holds the number of the user.
    .{ "github_pat_", .{ .through_next = '_' } },
    .{ "ghp_", .nothing },
    .{ "gho_", .nothing },
    .{ "ghu_", .nothing },
    .{ "ghs_", .nothing },
    .{ "ghr_", .nothing },
    .{ "glpat-", .nothing },
    .{ "gldt-", .nothing },
    .{ "glrt-", .nothing },
    .{ "glptt-", .nothing },
    .{ "gloas-", .nothing },
    // The numbers of the team, the app and the user.
    .{ "xoxb-", .{ .through_last = '-' } },
    .{ "xoxp-", .{ .through_last = '-' } },
    .{ "xoxa-", .{ .through_last = '-' } },
    .{ "xapp-", .{ .through_last = '-' } },
    // A macaroon: what it allows is plain text in it, and its signature, 32 bytes, ends it.
    .{ "pypi-", .{ .all_but = 42 } },
    .{ "npm_", .nothing },
    .{ "rubygems_", .nothing },
    .{ "dckr_pat_", .nothing },
    .{ "dckr_oat_", .nothing },
    .{ "AIzaSy", .nothing },
    .{ "GOCSPX-", .nothing },
    .{ "ya29.", .nothing },
    // "BedrockAPIKey-" in base64.
    .{ "ABSKQmVkcm9ja0FQSUtleS", .nothing },
    .{ "ATATT3xFfGF0", .nothing },
    .{ "ATCTT3xFfGF0", .nothing },
    .{ "AGE-SECRET-KEY-1", .nothing },
    .{ "dop_v1_", .nothing },
    .{ "doo_v1_", .nothing },
    .{ "dor_v1_", .nothing },
    .{ "shpat_", .nothing },
    .{ "shpca_", .nothing },
    .{ "shpss_", .nothing },
    .{ "sbp_", .nothing },
    .{ "sb_secret_", .nothing },
    // The organisation and its address, as JSON in base64.
    .{ "sntrys_", .{ .through_last = '_' } },
    .{ "sntryu_", .nothing },
    .{ "lin_api_", .nothing },
    .{ "secret_", .nothing },
    .{ "whsec_", .nothing },
    .{ "tskey-", .{ .through_last = '-' } },
    .{ "nvapi-", .nothing },
    .{ "pplx-", .nothing },
    .{ "tvly-", .nothing },
    .{ "gsk_", .nothing },
    .{ "xai-", .nothing },
    .{ "glsa_", .nothing },
    // `{"k":"` in base64.
    .{ "eyJrIjoi", .nothing },
    .{ "hvs.", .nothing },
    .{ "SG.", .nothing },
    // The name of the environment stands before the last dot of a service's token.
    .{ "dp.st.", .{ .through_last = '.' } },
    .{ "dp.pt.", .nothing },
    .{ "dp.ct.", .nothing },
    .{ "dp.sa.", .nothing },
    .{ "dapi", .nothing },
    .{ "key-", .nothing },
};

/// The words a value may begin with when it was copied from an `Authorization` header.
const schemes = [_][]const u8{ "Bearer ", "bearer ", "Token ", "token ", "Bot ", "Basic " };

/// How many bytes at the start of `value` are public.
pub fn publicStart(value: []const u8) usize {
    for (schemes) |s| {
        if (std.mem.startsWith(u8, value, s)) return s.len + publicStart(value[s.len..]);
    }
    for (kinds) |kind| {
        const start, const then = kind;
        if (!std.mem.startsWith(u8, value, start)) continue;
        const rest = value[start.len..];
        return start.len + switch (then) {
            .nothing => 0,
            .through_next => |b| if (std.mem.findScalar(u8, rest[0..@min(rest.len, next_max)], b)) |at| at + 1 else 0,
            .through_last => |b| if (std.mem.findScalarLast(u8, rest, b)) |at| at + 1 else 0,
            .more => |n| @min(n, rest.len),
            .all_but => |n| rest.len -| n,
        };
    }
    return signed(value) orelse numbered(value) orelse 0;
}

/// A token of parts joined by dots. One of three ends with its signature, and what it says of its
/// owner, or their number, is plain base64 before it: a JWT, a Discord bot's token. Of an encrypted
/// JWT, five parts, only the first is. Any other value with dots, a password or an address among
/// them, says nothing of what is public in it.
fn signed(value: []const u8) ?usize {
    const first = std.mem.findScalar(u8, value, '.') orelse return null;
    const last = std.mem.findScalarLast(u8, value, '.') orelse return null;
    const signature_min = 27;
    const jwt = std.mem.startsWith(u8, value, "eyJ");
    if (std.mem.countScalar(u8, value, '.') == 2 and value.len - last > signature_min and (jwt or isNumber(value[0..first]))) return last + 1;
    return if (jwt) first + 1 else null;
}

/// Whether `part` is a number of 15 to 24 digits in base64, as the number of a Discord bot is.
fn isNumber(part: []const u8) bool {
    var buf: [24]u8 = undefined;
    const base64 = std.base64.url_safe_no_pad.Decoder;
    const n = base64.calcSizeForSlice(part) catch return false;
    if (n < 15 or n > buf.len) return false;
    base64.decode(buf[0..n], part) catch return false;
    return std.mem.findNone(u8, buf[0..n], "0123456789") == null;
}

/// A Telegram bot's token: the bot's number, which its name gives to anyone, then `:AA`.
fn numbered(value: []const u8) ?usize {
    const colon = std.mem.findNone(u8, value, "0123456789") orelse return null;
    if (colon < 6 or value[colon] != ':') return null;
    return colon + 1 + @as(usize, if (std.mem.startsWith(u8, value[colon + 1 ..], "AA")) 2 else 0);
}

/// "OpenAI" in base64, which stands in the middle of each of its keys.
const openai_mark = "T3Blbk" ++ "FJ";

/// A part of a value that only its owner knows.
pub const Part = struct { start: usize, end: usize };
pub const parts_max = 2;

/// The parts of `value` to search for runs of, past the `known` bytes at its start: two when a mark
/// everyone knows stands between them, in `out`.
pub fn parts(value: []const u8, known: usize, out: *[parts_max]Part) []const Part {
    out[0] = .{ .start = known, .end = value.len };
    const at = std.mem.findPos(u8, value, known, openai_mark) orelse return out[0..1];
    const after = at + openai_mark.len;
    // Every part holds a run: a shorter one would shorten the runs searched for on its host.
    if (at - known < run_len or value.len - after < run_len) return out[0..1];
    out[0].end = at;
    out[1] = .{ .start = after, .end = value.len };
    return out[0..2];
}

test "what is public of each kind of key" {
    const a40 = "0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8s9T";
    const cases = [_]struct { []const u8, usize }{
        .{ "sk-ant-" ++ "api03-" ++ a40, 13 },
        .{ "sk-ant-" ++ "admin01-" ++ a40, 15 },
        .{ "sk-ant-" ++ a40, 7 },
        .{ "sk-proj-" ++ a40, 8 },
        .{ "sk-" ++ a40, 3 },
        .{ "sk_live_" ++ "51BTUDGJAJfZb9HEB" ++ a40, 25 },
        .{ "sk_live_" ++ a40, 8 },
        .{ "github_pat_" ++ "11ABCDEFG0123456789abc_" ++ a40, 34 },
        .{ "xoxb-" ++ "012345678901-0123456789012-" ++ a40, 32 },
        .{ "7123456789:AA" ++ a40, 13 },
        .{ "7123456789:" ++ a40, 11 },
        .{ "Bearer sk-ant-" ++ "api03-" ++ a40, 20 },
        .{ "eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYSJ9." ++ a40, 38 },
        .{ "eyJhbGciOiJkaXIifQ..aXY." ++ a40 ++ ".tag", 19 },
        // A Discord bot's, whose first part is its number.
        .{ "MTIzNDU2Nzg5MDEyMzQ1Njc4.GaBcDe." ++ a40, 32 },
        .{ "SG." ++ "0a1B2c3D4e5F6g7H8i9J0k." ++ a40, 3 },
        .{ "dp.st." ++ "production." ++ a40, 17 },
        .{ "dp.st." ++ a40, 6 },
        .{ "dp.pt." ++ a40, 6 },
        // Two dots and a long end are no signed token by themselves.
        .{ "1000." ++ "8cb99d3f5e7a1b2c4d6e8f9012349be9." ++ "0a1b2c3d4e5f60718293a4b5c6d7e8f9", 0 },
        .{ "https://ci:Zq7b4Fk0aN2uVxR9@git.example.com/acme-org/deploy-configuration", 0 },
        // No kind of key: a password, a number, a name with dots.
        .{ "correct-horse-battery-staple", 0 },
        .{ "123456789012345678901234", 0 },
        .{ "12:34:56 and more of it", 0 },
        .{ "a.b.c", 0 },
        .{ "", 0 },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], publicStart(case[0]));
    }
}

test "a mark in the middle of a key parts it only where a run stands on each side" {
    var buf: [parts_max]Part = undefined;
    const twelve = "0a1B2c3D4e5F";
    try std.testing.expectEqualSlices(Part, &.{ .{ .start = 3, .end = 15 }, .{ .start = 23, .end = 35 } }, parts("sk-" ++ twelve ++ openai_mark ++ twelve, 3, &buf));
    try std.testing.expectEqualSlices(Part, &.{.{ .start = 3, .end = 34 }}, parts("sk-" ++ twelve ++ openai_mark ++ twelve[1..], 3, &buf));
    try std.testing.expectEqualSlices(Part, &.{.{ .start = 0, .end = 12 }}, parts(twelve, 0, &buf));
}
