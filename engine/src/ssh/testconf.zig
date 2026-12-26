//! The user's SSH settings of a test, as they are with Ravine: a file that includes the managed
//! entries file on its first line, and then whatever the user's own settings hold. The entries
//! are written by `config.render`, so a test judges the entry Ravine writes, not a copy of it.

const std = @import("std");
const io = @import("io");
const config = @import("config.zig");
const testdir = @import("io").testdir;

const sys = io.sys;

pub const default_data_dir = "/Users/me/Library/Application Support/Ravine";

/// One entry, `main`, of computer `computer`, with Ravine's real per-computer SSH paths.
pub fn entry(comptime computer: u64) config.Entry {
    return .{
        .alias = "main",
        .user = "ravine",
        .identity_file = std.fmt.comptimePrint("{s}/computers/c-{x:0>16}/ssh/id_ed25519", .{ default_data_dir, computer }),
        .known_hosts_file = std.fmt.comptimePrint("{s}/computers/c-{x:0>16}/ssh/known_hosts", .{ default_data_dir, computer }),
        .computer = computer,
    };
}

/// Runtime variant of `entry` backed by `bufs`.
pub fn entryBuf(bufs: *[2]sys.PathBuf, computer: u64) !config.Entry {
    return .{
        .alias = "main",
        .user = "ravine",
        .identity_file = try sys.pathZ(&bufs[0], "{s}/computers/c-{x:0>16}/ssh/id_ed25519", .{ default_data_dir, computer }),
        .known_hosts_file = try sys.pathZ(&bufs[1], "{s}/computers/c-{x:0>16}/ssh/known_hosts", .{ default_data_dir, computer }),
        .computer = computer,
    };
}

/// One entry, `main.devbox`, of computer `computer` of the registered host `devbox`.
pub fn remoteEntry(comptime computer: u64) config.Entry {
    return .{
        .alias = "main.devbox",
        .host = "devbox",
        .user = "ravine",
        .identity_file = default_data_dir ++ "/base/id_ed25519",
        .known_hosts_file = std.fmt.comptimePrint("{s}/ssh/remote/devbox/{d}.known_hosts", .{ default_data_dir, computer }),
        .computer = computer,
    };
}

/// Writes the user's settings in `td`: the include of the managed file with the entry of
/// `computer`, then `after`. Returns the path of the settings file, in `buf`.
pub fn write(td: *testdir.TestDir, buf: *sys.PathBuf, computer: u64, after: []const u8) ![:0]const u8 {
    var path_bufs: [2]sys.PathBuf = undefined;
    return writeEntries(td, buf, &.{try entryBuf(&path_bufs, computer)}, after);
}

/// As `write`, with `entries` as the managed file's.
pub fn writeEntries(td: *testdir.TestDir, buf: *sys.PathBuf, entries: []const config.Entry, after: []const u8) ![:0]const u8 {
    var managed_buf: sys.PathBuf = undefined;
    const managed = try sys.pathZ(&managed_buf, "{s}/managed.conf", .{td.path()});
    var text: [8192]u8 = undefined;
    {
        const fd = try sys.open(managed, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, try config.render(&text, .{ .ravine = "/usr/local/bin/ravine" }, entries));
    }
    const cfg = try sys.pathZ(buf, "{s}/config", .{td.path()});
    const fd = try sys.open(cfg, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, "Include \"");
    try sys.writeAll(fd, managed);
    try sys.writeAll(fd, "\"\n");
    try sys.writeAll(fd, after);
    return cfg;
}
