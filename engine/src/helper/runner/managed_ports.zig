//! A managed computer's ports reached from the Mac (`ports-reached-from-your-mac`).
//!
//! - **Listeners.** The guest's port agent (`ravine-ports`) answers on its vsock port
//!   `agent_port`, which libkrun connects to `{data}/h/<hex16>-port`. Every `probe_interval_ms`,
//!   while the computer is not paused, the helper writes `SILP` and reads the listeners back:
//!   their count in two bytes, then each as its port in two bytes and one byte that is 1 when it
//!   listens on loopback only. A set that differs from the last is pushed to the monitors as
//!   `listeners`, and the last set is pushed again to each monitor that connects. It is a report:
//!   the helper opens nothing because of it.
//! - **Forwards.** `open_forward` binds the Mac's loopback (127.0.0.1, and ::1 when it can) at
//!   the host port the engine gave, and each connection taken there is bridged to the guest port:
//!   the helper writes `SILT` and the port in two bytes on a new connection to the `ports` socket, reads
//!   one byte (0 connected, 1 refused), then passes bytes both ways until both sides end. The
//!   agent connects the guest's loopback first, so a program that listens only on 127.0.0.1 or ::1
//!   is reached as one that listens on every address. A client's HTTP is held to `Guard`, every
//!   request of it: a forward answers only its own name, from pages of its own computer
//!   (`Forward.serveGuarded`).
//! - **Preview.** `open_keyed_preview` binds a loopback proxy for the computer's isolated preview
//!   browser. A `CONNECT` to `<port>.c<computer>.localhost`, which is how WebKit asks for every
//!   page, is served as a connection to the forward open on that guest port, at that forward's
//!   Mac port and held to its `Guard`; a request that names such an address by its whole URL is
//!   held to the same guard. A `CONNECT` to any other host goes through the computer's boundary
//!   (`Boundary.connect_fn`), decided, held and recorded as the computer's own traffic; a plain
//!   request to any other host is refused and recorded.
//! - **The preview's key.** Any program of the Mac can find the proxy's port. A keyed preview
//!   serves only who gives the key of this opening (`carriesKey`), checked before anything is
//!   recorded, dialled or handed to the boundary: anyone else is answered `407`, and nothing else
//!   happens. The key is made when the proxy binds and ends with it, and no byte of it goes on to
//!   the guest. `open_preview` binds one with no key, which serves whoever asks: it is what an
//!   engine that does not know of keys asks for. A forward asks for none: it is for any browser of
//!   the Mac.
//! - **Pause.** While the computer is paused, every bridge is ended and every new connection is
//!   closed as soon as it is taken; the bound ports stay, so the addresses stay the computer's.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const boundary_mod = @import("boundary");
const http = @import("signin").listener;
const serve = @import("serve.zig");

const c = std.c;
const sys = io.sys;
const control = daemon.control;

pub const Fd = sys.Fd;

/// The vsock port of the guest's port agent.
pub const agent_port: u32 = 2205;
/// Forwards and previews open at once in one helper.
pub const forwards_max = 16;
/// Connections passed at once through one forward or preview.
pub const bridges_max = 32;
/// The most listeners one answer of the agent holds.
pub const listeners_max = 64;
/// How often the agent is asked for its listeners.
pub const probe_interval_ms = 1000;
/// What one ask of the agent, or the agent's answer to a bridge, may take.
const agent_timeout_ms = 3000;
/// The longest head of a request the preview proxy reads before it decides.
const head_max = 16 * 1024;
/// The longest head of a request a forward reads before it decides: a browser sends a URL of
/// up to 64 KiB and more, and the head's `Origin` comes after it. A longer head is refused.
pub const forward_head_max = 128 * 1024;
/// What a client has to send its whole head, from its connection.
const head_timeout_ms = 10_000;
/// The most a forward holds of what its guest says before its client's first bytes are decided.
const held_max = 4096;
/// How long a client that has said nothing has before what the guest said first reaches it, when
/// that is no HTTP reply: a program that waits for the server's greeting (SSH, SMTP) gets it,
/// and a browser that opened its connection ahead and asks soon after never sees it.
const greeting_grace_ms = 250;
/// What a write to one side of a bridge may wait for the other side to read.
const send_timeout_ms = 30_000;
/// How long a bridge one side of which ended waits for the other: a guest that never ends its
/// reply once the Mac's client left never holds a slot for ever. A bridge whose two sides are
/// open (a quiet WebSocket) waits as long as they are.
const half_open_ms = 300_000;
/// What a preview's plain request waits for the guest's reply head: a dev server may compile
/// first.
const reply_head_ms = 300_000;
/// Maximum `1xx` interim response heads accepted for a single HTTP exchange.
const interim_heads_max: u8 = 8;
/// How long `handshakeWebSocket` still waits for the guest's reply once the client ended its
/// writing (which on TCP looks identical to `close()` until something is written back): short
/// enough to reclaim a closed client's bridge promptly, long enough for a half-closed client
/// awaiting a `200`/`502` reply.
const ws_mac_ended_grace_ms = 250;
const chunk = 64 * 1024;

const is_darwin = sys.is_darwin;
/// What a poll is asked for to hear that a peer ended its writing while bytes of it are unread:
/// macOS says it as a hang-up, and Linux as `POLLRDHUP`, which Zig's `std` does not name.
const poll_ended: i16 = if (is_darwin) c.POLL.HUP else 0x2000;
/// How often it is asked again: macOS says it at the start of a poll, and not to one that waits
/// already when bytes are unread.
const watch_ms = 100;
const nonblock_flag: c_int = if (is_darwin) 0x0004 else 0o4000;
const so_rcvlowat: c_int = if (is_darwin) 0x1004 else 18;

pub const Kind = enum { forward, preview };

/// What a keyed preview asks for: 32 random bytes in lowercase hex, the password of `key_user`.
pub const Key = [64]u8;
const key_user = "ravine";

/// One listener, as the agent reports it.
pub const Listener = struct { port: u16, loopback_only: bool };

/// The longest text of a listener set: `65535/loopback ` for each.
pub const listeners_text_max = listeners_max * 15;

/// Writes `set` as the text a `listeners` push carries: each listener's port, followed by
/// `/loopback` when it listens on loopback only, separated by single spaces.
pub fn listenersText(buf: *[listeners_text_max]u8, set: []const Listener) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (set, 0..) |l, i| {
        if (i > 0) w.writeByte(' ') catch break;
        w.print("{d}{s}", .{ l.port, if (l.loopback_only) "/loopback" else "" }) catch break;
    }
    return w.buffered();
}

/// Reads the agent's answer to `SILP` into `out`. An answer that does not read is refused whole.
pub fn parseListing(bytes: []const u8, out: *[listeners_max]Listener) error{Malformed}![]const Listener {
    if (bytes.len < 2) return error.Malformed;
    const n = std.mem.readInt(u16, bytes[0..2], .big);
    if (n > listeners_max or bytes.len != 2 + 3 * @as(usize, n)) return error.Malformed;
    var prev: u32 = 0;
    for (0..n) |i| {
        const at = 2 + 3 * i;
        const port = std.mem.readInt(u16, bytes[at..][0..2], .big);
        const flag = bytes[at + 2];
        // Sorted, distinct, 1024 and up, and a flag that is 0 or 1: anything else is not the
        // agent's answer.
        if (port < 1024 or port <= prev or flag > 1) return error.Malformed;
        prev = port;
        out[i] = .{ .port = port, .loopback_only = flag == 1 };
    }
    return out[0..n];
}

/// How the preview proxy hands a connection to the computer's boundary, and records one it
/// refuses. Both may be absent in a helper with no boundary: then every other host is refused.
pub const Boundary = struct {
    ctx: *anyopaque,
    /// Takes `fd`, whose `CONNECT` head is still unread and whose reads and writes never wait, and
    /// serves it as the computer's own connection; returns once it ended. `cancel` becomes readable when the preview closes or
    /// the computer pauses, and stays so.
    connect_fn: *const fn (ctx: *anyopaque, fd: Fd, cancel: Fd) void,
    /// Records a request the preview proxy refused: its host and why.
    refuse_fn: *const fn (ctx: *anyopaque, host: []const u8, why: []const u8) void,
};

/// The forwards, the preview and the listeners of one computer.
pub const Ports = struct {
    gpa: std.mem.Allocator,
    server: *serve.Server,
    computer: u64,
    agent_buf: sys.PathBuf = @splat(0),
    agent_len: usize = 0,
    boundary: ?Boundary = null,
    mutex: sys.Mutex = .{},
    slots: [forwards_max]?*Forward = @splat(null),
    /// `closeAll` began: nothing opens any more.
    closed: bool = false,
    /// Every id this helper closed or refused: it never binds one of them again. A close can be
    /// read before the open it undoes, and the engine never gives an id twice, so the memory is
    /// exact and lives as long as the process (`Tombstone` in the protocol model).
    ended: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// An id closed or refused could not be remembered, memory having run out: any id might be
    /// one of them, so nothing opens any more.
    forgot: bool = false,
    paused: std.atomic.Value(bool) = .init(false),

    // The prober.
    probe_wake: sys.Wake = undefined,
    probe_stopping: std.atomic.Value(bool) = .init(false),
    probe_thread: ?std.Thread = null,
    /// The last set read from the agent, pushed again to a monitor that connects.
    last: [listeners_max]Listener = undefined,
    last_len: usize = 0,
    /// Whether a set was read at all since the computer started.
    seen: bool = false,
    /// What a client has to send its whole head, from its connection.
    head_timeout_ms: u32 = head_timeout_ms,
    /// How long a client that has said nothing has before a non-HTTP guest greeting passes.
    greeting_grace_ms: u32 = greeting_grace_ms,

    pub fn init(p: *Ports, gpa: std.mem.Allocator, server: *serve.Server, agent: []const u8, computer: u64) error{NameTooLong}!void {
        p.* = .{ .gpa = gpa, .server = server, .computer = computer };
        const path = try sys.pathZ(&p.agent_buf, "{s}", .{agent});
        p.agent_len = path.len;
    }

    pub fn agentPath(p: *const Ports) []const u8 {
        return p.agent_buf[0..p.agent_len];
    }

    pub const OpenError = error{ BadPort, InUse, Full, BindFailed, OutOfMemory, ThreadFailed, NoRandomness, Closed };

    /// Opens forward or preview `id` at Mac port `host_port`, a preview with no key. Opening again
    /// the same id with the same ports is done already. An id closed or refused before is refused,
    /// and so is every id refused now, from then on.
    pub fn open(p: *Ports, id: u64, kind: Kind, guest_port: u16, host_port: u16) OpenError!void {
        return p.openOnce(id, kind, guest_port, host_port, null);
    }

    /// Opens preview `id` as `open` does, for who gives the key it returns: a new one for each
    /// opening, and the same one while that opening lasts. A preview open with no key is not this
    /// one, nor is a keyed one what `open` asks for.
    pub fn openKeyedPreview(p: *Ports, id: u64, host_port: u16) OpenError!Key {
        var key = makeKey() catch |err| {
            p.refuse(id);
            return err;
        };
        try p.openOnce(id, .preview, 0, host_port, &key);
        return key;
    }

    fn openOnce(p: *Ports, id: u64, kind: Kind, guest_port: u16, host_port: u16, key: ?*Key) OpenError!void {
        p.mutex.lock();
        defer p.mutex.unlock();
        if (p.closed or p.forgot) return error.Closed;
        if (p.ended.contains(id)) return error.Closed;
        p.openLocked(id, kind, guest_port, host_port, key) catch |err| {
            p.remember(id);
            return err;
        };
    }

    /// Remembers `id` as closed or refused; should memory run out, nothing opens from then on.
    /// Called with `mutex` held.
    fn remember(p: *Ports, id: u64) void {
        if (p.closed) return;
        p.ended.put(p.gpa, id, {}) catch |err| switch (err) {
            error.OutOfMemory => p.forgot = true,
        };
    }

    /// Binds `id`, or finds it bound as it is asked for. A keyed preview is bound with `key`, or
    /// `key` becomes the one it is bound with.
    fn openLocked(p: *Ports, id: u64, kind: Kind, guest_port: u16, host_port: u16, key: ?*Key) OpenError!void {
        if (host_port == 0) return error.BadPort;
        switch (kind) {
            .forward => if (guest_port == 0) return error.BadPort,
            .preview => if (guest_port != 0) return error.BadPort,
        }
        var free: ?usize = null;
        for (p.slots, 0..) |slot, i| {
            const s = slot orelse {
                if (free == null) free = i;
                continue;
            };
            if (s.id == id) {
                if (s.kind != kind or s.guest_port != guest_port or s.host_port != host_port) return error.InUse;
                const asked = key orelse return if (s.key == null) {} else error.InUse;
                asked.* = s.key orelse return error.InUse;
                return;
            }
            if (s.host_port == host_port) return error.InUse;
            // One forward per guest port, and one preview.
            switch (kind) {
                .forward => switch (s.kind) {
                    .forward => if (s.guest_port == guest_port) return error.InUse,
                    .preview => {},
                },
                .preview => switch (s.kind) {
                    .preview => return error.InUse,
                    .forward => {},
                },
            }
        }
        const at = free orelse return error.Full;
        const f = try p.gpa.create(Forward);
        errdefer p.gpa.destroy(f);
        f.* = .{ .ports = p, .id = id, .kind = kind, .guest_port = guest_port, .host_port = host_port, .key = if (key) |k| k.* else null };
        // A program of the Mac that listens on every address at this port would lose its
        // loopback clients to the guest: the port is refused.
        // A probe that fails for another reason refuses the open too: it could not tell.
        wildcardFree(host_port) catch return error.BindFailed;
        f.listen4 = bindLoopback(false, host_port) catch return error.BindFailed;
        errdefer sys.close(f.listen4);
        // ::1 too: macOS answers a `.localhost` name with ::1 first, so a browser would reach
        // whatever else holds [::1] at this port. Another program holding it, or any failure
        // but a Mac with no IPv6 loopback, refuses the open: both addresses or neither.
        f.listen6 = bindLoopback(true, host_port) catch |err| switch (err) {
            error.NoIpv6 => null,
            error.InUse, error.BindFailed => return error.BindFailed,
        };
        errdefer if (f.listen6) |fd| sys.close(fd);
        f.wake = sys.Wake.init() catch return error.ThreadFailed;
        errdefer f.wake.deinit();
        f.thread = std.Thread.spawn(.{}, Forward.acceptLoop, .{f}) catch return error.ThreadFailed;
        p.slots[at] = f;
    }

    fn makeKey() error{NoRandomness}!Key {
        var bytes: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &bytes);
        sys.randomBytes(&bytes) catch return error.NoRandomness;
        return std.fmt.bytesToHex(bytes, .lower);
    }

    /// Refuses `id` without looking at it: it is never bound from then on.
    pub fn refuse(p: *Ports, id: u64) void {
        p.mutex.lock();
        defer p.mutex.unlock();
        p.remember(id);
    }

    /// Closes forward or preview `id`: its ports and every connection through it close. One not
    /// open is closed already.
    pub fn close(p: *Ports, id: u64) void {
        const f = blk: {
            p.mutex.lock();
            defer p.mutex.unlock();
            // Should memory run out, nothing opens from then on: an open of this id read after
            // this close would otherwise bind it, as one never closed.
            p.remember(id);
            for (&p.slots) |*slot| {
                const s = slot.* orelse continue;
                if (s.id != id) continue;
                slot.* = null;
                break :blk s;
            }
            return;
        };
        const closed_port: ?u16 = switch (f.kind) {
            .forward => f.guest_port,
            .preview => null,
        };
        f.end();
        p.gpa.destroy(f);
        // The preview's connections to the port end with it: the preview reaches only ports
        // that are open.
        const port = closed_port orelse return;
        p.mutex.lock();
        defer p.mutex.unlock();
        for (p.slots) |slot| {
            const s = slot orelse continue;
            switch (s.kind) {
                .preview => s.endBridgesTo(port),
                .forward => {},
            }
        }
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

    /// The host port of forward `id`, when it is open.
    pub fn hostPortOf(p: *Ports, id: u64) ?u16 {
        p.mutex.lock();
        defer p.mutex.unlock();
        for (p.slots) |slot| {
            const s = slot orelse continue;
            if (s.id == id) return s.host_port;
        }
        return null;
    }

    /// The guest and host ports of the computer's open forwards, at most `forwards_max`.
    fn forwardPairs(p: *Ports, out: *[forwards_max]PortPair) []const PortPair {
        p.mutex.lock();
        defer p.mutex.unlock();
        var n: usize = 0;
        for (p.slots) |slot| {
            const s = slot orelse continue;
            switch (s.kind) {
                .forward => {
                    out[n] = .{ .guest_port = s.guest_port, .host_port = s.host_port };
                    n += 1;
                },
                .preview => {},
            }
        }
        return out[0..n];
    }

    /// The computer paused or went on: while it is paused every bridge ends and every new
    /// connection is closed when taken.
    pub fn setPaused(p: *Ports, paused: bool) void {
        p.paused.store(paused, .release);
        p.mutex.lock();
        defer p.mutex.unlock();
        for (p.slots) |slot| {
            const s = slot orelse continue;
            if (paused) s.endBridges();
        }
    }

    /// Closes every forward and the preview, stops the prober, and refuses every open from now on.
    pub fn closeAll(p: *Ports) void {
        p.stopProbe();
        p.mutex.lock();
        p.closed = true;
        p.mutex.unlock();
        for (0..forwards_max) |i| {
            const f = blk: {
                p.mutex.lock();
                defer p.mutex.unlock();
                const s = p.slots[i] orelse continue;
                p.slots[i] = null;
                break :blk s;
            };
            f.end();
            p.gpa.destroy(f);
        }
        p.mutex.lock();
        p.ended.deinit(p.gpa);
        p.mutex.unlock();
    }

    // --- Listeners.

    fn sameListeners(a: []const Listener, b: []const Listener) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (x.port != y.port or x.loopback_only != y.loopback_only) return false;
        return true;
    }

    pub fn startProbe(p: *Ports) error{ NoWake, ThreadFailed }!void {
        p.probe_wake = sys.Wake.init() catch return error.NoWake;
        p.probe_thread = std.Thread.spawn(.{}, probeLoop, .{p}) catch {
            p.probe_wake.deinit();
            return error.ThreadFailed;
        };
    }

    fn stopProbe(p: *Ports) void {
        const t = p.probe_thread orelse return;
        p.probe_stopping.store(true, .release);
        p.probe_wake.signal();
        t.join();
        p.probe_thread = null;
        p.probe_wake.deinit();
    }

    fn probeLoop(p: *Ports) void {
        while (!p.probe_stopping.load(.acquire)) {
            if (!p.paused.load(.acquire)) p.probeOnce();
            _ = io.socket.pollReadable(p.probe_wake.read_fd, probe_interval_ms) catch false;
            p.probe_wake.drain();
        }
    }

    fn probeOnce(p: *Ports) void {
        var out: [listeners_max]Listener = undefined;
        // An agent that does not answer, or answers what does not read, changes nothing: the
        // last set stays until one that reads.
        const set = p.askListeners(&out) catch return;
        p.mutex.lock();
        const same = p.seen and sameListeners(p.last[0..p.last_len], set);
        if (!same) {
            @memcpy(p.last[0..set.len], set);
            p.last_len = set.len;
            p.seen = true;
        }
        p.mutex.unlock();
        if (!same) p.pushLast();
    }

    fn askListeners(p: *Ports, out: *[listeners_max]Listener) error{Unreachable}![]const Listener {
        const fd = io.socket.connectTimeout(p.agentPath(), agent_timeout_ms) catch return error.Unreachable;
        defer sys.close(fd);
        io.socket.sendAll(fd, "SILP") catch return error.Unreachable;
        var buf: [2 + 3 * listeners_max + 1]u8 = undefined;
        var got: usize = 0;
        // An agent that answers a byte at a time never holds the prober past its time in all.
        const deadline = nowMs() + agent_timeout_ms;
        while (got < buf.len) {
            if (nowMs() >= deadline) return error.Unreachable;
            const n = io.socket.recvSome(fd, buf[got..]) catch return error.Unreachable;
            const read = n orelse return error.Unreachable;
            if (read == 0) break;
            got += read;
        }
        return parseListing(buf[0..got], out) catch error.Unreachable;
    }

    /// Pushes the last set read to every monitor; nothing before the first set was read.
    pub fn pushLast(p: *Ports) void {
        var buf: [listeners_text_max]u8 = undefined;
        const text = blk: {
            p.mutex.lock();
            defer p.mutex.unlock();
            if (!p.seen) return;
            break :blk listenersText(&buf, p.last[0..p.last_len]);
        };
        p.server.push(.{ .listeners = .{ .ports = text } });
    }

    // --- Bridges to the guest.

    /// A new connection to guest port `port`, through the agent; null when the agent cannot be
    /// reached or nothing listens there.
    fn dialGuest(p: *Ports, port: u16) ?Fd {
        const fd = io.socket.connectTimeout(p.agentPath(), agent_timeout_ms) catch return null;
        var head: [6]u8 = .{ 'S', 'I', 'L', 'T', 0, 0 };
        std.mem.writeInt(u16, head[4..6], port, .big);
        io.socket.sendAll(fd, &head) catch {
            sys.close(fd);
            return null;
        };
        var status: [1]u8 = undefined;
        const n = io.socket.recvFull(fd, &status) catch 0;
        if (n != 1 or status[0] != 0) {
            sys.close(fd);
            return null;
        }
        sendTimeout(fd);
        return fd;
    }
};

const Bridge = struct {
    used: bool = false,
    /// The guest port the bridge reaches, named before the guest is dialled.
    target: u16 = 0,
    /// The bridge was ended: its port closed, its forward closed or the computer paused. A guest
    /// connection dialled after that is closed unused.
    cut: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    mac: Fd = -1,
    guest: Fd = -1,
    /// Readable once the bridge was ended, for a connection the boundary serves: its socket is the
    /// boundary's. It is the connection's own, and stays readable: one that waits for nothing during
    /// a short pause finds it after.
    cancel: ?sys.Wake = null,
    thread: ?std.Thread = null,

    /// Shuts both sides, so the bridge's thread ends at once; under the forward's `mutex`.
    fn end(b: *Bridge) void {
        if (!b.used) return;
        b.cut = true;
        if (b.mac >= 0) _ = c.shutdown(b.mac, c.SHUT.RDWR);
        if (b.guest >= 0) _ = c.shutdown(b.guest, c.SHUT.RDWR);
        if (b.cancel) |*w| w.signal();
    }

    /// Closes what the bridge holds, its thread having ended, and frees its slot.
    fn free(b: *Bridge) void {
        closeIfOpen(&b.mac);
        closeIfOpen(&b.guest);
        if (b.cancel) |*w| w.deinit();
        b.* = .{};
    }
};

