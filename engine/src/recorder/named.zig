//! The names a computer chose, of its files and of the hosts it reached, as a line of the record
//! holds them. A name is bytes, and JSON holds only text, so one that is not UTF-8 is in a line
//! in one of two forms:
//!
//! - as text, each byte that is no part of a character written `\xNN` and each backslash `\\`,
//!   and the line says so in `<field>_escaped`;
//! - as the list of its bytes, in the lines of older helpers.
//!
//! A name too long for a line is cut, and the line says so in `<field>_cut`, with its whole length
//! in `<field>_bytes` and a digest of the whole in `<field>_digest`.
//!
//! What a name is and how it is shown are two things: two names are one only when their bytes are
//! (`keyOf`), and a name is escaped only where it is shown (`shown`).

const std = @import("std");
const io = @import("io");

const printable = io.printable;
const Value = std.json.Value;

/// Whether `items` are the bytes of a text: numbers from 0 to 255, at least one.
pub fn isByteList(items: []const Value) bool {
    if (items.len == 0) return false;
    for (items) |*item| switch (item.*) {
        .integer => |n| if (n < 0 or n > 255) return false,
        .null, .bool, .float, .number_string, .string, .array, .object => return false,
    };
    return true;
}

/// The bytes an escaped text stands for, one at a time.
const Unescape = struct {
    text: []const u8,
    at: usize = 0,

    fn next(u: *Unescape) error{NotEscaped}!?u8 {
        if (u.at == u.text.len) return null;
        const c = u.text[u.at];
        u.at += 1;
        if (c != '\\') return c;
        const rest = u.text[u.at..];
        if (rest.len >= 1 and rest[0] == '\\') {
            u.at += 1;
            return '\\';
        }
        if (rest.len < 3 or rest[0] != 'x') return error.NotEscaped;
        var b: u8 = 0;
        for (rest[1..3]) |d| b = b << 4 | switch (d) {
            '0'...'9' => d - '0',
            'a'...'f' => d - 'a' + 10,
            else => return error.NotEscaped,
        };
        // Every byte under 0x80 is a character, and is never escaped.
        if (b < 0x80) return error.NotEscaped;
        u.at += 3;
        return b;
    }
};

/// Writes the bytes the escaped `text` stands for into `buf`; false when it is not written as an
/// escaped text is, and `buf` then holds nothing of use.
fn unescape(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!bool {
    try buf.ensureUnusedCapacity(gpa, text.len);
    var u: Unescape = .{ .text = text };
    while (u.next() catch |err| switch (err) {
        error.NotEscaped => return false,
    }) |b| buf.appendAssumeCapacity(b);
    return true;
}

/// Writes `bytes` as an escaped text.
fn escape(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), bytes: []const u8) error{OutOfMemory}!void {
    var it: printable.Iterator = .{ .bytes = bytes };
    while (it.next()) |item| switch (item) {
        .byte => |b| try buf.print(gpa, "\\x{x:0>2}", .{b}),
        .char => |c| try buf.appendSlice(gpa, if (c.cp == '\\') "\\\\" else c.bytes),
    };
}

/// What a key that is not the bytes of a whole name begins with, after a zero byte.
const KeyKind = enum(u8) {
    /// The bytes of a whole name that begins with a zero byte itself.
    whole = 'w',
    /// The text of a name said to be escaped that is not written as one is.
    unread = 'u',
    /// A cut name: its whole length, eight bytes, its digest behind the digest's length, one byte,
    /// then the bytes the line holds of it.
    cut = 'c',
};

