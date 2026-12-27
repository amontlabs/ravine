//! What a private key in PEM is to a fork's scrub (`scrub.zig`), in whatever a program wrote it: a
//! key file, JSON, an .env file, source code, a log, or a transcript that puts a number, a time or
//! a quote before each line. What goes is its header, its end line and its lines, which are runs of
//! base64. What a program put between them stays, and so does every byte that is no text: no key
//! holds one, and in a database those bytes say where a text goes on.
//!
//! A run says nothing of where it ends: the next field of a row in a database stands right behind
//! it, and may read as base64 too. So the marks around it say it. From the header on, and from the
//! end line back, each line goes that has like marks on both sides, close to its neighbour. Where a
//! key is cut, as a page of a database or a title of its first characters cuts it, its last line
//! has no such end and stays.
//!
//! Stars stand in the fork where a key's bytes stood, as many as they were, so the text around them
//! reads as it did. Of the header and the end line the first five dashes stay: they are no secret, and
//! a text that starts with them stays in its place in an index.

const std = @import("std");
const token_forms = @import("scrub_tokens.zig");

const block_size = @import("ext4.zig").block_size;

/// The most bytes from a header to its end line: RSA's longest keys, of 16,384 bits, take 13 KiB.
pub const span_max = 16384;
/// The bytes a window holds before and after what starts in it, so that a key is judged by all its
/// text.
pub const look = span_max + marker_max;
/// The longest header or end line.
pub const marker_max = 80;
/// The fewest characters of base64 that are a line of a key by themselves. A path or a name in
/// source code that holds a capital, a small letter and a digit is not that long.
const line_min = 40;
/// How OpenSSL, OpenSSH and Java break the lines of a key. An Ed25519 key is one line of 64.
const usual_widths = [_]usize{ 64, 70, 76 };
/// From this length on, a line of a key needs no digit to be one: in 50,000 lines of 64 one has none.
const sure_min = 64;
/// The fewest characters that are no word when they are mixed as a line's are, right before an end
/// line at the start of a page.
const part_min = 8;
/// The most bytes of text between a key's header, its lines and its end line: as many as Docker's
/// log puts there, or a password's two header lines.
const mark_max = 160;
/// The fewest stars in a row that are the scrub's. No text of a key goes on past them: a key on their
/// other side was judged by itself, or is a part of the one that stood there.
const stars_min = 8;
/// What stays of a header and of an end line.
const dashes = "-----";
/// The most runs in the text of one key.
const runs_max = look / line_min + 3;

/// SQLite's smallest page, which divides the others, and the bytes of the number each page of a long
/// row starts with. The first of them is zero in a database of fewer than 16 million pages.
const page_min = 512;
const page_number = 4;

const begin_marker = "-----BEGIN ";
const end_marker = "-----END ";
const tail = "PRIVATE KEY-----";

/// What was done to a window.
pub const Found = struct {
    changed: bool = false,
    /// A key was found of which one end is missing.
    cut: bool = false,
    /// What changed is a private key's.
    key: bool = false,

    pub fn with(a: Found, b: Found) Found {
        return .{ .changed = a.changed or b.changed, .cut = a.cut or b.cut, .key = a.key or b.key };
    }
};

/// Whether a header or an end line, of any kind, starts `b`.
pub fn isMarker(b: []const u8) bool {
    return std.mem.startsWith(u8, b, begin_marker) or std.mem.startsWith(u8, b, end_marker);
}

/// Whether the header of a private key with a key after it is at `at`. The end of what follows need
/// not be shown.
pub fn keyAt(b: []const u8, at: usize) bool {
    const header = markerEnd(b, at, begin_marker) orelse return false;
    const run = nextLine(b, header, b.len) orelse return false;
    return run.from - header <= mark_max;
}

/// Whether an end line of a private key is at `at`.
pub fn endAt(b: []const u8, at: usize) bool {
    return markerEnd(b, at, end_marker) != null;
}

/// End of a private key's header or end line starting at `at`, or null when none starts there.
pub fn markerSpanEnd(b: []const u8, at: usize) ?usize {
    return markerEnd(b, at, begin_marker) orelse markerEnd(b, at, end_marker);
}

/// What a marker says of the bytes around it when nothing uses them, as a page of a database that
/// was freed.
pub const Sign = union(enum) {
    none,
    /// The header or the end line of a private key.
    key,
    /// A header of any kind that reads on up to here: a private key's when a page cuts it there.
    header_to: usize,
};

