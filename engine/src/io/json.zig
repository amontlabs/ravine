//! The one JSON encoder for what the engine and its client write as text: record lines, receipt
//! exports and the answers of the C interface (`engine-client`: encode, never concatenate). It
//! walks the protocol's types: bounded text becomes a string, a bounded list an array, an id a
//! number, a history id 32 hex digits, a hash 64 hex digits, a word of the state its name, a
//! union an object whose `kind` names its case and whose `data` holds its payload.

const std = @import("std");
const api = @import("engine").api;
const printable = @import("printable.zig");

pub const Stringify = std.json.Stringify;
pub const Error = Stringify.Error;

fn isText(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "capacity") and !@hasDecl(T, "Item") and @hasField(T, "bytes");
}

fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "capacity") and @hasDecl(T, "Item");
}

pub fn writeHex(jw: *Stringify, bytes: []const u8) Error!void {
    const hex_chars = "0123456789abcdef";
    var buf: [130]u8 = undefined;
    std.debug.assert(bytes.len * 2 <= 128);
    buf[0] = '"';
    for (bytes, 0..) |b, i| {
        buf[1 + i * 2] = hex_chars[b >> 4];
        buf[2 + i * 2] = hex_chars[b & 0x0f];
    }
    buf[1 + bytes.len * 2] = '"';
    try jw.beginWriteRaw();
    try jw.writer.writeAll(buf[0 .. 2 + bytes.len * 2]);
    jw.endWriteRaw();
}

pub fn writeHistory(jw: *Stringify, h: api.HistoryId) Error!void {
    return writeHex(jw, &std.mem.toBytes(std.mem.nativeToBig(u128, @backingInt(h))));
}

/// Rewrites the text of string values before they are written, to take out what must never be
/// written down. Only string values pass through it: keys, numbers and the words of the state
/// are never touched, so the JSON stays whole.
pub const Filter = struct {
    ctx: *const anyopaque,
    /// `text` with what must not be written taken out, in memory from `gpa` that the caller
    /// wipes and frees, or null when nothing in it changes.
    filter_fn: *const fn (ctx: *const anyopaque, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]u8,
    gpa: std.mem.Allocator,
};

/// Writes a string value, through `filter` when there is one: always a JSON string of valid
/// UTF-8, every control character, DEL, C1 control and invisible character escaped as
/// `\uXXXX`, and every byte that is not UTF-8 written as U+FFFD, so that no text reaches a
/// terminal or a reader of the JSON as a command, and none is written as an array of numbers.
pub fn writeString(jw: *Stringify, text: []const u8, filter: ?Filter) Error!void {
    if (filter) |f| {
        const changed = f.filter_fn(f.ctx, f.gpa, text) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
        };
        if (changed) |owned| {
            defer {
                std.crypto.secureZero(u8, owned);
                f.gpa.free(owned);
            }
            return writeSafe(jw, owned);
        }
    }
    try writeSafe(jw, text);
}

fn writeSafe(jw: *Stringify, text: []const u8) Error!void {
    try jw.beginWriteRaw();
    try writeStringLiteral(jw.writer, text);
    jw.endWriteRaw();
}

/// `text` as a JSON string, quotes and all, as `writeString` writes it.
pub fn writeStringLiteral(w: *std.Io.Writer, text: []const u8) Error!void {
    try w.writeByte('"');
    var it: printable.Iterator = .{ .bytes = text };
    while (true) {
        const run = it.plain(.{ .escape_json_quotes = true });
        if (run.len > 0) try w.writeAll(run);
        switch (it.next() orelse break) {
            .byte => try w.writeAll("\\ufffd"),
            .char => |c| switch (c.cp) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0x08 => try w.writeAll("\\b"),
                0x0c => try w.writeAll("\\f"),
                else => if (printable.isShown(c.cp)) try w.writeAll(c.bytes) else try printable.writeJsonEscape(w, c.cp),
            },
        }
    }
    try w.writeByte('"');
}

