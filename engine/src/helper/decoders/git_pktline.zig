//! Reads the command list of a Git request over HTTP, in pkt-lines, as it arrives: the ref
//! updates of a push (`application/x-git-receive-pack-request`) and the wants of a fetch
//! (`application/x-git-upload-pack-request`, protocol version 0 and 1), up to the flush packet
//! that ends the list. What follows the flush, such as a push's packfile, is skipped as it comes:
//! it is never held, and no byte of it is read.
//!
//! What it reads comes out as the events of a JSON document (`json.Event`), so that a reading map
//! follows it with the walker it follows JSON with:
//!
//! ```text
//! 0077<old> <new> refs/heads/main\0report-status side-band-64k\n
//! 0032want <oid> ofs-delta\n          (a fetch's first line)
//! 0000
//! ```
//!
//! reads as `{"commands":[{"old":…,"new":…,"ref":"refs/heads/main","capabilities":[…]}]}`, and a
//! fetch's lines as `{"want":…}`, `{"have":…}`, `{"shallow":…}`, `{"deepen":"1"}`,
//! `{"deepen-since":…}`, `{"deepen-not":…}` or `{"filter":…}`, each one element of `commands`.
//!
//! Anything else fails closed with `Malformed`: a length that is not four hex digits, a length of
//! 1 to 3 (the delimiter and response-end packets of protocol version 2 have no place in this
//! list), a length past 65520, an empty packet, an object id that is not 40 or 64 lower-case hex
//! digits, an update whose two ids differ in length, an empty ref, a control byte or a space
//! inside a ref or an argument, capabilities on any update or want but the first, a line feed
//! before the end of its packet, or a command it does not know. A body that ends before the flush
//! fails with `CutShort`.
//!
//! Nothing is allocated, and what is held is the same whatever is read: an object id is kept
//! whole to be checked, and a ref, an argument or a capability passes in pieces, as the bytes
//! that hold it come.

const std = @import("std");
const json = @import("json.zig");

pub const Error = error{
    /// The bytes break the pkt-line grammar or the command list's.
    Malformed,
    /// The body ended before the flush packet.
    CutShort,
};

/// The longest packet, its four bytes of length included.
pub const packet_max = 65520;
/// The longest object id: SHA-256, in hex.
pub const oid_max = 64;
/// The longest command word.
const word_max = 12;

const State = enum {
    /// Reading the four hex digits of a packet's length.
    length,
    /// Reading a packet's payload.
    payload,
    /// The flush came: what follows is skipped.
    done,
    failed,
};

/// Where a line is.
const Line = enum {
    /// Its first byte.
    start,
    /// An update's old id, then its new one.
    old,
    new,
    /// An update's ref.
    ref,
    /// A command's word, then its object id or its argument.
    word,
    arg_oid,
    arg_text,
    /// Between two capabilities, or inside one.
    caps,
    cap,
    /// The line is read; only its packet's end may come.
    ended,
};

const words = [_][]const u8{ "want", "have", "shallow", "deepen", "deepen-since", "deepen-not", "filter" };

fn isOidWord(w: []const u8) bool {
    return std.mem.eql(u8, w, "want") or std.mem.eql(u8, w, "have") or std.mem.eql(u8, w, "shallow");
}

