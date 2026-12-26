//! Watches a compressed reply for secret values as it passes (`secret-values`).
//!
//! The reply's bytes go on as the host sent them. The guard decodes a copy and searches it. A
//! compressed stream cannot be changed in the middle, so a value found in it is not replaced:
//! the reply is cut before the bytes that would give the value, and the record says so. To be
//! able to cut in time, the bytes of a piece are held until what they decode to is so far back
//! that no match can cover it: until enough came after it, whatever it says (`redact.zig`). A piece
//! that nothing follows goes on after `redact.end_wait_ms`: a line or an event is of use to a
//! program before its host sends the next one.
//!
//! A reply that cannot be searched is cut too: a coding that does not decode, or one that
//! unpacks past the limit.

const std = @import("std");
const decode = @import("decode.zig");
const redact = @import("redact.zig");
const zstd_blocks = @import("zstd_blocks.zig");
const escaped = @import("escaped.zig");
const unescape = @import("unescape.zig");
const wide = @import("wide.zig");

pub const Verdict = enum {
    /// The reply goes on: its first `Guard.cleared` bytes of content may be forwarded.
    forward,
    /// The reply must end here. Nothing past `Guard.cleared` is sent.
    cut,
};

pub const Cut = enum { none, value_found, not_decodable, too_large };

