//! What a login token is to a fork's scrub (`scrub.zig`): a known program's prefix, whatever
//! follows it, unless packed bytes or a long random text hold it by chance or it is a part of a word.
//!
//! In the fork, stars stand where a token stood, as many as it had bytes, behind its prefix, which is
//! the same in everyone's. A text stays one, as JSON and a row of a database must, and one that
//! started with a token stays in its place in an index.

const std = @import("std");

/// The longest token overwritten past its prefix.
pub const token_span_max = 512;
/// The shortest token that is one by itself, its prefix and the characters after it: the tokens of
/// every program known are of 26 or more. Eight characters after four bytes of a prefix come by
/// chance once in many thousands of GiB.
pub const token_min = 12;
/// The longest prefix of a token.
pub const prefix_max = 64;
/// The longest prefix that packed bytes hold by chance: four given bytes come once in 4 GiB, six
/// once in 256 TiB.
pub const chance_max = 5;
/// From how many characters after its prefix a token keeps it. With fewer, a text split the token
/// and holds the rest elsewhere: nothing but the loss of its prefix breaks that one.
const stars_min = 8;
/// The windows beside a prefix that say what holds it, and how many of their bytes are text where
/// text does. By measure, of random bytes one place in 700 looks like text on a side, and of the
/// Git packs, archives and videos of a Mac one in 350 to 700. A page of a database that a row runs
/// into starts with a few bytes that are not text: the longer window looks past them.
const near: Window = .{ .len = 16, .text = 14 };
const wide: Window = .{ .len = 64, .text = 46 };

const Window = struct { len: usize, text: usize };

/// Whether `c` can be part of a token after its prefix.
pub fn tokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

/// The end of the token of prefix `t` that starts at `i` in `bytes`, where its characters stop, or
/// null when packed bytes hold the prefix by chance: too few characters follow it to make a token,
/// and what lies before it and what lies after them are both no text. Zeros there would break a
/// compressed or an encrypted file. Two zeros right after them are no chance. A text splits a token in more ways than can be told (an escape,
/// a wrapped line, two joined texts, the end of a page of a database), and a program that reads it
/// has the login back unless its prefix is gone.
///
/// Null too when the scrub was here before (`isStarred`), and when the prefix is a part of a word
/// (`isWord`) or of a long random text (`isInRandom`).
///
/// A whole key of GitHub's ends where its sum does: the next column of a row may start right there. With
/// a cut one behind it, both go.
pub fn tokenEnd(bytes: []const u8, i: usize, t: []const u8) ?usize {
    if (isStarred(bytes[i + t.len ..])) return null;
    const end = runEnd(bytes, i + t.len, token_span_max);
    if (isAny(t, &github)) if (summedLen(bytes[i + t.len .. end])) |len| {
        const whole = i + t.len + len;
        return if (holdsCut(bytes, whole, end)) end else whole;
    };
    if (isWord(bytes, i, t) or isInRandom(bytes, i, t)) return null;
    if (t.len > chance_max or end - i >= token_min) return end;
    // The number of the next page, where a page of a database ends in the token: it starts with two
    // zeros in one of fewer than 65,536 pages. By chance they follow one prefix in 65,536.
    if (std.mem.startsWith(u8, bytes[end..], &.{ 0, 0 })) return end;
    for ([_]Window{ near, wide }) |w| {
        if (textIn(bytes, i -| w.len, i) + (w.len -| i) >= w.text) return end;
        const seen = @min(w.len, bytes.len - end);
        if (textIn(bytes, end, end + seen) + w.len - seen >= w.text) return end;
    }
    return null;
}

/// Where the bytes start that go of the token of prefix `t` at `i` that ends at `end`: all of them after
/// its prefix, or with it when few follow it. Given `i` and `end`, this depends only on the token length;
/// note that `tokenEnd` itself can still depend on surrounding bytes (e.g. `isInRandom`).
pub fn goesFrom(i: usize, end: usize, t: []const u8) usize {
    return if (end - i >= t.len + stars_min) i + t.len else i;
}

