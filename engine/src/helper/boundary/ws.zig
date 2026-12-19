//! Reads WebSocket frames as they pass, and hands on the bytes of each message.
//!
//! OpenAI's Responses format also travels over a WebSocket: the program sends
//! `response.create` messages and the host answers with the events of a stream, one JSON
//! document per text message. The boundary forwards every frame as it came. This reader only
//! follows the framing, to read the messages: it takes a frame's header, unmasks a copy of what
//! the program sent, joins the frames of one message, and steps over control frames, which may
//! come between them. A frame that breaks the format stops the reading, and the bytes still pass.

const std = @import("std");

pub const Error = error{
    /// A reserved opcode, or reserved bits with no extension that uses them.
    BadFrame,
    /// A control frame longer than 125 bytes, or cut in several frames.
    BadControlFrame,
    /// A continuation with no message under way, or a new message inside another.
    BadSequence,
};

pub const ExtensionError = error{
    /// A WebSocket extension other than `permessage-deflate`, or malformed parameters.
    UnknownExtension,
};

/// WebSocket extensions negotiated on an upgrade (`ending-the-encrypted-connection-v2`).
pub const Extensions = struct {
    permessage_deflate: bool = false,
    client_no_context_takeover: bool = false,
    server_no_context_takeover: bool = false,

    pub fn merge(a: *Extensions, b: Extensions) void {
        if (b.permessage_deflate) a.permessage_deflate = true;
        if (b.client_no_context_takeover) a.client_no_context_takeover = true;
        if (b.server_no_context_takeover) a.server_no_context_takeover = true;
    }
};

fn validWindowBits(raw: []const u8) bool {
    var v = raw;
    if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') v = v[1 .. v.len - 1];
    const bits = std.fmt.parseInt(u8, v, 10) catch return false;
    return bits >= 8 and bits <= 15;
}

/// Parses one `Sec-WebSocket-Extensions` header value strictly. Accepts only
/// `permessage-deflate` (RFC 7692) with valid parameters; refuses every unknown extension.
pub fn parseExtensions(value: []const u8) ExtensionError!Extensions {
    var out: Extensions = .{};
    var offers = std.mem.splitScalar(u8, value, ',');
    while (offers.next()) |raw_offer| {
        const offer = std.mem.trim(u8, raw_offer, " \t");
        if (offer.len == 0) return error.UnknownExtension;
        var parts = std.mem.splitScalar(u8, offer, ';');
        const ext_name = std.mem.trim(u8, parts.next() orelse return error.UnknownExtension, " \t");
        if (!std.ascii.eqlIgnoreCase(ext_name, "permessage-deflate")) return error.UnknownExtension;
        out.permessage_deflate = true;
        while (parts.next()) |raw_param| {
            const param = std.mem.trim(u8, raw_param, " \t");
            if (param.len == 0) return error.UnknownExtension;
            if (std.mem.findScalar(u8, param, '=')) |eq| {
                const k = std.mem.trim(u8, param[0..eq], " \t");
                const v = std.mem.trim(u8, param[eq + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(k, "client_max_window_bits") or std.ascii.eqlIgnoreCase(k, "server_max_window_bits")) {
                    if (!validWindowBits(v)) return error.UnknownExtension;
                } else {
                    return error.UnknownExtension;
                }
            } else {
                if (std.ascii.eqlIgnoreCase(param, "client_no_context_takeover")) {
                    out.client_no_context_takeover = true;
                } else if (std.ascii.eqlIgnoreCase(param, "server_no_context_takeover")) {
                    out.server_no_context_takeover = true;
                } else if (std.ascii.eqlIgnoreCase(param, "client_max_window_bits")) {
                    // Client offer without a value is valid per RFC 7692 Section 7.1.2.2.
                } else {
                    return error.UnknownExtension;
                }
            }
        }
    }
    return out;
}

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,
};

