//! What a helper says once, a sign-in link, a held request and its end, reaches the engine
//! whatever stood in its way: a queue that was full, a start under way, a vault that waits for a
//! value, a log that could not be written. The helper's socket is served by the real server
//! (`helper_runner.serve`) over its real lists (`helper_runner.owed`), and read by the real driver.
//! And a sign-in's callback port, a real one (`helper_runner.signin`), is let go of once its sign-in
//! is done.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const client_mod = @import("client");
const support = @import("support");
const helper_daemon = @import("helper_daemon");
const helper_runner = @import("helper_runner");
const signin = @import("signin");
const hold = @import("boundary").hold;

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const socket = io.socket;
const control = helper_daemon.control;
const lease_mod = helper_daemon.lease;
const lock_mod = helper_daemon.lock;
const serve = helper_runner.serve;
const owed = helper_runner.owed;
const testing = std.testing;
const gpa = testing.allocator;
const accepted = support.accepted;

const url = "https://example.com/login?state=abc";
const no_clock = 60 * 60 * 1000;
/// How long a test waits for what must come.
const patience_ms = 20_000;
/// The beat of these tests' helper (`owed.beat_ns` is the real one's).
const beat_ns = 20 * std.time.ns_per_ms;

/// A booted helper that holds its computer's lock and serves its socket, and says what a managed
/// one does of what it owes.
const Helper = struct {
    computer: u64,
    generation: u32,
    server: serve.Server = undefined,
    lock: ?lock_mod.Lock = null,
    numbers: owed.Numbers = .{},
    links: owed.Links = undefined,
    asks: owed.Asks = undefined,
    /// Its lifeline is handed over only once this is set: a start is not done without it.
    gives_line: std.atomic.Value(bool) = .init(true),
    asked_again: std.atomic.Value(u32) = .init(0),
    line: ?[2]sys.Fd = null,
    ports: helper_runner.signin.Ports = undefined,
    guest: Guest = .{},
    /// One from before `numbered`: it refuses that, and says once that a port is finished.
    older: bool = false,
    /// The closes of a port it still loses, with the connection each came on: done or not, as
    /// `loses_done` says, and never answered.
    loses: std.atomic.Value(u32) = .init(0),
    loses_done: bool = false,
    /// The opens of a port whose answer it still loses, the port bound.
    loses_opens: std.atomic.Value(u32) = .init(0),
    /// The requests held for you.
    holds: hold.Table = undefined,
    /// What the rules in force say of each of them; set before `applyVersion` alone.
    action: hold.Action = .hold,

    fn start(h: *Helper, data: []const u8) !void {
        h.links = .{ .numbers = &h.numbers };
        h.asks = .init(&h.numbers);
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/h", .{data}));
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/computers", .{data}));
        var name: [18]u8 = undefined;
        const folder = lease_mod.folderName(&name, h.computer);
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/computers/{s}", .{ data, folder }));
        h.lock = (try lock_mod.tryTake(try sys.pathZ(&buf, "{s}/computers/{s}/{s}", .{ data, folder, lock_mod.file_name }))) orelse return error.LockBusy;
        var sb: [socket.path_len_max + 1]u8 = undefined;
        h.server = .{
            .gpa = gpa,
            .listener = try control.Listener.open(try control.socketPath(&sb, data, h.computer)),
            .target = .{ .ctx = h, .command_fn = command, .connect_fn = connect, .lifeline_fn = lifeline },
            .uid = sys.geteuid(),
        };
        const callback = try (control.Sockets{ .data_dir = data, .computer = h.computer }).path(&sb, .callback);
        try h.ports.init(gpa, &h.server, callback);
        try h.holds.initInPlace(gpa, .{ .ctx = h, .held = onHeld, .spent = onSpent, .decide = decide, .ended = onEnded }, 1, null);
        try h.guest.start(callback);
        try h.server.start();
    }

    fn stop(h: *Helper) void {
        h.ports.closeAll();
        h.guest.stop();
        h.holds.endAll();
        h.server.stop();
        h.holds.deinit();
        h.links.end();
        if (h.lock) |*l| l.release();
        if (h.line) |fds| sys.close(fds[0]);
    }

    fn command(ctx: *anyopaque, conn: *serve.Conn, cmd: *const control.Command) control.Reply {
        const h: *Helper = @ptrCast(@alignCast(ctx));
        switch (cmd.*) {
            .numbered => return if (h.older) .{ .err = .{ .code = .bad_command } } else .ok,
            .open_port => |o| {
                h.ports.open(o.port_id, o.link_url) catch return .{ .err = .{ .code = .refused } };
                if (h.loses_opens.load(.acquire) > 0) {
                    _ = h.loses_opens.fetchSub(1, .acq_rel);
                    _ = std.c.shutdown(conn.fd, 2);
                }
                return .ok;
            },
            .close_port => |k| {
                const lost = h.loses.load(.acquire) > 0;
                if (!lost or h.loses_done) h.ports.close(k.port_id);
                if (lost) {
                    _ = h.loses.fetchSub(1, .acq_rel);
                    _ = std.c.shutdown(conn.fd, 2);
                }
                return .ok;
            },
            .status => return .{ .status = .{ .generation = h.generation, .phase = .booted, .policy_epoch = 1 } },
            .ask_again => {
                h.links.again(&h.server, now());
                h.asks.again(&h.server, now());
                h.holds.reraise();
                if (!h.older) h.ports.finishedAgain();
                _ = h.asked_again.fetchAdd(1, .release);
                return .ok;
            },
            .taken => |t| {
                h.links.taken(t.n);
                h.asks.taken(t.n);
                return .ok;
            },
            .answer => |a| {
                _ = h.holds.answer(.{ .key = a.key().?, .gen = a.line, .version = 0, .answer = if (a.answer == .allow_once) .once else .deny }) catch return .{ .err = .{ .code = .failed } };
                return .ok;
            },
            else => return .ok,
        }
    }

    fn connect(_: *anyopaque, _: u16) ?serve.Fd {
        return null;
    }

    fn onHeld(ctx: *anyopaque, fp: *const hold.Fingerprint, copies: u16) void {
        const h: *Helper = @ptrCast(@alignCast(ctx));
        h.asks.isHeld(&h.server, fp, 1, copies, now());
    }

    fn onSpent(ctx: *anyopaque, key: hold.Key, line: u32) void {
        const h: *Helper = @ptrCast(@alignCast(ctx));
        h.asks.spent(&h.server, key, line, now());
    }

    fn onEnded(ctx: *anyopaque, fp: *const hold.Fingerprint, why: hold.Ended) void {
        const h: *Helper = @ptrCast(@alignCast(ctx));
        h.asks.ended(&h.server, fp.key, why, now());
    }

    fn stillHeld(h: *Helper, fp: *const hold.Fingerprint, version: u64, copies: u16) void {
        h.asks.stillHeld(&h.server, fp, version, copies, now(), beat_ns);
    }

    fn looked(h: *Helper) void {
        h.asks.looked(&h.server, now());
    }

    fn decide(ctx: *anyopaque, _: *const hold.Fingerprint) ?hold.Action {
        const h: *Helper = @ptrCast(@alignCast(ctx));
        return h.action;
    }

    /// A program of the computer sends the request `w`, which a rule holds.
    fn holdRequest(h: *Helper, w: *hold.Waiter) !void {
        switch (try h.holds.admit(w, .hold)) {
            .parked => {},
            .go, .refuse => return error.TestUnexpectedResult,
        }
    }

    fn lifeline(ctx: *anyopaque) ?serve.Fd {
        const h: *Helper = @ptrCast(@alignCast(ctx));
        if (!h.gives_line.load(.acquire) or h.line != null) return null;
        var fds: [2]sys.Fd = undefined;
        if (std.c.pipe(&fds) != 0) return null;
        h.line = fds;
        return fds[1];
    }

    fn now() u64 {
        return sys.tryAwakeNs() catch 0;
    }

    /// The supervisor's tick.
    fn beat(h: *Helper) void {
        h.links.beatAt(&h.server, now(), beat_ns);
        h.asks.beatAt(&h.server, now(), beat_ns);
        h.holds.eachParked(h, stillHeld, looked);
    }

    /// Whether nothing is owed any more.
    fn quit(h: *Helper) anyerror!bool {
        h.links.mutex.lock();
        defer h.links.mutex.unlock();
        h.asks.ends.mutex.lock();
        defer h.asks.ends.mutex.unlock();
        h.asks.spents.mutex.lock();
        defer h.asks.spents.mutex.unlock();
        h.asks.held.mutex.lock();
        defer h.asks.held.mutex.unlock();
        for (h.asks.held.told[0..h.asks.held.len]) |*t| if (!t.taken) return false;
        return h.links.len == 0 and h.asks.ends.len == 0 and h.asks.spents.len == 0;
    }

    fn sayLink(h: *Helper) void {
        h.sayLinkOf(url);
    }

    fn sayLinkOf(h: *Helper, text: []const u8) void {
        var l = owed.Link.init(text, now()).?;
        defer l.forget();
        h.links.say(&h.server, &l, now());
    }

    fn sayEnd(h: *Helper) void {
        h.asks.ended(&h.server, @splat(0xab), .closed, now());
    }
};

