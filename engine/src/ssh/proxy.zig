//! `ravine proxy <computer>`: the `ProxyCommand` of every managed SSH entry. ssh starts it for each
//! connection to a computer, and it does three things, in this order:
//!
//! 1. It checks who started it, and what for (`guard.zig`): the parent must be `ssh`, and the
//!    settings `ssh -G` prints for the parent's own arguments must forward nothing of the Mac
//!    into the computer. A connection that fails the check is refused with the reason on its
//!    standard error, which ssh shows, and no connection to the computer is made.
//! 2. It asks the computer's helper for a connection to the computer's SSH server (`reach.zig`).
//! 3. It hands the connection to ssh. With `ProxyUseFdpass yes` ssh gave it a socket as its
//!    standard output, and the connection is passed over that, as one descriptor, after which
//!    `ravine proxy` has nothing more to do and ends. Without it, `ravine proxy` relays bytes between
//!    its standard input and output and the connection until either side ends.
//!
//! It keeps no state: one check for each connection.
//!
//! For a computer of another machine the user registered (`main-on-several-devices`), step 2 is
//! an ssh session to that machine, which runs `ravine proxy-vm <computer>` there (`RemoteHop`).
//! The order holds: the check is made here, on this Mac, of the ssh that started the proxy, and
//! a connection it refuses starts no session, so nothing of it ever reaches the other machine.

const std = @import("std");
const io = @import("io");
const guard = @import("guard.zig");
const effective = @import("effective.zig");
const fdpass = @import("fdpass.zig");
const reach_mod = @import("reach.zig");
const procargs = @import("procargs.zig");
const testconf = @import("testconf.zig");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const remote = io.remote;
const Writer = std.Io.Writer;

pub const Fd = sys.Fd;
pub const Reach = reach_mod.Reach;

/// An ssh: the program the system runs for it (`procargs.exePath`), its arguments, and the ssh
/// that started it, when one did. `-J` and `ProxyJump` run an `ssh -W` for each hop, and the ssh
/// above it is the one whose settings say what the whole connection forwards.
pub const Parent = struct {
    exe_path: []const u8,
    args: []const []const u8,
    outer: ?*const Parent = null,
};

/// The most ssh programs in a chain that are read: the one that started the proxy, and those that
/// jumped through it. A longer chain is not allowed.
pub const chain_max = 4;

pub const Failure = union(enum) {
    /// Not started by ssh: nothing is checked, so nothing is handed over.
    not_ssh,
    /// The arguments of the parent could not be read.
    parent_unreadable,
    /// `ssh -G` failed, or said more than fits, or too slowly.
    check_failed,
    /// The settings forward something of the Mac into the computer.
    refused: Held,
    /// No helper answers for the computer.
    unreachable_computer,
    /// The session to the machine the computer is on could not be started.
    unreachable_host,
    /// The machine the computer is on gave no sign of life any more.
    silent_host,
    /// The helper answered with no connection.
    refused_by_helper,
    /// The connection could not be handed to ssh.
    handoff_failed,
    /// A relay failed on the way.
    relay_failed,
    /// The parent is a jump hop (`-W`) and no ssh above it says what the outer connection forwards.
    stdio_without_outer,
    /// An outer ssh in a jump chain specifies a relative `-F` config path, which depends on cwd.
    relative_config,
    /// The ssh that connects is not a file of the system or the user that no one else can change.
    binary_untrusted,
    /// The ssh is a session of Ravine's own to a server, whose address is this computer's name.
    server_session,
    out_of_memory,
};

/// A refusal with its words kept, for the buffer they were read from is gone by the time a
/// failure is said.
pub const Held = struct {
    reason: guard.Reason,
    key: [48]u8,
    key_len: u8,
    value: [128]u8,
    value_len: u8,
    /// The refusal is of an ssh above the one that started the proxy.
    outer: bool = false,

    fn of(r: guard.Refusal) Held {
        var h: Held = .{ .reason = r.reason, .key = undefined, .key_len = 0, .value = undefined, .value_len = 0 };
        h.key_len = @intCast(copyInto(&h.key, r.key));
        h.value_len = @intCast(copyInto(&h.value, r.value));
        return h;
    }

    pub fn refusal(self: *const Held) guard.Refusal {
        return .{ .reason = self.reason, .key = self.key[0..self.key_len], .value = self.value[0..self.value_len] };
    }
};

fn copyInto(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

/// A sentence for a failure, as ssh shows it on the terminal.
pub fn describe(w: *Writer, f: Failure) Writer.Error!void {
    switch (f) {
        .not_ssh => try w.writeAll("ravine proxy is started by ssh, as the ProxyCommand of a Ravine entry; it is not run by hand."),
        .parent_unreadable => try w.writeAll("the arguments of the ssh that started this proxy could not be read, so the connection is not allowed."),
        .check_failed => try w.writeAll("ssh could not say which settings this connection uses, so the connection is not allowed."),
        .refused => |*h| {
            try w.writeAll(if (h.outer) "connection refused, in the ssh that jumped through this one: " else "connection refused: ");
            try guard.describe(w, h.refusal());
        },
        .unreachable_computer => try w.writeAll("no computer answers: it is not running, or its helper is gone."),
        .unreachable_host => try w.writeAll("the ssh session to the host the computer is on could not be started."),
        .silent_host => try w.writeAll("the server the computer is on stopped answering."),
        .refused_by_helper => try w.writeAll("the computer's helper gave no connection to its SSH server."),
        .handoff_failed => try w.writeAll("the connection could not be handed to ssh."),
        .relay_failed => try w.writeAll("the connection to the computer broke."),
        .stdio_without_outer => try w.writeAll("this ssh only forwards its standard streams, as a jump does, and no ssh above it says what the outer connection forwards, so the connection is not allowed."),
        .relative_config => try w.writeAll("the ssh that jumped through this one uses a relative -F config path, whose meaning depends on its working directory, so the connection is not allowed."),
        .binary_untrusted => try w.writeAll("the ssh that connects is not a file only the system or you can change, so its settings cannot be trusted and the connection is not allowed."),
        .server_session => try w.writeAll("this is Ravine's own connection to a server, and the server's address is the name of a computer, which ssh would go into instead. Give the server another address, such as its full name."),
        .out_of_memory => try w.writeAll("out of memory."),
    }
}

/// What the proxy reads and writes: ssh's end of the pipe or socket it gave.
pub const Streams = struct {
    stdin: Fd = c.STDIN_FILENO,
    stdout: Fd = c.STDOUT_FILENO,
    /// How long to wait after `fdpass.send` for ssh to receive the descriptor and close `stdout`
    /// before closing our copy of the passed socket. Single-threaded tests that call `fdpass.recv`
    /// after `serve` returns pass 0.
    fdpass_wait_ms: i32 = fdpass.peer_close_wait_ms,
};

/// Ignores SIGPIPE, so that a write to a connection or a pipe that closed is an error to read,
/// not the end of the process.
pub fn ignoreSigpipe() void {
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &act, null);
}

/// What the check says: the connection goes on, with these facts, or it ends with this failure.
pub const Checked = union(enum) {
    allowed: guard.Facts,
    failed: Failure,
};

/// Whether `path` names a program the settings can be asked of: given whole and absolute, a
/// regular file that is not a link, which only root or the user can write.
pub fn trustedBinary(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{path}) catch return false;
    const info = sys.stat(z) catch return false;
    switch (info.kind) {
        .file => {},
        .directory, .socket, .symlink, .other => return false,
    }
    if (info.mode & 0o022 != 0) return false;
    return info.uid == 0 or info.uid == sys.geteuid();
}

/// The settings of one ssh of the chain, asked of that ssh itself: its own system settings file,
/// the one it was built to read, is what it prints.
fn checkOne(gpa: std.mem.Allocator, level: *const Parent, policy: guard.Policy) Checked {
    if (level.args.len == 0) return .{ .failed = .not_ssh };
    if (!std.mem.eql(u8, procargs.baseName(level.exe_path), "ssh")) return .{ .failed = .not_ssh };
    if (!std.mem.eql(u8, procargs.baseName(level.args[0]), "ssh")) return .{ .failed = .not_ssh };
    if (!trustedBinary(level.exe_path)) return .{ .failed = .binary_untrusted };
    var exe_buf: sys.PathBuf = undefined;
    const exe = sys.pathZ(&exe_buf, "{s}", .{level.exe_path}) catch return .{ .failed = .binary_untrusted };
    const text = gpa.alloc(u8, settings_max) catch return .{ .failed = .out_of_memory };
    defer gpa.free(text);
    const out = effective.run(gpa, text, exe, level.args[1..]) catch |err| switch (err) {
        error.OutOfMemory => return .{ .failed = .out_of_memory },
        error.TooManyArguments, error.SpawnFailed, error.OutputTooLarge, error.TimedOut, error.Failed => return .{ .failed = .check_failed },
    };
    return switch (guard.judge(out, policy)) {
        .allowed => |facts| .{ .allowed = facts },
        .refused => |r| .{ .failed = .{ .refused = Held.of(r) } },
    };
}

