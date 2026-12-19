//! The path of the `ravine` program that runs: what a command names when it tells the user to
//! run `ravine` again as root, and what the SSH entries of another machine's computers name as
//! their proxy (`ssh/fleet.zig`).

const std = @import("std");
const io = @import("io");

const sys = io.sys;

/// The path of this program as the system names it, links resolved, in `buf`; null when the
/// system cannot say.
pub fn path(buf: *sys.PathBuf) ?[]const u8 {
    return sys.selfPath(buf);
}

test "the program that runs has an absolute path" {
    var buf: sys.PathBuf = undefined;
    const found = path(&buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(found.len > 1);
    try std.testing.expectEqual(@as(u8, '/'), found[0]);
}
