//! The fork's scrub and private keys written on one line (`scrub_pem.zig`).

const std = @import("std");
const io_mod = @import("io.zig");
const image = @import("image.zig");
const scrub = @import("scrub.zig");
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

test "a private key on one line that a page of a database cuts goes whole, or refuses the fork" {
    var lines: [64][64]u8 = undefined;
    const body = makeBody(26, 8, &lines);
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll("{\"private_key\":\"-----BEGIN PRIVATE KEY-----\\n");
    for (body, 0..) |line, l| {
        // The number of the next page, which comes next on the disk.
        if (l == 9) try w.print("{s}\x00\x00\x01\x37{s}\\n", .{ line[0..20], line[20..] }) else try w.print("{s}\\n", .{line});
    }
    try w.writeAll("-----END PRIVATE KEY-----\\n\"}");
    const out = try scrubbed(text.written());
    defer gpa.free(out);
    try expectGone(body, out);
    // The rest is on a page that is elsewhere.
    text.clearRetainingCapacity();
    try w.print("{{\"private_key\":\"-----BEGIN PRIVATE KEY-----\\n{s}\\n{s}\x00\x00\x01\x37\x81\x04\x9a\x02 another row of words", .{ body[0], body[1][0..20] });
    try testing.expectError(error.Pem, scrubbed(text.written()));
}

test "a header of a private key with no key after it is left as it is" {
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
    };
    for (texts) |text| {
        const out = try scrubbed(text);
        defer gpa.free(out);
        try testing.expectEqualStrings(text, out);
    }
}
