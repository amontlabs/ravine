const control = @import("helper/daemon/control.zig");

pub fn main() void {
    var client: control.Client = .{};
    client.send(.ping);
    client.send(.{ .stop = {} });
}

pub fn handle(cmd: control.Command) bool {
    return switch (cmd) {
        .forgotten => true,
        .ping, .stop => false,
    };
}

test "a forgotten command, sent by a test only" {
    var client: control.Client = .{};
    client.send(.{ .forgotten = .{ .id = 1 } });
}
