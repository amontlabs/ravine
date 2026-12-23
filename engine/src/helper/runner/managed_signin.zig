//! A managed computer's sign-ins (`sign-in-from-a-computer`): the links its `BROWSER` command
//! sends, and the one-shot callback ports the engine opens on the Mac.
//!
//! - **Links.** The guest's `BROWSER` connects to the Mac's vsock port `browser_port`, which
//!   libkrun connects to `{data}/h/<hex16>-sign`, and writes one `SILK` frame. The link is read
//!   again here (`signin.browser.decode`) and only a link that reads is sent to the monitors as
//!   `link_requested`, and kept until an engine has it (`owed`). Nothing is opened here: the engine
//!   asks the owner first.
//! - **Callback ports.** `open_port` binds the link's `redirect_uri` port on the Mac's loopback
//!   (`signin.listener`), served on a thread of its own until `close_port`. Its one forward goes to
//!   the same port in the computer through the Mac's vsock port `callback_port`, which libkrun
//!   connects to the guest's port of the same number: the helper writes `SILC`, the port in two
//!   bytes, most significant first, then the browser's request, ends its side, and reads the reply
//!   to its end. No byte of it reaches the browser, which `signin.listener` answers. When the
//!   forward is done, `port_finished` goes to the monitors, or as the port closes when none came,
//!   and again each time an engine asks again while the port is still open here. The engine closes
//!   the port once it has that; until then it answers that the sign-in ended, and gives its place to
//!   the next sign-in that needs it. A port once closed is never bound again: an open read after its
//!   close would bind one that nobody closes (`BindOnce`).

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const signin = @import("signin");
const owed = @import("owed.zig");
const serve = @import("serve.zig");

const c = std.c;
const sys = io.sys;
const control = daemon.control;
const listener = signin.listener;

pub const Fd = sys.Fd;

/// The vsock port the guest's `BROWSER` writes its link to, on the Mac.
pub const browser_port: u32 = 2201;
/// The vsock port in the guest that passes a callback to the program waiting on its loopback.
pub const callback_port: u32 = 2202;
/// The callback ports open at once.
pub const ports_max = control.sign_in_ports_max;
/// What a forward's exchange takes in all: a guest that sends its reply a byte at a time never
/// holds the port's one thread longer.
const exchange_total_ms = 15_000;
/// What a link's sender has to write its frame.
pub const frame_timeout_ms = 2_000;

/// The links sent by the guest's `BROWSER`, read off `{data}/h/<hex16>-sign`.
pub const Links = struct {
    server: *serve.Server,
    /// The links the engine has not said it has.
    owed: *owed.Links,
    listener: control.Listener,
    frame_timeout_ms: u32 = frame_timeout_ms,
    worker: serve.UnixSocketWorker = undefined,
    /// Frames that did not read as a link a Mac opens.
    refused: u64 = 0,
    /// Senders that did not finish their frame in `frame_timeout_ms`.
    timed_out: u64 = 0,
    sent: u64 = 0,

    pub fn start(l: *Links) serve.StartError!void {
        l.worker = .{ .listener = l.listener };
        try l.worker.start(l, onConn);
    }

    pub fn stop(l: *Links) void {
        l.worker.stop();
    }

    /// Reads one frame from `fd`, and sends its link to the monitors when it reads. The frame has
    /// `frame_timeout_ms` in all, however its bytes are spread, and a stop ends the wait for it:
    /// a sender that writes a byte at a time never holds the links, nor their stop.
    fn onConn(ctx: *anyopaque, fd: Fd, wake: *sys.Wake, stopping: *const std.atomic.Value(bool)) void {
        const l: *Links = @ptrCast(@alignCast(ctx));
        io.socket.setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => {
                l.refused += 1;
                return;
            },
        };
        var buf: [signin.browser.frame_max]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const began = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => return,
        };
        const until = began + @as(u64, l.frame_timeout_ms) * std.time.ns_per_ms;
        var got: usize = 0;
        while (got < buf.len) {
            if (signin.browser.decode(buf[0..got])) |d| {
                l.send(d.link, began);
                return;
            } else |err| switch (err) {
                error.Incomplete => {},
                else => {
                    l.refused += 1;
                    return;
                },
            }
            switch (serve.waitReady(fd, io.socket.poll_in, wake, stopping, until)) {
                .ready => {},
                .stopping => return,
                .timed_out => {
                    l.timed_out += 1;
                    return;
                },
            }
            const n = io.socket.recvSome(fd, buf[got..]) catch return;
            const more = n orelse continue;
            if (more == 0) break;
            got += more;
        }
        if (signin.browser.decode(buf[0..got])) |d| {
            l.send(d.link, began);
        } else |_| {
            l.refused += 1;
        }
    }

    fn send(l: *Links, url: []const u8, at_ns: u64) void {
        l.sent += 1;
        // A frame holds no link longer than one that is kept.
        var link = owed.Link.init(url, at_ns) orelse return;
        defer link.forget();
        l.owed.say(l.server, &link, at_ns);
    }
};

