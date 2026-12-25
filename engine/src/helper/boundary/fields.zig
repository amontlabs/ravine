//! Reads the top-level fields of a call's JSON body that a service's rules name
//! (`operation-of-a-request`, `host-service-channel`).
//!
//! The body is read strictly, as one JSON document (RFC 8259): one object, strings of valid
//! UTF-8 with no raw control byte, escapes resolved as the service resolves them, numbers and
//! the three literals spelled as JSON spells them, nothing after the object but white space,
//! and at most `depth_max` containers deep. A body that is not such a document gives nothing:
//! every key is unclear. The body is only read: nothing here changes a byte of it.
//!
//! A key reads as one value only when the document holds it exactly once, as a string of 1 to
//! `rules.field_max` visible ASCII bytes. Two keys are the same key when they are once their
//! letters are read without their case, as Go's `encoding/json` matches them (`K`, the Kelvin
//! sign, read as `k`, and `ſ`, the long s, as `s`): `{"model":"a","Model":"b"}` holds `model`
//! twice, and a service written in Go may take either. A string with a UTF-16 half alone may be
//! read several ways, and is not one value. A top-level key that holds a NUL makes every key
//! unclear: a reader whose strings end at a NUL, as C's do, finds another key in it, `model` in
//! `"model\u0000"`.

const std = @import("std");
const rules = @import("rules.zig");

/// The most bytes of a body read for its fields. A body longer than this, or a chunked body not
/// ended within it, is not read: every key is unclear.
pub const read_max = 16 * 1024 * 1024;
/// The deepest nesting read. A deeper document is not read.
pub const depth_max = 64;
/// The longest key compared, once its escapes are resolved: a rule's key is at most
/// `rules.field_max` bytes, each of which a key may spell in at most three bytes (the Kelvin sign).
const key_max = 3 * rules.field_max;

/// Where the value of each key is kept while it is read.
pub const Bufs = [rules.rules_max][rules.field_max]u8;

/// Reads `body` for each of `keys` (visible ASCII, as a rule's key is), into `out` (one per key,
/// its value in `bufs`). A body that is not one JSON object gives every key unclear.
pub fn read(body: []const u8, keys: []const []const u8, out: []rules.FieldFact, bufs: *Bufs) void {
    std.debug.assert(keys.len <= out.len);
    std.debug.assert(keys.len <= bufs.len);
    var state: [rules.rules_max]Seen = @splat(.{});
    var r: Reader = .{ .text = body };
    const whole = r.document(keys, state[0..keys.len], bufs);
    for (keys, 0..) |k, i| {
        const s = &state[i];
        out[i] = .{ .key = k, .read = if (whole and s.count == 1 and s.fits) .{ .one = bufs[i][0..s.len] } else .unclear };
    }
}

/// `read`, of a body whose head says it is `content_type`: null when it does not say. A service may
/// go by that and read the same bytes in another way than as JSON, so a key is unclear when such a
/// reader finds it in them too, and every key is when its text is in a charset that does not write
/// ASCII as it is. A body whose head names no type may be read as a form: Rack reads a POST so.
pub fn readAs(content_type: ?[]const u8, body: []const u8, keys: []const []const u8, out: []rules.FieldFact, bufs: *Bufs) void {
    read(body, keys, out, bufs);
    const said = content_type orelse "";
    // Its parameters, past a `;` or a `,`, name no type.
    const names_type = std.mem.trim(u8, said[0 .. std.mem.findAny(u8, said, ";,") orelse said.len], " \t").len > 0;
    if (!writesAscii(said)) {
        for (out[0..keys.len]) |*o| o.read = .unclear;
    } else if (!names_type or std.ascii.findIgnoreCase(said, "x-www-form-urlencoded") != null) {
        for (keys, out[0..keys.len]) |k, *o| if (inForm(body, k)) {
            o.read = .unclear;
        };
    }
}

