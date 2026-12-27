//! The engine's end of the lines its computers' sources send: `{data}/run/record.sock`
//! (`lines-bypass-the-core`, `sources-number-their-lines-v2`).
//!
//! A helper sends the lines of its computer's sources here: the boundary, the disk tap and Ravine's
//! kernel. They go straight to the counts of the computer's scope of the record
//! (`recorder.counts`), which numbers them, writes their gaps, passes their strings through the
//! secret vault's filter and refuses them while a secret has no value (`VaultGate`). They never
//! reach the core: this file does not import it, and what it is given to find a computer's counts
//! is a function, not the core's state.
//!
//! The socket is the engine's user's alone: 0600, and each peer is checked as the kernel knows it
//! before one byte of it is read. Every socket is non-blocking and waited on in the loop's one
//! `poll`, with the callers'.
//!
//! On the link, little-endian, every frame either way starts with its length (the bytes after
//! it), the computer, and the source's origin: `0` for an outside fact and `1` for an inside
//! report, then its place in the recorder's list of such sources (`recorder.Source.Outside`,
//! `recorder.Source.Inside`). A frame from a source then holds one frame of `recorder.counts`. A
//! frame to it holds one answer: what (1 welcome, 2 ack, 3 ended, 4 stale) and three numbers
//! (welcome: the count, the last number held and the process; ack and ended: the count and the
//! last number; stale: the count).
//!
//! A peer whose frame does not read as this, names a computer the engine does not hold, or the
//! recorder itself as its source, is closed. A peer that ends its side, or is closed so, without
//! ending a count it sent frames for, is a source that died: the count ends with a gap of
//! unknown size. A line the recorder refuses for now, or cannot write, closes the peer without
//! that: its source takes the count up again from the last number held. So does every peer that
//! sends for a computer whose lines a failed flush took back.

const std = @import("std");
const io = @import("io");
const recorder = @import("recorder");

const sys = io.sys;
const socket = io.socket;
const counts = recorder.counts;
const Source = recorder.Source;

pub const Fd = sys.Fd;
pub const Counts = counts.Counts(counts.ScopeLog);

/// The helpers connected at once: one for each computer that runs, and room for reconnects, as
/// many as the callers' connections.
pub const conns_max = 64;
/// A frame's length, computer and origin.
pub const envelope_size = 4 + 8 + 2;
/// An answer's bytes after its length.
pub const reply_body_size = 8 + 2 + 1 + 24;
pub const reply_size = 4 + reply_body_size;
/// The longest frame a source sends, after its length.
const body_max = 8 + 2 + counts.frame_size_max;
/// The answers waiting to be sent to one peer. One that lets more pile up does not read them,
/// and is closed.
const out_max = 64 * reply_size;
/// The pairs of computer and source one peer sends frames for: a helper sends its computer's
/// three.
const opened_max = 8;
/// What is read of the peers in one turn of the loop, before the flushes that answer it. Each turn's
/// flush holds the loop while its writes reach the drive, and a peer's frames of one turn share one:
/// an install's tens of thousands of lines come in as fast as their turns are long, and a helper that
/// waits too long drops lines. No peer keeps the others waiting: a turn's frames, and
/// `read_ns_per_turn` for those that take long, are shared between the peers that sent some. Past
/// `frames_min`, no more is read of a peer once it took its share of either, or sent `bytes_per_turn`.
const frames_per_turn = 1024;
const frames_min = 64;
const bytes_per_turn = 256 << 10;
const read_ns_per_turn = 15 * std.time.ns_per_ms;
/// How many frames are read between two looks at the clock.
const frames_per_look = 16;
/// How long taking connections pauses after `accept` fails (`EMFILE`/`ENFILE`), matching `server.zig`.
const accept_pause_ms: u64 = 100;
const accept_pause_ns: u64 = accept_pause_ms * std.time.ns_per_ms;

/// What the server is given of the engine.
pub const Target = struct {
    ctx: *anyopaque,
    /// The counts of `computer`'s sources; null when the engine holds no such computer, or its
    /// record cannot be opened now.
    counts_fn: *const fn (ctx: *anyopaque, computer: u64) ?*Counts,
    /// Whether the peer of `fd` may send lines, as the kernel knows it. It reads nothing.
    allows_fn: *const fn (ctx: *anyopaque, fd: Fd) bool,
};

const Opened = struct { computer: u64, origin: counts.Origin };

