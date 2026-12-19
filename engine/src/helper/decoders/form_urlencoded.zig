//! Reads a body of `application/x-www-form-urlencoded` (`key=value&key=value`), as the APIs of
//! Stripe or AWS's Query take it, as it arrives.
//!
//! What it reads comes out as the events of one JSON object (`json.Event`), each pair a key and a
//! string, so that a reading map follows it with the walker it follows JSON with:
//! `amount=2000&currency=usd` reads as `{"amount":"2000","currency":"usd"}`. A key written twice
//! is a key written twice in that object, which the walker tells and a slot takes as `unclear`.
//!
//! It decodes as the URL standard's parser does, and fails closed where that parser guesses:
//!
//! - `&` splits pairs, and an empty pair (`a=1&&b=2`, a leading or a trailing `&`) is no pair;
//! - the first `=` splits a pair's key from its value; a pair with no `=` has an empty value, and
//!   a later `=` belongs to the value;
//! - `+` is a space, and `%` with two hex digits is the byte they write;
//! - a `%` not followed by two hex digits, and a control byte or a space written as it is, fail
//!   with `Malformed`: the standard keeps the first as written and no client writes the others,
//!   so all are bytes two readers may take apart;
//! - a key that holds a control byte once decoded, or starts or ends with a space, fails with
//!   `Malformed`: a server that trims a key, or stops it at a NUL, reads `+amount` or
//!   `amount%00x` as `amount`, a key written twice that this reader would take as another.
//!
//! What a server makes of a key past decoding is its own and is not read here: PHP's `a[b]`
//! arrays and its `a.b` read as `a_b`, or Rails' nested keys, are keys as they are written.
//!
//! An empty body is the empty object. Nothing is allocated: a key or a value of any length passes
//! in pieces, decoded through a buffer of fixed size. A key longer than the walker keeps
//! (`walk.key_max`) is a key it names no fact by.

const std = @import("std");
const json = @import("json.zig");

pub const Error = error{
    /// A `%` with no two hex digits after it, a control byte or a space written as it is, or a
    /// key that holds a control byte, or starts or ends with a space, once decoded.
    Malformed,
};

const Part = enum { key, value };

