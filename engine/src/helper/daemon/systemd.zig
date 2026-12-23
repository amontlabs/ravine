//! On a Linux host each helper runs in a transient scope of the user's systemd, one unit per
//! computer (`linux-server-host`, `processes`):
//!
//! - `systemd-run --user --scope` asks the user's systemd for the scope, moves into it and then
//!   becomes the helper. The helper's control group is its own, outside the engine's service:
//!   stopping or restarting the engine's unit ends no helper;
//! - `KillMode=control-group`, written out so that no default can change it: stopping the scope
//!   ends every process in it. gvproxy is started by the helper and stays in its scope, so a
//!   scope stopped leaves nothing of its computer running;
//! - `TimeoutStopSec`: what ignores the stop's SIGTERM is killed that many seconds later, so a
//!   stop never waits longer;
//! - `--collect`: a scope that ended failed is unloaded as any other, and the unit's name is
//!   free for the computer's next helper.
//!
//! The unit's name holds the tag of the engine's data folder and the computer's id: each folder
//! counts its computers from 1, and a user may run an engine over each of several. The engine
//! proves a helper gone by its lock, never by the scope's state. A kill goes to the scope by its
//! name (`systemctl --user kill`), never to a pid that may have been given to another process
//! since.

const std = @import("std");
const lease = @import("lease.zig");

/// Every helper's unit starts with this; the data folder's tag and the computer's id follow, each as
/// 16 hex digits, with a `-` between.
pub const unit_prefix = "ravine-helper-";
pub const unit_suffix = ".scope";
/// The length of a unit's name without its suffix, as `systemd-run --unit=` takes it.
pub const name_len = unit_prefix.len + 16 + 1 + 16;
pub const unit_len = name_len + unit_suffix.len;

/// The unit of the helper of computer `id` of data folder `folder`.
pub fn unit(buf: *[unit_len]u8, folder: u64, id: u64) []const u8 {
    buf[0..unit_prefix.len].* = unit_prefix.*;
    lease.hex16(buf[unit_prefix.len..][0..16], folder);
    buf[unit_prefix.len + 16] = '-';
    lease.hex16(buf[unit_prefix.len + 17 ..][0..16], id);
    buf[name_len..].* = unit_suffix.*;
    return buf;
}

/// The programs the user's systemd is asked through, by their full paths.
pub const systemd_run = "/usr/bin/systemd-run";
pub const systemctl = "/usr/bin/systemctl";

/// The seconds a stopped scope's processes have to end after SIGTERM before they are killed.
pub const stop_timeout_s = 10;

/// The arguments `runArgv` puts before the helper's own.
pub const run_args = 9;

/// The arguments that run a program in the scope of computer `id` of data folder `folder`, the program's own to follow:
/// `argv` gets `systemd-run` and its options, built in `buf`. The `--` ends the options, so a
/// program's path is never read as one.
pub fn runArgv(folder: u64, id: u64, buf: []u8, argv: *[run_args][]const u8) error{NoSpaceLeft}![]const []const u8 {
    var u: [unit_len]u8 = undefined;
    const name = unit(&u, folder, id)[0..name_len];
    const unit_arg = try std.fmt.bufPrint(buf, "--unit={s}", .{name});
    const timeout_arg = try std.fmt.bufPrint(buf[unit_arg.len..], "--property=TimeoutStopSec={d}", .{stop_timeout_s});
    argv.* = .{
        systemd_run,
        "--user",
        "--scope",
        "--quiet",
        "--collect",
        unit_arg,
        "--property=KillMode=control-group",
        timeout_arg,
        "--",
    };
    return argv;
}

/// What the engine asks systemctl of a helper's scope.
pub const Command = enum {
    /// Stops the scope, ending every process left in it, and waits until it is stopped. Never
    /// proof that the helper is gone.
    stop,
    /// SIGKILL to every process of the scope, by its name: only for a helper wanted gone, once
    /// its deadline passed.
    kill,
};

/// The arguments of `cmd` for computer `id` of data folder `folder`: `argv` gets the program and its
/// arguments, built in `buf`.
pub fn argvOf(cmd: Command, folder: u64, id: u64, buf: *[unit_len]u8, argv: *[5][]const u8) []const []const u8 {
    argv[0] = systemctl;
    argv[1] = "--user";
    switch (cmd) {
        .stop => {
            argv[2] = "stop";
            argv[3] = unit(buf, folder, id);
            return argv[0..4];
        },
        .kill => {
            argv[2] = "kill";
            argv[3] = "--signal=SIGKILL";
            argv[4] = unit(buf, folder, id);
            return argv[0..5];
        },
    }
}

/// The arguments that ask the user's systemd for a scope that runs nothing: a program that ends
/// at once, in a scope of no name. Its exit status is 0 only when the scope was made, so it tells
/// whether helpers can be given theirs.
pub const probe_argv = [_][:0]const u8{ systemd_run, "--user", "--scope", "--quiet", "--collect", "--", "/usr/bin/true" };