/// Whether `rest`, what follows a prefix, is what the scrub leaves there. A block or a page may end
/// within the stars, and what lies behind it is then no part of the text: a token character there says
/// nothing. A few stars before one are a mark of the text's own, as Markdown writes `**ghp_**`.
fn isStarred(rest: []const u8) bool {
    const stars = std.mem.indexOfNone(u8, rest, "*") orelse rest.len;
    return stars >= stars_min or (stars > 0 and (stars == rest.len or !tokenChar(rest[stars])));
}

/// The prefixes that words end in or run on from: `task-admin-list`, `disk-proj-dir`, `mask-ant-run`,
/// `highs_and_lows`, `raghu_2`, `maya29.scene`.
const wordy = [_][]const u8{ "sk-ant-", "sk-proj-", "sk-svcacct-", "sk-admin-", "ghs_", "ghu_", "ya29." };

/// Whether prefix `t` at `i` is a part of a word or a name, and starts no token. A letter or a digit
/// before it makes it one, and small letters alone after `sk-admin-` and its like. Neither does when
/// what follows is a key, or when a short lowercase run ends at a line end, escape, NUL or non-text
/// byte where a key may have been cut (while keeping path/ref segments and dotted filenames intact).
fn isWord(bytes: []const u8, i: usize, t: []const u8) bool {
    if (!isAny(t, &wordy)) return false;
    const end = runEnd(bytes, i + t.len, token_span_max);
    const run = bytes[i + t.len .. end];
    const is_path_or_ext = (i > 0 and bytes[i - 1] == '/') or std.mem.indexOfScalar(u8, run, '.') != null;
    const cut = !is_path_or_ext and (end == bytes.len or switch (bytes[end]) {
        '\n', '\r', '\\', 0 => true,
        else => bytes[end] < 0x20 or bytes[end] >= 0x7f,
    });
    if (std.mem.eql(u8, t, "sk-ant-") and startsKind(run, cut)) return false;
    if (i > 0 and std.ascii.isAlphanumeric(bytes[i - 1]) and !escapeEndsAt(bytes, i)) {
        return !hasForm(bytes, i, t) and !isRandom(denseStart(run));
    }
    if (!std.mem.startsWith(u8, t, "sk-")) return false;
    if (cut and run.len <= 8 and std.mem.indexOfAny(u8, run, "-_") == null) return false;
    return plain(run) >= 4 and std.mem.indexOfNone(u8, run, letters ++ "-_.") == null;
}

/// The prefixes of GitHub's keys. One place in 3.4 million of a random text in base64url reads like one
/// of them; a longer prefix comes there once in hundreds of MB.
const github = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" };

/// How much random text stands on each side of a prefix that it holds by chance. The ids and sums that a row
/// keeps are shorter, and a key cut short can stand between two of them with nothing that tells them apart.
const beside_min = 128;
/// The same where a key could lack nothing but its sum, which its other characters give: a row may hold several
/// ids on each side of it.
const beside_near = 400;

/// Whether prefix `t` at `i`, with no whole key behind it, came by chance in a long random text in
/// base64url, such as the encrypted answers that Codex keeps, which no program takes back with stars in
/// them.
fn isInRandom(bytes: []const u8, i: usize, t: []const u8) bool {
    if (!isAny(t, &github)) return false;
    const before = bytes[i -| token_span_max..i];
    const from = if (std.mem.lastIndexOfNone(u8, before, base64url)) |other| other + 1 else 0;
    const run = denseStart(bytes[i + t.len .. runEnd(bytes, i + t.len, token_span_max)]);
    // What `ghr_` starts is of 76 characters, and every other key of 36 but an app's token.
    const whole: usize = if (std.mem.eql(u8, t, "ghr_")) 76 else 36;
    const beside: usize = if (plain(run) < whole - 6) beside_min else beside_near;
    if (before.len - from < beside or run.len < whole + beside or isApps(run)) return false;
    return isRandom(before[from..]) and isRandom(run[whole..]);
}

/// Whether a GitHub prefix is in `bytes[from..to]` with neither a whole key nor stars behind it,
/// and is not an ordinary word inside `bytes[from..]` (`isWord`).
fn holdsCut(bytes: []const u8, from: usize, to: usize) bool {
    for (github) |t| {
        var at = from;
        while (std.mem.indexOfPos(u8, bytes[0..to], at, t)) |i| : (at = i + 1) {
            const rest = bytes[i + t.len ..];
            if (!isStarred(rest) and summedLen(rest) == null and !isWord(bytes[from..], i - from, t)) return true;
        }
    }
    return false;
}

