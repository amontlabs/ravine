//! A `ravine` command run on another machine over ssh, with one end of a socket pair as its
//! standard input and output (`reaching-a-host`): the engine's relay, a computer's SSH relay, or
//! the store's commands. No port is opened and no socket file is forwarded: the bytes go through
//! the ssh session the user's own key signs in to, and stop when it does.
//!
//! ssh is run by its path with its arguments as an array, so no shell of this machine reads
//! them. It joins the command's words with spaces for the shell of the other machine, so each
//! word is held here to characters no shell reads as anything but themselves. Whatever the
//! user's settings say for the host, the session forwards no agent and no port.

const std = @import("std");
const sys = @import("sys.zig");
const hosts = @import("hosts.zig");

const c = std.c;

pub const Fd = sys.Fd;
pub const Pid = c.pid_t;

/// The ssh a session runs when the caller names no other.
pub const ssh_default: [:0]const u8 = "/usr/bin/ssh";

/// The options of every session, before the target: no terminal, no prompt, no agent or port
/// forwarded whatever the user's settings say, and a session that ends once the other machine
/// stops answering.
pub const fixed_options = [_][]const u8{
    "-T",
    "-o",
    "BatchMode=yes",
    "-o",
    "ExitOnForwardFailure=yes",
    "-o",
    "ServerAliveInterval=15",
    "-o",
    "ServerAliveCountMax=3",
    "-o",
    "ForwardAgent=no",
    "-o",
    "ClearAllForwardings=yes",
};

/// The most words of a command, and the most bytes of the whole command line.
pub const words_max = 8;
const text_max = 2048;
const argv_max = fixed_options.len + 2 + 1 + words_max + 2;

pub const SpawnError = error{
    /// The target, or a word of the command, is none a session is run with.
    BadWord,
    SpawnFailed,
};

/// A session that runs: this end of its socket pair, and the ssh that holds the other.
pub const Child = struct {
    fd: Fd,
    pid: Pid,
};

/// A session that runs with its standard error captured on a separate pipe.
pub const ChildWithStderr = struct {
    fd: Fd,
    stderr_fd: Fd,
    pid: Pid,
};

/// Whether the remote shell reads `word` as that one word and nothing else: letters, digits,
/// `.`, `_`, `-`, `/` and `=`.
pub fn safeWord(word: []const u8) bool {
    if (word.len == 0) return false;
    for (word) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-' or ch == '/' or ch == '=')) return false;
    }
    return true;
}

/// The arguments ssh is run with, each ended by a zero byte, in buffers of the caller.
const Argv = struct {
    text: [text_max]u8 = undefined,
    used: usize = 0,
    ptrs: [argv_max]?[*:0]const u8 = @splat(null),
    len: usize = 0,

    fn push(self: *Argv, word: []const u8) error{BadWord}!void {
        if (self.len + 1 >= self.ptrs.len or self.used + word.len + 1 > self.text.len) return error.BadWord;
        @memcpy(self.text[self.used .. self.used + word.len], word);
        self.text[self.used + word.len] = 0;
        self.ptrs[self.len] = @ptrCast(self.text[self.used..].ptr);
        self.len += 1;
        self.used += word.len + 1;
    }
};

/// Writes into `out` the arguments of the session that runs `command` on `target`, after the
/// program's own name: for a test to read what `spawn` runs.
pub fn arguments(out: *[argv_max][]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16, timeout_buf: *[32]u8) error{BadWord}![]const []const u8 {
    if (!hosts.validSshTarget(target)) return error.BadWord;
    if (command.len == 0 or command.len > words_max) return error.BadWord;
    for (command) |word| {
        if (!safeWord(word)) return error.BadWord;
    }
    var n: usize = 0;
    for (fixed_options) |o| {
        out[n] = o;
        n += 1;
    }
    out[n] = "-o";
    out[n + 1] = std.fmt.bufPrint(timeout_buf, "ConnectTimeout={d}", .{connect_timeout_s}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.BadWord,
    };
    out[n + 2] = target;
    n += 3;
    for (command) |word| {
        out[n] = word;
        n += 1;
    }
    return out[0..n];
}

