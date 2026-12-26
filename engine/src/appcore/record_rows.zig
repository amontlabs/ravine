//! What each stored line of a record is, for whatever shows it: what it is shown as, how the connection it
//! tells of went, and which line it is of its helper's sources, by the rules the engine makes its receipts
//! with. A line no version of the record holds is said to be none, with its start written so that nothing
//! in it can pass for something else on a screen.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const receipts = @import("receipts");

const api = engine.api;
const json = io.json;
const printable = io.printable;
const tap = receipts.tap;
const Line = receipts.Line;

/// The versions of a line read: a source inside a computer writes the second, and nothing else does.
const version_min = 1;
const version_inside = 2;
/// The deepest nesting read: the record's own forms nest a few levels.
pub const depth_max = 64;
/// How many characters of a line that is none are shown, and read aloud.
const shown_max = 2_000;
const spoken_max = 200;
/// The memory kept from one line of a page to the next: a page has thousands.
pub const line_memory = 64 * 1024;

/// A line read. What is null is left out of the answer.
pub const Row = struct {
    seq: u64,
    time_ns: i64,
    /// What it is shown as, and the kind a query asks for it by.
    shown: api.Shown,
    query: api.RecordKind,
    /// Of a line of the disk's gaps: it says a log was written back, and that nothing is missing.
    written_back: ?bool = null,
    /// Of a connection that reached no host: how it ended.
    outcome: ?receipts.Outcome = null,
    /// It is the mark of a checkpoint's moment, a word of Ravine's to itself (`tap.isMark`).
    moment: ?bool = null,
    /// It says where other lines belong: a host keeps it to ask (`line_places`, `receipt_cut`).
    tells: ?bool = null,
    /// Of a line of a helper's source that names the checkpoint it came after.
    place: ?Place = null,
    /// Of the line of a computer added: where it came from, when the line says.
    origin: ?Origin = null,

    fn of(l: *const Line, scope: ?u64) Row {
        const kind = receipts.kindOf(l);
        const moment = tap.isMark(l);
        return .{
            .seq = l.seq,
            .time_ns = l.time_ns,
            .shown = kind.shown(!l.is_fact, receipts.fromEngine(l)),
            .query = kind.queryKind(!l.is_fact),
            .written_back = switch (kind) {
                .log_written_back => true,
                .model_call, .tool_call, .file_change, .host_reached, .gap, .disk_gap, .silence, .report, .other, .control, .event, .mark, .caller, .keychain_store, .first_seen_host, .lookup, .handshake_failed, .request_refused, .foreign_credential, .secret_swapped, .placeholder_seen, .request, .reply_refused, .request_body_not_read, .reply_cut, .secret_removed, .reply, .reply_rewritten, .websocket, .network, .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut, .service, .service_call, .header_set, .header_removed, .service_reconnected => null,
            },
            .outcome = switch (switch (kind) {
                .host_reached => receipts.connectionOutcome(l),
                .model_call, .tool_call, .file_change, .gap, .disk_gap, .silence, .report, .other, .control, .event, .mark, .caller, .keychain_store, .log_written_back, .first_seen_host, .lookup, .handshake_failed, .request_refused, .foreign_credential, .secret_swapped, .placeholder_seen, .request, .reply_refused, .request_body_not_read, .reply_cut, .secret_removed, .reply, .reply_rewritten, .websocket, .network, .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut, .service, .service_call, .header_set, .header_removed, .service_reconnected => receipts.Outcome.reached,
            }) {
                .reached => null,
                .refused, .failed => |o| o,
            },
            .moment = if (moment) true else null,
            .place = if (moment) null else .of(l),
            .origin = if (receipts.fromEngine(l) and std.mem.eql(u8, l.kind, "computer_added")) .of(l, scope orelse 0) else null,
        };
    }
};

/// Where a line of a helper's source says it belongs: every line of one place is of the same receipts, but
/// for those the record held before.
pub const Place = struct {
    source: tap.Which,
    count: ?u64 = null,
    since: u64,

    fn of(l: *const Line) ?Place {
        return .{
            .source = tap.Which.of(l) orelse return null,
            .count = if (receipts.countedOf(l)) |c| c.count else null,
            .since = receipts.intField(l.object, "since") orelse return null,
        };
    }
};

