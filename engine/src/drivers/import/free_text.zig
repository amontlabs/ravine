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

/// Prefixes whose real tokens are strictly alphanumeric (no `-` or `_`), so repository or branch
/// names such as `npm_package_builder_v2_tools` and `hf_transformers_upgrade_4_40` stay untouched.
const alnum_key_starts = [_][]const u8{
    "ghp_", "gho_", "ghu_", "ghr_", "npm_", "hf_", "AKIA", "ASIA", "shpat_",
};

/// Prefixes whose real tokens may carry `-`, `_` or `.` inside them.
const key_starts = [_][]const u8{
    "ghs_",     "github_pat_", "glpat-",   "gldt-",     "glrt-",     "glptt-",  "gloas-", "xoxb-",
    "xoxp-",    "xoxa-",       "xapp-",    "dckr_pat_", "dckr_oat_", "ya29.",   "AIza",   "sk_live_",
    "rk_live_", "sk_test_",    "rk_test_", "dop_v1_",   "lin_api_",  "GOCSPX-", "ATATT",  "ATCTT",
    "atlasv1.", "sk-or-v1-",   "sk-lf-",   "sk-None-",
};

/// Prefixes under `sk-` whose real keys carry mixed case (or an Anthropic version tag such as
/// `api03-`), so all-lowercase branch or repo names like `sk-admin-dashboard-redesign-2024` stay.
const sk_sub_starts = [_][]const u8{ "sk-ant-", "sk-proj-", "sk-svcacct-", "sk-admin-" };

/// The fewest characters of a key after its start. One of them at least is a digit: names have none.
const key_min = 16;

/// Where the key that starts at `i` ends; null when none does.
fn keyEnd(text: []const u8, i: usize) ?usize {
    if (i > 0 and std.ascii.isAlphanumeric(text[i - 1])) return null;
    for (alnum_key_starts) |start| {
        if (!std.mem.startsWith(u8, text[i..], start)) continue;
        const from = i + start.len;
        var end = from;
        while (end < text.len and std.ascii.isAlphanumeric(text[end])) end += 1;
        if (end - from >= key_min and (end == text.len or !isNameChar(text[end])) and
            std.mem.indexOfAny(u8, text[from..end], "0123456789") != null) return end;
    }
    if (std.mem.startsWith(u8, text[i..], "pypi-")) {
        const from = i + "pypi-".len;
        var end = from;
        while (end < text.len and (isNameChar(text[end]) or text[end] == '.')) end += 1;
        const body = text[from..end];
        if (body.len >= key_min and (std.mem.startsWith(u8, body, "AgE") or std.mem.indexOfScalar(u8, body, '-') == null) and
            std.mem.indexOfAny(u8, body, "0123456789") != null) return end;
    }
    for (sk_sub_starts) |start| {
        if (!std.mem.startsWith(u8, text[i..], start)) continue;
        const from = i + start.len;
        var end = from;
        while (end < text.len and (isNameChar(text[end]) or text[end] == '.')) end += 1;
        const body = text[from..end];
        if (body.len >= key_min and std.mem.indexOfAny(u8, body, "0123456789") != null and
            (hasUpper(body) or isAnthropicKind(start, body))) return end;
    }
    for (key_starts) |start| {
        if (!std.mem.startsWith(u8, text[i..], start)) continue;
        const from = i + start.len;
        var end = from;
        while (end < text.len and (isNameChar(text[end]) or text[end] == '.')) end += 1;
        if (end - from >= key_min and std.mem.indexOfAny(u8, text[from..end], "0123456789") != null) return end;
    }
    // Legacy OpenAI (`sk-<mixed alnum>`) and lowercase-hex (`sk-<32 hex>`, e.g. DeepSeek/DashScope)
    // keys carry at least 20 alphanumeric bytes before any punctuation, so branch names such as
    // `sk-refactor-2024-auth-module` stay untouched.
    if (std.mem.startsWith(u8, text[i..], "sk-")) {
        const from = i + 3;
        var end = from;
        while (end < text.len and std.ascii.isAlphanumeric(text[end])) end += 1;
        const body = text[from..end];
        const word_end = end == text.len or !isNameChar(text[end]);
        if (body.len >= 20 and (hasUpper(body) or word_end) and
            std.mem.indexOfAny(u8, body, "0123456789") != null) return end;
    }
    return null;
}

fn hasUpper(s: []const u8) bool {
    for (s) |ch| if (std.ascii.isUpper(ch)) return true;
    return false;
}

fn isAnthropicKind(start: []const u8, body: []const u8) bool {
    if (!std.mem.eql(u8, start, "sk-ant-")) return false;
    for ([_][]const u8{ "api", "oat", "ort", "sid", "admin" }) |kind| {
        if (body.len > kind.len + 3 and std.mem.startsWith(u8, body, kind) and
            std.ascii.isDigit(body[kind.len]) and std.ascii.isDigit(body[kind.len + 1]) and
            body[kind.len + 2] == '-') return true;
    }
    return false;
}

/// Where a value stands, and how many more secrets stand behind it in what goes with it.
const Secret = struct { start: usize, end: usize, more: u16 = 0 };

