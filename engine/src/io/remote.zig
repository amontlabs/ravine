//! A `ravine` command run on another machine over ssh, with one end of a socket pair as its
//! standard input and output (`reaching-a-host`): the engine's relay, a computer's SSH relay, or
//! the store's commands. No port is opened and no socket file is forwarded: the bytes go through
//! the ssh session the user's own key signs in to, and stop when it does.
//!
//! ssh is run by its path with its arguments as an array, so no shell of this machine reads
//! them. It joins the command's words with spaces for the shell of the other machine, so each
//! word is held here to characters no shell reads as anything but themselves. Whatever the
//! user's settings say for the host, the session forwards no agent, no port, no display and no
//! Kerberos ticket.

const std = @import("std");
const sys = @import("sys.zig");
const hosts = @import("hosts.zig");
const said_mod = @import("said.zig");
const Said = said_mod.Said;
const proc = @import("proc.zig");
const socket = @import("socket.zig");

const c = std.c;

pub const Fd = sys.Fd;
pub const Pid = proc.Pid;

/// The ssh a session runs when the caller names no other.
pub const ssh_default: [:0]const u8 = "/usr/bin/ssh";

/// The options of every session, before the target: no terminal, no prompt, no agent or port
/// forwarded whatever the user's settings say, and a session that ends once the other machine
/// stops answering, unless it goes through a connection the user shares (`Pulse`).
///
/// They hold for the session to the target alone. A jump host on the way (`ProxyJump`) is reached by
/// an ssh of its own, which the first one starts with the user's settings for that host and none of
/// these: with `ControlMaster auto` there, it may be the user's shared connection to the jump host,
/// and end with the session.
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
    // A command the user's settings run on the host would be a second one: ssh takes one.
    "-o",
    "RemoteCommand=none",
    // It is ended when Ravine is done with it: were it the user's shared connection, theirs would
    // end with it. One the user has already is still gone through.
    "-o",
    "ControlMaster=no",
    // What a command of the user's prints on this machine once a session is open goes to ssh's own
    // standard output, ahead of the first word of the host's.
    "-o",
    "PermitLocalCommand=no",
};

/// The user's display and their Kerberos ticket are not the host's to use either. These follow
/// `fixed_options`, by which the `ravine` of any build knows a session (`ssh/proxy.zig`). An ssh built
/// without Kerberos takes `-k` and says nothing, and warns of the option that `-k` stands for.
const unshared_options = [_][]const u8{ "-x", "-k" };

/// The options of a session that came with OpenSSH 8.7, all three. An older ssh refuses them, and
/// refuses the user's settings that hold one: with it there is nothing to override. No
/// `IgnoreUnknown` lets them pass there: it would take the place of the user's own, and an option
/// misspelt in the user's settings must stop a session as it stops their own ssh.
const newer_options = [_][]const u8{
    // The session runs the command, reads its input here and stays the process that was started.
    "-o",
    "SessionType=default",
    "-o",
    "StdinNull=no",
    "-o",
    "ForkAfterAuthentication=no",
};

