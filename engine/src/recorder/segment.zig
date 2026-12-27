//! The record's file format, version 1 (`record-file-format`, `formats-carry-versions`).
//!
//! A scope's record is a run of segments `000001.ravinerec`, `000002.ravinerec`, ... Each starts
//! with a header of 128 bytes:
//!
//! ```
//!   0  magic "RAVNREC\0"        8  format u16 = 1        10  compression u8 = 0   11  reserved [5]
//!  16  computer u64            24  segment u32           28  reserved [4]
//!  32  first_seq u64           40  prev [32]             72  reserved [24]
//!  96  SHA-256 of bytes 0..96
//! ```
//!
//! then frames: a length u32, the CRC-32C of the line u32, and one line of canonical JSON with no
//! newline. Every line names its format (`"v":1`), its number in the scope (`seq`, from 1) and the
//! SHA-256 of the line before it (`prev`, 64 zero digits for the first). Integers are
//! little-endian. A reader states the versions it reads and refuses any other.

const std = @import("std");

const api = @import("engine").api;
const io = @import("io");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const magic = "RAVNREC\x00".*;
pub const header_size = 128;
pub const format_version: u16 = 1;
pub const formats_read = [_]u16{1};
/// Lines a reader of this build understands: version 2 adds a source inside the computer,
/// `"source":{"inside":...}`, and is otherwise version 1.
pub const line_versions_read = [_]u16{ 1, 2 };
pub const compression_none: u8 = 0;
pub const frame_header_size = 8;
/// The longest line. Longer content is stored by reference.
pub const line_size_max = 1 << 20;

pub const Header = struct {
    computer: u64,
    segment: u32,
    first_seq: u64,
    prev: [32]u8,
};

pub const HeaderError = error{ Damaged, VersionUnsupported };

pub fn encodeHeader(h: Header, out: *[header_size]u8) void {
    @memset(out, 0);
    out[0..8].* = magic;
    std.mem.writeInt(u16, out[8..10], format_version, .little);
    out[10] = compression_none;
    std.mem.writeInt(u64, out[16..24], h.computer, .little);
    std.mem.writeInt(u32, out[24..28], h.segment, .little);
    std.mem.writeInt(u64, out[32..40], h.first_seq, .little);
    out[40..72].* = h.prev;
    Sha256.hash(out[0..96], out[96..128], .{});
}

pub fn decodeHeader(bytes: *const [header_size]u8) HeaderError!Header {
    var sum: [32]u8 = undefined;
    Sha256.hash(bytes[0..96], &sum, .{});
    if (!std.mem.eql(u8, &sum, bytes[96..128])) return error.Damaged;
    if (!std.mem.eql(u8, bytes[0..8], &magic)) return error.Damaged;
    const format = std.mem.readInt(u16, bytes[8..10], .little);
    if (std.mem.indexOfScalar(u16, &formats_read, format) == null) return error.VersionUnsupported;
    if (bytes[10] != compression_none) return error.VersionUnsupported;
    for (bytes[11..16]) |b| if (b != 0) return error.Damaged;
    for (bytes[28..32]) |b| if (b != 0) return error.Damaged;
    for (bytes[72..96]) |b| if (b != 0) return error.Damaged;
    return .{
        .computer = std.mem.readInt(u64, bytes[16..24], .little),
        .segment = std.mem.readInt(u32, bytes[24..28], .little),
        .first_seq = std.mem.readInt(u64, bytes[32..40], .little),
        .prev = bytes[40..72].*,
    };
}

pub fn segmentName(buf: *[32]u8, segment: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>6}.ravinerec", .{segment}) catch |err| switch (err) {
        error.NoSpaceLeft => buf[0..0],
    };
}

/// The number of a segment's file name (`.ravinerec`), or null for any other name.
pub fn segmentNumber(name: []const u8) ?u32 {
    const ext = ".ravinerec";
    if (!std.mem.endsWith(u8, name, ext)) return null;
    const digits = name[0 .. name.len - ext.len];
    if (digits.len != 6) return null;
    const n = std.fmt.parseInt(u32, digits, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return null,
    };
    if (n == 0) return null;
    return n;
}

pub fn encodeFrameHeader(line: []const u8, out: *[frame_header_size]u8) void {
    std.mem.writeInt(u32, out[0..4], @intCast(line.len), .little);
    std.mem.writeInt(u32, out[4..8], io.crc32c.of(line), .little);
}

pub fn lineHash(line: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(line, &out, .{});
    return out;
}

pub fn hexOf(hash: *const [32]u8) [64]u8 {
    return std.fmt.bytesToHex(hash.*, .lower);
}

/// Where a line comes from, as it says: an event of the engine in one history, or something
/// outside the engine.
pub const LineSource = struct {
    engine_event: ?u64 = null,
    history: ?[]const u8 = null,
    outside: ?[]const u8 = null,
    inside: ?[]const u8 = null,
};

/// The number a source gave a line, in one of its counts (`counts.zig`).
pub const Counted = struct { id: u64, n: u64 };

