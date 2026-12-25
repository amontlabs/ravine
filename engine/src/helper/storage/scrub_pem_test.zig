//! The fork's scrub and private keys, in whatever a program wrote them (`scrub_pem.zig`).

const std = @import("std");
const builtin = @import("builtin");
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
        try testing.expect(std.mem.indexOf(u8, out, "\"service_account\", \"private_key\": \"-----*") != null);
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
    // A program that keeps the first characters of a long output. Nothing shows that the part of a
    // line is no word: it stays.
    try w.print("{{\"out\":\"-----BEGIN PRIVATE KEY-----\\n{s}\\n{s}\",\"more\":\"kept three\"}}\n", .{ body[0], body[1][0..30] });
    try w.print("{{\"out\":\"-----BEGIN PRIVATE KEY-----\\n{s}\\n{s}... [cut]\\nkept four\"}}\n", .{ body[2], body[3][0..30] });
    try w.print("{{\"out\":\"-----BEGIN PRIVATE KEY-----\\n{s}\\n{s}\u{2026} kept five\"}}\n", .{ body[4], body[5][0..30] });
    const out = try scrubbed(text.written());
    defer gpa.free(out);
    try expectGone(&.{ body[0], body[2], body[4], body[1][32..], body[3][32..], body[5][32..] }, out);
    for ([_][]const []const u8{
        &.{"NEXT=kept one"},                                        &.{"\"}\nkept two\n"},
        &.{ "\\n", body[1][0..30], "\",\"more\":\"kept three\"}" }, &.{ "\\n", body[3][0..30], "... [cut]\\nkept four\"}" },
        &.{ "\\n", body[5][0..30], "\u{2026} kept five\"}" },
    }) |parts| {
        const kept = try std.mem.concat(gpa, u8, parts);
        defer gpa.free(kept);
        errdefer std.debug.print("gone: {s}\n", .{kept});
        try testing.expect(std.mem.indexOf(u8, out, kept) != null);
    }
}

/// A text with a key in it, and the same text with stars in place of the key.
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

    /// Puts what is the key's own. A plus that a line starts with may be a mark: it stays, and so do the
    /// first dashes of a header and of an end line.
    fn putKey(t: *Text, bytes: []const u8) !void {
        const from = if (std.mem.startsWith(u8, bytes, "-----")) 5 else std.mem.indexOfNone(u8, bytes, "+") orelse bytes.len;
        try t.has.writer.writeAll(bytes);
        try t.want.writer.writeAll(bytes[0..from]);
        try t.want.writer.splatByteAll('*', bytes.len - from);
    }
};

