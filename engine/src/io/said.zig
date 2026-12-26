//! What a session's ssh says on its standard error, printed on this process's as it comes and with
//! nothing in it a terminal would obey. The program ssh runs on the other machine says its own
//! there too, in no way told apart, and that machine may be hostile: its text is escaped as every
//! text from outside is (`printable`).
//!
//! No question of ssh's passes here: a password, a passphrase or a host key is asked for on the
//! person's terminal itself (`/dev/tty`). A few of its messages it says only to a terminal, as to
//! touch a security key, so ssh is given one of its own when this process's standard error is one.
//!
//! The session never waits for this process's standard error, nor does the caller: what comes while
//! nobody reads it is lost after a short wait, and a reader that went away ends only the printing.

const std = @import("std");
const sys = @import("sys.zig");
const socket = @import("socket.zig");
const printable = @import("printable.zig");

const c = std.c;
const Fd = sys.Fd;

extern "c" fn openpty(master: *Fd, slave: *Fd, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) c_int;

/// The most printed of what is left once the session ended: a program ssh started may outlive it
/// and never fall silent.
const left_max = 64 * 1024;

/// How long an output that takes nothing is waited for before what is said is passed over, and how
/// long the caller waits for the last of it once the session ended.
const wait_ms = 1000;

pub const Said = struct {
    /// What ssh writes to. It stays open here too, so that nothing it wrote is lost when it ends.
    given: Fd,
    printer: *Printer,

    /// Starts to print, on `out`, what an ssh writes to `given`. The caller calls `finish`.
    pub fn start(self: *Said, out: Fd) error{SpawnFailed}!void {
        const own: ?[2]Fd = if (c.isatty(out) != 0) terminal() catch |err| switch (err) {
            // No terminal is left to give: what it says still comes.
            error.SpawnFailed => null,
        } else null;
        return self.startWith(own orelse sys.pipe() catch return error.SpawnFailed, out);
    }

    /// `start`, through `ends`: the printer reads the first, and `given` is the other. Both are closed
    /// when it fails.
    fn startWith(self: *Said, ends: [2]Fd, out: Fd) error{SpawnFailed}!void {
        errdefer for (ends) |end| sys.close(end);
        sys.setNonBlocking(ends[0]) catch return error.SpawnFailed;
        const printer = std.heap.page_allocator.create(Printer) catch return error.SpawnFailed;
        errdefer std.heap.page_allocator.destroy(printer);
        var ended = sys.Wake.init() catch return error.SpawnFailed;
        errdefer ended.deinit();
        var done = sys.Wake.init() catch return error.SpawnFailed;
        errdefer done.deinit();
        printer.* = .{ .source = ends[0], .out = out, .ended = ended, .done = done };
        const thread = std.Thread.spawn(.{}, Printer.run, .{printer}) catch return error.SpawnFailed;
        thread.detach();
        self.* = .{ .given = ends[1], .printer = printer };
    }

    /// Prints what the session said to its end, once it ended, and stops. What the output has not
    /// taken after `wait_ms` is left to the printer, which stops by itself.
    pub fn finish(self: *Said) void {
        self.printer.ended.signal();
        _ = socket.pollReadable(self.printer.done.read_fd, wait_ms) catch false;
        sys.close(self.given);
        self.printer.release();
    }
};

/// Prints `text`, which a session said, on `out` as what a session says is printed.
pub fn tell(out: Fd, text: []const u8) void {
    // A pipe on a terminal too: no ssh writes to this one, and a Mac's terminal takes 1024 bytes at once.
    const ends = sys.pipe() catch return;
    var said: Said = undefined;
    said.startWith(ends, out) catch return;
    defer said.finish();
    sys.setNonBlocking(said.given) catch return;
    // More than a pipe holds is cut: it is not waited for.
    _ = c.write(said.given, text.ptr, text.len);
}

