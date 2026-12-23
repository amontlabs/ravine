//! Wave 5F's in-process reproducers, on a copy of the boundary prototype with Wave 3D's sixteen
//! patches applied (`build.zig`). Each case is a reply a host could send back with a value it was
//! sent, written the way a real writer writes it, and the readers a program applies to read it.
//! The property is Wave 3D's own (`secret-values` as patch 9 reads it): after the boundary, no
//! reader gets the value whole (`whole`) or 12 of its characters in a row (`runs`).
//!
//! The readers here are written for the test, from the formats' specifications, and share no code
//! with `unescape.zig`: a test that decoded with the boundary's own view could not see what that
//! view leaves out. No value here is real.

const std = @import("std");
const proto = @import("../boundary.zig");
const guard = proto.guard;
const decode = proto.decode;
const match = proto.match;
const redact = proto.redact;
const escaped = proto.escaped;

const testing = std.testing;
const gpa = testing.allocator;

extern fn ravine_bench_compress(kind: c_int, in: [*]const u8, in_len: usize, out: [*]u8, out_cap: usize, flush_every: usize) usize;

fn compress(kind: c_int, plain: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, plain.len + plain.len / 2 + 4096);
    defer gpa.free(out);
    const n = ravine_bench_compress(kind, plain.ptr, plain.len, out.ptr, out.len, 0);
    if (n == 0) return error.CompressFailed;
    return gpa.dupe(u8, out[0..n]);
}

/// A base64 key whose symbols stand at most 11 characters apart: once they are escaped, no run of
/// 12 of its characters is left as it is.
const value = "q7Yb/3kZ+Rf0aN2u/Vx8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=";

fn firstRun(bytes: []const u8, needle: []const u8, w: usize) ?usize {
    var i: usize = 0;
    while (i + w <= needle.len) : (i += 1) {
        if (std.mem.find(u8, bytes, needle[i..][0..w])) |at| return at;
    }
    return null;
}

fn leaks(read: []const u8, mode: match.Mode) bool {
    return switch (mode) {
        .whole => std.mem.find(u8, read, value) != null,
        .runs => firstRun(read, value, 12) != null,
    };
}

// --- Readers, as programs apply them -------------------------------------------------------------

const Reader = enum { url, json, html, utf16le, utf16be };

fn hex(c: u8) ?u8 {
    return std.fmt.charToDigit(c, 16) catch null;
}

fn appendCodePoint(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &b) catch {
        try out.appendSlice(alloc, "\u{FFFD}");
        return;
    };
    try out.appendSlice(alloc, b[0..n]);
}

/// Percent-decoding, as a URL's query is read (RFC 3986, 2.1). `+` stays `+`.
fn readUrl(alloc: std.mem.Allocator, in: []const u8, out: *std.ArrayList(u8)) !void {
    var i: usize = 0;
    while (i < in.len) {
        if (in[i] == '%' and i + 2 < in.len + 0 and i + 2 <= in.len - 1) {
            if (hex(in[i + 1])) |h| if (hex(in[i + 2])) |l| {
                try out.append(alloc, h * 16 + l);
                i += 3;
                continue;
            };
        }
        try out.append(alloc, in[i]);
        i += 1;
    }
}

/// JSON string escapes (RFC 8259, 7), applied to the whole text: a reader decodes the strings,
/// and the value is in one.
fn readJson(alloc: std.mem.Allocator, in: []const u8, out: *std.ArrayList(u8)) !void {
    var i: usize = 0;
    while (i < in.len) {
        if (in[i] == '\\' and i + 1 < in.len) {
            const c = in[i + 1];
            switch (c) {
                '"', '\\', '/' => {
                    try out.append(alloc, c);
                    i += 2;
                    continue;
                },
                'b', 'f', 'n', 'r', 't' => {
                    try out.append(alloc, switch (c) {
                        'b' => 8,
                        'f' => 12,
                        'n' => '\n',
                        'r' => '\r',
                        else => '\t',
                    });
                    i += 2;
                    continue;
                },
                'u' => if (i + 6 <= in.len) {
                    const cp = std.fmt.parseInt(u21, in[i + 2 .. i + 6], 16) catch null;
                    if (cp) |v| {
                        try appendCodePoint(alloc, out, v);
                        i += 6;
                        continue;
                    }
                },
                else => {},
            }
        }
        try out.append(alloc, in[i]);
        i += 1;
    }
}

