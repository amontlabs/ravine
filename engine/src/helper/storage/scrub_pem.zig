//! What a private key in PEM is to a fork's scrub (`scrub.zig`), in whatever a program wrote it: a
//! key file, JSON, an .env file, source code, a log, or a transcript that puts a number, a time or
//! a quote before each line. Its header and its end line are found, and what goes is these two and
//! the lines of the key between them. What a program put between the lines stays, and so does every
//! byte that is no text: no key holds one, and in a database those bytes say where a text goes on.
//!
//! A key whose two ends stand in one text is whole. Of one that is cut, as when a page of a database
//! ends in it, each end is found by itself: the lines that follow the header, and those before the
//! end line, as far as each stands behind the same mark as the one next to it.

const std = @import("std");
const token_forms = @import("scrub_tokens.zig");

const block_size = @import("ext4.zig").block_size;

/// The most bytes from a header to its end line: RSA's longest keys, of 16,384 bits, take 13 KiB.
pub const span_max = 16384;
/// The bytes a window holds before and after what starts in it, so that a key is judged by all its
/// text.
pub const look = span_max + marker_max;
/// The longest header or end line.
const marker_max = 80;
/// The fewest characters of base64 that are a line of a key by themselves. OpenSSL breaks its lines
/// at 64, OpenSSH at 70 and Java at 76, and an Ed25519 key is one line of 64. A path or a name in
/// source code that holds a capital, a small letter and a digit is not that long.
const line_min = 40;
/// From this length on, a line of a key needs no digit to be one: in 50,000 lines of 64 one has none.
const sure_min = 64;
/// The fewest that are the part of a line which a cut leaves. The first 16 of nearly every key are
/// the same.
const part_min = 16;
/// The fewest that a cut and the last run hold together, with nothing else before the end line.
const two_min = 24;
/// The most bytes of text between the end of a cut key and its nearest line, and between two lines:
/// as many as Docker's log puts there, or a password's two header lines.
const mark_max = 160;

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

    pub fn with(a: Found, b: Found) Found {
        return .{ .changed = a.changed or b.changed, .cut = a.cut or b.cut };
    }
};

/// Whether a header or an end line, of any kind, starts `b`.
pub fn isMarker(b: []const u8) bool {
    return std.mem.startsWith(u8, b, begin_marker) or std.mem.startsWith(u8, b, end_marker);
}

/// Whether the header of a private key with a key after it is at `at`.
pub fn keyAt(b: []const u8, at: usize) bool {
    const header = markerEnd(b, at, begin_marker) orelse return false;
    return keyAfter(b, at, header) != null;
}

/// Erases every private key whose header or end line starts in `window[first..starts]`, where
/// `first` is the first of them, and marks the blocks it changed in `dirty`.
pub fn erase(window: []u8, first: usize, starts: usize, dirty: []bool) Found {
    var found: Found = .{};
    // A key without a header does not reach before the last marker.
    var floor = first -| span_max;
    var at = first;
    // Each turn goes past a marker.
    while (nextMarker(window, at, starts)) |m| {
        at = m + end_marker.len;
        if (markerEnd(window, m, begin_marker)) |header| {
            floor = header;
            at = header;
            const key = keyAfter(window, m, header) orelse {
                // The end line of a text with no key in it is no end of another.
                if (endOf(window, m, header).end_line) |line| {
                    at = line.to;
                    floor = at;
                }
                continue;
            };
            wipe(window, .{ .from = m, .to = header }, dirty);
            key.wipeLines(window, dirty);
            found.changed = true;
            if (key.end_line) |line| {
                wipe(window, line, dirty);
                at = line.to;
            } else found.cut = true;
        } else if (markerEnd(window, m, end_marker)) |to| {
            defer floor = to;
            const from = startOf(window, @max(floor, (m + 1) -| span_max), m) orelse continue;
            const key = linesOf(window, from, m, .end) orelse continue;
            key.wipeLines(window, dirty);
            wipe(window, .{ .from = m, .to = to }, dirty);
            found = .{ .changed = true, .cut = true };
        } else floor = at;
    }
    return found;
}