/// `bytes` as a JSON text holds them.
fn escaped(bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (bytes) |c| switch (c) {
        '\n' => try out.writer.writeAll("\\n"),
        '\t' => try out.writer.writeAll("\\t"),
        '\r' => try out.writer.writeAll("\\r"),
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
            const found = files.scrubWindow(out, 0, out.len, &scrub.login_token_prefixes, &.{});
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
                if (was != is) try testing.expectEqual('*', is);
                if (in_key < lines_from or in_key >= lines_to) continue;
                if (!of_line[in_key]) try testing.expectEqual(was, is) else if (is != '*' and is != '+') left += 1;
            }
            // One line at the cut may stay, as nothing shows where it ends, and the last and shorter
            // one when what is left before it is a digit or two.
            try testing.expect(left <= 64 + if (body.len > 1) size[1] else 0);
            // Of a key that is one line, that is all.
            if (body.len > 1 and cut > lines_from and cut < lines_to) try testing.expect(found.cut);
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

/// What `sqlite3` prints for `command` on the database `name` in `dir`, which the caller frees.
pub fn sqlite(dir: std.Io.Dir, name: []const u8, command: []const u8) ![]u8 {
    const run = std.process.run(gpa, testing.io, .{ .argv = &.{ "sqlite3", name, command }, .cwd = .{ .dir = dir } }) catch |err| switch (err) {
        // Every Mac has it.
        error.FileNotFound => return if (builtin.os.tag.isDarwin()) err else error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(run.stderr);
    errdefer gpa.free(run.stdout);
    try testing.expectEqualStrings("", run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
    return run.stdout;
}

test "a title that holds the first characters of a key loses them only, and its database is read whole" {
    const titles = [_]usize{ 40, 60, 80, 120, 200 };
    const orders = [_][]const u8{ "created_at, model", "model, created_at" };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var prng = std.Random.DefaultPrng.init(0x71713);
    const r = prng.random();
    var sql: std.Io.Writer.Allocating = .init(gpa);
    defer sql.deinit();
    var read: std.Io.Writer.Allocating = .init(gpa);
    defer read.deinit();
    const w = &sql.writer;
    try w.writeAll("pragma page_size=4096; begin;\n");
    for (0..4) |seed| for (titles) |title| for (orders, 0..) |order, o| for ([_]bool{ false, true }) |indexed| {
        var nb: [40]u8 = undefined;
        const name = try std.fmt.bufPrint(&nb, "chats_{d}_{d}_{d}_{}", .{ title, seed, o, indexed });
        // One key in each table: of two, an index would hold the titles in the order they had.
        const with_key = 1 + r.uintLessThan(usize, 40);
        try w.print("create table {s}(id integer primary key, title, {s}, body);\n", .{ name, order });
        if (indexed) try w.print("create index {s}_title on {s}(title);\n", .{ name, name });
        for (1..41) |id| {
            var bytes: [64][64]u8 = undefined;
            const body = makeBody(26, 24, &bytes);
            for (&bytes) |*line| for (line) |*c| {
                c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
            };
            // One of base64 at its start, as a row's number and its times often are.
            const created = 1798300000 + r.uintLessThan(u32, 40000);
            try w.print("insert into {s}(id, title, created_at, model, body) select {d}, substr(b, 1, {d}), {d}, 'claude-opus-5-6', b from (select '", .{ name, id, title, created });
            if (id == with_key) {
                try w.writeAll("-----BEGIN PRIVATE KEY-----\n");
                for (body) |line| try w.print("{s}\n", .{line});
                try w.writeAll("-----END PRIVATE KEY-----");
            } else try w.print("Chat {d} about the server", .{id});
            try w.writeAll("' as b);\n");
        }
        try read.writer.print("select '{s} '||id||' '||created_at||' '||model||' '||hex(title)||' '||hex(body) from {s} not indexed order by id;", .{ name, name });
        if (indexed) try read.writer.print("select '{s}_title '||id||' '||hex(title) from {s} indexed by {s}_title where title > '' or title <= '' order by title, id;", .{ name, name, name });
    };
    try w.writeAll("commit;\n");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "make.sql", .data = sql.written() });
    gpa.free(try sqlite(tmp.dir, "chats.db", ".read make.sql"));
    const was = try sqlite(tmp.dir, "chats.db", read.written());
    defer gpa.free(was);

    const file = try tmp.dir.readFileAlloc(testing.io, "chats.db", gpa, .unlimited);
    defer gpa.free(file);
    try testing.expect(files.scrubWindow(file, 0, file.len, &scrub.login_token_prefixes, &.{}).changed);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "chats.db", .data = file });

    const sound = try sqlite(tmp.dir, "chats.db", "pragma integrity_check;");
    defer gpa.free(sound);
    try testing.expectEqualStrings("ok\n", sound);
    const is = try sqlite(tmp.dir, "chats.db", read.written());
    defer gpa.free(is);
    try testing.expectEqual(was.len, is.len);
    // A character of the key differs, never a line end or another column.
    var i: usize = 0;
    while (i < was.len) {
        if (was[i] == is[i]) {
            i += 1;
            continue;
        }
        errdefer std.debug.print("was: {s}\nis:  {s}\n", .{ was[i -| 60..@min(was.len, i + 60)], is[i -| 60..@min(was.len, i + 60)] });
        // Two digits for each byte, from the end of what holds it on.
        const digits = i - (std.mem.lastIndexOfScalar(u8, was[0..i], ' ').? + 1);
        const at = i - digits % 2;
        try testing.expect(std.fmt.charToDigit(was[at], 16) catch 0 >= 2);
        try testing.expectEqualStrings("2A", is[at..][0..2]);
        i = at + 2;
    }
    // A key goes where a line of it is shown: from each body, and from the longer titles.
    var rows = std.mem.tokenizeScalar(u8, is, '\n');
    while (rows.next()) |row| {
        const long = std.mem.startsWith(u8, row, "chats_120") or std.mem.startsWith(u8, row, "chats_200");
        const begins = std.mem.count(u8, row, "2D2D2D424547494E");
        try testing.expect(begins == 0 or (begins == 1 and !long));
        try testing.expect(std.mem.indexOf(u8, row, "2D2D2D454E44") == null);
    }
}

test "a title that stops inside a line of a key loses nothing behind it when the next field reads as the line's end" {
    var bytes: [64][64]u8 = undefined;
    const body = makeBody(4, 64, &bytes);
    // The time 1798267402 in four bytes, of which the last is a line end. Then a field of base64.
    const time = "\x6b\x2f\x36\x0a";
    for (0..3) |whole| for (1..60) |part| {
        var t: Text = .{};
        defer t.deinit();
        const header = "-----BEGIN RSA PRIVATE KEY-----";
        if (whole > 0) try t.putKey(header) else try t.put("{s}", .{header});
        try t.put("\n", .{});
        for (body[0..whole]) |line| {
            try t.putKey(line);
            try t.put("\n", .{});
        }
        try t.put("{s}{s}{s}\x01", .{ body[whole][0..part], time, body[3] });
        const out = try scrubbed(t.has.written());
        defer gpa.free(out);
        errdefer std.debug.print("{d} lines and {d} characters\n", .{ whole, part });
        try testing.expectEqualStrings(t.want.written(), out);
    };
}