fn hexValue(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

/// A byte that may stand in a ref, an argument or a capability: printable, and no space.
fn isTokenByte(c: u8) bool {
    return c > 0x20 and c != 0x7f;
}

pub const Reader = struct {
    state: State = .length,
    length: u16 = 0,
    length_n: u3 = 0,
    /// Payload bytes left in the packet under way.
    left: u16 = 0,
    line: Line = .start,
    /// Lines read before the one under way.
    lines: u32 = 0,
    /// Updates and wants read: the first of them alone carries capabilities, after any
    /// `shallow` line before it.
    commands: u32 = 0,
    /// The line under way is an update or a want.
    command: bool = false,
    /// Whether the document's root and its list were opened.
    opened: bool = false,
    oid: [oid_max]u8 = undefined,
    oid_len: u8 = 0,
    old_len: u8 = 0,
    word: [word_max]u8 = undefined,
    word_len: u8 = 0,
    /// Bytes of the ref or argument under way.
    field_len: u32 = 0,
    failure: Error = error.Malformed,

    const Self = @This();

    fn fail(r: *Self, err: Error) Error {
        r.state = .failed;
        r.failure = err;
        return err;
    }

    /// Whether the whole command list was read, up to its flush.
    pub fn complete(r: *const Self) bool {
        return switch (r.state) {
            .done => true,
            .length, .payload, .failed => false,
        };
    }

    /// Reads the next bytes of the body. `sink` has `event(json.Event)`.
    pub fn feed(r: *Self, bytes: []const u8, sink: anytype) Error!void {
        // The start, in `bytes`, of a ref, an argument or a capability under way.
        var run: usize = 0;
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            const c = bytes[i];
            switch (r.state) {
                .failed => return r.failure,
                .done => return,
                .length => {
                    const v = hexValue(c) orelse return r.fail(error.Malformed);
                    r.length = (r.length << 4) | v;
                    r.length_n += 1;
                    if (r.length_n < 4) continue;
                    try r.packetStarts(sink);
                    run = i + 1;
                },
                .payload => {
                    r.left -= 1;
                    const eol = r.left == 0;
                    // A line feed ends a line at its packet's end only; anywhere else it is a
                    // control byte, which every part of a line refuses.
                    if (c == '\n' and eol) {
                        try r.lineEnds(bytes, run, i, sink);
                    } else {
                        r.byte(c, bytes, &run, i, sink) catch |err| {
                            // What came of a ref, an argument or a capability before the byte
                            // that broke it is given, as it is when the bytes come one by one.
                            switch (r.line) {
                                .ref, .arg_text, .cap => r.pieceSoFar(bytes[run..i], sink),
                                .start, .old, .new, .word, .arg_oid, .caps, .ended => {},
                            }
                            return err;
                        };
                        if (eol) try r.lineEnds(bytes, run, i + 1, sink);
                    }
                    if (eol) r.state = .length;
                },
            }
        }
        // A piece of what is under way, up to the end of these bytes.
        switch (r.state) {
            .payload => switch (r.line) {
                .ref, .arg_text, .cap => r.pieceSoFar(bytes[run..], sink),
                .start, .old, .new, .word, .arg_oid, .caps, .ended => {},
            },
            .length, .done, .failed => {},
        }
    }

    /// A piece of a string under way that is not its last: none when empty, as JSON's tokenizer
    /// gives none, so that where the bytes are cut gives no event of its own.
    fn pieceSoFar(_: *const Self, bytes: []const u8, sink: anytype) void {
        if (bytes.len > 0) sink.event(.{ .string = .{ .bytes = bytes, .last = false } });
    }

    /// The body ended.
    pub fn finish(r: *Self) Error!void {
        switch (r.state) {
            .done => {},
            .failed => return r.failure,
            .length, .payload => return r.fail(error.CutShort),
        }
    }

    fn open(r: *Self, sink: anytype) void {
        if (r.opened) return;
        r.opened = true;
        sink.event(.object_begin);
        sink.event(.{ .key = .{ .bytes = "commands", .last = true } });
        sink.event(.array_begin);
    }

    fn packetStarts(r: *Self, sink: anytype) Error!void {
        const n = r.length;
        r.length = 0;
        r.length_n = 0;
        if (n == 0) {
            r.open(sink);
            sink.event(.array_end);
            sink.event(.object_end);
            r.state = .done;
            return;
        }
        // 0001 to 0003 are no packet of this list, 0004 is an empty one, and none is longer than
        // `packet_max`.
        if (n <= 4 or n > packet_max) return r.fail(error.Malformed);
        r.open(sink);
        r.left = n - 4;
        r.line = .start;
        r.command = false;
        r.oid_len = 0;
        r.word_len = 0;
        r.field_len = 0;
        r.state = .payload;
    }

    fn oidByte(r: *Self, c: u8) Error!void {
        if (!isLowerHex(c) or r.oid_len == oid_max) return r.fail(error.Malformed);
        r.oid[r.oid_len] = c;
        r.oid_len += 1;
    }

    fn oidEnds(r: *Self, key: []const u8, sink: anytype) Error!void {
        if (r.oid_len != 40 and r.oid_len != 64) return r.fail(error.Malformed);
        sink.event(.{ .key = .{ .bytes = key, .last = true } });
        sink.event(.{ .string = .{ .bytes = r.oid[0..r.oid_len], .last = true } });
    }

    fn capsBegin(r: *Self, sink: anytype) Error!void {
        // Capabilities come on the first update or want only, after any `shallow` line.
        if (r.commands != 0) return r.fail(error.Malformed);
        sink.event(.{ .key = .{ .bytes = "capabilities", .last = true } });
        sink.event(.array_begin);
        r.line = .caps;
    }

    /// Reads one byte of a line that is not its packet's last line feed.
    fn byte(r: *Self, c: u8, bytes: []const u8, run: *usize, i: usize, sink: anytype) Error!void {
        switch (r.line) {
            .start => {
                // An update starts with its old id. A word may start with hex digits too: it is
                // told apart at its first letter past `f`.
                if (isLowerHex(c)) {
                    r.line = .old;
                    r.command = true;
                    try r.oidByte(c);
                } else if (c >= 'a' and c <= 'z') {
                    r.line = .word;
                    r.word[0] = c;
                    r.word_len = 1;
                } else return r.fail(error.Malformed);
            },
            .old => {
                if (c == ' ') {
                    sink.event(.object_begin);
                    try r.oidEnds("old", sink);
                    r.old_len = r.oid_len;
                    r.oid_len = 0;
                    r.line = .new;
                } else if (!isLowerHex(c) and ((c >= 'a' and c <= 'z') or c == '-') and r.oid_len < word_max) {
                    // A word that starts with hex digits, such as `deepen` or `filter`.
                    @memcpy(r.word[0..r.oid_len], r.oid[0..r.oid_len]);
                    r.word[r.oid_len] = c;
                    r.word_len = r.oid_len + 1;
                    r.line = .word;
                    r.command = false;
                } else try r.oidByte(c);
            },
            .new => {
                if (c == ' ') {
                    if (r.oid_len != r.old_len) return r.fail(error.Malformed);
                    try r.oidEnds("new", sink);
                    sink.event(.{ .key = .{ .bytes = "ref", .last = true } });
                    r.line = .ref;
                    r.field_len = 0;
                    run.* = i + 1;
                } else try r.oidByte(c);
            },
            .ref => {
                if (c == 0) {
                    if (r.field_len == 0 or r.commands != 0) return r.fail(error.Malformed);
                    sink.event(.{ .string = .{ .bytes = bytes[run.*..i], .last = true } });
                    try r.capsBegin(sink);
                } else if (isTokenByte(c)) {
                    r.field_len +|= 1;
                } else return r.fail(error.Malformed);
            },
            .word => {
                if (c == ' ') {
                    const w = r.word[0..r.word_len];
                    for (words) |known| {
                        if (std.mem.eql(u8, known, w)) break;
                    } else return r.fail(error.Malformed);
                    sink.event(.object_begin);
                    sink.event(.{ .key = .{ .bytes = w, .last = true } });
                    r.command = std.mem.eql(u8, w, "want");
                    if (isOidWord(w)) {
                        r.line = .arg_oid;
                        r.oid_len = 0;
                    } else {
                        r.line = .arg_text;
                        r.field_len = 0;
                        run.* = i + 1;
                    }
                } else if (((c >= 'a' and c <= 'z') or c == '-') and r.word_len < word_max) {
                    r.word[r.word_len] = c;
                    r.word_len += 1;
                } else return r.fail(error.Malformed);
            },
            .arg_oid => {
                if (c == ' ') {
                    // Only a fetch's first `want` carries capabilities, after a space.
                    if (!std.mem.eql(u8, r.word[0..r.word_len], "want")) return r.fail(error.Malformed);
                    if (r.oid_len != 40 and r.oid_len != 64 or r.commands != 0) return r.fail(error.Malformed);
                    sink.event(.{ .string = .{ .bytes = r.oid[0..r.oid_len], .last = true } });
                    try r.capsBegin(sink);
                } else try r.oidByte(c);
            },
            .arg_text => {
                if (!isTokenByte(c)) return r.fail(error.Malformed);
                r.field_len +|= 1;
            },
            .caps => {
                if (c == ' ') return;
                if (!isTokenByte(c)) return r.fail(error.Malformed);
                r.line = .cap;
                run.* = i;
            },
            .cap => {
                if (c == ' ') {
                    sink.event(.{ .string = .{ .bytes = bytes[run.*..i], .last = true } });
                    r.line = .caps;
                } else if (!isTokenByte(c)) return r.fail(error.Malformed);
            },
            .ended => return r.fail(error.Malformed),
        }
    }

    /// The line ends before `end`, at its packet's end.
    fn lineEnds(r: *Self, bytes: []const u8, run: usize, end: usize, sink: anytype) Error!void {
        switch (r.line) {
            .start, .old, .new, .word, .ended => return r.fail(error.Malformed),
            .ref, .arg_text => {
                if (r.field_len == 0) return r.fail(error.Malformed);
                sink.event(.{ .string = .{ .bytes = bytes[run..end], .last = true } });
            },
            .arg_oid => {
                if (r.oid_len != 40 and r.oid_len != 64) return r.fail(error.Malformed);
                sink.event(.{ .string = .{ .bytes = r.oid[0..r.oid_len], .last = true } });
            },
            .caps => sink.event(.array_end),
            .cap => {
                sink.event(.{ .string = .{ .bytes = bytes[run..end], .last = true } });
                sink.event(.array_end);
            },
        }
        sink.event(.object_end);
        r.line = .ended;
        r.lines +|= 1;
        if (r.command) r.commands +|= 1;
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const events = @import("events.zig");

const zero = "0000000000000000000000000000000000000000";
const one = "1111111111111111111111111111111111111111";
const two = "2222222222222222222222222222222222222222";

fn pkt(buf: []u8, payload: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{x:0>4}{s}", .{ payload.len + 4, payload });
}

/// A push of two refs, the first with capabilities, then its packfile.
fn push(list: *std.ArrayList(u8)) !void {
    var b: [256]u8 = undefined;
    try list.appendSlice(testing.allocator, try pkt(&b, zero ++ " " ++ one ++ " refs/heads/main\x00report-status side-band-64k agent=git/2.47.0\n"));
    try list.appendSlice(testing.allocator, try pkt(&b, one ++ " " ++ two ++ " refs/tags/v1\n"));
    try list.appendSlice(testing.allocator, "0000PACK\x00\x00\x00\x02\x00\x00\x00\x03\xff\xfe\x00binary0000zzzz");
}

test "a push's ref updates read as a JSON document, and its packfile is skipped" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try push(&list);
    const want = "{\"commands\":[{\"old\":\"" ++ zero ++ "\",\"new\":\"" ++ one ++ "\",\"ref\":\"refs/heads/main\",\"capabilities\":[\"report-status\",\"side-band-64k\",\"agent=git/2.47.0\"]},{\"old\":\"" ++ one ++ "\",\"new\":\"" ++ two ++ "\",\"ref\":\"refs/tags/v1\"}]}";
    for ([_]usize{ 0, 1, 2, 3, 7 }) |size| {
        var log: events.Log = .{};
        defer log.deinit();
        var r: Reader = .{};
        try events.feedIn(&r, list.items, size, &log);
        try r.finish();
        try testing.expectEqualStrings(want, log.text());
    }
}

test "a fetch's wants, its capabilities and its shallow arguments read as commands" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    var b: [256]u8 = undefined;
    try list.appendSlice(testing.allocator, try pkt(&b, "want " ++ one ++ " multi_ack ofs-delta\n"));
    try list.appendSlice(testing.allocator, try pkt(&b, "want " ++ two ++ "\n"));
    try list.appendSlice(testing.allocator, try pkt(&b, "deepen 1\n"));
    try list.appendSlice(testing.allocator, try pkt(&b, "filter blob:none"));
    try list.appendSlice(testing.allocator, "00000009done\n");
    var log: events.Log = .{};
    defer log.deinit();
    var r: Reader = .{};
    try events.feedIn(&r, list.items, 1, &log);
    try r.finish();
    try testing.expectEqualStrings("{\"commands\":[{\"want\":\"" ++ one ++ "\",\"capabilities\":[\"multi_ack\",\"ofs-delta\"]},{\"want\":\"" ++ two ++ "\"},{\"deepen\":\"1\"},{\"filter\":\"blob:none\"}]}", log.text());
}

