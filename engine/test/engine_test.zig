//! The engine's loop, through its real files and socket:
//!
//! - it refuses to start, by name, on a data directory it must not use;
//! - its saved state and log rebuild the state after any stop, drop a torn last write, and stop
//!   with a named failure rather than forget an input;
//! - random calls, driver results and restarts, checked after every step: every client that
//!   follows holds exactly the state the engine had at the same event number
//!   (`app-shows-only-real-states`), and a call is carried out once
//!   (`repeated-call-does-nothing-twice`).

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const recorder = @import("recorder");
const drivers = @import("drivers");
const client_mod = @import("client");
const support = @import("support");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const socket = io.socket;
const testing = std.testing;
const gpa = testing.allocator;
const accepted = support.accepted;

fn startFails(expected: anyerror, opts: loop.Options) !void {
    if (loop.Engine.start(gpa, opts)) |e| {
        e.deinit(.crash);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(expected, err);
}

test "the engine refuses, by name, a data directory it must not use" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-start");
    defer tmp.remove();
    var buf: sys.PathBuf = undefined;

    // Open to others.
    const open_dir = try tmp.sub(&buf, "open");
    try sys.mkdirPrivate(open_dir);
    try sys.chmod(open_dir, 0o755);
    try startFails(error.InsecurePermissions, .{ .data = open_dir, .driver = mock.driver() });
    // A directory inside it open to the group.
    const inner = try tmp.sub(&buf, "inner");
    try sys.mkdirPrivate(inner);
    var rec_buf: sys.PathBuf = undefined;
    const rec = try sys.pathZ(&rec_buf, "{s}/record", .{inner});
    try sys.mkdirPrivate(rec);
    try sys.chmod(rec, 0o750);
    try startFails(error.InsecurePermissions, .{ .data = inner, .driver = mock.driver() });

    // A path too long for the socket.
    var long_buf: sys.PathBuf = undefined;
    const ds: [100]u8 = @splat('d');
    const long = try sys.pathZ(&long_buf, "{s}/{s}", .{ tmp.path(), &ds });
    try startFails(error.SocketPathTooLong, .{ .data = long, .driver = mock.driver() });
    // One with room for the engine's socket and not for a helper's: no computer would start there.
    const short = try sys.pathZ(&long_buf, "{s}/{s}", .{ tmp.path(), ds[0 .. 80 - tmp.path().len - 1] });
    try testing.expectEqual(@as(usize, 80), short.len);
    try startFails(error.SocketPathTooLong, .{ .data = short, .driver = mock.driver() });
    try testing.expectError(error.NotFound, sys.stat(short));

    // A layout of a later Ravine.
    const later = try tmp.sub(&buf, "later");
    try sys.mkdirPrivate(later);
    try sys.writeFileAtomic(later, "LAYOUT", "ravine-data 2\n");
    try startFails(error.VersionUnsupported, .{ .data = later, .driver = mock.driver() });

    // A second engine on the same data.
    const data = try tmp.sub(&buf, "data");
    const first = try loop.Engine.start(gpa, .{ .data = data, .driver = mock.driver() });
    defer first.deinit(.clean);
    try startFails(error.EngineAlreadyRunning, .{ .data = data, .driver = mock.driver() });
}

test "W4C-2: a second engine is refused whatever is removed or moved inside the data directory" {
    // What a user removes or moves while an engine runs, as one does a stale lock.
    const Change = enum { remove_lock_file, remove_socket, remove_lock_file_and_socket, remove_engine_dir, move_engine_dir };
    var let_in: usize = 0;
    for (std.enums.values(Change)) |change| {
        var mock: drivers.MockDriver = .{};
        var tmp = try support.TmpDir.make("eng-lock");
        defer tmp.remove();
        const first = try loop.Engine.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
        defer first.deinit(.crash);
        var buf: sys.PathBuf = undefined;
        var to_buf: sys.PathBuf = undefined;
        switch (change) {
            .remove_lock_file => try sys.unlink(try tmp.sub(&buf, "engine/lock")),
            .remove_socket => try sys.unlink(try tmp.sub(&buf, "run/engine.sock")),
            .remove_lock_file_and_socket => {
                try sys.unlink(try tmp.sub(&buf, "engine/lock"));
                try sys.unlink(try tmp.sub(&buf, "run/engine.sock"));
            },
            .remove_engine_dir => support.removeTree(gpa, try tmp.sub(&buf, "engine")),
            .move_engine_dir => try sys.rename(try tmp.sub(&buf, "engine"), try tmp.sub(&to_buf, "engine.old")),
        }
        var other: drivers.MockDriver = .{};
        if (loop.Engine.start(gpa, .{ .data = tmp.path(), .driver = other.driver() })) |second| {
            second.deinit(.crash);
            std.debug.print("{t}: a second engine started on the same data\n", .{change});
            let_in += 1;
        } else |err| try testing.expectEqual(error.EngineAlreadyRunning, err);
    }
    try testing.expectEqual(@as(usize, 0), let_in);
}

test "W4C-2: an engine whose data directory is moved or removed stops by name, and leaves the path to whoever is there" {
    // `replaced`: the directory is moved away and a second engine starts on its path.
    const Change = enum { moved, removed, replaced };
    var ran_on: usize = 0;
    for (std.enums.values(Change)) |change| {
        var mock: drivers.MockDriver = .{};
        var tmp = try support.TmpDir.make("eng-gone");
        defer tmp.remove();
        var data_buf: sys.PathBuf = undefined;
        const data = try tmp.sub(&data_buf, "data");
        var moved_buf: sys.PathBuf = undefined;
        const moved = try tmp.sub(&moved_buf, "data.moved");
        const r = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .clock_interval_ms = 20 });
        var stopped = false;
        errdefer if (!stopped) r.kill(gpa) catch {};
        // A client registers: an input the engine acknowledged, in its log.
        {
            const cl = try client_mod.Client.open(gpa, data, .{});
            cl.close();
        }
        var other: drivers.MockDriver = .{};
        var second: ?*loop.Engine = null;
        defer if (second) |s| s.deinit(.crash);
        var sock_buf: sys.PathBuf = undefined;
        const sock = try loop.datadir.socketPathOf(&sock_buf, data);
        var second_sock: ?sys.Info = null;
        switch (change) {
            .moved => try sys.rename(data, moved),
            .removed => support.removeTree(gpa, data),
            .replaced => {
                try sys.rename(data, moved);
                second = try loop.Engine.start(gpa, .{ .data = data, .driver = other.driver() });
                second_sock = try sys.stat(sock);
            },
        }
        const returned = r.returnedWithin(2000);
        stopped = true;
        const result = r.kill(gpa);
        const by_name = if (result) |_| false else |err| @as(anyerror, err) == error.DataDirectoryGone;
        if (!returned or !by_name) {
            const name = if (result) |_| "no failure" else |err| @errorName(err);
            std.debug.print("{t}: the engine returned by itself: {}, with {s}\n", .{ change, returned, name });
            ran_on += 1;
        }
        // The first engine, stopped, removed no socket of the second.
        if (second_sock) |held| {
            const now = sys.stat(sock) catch |err| {
                std.debug.print("{t}: the second engine's socket is gone: {t}\n", .{ change, err });
                return error.TestUnexpectedResult;
            };
            try testing.expect(now.sameFile(held));
        }
        // Nothing the first engine acknowledged is lost: its directory opens where it was moved.
        if (change == .moved) {
            const again = try loop.Engine.start(gpa, .{ .data = moved, .driver = mock.driver() });
            defer again.deinit(.clean);
            try testing.expectEqual(@as(usize, 1), again.state().sessions.len);
        }
    }
    try testing.expectEqual(@as(usize, 0), ran_on);
}

fn stateDigest(e: *const loop.Engine) [32]u8 {
    return api.digest(core.State, e.state());
}

/// A few calls that each change the state, waited on until their effects are done.
fn someCalls(cl: *client_mod.Client, data: []const u8, hosts: []const []const u8) !api.ComputerId {
    const main = (try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } }))).computer.computer;
    try support.waitIdle(data);
    for (hosts) |host| {
        _ = try accepted(try cl.call(&.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init(host) } } }));
        try support.waitIdle(data);
    }
    return main;
}

fn flipByte(path: [:0]const u8, at: u64) !void {
    const fd = try sys.open(path, .read_write_create);
    defer sys.close(fd);
    var b: [1]u8 = undefined;
    _ = try sys.preadFull(fd, &b, at);
    b[0] ^= 0xff;
    try sys.pwriteAll(fd, &b, at);
}

/// A client whose engine stops before it answers. It runs on a thread of its own, so the test can
/// free the stopped engine: its sockets close, and the client reads what the engine sent, if
/// anything, then the end, rather than waiting out its own time limit.
const Unanswered = struct {
    data: []const u8,
    /// The call it makes once it is open; null when opening is what the engine never answers.
    call: ?*const api.MutationCall = null,
    result: client_mod.Error!void = {},
    thread: std.Thread = undefined,

    fn start(self: *Unanswered) !void {
        self.thread = try std.Thread.spawn(.{}, go, .{self});
    }

    fn go(self: *Unanswered) void {
        self.result = self.run();
    }

    fn run(self: *Unanswered) client_mod.Error!void {
        const cl = try client_mod.Client.open(gpa, self.data, .{ .retries = 0, .io_timeout_ms = 10_000 });
        defer cl.close();
        if (self.call) |c| _ = try cl.call(c);
    }

    /// What the client was left with; no error when the engine answered it. Called once the
    /// engine is freed.
    fn finish(self: *Unanswered) client_mod.Error!void {
        self.thread.join();
        return self.result;
    }
};