/// Zeros `window[span.from..span.to]` and marks the 4 KiB blocks it touches in `dirty`.
pub fn wipe(window: []u8, span: Span, dirty: []bool) void {
    if (span.to == span.from) return;
    @memset(window[span.from..span.to], 0);
    for (span.from / block_size..(span.to - 1) / block_size + 1) |b| {
        if (b < dirty.len) dirty[b] = true;
    }
}

pub const Span = struct { from: usize, to: usize };

/// The lines of a key in a window.
const Key = struct {
    /// Every line in here goes: `cut` says what counts for one.
    lines: Span,
    cut: Cut,
    /// The runs of base64 too short to be lines that are part of the key all the same.
    shorter: [2]Span = @splat(.{ .from = 0, .to = 0 }),
    end_line: ?Span = null,

    fn wipeLines(key: *const Key, window: []u8, dirty: []bool) void {
        for (key.shorter) |s| wipe(window, s, dirty);
        var at = key.lines.from;
        while (nextLine(window, at, key.lines, key.cut)) |line| : (at = line.to) wipe(window, line, dirty);
    }
};

/// Which end of a key the text holds: both, its header, or its end line.
const Cut = enum { none, header, end };

fn nextMarker(window: []const u8, from: usize, starts: usize) ?usize {
    var at = from;
    while (std.mem.indexOfPos(u8, window, at, "-----")) |i| : (at = i + 1) {
        if (i >= starts) return null;
        if (isMarker(window[i..])) return i;
    }
    return null;
}

/// The end of the header or the end line at `at`, which starts with `marker`, when it is a private
/// key's: a label of capitals, digits, spaces and dashes, and `PRIVATE KEY-----`.
fn markerEnd(window: []const u8, at: usize, marker: []const u8) ?usize {
    const line = window[at..@min(window.len, at + marker_max)];
    if (!std.mem.startsWith(u8, line, marker)) return null;
    const t = std.mem.indexOfPos(u8, line, marker.len, tail) orelse return null;
    for (line[marker.len..t]) |c| switch (c) {
        'A'...'Z', '0'...'9', ' ', '-' => {},
        else => return null,
    };
    return at + t + tail.len;
}

/// Where the text after the header at `at` stops, which ends at `header`: at a byte that is no
/// text, at another marker, or `span_max` bytes on. With the key's end line when that is what stops
/// it.
fn endOf(window: []const u8, at: usize, header: usize) struct { text: usize, end_line: ?Span } {
    const limit = @min(window.len, at + span_max);
    var i = header;
    while (i < limit) {
        const n = textAt(window[i..]);
        if (n == 0) break;
        if (window[i] == '-' and isMarker(window[i..])) {
            const to = markerEnd(window, i, end_marker) orelse break;
            return .{ .text = i, .end_line = .{ .from = i, .to = to } };
        }
        i += n;
    }
    return .{ .text = @min(i, limit), .end_line = null };
}

/// Where the text that runs up to the end line at `end` starts, from `from` on; null when it starts
/// with a private key's header, which was judged with this end line. What a page of a database cuts
/// starts after the number of the next page, whose last bytes may read as text, and it may start
/// with the letter of an escape or a plus that no run starts with: none is the key's.
fn startOf(window: []const u8, from: usize, end: usize) ?usize {
    var start = from;
    var judged = false;
    var i = from;
    while (i < end) {
        const n = textAt(window[i..]);
        const marker = n != 0 and window[i] == '-' and isMarker(window[i..]);
        i += @max(n, 1);
        if (n != 0 and !marker) continue;
        judged = marker and markerEnd(window, i - 1, begin_marker) != null;
        start = i;
    }
    if (judged) return null;
    if (start % page_min != 0) start = @max(start, std.mem.alignBackward(usize, start, page_min) + page_number);
    if (start < end and std.mem.indexOfScalar(u8, "nrt+", window[start]) != null) start += 1;
    return if (start < end) start else null;
}

