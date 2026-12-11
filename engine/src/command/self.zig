//! The path of the `ravine` program that runs: what a command names when it tells the user to
//! run `ravine` again as root, and what the SSH entries of another machine's computers name as
//! their proxy (`ssh/fleet.zig`).

const std = @import("std");
const io = @import("io");

const sys = io.sys;

/// The path of this program as the system names it, links resolved, in `buf`; null when the
/// system cannot say.
pub fn path(buf: *sys.PathBuf) ?[]const u8 {
    var raw: sys.PathBuf = undefined;
    if (sys.is_darwin) {
        var size: u32 = raw.len;
        if (std.c._NSGetExecutablePath(&raw, &size) != 0) return null;
    } else {
        const n = std.c.readlink("/proc/self/exe", &raw, raw.len);
        if (n <= 0 or n >= raw.len) return null;
        raw[@intCast(n)] = 0;
    }
    const given = std.mem.sliceTo(&raw, 0);
    return sys.realpath(raw[0..given.len :0], buf) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => null,
    };
}

test "the program that runs has an absolute path" {
    var buf: sys.PathBuf = undefined;
    const found = path(&buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(found.len > 1);
    try std.testing.expectEqual(@as(u8, '/'), found[0]);
}