/// One callback port, served on its own thread.
pub const Port = struct {
    ports: *Ports,
    id: u64,
    port: listener.Listener = .{},
    wake: sys.Wake = undefined,
    thread: std.Thread = undefined,
    closing: std.atomic.Value(bool) = .init(false),
    /// Its forward is done, or it closed without one: `port_finished` is sent for it.
    finished: std.atomic.Value(bool) = .init(false),

    fn hooks(p: *Port) listener.Hooks {
        return .{ .ctx = p, .exchange = exchange, .finished = onFinished };
    }

    fn run(p: *Port) void {
        while (!p.closing.load(.acquire)) {
            if (p.port.pumpWake(-1, p.wake.read_fd) catch break) p.wake.drain();
        }
        p.port.close();
    }

    fn onFinished(ctx: *anyopaque, _: listener.PortFinished) void {
        const p: *Port = @ptrCast(@alignCast(ctx));
        p.finish();
    }

    fn finish(p: *Port) void {
        if (p.finished.swap(true, .acq_rel)) return;
        p.ports.server.push(.{ .port_finished = .{ .port_id = p.id } });
    }

    fn exchange(ctx: *anyopaque, request: []const u8, reply: listener.Reply) listener.ExchangeError!void {
        const p: *Port = @ptrCast(@alignCast(ctx));
        const start_ns = sys.tryAwakeNs() catch return error.UpstreamFailed;
        const until = start_ns + exchange_total_ms * std.time.ns_per_ms;
        const fd = io.socket.connect(p.ports.callbackPath()) catch return error.UpstreamFailed;
        defer sys.close(fd);
        io.socket.setNonBlocking(fd) catch return error.UpstreamFailed;
        var head: [6]u8 = undefined;
        @memcpy(head[0..4], "SILC");
        std.mem.writeInt(u16, head[4..6], p.port.port, .big);
        try p.send(fd, &head, until);
        try p.send(fd, request, until);
        _ = c.shutdown(fd, 1);
        var buf: [16 * 1024]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        while (true) {
            try p.wait(fd, io.socket.poll_in, until);
            const n = io.socket.recvSome(fd, &buf) catch return error.UpstreamFailed;
            const got = n orelse continue;
            if (got == 0) return;
            reply.write(buf[0..got]) catch return error.UpstreamFailed;
        }
    }

    fn send(p: *Port, fd: Fd, bytes: []const u8, until: u64) listener.ExchangeError!void {
        var done: usize = 0;
        while (done < bytes.len) {
            try p.wait(fd, io.socket.poll_out, until);
            done += io.socket.sendSome(fd, bytes[done..]) catch return error.UpstreamFailed;
        }
    }

    /// Waits for the guest until `until`. The port's close ends the wait: a guest that does not
    /// answer never holds up the close, nor the computer's stop.
    fn wait(p: *Port, fd: Fd, events: i16, until: u64) listener.ExchangeError!void {
        return switch (serve.waitReady(fd, events, &p.wake, &p.closing, until)) {
            .ready => {},
            .stopping, .timed_out => error.UpstreamFailed,
        };
    }
};