/// The check alone: whether the connection of `parent` may go on, and what it will do. The ssh
/// that started the proxy is checked against the computer asked for; every ssh above it, which
/// jumped through it, against all the rest, since what it forwards reaches the computer's own
/// `sshd` through this hop just the same. An ssh that only forwards its standard streams (`-W`)
/// with no ssh above it to say what it is for is not allowed.
pub fn check(gpa: std.mem.Allocator, parent: Parent, policy: guard.Policy) Checked {
    var facts: guard.Facts = undefined;
    var level: *const Parent = &parent;
    var depth: usize = 0;
    while (true) : (depth += 1) {
        if (depth >= chain_max) return .{ .failed = .stdio_without_outer };
        var level_policy = policy;
        if (depth > 0) {
            if (hasRelativeConfig(level.args)) return .{ .failed = .relative_config };
            level_policy.computer = null;
            level_policy.host = null;
            level_policy.data_dir = null;
        }
        switch (checkOne(gpa, level, level_policy)) {
            .allowed => |f| if (depth == 0) {
                facts = f;
            },
            .failed => |f| switch (f) {
                .refused => |held| {
                    var marked = held;
                    marked.outer = depth > 0;
                    return .{ .failed = .{ .refused = marked } };
                },
                else => return .{ .failed = f },
            },
        }
        if (level.outer) |above| {
            level = above;
            continue;
        }
        if (hasStdioForward(level.args)) return .{ .failed = .stdio_without_outer };
        return .{ .allowed = facts };
    }
}

/// The most `ssh -G` may print.
pub const settings_max = 128 * 1024;

/// Whether `parent` is a session Ravine opens to a server, which begins with every option of
/// `remote.fixed_options`, about to be handed a computer in its place: what the computer answers would
/// be taken for the server's engine, and what is sent to that, a secret included, would go into the
/// computer. An ssh of the user's is none, nor one that carries such a session through the computer.
fn isServerSession(parent: *const Parent) bool {
    const options = remote.fixed_options;
    if (parent.args.len <= options.len) return false;
    for (options, parent.args[1..][0..options.len]) |option, given| {
        if (!std.mem.eql(u8, option, given)) return false;
    }
    return true;
}

/// Checks `parent`, connects to `computer`, and hands the connection to ssh. Null when it did.
/// The caller sets the process to ignore SIGPIPE before a relay, where a write to ssh's pipe that
/// closed is an error to read; no signal state is changed here.
pub fn serve(gpa: std.mem.Allocator, parent: Parent, computer: u64, reach: Reach, streams: Streams, policy: guard.Policy) ?Failure {
    if (isServerSession(&parent)) return .server_session;
    var asked = policy;
    asked.computer = computer;
    const facts = switch (check(gpa, parent, asked)) {
        .allowed => |f| f,
        .failed => |f| return f,
    };
    const conn = reach.connect(computer) catch |err| switch (err) {
        error.Unreachable => return .unreachable_computer,
        error.Refused => return .refused_by_helper,
    };
    defer sys.close(conn);
    return handOver(facts, conn, streams, null);
}

/// Gives ssh the connection `conn`: passed as a descriptor when ssh asked for that, else relayed
/// to its end, or until the machine `pulse` follows is gone.
fn handOver(facts: guard.Facts, conn: Fd, streams: Streams, pulse: ?*remote.Pulse) ?Failure {
    if (facts.fdpass) {
        fdpass.send(streams.stdout, conn) catch |err| switch (err) {
            error.Failed, error.NoDescriptor => return .handoff_failed,
        };
        fdpass.waitPeerClose(streams.stdout, streams.fdpass_wait_ms);
        return null;
    }
    relayWhile(streams, conn, pulse) catch |err| switch (err) {
        error.RelayFailed => return .relay_failed,
        error.HostSilent => return .silent_host,
    };
    return null;
}

/// The way to a computer of another machine: an ssh session to the machine, which runs `ravine
/// proxy-vm <computer>` there and carries the computer's SSH connection on its standard streams.
/// The session forwards no agent and no port, whatever the user's settings say for the machine
/// (`remote.fixed_options`), and signs in to it with the user's own key: the key the computer is
/// signed in to with stays on this Mac, and goes through the session as SSH inside it.
pub const RemoteHop = struct {
    /// The name the machine is registered under, which the entry's proxy command names.
    host: []const u8,
    /// What ssh is given to reach the machine.
    target: []const u8,
    /// The engine's data directory there; null for the default one.
    remote_data: ?[]const u8 = null,
    /// The `ravine` binary's absolute path there; null runs bare `ravine` on PATH.
    remote_ravine: ?[]const u8 = null,
    ssh_path: [:0]const u8 = remote.ssh_default,
    connect_timeout_s: u16 = 10,
    /// When the machine is asked for a sign of life, over a connection the user shares.
    pulse_times: remote.Pulse.Times = .{},
    /// The session, while one runs.
    session: ?remote.Pid = null,
    /// Whether a session to the machine was ever asked for: false for a connection the check
    /// refused, of which nothing reached the machine.
    asked: bool = false,

    /// Starts the session, and returns this end of it.
    fn open(self: *RemoteHop, computer: u64) remote.SpawnError!Fd {
        self.asked = true;
        if (self.remote_ravine) |p| if (!io.hosts.validRemoteData(p)) return error.BadWord;
        var id_buf: [24]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "{d}", .{computer}) catch |err| switch (err) {
            error.NoSpaceLeft => return error.BadWord,
        };
        var words: [5][]const u8 = .{ self.remote_ravine orelse "ravine", "proxy-vm", id, "--data", "" };
        const command: []const []const u8 = if (self.remote_data) |d| blk: {
            words[4] = d;
            break :blk &words;
        } else words[0..3];
        const started = try remote.spawn(self.ssh_path, self.target, command, self.connect_timeout_s);
        self.session = started.pid;
        return started.fd;
    }

    /// Ends the session and takes its exit.
    fn end(self: *RemoteHop) void {
        if (self.session) |pid| remote.reap(pid);
        self.session = null;
    }
};

/// As `serve`, for the computer `computer` of the machine `hop` reaches. The check comes first,
/// here: only a connection it allows starts the session to the other machine.
pub fn serveRemote(gpa: std.mem.Allocator, parent: Parent, computer: u64, hop: *RemoteHop, streams: Streams, policy: guard.Policy) ?Failure {
    if (isServerSession(&parent)) return .server_session;
    var asked = policy;
    asked.computer = computer;
    asked.host = hop.host;
    const facts = switch (check(gpa, parent, asked)) {
        .allowed => |f| f,
        .failed => |f| return f,
    };
    const conn = hop.open(computer) catch |err| switch (err) {
        error.BadWord, error.SpawnFailed => return .unreachable_host,
    };
    // A computer is silent for as long as it is paused, so its silence says nothing: the machine is
    // what is asked.
    var pulse: ?remote.Pulse = if (facts.fdpass) null else .start(hop.ssh_path, hop.target, hop.connect_timeout_s, hop.pulse_times);
    const failed = handOver(facts, conn, streams, if (pulse) |*p| p else null);
    if (pulse) |*p| p.end();
    sys.close(conn);
    // A session whose connection was passed to ssh carries it, and ends with it. One this proxy
    // relayed through, or could not hand over, is ended here.
    if (!facts.fdpass or failed != null) hop.end();
    return failed;
}

/// The short options of ssh that take an argument.
const options_with_argument = "bBcDEeFIiJLlmOoPpQRSWw";

/// Whether the arguments of an ssh ask it to forward its standard input and output (`-W`), as
/// ssh does for each hop of a jump (`-J`, `ProxyJump`). Read as ssh reads them: options may be
/// joined (`-nNW`), their argument may follow or be joined, the first word that is no option is
/// the host, options go on after the host, and the next word that is none begins the command.
pub fn hasStdioForward(args: []const []const u8) bool {
    var host_seen = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) return false;
        if (a.len < 2 or a[0] != '-') {
            if (host_seen) return false;
            host_seen = true;
            continue;
        }
        var j: usize = 1;
        while (j < a.len) : (j += 1) {
            const ch = a[j];
            if (std.mem.indexOfScalar(u8, options_with_argument, ch) == null) continue;
            if (ch == 'W') return true;
            // The rest of the word is the argument, or else the next word is.
            if (j + 1 == a.len) i += 1;
            break;
        }
    }
    return false;
}

/// Whether `path` passed to `-F` is cwd-independent: an absolute path or OpenSSH's `none`.
/// OpenSSH does not expand `~` in `-F`, so `~/...` is treated as relative to cwd and refused.
fn isAbsoluteOrNoneConfig(path: []const u8) bool {
    if (path.len > 0 and path[0] == '/') return true;
    return std.ascii.eqlIgnoreCase(path, "none");
}

/// Whether the arguments of an ssh pass any `-F` config path that depends on the working
/// directory (not starting with `/` and not `none`), or a bare `-F` with a missing argument.
pub fn hasRelativeConfig(args: []const []const u8) bool {
    var host_seen = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) return false;
        if (a.len < 2 or a[0] != '-') {
            if (host_seen) return false;
            host_seen = true;
            continue;
        }
        var j: usize = 1;
        while (j < a.len) : (j += 1) {
            const ch = a[j];
            if (std.mem.indexOfScalar(u8, options_with_argument, ch) == null) continue;
            if (ch == 'F') {
                const path = if (j + 1 < a.len) a[j + 1 ..] else blk: {
                    if (i + 1 >= args.len) return true;
                    i += 1;
                    break :blk args[i];
                };
                if (!isAbsoluteOrNoneConfig(path)) return true;
                break;
            }
            if (j + 1 == a.len) i += 1;
            break;
        }
    }
    return false;
}

/// The bytes held between one end and the other.
pub const chunk = 64 * 1024;

pub const RelayError = error{RelayFailed};

