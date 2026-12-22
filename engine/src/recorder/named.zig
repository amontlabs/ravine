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
//!
//! A secret's value is looked for in the bytes a name stands for, whatever its form (`textHolds`,
//! `listHolds`), and taken out of them (`writeText`, `writeField`, `withoutValuesInLists`).

const std = @import("std");
const io = @import("io");

const json = io.json;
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

/// How the name of `key` is shown, in memory of `arena` or in `key`, with what `filter` takes out
/// taken out of it.
pub fn shown(arena: std.mem.Allocator, key: []const u8, filter: ?json.Filter) error{OutOfMemory}!Shown {
    var out: Shown = .{ .text = key };
    if (std.mem.startsWith(u8, key, "\x00")) switch (@as(KeyKind, @fromBackingInt(key[1]))) {
        .whole => out.text = key[2..],
        .unread => out = .{ .text = key[2..], .escaped = true },
        .cut => {
            const digest_at = 2 + @sizeOf(u64) + 1;
            const digest_len: usize = key[digest_at - 1];
            out = .{ .text = key[digest_at + digest_len ..], .cut = true, .digest = key[digest_at..][0..digest_len] };
        },
    };
    const is_text = std.unicode.utf8ValidateSlice(out.text);
    if (filter) |f| out.text = try dupeWithout(arena, f, out.text);
    if (!is_text) {
        var buf: std.ArrayList(u8) = .empty;
        try escape(arena, &buf, out.text);
        out.text = buf.items;
        out.escaped = true;
        // Escaped, a name may spell what its bytes are not.
        if (filter) |f| out.text = try dupeWithout(arena, f, out.text);
    }
    return out;
}

/// Whether `text`, or the bytes it stands for when it is written as an escaped text is, holds what
/// `holds` finds.
pub fn textHolds(text: []const u8, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    if (holds(ctx, text)) return true;
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return false;
    var whole: Unescape = .{ .text = text };
    while (whole.next() catch |err| switch (err) {
        error.NotEscaped => return false,
    }) |_| {}
    var u: Unescape = .{ .text = text };
    return partsHold(&u, ctx, holds);
}

/// Whether the text whose bytes `items` are (`isByteList`) holds what `holds` finds.
pub fn listHolds(items: []const Value, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    const Items = struct {
        rest: []const Value,

        fn next(it: *@This()) error{NotEscaped}!?u8 {
            if (it.rest.len == 0) return null;
            defer it.rest = it.rest[1..];
            return @intCast(it.rest[0].integer);
        }
    };
    var it: Items = .{ .rest = items };
    return partsHold(&it, ctx, holds);
}

/// Whether the bytes `source` gives hold what `holds` finds, looked for in parts that overlap by
/// half, which is longer than any form of a secret's value.
fn partsHold(source: anytype, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    var buf: [64 << 10]u8 = undefined;
    var used: usize = 0;
    defer std.crypto.secureZero(u8, buf[0..used]);
    var len: usize = 0;
    while (true) {
        const b = source.next() catch |err| switch (err) {
            // The text was read whole before.
            error.NotEscaped => null,
        } orelse return holds(ctx, buf[0..len]);
        buf[len] = b;
        len += 1;
        used = @max(used, len);
        if (len < buf.len) continue;
        if (holds(ctx, &buf)) return true;
        len = buf.len / 2;
        @memcpy(buf[0..len], buf[len..]);
    }
}

/// Whether a list whose first item is a number may be in `text`, lines of JSON as the recorder
/// writes them, with no space.
pub fn hasNumberList(text: []const u8) bool {
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '[')) |at| {
        rest = rest[at + 1 ..];
        if (rest.len > 0 and std.ascii.isDigit(rest[0])) return true;
    }
    return false;
}