/// Where `systemd-run` and `systemctl` find the user's systemd: `given`, the engine's own
/// `XDG_RUNTIME_DIR`, when it names a directory by its full path, else the one systemd makes
/// for user `uid` when they log in or linger.
pub fn runtimeDir(buf: []u8, given: ?[]const u8, uid: u32) error{NoSpaceLeft}![]const u8 {
    if (given) |dir| {
        if (std.fs.path.isAbsolute(dir) and std.mem.indexOfScalar(u8, dir, 0) == null) return std.fmt.bufPrint(buf, "{s}", .{dir});
    }
    return std.fmt.bufPrint(buf, "/run/user/{d}", .{uid});
}

/// The name of the variable that carries `runtimeDir` to the two programs.
pub const runtime_dir_var = "XDG_RUNTIME_DIR";

const testing = std.testing;

test "a unit names one computer of one data folder" {
    var buf: [unit_len]u8 = undefined;
    const u = unit(&buf, 0xdead_beef_0000_0001, 7);
    try testing.expectEqualStrings("ravine-helper-deadbeef00000001-0000000000000007.scope", u);
    var other: [unit_len]u8 = undefined;
    try testing.expect(!std.mem.eql(u8, u, unit(&other, 0xdead_beef_0000_0001, 8)));
    try testing.expect(!std.mem.eql(u8, u, unit(&other, 0xdead_beef_0000_0002, 7)));
}

test "a helper's scope is the user's, named by its computer, ends whole when stopped, and is collected" {
    var buf: [96]u8 = undefined;
    var argv: [run_args][]const u8 = undefined;
    const run = try runArgv(0xf0, 0xabc, &buf, &argv);
    try testing.expectEqual(@as(usize, run_args), run.len);
    const want = [_][]const u8{
        "/usr/bin/systemd-run",
        "--user",
        "--scope",
        "--quiet",
        "--collect",
        "--unit=ravine-helper-00000000000000f0-0000000000000abc",
        "--property=KillMode=control-group",
        "--property=TimeoutStopSec=10",
        "--",
    };
    for (want, run) |w, got| try testing.expectEqualStrings(w, got);
    // Never a service, which systemd would start itself, nor the system's manager.
    for (run) |a| {
        try testing.expect(!std.mem.eql(u8, a, "--system"));
        try testing.expect(!std.mem.startsWith(u8, a, "--property=KillMode=process"));
        try testing.expect(!std.mem.startsWith(u8, a, "--property=KillMode=none"));
    }
    // A buffer too small for the two options built in it is said so.
    var small: [40]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, runArgv(0xf0, 0xabc, &small, &argv));
}

test "systemctl is asked by unit, and a kill names the scope, never a pid" {
    var buf: [unit_len]u8 = undefined;
    var argv: [5][]const u8 = undefined;
    const kill = argvOf(.kill, 0xf0, 7, &buf, &argv);
    try testing.expectEqual(@as(usize, 5), kill.len);
    try testing.expectEqualStrings("/usr/bin/systemctl", kill[0]);
    try testing.expectEqualStrings("--user", kill[1]);
    try testing.expectEqualStrings("kill", kill[2]);
    try testing.expectEqualStrings("--signal=SIGKILL", kill[3]);
    try testing.expectEqualStrings("ravine-helper-00000000000000f0-0000000000000007.scope", kill[4]);
    var buf2: [unit_len]u8 = undefined;
    var argv2: [5][]const u8 = undefined;
    const stop = argvOf(.stop, 0xf0, 7, &buf2, &argv2);
    try testing.expectEqual(@as(usize, 4), stop.len);
    try testing.expectEqualStrings("stop", stop[2]);
    try testing.expectEqualStrings("ravine-helper-00000000000000f0-0000000000000007.scope", stop[3]);
}

test "the probe asks for a scope of the user's that runs nothing" {
    try testing.expectEqualStrings(systemd_run, probe_argv[0]);
    try testing.expectEqualStrings("--user", probe_argv[1]);
    try testing.expectEqualStrings("--scope", probe_argv[2]);
    try testing.expectEqualStrings("/usr/bin/true", probe_argv[probe_argv.len - 1]);
    for (probe_argv) |a| try testing.expect(!std.mem.startsWith(u8, a, "--unit"));
}

test "the user's systemd is looked for where the engine was told, else where systemd keeps it" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/run/user/1000", try runtimeDir(&buf, "/run/user/1000", 501));
    try testing.expectEqualStrings("/tmp/xdg", try runtimeDir(&buf, "/tmp/xdg", 1000));
    try testing.expectEqualStrings("/run/user/1000", try runtimeDir(&buf, null, 1000));
    // A value that names no directory by its full path is not one to look in.
    try testing.expectEqualStrings("/run/user/7", try runtimeDir(&buf, "", 7));
    try testing.expectEqualStrings("/run/user/7", try runtimeDir(&buf, "run/user/9", 7));
    var small: [8]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, runtimeDir(&small, "/run/user/1000", 1));
}