/// Writes `v` as one JSON value.
pub fn write(jw: *Stringify, comptime T: type, v: *const T) Error!void {
    return writeFiltered(jw, T, v, null);
}

/// Writes `v` as one JSON value, its string values through `filter`.
pub fn writeFiltered(jw: *Stringify, comptime T: type, v: *const T, filter: ?Filter) Error!void {
    if (T == api.HistoryId) return writeHistory(jw, v.*);
    if (comptime isText(T)) return writeString(jw, v.slice(), filter);
    if (comptime isList(T)) {
        try jw.beginArray();
        for (v.constSlice()) |*item| try writeFiltered(jw, T.Item, item, filter);
        return jw.endArray();
    }
    switch (@typeInfo(T)) {
        .void => try jw.write(null),
        .bool, .int => try jw.write(v.*),
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => try jw.write(@backingInt(v.*)),
            .exhaustive => try jw.write(@tagName(v.*)),
        },
        .optional => |o| if (v.*) |*inner| try writeFiltered(jw, o.child, inner, filter) else try jw.write(null),
        .array => |a| if (a.child == u8) {
            try writeHex(jw, v);
        } else {
            try jw.beginArray();
            for (v) |*item| try writeFiltered(jw, a.child, item, filter);
            try jw.endArray();
        },
        .@"struct" => {
            try jw.beginObject();
            try writeFieldsFiltered(jw, T, v, filter);
            try jw.endObject();
        },
        .@"union" => {
            try jw.beginObject();
            try writeUnionFieldsFiltered(jw, T, v, filter);
            try jw.endObject();
        },
        else => @compileError("no JSON form for " ++ @typeName(T)),
    }
}

/// Writes the fields of a struct into an object already begun.
pub fn writeFields(jw: *Stringify, comptime T: type, v: *const T) Error!void {
    return writeFieldsFiltered(jw, T, v, null);
}

pub fn writeFieldsFiltered(jw: *Stringify, comptime T: type, v: *const T, filter: ?Filter) Error!void {
    const s = @typeInfo(T).@"struct";
    inline for (s.field_names, s.field_types) |name, F| {
        try jw.objectField(name);
        try writeFiltered(jw, F, &@field(v.*, name), filter);
    }
}

/// Writes `"kind"`, the name of a union's case, and `"data"`, its payload, into an object
/// already begun. A case with no payload has no `"data"`. The payload has an object of its own,
/// so a field of it named `kind` never repeats the case's.
pub fn writeUnionFields(jw: *Stringify, comptime T: type, v: *const T) Error!void {
    return writeUnionFieldsFiltered(jw, T, v, null);
}

pub fn writeUnionFieldsFiltered(jw: *Stringify, comptime T: type, v: *const T, filter: ?Filter) Error!void {
    const u = @typeInfo(T).@"union";
    const Tag = u.tag_type.?;
    // Read apart, so a large union is never copied onto the stack (`api.tagOf`).
    const tag = api.tagOf(T, v);
    try jw.objectField("kind");
    try jw.write(@tagName(tag));
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(Tag, name)) {
            switch (@typeInfo(F)) {
                .void => {},
                else => {
                    try jw.objectField("data");
                    try writeFiltered(jw, F, api.constCaseOf(T, name, v), filter);
                },
            }
        }
    }
}

/// The version of the form of every JSON object the client writes, the C interface's answers
/// and `ravine --json`'s lines: the protocol's own. A record line keeps the record's version.
pub const form_version: u16 = api.version;

/// Writes `v` as one JSON object with its version first, `"v":10`: then a struct's fields, a
/// union's `kind` and `data`, or any other value under `value`. The C interface hands out what
/// it writes, and `ravine --json` prints it, so the app and the command read the same objects.
pub fn writeVersioned(jw: *Stringify, comptime T: type, v: *const T) Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(form_version);
    switch (@typeInfo(T)) {
        .@"struct" => try writeFields(jw, T, v),
        .@"union" => try writeUnionFields(jw, T, v),
        .void, .bool, .int, .@"enum", .optional, .array, .pointer, .float => {
            try jw.objectField("value");
            try write(jw, T, v);
        },
        .type, .noreturn, .comptime_float, .comptime_int, .undefined, .null, .error_union, .error_set => @compileError("no versioned object holds a " ++ @typeName(T)),
        .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no versioned object holds a " ++ @typeName(T)),
    }
    try jw.endObject();
}