/// The bytes on their way from one end to the other.
const Direction = struct {
    buf: [chunk]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    /// The source ended: nothing more is read.
    closed: bool = false,

    fn held(self: *const Direction) []const u8 {
        return self.buf[self.start..self.end];
    }

    fn room(self: *const Direction) bool {
        return !self.closed and self.held().len < self.buf.len;
    }

    /// Reads what `fd` has, as much as there is room for.
    fn fill(self: *Direction, fd: Fd) RelayError!void {
        while (self.room()) {
            if (self.end == self.buf.len) {
                std.mem.copyForwards(u8, &self.buf, self.held());
                self.end -= self.start;
                self.start = 0;
            }
            const got = (socket.recvSome(fd, self.buf[self.end..]) catch return error.RelayFailed) orelse return;
            if (got == 0) self.closed = true;
            self.end += got;
        }
    }

    /// The first `n` bytes held are on their way.
    fn drop(self: *Direction, n: usize) void {
        self.start += n;
        if (self.start == self.end) {
            self.start = 0;
            self.end = 0;
        }
    }
};

/// Writes to `fd`, a pipe or a socket, what it takes now: the bytes written, 0 when it takes none.
fn writeSome(fd: Fd, bytes: []const u8) RelayError!usize {
    while (true) {
        const rc = c.write(fd, bytes.ptr, bytes.len);
        if (rc >= 0) return @intCast(rc);
        switch (c.errno(rc)) {
            .INTR => continue,
            .AGAIN => return 0,
            else => return error.RelayFailed,
        }
    }
}

/// Copies between ssh's pipes and the connection, each direction through a buffer of `chunk`
/// bytes, until the connection ends and what it sent is written. ssh's output closing ends it at
/// once. The end of ssh's input shuts the connection's sending side, as a close would; a
/// connection that stops reading ends only the way up, and the way down is written to its end.
pub fn relay(streams: Streams, conn: Fd) RelayError!void {
    relayWhile(streams, conn, null) catch |err| switch (err) {
        error.RelayFailed => return error.RelayFailed,
        // Said of a pulse alone.
        error.HostSilent => return error.RelayFailed,
    };
}

/// As `relay`, for a connection through the machine `pulse` follows, which ends once that is gone.
fn relayWhile(streams: Streams, conn: Fd, pulse: ?*remote.Pulse) (RelayError || error{HostSilent})!void {
    socket.setNonBlocking(conn) catch return error.RelayFailed;
    socket.setNonBlocking(streams.stdin) catch return error.RelayFailed;
    socket.setNonBlocking(streams.stdout) catch return error.RelayFailed;
    // A write to a socket whose peer is gone is an error here, not a signal.
    socket.noSigpipe(conn);
    socket.noSigpipe(streams.stdout);
    // Up: from ssh's input to the connection. Down: from the connection to ssh's output.
    var up: Direction = .{};
    var down: Direction = .{};
    var shut = false;
    while (true) {
        if (up.closed and up.held().len == 0 and !shut) {
            _ = c.shutdown(conn, c.SHUT.WR);
            shut = true;
        }
        if (down.closed and down.held().len == 0) return;
        const up_waits = up.held().len > 0;
        const down_waits = down.held().len > 0;
        // `poll` passes over a descriptor below 0.
        var fds = [_]socket.PollFd{
            .{ .fd = if (up.room()) streams.stdin else -1, .events = socket.poll_in, .revents = 0 },
            .{ .fd = if (down.room()) conn else -1, .events = socket.poll_in, .revents = 0 },
            .{ .fd = if (up_waits) conn else -1, .events = socket.poll_out, .revents = 0 },
            .{ .fd = if (down_waits) streams.stdout else -1, .events = socket.poll_out, .revents = 0 },
            .{ .fd = if (pulse) |p| p.waitFd() else -1, .events = socket.poll_in, .revents = 0 },
        };
        _ = socket.pollMany(&fds, if (pulse) |p| p.waitMs() else -1) catch return error.RelayFailed;
        if (fds[0].revents != 0) try up.fill(streams.stdin);
        if (fds[1].revents != 0) try down.fill(conn);
        if (pulse) |p| {
            if (fds[1].revents != 0) p.heard();
            if (!p.beats()) return error.HostSilent;
        }
        // What was just read is written at once; what waited is, once its end takes it.
        if (!up_waits or fds[2].revents != 0) while (up.held().len > 0) {
            const sent = socket.sendSome(conn, up.held()) catch |err| switch (err) {
                // The computer reads no more. What it still sends is written to ssh all the
                // same, and what ssh sends after this is dropped.
                error.SendFailed => {
                    up.drop(up.held().len);
                    up.closed = true;
                    shut = true;
                    break;
                },
            };
            if (sent == 0) break;
            up.drop(sent);
        };
        if (!down_waits or fds[3].revents != 0) while (down.held().len > 0) {
            const put = try writeSome(streams.stdout, down.held());
            if (put == 0) break;
            down.drop(put);
        };
    }
}

const testing = std.testing;
const testdir = @import("io").testdir;

fn pair() ![2]Fd {
    var fds: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.TestUnexpectedResult;
    for (fds) |fd| {
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) {
            sys.close(fds[0]);
            sys.close(fds[1]);
            return error.TestUnexpectedResult;
        }
    }
    return fds;
}

fn pipeFds() ![2]Fd {
    var fds: [2]Fd = undefined;
    if (c.pipe(&fds) != 0) return error.TestUnexpectedResult;
    for (fds) |fd| {
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) {
            sys.close(fds[0]);
            sys.close(fds[1]);
            return error.TestUnexpectedResult;
        }
    }
    return fds;
}

const RelayRun = struct {
    streams: Streams,
    conn: Fd,
    result: ?RelayError = null,
    ok: bool = false,

    fn run(self: *RelayRun) void {
        if (relay(self.streams, self.conn)) |_| {
            self.ok = true;
        } else |err| self.result = err;
    }
};

test "bytes go both ways between ssh's pipes and the connection, in order, and the end of one ends the other" {
    const in = try pipeFds(); // ssh writes in[1], the proxy reads in[0]
    const out = try pipeFds(); // the proxy writes out[1], ssh reads out[0]
    const link = try pair(); // the proxy holds link[0]; the computer is link[1]
    var run: RelayRun = .{ .streams = .{ .stdin = in[0], .stdout = out[1] }, .conn = link[0] };
    const t = try std.Thread.spawn(.{}, RelayRun.run, .{&run});

    // More than a buffer goes up, in order.
    var big: [chunk * 3 + 17]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 31);
    const writer = try std.Thread.spawn(.{}, struct {
        fn go(fd: Fd, bytes: []const u8) void {
            sys.writeAll(fd, bytes) catch {};
            sys.close(fd);
        }
    }.go, .{ in[1], &big });
    var got_up: [big.len]u8 = undefined;
    try testing.expectEqual(big.len, try sys.readFull(link[1], &got_up));
    try testing.expectEqualSlices(u8, &big, &got_up);
    writer.join();
    // ssh's input ended: the computer sees the end of its input.
    var one: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try sys.readFull(link[1], &one));

    // Down, over a buffer too.
    const sender = try std.Thread.spawn(.{}, struct {
        fn go(fd: Fd, bytes: []const u8) void {
            sys.writeAll(fd, bytes) catch {};
            sys.close(fd);
        }
    }.go, .{ link[1], &big });
    var got_down: [big.len]u8 = undefined;
    try testing.expectEqual(big.len, try sys.readFull(out[0], &got_down));
    try testing.expectEqualSlices(u8, &big, &got_down);
    sender.join();
    t.join();
    try testing.expect(run.ok);
    // Nothing is left to read of ssh's side.
    sys.close(out[1]);
    try testing.expectEqual(@as(usize, 0), try sys.readFull(out[0], &one));
    sys.close(out[0]);
    sys.close(in[0]);
    sys.close(link[0]);
}

/// SIGPIPE ignored while a test runs, and as it was after: a pipe whose reader is gone is an error
/// to read for the relay, and no signal state is left behind.
const IgnoredSigpipe = struct {
    old: std.posix.Sigaction,

    fn set() IgnoredSigpipe {
        var act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(.PIPE, &act, &old);
        return .{ .old = old };
    }

    fn restore(self: *IgnoredSigpipe) void {
        std.posix.sigaction(.PIPE, &self.old, null);
    }
};

test "a pipe that closes while the computer talks is an end, not a signal" {
    var ignored = IgnoredSigpipe.set();
    defer ignored.restore();
    const in = try pipeFds();
    const out = try pipeFds();
    const link = try pair();
    var run: RelayRun = .{ .streams = .{ .stdin = in[0], .stdout = out[1] }, .conn = link[0] };
    // ssh is gone: nobody reads what the proxy writes.
    sys.close(out[0]);
    const t = try std.Thread.spawn(.{}, RelayRun.run, .{&run});
    try sys.writeAll(link[1], "data for nobody");
    t.join();
    try testing.expectEqual(@as(?RelayError, error.RelayFailed), run.result);
    sys.close(out[1]);
    sys.close(in[0]);
    sys.close(in[1]);
    sys.close(link[0]);
    sys.close(link[1]);
}

test "a computer that stops reading still has what it sent written to ssh" {
    const in = try pipeFds();
    const out = try pipeFds();
    const link = try pair();
    var run: RelayRun = .{ .streams = .{ .stdin = in[0], .stdout = out[1] }, .conn = link[0] };
    // The computer reads nothing more: what ssh sends fails to be written.
    try testing.expectEqual(@as(c_int, 0), c.shutdown(link[1], c.SHUT.RD));
    const t = try std.Thread.spawn(.{}, RelayRun.run, .{&run});
    try sys.writeAll(in[1], "dropped on the way up");
    // A reply of more than a pipe's room, which reaches ssh whole although the way up failed.
    var big: [chunk + 1000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 7);
    const sender = try std.Thread.spawn(.{}, struct {
        fn go(fd: Fd, bytes: []const u8) void {
            sys.writeAll(fd, bytes) catch {};
            sys.close(fd);
        }
    }.go, .{ link[1], &big });
    var got: [big.len]u8 = undefined;
    try testing.expectEqual(big.len, try sys.readFull(out[0], &got));
    try testing.expectEqualSlices(u8, &big, &got);
    sender.join();
    sys.close(in[1]);
    t.join();
    try testing.expect(run.ok);
    sys.close(in[0]);
    sys.close(out[0]);
    sys.close(out[1]);
    sys.close(link[0]);
}