/// HTML character references as the HTML standard's tokenizer reads them in text (13.2.5.72 to
/// 13.2.5.80), as browsers and Python's `html.unescape` do: numeric ones with any number of
/// digits and an optional `;`, and the named ones of the standard's table that stand for ASCII
/// punctuation (a few of its 2,231).
fn readHtml(alloc: std.mem.Allocator, in: []const u8, out: *std.ArrayList(u8)) !void {
    const named = [_]struct { []const u8, u8 }{
        .{ "amp;", '&' },   .{ "lt;", '<' },     .{ "gt;", '>' },     .{ "quot;", '"' },   .{ "apos;", '\'' },
        .{ "sol;", '/' },   .{ "plus;", '+' },   .{ "equals;", '=' }, .{ "num;", '#' },    .{ "percnt;", '%' },
        .{ "bsol;", '\\' }, .{ "lowbar;", '_' }, .{ "period;", '.' }, .{ "colon;", ':' },  .{ "comma;", ',' },
        .{ "excl;", '!' },  .{ "quest;", '?' },  .{ "commat;", '@' }, .{ "dollar;", '$' }, .{ "ast;", '*' },
        .{ "lpar;", '(' },  .{ "rpar;", ')' },   .{ "lsqb;", '[' },   .{ "rsqb;", ']' },   .{ "lcub;", '{' },
        .{ "rcub;", '}' },  .{ "verbar;", '|' }, .{ "Hat;", '^' },    .{ "grave;", '`' },  .{ "semi;", ';' },
    };
    var i: usize = 0;
    outer: while (i < in.len) {
        if (in[i] == '&') {
            const rest = in[i + 1 ..];
            if (rest.len > 1 and rest[0] == '#') {
                const is_hex = rest[1] == 'x' or rest[1] == 'X';
                var j: usize = if (is_hex) 2 else 1;
                var cp: u32 = 0;
                const start = j;
                while (j < rest.len) : (j += 1) {
                    const d = std.fmt.charToDigit(rest[j], if (is_hex) 16 else 10) catch break;
                    cp = @min(cp * (if (is_hex) @as(u32, 16) else 10) + d, 0x110000);
                }
                if (j > start) {
                    if (j < rest.len and rest[j] == ';') j += 1;
                    try appendCodePoint(alloc, out, if (cp > 0x10FFFF or cp == 0) 0xFFFD else @intCast(cp));
                    i += 1 + j;
                    continue;
                }
            }
            for (named) |n| {
                if (std.mem.startsWith(u8, rest, n[0])) {
                    try out.append(alloc, n[1]);
                    i += 1 + n[0].len;
                    continue :outer;
                }
            }
        }
        try out.append(alloc, in[i]);
        i += 1;
    }
}

/// UTF-16 to UTF-8, a byte-order mark skipped, as a reader told the charset does.
fn readUtf16(alloc: std.mem.Allocator, in: []const u8, endian: std.builtin.Endian, out: *std.ArrayList(u8)) !void {
    var i: usize = 0;
    const bom: [2]u8 = switch (endian) {
        .little => .{ 0xFF, 0xFE },
        .big => .{ 0xFE, 0xFF },
    };
    if (in.len >= 2 and in[0] == bom[0] and in[1] == bom[1]) i = 2;
    while (i + 1 < in.len) : (i += 2) {
        const u = std.mem.readInt(u16, in[i..][0..2], endian);
        try appendCodePoint(alloc, out, if (u >= 0xD800 and u <= 0xDFFF) 0xFFFD else u);
    }
}

/// What a program reads: `text` through each reader, in order.
fn programReadsWith(alloc: std.mem.Allocator, text: []const u8, readers: []const Reader) ![]u8 {
    var cur: std.ArrayList(u8) = .empty;
    errdefer cur.deinit(alloc);
    try cur.appendSlice(alloc, text);
    for (readers) |r| {
        var next: std.ArrayList(u8) = .empty;
        errdefer next.deinit(alloc);
        switch (r) {
            .url => try readUrl(alloc, cur.items, &next),
            .json => try readJson(alloc, cur.items, &next),
            .html => try readHtml(alloc, cur.items, &next),
            .utf16le => try readUtf16(alloc, cur.items, .little, &next),
            .utf16be => try readUtf16(alloc, cur.items, .big, &next),
        }
        cur.deinit(alloc);
        cur = next;
    }
    return cur.toOwnedSlice(alloc);
}

fn programReads(text: []const u8, readers: []const Reader) ![]u8 {
    return programReadsWith(gpa, text, readers);
}

// --- Writers ----------------------------------------------------------------------------------------

