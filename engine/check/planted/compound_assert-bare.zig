const std = @import("std");
const assert = std.debug.assert;

pub fn both(a: bool, b: bool, c: bool) void {
    assert((a and b) and c);
}