/// The fields every line carries, as a reader checks them.
pub const LineHead = struct {
    v: u16,
    seq: u64,
    prev: []const u8,
    time: []const u8,
    computer: []const u8,
    source: LineSource = .{},
    is: []const u8,
    kind: []const u8,
    /// Whether `source` is strictly an engine event source (`io.json.isEngineSource`).
    source_is_engine: bool = false,
    /// True when the fast path read the line to its end: a canonical JSON object with no field twice
    /// at any depth, no escape in a name, no value deeper than `simple_depth_max`, `seq <=
    /// maxInt(i64)`, valid `is`, and (for engine `computer_checkpoint`) positive `checkpoint`.
    read_whole: bool = false,
    /// `read_whole`, with no escape and no byte past ASCII in the line: its bytes are its text.
    clean_json: bool = false,
    /// The line's `count`, read only when `read_whole` is set: null then says the line has none
    /// that names both a count and a number.
    counted: ?Counted = null,
};

pub const LineError = error{ Damaged, VersionUnsupported, OutOfMemory };

/// Whether `text` is a history as a line's source writes one: 32 hexadecimal digits.
pub fn isHistoryHex(text: []const u8) bool {
    if (text.len != 32) return false;
    for (text) |c| {
        const digit = c >= '0' and c <= '9';
        const letter = c >= 'a' and c <= 'f';
        if (!digit and !letter) return false;
    }
    return true;
}

fn nextToken(scanner: *std.json.Scanner, arena: std.mem.Allocator) LineError!std.json.Token {
    return scanner.nextAlloc(arena, .alloc_if_needed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Damaged,
    };
}

fn skipNextValue(scanner: *std.json.Scanner) LineError!void {
    scanner.skipValue() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Damaged,
    };
}

fn skipAfterToken(scanner: *std.json.Scanner, tok: std.json.Token) LineError!void {
    switch (tok) {
        .object_begin, .array_begin => {
            var depth: usize = 1;
            while (depth > 0) {
                const t = scanner.next() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.Damaged,
                };
                switch (t) {
                    .object_begin, .array_begin => depth += 1,
                    .object_end, .array_end => depth -= 1,
                    .end_of_document => return error.Damaged,
                    .true, .false, .null, .number, .allocated_number, .string, .allocated_string, .partial_number, .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => {},
                }
            }
        },
        .true, .false, .null, .number, .allocated_number, .string, .allocated_string => {},
        .object_end, .array_end, .end_of_document, .partial_number, .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => return error.Damaged,
    }
}

/// A field a line may have once, as the full reader finds it. A null says nothing, so a field
/// the line must have is then as good as absent.
fn Once(comptime T: type) type {
    return struct {
        seen: bool = false,
        value: ?T = null,

        /// Reads the field's value; one of another type, or a second one, sets `bad`.
        fn take(f: *@This(), scanner: *std.json.Scanner, arena: std.mem.Allocator, bad: *bool) LineError!void {
            const tok = try nextToken(scanner, arena);
            if (!f.seen) {
                f.seen = true;
                switch (tok) {
                    .null => return,
                    .string, .allocated_string => |s| if (T == []const u8) {
                        f.value = s;
                        return;
                    },
                    .number, .allocated_number => |s| if (T != []const u8) {
                        if (std.fmt.parseInt(T, s, 10)) |n| {
                            f.value = n;
                            return;
                        } else |err| switch (err) {
                            error.Overflow, error.InvalidCharacter => {},
                        }
                    },
                    else => {},
                }
            }
            bad.* = true;
            try skipAfterToken(scanner, tok);
        }
    };
}

/// How many bytes at the start of `s` are ASCII a string holds as they are: no quote, no backslash,
/// no control character.
fn plainRun(s: []const u8) usize {
    var i: usize = 0;
    const Vec = @Vector(16, u8);
    const v_lo: Vec = @splat(0x20);
    const v_hi: Vec = @splat(0x80);
    const v_quote: Vec = @splat('"');
    const v_bs: Vec = @splat('\\');
    while (i + 16 <= s.len) {
        const chunk: Vec = s[i..][0..16].*;
        const bad = (chunk < v_lo) | (chunk >= v_hi) | (chunk == v_quote) | (chunk == v_bs);
        if (@reduce(.Or, bad)) break;
        i += 16;
    }
    while (i < s.len and s[i] >= 0x20 and s[i] < 0x80 and s[i] != '"' and s[i] != '\\') i += 1;
    return i;
}

/// The text of a string that holds only plain ASCII, `s` starting after its first quote.
fn scanSimpleJsonStr(s: []const u8) ?[]const u8 {
    const n = plainRun(s);
    return if (n < s.len and s[n] == '"') s[0..n] else null;
}

/// Reads past a string whose first quote is before `pos`. `clean` is cleared for one that holds an
/// escape or a byte past ASCII. False for what the full reader refuses, and for an escape of half a
/// character (`\ud83d`), whose other half only the full reader looks for.
fn skipString(line: []const u8, pos: *usize, clean: *bool) bool {
    const start = pos.*;
    var i = start;
    var past_ascii = false;
    while (true) {
        i += plainRun(line[i..]);
        const left = line[i..];
        if (left.len == 0) return false;
        switch (left[0]) {
            '"' => {
                if (past_ascii and !std.unicode.utf8ValidateSlice(line[start..i])) return false;
                pos.* = i + 1;
                return true;
            },
            '\\' => {
                clean.* = false;
                if (left.len < 2) return false;
                switch (left[1]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => i += 2,
                    'u' => {
                        if (left.len < 6) return false;
                        for (left[2..6]) |digit| if (!std.ascii.isHex(digit)) return false;
                        const surrogate = (left[2] == 'd' or left[2] == 'D') and left[3] >= '8';
                        if (surrogate) return false;
                        i += 6;
                    },
                    else => return false,
                }
            },
            0x80...0xff => {
                clean.* = false;
                past_ascii = true;
                i += 1;
            },
            else => return false,
        }
    }
}

