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
const proc = @import("proc.zig");
const socket = @import("socket.zig");

const c = std.c;

pub const Fd = sys.Fd;
pub const Pid = proc.Pid;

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

const Argv = proc.Argv(argv_max - 1, text_max);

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

fn buildArgv(argv: *Argv, ssh_path: [:0]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16) error{BadWord}!void {
    var words: [argv_max][]const u8 = undefined;
    var timeout_buf: [32]u8 = undefined;
    const args = try arguments(&words, target, command, connect_timeout_s, &timeout_buf);
    argv.push(ssh_path) catch return error.BadWord;
    for (args) |a| argv.push(a) catch return error.BadWord;
}

/// Runs `command` on `target` through `ssh_path`, its standard input and output one end of a
/// socket pair, and returns the other end. Its standard error is this process's, so what ssh
/// says of a host it cannot reach, or a key it is refused with, reaches the user. The caller
/// ends the session with `reap`.
pub fn spawn(ssh_path: [:0]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16) SpawnError!Child {
    var argv: Argv = .{};
    try buildArgv(&argv, ssh_path, target, command, connect_timeout_s);
    return run(ssh_path, argv.ptr());
}

/// Like `spawn`, but redirects the child's standard error to a separate pipe so the caller can
/// inspect diagnostic output without mixing it into standard output.
pub fn spawnWithStderr(ssh_path: [:0]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16) SpawnError!ChildWithStderr {
    var argv: Argv = .{};
    try buildArgv(&argv, ssh_path, target, command, connect_timeout_s);
    return runWithStderr(ssh_path, argv.ptr());
}

/// Forks a child process under the process-wide `fork_lock` so no sibling thread holds an open
/// writable descriptor to a newly created test script across `fork()`.
pub fn forkChild() Pid {
    return proc.forkChild();
}

fn makeSocketPair() error{SpawnFailed}![2]Fd {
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
    return ends;
}

/// Runs the program at `path` with `argv`, its standard input and output one end of a socket
/// pair, and returns the other end. No shell reads `argv`.
pub fn run(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) error{SpawnFailed}!Child {
    const ends = try makeSocketPair();
    const pid = proc.spawn(.{
        .path = path,
        .argv = argv,
        .stdin = .{ .fd = ends[1] },
        .stdout = .{ .fd = ends[1] },
        .stderr = .inherit,
    }) catch {
        sys.close(ends[0]);
        sys.close(ends[1]);
        return error.SpawnFailed;
    };
    sys.close(ends[1]);
    return .{ .fd = ends[0], .pid = pid };
}

/// Runs the program at `path` with `argv`, its standard input and output one end of a socket
/// pair and its standard error on a separate pipe. No shell reads `argv`.
pub fn runWithStderr(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) error{SpawnFailed}!ChildWithStderr {
    const ends = try makeSocketPair();
    errdefer {
        sys.close(ends[0]);
        sys.close(ends[1]);
    }
    var err_pipe: [2]Fd = undefined;
    if (c.pipe(&err_pipe) != 0) return error.SpawnFailed;
    for (err_pipe) |fd| {
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) {
            sys.close(err_pipe[0]);
            sys.close(err_pipe[1]);
            return error.SpawnFailed;
        }
    }
    const pid = proc.spawn(.{
        .path = path,
        .argv = argv,
        .stdin = .{ .fd = ends[1] },
        .stdout = .{ .fd = ends[1] },
        .stderr = .{ .fd = err_pipe[1] },
    }) catch {
        sys.close(err_pipe[0]);
        sys.close(err_pipe[1]);
        return error.SpawnFailed;
    };
    sys.close(ends[1]);
    sys.close(err_pipe[1]);
    return .{ .fd = ends[0], .stderr_fd = err_pipe[0], .pid = pid };
}

/// How long a session asked to stop is waited for before it is killed.
const stop_wait_ms = 2000;

/// What a session ended with: its exit code, or none when a signal ended it or it was no child
/// of this process any more.
pub const Ended = proc.Ended;

/// Waits for the session `pid` to end by itself, as one does once its end of the socket is
/// closed or its command is done.
pub fn wait(pid: Pid) Ended {
    return proc.wait(pid);
}