/// The program in the computer that waits for a sign-in's callback: it takes each one libkrun would
/// connect, and answers that the sign-in arrived.
const Guest = struct {
    listen: sys.Fd = undefined,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    got: std.atomic.Value(u32) = .init(0),

    fn start(g: *Guest, callback: []const u8) !void {
        g.listen = try socket.listen(callback);
        g.thread = try std.Thread.spawn(.{}, run, .{g});
    }

    fn stop(g: *Guest) void {
        const t = g.thread orelse return;
        g.stopping.store(true, .release);
        t.join();
        sys.close(g.listen);
    }

    fn run(g: *Guest) void {
        while (!g.stopping.load(.acquire)) {
            if (!(socket.pollReadable(g.listen, 10) catch false)) continue;
            const fd = (socket.acceptNext(g.listen) catch null) orelse continue;
            defer sys.close(fd);
            if (!whole(fd)) continue;
            socket.sendAll(fd, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok") catch continue;
            _ = g.got.fetchAdd(1, .release);
        }
    }

    /// Reads a request to its end. macOS gives an accepted socket the listener's O_NONBLOCK.
    fn whole(fd: sys.Fd) bool {
        var buf: [2048]u8 = undefined;
        while (socket.pollReadable(fd, 5_000) catch false) {
            const n = (socket.recvSome(fd, &buf) catch return false) orelse continue;
            if (n == 0) return true;
        }
        return false;
    }
};

/// The browser: how many links it was sent to.
const Browser = struct {
    var sent: std.atomic.Value(u32) = .init(0);

    fn open(_: *anyopaque, _: []const u8, _: []const []const u8) error{ Failed, TimedOut }!void {
        _ = sent.fetchAdd(1, .release);
    }
};

fn driverOf(data: []const u8) !*drivers.HelperDriver {
    return drivers.HelperDriver.init(gpa, .{
        .data_dir = data,
        .opener_runner = .{ .ctx = &Browser.sent, .run = Browser.open },
        .helper_bin = "/usr/bin/false",
        .base_disk_path = "/nonexistent/base.raw",
        .start_timeout_ms = patience_ms,
        .cmd_timeout_ms = 5_000,
        .poll_ms = 5,
        .workers = 1,
    });
}

/// Waits, the helper's tick going on, until `done(ctx)`.
fn until(h: *Helper, ctx: anytype, comptime done: fn (@TypeOf(ctx)) anyerror!bool) !void {
    const from = Helper.now();
    while (!try done(ctx)) {
        if (Helper.now() -| from > patience_ms * std.time.ns_per_ms) return error.Timeout;
        h.beat();
        sys.sleepMs(5);
    }
}

const Links = struct {
    cl: *client_mod.ReadClient,
    want: usize,

    fn there(l: Links) anyerror!bool {
        const p = (try l.cl.snapshot()).ok;
        defer gpa.destroy(p);
        return p.links.len == l.want;
    }
};

/// A computer whose start waits for its helper, in an engine that then died.
fn starting(data: []const u8) !u64 {
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    const cl = try client_mod.Client.open(gpa, data, .{ .retries = 0 });
    const id = (try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("work"), .network_mode = .limited } } }))).computer.computer;
    try support.waitIdle(data);
    mock.mutex.lock();
    mock.mode = .hold;
    mock.mutex.unlock();
    _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = id } } }));
    cl.close();
    try r.kill(gpa);
    return @backingInt(id);
}