test "the log and the saves rebuild the state, drop a torn write, and never forget an input" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-durable");
    defer tmp.remove();
    var buf: sys.PathBuf = undefined;
    const log_path = try tmp.sub(&buf, "engine/log");
    var a_buf: sys.PathBuf = undefined;
    const state_a = try tmp.sub(&a_buf, "engine/state.a");
    var b_buf: sys.PathBuf = undefined;
    const state_b = try tmp.sub(&b_buf, "engine/state.b");
    const opts: loop.Options = .{ .data = tmp.path(), .driver = mock.driver(), .save_every = 1000 };

    // A crash: the inputs replay from the log alone.
    var r = try support.Running.start(gpa, opts);
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    _ = try someCalls(cl, tmp.path(), &.{ "pypi.org", "api.github.com" });
    const digest = stateDigest(r.engine);
    const last_input = r.engine.state().last_input;
    cl.close();
    try r.kill(gpa);
    r = try support.Running.start(gpa, opts);
    try testing.expectEqualSlices(u8, &digest, &stateDigest(r.engine));
    try testing.expectEqual(last_input, r.engine.rt.store.replayed);
    try r.kill(gpa);

    // A torn last slot is dropped, and only it. Every start saves the state it found, so the
    // next input goes to the log's first slot. The engine stops right after it flushes that
    // input, a register, before its answer leaves and before its record lines are written: the
    // slot was never acknowledged, so a write of it cut short loses nothing anyone saw.
    var crash_opts = opts;
    crash_opts.crash_after_flushes = 1;
    r = try support.Running.start(gpa, crash_opts);
    var opening: Unanswered = .{ .data = tmp.path() };
    try opening.start();
    // An engine that goes on answering is ended, so that the test fails and does not wait for it.
    const returned = r.returnedWithin(5000);
    const crashed = if (returned) r.waitCrash(gpa) else r.kill(gpa);
    try testing.expectError(error.EngineUnreachable, opening.finish());
    try crashed;
    try testing.expect(returned);
    {
        const fd = try sys.open(log_path, .read_write_create);
        defer sys.close(fd);
        // The write stopped 50 bytes into the slot's content.
        try sys.truncate(fd, 50);
    }
    r = try support.Running.start(gpa, opts);
    try testing.expect(r.engine.rt.store.dropped_torn_tail);
    try testing.expectEqual(last_input, r.engine.state().last_input);
    // Inputs after the start's save: a register, then a call and the driver's results, from the
    // log's first slot.
    const cl1 = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    _ = try accepted(try cl1.call(&.{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("npmjs.org") } } }));
    try support.waitIdle(tmp.path());
    cl1.close();
    try testing.expect(r.engine.state().last_input >= last_input + 3);
    try r.kill(gpa);

    // A damaged slot with a good one after it is not a torn write: the engine stops.
    try flipByte(log_path, core.limits.log_slot_size + 100);
    try startFails(error.LogDamaged, opts);
    try flipByte(log_path, core.limits.log_slot_size + 100);

    // A clean stop saves. If that save is found damaged, the save before and the slots kept since
    // rebuild the same state.
    r = try support.Running.start(gpa, opts);
    const before_save = stateDigest(r.engine);
    try r.stop(gpa);
    const newest = if ((try sys.stat(state_b)).size > 0) state_b else state_a;
    try flipByte(newest, 300);
    r = try support.Running.start(gpa, opts);
    try testing.expectEqualSlices(u8, &before_save, &stateDigest(r.engine));
    try r.stop(gpa);

    // A damaged save with inputs written after it, over the log's first slot: the engine stops,
    // by name, rather than forget them.
    r = try support.Running.start(gpa, opts);
    const cl2 = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    _ = try accepted(try cl2.call(&.{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("crates.io") } } }));
    try support.waitIdle(tmp.path());
    cl2.close();
    const newest_save = r.engine.rt.store.newest;
    try r.kill(gpa);
    try flipByte(if (newest_save == .b) state_b else state_a, 300);
    try startFails(error.LogDamaged, opts);

    // Both saves damaged.
    try flipByte(if (newest_save == .b) state_a else state_b, 300);
    try startFails(error.StateDamaged, opts);
}

test "a record ahead of the engine's log stops the start" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-ahead");
    defer tmp.remove();
    var buf: sys.PathBuf = undefined;
    const log_path = try tmp.sub(&buf, "engine/log");
    const opts: loop.Options = .{ .data = tmp.path(), .driver = mock.driver(), .save_every = 1000 };
    var r = try support.Running.start(gpa, opts);
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    _ = try someCalls(cl, tmp.path(), &.{"pypi.org"});
    const last_input = r.engine.state().last_input;
    cl.close();
    try r.kill(gpa);
    // The last input's slot is lost, though its record lines were written: the record saw an
    // input the engine no longer has. Starting would put out other events under the same
    // numbers, so the engine stops instead.
    {
        const fd = try sys.open(log_path, .read_write_create);
        defer sys.close(fd);
        try sys.truncate(fd, (last_input - 1) * core.limits.log_slot_size + 50);
    }
    try startFails(error.RecordAheadOfEngine, opts);
}

test "a saved state of a later or an earlier format is refused by name" {
    // 2..10 are older formats before v11; one past the newest is a later format. Format 11 is
    // migrated on load, and 12 is the one written with no computer paused for its disk.
    for ([_]u16{ 2, 3, 4, 5, 6, 7, 8, 9, 10, core.codec.state_format_version + 1 }) |format| {
        var mock: drivers.MockDriver = .{};
        var tmp = try support.TmpDir.make("eng-format");
        defer tmp.remove();
        const opts: loop.Options = .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys };
        const e = try loop.Engine.start(gpa, opts);
        e.deinit(.clean);
        var buf: sys.PathBuf = undefined;
        const p = try tmp.sub(&buf, "engine/state.a");
        const bytes = try sys.readFileAlloc(gpa, p, core.codec.state_size_max);
        defer gpa.free(bytes);
        try std.testing.expectEqual(core.codec.state_format_uncaused, std.mem.readInt(u16, bytes[8..10], .little));
        std.mem.writeInt(u16, bytes[8..10], format, .little);
        core.codec.resealState(bytes);
        {
            const fd = try sys.open(p, .write_create);
            defer sys.close(fd);
            try sys.writeAll(fd, bytes);
        }
        try startFails(error.VersionUnsupported, opts);
    }
}

/// A connection that speaks the protocol by hand, for peers that misbehave.
const RawPeer = struct {
    fd: sys.Fd,
    buf: *io.socket.FrameBuf,
    /// The nonce the engine's welcome gave: every message after it echoes it.
    nonce: [api.nonce_size]u8 = @splat(0),

    fn open(data: []const u8) !RawPeer {
        var pbuf: sys.PathBuf = undefined;
        const fd = try io.socket.connect(try loop.datadir.socketPathOf(&pbuf, data));
        io.socket.setTimeouts(fd, 5000);
        const self: RawPeer = .{ .fd = fd, .buf = try gpa.create(io.socket.FrameBuf) };
        var h: api.Hello = .{ .versions = .{}, .role = .command };
        try h.versions.append(api.version);
        try io.socket.sendMessage(fd, self.buf, .hello, 0, 0, &io.socket.no_nonce, &h);
        var n: u64 = 0;
        const got = io.socket.readFrame(fd, self.buf, &n);
        try testing.expectEqual(api.Kind.welcome, got.message.header.kind);
        var w: api.Welcome = undefined;
        try io.socket.decodeBody(.welcome, &got.message, &w);
        var peer = self;
        peer.nonce = w.nonce;
        return peer;
    }

    fn close(self: *RawPeer) void {
        sys.close(self.fd);
        gpa.destroy(self.buf);
    }
};

fn timeCall(cl: *client_mod.Client, call: *const api.MutationCall) !u64 {
    const t0 = try sys.tryAwakeNs();
    _ = try cl.call(call);
    return try sys.tryAwakeNs() - t0;
}

/// A call that changes the state each time: a host allowed, then revoked.
fn hostCall(computer: api.ComputerId, i: usize) !api.MutationCall {
    const host = try api.Host.init(if (i % 2 == 0) "pypi.org" else "crates.io");
    return if (i % 4 < 2)
        .{ .network = .{ .allow_host = .{ .computer = computer, .host = host } } }
    else
        .{ .network = .{ .revoke_host = .{ .computer = computer, .host = host } } };
}

fn closedBadFrames(e: *const loop.Engine) bool {
    return e.stats.load(.closed_bad_frames) >= 1;
}

test "a stalled peer, a follower that does not read and idle peers never hold up a caller" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-slow");
    defer tmp.remove();

    // A peer that stalls mid-frame is given half a minute: every durable write may take seconds on
    // a disk other tests share (F_FULLFSYNC on a busy APFS), so the stall must outlast all the
    // calls together, and a call may take a third of it. A caller the peer held up would wait the
    // whole stall, past that third, and a loop it held up would see the peer let go before the
    // calls end.
    const stall_ms = 30_000;
    const main = main: {
        const r = try support.Running.start(gpa, .{
            .data = tmp.path(),
            .driver = mock.driver(),
            .io_timeout_ms = stall_ms,
            .out_queue_max = 4096,
            .clock_interval_ms = 3_600_000,
            .ops = &support.no_flush_sys,
        });
        var stopped = false;
        errdefer if (!stopped) r.stop(gpa) catch {};
        // A call waits at most a third of the stall: one held up by the peer fails.
        const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .io_timeout_ms = stall_ms / 3, .retries = 0 });
        defer cl.close();
        const made = try someCalls(cl, tmp.path(), &.{});

        // A peer that sends half a header and stops.
        var stalled = try RawPeer.open(tmp.path());
        defer stalled.close();
        var half: [api.header_size]u8 = undefined;
        api.encodeHeader(.{ .version = api.version, .kind = .register, .body_size = 0, .body_crc = 0, .session = 0, .number = 0 }, &half);
        try io.socket.sendAll(stalled.fd, half[0..32]);
        const stalled_at = try sys.tryAwakeNs();

        // A follower that asks for events and never reads them, with a small buffer.
        var deaf = try RawPeer.open(tmp.path());
        defer deaf.close();
        const small: c_int = 1024;
        _ = std.c.setsockopt(deaf.fd, std.c.SOL.SOCKET, std.c.SO.RCVBUF, &small, @sizeOf(c_int));
        const f: api.Follow = .{ .history = r.engine.state().history, .after = r.engine.state().lastEvent() };
        try io.socket.sendMessage(deaf.fd, deaf.buf, .follow, 0, 0, &deaf.nonce, &f);

        // The caller is answered, call after call, while both misbehave: each call within a third
        // of the stall, and all of them before the stalled peer's time runs out, so never after
        // the engine let it go.
        var worst: u64 = 0;
        var i: usize = 0;
        while (i < 12) : (i += 1) {
            const call = try hostCall(made, i);
            worst = @max(worst, try timeCall(cl, &call));
        }
        const calls_took = try sys.tryAwakeNs() - stalled_at;
        testing.expect(worst < stall_ms / 3 * std.time.ns_per_ms and calls_took < stall_ms * std.time.ns_per_ms) catch |err| {
            std.debug.print("the slowest call took {d} ms, all of them {d} ms, of a stall of {d} ms\n", .{ worst / std.time.ns_per_ms, calls_took / std.time.ns_per_ms, stall_ms });
            return err;
        };
        try testing.expectEqual(@as(u64, 0), r.engine.stats.load(.closed_bad_frames));
        // The follower that does not read is let go once its queue is full, and the caller is
        // still answered as fast.
        while (r.engine.stats.load(.closed_slow) == 0 and i < 400) : (i += 1) {
            const call = try hostCall(made, i);
            worst = @max(worst, try timeCall(cl, &call));
        }
        try testing.expect(r.engine.stats.load(.closed_slow) >= 1);
        try testing.expect(worst < stall_ms / 3 * std.time.ns_per_ms);
        stopped = true;
        try r.stop(gpa);
        break :main made;
    };

    // A stalled peer is let go once its time runs out, and idle peers that fill every connection
    // never keep a new caller out.
    const r = try support.Running.start(gpa, .{
        .data = tmp.path(),
        .driver = mock.driver(),
        .io_timeout_ms = 200,
        .clock_interval_ms = 3_600_000,
        .ops = &support.no_flush_sys,
    });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    {
        var stalled = try RawPeer.open(tmp.path());
        defer stalled.close();
        var half: [api.header_size]u8 = undefined;
        api.encodeHeader(.{ .version = api.version, .kind = .register, .body_size = 0, .body_crc = 0, .session = 0, .number = 0 }, &half);
        try io.socket.sendAll(stalled.fd, half[0..32]);
        try support.waitFor(10_000, r.engine, closedBadFrames);
    }
    {
        var idle: [loop.conns_max]RawPeer = undefined;
        var opened: usize = 0;
        defer for (idle[0..opened]) |*p| p.close();
        while (opened < loop.conns_max) : (opened += 1) idle[opened] = try RawPeer.open(tmp.path());
        const late = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
        defer late.close();
        _ = try accepted(try late.call(&.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("dns.google") } } }));
    }
    stopped = true;
    try r.stop(gpa);
}

