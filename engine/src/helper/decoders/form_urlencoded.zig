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
//! - a `%` not followed by two hex digits, and a control byte written as it is, fail with
//!   `Malformed`: the standard keeps the first as written and no client writes the second, so
//!   both are bytes two readers may take apart.
//!
//! An empty body is the empty object. Nothing is allocated: a key or a value of any length passes
//! in pieces, decoded through a buffer of fixed size. A key longer than the walker keeps
//! (`walk.key_max`) is a key it names no fact by.

const std = @import("std");
const json = @import("json.zig");

pub const Error = error{
    /// A `%` with no two hex digits after it, or a control byte.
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
    failed: bool = false,

    const Self = @This();

    /// Fails at a byte, once every byte decoded before it was given: what the walker sees before
    /// a failure is then the same however the body was cut.
    fn fail(r: *Self, sink: anytype) Error {
        if (r.buf_len > 0) r.flush(false, sink);
        r.failed = true;
        return error.Malformed;
    }

    fn flush(r: *Self, last: bool, sink: anytype) void {
        const p: json.Piece = .{ .bytes = r.buf[0..r.buf_len], .last = last };
        r.buf_len = 0;
        switch (r.part) {
            .key => sink.event(.{ .key = p }),
            .value => sink.event(.{ .string = p }),
        }
    }

    fn push(r: *Self, b: u8, sink: anytype) void {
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
    }

    fn pairEnds(r: *Self, sink: anytype) void {
        if (!r.in_pair) return;
        switch (r.part) {
            .key => {
                r.flush(true, sink);
                r.part = .value;
            },
            .value => {},
        }
        r.flush(true, sink);
        r.in_pair = false;
        r.part = .key;
    }

    fn hexValue(c: u8) ?u4 {
        return switch (c) {
            '0'...'9' => @intCast(c - '0'),
            'a'...'f' => @intCast(c - 'a' + 10),
            'A'...'F' => @intCast(c - 'A' + 10),
            else => null,
        };
    }

    /// Reads the next bytes of the body. `sink` has `event(json.Event)`.
    pub fn feed(r: *Self, bytes: []const u8, sink: anytype) Error!void {
        if (r.failed) return error.Malformed;
        for (bytes) |c| {
            if (r.escape != 0) {
                const v = hexValue(c) orelse return r.fail(sink);
                if (r.escape == 1) {
                    r.high = v;
                    r.escape = 2;
                } else {
                    r.escape = 0;
                    r.push((@as(u8, r.high) << 4) | v, sink);
                }
                continue;
            }
            switch (c) {
                '&' => r.pairEnds(sink),
                '=' => {
                    r.pairBegins(sink);
                    switch (r.part) {
                        .key => {
                            r.flush(true, sink);
                            r.part = .value;
                        },
                        .value => r.push('=', sink),
                    }
                },
                '+' => {
                    r.pairBegins(sink);
                    r.push(' ', sink);
                },
                '%' => {
                    r.pairBegins(sink);
                    r.escape = 1;
                },
                0...0x1f, 0x7f => return r.fail(sink),
                else => {
                    r.pairBegins(sink);
                    r.push(c, sink);
                },
            }
        }
        if (r.buf_len > 0) r.flush(false, sink);
    }

    /// The body ended.
    pub fn finish(r: *Self, sink: anytype) Error!void {
        if (r.failed) return error.Malformed;
        if (r.escape != 0) return r.fail(sink);
        r.pairEnds(sink);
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
