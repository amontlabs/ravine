//! The helper's control socket served to every connection at once: the engine's commands, the
//! monitors that wait for what the helper sends unasked, and `ravine proxy`'s `connect`.
//!
//! Each connection is served by `control.Session` on a thread of its own, at most `conns_max` at
//! once; one past that is closed as soon as it is taken. A connection becomes a monitor once the
//! answer to its `ping` is sent: every event the helper sends unasked (`link_requested`,
//! `port_finished`) then goes to each monitor, never waiting on one that does not read. One that
//! sent `numbered` before is told what the helper says once with its number (`tellOnce`). A reply
//! and an event to one connection are written under its own lock, so neither cuts the other.
//! Reads wait as long as the peer stays: a monitor sends nothing between events. `stop` ends every
//! connection and returns once each thread has.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");

const c = std.c;
const sys = io.sys;
const control = daemon.control;
const json = daemon.control_json;

pub const Fd = sys.Fd;

/// Connections served at once.
pub const conns_max = 16;
/// How long one write to a monitor may wait before the monitor is ended.
pub const monitor_send_ms = 200;

/// What answers the commands of a connection.
pub const Target = struct {
    ctx: *anyopaque,
    /// Decides one command, `connect` aside; `conn` is the connection it came on.
    command_fn: *const fn (ctx: *anyopaque, conn: *Conn, cmd: *const control.Command) control.Reply,
    /// A new connection to `port` of the computer; null refuses.
    connect_fn: *const fn (ctx: *anyopaque, port: u16) ?Fd,
    /// The write end of the engine's lifeline, handed over once; null refuses.
    lifeline_fn: ?*const fn (ctx: *anyopaque) ?Fd = null,
};

pub const Conn = struct {
    server: *Server,
    fd: Fd,
    /// The answer to its `ping` was sent: it gets every event sent unasked.
    monitor: std.atomic.Value(bool) = .init(false),
    /// It sent `numbered`: it says `taken` of each event that has a number.
    numbered: std.atomic.Value(bool) = .init(false),
    /// Held across every write to `fd`: the session's replies and the server's events.
    write_mutex: sys.Mutex = .{},
    /// The session's thread has returned: the connection can be joined and freed.
    done: std.atomic.Value(bool) = .init(false),
    end: control.End = .failed,
    thread: std.Thread = undefined,
    session: control.Session = .{},
    /// A preview's key, for the reply that says it: a close of the preview by another connection
    /// may free the preview's own copy before the reply is written.
    preview_key: [64]u8 = @splat(0),

    fn handler(conn: *Conn) control.Handler {
        return .{
            .ctx = conn,
            .command_fn = command,
            .connect_fn = connect,
            .lifeline_fn = if (conn.server.target.lifeline_fn != null) lifeline else null,
            .replied_fn = replied,
        };
    }

    fn lifeline(ctx: *anyopaque) ?Fd {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        const t = conn.server.target;
        const f = t.lifeline_fn orelse return null;
        return f(t.ctx);
    }

    /// A `ping` answered: from now on the connection gets every event, each after that answer.
    fn replied(ctx: *anyopaque, cmd: *const control.Command) void {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        switch (cmd.*) {
            .ping => {
                // A write to a monitor waits at most this long. macOS lets a send to a Unix
                // socket whose peer stopped reading wait in spite of MSG_DONTWAIT: the bound is
                // what keeps an event from holding up the server.
                const ms = conn.server.monitor_send_ms;
                const tv: c.timeval = .{ .sec = @intCast(ms / 1000), .usec = @intCast((ms % 1000) * 1000) };
                _ = c.setsockopt(conn.fd, c.SOL.SOCKET, c.SO.SNDTIMEO, &tv, @sizeOf(c.timeval));
                conn.monitor.store(true, .release);
            },
            .numbered => conn.numbered.store(true, .release),
            // The reply is written out by now.
            .open_keyed_preview => std.crypto.secureZero(u8, &conn.preview_key),
            else => {},
        }
    }

    fn command(ctx: *anyopaque, cmd: *const control.Command) control.Reply {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        const t = conn.server.target;
        return t.command_fn(t.ctx, conn, cmd);
    }

    fn connect(ctx: *anyopaque, port: u16) ?Fd {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        const t = conn.server.target;
        return t.connect_fn(t.ctx, port);
    }

    fn run(conn: *Conn) void {
        conn.end = conn.session.serve(conn.fd, conn.server.uid, 0, conn.handler());
        conn.done.store(true, .release);
        conn.server.wake.signal();
    }
};