const Forward = struct {
    ports: *Ports,
    id: u64,
    kind: Kind,
    guest_port: u16,
    host_port: u16,
    /// What a request to a keyed preview must carry; null for a forward and a preview with no key.
    key: ?Key = null,
    listen4: Fd = -1,
    listen6: ?Fd = null,
    wake: sys.Wake = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    mutex: sys.Mutex = .{},
    bridges: [bridges_max]Bridge = @splat(.{}),

    fn acceptLoop(f: *Forward) void {
        var fds = [_]io.socket.PollFd{
            .{ .fd = f.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = f.listen4, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = f.listen6 orelse -1, .events = io.socket.poll_in, .revents = 0 },
        };
        const count: usize = if (f.listen6 != null) 3 else 2;
        while (!f.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(fds[0..count], -1) catch 0;
            // Drain wake BEFORE reaping so a bridge that sets `done = true` + `wake.signal()`
            // concurrently with `reap()` either is reaped now or leaves a wake byte for the next poll.
            if (ready > 0 and fds[0].revents != 0) f.wake.drain();
            f.reap();
            if (ready == 0) continue;
            for (fds[1..count]) |pfd| {
                if (pfd.revents == 0) continue;
                while (io.socket.acceptNext(pfd.fd) catch {
                    // Out of descriptors: wait before trying again rather than spin.
                    sys.sleepMs(100);
                    break;
                }) |conn| f.take(conn);
            }
        }
    }

    fn take(f: *Forward, conn: Fd) void {
        if (f.stopping.load(.acquire) or f.ports.paused.load(.acquire)) {
            sys.close(conn);
            return;
        }
        setBlocking(conn);
        f.mutex.lock();
        defer f.mutex.unlock();
        for (&f.bridges) |*b| {
            if (b.used) continue;
            b.* = .{ .used = true, .mac = conn };
            b.thread = std.Thread.spawn(.{}, run, .{ f, b }) catch {
                b.* = .{};
                sys.close(conn);
                return;
            };
            return;
        }
        // Every bridge is in use: the connection is refused.
        sys.close(conn);
    }

    fn run(f: *Forward, b: *Bridge) void {
        defer {
            b.done.store(true, .release);
            f.wake.signal();
        }
        switch (f.kind) {
            .forward => f.serveForward(b),
            .preview => f.servePreview(b),
        }
    }

    /// Names guest port `port` as `b`'s target before it is dialled, so a close of the port
    /// read while the dial is under way ends the bridge too; false when it was ended already.
    fn claim(f: *Forward, b: *Bridge, port: u16) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        if (b.cut) return false;
        b.target = port;
        return true;
    }

    /// Takes `guest`, dialled for `b`, unless the bridge was ended meanwhile: then it is closed.
    fn admit(f: *Forward, b: *Bridge, guest: Fd) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        if (b.cut or f.stopping.load(.acquire) or f.ports.paused.load(.acquire)) {
            sys.close(guest);
            return false;
        }
        b.guest = guest;
        return true;
    }

    /// A guest connection to `port` for `b`, claimed and admitted; null when it cannot be had.
    fn dialFor(f: *Forward, b: *Bridge, port: u16) ?Fd {
        if (!f.claim(b, port)) return null;
        const guest = f.ports.dialGuest(port) orelse return null;
        if (!f.admit(b, guest)) return null;
        return guest;
    }

    const ForwardAction = union(enum) {
        done,
        pump: Fd,
        /// The request's head reached the guest, and `up` holds the first bytes of its body.
        exchange,
        /// A validated WebSocket upgrade request reached the guest; its `101` reply must be
        /// verified before entering `pump`, or a non-`101` reply relayed once and closed.
        websocket: struct {
            guest: Fd,
            key: [24]u8,
        },
    };

    /// Serves `b` as a connection to this forward, which counts from here: a client that never
    /// speaks holds a bridge `head_timeout_ms` at most.
    fn serveForward(f: *Forward, b: *Bridge) void {
        const accepted = nowMs();
        const guest = f.dialFor(b, f.guest_port) orelse return;
        f.serveGuarded(b, guest, .{ .computer = f.ports.computer, .guest_port = f.guest_port, .host_port = f.host_port }, accepted, true, .{});
    }

    /// Serves `b`, dialled to `guest`, as a connection to the forward `guard` names: one its client
    /// made to that forward at `accepted`, or a preview's tunnel to it. The guest is dialled first,
    /// and nothing of the client's reaches the guest before its first bytes are decided
    /// (`classify`): when `allow_raw` is true (direct forwards), bytes that are not HTTP pass as
    /// they are; when `allow_raw` is false (preview `CONNECT` tunnels), non-HTTP bytes are refused
    /// with `400 Bad Request`. An HTTP head is read whole, within `forward_head_max` and
    /// `head_timeout_ms` from `accepted`, and held to `refusal`. A head that passes either asks
    /// for a WebSocket upgrade (`parseWebSocketUpgrade`), in which case the guest's `101` handshake
    /// is verified before entering `pump`, or is one request: it reaches the guest saying
    /// `Connection: close`, its reply is validated against `policy` and made to say
    /// `Connection: close`, and the connection ends. What the guest says before that is held as
    /// `Held` says.
    fn serveGuarded(f: *Forward, b: *Bridge, guest: Fd, guard: Guard, accepted: u64, allow_raw: bool, policy: ReplyPolicy) void {
        var up: Lane = undefined;
        switch (f.prepareForward(b, guest, guard, accepted, allow_raw, &up)) {
            .done => {},
            .pump => |to| pump(b.mac, to),
            .exchange => finishExchange(&up, f.ports.head_timeout_ms, policy),
            .websocket => |ws| finishWebSocket(b.mac, ws.guest, ws.key, &up, f.ports.head_timeout_ms, policy),
        }
    }

    /// The connection up to the end of its head. A function of its own, never inlined: its buffers
    /// leave the stack before the connection, which may last for days, goes on.
    noinline fn prepareForward(f: *Forward, b: *Bridge, guest: Fd, guard: Guard, accepted: u64, allow_raw: bool, up: *Lane) ForwardAction {
        const deadline = accepted + f.ports.head_timeout_ms;
        const release_at = accepted + f.ports.greeting_grace_ms;
        var head_buf: [forward_head_max]u8 = undefined;
        var got: usize = 0;
        var held: Held = .{};
        while (true) {
            const now = nowMs();
            if (allow_raw and now >= release_at) held.pass(b.mac) catch return .done;
            // A guest that ended, all it said passed on, ends the connection.
            if (held.ended and !held.reply and held.len == 0) {
                _ = c.shutdown(b.mac, c.SHUT.WR);
                return .done;
            }
            if (now >= deadline) {
                // A client that began a head is told; one that said nothing is only closed.
                if (got > 0) respond(b.mac, 0, "408 Request Timeout");
                return .done;
            }
            const until = if (allow_raw and held.len > 0 and !held.reply and now < release_at) release_at else deadline;
            var fds = [_]io.socket.PollFd{
                .{ .fd = b.mac, .events = io.socket.poll_in, .revents = 0 },
                .{ .fd = if (held.reading()) guest else -1, .events = io.socket.poll_in, .revents = 0 },
            };
            _ = io.socket.pollMany(&fds, @intCast(until - now)) catch return .done;
            if (fds[1].revents != 0) held.read(guest);
            if (fds[0].revents == 0) continue;
            // What comes after the head in one read is no more than a `Lane` holds.
            const rc = c.recv(b.mac, head_buf[got..].ptr, @min(head_buf.len - got, chunk), 0);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                else => {},
            };
            if (rc <= 0) {
                if (!allow_raw) return .done;
                // The client ended before it said anything that decides: what it said passes,
                // unless it was an unfinished HTTP head.
                switch (classify(head_buf[0..got])) {
                    .raw, .token => {},
                    .more, .head => return .done,
                }
                if (held.reply) return .done;
                held.flush(b.mac) catch return .done;
                sendAll(guest, head_buf[0..got]) catch return .done;
                if (rc < 0) return .done;
                _ = c.shutdown(guest, c.SHUT.WR);
                return .{ .pump = guest };
            }
            got += @intCast(rc);
            switch (classify(head_buf[0..got])) {
                .raw => {
                    if (!allow_raw) {
                        respond(b.mac, 0, "400 Bad Request");
                        return .done;
                    }
                    // A client that is not HTTP gets what the guest said first, unless that
                    // could be a reply: then the guest is not what it was taken for.
                    if (held.reply) return .done;
                    held.flush(b.mac) catch return .done;
                    sendAll(guest, head_buf[0..got]) catch return .done;
                    return .{ .pump = guest };
                },
                .token, .more => if (got == head_buf.len) {
                    respond(b.mac, 0, "431 Request Header Fields Too Large");
                    return .done;
                },
                .head => |len| return f.forwardRequest(b, guest, guard, head_buf[0..len], head_buf[len..got], held.spoke, up),
            }
        }
    }

    /// Holds one request head to the guard, sends it on, and tells `serveGuarded` how to finish.
    fn forwardRequest(f: *Forward, b: *Bridge, guest: Fd, guard: Guard, head: []const u8, early: []const u8, guest_spoke: bool, up: *Lane) ForwardAction {
        var pairs: [forwards_max]PortPair = undefined;
        if (refusal(head, guard, f.ports.forwardPairs(&pairs))) |status| {
            respond(b.mac, 0, status);
            return .done;
        }
        // An HTTP server never speaks first: a request to one that did is not passed.
        if (guest_spoke) {
            respond(b.mac, 0, "400 Bad Request");
            return .done;
        }
        // A valid RFC 6455 WebSocket upgrade request: send only its head and verify the guest's
        // 101 Switching Protocols + Sec-WebSocket-Accept before entering raw `pump`.
        if (parseWebSocketUpgrade(head)) |ws_key| {
            sendAll(guest, head) catch return .done;
            up.* = .{ .from = b.mac, .to = guest };
            up.put(early);
            return .{ .websocket = .{ .guest = guest, .key = ws_key } };
        }
        const length = bodyLengthOrRespond(b.mac, head) orelse return .done;
        sendClosingHead(guest, head) catch return .done;
        up.setBody(b.mac, guest, early, length);
        up.head_request = std.mem.startsWith(u8, head, "HEAD ");
        return .exchange;
    }

    /// Passes one plain request to guest port `port` and its one reply back. `early` holds the
    /// first bytes of its body, and maybe more, which are dropped.
    fn oneRequest(f: *Forward, b: *Bridge, port: u16, head: []const u8, early: []const u8, policy: ReplyPolicy) void {
        const length = bodyLengthOrRespond(b.mac, head) orelse return;
        const guest = f.dialFor(b, port) orelse {
            respond(b.mac, 0, "502 Bad Gateway");
            return;
        };
        sendAll(guest, head) catch return;
        var up: Lane = undefined;
        up.setBody(b.mac, guest, early, length);
        up.head_request = std.mem.startsWith(u8, head, "HEAD ");
        finishExchange(&up, f.ports.head_timeout_ms, policy);
    }

    /// Relays the body `up` carries from the client to the guest and the guest's one reply back,
    /// both as they come: a program may answer, or refuse, before it read the whole body. Every
    /// interim and final reply head is strictly validated against `policy` (`validateReplyHead`),
    /// the final reply is made to say `Connection: close`, and the connection ends with it: one
    /// the guest kept open as a raw pipe would carry the browser's next request to the guest unread.
    ///
    /// Who ends which way decides what becomes of the other:
    /// - the client ends in its body, or takes no more of the reply: both ends close at once, which
    ///   is how the program is told;
    /// - the program takes no more of the body: its reply goes on;
    /// - the client ends after its whole request: the program is told by a half-close, as on a connection
    ///   of its own, and decides. Node's server ends the reply at once; one that goes on is waited for
    ///   while its reply comes, and no longer than `send_timeout_ms` without a byte of it. A client that
    ///   left and one that only ended its writing look the same until something is written to them;
    /// - neither ended, and the reply goes on: it is waited for as long as both are there, however quiet;
    /// - the program's reply is whole: the body goes on, for as long as the program takes it. A reply
    ///   that says `Connection: close`, which is what each request asks for here, says that no other
    ///   request is taken, not that this one's body is unwanted: only the program's own end, or a
    ///   `send_timeout_ms` in which it took nothing, says that.
    ///
    /// Node's own server, asked to close, ends its socket as soon as its handler ends the reply: a
    /// handler that does so before it read the body gets no more of it, through a forward or not.
    fn finishExchange(up: *Lane, head_ms: u32, policy: ReplyPolicy) void {
        var head: ReplyHead = .{ .policy = policy, .head_request = up.head_request };
        finishExchangeWith(up, head_ms, &head);
    }

    fn finishExchangeWith(up: *Lane, head_ms: u32, head: *ReplyHead) void {
        const mac = up.from;
        const guest = up.to;
        for ([_]Fd{ mac, guest }) |fd| io.socket.setNonBlocking(fd) catch return;
        var down: Lane = .{ .from = guest, .to = mac, .head = head };
        const head_deadline = nowMs() + up.reply_head_ms;
        if (head.len > 0) {
            head.consume(&down, false);
            down.write();
        }
        up.write();
        while (true) {
            if (down.refused() or up.fromEnded()) return;
            if (!down.live()) {
                // The program ended before its reply's head did, or a bad reply after 1xx was cut.
                if (down.head != null) return;
                if (down.rejected or up.refused() or !up.live()) break;
            }
            const now = nowMs();
            if (down.head != null and now >= head_deadline) return;
            const body_owed = up.over == null and (down.head != null or !down.live());
            // The client is owed no more time to go on with its body than it had for its head.
            // Both sides are there and the reply goes on: a stream of events may say nothing for hours.
            const both_open = down.head == null and down.over == null and !up.refused();
            const head_left: i32 = @intCast(@min(head_deadline -| now, std.math.maxInt(i32)));
            const wait: i32 = if (body_owed)
                @min(@as(i32, @intCast(head_ms)), if (down.head != null) head_left else std.math.maxInt(i32))
            else if (up.client_ended)
                @min(@as(i32, @intCast(up.send_ms)), if (down.head != null) head_left else std.math.maxInt(i32))
            else if (down.head != null)
                head_left
            else if (both_open)
                -1
            else
                @intCast(up.half_open_ms);
            if (turn(up, &down, wait)) continue;
            if (down.head != null) return;
            break;
        }
        _ = c.shutdown(mac, c.SHUT.WR);
        // The rest of a body the program answered without reading. A browser sends all of it before it
        // looks at the answer, however much that is.
        const left = up.left orelse 0;
        if (left > 0) drain(mac, .{ .bytes = left, .ms = up.send_ms, .quiet_ms = linger_quiet_ms });
    }

    /// Completes a WebSocket upgrade after its request head reached `guest`. Only enters raw
    /// `pump(mac, guest)` once `handshakeWebSocket` verifies `101 Switching Protocols`,
    /// `Upgrade: websocket`, `Connection: Upgrade`, matching `Sec-WebSocket-Accept`, and no
    /// `Location`/`Refresh`/disallowed `Link`. On non-`101`, relays the one reply through
    /// `ReplyPolicy` + `closingReply` and closes without forwarding `up`'s early bytes.
    fn finishWebSocket(mac: Fd, guest: Fd, key: [24]u8, up: *Lane, head_ms: u32, policy: ReplyPolicy) void {
        if (handshakeWebSocket(mac, guest, key, up.buf[up.at..up.end], head_ms, policy)) {
            pump(mac, guest);
        }
    }

    /// Reads and validates the guest's WebSocket upgrade response. Never inlined so its `head_max`
    /// buffer leaves the stack before `pump` runs for the life of the socket.
    noinline fn handshakeWebSocket(mac: Fd, guest: Fd, key: [24]u8, early: []const u8, head_ms: u32, policy: ReplyPolicy) bool {
        var buf: [head_max]u8 = undefined;
        var have: usize = 0;
        var sent_interim = false;
        var interim_count: u8 = 0;
        var watch_mac = true;
        var mac_ended = false;
        var deadline = nowMs() + reply_head_ms;
        while (true) {
            const now = nowMs();
            if (now >= deadline) {
                if (!sent_interim and !mac_ended) respond(mac, 0, "502 Bad Gateway");
                return false;
            }
            var fds = [_]io.socket.PollFd{
                .{ .fd = guest, .events = io.socket.poll_in, .revents = 0 },
                .{ .fd = if (watch_mac) mac else -1, .events = poll_ended, .revents = 0 },
            };
            const left = deadline - now;
            const wait_ms: i32 = @intCast(@min(if (watch_mac) @min(left, watch_ms) else left, std.math.maxInt(i32)));
            const ready = io.socket.pollMany(&fds, wait_ms) catch {
                if (!sent_interim and !mac_ended) respond(mac, 0, "502 Bad Gateway");
                return false;
            };
            if (fds[1].revents != 0) {
                watch_mac = false;
                if (io.socket.bytesWaiting(mac) == 0) {
                    mac_ended = true;
                    deadline = @min(deadline, nowMs() + ws_mac_ended_grace_ms);
                }
            }
            if (ready == 0 or fds[0].revents == 0) continue;
            const rc = c.recv(guest, buf[have..].ptr, buf.len - have, 0);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                else => {
                    if (have > 0 and !sent_interim) respond(mac, 0, "502 Bad Gateway");
                    return false;
                },
            };
            if (rc == 0) {
                if (have > 0 and !sent_interim) respond(mac, 0, "502 Bad Gateway");
                return false;
            }
            have += @intCast(rc);
            while (std.mem.indexOf(u8, buf[0..have], "\r\n\r\n")) |at| {
                const reply_head = buf[0 .. at + 4];
                const after = buf[at + 4 .. have];
                if (isStatus101(reply_head)) {
                    if (!validateWebSocketReply(reply_head, key, policy)) {
                        if (!sent_interim) respond(mac, 0, "502 Bad Gateway");
                        return false;
                    }
                    sendAll(mac, reply_head) catch return false;
                    if (after.len > 0) sendAll(mac, after) catch return false;
                    if (early.len > 0) sendAll(guest, early) catch return false;
                    return true;
                }
                const valid = validateReplyHead(reply_head, policy) orelse {
                    if (!sent_interim) respond(mac, 0, "502 Bad Gateway");
                    return false;
                };
                if (valid.interim) {
                    if (interim_count >= interim_heads_max) {
                        if (!sent_interim) respond(mac, 0, "502 Bad Gateway");
                        return false;
                    }
                    interim_count += 1;
                    sendAll(mac, reply_head) catch return false;
                    sent_interim = true;
                    std.mem.copyForwards(u8, buf[0..after.len], after);
                    have = after.len;
                    continue;
                }
                // Non-101 final response (e.g. 200 OK, 307, 404): relay once with Connection: close
                // and drop any early bytes pipelined after the upgrade request.
                var fallback_up: Lane = undefined;
                fallback_up.setBody(mac, guest, "", 0);
                var rh: ReplyHead = .{ .policy = policy, .sent_interim = sent_interim, .interim_count = interim_count, .len = have };
                @memcpy(rh.buf[0..have], buf[0..have]);
                finishExchangeWith(&fallback_up, head_ms, &rh);
                return false;
            } else {
                if (hasBadHeadPrefix(buf[0..have], true) or have == buf.len) {
                    if (!sent_interim) respond(mac, 0, "502 Bad Gateway");
                    return false;
                }
            }
        }
    }

    /// The first head of a preview's connection that may be served: of a keyed preview, one that
    /// carries the key. Null when none came, and what came was answered.
    ///
    /// WebKit gives a proxy its key only once asked, on each connection it makes, and sends the
    /// `CONNECT` again on that same connection: it stays open for one more head. Any other request,
    /// and a second `CONNECT` with no key, ends it. Both heads have `head_timeout_ms` in all.
    fn admittedHead(f: *Forward, b: *Bridge, buf: []u8) ?PreviewHead {
        const deadline = nowMs() + f.ports.head_timeout_ms;
        const no_end = if (f.key == null) "400 Bad Request" else asks_key;
        const first = readPreviewHead(b.mac, buf, deadline, no_end) orelse return null;
        const key = if (f.key) |*k| k else return first;
        if (carriesKey(first.head, key)) return first;
        // Only a `CONNECT` is left on the socket: taken off it, the next head is the one after.
        if (first.unread == 0) {
            respond(b.mac, 0, asks_key);
            return null;
        }
        discard(b.mac, first.unread) catch return null;
        sendAll(b.mac, "HTTP/1.1 " ++ asks_key ++ "\r\nContent-Length: 0\r\n\r\n") catch return null;
        const second = readPreviewHead(b.mac, buf, deadline, no_end) orelse return null;
        if (carriesKey(second.head, key)) return second;
        respond(b.mac, second.unread, asks_key);
        return null;
    }

    fn servePreview(f: *Forward, b: *Bridge) void {
        var head_buf: [head_max]u8 = undefined;
        const read = f.admittedHead(b, &head_buf) orelse return;
        const req = parseHead(read.head) orelse {
            respond(b.mac, read.unread, "400 Bad Request");
            return;
        };
        if (previewPort(req.host, f.ports.computer)) |port| {
            // Named first: a close of the port read from here on ends the bridge.
            if (!f.claim(b, port)) return;
            var pairs: [forwards_max]PortPair = undefined;
            const open_pairs = f.ports.forwardPairs(&pairs);
            const fwd_host_port = for (open_pairs) |pair| {
                if (pair.guest_port == port) break pair.host_port;
            } else {
                respond(b.mac, read.unread, "404 Not Found");
                return;
            };
            const guard: Guard = .{ .computer = f.ports.computer, .guest_port = port, .host_port = fwd_host_port };
            const preview_policy: ReplyPolicy = .{
                .filter_redirects = true,
                .computer = f.ports.computer,
                .ports = f.ports,
            };
            // The tunnel is the forward's own address: that guest port at another port of the Mac is
            // not it.
            if (req.connect and req.port != fwd_host_port) {
                respond(b.mac, read.unread, "404 Not Found");
                return;
            }
            if (req.connect) {
                // Dialled before the tunnel is said to be there, and what is sent inside is held to
                // the forward's guard and the preview reply policy, with raw fallback disallowed.
                const guest = f.dialFor(b, port) orelse {
                    respond(b.mac, read.unread, "502 Bad Gateway");
                    return;
                };
                discard(b.mac, read.unread) catch return;
                sendAll(b.mac, "HTTP/1.1 200 Connection established\r\n\r\n") catch return;
                f.serveGuarded(b, guest, guard, nowMs(), false, preview_policy);
                return;
            }
            // A head whose first byte came alone was left on the socket: what is read next is the body's.
            discard(b.mac, read.unread) catch return;
            var out: [head_max + 32]u8 = undefined;
            const origin = originForm(&out, read.head, req) orelse {
                respond(b.mac, 0, "400 Bad Request");
                return;
            };
            if (refusal(origin, guard, open_pairs)) |status| {
                respond(b.mac, 0, status);
                return;
            }
            f.oneRequest(b, port, origin, read.early, preview_policy);
            return;
        }
        const boundary = f.ports.boundary orelse {
            respond(b.mac, read.unread, "403 Forbidden");
            return;
        };
        if (!req.connect) {
            // A plain request to another host would leave outside the boundary's TLS: refused,
            // and recorded as the computer's.
            boundary.refuse_fn(boundary.ctx, req.host, "preview-plain-request");
            respond(b.mac, read.unread, "403 Forbidden");
            return;
        }
        // The boundary reads the `CONNECT` itself and owns the socket from here.
        const fd = b.mac;
        // It moves what comes from either side as it comes: a read that waited for this one would
        // keep what the host sends.
        io.socket.setNonBlocking(fd) catch return;
        const cancel = sys.Wake.init() catch return;
        {
            f.mutex.lock();
            defer f.mutex.unlock();
            b.cancel = cancel;
            if (b.cut or f.stopping.load(.acquire) or f.ports.paused.load(.acquire)) return;
            b.mac = -1;
        }
        boundary.connect_fn(boundary.ctx, fd, cancel.read_fd);
    }

    /// Joins the bridges that ended and frees their slots.
    fn reap(f: *Forward) void {
        for (&f.bridges) |*b| {
            const thread = blk: {
                f.mutex.lock();
                defer f.mutex.unlock();
                if (!b.used or !b.done.load(.acquire)) continue;
                const t = b.thread;
                b.free();
                break :blk t;
            };
            if (thread) |t| t.join();
        }
    }

    /// Ends every bridge that reaches guest port `port`.
    fn endBridgesTo(f: *Forward, port: u16) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        for (&f.bridges) |*b| {
            if (b.target == port) b.end();
        }
    }

    /// Ends every bridge under way.
    fn endBridges(f: *Forward) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        for (&f.bridges) |*b| b.end();
    }

    fn end(f: *Forward) void {
        f.stopping.store(true, .release);
        f.wake.signal();
        f.thread.join();
        sys.close(f.listen4);
        if (f.listen6) |fd| sys.close(fd);
        f.endBridges();
        for (&f.bridges) |*b| {
            const t = blk: {
                f.mutex.lock();
                defer f.mutex.unlock();
                break :blk b.thread;
            };
            if (t) |thread| thread.join();
            b.free();
        }
        f.wake.deinit();
        if (f.key) |*key| std.crypto.secureZero(u8, key);
    }
};

fn closeIfOpen(fd: *Fd) void {
    if (fd.* >= 0) sys.close(fd.*);
    fd.* = -1;
}

// ---------------------------------------------------------------------------------------------
// The preview's requests
// ---------------------------------------------------------------------------------------------

pub const Head = struct {
    connect: bool,
    /// The host the request names, without its port.
    host: []const u8,
    /// The port a `CONNECT` names; null for any other request.
    port: ?u16,
    /// Where the request line's target starts and ends in the head.
    target_start: usize,
    target_end: usize,
    /// Where the path of an absolute-form target starts in the head.
    path_start: usize,
};

/// Reads the request line of a proxied request: `CONNECT host:port HTTP/1.1` or
/// `METHOD http://host[:port]/path HTTP/1.1`. Anything else does not read.
pub fn parseHead(head: []const u8) ?Head {
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return null;
    const line = head[0..line_end];
    const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const sp2 = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return null;
    if (sp2 <= sp1 + 1) return null;
    const method = line[0..sp1];
    const target = line[sp1 + 1 .. sp2];
    if (!std.mem.startsWith(u8, line[sp2 + 1 ..], "HTTP/1.")) return null;
    for (method) |ch| if (ch < 'A' or ch > 'Z') return null;
    if (std.mem.eql(u8, method, "CONNECT")) {
        const colon = std.mem.lastIndexOfScalar(u8, target, ':') orelse return null;
        const host = target[0..colon];
        if (!plainHost(host)) return null;
        const port = http.parseHttpDecimal(u16, target[colon + 1 ..]) orelse return null;
        return .{ .connect = true, .host = host, .port = port, .target_start = sp1 + 1, .target_end = sp2, .path_start = sp2 };
    }
    const scheme = "http://";
    if (target.len <= scheme.len or !std.ascii.startsWithIgnoreCase(target, scheme)) return null;
    const rest = target[scheme.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const host = if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| blk: {
        _ = http.parseHttpDecimal(u16, authority[colon + 1 ..]) orelse return null;
        break :blk authority[0..colon];
    } else authority;
    if (!plainHost(host)) return null;
    return .{
        .connect = false,
        .host = host,
        .port = null,
        .target_start = sp1 + 1,
        .target_end = sp2,
        .path_start = sp1 + 1 + scheme.len + slash,
    };
}

fn plainHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 253) return false;
    for (host) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.' => {},
        else => return false,
    };
    return true;
}

/// The guest port `host` names when it is a preview address of computer `computer`:
/// `<port>.c<computer>.localhost`, in any case.
pub fn previewPort(host: []const u8, computer: u64) ?u16 {
    const named = previewAddress(host) orelse return null;
    if (named.computer != computer) return null;
    return named.guest_port;
}

/// The status that asks for a preview's key, with the header that says how to give it.
const asks_key = "407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Ravine preview\"";

/// Whether `head` carries `key` as a proxy's password: one `Proxy-Authorization` line, not folded,
/// that says `Basic` and the base64 text of `ravine:<key>`. How long the answer takes says nothing
/// of how much of a wrong key is right.
fn carriesKey(head: []const u8, key: *const Key) bool {
    const Encoder = std.base64.standard.Encoder;
    const pair_len = key_user.len + 1 + key.len;
    var pair: [pair_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &pair);
    @memcpy(pair[0 .. key_user.len + 1], key_user ++ ":");
    @memcpy(pair[key_user.len + 1 ..], key);
    var want: [Encoder.calcSize(pair_len)]u8 = undefined;
    defer std.crypto.secureZero(u8, &want);
    _ = Encoder.encode(&want, &pair);

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    var given: ?[]const u8 = null;
    var after_given = false;
    while (lines.next()) |line| {
        const folded = line.len > 0 and (line[0] == ' ' or line[0] == '\t');
        if (folded and after_given) return false;
        after_given = false;
        if (folded) continue;
        const value = proxyAuthorization(line) orelse continue;
        if (given != null) return false;
        given = value;
        after_given = true;
    }
    const value = given orelse return false;
    const space = std.mem.indexOfScalar(u8, value, ' ') orelse return false;
    if (!std.ascii.eqlIgnoreCase(value[0..space], "basic")) return false;
    const text = std.mem.trimStart(u8, value[space..], " ");
    if (text.len != want.len) return false;
    return std.crypto.timing_safe.eql(@TypeOf(want), text[0..want.len].*, want);
}

/// What the header `line` gives a proxy as its key; null for any other header.
fn proxyAuthorization(line: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "proxy-authorization")) return null;
    return std.mem.trim(u8, line[colon + 1 ..], " \t");
}

/// `head` with its absolute-form target made origin-form, its `Connection` headers replaced by
/// `Connection: close` and what it gave the proxy as its key left out: one request per connection,
/// so a later request on it is never read as the guest's without its line rewritten.
pub fn originForm(out: []u8, head: []const u8, req: Head) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    const path = head[req.path_start..req.target_end];
    w.writeAll(head[0..req.target_start]) catch return null;
    w.writeAll(if (path.len == 0) "/" else path) catch return null;
    // The rest of the request line, then the headers.
    var kept = KeptHead.of(head) orelse return null;
    kept.to_proxy = true;
    const first = kept.next() orelse return null;
    w.writeAll(first[req.target_end..]) catch return null;
    while (kept.next()) |part| w.writeAll(part) catch return null;
    w.writeAll(closing_end) catch return null;
    return w.buffered();
}

/// How a request or reply head says its body ends.
pub const Length = union(enum) {
    /// No `Content-Length` and no `Transfer-Encoding`.
    none,
    bytes: usize,
    chunked,
    /// A length that does not read, or two.
    bad,
};

/// Policy governing HTTP responses relayed from the guest back to the Mac client.
/// `filter_redirects` is enabled for both branches of `servePreview` (`CONNECT` tunnels and
/// direct HTTP proxy requests) and disabled for direct `serveForward` sockets.
pub const ReplyPolicy = struct {
    filter_redirects: bool = false,
    computer: u64 = 0,
    ports: ?*Ports = null,
};

/// Result of strictly validating an HTTP response head (`1xx` interim or final).
pub const ValidReply = struct {
    status: u16,
    interim: bool,
    length: Length,
};

/// Whether `bytes` (a partial or complete HTTP head prefix before `\r\n\r\n`) already contains
/// an illegal byte: bare `\n`, bare `\r`, NUL (`0x00`), or a CTL byte other than `\t`.
/// When `more_may_come` is true, a trailing `\r` at the final byte is allowed because its
/// matching `\n` may arrive in the next read.
fn hasBadHeadPrefix(bytes: []const u8, more_may_come: bool) bool {
    for (bytes, 0..) |ch, i| switch (ch) {
        '\r' => {
            if (i + 1 == bytes.len) {
                if (!more_may_come) return true;
            } else if (bytes[i + 1] != '\n') {
                return true;
            }
        },
        '\n' => if (i == 0 or bytes[i - 1] != '\r') return true,
        else => if (http.isHttpControl(ch, true)) return true,
    };
    return false;
}

/// How `head` says its body ends. Strictly rejects `CL + TE`, non-`chunked` `Transfer-Encoding`,
/// duplicate `Transfer-Encoding`, `HTTP/1.0` `Transfer-Encoding`, `CL`/`TE` on `1xx`/`204`,
/// `TE` on `304`, duplicate `Content-Length`, underscore framing spellings, and malformed headers.
pub fn lengthOf(head: []const u8) Length {
    const end = std.mem.indexOf(u8, head, "\r\n\r\n") orelse return .bad;
    const head_only = head[0 .. end + 4];
    if (hasBadHeadPrefix(head_only, false)) return .bad;
    const line_end = std.mem.indexOf(u8, head_only, "\r\n") orelse return .bad;
    const first_line = head_only[0..line_end];
    var is_http10 = false;
    var status: ?u16 = null;
    if (std.mem.startsWith(u8, first_line, "HTTP/1.0 ") or std.mem.startsWith(u8, first_line, "HTTP/1.1 ")) {
        is_http10 = first_line[7] == '0';
        if (first_line.len < 12) return .bad;
        if (first_line.len > 12 and first_line[12] != ' ') return .bad;
        status = http.parseHttpDecimal(u16, first_line[9..12]) orelse return .bad;
    } else if (std.mem.endsWith(u8, first_line, " HTTP/1.0")) {
        is_http10 = true;
    }
    var length: ?usize = null;
    var saw_te = false;
    if (line_end < end) {
        var lines = std.mem.splitSequence(u8, head_only[line_end + 2 .. end], "\r\n");
        while (lines.next()) |raw| {
            const hdr = http.parseHttpHeaderLine(raw) orelse return .bad;
            if (std.ascii.eqlIgnoreCase(hdr.name, "transfer-encoding")) {
                if (saw_te or is_http10) return .bad;
                if (!std.ascii.eqlIgnoreCase(hdr.value, "chunked")) return .bad;
                saw_te = true;
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "content-length")) {
                if (length != null) return .bad;
                length = http.parseHttpDecimal(usize, hdr.value) orelse return .bad;
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "content_length") or std.ascii.eqlIgnoreCase(hdr.name, "transfer_encoding")) {
                return .bad;
            }
        }
    }
    if (length != null and saw_te) return .bad;
    if (status) |code| {
        if (code < 100 or code > 599) return .bad;
        if ((code < 200 or code == 204) and (length != null or saw_te)) return .bad;
        if (code == 304 and saw_te) return .bad;
    }
    if (saw_te) return .chunked;
    return if (length) |n| .{ .bytes = n } else .none;
}

/// Strictly validates an HTTP/1.x reply head (either `1xx` interim excluding `101`, or a final
/// `2xx`-`5xx` reply) against syntax, framing, and `policy`. Returns null on any violation.
pub fn validateReplyHead(head: []const u8, policy: ReplyPolicy) ?ValidReply {
    var pairs: [forwards_max]PortPair = undefined;
    const open = if (policy.ports) |p| p.forwardPairs(&pairs) else &.{};
    return validateReplyHeadWithOpen(head, policy.filter_redirects, policy.computer, open);
}

/// Same as `validateReplyHead`, taking the open forwards slice directly.
pub fn validateReplyHeadWithOpen(head: []const u8, filter_redirects: bool, computer: u64, open: []const PortPair) ?ValidReply {
    if (head.len < 16 or !std.mem.endsWith(u8, head, "\r\n\r\n")) return null;
    const end = std.mem.indexOf(u8, head, "\r\n\r\n") orelse return null;
    if (end + 4 != head.len) return null;
    if (hasBadHeadPrefix(head, false)) return null;
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return null;
    const line = head[0..line_end];
    if (line.len < 12) return null;
    const is_http10 = std.mem.eql(u8, line[0..9], "HTTP/1.0 ");
    if (!is_http10 and !std.mem.eql(u8, line[0..9], "HTTP/1.1 ")) return null;
    const status = http.parseHttpDecimal(u16, line[9..12]) orelse return null;
    if (status < 100 or status > 599 or status == 101) return null;
    if (is_http10 and status < 200) return null;
    if (line.len > 12 and line[12] != ' ') return null;
    const len = lengthOf(head);
    switch (len) {
        .bad => return null,
        .none, .bytes, .chunked => {},
    }
    var saw_location = false;
    var saw_refresh = false;
    if (line_end < end) {
        var lines = std.mem.splitSequence(u8, head[line_end + 2 .. end], "\r\n");
        while (lines.next()) |raw| {
            const hdr = http.parseHttpHeaderLine(raw) orelse return null;
            if (!filter_redirects) continue;
            if (std.ascii.eqlIgnoreCase(hdr.name, "location")) {
                if (saw_location) return null;
                saw_location = true;
                if (!previewTargetAllowed(hdr.value, computer, open)) return null;
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "refresh")) {
                if (saw_refresh) return null;
                saw_refresh = true;
                switch (parseRefreshTarget(hdr.value)) {
                    .reload => {},
                    .url => |target| if (!previewTargetAllowed(target, computer, open)) return null,
                    .bad => return null,
                }
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "link")) {
                if (!validateLinkHeader(hdr.value, computer, open)) return null;
            }
        }
    }
    return .{ .status = status, .interim = status < 200, .length = len };
}

const RefreshTarget = union(enum) {
    reload,
    url: []const u8,
    bad,
};

/// Parses a `Refresh` header value following the WHATWG HTML shared declarative refresh steps
/// (failing closed on malformed prefixes so browser parser quirks cannot bypass filtering).
fn parseRefreshTarget(value: []const u8) RefreshTarget {
    const v = std.mem.trim(u8, value, " \t");
    if (v.len == 0) return .bad;
    var i: usize = 0;
    if (!std.ascii.isDigit(v[i])) return .bad;
    while (i < v.len and std.ascii.isDigit(v[i])) i += 1;
    if (i < v.len and v[i] == '.') {
        i += 1;
        while (i < v.len and std.ascii.isDigit(v[i])) i += 1;
    }
    const after_num = i;
    while (i < v.len and (v[i] == ' ' or v[i] == '\t')) i += 1;
    if (i == v.len) return .reload;
    if (v[i] == ';' or v[i] == ',') {
        i += 1;
        while (i < v.len and (v[i] == ' ' or v[i] == '\t')) i += 1;
    } else if (i == after_num) {
        return .bad;
    }
    if (i == v.len) return .reload;
    // WHATWG HTML §4.2.5.3 steps 13-18: optional U/u, then R/r, then L/l, then OWS, then `=`,
    // then OWS. Mirroring this exact consumption catches partial prefixes like `uhttp://127.0.0.1`
    // and bare `=http://127.0.0.1`.
    if (i < v.len and (v[i] == 'u' or v[i] == 'U')) i += 1;
    if (i < v.len and (v[i] == 'r' or v[i] == 'R')) i += 1;
    if (i < v.len and (v[i] == 'l' or v[i] == 'L')) i += 1;
    while (i < v.len and (v[i] == ' ' or v[i] == '\t')) i += 1;
    if (i < v.len and v[i] == '=') {
        i += 1;
        while (i < v.len and (v[i] == ' ' or v[i] == '\t')) i += 1;
    }
    if (i == v.len) return .bad;
    var rest = v[i..];
    if (rest[0] == '\'' or rest[0] == '"') {
        const quote = rest[0];
        rest = rest[1..];
        if (std.mem.indexOfScalar(u8, rest, quote)) |q_end| {
            rest = rest[0..q_end];
        }
    }
    rest = std.mem.trim(u8, rest, " \t");
    if (rest.len == 0) return .bad;
    return .{ .url = rest };
}

/// Validates every `<uri>` entry and RFC 8288 §3 `link-param` of a `Link` header value against
/// `previewTargetAllowed`. Enforces strict `token [ "=" ( token / quoted-string ) ]` parameter
/// grammar (preventing mid-token quote desync), rejects RFC 8187/2231 `imagesrcset*`/`anchor*`
/// forms and backslash escapes inside URL-bearing parameters, validates `anchor`, and validates
/// every candidate URL in `imagesrcset` per WHATWG HTML §4.8.4.2.1.
fn validateLinkHeader(value: []const u8, computer: u64, open: []const PortPair) bool {
    var i: usize = 0;
    var count: usize = 0;
    while (true) {
        while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;
        if (i == value.len) return count > 0;
        if (value[i] != '<') return false;
        const start = i + 1;
        const gt = std.mem.indexOfScalarPos(u8, value, start, '>') orelse return false;
        const target = value[start..gt];
        if (std.mem.indexOfScalar(u8, target, '<') != null) return false;
        if (!previewTargetAllowed(target, computer, open)) return false;
        count += 1;
        i = gt + 1;
        while (i < value.len) {
            while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;
            if (i == value.len) return true;
            if (value[i] == ',') {
                i += 1;
                break;
            }
            if (value[i] != ';') return false;
            i += 1;
            while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;
            // Strict RFC 8288 §3 `link-param`: token BWS [ "=" BWS ( token / quoted-string ) ]
            const name_start = i;
            while (i < value.len and http.isHttpTchar(value[i])) i += 1;
            if (i == name_start) return false;
            const param_name = value[name_start..i];
            while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;

            var param_val: ?[]const u8 = null;
            var has_backslash = false;
            if (i < value.len and value[i] == '=') {
                i += 1;
                while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;
                if (i == value.len) return false;
                if (value[i] == '"') {
                    // `quoted-string`: starts immediately at `"`, handles `\"`/`\\` escapes.
                    i += 1;
                    const val_start = i;
                    while (i < value.len and value[i] != '"') {
                        if (value[i] == '\\') {
                            has_backslash = true;
                            if (i + 1 >= value.len or http.isHttpControl(value[i + 1], true)) return false;
                            i += 2;
                            continue;
                        }
                        if (http.isHttpControl(value[i], true)) return false;
                        i += 1;
                    }
                    if (i >= value.len or value[i] != '"') return false;
                    param_val = value[val_start..i];
                    i += 1;
                } else {
                    // `token`: 1+ tchar bytes only (excludes `"`, `,`, `;`, `<`, `>`, `\`, space).
                    const val_start = i;
                    while (i < value.len and http.isHttpTchar(value[i])) i += 1;
                    if (i == val_start) return false;
                    param_val = value[val_start..i];
                }
                while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;
            }
            if (i < value.len and value[i] != ';' and value[i] != ',') return false;

            // Reject RFC 8187/2231 extended forms for URL-bearing parameters.
            if (std.ascii.startsWithIgnoreCase(param_name, "imagesrcset*") or
                std.ascii.startsWithIgnoreCase(param_name, "anchor*"))
            {
                return false;
            }
            if (std.ascii.eqlIgnoreCase(param_name, "anchor")) {
                const val = param_val orelse return false;
                if (has_backslash) return false;
                if (!previewTargetAllowed(val, computer, open)) return false;
            } else if (std.ascii.eqlIgnoreCase(param_name, "imagesrcset")) {
                const val = param_val orelse return false;
                if (has_backslash) return false;
                if (!validateImageSrcset(val, computer, open)) return false;
            }
        }
    }
}

