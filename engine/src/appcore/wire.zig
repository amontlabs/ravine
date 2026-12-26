//! Reads a value back from the JSON `io.json.write` writes of it: what a window asks of a presenter is
//! written as the engine's own calls are, and an event is read from a record's line.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const line_places = @import("line_places.zig");
const record_rows = @import("record_rows.zig");

const api = engine.api;
const json = io.json;
const Value = std.json.Value;

pub const Error = error{ Damaged, OutOfMemory };

/// Reads `text`, one JSON object, as a `T` in memory of `arena`. A field left out is its default, or null; a
/// field `T` does not have is damage: what asks for more than is known is never carried out in part. So is
/// one that nests deeper than a line of a record may.
pub fn parse(comptime T: type, arena: std.mem.Allocator, text: []const u8) Error!*T {
    const said: Value = .{ .object = try json.objectOf(arena, text) };
    if (record_rows.faultOf(said, record_rows.depth_max) != null) return error.Damaged;
    const out = try arena.create(T);
    try into(T, out, arena, said, .strict);
    return out;
}

const Fields = enum { strict, loose };

/// The value of `T` that `v` holds. A field `T` does not have is passed over.
pub fn read(comptime T: type, arena: std.mem.Allocator, v: Value) Error!T {
    var out: T = undefined;
    try into(T, &out, arena, v, .loose);
    return out;
}

/// Written in place: a call is thousands of bytes, and a worker's stack is small.
fn into(comptime T: type, out: *T, arena: std.mem.Allocator, v: Value, fields: Fields) Error!void {
    // A secret's value comes beside the JSON, in memory that is wiped, and never in it.
    if (T == api.SecretValue) return error.Damaged;
    if (T == Value) {
        out.* = v;
        return;
    }
    if (T == []const u8) {
        out.* = try arena.dupe(u8, try textOf(v));
        return;
    }
    if (T == api.HistoryId) {
        // As `json.writeHistory` writes one: a number read alone takes a sign, and other digits.
        const hex = try textOf(v);
        if (hex.len != 32) return error.Damaged;
        for (hex) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.Damaged;
        out.* = @fromBackingInt(std.fmt.parseInt(u128, hex, 16) catch return error.Damaged);
        return;
    }
    if (comptime isText(T)) {
        out.* = T.init(try textOf(v)) catch return error.Damaged;
        return;
    }
    if (comptime isList(T)) {
        const items = try line_places.itemsOf(v);
        if (items.len > out.items.len) return error.Damaged;
        out.len = @intCast(items.len);
        for (items, out.items[0..items.len]) |item, *to| try into(T.Item, to, arena, item, fields);
        return;
    }
    switch (@typeInfo(T)) {
        .void => switch (v) {
            .null => {},
            .bool, .integer, .float, .number_string, .string, .array, .object => return error.Damaged,
        },
        .bool => out.* = switch (v) {
            .bool => |b| b,
            .null, .integer, .float, .number_string, .string, .array, .object => return error.Damaged,
        },
        .int => out.* = try json.intOf(T, v),
        .@"enum" => |e| out.* = switch (e.mode) {
            .nonexhaustive => @fromBackingInt(try json.intOf(e.tag_type, v)),
            .exhaustive => std.meta.stringToEnum(T, try textOf(v)) orelse return error.Damaged,
        },
        .optional => |o| switch (v) {
            .null => out.* = null,
            .bool, .integer, .float, .number_string, .string, .array, .object => {
                var inner: o.child = undefined;
                try into(o.child, &inner, arena, v, fields);
                out.* = inner;
            },
        },
        .array => |a| {
            comptime std.debug.assert(a.child == u8);
            const hex = try textOf(v);
            if (hex.len != 2 * a.len) return error.Damaged;
            _ = std.fmt.hexToBytes(out, hex) catch return error.Damaged;
        },
        .pointer => |p| {
            const listed = try line_places.itemsOf(v);
            const items = try arena.alloc(p.child, listed.len);
            for (items, listed) |*to, from| try into(p.child, to, arena, from, fields);
            out.* = items;
        },
        .@"struct" => |s| {
            const o = try line_places.objectOf(v);
            var found: usize = 0;
            inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                if (o.get(name)) |field| {
                    found += 1;
                    try into(F, &@field(out.*, name), arena, field, fields);
                } else @field(out.*, name) = s.field_attrs[i].defaultValue(F) orelse switch (@typeInfo(F)) {
                    .optional => null,
                    else => if (F == api.SecretValue) .{} else return error.Damaged,
                };
            }
            switch (fields) {
                .strict => if (found != o.count()) return error.Damaged,
                .loose => {},
            }
        },
        .@"union" => |u| {
            const o = try line_places.objectOf(v);
            const tag = std.meta.stringToEnum(u.tag_type.?, try json.reqStr(o, "kind")) orelse return error.Damaged;
            switch (fields) {
                .strict => if (o.count() != 1 + @as(usize, @intFromBool(o.contains("data")))) return error.Damaged,
                .loose => {},
            }
            switch (tag) {
                inline else => |t| {
                    const F = @FieldType(T, @tagName(t));
                    if (F == void) {
                        switch (fields) {
                            .strict => if (o.contains("data")) return error.Damaged,
                            .loose => {},
                        }
                        out.* = @unionInit(T, @tagName(t), {});
                        return;
                    }
                    return intoUnionCase(T, @tagName(t), out, arena, o.get("data") orelse return error.Damaged, fields);
                },
            }
        },
        else => @compileError("no JSON form of " ++ @typeName(T)),
    }
}

