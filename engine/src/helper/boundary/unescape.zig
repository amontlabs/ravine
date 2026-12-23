//! A reader's view of text: each escape replaced by the byte it stands for (`escaped.zig` says
//! which escapes, and why the boundary searches this view).

const std = @import("std");
const scan = @import("scan.zig");

pub const Options = struct {
    /// Whether line breaks, and the `data:` of an event stream's next line, are dropped. Not for
    /// a head, whose lines are its framing.
    lines: bool = true,
    /// Whether an escape whose byte starts another escape is read again with what follows it
    /// (`Unescaper.readAgain`): the view of a second reader, searched besides the first's.
    nest: bool = false,
    /// With `nest`: an escape whose first byte is written as it is, before another escape, is read
    /// too: `\&quot;`, JSON inside HTML. A view of its own, as it takes a byte that only stands
    /// before an escape for a part of it.
    left: bool = false,
    /// What zero bytes are to a reader of escapes. Every view but hex's leaves them out.
    zeros: Zeros = .apart,
    /// The view of a reader of hex: each run of hex digits, in either case, read two digits to a
    /// byte from its first digit, and nothing else decoded (`secret-values-v2`: a value echoed
    /// in hex, whatever the case of its digits). A digit left alone before a byte that is no
    /// digit is a byte of the view as it is.
    hex: bool = false,
    /// With `hex`: each run read from its second digit, its first a byte as it is, so a value
    /// whose hex starts an odd number of digits into the run is read too.
    hex_odd: bool = false,
    /// With `hex`, for a sink that takes `skipped()`: only the text near a pair a match may hold
    /// is read (`Near`).
    near: ?Near = null,
};

pub const Zeros = enum {
    /// Only an escape whose characters stand side by side is read.
    apart,
    /// An escape is read across the zero bytes between its characters: a reader of UTF-16 or
    /// UTF-32 (`wide.zig`).
    inside,
    /// No escape is read, and no line break left out: the text as it stands, for such a reader. A
    /// value with an escape's letters in it (`%2F`) reads back whole only so.
    as_is,

    fn areInside(z: Zeros) bool {
        return switch (z) {
            .inside => true,
            .apart, .as_is => false,
        };
    }
};

/// What of the view of hex a search needs. A match that counts holds a byte read from a pair of
/// digits, and that byte and one beside it stand in a row in what is searched for. Text further
/// than a match spans from every such byte gives no match, and the view leaves it out: the sink
/// is told where, by `skipped()`, and no match crosses that place. Most text holds many pairs of
/// digits (`de`, `ad`, `10`) and very few that could be part of a value.
pub const Near = struct {
    /// Every two bytes in a row of what is searched for.
    pairs: *const scan.Pairs,
    /// The most bytes of the view a match spans.
    span: usize,

    /// Where the first two digits at `from` or after it that may be part of a match start, or the
    /// end of `text`.
    pub fn next(near: *const Near, text: []const u8, from: usize) usize {
        var i = from;
        while (i + 17 <= text.len) : (i += 16) {
            const both = Unescaper.hexLanes(text[i..][0..16].*) & Unescaper.hexLanes(text[i + 1 ..][0..16].*);
            var hits: u16 = @bitCast(both);
            while (hits != 0) : (hits &= hits - 1) {
                const at = i + @ctz(hits);
                if (near.mayMatch(text, at)) return at;
            }
        }
        while (i + 1 < text.len) : (i += 1) {
            if (near.mayMatch(text, i)) return i;
        }
        return text.len;
    }

    /// Whether `text[at..][0..2]` are digits whose byte, with the byte of the view before it or
    /// after it, stands in what is searched for. Which digit of a run starts its pairs is not
    /// known here, nor what the next piece holds: each way to read them counts.
    fn mayMatch(near: *const Near, text: []const u8, at: usize) bool {
        const hexByte = Unescaper.hexByte;
        const byte = hexByte(text[at], text[at + 1]) orelse return false;
        if (at < 2 or at + 4 > text.len) return true;
        if (scan.hasPair(near.pairs, text[at - 1], byte)) return true;
        if (scan.hasPair(near.pairs, byte, text[at + 2])) return true;
        if (hexByte(text[at - 2], text[at - 1])) |before| if (scan.hasPair(near.pairs, before, byte)) return true;
        if (hexByte(text[at + 2], text[at + 3])) |after| if (scan.hasPair(near.pairs, byte, after)) return true;
        return false;
    }
};

/// How the readers of one text that differ in what they take for an escape share it. Each reads most
/// of a text as the first does, so the others are given it only around the places where they may
/// not (`turnAt`): each goes on from the first's view there (`Readers.raise`), until it reads as the
/// first again (`Readers.settle`).
pub const Turns = enum {
    /// The first reader, a second one, and a second one that takes a byte written as it is for the
    /// start of an escape.
    side_by_side,
    /// The four of text in UTF-16 or UTF-32.
    wide,

    /// How many readers more than the first may read what starts at `text[at]` in their own way: 0
    /// when none, 2 at most for `side_by_side`.
    fn turnAt(t: Turns, text: []const u8, at: usize) u8 {
        return switch (t) {
            .wide => 1,
            .side_by_side => if (Unescaper.isLeftAt(text, at)) 2 else @intFromBool(Unescaper.nestsAt(text, at)),
        };
    }

    const Turn = struct { at: usize, level: u8 };

    fn next(t: Turns, text: []const u8, from: usize) Turn {
        var i = from;
        while (switch (t) {
            .wide => Unescaper.nextStart(text, i, true),
            .side_by_side => Unescaper.nextStart(text, i, false),
        }) |at| : (i = at + 1) {
            const level = t.turnAt(text, at);
            if (level > 0) return .{ .at = at, .level = level };
        }
        return .{ .at = text.len, .level = 0 };
    }

    /// How far past such a place the others are given the text before they are looked at.
    fn reach(t: Turns) usize {
        return switch (t) {
            .side_by_side => 64,
            .wide => 256,
        };
    }

    /// Gives `text` to `readers`:
    ///
    /// - `readers.level()`: how many levels of readers are given the text besides the first;
    /// - `readers.held()`: what the first of them, or with a level the last, holds of an escape;
    /// - `readers.raise(level)`: more of them are given it from here on;
    /// - `readers.give(text)`: to each that is;
    /// - `readers.settle()`: those that read as the first again are given no more.
    pub fn feed(t: Turns, readers: anytype, text: []const u8) void {
        const held = readers.held();
        if (held.len > 0) switch (t) {
            .wide => if (readers.level() == 0) readers.raise(1),
            .side_by_side => {
                if (readers.level() == 0 and Unescaper.startsEscape(held[0])) readers.raise(1);
                if (readers.level() < 2 and Unescaper.pendingLeft(held, text)) readers.raise(2);
            },
        };
        var at: usize = 0;
        var turn = t.next(text, 0);
        while (at < text.len) {
            if (readers.level() == 0) {
                if (turn.at > at) readers.give(text[at..turn.at]);
                at = turn.at;
                if (at == text.len) return;
                readers.raise(turn.level);
            }
            // As far as the places follow one another closely.
            var end = @min(text.len, at + t.reach());
            const more = while (turn.at < end) {
                if (turn.level > readers.level()) break true;
                end = @min(text.len, turn.at + t.reach());
                turn = t.next(text, turn.at + 1);
            } else false;
            if (more) end = turn.at;
            if (end > at) readers.give(text[at..end]);
            at = end;
            if (more) readers.raise(turn.level) else readers.settle();
        }
    }
};