/// Whether every charset `content_type` names writes ASCII as it is. In UTF-7, `+ACI-` is a quote,
/// and in UTF-16 no byte of a JSON text is what it seems.
fn writesAscii(content_type: []const u8) bool {
    const known = [_][]const u8{ "utf-8", "utf8", "us-ascii", "ascii", "iso-8859-1", "latin1", "windows-1252" };
    const word = "charset";
    var rest = content_type;
    while (std.ascii.findIgnoreCase(rest, word)) |at| {
        rest = std.mem.trimStart(u8, rest[at + word.len ..], " \t");
        if (std.mem.startsWith(u8, rest, "*")) return false;
        if (!std.mem.startsWith(u8, rest, "=")) continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t\"'");
        const name = rest[0 .. std.mem.findAny(u8, rest, " \t\"';,") orelse rest.len];
        for (known) |k| {
            if (std.ascii.eqlIgnoreCase(name, k)) break;
        } else return false;
    }
    return true;
}

/// Whether a reader of forms finds `key` in `body`. Pieces end at `&`, for some readers at `;` too,
/// and the name of one at its `=`.
fn inForm(body: []const u8, key: []const u8) bool {
    var key_buf: [key_max]u8 = undefined;
    const want = formName(key, false, &key_buf) orelse return false;
    var pieces = std.mem.tokenizeAny(u8, body, "&;");
    while (pieces.next()) |piece| {
        var name_buf: [key_max]u8 = undefined;
        const name = formName(piece[0 .. std.mem.findScalar(u8, piece, '=') orelse piece.len], true, &name_buf) orelse continue;
        if (std.ascii.eqlIgnoreCase(name, want)) return true;
    }
    return false;
}

/// The field a form's `name` gives a value to, escapes undone when it is `coded`, as the most lenient
/// of the readers tell it: `a[b]` and `[a]` are part of `a`, the space before a name is not in it, and
/// PHP reads a dot or a space in one as `_`. Null when it is longer than any key.
fn formName(name: []const u8, coded: bool, buf: *[key_max]u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < name.len) {
        var b = name[i];
        i += 1;
        if (coded and b == '+') b = ' ';
        if (coded and b == '%' and name.len - i >= 2) {
            const high = std.fmt.charToDigit(name[i], 16) catch 16;
            const low = std.fmt.charToDigit(name[i + 1], 16) catch 16;
            if (high < 16 and low < 16) {
                b = high * 16 + low;
                i += 2;
            }
        }
        if (n == 0 and (b == '[' or std.ascii.isWhitespace(b))) continue;
        if (b == '[' or b == ']' or b == 0) break;
        if (n == buf.len) return null;
        buf[n] = if (b == '.' or b == ' ') '_' else b;
        n += 1;
    }
    return buf[0..n];
}

/// What the document held of one key.
const Seen = struct {
    count: u32 = 0,
    /// Its value is a string that fits: 1 to `field_max` visible ASCII bytes, read one way.
    fits: bool = false,
    len: usize = 0,
};

const Error = error{ NotJson, NulInKey };

