const used = @import("used.zig");
const unused = @import("unused.zig");

pub fn main() void {
    used.run();
}

test {
    _ = @import("tested.zig");
}