/// The most words of a command, and the most bytes of the whole command line.
pub const words_max = 8;
const text_max = 2048;
const argv_max = fixed_options.len + unshared_options.len + newer_options.len + 2 + 1 + words_max + 2;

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
const ChildWithStderr = struct {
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
/// program's own name: for a test to read what `spawn` runs. `newer` says whether the program knows
/// `newer_options`.
fn arguments(out: *[argv_max][]const u8, newer: bool, target: []const u8, command: []const []const u8, connect_timeout_s: u16, timeout_buf: *[32]u8) error{BadWord}![]const []const u8 {
    if (!hosts.validSshTarget(target)) return error.BadWord;
    if (command.len == 0 or command.len > words_max) return error.BadWord;
    for (command) |word| {
        if (!safeWord(word)) return error.BadWord;
    }
    var n = try sessionOptions(out, newer, connect_timeout_s, timeout_buf);
    out[n] = target;
    n += 1;
    for (command) |word| {
        out[n] = word;
        n += 1;
    }
    return out[0..n];
}

/// Writes the options of a session into `out`, and returns how many words they are.
fn sessionOptions(out: *[argv_max][]const u8, newer: bool, connect_timeout_s: u16, timeout_buf: *[32]u8) error{BadWord}!usize {
    var n: usize = 0;
    for ([_][]const []const u8{ &fixed_options, &unshared_options, if (newer) &newer_options else &.{} }) |options| {
        for (options) |o| {
            out[n] = o;
            n += 1;
        }
    }
    out[n] = "-o";
    out[n + 1] = std.fmt.bufPrint(timeout_buf, "ConnectTimeout={d}", .{connect_timeout_s}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.BadWord,
    };
    return n + 2;
}

fn buildArgv(argv: *Argv, ssh_path: [:0]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16) error{BadWord}!void {
    var words: [argv_max][]const u8 = undefined;
    var timeout_buf: [32]u8 = undefined;
    const args = try arguments(&words, false, target, command, connect_timeout_s, &timeout_buf);
    // Asked once the words are known to be a session's.
    const all = if (knowsNewerOptions(ssh_path)) try arguments(&words, true, target, command, connect_timeout_s, &timeout_buf) else args;
    argv.push(ssh_path) catch return error.BadWord;
    for (all) |a| argv.push(a) catch return error.BadWord;
}

/// What each of the last programs asked answered. One replaced while this process runs is not asked
/// again.
const Asked = struct {
    lock: sys.Mutex = .{},
    known: [8]struct { path: sys.PathBuf = undefined, len: usize = 0, knows: bool = false } = @splat(.{}),
    /// The next to be forgotten.
    next: usize = 0,
};
var asked: Asked = .{};

/// How long an ssh is waited for to say whether it knows an option: it reads no settings of the
/// user's and connects to nothing.
const ask_wait_ms = 5_000;

/// Whether the ssh at `ssh_path` knows `newer_options`, asked of it once. One that does not say so is
/// given none.
fn knowsNewerOptions(ssh_path: [:0]const u8) bool {
    asked.lock.lock();
    defer asked.lock.unlock();
    for (&asked.known) |*one| {
        if (std.mem.eql(u8, one.path[0..one.len], ssh_path)) return one.knows;
    }
    var argv: proc.Argv(newer_options.len + 5, 512) = .{};
    for ([_][]const []const u8{ &.{ ssh_path, "-G", "-F", "/dev/null" }, &newer_options, &.{"none"} }) |words| {
        for (words) |word| argv.push(word) catch return false;
    }
    const pid = proc.spawn(.{ .path = ssh_path, .argv = argv.ptr(), .stdin = .dev_null, .stdout = .dev_null, .stderr = .dev_null }) catch return false;
    const deadline: socket.Deadline = socket.Deadline.afterMs(ask_wait_ms) catch .{ .end_ns = 0 };
    const ended = proc.waitUntil(pid, deadline) orelse {
        proc.reap(pid, 0, false);
        return false;
    };
    const knows = switch (ended) {
        .exited => |code| code == 0,
        .signalled, .gone => return false,
    };
    if (ssh_path.len <= sys.path_max) {
        const one = &asked.known[asked.next];
        @memcpy(one.path[0..ssh_path.len], ssh_path);
        one.len = ssh_path.len;
        one.knows = knows;
        asked.next = (asked.next + 1) % asked.known.len;
    }
    return knows;
}

/// Runs `command` on `target` through `ssh_path`, its standard input and output one end of a
/// socket pair, and returns the other end. What it says on its standard error is printed on this
/// process's as it comes, escaped (`said.zig`), so what ssh says of a host it cannot reach, or a
/// key it is refused with, reaches the user. The caller ends the session with `reap`, `wait` or
/// `waitUntil`, each of which returns once all it said is printed, or a moment later when nobody
/// reads it.
pub fn spawn(ssh_path: [:0]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16) SpawnError!Child {
    var argv: Argv = .{};
    try buildArgv(&argv, ssh_path, target, command, connect_timeout_s);
    return run(ssh_path, argv.ptr());
}

/// Like `spawn`, but redirects the child's standard error to a separate pipe so the caller can
/// inspect diagnostic output without mixing it into standard output.
fn spawnWithStderr(ssh_path: [:0]const u8, target: []const u8, command: []const []const u8, connect_timeout_s: u16) SpawnError!ChildWithStderr {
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
    socket.noSigpipe(ends[0]);
    for (ends) |end| socket.makeRoom(end, socket.frame_size_max);
    return ends;
}

/// Runs the program at `path` with `argv`, its standard input and output one end of a socket
/// pair, and returns the other end. No shell reads `argv`.
pub fn run(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) error{SpawnFailed}!Child {
    const talk = std.heap.page_allocator.create(Talk) catch return error.SpawnFailed;
    errdefer std.heap.page_allocator.destroy(talk);
    try talk.said.start(messages_fd);
    errdefer talk.said.finish();
    const child = try runWith(path, argv, .{ .fd = talk.said.given });
    talk.pid = child.pid;
    talks_lock.lock();
    defer talks_lock.unlock();
    talk.next = talks;
    talks = talk;
    return child;
}

/// What a session under way says, printed until the session is over.
const Talk = struct { said: Said, pid: Pid, next: ?*Talk };

var talks: ?*Talk = null;
var talks_lock: sys.Mutex = .{};
/// Where what the sessions say is printed: this process's standard error, unless a test reads it.
var messages_fd: Fd = c.STDERR_FILENO;

/// Prints the last of what the session `pid`, which ended, said.
fn endTalk(pid: Pid) void {
    const talk = found: {
        talks_lock.lock();
        defer talks_lock.unlock();
        var at = &talks;
        while (at.*) |t| : (at = &t.next) if (t.pid == pid) {
            at.* = t.next;
            break :found t;
        };
        return;
    };
    talk.said.finish();
    std.heap.page_allocator.destroy(talk);
}

/// As `run`, its standard error on a pipe.
fn runWithStderr(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) error{SpawnFailed}!ChildWithStderr {
    const read_end, const write_end = sys.pipe() catch return error.SpawnFailed;
    defer sys.close(write_end);
    errdefer sys.close(read_end);
    const child = try runWith(path, argv, .{ .fd = write_end });
    return .{ .fd = child.fd, .stderr_fd = read_end, .pid = child.pid };
}

fn runWith(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8, stderr: proc.Stdio) error{SpawnFailed}!Child {
    const ends = try makeSocketPair();
    defer sys.close(ends[1]);
    errdefer sys.close(ends[0]);
    const pid = proc.spawn(.{
        .path = path,
        .argv = argv,
        .stdin = .{ .fd = ends[1] },
        .stdout = .{ .fd = ends[1] },
        .stderr = stderr,
    }) catch return error.SpawnFailed;
    return .{ .fd = ends[0], .pid = pid };
}

/// How long a session asked to stop is waited for before it is killed.
const stop_wait_ms = 2000;

/// What a session ended with: its exit code, or none when a signal ended it or it was no child
/// of this process any more.
pub const Ended = proc.Ended;

/// Waits for the session `pid` to end by itself, as one does once its end of the socket is
/// closed or its command is done.
pub fn wait(pid: Pid) Ended {
    defer endTalk(pid);
    return proc.wait(pid);
}

/// As `wait`, until `deadline`: null when the session is still there, for the caller to `reap`.
pub fn waitUntil(pid: Pid, deadline: socket.Deadline) ?Ended {
    const ended = proc.waitUntil(pid, deadline) orelse return null;
    endTalk(pid);
    return ended;
}

/// Ends the session `pid` and takes its exit, so that no ssh is left behind, running or as a
/// zombie: it is asked to stop, and killed when it has not within `stop_wait_ms`. The caller
/// closed its end of the socket first.
pub fn reap(pid: Pid) void {
    proc.reap(pid, stop_wait_ms, false);
    endTalk(pid);
}

/// The most a shell of the other machine may print of its own before the command it was given: its
/// settings may greet every session, or set a terminal's title.
pub const greeting_max = 64 * 1024;

/// Reads past what the shell of the other machine printed before the command's own first word,
/// which is `word`, and leaves that to be read. False when it does not come: the session ended, or
/// `wait_ms` passed, or more than `greeting_max` bytes came before it.
pub fn passGreeting(fd: Fd, word: []const u8, wait_ms: u32) bool {
    const deadline = socket.Deadline.afterMs(wait_ms) catch return false;
    var passed: usize = 0;
    var over_already = false;
    var buf: [512]u8 = undefined;
    std.debug.assert(word.len > 0);
    std.debug.assert(word.len < buf.len);
    while (true) {
        const seen = peek(fd, &buf, deadline) orelse return false;
        const at = std.mem.indexOf(u8, seen, word);
        // The start of `word` at the end of what came may be its beginning.
        const before = at orelse seen.len - startOf(word, seen);
        passed += before;
        if (passed > greeting_max) return false;
        if (before > 0 and (sys.readFull(fd, buf[0..before]) catch return false) != before) return false;
        if (at != null) return true;
        if (before > 0) continue;
        // That start is still there, and would end the next wait at once. Once the session is over it
        // is all there ever is, but for what came since it was seen.
        if (over_already) return false;
        var fds = [_]socket.PollFd{.{ .fd = fd, .events = socket.poll_in, .revents = 0 }};
        _ = socket.pollMany(&fds, 0) catch return false;
        over_already = fds[0].revents & (socket.poll_hup | socket.poll_err) != 0;
        if (!over_already) sys.sleepMs(1);
    }
}

/// How many bytes at the end of `text` are the start of `word` and not the whole of it.
fn startOf(word: []const u8, text: []const u8) usize {
    var n = @min(word.len - 1, text.len);
    while (n > 0 and !std.mem.endsWith(u8, text, word[0..n])) n -= 1;
    return n;
}

/// Waits for the session to bring something, and gives what is there without taking it. Null when it
/// ended, or `deadline` passed first.
fn peek(fd: Fd, buf: []u8, deadline: socket.Deadline) ?[]const u8 {
    while (true) {
        const left_ms = deadline.remainingMs() catch return null;
        if (left_ms == 0) return null;
        if (!(socket.pollReadable(fd, left_ms) catch return null)) return null;
        const got = c.recv(fd, buf.ptr, buf.len, c.MSG.PEEK);
        if (got > 0) return buf[0..@intCast(got)];
        if (got == 0) return null;
        switch (c.errno(got)) {
            .INTR, .AGAIN => {},
            else => return null,
        }
    }
}

/// What a command printed, from its own first words `words` on, without what the shell of its machine
/// printed before them; all of it when they are not there.
pub fn afterGreeting(said: []const u8, words: []const u8) []const u8 {
    return said[std.mem.indexOf(u8, said, words) orelse 0 ..];
}

/// What a session came to first.
pub const First = enum {
    /// Bytes, which are left to be read: its machine was reached.
    said,
    /// Its end, or the deadline.
    nothing,
    /// The machine `pulse` follows gave no sign of life.
    gone,
};

/// Waits until a session brings something, until `deadline`, and for as long as `pulse` beats.
pub fn first(fd: Fd, deadline: socket.Deadline, pulse: *Pulse) First {
    while (true) {
        const left_ms = deadline.remainingMs() catch return .nothing;
        if (left_ms == 0) return .nothing;
        const beat_ms = pulse.waitMs();
        var fds = [_]socket.PollFd{
            .{ .fd = fd, .events = socket.poll_in, .revents = 0 },
            .{ .fd = pulse.waitFd(), .events = socket.poll_in, .revents = 0 },
        };
        _ = socket.pollMany(&fds, if (beat_ms < 0) left_ms else @min(left_ms, beat_ms)) catch return .nothing;
        if (fds[0].revents != 0) {
            var one: [1]u8 = undefined;
            return if (peek(fd, &one, deadline) != null) .said else .nothing;
        }
        if (!pulse.beats()) return .gone;
    }
}

/// Sees that the machine at the other end of a session is still there when nothing comes from it.
///
/// ssh asks that itself on a connection it makes (`fixed_options`), and ends the session with it. Over
/// a connection the user shares (`ControlMaster`) the session has none of its own: it is for the
/// user's settings to ask there, and they do not unless told to, so that a machine that died is seen
/// after hours. There the machine is asked to run a command that does nothing, which takes no
/// sign-in, once the session was silent for `Times.quiet_ms`. Any answer will do, a refusal too.
///
/// The caller polls `waitFd` for as long as `waitMs`, says `heard` when the session brought
/// something, and looks at `beats` after each wait. It keeps what `start` was given until `end`.
pub const Pulse = struct {
    ssh_path: [:0]const u8,
    target: []const u8,
    connect_timeout_s: u16,
    times: Times,
    asked: ?Question = null,
    /// When the silence, or the question under way, has lasted long enough. Null for a session with
    /// a connection of its own, which is asked nothing here.
    until: ?socket.Deadline = null,

    pub const Times = struct {
        /// How long the session is silent before the machine is asked.
        quiet_ms: u32 = 60_000,
        /// How long the machine has to answer: a busy one takes its time to start a shell.
        answer_ms: u32 = 60_000,
    };

    /// A question to ssh: the program that asks it, and a pipe that ends with it.
    const Question = struct {
        what: enum {
            /// Asked of this machine's ssh alone: whether a shared connection to the target is open.
            shared,
            /// Asked of the machine, over that connection.
            life,
        },
        pid: Pid,
        fd: Fd,
    };

    /// The pulse of a session to `target`, just started.
    pub fn start(ssh_path: [:0]const u8, target: []const u8, connect_timeout_s: u16, times: Times) Pulse {
        var self: Pulse = .{ .ssh_path = ssh_path, .target = target, .connect_timeout_s = connect_timeout_s, .times = times };
        self.asked = self.ask(.shared);
        if (self.asked != null) self.wait(ask_wait_ms);
        return self;
    }

    /// Takes back a question under way.
    pub fn end(self: *Pulse) void {
        const q = self.asked orelse return;
        self.asked = null;
        sys.close(q.fd);
        proc.reap(q.pid, 0, false);
    }

    /// What to poll for an answer; below 0, which `poll` passes over, when nothing is asked.
    pub fn waitFd(self: *const Pulse) Fd {
        return if (self.asked) |q| q.fd else -1;
    }

    /// How long the caller may wait before it looks again; -1 for as long as it likes.
    pub fn waitMs(self: *const Pulse) i32 {
        const until = self.until orelse return -1;
        return until.remainingMs() catch |err| switch (err) {
            error.ClockFailed => 0,
        };
    }

    /// The session brought something: the machine is there.
    pub fn heard(self: *Pulse) void {
        if (self.until == null) return;
        if (self.asked) |q| {
            if (q.what == .shared) return;
            self.end();
        }
        self.wait(self.times.quiet_ms);
    }

    /// False once the machine left a question unanswered: the session is over, whatever its ssh does.
    pub fn beats(self: *Pulse) bool {
        const until = self.until orelse return true;
        const q = self.asked orelse {
            if (!until.expired()) return true;
            self.asked = self.ask(.life);
            // One that cannot be asked now is asked later.
            self.wait(if (self.asked != null) self.times.answer_ms else self.times.quiet_ms);
            return true;
        };
        const said = socket.pollReadable(q.fd, 0) catch true;
        if (said) switch (q.what) {
            .shared => {
                // Its output is closed a moment before it is gone. If it has not exited yet,
                // fall through so `until.expired()` reaps a hung check instead of spinning.
                if (proc.waitUntil(q.pid, socket.Deadline.afterMs(20) catch .{ .end_ns = 0 })) |ended| {
                    sys.close(q.fd);
                    self.asked = null;
                    if (std.meta.eql(ended, Ended{ .exited = 0 })) self.wait(self.times.quiet_ms) else self.until = null;
                    return true;
                }
            },
            // Its end, or a word of a shell that greets every command.
            .life => {
                self.end();
                self.wait(self.times.quiet_ms);
                return true;
            },
        };
        if (!until.expired()) return true;
        self.end();
        self.until = null;
        // An ssh that does not say whether it shares a connection says nothing of the machine.
        return q.what == .shared;
    }

    fn wait(self: *Pulse, ms: u32) void {
        self.until = socket.Deadline.afterMs(ms) catch |err| switch (err) {
            // Without a clock nothing can be said to have taken too long.
            error.ClockFailed => null,
        };
    }

    /// Asks, or null when no program could be started for it.
    fn ask(self: *const Pulse, what: @FieldType(Question, "what")) ?Question {
        if (!hosts.validSshTarget(self.target)) return null;
        var words: [argv_max][]const u8 = undefined;
        var timeout_buf: [32]u8 = undefined;
        var n = sessionOptions(&words, knowsNewerOptions(self.ssh_path), self.connect_timeout_s, &timeout_buf) catch return null;
        const rest: []const []const u8 = switch (what) {
            .shared => &.{ "-O", "check", self.target },
            // Were the shared connection full or no longer shared, ssh would make one of its own: it
            // signs in to none for this, and an answer that it may not is one.
            .life => &.{ "-o", "PreferredAuthentications=none", self.target, "true" },
        };
        @memcpy(words[n..][0..rest.len], rest);
        n += rest.len;
        var argv: Argv = .{};
        argv.push(self.ssh_path) catch return null;
        for (words[0..n]) |word| argv.push(word) catch return null;
        const read_end, const write_end = sys.pipe() catch return null;
        defer sys.close(write_end);
        const pid = proc.spawn(.{ .path = self.ssh_path, .argv = argv.ptr(), .stdin = .dev_null, .stdout = .{ .fd = write_end }, .stderr = .dev_null }) catch {
            sys.close(read_end);
            return null;
        };
        return .{ .what = what, .pid = pid, .fd = read_end };
    }
};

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
    const ended: ?Ended = if (timed_out) null else waitUntil(session.pid, deadline);
    if (ended == null) reap(session.pid);
    // What ssh itself failed of is the user's to read, whatever the caller does with the rest.
    if (capture_stderr and ended != null and std.meta.eql(ended.?, .{ .exited = 255 })) said_mod.tell(messages_fd, said.text.items);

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
const testdir = @import("testdir.zig");

test "a session forwards nothing, asks nothing, and runs the command's words after the target" {
    var words: [argv_max][]const u8 = undefined;
    var timeout_buf: [32]u8 = undefined;
    const args = try arguments(&words, true, "me@devbox", &.{ "ravine", "engine", "relay", "--data", "/srv/ravine" }, 10, &timeout_buf);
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
        "RemoteCommand=none",
        "-o",
        "ControlMaster=no",
        "-o",
        "PermitLocalCommand=no",
        "-x",
        "-k",
        "-o",
        "SessionType=default",
        "-o",
        "StdinNull=no",
        "-o",
        "ForkAfterAuthentication=no",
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

test "what a hostile host's program says on its standard error reaches the user as text, before the session is over" {
    var td = try testdir.make();
    defer td.remove();
    var ssh_buf: sys.PathBuf = undefined;
    const ssh = try writeFakeSsh(td.path(), "ssh-says", "printf 'first\\033[2J\\n' >&2\nread -r go\nprintf 'Permission denied (publickey).\\r\\n' >&2\nexit 255", &ssh_buf);
    const ends = try sys.pipe();
    defer for (ends) |end| sys.close(end);
    messages_fd = ends[1];
    defer messages_fd = c.STDERR_FILENO;

    const session = try spawn(ssh, "me@devbox", &.{"ravine"}, 10);
    defer sys.close(session.fd);
    var buf: [256]u8 = undefined;
    // Printed while the session goes on.
    var got: usize = 0;
    while (std.mem.indexOfScalar(u8, buf[0..got], '\n') == null) {
        if (!try socket.pollReadable(ends[0], 20_000)) return error.TestUnexpectedResult;
        got += try sys.readSome(ends[0], buf[got..]);
    }
    try testing.expectEqualStrings("first\\x1b[2J\n", buf[0..got]);
    try sys.writeAll(session.fd, "go\n");
    // All of it is there once the session is over.
    try testing.expectEqual(Ended{ .exited = 255 }, wait(session.pid));
    try testing.expectEqualStrings("Permission denied (publickey).\r\n", buf[0..try sys.readSome(ends[0], &buf)]);
    try testing.expect(talks == null);
}

test "the user's own settings for a host change nothing of what a session needs" {
    var td = try testdir.make();
    defer td.remove();
    // What the system's ssh, with these settings of the user, would do with a session's arguments.
    try testdir.writeFile(td.path(), "config", "Host *\n  RemoteCommand tmux attach\n  ControlMaster auto\n  ControlPath /tmp/ravine-none-%C\n  ForwardAgent yes\n  LocalForward 9999 localhost:80\n" ++
        "  SessionType none\n  StdinNull yes\n  ForkAfterAuthentication yes\n  PermitLocalCommand yes\n" ++
        "  ForwardX11 yes\n  GSSAPIDelegateCredentials yes\n" ++
        // One option this ssh does not know, which the user has it pass over: it still does.
        "  IgnoreUnknown NoSuchOption\n  NoSuchOption yes\n");
    var body_buf: [sys.path_max + 64]u8 = undefined;
    var ssh_buf: sys.PathBuf = undefined;
    const ssh = try writeTestExecutable(td.path(), "ssh", try std.fmt.bufPrint(&body_buf, "#!/bin/sh\nexec /usr/bin/ssh -F '{s}/config' -G \"$@\"\n", .{td.path()}), 0o755, &ssh_buf);
    const said = (try runBounded(testing.allocator, ssh, "me@devbox", &.{"ravine"}, .{})).?;
    defer said.deinit(testing.allocator);
    try testing.expectEqual(Ended{ .exited = 0 }, said.ended);
    for ([_][]const u8{ "\ncontrolmaster false\n", "\nforwardagent no\n", "\nsessiontype default\n", "\nstdinnull no\n", "\nforkafterauthentication no\n", "\nforwardx11 no\n" }) |line| try testing.expect(std.mem.indexOf(u8, said.stdout, line) != null);
    try testing.expect(std.mem.indexOf(u8, said.stdout, "\npermitlocalcommand no\n") != null);
    // An ssh built without Kerberos says nothing of its option.
    for ([_][]const u8{ "\nremotecommand ", "\nlocalforward ", "\ngssapidelegatecredentials yes\n" }) |line| try testing.expect(std.mem.indexOf(u8, said.stdout, line) == null);
}

test "an ssh too old to know an option of a session is not given it, and is asked once" {
    var td = try testdir.make();
    defer td.remove();
    // The system's ssh, which refuses those options as an older one does, and says what it was given.
    const body =
        \\#!/bin/sh
        \\echo "$*" >> {s}/given
        \\case "$*" in *SessionType=*|*StdinNull=*|*ForkAfterAuthentication=*) echo "Bad configuration option" >&2; exit 255 ;; esac
        \\exec /usr/bin/ssh -F /dev/null -G "$@"
        \\
    ;
    var body_buf: [512]u8 = undefined;
    var ssh_buf: sys.PathBuf = undefined;
    const ssh = try writeTestExecutable(td.path(), "ssh", try std.fmt.bufPrint(&body_buf, body, .{td.path()}), 0o755, &ssh_buf);
    for (0..2) |_| {
        const said = (try runBounded(testing.allocator, ssh, "me@devbox", &.{"ravine"}, .{})).?;
        defer said.deinit(testing.allocator);
        try testing.expectEqual(Ended{ .exited = 0 }, said.ended);
        try testing.expect(std.mem.indexOf(u8, said.stdout, "\ncontrolmaster false\n") != null);
    }
    var given_buf: sys.PathBuf = undefined;
    const given = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&given_buf, "{s}/given", .{td.path()}), 4096);
    defer testing.allocator.free(given);
    // The question, and the two sessions.
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, given, "\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, given, "SessionType="));
}

