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
    std.mem.writeInt(u32, out[4..8], api.crc32c(line), .little);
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

fn isHistoryHex(text: []const u8) bool {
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

fn parseUint(comptime T: type, tok: std.json.Token) ?T {
    const s = switch (tok) {
        .number, .allocated_number => |n| n,
        else => return null,
    };
    return std.fmt.parseInt(T, s, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}

fn parseStr(tok: std.json.Token) ?[]const u8 {
    return switch (tok) {
        .string, .allocated_string => |s| s,
        else => null,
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

fn isEnvelopeKey(k: []const u8) bool {
    return std.mem.eql(u8, k, "v") or
        std.mem.eql(u8, k, "seq") or
        std.mem.eql(u8, k, "prev") or
        std.mem.eql(u8, k, "time") or
        std.mem.eql(u8, k, "computer") or
        std.mem.eql(u8, k, "source") or
        std.mem.eql(u8, k, "is") or
        std.mem.eql(u8, k, "kind");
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

    var v_val: ?u16 = null;
    var v_seen = false;
    var v_bad = false;
    var seq_val: ?u64 = null;
    var prev_val: ?[]const u8 = null;
    var time_val: ?[]const u8 = null;
    var computer_val: ?[]const u8 = null;
    var is_val: ?[]const u8 = null;
    var kind_val: ?[]const u8 = null;
    var source_val: LineSource = .{};
    var source_seen = false;
    var source_is_engine = false;
    var bad_field = false;

    while (true) {
        const key_tok = try nextToken(&scanner, arena);
        const key = switch (key_tok) {
            .object_end => break,
            .string, .allocated_string => |s| s,
            else => return error.Damaged,
        };
        if (std.mem.eql(u8, key, "v")) {
            const val = try nextToken(&scanner, arena);
            if (v_seen) {
                v_bad = true;
                try skipAfterToken(&scanner, val);
            } else {
                v_seen = true;
                switch (val) {
                    .null => {},
                    .number, .allocated_number => {
                        if (parseUint(u16, val)) |n| {
                            v_val = n;
                        } else {
                            v_bad = true;
                        }
                    },
                    else => {
                        v_bad = true;
                        try skipAfterToken(&scanner, val);
                    },
                }
            }
        } else if (std.mem.eql(u8, key, "seq")) {
            const val = try nextToken(&scanner, arena);
            if (seq_val != null) {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            } else if (parseUint(u64, val)) |n| {
                seq_val = n;
            } else {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            }
        } else if (std.mem.eql(u8, key, "prev")) {
            const val = try nextToken(&scanner, arena);
            if (prev_val != null) {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            } else if (parseStr(val)) |s| {
                prev_val = s;
            } else {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            }
        } else if (std.mem.eql(u8, key, "time")) {
            const val = try nextToken(&scanner, arena);
            if (time_val != null) {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            } else if (parseStr(val)) |s| {
                time_val = s;
            } else {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            }
        } else if (std.mem.eql(u8, key, "computer")) {
            const val = try nextToken(&scanner, arena);
            if (computer_val != null) {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            } else if (parseStr(val)) |s| {
                computer_val = s;
            } else {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            }
        } else if (std.mem.eql(u8, key, "is")) {
            const val = try nextToken(&scanner, arena);
            if (is_val != null) {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            } else if (parseStr(val)) |s| {
                is_val = s;
            } else {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            }
        } else if (std.mem.eql(u8, key, "kind")) {
            const val = try nextToken(&scanner, arena);
            if (kind_val != null) {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            } else if (parseStr(val)) |s| {
                kind_val = s;
            } else {
                bad_field = true;
                try skipAfterToken(&scanner, val);
            }
        } else if (std.mem.eql(u8, key, "source")) {
            const val = try nextToken(&scanner, arena);
            if (source_seen) {
                bad_field = true;
                try skipAfterToken(&scanner, val);
                continue;
            }
            source_seen = true;
            switch (val) {
                .object_begin => {},
                else => {
                    bad_field = true;
                    try skipAfterToken(&scanner, val);
                    continue;
                },
            }
            var seen_ee = false;
            var seen_hist = false;
            var seen_out = false;
            var seen_in = false;
            var other_key = false;
            while (true) {
                const sk_tok = try nextToken(&scanner, arena);
                const sk = switch (sk_tok) {
                    .object_end => break,
                    .string, .allocated_string => |s| s,
                    else => return error.Damaged,
                };
                if (std.mem.eql(u8, sk, "engine_event")) {
                    const sv = try nextToken(&scanner, arena);
                    if (seen_ee) {
                        bad_field = true;
                        try skipAfterToken(&scanner, sv);
                    } else {
                        seen_ee = true;
                        switch (sv) {
                            .null => {},
                            .number, .allocated_number => {
                                if (parseUint(u64, sv)) |n| {
                                    source_val.engine_event = n;
                                } else {
                                    bad_field = true;
                                }
                            },
                            else => {
                                bad_field = true;
                                try skipAfterToken(&scanner, sv);
                            },
                        }
                    }
                } else if (std.mem.eql(u8, sk, "history")) {
                    const sv = try nextToken(&scanner, arena);
                    if (seen_hist) {
                        bad_field = true;
                        try skipAfterToken(&scanner, sv);
                    } else {
                        seen_hist = true;
                        switch (sv) {
                            .null => {},
                            .string, .allocated_string => |s| source_val.history = s,
                            else => {
                                bad_field = true;
                                try skipAfterToken(&scanner, sv);
                            },
                        }
                    }
                } else if (std.mem.eql(u8, sk, "outside")) {
                    other_key = true;
                    const sv = try nextToken(&scanner, arena);
                    if (seen_out) {
                        bad_field = true;
                        try skipAfterToken(&scanner, sv);
                    } else {
                        seen_out = true;
                        switch (sv) {
                            .null => {},
                            .string, .allocated_string => |s| source_val.outside = s,
                            else => {
                                bad_field = true;
                                try skipAfterToken(&scanner, sv);
                            },
                        }
                    }
                } else if (std.mem.eql(u8, sk, "inside")) {
                    other_key = true;
                    const sv = try nextToken(&scanner, arena);
                    if (seen_in) {
                        bad_field = true;
                        try skipAfterToken(&scanner, sv);
                    } else {
                        seen_in = true;
                        switch (sv) {
                            .null => {},
                            .string, .allocated_string => |s| source_val.inside = s,
                            else => {
                                bad_field = true;
                                try skipAfterToken(&scanner, sv);
                            },
                        }
                    }
                } else {
                    other_key = true;
                    try skipNextValue(&scanner);
                }
            }
            const hist_ok = if (source_val.history) |h| isHistoryHex(h) else !seen_hist;
            source_is_engine = source_val.engine_event != null and !other_key and hist_ok;
        } else {
            try skipNextValue(&scanner);
        }
    }

    switch (try nextToken(&scanner, arena)) {
        .end_of_document => {},
        else => return error.Damaged,
    }

    if (v_bad) return error.Damaged;
    const v = v_val orelse return error.Damaged;
    if (std.mem.indexOfScalar(u16, &line_versions_read, v) == null) return error.VersionUnsupported;
    if (bad_field) return error.Damaged;

    return .{
        .v = v,
        .seq = seq_val orelse return error.Damaged,
        .prev = prev_val orelse return error.Damaged,
        .time = time_val orelse return error.Damaged,
        .computer = computer_val orelse return error.Damaged,
        .source = source_val,
        .is = is_val orelse return error.Damaged,
        .kind = kind_val orelse return error.Damaged,
        .source_is_engine = source_is_engine,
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
        if (api.crc32c(line) != crc) return .{ .damaged = at };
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