const Reader = struct {
    text: []const u8,
    at: usize = 0,

    /// Reads the whole document. Returns whether it is one JSON object and nothing more, with no NUL
    /// in a top-level key.
    fn document(r: *Reader, keys: []const []const u8, seen: []Seen, bufs: *Bufs) bool {
        r.object(keys, seen, bufs) catch return false;
        r.space();
        return r.at == r.text.len;
    }

    fn space(r: *Reader) void {
        while (r.at < r.text.len) : (r.at += 1) switch (r.text[r.at]) {
            ' ', '\t', '\n', '\r' => {},
            else => return,
        };
    }

    fn take(r: *Reader, byte: u8) Error!void {
        if (r.at >= r.text.len or r.text[r.at] != byte) return error.NotJson;
        r.at += 1;
    }

    fn peek(r: *const Reader) ?u8 {
        return if (r.at < r.text.len) r.text[r.at] else null;
    }

    /// The top-level object, each key compared with `keys`.
    fn object(r: *Reader, keys: []const []const u8, seen: []Seen, bufs: *Bufs) Error!void {
        r.space();
        try r.take('{');
        r.space();
        if (r.peek() == '}') {
            r.at += 1;
            return;
        }
        while (true) {
            r.space();
            var key_buf: [key_max]u8 = undefined;
            const key = try r.string(&key_buf);
            if (key.nul) return error.NulInKey;
            r.space();
            try r.take(':');
            r.space();
            const which = if (key.whole and !key.halves) matchKey(key_buf[0..key.len], keys) else null;
            if (which) |i| {
                seen[i].count +|= 1;
                if (r.peek() == '"') {
                    const v = try r.string(&bufs[i]);
                    seen[i].fits = v.whole and !v.halves and v.len > 0 and visible(bufs[i][0..v.len]);
                    seen[i].len = v.len;
                } else {
                    seen[i].fits = false;
                    try r.value(1);
                }
            } else try r.value(1);
            r.space();
            const next = r.peek() orelse return error.NotJson;
            r.at += 1;
            switch (next) {
                ',' => {},
                '}' => return,
                else => return error.NotJson,
            }
        }
    }

    /// Any value, `depth` containers deep.
    fn value(r: *Reader, depth: usize) Error!void {
        r.space();
        const first = r.peek() orelse return error.NotJson;
        switch (first) {
            '{', '[' => {
                if (depth >= depth_max) return error.NotJson;
                r.at += 1;
                const close: u8 = if (first == '{') '}' else ']';
                r.space();
                if (r.peek() == close) {
                    r.at += 1;
                    return;
                }
                while (true) {
                    r.space();
                    if (first == '{') {
                        var skip: [0]u8 = undefined;
                        _ = try r.string(&skip);
                        r.space();
                        try r.take(':');
                    }
                    try r.value(depth + 1);
                    r.space();
                    const next = r.peek() orelse return error.NotJson;
                    r.at += 1;
                    if (next == close) return;
                    if (next != ',') return error.NotJson;
                }
            },
            '"' => {
                var skip: [0]u8 = undefined;
                _ = try r.string(&skip);
            },
            't' => try r.literal("true"),
            'f' => try r.literal("false"),
            'n' => try r.literal("null"),
            '-', '0'...'9' => try r.number(),
            else => return error.NotJson,
        }
    }

    fn literal(r: *Reader, word: []const u8) Error!void {
        if (!std.mem.startsWith(u8, r.text[r.at..], word)) return error.NotJson;
        r.at += word.len;
    }

    fn digits(r: *Reader) usize {
        const start = r.at;
        while (r.at < r.text.len and std.ascii.isDigit(r.text[r.at])) r.at += 1;
        return r.at - start;
    }

    /// `-? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?`
    fn number(r: *Reader) Error!void {
        if (r.peek() == '-') r.at += 1;
        const first = r.peek() orelse return error.NotJson;
        if (first == '0') {
            r.at += 1;
        } else if (first >= '1' and first <= '9') {
            _ = r.digits();
        } else return error.NotJson;
        if (r.peek() == '.') {
            r.at += 1;
            if (r.digits() == 0) return error.NotJson;
        }
        if (r.peek() == 'e' or r.peek() == 'E') {
            r.at += 1;
            if (r.peek() == '+' or r.peek() == '-') r.at += 1;
            if (r.digits() == 0) return error.NotJson;
        }
    }

    /// What a string read into a buffer gave.
    const Str = struct {
        /// Bytes of it kept, escapes resolved.
        len: usize,
        /// Every byte of it fit the buffer.
        whole: bool,
        /// It holds a UTF-16 half alone, which services read in different ways.
        halves: bool,
        /// It holds a NUL, where some services end it. Only an escape writes one.
        nul: bool,
    };

    /// How many bytes at the start of `text` are plain JSON string ASCII (`0x20..0x7f` excluding
    /// `"` and `\`).
    fn plainAsciiRun(text: []const u8) usize {
        const V = @Vector(16, u8);
        var i: usize = 0;
        while (i + 16 <= text.len) : (i += 16) {
            const v: V = text[i..][0..16].*;
            const special = @intFromBool(v < @as(V, @splat(0x20))) |
                @intFromBool(v >= @as(V, @splat(0x80))) |
                @intFromBool(v == @as(V, @splat('"'))) |
                @intFromBool(v == @as(V, @splat('\\')));
            if (@reduce(.Or, special) != 0) break;
        }
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (ch < 0x20 or ch >= 0x80 or ch == '"' or ch == '\\') break;
        }
        return i;
    }

    /// A string, its escapes resolved into `buf`, as much of it as fits.
    fn string(r: *Reader, buf: []u8) Error!Str {
        try r.take('"');
        var out: Str = .{ .len = 0, .whole = true, .halves = false, .nul = false };
        while (true) {
            const plain = plainAsciiRun(r.text[r.at..]);
            if (plain > 0) {
                put(buf, &out, r.text[r.at..][0..plain]);
                r.at += plain;
            }
            const ch = r.peek() orelse return error.NotJson;
            switch (ch) {
                '"' => {
                    r.at += 1;
                    return out;
                },
                '\\' => {
                    r.at += 1;
                    const e = r.peek() orelse return error.NotJson;
                    r.at += 1;
                    const simple: ?u8 = switch (e) {
                        '"' => '"',
                        '\\' => '\\',
                        '/' => '/',
                        'b' => 0x08,
                        'f' => 0x0c,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'u' => null,
                        else => return error.NotJson,
                    };
                    if (simple) |b| {
                        put(buf, &out, &.{b});
                        continue;
                    }
                    const unit = try r.hex4();
                    if (unit == 0) out.nul = true;
                    var cp: u21 = unit;
                    if (unit >= 0xd800 and unit <= 0xdbff) {
                        // A high half: its low half must follow at once.
                        if (std.mem.startsWith(u8, r.text[r.at..], "\\u")) {
                            const save = r.at;
                            r.at += 2;
                            const low = try r.hex4();
                            if (low >= 0xdc00 and low <= 0xdfff) {
                                cp = 0x10000 + ((@as(u21, unit) - 0xd800) << 10) + (low - 0xdc00);
                            } else {
                                r.at = save;
                                out.halves = true;
                                cp = 0xfffd;
                            }
                        } else {
                            out.halves = true;
                            cp = 0xfffd;
                        }
                    } else if (unit >= 0xdc00 and unit <= 0xdfff) {
                        out.halves = true;
                        cp = 0xfffd;
                    }
                    var enc: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &enc) catch return error.NotJson;
                    put(buf, &out, enc[0..n]);
                },
                0...0x1f => return error.NotJson,
                0x20...0x21, 0x23...0x5b, 0x5d...0x7f => {
                    r.at += 1;
                    put(buf, &out, &.{ch});
                },
                0x80...0xff => {
                    const n = std.unicode.utf8ByteSequenceLength(ch) catch return error.NotJson;
                    if (r.text.len - r.at < n) return error.NotJson;
                    const seq = r.text[r.at..][0..n];
                    _ = std.unicode.utf8Decode(seq) catch return error.NotJson;
                    r.at += n;
                    put(buf, &out, seq);
                },
            }
        }
    }

    fn hex4(r: *Reader) Error!u16 {
        if (r.text.len - r.at < 4) return error.NotJson;
        var v: u16 = 0;
        for (r.text[r.at..][0..4]) |h| {
            v = v * 16 + (std.fmt.charToDigit(h, 16) catch return error.NotJson);
        }
        r.at += 4;
        return v;
    }
};