pub const StartError = error{ NoWake, ThreadFailed };

/// How long a loop waits after a connection it could not take, before it tries again.
pub const accept_pause_ms = 50;

/// Waits after a connection that could not be taken, or until `wake` is signalled. With no
/// descriptor left Linux keeps the connection waiting and its socket readable: a loop that did not
/// wait would take a whole core until one is freed.
fn pauseAccept(wake: *const sys.Wake) void {
    _ = io.socket.pollReadable(wake.read_fd, accept_pause_ms) catch sys.sleepMs(accept_pause_ms);
}

pub const Server = struct {
    gpa: std.mem.Allocator,
    listener: control.Listener,
    target: Target,
    uid: sys.Uid,
    wake: sys.Wake = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Guards `slots` and every write of an event.
    mutex: sys.Mutex = .{},
    slots: [conns_max]?*Conn = @splat(null),
    thread: ?std.Thread = null,
    /// Connections closed at once for want of a slot or of memory.
    turned_away: u64 = 0,
    /// Turns in which a connection waited and could not be taken.
    accept_failures: std.atomic.Value(u32) = .init(0),
    /// How long one write to a monitor may wait before the monitor is ended.
    monitor_send_ms: u32 = monitor_send_ms,
    /// Extra time `push` waits for a monitor's write lock beyond `monitor_send_ms`.
    monitor_lock_grace_ms: u32 = 100,

    /// Serves `listener`, which it owns from here, until `stop`; closed when it fails.
    pub fn start(s: *Server) StartError!void {
        errdefer s.listener.close();
        s.wake = sys.Wake.init() catch return error.NoWake;
        s.thread = std.Thread.spawn(.{}, loop, .{s}) catch {
            s.wake.deinit();
            return error.ThreadFailed;
        };
    }

    /// Stops taking connections, ends every one served, waits for their threads, and closes the
    /// listener, which removes its socket file.
    pub fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        s.wake.signal();
        if (s.thread) |t| t.join();
        s.thread = null;
        // Every connection leaves the slots under the lock, so no event is written to one being
        // freed; each is then ended and joined outside it, since a session may wait for it.
        var ending: [conns_max]?*Conn = @splat(null);
        s.mutex.lock();
        for (&s.slots, &ending) |*slot, *e| {
            const conn = slot.* orelse continue;
            _ = c.shutdown(conn.fd, 2);
            e.* = conn;
            slot.* = null;
        }
        s.mutex.unlock();
        for (ending) |e| {
            const conn = e orelse continue;
            s.free(conn);
        }
        s.listener.close();
        s.wake.deinit();
    }

    /// Sends `r` to every monitor. One that cannot take it now is ended rather than waited on.
    pub fn push(s: *Server, r: control.Reply) void {
        _ = s.send(.any, r);
    }

    /// Sends `r` as `push` does: with its number `n` to the monitors that say `taken` of it, and
    /// without one to those that do not know of numbers.
    pub fn tellOnce(s: *Server, r: control.Reply, n: u64) Told {
        return .{ .plain = s.send(.plain, r), .numbered = s.send(.numbered, r.numbered(n)) };
    }

    /// How many monitors of each kind a line was written to, whole.
    pub const Told = struct { plain: usize = 0, numbered: usize = 0 };

    const Monitors = enum { any, plain, numbered };

    /// Sends `r` to the monitors `to` names, and returns how many took all of it.
    fn send(s: *Server, to: Monitors, r: control.Reply) usize {
        var took: usize = 0;
        var buf: [control.frame_max]u8 = undefined;
        const line = json.writeLine(&buf, r) catch |err| switch (err) {
            // An event the helper makes always fits a frame and is plain text.
            error.TooLong, error.BadText => return 0,
        };
        s.mutex.lock();
        defer s.mutex.unlock();
        for (s.slots) |slot| {
            const conn = slot orelse continue;
            if (!conn.monitor.load(.acquire) or conn.done.load(.acquire)) continue;
            switch (to) {
                .any => {},
                .plain => if (conn.numbered.load(.acquire)) continue,
                .numbered => if (!conn.numbered.load(.acquire)) continue,
            }
            // A reply being written to the monitor is waited for, briefly: it is bounded by the
            // monitor's own send time. One that does not end in that time, or a monitor that does
            // not read, is ended rather than waited on: no event ever holds up the server.
            if (!lockWithin(&conn.write_mutex, s.monitor_send_ms +| s.monitor_lock_grace_ms)) {
                _ = c.shutdown(conn.fd, 2);
                continue;
            }
            defer conn.write_mutex.unlock();
            if (sendNow(conn.fd, line)) took += 1 else _ = c.shutdown(conn.fd, 2);
        }
        return took;
    }

    /// How many connections are served now.
    pub fn served(s: *Server) usize {
        s.mutex.lock();
        defer s.mutex.unlock();
        var n: usize = 0;
        for (s.slots) |slot| n += @intFromBool(slot != null);
        return n;
    }

    fn loop(s: *Server) void {
        var fds = [_]io.socket.PollFd{
            .{ .fd = s.listener.fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = s.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (!s.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, -1) catch |err| switch (err) {
                // A poll that fails would fail again at once: the loop waits a turn instead.
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (fds[1].revents != 0) s.wake.drain();
            s.reap();
            if (ready == 0 or fds[0].revents == 0) continue;
            while (true) {
                const next = s.listener.accept() catch |err| switch (err) {
                    error.TooManyOpen, error.AcceptFailed => {
                        _ = s.accept_failures.fetchAdd(1, .monotonic);
                        pauseAccept(&s.wake);
                        break;
                    },
                };
                s.take(next orelse break);
            }
        }
    }

    /// Serves `fd` on a thread of its own, or closes it when no slot or no memory is left.
    fn take(s: *Server, fd: Fd) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        const at = for (s.slots, 0..) |slot, i| {
            if (slot == null) break i;
        } else {
            s.turned_away += 1;
            sys.close(fd);
            return;
        };
        const conn = s.gpa.create(Conn) catch {
            s.turned_away += 1;
            sys.close(fd);
            return;
        };
        conn.* = .{ .server = s, .fd = fd };
        conn.session.write_lock = &conn.write_mutex;
        conn.thread = std.Thread.spawn(.{}, Conn.run, .{conn}) catch {
            s.gpa.destroy(conn);
            s.turned_away += 1;
            sys.close(fd);
            return;
        };
        s.slots[at] = conn;
    }

    /// Joins and frees every connection whose session ended.
    fn reap(s: *Server) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        for (&s.slots) |*slot| {
            const conn = slot.* orelse continue;
            if (!conn.done.load(.acquire)) continue;
            s.free(conn);
            slot.* = null;
        }
    }

    fn free(s: *Server, conn: *Conn) void {
        conn.thread.join();
        sys.close(conn.fd);
        s.gpa.destroy(conn);
    }
};