/// The thread that prints one session. It and the caller each hold it, and the last to let go
/// frees it: a write the system does not come back from holds up the thread alone.
const Printer = struct {
    source: Fd,
    out: Fd,
    /// The session is over.
    ended: sys.Wake,
    /// All it said is printed, or passed over.
    done: sys.Wake,
    holders: std.atomic.Value(u8) = .init(2),
    /// Set once the session is over: nothing is waited for after.
    last: ?socket.Deadline = null,
    state: enum {
        /// The output takes what is written.
        open,
        /// It took nothing for `wait_ms`: it is not waited for until it does again.
        full,
        /// Its reader went away.
        gone,
    } = .open,

    fn release(self: *Printer) void {
        if (self.holders.fetchSub(1, .acq_rel) != 1) return;
        sys.close(self.source);
        self.ended.deinit();
        self.done.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn run(self: *Printer) void {
        blockPipeSignal();
        self.print();
        self.done.signal();
        self.release();
    }

    fn print(self: *Printer) void {
        var text: Text = .{ .printer = self };
        defer text.end();
        while (true) {
            var fds = [_]socket.PollFd{
                .{ .fd = self.source, .events = socket.poll_in, .revents = 0 },
                .{ .fd = self.ended.read_fd, .events = socket.poll_in, .revents = 0 },
            };
            _ = socket.pollMany(&fds, -1) catch return;
            const over = fds[1].revents != 0;
            if (over) self.last = socket.Deadline.afterMs(wait_ms) catch .{ .end_ns = 0 };
            var left: usize = if (over) left_max else 1;
            while (left > 0) {
                const got = (socket.recvSome(self.source, text.room()) catch return) orelse break;
                if (got == 0) return;
                text.add(got);
                left -|= got;
            }
            if (over) return;
        }
    }

    /// Writes `bytes` on the output as it takes them; the rest is passed over once it takes no more.
    fn put(self: *Printer, bytes: []const u8) void {
        var left = bytes;
        while (left.len > 0 and self.ready()) {
            const guard = quiet.enter(self.out);
            // No more than a pipe that is ready takes at once.
            const wrote = c.write(self.out, left.ptr, @min(left.len, 512));
            const failure = c.errno(wrote);
            quiet.leave(guard);
            if (wrote >= 0) {
                left = left[@intCast(wrote)..];
            } else switch (failure) {
                .INTR, .AGAIN => {},
                else => self.state = .gone,
            }
        }
    }

    /// Whether the output takes more, waited for as long as it may be.
    fn ready(self: *Printer) bool {
        const deadline = self.last orelse socket.Deadline.afterMs(wait_ms) catch return false;
        while (true) {
            const left_ms: i32 = switch (self.state) {
                .gone => return false,
                .full => 0,
                .open => deadline.remainingMs() catch return false,
            };
            var fds = [_]socket.PollFd{
                .{ .fd = self.out, .events = socket.poll_out, .revents = 0 },
                // The end of the session cuts the wait to what is left then.
                .{ .fd = if (self.last == null) self.ended.read_fd else -1, .events = socket.poll_in, .revents = 0 },
            };
            _ = socket.pollMany(&fds, left_ms) catch return false;
            const said = fds[0].revents;
            // A device a Mac cannot ask of, as `/dev/null`, is written to unasked.
            if (said & c.POLL.NVAL != 0) return true;
            if (said & (c.POLL.HUP | c.POLL.ERR) != 0) {
                self.state = .gone;
                return false;
            }
            if (said & socket.poll_out != 0) {
                self.state = .open;
                return true;
            }
            if (left_ms == 0) {
                self.state = .full;
                return false;
            }
            if (fds[1].revents != 0) return self.state == .open and self.readyAtLast();
        }
    }

    /// `ready`, once the session was seen to be over.
    fn readyAtLast(self: *Printer) bool {
        self.last = socket.Deadline.afterMs(wait_ms) catch .{ .end_ns = 0 };
        return self.ready();
    }
};

/// Keeps a write to an output with no reader from raising a signal in this thread. Only Linux
/// gives the signal to the thread that wrote: see `Quiet` for a Mac.
fn blockPipeSignal() void {
    if (sys.is_darwin) return;
    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, .PIPE);
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &set, null);
}