/// Encodes `v` as one JSON value into memory the caller frees.
pub fn alloc(gpa: std.mem.Allocator, comptime T: type, v: *const T) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    write(&jw, T, v) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}

/// Writes the RFC 3339 form of a wall-clock time, with nanoseconds, in UTC.
pub fn rfc3339(buf: *[30]u8, wall_ns: i64) []const u8 {
    const ns: u64 = if (wall_ns < 0) 0 else @intCast(wall_ns);
    const secs = ns / std.time.ns_per_s;
    const frac = ns % std.time.ns_per_s;
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}Z", .{
        yd.year,
        md.month.numeric(),
        @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
        frac,
    }) catch |err| switch (err) {
        error.NoSpaceLeft => buf[0..0],
    };
}

/// Reads back a time written by `rfc3339`: exactly its form, digits only, a real date and time
/// of the UTC calendar between 1970 and the last nanosecond an `i64` holds. Anything else is
/// null, never a panic and never another instant.
pub fn parseRfc3339(s: []const u8) ?i64 {
    if (s.len != 30 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != '.' or s[29] != 'Z') return null;
    const year = digits(s[0..4]) orelse return null;
    const month = digits(s[5..7]) orelse return null;
    const mday = digits(s[8..10]) orelse return null;
    const hour = digits(s[11..13]) orelse return null;
    const minute = digits(s[14..16]) orelse return null;
    const second = digits(s[17..19]) orelse return null;
    const frac = digits(s[20..29]) orelse return null;
    if (year < 1970 or month < 1 or month > 12) return null;
    const y: std.time.epoch.Year = @intCast(year);
    const m: std.time.epoch.Month = @fromBackingInt(@as(u4, @intCast(month)));
    if (mday < 1 or mday > std.time.epoch.getDaysInMonth(y, m)) return null;
    if (hour > 23 or minute > 59 or second > 59 or frac >= std.time.ns_per_s) return null;
    // Howard Hinnant's O(1) civil-from-days formula (year >= 1970, so y_adj >= 1969 >= 0).
    const y_adj: u64 = year - @intFromBool(month <= 2);
    const era: u64 = y_adj / 400;
    const yoe: u64 = y_adj - era * 400;
    const m_adj: u64 = if (month > 2) month - 3 else month + 9;
    const doy: u64 = (153 * m_adj + 2) / 5 + mday - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    const days: u128 = era * 146097 + doe - 719468;
    const secs: u128 = ((days * 24 + hour) * 60 + minute) * 60 + second;
    return std.math.cast(i64, secs * std.time.ns_per_s + frac);
}

/// The number written in `s`, of ASCII digits only.
fn digits(s: []const u8) ?u64 {
    var n: u64 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
        n = n * 10 + (ch - '0');
    }
    return n;
}

/// The JSON object `text` is, in memory of `a`. Read through `std.json.Value` rather than into a struct,
/// so `libravine_client.a` does not pull in `f128` compiler-rt symbols from `sliceToInt`.
pub fn objectOf(a: std.mem.Allocator, text: []const u8) error{ Damaged, OutOfMemory }!std.json.ObjectMap {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow, error.InvalidCharacter, error.UnexpectedToken, error.InvalidNumber, error.InvalidEnumTag => return error.Damaged,
        error.DuplicateField, error.UnknownField, error.MissingField, error.LengthMismatch, error.SyntaxError => return error.Damaged,
        error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong => return error.Damaged,
    };
    return switch (root) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => error.Damaged,
    };
}

