//! What the browser is answered: the computer's reply read in every cut and shape, and the pages.

const std = @import("std");
const answer = @import("answer.zig");
const url = @import("url.zig");
const testing = std.testing;
const Tag = std.meta.Tag(answer.Answer);

/// Reads `reply` in pieces of `step` bytes, then its end.
fn readIn(reader: *answer.ReplyReader, reply: []const u8, step: usize) answer.Answer {
    var at: usize = 0;
    while (at < reply.len) {
        const n = @min(step, reply.len - at);
        if (reader.take(reply[at..][0..n])) |got| return got;
        at += n;
    }
    return reader.end();
}

fn expectTag(want: Tag, reply: []const u8) !void {
    for ([_]usize{ 1, 2, 3, 7, 100, 1 << 20 }) |step| {
        var reader: answer.ReplyReader = .{};
        const got = readIn(&reader, reply, step);
        if (got != want) try testing.expectEqualStrings(@tagName(want), reply[0..@min(reply.len, 200)]);
    }
}

test "a reply's status tells whether the program took the callback, however its bytes are cut" {
    for ([_][]const u8{
        "HTTP/1.1 200 OK\r\n\r\n",
        "HTTP/1.0 200 OK\r\nContent-Type: text/html\r\n\r\n<p>",
        "HTTP/1.1 200\r\n\r\n",
        "HTTP/1.1 204 \r\n\r\n",
        "HTTP/1.1 200 OK\n\nok",
        "HTTP/1.1 304 x\r\n\r\n",
        // An interim head in front of the reply's own.
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n\r\n",
        "HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\nHTTP/1.1 102 x\r\n\r\nHTTP/1.1 201 x\r\n\r\n",
    }) |reply| try expectTag(.received, reply);
    for ([_][]const u8{
        "HTTP/1.1 400 Bad Request\r\n\r\n",
        "HTTP/1.1 404\r\n\r\n",
        "HTTP/1.1 599 x\r\n\r\n",
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 500 x\r\n\r\n",
    }) |reply| try expectTag(.refused, reply);
    for ([_][]const u8{
        "",
        "\n",
        "HTTP/1.1 200",
        "HTTP/1.1 200 OK",
        "<h1>Signed in</h1>\n",
        "HTTP/2 200\r\n\r\n",
        "HTTP/1.2 200 OK\r\n\r\n",
        "HTTP/1.1  200 OK\r\n\r\n",
        "HTTP/1.1 2000 OK\r\n\r\n",
        "HTTP/1.1 +20 OK\r\n\r\n",
        "HTTP/1.1 000 OK\r\n\r\n",
        "HTTP/1.1 600 OK\r\n\r\n",
        "http/1.1 200 OK\r\n\r\n",
        " HTTP/1.1 200 OK\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\n\r\nHTTP/1.1 200 OK\r\n\r\n",
        "HTTP/1.1 100 Continue\r\n\r\n",
    }) |reply| try expectTag(.unclear, reply);
}

fn redirectTo(buf: []u8, headers: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "HTTP/1.1 302 Found\r\n{s}\r\n\r\n<script>", .{headers}) catch "";
}

test "a redirect is passed on to a public https address alone" {
    var buf: [2048]u8 = undefined;
    const public = [_][2][]const u8{
        .{ "Location: https://platform.claude.com/oauth/code/success?app=claude-code", "https://platform.claude.com/oauth/code/success?app=claude-code" },
        .{ "Set-Cookie: a=b\r\nlocation:https://developers.google.com/gemini-code-assist/auth_success_gemini \r\nX: y", "https://developers.google.com/gemini-code-assist/auth_success_gemini" },
        // A line that is no header is no address either.
        .{ "no header\r\nLocation: https://a.example/", "https://a.example/" },
    };
    for (public) |case| for ([_]usize{ 1, 5, 4096 }) |step| {
        var reader: answer.ReplyReader = .{};
        const got = readIn(&reader, redirectTo(&buf, case[0]), step);
        try testing.expect(got == .onward);
        try testing.expectEqualStrings(case[1], got.onward);
    };
    for ([_][]const u8{
        "X: y",
        "Location:",
        "Location: /success",
        "Location: //a.example/",
        "Location: http://a.example/",
        "Location: http://127.0.0.1:1455/success?id_token=x",
        "Location: https://localhost/",
        "Location: https://127.0.0.1/",
        "Location: https://[::1]/",
        "Location: https://192.168.1.1/apply.cgi",
        "Location: https://router.local/",
        "Location: https://user@a.example/",
        "Location: https://a.example/#fragment",
        "Location: https://a.example/ b",
        "Location: https://a.example/\x01",
        "Location: https://a.example/\rSet-Cookie: a=b",
        "Location: javascript:alert(1)",
        "Location: data:text/html,x",
        "Location : https://a.example/",
        " Location: https://a.example/",
        "Location: https://a.example/\r\nLocation: https://b.example/",
    }) |headers| try expectTag(.received, redirectTo(&buf, headers));
}