/// Turns text into its view as it arrives. `out.view(byte, from, to, escaped)` gets each byte of
/// the view, with the text's bytes `[from, to)` it came from.
pub const Unescaper = struct {
    opts: Options,
    buf: [buf_len]u8 = undefined,
    len: u8 = 0,
    /// Where each byte of `buf` is in the text, from `start`, and whether zero bytes that stood
    /// before it were left out: text in UTF-16 holds them between the characters of an escape.
    off: [buf_len]u8 = undefined,
    gap: [buf_len]bool = undefined,
    /// Zero bytes left out since the last byte of `buf`.
    zeros: u8 = 0,
    /// Whether zero bytes were left out inside what is held. While none were, `off[i]` is `i`.
    spread: bool = false,
    /// Where `buf[0]` is in the text.
    start: u64 = 0,
    /// A line break was dropped since the last byte of the view.
    dropped: bool = false,
    /// What is pending starts a line: an event stream's `data:` may be dropped.
    line_start: bool = false,
    /// Bytes dropped since the last byte of the view. Past `dropped_max` a line break is a byte
    /// of the view again: what a match may span, and so what is held for it, stays bounded.
    dropped_run: u32 = 0,
    /// The text ended: no byte comes after `buf`.
    final: bool = false,
    /// The view of hex is inside a run of hex digits.
    in_run: bool = false,

    pub const dropped_max = 16;
    /// The most bytes of text one byte of the view is read from: an escape read again inside the
    /// view of another (a URL in JSON, JSON in JSON), or a numeric reference written with zeros
    /// before its digits, is read from at most this many.
    pub const buf_len = 48;
    /// The most bytes of text an escape may span with the zero bytes between its characters.
    const span_max = 2 * buf_len;
    /// The most bytes of text one byte of the view stands for, with what was dropped before it.
    pub const text_per_byte = span_max + dropped_max;

    pub fn feed(u: *Unescaper, bytes: []const u8, out: anytype) void {
        if (u.opts.hex) {
            if (@hasDecl(std.meta.Child(@TypeOf(out)), "skipped")) {
                if (u.opts.near) |*near| return u.feedNear(near, bytes, out);
            }
            return u.feedHex(bytes, out);
        }
        var i: usize = 0;
        while (i < bytes.len) {
            if (u.len == 0 and !u.line_start) {
                // Bytes that start no escape and are no line break are the view as they are:
                // handed on in one run, which is most of any text.
                const n = switch (u.opts.zeros) {
                    .inside, .apart => plainRun(bytes[i..], u.opts.lines),
                    .as_is => std.mem.findScalar(u8, bytes[i..], 0) orelse bytes.len - i,
                };
                if (n > 0) {
                    u.emitRun(bytes[i..][0..n], out);
                    i += n;
                    continue;
                }
            }
            if (bytes[i] == 0 and u.len > 0 and u.opts.zeros.areInside() and u.span() < span_max) {
                u.zeros += 1;
                u.spread = true;
                i += 1;
                continue;
            }
            u.hold(bytes[i]);
            i += 1;
            u.resolve(out, false);
        }
    }

    /// Takes one more byte of the escape under way.
    fn hold(u: *Unescaper, b: u8) void {
        u.off[u.len] = if (u.len == 0) 0 else u.off[u.len - 1] + 1 + u.zeros;
        u.gap[u.len] = u.len > 0 and u.zeros > 0;
        u.zeros = 0;
        u.buf[u.len] = b;
        u.len += 1;
    }

    /// How many bytes of text the escape under way spans.
    fn span(u: *const Unescaper) usize {
        return @as(usize, u.off[u.len - 1]) + 1 + u.zeros;
    }

    /// Where the first `n` bytes of `buf` end in the text.
    fn endOf(u: *const Unescaper, n: u8) u64 {
        return u.start + u.off[n - 1] + 1;
    }

    /// How many bytes at the start of `b` start no escape and are no dropped byte.
    fn plainRun(b: []const u8, lines: bool) usize {
        const V = @Vector(16, u8);
        var i: usize = 0;
        while (i + 16 <= b.len) : (i += 16) {
            const v: V = b[i..][0..16].*;
            var hit = @intFromBool(v == @as(V, @splat('%'))) | @intFromBool(v == @as(V, @splat('\\'))) |
                @intFromBool(v == @as(V, @splat('&'))) | @intFromBool(v == @as(V, @splat(0)));
            if (lines) hit |= @intFromBool(v == @as(V, @splat('\r'))) | @intFromBool(v == @as(V, @splat('\n')));
            if (@reduce(.Or, hit) != 0) break;
        }
        while (i < b.len) : (i += 1) {
            switch (b[i]) {
                '%', '\\', '&', 0 => break,
                '\r', '\n' => if (lines) break,
                else => {},
            }
        }
        return i;
    }

    /// Hands `run` on as bytes of the view that came from no escape: in one call when the sink
    /// takes runs (`viewRun(bytes, from, dropped_before)`), else byte by byte.
    fn emitRun(u: *Unescaper, run: []const u8, out: anytype) void {
        if (@hasDecl(std.meta.Child(@TypeOf(out)), "viewRun")) {
            out.viewRun(run, u.start, u.dropped);
        } else {
            for (run, 0..) |b, k| out.view(b, u.start + k, u.start + k + 1, k == 0 and u.dropped);
        }
        u.dropped = false;
        u.dropped_run = 0;
        u.start += run.len;
    }

    /// The text ended: what is pending is what it is.
    pub fn finish(u: *Unescaper, out: anytype) void {
        if (u.opts.hex) {
            if (u.len > 0) u.emitRaw(out);
            return;
        }
        u.resolve(out, true);
    }

    /// Which of 16 bytes are ASCII hex digits.
    fn hexLanes(v: @Vector(16, u8)) @Vector(16, bool) {
        const V = @Vector(16, u8);
        const digit = (v -% @as(V, @splat('0'))) < @as(V, @splat(10));
        const letter = ((v | @as(V, @splat(0x20))) -% @as(V, @splat('a'))) < @as(V, @splat(6));
        return digit | letter;
    }

    /// How many bytes at the start of `b` are not ASCII hex digits.
    fn nonHexRun(b: []const u8) usize {
        var i: usize = 0;
        while (i + 16 <= b.len) : (i += 16) {
            if (@reduce(.Or, hexLanes(b[i..][0..16].*))) break;
        }
        while (i < b.len and !std.ascii.isHex(b[i])) : (i += 1) {}
        return i;
    }

    /// `feedHex`, of the text near a pair `near` wants alone.
    fn feedNear(u: *Unescaper, near: *const Near, bytes: []const u8, out: anytype) void {
        // The text that holds as many bytes of the view as a match spans, whichever digit its
        // pairs start at. As much is read at the start and at the end of each piece: a pair cut
        // by the pieces, or in the next one, is near both.
        const reach = 2 * (near.span + 1);
        if (bytes.len <= 2 * reach) return u.feedHex(bytes, out);
        var at: usize = 0;
        while (at < bytes.len) {
            const pair = near.next(bytes, at);
            const to = @min(pair + 2, bytes.len);
            // The view starts again after a byte that is no digit: the run a pair is in is read
            // from its first digit.
            var again = pair -| reach;
            while (again > at + reach and std.ascii.isHex(bytes[again - 1])) again -= 1;
            if (again > at + reach) {
                u.feedHex(bytes[at..][0..reach], out);
                out.skipped();
                // A digit that waits for the next one is left out with what follows it.
                u.start += u.len + (again - at - reach);
                u.len = 0;
                u.in_run = false;
                at = again;
            }
            u.feedHex(bytes[at..to], out);
            at = to;
        }
    }

    /// `feed` for the view of hex. `buf[0]` holds a digit waiting for the one after it.
    fn feedHex(u: *Unescaper, bytes: []const u8, out: anytype) void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (u.len == 0) {
                const n = nonHexRun(bytes[i..]);
                if (n > 0) {
                    u.emitRun(bytes[i..][0..n], out);
                    u.in_run = false;
                    i += n;
                    continue;
                }
                if (u.opts.hex_odd and !u.in_run) {
                    // The run's first digit, as it is: the pairs start after it.
                    u.in_run = true;
                    out.view(bytes[i], u.start, u.start + 1, false);
                    u.start += 1;
                    i += 1;
                    continue;
                }
                u.in_run = true;
                u.hold(bytes[i]);
                i += 1;
                continue;
            }
            if (hexByte(u.buf[0], bytes[i])) |v| {
                out.view(v, u.start, u.start + 2, true);
                u.len = 0;
                u.start += 2;
                i += 1;
            } else u.emitRaw(out);
        }
    }

    pub fn pending(u: *const Unescaper) bool {
        return u.len > 0;
    }

    const Step = union(enum) {
        more,
        raw,
        drop: struct { n: u8, newline: bool },
        decoded: struct { bytes: [4]u8, n_bytes: u8, used: u8 },
    };

    fn resolve(u: *Unescaper, out: anytype, final: bool) void {
        u.final = final;
        while (u.len > 0) {
            const step = u.classify();
            switch (step) {
                .more => {
                    // An escape that spans more than is held for one is none.
                    if (!final and u.len < buf_len and u.span() < span_max) return;
                    if (u.line_start) {
                        u.line_start = false;
                        continue;
                    }
                    u.emitRaw(out);
                },
                .raw => u.emitRaw(out),
                .drop => |d| {
                    if (u.dropped_run + d.n > dropped_max) {
                        // Too many in a row: this one is a line break in the view.
                        out.view('\n', u.start, u.endOf(d.n), false);
                        u.dropped = false;
                        u.dropped_run = 0;
                    } else {
                        u.dropped = true;
                        u.dropped_run += d.n;
                    }
                    u.shift(d.n);
                    u.line_start = d.newline;
                },
                .decoded => |d| {
                    for (d.bytes[0..d.n_bytes]) |b| out.view(b, u.start, u.endOf(d.used), true);
                    u.dropped = false;
                    u.dropped_run = 0;
                    u.shift(d.used);
                },
            }
        }
    }

    fn emitRaw(u: *Unescaper, out: anytype) void {
        out.view(u.buf[0], u.start, u.start + 1, u.dropped);
        u.dropped = false;
        u.dropped_run = 0;
        u.shift(1);
    }

    fn shift(u: *Unescaper, n: u8) void {
        const left = u.len - n;
        if (!u.spread) {
            std.mem.copyForwards(u8, u.buf[0..left], u.buf[n..u.len]);
            u.len = left;
            u.start += n;
            return;
        }
        const by: u8 = if (left > 0) u.off[n] else @intCast(u.span());
        if (left > 0 and u.gap[n]) u.dropped = true;
        for (0..left) |i| {
            u.buf[i] = u.buf[n + i];
            u.off[i] = u.off[n + i] - by;
            u.gap[i] = i > 0 and u.gap[n + i];
        }
        if (left == 0) {
            u.zeros = 0;
            u.spread = false;
        }
        u.len = left;
        u.start += by;
    }

    fn classify(u: *Unescaper) Step {
        const b = u.buf[0..u.len];
        if (u.line_start) {
            const word = "data:";
            const n = @min(b.len, word.len);
            if (std.mem.eql(u8, b[0..n], word[0..n])) {
                if (b.len < word.len + 1) return .more;
                return .{ .drop = .{ .n = if (b[word.len] == ' ') word.len + 1 else word.len, .newline = false } };
            }
            u.line_start = false;
        }
        const first = escape1(b, u.opts.lines, u.final, u.opts.nest);
        return if (u.opts.nest) readAgain(b, first, u.opts.left, u.final) else first;
    }

    /// A second reader's reading of the escape at the start of `b`, which one reader reads as
    /// `first`. `final`: no byte comes after `b`. An escape whose byte starts another escape (`%`,
    /// `\`, `&`: a URL inside JSON, JSON inside JSON or a URL, a reference inside either) is read
    /// once more with the bytes of the view after it. With `left`, so is such a byte written as it
    /// is, before an escape. Never a third time.
    fn readAgain(b: []const u8, first: Step, left: bool, final: bool) Step {
        const head: u8, const head_used: u8 = switch (first) {
            .decoded => |d| if (d.n_bytes == 1) .{ d.bytes[0], d.used } else return first,
            .raw => if (left) .{ b[0], 1 } else return first,
            .more, .drop => return first,
        };
        if (!startsEscape(head)) return first;
        // The view after the escape, byte by byte, with where each byte ends in `b`.
        var tmp: [buf_len]u8 = undefined;
        var ends: [buf_len]u8 = undefined;
        tmp[0] = head;
        ends[0] = head_used;
        var n: usize = 1;
        var pos: usize = head_used;
        var short = false;
        fill: while (n < tmp.len) {
            if (pos == b.len) {
                short = !final;
                break;
            }
            switch (escape1(b[pos..], false, final, true)) {
                .more => {
                    short = true;
                    break;
                },
                .raw => {
                    tmp[n] = b[pos];
                    pos += 1;
                    ends[n] = @intCast(pos);
                    n += 1;
                },
                .decoded => |e| {
                    if (n + e.n_bytes > tmp.len) break :fill;
                    pos += e.used;
                    for (e.bytes[0..e.n_bytes]) |x| {
                        tmp[n] = x;
                        ends[n] = @intCast(pos);
                        n += 1;
                    }
                },
                // A line break ends what a second reader takes as one escape.
                .drop => break,
            }
            // Enough is gathered once the second escape no longer waits for more.
            switch (escape1(tmp[0..n], false, false, true)) {
                .more => {},
                .raw, .drop, .decoded => break,
            }
        }
        // As many bytes as one escape is read from, and not the end of it.
        if (n == tmp.len) short = true;
        const inner = escape1(tmp[0..n], false, !short, true);
        switch (inner) {
            .decoded => |e| {
                if (e.used < 2) return first;
                // The second escape must end where a byte of the first view ends.
                if (e.used < n and ends[e.used] == ends[e.used - 1]) return first;
                return .{ .decoded = .{ .bytes = e.bytes, .n_bytes = e.n_bytes, .used = ends[e.used - 1] } };
            },
            // More text may finish it, and `b` has room for it.
            .more => return if (short and b.len < buf_len) .more else first,
            else => return first,
        }
    }

    /// Whether this reader, of another view of the same text, goes on as `other` does.
    pub fn goesOnAs(u: *const Unescaper, other: *const Unescaper) bool {
        return u.start == other.start and u.zeros == other.zeros and u.spread == other.spread and
            u.dropped == other.dropped and u.dropped_run == other.dropped_run and u.line_start == other.line_start and
            std.mem.eql(u8, u.buf[0..u.len], other.buf[0..other.len]) and
            (!u.spread or std.mem.eql(u8, u.off[0..u.len], other.off[0..other.len]));
    }

    /// Whether an escape may start with `b`.
    pub fn startsEscape(b: u8) bool {
        return b == '%' or b == '\\' or b == '&';
    }

    /// Whether a second reader may read the escape at `text[at]` as the first one does not
    /// (`readAgain`): one the first leaves, or that it decodes to the start of another. What is
    /// past the end of `text` could be anything.
    fn nestsAt(text: []const u8, at: usize) bool {
        const next = if (at + 1 < text.len) text[at + 1] else return true;
        if (startsEscape(next)) return true;
        return switch (text[at]) {
            // `%25`, `%26` and `%5C`, or a digit as it is before one in an escape.
            '%' => next == '2' or next == '5' or at + 2 >= text.len or startsEscape(text[at + 2]),
            '\\' => next == 'x' or next == 'u',
            '&' => next == '#' or next == 'a' or next == 'A' or next == 'p' or next == 'b',
            else => false,
        };
    }

    /// Whether an escape of `text` may have its first byte written as it is, and another escape in
    /// the bytes after it (`Options.left`). An escape cut by the end of `text` is not told of: it is
    /// pending in the view (`pendingLeft`).
    pub fn mayBeLeft(text: []const u8) bool {
        return anyStart(text, isLeftAt);
    }

    /// `mayBeLeft`, of an escape that `held` is the start of, which the view holds, and `text` goes on
    /// with.
    fn pendingLeft(held: []const u8, text: []const u8) bool {
        var joined: [2 * buf_len]u8 = undefined;
        const n = @min(text.len, joined.len - held.len);
        @memcpy(joined[0..held.len], held);
        @memcpy(joined[held.len..][0..n], text[0..n]);
        return mayBeLeft(joined[0 .. held.len + n]);
    }

    /// Whether `is` holds for a place of `text` where an escape may start.
    fn anyStart(text: []const u8, comptime is: fn ([]const u8, usize) bool) bool {
        var i: usize = 0;
        while (nextStart(text, i, false)) |at| : (i = at + 1) {
            if (is(text, at)) return true;
        }
        return false;
    }

    /// The next place of `text` from `from` on where an escape may start, or, with `lines`, a line
    /// ends.
    fn nextStart(text: []const u8, from: usize, comptime lines: bool) ?usize {
        const V = @Vector(16, u8);
        var i = from;
        while (i + 16 <= text.len) : (i += 16) {
            const v: V = text[i..][0..16].*;
            var hits: u16 = @bitCast((v == @as(V, @splat('%'))) | (v == @as(V, @splat('\\'))) | (v == @as(V, @splat('&'))));
            if (lines) hits |= @bitCast((v == @as(V, @splat('\r'))) | (v == @as(V, @splat('\n'))));
            if (hits != 0) return i + @ctz(hits);
        }
        while (i < text.len) : (i += 1) {
            if (startsEscape(text[i]) or (lines and (text[i] == '\r' or text[i] == '\n'))) return i;
        }
        return null;
    }

    fn isLeftAt(text: []const u8, at: usize) bool {
        const next = if (at + 1 < text.len) text[at + 1] else return false;
        // How many characters of the escape may stand before the one that is written as another.
        const own: usize = switch (text[at]) {
            '\\' => switch (next) {
                '%', '&' => return true,
                'u', 'x' => 5,
                // An escape already, two backslashes too, or none.
                else => return false,
            },
            '%' => 1,
            else => 12,
        };
        var seen: usize = 0;
        for (text[at + 1 ..]) |b| {
            if (startsEscape(b)) return seen > 0 or b != '\\' or text[at] != '\\';
            if (seen == own or !(std.ascii.isAlphanumeric(b) or b == '#' or b == '{')) return false;
            seen += 1;
        }
        return false;
    }

    /// One escape at the start of `b`, as a single reader reads it. With `twice`, for the view of a
    /// second reader, `%25XX` is read in one go. A single reader makes `%XX` of it: a value with a
    /// `%` and two digits in it is whole there and in no other view.
    fn escape1(b: []const u8, lines: bool, final: bool, twice: bool) Step {
        switch (b[0]) {
            // Text in UTF-16 or UTF-32 holds ASCII as its byte and zeros: dropped, the view reads
            // it as a reader told its charset does. No text a person writes holds a zero byte.
            0 => return .{ .drop = .{ .n = 1, .newline = false } },
            '\r', '\n' => if (lines) return .{ .drop = .{ .n = 1, .newline = b[0] == '\n' } },
            '%' => {
                if (b.len < 3) return .more;
                const v = hexByte(b[1], b[2]) orelse return .raw;
                if (twice and v == 0x25) {
                    if (b.len < 5) return .more;
                    if (hexByte(b[3], b[4])) |w| return decoded1(w, 5);
                }
                return decoded1(v, 3);
            },
            '\\' => {
                if (b.len < 2) return .more;
                switch (b[1]) {
                    '/', '\\', '"', '\'' => return decoded1(b[1], 2),
                    'b' => return decoded1(0x08, 2),
                    'f' => return decoded1(0x0c, 2),
                    't' => return decoded1('\t', 2),
                    'n', 'r' => {
                        if (lines) return .{ .drop = .{ .n = 2, .newline = b[1] == 'n' } };
                        return decoded1(if (b[1] == 'n') '\n' else '\r', 2);
                    },
                    'x' => {
                        if (b.len < 4) return .more;
                        return decoded1(hexByte(b[2], b[3]) orelse return .raw, 4);
                    },
                    'u' => {
                        // JavaScript's `\u{1F600}`: one to six digits between braces.
                        if (b.len < 3) return .more;
                        if (b[2] == '{') {
                            // Any number of zeros before the digits, as JavaScript reads it, as
                            // far as one escape is held (`buf_len`); then at most six digits.
                            var cp: u32 = 0;
                            var digits: usize = 0;
                            var k: usize = 3;
                            while (k < b.len) : (k += 1) {
                                if (b[k] == '}') {
                                    if (k == 3 or cp > 0x10FFFF) return .raw;
                                    const point: u21 = @intCast(cp);
                                    const used: u8 = @intCast(k + 1);
                                    if ((point == '\n' or point == '\r') and lines) return .{ .drop = .{ .n = used, .newline = point == '\n' } };
                                    return utf8(point, used) orelse .raw;
                                }
                                const d = std.fmt.charToDigit(b[k], 16) catch return .raw;
                                if (digits > 0 or d != 0) digits += 1;
                                if (digits > 6) return .raw;
                                cp = cp * 16 + d;
                            }
                            return if (k + 1 > buf_len) .raw else .more;
                        }
                        if (b.len < 6) return .more;
                        const hi = hexByte(b[2], b[3]) orelse return .raw;
                        const lo = hexByte(b[4], b[5]) orelse return .raw;
                        const cp: u21 = (@as(u21, hi) << 8) | lo;
                        if ((cp == '\n' or cp == '\r') and lines) return .{ .drop = .{ .n = 6, .newline = cp == '\n' } };
                        if (cp >= 0xD800 and cp <= 0xDBFF) return highHalf(b, cp, final);
                        // A low half with no high half before it is no character.
                        if (cp >= 0xDC00 and cp <= 0xDFFF) return utf8(0xFFFD, 6) orelse .raw;
                        return utf8(cp, 6) orelse .raw;
                    },
                    else => return .raw,
                }
            },
            '&' => return reference(b, final),
            else => {},
        }
        return .raw;
    }

    /// A high half written as `\uXXXX` at the start of `b`: with a low half written the same way
    /// right after it, one character past U+FFFF, as a reader of JSON reads the pair; alone,
    /// U+FFFD, as the tokenizer of `json.zig` reads it. `final`: no byte comes after `b`.
    fn highHalf(b: []const u8, high: u21, final: bool) Step {
        const alone = utf8(0xFFFD, 6) orelse .raw;
        const rest = b[6..];
        // The bytes that are there must still be the start of `\uXXXX`.
        if (rest.len > 0 and rest[0] != '\\') return alone;
        if (rest.len > 1 and rest[1] != 'u') return alone;
        for (rest[@min(rest.len, 2)..@min(rest.len, 6)]) |c| {
            _ = std.fmt.charToDigit(c, 16) catch return alone;
        }
        if (rest.len < 6) return if (final) alone else .more;
        const hi = hexByte(rest[2], rest[3]) orelse return alone;
        const lo = hexByte(rest[4], rest[5]) orelse return alone;
        const low: u21 = (@as(u21, hi) << 8) | lo;
        if (low < 0xDC00 or low > 0xDFFF) return alone;
        const cp: u21 = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
        return utf8(cp, 12) orelse .raw;
    }

    /// The HTML standard's names (13.5) for ASCII punctuation, and the five XML ones.
    const named = [_]struct { []const u8, u8 }{
        .{ "amp", '&' },      .{ "quot", '"' },   .{ "apos", '\'' },  .{ "lt", '<' },     .{ "gt", '>' },
        .{ "AMP", '&' },      .{ "QUOT", '"' },   .{ "LT", '<' },     .{ "GT", '>' },     .{ "sol", '/' },
        .{ "plus", '+' },     .{ "equals", '=' }, .{ "num", '#' },    .{ "percnt", '%' }, .{ "bsol", '\\' },
        .{ "lowbar", '_' },   .{ "period", '.' }, .{ "colon", ':' },  .{ "comma", ',' },  .{ "excl", '!' },
        .{ "quest", '?' },    .{ "commat", '@' }, .{ "dollar", '$' }, .{ "ast", '*' },    .{ "midast", '*' },
        .{ "lpar", '(' },     .{ "rpar", ')' },   .{ "lsqb", '[' },   .{ "lbrack", '[' }, .{ "rsqb", ']' },
        .{ "rbrack", ']' },   .{ "lcub", '{' },   .{ "lbrace", '{' }, .{ "rcub", '}' },   .{ "rbrace", '}' },
        .{ "verbar", '|' },   .{ "vert", '|' },   .{ "Hat", '^' },    .{ "grave", '`' },  .{ "semi", ';' },
        .{ "UnderBar", '_' }, .{ "Tab", '\t' },
    };

    /// A character reference, as the HTML standard's tokenizer reads one in text: a numeric one
    /// has any number of digits, zeros first included, and its `;` may be left out; a named one
    /// ends with its `;`.
    fn reference(b: []const u8, final: bool) Step {
        if (b.len < 2) return if (final) .raw else .more;
        if (b[1] == '#') {
            if (b.len < 3) return if (final) .raw else .more;
            const is_hex = b[2] == 'x' or b[2] == 'X';
            const base: u32 = if (is_hex) 16 else 10;
            const first: usize = if (is_hex) 3 else 2;
            var j = first;
            var cp: u32 = 0;
            while (j < b.len) : (j += 1) {
                const d = std.fmt.charToDigit(b[j], @intCast(base)) catch break;
                cp = @min(cp * base + d, 0x110000);
            }
            // The digits may go on in bytes not here yet; a reference longer than the view reads
            // is taken as it is.
            if (j == b.len and !final) return if (b.len < buf_len) .more else .raw;
            if (j == first) return .raw;
            var used = j;
            if (used < b.len and b[used] == ';') used += 1;
            const c: u21 = if (cp == 0 or cp > 0x10FFFF) 0xFFFD else @intCast(cp);
            return utf8(c, @intCast(used)) orelse .raw;
        }
        // A name is letters and digits, at most 8 of them, then `;`. Letters that start no name
        // of the table are no reference: known at once, so text with `&` in it is not held.
        var j: usize = 1;
        while (j < b.len and j < 10 and std.ascii.isAlphanumeric(b[j])) j += 1;
        if (!startsName(b[1..j])) return .raw;
        if (j == b.len) return if (!final and b.len < 10) .more else .raw;
        if (b[j] != ';' or j == 1) return .raw;
        const name = b[1..j];
        for (named) |e| {
            if (std.mem.eql(u8, name, e[0])) return decoded1(e[1], @intCast(j + 1));
        }
        return .raw;
    }

    fn startsName(letters: []const u8) bool {
        for (named) |e| {
            if (std.mem.startsWith(u8, e[0], letters)) return true;
        }
        return false;
    }

    fn decoded1(byte: u8, used: u8) Step {
        return .{ .decoded = .{ .bytes = .{ byte, 0, 0, 0 }, .n_bytes = 1, .used = used } };
    }

    fn utf8(cp: u21, used: u8) ?Step {
        if (cp >= 0xD800 and cp <= 0xDFFF) return null;
        var bytes: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &bytes) catch return null;
        return .{ .decoded = .{ .bytes = bytes, .n_bytes = @intCast(n), .used = used } };
    }

    fn hexByte(a: u8, b: u8) ?u8 {
        const hi = std.fmt.charToDigit(a, 16) catch return null;
        const lo = std.fmt.charToDigit(b, 16) catch return null;
        return hi * 16 + lo;
    }
};