/// Searches one byte stream for secret values in plain/base64, escaped (`escaped.zig`), hex, and
/// UTF-16/UTF-32 (`wide.zig`) forms, without changing the stream. Used both for decoded plaintext
/// and for raw wire bytes of compressed replies and compressed WebSocket messages.
pub const StreamDetectors = struct {
    det: redact.Detector,
    esc: escaped.Detector,
    esc2: escaped.Detector,
    hex: escaped.Detector,
    hex_odd: escaped.Detector,
    /// Those of text in UTF-16 or UTF-32, given only where the text holds some.
    wide: [escaped.wide_options.len]escaped.Detector,
    finder: wide.Finder,
    /// Where the last such stretch starts, how many there were, and how long the first of their views
    /// was when it began.
    wide_from: u64 = 0,
    stretches: u64 = 0,
    begun: u64 = 0,
    /// The second reader's that reads an escape whose first byte is written as it is too.
    left: escaped.Detector,
    /// How many of `esc2` and `left` are given the text now (`unescape.Turns`), and whether those of
    /// `wide` past the first are. How often each was given it again: it then goes on from where the
    /// first is.
    level: u8 = 0,
    wide_level: u8 = 0,
    turns: [3]u64 = @splat(0),

    /// Initializes `d` in place to avoid putting the ~30 KiB detector bundle on a worker thread stack.
    pub fn initInPlace(d: *StreamDetectors, gpa: std.mem.Allocator, set: *const redact.Set) error{OutOfMemory}!void {
        d.det = try redact.Detector.init(gpa, set);
        errdefer d.det.deinit(gpa);
        d.esc = try escaped.Detector.init(gpa, set, .{});
        errdefer d.esc.deinit(gpa);
        d.esc2 = try escaped.Detector.init(gpa, set, .{ .nest = true });
        errdefer d.esc2.deinit(gpa);
        d.hex = try escaped.Detector.init(gpa, set, .{ .hex = true });
        errdefer d.hex.deinit(gpa);
        d.hex_odd = try escaped.Detector.init(gpa, set, .{ .hex = true, .hex_odd = true });
        errdefer d.hex_odd.deinit(gpa);
        var n: usize = 0;
        errdefer for (d.wide[0..n]) |*w| w.deinit(gpa);
        for (&d.wide, escaped.wide_options) |*w, opts| {
            w.* = try escaped.Detector.init(gpa, set, opts);
            n += 1;
        }
        d.left = try escaped.Detector.init(gpa, set, .{ .nest = true, .left = true });
        d.finder = .{ .min = set.w };
        d.wide_from = 0;
        d.stretches = 0;
        d.begun = 0;
        d.level = 0;
        d.wide_level = 0;
        d.turns = @splat(0);
    }

    pub fn create(gpa: std.mem.Allocator, set: *const redact.Set) error{OutOfMemory}!*StreamDetectors {
        const d = try gpa.create(StreamDetectors);
        errdefer gpa.destroy(d);
        try d.initInPlace(gpa, set);
        return d;
    }

    pub fn destroy(d: *StreamDetectors, gpa: std.mem.Allocator) void {
        d.deinit(gpa);
        gpa.destroy(d);
    }

    pub fn deinit(d: *StreamDetectors, gpa: std.mem.Allocator) void {
        d.esc.deinit(gpa);
        d.esc2.deinit(gpa);
        d.hex.deinit(gpa);
        d.hex_odd.deinit(gpa);
        for (&d.wide) |*w| w.deinit(gpa);
        d.finder.wipe();
        d.left.deinit(gpa);
        d.det.deinit(gpa);
        d.* = undefined;
    }

    pub fn reset(d: *StreamDetectors) void {
        d.det.reset();
        d.esc.reset();
        d.esc2.reset();
        d.hex.reset();
        d.hex_odd.reset();
        for (&d.wide) |*w| w.reset();
        d.finder.wipe();
        d.finder = .{ .min = d.finder.min };
        d.wide_from = 0;
        d.stretches = 0;
        d.begun = 0;
        d.left.reset();
        d.level = 0;
        d.wide_level = 0;
        d.turns = @splat(0);
    }

    pub fn feed(d: *StreamDetectors, bytes: []const u8) void {
        d.det.feed(bytes);
        unescape.Turns.side_by_side.feed(Readers{ .d = d, .set = &.{ &d.esc, &d.esc2, &d.left }, .at = &d.level, .turns = d.turns[0..2] }, bytes);
        d.finder.feed(bytes, d);
        d.hex.feed(bytes);
        d.hex_odd.feed(bytes);
    }

    /// The detectors that share a text, for `unescape.Turns`.
    const Readers = struct {
        d: *StreamDetectors,
        /// With four, the last three are given it together.
        set: []const *escaped.Detector,
        at: *u8,
        turns: []u64,

        pub fn level(f: Readers) u8 {
            return f.at.*;
        }
        fn count(f: Readers, up_to: u8) usize {
            return if (f.areFour() and up_to > 0) 4 else 1 + @as(usize, up_to);
        }
        fn areFour(f: Readers) bool {
            return f.set.len == 4;
        }
        pub fn held(f: Readers) []const u8 {
            const un = &f.set[f.count(f.at.*) - 1].un;
            return un.buf[0..un.len];
        }
        pub fn raise(f: Readers, to: u8) void {
            const from = f.count(f.at.*);
            for (from..f.count(to)) |i| f.set[i].follow(f.set[from - 1]);
            for (f.turns[f.at.*..to]) |*n| n.* += 1;
            f.at.* = to;
        }
        pub fn give(f: Readers, bytes: []const u8) void {
            for (f.set[0..f.count(f.at.*)]) |v| v.feed(bytes);
        }
        pub fn settle(f: Readers) void {
            if (f.areFour()) {
                for (f.set[1..]) |v| if (!v.goesOnAs(f.set[0])) return;
                f.at.* = 0;
                return;
            }
            while (f.at.* > 0 and f.set[f.at.*].goesOnAs(f.set[f.at.* - 1])) f.at.* -= 1;
        }
    };

    // What the finder calls.

    pub fn wideFrom(d: *StreamDetectors, at: u64) void {
        d.wide_from = at;
        d.stretches += 1;
        d.wide_level = 0;
        d.wide[0].startAt(at);
        d.begun = d.wide[0].det.m.total;
    }

    pub fn wideText(d: *StreamDetectors, bytes: []const u8) void {
        unescape.Turns.wide.feed(Readers{ .d = d, .set = &.{ &d.wide[0], &d.wide[1], &d.wide[2], &d.wide[3] }, .at = &d.wide_level, .turns = d.turns[2..3] }, bytes);
    }

    pub fn wideEnd(d: *StreamDetectors) void {
        for (&d.wide, 0..) |*w, i| if (i == 0 or d.wide_level > 0) w.finish();
    }

    pub fn finish(d: *StreamDetectors) void {
        d.esc.finish();
        if (d.level > 0) d.esc2.finish();
        if (d.level > 1) d.left.finish();
        d.hex.finish();
        d.hex_odd.finish();
        if (d.finder.isIn()) d.wideEnd();
    }

    pub fn found(d: *const StreamDetectors) bool {
        for (&d.wide) |*w| if (w.foundAny()) return true;
        if (d.left.foundAny()) return true;
        return d.det.found.count() > 0 or
            d.esc.foundAny() or d.esc2.foundAny() or d.hex.foundAny() or d.hex_odd.foundAny();
    }

    /// A place in what was given: how much came before it, how long each view was then, and how often
    /// each had started again.
    pub const Place = struct {
        total: u64,
        side: [3]u64,
        hex: [2]u64,
        wide: [escaped.wide_options.len]u64,
        turns: [3]u64,
        stretches: u64,
    };

    /// Where what was given so far ends.
    pub fn place(d: *const StreamDetectors) Place {
        var p: Place = .{
            .total = d.det.m.total,
            .side = .{ d.esc.det.m.total, d.esc2.det.m.total, d.left.det.m.total },
            .hex = .{ d.hex.det.m.total, d.hex_odd.det.m.total },
            .wide = undefined,
            .turns = d.turns,
            .stretches = d.stretches,
        };
        for (&p.wide, &d.wide) |*at, *w| at.* = w.det.m.total;
        // One that is given nothing now is as the first when it is again.
        for (p.turns[0..2], 0..) |*n, i| if (d.level <= i) {
            n.* = never;
        };
        if (d.wide_level == 0) p.turns[2] = never;
        return p;
    }

    const never = std.math.maxInt(u64);

    /// Whether no match that is not found yet covers a byte before `p`. It depends on how much
    /// came since and never on what: whatever a value starts with looks as anything else.
    pub fn isPast(d: *const StreamDetectors, p: *const Place) bool {
        if (d.det.m.holdFrom() < p.total) return false;
        if (!d.hex.isPast(p.total, p.hex[0]) or !d.hex_odd.isPast(p.total, p.hex[1])) return false;
        // A view that started again since goes on from the one before it, and counts as it did.
        var at = p.side[0];
        if (!d.esc.isPast(p.total, at)) return false;
        for ([_]*const escaped.Detector{ &d.esc2, &d.left }, p.side[1..], 0..) |v, own, i| {
            if (d.level <= i) break;
            if (p.turns[i] == d.turns[i]) at = own;
            if (!v.isPast(p.total, at)) return false;
        }
        if (!d.finder.isIn() or p.total <= d.wide_from) return true;
        // A stretch is told of late: how long its view was at a place already past is not known then,
        // but it was no longer than its text.
        const known = p.stretches == d.stretches;
        const first = if (known) p.wide[0] else d.begun + (p.total - d.wide_from);
        for (&d.wide, p.wide, 0..) |*w, own, i| {
            if (i > 0 and d.wide_level == 0) break;
            if (!w.isPast(p.total, if (i > 0 and known and p.turns[2] == d.turns[2]) own else first)) return false;
        }
        return true;
    }
};