fn scanSimpleUint(s: []const u8) ?struct { val: u64, len: usize } {
    if (s.len == 0) return null;
    if (s[0] == '0') {
        if (s.len > 1 and ((s[1] >= '0' and s[1] <= '9') or s[1] == '.' or s[1] == 'e' or s[1] == 'E')) return null;
        return .{ .val = 0, .len = 1 };
    }
    if (s[0] < '1' or s[0] > '9') return null;
    var val: u64 = 0;
    var i: usize = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        if (i >= 18) return null;
        val = val * 10 + (s[i] - '0');
    }
    if (i < s.len and (s[i] == '.' or s[i] == 'e' or s[i] == 'E')) return null;
    return .{ .val = val, .len = i };
}

fn consumeLiteral(s: []const u8, pos: *usize, lit: []const u8) bool {
    if (s.len - pos.* < lit.len) return false;
    if (!std.mem.eql(u8, s[pos.*..][0..lit.len], lit)) return false;
    pos.* += lit.len;
    return true;
}

/// Whether `k` names a field every line carries, which the recorder writes itself.
pub fn isEnvelopeKey(k: []const u8) bool {
    return switch (k.len) {
        1 => k[0] == 'v',
        2 => k[0] == 'i' and k[1] == 's',
        3 => std.mem.eql(u8, k, "seq"),
        4 => std.mem.eql(u8, k, "prev") or std.mem.eql(u8, k, "time") or std.mem.eql(u8, k, "kind"),
        6 => std.mem.eql(u8, k, "source"),
        8 => std.mem.eql(u8, k, "computer"),
        else => false,
    };
}

/// How deep the values of a line's own fields may be for the fast path, and how many fields one
/// object may have: a write of a file says where it wrote as `"ranges":[{"start":1,"len":2}]`.
const simple_depth_max = 4;
const simple_fields_max = 16;

/// Reads past the value at `pos`: a string (`skipString`), a whole number, true, false, null, or an
/// array or an object of them, with no space, each of an object's fields once and none with an escape
/// in its name. False for anything else, valid JSON or not.
fn skipSimpleValue(line: []const u8, pos: *usize, depth: usize, clean: *bool) bool {
    if (pos.* >= line.len) return false;
    switch (line[pos.*]) {
        '"' => {
            pos.* += 1;
            return skipString(line, pos, clean);
        },
        '0'...'9' => {
            pos.* += (scanSimpleUint(line[pos.*..]) orelse return false).len;
            return true;
        },
        '-' => {
            pos.* += 1;
            if (pos.* >= line.len or line[pos.*] < '1' or line[pos.*] > '9') return false;
            pos.* += (scanSimpleUint(line[pos.*..]) orelse return false).len;
            return true;
        },
        't' => return consumeLiteral(line, pos, "true"),
        'f' => return consumeLiteral(line, pos, "false"),
        'n' => return consumeLiteral(line, pos, "null"),
        '[' => {
            if (depth == 0) return false;
            pos.* += 1;
            if (consumeLiteral(line, pos, "]")) return true;
            while (true) {
                if (!skipSimpleValue(line, pos, depth - 1, clean)) return false;
                if (consumeLiteral(line, pos, "]")) return true;
                if (!consumeLiteral(line, pos, ",")) return false;
            }
        },
        '{' => {
            if (depth == 0) return false;
            pos.* += 1;
            if (consumeLiteral(line, pos, "}")) return true;
            var names: [simple_fields_max][]const u8 = undefined;
            for (&names, 0..) |*name, n| {
                if (!consumeLiteral(line, pos, "\"")) return false;
                name.* = scanSimpleJsonStr(line[pos.*..]) orelse return false;
                pos.* += name.len + 1;
                for (names[0..n]) |before| if (std.mem.eql(u8, before, name.*)) return false;
                if (!consumeLiteral(line, pos, ":") or !skipSimpleValue(line, pos, depth - 1, clean)) return false;
                if (consumeLiteral(line, pos, "}")) return true;
                if (!consumeLiteral(line, pos, ",")) return false;
            }
            return false;
        },
        else => return false,
    }
}

