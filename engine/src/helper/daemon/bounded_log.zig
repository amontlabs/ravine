//! A log that what runs in a computer may make grow (`computers-linux-main-on-a-mac`, "What the
//! computer makes the Mac write"), held to a size whoever writes it.
//!
//! A log past its limit is cut in place to its newest half: a first line says how much went, and
//! the rest starts on a line. It stays the same file, so a writer that holds it open to append, as
//! libkrun does, goes on in it. What such a writer adds during the cut may go with it.
//!
//! `Piped` is the log of a program the helper starts, which has the write end of a pipe for its
//! standard error. Each of its lines is held to the budgets of a console and escaped as a console's
//! is (`console`), so no program writes to the Mac's disk faster than those.

const std = @import("std");
const io = @import("io");
const console = @import("console.zig");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const Fd = sys.Fd;

/// How large a log grows.
pub const size_max: u64 = 16 << 20;
/// How much of a log is moved at once.
const piece = 64 * 1024;

pub const Log = struct {
    fd: Fd = -1,
    path_buf: sys.PathBuf = undefined,
    path_len: usize = 0,
    max: u64 = size_max,

    pub const OpenError = sys.OpenError;

    /// Opens the log at `path`, or makes it, and cuts one an older helper let grow past `max`.
    pub fn open(path: [:0]const u8, max: u64) OpenError!Log {
        var l: Log = .{ .max = max };
        const own = try sys.pathZ(&l.path_buf, "{s}", .{path});
        l.path_len = own.len;
        l.fd = try sys.open(path, .append_create);
        l.hold();
        return l;
    }

    pub fn close(l: *Log) void {
        if (l.fd >= 0) sys.close(l.fd);
        l.fd = -1;
    }

    /// Adds `bytes`, whole lines. A log that cannot be written changes nothing of what they tell.
    pub fn write(l: *Log, bytes: []const u8) void {
        if (l.fd < 0 or bytes.len == 0) return;
        sys.writeAll(l.fd, bytes) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        l.hold();
    }

    /// Cuts the log if it is past its limit.
    pub fn hold(l: *Log) void {
        if (l.fd < 0) return;
        const info = sys.fstat(l.fd) catch return;
        if (info.size <= l.max) return;
        // With no way to keep the newest half, as when the disk is full, all of it goes: the limit
        // holds whatever happens.
        const kept = l.keepNewest(info) catch 0;
        sys.truncate(l.fd, kept) catch |err| switch (err) {
            // Tried again at the next look.
            error.WriteFailed => {},
        };
    }

    const KeepError = sys.OpenError || sys.ReadError || sys.WriteError || error{ Replaced, NoSpaceLeft };

    /// Moves the newest half of the log, `was` as it stands, to its start, after the line that
    /// counts what went. Returns the size of what is there then, never past the limit.
    fn keepNewest(l: *const Log, was: sys.Info) KeepError!u64 {
        // The log's own descriptor writes at its end alone.
        const to = try sys.open(l.path_buf[0..l.path_len :0], .write_existing);
        defer sys.close(to);
        const there = try sys.fstat(to);
        if (there.dev != was.dev or there.ino != was.ino) return error.Replaced;
        var buf: [piece]u8 = undefined;
        var from = was.size - l.max / 2;
        const first = try sys.preadFull(l.fd, &buf, from);
        if (std.mem.indexOfScalar(u8, buf[0..first], '\n')) |nl| from += nl + 1;
        const head = try std.fmt.bufPrint(&buf, "[{d} bytes from before the next line are gone: the log was full]\n", .{from});
        try sys.pwriteAll(to, head, 0);
        // What is written always ends before what is still to be read.
        var at: u64 = head.len;
        while (at < l.max) {
            const n = try sys.preadFull(l.fd, buf[0..@intCast(@min(buf.len, l.max - at))], from);
            if (n == 0) break;
            try sys.pwriteAll(to, buf[0..n], at);
            from += n;
            at += n;
        }
        return at;
    }
};

