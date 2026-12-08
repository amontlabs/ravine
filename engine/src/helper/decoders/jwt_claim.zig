//! Reads a JSON Web Token (`<header>.<payload>.<signature>`, compact serialization) as it
//! arrives, and gives its header's and its payload's claims, decoded, as the events of one JSON
//! document (`json.Event`): `{"header":{…},"payload":{…}}`. A reading map follows them with the
//! walker it follows JSON with, and reads `payload.iss` as it reads any other path.
//!
//! The token is read as strictly as the boundary reads a ChatGPT sign-in's access token
//! (`helper/adapters/decoders_adapter.zig`), so that no two readers take it apart: exactly three
//! segments, none empty; each of canonical base64url, with only `A-Z a-z 0-9 - _`, no padding, a
//! length that ends no byte in the middle of a character, and the bits past the last byte zero;
//! a header and a payload of valid UTF-8 that are each one JSON object. Anything else fails
//! closed: `Malformed` for the token's shape, the JSON tokenizer's errors for the JSON in it, and
//! `TooLong` for a part longer than this reader takes. The signature is checked for its shape
//! only, never against a key: reading a claim is not trusting it.
//!
//! Nothing is allocated: each character is decoded as it comes, and the decoded bytes go
//! straight to the JSON tokenizer, through a buffer of fixed size.

const std = @import("std");
const json = @import("json.zig");

pub const Error = json.Error || error{
    /// Not a token of the compact serialization, in canonical base64url, with a header and a
    /// payload that are each one JSON object of valid UTF-8.
    Malformed,
    /// A header, a payload or a signature longer than this reader takes.
    TooLong,
};

/// The most bytes a decoded header holds.
pub const header_max = 8 << 10;
/// The most bytes a decoded payload holds.
pub const payload_max = 64 << 10;
/// The most characters of a signature: one of RSA's with an 8192-bit key is 1366.
pub const signature_max = 2048;

const Segment = enum { header, payload, signature, done, failed };

/// Valid UTF-8, one byte at a time: the continuation bytes still due, and the range of the next.
const Utf8 = struct {
    need: u2 = 0,
    lo: u8 = 0x80,
    hi: u8 = 0xbf,

    fn step(u: *Utf8, b: u8) bool {
        if (u.need == 0) {
            switch (b) {
                0x00...0x7f => {},
                0xc2...0xdf => u.begin(1, 0x80, 0xbf),
                0xe0 => u.begin(2, 0xa0, 0xbf),
                0xe1...0xec, 0xee...0xef => u.begin(2, 0x80, 0xbf),
                0xed => u.begin(2, 0x80, 0x9f),
                0xf0 => u.begin(3, 0x90, 0xbf),
                0xf1...0xf3 => u.begin(3, 0x80, 0xbf),
                0xf4 => u.begin(3, 0x80, 0x8f),
                else => return false,
            }
            return true;
        }
        if (b < u.lo or b > u.hi) return false;
        u.need -= 1;
        u.lo = 0x80;
        u.hi = 0xbf;
        return true;
    }

    fn begin(u: *Utf8, need: u2, lo: u8, hi: u8) void {
        u.need = need;
        u.lo = lo;
        u.hi = hi;
    }
};

fn b64Value(c: u8) ?u6 {
    return switch (c) {
        'A'...'Z' => @intCast(c - 'A'),
        'a'...'z' => @intCast(c - 'a' + 26),
        '0'...'9' => @intCast(c - '0' + 52),
        '-' => 62,
        '_' => 63,
        else => null,
    };
}