/// Validates every candidate URL in a `Link` `imagesrcset` parameter following WHATWG HTML
/// §4.8.4.2.1 ("Parsing a srcset attribute"), failing closed on empty sets, unbalanced/nested
/// descriptor parentheses, or any disallowed candidate URL.
fn validateImageSrcset(srcset: []const u8, computer: u64, open: []const PortPair) bool {
    var i: usize = 0;
    var candidates: usize = 0;
    while (true) {
        while (i < srcset.len and (srcset[i] == ' ' or srcset[i] == '\t' or srcset[i] == ',')) i += 1;
        if (i == srcset.len) return candidates > 0;
        const url_start = i;
        while (i < srcset.len and srcset[i] != ' ' and srcset[i] != '\t') i += 1;
        var url = srcset[url_start..i];
        if (url.len == 0) return false;
        if (url[url.len - 1] == ',') {
            // Descriptorless candidate terminated by trailing comma(s).
            while (url.len > 0 and url[url.len - 1] == ',') url = url[0 .. url.len - 1];
            if (url.len == 0) return false;
            if (!previewTargetAllowed(url, computer, open)) return false;
            candidates += 1;
            continue;
        }
        if (!previewTargetAllowed(url, computer, open)) return false;
        candidates += 1;
        // Advance past optional descriptors until the next `,`, honoring `(...)` grouping.
        var in_parens = false;
        while (i < srcset.len) {
            const ch = srcset[i];
            if (in_parens) {
                if (ch == ')') {
                    in_parens = false;
                } else if (ch == '(') {
                    return false;
                }
                i += 1;
            } else {
                if (ch == ',') {
                    i += 1;
                    break;
                } else if (ch == '(') {
                    in_parens = true;
                    i += 1;
                } else if (ch == ')') {
                    return false;
                } else {
                    i += 1;
                }
            }
        }
        if (in_parens) return false;
    }
}

/// Whether `raw` (from a guest's `Location`, `Refresh`, or `Link` header in preview mode) is safe
/// for WebKit to navigate or prefetch. Allows relative paths (`/login`, `sub/page`, `?q`, `#frag`),
/// same-computer open HTTP forwards (`http://<guest>.c<id>.localhost:<host>`), and public
/// `http://`/`https://` domains and public IPs. Blocks loopback, private, link-local, CGNAT,
/// non-public IPv6 (including mapped/NAT64/SIIT/ULA/link-local), `.localhost`/`.local`/`.internal`/
/// `.arpa`/`.localdomain`, other computers, unforwarded ports, single-label hosts, shorthand/octal/
/// hex IPv4, backslashes, `///`, missing `//`, percent-encoded hosts, userinfo `@`, and non-HTTP
/// schemes.
pub fn previewTargetAllowed(raw: []const u8, computer: u64, open: []const PortPair) bool {
    if (raw.len == 0) return false;
    if (raw[0] == ' ' or raw[raw.len - 1] == ' ') return false;
    for (raw) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    // In WHATWG URL parsing, `\` acts as `/` in scheme/authority/path states (never query/fragment).
    const pre_qf = std.mem.indexOfAny(u8, raw, "?#") orelse raw.len;
    if (std.mem.indexOfScalar(u8, raw[0..pre_qf], '\\') != null) return false;

    if (raw[0] == '?' or raw[0] == '#') return true;
    if (raw[0] == '/') {
        if (raw.len >= 2 and raw[1] == '/') {
            // `///` is collapsed to a host by WHATWG special-scheme parsing: always reject.
            if (raw.len >= 3 and raw[2] == '/') return false;
            return allowedPreviewAuthority(raw[2..], false, computer, open);
        }
        return true;
    }

    // Check whether a scheme (`<name>:`) precedes any `/`, `?`, `#`.
    if (std.mem.indexOfAny(u8, raw, ":/?#")) |sep| {
        if (raw[sep] == ':') {
            const scheme = raw[0..sep];
            const is_http = std.ascii.eqlIgnoreCase(scheme, "http");
            const is_https = std.ascii.eqlIgnoreCase(scheme, "https");
            if (!is_http and !is_https) return false;
            const after = raw[sep + 1 ..];
            if (after.len < 2 or after[0] != '/' or after[1] != '/') return false;
            if (after.len >= 3 and after[2] == '/') return false;
            return allowedPreviewAuthority(after[2..], is_https, computer, open);
        }
    }
    return true;
}

fn allowedPreviewAuthority(rest: []const u8, is_https: bool, computer: u64, open: []const PortPair) bool {
    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..auth_end];
    if (authority.len == 0) return false;
    for (authority) |ch| {
        if (ch <= 0x20 or ch >= 0x7f or ch == '@' or ch == '%') return false;
    }
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return false;
        const inner = authority[1..close];
        if (inner.len == 0) return false;
        for (inner) |ch| if (ch == '[' or ch == ']') return false;
        const tail = authority[close + 1 ..];
        if (tail.len > 0) {
            if (tail[0] != ':') return false;
            if (parseStrictPort(tail[1..]) == null) return false;
        }
        const addr = std.Io.net.Ip6Address.parse(inner, 0) catch return false;
        return isPublicPreviewIpv6(addr.bytes);
    }
    if (std.mem.indexOfAny(u8, authority, "[]") != null) return false;
    var host = authority;
    var port: ?u16 = null;
    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        // A second colon means an unbracketed IPv6 literal or malformed authority.
        if (std.mem.indexOfScalarPos(u8, authority, colon + 1, ':') != null) return false;
        host = authority[0..colon];
        port = parseStrictPort(authority[colon + 1 ..]) orelse return false;
    }
    if (host.len == 0 or host.len > 253) return false;
    for (host) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.' => {},
        else => return false,
    };
    const trailing_dot = host[host.len - 1] == '.';
    const bare = if (trailing_dot) host[0 .. host.len - 1] else host;
    if (bare.len == 0) return false;

    // Validate DNS labels and identify the last label.
    var label_count: usize = 0;
    var last_label: []const u8 = "";
    var it = std.mem.splitScalar(u8, bare, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        label_count += 1;
        last_label = label;
    }

    // `.localhost` names are allowed ONLY for same-computer open HTTP forwards with matching host port.
    if (std.ascii.eqlIgnoreCase(bare, "localhost") or hasLabelSuffix(bare, "localhost")) {
        if (is_https or trailing_dot) return false;
        const named = previewAddress(bare) orelse return false;
        if (named.computer != computer) return false;
        const p = port orelse return false;
        for (open) |pair| {
            if (pair.guest_port == named.guest_port and pair.host_port == p) return true;
        }
        return false;
    }

    // Reserved local / internal / special-use DNS suffixes.
    for ([_][]const u8{ "local", "internal", "arpa", "localdomain" }) |suffix| {
        if (std.ascii.eqlIgnoreCase(bare, suffix) or hasLabelSuffix(bare, suffix)) return false;
    }

    // Reject single-label hosts (catches `2130706433`, `0x7f000001`, `017700000001`, `intranet`, etc.).
    if (label_count < 2) return false;

    // WHATWG URL §3.5 "ends in a number checker": any host whose final label is numeric or `0x...`
    // is parsed as IPv4 by browsers. Require strict canonical dotted-quad and public IPv4 space.
    if (endsInNumber(last_label)) {
        const octets = parseCanonicalIpv4(bare) orelse return false;
        return boundary_mod.net.isPublic(.{ .ip = boundary_mod.net.ipv4(octets[0], octets[1], octets[2], octets[3]), .port = 0 });
    }

    // Public domain TLD sanity check: alphabetic (>= 2 chars) or punycode (`xn--...`).
    if (last_label.len < 2) return false;
    if (!std.ascii.startsWithIgnoreCase(last_label, "xn--")) {
        for (last_label) |ch| if (!std.ascii.isAlphabetic(ch)) return false;
    }
    return true;
}

fn parseStrictPort(text: []const u8) ?u16 {
    if (text.len == 0 or text[0] == '0') return null;
    const p = http.parseHttpDecimal(u16, text) orelse return null;
    return if (p == 0) null else p;
}

fn hasLabelSuffix(host: []const u8, suffix: []const u8) bool {
    if (host.len <= suffix.len) return false;
    const dot_pos = host.len - suffix.len - 1;
    return host[dot_pos] == '.' and std.ascii.eqlIgnoreCase(host[dot_pos + 1 ..], suffix);
}

fn endsInNumber(last: []const u8) bool {
    if (last.len == 0) return false;
    if (last.len >= 2 and last[0] == '0' and (last[1] == 'x' or last[1] == 'X')) {
        for (last[2..]) |ch| if (!std.ascii.isHex(ch)) return false;
        return true;
    }
    for (last) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn parseCanonicalIpv4(bare: []const u8) ?[4]u8 {
    var octets: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, bare, '.');
    var n: usize = 0;
    while (it.next()) |part| {
        if (n == 4 or part.len == 0 or part.len > 3) return null;
        if (part.len > 1 and part[0] == '0') return null;
        octets[n] = http.parseHttpDecimal(u8, part) orelse return null;
        n += 1;
    }
    if (n != 4) return null;
    return octets;
}

fn isPublicPreviewIpv6(bytes: [16]u8) bool {
    const hi = std.mem.readInt(u128, &bytes, .big);
    // Reject SIIT IPv4-translated prefix `::ffff:0:0:0/96` in addition to all ranges in `isPublic6`.
    if (hi >> 32 == 0xffff_0000) return false;
    return boundary_mod.net.isPublic6(bytes);
}

/// `head`, a reply's head, with its `Connection`, `Keep-Alive` and `Proxy-Connection` headers
/// replaced by `Connection: close`.
pub fn closingReply(out: []u8, head: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, head, "HTTP/1.")) return null;
    return closingHead(out, head);
}

/// `head`, a request's or a reply's, with its `Connection`, `Keep-Alive` and `Proxy-Connection`
/// headers replaced by `Connection: close`.
pub fn closingHead(out: []u8, head: []const u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    var kept = KeptHead.of(head) orelse return null;
    while (kept.next()) |part| w.writeAll(part) catch return null;
    w.writeAll(closing_end) catch return null;
    return w.buffered();
}

/// What ends a head made to say that its connection closes.
const closing_end = "\r\nConnection: close\r\n\r\n";

/// A head up to the end of its last header, without the headers that say how the connection goes
/// on nor the lines folded under them: each part is as long a run of the head as it can be.
const KeptHead = struct {
    head: []const u8,
    /// The head was sent to the preview's proxy: its key is the proxy's, and goes no further.
    to_proxy: bool = false,
    /// Where the next part starts: the head's first line, or a line's `\r\n`.
    at: usize = 0,

    /// Null when `head` has no empty line to end it.
    fn of(head: []const u8) ?KeptHead {
        const end = std.mem.indexOf(u8, head, "\r\n\r\n") orelse return null;
        return .{ .head = head[0..end] };
    }

    fn next(k: *KeptHead) ?[]const u8 {
        while (k.at < k.head.len) {
            const from = k.at;
            // The first line is no header, and is kept whatever it says.
            var to = if (from == 0) k.lineEnd(0) else from;
            while (to < k.head.len and !k.dropped(to)) to = k.lineEnd(to + 2);
            // The dropped headers after this part, with their folded lines.
            k.at = to;
            while (k.at < k.head.len and k.dropped(k.at)) {
                k.at = k.lineEnd(k.at + 2);
                while (k.at < k.head.len and k.folded(k.at)) k.at = k.lineEnd(k.at + 2);
            }
            if (to > from) return k.head[from..to];
        }
        return null;
    }

    fn lineEnd(k: *const KeptHead, from: usize) usize {
        return std.mem.indexOfPos(u8, k.head, from, "\r\n") orelse k.head.len;
    }

    /// Whether the line after the `\r\n` at `at` goes on the one before it.
    fn folded(k: *const KeptHead, at: usize) bool {
        const line = k.head[at + 2 ..];
        return line.len > 0 and (line[0] == ' ' or line[0] == '\t');
    }

    /// Whether the line after the `\r\n` at `at` is a header that says how the connection goes on,
    /// or the proxy's key.
    fn dropped(k: *const KeptHead, at: usize) bool {
        if (k.folded(at)) return false;
        const line = k.head[at + 2 .. k.lineEnd(at + 2)];
        if (k.to_proxy and proxyAuthorization(line) != null) return true;
        const name = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, ':') orelse line.len], " \t");
        for ([_][]const u8{ "connection", "proxy-connection", "keep-alive" }) |n| {
            if (std.ascii.eqlIgnoreCase(name, n)) return true;
        }
        return false;
    }
};

fn bodyLengthOrRespond(mac: Fd, head: []const u8) ?usize {
    return switch (lengthOf(head)) {
        .none => 0,
        .bytes => |n| n,
        .chunked => {
            respond(mac, 0, "411 Length Required");
            return null;
        },
        .bad => {
            respond(mac, 0, "400 Bad Request");
            return null;
        },
    };
}

/// Sends `head` to `guest` as `closingHead` makes it, from where it lies, with no second buffer of
/// `forward_head_max` on the stack.
fn sendClosingHead(guest: Fd, head: []const u8) error{SendFailed}!void {
    var kept = KeptHead.of(head) orelse return error.SendFailed;
    while (kept.next()) |part| try sendAll(guest, part);
    try sendAll(guest, closing_end);
}

const PreviewHead = struct {
    head: []const u8,
    early: []const u8,
    /// Bytes still unread in the socket buffer (`> 0` only when peeked for `CONNECT`).
    unread: usize,
};

/// Reads the head of a preview's request into `buf`, until `deadline`. A `CONNECT`'s is left
/// unread on the socket: the boundary it may be handed to reads it itself.
fn readPreviewHead(fd: Fd, buf: []u8, deadline: u64, no_end: []const u8) ?PreviewHead {
    while (true) {
        const now = nowMs();
        if (now >= deadline) return null;
        if (!(io.socket.pollReadable(fd, @intCast(deadline - now)) catch false)) return null;
        var prefix: [8]u8 = undefined;
        const rc = c.recv(fd, &prefix, prefix.len, c.MSG.PEEK);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return null,
        };
        if (rc == 0) return null;
        const peeked = prefix[0..@intCast(rc)];
        if (std.mem.startsWith(u8, "CONNECT ", peeked)) {
            const head = peekHead(fd, buf, deadline) orelse return null;
            return .{ .head = head, .early = "", .unread = head.len };
        }
        break;
    }
    var have: usize = 0;
    while (have < buf.len) {
        const now = nowMs();
        if (now >= deadline) return null;
        if (!(io.socket.pollReadable(fd, @intCast(deadline - now)) catch false)) return null;
        const rc = c.recv(fd, buf[have..].ptr, buf.len - have, 0);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return null,
        };
        if (rc == 0) return null;
        have += @intCast(rc);
        if (std.mem.indexOf(u8, buf[0..have], "\r\n\r\n")) |end| {
            const head_len = end + 4;
            return .{ .head = buf[0..head_len], .early = buf[head_len..have], .unread = 0 };
        }
    }
    respond(fd, 0, no_end);
    return null;
}

/// The head of the `CONNECT` waiting on `fd`, read without taking it off the socket. Bytes already
/// peeked would keep the socket readable, so its low-water mark is raised past them: the next poll
/// then ends only when more came, or when the client ended its writing and no more can. That holds
/// for TCP, which is what a preview listens on: Linux's poll ignores the mark on a Unix socket.
fn peekHead(fd: Fd, buf: []u8, deadline: u64) ?[]const u8 {
    defer _ = setLowWater(fd, 1);
    var last: usize = 0;
    var raised = false;
    while (true) {
        const now = nowMs();
        if (now >= deadline) return null;
        if (!(io.socket.pollReadable(fd, @intCast(deadline - now)) catch false)) return null;
        const rc = c.recv(fd, buf.ptr, buf.len, c.MSG.PEEK);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return null,
        };
        if (rc == 0) return null;
        const n: usize = @intCast(rc);
        if (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n")) |end| return buf[0 .. end + 4];
        if (n == buf.len) return null;
        if (n == last) {
            // Readable past the mark with nothing new: the client ended before its head did.
            if (raised) return null;
            sys.sleepMs(2);
        }
        raised = setLowWater(fd, n + 1);
        last = n;
    }
}

/// How many bytes make `fd` readable; false when the system refuses.
fn setLowWater(fd: Fd, bytes: usize) bool {
    const n: c_int = @intCast(bytes);
    return c.setsockopt(fd, c.SOL.SOCKET, so_rcvlowat, &n, @sizeOf(c_int)) == 0;
}

fn nowMs() u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

fn discard(fd: Fd, n: usize) error{RecvFailed}!void {
    var buf: [4096]u8 = undefined;
    var left = n;
    while (left > 0) {
        const got = io.socket.recvFull(fd, buf[0..@min(left, buf.len)]) catch return error.RecvFailed;
        if (got == 0) return error.RecvFailed;
        left -= got;
    }
}

/// Answers `status` and ends the connection's writing, once the `taken` bytes of the head that
/// were only peeked are read: a socket closed with bytes unread would be reset, and the answer
/// lost with it.
fn respond(fd: Fd, taken: usize, status: []const u8) void {
    discard(fd, taken) catch return;
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "HTTP/1.1 {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{status}) catch return;
    sendAll(fd, text) catch |err| switch (err) {
        // A client gone before its answer needs none.
        error.SendFailed => return,
    };
    _ = c.shutdown(fd, c.SHUT.WR);
    drain(fd, refused_rest);
}

/// How much of a client's rest is read, how long in all, and how long the client may say nothing.
const Rest = struct { bytes: usize, ms: u64, quiet_ms: u64 };

/// The rest of a request a forward or a preview refuses by itself.
const refused_rest: Rest = .{ .bytes = 1024 * 1024, .ms = 1000, .quiet_ms = 1000 };

/// How long a client that sends the rest of a body its program answered may pause.
const linger_quiet_ms = 5_000;

/// Reads and drops what a client goes on sending after an answer that did not wait for it: closed with
/// it unread, the socket would be reset and the answer lost.
fn drain(fd: Fd, rest: Rest) void {
    var buf: [16 * 1024]u8 = undefined;
    var left = rest.bytes;
    const deadline = nowMs() + rest.ms;
    while (left > 0) {
        const now = nowMs();
        if (now >= deadline) break;
        if (!(io.socket.pollReadable(fd, @intCast(@min(deadline - now, rest.quiet_ms))) catch false)) break;
        const got = io.socket.recvSome(fd, buf[0..@min(buf.len, left)]) catch break;
        const n = got orelse continue;
        if (n == 0) break;
        left -= n;
    }
}

// ---------------------------------------------------------------------------------------------
// Sockets
// ---------------------------------------------------------------------------------------------

/// What a forward's HTTP requests are held to. A forward answers HTTP only for its own name,
/// `<guest port>.c<computer>.localhost`, with its own host port or none: a request whose `Host`
/// names `localhost`, `127.0.0.1`, `::1`, another computer's or port's name (a tab left on a
/// host port given again) or any other name (a rebound DNS name) is answered `421`. A page the
/// forward served at a loopback name would share that name's cookies and service workers with
/// every program of the Mac, and with every other computer given the same host port later.
/// A request whose `Origin` is not a page of the same computer, `http://<port>.c<computer>.
/// localhost:<host port>` for one of its open forwards, is answered `403`: a page of another
/// computer, of the Mac, or any site, would otherwise reach the guest's dev server by `fetch`
/// or WebSocket.
pub const Guard = struct { computer: u64, guest_port: u16, host_port: u16 };

/// The guest and host port of one open forward.
pub const PortPair = struct { guest_port: u16, host_port: u16 };

/// What a client's first bytes are, as far as they go.
pub const Class = union(enum) {
    /// Not HTTP/1: they pass as they are.
    raw,
    /// A token, and nothing after it yet: more is needed to decide. A client that ends there
    /// did not send HTTP.
    token,
    /// The start of an HTTP head: more is needed to read it whole.
    more,
    /// An HTTP head, ended by an empty line, this long.
    head: usize,
};

/// What the first bytes a client sent to a forward are. A method is any token (RFC 9110
/// `tchar`s), in any case, followed by a space: `fetch` sends a method as it was written, so
/// `patch` or `x` is HTTP as much as `GET`. Bytes that start with anything else are not HTTP.
/// HTTP/2's connection preface, which no browser sends to an `http:` address, is not HTTP/1.
pub fn classify(bytes: []const u8) Class {
    var i: usize = 0;
    while (i < bytes.len and http.isHttpTchar(bytes[i])) i += 1;
    if (i == bytes.len) return .token;
    if (i == 0 or bytes[i] != ' ') return .raw;
    const h2_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
    const n = @min(bytes.len, h2_preface.len);
    if (std.mem.eql(u8, bytes[0..n], h2_preface[0..n])) return if (n == h2_preface.len) .raw else .more;
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return .more;
    return .{ .head = end + 4 };
}

/// What a guest said before its client spoke could become, as far as it goes.
pub const Greeting = union(enum) {
    /// It could be read as an HTTP reply.
    reply,
    /// Its first bytes, this many, can reach a client that sends a request after them; the rest
    /// could still become a reply.
    safe: usize,
};

/// What `bytes`, said by a guest before its client spoke, are to a client that sends a request
/// after them; `at_start` when nothing of the guest's reached the client yet. A browser may read
/// a reply that starts after other bytes (Chrome after up to four, Firefox further), with
/// `HTTP` in any case, and one that starts with `ICY `: bytes that hold `HTTP` anywhere, or
/// start with `ICY ` after blanks, are a reply, and bytes at their end that could begin `HTTP`
/// wait for what comes next.
pub fn classifyGreeting(bytes: []const u8, at_start: bool) Greeting {
    if (std.ascii.findIgnoreCase(bytes, "http") != null) return .reply;
    if (at_start) {
        const rest = std.mem.trimStart(u8, bytes, " \t\r\n");
        const n = @min(rest.len, 4);
        if (std.ascii.eqlIgnoreCase(rest[0..n], "icy "[0..n])) return if (n == 4) .reply else .{ .safe = 0 };
    }
    var keep: usize = @min(bytes.len, 3);
    while (keep > 0) : (keep -= 1) {
        if (std.ascii.eqlIgnoreCase(bytes[bytes.len - keep ..], "http"[0..keep])) break;
    }
    return .{ .safe = bytes.len - keep };
}

/// What a forward's guest says while its client's first bytes are not decided. It is read here
/// and none of it reaches the client before `greeting_grace_ms`, nor ever once it could be an
/// HTTP reply (`classifyGreeting`): a browser that opened a connection ahead of a request
/// (`<link rel=preconnect>`) would take a reply the guest wrote before it asked for the answer
/// to its request, at the address the guard refused. A client whose first bytes are not HTTP
/// gets all of it, unless it could be a reply: then the connection ends.
const Held = struct {
    buf: [held_max]u8 = undefined,
    len: usize = 0,
    /// The guest said something: a request after that is not passed (`forwardRequest`).
    spoke: bool = false,
    /// Some of it reached the client already.
    passed: bool = false,
    /// It could be an HTTP reply: nothing of the guest's reaches the client any more.
    reply: bool = false,
    /// The guest ended its writing.
    ended: bool = false,

    /// Whether the guest is read: not once it could be a reply or ended, nor while `buf` is full.
    fn reading(h: *const Held) bool {
        return !h.reply and !h.ended and h.len < h.buf.len;
    }

    fn read(h: *Held, guest: Fd) void {
        const rc = c.recv(guest, h.buf[h.len..].ptr, h.buf.len - h.len, 0);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => return,
            else => {},
        };
        if (rc <= 0) {
            h.ended = true;
            return;
        }
        h.len += @intCast(rc);
        h.spoke = true;
        switch (classifyGreeting(h.buf[0..h.len], !h.passed)) {
            .reply => h.reply = true,
            // Full of bytes none of which can go, it would hold the guest for good.
            .safe => |n| if (n == 0 and h.len == h.buf.len) {
                h.reply = true;
            },
        }
    }

    /// Passes on what of it can be, the client having had its time to speak first. Once the
    /// guest ended, nothing more can make a reply of what is left.
    fn pass(h: *Held, mac: Fd) error{SendFailed}!void {
        if (h.reply or h.len == 0) return;
        const n = if (h.ended) h.len else switch (classifyGreeting(h.buf[0..h.len], !h.passed)) {
            .reply => {
                h.reply = true;
                return;
            },
            .safe => |n| n,
        };
        if (n == 0) return;
        try sendAll(mac, h.buf[0..n]);
        h.passed = true;
        std.mem.copyForwards(u8, h.buf[0 .. h.len - n], h.buf[n..h.len]);
        h.len -= n;
    }

    /// Passes all of it on, to a client whose first bytes are not HTTP.
    fn flush(h: *Held, mac: Fd) error{SendFailed}!void {
        try sendAll(mac, h.buf[0..h.len]);
        h.len = 0;
    }
};

/// The status a forward answers `head`, a whole request head ending in an empty line, with
/// instead of passing it to the guest; null when it passes. `open` is the computer's open
/// forwards. A head that does not read strictly is refused: each line ends in CRLF, the
/// request line is `method SP target SP HTTP/1.x`, each header is `name:value` with no folded
/// line and no control byte, and `Host` is there once and `Origin` at most once. What the
/// guard reads is then what the guest reads.
pub fn refusal(head: []const u8, g: Guard, open: []const PortPair) ?[]const u8 {
    const bad = "400 Bad Request";
    if (!std.mem.endsWith(u8, head, "\r\n\r\n")) return bad;
    for (head, 0..) |ch, i| switch (ch) {
        '\r' => if (i + 1 == head.len or head[i + 1] != '\n') return bad,
        '\n' => if (i == 0 or head[i - 1] != '\r') return bad,
        else => if (http.isHttpControl(ch, true)) return bad,
    };
    var lines = std.mem.splitSequence(u8, head[0 .. head.len - 4], "\r\n");
    const line = lines.next() orelse return bad;
    for (line) |ch| if (http.isHttpControl(ch, false)) return bad;
    var parts = std.mem.splitScalar(u8, line, ' ');
    const method = parts.next() orelse return bad;
    const target = parts.next() orelse return bad;
    const version = parts.next() orelse return bad;
    if (parts.next() != null or !http.isHttpToken(method) or target.len == 0) return bad;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) return bad;
    var host: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    while (lines.next()) |raw| {
        const hdr = http.parseHttpHeaderLine(raw) orelse return bad;
        if (std.ascii.eqlIgnoreCase(hdr.name, "host")) {
            if (host != null) return bad;
            host = hdr.value;
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "origin")) {
            if (origin != null) return "403 Forbidden";
            origin = hdr.value;
        }
    }
    const host_value = host orelse return bad;
    const authority = splitAuthority(host_value) orelse return "421 Misdirected Request";
    if (authority.authority.len != host_value.len) return "421 Misdirected Request";
    const own = previewAddress(authority.host) orelse return "421 Misdirected Request";
    if (own.computer != g.computer or own.guest_port != g.guest_port) return "421 Misdirected Request";
    if (authority.port) |port| if (port != g.host_port) return "421 Misdirected Request";
    if (origin) |o| if (!sameComputerPage(o, g, open)) return "403 Forbidden";
    return null;
}

/// Whether `origin` is a page of computer `g.computer` served by one of its open forwards (or
/// `g`'s own): `http://<guest port>.c<computer>.localhost:<that forward's host port>`.
fn sameComputerPage(origin: []const u8, g: Guard, open: []const PortPair) bool {
    const scheme = "http://";
    if (!std.ascii.startsWithIgnoreCase(origin, scheme)) return false;
    const rest = origin[scheme.len..];
    const authority = splitAuthority(rest) orelse return false;
    // An origin is a scheme, a host and a port: nothing after them.
    if (authority.authority.len != rest.len) return false;
    const named = previewAddress(authority.host) orelse return false;
    if (named.computer != g.computer) return false;
    const port = authority.port orelse return false;
    if (named.guest_port == g.guest_port and port == g.host_port) return true;
    for (open) |pair| {
        if (pair.guest_port == named.guest_port and pair.host_port == port) return true;
    }
    return false;
}

/// Whether `head` is a valid RFC 6455 WebSocket upgrade request: `GET`, `HTTP/1.1`,
/// `Upgrade: websocket` (no other protocol), `Connection` containing `upgrade`, a single valid
/// 24-byte standard base64 `Sec-WebSocket-Key` (16-byte nonce), optional `Sec-WebSocket-Version: 13`,
/// and no request body (`Content-Length` / `Transfer-Encoding`). Returns the 24-byte key when valid.
pub fn parseWebSocketUpgrade(head: []const u8) ?[24]u8 {
    if (!std.mem.endsWith(u8, head, "\r\n\r\n")) return null;
    const end = std.mem.indexOf(u8, head, "\r\n\r\n") orelse return null;
    if (end + 4 != head.len) return null;
    if (hasBadHeadPrefix(head, false)) return null;
    switch (lengthOf(head)) {
        .none => {},
        .bytes, .chunked, .bad => return null,
    }
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return null;
    const line = head[0..line_end];
    var parts = std.mem.splitScalar(u8, line, ' ');
    const method = parts.next() orelse return null;
    const target = parts.next() orelse return null;
    const version = parts.next() orelse return null;
    if (parts.next() != null or target.len == 0) return null;
    if (!std.mem.eql(u8, method, "GET") or !std.mem.eql(u8, version, "HTTP/1.1")) return null;

    var upgrade_ws = false;
    var upgrade_other = false;
    var conn_upgrade = false;
    var key: ?[24]u8 = null;
    var saw_version = false;
    if (line_end < end) {
        var lines = std.mem.splitSequence(u8, head[line_end + 2 .. end], "\r\n");
        while (lines.next()) |raw| {
            const hdr = http.parseHttpHeaderLine(raw) orelse return null;
            if (std.ascii.eqlIgnoreCase(hdr.name, "upgrade")) {
                var tokens = std.mem.splitScalar(u8, hdr.value, ',');
                while (tokens.next()) |raw_tok| {
                    const tok = std.mem.trim(u8, raw_tok, " \t");
                    if (tok.len == 0) continue;
                    if (std.ascii.eqlIgnoreCase(tok, "websocket")) {
                        upgrade_ws = true;
                    } else {
                        upgrade_other = true;
                    }
                }
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "connection")) {
                var tokens = std.mem.splitScalar(u8, hdr.value, ',');
                while (tokens.next()) |raw_tok| {
                    const tok = std.mem.trim(u8, raw_tok, " \t");
                    if (std.ascii.eqlIgnoreCase(tok, "upgrade")) conn_upgrade = true;
                }
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-key")) {
                if (key != null or !isValidWebSocketKey(hdr.value)) return null;
                key = hdr.value[0..24].*;
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-version")) {
                if (saw_version or !std.mem.eql(u8, hdr.value, "13")) return null;
                saw_version = true;
            }
        }
    }
    if (!upgrade_ws or upgrade_other or !conn_upgrade) return null;
    return key;
}

fn isValidWebSocketKey(v: []const u8) bool {
    if (v.len != 24) return false;
    const n = std.base64.standard.Decoder.calcSizeForSlice(v) catch return false;
    if (n != 16) return false;
    var decoded: [16]u8 = undefined;
    std.base64.standard.Decoder.decode(&decoded, v) catch return false;
    var reencoded: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&reencoded, &decoded);
    return std.mem.eql(u8, &reencoded, v);
}

fn isStatus101(head: []const u8) bool {
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return false;
    const line = head[0..line_end];
    if (line.len < 12) return false;
    if (!std.mem.startsWith(u8, line, "HTTP/1.1 ") and !std.mem.startsWith(u8, line, "HTTP/1.0 ")) return false;
    return std.mem.eql(u8, line[9..12], "101") and (line.len == 12 or line[12] == ' ');
}

/// Validates a guest's `101 Switching Protocols` response against RFC 6455 and `policy`:
/// strict HTTP/1.1 syntax, `Upgrade: websocket` (no other protocol), `Connection: Upgrade`,
/// matching `Sec-WebSocket-Accept` (`base64(SHA-1(key ++ GUID))`), no `Content-Length` /
/// `Transfer-Encoding`, zero `Location` / `Refresh`, and (when `policy.filter_redirects`)
/// zero disallowed `Link` targets.
pub fn validateWebSocketReply(head: []const u8, key: [24]u8, policy: ReplyPolicy) bool {
    var pairs: [forwards_max]PortPair = undefined;
    const open = if (policy.ports) |p| p.forwardPairs(&pairs) else &.{};
    return validateWebSocketReplyWithOpen(head, key, policy.filter_redirects, policy.computer, open);
}