test "a link said while a start is under way is shown once the start is done" {
    var tmp = try support.TmpDir.make("so-start");
    defer tmp.remove();
    var h: Helper = .{ .computer = try starting(tmp.path()), .generation = 1, .gives_line = .init(false) };
    try h.start(tmp.path());
    defer h.stop();
    h.sayLink();
    const d = try driverOf(tmp.path());
    defer d.deinit();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = d.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    const cl = try client_mod.ReadClient.open(gpa, tmp.path(), .{});
    defer cl.close();
    try until(&h, &h, struct {
        fn f(x: *Helper) anyerror!bool {
            return x.asked_again.load(.acquire) > 0;
        }
    }.f);
    h.gives_line.store(true, .release);
    try until(&h, Links{ .cl = cl, .want = 1 }, Links.there);
    try until(&h, &h, Helper.quit);
}

/// A running computer with no operation under way, in an engine that then stopped. With `secret`,
/// the engine holds a secret whose value the next one, with a Keychain of its own, does not find.
fn running(data: []const u8, secret: bool) !struct { computer: u64, secret: ?api.SecretId } {
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    const cl = try client_mod.Client.open(gpa, data, .{ .retries = 0 });
    const id = (try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("work"), .network_mode = .limited } } }))).computer.computer;
    try support.waitIdle(data);
    _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = id } } }));
    try support.waitIdle(data);
    var added: ?api.SecretId = null;
    if (secret) {
        var hosts: api.SecretHosts = .{};
        try hosts.append(try api.Host.init("api.example.com"));
        added = (try accepted(try cl.call(&.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init("a-value-nobody-says") } } }))).secret.secret;
    }
    cl.close();
    try r.stop(gpa);
    return .{ .computer = @backingInt(id), .secret = added };
}