/// Passes the events of the header's or the payload's JSON on, one level down, and holds the
/// part to one object nested no deeper than the walker under it reads.
fn Inner(comptime Sink: type) type {
    return struct {
        sink: Sink,
        depth: u16,
        first: bool,
        failure: ?Error,

        pub fn event(f: *@This(), ev: json.Event) void {
            if (f.failure != null) return;
            if (f.first) {
                f.first = false;
                switch (ev) {
                    .object_begin => {},
                    .object_end, .array_begin, .array_end, .key, .string, .number, .true, .false, .null => {
                        f.failure = error.Malformed;
                        return;
                    },
                }
            }
            switch (ev) {
                .object_begin, .array_begin => {
                    // The document this one goes into holds it one level down.
                    if (f.depth + 1 >= json.depth_max) {
                        f.failure = error.TooDeep;
                        return;
                    }
                    f.depth += 1;
                },
                .object_end, .array_end => f.depth -= 1,
                .key, .string, .number, .true, .false, .null => {},
            }
            f.sink.event(ev);
        }
    };
}

pub const Reader = struct {
    segment: Segment = .header,
    opened: bool = false,
    /// Characters of the segment under way, and the quantum being decoded.
    chars: u32 = 0,
    quantum: u24 = 0,
    in_quantum: u2 = 0,
    /// Decoded bytes of the part under way.
    decoded: u32 = 0,
    utf8: Utf8 = .{},
    tok: json.Tokenizer = .{},
    depth: u16 = 0,
    first: bool = true,
    /// Decoded bytes waiting for the tokenizer.
    buf: [96]u8 = undefined,
    buf_len: u8 = 0,
    /// UTF-16 halves found alone in the header and the payload, each read as U+FFFD.
    lone_halves: u32 = 0,
    failure: Error = error.Malformed,

    const Self = @This();

    fn fail(r: *Self, err: Error) Error {
        r.segment = .failed;
        r.failure = err;
        return err;
    }

    /// Fails at a byte, once every byte decoded before it was given: what the walker sees before
    /// a failure is then the same however the token was cut.
    fn failAt(r: *Self, err: Error, sink: anytype) Error {
        try r.drain(sink);
        return r.fail(err);
    }

    pub fn loneHalves(r: *const Self) u32 {
        return r.lone_halves +| r.tok.lone_halves;
    }

    fn partMax(r: *const Self) u32 {
        return switch (r.segment) {
            .header => header_max,
            else => payload_max,
        };
    }

    /// Gives the decoded bytes waiting to the tokenizer.
    fn drain(r: *Self, sink: anytype) Error!void {
        if (r.buf_len == 0) return;
        const n = r.buf_len;
        r.buf_len = 0;
        var inner: Inner(@TypeOf(sink)) = .{ .sink = sink, .depth = r.depth, .first = r.first, .failure = null };
        // A part that is no object, or too deep, fails at an event before any byte the
        // tokenizer refuses after it in the same bytes: the first failure is the one given, as
        // it is when the bytes come one by one.
        r.tok.feed(r.buf[0..n], &inner) catch |err| return r.fail(inner.failure orelse err);
        r.depth = inner.depth;
        r.first = inner.first;
        if (inner.failure) |err| return r.fail(err);
    }

    fn byte(r: *Self, b: u8, sink: anytype) Error!void {
        if (!r.utf8.step(b)) return r.failAt(error.Malformed, sink);
        r.decoded += 1;
        if (r.decoded > r.partMax()) return r.failAt(error.TooLong, sink);
        if (r.buf_len == r.buf.len) try r.drain(sink);
        r.buf[r.buf_len] = b;
        r.buf_len += 1;
    }

    /// The bytes a segment's last quantum holds, in their order.
    const Tail = struct { bytes: [2]u8 = .{ 0, 0 }, n: u2 = 0 };

    /// Ends a segment's base64url: canonical, and not empty.
    fn segmentEnds(r: *Self) Error!Tail {
        if (r.chars == 0) return r.fail(error.Malformed);
        const q = r.quantum;
        const out: Tail = switch (r.in_quantum) {
            0 => .{},
            1 => return r.fail(error.Malformed),
            // Twelve bits: one byte, and the low four of the last character zero.
            2 => if (q & 0x0f != 0) return r.fail(error.Malformed) else .{ .bytes = .{ @intCast(q >> 4), 0 }, .n = 1 },
            // Eighteen bits: two bytes, and the low two zero.
            3 => if (q & 0x03 != 0) return r.fail(error.Malformed) else .{ .bytes = .{ @intCast((q >> 10) & 0xff), @intCast((q >> 2) & 0xff) }, .n = 2 },
        };
        r.chars = 0;
        r.quantum = 0;
        r.in_quantum = 0;
        return out;
    }

    /// The header or the payload ended: its JSON must be whole, and its UTF-8 too.
    fn partEnds(r: *Self, sink: anytype) Error!void {
        try r.drain(sink);
        const tail = try r.segmentEnds();
        for (tail.bytes[0..tail.n]) |b| try r.byte(b, sink);
        try r.drain(sink);
        if (r.utf8.need != 0) return r.fail(error.Malformed);
        var inner: Inner(@TypeOf(sink)) = .{ .sink = sink, .depth = r.depth, .first = r.first, .failure = null };
        r.tok.finish(&inner) catch |err| return r.fail(inner.failure orelse err);
        if (inner.failure) |err| return r.fail(err);
        r.lone_halves +|= r.tok.lone_halves;
        r.tok = .{};
        r.depth = 0;
        r.first = true;
        r.decoded = 0;
        r.utf8 = .{};
    }

    /// Reads the next bytes of the token. `sink` has `event(json.Event)`.
    pub fn feed(r: *Self, bytes: []const u8, sink: anytype) Error!void {
        for (bytes) |c| {
            switch (r.segment) {
                .failed => return r.failure,
                .done => return r.fail(error.Malformed),
                .header, .payload => {
                    if (!r.opened) {
                        r.opened = true;
                        sink.event(.object_begin);
                        sink.event(.{ .key = .{ .bytes = "header", .last = true } });
                    }
                    if (c == '.') {
                        try r.partEnds(sink);
                        switch (r.segment) {
                            .header => {
                                sink.event(.{ .key = .{ .bytes = "payload", .last = true } });
                                r.segment = .payload;
                            },
                            .payload, .signature, .done, .failed => r.segment = .signature,
                        }
                        continue;
                    }
                    const v = b64Value(c) orelse return r.failAt(error.Malformed, sink);
                    r.chars +|= 1;
                    r.quantum = (r.quantum << 6) | v;
                    r.in_quantum +%= 1;
                    if (r.in_quantum == 0) {
                        const q = r.quantum;
                        r.quantum = 0;
                        try r.byte(@intCast(q >> 16), sink);
                        try r.byte(@intCast((q >> 8) & 0xff), sink);
                        try r.byte(@intCast(q & 0xff), sink);
                    }
                },
                .signature => {
                    const v = b64Value(c) orelse return r.fail(error.Malformed);
                    r.chars +|= 1;
                    if (r.chars > signature_max) return r.fail(error.TooLong);
                    r.quantum = (r.quantum << 6) | v;
                    r.in_quantum +%= 1;
                    if (r.in_quantum == 0) r.quantum = 0;
                },
            }
        }
        switch (r.segment) {
            .header, .payload => try r.drain(sink),
            .signature, .done, .failed => {},
        }
    }

    /// The token ended.
    pub fn finish(r: *Self, sink: anytype) Error!void {
        switch (r.segment) {
            .failed => return r.failure,
            .done => return,
            .header, .payload => return r.failAt(error.Malformed, sink),
            .signature => {
                _ = try r.segmentEnds();
                sink.event(.object_end);
                r.segment = .done;
            },
        }
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const events = @import("events.zig");
const b64 = std.base64.url_safe_no_pad.Encoder;

/// A token of `header` and `payload`, with a signature of `sig` written as it is.
fn token(buf: []u8, header: []const u8, payload: []const u8, sig: []const u8) []const u8 {
    const h = b64.encode(buf, header);
    buf[h.len] = '.';
    const p = b64.encode(buf[h.len + 1 ..], payload);
    const at = h.len + 1 + p.len;
    buf[at] = '.';
    @memcpy(buf[at + 1 ..][0..sig.len], sig);
    return buf[0 .. at + 1 + sig.len];
}

fn readAll(bytes: []const u8, size: usize, log: *events.Log) Error!void {
    var r: Reader = .{};
    try events.feedIn(&r, bytes, size, log);
    try r.finish(log);
}

test "a token's header and payload read as one document, the same in pieces of any size" {
    var buf: [512]u8 = undefined;
    const t = token(&buf, "{\"alg\":\"RS256\",\"kid\":\"k1\"}", "{\"iss\":\"https://auth.example\",\"sub\":\"user-1\",\"aud\":[\"api\",\"web\"],\"exp\":1767225600}", "c2lnbmF0dXJl");
    const want = "{\"header\":{\"alg\":\"RS256\",\"kid\":\"k1\"},\"payload\":{\"iss\":\"https://auth.example\",\"sub\":\"user-1\",\"aud\":[\"api\",\"web\"],\"exp\":1767225600}}";
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 7 }) |size| {
        var log: events.Log = .{};
        defer log.deinit();
        try readAll(t, size, &log);
        try testing.expectEqualStrings(want, log.text());
    }
    for (0..16) |seed| {
        var log: events.Log = .{};
        defer log.deinit();
        var r: Reader = .{};
        try events.feedRandom(&r, t, seed, &log);
        try r.finish(&log);
        try testing.expectEqualStrings(want, log.text());
    }
}