/// How many characters of `run` are a whole GitHub key, whose last six are the CRC-32 of the ones before
/// them, in base 62; null when it starts with none.
fn summedLen(run: []const u8) ?usize {
    next: for ([_]usize{ 36, 76 }) |len| {
        if (run.len < len) return null;
        var sum = std.hash.Crc32.hash(run[0 .. len - 6]);
        for (0..6) |back| {
            if (run[len - 1 - back] != (digits ++ capitals ++ letters)[sum % 62]) continue :next;
            sum /= 62;
        }
        return len;
    }
    return null;
}

/// Whether `run`, after `sk-ant-`, says a kind of key and its version, or is cut within the kind.
fn startsKind(run: []const u8, cut: bool) bool {
    for ([_][]const u8{ "api", "oat", "ort", "sid", "admin" }) |kind| {
        if (std.mem.eql(u8, run, kind)) return true;
        if (cut and run.len >= 3 and std.mem.startsWith(u8, kind, run)) return true;
        if (!std.mem.startsWith(u8, run, kind)) continue;
        const version = std.mem.indexOfNone(u8, run[kind.len..], digits) orelse return true;
        if (version == 2 and run[kind.len + 2] == '-') return true;
    }
    return false;
}

/// Whether `run` is random characters rather than words, of which most letters are small ones in rows
/// of three or more. A hash has no capital. It takes enough of them to tell.
fn isRandom(run: []const u8) bool {
    if (run.len < 20 or std.mem.indexOfAny(u8, run, capitals) == null) return false;
    var in_words: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfAnyPos(u8, run, at, letters)) |from| {
        at = std.mem.indexOfNonePos(u8, run, from, letters) orelse run.len;
        if (at - from >= 3) in_words += at - from;
    }
    return in_words * 3 <= run.len;
}

/// Whether the letter or digit before `i` ends an escape, as in `\nghs_`, `%3Dghs_`, `\u003dghs_` or a
/// terminal's `[0mghs_`, and so is no part of a word.
fn escapeEndsAt(bytes: []const u8, i: usize) bool {
    const before = bytes[0..i];
    const last = before[i - 1];
    if (i >= 2 and before[i - 2] == '\\') return std.mem.indexOfScalar(u8, "nrtbfve0", last) != null;
    if (codeBefore(before, "%", 2, 16) or codeBefore(before, "\\x", 2, 16) or codeBefore(before, "\\u", 4, 16) or codeBefore(before, "\\", 3, 8)) return true;
    // Mail's quoted-printable, whose digits are capitals: `=dask-admin` is a word.
    if (codeBefore(before, "=", 2, 16) and std.mem.indexOfAny(u8, before[i - 2 ..], letters) == null) return true;
    if (last != 'm' and last != 'K') return false;
    const numbers = std.mem.lastIndexOfNone(u8, before[0 .. i - 1], digits ++ ";") orelse return false;
    return before[numbers] == '[';
}

/// Whether `text` ends in `mark` and `count` digits of `base`.
fn codeBefore(text: []const u8, mark: []const u8, count: usize, base: u8) bool {
    if (text.len < mark.len + count) return false;
    const code = text[text.len - count ..];
    for (code) |c| _ = std.fmt.charToDigit(c, base) catch return false;
    return std.mem.endsWith(u8, text[0 .. text.len - count], mark);
}

/// Whether the rest of a token starts at `at`, where a page of a database goes on with one that was
/// cut inside its prefix: the prefix's own end, and enough characters after it to make a token.
pub fn restAt(bytes: []const u8, at: usize, tokens: []const []const u8) bool {
    if (at >= bytes.len or !tokenChar(bytes[at])) return false;
    // With fewer characters gone than this, what follows is too short for a token.
    const least = @max(1, token_min -| (runEnd(bytes, at, token_span_max) - at));
    for (tokens) |t| {
        if (least >= t.len) continue;
        for (least..t.len) |cut| if (std.mem.startsWith(u8, bytes[at..], t[cut..])) return true;
    }
    return false;
}