/// `s` with each byte of `which` written as `fmt` gives it.
fn escapeSome(s: []const u8, which: []const u8, comptime fmt: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.mem.findScalar(u8, which, c) != null) {
            try out.print(gpa, fmt, .{c});
        } else {
            try out.append(gpa, c);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn utf16(s: []const u8, endian: std.builtin.Endian, bom: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (bom) try out.appendSlice(gpa, switch (endian) {
        .little => "\xFF\xFE",
        .big => "\xFE\xFF",
    });
    for (s) |c| {
        var two: [2]u8 = undefined;
        std.mem.writeInt(u16, &two, c, endian);
        try out.appendSlice(gpa, &two);
    }
    return out.toOwnedSlice(gpa);
}

const Case = struct {
    name: []const u8,
    text: []u8,
    readers: []const Reader,
};

/// Every way of writing the value tried here. Each is what a common writer does, named in
/// `name`, inside the text it usually sits in.
fn cases() ![]Case {
    var list: std.ArrayList(Case) = .empty;
    // A1. PHP's json_encode escapes `/`; the JSON then sits in a URL's query, percent-encoded:
    // an OAuth `state`, a redirect's `next`.
    {
        const php = try escapeSome(value, "/", "\\{c}");
        defer gpa.free(php);
        const json = try std.fmt.allocPrint(gpa, "{{\"k\":\"{s}\"}}", .{php});
        defer gpa.free(json);
        const q = try escapeSome(json, "{}\"\\/+=:", "%{X:0>2}");
        defer gpa.free(q);
        try list.append(gpa, .{ .name = "PHP JSON in a URL query (url, json)", .text = try std.fmt.allocPrint(gpa, "Location: https://app.example/cb?state={s}&x=1", .{q}), .readers = &.{ .url, .json } });
    }
    // A2. .NET's System.Text.Json escapes `+` as +; the document is then a string of another
    // JSON document, which doubles each backslash.
    {
        const inner = try escapeSome(value, "+", "\\u{X:0>4}");
        defer gpa.free(inner);
        const doubled = try escapeSome(inner, "\\", "\\{c}");
        defer gpa.free(doubled);
        try list.append(gpa, .{ .name = ".NET JSON inside a JSON string (json, json)", .text = try std.fmt.allocPrint(gpa, "{{\"body\":\"{{\\\"k\\\":\\\"{s}\\\"}}\"}}", .{doubled}), .readers = &.{ .json, .json } });
    }
    // A3. A percent-encoded URL in JSON whose writer escapes `%` (`%`): JSON.stringify with
    // an ASCII-only replacer.
    {
        const pct = try escapeSome(value, "/+=", "%{X:0>2}");
        defer gpa.free(pct);
        const j = try escapeSome(pct, "%", "\\u{X:0>4}");
        defer gpa.free(j);
        try list.append(gpa, .{ .name = "URL with % escaped in JSON (json, url)", .text = try std.fmt.allocPrint(gpa, "{{\"next\":\"https://x.example/?k={s}\"}}", .{j}), .readers = &.{ .json, .url } });
    }
    // A4. A URL encoded three times: a redirect inside a login link inside a tracking link.
    {
        const p1 = try escapeSome(value, "/+=", "%{X:0>2}");
        defer gpa.free(p1);
        const p2 = try escapeSome(p1, "%", "%{X:0>2}");
        defer gpa.free(p2);
        const p3 = try escapeSome(p2, "%", "%{X:0>2}");
        defer gpa.free(p3);
        try list.append(gpa, .{ .name = "a URL encoded three times (url, url, url)", .text = try std.fmt.allocPrint(gpa, "Location: /t?u={s}", .{p3}), .readers = &.{ .url, .url, .url } });
    }
    // B1. HTML5 named references for ASCII punctuation (`he` and `html-entities` in their
    // extensive modes write them).
    {
        var out: std.ArrayList(u8) = .empty;
        for (value) |c| switch (c) {
            '/' => try out.appendSlice(gpa, "&sol;"),
            '+' => try out.appendSlice(gpa, "&plus;"),
            '=' => try out.appendSlice(gpa, "&equals;"),
            else => try out.append(gpa, c),
        };
        defer out.deinit(gpa);
        try list.append(gpa, .{ .name = "HTML5 named references &sol; &plus; &equals; (html)", .text = try std.fmt.allocPrint(gpa, "<input value=\"{s}\">", .{out.items}), .readers = &.{.html} });
    }
    // B2. Numeric references padded with zeros, which every HTML reader takes.
    {
        const z = try escapeSome(value, "/+=", "&#x00000{X:0>2};");
        defer gpa.free(z);
        try list.append(gpa, .{ .name = "HTML numeric references padded with zeros (html)", .text = try std.fmt.allocPrint(gpa, "<p>{s}</p>", .{z}), .readers = &.{.html} });
    }
    // B3. A numeric reference with no `;` before a letter, which HTML reads the same.
    {
        const z = try escapeSome(value, "+", "&#{d}");
        defer gpa.free(z);
        try list.append(gpa, .{ .name = "HTML numeric reference without ; (html)", .text = try std.fmt.allocPrint(gpa, "<p>{s}</p>", .{z}), .readers = &.{.html} });
    }
    // C1, C2. The reply in UTF-16, as a Windows service or .NET's Encoding.Unicode writes it.
    {
        const doc = "{\"token\":\"" ++ value ++ "\"}";
        try list.append(gpa, .{ .name = "UTF-16LE with a BOM (utf16le)", .text = try utf16(doc, .little, true), .readers = &.{.utf16le} });
        try list.append(gpa, .{ .name = "UTF-16BE (utf16be)", .text = try utf16(doc, .big, false), .readers = &.{.utf16be} });
    }
    return list.toOwnedSlice(gpa);
}

fn freeCases(cs: []Case) void {
    for (cs) |c| gpa.free(c.text);
    gpa.free(cs);
}

fn makeSet(mode: match.Mode) !match.Set {
    const mask: [value.len]u8 = @splat('#');
    return match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = mode });
}