fn put(buf: []u8, out: *Reader.Str, bytes: []const u8) void {
    if (!out.whole or buf.len - out.len < bytes.len) {
        out.whole = false;
        return;
    }
    @memcpy(buf[out.len..][0..bytes.len], bytes);
    out.len += bytes.len;
}

fn visible(text: []const u8) bool {
    for (text) |ch| if (ch < 0x21 or ch > 0x7e) return false;
    return true;
}

/// The key of `keys` that `key` names, once both are read without the case of their letters.
fn matchKey(key: []const u8, keys: []const []const u8) ?usize {
    var folded_buf: [key_max]u8 = undefined;
    const folded = fold(key, &folded_buf);
    for (keys, 0..) |k, i| if (std.ascii.eqlIgnoreCase(folded, k)) return i;
    return null;
}

/// `key` with the Kelvin sign written `k` and the long s written `s`, the two letters past ASCII
/// that fold to an ASCII letter.
fn fold(key: []const u8, buf: *[key_max]u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < key.len) {
        if (std.mem.startsWith(u8, key[i..], "\u{212A}")) {
            buf[n] = 'k';
            i += 3;
        } else if (std.mem.startsWith(u8, key[i..], "\u{017F}")) {
            buf[n] = 's';
            i += 2;
        } else {
            buf[n] = key[i];
            i += 1;
        }
        n += 1;
    }
    return buf[0..n];
}

const testing = std.testing;

/// Where `readOne` keeps the value it read, for as long as the test looks at it.
var one_bufs: Bufs = undefined;

fn readOne(body: []const u8, key: []const u8) rules.FieldRead {
    var out: [1]rules.FieldFact = undefined;
    read(body, &.{key}, &out, &one_bufs);
    return out[0].read;
}