/// The next marker that starts in `b[from..starts]`, and what it says by itself.
pub fn nextSign(b: []const u8, from: usize, starts: usize) ?struct { at: usize, sign: Sign } {
    const at = nextMarker(b, from, starts) orelse return null;
    if (markerEnd(b, at, begin_marker) != null or markerEnd(b, at, end_marker) != null) return .{ .at = at, .sign = .key };
    if (!std.mem.startsWith(u8, b[at..], begin_marker)) return .{ .at = at, .sign = .none };
    var to = at + begin_marker.len;
    while (to < @min(b.len, at + marker_max) and labelChar(b[to])) to += 1;
    // A label holds no five dashes: a header that has them ends there, and is of another kind.
    if (std.mem.indexOf(u8, b[at + begin_marker.len .. to], "-----") != null) return .{ .at = at, .sign = .none };
    return .{ .at = at, .sign = .{ .header_to = to } };
}

/// Whether the rest of a private key's header stands at `at`, where a page of a database goes on with
/// one that was cut in its label or before.
pub fn restAt(b: []const u8, at: usize) bool {
    const line = b[@min(at, b.len)..@min(at + marker_max, b.len)];
    // It is asked of each byte of a journal: at most of them no label goes on, and there it ends.
    const label = for (line, 0..) |c, i| {
        if (!labelChar(c)) break line[0..i];
    } else line;
    return std.mem.indexOf(u8, label, tail) != null;
}

/// Erases every private key whose header or end line starts in `window[first..starts]`, where
/// `first` is the first of them, and marks the blocks it changed in `dirty`.
pub fn erase(window: []u8, first: usize, starts: usize, dirty: []bool) Found {
    var found: Found = .{};
    // A key without a header does not reach before the last marker, which may be the header of a key
    // for tests.
    var floor = first -| span_max;
    // Where the lines erased from a header stop, of a key longer than what is looked at from there.
    var gone: ?usize = null;
    var at = first;
    // Each turn goes past a marker.
    while (nextMarker(window, at, starts)) |m| {
        at = m + end_marker.len;
        if (markerEnd(window, m, begin_marker)) |header| {
            const end = endOf(window, m, header);
            if (end.line) |line| at = line.to else at = header;
            floor = at;
            const text: Text = .{ .from = header, .to = end.text, .head = true, .tail = end.tail };
            found = found.with(eraseLines(window, text, .{ .from = m, .to = header }, end.line, &gone, dirty));
        } else if (markerEnd(window, m, end_marker)) |to| {
            var text = textBefore(window, @max(floor, (m + 1) -| span_max), m);
            floor = to;
            if (text) |*t| if (t.from == gone) {
                t.goes_on = true;
            };
            if (text) |t| found = found.with(eraseLines(window, t, null, .{ .from = m, .to = to }, null, dirty));
        } else floor = m;
    }
    return found;
}

/// Puts stars over `window[span.from..span.to]` and marks the 4 KiB blocks it touches in `dirty`.
pub fn wipe(window: []u8, span: Span, dirty: []bool) void {
    if (span.to == span.from) return;
    @memset(window[span.from..span.to], '*');
    for (span.from / block_size..(span.to - 1) / block_size + 1) |b| {
        if (b < dirty.len) dirty[b] = true;
    }
}

pub const Span = struct { from: usize, to: usize };

/// A run of base64 and its characters: an escaped one takes more bytes, and a plus before the run
/// counts, which is one of the line's or a mark that every line has.
const Run = struct { from: usize, to: usize, chars: usize };

/// The text that a key's lines are looked for in, and what stands at its ends.
const Text = struct {
    from: usize,
    to: usize,
    /// A private key's header ends at `from`.
    head: bool,
    /// A header of another kind starts at `from`: a certificate's, or that of a key for tests.
    other: bool = false,
    /// An end line starts at `to`.
    tail: bool,
    /// It starts where a page of a database goes on with a long text, with nothing of another field.
    page: bool = false,
    /// It starts with what a key's own text goes on with, so the first mark is one of the key's.
    goes_on: bool = false,
};

/// Erases the lines of the key in `text` whose ends are shown, and with them the header or the end
/// line they are found from. `gone` gets the end of the last line that goes, when one does.
fn eraseLines(window: []u8, text: Text, header: ?Span, end_line: ?Span, gone: ?*?usize, dirty: []bool) Found {
    var key: Key = .{ .window = window, .text = text };
    key.find();
    const n = key.lines.len;
    var from_header: usize = 0;
    if (text.head) {
        while (from_header < n and key.near(from_header) and key.goes(from_header)) from_header += 1;
    }
    var from_end = n;
    while (text.tail and from_end > 0 and key.near(from_end) and key.goes(from_end - 1)) from_end -= 1;
    // One short run before an end line is a word as often as the end of a key.
    if (from_end + 1 == n and !key.part and key.lines[from_end].chars < line_min) from_end = n;
    // Judged whole before the first byte goes: the marks are read from the same text.
    for (key.lines, 0..) |line, i| {
        if (i >= from_header and i < from_end) continue;
        wipe(window, .{ .from = line.from, .to = line.to }, dirty);
        if (gone) |g| g.* = line.to;
    }
    if (from_header > 0) if (header) |h| wipe(window, .{ .from = h.from + dashes.len, .to = h.to }, dirty);
    if (from_end < n) if (end_line) |e| wipe(window, .{ .from = e.from + dashes.len, .to = e.to }, dirty);
    const changed = from_header > 0 or from_end < n;
    // A key for tests, whose lines all go, is no part of one.
    const whole = text.tail and (text.head or (text.other and from_end == 0));
    return .{ .changed = changed, .cut = changed and !whole, .key = changed };
}