test "a link said while the vault waits for a value is shown once it waits no more" {
    var tmp = try support.TmpDir.make("so-vault");
    defer tmp.remove();
    const made = try running(tmp.path(), true);
    var h: Helper = .{ .computer = made.computer, .generation = 1 };
    try h.start(tmp.path());
    defer h.stop();
    h.sayLink();
    const d = try driverOf(tmp.path());
    defer d.deinit();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = d.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    try until(&h, r, struct {
        fn f(x: *support.Running) anyerror!bool {
            return @atomicLoad(u64, &x.engine.rt.stats.gated, .monotonic) > 0;
        }
    }.f);
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    defer cl.close();
    _ = try accepted(try cl.call(&.{ .secrets = .{ .delete = .{ .secret = made.secret.? } } }));
    const reader = try client_mod.ReadClient.open(gpa, tmp.path(), .{});
    defer reader.close();
    try until(&h, Links{ .cl = reader, .want = 1 }, Links.there);
    try until(&h, &h, Helper.quit);
}

/// The machine's calls, of which every write fails while `broken`.
const Broken = struct {
    var broken: std.atomic.Value(bool) = .init(false);
    const vtable: sys.Sys.VTable = blk: {
        var v = support.no_flush_sys.vtable.*;
        v.writeAll = writeAll;
        v.pwriteAll = pwriteAll;
        break :blk v;
    };
    const ops: sys.Sys = .{ .ctx = support.no_flush_sys.ctx, .vtable = &vtable };

    fn writeAll(ctx: *anyopaque, fd: sys.Fd, bytes: []const u8) sys.WriteError!void {
        if (broken.load(.acquire)) return error.WriteFailed;
        return support.no_flush_sys.vtable.writeAll(ctx, fd, bytes);
    }

    fn pwriteAll(ctx: *anyopaque, fd: sys.Fd, bytes: []const u8, offset: u64) sys.WriteError!void {
        if (broken.load(.acquire)) return error.WriteFailed;
        return support.no_flush_sys.vtable.pwriteAll(ctx, fd, bytes, offset);
    }
};

test "a link an engine took and died before it wrote is shown by the next one" {
    var tmp = try support.TmpDir.make("so-write");
    defer tmp.remove();
    const made = try running(tmp.path(), false);
    var h: Helper = .{ .computer = made.computer, .generation = 1 };
    try h.start(tmp.path());
    defer h.stop();
    {
        const d = try driverOf(tmp.path());
        defer d.deinit();
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = d.driver(), .clock_interval_ms = no_clock, .ops = &Broken.ops });
        try until(&h, &h, struct {
            fn f(x: *Helper) anyerror!bool {
                return x.asked_again.load(.acquire) > 0;
            }
        }.f);
        Broken.broken.store(true, .release);
        defer Broken.broken.store(false, .release);
        h.sayLink();
        const ended = r.returnedWithin(patience_ms);
        r.engine.requestStop();
        r.thread.join();
        const result = r.result;
        r.engine.deinit(.crash);
        gpa.destroy(r);
        try testing.expect(ended);
        try testing.expectError(error.WriteFailed, result);
    }
    const d = try driverOf(tmp.path());
    defer d.deinit();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = d.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    const cl = try client_mod.ReadClient.open(gpa, tmp.path(), .{});
    defer cl.close();
    try until(&h, Links{ .cl = cl, .want = 1 }, Links.there);
    try until(&h, &h, Helper.quit);
}

/// What the driver reads of an engine: its state, and no secret.
const World = struct {
    state: *core.State,

    fn view(w: *World) drivers.EngineView {
        return .{ .ctx = w, .state_fn = stateOf, .secret_value_fn = noValue };
    }

    fn stateOf(ctx: *anyopaque) *const core.State {
        const w: *World = @ptrCast(@alignCast(ctx));
        return w.state;
    }

    fn noValue(_: *anyopaque, _: core.ids.SecretId, _: []u8) ?[]const u8 {
        return null;
    }
};

