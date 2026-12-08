//! What the tests of the wire readers share: a sink that writes the events a reader gives back as
//! the JSON text they stand for, with the pieces of each string joined, so that two readings of
//! the same bytes cut in different pieces compare byte for byte; and the ways of cutting them.

const std = @import("std");
const json = @import("json.zig");

pub const Log = struct {
    out: std.ArrayList(u8) = .empty,
    need_comma: bool = false,
    in_key: bool = false,
    in_string: bool = false,
    failed: bool = false,

    pub fn deinit(l: *Log) void {
        l.out.deinit(std.testing.allocator);
    }

    pub fn text(l: *const Log) []const u8 {
        return l.out.items;
    }

    fn put(l: *Log, bytes: []const u8) void {
        l.out.appendSlice(std.testing.allocator, bytes) catch {
            l.failed = true;
        };
    }

    fn sep(l: *Log) void {
        if (l.need_comma) l.put(",");
        l.need_comma = false;
    }

    fn escaped(l: *Log, bytes: []const u8) void {
        for (bytes) |c| {
            switch (c) {
                '"' => l.put("\\\""),
                '\\' => l.put("\\\\"),
                0...0x1f, 0x7f...0xff => {
                    const hex = "0123456789abcdef";
                    l.put("\\u00");
                    l.put(&.{ hex[c >> 4], hex[c & 15] });
                },
                else => l.put(&.{c}),
            }
        }
    }

    pub fn event(l: *Log, ev: json.Event) void {
        switch (ev) {
            .object_begin => {
                l.sep();
                l.put("{");
            },
            .array_begin => {
                l.sep();
                l.put("[");
            },
            .object_end => {
                l.put("}");
                l.need_comma = true;
            },
            .array_end => {
                l.put("]");
                l.need_comma = true;
            },
            .key => |p| {
                if (!l.in_key) {
                    l.sep();
                    l.put("\"");
                    l.in_key = true;
                }
                l.escaped(p.bytes);
                if (p.last) {
                    l.put("\":");
                    l.in_key = false;
                    l.need_comma = false;
                }
            },
            .string => |p| {
                if (!l.in_string) {
                    l.sep();
                    l.put("\"");
                    l.in_string = true;
                }
                l.escaped(p.bytes);
                if (p.last) {
                    l.put("\"");
                    l.in_string = false;
                    l.need_comma = true;
                }
            },
            .number => |n| {
                l.sep();
                l.put(n);
                l.need_comma = true;
            },
            .true, .false, .null => {
                l.sep();
                l.put(@tagName(ev));
                l.need_comma = true;
            },
        }
    }
};

/// Feeds `bytes` to `reader` in pieces of `size` bytes, or whole for 0.
pub fn feedIn(reader: anytype, bytes: []const u8, size: usize, sink: anytype) !void {
    if (size == 0) return reader.feed(bytes, sink);
    var at: usize = 0;
    while (at < bytes.len) {
        const n = @min(size, bytes.len - at);
        try reader.feed(bytes[at..][0..n], sink);
        at += n;
    }
}

/// Feeds `bytes` to `reader` in pieces of random sizes, from 1 byte to the whole rest.
pub fn feedRandom(reader: anytype, bytes: []const u8, seed: u64, sink: anytype) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var at: usize = 0;
    while (at < bytes.len) {
        const left = bytes.len - at;
        const n = if (r.uintLessThan(u8, 16) == 0) left else @min(left, 1 + r.uintLessThan(usize, 11));
        try reader.feed(bytes[at..][0..n], sink);
        at += n;
    }
}