fn closedFollowers(e: *const loop.Engine) bool {
    return e.stats.load(.closed_followers) >= loop.conns_max - loop.followers_max;
}

test "AUDIT-K: followers that would fill every connection never keep a caller out" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-followers");
    defer tmp.remove();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // An event to hand each follower, so that each shows its follow was taken.
    (try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 })).close();
    try support.waitIdle(tmp.path());
    const st = r.engine.state();
    const f: api.Follow = .{ .history = st.history, .after = @fromBackingInt(@backingInt(st.lastEvent()) - 1) };
    var followers: [loop.conns_max]RawPeer = undefined;
    var opened: usize = 0;
    defer for (followers[0..opened]) |*p| p.close();
    while (opened < loop.conns_max) : (opened += 1) {
        followers[opened] = try RawPeer.open(tmp.path());
        try io.socket.sendMessage(followers[opened].fd, followers[opened].buf, .follow, 0, 0, &followers[opened].nonce, &f);
        var n: u64 = 0;
        try testing.expectEqual(api.Kind.events, io.socket.readFrame(followers[opened].fd, followers[opened].buf, &n).message.header.kind);
    }
    // A caller, with no try again: it is let in at once.
    const late = client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 }) catch |err| {
        std.debug.print("a caller after {d} followers: {t}\n", .{ loop.conns_max, err });
        return err;
    };
    defer late.close();
    const status = try late.readReply(&.{ .engine = .status });
    gpa.destroy(status);
    // The followers that followed first made room for the last.
    try support.waitFor(10_000, r.engine, closedFollowers);
    stopped = true;
    try r.stop(gpa);
}

test "a checkpoint that fails leaves no label behind" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-label");
    defer tmp.remove();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var engine_stopped = false;
    errdefer if (!engine_stopped) r.stop(gpa) catch {};
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer cl.close();
    const main = try someCalls(cl, tmp.path(), &.{});
    mock.mutex.lock();
    mock.mode = .hold;
    mock.mutex.unlock();
    _ = try accepted(try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("doomed") } } }));
    const wait_t0 = sys.tryAwakeNs() catch 0;
    var backoff: support.Backoff = .{};
    while (true) {
        mock.mutex.lock();
        const held = mock.held_len;
        mock.mutex.unlock();
        if (held == 1) break;
        if ((sys.tryAwakeNs() catch 0) -| wait_t0 >= 5 * std.time.ns_per_s) return error.Timeout;
        backoff.wait();
    }
    _ = mock.release(.{ .failed = .failed });
    try support.waitIdle(tmp.path());
    // The label goes with its operation: only a checkpoint taken has a line, and it carries its
    // own label. No line of the record holds this one.
    var record_buf: sys.PathBuf = undefined;
    var found_buf: sys.PathBuf = undefined;
    try testing.expectEqual(@as(?[]const u8, null), try support.findInFiles(gpa, try tmp.sub(&record_buf, "record"), "doomed", &found_buf));
    engine_stopped = true;
    try r.stop(gpa);
}

const PendingAdd = struct {
    cl: *client_mod.Client,
    reply: client_mod.Error!api.Reply = error.OutcomeUnknown,

    fn run(self: *PendingAdd) void {
        var hosts: api.SecretHosts = .{};
        hosts.append(api.Host.init("api.github.com") catch return) catch return;
        self.reply = self.cl.call(&.{ .secrets = .{ .add = .{
            .name = api.SecretName.init("github") catch return,
            .allowed_hosts = hosts,
            .value = api.SecretValue.init("ghp_retry_value") catch return,
        } } });
    }
};