test "a link, a request held and the end of a hold said into a full queue come once it has room" {
    var tmp = try support.TmpDir.make("so-full");
    defer tmp.remove();
    var h: Helper = .{ .computer = 9, .generation = 3 };
    try h.start(tmp.path());
    defer h.stop();
    h.sayLink();
    h.sayEnd();
    var w: hold.Waiter = .{ .fp = .ofConnection("api.example.com", 443) };
    try h.holdRequest(&w);
    var world: World = .{ .state = try gpa.create(core.State) };
    defer gpa.destroy(world.state);
    world.state.init(@fromBackingInt(1));
    try world.state.computers.append(.{ .id = @fromBackingInt(9), .name = try api.ComputerName.init("work"), .state = .running, .network_mode = .limited, .last_checkpoint = null, .parent_computer = null, .parent_checkpoint = null, .op = null, .hosts = .{}, .read_hosts = .{}, .helper_gen = 3, .policy_epoch = 1, .acked_epoch = 1 });
    const sink = try gpa.create(drivers.Sink);
    defer gpa.destroy(sink);
    sink.* = .{};
    sink.setLive(&.{@fromBackingInt(9)});
    // What the programs of another computer ask for takes every place.
    for (0..drivers.Sink.observations_capacity) |_| try sink.observe(.{ .link_requested = .{ .computer = @fromBackingInt(7), .helper_gen = 1, .url = try api.Url.init("https://example.com/other") } });
    const d = try driverOf(tmp.path());
    defer d.deinit();
    d.driver().attach(sink);
    d.driver().setView(world.view());
    defer {
        d.driver().setView(null);
        d.driver().attach(null);
    }
    // The helper was reached, and what it said found no room.
    try until(&h, d, struct {
        fn f(x: *drivers.HelperDriver) anyerror!bool {
            return x.events_dropped.load(.acquire) >= 4;
        }
    }.f);
    while (sink.take()) |_| {}
    const Seen = struct {
        sink: *drivers.Sink,
        d: *drivers.HelperDriver,
        links: usize = 0,
        ends: usize = 0,
        held: usize = 0,

        fn all(s: *@This()) anyerror!bool {
            while (s.sink.take()) |p| switch (p) {
                .said => |x| {
                    switch (x.observation) {
                        .link_requested => s.links += 1,
                        .hold_ended => s.ends += 1,
                        .held => s.held += 1,
                        else => return error.TestUnexpectedResult,
                    }
                    s.d.driver().taken(x.said);
                },
                .observation, .driver => {},
            };
            return s.links > 0 and s.ends > 0 and s.held > 0;
        }
    };
    var seen: Seen = .{ .sink = sink, .d = d };
    try until(&h, &seen, Seen.all);
    try until(&h, &h, Helper.quit);
}

const c = std.c;

fn loopbackOf(port: u16) c.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
}

/// Whether another program can take `port` now.
fn isFree(port: u16) bool {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return false;
    defer sys.close(fd);
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr = loopbackOf(port);
    return c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) == 0;
}

fn freePort() !u16 {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.TestUnexpectedResult;
    defer sys.close(fd);
    var addr = loopbackOf(0);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return error.TestUnexpectedResult;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.getsockname(fd, @ptrCast(&addr), &len) != 0) return error.TestUnexpectedResult;
    return std.mem.bigToNative(u16, addr.port);
}