/// The value given to the name that starts at `i`, when that is a secret's.
fn secretAt(text: []const u8, i: usize, kind: Kind) ?Secret {
    switch (kind) {
        .comment => {
            const first = givenInComment(text, i) orelse return null;
            var secret: Secret = .{ .start = first.start, .end = text.len };
            var at = first.word_end;
            while (at < text.len) {
                if (givenInComment(text, at)) |next| {
                    secret.more +|= 1;
                    at = next.word_end;
                } else at += 1;
            }
            return secret;
        },
        .log => {
            const at = secretNameEnd(text, i) orelse return null;
            if (at >= text.len or text[at] != '=') return null;
            const end = wordEnd(text, at + 1, " \t&'\"");
            return if (end > at + 1) .{ .start = at + 1, .end = end } else null;
        },
    }
}

/// Where what a comment gives to the secret's name that starts at `i` begins, right after the `=` or
/// the `:`, and where its first word ends; null when no such name starts there, or nothing is given.
fn givenInComment(text: []const u8, i: usize) ?struct { start: usize, word_end: usize } {
    const at = afterBlanks(text, secretNameEnd(text, i) orelse return null);
    if (at >= text.len or (text[at] != '=' and text[at] != ':')) return null;
    // `secret://` is a scheme.
    if (std.mem.startsWith(u8, text[at..], "://")) return null;
    const word = afterBlanks(text, at + 1);
    if (word >= text.len) return null;
    return .{ .start = at + 1, .word_end = wordEnd(text, word, " \t") };
}

/// Where the secret's name that starts at `i` ends; null when none starts there.
fn secretNameEnd(text: []const u8, i: usize) ?usize {
    if (i > 0 and isNameChar(text[i - 1])) return null;
    var at = i;
    while (at < text.len and isNameChar(text[at])) at += 1;
    return if (isSecretName(text[i..at])) at else null;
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

test "a comment as long as a config that names a secret in every word is read on a small stack" {
    const testing = std.testing;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try line.appendSlice(testing.allocator, "# ");
    while (line.items.len < 1024 * 1024) try line.appendSlice(testing.allocator, "pass=1 ");
    const Run = struct {
        line: []const u8,
        got: error{OutOfMemory}!Stripped = error.OutOfMemory,
        fn run(r: *@This()) void {
            r.got = stripAll(testing.allocator, r.line, .comment);
        }
    };
    var r: Run = .{ .line = line.items };
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Run.run, .{&r});
    thread.join();
    const got = try r.got;
    defer testing.allocator.free(got.text);
    try testing.expectEqualStrings("# pass=", got.text);
    // As many as the count can say.
    try testing.expectEqual(std.math.maxInt(u16), got.removed);
    const few = try stripAll(testing.allocator, "# pass=1 pass=2 token: a b pass=3\n", .comment);
    defer testing.allocator.free(few.text);
    try testing.expectEqualStrings("# pass=\n", few.text);
    try testing.expectEqual(4, few.removed);
}

test "a branch name starting with sk- stays in a reflog while real sk- keys are stripped" {
    const testing = std.testing;
    const gpa = testing.allocator;
    for ([_][]const u8{
        "0000 1111 me <m@e> 1700000000 +0000\tcheckout: moving from main to sk-refactor-2024-auth-module\n",
        "0000 1111 me <m@e> 1700000000 +0000\tcheckout: moving from main to sk-admin-dashboard-redesign-2024\n",
    }) |branch_line| {
        const kept = try stripAll(gpa, branch_line, .log);
        defer gpa.free(kept.text);
        try testing.expectEqualStrings(branch_line, kept.text);
        try testing.expectEqual(@as(u16, 0), kept.removed);
    }

    for ([_]struct { []const u8, []const u8 }{
        .{ "commit: key sk-AbCdEf0123456789GhIjKlMnOp done\n", "commit: key  done\n" },
        .{ "commit: key sk-AbCdEf0123456789GhIjKl_suffix done\n", "commit: key _suffix done\n" },
        .{ "commit: key sk-0123456789abcdef0123456789abcdef done\n", "commit: key  done\n" },
        .{ "commit: key sk-ant-api03-0123456789abcdefghij done\n", "commit: key  done\n" },
        .{ "commit: key sk-or-v1-0123456789abcdef0123456789abcdef done\n", "commit: key  done\n" },
        .{ "commit: key sk-lf-12345678-1234-1234-1234-123456789abc done\n", "commit: key  done\n" },
        .{ "commit: key sk-None-AbCdEf0123456789GhIj done\n", "commit: key  done\n" },
        .{ "commit: key ATATT3xFfGF0abcd-1234_efgh5678 done\n", "commit: key  done\n" },
        .{ "commit: key ATCTT3xFfGF0abcd-1234_efgh5678 done\n", "commit: key  done\n" },
        .{ "commit: key pypi-AgENdGVzdC5weXBpLm9yZw-0123456789 done\n", "commit: key  done\n" },
        .{ "commit: key ghs_1234567_eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiIxMjM0NTY3In0.sig done\n", "commit: key  done\n" },
    }) |cs| {
        const got = try stripAll(gpa, cs[0], .log);
        defer gpa.free(got.text);
        try testing.expectEqualStrings(cs[1], got.text);
        try testing.expectEqual(@as(u16, 1), got.removed);
    }
}