/// The runs of a text that may be a key's lines.
const Key = struct {
    window: []const u8,
    text: Text,
    /// The first is free for the end of a line, which a page starts with.
    runs: [runs_max]Run = undefined,
    lines: []Run = &.{},
    /// The first line is that end, and goes.
    part: bool = false,
    /// The lines of a whole key show one another's ends.
    block: bool = false,

    fn find(key: *Key) void {
        const text = key.text;
        var n: usize = 1;
        var at = text.from;
        while (nextLine(key.window, at, text.to)) |run| : (at = run.to) {
            key.runs[n] = run;
            n += 1;
        }
        key.lines = key.runs[1..n];
        const start = if (text.page) nextRun(key.window, text.from, text.to) else null;
        if (start) |run| if (n == 1 or run.from < key.runs[1].from) {
            key.runs[0] = run;
            key.lines = key.runs[0..n];
        };
        // The last line of a key is as short as it comes.
        const between = if (text.head and key.lines.len > 1) key.gap(key.lines.len - 1) else null;
        const wide = n;
        if (text.tail and key.lines.len > 0) if (lastRun(key.window, key.lines[key.lines.len - 1].to, text.to, between)) |run| {
            key.runs[n] = run;
            n += 1;
            key.lines.len += 1;
        };
        key.block = key.isBlock();
        if (key.block and n == wide) if (lastOfLog(key.window, key.lines[key.lines.len - 1].to, text.to)) |run| {
            key.runs[n] = run;
            n += 1;
            key.lines.len += 1;
        };
        if (start == null) return;
        key.part = key.isPart();
        if (!key.part and key.lines[0].chars < line_min) key.lines = key.runs[1..n];
    }

    /// Whether the lines between a header and an end line are as wide as programs make them, with like
    /// marks between them. The marks beside the header and the end line may then be others, as in
    /// source code that goes on after each line with a backslash. A key of one line has no such marks:
    /// that it stands close to both is what shows it. Neither has a key in a log, where the words
    /// before one line are not those before the next: there each line is one of base64 besides. Lines of
    /// any other width are a key's where no word stands beside one (`isBare`).
    fn isBlock(key: *const Key) bool {
        const n = key.lines.len;
        if (!key.text.head or !key.text.tail or n == 0) return false;
        if (key.isConcatOrTemplate()) return false;
        if (key.isBare()) return true;
        const width = key.lines[0].chars;
        if (std.mem.indexOfScalar(usize, &usual_widths, width) == null or key.lines[n - 1].chars > width) return false;
        const mark = key.gap(1);
        var alike = n > 1;
        for (1..n) |i| {
            const between = key.gap(i);
            if (i + 1 < n and key.lines[i].chars != width) return false;
            if (between.len > mark_max) return false;
            if (like(mark, between, .start) == null or like(mark, between, .end) == null) alike = false;
        }
        if (alike) return true;
        if (!key.near(0) or !key.near(n)) return false;
        for (key.lines) |line| if (line.chars == width and !isMixed(key.window, line)) return false;
        return true;
    }

    /// Whether only marks stand between a header, the lines and an end line, all close to one another, and a
    /// line is as long as the shortest key, or the second as the first: what a program joined into one line, or
    /// broke at a width of its own. A name in source code is shorter, and two of one length start alike.
    fn isBare(key: *const Key) bool {
        const long = for (key.lines) |line| {
            if (line.chars >= sure_min) break true;
        } else false;
        if (!long) {
            if (key.lines.len == 1 or key.lines[1].chars != key.lines[0].chars) return false;
            if (std.mem.eql(u8, key.window[key.lines[0].from..][0..8], key.window[key.lines[1].from..][0..8])) return false;
        }
        for (0..key.lines.len + 1) |i| if (!key.near(i) or hasWord(key.gap(i)) or hasForeign(key.gap(i))) return false;
        return true;
    }

    /// Whether the runs between header and end line are unquoted source identifiers concatenated
    /// (`"-----BEGIN...-----\n" + ident + "\n-----END...-----"`, compact or split across lines) or
    /// interpolated (`` `-----BEGIN...-----\n${ident}\n-----END...-----` ``) rather than literal key text.
    fn isConcatOrTemplate(key: *const Key) bool {
        const n = key.lines.len;
        if (n == 0) return false;
        const first = key.gap(0);
        const last = key.gap(n);
        // Template interpolation: `{ident}` / `${ ident }`.
        if (n == 1 and
            std.mem.endsWith(u8, std.mem.trimEnd(u8, first, " \t"), "{") and
            std.mem.startsWith(u8, std.mem.trimStart(u8, last, " \t"), "}"))
        {
            const text = key.window[key.lines[0].from..key.lines[0].to];
            return std.mem.indexOfNone(u8, text, std.ascii.letters ++ "0123456789") == null;
        }
        // String concatenation: `<quote> + ident (+ ident)* + <quote>`.
        // Newlines are permitted only after `+` (Prettier-style layout), never before `+` (so diff lines
        // such as `"\n+KEY\n+"` never match). Compact `"..."+ident+"..."` lets `runAt` consume the trailing `+`.
        const before = std.mem.trimEnd(u8, first, " \t\r\n");
        if (!std.mem.endsWith(u8, before, "+")) return false;
        const pre_plus = std.mem.trimEnd(u8, before[0 .. before.len - 1], " \t");
        if (pre_plus.len == 0 or !isQuote(pre_plus[pre_plus.len - 1])) return false;
        // Reject `" + "+` (a quoted literal whose base64 starts with `+`): only one closing quote may stand here.
        if (countQuotes(pre_plus) != 1) return false;

        const after_ws = std.mem.trimStart(u8, last, " \t");
        const last_line = key.window[key.lines[n - 1].from..key.lines[n - 1].to];
        const compact_tail = std.mem.endsWith(u8, last_line, "+") and !std.mem.startsWith(u8, after_ws, "+");
        const post_plus = if (compact_tail)
            std.mem.trimStart(u8, last, "\\")
        else blk: {
            if (!std.mem.startsWith(u8, after_ws, "+")) return false;
            break :blk std.mem.trimStart(u8, after_ws[1..], " \t\r\n\\");
        };
        if (post_plus.len == 0 or !isQuote(post_plus[0])) return false;
        if (countQuotes(post_plus) != 1) return false;

        for (key.lines, 0..) |line, idx| {
            var text = key.window[line.from..line.to];
            if (compact_tail and idx + 1 == n) text = text[0 .. text.len - 1];
            if (text.len == 0) return false;
            // Allow `+` between compactly concatenated identifiers (`ident1+ident2`), never `/`, `=`, or `++`.
            if (text[0] == '+' or text[text.len - 1] == '+') return false;
            if (std.mem.indexOf(u8, text, "++") != null) return false;
            if (std.mem.indexOfNone(u8, text, std.ascii.letters ++ "0123456789+") != null) return false;
        }
        for (1..n) |i| {
            const g = std.mem.trimStart(u8, key.gap(i), " \t");
            if (!std.mem.startsWith(u8, g, "+")) return false;
            if (std.mem.trim(u8, g[1..], " \t\r\n").len != 0) return false;
        }
        return true;
    }

    fn isQuote(c: u8) bool {
        return c == '"' or c == '\'' or c == '`';
    }

    fn countQuotes(s: []const u8) usize {
        var n: usize = 0;
        for (s) |c| if (isQuote(c)) {
            n += 1;
        };
        return n;
    }

    /// Whether the text's first run is the end of a line, by what follows it: the mark that follows
    /// the next one, and by one run that is no word. What of a mark the page starts with is taken off
    /// the run.
    fn isPart(key: *Key) bool {
        const first = key.lines[0];
        const after = key.gap(1);
        const mark = if (key.lines.len > 1) key.gap(2) else after;
        var in_mark = @min(mark.len, first.to - key.text.from - 1);
        while (!std.mem.endsWith(u8, mark, key.window[key.text.from..][0..in_mark])) in_mark -= 1;
        const run = nextRun(key.window, key.text.from + in_mark, first.to) orelse return false;
        if (key.lines.len > 1 and like(after, mark, .start) == null) return false;
        if (key.lines.len == 1 and after.len > 0 and after[0] != '\n' and after[0] != '\r' and escapeAt(after) == 0) return false;
        if (isNumber(key.window[run.from..run.to])) return false;
        key.lines[0] = run;
        for (key.lines) |l| if (l.chars >= part_min and isMixed(key.window, l)) return true;
        key.lines[0] = first;
        return false;
    }

    /// The text before line `i`, which is the one after the last for as many as there are.
    fn gap(key: *const Key, i: usize) []const u8 {
        const from = if (i == 0) key.text.from else key.lines[i - 1].to;
        return key.window[from..if (i == key.lines.len) key.text.to else key.lines[i].from];
    }

    fn near(key: *const Key, i: usize) bool {
        return key.gap(i).len <= mark_max;
    }

    /// Whether both ends of line `i` are shown: the marks before it and after it are alike. At an
    /// end of the text where the key is cut, only as much of the mark is there as the cut leaves.
    /// In a key that is cut anywhere, a line that is not the last before the end line is as wide as
    /// a line is: a time behind a title's end may hold the byte of a line end.
    fn goes(key: *const Key, i: usize) bool {
        if (key.block or (i == 0 and key.part)) return true;
        const before = key.gap(i);
        const after = key.gap(i + 1);
        const no_start = (i == 0 and !key.text.head) or before.len > mark_max;
        const no_end = (i + 1 == key.lines.len and !key.text.tail) or after.len > mark_max;
        if (no_start and no_end) return false;
        const at_cut = if (no_start) before else after;
        if ((no_start or no_end) and at_cut.len == 0) return false;
        const is_last = i + 1 == key.lines.len and key.text.tail;
        const is_whole = key.text.head and key.text.tail;
        if ((no_start or no_end or !(is_last or is_whole)) and !key.isWide(i, at_cut)) return false;
        const more = like(before, after, if (no_end) .start else .end) orelse return false;
        if (no_end) return isShown(after, more.b, .start);
        if (no_start) return key.text.goes_on or isShown(before, more.a, .end);
        if (like(before, after, .start) == null) return false;
        // A sentence between a line of base64 and the only marker says that it is no key's.
        return is_whole or !hasWord(if (key.text.head) more.a else more.b);
    }

    /// Whether line `i` is as wide as the lines of a key: as its neighbour, or as programs make
    /// them. One that is the whole key is as long as it comes, beside what the cut leaves of the
    /// header or the end line.
    fn isWide(key: *const Key, i: usize, cut: []const u8) bool {
        const chars = key.lines[i].chars;
        if (std.mem.indexOfScalar(usize, &usual_widths, chars) != null) return true;
        if (i > 0 and key.lines[i - 1].chars == chars) return true;
        if (i + 1 < key.lines.len and key.lines[i + 1].chars == chars) return true;
        return std.mem.indexOf(u8, cut, "KEY-----") != null or std.mem.indexOf(u8, cut, "-----E") != null;
    }
};

