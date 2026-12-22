//! What a helper says once, a sign-in link and the end of a held request, reaches the engine
//! whatever stood in its way: a queue that was full, a start under way, a vault that waits for a
//! value, a log that could not be written. The helper's socket is served by the real server
//! (`helper_runner.serve`) over its real lists (`helper_runner.owed`), and read by the real driver.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const client_mod = @import("client");
const support = @import("support");
const helper_daemon = @import("helper_daemon");
const helper_runner = @import("helper_runner");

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
    ends: owed.Ends = undefined,
    /// Its lifeline is handed over only once this is set: a start is not done without it.
    gives_line: std.atomic.Value(bool) = .init(true),
    asked_again: std.atomic.Value(u32) = .init(0),
    line: ?[2]sys.Fd = null,

    fn start(h: *Helper, data: []const u8) !void {
        h.links = .{ .numbers = &h.numbers };
        h.ends = .{ .numbers = &h.numbers };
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
        try h.server.start();
    }

    fn stop(h: *Helper) void {
        h.server.stop();
        h.links.end();
        if (h.lock) |*l| l.release();
        if (h.line) |fds| sys.close(fds[0]);
    }

    fn command(ctx: *anyopaque, _: *serve.Conn, cmd: *const control.Command) control.Reply {
        const h: *Helper = @ptrCast(@alignCast(ctx));
        switch (cmd.*) {
            .status => return .{ .status = .{ .generation = h.generation, .phase = .booted, .policy_epoch = 1 } },
            .ask_again => {
                h.links.again(&h.server, now());
                h.ends.again(&h.server, now());
                _ = h.asked_again.fetchAdd(1, .release);
                return .ok;
            },
            .taken => |t| {
                h.links.taken(t.n);
                h.ends.taken(t.n);
                return .ok;
            },
            else => return .ok,
        }
    }

    fn connect(_: *anyopaque, _: u16) ?serve.Fd {
        return null;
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
        h.ends.beatAt(&h.server, now(), beat_ns);
    }

    /// Whether nothing is owed any more.
    fn quit(h: *Helper) anyerror!bool {
        h.links.mutex.lock();
        defer h.links.mutex.unlock();
        h.ends.mutex.lock();
        defer h.ends.mutex.unlock();
        return h.links.len == 0 and h.ends.len == 0;
    }

    fn sayLink(h: *Helper) void {
        var l = owed.Link.init(url, now()).?;
        defer l.forget();
        h.links.say(&h.server, &l, now());
    }

    fn sayEnd(h: *Helper) void {
        h.ends.say(&h.server, &owed.End.init(@splat(0xab), .closed), now());
    }
};

fn driverOf(data: []const u8) !*drivers.HelperDriver {
    return drivers.HelperDriver.init(gpa, .{
        .data_dir = data,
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

test "a link and the end of a hold said into a full queue come once it has room" {
    var tmp = try support.TmpDir.make("so-full");
    defer tmp.remove();
    var h: Helper = .{ .computer = 9, .generation = 3 };
    try h.start(tmp.path());
    defer h.stop();
    h.sayLink();
    h.sayEnd();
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
            return x.events_dropped.load(.acquire) >= 3;
        }
    }.f);
    while (sink.take()) |_| {}
    const Seen = struct {
        sink: *drivers.Sink,
        d: *drivers.HelperDriver,
        links: usize = 0,
        ends: usize = 0,

        fn both(s: *@This()) anyerror!bool {
            while (s.sink.take()) |p| switch (p) {
                .said => |x| {
                    switch (x.observation) {
                        .link_requested => s.links += 1,
                        .hold_ended => s.ends += 1,
                        else => return error.TestUnexpectedResult,
                    }
                    s.d.driver().taken(x.said);
                },
                .observation, .driver => {},
            };
            return s.links > 0 and s.ends > 0;
        }
    };
    var seen: Seen = .{ .sink = sink, .d = d };
    try until(&h, &seen, Seen.both);
    try until(&h, &h, Helper.quit);
}