test "a flush alone is an empty list, and a body cut before the flush is cut short" {
    var log: events.Log = .{};
    defer log.deinit();
    var r: Reader = .{};
    try r.feed("0000", &log);
    try r.finish();
    try testing.expectEqualStrings("{\"commands\":[]}", log.text());

    var b: [256]u8 = undefined;
    const line = try pkt(&b, zero ++ " " ++ one ++ " refs/heads/main\n");
    for ([_][]const u8{ "", "00", line, line[0 .. line.len - 3] }) |cut| {
        var l2: events.Log = .{};
        defer l2.deinit();
        var r2: Reader = .{};
        try r2.feed(cut, &l2);
        try testing.expectError(error.CutShort, r2.finish());
    }
}

test "what breaks the grammar fails closed" {
    var b: [256]u8 = undefined;
    var b2: [512]u8 = undefined;
    const cases = [_][]const u8{
        "00zz",
        "0001",
        "0002",
        "0003",
        "0004",
        "fff1",
        "ffff",
        try pkt(&b, "1111 " ++ one ++ " refs/heads/main\n"),
        try pkt(&b, zero ++ "x " ++ one ++ " refs/heads/main\n"),
        try pkt(&b, zero ++ " " ++ "ABCDEF1111111111111111111111111111111111" ++ " refs/heads/main\n"),
        try pkt(&b, zero ++ " " ++ one ++ "11 refs/heads/main\n"),
        try pkt(&b, zero ++ " " ++ one ++ " \n"),
        try pkt(&b, zero ++ " " ++ one ++ " refs/heads/ma in\n"),
        try pkt(&b, zero ++ " " ++ one ++ " refs/heads/\x01main\n"),
        try pkt(&b, zero ++ " " ++ one ++ " refs/heads/main\n\n"),
        try pkt(&b, zero ++ " " ++ one ++ "\n"),
        try pkt(&b, zero ++ "\n"),
        try pkt(&b, "push " ++ one ++ "\n"),
        try pkt(&b, "want " ++ one ++ "1\n"),
        try pkt(&b, "have " ++ one ++ " caps\n"),
        try pkt(&b, "deepen \n"),
        try pkt(&b, "DEEPEN 1\n"),
    };
    for (cases) |case| {
        var log: events.Log = .{};
        defer log.deinit();
        var r: Reader = .{};
        const fed = r.feed(case, &log);
        const got = if (fed) |_| r.finish() else |err| err;
        try testing.expectError(error.Malformed, got);
    }
    // Capabilities on a line other than the first.
    const first = try pkt(&b, zero ++ " " ++ one ++ " refs/heads/main\n");
    const second = try pkt(b2[0..256], one ++ " " ++ two ++ " refs/heads/x\x00caps\n");
    var log: events.Log = .{};
    defer log.deinit();
    var r: Reader = .{};
    try r.feed(first, &log);
    try testing.expectError(error.Malformed, r.feed(second, &log));
    // Once failed, the reader stays failed.
    try testing.expectError(error.Malformed, r.feed("0000", &log));
    try testing.expectError(error.Malformed, r.finish());
}

