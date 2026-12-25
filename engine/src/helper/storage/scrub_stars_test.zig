//! What stands in a fork where a secret stood (`scrub_tokens.star`, `scrub_pem.wipe`), and which
//! bytes are no secret though they read like the start of one: over a whole disk, as a program that
//! reads its own files in the fork meets it.

const std = @import("std");
const io_mod = @import("io.zig");
const image = @import("image.zig");
const scrub = @import("scrub.zig");
const testing = std.testing;
const gpa = testing.allocator;
const block_size = @import("ext4.zig").block_size;
const sqlite = @import("scrub_pem_test.zig").sqlite;
const fork = @import("scrub_sqlite_test.zig").fork;
const prefixes = scrub.login_token_prefixes;

const a36 = "0123456789abcdefghijABCDEFGHIJ012345";
const a59 = a36 ++ "0123456789abcdefghijABC";

/// A key of each known program, made up, in the form that program gives, and its public start.
const keys = [_][2][]const u8{
    .{ "ghp_", a36 },
    .{ "gho_", a36 },
    .{ "ghu_", a36 },
    .{ "ghs_", a36 },
    .{ "ghr_", a36 },
    .{ "github_pat_", "11ABCDEFG0123456789abc_" ++ a59 },
    .{ "glpat-", "abcDEF0123456789-_xy" },
    .{ "sk-ant-", "api03-" ++ a36 ++ "-_" ++ a59 },
    .{ "sk-ant-", "oat01-" ++ a36 ++ "-_" ++ a59 },
    .{ "sk-proj-", "0123456789abcdefghij" ++ "T3Blbk" ++ "FJ0123456789abcdefghij" },
    .{ "sk-svcacct-", a59 ++ "T3Blbk" ++ "FJ" ++ a59 },
    .{ "sk-admin-", a59 ++ "T3Blbk" ++ "FJ" ++ a59 },
    .{ "xoxb-", "012345678901-0123456789012-abcdefghijABCDEFGHIJ0123" },
    .{ "xoxp-", "0123456789-abcdefghijABCDEFGHIJ" },
    .{ "ya29.", "a0" ++ a59 },
};