fn nextMarker(window: []const u8, from: usize, starts: usize) ?usize {
    var at = from;
    while (nextDashes(window, at)) |i| : (at = i + 1) {
        if (i >= starts) return null;
        if (isMarker(window[i..])) return i;
    }
    return null;
}

/// The next place from `from` on where a marker may start: five dashes and no sixth, so a run of
/// dashes, of which a guest may write a file, is one place.
fn nextDashes(window: []const u8, from: usize) ?usize {
    var at = from;
    while (std.mem.indexOfScalarPos(u8, window, at, '-')) |i| {
        at = std.mem.indexOfNonePos(u8, window, i, "-") orelse window.len;
        if (at - i >= 5) return at - 5;
    }
    return null;
}

/// The end of the header or the end line at `at`, which starts with `marker`, when it is a private
/// key's: a label of capitals, digits, spaces and dashes, and `PRIVATE KEY-----`. Five dashes end
/// it: behind them stands another marker.
fn markerEnd(window: []const u8, at: usize, marker: []const u8) ?usize {
    const line = window[at..@min(window.len, at + marker_max)];
    if (!std.mem.startsWith(u8, line, marker)) return null;
    const t = std.mem.indexOfPos(u8, line, marker.len, tail) orelse return null;
    if (std.mem.indexOf(u8, line[marker.len..t], "-----") != null) return null;
    for (line[marker.len..t]) |c| if (!labelChar(c)) return null;
    return at + t + tail.len;
}