/// The searches of a compressed reply, none of which changes it: of what it decodes to (`plain`),
/// and of its bytes as they came (`raw`, for what the decoder steps over such as zstd skippable
/// frames, gzip FEXTRA/FCOMMENT/FNAME, or brotli metadata blocks), each running the full plain,
/// escaped, hex, and UTF-16/UTF-32 detector suite. Used again for another by `reset`.
pub const SecretDetectors = struct {
    plain: *StreamDetectors,
    raw: *StreamDetectors,

    pub fn init(gpa: std.mem.Allocator, set: *const redact.Set) error{OutOfMemory}!SecretDetectors {
        const plain = try StreamDetectors.create(gpa, set);
        errdefer plain.destroy(gpa);
        const raw = try StreamDetectors.create(gpa, set);
        return .{ .plain = plain, .raw = raw };
    }

    pub fn deinit(d: *SecretDetectors, gpa: std.mem.Allocator) void {
        d.raw.destroy(gpa);
        d.plain.destroy(gpa);
        d.* = undefined;
    }

    pub fn reset(d: *SecretDetectors) void {
        d.plain.reset();
        d.raw.reset();
    }

    pub fn feedPlain(d: *SecretDetectors, bytes: []const u8) void {
        d.plain.feed(bytes);
    }

    pub fn feedRaw(d: *SecretDetectors, bytes: []const u8) void {
        d.raw.feed(bytes);
    }

    pub fn finish(d: *SecretDetectors) void {
        d.plain.finish();
        d.raw.finish();
    }

    pub fn found(d: *const SecretDetectors) bool {
        return d.plain.found() or d.raw.found();
    }

    pub const Place = struct {
        plain: StreamDetectors.Place,
        raw: StreamDetectors.Place,
    };

    pub fn place(d: *const SecretDetectors) Place {
        return .{
            .plain = d.plain.place(),
            .raw = d.raw.place(),
        };
    }

    pub fn isPast(d: *const SecretDetectors, p: *const Place) bool {
        return d.plain.isPast(&p.plain) and d.raw.isPast(&p.raw);
    }
};

