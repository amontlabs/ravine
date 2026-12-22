const control = @import("helper/daemon/control.zig");

pub fn main() void {
    var client: control.Client = .{};
    client.send(.ping);
    _ = control.take;
}
