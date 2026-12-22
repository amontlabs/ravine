//! The fork's scrub and private keys, in whatever a program wrote them (`scrub_pem.zig`).

const std = @import("std");
const io_mod = @import("io.zig");
const image = @import("image.zig");
const scrub = @import("scrub.zig");
const files = @import("scrub_files.zig");
const testing = std.testing;
const gpa = testing.allocator;
const block_size = image.block_size;

const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// The bytes of a file of `content` scrubbed on a simulated machine, which the caller frees.
fn scrubbed(content: []const u8) ![]u8 {
    var sim = io_mod.SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const blocks = content.len / block_size + 1;
    const d = try gpa.alloc(u8, (blocks + 60) * block_size);
    defer gpa.free(d);
    try image.format(d, true);
    image.writeInode(d, 26, 0x8180, content.len, 1, 30, @intCast(blocks), 1);
    image.setInodeUsed(d, 26, true);
    for (0..blocks) |b| image.setBlockUsed(d, 30 + b, true);
    try image.addEntry(d, image.root_block, 26, "a.json", 1);
    @memcpy(d[30 * block_size ..][0..content.len], content);
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, d, 0);
    try scrub.scrub(gpa, s, h, &scrub.login_token_prefixes);
    const out = sim.contents("fork.tmp") orelse return error.TestUnexpectedResult;
    return gpa.dupe(u8, out[30 * block_size ..][0..content.len]);
}

/// The body of a made-up key: `lines` lines of base64, the last of `last` characters.
fn makeBody(lines: usize, last: usize, out: *[64][64]u8) [][]const u8 {
    const S = struct {
        var parts: [64][]const u8 = undefined;
    };
    var prng = std.Random.DefaultPrng.init(lines * 100 + last);
    for (0..lines) |l| {
        for (&out[l]) |*c| c.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        S.parts[l] = out[l][0..if (l + 1 == lines) last else 64];
    }
    @memcpy(out[0][0..24], "MIIEvQIBADANBgkqhkiG9w0B");
    return S.parts[0..lines];
}

/// That nothing of a line of `body` as long as a word is in `out`.
fn expectGone(body: []const []const u8, out: []const u8) !void {
    for (body) |line| {
        var at: usize = 0;
        while (at + 8 <= line.len) : (at += 4) try testing.expect(std.mem.indexOf(u8, out, line[at..][0..8]) == null);
    }
    try testing.expect(std.mem.indexOf(u8, out, "PRIVATE KEY") == null);
}

test "a private key with its line ends escaped, turned to spaces or gone is erased to its end line" {
    const labels = [_][]const u8{ "", "RSA ", "EC ", "DSA ", "OPENSSH ", "ENCRYPTED " };
    // Real ends too: a key keeps going as it did.
    const ends = [_][]const u8{ "\\n", "\\r\\n", "\\\\n", "\\\\r\\\\n", "\\\\\\\\n", "\\u000a", "\\\n", "%0A", "&#10;", "\r", " ", "", "\n", "\r\n", "\\n\" +\n    \"" };
    const sizes = [_][2]usize{ .{ 1, 64 }, .{ 3, 36 }, .{ 26, 8 }, .{ 50, 64 } };
    var lines: [64][64]u8 = undefined;
    for (labels) |label| for (ends) |end| for (sizes) |size| {
        const body = makeBody(size[0], size[1], &lines);
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        const w = &text.writer;
        // A service account's file; the key starts near the end of a block.
        try w.splatByteAll(' ', 3900);
        try w.print("{{\"type\": \"service_account\", \"private_key\": \"-----BEGIN {s}PRIVATE KEY-----{s}", .{ label, end });
        for (body) |line| try w.print("{s}{s}", .{ line, end });
        try w.print("-----END {s}PRIVATE KEY-----{s}\", \"client_email\": \"keep@example.org\"}}", .{ label, end });
        const out = try scrubbed(text.written());
        defer gpa.free(out);
        errdefer std.debug.print("label '{s}', end '{s}', {d} lines\n", .{ label, end, size[0] });
        try expectGone(body, out);
        try testing.expect(std.mem.indexOf(u8, out, "\"service_account\", \"private_key\": \"\x00") != null);
        try testing.expect(std.mem.endsWith(u8, out, "\", \"client_email\": \"keep@example.org\"}"));
    };
}

