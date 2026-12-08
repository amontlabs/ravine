//! The walker of `../walk.zig`, with the keys a reading map names known only when the map is
//! loaded: a key is the `u8` id the map gave it, 0 for any other. Everything else is the same,
//! line for line, so that a map reads a document exactly as the hand-written decoders do: the
//! same path with the levels of arrays left out, the same index of each element, the same text of
//! the last key, the same bytes of a value taken as written, and the same `u128` of keys already
//! seen in each object, which tells a key written twice.
//!
//! Nothing is allocated, and the depth is the tokenizer's.

const std = @import("std");
const json = @import("../json.zig");
const base = @import("../walk.zig");

pub const key_max = base.key_max;
pub const Container = base.Container;
pub const Value = base.Value;
pub const Key = u8;

/// `Handler` has `value(*Walker, Value)`, `raw([]const u8)`, `twice(Key)` and `keyOf([]const u8)
/// Key`, which gives a key's id, below 128, or 0.
pub fn Walker(comptime Handler: type) type {
    return struct {
        tok: json.Tokenizer = .{},
        lone_halves: u32 = 0,
        handler: *Handler,
        frames: [json.depth_max]Frame = undefined,
        depth: usize = 0,
        keys: [json.depth_max + 1]Key = undefined,
        n_keys: usize = 0,
        key_buf: [key_max]u8 = undefined,
        key_len: usize = 0,
        key_long: bool = false,
        last_key: [key_max]u8 = undefined,
        last_key_len: usize = 0,
        last_key_long: bool = false,
        cur_key: Key = 0,
        in_string: bool = false,
        bytes: []const u8 = &.{},
        capture_depth: usize = 0,
        capture_from: usize = 0,

        const Self = @This();

        const Frame = struct {
            is_object: bool,
            pushed: bool,
            base: u16,
            index: u32 = 0,
            seen: u128 = 0,
        };

        pub fn init(handler: *Handler) Self {
            return .{ .handler = handler };
        }

        pub fn reset(w: *Self) void {
            w.lone_halves +|= w.tok.lone_halves;
            w.tok = .{};
            w.depth = 0;
            w.n_keys = 0;
            w.key_len = 0;
            w.key_long = false;
            w.last_key_len = 0;
            w.last_key_long = false;
            w.cur_key = 0;
            w.in_string = false;
            w.bytes = &.{};
            w.capture_depth = 0;
            w.capture_from = 0;
        }

        pub fn loneHalves(w: *const Self) u32 {
            return w.lone_halves +| w.tok.lone_halves;
        }

        pub fn feed(w: *Self, bytes: []const u8) json.Error!void {
            w.bytes = bytes;
            w.capture_from = 0;
            defer w.bytes = &.{};
            w.tok.feed(bytes, w) catch |err| {
                if (w.capture_depth != 0 and w.tok.stopped >= w.capture_from) w.handler.raw(bytes[w.capture_from..w.tok.stopped]);
                w.capture_depth = 0;
                return err;
            };
            if (w.capture_depth != 0) w.handler.raw(bytes[w.capture_from..]);
        }

        pub fn finish(w: *Self) json.Error!void {
            try w.tok.finish(w);
        }

        pub fn path(w: *const Self) []const Key {
            return w.keys[0..w.n_keys];
        }

        pub fn keyText(w: *const Self) ?[]const u8 {
            if (w.last_key_long) return null;
            return w.last_key[0..w.last_key_len];
        }

        pub fn indexAt(w: *const Self, n: usize) ?u32 {
            var i = w.depth;
            while (i > 0) {
                i -= 1;
                const f = w.frames[i];
                if (!f.is_object and f.base == n and f.index > 0) return f.index - 1;
            }
            return null;
        }

        pub fn captureRaw(w: *Self) void {
            if (w.capture_depth != 0) return;
            w.capture_depth = w.depth;
            w.capture_from = w.tok.at;
        }

        fn valueStart(w: *Self) bool {
            if (w.depth == 0) return false;
            const top = &w.frames[w.depth - 1];
            if (top.is_object) {
                w.keys[w.n_keys] = w.cur_key;
                w.n_keys += 1;
                return true;
            }
            top.index += 1;
            return false;
        }

        fn scalar(w: *Self, v: Value) void {
            const pushed = w.valueStart();
            w.handler.value(w, v);
            if (pushed) w.n_keys -= 1;
        }

        fn begin(w: *Self, c: Container) void {
            const pushed = w.valueStart();
            w.frames[w.depth] = .{ .is_object = c.isObject(), .pushed = pushed, .base = @intCast(w.n_keys) };
            w.depth += 1;
            w.handler.value(w, .{ .begin = c });
        }

        fn end(w: *Self, c: Container) void {
            if (w.capture_depth == w.depth) {
                w.handler.raw(w.bytes[w.capture_from..w.tok.at]);
                w.capture_depth = 0;
            }
            w.handler.value(w, .{ .end = c });
            w.depth -= 1;
            if (w.frames[w.depth].pushed) w.n_keys -= 1;
        }

        fn keyEnded(w: *Self) void {
            @memcpy(w.last_key[0..w.key_len], w.key_buf[0..w.key_len]);
            w.last_key_len = w.key_len;
            w.last_key_long = w.key_long;
            w.cur_key = if (w.key_long) 0 else w.handler.keyOf(w.key_buf[0..w.key_len]);
            w.key_len = 0;
            w.key_long = false;
            if (w.cur_key != 0) {
                const top = &w.frames[w.depth - 1];
                const bit = @as(u128, 1) << @intCast(w.cur_key & 127);
                if (top.seen & bit != 0) w.handler.twice(w.cur_key);
                top.seen |= bit;
            }
        }

        pub fn event(w: *Self, ev: json.Event) void {
            switch (ev) {
                .key => |p| {
                    if (p.bytes.len > key_max - w.key_len) {
                        w.key_long = true;
                    } else if (!w.key_long) {
                        @memcpy(w.key_buf[w.key_len..][0..p.bytes.len], p.bytes);
                        w.key_len += p.bytes.len;
                    }
                    if (p.last) w.keyEnded();
                },
                .string => |p| {
                    if (!w.in_string) {
                        w.in_string = true;
                        _ = w.valueStart();
                    }
                    w.handler.value(w, .{ .string = p });
                    if (p.last) {
                        w.in_string = false;
                        if (w.depth > 0 and w.frames[w.depth - 1].is_object) w.n_keys -= 1;
                    }
                },
                .number => |n| w.scalar(.{ .number = n }),
                .true => w.scalar(.{ .bool = true }),
                .false => w.scalar(.{ .bool = false }),
                .null => w.scalar(.null),
                .object_begin => w.begin(.object),
                .array_begin => w.begin(.array),
                .object_end => w.end(.object),
                .array_end => w.end(.array),
            }
        }
    };
}