/// Through the streaming redactor of an identity reply, in pieces of 1 to 12 bytes with chunk
/// framing between them; returns the content the program gets.
fn throughStreamWith(alloc: std.mem.Allocator, set: *const match.Set, text: []const u8, rnd: std.Random) ![]u8 {
    var r = try redact.Redactor.init(alloc, set, 64);
    defer r.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var at: usize = 0;
    while (at < text.len) {
        const n = @min(text.len - at, 1 + rnd.uintLessThan(usize, 12));
        try r.framing("\r\n5\r\n");
        r.content(text[at..][0..n]) catch return error.HeldTooMuch;
        at += n;
        const ready = r.ready();
        try out.appendSlice(alloc, ready);
        r.consume(ready.len);
    }
    r.finish();
    try out.appendSlice(alloc, r.ready());
    r.consume(r.ready().len);
    var content: std.ArrayList(u8) = .empty;
    errdefer content.deinit(alloc);
    var i: usize = 0;
    while (i < out.items.len) {
        if (std.mem.startsWith(u8, out.items[i..], "\r\n5\r\n")) {
            i += 5;
            continue;
        }
        try content.append(alloc, out.items[i]);
        i += 1;
    }
    return content.toOwnedSlice(alloc);
}

fn throughStream(set: *const match.Set, text: []const u8, rnd: std.Random) ![]u8 {
    return throughStreamWith(gpa, set, text, rnd);
}

/// Through the search of text held whole: a held reply, a head, a trailer.
fn throughHeldWith(alloc: std.mem.Allocator, set: *const match.Set, text: []const u8) ![]u8 {
    const copy = try alloc.dupe(u8, text);
    errdefer alloc.free(copy);
    var removals: redact.Removals = .{};
    try escaped.redactAll(alloc, set, copy, &removals, .{ .lines = true });
    return copy;
}

fn throughHeld(set: *const match.Set, text: []const u8) ![]u8 {
    return throughHeldWith(gpa, set, text);
}

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

/// Through the guard of a gzip reply that streams; returns whether the reply was cut.
fn throughGuard(set: *const match.Set, text: []const u8, piece: usize) !guard.Cut {
    const coded = try compress(1, text);
    defer gpa.free(coded);
    var r = try guard.Relay.init(gpa, set, .gzip, 1 << 30, 1 << 20);
    defer r.deinit(gpa);
    var sink: Null = .{};
    var at: usize = 0;
    while (at < coded.len) {
        const n = @min(piece, coded.len - at);
        try r.take(gpa, coded[at..][0..n], true, 0, &sink);
        at += n;
        switch (r.decide(at == coded.len)) {
            .send => |k| r.sent(k),
            .cut => |why| return why,
            .held_too_much => return .too_large,
        }
    }
    return .none;
}