/// Shared RFC 6455 frame-header accumulator and message state used by `Reader` and `Splitter`.
const FrameHeader = struct {
    buf: [14]u8 = undefined,
    len: u8 = 0,
    remaining: u64 = 0,
    control: bool = false,
    fin: bool = false,
    masked: bool = false,
    mask: [4]u8 = undefined,
    in_message: bool = false,
    text: bool = false,
    compressed: bool = false,

    fn fullLen(b1: u8) u8 {
        const len7 = b1 & 0x7f;
        const ext: u8 = if (len7 == 126) 2 else if (len7 == 127) 8 else 0;
        return 2 + ext + (if (b1 & 0x80 != 0) @as(u8, 4) else 0);
    }

    fn complete(h: *const FrameHeader) bool {
        return h.len >= 2 and h.len == fullLen(h.buf[1]);
    }

    fn bytes(h: *const FrameHeader) []const u8 {
        return h.buf[0..h.len];
    }

    fn feed(h: *FrameHeader, in: []const u8) struct { taken: usize, ready: bool } {
        const need: usize = if (h.len < 2) 2 else fullLen(h.buf[1]);
        const take = @min(in.len, need - h.len);
        @memcpy(h.buf[h.len..][0..take], in[0..take]);
        h.len += @intCast(take);
        return .{ .taken = take, .ready = h.complete() };
    }

    fn apply(h: *FrameHeader, allow_deflate: bool, forbid_mask: bool) Splitter.SplitError!void {
        const b0 = h.buf[0];
        const b1 = h.buf[1];
        const masked = b1 & 0x80 != 0;
        const rsv1 = b0 & 0x40 != 0;
        if (forbid_mask and masked) return error.MaskedByHost;
        if (rsv1 and !allow_deflate) return error.CompressedNotRead;
        if (b0 & 0x30 != 0) return error.BadFrame;
        const len7 = b1 & 0x7f;
        var at: usize = 2;
        h.remaining = switch (len7) {
            126 => blk: {
                at = 4;
                break :blk std.mem.readInt(u16, h.buf[2..4], .big);
            },
            127 => blk: {
                at = 10;
                const n = std.mem.readInt(u64, h.buf[2..10], .big);
                if (n >> 63 != 0) return error.BadFrame;
                break :blk n;
            },
            else => len7,
        };
        h.masked = masked;
        if (masked) @memcpy(&h.mask, h.buf[at..][0..4]);
        const fin = b0 & 0x80 != 0;
        const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(b0))));
        switch (opcode) {
            .close, .ping, .pong => {
                if (!fin or len7 > 125 or rsv1) return error.BadControlFrame;
                h.control = true;
                h.fin = fin;
            },
            .text, .binary => {
                if (h.in_message) return error.BadSequence;
                h.control = false;
                h.fin = fin;
                h.in_message = true;
                h.text = switch (opcode) {
                    .text => true,
                    else => false,
                };
                h.compressed = rsv1;
            },
            .continuation => {
                if (!h.in_message) return error.BadSequence;
                if (rsv1) return if (forbid_mask) error.BadFrame else error.BadSequence;
                h.control = false;
                h.fin = fin;
            },
            _ => return error.BadFrame,
        }
    }
};

