const parent = @import("parent.zig");

const Mode = enum { sub, other };

pub fn main() void {
    parent.run();
    var mode: Mode = .other;
    mode = .sub;
    _ = mode;
}