test "settings ssh does not understand stop a session, and what ssh says of them is shown" {
    var td = try testdir.make();
    defer td.remove();
    // The host's own block would take in what the misspelt line was to keep from it.
    try testdir.writeFile(td.path(), "config", "Host devbox\n  HostName 192.0.2.7\nHots other\n  StrictHostKeyChecking no\n");
    var body_buf: [sys.path_max + 64]u8 = undefined;
    var ssh_buf: sys.PathBuf = undefined;
    const ssh = try writeTestExecutable(td.path(), "ssh", try std.fmt.bufPrint(&body_buf, "#!/bin/sh\nexec /usr/bin/ssh -F '{s}/config' \"$@\"\n", .{td.path()}), 0o755, &ssh_buf);
    // Seen both where the output is passed on and where it is kept.
    for ([_]usize{ 0, 4096 }) |stderr_max| {
        const ends = try sys.pipe();
        defer sys.close(ends[0]);
        messages_fd = ends[1];
        defer messages_fd = c.STDERR_FILENO;
        const said = (try runBounded(testing.allocator, ssh, "devbox", &.{"ravine"}, .{ .stderr_max = stderr_max, .connect_timeout_s = 1 })).?;
        defer said.deinit(testing.allocator);
        sys.close(ends[1]);
        try testing.expectEqual(Ended{ .exited = 255 }, said.ended);
        var buf: [2048]u8 = undefined;
        const shown = buf[0..try sys.readFull(ends[0], &buf)];
        try testing.expect(std.mem.indexOf(u8, shown, "Bad configuration option: hots") != null);
    }
}

