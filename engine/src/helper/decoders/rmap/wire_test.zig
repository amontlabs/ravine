//! Reading maps over the wire readers: a map that declares `git_pktline`, `form_urlencoded` or
//! `jwt_claim` follows the events its reader gives as it follows JSON's, the same whether the body
//! comes whole or in pieces of any size, and a body that breaks the reader's grammar is refused
//! with no fact of its end.
//!
//! The facts a map writes are those of `facts.zig`, the vocabulary of model calls, the only one
//! Ravine holds. These maps carry what they read in it (a ref in `model_asked`, an id in
//! `reply_id`), so that each test shows what a map reads; a vocabulary of their own is not here.

const std = @import("std");
const program = @import("program.zig");
const compiler = @import("compiler.zig");
const body = @import("body.zig");
const lockstep = @import("lockstep.zig");

const testing = std.testing;
const gpa = testing.allocator;

pub const git_map =
    \\reading git-push
    \\route ends "/git-receive-pack", "/git-upload-pack"
    \\framing git_pktline
    \\request {
    \\  scratch 256
    \\  doc counter commands
    \\  on string commands.ref, commands.deepen, commands.filter, commands.capabilities if empty and not last { fact failure "empty piece" }
    \\  on begin commands if object { add commands 1 }
    \\  on string commands.old { whole { fact reply_id text } }
    \\  on string commands.new { whole { fact previous_reply text } }
    \\  on string commands.ref { whole { fact model_asked text } }
    \\  on string commands.want { whole { fact reply_id text } }
    \\  on string commands.capabilities { whole { fact effort text } }
    \\  on document end { account messages commands }
    \\}
;

pub const form_map =
    \\reading form
    \\route ends "/v1/charges"
    \\framing form_urlencoded
    \\request {
    \\  scratch 64
    \\  twice amount, currency
    \\  doc slot amount 32
    \\  doc slot currency 8
    \\  on string begin number bool null amount { take amount }
    \\  on string begin number bool null currency { take currency }
    \\  on document end {
    \\    if amount one { fact model_asked amount } else { fact failure "amount" }
    \\    if currency one { fact effort currency } else { fact failure "currency" }
    \\  }
    \\}
;

pub const jwt_map =
    \\reading jwt
    \\route ends "/token"
    \\framing jwt_claim
    \\request {
    \\  scratch 128
    \\  twice iss, sub
    \\  doc slot iss 128
    \\  doc slot sub 128
    \\  on string begin number bool null payload.iss { take iss }
    \\  on string begin number bool null payload.sub { take sub }
    \\  on string payload.aud { whole { fact conversation text } }
    \\  on string header.alg { whole { fact speed text } }
    \\  on document end {
    \\    if iss one { fact model_asked iss } else { fact failure "iss" }
    \\    if sub one { fact reply_id sub } else { fact failure "sub" }
    \\  }
    \\}
;

fn compiled(text: []const u8) !*program.Program {
    const p = try gpa.create(program.Program);
    errdefer gpa.destroy(p);
    var diag: compiler.Diag = .{};
    try compiler.compile(text, p, &diag);
    return p;
}

const Read = struct {
    lines: lockstep.Log,
    request: body.Unreadable!body.RequestRead,
    reply: body.ReplyRead,

    fn deinit(r: *Read) void {
        r.lines.deinit();
    }
};

const Mapped = body.Body(lockstep.Log);

/// Reads `bytes` with `p`, cut in pieces of `size` (0: whole), or of random sizes from `seed`.
fn readWith(p: *const program.Program, framing: body.Framing, bytes: []const u8, size: usize, seed: ?u64) !Read {
    const b = try gpa.create(Mapped);
    defer gpa.destroy(b);
    var out: Read = .{ .lines = .{ .gpa = gpa }, .request = error.NoDocument, .reply = undefined };
    errdefer out.deinit();
    try b.init(p, .request, framing, &out.lines);
    var prng = std.Random.DefaultPrng.init(seed orelse 0);
    var at: usize = 0;
    while (at < bytes.len) {
        const left = bytes.len - at;
        const n = if (seed != null) @min(left, 1 + prng.random().uintLessThan(usize, 9)) else if (size == 0) left else @min(left, size);
        b.plain(bytes[at..][0..n]);
        at += n;
    }
    b.finish();
    out.request = b.request();
    out.reply = b.reply();
    return out;
}