/// Whether `c` can stand in the label of a header or an end line.
fn labelChar(c: u8) bool {
    return switch (c) {
        'A'...'Z', '0'...'9', ' ', '-' => true,
        else => false,
    };
}

/// Where the text after the header at `at` stops, which ends at `header`: at a byte that is no
/// text, at another marker, or as far on as a key and one line more. `tail` says whether an end line
/// stops it, which a cut may leave a part of, and `line` is the whole one of a private key.
fn endOf(window: []const u8, at: usize, header: usize) struct { text: usize, tail: bool = false, line: ?Span = null } {
    const limit = @min(window.len, at + look);
    var i = header;
    while (i < limit) {
        const n = textAt(window[i..]);
        if (n == 0 or starsAt(window[i..limit]) > 0) break;
        if (window[i] == '-' and isMarker(window[i..])) {
            if (i >= at + span_max or !std.mem.startsWith(u8, window[i..], end_marker)) break;
            const to = markerEnd(window, i, end_marker) orelse return .{ .text = i, .tail = true };
            return .{ .text = i, .tail = true, .line = .{ .from = i, .to = to } };
        }
        i += n;
    }
    return .{ .text = @min(i, limit) };
}

/// The text that runs up to the end line at `end`, from `from` on; null when it starts with a
/// private key's header, which was judged with this end line. A header of another kind says nothing
/// of the lines behind it: only those that the end line shows are a private key's. A page of a database that goes on with
/// a long text starts with the number of the next page, whose last bytes may read as text.
fn textBefore(window: []const u8, from: usize, end: usize) ?Text {
    var text: Text = .{ .from = from, .to = end, .head = false, .tail = true };
    var i = from;
    while (i < end) {
        const n = textAt(window[i..]);
        const stars = starsAt(window[i..end]);
        if (n == 0 or stars > 0) {
            i += @max(stars, 1);
            text.from = i;
            text.other = false;
            text.goes_on = false;
            continue;
        } else if (window[i] == '-' and isMarker(window[i..])) {
            text.from = i;
            text.other = std.mem.startsWith(u8, window[i..], begin_marker);
            text.goes_on = text.other;
        }
        i += @max(n, 1);
    }
    if (text.other) return if (markerEnd(window, text.from, begin_marker) == null) text else null;
    const page = std.mem.alignBackward(usize, text.from -| 1, page_min);
    if (text.from > page and text.from <= page + page_number and window[page] == 0) {
        text.from = @min(end, page + page_number);
        text.page = true;
        text.goes_on = true;
    }
    return text;
}