/// Whether numbers under 256 that follow one another in `text`, JSON as the recorder writes it
/// but read as bytes, are those of a text that holds what `holds` finds. `buf` is as long as
/// `text`, and the caller wipes it.
pub fn rawListHolds(text: []const u8, buf: []u8, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    var len: usize = 0;
    // A part of a file may begin inside a list.
    var i: usize = @intFromBool(std.mem.startsWith(u8, text, ","));
    while (i < text.len) {
        const from = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        const number = std.fmt.parseInt(u8, text[from..i], 10) catch null;
        if (number) |b| {
            buf[len] = b;
            len += 1;
            if (i + 1 < text.len and text[i] == ',' and std.ascii.isDigit(text[i + 1])) {
                i += 1;
                continue;
            }
        }
        if (len > 0 and holds(ctx, buf[0..len])) return true;
        len = 0;
        // Past what ended the numbers, and on to the next list.
        i = std.mem.indexOfAnyPos(u8, text, i, "[") orelse return false;
        i += 1;
    }
    return len > 0 and holds(ctx, buf[0..len]);
}

/// `bytes` as an escaped text with what `filter` takes out taken out of them, or null when that
/// is nothing. The caller wipes and frees it.
fn bytesWithout(filter: json.Filter, bytes: []const u8) error{OutOfMemory}!?[]u8 {
    const left = try filter.filter_fn(filter.ctx, filter.gpa, bytes) orelse return null;
    defer wipeFree(filter.gpa, left);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(filter.gpa);
    try escape(filter.gpa, &out, left);
    return try out.toOwnedSlice(filter.gpa);
}

fn wipeFree(gpa: std.mem.Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    gpa.free(bytes);
}

/// `text` with what `filter` takes out taken out of it, and of the bytes it stands for when it is
/// written as an escaped text is; null when that is nothing. The caller wipes and frees it.
pub fn textWithout(filter: json.Filter, text: []const u8) error{OutOfMemory}!?[]u8 {
    const plain = try filter.filter_fn(filter.ctx, filter.gpa, text);
    const now = plain orelse text;
    if (std.mem.indexOfScalar(u8, now, '\\') == null) return plain;
    errdefer if (plain) |p| wipeFree(filter.gpa, p);
    var bytes: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, bytes.items);
        bytes.deinit(filter.gpa);
    }
    if (!try unescape(filter.gpa, &bytes, now)) return plain;
    const left = try filter.filter_fn(filter.ctx, filter.gpa, bytes.items) orelse return plain;
    defer wipeFree(filter.gpa, left);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(filter.gpa);
    try escape(filter.gpa, &out, left);
    const owned = try out.toOwnedSlice(filter.gpa);
    if (plain) |p| wipeFree(filter.gpa, p);
    return owned;
}

/// What a value is written through: what is taken out of its texts, out of its lists of bytes,
/// and out of the names of its fields.
pub const Filters = struct {
    texts: ?json.Filter,
    lists: ?json.Filter,
    keys: ?json.Filter,
};

/// Writes the field `key` of `of`. A list of bytes that `filters.lists` takes something out of is
/// written as text, escaped, and a field that is not there yet then says so (`<key>_escaped`).
pub fn writeField(jw: *json.Stringify, of: *const std.json.ObjectMap, key: []const u8, v: Value, filters: Filters) json.Error!void {
    try writeKey(jw, key, filters.keys);
    if (!try writeValue(jw, v, filters)) return;
    const gpa = filters.lists.?.gpa;
    const said = std.mem.concat(gpa, u8, &.{ key, "_escaped" }) catch |err| switch (err) {
        error.OutOfMemory => return error.WriteFailed,
    };
    defer gpa.free(said);
    if (of.contains(said)) return;
    try writeKey(jw, said, null);
    try jw.write(true);
}

/// Writes the name of a field, through `filter` as a text is.
fn writeKey(jw: *json.Stringify, key: []const u8, filter: ?json.Filter) json.Error!void {
    var owned: ?[]u8 = null;
    if (filter) |f| owned = f.filter_fn(f.ctx, f.gpa, key) catch |err| switch (err) {
        error.OutOfMemory => return error.WriteFailed,
    };
    defer if (owned) |o| wipeFree(filter.?.gpa, o);
    try jw.beginObjectFieldRaw();
    try json.writeStringLiteral(jw.writer, owned orelse key);
    jw.endObjectFieldRaw();
}

