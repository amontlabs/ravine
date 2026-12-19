//! Shared POSIX `ustar` archive header and octal field helpers.
//! Used by `io/server_setup.zig` (streaming bundled server files) and `drivers/import/tar.zig`
//! (streaming computer imports with pax headers).

const std = @import("std");

/// POSIX ustar block size.
pub const block: usize = 512;

/// The largest value 11 octal digits hold: ustar's size and mtime fields.
pub const octal11_max: u64 = (1 << 33) - 1;

/// One zero-filled ustar block, for padding and end-of-archive markers.
pub const pad_zeros: [block]u8 = @splat(0);

/// Number of zero padding bytes needed after `size` payload bytes to reach the next 512-byte block.
pub fn padLen(size: u64) usize {
    const rem: usize = @intCast(size % block);
    return if (rem == 0) 0 else block - rem;
}

/// Writes `value` in zero-padded octal, ended by a NUL byte, over the whole of `dst`.
pub fn writeOctal(dst: []u8, value: u64) void {
    std.debug.assert(dst.len >= 2);
    const digits = dst.len - 1;
    var v = value;
    var i = digits;
    while (i > 0) {
        i -= 1;
        dst[i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
    dst[digits] = 0;
}

/// Fills the checksum field (`h[148..156]`): the sum of all header bytes with the checksum field
/// counted as spaces, written as 6 octal digits, NUL, and a trailing space.
pub fn seal(h: *[block]u8) void {
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |b| sum += b;
    writeOctal(h[148..155], sum);
    h[155] = ' ';
}

/// Initializes a 512-byte POSIX `ustar` header with zeroed owner/device fields and `ustar\x0000`
/// magic. Callers populate name/prefix/link fields and call `seal`.
pub fn initUstarHeader(typeflag: u8, mode: u32, size: u64, mtime: u64) [block]u8 {
    var h: [block]u8 = @splat(0);
    writeOctal(h[100..108], mode);
    writeOctal(h[108..116], 0);
    writeOctal(h[116..124], 0);
    writeOctal(h[124..136], size);
    writeOctal(h[136..148], mtime);
    h[156] = typeflag;
    @memcpy(h[257..263], "ustar\x00");
    @memcpy(h[263..265], "00");
    writeOctal(h[329..337], 0);
    writeOctal(h[337..345], 0);
    return h;
}

/// Builds a sealed POSIX `ustar` regular-file header for a short ASCII `name` (`1..=100` bytes).
pub fn buildFileHeader(name: []const u8, mode: u32, size: u64, mtime: u64) [block]u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= 100);
    var h = initUstarHeader('0', mode, size, mtime);
    @memcpy(h[0..name.len], name);
    seal(&h);
    return h;
}

const testing = std.testing;

test "buildFileHeader writes valid ustar magic, octal fields, and checksum" {
    const h = buildFileHeader("ravine", 0o600, 1234, 0);
    try testing.expectEqualStrings("ravine", h[0..6]);
    try testing.expectEqualStrings("0000600\x00", h[100..108]);
    try testing.expectEqualStrings("00000002322\x00", h[124..136]);
    try testing.expectEqual(@as(u8, '0'), h[156]);
    try testing.expectEqualStrings("ustar\x0000", h[257..265]);
    try testing.expectEqual(@as(u8, ' '), h[155]);

    var check = h;
    @memset(check[148..156], ' ');
    var sum: u32 = 0;
    for (check) |b| sum += b;
    const stored = try std.fmt.parseInt(u32, std.mem.sliceTo(h[148..155], 0), 8);
    try testing.expectEqual(sum, stored);

    try testing.expectEqual(@as(usize, 0), padLen(0));
    try testing.expectEqual(@as(usize, 0), padLen(512));
    try testing.expectEqual(@as(usize, 511), padLen(1));
    try testing.expectEqual(@as(usize, 302), padLen(1234));
}