test "a whole key goes when the marks beside its header and its end line are not those between its lines" {
    var bytes: [64][64]u8 = undefined;
    // What follows the header, stands between the lines, and precedes the end line: a string that
    // goes on after each line, and one that is joined from its lines.
    const forms = [_][3][]const u8{
        .{ "\n", " \\\n", "\n" },
        .{ "\n", " \\\n", " \\\n" },
        .{ "\\n\" +\n  \"", "\" +\n  \"", "\\n" },
    };
    for (forms, 0..) |form, f| for ([_][2]usize{ .{ 26, 24 }, .{ 7, 44 }, .{ 2, 64 } }) |size| {
        const body = makeBody(size[0], size[1], &bytes);
        var t: Text = .{};
        defer t.deinit();
        try t.put("key = \"", .{});
        try t.putKey("-----BEGIN PRIVATE KEY-----");
        for (body, 0..) |line, l| {
            try t.put("{s}", .{form[@min(l, 1)]});
            try t.putKey(line);
        }
        try t.put("{s}", .{form[2]});
        try t.putKey("-----END PRIVATE KEY-----");
        try t.put("\"\n", .{});
        const out = try scrubbed(t.has.written());
        defer gpa.free(out);
        errdefer std.debug.print("form {d}, {d} lines\n", .{ f, size[0] });
        try testing.expectEqualStrings(t.want.written(), out);
    };
}

test "a whole key of one line goes whatever marks stand on its two sides" {
    var bytes: [64][64]u8 = undefined;
    // What precedes the header, follows it, follows the line, and follows the end line.
    const forms = [_][4][]const u8{
        // JavaScript, Python and Go, each joining strings.
        .{ "const key = \"", "\\n\" +\n  \"", "\" +\n  \"\\n", "\\n\";\n" },
        .{ "key = (\"", "\\n\" + \"", "\" + \"\\n", "\\n\")\n" },
        .{ "const key = \"", "\\n\" + `", "` + \"\\n", "\"\n" },
        .{ "key = \"", "\n", " \\\n", "\"\n" },
        .{ "key = \"", "\n", " \\\n \\\n", "\"\n" },
        .{ "", "\r\n", "\n", "\n" },
        .{ "", " # of the test server\n", "\n", "\n" },
        .{ "", "\n", " # of the test server\n", "\n" },
        .{ "{\"head\":\"", "\",\"rest\":\"", "\\n", "\\n\"}\n" },
        // A diff that takes the line out.
        .{ " ", "\n-", "\n ", "\n" },
    };
    for (forms, 0..) |form, f| {
        const body = makeBody(1, 64, &bytes);
        var t: Text = .{};
        defer t.deinit();
        try t.put("{s}", .{form[0]});
        for ([_][]const u8{ "-----BEGIN PRIVATE KEY-----", body[0], "-----END PRIVATE KEY-----" }, form[1..]) |part, mark| {
            try t.putKey(part);
            try t.put("{s}", .{mark});
        }
        var has = try gpa.dupe(u8, t.has.written());
        var want = try gpa.dupe(u8, t.want.written());
        defer gpa.free(has);
        defer gpa.free(want);
        for (0..3) |depth| {
            const out = try scrubbed(has);
            defer gpa.free(out);
            errdefer std.debug.print("form {d}, escaped {d} times\n", .{ f, depth });
            try testing.expectEqualStrings(want, out);
            const more = try escaped(has);
            gpa.free(has);
            has = more;
            const less = try escaped(want);
            gpa.free(want);
            want = less;
        }
    }
}

test "a whole key goes however a program joined or broke its lines, when no word stands beside them" {
    // What follows the header, what stands between two lines, and what follows the last.
    const forms = [_][3][]const u8{
        // JavaScript, Go, Python and a comment, each joining strings, and source code as .NET writes it in JSON.
        // Python's bytes also as one adds them with no space between.
        .{ "\\n\" +\n  \"", "\" +\n  \"", "\" +\n  \"\\n" },
        .{ "\\n\" + `", "` + `", "` + \"\\n" },
        .{ "\\n\"\n b\"", "\"\n b\"", "\"\n b\"\\n" },
        .{ "\\n\"+b\"", "\"+b\"", "\"+b\"\\n" },
        .{ "\\\\n\\\"\\n b\\\"", "\\\"\\n b\\\"", "\\\"\\n b\\\"\\\\n" },
        .{ "\\n'\n b'", "'\n b'", "'\n b'\\n" },
        .{ "\\n\" +\n// \"", "\" +\n// \"", "\" +\n// \"\\n" },
        .{ "\\n\\u0022 \\u002B \\u0022", "\\u0022 \\u002B \\u0022", "\\u0022 \\u002B \\u0022\\n" },
        // A script that adds what `openssl base64 -A` prints, which ends no line.
        .{ "\n", "\n", "" },
        .{ "\r\n", "\r\n", "\n" },
        // An editor that puts an arrow where it broke a line, in its own text and in JSON.
        .{ "\n", "\n\u{21aa} ", "\n" },
        .{ "\\n", "\\n\\u21aa ", "\\n" },
    };
    var bytes: [64][64]u8 = undefined;
    // As long as a P-256 key, and as an RSA key of 2048 bits.
    for ([_][2]usize{ .{ 3, 56 }, .{ 26, 24 } }) |size| {
        const body = try std.mem.concat(gpa, u8, makeBody(size[0], size[1], &bytes));
        defer gpa.free(body);
        // Ruby ends a line at 60.
        for (forms) |form| for ([_]usize{ body.len, 60, 72, 80, 100, 120 }) |width| {
            var t: Text = .{};
            defer t.deinit();
            try t.put("key = \"", .{});
            try t.putKey("-----BEGIN PRIVATE KEY-----");
            try t.put("{s}", .{form[0]});
            var at: usize = 0;
            while (at < body.len) : (at += width) {
                if (at > 0) try t.put("{s}", .{form[1]});
                try t.putKey(body[at..@min(at + width, body.len)]);
            }
            try t.put("{s}", .{form[2]});
            try t.putKey("-----END PRIVATE KEY-----");
            try t.put("\";\n", .{});
            const out = try scrubbed(t.has.written());
            defer gpa.free(out);
            errdefer std.debug.print("{d} characters, {d} a line, after {s}\n", .{ body.len, width, form[0] });
            try testing.expectEqualStrings(t.want.written(), out);
        };
    }
}