const Conn = struct {
    fd: Fd = -1,
    /// The frame being read, its length first; made when the peer is taken.
    in: []u8 = &.{},
    /// The memory of `in` and `out`, made as one when the peer is taken, so a server's slots of
    /// peers not connected hold no buffer.
    buf: []u8 = &.{},
    in_len: usize = 0,
    /// When the frame being read began to arrive, or null between frames.
    frame_started_ns: ?u64 = null,
    /// When a frame last came in, or the peer last took an answer.
    last_active_ns: u64 = 0,
    out: []u8 = &.{},
    out_len: usize = 0,
    out_pos: usize = 0,
    opened: [opened_max]Opened = undefined,
    opened_len: usize = 0,

    fn live(c: *const Conn) bool {
        return c.fd >= 0;
    }

    fn owns(c: *const Conn, computer: u64, origin: counts.Origin) ?usize {
        for (c.opened[0..c.opened_len], 0..) |o, i| {
            if (o.computer == computer and sameOrigin(o.origin, origin)) return i;
        }
        return null;
    }
};

fn sameOrigin(a: counts.Origin, b: counts.Origin) bool {
    return std.mem.eql(u8, &originBytes(a), &originBytes(b));
}

/// The origin a frame names; null for one the recorder does not take from a source, the recorder
/// itself among them.
pub fn originOf(kind: u8, tag: u8) ?counts.Origin {
    switch (kind) {
        0 => {
            const who = std.enums.fromInt(Source.Outside, tag) orelse return null;
            return switch (who) {
                .boundary, .disk_tap, .comparer => .{ .outside_fact = who },
                .recorder => null,
            };
        },
        1 => return .{ .inside_report = std.enums.fromInt(Source.Inside, tag) orelse return null },
        else => return null,
    }
}

fn originBytes(o: counts.Origin) [2]u8 {
    return switch (o) {
        .outside_fact => |who| .{ 0, @backingInt(who) },
        .inside_report => |who| .{ 1, @backingInt(who) },
    };
}

/// One answer as the link carries it.
pub fn encodeReply(out: *[reply_size]u8, computer: u64, r: counts.Reply) void {
    std.mem.writeInt(u32, out[0..4], reply_body_size, .little);
    std.mem.writeInt(u64, out[4..12], computer, .little);
    const origin = originBytes(r.origin);
    out[12] = origin[0];
    out[13] = origin[1];
    const what: u8, const a: u64, const b: u64, const d: u64 = switch (r.what) {
        .welcome => |w| .{ 1, w.count, w.last_held, w.process },
        .ack => |k| .{ 2, k.count, k.last, 0 },
        .ended => |e| .{ 3, e.count, e.last, 0 },
        .stale => |s| .{ 4, s.count, 0, 0 },
    };
    out[14] = what;
    std.mem.writeInt(u64, out[15..23], a, .little);
    std.mem.writeInt(u64, out[23..31], b, .little);
    std.mem.writeInt(u64, out[31..39], d, .little);
}