pub const Guard = struct {
    dec: decode.Decoder,
    detectors: SecretDetectors,
    scratch: []u8,
    cut: Cut = .none,
    /// How many bytes of content came, and how many of them may be forwarded.
    total: u64 = 0,
    cleared: u64 = 0,
    /// The pieces that wait, in order.
    pieces: [pieces_max]Piece = undefined,
    n_pieces: usize = 0,

    /// A piece of the content that waits: where it ends, there and in what it decodes to, and when
    /// it goes on whatever comes, `redact.end_wait_ms` after it came.
    const Piece = struct { end: u64, place: SecretDetectors.Place, due: i64 };

    /// Past so many, two that go on at the same time wait as one. There always are two: those not
    /// due yet are due at one of the next `redact.end_wait_ms` milliseconds.
    const pieces_max = 32;
    comptime {
        std.debug.assert(pieces_max > redact.end_wait_ms + 1);
    }

    pub const scratch_len = 64 * 1024;

    pub fn init(gpa: std.mem.Allocator, set: *const redact.Set, coding: decode.Coding, limit: u64) (decode.Error || error{OutOfMemory})!Guard {
        var dec = try decode.Decoder.init(coding, limit);
        errdefer dec.deinit();
        var detectors = try SecretDetectors.init(gpa, set);
        errdefer detectors.deinit(gpa);
        const scratch = try gpa.alloc(u8, scratch_len);
        return .{ .dec = dec, .detectors = detectors, .scratch = scratch };
    }

    pub fn deinit(g: *Guard, gpa: std.mem.Allocator) void {
        // The decoded copy may hold a value.
        std.crypto.secureZero(u8, g.scratch);
        gpa.free(g.scratch);
        g.detectors.deinit(gpa);
        g.dec.deinit();
        g.* = undefined;
    }

    /// Whether the reply is cut, for whatever reason.
    pub fn isCut(g: *const Guard) bool {
        return switch (g.cut) {
            .none => false,
            else => true,
        };
    }

    /// Takes the next bytes of the reply's content, as the host sent them at `now`. What they
    /// decode to goes to `sink.plain(bytes)`, for whoever reads the reply's content.
    pub fn content(g: *Guard, bytes: []const u8, now: i64, sink: anytype) void {
        if (g.isCut()) return;
        var tee: Tee(@TypeOf(sink)) = .{ .g = g, .sink = sink };
        g.dec.feed(bytes, g.scratch, &tee) catch |err| {
            g.cut = switch (err) {
                error.TooLarge => .too_large,
                error.BadCoding, error.OutOfMemory => .not_decodable,
            };
            return;
        };
        g.detectors.feedRaw(bytes);
        if (g.detectors.found()) {
            g.cut = .value_found;
            return;
        }
        g.total += bytes.len;
        if (g.n_pieces == pieces_max) g.joinTwo(now);
        g.pieces[g.n_pieces] = .{ .end = g.total, .place = g.detectors.place(), .due = now + redact.end_wait_ms };
        g.n_pieces += 1;
        var n: usize = 0;
        while (n < g.n_pieces and g.detectors.isPast(&g.pieces[n].place)) n += 1;
        g.clear(n);
    }

    /// Makes one piece of the last two that go on at the same time, those due at `now` or before
    /// counted as such.
    fn joinTwo(g: *Guard, now: i64) void {
        var i: usize = g.n_pieces - 1;
        while (i > 1 and @max(g.pieces[i - 1].due, now) != @max(g.pieces[i].due, now)) i -= 1;
        std.mem.copyForwards(Piece, g.pieces[i - 1 .. g.n_pieces - 1], g.pieces[i..g.n_pieces]);
        g.n_pieces -= 1;
    }

    /// The first `n` pieces that wait go on.
    fn clear(g: *Guard, n: usize) void {
        if (n == 0) return;
        g.cleared = g.pieces[n - 1].end;
        std.mem.copyForwards(Piece, g.pieces[0 .. g.n_pieces - n], g.pieces[n..g.n_pieces]);
        g.n_pieces -= n;
    }

    /// When `letGo` has something to let go of.
    pub fn due(g: *const Guard) ?i64 {
        return if (g.n_pieces > 0) g.pieces[0].due else null;
    }

    /// Lets go of the pieces that are due at `now`. The search goes on over them: a value that ends
    /// in what comes next still cuts the reply.
    pub fn letGo(g: *Guard, now: i64) void {
        var n: usize = 0;
        while (n < g.n_pieces and g.pieces[n].due <= now) n += 1;
        g.clear(n);
    }

    fn Tee(comptime Sink: type) type {
        return struct {
            g: *Guard,
            sink: Sink,
            pub fn plain(t: *@This(), bytes: []const u8) void {
                t.g.detectors.feedPlain(bytes);
                t.sink.plain(bytes);
            }
        };
    }

    pub fn verdict(g: *const Guard) Verdict {
        return if (g.isCut()) .cut else .forward;
    }

    /// The reply's content ended. What was held goes on, unless the reply is cut. A coded stream
    /// that stops before its end is cut: its last bytes were taken by the decoder and never
    /// decoded, so they were never searched (a zstd block cut short gives nothing, and its
    /// literals may hold a value as it is).
    pub fn finish(g: *Guard) Verdict {
        if (!g.isCut()) {
            const FlushSink = struct {
                g: *Guard,
                pub fn plain(s: *@This(), bytes: []const u8) void {
                    s.g.detectors.feedPlain(bytes);
                }
            };
            var flush_sink: FlushSink = .{ .g = g };
            g.dec.finish(g.scratch, &flush_sink) catch |err| {
                g.cut = switch (err) {
                    error.TooLarge => .too_large,
                    error.BadCoding, error.OutOfMemory => .not_decodable,
                };
            };
        }
        if (!g.isCut()) {
            g.detectors.finish();
            if (g.detectors.found()) g.cut = .value_found;
        }
        if (!g.isCut() and !g.dec.atEnd()) g.cut = .not_decodable;
        if (!g.isCut()) g.clear(g.n_pieces);
        return g.verdict();
    }
};