test "a private key on one line with a password's lines, escaped slashes, or cut by its writer goes, and the text after it stays" {
    var lines: [64][64]u8 = undefined;
    const body = makeBody(6, 40, &lines);
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll("KEY=\"-----BEGIN RSA PRIVATE KEY-----\\nProc-Type: 4,ENCRYPTED\\nDEK-Info: AES-128-CBC,00FF11\\n\\n");
    for (body) |line| try w.print("{s}\\n", .{line});
    try w.writeAll("-----END RSA PRIVATE KEY-----\"\nNEXT=kept one\n");
    // As PHP writes JSON.
    try w.writeAll("{\"key\":\"-----BEGIN PRIVATE KEY-----\\n");
    for (body) |line| for (line, 0..) |c, i| {
        if (c == '/') try w.writeByte('\\');
        try w.writeByte(c);
        if (i + 1 == line.len) try w.writeAll("\\n");
    };
    try w.writeAll("-----END PRIVATE KEY-----\\n\"}\nkept two\n");
    // A program that keeps the first characters of a long output, twice.
    try w.print("{{\"out\":\"-----BEGIN PRIVATE KEY-----\\n{s}\\n{s}\",\"more\":\"kept three\"}}\n", .{ body[0], body[1][0..30] });
    try w.print("{{\"out\":\"-----BEGIN PRIVATE KEY-----\\n{s}\\n{s}... [cut]\\nkept four\"}}\n", .{ body[2], body[3][0..30] });
    try w.print("{{\"out\":\"-----BEGIN PRIVATE KEY-----\\n{s}\\n{s}\u{2026} kept five\"}}\n", .{ body[4], body[5][0..30] });
    const out = try scrubbed(text.written());
    defer gpa.free(out);
    try expectGone(body, out);
    for ([_][]const u8{ "NEXT=kept one", "\"}\nkept two\n", "\",\"more\":\"kept three\"}", "... [cut]\\nkept four\"}", "\u{2026} kept five\"}" }) |kept| {
        errdefer std.debug.print("gone: {s}\n", .{kept});
        try testing.expect(std.mem.indexOf(u8, out, kept) != null);
    }
}

/// A text with a key in it, and the same text with zeros in place of the key.
const Text = struct {
    has: std.Io.Writer.Allocating = .init(gpa),
    want: std.Io.Writer.Allocating = .init(gpa),

    fn deinit(t: *Text) void {
        t.has.deinit();
        t.want.deinit();
    }

    fn put(t: *Text, comptime fmt: []const u8, args: anytype) !void {
        try t.has.writer.print(fmt, args);
        try t.want.writer.print(fmt, args);
    }

    /// Puts what is the key's own. A plus that a line starts with may be a mark: it stays.
    fn putKey(t: *Text, bytes: []const u8) !void {
        const from = std.mem.indexOfNone(u8, bytes, "+") orelse bytes.len;
        try t.has.writer.writeAll(bytes);
        try t.want.writer.writeAll(bytes[0..from]);
        try t.want.writer.splatByteAll(0, bytes.len - from);
    }
};

/// `bytes` as a JSON text holds them, its zeros as they are.
fn escaped(bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (bytes) |c| switch (c) {
        '\n' => try out.writer.writeAll("\\n"),
        '\t' => try out.writer.writeAll("\\t"),
        0x1B => try out.writer.writeAll("\\u001b"),
        '"', '\\' => try out.writer.print("\\{c}", .{c}),
        else => try out.writer.writeByte(c),
    };
    return out.toOwnedSlice();
}

const Mark = enum { none, number, padded, arrow, grep, grep_file, quote, removed, added, time, colour, docker, table };

fn putBefore(t: *Text, mark: Mark, n: usize) !void {
    switch (mark) {
        .none => {},
        .number => try t.put("{d}\t", .{n}),
        .padded => try t.put("{d: >6}\t", .{n}),
        .arrow => try t.put("{d: >6}\u{2192}", .{n}),
        .grep => try t.put("{d}:", .{n}),
        .grep_file => try t.put("deploy/server.pem:{d}:", .{n}),
        .quote => try t.put("> ", .{}),
        .removed => try t.put("-", .{}),
        .added => try t.put("+", .{}),
        .time => try t.put("2026-12-22T10:{d:0>2}:{d:0>2}.{d}Z ", .{ n / 60, n % 60, n * 7919 }),
        .colour => try t.put("\x1b[1;32m", .{}),
        .docker => try t.put("{{\"log\":\"", .{}),
        .table => try t.put("| {d: >4} | ", .{n}),
    }
}