pub const Stats = struct {
    frames: u64 = 0,
    replies: u64 = 0,
    refused_peers: u64 = 0,
    /// Peers closed for a frame that did not read, a computer the engine does not hold, or an
    /// origin the recorder does not take.
    closed_bad: u64 = 0,
    /// Peers closed because the recorder refused or could not write a line: their source takes
    /// the count up again.
    closed_refused: u64 = 0,
    /// Counts ended because their source died.
    died: u64 = 0,
    /// Peers closed for sending nothing past the idle timeout.
    closed_idle: u64 = 0,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    target: Target,
    listen_fd: Fd,
    conns: [conns_max]Conn = @splat(.{}),
    /// Which slot of the poll each entry is, from `fillPoll` to `onPoll`: the listening socket
    /// (null) or a peer.
    polled: [conns_max + 1]?usize = @splat(null),
    polled_len: usize = 0,
    /// How many peers sent something in this turn: they share what is read in it.
    readable: usize = 1,
    /// The bytes read of one peer in a turn. A test takes fewer.
    bytes_max: usize = bytes_per_turn,
    /// How long one frame may take to arrive, from its first byte.
    io_timeout_ns: u64,
    /// How long a peer that sends nothing is kept: a live source says its last number long before.
    idle_timeout_ns: u64,
    /// While set, the listening socket is not polled for `poll_in` until this awake time, so
    /// `EMFILE`/`ENFILE` does not spin the event loop. Cleared when a peer closes or the deadline passes.
    accept_paused_until: ?u64 = null,
    stats: Stats = .{},

    pub const OpenError = error{ ListenFailed, SocketPathTooLong, OutOfMemory };

    /// Listens on `path`, which only its owner may use. The server is made on the heap, and
    /// `close` frees it.
    pub fn open(gpa: std.mem.Allocator, path: [:0]const u8, target: Target, io_timeout_ms: u32, idle_timeout_ms: u32) OpenError!*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        const fd = try socket.listen(path);
        // A server that does not open leaves no socket a helper would find and be refused on.
        errdefer socket.removeSocketFile(path) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        errdefer socket.close(fd);
        socket.setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => return error.ListenFailed,
        };
        self.gpa = gpa;
        self.target = target;
        self.listen_fd = fd;
        self.conns = @splat(.{});
        self.polled = @splat(null);
        self.polled_len = 0;
        self.readable = 1;
        self.bytes_max = bytes_per_turn;
        self.io_timeout_ns = @as(u64, io_timeout_ms) * std.time.ns_per_ms;
        self.idle_timeout_ns = @as(u64, idle_timeout_ms) * std.time.ns_per_ms;
        self.accept_paused_until = null;
        self.stats = .{};
        return self;
    }

    /// Closes every peer and the listening socket, as the engine stops, and frees the server.
    /// The counts stay open: the record holds them, and each source takes its count up again
    /// with the next engine. The socket's file is the caller's to remove.
    pub fn close(self: *Server) void {
        for (&self.conns) |*c| self.closeConn(c, .refused, 0);
        socket.close(self.listen_fd);
        self.gpa.destroy(self);
    }

    /// Puts the listening socket and every peer into `fds`; returns how many.
    pub fn fillPoll(self: *Server, fds: []socket.PollFd) usize {
        fds[0] = .{ .fd = self.listen_fd, .events = if (self.accept_paused_until == null) socket.poll_in else 0, .revents = 0 };
        self.polled[0] = null;
        var n: usize = 1;
        for (&self.conns, 0..) |*c, i| {
            if (!c.live()) continue;
            const events: i16 = if (c.out_len > c.out_pos) socket.poll_in | socket.poll_out else socket.poll_in;
            fds[n] = .{ .fd = c.fd, .events = events, .revents = 0 };
            self.polled[n] = i;
            n += 1;
        }
        self.polled_len = n;
        return n;
    }

    /// When `c` is due to be closed: a frame begun and not finished, or a peer idle too long.
    fn deadlineOf(self: *const Server, c: *const Conn) u64 {
        if (c.frame_started_ns) |t| return t + self.io_timeout_ns;
        return c.last_active_ns + self.idle_timeout_ns;
    }

    /// When the next peer is due to be closed or taking connections resumes, or null when none.
    pub fn deadline(self: *const Server) ?u64 {
        var d: ?u64 = self.accept_paused_until;
        for (&self.conns) |*c| {
            if (!c.live()) continue;
            const due = self.deadlineOf(c);
            d = if (d) |x| @min(x, due) else due;
        }
        return d;
    }

    /// Nobody listened to the peers for the last `ns`: that time is none of theirs.
    pub fn leaveOut(self: *Server, ns: u64) void {
        for (&self.conns) |*c| {
            if (c.frame_started_ns) |*t| t.* +|= ns;
            c.last_active_ns +|= ns;
        }
    }

    /// Acts on what `poll` said of the entries `fillPoll` made, at awake time `now_ns`.
    pub fn onPoll(self: *Server, fds: []const socket.PollFd, now_ns: u64) void {
        var readable: usize = 0;
        for (fds[0..self.polled_len], self.polled[0..self.polled_len]) |pfd, owner| {
            readable += @intFromBool(owner != null and pfd.revents & socket.poll_readable != 0);
        }
        self.readable = @max(readable, 1);
        for (fds[0..self.polled_len], self.polled[0..self.polled_len]) |pfd, owner| {
            if (pfd.revents == 0) continue;
            const i = owner orelse {
                if (pfd.revents & socket.poll_in != 0) self.acceptAll(now_ns);
                continue;
            };
            const c = &self.conns[i];
            if (!c.live()) continue;
            if (pfd.revents & socket.poll_out != 0) self.flushOut(c, now_ns);
            if (!c.live()) continue;
            if (pfd.revents & socket.poll_readable != 0) self.onReadable(c, now_ns);
        }
        self.polled_len = 0;
    }

    /// Closes every peer whose frame took too long, as a source that broke the protocol, and
    /// every peer idle too long. An idle peer's counts stay open: their silences are written, and
    /// a source still alive takes them up again. Also resumes accepting once any pause has passed.
    pub fn expire(self: *Server, now_ns: u64) void {
        if (self.accept_paused_until) |until| {
            if (now_ns >= until) self.accept_paused_until = null;
        }
        for (&self.conns) |*c| {
            if (!c.live() or now_ns < self.deadlineOf(c)) continue;
            if (c.frame_started_ns != null) {
                self.closeBad(c, now_ns);
            } else {
                self.stats.closed_idle += 1;
                self.closeConn(c, .refused, now_ns);
            }
        }
    }

    /// Sends each answer of `replies`, for `computer`, to the peer that sends frames for its
    /// source; an answer for a source no peer sends for is dropped: the source asks again.
    pub fn route(self: *Server, computer: u64, replies: []const counts.Reply, now_ns: u64) void {
        for (replies) |r| {
            for (&self.conns) |*c| {
                if (!c.live() or c.owns(computer, r.origin) == null) continue;
                var bytes: [reply_size]u8 = undefined;
                encodeReply(&bytes, computer, r);
                self.queue(c, &bytes, now_ns);
                self.stats.replies += 1;
                break;
            }
        }
    }

    fn acceptAll(self: *Server, now_ns: u64) void {
        var n: usize = 0;
        while (n < conns_max) : (n += 1) {
            const taken = socket.acceptNext(self.listen_fd) catch |err| switch (err) {
                // Pause accepting so `EMFILE`/`ENFILE` does not spin the event loop; cleared when
                // a peer closes or `accept_pause_ns` passes.
                error.TooManyOpen, error.AcceptFailed => {
                    self.accept_paused_until = now_ns +| accept_pause_ns;
                    return;
                },
            };
            const fd = taken orelse return;
            self.acceptOne(fd, now_ns);
        }
    }

    fn acceptOne(self: *Server, fd: Fd, now_ns: u64) void {
        // The peer is checked before anything is read from it.
        if (!self.target.allows_fn(self.target.ctx, fd)) {
            self.stats.refused_peers += 1;
            socket.close(fd);
            return;
        }
        const slot = for (&self.conns) |*c| {
            if (!c.live()) break c;
        } else {
            socket.close(fd);
            return;
        };
        socket.setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => {
                socket.close(fd);
                return;
            },
        };
        const buf = self.gpa.alloc(u8, 4 + body_max + out_max) catch |err| switch (err) {
            error.OutOfMemory => {
                socket.close(fd);
                return;
            },
        };
        slot.* = .{ .fd = fd, .buf = buf, .in = buf[0 .. 4 + body_max], .out = buf[4 + body_max ..], .last_active_ns = now_ns };
    }

    const How = enum { died, refused };

    /// Closes `c`. A peer that `died` takes the counts it sent frames for with it, each ended
    /// with a gap of unknown size; one `refused` leaves them open, for its source to take up
    /// again.
    fn closeConn(self: *Server, c: *Conn, how: How, now_ns: u64) void {
        if (!c.live()) return;
        socket.close(c.fd);
        c.fd = -1;
        // A descriptor is free again: a helper waiting to be taken may be.
        self.accept_paused_until = null;
        switch (how) {
            .died => {
                var replies_buf: [counts.replies_max]counts.Reply = undefined;
                for (c.opened[0..c.opened_len]) |o| {
                    const cs = self.target.counts_fn(self.target.ctx, o.computer) orelse continue;
                    const was_open = cs.openOf(o.origin) != null;
                    cs.died(o.origin) catch |err| switch (err) {
                        // The gap is not written now: the count stays open, and its source's
                        // next hello or silence settles it.
                        else => continue,
                    };
                    if (was_open) self.stats.died += 1;
                    var replies: counts.Replies = .initBuffer(&replies_buf);
                    self.flushInto(cs, o.computer, &replies, now_ns) catch |err| switch (err) {
                        else => continue,
                    };
                    self.route(o.computer, replies.items, now_ns);
                }
            },
            .refused => {},
        }
        std.crypto.secureZero(u8, c.buf);
        self.gpa.free(c.buf);
        c.* = .{};
    }

    /// Closes `c` for what it sent, or for not reading what it was sent: its source broke the
    /// protocol, and died.
    fn closeBad(self: *Server, c: *Conn, now_ns: u64) void {
        self.stats.closed_bad += 1;
        self.closeConn(c, .died, now_ns);
    }

    fn queue(self: *Server, c: *Conn, bytes: []const u8, now_ns: u64) void {
        if (c.out_pos > 0) {
            std.mem.copyForwards(u8, c.out[0 .. c.out_len - c.out_pos], c.out[c.out_pos..c.out_len]);
            c.out_len -= c.out_pos;
            c.out_pos = 0;
        }
        if (out_max - c.out_len < bytes.len) {
            // A peer that does not read its answers.
            return self.closeBad(c, now_ns);
        }
        @memcpy(c.out[c.out_len..][0..bytes.len], bytes);
        c.out_len += bytes.len;
        self.flushOut(c, now_ns);
    }

    fn flushOut(self: *Server, c: *Conn, now_ns: u64) void {
        while (c.out_pos < c.out_len) {
            const n = socket.sendSome(c.fd, c.out[c.out_pos..c.out_len]) catch |err| switch (err) {
                error.SendFailed => return self.closeConn(c, .died, now_ns),
            };
            if (n == 0) return;
            c.out_pos += n;
            c.last_active_ns = now_ns;
        }
    }

    fn onReadable(self: *Server, c: *Conn, now_ns: u64) void {
        // The counts written to by the frames of this turn: flushed, and answered, once.
        var touched: [opened_max]u64 = undefined;
        var touched_len: usize = 0;
        defer self.flushTouched(touched[0..touched_len], now_ns);
        var read: Read = .{};
        while (c.live() and (c.in_len > 0 or self.takesMore(&read))) {
            const need: usize = if (c.in_len < 4) 4 else 4 + @as(usize, std.mem.readInt(u32, c.in[0..4], .little));
            const got = socket.recvSome(c.fd, c.in[c.in_len..need]) catch |err| switch (err) {
                error.RecvFailed => return self.closeConn(c, .died, now_ns),
            };
            const n = got orelse return;
            if (n == 0) return self.closeConn(c, .died, now_ns);
            if (c.in_len == 0) c.frame_started_ns = now_ns;
            c.in_len += n;
            c.last_active_ns = now_ns;
            if (c.in_len == 4) {
                const len = std.mem.readInt(u32, c.in[0..4], .little);
                if (len < 8 + 2 + 1 or len > body_max) {
                    return self.closeBad(c, now_ns);
                }
                continue;
            }
            if (c.in_len < need) continue;
            const computer = self.frame(c, now_ns) orelse return;
            read.frames += 1;
            read.bytes += need;
            read.computer = computer;
            c.in_len = 0;
            c.frame_started_ns = null;
            for (touched[0..touched_len]) |t| {
                if (t == computer) break;
            } else if (touched_len < touched.len) {
                touched[touched_len] = computer;
                touched_len += 1;
            }
        }
    }

    /// What was read of one peer in this turn.
    const Read = struct {
        frames: usize = 0,
        bytes: usize = 0,
        /// The computer of the last frame.
        computer: u64 = 0,
        /// When no more is read, from the first look at the clock on: a peer's own time, for the flushes
        /// that answer the peers before it are not reading.
        until_ns: ?u64 = null,
    };

    /// Whether another frame of the peer is read in this turn.
    fn takesMore(self: *const Server, read: *Read) bool {
        if (read.frames < frames_min) return true;
        if (read.frames >= frames_per_turn / self.readable or read.bytes >= self.bytes_max) return false;
        if (read.frames % frames_per_look != 0) return true;
        const cs = self.target.counts_fn(self.target.ctx, read.computer) orelse return false;
        const now = cs.log.scope.ops.awakeNs() catch |err| switch (err) {
            error.ClockFailed => return false,
        };
        const until = read.until_ns orelse now +| read_ns_per_turn / self.readable;
        read.until_ns = until;
        return now < until;
    }

    /// Hands the frame in `c.in` to its computer's counts; the computer, or null when `c` was
    /// closed for it.
    fn frame(self: *Server, c: *Conn, now_ns: u64) ?u64 {
        const body = c.in[4..c.in_len];
        const computer = std.mem.readInt(u64, body[0..8], .little);
        const origin = originOf(body[8], body[9]) orelse {
            self.closeBad(c, now_ns);
            return null;
        };
        const cs = self.target.counts_fn(self.target.ctx, computer) orelse {
            self.closeBad(c, now_ns);
            return null;
        };
        if (!self.own(c, computer, origin)) {
            self.closeBad(c, now_ns);
            return null;
        }
        self.stats.frames += 1;
        cs.frame(origin, body[10..], now_ns) catch |err| switch (err) {
            // Refused for now, or not written: nothing of it is answered, and the source sends
            // it again once it takes the count up again.
            else => {
                self.stats.closed_refused += 1;
                self.closeConn(c, .refused, now_ns);
                return null;
            },
        };
        return computer;
    }

    /// Makes `c` the peer of `computer`'s source `origin`: a reconnect takes it from the peer
    /// before it, which then no longer ends its counts when it goes. False when `c` sends for
    /// more sources than a helper has.
    fn own(self: *Server, c: *Conn, computer: u64, origin: counts.Origin) bool {
        if (c.owns(computer, origin) != null) return true;
        for (&self.conns) |*other| {
            if (other == c or !other.live()) continue;
            const i = other.owns(computer, origin) orelse continue;
            other.opened[i] = other.opened[other.opened_len - 1];
            other.opened_len -= 1;
        }
        if (c.opened_len == opened_max) return false;
        c.opened[c.opened_len] = .{ .computer = computer, .origin = origin };
        c.opened_len += 1;
        return true;
    }

    fn flushTouched(self: *Server, computers: []const u64, now_ns: u64) void {
        for (computers) |computer| self.flushCounts(computer, now_ns);
    }

    /// Makes what `computer`'s counts wrote durable, and answers it.
    pub fn flushCounts(self: *Server, computer: u64, now_ns: u64) void {
        const cs = self.target.counts_fn(self.target.ctx, computer) orelse return;
        var replies_buf: [counts.replies_max]counts.Reply = undefined;
        var replies: counts.Replies = .initBuffer(&replies_buf);
        self.flushInto(cs, computer, &replies, now_ns) catch |err| switch (err) {
            // Nothing is answered: the next flush answers what it then makes durable.
            else => return,
        };
        self.route(computer, replies.items, now_ns);
    }

    /// Flushes `cs`, the counts of `computer`, and puts its answers in `replies`. When that takes
    /// lines back, the peers that send for the computer are closed, whichever of their sources the
    /// lines were of: each says hello again, and sends from the last number held.
    fn flushInto(self: *Server, cs: *Counts, computer: u64, replies: *counts.Replies, now_ns: u64) Counts.Error!void {
        const backs = cs.log.place().backs;
        cs.flush(replies) catch |err| {
            if (cs.log.place().backs != backs) self.closeSources(computer, now_ns);
            return err;
        };
    }

    fn closeSources(self: *Server, computer: u64, now_ns: u64) void {
        for (&self.conns) |*c| {
            if (!c.live()) continue;
            for (c.opened[0..c.opened_len]) |o| {
                if (o.computer != computer) continue;
                self.stats.closed_refused += 1;
                self.closeConn(c, .refused, now_ns);
                break;
            }
        }
    }
};