/// The ssh that is its own parent in these tests: arguments for `-G` against a file.
fn parentOf(cfg: []const u8, args: []const []const u8, storage: *[32][]const u8) Parent {
    return parentFor(cfg, args, "main", storage);
}

/// As `parentOf`, for the entry `alias`.
fn parentFor(cfg: []const u8, args: []const []const u8, alias: []const u8, storage: *[32][]const u8) Parent {
    storage[0] = "ssh";
    storage[1] = "-F";
    storage[2] = cfg;
    for (args, 0..) |a, i| storage[3 + i] = a;
    storage[3 + args.len] = alias;
    return .{ .exe_path = "/usr/bin/ssh", .args = storage[0 .. 4 + args.len] };
}

/// The settings and the stand-in ssh of a connection to `main.devbox`, computer 7 of the host
/// `devbox`. The stand-in notes that it ran, and with what, in a file, then carries bytes as a
/// relay does: it sends back what it is sent.
const RemoteSetup = struct {
    td: testdir.TestDir,
    cfg: [:0]const u8,
    cfg_buf: sys.PathBuf,
    fake: [:0]const u8,
    fake_buf: sys.PathBuf,
    ran_buf: sys.PathBuf,
    ran: [:0]const u8,

    fn make(self: *RemoteSetup) !void {
        self.td = try testdir.make();
        errdefer self.td.remove();
        self.cfg = try testconf.writeEntries(&self.td, &self.cfg_buf, &.{ testconf.entry(7), testconf.remoteEntry(7) }, "");
        self.ran = try sys.pathZ(&self.ran_buf, "{s}/ran", .{self.td.path()});
        var body: [sys.path_max + 64]u8 = undefined;
        self.fake = try remote.writeFakeSsh(self.td.path(), "fake-ssh", try std.fmt.bufPrint(&body, "echo \"$RAVINE_TARGET $*\" > '{s}'\nexec cat", .{self.ran}), &self.fake_buf);
    }

    fn hop(self: *const RemoteSetup) RemoteHop {
        return .{ .host = "devbox", .target = "me@devbox.example", .ssh_path = self.fake };
    }

    /// What the stand-in was run with, or null when it never ran.
    fn ranWith(self: *const RemoteSetup) !?[]u8 {
        return self.ranWithAlloc(testing.allocator);
    }

    fn ranWithAlloc(self: *const RemoteSetup, gpa: std.mem.Allocator) !?[]u8 {
        return sys.readFileAlloc(gpa, self.ran, 4096) catch |err| switch (err) {
            error.NotFound => null,
            else => |e| e,
        };
    }
};

const runProxyCasesParallel = testdir.runCasesParallel;

test "remote-ssh-hop-refuses-forbidden-forwarding-locally: a connection that forwards the agent or a port is refused here, before any session to the host" {
    var setup: RemoteSetup = undefined;
    try setup.make();
    defer setup.td.remove();
    const Case = struct { args: []const []const u8, reason: guard.Reason };
    const cases = [_]Case{
        .{ .args = &.{"-A"}, .reason = .forward_agent },
        .{ .args = &.{ "-o", "ForwardAgent=yes" }, .reason = .forward_agent },
        .{ .args = &.{ "-R", "1080" }, .reason = .remote_forward },
        .{ .args = &.{ "-R", "8080:127.0.0.1:80" }, .reason = .remote_forward },
        .{ .args = &.{"-X"}, .reason = .forward_x11 },
        .{ .args = &.{ "-o", "ControlMaster=yes", "-S", "/tmp/m" }, .reason = .control_master },
        .{ .args = &.{ "-o", "SendEnv=AWS_*" }, .reason = .send_env },
        .{ .args = &.{ "-o", "StrictHostKeyChecking=no" }, .reason = .host_key_checking },
        .{ .args = &.{ "-o", "ProxyUseFdpass=yes" }, .reason = .proxy_fdpass },
    };
    const Ctx = struct { setup: *const RemoteSetup, cases: []const Case };
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, ctx: Ctx) !void {
            const case = ctx.cases[idx];
            var storage: [32][]const u8 = undefined;
            const parent = parentFor(ctx.setup.cfg, case.args, "main.devbox", &storage);
            var hop = ctx.setup.hop();
            const in = try pipeFds();
            defer {
                sys.close(in[0]);
                sys.close(in[1]);
            }
            const out = try pipeFds();
            var out_write_open = true;
            defer {
                if (out_write_open) sys.close(out[1]);
                sys.close(out[0]);
            }
            const failure = serveRemote(w_gpa, parent, 7, &hop, .{ .stdin = in[0], .stdout = out[1] }, .{}) orelse return error.TestUnexpectedResult;
            switch (failure) {
                .refused => |*h| {
                    try testing.expectEqual(case.reason, h.reason);
                    try testing.expect(!h.outer);
                },
                else => return error.TestUnexpectedResult,
            }
            // No session was asked for: the stand-in ssh never ran, and nothing was written to ssh.
            try testing.expect(!hop.asked);
            try testing.expect(hop.session == null);
            sys.close(out[1]);
            out_write_open = false;
            var one: [1]u8 = undefined;
            try testing.expectEqual(@as(usize, 0), try sys.readFull(out[0], &one));
        }
    };
    try runProxyCasesParallel(cases.len, Ctx{ .setup = &setup, .cases = &cases }, Runner.run);
    try testing.expect((try setup.ranWith()) == null);
}

const RemoteRun = struct {
    parent: Parent,
    hop: *RemoteHop,
    streams: Streams,
    failure: ?Failure = null,

    fn go(self: *RemoteRun) void {
        self.failure = serveRemote(testing.allocator, self.parent, 7, self.hop, self.streams, .{});
    }
};

test "remote-computer-reached-over-ssh-relay-with-local-guard: a plain connection passes the check here, then goes through a session to the host" {
    var setup: RemoteSetup = undefined;
    try setup.make();
    defer setup.td.remove();
    var storage: [32][]const u8 = undefined;
    // A local forward carries nothing of the Mac into the computer: an editor needs it.
    const parent = parentFor(setup.cfg, &.{ "-L", "25555:127.0.0.1:22722" }, "main.devbox", &storage);
    var hop = setup.hop();
    const in = try pipeFds();
    const out = try pipeFds();
    var run: RemoteRun = .{ .parent = parent, .hop = &hop, .streams = .{ .stdin = in[0], .stdout = out[1] } };
    const t = try std.Thread.spawn(.{}, RemoteRun.go, .{&run});
    try sys.writeAll(in[1], "SSH-2.0-mac\r\n");
    var buf: [13]u8 = undefined;
    try testing.expectEqual(@as(usize, 13), try sys.readFull(out[0], &buf));
    try testing.expectEqualStrings("SSH-2.0-mac\r\n", &buf);
    // The session ran `ravine proxy-vm` of that computer on the host's target, and nothing else.
    const ran = (try setup.ranWith()) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(ran);
    try testing.expectEqualStrings("me@devbox.example ravine proxy-vm 7\n", ran);
    try testing.expect(hop.asked);
    const session = hop.session orelse return error.TestUnexpectedResult;
    // ssh's input ends: the session ends with it, and the proxy takes its exit.
    sys.close(in[1]);
    t.join();
    try testing.expect(run.failure == null);
    try testing.expect(hop.session == null);
    var status: c_int = 0;
    try testing.expectEqual(@as(c_int, -1), c.waitpid(session, &status, c.W.NOHANG));
    try testing.expectEqual(c.E.CHILD, c.errno(@as(c_int, -1)));
    for ([_]Fd{ in[0], out[0], out[1] }) |fd| sys.close(fd);
}

test "a computer behind a connection the user shares may be silent for ever, and its connection ends once its machine is gone" {
    var setup: RemoteSetup = undefined;
    try setup.make();
    defer setup.td.remove();
    // The session is open and brings nothing, as that of a paused computer. The machine answers three
    // times, and then no more.
    const body =
        \\cd '{s}'
        \\[ "$*" = true ] || exec sleep 600
        \\echo asked >> asked
        \\[ "$(wc -l < asked)" -gt 3 ] && exec sleep 600
        \\exit 0
    ;
    var body_buf: [sys.path_max + 512]u8 = undefined;
    var fake_buf: sys.PathBuf = undefined;
    const fake = try remote.writeFakeSsh(setup.td.path(), "shared-ssh", try std.fmt.bufPrint(&body_buf, body, .{setup.td.path()}), &fake_buf);
    try testdir.writeFile(setup.td.path(), "shared-ssh.shared", "");
    var storage: [32][]const u8 = undefined;
    const parent = parentFor(setup.cfg, &.{}, "main.devbox", &storage);
    var hop = setup.hop();
    hop.ssh_path = fake;
    hop.pulse_times = .{ .quiet_ms = 1, .answer_ms = 500 };
    const in = try pipeFds();
    const out = try pipeFds();
    defer for ([_]Fd{ in[0], in[1], out[0], out[1] }) |fd| sys.close(fd);
    var run: RemoteRun = .{ .parent = parent, .hop = &hop, .streams = .{ .stdin = in[0], .stdout = out[1] } };
    const t = try std.Thread.spawn(.{}, RemoteRun.go, .{&run});
    t.join();
    try testing.expectEqual(Failure.silent_host, run.failure.?);
    try testing.expect(hop.session == null);
    var asked_buf: sys.PathBuf = undefined;
    const asked = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&asked_buf, "{s}/asked", .{setup.td.path()}), 4096);
    defer testing.allocator.free(asked);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, asked, "\n"));
}