/// A Mac gives the signal of a write with no reader to the whole process, unless the open file is
/// set to give none. This process's standard error may be open in others too: it is so only while
/// a printer writes to that descriptor. Tracks each active descriptor independently so concurrent
/// printers writing to distinct descriptors all get `F_SETNOSIGPIPE` set and restored cleanly.
const Quiet = struct {
    lock: sys.Mutex = .{},
    slots: [slots_max]Slot = @splat(.{}),

    const slots_max = 16;
    const set_no_sigpipe = 73;
    const get_no_sigpipe = 74;

    const Slot = struct {
        fd: Fd = -1,
        writers: usize = 0,
        was: c_int = 0,
    };

    const Guard = struct {
        fd: Fd = -1,
        untracked: bool = false,
        was: c_int = 0,
    };

    fn enter(self: *Quiet, out: Fd) Guard {
        if (!sys.is_darwin) return .{};
        self.lock.lock();
        defer self.lock.unlock();
        var free: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (slot.writers > 0 and slot.fd == out) {
                slot.writers += 1;
                return .{ .fd = out };
            }
            if (slot.writers == 0 and free == null) free = slot;
        }
        const was = c.fcntl(out, get_no_sigpipe);
        _ = c.fcntl(out, set_no_sigpipe, @as(c_int, 1));
        if (free) |slot| {
            slot.* = .{ .fd = out, .writers = 1, .was = was };
            return .{ .fd = out };
        }
        return .{ .fd = out, .untracked = true, .was = was };
    }

    fn leave(self: *Quiet, guard: Guard) void {
        if (!sys.is_darwin) return;
        self.lock.lock();
        defer self.lock.unlock();
        if (!guard.untracked) {
            for (&self.slots) |*slot| {
                if (slot.writers > 0 and slot.fd == guard.fd) {
                    slot.writers -= 1;
                    if (slot.writers == 0) {
                        if (slot.was == 0) _ = c.fcntl(slot.fd, set_no_sigpipe, @as(c_int, 0));
                        slot.* = .{};
                    }
                    return;
                }
            }
            return;
        }
        // Fallback path when all slots were full at enter: if a slot now tracks this fd, transfer
        // our original `was == 0` restoration responsibility to it; otherwise restore immediately.
        for (&self.slots) |*slot| {
            if (slot.writers > 0 and slot.fd == guard.fd) {
                if (guard.was == 0) slot.was = 0;
                return;
            }
        }
        if (guard.was == 0) _ = c.fcntl(guard.fd, set_no_sigpipe, @as(c_int, 0));
    }
};

var quiet: Quiet = .{};

/// A terminal of ssh's own, its end for us first, that passes what is written as it is.
fn terminal() error{SpawnFailed}![2]Fd {
    var ends: [2]Fd = undefined;
    if (openpty(&ends[0], &ends[1], null, null, null) != 0) return error.SpawnFailed;
    errdefer for (ends) |end| sys.close(end);
    for (ends) |end| if (c.fcntl(end, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.SpawnFailed;
    var settings: sys.Termios = undefined;
    if (sys.tcgetattr(ends[1], &settings) != 0) return error.SpawnFailed;
    settings.oflag.OPOST = false;
    settings.lflag.ECHO = false;
    if (sys.tcsetattr(ends[1], .NOW, &settings) != 0) return error.SpawnFailed;
    return ends;
}

/// A text printed as it comes, in pieces cut anywhere.
const Text = struct {
    printer: *Printer,
    buf: [1024]u8 = undefined,
    /// The start of a character, or of an end of line, whose rest has not come yet.
    held: usize = 0,

    fn room(self: *Text) []u8 {
        return self.buf[self.held..];
    }

    fn add(self: *Text, got: usize) void {
        const all = self.buf[0 .. self.held + got];
        const whole = all.len - unfinished(all);
        self.show(all[0..whole]);
        std.mem.copyForwards(u8, &self.buf, all[whole..]);
        self.held = all.len - whole;
    }

    /// The rest of what is held never comes.
    fn end(self: *Text) void {
        self.show(self.buf[0..self.held]);
    }

    fn show(self: *Text, text: []const u8) void {
        // A byte is written as four at the most, and a character that is not shown as `\u{x}`,
        // which is under four times its bytes.
        var safe: [4 * 1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&safe);
        write(&w, text) catch return;
        self.printer.put(w.buffered());
    }
};

/// Writes `text` escaped, but for its ends of line and tabs.
fn write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var from: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const len: usize = switch (text[i]) {
            '\n', '\t' => 1,
            '\r' => if (i + 1 < text.len and text[i + 1] == '\n') 2 else continue,
            else => continue,
        };
        try printable.writeEscaped(w, text[from..i]);
        try w.writeAll(text[i .. i + len]);
        i += len - 1;
        from = i + 1;
    }
    try printable.writeEscaped(w, text[from..]);
}

/// How many bytes at the end of `text` are the start of a character, or a `\r` whose `\n` may come.
fn unfinished(text: []const u8) usize {
    if (std.mem.endsWith(u8, text, "\r")) return 1;
    var back: usize = 1;
    while (back <= @min(3, text.len)) : (back += 1) {
        const b = text[text.len - back];
        if (b & 0xc0 == 0x80) continue;
        const len = std.unicode.utf8ByteSequenceLength(b) catch return 0;
        return if (len > back) back else 0;
    }
    return 0;
}

const testing = std.testing;