/// Writes a value; true when a list of bytes in it, held by no field of its own, is now an escaped
/// text.
fn writeValue(jw: *json.Stringify, v: Value, filters: Filters) json.Error!bool {
    var escaped = false;
    switch (v) {
        .null => try jw.write(null),
        .bool => |b| try jw.write(b),
        .integer => |i| try jw.write(i),
        .float => |f| try jw.write(f),
        // A number JSON's reader keeps as it was written.
        .number_string => |s| try writeRaw(jw, s),
        .string => |s| try writeText(jw, s, filters.texts),
        .array => |a| {
            if (filters.lists) |f| if (isByteList(a.items)) {
                if (listWithout(f, a.items) catch |err| switch (err) {
                    error.OutOfMemory => return error.WriteFailed,
                }) |left| {
                    defer wipeFree(f.gpa, left);
                    try json.writeString(jw, left, null);
                    return true;
                }
            };
            try jw.beginArray();
            for (a.items) |item| escaped = try writeValue(jw, item, filters) or escaped;
            try jw.endArray();
        },
        .object => |o| {
            try jw.beginObject();
            var it = o.iterator();
            while (it.next()) |kv| try writeField(jw, &o, kv.key_ptr.*, kv.value_ptr.*, filters);
            try jw.endObject();
        },
    }
    return escaped;
}

fn writeRaw(jw: *json.Stringify, text: []const u8) json.Error!void {
    try jw.beginWriteRaw();
    try jw.writer.writeAll(text);
    jw.endWriteRaw();
}

/// Writes a text with what `filter` takes out taken out of it (`textWithout`).
fn writeText(jw: *json.Stringify, text: []const u8, filter: ?json.Filter) json.Error!void {
    const left = if (filter) |f| textWithout(f, text) catch |err| switch (err) {
        error.OutOfMemory => return error.WriteFailed,
    } else null;
    defer if (left) |l| wipeFree(filter.?.gpa, l);
    try json.writeString(jw, left orelse text, null);
}

/// The bytes `items` are, as `bytesWithout` gives them.
fn listWithout(filter: json.Filter, items: []const Value) error{OutOfMemory}!?[]u8 {
    const bytes = try filter.gpa.alloc(u8, items.len);
    defer wipeFree(filter.gpa, bytes);
    for (items, bytes) |*item, *b| b.* = @intCast(item.integer);
    return bytesWithout(filter, bytes);
}

/// The stored line `raw` with what `filter` takes out taken out of its lists of bytes, each then
/// an escaped text as the recorder writes one, made in `arena`; null when that is nothing. Its
/// texts are left as they are. A line of the engine's own, or one that does not read, is too.
pub fn withoutValuesInLists(arena: std.mem.Allocator, raw: []const u8, filter: json.Filter) error{OutOfMemory}!?[]const u8 {
    if (!hasNumberList(raw)) return null;
    const v = std.json.parseFromSliceLeaky(Value, arena, raw, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const line = switch (v) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return null,
    };
    if (json.isEngineSource(line) or !try listsLoseText(filter, v, 1)) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: json.Stringify = .{ .writer = &out.writer };
    _ = writeValue(&jw, v, .{ .texts = null, .lists = filter, .keys = null }) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.written();
}

/// Whether `filter` takes something out of a list of bytes in `v`. One nested deeper than any
/// line is checked is left to that check, which refuses it.
fn listsLoseText(filter: json.Filter, v: Value, depth: usize) error{OutOfMemory}!bool {
    if (depth > 32) return false;
    switch (v) {
        .array => |a| {
            if (isByteList(a.items)) {
                const left = try listWithout(filter, a.items) orelse return false;
                wipeFree(filter.gpa, left);
                return true;
            }
            for (a.items) |item| if (try listsLoseText(filter, item, depth + 1)) return true;
        },
        .object => |o| for (o.values()) |item| if (try listsLoseText(filter, item, depth + 1)) return true,
        .null, .bool, .integer, .float, .number_string, .string => {},
    }
    return false;
}