/// The boundary's loop for a compressed reply that streams: the bytes of the body as they came,
/// framing and content, held until what they decode to was searched, and forwarded up to where
/// the guard and the coding's own framing allow.
pub const Relay = struct {
    g: Guard,
    /// zstd decodes a compressed block only once all of it came: the content after the end of
    /// the last whole block waits.
    walker: ?zstd_blocks.Walker,
    /// The wire bytes not forwarded yet, framing and content, in order.
    held: std.ArrayList(u8) = .empty,
    /// Where each held run of content starts, in the wire and in the content.
    marks: std.ArrayList(Mark) = .empty,
    /// Wire offset of `held[0]`, and how much content was taken in all.
    wire_base: u64 = 0,
    content_total: u64 = 0,
    held_max: usize,

    const Mark = struct { wire_at: u64, content_at: u64, len: u64 };

    pub const Decision = union(enum) {
        /// The first `n` held bytes may go now.
        send: usize,
        cut: Cut,
        held_too_much,
    };

    pub fn init(gpa: std.mem.Allocator, set: *const redact.Set, coding: decode.Coding, limit: u64, held_max: usize) (decode.Error || error{OutOfMemory})!Relay {
        return .{ .g = try Guard.init(gpa, set, coding, limit), .walker = switch (coding) {
            .zstd => .{},
            else => null,
        }, .held_max = held_max };
    }

    pub fn deinit(r: *Relay, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, r.held.items);
        r.held.deinit(gpa);
        r.marks.deinit(gpa);
        r.g.deinit(gpa);
    }

    /// Takes the next bytes of the body as the host sent them at `now`. Content goes to the guard, and
    /// what it decodes to to `sink.plain`.
    pub fn take(r: *Relay, gpa: std.mem.Allocator, bytes: []const u8, is_content: bool, now: i64, sink: anytype) error{OutOfMemory}!void {
        if (bytes.len == 0) return;
        if (is_content) {
            r.g.content(bytes, now, sink);
            if (r.walker) |*w| w.feed(bytes);
            const wire_at = r.wire_base + r.held.items.len;
            const last: ?*Mark = if (r.marks.items.len > 0) &r.marks.items[r.marks.items.len - 1] else null;
            const joins = if (last) |m| m.wire_at + m.len == wire_at else false;
            if (last) |m| {
                if (joins) m.len += bytes.len;
            }
            if (!joins) try r.marks.append(gpa, .{ .wire_at = wire_at, .content_at = r.content_total, .len = bytes.len });
            r.content_total += bytes.len;
        }
        try r.held.appendSlice(gpa, bytes);
    }

    /// What may go now. `body_done`: the body ended, and nothing more comes.
    pub fn decide(r: *Relay, body_done: bool) Decision {
        const v = if (body_done) r.g.finish() else r.g.verdict();
        switch (v) {
            .cut => return .{ .cut = r.g.cut },
            .forward => {},
        }
        var upto = r.g.cleared;
        if (r.walker) |w| {
            if (body_done) {
                // The decoder said the stream ended; the frame's own framing must say the same.
                if (!w.atFrameStart()) {
                    r.g.cut = .not_decodable;
                    return .{ .cut = .not_decodable };
                }
            } else {
                upto = @min(upto, w.settled);
            }
        }
        // The wire up to the first content byte past `upto`: framing after the last content that
        // may go goes with it.
        var wire_end = r.wire_base + r.held.items.len;
        for (r.marks.items) |m| {
            if (m.content_at + m.len <= upto) continue;
            wire_end = if (upto <= m.content_at) m.wire_at else m.wire_at + (upto - m.content_at);
            break;
        }
        const n: usize = @intCast(wire_end - r.wire_base);
        if (n == 0 and r.held.items.len > r.held_max) return .held_too_much;
        return .{ .send = n };
    }

    /// The first `n` held bytes were forwarded.
    pub fn sent(r: *Relay, n: usize) void {
        if (n == 0) return;
        std.crypto.secureZero(u8, r.held.items[0..n]);
        r.held.replaceRangeAssumeCapacity(0, n, &.{});
        r.wire_base += n;
        var drop: usize = 0;
        for (r.marks.items) |*m| {
            if (m.wire_at + m.len <= r.wire_base) {
                drop += 1;
                continue;
            }
            if (m.wire_at < r.wire_base) {
                const k = r.wire_base - m.wire_at;
                m.wire_at += k;
                m.content_at += k;
                m.len -= k;
            }
            break;
        }
        if (drop > 0) r.marks.replaceRangeAssumeCapacity(0, drop, &.{});
    }

    pub fn heldBytes(r: *const Relay) []const u8 {
        return r.held.items;
    }
};