pub const Reader = struct {
    state: enum { header, payload } = .header,
    hdr: FrameHeader = .{},
    mask_at: u2 = 0,
    failed: ?Error = null,

    /// Takes the next bytes of one direction of the connection. Calls, for text and binary
    /// messages:
    ///
    /// - `sink.message(bytes, info)`: bytes of the message under way, unmasked;
    /// - `sink.messageEnd(info)`: its last frame ended.
    pub fn feed(r: *Reader, bytes: []const u8, sink: anytype) Error!void {
        if (r.failed) |err| return err;
        r.run(bytes, sink) catch |err| {
            r.failed = err;
            return err;
        };
    }

    pub const Info = struct { text: bool, compressed: bool };

    fn unmaskChunk(src: []const u8, dst: []u8, mask: [4]u8, mask_at: *u2) void {
        const V = @Vector(16, u8);
        var rot: [16]u8 = undefined;
        const base: usize = mask_at.*;
        for (0..16) |k| rot[k] = mask[(base + k) & 3];
        const mv: V = rot;
        var j: usize = 0;
        while (j + 16 <= src.len) : (j += 16) dst[j..][0..16].* = @as(V, src[j..][0..16].*) ^ mv;
        while (j < src.len) : (j += 1) dst[j] = src[j] ^ rot[j & 3];
        mask_at.* = @truncate((base + src.len) & 3);
    }

    fn run(r: *Reader, bytes: []const u8, sink: anytype) Error!void {
        var i: usize = 0;
        while (i < bytes.len) {
            switch (r.state) {
                .header => {
                    const got = r.hdr.feed(bytes[i..]);
                    i += got.taken;
                    if (!got.ready) continue;
                    r.hdr.apply(true, false) catch |err| switch (err) {
                        error.BadFrame, error.BadControlFrame, error.BadSequence => |e| return e,
                        error.MaskedByHost, error.CompressedNotRead => return error.BadFrame,
                    };
                    r.hdr.len = 0;
                    if (r.hdr.masked) r.mask_at = 0;
                    r.state = .payload;
                    if (r.hdr.remaining == 0) r.endFrame(sink);
                },
                .payload => {
                    const n: usize = @intCast(@min(bytes.len - i, r.hdr.remaining));
                    if (!r.hdr.control) {
                        const info: Info = .{ .text = r.hdr.text, .compressed = r.hdr.compressed };
                        if (r.hdr.masked) {
                            var buf: [4096]u8 = undefined;
                            var done: usize = 0;
                            while (done < n) {
                                const m = @min(buf.len, n - done);
                                unmaskChunk(bytes[i + done ..][0..m], buf[0..m], r.hdr.mask, &r.mask_at);
                                sink.message(buf[0..m], info);
                                done += m;
                            }
                        } else sink.message(bytes[i..][0..n], info);
                    }
                    i += n;
                    r.hdr.remaining -= n;
                    if (r.hdr.remaining == 0) r.endFrame(sink);
                },
            }
        }
    }

    fn endFrame(r: *Reader, sink: anytype) void {
        r.state = .header;
        if (!r.hdr.control and r.hdr.fin) {
            r.hdr.in_message = false;
            sink.messageEnd(Info{ .text = r.hdr.text, .compressed = r.hdr.compressed });
        }
    }
};