/// Where a computer came from: set up from nothing, or forked from another at its checkpoint.
pub const Origin = union(enum) {
    set_up,
    fork: Fork,

    pub const Fork = struct { computer: u64, checkpoint: u64 };

    /// Null when the line does not say, or is damage.
    fn of(l: *const Line, own: u64) ?Origin {
        const said = receipts.Origin.of(l, own) catch |err| switch (err) {
            error.Damaged => return null,
        };
        return switch (said) {
            .set_up => .set_up,
            .fork => |f| .{ .fork = .{ .computer = f.computer, .checkpoint = f.checkpoint } },
            .fork_of_unnamed, .unsaid => null,
        };
    }
};

/// Whether `l` says where other lines belong, or that lines are missing.
fn tells(l: *const Line) bool {
    if (tap.isMark(l)) return true;
    if (receipts.fromOutside(l, "disk_tap")) return std.mem.eql(u8, l.kind, "disk_gap");
    if (!receipts.fromEngine(l) and !receipts.fromOutside(l, "recorder")) return false;
    return !std.mem.eql(u8, l.kind, "control") and tap.Taps.reads(l.kind, !l.is_fact);
}

/// A line that is none. What is null is left out of the answer.
pub const Unread = struct {
    /// Why, for a log: never what the line holds.
    unreadable: []const u8,
    /// The version it says it is of, when that is one not read.
    v: ?i64 = null,
    /// Its number, when it is an object that still names one. Nothing else is taken from it.
    seq: ?u64 = null,
    /// The line before it, and which of those with no number after that line it is.
    after: ?u64 = null,
    ordinal: u64 = 0,
    text: []const u8 = "",
    text_more: usize = 0,
    spoken: []const u8 = "",
    spoken_more: usize = 0,

    /// The same, with the start of its line, `raw`.
    fn saying(none: *const Unread, arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!Unread {
        var out = none.*;
        out.text, out.text_more = try startOf(arena, raw, shown_max);
        out.spoken, out.spoken_more = try startOf(arena, raw, spoken_max);
        return out;
    }
};

/// One stored line read.
pub const Read = union(enum) {
    /// `scope`: the computer whose record it is of; null for the engine's own.
    line: struct { row: Row, line: Line, scope: ?u64 },
    none: Unread,
};

/// Reads the lines of a record in their order, and places those that name no number.
pub const Reader = struct {
    /// The last line that named its number, or the one the read goes on after.
    after: ?u64,
    /// How many that name none came after it.
    ordinal: u64 = 0,

    /// Reads one line, in memory of `arena`. The text of one that is none is left to `write`.
    pub fn next(r: *Reader, arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!Read {
        var out = try read(arena, raw);
        const seq = switch (out) {
            .line => |*l| l.row.seq,
            .none => |*none| none: {
                none.after = r.after;
                if (none.seq == null) none.ordinal = r.ordinal;
                break :none none.seq;
            },
        };
        r.ordinal = if (seq == null) r.ordinal + 1 else 0;
        r.after = seq orelse r.after;
        return out;
    }
};

/// Writes a row for each line of `lines` that is not empty, in order, one per line. `after`: the line the
/// read went on after, which places one that names no number.
pub fn write(gpa: std.mem.Allocator, w: *std.Io.Writer, lines: []const u8, after: ?u64) error{ OutOfMemory, WriteFailed }!void {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    var reader: Reader = .{ .after = after };
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        // False when no memory could be kept for the next line, which finds its own.
        _ = state.reset(.{ .retain_with_limit = line_memory });
        const arena = state.allocator();
        var jw: json.Stringify = .{ .writer = w, .options = .{ .emit_null_optional_fields = false } };
        switch (try reader.next(arena, raw)) {
            .line => |l| try jw.write(l.row),
            .none => |*none| try jw.write(try none.saying(arena, raw)),
        }
        try w.writeByte('\n');
    }
}

/// Why `raw`, one stored line, is none, and its start: null for one that reads. Its place is left out.
pub fn unreadOf(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?Unread {
    return switch (try read(arena, raw)) {
        .line => null,
        .none => |*none| try none.saying(arena, raw),
    };
}

/// Reads one line, held to what the recorder writes.
fn read(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!Read {
    if (!std.unicode.utf8ValidateSlice(raw)) return .{ .none = .{ .unreadable = "the line is not UTF-8" } };
    // A byte order mark opens a text without being part of it.
    const text = std.mem.cutPrefix(u8, raw, "\u{feff}") orelse raw;
    // A 0 has other readers take the bytes for UTF-16.
    if (std.mem.indexOfScalar(u8, text, 0) != null) return .{ .none = .{ .unreadable = "JSON is not UTF-8" } };
    const value = parse(arena, text, .@"error") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The text of one would hide behind the other.
        error.Twice => return .{ .none = .{ .unreadable = "RecordLine: a field twice", .seq = try seqOf(arena, text) } },
        error.Invalid => return .{ .none = .{ .unreadable = "RecordLine: invalid JSON" } },
    };
    const fault = faultOf(value, depth_max);
    if (fault) |f| switch (f) {
        .too_deep => return .{ .none = .{ .unreadable = "JSON nesting too deep" } },
        .too_large => {},
    };
    const object = switch (value) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return .{ .none = .{ .unreadable = "RecordLine: invalid JSON" } },
    };
    var none: Unread = .{ .unreadable = undefined, .seq = json.reqInt(u64, object, "seq") catch null };
    none.unreadable = why: {
        if (fault != null) break :why "RecordLine: a number too large";
        const v = json.reqInt(i64, object, "v") catch break :why "RecordLine: no v";
        if (v < version_min or v > version_inside) {
            none.v = v;
            break :why "RecordLine: a version not read";
        }
        const seq = none.seq orelse break :why "RecordLine: no seq";
        if (!isHash(receipts.strField(object, "prev") orelse "")) break :why "RecordLine: no prev";
        const time = receipts.strField(object, "time") orelse "";
        const time_ns = json.parseRfc3339(time) orelse break :why "RecordLine: no time";
        const scope = scopeOf(receipts.strField(object, "computer") orelse "") orelse break :why "RecordLine: no computer";
        const from = switch (sourceOf(object) orelse break :why "RecordLine: no source") {
            .engine, .outside, .inside => |s| s,
            .unknown => break :why "RecordLine: unknown source",
        };
        const is = std.meta.stringToEnum(enum { fact, report }, receipts.strField(object, "is") orelse "") orelse break :why "RecordLine: no is";
        const is_fact = switch (is) {
            .fact => true,
            .report => false,
        };
        const is_inside = switch (from) {
            .inside => true,
            .engine, .outside, .unknown => false,
        };
        // The recorder writes every event of the engine as a fact, and a program inside only ever reports.
        switch (from) {
            .engine => if (!is_fact) break :why "RecordLine: an engine event that is a report",
            .inside => if (is_fact) break :why "RecordLine: a source inside the computer that says it is a fact",
            .outside, .unknown => {},
        }
        if (is_inside != (v == version_inside)) break :why "RecordLine: a source inside the computer is written in version 2 alone";
        const l: Line = .{
            .raw = text,
            .seq = seq,
            .time = time,
            .time_ns = time_ns,
            .is_fact = is_fact,
            .kind = receipts.strField(object, "kind") orelse break :why "RecordLine: no kind",
            .object = object,
        };
        var row: Row = .of(&l, scope.computer);
        // A checkpoint's line of the first version names none: no receipt is made with it.
        const makes_receipts = if (receipts.lineOf(text, value)) |_| true else |err| switch (err) {
            error.Damaged => false,
        };
        if (makes_receipts and tells(&l)) row.tells = true;
        return .{ .line = .{ .row = row, .line = l, .scope = scope.computer } };
    };
    return .{ .none = none };
}

fn isHash(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// The record a line is of: the engine's own, or a computer's.
fn scopeOf(text: []const u8) ?struct { computer: ?u64 } {
    if (std.mem.eql(u8, text, "engine")) return .{ .computer = null };
    const digits = std.mem.cutPrefix(u8, text, "c") orelse return null;
    if (digits.len == 0 or digits[0] == '0') return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return .{ .computer = std.fmt.parseInt(u64, digits, 10) catch return null };
}

const Source = enum { engine, outside, inside, unknown };

/// Whose a line is: an event of the engine, or what one source names itself, and nothing beside. Null when
/// it names none.
fn sourceOf(object: std.json.ObjectMap) ?Source {
    const source = switch (object.get("source") orelse return null) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return null,
    };
    if (json.isEngineSource(object)) return .engine;
    if (source.count() != 1) return .unknown;
    if (receipts.strField(source, "outside") != null) return .outside;
    return if (receipts.strField(source, "inside") != null) .inside else .unknown;
}

/// The first of what keeps `v` from being read, however sound its JSON: it nests more than `depth` deep, or
/// holds a number that is past 64 bits and past what floating point holds.
pub fn faultOf(v: std.json.Value, depth: usize) ?enum { too_deep, too_large } {
    const items = switch (v) {
        .array => |a| a.items,
        .object => |o| o.values(),
        .number_string => |s| return if (std.math.isFinite(std.fmt.parseFloat(f64, s) catch return .too_large)) null else .too_large,
        .null, .bool, .integer, .float, .string => return null,
    };
    if (depth == 0) return .too_deep;
    for (items) |item| if (faultOf(item, depth - 1)) |fault| return fault;
    return null;
}

fn parse(arena: std.mem.Allocator, text: []const u8, twice: @FieldType(std.json.ParseOptions, "duplicate_field_behavior")) error{ OutOfMemory, Twice, Invalid }!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .duplicate_field_behavior = twice }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DuplicateField => error.Twice,
        error.Overflow, error.InvalidCharacter, error.UnexpectedToken, error.InvalidNumber, error.InvalidEnumTag, error.UnknownField => error.Invalid,
        error.MissingField, error.LengthMismatch, error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong => error.Invalid,
    };
}