const testing = std.testing;
const stored = @import("stored.zig");
const match = @import("match.zig");

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

/// Sends `coded` through a guard in pieces. Returns how many of its bytes were forwarded, and
/// whether the reply was cut.
fn through(set: *const redact.Set, coding: decode.Coding, coded: []const u8, rnd: std.Random, max_piece: usize) !struct { forwarded: usize, cut: Cut } {
    var g = try Guard.init(testing.allocator, set, coding, 1 << 30);
    defer g.deinit(testing.allocator);
    var sink: Null = .{};
    var forwarded: usize = 0;
    var at: usize = 0;
    while (at < coded.len) {
        const n = @min(coded.len - at, 1 + rnd.uintLessThan(usize, max_piece));
        g.content(coded[at..][0..n], 0, &sink);
        at += n;
        switch (g.verdict()) {
            .forward => forwarded = @intCast(g.cleared),
            .cut => return .{ .forwarded = forwarded, .cut = g.cut },
        }
    }
    switch (g.finish()) {
        .forward => forwarded = @intCast(g.cleared),
        .cut => {},
    }
    return .{ .forwarded = forwarded, .cut = g.cut };
}

test "a reply with no value passes whole; one with a value is cut before the value's bytes" {
    const gpa = testing.allocator;
    const value = "sk-ant-" ++ "api03-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP";
    const mask_: [value.len]u8 = @splat('*');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var prng = std.Random.DefaultPrng.init(111);
    const rnd = prng.random();
    const clean = "{\"ok\":true,\"items\":[1,2,3],\"note\":\"nothing to see\"}\n";
    const before = "{\"account\":{\"id\":7,\"key\":\"";
    const dirty = before ++ value ++ "\"}}\n";
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try redact.Set.init(gpa, &secrets, .{ .mode = mode });
        defer set.deinit(gpa);
        inline for (.{ decode.Coding.gzip, decode.Coding.deflate, decode.Coding.zstd, decode.Coding.br }) |coding| {
            const clean_coded = try stored.encode(gpa, coding, clean);
            defer gpa.free(clean_coded);
            const dirty_coded = try stored.encode(gpa, coding, dirty);
            defer gpa.free(dirty_coded);
            // Stored codings keep the bytes as they are, so where the value starts is known.
            const value_at = std.mem.find(u8, dirty_coded, value).?;
            for (0..200) |_| {
                const ok = try through(&set, coding, clean_coded, rnd, 20);
                try testing.expectEqual(Cut.none, ok.cut);
                try testing.expectEqual(clean_coded.len, ok.forwarded);

                const bad = try through(&set, coding, dirty_coded, rnd, 20);
                try testing.expectEqual(Cut.value_found, bad.cut);
                // Nothing of the value went out: not even its first byte.
                try testing.expect(bad.forwarded <= value_at);
            }
        }
    }
}