test "a connection to a computer of another host is checked against that host's entry, and its data directory is given to the host" {
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, _: void) !void {
            var setup: RemoteSetup = undefined;
            try setup.make();
            defer setup.td.remove();
            switch (idx) {
                0 => {
                    // The entry of this machine's computer 7 is no entry of devbox's: no session is started.
                    var storage: [32][]const u8 = undefined;
                    const parent = parentFor(setup.cfg, &.{}, "main", &storage);
                    var hop = setup.hop();
                    const out = try pipeFds();
                    defer {
                        sys.close(out[0]);
                        sys.close(out[1]);
                    }
                    const failure = serveRemote(w_gpa, parent, 7, &hop, .{ .stdout = out[1] }, .{}) orelse return error.TestUnexpectedResult;
                    switch (failure) {
                        .refused => |*h| try testing.expectEqual(guard.Reason.other_computer, h.reason),
                        else => return error.TestUnexpectedResult,
                    }
                    try testing.expect(!hop.asked);
                    const ran = try setup.ranWithAlloc(w_gpa);
                    defer if (ran) |s| w_gpa.free(s);
                    try testing.expect(ran == null);
                },
                1 => {
                    // Nor is devbox's entry one of this machine: its helper is never asked.
                    var storage: [32][]const u8 = undefined;
                    const parent = parentFor(setup.cfg, &.{}, "main.devbox", &storage);
                    const computer = try pair();
                    var fixed: FixedReach = .{ .fd = computer[0] };
                    defer {
                        if (fixed.asked == 0) sys.close(computer[0]);
                        sys.close(computer[1]);
                    }
                    const out = try pipeFds();
                    defer {
                        sys.close(out[0]);
                        sys.close(out[1]);
                    }
                    const failure = serve(w_gpa, parent, 7, fixed.reach(), .{ .stdout = out[1] }, .{}) orelse return error.TestUnexpectedResult;
                    switch (failure) {
                        .refused => |*h| try testing.expectEqual(guard.Reason.other_computer, h.reason),
                        else => return error.TestUnexpectedResult,
                    }
                    try testing.expectEqual(@as(u64, 0), fixed.asked);
                },
                2 => {
                    // A host registered with a data directory of its own is given it.
                    var storage: [32][]const u8 = undefined;
                    const parent = parentFor(setup.cfg, &.{}, "main.devbox", &storage);
                    var hop = setup.hop();
                    hop.remote_data = "/srv/ravine";
                    const in = try pipeFds();
                    sys.close(in[1]);
                    defer sys.close(in[0]);
                    const out = try pipeFds();
                    defer {
                        sys.close(out[0]);
                        sys.close(out[1]);
                    }
                    try testing.expect(serveRemote(w_gpa, parent, 7, &hop, .{ .stdin = in[0], .stdout = out[1] }, .{}) == null);
                    const ran = (try setup.ranWithAlloc(w_gpa)) orelse return error.TestUnexpectedResult;
                    defer w_gpa.free(ran);
                    try testing.expectEqualStrings("me@devbox.example ravine proxy-vm 7 --data /srv/ravine\n", ran);
                },
                3 => {
                    // A host registered with an absolute ravine path runs it instead of bare ravine.
                    var storage: [32][]const u8 = undefined;
                    const parent = parentFor(setup.cfg, &.{}, "main.devbox", &storage);
                    var hop = setup.hop();
                    hop.remote_data = "/srv/ravine";
                    hop.remote_ravine = "/home/u/.local/bin/ravine";
                    const in = try pipeFds();
                    sys.close(in[1]);
                    defer sys.close(in[0]);
                    const out = try pipeFds();
                    defer {
                        sys.close(out[0]);
                        sys.close(out[1]);
                    }
                    try testing.expect(serveRemote(w_gpa, parent, 7, &hop, .{ .stdin = in[0], .stdout = out[1] }, .{}) == null);
                    const ran = (try setup.ranWithAlloc(w_gpa)) orelse return error.TestUnexpectedResult;
                    defer w_gpa.free(ran);
                    try testing.expectEqualStrings("me@devbox.example /home/u/.local/bin/ravine proxy-vm 7 --data /srv/ravine\n", ran);
                },
                4 => {
                    // A target ssh would read as an option starts nothing.
                    var storage: [32][]const u8 = undefined;
                    const parent = parentFor(setup.cfg, &.{}, "main.devbox", &storage);
                    var hop = setup.hop();
                    hop.target = "-oProxyCommand=evil";
                    const out = try pipeFds();
                    defer {
                        sys.close(out[0]);
                        sys.close(out[1]);
                    }
                    const failure = serveRemote(w_gpa, parent, 7, &hop, .{ .stdout = out[1] }, .{}) orelse return error.TestUnexpectedResult;
                    try testing.expect(failure == .unreachable_host);
                },
                else => unreachable,
            }
        }
    };
    try runProxyCasesParallel(5, {}, Runner.run);
}

const Setup = struct {
    td: testdir.TestDir,
    cfg: [:0]const u8,
    cfg_buf: sys.PathBuf,

    /// The user's settings with the entry `main` of `computer`, and `after`.
    fn make(self: *Setup, computer: u64, after: []const u8) !void {
        self.td = try testdir.make();
        errdefer self.td.remove();
        self.cfg = try testconf.write(&self.td, &self.cfg_buf, computer, after);
    }
};

const FixedReach = struct {
    fd: ?Fd,
    asked: u64 = 0,
    fn reach(self: *FixedReach) Reach {
        return .{ .ctx = self, .connect_fn = connect };
    }
    fn connect(ctx: *const anyopaque, computer: u64) reach_mod.Error!Fd {
        const self: *FixedReach = @ptrCast(@alignCast(@constCast(ctx)));
        self.asked = computer;
        return self.fd orelse error.Unreachable;
    }
};

test "an allowed connection hands its socket to ssh with the descriptor passed" {
    var setup: Setup = undefined;
    try setup.make(42, "");
    defer setup.td.remove();
    var storage: [32][]const u8 = undefined;
    const parent = parentOf(setup.cfg, &.{ "-L", "25555:127.0.0.1:22722" }, &storage);
    // ssh's end of the socket it gave as the proxy's output, and the computer's connection.
    const ssh_side = try pair();
    const computer = try pair();
    var fixed: FixedReach = .{ .fd = computer[0] };
    const HandoffRun = struct {
        parent: Parent,
        fixed: *FixedReach,
        stdout: Fd,
        failure: ?Failure = null,
        fn go(self: *@This()) void {
            self.failure = serve(testing.allocator, self.parent, 42, self.fixed.reach(), .{ .stdout = self.stdout }, .{});
        }
    };
    var run: HandoffRun = .{ .parent = parent, .fixed = &fixed, .stdout = ssh_side[1] };
    const t = try std.Thread.spawn(.{}, HandoffRun.go, .{&run});
    // ssh receives the descriptor and closes its end of the carrying socket, releasing the proxy.
    const got = try fdpass.recv(ssh_side[0]);
    sys.close(ssh_side[0]);
    t.join();
    sys.close(ssh_side[1]);
    try testing.expect(run.failure == null);
    try testing.expectEqual(@as(u64, 42), fixed.asked);
    try sys.writeAll(computer[1], "SSH-2.0-test\r\n");
    var buf: [14]u8 = undefined;
    try testing.expectEqual(@as(usize, 14), try sys.readFull(got, &buf));
    try testing.expectEqualStrings("SSH-2.0-test\r\n", &buf);
    sys.close(got);
    sys.close(computer[1]);
}

const ServeRun = struct {
    parent: Parent,
    fixed: *FixedReach,
    streams: Streams,
    failure: ?Failure = null,

    fn go(self: *ServeRun) void {
        self.failure = serve(testing.allocator, self.parent, 5, self.fixed.reach(), self.streams, .{});
    }
};

test "without ProxyUseFdpass the connection is relayed until it ends" {
    var setup: Setup = undefined;
    try setup.make(5, "");
    defer setup.td.remove();
    var storage: [32][]const u8 = undefined;
    const parent = parentOf(setup.cfg, &.{ "-o", "ProxyUseFdpass=no" }, &storage);
    const in = try pipeFds();
    const out = try pipeFds();
    const computer = try pair();
    var fixed: FixedReach = .{ .fd = computer[0] };
    var run: ServeRun = .{ .parent = parent, .fixed = &fixed, .streams = .{ .stdin = in[0], .stdout = out[1] } };
    const t = try std.Thread.spawn(.{}, ServeRun.go, .{&run});
    try sys.writeAll(in[1], "hello");
    var buf: [5]u8 = undefined;
    try testing.expectEqual(@as(usize, 5), try sys.readFull(computer[1], &buf));
    try testing.expectEqualStrings("hello", &buf);
    try sys.writeAll(computer[1], "world");
    try testing.expectEqual(@as(usize, 5), try sys.readFull(out[0], &buf));
    try testing.expectEqualStrings("world", &buf);
    sys.close(computer[1]);
    t.join();
    try testing.expect(run.failure == null);
    sys.close(in[0]);
    sys.close(in[1]);
    sys.close(out[0]);
    sys.close(out[1]);
}