const testing = std.testing;

/// A server over the record of one computer on a simulated machine, and what peers send it.
const TestRecord = struct {
    dir: io.testdir.TestDir,
    path_buf: sys.PathBuf = undefined,
    sim: io.sim_sys.SimSys,
    ops: sys.Sys = undefined,
    vtable: sys.Sys.VTable = undefined,
    scope: recorder.Scope = undefined,
    log: counts.ScopeLog = undefined,
    fields: []u8 = &.{},
    counts: Counts = undefined,
    server: *Server = undefined,

    fn init(t: *TestRecord) !void {
        t.* = .{ .dir = try io.testdir.make(), .sim = .init(testing.allocator, .{}) };
        t.sim.mkdirDurable("/record");
        t.ops = t.sim.ops();
        t.vtable = t.ops.vtable.*;
        t.vtable.flush = slowFlush;
        t.ops.vtable = &t.vtable;
        t.scope = try recorder.Scope.openWithSys(testing.allocator, &t.ops, "/record/c1", 1);
        t.log = .{ .scope = &t.scope, .guard = null, .refuses = false };
        t.fields = try testing.allocator.alloc(u8, counts.frame_size_max);
        t.counts = .init(&t.log, t.fields, std.time.ns_per_hour);
        const path = try sys.pathZ(&t.path_buf, "{s}/record.sock", .{t.dir.path()});
        t.server = try Server.open(testing.allocator, path, .{ .ctx = t, .counts_fn = countsOf, .allows_fn = allows }, 60_000, 60_000);
    }

    fn deinit(t: *TestRecord) void {
        t.server.close();
        testing.allocator.free(t.fields);
        t.scope.close();
        t.sim.deinit();
        t.dir.remove();
    }

    /// A flush takes as long as a drive's.
    fn slowFlush(ctx: *anyopaque, fd: Fd) sys.WriteError!void {
        const sim: *io.sim_sys.SimSys = @ptrCast(@alignCast(ctx));
        sim.advance(5 * std.time.ns_per_ms);
        return sim.ops().flush(fd);
    }

    fn countsOf(ctx: *anyopaque, computer: u64) ?*Counts {
        const t: *TestRecord = @ptrCast(@alignCast(ctx));
        return if (computer == 1) &t.counts else null;
    }

    fn allows(_: *anyopaque, _: Fd) bool {
        return true;
    }

    fn turn(t: *TestRecord) !void {
        var fds: [conns_max + 1]socket.PollFd = undefined;
        const n = t.server.fillPoll(&fds);
        _ = try socket.pollMany(fds[0..n], 0);
        t.server.onPoll(fds[0..n], 0);
    }

    /// A peer of the source `who`, its count opened or taken up.
    fn peer(t: *TestRecord, who: Source.Outside, resume_count: ?u64) !Peer {
        const p: Peer = .{ .fd = try socket.connect(try sys.pathZ(&t.path_buf, "{s}/record.sock", .{t.dir.path()})), .who = who };
        try socket.setNonBlocking(p.fd);
        try t.turn();
        try p.send(.{ .hello = .{ .process = 9, .version = 1, .resume_count = resume_count } });
        try t.turn();
        return p;
    }
};