/// Fast path for canonical recorder lines (`{"v":1|2,"seq":...}` with no whitespace, no escape but in
/// the value of a field of its own, and no such field named `count` that holds an object but the one a
/// counted line has right after its kind). Returns null on any deviation so `parseLineHead` falls back
/// to the full streaming `std.json.Scanner`.
fn parseLineHeadFast(line: []const u8) ?LineHead {
    var pos: usize = 0;
    const v_val: u16 = if (consumeLiteral(line, &pos, "{\"v\":1,\"seq\":"))
        1
    else if (consumeLiteral(line, &pos, "{\"v\":2,\"seq\":"))
        2
    else
        return null;
    const seq_parsed = scanSimpleUint(line[pos..]) orelse return null;
    pos += seq_parsed.len;

    if (!consumeLiteral(line, &pos, ",\"prev\":\"")) return null;
    const prev_val = scanSimpleJsonStr(line[pos..]) orelse return null;
    pos += prev_val.len + 1;

    if (!consumeLiteral(line, &pos, ",\"time\":\"")) return null;
    const time_val = scanSimpleJsonStr(line[pos..]) orelse return null;
    pos += time_val.len + 1;

    if (!consumeLiteral(line, &pos, ",\"computer\":\"")) return null;
    const computer_val = scanSimpleJsonStr(line[pos..]) orelse return null;
    pos += computer_val.len + 1;

    if (!consumeLiteral(line, &pos, ",\"source\":{")) return null;
    var source_val: LineSource = .{};
    var source_is_engine = false;
    if (consumeLiteral(line, &pos, "\"engine_event\":")) {
        const ee = scanSimpleUint(line[pos..]) orelse return null;
        pos += ee.len;
        source_val.engine_event = ee.val;
        if (consumeLiteral(line, &pos, ",\"history\":\"")) {
            const hist = scanSimpleJsonStr(line[pos..]) orelse return null;
            pos += hist.len + 1;
            if (!isHistoryHex(hist)) return null;
            source_val.history = hist;
        }
        if (!consumeLiteral(line, &pos, "}")) return null;
        source_is_engine = true;
    } else if (consumeLiteral(line, &pos, "\"outside\":\"")) {
        const out_s = scanSimpleJsonStr(line[pos..]) orelse return null;
        pos += out_s.len + 1;
        if (out_s.len == 0 or !consumeLiteral(line, &pos, "}")) return null;
        source_val.outside = out_s;
    } else if (consumeLiteral(line, &pos, "\"inside\":\"")) {
        const in_s = scanSimpleJsonStr(line[pos..]) orelse return null;
        pos += in_s.len + 1;
        if (in_s.len == 0 or !consumeLiteral(line, &pos, "}")) return null;
        source_val.inside = in_s;
    } else {
        return null;
    }

    if (!consumeLiteral(line, &pos, ",\"is\":\"")) return null;
    const is_val: []const u8 = if (consumeLiteral(line, &pos, "fact\""))
        "fact"
    else if (consumeLiteral(line, &pos, "report\""))
        "report"
    else
        return null;

    if (!consumeLiteral(line, &pos, ",\"kind\":\"")) return null;
    const kind_val = scanSimpleJsonStr(line[pos..]) orelse return null;
    pos += kind_val.len + 1;

    var extra_keys: [16][]const u8 = undefined;
    var extra_count: usize = 0;
    var checkpoint_ok = false;
    var clean = true;

    var counted: ?Counted = null;
    if (consumeLiteral(line, &pos, ",\"count\":{\"id\":")) {
        const id = scanSimpleUint(line[pos..]) orelse return null;
        pos += id.len;
        if (!consumeLiteral(line, &pos, ",\"n\":")) return null;
        const n = scanSimpleUint(line[pos..]) orelse return null;
        pos += n.len;
        if (!consumeLiteral(line, &pos, "}")) return null;
        counted = .{ .id = id.val, .n = n.val };
        extra_keys[0] = "count";
        extra_count = 1;
    }

    while (pos < line.len and line[pos] == ',') {
        pos += 1;
        if (pos >= line.len or line[pos] != '"') return null;
        pos += 1;
        const k = scanSimpleJsonStr(line[pos..]) orelse return null;
        pos += k.len + 1;
        if (pos >= line.len or line[pos] != ':') return null;
        pos += 1;
        if (isEnvelopeKey(k)) return null;
        if (extra_count >= extra_keys.len) return null;
        for (extra_keys[0..extra_count]) |prev_k| {
            if (std.mem.eql(u8, prev_k, k)) return null;
        }
        extra_keys[extra_count] = k;
        extra_count += 1;

        if (pos >= line.len) return null;
        switch (line[pos]) {
            '1'...'9' => if (std.mem.eql(u8, k, "checkpoint")) {
                checkpoint_ok = true;
            },
            // A count whose number is not read here is the full reader's.
            '{' => if (std.mem.eql(u8, k, "count")) return null,
            else => {},
        }
        if (!skipSimpleValue(line, &pos, simple_depth_max, &clean)) return null;
    }

    if (pos + 1 != line.len or line[pos] != '}') return null;
    if (source_is_engine and is_val.len == 4 and std.mem.eql(u8, kind_val, "computer_checkpoint") and !checkpoint_ok) return null;

    return .{
        .v = v_val,
        .seq = seq_parsed.val,
        .prev = prev_val,
        .time = time_val,
        .computer = computer_val,
        .source = source_val,
        .is = is_val,
        .kind = kind_val,
        .source_is_engine = source_is_engine,
        .read_whole = true,
        .clean_json = clean,
        .counted = counted,
    };
}

/// Reads the fields every line carries in a single streaming pass, borrowing unescaped strings
/// directly from `line` and validating JSON syntax to EOL. Any escaped strings are allocated
/// from `arena`. Version checks take precedence over missing or mistyped non-`v` fields so a
/// newer line version is always reported as `VersionUnsupported`.
pub fn parseLineHead(arena: std.mem.Allocator, line: []const u8) LineError!LineHead {
    return parseLineHeadFast(line) orelse parseLineHeadFull(arena, line);
}

