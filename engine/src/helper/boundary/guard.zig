//! Watches a compressed reply for secret values as it passes (`secret-values`).
//!
//! The reply's bytes go on as the host sent them. The guard decodes a copy and searches it. A
//! compressed stream cannot be changed in the middle, so a value found in it is not replaced:
//! the reply is cut before the bytes that would give the value, and the record says so. To be
//! able to cut in time, the bytes of a piece are held until what they decode to is so far back
//! that no match can cover it: until enough came after it, whatever it says (`redact.zig`).
//!
//! A reply that cannot be searched is cut too: a coding that does not decode, or one that
//! unpacks past the limit.

const std = @import("std");
const decode = @import("decode.zig");
const redact = @import("redact.zig");
const zstd_blocks = @import("zstd_blocks.zig");
const escaped = @import("escaped.zig");
const unescape = @import("unescape.zig");

pub const Verdict = enum {
    /// The reply goes on: its first `Guard.cleared` bytes of content may be forwarded.
    forward,
    /// The reply must end here. Nothing past `Guard.cleared` is sent.
    cut,
};

pub const Cut = enum { none, value_found, not_decodable, too_large };

/// The detectors run over any compressed payload (HTTP replies and WebSocket messages): plain
/// decoded bytes, raw compressed bytes (for stored/metadata fields), the four decoded escape/hex
/// views, and those of text with zero bytes in it as it stands. Reusable across messages via
/// `reset`.
pub const SecretDetectors = struct {
    det: redact.Detector,
    raw: redact.Detector,
    esc: escaped.Detector,
    esc2: escaped.Detector,
    hex: escaped.Detector,
    hex_odd: escaped.Detector,
    wide: [escaped.wide_options.len]escaped.Detector,
    /// Whether a zero byte came: before one, `wide` finds nothing of its own, and is given nothing.
    wide_active: bool = false,
    /// The second reader's that reads an escape whose first byte is written as it is, and whether
    /// one may have come: before one, it is `esc2`.
    left: escaped.Detector,
    left_active: bool = false,

    pub fn init(gpa: std.mem.Allocator, set: *const redact.Set) error{OutOfMemory}!SecretDetectors {
        var det = try redact.Detector.init(gpa, set);
        errdefer det.deinit(gpa);
        var raw = try redact.Detector.init(gpa, set);
        errdefer raw.deinit(gpa);
        var esc = try escaped.Detector.init(gpa, set, .{});
        errdefer esc.deinit(gpa);
        var esc2 = try escaped.Detector.init(gpa, set, .{ .nest = true });
        errdefer esc2.deinit(gpa);
        var hex = try escaped.Detector.init(gpa, set, .{ .hex = true });
        errdefer hex.deinit(gpa);
        var hex_odd = try escaped.Detector.init(gpa, set, .{ .hex = true, .hex_odd = true });
        errdefer hex_odd.deinit(gpa);
        var apart = try escaped.Detector.init(gpa, set, escaped.wide_options[0]);
        errdefer apart.deinit(gpa);
        var as_is = try escaped.Detector.init(gpa, set, escaped.wide_options[1]);
        errdefer as_is.deinit(gpa);
        const left = try escaped.Detector.init(gpa, set, .{ .nest = true, .left = true });
        return .{ .det = det, .raw = raw, .esc = esc, .esc2 = esc2, .hex = hex, .hex_odd = hex_odd, .wide = .{ apart, as_is }, .left = left };
    }

    pub fn deinit(d: *SecretDetectors, gpa: std.mem.Allocator) void {
        d.raw.deinit(gpa);
        d.esc.deinit(gpa);
        d.esc2.deinit(gpa);
        d.hex.deinit(gpa);
        d.hex_odd.deinit(gpa);
        for (&d.wide) |*w| w.deinit(gpa);
        d.left.deinit(gpa);
        d.det.deinit(gpa);
        d.* = undefined;
    }

    pub fn reset(d: *SecretDetectors) void {
        d.det.reset();
        d.raw.reset();
        d.esc.reset();
        d.esc2.reset();
        d.hex.reset();
        d.hex_odd.reset();
        for (&d.wide) |*w| w.reset();
        d.wide_active = false;
        d.left.reset();
        d.left_active = false;
    }

    pub fn feedPlain(d: *SecretDetectors, bytes: []const u8) void {
        if (!d.wide_active and std.mem.findScalar(u8, bytes, 0) != null) {
            d.wide[0].follow(&d.esc);
            d.wide[1].followPlain(&d.det);
            d.wide_active = true;
        }
        if (d.wide_active) for (&d.wide) |*w| w.feed(bytes);
        if (!d.left_active and unescape.Unescaper.mayBeLeft(d.esc2.un.buf[0..d.esc2.un.len], bytes)) {
            d.left.follow(&d.esc2);
            d.left_active = true;
        }
        if (d.left_active) d.left.feed(bytes);
        d.det.feed(bytes);
        d.esc.feed(bytes);
        d.esc2.feed(bytes);
        d.hex.feed(bytes);
        d.hex_odd.feed(bytes);
    }

    pub fn feedRaw(d: *SecretDetectors, bytes: []const u8) void {
        d.raw.feed(bytes);
    }

    pub fn finish(d: *SecretDetectors) void {
        d.esc.finish();
        d.esc2.finish();
        d.hex.finish();
        d.hex_odd.finish();
        if (d.wide_active) for (&d.wide) |*w| w.finish();
        if (d.left_active) d.left.finish();
    }

    pub fn found(d: *const SecretDetectors) bool {
        if (d.wide_active) for (&d.wide) |*w| if (w.foundAny()) return true;
        if (d.left_active and d.left.foundAny()) return true;
        return d.det.found.count() > 0 or d.raw.found.count() > 0 or
            d.esc.foundAny() or d.esc2.foundAny() or d.hex.foundAny() or d.hex_odd.foundAny();
    }

    /// A place in what was given: how much came before it, and how long each view was then.
    pub const Place = struct { plain: u64, raw: u64, views: [view_count]u64 };
    const view_count = 7;

    /// The detectors of views, in the order of `Place.views`. One that found nothing of its own so
    /// far goes on from where the one named for it is.
    fn viewed(d: *const SecretDetectors) [view_count]*const escaped.Detector {
        return .{ &d.esc, &d.esc2, &d.hex, &d.hex_odd, &d.wide[0], &d.wide[1], &d.left };
    }

    fn isActive(d: *const SecretDetectors, view: usize) bool {
        return switch (view) {
            4, 5 => d.wide_active,
            6 => d.left_active,
            else => true,
        };
    }

    /// Where what was given so far ends.
    pub fn place(d: *const SecretDetectors) Place {
        var p: Place = .{ .plain = d.det.m.total, .raw = d.raw.m.total, .views = undefined };
        for (&p.views, d.viewed(), 0..) |*at, v, i| at.* = if (d.isActive(i)) v.det.m.total else switch (i) {
            4 => d.esc.det.m.total,
            5 => d.det.m.total,
            else => d.esc2.det.m.total,
        };
        return p;
    }

    /// Whether no match that is not found yet covers a byte before `p`. It depends on how much
    /// came since and never on what: whatever a value starts with looks as anything else.
    pub fn isPast(d: *const SecretDetectors, p: *const Place) bool {
        if (d.det.m.holdFrom() < p.plain or d.raw.m.holdFrom() < p.raw) return false;
        for (d.viewed(), p.views, 0..) |v, at, i| {
            if (d.isActive(i) and !v.isPast(p.plain, at)) return false;
        }
        return true;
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
    /// Whether the reply is a stream of events: where one ends, what waits goes on after
    /// `redact.end_wait_ms` when nothing follows it.
    events: bool = false,
    /// Whether an event ended in the piece being decoded, and the last bytes before it.
    event_ended: bool = false,
    end: [4]u8 = @splat(0),

    /// A piece of the content that waits: where it ends, there and in what it decodes to, and when
    /// it goes on whatever comes.
    const Piece = struct { end: u64, place: SecretDetectors.Place, due: ?i64 };

    /// Past so many, a piece waits as one with the piece before it.
    const pieces_max = 32;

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
        g.event_ended = false;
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
        var goes_on: ?i64 = if (g.event_ended) now + redact.end_wait_ms else null;
        if (g.n_pieces == pieces_max) {
            g.n_pieces -= 1;
            goes_on = goes_on orelse g.pieces[g.n_pieces].due;
        }
        g.pieces[g.n_pieces] = .{ .end = g.total, .place = g.detectors.place(), .due = goes_on };
        g.n_pieces += 1;
        var n: usize = 0;
        while (n < g.n_pieces and g.detectors.isPast(&g.pieces[n].place)) n += 1;
        g.clear(n);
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
        return for (g.pieces[0..g.n_pieces]) |p| {
            if (p.due) |at| break at;
        } else null;
    }

    /// Lets go of what waits to the end of the last event that is due at `now`. The search goes on
    /// over it: a value that ends in what comes next still cuts the reply.
    pub fn letGo(g: *Guard, now: i64) void {
        var n = g.n_pieces;
        while (n > 0) : (n -= 1) {
            if (g.pieces[n - 1].due) |at| if (at <= now) return g.clear(n);
        }
    }

    fn Tee(comptime Sink: type) type {
        return struct {
            g: *Guard,
            sink: Sink,
            pub fn plain(t: *@This(), bytes: []const u8) void {
                t.g.detectors.feedPlain(bytes);
                if (t.g.events and redact.eventEnd(&t.g.end, bytes) != null) t.g.event_ended = true;
                const end = &t.g.end;
                const n = @min(bytes.len, end.len);
                std.mem.copyForwards(u8, end[0 .. end.len - n], end[n..]);
                @memcpy(end[end.len - n ..], bytes[bytes.len - n ..]);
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