/// The number of a line with a field twice.
fn seqOf(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?u64 {
    const value = parse(arena, text, .use_last) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Twice, error.Invalid => return null,
    };
    return switch (value) {
        .object => |o| json.reqInt(u64, o, "seq") catch null,
        .null, .bool, .integer, .float, .number_string, .string, .array => null,
    };
}

/// The start of `bytes` as text that shows every character, at most `max` of it, and how many bytes come
/// after what it shows. A character `printable.isShown` does not show as itself is written as an escape,
/// and so is a backslash, so that none reads as one; an escape is never cut.
fn startOf(arena: std.mem.Allocator, bytes: []const u8, max: usize) error{OutOfMemory}!struct { []const u8, usize } {
    var out: std.ArrayList(u8) = .empty;
    var it: printable.Iterator = .{ .bytes = bytes };
    var shown: usize = 0;
    var used: usize = 0;
    while (it.next()) |item| : (used = it.at) {
        var buf: [10]u8 = undefined;
        const escape = switch (item) {
            .byte => |b| std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{b}),
            .char => |c| switch (c.cp) {
                '\\' => "\\\\",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                else => if (printable.isShown(c.cp)) "" else std.fmt.bufPrint(&buf, "\\u{{{x}}}", .{c.cp}),
            },
        } catch |err| switch (err) {
            // That of the last code point, the longest there could be, has ten characters.
            error.NoSpaceLeft => unreachable,
        };
        const width = if (escape.len > 0) escape.len else 1;
        if (shown + width > max) break;
        shown += width;
        try out.appendSlice(arena, if (escape.len > 0) escape else item.char.bytes);
    }
    return .{ out.items, bytes.len - used };
}