pub const Reader = struct {
    part: Part = .key,
    /// A pair was begun: its key is under way, or was read.
    in_pair: bool = false,
    /// The object was opened.
    opened: bool = false,
    /// Hex digits of a `%` escape read so far, and the first one's value.
    escape: u2 = 0,
    high: u4 = 0,
    /// Decoded bytes waiting to be given as a piece.
    buf: [128]u8 = undefined,
    buf_len: u8 = 0,
    /// Decoded bytes of the key under way, and whether the last of them is a space.
    key_len: u32 = 0,
    key_space: bool = false,
    failed: bool = false,

    const Self = @This();

    /// Fails at a byte, once every byte decoded before it was given: what the walker sees before
    /// a failure is then the same however the body was cut.
    fn fail(r: *Self, sink: anytype) Error {
        if (r.buf_len > 0) r.flush(false, sink);
        r.failed = true;
        return error.Malformed;
    }

    fn emit(r: *const Self, bytes: []const u8, last: bool, sink: anytype) void {
        const p: json.Piece = .{ .bytes = bytes, .last = last };
        switch (r.part) {
            .key => sink.event(.{ .key = p }),
            .value => sink.event(.{ .string = p }),
        }
    }

    fn flush(r: *Self, last: bool, sink: anytype) void {
        const n = r.buf_len;
        r.buf_len = 0;
        r.emit(r.buf[0..n], last, sink);
    }

    fn push(r: *Self, b: u8, sink: anytype) Error!void {
        switch (r.part) {
            .key => {
                if (b < 0x20 or b == 0x7f or (b == ' ' and r.key_len == 0)) return r.fail(sink);
                r.key_len +|= 1;
                r.key_space = b == ' ';
            },
            .value => {},
        }
        if (r.buf_len == r.buf.len) r.flush(false, sink);
        r.buf[r.buf_len] = b;
        r.buf_len += 1;
    }

    fn pairBegins(r: *Self, sink: anytype) void {
        if (r.in_pair) return;
        if (!r.opened) {
            r.opened = true;
            sink.event(.object_begin);
        }
        r.in_pair = true;
        r.part = .key;
        r.key_len = 0;
        r.key_space = false;
    }

    /// The key under way ended: one that ends with a space fails.
    fn keyEnds(r: *Self, sink: anytype) Error!void {
        if (r.key_space) return r.fail(sink);
        r.flush(true, sink);
        r.part = .value;
    }

    fn pairEnds(r: *Self, sink: anytype) Error!void {
        if (!r.in_pair) return;
        switch (r.part) {
            .key => try r.keyEnds(sink),
            .value => {},
        }
        r.flush(true, sink);
        r.in_pair = false;
        r.part = .key;
    }

    fn isPlain(c: u8) bool {
        return c > 0x20 and c < 0x7f and c != '&' and c != '=' and c != '+' and c != '%';
    }

    /// Reads the next bytes of the body. `sink` has `event(json.Event)`.
    pub fn feed(r: *Self, bytes: []const u8, sink: anytype) Error!void {
        if (r.failed) return error.Malformed;
        var i: usize = 0;
        while (i < bytes.len) {
            if (r.escape == 0) {
                var j = i;
                while (j < bytes.len and isPlain(bytes[j])) j += 1;
                if (j > i) {
                    r.pairBegins(sink);
                    switch (r.part) {
                        .key => {
                            r.key_len +|= @intCast(@min(j - i, std.math.maxInt(u32)));
                            r.key_space = false;
                        },
                        .value => {},
                    }
                    var rem = bytes[i..j];
                    while (rem.len > 0) {
                        if (r.buf_len == 0 and rem.len > r.buf.len) {
                            r.emit(rem[0..r.buf.len], false, sink);
                            rem = rem[r.buf.len..];
                            continue;
                        }
                        if (r.buf_len == r.buf.len) r.flush(false, sink);
                        const n = @min(rem.len, r.buf.len - r.buf_len);
                        @memcpy(r.buf[r.buf_len..][0..n], rem[0..n]);
                        r.buf_len += @intCast(n);
                        rem = rem[n..];
                    }
                    i = j;
                    if (i == bytes.len) break;
                }
            }
            const c = bytes[i];
            i += 1;
            if (r.escape != 0) {
                const v = json.hexValue(c) orelse return r.fail(sink);
                if (r.escape == 1) {
                    r.high = v;
                    r.escape = 2;
                } else {
                    r.escape = 0;
                    try r.push((@as(u8, r.high) << 4) | v, sink);
                }
                continue;
            }
            if (c == '&') {
                try r.pairEnds(sink);
                continue;
            }
            if (c <= 0x20 or c == 0x7f) return r.fail(sink);
            r.pairBegins(sink);
            switch (c) {
                '=' => switch (r.part) {
                    .key => try r.keyEnds(sink),
                    .value => try r.push('=', sink),
                },
                '+' => try r.push(' ', sink),
                '%' => r.escape = 1,
                else => try r.push(c, sink),
            }
        }
        if (r.buf_len > 0) r.flush(false, sink);
    }

    /// The body ended.
    pub fn finish(r: *Self, sink: anytype) Error!void {
        if (r.failed) return error.Malformed;
        if (r.escape != 0) return r.fail(sink);
        try r.pairEnds(sink);
        if (!r.opened) {
            r.opened = true;
            sink.event(.object_begin);
        }
        sink.event(.object_end);
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const events = @import("events.zig");

fn readAll(bytes: []const u8, size: usize, log: *events.Log) Error!void {
    var r: Reader = .{};
    try events.feedIn(&r, bytes, size, log);
    try r.finish(log);
}

test "pairs read as one object, decoded, the same in pieces of any size" {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "amount=2000&currency=usd", "{\"amount\":\"2000\",\"currency\":\"usd\"}" },
        .{ "", "{}" },
        .{ "&&", "{}" },
        .{ "a=&b=1", "{\"a\":\"\",\"b\":\"1\"}" },
        .{ "&a=1&&b=2&", "{\"a\":\"1\",\"b\":\"2\"}" },
        .{ "flag&x=1", "{\"flag\":\"\",\"x\":\"1\"}" },
        .{ "=v", "{\"\":\"v\"}" },
        .{ "a=b=c", "{\"a\":\"b=c\"}" },
        .{ "q=hello+world%21&k%5B0%5D=%e2%82%AC", "{\"q\":\"hello world!\",\"k[0]\":\"\\u00e2\\u0082\\u00ac\"}" },
        .{ "Action=DescribeInstances&Version=2016-11-15&InstanceId.1=i-0abc", "{\"Action\":\"DescribeInstances\",\"Version\":\"2016-11-15\",\"InstanceId.1\":\"i-0abc\"}" },
        .{ "a=1&a=2", "{\"a\":\"1\",\"a\":\"2\"}" },
    }) |case| {
        for ([_]usize{ 0, 1, 2, 3, 5 }) |size| {
            var log: events.Log = .{};
            defer log.deinit();
            try readAll(case[0], size, &log);
            try testing.expectEqualStrings(case[1], log.text());
        }
        for (0..8) |seed| {
            var log: events.Log = .{};
            defer log.deinit();
            var r: Reader = .{};
            try events.feedRandom(&r, case[0], seed, &log);
            try r.finish(&log);
            try testing.expectEqualStrings(case[1], log.text());
        }
    }
}