/// How many stars `b` starts with, or 0 when they are too few to be the scrub's.
fn starsAt(b: []const u8) usize {
    if (b.len < stars_min or b[0] != '*') return 0;
    const n = std.mem.indexOfNone(u8, b, "*") orelse b.len;
    return if (n >= stars_min) n else 0;
}

/// The length of the character of text `b` starts with, or 0: what ASCII prints, white space, the
/// escape a terminal's colours start with, or a whole character of UTF-8.
fn textAt(b: []const u8) usize {
    return switch (b[0]) {
        '\t', '\n', '\r', 0x1B, 0x20...0x7E => 1,
        else => token_forms.wideChar(b),
    };
}

/// The last run of a key, which is shorter than a line, between its last line, which ends at
/// `from`, and its end line at `to`: the one with like marks on both sides, or with the mark before it
/// that stands `between` the lines of a whole key.
fn lastRun(window: []const u8, from: usize, to: usize, between: ?[]const u8) ?Run {
    if (to - from > 2 * mark_max + sure_min) return null;
    var at = from;
    while (nextRun(window, at, to)) |run| : (at = run.to) {
        // The number of the end line's own line, or, further from it, the escaped plus between two joined texts
        // and the letter before one (`"+b"`): no line of an even width leaves one character for the last. With
        // no mark between lines to go by, one character may be all there is.
        const one = run.chars == 1 or run.to - run.from == 1;
        if (one and between != null and run.to < to or isNumber(window[run.from..run.to])) continue;
        const before = window[from..run.from];
        if (like(window[run.to..to], before, .end) != null) return run;
        if (between) |mark| if (like(mark, before, .start) != null and like(mark, before, .end) != null) return run;
    }
    return null;
}

/// The short last line of a whole key in a log, whose words before it are no other line's: the first
/// run that ends a line of the text and is no word nor number.
fn lastOfLog(window: []const u8, from: usize, to: usize) ?Run {
    var at = from;
    while (nextRun(window, at, to)) |run| : (at = run.to) {
        if (run.to == to) return null;
        const ends = switch (window[run.to]) {
            '\n', '\r' => true,
            '\\' => escapeAt(window[run.to..to]) > 0,
            else => false,
        };
        if (ends and isCased(window[run.from..run.to])) return run;
    }
    return null;
}

fn isNumber(run: []const u8) bool {
    return std.mem.indexOfNone(u8, run, "0123456789") == null;
}

/// The next run from `at` on that is a line of a key by itself.
fn nextLine(window: []const u8, at: usize, to: usize) ?Run {
    var from = at;
    while (nextRun(window, from, to)) |run| : (from = run.to) {
        if (run.chars >= line_min and isMixed(window, run)) return run;
    }
    return null;
}

/// Whether `run` holds what base64 of a key does and no name, number or path.
fn isMixed(window: []const u8, run: Run) bool {
    var small = false;
    var capital = false;
    var digit = run.chars >= sure_min;
    var slashes: usize = 0;
    for (window[run.from..run.to]) |c| switch (c) {
        'a'...'z' => small = true,
        'A'...'Z' => capital = true,
        '0'...'9' => digit = true,
        '/' => slashes += 1,
        else => {},
    };
    // One character of base64 in 64 is a slash, and one of a path in 8 or fewer.
    return small and capital and digit and slashes <= run.chars / 8;
}