test "a refused connection is never connected, and says why" {
    var setup: Setup = undefined;
    try setup.make(9, "");
    defer setup.td.remove();
    const Case = struct { args: []const []const u8, reason: guard.Reason };
    const cases = [_]Case{
        .{ .args = &.{"-A"}, .reason = .forward_agent },
        .{ .args = &.{"-X"}, .reason = .forward_x11 },
        .{ .args = &.{ "-R", "1080" }, .reason = .remote_forward },
        .{ .args = &.{ "-o", "ControlMaster=yes", "-S", "/tmp/m" }, .reason = .control_master },
        .{ .args = &.{ "-o", "SendEnv=AWS_*" }, .reason = .send_env },
        .{ .args = &.{ "-o", "EnableEscapeCommandline=yes" }, .reason = .escape_commandline },
        .{ .args = &.{ "-o", "KbdInteractiveAuthentication=yes" }, .reason = .keyboard_login },
    };
    const Ctx = struct { cfg: []const u8, cases: []const Case };
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, ctx: Ctx) !void {
            const case = ctx.cases[idx];
            var storage: [32][]const u8 = undefined;
            const parent = parentOf(ctx.cfg, case.args, &storage);
            const computer = try pair();
            var fixed: FixedReach = .{ .fd = computer[0] };
            defer {
                if (fixed.asked == 0) sys.close(computer[0]);
                sys.close(computer[1]);
            }
            const ssh_side = try pair();
            var ssh_write_open = true;
            defer {
                if (ssh_write_open) sys.close(ssh_side[1]);
                sys.close(ssh_side[0]);
            }
            const failure = serve(w_gpa, parent, 9, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
            switch (failure) {
                .refused => |*h| {
                    try testing.expectEqual(case.reason, h.reason);
                    var text: [512]u8 = undefined;
                    var w: Writer = .fixed(&text);
                    try describe(&w, failure);
                    try testing.expect(std.mem.startsWith(u8, w.buffered(), "connection refused: "));
                },
                else => return error.TestUnexpectedResult,
            }
            // No connection was asked for, and nothing was passed to ssh.
            try testing.expectEqual(@as(u64, 0), fixed.asked);
            sys.close(ssh_side[1]);
            ssh_write_open = false;
            var one: [1]u8 = undefined;
            try testing.expectEqual(@as(usize, 0), try sys.readFull(ssh_side[0], &one));
        }
    };
    try runProxyCasesParallel(cases.len, Ctx{ .cfg = setup.cfg, .cases = &cases }, Runner.run);
}