fn expectOne(want: []const u8, got: rules.FieldRead) !void {
    switch (got) {
        .one => |v| try testing.expectEqualStrings(want, v),
        .unclear => return error.TestExpectedEqual,
    }
}

fn expectUnclear(got: rules.FieldRead) !void {
    switch (got) {
        .one => return error.TestExpectedEqual,
        .unclear => {},
    }
}

test "a body's top-level string field is read once its whole document is JSON" {
    try expectOne("llama3:8b", readOne("{\"model\":\"llama3:8b\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":false}", "model"));
    try expectOne("llama3", readOne(" \r\n\t{ \"stream\" : true , \"model\" : \"llama3\" } \n", "model"));
    // Escapes are resolved as the service resolves them, in the key and in the value.
    try expectOne("llama3:8b", readOne("{\"mod\\u0065l\":\"llama3\\u003a8b\"}", "model"));
    try expectOne("a/b", readOne("{\"model\":\"a\\/b\"}", "model"));
    // A field only nested is not the top-level one.
    try expectUnclear(readOne("{\"options\":{\"model\":\"x\"}}", "model"));
    // Several keys at once, each as it was read.
    var out: [3]rules.FieldFact = undefined;
    var bufs: Bufs = undefined;
    read("{\"model\":\"m\",\"stream\":true,\"format\":\"json\"}", &.{ "model", "stream", "format" }, &out, &bufs);
    try expectOne("m", out[0].read);
    try expectUnclear(out[1].read);
    try expectOne("json", out[2].read);
    try testing.expectEqualStrings("stream", out[1].key);
}

test "a field is unclear when absent, written twice in any case, not a string, too long, or read several ways" {
    const unclear = [_][]const u8{
        "{}",
        "{\"stream\":false}",
        // Twice: as written, in another case, with the Kelvin sign or the long s Go folds.
        "{\"model\":\"a\",\"model\":\"a\"}",
        "{\"model\":\"a\",\"Model\":\"b\"}",
        "{\"MODEL\":\"b\",\"model\":\"a\"}",
        "{\"model\":\"a\",\"mode\\u006C\":\"b\"}",
        // Not a string, or an empty one.
        "{\"model\":7}",
        "{\"model\":null}",
        "{\"model\":[\"a\"]}",
        "{\"model\":{\"name\":\"a\"}}",
        "{\"model\":\"\"}",
        // Past the longest value a rule names, or holding what no rule's value does.
        "{\"model\":\"" ++ &@as([65]u8, @splat('a')) ++ "\"}",
        "{\"model\":\"llama3 \"}",
        "{\"model\":\"llama3\\u0000\"}",
        "{\"model\":\"llam\u{e1}3\"}",
        // A UTF-16 half alone.
        "{\"model\":\"a\\ud800\"}",
        "{\"model\":\"a\\udc00b\"}",
    };
    for (unclear) |body| expectUnclear(readOne(body, "model")) catch |err| {
        std.debug.print("read as one value: {s}\n", .{body});
        return err;
    };
    try expectUnclear(readOne("{\"\u{212A}ind\":\"a\",\"kind\":\"b\"}", "kind"));
    try expectUnclear(readOne("{\"\u{017F}tream\":\"a\",\"stream\":\"b\"}", "stream"));
    // Read once in another case: one value, as a service that folds case takes it.
    try expectOne("a", readOne("{\"Model\":\"a\"}", "model"));
    try expectOne("a", readOne("{\"\u{212A}ind\":\"a\"}", "kind"));
    // Exactly 64 visible bytes fit.
    try expectOne(&@as([64]u8, @splat('a')), readOne("{\"model\":\"" ++ &@as([64]u8, @splat('a')) ++ "\"}", "model"));
}

test "a top-level key that holds a NUL makes every key unclear" {
    const bodies = [_][]const u8{
        // A reader whose strings end at a NUL finds `action` twice in each, and may take either.
        "{\"action\\u0000\":\"delete\",\"action\":\"status\"}",
        "{\"action\":\"status\",\"action\\u0000\":\"delete\"}",
        // In a key longer than any compared, and in one that also holds a UTF-16 half alone.
        "{\"action\\u0000" ++ &@as([300]u8, @splat('x')) ++ "\":\"delete\",\"action\":\"status\"}",
        "{\"action\":\"status\",\"action\\u0000\\ud800\":\"delete\"}",
        // In a key that starts as no ruled key does.
        "{\"x\\u0000\":1,\"action\":\"status\"}",
    };
    for (bodies) |body| {
        errdefer std.debug.print("{s}\n", .{body});
        try expectUnclear(readOne(body, "action"));
    }
    // One in another field's value, or in a key deeper down, names no top-level key.
    try expectOne("status", readOne("{\"x\":\"action\\u0000\",\"y\":{\"action\\u0000\":1},\"action\":\"status\"}", "action"));
}

test "a key is unclear when a reader that goes by the body's content type finds it another way" {
    const form = "application/x-www-form-urlencoded";
    const cases = [_]struct { said: ?[]const u8, body: []const u8, one: bool }{
        // JSON, and JSON that `curl -d` sends as a form without a word.
        .{ .said = null, .body = "{\"action\":\"status\"}", .one = true },
        .{ .said = "application/json", .body = "{\"action\":\"status\",\"x\":\"&action=delete&y=\"}", .one = true },
        .{ .said = form, .body = "{\"action\":\"status\"}", .one = true },
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\"&reaction=1&actions=2;y&act=3\"}", .one = true },
        // The same bytes hold it as a form, in each way a reader takes a name.
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\"&action=delete&y=\"}", .one = false },
        .{ .said = "Application/X-WWW-Form-Urlencoded; charset=UTF-8", .body = "{\"action\":\"status\",\"x\":\"&action=delete\"}", .one = false },
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\";action=delete;y=\"}", .one = false },
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\"&%61ction=delete&y=\"}", .one = false },
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\"&action[]=delete&y=\"}", .one = false },
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\"&[action]=delete&y=\"}", .one = false },
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\"&+action%00z=delete&y=\"}", .one = false },
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\"&action\"}", .one = true },
        .{ .said = form, .body = "{\"action\":\"status\",\"x\":\"&action&\"}", .one = false },
        // A head that names no type leaves a service to read a form.
        .{ .said = null, .body = "{\"action\":\"status\",\"x\":\"&action=delete&y=\"}", .one = false },
        .{ .said = " ", .body = "{\"action\":\"status\",\"x\":\"&action=delete&y=\"}", .one = false },
        .{ .said = " ; charset=utf-8", .body = "{\"action\":\"status\",\"x\":\"&action=delete&y=\"}", .one = false },
        .{ .said = " ; charset=utf-8", .body = "{\"action\":\"status\"}", .one = true },
        // A charset that writes ASCII as it is, and those that do not.
        .{ .said = "application/json; charset=utf-8", .body = "{\"action\":\"status\"}", .one = true },
        .{ .said = "application/json; charset=\"ISO-8859-1\"", .body = "{\"action\":\"status\"}", .one = true },
        .{ .said = "application/json; charset=utf-7", .body = "{\"action\":\"status\",\"x\":\"+ACI-,+ACI-action+ACI-:+ACI-delete\"}", .one = false },
        .{ .said = "application/json; charset=utf-8; Charset = utf-16", .body = "{\"action\":\"status\"}", .one = false },
        .{ .said = "application/json; charset*=utf-8''utf-7", .body = "{\"action\":\"status\"}", .one = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case.said orelse "", case.body });
        var out: [1]rules.FieldFact = undefined;
        readAs(case.said, case.body, &.{"action"}, &out, &one_bufs);
        if (case.one) try expectOne("status", out[0].read) else switch (out[0].read) {
            .one => return error.TestUnexpectedResult,
            .unclear => {},
        }
    }
    // PHP reads a dot in a name as `_`.
    var out: [1]rules.FieldFact = undefined;
    readAs(form, "{\"run_mode\":\"dry\",\"x\":\"&run.mode=wet&\"}", &.{"run_mode"}, &out, &one_bufs);
    try testing.expect(out[0].read == .unclear);
}