/// `bytes` as a stored line holds them in an escaped name: escaped, then as JSON writes a text,
/// with no quotes around it. The caller wipes and frees it.
pub fn escapedJson(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]u8 {
    var text: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, text.items);
        text.deinit(gpa);
    }
    try escape(gpa, &text, bytes);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    std.json.Stringify.encodeJsonStringChars(text.items, .{}, &out.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

/// `text`, or a copy in `arena` with what `filter` takes out taken out of it.
fn dupeWithout(arena: std.mem.Allocator, filter: json.Filter, text: []const u8) error{OutOfMemory}![]const u8 {
    const left = try textWithout(filter, text) orelse return text;
    defer wipeFree(filter.gpa, left);
    return arena.dupe(u8, left);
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
        const got = try shown(arena, key, null);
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

test "a value in a list of bytes is found in a file read in parts that overlap by the length it takes there, wherever a part ends" {
    const Has = struct {
        fn f(want: []const u8, in: []const u8) bool {
            return std.mem.indexOf(u8, in, want) != null;
        }
    };
    const value: []const u8 = "s3cr\xfet";
    const stored = "{\"seq\":12,\"path\":[47,115,51,99,114,254,116,255],\"n\":[300,1],\"m\":[]}";
    const list = "115,51,99,114,254,116";
    const at = std.mem.indexOf(u8, stored, list).?;
    var buf: [stored.len]u8 = undefined;
    for (0..stored.len) |from| for (from..stored.len + 1) |to| {
        const found = rawListHolds(stored[from..to], buf[0 .. to - from], value, Has.f);
        try testing.expectEqual(from <= at and to >= at + list.len, found);
    };
    // Another number in the list, or one that is no byte, is not the value.
    for ([_][]const u8{ "[115,51,99,114,254,16]", "[115,51,99,1140,254,116]", "[115,51,99],[114,254,116]", "115 51 99 114 254 116" }) |other| {
        try testing.expect(!rawListHolds(other, buf[0..other.len], value, Has.f));
    }
}

test "a line keeps all but the value in its lists of bytes, and one with none to take out is left as it is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Hide = struct {
        fn filter(_: *const anyopaque, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
            if (std.mem.indexOf(u8, text, "abc") == null) return null;
            return try std.mem.replaceOwned(u8, gpa, text, "abc", "PLACE");
        }
    };
    const filter: json.Filter = .{ .ctx = "", .filter_fn = Hide.filter, .gpa = testing.allocator };
    const head = "{\"v\":1,\"seq\":3,\"source\":{\"outside\":\"disk_tap\"},\"is\":\"fact\",\"kind\":\"file_change\",";
    const rest = ",\"size\":18446744073709551615,\"part\":1.5,\"text\":\"a\\n\\u202e\\\\ abc\",\"o\":{\"list\":[1,[2,3]],\"no\":null}}";
    const got = (try withoutValuesInLists(arena, head ++ "\"path\":[47,97,98,99,255]" ++ rest, filter)).?;
    try testing.expectEqualStrings(head ++ "\"path\":\"/PLACE\\\\xff\",\"path_escaped\":true" ++ rest, got);
    // No value; the engine's own line; a field twice, or no JSON, which whoever reads it finds.
    for ([_][]const u8{
        head ++ "\"path\":[47,97,98,255]" ++ rest,
        "{\"source\":{\"engine_event\":1},\"is\":\"fact\",\"list\":[97,98,99]}",
        "{\"path\":[97,98,99],\"path\":[97,98,99]}",
        "{\"path\":[97,98,99]",
    }) |line| try testing.expectEqual(@as(?[]const u8, null), try withoutValuesInLists(arena, line, filter));
}