fn putAfter(t: *Text, mark: Mark, n: usize, len: usize) !void {
    switch (mark) {
        .colour => try t.put("\x1b[0m", .{}),
        .docker => try t.put("\\n\",\"stream\":\"stdout\",\"time\":\"2026-12-22T10:11:12.{d}Z\"}}", .{n * 7919}),
        .table => {
            for (len..72) |_| try t.put(" ", .{});
            try t.put(" |", .{});
        },
        .none, .number, .padded, .arrow, .grep, .grep_file, .quote, .removed, .added, .time => {},
    }
    try t.put("\n", .{});
}

test "of a private key with a mark before each line, the key goes and every other byte stays" {
    var bytes: [64][64]u8 = undefined;
    const sizes = [_][2]usize{ .{ 1, 64 }, .{ 3, 36 }, .{ 5, 4 }, .{ 26, 8 }, .{ 50, 64 } };
    for (std.enums.values(Mark)) |mark| for (sizes) |size| for ([_]usize{ 1, 97 }) |first| {
        const body = makeBody(size[0], size[1], &bytes);
        var t: Text = .{};
        defer t.deinit();
        var n: usize = first;
        for ([_][]const u8{ "cat server.pem", "-----BEGIN RSA PRIVATE KEY-----" }) |line| {
            try putBefore(&t, mark, n);
            if (line[0] == '-') try t.putKey(line) else try t.put("{s}", .{line});
            try putAfter(&t, mark, n, line.len);
            n += 1;
        }
        for (body) |line| {
            try putBefore(&t, mark, n);
            try t.putKey(line);
            try putAfter(&t, mark, n, line.len);
            n += 1;
        }
        for ([_][]const u8{ "-----END RSA PRIVATE KEY-----", "keep this" }) |line| {
            try putBefore(&t, mark, n);
            if (line[0] == '-') try t.putKey(line) else try t.put("{s}", .{line});
            try putAfter(&t, mark, n, line.len);
            n += 1;
        }
        // As a file holds it, as a transcript does, and as a transcript in a transcript.
        var has = try gpa.dupe(u8, t.has.written());
        var want = try gpa.dupe(u8, t.want.written());
        defer gpa.free(has);
        defer gpa.free(want);
        for (0..3) |depth| {
            const out = try scrubbed(has);
            defer gpa.free(out);
            testing.expectEqualStrings(want, out) catch |err| {
                std.debug.print("{t}, {d} lines of which the last has {d}, from {d}, escaped {d} times\n", .{ mark, size[0], size[1], first, depth });
                return err;
            };
            const more = try escaped(has);
            gpa.free(has);
            has = more;
            const less = try escaped(want);
            gpa.free(want);
            want = less;
        }
    };
}