test "a target ssh would read as an option, or a word a shell would read as more, runs nothing" {
    var words: [argv_max][]const u8 = undefined;
    var timeout_buf: [32]u8 = undefined;
    for ([_][]const u8{ "-oProxyCommand=evil", "", "host name", "host;id" }) |target| {
        try testing.expectError(error.BadWord, arguments(&words, true, target, &.{"ravine"}, 10, &timeout_buf));
        try testing.expectError(error.BadWord, spawn(ssh_default, target, &.{"ravine"}, 10));
    }
    for ([_][]const u8{ "", "a b", "$(id)", "a;b", "a|b", "a&b", "`id`", "a'b", "a\"b", "a\\b", "a\nb", "a*", "~", "a>b", "a<b", "#" }) |word| {
        try testing.expectError(error.BadWord, arguments(&words, true, "devbox", &.{ "ravine", word }, 10, &timeout_buf));
    }
    try testing.expectError(error.BadWord, arguments(&words, true, "devbox", &.{}, 10, &timeout_buf));
    try testing.expectError(error.BadWord, arguments(&words, true, "devbox", &@as([words_max + 1][]const u8, @splat("w")), 10, &timeout_buf));
}

const fake_ssh_preamble =
    "#!/bin/sh\n" ++
    "while [ $# -gt 0 ]; do\n" ++
    "  case \"$1\" in\n" ++
    // Whether it knows an option: it does.
    "    -G) exit 0 ;;\n" ++
    // Whether it shares a connection: it does with a file of its name and `.shared` beside it.
    "    -O) [ -e \"$0.shared\" ] && exit 0; exit 255 ;;\n" ++
    "    -T|-x|-k) shift ;;\n" ++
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
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    var path_buf: sys.PathBuf = undefined;
    // The command's words are what the script is run with: it answers with them, then echoes.
    const fake = try writeFakeSsh(dir, "ssh", "echo \"$RAVINE_TARGET $*\"\nexec cat", &path_buf);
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
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    var path_buf: sys.PathBuf = undefined;
    const fake = try writeFakeSsh(dir, "ssh", "exit 7", &path_buf);
    const session = try spawn(fake, "devbox", &.{"ravine"}, 5);
    var one: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try sys.readFull(session.fd, &one));
    sys.close(session.fd);
    try testing.expectEqual(Ended{ .exited = 7 }, wait(session.pid));
}