const Peer = struct {
    fd: Fd,
    who: Source.Outside,

    /// Writes `f` as the link carries it; its bytes.
    fn put(p: *const Peer, buf: []u8, f: counts.Frame) !usize {
        const body = try counts.encode(buf[envelope_size..], f);
        std.mem.writeInt(u32, buf[0..4], @intCast(8 + 2 + body.len), .little);
        std.mem.writeInt(u64, buf[4..12], 1, .little);
        buf[12..14].* = originBytes(.{ .outside_fact = p.who });
        return envelope_size + body.len;
    }

    fn send(p: *const Peer, f: counts.Frame) !void {
        var buf: [128]u8 = undefined;
        const len = try p.put(&buf, f);
        try testing.expectEqual(len, try socket.sendSome(p.fd, buf[0..len]));
    }

    /// Sends the lines `from..to` of count `count` at once: a socket takes fewer bytes in many pieces.
    fn lines(p: *const Peer, count: u64, from: u64, to: u64) !void {
        var buf: [32 << 10]u8 = undefined;
        var len: usize = 0;
        for (from..to) |n| len += try p.put(buf[len..], .{ .line = .{ .count = count, .n = n, .kind = "k", .fields = "{}" } });
        try testing.expectEqual(len, try socket.sendSome(p.fd, buf[0..len]));
    }

    /// The next answer's count and last number; null when none waits.
    fn answer(p: *const Peer) !?[2]u64 {
        var got: [reply_size]u8 = undefined;
        const n = try socket.recvSome(p.fd, &got) orelse return null;
        if (n == 0) return error.LinkClosed;
        return .{ std.mem.readInt(u64, got[15..23], .little), std.mem.readInt(u64, got[23..31], .little) };
    }
};