test "every length of a payload decodes, its last quantum included" {
    var buf: [512]u8 = undefined;
    var payload: [64]u8 = undefined;
    for (0..20) |n| {
        const p = std.fmt.bufPrint(&payload, "{{\"s\":\"{s}\"}}", .{"abcdefghijklmnopqrstuvwxyz"[0..n]}) catch unreachable;
        const t = token(&buf, "{}", p, "AA");
        var log: events.Log = .{};
        defer log.deinit();
        try readAll(t, 1, &log);
        var want: [128]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{{\"header\":{{}},\"payload\":{s}}}", .{p}), log.text());
    }
}

test "a token that is not canonical, not three segments or not objects fails closed" {
    var buf: [512]u8 = undefined;
    const h = "eyJhbGciOiJIUzI1NiJ9"; // {"alg":"HS256"}
    const p = "eyJzdWIiOiJ1In0"; // {"sub":"u"}
    const Case = struct { []const u8, Error };
    const cases = [_]Case{
        .{ "", error.Malformed },
        .{ h, error.Malformed },
        .{ h ++ "." ++ p, error.Malformed },
        .{ h ++ "." ++ p ++ ".", error.Malformed },
        .{ h ++ "." ++ p ++ ".c2ln.x", error.Malformed },
        .{ "." ++ p ++ ".c2ln", error.Malformed },
        .{ h ++ "..c2ln", error.Malformed },
        .{ h ++ "=." ++ p ++ ".c2ln", error.Malformed },
        .{ h ++ "." ++ p ++ "=.c2ln", error.Malformed },
        .{ h ++ "." ++ p ++ ".c2l+", error.Malformed },
        .{ h ++ "." ++ p ++ ".c2l/", error.Malformed },
        .{ h ++ " ." ++ p ++ ".c2ln", error.Malformed },
        .{ h ++ "." ++ p ++ ".c2ln\n", error.Malformed },
        // The payload `{"sub":"u"}` with its last character's two unused bits set.
        .{ h ++ "." ++ "eyJzdWIiOiJ1In1" ++ ".c2ln", error.Malformed },
        // A signature whose last character's unused bits are set.
        .{ h ++ "." ++ p ++ ".c2lnb", error.Malformed },
        .{ h ++ "." ++ p ++ ".c2lnbm", error.Malformed },
        // One character alone in a last quantum writes no whole byte.
        .{ h ++ "A." ++ p ++ ".c2ln", error.Malformed },
        // `[1]` and `"x"` are no object.
        .{ token(buf[0..128], "[1]", "{}", "c2ln"), error.Malformed },
        .{ token(buf[128..256], "{}", "\"x\"", "c2ln"), error.Malformed },
        .{ token(buf[256..384], "{}", "{\"a\":", "c2ln"), error.Syntax },
        .{ token(buf[384..512], "{}", "{\"a\":1}{", "c2ln"), error.Syntax },
    };
    for (cases) |case| {
        for ([_]usize{ 0, 1 }) |size| {
            var log: events.Log = .{};
            defer log.deinit();
            try testing.expectError(case[1], readAll(case[0], size, &log));
        }
    }
}