/// The callback ports of one computer.
pub const Ports = struct {
    gpa: std.mem.Allocator,
    server: *serve.Server,
    callback_buf: sys.PathBuf = @splat(0),
    callback_len: usize = 0,
    mutex: sys.Mutex = .{},
    slots: [ports_max]?*Port = @splat(null),
    /// The ids closed, each never bound from then on.
    ended: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// An id closed could not be kept for want of memory: nothing opens any more.
    forgot: bool = false,
    /// `closeAll` began: no port opens any more, so none outlives the ports.
    closed: bool = false,

    pub fn init(p: *Ports, gpa: std.mem.Allocator, server: *serve.Server, callback: []const u8) error{NameTooLong}!void {
        p.* = .{ .gpa = gpa, .server = server };
        const path = try sys.pathZ(&p.callback_buf, "{s}", .{callback});
        p.callback_len = path.len;
    }

    fn callbackPath(p: *const Ports) []const u8 {
        return p.callback_buf[0..p.callback_len];
    }

    pub const OpenError = error{ BadLink, BadId, InUse, Full, OpenFailed, OutOfMemory, ThreadFailed, Closed };

    /// Opens the callback port `link_text`'s `redirect_uri` names, as port `id`. One not closed yet
    /// whose sign-in is done goes for it, when it holds that port of the Mac or the last place. Asked
    /// again for a port it opened, by an engine that did not hear so, it says so again.
    pub fn open(p: *Ports, id: u64, link_text: []const u8) OpenError!void {
        const link = signin.url.parse(link_text) catch return error.BadLink;
        const id32 = std.math.cast(u32, id) orelse return error.BadId;
        var ended: ?u64 = null;
        // Said again once the lock is let go: the engine may not have heard it.
        defer if (ended) |e| p.server.push(.{ .port_finished = .{ .port_id = e } });
        p.mutex.lock();
        defer p.mutex.unlock();
        if (p.closed or p.forgot or p.ended.contains(id)) return error.Closed;
        var free: ?usize = null;
        var done: ?usize = null;
        var holds_port = false;
        for (p.slots, 0..) |slot, i| {
            const s = slot orelse {
                if (free == null) free = i;
                continue;
            };
            if (s.id == id) return if (s.port.matchesLink(&link)) {} else error.InUse;
            if (!s.finished.load(.acquire)) continue;
            const same = s.port.port == link.port;
            if (done == null or same) done = i;
            holds_port = holds_port or same;
        }
        const at = (if (holds_port) done else free orelse done) orelse return error.Full;
        if (p.slots[at]) |old| {
            ended = old.id;
            p.slots[at] = null;
            p.remember(old.id);
            p.end(old);
        }
        const port = try p.gpa.create(Port);
        errdefer p.gpa.destroy(port);
        port.* = .{ .ports = p, .id = id, .wake = sys.Wake.init() catch return error.OpenFailed };
        errdefer port.wake.deinit();
        port.port.open(listener.Config.of(&link, id32), port.hooks()) catch return error.OpenFailed;
        errdefer port.port.close();
        port.thread = std.Thread.spawn(.{}, Port.run, .{port}) catch return error.ThreadFailed;
        p.slots[at] = port;
    }

    /// The mutex is held.
    fn remember(p: *Ports, id: u64) void {
        if (p.closed) return;
        p.ended.put(p.gpa, id, {}) catch |err| switch (err) {
            error.OutOfMemory => p.forgot = true,
        };
    }

    /// Closes port `id`: its thread ends and its sockets close. A port that never forwarded is
    /// finished now. A port not open is closed already, and is not opened any more.
    pub fn close(p: *Ports, id: u64) void {
        const port = blk: {
            p.mutex.lock();
            defer p.mutex.unlock();
            p.remember(id);
            for (&p.slots) |*slot| {
                const s = slot.* orelse continue;
                if (s.id != id) continue;
                slot.* = null;
                break :blk s;
            }
            return;
        };
        p.end(port);
    }

    fn end(p: *Ports, port: *Port) void {
        port.closing.store(true, .release);
        port.wake.signal();
        port.thread.join();
        port.wake.deinit();
        port.finish();
        p.gpa.destroy(port);
    }

    /// Says again which of the ports open here are finished: the engine that asked for one may have
    /// been away as it finished, and takes a port it no longer holds for nothing.
    pub fn finishedAgain(p: *Ports) void {
        var ids: [ports_max]u64 = undefined;
        var n: usize = 0;
        {
            p.mutex.lock();
            defer p.mutex.unlock();
            for (p.slots) |slot| {
                const s = slot orelse continue;
                if (!s.finished.load(.acquire)) continue;
                ids[n] = s.id;
                n += 1;
            }
        }
        for (ids[0..n]) |id| p.server.push(.{ .port_finished = .{ .port_id = id } });
    }

    pub fn isOpen(p: *Ports, id: u64) bool {
        p.mutex.lock();
        defer p.mutex.unlock();
        for (p.slots) |slot| {
            const s = slot orelse continue;
            if (s.id == id) return true;
        }
        return false;
    }

    /// Closes every port, and refuses every open from now on.
    pub fn closeAll(p: *Ports) void {
        p.mutex.lock();
        p.closed = true;
        p.ended.deinit(p.gpa);
        p.ended = .empty;
        p.mutex.unlock();
        for (0..ports_max) |i| {
            const port = blk: {
                p.mutex.lock();
                defer p.mutex.unlock();
                const s = p.slots[i] orelse continue;
                p.slots[i] = null;
                break :blk s;
            };
            p.end(port);
        }
    }
};