test "a private key joined into one line goes when the width of a screen broke it" {
    var bytes: [64][64]u8 = undefined;
    const body = try std.mem.concat(gpa, u8, makeBody(26, 24, &bytes));
    defer gpa.free(body);
    var t: Text = .{};
    defer t.deinit();
    try t.put("  key: \"", .{});
    try t.putKey("-----BEGIN PRIVATE KEY-----");
    try t.put("\\n", .{});
    try t.putKey(body[0..43]);
    var at: usize = 43;
    while (at < body.len) : (at += 80) {
        try t.put("\n", .{});
        try t.putKey(body[at..@min(at + 80, body.len)]);
    }
    try t.put("\\n", .{});
    try t.putKey("-----END PRIVATE KEY-----");
    try t.put("\"\n", .{});
    const out = try scrubbed(t.has.written());
    defer gpa.free(out);
    try testing.expectEqualStrings(t.want.written(), out);
}

// PowerShell writes a line end as a backtick and a letter, which reads as the first of each line.
test "a private key goes from a PowerShell text to its last line" {
    var bytes: [64][64]u8 = undefined;
    for ([_][2]usize{ .{ 1, 64 }, .{ 2, 64 }, .{ 3, 54 }, .{ 26, 24 } }) |size| for ([_][]const u8{ "`n", "`r`n" }) |line_end| {
        const body = makeBody(size[0], size[1], &bytes);
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try text.writer.print("$key = \"-----BEGIN PRIVATE KEY-----{s}", .{line_end});
        for (body) |line| try text.writer.print("{s}{s}", .{ line, line_end });
        try text.writer.writeAll("-----END PRIVATE KEY-----\"\n");
        const out = try scrubbed(text.written());
        defer gpa.free(out);
        errdefer std.debug.print("{d} lines, the last of {d}, {s}\n", .{ size[0], size[1], line_end });
        try expectGone(body, out);
    };
}

test "a private key goes with a last line of one character, between empty lines" {
    var bytes: [64][64]u8 = undefined;
    const body = makeBody(2, 64, &bytes)[1];
    var t: Text = .{};
    defer t.deinit();
    try t.putKey("-----BEGIN PRIVATE KEY-----");
    try t.put("\n\n", .{});
    try t.putKey(body[0..63]);
    try t.put("\n", .{});
    try t.putKey(body[63..]);
    try t.put("\n\n", .{});
    try t.putKey("-----END PRIVATE KEY-----");
    try t.put("\n", .{});
    const out = try scrubbed(t.has.written());
    defer gpa.free(out);
    try testing.expectEqualStrings(t.want.written(), out);
}

// Each line of a log says when it was written and how bad it is, and neither stays the same.
test "a whole key goes from a log whose lines start with different words" {
    const before = [_][]const u8{
        "2026-12-22T10:04:59Z INFO  deploy: ",        "2026-12-22T10:04:59Z WARN  deploy: ",
        "2026-12-22T10:05:00Z DEBUG agent[0x7f3a]: ", "2026-12-22T10:05:00Z INFO  agent[0xb21c]: ",
        "[err] ",                                     "[out] ",
    };
    var bytes: [64][64]u8 = undefined;
    for ([_][2]usize{ .{ 1, 64 }, .{ 2, 64 }, .{ 3, 64 }, .{ 5, 64 }, .{ 7, 20 }, .{ 26, 48 } }) |size| {
        const body = makeBody(size[0], size[1], &bytes);
        for (0..before.len) |first| {
            var t: Text = .{};
            defer t.deinit();
            var at = first;
            try t.put("{s}wrote the key\n{s}", .{ before[at], before[(at + 1) % before.len] });
            try t.putKey("-----BEGIN PRIVATE KEY-----");
            for (body) |line| {
                at += 1;
                try t.put("\n{s}", .{before[(at + 1) % before.len]});
                try t.putKey(line);
            }
            try t.put("\n{s}", .{before[at % before.len]});
            try t.putKey("-----END PRIVATE KEY-----");
            try t.put("\n{s}done, sha256 {s}\n", .{ before[at % before.len], "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08" });
            const out = try scrubbed(t.has.written());
            defer gpa.free(out);
            errdefer std.debug.print("{d} lines, from {d}\n", .{ size[0], first });
            try testing.expectEqualStrings(t.want.written(), out);
        }
    }
    // Checksums between a text that names the header and one that names the end line are no lines.
    const sums = "The file starts with -----BEGIN PRIVATE KEY-----.\n" ++
        "a.txt 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08\n" ++
        "photo.png 2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae\n" ++
        "It ends with -----END PRIVATE KEY-----.\n";
    const kept = try scrubbed(sums);
    defer gpa.free(kept);
    try testing.expectEqualStrings(sums, kept);
}