/// Which name the field `field` of `obj` holds: two fields hold one name only when their keys are
/// equal. It is the name's bytes, in the line or written into `buf`, and more for a name whose
/// bytes the line does not all hold. Null for a field that is not there, or holds no name.
pub fn keyOf(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), obj: std.json.ObjectMap, comptime field: []const u8) error{OutOfMemory}!?[]const u8 {
    const v = obj.get(field) orelse return null;
    buf.clearRetainingCapacity();
    const is_cut = isTrue(obj, field ++ "_cut");
    if (is_cut) {
        const digest: []const u8 = switch (obj.get(field ++ "_digest") orelse .null) {
            .string => |s| s[0..@min(s.len, 255)],
            .null, .bool, .integer, .float, .number_string, .array, .object => "",
        };
        const whole_len: u64 = switch (obj.get(field ++ "_bytes") orelse .null) {
            .integer => |n| std.math.cast(u64, n) orelse 0,
            .null, .bool, .float, .number_string, .string, .array, .object => 0,
        };
        try buf.appendSlice(gpa, &.{ 0, @backingInt(KeyKind.cut) });
        try buf.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u64, whole_len)));
        try buf.append(gpa, @intCast(digest.len));
        try buf.appendSlice(gpa, digest);
    }
    const head = buf.items.len;
    switch (v) {
        .string => |s| if (isTrue(obj, field ++ "_escaped")) {
            if (!try unescape(gpa, buf, s)) {
                buf.clearRetainingCapacity();
                try buf.appendSlice(gpa, &.{ 0, @backingInt(KeyKind.unread) });
                try buf.appendSlice(gpa, s);
                return buf.items;
            }
        } else {
            if (!is_cut and !std.mem.startsWith(u8, s, "\x00")) return s;
            try buf.appendSlice(gpa, s);
        },
        .array => |a| {
            if (!isByteList(a.items)) return null;
            try buf.ensureUnusedCapacity(gpa, a.items.len);
            for (a.items) |*item| buf.appendAssumeCapacity(@intCast(item.integer));
        },
        .null, .bool, .integer, .float, .number_string, .object => return null,
    }
    if (!is_cut and std.mem.startsWith(u8, buf.items[head..], "\x00")) try buf.insertSlice(gpa, 0, &.{ 0, @backingInt(KeyKind.whole) });
    return buf.items;
}

fn isTrue(obj: std.json.ObjectMap, field: []const u8) bool {
    return switch (obj.get(field) orelse return false) {
        .bool => |b| b,
        .null, .integer, .float, .number_string, .string, .array, .object => false,
    };
}

/// A name as a person reads it.
pub const Shown = struct {
    text: []const u8,
    /// `text` is written escaped, so it may read as another name does.
    escaped: bool = false,
    /// `text` is the start of the name.
    cut: bool = false,
    /// What tells a cut name from another cut alike, when its line said it.
    digest: []const u8 = "",
};

/// How the name of `key` is shown, in memory of `arena` or in `key`.
pub fn shown(arena: std.mem.Allocator, key: []const u8) error{OutOfMemory}!Shown {
    var out: Shown = .{ .text = key };
    if (std.mem.startsWith(u8, key, "\x00")) switch (@as(KeyKind, @fromBackingInt(key[1]))) {
        .whole => out.text = key[2..],
        .unread => return .{ .text = key[2..], .escaped = true },
        .cut => {
            const digest_at = 2 + @sizeOf(u64) + 1;
            const digest_len: usize = key[digest_at - 1];
            out = .{ .text = key[digest_at + digest_len ..], .cut = true, .digest = key[digest_at..][0..digest_len] };
        },
    };
    if (!std.unicode.utf8ValidateSlice(out.text)) {
        var buf: std.ArrayList(u8) = .empty;
        try escape(arena, &buf, out.text);
        out.text = buf.items;
        out.escaped = true;
    }
    return out;
}

const testing = std.testing;