/// Reads `bytes` whole, in pieces of 1, 2, 3 and 7 bytes and in random pieces, and checks every
/// reading gives the same facts and the same verdict. Returns the whole reading.
fn readEveryWay(p: *const program.Program, framing: body.Framing, bytes: []const u8) !Read {
    var whole = try readWith(p, framing, bytes, 0, null);
    errdefer whole.deinit();
    for ([_]usize{ 1, 2, 3, 7 }) |size| {
        var other = try readWith(p, framing, bytes, size, null);
        defer other.deinit();
        try same(&whole, &other);
    }
    for (0..8) |seed| {
        var other = try readWith(p, framing, bytes, 0, seed);
        defer other.deinit();
        try same(&whole, &other);
    }
    return whole;
}

fn same(a: *const Read, b: *const Read) !void {
    try testing.expectEqualStrings(a.lines.out.items, b.lines.out.items);
    try testing.expectEqual(a.reply.documents, b.reply.documents);
    try testing.expectEqual(a.reply.unread, b.reply.unread);
    if (a.request) |x| {
        const y = try b.request;
        try testing.expectEqual(x.documents, y.documents);
        try testing.expectEqual(x.lone_halves, y.lone_halves);
    } else |ex| try testing.expectError(ex, b.request);
}

const zero = "0000000000000000000000000000000000000000";
const one = "1111111111111111111111111111111111111111";
const two = "2222222222222222222222222222222222222222";

fn pkt(list: *std.ArrayList(u8), payload: []const u8) !void {
    try list.print(gpa, "{x:0>4}{s}", .{ payload.len + 4, payload });
}

test "a map reads a push's refs and ids over pkt-lines, past a packfile, in pieces of any size" {
    const p = try compiled(git_map);
    defer gpa.destroy(p);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try pkt(&list, zero ++ " " ++ one ++ " refs/heads/main\x00report-status side-band-64k\n");
    try pkt(&list, one ++ " " ++ two ++ " refs/heads/feature/x\n");
    // The packfile, with bytes that would be neither pkt-lines nor JSON.
    try list.appendSlice(gpa, "0000PACK\x00\x00\x00\x02\x00\x00\x00\x02\x9d\x0ax\x9c\xff\xff{\"model\":1}");
    var r = try readEveryWay(p, .git_pktline, list.items);
    defer r.deinit();
    try testing.expectEqualStrings(
        "reply_id=" ++ zero ++ "\nprevious_reply=" ++ one ++ "\nmodel_asked=refs/heads/main\neffort=report-status\neffort=side-band-64k\n" ++
            "reply_id=" ++ one ++ "\nprevious_reply=" ++ two ++ "\nmodel_asked=refs/heads/feature/x\nprogram.messages=2\n",
        r.lines.out.items,
    );
    const read = try r.request;
    try testing.expectEqual(@as(u64, 1), read.documents);
}

test "a map reads a fetch's wants over pkt-lines" {
    const p = try compiled(git_map);
    defer gpa.destroy(p);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try pkt(&list, "want " ++ one ++ " ofs-delta\n");
    try pkt(&list, "deepen 1\n");
    try list.appendSlice(gpa, "00000009done\n");
    var r = try readEveryWay(p, .git_pktline, list.items);
    defer r.deinit();
    try testing.expectEqualStrings("reply_id=" ++ one ++ "\neffort=ofs-delta\nprogram.messages=2\n", r.lines.out.items);
}