/// Runs `command` on `target` through `ssh_path`, its standard input and output one end of a
/// socket pair, and returns the other end. Its standard error is this process's, so what ssh
/// says of a host it cannot reach, or a key it is refused with, reaches the user. The caller
/// ends the session with `reap`.
pub fn spawn(ssh_path: [:0]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16) SpawnError!Child {
    var words: [argv_max][]const u8 = undefined;
    var timeout_buf: [32]u8 = undefined;
    const args = try arguments(&words, target, command, connect_timeout_s, &timeout_buf);
    var argv: Argv = .{};
    try argv.push(ssh_path);
    for (args) |a| try argv.push(a);

    return run(ssh_path, @ptrCast(&argv.ptrs));
}

/// Like `spawn`, but redirects the child's standard error to a separate pipe so the caller can
/// inspect diagnostic output without mixing it into standard output.
pub fn spawnWithStderr(ssh_path: [:0]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16) SpawnError!ChildWithStderr {
    var words: [argv_max][]const u8 = undefined;
    var timeout_buf: [32]u8 = undefined;
    const args = try arguments(&words, target, command, connect_timeout_s, &timeout_buf);
    var argv: Argv = .{};
    try argv.push(ssh_path);
    for (args) |a| try argv.push(a);

    return runWithStderr(ssh_path, @ptrCast(&argv.ptrs));
}

/// Runs the program at `path` with `argv`, its standard input and output one end of a socket
/// pair, and returns the other end. No shell reads `argv`.
pub fn run(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) error{SpawnFailed}!Child {
    var ends: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends) != 0) return error.SpawnFailed;
    // Neither end is kept by a program another thread starts meanwhile: a copy of ssh's end held
    // there would keep this end from ever reading the session's end.
    for (ends) |end| {
        if (c.fcntl(end, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) {
            sys.close(ends[0]);
            sys.close(ends[1]);
            return error.SpawnFailed;
        }
    }
    if (sys.is_darwin) {
        // A write to a session that ended is an error to read, not a signal.
        const one: c_int = 1;
        _ = c.setsockopt(ends[0], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    const pid = c.fork();
    if (pid < 0) {
        sys.close(ends[0]);
        sys.close(ends[1]);
        return error.SpawnFailed;
    }
    if (pid == 0) child(ends[1], path, argv);
    sys.close(ends[1]);
    return .{ .fd = ends[0], .pid = pid };
}

/// Runs the program at `path` with `argv`, its standard input and output one end of a socket
/// pair and its standard error on a separate pipe. No shell reads `argv`.
pub fn runWithStderr(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) error{SpawnFailed}!ChildWithStderr {
    var ends: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends) != 0) return error.SpawnFailed;
    var err_pipe: [2]Fd = undefined;
    if (c.pipe(&err_pipe) != 0) {
        sys.close(ends[0]);
        sys.close(ends[1]);
        return error.SpawnFailed;
    }
    for ([_]Fd{ ends[0], ends[1], err_pipe[0], err_pipe[1] }) |fd| {
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) {
            sys.close(ends[0]);
            sys.close(ends[1]);
            sys.close(err_pipe[0]);
            sys.close(err_pipe[1]);
            return error.SpawnFailed;
        }
    }
    if (sys.is_darwin) {
        const one: c_int = 1;
        _ = c.setsockopt(ends[0], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    const pid = c.fork();
    if (pid < 0) {
        sys.close(ends[0]);
        sys.close(ends[1]);
        sys.close(err_pipe[0]);
        sys.close(err_pipe[1]);
        return error.SpawnFailed;
    }
    if (pid == 0) childWithStderr(ends[1], err_pipe[1], path, argv);
    sys.close(ends[1]);
    sys.close(err_pipe[1]);
    return .{ .fd = ends[0], .stderr_fd = err_pipe[0], .pid = pid };
}

/// In the child: the socket as input and output, `err_end` as standard error, no other
/// descriptor, then ssh. Only calls that are safe between `fork` and `exec`.
fn childWithStderr(end: Fd, err_end: Fd, path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) noreturn {
    var err_src = err_end;
    if (err_src == 0 or err_src == 1) {
        err_src = c.fcntl(err_src, c.F.DUPFD, @as(c_int, 3));
        if (err_src < 0) c._exit(126);
    }
    if (c.dup2(end, 0) < 0 or c.dup2(end, 1) < 0 or c.dup2(err_src, 2) < 0) c._exit(126);
    var fd: Fd = 3;
    while (fd < 1024) : (fd += 1) _ = c.close(fd);
    _ = c.execve(path.ptr, argv, c.environ);
    c._exit(127);
}

/// In the child: the socket as input and output, this process's error output kept, no other
/// descriptor, then ssh. Only calls that are safe between `fork` and `exec`.
fn child(end: Fd, path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) noreturn {
    if (c.dup2(end, 0) < 0 or c.dup2(end, 1) < 0) c._exit(126);
    var fd: Fd = 3;
    while (fd < 1024) : (fd += 1) _ = c.close(fd);
    _ = c.execve(path.ptr, argv, c.environ);
    c._exit(127);
}

/// How long a session asked to stop is waited for before it is killed.
const stop_wait_ms = 2000;

/// What a session ended with: its exit code, or none when a signal ended it or it was no child
/// of this process any more.
pub const Ended = union(enum) {
    exited: u8,
    signalled,
    gone,
};

fn endedOf(status: c_int) Ended {
    const st: u32 = @bitCast(status);
    if (c.W.IFEXITED(st)) return .{ .exited = c.W.EXITSTATUS(st) };
    return .signalled;
}

/// Waits for the session `pid` to end by itself, as one does once its end of the socket is
/// closed or its command is done.
pub fn wait(pid: Pid) Ended {
    var status: c_int = 0;
    while (true) {
        const rc = c.waitpid(pid, &status, 0);
        if (rc == pid) return endedOf(status);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            // No child of this process: another part of it took its exit already.
            else => return .gone,
        };
    }
}