/// What `Said` prints of `pieces`, each written apart, on a pipe or a terminal as `tty` says.
fn printed(buf: []u8, pieces: []const []const u8, tty: bool) ![]const u8 {
    const ends = if (tty) try terminal() else try sys.pipe();
    defer sys.close(ends[0]);
    {
        defer sys.close(ends[1]);
        var said: Said = undefined;
        try said.start(ends[1]);
        defer said.finish();
        // ssh sees a terminal when, and only when, the person has one.
        try testing.expectEqual(tty, c.isatty(said.given) != 0);
        for (pieces) |piece| try sys.writeAll(said.given, piece);
        if (tty) {
            // Read before the terminal is closed, which would lose it.
            var at: usize = 0;
            while (std.mem.indexOf(u8, buf[0..at], "END\r\n") == null) {
                if (!try socket.pollReadable(ends[0], 20_000)) return error.TestUnexpectedResult;
                at += try sys.readSome(ends[0], buf[at..]);
            }
            return buf[0..at];
        }
    }
    return buf[0..try sys.readFull(ends[0], buf)];
}

test "what a session says is printed whole, with nothing a terminal obeys, however it is cut" {
    var buf: [4096]u8 = undefined;
    for ([_]bool{ false, true }) |tty| {
        try testing.expectEqualStrings(
            "\\x1b]0;owned\\x07ravine: no engine\r\n\tcaf\u{e9} \\u{9b}31m\\x0dx \\xff\nEND\r\n",
            try printed(&buf, &.{ "\x1b]0;owned\x07ravine: no engine\r", "\n\tcaf\xc3", "\xa9 \xc2", "\x9b31m\rx \xff\nEND\r\n" }, tty),
        );
    }
    // What is left unfinished at the end is printed too, and a text longer than one read.
    try testing.expectEqualStrings("a\\xe2\\x82", try printed(&buf, &.{ "a\xe2", "\x82" }, false));
    const long: [3000]u8 = @splat('l');
    try testing.expectEqualStrings(&long, try printed(&buf, &.{&long}, false));
}

test "a text told on a terminal is printed to its end" {
    const ends = try terminal();
    defer for (ends) |end| sys.close(end);
    // A greeting, and the reason after it: more than a Mac's terminal takes at once.
    const text = @as([1100]u8, @splat('g')) ++ "\nEND\r\n";
    const teller = try std.Thread.spawn(.{}, tell, .{ ends[1], text });
    defer teller.join();
    var buf: [8192]u8 = undefined;
    var got: usize = 0;
    while (std.mem.indexOf(u8, buf[0..got], "END\r\n") == null) {
        if (!try socket.pollReadable(ends[0], 20_000)) return error.TestUnexpectedResult;
        got += try sys.readSome(ends[0], buf[got..]);
    }
    try testing.expectEqualStrings(text, buf[0..got]);
}

/// A session that says more than any pipe holds, on `out`, and ends.
fn talkMuch(out: Fd, done: *sys.Wake) void {
    defer done.signal();
    var said: Said = undefined;
    said.start(out) catch return;
    defer said.finish();
    const piece: [4096]u8 = @splat('m');
    for (0..64) |_| sys.writeAll(said.given, &piece) catch return;
}

test "an output nobody reads holds up neither a session nor its end" {
    const ends = try sys.pipe();
    defer sys.close(ends[1]);
    var done = try sys.Wake.init();
    defer done.deinit();
    const session = try std.Thread.spawn(.{}, talkMuch, .{ ends[1], &done });
    const ended = try socket.pollReadable(done.read_fd, 20_000);
    // One still held is let go before the test fails.
    sys.close(ends[0]);
    session.join();
    try testing.expect(ended);
}

test "an output whose reader went away ends nothing of this process" {
    const Pipe = struct {
        var signals: std.atomic.Value(u32) = .init(0);
        fn taken(_: std.posix.SIG) callconv(.c) void {
            _ = signals.fetchAdd(1, .monotonic);
        }
    };
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = Pipe.taken }, .mask = std.posix.sigemptyset(), .flags = 0 }, &old);
    defer std.posix.sigaction(.PIPE, &old, null);
    const ends = try sys.pipe();
    defer sys.close(ends[1]);
    var said: Said = undefined;
    try said.start(ends[1]);
    var buf: [16]u8 = undefined;
    try sys.writeAll(said.given, "first\n");
    try testing.expectEqual(@as(usize, 6), try sys.readSome(ends[0], &buf));
    sys.close(ends[0]);
    for (0..8) |_| try sys.writeAll(said.given, "more\n");
    said.finish();
    try testing.expectEqual(@as(u32, 0), Pipe.signals.load(.monotonic));
    // What this process does with the signal elsewhere is as it was.
    try testing.expectEqual(@as(isize, -1), c.write(ends[1], "x", 1));
    try testing.expectEqual(@as(u32, 1), Pipe.signals.load(.monotonic));
}