test "a part that is no object fails as no object, whatever the tokenizer refuses after it" {
    // The header `":"s"}`: a string first, then a byte no JSON document takes. Found by the
    // fuzz target, which read it whole as `Syntax` and in pieces as `Malformed`.
    var buf: [256]u8 = undefined;
    const t = token(&buf, "\":\"s\"}", "{}", "c2ln");
    for ([_]usize{ 0, 1, 2, 3 }) |size| {
        var log: events.Log = .{};
        defer log.deinit();
        try testing.expectError(error.Malformed, readAll(t, size, &log));
    }
}

test "a payload that is not UTF-8 fails closed, and halves alone are counted" {
    var buf: [256]u8 = undefined;
    for ([_][]const u8{ "{\"a\":\"\xff\"}", "{\"a\":\"\xc0\xaf\"}", "{\"a\":\"\xed\xa0\x80\"}", "{\"a\":\"\xe2\x82\"}" }) |bad| {
        var log: events.Log = .{};
        defer log.deinit();
        try testing.expectError(error.Malformed, readAll(token(&buf, "{}", bad, "c2ln"), 0, &log));
    }
    var log: events.Log = .{};
    defer log.deinit();
    var r: Reader = .{};
    try r.feed(token(&buf, "{}", "{\"a\":\"\\ud800\"}", "c2ln"), &log);
    try r.finish(&log);
    try testing.expectEqual(@as(u32, 1), r.loneHalves());
}

