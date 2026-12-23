//! The credentials in text that Git reads as no value: the comments of a config, its lines that do
//! not read, and the messages of a repository's logs (`.git/logs`). An import takes them out of its
//! copy, and leaves the rest as it was written:
//!
//! - the userinfo of each URL, as in a config's values (`remotes.withoutUserinfo`);
//! - each key of a known program, told by how it starts;
//! - what is given to a name that says it is a secret, as `token=...` or `password: ...`. In a
//!   comment a value may hold spaces, so all that follows it on the line goes. A log's message is
//!   what a person wrote of a commit, or a command with its URL: only a value written against its
//!   `=` goes there, up to its end.

const std = @import("std");
const remotes = @import("remotes.zig");

pub const Kind = enum { comment, log };

pub const Stripped = struct { text: []u8, removed: u16 };

/// `text`, line by line, without its credentials, and how many there were.
pub fn stripAll(gpa: std.mem.Allocator, text: []const u8, kind: Kind) error{OutOfMemory}!Stripped {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacityPrecise(gpa, text.len);
    var removed: u16 = 0;
    var at: usize = 0;
    while (at < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |nl| nl + 1 else text.len;
        removed +|= try strip(gpa, &out, text[at..end], kind);
        at = end;
    }
    return .{ .text = try out.toOwnedSlice(gpa), .removed = removed };
}

/// Appends `line` to `out` without its credentials, the end of the line kept, and gives how many
/// there were.
pub fn strip(gpa: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8, kind: Kind) error{OutOfMemory}!u16 {
    const body = std.mem.trimEnd(u8, line, "\r\n");
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(gpa);
    var removed = try remotes.withoutUserinfo(gpa, &clean, body, .prose);
    const text = clean.items;
    var kept: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (keyEnd(text, i)) |end| {
            try out.appendSlice(gpa, text[kept..i]);
            kept = end;
            i = end;
            removed +|= 1;
        } else if (secretAt(text, i, kind)) |secret| {
            try out.appendSlice(gpa, text[kept..secret.start]);
            kept = secret.end;
            i = secret.end;
            removed +|= 1 +| secret.more;
        } else i += 1;
    }
    try out.appendSlice(gpa, text[kept..]);
    try out.appendSlice(gpa, line[body.len..]);
    return removed;
}

/// Appends `text` to `out` with every key of a known program removed, and gives how many were.
pub fn stripKeys(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!u16 {
    var removed: u16 = 0;
    var kept: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (keyEnd(text, i)) |end| {
            try out.appendSlice(gpa, text[kept..i]);
            kept = end;
            i = end;
            removed +|= 1;
        } else i += 1;
    }
    try out.appendSlice(gpa, text[kept..]);
    return removed;
}

/// How the keys of known programs start.
const key_starts = [_][]const u8{
    "ghp_",     "gho_",     "ghu_",        "ghs_",      "ghr_",  "github_pat_", "glpat-",   "gldt-",    "glrt-",
    "glptt-",   "gloas-",   "xoxb-",       "xoxp-",     "xoxa-", "xapp-",       "pypi-",    "npm_",     "dckr_pat_",
    "sk-ant-",  "sk-proj-", "sk-svcacct-", "sk-admin-", "ya29.", "AIza",        "sk_live_", "rk_live_", "dop_v1_",
    "lin_api_", "GOCSPX-",  "hf_",         "AKIA",      "ASIA",  "ATATT",       "sk_test_", "rk_test_", "dckr_oat_",
    "ATCTT",    "atlasv1.", "shpat_",
};

/// The fewest characters of a key after its start. One of them at least is a digit: names have none.
const key_min = 16;

/// Where the key that starts at `i` ends; null when none does.
fn keyEnd(text: []const u8, i: usize) ?usize {
    if (i > 0 and std.ascii.isAlphanumeric(text[i - 1])) return null;
    for (key_starts) |start| {
        if (!std.mem.startsWith(u8, text[i..], start)) continue;
        const from = i + start.len;
        var end = from;
        while (end < text.len and (isNameChar(text[end]) or text[end] == '.')) end += 1;
        if (end - from >= key_min and std.mem.indexOfAny(u8, text[from..end], "0123456789") != null) return end;
    }
    // Legacy OpenAI keys (`sk-<alphanumeric>`) carry no hyphens, so branch names such as
    // `sk-refactor-2024-auth-module` stay untouched.
    if (std.mem.startsWith(u8, text[i..], "sk-")) {
        const from = i + 3;
        var end = from;
        while (end < text.len and std.ascii.isAlphanumeric(text[end])) end += 1;
        if (end - from >= 20 and (end == text.len or !isNameChar(text[end])) and
            std.mem.indexOfAny(u8, text[from..end], "0123456789") != null) return end;
    }
    return null;
}

/// Where a value stands, and how many more secrets stand behind it in what goes with it.
const Secret = struct { start: usize, end: usize, more: u16 = 0 };