/// Ends the session `pid` and takes its exit, so that no ssh is left behind, running or as a
/// zombie: it is asked to stop, and killed when it has not within `stop_wait_ms`. The caller
/// closed its end of the socket first.
pub fn reap(pid: Pid) void {
    _ = c.kill(pid, c.SIG.TERM);
    var waited: u32 = 0;
    while (waited < stop_wait_ms) {
        var status: c_int = 0;
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        if (rc == pid) return;
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return,
        };
        sys.sleepMs(5);
        waited += 5;
    }
    _ = c.kill(pid, c.SIG.KILL);
    _ = wait(pid);
}

const testing = std.testing;

test "a session forwards nothing, asks nothing, and runs the command's words after the target" {
    var words: [argv_max][]const u8 = undefined;
    var timeout_buf: [32]u8 = undefined;
    const args = try arguments(&words, "me@devbox", &.{ "ravine", "engine", "relay", "--data", "/srv/ravine" }, 10, &timeout_buf);
    const want = [_][]const u8{
        "-T",
        "-o",
        "BatchMode=yes",
        "-o",
        "ExitOnForwardFailure=yes",
        "-o",
        "ServerAliveInterval=15",
        "-o",
        "ServerAliveCountMax=3",
        "-o",
        "ForwardAgent=no",
        "-o",
        "ClearAllForwardings=yes",
        "-o",
        "ConnectTimeout=10",
        "me@devbox",
        "ravine",
        "engine",
        "relay",
        "--data",
        "/srv/ravine",
    };
    try testing.expectEqual(want.len, args.len);
    for (want, args) |w, a| try testing.expectEqualStrings(w, a);
}

test "a target ssh would read as an option, or a word a shell would read as more, runs nothing" {
    var words: [argv_max][]const u8 = undefined;
    var timeout_buf: [32]u8 = undefined;
    for ([_][]const u8{ "-oProxyCommand=evil", "", "host name", "host;id" }) |target| {
        try testing.expectError(error.BadWord, arguments(&words, target, &.{"ravine"}, 10, &timeout_buf));
        try testing.expectError(error.BadWord, spawn(ssh_default, target, &.{"ravine"}, 10));
    }
    for ([_][]const u8{ "", "a b", "$(id)", "a;b", "a|b", "a&b", "`id`", "a'b", "a\"b", "a\\b", "a\nb", "a*", "~", "a>b", "a<b", "#" }) |word| {
        try testing.expectError(error.BadWord, arguments(&words, "devbox", &.{ "ravine", word }, 10, &timeout_buf));
    }
    try testing.expectError(error.BadWord, arguments(&words, "devbox", &.{}, 10, &timeout_buf));
    try testing.expectError(error.BadWord, arguments(&words, "devbox", &@as([words_max + 1][]const u8, @splat("w")), 10, &timeout_buf));
}

