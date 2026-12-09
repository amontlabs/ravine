const unused = @import("unused.zig");

const Opts = struct {
    unused: bool = false,
};

pub fn main() void {
    const opts: Opts = .{};
    _ = opts;
}