fn parseLineHeadFull(arena: std.mem.Allocator, line: []const u8) LineError!LineHead {
    var scanner: std.json.Scanner = .initCompleteInput(arena, line);
    defer scanner.deinit();

    switch (try nextToken(&scanner, arena)) {
        .object_begin => {},
        else => return error.Damaged,
    }

    var v: Once(u16) = .{};
    var v_bad = false;
    var seq: Once(u64) = .{};
    var prev: Once([]const u8) = .{};
    var time: Once([]const u8) = .{};
    var computer: Once([]const u8) = .{};
    var is: Once([]const u8) = .{};
    var kind: Once([]const u8) = .{};
    var source: ?FullSource = null;
    var bad = false;

    while (true) {
        const key = switch (try nextToken(&scanner, arena)) {
            .object_end => break,
            .string, .allocated_string => |s| s,
            else => return error.Damaged,
        };
        if (std.mem.eql(u8, key, "v")) {
            try v.take(&scanner, arena, &v_bad);
        } else if (std.mem.eql(u8, key, "seq")) {
            try seq.take(&scanner, arena, &bad);
        } else if (std.mem.eql(u8, key, "prev")) {
            try prev.take(&scanner, arena, &bad);
        } else if (std.mem.eql(u8, key, "time")) {
            try time.take(&scanner, arena, &bad);
        } else if (std.mem.eql(u8, key, "computer")) {
            try computer.take(&scanner, arena, &bad);
        } else if (std.mem.eql(u8, key, "is")) {
            try is.take(&scanner, arena, &bad);
        } else if (std.mem.eql(u8, key, "kind")) {
            try kind.take(&scanner, arena, &bad);
        } else if (std.mem.eql(u8, key, "source")) {
            const tok = try nextToken(&scanner, arena);
            const is_object = switch (tok) {
                .object_begin => true,
                else => false,
            };
            if (source == null and is_object) {
                source = try parseSourceFull(&scanner, arena, &bad);
            } else {
                bad = true;
                try skipAfterToken(&scanner, tok);
            }
        } else {
            try skipNextValue(&scanner);
        }
    }

    switch (try nextToken(&scanner, arena)) {
        .end_of_document => {},
        else => return error.Damaged,
    }

    if (v_bad) return error.Damaged;
    const version = v.value orelse return error.Damaged;
    if (std.mem.indexOfScalar(u16, &line_versions_read, version) == null) return error.VersionUnsupported;
    if (bad) return error.Damaged;
    if (std.mem.indexOfScalar(u8, line, '\n') != null) return error.Damaged;

    const from: FullSource = source orelse return error.Damaged;
    const is_val = is.value orelse return error.Damaged;
    if (!std.mem.eql(u8, is_val, "fact") and !std.mem.eql(u8, is_val, "report")) return error.Damaged;
    return .{
        .v = version,
        .seq = seq.value orelse return error.Damaged,
        .prev = prev.value orelse return error.Damaged,
        .time = time.value orelse return error.Damaged,
        .computer = computer.value orelse return error.Damaged,
        .source = from.source,
        .is = is_val,
        .kind = kind.value orelse return error.Damaged,
        .source_is_engine = from.is_engine,
    };
}

const FullSource = struct { source: LineSource, is_engine: bool };

/// Reads a line's `source`, from after its opening brace.
fn parseSourceFull(scanner: *std.json.Scanner, arena: std.mem.Allocator, bad: *bool) LineError!FullSource {
    var engine_event: Once(u64) = .{};
    var history: Once([]const u8) = .{};
    var outside: Once([]const u8) = .{};
    var inside: Once([]const u8) = .{};
    var other = false;
    while (true) {
        const key = switch (try nextToken(scanner, arena)) {
            .object_end => break,
            .string, .allocated_string => |s| s,
            else => return error.Damaged,
        };
        if (std.mem.eql(u8, key, "engine_event")) {
            try engine_event.take(scanner, arena, bad);
        } else if (std.mem.eql(u8, key, "history")) {
            try history.take(scanner, arena, bad);
        } else if (std.mem.eql(u8, key, "outside")) {
            try outside.take(scanner, arena, bad);
        } else if (std.mem.eql(u8, key, "inside")) {
            try inside.take(scanner, arena, bad);
        } else {
            other = true;
            try skipNextValue(scanner);
        }
    }
    const history_ok = if (history.value) |h| isHistoryHex(h) else !history.seen;
    const is_engine = engine_event.value != null and !outside.seen and !inside.seen and !other and history_ok;
    const is_outside = if (outside.value) |s| s.len > 0 and !engine_event.seen and !history.seen and !inside.seen and !other else false;
    const is_inside = if (inside.value) |s| s.len > 0 and !engine_event.seen and !history.seen and !outside.seen and !other else false;
    if (!(is_engine or is_outside or is_inside)) bad.* = true;
    return .{
        .source = .{ .engine_event = engine_event.value, .history = history.value, .outside = outside.value, .inside = inside.value },
        .is_engine = is_engine,
    };
}