test "pkt-lines that break the grammar, or end before the flush, are refused with no end of document" {
    const p = try compiled(git_map);
    defer gpa.destroy(p);
    const Case = struct { []const u8, body.Unreadable };
    var bad_id: std.ArrayList(u8) = .empty;
    defer bad_id.deinit(gpa);
    try pkt(&bad_id, zero ++ " 11 refs/heads/main\n");
    try bad_id.appendSlice(gpa, "0000");
    var cut: std.ArrayList(u8) = .empty;
    defer cut.deinit(gpa);
    try pkt(&cut, zero ++ " " ++ one ++ " refs/heads/main\n");
    for ([_]Case{
        .{ "0001", error.Malformed },
        .{ "0003", error.Malformed },
        .{ "zz00", error.Malformed },
        .{ bad_id.items, error.Malformed },
        .{ cut.items, error.CutShort },
        .{ "", error.NoDocument },
    }) |case| {
        var r = try readEveryWay(p, .git_pktline, case[0]);
        defer r.deinit();
        try testing.expectError(case[1], r.request);
        try testing.expect(std.mem.indexOf(u8, r.lines.out.items, "program.messages") == null);
    }
}

test "a map reads a form's fields, and a field written twice is unclear, in pieces of any size" {
    const p = try compiled(form_map);
    defer gpa.destroy(p);
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "amount=2000&currency=usd&description=Tea+%26+cake", "model_asked=2000\neffort=usd\n" },
        .{ "currency=eur&amount=", "model_asked=\neffort=eur\n" },
        .{ "amount=1", "model_asked=1\nfailure=currency\n" },
        .{ "", "failure=amount\nfailure=currency\n" },
        // The same key twice: two readers may take either, so the slot is unclear.
        .{ "amount=1&currency=usd&amount=100000", "twice=amount\nfailure=amount\neffort=usd\n" },
        // Twice, once escaped: decoded, the keys are the same.
        .{ "amount=1&am%6Funt=9&currency=usd", "twice=amount\nfailure=amount\neffort=usd\n" },
    }) |case| {
        var r = try readEveryWay(p, .form_urlencoded, case[0]);
        defer r.deinit();
        try testing.expectEqualStrings(case[1], r.lines.out.items);
        _ = try r.request;
    }
}

test "a form with a broken escape or a control byte is refused" {
    const p = try compiled(form_map);
    defer gpa.destroy(p);
    for ([_][]const u8{ "amount=%2", "amount=%G0", "amount=1\r\n" }) |bad| {
        var r = try readEveryWay(p, .form_urlencoded, bad);
        defer r.deinit();
        try testing.expectError(error.Malformed, r.request);
        try testing.expectEqualStrings("", r.lines.out.items);
    }
}

const b64 = std.base64.url_safe_no_pad.Encoder;

fn token(list: *std.ArrayList(u8), header: []const u8, payload: []const u8, sig: []const u8) !void {
    var buf: [1024]u8 = undefined;
    try list.appendSlice(gpa, b64.encode(&buf, header));
    try list.append(gpa, '.');
    try list.appendSlice(gpa, b64.encode(&buf, payload));
    try list.append(gpa, '.');
    try list.appendSlice(gpa, sig);
}

test "a map reads a token's claims, and a claim written twice is unclear, in pieces of any size" {
    const p = try compiled(jwt_map);
    defer gpa.destroy(p);
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "{\"iss\":\"https://auth.example\",\"sub\":\"user-1\",\"aud\":\"api\"}", "speed=RS256\nconversation=api\nmodel_asked=https://auth.example\nreply_id=user-1\n" },
        .{ "{\"iss\":\"i\",\"sub\":\"s\",\"aud\":[\"a\",\"b\"]}", "speed=RS256\nconversation=a\nconversation=b\nmodel_asked=i\nreply_id=s\n" },
        .{ "{\"iss\":\"good\",\"iss\":\"evil\",\"sub\":\"s\"}", "speed=RS256\ntwice=iss\nfailure=iss\nreply_id=s\n" },
        .{ "{\"iss\":7,\"sub\":\"s\"}", "speed=RS256\nfailure=iss\nreply_id=s\n" },
    }) |case| {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(gpa);
        try token(&list, "{\"alg\":\"RS256\",\"typ\":\"JWT\"}", case[0], "c2lnbmF0dXJl");
        var r = try readEveryWay(p, .jwt_claim, list.items);
        defer r.deinit();
        try testing.expectEqualStrings(case[1], r.lines.out.items);
        _ = try r.request;
    }
}