/// The value given to the name that starts at `i`, when that is a secret's.
fn secretAt(text: []const u8, i: usize, kind: Kind) ?Secret {
    if (i > 0 and isNameChar(text[i - 1])) return null;
    var at = i;
    while (at < text.len and isNameChar(text[at])) at += 1;
    if (!isSecretName(text[i..at])) return null;
    switch (kind) {
        .comment => {
            at = afterBlanks(text, at);
            if (at >= text.len or (text[at] != '=' and text[at] != ':')) return null;
            const start = at + 1;
            // `secret://` is a scheme.
            if (std.mem.startsWith(u8, text[at..], "://")) return null;
            at = afterBlanks(text, start);
            if (at >= text.len) return null;
            var secret: Secret = .{ .start = start, .end = text.len };
            at = wordEnd(text, at, " \t");
            while (at < text.len) {
                if (secretAt(text, at, kind)) |next| {
                    secret.more = 1 +| next.more;
                    break;
                }
                at += 1;
            }
            return secret;
        },
        .log => {
            if (at >= text.len or text[at] != '=') return null;
            const end = wordEnd(text, at + 1, " \t&'\"");
            return if (end > at + 1) .{ .start = at + 1, .end = end } else null;
        },
    }
}

fn wordEnd(text: []const u8, from: usize, ends: []const u8) usize {
    return std.mem.indexOfAnyPos(u8, text, from, ends) orelse text.len;
}

fn afterBlanks(text: []const u8, from: usize) usize {
    return std.mem.indexOfNonePos(u8, text, from, " \t") orelse text.len;
}

fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
}

/// Whether a value of `name` is a secret: `token`, `GITHUB_TOKEN`, `accessToken`, `smtpPass`.
pub fn isSecretName(name: []const u8) bool {
    for ([_][]const u8{ "token", "password", "passwd", "secret", "_pass", "-pass", "smtppass", "extraheader", "apikey", "api_key", "api-key" }) |end| {
        if (std.ascii.endsWithIgnoreCase(name, end)) return true;
    }
    // `compass` ends as `pass` does.
    return std.ascii.eqlIgnoreCase(name, "pass");
}

test "random text loses what is planted in it, and no text without a secret changes" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const plain = [_][]const u8{ "a", " ", "\t", "://", "/", "pass", "tokens", "x=1", "\"", "é", "&", "-", "1700000000", "\r", "me", "?", "." };
    const planted = [_]struct { []const u8, []const u8 }{
        .{ " https://u:PLANTED@h/x ", " https://h/x " },
        .{ " ghp_PLANTED0123456789 ", "  " },
        .{ " https://h/x?token=PLANTED&y ", " https://h/x?token=&y " },
    };
    var prng = std.Random.DefaultPrng.init(0x5EC2E7);
    const r = prng.random();
    for (0..4000) |_| {
        var given: std.ArrayList(u8) = .empty;
        defer given.deinit(gpa);
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(gpa);
        var removed: u16 = 0;
        for (0..r.uintLessThan(usize, 12)) |_| {
            if (r.uintLessThan(u8, 6) == 0) {
                const p = planted[r.uintLessThan(usize, planted.len)];
                try given.appendSlice(gpa, p[0]);
                try want.appendSlice(gpa, p[1]);
                removed += 1;
            } else {
                const piece = if (r.uintLessThan(u8, 8) == 0) "\n" else plain[r.uintLessThan(usize, plain.len)];
                try given.appendSlice(gpa, piece);
                try want.appendSlice(gpa, piece);
            }
        }
        const got = try stripAll(gpa, given.items, .log);
        defer gpa.free(got.text);
        try testing.expectEqualStrings(want.items, got.text);
        try testing.expectEqual(removed, got.removed);
    }
}

test "a branch name starting with sk- stays in a reflog while real sk- keys are stripped" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const branch_line = "0000 1111 me <m@e> 1700000000 +0000\tcheckout: moving from main to sk-refactor-2024-auth-module\n";
    const kept = try stripAll(gpa, branch_line, .log);
    defer gpa.free(kept.text);
    try testing.expectEqualStrings(branch_line, kept.text);
    try testing.expectEqual(@as(u16, 0), kept.removed);

    const legacy = try stripAll(gpa, "commit: key sk-AbCdEf0123456789GhIjKlMnOp done\n", .log);
    defer gpa.free(legacy.text);
    try testing.expectEqualStrings("commit: key  done\n", legacy.text);
    try testing.expectEqual(@as(u16, 1), legacy.removed);

    const prefixed = try stripAll(gpa, "commit: key sk-ant-api03-AbCdEf0123456789GhIj done\n", .log);
    defer gpa.free(prefixed.text);
    try testing.expectEqualStrings("commit: key  done\n", prefixed.text);
    try testing.expectEqual(@as(u16, 1), prefixed.removed);
}