test "a secrets.add sent again after the engine stopped mid-call is the same call" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-secret-retry");
    defer tmp.remove();
    const opts: loop.Options = .{ .data = tmp.path(), .driver = mock.driver() };
    var first = try support.Running.start(gpa, opts);
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer cl.close();
    const main = try someCalls(cl, tmp.path(), &.{});
    try first.stop(gpa);
    // The engine stops right after it flushes the `secrets.add`, before its answer leaves.
    var crash_opts = opts;
    crash_opts.crash_after_flushes = 1;
    var r = try support.Running.start(gpa, crash_opts);
    var pending: PendingAdd = .{ .cl = cl };
    const t = try std.Thread.spawn(.{}, PendingAdd.run, .{&pending});
    try r.waitCrash(gpa);
    r = try support.Running.start(gpa, opts);
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    t.join();
    // The repeat carries the same digest of the same value: the engine answers with the first
    // reply, not `content_differs`, and holds the value again.
    const added = try accepted(try pending.reply);
    try testing.expectEqual(@as(u16, 1), r.engine.state().secrets.len);
    try testing.expect(r.engine.rt.vault.has(added.secret.secret));
    _ = try accepted(try cl.call(&.{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = main, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try support.waitIdle(tmp.path());
    try testing.expectEqual(@as(u16, 1), r.engine.state().attachments.len);

    // After a restart the engine holds no value until the secret is added again: attaching it
    // fails by name, and nothing is attached.
    _ = try accepted(try cl.call(&.{ .secrets = .{ .detach = .{ .secret = added.secret.secret, .computer = main } } }));
    try support.waitIdle(tmp.path());
    try r.stop(gpa);
    r = try support.Running.start(gpa, opts);
    try testing.expect(!r.engine.rt.vault.has(added.secret.secret));
    _ = try accepted(try cl.call(&.{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = main, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try support.waitIdle(tmp.path());
    try testing.expectEqual(@as(u16, 0), r.engine.state().attachments.len);
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Random histories
// ---------------------------------------------------------------------------------------------

const hosts_pool = [_][]const u8{ "pypi.org", "api.github.com", "registry.npmjs.org", "crates.io", "dns.google" };

const World = struct {
    rng: std.Random,
    tmp: *const support.TmpDir,
    mock: *drivers.MockDriver,
    running: *support.Running,
    cl: *client_mod.Client,
    followers: [2]*client_mod.Follower,
    secrets_named: u32 = 0,

    fn pick(w: *World, comptime T: type, n: usize) T {
        return w.rng.uintLessThan(T, @intCast(@max(n, 1)));
    }

    fn snapshot(w: *World) !*client_mod.Projection {
        return switch (try w.cl.snapshot()) {
            .ok => |p| p,
            .refused => error.TestUnexpectedResult,
        };
    }

    const Status = struct { operations: usize, last_event: u64 };

    fn status(w: *World) !Status {
        const p = try w.snapshot();
        defer gpa.destroy(p);
        return .{ .operations = p.operations.len, .last_event = @backingInt(p.seq) };
    }

    /// Waits until no operation is under way, then holds every follower against the engine's
    /// own state at the same event number.
    /// Whether the engine has taken all that its driver said of the computers.
    fn nothingWaits(w: *World) bool {
        const sink = w.mock.sink orelse return true;
        sink.mutex.lock();
        defer sink.mutex.unlock();
        return sink.observations.len == 0 and sink.endings.len == 0;
    }

    fn check(w: *World) !void {
        const wait_t0 = sys.tryAwakeNs() catch 0;
        const limit_ns = 4 * @as(u64, core.limits.retry_wait_max_ns);
        var backoff: support.Backoff = .{};
        while (true) {
            // Read before the status: the loop takes what a driver says and answers on one thread, so
            // a status asked once nothing waits counts all that was said.
            const heard = w.nothingWaits();
            const s = try w.status();
            if (heard and s.operations == 0) break;
            // A failed effect is asked again after a wait that doubles, up to
            // `limits.retry_wait_max_ns`: a few failures in a row take that long to settle.
            if ((sys.tryAwakeNs() catch 0) -| wait_t0 >= limit_ns) return error.Timeout;
            backoff.wait();
        }
        const snap = try w.snapshot();
        defer gpa.destroy(snap);
        try snap.check();
        const want = core.projection.digest(snap);
        for (w.followers) |f| {
            var tries: u32 = 0;
            while (@backingInt(f.view().seq) != @backingInt(snap.seq) or f.view().history != snap.history) : (tries += 1) {
                if (tries > 400) return error.Timeout;
                switch (try f.poll(20)) {
                    .none, .events, .resynced => {},
                }
                // A follower never runs ahead of the engine.
                try testing.expect(@backingInt(f.view().seq) <= @backingInt(snap.seq) or f.view().history != snap.history);
                // Whatever it shows holds together.
                try f.view().check();
            }
            if (!std.mem.eql(u8, &want, &core.projection.digest(f.view()))) {
                const sj = try io.json.alloc(gpa, client_mod.Projection, snap);
                defer gpa.free(sj);
                const fj = try io.json.alloc(gpa, client_mod.Projection, f.view());
                defer gpa.free(fj);
                if (sys.getenv("RAVINE_DUMP")) |d| {
                    var b1: sys.PathBuf = undefined;
                    var b2: sys.PathBuf = undefined;
                    try sys.writeFileAtomic(try sys.pathZ(&b1, "{s}", .{d}), "engine.json", sj);
                    try sys.writeFileAtomic(try sys.pathZ(&b2, "{s}", .{d}), "follower.json", fj);
                }
                return error.FollowerDiffers;
            }
        }
    }

    fn anyComputer(w: *World, snap: *const client_mod.Projection) api.ComputerId {
        if (snap.computers.len == 0) return @fromBackingInt(1 + w.pick(u64, 3));
        return snap.computers.items[w.pick(usize, snap.computers.len)].id;
    }

    fn step(w: *World) !void {
        const snap = try w.snapshot();
        defer gpa.destroy(snap);
        const computer = w.anyComputer(snap);
        var call: api.MutationCall = undefined;
        switch (w.pick(u8, 16)) {
            0 => call = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
            1 => call = .{ .network = .{ .allow_host = .{ .computer = computer, .host = try api.Host.init(hosts_pool[w.pick(usize, hosts_pool.len)]) } } },
            2 => call = .{ .network = .{ .revoke_host = .{ .computer = computer, .host = try api.Host.init(hosts_pool[w.pick(usize, hosts_pool.len)]) } } },
            3 => call = .{ .network = .{ .set_mode = .{ .computer = computer, .mode = std.enums.values(api.NetworkMode)[w.pick(usize, 3)] } } },
            4 => {
                w.secrets_named += 1;
                var name_buf: [16]u8 = undefined;
                var hosts: api.SecretHosts = .{};
                try hosts.append(try api.Host.init(hosts_pool[w.pick(usize, hosts_pool.len)]));
                call = .{ .secrets = .{ .add = .{
                    .name = try api.SecretName.init(try std.fmt.bufPrint(&name_buf, "s{d}", .{w.secrets_named % 6})),
                    .allowed_hosts = hosts,
                    .value = try api.SecretValue.init("value_0123"),
                } } };
            },
            5, 6 => {
                const secret: api.SecretId = if (snap.secrets.len == 0) @fromBackingInt(1) else snap.secrets.items[w.pick(usize, snap.secrets.len)].id;
                call = switch (w.pick(u8, 3)) {
                    0 => .{ .secrets = .{ .attach = .{ .secret = secret, .computer = computer, .env_var = try api.EnvVar.init("TOKEN") } } },
                    1 => .{ .secrets = .{ .detach = .{ .secret = secret, .computer = computer } } },
                    else => .{ .secrets = .{ .delete = .{ .secret = secret } } },
                };
            },
            7 => call = .{ .checkpoints = .{ .create = .{ .computer = computer, .label = null } } },
            8 => {
                var name_buf: [16]u8 = undefined;
                call = .{ .checkpoints = .{ .fork = .{
                    .computer = computer,
                    .checkpoint = @fromBackingInt(1 + w.pick(u64, 3)),
                    .name = try api.ComputerName.init(try std.fmt.bufPrint(&name_buf, "fork-{d}", .{w.pick(u8, 4)})),
                } } };
            },
            9, 13 => call = switch (w.pick(u8, 5)) {
                0 => .{ .computers = .{ .start = .{ .computer = computer } } },
                1 => .{ .computers = .{ .stop = .{ .computer = computer } } },
                2 => .{ .computers = .{ .pause = .{ .computer = computer } } },
                3 => .{ .computers = .{ .@"resume" = .{ .computer = computer } } },
                else => .{ .computers = .{ .drop = .{ .computer = computer } } },
            },
            14 => call = .{ .checkpoints = .{ .restore = .{ .computer = computer, .checkpoint = @fromBackingInt(1 + w.pick(u64, 3)) } } },
            10 => call = .{ .ports = .{ .open = .{ .computer = computer, .guest_port = 3000 + w.pick(u16, 3), .kind = .oneshot_callback } } },
            11 => {
                const port: api.PortId = if (snap.ports.len == 0) @fromBackingInt(1) else snap.ports.items[0].id;
                call = .{ .ports = .{ .close = .{ .port = port } } };
            },
            12 => {
                // A program inside asks to open a link; the user answers it.
                // Its helper is the computer's current one; one that does not run asks nothing.
                var gen: u32 = 0;
                for (snap.computers.constSlice()) |*row| {
                    if (row.id == computer) gen = row.helper_gen;
                }
                w.mock.observe(.{ .link_requested = .{ .computer = computer, .helper_gen = gen, .url = try api.Url.init("https://example.com/auth") } }) catch |err| switch (err) {
                    error.NoSink, error.Full => {},
                };
                try w.check();
                const s2 = try w.snapshot();
                defer gpa.destroy(s2);
                const link: api.LinkId = if (s2.links.len == 0) @fromBackingInt(1) else s2.links.items[0].id;
                call = if (w.pick(u8, 2) == 0) .{ .links = .{ .approve = .{ .link = link } } } else .{ .links = .{ .deny = .{ .link = link } } };
            },
            else => return w.restart(),
        }
        const number = w.cl.next_number;
        const reply = try w.cl.call(&call);
        try w.check();
        if (w.cl.next_number == number + 1) {
            // The same call again, with the same number, is answered the same and changes nothing.
            const before = try w.status();
            const again = try w.cl.send(try w.cl.encodeRequest(&call), number);
            try testing.expectEqualDeep(reply, again);
            const after = try w.status();
            try testing.expectEqual(before.last_event, after.last_event);
            try testing.expectEqual(before.operations, after.operations);
        }
    }

    fn restart(w: *World) !void {
        const how = w.pick(u8, 2);
        if (how == 0) try w.running.stop(gpa) else try w.running.kill(gpa);
        w.running = try support.Running.start(gpa, .{ .data = w.tmp.path(), .driver = w.mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
        try w.check();
    }
};

/// No tick of the clock during the test: every input is one the test made.
const no_clock = 3_600_000;

test "random calls, driver results that fail and restarts: followers hold only states the engine had" {
    var tmp = try support.TmpDir.make("eng-random");
    defer tmp.remove();
    const seed = testing.random_seed;
    // One effect in four fails, as a driver's may, and a checkpoint the driver never made is
    // never restored or forked.
    var mock: drivers.MockDriver = .{ .faults = .init(seed, 25) };
    var prng: std.Random.DefaultPrng = .init(seed);
    var w: World = .{
        .rng = prng.random(),
        .tmp = &tmp,
        .mock = &mock,
        .running = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys }),
        .cl = undefined,
        .followers = undefined,
    };
    var stopped = false;
    errdefer if (!stopped) w.running.stop(gpa) catch {};
    w.cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer w.cl.close();
    w.followers[0] = try client_mod.Follower.open(gpa, tmp.path(), .{});
    defer w.followers[0].close();
    w.followers[1] = try client_mod.Follower.open(gpa, tmp.path(), .{});
    defer w.followers[1].close();
    errdefer std.debug.print("seed {d}\n", .{seed});

    var i: usize = 0;
    while (i < 120) : (i += 1) try w.step();
    // A history where no effect failed, or none was done, checked neither.
    {
        mock.mutex.lock();
        defer mock.mutex.unlock();
        try testing.expect(mock.failed > 0);
        try testing.expect(mock.issued > mock.failed);
    }
    stopped = true;
    try w.running.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// A follower against an engine that sends what the real one never does
// ---------------------------------------------------------------------------------------------

const fake_history: api.HistoryId = @fromBackingInt(0xfa4e);

fn secretAddedAt(seq: u64, ends: bool) !api.EventRecord {
    return .{
        .seq = @fromBackingInt(seq),
        .ends_input = ends,
        .event = .{ .secret_added = .{ .secret = @fromBackingInt(seq), .name = try api.SecretName.init("s") } },
    };
}

test "a follower that is sent an input it cannot apply keeps its last whole state, then starts again" {
    var tmp = try support.TmpDir.make("eng-wedge");
    defer tmp.remove();
    // An input of two events whose second names a secret the follower never saw.
    const broken = [_]api.EventRecord{
        try secretAddedAt(1, false),
        .{ .seq = @fromBackingInt(2), .ends_input = true, .event = .{ .secret_host = .{ .secret = @fromBackingInt(9), .host = try api.Host.init("pypi.org") } } },
    };
    const fake = try support.FakeEngine.start(gpa, tmp.path(), fake_history, &.{ &broken, &.{} });
    defer fake.stop();
    const f = try client_mod.Follower.open(gpa, tmp.path(), .{ .retries = 0 });
    defer f.close();
    const before = core.projection.digest(f.view());

    try testing.expectError(error.ProtocolViolation, f.poll(2000));
    const half = !std.mem.eql(u8, &before, &core.projection.digest(f.view()));
    if (half) std.debug.print("after the input that failed, the follower shows event {d} and {d} secrets: a state the engine never had\n", .{ @backingInt(f.view().seq), f.view().secrets.len });
    // Its next poll takes the whole state again.
    const next = f.poll(2000) catch |err| {
        std.debug.print("the follower never starts again: {s}\n", .{@errorName(err)});
        return error.TestUnexpectedResult;
    };
    switch (next) {
        .resynced => {},
        .none, .events => {
            std.debug.print("the follower does not start again from the whole state: its next poll says {s}\n", .{@tagName(next)});
            return error.TestUnexpectedResult;
        },
    }
    try testing.expect(!half);
    try testing.expectEqualSlices(u8, &before, &core.projection.digest(f.view()));
    // It asked to follow again, from the whole state it took.
    try support.waitFor(2000, fake, support.FakeEngine.followedTwice);
}

test "a follower holds at most one input's events before it applies them" {
    var tmp = try support.TmpDir.make("eng-flood");
    defer tmp.remove();
    // More events than any input puts out, and none ends the input.
    var flood: [core.limits.events_per_input_max + 1]api.EventRecord = undefined;
    for (&flood, 1..) |*r, seq| r.* = try secretAddedAt(seq, false);
    const fake = try support.FakeEngine.start(gpa, tmp.path(), fake_history, &.{ &flood, &.{} });
    defer fake.stop();
    const f = try client_mod.Follower.open(gpa, tmp.path(), .{ .retries = 0 });
    defer f.close();
    // The flood comes in more than one message, and a poll takes the messages that have come
    // so far: one that took part of the input applied none of it and says `none`, and the next
    // takes what follows. At most one poll for each message.
    const messages = (flood.len + api.events_per_message_max - 1) / api.events_per_message_max;
    var got: client_mod.Update = .none;
    for (0..messages) |_| {
        got = f.poll(2000) catch |err| switch (err) {
            error.ProtocolViolation => {
                // It kept nothing of the input, and starts again from the whole state.
                try testing.expectEqual(@as(u64, 0), @backingInt(f.view().seq));
                try testing.expectEqual(client_mod.Update.resynced, try f.poll(2000));
                return;
            },
            else => return err,
        };
        switch (got) {
            .none => try testing.expectEqual(@as(u64, 0), @backingInt(f.view().seq)),
            .events, .resynced => break,
        }
    }
    std.debug.print("the follower took {d} events of one input that never ends, and said {s}\n", .{ flood.len, @tagName(got) });
    return error.TestUnexpectedResult;
}

// ---------------------------------------------------------------------------------------------
// Checkpoints, the vault and the loop's wait
// ---------------------------------------------------------------------------------------------

fn checkpointRows(cl: *client_mod.Client, computer: api.ComputerId) !*api.ReadReply {
    const r = try cl.readReply(&.{ .checkpoints = .{ .list = .{ .computer = computer, .after = null } } });
    switch (r.*) {
        .checkpoints_list => return r,
        else => {
            gpa.destroy(r);
            return error.TestUnexpectedResult;
        },
    }
}

fn parentOf(rows: *const api.ReadReply, checkpoint: api.CheckpointId) !?api.CheckpointId {
    for (rows.checkpoints_list.rows.constSlice()) |*row| {
        if (row.id == checkpoint) return row.parent;
    }
    return error.TestUnexpectedResult;
}

test "a checkpoint's parent is the checkpoint its computer was at, through a restore and a fork" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-parent");
    defer tmp.remove();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer cl.close();
    const main = try someCalls(cl, tmp.path(), &.{});
    const cp1 = (try accepted(try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } }))).checkpoint.checkpoint;
    try support.waitIdle(tmp.path());
    const cp2 = (try accepted(try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } }))).checkpoint.checkpoint;
    try support.waitIdle(tmp.path());
    _ = try accepted(try cl.call(&.{ .checkpoints = .{ .restore = .{ .computer = main, .checkpoint = cp1 } } }));
    try support.waitIdle(tmp.path());
    const cp3 = (try accepted(try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } }))).checkpoint.checkpoint;
    try support.waitIdle(tmp.path());
    const fork = (try accepted(try cl.call(&.{ .checkpoints = .{ .fork = .{ .computer = main, .checkpoint = cp1, .name = try api.ComputerName.init("fork") } } }))).computer.computer;
    try support.waitIdle(tmp.path());
    const cp4 = (try accepted(try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = fork, .label = null } } }))).checkpoint.checkpoint;
    try support.waitIdle(tmp.path());

    const of_main = try checkpointRows(cl, main);
    defer gpa.destroy(of_main);
    const of_fork = try checkpointRows(cl, fork);
    defer gpa.destroy(of_fork);
    const p3 = try parentOf(of_main, cp3);
    const p4 = try parentOf(of_fork, cp4);
    if (p3 != cp1 or p4 != cp1) {
        std.debug.print("checkpoint {d}, taken after going back to {d}, has parent {?d}; checkpoint {d}, the first of a fork of {d}, has parent {?d}\n", .{
            @backingInt(cp3), @backingInt(cp1), if (p3) |p| @backingInt(p) else null,
            @backingInt(cp4), @backingInt(cp1), if (p4) |p| @backingInt(p) else null,
        });
    }
    try testing.expectEqual(@as(?api.CheckpointId, null), try parentOf(of_main, cp1));
    try testing.expectEqual(@as(?api.CheckpointId, cp1), try parentOf(of_main, cp2));
    try testing.expectEqual(@as(?api.CheckpointId, cp1), p3);
    try testing.expectEqual(@as(?api.CheckpointId, cp1), p4);
    stopped = true;
    try r.stop(gpa);
}