/// The length of the character of text `b` starts with, or 0: what ASCII prints, white space, the
/// escape a terminal's colours start with, or a whole character of UTF-8.
fn textAt(b: []const u8) usize {
    return switch (b[0]) {
        '\t', '\n', '\r', 0x1B, 0x20...0x7E => 1,
        else => token_forms.wideChar(b),
    };
}

/// The key after the header at `at`, which ends at `header`; null when none follows.
fn keyAfter(window: []const u8, at: usize, header: usize) ?Key {
    const end = endOf(window, at, header);
    var key = linesOf(window, header, end.text, if (end.end_line == null) .header else .none) orelse return null;
    key.end_line = end.end_line;
    return key;
}

/// The lines of the key in the text `window[from..to]`, of which `cut` says what stands around it;
/// null when it holds none.
fn linesOf(window: []const u8, from: usize, to: usize, cut: Cut) ?Key {
    const text: Span = .{ .from = from, .to = to };
    const first = nextLine(window, from, text, cut) orelse return switch (cut) {
        .none, .header => null,
        .end => lastTwo(window, text),
    };
    var key: Key = .{ .lines = .{ .from = first.from, .to = first.to }, .cut = cut };
    switch (cut) {
        .none => {
            while (nextLine(window, key.lines.to, text, cut)) |line| key.lines.to = line.to;
            key.shorter[0] = lastRun(window, key.lines.to, to);
        },
        .header => {
            const mark = window[from..first.from];
            if (mark.len > mark_max) return null;
            while (nextLine(window, key.lines.to, text, cut)) |line| {
                if (!endsLike(mark, window[key.lines.to..line.from])) break;
                key.lines.to = line.to;
            }
            const part = nextRun(window, key.lines.to, to) orelse return key;
            const whole = part.to - part.from >= part_min or part.to == to;
            if (whole and endsLike(mark, window[key.lines.to..part.from])) key.shorter[0] = part;
        },
        .end => {
            var last = first;
            while (nextLine(window, last.to, text, cut)) |line| last = line;
            // The last run of the key and the marks on both sides of it.
            const mark = window[last.to..to];
            if (mark.len > 2 * mark_max + line_min) return null;
            key.shorter[0] = lastRun(window, last.to, to);
            while (nextLine(window, key.lines.to, text, cut)) |line| {
                if (!endsLike(mark, window[key.lines.to..line.from])) key.lines.from = line.from;
                key.lines.to = line.to;
            }
            const part = nextRun(window, from, to) orelse return key;
            const is_part = part.from == from and part.to < key.lines.from and !isNumber(window[part.from..part.to]);
            if (is_part and endsLike(mark, window[part.to..key.lines.from])) key.shorter[1] = part;
        },
    }
    return key;
}

/// The key of which a cut leaves the end of a line, the last run and the end line; null when `text`
/// is something else.
fn lastTwo(window: []const u8, text: Span) ?Key {
    const part = nextRun(window, text.from, text.to) orelse return null;
    const last = lastRun(window, part.to, text.to);
    if (part.from != text.from or isNumber(window[part.from..part.to]) or last.to == last.from) return null;
    if (part.to - part.from + last.to - last.from < two_min) return null;
    return .{ .lines = .{ .from = text.from, .to = text.from }, .cut = .end, .shorter = .{ part, last } };
}

/// The last run of a key, which is shorter than a line, between its last line, which ends at
/// `from`, and its end line at `to`: the one with the same mark on both sides. Empty when there is
/// none.
fn lastRun(window: []const u8, from: usize, to: usize) Span {
    const none: Span = .{ .from = 0, .to = 0 };
    if (to - from > 2 * mark_max + sure_min) return none;
    var at = from;
    while (nextRun(window, at, to)) |run| : (at = run.to) {
        // The number of the end line's own line.
        if (isNumber(window[run.from..run.to])) continue;
        if (run.to == to or endsLike(window[run.to..to], window[from..run.from])) return run;
    }
    return none;
}