/// Splits what a host sends after `101` into frame headers, the payload of text and binary
/// messages, and control frames, so that the payloads can be searched and changed in place
/// (`secret-values`: every byte a host sends after a request that carried a value). A host's
/// frames are never masked, so a value replaced in a payload keeps the frame's length.
///
/// What cannot be searched as it is, is refused: a masked frame (which a host must not send),
/// RSV2/RSV3, unnegotiated RSV1 (when `allow_deflate` is false), a control frame longer than
/// 125 bytes or cut in several frames, or a reserved opcode. When `allow_deflate` is true,
/// `RSV1` on an initial data frame marks the message as compressed (`permessage-deflate`), so
/// the caller holds and decodes it before forwarding (`ending-the-encrypted-connection-v2`).
pub const Splitter = struct {
    state: enum { header, payload } = .header,
    hdr: FrameHeader = .{},
    control: bool = false,
    allow_deflate: bool = false,

    pub const SplitError = Error || error{
        /// A frame from the host with a mask, or an unnegotiated RSV1 bit.
        MaskedByHost,
        CompressedNotRead,
    };

    pub const Kind = enum {
        /// Header bytes taken, the header not whole yet: nothing to hand on.
        partial,
        /// The header is whole: `s.headerBytes()`, before the next call.
        header,
        /// Bytes of the payload of a text or binary message.
        data,
        /// Bytes of the payload of a control frame; `end` says whether the frame ended.
        control,
    };

    pub const Seg = struct {
        kind: Kind,
        len: usize,
        end: bool = false,
        /// Whether this data frame/payload belongs to a `permessage-deflate` compressed message.
        compressed: bool = false,
        /// Whether this segment ends the current data message (`fin` and `end`).
        message_end: bool = false,
    };

    pub fn headerBytes(s: *const Splitter) []const u8 {
        return s.hdr.bytes();
    }

    fn finishSeg(s: *Splitter, kind: Kind, len: usize, end: bool) Seg {
        const msg_comp = !s.hdr.control and s.hdr.compressed;
        const msg_end = !s.hdr.control and s.hdr.fin and end;
        if (msg_end) {
            s.hdr.compressed = false;
            s.hdr.in_message = false;
        }
        return .{ .kind = kind, .len = len, .end = end, .compressed = msg_comp, .message_end = msg_end };
    }

    /// The next segment at the start of `in`, which is not empty.
    pub fn next(s: *Splitter, in: []const u8) SplitError!Seg {
        switch (s.state) {
            .header => {
                if (s.hdr.complete()) s.hdr.len = 0;
                const got = s.hdr.feed(in);
                // Refused as soon as the first two bytes say so.
                if (s.hdr.len >= 2) {
                    if (s.hdr.buf[1] & 0x80 != 0) return error.MaskedByHost;
                    if (s.hdr.buf[0] & 0x40 != 0 and !s.allow_deflate) return error.CompressedNotRead;
                    if (s.hdr.buf[0] & 0x30 != 0) return error.BadFrame;
                }
                if (!got.ready) return .{ .kind = .partial, .len = got.taken };
                try s.hdr.apply(s.allow_deflate, true);
                s.control = s.hdr.control;
                s.state = if (s.hdr.remaining == 0) .header else .payload;
                return s.finishSeg(.header, got.taken, s.hdr.remaining == 0);
            },
            .payload => {
                const n: usize = @intCast(@min(in.len, s.hdr.remaining));
                s.hdr.remaining -= n;
                const end = s.hdr.remaining == 0;
                if (end) s.state = .header;
                return s.finishSeg(if (s.hdr.control) .control else .data, n, end);
            },
        }
    }
};

const testing = std.testing;

/// Writes one frame, for tests and for the stand-in host.
pub fn writeFrame(out: *std.ArrayList(u8), gpa: std.mem.Allocator, opcode: Opcode, fin: bool, rsv1: bool, mask: ?[4]u8, payload: []const u8) !void {
    var b0: u8 = @backingInt(opcode);
    if (fin) b0 |= 0x80;
    if (rsv1) b0 |= 0x40;
    try out.append(gpa, b0);
    const m: u8 = if (mask != null) 0x80 else 0;
    if (payload.len < 126) {
        try out.append(gpa, m | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 0xffff) {
        try out.append(gpa, m | 126);
        var len: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(payload.len), .big);
        try out.appendSlice(gpa, &len);
    } else {
        try out.append(gpa, m | 127);
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, payload.len, .big);
        try out.appendSlice(gpa, &len);
    }
    if (mask) |key| {
        try out.appendSlice(gpa, &key);
        for (payload, 0..) |b, i| try out.append(gpa, b ^ key[i % 4]);
    } else {
        try out.appendSlice(gpa, payload);
    }
}