test "a parent that is not ssh, or has no readable settings, is refused before anything runs" {
    var setup: Setup = undefined;
    try setup.make(1, "");
    defer setup.td.remove();
    const computer = try pair();
    defer sys.close(computer[0]);
    defer sys.close(computer[1]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    const not_ssh = [_]Parent{
        .{ .exe_path = "/bin/zsh", .args = &.{ "zsh", "-c", "ravine proxy 1" } },
        .{ .exe_path = "/usr/bin/ssh", .args = &.{ "evil", "main" } },
        .{ .exe_path = "/tmp/ssh-wrapper", .args = &.{ "ssh", "main" } },
        .{ .exe_path = "/usr/bin/ssh", .args = &.{} },
        .{ .exe_path = "/usr/bin/sshd", .args = &.{ "sshd", "main" } },
    };
    for (not_ssh) |p| {
        const f = serve(testing.allocator, p, 1, fixed.reach(), .{ .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
        try testing.expect(f == .not_ssh);
    }
    // ssh says nothing of its settings for these.
    var storage: [32][]const u8 = undefined;
    var parent = parentOf(setup.cfg, &.{}, &storage);
    parent.args = &.{ "ssh", "-V" };
    const quiet = serve(testing.allocator, parent, 1, fixed.reach(), .{ .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
    switch (quiet) {
        .refused => |*h| try testing.expectEqual(guard.Reason.missing_setting, h.reason),
        else => return error.TestUnexpectedResult,
    }
    parent.args = &.{ "ssh", "-o", "NoSuchOption=1", "main" };
    const broken = serve(testing.allocator, parent, 1, fixed.reach(), .{ .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(broken == .check_failed);
    try testing.expectEqual(@as(u64, 0), fixed.asked);
}

test "a computer that does not answer is a failure and nothing is passed" {
    var setup: Setup = undefined;
    try setup.make(3, "");
    defer setup.td.remove();
    var storage: [32][]const u8 = undefined;
    const parent = parentOf(setup.cfg, &.{}, &storage);
    var fixed: FixedReach = .{ .fd = null };
    const ssh_side = try pair();
    defer sys.close(ssh_side[0]);
    defer sys.close(ssh_side[1]);
    const f = serve(testing.allocator, parent, 3, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(f == .unreachable_computer);
}

test "the arguments that ask ssh to forward its standard streams are found as ssh reads them" {
    const yes = [_][]const []const u8{
        &.{ "ssh", "-W", "h:1", "main" },
        &.{ "ssh", "-Wh:1", "main" },
        &.{ "ssh", "-nNW", "h:1", "main" },
        &.{ "ssh", "-nNWh:1", "main" },
        &.{ "ssh", "main", "-W", "h:1" },
        &.{ "ssh", "-o", "X=y", "-W", "h:1", "main" },
        &.{ "ssh", "-F", "cfg", "-l", "u", "-W", "[::1]:22", "main" },
    };
    for (yes) |args| try testing.expect(hasStdioForward(args));
    const no = [_][]const []const u8{
        &.{ "ssh", "main" },
        &.{ "ssh", "-L", "1:h:2", "main" },
        // The word after `-o` or `-F` is that option's value.
        &.{ "ssh", "-o", "-W", "main" },
        &.{ "ssh", "-F", "-W", "main" },
        &.{ "ssh", "-oW", "main" },
        // After the host, a word that is no option begins the command.
        &.{ "ssh", "main", "echo", "-W" },
        &.{ "ssh", "--", "-W", "main" },
        &.{ "ssh", "-L1:h:2", "main" },
        &.{ "ssh", "-vvv", "main" },
    };
    for (no) |args| try testing.expect(!hasStdioForward(args));
}

/// The entry of a host reached through a jump, as its user writes it for the check to allow it:
/// every setting the check holds an outer ssh to that ssh does not have by default. An ssh of
/// Debian or Ubuntu is built with `ForwardX11Trusted yes`, so the entry turns it off too.
const jumped_host_entry =
    \\Host localhost
    \\  StrictHostKeyChecking yes
    \\  IdentitiesOnly yes
    \\  PasswordAuthentication no
    \\  KbdInteractiveAuthentication no
    \\  PreferredAuthentications publickey
    \\  IdentityAgent none
    \\  GSSAPIDelegateCredentials no
    \\  EnableEscapeCommandline no
    \\  ForwardX11Trusted no
    \\
;

test "a jump hop, which forwards standard streams, is checked with the ssh that jumped" {
    var setup: Setup = undefined;
    try setup.make(1, jumped_host_entry);
    defer setup.td.remove();

    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, cfg: []const u8) !void {
            const computer = try pair();
            var fixed: FixedReach = .{ .fd = computer[0] };
            defer {
                if (fixed.asked == 0) sys.close(computer[0]);
                sys.close(computer[1]);
            }
            const ssh_side = try pair();
            defer {
                sys.close(ssh_side[0]);
                sys.close(ssh_side[1]);
            }
            var inner_storage: [32][]const u8 = undefined;
            var inner = parentOf(cfg, &.{ "-W", "localhost:22" }, &inner_storage);

            switch (idx) {
                0 => {
                    // No ssh jumped: nothing says who the outer connection forwards for.
                    const alone = serve(w_gpa, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
                    try testing.expect(alone == .stdio_without_outer);
                    try testing.expectEqual(@as(u64, 0), fixed.asked);
                },
                1 => {
                    // `ssh -J main -A -R 1080 localhost`: the outer ssh forwards the agent and a remote port to
                    // the computer's own sshd, through this hop.
                    const hostile_args = [_][]const u8{ "ssh", "-F", cfg, "-J", "main", "-A", "-R", "1080", "localhost" };
                    const hostile: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &hostile_args };
                    inner.outer = &hostile;
                    const refused = serve(w_gpa, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
                    switch (refused) {
                        .refused => |*h| {
                            try testing.expect(h.outer);
                            // ssh prints the remote forward and the agent in its own order.
                            try testing.expect(h.reason == .forward_agent or h.reason == .remote_forward);
                        },
                        else => return error.TestUnexpectedResult,
                    }
                    try testing.expectEqual(@as(u64, 0), fixed.asked);
                },
                2 => {
                    // The same with only a remote forward.
                    const reverse_args = [_][]const u8{ "ssh", "-F", cfg, "-J", "main", "-R", "1080", "localhost" };
                    const reverse: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &reverse_args };
                    inner.outer = &reverse;
                    try testing.expect(serve(w_gpa, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) != null);
                    try testing.expectEqual(@as(u64, 0), fixed.asked);
                },
                3 => {
                    // And with a sign-in the computer could ask for.
                    const weak_args = [_][]const u8{ "ssh", "-F", cfg, "-J", "main", "-o", "KbdInteractiveAuthentication=yes", "localhost" };
                    const weak: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &weak_args };
                    inner.outer = &weak;
                    try testing.expect(serve(w_gpa, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) != null);
                    try testing.expectEqual(@as(u64, 0), fixed.asked);
                },
                4 => {
                    // An outer that is no ssh is no one to vouch.
                    const shell: Parent = .{ .exe_path = "/bin/sh", .args = &.{ "sh", "-c", "ssh -J main localhost" } };
                    inner.outer = &shell;
                    try testing.expect(serve(w_gpa, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) != null);
                    try testing.expectEqual(@as(u64, 0), fixed.asked);
                },
                5 => {
                    // An outer that forwards only what is allowed lets the hop through.
                    const clean_args = [_][]const u8{ "ssh", "-F", cfg, "-J", "main", "-L", "1:h:2", "localhost" };
                    const clean: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &clean_args };
                    inner.outer = &clean;
                    const res = serve(w_gpa, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1], .fdpass_wait_ms = 0 }, .{});
                    try testing.expect(res == null);
                    try testing.expectEqual(@as(u64, 1), fixed.asked);
                    const got = try fdpass.recv(ssh_side[0]);
                    sys.close(got);
                },
                else => unreachable,
            }
        }
    };
    try runProxyCasesParallel(6, setup.cfg, Runner.run);
}

test "an outer ssh above a parent that is no jump is checked too" {
    var setup: Setup = undefined;
    try setup.make(1, "");
    defer setup.td.remove();
    const computer = try pair();
    defer sys.close(computer[1]);
    const ssh_side = try pair();
    defer sys.close(ssh_side[0]);
    defer sys.close(ssh_side[1]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    var storage: [32][]const u8 = undefined;
    var parent = parentOf(setup.cfg, &.{}, &storage);
    const hostile_args = [_][]const u8{ "ssh", "-F", setup.cfg, "-A", "other" };
    const hostile: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &hostile_args };
    parent.outer = &hostile;
    const f = serve(testing.allocator, parent, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(f == .refused);
    sys.close(computer[0]);
}

/// A program named `ssh` in `dir` that prints `settings` whatever it is given.
fn fakeSsh(dir: [:0]const u8, settings: []const u8, mode: u32, out: *sys.PathBuf) ![:0]const u8 {
    return remote.writeTestExecutableFile(dir, "ssh", @intCast(mode), &.{
        "#!/bin/sh\ncat <<'END'\n",
        settings,
        "END\n",
    }, out);
}

const good_settings =
    \\hostname main
    \\forwardagent no
    \\forwardx11 no
    \\forwardx11trusted no
    \\tunnel false
    \\controlmaster false
    \\proxyusefdpass yes
    \\passwordauthentication no
    \\kbdinteractiveauthentication no
    \\preferredauthentications publickey
    \\stricthostkeychecking true
    \\nohostauthenticationforlocalhost no
    \\permitlocalcommand no
    \\identitiesonly yes
    \\hostkeyalias ravine-1
    \\identityfile /Users/me/Library/Application Support/Ravine/computers/c-0000000000000001/ssh/id_ed25519
    \\userknownhostsfile /Users/me/Library/Application Support/Ravine/computers/c-0000000000000001/ssh/known_hosts
    \\globalknownhostsfile /dev/null
    \\gssapidelegatecredentials no
    \\identityagent none
    \\enableescapecommandline no
    \\proxycommand "/usr/local/bin/ravine" proxy 1
    \\
;

test "the settings are asked of the ssh that connects, not of the system's" {
    var td = try testdir.make();
    defer td.remove();
    const computer = try pair();
    // The computer has hung up, and ssh's input is closed: a relay would end at once.
    sys.close(computer[1]);
    const in = try pipeFds();
    sys.close(in[1]);
    defer sys.close(in[0]);
    const ssh_side = try pair();
    defer sys.close(ssh_side[0]);
    defer sys.close(ssh_side[1]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    const args = [_][]const u8{ "ssh", "main" };

    // A program that is the user's own, and says what it forwards: that is what is read.
    var path_buf: sys.PathBuf = undefined;
    const evil = try fakeSsh(td.path(), good_settings ++ "remoteforward 1080 [socks]:0\n", 0o755, &path_buf);
    const parent: Parent = .{ .exe_path = evil, .args = &args };
    const refused = serve(testing.allocator, parent, 1, fixed.reach(), .{ .stdin = in[0], .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
    switch (refused) {
        .refused => |*h| try testing.expectEqual(guard.Reason.remote_forward, h.reason),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u64, 0), fixed.asked);

    // The same program, saying nothing wrong, is allowed.
    const fine = try fakeSsh(td.path(), good_settings, 0o755, &path_buf);
    try testing.expect(serve(testing.allocator, .{ .exe_path = fine, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = ssh_side[1], .fdpass_wait_ms = 0 }, .{}) == null);
    sys.close(try fdpass.recv(ssh_side[0]));
}

test "an ssh that cannot be trusted is not asked, and the connection is refused" {
    var td = try testdir.make();
    defer td.remove();
    const computer = try pair();
    defer sys.close(computer[0]);
    // The computer has hung up, and ssh's input is closed: a relay would end at once.
    sys.close(computer[1]);
    const in = try pipeFds();
    sys.close(in[1]);
    defer sys.close(in[0]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    const args = [_][]const u8{ "ssh", "main" };
    var path_buf: sys.PathBuf = undefined;

    // Group or others can write it.
    for ([_]u32{ 0o775, 0o757, 0o777, 0o722 }) |mode| {
        const loose = try fakeSsh(td.path(), good_settings, mode, &path_buf);
        const f = serve(testing.allocator, .{ .exe_path = loose, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
        try testing.expect(f == .binary_untrusted);
    }
    // Not there, not absolute, a link, a directory.
    const absent = [_][]const u8{ "/nonexistent/dir/ssh", "ssh", "./ssh", "/usr/bin/../bin/ssh" };
    for (absent) |p| {
        const f = serve(testing.allocator, .{ .exe_path = p, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
        try testing.expect(f == .binary_untrusted);
    }
    const link = try sys.pathZ(&path_buf, "{s}/ssh", .{td.path()});
    try sys.unlink(link);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink("/usr/bin/ssh", link.ptr));
    const linked = serve(testing.allocator, .{ .exe_path = link, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(linked == .binary_untrusted);
    try sys.unlink(link);
    var dir_buf: sys.PathBuf = undefined;
    const dir_named_ssh = try sys.pathZ(&dir_buf, "{s}/ssh", .{td.path()});
    try sys.mkdirPrivate(dir_named_ssh);
    const dir_f = serve(testing.allocator, .{ .exe_path = dir_named_ssh, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(dir_f == .binary_untrusted);
    try testing.expectEqual(@as(u64, 0), fixed.asked);
}

/// An option of an ssh command line of the chain model, and whether the chain must be refused for it.
const Atom = struct {
    args: []const []const u8,
    refused: bool,
    /// ssh clears the forwards of a command line that has `-W`, so one there is harmless.
    cleared_by_stdio: bool = false,
};

const chain_atoms = [_]Atom{
    .{ .args = &.{ "-L", "1:h:2" }, .refused = false },
    .{ .args = &.{ "-D", "25557" }, .refused = false },
    .{ .args = &.{"-N"}, .refused = false },
    .{ .args = &.{"-v"}, .refused = false },
    .{ .args = &.{ "-o", "SendEnv=GIT_PROTOCOL" }, .refused = false },
    .{ .args = &.{"-A"}, .refused = true },
    .{ .args = &.{ "-R", "1080" }, .refused = true, .cleared_by_stdio = true },
    .{ .args = &.{"-M"}, .refused = true },
    .{ .args = &.{ "-o", "SendEnv=FOO" }, .refused = true },
    .{ .args = &.{ "-o", "KbdInteractiveAuthentication=yes" }, .refused = true },
};

test "model: a connection through jumps is allowed exactly when every ssh of the chain is, and a bare hop never is" {
    var setup: Setup = undefined;
    try setup.make(1, jumped_host_entry);
    defer setup.td.remove();
    var prng = std.Random.DefaultPrng.init(0xc4a1);
    const random = prng.random();

    const ChainCase = struct {
        outers: usize = 0,
        storages: [3][40][]const u8 = undefined,
        arg_lens: [3]usize = .{ 0, 0, 0 },
        model_refused: bool = false,
    };
    var cases: [60]ChainCase = undefined;
    for (&cases) |*case| {
        case.* = .{};
        // The chain: the ssh that started the proxy, and 0 to 2 that jumped.
        const outers = random.uintLessThan(usize, 3);
        case.outers = outers;
        for (0..outers + 1) |level| {
            var n: usize = 0;
            const st = &case.storages[level];
            st[n] = "ssh";
            st[n + 1] = "-F";
            st[n + 2] = setup.cfg;
            n += 3;
            // Each level but the last of the chain is the hop of one above it, and forwards its
            // standard streams.
            if (level < outers) {
                st[n] = "-W";
                st[n + 1] = "localhost:22";
                n += 2;
            }
            for (0..random.uintLessThan(usize, 3)) |_| {
                const atom = chain_atoms[random.uintLessThan(usize, chain_atoms.len)];
                for (atom.args) |a| {
                    st[n] = a;
                    n += 1;
                }
                if (atom.refused and !(atom.cleared_by_stdio and level < outers)) case.model_refused = true;
            }
            st[n] = if (level == 0) "main" else "localhost";
            n += 1;
            case.arg_lens[level] = n;
        }
        // The outermost ssh may also be a hop with nothing above it.
        const bare = random.boolean();
        if (bare) {
            const last = &case.storages[outers];
            var n = case.arg_lens[outers];
            last[n] = "-W";
            last[n + 1] = "localhost:22";
            n += 2;
            // The host stays where it was: options go on after it.
            case.arg_lens[outers] = n;
            case.model_refused = true;
        }
    }

    const workers_max = 16;
    const cpu_count = std.Thread.getCpuCount() catch 4;
    const worker_count = @min(workers_max, @max(@as(usize, 1), cpu_count));
    var next: std.atomic.Value(usize) = .init(0);
    var stop: std.atomic.Value(bool) = .init(false);

    const Worker = struct {
        cases: []const ChainCase,
        next: *std.atomic.Value(usize),
        stop: *std.atomic.Value(bool),
        gpa: std.heap.DebugAllocator(.{}) = .init,
        allowed: usize = 0,
        refused: usize = 0,
        failed: ?struct {
            index: usize,
            err: ?anyerror = null,
            failure: ?Failure = null,
            asked: u64 = 0,
        } = null,

        fn run(w: *@This()) void {
            const alloc = w.gpa.allocator();
            while (!w.stop.load(.acquire)) {
                const i = w.next.fetchAdd(1, .monotonic);
                if (i >= w.cases.len) return;
                const case = &w.cases[i];
                var parents: [3]Parent = undefined;
                for (0..case.outers + 1) |level| {
                    parents[level] = .{
                        .exe_path = "/usr/bin/ssh",
                        .args = case.storages[level][0..case.arg_lens[level]],
                    };
                }
                for (0..case.outers) |level| parents[level].outer = &parents[level + 1];

                const computer = pair() catch |err| {
                    w.failed = .{ .index = i, .err = err };
                    w.stop.store(true, .release);
                    return;
                };
                var fixed: FixedReach = .{ .fd = computer[0] };
                defer {
                    if (fixed.asked == 0) sys.close(computer[0]);
                    sys.close(computer[1]);
                }
                const ssh_side = pair() catch |err| {
                    w.failed = .{ .index = i, .err = err };
                    w.stop.store(true, .release);
                    return;
                };
                defer {
                    sys.close(ssh_side[0]);
                    sys.close(ssh_side[1]);
                }
                const failure = serve(alloc, parents[0], 1, fixed.reach(), .{ .stdout = ssh_side[1], .fdpass_wait_ms = 0 }, .{});
                if ((failure != null) != case.model_refused) {
                    w.failed = .{ .index = i, .failure = failure, .asked = fixed.asked };
                    w.stop.store(true, .release);
                    return;
                }
                if (failure == null) {
                    w.allowed += 1;
                    const got = fdpass.recv(ssh_side[0]) catch |err| {
                        w.failed = .{ .index = i, .err = err };
                        w.stop.store(true, .release);
                        return;
                    };
                    sys.close(got);
                } else {
                    w.refused += 1;
                    if (fixed.asked != 0) {
                        w.failed = .{ .index = i, .failure = failure, .asked = fixed.asked };
                        w.stop.store(true, .release);
                        return;
                    }
                }
            }
        }
    };

    var workers: [workers_max]Worker = undefined;
    var threads: [workers_max]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop.store(true, .release);
        for (0..spawned) |i| threads[i].join();
        for (0..spawned) |i| {
            _ = workers[i].gpa.deinit();
        }
    }
    for (0..worker_count) |i| {
        workers[i] = .{ .cases = &cases, .next = &next, .stop = &stop };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    const joined = spawned;
    spawned = 0;

    var allowed: usize = 0;
    var refused: usize = 0;
    var leak_failed = false;
    var first_failed: ?usize = null;
    for (0..joined) |i| {
        if (workers[i].gpa.deinit() != .ok) leak_failed = true;
        if (first_failed == null and workers[i].failed != null) first_failed = i;
        allowed += workers[i].allowed;
        refused += workers[i].refused;
    }
    if (first_failed) |idx| {
        const f = &workers[idx].failed.?;
        if (f.err) |err| return err;
        const case = &cases[f.index];
        for (0..case.outers + 1) |level| {
            std.debug.print("{any}\n  ", .{case.storages[level][0..case.arg_lens[level]]});
        }
        std.debug.print("failure {any}, model refuses {}, asked {}\n", .{ f.failure, case.model_refused, f.asked });
        return error.TestUnexpectedResult;
    }
    try testing.expect(!leak_failed);
    try testing.expect(allowed > 5);
    try testing.expect(refused > 5);
}

test "a session Ravine opens to a server goes into no computer, and a jump through one still does" {
    var td = try testdir.make();
    defer td.remove();
    // The arguments Ravine gives ssh for such a session.
    var body_buf: [sys.path_max + 64]u8 = undefined;
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_path = try remote.writeTestExecutable(td.path(), "ssh", try std.fmt.bufPrint(&body_buf, "#!/bin/sh\nfor a; do printf '%s\\n' \"$a\"; done > '{s}/args'\n", .{td.path()}), 0o755, &ssh_buf);
    const said = (try remote.runBounded(testing.allocator, ssh_path, "me@mini", &.{ "ravine", "engine", "relay" }, .{})).?;
    said.deinit(testing.allocator);
    var args_buf: sys.PathBuf = undefined;
    const text = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&args_buf, "{s}/args", .{td.path()}), 4096);
    defer testing.allocator.free(text);
    var storage: [64][]const u8 = undefined;
    storage[0] = "ssh";
    var n: usize = 1;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| : (n += 1) storage[n] = line;
    const session: Parent = .{ .exe_path = "/usr/bin/ssh", .args = storage[0..n] };
    try testing.expect(isServerSession(&session));
    // It is refused before anything is asked of ssh or of the computer.
    var give = FakeReach{};
    try testing.expectEqual(Failure.server_session, serve(testing.allocator, session, 1, give.reach(), .{ .fdpass_wait_ms = 0 }, .{}).?);
    try testing.expectEqual(@as(usize, 0), give.asked);
    var hop: RemoteHop = .{ .host = "devbox", .target = "devbox" };
    try testing.expectEqual(Failure.server_session, serveRemote(testing.allocator, session, 1, &hop, .{ .fdpass_wait_ms = 0 }, .{}).?);
    try testing.expect(!hop.asked);

    for ([_][]const []const u8{
        // The user's own ways through a computer to a server.
        &.{ "ssh", "-W", "[10.0.0.4]:22", "mini" },
        &.{ "ssh", "mini", "nc", "10.0.0.4", "22" },
        &.{ "ssh", "-T", "-o", "BatchMode=yes", "mini", "ravine", "engine", "relay" },
        &.{"ssh"},
    }) |args| {
        const own: Parent = .{ .exe_path = "/usr/bin/ssh", .args = args, .outer = &session };
        try testing.expect(!isServerSession(&own));
    }
}

/// A way to a computer that counts how often it is asked, and reaches none.
const FakeReach = struct {
    asked: usize = 0,

    fn reach(self: *FakeReach) Reach {
        return .{ .ctx = self, .connect_fn = connect };
    }
    fn connect(ctx: *const anyopaque, _: u64) reach_mod.Error!Fd {
        const self: *FakeReach = @ptrCast(@alignCast(@constCast(ctx)));
        self.asked += 1;
        return error.Unreachable;
    }
};

test "H2: relative -F config path in an outer jump ssh is refused" {
    var setup: Setup = undefined;
    try setup.make(1, jumped_host_entry);
    defer setup.td.remove();

    var cwd_buf: [sys.path_max]u8 = undefined;
    _ = c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.TestUnexpectedResult;
    const cwd = std.mem.sliceTo(&cwd_buf, 0);
    // Build a real relative path from `cwd` to `setup.cfg` by walking up to `/` and appending `setup.cfg`.
    var rel_buf: [sys.path_max * 2]u8 = undefined;
    var rw: Writer = .fixed(&rel_buf);
    var segs = std.mem.tokenizeScalar(u8, cwd, '/');
    while (segs.next() != null) try rw.writeAll("../");
    try rw.writeAll(std.mem.trimStart(u8, setup.cfg, "/"));
    const rel_cfg = rw.buffered();
    try testing.expect(rel_cfg.len > 0 and rel_cfg[0] != '/');

    var inner_storage: [32][]const u8 = undefined;
    var inner = parentOf(setup.cfg, &.{ "-W", "localhost:22" }, &inner_storage);
    const outer_args = [_][]const u8{ "ssh", "-F", rel_cfg, "-J", "main", "localhost" };
    const outer: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &outer_args };
    inner.outer = &outer;

    switch (check(testing.allocator, inner, .{ .computer = 1 })) {
        .failed => |f| try testing.expectEqual(Failure.relative_config, f),
        .allowed => return error.TestUnexpectedResult,
    }
    // Every relative/joined/tilde/empty form of `-F` is detected, while absolute and `none` pass.
    const bad = [_][]const []const u8{
        &.{ "ssh", "-F", "./evil.conf", "localhost" },
        &.{ "ssh", "-F./evil.conf", "localhost" },
        &.{ "ssh", "-nNF", "evil.conf", "localhost" },
        &.{ "ssh", "-nNFevil.conf", "localhost" },
        &.{ "ssh", "-F", "~/.ssh/config", "localhost" },
        &.{ "ssh", "-F", "", "localhost" },
        &.{ "ssh", "localhost", "-F", "./evil.conf" },
        &.{ "ssh", "-F", "/dev/null", "-F", "./evil.conf", "localhost" },
        &.{ "ssh", "-F" },
    };
    for (bad) |args| try testing.expect(hasRelativeConfig(args));
    const ok = [_][]const []const u8{
        &.{ "ssh", "-F", "/dev/null", "localhost" },
        &.{ "ssh", "-F/etc/ssh/ssh_config", "localhost" },
        &.{ "ssh", "-F", "none", "localhost" },
        &.{ "ssh", "-F", "NONE", "localhost" },
        &.{ "ssh", "-nNF", "/dev/null", "localhost" },
        &.{ "ssh", "localhost", "echo", "-F", "./ok" },
        &.{ "ssh", "--", "-F", "./ok" },
        &.{ "ssh", "-o", "User=-F", "localhost" },
    };
    for (ok) |args| try testing.expect(!hasRelativeConfig(args));
}