test "a secret whose value the vault cannot keep stops the engine, never passes unredacted" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-vault");
    defer tmp.remove();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // The vault is full of values of other secrets, as only a fault of the engine could leave it:
    // the loop is idle, so nothing else touches it.
    var id: u64 = 1000;
    while (r.engine.rt.vault.count() < core.limits.secrets) : (id += 1) try r.engine.rt.vault.put(@fromBackingInt(id), "other");
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const add: api.MutationCall = .{ .secrets = .{ .add = .{ .name = try api.SecretName.init("github"), .allowed_hosts = hosts, .value = try api.SecretValue.init("ghp_must_be_redacted") } } };
    var adding: Unanswered = .{ .data = tmp.path(), .call = &add };
    try adding.start();
    const returned = r.returnedWithin(5000);
    stopped = true;
    const killed = r.kill(gpa);
    // Neither accepted nor refused: the engine stopped before it answered.
    try testing.expectError(error.OutcomeUnknown, adding.finish());
    try testing.expect(returned);
    try testing.expectError(error.WriteFailed, killed);
}

test "a wait that fails stops the loop with its name, never spins" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-poll");
    defer tmp.remove();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    sys.sleepMs(50);
    // With fewer files allowed than the loop waits on, the wait fails every time: `EINVAL`.
    var limit: std.c.rlimit = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.getrlimit(.NOFILE, &limit));
    const low: std.c.rlimit = .{ .cur = 1, .max = limit.max };
    try testing.expectEqual(@as(c_int, 0), std.c.setrlimit(.NOFILE, &low));
    // Wake the loop, so it comes back to its wait.
    r.engine.wake.signal();
    const returned = r.returnedWithin(1500);
    try testing.expectEqual(@as(c_int, 0), std.c.setrlimit(.NOFILE, &limit));
    if (!returned) std.debug.print("the loop is still running 1500 ms after its wait began to fail\n", .{});
    try testing.expect(returned);
    stopped = true;
    try testing.expectError(error.WaitFailed, r.kill(gpa));
}

test "a broken invariant is reported, even when the loop stopped with a failure the test expects" {
    var mock: drivers.MockDriver = .{};
    for ([_]bool{ false, true }) |by_itself| {
        var tmp = try support.TmpDir.make("eng-held");
        defer tmp.remove();
        // The engine stops as a crash would right after its first input, the client's register.
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .crash_after_flushes = 1, .ops = &support.no_flush_sys });
        var stopped = false;
        errdefer if (!stopped) r.kill(gpa) catch {};
        var opening: Unanswered = .{ .data = tmp.path() };
        try opening.start();
        const returned = r.returnedWithin(5000);
        // A session with no id, as only a fault of the engine could leave it, after the loop
        // returned: nothing else touches the state.
        const st: *core.State = @constCast(r.engine.state());
        const sessions = st.sessions.len;
        if (returned and sessions == 1) st.sessions.items[0].id = @fromBackingInt(0);
        stopped = true;
        const ended = if (by_itself and returned) r.waitCrash(gpa) else r.kill(gpa);
        try testing.expectError(error.EngineUnreachable, opening.finish());
        try testing.expect(returned);
        try testing.expectEqual(@as(usize, 1), sessions);
        try testing.expectError(error.IdZero, ended);
    }
}

test "a connection that cannot be taken pauses taking them, and the loop waits rather than spins" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-accept");
    defer tmp.remove();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // The peer's socket is made before descriptors run out: its connect takes none.
    var pbuf: sys.PathBuf = undefined;
    const path = try loop.datadir.socketPathOf(&pbuf, tmp.path());
    var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const peer = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    try testing.expect(peer >= 0);
    defer sys.close(peer);
    // No descriptor is left: the lowest free one is the limit.
    var saved: std.c.rlimit = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.getrlimit(.NOFILE, &saved));
    const lowest = std.c.dup(0);
    try testing.expect(lowest >= 0);
    sys.close(lowest);
    var low = saved;
    low.cur = @intCast(lowest);
    try testing.expectEqual(@as(c_int, 0), std.c.setrlimit(.NOFILE, &low));
    const connected = std.c.connect(peer, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un));
    const turns_before = r.engine.stats.load(.turns);
    sys.sleepMs(300);
    const turns = r.engine.stats.load(.turns) - turns_before;
    const failed = r.engine.stats.load(.accepts_failed);
    try testing.expectEqual(@as(c_int, 0), std.c.setrlimit(.NOFILE, &saved));
    try testing.expectEqual(@as(c_int, 0), connected);
    try testing.expect(failed >= 1);
    // A pause of 100 ms between tries: a few turns. A loop that took the failure for nothing
    // waiting would turn without end where the connection stays waiting, as on Linux.
    if (turns >= 50) std.debug.print("the loop turned {d} times in 300 ms\n", .{turns});
    try testing.expect(turns < 50);
    // Descriptors back, a new caller is taken.
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer cl.close();
    _ = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } }));
    stopped = true;
    try r.stop(gpa);
}

/// A computer whose programs ask for one new link after another: the next one waits as soon as the
/// engine took one, so that what drivers hand in never ends while `asks`.
const Asking = struct {
    mock: drivers.MockDriver = .{},
    computer: api.ComputerId = @fromBackingInt(1),
    asks: std.atomic.Value(bool) = .init(false),
    /// While set, the loop is held at the end of the link it took last.
    holds: std.atomic.Value(bool) = .init(false),
    taken: std.atomic.Value(u64) = .init(0),
    said: std.atomic.Value(u64) = .init(0),

    fn driver(a: *Asking) drivers.Driver {
        var d = a.mock.driver();
        d.taken_fn = next;
        return d;
    }

    fn next(ctx: *anyopaque, _: core.input.Said) void {
        const mock: *drivers.MockDriver = @ptrCast(@alignCast(ctx));
        const a: *Asking = @alignCast(@fieldParentPtr("mock", mock));
        _ = a.taken.fetchAdd(1, .release);
        if (a.asks.load(.acquire)) a.ask() catch |err| std.debug.panic("a link was not queued: {t}", .{err});
        while (a.holds.load(.acquire)) sys.sleepMs(1);
    }

    fn ask(a: *Asking) !void {
        const n = a.said.fetchAdd(1, .monotonic) + 1;
        var buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://example.com/?n={d}", .{n});
        a.mock.mutex.lock();
        defer a.mock.mutex.unlock();
        const sink = a.mock.sink orelse return error.NoSink;
        try sink.observeSaid(.{ .link_requested = .{ .computer = a.computer, .helper_gen = 1, .url = try api.Url.init(url) } }, .{ .computer = a.computer, .helper_gen = 1, .n = n });
    }

    /// Whether the engine took `n` links in all, before `patience_ms` went by.
    fn tookWithin(a: *const Asking, n: u64) bool {
        const from = sys.tryAwakeNs() catch 0;
        while (a.taken.load(.acquire) < n) {
            if ((sys.tryAwakeNs() catch 0) -| from > patience_ms * std.time.ns_per_ms) return false;
            sys.sleepMs(1);
        }
        return true;
    }

    const patience_ms = 20_000;
};

test "a computer whose programs ask for links without end keeps no caller waiting, nor the engine from its stop" {
    var a: Asking = .{};
    var tmp = try support.TmpDir.make("eng-asking");
    defer tmp.remove();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = a.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    var stopped = false;
    defer if (!stopped) r.kill(gpa) catch {};
    // The links end first, or the engine of a failed test would never stop.
    defer a.asks.store(false, .release);
    defer a.holds.store(false, .release);
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0, .io_timeout_ms = Asking.patience_ms });
    defer cl.close();
    a.computer = (try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } }))).computer.computer;
    try support.waitIdle(tmp.path());
    _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = a.computer } } }));
    try support.waitIdle(tmp.path());

    // Links that came while the loop was at one of them: those a turn leaves are taken at the next,
    // without waiting for something else to wake it.
    a.holds.store(true, .release);
    try a.ask();
    try testing.expect(a.tookWithin(1));
    for (0..3 * 16) |_| try a.ask();
    a.holds.store(false, .release);
    try testing.expect(a.tookWithin(1 + 3 * 16));

    a.asks.store(true, .release);
    try a.ask();
    try testing.expect(a.tookWithin(1000));
    // A caller is answered while the links go on, and so is a stop of the engine.
    _ = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("other"), .network_mode = .limited } } }));
    const before = a.taken.load(.acquire);
    try testing.expect(a.tookWithin(before + 100));
    r.engine.requestStop();
    try testing.expect(r.returnedWithin(Asking.patience_ms));
    a.asks.store(false, .release);
    stopped = true;
    try r.stop(gpa);
}

/// The machine, whose awake time a test sets on: as after a turn of the loop that took long.
const Later = struct {
    var by_ns: std.atomic.Value(u64) = .init(0);
    const vtable: sys.Sys.VTable = blk: {
        var v = support.no_flush_sys.vtable.*;
        v.awakeNs = awakeNs;
        break :blk v;
    };
    const ops: sys.Sys = .{ .ctx = support.no_flush_sys.ctx, .vtable = &vtable };

    fn awakeNs(ctx: *anyopaque) sys.ClockError!u64 {
        return try support.no_flush_sys.vtable.awakeNs(ctx) + by_ns.load(.acquire);
    }
};