/// The next run of base64 from `at` on. The letters of an escape and of a terminal's colour are not
/// in one, nor is a plus before it, which is the mark of a line that a diff adds.
fn nextRun(window: []const u8, at: usize, to: usize) ?Run {
    var from = at;
    var pluses: usize = 0;
    while (from < to) {
        const b = window[from..to];
        // All of them at once: a guest may write a file of nothing else.
        if (b[0] == '+') {
            pluses = std.mem.indexOfNone(u8, b, "+") orelse b.len;
            from += pluses;
            continue;
        }
        const run = runAt(b);
        if (run.len > 0) return .{ .from = from, .to = from + run.len, .chars = pluses + run.chars };
        pluses = 0;
        from += @max(1, escapeAt(b));
    }
    return null;
}

/// The length of the run of base64 `b` starts with and its characters: its slashes may be escaped,
/// as JSON may, and its signs written as their codes, as .NET writes JSON and as an address does.
fn runAt(b: []const u8) struct { len: usize, chars: usize } {
    var n: usize = 0;
    var chars: usize = 0;
    while (n < b.len) : (chars += 1) switch (b[n]) {
        'a'...'z', 'A'...'Z', '0'...'9', '+', '/' => n += 1,
        '\\', '%' => n += codeAt(b[n..], &.{ "/", "u002B", "u002b", "u002F", "u002f", "%2B", "%2b", "%2F", "%2f" }) orelse break,
        else => break,
    };
    if (n == 0) return .{ .len = 0, .chars = 0 };
    for (0..2) |_| {
        if (n < b.len and b[n] == '=') n += 1 else n += codeAt(b[n..], &.{ "u003D", "u003d", "%3D", "%3d" }) orelse break;
        chars += 1;
    }
    return .{ .len = n, .chars = chars };
}

/// The length of the escaped sign that `b` starts with, one of `signs`: all but those with a percent
/// stand behind a backslash or more.
fn codeAt(b: []const u8, signs: []const []const u8) ?usize {
    const n = std.mem.indexOfNone(u8, b, "\\") orelse return null;
    for (signs) |s| if (std.mem.startsWith(u8, b[n..], s) and (n == 0) == (s[0] == '%')) return n + s.len;
    return null;
}

/// The length of what `b` starts with whose letters or digits would read as base64: a character
/// escaped once or more, or a terminal's colour; 0 for none.
fn escapeAt(b: []const u8) usize {
    var n: usize = 0;
    switch (b[0]) {
        0x1B => n = 1,
        '%' => return if (digitsAt(b[1..], 2, 16)) 3 else 0,
        // As syslog writes a control character.
        '#' => return if (digitsAt(b[1..], 3, 8)) 4 else 0,
        '\\' => {
            const e = std.mem.indexOfNone(u8, b, "\\") orelse return b.len;
            n = e + @as(usize, switch (b[e]) {
                'u' => if (digitsAt(b[e + 1 ..], 4, 16)) 5 else 0,
                'x' => if (digitsAt(b[e + 1 ..], 2, 16)) 3 else 0,
                '0'...'7' => if (digitsAt(b[e..], 3, 8)) 3 else 1,
                'n', 'r', 't', 'f', 'v', 'a', 'b', 'e' => 1,
                else => 0,
            });
        },
        else => return 0,
    }
    const colour = for ([_][]const u8{ "\x1b", "u001b", "u001B", "x1b", "x1B", "033", "\\e" }) |e| {
        if (std.mem.endsWith(u8, b[0..n], e)) break true;
    } else false;
    if (!colour or n == b.len or b[n] != '[') return n;
    const letter = std.mem.indexOfNonePos(u8, b, n + 1, "0123456789;") orelse return b.len;
    return letter + 1;
}

fn digitsAt(b: []const u8, count: usize, base: u8) bool {
    if (b.len < count) return false;
    for (b[0..count]) |c| _ = std.fmt.charToDigit(c, base) catch return false;
    return true;
}

const Side = enum { start, end };

/// What each of the marks `a` and `b` holds more than the other, when they are alike from their
/// `side` on as far as the shorter goes; null when they are not. The numbers and the times in two marks of one text
/// differ, and so does the room around them: digits and spaces do not count, nor a plus, which is one
/// of base64 as often as a mark.
fn like(a: []const u8, b: []const u8, side: Side) ?struct { a: []const u8 = "", b: []const u8 = "" } {
    var rest_a = a;
    var rest_b = b;
    var same = false;
    while (true) : (same = true) {
        const more_a = rest_a;
        const more_b = rest_b;
        const ca = nextOf(&rest_a, side);
        const cb = nextOf(&rest_b, side);
        if (ca == null and cb == null) return .{};
        if (ca == null and same) return .{ .b = more_b };
        if (cb == null and same) return .{ .a = more_a };
        if (ca != cb) return null;
    }
}