test "a line that breaks inside a capability fails after the same events, however it is cut" {
    // Found by the fuzz target: a line feed before the packet's end, inside a capability, failed
    // read whole before the capability's first byte was given, and read in pieces after it.
    var b: [256]u8 = undefined;
    const line = try pkt(&b, "want " ++ one ++ " \xe0\nx");
    var whole: events.Log = .{};
    defer whole.deinit();
    var r: Reader = .{};
    try testing.expectError(error.Malformed, r.feed(line, &whole));
    for ([_]usize{ 1, 2, 3 }) |size| {
        var pieces: events.Log = .{};
        defer pieces.deinit();
        var r2: Reader = .{};
        try testing.expectError(error.Malformed, events.feedIn(&r2, line, size, &pieces));
        try testing.expectEqualStrings(whole.text(), pieces.text());
    }
}

test "a cut right before a ref's or an argument's end gives no empty piece" {
    // Read whole, an empty ref gives no string at all before it fails; cut before its line feed,
    // it gave an empty piece first, which a map reads as a string begun.
    for ([_][]const u8{ "0057" ++ zero ++ " " ++ one ++ " \n", "000cdeepen \n", "0057" ++ zero ++ " " ++ one ++ " r" }) |line| {
        var whole: events.Log = .{};
        defer whole.deinit();
        var r: Reader = .{};
        const a = r.feed(line, &whole);
        var cut: events.Log = .{};
        defer cut.deinit();
        var r2: Reader = .{};
        const b = if (r2.feed(line[0 .. line.len - 1], &cut)) |_| r2.feed(line[line.len - 1 ..], &cut) else |err| err;
        try testing.expectEqual(a, b);
        try testing.expectEqualStrings(whole.text(), cut.text());
    }
}