test "a peer's queued lines share one flush and one answer" {
    var t: TestRecord = undefined;
    try t.init();
    defer t.deinit();
    const p = try t.peer(.disk_tap, null);
    defer socket.close(p.fd);
    try testing.expectEqual([2]u64{ 1, 0 }, (try p.answer()).?);
    try p.lines(1, 1, 901);
    const flushes = t.scope.flushes;
    try t.turn();
    try testing.expectEqual([2]u64{ 1, 900 }, (try p.answer()).?);
    try testing.expectEqual(null, try p.answer());
    try testing.expectEqual(flushes + 1, t.scope.flushes);
}

test "peers that send at once each take their share of a turn's frames, whatever the flushes take" {
    var t: TestRecord = undefined;
    try t.init();
    defer t.deinit();
    const a = try t.peer(.disk_tap, null);
    defer socket.close(a.fd);
    const b = try t.peer(.boundary, null);
    defer socket.close(b.fd);
    const share = frames_per_turn / 2;
    for ([_]*const Peer{ &a, &b }, 1..) |p, count| {
        try testing.expectEqual([2]u64{ count, 0 }, (try p.answer()).?);
        try p.lines(count, 1, share + 201);
    }
    for ([_]u64{ share, share + 200 }) |last| {
        try t.turn();
        for ([_]*const Peer{ &a, &b }, 1..) |p, count| try testing.expectEqual([2]u64{ count, last }, (try p.answer()).?);
    }
}