/// Walks the frames of one segment held in memory.
pub const Frames = struct {
    bytes: []const u8,
    pos: usize = header_size,

    pub const Next = union(enum) {
        line: struct { offset: usize, bytes: []const u8 },
        end,
        /// A frame that stops before its end, or one of length zero: what a stop in the middle
        /// of a write leaves. No line is empty, so a length of zero is bytes never written: the
        /// zeros a file holds when its length reached the disk and its bytes did not.
        torn: usize,
        /// A whole frame whose checksum does not match.
        damaged: usize,
    };

    pub fn next(self: *Frames) Next {
        if (self.pos == self.bytes.len) return .end;
        // A segment shorter than its header is cut short at its start: there is no frame to read.
        if (self.pos > self.bytes.len) return .{ .torn = 0 };
        const at = self.pos;
        if (self.bytes.len - at < frame_header_size) return .{ .torn = at };
        const len = std.mem.readInt(u32, self.bytes[at..][0..4], .little);
        const crc = std.mem.readInt(u32, self.bytes[at + 4 ..][0..4], .little);
        if (len == 0) return .{ .torn = at };
        if (len > line_size_max) return .{ .damaged = at };
        if (self.bytes.len - at - frame_header_size < len) return .{ .torn = at };
        const line = self.bytes[at + frame_header_size ..][0..len];
        if (io.crc32c.of(line) != crc) return .{ .damaged = at };
        self.pos = at + frame_header_size + len;
        return .{ .line = .{ .offset = at, .bytes = line } };
    }
};

test "a header round-trips and refuses a newer format" {
    var h: [header_size]u8 = undefined;
    encodeHeader(.{ .computer = 3, .segment = 1, .first_seq = 1, .prev = @splat(0) }, &h);
    const back = try decodeHeader(&h);
    try std.testing.expectEqual(@as(u64, 3), back.computer);
    var newer = h;
    std.mem.writeInt(u16, newer[8..10], 2, .little);
    Sha256.hash(newer[0..96], newer[96..128], .{});
    try std.testing.expectError(error.VersionUnsupported, decodeHeader(&newer));
    var damaged = h;
    damaged[20] ^= 1;
    try std.testing.expectError(error.Damaged, decodeHeader(&damaged));
    try std.testing.expectEqual(@as(?u32, 12), segmentNumber("000012.ravinerec"));
    try std.testing.expectEqual(@as(?u32, null), segmentNumber("head"));
}

test "a line read the fast way says what the full reader says of it, and one it cannot vouch for goes to the full reader" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { source: []const u8 = "\"outside\":\"boundary\"", kind: []const u8 = "tool_call", rest: []const u8, fast: bool, clean: bool = true, counted: ?Counted = null };
    const cases = [_]Case{
        .{ .rest = "", .fast = true },
        .{ .rest = ",\"count\":{\"id\":3,\"n\":0}", .fast = true, .counted = .{ .id = 3, .n = 0 } },
        .{ .rest = ",\"count\":{\"id\":3,\"n\":41},\"tool\":\"sh\",\"exit\":-1,\"ok\":true", .fast = true, .counted = .{ .id = 3, .n = 41 } },
        .{ .source = "\"inside\":\"extension\"", .rest = ",\"count\":{\"id\":1,\"n\":2}", .fast = true, .counted = .{ .id = 1, .n = 2 } },
        .{ .source = "\"engine_event\":9", .rest = ",\"checkpoint\":4", .fast = true },
        .{ .rest = ",\"count\":7", .fast = true },
        .{ .rest = ",\"count\":{\"id\":3}", .fast = false },
        .{ .rest = ",\"count\":{\"id\":3,\"n\":1,\"x\":1}", .fast = false },
        .{ .rest = ",\"count\":{\"n\":1,\"id\":3}", .fast = false },
        .{ .rest = ",\"count\":{\"id\":3,\"n\":18446744073709551615}", .fast = false },
        .{ .rest = ",\"count\":{\"id\":3,\"n\":1},\"count\":2", .fast = false },
        .{ .rest = ",\"tool\":\"sh\",\"count\":{\"id\":3,\"n\":1}", .fast = false },
        // An escape or a byte past ASCII in a value: read, and not clean.
        .{ .rest = ",\"tool\":\"a\\nb\"", .fast = true, .clean = false },
        .{ .rest = ",\"count\":{\"id\":3,\"n\":41},\"command\":\"sh -c \\\"a\\\" \\\\ \\/ \\b\\f\\n\\r\\t\\u001b\\uABcd\",\"path\":\"/caf\u{e9}/\u{1f600}\"", .fast = true, .clean = false, .counted = .{ .id = 3, .n = 41 } },
        .{ .rest = ",\"x\":[{\"a\":\"b\\u0041\"}]", .fast = true, .clean = false },
        .{ .rest = ",\"x\":\"\\ud83d\\ude00\"", .fast = false },
        .{ .rest = ",\"to\\u006fl\":1", .fast = false },
        .{ .rest = ",\"x\":{\"\u{e9}\":1}", .fast = false },
        // As the disk tap says a write of a file (`managed_record.writeFileChange`).
        .{ .rest = ",\"count\":{\"id\":2,\"n\":9},\"op\":\"write\",\"path\":\"/a\",\"ino\":7,\"metadata\":false,\"ranges\":[{\"start\":10,\"len\":2},{\"start\":40,\"len\":1}]", .fast = true, .counted = .{ .id = 2, .n = 9 } },
        .{ .rest = ",\"x\":[],\"y\":{},\"z\":[[[[1]]]],\"w\":{\"seq\":{\"v\":[null,true,-3]}}", .fast = true },
        .{ .rest = ",\"z\":[[[[[1]]]]]", .fast = false },
        .{ .rest = ",\"x\":{\"a\":1,\"b\":2,\"a\":3}", .fast = false },
        .{ .rest = ",\"x\":[1, 2]", .fast = false },
        .{ .rest = ",\"x\":[1.5]", .fast = false },
        .{ .rest = ",\"x\":{\"count\":{\"id\":3,\"n\":1}}", .fast = true },
        .{ .rest = ",\"count\":[{\"id\":3,\"n\":1}]", .fast = true },
        .{ .rest = ",\"count\":{}", .fast = false },
        .{ .rest = ",\"x\":[{\"a\":1,\"a\":2}]", .fast = false },
        .{ .rest = ",\"x\":[[]],\"y\":{\"\":1}", .fast = true },
        .{ .rest = ",\"x\":{\"1\":1,\"2\":1,\"3\":1,\"4\":1,\"5\":1,\"6\":1,\"7\":1,\"8\":1,\"9\":1,\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1,\"f\":1,\"g\":1}", .fast = true },
        .{ .rest = ",\"x\":{\"1\":1,\"2\":1,\"3\":1,\"4\":1,\"5\":1,\"6\":1,\"7\":1,\"8\":1,\"9\":1,\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1,\"f\":1,\"g\":1,\"h\":1}", .fast = false },
        .{ .source = "\"engine_event\":9", .kind = "computer_checkpoint", .rest = ",\"checkpoint\":4,\"cutoffs\":[{\"last\":2}]", .fast = true },
        .{ .source = "\"engine_event\":9", .kind = "computer_checkpoint", .rest = ",\"checkpoint\":[4],\"x\":{\"checkpoint\":4}", .fast = false },
    };
    for (cases) |c| {
        const line = try std.fmt.allocPrint(arena.allocator(), "{{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"7\",\"source\":{{{s}}},\"is\":\"fact\",\"kind\":\"{s}\"{s}}}", .{ c.source, c.kind, c.rest });
        var full = try parseLineHeadFull(arena.allocator(), line);
        const fast = parseLineHeadFast(line);
        try std.testing.expectEqual(c.fast, fast != null);
        const got = fast orelse continue;
        try std.testing.expectEqualDeep(c.counted, got.counted);
        full.read_whole = true;
        full.clean_json = c.clean;
        full.counted = c.counted;
        try std.testing.expectEqualDeep(full, got);
    }
}

