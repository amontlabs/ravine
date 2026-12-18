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

/// Serializes `fork()` against test helpers that hold writable descriptors on newly created
/// executable scripts: on Linux, a child forked while another thread still has a script open for
/// writing inherits that descriptor until it closes descriptors or calls `execve`, causing the
/// sibling thread's `execve` of the script to fail with `ETXTBSY`.
var fork_lock: sys.Mutex = .{};

/// Forks a child process under `fork_lock` so no sibling thread holds an open writable descriptor
/// to a newly created test script across `fork()`. The child (`pid == 0`) must only call
/// async-signal-safe operations (`dup2`, `close`, `execve`, `_exit`) and must never acquire
/// `fork_lock`.
pub fn forkChild() Pid {
    fork_lock.lock();
    const pid = c.fork();
    if (pid != 0) fork_lock.unlock();
    return pid;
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
    const pid = forkChild();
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
    const pid = forkChild();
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
            fork_lock.lock();
            defer fork_lock.unlock();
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
        removeTree(root_buf[0..root_len :0], 0);
    }

    fn nextChildName(path: [:0]const u8, name_buf: *[256]u8) ?[]const u8 {
        const dir = c.opendir(path.ptr) orelse return null;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |entry| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (name.len > name_buf.len) continue;
            @memcpy(name_buf[0..name.len], name);
            return name_buf[0..name.len];
        }
        return null;
    }

    fn removeTree(path: [:0]const u8, depth: u8) void {
        if (depth >= 64) return;
        while (true) {
            var name_buf: [256]u8 = undefined;
            const name = nextChildName(path, &name_buf) orelse break;
            var child_buf: sys.PathBuf = undefined;
            const entry_path = sys.pathZ(&child_buf, "{s}/{s}", .{ path, name }) catch break;
            const info = sys.stat(entry_path) catch |err| switch (err) {
                error.NotFound => continue,
                else => break,
            };
            if (info.kind == .directory) {
                removeTree(entry_path, depth + 1);
            } else {
                _ = c.unlink(entry_path.ptr);
            }
            // Stop if the entry could not be removed so teardown can never loop forever.
            if (sys.stat(entry_path)) |_| break else |err| switch (err) {
                error.NotFound => {},
                else => break,
            }
        }
        _ = c.rmdir(path.ptr);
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
    fork_lock.lock();
    defer fork_lock.unlock();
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