test "W5F-B1: every writer's form of the value is unreadable after the streaming redactor, in both modes" {
    const cs = try cases();
    defer freeCases(cs);
    var prng = std.Random.DefaultPrng.init(20261202);
    var failed: usize = 0;
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try makeSet(mode);
        defer set.deinit(gpa);
        for (cs) |c| {
            // The case is a real leak: the program reads the value from the text as it is.
            const plain = try programReads(c.text, c.readers);
            defer gpa.free(plain);
            try testing.expect(leaks(plain, mode));
            var bad = false;
            for (0..20) |_| {
                const got = try throughStream(&set, c.text, prng.random());
                defer gpa.free(got);
                const read = try programReads(got, c.readers);
                defer gpa.free(read);
                if (leaks(read, mode)) bad = true;
            }
            if (bad) {
                failed += 1;
                std.debug.print("  stream {t}: {s}: the program reads the value\n", .{ mode, c.name });
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

test "W5F-B1: every writer's form of the value is unreadable in a reply or a head held whole, in both modes" {
    const cs = try cases();
    defer freeCases(cs);
    var failed: usize = 0;
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try makeSet(mode);
        defer set.deinit(gpa);
        for (cs) |c| {
            const got = try throughHeld(&set, c.text);
            defer gpa.free(got);
            const read = try programReads(got, c.readers);
            defer gpa.free(read);
            if (leaks(read, mode)) {
                failed += 1;
                std.debug.print("  held {t}: {s}: the program reads the value\n", .{ mode, c.name });
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

test "W5F-B1: a gzip reply that streams with any writer's form of the value is cut, in both modes" {
    const cs = try cases();
    defer freeCases(cs);
    var failed: usize = 0;
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try makeSet(mode);
        defer set.deinit(gpa);
        for (cs) |c| {
            for ([_]usize{ 4096, 7, 1 }) |piece| {
                const why = try throughGuard(&set, c.text, piece);
                if (why == .none) {
                    failed += 1;
                    std.debug.print("  guard {t} piece {d}: {s}: forwarded whole\n", .{ mode, piece, c.name });
                    break;
                }
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

test "W5F-B1: text with escapes and no value passes every path unchanged" {
    // What a reader decodes here is never the value: nested escapes, references, UTF-16.
    const clean = [_][]const u8{
        "{\"body\":\"{\\\"k\\\":\\\"a\\\\u002Bb\\\\/c\\\"}\",\"u\":\"%255Cu002F\",\"h\":\"&amp;#x2F; &sol;&plus;&equals; &#x0000002F; &#43x\"}",
        "Location: /t?u=%25252F%5C%2F%26%2347%3B&y=%E2%82%AC",
    };
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try makeSet(mode);
        defer set.deinit(gpa);
        var prng = std.Random.DefaultPrng.init(9);
        for (clean) |text| {
            const got = try throughStream(&set, text, prng.random());
            defer gpa.free(got);
            try testing.expectEqualStrings(text, got);
            const held = try throughHeld(&set, text);
            defer gpa.free(held);
            try testing.expectEqualStrings(text, held);
            try testing.expectEqual(guard.Cut.none, try throughGuard(&set, text, 5));
        }
        const u16clean = try utf16("{\"token\":\"nothing to see here at all\"}", .little, true);
        defer gpa.free(u16clean);
        const held = try throughHeld(&set, u16clean);
        defer gpa.free(held);
        try testing.expectEqualSlices(u8, u16clean, held);
    }
}

// --- Compressed streams Wave 3D's report did not try: these hold on Wave 3D's tree -------------

fn relayCoded(set: *const match.Set, coding: decode.Coding, coded: []const u8, piece: usize, forwarded: *std.ArrayList(u8)) !guard.Cut {
    var r = try guard.Relay.init(gpa, set, coding, 1 << 30, 1 << 20);
    defer r.deinit(gpa);
    var sink: Null = .{};
    var at: usize = 0;
    while (at < coded.len) {
        const n = @min(piece, coded.len - at);
        try r.take(gpa, coded[at..][0..n], true, 0, &sink);
        at += n;
        switch (r.decide(at == coded.len)) {
            .send => |k| {
                try forwarded.appendSlice(gpa, r.heldBytes()[0..k]);
                r.sent(k);
            },
            .cut => |why| return why,
            .held_too_much => return error.HeldTooMuch,
        }
    }
    return .none;
}

test "held: a second gzip member, a second zstd frame cut short, bytes after the end: each cut" {
    var set = try makeSet(.whole);
    defer set.deinit(gpa);
    var clean_list: std.ArrayList(u8) = .empty;
    defer clean_list.deinit(gpa);
    for (0..40) |_| try clean_list.appendSlice(gpa, "{\"ok\":true,\"items\":[1,2,3,4,5,6,7,8,9]}\n");
    const clean = clean_list.items;
    const dirty = "{\"token\":\"" ++ value ++ "\"}\n";
    const g1 = try compress(1, clean);
    defer gpa.free(g1);
    const g2 = try compress(1, dirty);
    defer gpa.free(g2);
    const z1 = try compress(4, clean);
    defer gpa.free(z1);
    const dirty_clean = try std.mem.concat(gpa, u8, &.{ dirty, clean });
    defer gpa.free(dirty_clean);
    const z2 = try compress(4, dirty_clean);
    defer gpa.free(z2);
    const b1 = try compress(5, clean);
    defer gpa.free(b1);
    const two_members = try std.mem.concat(gpa, u8, &.{ g1, g2 });
    defer gpa.free(two_members);
    const z_cut = try std.mem.concat(gpa, u8, &.{ z1, z2[0 .. z2.len - 3] });
    defer gpa.free(z_cut);
    const g_tail = try std.mem.concat(gpa, u8, &.{ g1, "\x00\x00token=" ++ value });
    defer gpa.free(g_tail);
    const b_tail = try std.mem.concat(gpa, u8, &.{ b1, "token=" ++ value });
    defer gpa.free(b_tail);
    const z_tail = try std.mem.concat(gpa, u8, &.{ z1, "\x28\xb5\x2f" });
    defer gpa.free(z_tail);
    const cs = [_]struct { decode.Coding, []const u8 }{ .{ .gzip, two_members }, .{ .zstd, z_cut }, .{ .gzip, g_tail }, .{ .br, b_tail }, .{ .zstd, z_tail } };
    for (cs) |c| {
        for ([_]usize{ 16384, 333, 1 }) |piece| {
            var forwarded: std.ArrayList(u8) = .empty;
            defer forwarded.deinit(gpa);
            try testing.expect(try relayCoded(&set, c[0], c[1], piece, &forwarded) != .none);
            try testing.expectEqual(@as(?usize, null), firstRun(forwarded.items, value, 12));
        }
    }
}

test "held: ten thousand tiny zstd frames decode, are searched, and the value among them is cut" {
    var set = try makeSet(.runs);
    defer set.deinit(gpa);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(gpa);
    const one = try compress(4, "x");
    defer gpa.free(one);
    for (0..10_000) |_| try many.appendSlice(gpa, one);
    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(gpa);
    try testing.expectEqual(guard.Cut.none, try relayCoded(&set, .zstd, many.items, 4096, &forwarded));
    try testing.expectEqual(many.items.len, forwarded.items.len);
    // The value spread one character per frame.
    var spread: std.ArrayList(u8) = .empty;
    defer spread.deinit(gpa);
    for (value) |c| {
        const f = try compress(4, &.{c});
        defer gpa.free(f);
        try spread.appendSlice(gpa, f);
    }
    forwarded.clearRetainingCapacity();
    try testing.expectEqual(guard.Cut.value_found, try relayCoded(&set, .zstd, spread.items, 1, &forwarded));
}

// --- Bounded fuzzing of the reader's view ----------------------------------------------------------

const unescape = proto.unescape;

const ViewByte = struct { b: u8, from: u64, to: u64, escaped: bool };

/// A sink that takes the view byte by byte.
const Bytes = struct {
    alloc: std.mem.Allocator,
    out: *std.ArrayList(ViewByte),
    failed: bool = false,
    pub fn view(s: *Bytes, b: u8, from: u64, to: u64, esc: bool) void {
        s.out.append(s.alloc, .{ .b = b, .from = from, .to = to, .escaped = esc }) catch {
            s.failed = true;
        };
    }
};

/// A sink that also takes runs, as the boundary's own sinks do.
const Runs = struct {
    alloc: std.mem.Allocator,
    out: *std.ArrayList(ViewByte),
    failed: bool = false,
    pub fn view(s: *Runs, b: u8, from: u64, to: u64, esc: bool) void {
        s.out.append(s.alloc, .{ .b = b, .from = from, .to = to, .escaped = esc }) catch {
            s.failed = true;
        };
    }
    pub fn viewRun(s: *Runs, run: []const u8, from: u64, dropped: bool) void {
        for (run, 0..) |b, k| s.out.append(s.alloc, .{ .b = b, .from = from + k, .to = from + k + 1, .escaped = dropped and k == 0 }) catch {
            s.failed = true;
        };
    }
};

fn viewInPieces(comptime Sink: type, alloc: std.mem.Allocator, out: *std.ArrayList(ViewByte), text: []const u8, nest: bool, rnd: ?std.Random) !void {
    out.clearRetainingCapacity();
    var sink: Sink = .{ .alloc = alloc, .out = out };
    // The second reader's view is an option of the series only; Wave 3D's tree has one view.
    var opts: unescape.Options = .{};
    if (@hasField(unescape.Options, "nest")) opts.nest = nest;
    var u: unescape.Unescaper = .{ .opts = opts };
    var at: usize = 0;
    while (at < text.len) {
        const n = if (rnd) |r| @min(text.len - at, 1 + r.uintLessThan(usize, 9)) else text.len;
        u.feed(text[at..][0..n], &sink);
        at += n;
    }
    u.finish(&sink);
    if (sink.failed) return error.OutOfMemory;
}

test "fuzz: the view is the same in any pieces and through either sink, and each byte stands for at most text_per_byte" {
    const parallel = @import("parallel_test.zig");
    const total_iters: usize = 20_000;
    const workers_max = 16;
    var shard_runs: [workers_max]usize = @splat(0);
    const Ctx = struct {
        shard_runs: *[workers_max]usize,
    };
    const Runner = struct {
        fn run(worker_idx: usize, n_workers: usize, w_gpa: std.mem.Allocator, ctx: Ctx) anyerror!void {
            const alphabet = "%%%\\\\\\&&&#;xXuU0123456789abcdefABCDEF/+=nrtd:a s\r\n\x00lgtamp";
            var whole: std.ArrayList(ViewByte) = .empty;
            defer whole.deinit(w_gpa);
            var pieces: std.ArrayList(ViewByte) = .empty;
            defer pieces.deinit(w_gpa);
            var text: [240]u8 = undefined;
            var runs: usize = 0;
            var iter: usize = worker_idx;
            while (iter < total_iters) : (iter += n_workers) {
                var prng = std.Random.DefaultPrng.init(20261202 +% @as(u64, iter) *% 0x9e3779b97f4a7c15);
                const rnd = prng.random();
                const len = 1 + rnd.uintLessThan(usize, text.len);
                for (text[0..len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
                for ([_]bool{ false, true }) |nest| {
                    try viewInPieces(Bytes, w_gpa, &whole, text[0..len], nest, null);
                    try viewInPieces(Runs, w_gpa, &pieces, text[0..len], nest, rnd);
                    try testing.expectEqualSlices(ViewByte, whole.items, pieces.items);
                    // Each byte names text no longer than the bound, in order: the bytes of one escape
                    // name the same text, and the next byte starts where they end.
                    for (whole.items, 0..) |v, i| {
                        if (!(v.to > v.from and v.to - v.from <= unescape.Unescaper.text_per_byte)) {
                            std.debug.print("  span {d}..{d} of {any}\n", .{ v.from, v.to, text[0..len] });
                            return error.SpanTooLong;
                        }
                        if (i > 0) {
                            const p = whole.items[i - 1];
                            try testing.expect((v.from == p.from and v.to == p.to) or v.from >= p.to);
                        }
                    }
                    runs += 1;
                }
            }
            ctx.shard_runs[worker_idx] = runs;
        }
    };
    try parallel.parallelWorkers(workers_max, total_iters, Ctx{ .shard_runs = &shard_runs }, Runner.run);
    var total_runs: usize = 0;
    for (shard_runs) |r| total_runs += r;
    try testing.expectEqual(@as(usize, 40_000), total_runs);
}

const Writer = enum { url_symbols, url_all, json_php, json_net, json_u, html_hex, html_dec, html_named, html_zeros };

fn write(alloc: std.mem.Allocator, w: Writer, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (s) |c| {
        const sym = !std.ascii.isAlphanumeric(c);
        switch (w) {
            .url_symbols => if (sym) try out.print(alloc, "%{X:0>2}", .{c}) else try out.append(alloc, c),
            .url_all => try out.print(alloc, "%{x:0>2}", .{c}),
            .json_php => if (c == '/' or c == '\\' or c == '"') try out.print(alloc, "\\{c}", .{c}) else try out.append(alloc, c),
            .json_net => if (c == '+' or c == '&' or c == '<' or c == '>' or c == '%' or c == '#') try out.print(alloc, "\\u{X:0>4}", .{c}) else if (c == '\\' or c == '"') try out.print(alloc, "\\{c}", .{c}) else try out.append(alloc, c),
            .json_u => if (sym) try out.print(alloc, "\\u{x:0>4}", .{c}) else try out.append(alloc, c),
            .html_hex => if (sym) try out.print(alloc, "&#x{X};", .{c}) else try out.append(alloc, c),
            .html_dec => if (sym) try out.print(alloc, "&#{d};", .{c}) else try out.append(alloc, c),
            .html_named => switch (c) {
                '/' => try out.appendSlice(alloc, "&sol;"),
                '+' => try out.appendSlice(alloc, "&plus;"),
                '=' => try out.appendSlice(alloc, "&equals;"),
                '&' => try out.appendSlice(alloc, "&amp;"),
                '%' => try out.appendSlice(alloc, "&percnt;"),
                '\\' => try out.appendSlice(alloc, "&bsol;"),
                '#' => try out.appendSlice(alloc, "&num;"),
                ';' => try out.appendSlice(alloc, "&semi;"),
                else => try out.append(alloc, c),
            },
            .html_zeros => if (sym) try out.print(alloc, "&#x0000{X:0>2};", .{c}) else try out.append(alloc, c),
        }
    }
    return out.toOwnedSlice(alloc);
}

fn readerOf(w: Writer) Reader {
    return switch (w) {
        .url_symbols, .url_all => .url,
        .json_php, .json_net, .json_u => .json,
        else => .html,
    };
}

test "fuzz: a random key written by one or two random writers is unreadable after the boundary, in both modes" {
    const parallel = @import("parallel_test.zig");
    const total_iters: usize = 3_000;
    const workers_max = 16;
    const Tally = struct { tried: usize = 0, leaked: usize = 0 };
    var shard_tallies: [workers_max]Tally = @splat(.{});
    const Ctx = struct {
        tallies: *[workers_max]Tally,
    };
    const Runner = struct {
        fn run(worker_idx: usize, n_workers: usize, w_gpa: std.mem.Allocator, ctx: Ctx) anyerror!void {
            const b64 = std.base64.standard_alphabet_chars;
            var leaked: usize = 0;
            var tried: usize = 0;
            var iter: usize = worker_idx;
            while (iter < total_iters) : (iter += n_workers) {
                var prng = std.Random.DefaultPrng.init(20261203 +% @as(u64, iter) *% 0x9e3779b97f4a7c15);
                const rnd = prng.random();
                // A key of 24 to 64 base64 characters with a symbol at most 11 characters apart.
                var key: [64]u8 = undefined;
                const len = 24 + rnd.uintLessThan(usize, 41);
                for (key[0..len], 0..) |*c, i| c.* = if (i % (4 + rnd.uintLessThan(usize, 8)) == 3) "/+="[rnd.uintLessThan(usize, 3)] else b64[rnd.uintLessThan(usize, 62)];
                const k = key[0..len];
                const n_writers = 1 + rnd.uintLessThan(usize, 2);
                var chain: [2]Writer = undefined;
                for (chain[0..n_writers]) |*w| w.* = @fromBackingInt(@intCast(rnd.uintLessThan(usize, std.enums.values(Writer).len)));
                var text = try w_gpa.dupe(u8, k);
                defer w_gpa.free(text);
                for (chain[0..n_writers]) |w| {
                    const next = try write(w_gpa, w, text);
                    w_gpa.free(text);
                    text = next;
                }
                const doc = try std.fmt.allocPrint(w_gpa, "{{\"a\":1,\"x\":\"{s}\",\"z\":\"tail text\"}}\n", .{text});
                defer w_gpa.free(doc);
                var readers: [2]Reader = undefined;
                for (0..n_writers) |i| readers[i] = readerOf(chain[n_writers - 1 - i]);
                inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
                    const mask = try w_gpa.alloc(u8, len);
                    defer w_gpa.free(mask);
                    @memset(mask, '#');
                    var set = try match.Set.init(w_gpa, &.{.{ .value = k, .mask = mask }}, .{ .mode = mode });
                    defer set.deinit(w_gpa);
                    const plain = try programReadsWith(w_gpa, doc, readers[0..n_writers]);
                    defer w_gpa.free(plain);
                    if (std.mem.find(u8, plain, k) != null) {
                        tried += 1;
                        const got = try throughStreamWith(w_gpa, &set, doc, rnd);
                        defer w_gpa.free(got);
                        const held = try throughHeldWith(w_gpa, &set, doc);
                        defer w_gpa.free(held);
                        for ([_][]const u8{ got, held }) |out| {
                            const read = try programReadsWith(w_gpa, out, readers[0..n_writers]);
                            defer w_gpa.free(read);
                            const found = switch (mode) {
                                .whole => std.mem.find(u8, read, k) != null,
                                .runs => firstRun(read, k, 12) != null,
                            };
                            if (found) {
                                leaked += 1;
                                if (leaked <= 5) std.debug.print("  {t} {any}: {s}\n", .{ mode, chain[0..n_writers], doc });
                            }
                        }
                    }
                }
            }
            ctx.tallies[worker_idx] = .{ .tried = tried, .leaked = leaked };
        }
    };
    try parallel.parallelWorkers(workers_max, total_iters, Ctx{ .tallies = &shard_tallies }, Runner.run);
    var tried: usize = 0;
    var leaked: usize = 0;
    for (shard_tallies) |t| {
        tried += t.tried;
        leaked += t.leaked;
    }
    std.debug.print("  {d} keys a reader reads back, {d} of {d} outputs still readable\n", .{ tried, leaked, 2 * tried });
    try testing.expect(tried > 5_000);
    try testing.expectEqual(@as(usize, 0), leaked);
}

// --- Names that are addresses in another notation --------------------------------------------------

test "held: a name in another notation of an address is checked as the address the boundary connects to" {
    const dns = proto.dns;
    // The boundary looks a name up with its own resolver, checks that address and connects to it
    // (Wave 3D's patch 7). Each of these is, in some notation, an address on this Mac, a private
    // network or the cloud's metadata: none is ever looked up, so none is an address to connect
    // to. The upstream is one nothing answers on: no name here may reach it.
    const names = [_][]const u8{ "127.1", "2130706433", "0x7f.1", "0x7f000001", "2852039166", "0251.0376.0251.0376", "0177.0.0.1", "10.1", "0.0.0.0", "0" };
    const up: dns.Upstream = .{ .address = proto.net.Address.loopback(1), .dial = .{ .test_unchecked = true }, .timeout_ms = 100, .tries = 1 };
    for (names) |name| {
        switch (dns.resolveHost(up, name, 443)) {
            .found => return error.TestUnexpectedResult,
            .not_found, .refused, .no_answer, .not_dialed => {},
        }
    }
}