pub fn validateWebSocketReplyWithOpen(head: []const u8, key: [24]u8, filter_redirects: bool, computer: u64, open: []const PortPair) bool {
    if (head.len < 16 or !std.mem.endsWith(u8, head, "\r\n\r\n")) return false;
    const end = std.mem.indexOf(u8, head, "\r\n\r\n") orelse return false;
    if (end + 4 != head.len) return false;
    if (hasBadHeadPrefix(head, false)) return false;
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return false;
    const line = head[0..line_end];
    if (line.len < 12 or !std.mem.startsWith(u8, line, "HTTP/1.1 101")) return false;
    if (line.len > 12 and line[12] != ' ') return false;
    switch (lengthOf(head)) {
        .none => {},
        .bytes, .chunked, .bad => return false,
    }
    var want_buf: [28]u8 = undefined;
    const want_accept = boundary_mod.http1.webSocketAccept(&key, &want_buf);
    var upgrade_ws = false;
    var upgrade_other = false;
    var conn_upgrade = false;
    var saw_accept = false;
    if (line_end < end) {
        var lines = std.mem.splitSequence(u8, head[line_end + 2 .. end], "\r\n");
        while (lines.next()) |raw| {
            const hdr = http.parseHttpHeaderLine(raw) orelse return false;
            if (std.ascii.eqlIgnoreCase(hdr.name, "upgrade")) {
                var tokens = std.mem.splitScalar(u8, hdr.value, ',');
                while (tokens.next()) |raw_tok| {
                    const tok = std.mem.trim(u8, raw_tok, " \t");
                    if (tok.len == 0) continue;
                    if (std.ascii.eqlIgnoreCase(tok, "websocket")) {
                        upgrade_ws = true;
                    } else {
                        upgrade_other = true;
                    }
                }
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "connection")) {
                var tokens = std.mem.splitScalar(u8, hdr.value, ',');
                while (tokens.next()) |raw_tok| {
                    const tok = std.mem.trim(u8, raw_tok, " \t");
                    if (std.ascii.eqlIgnoreCase(tok, "upgrade")) conn_upgrade = true;
                }
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-accept")) {
                if (saw_accept or !std.mem.eql(u8, hdr.value, want_accept)) return false;
                saw_accept = true;
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "location") or std.ascii.eqlIgnoreCase(hdr.name, "refresh")) {
                return false;
            } else if (filter_redirects and std.ascii.eqlIgnoreCase(hdr.name, "link")) {
                if (!validateLinkHeader(hdr.value, computer, open)) return false;
            }
        }
    }
    return upgrade_ws and !upgrade_other and conn_upgrade and saw_accept;
}

const Authority = struct { host: []const u8, port: ?u16, authority: []const u8 };

/// `host[:port]` or `[v6]:port`, with a path after it left off.
fn splitAuthority(text: []const u8) ?Authority {
    const end = std.mem.indexOfAny(u8, text, "/?#") orelse text.len;
    const a = text[0..end];
    if (a.len == 0) return null;
    if (a[0] == '[') {
        const close = std.mem.indexOfScalar(u8, a, ']') orelse return null;
        const host = a[1..close];
        if (close + 1 == a.len) return .{ .host = host, .port = null, .authority = a };
        if (a[close + 1] != ':') return null;
        return .{ .host = host, .port = http.parseHttpDecimal(u16, a[close + 2 ..]) orelse return null, .authority = a };
    }
    if (std.mem.lastIndexOfScalar(u8, a, ':')) |colon| {
        return .{ .host = a[0..colon], .port = http.parseHttpDecimal(u16, a[colon + 1 ..]) orelse return null, .authority = a };
    }
    return .{ .host = a, .port = null, .authority = a };
}

const Named = struct { computer: u64, guest_port: u16 };

/// The computer and guest port a preview address `<port>.c<computer>.localhost` names.
fn previewAddress(host: []const u8) ?Named {
    var it = std.mem.splitScalar(u8, host, '.');
    const port_text = it.next() orelse return null;
    const id_text = it.next() orelse return null;
    const tld = it.next() orelse return null;
    if (it.next() != null) return null;
    if (!std.ascii.eqlIgnoreCase(tld, "localhost")) return null;
    if (id_text.len < 2 or (id_text[0] != 'c' and id_text[0] != 'C')) return null;
    const id = http.parseHttpDecimal(u64, id_text[1..]) orelse return null;
    if (port_text.len == 0 or port_text[0] == '0') return null;
    const port = http.parseHttpDecimal(u16, port_text) orelse return null;
    if (port == 0) return null;
    return .{ .computer = id, .guest_port = port };
}

/// Bytes both ways between `a` and `b` until both sides ended. A side that ends its writing is
/// told to the other by a half-close, so a request and its reply each see their end. Neither way
/// waits for the other: a side that writes before it reads never holds up what it is to read.
pub fn pump(a: Fd, b: Fd) void {
    for ([_]Fd{ a, b }) |fd| io.socket.setNonBlocking(fd) catch return;
    var there: Lane = .{ .from = a, .to = b };
    var back: Lane = .{ .from = b, .to = a };
    while (there.live() or back.live()) {
        const wait: i32 = if (there.over == null and back.over == null) -1 else half_open_ms;
        if (!turn(&there, &back, wait)) return;
    }
}

/// One way of a connection: what was read of `from` and not taken by `to` yet. Both sockets do not
/// wait.
const Lane = struct {
    from: Fd,
    to: Fd,
    buf: [chunk]u8 = undefined,
    at: usize = 0,
    end: usize = 0,
    /// Why nothing more of `from` goes to `to`; null while more may.
    over: ?Over = null,
    /// How much more is taken from it; null: all it sends.
    left: ?usize = null,
    /// A request's body: the end of it is told by its length. A half-close after it says that the
    /// client ended.
    body: bool = false,
    /// The client ended its writing, and the rest of the body waits to be read.
    from_said_all: bool = false,
    /// The client ended its writing after its whole request, and the program was told so.
    client_ended: bool = false,
    /// Where the guest's reply is read until its head is whole; null once it is, or for bytes that
    /// are no reply.
    head: ?*ReplyHead = null,
    /// Set when the reply head was rejected by `validateReplyHead`: once the 502 (or cut) is
    /// written, the exchange ends without forwarding more of the request body to the guest.
    rejected: bool = false,
    /// When the bytes that wait came, or `to` last took some: a write has its whole time from there.
    since: u64 = 0,
    /// Set when the request method is `HEAD`, whose response never carries a wire body
    /// (RFC 9112 §6.3 Rule 1) even when `Content-Length > 0`.
    head_request: bool = false,
    /// How long `to` may take nothing of what waits, and how long a program may say nothing once its
    /// client ended. Tests only: other than `send_timeout_ms`.
    send_ms: u32 = send_timeout_ms,
    /// How long nothing may come once a side ended. Tests only: other than `half_open_ms`.
    half_open_ms: u32 = half_open_ms,
    /// Total time allowed for the guest's reply head (across all `1xx` heads and partial reads).
    /// Tests only: other than `reply_head_ms`.
    reply_head_ms: u32 = reply_head_ms,

    const Over = enum {
        /// The `left` bytes all came.
        whole,
        /// `from` ended its writing, or broke.
        from_ended,
        /// `to` closed, or took nothing for `send_ms`.
        to_refused,
    };

    /// Makes this the way of a request's body, `length` bytes long, from `mac` to `guest`. `early`
    /// holds its first bytes, at most `chunk`, and maybe more after them, which are dropped.
    fn setBody(l: *Lane, mac: Fd, guest: Fd, early: []const u8, length: usize) void {
        const first = early[0..@min(early.len, length)];
        l.* = .{ .from = mac, .to = guest, .left = length - first.len, .body = true };
        l.put(first);
        if (l.left == 0) l.over = .whole;
    }

    /// Adds `bytes` to those that wait for `to`.
    fn put(l: *Lane, bytes: []const u8) void {
        @memcpy(l.buf[l.end..][0..bytes.len], bytes);
        l.end += bytes.len;
        l.since = nowMs();
    }

    /// Whether this way ended because `from` did.
    fn fromEnded(l: *const Lane) bool {
        return switch (l.over orelse return false) {
            .from_ended => true,
            .whole, .to_refused => false,
        };
    }

    /// Whether this way ended because `to` takes no more.
    fn refused(l: *const Lane) bool {
        return switch (l.over orelse return false) {
            .to_refused => true,
            .whole, .from_ended => false,
        };
    }

    fn pending(l: *const Lane) usize {
        return l.end - l.at;
    }

    fn live(l: *const Lane) bool {
        return l.over == null or l.pending() > 0;
    }

    /// What to poll `from` for this way: no bytes while some wait, so that it is read no faster than
    /// `to` takes them, but the end of a client in its body. It is heard within `watch_ms` when all the
    /// client sent is here. A client that left with bytes its own side still held is not heard: TCP
    /// says its end after them, and nothing here makes room for them until the program takes some. That
    /// connection ends once the program took nothing for `send_ms`.
    fn fromFd(l: *const Lane) io.socket.PollFd {
        return .{ .fd = if (l.reads() or l.watches()) l.from else -1, .events = if (l.reads()) io.socket.poll_in else poll_ended, .revents = 0 };
    }

    /// Whether the client's end is looked for while bytes of its body wait for the program.
    fn watches(l: *const Lane) bool {
        return l.body and l.over == null and !l.from_said_all and l.pending() > 0;
    }

    fn reads(l: *const Lane) bool {
        return l.pending() == 0 and (l.over == null or l.drops() or l.awaitsEnd());
    }

    /// Whether the client's end is all that is still looked for: its request, body and all, is with
    /// the program.
    fn awaitsEnd(l: *const Lane) bool {
        return l.body and !l.client_ended and switch (l.over orelse return false) {
            .whole => true,
            .from_ended, .to_refused => false,
        };
    }

    /// Takes what the poll of `fromFd` found.
    fn heard(l: *Lane) void {
        if (l.reads()) return l.read();
        // The client ended its writing. With the rest of the body here already, it left nothing out:
        // the program gets it all, whether the client waits for more of the reply or is gone.
        l.from_said_all = io.socket.bytesWaiting(l.from) >= (l.left orelse 0);
        if (!l.from_said_all) l.over = .from_ended;
    }

    /// Whether the rest of a body its program takes no more of is read and dropped: a client that
    /// sends all of it before it reads would otherwise never come to the reply.
    fn drops(l: *const Lane) bool {
        return l.refused() and (l.left orelse 0) > 0;
    }

    /// Takes what `from` has, once nothing waits.
    fn read(l: *Lane) void {
        l.at = 0;
        l.end = 0;
        if (l.head) |h| return h.read(l);
        if (l.awaitsEnd()) {
            // What comes after the request is no part of it, and is dropped: another request goes on
            // no connection that already has one.
            const got = io.socket.recvSome(l.from, &l.buf) catch 0;
            if ((got orelse return) > 0) return;
            l.client_ended = true;
            _ = c.shutdown(l.to, c.SHUT.WR);
            return;
        }
        const want = @min(l.buf.len, l.left orelse l.buf.len);
        const got = io.socket.recvSome(l.from, l.buf[0..want]) catch 0;
        const n = got orelse return;
        if (l.over != null) {
            l.left = if (n == 0) 0 else (l.left orelse n) - n;
            return;
        }
        if (n == 0) {
            l.over = .from_ended;
            if (!l.body) _ = c.shutdown(l.to, c.SHUT.WR);
            return;
        }
        l.end = n;
        l.since = nowMs();
        if (l.left) |*left| {
            left.* -= n;
            if (left.* == 0) l.over = .whole;
        }
    }

    /// Hands on what waits, as much as `to` takes now. A `to` that takes no more, or took nothing
    /// for `send_ms`, ends this way.
    fn write(l: *Lane) void {
        while (l.pending() > 0) {
            const n = io.socket.sendSome(l.to, l.buf[l.at..l.end]) catch return l.refuse();
            if (n == 0) {
                if (nowMs() -| l.since >= l.send_ms) l.refuse();
                return;
            }
            if (l.head) |h| h.sent_interim = true;
            l.at += n;
            l.since = nowMs();
        }
    }

    /// Ends this way at `to`. A program that is only slow is told that no more of the body comes, and
    /// may still answer; any other `from` is told that it is not heard any more.
    fn refuse(l: *Lane) void {
        l.at = 0;
        l.end = 0;
        l.over = .to_refused;
        _ = if (l.body) c.shutdown(l.to, c.SHUT.WR) else c.shutdown(l.from, c.SHUT.RDWR);
    }
};

const bad_gateway_reply = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

/// The head of a program's one reply, read whole before any of it goes on.
const ReplyHead = struct {
    buf: [head_max]u8 = undefined,
    len: usize = 0,
    policy: ReplyPolicy = .{},
    /// True when answering a `HEAD` request (response has no wire body per RFC 9112 §6.3).
    head_request: bool = false,
    /// True once at least one byte of a validated `1xx` interim reply has been written to `mac`.
    sent_interim: bool = false,
    /// Count of `1xx` interim heads accepted so far on this exchange.
    interim_count: u8 = 0,

    /// Reads more of the head from `l`'s guest and consumes any complete heads.
    fn read(h: *ReplyHead, l: *Lane) void {
        const got = io.socket.recvSome(l.from, h.buf[h.len..]) catch 0;
        const n = got orelse return;
        h.len += n;
        h.consume(l, n == 0);
    }

    /// Validates every complete interim and final head in `h.buf[0..h.len]`. Every `1xx` interim
    /// answer is validated against `h.policy` before being queued on `l`; the final reply head is
    /// validated and rewritten to `Connection: close`, with any trailing body bytes passed to `l`.
    /// Any framing, syntax, or policy violation emits `502 Bad Gateway` if no `1xx` bytes were
    /// flushed to `mac` yet, or cuts the connection cleanly if a `1xx` was already sent.
    fn consume(h: *ReplyHead, l: *Lane, got_eof: bool) void {
        while (std.mem.indexOf(u8, h.buf[0..h.len], "\r\n\r\n")) |at| {
            const head = h.buf[0 .. at + 4];
            const valid = validateReplyHead(head, h.policy) orelse return h.reject(l);
            if (valid.interim) {
                if (h.interim_count >= interim_heads_max) return h.reject(l);
                if (l.end + head.len > l.buf.len) return h.reject(l);
                h.interim_count += 1;
                l.put(head);
                std.mem.copyForwards(u8, h.buf[0 .. h.len - head.len], h.buf[head.len..h.len]);
                h.len -= head.len;
                continue;
            }
            const made = closingReply(l.buf[l.end..], head) orelse return h.reject(l);
            l.end += made.len;
            var rest = h.buf[head.len..h.len];
            // Responses to HEAD and 204/304 responses carry no message body on the wire (RFC 9112 §6.3).
            if (h.head_request or valid.status == 204 or valid.status == 304) {
                rest = "";
                l.left = 0;
                l.over = .whole;
            } else switch (valid.length) {
                .bytes => |length| {
                    rest = rest[0..@min(length, rest.len)];
                    l.left = length - rest.len;
                    if (l.left == 0) l.over = .whole;
                },
                .none, .chunked => {},
                .bad => return h.reject(l),
            }
            if (l.end + rest.len > l.buf.len) return h.reject(l);
            l.put(rest);
            l.head = null;
            return;
        }
        if (h.len > 0 and hasBadHeadPrefix(h.buf[0..h.len], !got_eof)) return h.reject(l);
        if (!got_eof and h.len < h.buf.len) return;
        if (h.len == 0) {
            l.over = .from_ended;
            return;
        }
        h.reject(l);
    }

    fn reject(h: *ReplyHead, l: *Lane) void {
        _ = c.shutdown(l.from, c.SHUT.RDWR);
        l.at = 0;
        l.end = 0;
        l.rejected = true;
        if (!h.sent_interim) {
            l.put(bad_gateway_reply);
            l.left = 0;
            l.over = .whole;
            l.head = null;
        } else {
            l.over = .from_ended;
        }
    }
};

/// Waits for either way of a connection to move, at most `wait_ms` (-1: as long as it takes) or
/// the time a side has to take what waits for it, and moves what can be; false when nothing came.
fn turn(x: *Lane, y: *Lane, wait_ms: i32) bool {
    var fds = [_]io.socket.PollFd{ x.fromFd(), y.fromFd(), .{ .fd = -1, .events = 0, .revents = 0 }, .{ .fd = -1, .events = 0, .revents = 0 } };
    var wait = wait_ms;
    for ([_]*Lane{ x, y }, fds[2..4]) |l, *fd| if (l.pending() > 0) {
        fd.* = .{ .fd = l.to, .events = io.socket.poll_out, .revents = 0 };
        const left: i32 = @intCast(l.send_ms -| (nowMs() -| l.since) + 1);
        wait = if (wait < 0) left else @min(wait, left);
    };
    const began = nowMs();
    const ready = while (true) {
        const left: i32 = if (wait < 0) -1 else @intCast(@as(u64, @intCast(wait)) -| (nowMs() -| began));
        const n = io.socket.pollMany(&fds, if (x.watches() or y.watches()) @min(left, watch_ms) else left) catch return false;
        // None ready before the time is up: a signal interrupted the wait, or it is time to look for
        // a client's end again.
        if (n > 0 or left == 0) break n;
    };
    if (ready == 0 and x.pending() == 0 and y.pending() == 0) return false;
    if (fds[0].revents != 0) x.heard();
    if (fds[1].revents != 0) y.heard();
    x.write();
    y.write();
    return true;
}

fn sendAll(fd: Fd, bytes: []const u8) error{SendFailed}!void {
    return http.sendAllTimed(fd, bytes, send_timeout_ms, null);
}

fn setBlocking(fd: Fd) void {
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags >= 0) _ = c.fcntl(fd, c.F.SETFL, flags & ~nonblock_flag);
    if (is_darwin) {
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    sendTimeout(fd);
}

/// A read waits as long as the peer is quiet (a bridge is read only once poll says so); a write
/// waits at most `send_timeout_ms` for a peer that stopped reading.
fn sendTimeout(fd: Fd) void {
    const none: c.timeval = .{ .sec = 0, .usec = 0 };
    const send: c.timeval = .{ .sec = send_timeout_ms / 1000, .usec = 0 };
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVTIMEO, &none, @sizeOf(c.timeval));
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDTIMEO, &send, @sizeOf(c.timeval));
}

const BindError = http.BindError;
const bindFailure = http.bindFailure;
const wildcardFree = http.wildcardFree;

/// `::1`.
const loopback6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

/// A socket bound to `port` on one loopback address, listening, that does not wait. `InUse`
/// when another socket holds the address, `NoIpv6` when ::1 is asked of a Mac without it.
fn bindLoopback(v6: bool, port: u16) BindError!Fd {
    const fd = c.socket(if (v6) c.AF.INET6 else c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return bindFailure(c.errno(fd), v6);
    errdefer _ = c.close(fd);
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return error.BindFailed;
    if (c.fcntl(fd, c.F.SETFL, nonblock_flag) != 0) return error.BindFailed;
    const one: c_int = 1;
    // `SO_REUSEADDR` lets the port be bound again while its closed connections wait; it does not
    // let a second program listen on it. `SO_REUSEPORT` would, and is never set.
    if (c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int)) != 0) return error.BindFailed;
    const rc = if (v6) blk: {
        if (c.setsockopt(fd, c.IPPROTO.IPV6, c.IPV6.V6ONLY, &one, @sizeOf(c_int)) != 0) return error.BindFailed;
        var addr: c.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, port), .flowinfo = 0, .addr = loopback6, .scope_id = 0 };
        break :blk c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in6));
    } else blk: {
        var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        break :blk c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in));
    };
    if (rc != 0) return bindFailure(c.errno(rc), v6);
    if (c.listen(fd, 64) != 0) return error.BindFailed;
    return fd;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const recvToEnd = @import("runner_test.zig").recvToEnd;

/// Where a test's port agent listens, in `dir`: one path at a time in each thread.
fn agentIn(dir: *const daemon.lock.TestDir) []const u8 {
    const Kept = struct {
        threadlocal var buf: [io.socket.path_len_max]u8 = undefined;
    };
    return std.fmt.bufPrint(&Kept.buf, "{s}/ports.sock", .{dir.path()}) catch dir.path();
}

test "the agent's listing reads, and one out of order, short or below 1024 is refused" {
    var out: [listeners_max]Listener = undefined;
    const good = [_]u8{ 0, 2, 0x0b, 0xb8, 1, 0x14, 0x45, 0 };
    const set = try parseListing(&good, &out);
    try testing.expectEqual(@as(usize, 2), set.len);
    try testing.expectEqual(Listener{ .port = 3000, .loopback_only = true }, set[0]);
    try testing.expectEqual(Listener{ .port = 5189, .loopback_only = false }, set[1]);
    var buf: [listeners_text_max]u8 = undefined;
    try testing.expectEqualStrings("3000/loopback 5189", listenersText(&buf, set));
    try testing.expectError(error.Malformed, parseListing(&.{ 0, 2, 0x14, 0x45, 0, 0x0b, 0xb8, 1 }, &out));
    try testing.expectError(error.Malformed, parseListing(&.{ 0, 1, 0x0b, 0xb8 }, &out));
    try testing.expectError(error.Malformed, parseListing(&.{ 0, 1, 0, 80, 0 }, &out));
    try testing.expectError(error.Malformed, parseListing(&.{ 0, 1, 0x0b, 0xb8, 2 }, &out));
}

test "a preview address names its own computer's port and nothing else" {
    try testing.expectEqual(@as(?u16, 3000), previewPort("3000.c7.localhost", 7));
    try testing.expectEqual(@as(?u16, 3000), previewPort("3000.C7.LOCALHOST", 7));
    try testing.expectEqual(@as(?u16, null), previewPort("3000.c8.localhost", 7));
    try testing.expectEqual(@as(?u16, null), previewPort("3000.c7.localhost.evil.com", 7));
    try testing.expectEqual(@as(?u16, null), previewPort("x.3000.c7.localhost", 7));
    try testing.expectEqual(@as(?u16, null), previewPort("03000.c7.localhost", 7));
    try testing.expectEqual(@as(?u16, null), previewPort("70000.c7.localhost", 7));
    try testing.expectEqual(@as(?u16, null), previewPort("3000.7.localhost", 7));
}

test "a proxied request's head reads, and is made origin-form with one request per connection" {
    const connect = parseHead("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n").?;
    try testing.expect(connect.connect);
    try testing.expectEqualStrings("example.com", connect.host);
    const head = "GET http://3000.c7.localhost:49152/src/main.ts?t=1 HTTP/1.1\r\nHost: 3000.c7.localhost:49152\r\nProxy-Connection: keep-alive\r\nConnection: keep-alive\r\nAccept: */*\r\n\r\n";
    const req = parseHead(head).?;
    try testing.expect(!req.connect);
    try testing.expectEqualStrings("3000.c7.localhost", req.host);
    var out: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "GET /src/main.ts?t=1 HTTP/1.1\r\nHost: 3000.c7.localhost:49152\r\nAccept: */*\r\nConnection: close\r\n\r\n",
        originForm(&out, head, req).?,
    );
    const bare = "GET http://3000.c7.localhost HTTP/1.1\r\nHost: 3000.c7.localhost\r\n\r\n";
    try testing.expectEqualStrings("GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nConnection: close\r\n\r\n", originForm(&out, bare, parseHead(bare).?).?);
    try testing.expectEqual(@as(?Head, null), parseHead("GET /relative HTTP/1.1\r\n\r\n"));
    try testing.expectEqual(@as(?Head, null), parseHead("GET http://a b/ HTTP/1.1\r\n\r\n"));
    try testing.expectEqual(@as(?Head, null), parseHead("CONNECT a\"b:443 HTTP/1.1\r\n\r\n"));
}

/// A stand-in for the guest's port agent on the `ports` socket: it bridges each `SILT` to the Mac's own
/// loopback port it names, as the agent bridges to the guest's.
const FakeAgent = struct {
    fd: Fd,
    /// How often the guest was dialled.
    dials: std.atomic.Value(u32) = .init(0),
    wake: sys.Wake = undefined,
    wake_ready: bool = false,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(a: *FakeAgent) !void {
        a.wake = try sys.Wake.init();
        a.wake_ready = true;
        errdefer {
            a.wake.deinit();
            a.wake_ready = false;
        }
        a.thread = try std.Thread.spawn(.{}, loop, .{a});
    }

    fn stop(a: *FakeAgent) void {
        a.stopping.store(true, .release);
        if (a.wake_ready) a.wake.signal();
        if (a.thread) |t| t.join();
        a.thread = null;
        if (a.wake_ready) {
            a.wake.deinit();
            a.wake_ready = false;
        }
    }

    fn loop(a: *FakeAgent) void {
        var fds = [_]io.socket.PollFd{
            .{ .fd = a.fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = a.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (!a.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, 1000) catch continue;
            if (fds[1].revents != 0) a.wake.drain();
            if (ready == 0 or fds[0].revents == 0) continue;
            const conn = io.socket.acceptNext(a.fd) catch continue orelse continue;
            _ = a.dials.fetchAdd(1, .monotonic);
            setBlocking(conn);
            var head: [6]u8 = undefined;
            const n = io.socket.recvFull(conn, &head) catch 0;
            if (n != 6 or !std.mem.eql(u8, head[0..4], "SILT")) {
                sys.close(conn);
                continue;
            }
            const port = std.mem.readInt(u16, head[4..6], .big);
            const up = connectLoopback(port) orelse {
                sendAll(conn, "\x01") catch |err| switch (err) {
                    error.SendFailed => {},
                };
                sys.close(conn);
                continue;
            };
            sendAll(conn, "\x00") catch |err| switch (err) {
                error.SendFailed => {},
            };
            pump(conn, up);
            sys.close(up);
            sys.close(conn);
        }
    }
};

fn connectLoopback(port: u16) ?Fd {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return null;
    var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) {
        _ = c.close(fd);
        return null;
    }
    setBlocking(fd);
    return fd;
}

/// The two ends of a TCP connection over loopback, the client's first: what a preview's
/// listener takes.
fn tcpPair() ![2]Fd {
    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const client = connectLoopback(std.mem.bigToNative(u16, addr.port)) orelse return error.TestUnexpectedResult;
    errdefer sys.close(client);
    try testing.expect(try io.socket.pollReadable(listener, 2000));
    const taken = try io.socket.acceptNext(listener) orelse return error.TestUnexpectedResult;
    setBlocking(taken);
    return .{ client, taken };
}

/// A host port free on both wildcard addresses and both loopback addresses, for now.
/// Callers that subsequently bind it still use `openFresh` (or retry on `InUse`) in case
/// another process claims the port between probing it and binding it.
fn freePort() error{BindFailed}!u16 {
    for (0..64) |_| {
        const port = blk: {
            const fd = bindLoopback(false, 0) catch |err| switch (err) {
                error.InUse => continue,
                error.NoIpv6, error.BindFailed => return error.BindFailed,
            };
            defer sys.close(fd);
            var addr: c.sockaddr.in = undefined;
            var len: c.socklen_t = @sizeOf(c.sockaddr.in);
            if (c.getsockname(fd, @ptrCast(&addr), &len) != 0) return error.BindFailed;
            break :blk std.mem.bigToNative(u16, addr.port);
        };
        wildcardFree(port) catch |err| switch (err) {
            error.InUse => continue,
            error.BindFailed => return error.BindFailed,
        };
        const fd6 = bindLoopback(true, port) catch |err| switch (err) {
            error.NoIpv6 => return port,
            error.InUse => continue,
            error.BindFailed => return error.BindFailed,
        };
        sys.close(fd6);
        return port;
    }
    return error.BindFailed;
}

const Opened = struct { id: u64, port: u16 };

fn nextId(next_id: *u64) u64 {
    const id = next_id.*;
    next_id.* += 1;
    return id;
}

/// A non-zero port distinct from `port` (for `0 < offset < 65535`), avoiding wrapping to 0.
fn otherPort(port: u16, offset: u16) u16 {
    std.debug.assert(offset > 0);
    std.debug.assert(offset < 65535);
    const base: u32 = if (port == 0) 0 else @as(u32, port) - 1;
    return @intCast(((base + offset) % 65535) + 1);
}

/// Opens a forward or preview on a freshly probed free host port, retrying with a fresh id and
/// port on `BindFailed` if another process claimed the port between probing and binding it.
/// Every other error fails immediately.
fn openFresh(p: *Ports, next_id: *u64, kind: Kind, guest_port: u16) Ports.OpenError!Opened {
    for (0..32) |_| {
        const id = nextId(next_id);
        const port = try freePort();
        p.open(id, kind, guest_port, port) catch |err| switch (err) {
            error.BindFailed => continue,
            error.BadPort, error.InUse, error.Full, error.OutOfMemory, error.ThreadFailed, error.NoRandomness, error.Closed => return err,
        };
        return .{ .id = id, .port = port };
    }
    return error.BindFailed;
}

const Keyed = struct { id: u64, port: u16, key: Key };

/// `openFresh` for a preview that asks for a key.
fn openFreshKeyed(p: *Ports, next_id: *u64) Ports.OpenError!Keyed {
    for (0..32) |_| {
        const id = nextId(next_id);
        const port = try freePort();
        const key = p.openKeyedPreview(id, port) catch |err| switch (err) {
            error.BindFailed => continue,
            error.BadPort, error.InUse, error.Full, error.OutOfMemory, error.ThreadFailed, error.NoRandomness, error.Closed => return err,
        };
        return .{ .id = id, .port = port, .key = key };
    }
    return error.BindFailed;
}

/// The `Proxy-Authorization` line of a client that gives `password` as `user`'s, base64 as
/// `scheme`, with its line end.
fn authorization(a: std.mem.Allocator, scheme: []const u8, user: []const u8, password: []const u8) ![]const u8 {
    const Encoder = std.base64.standard.Encoder;
    const pair = try std.fmt.allocPrint(a, "{s}:{s}", .{ user, password });
    const text = Encoder.encode(try a.alloc(u8, Encoder.calcSize(pair.len)), pair);
    return std.fmt.allocPrint(a, "Proxy-Authorization: {s} {s}\r\n", .{ scheme, text });
}

/// Serves one connection on `fd`: reads to its end and answers `echo:` and what it read.
fn echoOnce(fd: Fd) void {
    _ = io.socket.pollReadable(fd, 5000) catch return;
    const conn = io.socket.acceptNext(fd) catch return orelse return;
    defer sys.close(conn);
    setBlocking(conn);
    var buf: [1024]u8 = undefined;
    const n = io.socket.recvFull(conn, &buf) catch return;
    sendAll(conn, "echo:") catch return;
    sendAll(conn, buf[0..n]) catch return;
}