/// File `text` in a fork's disk, and that a second scrub of the disk changes nothing.
fn forked(text: []const u8) ![]u8 {
    const blocks = 64;
    const disk = try gpa.alloc(u8, blocks * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    try testing.expect(text.len <= block_size);
    try image.makeFile(disk, 26, 30, image.root_block, "file", text);
    std.mem.writeInt(u32, image.inodeBytes(disk, 26)[4..8], @intCast(text.len), .little);
    var sim = io_mod.SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    try scrub.scrub(gpa, s, h, &prefixes);
    const once = try gpa.dupe(u8, sim.contents("fork.tmp") orelse return error.TestUnexpectedResult);
    defer gpa.free(once);
    try scrub.scrub(gpa, s, h, &prefixes);
    try testing.expectEqualSlices(u8, once, sim.contents("fork.tmp") orelse return error.TestUnexpectedResult);
    try testing.expect(!scrub.holdsToken(once, &prefixes));
    return gpa.dupe(u8, once[30 * block_size ..][0..text.len]);
}

test "a word that ends like a key's start is left as it is, in a source file as in Git's index" {
    const texts = [_][]const u8{
        "import { List } from \"./task-admin-list\";\n",
        "import \"./TaskAdmin\"; // task-admin-List2Panel.tsx, was task-admin-list.tsx\n",
        "disk-proj-dir\nmask-ant-run\nflask-admin-1.6.1\nrisk-svcacct-table\nask-ant-colony-optimization\n",
        "cp build/disk-proj-da39a3ee5e6b4b0d3255bfef95601890afd80709.img .\n",
        "highs_and_lows.txt walkthroughs_da39a3ee5e6b4b0d3255bfef95601890afd80709.html raghu_2.png maya29.scene\n",
        "locale/sk-admin-list.json: \"sk-admin-panel\"\n",
    };
    for (texts) |text| {
        const out = try forked(text);
        defer gpa.free(out);
        try testing.expectEqualStrings(text, out);
    }
    // Git's index: its paths lie under a SHA-1 of the whole file, without which Git does no more.
    var index: std.ArrayList(u8) = .empty;
    defer index.deinit(gpa);
    const paths = [_][]const u8{ "disk-proj-dir/a.c", "mask-ant-run", "src/task-admin-list.tsx", "task-admin-list" };
    try index.appendSlice(gpa, "DIRC\x00\x00\x00\x02\x00\x00\x00\x04");
    for (paths, 0..) |path, i| {
        const from = index.items.len;
        try index.appendNTimes(gpa, @intCast(i), 40);
        try index.appendNTimes(gpa, 0xA7, 20);
        try index.appendSlice(gpa, &.{ 0, @intCast(path.len) });
        try index.appendSlice(gpa, path);
        try index.appendNTimes(gpa, 0, 8 - (index.items.len - from) % 8);
    }
    var sum: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(index.items, &sum, .{});
    try index.appendSlice(gpa, &sum);
    const out = try forked(index.items);
    defer gpa.free(out);
    try testing.expectEqualSlices(u8, index.items, out);
}

test "a whole key goes wherever it stands: only its public start is left, and a star for each other byte" {
    const places = [_][2][]const u8{
        .{ "", "" },
        .{ "TOKEN=", "\n" },
        .{ "[github]\n\ttoken = ", "\n[user]\n" },
        .{ "{\"api_key\": \"", "\"}" },
        // What ends right before it is an escape and no word, or a byte that says how long it is.
        .{ "{\"text\":\"first\\n", "\\nlast\"}" },
        .{ "https://x.example/?t%3D", "&u=1" },
        .{ "\x1b[0m", "\x1b[m" },
        .{ "\x01\x02\x0al", "\x12\x04" },
        // Two texts that a program put one behind the other.
        .{ "thetoken", " " },
        // A name as long as a random text, and a random one that is short.
        .{ "the-long-name-of-the-setting-that-holds-the-", " " },
        .{ "V1StGXR8_Z5jdHi6B-myT", " " },
    };
    for (keys) |key| for (places) |place| {
        const text = try std.mem.concat(gpa, u8, &.{ place[0], key[0], key[1], place[1] });
        defer gpa.free(text);
        const want = try gpa.dupe(u8, text);
        defer gpa.free(want);
        @memset(want[place[0].len + key[0].len ..][0..key[1].len], '*');
        const out = try forked(text);
        defer gpa.free(out);
        try testing.expectEqualStrings(want, out);
    };
}

test "a long random text that reads like a key's start by chance stays whole, and a key between two texts goes" {
    // Of GitHub's form, and whether the last six characters are the sum of the others: an app's token has none.
    const long = "0123456789abcdefghijABCDEFGHIJ";
    const summed = long ++ "3mpb" ++ "CX";
    // A sum is of six characters, also a small one.
    const zero = long[0..29] ++ "10AE" ++ "sT3";
    const refresh = long ++ long ++ "01234567891C" ++ "PI01";
    const github = [_]struct { []const u8, []const u8, bool }{
        .{ "ghp_", summed, true },
        .{ "gho_", zero, true },
        .{ "ghu_", summed, true },
        .{ "ghs_", summed, true },
        .{ "ghs_", "1234567_eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9", false },
        .{ "ghr_", refresh, true },
    };
    var prng = std.Random.DefaultPrng.init(41);
    for (github) |key| {
        // What Codex keeps of an answer is encrypted, in base64url: OpenAI refuses it when a character is another. With
        // less of such a text on one side of it, a prefix may start a key that something cut, between two ids of a row.
        var random: [3000]u8 = undefined;
        for (&random) |*c| c.* = std.base64.url_safe_alphabet_chars[prng.random().int(u6)];
        // No letter right before the prefix, which with words behind it would make it a part of a word.
        random[1499] = '-';
        // Of a key's characters, with no sum at the end.
        var like: [76]u8 = undefined;
        for (&like) |*c| c.* = std.base64.url_safe_alphabet_chars[prng.random().uintLessThan(u6, 62)];
        const whole: usize = if (std.mem.eql(u8, key[0], "ghr_")) 76 else 36;
        const words = "the-long-name-of-a-branch-that-says-what-it-is-for-and-who-asked-for-it-and-when-" ++
            "it-is-to-be-merged-into-the-next-one-that-is-cut-at-the-end-of-the-month";
        // With letters and digits alone behind the prefix, a key could lack no more than its sum, which can be worked
        // out: then more is asked for on each side, for a row may hold several ids.
        for ([_]usize{ 400, 128 }) |room| for ([_]struct { []const u8, []const u8, bool }{
            .{ random[0..1500], random[1600..], true },
            .{ random[0..room], random[1600..][0..room], true },
            .{ random[0 .. room - 1], random[1600..], false },
            .{ random[0..1500], random[1600..][0 .. room - 1], false },
            .{ words, random[1600..], false },
            .{ random[0..1500], words, false },
        }, 0..) |place, n| {
            @memset(like[whole - 7 ..][0..2], 'a');
            like[if (room == 128) whole - 7 else whole - 6] = '-';
            const text = try std.mem.concat(gpa, u8, &.{ "{\"encrypted_content\":\"", place[0], key[0], like[0..whole], place[1], "\"}\n" });
            defer gpa.free(text);
            const out = try forked(text);
            defer gpa.free(out);
            errdefer std.debug.print("{s} in place {d} of {d}\n", .{ key[0], n, room });
            if (place[2]) try testing.expectEqualStrings(text, out) else try testing.expect(std.mem.indexOf(u8, out, like[0..8]) == null);
        };

        // A key goes from between two such texts, and one with a sum leaves them whole.
        {
            const text = try std.mem.concat(gpa, u8, &.{ random[0..1500], key[0], key[1], random[1600..] });
            defer gpa.free(text);
            const out = try forked(text);
            defer gpa.free(out);
            const at = 1500 + key[0].len;
            try testing.expectEqualStrings(text[0..at], out[0..at]);
            try testing.expectEqual(null, std.mem.indexOfNone(u8, out[at..][0..key[1].len], "*"));
            if (key[2]) try testing.expectEqualStrings(text[at + key[1].len ..], out[at + key[1].len ..]);
        }

        // Three columns of a row, as PostgreSQL writes them: the byte before each says its length, and may be a letter
        // or a digit. The key is whole, then cut. One that ends with its sum is told from the column behind it.
        for ([_]usize{ key[1].len, key[1].len - 6 }) |len| {
            const row = try std.mem.concat(gpa, u8, &.{ random[0..43], "S", key[0], key[1][0..len], "3claude-opus-4-5 on the desk" });
            defer gpa.free(row);
            const out = try forked(row);
            defer gpa.free(out);
            const at = 44 + key[0].len;
            try testing.expectEqualStrings(row[0..at], out[0..at]);
            try testing.expectEqual(null, std.mem.indexOfNone(u8, out[at..][0..len], "*"));
            if (key[2] and len == key[1].len) try testing.expectEqualStrings(row[at + len ..], out[at + len ..]);
        }
    }
    // Two keys side by side, as a table of logins keeps them. A cut one goes with the whole one before it.
    const pairs = [_][2][]const u8{
        .{ "\xA3ghr_" ++ refresh ++ "Sghu_" ++ summed ++ "9laptop", "\xA3ghr_" ++ stars(refresh.len) ++ "Sghu_" ++ stars(summed.len) ++ "9laptop" },
        .{ "Sghu_" ++ summed ++ "Sghr_" ++ refresh ++ "9laptop", "Sghu_" ++ stars(summed.len) ++ "Sghr_" ++ stars(refresh.len) ++ "9laptop" },
        .{ "Sghu_" ++ summed ++ "9highs_and_lows", "Sghu_" ++ stars(summed.len) ++ "9highs_and_lows" },
        .{ "\xA3ghr_" ++ refresh ++ "ghu_" ++ summed[0..12] ++ "\x00", "\xA3ghr_" ++ stars(refresh.len + 16) ++ "\x00" },
    };
    for (pairs) |pair| {
        const out = try forked(pair[0]);
        defer gpa.free(out);
        try testing.expectEqualStrings(pair[1], out);
    }
}

fn stars(comptime n: usize) *const [n]u8 {
    return &@as([n]u8, @splat('*'));
}

test "a key of a kind with a common start is broken also where a line or an escape cuts it" {
    const start = "aB3xK9mQ2vL7";
    // Each with what a program would need of it to have the key back.
    const texts = [_][2][]const u8{
        .{ "  key: sk-ant-api03-" ++ start ++ a36 ++ "\n    " ++ a36, start },
        .{ "{\"line\":\"key\\nsk-proj-" ++ start ++ "\\u0074\"}", start },
        .{ "const k = \"sk-admin-\" + \"" ++ start ++ "\";", "sk-admin-" },
        .{ "const k = \"sk-ant-api\" + \"03-" ++ start ++ "\";", "sk-ant-" },
        .{ "thekeysk-ant-oat01-aB3x\\\n" ++ start, "aB3x\\" },
        .{ "thekeysk-proj-" ++ start ++ "tZ8wY1nC6bV\\\n" ++ a36, start },
    };
    for (texts) |text| {
        const out = try forked(text[0]);
        defer gpa.free(out);
        errdefer std.debug.print("{s}\n{s}\n", .{ text[0], out });
        try testing.expectEqual(null, std.mem.indexOf(u8, out, text[1]));
    }
}

test "a JSON file with a token or a private key in it is JSON in the fork, and the rest of it is the same" {
    const line = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj";
    const pem = "-----BEGIN " ++ "PRIVATE KEY-----\\n" ++ line ++ "\\n" ++ line ++ "\\nMzEfYyjiWA4R\\n-----END " ++ "PRIVATE KEY-----\\n";
    const text = "{\"role\":\"user\",\"text\":\"ghp_" ++ a36 ++ " what is this\",\"split\":\"ghp_01\\u0030" ++ a36 ++ "\"," ++
        "\"env\":{\"ANTHROPIC_API_KEY\":\"sk-ant-api03-" ++ a36 ++ "-_" ++ a59 ++ "\"},\"private_key\":\"" ++ pem ++ "\",\"n\":[1,2]}";
    const out = try forked(text);
    defer gpa.free(out);
    const Message = struct { role: []const u8, text: []const u8, split: []const u8, env: struct { ANTHROPIC_API_KEY: []const u8 }, private_key: []const u8, n: [2]u8 };
    const parsed = std.json.parseFromSlice(Message, gpa, out, .{}) catch |err| {
        std.debug.print("{t}: {s}\n", .{ err, out });
        return err;
    };
    defer parsed.deinit();
    const m = parsed.value;
    try testing.expectEqualStrings("ghp_" ++ @as([a36.len]u8, @splat('*')) ++ " what is this", m.text);
    try testing.expectEqualStrings("sk-ant-" ++ @as([6 + a36.len + 2 + a59.len]u8, @splat('*')), m.env.ANTHROPIC_API_KEY);
    // A token that a text splits is no more one: its start went too.
    try testing.expectEqualStrings("******0" ++ a36, m.split);
    try testing.expectEqualStrings("user", m.role);
    try testing.expectEqual([2]u8{ 1, 2 }, m.n);
    try testing.expectEqual(null, std.mem.indexOf(u8, out, line[0..8]));
    try testing.expectEqual(null, std.mem.indexOf(u8, out, "MzEfYyji"));
    try testing.expectEqual(null, std.mem.indexOfScalar(u8, out, 0));
}

test "SQLite finds a database sound when a title in an index started with a token or a key, and deletes that row" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var sql: std.Io.Writer.Allocating = .init(gpa);
    defer sql.deinit();
    const w = &sql.writer;
    const pem = "-----BEGIN " ++ "PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj\nMzEfYyjiWA4R\n-----END " ++ "PRIVATE KEY-----\n";
    // Pages so small that some titles run over several, in the table and in its index at other places.
    try w.writeAll("pragma page_size=512; begin;\n");
    for (0..keys.len + 1) |t| {
        try w.print("create table chats_{d}(id integer primary key, title text, body text); create index titles_{d} on chats_{d}(title);\n", .{ t, t, t });
        for (1..61) |id| {
            // Words from `A` to `z`, so titles stand on both sides of the token's place.
            try w.print("insert into chats_{d} values({d}, '{c}{s}', '", .{ t, id, @as(u8, @intCast(if (id <= 26) 'A' + id - 1 else 'a' + (id - 27) % 26)), "said of the server"[0 .. id % 18] });
            try w.splatByteAll('w', id * 23);
            try w.writeAll("');\n");
        }
        for ([_]usize{ 0, 90, 400, 1100 }, 61..) |room, id| {
            // One key in each table, in the chat and in its copies.
            if (t < keys.len) try w.print("insert into chats_{d} values({d}, '{s}{s} what is this ", .{ t, id, keys[t][0], keys[t][1] }) else try w.print("insert into chats_{d} values({d}, '{s} what is this ", .{ t, id, pem });
            try w.splatByteAll('w', room);
            try w.writeAll("', '');\n");
        }
    }
    try w.writeAll("commit;\n");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "make.sql", .data = sql.written() });
    gpa.free(try sqlite(tmp.dir, "chats.db", ".read make.sql"));
    const file = try tmp.dir.readFileAlloc(testing.io, "chats.db", gpa, .unlimited);
    defer gpa.free(file);
    try testing.expect(try fork(file) > 0);
    for (keys) |key| try testing.expectEqual(null, std.mem.indexOf(u8, file, key[1][key[1].len - 12 ..]));
    try testing.expectEqual(null, std.mem.indexOf(u8, file, "MIIEvQIB"));
    try testing.expectEqual(0, try fork(file));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "chats.db", .data = file });

    var check: std.Io.Writer.Allocating = .init(gpa);
    defer check.deinit();
    try check.writer.writeAll("pragma integrity_check;");
    for (0..keys.len + 1) |t| try check.writer.print("select count(*) from chats_{d} where title like '%****% what is this %'; delete from chats_{d} where id > 60; select count(*) from chats_{d} indexed by titles_{d} where title > '';", .{ t, t, t, t });
    try check.writer.writeAll("pragma integrity_check;");
    const said = try sqlite(tmp.dir, "chats.db", check.written());
    defer gpa.free(said);
    try testing.expectEqualStrings("ok\n" ++ @as([(keys.len + 1) * 5]u8, @bitCast(@as([keys.len + 1][5]u8, @splat("4\n60\n".*)))) ++ "ok\n", said);
}