test "a token not in canonical base64url is refused with no claim's end read" {
    const p = try compiled(jwt_map);
    defer gpa.destroy(p);
    var good: std.ArrayList(u8) = .empty;
    defer good.deinit(gpa);
    try token(&good, "{\"alg\":\"RS256\"}", "{\"iss\":\"i\",\"sub\":\"s\"}", "c2lnbmF0dXJl");
    // `{"iss":"i","sub":"ss"}` is 22 bytes: its last quantum is two characters, and the bits
    // of the last past the byte they end must be zero. Set one of them.
    var bits: std.ArrayList(u8) = .empty;
    defer bits.deinit(gpa);
    try token(&bits, "{\"alg\":\"RS256\"}", "{\"iss\":\"i\",\"sub\":\"ss\"}", "c2ln");
    const dot = std.mem.lastIndexOfScalar(u8, bits.items, '.') orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u8, 'Q'), bits.items[dot - 1]);
    bits.items[dot - 1] = 'R';
    const Case = struct { []const u8, body.Unreadable };
    const first_dot = std.mem.indexOfScalar(u8, good.items, '.') orelse return error.TestUnexpectedResult;
    const last_dot = std.mem.lastIndexOfScalar(u8, good.items, '.') orelse return error.TestUnexpectedResult;
    const padded = try std.mem.concat(gpa, u8, &.{ good.items[0..first_dot], "=", good.items[first_dot..] });
    defer gpa.free(padded);
    const plus = try gpa.dupe(u8, good.items);
    defer gpa.free(plus);
    plus[plus.len - 1] = '+';
    for ([_]Case{
        .{ bits.items, error.Malformed },
        .{ padded, error.Malformed },
        .{ plus, error.Malformed },
        .{ good.items[0..last_dot], error.Malformed },
    }) |case| {
        var r = try readEveryWay(p, .jwt_claim, case[0]);
        defer r.deinit();
        try testing.expectError(case[1], r.request);
        try testing.expect(std.mem.indexOf(u8, r.lines.out.items, "model_asked") == null);
    }
}

test "a map is read only in the framings it declares, and a wire reader is refused a map that takes raw bytes" {
    const p = try compiled(form_map);
    defer gpa.destroy(p);
    const b = try gpa.create(Mapped);
    defer gpa.destroy(b);
    var log: lockstep.Log = .{ .gpa = gpa };
    defer log.deinit();
    try testing.expectError(error.FramingNotDeclared, b.init(p, .request, .json, &log));
    try testing.expectError(error.FramingNotDeclared, b.init(p, .request, .git_pktline, &log));
    const raw = try compiled(
        \\reading raw
        \\route ends "/x"
        \\framing json, form_urlencoded
        \\request { doc counter n on begin a { capture } on raw { add n len } }
    );
    defer gpa.destroy(raw);
    try b.init(raw, .request, .json, &log);
    try testing.expectError(error.RawNotRead, b.init(raw, .request, .form_urlencoded, &log));
}

test "the maps of the formats read today declare no wire reader" {
    const providers = @import("providers.zig");
    for (providers.texts) |t| {
        const p = try compiled(t[1]);
        defer gpa.destroy(p);
        try testing.expect(!p.framings.git_pktline and !p.framings.form_urlencoded and !p.framings.jwt_claim);
    }
}