test "a certificate or a public key that is cut stays when a private key's end line follows" {
    var bytes: [64][64]u8 = undefined;
    const body = makeBody(12, 64, &bytes);
    var public: std.Io.Writer.Allocating = .init(gpa);
    defer public.deinit();
    for (body) |line| try public.writer.print("{s}\n", .{line});
    var prose: [12000]u8 = undefined;
    for (&prose, 0..) |*c, i| {
        const words = "The rest of the file is not shown here, and what follows is only said of it. ";
        c.* = words[i % words.len];
    }
    for ([_][]const u8{ "CERTIFICATE", "PUBLIC KEY" }) |label| {
        // A sentence that names the end line, so many bytes further on.
        for ([_]usize{ 30, 150, 400, 12000 }) |far| for ([_][]const u8{ " it ends with ", " it ends with\n" }) |last| {
            const text = try std.fmt.allocPrint(gpa, "-----BEGIN {s}-----\n{s}{s}{s}-----END PRIVATE KEY-----\nand no more\n", .{ label, public.written(), prose[0 .. far - last.len], last });
            defer gpa.free(text);
            const out = try scrubbed(text);
            defer gpa.free(out);
            errdefer std.debug.print("text of a {s}, {d} bytes\n", .{ label, far });
            try testing.expectEqualStrings(text, out);
        };
        // The end of a key that a terminal shows after it: that goes, and nothing else.
        var t: Text = .{};
        defer t.deinit();
        try t.put("$ head -12 fullchain.pem\n-----BEGIN {s}-----\n{s}$ tail -4 privkey.pem\n", .{ label, public.written() });
        for ([_][]const u8{ body[3], body[7], body[5][0..24], "-----END PRIVATE KEY-----" }) |line| {
            try t.putKey(line);
            try t.put("\n", .{});
        }
        const out = try scrubbed(t.has.written());
        defer gpa.free(out);
        errdefer std.debug.print("text of a terminal, {s}\n", .{label});
        try testing.expectEqualStrings(t.want.written(), out);
    }
}

test "a key for tests goes whole when a private key's end line ends it" {
    var bytes: [64][64]u8 = undefined;
    for ([_][2]usize{ .{ 1, 64 }, .{ 3, 36 }, .{ 26, 24 } }) |size| for ([_][]const u8{ "\n", "\\n", "\r\n" }) |end| {
        const body = makeBody(size[0], size[1], &bytes);
        var t: Text = .{};
        defer t.deinit();
        try t.put("var key = `-----BEGIN RSA TESTING KEY-----{s}", .{end});
        for (body) |line| {
            try t.putKey(line);
            try t.put("{s}", .{end});
        }
        try t.putKey("-----END RSA PRIVATE KEY-----");
        try t.put("`\n", .{});
        const out = try scrubbed(t.has.written());
        defer gpa.free(out);
        errdefer std.debug.print("text of {d} lines, line end {any}\n", .{ size[0], end });
        try testing.expectEqualStrings(t.want.written(), out);
    };
}