pub const Piped = struct {
    file: Log,
    con: console.Console,
    ends: [2]Fd,
    wake: sys.Wake,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// The last awake time read.
    now_ns: u64,

    pub const StartError = Log.OpenError || sys.ClockError || error{ThreadFailed};

    /// Opens the log at `path` and reads the pipe into it on a thread of its own. `p` stays at its
    /// address until `stop`. `whose` names the program in the line that counts what was left out.
    pub fn start(p: *Piped, path: [:0]const u8, max: u64, whose: []const u8) StartError!void {
        const now_ns = try sys.tryAwakeNs();
        var file = try Log.open(path, max);
        errdefer file.close();
        const ends = try sys.pipe();
        errdefer for (ends) |end| sys.close(end);
        var wake = try sys.Wake.init();
        errdefer wake.deinit();
        p.* = .{ .file = file, .con = .init(now_ns), .ends = ends, .wake = wake, .now_ns = now_ns };
        p.con.whose = whose;
        p.thread = std.Thread.spawn(.{}, loop, .{p}) catch return error.ThreadFailed;
    }

    /// What the program gets for its standard error. The helper keeps it for the next one it starts.
    pub fn writeEnd(p: *const Piped) Fd {
        return p.ends[1];
    }

    /// Writes what is still in the pipe and lets go of it all. The programs that had its write end
    /// are gone: one left has nobody to read it.
    pub fn stop(p: *Piped) void {
        p.stopping.store(true, .release);
        p.wake.signal();
        if (p.thread) |t| t.join();
        p.thread = null;
        for (p.ends) |end| sys.close(end);
        p.wake.deinit();
        p.file.close();
    }

    /// The reads made once the log is stopped, at most: more than a pipe holds.
    const last_reads = 256;

    /// Reads the pipe for as long as a program may write to it: a full one would hold it up.
    fn loop(p: *Piped) void {
        var fds = [_]socket.PollFd{
            .{ .fd = p.ends[0], .events = socket.poll_in, .revents = 0 },
            .{ .fd = p.wake.read_fd, .events = socket.poll_in, .revents = 0 },
        };
        while (!p.stopping.load(.acquire)) {
            const ready = socket.pollMany(&fds, -1) catch |err| switch (err) {
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (ready == 0 or fds[0].revents == 0) continue;
            if (!p.take()) sys.sleepMs(100);
        }
        for (0..last_reads) |_| {
            if (!(socket.pollReadable(p.ends[0], 0) catch false)) break;
            if (!p.take()) break;
        }
        p.put(null);
    }

    /// Reads the pipe once into the log; false when there was nothing.
    fn take(p: *Piped) bool {
        var in: [4096]u8 = undefined;
        const n = c.read(p.ends[0], &in, in.len);
        if (n <= 0) return false;
        p.put(in[0..@intCast(n)]);
        return true;
    }

    /// Hands `bytes` on to the log, or, with none, the end of the last line.
    fn put(p: *Piped, bytes: ?[]const u8) void {
        p.now_ns = sys.tryAwakeNs() catch p.now_ns;
        // Room for every line one read can end, each byte escaped.
        var out: [64 * 1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&out);
        (if (bytes) |b| p.con.feed(b, p.now_ns, &w) else p.con.end(p.now_ns, &w)) catch |err| switch (err) {
            // What did not fit is dropped.
            error.WriteFailed => {},
        };
        p.file.write(w.buffered());
    }
};

const testing = std.testing;
const TestDir = @import("lock.zig").TestDir;

fn testPath(buf: *sys.PathBuf, dir: *const TestDir) ![:0]const u8 {
    return sys.pathZ(buf, "{s}/some.log", .{dir.path()});
}

test "a log past its limit keeps its newest lines whole, says what went, and its other writer goes on in it" {
    const dir = try TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try testPath(&buf, &dir);
    var l = try Log.open(path, 8192);
    defer l.close();
    // Another writer of the same open file, as libkrun is.
    const other = c.dup(l.fd);
    try testing.expect(other >= 0);
    defer sys.close(other);
    var line_buf: [64]u8 = undefined;
    for (0..2_000) |i| {
        const line = try std.fmt.bufPrint(&line_buf, "line {d}\n", .{i});
        try sys.writeAll(other, line);
        l.hold();
        try testing.expect((try sys.fstat(l.fd)).size <= 8192);
    }
    const text = try sys.readFileAlloc(testing.allocator, path, 1 << 20);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.endsWith(u8, text, "line 1998\nline 1999\n"));
    var lines = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
    const head = lines.next() orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, head, " bytes from before the next line are gone: the log was full]"));
    // The rest is every line from one on, in order.
    var next = try std.fmt.parseInt(usize, (lines.next() orelse return error.TestUnexpectedResult)["line ".len..], 10);
    while (lines.next()) |line| {
        next += 1;
        try testing.expectEqual(next, try std.fmt.parseInt(usize, line["line ".len..], 10));
    }
    try testing.expectEqual(@as(usize, 1999), next);
}

test "a log an older helper let grow is cut as it is opened, and one line longer than what is kept too" {
    const dir = try TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try testPath(&buf, &dir);
    const fd = try sys.open(path, .write_create);
    const long: [100_000]u8 = @splat('x');
    for (0..4) |_| try sys.writeAll(fd, &long);
    sys.close(fd);
    var l = try Log.open(path, 200_000);
    defer l.close();
    const size = (try sys.fstat(l.fd)).size;
    try testing.expect(size > 100_000 and size <= 200_000);
}

test "a log whose name another file took, or that has none, is held to its limit all the same" {
    const dir = try TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try testPath(&buf, &dir);
    const lines: [3000]u8 = @splat('\n');
    for ([_]bool{ false, true }) |replaced| {
        var l = try Log.open(path, 4096);
        defer l.close();
        try sys.unlink(path);
        if (replaced) {
            const fd = try sys.open(path, .write_create);
            defer sys.close(fd);
            try sys.writeAll(fd, "someone else's\n");
        }
        for (0..3) |_| l.write(&lines);
        try testing.expect((try sys.fstat(l.fd)).size <= 4096);
        if (!replaced) continue;
        const text = try sys.readFileAlloc(testing.allocator, path, 1 << 20);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("someone else's\n", text);
    }
}

test "what is in the pipe as the log stops is written, a last line with no end too" {
    const dir = try TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try testPath(&buf, &dir);
    var p: Piped = undefined;
    try p.start(path, size_max, "a program's output");
    try sys.writeAll(p.writeEnd(), "one\n\x1b[2Jtwo\nlast");
    p.stop();
    const text = try sys.readFileAlloc(testing.allocator, path, 1 << 20);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("one\n\\x1b[2Jtwo\n[missing newline] last\n", text);
}