fn isNumber(run: []const u8) bool {
    return std.mem.indexOfNone(u8, run, "0123456789") == null;
}

/// The next line of a key from `at` on in `text`: a run of base64 as long as one, or the part of
/// one that the cut leaves at an end of the text.
fn nextLine(window: []const u8, at: usize, text: Span, cut: Cut) ?Span {
    var from = at;
    while (nextRun(window, from, text.to)) |run| : (from = run.to) {
        const is_part = switch (cut) {
            .none => false,
            .header => run.to == text.to,
            .end => run.from == text.from,
        };
        const len = run.to - run.from;
        if (len < @as(usize, if (is_part) part_min else line_min)) continue;
        var kinds: struct { small: bool = false, capital: bool = false, digit: bool = false, slashes: usize = 0 } = .{};
        for (window[run.from..run.to]) |c| switch (c) {
            'a'...'z' => kinds.small = true,
            'A'...'Z' => kinds.capital = true,
            '0'...'9' => kinds.digit = true,
            '/' => kinds.slashes += 1,
            else => {},
        };
        // One character of base64 in 64 is a slash, and one of a path in 8 or fewer.
        if (kinds.small and kinds.capital and (kinds.digit or len >= sure_min) and kinds.slashes <= len / 8) return run;
    }
    return null;
}

/// The next run of base64 from `at` on. The letters of an escape and of a terminal's colour are not
/// in one, nor is a plus before it, which is the mark of a line that a diff adds.
fn nextRun(window: []const u8, at: usize, to: usize) ?Span {
    var from = at;
    while (from < to) {
        const b = window[from..to];
        // All of them at once: a guest may write a file of nothing else.
        if (b[0] == '+') {
            from += std.mem.indexOfNone(u8, b, "+") orelse b.len;
            continue;
        }
        const len = runAt(b);
        if (len > 0) return .{ .from = from, .to = from + len };
        from += @max(1, escapeAt(b));
    }
    return null;
}

/// The length of the run of base64 `b` starts with: its slashes may be escaped, as JSON may, and its
/// signs written with a percent, as an address does.
fn runAt(b: []const u8) usize {
    var n: usize = 0;
    while (n < b.len) switch (b[n]) {
        'a'...'z', 'A'...'Z', '0'...'9', '+', '/' => n += 1,
        '\\' => {
            const slash = std.mem.indexOfNonePos(u8, b, n, "\\") orelse break;
            if (b[slash] != '/') break;
            n = slash + 1;
        },
        '%' => n += percentAt(b[n..], &.{ "%2B", "%2b", "%2F", "%2f" }) orelse break,
        else => break,
    };
    if (n == 0) return 0;
    for (0..2) |_| {
        if (n < b.len and b[n] == '=') n += 1 else n += percentAt(b[n..], &.{ "%3D", "%3d" }) orelse break;
    }
    return n;
}

fn percentAt(b: []const u8, signs: []const []const u8) ?usize {
    for (signs) |s| if (std.mem.startsWith(u8, b, s)) return s.len;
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

/// Whether the mark `long` ends like the mark `short`. The numbers and the times in two marks of one
/// text differ, and so does the room around them: digits and spaces do not count, nor a plus, which
/// is one of base64 as often as a mark.
fn endsLike(long: []const u8, short: []const u8) bool {
    var l = long.len;
    var s = short.len;
    var same: usize = 0;
    while (before(short, &s)) |c| : (same += 1) if (before(long, &l) != c) return false;
    return same > 0 or before(long, &l) == null;
}

/// The last character that counts before `at`, which goes back past it.
fn before(mark: []const u8, at: *usize) ?u8 {
    while (at.* > 0) {
        at.* -= 1;
        switch (mark[at.*]) {
            '0'...'9', ' ', '+' => {},
            else => |c| return c,
        }
    }
    return null;
}
