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

extern "c" fn openpty(master: *sys.Fd, slave: *sys.Fd, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) c_int;

/// Opens a throwaway PTY pair whose slave is handed to `ssh -G` as stderr when our own stderr is
/// a terminal, so `Match exec "test -t 2"` evaluates identically to parent `ssh` without leaking
/// any bytes to the terminal.
fn openThrowawayPty() error{SpawnFailed}![2]sys.Fd {
    var ends: [2]sys.Fd = undefined;
    if (openpty(&ends[0], &ends[1], null, null, null) != 0) return error.SpawnFailed;
    errdefer for (ends) |end| sys.close(end);
    for (ends) |end| {
        if (c.fcntl(end, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.SpawnFailed;
    }
    sys.setNonBlocking(ends[0]) catch return error.SpawnFailed;
    var settings: sys.Termios = undefined;
    if (sys.tcgetattr(ends[1], &settings) != 0) return error.SpawnFailed;
    settings.oflag.OPOST = false;
    settings.lflag.ECHO = false;
    if (sys.tcsetattr(ends[1], .NOW, &settings) != 0) return error.SpawnFailed;
    return ends;
}

/// Drains any pending bytes from the throwaway PTY master so `ssh -G` (or a `Match exec` command)
/// can never block on a full PTY buffer. Sets `drain_fd.* = -1` once EOF/error ends the stream.
fn drainPty(drain_fd: *sys.Fd) void {
    const fd = drain_fd.*;
    if (fd < 0) return;
    var trash: [4096]u8 = undefined;
    while (true) {
        const rc = c.read(fd, &trash, trash.len);
        if (rc > 0) continue;
        if (rc == 0) {
            drain_fd.* = -1;
            return;
        }
        switch (c.errno(rc)) {
            .INTR => continue,
            .AGAIN => return,
            else => {
                drain_fd.* = -1;
                return;
            },
        }
    }
}

/// Collects `stdout_fd` into `out` until EOF before `deadline`, concurrently draining `drain_fd`
/// (when `>= 0`) so stderr output to the throwaway PTY can never deadlock the child.
fn collectWithDrain(stdout_fd: sys.Fd, drain_fd: *sys.Fd, out: []u8, deadline: socket.Deadline) proc.CollectError![]const u8 {
    var filled: usize = 0;
    while (true) {
        const rem = deadline.remainingMs() catch return error.ReadFailed;
        if (rem == 0) return error.TimedOut;
        var fds = [2]socket.PollFd{
            .{ .fd = stdout_fd, .events = socket.poll_in, .revents = 0 },
            .{ .fd = drain_fd.*, .events = socket.poll_in, .revents = 0 },
        };
        const ready = socket.pollMany(&fds, rem) catch return error.ReadFailed;
        if (ready == 0) continue;
        if (fds[1].revents != 0) {
            if (fds[1].revents & socket.poll_in != 0) drainPty(drain_fd);
            if (fds[1].revents & (c.POLL.HUP | c.POLL.ERR | c.POLL.NVAL) != 0) drain_fd.* = -1;
        }
        if (fds[0].revents != 0) {
            if (filled == out.len) {
                var one: [1]u8 = undefined;
                const n = sys.readSome(stdout_fd, &one) catch return error.ReadFailed;
                return if (n == 0) out[0..filled] else error.OutputTooLarge;
            }
            const n = sys.readSome(stdout_fd, out[filled..]) catch return error.ReadFailed;
            if (n == 0) return out[0..filled];
            filled += n;
        }
    }
}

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

    // Match parent `ssh`'s `isatty(2)` state so `Match exec "test -t 2"` cannot diverge between
    // live `ssh` and `ssh -G`, while keeping stderr completely isolated from the caller's terminal.
    var pty_master: sys.Fd = -1;
    var pty_slave: sys.Fd = -1;
    if (c.isatty(c.STDERR_FILENO) != 0) {
        const ends = openThrowawayPty() catch return error.SpawnFailed;
        pty_master = ends[0];
        pty_slave = ends[1];
    }
    defer if (pty_master >= 0) sys.close(pty_master);
    errdefer if (pty_slave >= 0) sys.close(pty_slave);

    const read_end, const write_end = sys.pipe() catch return error.SpawnFailed;
    defer sys.close(read_end);

    const started = proc.spawn(.{
        .path = ssh_path,
        .argv = @ptrCast(argv.ptr),
        .stdin = .dev_null,
        .stdout = .{ .fd = write_end },
        .stderr = if (pty_slave >= 0) .{ .fd = pty_slave } else .dev_null,
    });
    sys.close(write_end);
    if (pty_slave >= 0) {
        sys.close(pty_slave);
        pty_slave = -1;
    }
    const pid = started catch |err| return switch (err) {
        error.ExecFailed => error.Failed,
        error.SpawnFailed => error.SpawnFailed,
    };

    const deadline: socket.Deadline = socket.Deadline.afterMs(limit_ms) catch .{ .end_ns = 0 };
    var drain_fd: sys.Fd = pty_master;
    const collected = collectWithDrain(read_end, &drain_fd, out, deadline) catch |err| {
        _ = c.kill(pid, c.SIG.KILL);
        _ = proc.wait(pid);
        return switch (err) {
            error.OutputTooLarge => error.OutputTooLarge,
            error.TimedOut => error.TimedOut,
            error.ReadFailed => error.SpawnFailed,
        };
    };
    // Its output ended, and it may still be writing stderr or exiting.
    var pause_ms: u32 = 1;
    var waited: ?proc.Ended = null;
    while (true) {
        if (drain_fd >= 0) drainPty(&drain_fd);
        if (proc.tryWait(pid)) |e| {
            waited = e;
            break;
        }
        if (deadline.expired()) break;
        sys.sleepMs(pause_ms);
        pause_ms = @min(pause_ms * 2, 8);
    }
    const ended = waited orelse {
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

test "H2: ssh -G preserves stderr TTY parity for Match exec test -t 2 without leaking output" {
    var td = try io.testdir.make();
    defer td.remove();
    try io.testdir.writeFile(td.path(), "config",
        \\Match exec "test -t 2"
        \\  ForwardAgent yes
        \\Host main
        \\  ForwardAgent no
        \\
    );
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{td.path()});

    var master: sys.Fd = -1;
    var slave: sys.Fd = -1;
    try testing.expectEqual(@as(c_int, 0), openpty(&master, &slave, null, null, null));
    defer sys.close(master);
    defer sys.close(slave);

    const saved_stderr = c.fcntl(c.STDERR_FILENO, c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    try testing.expect(saved_stderr >= 0);
    defer {
        _ = c.dup2(saved_stderr, c.STDERR_FILENO);
        sys.close(saved_stderr);
    }
    try testing.expect(c.dup2(slave, c.STDERR_FILENO) >= 0);
    try testing.expect(c.isatty(c.STDERR_FILENO) != 0);

    var out: [32768]u8 = undefined;
    const got = try run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", cfg, "main" });
    try testing.expect(std.mem.indexOf(u8, got, "\nforwardagent yes\n") != null);
    // Nothing written to parent's PTY stderr.
    try testing.expect(!try socket.pollReadable(master, 0));

    // A noisy program that floods the throwaway PTY (>16 KiB) must be drained without deadlocking.
    var prog_buf: sys.PathBuf = undefined;
    const noisy = try io.remote.writeTestExecutable(
        td.path(),
        "noisy-ssh",
        "#!/bin/sh\nawk 'BEGIN{for(i=0;i<300;i++) printf \"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\\n\"}' >&2\nprintf 'host main\\n'\n",
        0o755,
        &prog_buf,
    );
    const noisy_out = try runWithin(testing.allocator, &out, noisy, &.{"main"}, 5000);
    try testing.expectEqualStrings("host main\n", noisy_out);
    try testing.expect(!try socket.pollReadable(master, 0));

    // When parent stderr is not a TTY (a pipe), Match exec "test -t 2" evaluates false.
    const pipe_fds = try sys.pipe();
    defer sys.close(pipe_fds[0]);
    defer sys.close(pipe_fds[1]);
    try testing.expect(c.dup2(pipe_fds[1], c.STDERR_FILENO) >= 0);
    try testing.expectEqual(@as(c_int, 0), c.isatty(c.STDERR_FILENO));
    const non_tty = try run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", cfg, "main" });
    try testing.expect(std.mem.indexOf(u8, non_tty, "\nforwardagent no\n") != null);
}