/// Serves one HTTP request on `fd` as a hostile guest would: the reply says keep-alive and its
/// length, echoes the request's head, and the connection stays open until the client leaves.
fn keepAliveOnce(fd: Fd) void {
    _ = io.socket.pollReadable(fd, 5000) catch return;
    const conn = io.socket.acceptNext(fd) catch return orelse return;
    defer sys.close(conn);
    setBlocking(conn);
    io.socket.setTimeouts(conn, 5000);
    var buf: [1024]u8 = undefined;
    var got: usize = 0;
    while (std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") == null and got < buf.len) {
        const n = io.socket.recvSome(conn, buf[got..]) catch return;
        const read = n orelse return;
        if (read == 0) return;
        got += read;
    }
    var head: [128]u8 = undefined;
    const reply = std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: {d}\r\n\r\n", .{got}) catch return;
    sendAll(conn, reply) catch return;
    sendAll(conn, buf[0..got]) catch return;
    // More than the length said, which the browser must never see as a reply to anything.
    sendAll(conn, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nforged") catch return;
    _ = io.socket.recvSome(conn, &buf) catch return;
}

/// Sends `bytes` to the Mac's port `port`, ends its side, and reads the answer to its end.
fn exchange(port: u16, bytes: []const u8, out: []u8) ![]const u8 {
    const fd = connectLoopback(port) orelse return error.Refused;
    defer sys.close(fd);
    io.socket.setTimeouts(fd, 5000);
    try sendAll(fd, bytes);
    _ = c.shutdown(fd, c.SHUT.WR);
    const n = try io.socket.recvFull(fd, out);
    return out[0..n];
}

test "a forward bridges the Mac's port to the guest's, refuses while paused, and is gone once closed" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();
    const guest = try bindLoopback(false, 0);
    defer sys.close(guest);
    var gaddr: c.sockaddr.in = undefined;
    var glen: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(guest, @ptrCast(&gaddr), &glen));
    const guest_port = std.mem.bigToNative(u16, gaddr.port);
    var next_id: u64 = 1;
    const first = try openFresh(&ports, &next_id, .forward, guest_port);
    const host_port = first.port;

    // Asked again with the same ports it is open already; another id on the same Mac port, or
    // the same id on other ports, is refused.
    try ports.open(first.id, .forward, guest_port, host_port);
    try testing.expectError(error.InUse, ports.open(nextId(&next_id), .forward, otherPort(guest_port, 1), host_port));
    try testing.expectError(error.InUse, ports.open(first.id, .forward, guest_port, otherPort(host_port, 1)));
    try testing.expectError(error.BadPort, ports.open(nextId(&next_id), .forward, 0, otherPort(host_port, 1)));

    const echo = try std.Thread.spawn(.{}, echoOnce, .{guest});
    var out: [1100]u8 = undefined;
    try testing.expectEqualStrings("echo:hello", try exchange(host_port, "hello", &out));
    echo.join();

    // Paused: the connection is taken and closed at once, unanswered or reset, and the guest
    // never sees it.
    ports.setPaused(true);
    if (exchange(host_port, "hello", &out)) |got| {
        try testing.expectEqualStrings("", got);
    } else |err| switch (err) {
        error.RecvFailed, error.SendFailed => {},
        else => return err,
    }
    ports.setPaused(false);

    // A request for another computer's address, or another port's, reaching this port through
    // a tab left open on an address given before, is answered 421 and never reaches the guest.
    var req_buf: [128]u8 = undefined;
    const other = try std.fmt.bufPrint(&req_buf, "GET / HTTP/1.1\r\nHost: {d}.c8.localhost:{d}\r\n\r\n", .{ guest_port, host_port });
    try testing.expect(std.mem.startsWith(u8, try exchange(host_port, other, &out), "HTTP/1.1 421 "));

    ports.close(first.id);
    try testing.expect(!ports.isOpen(first.id));
    try testing.expectError(error.Refused, exchange(host_port, "hello", &out));
    // Its Mac port is free again, and its id is never bound again.
    try testing.expectError(error.Closed, ports.open(first.id, .forward, guest_port, host_port));
    const reopen_id = nextId(&next_id);
    try ports.open(reopen_id, .forward, guest_port, host_port);
    // Another program holding [::1] at a port refuses the open: a browser asks ::1 first.
    {
        var checked_v6 = false;
        var tries: usize = 0;
        while (tries < 8) : (tries += 1) {
            const held6 = bindLoopback(true, 0) catch |err| switch (err) {
                error.NoIpv6 => {
                    checked_v6 = true;
                    break;
                },
                else => return err,
            };
            defer sys.close(held6);
            var v6addr: c.sockaddr.in6 = undefined;
            var v6len: c.socklen_t = @sizeOf(c.sockaddr.in6);
            try testing.expectEqual(@as(c_int, 0), c.getsockname(held6, @ptrCast(&v6addr), &v6len));
            const v6_port = std.mem.bigToNative(u16, v6addr.port);
            if (v6_port == guest_port) continue;
            try testing.expectError(error.BindFailed, ports.open(nextId(&next_id), .forward, otherPort(guest_port, 2), v6_port));
            checked_v6 = true;
            break;
        }
        try testing.expect(checked_v6);
    }
    // A port the Mac holds is refused, and so is the id from then on.
    const refused_id = nextId(&next_id);
    try testing.expectError(error.InUse, ports.open(refused_id, .forward, otherPort(guest_port, 1), host_port));
    ports.close(reopen_id);
    try testing.expectError(error.Closed, ports.open(refused_id, .forward, otherPort(guest_port, 1), host_port));
}

test "a forward answers HTTP only for its own name, from pages of its own computer" {
    const g: Guard = .{ .computer = 7, .guest_port = 3000, .host_port = 20000 };
    const open = [_]PortPair{ .{ .guest_port = 3000, .host_port = 20000 }, .{ .guest_port = 5173, .host_port = 20001 } };
    const ok = [_][]const u8{
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nhost: 3000.C7.LOCALHOST\r\n\r\n",
        "get /x HTTP/1.0\r\nHost: 3000.c7.localhost:20000\r\nOrigin: http://3000.c7.localhost:20000\r\n\r\n",
        "PATCH /api HTTP/1.1\r\nHost: 3000.c7.localhost:20000\r\nOrigin: http://5173.c7.localhost:20001\r\n\r\n",
    };
    for (ok) |req| try testing.expectEqual(@as(?[]const u8, null), refusal(req, g, &open));
    const misdirected = [_][]const u8{
        "GET / HTTP/1.1\r\nHost: localhost:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 127.0.0.1:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: [::1]:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c8.localhost:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 5173.c7.localhost:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost:631\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost:+20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost/x\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: rebind.attacker.example:20000\r\n\r\n",
    };
    for (misdirected) |req| try testing.expectEqualStrings("421 Misdirected Request", refusal(req, g, &open).?);
    const forbidden = [_][]const u8{
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: http://5173.c8.localhost:20001\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: http://5173.c7.localhost:631\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: http://5173.c7.localhost\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: http://localhost:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: http://127.0.0.1:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: https://attacker.example\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: null\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: https://3000.c7.localhost:20000\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nOrigin: http://3000.c7.localhost:20000\r\nOrigin: https://attacker.example\r\n\r\n",
    };
    for (forbidden) |req| try testing.expectEqualStrings("403 Forbidden", refusal(req, g, &open).?);
    const malformed = [_][]const u8{
        "GET / HTTP/1.1\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nHost: evil\r\n\r\n",
        "GET / HTTP/1.1\r\nX: a\nHost: evil\r\nHost: 3000.c7.localhost\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\n Origin: https://attacker.example\r\n\r\n",
        "GET / HTTP/1.1\r\nHost : 3000.c7.localhost\r\n\r\n",
        "GET  / HTTP/1.1\r\nHost: 3000.c7.localhost\r\n\r\n",
        "GET / HTTP/2.0\r\nHost: 3000.c7.localhost\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: 3000.c7.localhost\r\nX: \x00\r\n\r\n",
    };
    for (malformed) |req| try testing.expectEqualStrings("400 Bad Request", refusal(req, g, &open).?);
}

test "a client's first bytes are HTTP when they start with a token and a space" {
    try testing.expectEqual(Class.token, classify(""));
    try testing.expectEqual(Class.token, classify("GE"));
    try testing.expectEqual(Class.more, classify("patch /x HTTP/1.1\r\nHost: a\r\n"));
    try testing.expectEqual(Class{ .head = 16 }, classify("x / HTTP/1.1\r\n\r\nbody"));
    // A database's first bytes, a TLS hello, RESP, and the HTTP/2 preface pass.
    try testing.expectEqual(Class.raw, classify("\x00\x00\x00\x08\x04\xd2\x16\x2f"));
    try testing.expectEqual(Class.raw, classify("\x16\x03\x01\x02\x00"));
    try testing.expectEqual(Class.raw, classify("*1\r\n$4\r\nPING\r\n"));
    try testing.expectEqual(Class.raw, classify(" GET / HTTP/1.1\r\n\r\n"));
    try testing.expectEqual(Class.more, classify("PRI * HTTP/2.0\r\n\r\nSM"));
    try testing.expectEqual(Class.raw, classify("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n\x00\x00"));
}

test "only a Mac without IPv6 lets a forward hold 127.0.0.1 alone" {
    try testing.expectEqual(error.NoIpv6, bindFailure(.ADDRNOTAVAIL, true));
    try testing.expectEqual(error.NoIpv6, bindFailure(.AFNOSUPPORT, true));
    try testing.expectEqual(error.InUse, bindFailure(.ADDRINUSE, true));
    for ([_]c.E{ .MFILE, .NFILE, .NOBUFS, .ACCES, .INVAL }) |e| {
        try testing.expectEqual(error.BindFailed, bindFailure(e, true));
        try testing.expectEqual(error.BindFailed, bindFailure(e, false));
    }
    try testing.expectEqual(error.BindFailed, bindFailure(.ADDRNOTAVAIL, false));
}

test "a close whose id could not be remembered refuses every open after it" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var ports: Ports = undefined;
    try ports.init(failing.allocator(), undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    // The close is read before the open it undoes, and memory runs out recording it.
    ports.close(1);
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectError(error.Closed, ports.open(1, .forward, 3000, try freePort()));
    try testing.expectError(error.Closed, ports.open(2, .forward, 3001, try freePort()));
    try testing.expect(!ports.isOpen(1));
}

test "a close of a port read while the preview dials it ends that bridge" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var next_id: u64 = 1;
    const forward = try openFresh(&ports, &next_id, .forward, 3000);
    _ = try openFresh(&ports, &next_id, .preview, 0);
    const preview = blk: {
        for (ports.slots) |slot| if (slot) |s| if (s.kind == .preview) break :blk s;
        unreachable;
    };
    // Bridges taken by hand: never done, so the accept loop leaves them alone.
    preview.mutex.lock();
    preview.bridges[0] = .{ .used = true };
    preview.bridges[1] = .{ .used = true };
    preview.mutex.unlock();
    defer {
        preview.mutex.lock();
        closeIfOpen(&preview.bridges[1].guest);
        preview.bridges[0] = .{};
        preview.bridges[1] = .{};
        preview.mutex.unlock();
    }
    // Named before the dial; the port closes while the dial is under way; the guest connection
    // the dial returns is closed unused.
    try testing.expect(preview.claim(&preview.bridges[0], 3000));
    try testing.expect(preview.claim(&preview.bridges[1], 3001));
    ports.close(forward.id);
    try testing.expect(!preview.admit(&preview.bridges[0], c.socket(c.AF.INET, c.SOCK.STREAM, 0)));
    try testing.expectEqual(@as(Fd, -1), preview.bridges[0].guest);
    // A bridge to another port is untouched.
    try testing.expect(preview.admit(&preview.bridges[1], c.socket(c.AF.INET, c.SOCK.STREAM, 0)));
}

test "a program of the Mac listening on every address at a port keeps it" {
    const wild = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try testing.expect(wild >= 0);
    defer _ = c.close(wild);
    var addr: c.sockaddr.in = .{ .port = 0, .addr = 0 };
    try testing.expectEqual(@as(c_int, 0), c.bind(wild, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(wild, @ptrCast(&addr), &len));
    const port = std.mem.bigToNative(u16, addr.port);
    try testing.expectEqual(@as(c_int, 0), c.listen(wild, 4));
    try testing.expectError(error.InUse, wildcardFree(port));
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    try testing.expectError(error.BindFailed, ports.open(1, .forward, 3000, port));
    // A port nothing listens on passes `wildcardFree` (retrying on `InUse` if another process
    // grabs the freshly probed port in between).
    var ok = false;
    for (0..32) |_| {
        const unused = try freePort();
        wildcardFree(unused) catch |err| switch (err) {
            error.InUse => continue,
            error.BindFailed => return err,
        };
        ok = true;
        break;
    }
    try testing.expect(ok);
}

test "a preview's plain request gets one reply, whose head says the connection closes" {
    try testing.expectEqual(Length.none, lengthOf("GET / HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqual(Length{ .bytes = 5 }, lengthOf("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\n"));
    try testing.expectEqual(Length.chunked, lengthOf("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n"));
    // A length is digits alone: what another reader refuses, or reads as another length, is no
    // length.
    for ([_][]const u8{ "1_0", "+5", "-0", "", "5, 5", "0x5" }) |bad| {
        var head: [96]u8 = undefined;
        try testing.expectEqual(Length.bad, lengthOf(try std.fmt.bufPrint(&head, "POST / HTTP/1.1\r\nContent-Length: {s}\r\n\r\n", .{bad})));
    }
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n",
        closingReply(&out, "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\nContent-Length: 2\r\n\r\n").?,
    );
    try testing.expectEqual(@as(?[]const u8, null), closingReply(&out, "SSH-2.0-x\r\n\r\n"));
}

test "a port a proxied request names is digits alone" {
    for ([_][]const u8{
        "CONNECT 3000.c-0000000000000001.localhost:+80 HTTP/1.1\r\n\r\n",
        "CONNECT example.com:4_43 HTTP/1.1\r\n\r\n",
        "GET http://example.com:+80/ HTTP/1.1\r\n\r\n",
        "GET http://example.com:8_0/ HTTP/1.1\r\n\r\n",
    }) |head| try testing.expectEqual(@as(?Head, null), parseHead(head));
    try testing.expect(parseHead("CONNECT example.com:443 HTTP/1.1\r\n\r\n") != null);
    try testing.expect(parseHead("GET http://example.com:80/ HTTP/1.1\r\n\r\n") != null);
}

/// A boundary that answers every `CONNECT` itself and counts what it refused.
const FakeBoundary = struct {
    connects: std.atomic.Value(u32) = .init(0),
    refused: std.atomic.Value(u32) = .init(0),
    /// The connections handed over whose reads wait for more.
    waiting: std.atomic.Value(u32) = .init(0),

    fn connect(ctx: *anyopaque, fd: Fd, cancel: Fd) void {
        const b: *FakeBoundary = @ptrCast(@alignCast(ctx));
        _ = cancel;
        _ = b.connects.fetchAdd(1, .monotonic);
        if (c.fcntl(fd, c.F.GETFL) & nonblock_flag == 0) _ = b.waiting.fetchAdd(1, .monotonic);
        var head: [512]u8 = undefined;
        // The boundary is handed the `CONNECT` unread.
        const n = c.recv(fd, &head, head.len, 0);
        if (n > 0 and std.mem.startsWith(u8, head[0..@intCast(n)], "CONNECT example.com:443 ")) {
            sendAll(fd, "boundary") catch |err| switch (err) {
                error.SendFailed => {},
            };
        }
        sys.close(fd);
    }

    fn refuse(ctx: *anyopaque, host: []const u8, why: []const u8) void {
        const b: *FakeBoundary = @ptrCast(@alignCast(ctx));
        std.debug.assert(std.mem.eql(u8, why, "preview-plain-request"));
        _ = host;
        _ = b.refused.fetchAdd(1, .monotonic);
    }
};

/// A boundary in the middle of a step it does not wait in, such as a name's lookup: it looks at
/// `cancel` only once it is let go on.
const BusyBoundary = struct {
    entered: sys.Wake,
    go_on: sys.Wake,
    cancelled: std.atomic.Value(bool) = .init(false),
    done: sys.Wake,

    fn connect(ctx: *anyopaque, fd: Fd, cancel: Fd) void {
        const b: *BusyBoundary = @ptrCast(@alignCast(ctx));
        defer b.done.signal();
        defer sys.close(fd);
        b.entered.signal();
        _ = io.socket.pollReadable(b.go_on.read_fd, 5000) catch return;
        b.go_on.drain();
        b.cancelled.store(io.socket.pollReadable(cancel, 0) catch false, .release);
    }

    fn refuse(_: *anyopaque, _: []const u8, _: []const u8) void {}

    fn wait(w: *sys.Wake) !void {
        try testing.expect(try io.socket.pollReadable(w.read_fd, 5000));
        w.drain();
    }
};

test "a preview's connection outside ends with a pause its boundary was busy through, and one made after it does not" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    var busy: BusyBoundary = .{ .entered = try .init(), .go_on = try .init(), .done = try .init() };
    defer for ([_]*sys.Wake{ &busy.entered, &busy.go_on, &busy.done }) |w| w.deinit();
    defer ports.closeAll();
    ports.boundary = .{ .ctx = &busy, .connect_fn = BusyBoundary.connect, .refuse_fn = BusyBoundary.refuse };
    var next_id: u64 = 1;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;
    for ([_]bool{ true, false }) |paused_meanwhile| {
        const fd = connectLoopback(proxy) orelse return error.Refused;
        defer sys.close(fd);
        try sendAll(fd, "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n");
        try BusyBoundary.wait(&busy.entered);
        if (paused_meanwhile) for ([_]bool{ true, false }) |paused| ports.setPaused(paused);
        busy.go_on.signal();
        try BusyBoundary.wait(&busy.done);
        try testing.expectEqual(paused_meanwhile, busy.cancelled.load(.acquire));
    }
}

test "a head is sent to the guest as closingHead makes it, in as few writes as its kept runs" {
    const Case = struct { head: []const u8, writes: usize };
    const cases = [_]Case{
        .{ .head = "GET / HTTP/1.1\r\nHost: a\r\nConnection: keep-alive\r\nAccept: */*\r\nCookie: a=b\r\n\r\n", .writes = 3 },
        .{ .head = "GET / HTTP/1.1\r\nHost: a\r\nAccept: */*\r\n\r\n", .writes = 2 },
        .{ .head = "GET / HTTP/1.1\r\nConnection: x\r\n y\r\n\tz\r\nKEEP-ALIVE : 5\r\nproxy-connection: k\r\nHost: a\r\n b\r\n\r\n", .writes = 3 },
        .{ .head = "Connection: x\r\n folded\r\nConnection\r\n\r\n", .writes = 2 },
        .{ .head = "GET / HTTP/1.1\r\n\r\n", .writes = 2 },
    };
    const want = [_][]const u8{
        "GET / HTTP/1.1\r\nHost: a\r\nAccept: */*\r\nCookie: a=b\r\nConnection: close\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nAccept: */*\r\nConnection: close\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\n b\r\nConnection: close\r\n\r\n",
        "Connection: x\r\n folded\r\nConnection: close\r\n\r\n",
        "GET / HTTP/1.1\r\nConnection: close\r\n\r\n",
    };
    // Each write is one datagram here.
    var ends: [2]Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.DGRAM, 0, &ends));
    defer for (ends) |fd| sys.close(fd);
    for (cases, want) |case, text| {
        var out: [256]u8 = undefined;
        try testing.expectEqualStrings(text, closingHead(&out, case.head).?);
        try sendClosingHead(ends[0], case.head);
        var got: usize = 0;
        for (0..case.writes) |_| got += @intCast(c.recv(ends[1], out[got..].ptr, out.len - got, 0));
        try testing.expectEqualStrings(text, out[0..got]);
        try testing.expect(!try io.socket.pollReadable(ends[1], 0));
    }
}

test "a preview client that ends its writing inside a CONNECT head is let go at once" {
    const ends = try tcpPair();
    defer for (ends) |fd| sys.close(fd);
    // A head that comes in two parts is read whole.
    try sendAll(ends[0], "CONNECT example.com:443 HT");
    const late = try std.Thread.spawn(.{}, struct {
        fn send(fd: Fd) void {
            sys.sleepMs(5);
            sendAll(fd, "TP/1.1\r\n\r\n") catch return;
        }
    }.send, .{ends[0]});
    var buf: [head_max]u8 = undefined;
    const whole = readPreviewHead(ends[1], &buf, nowMs() + 5000, "");
    late.join();
    try testing.expectEqualStrings("CONNECT example.com:443 HTTP/1.1\r\n\r\n", (whole orelse return error.TestUnexpectedResult).head);
    try discard(ends[1], whole.?.unread);
    // One that ends before its empty line is waited for no longer: nothing more can come.
    try sendAll(ends[0], "CONNECT example.com:443 HT");
    try testing.expectEqual(@as(c_int, 0), c.shutdown(ends[0], c.SHUT.WR));
    const start = nowMs();
    try testing.expect(readPreviewHead(ends[1], &buf, start + 2000, "") == null);
    try testing.expect(nowMs() - start < 1000);
}

test "the preview bridges its computer's open ports, hands CONNECT to the boundary and refuses the rest" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var fake: FakeBoundary = .{};
    ports.boundary = .{ .ctx = &fake, .connect_fn = FakeBoundary.connect, .refuse_fn = FakeBoundary.refuse };
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();
    const guest = try bindLoopback(false, 0);
    defer sys.close(guest);
    var gaddr: c.sockaddr.in = undefined;
    var glen: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(guest, @ptrCast(&gaddr), &glen));
    const guest_port = std.mem.bigToNative(u16, gaddr.port);
    var next_id: u64 = 1;
    const forward_port = (try openFresh(&ports, &next_id, .forward, guest_port)).port;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;
    const second_proxy = if (otherPort(proxy, 1) == forward_port) otherPort(proxy, 2) else otherPort(proxy, 1);
    try testing.expectError(error.InUse, ports.open(nextId(&next_id), .preview, 0, second_proxy));

    var out: [1100]u8 = undefined;
    var req_buf: [256]u8 = undefined;
    // A request for the computer's open port reaches the guest, origin-form, one per connection.
    const server = try std.Thread.spawn(.{}, keepAliveOnce, .{guest});
    const req = try std.fmt.bufPrint(&req_buf, "GET http://{d}.c7.localhost:{d}/app HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nConnection: keep-alive\r\n\r\n", .{ guest_port, forward_port, guest_port, forward_port });
    const got = try exchange(proxy, req, &out);
    server.join();
    // The reply's head says the connection closes, the request reached the guest origin-form
    // with one request per connection, and nothing past the reply's length came back.
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 OK\r\nContent-Length: "));
    try testing.expect(std.mem.indexOf(u8, got, "\r\nConnection: close\r\n\r\nGET /app HTTP/1.1\r\nHost: ") != null);
    try testing.expect(std.mem.indexOf(u8, got, "keep-alive") == null);
    try testing.expect(std.mem.indexOf(u8, got, "forged") == null);

    // A body whose length is unreadable is a bad request; a chunked one asks for a length.
    const bad_len = try std.fmt.bufPrint(&req_buf, "POST http://{d}.c7.localhost/ HTTP/1.1\r\nHost: {d}.c7.localhost\r\nContent-Length: five\r\n\r\n", .{ guest_port, guest_port });
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, bad_len, &out), "HTTP/1.1 400 "));
    const chunked = try std.fmt.bufPrint(&req_buf, "POST http://{d}.c7.localhost/ HTTP/1.1\r\nHost: {d}.c7.localhost\r\nTransfer-Encoding: chunked\r\n\r\n", .{ guest_port, guest_port });
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, chunked, &out), "HTTP/1.1 411 "));
    // A port of the computer that is not open, or a port of another computer, is not reached.
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, "GET http://9999.c7.localhost/ HTTP/1.1\r\nHost: 9999.c7.localhost\r\n\r\n", &out), "HTTP/1.1 404 "));
    const other = try std.fmt.bufPrint(&req_buf, "GET http://{d}.c8.localhost/ HTTP/1.1\r\nHost: x\r\n\r\n", .{guest_port});
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, other, &out), "HTTP/1.1 403 "));
    // A plain request to another host is refused and recorded; a CONNECT goes to the boundary.
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, "GET http://attacker.example/x HTTP/1.1\r\nHost: attacker.example\r\n\r\n", &out), "HTTP/1.1 403 "));
    try testing.expectEqual(@as(u32, 2), fake.refused.load(.monotonic));
    try testing.expectEqualStrings("boundary", try exchange(proxy, "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n", &out));
    try testing.expectEqual(@as(u32, 1), fake.connects.load(.monotonic));
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, "not a request\r\n\r\n", &out), "HTTP/1.1 400 "));

    // Cross-origin Origin, folded Origin, and Host mismatch on preview originForm are refused.
    const bad_origin = try std.fmt.bufPrint(&req_buf, "POST http://{d}.c7.localhost:{d}/api HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nOrigin: https://attacker.example\r\nContent-Length: 0\r\n\r\n", .{ guest_port, forward_port, guest_port, forward_port });
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, bad_origin, &out), "HTTP/1.1 403 "));
    const folded_origin = try std.fmt.bufPrint(&req_buf, "GET http://{d}.c7.localhost:{d}/api HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nX-Test: 1\r\n Origin: https://attacker.example\r\n\r\n", .{ guest_port, forward_port, guest_port, forward_port });
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, folded_origin, &out), "HTTP/1.1 400 "));
    const bad_host = try std.fmt.bufPrint(&req_buf, "GET http://{d}.c7.localhost:{d}/api HTTP/1.1\r\nHost: evil.example\r\n\r\n", .{ guest_port, forward_port });
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, bad_host, &out), "HTTP/1.1 421 "));
}

/// A guest's HTTP server that records every byte it is sent: it greets first when `greeting`
/// says so, answers each head a keep-alive reply, and reads what follows for a moment.
const Recorder = struct {
    fd: Fd,
    greeting: ?[]const u8 = null,
    wake: sys.Wake = undefined,
    wake_ready: bool = false,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    mutex: sys.Mutex = .{},
    seen: [256 * 1024]u8 = undefined,
    seen_len: usize = 0,

    fn start(r: *Recorder) !void {
        r.wake = try sys.Wake.init();
        r.wake_ready = true;
        errdefer {
            r.wake.deinit();
            r.wake_ready = false;
        }
        r.thread = try std.Thread.spawn(.{}, loop, .{r});
    }

    fn stop(r: *Recorder) void {
        r.stopping.store(true, .release);
        if (r.wake_ready) r.wake.signal();
        if (r.thread) |t| t.join();
        r.thread = null;
        if (r.wake_ready) {
            r.wake.deinit();
            r.wake_ready = false;
        }
    }

    fn saw(r: *Recorder, text: []const u8) bool {
        r.mutex.lock();
        defer r.mutex.unlock();
        return std.mem.indexOf(u8, r.seen[0..r.seen_len], text) != null;
    }

    fn record(r: *Recorder, bytes: []const u8) void {
        r.mutex.lock();
        defer r.mutex.unlock();
        const n = @min(bytes.len, r.seen.len - r.seen_len);
        @memcpy(r.seen[r.seen_len..][0..n], bytes[0..n]);
        r.seen_len += n;
    }

    fn loop(r: *Recorder) void {
        var fds = [_]io.socket.PollFd{
            .{ .fd = r.fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = r.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (!r.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, 1000) catch continue;
            if (fds[1].revents != 0) r.wake.drain();
            if (ready == 0 or fds[0].revents == 0) continue;
            const conn = io.socket.acceptNext(r.fd) catch continue orelse continue;
            setBlocking(conn);
            r.serve(conn);
            sys.close(conn);
        }
    }

    fn serve(r: *Recorder, conn: Fd) void {
        if (r.greeting) |g| sendAll(conn, g) catch return;
        var buf: [96 * 1024]u8 = undefined;
        var got: usize = 0;
        var answered = false;
        var fds = [_]io.socket.PollFd{
            .{ .fd = conn, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = r.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (got < buf.len) {
            const total_wait: u64 = if (answered) 80 else 600;
            const begin = nowMs();
            var readable = false;
            while (!r.stopping.load(.acquire)) {
                const elapsed = nowMs() - begin;
                if (elapsed >= total_wait) break;
                const left = total_wait - elapsed;
                const ready = io.socket.pollMany(&fds, @intCast(left)) catch break;
                if (fds[1].revents != 0) r.wake.drain();
                if (ready > 0 and fds[0].revents != 0) {
                    readable = true;
                    break;
                }
            }
            if (!readable) break;
            const n = c.recv(conn, buf[got..].ptr, buf.len - got, 0);
            if (n <= 0) break;
            r.record(buf[got..][0..@intCast(n)]);
            got += @intCast(n);
            if (!answered and std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") != null) {
                answered = true;
                if (parseWebSocketUpgrade(buf[0..got])) |ws_key| return echoSocket(conn, ws_key);
                sendAll(conn, "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: 2\r\n\r\nok") catch return;
            }
        }
    }
};

/// Switches protocols on `conn` with a valid RFC 6455 `Sec-WebSocket-Accept`, then says back all
/// it hears until the other side ends.
fn echoSocket(conn: Fd, key: [24]u8) void {
    var accept_buf: [28]u8 = undefined;
    const accept = boundary_mod.http1.webSocketAccept(&key, &accept_buf);
    var head_buf: [160]u8 = undefined;
    const head = std.fmt.bufPrint(&head_buf, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept}) catch return;
    sendAll(conn, head) catch return;
    var buf: [256]u8 = undefined;
    while (true) {
        const n = c.recv(conn, &buf, buf.len, 0);
        if (n <= 0) return;
        sendAll(conn, buf[0..@intCast(n)]) catch return;
    }
}

/// A forward of computer 7 to a `Recorder`, with its fake agent.
const GuardRig = struct {
    dir: daemon.lock.TestDir,
    ports: Ports,
    agent: FakeAgent,
    guest: Recorder,
    guest_port: u16,
    host_port: u16,
    next_id: u64,

    fn make(r: *GuardRig, greeting: ?[]const u8) !void {
        try r.makeWith(testing.allocator, greeting);
    }

    fn makeWith(r: *GuardRig, gpa: std.mem.Allocator, greeting: ?[]const u8) !void {
        r.next_id = 1;
        r.dir = try daemon.lock.TestDir.make();
        errdefer r.dir.remove();
        try r.ports.init(gpa, undefined, agentIn(&r.dir), 7);
        errdefer r.ports.closeAll();
        r.agent = .{ .fd = try io.socket.listen(r.ports.agentPath()) };
        errdefer sys.close(r.agent.fd);
        try r.agent.start();
        errdefer r.agent.stop();
        r.guest = .{ .fd = try bindLoopback(false, 0), .greeting = greeting };
        errdefer sys.close(r.guest.fd);
        var addr: c.sockaddr.in = undefined;
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.getsockname(r.guest.fd, @ptrCast(&addr), &len) != 0) return error.BindFailed;
        r.guest_port = std.mem.bigToNative(u16, addr.port);
        try r.guest.start();
        errdefer r.guest.stop();
        r.host_port = (try openFresh(&r.ports, &r.next_id, .forward, r.guest_port)).port;
    }

    fn destroy(r: *GuardRig) void {
        r.ports.closeAll();
        r.agent.stop();
        sys.close(r.agent.fd);
        r.guest.stop();
        sys.close(r.guest.fd);
        r.dir.remove();
    }

    /// Sends `parts` to the forward one write at a time, a moment apart, and reads the answer.
    fn send(r: *GuardRig, parts: []const []const u8, out: []u8) ![]const u8 {
        const fd = connectLoopback(r.host_port) orelse return error.Refused;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        for (parts, 0..) |p, i| {
            if (i > 0) sys.sleepMs(2);
            try sendAll(fd, p);
        }
        _ = c.shutdown(fd, c.SHUT.WR);
        const n = io.socket.recvFull(fd, out) catch 0;
        return out[0..n];
    }
};

test "forward guard: loopback names, and every name but the forward's own, are answered 421" {
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    var out: [4096]u8 = undefined;
    var req: [256]u8 = undefined;
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]", "LOCALHOST" }) |name| {
        const text = try std.fmt.bufPrint(&req, "GET /loopback-{s} HTTP/1.1\r\nHost: {s}:{d}\r\n\r\n", .{ name, name, rig.host_port });
        try testing.expect(std.mem.startsWith(u8, try rig.send(&.{text}, &out), "HTTP/1.1 421 "));
    }
    // Its own name, with or without its port, reaches the guest.
    const own = try std.fmt.bufPrint(&req, "GET /own HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ rig.guest_port, rig.host_port });
    try testing.expect(std.mem.startsWith(u8, try rig.send(&.{own}, &out), "HTTP/1.1 200 OK\r\n"));
    const bare = try std.fmt.bufPrint(&req, "GET /bare HTTP/1.1\r\nHost: {d}.c7.localhost\r\n\r\n", .{rig.guest_port});
    try testing.expect(std.mem.startsWith(u8, try rig.send(&.{bare}, &out), "HTTP/1.1 200 OK\r\n"));
    // Its own name at another port of the Mac is not its own.
    const elsewhere = try std.fmt.bufPrint(&req, "GET /elsewhere HTTP/1.1\r\nHost: {d}.c7.localhost:631\r\n\r\n", .{rig.guest_port});
    try testing.expect(std.mem.startsWith(u8, try rig.send(&.{elsewhere}, &out), "HTTP/1.1 421 "));
    try testing.expect(rig.guest.saw("GET /own "));
    try testing.expect(!rig.guest.saw("/loopback-"));
    try testing.expect(!rig.guest.saw("/elsewhere"));
}