test "the fast reader leaves what is no canonical value to the full reader" {
    for ([_][]const u8{ "[1,]", "[,1]", "{\"a\":1,}", "[1 2]", "[01]", "[-0]", "[1e5]", "[1.0]", "[1234567890123456789]", "[1}", "[", "{\"a\"}", "{\"a\":}", "{a:1}", "[\"", "[tru]", "\"\\", "\"\\\"", "\"\\x\"", "\"\\u00g0\"", "\"\\u+041\"", "\"\\u004\"", "\"\\u0041", "\"\\udc00\"", "\"\\uD83D\"", "\"\xc3\"", "\"\xc3\\n\xa9\"", "\"\xed\xa0\x80\"", "\"a\nb\"" }) |value| {
        var pos: usize = 0;
        var clean = true;
        try std.testing.expect(!skipSimpleValue(value, &pos, simple_depth_max, &clean) or pos != value.len);
    }
}

test "the fast reader takes no line std.json refuses, whatever is put in, taken out or doubled" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const start = "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"7\",\"source\":{\"outside\":\"disk_tap\"},\"is\":\"fact\",\"kind\":\"k\"";
    const own = ",\"count\":{\"id\":3,\"n\":41},\"a\":[{\"s\":1,\"l\":-2},{\"s\":0}],\"b\":{\"c\":[\"x\",null],\"d\":{}},\"e\":true,\"f\":\"a \\\"b\\\" \\u001b c\\\\ \xc3\xa9\"}";
    const parts = [_][]const u8{ "[", "]", "{", "}", ",", ":", "\"", "\"s\":", "\"count\":", "\"v\":", "0", "-", "1", ".", "e", " ", "\\", "null", "{}", "[]", "\x00", "\xc3", "\xa9", "\\\"", "\\u", "\\u00", "\\ud83d", "\\ude00", "\\/", "\xe2\x82\xac", "\x7f" };
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    var taken: usize = 0;
    for (0..60_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(a, start ++ own);
        for (0..1 + r.uintLessThan(usize, 3)) |_| {
            const at = start.len + r.uintLessThan(usize, line.items.len - start.len);
            const n = r.uintAtMost(usize, @min(8, line.items.len - at));
            switch (r.uintLessThan(u8, 3)) {
                0 => try line.insertSlice(a, at, parts[r.uintLessThan(usize, parts.len)]),
                1 => try line.replaceRange(a, at, n, ""),
                else => try line.insertSlice(a, at, try a.dupe(u8, line.items[at..][0..n])),
            }
        }
        const got = parseLineHeadFast(line.items) orelse continue;
        taken += 1;
        var full = try parseLineHeadFull(a, line.items);
        full.read_whole = true;
        full.clean_json = for (line.items) |b| {
            if (b == '\\' or b >= 0x80) break false;
        } else true;
        full.counted = got.counted;
        try std.testing.expectEqualDeep(full, got);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, line.items, .{});
        const count = value.object.get("count");
        try std.testing.expectEqual(count != null and count.? == .object, got.counted != null);
    }
    try std.testing.expect(taken > 3000);
}