/// Initializes one case of a union into a local before writing `out.*`, in its own frame so a debug
/// build never sums the payloads of all cases onto one stack frame.
noinline fn intoUnionCase(comptime T: type, comptime name: []const u8, out: *T, arena: std.mem.Allocator, v: Value, fields: Fields) Error!void {
    var inner: @FieldType(T, name) = undefined;
    try into(@FieldType(T, name), &inner, arena, v, fields);
    out.* = @unionInit(T, name, inner);
}

fn textOf(v: Value) error{Damaged}![]const u8 {
    return switch (v) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => error.Damaged,
    };
}

fn isText(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "text_kind"),
        else => false,
    };
}

fn isList(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "Item"),
        else => false,
    };
}

const testing = std.testing;

test "every call of the engine reads back from the JSON it is written as, and nothing else does" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{
        "{\"kind\":\"computers\",\"data\":{\"kind\":\"setup\",\"data\":{\"name\":\"a\",\"network_mode\":\"limited\",\"copy_in\":null}}}",
        "{\"kind\":\"network\",\"data\":{\"kind\":\"answer_ask\",\"data\":{\"computer\":3,\"fingerprint\":\"" ++ &@as([64]u8, @splat('a')) ++ "\",\"line\":2,\"action\":\"deny\",\"revision\":9}}}",
        "{\"kind\":\"network\",\"data\":{\"kind\":\"add_rule\",\"data\":{\"computer\":3,\"rule\":{\"id\":\"r\",\"action\":\"allow\",\"host\":\"\",\"method\":\"GET\",\"path\":\"/\",\"reason\":\"\",\"tool\":{\"kind\":\"equals\",\"data\":\"bash\"},\"extension\":\"\",\"service\":80,\"field\":{\"key\":\"k\",\"op\":\"prefix\",\"values\":[\"a\",\"b\"]}}}}}",
        "{\"kind\":\"checkpoints\",\"data\":{\"kind\":\"create\",\"data\":{\"computer\":18446744073709551615,\"label\":\"x\"}}}",
    }) |text| {
        const call = try parse(api.MutationCall, arena, text);
        try testing.expectEqualStrings(text, try json.alloc(arena, api.MutationCall, call));
    }
    const added = try parse(api.MutationCall, arena, "{\"kind\":\"secrets\",\"data\":{\"kind\":\"add\",\"data\":{\"name\":\"n\",\"allowed_hosts\":[\"a.dev\"]}}}");
    try testing.expectEqual(0, added.secrets.add.value.len);
    for ([_][]const u8{
        "{}",
        "{\"kind\":\"later\"}",
        "{\"kind\":\"links\",\"data\":{\"kind\":\"deny\",\"data\":{\"link\":-1}}}",
        "{\"kind\":\"links\",\"data\":{\"kind\":\"deny\",\"data\":{\"link\":1,\"why\":2}}}",
        "{\"kind\":\"links\",\"data\":{\"kind\":\"deny\",\"data\":{}}}",
        "{\"kind\":\"links\",\"also\":1,\"data\":{\"kind\":\"deny\",\"data\":{\"link\":1}}}",
        "{\"kind\":\"secrets\",\"data\":{\"kind\":\"add\",\"data\":{\"name\":\"n\",\"allowed_hosts\":[],\"value\":\"v\"}}}",
        "{\"kind\":\"computers\",\"data\":{\"kind\":\"setup\",\"data\":{\"name\":\"" ++ &@as([300]u8, @splat('a')) ++ "\",\"network_mode\":\"open\"}}}",
    }) |bad| try testing.expectError(error.Damaged, parse(api.MutationCall, arena, bad));
}

