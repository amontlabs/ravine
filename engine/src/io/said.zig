//! What a session's ssh says on its standard error, printed on this process's as it comes and with
//! nothing in it a terminal would obey. The program ssh runs on the other machine says its own
//! there too, in no way told apart, and that machine may be hostile: its text is escaped as every
//! text from outside is (`printable`).
//!
//! No question of ssh's passes here: a password, a passphrase or a host key is asked for on the
//! person's terminal itself (`/dev/tty`). A few of its messages it says only to a terminal, as to
//! touch a security key, so ssh is given one of its own when this process's standard error is one.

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

pub const Said = struct {
    /// What ssh writes to. It stays open here too, so that nothing it wrote is lost when it ends.
    given: Fd,
    source: Fd,
    out: Fd,
    ended: sys.Wake,
    thread: std.Thread,

    /// Starts to print, on `out`, what is written to `given`. The caller calls `finish`.
    pub fn start(self: *Said, out: Fd) error{SpawnFailed}!void {
        const own: ?[2]Fd = if (c.isatty(out) != 0) terminal() catch |err| switch (err) {
            // No terminal is left to give: what it says still comes.
            error.SpawnFailed => null,
        } else null;
        const ends = own orelse sys.pipe() catch return error.SpawnFailed;
        errdefer for (ends) |end| sys.close(end);
        sys.setNonBlocking(ends[0]) catch return error.SpawnFailed;
        self.* = .{ .source = ends[0], .given = ends[1], .out = out, .ended = sys.Wake.init() catch return error.SpawnFailed, .thread = undefined };
        errdefer self.ended.deinit();
        self.thread = std.Thread.spawn(.{}, print, .{self}) catch return error.SpawnFailed;
    }

    /// Prints what the session said to its end, once it ended, and stops.
    pub fn finish(self: *Said) void {
        self.ended.signal();
        self.thread.join();
        self.ended.deinit();
        sys.close(self.given);
        sys.close(self.source);
    }

    fn print(self: *Said) void {
        var text: Text = .{ .out = self.out };
        defer text.end();
        while (true) {
            var fds = [_]socket.PollFd{
                .{ .fd = self.source, .events = socket.poll_in, .revents = 0 },
                .{ .fd = self.ended.read_fd, .events = socket.poll_in, .revents = 0 },
            };
            _ = socket.pollMany(&fds, -1) catch return;
            const over = fds[1].revents != 0;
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
};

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
    out: Fd,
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
        // An output that takes no more is not waited for: ssh goes on.
        sys.writeAll(self.out, w.buffered()) catch return;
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