test "a field that one byte alone would make the end of a cut key's line stays" {
    var bytes: [64][64]u8 = undefined;
    const body = makeBody(6, 44, &bytes);
    const blob = try std.mem.concat(gpa, u8, body);
    defer gpa.free(blob);
    const header = "-----BEGIN OPENSSH PRIVATE KEY-----";
    // A key's first characters, an id of 32 that makes a line of 76 with them, and a count of 10,
    // before a number or before a text.
    for ([_][]const u8{ "\x0a\x01", "\x0aclaude-opus-5-6\x01", "\x0aClaude Opus\x01" }) |after| {
        const row = try std.mem.concat(gpa, u8, &.{ "\x07", header, "\n", blob[0..44], "0b0c6b1eaaaa4bbb8ccc1234567890ab", after });
        defer gpa.free(row);
        const out = try scrubbed(row);
        defer gpa.free(out);
        errdefer std.debug.print("text of a title, {any}\n", .{after});
        try testing.expectEqualStrings(row, out);
    }
    // A part of the next line does show where the one before it ends, whatever it starts with.
    for ([_][]const u8{ "", "+" }) |sign| {
        var title: Text = .{};
        defer title.deinit();
        try title.put("\x07", .{});
        try title.putKey(header);
        try title.put("\n", .{});
        try title.putKey(body[1]);
        try title.put("\n{s}{s}\x01", .{ sign, body[0][0..12] });
        const out = try scrubbed(title.has.written());
        defer gpa.free(out);
        errdefer std.debug.print("text of a title of two lines, '{s}'\n", .{sign});
        try testing.expectEqualStrings(title.want.written(), out);
    }
    // A note that names a header, a signature, and a count of 10 or 32.
    for ([_]usize{ 64, 70, 76 }) |wide| for ([_][2][]const u8{ .{ "", "\x20" }, .{ "\n", "\x0a" }, .{ " ", "\x20" } }) |sides| {
        const row = try std.mem.concat(gpa, u8, &.{ "\x07see ", header, sides[0], blob[0..wide], sides[1], "\x01" });
        defer gpa.free(row);
        const out = try scrubbed(row);
        defer gpa.free(out);
        errdefer std.debug.print("text of a signature of {d}, {any}\n", .{ wide, sides });
        try testing.expectEqualStrings(row, out);
    };
    // A text that ends with a key and a word, and its last characters in the next field: the word
    // and what is left of a line make one of 64.
    var t: Text = .{};
    defer t.deinit();
    try t.put("\x07", .{});
    try t.putKey(body[3]);
    try t.put("\n", .{});
    for (0..2) |field| {
        if (field == 0) try t.putKey(body[4]) else try t.put("{s}", .{body[4][6..]});
        try t.put("\n", .{});
        try t.putKey(body[5]);
        try t.put("\n", .{});
        try t.putKey("-----END PRIVATE KEY-----");
        try t.put("\nthanks", .{});
    }
    // The first line of the text starts with no mark at all.
    @memcpy(t.want.written()[1..65], body[3]);
    const out = try scrubbed(t.has.written());
    defer gpa.free(out);
    try testing.expectEqualStrings(t.want.written(), out);
}

test "a header or an end line reads no further than its own dashes" {
    var bytes: [64][64]u8 = undefined;
    const body = makeBody(4, 40, &bytes);
    // A certificate and its key on one line, joined by spaces as a shell joins them.
    var t: Text = .{};
    defer t.deinit();
    try t.put("-----BEGIN CERTIFICATE-----", .{});
    for (body) |line| try t.put(" {s}", .{line});
    try t.put(" -----END CERTIFICATE----- ", .{});
    try t.putKey("-----BEGIN PRIVATE KEY-----");
    for (body) |line| {
        try t.put(" ", .{});
        try t.putKey(line);
    }
    try t.put(" ", .{});
    try t.putKey("-----END PRIVATE KEY-----");
    try t.put(" next\n", .{});
    const out = try scrubbed(t.has.written());
    defer gpa.free(out);
    try testing.expectEqualStrings(t.want.written(), out);

    // A title that stops inside a header or an end line, a field of capitals or digits, and the text.
    for ([_][]const u8{ "-----BEGIN PRIV", "-----BEGIN PRIVATE K", "-----END PRIV" }) |title| {
        for ([_][]const u8{ "2", "DONE", "01KD3V5Z8QH4T0YB2N6R9XWMCE", "0B0C6B1E-AAAA-4BBB-8CCC-1234567890AB" }) |field| {
            var row: Text = .{};
            defer row.deinit();
            try row.put("\x07{s}{s}", .{ title, field });
            try row.putKey("-----BEGIN PRIVATE KEY-----");
            for (body) |line| {
                try row.put("\n", .{});
                try row.putKey(line);
            }
            try row.put("\n", .{});
            try row.putKey("-----END PRIVATE KEY-----");
            try row.put("\x01", .{});
            const is = try scrubbed(row.has.written());
            defer gpa.free(is);
            errdefer std.debug.print("text of {s} and {s}\n", .{ title, field });
            try testing.expectEqualStrings(row.want.written(), is);
        }
    }
}

