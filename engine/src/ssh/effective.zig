//! The settings ssh would use for a command line, as `ssh -G` prints them. The settings of a
//! connection come from the managed entry, the user's own files, the system's file, and every
//! option on the command line, and only ssh knows how they add up (the first value of an option
//! wins, `SendEnv` adds up, `-o` beats a file). So the check asks it, with the same arguments.
//!
//! The program runs by its path, with its arguments as an array: no shell reads them. Its input
//! is `/dev/null` and its error output is thrown away, so that nothing it says can reach the
//! connection `ravine proxy` is part of. Its output is read to a buffer of a size given, and a
//! program that says more, or takes longer than `wait_ms`, is stopped and refused.

const std = @import("std");
const io = @import("io");

const c = std.c;
const socket = io.socket;
const sys = io.sys;
const proc = io.proc;

/// How long `ssh -G` may take. It reads files and runs no connection: an instant.
pub const wait_ms = 10_000;
/// The most arguments and the most bytes of them taken.
pub const args_max = 600;
pub const args_bytes_max = 192 * 1024;

pub const Error = error{
    /// More arguments than `args_max`, or more bytes than `args_bytes_max`.
    TooManyArguments,
    SpawnFailed,
    /// ssh printed more than the buffer holds.
    OutputTooLarge,
    TimedOut,
    /// ssh ended with a failure, or by a signal: its output is no settings.
    Failed,
    OutOfMemory,
};

/// Runs `ssh_path -G args...` and returns what it printed, in `out`.
pub fn run(gpa: std.mem.Allocator, out: []u8, ssh_path: [:0]const u8, args: []const []const u8) Error![]const u8 {
    return runWithin(gpa, out, ssh_path, args, wait_ms);
}

fn runWithin(gpa: std.mem.Allocator, out: []u8, ssh_path: [:0]const u8, args: []const []const u8, limit_ms: u32) Error![]const u8 {
    if (args.len > args_max) return error.TooManyArguments;
    var bytes: usize = 0;
    for (args) |a| bytes += a.len + 1;
    if (bytes > args_bytes_max) return error.TooManyArguments;

    // argv: the program's name, `-G`, then every argument, each ended by a zero byte.
    const argv = try gpa.alloc(?[*:0]const u8, args.len + 3);
    defer gpa.free(argv);
    const text = try gpa.alloc(u8, bytes + 1);
    defer gpa.free(text);
    argv[0] = ssh_path.ptr;
    argv[1] = "-G";
    var at: usize = 0;
    for (args, 0..) |a, i| {
        @memcpy(text[at .. at + a.len], a);
        text[at + a.len] = 0;
        argv[i + 2] = @ptrCast(text[at..].ptr);
        at += a.len + 1;
    }
    argv[args.len + 2] = null;

    const read_end, const write_end = sys.pipe() catch return error.SpawnFailed;
    defer sys.close(read_end);
    const started = proc.spawn(.{
        .path = ssh_path,
        .argv = @ptrCast(argv.ptr),
        .stdin = .dev_null,
        .stdout = .{ .fd = write_end },
        .stderr = .dev_null,
    });
    sys.close(write_end);
    const pid = started catch |err| return switch (err) {
        error.ExecFailed => error.Failed,
        error.SpawnFailed => error.SpawnFailed,
    };

    const deadline: socket.Deadline = socket.Deadline.afterMs(limit_ms) catch .{ .end_ns = 0 };
    const collected = proc.collectFixed(read_end, out, limit_ms) catch |err| {
        _ = c.kill(pid, c.SIG.KILL);
        _ = proc.wait(pid);
        return switch (err) {
            error.OutputTooLarge => error.OutputTooLarge,
            error.TimedOut => error.TimedOut,
            error.ReadFailed => error.SpawnFailed,
        };
    };
    // Its output ended, and it may still be there.
    const ended = proc.waitUntil(pid, deadline) orelse {
        _ = c.kill(pid, c.SIG.KILL);
        _ = proc.wait(pid);
        return error.TimedOut;
    };
    return switch (ended) {
        .exited => |code| if (code == 0) collected else error.Failed,
        .signalled, .gone => error.Failed,
    };
}

const testing = std.testing;

test "the settings of a command line are what ssh prints with -G" {
    var out: [16384]u8 = undefined;
    const got = try run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", "/dev/null", "-o", "ForwardAgent=yes", "main" });
    try testing.expect(std.mem.indexOf(u8, got, "\nforwardagent yes\n") != null);
    try testing.expect(std.mem.startsWith(u8, got, "host main\n"));
    // Its error output is not part of what it says.
    try testing.expect(std.mem.indexOf(u8, got, "Pseudo-terminal") == null);
}

test "a program that fails, says too much, or cannot be run is refused" {
    var out: [16384]u8 = undefined;
    // An option ssh refuses: the failure, with nothing of the output taken.
    try testing.expectError(error.Failed, run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-o", "NoSuchOption=1", "main" }));
    // `-V` prints the version on the error output and exits at once: no setting at all, which
    // the check then refuses for the settings it misses.
    try testing.expectEqual(@as(usize, 0), (try run(testing.allocator, &out, "/usr/bin/ssh", &.{"-V"})).len);
    var small: [64]u8 = undefined;
    try testing.expectError(error.OutputTooLarge, run(testing.allocator, &small, "/usr/bin/ssh", &.{ "-F", "/dev/null", "main" }));
    try testing.expectError(error.Failed, run(testing.allocator, &out, "/nonexistent/ssh", &.{"main"}));
}

test "a program that ends its output and stays is stopped once its time passed" {
    var td = try io.testdir.make();
    defer td.remove();
    var path_buf: sys.PathBuf = undefined;
    const program = try io.remote.writeTestExecutable(td.path(), "ssh", "#!/bin/sh\nexec >/dev/null\nexec sleep 20\n", 0o755, &path_buf);
    var out: [64]u8 = undefined;
    try testing.expectError(error.TimedOut, runWithin(testing.allocator, &out, program, &.{"main"}, 300));
}

test "no shell reads an argument: a command in it is only text" {
    var out: [16384]u8 = undefined;
    const got = try run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", "/dev/null", "-o", "SetEnv=A=$(id);|&`touch/tmp/ravine-ssh-injected`", "main" });
    try testing.expect(std.mem.indexOf(u8, got, "setenv A=$(id);|&`touch/tmp/ravine-ssh-injected`") != null);
    try testing.expect(std.c.access("/tmp/ravine-ssh-injected", 0) != 0);
}

test "too many arguments, or too many bytes of them, are refused before anything runs" {
    var out: [64]u8 = undefined;
    const too_many = args_max + 1;
    const many: [too_many][]const u8 = @splat("x");
    try testing.expectError(error.TooManyArguments, run(testing.allocator, &out, "/usr/bin/ssh", &many));
    const big = try testing.allocator.alloc(u8, args_bytes_max);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    try testing.expectError(error.TooManyArguments, run(testing.allocator, &out, "/usr/bin/ssh", &.{big}));
}