/// A turn of the loop that takes long: while the loop is at a driver's word, a peer sends more of
/// what it began, and then time passes.
const LongTurn = struct {
    mock: drivers.MockDriver = .{},
    fd: sys.Fd = -1,
    rest: []const u8 = "",
    takes_ns: u64 = 0,
    said: u64 = 0,
    over: std.atomic.Value(bool) = .init(true),

    fn driver(l: *LongTurn) drivers.Driver {
        var d = l.mock.driver();
        d.taken_fn = taken;
        return d;
    }

    fn taken(ctx: *anyopaque, _: core.input.Said) void {
        const mock: *drivers.MockDriver = @ptrCast(@alignCast(ctx));
        const l: *LongTurn = @alignCast(@fieldParentPtr("mock", mock));
        const n = socket.sendSome(l.fd, l.rest) catch 0;
        if (n != l.rest.len) std.debug.panic("a peer sent {d} of its {d} bytes", .{ n, l.rest.len });
        _ = Later.by_ns.fetchAdd(l.takes_ns, .release);
        l.over.store(true, .release);
    }

    /// Sends the first `begun` bytes of `bytes` to `fd`, and once the engine took them off `its`, its
    /// own end, has a turn of `takes_ns` during which more comes. The last `after` bytes come once
    /// the engine has read those: as when the socket had no room for them.
    fn during(l: *LongTurn, fd: sys.Fd, its: sys.Fd, bytes: []const u8, begun: usize, after: usize, takes_ns: u64) !void {
        try testing.expectEqual(begun, try socket.sendSome(fd, bytes[0..begun]));
        try support.waitFor(5_000, its, allRead);
        l.fd = fd;
        l.rest = bytes[begun .. bytes.len - after];
        l.takes_ns = takes_ns;
        l.said += 1;
        l.over.store(false, .release);
        // Of a computer the engine does not hold: it changes nothing.
        const nobody: api.ComputerId = @fromBackingInt(99);
        {
            l.mock.mutex.lock();
            defer l.mock.mutex.unlock();
            try l.mock.sink.?.observeSaid(.{ .link_requested = .{ .computer = nobody, .helper_gen = 1, .url = try api.Url.init("https://example.com/") } }, .{ .computer = nobody, .helper_gen = 1, .n = l.said });
        }
        try support.waitFor(5_000, l, struct {
            fn done(x: *LongTurn) bool {
                return x.over.load(.acquire);
            }
        }.done);
        if (after == 0) return;
        try support.waitFor(5_000, its, allRead);
        // The engine goes on turning with the rest of the frame still to come.
        sys.sleepMs(20);
        try testing.expectEqual(after, try socket.sendSome(fd, bytes[bytes.len - after ..]));
    }

    fn allRead(fd: sys.Fd) bool {
        return socket.bytesWaiting(fd) == 0;
    }
};

/// One frame of the boundary of computer 1, as its helper sends it to the record's socket.
fn boundaryFrame(buf: []u8, f: recorder.counts.Frame) ![]const u8 {
    const envelope = loop.record_server.envelope_size;
    const body = try recorder.counts.encode(buf[envelope..], f);
    std.mem.writeInt(u32, buf[0..4], @intCast(8 + 2 + body.len), .little);
    std.mem.writeInt(u64, buf[4..12], 1, .little);
    buf[12] = 0;
    buf[13] = @backingInt(recorder.Source.Outside.boundary);
    return buf[0 .. envelope + body.len];
}

/// What the engine answers on the record's socket: what it is, and its first two numbers.
fn recordAnswer(fd: sys.Fd) ![3]u64 {
    var got: [loop.record_server.reply_size]u8 = undefined;
    var len: usize = 0;
    var waited: u32 = 0;
    while (len < got.len) {
        if (try socket.recvSome(fd, got[len..])) |n| {
            if (n == 0) return error.LinkClosed;
            len += n;
            continue;
        }
        if (waited == 5_000) return error.Timeout;
        waited += 1;
        sys.sleepMs(1);
    }
    return .{ got[14], std.mem.readInt(u64, got[15..23], .little), std.mem.readInt(u64, got[23..31], .little) };
}

test "a turn of the loop that takes long ends no source and no caller for what came while it lasted" {
    var l: LongTurn = .{};
    var tmp = try support.TmpDir.make("eng-long");
    defer tmp.remove();
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = l.driver(), .ops = &Later.ops });
    var stopped = false;
    defer if (!stopped) r.kill(gpa) catch {};
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    defer cl.close();
    const main = (try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } }))).computer.computer;
    try support.waitIdle(tmp.path());
    _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = main } } }));
    try support.waitIdle(tmp.path());

    var pbuf: sys.PathBuf = undefined;
    const link = try socket.connect(try tmp.sub(&pbuf, "run/record.sock"));
    defer socket.close(link);
    try socket.setNonBlocking(link);
    var buf: [512]u8 = undefined;
    const hello = try boundaryFrame(&buf, .{ .hello = .{ .process = 7, .version = 1, .resume_count = null } });
    try testing.expectEqual(hello.len, try socket.sendSome(link, hello));
    const welcome = try recordAnswer(link);
    try testing.expectEqual(@as(u64, 1), welcome[0]);
    const count = welcome[1];
    const its = for (&r.engine.records.conns) |*c| {
        if (c.fd >= 0) break c.fd;
    } else return error.TestUnexpectedResult;

    // A line whose first bytes were read before the turn: longer than a frame may take.
    const line = try boundaryFrame(&buf, .{ .line = .{ .count = count, .n = 1, .kind = "host_reached", .fields = "{\"host\":\"pypi.org\"}" } });
    try l.during(link, its, line, 20, 10, 6 * std.time.ns_per_s);
    try testing.expectEqual([3]u64{ 2, count, 1 }, try recordAnswer(link));
    // A sign of life that came during a turn longer than a source may be quiet. The line after it
    // is answered once the turn is over.
    const beat = try boundaryFrame(&buf, .{ .heartbeat = .{ .count = count, .last = 1 } });
    try l.during(link, its, beat, 0, 0, 61 * std.time.ns_per_s);
    const second = try boundaryFrame(&buf, .{ .line = .{ .count = count, .n = 2, .kind = "host_reached", .fields = "{\"host\":\"npmjs.org\"}" } });
    try testing.expectEqual(second.len, try socket.sendSome(link, second));
    try testing.expectEqual([3]u64{ 2, count, 2 }, try recordAnswer(link));

    // A caller whose hello was half read.
    const accepts = r.engine.stats.load(.accepted) + 1;
    const caller = try socket.connect(try loop.datadir.socketPathOf(&pbuf, tmp.path()));
    defer socket.close(caller);
    var waited: u32 = 0;
    while (r.engine.stats.load(.accepted) < accepts) : (waited += 1) {
        if (waited == 5_000) return error.Timeout;
        sys.sleepMs(1);
    }
    const theirs = for (&r.engine.conns) |*c| {
        if (c.fd >= 0 and !c.ready) break c.fd;
    } else return error.TestUnexpectedResult;
    var versions: api.Hello = .{ .versions = .{}, .role = .command };
    try versions.versions.append(api.version);
    const frame = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(frame);
    const greeting = socket.encodeMessageVersioned(frame, api.version, .hello, 0, 0, &socket.no_nonce, &versions);
    try l.during(caller, theirs, greeting, 10, 10, 6 * std.time.ns_per_s);
    var read: u64 = 0;
    const answer = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(answer);
    socket.setTimeouts(caller, 5_000);
    const got = socket.readFrame(caller, answer, &read);
    try testing.expect(got == .message);
    try testing.expectEqual(api.Kind.welcome, got.message.header.kind);

    stopped = true;
    try r.stop(gpa);
    // A peer that goes with the engine ends no count: nothing in the record says a line is missing.
    var found: sys.PathBuf = undefined;
    const record = try tmp.sub(&pbuf, "record");
    for ([_][]const u8{ "\"kind\":\"gap\"", "\"kind\":\"silence\"" }) |kind| {
        try testing.expectEqual(@as(?[]const u8, null), try support.findInFiles(gpa, record, kind, &found));
    }
}

test "engine.stop enforces idle, managed-by-app, force, and pinned-history invariants" {
    // 1. Unmanaged engine refuses app_managed_only, refuses non-force while a computer runs,
    //    and stops cleanly when idle or with force.
    {
        var tmp = try support.TmpDir.make("eng-stop-unmanaged");
        defer tmp.remove();
        var mock: drivers.MockDriver = .{};
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .managed_by_app = false, .ops = &support.no_flush_sys });
        var stopped = false;
        errdefer if (!stopped) r.stop(gpa) catch {};

        const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
        defer cl.close();
        try testing.expectEqual(api.EngineStopReply{ .refused = .not_allowed }, try cl.stopEngine(false, true));

        const created = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .closed } } }));
        try support.waitIdle(tmp.path());
        _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = created.computer.computer } } }));
        try support.waitIdle(tmp.path());

        // Active computer: non-force stop refused.
        try testing.expectEqual(api.EngineStopReply{ .refused = .computer_running }, try cl.stopEngine(false, false));

        // Force stop succeeds even with a running computer.
        try testing.expectEqual(api.EngineStopReply.stopping, try cl.stopEngine(true, false));
        stopped = true;
        try r.stop(gpa);
    }

    // 2. App-managed engine allows app_managed_only once all computers are stopped, and
    //    refuses a pinned handle from an older history after rebuild.
    {
        var tmp = try support.TmpDir.make("eng-stop-managed");
        defer tmp.remove();
        var mock: drivers.MockDriver = .{};
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .managed_by_app = true, .ops = &support.no_flush_sys });
        var stopped = false;
        errdefer if (!stopped) r.stop(gpa) catch {};

        const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
        defer cl.close();
        const created = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .closed } } }));
        try support.waitIdle(tmp.path());
        _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = created.computer.computer } } }));
        try support.waitIdle(tmp.path());

        try testing.expectEqual(api.EngineStopReply{ .refused = .computer_running }, try cl.stopEngine(false, true));

        _ = try accepted(try cl.call(&.{ .computers = .{ .stop = .{ .computer = created.computer.computer } } }));
        try support.waitIdle(tmp.path());

        // Idle and app-managed: stops cleanly.
        try testing.expectEqual(api.EngineStopReply.stopping, try cl.stopEngine(false, true));
        stopped = true;
        try r.stop(gpa);

        // Rebuilt engine with a fresh data dir (new history): the old pinned handle gets HistoryChanged.
        var engine_path_buf: sys.PathBuf = undefined;
        const engine_dir = try sys.pathZ(&engine_path_buf, "{s}/engine", .{tmp.path()});
        try std.Io.Dir.cwd().deleteTree(testing.io, engine_dir);
        const r2 = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .managed_by_app = true, .ops = &support.no_flush_sys });
        defer r2.stop(gpa) catch {};
        try testing.expectError(error.HistoryChanged, cl.stopEngine(true, false));
        // Second engine was NOT stopped by the stale handle.
        const fresh = try client_mod.Client.open(gpa, tmp.path(), .{});
        defer fresh.close();
        const st = try fresh.readReply(&.{ .engine = .status });
        defer gpa.destroy(st);
        try testing.expect(std.meta.activeTag(st.*) == .engine_status);
    }
}