test "spawnWithStderr separates child stdout and stderr cleanly" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    var path_buf: sys.PathBuf = undefined;
    const fake = try writeFakeSsh(dir, "ssh", "printf 'out-line\\n'; printf 'err-line\\n' >&2; exit 2", &path_buf);
    const session = try spawnWithStderr(fake, "devbox", &.{"ravine"}, 5);
    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    const out_n = try sys.readFull(session.fd, &out_buf);
    const err_n = try sys.readFull(session.stderr_fd, &err_buf);
    try testing.expectEqualStrings("out-line\n", out_buf[0..out_n]);
    try testing.expectEqualStrings("err-line\n", err_buf[0..err_n]);
    sys.close(session.fd);
    sys.close(session.stderr_fd);
    try testing.expectEqual(Ended{ .exited = 2 }, wait(session.pid));
}

test "a session that closes its streams and stays is ended at the deadline, as one that times out" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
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
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();

    try testdir.runCasesParallel(4, dir, struct {
        fn run(idx: usize, _: std.mem.Allocator, in: [:0]const u8) !void {
            for (0..8) |iter| {
                var name_buf: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buf, "ssh-{d}-{d}", .{ idx, iter });
                var path_buf: sys.PathBuf = undefined;
                const fake = try writeFakeSsh(in, name, "printf 'ok\\n'", &path_buf);
                const session = try spawn(fake, "devbox", &.{"ravine"}, 5);
                var out_buf: [16]u8 = undefined;
                const n = try sys.readFull(session.fd, &out_buf);
                sys.close(session.fd);
                try testing.expectEqual(Ended{ .exited = 0 }, wait(session.pid));
                try testing.expectEqualStrings("ok\n", out_buf[0..n]);
            }
        }
    }.run);
}