test "a reply that is not what its coding says, or unpacks past the limit, is cut" {
    const gpa = testing.allocator;
    const value = "0123456789abcdefghijklmnopqrstuv";
    const mask_: [value.len]u8 = @splat('*');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try redact.Set.init(gpa, &secrets, .{});
    defer set.deinit(gpa);
    var sink: Null = .{};

    var g = try Guard.init(gpa, &set, .gzip, 1 << 20);
    g.content("this is not gzip", 0, &sink);
    try testing.expectEqual(Verdict.cut, g.verdict());
    try testing.expectEqual(Cut.not_decodable, g.cut);
    g.deinit(gpa);

    const big = try gpa.alloc(u8, 200_000);
    defer gpa.free(big);
    @memset(big, 'a');
    const coded = try stored.encode(gpa, .zstd, big);
    defer gpa.free(coded);
    g = try Guard.init(gpa, &set, .zstd, 100_000);
    g.content(coded, 0, &sink);
    try testing.expectEqual(Cut.too_large, g.cut);
    g.deinit(gpa);
}

test "a piece of a compressed reply goes on when its time is over, and no sooner unless enough came after it" {
    const gpa = testing.allocator;
    const value = "VAL-k-0123456789abcdef";
    const mask_: [value.len]u8 = @splat('*');
    var set = try redact.Set.init(gpa, &.{.{ .value = value, .mask = &mask_ }}, .{});
    defer set.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(0x20);
    const rnd = prng.random();
    var sink: Null = .{};
    // How many pieces come in a millisecond at most: with the largest, more wait than are told apart.
    for ([_]usize{ 1, 3, 40 }) |most| {
        var g = try Guard.init(gpa, &set, .deflate, 1 << 20);
        defer g.deinit(gpa);
        g.content("\x78\x01", 0, &sink);
        // Where each piece ends, there and in what it decodes to, and when it came.
        const Sent = struct { end: u64, plain: u64, at: i64 };
        var sent: std.ArrayList(Sent) = .empty;
        defer sent.deinit(gpa);
        var plain: u64 = 0;
        for (1..400) |ms| {
            const now: i64 = @intCast(ms);
            for (0..rnd.uintAtMost(usize, most)) |_| {
                // A block as it is, of one character or of none.
                const piece: []const u8 = if (rnd.uintLessThan(u8, 8) == 0) "\x00\x01\x00\xfe\xff0" else "\x00\x00\x00\xff\xff";
                plain += piece.len - 5;
                g.content(piece, now, &sink);
                try sent.append(gpa, .{ .end = g.total, .plain = plain, .at = now });
            }
            g.letGo(now);
            try testing.expectEqual(Verdict.forward, g.verdict());
            for (sent.items) |p| {
                if (p.at + redact.end_wait_ms <= now) try testing.expect(g.cleared >= p.end);
                // Before the first character there is nothing a value could be part of.
                if (p.plain > 0 and p.at + redact.end_wait_ms > now and plain - p.plain < 11) try testing.expect(g.cleared < p.end);
            }
        }
    }
}