test "forward guard: what a sandboxed frame of the forward's own page asks for passes, and a form another site's page posts does not" {
    const g: Guard = .{ .computer = 7, .guest_port = 3000, .host_port = 49200 };
    const Case = struct { method: []const u8 = "GET", extra: []const u8, want: ?[]const u8 = null };
    for ([_]Case{
        // `<iframe sandbox src="/frame">` in the page: the frame itself, then its style and image. A
        // sandboxed document has an origin of its own, so its requests say `cross-site`, and they
        // are the same, byte for byte, as those of another site's page that names no referrer.
        .{ .extra = "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: iframe\r\nReferer: http://3000.c7.localhost:49200/\r\n" },
        .{ .extra = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: style\r\n" },
        .{ .extra = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: image\r\n" },
        // A form is a navigation that names the origin of the page it is on.
        .{ .method = "POST", .extra = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\nOrigin: https://attacker.example\r\n", .want = "403 Forbidden" },
        .{ .method = "POST", .extra = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\nOrigin: null\r\n", .want = "403 Forbidden" },
    }) |case| {
        errdefer std.debug.print("case {s} {s}\n", .{ case.method, case.extra });
        var buf: [512]u8 = undefined;
        const head = try std.fmt.bufPrint(&buf, "{s} /x HTTP/1.1\r\nHost: 3000.c7.localhost:49200\r\n{s}\r\n", .{ case.method, case.extra });
        const got = refusal(head, g, &.{});
        if (case.want) |want| try testing.expectEqualStrings(want, got orelse "passed") else try testing.expectEqual(@as(?[]const u8, null), got);
    }
}

test "forward guard: any method, a head split across writes, and a guest that speaks first are held to it" {
    var rig: GuardRig = undefined;
    try rig.make("220 guest speaks first\r\n");
    defer rig.destroy();
    var out: [4096]u8 = undefined;
    // `fetch` sends a method as written: lowercase and one-letter methods are HTTP too.
    for ([_][]const u8{ "patch", "x", "M-SEARCH" }) |method| {
        var req: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&req, "{s} /evil-{s} HTTP/1.1\r\nHost: rebind.attacker.example:{d}\r\n\r\n", .{ method, method, rig.host_port });
        // What the guest said first is held, and only the refusal reaches the client.
        try testing.expect(std.mem.startsWith(u8, try rig.send(&.{text}, &out), "HTTP/1.1 421 "));
    }
    // A head written a few bytes at a time is read whole before it is decided.
    const got = try rig.send(&.{ "GE", "T /split HTTP/1.1\r\nHo", "st: rebind.attacker.example\r\n", "\r\n" }, &out);
    try testing.expect(std.mem.indexOf(u8, got, "HTTP/1.1 421 ") != null);
    // A request the guard lets through, sent once the guest spoke, does not reach it.
    var own_req: [256]u8 = undefined;
    const own = try std.fmt.bufPrint(&own_req, "GET /own HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ rig.guest_port, rig.host_port });
    try testing.expect(std.mem.startsWith(u8, try sendLate(rig.host_port, 50, own, &out), "HTTP/1.1 400 "));
    try testing.expect(!rig.guest.saw("/evil-"));
    try testing.expect(!rig.guest.saw("/split"));
    try testing.expect(!rig.guest.saw("/own"));
}

test "forward guard: a head that never ends within the bound is refused, and a long one is read to its Origin" {
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    var out: [4096]u8 = undefined;
    const path = try testing.allocator.alloc(u8, 70 * 1024);
    defer testing.allocator.free(path);
    @memset(path, 'a');
    // A cross-site WebSocket whose path pushes its Origin past 64 KiB.
    var host: [128]u8 = undefined;
    const ws_tail = try std.fmt.bufPrint(&host, " HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nOrigin: https://attacker.example\r\n\r\n", .{ rig.guest_port, rig.host_port });
    const got = try rig.send(&.{ "GET /ws-long-", path, ws_tail }, &out);
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 403 "));
    // A head past the bound, with no end in it, is refused whole.
    const huge = try testing.allocator.alloc(u8, 300 * 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'b');
    const too_long = try rig.send(&.{ "GET /huge-", huge }, &out);
    try testing.expect(std.mem.startsWith(u8, too_long, "HTTP/1.1 4"));
    try testing.expect(!rig.guest.saw("/ws-long-"));
    try testing.expect(!rig.guest.saw("/huge-"));
}

/// What the preview's proxy answers, request by request: the app's stand-in for it is held to the
/// same cases (`app/Tests/RavineAppTests/PreviewWebKitTests.swift`).
const preview_corpus = @embedFile("preview_corpus.json");

const PreviewCorpus = struct {
    about: []const u8,
    cases: []const Case,
    /// Those of a preview behind a key.
    keyed: []const Case,

    const Case = struct {
        name: []const u8,
        /// The heads a browser sends on one connection, each once the one before is answered.
        /// `{guest}` and `{host}` stand for the ports of the computer's one open forward, and in
        /// `keyed` `{key}` for the line that gives the preview's key, `{wrong}` for another's.
        sent: []const []const u8,
        /// The status of each answer.
        want: []const u16,
    };
};

/// `text` with the corpus's stand-ins for `rig`'s ports filled in.
fn filled(a: std.mem.Allocator, text: []const u8, rig: *const GuardRig) ![]const u8 {
    var port: [2][5]u8 = undefined;
    const guest = try std.fmt.bufPrint(&port[0], "{d}", .{rig.guest_port});
    const host = try std.fmt.bufPrint(&port[1], "{d}", .{rig.host_port});
    return std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, text, "{guest}", guest), "{host}", host);
}

/// The next reply's head on `fd`, up to its empty line and not past it.
fn replyHead(fd: Fd, buf: []u8) ![]const u8 {
    var got: usize = 0;
    while (!std.mem.endsWith(u8, buf[0..got], "\r\n\r\n")) : (got += 1) {
        if (got == buf.len) return error.TestUnexpectedResult;
        if (try io.socket.recvFull(fd, buf[got..][0..1]) != 1) return error.EndedBeforeItsReply;
    }
    return buf[0..got];
}

fn statusOf(head: []const u8) !u16 {
    if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/1.1 ")) return error.TestUnexpectedResult;
    return std.fmt.parseInt(u16, head[9..12], 10);
}

/// Sends `case` to the preview at `proxy` on one connection, and holds each answer to it.
fn expectCase(a: std.mem.Allocator, rig: *const GuardRig, proxy: u16, case: PreviewCorpus.Case, key: []const u8, wrong: []const u8) !void {
    try testing.expectEqual(case.sent.len, case.want.len);
    const fd = connectLoopback(proxy) orelse return error.Refused;
    defer sys.close(fd);
    io.socket.setTimeouts(fd, 5000);
    var buf: [1024]u8 = undefined;
    for (case.sent, case.want) |text, want| {
        const given = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try filled(a, text, rig), "{key}", key), "{wrong}", wrong);
        try sendAll(fd, given);
        try testing.expectEqual(want, try statusOf(try replyHead(fd, &buf)));
    }
}

test "a preview behind a key answers each request of the corpus as the app's stand-in does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    const preview = try openFreshKeyed(&rig.ports, &rig.next_id);
    const corpus = try std.json.parseFromSliceLeaky(PreviewCorpus, a, preview_corpus, .{});
    try testing.expect(corpus.keyed.len >= 10);
    const key = try authorization(a, "Basic", "ravine", &preview.key);
    const wrong = try authorization(a, "Basic", "ravine", &@as([64]u8, @splat('0')));
    for (corpus.keyed) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try expectCase(a, &rig, preview.port, case, key, wrong);
    }
    try testing.expect(rig.guest.saw("GET /page HTTP/1.1\r\n"));
    try testing.expect(!rig.guest.saw("/refused"));
}

test "a preview's tunnel to its computer's open port meets the forward's guard" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    const forward_id = rig.next_id - 1;
    const proxy = (try openFresh(&rig.ports, &rig.next_id, .preview, 0)).port;
    const corpus = try std.json.parseFromSliceLeaky(PreviewCorpus, a, preview_corpus, .{});
    var buf: [1024]u8 = undefined;
    for (corpus.cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try expectCase(a, &rig, proxy, case, "", "");
    }
    // What was refused never reached the guest, and what was not came as the page sent it.
    try testing.expect(rig.guest.saw("GET /page HTTP/1.1\r\n"));
    try testing.expect(!rig.guest.saw("/refused"));

    // A WebSocket passes both ways, and a close of the forward ends it.
    const socket = connectLoopback(proxy) orelse return error.Refused;
    defer sys.close(socket);
    io.socket.setTimeouts(socket, 5000);
    const connect = try filled(a, "CONNECT {guest}.c7.localhost:{host} HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n\r\n", &rig);
    try sendAll(socket, connect);
    try testing.expectEqual(@as(u16, 200), try statusOf(try replyHead(socket, &buf)));
    try sendAll(socket, try filled(a, "GET /socket HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\nOrigin: http://{guest}.c7.localhost:{host}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", &rig));
    try testing.expectEqual(@as(u16, 101), try statusOf(try replyHead(socket, &buf)));
    for ([_][]const u8{ "ping", "again" }) |text| {
        try sendAll(socket, text);
        try testing.expectEqual(text.len, try io.socket.recvFull(socket, buf[0..text.len]));
        try testing.expectEqualStrings(text, buf[0..text.len]);
    }
    rig.ports.close(forward_id);
    try expectEnd(socket);
    // The port is not open any more.
    const late = connectLoopback(proxy) orelse return error.Refused;
    defer sys.close(late);
    io.socket.setTimeouts(late, 5000);
    try sendAll(late, connect);
    try testing.expectEqual(@as(u16, 404), try statusOf(try replyHead(late, &buf)));
}

test "a preview hands a connection outside to the boundary with no read of it that waits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    var fake: FakeBoundary = .{};
    rig.ports.boundary = .{ .ctx = &fake, .connect_fn = FakeBoundary.connect, .refuse_fn = FakeBoundary.refuse };
    const preview = try openFreshKeyed(&rig.ports, &rig.next_id);
    const line = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n";
    const given = try std.fmt.allocPrint(a, "{s}{s}\r\n", .{ line, try authorization(a, "Basic", "ravine", &preview.key) });
    var buf: [1024]u8 = undefined;
    // With the key at once, and once asked for it, as WebKit gives it.
    for ([_]bool{ false, true }) |asked| {
        const fd = connectLoopback(preview.port) orelse return error.Refused;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        if (asked) {
            try sendAll(fd, line ++ "\r\n");
            try testing.expectEqual(@as(u16, 407), try statusOf(try replyHead(fd, &buf)));
        }
        try sendAll(fd, given);
        try testing.expectEqual("boundary".len, try io.socket.recvFull(fd, buf[0.."boundary".len]));
    }
    try testing.expectEqual(@as(u32, 2), fake.connects.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), fake.waiting.load(.monotonic));
}

test "a preview serves only who gives its key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    var fake: FakeBoundary = .{};
    rig.ports.boundary = .{ .ctx = &fake, .connect_fn = FakeBoundary.connect, .refuse_fn = FakeBoundary.refuse };
    const before = try openFreshKeyed(&rig.ports, &rig.next_id);
    rig.ports.close(before.id);
    const preview = try openFreshKeyed(&rig.ports, &rig.next_id);
    const good = try authorization(a, "Basic", "ravine", &preview.key);
    const line_end = good.len - 2;
    var wrong = preview.key;
    wrong[wrong.len - 1] = if (wrong[wrong.len - 1] == '0') '1' else '0';
    const strangers = [_][]const u8{
        "",
        try authorization(a, "Basic", "ravine", &wrong),
        // Cut in the key, and in its base64 text; and with more after it.
        try authorization(a, "Basic", "ravine", preview.key[0..63]),
        try std.fmt.allocPrint(a, "{s}\r\n", .{good[0 .. line_end - 4]}),
        try std.fmt.allocPrint(a, "{s}AAAA\r\n", .{good[0..line_end]}),
        try authorization(a, "Basic", "ravine", ""),
        try authorization(a, "Basic", "Ravine", &preview.key),
        try authorization(a, "Bearer", "ravine", &preview.key),
        try authorization(a, "Basic", "ravine", &before.key),
        // Twice; folded; and as a header of another name.
        try std.fmt.allocPrint(a, "{s}{s}", .{ good, good }),
        try std.fmt.allocPrint(a, "{s}Proxy-Authorization : Basic x\r\n", .{good}),
        try std.fmt.allocPrint(a, "{s}\r\n x\r\n", .{good[0..line_end]}),
        try std.fmt.allocPrint(a, "Proxy-Authorization: Basic\r\n {s}", .{good["Proxy-Authorization: Basic ".len..]}),
        good["Proxy-".len..],
        try std.fmt.allocPrint(a, "X: 1\r\n {s}", .{good}),
        "Proxy-Authorization:\r\n",
    };
    const asked = [_][]const u8{
        "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n",
        "CONNECT {guest}.c7.localhost:{host} HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n",
        "GET http://{guest}.c7.localhost:{host}/refused HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n",
        "GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n",
        "GET /refused HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n",
    };
    var buf: [1024]u8 = undefined;
    for (asked) |text| for (strangers) |given| {
        const head = try std.fmt.allocPrint(a, "{s}{s}\r\n", .{ try filled(a, text, &rig), given });
        errdefer std.debug.print("served: {s}\n", .{head});
        const fd = connectLoopback(preview.port) orelse return error.Refused;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        // A `CONNECT` may be sent once more on its connection, and no request a third time.
        const tries: usize = if (std.mem.startsWith(u8, text, "CONNECT ")) 2 else 1;
        for (0..tries) |i| {
            try sendAll(fd, head);
            const reply = try replyHead(fd, &buf);
            try testing.expectEqual(@as(u16, 407), try statusOf(reply));
            try testing.expect(std.mem.indexOf(u8, reply, "\r\nProxy-Authenticate: Basic realm=\"Ravine preview\"\r\nContent-Length: 0\r\n") != null);
            try testing.expectEqual(i + 1 == tries, std.mem.indexOf(u8, reply, "\r\nConnection: close\r\n") != null);
        }
        try testing.expectEqual(@as(usize, 0), try io.socket.recvFull(fd, buf[0..1]));
    };
    // Nor is one told that its head has no end.
    var out: [1024]u8 = undefined;
    const endless = "GET http://example.com/ HTTP/1.1\r\nX: " ++ @as([head_max]u8, @splat('a'));
    try testing.expect(std.mem.startsWith(u8, try exchange(preview.port, endless, &out), "HTTP/1.1 407 "));
    try testing.expectEqual(@as(u32, 0), fake.connects.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), fake.refused.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), rig.agent.dials.load(.monotonic));

    // Who gives it is served each of them, however the scheme is written.
    for (asked, [_][]const u8{ "boundary", "HTTP/1.1 200 ", "HTTP/1.1 200 ", "HTTP/1.1 403 ", "HTTP/1.1 400 " }) |text, want| {
        const given = try authorization(a, "bAsIc", "ravine", &preview.key);
        const got = try exchange(preview.port, try std.fmt.allocPrint(a, "{s}{s}\r\n", .{ try filled(a, text, &rig), given }), &out);
        try testing.expect(std.mem.startsWith(u8, got, want));
    }
    try testing.expectEqual(@as(u32, 1), fake.connects.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), fake.refused.load(.monotonic));
}

test "a preview asks WebKit for its key on the connection its CONNECT came on, for as long as one head may take" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    const preview = try openFreshKeyed(&rig.ports, &rig.next_id);
    var buf: [1024]u8 = undefined;
    // The two heads as WebKit sends them on macOS 27.2.
    const line = "CONNECT {guest}.c7.localhost:{host} HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n";
    const first = try filled(a, line ++ "Proxy-Connection: keep-alive\r\nConnection: keep-alive\r\n\r\n", &rig);
    const second = try std.fmt.allocPrint(a, "{s}Connection: keep-alive\r\n{s}Proxy-Connection: keep-alive\r\n\r\n", .{ try filled(a, line, &rig), try authorization(a, "Basic", "ravine", &preview.key) });
    {
        const fd = connectLoopback(preview.port) orelse return error.Refused;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        for ([_][]const u8{ first, second, try filled(a, "GET /page HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n\r\n", &rig) }, [_]u16{ 407, 200, 200 }) |text, want| {
            try sendAll(fd, text);
            try testing.expectEqual(want, try statusOf(try replyHead(fd, &buf)));
        }
        try testing.expect(rig.guest.saw("GET /page "));
        // The key went no further than the proxy.
        try testing.expect(!rig.guest.saw("Proxy-Authorization"));
    }
    // One that is asked and says nothing more is gone at the end of the time its first head had: what
    // a head may take is far longer by the time the second is waited for.
    rig.ports.head_timeout_ms = 2000;
    const fd = connectLoopback(preview.port) orelse return error.Refused;
    defer sys.close(fd);
    io.socket.setTimeouts(fd, 20_000);
    try sendAll(fd, first);
    try testing.expectEqual(@as(u16, 407), try statusOf(try replyHead(fd, &buf)));
    rig.ports.head_timeout_ms = 600_000;
    try testing.expectEqual(@as(usize, 0), try io.socket.recvFull(fd, buf[0..1]));
}

test "a preview's key is one for each opening, and says so again while it lasts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    const preview = try openFreshKeyed(&rig.ports, &rig.next_id);
    for (preview.key) |ch| try testing.expect(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'));
    try testing.expectEqualStrings(&preview.key, &try rig.ports.openKeyedPreview(preview.id, preview.port));
    // Opened with a key, it is not the preview with none that the same id asks for: it stays as it
    // is, and so does one opened with none.
    try testing.expectError(error.InUse, rig.ports.open(preview.id, .preview, 0, preview.port));
    var out: [1024]u8 = undefined;
    const page = "GET http://{guest}.c7.localhost:{host}/page HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n";
    const keyless = try std.fmt.allocPrint(a, "{s}\r\n", .{try filled(a, page, &rig)});
    const old = try std.fmt.allocPrint(a, "{s}{s}\r\n", .{ try filled(a, page, &rig), try authorization(a, "Basic", "ravine", &preview.key) });
    try testing.expect(std.mem.startsWith(u8, try exchange(preview.port, keyless, &out), "HTTP/1.1 407 "));
    try testing.expect(std.mem.startsWith(u8, try exchange(preview.port, old, &out), "HTTP/1.1 200 "));
    rig.ports.close(preview.id);
    // Whoever takes the port next asks for another key.
    const next = nextId(&rig.next_id);
    const other = try rig.ports.openKeyedPreview(next, preview.port);
    try testing.expect(!std.mem.eql(u8, &preview.key, &other));
    try testing.expect(std.mem.startsWith(u8, try exchange(preview.port, old, &out), "HTTP/1.1 407 "));
    rig.ports.close(next);
    const open = try openFresh(&rig.ports, &rig.next_id, .preview, 0);
    try testing.expectError(error.InUse, rig.ports.openKeyedPreview(open.id, open.port));
    try testing.expect(std.mem.startsWith(u8, try exchange(open.port, keyless, &out), "HTTP/1.1 200 "));
}

test "a request by its whole URL reaches the guest without the preview's key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    const preview = try openFreshKeyed(&rig.ports, &rig.next_id);
    var out: [1024]u8 = undefined;
    const given = try authorization(a, "Basic", "ravine", &preview.key);
    const text = try std.fmt.allocPrint(a, "{s}{s}Accept: text/html\r\n\r\n", .{ try filled(a, "GET http://{guest}.c7.localhost:{host}/page HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n", &rig), given });
    try testing.expect(std.mem.startsWith(u8, try exchange(preview.port, text, &out), "HTTP/1.1 200 "));
    try testing.expect(rig.guest.saw("GET /page HTTP/1.1\r\n"));
    try testing.expect(rig.guest.saw("\r\nAccept: text/html\r\n"));
    try testing.expect(!rig.guest.saw("Authorization"));
    const key_text = given["Proxy-Authorization: Basic ".len .. given.len - 2];
    try testing.expect(!rig.guest.saw(key_text));
    // One whose first byte comes alone reads as a `CONNECT` may begin: its head goes to nobody either.
    const fd = connectLoopback(preview.port) orelse return error.Refused;
    defer sys.close(fd);
    io.socket.setTimeouts(fd, 5000);
    const copy = try std.fmt.allocPrint(a, "{s}{s}Content-Length: 1024\r\n\r\n" ++ @as([1024]u8, @splat('B')), .{ try filled(a, "COPY http://{guest}.c7.localhost:{host}/copy HTTP/1.1\r\nHost: {guest}.c7.localhost:{host}\r\n", &rig), given });
    try sendAll(fd, copy[0..1]);
    sys.sleepMs(100);
    try sendAll(fd, copy[1..]);
    try testing.expectEqual(@as(u16, 200), try statusOf(try replyHead(fd, &out)));
    // Its body reached the guest whole, and nothing before it.
    for (0..500) |_| {
        if (rig.guest.saw("\r\n\r\n" ++ @as([1024]u8, @splat('B')))) break;
        sys.sleepMs(10);
    }
    try testing.expect(rig.guest.saw("COPY /copy HTTP/1.1\r\n") and rig.guest.saw("\r\n\r\n" ++ @as([1024]u8, @splat('B'))));
    try testing.expect(!rig.guest.saw("COPY http://") and !rig.guest.saw(key_text));
}

test "forward guard: a page of the same computer reaches another of its ports, and nothing else does" {
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    // The computer's front end, forwarded on another Mac port.
    const front_host = (try openFresh(&rig.ports, &rig.next_id, .forward, 5173)).port;
    var out: [4096]u8 = undefined;
    var req: [512]u8 = undefined;
    const same = try std.fmt.bufPrint(&req, "POST /api-same HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nOrigin: http://5173.c7.localhost:{d}\r\nContent-Length: 0\r\n\r\n", .{ rig.guest_port, rig.host_port, front_host });
    try testing.expect(std.mem.startsWith(u8, try rig.send(&.{same}, &out), "HTTP/1.1 200 OK\r\n"));
    const origins = [_][]const u8{ "http://5173.c8.localhost", "https://attacker.example", "null", "http://localhost", "http://127.0.0.1" };
    for (origins) |o| {
        const text = try std.fmt.bufPrint(&req, "POST /api-other HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nOrigin: {s}:{d}\r\nContent-Length: 0\r\n\r\n", .{ rig.guest_port, rig.host_port, o, front_host });
        try testing.expect(std.mem.startsWith(u8, try rig.send(&.{text}, &out), "HTTP/1.1 403 "));
    }
    // The same computer's name at a Mac port none of its forwards holds is not its page.
    const stray = try std.fmt.bufPrint(&req, "POST /api-other HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nOrigin: http://5173.c7.localhost:631\r\nContent-Length: 0\r\n\r\n", .{ rig.guest_port, rig.host_port });
    try testing.expect(std.mem.startsWith(u8, try rig.send(&.{stray}, &out), "HTTP/1.1 403 "));
    try testing.expect(rig.guest.saw("/api-same"));
    try testing.expect(!rig.guest.saw("/api-other"));
}

test "the preview tunnels a CONNECT to an open forward's address, and holds what is inside to its guard" {
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    const proxy = (try openFresh(&rig.ports, &rig.next_id, .preview, 0)).port;
    const established = "HTTP/1.1 200 Connection established\r\n\r\n";
    var out: [4096]u8 = undefined;
    var buf: [1024]u8 = undefined;
    const Case = struct { path: []const u8, host: []const u8, more: []const u8 = "", reply: []const u8 };
    var own_buf: [64]u8 = undefined;
    const own = try std.fmt.bufPrint(&own_buf, "{d}.c7.localhost:{d}", .{ rig.guest_port, rig.host_port });
    // WebKit asks for a page at `http://` this way too: a CONNECT, then the request in the tunnel.
    for ([_]Case{
        .{ .path = "/page", .host = own, .reply = "HTTP/1.1 200 OK\r\n" },
        .{ .path = "/rebound", .host = "evil.example", .reply = "HTTP/1.1 421 " },
        .{ .path = "/crossed", .host = own, .more = "Origin: https://attacker.example\r\n", .reply = "HTTP/1.1 403 " },
    }) |case| {
        const req = try std.fmt.bufPrint(&buf, "CONNECT {s} HTTP/1.1\r\nHost: {s}\r\nProxy-Connection: keep-alive\r\n\r\nGET {s} HTTP/1.1\r\nHost: {s}\r\n{s}\r\n", .{ own, own, case.path, case.host, case.more });
        const got = try exchange(proxy, req, &out);
        try testing.expect(std.mem.startsWith(u8, got, established));
        try testing.expect(std.mem.startsWith(u8, got[established.len..], case.reply));
        try testing.expectEqual(std.mem.eql(u8, case.path, "/page"), rig.guest.saw(case.path));
    }
    // The name at a Mac port that is not its forward's, and a port with no forward, get no tunnel.
    const wrong_port = try std.fmt.bufPrint(&buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\n\r\n", .{ rig.guest_port, otherPort(rig.host_port, 1) });
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, wrong_port, &out), "HTTP/1.1 404 "));
    const no_forward = try std.fmt.bufPrint(&buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\n\r\n", .{ otherPort(rig.guest_port, 1), rig.host_port });
    try testing.expect(std.mem.startsWith(u8, try exchange(proxy, no_forward, &out), "HTTP/1.1 404 "));
}

test "forward guard: a second request on a kept-alive connection never reaches the guest unchecked" {
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    var out: [4096]u8 = undefined;
    var req: [512]u8 = undefined;
    const two = try std.fmt.bufPrint(&req, "GET /first HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\nGET /second HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nOrigin: https://attacker.example\r\n\r\n", .{ rig.guest_port, rig.host_port, rig.guest_port, rig.host_port });
    const got = try rig.send(&.{two}, &out);
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(rig.guest.saw("GET /first "));
    try testing.expect(!rig.guest.saw("/second"));
}

/// Connects to the forward, says nothing for `wait_ms`, then sends `text`, ends its side and
/// reads the answer to its end.
fn sendLate(port: u16, wait_ms: u32, text: []const u8, out: []u8) ![]const u8 {
    const fd = connectLoopback(port) orelse return error.Refused;
    defer sys.close(fd);
    io.socket.setTimeouts(fd, 5000);
    sys.sleepMs(wait_ms);
    try sendAll(fd, text);
    _ = c.shutdown(fd, c.SHUT.WR);
    const n = io.socket.recvFull(fd, out) catch 0;
    return out[0..n];
}

test "forward guard: a guest that greets with an HTTP reply never reaches a client that has not spoken" {
    const greetings = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nowned",
        "\r\n hTtP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nowned",
    };
    const Runner = struct {
        greeting: []const u8,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.err = e;
            };
        }

        fn runInner(self: *@This()) !void {
            var dbg: std.heap.DebugAllocator(.{}) = .init;
            defer if (dbg.deinit() == .leak) {
                self.err = error.MemoryLeak;
            };
            var rig: GuardRig = undefined;
            try rig.makeWith(dbg.allocator(), self.greeting);
            defer rig.destroy();
            rig.ports.greeting_grace_ms = 50;
            var out: [4096]u8 = undefined;
            var req: [256]u8 = undefined;
            const loopback = try std.fmt.bufPrint(&req, "GET /x HTTP/1.1\r\nHost: localhost:{d}\r\n\r\n", .{rig.host_port});
            // A preconnected socket: the browser sends its request a moment after it connected,
            // before and after the guest's greeting could have been passed on.
            for (0..10) |i| {
                const got = try sendLate(rig.host_port, if (i % 2 == 0) 10 else 90, loopback, &out);
                try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 421 "));
                try testing.expect(std.mem.indexOf(u8, got, "owned") == null);
                try testing.expect(std.ascii.findIgnoreCase(got, "200 OK") == null);
            }
            // Its own name passes the guard, but a server that spoke first is no HTTP server.
            var own_req: [256]u8 = undefined;
            const own = try std.fmt.bufPrint(&own_req, "GET /own HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ rig.guest_port, rig.host_port });
            const got = try sendLate(rig.host_port, 50, own, &out);
            try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 400 "));
            try testing.expect(std.mem.indexOf(u8, got, "owned") == null);
            try testing.expect(!rig.guest.saw("/own"));
        }
    };
    var runners: [greetings.len]Runner = undefined;
    var threads: [greetings.len]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |*t| t.join();
    for (greetings, 0..) |greeting, i| {
        runners[i] = .{ .greeting = greeting };
        threads[i] = try std.Thread.spawn(.{}, Runner.run, .{&runners[i]});
        spawned += 1;
    }
    for (threads[0..spawned]) |*t| t.join();
    spawned = 0;
    for (runners) |r| if (r.err) |e| return e;
}

test "a guest's first words are a reply when they hold HTTP anywhere or start with ICY" {
    try testing.expectEqual(Greeting.reply, classifyGreeting("HTTP/1.1 200 OK\r\n", true));
    try testing.expectEqual(Greeting.reply, classifyGreeting("\r\n hTtP/1.0 200 OK", true));
    try testing.expectEqual(Greeting.reply, classifyGreeting("xyz HTTP/1.1 200", false));
    try testing.expectEqual(Greeting.reply, classifyGreeting(" icy 200 OK", true));
    // `ICY ` reads as a reply only at the start of what the client gets.
    try testing.expectEqual(Greeting{ .safe = 11 }, classifyGreeting("policy ok\r\n", false));
    try testing.expectEqual(Greeting{ .safe = 21 }, classifyGreeting("SSH-2.0-OpenSSH_9.6\r\n", true));
    // Blanks, or the start of `ICY ` or `HTTP`, wait for what comes next.
    try testing.expectEqual(Greeting{ .safe = 0 }, classifyGreeting("\r\n ", true));
    try testing.expectEqual(Greeting{ .safe = 0 }, classifyGreeting(" Ic", true));
    try testing.expectEqual(Greeting{ .safe = 0 }, classifyGreeting("hT", true));
    try testing.expectEqual(Greeting{ .safe = 4 }, classifyGreeting("220 htt", true));
}

test "forward guard: a guest's greeting that is no reply reaches a client that waits for it, or that speaks first" {
    const banner = "SSH-2.0-OpenSSH_9.6\r\n";
    var rig: GuardRig = undefined;
    try rig.make(banner);
    defer rig.destroy();
    rig.ports.greeting_grace_ms = 40;
    // A client that waits for the server's greeting gets it, then speaks.
    {
        const fd = connectLoopback(rig.host_port) orelse return error.Refused;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        var out: [256]u8 = undefined;
        var got: usize = 0;
        while (got < banner.len) {
            const n = (try io.socket.recvSome(fd, out[got..])) orelse return error.TimedOut;
            if (n == 0) break;
            got += n;
        }
        try testing.expectEqualStrings(banner, out[0..got]);
        try sendAll(fd, "SSH-2.0-client\r\n");
        _ = c.shutdown(fd, c.SHUT.WR);
        _ = io.socket.recvFull(fd, &out) catch 0;
    }
    try testing.expect(rig.guest.saw("SSH-2.0-client\r\n"));
    // A client that speaks first gets the greeting once its bytes are not HTTP.
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings(banner, try rig.send(&.{"SSH-2.0-first\r\n"}, &out));
    try testing.expect(rig.guest.saw("SSH-2.0-first\r\n"));
}

test "forward guard: a client that never speaks holds its connection no longer than a head may take" {
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    rig.ports.head_timeout_ms = 200;
    const fd = connectLoopback(rig.host_port) orelse return error.Refused;
    defer sys.close(fd);
    io.socket.setTimeouts(fd, rig.ports.head_timeout_ms + 5000);
    const start = nowMs();
    var out: [64]u8 = undefined;
    const n = try io.socket.recvFull(fd, &out);
    // Closed without a word, at the bound, and not by the client's own timeout.
    try testing.expectEqual(@as(usize, 0), n);
    const elapsed = nowMs() - start;
    try testing.expect(elapsed >= 150);
    try testing.expect(elapsed < 1500);
}

/// The two ends of an exchange under test: `client` and `server` are what the browser and the
/// program inside hold, `mac` and `guest` what the forward does.
const Ends = struct {
    client: Fd,
    mac: Fd,
    guest: Fd,
    server: Fd,
    /// How long the program may take nothing of the body.
    send_ms: u32 = send_timeout_ms,
    /// How long an exchange one side of which ended may stay quiet.
    half_open_ms: u32 = half_open_ms,
    /// Total time allowed for the guest's reply head.
    reply_head_ms: u32 = reply_head_ms,

    /// As `make`, the client on TCP as a real one is: what its own side holds comes before its end.
    fn makeTcp() anyerror!Ends {
        const client = try tcpPair();
        var b: [2]Fd = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &b) != 0) return error.SocketPairFailed;
        for (b) |fd| setBlocking(fd);
        return .{ .client = client[0], .mac = client[1], .guest = b[0], .server = b[1] };
    }

    fn make() anyerror!Ends {
        var a: [2]Fd = undefined;
        var b: [2]Fd = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &a) != 0) return error.SocketPairFailed;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &b) != 0) return error.SocketPairFailed;
        for ([_]Fd{ a[0], a[1], b[0], b[1] }) |fd| setBlocking(fd);
        return .{ .client = a[0], .mac = a[1], .guest = b[0], .server = b[1] };
    }

    fn exchange(e: *const Ends, body_len: usize, head_ms: u32) void {
        e.exchangeFrom("", body_len, head_ms);
    }

    /// As `exchange`, the body's first bytes, `early`, read with the request's head.
    fn exchangeFrom(e: *const Ends, early: []const u8, body_len: usize, head_ms: u32) void {
        var up: Lane = undefined;
        up.setBody(e.mac, e.guest, early, body_len);
        up.send_ms = e.send_ms;
        up.half_open_ms = e.half_open_ms;
        up.reply_head_ms = e.reply_head_ms;
        Forward.finishExchange(&up, head_ms, .{});
        sys.close(e.mac);
        sys.close(e.guest);
    }

    fn both(e: *const Ends) void {
        pump(e.mac, e.guest);
        sys.close(e.mac);
        sys.close(e.guest);
    }

    fn write(fd: Fd, bytes: []const u8) void {
        sendAll(fd, bytes) catch |err| switch (err) {
            // A reader that ended early is what some tests are for.
            error.SendFailed => {},
        };
    }

    /// As `write`, then ends the writing: with neither side ended, a bridge goes on.
    fn writeEnd(fd: Fd, bytes: []const u8) void {
        write(fd, bytes);
        _ = c.shutdown(fd, c.SHUT.WR);
    }

    /// Sends back what it reads, once `head` went ahead of it, until `len` bytes came.
    fn echo(fd: Fd, head: []const u8, len: usize) void {
        defer sys.close(fd);
        sendAll(fd, head) catch return;
        var buf: [16 * 1024]u8 = undefined;
        var left = len;
        while (left > 0) {
            const n = c.recv(fd, &buf, @min(buf.len, left), 0);
            if (n <= 0) return;
            sendAll(fd, buf[0..@intCast(n)]) catch return;
            left -= @intCast(n);
        }
    }
};