test "a body that is not one strict JSON object gives every key unclear" {
    const bodies = [_][]const u8{
        "",
        "model=llama3",
        "[{\"model\":\"m\"}]",
        "\"model\"",
        "{\"model\":\"m\"",
        "{\"model\":\"m\"}{}",
        "{\"model\":\"m\"} x",
        "{\"model\":\"m\",}",
        "{model:\"m\"}",
        "{'model':'m'}",
        "{\"model\":\"m\",\"n\":01}",
        "{\"model\":\"m\",\"n\":1.}",
        "{\"model\":\"m\",\"n\":.5}",
        "{\"model\":\"m\",\"n\":1e}",
        "{\"model\":\"m\",\"n\":+1}",
        "{\"model\":\"m\",\"n\":NaN}",
        "{\"model\":\"m\",\"n\":tru}",
        "{\"model\":\"m\",\"s\":\"a\tb\"}",
        "{\"model\":\"m\",\"s\":\"\\x41\"}",
        "{\"model\":\"m\",\"s\":\"\\u12\"}",
        "{\"model\":\"m\",\"s\":\"\xff\"}",
        "{\"model\":\"m\",\"s\":\"\xc0\xaf\"}",
        "\xef\xbb\xbf{\"model\":\"m\"}",
        "{\"model\":\"m\",\"a\":[1,]}",
        "{\"model\":\"m\",\"a\":[1 2]}",
        "{\"model\":\"m\"\"a\":1}",
        "{\"model\":\"m\",\"deep\":" ++ &@as([64]u8, @splat('[')) ++ &@as([64]u8, @splat(']')) ++ "}",
    };
    for (bodies) |body| expectUnclear(readOne(body, "model")) catch |err| {
        std.debug.print("read as JSON: {s}\n", .{body});
        return err;
    };
    // As deep as is read.
    try expectOne("m", readOne("{\"model\":\"m\",\"deep\":" ++ &@as([63]u8, @splat('[')) ++ &@as([63]u8, @splat(']')) ++ "}", "model"));
    try expectOne("m", readOne("{\"model\":\"m\",\"n\":[-0,1.5e+3,2E-1,0.0,true,false,null,\"\\ud83d\\ude00\",{}]}", "model"));
}

