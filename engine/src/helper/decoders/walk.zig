//! Walks a JSON document as it arrives and tells a handler where each value lies.
//!
//! A value's place is its path: the keys from the document's root down to it, with the levels
//! of arrays left out, so `{"content":[{"type":"text"}]}` gives the string `text` the path
//! `content`, `type`. A format gives its keys as an enum, and any other key is `unknown`. The
//! handler can ask which element of an array it is in, for the text of the key a value sits
//! under, and for the bytes of an object or an array as they are written, to pass on a tool
//! call's input without building it.
//!
//! Nothing is allocated, and the depth is the tokenizer's.

const std = @import("std");
const json = @import("json.zig");

pub const key_max = 48;
/// How many keys of a path keep their text: an envelope and the longest path a map writes
/// (`rmap/program.zig`, `segments_per_pattern`).
const kept_keys = 17;

pub const Container = enum {
    object,
    array,

    pub fn isObject(c: Container) bool {
        return switch (c) {
            .object => true,
            .array => false,
        };
    }
};

pub const Value = union(enum) {
    begin: Container,
    end: Container,
    string: json.Piece,
    number: []const u8,
    bool: bool,
    null,

    /// Whether this is where a value that is not `null` starts: a container's beginning, a
    /// string's last piece, a number, a boolean. Told once for each value.
    pub fn carries(v: Value) bool {
        return switch (v) {
            .begin, .number, .bool => true,
            .string => |piece| piece.last,
            .end, .null => false,
        };
    }
};