/// The string `obj` must hold under `key`.
pub fn reqStr(obj: std.json.ObjectMap, key: []const u8) error{Damaged}![]const u8 {
    const val = obj.get(key) orelse return error.Damaged;
    return switch (val) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => error.Damaged,
    };
}

/// The whole number of type `T` that `obj` must hold under `key`.
pub fn reqInt(comptime T: type, obj: std.json.ObjectMap, key: []const u8) error{Damaged}!T {
    return intOf(T, obj.get(key) orelse return error.Damaged);
}

/// The whole number of type `T` that `v` must be.
pub fn intOf(comptime T: type, v: std.json.Value) error{Damaged}!T {
    return switch (v) {
        .integer => |n| std.math.cast(T, n) orelse error.Damaged,
        // One past an `i64`.
        .number_string => |n| std.fmt.parseInt(T, n, 10) catch error.Damaged,
        .null, .bool, .float, .string, .array, .object => error.Damaged,
    };
}

/// Whether the record line `line` was written of an event of the engine, as the app's
/// `RecordLine` reads its source: an object whose `engine_event` is the event's number, an
/// integer of a `u64`, with at most a `history` beside it, written as `writeHistory` writes one:
/// 32 lowercase hex digits. Any other key, an `engine_event` that is no such number, `null` among
/// them, or a `history` of other text is not the engine.
pub fn isEngineSource(line: std.json.ObjectMap) bool {
    const source = switch (line.get("source") orelse return false) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return false,
    };
    const is_number = switch (source.get("engine_event") orelse return false) {
        .integer => |n| n >= 0,
        .number_string => |s| if (std.fmt.parseInt(u64, s, 10)) |_| true else |_| false,
        .null, .bool, .float, .string, .array, .object => false,
    };
    if (!is_number) return false;
    var it = source.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (std.mem.eql(u8, key, "engine_event")) continue;
        if (!std.mem.eql(u8, key, "history")) return false;
        const text = switch (e.value_ptr.*) {
            .string => |s| s,
            .null, .bool, .integer, .float, .number_string, .array, .object => return false,
        };
        if (!isHistoryHex(text)) return false;
    }
    return true;
}

/// Whether `text` is a history id as `writeHistory` writes it: 32 digits of `0-9a-f`.
fn isHistoryHex(text: []const u8) bool {
    if (text.len != 32) return false;
    for (text) |c| {
        const digit = c >= '0' and c <= '9';
        const letter = c >= 'a' and c <= 'f';
        if (!digit and !letter) return false;
    }
    return true;
}

/// Whether the texts in `line`, which is JSON, read as `typed` somewhere. A space in it is also the way from
/// one text of a list to the next, as a command's arguments are read: `"npm","install"`. A quote and a
/// backslash stand behind a backslash there.
pub fn holdsText(line: []const u8, typed: []const u8) bool {
    if (std.mem.indexOfAny(u8, typed, " \"\\") == null) return false;
    return for (0..line.len) |from| {
        if (typed[0] == ' ' and from >= 3 and
            std.mem.eql(u8, line[from - 3 .. from], "\",\"") and
            std.mem.startsWith(u8, line[from..], "\",\"")) continue;
        var rest = line[from..];
        for (typed, 0..) |t, i| {
            if (t == ' ') if (nextText(rest)) |next| {
                rest = next;
                continue;
            };
            const stored = switch (t) {
                '"' => "\\\"",
                '\\' => "\\\\",
                else => typed[i..][0..1],
            };
            if (!std.ascii.startsWithIgnoreCase(rest, stored)) break;
            rest = rest[stored.len..];
        } else break true;
    } else false;
}

/// Where the next text of a list starts, when `line` starts where one ends; null when it does not, and when
/// what comes next is the name of a field. An empty text is passed over, as where a command is shown.
fn nextText(line: []const u8) ?[]const u8 {
    var rest = line;
    while (std.mem.startsWith(u8, rest, "\",\"")) rest = rest[3..];
    if (rest.len == line.len) return null;
    var end: usize = 0;
    while (end < rest.len and rest[end] != '"') end += if (rest[end] == '\\') 2 else 1;
    return if (std.mem.startsWith(u8, rest[@min(end, rest.len)..], "\":")) null else rest;
}