test "a head longer than what is read of it counts by its status alone" {
    const long = "HTTP/1.1 302 Found\r\nX: " ++ @as([answer.head_max]u8, @splat('x')) ++ "\r\nLocation: https://a.example/\r\n\r\n";
    try expectTag(.received, long);
    try expectTag(.unclear, &@as([answer.head_max + 1]u8, @splat('x')));
    try expectTag(.unclear, "HTTP/1.1 100 x\r\nX: " ++ @as([answer.head_max]u8, @splat('x')));
    // A head of exactly what is read is read whole.
    const start = "HTTP/1.1 302 Found\r\nLocation: https://a.example/\r\nX: ";
    const exact = start ++ @as([answer.head_max - start.len - 4]u8, @splat('x')) ++ "\r\n\r\n";
    try testing.expectEqual(answer.head_max, exact.len);
    try expectTag(.onward, exact);
}

test "the longest address fits the redirect, and nothing else is in it" {
    const before = "https://a.example/";
    const to = before ++ @as([url.link_len_max - before.len]u8, @splat('p'));
    var reader: answer.ReplyReader = .{};
    const got = readIn(&reader, "HTTP/1.1 307 x\r\nLocation: " ++ to ++ "\r\nSet-Cookie: a=b\r\n\r\n", 4096);
    var buf: [answer.redirect_max]u8 = undefined;
    const text = answer.redirect(&buf, got.onward);
    try testing.expectEqualStrings("HTTP/1.1 303 See Other\r\nLocation: " ++ to ++ "\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", text);
    try expectTag(.received, "HTTP/1.1 307 x\r\nLocation: " ++ to ++ "p\r\n\r\n");
}

test "nothing of a reply is left in the reader once it is wiped, also behind an interim head" {
    var reader: answer.ReplyReader = .{};
    const reply = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1455/success?id_token=not-a-real-token\r\n\r\n";
    try testing.expectEqual(answer.Answer.received, readIn(&reader, reply, reply.len));
    reader.wipe();
    try testing.expectEqual(null, std.mem.indexOf(u8, &reader.buf, "not-a-real-token"));
}

test "random replies read the same whole and in pieces, and lead only where a link may" {
    var prng = std.Random.DefaultPrng.init(0x0512);
    const random = prng.random();
    const parts = [_][]const u8{
        "HTTP/1.1 ",   "HTTP/1.0 ",                        "200",               "302",               "100", "404",   " OK",  "\r\n", "\r\n\r\n",
        "\n",          "\r",                               "Location: ",        "location:",         " ",   "\x00",  "X: y", "101",  "https://a.example/ok",
        "HTTP/1.1 30", "HTTP/1.1 302 Found\r\nLocation: ", "https://10.0.0.1/", "http://b.example/", "#",   "\r\n ", "7",
    };
    for (0..20_000) |_| {
        var buf: [512]u8 = undefined;
        var len: usize = 0;
        for (0..random.intRangeAtMost(usize, 0, 9)) |_| {
            const part = parts[random.uintLessThan(usize, parts.len)];
            @memcpy(buf[len..][0..part.len], part);
            len += part.len;
        }
        var whole: answer.ReplyReader = .{};
        var cut: answer.ReplyReader = .{};
        const a = readIn(&whole, buf[0..len], len + 1);
        const b = readIn(&cut, buf[0..len], random.intRangeAtMost(usize, 1, 9));
        try testing.expectEqual(@as(Tag, a), @as(Tag, b));
        if (a == .onward) {
            try testing.expectEqualStrings(a.onward, b.onward);
            _ = try url.checkOuter(a.onward);
        }
    }
}

test "each page is whole in itself: its length, its one style, no script and no address" {
    for ([_][]const u8{ answer.received_page, answer.refused_page, answer.unclear_page }) |page| {
        const at = std.mem.indexOf(u8, page, "\r\n\r\n").?;
        const head = page[0..at];
        const body = page[at + 4 ..];
        var length: [32]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, head, try std.fmt.bufPrint(&length, "\r\nContent-Length: {d}\r\n", .{body.len})) != null);
        try testing.expect(std.mem.indexOf(u8, head, "\r\nCache-Control: no-store\r\n") != null);
        for ([_][]const u8{ "<script", "http:", "https:", "//", "url(", "@import", "src=", "href=" }) |bad| {
            try testing.expect(std.mem.indexOf(u8, body, bad) == null);
        }
        // The policy names this style's own hash.
        const open = std.mem.indexOf(u8, body, "<style>").? + "<style>".len;
        const close = std.mem.indexOf(u8, body, "</style>").?;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(body[open..close], &digest, .{});
        var text: [44]u8 = undefined;
        var policy: [160]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, head, try std.fmt.bufPrint(&policy, "\r\nContent-Security-Policy: default-src 'none'; style-src 'sha256-{s}'; ", .{std.base64.standard.Encoder.encode(&text, &digest)})) != null);
        try testing.expect(std.mem.indexOf(u8, body, "You can close this tab.") != null);
    }
    // Only the page of a callback that was taken says it arrived.
    try testing.expect(std.mem.startsWith(u8, answer.received_page, "HTTP/1.1 200 "));
    for ([_][]const u8{ answer.refused_page, answer.unclear_page }) |page| {
        try testing.expect(std.mem.startsWith(u8, page, "HTTP/1.1 502 "));
        try testing.expect(std.mem.indexOf(u8, page, "reached") == null);
    }
}