/// Where the token characters from `at` stop, `most` of them at most.
fn runEnd(bytes: []const u8, at: usize, most: usize) usize {
    var end = at;
    while (end < bytes.len and end - at < most and tokenChar(bytes[end])) end += 1;
    return end;
}

/// How many of `bytes[from..to]` are text: what ASCII prints, white space, zeros, and the bytes of
/// whole characters of UTF-8, those that run over an edge too. What the caller does not see past
/// the ends of `bytes` it counts as text.
fn textIn(bytes: []const u8, from: usize, to: usize) usize {
    var at = from;
    // A character that starts before the window and ends in it.
    for (1..4) |back| {
        if (back > from) break;
        const len = wideChar(bytes[from - back ..]);
        if (len > back) {
            at = @min(to, from + len - back);
            break;
        }
    }
    var n = at - from;
    // Each turn goes past a byte, or past a character of more.
    while (at < to) {
        const len = switch (bytes[at]) {
            0, '\t', '\n', '\r', 0x20...0x7E => 1,
            else => wideChar(bytes[at..]),
        };
        n += @min(len, to - at);
        at += @max(1, len);
    }
    return n;
}

/// The length of the character of two bytes or more that `bytes` starts with, or 0.
pub fn wideChar(bytes: []const u8) usize {
    if (bytes[0] < 0x80) return 0;
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return 0;
    return if (len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[0..len])) len else 0;
}

/// End of a long (or long-prefix) token of prefix `t` starting at `i`, skipping already-starred
/// tokens; when `allow_word` is true, also skips benign words (`isWord`) and long random base64
/// (`isInRandom`).
pub fn tokenLongEnd(bytes: []const u8, i: usize, t: []const u8, allow_word: bool) ?usize {
    if (isStarred(bytes[i + t.len ..])) return null;
    const end = runEnd(bytes, i + t.len, token_span_max);
    if (t.len <= chance_max and end - i < token_min) return null;
    if (allow_word and (isWord(bytes, i, t) or isInRandom(bytes, i, t))) return null;
    return end;
}

/// Whether a token starts in `bytes[0..starts]` whose characters are enough by themselves, whatever
/// lies around them. It is what is looked for in fields that the kernel reads as numbers: a prefix
/// alone comes there by chance.
pub fn holdsLong(bytes: []const u8, starts: usize, tokens: []const []const u8) bool {
    for (tokens) |t| {
        var at: usize = 0;
        // Each turn looks at one place the prefix is at, past the last.
        while (std.mem.indexOfPos(u8, bytes, at, t)) |i| : (at = i + 1) {
            if (i >= starts) break;
            if (tokenLongEnd(bytes, i, t, false) != null) return true;
        }
    }
    return false;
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

/// Whether a whole key of prefix `t` is at `i` of a name. No letter or digit stands before one: that is
/// a word which ends like a prefix.
fn isKey(text: []const u8, i: usize, t: []const u8) bool {
    return (i == 0 or !std.ascii.isAlphanumeric(text[i - 1])) and hasForm(text, i, t);
}

fn isAny(prefix: []const u8, of: []const []const u8) bool {
    for (of) |o| if (std.mem.eql(u8, prefix, o)) return true;
    return false;
}

/// What `text` starts with of the characters of base64 as an address writes it: no dot.
fn denseStart(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfNone(u8, text, base64url) orelse text.len];
}

/// Whether `dense`, what follows a GitHub prefix, is an app's token of its number and a signed text, as GitHub
/// makes them since 2026.
fn isApps(dense: []const u8) bool {
    const number = std.mem.indexOfNone(u8, dense, digits) orelse return false;
    return number > 0 and std.mem.startsWith(u8, dense[number..], "_eyJ");
}

/// Whether what follows prefix `t` at `i` makes a whole key, by its program's form. Of a prefix that is
/// none of the known programs', any long token is one.
fn hasForm(text: []const u8, i: usize, t: []const u8) bool {
    const dense = denseStart(text[i + t.len ..][0..@min(text.len - i - t.len, token_span_max)]);
    const is = isAny;
    // Words and hashes lack one of the three. So does one GitHub key in 500, and one GitLab key in
    // 30, which are shorter.
    const mixed = std.mem.indexOfAny(u8, dense, letters) != null and std.mem.indexOfAny(u8, dense, capitals) != null and std.mem.indexOfAny(u8, dense, digits) != null;
    if (is(t, &github)) {
        if (!mixed) return false;
        if (plain(dense) >= 36) return true;
        return isApps(dense);
    }
    if (is(t, &.{"github_pat_"})) return mixed and plain(dense) == 22 and dense.len > 23 and dense[22] == '_' and plain(dense[23..]) >= 59;
    if (is(t, &.{"glpat-"})) return mixed and dense.len >= 20;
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
    return runEnd(text, i + t.len, token_span_max) - i >= token_min;
}