const testing = std.testing;

const Collect = struct {
    out: std.ArrayList(u8) = .empty,
    spans: std.ArrayList([2]u64) = .empty,
    failed: bool = false,
    pub fn view(c: *Collect, b: u8, from: u64, to: u64, _: bool) void {
        c.out.append(testing.allocator, b) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
        c.spans.append(testing.allocator, .{ from, to }) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
    fn deinit(c: *Collect) void {
        c.out.deinit(testing.allocator);
        c.spans.deinit(testing.allocator);
    }
};

fn viewOf(text: []const u8, piece: usize, c: *Collect) void {
    viewOfWith(.{ .nest = true }, text, piece, c);
}

fn viewOfWith(opts: Options, text: []const u8, piece: usize, c: *Collect) void {
    var u: Unescaper = .{ .opts = opts };
    var at: usize = 0;
    while (at < text.len) : (at += piece) u.feed(text[at..@min(text.len, at + piece)], c);
    u.finish(c);
}

test "an escape inside the view of another is read again, once, in pieces of any size" {
    const cases = [_]struct { []const u8, []const u8 }{
        // JSON in a URL, a URL in JSON, JSON in JSON, a URL three times, a reference in a URL.
        .{ "a%5C%2Fb %5Cu002Bc", "a/b +c" },
        .{ "a\\u00252Fb", "a/b" },
        .{ "a\\\\u002Bb \\\\/c \\\\\\\\d", "a+b /c \\d" },
        .{ "a%25252Fb", "a/b" },
        .{ "a&amp;#x2F;b %26%2347%3Bc", "a/b /c" },
        // `%25XX` is read in one go, so four percent-encodings come back in two reads.
        .{ "a%2525252Fb", "a/b" },
        // Not a third time.
        .{ "a\\\\\\\\/b", "a\\/b" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 2, 3, 7, 64 }) |piece| {
            var c: Collect = .{};
            defer c.deinit();
            viewOf(case[0], piece, &c);
            try testing.expectEqualStrings(case[1], c.out.items);
        }
    }
}