test "a source is the engine's only as the app reads one: an event's number and a history of 32 lowercase hex digits, nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { source: []const u8, engine: bool };
    for ([_]Case{
        .{ .source = "{\"engine_event\":3}", .engine = true },
        .{ .source = "{\"engine_event\":0,\"history\":\"0123456789abcdef0123456789abcdef\"}", .engine = true },
        .{ .source = "{\"history\":\"0123456789abcdef0123456789abcdef\",\"engine_event\":7}", .engine = true },
        .{ .source = "{\"engine_event\":18446744073709551615}", .engine = true },
        // A history of other text than `writeHistory` writes.
        .{ .source = "{\"engine_event\":3,\"history\":\"00\"}", .engine = false },
        .{ .source = "{\"engine_event\":3,\"history\":\"0123456789ABCDEF0123456789abcdef\"}", .engine = false },
        .{ .source = "{\"engine_event\":3,\"history\":\"0123456789abcdef0123456789abcdeg\"}", .engine = false },
        .{ .source = "{\"engine_event\":3,\"history\":\"0123456789abcdef0123456789abcdef0\"}", .engine = false },
        .{ .source = "{\"engine_event\":3,\"history\":7}", .engine = false },
        .{ .source = "{\"engine_event\":3,\"history\":null}", .engine = false },
        // A key beside the event's number.
        .{ .source = "{\"engine_event\":3,\"outside\":\"boundary\"}", .engine = false },
        .{ .source = "{\"engine_event\":3,\"history\":\"0123456789abcdef0123456789abcdef\",\"x\":1}", .engine = false },
        // No event's number.
        .{ .source = "{\"engine_event\":null}", .engine = false },
        .{ .source = "{\"engine_event\":\"3\"}", .engine = false },
        .{ .source = "{\"engine_event\":-1}", .engine = false },
        .{ .source = "{\"engine_event\":1.5}", .engine = false },
        .{ .source = "{\"engine_event\":3.0}", .engine = false },
        .{ .source = "{\"engine_event\":3e0}", .engine = false },
        .{ .source = "{\"engine_event\":3E0}", .engine = false },
        .{ .source = "{\"engine_event\":-0}", .engine = false },
        .{ .source = "{\"engine_event\":-0.0}", .engine = false },
        .{ .source = "{\"engine_event\":18446744073709551616}", .engine = false },
        .{ .source = "{\"history\":\"0123456789abcdef0123456789abcdef\"}", .engine = false },
        .{ .source = "{\"outside\":\"recorder\"}", .engine = false },
        .{ .source = "\"engine\"", .engine = false },
        .{ .source = "null", .engine = false },
    }) |case| {
        const text = try std.fmt.allocPrint(arena, "{{\"is\":\"fact\",\"source\":{s}}}", .{case.source});
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        std.testing.expectEqual(case.engine, isEngineSource(v.object)) catch |err| {
            std.debug.print("source {s}\n", .{case.source});
            return err;
        };
    }
    // A line with no source at all.
    try std.testing.expect(!isEngineSource(.empty));
}

test "a union, a history and a time" {
    const gpa = std.testing.allocator;
    const ev: api.Event = .{ .computer_state = .{ .computer = @fromBackingInt(3), .state = .running } };
    const s = try alloc(gpa, api.Event, &ev);
    defer gpa.free(s);
    try std.testing.expectEqualStrings("{\"kind\":\"computer_state\",\"data\":{\"computer\":3,\"state\":\"running\",\"pause_cause\":null}}", s);
    // A payload's own `kind` never repeats the case's.
    const op: api.Event = .{ .operation_started = .{ .op = @fromBackingInt(1), .computer = null, .kind = .setup, .holds_computer = true } };
    const os = try alloc(gpa, api.Event, &op);
    defer gpa.free(os);
    try std.testing.expectEqualStrings("{\"kind\":\"operation_started\",\"data\":{\"op\":1,\"computer\":null,\"kind\":\"setup\",\"holds_computer\":true}}", os);

    const h: api.HistoryId = @fromBackingInt(0xabc);
    const hs = try alloc(gpa, api.HistoryId, &h);
    defer gpa.free(hs);
    try std.testing.expectEqualStrings("\"00000000000000000000000000000abc\"", hs);

    var buf: [30]u8 = undefined;
    const t = rfc3339(&buf, 1_764_357_641_123_456_789);
    try std.testing.expectEqualStrings("2025-11-28T19:20:41.123456789Z", t);
    try std.testing.expectEqual(@as(?i64, 1_764_357_641_123_456_789), parseRfc3339(t));
}

