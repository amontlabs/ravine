//! Imports a file that only a helper of its tests names.

const std = @import("std");
const stand_in = @import("stand_in.zig");

pub fn main() void {}

fn made() u8 {
    return stand_in.one();
}

test "one" {
    try std.testing.expectEqual(@as(u8, 1), made());
}
