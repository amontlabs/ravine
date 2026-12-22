//! The fields a source gave a line of the record, written with every value the engine keeps out
//! taken out of them (`search.Guard`), and a stored line handed out the same way.
//!
//! A name held as the list of its bytes (`named`) that a value is taken out of is written as
//! text, escaped, and the line says so. A digest of a name is never written as it was given
//! (`Guard.digestOf`).

const std = @import("std");
const io = @import("io");
const named = @import("named.zig");
const search = @import("search.zig");

const json = io.json;
const Value = std.json.Value;
const Fields = std.json.ObjectMap;
const Guard = search.Guard;

/// How fields are written.
const Writing = struct {
    guard: *const Guard,
    /// They are read from a stored line, to be handed out: a value in a text that is no escaped
    /// name stays in it, for the check that then refuses the answer.
    stored: bool = false,
    /// Set when what is written is not what was given.
    changed: bool = false,
};

/// Lines are shallow: a deeper one is not handed out.
const depth_max = 32;

const Error = json.Error || error{TooDeep};

/// Writes the field `key` of `of`, whose name is known to hold no value.
pub fn writeField(jw: *json.Stringify, of: *const Fields, key: []const u8, v: Value, guard: ?*const Guard) json.Error!void {
    if (guard) |g| {
        var w: Writing = .{ .guard = g };
        return field(jw, of, key, v, &w, 1) catch |err| switch (err) {
            error.WriteFailed, error.TooDeep => error.WriteFailed,
        };
    }
    try writeKey(jw, key);
    try jw.write(v);
}

/// The stored line `raw` as it is handed out, made in `arena`: with the values taken out of its
/// names, or null when that changes nothing. A line of the engine's own holds none, and one that
/// does not read is left to whoever reads it.
pub fn handedOut(arena: std.mem.Allocator, raw: []const u8, guard: *const Guard) error{OutOfMemory}!?[]const u8 {
    if (!mayChange(raw)) return null;
    const v = std.json.parseFromSliceLeaky(Value, arena, raw, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const line = switch (v) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return null,
    };
    if (json.isEngineSource(line)) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: json.Stringify = .{ .writer = &out.writer };
    var w: Writing = .{ .guard = guard, .stored = true };
    fields(&jw, &line, &w, 1) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.TooDeep => return null,
    };
    return if (w.changed) out.written() else null;
}

/// Whether `raw`, stored lines, may hold a name whose value shows only in another form than text:
/// a list of bytes, a text with an escape in it, or one that was cut.
pub fn mayChange(raw: []const u8) bool {
    return std.mem.indexOfScalar(u8, raw, '\\') != null or named.hasNumberList(raw) or std.mem.indexOf(u8, raw, "_cut\":true") != null;
}

/// The fields every line carries, which the recorder writes itself.
const envelope = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };

fn fields(jw: *json.Stringify, of: *const Fields, w: *Writing, depth: usize) Error!void {
    try jw.beginObject();
    var it = of.iterator();
    while (it.next()) |kv| {
        const own = depth == 1 and for (envelope) |e| {
            if (std.mem.eql(u8, kv.key_ptr.*, e)) break true;
        } else false;
        if (own) {
            try writeKey(jw, kv.key_ptr.*);
            try jw.write(kv.value_ptr.*);
        } else try field(jw, of, kv.key_ptr.*, kv.value_ptr.*, w, depth);
    }
    try jw.endObject();
}

fn field(jw: *json.Stringify, of: *const Fields, key: []const u8, v: Value, w: *Writing, depth: usize) Error!void {
    try writeKey(jw, key);
    if (!w.stored and std.mem.endsWith(u8, key, "_digest")) return digest(jw, v, w);
    const how: search.How = .{ .escaped = says(of, key, "_escaped"), .cut = says(of, key, "_cut") };
    if (!try value(jw, v, how, w, depth + 1)) return;
    if (how.escaped) return;
    const gpa = w.guard.filter.gpa;
    const said = std.mem.concat(gpa, u8, &.{ key, "_escaped" }) catch return error.WriteFailed;
    defer gpa.free(said);
    if (of.contains(said)) return;
    try writeKey(jw, said);
    try jw.write(true);
}