test "base64 near a text that only names a key's lines stays" {
    var bytes: [64][64]u8 = undefined;
    const body = makeBody(40, 40, &bytes);
    const blob = try std.mem.concat(gpa, u8, body);
    defer gpa.free(blob);
    const begin = "-----BEGIN PRIVATE KEY-----";
    const end = "-----END PRIVATE KEY-----";
    const far: [200]u8 = @splat('.');
    const texts = [_][]const []const u8{
        // A public key right after a sentence, an image, a package's checksum.
        &.{ "Never paste a file that starts with -----BEGIN OPENSSH PRIVATE KEY-----\nssh-rsa ", blob[0..372], " ana@example.org\n" },
        &.{ "It starts with ", begin, "\n<img src=\"data:image/png;base64,", blob[0..2000], "\">\nand ends with ", end, "\n" },
        &.{ begin, "\n  \"integrity\": \"sha512-", blob[0..88], "\",\n", end, "\n" },
        // Three messages of a transcript, and one with its signature.
        &.{ "{\"text\":\"it starts with ", begin, "\"}\n{\"thinking\":\"\",\"signature\":\"", blob[0..560], "\"}\n{\"text\":\"and it ends with ", end, "\"}\n" },
        &.{ "{\"type\":\"thinking\",\"thinking\":\"it starts with ", begin, "\",\"signature\":\"", blob[0..560], "\"}\n" },
        // Go source, minified JavaScript, a log.
        &.{ "const begin = \"", begin, "\"\nfunc ", "TestThatTheServerReadsAPrivateKeyInPKCS8AndRefusesItInPKCS1", "(t *testing.T) {}\nconst end = \"", end, "\"\n" },
        &.{ "const a=\"", begin, "\";//# sourceMappingURL=data:application/json;base64,", blob[0..800], "\nconst b=\"", end, "\";" },
        &.{ "Authorization: Bearer ", blob[0..340], "\nthe key has no line that reads ", end, "\n" },
        // A name in source code that is mixed as base64 is.
        &.{ "const pem = \"", begin, "\\n\" + serviceAccountPrivateKeyWithoutHeadersInBase64 + \"\\n", end, "\";\n" },
        &.{ "const pem = \"", begin, "\\n\" + serviceAccountPrivateKeyWithoutHeadersInBase64 + serviceAccountPublicKeyWithoutHeadersInBase64 + \"\\n", end, "\";\n" },
        // A checksum with a word on one of its sides, or far from one of the two lines.
        &.{ begin, "\nsha512-", blob[0..88], "\n", end, "\n" },
        &.{ begin, "\n", blob[0..88], " is its checksum\n", end, "\n" },
        &.{ begin, "\n", &far, blob[0..88], "\n", end, "\n" },
        &.{ begin, "\n", blob[0..88], "\n", &far, end, "\n" },
        // Two checksums with a word between them, or far from one another.
        &.{ begin, "\n", blob[0..88], " or ", blob[88..176], "\n", end, "\n" },
        &.{ begin, "\n", blob[0..88], "\n", &far, blob[88..176], "\n", end, "\n" },
        // Words in other scripts, in a file and as JSON may write them.
        &.{ "私钥以 ", begin, " 开头。公钥：", blob[0..124], " 以 ", end, " 结尾。\n" },
        &.{ "{\"text\":\"", begin, " \\u0438 ", blob[0..124], " \\u043a ", end, "\"}\n" },
        // Two names of one length, of which a value is made in two parts.
        &.{ "const pem = \"", begin, "\\n\" + stagingServiceAccountPrivateKeyInBase64Part1 + stagingServiceAccountPrivateKeyInBase64Part2 + \"\\n", end, "\";\n" },
        // A name one character shorter than the shortest key, and longer identifiers in source code.
        &.{ "const pem = \"", begin, "\\n\" + serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS8 + \"\\n", end, "\";\n" },
        &.{ "const pem = \"", begin, "\\n\" + serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS80 + \"\\n", end, "\";\n" },
        &.{ "const pem = \"", begin, "\\n\"+serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS80+\"\\n", end, "\";\n" },
        &.{ "const pem = \"", begin, "\\n\" +\n  serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS80 +\n  \"\\n", end, "\";\n" },
        &.{ "const pem = \"", begin, "\\n\" + serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS8Format + \"\\n", end, "\";\n" },
        &.{ "const pem = \"", begin, "\\n\" + serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS8FormatForProdEnv1 + \"\\n", end, "\";\n" },
        &.{ "const pem = `", begin, "\n${serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS80}\n", end, "`;\n" },
        &.{ "const pem = `", begin, "\n${ serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS80 }\n", end, "`;\n" },
        &.{ "const pem = `", begin, "\n${serviceAccountPrivateKeyOfMyStagingClusterWithoutHeadersInPKCS8Format}\n", end, "`;\n" },
        &.{ "{b:\"", begin, "\",a:\"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=\",e:\"", end, "\"}" },
        &.{ "a = \"", begin, "\"\nb = \"", blob[0..88], "\"\nc = \"", end, "\"\n" },
        &.{ "{\"b\":\"", begin, "\",\"a\":\"", blob[0..88], "\",\"e\":\"", end, "\"}\n" },
        &.{ "{\"b\" : \"", begin, "\", \"a\" : \"", blob[0..88], "\", \"e\" : \"", end, "\"}\n" },
        &.{ "[\"b\" => \"", begin, "\", \"a\" => \"", blob[0..88], "\", \"e\" => \"", end, "\"]\n" },
        &.{ "{\\\"b\\\":\\\"", begin, "\\\",\\\"a\\\":\\\"", blob[0..88], "\\\",\\\"e\\\":\\\"", end, "\\\"}\n" },
    };
    for (texts, 0..) |parts, i| {
        const text = try std.mem.concat(gpa, u8, parts);
        defer gpa.free(text);
        const out = try scrubbed(text);
        defer gpa.free(out);
        errdefer std.debug.print("text {d}\n", .{i});
        try testing.expectEqualStrings(text, out);
    }
}