test "HTML references with zeros before their digits, without their ;, and by the standard's names" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "a&#x000000002F;b&#0000000043;c", "a/b+c" },
        .{ "a&#43b&#x2F;c&#61", "a+b/c=" },
        .{ "a&sol;b&plus;c&equals;d&lowbar;e&bsol;g", "a/b+c=d_e\\g" },
        .{ "&nosuch; &#; &#x; &", "&nosuch; &#; &#x; &" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 5, 64 }) |piece| {
            var c: Collect = .{};
            defer c.deinit();
            viewOf(case[0], piece, &c);
            try testing.expectEqualStrings(case[1], c.out.items);
        }
    }
}

test "a byte of the view names the bytes of text it came from, and never more than text_per_byte" {
    var c: Collect = .{};
    defer c.deinit();
    const text = "x%5Cu002By&#x" ++ "0000000000000000000000" ++ "2F;z";
    viewOf(text, 1, &c);
    try testing.expectEqualStrings("x+y/z", c.out.items);
    try testing.expectEqual([2]u64{ 1, 9 }, c.spans.items[1]);
    for (c.spans.items) |s| try testing.expect(s[1] - s[0] <= Unescaper.text_per_byte);
    // A reference longer than the view reads stays as it is.
    var long: Collect = .{};
    defer long.deinit();
    const zeros = "&#x" ++ "000000000000000000000000000000000000000000000000000000000000" ++ "2F;";
    viewOf(zeros, 3, &long);
    try testing.expectEqualStrings(zeros, long.out.items);
}