const Collect = struct {
    out: std.ArrayList(u8) = .empty,

    failed: bool = false,

    pub fn message(c: *Collect, bytes: []const u8, info: Reader.Info) void {
        _ = info;
        c.out.appendSlice(testing.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
    pub fn messageEnd(c: *Collect, info: Reader.Info) void {
        c.out.appendSlice(testing.allocator, if (info.compressed) "|z|" else if (info.text) "|t|" else "|b|") catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
};

test "messages in one frame or several, masked or not, with control frames between" {
    const gpa = testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    const big: [70000]u8 = @splat('x');
    try writeFrame(&wire, gpa, .text, true, false, .{ 1, 2, 3, 4 }, "{\"type\":\"response.create\"}");
    try writeFrame(&wire, gpa, .text, false, false, null, "{\"type\":");
    try writeFrame(&wire, gpa, .ping, true, false, null, "p");
    try writeFrame(&wire, gpa, .continuation, false, false, null, "\"response.");
    try writeFrame(&wire, gpa, .continuation, true, false, null, "completed\"}");
    try writeFrame(&wire, gpa, .binary, true, false, .{ 9, 8, 7, 6 }, &big);
    try writeFrame(&wire, gpa, .text, true, true, null, "deflated");
    try writeFrame(&wire, gpa, .text, true, false, null, "");
    try writeFrame(&wire, gpa, .close, true, false, null, "\x03\xe8");

    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    try want.appendSlice(gpa, "{\"type\":\"response.create\"}|t|{\"type\":\"response.completed\"}|t|");
    try want.appendSlice(gpa, &big);
    try want.appendSlice(gpa, "|b|deflated|z||t|");

    var prng = std.Random.DefaultPrng.init(81);
    const rnd = prng.random();
    for (0..40) |round| {
        var c: Collect = .{};
        defer c.out.deinit(gpa);
        var r: Reader = .{};
        var at: usize = 0;
        while (at < wire.items.len) {
            const n = if (round == 0) wire.items.len else @min(wire.items.len - at, 1 + rnd.uintLessThan(usize, 900));
            try r.feed(wire.items[at..][0..n], &c);
            at += n;
        }
        try testing.expectEqualSlices(u8, want.items, c.out.items);
    }
}

test "frames that break the format stop the reading" {
    const gpa = testing.allocator;
    const cases = [_]struct { []const u8, Error }{
        .{ "\x83\x00", error.BadFrame },
        .{ "\x91\x00", error.BadFrame },
        .{ "\x09\x00", error.BadControlFrame },
        .{ "\x89\x7e\x00\x7e", error.BadControlFrame },
        .{ "\x80\x00", error.BadSequence },
        .{ "\x01\x00\x01\x00", error.BadSequence },
        .{ "\x81\x7f\x80\x00\x00\x00\x00\x00\x00\x00", error.BadFrame },
    };
    for (cases) |case| {
        var c: Collect = .{};
        defer c.out.deinit(gpa);
        var r: Reader = .{};
        try testing.expectError(case[1], r.feed(case[0], &c));
        // Once stopped, it stays stopped.
        try testing.expectError(case[1], r.feed("\x81\x00", &c));
    }
}

test "the splitter: fragments, a control frame between them, and what it refuses" {
    // "abc" in two fragments with a ping between, then a close.
    const wire = "\x01\x02ab" ++ "\x89\x02pp" ++ "\x80\x01c" ++ "\x88\x00";
    var s: Splitter = .{};
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    var control: std.ArrayList(u8) = .empty;
    defer control.deinit(testing.allocator);
    var headers: usize = 0;
    for (0..wire.len) |i| {
        // One byte at a time: every header split.
        const seg = try s.next(wire[i..][0..1]);
        switch (seg.kind) {
            .partial => {},
            .header => headers += 1,
            .data => try data.appendSlice(testing.allocator, wire[i..][0..seg.len]),
            .control => try control.appendSlice(testing.allocator, wire[i..][0..seg.len]),
        }
    }
    try testing.expectEqual(@as(usize, 4), headers);
    try testing.expectEqualStrings("abc", data.items);
    try testing.expectEqualStrings("pp", control.items);
    var masked: Splitter = .{};
    try testing.expectError(error.MaskedByHost, masked.next("\x81\x81\x00\x00\x00\x00a"));
    var rsv: Splitter = .{};
    try testing.expectError(error.CompressedNotRead, rsv.next("\xc1\x01a"));
    var long_ping: Splitter = .{};
    try testing.expectError(error.BadControlFrame, splitAll(&long_ping, "\x89\x7e\x00\x80"));
    var cont: Splitter = .{};
    try testing.expectError(error.BadSequence, splitAll(&cont, "\x80\x01a"));
}

fn splitAll(s: *Splitter, bytes: []const u8) Splitter.SplitError!void {
    var rest = bytes;
    while (rest.len > 0) rest = rest[(try s.next(rest)).len..];
}