test "every document of distinct parts gives the field std.json reads, unclear when the key is there twice in any case, and the body is only read" {
    var prng = std.Random.DefaultPrng.init(0xf1e1d5);
    const random = prng.random();
    const Part = struct { text: []const u8, model: bool };
    const parts = [_]Part{
        .{ .text = "\"model\":\"llama3:8b\"", .model = true },
        .{ .text = "\"Model\":\"qwen\"", .model = true },
        .{ .text = "\"MODEL\":3", .model = true },
        .{ .text = "\"mod\\u0065l\":\"\\u0041\"", .model = true },
        .{ .text = "\"model \":\"m\"", .model = false },
        .{ .text = "\"stream\":true", .model = false },
        .{ .text = "\"n\":[1,{\"model\":\"x\"}]", .model = false },
        .{ .text = "\"o\":{}", .model = false },
    };
    var doc_buf: [512]u8 = undefined;
    for (0..5000) |_| {
        var order: [parts.len]usize = undefined;
        for (&order, 0..) |*o, i| o.* = i;
        random.shuffle(usize, &order);
        const count = random.uintLessThan(usize, 5);
        var n: usize = 1;
        doc_buf[0] = '{';
        var models: usize = 0;
        var model_part: ?Part = null;
        for (order[0..count], 0..) |pi, i| {
            if (i > 0) {
                doc_buf[n] = ',';
                n += 1;
            }
            const p = parts[pi];
            @memcpy(doc_buf[n..][0..p.text.len], p.text);
            n += p.text.len;
            if (p.model) {
                models += 1;
                model_part = p;
            }
        }
        doc_buf[n] = '}';
        n += 1;
        const doc = doc_buf[0..n];
        const before = try testing.allocator.dupe(u8, doc);
        defer testing.allocator.free(before);
        const got = readOne(doc, "model");
        try testing.expectEqualSlices(u8, before, doc);
        if (models != 1) {
            try expectUnclear(got);
            continue;
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, doc, .{});
        defer parsed.deinit();
        var it = parsed.value.object.iterator();
        const want: ?[]const u8 = while (it.next()) |e| {
            if (std.ascii.eqlIgnoreCase(e.key_ptr.*, "model")) break switch (e.value_ptr.*) {
                .string => |v| v,
                else => null,
            };
        } else return error.TestUnexpectedResult;
        if (want) |w| try expectOne(w, got) else try expectUnclear(got);
    }
}