test "of a key in Docker's log that a page of a database cuts, what stands between its lines stays" {
    var bytes: [64][64]u8 = undefined;
    const body = makeBody(6, 40, &bytes);
    var t: Text = .{};
    defer t.deinit();
    for (body, 1..) |line, n| {
        try putBefore(&t, .docker, n);
        try t.putKey(line);
        try putAfter(&t, .docker, n, line.len);
    }
    try putBefore(&t, .docker, 7);
    try t.putKey("-----END PRIVATE KEY-----");
    try t.put("\\n\"}}", .{});
    // The page starts at each byte of the first two lines of the log.
    const has = t.has.written();
    const want = t.want.written();
    for (0..2 * 146) |cut| {
        const page = try std.mem.concat(gpa, u8, &.{ "\x00\x00\x00\x4d", has[cut..], "\x03\x03" });
        defer gpa.free(page);
        const out = try gpa.dupe(u8, page);
        defer gpa.free(out);
        try testing.expect(files.scrubWindow(out, 0, out.len, &scrub.login_token_prefixes, &.{}).changed);
        errdefer std.debug.print("the page starts at {d}: {s}\n", .{ cut, has[cut..][0..40] });
        for (page[4..][0 .. has.len - cut], out[4..][0 .. has.len - cut], want[cut..]) |was, is, w| {
            if (is != was) try testing.expectEqual(w, is);
        }
    }
}

test "a private key whose signs JSON writes as escapes goes whole" {
    var bytes: [64][64]u8 = undefined;
    const body = makeBody(12, 40, &bytes);
    // A line may start with a sign, and the last one ends with two.
    @memcpy(bytes[3][0..2], "+/");
    @memcpy(bytes[11][38..40], "==");
    for ([_][]const u8{ "\\u00", "\\\\u00" }) |code| for ([_]bool{ true, false }) |capital| {
        var t: Text = .{};
        defer t.deinit();
        try t.put("{{\"key\":\"", .{});
        for (0..body.len + 2) |l| {
            const line = if (l == 0) "-----BEGIN PRIVATE KEY-----" else if (l > body.len) "-----END PRIVATE KEY-----" else body[l - 1];
            const from = t.has.written().len;
            for (line) |c| switch (c) {
                '+' => try t.has.writer.print("{s}{s}", .{ code, if (capital) "2B" else "2b" }),
                '/' => try t.has.writer.print("{s}{s}", .{ code, if (capital) "2F" else "2f" }),
                '=' => try t.has.writer.print("{s}{s}", .{ code, if (capital) "3D" else "3d" }),
                else => try t.has.writer.writeByte(c),
            };
            const dashes: usize = if (line[0] == '-') 5 else 0;
            try t.want.writer.writeAll(line[0..dashes]);
            try t.want.writer.splatByteAll('*', t.has.written().len - from - dashes);
            try t.put("{s}n", .{code[0 .. code.len - 3]});
        }
        try t.put("\",\"next\":\"\\u002Bkept\\u003D\"}}", .{});
        const out = try scrubbed(t.has.written());
        defer gpa.free(out);
        try testing.expectEqualStrings(t.want.written(), out);
    };
}

test "real keys with quoted headers, shell scripts, dotenv, comments with apostrophes, and PowerShell spaces still go" {
    var bytes: [64][64]u8 = undefined;
    const body64 = makeBody(1, 64, &bytes)[0];
    var bytes2: [64][64]u8 = undefined;
    const body2 = makeBody(3, 64, &bytes2);
    const body71 = try std.mem.concat(gpa, u8, &.{ body2[0], body2[1][0..7] });
    defer gpa.free(body71);
    const body71_b = try std.mem.concat(gpa, u8, &.{ body2[1][7..], body2[2][0..14] });
    defer gpa.free(body71_b);

    const cases = [_]struct { text: []const u8, secrets: []const []const u8 }{
        .{ .text = try std.fmt.allocPrint(gpa, "+ echo '-----BEGIN PRIVATE KEY-----'\n+ echo {s}\n+ echo '-----END PRIVATE KEY-----'\n", .{body64}), .secrets = &.{body64} },
        .{ .text = try std.fmt.allocPrint(gpa, "echo \"-----BEGIN PRIVATE KEY-----\" > k\necho {s} >> k\necho \"-----END PRIVATE KEY-----\" >> k\n", .{body64}), .secrets = &.{body64} },
        .{ .text = try std.fmt.allocPrint(gpa, "K_HEAD=\"-----BEGIN PRIVATE KEY-----\"\nK_BODY={s}\nK_TAIL=\"-----END PRIVATE KEY-----\"\n", .{body64}), .secrets = &.{body64} },
        .{ .text = try std.fmt.allocPrint(gpa, "-----BEGIN PRIVATE KEY----- # of Dave's test server\n{s}\n-----END PRIVATE KEY-----\n", .{body64}), .secrets = &.{body64} },
        .{ .text = try std.fmt.allocPrint(gpa, "'-----BEGIN PRIVATE KEY-----' {s} {s} '-----END PRIVATE KEY-----'\n", .{ body71, body71_b }), .secrets = &.{ body71, body71_b } },
        .{ .text = try std.fmt.allocPrint(gpa, "$key = \"-----BEGIN PRIVATE KEY----- `n{s} `n-----END PRIVATE KEY-----\"\n", .{body64}), .secrets = &.{body64} },
    };
    defer for (cases) |c| gpa.free(c.text);
    for (cases, 0..) |c, i| {
        const out = try scrubbed(c.text);
        defer gpa.free(out);
        errdefer std.debug.print("must-erase case {d}\n", .{i});
        try expectGone(c.secrets, out);
    }
}
