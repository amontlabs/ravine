//! The frames that a computer's `BROWSER` command sends a link in (`sign-in-from-a-computer`).
//!
//! A program that signs in runs `$BROWSER <link>`, as `xdg-open` does. That command is a script of the
//! computer's image (`vm/image/guest-setup.sh`), which checks the link and writes it as one frame to the
//! port that leads to the helper on the Mac. The Mac reads the link again before anything is opened:
//! what the script checks saves a round trip and gives the program an exit code, and nothing depends on
//! it.
//!
//! A frame is the four bytes `SILK`, the link's length in two bytes, most significant first, and
//! the link. A link is at most `url.link_len_max` bytes and is `https` to a public host.

const std = @import("std");
const url = @import("url.zig");

pub const magic = "SILK";
pub const header_len = magic.len + 2;
pub const frame_max = header_len + url.link_len_max;

pub const EncodeError = url.Error || error{BufferTooSmall};

pub const DecodeError = url.Error || error{
    BadMagic,
    /// The bytes end before the frame does: read more.
    Incomplete,
};

/// Writes the frame of `link` into `dst`; the frame is a prefix of `dst`.
pub fn encode(dst: []u8, link: []const u8) EncodeError![]u8 {
    _ = try url.checkOuter(link);
    if (dst.len < header_len + link.len) return error.BufferTooSmall;
    @memcpy(dst[0..magic.len], magic);
    std.mem.writeInt(u16, dst[magic.len..][0..2], @intCast(link.len), .big);
    @memcpy(dst[header_len..][0..link.len], link);
    return dst[0 .. header_len + link.len];
}

pub const Decoded = struct {
    /// A slice of the bytes given.
    link: []const u8,
    /// How many bytes the frame took.
    used: usize,
};

/// Reads the first frame of `src`, and checks its link as the Mac must before it opens it.
pub fn decode(src: []const u8) DecodeError!Decoded {
    const available = @min(src.len, magic.len);
    if (!std.mem.eql(u8, src[0..available], magic[0..available])) return error.BadMagic;
    if (src.len < header_len) return error.Incomplete;
    const len = std.mem.readInt(u16, src[magic.len..][0..2], .big);
    if (len > url.link_len_max) return error.TooLong;
    if (src.len < header_len + len) return error.Incomplete;
    const link = src[header_len..][0..len];
    _ = try url.checkOuter(link);
    return .{ .link = link, .used = header_len + len };
}

test {
    _ = @import("browser_test.zig");
}