/// A program for a test to run in place of ssh: a script that drops ssh's options and the
/// target and runs `body` with the command's words as its arguments.
pub fn writeFakeSsh(dir: [:0]const u8, name: []const u8, body: []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    const path = try sys.pathZ(buf, "{s}/{s}", .{ dir, name });
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, "#!/bin/sh\nwhile [ $# -gt 0 ]; do\n  case \"$1\" in\n    -T) shift ;;\n    -o) shift 2 ;;\n    *) break ;;\n  esac\ndone\nRAVINE_TARGET=\"$1\"\nshift\n");
    try sys.writeAll(fd, body);
    try sys.writeAll(fd, "\n");
    try sys.chmod(path, 0o700);
    return path;
}

test "a session's bytes go both ways, and its end is taken: no process is left" {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-remote-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    var path_buf: sys.PathBuf = undefined;
    // The command's words are what the script is run with: it answers with them, then echoes.
    const fake = try writeFakeSsh(dir, "ssh", "echo \"$RAVINE_TARGET $*\"\nexec cat", &path_buf);
    defer {
        sys.unlink(fake) catch {};
        sys.rmdir(dir) catch {};
    }
    const session = try spawn(fake, "me@devbox", &.{ "ravine", "engine", "relay" }, 5);
    const want = "me@devbox ravine engine relay\n";
    var got: [want.len]u8 = undefined;
    try testing.expectEqual(want.len, try sys.readFull(session.fd, &got));
    try testing.expectEqualStrings(want, &got);
    try sys.writeAll(session.fd, "ping");
    var echoed: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), try sys.readFull(session.fd, &echoed));
    try testing.expectEqualStrings("ping", &echoed);
    sys.close(session.fd);
    reap(session.pid);
    // Its exit was taken: the system knows no such child any more.
    var status: c_int = 0;
    try testing.expectEqual(@as(c_int, -1), c.waitpid(session.pid, &status, c.W.NOHANG));
    try testing.expectEqual(c.E.CHILD, c.errno(@as(c_int, -1)));
}

test "a session that ends by itself gives its exit code" {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-remote-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    var path_buf: sys.PathBuf = undefined;
    const fake = try writeFakeSsh(dir, "ssh", "exit 7", &path_buf);
    defer {
        sys.unlink(fake) catch {};
        sys.rmdir(dir) catch {};
    }
    const session = try spawn(fake, "devbox", &.{"ravine"}, 5);
    var one: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try sys.readFull(session.fd, &one));
    sys.close(session.fd);
    switch (wait(session.pid)) {
        .exited => |code| try testing.expectEqual(@as(u8, 7), code),
        .signalled, .gone => return error.TestUnexpectedResult,
    }
}

test "spawnWithStderr separates child stdout and stderr cleanly" {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-remote-err-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    var path_buf: sys.PathBuf = undefined;
    const fake = try writeFakeSsh(dir, "ssh", "printf 'out-line\\n'; printf 'err-line\\n' >&2; exit 2", &path_buf);
    defer {
        sys.unlink(fake) catch {};
        sys.rmdir(dir) catch {};
    }
    const session = try spawnWithStderr(fake, "devbox", &.{"ravine"}, 5);
    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    const out_n = try sys.readFull(session.fd, &out_buf);
    const err_n = try sys.readFull(session.stderr_fd, &err_buf);
    try testing.expectEqualStrings("out-line\n", out_buf[0..out_n]);
    try testing.expectEqualStrings("err-line\n", err_buf[0..err_n]);
    sys.close(session.fd);
    sys.close(session.stderr_fd);
    switch (wait(session.pid)) {
        .exited => |code| try testing.expectEqual(@as(u8, 2), code),
        .signalled, .gone => return error.TestUnexpectedResult,
    }
}