test "of a private key that a page of a database cuts, both ends go, and nothing that is not the key's" {
    var bytes: [64][64]u8 = undefined;
    // Keys of an RSA of 2048 bits, of an EC and of an Ed25519, in a row that runs over three pages.
    for ([_][2]usize{ .{ 26, 24 }, .{ 3, 36 }, .{ 1, 64 } }) |size| for ([_][]const u8{ "\n", "\\n", "\\n12\\t" }) |end| {
        const body = makeBody(size[0], size[1], &bytes);
        var key: std.Io.Writer.Allocating = .init(gpa);
        defer key.deinit();
        try key.writer.print("-----BEGIN PRIVATE KEY-----{s}", .{end});
        for (body) |line| try key.writer.print("{s}{s}", .{ line, end });
        try key.writer.writeAll("-----END PRIVATE KEY-----");
        const k = key.written();
        // Which of its characters are its lines, and which stand between them.
        var of_line: [2048]bool = @splat(false);
        var at = k.len;
        for (0..body.len) |l| {
            const line = body[body.len - 1 - l];
            at = std.mem.lastIndexOf(u8, k[0..at], line).?;
            @memset(of_line[at..][0..line.len], true);
        }
        const lines_from = at;
        const lines_to = std.mem.indexOf(u8, k, "-----END").?;
        var cut: usize = 1;
        while (cut < k.len) : (cut += 1) {
            var text: std.Io.Writer.Allocating = .init(gpa);
            defer text.deinit();
            const w = &text.writer;
            // A row before, of a few numbers and a word, then the row with the key: the last four
            // bytes of a leaf are the number of the page the row goes on at, which lies elsewhere,
            // and each page of the rest starts with the number of the next.
            try w.writeAll("\x0d\x00\x00\x00\x02\x81\x04\x9a\x02 a row of its own\x07{\"private_key\":\"");
            try w.writeAll(k[0..cut]);
            try w.writeAll("\x00\x00\x00\x4d");
            while (text.written().len % block_size != 0) try w.writeAll("\x03");
            // A number may read as text at its end: `\x00\x00AB`.
            for ([_][]const u8{ "\x00\x00\x00\x1b another row's page\x81\x00", "\x00\x00AB" }) |page| {
                try w.writeAll(page);
                if (page[3] == 'B') try w.print("{s}\", \"client_email\": \"keep@example.org\"}}\x81\x04 the next", .{k[cut..]});
                while (text.written().len % block_size != 0) try w.writeAll("\x03");
            }
            const has = text.written();
            const out = try gpa.dupe(u8, has);
            defer gpa.free(out);
            try testing.expect(files.scrubWindow(out, 0, out.len, &scrub.login_token_prefixes, &.{}).cut);
            errdefer std.debug.print("{d} lines, line end {any}, cut after {d} of {d}\n", .{ size[0], end, cut, k.len });
            // Where the two parts of the key lie.
            const one = std.mem.indexOf(u8, has, k[0..cut]).?;
            const two = 2 * block_size + 4;
            var left: usize = 0;
            for (has, out, 0..) |was, is, i| {
                const in_key = if (i >= one and i < one + cut) i - one else if (i >= two and i < two + k.len - cut) i - two + cut else {
                    try testing.expectEqual(was, is);
                    continue;
                };
                if (was != is) try testing.expectEqual(@as(u8, 0), is);
                if (in_key < lines_from or in_key >= lines_to) continue;
                if (!of_line[in_key]) try testing.expectEqual(was, is) else if (is != 0 and is != '+') left += 1;
            }
            // A few characters at the cut may stay: no login.
            try testing.expect(left < 40);
        }
    };
}

test "a text about private keys that holds none is left as it is" {
    const texts = [_][]const u8{
        "const pem = \"-----BEGIN PRIVATE KEY-----\\n\" + privateKeyInBase64 + \"\\n-----END PRIVATE KEY-----\";",
        "fmt.Sprintf(\"-----BEGIN RSA PRIVATE KEY-----\\n%s\\n-----END RSA PRIVATE KEY-----\", body)",
        "/-----BEGIN (RSA |EC )?PRIVATE KEY-----[\\s\\S]+?-----END/",
        "-----BEGIN PRIVATE KEY-----\\n...\\n-----END PRIVATE KEY-----",
        "\"-----BEGIN PRIVATE KEY-----\", \"-----BEGIN RSA PRIVATE KEY-----\", \"-----BEGIN EC PRIVATE KEY-----\"",
        // Texts of a Go program lie one behind another.
        "-----BEGIN RSA PRIVATE KEY-----CertificateVerifyMessageTooLongForTheServerHandshakeinvalid",
        "if (key.includes('-----BEGIN OPENSSH PRIVATE KEY-----')) return parseOpenSSHPrivateKeyFile(key);",
        "-----BEGIN PRIVATE KEY-----\\n<paste your key here>\\n-----END PRIVATE KEY-----",
        "-----BEGIN PRIVATE KEY-----\nbase64EncodedKeyOfTheServer1\n-----END PRIVATE KEY-----\n",
        "const begin = \"-----BEGIN PRIVATE KEY-----\";\n////////////////////////////////////////////////////////\n// see /Users/ana/Documents/Projects/2026/server/lib\n" ++
            "const sha = \"9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08\";\n=========================================================\n" ++
            "const key = begin + convertPkcs8PrivateKeyToBase64(k) + \"\\n-----END PRIVATE KEY-----\";\n",
        "one ends with -----END PRIVATE KEY----- and starts with -----BEGIN PRIVATE KEY----- and is of base64\n",
        "req_011CXyZabcdEFGhijKLMnopqrSTUv42\",\"text\":\"\\n-----END PRIVATE KEY-----\\n",
    };
    for (texts) |text| {
        const out = try scrubbed(text);
        defer gpa.free(out);
        try testing.expectEqualStrings(text, out);
    }
}