/// A stand-in ssh that shares a connection once the test says so, and passes a command on to the
/// machine, which answers while the file `alive` is there.
const SharedSsh = struct {
    td: testdir.TestDir,
    path_buf: sys.PathBuf = undefined,
    path: [:0]const u8 = undefined,

    fn make(self: *SharedSsh) !void {
        self.* = .{ .td = try testdir.make() };
        errdefer self.td.remove();
        const body =
            \\cd '{s}'
            \\echo "$RAVINE_TARGET $*" >> asked
            \\[ -e alive ] || exec sleep 600
            \\exit "$(cat alive)"
        ;
        var body_buf: [sys.path_max + 256]u8 = undefined;
        self.path = try writeFakeSsh(self.td.path(), "ssh", try std.fmt.bufPrint(&body_buf, body, .{self.td.path()}), &self.path_buf);
    }

    fn asked(self: *const SharedSsh, buf: []u8) ![]const u8 {
        var path_buf: sys.PathBuf = undefined;
        const fd = try sys.open(try sys.pathZ(&path_buf, "{s}/asked", .{self.td.path()}), .read);
        defer sys.close(fd);
        return buf[0..try sys.readFull(fd, buf)];
    }

    /// Follows `pulse` as a caller does, until it was asked `turns` more things or it beats no more.
    fn follow(pulse: *Pulse, turns: usize) !bool {
        var left = turns;
        while (true) {
            var fds = [_]socket.PollFd{.{ .fd = pulse.waitFd(), .events = socket.poll_in, .revents = 0 }};
            _ = try socket.pollMany(&fds, pulse.waitMs());
            const was = pulse.asked != null;
            if (!pulse.beats()) return false;
            if (was and pulse.asked == null) {
                left -= 1;
                if (left == 0) return true;
            }
        }
    }
};