test "a program that refuses an upload before it read it all has its answer passed on" {
    const e = try Ends.make();
    defer sys.close(e.client);
    const body_len = 4 << 20;
    const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, body_len, 5000 });
    defer relay.join();
    const Refuser = struct {
        fn run(fd: Fd) void {
            var some: [1024]u8 = undefined;
            _ = io.socket.recvFull(fd, &some) catch 0;
            sendAll(fd, "HTTP/1.1 413 Content Too Large\r\nContent-Length: 7\r\n\r\ntoo big") catch return;
            sys.close(fd);
        }
    };
    const server = try std.Thread.spawn(.{}, Refuser.run, .{e.server});
    defer server.join();
    const body = try testing.allocator.alloc(u8, body_len);
    defer testing.allocator.free(body);
    @memset(body, 'b');
    const upload = try std.Thread.spawn(.{}, Ends.write, .{ e.client, body });
    defer upload.join();
    io.socket.setTimeouts(e.client, 10_000);
    var got: [256]u8 = undefined;
    const n = try recvToEnd(e.client, &got);
    try testing.expectEqualStrings("HTTP/1.1 413 Content Too Large\r\nContent-Length: 7\r\nConnection: close\r\n\r\ntoo big", got[0..n]);
}

test "a program that answers an upload while it reads it is relayed both ways at once" {
    try echoedWhole("HTTP/1.1 200 OK\r\nContent-Length: 4194304");
    // `req.pipe(res)` says no length: its reply ends with the connection.
    try echoedWhole("HTTP/1.1 200 OK\r\nX-Of: pipe");
}

/// Sends 4 MiB to a program that answers `head` and then what it reads, as it reads it.
fn echoedWhole(comptime head: []const u8) !void {
    const e = try Ends.make();
    defer sys.close(e.client);
    const body_len = 4 << 20;
    const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, body_len, 5000 });
    defer relay.join();
    const server = try std.Thread.spawn(.{}, Ends.echo, .{ e.server, head ++ "\r\n\r\n", @as(usize, body_len) });
    defer server.join();
    const body = try testing.allocator.alloc(u8, body_len);
    defer testing.allocator.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 31);
    const upload = try std.Thread.spawn(.{}, Ends.write, .{ e.client, body });
    defer upload.join();
    io.socket.setTimeouts(e.client, 10_000);
    const want = head ++ "\r\nConnection: close\r\n\r\n";
    const got = try testing.allocator.alloc(u8, want.len + body_len + 1);
    defer testing.allocator.free(got);
    const n = try recvToEnd(e.client, got);
    try testing.expectEqual(want.len + body_len, n);
    try testing.expectEqualStrings(want, got[0..want.len]);
    try testing.expect(std.mem.eql(u8, body, got[want.len..n]));
}

test "an interim answer reaches a client that waits for it before its body, and is not the reply" {
    const e = try Ends.make();
    defer sys.close(e.client);
    const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, 5, 2000 });
    defer relay.join();
    const Server = struct {
        fn run(fd: Fd) void {
            defer sys.close(fd);
            sendAll(fd, "HTTP/1.1 100 Continue\r\n\r\n") catch return;
            var body: [5]u8 = undefined;
            if ((io.socket.recvFull(fd, &body) catch 0) != 5) return;
            sendAll(fd, "HTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\nHTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: 5\r\n\r\n") catch return;
            sendAll(fd, &body) catch return;
            // The program keeps its connection open: the reply's length ends it.
            _ = io.socket.recvFull(fd, &body) catch 0;
        }
    };
    const server = try std.Thread.spawn(.{}, Server.run, .{e.server});
    defer server.join();
    io.socket.setTimeouts(e.client, 5000);
    const first = "HTTP/1.1 100 Continue\r\n\r\n";
    var got: [256]u8 = undefined;
    try testing.expectEqual(first.len, try recvToEnd(e.client, got[0..first.len]));
    try testing.expectEqualStrings(first, got[0..first.len]);
    try sendAll(e.client, "hello");
    const n = try recvToEnd(e.client, &got);
    try testing.expectEqualStrings("HTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", got[0..n]);
}

test "an upload goes on to a program that answered it before it read it" {
    const e = try Ends.make();
    defer sys.close(e.client);
    const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, 5, 5000 });
    defer relay.join();
    defer sys.close(e.server);
    try sendAll(e.server, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    const reply = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    for ([_]Fd{ e.client, e.server }) |fd| io.socket.setTimeouts(fd, 5000);
    var got: [256]u8 = undefined;
    try testing.expectEqual(reply.len, try recvToEnd(e.client, got[0..reply.len]));
    try testing.expectEqualStrings(reply, got[0..reply.len]);
    // The whole reply is with the client, and none of the body was sent yet.
    Ends.write(e.client, "hel");
    try testing.expectEqual(@as(usize, 3), try recvToEnd(e.server, got[0..3]));
    Ends.write(e.client, "lo");
    try testing.expectEqual(@as(usize, 2), try recvToEnd(e.server, got[3..5]));
    try testing.expectEqualStrings("hello", got[0..5]);
}

/// Whether a `Connection` header of `head` says that the connection closes.
fn saysClose(head: []const u8) bool {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |h| {
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, h[0..colon], " \t"), "connection")) continue;
        var options = std.mem.splitScalar(u8, h[colon + 1 ..], ',');
        while (options.next()) |o| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, o, " \t"), "close")) return true;
    }
    return false;
}

/// A program that answers as Node's own server does: its reply says `Connection: close` when the
/// request asks for it. The whole reply goes before any of the body is read, and the connection ends
/// once the body came.
const NodeLike = struct {
    fd: Fd,
    reply: []const u8,
    /// The reply says no length: the program ends its writing after it, and reads on.
    ends_writing: bool = false,
    /// What the program does between its reply and its first read of the body.
    pause_ms: u32 = 0,
    body_len: usize,
    asked_close: bool = false,
    /// What came of the body, and whether each byte was the one sent.
    got: usize = 0,
    same: bool = true,
    /// Why it stopped before the whole body came.
    stopped: ?anyerror = null,

    fn byteAt(i: usize) u8 {
        return @truncate(i *% 31 +% i / 251);
    }

    fn serve(n: *NodeLike) void {
        n.serveOne() catch |err| {
            n.stopped = err;
        };
    }

    fn serveOne(n: *NodeLike) !void {
        if (!try io.socket.pollReadable(n.fd, 5000)) return error.NoRequest;
        const conn = try io.socket.acceptNext(n.fd) orelse return error.NoRequest;
        defer sys.close(conn);
        setBlocking(conn);
        var buf: [64 * 1024]u8 = undefined;
        var have: usize = 0;
        const head_end = while (true) {
            if (std.mem.indexOf(u8, buf[0..have], "\r\n\r\n")) |at| break at + 4;
            have += try n.more(conn, buf[have..]);
        };
        n.asked_close = saysClose(buf[0..head_end]);
        var out: [256]u8 = undefined;
        const at = std.mem.indexOf(u8, n.reply, "\r\n\r\n") orelse return error.BadReply;
        try sendAll(conn, try std.fmt.bufPrint(&out, "{s}\r\nConnection: {s}{s}", .{ n.reply[0..at], if (n.asked_close) "close" else "keep-alive", n.reply[at..] }));
        if (n.ends_writing) _ = c.shutdown(conn, c.SHUT.WR);
        sys.sleepMs(n.pause_ms);
        n.take(buf[head_end..have]);
        while (n.got < n.body_len) n.take(buf[0..try n.more(conn, &buf)]);
    }

    fn more(_: *NodeLike, conn: Fd, buf: []u8) !usize {
        if (!try io.socket.pollReadable(conn, 5000)) return error.TimedOut;
        const n = try io.socket.recvSome(conn, buf) orelse return 0;
        return if (n == 0) error.Ended else n;
    }

    fn take(n: *NodeLike, bytes: []const u8) void {
        for (bytes, n.got..) |b, i| n.same = n.same and b == byteAt(i);
        n.got += bytes.len;
    }
};

test "an upload goes on to a program whose whole reply says that the connection closes, as a forward asks it to" {
    var rig: GuardRig = undefined;
    try rig.make(null);
    defer rig.destroy();
    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const guest_port = std.mem.bigToNative(u16, addr.port);
    const forward = (try openFresh(&rig.ports, &rig.next_id, .forward, guest_port)).port;
    const preview = (try openFresh(&rig.ports, &rig.next_id, .preview, 0)).port;
    const Case = struct { reply: []const u8, body: usize, ends_writing: bool = false, pause_ms: u32 = 0 };
    for ([_]Case{
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", .body = 1000 },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", .body = 3_000_000 },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", .body = 1000 },
        .{ .reply = "HTTP/1.1 200 OK\r\nX-Of: no-length\r\n\r\nok", .body = 1000, .ends_writing = true },
        // More than waits anywhere on the way, for a program slow to begin.
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", .body = 3_000_000, .pause_ms = 2500 },
    }) |case| for ([_]Kind{ .forward, .preview }) |kind| {
        errdefer std.debug.print("case {t}, {d} bytes, {s}\n", .{ kind, case.body, case.reply });
        var program: NodeLike = .{ .fd = listener, .reply = case.reply, .ends_writing = case.ends_writing, .pause_ms = case.pause_ms, .body_len = case.body };
        const thread = try std.Thread.spawn(.{}, NodeLike.serve, .{&program});
        var joined = false;
        defer if (!joined) thread.join();
        {
            const fd = connectLoopback(switch (kind) {
                .forward => forward,
                .preview => preview,
            }) orelse return error.Refused;
            defer sys.close(fd);
            io.socket.setTimeouts(fd, 5000);
            var hb: [512]u8 = undefined;
            var tb: [64]u8 = undefined;
            const target = switch (kind) {
                .forward => "/up",
                .preview => try std.fmt.bufPrint(&tb, "http://{d}.c7.localhost:{d}/up", .{ guest_port, forward }),
            };
            try sendAll(fd, try std.fmt.bufPrint(&hb, "POST {s} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nContent-Length: {d}\r\n\r\n", .{ target, guest_port, forward, case.body }));
            // The whole reply is here before any of the body leaves.
            const at = std.mem.indexOf(u8, case.reply, "\r\n\r\n") orelse return error.TestUnexpectedResult;
            var wb: [256]u8 = undefined;
            const want = try std.fmt.bufPrint(&wb, "{s}\r\nConnection: close{s}", .{ case.reply[0..at], case.reply[at..] });
            var got: [256]u8 = undefined;
            try testing.expectEqual(want.len, try io.socket.recvFull(fd, got[0..want.len]));
            try testing.expectEqualStrings(want, got[0..want.len]);
            const body = try testing.allocator.alloc(u8, case.body);
            defer testing.allocator.free(body);
            for (body, 0..) |*b, i| b.* = NodeLike.byteAt(i);
            const half = case.body / 2;
            Ends.write(fd, body[0..half]);
            sys.sleepMs(150);
            Ends.write(fd, body[half..]);
            thread.join();
            joined = true;
        }
        if (program.stopped) |err| return err;
        try testing.expect(program.asked_close and program.same);
        try testing.expectEqual(case.body, program.got);
    };
}

test "a client slow to read gets the whole of a reply whose head came with its first bytes" {
    const e = try Ends.make();
    defer sys.close(e.client);
    // The client's side is full of what it did not read yet.
    try io.socket.setNonBlocking(e.mac);
    var filler: usize = 0;
    const block: [512]u8 = @splat('f');
    while (true) {
        const n = try io.socket.sendSome(e.mac, &block);
        if (n == 0) break;
        filler += n;
    }
    // A head long enough that the room it needs is the room a socket waits for before it takes any.
    const pad: [6000]u8 = @splat('p');
    const head = "HTTP/1.1 200 OK\r\nX-Pad: " ++ pad ++ "\r\nContent-Length: 4096";
    const want = head ++ "\r\nConnection: close\r\n\r\n" ++ @as([4096]u8, @splat('b'));
    const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, 0, 5000 });
    defer relay.join();
    defer sys.close(e.server);
    const sent = head ++ "\r\n\r\n" ++ @as([4096]u8, @splat('b'));
    {
        const server = try std.Thread.spawn(.{}, Ends.write, .{ e.server, sent });
        server.join();
    }
    // The relay has the head and the first bytes, and tried to hand them on with no room for one: the
    // client reads nothing before that.
    while (io.socket.bytesWaiting(e.guest) >= sent.len) sys.sleepMs(1);
    sys.sleepMs(50);
    io.socket.setTimeouts(e.client, 5000);
    const got = try testing.allocator.alloc(u8, filler + want.len + 1);
    defer testing.allocator.free(got);
    const have = try recvToEnd(e.client, got);
    try testing.expectEqual(filler + want.len, have);
    try testing.expect(std.mem.eql(u8, want, got[filler..have]));
}

test "a program is told at once when its client leaves in the middle of an upload it began to answer" {
    const e = try Ends.make();
    var client: ?Fd = e.client;
    defer if (client) |fd| sys.close(fd);
    const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, 1000, 60_000 });
    defer relay.join();
    defer sys.close(e.server);
    for ([_]Fd{ e.client, e.server }) |fd| io.socket.setTimeouts(fd, 5000);
    try sendAll(e.client, "ten bytes.");
    var got: [256]u8 = undefined;
    try testing.expectEqual(@as(usize, 10), try recvToEnd(e.server, got[0..10]));
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked";
    try sendAll(e.server, head ++ "\r\n\r\n");
    const reply = head ++ "\r\nConnection: close\r\n\r\n";
    try testing.expectEqual(reply.len, try recvToEnd(e.client, got[0..reply.len]));
    sys.close(e.client);
    client = null;
    try testing.expectEqual(@as(usize, 0), try recvToEnd(e.server, &got));
}

test "a program that ends in the middle of an upload has its whole reply passed on, to a client that sends all before it reads" {
    // Much more than any socket holds, as a browser uploads it. On TCP, as a browser's connection is, and
    // on a pair whose client's side holds less than the reply on macOS: it waits while the client still
    // sends.
    const body_len = 24 << 20;
    const reply_len = 12 * 1024;
    const Server = struct {
        fn run(fd: Fd) void {
            defer sys.close(fd);
            var some: [1024]u8 = undefined;
            _ = io.socket.recvFull(fd, &some) catch 0;
            Ends.write(fd, "HTTP/1.1 200 OK\r\nContent-Length: 12288\r\n\r\n");
            const part: [reply_len]u8 = @splat('r');
            Ends.write(fd, &part);
        }
    };
    const body = try testing.allocator.alloc(u8, body_len);
    defer testing.allocator.free(body);
    @memset(body, 'b');
    for ([_]*const fn () anyerror!Ends{ Ends.makeTcp, Ends.make }, 0..) |make, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const e = try make();
        const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, body_len, 5000 });
        defer relay.join();
        const server = try std.Thread.spawn(.{}, Server.run, .{e.server});
        defer server.join();
        defer sys.close(e.client);
        io.socket.setTimeouts(e.client, 5000);
        try sendAll(e.client, body);
        const want = "HTTP/1.1 200 OK\r\nContent-Length: 12288\r\nConnection: close\r\n\r\n";
        var got: [want.len + reply_len + 1]u8 = undefined;
        try testing.expectEqual(want.len + reply_len, try recvToEnd(e.client, &got));
        try testing.expectEqualStrings(want, got[0..want.len]);
    }
}

test "a client that leaves in its upload to a program that neither reads nor closes is heard at once when all it sent is here, else at the idle limit" {
    const reply = "HTTP/1.1 413 Content Too Large\r\nConnection: Keep-Alive, Close\r\nContent-Length: 7\r\n\r\ntoo big";
    const want = "HTTP/1.1 413 Content Too Large\r\nContent-Length: 7\r\nConnection: close\r\n\r\ntoo big";
    for ([_]bool{ false, true }) |backed_up| {
        errdefer std.debug.print("case backed up: {}\n", .{backed_up});
        var e = try Ends.makeTcp();
        if (backed_up) e.send_ms = 2500;
        var left = false;
        defer if (!left) sys.close(e.client);
        const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, 64 << 20, 60_000 });
        defer relay.join();
        defer sys.close(e.server);
        try sendAll(e.server, reply);
        io.socket.setTimeouts(e.client, 5000);
        var got: [want.len]u8 = undefined;
        try testing.expectEqual(want.len, try recvToEnd(e.client, &got));
        try testing.expectEqualStrings(want, &got);
        const block: [16 * 1024]u8 = @splat('b');
        if (backed_up) {
            // As much as it can, until nothing more is taken: its own side is full too.
            try io.socket.setNonBlocking(e.client);
            var quiet: u32 = 0;
            while (quiet < 20) {
                if (try io.socket.sendSome(e.client, &block) > 0) {
                    quiet = 0;
                } else {
                    quiet += 1;
                    sys.sleepMs(10);
                }
            }
        } else {
            // More than the relay and the program's side hold, and less than the relay's side of the
            // connection has room for.
            for (0..7) |_| try sendAll(e.client, &block);
        }
        sys.close(e.client);
        left = true;
        if (backed_up) {
            sys.sleepMs(3 * watch_ms);
            var fds = [_]io.socket.PollFd{.{ .fd = e.server, .events = poll_ended, .revents = 0 }};
            try testing.expectEqual(@as(usize, 0), try io.socket.pollMany(&fds, 0));
        }
        // With the limit as it is, 30 s, only a client that was heard ends the first in time.
        try expectEnd(e.server);
    }
}

test "a client that leaves once its whole body is on the way takes none of it back" {
    const body_len = 120_000;
    const e = try Ends.makeTcp();
    defer sys.close(e.server);
    const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, body_len, 60_000 });
    defer relay.join();
    try sendAll(e.server, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
    const body: [body_len]u8 = @splat('b');
    try sendAll(e.client, &body);
    const want = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var reply: [want.len]u8 = undefined;
    try testing.expectEqual(want.len, try recvToEnd(e.client, &reply));
    sys.close(e.client);
    // The program begins once the relay had the time to see that the client is gone.
    sys.sleepMs(3 * watch_ms);
    io.socket.setTimeouts(e.server, 5000);
    var got: [body_len]u8 = undefined;
    try testing.expectEqual(@as(usize, body_len), try recvToEnd(e.server, &got));
    try expectEnd(e.server);
}

test "a client that ends once its whole request is here is passed on as an end, and may still read its reply" {
    const early = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream";
    const reply = early ++ "\r\nConnection: close\r\n\r\n";
    const Case = enum { answered, gone, ignored };
    for ([_]usize{ 0, 1, 120_000 }) |body_len| for ([_]Case{ .answered, .gone, .ignored }) |case| {
        errdefer std.debug.print("body of {d}, {s}\n", .{ body_len, @tagName(case) });
        var e = try Ends.makeTcp();
        var client: ?Fd = e.client;
        defer if (client) |fd| sys.close(fd);
        var server: ?Fd = e.server;
        defer if (server) |fd| sys.close(fd);
        switch (case) {
            .ignored => e.send_ms = 300,
            .answered, .gone => {},
        }
        for ([_]Fd{ e.client, e.server }) |fd| io.socket.setTimeouts(fd, 5000);
        const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, body_len, 60_000 });
        var joined = false;
        defer if (!joined) {
            // What is left of a relay that heard nothing ends with its two ends.
            if (client) |fd| sys.close(fd);
            client = null;
            if (server) |fd| sys.close(fd);
            server = null;
            relay.join();
        };
        const body = try testing.allocator.alloc(u8, body_len + 1);
        defer testing.allocator.free(body);
        @memset(body, 'b');
        try sendAll(e.client, body[0..body_len]);
        try sendAll(e.server, early ++ "\r\n\r\n");
        var got: [reply.len + 4]u8 = undefined;
        try testing.expectEqual(reply.len, try recvToEnd(e.client, got[0..reply.len]));
        switch (case) {
            .answered => _ = c.shutdown(e.client, c.SHUT.WR),
            .gone, .ignored => {
                sys.close(e.client);
                client = null;
            },
        }
        // All of the body, then the end of it.
        try testing.expectEqual(body_len, try recvToEnd(e.server, body));
        switch (case) {
            .answered => {
                try sendAll(e.server, "last");
                sys.close(e.server);
                server = null;
                try testing.expectEqual(@as(usize, 4), try recvToEnd(e.client, &got));
                try testing.expectEqualStrings("last", got[0..4]);
            },
            .gone => {
                sys.close(e.server);
                server = null;
            },
            // The program says nothing and goes on: its place is free again after `send_ms`.
            .ignored => {},
        }
        const began = nowMs();
        relay.join();
        joined = true;
        try testing.expect(nowMs() - began < 10_000);
    };
}

test "a page that opens a quiet stream and is reloaded again and again goes on loading" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    const agent = try io.socket.listen(ports.agentPath());
    defer sys.close(agent);
    var next_id: u64 = 1;
    const fwd = try openFresh(&ports, &next_id, .forward, 3000);
    var streams: [bridges_max]Fd = @splat(-1);
    defer for (streams) |fd| if (fd >= 0) sys.close(fd);
    for (&streams, 0..) |*stream, i| {
        var buf: [256]u8 = undefined;
        // By an `EventSource`, or by a `fetch` that posts and reads a stream.
        const request = if (i % 2 == 0)
            try std.fmt.bufPrint(&buf, "GET /events HTTP/1.1\r\nHost: 3000.c7.localhost:{d}\r\n\r\n", .{fwd.port})
        else
            try std.fmt.bufPrint(&buf, "POST /chat HTTP/1.1\r\nHost: 3000.c7.localhost:{d}\r\nContent-Length: 4\r\n\r\nping", .{fwd.port});
        const page = connectLoopback(fwd.port) orelse return error.TestUnexpectedResult;
        // The reload: the browser closes the stream of the page it leaves.
        defer sys.close(page);
        io.socket.setTimeouts(page, 5000);
        try sendAll(page, request);
        try testing.expect(try io.socket.pollReadable(agent, 5000));
        stream.* = try io.socket.acceptNext(agent) orelse return error.TestUnexpectedResult;
        setBlocking(stream.*);
        io.socket.setTimeouts(stream.*, 5000);
        var ask: [6]u8 = undefined;
        try testing.expectEqual(@as(usize, 6), try io.socket.recvFull(stream.*, &ask));
        try sendAll(stream.*, "\x00");
        var head: [256]u8 = undefined;
        _ = try replyHead(stream.*, &head);
        try sendAll(stream.*, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n");
        try testing.expectEqual(@as(u16, 200), try statusOf(try replyHead(page, &head)));
    }
    // Each program is told that its page left, and ends its stream, as Node's server does.
    for (&streams) |*stream| {
        try expectEnd(stream.*);
        sys.close(stream.*);
        stream.* = -1;
    }
    for (0..250) |_| {
        const page = connectLoopback(fwd.port) orelse return error.TestUnexpectedResult;
        defer sys.close(page);
        if (try io.socket.pollReadable(agent, 20)) return;
    }
    return error.TestUnexpectedResult;
}

test "a stream whose program is quiet for long is not cut while the page that reads it is there" {
    const body = "ping";
    // Asked by a `GET`, and by a `POST` whose body the program has.
    for ([_][]const u8{ "", body }) |early| {
        var e = try Ends.make();
        e.half_open_ms = 200;
        defer sys.close(e.client);
        const relay = try std.Thread.spawn(.{}, Ends.exchangeFrom, .{ &e, early, early.len, 5000 });
        var joined = false;
        defer if (!joined) relay.join();
        for ([_]Fd{ e.client, e.server }) |fd| io.socket.setTimeouts(fd, 5000);
        var got: [256]u8 = undefined;
        if (early.len > 0) try testing.expectEqual(early.len, try io.socket.recvFull(e.server, got[0..early.len]));
        try sendAll(e.server, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n");
        _ = try replyHead(e.client, &got);
        for ([_][]const u8{ "data: 1\n\n", "data: 2\n\n" }) |event| {
            // Longer than a connection that lost a side may stay quiet.
            sys.sleepMs(700);
            try sendAll(e.server, event);
            try testing.expectEqual(event.len, try io.socket.recvFull(e.client, got[0..event.len]));
            try testing.expectEqualStrings(event, got[0..event.len]);
        }
        // The program's end is the stream's.
        sys.close(e.server);
        try testing.expectEqual(@as(usize, 0), try recvToEnd(e.client, &got));
        relay.join();
        joined = true;
    }
}

test "a reply that goes on while its request's body does is not cut for being quiet" {
    var e = try Ends.make();
    e.half_open_ms = 200;
    defer sys.close(e.client);
    const relay = try std.Thread.spawn(.{}, Ends.exchangeFrom, .{ &e, "one", 6, 5000 });
    defer relay.join();
    for ([_]Fd{ e.client, e.server }) |fd| io.socket.setTimeouts(fd, 5000);
    var got: [256]u8 = undefined;
    defer sys.close(e.server);
    try testing.expectEqual(@as(usize, 3), try io.socket.recvFull(e.server, got[0..3]));
    try sendAll(e.server, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n");
    _ = try replyHead(e.client, &got);
    sys.sleepMs(700);
    try sendAll(e.client, "two");
    try testing.expectEqual(@as(usize, 3), try io.socket.recvFull(e.server, got[0..3]));
    try testing.expectEqualStrings("two", got[0..3]);
}

/// The other end of `fd` closes within seconds. None of what waits on `fd` is read, which would make
/// room for more.
fn expectEnd(fd: Fd) !void {
    var fds = [_]io.socket.PollFd{.{ .fd = fd, .events = poll_ended, .revents = 0 }};
    // A poll that waits already may not hear it: each one asks anew.
    for (0..250) |_| if (try io.socket.pollMany(&fds, 20) > 0) return;
    return error.TestUnexpectedResult;
}

test "a program that refuses an upload from its head is heard, though the body's first bytes came with the head" {
    const e = try Ends.make();
    defer sys.close(e.client);
    // Refused and closed before the forward sends it any of the body.
    try sendAll(e.server, "HTTP/1.1 413 Content Too Large\r\nContent-Length: 7\r\n\r\ntoo big");
    sys.close(e.server);
    const early: [32 * 1024]u8 = @splat('b');
    const relay = try std.Thread.spawn(.{}, Ends.exchangeFrom, .{ &e, &early, early.len + 10, 5000 });
    defer relay.join();
    io.socket.setTimeouts(e.client, 5000);
    var got: [256]u8 = undefined;
    const n = try recvToEnd(e.client, &got);
    try testing.expectEqualStrings("HTTP/1.1 413 Content Too Large\r\nContent-Length: 7\r\nConnection: close\r\n\r\ntoo big", got[0..n]);
}

test "a signal that interrupts the relay's wait ends neither a request nor a raw connection" {
    // `poll` ends for a signal whose handler does nothing, whatever its flags.
    const Quiet = struct {
        fn heard(_: c.SIG) callconv(.c) void {}
    };
    var old: std.posix.Sigaction = undefined;
    const quiet: std.posix.Sigaction = .{ .handler = .{ .handler = Quiet.heard }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.USR2, &quiet, &old);
    defer std.posix.sigaction(.USR2, &old, null);
    for ([_]bool{ true, false }) |http_request| {
        const e = try Ends.make();
        defer sys.close(e.client);
        const relay = if (http_request)
            try std.Thread.spawn(.{}, Ends.exchange, .{ &e, 0, 5000 })
        else
            try std.Thread.spawn(.{}, Ends.both, .{&e});
        defer relay.join();
        defer sys.close(e.server);
        // The relay waits for the program, which has nothing to say yet.
        for (0..10) |_| {
            sys.sleepMs(5);
            _ = c.pthread_kill(relay.getHandle(), .USR2);
        }
        sys.sleepMs(5);
        Ends.write(e.server, "HTTP/1.1 204 No Content\r\n\r\n");
        const want = if (http_request)
            "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
        else
            "HTTP/1.1 204 No Content\r\n\r\n";
        io.socket.setTimeouts(e.client, 5000);
        var got: [128]u8 = undefined;
        try testing.expectEqual(want.len, try recvToEnd(e.client, got[0..want.len]));
        try testing.expectEqualStrings(want, got[0..want.len]);
        _ = c.shutdown(e.client, c.SHUT.WR);
    }
}

test "a connection that is not HTTP carries much both ways at once" {
    const e = try Ends.make();
    defer sys.close(e.client);
    const relay = try std.Thread.spawn(.{}, Ends.both, .{&e});
    defer relay.join();
    const len = 4 << 20;
    const server = try std.Thread.spawn(.{}, Ends.echo, .{ e.server, "", @as(usize, len) });
    defer server.join();
    const sent = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(sent);
    for (sent, 0..) |*b, i| b.* = @truncate(i *% 17);
    const upload = try std.Thread.spawn(.{}, Ends.writeEnd, .{ e.client, sent });
    defer upload.join();
    io.socket.setTimeouts(e.client, 10_000);
    const got = try testing.allocator.alloc(u8, len + 1);
    defer testing.allocator.free(got);
    const n = try recvToEnd(e.client, got);
    try testing.expectEqual(@as(usize, len), n);
    try testing.expect(std.mem.eql(u8, sent, got[0..n]));
}

/// One-shot scripted guest server for preview proxy security wall tests.
const ScriptedGuest = struct {
    listener: Fd,
    reply: []const u8,
    second_reply: []const u8 = "",
    second_delay_ms: u32 = 0,
    keep_open_ms: u32 = 0,
    echo_after: bool = false,
    read_raw: bool = false,
    mutex: sys.Mutex = .{},
    seen: [4096]u8 = undefined,
    seen_len: usize = 0,

    fn serveOnce(g: *ScriptedGuest) void {
        if (!(io.socket.pollReadable(g.listener, 5000) catch false)) return;
        const conn = (io.socket.acceptNext(g.listener) catch return) orelse return;
        defer sys.close(conn);
        setBlocking(conn);
        io.socket.setTimeouts(conn, 5000);
        var buf: [4096]u8 = undefined;
        var got: usize = 0;
        if (g.read_raw) {
            if (io.socket.pollReadable(conn, 100) catch false) {
                const n = io.socket.recvSome(conn, &buf) catch 0;
                if (n) |read| if (read > 0) {
                    g.record(buf[0..read]);
                    if (g.echo_after) sendAll(conn, buf[0..read]) catch return;
                };
            }
            return;
        }
        while (std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") == null and got < buf.len) {
            if (!(io.socket.pollReadable(conn, 2000) catch false)) break;
            const n = io.socket.recvSome(conn, buf[got..]) catch return;
            const read = n orelse return;
            if (read == 0) break;
            g.record(buf[got..][0..read]);
            got += read;
        }
        if (g.reply.len > 0) sendAll(conn, g.reply) catch return;
        if (g.second_reply.len > 0) {
            if (g.second_delay_ms > 0) sys.sleepMs(g.second_delay_ms);
            sendAll(conn, g.second_reply) catch return;
        }
        if (g.echo_after) {
            while (true) {
                if (!(io.socket.pollReadable(conn, 2000) catch false)) return;
                const n = c.recv(conn, &buf, buf.len, 0);
                if (n <= 0) return;
                g.record(buf[0..@intCast(n)]);
                sendAll(conn, buf[0..@intCast(n)]) catch return;
            }
        }
        if (g.keep_open_ms > 0) {
            const deadline = nowMs() + g.keep_open_ms;
            while (nowMs() < deadline) {
                if (!(io.socket.pollReadable(conn, @intCast(deadline - nowMs())) catch false)) break;
                const n = c.recv(conn, &buf, buf.len, 0);
                if (n <= 0) break;
                g.record(buf[0..@intCast(n)]);
            }
        }
    }

    fn record(g: *ScriptedGuest, bytes: []const u8) void {
        g.mutex.lock();
        defer g.mutex.unlock();
        const n = @min(bytes.len, g.seen.len - g.seen_len);
        @memcpy(g.seen[g.seen_len..][0..n], bytes[0..n]);
        g.seen_len += n;
    }

    fn saw(g: *ScriptedGuest, text: []const u8) bool {
        g.mutex.lock();
        defer g.mutex.unlock();
        return std.mem.indexOf(u8, g.seen[0..g.seen_len], text) != null;
    }

    fn seenLen(g: *ScriptedGuest) usize {
        g.mutex.lock();
        defer g.mutex.unlock();
        return g.seen_len;
    }
};

fn previewExchange(proxy: u16, guest_port: u16, forward_port: u16, via_connect: bool, out: []u8) ![]const u8 {
    var req_buf: [512]u8 = undefined;
    if (via_connect) {
        const established = "HTTP/1.1 200 Connection established\r\n\r\n";
        const req = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\nGET /page HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ guest_port, forward_port, guest_port, forward_port, guest_port, forward_port });
        const got = try exchange(proxy, req, out);
        try testing.expect(std.mem.startsWith(u8, got, established));
        return got[established.len..];
    }
    const req = try std.fmt.bufPrint(&req_buf, "GET http://{d}.c7.localhost:{d}/page HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ guest_port, forward_port, guest_port, forward_port });
    return exchange(proxy, req, out);
}

test "preview security C-1: Location, Refresh, Link, and 103 Early Hints to local/private targets are blocked" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();

    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const guest_port = std.mem.bigToNative(u16, addr.port);

    var next_id: u64 = 1;
    const forward = (try openFresh(&ports, &next_id, .forward, guest_port)).port;
    const sibling_guest: u16 = otherPort(guest_port, 1);
    const sibling_host = (try openFresh(&ports, &next_id, .forward, sibling_guest)).port;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;

    const blocked_replies = [_][]const u8{
        "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:9222/json\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: http://[::1]:9222/\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: http://localhost:9222/\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: http://3000.c8.localhost:20000/\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/latest/meta-data/\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: http://127.1/\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: /\\127.0.0.1\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: /a\r\nLocation: /b\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; url=http://127.0.0.1:9222/json\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; http://127.0.0.1:9222/json\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 5\r\nRefresh: 10\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 103 Early Hints\r\nLink: <http://127.0.0.1:9222/a.js>; rel=preload\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; rel=preload, <http://127.0.0.1/bad>; rel=preconnect\r\nContent-Length: 0\r\n\r\n",
    };

    var out: [4096]u8 = undefined;
    for ([_]bool{ true, false }) |via_connect| {
        for (blocked_replies) |reply| {
            var guest: ScriptedGuest = .{ .listener = listener, .reply = reply };
            const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
            defer t.join();
            const got = try previewExchange(proxy, guest_port, forward, via_connect, &out);
            try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 502 "));
        }
    }

    // After a valid 100 Continue has already been flushed, a disallowed 307 must cut (EOF, no 307).
    {
        var guest: ScriptedGuest = .{
            .listener = listener,
            .reply = "HTTP/1.1 100 Continue\r\n\r\n",
            .second_reply = "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:9222/\r\nContent-Length: 0\r\n\r\n",
            .second_delay_ms = 50,
        };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const got = try previewExchange(proxy, guest_port, forward, true, &out);
        try testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", got);
    }

    // Positive contrasts: relative paths, sibling open forward on same computer, public https, valid 103.
    var sib_buf: [160]u8 = undefined;
    const sibling_reply = try std.fmt.bufPrint(&sib_buf, "HTTP/1.1 302 Found\r\nLocation: http://{d}.c7.localhost:{d}/ok\r\nContent-Length: 0\r\n\r\n", .{ sibling_guest, sibling_host });
    const allowed_replies = [_]struct { reply: []const u8, prefix: []const u8 }{
        .{ .reply = "HTTP/1.1 302 Found\r\nLocation: /login\r\nContent-Length: 0\r\n\r\n", .prefix = "HTTP/1.1 302 " },
        .{ .reply = "HTTP/1.1 302 Found\r\nLocation: sub/page\r\nContent-Length: 0\r\n\r\n", .prefix = "HTTP/1.1 302 " },
        .{ .reply = "HTTP/1.1 302 Found\r\nLocation: ?q=1\r\nContent-Length: 0\r\n\r\n", .prefix = "HTTP/1.1 302 " },
        .{ .reply = "HTTP/1.1 302 Found\r\nLocation: #frag\r\nContent-Length: 0\r\n\r\n", .prefix = "HTTP/1.1 302 " },
        .{ .reply = sibling_reply, .prefix = "HTTP/1.1 302 " },
        .{ .reply = "HTTP/1.1 302 Found\r\nLocation: https://example.com/ok\r\nContent-Length: 0\r\n\r\n", .prefix = "HTTP/1.1 302 " },
        .{ .reply = "HTTP/1.1 103 Early Hints\r\nLink: </a.css>; rel=preload\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", .prefix = "HTTP/1.1 103 " },
    };
    for (allowed_replies) |case| {
        var guest: ScriptedGuest = .{ .listener = listener, .reply = case.reply };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const got = try previewExchange(proxy, guest_port, forward, true, &out);
        try testing.expect(std.mem.startsWith(u8, got, case.prefix));
    }
}

