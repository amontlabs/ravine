//! The CRC32C of a frame's body, by the processor's instruction where it has one. It gives what
//! `api.crc32c` gives, which stays the definition: the protocol holds no machine code.

const std = @import("std");
const builtin = @import("builtin");
const api = @import("engine").api;

/// Whether the processor built for has CRC32C instructions: every Mac Ravine runs on does.
const has_crc32cx = builtin.cpu.arch.isAARCH64() and builtin.cpu.has(.aarch64, .crc);

/// The CRC32C of `bytes`; by the tables for a value known when the program is built.
pub fn of(bytes: []const u8) u32 {
    if (!has_crc32cx or @inComptime()) return api.crc32c(bytes);
    var c: u32 = 0xFFFF_FFFF;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        c = asm ("crc32cx %[out:w], %[c:w], %[v]"
            : [out] "=r" (-> u32),
            : [c] "r" (c),
              [v] "r" (std.mem.readInt(u64, bytes[i..][0..8], .little)),
        );
    }
    while (i < bytes.len) : (i += 1) {
        c = asm ("crc32cb %[out:w], %[c:w], %[v:w]"
            : [out] "=r" (-> u32),
            : [c] "r" (c),
              [v] "r" (@as(u32, bytes[i])),
        );
    }
    return ~c;
}

test "the instruction gives the protocol's checksum at every length and start" {
    try std.testing.expectEqual(@as(u32, 0xE306_9283), of("123456789"));
    try std.testing.expectEqual(@as(u32, 0xE306_9283), comptime of("123456789"));
    var buf: [72]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    for (0..8) |from| for (from..buf.len + 1) |to| {
        try std.testing.expectEqual(api.crc32c(buf[from..to]), of(buf[from..to]));
    };
}