/// `Key` is either an enum whose first field is `unknown` and whose other fields are named as
/// the format's keys are written, or `u8` (`0` for an unknown key and `1..127` from
/// `handler.keyOf([]const u8) u8`). `Handler` has `value(*Walker, Value)`, `raw([]const u8)`
/// and `twice(Key)`.
pub fn Walker(comptime Key: type, comptime Handler: type) type {
    const dynamic = Key == u8;
    const unknown_key: Key = if (dynamic) 0 else .unknown;
    comptime if (!dynamic) {
        std.debug.assert(std.mem.eql(u8, @typeInfo(Key).@"enum".field_names[0], "unknown"));
        std.debug.assert(@typeInfo(Key).@"enum".field_names.len <= 128);
    };
    return struct {
        tok: json.Tokenizer = .{},
        /// UTF-16 halves found alone in the documents before the one under way.
        lone_halves: u32 = 0,
        handler: *Handler,
        frames: [json.depth_max]Frame = undefined,
        depth: usize = 0,
        keys: [json.depth_max + 1]Key = undefined,
        n_keys: usize = 0,
        /// The key being read, and the last key read whole.
        key_buf: [key_max]u8 = undefined,
        key_len: usize = 0,
        key_long: bool = false,
        last_key: [key_max]u8 = undefined,
        last_key_len: usize = 0,
        last_key_long: bool = false,
        cur_key: Key = unknown_key,
        /// The texts of the first keys of the path, each kept when its container begins: the key
        /// of what comes after a container inside it, and of its end.
        path_keys: [kept_keys]struct { text: [key_max]u8, len: u8, long: bool } = undefined,
        in_string: bool = false,
        /// The bytes being fed, for `captureRaw`.
        bytes: []const u8 = &.{},
        capture_depth: usize = 0,
        capture_from: usize = 0,

        const Self = @This();

        const Frame = struct {
            is_object: bool,
            /// Whether the container sits under a key, which its end takes off the path.
            pushed: bool,
            /// How many keys lead to the container itself.
            base: u16,
            /// For an array, how many of its elements have started.
            index: u32 = 0,
            /// The known keys already seen in this object.
            seen: [2]u64 = .{ 0, 0 },
        };

        pub fn init(handler: *Handler) Self {
            return .{ .handler = handler };
        }

        pub fn initInPlace(w: *Self, handler: *Handler) void {
            w.handler = handler;
            w.lone_halves = 0;
            w.tok.lone_halves = 0;
            w.reset();
        }

        /// Starts again for another document. Only what a new document reads is set: the frames
        /// and the path are written before they are read.
        pub fn reset(w: *Self) void {
            w.lone_halves +|= w.tok.lone_halves;
            w.tok = .{};
            w.depth = 0;
            w.n_keys = 0;
            w.key_len = 0;
            w.key_long = false;
            w.last_key_len = 0;
            w.last_key_long = false;
            w.cur_key = unknown_key;
            w.in_string = false;
            w.bytes = &.{};
            w.capture_depth = 0;
            w.capture_from = 0;
        }

        /// UTF-16 halves found alone in every document so far.
        pub fn loneHalves(w: *const Self) u32 {
            return w.lone_halves +| w.tok.lone_halves;
        }

        pub fn feed(w: *Self, bytes: []const u8) json.Error!void {
            w.bytes = bytes;
            w.capture_from = 0;
            defer w.bytes = &.{};
            w.tok.feed(bytes, w) catch |err| {
                // Of a value being taken as written, what came before the byte that broke the
                // document is still handed on: the same bytes however the document was cut.
                if (w.capture_depth != 0 and w.tok.stopped > w.capture_from) w.handler.raw(bytes[w.capture_from..w.tok.stopped]);
                w.capture_depth = 0;
                return err;
            };
            if (w.capture_depth != 0 and w.capture_from < bytes.len) w.handler.raw(bytes[w.capture_from..]);
        }

        pub fn finish(w: *Self) json.Error!void {
            try w.tok.finish(w);
        }

        /// The keys that lead to the value being told.
        pub fn path(w: *const Self) []const Key {
            return w.keys[0..w.n_keys];
        }

        /// The text of the key the value being told sits under, its own or that of the list it is
        /// in, as the document writes it with its escapes resolved. Null when it was longer than
        /// `key_max`, and past `kept_keys` keys for what follows a container.
        pub fn keyText(w: *const Self) ?[]const u8 {
            if (w.last_key_long) return null;
            return w.last_key[0..w.last_key_len];
        }

        /// Which element is being read, of the array that `n` keys lead to. Null outside it.
        pub fn indexAt(w: *const Self, n: usize) ?u32 {
            var i = w.depth;
            while (i > 0) {
                i -= 1;
                const f = w.frames[i];
                if (!f.is_object and f.base == n and f.index > 0) return f.index - 1;
            }
            return null;
        }

        /// Called while a `begin` is told: the container's bytes, from its opening byte to its
        /// closing one, go to `handler.raw` as they come.
        pub fn captureRaw(w: *Self) void {
            if (w.capture_depth != 0) return;
            w.capture_depth = w.depth;
            w.capture_from = w.tok.at;
        }

        /// A value starts: it takes its place in the path.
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
            if (pushed and w.n_keys <= kept_keys) {
                const kept = &w.path_keys[w.n_keys - 1];
                @memcpy(kept.text[0..w.last_key_len], w.last_key[0..w.last_key_len]);
                kept.len = @intCast(w.last_key_len);
                kept.long = w.last_key_long;
            }
            w.frames[w.depth] = .{ .is_object = c.isObject(), .pushed = pushed, .base = @intCast(w.n_keys) };
            w.depth += 1;
            w.handler.value(w, .{ .begin = c });
        }

        fn end(w: *Self, c: Container) void {
            if (w.capture_depth == w.depth) {
                w.handler.raw(w.bytes[w.capture_from..w.tok.at]);
                w.capture_depth = 0;
            }
            w.keyOfContainer();
            w.handler.value(w, .{ .end = c });
            w.depth -= 1;
            if (w.frames[w.depth].pushed) w.n_keys -= 1;
        }

        /// The container on top ends: its key is the last one read again, for its end and for
        /// what follows it in the same list.
        fn keyOfContainer(w: *Self) void {
            const base = w.frames[w.depth - 1].base;
            w.last_key_len = 0;
            w.last_key_long = base > kept_keys;
            if (base == 0 or base > kept_keys) return;
            const kept = &w.path_keys[base - 1];
            @memcpy(w.last_key[0..kept.len], kept.text[0..kept.len]);
            w.last_key_len = kept.len;
            w.last_key_long = kept.long;
        }

        fn resolveKey(w: *Self, text: []const u8) Key {
            return if (dynamic) w.handler.keyOf(text) else std.meta.stringToEnum(Key, text) orelse .unknown;
        }

        fn recordKey(w: *Self) void {
            const idx: u7 = if (dynamic) blk: {
                if (w.cur_key == 0) return;
                break :blk @intCast(w.cur_key & 127);
            } else switch (w.cur_key) {
                .unknown => return,
                else => @intCast(@backingInt(w.cur_key)),
            };
            const top = &w.frames[w.depth - 1];
            const word: u1 = @intCast(idx >> 6);
            const bit = @as(u64, 1) << @intCast(idx & 63);
            if (top.seen[word] & bit != 0) w.handler.twice(w.cur_key);
            top.seen[word] |= bit;
        }

        fn finishKey(w: *Self, text: ?[]const u8) void {
            if (text) |t| {
                w.last_key_len = t.len;
                w.last_key_long = false;
                w.cur_key = w.resolveKey(t);
            } else {
                w.last_key_len = 0;
                w.last_key_long = true;
                w.cur_key = unknown_key;
            }
            w.key_len = 0;
            w.key_long = false;
            w.recordKey();
        }

        pub fn event(w: *Self, ev: json.Event) void {
            switch (ev) {
                .key => |p| {
                    if (p.last and w.key_len == 0 and !w.key_long) {
                        if (p.bytes.len > key_max) return w.finishKey(null);
                        @memcpy(w.last_key[0..p.bytes.len], p.bytes);
                        return w.finishKey(p.bytes);
                    }
                    if (p.bytes.len > key_max - w.key_len) {
                        w.key_long = true;
                    } else if (!w.key_long) {
                        @memcpy(w.key_buf[w.key_len..][0..p.bytes.len], p.bytes);
                        w.key_len += p.bytes.len;
                    }
                    if (p.last) {
                        const n = w.key_len;
                        if (w.key_long) return w.finishKey(null);
                        @memcpy(w.last_key[0..n], w.key_buf[0..n]);
                        w.finishKey(w.key_buf[0..n]);
                    }
                },
                .string => |p| {
                    if (!w.in_string) {
                        w.in_string = true;
                        // The key, if any, stays on the path until the string's last piece.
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

/// Whether `path` is exactly `want`.
pub fn is(comptime Key: type, path: []const Key, comptime want: []const Key) bool {
    return std.mem.eql(Key, path, want);
}

const testing = std.testing;

const TestKey = enum { unknown, a, b, list, input };

const TestHandler = struct {
    out: std.ArrayList(u8) = .empty,
    raw_out: std.ArrayList(u8) = .empty,
    keys: std.ArrayList(u8) = .empty,
    twices: usize = 0,
    in_string: bool = false,
    failed: bool = false,

    const W = Walker(TestKey, TestHandler);

    fn deinit(h: *TestHandler) void {
        h.out.deinit(testing.allocator);
        h.raw_out.deinit(testing.allocator);
        h.keys.deinit(testing.allocator);
    }

    pub fn value(h: *TestHandler, w: *W, v: Value) void {
        h.write(w, v) catch |err| switch (err) {
            error.OutOfMemory => h.failed = true,
        };
        switch (v) {
            .begin => if (is(TestKey, w.path(), &.{ .list, .input })) w.captureRaw(),
            else => {},
        }
    }

    fn write(h: *TestHandler, w: *W, v: Value) error{OutOfMemory}!void {
        const gpa = testing.allocator;
        // A string in several pieces is written once, with its path before its first piece.
        if (!h.in_string) {
            for (w.path()) |k| {
                try h.out.appendSlice(gpa, @tagName(k));
                try h.out.append(gpa, '.');
            }
            if (w.path().len > 0) {
                try h.keys.appendSlice(gpa, w.keyText() orelse "(long)");
                try h.keys.append(gpa, ' ');
            }
        }
        switch (v) {
            .begin => |c| try h.out.appendSlice(gpa, if (c.isObject()) "{" else "["),
            .end => |c| try h.out.appendSlice(gpa, if (c.isObject()) "}" else "]"),
            .string => |p| {
                try h.out.appendSlice(gpa, p.bytes);
                h.in_string = !p.last;
                if (!p.last) return;
            },
            .number => |n| try h.out.appendSlice(gpa, n),
            .bool => |b| try h.out.appendSlice(gpa, if (b) "true" else "false"),
            .null => try h.out.appendSlice(gpa, "null"),
        }
        if (w.indexAt(1)) |i| try h.out.print(gpa, "@{d}", .{i});
        try h.out.append(gpa, ' ');
    }
    pub fn raw(h: *TestHandler, bytes: []const u8) void {
        h.raw_out.appendSlice(testing.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => h.failed = true,
        };
    }
    pub fn twice(h: *TestHandler, _: TestKey) void {
        h.twices += 1;
    }
};

test "paths leave arrays out, elements are counted, and a value's bytes are taken as written" {
    const doc = "{\"a\":1,\"list\":[{\"b\":\"x\"},{\"b\":\"y\",\"input\":{\"k\": [1, \"two\"]}}],\"other\":{\"a\":null},\"a\":2}";
    var prng = std.Random.DefaultPrng.init(8);
    const rnd = prng.random();
    for (0..200) |round| {
        var h: TestHandler = .{};
        defer h.deinit();
        var w = TestHandler.W.init(&h);
        var at: usize = 0;
        while (at < doc.len) {
            const n = if (round == 0) doc.len else @min(doc.len - at, 1 + rnd.uintLessThan(usize, 6));
            try w.feed(doc[at..][0..n]);
            at += n;
        }
        try w.finish();
        try testing.expect(!h.failed);
        try testing.expectEqualStrings("{ a.1 list.[ list.{@0 list.b.x@0 list.}@0 list.{@1 list.b.y@1 list.input.{@1 list.input.unknown.[@1 " ++
            "list.input.unknown.1@1 list.input.unknown.two@1 list.input.unknown.]@1 list.input.}@1 list.}@1 list.]@1 unknown.{ unknown.a.null unknown.} a.2 } ", h.out.items);
        try testing.expectEqualStrings("{\"k\": [1, \"two\"]}", h.raw_out.items);
        try testing.expectEqual(@as(usize, 1), h.twices);
    }
}

test "a key's text is kept as written, escapes resolved, and a key too long to keep says so" {
    var h: TestHandler = .{};
    defer h.deinit();
    var w = TestHandler.W.init(&h);
    const long: [key_max + 1]u8 = @splat('z');
    try w.feed("{\"go\\u006fgleSearch\":1,\"" ++ long ++ "\":2}");
    try w.finish();
    try testing.expectEqualStrings("googleSearch (long) ", h.keys.items);
}

test "capturing raw bytes hands on no empty slice across an empty feed or a failure at a boundary" {
    const RawLog = struct {
        calls: usize = 0,
        empty: usize = 0,
        pub fn value(_: *@This(), w: *Walker(TestKey, @This()), v: Value) void {
            switch (v) {
                .begin => if (is(TestKey, w.path(), &.{ .list, .input })) w.captureRaw(),
                else => {},
            }
        }
        pub fn raw(h: *@This(), bytes: []const u8) void {
            h.calls += 1;
            if (bytes.len == 0) h.empty += 1;
        }
        pub fn twice(_: *@This(), _: TestKey) void {}
    };
    var h: RawLog = .{};
    var w = Walker(TestKey, RawLog).init(&h);
    try w.feed("{\"list\":[{\"input\":{");
    try w.feed("");
    try testing.expectError(error.Syntax, w.feed("!"));
    try testing.expectEqual(@as(usize, 1), h.calls);
    try testing.expectEqual(@as(usize, 0), h.empty);
}

test "a value's key is the one it sits under, after an object of its list and at a container's end" {
    const doc = "{\"image_url\":[{\"detail\":\"x\"},\"y\",[{\"z\":1}],2],\"a\":{\"b\":{\"c\":1}}}";
    for (1..doc.len + 1) |cut| {
        var h: TestHandler = .{};
        defer h.deinit();
        var w = TestHandler.W.init(&h);
        var at: usize = 0;
        while (at < doc.len) : (at += cut) try w.feed(doc[at..@min(at + cut, doc.len)]);
        try w.finish();
        try testing.expectEqualStrings("image_url image_url detail image_url image_url image_url image_url z image_url image_url image_url image_url " ++
            "a b c b a ", h.keys.items);
    }
}