/// Whether the field `key` ++ `what` of `of` is true.
fn says(of: *const Fields, key: []const u8, comptime what: []const u8) bool {
    for (of.keys(), of.values()) |k, *v| {
        if (k.len != key.len + what.len or !std.mem.startsWith(u8, k, key) or !std.mem.endsWith(u8, k, what)) continue;
        return switch (v.*) {
            .bool => |b| b,
            .null, .integer, .float, .number_string, .string, .array, .object => false,
        };
    }
    return false;
}

/// A digest is written under the key of this data directory, or, where there is none to write it
/// with, as nothing: a cut name is then known by its text and its length.
fn digest(jw: *json.Stringify, v: Value, w: *Writing) Error!void {
    const written = switch (v) {
        .string => |s| w.guard.digestOf(s),
        .null, .bool, .integer, .float, .number_string, .array, .object => null,
    } orelse return jw.write(null);
    _ = try text(jw, &written, .{}, w);
}

fn writeKey(jw: *json.Stringify, key: []const u8) json.Error!void {
    try jw.beginObjectFieldRaw();
    try json.writeStringLiteral(jw.writer, key);
    jw.endObjectFieldRaw();
}

/// Writes a value; true when a list of bytes of it, held by no field of its own, is now an escaped
/// text.
fn value(jw: *json.Stringify, v: Value, how: search.How, w: *Writing, depth: usize) Error!bool {
    if (depth > depth_max) return error.TooDeep;
    switch (v) {
        .null => try jw.write(null),
        .bool => |b| try jw.write(b),
        .integer => |i| try jw.write(i),
        .float => |f| try jw.write(f),
        // A number JSON's reader keeps as it was written.
        .number_string => |s| {
            try jw.beginWriteRaw();
            try jw.writer.writeAll(s);
            jw.endWriteRaw();
        },
        .string => |s| try text(jw, s, how, w),
        .array => |a| {
            if (named.isByteList(a.items) and try listAsText(jw, a.items, how, w)) return true;
            var escaped = false;
            try jw.beginArray();
            for (a.items, 1..) |item, n| {
                // Of a list that was cut, the end is its last item's.
                const one: search.How = .{ .escaped = how.escaped, .cut = how.cut and n == a.items.len };
                escaped = try value(jw, item, one, w, depth + 1) or escaped;
            }
            try jw.endArray();
            return escaped;
        },
        .object => |o| try fields(jw, &o, w, depth),
    }
    return false;
}

fn text(jw: *json.Stringify, s: []const u8, how: search.How, w: *Writing) Error!void {
    const g = w.guard;
    const stays = w.stored and !how.escaped and (g.finds(s) catch return error.WriteFailed);
    const left = if (stays) null else g.clean(s, how) catch |err| switch (err) {
        error.OutOfMemory => return error.WriteFailed,
    };
    defer if (left) |l| search.wipeFree(g.filter.gpa, l);
    if (left != null) w.changed = true;
    try json.writeString(jw, left orelse s, null);
}

/// Writes the bytes `items` as an escaped text when a value is taken out of it; false, and
/// nothing written, when there is none.
fn listAsText(jw: *json.Stringify, items: []const Value, how: search.How, w: *Writing) Error!bool {
    const g = w.guard;
    const left = blk: {
        const escaped = named.escapedList(g.filter.gpa, items) catch return error.WriteFailed;
        defer search.wipeFree(g.filter.gpa, escaped);
        break :blk g.clean(escaped, .{ .escaped = true, .cut = how.cut }) catch return error.WriteFailed;
    } orelse return false;
    defer search.wipeFree(g.filter.gpa, left);
    w.changed = true;
    try json.writeString(jw, left, null);
    return true;
}