test "without nest the view is one reader's: a value with an escape's letters in it stays whole" {
    // A password `ab\ncd%2F` written in JSON. One reader reads it back as it is; a second reader
    // would turn its `\n` into a line break and its `%2F` into `/`. Both views are searched.
    const text = "{\"p\":\"ab\\\\ncd\\u00252F\"}";
    var one: Collect = .{};
    defer one.deinit();
    var u: Unescaper = .{ .opts = .{} };
    u.feed(text, &one);
    u.finish(&one);
    try testing.expect(std.mem.find(u8, one.out.items, "ab\\ncd%2F") != null);
    var two: Collect = .{};
    defer two.deinit();
    viewOf(text, 1, &two);
    try testing.expect(std.mem.find(u8, two.out.items, "ab\\ncd%2F") == null);
}

test "text in UTF-16 or UTF-32 reads as its ASCII in the view" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\xff\xfek\x00e\x00y\x00=\x00a\x00/\x00b\x00", "\xff\xfekey=a/b" },
        // An escape written in UTF-16 is read across the zero bytes between its characters.
        .{ "\x00k\x00e\x00y\x00%\x002\x00F", "key/" },
        .{ "\\\x00u\x000\x000\x002\x00f\x00;\x00", "/;" },
        // As it is when it is none, the zero bytes left out all the same.
        .{ "a\x00%\x00z\x00z\x00", "a%zz" },
        .{ "k\x00\x00\x00e\x00\x00\x00y\x00\x00\x00", "key" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 3, 64 }) |piece| {
            var c: Collect = .{};
            defer c.deinit();
            viewOfWith(.{ .nest = true, .zeros = .inside }, case[0], piece, &c);
            try testing.expectEqualStrings(case[1], c.out.items);
        }
    }
}