test "Hello.versions negotiates highest shared version across live clients and followers, and fails closed on breaking versions" {
    var tmp = try support.TmpDir.make("eng-hello-ver");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});

    // 1. Default client offering [8, 9] negotiates 9.
    const cl9 = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{ 8, 9 } });
    defer cl9.close();
    try testing.expectEqual(@as(u16, 9), cl9.negotiatedVersion());
    {
        const st9 = try cl9.readReply(&.{ .engine = .status });
        defer gpa.destroy(st9);
        try testing.expectEqual(@as(u16, 9), st9.engine_status.version);
    }
    const created = try accepted(try cl9.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("srv"), .network_mode = .limited } } }));
    const comp = created.computer.computer;
    try support.waitIdle(tmp.path());
    _ = try accepted(try cl9.call(&.{ .computers = .{ .start = .{ .computer = comp } } }));
    try support.waitIdle(tmp.path());
    _ = try accepted(try cl9.call(&.{ .ports = .{ .open = .{ .computer = comp, .guest_port = 3000, .kind = .forward } } }));
    try support.waitIdle(tmp.path());

    // 2. Older client offering [7, 8] negotiates 8 (highest shared) and stays Live across reads, snapshot, ports.list, mutations, and Follower.
    const cl8 = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{ 7, 8 } });
    defer cl8.close();
    try testing.expectEqual(@as(u16, 8), cl8.negotiatedVersion());
    {
        const st8 = try cl8.readReply(&.{ .engine = .status });
        defer gpa.destroy(st8);
        try testing.expectEqual(@as(u16, 8), st8.engine_status.version);
        try testing.expectEqual(@as(u16, 1), st8.engine_status.computers_count);
    }
    {
        const snap8 = (try cl8.snapshot()).ok;
        defer gpa.destroy(snap8);
        try testing.expectEqual(@as(u16, 1), snap8.computers.len);
        try testing.expectEqualStrings("srv", snap8.computers.items[0].name.slice());
        try testing.expectEqual(@as(u16, 1), snap8.ports.len);
        try testing.expectEqual(api.PortGrantedBy.you, snap8.ports.items[0].granted_by);
    }
    {
        const list8 = try cl8.readReply(&.{ .computers = .list });
        defer gpa.destroy(list8);
        try testing.expectEqual(@as(u16, 1), list8.computers_list.rows.len);
    }
    {
        const ports8 = try cl8.readReply(&.{ .ports = .{ .list = .{ .computer = comp } } });
        defer gpa.destroy(ports8);
        try testing.expectEqual(@as(u16, 1), ports8.ports_list.rows.len);
        try testing.expectEqual(@as(u16, 0), ports8.ports_list.listeners.len);
        try testing.expectEqual(@as(u16, 0), ports8.ports_list.grants.len);
    }
    // v8 client can also follow events live (and cleanly resyncs when a v9 client emits a v9-only event!).
    const f8 = try client_mod.Follower.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{ 7, 8 } });
    defer f8.close();
    try testing.expectEqual(@as(u16, 8), f8.negotiatedVersion());
    try testing.expectEqual(@as(u16, 1), f8.view().computers.len);

    _ = try accepted(try cl8.call(&.{ .network = .{ .allow_host = .{ .computer = comp, .host = try api.Host.init("v8.example") } } }));
    try support.waitIdle(tmp.path());
    var saw_host = false;
    for (0..20) |_| {
        _ = try f8.poll(200);
        if (f8.view().computers.items[0].hosts.len > 0) {
            saw_host = true;
            break;
        }
    }
    try testing.expect(saw_host);

    // v9 client issues a v9-only ports.grant event -> v8 follower receives resync and stays live without ProtocolViolation!
    _ = try accepted(try cl9.call(&.{ .ports = .{ .grant = .{ .computer = comp, .first = 4000, .last = 4010 } } }));
    var resynced = false;
    for (0..20) |_| {
        switch (try f8.poll(200)) {
            .resynced => {
                resynced = true;
                break;
            },
            .events, .none => {},
        }
    }
    try testing.expect(resynced);
    try testing.expectEqual(@as(u16, 1), f8.view().computers.len);

    // v8 client attempting a v9-only mutation is refused cleanly with version_unsupported.
    const refused = try cl8.call(&.{ .ports = .{ .grant = .{ .computer = comp, .first = 5000, .last = 5010 } } });
    try testing.expectEqual(api.Reply{ .refused = .version_unsupported }, refused);

    // 3. Non-overlapping breaking versions ([7], [11]) fail closed with error.VersionUnsupported.
    try testing.expectError(error.VersionUnsupported, client_mod.ReadClient.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{7} }));
    try testing.expectError(error.VersionUnsupported, client_mod.ReadClient.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{11} }));
    try testing.expectError(error.VersionUnsupported, client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{11} }));
}

test "engine boots cleanly on a genuine v11 state file and upgrades it to v12 while preserving computers, checkpoints, history, and secrets" {
    var tmp = try support.TmpDir.make("eng-v11-mig");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const opts: loop.Options = .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock };

    // Create a computer, checkpoint, and secret on a live engine, then save its state in genuine v11 format.
    var saved_history: api.HistoryId = undefined;
    var saved_event_seq: u64 = 0;
    {
        const r = try support.Running.start(gpa, opts);
        const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
        defer cl.close();
        saved_history = cl.history();
        const created = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("prod"), .network_mode = .limited } } }));
        try support.waitIdle(tmp.path());
        _ = try accepted(try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = created.computer.computer, .label = try api.Label.init("snap-1") } } }));
        try support.waitIdle(tmp.path());
        var hosts: api.SecretHosts = .{};
        try hosts.append(try api.Host.init("api.example.com"));
        _ = try accepted(try cl.call(&.{ .secrets = .{ .add = .{
            .name = try api.SecretName.init("token"),
            .allowed_hosts = hosts,
            .value = try api.SecretValue.init("super-secret-value"),
        } } }));
        saved_event_seq = r.engine.state().ring.last;

        const v11_buf = try gpa.alloc(u8, core.codec.state_size_max);
        defer gpa.free(v11_buf);
        const v11 = try core.codec.encodeStateV11(r.engine.state(), 10, v11_buf);
        try r.stop(gpa);

        // Replace state.a with genuine v11 save, remove state.b, and clear log so next boot loads v11.
        var pbuf: sys.PathBuf = undefined;
        try sys.writeFileAtomic(try tmp.sub(&pbuf, "engine"), "state.a", v11);
        sys.unlink(try tmp.sub(&pbuf, "engine/state.b")) catch |err| switch (err) {
            error.WriteFailed => return err,
        };
        try sys.writeFileAtomic(try tmp.sub(&pbuf, "engine"), "log", "");
    }

    // Boot Engine on the v11 state file: migrates to today's format and keeps everything intact!
    {
        const r = try support.Running.start(gpa, opts);
        defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
        const cl = try client_mod.ReadClient.open(gpa, tmp.path(), .{ .retries = 0 });
        defer cl.close();
        try testing.expectEqual(saved_history, cl.history());
        const st = try cl.readReply(&.{ .engine = .status });
        defer gpa.destroy(st);
        try testing.expectEqual(saved_event_seq, @backingInt(st.engine_status.event_seq));
        try testing.expectEqual(@as(u16, 1), st.engine_status.computers_count);
        const snap = (try cl.snapshot()).ok;
        defer gpa.destroy(snap);
        try testing.expectEqual(@as(u16, 1), snap.computers.len);
        try testing.expectEqualStrings("prod", snap.computers.items[0].name.slice());
        try testing.expect(snap.computers.items[0].last_checkpoint != null);
        try testing.expectEqual(@as(u16, 1), snap.secrets.len);
        try testing.expectEqualStrings("token", snap.secrets.items[0].name.slice());

        // Verify the upgraded checkpoint persisted to state.b is format 12.
        var pbuf: sys.PathBuf = undefined;
        const migrated = try sys.readFileAlloc(gpa, try tmp.sub(&pbuf, "engine/state.b"), core.codec.state_size_max);
        defer gpa.free(migrated);
        try testing.expectEqual(core.codec.state_format_uncaused, std.mem.readInt(u16, migrated[8..10], .little));
    }
}

test "a computer its helper paused is told with why to a client that knows it, and paused alone, with no reading again, to an older one" {
    var tmp = try support.TmpDir.make("eng-paused");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});

    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    defer cl.close();
    try testing.expectEqual(@as(u16, 10), cl.negotiatedVersion());
    const comp = (try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("work"), .network_mode = .limited } } }))).computer.computer;
    try support.waitIdle(tmp.path());
    _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = comp } } }));
    try support.waitIdle(tmp.path());

    const Way = struct { offered: []const u16, version: u16, cause: ?api.PauseCause };
    const ways = [_]Way{
        .{ .offered = &.{10}, .version = 10, .cause = .disk_full },
        .{ .offered = &.{ 8, 9 }, .version = 9, .cause = null },
        .{ .offered = &.{8}, .version = 8, .cause = null },
    };
    var followers: [ways.len]*client_mod.Follower = undefined;
    for (&followers, ways) |*f, way| {
        f.* = try client_mod.Follower.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = way.offered });
        try testing.expectEqual(way.version, f.*.negotiatedVersion());
    }
    defer for (followers) |f| f.close();
    const gen = followers[0].view().computers.items[0].helper_gen;
    try mock.observe(.{ .computer_paused = .{ .computer = comp, .helper_gen = gen, .cause = .disk_full } });
    for (followers, ways) |f, way| {
        for (0..40) |_| {
            switch (try f.poll(200)) {
                .resynced => return error.TestUnexpectedResult,
                .events, .none => {},
            }
            if (f.view().computers.items[0].state == .paused) break;
        }
        try testing.expectEqual(api.ComputerState.paused, f.view().computers.items[0].state);
        try testing.expectEqual(way.cause, f.view().computers.items[0].pause_cause);
    }

    // What each reads says the same: the whole state, the list of computers and one of them.
    for (ways) |way| {
        const reader = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = way.offered });
        defer reader.close();
        const snap = (try reader.snapshot()).ok;
        defer gpa.destroy(snap);
        try testing.expectEqual(way.cause, snap.computers.items[0].pause_cause);
        const list = try reader.readReply(&.{ .computers = .list });
        defer gpa.destroy(list);
        try testing.expectEqual(api.ComputerState.paused, list.computers_list.rows.items[0].state);
        try testing.expectEqual(way.cause, list.computers_list.rows.items[0].pause_cause);
        const one = try reader.readReply(&.{ .computers = .{ .get = .{ .computer = comp } } });
        defer gpa.destroy(one);
        try testing.expectEqual(way.cause, one.computers_get.pause_cause);
    }

    // An event version 8 has not reaches a client of version 9 as it reaches one of today's.
    _ = try accepted(try cl.call(&.{ .ports = .{ .grant = .{ .computer = comp, .first = 4000, .last = 4010 } } }));
    for (followers[0..2]) |f| {
        for (0..40) |_| {
            switch (try f.poll(200)) {
                .resynced => return error.TestUnexpectedResult,
                .events, .none => {},
            }
            if (f.view().port_grants.len == 1) break;
        }
        try testing.expectEqual(@as(u16, 1), f.view().port_grants.len);
    }

    // It is resumed as one you paused, and says no more why it was.
    _ = try accepted(try cl.call(&.{ .computers = .{ .@"resume" = .{ .computer = comp } } }));
    try support.waitIdle(tmp.path());
    const snap = (try cl.snapshot()).ok;
    defer gpa.destroy(snap);
    try testing.expectEqual(api.ComputerState.running, snap.computers.items[0].state);
    try testing.expectEqual(null, snap.computers.items[0].pause_cause);
}

