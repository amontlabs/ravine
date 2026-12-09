const std = @import("std");

pub fn both(a: bool, b: bool) void {
    std.debug.assert(a and b);
}