test "a part past its bound, or nested past the walker, fails closed" {
    const gpa = testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try payload.appendSlice(gpa, "{\"a\":\"");
    try payload.appendNTimes(gpa, 'x', payload_max);
    try payload.appendSlice(gpa, "\"}");
    const enc = try gpa.alloc(u8, b64.calcSize(payload.items.len) + 64);
    defer gpa.free(enc);
    const t = token(enc, "{}", payload.items, "c2ln");
    var log: events.Log = .{};
    defer log.deinit();
    try testing.expectError(error.TooLong, readAll(t, 0, &log));

    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendNTimes(gpa, '[', json.depth_max - 2);
    try deep.appendNTimes(gpa, ']', json.depth_max - 2);
    var ok: std.ArrayList(u8) = .empty;
    defer ok.deinit(gpa);
    try ok.print(gpa, "{{\"a\":{s}}}", .{deep.items});
    const enc2 = try gpa.alloc(u8, b64.calcSize(ok.items.len) + 64);
    defer gpa.free(enc2);
    var log2: events.Log = .{};
    defer log2.deinit();
    try readAll(token(enc2, "{}", ok.items, "c2ln"), 0, &log2);

    try deep.insert(gpa, 0, '[');
    try deep.append(gpa, ']');
    ok.clearRetainingCapacity();
    try ok.print(gpa, "{{\"a\":{s}}}", .{deep.items});
    const enc3 = try gpa.alloc(u8, b64.calcSize(ok.items.len) + 64);
    defer gpa.free(enc3);
    var log3: events.Log = .{};
    defer log3.deinit();
    try testing.expectError(error.TooDeep, readAll(token(enc3, "{}", ok.items, "c2ln"), 0, &log3));
}