test "a time that is not a real instant of the clock is refused, never a panic" {
    // Past the year 2262, nanoseconds since 1970 overflow 64 bits.
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2555-01-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("9999-12-31T23:59:59.999999999Z"));
    // Days, hours, minutes and seconds that no calendar has.
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-02-31T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2025-02-29T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T99:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T24:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T00:60:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T00:00:60.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-13-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-00-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-00T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("1969-12-31T23:59:59.999999999Z"));
    // Only digits: no sign, no separator.
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("+202-01-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T00:00:00.000_00000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T00:00:00.-00000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T0 :00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("9999-99-99T99:99:99.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339(""));

    // Every edge that is real reads back to the time written.
    try std.testing.expectEqual(@as(?i64, 0), parseRfc3339("1970-01-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, 951_782_400_000_000_000), parseRfc3339("2000-02-29T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), parseRfc3339("2262-04-11T23:47:16.854775807Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2262-04-11T23:47:16.854775808Z"));
    var buf: [30]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(3);
    for (0..2000) |_| {
        const t = prng.random().intRangeAtMost(i64, 0, std.math.maxInt(i64));
        try std.testing.expectEqual(@as(?i64, t), parseRfc3339(rfc3339(&buf, t)));
    }
}

test "a string is written as JSON of valid UTF-8 that shows no control or invisible character" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try jw.beginArray();
    for ([_][]const u8{
        "ok\xffbad",              "c1:\xc2\x9b",         "bidi:\u{202e}",       "del:\x7f",
        "esc:\x1b \"q\" \\ \n\t", "tag:\u{e0041}",       "caf\u{e9} \u{1f600}", "cut:\xe2\x80",
        "zw:\u{200b}\u{feff}",    "ls:\u{2028}\u{2029}", "shy:\u{ad}",
    }) |text| try writeString(&jw, text, null);
    try jw.endArray();
    try std.testing.expectEqualStrings(
        \\["ok\ufffdbad","c1:\u009b","bidi:\u202e","del:\u007f","esc:\u001b \"q\" \\ \n\t","tag:\udb40\udc41","café 😀","cut:\ufffd\ufffd","zw:\u200b\ufeff","ls:\u2028\u2029","shy:\u00ad"]
    , aw.written());
    // A Text of the protocol goes the same way.
    const label = try api.Label.init("x\xc2\x9by");
    const out = try alloc(gpa, api.Label, &label);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("\"x\\u009by\"", out);
}

test "holdsText matches multiword JSON string arrays, escaped quotes and backslashes, and skips field names" {
    const line = "{\"argv\":[\"npm\",\"install\",\"\",\"say \\\"hi\\\"\",\"C:\\\\tmp\"],\"op\":\"exec\",\"next\":\"val\"}";
    try std.testing.expect(holdsText(line, "npm install"));
    try std.testing.expect(holdsText(line, "NPM Install say \"hi\" c:\\TMP"));
    try std.testing.expect(holdsText(line, "say \"hi\""));
    try std.testing.expect(holdsText(line, "C:\\tmp"));
    try std.testing.expect(!holdsText(line, "npm  install"));
    try std.testing.expect(!holdsText(line, "exec next"));
    try std.testing.expect(!holdsText(line, "npm"));
}
