//! The frames of a computer's `BROWSER` command: how one is read, and what is refused.

const std = @import("std");
const browser = @import("browser.zig");
const url = @import("url.zig");
const testing = std.testing;

const link = "https://auth.example.com/authorize?client_id=a&redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcb&state=s";

test "a frame is SILK, the length, and the link" {
    var buf: [browser.frame_max]u8 = undefined;
    const frame = try browser.encode(&buf, link);
    try testing.expectEqualStrings("SILK", frame[0..4]);
    try testing.expectEqual(@as(u16, link.len), std.mem.readInt(u16, frame[4..6], .big));
    try testing.expectEqualStrings(link, frame[6..]);
    const back = try browser.decode(frame);
    try testing.expectEqualStrings(link, back.link);
    try testing.expectEqual(frame.len, back.used);
}

test "two frames in a row are read one after the other" {
    var buf: [2 * browser.frame_max]u8 = undefined;
    const first = try browser.encode(&buf, link);
    const second = try browser.encode(buf[first.len..], "https://example.com/two");
    const both = buf[0 .. first.len + second.len];
    const one = try browser.decode(both);
    try testing.expectEqualStrings(link, one.link);
    const two = try browser.decode(both[one.used..]);
    try testing.expectEqualStrings("https://example.com/two", two.link);
}

test "a frame that is cut is incomplete at every length, and one that is wrong is refused" {
    var buf: [browser.frame_max]u8 = undefined;
    const frame = try browser.encode(&buf, link);
    for (0..frame.len) |cut| try testing.expectError(error.Incomplete, browser.decode(frame[0..cut]));
    try testing.expectError(error.BadMagic, browser.decode("SILX\x00\x03abc"));
    try testing.expectError(error.BadMagic, browser.decode("X"));
    try testing.expectError(error.BadMagic, browser.decode("GET / HTTP/1.1\r\n"));
    try testing.expectError(error.TooLong, browser.decode("SILK\xff\xff"));
    try testing.expectError(error.TooLong, browser.decode("SILK\x20\x01"));
    // The Mac reads the link again: a frame that carries a link it would not open.
    const bad = [_][]const u8{
        "http://example.com/",
        "https://192.168.1.1/",
        "https://localhost/",
        "https://example.com/\n",
        "https://user@example.com/",
        "",
    };
    for (bad) |text| {
        var raw: [64]u8 = undefined;
        @memcpy(raw[0..4], "SILK");
        std.mem.writeInt(u16, raw[4..6], @intCast(text.len), .big);
        @memcpy(raw[6..][0..text.len], text);
        if (browser.decode(raw[0 .. 6 + text.len])) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "a link over the limit is not framed, and a small buffer is a failure" {
    var buf: [browser.frame_max + 8]u8 = undefined;
    var big: [url.link_len_max + 1]u8 = undefined;
    @memcpy(big[0..23], "https://example.com/?a=");
    @memset(big[23..], 'a');
    try testing.expectError(error.TooLong, browser.encode(&buf, &big));
    const edge = try browser.encode(&buf, big[0..url.link_len_max]);
    try testing.expectEqual(browser.frame_max, edge.len);
    var small: [10]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, browser.encode(&small, link));
    try testing.expectError(error.NotHttps, browser.encode(&buf, "http://example.com/"));
}