test "a turn stops at a peer's bytes, at its time, and at the fewest frames when the clock fails" {
    var t: TestRecord = undefined;
    try t.init();
    defer t.deinit();
    const p = try t.peer(.disk_tap, null);
    defer socket.close(p.fd);
    _ = try p.answer();
    try p.lines(1, 1, 401);
    // Each line takes 35 bytes.
    t.server.bytes_max = 100 * 35;
    try t.turn();
    try testing.expectEqual([2]u64{ 1, 100 }, (try p.answer()).?);
    t.server.bytes_max = bytes_per_turn;
    t.sim.fault = .{ .at = t.sim.op_calls.get(.awake_clock) + 1, .op = .awake_clock, .effect = .fail };
    try t.turn();
    try testing.expectEqual([2]u64{ 1, 100 + frames_min }, (try p.answer()).?);
    var read: Server.Read = .{ .frames = frames_min, .computer = 1 };
    try testing.expect(t.server.takesMore(&read));
    t.sim.advance(read_ns_per_turn - 1);
    try testing.expect(t.server.takesMore(&read));
    t.sim.advance(1);
    try testing.expect(!t.server.takesMore(&read));
    read.frames += 1;
    try testing.expect(t.server.takesMore(&read));
}

test "a flush that fails after hundreds of lines takes them all back, and each is there once when sent again" {
    var t: TestRecord = undefined;
    try t.init();
    defer t.deinit();
    const p = try t.peer(.disk_tap, null);
    defer socket.close(p.fd);
    _ = try p.answer();
    try p.lines(1, 1, 101);
    try t.turn();
    try testing.expectEqual([2]u64{ 1, 100 }, (try p.answer()).?);
    try p.lines(1, 101, 801);
    t.sim.fault = .{ .at = t.sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
    try t.turn();
    try testing.expectError(error.LinkClosed, p.answer());
    const again = try t.peer(.disk_tap, 1);
    defer socket.close(again.fd);
    try testing.expectEqual([2]u64{ 1, 100 }, (try again.answer()).?);
    try again.lines(1, 101, 801);
    try t.turn();
    try testing.expectEqual([2]u64{ 1, 800 }, (try again.answer()).?);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try t.scope.query(testing.allocator, .{}, &out);
    try testing.expectEqual(@as(usize, 800), std.mem.count(u8, out.items, "\"kind\":\"k\""));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.items, "\"kind\":\"gap\""));
}