test "a name has one key whatever form its line holds it in, and another name another key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each row is one name in every form a line may hold it in, and how it is shown.
    const names = [_]struct { forms: []const []const u8, text: []const u8, escaped: bool = false, cut: bool = false }{
        .{ .forms = &.{ "\"n\":\"/a\"", "\"n\":[47,97]", "\"n\":\"/a\",\"n_escaped\":true", "\"n\":\"/a\",\"n_escaped\":false" }, .text = "/a" },
        .{ .forms = &.{ "\"n\":[47,255]", "\"n\":\"/\\\\xff\",\"n_escaped\":true" }, .text = "/\\xff", .escaped = true },
        .{ .forms = &.{ "\"n\":\"/\\\\xff\"", "\"n\":[47,92,120,102,102]", "\"n\":\"/\\\\\\\\xff\",\"n_escaped\":true" }, .text = "/\\xff" },
        .{ .forms = &.{ "\"n\":[92,10,255]", "\"n\":\"\\\\\\\\\\n\\\\xff\",\"n_escaped\":true" }, .text = "\\\\\n\\xff", .escaped = true },
        // Not written as an escaped name is: a byte that is a character, capitals, an end, a word.
        .{ .forms = &.{"\"n\":\"\\\\x41\",\"n_escaped\":true"}, .text = "\\x41", .escaped = true },
        .{ .forms = &.{"\"n\":\"\\\\xFF\",\"n_escaped\":true"}, .text = "\\xFF", .escaped = true },
        .{ .forms = &.{"\"n\":\"\\\\xf\",\"n_escaped\":true"}, .text = "\\xf", .escaped = true },
        .{ .forms = &.{"\"n\":\"\\\\\",\"n_escaped\":true"}, .text = "\\", .escaped = true },
        .{ .forms = &.{"\"n\":\"\""}, .text = "" },
        // A zero byte at its start is no mark of another kind of name.
        .{ .forms = &.{ "\"n\":\"\\u0000u/a\"", "\"n\":[0,117,47,97]" }, .text = "\x00u/a" },
        .{ .forms = &.{"\"n\":\"/a\",\"n_cut\":true"}, .text = "/a", .cut = true },
        .{ .forms = &.{"\"n\":\"/a\",\"n_cut\":true,\"n_bytes\":9"}, .text = "/a", .cut = true },
        .{ .forms = &.{"\"n\":\"/a\",\"n_cut\":true,\"n_bytes\":9,\"n_digest\":\"0a\""}, .text = "/a", .cut = true },
        .{ .forms = &.{ "\"n\":[47,255],\"n_cut\":true,\"n_bytes\":9,\"n_digest\":\"0b\"", "\"n\":\"/\\\\xff\",\"n_escaped\":true,\"n_cut\":true,\"n_bytes\":9,\"n_digest\":\"0b\"" }, .text = "/\\xff", .escaped = true, .cut = true },
    };
    var keys: std.StringHashMapUnmanaged(usize) = .empty;
    for (names, 0..) |name, i| for (name.forms) |form| {
        errdefer std.debug.print("{s}\n", .{form});
        const v = try std.json.parseFromSliceLeaky(Value, arena, try std.mem.concat(arena, u8, &.{ "{", form, "}" }), .{});
        var buf: std.ArrayList(u8) = .empty;
        const key = (try keyOf(arena, &buf, v.object, "n")).?;
        try testing.expectEqual(i, (try keys.getOrPutValue(arena, try arena.dupe(u8, key), i)).value_ptr.*);
        const got = try shown(arena, key);
        try testing.expectEqualStrings(name.text, got.text);
        try testing.expectEqual(name.escaped, got.escaped);
        try testing.expectEqual(name.cut, got.cut);
    };
    try testing.expectEqual(names.len, keys.count());
    for ([_][]const u8{ "\"m\":\"/a\"", "\"n\":7", "\"n\":[]", "\"n\":[47,256]", "\"n\":[47,\"a\"]", "\"n\":null", "\"n\":[-1]" }) |form| {
        const v = try std.json.parseFromSliceLeaky(Value, arena, try std.mem.concat(arena, u8, &.{ "{", form, "}" }), .{});
        var buf: std.ArrayList(u8) = .empty;
        try testing.expectEqual(@as(?[]const u8, null), try keyOf(arena, &buf, v.object, "n"));
    }
}