test "what the other machine's shell prints before a command's first word is passed over, however it is cut" {
    const Case = struct { pieces: []const []const u8, left: ?[]const u8 };
    const long: [greeting_max]u8 = @splat('R');
    for ([_]Case{
        .{ .pieces = &.{"RAVN1"}, .left = "RAVN1" },
        .{ .pieces = &.{"Welcome to devbox\nRAVN1"}, .left = "RAVN1" },
        // No end of line, and a start of the word that is not one.
        .{ .pieces = &.{ "\x1b]0;RA\x07RAV", "N1" }, .left = "RAVN1" },
        .{ .pieces = &.{ "R", "A", "V", "RAVN", "1" }, .left = "RAVN1" },
        .{ .pieces = &.{ &long, "RAVN1" }, .left = "RAVN1" },
        .{ .pieces = &.{ &long, "RRAVN1" }, .left = null },
        // The session ends first.
        .{ .pieces = &.{ "no such command\n", "RAV" }, .left = null },
        .{ .pieces = &.{}, .left = null },
    }) |case| {
        const ends = try makeSocketPair();
        defer sys.close(ends[0]);
        const talk = try std.Thread.spawn(.{}, struct {
            fn go(fd: Fd, pieces: []const []const u8) void {
                defer sys.close(fd);
                for (pieces) |piece| {
                    sys.writeAll(fd, piece) catch return;
                    sys.sleepMs(3);
                }
            }
        }.go, .{ ends[1], case.pieces });
        defer talk.join();
        const deadline = try socket.Deadline.afterMs(20_000);
        try testing.expectEqual(case.left != null, passGreeting(ends[0], "RAVN", 60_000));
        // The end of a session is not waited out.
        try testing.expect(!deadline.expired());
        const left = case.left orelse {
            // A session given up is closed, which ends whoever still writes to it.
            _ = c.shutdown(ends[0], c.SHUT.RDWR);
            continue;
        };
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(left, buf[0..try sys.readFull(ends[0], &buf)]);
    }
    // One that says nothing at all is waited for no longer than asked.
    const ends = try makeSocketPair();
    defer for (ends) |end| sys.close(end);
    try testing.expect(!passGreeting(ends[0], "RAVN", 20));
    try sys.writeAll(ends[1], "RAV");
    try testing.expect(!passGreeting(ends[0], "RAVN", 20));
}