test "record.sock pauses accept on accept failure and resumes after deadline or peer close" {
    var t: TestRecord = undefined;
    try t.init();
    defer t.deinit();
    var fds: [conns_max + 1]socket.PollFd = undefined;
    const pause_ns: u64 = 100 * std.time.ns_per_ms;

    // Trigger accept failure (EBADF -> error.AcceptFailed) via invalid listen_fd.
    const real_listen = t.server.listen_fd;
    t.server.listen_fd = -1;
    t.server.acceptAll(1_000);
    t.server.listen_fd = real_listen;

    try testing.expectEqual(@as(?u64, 1_000 + pause_ns), t.server.deadline());
    _ = t.server.fillPoll(&fds);
    try testing.expectEqual(@as(i16, 0), fds[0].events);

    // Before the pause deadline, listening stays masked.
    t.server.expire(1_000 + pause_ns - 1);
    _ = t.server.fillPoll(&fds);
    try testing.expectEqual(@as(i16, 0), fds[0].events);

    // At the pause deadline, listening resumes.
    t.server.expire(1_000 + pause_ns);
    try testing.expectEqual(@as(?u64, null), t.server.deadline());
    _ = t.server.fillPoll(&fds);
    try testing.expectEqual(socket.poll_in, fds[0].events);

    // Closing a live connection clears the accept pause immediately.
    const p = try t.peer(.disk_tap, null);
    _ = try p.answer();
    t.server.listen_fd = -1;
    t.server.acceptAll(2_000);
    t.server.listen_fd = real_listen;
    _ = t.server.fillPoll(&fds);
    try testing.expectEqual(@as(i16, 0), fds[0].events);
    try testing.expectEqual(@as(?u64, 2_000 + pause_ns), t.server.deadline());

    socket.close(p.fd);
    try t.turn();
    _ = t.server.fillPoll(&fds);
    try testing.expectEqual(socket.poll_in, fds[0].events);
    try testing.expectEqual(@as(?u64, null), t.server.deadline());
}