test "a history is read as it is written alone, and nothing that nests past what is read" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const Of = struct { history: ?api.HistoryId = null, any: Value = .null };
    try testing.expectEqual(0xab, @backingInt((try parse(Of, arena, "{\"history\":\"000000000000000000000000000000ab\"}")).history.?));
    for ([_][]const u8{
        "000000000000000000000000000000AB", "+00000000000000000000000000000ab", "0000000000000000_0000000000000ab", "-0000000000000000000000000000000",
        "0000000000000000000000000000000g", "00000000000000000000000000000ab",  "",
    }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        try testing.expectError(error.Damaged, parse(Of, arena, try std.fmt.allocPrint(arena, "{{\"history\":\"{s}\"}}", .{bad})));
    }
    const deep = @as([64]u8, @splat('[')) ++ @as([64]u8, @splat(']'));
    try testing.expectError(error.Damaged, parse(Of, arena, "{\"any\":" ++ deep ++ "}"));
    _ = try parse(Of, arena, "{\"any\":" ++ deep[1 .. deep.len - 1] ++ "}");
}

test "optional slices, nested optionals and unions read back whole under safe optimization" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const Target = struct {
        name: ?[]const u8 = null,
        data_dir: ?[]const u8 = null,
        nested: ??[]const u8 = null,
        ssh: ?struct { target: []const u8, remote_data: ?[]const u8 = null, remote_ravine: ?[]const u8 = null } = null,
        choice: union(enum) { empty, text: ?[]const u8 } = .empty,
    };
    const got = try parse(Target, arena, "{\"name\":\"srv\",\"data_dir\":\"/tmp/d\",\"nested\":\"deep\",\"ssh\":{\"target\":\"u@h\",\"remote_data\":\"/r/d\",\"remote_ravine\":\"/r/bin\"},\"choice\":{\"kind\":\"text\",\"data\":\"hi\"}}");
    try testing.expectEqualStrings("srv", got.name.?);
    try testing.expectEqualStrings("/tmp/d", got.data_dir.?);
    try testing.expectEqualStrings("deep", got.nested.?.?);
    try testing.expectEqualStrings("u@h", got.ssh.?.target);
    try testing.expectEqualStrings("/r/d", got.ssh.?.remote_data.?);
    try testing.expectEqualStrings("/r/bin", got.ssh.?.remote_ravine.?);
    try testing.expectEqualStrings("hi", got.choice.text.?);

    const cleared = try parse(Target, arena, "{\"name\":null,\"nested\":null,\"ssh\":null,\"choice\":{\"kind\":\"empty\"}}");
    try testing.expectEqual(null, cleared.name);
    try testing.expectEqual(null, cleared.data_dir);
    try testing.expectEqual(null, cleared.nested);
    try testing.expectEqual(null, cleared.ssh);
    try testing.expectEqual(.empty, cleared.choice);
    try testing.expectError(error.Damaged, parse(Target, arena, "{\"choice\":{\"kind\":\"empty\",\"data\":null}}"));
    try testing.expectError(error.Damaged, parse(Target, arena, "{\"choice\":{\"kind\":\"text\"}}"));
}