const letters = "abcdefghijklmnopqrstuvwxyz";
const capitals = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
const digits = "0123456789";
const base64url = letters ++ capitals ++ digits ++ "-_";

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
        // A prefix inside a word, then a hash; and words with a year.
        "highs_e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855.json",
        "walkthroughs_da39a3ee5e6b4b0d3255bfef95601890afd80709.html",
        "raghu_da39a3ee5e6b4b0d3255bfef95601890afd80709.png",
        "ghs_da39a3ee5e6b4b0d3255bfef95601890afd80709.png",
        "rotate-glpat-tokens-in-gitlab-17-0.md",
        "glpat-rotation-2026-helper.sh",
        "glpat-expiry-report-2026-10.csv",
        "priya29.Final-Cut_of_the_wedding_video_2026-10-02.mp4",
    };
    for (words) |w| {
        errdefer std.debug.print("taken for a key: {s}\n", .{w});
        try testing.expect(!holdsKey(w, &known));
    }
    const a36 = "0123456789abcdefghijABCDEFGHIJ012345";
    const a59 = a36 ++ "0123456789abcdefghijABC";
    const keys = [_][]const u8{
        "token-ghp_" ++ a36 ++ ".txt",
        "gho_" ++ a36,
        "ghu_" ++ a36,
        "ghs_" ++ a36,
        "ghs_" ++ "1234567_eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiIxMjM0NTY3In0.sig",
        "ghr_" ++ a36 ++ a36,
        "github_pat_" ++ "11ABCDEFG0123456789abc_" ++ a59,
        "glpat-" ++ "abcDEF0123456789-_xy",
        "sk-ant-api03-" ++ a36 ++ "-_" ++ a59,
        "sk-ant-oat01-" ++ a36 ++ "-_" ++ a59,
        "sk-proj-" ++ "0123456789abcdefghij" ++ "T3BlbkFJ" ++ "0123456789abcdefghij",
        "sk-svcacct-" ++ a59 ++ "T3BlbkFJ" ++ a59,
        "sk-admin-" ++ a59 ++ "T3BlbkFJ" ++ a59,
        "xoxb-" ++ "012345678901-0123456789012-abcdefghijABCDEFGHIJ0123",
        "xoxp-" ++ "0123456789-abcdefghijABCDEFGHIJ",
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

test "an OpenAI or Anthropic key cut right after a few lowercase letters is still scrubbed" {
    const cut_cases = [_]struct { []const u8, []const u8 }{
        .{ "sk-proj-abcd\n", "sk-proj-" },
        .{ "sk-admin-wxyz\\", "sk-admin-" },
        .{ "sk-svcacct-qrst\x00", "sk-svcacct-" },
        .{ "sk-proj-abcd", "sk-proj-" },
        .{ "sk-ant-admi\n", "sk-ant-" },
    };
    for (cut_cases) |cs| {
        try testing.expect(tokenEnd(cs[0], 0, cs[1]) != null);
    }
    // Identifier words, git refs and tracked filenames stay untouched.
    try testing.expect(tokenEnd("import \"./task-admin-list\n", 12, "sk-admin-") == null);
    try testing.expect(tokenEnd("\"sk-admin-list\"", 1, "sk-admin-") == null);
    try testing.expect(tokenEnd("ref: refs/heads/sk-admin-list\n", 16, "sk-admin-") == null);
    try testing.expect(tokenEnd("merge = refs/heads/sk-proj-setup\n", 19, "sk-proj-") == null);
    try testing.expect(tokenEnd("src/sk-admin-list.ts\x00", 4, "sk-admin-") == null);
    try testing.expect(tokenEnd("sk-proj-notes.md\x00", 0, "sk-proj-") == null);
}