test "M2: Quiet enables F_SETNOSIGPIPE independently for each concurrent fd and restores both" {
    if (!sys.is_darwin) return;
    const Pipe = struct {
        var signals: std.atomic.Value(u32) = .init(0);
        fn taken(_: std.posix.SIG) callconv(.c) void {
            _ = signals.fetchAdd(1, .monotonic);
        }
    };
    Pipe.signals.store(0, .monotonic);
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = Pipe.taken }, .mask = std.posix.sigemptyset(), .flags = 0 }, &old);
    defer std.posix.sigaction(.PIPE, &old, null);

    const p1 = try sys.pipe();
    defer sys.close(p1[0]);
    defer sys.close(p1[1]);
    const p2 = try sys.pipe();
    defer sys.close(p2[1]);
    sys.close(p2[0]); // broken pipe on p2[1]

    try testing.expectEqual(@as(c_int, 0), c.fcntl(p1[1], Quiet.get_no_sigpipe));
    try testing.expectEqual(@as(c_int, 0), c.fcntl(p2[1], Quiet.get_no_sigpipe));

    var q: Quiet = .{};
    const g1 = q.enter(p1[1]);
    const g2 = q.enter(p2[1]);
    try testing.expectEqual(@as(c_int, 1), c.fcntl(p1[1], Quiet.get_no_sigpipe));
    try testing.expectEqual(@as(c_int, 1), c.fcntl(p2[1], Quiet.get_no_sigpipe));

    const wrote = c.write(p2[1], "x", 1);
    try testing.expectEqual(@as(isize, -1), wrote);
    try testing.expectEqual(c.E.PIPE, c.errno(wrote));
    try testing.expectEqual(@as(u32, 0), Pipe.signals.load(.monotonic));

    // Re-entrant enter on p1 keeps F_SETNOSIGPIPE enabled until both leave.
    const g1b = q.enter(p1[1]);
    q.leave(g1);
    try testing.expectEqual(@as(c_int, 1), c.fcntl(p1[1], Quiet.get_no_sigpipe));
    try testing.expectEqual(@as(c_int, 1), c.fcntl(p2[1], Quiet.get_no_sigpipe));
    q.leave(g1b);
    try testing.expectEqual(@as(c_int, 0), c.fcntl(p1[1], Quiet.get_no_sigpipe));
    try testing.expectEqual(@as(c_int, 1), c.fcntl(p2[1], Quiet.get_no_sigpipe));
    q.leave(g2);
    try testing.expectEqual(@as(c_int, 0), c.fcntl(p2[1], Quiet.get_no_sigpipe));

    // Pre-existing F_SETNOSIGPIPE=1 is preserved on leave.
    try testing.expectEqual(@as(c_int, 0), c.fcntl(p1[1], Quiet.set_no_sigpipe, @as(c_int, 1)));
    defer _ = c.fcntl(p1[1], Quiet.set_no_sigpipe, @as(c_int, 0));
    const gp = q.enter(p1[1]);
    q.leave(gp);
    try testing.expectEqual(@as(c_int, 1), c.fcntl(p1[1], Quiet.get_no_sigpipe));

    // Overflow past slots_max still sets F_SETNOSIGPIPE and restores cleanly via fallback.
    var pipes: [Quiet.slots_max + 2][2]Fd = undefined;
    var opened: usize = 0;
    defer for (pipes[0..opened]) |pair| {
        sys.close(pair[0]);
        sys.close(pair[1]);
    };
    var guards: [Quiet.slots_max + 2]Quiet.Guard = undefined;
    for (0..pipes.len) |i| {
        pipes[i] = try sys.pipe();
        opened += 1;
        guards[i] = q.enter(pipes[i][1]);
        try testing.expectEqual(@as(c_int, 1), c.fcntl(pipes[i][1], Quiet.get_no_sigpipe));
    }
    try testing.expect(guards[Quiet.slots_max].untracked);
    for (0..pipes.len) |i| {
        q.leave(guards[i]);
        try testing.expectEqual(@as(c_int, 0), c.fcntl(pipes[i][1], Quiet.get_no_sigpipe));
    }
}