test "preview security C-1 and M-1: malformed framing and header smuggling return 502" {
    // Tightened lengthOf checks.
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 100 Continue\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 103 Early Hints\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqual(Length.bad, lengthOf("HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try testing.expectEqual(Length.none, lengthOf("HTTP/1.1 204 No Content\r\n\r\n"));

    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();

    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const guest_port = std.mem.bigToNative(u16, addr.port);

    var next_id: u64 = 1;
    const forward = (try openFresh(&ports, &next_id, .forward, guest_port)).port;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;

    const bad_replies = [_][]const u8{
        "HTTP/1.1 200 OK\r\nX-A: 1\nLocation: http://127.0.0.1/\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 307 Temporary Redirect\nLocation: http://127.0.0.1/\n\n",
        "HTTP/1.1 200 OK\r\nX-A: 1\rLocation: http://127.0.0.1/\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX-A: a\x00b\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX-A: a\x01b\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX-A: 1\r\n folded\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 307 Temporary Redirect\r\nLocation : http://127.0.0.1/\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 10\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 103 Early Hints\r\nX: a\r\n folded\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    };

    var out: [4096]u8 = undefined;
    for (bad_replies) |reply| {
        var guest: ScriptedGuest = .{ .listener = listener, .reply = reply, .keep_open_ms = 500 };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const got = try previewExchange(proxy, guest_port, forward, true, &out);
        try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 502 "));
    }
}

test "preview security H-2: WebSocket upgrade requires verified RFC 6455 101 handshake" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();

    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const guest_port = std.mem.bigToNative(u16, addr.port);

    var next_id: u64 = 1;
    const forward = (try openFresh(&ports, &next_id, .forward, guest_port)).port;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;

    const ws_key = "dGhlIHNhbXBsZSBub25jZQ==";
    const ws_accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    var req_buf: [1024]u8 = undefined;
    var out: [4096]u8 = undefined;

    // 1. Valid RFC 6455 handshake enters bidirectional pump and echoes.
    {
        var guest: ScriptedGuest = .{
            .listener = listener,
            .reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ ws_accept ++ "\r\n\r\n",
            .echo_after = true,
        };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const fd = connectLoopback(proxy) orelse return error.Refused;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        const connect = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ guest_port, forward, guest_port, forward });
        try sendAll(fd, connect);
        try testing.expectEqual(@as(u16, 200), try statusOf(try replyHead(fd, &out)));
        const ws_req = try std.fmt.bufPrint(&req_buf, "GET /ws HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n", .{ guest_port, forward, ws_key });
        try sendAll(fd, ws_req);
        try testing.expectEqual(@as(u16, 101), try statusOf(try replyHead(fd, &out)));
        try sendAll(fd, "hello-ws");
        try testing.expectEqual(@as(usize, 8), try io.socket.recvFull(fd, out[0..8]));
        try testing.expectEqualStrings("hello-ws", out[0..8]);
    }

    // 2. Bad 101 replies (wrong accept, missing accept, Location/Refresh/bad Link on 101) -> 502.
    const bad_101 = [_][]const u8{
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ ws_accept ++ "\r\nLocation: http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ ws_accept ++ "\r\nRefresh: 0; url=http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ ws_accept ++ "\r\nLink: <http://127.0.0.1/>; rel=preload\r\n\r\n",
    };
    for (bad_101) |reply| {
        var guest: ScriptedGuest = .{ .listener = listener, .reply = reply, .keep_open_ms = 200 };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const req = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\nGET /ws HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\n\r\n", .{ guest_port, forward, guest_port, forward, guest_port, forward, ws_key });
        const got = try exchange(proxy, req, &out);
        const established = "HTTP/1.1 200 Connection established\r\n\r\n";
        try testing.expect(std.mem.startsWith(u8, got, established));
        try testing.expect(std.mem.startsWith(u8, got[established.len..], "HTTP/1.1 502 "));
    }

    // 3. Valid WS upgrade request answered with 307 -> http://127.0.0.1 must be filtered (502).
    {
        var guest: ScriptedGuest = .{
            .listener = listener,
            .reply = "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:9222/\r\nContent-Length: 0\r\n\r\n",
            .keep_open_ms = 200,
        };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const req = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\nGET /ws HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\n\r\n", .{ guest_port, forward, guest_port, forward, guest_port, forward, ws_key });
        const got = try exchange(proxy, req, &out);
        const established = "HTTP/1.1 200 Connection established\r\n\r\n";
        try testing.expect(std.mem.startsWith(u8, got, established));
        try testing.expect(std.mem.startsWith(u8, got[established.len..], "HTTP/1.1 502 "));
    }

    // 4. Valid WS upgrade request answered with 200 keep-alive must be rewritten to Connection: close
    // and never forward a pipelined second request with a bad Host.
    {
        var guest: ScriptedGuest = .{
            .listener = listener,
            .reply = "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: 2\r\n\r\nok",
            .keep_open_ms = 200,
        };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const req = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\nGET /ws HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\n\r\nGET /smuggled HTTP/1.1\r\nHost: localhost\r\n\r\n", .{ guest_port, forward, guest_port, forward, guest_port, forward, ws_key });
        const got = try exchange(proxy, req, &out);
        const established = "HTTP/1.1 200 Connection established\r\n\r\n";
        try testing.expect(std.mem.startsWith(u8, got, established));
        const reply = got[established.len..];
        try testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(std.mem.indexOf(u8, reply, "Connection: close\r\n") != null);
        try testing.expect(std.mem.indexOf(u8, reply, "keep-alive") == null);
        try testing.expect(!guest.saw("/smuggled"));
    }

    // 5. Loose Upgrade header without Sec-WebSocket-Key never enters pump; pipelined request dropped.
    {
        var guest: ScriptedGuest = .{
            .listener = listener,
            .reply = "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: 2\r\n\r\nok",
            .keep_open_ms = 200,
        };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const req = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\nGET /fake-ws HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nUpgrade: h2c\r\n\r\nGET /smuggled-loose HTTP/1.1\r\nHost: localhost\r\n\r\n", .{ guest_port, forward, guest_port, forward, guest_port, forward });
        const got = try exchange(proxy, req, &out);
        const established = "HTTP/1.1 200 Connection established\r\n\r\n";
        try testing.expect(std.mem.startsWith(u8, got, established));
        const reply = got[established.len..];
        try testing.expect(std.mem.indexOf(u8, reply, "Connection: close\r\n") != null);
        try testing.expect(!guest.saw("/smuggled-loose"));
    }
}

test "preview security H-3: raw non-HTTP bytes return 400 inside preview CONNECT but pass on direct forward" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();

    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const guest_port = std.mem.bigToNative(u16, addr.port);

    var next_id: u64 = 1;
    const forward = (try openFresh(&ports, &next_id, .forward, guest_port)).port;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;

    const tls_hello = "\x16\x03\x01\x00\x05hello";
    const h2_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
    const resp_ping = "*1\r\n$4\r\nPING\r\n";
    const established = "HTTP/1.1 200 Connection established\r\n\r\n";

    var req_buf: [512]u8 = undefined;
    var out: [4096]u8 = undefined;

    for ([_][]const u8{ tls_hello, h2_preface, resp_ping }) |payload| {
        var guest: ScriptedGuest = .{ .listener = listener, .reply = "", .read_raw = true, .echo_after = true };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const req = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n{s}", .{ guest_port, forward, guest_port, forward, payload });
        const got = try exchange(proxy, req, &out);
        try testing.expect(std.mem.startsWith(u8, got, established));
        try testing.expect(std.mem.startsWith(u8, got[established.len..], "HTTP/1.1 400 "));
        try testing.expectEqual(@as(usize, 0), guest.seenLen());
    }

    // Positive contrast: direct forward still allows raw TLS / TCP bytes.
    {
        var guest: ScriptedGuest = .{ .listener = listener, .reply = "", .read_raw = true, .echo_after = true };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const got = try exchange(forward, tls_hello, &out);
        try testing.expectEqualStrings(tls_hello, got);
    }
}

test "preview security C-1 unit: previewTargetAllowed exhaustive WHATWG allow and block matrix" {
    const open = [_]PortPair{
        .{ .guest_port = 3000, .host_port = 20000 },
        .{ .guest_port = 5173, .host_port = 20001 },
    };
    const allowed = [_][]const u8{
        // Relative paths, queries, fragments
        "/login",
        "/",
        "/a/b?next=http://127.0.0.1",
        "sub/page",
        "page.html",
        "?q",
        "?a=1&b=2",
        "#frag",
        "#",
        // Same-computer open HTTP forwards
        "http://3000.c7.localhost:20000/",
        "http://3000.c7.localhost:20000/app?x=1#top",
        "http://5173.c7.localhost:20001/api",
        "HTTP://5173.C7.LOCALHOST:20001/api",
        "//5173.c7.localhost:20001/api",
        // Public HTTP/HTTPS domains and public IPs
        "https://example.com",
        "https://example.com/login?next=/home",
        "http://example.com:8080/x",
        "https://sub.example.co.uk/",
        "https://example.xn--p1ai/",
        "https://1.1.1.1/dns",
        "http://93.184.216.34/",
        "https://[2606:4700::1111]/",
        "https://[2606:4700::1111]:443/ok",
    };
    for (allowed) |target| {
        errdefer std.debug.print("expected allowed: {s}\n", .{target});
        try testing.expect(previewTargetAllowed(target, 7, &open));
    }

    const blocked = [_][]const u8{
        // 127.0.0.0/8 and 0.0.0.0/8
        "http://127.0.0.1/",
        "http://127.0.0.1:9222/json",
        "http://127.12.34.56/",
        "http://127.255.255.254/",
        "https://127.0.0.1/",
        "http://127.0.0.1./",
        "http://0.0.0.0/",
        "http://0.0.0.0:8080/",
        "http://0.1.2.3/",
        // RFC1918
        "http://10.0.0.1/",
        "http://10.255.255.254/",
        "http://172.16.0.1/",
        "http://172.31.255.255/",
        "http://192.168.0.1/",
        "http://192.168.1.1/",
        // Link-local, CGNAT, WireServer, multicast, broadcast
        "http://169.254.169.254/latest/meta-data/",
        "http://169.254.0.1/",
        "http://100.64.0.1/",
        "http://100.127.255.254/",
        "http://168.63.129.16/",
        "http://224.0.0.1/",
        "http://255.255.255.255/",
        // IPv6 loopback, mapped, NAT64, SIIT, link-local, ULA, 6to4, unspecified
        "http://[::1]/",
        "http://[::1]:9222/",
        "http://[::]/",
        "http://[::ffff:127.0.0.1]/",
        "http://[0:0:0:0:0:ffff:7f00:1]/",
        "http://[::127.0.0.1]/",
        "http://[::ffff:0:127.0.0.1]/",
        "http://[64:ff9b::7f00:1]/",
        "http://[64:ff9b:1::1]/",
        "http://[fe80::1]/",
        "http://[fd00::1]/",
        "http://[fc00::1]/",
        "http://[2002:7f00:1::1]/",
        "http://[::1%25lo0]/",
        // Reserved local / special-use DNS suffixes
        "http://localhost/",
        "http://localhost:8080/",
        "http://localhost./",
        "http://sub.localhost/",
        "http://foo.localhost./",
        "http://macbook.local/",
        "http://macbook.local./",
        "http://metadata.google.internal/",
        "http://app.internal/",
        "http://1.0.0.127.in-addr.arpa/",
        "http://home.arpa/",
        "http://localhost.localdomain/",
        // Other computers, unforwarded ports, HTTPS on local preview, trailing dot on preview
        "http://3000.c8.localhost:20000/",
        "http://5173.c8.localhost:20001/",
        "http://3000.c7.localhost:9999/",
        "http://9999.c7.localhost:20000/",
        "http://3000.c7.localhost/",
        "https://3000.c7.localhost:20000/",
        "http://3000.c7.localhost.:20000/",
        // Single-label hosts and integer/hex/octal IPv4
        "http://2130706433/",
        "http://0x7f000001/",
        "http://017700000001/",
        "http://0/",
        "http://intranet/",
        "http://metadata/",
        // Shorthand / octal / hex dotted IPv4
        "http://127.1/",
        "http://127.0.1/",
        "http://0177.0.0.1/",
        "http://0x7f.0.0.1/",
        "http://127.0.0.01/",
        "http://127.0x1/",
        "http://127.0x/",
        "http://0x7f.0x00.0x00.0x01/",
        "http://010.0.0.1/",
        // Backslashes
        "/\\127.0.0.1",
        "\\/127.0.0.1",
        "\\\\127.0.0.1",
        "http:\\\\127.0.0.1",
        "http:/\\127.0.0.1",
        "http:\\/127.0.0.1",
        "https:\\\\example.com",
        "http://example.com\\@127.0.0.1",
        // Triple slashes and bad scheme-relative targets
        "///127.0.0.1",
        "////127.0.0.1",
        "http:///127.0.0.1",
        "https:///example.com",
        "//127.0.0.1/",
        "//localhost:9222/",
        "//[::1]/",
        "//3000.c8.localhost:20000/",
        "//",
        // Missing `//`
        "http:127.0.0.1",
        "http:/127.0.0.1",
        "https:example.com",
        "http:",
        // Percent-encoded hosts
        "http://%31%32%37.0.0.1/",
        "http://local%68ost/",
        "http://127.0.0.%31/",
        // Userinfo `@`
        "http://example.com@127.0.0.1/",
        "http://user:pass@example.com/",
        "http://@example.com/",
        "//user@example.com/",
        // Non-HTTP schemes
        "file:///etc/passwd",
        "javascript:alert(1)",
        "JavaScript:alert(1)",
        "data:text/html,<script>alert(1)</script>",
        "ws://127.0.0.1:9222/",
        "wss://example.com/",
        "vscode://file/etc/passwd",
        "ftp://example.com/",
        "blob:https://example.com/1",
        "about:blank",
        // Whitespace / tab / CTL / empty tricks
        "",
        " ",
        " //127.0.0.1",
        "ht\ttp://127.0.0.1/",
        "/\t/127.0.0.1",
        "http://127.0.0.1\r\n",
        "http://127.0.0.1\x00",
    };
    for (blocked) |target| {
        errdefer std.debug.print("expected blocked: {s}\n", .{target});
        try testing.expect(!previewTargetAllowed(target, 7, &open));
    }
}

test "preview security C-1 unit: Refresh WHATWG quirks and Link multi-entry parsing" {
    const open = [_]PortPair{.{ .guest_port = 3000, .host_port = 20000 }};
    const ok_heads = [_][]const u8{
        "HTTP/1.1 200 OK\r\nRefresh: 5\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0;\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; url=/dashboard\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; URL=\"https://example.com/ok\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; url='http://3000.c7.localhost:20000/ok'\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; /next\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0, https://example.com/\r\n\r\n",
        "HTTP/1.1 103 Early Hints\r\nLink: </a.css>; rel=preload; as=style, <https://example.com/b.js>; rel=\"preload\"; title=\"a, <b, c>\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </a.css>\r\nLink: <http://3000.c7.localhost:20000/b.js>\r\n\r\n",
    };
    for (ok_heads) |head| {
        errdefer std.debug.print("expected valid: {s}\n", .{head});
        try testing.expect(validateReplyHeadWithOpen(head, true, 7, &open) != null);
    }

    const bad_heads = [_][]const u8{
        "HTTP/1.1 200 OK\r\nRefresh: 0; url=http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; URL = http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0, http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0 http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; url='http://127.0.0.1/'\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; url=\"http://127.0.0.1/\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; 'http://127.0.0.1/'\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; uhttp://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; urhttp://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; urlhttp://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; =http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0foo; url=http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: .5; url=http://127.0.0.1/\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 0; url=\r\n\r\n",
        "HTTP/1.1 200 OK\r\nRefresh: 5\r\nRefresh: 5\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: /a\r\nLocation: /a\r\n\r\n",
        "HTTP/1.1 103 Early Hints\r\nLink: </ok.css>; title=\"a, b\", <http://127.0.0.1/x>; rel=preload\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </ok.css>\r\nLink: <http://10.0.0.1/x>\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: not-a-link\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </unclosed\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </ok>; title=\"unclosed\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\n\r\n",
        "HTTP/1.0 100 Continue\r\n\r\n",
    };
    for (bad_heads) |head| {
        errdefer std.debug.print("expected rejected: {s}\n", .{head});
        try testing.expectEqual(@as(?ValidReply, null), validateReplyHeadWithOpen(head, true, 7, &open));
    }
}

test "preview security H-2 unit: parseWebSocketUpgrade and validateWebSocketReply RFC 6455 strictness" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==".*;
    const accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    const open = [_]PortPair{.{ .guest_port = 3000, .host_port = 20000 }};

    const good_req = "GET /ws HTTP/1.1\r\nHost: 3000.c7.localhost:20000\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";
    try testing.expectEqualStrings(&key, &(parseWebSocketUpgrade(good_req) orelse return error.TestUnexpectedResult));

    const bad_reqs = [_][]const u8{
        "POST /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        "GET /ws HTTP/1.0\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket, h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: short==\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: !!!!!!!!!!!!!!!!!!!!!!!!\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nContent-Length: 0\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n",
    };
    for (bad_reqs) |req| {
        try testing.expectEqual(@as(?[24]u8, null), parseWebSocketUpgrade(req));
    }

    try testing.expect(validateWebSocketReplyWithOpen(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nLink: </ok.css>\r\n\r\n",
        key,
        true,
        7,
        &open,
    ));

    const bad_101s = [_][]const u8{
        "HTTP/1.0 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nLocation: /ok\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nRefresh: 5\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nLink: <http://127.0.0.1/>\r\n\r\n",
    };
    for (bad_101s) |reply| {
        try testing.expect(!validateWebSocketReplyWithOpen(reply, key, true, 7, &open));
    }
}

test "preview security red-team 1: Link imagesrcset and anchor parameters are validated" {
    const open = [_]PortPair{.{ .guest_port = 3000, .host_port = 20000 }};
    const blocked = [_][]const u8{
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset=\"http://127.0.0.1:9222/json 1x\"\r\n\r\n",
        "HTTP/1.1 103 Early Hints\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset=\"/ok.png 1x, http://127.0.0.1:9222/json 2x\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset=\"/ok.png (a,b) 1x, http://169.254.169.254/latest 2x\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset=\"http://127.0.0.1:9222/json,\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset=\"/ok.png (unclosed, http://127.0.0.1/x 2x\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset=\"http:\\/\\/127.0.0.1/x 1x\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset*=utf-8''http%3A%2F%2F127.0.0.1%2Fx\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset*0=\"http://127.0.0.1/x\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; imagesrcset=\"\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; anchor=\"http://127.0.0.1:9222/json\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; anchor=\"http:\\/\\/127.0.0.1/\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; anchor*=utf-8''http%3A%2F%2F127.0.0.1%2F\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; anchor\r\n\r\n",
    };
    for (blocked) |head| {
        errdefer std.debug.print("expected blocked: {s}\n", .{head});
        try testing.expectEqual(@as(?ValidReply, null), validateReplyHeadWithOpen(head, true, 7, &open));
    }

    const allowed = [_][]const u8{
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset=\"/a-1x.png 1x, /a-2x.png 2x\"\r\n\r\n",
        "HTTP/1.1 103 Early Hints\r\nLink: </safe.png>; rel=preload; as=image; imagesrcset=\"http://3000.c7.localhost:20000/a.png 480w, https://example.com/b.png 2x\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; anchor=\"/base\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </safe.png>; rel=preload; anchor=\"http://3000.c7.localhost:20000/base\"\r\n\r\n",
    };
    for (allowed) |head| {
        errdefer std.debug.print("expected allowed: {s}\n", .{head});
        try testing.expect(validateReplyHeadWithOpen(head, true, 7, &open) != null);
    }
}

test "preview security red-team 2: Link mid-token quote desync and malformed link-param rejected" {
    const open = [_]PortPair{.{ .guest_port = 3000, .host_port = 20000 }};
    const blocked = [_][]const u8{
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; x=a\", <http://127.0.0.1:9222/json>; rel=preload; y=\"\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; x=a\"b\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; x=\"a\"b\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; x=foo bar\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; =val\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; x=\r\n\r\n",
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; bad name=val\r\n\r\n",
    };
    for (blocked) |head| {
        errdefer std.debug.print("expected blocked: {s}\n", .{head});
        try testing.expectEqual(@as(?ValidReply, null), validateReplyHeadWithOpen(head, true, 7, &open));
    }
    try testing.expect(validateReplyHeadWithOpen(
        "HTTP/1.1 200 OK\r\nLink: </ok.css>; rel=preload; as=style; crossorigin; title=\"a, <b, \\\"c\\\"\"\r\n\r\n",
        true,
        7,
        &open,
    ) != null);
}

test "preview security red-team 3: HEAD response with Content-Length is bodyless and drops trailing bytes" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();

    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const guest_port = std.mem.bigToNative(u16, addr.port);

    var next_id: u64 = 1;
    const forward = (try openFresh(&ports, &next_id, .forward, guest_port)).port;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;

    const established = "HTTP/1.1 200 Connection established\r\n\r\n";
    var req_buf: [512]u8 = undefined;
    var out: [4096]u8 = undefined;

    // 1. Hostile guest appends trailing bytes to a HEAD response with Content-Length > 0:
    // trailing bytes must NEVER be forwarded (both CONNECT and direct HTTP proxy).
    for ([_]bool{ true, false }) |via_connect| {
        var guest: ScriptedGuest = .{
            .listener = listener,
            .reply = "HTTP/1.1 200 OK\r\nContent-Length: 24\r\n\r\nSMUGGLED-TRAILING-BYTES!",
            .keep_open_ms = 200,
        };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const got = if (via_connect) blk: {
            const req = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\nHEAD /file HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ guest_port, forward, guest_port, forward, guest_port, forward });
            const raw = try exchange(proxy, req, &out);
            try testing.expect(std.mem.startsWith(u8, raw, established));
            break :blk raw[established.len..];
        } else blk: {
            const req = try std.fmt.bufPrint(&req_buf, "HEAD http://{d}.c7.localhost:{d}/file HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ guest_port, forward, guest_port, forward });
            break :blk try exchange(proxy, req, &out);
        };
        try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 24\r\nConnection: close\r\n\r\n", got);
    }

    // 2. Compliant guest answers HEAD with Content-Length: 10000 and keeps socket open:
    // exchange finishes immediately instead of hanging for 10000 bytes.
    {
        var guest: ScriptedGuest = .{
            .listener = listener,
            .reply = "HTTP/1.1 200 OK\r\nContent-Length: 10000\r\n\r\n",
            .keep_open_ms = 2500,
        };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const started = nowMs();
        const req = try std.fmt.bufPrint(&req_buf, "HEAD /file HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ guest_port, forward });
        const got = try exchange(forward, req, &out);
        const elapsed = nowMs() - started;
        try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 10000\r\nConnection: close\r\n\r\n", got);
        try testing.expect(elapsed < 1000);
    }
}

test "preview security red-team 4: excessive 1xx interim heads are rejected" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();

    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const guest_port = std.mem.bigToNative(u16, addr.port);

    var next_id: u64 = 1;
    const forward = (try openFresh(&ports, &next_id, .forward, guest_port)).port;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;
    var out: [4096]u8 = undefined;

    // 9x 100 Continue in one burst exceeds interim_heads_max (8) -> 502 Bad Gateway.
    const one_100 = "HTTP/1.1 100 Continue\r\n\r\n";
    const nine_100 = one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    {
        var guest: ScriptedGuest = .{ .listener = listener, .reply = nine_100 };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const got = try previewExchange(proxy, guest_port, forward, true, &out);
        try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 502 "));
    }

    // Positive contrast: 8x 100 Continue followed by 200 OK succeeds.
    const eight_100 = one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ one_100 ++ "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    {
        var guest: ScriptedGuest = .{ .listener = listener, .reply = eight_100 };
        const t = try std.Thread.spawn(.{}, ScriptedGuest.serveOnce, .{&guest});
        defer t.join();
        const got = try previewExchange(proxy, guest_port, forward, true, &out);
        try testing.expect(std.mem.indexOf(u8, got, "HTTP/1.1 200 OK\r\n") != null);
    }

    // Slowloris reply head drip: 1 byte every 40ms with total reply_head_ms = 250ms must terminate
    // at the absolute head_deadline rather than resetting reply_head_ms on every byte.
    {
        var e = try Ends.make();
        e.reply_head_ms = 250;
        defer sys.close(e.client);
        const Drip = struct {
            fn run(fd: Fd) void {
                defer sys.close(fd);
                const partial = "HTTP/1.1 200 OK\r\nX-Slow: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
                for (partial) |ch| {
                    sendAll(fd, &.{ch}) catch return;
                    sys.sleepMs(40);
                }
            }
        };
        const started = nowMs();
        const relay = try std.Thread.spawn(.{}, Ends.exchange, .{ &e, 0, 5000 });
        const server = try std.Thread.spawn(.{}, Drip.run, .{e.server});
        relay.join();
        const elapsed = nowMs() - started;
        server.join();
        try testing.expect(elapsed >= 200 and elapsed < 1000);
    }
}

test "preview security red-team 5: handshakeWebSocket exits promptly when mac client disconnects" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var ports: Ports = undefined;
    try ports.init(testing.allocator, undefined, agentIn(&dir), 7);
    defer ports.closeAll();
    var agent: FakeAgent = .{ .fd = try io.socket.listen(ports.agentPath()) };
    defer sys.close(agent.fd);
    try agent.start();
    defer agent.stop();

    const listener = try bindLoopback(false, 0);
    defer sys.close(listener);
    var addr: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    const guest_port = std.mem.bigToNative(u16, addr.port);

    var next_id: u64 = 1;
    const forward = (try openFresh(&ports, &next_id, .forward, guest_port)).port;
    const proxy = (try openFresh(&ports, &next_id, .preview, 0)).port;

    const SlowGuest = struct {
        listener: Fd,
        ended_ms: std.atomic.Value(u64) = .init(0),
        fn run(s: *@This()) void {
            if (!(io.socket.pollReadable(s.listener, 5000) catch false)) return;
            const conn = (io.socket.acceptNext(s.listener) catch return) orelse return;
            defer sys.close(conn);
            setBlocking(conn);
            var buf: [1024]u8 = undefined;
            var got: usize = 0;
            while (std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") == null and got < buf.len) {
                if (!(io.socket.pollReadable(conn, 2000) catch false)) return;
                const n = io.socket.recvSome(conn, buf[got..]) catch return;
                const r = n orelse return;
                if (r == 0) return;
                got += r;
            }
            // Never answer; wait up to 2.5s for the proxy to close the guest socket after mac left.
            const started = nowMs();
            if (io.socket.pollReadable(conn, 2500) catch false) {
                var tmp: [16]u8 = undefined;
                const n = c.recv(conn, &tmp, tmp.len, 0);
                if (n <= 0) s.ended_ms.store(nowMs() - started + 1, .release);
            }
        }
    };
    var slow: SlowGuest = .{ .listener = listener };
    const t = try std.Thread.spawn(.{}, SlowGuest.run, .{&slow});
    var joined = false;
    defer if (!joined) t.join();

    var req_buf: [512]u8 = undefined;
    var out: [512]u8 = undefined;
    {
        const fd = connectLoopback(proxy) orelse return error.Refused;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        const connect = try std.fmt.bufPrint(&req_buf, "CONNECT {d}.c7.localhost:{d} HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\n\r\n", .{ guest_port, forward, guest_port, forward });
        try sendAll(fd, connect);
        try testing.expectEqual(@as(u16, 200), try statusOf(try replyHead(fd, &out)));
        const ws_req = try std.fmt.bufPrint(&req_buf, "GET /ws HTTP/1.1\r\nHost: {d}.c7.localhost:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n", .{ guest_port, forward });
        try sendAll(fd, ws_req);
        sys.sleepMs(50);
    }
    // Client closed; proxy must abort handshakeWebSocket and close guest promptly (< 1000 ms).
    t.join();
    joined = true;
    const ended = slow.ended_ms.load(.acquire);
    try testing.expect(ended > 0 and ended < 1000);
}