test "a machine behind a connection the user shares is asked for a sign of life, and is gone once it gives none" {
    var ssh: SharedSsh = undefined;
    try ssh.make();
    defer ssh.td.remove();
    try testdir.writeFile(ssh.td.path(), "ssh.shared", "");
    // A machine that refuses the session is there: it has as many as it takes.
    for ([_][]const u8{ "0", "255" }) |code| {
        try testdir.writeFile(ssh.td.path(), "alive", code);
        var pulse = Pulse.start(ssh.path, "me@devbox", 5, .{ .quiet_ms = 1, .answer_ms = 60_000 });
        defer pulse.end();
        try testing.expect(try SharedSsh.follow(&pulse, 3));
    }
    var buf: [1024]u8 = undefined;
    const one = "me@devbox true\nme@devbox true\n";
    try testing.expectEqualStrings(one ++ one, try ssh.asked(&buf));
    // It answers no more: whoever follows is told, and the question is taken back.
    var alive_buf: sys.PathBuf = undefined;
    try sys.unlink(try sys.pathZ(&alive_buf, "{s}/alive", .{ssh.td.path()}));
    var pulse = Pulse.start(ssh.path, "me@devbox", 5, .{ .quiet_ms = 1, .answer_ms = 100 });
    defer pulse.end();
    try testing.expect(!try SharedSsh.follow(&pulse, 9));
    try testing.expect(pulse.asked == null);
}

test "what a session brings stands for an answer, and a session with a connection of its own is asked nothing" {
    var ssh: SharedSsh = undefined;
    try ssh.make();
    defer ssh.td.remove();
    var pulse = Pulse.start(ssh.path, "me@devbox", 5, .{ .quiet_ms = 1, .answer_ms = 1 });
    defer pulse.end();
    try testing.expect(try SharedSsh.follow(&pulse, 1));
    // Nothing is waited for from here on.
    try testing.expectEqual(@as(i32, -1), pulse.waitMs());
    try testing.expect(pulse.waitFd() < 0);

    try testdir.writeFile(ssh.td.path(), "ssh.shared", "");
    var shared = Pulse.start(ssh.path, "me@devbox", 5, .{ .quiet_ms = 1, .answer_ms = 60_000 });
    defer shared.end();
    try testing.expect(try SharedSsh.follow(&shared, 1));
    while (shared.asked == null) {
        _ = try socket.pollMany(&.{}, shared.waitMs());
        try testing.expect(shared.beats());
    }
    // The machine is not asked again before the session is silent once more.
    shared.times.quiet_ms = 60_000;
    shared.heard();
    try testing.expect(shared.asked == null);
    try testing.expect(shared.beats());
    try testing.expect(shared.waitMs() > 30_000);
}

test "Pulse.beats stops waiting and reaps a hung shared check whose stdout already became readable" {
    var td = try testdir.make();
    defer td.remove();
    // Emulates an `ssh -O check` that writes to stdout (making q.fd immediately readable) and then hangs.
    var ssh_buf: sys.PathBuf = undefined;
    const ssh = try writeTestExecutable(td.path(), "ssh-hung-check", "#!/bin/sh\necho hung-check\nexec sleep 600\n", 0o700, &ssh_buf);

    var pulse = Pulse.start(ssh, "me@devbox", 5, .{ .quiet_ms = 60_000, .answer_ms = 60_000 });
    defer pulse.end();
    try testing.expect(pulse.asked != null);

    // Wait until stdout is readable so `said` is true inside `beats()`.
    const ready = try socket.pollReadable(pulse.waitFd(), 5_000);
    try testing.expect(ready);

    // Expire the check deadline and invoke `beats()` — must reap the hung check rather than looping forever.
    pulse.until = .{ .end_ns = 0 };
    try testing.expect(pulse.beats());
    try testing.expect(pulse.asked == null);
    try testing.expect(pulse.until == null);
    try testing.expect(pulse.waitFd() < 0);
    try testing.expectEqual(@as(i32, -1), pulse.waitMs());
}
