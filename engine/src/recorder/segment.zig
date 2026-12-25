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
    /// True when the line is a flat canonical JSON object with unique keys, no escapes, depth <= 2,
    /// `seq <= maxInt(i64)`, valid `is`, and (for engine `computer_checkpoint`) positive `checkpoint`.
    clean_json: bool = false,
    /// The line's `count`, read only when `clean_json` is set: null then says the line has none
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

fn scanSimpleJsonStr(s: []const u8) ?[]const u8 {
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
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '"') return s[0..i];
        if (c < 0x20 or c >= 0x80 or c == '\\') return null;
    }
    return null;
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

/// Fast path for canonical recorder lines (`{"v":1|2,"seq":...}` with no escapes, whitespace,
/// or nested values but `source` and the `count` a counted line has right after its kind).
/// Returns null on any deviation so `parseLineHead` falls back to the full streaming
/// `std.json.Scanner`.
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
        if (!consumeLiteral(line, &pos, "}")) return null;
        source_val.outside = out_s;
    } else if (consumeLiteral(line, &pos, "\"inside\":\"")) {
        const in_s = scanSimpleJsonStr(line[pos..]) orelse return null;
        pos += in_s.len + 1;
        if (!consumeLiteral(line, &pos, "}")) return null;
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
            '"' => {
                pos += 1;
                const sv = scanSimpleJsonStr(line[pos..]) orelse return null;
                pos += sv.len + 1;
            },
            '0'...'9' => {
                const nv = scanSimpleUint(line[pos..]) orelse return null;
                pos += nv.len;
                if (nv.val > 0 and std.mem.eql(u8, k, "checkpoint")) checkpoint_ok = true;
            },
            '-' => {
                pos += 1;
                if (pos >= line.len or line[pos] < '1' or line[pos] > '9') return null;
                const nv = scanSimpleUint(line[pos..]) orelse return null;
                pos += nv.len;
            },
            't' => if (!consumeLiteral(line, &pos, "true")) return null,
            'f' => if (!consumeLiteral(line, &pos, "false")) return null,
            'n' => if (!consumeLiteral(line, &pos, "null")) return null,
            else => return null,
        }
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
        .clean_json = true,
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

    const from: FullSource = source orelse .{ .source = .{}, .is_engine = false };
    return .{
        .v = version,
        .seq = seq.value orelse return error.Damaged,
        .prev = prev.value orelse return error.Damaged,
        .time = time.value orelse return error.Damaged,
        .computer = computer.value orelse return error.Damaged,
        .source = from.source,
        .is = is.value orelse return error.Damaged,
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
    return .{
        .source = .{ .engine_event = engine_event.value, .history = history.value, .outside = outside.value, .inside = inside.value },
        .is_engine = engine_event.value != null and !outside.seen and !inside.seen and !other and history_ok,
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
    const Case = struct { source: []const u8 = "\"outside\":\"boundary\"", rest: []const u8, fast: bool, counted: ?Counted = null };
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
        .{ .rest = ",\"tool\":\"a\\nb\"", .fast = false },
    };
    for (cases) |c| {
        const line = try std.fmt.allocPrint(arena.allocator(), "{{\"v\":1,\"seq\":5,\"prev\":\"ab\",\"time\":\"t\",\"computer\":\"7\",\"source\":{{{s}}},\"is\":\"fact\",\"kind\":\"tool_call\"{s}}}", .{ c.source, c.rest });
        var full = try parseLineHeadFull(arena.allocator(), line);
        const fast = parseLineHeadFast(line);
        try std.testing.expectEqual(c.fast, fast != null);
        const got = fast orelse continue;
        try std.testing.expect(got.clean_json);
        try std.testing.expectEqualDeep(c.counted, got.counted);
        full.clean_json = true;
        full.counted = c.counted;
        try std.testing.expectEqualDeep(full, got);
    }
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