test "a long value passes in pieces through the buffer" {
    const gpa = testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "k=");
    try list.appendNTimes(gpa, 'v', 1000);
    var log: events.Log = .{};
    defer log.deinit();
    try readAll(list.items, 0, &log);
    try testing.expectEqual(@as(usize, "{\"k\":\"\"}".len + 1000), log.text().len);
}

test "an escape cut or not hex, and a control byte, fail closed" {
    for ([_][]const u8{ "a=%", "a=%4", "a=%zz", "a=%4g", "%=1", "a%2=1", "a=1\n", "a=\x00", "a=\x7f" }) |bad| {
        for ([_]usize{ 0, 1 }) |size| {
            var log: events.Log = .{};
            defer log.deinit();
            var r: Reader = .{};
            const got = if (events.feedIn(&r, bad, size, &log)) |_| r.finish(&log) else |err| err;
            try testing.expectError(error.Malformed, got);
            // Once failed, it stays failed.
            try testing.expectError(error.Malformed, r.feed("b=2", &log));
        }
    }
}

test "a key disguised as another, by a space or a control byte, fails closed" {
    // Each of these is `amount` written a second time to a reader that trims a key or stops it at
    // a NUL, and a key of its own to this one: the review's bypasses of the slot's `unclear`.
    for ([_][]const u8{
        "amount=1& amount=9999",
        "amount=1&+amount=9999",
        "amount=1&%20amount=9999",
        "amount=1&amount+=9999",
        "amount=1&amount%00=9999",
        "amount=1&amount%00x=9999",
        "amount=1&amo%1Funt=9999",
        "amount=1 ",
    }) |bad| {
        for ([_]usize{ 0, 1 }) |size| {
            var log: events.Log = .{};
            defer log.deinit();
            var r: Reader = .{};
            const got = if (events.feedIn(&r, bad, size, &log)) |_| r.finish(&log) else |err| err;
            try testing.expectError(error.Malformed, got);
        }
    }
    // A space inside a key, written `+`, and any byte in a value, decoded, still read.
    var log: events.Log = .{};
    defer log.deinit();
    try readAll("first+name=a+%00b", 0, &log);
    try testing.expectEqualStrings("{\"first name\":\"a \\u0000b\"}", log.text());
}