test "a \\u{...} escape exactly buf_len bytes long decodes, fed in pieces of any size" {
    // `\u{`, 42 zeros, `41`, `}`: 48 bytes, as many as one escape may be read from.
    const text = "\\u{" ++ "000000000000000000000000000000000000000000" ++ "41}";
    comptime std.debug.assert(text.len == Unescaper.buf_len);
    for ([_]usize{ 1, 2, 5, 47, 48 }) |piece| {
        var c: Collect = .{};
        defer c.deinit();
        viewOf("x" ++ text ++ "y", piece, &c);
        try testing.expectEqualStrings("xAy", c.out.items);
    }
    // One byte longer stays as it is.
    const long = "\\u{" ++ "0000000000000000000000000000000000000000000" ++ "41}";
    var c: Collect = .{};
    defer c.deinit();
    viewOf(long, 1, &c);
    try testing.expectEqualStrings(long, c.out.items);
}

test "a UTF-16 pair written as two escapes is one character, and a half alone is U+FFFD" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "a\\ud83d\\ude00b", "a\u{1F600}b" },
        .{ "a\\uD83D\\uDE00b", "a\u{1F600}b" },
        .{ "\\ud800\\udc00", "\u{10000}" },
        .{ "\\udbff\\udfff", "\u{10FFFF}" },
        // A half alone, or a high half followed by something that is no low half.
        .{ "a\\ud83db", "a\u{FFFD}b" },
        .{ "a\\ude00b", "a\u{FFFD}b" },
        .{ "\\ud83d\\u0041", "\u{FFFD}A" },
        .{ "\\ud83d\\ud83d\\ude00", "\u{FFFD}\u{1F600}" },
        .{ "\\ud83d\\n", "\u{FFFD}" },
        .{ "\\ud83d\\ude0", "\u{FFFD}\\ude0" },
        .{ "\\ud83d\\", "\u{FFFD}\\" },
        .{ "\\ud83d", "\u{FFFD}" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 2, 5, 7, 64 }) |piece| {
            var c: Collect = .{};
            defer c.deinit();
            viewOf(case[0], piece, &c);
            try testing.expect(!c.failed);
            try testing.expectEqualStrings(case[1], c.out.items);
            for (c.spans.items) |s| try testing.expect(s[1] - s[0] <= Unescaper.text_per_byte);
        }
    }
    // The four bytes of the character name the twelve bytes it was written in.
    var c: Collect = .{};
    defer c.deinit();
    viewOf("\\ud83d\\ude00", 3, &c);
    try testing.expectEqual([2]u64{ 0, 12 }, c.spans.items[0]);
    try testing.expectEqual([2]u64{ 0, 12 }, c.spans.items[3]);
}