/// Whether the mark `cut`, all there is on one side of a line, shows from its `side` on where the
/// line ends; `rest` is what it holds more than the mark on the other side. One character does not:
/// a count of 10 in a row of a database is a line end, and the field before it may read as base64.
/// With a part of the key's next line behind it, it does.
fn isShown(cut: []const u8, rest: []const u8, side: Side) bool {
    var mark = switch (side) {
        .start => cut[0 .. cut.len - rest.len],
        .end => cut[rest.len..],
    };
    const one = nextOf(&mark, side);
    const two = nextOf(&mark, side);
    if (one != null and two != null) return true;
    const text = std.mem.trim(u8, rest, " +");
    var part: ?Run = null;
    var at: usize = 0;
    while (nextRun(text, at, text.len)) |run| : (at = run.to) {
        const beside = switch (side) {
            .start => run.from == 0,
            .end => run.to == text.len,
        };
        if (beside) part = run;
    }
    const run = part orelse return false;
    if (run.chars < part_min) return false;
    // Few words hold both, and few parts of a line lack one of them.
    return isCased(text[run.from..run.to]);
}

/// Whether `run` holds both a small letter and a capital, as few words do.
fn isCased(run: []const u8) bool {
    return std.mem.indexOfAny(u8, run, std.ascii.lowercase) != null and std.mem.indexOfAny(u8, run, std.ascii.uppercase) != null;
}

/// Whether `mark` holds a word, other than those of the two lines of a key with a password. The letter
/// that Python writes before bytes (`b"`) is none, nor are the slashes of a comment and the letter of a line
/// end in PowerShell (`` `n ``). A name of one letter in JSON (`"a" : "`) is one.
fn hasWord(mark: []const u8) bool {
    if (std.mem.indexOf(u8, mark, "DEK-Info: ") != null) return false;
    var at: usize = 0;
    while (nextRun(mark, at, mark.len)) |run| : (at = run.to) {
        const text = mark[run.from..run.to];
        // One sign written as its code, `\u002B`, holds a letter and is none.
        if (run.chars == 1 and text.len > 1) continue;
        if (std.mem.indexOfAny(u8, text, std.ascii.letters) == null) continue;
        if (text.len > 1) return true;
        if (run.from > 0 and mark[run.from - 1] == '`') continue;
        const quoted = std.mem.trimStart(u8, mark[run.to..], "\\");
        if (quoted.len == 0 or (quoted[0] != '"' and quoted[0] != '\'')) return true;
        // Behind the quote a line of the key starts, which may do so with a plus, or a line end is written.
        const inside = std.mem.trimStart(u8, quoted[1..], "+");
        if (inside.len > 0 and inside[0] != '\\') return true;
    }
    return false;
}

/// Whether a letter of another script than ours is in `mark`, by itself or as JSON escapes it: a character
/// from U+00C0 on that is none of the arrows, quotes and boxes from U+2000 to U+2FFF.
fn hasForeign(mark: []const u8) bool {
    for (mark, 0..) |c, i| {
        if (c >= 0xC3 and c != 0xE2) return true;
        if (c != 'u' or i == 0 or mark[i - 1] != '\\' or !digitsAt(mark[i + 1 ..], 4, 16)) continue;
        const code = std.fmt.parseInt(u16, mark[i + 1 ..][0..4], 16) catch continue;
        if (code >= 0xC0 and code >> 12 != 2) return true;
    }
    return false;
}

/// The next character of `mark` that counts, from its `side` on.
fn nextOf(mark: *[]const u8, side: Side) ?u8 {
    while (mark.len > 0) {
        const m = mark.*;
        const c, mark.* = switch (side) {
            .start => .{ m[0], m[1..] },
            .end => .{ m[m.len - 1], m[0 .. m.len - 1] },
        };
        switch (c) {
            '0'...'9', ' ', '+' => {},
            else => return c,
        }
    }
    return null;
}

test "a run of dashes is one place where a header or an end line may start" {
    var text: [4096]u8 = @splat('-');
    text[100] = 'a';
    @memcpy(text[2000..][0..4], "b--c");
    const end = "END PRIVATE KEY-----\n";
    @memcpy(text[3000..][0..end.len], end);
    var places: [8]usize = undefined;
    var n: usize = 0;
    var at: usize = 0;
    while (nextDashes(&text, at)) |i| : (at = i + 1) {
        try std.testing.expect(n < places.len);
        places[n] = i;
        n += 1;
    }
    try std.testing.expectEqualSlices(usize, &.{ 95, 1995, 2995, 3000 + end.len - 6, text.len - 5 }, places[0..n]);
    try std.testing.expectEqual(2995, nextMarker(&text, 0, text.len));
}