test "protocol v8 follower stays live without ProtocolViolation across preview port open, state transitions, and close" {
    var tmp = try support.TmpDir.make("eng-v8-preview");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});

    const cl9 = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{ 8, 9 } });
    defer cl9.close();
    const created = try accepted(try cl9.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("web"), .network_mode = .limited } } }));
    const comp = created.computer.computer;
    try support.waitIdle(tmp.path());
    _ = try accepted(try cl9.call(&.{ .computers = .{ .start = .{ .computer = comp } } }));
    try support.waitIdle(tmp.path());

    const f8 = try client_mod.Follower.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{ 7, 8 } });
    defer f8.close();
    try testing.expectEqual(@as(u16, 8), f8.negotiatedVersion());

    // Hold driver completions so each preview port lifecycle transition (port_opening ->
    // port_state(.open) -> port_state(.closing) -> port_closed) reaches the v8 follower separately.
    mock.mutex.lock();
    mock.mode = .hold;
    mock.mutex.unlock();

    const waitResync = struct {
        fn run(f: *client_mod.Follower) !void {
            for (0..40) |_| {
                switch (try f.poll(200)) {
                    .resynced => return,
                    .events, .none => {},
                }
            }
            return error.TestUnexpectedResult;
        }
    }.run;

    // 1. Open preview port -> emits .port_opening(.preview) -> v8 follower resyncs (omitting preview row).
    const opened = try accepted(try cl9.call(&.{ .ports = .{ .open = .{ .computer = comp, .guest_port = 0, .kind = .preview } } }));
    const preview_port = opened.port.port;
    try waitResync(f8);
    try testing.expectEqual(@as(u16, 0), f8.view().ports.len);

    // 2. Driver finishes open_port -> emits .port_state(preview_port, .open) -> must resync, never ProtocolViolation!
    try testing.expectEqual(@as(usize, 1), mock.release(.ok));
    try support.waitIdle(tmp.path());
    try waitResync(f8);
    try testing.expectEqual(@as(u16, 0), f8.view().ports.len);

    // 3. Close preview port -> emits .port_state(preview_port, .closing) -> must resync, never ProtocolViolation!
    _ = try accepted(try cl9.call(&.{ .ports = .{ .close = .{ .port = preview_port } } }));
    try waitResync(f8);
    try testing.expectEqual(@as(u16, 0), f8.view().ports.len);

    // 4. Driver finishes close_port -> emits .port_closed(preview_port) (row already removed from state.ports) -> must resync!
    try testing.expectEqual(@as(usize, 1), mock.release(.ok));
    try support.waitIdle(tmp.path());
    try waitResync(f8);
    try testing.expectEqual(@as(u16, 0), f8.view().ports.len);

    // 5. A normal .forward port still delivers live .events to the v8 follower without error.
    mock.mutex.lock();
    mock.mode = .complete;
    mock.mutex.unlock();
    const fwd = try accepted(try cl9.call(&.{ .ports = .{ .open = .{ .computer = comp, .guest_port = 3000, .kind = .forward } } }));
    try support.waitIdle(tmp.path());
    var saw_open = false;
    for (0..40) |_| {
        _ = try f8.poll(200);
        if (f8.view().ports.len == 1 and f8.view().ports.items[0].id == fwd.port.port and f8.view().ports.items[0].state == .open) {
            saw_open = true;
            break;
        }
    }
    try testing.expect(saw_open);
}

/// Reads what the preview `port` asks for: the engine's answer, or its refusal.
fn previewKey(cl: *client_mod.Client, port: api.PortId) !union(enum) { said: api.PreviewKey, refused: api.ErrorCode } {
    const r = try cl.readReply(&.{ .ports = .{ .preview_key = .{ .port = port } } });
    defer gpa.destroy(r);
    return switch (client_mod.replyAs(.ports_preview_key, r)) {
        .answer => |said| .{ .said = said.* },
        .refused => |code| .{ .refused = code },
        .other => error.TestUnexpectedResult,
    };
}

fn expectNoKey(code: api.ErrorCode, cl: *client_mod.Client, port: api.PortId) !void {
    switch (try previewKey(cl, port)) {
        .refused => |got| try testing.expectEqual(code, got),
        .said => return error.TestUnexpectedResult,
    }
}

test "an open preview's key is the answer to one read, and is in no list, snapshot, event or file" {
    var tmp = try support.TmpDir.make("eng-preview-key");
    defer tmp.remove();
    const key: []const u8 = &drivers.MockDriver.preview_key;
    {
        var mock: drivers.MockDriver = .{};
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
        defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
        const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
        defer cl.close();
        const f = try client_mod.Follower.open(gpa, tmp.path(), .{ .retries = 0 });
        defer f.close();
        const created = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("web"), .network_mode = .limited } } }));
        const comp = created.computer.computer;
        try support.waitIdle(tmp.path());
        _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = comp } } }));
        try support.waitIdle(tmp.path());
        const forward = try accepted(try cl.call(&.{ .ports = .{ .open = .{ .computer = comp, .guest_port = 3000, .kind = .forward } } }));
        try support.waitIdle(tmp.path());

        // Held, so that the port is read while it opens and while it closes.
        mock.mutex.lock();
        mock.mode = .hold;
        mock.mutex.unlock();
        const opened = try accepted(try cl.call(&.{ .ports = .{ .open = .{ .computer = comp, .guest_port = 0, .kind = .preview } } }));
        const port = opened.port.port;
        try expectNoKey(.operation_under_way, cl, port);
        try testing.expectEqual(@as(usize, 1), mock.release(.ok));
        try support.waitIdle(tmp.path());
        switch (try previewKey(cl, port)) {
            .said => |said| switch (said) {
                .key => |*text| try testing.expectEqualStrings(key, text.slice()),
                .none, .forgotten => return error.TestUnexpectedResult,
            },
            .refused => return error.TestUnexpectedResult,
        }
        // A forward, a port there is none of, and a client that knows no preview.
        try expectNoKey(.unknown_port, cl, forward.port.port);
        try expectNoKey(.unknown_port, cl, @fromBackingInt(999));
        const cl8 = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0, .offered_versions = &.{ 7, 8 } });
        defer cl8.close();
        try expectNoKey(.unknown_port, cl8, port);

        const list = try cl.readReply(&.{ .ports = .{ .list = .{ .computer = comp } } });
        defer gpa.destroy(list);
        try testing.expectEqual(@as(u16, 2), list.ports_list.rows.len);
        const listed = try io.json.alloc(gpa, api.PortList, &list.ports_list);
        defer gpa.free(listed);
        try testing.expect(std.mem.indexOf(u8, listed, key) == null);
        const snap = (try cl.snapshot()).ok;
        defer gpa.destroy(snap);
        try testing.expectEqual(@as(u16, 2), snap.ports.len);
        // The snapshot as it goes over the socket.
        const wire = try gpa.alloc(u8, comptime api.maxEncodedSize(client_mod.Projection));
        defer gpa.free(wire);
        try testing.expect(std.mem.indexOf(u8, try api.encodeToBuffer(client_mod.Projection, snap, wire), key) == null);
        for (0..40) |_| {
            if (f.view().ports.len == 2 and f.view().ports.items[1].state == .open) break;
            switch (try f.poll(200)) {
                .events => for (f.applied.items) |*rec| {
                    const said = try io.json.alloc(gpa, api.EventRecord, rec);
                    defer gpa.free(said);
                    try testing.expect(std.mem.indexOf(u8, said, key) == null);
                },
                .resynced, .none => {},
            }
        } else return error.TestUnexpectedResult;
        try testing.expect(std.mem.indexOf(u8, try api.encodeToBuffer(client_mod.Projection, f.view(), wire), key) == null);

        _ = try accepted(try cl.call(&.{ .ports = .{ .close = .{ .port = port } } }));
        try expectNoKey(.operation_under_way, cl, port);
        try testing.expectEqual(@as(usize, 1), mock.release(.ok));
        try support.waitIdle(tmp.path());
        try expectNoKey(.unknown_port, cl, port);
    }
    var at: sys.PathBuf = undefined;
    try testing.expect(try support.findInFiles(gpa, tmp.path(), "web", &at) != null);
    try testing.expectEqual(@as(?[]const u8, null), try support.findInFiles(gpa, tmp.path(), key, &at));
}

test "a preview with no key, and one whose key the engine forgot, are told apart" {
    const Case = enum { no_function, none, forgotten };
    const Says = struct {
        fn none(_: *anyopaque, _: core.ids.ComputerId, _: core.ids.PortId) api.PreviewKey {
            return .none;
        }
        fn forgotten(_: *anyopaque, _: core.ids.ComputerId, _: core.ids.PortId) api.PreviewKey {
            return .forgotten;
        }
    };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var tmp = try support.TmpDir.make("eng-preview-none");
        defer tmp.remove();
        var mock: drivers.MockDriver = .{};
        var driver = mock.driver();
        driver.preview_key_fn = switch (case) {
            .no_function => null,
            .none => Says.none,
            .forgotten => Says.forgotten,
        };
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = driver, .clock_interval_ms = no_clock, .ops = &support.no_flush_sys });
        defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
        const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
        defer cl.close();
        const created = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("web"), .network_mode = .limited } } }));
        try support.waitIdle(tmp.path());
        _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = created.computer.computer } } }));
        try support.waitIdle(tmp.path());
        const opened = try accepted(try cl.call(&.{ .ports = .{ .open = .{ .computer = created.computer.computer, .guest_port = 0, .kind = .preview } } }));
        try support.waitIdle(tmp.path());
        switch (try previewKey(cl, opened.port.port)) {
            .said => |said| switch (said) {
                .none => try testing.expect(case != .forgotten),
                .forgotten => try testing.expect(case == .forgotten),
                .key => return error.TestUnexpectedResult,
            },
            .refused => return error.TestUnexpectedResult,
        }
    }
}