// ---------------------------------------------------------------------------------------------
// The view as a fuzz target and a property: the same in any pieces and through either sink
// ---------------------------------------------------------------------------------------------

const ViewByte = struct { b: u8, from: u64, to: u64, escaped: bool };

/// A sink that takes the view byte by byte.
const Bytes = struct {
    out: std.ArrayList(ViewByte) = .empty,
    failed: bool = false,
    pub fn view(s: *Bytes, b: u8, from: u64, to: u64, esc: bool) void {
        s.out.append(testing.allocator, .{ .b = b, .from = from, .to = to, .escaped = esc }) catch |err| switch (err) {
            error.OutOfMemory => s.failed = true,
        };
    }
};

/// A sink that also takes runs, as the boundary's own sinks do.
const Runs = struct {
    out: std.ArrayList(ViewByte) = .empty,
    failed: bool = false,
    pub fn view(s: *Runs, b: u8, from: u64, to: u64, esc: bool) void {
        s.out.append(testing.allocator, .{ .b = b, .from = from, .to = to, .escaped = esc }) catch |err| switch (err) {
            error.OutOfMemory => s.failed = true,
        };
    }
    pub fn viewRun(s: *Runs, run: []const u8, from: u64, dropped: bool) void {
        for (run, 0..) |b, k| s.view(b, from + k, from + k + 1, dropped and k == 0);
    }
};

