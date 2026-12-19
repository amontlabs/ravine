//! Shared OpenSSH binary wire encoding/decoding (`Reader`, `putU32`, `putU64`, `putString`)
//! and `ssh-ed25519` public key blob/line parsing used across `cert.zig`, `keygen.zig`,
//! `hostkey.zig`, and `clients.zig`.

const std = @import("std");

pub const ed25519_key_type = "ssh-ed25519";
pub const ed25519_key_prefix = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
pub const ed25519_key_len = ed25519_key_prefix.len + 32;
pub const ed25519_b64_len = std.base64.standard.Encoder.calcSize(ed25519_key_len);
pub const Ed25519Blob = [ed25519_key_len]u8;

pub const ParsedEd25519Line = struct {
    b64: []const u8,
    blob: Ed25519Blob,
};

pub fn putU32(dst: []u8, offset: usize, v: u32) usize {
    std.mem.writeInt(u32, dst[offset..][0..4], v, .big);
    return offset + 4;
}

pub fn putU64(dst: []u8, offset: usize, v: u64) usize {
    std.mem.writeInt(u64, dst[offset..][0..8], v, .big);
    return offset + 8;
}

pub fn putString(dst: []u8, offset: usize, bytes: []const u8) usize {
    std.mem.writeInt(u32, dst[offset..][0..4], @intCast(bytes.len), .big);
    @memcpy(dst[offset + 4 ..][0..bytes.len], bytes);
    return offset + 4 + bytes.len;
}

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn readU32(self: *Reader) error{Truncated}!u32 {
        if (self.bytes.len - self.pos < 4) return error.Truncated;
        const v = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .big);
        self.pos += 4;
        return v;
    }

    pub fn readU64(self: *Reader) error{Truncated}!u64 {
        if (self.bytes.len - self.pos < 8) return error.Truncated;
        const v = std.mem.readInt(u64, self.bytes[self.pos..][0..8], .big);
        self.pos += 8;
        return v;
    }

    pub fn readString(self: *Reader) error{Truncated}![]const u8 {
        const n = try self.readU32();
        if (n > self.bytes.len - self.pos) return error.Truncated;
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    pub fn remaining(self: *const Reader) []const u8 {
        return self.bytes[self.pos..];
    }
};

/// Decodes a canonical base64-encoded `ssh-ed25519` public key blob (`ed25519_key_len` bytes
/// starting with `ed25519_key_prefix`).
pub fn decodeEd25519Blob(b64: []const u8) ?Ed25519Blob {
    if (b64.len != ed25519_b64_len) return null;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(b64) catch return null;
    if (n != ed25519_key_len) return null;
    var blob: Ed25519Blob = undefined;
    dec.decode(&blob, b64) catch return null;
    if (!std.mem.eql(u8, blob[0..ed25519_key_prefix.len], ed25519_key_prefix)) return null;
    return blob;
}

/// Parses one OpenSSH `ssh-ed25519 <base64> [comment]` public key line (optional trailing `\r\n`).
/// Rejects control characters, multi-line text, non-Ed25519 types, and malformed blobs.
pub fn parseEd25519Line(text: []const u8) ?ParsedEd25519Line {
    const line = std.mem.trimEnd(u8, text, "\r\n");
    if (line.len == 0 or line.len > 4096) return null;
    for (line) |ch| {
        if (ch < 0x20 or ch > 0x7e) return null;
    }
    var parts = std.mem.splitScalar(u8, line, ' ');
    const kind = parts.next() orelse return null;
    const b64 = parts.next() orelse return null;
    if (!std.mem.eql(u8, kind, ed25519_key_type)) return null;
    const blob = decodeEd25519Blob(b64) orelse return null;
    return .{ .b64 = b64, .blob = blob };
}

const testing = std.testing;

test "wire Reader and putString round-trip values and decode ssh-ed25519 lines" {
    var buf: [64]u8 = undefined;
    var pos: usize = 0;
    pos = putU32(&buf, pos, 0x11223344);
    pos = putU64(&buf, pos, 0x0102030405060708);
    pos = putString(&buf, pos, "hello");
    var r: Reader = .{ .bytes = buf[0..pos] };
    try testing.expectEqual(@as(u32, 0x11223344), try r.readU32());
    try testing.expectEqual(@as(u64, 0x0102030405060708), try r.readU64());
    try testing.expectEqualStrings("hello", try r.readString());
    try testing.expectEqual(@as(usize, 0), r.remaining().len);
    try testing.expectError(error.Truncated, r.readU32());

    const blob: Ed25519Blob = ed25519_key_prefix.* ++ @as([32]u8, @splat(0x2a));
    var b64: [ed25519_b64_len]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64, &blob);
    var line_buf: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "ssh-ed25519 {s} user@host\r\n", .{enc});
    const parsed = parseEd25519Line(line).?;
    try testing.expectEqualStrings(enc, parsed.b64);
    try testing.expectEqualSlices(u8, &blob, &parsed.blob);
    try testing.expect(parseEd25519Line("ssh-rsa AAAA\n") == null);
    try testing.expect(parseEd25519Line("ssh-ed25519 AAAA\n") == null);
}