/// The sign-ins a program in the computer starts, one after the other, on the one port it always
/// takes, as `codex login` does.
const SignIns = struct {
    h: *Helper,
    data: []const u8,
    port: u16,
    n: u32 = 0,

    /// A program asks for its sign-in, you say yes, and the browser is sent to its link once the port
    /// is held.
    fn begin(s: *SignIns) !void {
        s.n += 1;
        const sent = Browser.sent.load(.acquire);
        var buf: [256]u8 = undefined;
        s.h.sayLinkOf(try std.fmt.bufPrint(&buf, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=s{d}", .{ s.port, s.n }));
        const reader = try client_mod.ReadClient.open(gpa, s.data, .{});
        defer reader.close();
        try until(s.h, Links{ .cl = reader, .want = 1 }, Links.there);
        const link = link: {
            const p = (try reader.snapshot()).ok;
            defer gpa.destroy(p);
            break :link p.links.items[0].id;
        };
        const cl = try client_mod.Client.open(gpa, s.data, .{ .retries = 0 });
        defer cl.close();
        _ = try accepted(try cl.call(&.{ .links = .{ .approve = .{ .link = link } } }));
        try until(s.h, sent, struct {
            fn f(before: u32) anyerror!bool {
                return Browser.sent.load(.acquire) > before;
            }
        }.f);
    }

    /// The provider sends the browser back: its connection, with the request on it and nothing read.
    fn callback(s: *SignIns) !sys.Fd {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.TestUnexpectedResult;
        errdefer sys.close(fd);
        socket.setTimeouts(fd, 5_000);
        var addr = loopbackOf(s.port);
        try testing.expectEqual(@as(c_int, 0), c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
        var buf: [256]u8 = undefined;
        try socket.sendAll(fd, try std.fmt.bufPrint(&buf, "GET /callback?code=1&state=s{d} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ s.n, s.port }));
        return fd;
    }

    fn arrived(s: *SignIns) !void {
        try until(s.h, s, struct {
            fn f(x: *SignIns) anyerror!bool {
                return x.h.guest.got.load(.acquire) == x.n;
            }
        }.f);
    }

    fn page(fd: sys.Fd) !void {
        var buf: [4096]u8 = undefined;
        const n = try socket.recvFull(fd, &buf);
        try testing.expectEqualStrings(signin.answer.received_page, buf[0..n]);
    }

    /// The port is nobody's, and the engine shows none open.
    fn letGo(s: *SignIns) !void {
        try until(s.h, s, struct {
            fn f(x: *SignIns) anyerror!bool {
                return isFree(x.port);
            }
        }.f);
        const reader = try client_mod.ReadClient.open(gpa, s.data, .{});
        defer reader.close();
        const p = (try reader.snapshot()).ok;
        defer gpa.destroy(p);
        try testing.expectEqual(@as(usize, 0), p.ports.len);
    }
};

const SignedIn = struct {
    tmp: support.TmpDir,
    h: Helper,
    s: SignIns,

    fn start(x: *SignedIn, name: []const u8, older: bool) !void {
        x.tmp = try support.TmpDir.make(name);
        errdefer x.tmp.remove();
        const made = try running(x.tmp.path(), false);
        x.h = .{ .computer = made.computer, .generation = 1, .older = older };
        try x.h.start(x.tmp.path());
        x.s = .{ .h = &x.h, .data = x.tmp.path(), .port = try freePort() };
    }

    fn end(x: *SignedIn) void {
        x.h.stop();
        x.tmp.remove();
    }

    fn engineOf(x: *SignedIn, d: *drivers.HelperDriver) !*support.Running {
        return support.Running.start(gpa, .{ .data = x.tmp.path(), .driver = d.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    }
};

fn stopEngine(r: *support.Running) void {
    r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
}

fn signInsOnOnePort(name: []const u8, older: bool) !void {
    var x: SignedIn = undefined;
    try x.start(name, older);
    defer x.end();
    const d = try driverOf(x.tmp.path());
    defer d.deinit();
    const r = try x.engineOf(d);
    defer stopEngine(r);
    // One more than the ports a helper opens at once.
    for (0..helper_runner.signin.ports_max + 1) |_| {
        try x.s.begin();
        const fd = try x.s.callback();
        defer sys.close(fd);
        try x.s.arrived();
        try SignIns.page(fd);
    }
    try x.s.letGo();
}

test "a sign-in on the port of the ones before it, in the same run, goes through" {
    try signInsOnOnePort("so-ports", false);
}

test "a sign-in on the port of the ones before it goes through with an older helper" {
    try signInsOnOnePort("so-ports-old", true);
}

test "a port whose sign-in ended while no engine ran is let go once one does" {
    var x: SignedIn = undefined;
    try x.start("so-ports-away", false);
    defer x.end();
    {
        const d = try driverOf(x.tmp.path());
        defer d.deinit();
        const r = try x.engineOf(d);
        defer stopEngine(r);
        try x.s.begin();
    }
    const fd = try x.s.callback();
    defer sys.close(fd);
    try x.s.arrived();
    try SignIns.page(fd);
    const d = try driverOf(x.tmp.path());
    defer d.deinit();
    const r = try x.engineOf(d);
    defer stopEngine(r);
    try x.s.letGo();
}

test "a port whose close was lost with its connection is closed on the next one" {
    for ([_]bool{ false, true }) |older| for ([_]bool{ false, true }) |done| {
        var x: SignedIn = undefined;
        try x.start("so-ports-lost", older);
        defer x.end();
        x.h.loses_done = done;
        x.h.loses.store(1, .release);
        const d = try driverOf(x.tmp.path());
        defer d.deinit();
        const r = try x.engineOf(d);
        defer stopEngine(r);
        try x.s.begin();
        const fd = try x.s.callback();
        defer sys.close(fd);
        try x.s.arrived();
        try x.s.letGo();
        try testing.expectEqual(@as(u32, 0), x.h.loses.load(.acquire));
        // The browser reads its page only now that the port is gone: it gets it whole.
        try SignIns.page(fd);
    };
}

/// The hosts whose held requests you are asked about now.
const Asked = struct {
    cl: *client_mod.ReadClient,
    want: usize,

    fn rows(cl: *client_mod.ReadClient) !*api.ReadReply {
        return cl.readReply(&.{ .network = .{ .list_asks = .{ .computer = null } } });
    }

    fn there(a: Asked) anyerror!bool {
        const p = try rows(a.cl);
        defer gpa.destroy(p);
        switch (p.*) {
            .network_list_asks => return held(p) == a.want,
            // Refused while a secret has no value: one being deleted has none until that is done.
            .refused => |code| return if (code == .not_allowed) false else error.TestUnexpectedResult,
            else => return error.TestUnexpectedResult,
        }
    }

    fn held(p: *const api.ReadReply) usize {
        var n: usize = 0;
        for (p.network_list_asks.rows.constSlice()) |*row| n += @intFromBool(row.status == .held);
        return n;
    }

    fn of(cl: *client_mod.ReadClient, host: []const u8) !?api.AskLineRow {
        const p = try rows(cl);
        defer gpa.destroy(p);
        for (p.network_list_asks.rows.constSlice()) |row| if (std.mem.eql(u8, row.host.slice(), host)) return row;
        return null;
    }
};

test "a request held while a start is under way is asked about once the start is done" {
    var tmp = try support.TmpDir.make("so-hstart");
    defer tmp.remove();
    var h: Helper = .{ .computer = try starting(tmp.path()), .generation = 1, .gives_line = .init(false) };
    try h.start(tmp.path());
    defer h.stop();
    var w: hold.Waiter = .{ .fp = .ofConnection("api.example.com", 443) };
    try h.holdRequest(&w);
    const d = try driverOf(tmp.path());
    defer d.deinit();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = d.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    defer stopEngine(r);
    const cl = try client_mod.ReadClient.open(gpa, tmp.path(), .{});
    defer cl.close();
    try until(&h, &h, struct {
        fn f(x: *Helper) anyerror!bool {
            return x.asked_again.load(.acquire) > 0;
        }
    }.f);
    h.gives_line.store(true, .release);
    try until(&h, Asked{ .cl = cl, .want = 1 }, Asked.there);
}

test "a request held while the vault waits for a value is asked about once it waits no more" {
    var tmp = try support.TmpDir.make("so-hvault");
    defer tmp.remove();
    const made = try running(tmp.path(), true);
    var h: Helper = .{ .computer = made.computer, .generation = 1 };
    try h.start(tmp.path());
    defer h.stop();
    var w: hold.Waiter = .{ .fp = .ofConnection("api.example.com", 443) };
    try h.holdRequest(&w);
    const d = try driverOf(tmp.path());
    defer d.deinit();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = d.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    defer stopEngine(r);
    try until(&h, r, struct {
        fn f(x: *support.Running) anyerror!bool {
            return @atomicLoad(u64, &x.engine.rt.stats.gated, .monotonic) > 0;
        }
    }.f);
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    defer cl.close();
    _ = try accepted(try cl.call(&.{ .secrets = .{ .delete = .{ .secret = made.secret.? } } }));
    const reader = try client_mod.ReadClient.open(gpa, tmp.path(), .{});
    defer reader.close();
    try until(&h, Asked{ .cl = reader, .want = 1 }, Asked.there);
}

test "a request held while every line of its computer waits is asked about once one of them is answered" {
    var x: SignedIn = undefined;
    try x.start("so-hroom", false);
    defer x.end();
    const h = &x.h;
    const share = core.limits.ask_lines_per_computer;
    var held: [share + 1]hold.Waiter = undefined;
    for (&held, 0..) |*w, i| {
        var host: [32]u8 = undefined;
        w.* = .{ .fp = .ofConnection(try std.fmt.bufPrint(&host, "h{d}.example.com", .{i}), 443) };
        try h.holdRequest(w);
    }
    const d = try driverOf(x.tmp.path());
    defer d.deinit();
    const r = try x.engineOf(d);
    defer stopEngine(r);
    const cl = try client_mod.Client.open(gpa, x.tmp.path(), .{ .retries = 0 });
    defer cl.close();
    const reader = try client_mod.ReadClient.open(gpa, x.tmp.path(), .{});
    defer reader.close();
    try until(h, Asked{ .cl = reader, .want = share }, Asked.there);
    const missing = for (&held) |*w| {
        if (try Asked.of(reader, w.fp.host()) == null) break w;
    } else return error.TestUnexpectedResult;
    const answered = if (missing == &held[0]) &held[1] else &held[0];
    const line = (try Asked.of(reader, answered.fp.host())).?;
    _ = try accepted(try cl.call(&.{ .network = .{ .answer_ask = .{ .computer = line.computer, .fingerprint = line.fingerprint, .line = line.line, .action = .allow_once, .revision = line.revision } } }));
    // Its program goes on with your yes, and the line closes.
    const Goes = struct {
        h: *Helper,
        w: *hold.Waiter,

        fn on(g: @This()) anyerror!bool {
            if (g.h.holds.parked(g.w)) return false;
            return g.h.holds.spend(g.w.outcome.?.go.?);
        }
    };
    try until(h, Goes{ .h = h, .w = answered }, Goes.on);
    const Now = struct {
        cl: *client_mod.ReadClient,
        host: []const u8,

        fn asked(n: @This()) anyerror!bool {
            return (try Asked.of(n.cl, n.host)) != null;
        }
    };
    try until(h, Now{ .cl = reader, .host = missing.fp.host() }, Now.asked);
    try testing.expect(try Asked.there(.{ .cl = reader, .want = share }));
}

test "you are asked no more about a request once a rule of yours lets it go, or refuses it" {
    for ([_]hold.Action{ .allow, .deny }) |action| {
        errdefer std.debug.print("a rule that says {t}\n", .{action});
        var x: SignedIn = undefined;
        try x.start("so-hruled", false);
        defer x.end();
        const h = &x.h;
        // As many as the computer may have lines: with those kept, no other request would be asked about.
        var held: [core.limits.ask_lines_per_computer]hold.Waiter = undefined;
        for (&held, 0..) |*w, i| {
            var host: [32]u8 = undefined;
            w.* = .{ .fp = .ofConnection(try std.fmt.bufPrint(&host, "h{d}.example.com", .{i}), 443) };
            try h.holdRequest(w);
        }
        const d = try driverOf(x.tmp.path());
        defer d.deinit();
        const r = try x.engineOf(d);
        defer stopEngine(r);
        const cl = try client_mod.ReadClient.open(gpa, x.tmp.path(), .{});
        defer cl.close();
        try until(h, Asked{ .cl = cl, .want = held.len }, Asked.there);
        h.action = action;
        h.holds.applyVersion(2);
        for (&held) |*w| try testing.expect(!h.holds.parked(w));
        const None = struct {
            fn left(c_: *client_mod.ReadClient) anyerror!bool {
                const p = try Asked.rows(c_);
                defer gpa.destroy(p);
                return p.network_list_asks.rows.len == 0;
            }
        };
        try until(h, cl, None.left);
    }
}

test "a sign-in whose port was bound and the answer lost goes on, and leaves the port free" {
    var x: SignedIn = undefined;
    try x.start("so-ports-open", false);
    defer x.end();
    x.h.loses_opens.store(1, .release);
    const d = try driverOf(x.tmp.path());
    defer d.deinit();
    const r = try x.engineOf(d);
    defer stopEngine(r);
    try x.s.begin();
    try testing.expectEqual(@as(u32, 0), x.h.loses_opens.load(.acquire));
    const fd = try x.s.callback();
    defer sys.close(fd);
    try x.s.arrived();
    try SignIns.page(fd);
    try x.s.letGo();
}

test "a sign-in given up and started again goes through, each time" {
    for ([_]bool{ false, true }) |older| {
        var x: SignedIn = undefined;
        try x.start("so-ports-again", older);
        defer x.end();
        const d = try driverOf(x.tmp.path());
        defer d.deinit();
        const r = try x.engineOf(d);
        defer stopEngine(r);
        // Its tab is closed before the provider answers, more often than a helper has ports.
        for (0..helper_runner.signin.ports_max + 1) |_| try x.s.begin();
        const fd = try x.s.callback();
        defer sys.close(fd);
        try until(&x.h, &x.h, struct {
            fn f(h: *Helper) anyerror!bool {
                return h.guest.got.load(.acquire) == 1;
            }
        }.f);
        try SignIns.page(fd);
        try x.s.letGo();
    }
}

test "as many sign-ins of a computer wait for their browser at once as the engine accepts" {
    var x: SignedIn = undefined;
    try x.start("so-ports-many", false);
    defer x.end();
    const d = try driverOf(x.tmp.path());
    defer d.deinit();
    const r = try x.engineOf(d);
    defer stopEngine(r);
    for (0..core.limits.ports_per_computer) |i| {
        errdefer std.debug.print("sign-in {d}\n", .{i + 1});
        x.s.port = try freePort();
        try x.s.begin();
    }
}