test "a shallow push's first update carries the capabilities" {
    var b: [256]u8 = undefined;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, try pkt(&b, "shallow " ++ two ++ "\n"));
    try list.appendSlice(testing.allocator, try pkt(&b, zero ++ " " ++ one ++ " refs/heads/main\x00report-status\n"));
    try list.appendSlice(testing.allocator, "0000");
    var log: events.Log = .{};
    defer log.deinit();
    var r: Reader = .{};
    try events.feedIn(&r, list.items, 1, &log);
    try r.finish();
    try testing.expectEqualStrings("{\"commands\":[{\"shallow\":\"" ++ two ++ "\"},{\"old\":\"" ++ zero ++ "\",\"new\":\"" ++ one ++ "\",\"ref\":\"refs/heads/main\",\"capabilities\":[\"report-status\"]}]}", log.text());
    // A second update still carries none.
    var r2: Reader = .{};
    try r2.feed(try pkt(&b, "shallow " ++ two ++ "\n"), &log);
    try r2.feed(try pkt(&b, zero ++ " " ++ one ++ " refs/heads/a\n"), &log);
    try testing.expectError(error.Malformed, r2.feed(try pkt(&b, zero ++ " " ++ one ++ " refs/heads/b\x00caps\n"), &log));
}

test "a packet of the longest length is read, one byte longer is refused" {
    const gpa = testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    const ref_len = packet_max - 4 - (40 + 1 + 40 + 1);
    try list.appendSlice(gpa, "fff0" ++ zero ++ " " ++ one ++ " ");
    try list.appendNTimes(gpa, 'r', ref_len);
    try list.appendSlice(gpa, "0000");
    var log: events.Log = .{};
    defer log.deinit();
    var r: Reader = .{};
    try r.feed(list.items, &log);
    try r.finish();
    var r2: Reader = .{};
    try testing.expectError(error.Malformed, r2.feed("fff1", &log));
}

test "SHA-256 ids are read, and the two ids of an update are of one length" {
    const z64 = zero ++ "000000000000000000000000";
    const o64 = one ++ "111111111111111111111111";
    var b: [256]u8 = undefined;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, try pkt(&b, z64 ++ " " ++ o64 ++ " refs/heads/main\n"));
    try list.appendSlice(testing.allocator, "0000");
    var log: events.Log = .{};
    defer log.deinit();
    var r: Reader = .{};
    try r.feed(list.items, &log);
    try r.finish();
    var r2: Reader = .{};
    try testing.expectError(error.Malformed, r2.feed(try pkt(&b, zero ++ " " ++ o64 ++ " refs/heads/main\n"), &log));
}