const testing = std.testing;

/// The rows of `lines`, read on after line `after`.
fn rowsOf(arena: std.mem.Allocator, lines: []const u8, after: ?u64) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try write(testing.allocator, &out.writer, lines, after);
    return out.written();
}

const zeros: [64]u8 = @splat('0');

/// A line as the recorder writes one, of the version, number, source and statement given; `rest` is what
/// comes after them.
fn lineText(arena: std.mem.Allocator, v: u8, seq: u64, source: []const u8, is: []const u8, rest: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"v\":{d},\"seq\":{d},\"prev\":\"{s}\",\"time\":\"2026-11-28T10:00:00.000000007Z\",\"computer\":\"c2\",\"source\":{s},\"is\":\"{s}\",{s}}}", .{ v, seq, &zeros, source, is, rest });
}

test "a line is shown as the engine sorts it, and says what a receipt needs of it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const engine_event = "{\"engine_event\":3}";
    const boundary = "{\"outside\":\"boundary\"}";
    const recorder = "{\"outside\":\"recorder\"}";
    for ([_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ boundary, "fact", "\"kind\":\"model_call\"", "\"shown\":\"fact\",\"query\":\"model_call\"" },
        .{ boundary, "report", "\"kind\":\"gap\"", "\"shown\":\"report\",\"query\":\"report\"" },
        // A kind written after this build, and an event's name from outside the engine, are no facts.
        .{ boundary, "fact", "\"kind\":\"later\"", "\"shown\":\"report\",\"query\":\"control\"" },
        .{ boundary, "fact", "\"kind\":\"computer_state\"", "\"shown\":\"report\",\"query\":\"control\"" },
        // How a connection went, where it reached no host, also in a line written before one said "denied".
        .{ boundary, "fact", "\"kind\":\"host_reached\",\"way\":\"passed\"", "\"shown\":\"fact\",\"query\":\"host_reached\"" },
        .{ boundary, "fact", "\"kind\":\"host_reached\",\"denied\":true,\"why\":\"name-not-found\"", "\"shown\":\"fact\",\"query\":\"host_reached\",\"outcome\":\"failed\"" },
        .{ boundary, "fact", "\"kind\":\"host_reached\",\"way\":\"refused\",\"why\":\"denied-by-rule\"", "\"shown\":\"fact\",\"query\":\"host_reached\",\"outcome\":\"refused\"" },
        // Where a line belongs, and the lines that say it of others.
        .{ boundary, "fact", "\"kind\":\"request\",\"count\":{\"id\":7,\"n\":2},\"since\":4", "\"shown\":\"fact\",\"query\":\"control\",\"place\":{\"source\":\"boundary\",\"count\":7,\"since\":4}" },
        .{ boundary, "fact", "\"kind\":\"request\",\"since\":4", "\"shown\":\"fact\",\"query\":\"control\",\"place\":{\"source\":\"boundary\",\"since\":4}" },
        .{ boundary, "fact", "\"kind\":\"control\",\"control\":\"checkpoint_moment\",\"since\":4", "\"shown\":\"fact\",\"query\":\"control\",\"moment\":true,\"tells\":true" },
        .{ recorder, "fact", "\"kind\":\"gap\"", "\"shown\":\"gap\",\"query\":\"gap\",\"tells\":true" },
        .{ recorder, "fact", "\"kind\":\"control\"", "\"shown\":\"fact\",\"query\":\"control\"" },
        .{ "{\"outside\":\"disk_tap\"}", "fact", "\"kind\":\"disk_gap\",\"reason\":\"written_back\"", "\"shown\":\"fact\",\"query\":\"control\",\"written_back\":true,\"tells\":true" },
        .{ engine_event, "fact", "\"kind\":\"computer_checkpoint\",\"checkpoint\":3,\"taken\":true", "\"shown\":\"fact\",\"query\":\"control\",\"tells\":true" },
        // One of the first version, which names no checkpoint.
        .{ engine_event, "fact", "\"kind\":\"computer_checkpoint\",\"label\":\"one\"", "\"shown\":\"fact\",\"query\":\"control\"" },
        // Where the computer came from.
        .{ engine_event, "fact", "\"kind\":\"computer_added\",\"parent_computer\":null,\"parent_checkpoint\":null", "\"shown\":\"fact\",\"query\":\"control\",\"origin\":{\"set_up\":{}}" },
        .{ engine_event, "fact", "\"kind\":\"computer_added\",\"parent_computer\":1,\"parent_checkpoint\":11", "\"shown\":\"fact\",\"query\":\"control\",\"origin\":{\"fork\":{\"computer\":1,\"checkpoint\":11}}" },
        .{ engine_event, "fact", "\"kind\":\"computer_added\",\"parent_checkpoint\":11", "\"shown\":\"fact\",\"query\":\"control\"" },
        .{ engine_event, "fact", "\"kind\":\"computer_added\",\"parent_computer\":2,\"parent_checkpoint\":11", "\"shown\":\"fact\",\"query\":\"control\"" },
    }) |case| {
        const source, const is, const rest, const want = case;
        const text = try rowsOf(arena, try lineText(arena, 1, 5, source, is, rest), null);
        errdefer std.debug.print("{s}\n", .{rest});
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{{\"seq\":5,\"time_ns\":1795860000000000007,{s}}}\n", .{want}), text);
    }
    const inside = try rowsOf(arena, try lineText(arena, 2, 5, "{\"inside\":\"probe\"}", "report", "\"kind\":\"note\""), null);
    try testing.expect(std.mem.indexOf(u8, inside, "\"shown\":\"report\"") != null);
}