/// Ends the session `pid` and takes its exit, so that no ssh is left behind, running or as a
/// zombie: it is asked to stop, and killed when it has not within `stop_wait_ms`. The caller
/// closed its end of the socket first.
pub fn reap(pid: Pid) void {
    proc.reap(pid, stop_wait_ms, false);
}

/// Options for `runBounded`.
pub const BoundedOpts = struct {
    connect_timeout_s: u16 = 10,
    /// The whole session's time, in ms (`null` derives `(connect_timeout_s + 20) * 1000`).
    total_timeout_ms: ?u32 = null,
    input: []const u8 = "",
    stdout_max: usize = 64 * 1024,
    /// When non-zero, captures stderr separately up to this many bytes; when 0, inherits stderr.
    stderr_max: usize = 0,
};

/// Outcome of `runBounded`: stdout (and optional stderr), truncation/send flags, and exit status.
pub const BoundedResult = struct {
    stdout: []u8,
    stderr: []u8,
    cut: bool,
    sent: bool,
    timed_out: bool,
    ended: Ended,

    pub fn deinit(self: *const BoundedResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// One stream of a session read without waiting, its first `max` bytes kept.
const Capture = struct {
    fd: Fd,
    max: usize,
    open: bool,
    /// It said more than `max` bytes.
    cut: bool = false,
    text: std.ArrayList(u8) = .empty,

    /// Reads once what is there: a stream that never falls silent is left between two reads, so
    /// that the caller sees its deadline.
    fn take(self: *Capture, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        var buf: [16 * 1024]u8 = undefined;
        const got = (socket.recvSome(self.fd, &buf) catch |err| switch (err) {
            error.RecvFailed => 0,
        }) orelse return;
        if (got == 0) self.open = false;
        const room = self.max - self.text.items.len;
        if (got > room) self.cut = true;
        try self.text.appendSlice(gpa, buf[0..@min(got, room)]);
    }
};

/// Runs `command` on `target` over `ssh_path`, its input written while its output is read, and
/// both bounded. The deadline holds for the whole of it: a session still there when it passes,
/// its streams open or closed, is ended. Returns `null` if spawning fails.
pub fn runBounded(
    gpa: std.mem.Allocator,
    ssh_path: [:0]const u8,
    target: []const u8,
    command: []const []const u8,
    opts: BoundedOpts,
) error{OutOfMemory}!?BoundedResult {
    const capture_stderr = opts.stderr_max > 0;
    const total_ms = opts.total_timeout_ms orelse (@as(u32, opts.connect_timeout_s) + 20) * 1000;
    const deadline = socket.Deadline.afterMs(total_ms) catch return null;
    const session: ChildWithStderr = if (capture_stderr)
        spawnWithStderr(ssh_path, target, command, opts.connect_timeout_s) catch return null
    else plain: {
        const s = spawn(ssh_path, target, command, opts.connect_timeout_s) catch return null;
        break :plain .{ .fd = s.fd, .stderr_fd = -1, .pid = s.pid };
    };
    var out: Capture = .{ .fd = session.fd, .max = opts.stdout_max, .open = true };
    errdefer out.text.deinit(gpa);
    var said: Capture = .{ .fd = session.stderr_fd, .max = opts.stderr_max, .open = capture_stderr };
    errdefer said.text.deinit(gpa);

    var sent = true;
    const timed_out = timed_out: {
        errdefer reap(session.pid);
        defer {
            sys.close(session.fd);
            if (capture_stderr) sys.close(session.stderr_fd);
        }
        break :timed_out !try converse(gpa, deadline, opts.input, &sent, &out, &said);
    };
    const ended: ?Ended = if (timed_out) null else proc.waitUntil(session.pid, deadline);
    if (ended == null) reap(session.pid);

    const stdout = try out.text.toOwnedSlice(gpa);
    errdefer gpa.free(stdout);
    return .{
        .stdout = stdout,
        .stderr = try said.text.toOwnedSlice(gpa),
        .cut = out.cut,
        .sent = sent,
        .timed_out = ended == null,
        .ended = ended orelse .signalled,
    };
}

/// Writes `input` to the session and reads `out` and `said` until all three are done. False when
/// the deadline passed first. `sent` is false once the session took no more of the input.
fn converse(gpa: std.mem.Allocator, deadline: socket.Deadline, input: []const u8, sent: *bool, out: *Capture, said: *Capture) error{OutOfMemory}!bool {
    for ([_]*const Capture{ out, said }) |stream| {
        if (stream.open) sys.setNonBlocking(stream.fd) catch |err| switch (err) {
            // It is read only once `poll` says it has something.
            error.NonBlockingFailed => {},
        };
    }
    var left = input;
    var writing = left.len > 0;
    if (!writing) _ = c.shutdown(out.fd, c.SHUT.WR);
    while (writing or out.open or said.open) {
        const wait_ms = deadline.remainingMs() catch return false;
        if (wait_ms == 0) return false;
        const events = (if (out.open) socket.poll_in else 0) | (if (writing) socket.poll_out else 0);
        // `poll` passes over a descriptor below 0.
        var fds = [_]socket.PollFd{
            .{ .fd = if (events != 0) out.fd else -1, .events = events, .revents = 0 },
            .{ .fd = if (said.open) said.fd else -1, .events = socket.poll_in, .revents = 0 },
        };
        _ = socket.pollMany(&fds, wait_ms) catch return true;
        if (writing and fds[0].revents & ~socket.poll_in != 0) {
            if (socket.sendSome(out.fd, left)) |wrote| {
                left = left[wrote..];
                if (left.len == 0) {
                    writing = false;
                    _ = c.shutdown(out.fd, c.SHUT.WR);
                }
            } else |err| switch (err) {
                error.SendFailed => {
                    writing = false;
                    sent.* = false;
                },
            }
        }
        if (out.open and fds[0].revents & ~socket.poll_out != 0) try out.take(gpa);
        if (said.open and fds[1].revents != 0) try said.take(gpa);
    }
    return true;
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

const fake_ssh_preamble =
    "#!/bin/sh\n" ++
    "while [ $# -gt 0 ]; do\n" ++
    "  case \"$1\" in\n" ++
    "    -T) shift ;;\n" ++
    "    -o) shift 2 ;;\n" ++
    "    *) break ;;\n" ++
    "  esac\n" ++
    "done\n" ++
    "RAVINE_TARGET=\"$1\"\n" ++
    "shift\n";

/// On macOS, the first `execve` of every newly written executable script pays ~140ms of kernel
/// policy scanning. Routing test scripts through a single process-wide executable trampoline
/// symlinked at each script's path pays that scan once per test binary while keeping each script's
/// `$0`, arguments, and directory contents identical.
const Trampoline = struct {
    var lock: sys.Mutex = .{};
    var ready: bool = false;
    var owner_pid: c.pid_t = 0;
    var root_buf: sys.PathBuf = undefined;
    var root_len: usize = 0;
    var run_buf: sys.PathBuf = undefined;
    var run_len: usize = 0;

    extern "c" fn atexit(func: *const fn () callconv(.c) void) c_int;

    fn root() [:0]const u8 {
        return root_buf[0..root_len :0];
    }

    fn run() [:0]const u8 {
        return run_buf[0..run_len :0];
    }

    fn tempBase() []const u8 {
        const raw = if (c.getenv("ATELIER_TMP")) |d|
            std.mem.trimEnd(u8, std.mem.span(d), "/")
        else if (c.getenv("TMPDIR")) |d|
            std.mem.trimEnd(u8, std.mem.span(d), "/")
        else
            "/tmp";
        return if (raw.len > 0 and raw[0] == '/' and raw.len < sys.path_max / 2) raw else "/tmp";
    }

    fn ensure() !void {
        lock.lock();
        defer lock.unlock();
        if (ready) return;
        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const pid = c.getpid();
        const r = try sys.pathZ(&root_buf, "{s}/ravine-sh-{d}-{x}", .{ tempBase(), pid, std.mem.readInt(u32, &rnd, .little) });
        try sys.mkdirExclusive(r);
        errdefer _ = c.rmdir(r.ptr);
        var b_buf: sys.PathBuf = undefined;
        const b = try sys.pathZ(&b_buf, "{s}/b", .{r});
        try sys.mkdirPrivate(b);
        errdefer _ = c.rmdir(b.ptr);
        const run_path = try sys.pathZ(&run_buf, "{s}/run", .{r});
        errdefer _ = c.unlink(run_path.ptr);
        {
            proc.fork_lock.lock();
            defer proc.fork_lock.unlock();
            {
                const fd = try sys.open(run_path, .write_create);
                defer sys.close(fd);
                var script_buf: [sys.path_max * 2 + 128]u8 = undefined;
                const script = std.fmt.bufPrint(
                    &script_buf,
                    "#!/bin/sh\ncase \"$0\" in\n  /private/tmp/*|/private/var/*) . \"{0s}/b${{0#/private}}\" ;;\n  *) . \"{0s}/b$0\" ;;\nesac\n",
                    .{r},
                ) catch |err| switch (err) {
                    error.NoSpaceLeft => return error.NameTooLong,
                };
                try sys.writeAll(fd, script);
            }
            try sys.chmod(run_path, 0o700);
        }
        owner_pid = pid;
        root_len = r.len;
        run_len = run_path.len;
        _ = atexit(cleanupAtExit);
        ready = true;
    }

    fn cleanupAtExit() callconv(.c) void {
        if (root_len == 0 or c.getpid() != owner_pid) return;
        sys.removeTreeQuiet(std.heap.page_allocator, root_buf[0..root_len :0], 64);
    }

    fn ensureParentDirs(body_path: [:0]const u8, start: usize) !void {
        var i: usize = start;
        while (i < body_path.len) : (i += 1) {
            if (body_path[i] != '/' or i == start) continue;
            var sub_buf: sys.PathBuf = undefined;
            @memcpy(sub_buf[0..i], body_path[0..i]);
            sub_buf[i] = 0;
            const sub: [:0]const u8 = sub_buf[0..i :0];
            if (c.mkdir(sub.ptr, 0o700) != 0) {
                if (c.errno(@as(c_int, -1)) != .EXIST) return error.WriteFailed;
            }
        }
    }
};

fn isPlainShScript(chunks: []const []const u8) bool {
    const prefix = "#!/bin/sh\n";
    var matched: usize = 0;
    for (chunks) |chunk| {
        const take = @min(chunk.len, prefix.len - matched);
        if (!std.mem.eql(u8, chunk[0..take], prefix[matched .. matched + take])) return false;
        matched += take;
        if (matched == prefix.len) return true;
    }
    return false;
}

fn writeDirectUnderForkLock(path: [:0]const u8, mode: c.mode_t, chunks: []const []const u8) !void {
    proc.fork_lock.lock();
    defer proc.fork_lock.unlock();
    {
        const fd = try sys.open(path, .write_create);
        defer sys.close(fd);
        for (chunks) |chunk| try sys.writeAll(fd, chunk);
    }
    try sys.chmod(path, mode);
}

fn writeTestScriptChunks(dir: [:0]const u8, name: []const u8, mode: c.mode_t, chunks: []const []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    const dir_clean = std.mem.trimEnd(u8, dir, "/");
    const path = try sys.pathZ(buf, "{s}/{s}", .{ dir_clean, name });
    if (sys.is_darwin and path.len > 0 and path[0] == '/' and (mode & 0o111) != 0 and isPlainShScript(chunks)) {
        try Trampoline.ensure();
        const norm: []const u8 = if (std.mem.startsWith(u8, path, "/private/tmp/") or std.mem.startsWith(u8, path, "/private/var/"))
            path["/private".len..]
        else
            path;
        if (Trampoline.root_len + 2 + norm.len < sys.path_max) {
            var body_buf: sys.PathBuf = undefined;
            const body_path = try sys.pathZ(&body_buf, "{s}/b{s}", .{ Trampoline.root(), norm });
            try Trampoline.ensureParentDirs(body_path, Trampoline.root_len + 2);
            {
                const fd = try sys.open(body_path, .write_create);
                defer sys.close(fd);
                for (chunks) |chunk| try sys.writeAll(fd, chunk);
            }
            if (c.symlink(Trampoline.run().ptr, path.ptr) != 0) {
                if (c.errno(@as(c_int, -1)) == .EXIST) {
                    _ = c.unlink(path.ptr);
                    if (c.symlink(Trampoline.run().ptr, path.ptr) != 0) return error.WriteFailed;
                } else {
                    return error.WriteFailed;
                }
            }
            return path;
        }
    }
    try writeDirectUnderForkLock(path, mode, chunks);
    return path;
}

/// Writes an executable shell script for tests at `dir/name` with `body` and permissions `mode`.
pub fn writeTestExecutable(dir: [:0]const u8, name: []const u8, body: []const u8, mode: c.mode_t, buf: *sys.PathBuf) ![:0]const u8 {
    return writeTestScriptChunks(dir, name, mode, &.{body}, buf);
}

/// Writes a regular executable test file at `dir/name` with `chunks` and permissions `mode`,
/// serialized against `forkChild()` so sibling threads never observe `ETXTBSY` on Linux.
/// Unlike `writeTestExecutable`, this always writes a regular file (never a macOS trampoline
/// symlink), for callers whose code under test rejects symlinks or checks the file's mode.
pub fn writeTestExecutableFile(dir: [:0]const u8, name: []const u8, mode: c.mode_t, chunks: []const []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    const dir_clean = std.mem.trimEnd(u8, dir, "/");
    const path = try sys.pathZ(buf, "{s}/{s}", .{ dir_clean, name });
    try writeDirectUnderForkLock(path, mode, chunks);
    return path;
}

/// A program for a test to run in place of ssh: a script that drops ssh's options and the
/// target and runs `body` with the command's words as its arguments.
pub fn writeFakeSsh(dir: [:0]const u8, name: []const u8, body: []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    return writeTestScriptChunks(dir, name, 0o700, &.{ fake_ssh_preamble, body, "\n" }, buf);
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

test "a session that closes its streams and stays is ended at the deadline, as one that times out" {
    var dir_buf: sys.PathBuf = undefined;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-remote-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    defer sys.removeTreeQuiet(testing.allocator, dir, 1);
    var path_buf: sys.PathBuf = undefined;
    const fake = try writeFakeSsh(dir, "ssh", "echo said; exec sleep 5 <&- >&- 2>&-", &path_buf);
    const began = try sys.tryAwakeNs();
    const ran = (try runBounded(testing.allocator, fake, "devbox", &.{"ravine"}, .{ .total_timeout_ms = 300 })).?;
    defer ran.deinit(testing.allocator);
    try testing.expect(try sys.tryAwakeNs() - began < 3 * std.time.ns_per_s);
    try testing.expect(ran.timed_out);
    try testing.expectEqual(Ended.signalled, ran.ended);
    try testing.expectEqualStrings("said\n", ran.stdout);
}

test "concurrent writeFakeSsh and spawn never race on writable script descriptors (Linux ETXTBSY)" {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-remote-etxtbsy-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    defer {
        for (0..4) |t_idx| {
            for (0..8) |iter| {
                var p_buf: sys.PathBuf = undefined;
                if (sys.pathZ(&p_buf, "{s}/ssh-{d}-{d}", .{ dir, t_idx, iter })) |p| {
                    sys.unlink(p) catch {};
                } else |_| {}
            }
        }
        sys.rmdir(dir) catch {};
    }

    const Worker = struct {
        dir: [:0]const u8,
        idx: usize,
        err: ?anyerror = null,

        fn run(w: *@This()) void {
            w.runImpl() catch |err| {
                w.err = err;
            };
        }

        fn runImpl(w: *@This()) !void {
            for (0..8) |iter| {
                var name_buf: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buf, "ssh-{d}-{d}", .{ w.idx, iter });
                var path_buf: sys.PathBuf = undefined;
                const fake = try writeFakeSsh(w.dir, name, "printf 'ok\\n'", &path_buf);
                const session = try spawn(fake, "devbox", &.{"ravine"}, 5);
                var out_buf: [16]u8 = undefined;
                const n = try sys.readFull(session.fd, &out_buf);
                sys.close(session.fd);
                const ended = wait(session.pid);
                switch (ended) {
                    .exited => |code| try testing.expectEqual(@as(u8, 0), code),
                    .signalled, .gone => return error.TestUnexpectedResult,
                }
                try testing.expectEqualStrings("ok\n", out_buf[0..n]);
            }
        }
    };

    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        for (0..spawned) |i| threads[i].join();
    }
    for (0..4) |i| {
        workers[i] = .{ .dir = dir, .idx = i };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    spawned = 0;
    for (workers) |w| {
        if (w.err) |err| return err;
    }
}