test "a line with a field twice, of another type or missing is damaged, and one of a newer version is refused as such first" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rest = ",\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"gap\"}";
    const Case = struct { []const u8, LineError!u64 };
    const cases = [_]Case{
        .{ "{ \"v\":1,\"seq\":5" ++ rest, 5 },
        .{ "{\"seq\":5,\"x\":[{\"v\":3}],\"v\":2" ++ rest, 5 },
        .{ "{\"v\":1,\"seq\":5,\"seq\":5" ++ rest, error.Damaged },
        .{ "{\"v\":1,\"seq\":null,\"seq\":5" ++ rest, error.Damaged },
        .{ "{\"v\":1,\"seq\":\"5\"" ++ rest, error.Damaged },
        .{ "{\"v\":1,\"seq\":{\"a\":[1]}" ++ rest, error.Damaged },
        .{ "{\"v\":1,\"seq\":-5" ++ rest, error.Damaged },
        .{ "{\"v\":1,\"seq\":5,\"source\":{}" ++ rest, error.Damaged },
        .{ "{\"v\":1" ++ rest, error.Damaged },
        .{ "{\"v\":1,\"seq\":5" ++ rest ++ "}", error.Damaged },
        .{ "{\"v\":3}", error.VersionUnsupported },
        .{ "{\"v\":3,\"seq\":\"5\",\"kind\":1,\"kind\":2}", error.VersionUnsupported },
        .{ "{\"v\":3,\"v\":3" ++ rest, error.Damaged },
    };
    for (cases) |c| {
        const got: LineError!u64 = if (parseLineHead(arena.allocator(), c[0])) |head| head.seq else |err| err;
        std.testing.expectEqual(c[1], got) catch |err| {
            std.debug.print("{s}\n", .{c[0]});
            return err;
        };
    }
}

test "a frame of length zero is torn, never an empty line" {
    var bytes: [header_size + 16]u8 = @splat(0);
    encodeHeader(.{ .computer = 1, .segment = 1, .first_seq = 1, .prev = @splat(0) }, bytes[0..header_size]);
    // CRC-32C of no bytes is 0: eight zero bytes would otherwise be a whole frame.
    try std.testing.expectEqual(@as(u32, 0), api.crc32c(""));
    var frames: Frames = .{ .bytes = &bytes };
    try std.testing.expectEqual(Frames.Next{ .torn = header_size }, frames.next());
}

test "a segment shorter than its header is torn at its start, never read past its end" {
    const bytes: [header_size - 1]u8 = @splat(0);
    for (0..bytes.len + 1) |len| {
        var frames: Frames = .{ .bytes = bytes[0..len] };
        try std.testing.expectEqual(Frames.Next{ .torn = 0 }, frames.next());
    }
}

test "parseLineHeadFull refuses invalid is, missing or invalid source, and raw newlines while preserving VersionUnsupported" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const damaged = [_][]const u8{
        // Invalid "is"
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"other\",\"kind\":\"gap\"}",
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"\",\"kind\":\"gap\"}",
        // Missing or malformed "source"
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"is\":\"fact\",\"kind\":\"gap\"}",
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{},\"is\":\"fact\",\"kind\":\"gap\"}",
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"unknown\":\"x\"},\"is\":\"fact\",\"kind\":\"gap\"}",
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\",\"inside\":\"probe\"},\"is\":\"fact\",\"kind\":\"gap\"}",
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"outside\":\"\"},\"is\":\"fact\",\"kind\":\"gap\"}",
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"inside\":\"\"},\"is\":\"report\",\"kind\":\"gap\"}",
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"engine_event\":1,\"history\":\"nothex\"},\"is\":\"fact\",\"kind\":\"gap\"}",
        "{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"history\":\"0123456789abcdef0123456789abcdef\"},\"is\":\"fact\",\"kind\":\"gap\"}",
        // Raw unescaped newline in JSON whitespace
        "{\"v\":1,\n\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"gap\"}",
    };
    for (damaged) |line| {
        try std.testing.expectError(error.Damaged, parseLineHead(arena.allocator(), line));
        try std.testing.expectError(error.Damaged, parseLineHeadFull(arena.allocator(), line));
    }

    // VersionUnsupported still takes precedence over missing fields or raw newline.
    try std.testing.expectError(error.VersionUnsupported, parseLineHead(arena.allocator(), "{\"v\":3,\n\"is\":\"bogus\"}"));

    // Valid forms with leading whitespace (forcing parseLineHeadFull) succeed.
    const valid = [_][]const u8{
        "{ \"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"gap\"}",
        "{ \"v\":2,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"inside\":\"probe\"},\"is\":\"report\",\"kind\":\"gap\"}",
        "{ \"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"engine_event\":7},\"is\":\"fact\",\"kind\":\"gap\"}",
        "{ \"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"c1\",\"source\":{\"engine_event\":7,\"history\":\"0123456789abcdef0123456789abcdef\"},\"is\":\"fact\",\"kind\":\"gap\"}",
    };
    for (valid) |line| {
        const h = try parseLineHead(arena.allocator(), line);
        try std.testing.expectEqual(@as(u64, 5), h.seq);
    }
}
