const control = @import("helper/daemon/control.zig");

const Move = enum { start, stop };

pub fn main() void {
    var client: control.Client = .{};
    client.send(.ping);
    var m: Move = .start;
    m = .stop;
    _ = m;
}