fn viewInPieces(comptime Sink: type, text: []const u8, opts: Options, rnd: ?std.Random) anyerror!std.ArrayList(ViewByte) {
    var sink: Sink = .{};
    var u: Unescaper = .{ .opts = opts };
    var at: usize = 0;
    while (at < text.len) {
        const n = if (rnd) |r| @min(text.len - at, 1 + r.uintLessThan(usize, 9)) else text.len;
        u.feed(text[at..][0..n], &sink);
        at += n;
    }
    u.finish(&sink);
    if (sink.failed) {
        sink.out.deinit(testing.allocator);
        return error.OutOfMemory;
    }
    return sink.out;
}

/// The views of `text` that a reader of the boundary reads: one reader's, a second reader's, and
/// the two of hex.
const view_options = [_]Options{
    .{},
    .{ .nest = true },
    .{ .hex = true },
    .{ .hex = true, .hex_odd = true },
};

fn checkView(text: []const u8, knob: u64) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    for (view_options) |opts| {
        var whole = try viewInPieces(Bytes, text, opts, null);
        defer whole.deinit(testing.allocator);
        var pieces = try viewInPieces(Runs, text, opts, prng.random());
        defer pieces.deinit(testing.allocator);
        try testing.expectEqualSlices(ViewByte, whole.items, pieces.items);
        // Each byte names text no longer than the bound, in order: the bytes of one escape
        // name the same text, and the next byte starts where they end.
        for (whole.items, 0..) |v, i| {
            try testing.expect(v.to > v.from and v.to - v.from <= Unescaper.text_per_byte);
            if (i > 0) {
                const p = whole.items[i - 1];
                try testing.expect((v.from == p.from and v.to == p.to) or v.from >= p.to);
            }
        }
    }
}

fn fuzzView(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const n = smith.sliceWithHash(&buf, 0x5101);
    var knob: [8]u8 = @splat(0);
    _ = smith.sliceWithHash(&knob, 0x5102);
    try checkView(buf[0..n], std.mem.readInt(u64, &knob, .little));
}

/// A corpus entry as `fuzzView` reads it: the bytes under test, then eight bytes of knob.
fn viewEntry(list: *std.ArrayList([]const u8), data: []const u8, knob: u64) error{OutOfMemory}!void {
    const out = try testing.allocator.alloc(u8, 4 + data.len + 4 + 8);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..][0..data.len], data);
    std.mem.writeInt(u32, out[4 + data.len ..][0..4], 8, .little);
    std.mem.writeInt(u64, out[8 + data.len ..][0..8], knob, .little);
    try list.append(testing.allocator, out);
}

const view_seeds = [_][]const u8{
    "a%5C%2Fb %5Cu002Bc a\\u00252Fb a%25252Fb a&amp;#x2F;b %26%2347%3Bc",
    "a&#x000000002F;b&#0000000043;c a&#43b&#x2F;c&#61 a&sol;b&plus;c&equals;d",
    "\xff\xfek\x00e\x00y\x00=\x00a\x00/\x00b\x00 data: x\r\ndata: y\n\\n\\r",
    "key=6b6579 6B6579 abc 0a1B2c3 zz 4 f \\u{41} \\u{000000000000000000000000000000000000000041}",
};

test "fuzz: the view of escaped text" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer {
        for (corpus.items) |e| testing.allocator.free(e);
        corpus.deinit(testing.allocator);
    }
    for (view_seeds, 0..) |seed, i| try viewEntry(&corpus, seed, 0x9E3779B97F4A7C15 *% @as(u64, i + 1));
    try testing.fuzz({}, fuzzView, .{ .corpus = corpus.items });
}

test "the view is the same in any pieces and through either sink, on random text of escapes" {
    // Bounded fuzzing of the view, kept as a test: every option the boundary reads with.
    const alphabet = "%%%\\\\\\&&&#;xXuU{}0123456789abcdefABCDEF/+=nrtd:a s\r\n\x00lgtamp";
    var prng = std.Random.DefaultPrng.init(20261202);
    const rnd = prng.random();
    var text: [240]u8 = undefined;
    for (0..2_000) |i| {
        const len = 1 + rnd.uintLessThan(usize, text.len);
        for (text[0..len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        try checkView(text[0..len], i);
    }
}

test "the view of hex reads each run two digits to a byte, from either digit, in any pieces" {
    const cases = [_]struct { Options, []const u8, []const u8 }{
        .{ .{ .hex = true }, "6b6579", "key" },
        .{ .{ .hex = true }, "6B6579 x", "key x" },
        // An odd run: from the first digit, its last digit stays as it is; from the second, its
        // first does.
        .{ .{ .hex = true }, "a6b65", "\xa6\xb6" ++ "5" },
        .{ .{ .hex = true, .hex_odd = true }, "a6b65", "a" ++ "ke" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 2, 3, 64 }) |piece| {
            var c: Collect = .{};
            defer c.deinit();
            var u: Unescaper = .{ .opts = case[0] };
            var at: usize = 0;
            while (at < case[1].len) : (at += piece) u.feed(case[1][at..@min(case[1].len, at + piece)], &c);
            u.finish(&c);
            try testing.expect(!c.failed);
            try testing.expectEqualStrings(case[2], c.out.items);
        }
    }
}