test "a line that is none says why, keeps its place among the others, and shows nothing as itself" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const good = try lineText(arena, 1, 8, "{\"outside\":\"x\"}", "fact", "\"kind\":\"gap\"");
    const Case = struct { []const u8, []const u8 };
    const replaced = [_]Case{
        .{ "\"v\":1", "\"v\":\"1\"" },                                      .{ "\"seq\":8", "\"seq\":-1" },
        .{ &zeros, "00" },                                                  .{ "2026-11-28", "2026-02-30" },
        .{ "\"c2\"", "\"c0\"" },                                            .{ "\"c2\"", "\"c02\"" },
        .{ "\"fact\"", "\"opinion\"" },                                     .{ "{\"outside\":\"x\"}", "{\"engine_event\":3.0}" },
        .{ "{\"outside\":\"x\"}", "{\"outside\":\"x\",\"history\":\"\"}" }, .{ "{\"outside\":\"x\"}", "{}" },
        .{ "{\"outside\":\"x\"}", "7" },                                    .{ ",\"kind\":\"gap\"", "" },
        .{ "\"v\":1", "\"v\":2" },                                          .{ "{\"outside\":\"x\"}", "{\"inside\":\"x\"}" },
        .{ "\"gap\"", "\"gap\",\"x\":1,\"\\u0078\":2" },
    };
    for (replaced) |case| {
        const text = try std.mem.replaceOwned(u8, arena, good, case[0], case[1]);
        errdefer std.debug.print("{s}\n", .{text});
        const row = try rowsOf(arena, text, 3);
        try testing.expect(std.mem.startsWith(u8, row, "{\"unreadable\":\""));
        // It is placed by its number, when it still names one.
        try testing.expectEqual(std.mem.indexOf(u8, case[1], "-1") == null, std.mem.indexOf(u8, row, "\"seq\":8,\"after\":3") != null);
    }
    const newer = try rowsOf(arena, try std.mem.replaceOwned(u8, arena, good, "\"v\":1", "\"v\":3"), null);
    try testing.expect(std.mem.startsWith(u8, newer, "{\"unreadable\":\"RecordLine: a version not read\",\"v\":3,\"seq\":8,"));
    const deep = @as([64]u8, @splat('[')) ++ @as([64]u8, @splat(']'));
    try testing.expect(std.mem.startsWith(u8, try rowsOf(arena, try std.mem.replaceOwned(u8, arena, good, "\"gap\"", "\"gap\",\"x\":" ++ deep), null), "{\"unreadable\":\"JSON nesting too deep\""));
    try testing.expect(!std.mem.startsWith(u8, try rowsOf(arena, try std.mem.replaceOwned(u8, arena, good, "\"gap\"", "\"gap\",\"x\":" ++ deep[1 .. deep.len - 1]), null), "{\"unreadable\""));

    // A number past every type that holds one has nothing to be shown as; one of 64 bits has.
    for ([_]struct { []const u8, bool }{ .{ "1e400", false }, .{ "[{\"y\":-1e400}]", false }, .{ "18446744073709551615", true }, .{ "1e30", true } }) |case| {
        const row = try rowsOf(arena, try std.mem.replaceOwned(u8, arena, good, "\"gap\"", try std.fmt.allocPrint(arena, "\"gap\",\"x\":{s}", .{case[0]})), null);
        errdefer std.debug.print("{s}\n", .{row});
        try testing.expectEqual(!case[1], std.mem.startsWith(u8, row, "{\"unreadable\":\"RecordLine: a number too large\",\"seq\":8,"));
    }

    // Those with no number come after the last line that had one, in order. What a screen would obey, or
    // not show, is written as an escape, and a backslash as two.
    const page = try std.mem.concat(arena, u8, &.{ "\n\x1b[2J\\x\n{\xff\u{202e}\n\n\u{feff}", good, "\n\t\x00\n" });
    try testing.expectEqualStrings(
        \\{"unreadable":"RecordLine: invalid JSON","after":3,"ordinal":0,"text":"\\u{1b}[2J\\\\x","text_more":0,"spoken":"\\u{1b}[2J\\\\x","spoken_more":0}
        \\{"unreadable":"the line is not UTF-8","after":3,"ordinal":1,"text":"{\\xff\\u{202e}","text_more":0,"spoken":"{\\xff\\u{202e}","spoken_more":0}
        \\{"seq":8,"time_ns":1795860000000000007,"shown":"gap","query":"gap"}
        \\{"unreadable":"JSON is not UTF-8","after":8,"ordinal":0,"text":"\\t\\u{0}","text_more":0,"spoken":"\\t\\u{0}","spoken_more":0}
        \\
    , try rowsOf(arena, page, 3));
}

test "the start of a line that is none is cut between characters, and says how many bytes are left" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    for ([_]struct { []const u8, usize, []const u8, usize }{
        .{ "\x01\x01\x01", 13, "\\u{1}\\u{1}", 1 }, .{ "caf\u{e9}!", 4, "caf\u{e9}", 1 }, .{ "\xff\xff", 7, "\\xff", 1 }, .{ "ab", 2, "ab", 0 }, .{ "\u{e0fff}", 9, "\\u{e0fff}", 0 },
    }) |case| {
        const start, const more = try startOf(state.allocator(), case[0], case[1]);
        try testing.expectEqualStrings(case[2], start);
        try testing.expectEqual(case[3], more);
    }
}