/// Takes `m` within `ms`; false when another thread held it all that time.
fn lockWithin(m: *sys.Mutex, ms: u32) bool {
    var waited: u32 = 0;
    while (!m.tryLock()) {
        if (waited >= ms) return false;
        sys.sleepMs(1);
        waited += 1;
    }
    return true;
}

/// Writes `bytes` whole without waiting; false when the peer cannot take them now, all of
/// them, or left. A line cut short is never finished: the caller ends the connection.
fn sendNow(fd: Fd, bytes: []const u8) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = c.send(fd, bytes[done..].ptr, bytes.len - done, c.MSG.DONTWAIT | nosignal);
        if (n > 0) {
            done += @intCast(n);
            continue;
        }
        switch (c.errno(n)) {
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

const nosignal: u32 = switch (@import("builtin").os.tag) {
    .linux => std.os.linux.MSG.NOSIGNAL,
    else => 0,
};

pub const Waited = enum { ready, stopping, timed_out };

/// Waits until `fd` is ready for `events`, `stopping` is set (its `wake` signalled), or the
/// awake time reaches `until_ns`. A clock or a wait that fails is a time run out.
pub fn waitReady(fd: Fd, events: i16, wake: *sys.Wake, stopping: *const std.atomic.Value(bool), until_ns: u64) Waited {
    while (true) {
        if (stopping.load(.acquire)) return .stopping;
        const now = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => return .timed_out,
        };
        if (now >= until_ns) return .timed_out;
        const ms: i32 = @intCast(@min((until_ns - now) / std.time.ns_per_ms + 1, std.math.maxInt(i32)));
        var fds = [_]io.socket.PollFd{
            .{ .fd = fd, .events = events, .revents = 0 },
            .{ .fd = wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        _ = io.socket.pollMany(&fds, ms) catch |err| switch (err) {
            error.PollFailed => return .timed_out,
        };
        // A stop comes first, even when the socket is ready too. The wake is drained here;
        // `stopping`, set before it was signalled, says why.
        if (fds[1].revents != 0) wake.drain();
        if (stopping.load(.acquire)) return .stopping;
        if (fds[0].revents != 0) return .ready;
    }
}

/// Sends `payload` on `fd`, ends its writing side, and waits for the reader to close its end, all
/// within `timeout_ms`; a stop ends the wait. True once the whole payload was sent and the writing
/// side ended.
pub fn sendAndWaitClose(fd: Fd, payload: []const u8, timeout_ms: u32, wake: *sys.Wake, stopping: *const std.atomic.Value(bool)) bool {
    // macOS gives an accepted socket the listener's O_NONBLOCK and Linux does not.
    io.socket.setNonBlocking(fd) catch |err| switch (err) {
        error.NonBlockingFailed => return false,
    };
    const began = sys.tryAwakeNs() catch |err| switch (err) {
        error.ClockFailed => return false,
    };
    const until = began + @as(u64, timeout_ms) * std.time.ns_per_ms;
    var done: usize = 0;
    while (done < payload.len) {
        const n = io.socket.sendSome(fd, payload[done..]) catch |err| switch (err) {
            error.SendFailed => return false,
        };
        done += n;
        if (done == payload.len) break;
        switch (waitReady(fd, io.socket.poll_out, wake, stopping, until)) {
            .ready => {},
            .stopping, .timed_out => return false,
        }
    }
    // Only the writing side ends here. On macOS a full close shows libkrun a hang-up on its write
    // filter at once, and it drops the guest's connection before the guest has read the text; a
    // shutdown of the writing side shows the guest the end of the text instead.
    if (c.shutdown(fd, c.SHUT.WR) != 0) return false;
    // The guest has nothing to send: a byte it sends anyway is dropped and ends the wait, so a
    // guest that writes cannot keep this thread busy.
    var discard: [64]u8 = undefined;
    while (true) {
        switch (waitReady(fd, io.socket.poll_in, wake, stopping, until)) {
            .ready => {},
            .stopping, .timed_out => break,
        }
        const n = io.socket.recvSome(fd, &discard) catch break;
        if (n != null) break;
    }
    return true;
}

/// Serves the connections of one Unix socket in turn, on a thread of its own. `serve_fn` bounds its
/// own time and ends early on a stop, so no peer holds the next one, nor the stop, for long.
pub const UnixSocketWorker = struct {
    listener: control.Listener,
    wake: sys.Wake = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Turns in which a connection waited and could not be taken.
    accept_failures: std.atomic.Value(u32) = .init(0),

    pub const ServeFn = *const fn (ctx: *anyopaque, fd: Fd, wake: *sys.Wake, stopping: *const std.atomic.Value(bool)) void;

    /// Serves `listener`, which it owns from here, until `stop`; closed when it fails.
    pub fn start(w: *UnixSocketWorker, ctx: *anyopaque, serve_fn: ServeFn) StartError!void {
        errdefer w.listener.close();
        w.wake = sys.Wake.init() catch return error.NoWake;
        w.thread = std.Thread.spawn(.{}, loop, .{ w, ctx, serve_fn }) catch {
            w.wake.deinit();
            return error.ThreadFailed;
        };
    }

    pub fn stop(w: *UnixSocketWorker) void {
        w.stopping.store(true, .release);
        w.wake.signal();
        if (w.thread) |t| t.join();
        w.thread = null;
        w.listener.close();
        w.wake.deinit();
    }

    fn loop(w: *UnixSocketWorker, ctx: *anyopaque, serve_fn: ServeFn) void {
        var fds = [_]io.socket.PollFd{
            .{ .fd = w.listener.fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = w.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (!w.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, -1) catch |err| switch (err) {
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (fds[1].revents != 0) w.wake.drain();
            if (ready == 0 or fds[0].revents == 0) continue;
            // A stop is heard between two connections: no flood of them holds it up.
            while (!w.stopping.load(.acquire)) {
                const next = w.listener.accept() catch |err| switch (err) {
                    error.TooManyOpen, error.AcceptFailed => {
                        _ = w.accept_failures.fetchAdd(1, .monotonic);
                        pauseAccept(&w.wake);
                        break;
                    },
                };
                const fd = next orelse break;
                defer sys.close(fd);
                serve_fn(ctx, fd, &w.wake, &w.stopping);
            }
        }
    }
};
