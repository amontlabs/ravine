//! The helper driver against fake helpers: each one holds its computer's lock and serves its
//! control socket in this process, as a booted `ravine-helper` does, and answers as each test says.
//! The tests that launch a helper as a process of its own run only on a Mac, where the helper's
//! `posix_spawn` runs.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const storage = @import("storage");
const signin = @import("signin");
const ssh = @import("ssh");
const recipes = @import("recipes");
const driver_mod = @import("driver.zig");
const helper = @import("helper.zig");
const base_image = @import("base_image.zig");
const fixture = @import("import/fixture_test.zig");

const core = engine.core;
const api = engine.api;
const sys = io.sys;

/// Whether the driver starts a helper itself on this system: a Mac, and Linux. Elsewhere the
/// tests that launch one are skipped.
const spawns_helpers = sys.is_darwin or switch (@import("builtin").os.tag) {
    .linux => true,
    else => false,
};
const socket = io.socket;
const c = std.c;
const lease_mod = helper_daemon.lease;
const lock_mod = helper_daemon.lock;
const control = helper_daemon.control;
const control_json = helper_daemon.control_json;
const testing = std.testing;

const Sink = driver_mod.Sink;
const EffectRow = driver_mod.EffectRow;
const Outcome = core.effects.DriverOutcome;
const HelperDriver = helper.HelperDriver;
const CommandTag = std.meta.Tag(control.Command);

fn sleepUs(us: u64) void {
    const ts: c.timespec = .{ .sec = 0, .nsec = @intCast(us * std.time.ns_per_us) };
    _ = c.nanosleep(&ts, null);
}

/// How long a test waits for what must come. It ends the wait on a thread that hangs and proves
/// nothing else: the driver flushes what it writes to a disk the whole machine shares, so how
/// long its work takes is not the driver's to say. It is past every limit the driver puts on one
/// effect, the longest a fork's two minutes.
const hang_ms: u32 = 5 * 60_000;

/// A wait that looks again and again, a little later each time, for a time of the awake clock.
const Wait = struct {
    deadline: ?socket.Deadline,
    step_us: u64 = 250,

    fn upTo(ms: u32) Wait {
        return .{ .deadline = socket.Deadline.afterMs(ms) catch null };
    }

    /// Sleeps a moment, to look again: false at once when the time passed.
    fn more(w: *Wait) bool {
        const d = w.deadline orelse return false;
        if (d.expired()) return false;
        sleepUs(w.step_us);
        w.step_us = @min(w.step_us * 2, 2_000);
        return true;
    }
};

// ---------------------------------------------------------------------------------------------
// A data directory of its own
// ---------------------------------------------------------------------------------------------

const Tmp = struct {
    buf: sys.PathBuf = undefined,
    len: usize = 0,

    /// A private directory short enough for the helpers' sockets under it.
    fn make() !Tmp {
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const env = sys.getenv("ATELIER_TMP");
        const base = if (env) |e| (if (e.len <= 48) e else "/tmp") else "/tmp";
        var t: Tmp = .{};
        const p = try sys.pathZ(&t.buf, "{s}/shd-{x}", .{ std.mem.trimEnd(u8, base, "/"), std.mem.readInt(u64, &rnd, .little) });
        t.len = p.len;
        try sys.mkdirExclusive(p);
        return t;
    }

    fn path(t: *const Tmp) [:0]const u8 {
        return t.buf[0..t.len :0];
    }

    fn sub(t: *const Tmp, buf: *sys.PathBuf, name: []const u8) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ t.path(), name });
    }

    fn remove(t: *const Tmp) void {
        helper.removeTree(testing.allocator, t.path(), 6) catch |err| switch (err) {
            error.Failed => std.debug.print("the test directory {s} was not removed\n", .{t.path()}),
        };
    }
};

fn computerDir(buf: *sys.PathBuf, data: []const u8, id: u64) ![:0]const u8 {
    var name: [18]u8 = undefined;
    return sys.pathZ(buf, "{s}/computers/{s}", .{ data, lease_mod.folderName(&name, id) });
}

fn exists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch return false;
    return true;
}

/// The generation the computer's lease names, or null when it does not read.
fn leasedGeneration(data: []const u8, id: u64) ?u64 {
    var buf: sys.PathBuf = undefined;
    const dir = computerDir(&buf, data, id) catch return null;
    const l = lease_mod.read(dir) catch return null;
    return l.generation;
}

/// A disk that formats as ext4, as a fork's scrub reads it.
var base_disk_mutex: sys.Mutex = .{};
var base_disk_ready = false;
var base_disk_template: [40 * storage.image.block_size]u8 = undefined;

fn writeTestFile(dir: [:0]const u8, name: []const u8, bytes: []const u8, mode: c.mode_t) !void {
    if ((mode & 0o111) != 0) {
        var buf: sys.PathBuf = undefined;
        _ = try io.remote.writeTestExecutable(dir, name, bytes, mode, &buf);
        return;
    }
    var buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&buf, "{s}/{s}", .{ dir, name });
    const fd = c.open(p.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, mode);
    if (fd < 0) return error.OpenFailed;
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

fn writeBaseDisk(tmp: *const Tmp, buf: *sys.PathBuf) ![:0]const u8 {
    {
        base_disk_mutex.lock();
        defer base_disk_mutex.unlock();
        if (!base_disk_ready) {
            try storage.image.format(&base_disk_template, true);
            base_disk_ready = true;
        }
    }
    const p = try tmp.sub(buf, "base.raw");
    try writeTestFile(tmp.path(), "base.raw", &base_disk_template, 0o600);
    return p;
}

// ---------------------------------------------------------------------------------------------
// The engine's state, as a test makes it
// ---------------------------------------------------------------------------------------------

const Value = struct { id: core.ids.SecretId, value: []const u8 };

const World = struct {
    state: *core.State,
    values: [8]Value = undefined,
    n_values: usize = 0,

    fn make() !World {
        const st = try testing.allocator.create(core.State);
        st.init(@fromBackingInt(1));
        return .{ .state = st };
    }

    fn deinit(w: *World) void {
        testing.allocator.destroy(w.state);
    }

    fn view(w: *World) driver_mod.EngineView {
        return .{ .ctx = w, .state_fn = stateOf, .secret_value_fn = valueOf };
    }

    fn stateOf(ctx: *anyopaque) *const core.State {
        const w: *World = @ptrCast(@alignCast(ctx));
        return w.state;
    }

    fn valueOf(ctx: *anyopaque, id: core.ids.SecretId, out: []u8) ?[]const u8 {
        const w: *World = @ptrCast(@alignCast(ctx));
        for (w.values[0..w.n_values]) |v| if (v.id == id) {
            @memcpy(out[0..v.value.len], v.value);
            return out[0..v.value.len];
        };
        return null;
    }

    fn computer(w: *World, id: u64, name: []const u8, state: api.ComputerState, mode: api.NetworkMode, gen: u32) !void {
        try w.state.computers.append(.{
            .id = @fromBackingInt(id),
            .name = try api.ComputerName.init(name),
            .state = state,
            .network_mode = mode,
            .last_checkpoint = null,
            .parent_computer = null,
            .parent_checkpoint = null,
            .op = null,
            .hosts = .{},
            .read_hosts = .{},
            .helper_gen = gen,
            .policy_epoch = 1,
            .acked_epoch = 1,
        });
    }

    fn secret(w: *World, id: u64, name: []const u8, value: []const u8, host: []const u8) !void {
        var hosts: api.SecretHosts = .{};
        try hosts.append(try api.Host.init(host));
        try w.state.secrets.append(.{ .id = @fromBackingInt(id), .name = try api.SecretName.init(name), .hosts = hosts });
        w.values[w.n_values] = .{ .id = @fromBackingInt(id), .value = value };
        w.n_values += 1;
    }

    fn attach(w: *World, secret_id: u64, computer_id: u64) !void {
        try w.state.attachments.append(.{ .secret = @fromBackingInt(secret_id), .computer = @fromBackingInt(computer_id), .env_var = try api.EnvVar.init("TOKEN") });
    }

    fn operation(w: *World, id: u64, work: core.Work) !void {
        try w.state.operations.append(.{ .id = @fromBackingInt(id), .effect = @fromBackingInt(id), .work = work });
    }
};

var next_effect: std.atomic.Value(u64) = .init(1000);

fn rowOf(effect: core.Effect) EffectRow {
    const id = next_effect.fetchAdd(1, .monotonic) + 1;
    return .{ .id = @fromBackingInt(id), .op = @fromBackingInt(id), .effect = effect };
}

/// A helper's time to answer in a test that has it leave a command unanswered: longer than the test
/// waits for anything.
const kept_ms = 600_000;

// ---------------------------------------------------------------------------------------------
// What the driver hands the sink
// ---------------------------------------------------------------------------------------------

const Seen = struct {
    observations: [32]driver_mod.Observation = undefined,
    n: usize = 0,

    fn add(s: *Seen, o: driver_mod.Observation) void {
        if (s.n < s.observations.len) s.observations[s.n] = o;
        s.n += 1;
    }

    fn all(s: *const Seen) []const driver_mod.Observation {
        return s.observations[0..@min(s.n, s.observations.len)];
    }

    fn exitOf(s: *const Seen, computer: u64) ?u32 {
        for (s.all()) |o| switch (o) {
            .computer_exited => |e| if (e.computer == cid(computer)) return e.helper_gen,
            .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => {},
        };
        return null;
    }

    /// Whether the exit of generation `gen` of `computer` was seen.
    fn exited(s: *const Seen, computer: u64, gen: u32) bool {
        for (s.all()) |o| switch (o) {
            .computer_exited => |e| if (e.computer == cid(computer) and e.helper_gen == gen) return true,
            .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => {},
        };
        return false;
    }

    /// The last pause seen of `computer`.
    fn pausedOf(s: *const Seen, computer: u64) ?core.input.ComputerPaused {
        var last: ?core.input.ComputerPaused = null;
        for (s.all()) |o| switch (o) {
            .computer_paused => |p| if (p.computer == cid(computer)) {
                last = p;
            },
            .computer_exited, .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen => {},
        };
        return last;
    }

    /// How many times `computer`'s helper was said to be reached.
    fn listened(s: *const Seen, computer: u64) usize {
        var n: usize = 0;
        for (s.all()) |o| switch (o) {
            .helper_listening => |l| n += @intFromBool(l.computer == cid(computer)),
            .computer_exited, .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .listeners_seen, .computer_paused => {},
        };
        return n;
    }

    /// The last set of listeners seen of `computer`.
    fn listenersOf(s: *const Seen, computer: u64) ?core.input.ListenersSeen {
        var last: ?core.input.ListenersSeen = null;
        for (s.all()) |o| switch (o) {
            .listeners_seen => |l| if (l.computer == cid(computer)) {
                last = l;
            },
            .computer_exited, .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .helper_listening, .computer_paused => {},
        };
        return last;
    }
};

/// Waits until `want` holds of what the sink handed out, taking every observation into `seen`.
fn isPaused(s: *const Seen) bool {
    return s.pausedOf(1) != null;
}

fn waitSeen(sink: *Sink, seen: *Seen, comptime want: fn (*const Seen) bool) !void {
    var wait: Wait = .upTo(hang_ms);
    while (true) {
        while (sink.take()) |p| switch (p) {
            .driver => {},
            .observation => |o| seen.add(o),
            .said => |s| seen.add(s.observation),
        };
        if (want(seen)) return;
        if (!wait.more()) return error.TestUnexpectedResult;
    }
}

// ---------------------------------------------------------------------------------------------
// A fake helper
// ---------------------------------------------------------------------------------------------

/// A booted helper of one computer, in this process: it holds the computer's lock, listens on
/// its socket, records each command, answers as the test set it, reports the generation its
/// lease names, and on `stop` lets its socket and its lock go. With `relaunch`, it comes up again
/// once the lease names a newer generation that may run and `needs` is there, as a helper
/// launched by the driver does.
const Fake = struct {
    data: []const u8,
    id: u64,
    relaunch: bool = false,
    /// A file that must exist before the helper comes up again: what its launch writes. With
    /// `needs_generation`, it must also name the generation the lease lets run, as
    /// `--generation <n>`.
    needs: ?[:0]const u8 = null,
    needs_generation: bool = false,

    mutex: sys.Mutex = .{},
    up: bool = false,
    held: ?lock_mod.Lock = null,
    listener: ?control.Listener = null,
    /// Counts each time the helper went down: a connection of an earlier run ends.
    run: u64 = 0,
    down_generation: u64 = 0,
    quit: std.atomic.Value(bool) = .init(false),
    accept_thread: ?std.Thread = null,
    conns: [32]?std.Thread = @splat(null),
    /// Set by a connection's thread as it ends: its place is taken again once joined.
    ended: [32]std.atomic.Value(bool) = @splat(.init(false)),
    wake: ?sys.Wake = null,
    events: [4]?sys.Fd = @splat(null),
    /// Counts each time the helper ended the connections that pinged, the helper running on.
    hang_ups: u64 = 0,
    /// Failures the helper met on its own side: a test that sees one is not about the driver.
    troubles: u64 = 0,

    // What the helper answers.
    apply_reply: control.Reply = .ok,
    /// How many policies it applies whose answer is lost with the connection, and how many secrets it
    /// takes.
    loses_applies: u32 = 0,
    loses_attaches: u32 = 0,
    /// It applies no narrowing: its boundary refuses each.
    refuses_narrowings: bool = false,
    /// At the number it applies already, it applies what both policies let through, and refuses one
    /// that says anything else, as the last release does.
    keeps_narrowest: bool = false,
    checkpoint_reply: control.Reply = .ok,
    open_port_reply: control.Reply = .ok,
    close_port_reply: control.Reply = .ok,
    /// Whether it knows previews behind a key, which one of before them does not, the key it
    /// gives, and whether its answer with the key is lost, the preview open all the same.
    knows_preview_keys: bool = true,
    preview_key: []const u8 = &@as([64]u8, @splat('5')),
    loses_preview_key: bool = false,
    wipe_reply: control.Reply = .ok,
    pause_reply: control.Reply = .ok,
    fork_reply: control.Reply = .ok,
    detach_reply: control.Reply = .ok,
    attach_reply: control.Reply = .ok,
    /// Whether it hands the engine its lifeline, once per run, keeping the read end as
    /// gvproxy's guard does.
    gives_lifeline: bool = true,
    line_read: ?sys.Fd = null,
    /// Asks for a lifeline it refuses first, as while its gvproxy starts again.
    refuse_lifelines: u32 = 0,
    /// Lines handed over, and those of them the engine ended that were replaced since.
    lines_given: usize = 0,
    lines_ended: usize = 0,

    /// The commands it leaves unanswered until the test lets go of them (`letGo`), and how many of
    /// each it was sent.
    kept: std.EnumArray(CommandTag, std.atomic.Value(bool)) = .initFill(.init(false)),
    came: std.EnumArray(CommandTag, std.atomic.Value(usize)) = .initFill(.init(0)),
    /// How long it takes to apply a policy, to take an answer, and to hand over its lifeline or
    /// refuse it.
    delay_apply_ms: u32 = 0,
    delay_answer_ms: u32 = 0,
    delay_lifeline_ms: u32 = 0,
    /// How many asks of its status it answers as one that still boots.
    waiting_statuses: u32 = 0,
    /// The time its computer has booted at, on the awake clock: it boots until then.
    booted_at_ns: u64 = 0,
    /// It says it stops, and runs on.
    ignores_stop: bool = false,
    /// How long it holds its lock once it said it stops.
    delay_stop_ms: u32 = 0,
    /// Where its computer is once it booted, and the disk fault it is paused for, if any.
    phase: control.Phase = .booted,
    fault: []const u8 = "",
    /// It pauses the computer when asked to, and its answer is lost with the connection.
    loses_pause: bool = false,
    /// It keeps its answer to the monitor's next `status`, as it is then, or to the next resume,
    /// which it carries out, until `sendHeld`.
    holds_status: bool = false,
    /// It is from before `status_why`: it refuses it, and its `status` says nothing of a fault.
    says_no_why: bool = false,
    holds_resume: bool = false,
    held_fd: ?sys.Fd = null,
    held_line: [256]u8 = undefined,
    held_len: usize = 0,

    // What the helper was asked.
    counts: std.EnumArray(CommandTag, usize) = .initFill(0),
    policy: ?lease_mod.Policy = null,
    secret_id: u64 = 0,
    secret_value: [64]u8 = undefined,
    secret_len: usize = 0,
    secret_name: [64]u8 = undefined,
    secret_name_len: usize = 0,
    secret_placeholder: [64]u8 = undefined,
    secret_placeholder_len: usize = 0,
    secret_env_var: [128]u8 = undefined,
    secret_env_var_len: usize = 0,
    secret_epoch: u64 = 0,
    detached: ?control.DetachSecret = null,
    wiped: u64 = 0,
    /// The number of the policy it had when it was told to wipe a secret.
    wiped_at_epoch: u64 = 0,
    checkpointed: u64 = 0,
    port: u64 = 0,
    /// The guest port, host port and generation of the last forward or preview asked; a
    /// preview's guest port is 0.
    forward: struct { u16, u16, u64 } = .{ 0, 0, 0 },
    port_url: [256]u8 = undefined,
    port_url_len: usize = 0,
    fork_checkpoint: u64 = 0,
    fork_id: u64 = 0,
    fork_dir: [256]u8 = undefined,
    fork_dir_len: usize = 0,

    /// Starts the helper up, and its loop of connections.
    fn start(f: *Fake) !void {
        f.mutex.lock();
        const came = f.comeUp();
        f.mutex.unlock();
        if (!came) return error.HelperDidNotStart;
        try f.loop();
    }

    /// Starts the loop alone: the helper comes up once it is launched.
    fn loop(f: *Fake) !void {
        f.wake = try sys.Wake.init();
        errdefer if (f.wake) |*w| {
            w.deinit();
            f.wake = null;
        };
        f.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{f});
    }

    fn lockPath(f: *const Fake, buf: *sys.PathBuf) ?[:0]const u8 {
        var dir_buf: sys.PathBuf = undefined;
        const dir = computerDir(&dir_buf, f.data, f.id) catch return null;
        return sys.pathZ(buf, "{s}/{s}", .{ dir, lock_mod.file_name }) catch null;
    }

    /// Takes the lock and listens; false when either fails. Under the mutex.
    fn comeUp(f: *Fake) bool {
        var lb: sys.PathBuf = undefined;
        const lp = f.lockPath(&lb) orelse return false;
        const taken = lock_mod.tryTake(lp) catch return false;
        var held = taken orelse return false;
        var sb: [socket.path_len_max + 1]u8 = undefined;
        const sp = control.socketPath(&sb, f.data, f.id) catch {
            held.release();
            return false;
        };
        f.listener = control.Listener.open(sp) catch {
            held.release();
            return false;
        };
        f.held = held;
        f.up = true;
        return true;
    }

    /// Goes down as a helper that exits: its socket, then its lock.
    fn goDown(f: *Fake) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.goDownLocked();
    }

    fn goDownLocked(f: *Fake) void {
        if (!f.up) return;
        // Read while the lock is held: once it is free, the driver may lease the next generation,
        // which is not the one that went down.
        if (leasedGeneration(f.data, f.id)) |g| f.down_generation = g;
        if (f.listener) |*l| l.close();
        f.listener = null;
        if (f.held) |*h| h.release();
        f.held = null;
        f.up = false;
        f.run += 1;
    }

    fn stop(f: *Fake) void {
        f.quit.store(true, .release);
        if (f.wake) |*w| w.signal();
        if (f.accept_thread) |t| t.join();
        for (&f.conns) |*t| if (t.*) |th| {
            th.join();
            t.* = null;
        };
        if (f.wake) |*w| {
            w.deinit();
            f.wake = null;
        }
        f.goDown();
        if (f.line_read) |fd| sys.close(fd);
        f.line_read = null;
    }

    /// Sends `r` on every connection that pinged, as a helper tells what it saw.
    fn emit(f: *Fake, r: control.Reply) !void {
        f.mutex.lock();
        defer f.mutex.unlock();
        var out: [1024]u8 = undefined;
        const line = try control_json.writeLine(&out, r);
        var sent = false;
        for (f.events) |e| if (e) |fd| {
            socket.sendAll(fd, line) catch continue;
            sent = true;
        };
        if (!sent) return error.NoListener;
    }

    /// Ends every connection that pinged, as a helper that lost them while it runs on.
    fn hangUp(f: *Fake) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.hang_ups += 1;
    }

    fn isEventsLocked(f: *const Fake, fd: sys.Fd) bool {
        for (f.events) |e| if (e) |held| if (held == fd) return true;
        return false;
    }

    fn pinged(f: *Fake) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        for (f.events) |e| if (e != null) return true;
        return false;
    }

    fn acceptLoop(f: *Fake) void {
        while (!f.quit.load(.acquire)) {
            f.mutex.lock();
            const conn = if (f.listener) |*l| (l.accept() catch null) else null;
            if (!f.up and f.relaunch) {
                if (leasedRun(f.data, f.id)) |g| if (g > f.down_generation and f.launched(g) and !f.comeUp()) {
                    f.troubles += 1;
                };
            }
            f.mutex.unlock();
            if (conn) |fd| {
                const placed = for (&f.conns, &f.ended, 0..) |*t, *done, i| {
                    if (t.*) |th| {
                        if (!done.load(.acquire)) continue;
                        th.join();
                        t.* = null;
                    }
                    done.store(false, .release);
                    t.* = std.Thread.spawn(.{}, serveAt, .{ f, fd, i }) catch null;
                    break t.* != null;
                } else false;
                if (!placed) sys.close(fd);
                continue;
            }
            sleepUs(500);
        }
    }

    fn launched(f: *const Fake, generation: u64) bool {
        const p = f.needs orelse return true;
        if (!f.needs_generation) return exists(p);
        const text = sys.readFileAlloc(testing.allocator, p, 4096) catch return false;
        defer testing.allocator.free(text);
        var want_buf: [40]u8 = undefined;
        const want = std.fmt.bufPrint(&want_buf, "--generation {d} ", .{generation}) catch return false;
        return holds(text, want);
    }

    /// Whether it did not go down since `run`.
    fn isRun(f: *Fake, run: u64) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        return f.run == run;
    }

    /// Leaves every `tag` unanswered from now on.
    fn keep(f: *Fake, tag: CommandTag) void {
        f.kept.getPtr(tag).store(true, .release);
    }

    fn letGo(f: *Fake, tag: CommandTag) void {
        f.kept.getPtr(tag).store(false, .release);
    }

    /// Waits until it was sent `n` of `tag`.
    fn waitSent(f: *Fake, tag: CommandTag, n: usize) !void {
        const begun = try sys.tryAwakeNs();
        while (f.came.getPtr(tag).load(.acquire) < n) {
            if (try msSince(begun) > hang_ms) return error.TimedOut;
            sleepUs(500);
        }
    }

    fn serveAt(f: *Fake, fd: sys.Fd, i: usize) void {
        defer f.ended[i].store(true, .release);
        f.serve(fd);
    }

    fn serve(f: *Fake, fd: sys.Fd) void {
        defer sys.close(fd);
        f.mutex.lock();
        const my_run = f.run;
        const my_hang_ups = f.hang_ups;
        f.mutex.unlock();
        const buf = testing.allocator.alloc(u8, control.frame_max) catch return;
        defer testing.allocator.free(buf);
        const scratch = testing.allocator.alignedAlloc(u8, .fromByteUnits(control_json.scratch_align), control.scratch_size) catch return;
        defer testing.allocator.free(scratch);
        var len: usize = 0;
        defer f.forgetEvents(fd);
        while (!f.quit.load(.acquire)) {
            f.mutex.lock();
            const same = f.run == my_run and (f.hang_ups == my_hang_ups or !f.isEventsLocked(fd));
            f.mutex.unlock();
            if (!same) return;
            const wake_fd = if (f.wake) |w| w.read_fd else -1;
            var pfd = [_]socket.PollFd{
                .{ .fd = fd, .events = socket.poll_in, .revents = 0 },
                .{ .fd = wake_fd, .events = socket.poll_in, .revents = 0 },
            };
            const nfds: c.nfds_t = if (wake_fd >= 0) 2 else 1;
            const poll_ms: c_int = if (wake_fd >= 0) 1000 else 10;
            if (c.poll(&pfd, nfds, poll_ms) <= 0) continue;
            if (wake_fd >= 0 and (pfd[1].revents & socket.poll_in) != 0) continue;
            if ((pfd[0].revents & (socket.poll_in | socket.poll_hup | socket.poll_err)) == 0) continue;
            const got = socket.recvSome(fd, buf[len..]) catch return;
            const n = got orelse continue;
            if (n == 0) return;
            len += n;
            while (std.mem.indexOfScalar(u8, buf[0..len], '\n')) |nl| {
                const cmd = control_json.parse(control.Command, buf[0..nl], scratch) catch return;
                _ = f.came.getPtr(cmd).fetchAdd(1, .acq_rel);
                while (f.kept.getPtr(cmd).load(.acquire) and !f.quit.load(.acquire)) {
                    // A helper that went down meanwhile answers nothing: its connections end with it.
                    if (!f.isRun(my_run)) return;
                    sleepUs(500);
                }
                switch (cmd) {
                    // Answered with a descriptor, which ends the connection.
                    .lifeline => {
                        sys.sleepMs(f.delay_lifeline_ms);
                        return f.giveLifeline(fd);
                    },
                    .apply_policy => sys.sleepMs(f.delay_apply_ms),
                    .answer => sys.sleepMs(f.delay_answer_ms),
                    else => {},
                }
                const ends = f.handle(fd, cmd);
                std.mem.copyForwards(u8, buf[0 .. len - nl - 1], buf[nl + 1 .. len]);
                len -= nl + 1;
                if (ends) {
                    sys.sleepMs(f.delay_stop_ms);
                    f.goDown();
                    return;
                }
            }
        }
    }

    /// Hands the write end of a new lifeline over `fd`, or refuses with one byte. A line is
    /// handed over once; once the engine ended it, gvproxy starts again on a fresh one, which
    /// is handed over in its turn.
    fn giveLifeline(f: *Fake, fd: sys.Fd) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.counts.getPtr(.lifeline).* += 1;
        if (f.refuse_lifelines > 0) f.refuse_lifelines -= 1 else if (f.gives_lifeline) {
            const free = if (f.line_read) |old| lineDone(old) else true;
            if (free) return f.handOver(fd);
        }
        socket.sendAll(fd, "x") catch |err| switch (err) {
            error.SendFailed => f.troubles += 1,
        };
    }

    fn handOver(f: *Fake, fd: sys.Fd) void {
        if (f.line_read) |old| {
            sys.close(old);
            f.line_read = null;
            f.lines_ended += 1;
        }
        var pipe: [2]sys.Fd = undefined;
        if (c.pipe(&pipe) != 0) {
            f.troubles += 1;
            return;
        }
        // The helper keeps no copy of the write end once it is sent.
        defer sys.close(pipe[1]);
        control.sendFd(fd, pipe[1]) catch |err| switch (err) {
            error.SendFailed => {
                f.troubles += 1;
                sys.close(pipe[0]);
                return;
            },
        };
        f.line_read = pipe[0];
        f.lines_given += 1;
    }

    /// Whether the line whose read end is `fd` ended: the engine closed its end.
    fn lineDone(fd: sys.Fd) bool {
        const ready = socket.pollReadable(fd, 0) catch return false;
        if (!ready) return false;
        var b: [1]u8 = undefined;
        return c.read(fd, &b, 1) == 0;
    }

    /// How many lines the engine ended, waiting up to `wait_ms` for there to be `want`.
    fn linesEnded(f: *Fake, want: usize, wait_ms: u32) usize {
        var wait: Wait = .upTo(wait_ms);
        while (true) {
            f.mutex.lock();
            const now = f.lines_ended + @intFromBool(if (f.line_read) |fd| lineDone(fd) else false);
            f.mutex.unlock();
            if (now >= want or !wait.more()) return now;
        }
    }

    /// How many lines were handed over, waiting up to `wait_ms` for there to be `want`.
    fn linesGiven(f: *Fake, want: usize, wait_ms: u32) usize {
        var wait: Wait = .upTo(wait_ms);
        while (true) {
            f.mutex.lock();
            const now = f.lines_given;
            f.mutex.unlock();
            if (now >= want or !wait.more()) return now;
        }
    }

    fn forgetEvents(f: *Fake, fd: sys.Fd) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        for (&f.events) |*e| if (e.*) |held| if (held == fd) {
            e.* = null;
        };
    }

    /// Its answer to `status`, with `fault` as why it is paused. The mutex is held.
    fn where(f: *Fake, fault: []const u8) control.Reply {
        const gen = leasedGeneration(f.data, f.id) orelse return .{ .err = .{ .code = .failed } };
        const phase = phase: {
            const now = sys.tryAwakeNs() catch 0;
            if (f.booted_at_ns > now) break :phase .waiting;
            if (f.waiting_statuses == 0) break :phase f.phase;
            f.waiting_statuses -= 1;
            break :phase .waiting;
        };
        return .{ .status = .{ .generation = gen, .phase = phase, .policy_epoch = if (f.policy) |p| p.epoch else 1, .fault = fault } };
    }

    /// Records `cmd` and answers it; true when the helper then exits.
    fn handle(f: *Fake, fd: sys.Fd, cmd: control.Command) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.counts.getPtr(std.meta.activeTag(cmd)).* += 1;
        var r: control.Reply = .ok;
        switch (cmd) {
            .ping => for (&f.events) |*e| if (e.* == null) {
                e.* = fd;
                break;
            },
            .status => r = f.where(""),
            // A helper from before `status_why` does not know it.
            .status_why => r = if (f.says_no_why) .{ .err = .{ .code = .bad_command } } else f.where(switch (f.phase) {
                .paused => f.fault,
                .waiting, .holding, .booted, .exited => "",
            }),
            .apply_policy => |a| apply: {
                r = if (f.refuses_narrowings and a.narrowing) .{ .err = .{ .code = .failed } } else f.apply_reply;
                switch (r) {
                    .ok => {
                        const p = a.policy();
                        if (f.keeps_narrowest) if (p) |*new| if (f.policy) |*old| if (new.epoch == old.epoch) {
                            const both = lease_mod.narrowest(old, new);
                            if (!lease_mod.samePayload(&both, new)) r = .{ .err = .{ .code = .failed } };
                            f.policy = both;
                            break :apply;
                        };
                        f.policy = p;
                        if (f.loses_applies > 0) {
                            f.loses_applies -= 1;
                            _ = c.shutdown(fd, c.SHUT.RDWR);
                            return false;
                        }
                    },
                    .err, .status, .link_requested, .port_finished, .paused_by_fault, .held, .yes_spent, .hold_ended, .listeners, .preview_opened => {},
                }
            },
            .attach_secret => |a| {
                r = f.attach_reply;
                f.secret_id = a.id;
                f.secret_epoch = a.epoch;
                @memcpy(f.secret_value[0..a.value.len], a.value);
                f.secret_len = a.value.len;
                @memcpy(f.secret_name[0..a.name.len], a.name);
                f.secret_name_len = a.name.len;
                @memcpy(f.secret_placeholder[0..a.placeholder.len], a.placeholder);
                f.secret_placeholder_len = a.placeholder.len;
                @memcpy(f.secret_env_var[0..a.env_var.len], a.env_var);
                f.secret_env_var_len = a.env_var.len;
                if (f.loses_attaches > 0) {
                    f.loses_attaches -= 1;
                    _ = c.shutdown(fd, c.SHUT.RDWR);
                    return false;
                }
            },
            .detach_secret => |d| {
                r = f.detach_reply;
                f.detached = d;
            },
            .wipe_secret => |w| {
                r = f.wipe_reply;
                f.wiped = w.id;
                f.wiped_at_epoch = if (f.policy) |p| p.epoch else 0;
            },
            .checkpoint => |k| {
                r = f.checkpoint_reply;
                f.checkpointed = k.id;
            },
            .open_port => |o| {
                r = f.open_port_reply;
                f.port = o.port_id;
                @memcpy(f.port_url[0..o.link_url.len], o.link_url);
                f.port_url_len = o.link_url.len;
            },
            .open_forward => |o| {
                r = f.open_port_reply;
                f.port = o.port_id;
                f.forward = .{ o.guest_port, o.host_port, o.helper_gen };
            },
            .open_preview => |o| {
                r = f.open_port_reply;
                f.port = o.port_id;
                f.forward = .{ 0, o.host_port, o.helper_gen };
            },
            .open_keyed_preview => |o| if (!f.knows_preview_keys) {
                r = .{ .err = .{ .code = .bad_command } };
            } else {
                r = f.open_port_reply;
                f.port = o.port_id;
                f.forward = .{ 0, o.host_port, o.helper_gen };
                switch (r) {
                    .ok => r = .{ .preview_opened = .{ .key = f.preview_key } },
                    .err, .status, .link_requested, .port_finished, .paused_by_fault, .held, .yes_spent, .hold_ended, .listeners, .preview_opened => {},
                }
                if (f.loses_preview_key) return false;
            },
            .close_port => |k| {
                r = f.close_port_reply;
                f.port = k.port_id;
            },
            .fork => |k| {
                r = f.fork_reply;
                f.fork_checkpoint = k.target_id;
                f.fork_id = k.fork_id;
                @memcpy(f.fork_dir[0..k.dest_dir.len], k.dest_dir);
                f.fork_dir_len = k.dest_dir.len;
            },
            .pause => {
                r = f.pause_reply;
                switch (r) {
                    .ok => f.phase = .paused,
                    else => {},
                }
                if (f.loses_pause) {
                    _ = c.shutdown(fd, 2);
                    return false;
                }
            },
            .@"resume" => {
                f.phase = .booted;
                f.fault = "";
            },
            // A helper from before numbers: it says each thing once, with none.
            .numbered, .taken => r = .{ .err = .{ .code = .bad_command } },
            .connect, .stop, .lifeline, .register_launch, .answer, .ask_again => {},
        }
        var out: [1024]u8 = undefined;
        const line = control_json.writeLine(&out, r) catch |err| switch (err) {
            error.TooLong, error.BadText => {
                f.troubles += 1;
                return false;
            },
        };
        const keeps = switch (cmd) {
            .status, .status_why => f.holds_status and f.isEventsLocked(fd),
            .@"resume" => f.holds_resume,
            else => false,
        };
        if (keeps) {
            @memcpy(f.held_line[0..line.len], line);
            f.held_len = line.len;
            f.held_fd = fd;
            f.holds_status = false;
            f.holds_resume = false;
            return false;
        }
        socket.sendAll(fd, line) catch |err| switch (err) {
            error.SendFailed => f.troubles += 1,
        };
        return switch (cmd) {
            .stop => !f.ignores_stop,
            .ping, .status, .status_why, .apply_policy, .attach_secret, .detach_secret, .wipe_secret, .checkpoint => false,
            .open_port, .close_port, .pause, .@"resume", .fork, .connect, .lifeline, .register_launch, .answer, .ask_again, .numbered, .taken => false,
            .open_forward, .open_preview, .open_keyed_preview => false,
        };
    }

    /// The computer's disk is full: the helper pauses it, and tells who listens.
    fn pauseForFault(f: *Fake, fault: []const u8) void {
        {
            f.mutex.lock();
            defer f.mutex.unlock();
            f.phase = .paused;
            f.fault = fault;
        }
        f.emit(.paused_by_fault) catch |err| switch (err) {
            // With no engine there, it told nobody.
            error.NoListener, error.TooLong, error.BadText => {},
        };
    }

    fn holdsAnswer(f: *Fake) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        return f.held_fd != null;
    }

    /// Sends the answer it kept.
    fn sendHeld(f: *Fake) !void {
        f.mutex.lock();
        defer f.mutex.unlock();
        const fd = f.held_fd orelse return error.TestUnexpectedResult;
        f.held_fd = null;
        try socket.sendAll(fd, f.held_line[0..f.held_len]);
    }

    fn asked(f: *Fake, tag: CommandTag) usize {
        f.mutex.lock();
        defer f.mutex.unlock();
        return f.counts.get(tag);
    }

    fn isUp(f: *Fake) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        return f.up;
    }
};

/// The helper program of computer `id`, as a process of its own that the driver launches: it writes
/// its arguments in `args`, takes the lock and listens, and writes in `asked` each line it is sent. It
/// answers as one that booted, refuses a policy while a file `refuses` is there, has no lifeline to
/// hand over, for the engine that launched it holds the one there is, and ends at a stop. Its
/// gvproxy's guard is a child that writes `cut` in the file of that name once the lifeline ended.
fn writeLaunched(b: *Bench, id: u64) !void {
    const script =
        \\import fcntl, json, os, select, socket, sys
        \\top = os.path.dirname(os.path.realpath(__file__))
        \\at = lambda name: os.path.join(top, name)
        \\gen = int(sys.argv[sys.argv.index("--generation") + 1])
        \\status = json.loads(STATUS)
        \\status["status"]["generation"] = gen
        \\status = json.dumps(status, separators=(",", ":")) + "\n"
        \\with open(at("args"), "w") as f:
        \\    f.write(" ".join(sys.argv[1:]) + "\n")
        \\if os.fork() == 0:
        \\    while os.read(3, 64):
        \\        pass
        \\    with open(at("cut"), "a") as f:
        \\        f.write("cut\n")
        \\    os._exit(0)
        \\os.close(3)
        \\held = open(LOCK, "a")
        \\fcntl.flock(held, fcntl.LOCK_EX)
        \\s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        \\s.bind(PATH + ".new")
        \\s.listen(64)
        \\os.rename(PATH + ".new", PATH)
        \\conns = {}
        \\while True:
        \\    ready, _, _ = select.select([s] + list(conns), [], [])
        \\    for r in ready:
        \\        if r is s:
        \\            conns[s.accept()[0]] = b""
        \\            continue
        \\        try:
        \\            got = r.recv(65536)
        \\        except OSError:
        \\            got = b""
        \\        lines = (conns[r] + got).split(b"\n")
        \\        conns[r] = lines.pop()
        \\        try:
        \\            for line in lines:
        \\                with open(at("asked"), "ab") as f:
        \\                    f.write(line + b"\n")
        \\                what = next(iter(json.loads(line)))
        \\                if what == "lifeline":
        \\                    r.sendall(b"x")
        \\                    got = b""
        \\                    break
        \\                refused = what == "apply_policy" and os.path.exists(at("refuses"))
        \\                r.sendall((status if what == "status" else NO if refused else YES).encode())
        \\                if what == "stop":
        \\                    os._exit(0)
        \\        except OSError:
        \\            got = b""
        \\        if not got:
        \\            del conns[r]
        \\            r.close()
        \\
    ;
    var dir_buf: sys.PathBuf = undefined;
    var lock_buf: sys.PathBuf = undefined;
    const lock = try sys.pathZ(&lock_buf, "{s}/{s}", .{ try computerDir(&dir_buf, b.tmp.path(), id), lock_mod.file_name });
    var sock_buf: [socket.path_len_max + 1]u8 = undefined;
    const path = try control.socketPath(&sock_buf, b.tmp.path(), id);
    var out: [3][512]u8 = undefined;
    const status = try control_json.writeLine(&out[0], control.Reply{ .status = .{ .generation = 1, .phase = .booted, .policy_epoch = 1 } });
    const yes = try control_json.writeLine(&out[1], @as(control.Reply, .ok));
    const no = try control_json.writeLine(&out[2], control.Reply{ .err = .{ .code = .failed } });
    var text_buf: [8192]u8 = undefined;
    const text = try std.fmt.bufPrint(
        &text_buf,
        "#!/usr/bin/python3 -I\nLOCK = {f}\nPATH = {f}\nSTATUS = {f}\nYES = {f}\nNO = {f}\n{s}",
        .{ std.json.fmt(lock, .{}), std.json.fmt(path, .{}), std.json.fmt(status, .{}), std.json.fmt(yes, .{}), std.json.fmt(no, .{}), script },
    );
    try writeTestFile(b.tmp.path(), "ravine-helper", text, 0o700);
    b.driver.config.helper_bin = try b.tmp.sub(&b.bin_buf, "ravine-helper");
}

/// How many times the file at `path` holds `needle`.
fn timesIn(path: [:0]const u8, needle: []const u8) !usize {
    const text = try readAll(path);
    defer testing.allocator.free(text);
    return std.mem.count(u8, text, needle);
}

/// The generation the lease lets run, or null when it lets none run or does not read.
fn leasedRun(data: []const u8, id: u64) ?u64 {
    var buf: sys.PathBuf = undefined;
    const dir = computerDir(&buf, data, id) catch return null;
    const l = lease_mod.read(dir) catch return null;
    return if (l.run) l.generation else null;
}

/// A runner that records the link it was asked to open, and opens nothing.
const Opened = struct {
    calls: usize = 0,
    args: [2][512]u8 = undefined,
    lens: [2]usize = .{ 0, 0 },
    path: [64]u8 = undefined,
    path_len: usize = 0,

    fn runner(o: *Opened) signin.opener.Runner {
        return .{ .ctx = o, .run = run };
    }

    fn run(ctx: *anyopaque, path: []const u8, args: []const []const u8) signin.opener.RunError!void {
        const o: *Opened = @ptrCast(@alignCast(ctx));
        o.calls += 1;
        @memcpy(o.path[0..path.len], path);
        o.path_len = path.len;
        for (args[0..@min(args.len, 2)], 0..) |a, i| {
            @memcpy(o.args[i][0..a.len], a);
            o.lens[i] = a.len;
        }
    }
};

/// One test's world: a data directory, a base disk, the engine's state, a sink and a driver.
const Bench = struct {
    tmp: Tmp,
    base_buf: sys.PathBuf = undefined,
    bin_buf: sys.PathBuf = undefined,
    tool_buf: sys.PathBuf = undefined,
    world: World,
    sink: *Sink,
    driver: *HelperDriver,
    opened: Opened = .{},
    seen: Seen = .{},

    fn make(self: *Bench, tune: anytype) !void {
        self.* = .{ .tmp = try Tmp.make(), .world = undefined, .sink = undefined, .driver = undefined };
        errdefer self.tmp.remove();
        const base = try writeBaseDisk(&self.tmp, &self.base_buf);
        self.world = try World.make();
        errdefer self.world.deinit();
        self.sink = try testing.allocator.create(Sink);
        errdefer testing.allocator.destroy(self.sink);
        self.sink.* = .{};
        var config: helper.Config = .{
            .data_dir = self.tmp.path(),
            .helper_bin = "/usr/bin/false",
            .base_disk_path = base,
            .opener_runner = self.opened.runner(),
            .poll_ms = 1,
            .workers = 2,
            .import_workers = 1,
        };
        inline for (@typeInfo(@TypeOf(tune)).@"struct".field_names) |name| @field(config, name) = @field(tune, name);
        // A helper here that does not stop never will: a test about that time gives its own.
        if (!@hasField(@TypeOf(tune), "stop_timeout_ms")) config.stop_timeout_ms = config.cmd_timeout_ms;
        self.driver = try HelperDriver.init(testing.allocator, config);
        self.driver.driver().attach(self.sink);
        self.driver.driver().setView(self.world.view());
        self.driver.finishSshStart();
    }

    fn deinit(self: *Bench) void {
        self.driver.driver().setView(null);
        self.driver.driver().attach(null);
        self.driver.deinit();
        testing.allocator.destroy(self.sink);
        self.world.deinit();
        self.tmp.remove();
    }

    fn run(self: *Bench, effect: core.Effect) !Outcome {
        const r = rowOf(effect);
        return self.runRow(&r);
    }

    fn runRow(self: *Bench, r: *const EffectRow) !Outcome {
        self.driver.driver().issue(r, self.sink);
        return self.outcomeOf(r);
    }

    fn outcomeOf(self: *Bench, r: *const EffectRow) !Outcome {
        return (try self.resultOf(r)).outcome;
    }

    /// The outcomes of `rows`, which the driver answers in any order.
    fn outcomesOf(self: *Bench, rows: *const [2]EffectRow) ![2]Outcome {
        var out: [2]?Outcome = @splat(null);
        var wait: Wait = .upTo(hang_ms);
        while (true) {
            while (self.sink.take()) |p| switch (p) {
                .driver => |d| for (rows, &out) |*row, *one| if (d.effect == row.id) {
                    one.* = d.outcome;
                },
                .said => {},
                .observation => |o| self.seen.add(o),
            };
            if (out[0] != null and out[1] != null) return .{ out[0].?, out[1].? };
            if (!wait.more()) return error.TestUnexpectedResult;
        }
    }

    /// The whole result of `r`, once the driver answered; what it saw meanwhile goes into `seen`.
    /// An effect the driver holds no more and never answered is lost, which is told at once.
    fn resultOf(self: *Bench, r: *const EffectRow) !core.effects.DriverResult {
        var wait: Wait = .upTo(hang_ms);
        while (true) {
            // Asked before the sink is read: the result of an effect no longer held is there.
            const held = self.underWay(r.id);
            while (self.sink.take()) |p| switch (p) {
                .driver => |d| if (d.effect == r.id) return d,
                .said => {},
                .observation => |o| self.seen.add(o),
            };
            if (!held) {
                std.debug.print("effect {d} ({s}) ended with no answer\n", .{ @backingInt(r.id), @tagName(r.effect) });
                return error.EffectLost;
            }
            if (!wait.more()) {
                std.debug.print("effect {d} ({s}) is still under way after {d} s\n", .{ @backingInt(r.id), @tagName(r.effect), hang_ms / 1000 });
                return error.EffectHung;
            }
        }
    }

    /// Whether the driver holds effect `id`, queued or under way.
    fn underWay(self: *Bench, id: core.ids.EffectId) bool {
        self.driver.mutex.lock();
        defer self.driver.mutex.unlock();
        for (self.driver.busy) |held| if (held == id) return true;
        return false;
    }

    /// Sets computer `id` up through the driver, as the engine does first.
    fn setUp(self: *Bench, id: u64, name: []const u8, mode: api.NetworkMode) !void {
        try self.world.computer(id, name, .setting_up, mode, 0);
        try testing.expectEqual(ok, try self.run(.{ .setup_computer = .{ .computer = @fromBackingInt(id), .name = try api.ComputerName.init(name), .network_mode = mode } }));
    }

    fn fake(self: *Bench, f: *Fake, id: u64) !void {
        f.* = .{ .data = self.tmp.path(), .id = id };
        try f.start();
    }

    fn leaseOf(self: *Bench, id: u64) !lease_mod.Lease {
        var buf: sys.PathBuf = undefined;
        return lease_mod.read(try computerDir(&buf, self.tmp.path(), id));
    }

    fn computerRow(self: *Bench, i: usize) *api.ComputerRow {
        return &self.world.state.computers.items[i];
    }
};

const ok: Outcome = .ok;
const failed: Outcome = .{ .failed = .failed };

fn cid(n: u64) core.ids.ComputerId {
    return @fromBackingInt(n);
}

fn readAll(path: [:0]const u8) ![]u8 {
    return sys.readFileAlloc(testing.allocator, path, 1 << 24);
}

fn holds(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

/// A folder of the Mac to import: one file, and an env file that stays behind.
fn importSource(b: *Bench, buf: *sys.PathBuf) ![:0]const u8 {
    const src = try b.tmp.sub(buf, "src");
    try sys.mkdirPrivate(src);
    try writeTestFile(src, "notes.txt", "kept\n", 0o600);
    try writeTestFile(src, ".env", "TOKEN=left\n", 0o600);
    return src;
}

fn importOf(source: []const u8) !core.Effect {
    return importOn(1, source);
}

fn importOn(computer: u64, source: []const u8) !core.Effect {
    return .{ .import_files = .{ .computer = cid(computer), .spec = .{
        .source = try api.Path.init(source),
        .dest = try api.GuestPath.init("app"),
        .include_ignored = false,
        .include_env = false,
        .https_remotes = false,
    } } };
}

/// A fake ssh that records each try in `tries` and answers like a computer whose sshd does not
/// listen: it ends at once, failed.
fn refusedSsh(b: *Bench, script_buf: *sys.PathBuf) ![:0]const u8 {
    const script = try b.tmp.sub(script_buf, "refused-ssh");
    var text_buf: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho try >> {s}/tries\nexit 255\n", .{b.tmp.path()});
    try writeTestFile(b.tmp.path(), "refused-ssh", text, 0o700);
    return script;
}

fn countTries(b: *Bench) !usize {
    var path_buf: sys.PathBuf = undefined;
    const path = try b.tmp.sub(&path_buf, "tries");
    if (!exists(path)) return 0;
    const text = try readAll(path);
    defer testing.allocator.free(text);
    return std.mem.count(u8, text, "try\n");
}

/// Whether helpers get scopes here: only Linux starts a program detached.
const starts_scopes = switch (@import("builtin").os.tag) {
    .linux => true,
    else => false,
};

/// Stands in for systemd's two programs: each writes where it was told the user's systemd is
/// and its arguments, `systemd-run` to `{tmp}/run.log` and `systemctl` to `{tmp}/ctl.log`, and
/// ends well. `systemd-run` says a word on each of its standard streams and starts nothing: the
/// fake helper comes up once its log names the generation.
fn fakeSystemd(b: *Bench, run_buf: *sys.PathBuf, ctl_buf: *sys.PathBuf) !void {
    var text_buf: [2 * sys.path_max]u8 = undefined;
    const run = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$XDG_RUNTIME_DIR $* \" > {s}/run.log\necho out\necho err >&2\nexit 0\n", .{b.tmp.path()});
    try writeTestFile(b.tmp.path(), "systemd-run", run, 0o700);
    const ctl = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$XDG_RUNTIME_DIR $*\" >> {s}/ctl.log\nexit 0\n", .{b.tmp.path()});
    try writeTestFile(b.tmp.path(), "systemctl", ctl, 0o700);
    const run_path = try b.tmp.sub(run_buf, "systemd-run");
    const ctl_path = try b.tmp.sub(ctl_buf, "systemctl");
    b.driver.config.systemd_run_path = run_path;
    b.driver.config.systemctl_path = ctl_path;
}

/// The scope of computer 1's helper.
fn unitOf(b: *Bench, buf: *[helper_daemon.systemd.unit_len]u8) []const u8 {
    return helper_daemon.systemd.unit(buf, b.driver.folderTag().?, 1);
}

/// A launchd helper, running and held by the engine as running, whose lifeline the monitor
/// takes once the engine hands the driver its view, as after a restart.
fn adoptLaunchd(b: *Bench, f: *Fake) !void {
    try b.setUp(1, "main", .limited);
    try b.fake(f, 1);
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.driver.driver().setView(b.world.view());
}

fn writeUserConfig(path: [:0]const u8, text: []const u8) !void {
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.pwriteAll(fd, text, 0);
}

const test_identity = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----\n";
/// An `ssh-ed25519` public key as a `.pub` file holds it: the base64 of its 51-byte blob.
const test_host_key = b64Of("\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20" ++ "ravine-test-host-key-0123456789a");

fn b64Of(comptime blob: []const u8) *const [std.base64.standard.Encoder.calcSize(blob.len)]u8 {
    const encoded = comptime blk: {
        var out: [std.base64.standard.Encoder.calcSize(blob.len)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&out, blob);
        break :blk out;
    };
    return &encoded;
}

/// Writes the base image's SSH files beside it, as `prep-base.sh` leaves them.
fn writeSidecars(b: *Bench, pub_text: []const u8) !void {
    try writeTestFile(b.tmp.path(), "id_ed25519", test_identity, 0o600);
    try writeTestFile(b.tmp.path(), "ssh_host_ed25519_key.pub", pub_text, 0o600);
}

/// Puts in `dir`, the folder of a computer not set up yet, the disk of one that an earlier Ravine
/// made: a copy of the base with no token beside it.
fn olderDisk(b: *Bench, dir: [:0]const u8) !void {
    var buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try b.tmp.sub(&buf, "computers"));
    try sys.mkdirPrivate(dir);
    try writeTestFile(dir, "disk.raw", "a disk", 0o600);
}

fn sshFile(buf: *sys.PathBuf, data: []const u8, id: u64, name: []const u8) ![:0]const u8 {
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, data, id);
    return sys.pathZ(buf, "{s}/ssh/{s}", .{ dir, name });
}

/// A recipe's kept disk in the bench's data directory, as a build leaves one, and what makes
/// claims of it.
const KeptDisk = struct {
    key: recipes.store.CacheKey = .{ .arch = .native, .content_hash = @splat('a') },

    const text = "a recipe's kept disk";
    const base_id = "the base";
    /// The CPUs and the memory its recipe asks for.
    const machine: recipes.machine.Machine = .{ .cpus = 8, .memory_mib = 16 * 1024 };

    fn publish(k: *const KeptDisk, b: *Bench) !void {
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try b.tmp.sub(&buf, "recipes"));
        try sys.mkdirPrivate(try b.tmp.sub(&buf, "recipes/cache"));
        const entry = try recipes.store.cachePath(&buf, b.tmp.path(), &k.key, "");
        try sys.mkdirPrivate(entry);
        try writeTestFile(entry, recipes.store.disk_file, text, 0o600);
        const meta = try recipes.store.Meta.init(k.key, recipes.Pin.pinned, base_id, text.len);
        try recipes.store.writeMeta(&sys.real, entry, &meta);
    }

    fn refuse(_: *anyopaque, _: *const recipes.builder.BuildLaunch) recipes.builder.RunnerError!recipes.builder.BuildChild {
        return error.RunnerFailed;
    }

    /// The claim a `ravine` lays before it asks for the setup of `name`.
    fn claim(k: *const KeptDisk, b: *Bench, name: []const u8) !recipes.claim.Claim {
        const cfg: recipes.builder.Config = .{
            .data_dir = b.tmp.path(),
            .base_disk_path = "",
            .base_id = base_id,
            .runner = .{ .ctx = @constCast(k), .spawn_fn = refuse },
        };
        return recipes.claim.Claim.make(testing.allocator, &cfg, &k.key, name, .{ .disk_mib = 1, .machine = machine }, 0);
    }
};

/// A bench of a launchd helper for computer 1, started, whose fake hands a fresh lifeline each
/// time its gvproxy starts again.
fn launchdStarted(b: *Bench, f: *Fake) !void {
    try b.make(.{ .launch_mode = .launchd });
    errdefer b.deinit();
    // The driver runs it for as long as the bench is there, past the return from here.
    const script = try b.tmp.sub(&b.tool_buf, "launchctl");
    try writeTestFile(b.tmp.path(), "launchctl", "#!/bin/sh\nexit 0\n", 0o700);
    b.driver.config.launchctl_path = script;
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    f.* = .{ .data = b.tmp.path(), .id = 1, .relaunch = true };
    try f.loop();
    errdefer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
}

test "a computer starts with the CPUs and the memory its recipe asks for, and a fork has those of its source" {
    // The tiny limits have room for fewer computers than the four this takes.
    if (!spawns_helpers or core.limits.computers < 4) return;
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var text_buf: [512]u8 = undefined;
    try writeTestFile(b.tmp.path(), "ravine-helper", try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" > {s}/args\nexit 0\n", .{b.tmp.path()}), 0o700);
    var script_buf: sys.PathBuf = undefined;
    b.driver.config.helper_bin = try b.tmp.sub(&script_buf, "ravine-helper");
    var args_buf: sys.PathBuf = undefined;
    const args_path = try b.tmp.sub(&args_buf, "args");
    const kept: KeptDisk = .{};
    try kept.publish(&b);
    var claim = try kept.claim(&b, "web");
    defer claim.release(testing.allocator);
    try b.setUp(1, "web", .limited);
    try b.setUp(2, "plain", .limited);
    for ([_]u64{ 1, 2 }, [_]bool{ true, false }) |id, asks| {
        b.computerRow(id - 1).state = .starting;
        var f: Fake = .{ .data = b.tmp.path(), .id = id, .relaunch = true, .needs = args_path, .needs_generation = true };
        try f.loop();
        defer f.stop();
        try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(id), .helper_gen = 1, .policy_epoch = 1 } }));
        const args = try readAll(args_path);
        defer testing.allocator.free(args);
        try testing.expectEqual(asks, holds(args, " --cpus 8 --mem 16384"));
        try testing.expectEqual(asks, holds(args, "--cpus") or holds(args, "--mem"));
        try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(id) } }));
        sys.unlink(args_path) catch return error.TestUnexpectedResult;
    }

    // Forks of a stopped computer that says them, and of the same one when it says none.
    var dir_buf: sys.PathBuf = undefined;
    const source = try computerDir(&dir_buf, b.tmp.path(), 2);
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(2), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } }));
    for ([_]u64{ 3, 4 }, [_]?recipes.machine.Machine{ null, KeptDisk.machine }) |id, want| {
        if (want) |m| try recipes.machine.write(&sys.real, source, m);
        try b.world.computer(id, "fork", .setting_up, .limited, 0);
        try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(2), .checkpoint = @fromBackingInt(7), .fork = cid(id), .name = try api.ComputerName.init("fork") } }));
        var fork_buf: sys.PathBuf = undefined;
        try testing.expectEqual(want, try recipes.machine.read(&sys.real, try computerDir(&fork_buf, b.tmp.path(), id)));
    }
}

/// Waits for the fake helper to have been asked to stop, and to be down.
fn stopsRunning(f: *Fake) bool {
    var wait: Wait = .upTo(hang_ms);
    while (f.asked(.stop) < 1 or f.isUp()) if (!wait.more()) return false;
    return true;
}

/// Lets nothing new be written in computer `id`'s folder, or everything again.
fn lockFolder(b: *Bench, id: u64, locked: bool) !void {
    var dir_buf: sys.PathBuf = undefined;
    try sys.chmod(try computerDir(&dir_buf, b.tmp.path(), id), if (locked) 0o500 else 0o700);
}

/// A test-only PATH prefix with a no-op `sync` stub for LocalGuest import tests so macOS
/// does not stall on host-wide `sync(2)`. Production SshGuest never uses this.
fn localImportBin(b: *Bench, buf: *sys.PathBuf) ![:0]const u8 {
    const bin = try b.tmp.sub(buf, "import-bin");
    try sys.mkdirPrivate(bin);
    try writeTestFile(bin, "sync", "#!/bin/sh\nexit 0\n", 0o755);
    return bin;
}

test "on Linux: a helper is started in its computer's scope through systemd-run, with no lifeline of the engine's, and its scope is stopped once it is" {
    if (!starts_scopes) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .launch_mode = .systemd_scope, .runtime_dir = "/run/user/4242" });
    defer b.deinit();
    var run_buf: sys.PathBuf = undefined;
    var ctl_buf: sys.PathBuf = undefined;
    try fakeSystemd(&b, &run_buf, &ctl_buf);
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    var run_log_buf: sys.PathBuf = undefined;
    const run_log = try b.tmp.sub(&run_log_buf, "run.log");
    var ctl_log_buf: sys.PathBuf = undefined;
    const ctl_log = try b.tmp.sub(&ctl_log_buf, "ctl.log");
    var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = run_log, .needs_generation = true };
    try f.loop();
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    {
        // The whole of what systemd-run was asked: the user's systemd, a scope named by the
        // computer whose stop ends every process in it, and then the helper as it is started
        // anywhere, without a lifeline of the engine's.
        const ran = try readAll(run_log);
        defer testing.allocator.free(ran);
        var want_buf: [4 * sys.path_max]u8 = undefined;
        var unit_buf: [helper_daemon.systemd.unit_len]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "/run/user/4242 --user --scope --quiet --collect --unit={s} --property=KillMode=control-group --property=TimeoutStopSec=10 -- /usr/bin/false run --computer 0000000000000001 --data {s} --generation 1 \n", .{ unitOf(&b, &unit_buf)[0..helper_daemon.systemd.name_len], b.tmp.path() });
        try testing.expectEqualStrings(want, ran);
        // A scope left of the computer was stopped before its unit's name was taken again.
        const calls = try readAll(ctl_log);
        defer testing.allocator.free(calls);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "/run/user/4242 --user stop {s}\n", .{unitOf(&b, &unit_buf)}), calls);
    }
    {
        // What it said went to the helper's log in the computer's folder.
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
        var log_buf: sys.PathBuf = undefined;
        const log = try sys.pathZ(&log_buf, "{s}/helper.log", .{dir});
        var wait: Wait = .upTo(hang_ms);
        while (true) {
            const said = try readAll(log);
            defer testing.allocator.free(said);
            if ((holds(said, "out\n") and holds(said, "err\n")) or !wait.more()) break;
        }
        const said = try readAll(log);
        defer testing.allocator.free(said);
        try testing.expect(holds(said, "out\n"));
        try testing.expect(holds(said, "err\n"));
    }
    // The start took the helper's own lifeline before it was done, and the helper is watched
    // as one the engine did not spawn.
    try testing.expectEqual(@as(usize, 1), f.asked(.lifeline));
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
    try testing.expectEqual(@as(?u32, 1), b.driver.watching(1));
    // A narrowing the helper fails: the engine closes the lifeline, so gvproxy's guard sees its
    // end (GvKill), and the helper is neither killed nor stopped.
    f.apply_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    try testing.expectEqual(@as(usize, 1), f.linesEnded(1, hang_ms));
    try testing.expect(f.isUp());
    try testing.expectEqual(@as(usize, 0), f.asked(.stop));
    f.apply_reply = .ok;
    // Stopped: the scope is stopped once the lock is free, and nothing was killed.
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    const after = try readAll(ctl_log);
    defer testing.allocator.free(after);
    var line_buf: [128]u8 = undefined;
    var unit_buf: [helper_daemon.systemd.unit_len]u8 = undefined;
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, after, try std.fmt.bufPrint(&line_buf, "--user stop {s}\n", .{unitOf(&b, &unit_buf)})));
    try testing.expect(!holds(after, " kill "));
}

test "on Linux, where systemd gives scopes: a helper the driver starts runs in its computer's scope, and stopping the computer leaves nothing in it" {
    if (!starts_scopes) return error.SkipZigTest;
    // The system's own systemd-run and systemctl, asked where the user's systemd is: a host
    // that gives no scope, as most containers, has nothing to hold them to.
    var runtime_buf: sys.PathBuf = undefined;
    const runtime_dir = try helper_daemon.systemd.runtimeDir(&runtime_buf, sys.getenv("XDG_RUNTIME_DIR"), sys.geteuid());
    if (!driver_mod.linux_host.scopes(.{ .runtime_dir = runtime_dir })) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .launch_mode = .systemd_scope, .runtime_dir = runtime_dir });
    defer b.deinit();
    // The helper program: it says its process, its control group and its arguments, then
    // stays, as a helper and its gvproxy do, until something ends it.
    var script_buf: sys.PathBuf = undefined;
    const script = try b.tmp.sub(&script_buf, "ravine-helper");
    var text_buf: [4 * sys.path_max]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho $$ > {s}/pid\ncat /proc/self/cgroup > {s}/cgroup\necho \"$@ \" > {s}/args\nsleep 600 &\nexec sleep 600\n", .{ b.tmp.path(), b.tmp.path(), b.tmp.path() });
    try writeTestFile(b.tmp.path(), "ravine-helper", text, 0o700);
    b.driver.config.helper_bin = script;
    // An id no other run of this test has: its unit's name is this run's alone.
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const id = std.mem.readInt(u64, &rnd, .little) | 1;
    try b.setUp(id, "main", .open);
    b.computerRow(0).state = .starting;
    var args_buf: sys.PathBuf = undefined;
    const args_path = try b.tmp.sub(&args_buf, "args");
    var pid_buf: sys.PathBuf = undefined;
    const pid_path = try b.tmp.sub(&pid_buf, "pid");
    // Whatever the test comes to, the program it started does not stay behind.
    defer if (readAll(pid_path)) |said| {
        defer testing.allocator.free(said);
        if (std.fmt.parseInt(c.pid_t, std.mem.trim(u8, said, "\n"), 10)) |pid| {
            _ = c.kill(pid, .KILL);
        } else |_| {}
    } else |_| {};
    var f: Fake = .{ .data = b.tmp.path(), .id = id, .relaunch = true, .needs = args_path, .needs_generation = true };
    try f.loop();
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(id), .helper_gen = 1, .policy_epoch = 1 } }));

    // Its control group is its computer's scope, which is none of this process's.
    var unit_buf: [helper_daemon.systemd.unit_len]u8 = undefined;
    const unit = helper_daemon.systemd.unit(&unit_buf, b.driver.folderTag().?, id);
    var cgroup_buf: sys.PathBuf = undefined;
    const in = try readAll(try b.tmp.sub(&cgroup_buf, "cgroup"));
    defer testing.allocator.free(in);
    try testing.expect(holds(in, unit));
    const mine = try readAll("/proc/self/cgroup");
    defer testing.allocator.free(mine);
    try testing.expect(!holds(mine, unit));
    // It is no child of this process: there is none to wait for.
    const said = try readAll(pid_path);
    defer testing.allocator.free(said);
    const pid = try std.fmt.parseInt(c.pid_t, std.mem.trim(u8, said, "\n"), 10);
    var status: c_int = 0;
    try testing.expectEqual(@as(c.pid_t, -1), c.waitpid(pid, &status, c.W.NOHANG));
    try testing.expectEqual(@as(c_int, 0), c.kill(pid, @fromBackingInt(@intCast(0))));

    // The computer is stopped: the helper said so and let go of its lock, and its scope is
    // stopped with what it left running.
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(id) } }));
    var wait: Wait = .upTo(hang_ms);
    while (c.kill(pid, @fromBackingInt(@intCast(0))) == 0 and wait.more()) {}
    try testing.expect(c.kill(pid, @fromBackingInt(@intCast(0))) != 0);
    // The unit's name is free again: the computer's next helper takes it.
    b.computerRow(0).state = .starting;
    try sys.unlink(args_path);
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(id), .helper_gen = 2, .policy_epoch = 1 } }));
    const again = try readAll(pid_path);
    defer testing.allocator.free(again);
    try testing.expect(!std.mem.eql(u8, said, again));
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(id) } }));
}

test "on Linux: a helper in a scope that gives no lifeline is not started: the engine could not end its gvproxy" {
    if (!starts_scopes) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .launch_mode = .systemd_scope, .runtime_dir = "/run/user/4242" });
    defer b.deinit();
    var run_buf: sys.PathBuf = undefined;
    var ctl_buf: sys.PathBuf = undefined;
    try fakeSystemd(&b, &run_buf, &ctl_buf);
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    var run_log_buf: sys.PathBuf = undefined;
    const run_log = try b.tmp.sub(&run_log_buf, "run.log");
    var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = run_log, .gives_lifeline = false };
    try f.loop();
    defer f.stop();
    try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    try testing.expect(f.asked(.lifeline) >= 1);
    try testing.expect(!f.isUp());
    const l = try b.leaseOf(1);
    try testing.expect(!l.run);
    try testing.expect(l.fence_effect != 0);
    try testing.expect(b.driver.watching(1) == null);
}

test "a scope's helper started with no place to find the user's systemd in is not started" {
    if (!starts_scopes) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .launch_mode = .systemd_scope, .start_timeout_ms = 60 });
    defer b.deinit();
    var run_buf: sys.PathBuf = undefined;
    var ctl_buf: sys.PathBuf = undefined;
    try fakeSystemd(&b, &run_buf, &ctl_buf);
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    // Neither program ran: it would have asked the wrong systemd, or none.
    var log_buf: sys.PathBuf = undefined;
    try testing.expect(!exists(try b.tmp.sub(&log_buf, "run.log")));
    try testing.expect(!exists(try b.tmp.sub(&log_buf, "ctl.log")));
}

test "B12: writeSsh checks user_ssh_config for AliasCollision before overwriting managed entries" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var user_cfg_buf: sys.PathBuf = undefined;
    const user_cfg = try b.tmp.sub(&user_cfg_buf, "user_ssh_config");
    try writeTestFile(b.tmp.path(), "user_ssh_config", "Host main\n  HostName prod.example.com\n", 0o600);
    b.driver.config.user_ssh_config = user_cfg;
    try b.setUp(1, "main", .limited);
    try testing.expect(b.driver.ssh_failures.load(.acquire) > 0);
}

/// The file `name` of the SSH entries of `b`, whose text the caller frees.
fn entriesFile(b: *Bench, name: []const u8) ![]u8 {
    var buf: sys.PathBuf = undefined;
    return readAll(try sys.pathZ(&buf, "{s}/ssh/{s}", .{ b.tmp.path(), name }));
}

/// Has the driver write the SSH entries again, as any change of the computers does: computer 1, named
/// `main`, is set up once more.
fn writeEntriesAgain(b: *Bench) !void {
    try testing.expectEqual(ok, try b.run(.{ .setup_computer = .{ .computer = cid(1), .name = try api.ComputerName.init("main"), .network_mode = .limited } }));
}

/// Whether computer `id`, named `name`, has its entry in the file the user's settings include, or in
/// the one set aside for `ssh -F`, and what is said of how to reach it agrees with that.
fn expectEntry(b: *Bench, id: u64, name: []const u8, comptime where: enum { included, aside }) !void {
    var line_buf: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "\nHost {s}\n", .{name});
    const included = try entriesFile(b, "config");
    defer testing.allocator.free(included);
    const is_included = switch (where) {
        .included => true,
        .aside => false,
    };
    try testing.expectEqual(is_included, holds(included, line));
    const d = b.driver.driver();
    // Another machine writes its own entry from these, whatever this one's user has a host named.
    const info = d.ssh_info_fn.?(d.ctx, cid(id), name).?;
    try testing.expectEqualStrings(name, info.ssh_alias.slice());
    const alias = d.ssh_alias_fn.?(d.ctx, cid(id), name);
    if (is_included) return testing.expectEqualStrings(name, alias.?.slice());
    try testing.expect(alias == null and !info.config_installed);
    var cmd_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&cmd_buf, "ssh -F \"{s}/ssh/aside.conf\" {s}", .{ b.tmp.path(), name }), info.ssh_command.slice());
    const aside = try entriesFile(b, "aside.conf");
    defer testing.allocator.free(aside);
    try testing.expect(holds(aside, line));
    // No settings that include Ravine's come to the entry set aside.
    const ravine_conf = try entriesFile(b, "ravine.conf");
    defer testing.allocator.free(ravine_conf);
    try testing.expect(!holds(ravine_conf, "aside.conf"));
}

test "a computer named as a host of the user costs no other its entry, and is not said to answer ssh by its name" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var user_cfg_buf: sys.PathBuf = undefined;
    b.driver.config.user_ssh_config = try b.tmp.sub(&user_cfg_buf, "user_ssh_config");
    var text_buf: [sys.path_max + 128]u8 = undefined;
    const included = try std.fmt.bufPrint(&text_buf, "Include \"{s}/ssh/ravine.conf\"\nHost prod\n  HostName prod.example.com\n", .{b.tmp.path()});
    try writeTestFile(b.tmp.path(), "user_ssh_config", included, 0o600);
    try b.setUp(1, "main", .limited);
    try b.setUp(2, "prod", .limited);
    try b.setUp(3, "try-bun", .limited);
    try expectEntry(&b, 1, "main", .included);
    try expectEntry(&b, 2, "prod", .aside);
    try expectEntry(&b, 3, "try-bun", .included);

    // Once the user's host has another name, the next change gives the computer its own back.
    try writeTestFile(b.tmp.path(), "user_ssh_config", "Host production\n", 0o600);
    try writeEntriesAgain(&b);
    for ([_][]const u8{ "main", "prod", "try-bun" }, 1..) |name, id| try expectEntry(&b, id, name, .included);
    const aside = try entriesFile(&b, "aside.conf");
    defer testing.allocator.free(aside);
    try testing.expect(!holds(aside, "\nHost "));
}

test "a computer named as the address of a server leaves that name to the server" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    try b.setUp(2, "mini", .limited);
    try expectEntry(&b, 2, "mini", .included);
    var list: io.hosts.Registry = .init(testing.allocator);
    defer list.deinit();
    try list.add(.{ .name = "studio", .ssh_target = "me@Mini", .added_at_ns = 1 });
    try list.add(.{ .name = "main", .ssh_target = "main.example.com", .added_at_ns = 2 });
    try list.save(testing.allocator, b.tmp.path());
    try writeEntriesAgain(&b);
    try expectEntry(&b, 1, "main", .included);
    try expectEntry(&b, 2, "mini", .aside);
}

test "SSH settings others can write take no name, and every computer has an entry to be reached by" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var user_cfg_buf: sys.PathBuf = undefined;
    const user_cfg = try b.tmp.sub(&user_cfg_buf, "user_ssh_config");
    b.driver.config.user_ssh_config = user_cfg;
    try writeTestFile(b.tmp.path(), "user_ssh_config", "Host prod\n", 0o600);
    // As an editor makes it where the group of a user is the user's own (umask 002).
    try sys.chmod(user_cfg, 0o664);
    try b.setUp(1, "main", .limited);
    try b.setUp(2, "prod", .limited);
    try expectEntry(&b, 1, "main", .aside);
    try expectEntry(&b, 2, "prod", .aside);
    try sys.chmod(user_cfg, 0o600);
    try writeEntriesAgain(&b);
    try expectEntry(&b, 1, "main", .included);
    try expectEntry(&b, 2, "prod", .aside);
}

/// The names of the `Host` lines of the SSH entries of `b`, each followed by a space.
fn entryNames(b: *Bench, out: *[256]u8) ![]const u8 {
    const text = try entriesFile(b, "config");
    defer testing.allocator.free(text);
    var w: std.Io.Writer = .fixed(out);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "Host ")) try w.print("{s} ", .{line["Host ".len..]});
    return w.buffered();
}

/// Waits until the SSH entries of `b` are of the computers `want`, as `entryNames` gives them.
fn waitEntries(b: *Bench, want: []const u8) !void {
    var out: [256]u8 = undefined;
    errdefer std.debug.print("the entries are of: {s}\n", .{entryNames(b, &out) catch "(none read)"});
    const Wanted = struct {
        b: *Bench,
        names: []const u8,

        fn there(w: @This()) bool {
            var names: [256]u8 = undefined;
            const got = entryNames(w.b, &names) catch return false;
            return std.mem.eql(u8, got, w.names);
        }
    };
    try waitFor(Wanted{ .b = b, .names = want }, Wanted.there);
}

test "the SSH entries are written as the engine starts: they name the ravine that runs, and every computer it holds" {
    var b: Bench = undefined;
    try b.make(.{ .ravine_bin = "/Users/x/Downloads/Ravine.app/Contents/Helpers/ravine" });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    try b.setUp(2, "try-bun", .limited);
    for (0..2) |i| b.computerRow(i).state = .stopped;
    // The app is moved while it does not run, and an entry is lost, as when a drive was full.
    const d = b.driver.driver();
    d.setView(null);
    d.attach(null);
    var next = b.driver.config;
    b.driver.deinit();
    try writeTestFile(b.tmp.path(), "ssh/config", "", 0o600);
    next.ravine_bin = "/Applications/Ravine.app/Contents/Helpers/ravine";
    b.driver = try HelperDriver.init(testing.allocator, next);
    b.driver.driver().attach(b.sink);
    b.driver.driver().setView(b.world.view());
    try waitEntries(&b, "main try-bun ");
    const text = try entriesFile(&b, "config");
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "  ProxyCommand \"/Applications/Ravine.app/Contents/Helpers/ravine\" proxy "));
}

test "computers made and dropped at one time leave an entry for each one that is there, whichever job ends last" {
    const Case = enum {
        /// Two are dropped.
        both_dropped,
        /// The drop of one fails: it is still there.
        one_drop_fails,
        /// One is made while the other's making fails.
        one_setup_fails,
    };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var dir_buf: sys.PathBuf = undefined;
        const first_dir = try computerDir(&dir_buf, b.tmp.path(), 2);
        if (case == .one_setup_fails) {
            // The disk of the first cannot be made: a folder stands where it is first written.
            var disk_buf: sys.PathBuf = undefined;
            for ([_][]const u8{ "", "/disk.raw.tmp" }) |sub| try sys.mkdirPrivate(try sys.pathZ(&disk_buf, "{s}{s}", .{ first_dir, sub }));
            try b.world.computer(2, "fork-a", .setting_up, .limited, 0);
            try b.world.computer(3, "fork-b", .setting_up, .limited, 0);
        } else {
            try b.setUp(2, "fork-a", .limited);
            try b.setUp(3, "fork-b", .limited);
            for (1..3) |i| b.computerRow(i).state = .dropping;
        }
        if (case == .one_drop_fails) try sys.chmod(first_dir, 0o500);
        defer sys.chmod(first_dir, 0o700) catch {};
        // Both are asked before either ends: each job knows the computers of that time.
        var rows: [2]EffectRow = undefined;
        for (&rows, [_][]const u8{ "fork-a", "fork-b" }, 2..) |*row, name, id| {
            row.* = rowOf(if (case == .one_setup_fails)
                .{ .setup_computer = .{ .computer = cid(id), .name = try api.ComputerName.init(name), .network_mode = .limited } }
            else
                .{ .drop_computer = .{ .computer = cid(id) } });
            b.driver.driver().issue(row, b.sink);
        }
        const outcomes = try b.outcomesOf(&rows);
        try testing.expectEqual(ok, outcomes[1]);
        try testing.expectEqual(case == .both_dropped, outcomes[0] == .ok);
        var out: [256]u8 = undefined;
        try testing.expectEqualStrings(switch (case) {
            .both_dropped => "main ",
            .one_drop_fails => "main fork-a ",
            .one_setup_fails => "main fork-b ",
        }, try entryNames(&b, &out));
    }
}

test "a computer is made of a base disk that was moved to another drive, with a link left in its place" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var moved_buf: sys.PathBuf = undefined;
    const moved = try b.tmp.sub(&moved_buf, "moved.raw");
    var base_buf: sys.PathBuf = undefined;
    const base = try b.tmp.sub(&base_buf, "base.raw");
    try sys.rename(base, moved);
    try testing.expectEqual(@as(c_int, 0), c.symlink(moved.ptr, base.ptr));
    try b.setUp(1, "main", .limited);
    var dir_buf: sys.PathBuf = undefined;
    var disk_buf: sys.PathBuf = undefined;
    const disk = try sys.stat(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{try computerDir(&dir_buf, b.tmp.path(), 1)}));
    try testing.expectEqual(.file, disk.kind);
    try testing.expectEqual(@as(u64, base_disk_template.len), disk.size);
}

test "setup with auto_prepare_base_image downloads, preps offline, clones disk, and pins SSH keys" {
    const tf = base_image.test_fixtures;
    const ext4_bytes = try tf.makeExt4(testing.allocator);
    defer testing.allocator.free(ext4_bytes);
    const qcow2_bytes = try tf.wrapQcow2(testing.allocator, ext4_bytes);
    defer testing.allocator.free(qcow2_bytes);
    const qcow_hex = tf.sha256(qcow2_bytes);

    const srv = try tf.LocalHttp.start(qcow2_bytes);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});

    var base_tmp = try Tmp.make();
    defer base_tmp.remove();
    var base_disk_buf: sys.PathBuf = undefined;
    const base_disk = try sys.pathZ(&base_disk_buf, "{s}/base/disk.raw", .{base_tmp.path()});

    var fake_prep: tf.FakePrep = .{ .gpa = testing.allocator };
    var b: Bench = undefined;
    try b.make(.{
        .base_disk_path = base_disk,
        .kernel_path = "/fake/Image",
        .auto_prepare_base_image = true,
        .base_image_spec = base_image.ImageSpec{
            .primary_url = url,
            .mirror_url = null,
            .sha256_hex = &qcow_hex,
            .expected_bytes = qcow2_bytes.len,
            .prepared_disk_bytes = ext4_bytes.len,
            .allow_http_loopback = true,
        },
        .base_prep_poll_ms = 2,
        .base_prep_runner = fake_prep.runner(),
    });
    defer b.deinit();

    try b.setUp(9, "first", .limited);
    try testing.expectEqual(@as(u32, 1), srv.hits.load(.acquire));
    try testing.expectEqual(@as(u32, 1), fake_prep.spawns.load(.acquire));
    try testing.expect(exists(base_disk));

    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 9);
    var disk_buf: sys.PathBuf = undefined;
    try testing.expect(exists(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir})));

    var id_buf: sys.PathBuf = undefined;
    const id_text = try readAll(try sshFile(&id_buf, b.tmp.path(), 9, "id_ed25519"));
    defer testing.allocator.free(id_text);
    try testing.expect(std.mem.startsWith(u8, id_text, "-----BEGIN OPENSSH PRIVATE KEY-----\n"));

    // The base's host key is kept beside it, for a computer whose disk has no key of its own to make.
    var key_buf: sys.PathBuf = undefined;
    try testing.expect(exists(try sys.pathZ(&key_buf, "{s}/base/ssh_host_ed25519_key.pub", .{base_tmp.path()})));
    b.world.state.computers.len = 0;
    var old_buf: sys.PathBuf = undefined;
    try olderDisk(&b, try computerDir(&old_buf, b.tmp.path(), 10));
    try b.setUp(10, "old", .limited);
    var kh_buf: sys.PathBuf = undefined;
    const kh_text = try readAll(try sshFile(&kh_buf, b.tmp.path(), 10, "known_hosts"));
    defer testing.allocator.free(kh_text);
    try testing.expect(std.mem.startsWith(u8, kh_text, "ravine-10 ssh-ed25519 "));
    try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 9, "known_hosts")));
}

test "helper driver lifecycle, policy, secret, import, and adoption scenarios run concurrently" {
    const Cases = struct {
        // a host key beside the base that is not one line of an ssh-ed25519 key is not pinned
        fn case00() !void {
            const bads = [_][]const u8{
                "ssh-ed25519\n",
                "ssh-ed25519 " ++ test_host_key ++ "\nravine-9 ssh-ed25519 " ++ test_host_key ++ "\n",
                "ssh-ed25519 AA\x01AA\n",
                "",
                // Another type, with an ed25519 blob or its own.
                "ssh-rsa " ++ test_host_key ++ "\n",
                "ssh-rsa " ++ b64Of("\x00\x00\x00\x07ssh-rsa\x00\x00\x00\x03\x01\x00\x01") ++ "\n",
                // Cut short, not base64, or a blob that is not an ed25519 key.
                "ssh-ed25519 " ++ test_host_key[0..40] ++ "\n",
                "ssh-ed25519 " ++ test_host_key[0..67] ++ "!\n",
                "ssh-ed25519 " ++ b64Of("\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x21" ++ "ravine-test-host-key-0123456789ab") ++ "\n",
            };
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            var cdir_buf: sys.PathBuf = undefined;
            const cdir = try computerDir(&cdir_buf, b.tmp.path(), 7);
            for (bads, 0..) |bad, i| {
                if (i > 0) {
                    b.world.state.computers.len = 0;
                    try helper.removeTree(testing.allocator, cdir, 6);
                }
                try writeSidecars(&b, bad);
                try olderDisk(&b, cdir);
                try b.setUp(7, "main", .limited);
                var kh_buf: sys.PathBuf = undefined;
                try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 7, "known_hosts")));
                var id_buf: sys.PathBuf = undefined;
                try testing.expect(exists(try sshFile(&id_buf, b.tmp.path(), 7, "id_ed25519")));
            }
        }

        // on a Mac: a helper launched by the driver boots, a narrowing it fails ends gvproxy through the lifeline, and a restore launches the next generation
        fn case01() !void {
            if (!spawns_helpers) return;
            var b: Bench = undefined;
            // Its helper is a process that comes when it comes: no wait here is meant to run out.
            try b.make(.{ .start_timeout_ms = 60_000, .cmd_timeout_ms = 20_000 });
            defer b.deinit();
            // The helper program (`writeLaunched`), and what gvproxy's guard says as its line ends.
            try writeLaunched(&b, 1);
            try b.setUp(1, "main", .limited);
            b.computerRow(0).state = .starting;
            try b.world.secret(2, "gh", "ghp_launched", "api.github.com");
            try b.world.attach(2, 1);
            var args_buf: sys.PathBuf = undefined;
            const args_path = try b.tmp.sub(&args_buf, "args");
            var asked_buf: sys.PathBuf = undefined;
            const asked_path = try b.tmp.sub(&asked_buf, "asked");
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            const args = try readAll(args_path);
            defer testing.allocator.free(args);
            try testing.expect(std.mem.startsWith(u8, args, "run --computer 0000000000000001 --data "));
            try testing.expect(holds(args, "--generation 1"));
            try testing.expect(holds(args, "--lifeline 3"));
            try testing.expectEqual(@as(usize, 1), try timesIn(asked_path, "ghp_launched"));
            // The start asked again, as after a restart of the engine, finds its helper booted and keeps
            // its lifeline: gvproxy runs on.
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            var cut_buf: sys.PathBuf = undefined;
            const cut = try b.tmp.sub(&cut_buf, "cut");
            sys.sleepMs(20);
            try testing.expect(!exists(cut));
            // A narrowing the helper fails: gvproxy's lifeline is closed.
            try writeTestFile(b.tmp.path(), "refuses", "", 0o600);
            try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
            var wait: Wait = .upTo(hang_ms);
            while (!exists(cut) and wait.more()) {}
            try testing.expect(exists(cut));
            // A restore of the running computer: stopped, swapped, launched again under the next
            // generation, its secrets handed over again.
            try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .label = null, .trigger = .asked } }));
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(5), .label = null, .trigger = .before_restore } }));
            try sys.unlink(asked_path);
            b.computerRow(0).state = .restoring;
            try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .running, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = 2 } });
            const restore: EffectRow = .{ .id = @fromBackingInt(70), .op = @fromBackingInt(70), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = 2 } } };
            try testing.expectEqual(ok, try b.runRow(&restore));
            const l = try b.leaseOf(1);
            try testing.expectEqual(@as(u64, 2), l.generation);
            try testing.expect(l.run);
            try testing.expectEqual(@as(u64, 70), l.disk);
            try testing.expectEqual(@as(usize, 1), try timesIn(asked_path, "ghp_launched"));
            try testing.expectEqual(@as(?u32, 2), b.driver.watching(1));
            // Stopped: the second helper's lifeline closes with it, and nothing of it outlives the test.
            try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
            wait = .upTo(hang_ms);
            while (true) {
                const marks = try readAll(cut);
                defer testing.allocator.free(marks);
                if (std.mem.count(u8, marks, "cut") >= 2 or !wait.more()) break;
            }
            const marks = try readAll(cut);
            defer testing.allocator.free(marks);
            try testing.expectEqual(@as(usize, 2), std.mem.count(u8, marks, "cut"));
        }

        // pause, resume, a checkpoint by the running helper, a stop, a checkpoint of the stopped disk, a restore, a fork and a drop
        fn case02() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .open);
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .pause_computer = .{ .computer = cid(1) } }));
            try testing.expectEqual(ok, try b.run(.{ .resume_computer = .{ .computer = cid(1) } }));
            try testing.expectEqual(@as(usize, 1), f.asked(.pause));
            try testing.expectEqual(@as(usize, 1), f.asked(.@"resume"));
            // Running: the helper takes the checkpoint.
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(3), .label = null, .trigger = .asked } }));
            try testing.expectEqual(@as(u64, 3), f.checkpointed);
            f.checkpoint_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(failed, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .label = null, .trigger = .asked } }));
            // Stopped: its lock is free, and its lease lets no helper run.
            try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
            try testing.expect(!f.isUp());
            try testing.expect(!(try b.leaseOf(1)).run);
            try testing.expect(b.driver.watching(1) == null);
            // A paused computer's helper that is gone cannot be resumed.
            try testing.expectEqual(failed, try b.run(.{ .resume_computer = .{ .computer = cid(1) } }));
            // A stopped computer's checkpoint is taken of its disk here, once.
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } }));
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } }));
            var buf: sys.PathBuf = undefined;
            const dir = try computerDir(&buf, b.tmp.path(), 1);
            var idx_buf: sys.PathBuf = undefined;
            try testing.expect(exists(try sys.pathZ(&idx_buf, "{s}/ckpt-000000000007.idx", .{dir})));
            // The save a restore takes first, then the restore: the swap is marked by its effect.
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(8), .label = null, .trigger = .before_restore } }));
            try b.world.operation(50, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .before = .stopped, .save = .{ .checkpoint = @fromBackingInt(8), .taken = true }, .helper_gen = 2 } });
            const restore: EffectRow = .{ .id = @fromBackingInt(50), .op = @fromBackingInt(50), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .save = @fromBackingInt(8), .helper_gen = 2 } } };
            try testing.expectEqual(ok, try b.runRow(&restore));
            try testing.expectEqual(@as(u64, 50), (try b.leaseOf(1)).disk);
            try testing.expect(!(try b.leaseOf(1)).run);
            var base_buf: sys.PathBuf = undefined;
            try testing.expect(exists(try sys.pathZ(&base_buf, "{s}/base-000000000008.raw", .{dir})));
            // Asked again, the swap is not run twice.
            try testing.expectEqual(ok, try b.runRow(&restore));
            // A checkpoint it never took is unknown.
            try testing.expectEqual(Outcome{ .failed = .unknown_checkpoint }, try b.run(.{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(99), .save = @fromBackingInt(8), .helper_gen = 3 } }));
            // A fork of the stopped computer from its checkpoint: its own folder, disk and lease.
            try b.world.computer(2, "fork", .setting_up, .limited, 0);
            try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(2), .name = try api.ComputerName.init("fork") } }));
            var fork_buf: sys.PathBuf = undefined;
            const fork_dir = try computerDir(&fork_buf, b.tmp.path(), 2);
            var fork_disk: sys.PathBuf = undefined;
            try testing.expect(exists(try sys.pathZ(&fork_disk, "{s}/disk.raw", .{fork_dir})));
            var place_buf: sys.PathBuf = undefined;
            try testing.expect(!exists(try sys.pathZ(&place_buf, "{s}/journal.place", .{fork_dir})));
            try testing.expectEqual(@as(u64, 2), (try b.leaseOf(2)).computer);
            try testing.expectEqual(Outcome{ .failed = .unknown_checkpoint }, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(98), .fork = cid(3), .name = try api.ComputerName.init("other") } }));
            var ssh_buf: sys.PathBuf = undefined;
            const ssh_path = try sys.pathZ(&ssh_buf, "{s}/ssh/config", .{b.tmp.path()});
            {
                const text = try readAll(ssh_path);
                defer testing.allocator.free(text);
                try testing.expect(holds(text, "\nHost fork\n"));
            }
            // Dropped: its folder gone, its sockets, left by a helper that ended, and its SSH entry.
            const sockets: control.Sockets = .{ .data_dir = b.tmp.path(), .computer = 2 };
            var left_buf: [socket.path_len_max + 1]u8 = undefined;
            const left = try sockets.path(&left_buf, .ssh);
            sys.close(try socket.listen(left));
            try testing.expectEqual(ok, try b.run(.{ .drop_computer = .{ .computer = cid(2) } }));
            try testing.expect(!exists(fork_dir));
            try testing.expect(!exists(left));
            b.world.state.computers.orderedRemove(1);
            const text = try readAll(ssh_path);
            defer testing.allocator.free(text);
            try testing.expect(!holds(text, "\nHost fork\n"));
            // A fork that is made of a disk where a private key was cut: the computer's log says so. And nobody
            // followed the log of that disk, which the fork's first start has to know.
            try sys.writeFileAtomic(dir, "journal.place", "nobody\n");
            var disk_buf: sys.PathBuf = undefined;
            const disk = try sys.open(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir}), .write_existing);
            defer sys.close(disk);
            const image = storage.image;
            const cut = try testing.allocator.dupe(u8, &base_disk_template);
            defer testing.allocator.free(cut);
            const line = "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n";
            try image.makeFile(cut, 13, 30, image.root_block, "key.txt", "-----BEGIN RSA PRIVATE KEY-----\n" ++ line ++ line);
            try sys.pwriteAll(disk, cut, 0);
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(9), .label = null, .trigger = .asked } }));
            try b.world.computer(4, "cut", .setting_up, .open, 0);
            try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(9), .fork = cid(4), .name = try api.ComputerName.init("cut") } }));
            {
                const unfollowed = try readAll(try sys.pathZ(&place_buf, "{s}/journal.place", .{try computerDir(&fork_buf, b.tmp.path(), 4)}));
                defer testing.allocator.free(unfollowed);
                try testing.expectEqualStrings(storage.journal_place.forked_unfollowed, unfollowed);
            }
            // A disk the scrub refuses makes no fork, and the log says why.
            try sys.pwriteAll(disk, &@as([4096]u8, @splat('X')), 0);
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(10), .label = null, .trigger = .asked } }));
            try b.world.computer(5, "refused", .setting_up, .open, 0);
            try testing.expectEqual(failed, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(10), .fork = cid(5), .name = try api.ComputerName.init("refused") } }));
            var log_buf: sys.PathBuf = undefined;
            const said = try readAll(try sys.pathZ(&log_buf, "{s}/helper.log", .{dir}));
            defer testing.allocator.free(said);
            try testing.expect(holds(said, "fork 5 was not made: removing the logins: reading the filesystem's layout: NotExt4\n"));
            try testing.expect(holds(said, "fork 4: a private key with one end missing was in inode 13: "));
            try testing.expect(holds(text, "\nHost main\n"));
        }

        // a widening and a detach asked after it both hold in the lease and the helper, in either order, as in the row
        fn case03() !void {
            for ([_]bool{ true, false }) |widening_first| {
                var b: Bench = undefined;
                try b.make(.{});
                defer b.deinit();
                try b.setUp(1, "main", .limited);
                try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
                var f: Fake = undefined;
                try b.fake(&f, 1);
                defer f.stop();
                b.computerRow(0).state = .starting;
                try b.world.attach(9, 1);
                try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
                try testing.expect((try b.leaseOf(1)).attaches(9));
                // The read (2) is under way when the detach (3) is asked, which leaves the policy as it is.
                b.world.state.attachments.len = 0;
                const read: core.Effect = .{ .read_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("pypi.org") }, .epoch = 2 } };
                const detach: core.Effect = .{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = 3, .narrowing = true } };
                if (widening_first) {
                    try testing.expectEqual(ok, try b.run(read));
                    try testing.expectEqual(ok, try b.run(detach));
                } else {
                    try testing.expectEqual(ok, try b.run(detach));
                    try testing.expectEqual(ok, try b.run(read));
                }
                // The core takes the read in: the row reads the host, as the lease and the helper do.
                const l = try b.leaseOf(1);
                try testing.expect(!l.attaches(9));
                try testing.expectEqual(@as(u64, 2), l.policy.epoch);
                try testing.expect(l.policy.read_hosts.contains("pypi.org"));
                try testing.expectEqual(@as(u64, 2), f.policy.?.epoch);
                try testing.expect(f.policy.?.read_hosts.contains("pypi.org"));
                try testing.expectEqual(@as(u64, 9), f.detached.?.id);
            }
        }

        // a widening and a narrowing asked after it end without the widening in the lease and the helper, in either order
        fn case04() !void {
            for ([_]bool{ true, false }) |widening_first| {
                var b: Bench = undefined;
                try b.make(.{});
                defer b.deinit();
                try b.setUp(1, "main", .limited);
                var f: Fake = undefined;
                try b.fake(&f, 1);
                defer f.stop();
                b.computerRow(0).state = .starting;
                try b.computerRow(0).hosts.append(try api.Host.init("crates.io"));
                try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
                // The read (2) is under way when the revoke (3) is asked: the revoke's policy is built
                // from the hosts the computer has, without the host being read.
                const read: core.Effect = .{ .read_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("pypi.org") }, .epoch = 2 } };
                const revoke: core.Effect = .{ .revoke_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("crates.io") }, .epoch = 3, .narrowing = true } };
                b.computerRow(0).hosts.len = 0;
                if (widening_first) {
                    try testing.expectEqual(ok, try b.run(read));
                    try testing.expectEqual(ok, try b.run(revoke));
                } else {
                    try testing.expectEqual(ok, try b.run(revoke));
                    try testing.expectEqual(failed, try b.run(read));
                }
                // The core takes neither in (`ComputerMark.last_narrowing`); the lease and the helper agree.
                const l = try b.leaseOf(1);
                try testing.expectEqual(@as(u64, 3), l.policy.epoch);
                try testing.expect(!l.policy.read_hosts.contains("pypi.org"));
                try testing.expect(!l.policy.allows("crates.io"));
                try testing.expectEqual(@as(u64, 3), f.policy.?.epoch);
                try testing.expect(!f.policy.?.read_hosts.contains("pypi.org"));
            }
        }

        // a setup of a name a ravine laid a claim under gives the computer the claim's disk and token, the base's SSH key and no pinned host key
        fn case05() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try writeSidecars(&b, "ssh-ed25519 " ++ test_host_key ++ "\n");
            const kept: KeptDisk = .{};
            try kept.publish(&b);
            var claim = try kept.claim(&b, "web");
            defer claim.release(testing.allocator);

            // A computer of another name, set up while the claim waits, is the base's.
            try b.setUp(6, "main", .limited);
            var other_buf: sys.PathBuf = undefined;
            const other = try computerDir(&other_buf, b.tmp.path(), 6);
            try testing.expect(!claim.placedIn(other));
            var kh_buf: sys.PathBuf = undefined;
            try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 6, "known_hosts")));

            try b.setUp(7, "web", .limited);
            var dir_buf: sys.PathBuf = undefined;
            const dir = try computerDir(&dir_buf, b.tmp.path(), 7);
            // The disk is the recipe's, as large as the claim asked, and the token is the claim's own.
            var disk_buf: sys.PathBuf = undefined;
            const disk = try readAll(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir}));
            defer testing.allocator.free(disk);
            try testing.expectEqual(@as(usize, 1024 * 1024), disk.len);
            try testing.expectEqualStrings(KeptDisk.text, disk[0..KeptDisk.text.len]);
            try testing.expect(claim.placedIn(dir));
            // It signs in with the base's key, which the recipe's disk still lets in, and pins no host
            // key: it makes its own at its first boot, and the helper pins that one.
            var id_buf: sys.PathBuf = undefined;
            const id = try readAll(try sshFile(&id_buf, b.tmp.path(), 7, "id_ed25519"));
            defer testing.allocator.free(id);
            try testing.expectEqualStrings(test_identity, id);
            try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 7, "known_hosts")));
            // Its lease is a setup's, with its mode, and nothing of the claim is left to take.
            const l = try b.leaseOf(7);
            try testing.expectEqual(@as(u64, 7), l.computer);
            try testing.expect(!l.run);
            var claims_buf: sys.PathBuf = undefined;
            try testing.expect(!exists(try b.tmp.sub(&claims_buf, "recipes/claims/web")));
            try testing.expect(!exists(try b.tmp.sub(&claims_buf, "recipes/claims/.taken-0000000000000007")));

            // The same setup again, after a restart, is the same request: the disk, the token and the
            // absence of a pinned key stay, whether or not the maker still waits.
            const again: core.Effect = .{ .setup_computer = .{ .computer = cid(7), .name = try api.ComputerName.init("web"), .network_mode = .limited } };
            try testing.expectEqual(ok, try b.run(again));
            try testing.expect(claim.placedIn(dir));
            try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 7, "known_hosts")));
            const same = try readAll(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir}));
            defer testing.allocator.free(same);
            try testing.expectEqualSlices(u8, disk, same);
        }

        // imports of two computers run side by side: one under way never holds the other's back
        fn case06() !void {
            var b: Bench = undefined;
            try b.make(.{ .workers = 1, .import_workers = 2 });
            defer b.deinit();
            try b.setUp(1, "one", .open);
            try b.setUp(2, "two", .open);
            b.computerRow(0).state = .running;
            b.computerRow(1).state = .running;
            var src_buf: sys.PathBuf = undefined;
            const src = try importSource(&b, &src_buf);
            const one = rowOf(try importOn(1, src));
            const two = rowOf(try importOn(2, src));
            // An ssh whose sshd answers at once. The stage of computer 2's import, named by its effect
            // in the command, ends at once and leaves a mark; computer 1's says it started, then waits
            // for that mark until the driver ends its session.
            var script_buf: sys.PathBuf = undefined;
            const script = try b.tmp.sub(&script_buf, "paired-ssh");
            var text_buf: [1024]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf,
                \\#!/bin/sh
                \\for last; do :; done
                \\[ "$last" = "exit 0" ] && exit 0
                \\case $last in *"'{1x:0>16}'"*) : > {0s}/two-ran; cat >/dev/null; exit 255;; esac
                \\: > {0s}/one-started
                \\while [ ! -e {0s}/two-ran ]; do sleep 0.01; done
                \\: > {0s}/one-saw-two
                \\cat >/dev/null
                \\exit 255
                \\
            , .{ b.tmp.path(), @as(u64, @backingInt(two.id)) });
            try writeTestFile(b.tmp.path(), "paired-ssh", text, 0o700);
            var dir_buf: sys.PathBuf = undefined;
            b.driver.config.import_guest = .{ .ssh = .{ .ssh_path = script, .ravine = "/usr/local/bin/ravine", .dir = try computerDir(&dir_buf, b.tmp.path(), 1), .computer = 1, .user = "ravine" } };
            b.driver.config.import_excludes_home = .none;

            b.driver.driver().issue(&one, b.sink);
            var mark_buf: sys.PathBuf = undefined;
            const started = try b.tmp.sub(&mark_buf, "one-started");
            var wait: Wait = .upTo(hang_ms);
            while (!exists(started) and wait.more()) {}
            try testing.expect(exists(started));
            // Computer 1's import is under way when computer 2's is issued.
            b.driver.driver().issue(&two, b.sink);
            // Both end, and computer 1's saw computer 2's run while it was itself under way.
            var answered: [2]bool = .{ false, false };
            wait = .upTo(hang_ms);
            while (true) {
                while (b.sink.take()) |p| switch (p) {
                    .driver => |d| {
                        if (d.effect == one.id) answered[0] = true;
                        if (d.effect == two.id) answered[1] = true;
                    },
                    .observation, .said => {},
                };
                if ((answered[0] and answered[1]) or !wait.more()) break;
            }
            try testing.expect(answered[0] and answered[1]);
            var saw_buf: sys.PathBuf = undefined;
            try testing.expect(exists(try b.tmp.sub(&saw_buf, "one-saw-two")));
        }

        // on a Mac: a restore of a paused computer whose new helper does not pause stops it, and reports its exit before the result
        fn case07() !void {
            if (!spawns_helpers) return;
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            var script_buf: sys.PathBuf = undefined;
            const script = try b.tmp.sub(&script_buf, "ravine-helper");
            var text_buf: [512]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" > {s}/args\nexit 0\n", .{b.tmp.path()});
            try writeTestFile(b.tmp.path(), "ravine-helper", text, 0o700);
            b.driver.config.helper_bin = script;
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .starting;
            b.sink.setLive(&.{cid(1)});
            var args_buf: sys.PathBuf = undefined;
            const args_path = try b.tmp.sub(&args_buf, "args");
            var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = args_path, .needs_generation = true };
            try f.loop();
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .label = null, .trigger = .asked } }));
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(5), .label = null, .trigger = .before_restore } }));
            // The computer was paused; its next helper refuses to pause.
            f.pause_reply = .{ .err = .{ .code = .failed } };
            b.computerRow(0).state = .restoring;
            try b.world.operation(90, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .paused, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = 2 } });
            const restore: EffectRow = .{ .id = @fromBackingInt(90), .op = @fromBackingInt(90), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = 2 } } };
            b.seen = .{};
            try testing.expectEqual(ok, try b.runRow(&restore));
            // The exit of the helper the swap launched came first: the core lands the computer stopped,
            // never paused with a helper that runs.
            try testing.expectEqual(@as(?u32, 2), b.seen.exitOf(1));
            try testing.expectEqual(@as(usize, 1), f.asked(.pause));
            try testing.expect(!f.isUp());
            const l = try b.leaseOf(1);
            try testing.expect(!l.run);
            try testing.expectEqual(@as(u64, 90), l.disk);
            try testing.expect(b.driver.watching(1) == null);
        }

        // a narrowing whose lease is not written is applied by the running helper all the same, and asked again until its lease is
        fn case08() !void {
            if (!spawns_helpers) return;
            var b: Bench = undefined;
            var f: Fake = undefined;
            try launchdStarted(&b, &f);
            defer b.deinit();
            defer f.stop();
            try lockFolder(&b, 1, true);
            const unread: core.Effect = .{ .unread_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("api.anthropic.com") }, .epoch = 2, .narrowing = true } };
            try testing.expectEqual(failed, try b.run(unread));
            // The helper applies the narrowing, so a gvproxy it starts again takes it, not the lease's.
            try testing.expectEqual(@as(usize, 1), f.asked(.apply_policy));
            try testing.expectEqual(@as(u64, 2), f.policy.?.epoch);
            try testing.expectEqual(@as(u64, 1), (try b.leaseOf(1)).policy.epoch);
            // Nothing runs wider than asked: the helper and its gvproxy run on.
            try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 150));
            try testing.expect(f.isUp());
            try testing.expectEqual(@as(usize, 0), f.asked(.stop));
            try testing.expect(!b.driver.leaseStale(1));
            // Asked again once the folder takes writes: the lease holds it.
            try lockFolder(&b, 1, false);
            try testing.expectEqual(ok, try b.run(unread));
            try testing.expectEqual(@as(u64, 2), (try b.leaseOf(1)).policy.epoch);
        }

        // an import waits for sshd only up to its bound: past it the import goes on, ends failed, and the teardown ends the wait at once
        fn case09() !void {
            var b: Bench = undefined;
            try b.make(.{ .workers = 1 });
            defer b.deinit();
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .running;
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            var src_buf: sys.PathBuf = undefined;
            const src = try importSource(&b, &src_buf);
            var script_buf: sys.PathBuf = undefined;
            const script = try refusedSsh(&b, &script_buf);
            var dir_buf: sys.PathBuf = undefined;
            b.driver.config.import_guest = .{ .ssh = .{ .ssh_path = script, .ravine = "/usr/local/bin/ravine", .dir = try computerDir(&dir_buf, b.tmp.path(), 1), .computer = 1, .user = "ravine" } };
            b.driver.config.import_excludes_home = .none;

            // sshd never answers: the wait tries again on `import_ssh_retry_ms`, then ends by itself at its bound.
            const bound_ms: u32 = 1_000;
            b.driver.config.import_ssh_retry_ms = 50;
            b.driver.config.import_ssh_wait_ms = bound_ms;
            const row = rowOf(try importOf(src));
            const started = try sys.tryAwakeNs();
            b.driver.driver().issue(&row, b.sink);
            const result = try b.resultOf(&row);
            const took_ms = (try sys.tryAwakeNs() - started) / std.time.ns_per_ms;
            try testing.expectEqual(Outcome{ .failed = .failed }, result.outcome);
            // It waited its own bound out, not the one a driver told nothing waits.
            const untold: helper.Config = .{ .data_dir = "", .helper_bin = "", .base_disk_path = "" };
            try testing.expect(took_ms >= bound_ms);
            try testing.expect(took_ms < untold.import_ssh_wait_ms);
            // The wait tried, and the import's own session met the same refusal after it.
            try testing.expect(try countTries(&b) >= 2);

            // With a bound that would not end the test, the wait tries again and again, and letting the
            // driver go ends it between two tries: no result is answered, and the engine issues the
            // import again when it starts.
            b.driver.config.import_ssh_wait_ms = 2 * hang_ms;
            const again = rowOf(try importOf(src));
            b.driver.driver().issue(&again, b.sink);
            const seen = try countTries(&b);
            var wait: Wait = .upTo(hang_ms);
            while (try countTries(&b) < seen + 3 and wait.more()) {}
            try testing.expect(try countTries(&b) >= seen + 3);
            const before = try sys.tryAwakeNs();
            b.driver.driver().attach(null);
            const after = try sys.tryAwakeNs();
            try testing.expect(after - before < @as(u64, hang_ms) * std.time.ns_per_ms);
            try testing.expect(b.sink.take() == null);
            b.driver.driver().attach(b.sink);
        }

        // on a Mac: a launchd helper's job is written and bootstrapped through launchctl, and booted out once stopped
        fn case10() !void {
            if (!sys.is_darwin) return;
            var b: Bench = undefined;
            try b.make(.{ .launch_mode = .launchd });
            defer b.deinit();
            // launchctl: it records each call.
            var script_buf: sys.PathBuf = undefined;
            const script = try b.tmp.sub(&script_buf, "launchctl");
            var text_buf: [512]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" >> {s}/launchctl.log\nexit 0\n", .{b.tmp.path()});
            try writeTestFile(b.tmp.path(), "launchctl", text, 0o700);
            b.driver.config.launchctl_path = script;
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .starting;
            var log_buf: sys.PathBuf = undefined;
            const log_path = try b.tmp.sub(&log_buf, "launchctl.log");
            var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = log_path };
            try f.loop();
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            var buf: sys.PathBuf = undefined;
            const dir = try computerDir(&buf, b.tmp.path(), 1);
            var plist_buf: sys.PathBuf = undefined;
            const plist = try readAll(try sys.pathZ(&plist_buf, "{s}/helper.plist", .{dir}));
            defer testing.allocator.free(plist);
            var label_buf: [helper_daemon.launchd.label_len]u8 = undefined;
            var line_buf: [128]u8 = undefined;
            const label = helper_daemon.launchd.label(&label_buf, b.driver.folderTag().?, 1);
            try testing.expect(holds(plist, try std.fmt.bufPrint(&line_buf, "<string>{s}</string>", .{label})));
            try testing.expect(!holds(plist, "--lifeline"));
            const log = try readAll(log_path);
            defer testing.allocator.free(log);
            try testing.expect(holds(log, "bootstrap gui/"));
            // The start took the helper's lifeline before it was done.
            try testing.expectEqual(@as(usize, 1), f.asked(.lifeline));
            try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
            // A narrowing the helper fails: the engine closes the lifeline, so gvproxy's guard sees its
            // end (GvKill), and the helper is neither killed nor stopped.
            f.apply_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
            try testing.expectEqual(@as(usize, 1), f.linesEnded(1, hang_ms));
            try testing.expect(f.isUp());
            try testing.expectEqual(@as(usize, 0), f.asked(.stop));
            {
                const calls = try readAll(log_path);
                defer testing.allocator.free(calls);
                try testing.expect(!holds(calls, "kill"));
            }
            f.apply_reply = .ok;
            // Stopped: the job is unloaded once the lock is free.
            try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
            const after = try readAll(log_path);
            defer testing.allocator.free(after);
            try testing.expect(std.mem.count(u8, after, "bootout gui/") >= 2);
        }

        // a helper in a scope that outlived the engine is adopted by its lock and socket, and hands the monitor its lifeline
        fn case11() !void {
            var b: Bench = undefined;
            try b.make(.{ .launch_mode = .systemd_scope, .lifeline_retry_ms = 10, .runtime_dir = "/run/user/4242" });
            defer b.deinit();
            var run_buf: sys.PathBuf = undefined;
            var ctl_buf: sys.PathBuf = undefined;
            try fakeSystemd(&b, &run_buf, &ctl_buf);
            var f: Fake = undefined;
            // The engine starts again: it holds the computer as running, and no process or lifeline of
            // its helper.
            try adoptLaunchd(&b, &f);
            defer f.stop();
            try testing.expectEqual(@as(usize, 1), f.linesGiven(1, hang_ms));
            try testing.expectEqual(@as(?u32, 1), b.driver.watching(1));
            // The start asked again finds the helper booted: nothing is launched, and its scope is
            // left alone.
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            var log_buf: sys.PathBuf = undefined;
            try testing.expect(!exists(try b.tmp.sub(&log_buf, "run.log")));
            try testing.expect(!exists(try b.tmp.sub(&log_buf, "ctl.log")));
            try testing.expect(f.isUp());
            try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
            // A narrowing that fails ends gvproxy through the lifeline taken at adoption, as for a
            // helper this engine started.
            f.apply_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
            try testing.expectEqual(@as(usize, 1), f.linesEnded(1, hang_ms));
            try testing.expect(f.isUp());
            // Stopped by the engine that adopted it: its scope is stopped by its unit.
            f.apply_reply = .ok;
            try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
            const calls = try readAll(try b.tmp.sub(&log_buf, "ctl.log"));
            defer testing.allocator.free(calls);
            var line_buf: [128]u8 = undefined;
            var unit_buf: [helper_daemon.systemd.unit_len]u8 = undefined;
            try testing.expectEqualStrings(try std.fmt.bufPrint(&line_buf, "/run/user/4242 --user stop {s}\n", .{unitOf(&b, &unit_buf)}), calls);
        }

        // a fork gets its source's SSH key and no pinned host key: it makes its own at its first boot
        fn case12() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try writeSidecars(&b, "ssh-ed25519 " ++ test_host_key ++ "\n");
            try b.setUp(1, "main", .open);
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            try b.world.computer(2, "fork", .setting_up, .limited, 0);
            try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(2), .name = try api.ComputerName.init("fork") } }));
            var dir_buf: sys.PathBuf = undefined;
            const dir = try computerDir(&dir_buf, b.tmp.path(), 2);
            var ssh_buf: sys.PathBuf = undefined;
            try testing.expectEqual(@as(u32, 0o700), (try sys.stat(try sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}))).mode & 0o777);
            var id_buf: sys.PathBuf = undefined;
            const id_path = try sshFile(&id_buf, b.tmp.path(), 2, "id_ed25519");
            const id = try readAll(id_path);
            defer testing.allocator.free(id);
            try testing.expectEqualStrings(test_identity, id);
            try testing.expectEqual(@as(u32, 0o600), (try sys.stat(id_path)).mode & 0o777);
            var kh_buf: sys.PathBuf = undefined;
            try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 2, "known_hosts")));
        }

        // on a Mac: a launchd helper that gives no lifeline is not started: the engine could not end its gvproxy
        fn case13() !void {
            if (!sys.is_darwin) return;
            var b: Bench = undefined;
            try b.make(.{ .launch_mode = .launchd });
            defer b.deinit();
            var script_buf: sys.PathBuf = undefined;
            const script = try b.tmp.sub(&script_buf, "launchctl");
            var text_buf: [512]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" >> {s}/launchctl.log\nexit 0\n", .{b.tmp.path()});
            try writeTestFile(b.tmp.path(), "launchctl", text, 0o700);
            b.driver.config.launchctl_path = script;
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .starting;
            var log_buf: sys.PathBuf = undefined;
            const log_path = try b.tmp.sub(&log_buf, "launchctl.log");
            var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = log_path, .gives_lifeline = false };
            try f.loop();
            defer f.stop();
            try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            try testing.expect(f.asked(.lifeline) >= 1);
            try testing.expect(!f.isUp());
            const l = try b.leaseOf(1);
            try testing.expect(!l.run);
            try testing.expect(l.fence_effect != 0);
            try testing.expect(b.driver.watching(1) == null);
        }

        // a secret is attached, detached and deleted on every holder, and a holder that fails the wipe fails the delete
        fn case14() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "one", .open);
            try b.setUp(2, "two", .open);
            try b.setUp(3, "three", .open);
            try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
            var f1: Fake = undefined;
            try b.fake(&f1, 1);
            defer f1.stop();
            var f2: Fake = undefined;
            try b.fake(&f2, 2);
            defer f2.stop();
            // Attached to a running computer: leased and handed over at once.
            try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } }));
            try testing.expectEqualStrings("sk-ant-secret", f1.secret_value[0..f1.secret_len]);
            try testing.expectEqual(@as(u64, 2), f1.secret_epoch);
            try testing.expect((try b.leaseOf(1)).attaches(9));
            // Attached to a stopped one: leased, for its start.
            try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(3), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } }));
            try testing.expect((try b.leaseOf(3)).attaches(9));
            try testing.expectEqual(@as(usize, 0), f2.asked(.attach_secret));
            // A secret whose value the engine does not hold is never attached.
            try b.world.state.secrets.append(.{ .id = @fromBackingInt(10), .name = try api.SecretName.init("gone"), .hosts = .{} });
            try testing.expectEqual(failed, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(10), .computer = cid(1), .env_var = try api.EnvVar.init("GONE") }, .epoch = 3 } }));
            try testing.expect(!(try b.leaseOf(1)).attaches(10));
            // One whose value no frame can hold, kept by an engine that took it, was not sent: it is
            // refused, and leased to nothing.
            try b.world.secret(11, "latin", "caf\xe9-pass", "api.anthropic.com");
            const sent = f1.asked(.attach_secret);
            try testing.expectEqual(failed, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(11), .computer = cid(1), .env_var = try api.EnvVar.init("LATIN") }, .epoch = 3 } }));
            try testing.expectEqual(sent, f1.asked(.attach_secret));
            try testing.expect(!(try b.leaseOf(1)).attaches(11));
            // Detached: out of the lease, and the helper told with its epoch.
            try testing.expectEqual(ok, try b.run(.{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = 4 } }));
            try testing.expect(!(try b.leaseOf(1)).attaches(9));
            try testing.expectEqual(@as(u64, 4), f1.detached.?.epoch);
            // Deleted from every holder: the running ones wipe it, the stopped one's lease drops it.
            var holders: api.List(core.ids.ComputerId, core.limits.computers) = .{};
            for ([_]u64{ 1, 2, 3 }) |h| try holders.append(cid(h));
            try testing.expectEqual(ok, try b.run(.{ .delete_secret = .{ .secret = @fromBackingInt(9), .holders = holders } }));
            try testing.expectEqual(@as(u64, 9), f1.wiped);
            try testing.expectEqual(@as(u64, 9), f2.wiped);
            try testing.expect(!(try b.leaseOf(3)).attaches(9));
            // A running holder that fails the wipe has not confirmed it.
            f2.wipe_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(failed, try b.run(.{ .delete_secret = .{ .secret = @fromBackingInt(9), .holders = holders } }));
        }

        // an import has a thread of its own: a hung one holds no worker, is the same request when issued again, and letting the driver go kills its ssh and answers nothing
        fn case15() !void {
            var b: Bench = undefined;
            try b.make(.{ .workers = 1 });
            defer b.deinit();
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .running;
            var src_buf: sys.PathBuf = undefined;
            const src = try importSource(&b, &src_buf);
            // An ssh that never connects: it says its process and waits.
            var script_buf: sys.PathBuf = undefined;
            const script = try b.tmp.sub(&script_buf, "hung-ssh");
            var text_buf: [512]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho $$ > {s}/ssh.pid\nexec /bin/sleep 30\n", .{b.tmp.path()});
            try writeTestFile(b.tmp.path(), "hung-ssh", text, 0o700);
            var dir_buf: sys.PathBuf = undefined;
            b.driver.config.import_guest = .{ .ssh = .{ .ssh_path = script, .ravine = "/usr/local/bin/ravine", .dir = try computerDir(&dir_buf, b.tmp.path(), 1), .computer = 1, .user = "ravine" } };
            b.driver.config.import_excludes_home = .none;

            const row = rowOf(try importOf(src));
            b.driver.driver().issue(&row, b.sink);
            // The same effect issued again while it runs is the same request.
            b.driver.driver().issue(&row, b.sink);
            var pid_buf: sys.PathBuf = undefined;
            const pid_path = try b.tmp.sub(&pid_buf, "ssh.pid");
            var wait: Wait = .upTo(hang_ms);
            var pid: c.pid_t = 0;
            while (true) {
                if (readAll(pid_path)) |pid_text| {
                    defer testing.allocator.free(pid_text);
                    const trimmed = std.mem.trim(u8, pid_text, " \t\r\n");
                    if (trimmed.len > 0) {
                        if (std.fmt.parseInt(c.pid_t, trimmed, 10)) |parsed| {
                            pid = parsed;
                            break;
                        } else |_| {}
                    }
                } else |_| {}
                if (!wait.more()) break;
            }
            try testing.expect(pid > 0);
            // The only worker answers another effect meanwhile.
            try testing.expectEqual(ok, try b.run(.{ .open_link = .{ .link = @fromBackingInt(1), .computer = cid(1), .url = try api.Url.init("https://example.com/login") } }));

            const before = try sys.tryAwakeNs();
            b.driver.driver().attach(null);
            const after = try sys.tryAwakeNs();
            try testing.expect(after - before < 5 * std.time.ns_per_s);
            // Nothing was answered, and the ssh is gone: the engine issues the import again.
            try testing.expect(b.sink.take() == null);
            // Signal 0 asks only whether the process is there.
            try testing.expect(std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0);
            b.driver.driver().attach(b.sink);
        }

        // adopted v4 helper refuses widening v5-only calls without markStale, and fails closed with markStale without lease rollback on narrowing
        fn case16() !void {
            // (a) Widening v5-only calls (!narrowing) are refused cleanly without markStale, and (b1) a
            // narrowing .bad_command reply marks stale fail-closed WITHOUT rolling back the lease to prev.
            {
                var b: Bench = undefined;
                try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 10 });
                defer b.deinit();
                try b.setUp(1, "main", .limited);
                var dir_buf: sys.PathBuf = undefined;
                const dir = try computerDir(&dir_buf, b.tmp.path(), 1);

                var v4: lease_mod.Lease = .{ .computer = 1, .generation = 1, .run = true, .effect = 1 };
                v4.policy = .{ .epoch = 1, .mode = .limited };
                try v4.policy.hosts.add("initial.example");
                try v4.policy.hosts.add("revoke-me.example");
                try lease_mod.writeForVersion(dir, &v4, 4);

                var f: Fake = undefined;
                try b.fake(&f, 1);
                defer f.stop();

                b.computerRow(0).state = .running;
                b.computerRow(0).helper_gen = 1;
                try b.computerRow(0).hosts.append(try api.Host.init("initial.example"));
                try b.computerRow(0).hosts.append(try api.Host.init("revoke-me.example"));
                b.driver.driver().setView(b.world.view());

                try testing.expectEqual(@as(usize, 1), f.linesGiven(1, hang_ms));
                try testing.expect(!b.driver.leaseStale(1));
                try testing.expectEqual(@as(u16, 4), b.driver.watchedLeaseVersion(1));

                // (a1) Widening v5-only capability (!supportsPolicyVersion) refused cleanly without markStale.
                try testing.expectEqual(failed, try b.run(.{ .grant_service = .{
                    .change = .{ .computer = cid(1), .port = 11434, .name = try api.ServiceName.init("ollama") },
                    .epoch = 2,
                    .narrowing = false,
                } }));
                try testing.expect(!b.driver.leaseStale(1));
                try testing.expect(f.isUp());
                try testing.expectEqual(@as(usize, 0), f.asked(.stop));
                try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));

                // (a2) Widening .bad_command reply on adopted v4 helper is refused cleanly without markStale.
                f.apply_reply = .{ .err = .{ .code = .bad_command } };
                try testing.expectEqual(failed, try b.run(.{ .allow_host = .{
                    .change = .{ .computer = cid(1), .host = try api.Host.init("wider.example") },
                    .epoch = 3,
                    .narrowing = false,
                } }));
                try testing.expect(!b.driver.leaseStale(1));
                try testing.expect(f.isUp());
                try testing.expectEqual(@as(usize, 0), f.asked(.stop));
                try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
                try testing.expectEqual(@as(u64, 1), (try b.leaseOf(1)).policy.epoch);

                // (b1) Narrowing .bad_command reply MUST markStale (cutting lifeline & stopping v4 helper)
                // and MUST NOT roll back the narrowed lease to prev!
                try testing.expectEqual(failed, try b.run(.{ .revoke_host = .{
                    .change = .{ .computer = cid(1), .host = try api.Host.init("revoke-me.example") },
                    .epoch = 4,
                    .narrowing = true,
                } }));
                try testing.expect(b.driver.leaseStale(1));
                try testing.expect(f.linesEnded(1, hang_ms) >= 1);
                try testing.expect(stopsRunning(&f));
                const after_lease = try b.leaseOf(1);
                try testing.expectEqual(@as(u64, 4), after_lease.policy.epoch);
                try testing.expect(!after_lease.policy.allows("revoke-me.example"));
            }

            // (b2) Narrowing v5-only rule (!supportsPolicyVersion) on adopted v4 helper triggers markStale
            // fail-closed so the v4 helper is cut and stopped.
            {
                var b: Bench = undefined;
                try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 10 });
                defer b.deinit();
                try b.setUp(2, "rules-v4", .limited);
                var dir_buf: sys.PathBuf = undefined;
                const dir = try computerDir(&dir_buf, b.tmp.path(), 2);

                var v4: lease_mod.Lease = .{ .computer = 2, .generation = 1, .run = true, .effect = 1 };
                v4.policy = .{ .epoch = 1, .mode = .limited };
                try lease_mod.writeForVersion(dir, &v4, 4);

                var f: Fake = undefined;
                try b.fake(&f, 2);
                defer f.stop();

                b.computerRow(0).state = .running;
                b.computerRow(0).helper_gen = 1;
                b.driver.driver().setView(b.world.view());

                try testing.expectEqual(@as(usize, 1), f.linesGiven(1, hang_ms));
                try testing.expect(!b.driver.leaseStale(2));
                try testing.expectEqual(@as(u16, 4), b.driver.watchedLeaseVersion(2));

                const v5_deny: api.Rule = .{
                    .id = try api.RuleId.init("deny-svc"),
                    .action = .deny,
                    .host = .{},
                    .method = .{},
                    .path = .{},
                    .reason = .{},
                    .service = 11434,
                };
                try testing.expectEqual(failed, try b.run(.{ .change_rules = .{
                    .change = .{ .computer = cid(2), .edit = .{ .add = v5_deny } },
                    .epoch = 2,
                    .narrowing = true,
                } }));
                try testing.expect(b.driver.leaseStale(2));
                try testing.expect(f.linesEnded(1, hang_ms) >= 1);
                try testing.expect(stopsRunning(&f));
            }
        }

        // a helper adopted after a restart whose lease is behind a narrowing, or holds a secret detached, is stopped; one whose lease holds the row runs on
        fn case17() !void {
            const Case = enum { holds_the_row, behind_a_narrowing, holds_a_secret_detached };
            for ([_]Case{ .holds_the_row, .behind_a_narrowing, .holds_a_secret_detached }) |case| {
                var b: Bench = undefined;
                try b.make(.{});
                defer b.deinit();
                try b.setUp(1, "main", .limited);
                try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
                var f: Fake = undefined;
                try b.fake(&f, 1);
                defer f.stop();
                try b.world.state.computer_marks.append(core.ComputerMark.init(cid(1)));
                switch (case) {
                    .holds_the_row => {},
                    .behind_a_narrowing => b.world.state.computer_marks.items[0].last_narrowing = (try b.leaseOf(1)).policy.epoch + 1,
                    .holds_a_secret_detached => {
                        try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } }));
                        try testing.expect((try b.leaseOf(1)).attaches(9));
                    },
                }
                // The engine starts again, holding the computer as running.
                b.driver.driver().setView(null);
                b.computerRow(0).state = .running;
                b.computerRow(0).helper_gen = 1;
                b.driver.driver().setView(b.world.view());
                switch (case) {
                    .holds_the_row => {
                        sys.sleepMs(40);
                        try testing.expectEqual(@as(usize, 0), f.asked(.stop));
                        try testing.expect(f.isUp());
                    },
                    .behind_a_narrowing, .holds_a_secret_detached => try testing.expect(stopsRunning(&f)),
                }
            }
        }

        // a secret attached again lifts its detach from the computer's mark, by attach and by start alike
        fn case18() !void {
            const Way = enum { attach, start };
            for ([_]Way{ .attach, .start }) |way| {
                var b: Bench = undefined;
                try b.make(.{ .start_timeout_ms = if (way == .start) @as(u32, 20) else @as(u32, 3_000) });
                defer b.deinit();
                try b.setUp(1, "main", .limited);
                try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
                try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } }));
                // A detach that cannot be handed over, the driver let go, marks the lease.
                b.driver.driver().attach(null);
                try testing.expectEqual(failed, try b.run(.{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = 3, .narrowing = true } }));
                b.driver.driver().attach(b.sink);
                try testing.expect(b.driver.leaseStale(1));
                // The engine attaches the secret again: a lease that holds it is what is asked, so the
                // lease written for it lifts the mark rather than keep the computer stale for ever.
                try b.world.attach(9, 1);
                switch (way) {
                    .attach => try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 4 } })),
                    // A start writes the lease with every secret attached, before it launches anything:
                    // whether the launch works does not matter here.
                    .start => _ = try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }),
                }
                try testing.expect((try b.leaseOf(1)).attaches(9));
                try testing.expect(!b.driver.leaseStale(1));
            }
        }

        // a claim whose maker is gone gives a setup nothing: the computer of that name is the base's
        fn case19() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try writeSidecars(&b, "ssh-ed25519 " ++ test_host_key ++ "\n");
            const kept: KeptDisk = .{};
            try kept.publish(&b);
            {
                // No program starts meanwhile: a child of another case would hold the locks too, until
                // it runs its program.
                io.proc.fork_lock.lock();
                defer io.proc.fork_lock.unlock();
                var claim = try kept.claim(&b, "web");
                // The maker ends as a process does: its locks are let go, and what it laid stays.
                claim.s.close(claim.held);
                claim.turn.release();
            }

            try b.setUp(7, "web", .limited);
            var dir_buf: sys.PathBuf = undefined;
            const dir = try computerDir(&dir_buf, b.tmp.path(), 7);
            var disk_buf: sys.PathBuf = undefined;
            const disk = try readAll(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir}));
            defer testing.allocator.free(disk);
            var base_buf: sys.PathBuf = undefined;
            const base = try readAll(try b.tmp.sub(&base_buf, "base.raw"));
            defer testing.allocator.free(base);
            try testing.expectEqualSlices(u8, base, disk);
            var token_buf: sys.PathBuf = undefined;
            const token = try readAll(try sys.pathZ(&token_buf, "{s}/fork.token", .{dir}));
            defer testing.allocator.free(token);
            var stamp_buf: sys.PathBuf = undefined;
            const stamped = try readAll(try b.tmp.sub(&stamp_buf, "recipes/claims/web/fork.token"));
            defer testing.allocator.free(stamped);
            try testing.expect(!std.mem.eql(u8, std.mem.trimEnd(u8, token, "\n"), std.mem.trimEnd(u8, stamped, "\n")));
            var kh_buf: sys.PathBuf = undefined;
            try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 7, "known_hosts")));
            // The dead stamp is where it was, for the next maker to remove.
            var claims_buf: sys.PathBuf = undefined;
            try testing.expect(exists(try b.tmp.sub(&claims_buf, "recipes/claims/web/disk.raw")));
        }

        // a running v4 helper is adopted without markStale, takes compatible updates in v4, refuses v5-only capabilities without dying, and upgrades to v5 on stop and start
        fn case20() !void {
            var b: Bench = undefined;
            try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 10 });
            defer b.deinit();
            try b.setUp(1, "main", .limited);
            var dir_buf: sys.PathBuf = undefined;
            const dir = try computerDir(&dir_buf, b.tmp.path(), 1);

            // Write a real v4 lease on disk as an older engine would have left behind for a running helper.
            var v4: lease_mod.Lease = .{ .computer = 1, .generation = 1, .run = true, .effect = 1 };
            v4.policy = .{ .epoch = 1, .mode = .limited };
            try v4.policy.hosts.add("initial.example");
            try lease_mod.writeForVersion(dir, &v4, 4);
            try testing.expectEqual(@as(u16, 4), (try b.leaseOf(1)).lease_version);

            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();

            // Engine restarts and adopts the running computer: must NOT markStale or kill the helper.
            b.computerRow(0).state = .running;
            b.computerRow(0).helper_gen = 1;
            try b.computerRow(0).hosts.append(try api.Host.init("initial.example"));
            b.driver.driver().setView(b.world.view());

            try testing.expectEqual(@as(usize, 1), f.linesGiven(1, hang_ms));
            try testing.expect(!b.driver.leaseStale(1));
            try testing.expectEqual(@as(u16, 4), b.driver.watchedLeaseVersion(1));
            try testing.expect(f.isUp());
            try testing.expectEqual(@as(usize, 0), f.asked(.stop));
            try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));

            // Compatible policy update (allow_host) succeeds and keeps writing v4 leases for the running v4 helper.
            try testing.expectEqual(ok, try b.run(.{ .allow_host = .{
                .change = .{ .computer = cid(1), .host = try api.Host.init("added.example") },
                .epoch = 2,
                .narrowing = false,
            } }));
            try b.computerRow(0).hosts.append(try api.Host.init("added.example"));
            const updated = try b.leaseOf(1);
            try testing.expectEqual(@as(u16, 4), updated.lease_version);
            try testing.expect(updated.policy.allows("initial.example"));
            try testing.expect(updated.policy.allows("added.example"));
            try testing.expect(!b.driver.leaseStale(1));
            try testing.expect(f.isUp());
            try testing.expectEqual(@as(usize, 0), f.asked(.stop));

            // Unsupported v5 capability (grant_service) is refused cleanly without markStale, lifeline cut, or stopping the helper.
            try testing.expectEqual(failed, try b.run(.{ .grant_service = .{
                .change = .{ .computer = cid(1), .port = 11434, .name = try api.ServiceName.init("ollama") },
                .epoch = 3,
                .narrowing = false,
            } }));
            try testing.expect(!b.driver.leaseStale(1));
            try testing.expect(f.isUp());
            try testing.expectEqual(@as(usize, 0), f.asked(.stop));
            try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
            try testing.expectEqual(@as(u16, 4), (try b.leaseOf(1)).lease_version);

            // Unsupported v5 port forward / preview on the v4 helper is refused cleanly without killing the computer.
            try testing.expectEqual(failed, try b.run(.{ .open_port = .{
                .port = @fromBackingInt(10),
                .computer = cid(1),
                .kind = .forward,
                .guest_port = 8080,
                .host_port = 8080,
                .helper_gen = 1,
            } }));
            try testing.expect(!b.driver.leaseStale(1));
            try testing.expect(f.isUp());

            // A .bad_command reply from the adopted v4 helper on a widening policy update is also refused cleanly without cutting its lifeline or marking stale.
            f.apply_reply = .{ .err = .{ .code = .bad_command } };
            try testing.expectEqual(failed, try b.run(.{ .allow_host = .{
                .change = .{ .computer = cid(1), .host = try api.Host.init("wider.example") },
                .epoch = 4,
                .narrowing = false,
            } }));
            try testing.expect(!b.driver.leaseStale(1));
            try testing.expect(f.isUp());
            try testing.expectEqual(@as(usize, 0), f.asked(.stop));
            try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
            try testing.expectEqual(@as(u64, 2), (try b.leaseOf(1)).policy.epoch);

            // Once stopped and started again, the computer upgrades to the current v5 lease format.
            f.apply_reply = .ok;
            try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
            try testing.expectEqual(lease_mod.version, (try b.leaseOf(1)).lease_version);
            try testing.expectEqual(lease_mod.version, b.driver.watchedLeaseVersion(1));
        }

        // a policy reaches the lease and the running helper; a stopped computer's lease alone, read when it starts
        fn case21() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .limited);
            try b.setUp(2, "work", .limited);
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            b.computerRow(0).state = .starting;
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            // Allowed: in the lease and applied.
            try testing.expectEqual(ok, try b.run(.{ .allow_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("example.com") }, .epoch = 3 } }));
            try testing.expect((try b.leaseOf(1)).policy.allows("example.com"));
            try testing.expectEqual(@as(u64, 3), f.policy.?.epoch);
            try testing.expect(f.policy.?.allows("example.com"));
            // The engine's row holds the host from now on.
            try b.computerRow(0).hosts.append(try api.Host.init("example.com"));
            // Revoked: gone from both.
            try testing.expectEqual(ok, try b.run(.{ .revoke_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("example.com") }, .epoch = 4, .narrowing = true } }));
            try testing.expect(!(try b.leaseOf(1)).policy.allows("example.com"));
            try testing.expect(!f.policy.?.allows("example.com"));
            // A mode set.
            try testing.expectEqual(ok, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 5, .narrowing = true } }));
            try testing.expect(!(try b.leaseOf(1)).policy.allows("anything.example.com"));
            try testing.expectEqual(@as(u64, 5), f.policy.?.epoch);
            // A narrowing the helper does not apply fails; its lease holds it all the same.
            f.apply_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 6, .narrowing = true } }));
            try testing.expectEqual(@as(u64, 6), (try b.leaseOf(1)).policy.epoch);
            // A stopped computer: its lease alone.
            try testing.expectEqual(ok, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(2), .mode = .open }, .epoch = 2 } }));
            const l2 = try b.leaseOf(2);
            try testing.expect(l2.policy.allows("anything.example.com"));
            try testing.expectEqual(@as(u64, 2), l2.policy.epoch);
            // An older policy never takes the place of a newer one in a lease, and a widening a newer
            // policy passed is never told applied.
            try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(2), .mode = .closed }, .epoch = 1 } }));
            try testing.expect((try b.leaseOf(2)).policy.allows("anything.example.com"));
        }

        // a revoke the engine confirms while no helper runs is never undone by a start that took the policy before it
        fn case22() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .closed);
            const name = try api.ServiceName.init("ollama");
            // No helper runs: the lease alone holds the grant, which the next helper reads whole.
            try testing.expectEqual(ok, try b.run(.{ .grant_service = .{ .change = .{ .computer = cid(1), .port = 11434, .name = name }, .epoch = 2 } }));
            try testing.expectEqual(@as(u64, 2), (try b.leaseOf(1)).policy.services.byPort(11434).?.grant);
            // The revoke, with no helper running: in the lease at once, confirmed by the engine itself.
            try testing.expectEqual(ok, try b.run(.{ .revoke_service = .{ .change = .{ .computer = cid(1), .port = 11434 }, .epoch = 3, .narrowing = true } }));
            const revoked = try b.leaseOf(1);
            try testing.expectEqual(@as(u64, 3), revoked.policy.epoch);
            try testing.expect(revoked.policy.services.byPort(11434) == null);
            // A start that took the row's policy before the revoke, the grant in it, runs only now: the
            // helper it starts reads the newer policy, and the revoked grant never comes back.
            try b.computerRow(0).services.append(.{ .port = 11434, .name = name, .grant = 2 });
            b.computerRow(0).state = .starting;
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 2 } }));
            const started = try b.leaseOf(1);
            try testing.expect(started.run);
            try testing.expectEqual(@as(u64, 3), started.policy.epoch);
            try testing.expect(started.policy.services.byPort(11434) == null);
        }

        // a setup stopped once it took a claim finishes from it when issued again, and never falls back to the base
        fn case23() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            const kept: KeptDisk = .{};
            try kept.publish(&b);
            var claim = try kept.claim(&b, "web");
            const token = claim.stamped.token;
            // The engine stopped right after the stamp's folder took the computer's number, and the
            // maker, which lost its engine, is gone by the time the setup is issued again.
            var from_buf: sys.PathBuf = undefined;
            var to_buf: sys.PathBuf = undefined;
            try sys.rename(try b.tmp.sub(&from_buf, "recipes/claims/web"), try b.tmp.sub(&to_buf, "recipes/claims/.taken-0000000000000007"));
            claim.release(testing.allocator);

            try b.setUp(7, "web", .limited);
            var dir_buf: sys.PathBuf = undefined;
            const dir = try computerDir(&dir_buf, b.tmp.path(), 7);
            var disk_buf: sys.PathBuf = undefined;
            const disk = try readAll(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir}));
            defer testing.allocator.free(disk);
            try testing.expectEqualStrings(KeptDisk.text, disk[0..KeptDisk.text.len]);
            var token_buf: sys.PathBuf = undefined;
            const held = try readAll(try sys.pathZ(&token_buf, "{s}/fork.token", .{dir}));
            defer testing.allocator.free(held);
            try testing.expectEqualStrings(&token, held);
            try testing.expect(!exists(try b.tmp.sub(&to_buf, "recipes/claims/.taken-0000000000000007")));
        }

        // a mark on a computer's lease is lifted by any lease written past it, and goes with the computer
        fn case24() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .limited);
            try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
            // No helper runs: what is attached and allowed reaches the lease alone.
            try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } }));
            // A narrowing that cannot be handed to a worker marks the lease.
            b.driver.driver().setView(null);
            try testing.expectEqual(failed, try b.run(.{ .revoke_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("pypi.org") }, .epoch = 3, .narrowing = true } }));
            b.driver.driver().setView(b.world.view());
            try testing.expect(b.driver.leaseStale(1));
            // A widening written past it lifts it.
            try testing.expectEqual(ok, try b.run(.{ .allow_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("crates.io") }, .epoch = 4 } }));
            try testing.expect(!b.driver.leaseStale(1));
            // A detach that cannot be handed over, the driver let go, marks it; the deletion written
            // without the secret lifts it.
            b.driver.driver().attach(null);
            try testing.expectEqual(failed, try b.run(.{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = 5, .narrowing = true } }));
            b.driver.driver().attach(b.sink);
            try testing.expect(b.driver.leaseStale(1));
            var holders: @FieldType(core.effects.DeleteSecret, "holders") = .{};
            try holders.append(cid(1));
            try testing.expectEqual(ok, try b.run(.{ .delete_secret = .{ .secret = @fromBackingInt(9), .holders = holders } }));
            try testing.expect(!b.driver.leaseStale(1));
            // A mark goes with its computer when it is dropped.
            b.driver.driver().setView(null);
            try testing.expectEqual(failed, try b.run(.{ .revoke_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("pypi.org") }, .epoch = 6, .narrowing = true } }));
            b.driver.driver().setView(b.world.view());
            try testing.expectEqual(ok, try b.run(.{ .drop_computer = .{ .computer = cid(1) } }));
            try testing.expect(!b.driver.leaseStale(1));
        }

        // a restore whose swap committed before the engine stopped, its lease not yet written, is the same request
        fn case25() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .open);
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } }));
            try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(8), .label = null, .trigger = .before_restore } }));
            // The swap runs and commits; the engine stops before the lease takes the restore's effect.
            var buf: sys.PathBuf = undefined;
            const dir = try computerDir(&buf, b.tmp.path(), 1);
            try helper.markRestore(dir, 80, 8);
            {
                var posix = try storage.io.PosixStorageIo.init(dir);
                defer posix.deinit();
                const s = posix.storage();
                const chain = try storage.chain.Chain.load(s);
                var store = try storage.Store.init(testing.allocator, s, .{}, .{ .kept = chain.deltaIds() });
                defer store.deinit();
                try storage.restore.run(&store, 7, 8);
            }
            try testing.expectEqual(@as(u64, 0), (try b.leaseOf(1)).disk);
            // Issued again after the restart: the swap is not run twice, and the lease takes it.
            try b.world.operation(80, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .before = .stopped, .save = .{ .checkpoint = @fromBackingInt(8), .taken = true }, .helper_gen = 2 } });
            const restore: EffectRow = .{ .id = @fromBackingInt(80), .op = @fromBackingInt(80), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .save = @fromBackingInt(8), .helper_gen = 2 } } };
            try testing.expectEqual(ok, try b.runRow(&restore));
            try testing.expectEqual(@as(u64, 80), (try b.leaseOf(1)).disk);
            var mark_buf: sys.PathBuf = undefined;
            try testing.expect(!exists(try sys.pathZ(&mark_buf, "{s}/{s}", .{ dir, helper.restore_mark_name })));
            // Another restore that names the same save is not taken for this one's swap.
            try testing.expectEqual(Outcome{ .failed = .unknown_checkpoint }, try b.run(.{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(99), .save = @fromBackingInt(8), .helper_gen = 3 } }));
        }

        // an import's result carries what the Mac sent: done, a commit whose session was lost given up, and a source that does not read failed with nothing sent
        fn case26() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .running;
            var src_buf: sys.PathBuf = undefined;
            const src = try importSource(&b, &src_buf);
            var home_buf: sys.PathBuf = undefined;
            const home = try b.tmp.sub(&home_buf, "guest");
            try sys.mkdirPrivate(home);
            var bin_buf: sys.PathBuf = undefined;
            const bin = try localImportBin(&b, &bin_buf);
            b.driver.config.import_excludes_home = .none;

            // A commit whose session is lost after its script ran: the copy may be in place.
            b.driver.config.import_guest = .{ .local = .{ .home = home, .lost_after = .commit, .path_prefix = bin } };
            const lost = rowOf(try importOf(src));
            b.driver.driver().issue(&lost, b.sink);
            const given_up = try b.resultOf(&lost);
            try testing.expectEqual(Outcome.gave_up, given_up.outcome);
            try testing.expectEqual(@as(u32, 1), given_up.summary.?.files);
            try testing.expectEqual(@as(u32, 1), given_up.summary.?.skipped_env);

            // Issued again, as the engine does after a restart: the journal sends it to the commit,
            // which finds it done.
            b.driver.config.import_guest = .{ .local = .{ .home = home, .path_prefix = bin } };
            b.driver.driver().issue(&lost, b.sink);
            const done = try b.resultOf(&lost);
            try testing.expectEqual(ok, done.outcome);
            try testing.expectEqual(@as(u32, 1), done.summary.?.files);
            var landed_buf: sys.PathBuf = undefined;
            try testing.expect(exists(try sys.pathZ(&landed_buf, "{s}/app/notes.txt", .{home})));

            // A source that is not there: nothing was walked, nothing sent.
            var gone_buf: sys.PathBuf = undefined;
            const gone = rowOf(try importOf(try b.tmp.sub(&gone_buf, "nothing-here")));
            b.driver.driver().issue(&gone, b.sink);
            const unread = try b.resultOf(&gone);
            try testing.expectEqual(Outcome{ .failed = .source_unreadable }, unread.outcome);
            try testing.expect(unread.summary == null);
        }

        // an import the driver cannot take or place ends given up: an earlier issue of it may have placed it
        fn case27() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .running;
            var src_buf: sys.PathBuf = undefined;
            const src = try importSource(&b, &src_buf);
            var home_buf: sys.PathBuf = undefined;
            const home = try b.tmp.sub(&home_buf, "guest");
            try sys.mkdirPrivate(home);
            var bin_buf: sys.PathBuf = undefined;
            const bin = try localImportBin(&b, &bin_buf);
            b.driver.config.import_guest = .{ .local = .{ .home = home, .path_prefix = bin } };
            b.driver.config.import_excludes_home = .none;

            // Issued while the driver is let go: no import thread takes it.
            b.driver.driver().attach(null);
            const untaken = rowOf(try importOf(src));
            b.driver.driver().issue(&untaken, b.sink);
            try testing.expectEqual(Outcome.gave_up, (try b.resultOf(&untaken)).outcome);
            // Any other effect not taken failed: it placed nothing.
            const link = rowOf(.{ .open_link = .{ .link = @fromBackingInt(1), .computer = cid(1), .url = try api.Url.init("https://example.com/login") } });
            b.driver.driver().issue(&link, b.sink);
            try testing.expectEqual(failed, (try b.resultOf(&link)).outcome);

            // A computer whose folder the driver cannot name.
            const data_dir = b.driver.config.data_dir;
            defer b.driver.config.data_dir = data_dir;
            const long = try testing.allocator.alloc(u8, 2048);
            defer testing.allocator.free(long);
            @memset(long, 'd');
            long[0] = '/';
            b.driver.config.data_dir = long;
            b.driver.driver().attach(b.sink);
            const unnamed = rowOf(try importOf(src));
            b.driver.driver().issue(&unnamed, b.sink);
            try testing.expectEqual(Outcome.gave_up, (try b.resultOf(&unnamed)).outcome);
            b.driver.driver().attach(null);
            b.driver.config.data_dir = data_dir;
            b.driver.driver().attach(b.sink);
            // The contrast: the same import, with its folder, runs and ends done.
            const placed = rowOf(try importOf(src));
            b.driver.driver().issue(&placed, b.sink);
            try testing.expectEqual(ok, (try b.resultOf(&placed)).outcome);
        }

        // B2/B10/B20f: HelperDriver forwards env_var and fork_id and tracks paused_by_fault
        fn case28() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .starting;
            b.sink.setLive(&.{cid(1)});
            try b.world.secret(5, "anthropic", "sk-ant-test-value-1234", "api.anthropic.com");
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            var wait: Wait = .upTo(hang_ms);
            while (!f.pinged() and wait.more()) {}
            try testing.expect(f.pinged());

            try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{
                .change = .{ .computer = cid(1), .secret = @fromBackingInt(5), .env_var = try api.EnvVar.init("ANTHROPIC_API_KEY") },
                .epoch = 2,
            } }));
            try testing.expectEqualStrings("ANTHROPIC_API_KEY", f.secret_env_var[0..f.secret_env_var_len]);

            try b.world.computer(2, "fork", .setting_up, .limited, 0);
            try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(2), .name = try api.ComputerName.init("fork") } }));
            try testing.expectEqual(@as(u64, 7), f.fork_checkpoint);
            try testing.expectEqual(@as(u64, 2), f.fork_id);

            f.pauseForFault("no_space");
            try waitSeen(b.sink, &b.seen, isPaused);
            const p = b.seen.pausedOf(1) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(api.PauseCause.disk_full, p.cause);
        }

        // B20b: failing delete_secret or detach_secret narrowing on a live helper cuts its lifeline
        fn case29() !void {
            if (!spawns_helpers) return;
            var b: Bench = undefined;
            try b.make(.{ .launch_mode = .launchd });
            defer b.deinit();
            var script_buf: sys.PathBuf = undefined;
            const script = try b.tmp.sub(&script_buf, "launchctl");
            try writeTestFile(b.tmp.path(), "launchctl", "#!/bin/sh\nexit 0\n", 0o700);
            b.driver.config.launchctl_path = script;
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .starting;
            var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true };
            try f.loop();
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
            f.wipe_reply = .{ .err = .{ .code = .failed } };
            var holders: @FieldType(core.effects.DeleteSecret, "holders") = .{};
            try holders.append(cid(1));
            try testing.expectEqual(failed, try b.run(.{ .delete_secret = .{ .secret = @fromBackingInt(2), .holders = holders } }));
            try testing.expectEqual(@as(usize, 1), f.linesEnded(1, hang_ms));

            // Also verify detach_secret failure cuts the lifeline once a fresh lifeline is handed over.
            f.wipe_reply = .ok;
            f.detach_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(@as(usize, 2), f.linesGiven(2, hang_ms));
            try testing.expectEqual(failed, try b.run(.{ .detach_secret = .{ .change = .{ .computer = cid(1), .secret = @fromBackingInt(2) }, .epoch = 2 } }));
            try testing.expectEqual(@as(usize, 2), f.linesEnded(2, hang_ms));
        }

        // a helper the monitor reaches again is said to listen again, of its generation, and asked again of what it holds
        fn case30() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(4, "main", .open);
            b.computerRow(0).state = .starting;
            b.sink.setLive(&.{cid(4)});
            var f: Fake = undefined;
            try b.fake(&f, 4);
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(4), .helper_gen = 6, .policy_epoch = 1 } }));
            const Listening = struct {
                fn count(s: *const Seen) usize {
                    var n: usize = 0;
                    for (s.all()) |o| switch (o) {
                        .helper_listening => |l| {
                            if (@backingInt(l.computer) == 4 and l.helper_gen == 6) n += 1;
                        },
                        .link_requested, .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .listeners_seen, .computer_paused => {},
                    };
                    return n;
                }
                fn once(s: *const Seen) bool {
                    return count(s) >= 1;
                }
                fn twice(s: *const Seen) bool {
                    return count(s) >= 2;
                }
            };
            try waitSeen(b.sink, &b.seen, Listening.once);
            try testing.expectEqual(@as(usize, 1), Listening.count(&b.seen));
            // The driver says so once it connected; the fake serves the connection once it took it in,
            // which it shows by being asked again of what it holds.
            var wait: Wait = .upTo(hang_ms);
            while (f.asked(.ask_again) < 1 and wait.more()) {}
            try testing.expectEqual(@as(usize, 1), f.asked(.ask_again));
            // The helper runs on and drops the monitor's connection: the monitor comes back, and the
            // engine is told the helper listens again, so the answers it never confirmed go again.
            f.hangUp();
            try waitSeen(b.sink, &b.seen, Listening.twice);
            wait = .upTo(hang_ms);
            while (f.asked(.ask_again) < 2 and wait.more()) {}
            try testing.expectEqual(@as(usize, 2), f.asked(.ask_again));
            try testing.expect(b.seen.exitOf(4) == null);
        }

        // a helper adopted after a restart that refuses its lifeline while gvproxy starts again is asked again, and its line taken
        fn case31() !void {
            var b: Bench = undefined;
            try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 10 });
            defer b.deinit();
            var f: Fake = undefined;
            try b.setUp(1, "main", .limited);
            try b.fake(&f, 1);
            defer f.stop();
            f.mutex.lock();
            f.refuse_lifelines = 2;
            f.mutex.unlock();
            b.computerRow(0).state = .running;
            b.computerRow(0).helper_gen = 1;
            b.driver.driver().setView(b.world.view());
            try testing.expectEqual(@as(usize, 1), f.linesGiven(1, hang_ms));
            try testing.expect(f.asked(.lifeline) >= 3);
            try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
        }

        // after a narrowing ended its lifeline, the fresh line of the restarted gvproxy is taken, and the next narrowing ends it
        fn case32() !void {
            var b: Bench = undefined;
            try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 10 });
            defer b.deinit();
            var f: Fake = undefined;
            try adoptLaunchd(&b, &f);
            defer f.stop();
            try testing.expectEqual(@as(usize, 1), f.linesGiven(1, hang_ms));
            f.apply_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
            try testing.expectEqual(@as(usize, 1), f.linesEnded(1, hang_ms));
            // gvproxy started again on a fresh line: the monitor takes it.
            try testing.expectEqual(@as(usize, 2), f.linesGiven(2, hang_ms));
            try testing.expectEqual(@as(usize, 1), f.linesEnded(2, 50));
            // The next narrowing that fails ends that one too, and the helper runs on.
            try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 3, .narrowing = true } }));
            try testing.expectEqual(@as(usize, 2), f.linesEnded(2, hang_ms));
            try testing.expect(f.isUp());
            try testing.expectEqual(@as(usize, 0), f.asked(.stop));
        }

        // a narrowing that reaches neither its lease nor the running helper stops the helper, whose gvproxy runs on that lease no more
        fn case33() !void {
            if (!spawns_helpers) return;
            var b: Bench = undefined;
            var f: Fake = undefined;
            try launchdStarted(&b, &f);
            defer b.deinit();
            defer f.stop();
            try lockFolder(&b, 1, true);
            f.apply_reply = .{ .err = .{ .code = .failed } };
            const unread: core.Effect = .{ .unread_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("api.anthropic.com") }, .epoch = 2, .narrowing = true } };
            try testing.expectEqual(failed, try b.run(unread));
            try testing.expect(f.linesEnded(1, hang_ms) >= 1);
            try testing.expect(stopsRunning(&f));
            try testing.expect(b.driver.leaseStale(1));
            // Asked again once the folder takes writes: the lease holds it, and the mark is lifted.
            try lockFolder(&b, 1, false);
            try testing.expectEqual(ok, try b.run(unread));
            try testing.expectEqual(@as(u64, 2), (try b.leaseOf(1)).policy.epoch);
            try testing.expect(!b.driver.leaseStale(1));
        }

        // a setup gives the computer the base's SSH key, and one whose disk an earlier Ravine made has the base's host key pinned, private to the user
        fn case34() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try writeSidecars(&b, "ssh-ed25519 " ++ test_host_key ++ " root@ravine-base\n");
            var dir_buf: sys.PathBuf = undefined;
            const dir = try computerDir(&dir_buf, b.tmp.path(), 7);
            try olderDisk(&b, dir);
            try b.setUp(7, "main", .limited);
            var ssh_buf: sys.PathBuf = undefined;
            try testing.expectEqual(@as(u32, 0o700), (try sys.stat(try sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}))).mode & 0o777);
            var id_buf: sys.PathBuf = undefined;
            const id_path = try sshFile(&id_buf, b.tmp.path(), 7, "id_ed25519");
            const id = try readAll(id_path);
            defer testing.allocator.free(id);
            try testing.expectEqualStrings(test_identity, id);
            try testing.expectEqual(@as(u32, 0o600), (try sys.stat(id_path)).mode & 0o777);
            var kh_buf: sys.PathBuf = undefined;
            const kh_path = try sshFile(&kh_buf, b.tmp.path(), 7, "known_hosts");
            const kh = try readAll(kh_path);
            defer testing.allocator.free(kh);
            // Named by the alias the managed entry gives as HostKeyAlias, the comment left out.
            try testing.expectEqualStrings("ravine-7 ssh-ed25519 " ++ test_host_key ++ "\n", kh);
            try testing.expectEqual(@as(u32, 0o600), (try sys.stat(kh_path)).mode & 0o777);
            // A known_hosts already there is the user's: a setup again leaves it.
            try writeTestFile(try sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}), "known_hosts", "ravine-7 ssh-ed25519 KEPT\n", 0o600);
            try testing.expectEqual(ok, try b.run(.{ .setup_computer = .{ .computer = cid(7), .name = try api.ComputerName.init("main"), .network_mode = .limited } }));
            const again = try readAll(kh_path);
            defer testing.allocator.free(again);
            try testing.expectEqualStrings("ravine-7 ssh-ed25519 KEPT\n", again);
        }

        // letting the driver go stops a start that waits for its helper, and answers nothing after
        fn case35() !void {
            if (!spawns_helpers) return;
            var b: Bench = undefined;
            try b.make(.{ .start_timeout_ms = 2 * hang_ms, .helper_bin = "/usr/bin/true" });
            defer b.deinit();
            try b.setUp(1, "main", .open);
            b.computerRow(0).state = .starting;
            const row = rowOf(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } });
            b.driver.driver().issue(&row, b.sink);
            // The same effect issued again while it waits is the same request.
            b.driver.driver().issue(&row, b.sink);
            // The start is under way once its lease lets the generation run.
            var wait: Wait = .upTo(hang_ms);
            while (leasedRun(b.tmp.path(), 1) == null and wait.more()) {}
            try testing.expectEqual(@as(?u64, 1), leasedRun(b.tmp.path(), 1));
            const before = try sys.tryAwakeNs();
            b.driver.driver().attach(null);
            const after = try sys.tryAwakeNs();
            try testing.expect(after - before < @as(u64, hang_ms) * std.time.ns_per_ms);
            // Nothing was answered: the engine issues the start again when it starts.
            try testing.expect(b.sink.take() == null);
            // Attached again, the driver takes effects again.
            b.driver.driver().attach(b.sink);
        }

        // a fork of a running source is made by its helper, from the checkpoint asked, in the fork's own folder
        fn case36() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .open);
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            try b.world.computer(2, "fork", .setting_up, .limited, 0);
            try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(2), .name = try api.ComputerName.init("fork") } }));
            var buf: sys.PathBuf = undefined;
            const fork_dir = try computerDir(&buf, b.tmp.path(), 2);
            try testing.expectEqual(@as(u64, 7), f.fork_checkpoint);
            try testing.expectEqualStrings(fork_dir, f.fork_dir[0..f.fork_dir_len]);
            try testing.expectEqual(@as(u32, 0o700), (try sys.stat(fork_dir)).mode & 0o777);
            // Its lease holds the mode of its own row, never its source's.
            const lease = try b.leaseOf(2);
            try testing.expectEqual(@as(u64, 2), lease.computer);
            try testing.expectEqual(lease_mod.Mode.limited, lease.policy.mode);
            // A fork the state holds no row of gets a lease that reaches nothing.
            try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(4), .name = try api.ComputerName.init("rowless") } }));
            try testing.expectEqual(lease_mod.Mode.closed, (try b.leaseOf(4)).policy.mode);
            var ssh_buf: sys.PathBuf = undefined;
            const text = try readAll(try sys.pathZ(&ssh_buf, "{s}/ssh/config", .{b.tmp.path()}));
            defer testing.allocator.free(text);
            try testing.expect(holds(text, "\nHost fork\n"));
            // A fork the helper does not make fails, and no lease is written for it.
            f.fork_reply = .{ .err = .{ .code = .failed } };
            try b.world.computer(3, "other", .setting_up, .limited, 0);
            try testing.expectEqual(failed, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(3), .name = try api.ComputerName.init("other") } }));
            try testing.expectError(error.NotFound, b.leaseOf(3));
            try testing.expectEqual(@as(usize, 3), f.asked(.fork));
        }

        // a setup makes the computer's private folder, its disk from the base, its lease and its SSH entry
        fn case37() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(7, "main", .limited);
            var buf: sys.PathBuf = undefined;
            const dir = try computerDir(&buf, b.tmp.path(), 7);
            try testing.expectEqual(@as(u32, 0o700), (try sys.stat(dir)).mode & 0o777);
            var h_buf: sys.PathBuf = undefined;
            try testing.expectEqual(@as(u32, 0o700), (try sys.stat(try b.tmp.sub(&h_buf, "h"))).mode & 0o777);
            // The disk is the base's, byte for byte.
            var disk_buf: sys.PathBuf = undefined;
            const disk = try readAll(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir}));
            defer testing.allocator.free(disk);
            var base_buf: sys.PathBuf = undefined;
            const base = try readAll(try b.tmp.sub(&base_buf, "base.raw"));
            defer testing.allocator.free(base);
            try testing.expectEqualSlices(u8, base, disk);
            // The lease names the computer, lets no helper run yet, and holds its mode.
            const l = try b.leaseOf(7);
            try testing.expectEqual(@as(u64, 7), l.computer);
            try testing.expect(!l.run);
            switch (l.policy.mode) {
                .limited => {},
                .closed, .open => return error.TestUnexpectedResult,
            }
            // The managed SSH entries hold the computer, through `ravine proxy`.
            var ssh_buf: sys.PathBuf = undefined;
            const text = try readAll(try sys.pathZ(&ssh_buf, "{s}/ssh/config", .{b.tmp.path()}));
            defer testing.allocator.free(text);
            try testing.expect(holds(text, "\nHost main\n"));
            try testing.expect(holds(text, "proxy 7 --data"));
            // The same setup again, after a restart, is the same request: done, and nothing changes.
            try testing.expectEqual(ok, try b.run(.{ .setup_computer = .{ .computer = cid(7), .name = try api.ComputerName.init("main"), .network_mode = .limited } }));
        }

        // a service granted reaches the lease and the running helper with its grant's id, and a revoke takes it out of both
        fn case38() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .closed);
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            b.computerRow(0).state = .starting;
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            const name = try api.ServiceName.init("ollama");
            try testing.expectEqual(ok, try b.run(.{ .grant_service = .{ .change = .{ .computer = cid(1), .port = 11434, .name = name }, .epoch = 2 } }));
            const granted = try b.leaseOf(1);
            try testing.expectEqual(@as(u64, 2), granted.policy.services.byPort(11434).?.grant);
            try testing.expectEqualStrings("ollama", granted.policy.services.byPort(11434).?.name());
            try testing.expectEqual(@as(u64, 2), f.policy.?.services.byPort(11434).?.grant);
            // The engine's row holds the grant from now on, under its id.
            try b.computerRow(0).services.append(.{ .port = 11434, .name = name, .grant = 2 });
            try testing.expectEqual(ok, try b.run(.{ .revoke_service = .{ .change = .{ .computer = cid(1), .port = 11434 }, .epoch = 3, .narrowing = true } }));
            try testing.expect((try b.leaseOf(1)).policy.services.byPort(11434) == null);
            try testing.expect(f.policy.?.services.byPort(11434) == null);
            try testing.expectEqual(@as(u64, 3), f.policy.?.epoch);
        }

        // a narrowing that cannot be handed to a worker cuts gvproxy at once and stops the helper
        fn case39() !void {
            if (!spawns_helpers) return;
            var b: Bench = undefined;
            var f: Fake = undefined;
            try launchdStarted(&b, &f);
            defer b.deinit();
            defer f.stop();
            // With no view of the engine's state, the narrowing's snapshot cannot be made.
            b.driver.driver().setView(null);
            defer b.driver.driver().setView(b.world.view());
            try testing.expectEqual(failed, try b.run(.{ .revoke_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("pypi.org") }, .epoch = 2, .narrowing = true } }));
            try testing.expect(f.linesEnded(1, hang_ms) >= 1);
            try testing.expect(stopsRunning(&f));
        }

        // a widening the running helper does not apply leaves the lease as it was, and one a newer policy passed fails
        fn case40() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .limited);
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            b.computerRow(0).state = .starting;
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            const host = try api.Host.init("api.anthropic.com");
            // Refused by the helper: a gvproxy started again from the lease would read the host all the
            // same, were it written first.
            f.apply_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(failed, try b.run(.{ .read_host = .{ .change = .{ .computer = cid(1), .host = host }, .epoch = 2 } }));
            const kept = try b.leaseOf(1);
            try testing.expectEqual(@as(u64, 1), kept.policy.epoch);
            try testing.expect(!kept.policy.read_hosts.contains("api.anthropic.com"));
            // Applied: the lease holds it once the helper does.
            f.apply_reply = .ok;
            try testing.expectEqual(ok, try b.run(.{ .read_host = .{ .change = .{ .computer = cid(1), .host = host }, .epoch = 3 } }));
            const read = try b.leaseOf(1);
            try testing.expectEqual(@as(u64, 3), read.policy.epoch);
            try testing.expect(read.policy.read_hosts.contains("api.anthropic.com"));
            try testing.expect(f.policy.?.read_hosts.contains("api.anthropic.com"));
            // A widening older than the policy the lease holds: a newer one, a narrowing among them,
            // was applied after it was asked, so it is not told applied.
            try testing.expectEqual(failed, try b.run(.{ .allow_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("pypi.org") }, .epoch = 2 } }));
            try testing.expect(!(try b.leaseOf(1)).policy.allows("pypi.org"));
        }

        // what a running helper says unasked reaches the sink, and its exit once its lock is free
        fn case41() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(4, "main", .open);
            b.computerRow(0).state = .starting;
            b.sink.setLive(&.{cid(4)});
            var f: Fake = undefined;
            try b.fake(&f, 4);
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(4), .helper_gen = 6, .policy_epoch = 1 } }));
            // The monitor's connection comes, with `ping`.
            var wait: Wait = .upTo(hang_ms);
            while (!f.pinged() and wait.more()) {}
            try testing.expect(f.pinged());
            try f.emit(.{ .link_requested = .{ .url = "https://auth.example.com/login?state=x" } });
            try f.emit(.{ .port_finished = .{ .port_id = 12 } });
            try f.emit(.{ .listeners = .{ .ports = "5173 3000/loopback" } });
            try waitSeen(b.sink, &b.seen, struct {
                fn both(s: *const Seen) bool {
                    var link = false;
                    var port = false;
                    for (s.all()) |o| switch (o) {
                        .link_requested => |l| link = link or (@backingInt(l.computer) == 4 and l.helper_gen == 6 and std.mem.eql(u8, l.url.slice(), "https://auth.example.com/login?state=x")),
                        .port_finished => |p| port = port or @backingInt(p.port) == 12,
                        .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => {},
                    };
                    return link and port and s.listenersOf(4) != null;
                }
            }.both);
            try testing.expect(b.seen.exitOf(4) == null);
            // The helper ends on its own: its exit, of its generation.
            f.goDown();
            try waitSeen(b.sink, &b.seen, struct {
                fn exited(s: *const Seen) bool {
                    return s.exitOf(4) != null;
                }
            }.exited);
            try testing.expectEqual(@as(?u32, 6), b.seen.exitOf(4));
            try testing.expect(b.driver.watching(4) == null);
        }

        // a narrowing that fails while the engine holds no lifeline takes the fresh one and ends it at once
        fn case42() !void {
            var b: Bench = undefined;
            // The monitor waits long between asks: the cut alone takes the line.
            try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 60_000 });
            defer b.deinit();
            var f: Fake = undefined;
            try b.setUp(1, "main", .limited);
            try b.fake(&f, 1);
            defer f.stop();
            // Refused while gvproxy starts again: the monitor's one ask gets nothing.
            f.mutex.lock();
            f.refuse_lifelines = 1;
            f.mutex.unlock();
            b.computerRow(0).state = .running;
            b.computerRow(0).helper_gen = 1;
            b.driver.driver().setView(b.world.view());
            var wait: Wait = .upTo(hang_ms);
            while (f.asked(.lifeline) < 1 and wait.more()) {}
            try testing.expectEqual(@as(usize, 0), f.linesGiven(1, 0));
            f.apply_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
            // The cut took the line and ended it; the monitor may take the next fresh one since.
            try testing.expect(f.linesGiven(1, 0) >= 1);
            try testing.expect(f.linesEnded(1, hang_ms) >= 1);
        }

        // a computer the engine holds as running whose helper ended while no engine ran is seen gone
        fn case43() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(5, "main", .open);
            b.computerRow(0).state = .running;
            b.computerRow(0).helper_gen = 3;
            b.sink.setLive(&.{cid(5)});
            // The engine starts again and hands the driver its view: the lock is free.
            b.driver.driver().setView(b.world.view());
            try waitSeen(b.sink, &b.seen, struct {
                fn exited(s: *const Seen) bool {
                    return s.exitOf(5) != null;
                }
            }.exited);
            try testing.expectEqual(@as(?u32, 3), b.seen.exitOf(5));
        }

        // a start leases the generation and its policy, finds its helper booted, and hands it every secret attached
        fn case44() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(3, "main", .limited);
            try b.computerRow(0).hosts.append(try api.Host.init("example.com"));
            b.computerRow(0).state = .starting;
            try b.world.secret(5, "gh", "ghp_value", "api.github.com");
            try b.world.attach(5, 3);
            var f: Fake = undefined;
            try b.fake(&f, 3);
            defer f.stop();
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(3), .helper_gen = 4, .policy_epoch = 2 } }));
            const l = try b.leaseOf(3);
            try testing.expectEqual(@as(u64, 4), l.generation);
            try testing.expect(l.run);
            try testing.expectEqual(@as(u64, 2), l.policy.epoch);
            try testing.expect(l.policy.allows("example.com"));
            try testing.expect(!l.policy.allows("other.example.com"));
            try testing.expect(l.attaches(5));
            // The secret reached the helper with its name and placeholder, before the start was done.
            try testing.expectEqual(@as(u64, 5), f.secret_id);
            try testing.expectEqualStrings("ghp_value", f.secret_value[0..f.secret_len]);
            try testing.expectEqualStrings("gh", f.secret_name[0..f.secret_name_len]);
            try testing.expectEqualStrings("ravine-secret-0000000000000005", f.secret_placeholder[0..f.secret_placeholder_len]);
            try testing.expectEqual(@as(?u32, 4), b.driver.watching(3));
        }

        // a start whose helper cannot be launched is given up, its lease fenced, and fails since the lock is free
        fn case45() !void {
            var b: Bench = undefined;
            try b.make(.{ .start_timeout_ms = 60, .helper_bin = "/nonexistent/ravine-helper" });
            defer b.deinit();
            try b.setUp(2, "main", .open);
            try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(2), .helper_gen = 1, .policy_epoch = 1 } }));
            const l = try b.leaseOf(2);
            try testing.expect(!l.run);
            try testing.expect(l.fence_effect != 0);
            try testing.expect(b.driver.watching(2) == null);
        }

        // HelperDriver.includesEntries returns true after ssh.include.installRavine and sshInfo uses ravine.conf fallback when present
        fn case46() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            var user_buf: sys.PathBuf = undefined;
            const user = try b.tmp.sub(&user_buf, "user-ssh-config");
            b.driver.config.user_ssh_config = user;
            const d = b.driver.driver();
            const info_fn = d.ssh_info_fn orelse return error.TestUnexpectedResult;

            // Install unified ravine.conf Include line via ssh.include.installRavine.
            try testing.expect(try ssh.include.installRavine(testing.allocator, user, b.tmp.path()));

            // includesEntries / sshInfo must recognize ravine.conf as installed.
            var info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
            try testing.expect(info.config_installed);
            try testing.expectEqualStrings("ssh main", info.ssh_command.slice());

            // After uninstalling from user SSH config while ravine.conf remains on disk, config_installed is
            // false and the fallback ssh -F command points at ravine.conf.
            try testing.expect(try ssh.include.uninstallRavine(testing.allocator, user, b.tmp.path()));
            info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
            try testing.expect(!info.config_installed);
            var ravine_buf: sys.PathBuf = undefined;
            const ravine_conf = try sys.pathZ(&ravine_buf, "{s}/ssh/ravine.conf", .{b.tmp.path()});
            var want_buf: [512]u8 = undefined;
            try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "ssh -F \"{s}\" main", .{ravine_conf}), info.ssh_command.slice());
        }

        // a newer unknown lease version (v99) on disk is never silently corrupted or overwritten
        fn case47() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(2, "future", .limited);
            var dir_buf: sys.PathBuf = undefined;
            const dir = try computerDir(&dir_buf, b.tmp.path(), 2);

            // Craft a valid-CRC v99 lease file on disk.
            var raw_lease: lease_mod.Lease = .{ .computer = 2, .generation = 1, .run = true, .effect = 1 };
            raw_lease.policy = .{ .epoch = 1, .mode = .limited };
            var enc: [lease_mod.encoded_max]u8 = undefined;
            const raw = enc[0..lease_mod.encode(&raw_lease, &enc).len];
            std.mem.writeInt(u16, raw[8..10], 99, .little);
            std.mem.writeInt(u32, raw[raw.len - 4 ..][0..4], std.hash.Crc32.hash(raw[0 .. raw.len - 4]), .little);
            try writeTestFile(dir, lease_mod.file_name, raw, 0o600);

            // Adoption does not mark stale or overwrite it.
            b.computerRow(0).state = .running;
            b.computerRow(0).helper_gen = 1;
            b.driver.driver().setView(b.world.view());
            try testing.expect(!b.driver.leaseStale(2));

            // Policy updates and start fail cleanly without touching the v99 lease bytes.
            try testing.expectEqual(failed, try b.run(.{ .allow_host = .{
                .change = .{ .computer = cid(2), .host = try api.Host.init("a.example") },
                .epoch = 2,
                .narrowing = false,
            } }));
            try testing.expectEqual(failed, try b.run(.{ .start_computer = .{
                .computer = cid(2),
                .helper_gen = 2,
                .policy_epoch = 2,
            } }));

            var path_buf: sys.PathBuf = undefined;
            const after = try readAll(try sys.pathZ(&path_buf, "{s}/{s}", .{ dir, lease_mod.file_name }));
            defer testing.allocator.free(after);
            try testing.expectEqualSlices(u8, raw, after);
            try testing.expectError(error.VersionNewer, lease_mod.decode(after));
        }

        // an answer no helper is there to take is given up, never failed: its line stays answered and is sent again
        fn case48() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "one", .open);
            const answer: core.Effect = .{ .answer_ask = .{ .computer = cid(1), .fingerprint = @splat(1), .line = 1, .action = .deny, .version = 1 } };
            // No helper listens: whether an earlier one wrote the answer is not known.
            try testing.expectEqual(Outcome.gave_up, try b.run(answer));
            var f1: Fake = undefined;
            try b.fake(&f1, 1);
            defer f1.stop();
            try testing.expectEqual(ok, try b.run(answer));
        }

        // a port opens with its sign-in's link, a port taken is port_busy, a port closes, and a link opens in the browser
        fn case49() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            try b.setUp(1, "main", .open);
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            const link = "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcb&state=s";
            const open_link: core.effects.OpenLink = .{ .link = @fromBackingInt(1), .computer = cid(1), .url = try api.Url.init(link) };
            const port: core.effects.OpenPort = .{ .port = @fromBackingInt(6), .computer = cid(1), .guest_port = 5000, .host_port = 5000, .kind = .oneshot_callback, .helper_gen = 1 };
            try b.world.operation(60, .{ .bind_callback = .{ .link = open_link, .port = port, .requested_awake_ns = 0, .port_finished = false, .helper_gen = 1 } });
            const bind: EffectRow = .{ .id = @fromBackingInt(60), .op = @fromBackingInt(60), .effect = .{ .open_port = port } };
            try testing.expectEqual(ok, try b.runRow(&bind));
            try testing.expectEqual(@as(u64, 6), f.port);
            try testing.expectEqualStrings(link, f.port_url[0..f.port_url_len]);
            // Refused: another program holds the port.
            f.open_port_reply = .{ .err = .{ .code = .refused } };
            const again: EffectRow = .{ .id = @fromBackingInt(61), .op = @fromBackingInt(60), .effect = .{ .open_port = port } };
            try testing.expectEqual(Outcome{ .failed = .port_busy }, try b.runRow(&again));
            // A forward and a preview name the ports and the generation the engine gave; the helper's
            // refusal is the only failure, anything else gave up.
            f.open_port_reply = .ok;
            try testing.expectEqual(ok, try b.run(.{ .open_port = .{ .port = @fromBackingInt(7), .computer = cid(1), .guest_port = 8080, .host_port = 49152, .kind = .forward, .helper_gen = 3 } }));
            try testing.expectEqual(@as(u64, 7), f.port);
            try testing.expectEqual(.{ @as(u16, 8080), @as(u16, 49152), @as(u64, 3) }, f.forward);
            b.computerRow(0).state = .running;
            b.computerRow(0).helper_gen = 3;
            b.driver.driver().setView(b.world.view());
            try testing.expectEqual(ok, try b.run(.{ .open_port = .{ .port = @fromBackingInt(8), .computer = cid(1), .guest_port = 0, .host_port = 49153, .kind = .preview, .helper_gen = 3 } }));
            try testing.expectEqual(.{ @as(u16, 0), @as(u16, 49153), @as(u64, 3) }, f.forward);
            f.open_port_reply = .{ .err = .{ .code = .failed } };
            try testing.expectEqual(Outcome.gave_up, try b.run(.{ .open_port = .{ .port = @fromBackingInt(9), .computer = cid(1), .guest_port = 8081, .host_port = 49154, .kind = .forward, .helper_gen = 3 } }));
            f.open_port_reply = .ok;
            // Closed.
            try b.world.operation(62, .{ .close_port = .{ .port = @fromBackingInt(6), .computer = cid(1), .port_finished = false, .helper_gen = 1, .must = false } });
            const close: EffectRow = .{ .id = @fromBackingInt(62), .op = @fromBackingInt(62), .effect = .{ .close_port = .{ .port = @fromBackingInt(6) } } };
            try testing.expectEqual(ok, try b.runRow(&close));
            try testing.expectEqual(@as(usize, 1), f.asked(.close_port));
            // The link opens with `open -- <link>`, the link one argument; a link not to open never does.
            try testing.expectEqual(ok, try b.run(.{ .open_link = open_link }));
            try testing.expectEqual(@as(usize, 1), b.opened.calls);
            try testing.expectEqualStrings(signin.opener.open_path, b.opened.path[0..b.opened.path_len]);
            try testing.expectEqualStrings("--", b.opened.args[0][0..b.opened.lens[0]]);
            try testing.expectEqualStrings(link, b.opened.args[1][0..b.opened.lens[1]]);
            try testing.expectEqual(failed, try b.run(.{ .open_link = .{ .link = @fromBackingInt(2), .computer = cid(1), .url = try api.Url.init("http://127.0.0.1/steal") } }));
            try testing.expectEqual(@as(usize, 1), b.opened.calls);
        }

        // a setup whose base disk does not read fails, and leaves no disk
        fn case50() !void {
            var b: Bench = undefined;
            try b.make(.{ .base_disk_path = "/nonexistent/base.raw" });
            defer b.deinit();
            try b.world.computer(1, "main", .setting_up, .open, 0);
            try testing.expectEqual(failed, try b.run(.{ .setup_computer = .{ .computer = cid(1), .name = try api.ComputerName.init("main"), .network_mode = .open } }));
            var buf: sys.PathBuf = undefined;
            const dir = try computerDir(&buf, b.tmp.path(), 1);
            var disk_buf: sys.PathBuf = undefined;
            try testing.expect(!exists(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir})));
        }

        // with no view or no sink, an effect that needs one fails at once
        fn case51() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            b.driver.driver().setView(null);
            try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
            b.driver.driver().attach(null);
            const row = rowOf(.{ .pause_computer = .{ .computer = cid(1) } });
            b.driver.driver().issue(&row, b.sink);
            try testing.expectEqual(failed, b.sink.take().?.driver.outcome);
            b.driver.driver().attach(b.sink);
        }

        // a computer's SSH: its alias, its user, and a command that names Ravine's entries until the user's settings include them first
        fn case52() !void {
            var b: Bench = undefined;
            try b.make(.{});
            defer b.deinit();
            // The user's settings are a file of the test, never the Mac's own `~/.ssh/config`.
            var user_buf: sys.PathBuf = undefined;
            const user = try b.tmp.sub(&user_buf, "user-ssh-config");
            b.driver.config.user_ssh_config = user;
            const d = b.driver.driver();
            try testing.expect(d.supports_diff);
            const info_fn = d.ssh_info_fn orelse return error.TestUnexpectedResult;
            var entries_buf: sys.PathBuf = undefined;
            const entries = try sys.pathZ(&entries_buf, "{s}/ssh/config", .{b.tmp.path()});
            var want_buf: [512]u8 = undefined;

            // No settings file: not installed.
            var info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings("main", info.ssh_alias.slice());
            try testing.expectEqualStrings("ravine", info.user.slice());
            try testing.expect(!info.config_installed);
            try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "ssh -F \"{s}/ssh/ravine.conf\" main", .{b.tmp.path()}), info.ssh_command.slice());
            // Without the file that includes them, the entries themselves are named.
            var ravine_buf: sys.PathBuf = undefined;
            try sys.unlink(try b.tmp.sub(&ravine_buf, "ssh/ravine.conf"));
            info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "ssh -F \"{s}\" main", .{entries}), info.ssh_command.slice());

            // Included, but after a host: it does not apply to every host.
            var text_buf: [1024]u8 = undefined;
            try writeUserConfig(user, try std.fmt.bufPrint(&text_buf, "Host other\n  User x\nInclude \"{s}\"\n", .{entries}));
            info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
            try testing.expect(!info.config_installed);

            // Included first: `ssh main` reaches it.
            try writeUserConfig(user, try std.fmt.bufPrint(&text_buf, "# mine\nInclude \"{s}\"\nHost other\n", .{entries}));
            info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
            try testing.expect(info.config_installed);
            try testing.expectEqualStrings("ssh main", info.ssh_command.slice());

            // The alias alone, read from the name.
            const alias_fn = d.ssh_alias_fn orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings("main", (alias_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult).slice());
            try testing.expect(alias_fn(d.ctx, cid(7), "has space") == null);
            // A name ssh cannot take as a host has no entry.
            try testing.expect(info_fn(d.ctx, cid(7), "has space") == null);
            try testing.expect(info_fn(d.ctx, cid(7), "-oProxyCommand=x") == null);
        }

        // setup with auto_prepare_base_image reports offline status when unreachable
        fn case53() !void {
            var base_tmp = try Tmp.make();
            defer base_tmp.remove();
            var base_disk_buf: sys.PathBuf = undefined;
            const base_disk = try sys.pathZ(&base_disk_buf, "{s}/base/disk.raw", .{base_tmp.path()});

            var b: Bench = undefined;
            try b.make(.{
                .base_disk_path = base_disk,
                .kernel_path = "/fake/Image",
                .auto_prepare_base_image = true,
                .base_image_spec = base_image.ImageSpec{
                    .primary_url = "http://127.0.0.1:1/ubuntu.img",
                    .mirror_url = null,
                    .expected_bytes = 943_232_000,
                    .allow_http_loopback = true,
                },
            });
            defer b.deinit();

            try b.world.computer(4, "offline", .setting_up, .open, 0);
            try testing.expectEqual(failed, try b.run(.{ .setup_computer = .{ .computer = cid(4), .name = try api.ComputerName.init("offline"), .network_mode = .open } }));
            try testing.expect(!exists(base_disk));

            var status_buf: sys.PathBuf = undefined;
            const status_text = try readAll(try sys.pathZ(&status_buf, "{s}/base/status.json", .{base_tmp.path()}));
            defer testing.allocator.free(status_text);
            try testing.expect(holds(status_text, "\"state\":\"offline\""));
            try testing.expect(holds(status_text, "943 MB"));
        }

        // an effect whose result can be taken is no longer under way: issued again right then, it is answered again
        fn case54() !void {
            var b: Bench = undefined;
            try b.make(.{ .workers = 1 });
            defer b.deinit();
            try b.setUp(1, "main", .open);
            var f: Fake = undefined;
            try b.fake(&f, 1);
            defer f.stop();
            const row = rowOf(.{ .pause_computer = .{ .computer = cid(1) } });
            {
                // The helper holds its answer back until the driver's lock is taken here, so the
                // worker has the result in hand and cannot take the lock.
                f.mutex.lock();
                b.driver.driver().issue(&row, b.sink);
                while (true) {
                    b.driver.mutex.lock();
                    if (b.driver.queue.len == 0) break;
                    b.driver.mutex.unlock();
                    sleepUs(250);
                }
                defer b.driver.mutex.unlock();
                f.mutex.unlock();
                for (0..200) |_| {
                    while (b.sink.take()) |p| switch (p) {
                        // The engine may issue the effect again as soon as it took this.
                        .driver => for (b.driver.busy) |held| try testing.expect(held != row.id),
                        .said, .observation => {},
                    };
                    sleepUs(500);
                }
            }
            try testing.expectEqual(ok, try b.runRow(&row));
        }
    };

    const Case = struct {
        name: []const u8,
        func: *const fn () anyerror!void,
    };
    const cases = [_]Case{
        .{ .name = "an import waits for sshd only up to its bound: past it the import goes on, ends failed, and the teardown ends the wait at once", .func = Cases.case09 },
        .{ .name = "a host key beside the base that is not one line of an ssh-ed25519 key is not pinned", .func = Cases.case00 },
        .{ .name = "on a Mac: a helper launched by the driver boots, a narrowing it fails ends gvproxy through the lifeline, and a restore launches the next generation", .func = Cases.case01 },
        .{ .name = "pause, resume, a checkpoint by the running helper, a stop, a checkpoint of the stopped disk, a restore, a fork and a drop", .func = Cases.case02 },
        .{ .name = "a widening and a detach asked after it both hold in the lease and the helper, in either order, as in the row", .func = Cases.case03 },
        .{ .name = "a widening and a narrowing asked after it end without the widening in the lease and the helper, in either order", .func = Cases.case04 },
        .{ .name = "a setup of a name a ravine laid a claim under gives the computer the claim's disk and token, the base's SSH key and no pinned host key", .func = Cases.case05 },
        .{ .name = "imports of two computers run side by side: one under way never holds the other's back", .func = Cases.case06 },
        .{ .name = "on a Mac: a restore of a paused computer whose new helper does not pause stops it, and reports its exit before the result", .func = Cases.case07 },
        .{ .name = "a narrowing whose lease is not written is applied by the running helper all the same, and asked again until its lease is", .func = Cases.case08 },
        .{ .name = "on a Mac: a launchd helper's job is written and bootstrapped through launchctl, and booted out once stopped", .func = Cases.case10 },
        .{ .name = "a helper in a scope that outlived the engine is adopted by its lock and socket, and hands the monitor its lifeline", .func = Cases.case11 },
        .{ .name = "a fork gets its source's SSH key and no pinned host key: it makes its own at its first boot", .func = Cases.case12 },
        .{ .name = "on a Mac: a launchd helper that gives no lifeline is not started: the engine could not end its gvproxy", .func = Cases.case13 },
        .{ .name = "a secret is attached, detached and deleted on every holder, and a holder that fails the wipe fails the delete", .func = Cases.case14 },
        .{ .name = "an import has a thread of its own: a hung one holds no worker, is the same request when issued again, and letting the driver go kills its ssh and answers nothing", .func = Cases.case15 },
        .{ .name = "adopted v4 helper refuses widening v5-only calls without markStale, and fails closed with markStale without lease rollback on narrowing", .func = Cases.case16 },
        .{ .name = "a helper adopted after a restart whose lease is behind a narrowing, or holds a secret detached, is stopped; one whose lease holds the row runs on", .func = Cases.case17 },
        .{ .name = "a secret attached again lifts its detach from the computer's mark, by attach and by start alike", .func = Cases.case18 },
        .{ .name = "a claim whose maker is gone gives a setup nothing: the computer of that name is the base's", .func = Cases.case19 },
        .{ .name = "a running v4 helper is adopted without markStale, takes compatible updates in v4, refuses v5-only capabilities without dying, and upgrades to v5 on stop and start", .func = Cases.case20 },
        .{ .name = "a policy reaches the lease and the running helper; a stopped computer's lease alone, read when it starts", .func = Cases.case21 },
        .{ .name = "a revoke the engine confirms while no helper runs is never undone by a start that took the policy before it", .func = Cases.case22 },
        .{ .name = "a setup stopped once it took a claim finishes from it when issued again, and never falls back to the base", .func = Cases.case23 },
        .{ .name = "a mark on a computer's lease is lifted by any lease written past it, and goes with the computer", .func = Cases.case24 },
        .{ .name = "a restore whose swap committed before the engine stopped, its lease not yet written, is the same request", .func = Cases.case25 },
        .{ .name = "an import's result carries what the Mac sent: done, a commit whose session was lost given up, and a source that does not read failed with nothing sent", .func = Cases.case26 },
        .{ .name = "an import the driver cannot take or place ends given up: an earlier issue of it may have placed it", .func = Cases.case27 },
        .{ .name = "B2/B10/B20f: HelperDriver forwards env_var and fork_id and tracks paused_by_fault", .func = Cases.case28 },
        .{ .name = "B20b: failing delete_secret or detach_secret narrowing on a live helper cuts its lifeline", .func = Cases.case29 },
        .{ .name = "a helper the monitor reaches again is said to listen again, of its generation, and asked again of what it holds", .func = Cases.case30 },
        .{ .name = "a helper adopted after a restart that refuses its lifeline while gvproxy starts again is asked again, and its line taken", .func = Cases.case31 },
        .{ .name = "after a narrowing ended its lifeline, the fresh line of the restarted gvproxy is taken, and the next narrowing ends it", .func = Cases.case32 },
        .{ .name = "a narrowing that reaches neither its lease nor the running helper stops the helper, whose gvproxy runs on that lease no more", .func = Cases.case33 },
        .{ .name = "a setup gives the computer the base's SSH key and pins the base's host key, private to the user", .func = Cases.case34 },
        .{ .name = "letting the driver go stops a start that waits for its helper, and answers nothing after", .func = Cases.case35 },
        .{ .name = "a fork of a running source is made by its helper, from the checkpoint asked, in the fork's own folder", .func = Cases.case36 },
        .{ .name = "a setup makes the computer's private folder, its disk from the base, its lease and its SSH entry", .func = Cases.case37 },
        .{ .name = "a service granted reaches the lease and the running helper with its grant's id, and a revoke takes it out of both", .func = Cases.case38 },
        .{ .name = "a narrowing that cannot be handed to a worker cuts gvproxy at once and stops the helper", .func = Cases.case39 },
        .{ .name = "a widening the running helper does not apply leaves the lease as it was, and one a newer policy passed fails", .func = Cases.case40 },
        .{ .name = "what a running helper says unasked reaches the sink, and its exit once its lock is free", .func = Cases.case41 },
        .{ .name = "a narrowing that fails while the engine holds no lifeline takes the fresh one and ends it at once", .func = Cases.case42 },
        .{ .name = "a computer the engine holds as running whose helper ended while no engine ran is seen gone", .func = Cases.case43 },
        .{ .name = "a start leases the generation and its policy, finds its helper booted, and hands it every secret attached", .func = Cases.case44 },
        .{ .name = "a start whose helper cannot be launched is given up, its lease fenced, and fails since the lock is free", .func = Cases.case45 },
        .{ .name = "HelperDriver.includesEntries returns true after ssh.include.installRavine and sshInfo uses ravine.conf fallback when present", .func = Cases.case46 },
        .{ .name = "a newer unknown lease version (v99) on disk is never silently corrupted or overwritten", .func = Cases.case47 },
        .{ .name = "an answer no helper is there to take is given up, never failed: its line stays answered and is sent again", .func = Cases.case48 },
        .{ .name = "a port opens with its sign-in's link, a port taken is port_busy, a port closes, and a link opens in the browser", .func = Cases.case49 },
        .{ .name = "a setup whose base disk does not read fails, and leaves no disk", .func = Cases.case50 },
        .{ .name = "with no view or no sink, an effect that needs one fails at once", .func = Cases.case51 },
        .{ .name = "a computer's SSH: its alias, its user, and a command that names Ravine's entries until the user's settings include them first", .func = Cases.case52 },
        .{ .name = "setup with auto_prepare_base_image reports offline status when unreachable", .func = Cases.case53 },
        .{ .name = "an effect whose result can be taken is no longer under way: issued again right then, it is answered again", .func = Cases.case54 },
    };

    try fixture.eachCase(16, cases.len, @as([]const Case, &cases), struct {
        fn run(all: []const Case, _: std.mem.Allocator, at: usize) anyerror!void {
            all[at].func() catch |err| {
                std.debug.print("{s}:\n", .{all[at].name});
                return err;
            };
        }
    }.run);
}

/// A helper that is a process of its own, as one that outlived the engine that started it: it
/// holds the computer's lock, listens on its socket, says it is booted, hands over one lifeline,
/// and says `ok` to everything else, `stop` too, which it never does.
const Stubborn = struct {
    pid: c.pid_t,

    const script =
        \\import fcntl, os, select, signal, socket, sys
        \\lock, path, status, ok = sys.argv[1:5]
        \\signal.signal(signal.SIGTERM, signal.SIG_IGN)
        \\held = open(lock, "a")
        \\fcntl.flock(held, fcntl.LOCK_EX)
        \\s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        \\s.bind(path + ".new")
        \\s.listen(64)
        \\os.rename(path + ".new", path)
        \\conns = {}
        \\while True:
        \\    ready, _, _ = select.select([s] + list(conns), [], [])
        \\    for r in ready:
        \\        if r is s:
        \\            conns[s.accept()[0]] = b""
        \\            continue
        \\        try:
        \\            got = r.recv(65536)
        \\        except OSError:
        \\            got = b""
        \\        lines = (conns[r] + got).split(b"\n")
        \\        conns[r] = lines.pop()
        \\        try:
        \\            for line in lines:
        \\                r.sendall((status if b'"status"' in line else ok).encode())
        \\        except OSError:
        \\            got = b""
        \\        if not got:
        \\            del conns[r]
        \\            r.close()
        \\
    ;

    fn start(data: []const u8, id: u64) !Stubborn {
        var dir_buf: sys.PathBuf = undefined;
        var lock_buf: sys.PathBuf = undefined;
        const lock = try sys.pathZ(&lock_buf, "{s}/{s}", .{ try computerDir(&dir_buf, data, id), lock_mod.file_name });
        var sock_buf: [socket.path_len_max + 1]u8 = undefined;
        const path = try control.socketPath(&sock_buf, data, id);
        var status_buf: [512:0]u8 = undefined;
        const status = try control_json.writeLine(status_buf[0..511], control.Reply{ .status = .{ .generation = 1, .phase = .booted, .policy_epoch = 1 } });
        status_buf[status.len] = 0;
        var ok_buf: [64:0]u8 = undefined;
        const yes = try control_json.writeLine(ok_buf[0..63], @as(control.Reply, .ok));
        ok_buf[yes.len] = 0;
        const argv = [_:null]?[*:0]const u8{ "python3", "-I", "-c", script, lock.ptr, path.ptr, &status_buf, &ok_buf };
        const pid = try helper_daemon.spawn.spawn(.{ .path = "/usr/bin/python3", .argv = &argv, .env = &helper_daemon.spawn.clean_env });
        const s: Stubborn = .{ .pid = pid };
        errdefer s.end();
        for (0..10_000) |_| {
            if (exists(path)) return s;
            sleepUs(1_000);
        }
        return error.HelperDidNotStart;
    }

    /// How it ended, waiting up to ten seconds for it; null when it still runs.
    fn ended(s: Stubborn) !?helper_daemon.spawn.Exit {
        for (0..10_000) |_| {
            if (try helper_daemon.spawn.reap(s.pid)) |how| return how;
            sleepUs(1_000);
        }
        return null;
    }

    fn end(s: Stubborn) void {
        helper_daemon.spawn.killChild(s.pid) catch return;
        _ = helper_daemon.spawn.wait(s.pid) catch |err| switch (err) {
            error.WaitFailed => {},
        };
    }
};

test "a helper started as the engine's child says in helper.log why it did not start" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .start_timeout_ms = 2_000 });
    defer b.deinit();
    var script_buf: sys.PathBuf = undefined;
    const script = try b.tmp.sub(&script_buf, "ravine-helper");
    try writeTestFile(b.tmp.path(), "ravine-helper", "#!/bin/sh\necho 'ravine-helper: no disk' >&2\necho out\nexit 1\n", 0o700);
    b.driver.config.helper_bin = script;
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    b.sink.setLive(&.{cid(1)});
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
    // What it said before is kept.
    try writeTestFile(dir, "helper.log", "earlier\n", 0o600);
    try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    var log_buf: sys.PathBuf = undefined;
    const text = try readAll(try sys.pathZ(&log_buf, "{s}/helper.log", .{dir}));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("earlier\nravine-helper: no disk\nout\n", text);
}

extern "c" fn waitid(idtype: c_uint, id: c_uint, info: *anyopaque, options: c_int) c_int;

/// Whether child `pid` of this process ended and was waited for, up to ten seconds from now. It
/// only looks: a child that nobody waited for is left as it was.
pub fn collected(pid: c.pid_t) bool {
    const by_pid = 1;
    const wnohang = 1;
    const wexited = 4;
    const wnowait = if (sys.is_darwin) 0x20 else 0x0100_0000;
    for (0..10_000) |_| {
        var info: [256]u8 align(16) = @splat(0);
        if (waitid(by_pid, @intCast(pid), &info, wnohang | wexited | wnowait) != 0) return true;
        sleepUs(1_000);
    }
    return false;
}

test "a helper killed for a start that took too long leaves no dead process behind" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .start_timeout_ms = 1_000 });
    defer b.deinit();
    var script_buf: sys.PathBuf = undefined;
    try writeTestFile(b.tmp.path(), "ravine-helper", "#!/bin/sh\necho $$ >&2\nexec sleep 600\n", 0o700);
    b.driver.config.helper_bin = try b.tmp.sub(&script_buf, "ravine-helper");
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    b.sink.setLive(&.{cid(1)});
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
    // The computer's lock is held all along, as by a helper that hangs once it took it.
    var lock_buf: sys.PathBuf = undefined;
    var held = (try lock_mod.tryTake(try sys.pathZ(&lock_buf, "{s}/{s}", .{ dir, lock_mod.file_name }))) orelse return error.TestUnexpectedResult;
    defer held.release();
    try testing.expectEqual(Outcome.gave_up, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    var log_buf: sys.PathBuf = undefined;
    const said = try readAll(try sys.pathZ(&log_buf, "{s}/helper.log", .{dir}));
    defer testing.allocator.free(said);
    try testing.expect(collected(try std.fmt.parseInt(c.pid_t, std.mem.trim(u8, said, "\n"), 10)));
}

test "a helper that outlived the engine which started it and ignores stop is killed, and its computer is stopped, then dropped" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 200 });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    const h = try Stubborn.start(b.tmp.path(), 1);
    var gone = false;
    defer if (!gone) h.end();
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.driver.driver().setView(b.world.view());
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    gone = true;
    try testing.expectEqual(@as(u32, 9), ((try h.ended()) orelse return error.TestUnexpectedResult).signal);
    try testing.expectEqual(ok, try b.run(.{ .drop_computer = .{ .computer = cid(1) } }));
}

test "a helper that outlived the engine which started it, its lease wider than asked, is killed when it ignores stop" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 200 });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    const h = try Stubborn.start(b.tmp.path(), 1);
    var gone = false;
    defer if (!gone) h.end();
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    // A narrowing the engine holds never reached the lease before it ended.
    try b.world.state.computer_marks.append(core.ComputerMark.init(cid(1)));
    b.world.state.computer_marks.items[0].last_narrowing = 5;
    b.driver.driver().setView(b.world.view());
    try testing.expect(b.driver.leaseStale(1));
    const how = try h.ended();
    gone = how != null;
    try testing.expectEqual(@as(u32, 9), (how orelse return error.TestUnexpectedResult).signal);
}

test "a narrowing that fails ends gvproxy each time, for a helper that outlived the engine which started it too" {
    var b: Bench = undefined;
    try b.make(.{ .lifeline_retry_ms = 10 });
    defer b.deinit();
    var f: Fake = undefined;
    try adoptLaunchd(&b, &f);
    defer f.stop();
    f.apply_reply = .{ .err = .{ .code = .failed } };
    for (1..4) |i| {
        // The engine takes the line of the gvproxy that runs, and ends it when a narrowing fails.
        try testing.expectEqual(i, f.linesGiven(i, 5_000));
        try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 1 + i, .narrowing = true } }));
        try testing.expectEqual(i, f.linesEnded(i, 5_000));
        try testing.expect(f.isUp());
    }
}

test "a restore that fails once it stopped the computer says the computer stopped, before it says it failed" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    b.computerRow(0).state = .starting;
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 3, .policy_epoch = 1 } }));
    b.sink.setLive(&.{cid(1)});
    b.computerRow(0).state = .restoring;
    try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .running, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = 4 } });
    var row = rowOf(.{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = 4 } });
    row.op = @fromBackingInt(70);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
    try writeCheckpoints(dir, 4);
    try testing.expectEqual(ok, try b.run(checkpointOf(5, .before_restore)));
    try lockDisk(dir);
    try testing.expectEqual(failed, try b.runRow(&row));
    try testing.expect(!f.isUp());
    try testing.expectEqual(@as(?u32, 3), b.seen.exitOf(1));
}

test "a stop that ended the helper and could not write its lease says the computer stopped" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    b.computerRow(0).state = .starting;
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 3, .policy_epoch = 1 } }));
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
    try sys.chmod(dir, 0o500);
    defer sys.chmod(dir, 0o700) catch |err| switch (err) {
        else => {},
    };
    b.sink.setLive(&.{cid(1)});
    try testing.expectEqual(failed, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    try testing.expectEqual(@as(?u32, 3), b.seen.exitOf(1));
}

test "a secret its helper refused is not left in the lease, for the next engine to stop the computer over" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    f.attach_reply = .{ .err = .{ .code = .refused } };
    const attach: core.Effect = .{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } };
    try testing.expectEqual(failed, try b.run(attach));
    try testing.expect(!(try b.leaseOf(1)).attaches(9));
    // Attached by an engine that ended before it was told, and refused when it is asked for again: it
    // is shown attached to nothing, so the helper gives it back.
    f.attach_reply = .ok;
    try testing.expectEqual(ok, try b.run(attach));
    f.attach_reply = .{ .err = .{ .code = .refused } };
    try testing.expectEqual(failed, try b.run(attach));
    try testing.expect(!(try b.leaseOf(1)).attaches(9));
    try testing.expectEqual(@as(u64, 9), (f.detached orelse return error.TestUnexpectedResult).id);
}

test "a start that fails for a secret its helper cannot be given says which one in helper.log" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    var f: Fake = undefined;
    try launchdStarted(&b, &f);
    defer b.deinit();
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    try b.world.secret(9, "latin", "caf\xe9-pass", "api.anthropic.com");
    try b.world.attach(9, 1);
    try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 2, .policy_epoch = 1 } }));
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
    var log_buf: sys.PathBuf = undefined;
    const text = try readAll(try sys.pathZ(&log_buf, "{s}/helper.log", .{dir}));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("ravine-engine: the secret latin could not be handed to the computer, which is not started: detach it, or add it again\n", text);
}

test "a setup and a fork that fail leave no folder, and one of another computer's is not theirs to remove" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    // The machine's key beside the base is not a file: the setup fails with its disk made.
    var buf: sys.PathBuf = undefined;
    const key = try b.tmp.sub(&buf, "id_ed25519");
    try sys.mkdirPrivate(key);
    try b.world.computer(2, "second", .setting_up, .limited, 0);
    const setup: core.Effect = .{ .setup_computer = .{ .computer = cid(2), .name = try api.ComputerName.init("second"), .network_mode = .limited } };
    try testing.expectEqual(failed, try b.run(setup));
    var dir_buf: sys.PathBuf = undefined;
    try testing.expect(!exists(try computerDir(&dir_buf, b.tmp.path(), 2)));
    // A fork of a stopped computer, from a checkpoint it does not have.
    try b.world.computer(3, "fork", .setting_up, .limited, 0);
    try testing.expectEqual(Outcome{ .failed = .unknown_checkpoint }, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(3), .name = try api.ComputerName.init("fork") } }));
    try testing.expect(!exists(try computerDir(&dir_buf, b.tmp.path(), 3)));
    try testing.expect(exists(try computerDir(&dir_buf, b.tmp.path(), 1)));
    // A folder that holds another setup's lease, as one an engine that lost its record left, stays.
    try sys.rmdir(key);
    const other = try computerDir(&dir_buf, b.tmp.path(), 2);
    try sys.mkdirPrivate(other);
    try writeTestFile(other, "lease", "a lease of a later version", 0o600);
    try testing.expectEqual(failed, try b.run(setup));
    try testing.expect(exists(other));
}

/// A checkpoint of computer 1, taken for `trigger`.
fn checkpointOf(id: u64, trigger: api.CheckpointTrigger) core.Effect {
    return .{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(id), .label = null, .trigger = trigger } };
}

/// Gives the computer in `dir` the files of checkpoints 1 to `n`, none of which holds a copy, as
/// when nothing changed since.
fn writeCheckpoints(dir: [:0]const u8, n: usize) !void {
    for (1..n + 1) |id| {
        var name: [storage.io.name_max]u8 = undefined;
        try writeTestFile(dir, storage.chain.data_name(&name, id), "", 0o600);
        try writeTestFile(dir, storage.chain.idx_name(&name, id), "", 0o600);
    }
}

/// Makes the disk of the computer in `dir` one that nothing opens.
fn lockDisk(dir: [:0]const u8) !void {
    var buf: sys.PathBuf = undefined;
    try sys.chmod(try sys.pathZ(&buf, "{s}/{s}", .{ dir, storage.chain.disk_name }), 0);
}

test "a computer that cannot be saved any more is dropped all the same" {
    const Case = enum { most_checkpoints, disk_gone, folder_gone, disk_too_large, disk_unreadable };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
        var disk_buf: sys.PathBuf = undefined;
        const disk = try sys.pathZ(&disk_buf, "{s}/{s}", .{ dir, storage.chain.disk_name });
        switch (case) {
            .most_checkpoints => {
                try writeCheckpoints(dir, storage.chain.deltas_max - 1);
                try testing.expectEqual(ok, try b.run(checkpointOf(storage.chain.deltas_max, .asked)));
            },
            .disk_gone => try sys.unlink(disk),
            .folder_gone => try helper.removeTree(testing.allocator, dir, 4),
            .disk_too_large => {
                const fd = try sys.open(disk, .write_existing);
                defer sys.close(fd);
                try testing.expectEqual(@as(c_int, 0), c.ftruncate(fd, @intCast((storage.chain.disk_blocks_max + 1) * storage.image.block_size)));
            },
            .disk_unreadable => try lockDisk(dir),
        }
        // Another checkpoint says that it failed; the one of a drop, that the drop has to go on
        // without it.
        const asked = try b.run(checkpointOf(300, .asked));
        try testing.expect(asked == .failed and asked.failed != .cannot_save);
        try testing.expectEqual(Outcome{ .failed = .cannot_save }, try b.run(checkpointOf(301, .before_drop)));
        try testing.expectEqual(ok, try b.run(.{ .drop_computer = .{ .computer = cid(1) } }));
        try testing.expect(!exists(dir));
    }
}

/// Computer 1 runs under `f`, as generation 3, and is being restored to checkpoint `target`: its
/// save, 205, is asked first.
fn restoringTo(b: *Bench, f: *Fake, target: u64) !EffectRow {
    try b.fake(f, 1);
    errdefer f.stop();
    b.computerRow(0).state = .starting;
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 3, .policy_epoch = 1 } }));
    b.sink.setLive(&.{cid(1)});
    b.computerRow(0).state = .restoring;
    b.computerRow(0).helper_gen = 3;
    try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(target), .before = .running, .save = .{ .checkpoint = @fromBackingInt(205), .taken = false }, .helper_gen = 3 } });
    b.driver.driver().setView(b.world.view());
    return .{ .id = @fromBackingInt(70), .op = @fromBackingInt(70), .effect = checkpointOf(205, .before_restore) };
}

test "a restore that cannot be is refused at its save, with why, and the computer runs on" {
    const Case = struct { target: u64, checkpoints: usize = 4, bases: usize = 0, says: core.effects.DriverFailure };
    for ([_]Case{
        // One the computer does not hold: another computer's, or the one a fork was made from.
        .{ .target = 9, .says = .unknown_checkpoint },
        .{ .target = 4, .bases = storage.chain.bases_max, .says = .checkpoints_full },
        .{ .target = 4, .checkpoints = storage.chain.deltas_max, .says = .checkpoints_full },
    }) |case| {
        errdefer std.debug.print("case: {any}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
        if (case.checkpoints == 4) try writeCheckpoints(dir, 4) else try writeCheckpoints(dir, case.checkpoints + 1);
        if (case.checkpoints != 4) {
            // 205 is the save's own number, which no checkpoint has yet.
            var name: [storage.io.name_max]u8 = undefined;
            var path_buf: sys.PathBuf = undefined;
            try sys.unlink(try sys.pathZ(&path_buf, "{s}/{s}", .{ dir, storage.chain.idx_name(&name, 205) }));
        }
        for (1..case.bases + 1) |id| {
            var name: [storage.io.name_max]u8 = undefined;
            try writeTestFile(dir, storage.chain.base_name(&name, id), "", 0o600);
        }
        var f: Fake = undefined;
        const save = try restoringTo(&b, &f, case.target);
        defer f.stop();
        try testing.expectEqual(Outcome{ .failed = case.says }, try b.runRow(&save));
        try testing.expect(f.isUp());
        try testing.expectEqual(@as(u64, 0), f.checkpointed);
        // One whose save an engine before this one took is refused at its swap, before the
        // computer is stopped.
        var swap = rowOf(.{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(case.target), .save = @fromBackingInt(205), .helper_gen = 4 } });
        swap.op = @fromBackingInt(70);
        if (case.checkpoints == 4) {
            try testing.expectEqual(Outcome{ .failed = case.says }, try b.runRow(&swap));
            try testing.expect(f.isUp());
            try testing.expect(b.seen.exitOf(1) == null);
        }
    }
}

test "a computer that made its own host keys is pinned again once it went back to before it made them, and one of the base's is not" {
    for ([_]bool{ true, false }) |own| {
        errdefer std.debug.print("own keys: {}\n", .{own});
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        var dir_buf: sys.PathBuf = undefined;
        const dir = try restoringTo4(&b, &dir_buf, .stopped);
        // It ran since checkpoint 4, and its helper pinned the key it answered with.
        // One of the base's is on a disk an earlier Ravine made, with no token.
        if (!own) {
            var token_buf: sys.PathBuf = undefined;
            try sys.unlink(try sys.pathZ(&token_buf, "{s}/fork.token", .{dir}));
        }
        var ssh_buf: sys.PathBuf = undefined;
        try writeTestFile(try sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}), "known_hosts", "ravine-1 ssh-ed25519 K1\n", 0o600);
        try testing.expectEqual(ok, try b.runRow(&swap_of_4));
        var pins_buf: sys.PathBuf = undefined;
        try testing.expectEqual(!own, exists(try sshFile(&pins_buf, b.tmp.path(), 1, "known_hosts")));
        // The key it signs in with stays the engine's.
        try testing.expectEqual(ok, try b.runRow(&swap_of_4));
    }
}

/// Writes `fill` over the first block of the stopped computer's disk in `dir`, through its store as
/// a guest's write goes.
fn guestWrites(dir: [:0]const u8, fill: u8) !void {
    var posix = try storage.io.PosixStorageIo.init(dir);
    defer posix.deinit();
    const s = posix.storage();
    const chain = try storage.chain.Chain.load(s);
    var store = try storage.Store.init(testing.allocator, s, .{}, .{ .kept = chain.deltaIds() });
    defer store.deinit();
    _ = try store.submit(1, .write, 0, storage.image.block_size);
    try store.flushBatch();
    try store.land(1, &@as([storage.image.block_size]u8, @splat(fill)));
    _ = try store.flushDisk();
}

/// The first byte of the disk of the computer in `dir`.
fn firstByte(dir: [:0]const u8) !u8 {
    var buf: sys.PathBuf = undefined;
    const fd = try sys.open(try sys.pathZ(&buf, "{s}/{s}", .{ dir, storage.chain.disk_name }), .read);
    defer sys.close(fd);
    var b: [1]u8 = undefined;
    if (try sys.preadFull(fd, &b, 0) != 1) return error.TestUnexpectedResult;
    return b[0];
}

/// Computer 1, set up and stopped, is being restored from checkpoint 5, whose disk starts with
/// 0x55, to checkpoint 4, whose disk starts with 0x44; it was `before`. Its swap is `swapOf4`.
fn restoringTo4(b: *Bench, dir_buf: *sys.PathBuf, before: api.ComputerState) ![:0]const u8 {
    try b.setUp(1, "main", .limited);
    const dir = try computerDir(dir_buf, b.tmp.path(), 1);
    try guestWrites(dir, 0x44);
    try testing.expectEqual(ok, try b.run(checkpointOf(4, .asked)));
    try guestWrites(dir, 0x55);
    try testing.expectEqual(ok, try b.run(checkpointOf(5, .before_restore)));
    b.computerRow(0).state = .restoring;
    b.computerRow(0).helper_gen = 3;
    try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = before, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = 4 } });
    b.driver.driver().setView(b.world.view());
    b.sink.setLive(&.{cid(1)});
    return dir;
}

const swap_of_4: EffectRow = .{ .id = @fromBackingInt(70), .op = @fromBackingInt(70), .effect = .{ .restore_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = 4 } } };

test "a restore whose disk went back and whose computer does not come up says it went back, and that the computer stopped" {
    for ([_]api.ComputerState{ .running, .paused }) |before| {
        errdefer std.debug.print("before: {t}\n", .{before});
        var b: Bench = undefined;
        try b.make(.{ .start_timeout_ms = 200 });
        defer b.deinit();
        var dir_buf: sys.PathBuf = undefined;
        const dir = try restoringTo4(&b, &dir_buf, before);
        // The helper it launches ends at once.
        try testing.expectEqual(ok, try b.runRow(&swap_of_4));
        try testing.expectEqual(@as(u8, 0x44), try firstByte(dir));
        try testing.expect(b.seen.exited(1, 4));
        try testing.expect(!(try b.leaseOf(1)).run);
        // Asked again, as by an engine that ended before it had the answer, it is the same.
        b.seen = .{};
        try testing.expectEqual(ok, try b.runRow(&swap_of_4));
        try testing.expectEqual(@as(u8, 0x44), try firstByte(dir));
        try testing.expect(b.seen.exited(1, 4));
    }
}

extern "c" fn chflags(path: [*:0]const u8, flags: c_uint) c_int;

test "a restore whose disk went back and whose lease cannot be written is never said to have changed nothing" {
    // The lease is locked as the Finder locks a file, which only a Mac has: it reads, and nothing
    // takes its place.
    if (!sys.is_darwin) return error.SkipZigTest;
    for ([_]api.ComputerState{ .running, .stopped }) |before| {
        errdefer std.debug.print("before: {t}\n", .{before});
        var b: Bench = undefined;
        try b.make(.{ .start_timeout_ms = 200 });
        defer b.deinit();
        var dir_buf: sys.PathBuf = undefined;
        const dir = try restoringTo4(&b, &dir_buf, before);
        var lease_buf: sys.PathBuf = undefined;
        const lease = try sys.pathZ(&lease_buf, "{s}/lease", .{dir});
        const uf_immutable: c_uint = 2;
        try testing.expectEqual(@as(c_int, 0), chflags(lease.ptr, uf_immutable));
        defer _ = chflags(lease.ptr, 0);
        try testing.expectEqual(Outcome.gave_up, try b.runRow(&swap_of_4));
        try testing.expectEqual(@as(u8, 0x44), try firstByte(dir));
        // No helper runs, and the engine is told so of one that ran.
        try testing.expectEqual(before == .running, b.seen.exited(1, 4));
    }
}

test "a checkpoint past the most a computer holds says so, and one taken already is taken" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    var dir_buf: sys.PathBuf = undefined;
    try writeCheckpoints(try computerDir(&dir_buf, b.tmp.path(), 1), storage.chain.deltas_max);
    try testing.expectEqual(Outcome{ .failed = .checkpoints_full }, try b.run(checkpointOf(storage.chain.deltas_max + 1, .asked)));
    try testing.expectEqual(ok, try b.run(checkpointOf(storage.chain.deltas_max, .asked)));
    // The helper of one that runs is not asked for what it would refuse without a reason.
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    try testing.expectEqual(Outcome{ .failed = .checkpoints_full }, try b.run(checkpointOf(storage.chain.deltas_max + 1, .asked)));
    try testing.expectEqual(ok, try b.run(checkpointOf(storage.chain.deltas_max, .asked)));
}

test "a checkpoint and a fork of a running computer that a full disk fails say that the disk is full" {
    const Volume = struct {
        fn full(_: [:0]const u8) ?u64 {
            return storage.delta.reserve_blocks * storage.image.block_size - 1;
        }
        fn roomy(_: [:0]const u8) ?u64 {
            return storage.delta.reserve_blocks * storage.image.block_size;
        }
        fn unknown(_: [:0]const u8) ?u64 {
            return null;
        }
    };
    const Case = struct { free: *const fn ([:0]const u8) ?u64, says: core.effects.DriverFailure };
    for ([_]Case{
        .{ .free = Volume.full, .says = .disk_too_small },
        .{ .free = Volume.roomy, .says = .failed },
        .{ .free = Volume.unknown, .says = .failed },
    }) |case| {
        var b: Bench = undefined;
        try b.make(.{ .free_bytes = case.free });
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        // The helper says only that it could not.
        f.checkpoint_reply = .{ .err = .{ .code = .failed } };
        f.fork_reply = .{ .err = .{ .code = .failed } };
        try testing.expectEqual(Outcome{ .failed = case.says }, try b.run(checkpointOf(1, .asked)));
        try testing.expectEqual(Outcome{ .failed = case.says }, try b.run(checkpointOf(1, .before_restore)));
        try testing.expectEqual(Outcome{ .failed = case.says }, try b.run(try forkOf(&b, 1, 2)));
        // One it refuses is refused for another cause.
        f.checkpoint_reply = .{ .err = .{ .code = .refused } };
        try testing.expectEqual(failed, try b.run(checkpointOf(1, .asked)));
    }
}

test "a drop does not go on without its checkpoint while a helper may hold the disk" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 200 });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    f.kept.getPtr(.checkpoint).store(true, .release);
    try testing.expectEqual(Outcome.gave_up, try b.run(checkpointOf(1, .before_drop)));
}

test "a start asked again right after the engine started waits for the lifeline of a helper whose gvproxy starts again" {
    for ([_]helper.LaunchMode{ .direct, .launchd }) |mode| {
        var b: Bench = undefined;
        try b.make(.{ .launch_mode = mode, .lifeline_retry_ms = 60_000, .launchctl_path = "/usr/bin/true" });
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        f.refuse_lifelines = 5;
        b.computerRow(0).state = .starting;
        // The lease of the start the engine before asked, its helper booted.
        var l = try b.leaseOf(1);
        l.generation = 1;
        l.run = true;
        var dir_buf: sys.PathBuf = undefined;
        try lease_mod.write(try computerDir(&dir_buf, b.tmp.path(), 1), &l);
        try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
        try testing.expect(f.isUp());
        try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 0));
    }
}

test "a launchctl that hangs is ended at its time, and does not keep the driver from being let go" {
    for ([_]bool{ true, false }) |letting_go| {
        var b: Bench = undefined;
        try b.make(.{ .launch_mode = .launchd, .tool_timeout_ms = @as(u32, if (letting_go) 60_000 else 300), .tool_stop_ms = 200 });
        defer b.deinit();
        // It ends by itself after a while, so that a driver that waits it out fails and does not hang.
        try writeTestFile(b.tmp.path(), "launchctl", "#!/bin/sh\nexec sleep 4\n", 0o700);
        var buf: sys.PathBuf = undefined;
        b.driver.config.launchctl_path = try b.tmp.sub(&buf, "launchctl");
        try b.setUp(1, "main", .limited);
        const row = rowOf(.{ .drop_computer = .{ .computer = cid(1) } });
        const begun = try sys.tryAwakeNs();
        b.driver.driver().issue(&row, b.sink);
        if (letting_go) {
            sys.sleepMs(100);
            b.driver.driver().attach(null);
            b.driver.driver().attach(b.sink);
        } else try testing.expectEqual(ok, try b.outcomeOf(&row));
        try testing.expect((try sys.tryAwakeNs() - begun) / std.time.ns_per_ms < 2_500);
        b.driver.config.launchctl_path = "/usr/bin/true";
    }
}

/// Computer 1 as an engine that starts finds it: running, its helper a process of its own that this
/// driver did not start, which the monitor reaches.
fn takeBack(b: *Bench) !Stubborn {
    return takeBackAt(b, 1, "main");
}

/// As `takeBack`, for computer `id`, the next that is set up.
fn takeBackAt(b: *Bench, comptime id: u64, name: []const u8) !Stubborn {
    const at = b.world.state.computers.len;
    try b.setUp(id, name, .limited);
    const h = try Stubborn.start(b.tmp.path(), id);
    errdefer h.end();
    b.computerRow(at).state = .running;
    b.computerRow(at).helper_gen = 1;
    b.sink.setLive(&.{ cid(1), cid(id) });
    b.driver.driver().setView(b.world.view());
    try waitSeen(b.sink, &b.seen, isReachedAt(id));
    return h;
}

/// Computer `id`, the next that is set up, running with the fake helper `f` that answers.
fn runFake(b: *Bench, f: *Fake, id: u64, name: []const u8) !void {
    const at = b.world.state.computers.len;
    try b.setUp(id, name, .open);
    try b.fake(f, id);
    errdefer f.stop();
    b.computerRow(at).state = .starting;
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(id), .helper_gen = 1, .policy_epoch = 1 } }));
    b.computerRow(at).state = .running;
    b.computerRow(at).helper_gen = 1;
}

const isReached = isReachedAt(1);

/// Whether the engine was told that the helper of computer `id` is reached.
fn isReachedAt(comptime id: u64) fn (*const Seen) bool {
    return struct {
        fn reached(s: *const Seen) bool {
            for (s.all()) |o| switch (o) {
                .helper_listening => |l| if (l.computer == cid(id)) return true,
                .computer_exited, .link_requested, .port_finished, .held, .yes_spent, .hold_ended, .listeners_seen, .computer_paused => {},
            };
            return false;
        }
    }.reached;
}

/// As many workers as the engine has.
const engine_workers = (helper.Config{ .data_dir = "", .helper_bin = "", .base_disk_path = "" }).workers;

fn narrowingOf(id: u64, epoch: u64) core.Effect {
    return .{ .update_network_mode = .{ .change = .{ .computer = cid(id), .mode = .limited }, .epoch = epoch, .narrowing = true } };
}

/// Computer `id`, the next that is set up, with the fake helper `f`, which keeps its start waiting for
/// its status: that start.
fn keptStart(b: *Bench, f: *Fake, id: u64, name: []const u8) !core.Effect {
    const at = b.world.state.computers.len;
    try b.setUp(id, name, .open);
    try b.fake(f, id);
    b.computerRow(at).state = .starting;
    f.keep(.status);
    return .{ .start_computer = .{ .computer = cid(id), .helper_gen = 1, .policy_epoch = 1 } };
}

/// The fork of computer `source` into `fork`, whose row it adds.
fn forkOf(b: *Bench, source: u64, fork: u64) !core.Effect {
    try b.world.computer(fork, "fork", .setting_up, .open, 0);
    return .{ .fork_computer = .{ .source = cid(source), .checkpoint = @fromBackingInt(7), .fork = cid(fork), .name = try api.ComputerName.init("fork") } };
}

/// Issues `effect` and waits for nothing.
fn issue(b: *Bench, effect: core.Effect) void {
    const row = rowOf(effect);
    b.driver.driver().issue(&row, b.sink);
}

fn detachOf(id: u64, epoch: u64) core.Effect {
    return .{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(id) }, .epoch = epoch } };
}

fn answerOf(id: u64) core.Effect {
    return .{ .answer_ask = .{ .computer = cid(id), .fingerprint = @splat(1), .line = 1, .action = .deny, .version = 1 } };
}

fn deletionOf(secret: u64, holders: []const u64) !core.Effect {
    var list: @FieldType(core.effects.DeleteSecret, "holders") = .{};
    for (holders) |id| try list.append(cid(id));
    return .{ .delete_secret = .{ .secret = @fromBackingInt(secret), .holders = list } };
}

test "an answer for a computer two of whose changes are under way is handed over at once" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 5_000, .workers = engine_workers });
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    f.delay_apply_ms = 1_500;
    for (2..4) |epoch| issue(&b, narrowingOf(1, epoch));
    sys.sleepMs(100);
    const begun = try sys.tryAwakeNs();
    try testing.expectEqual(ok, try b.run(answerOf(1)));
    try testing.expect(try msSince(begun) < 700);
}

test "what computers wait for holds up neither a narrowing, a stop nor an answer of the others" {
    // The tiny limits hold fewer computers than wait here.
    if (core.limits.computers < 8) return error.SkipZigTest;
    const Case = enum {
        /// Two start, and one forks.
        starts_and_fork,
        /// Two have two answers each under way.
        answers,
        /// Two have a checkpoint under way on a slow disk, and three start: as many as may at once.
        checkpoints,
    };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .cmd_timeout_ms = kept_ms, .checkpoint_timeout_ms = kept_ms, .start_timeout_ms = kept_ms, .workers = engine_workers });
        defer b.deinit();
        var one: Fake = undefined;
        try runFake(&b, &one, 1, "main");
        defer one.stop();
        var two: Fake = undefined;
        try runFake(&b, &two, 2, "second");
        defer two.stop();
        var other: Fake = undefined;
        try runFake(&b, &other, 65, "other");
        defer other.stop();
        var ten: Fake = undefined;
        const start_ten = try keptStart(&b, &ten, 10, "ten");
        defer ten.stop();
        var eleven: Fake = undefined;
        const start_eleven = try keptStart(&b, &eleven, 11, "eleven");
        defer eleven.stop();
        var twelve: Fake = undefined;
        const start_twelve = try keptStart(&b, &twelve, 12, "twelve");
        defer twelve.stop();
        b.sink.setLive(&.{ cid(1), cid(2), cid(65), cid(10), cid(11), cid(12), cid(20) });
        switch (case) {
            .starts_and_fork => {
                one.keep(.fork);
                issue(&b, start_ten);
                issue(&b, start_eleven);
                issue(&b, try forkOf(&b, 1, 20));
                try ten.waitSent(.status, 1);
                try eleven.waitSent(.status, 1);
                try one.waitSent(.fork, 1);
            },
            .checkpoints => {
                for ([_]*Fake{ &one, &two }) |f| {
                    f.keep(.checkpoint);
                    issue(&b, .{ .create_checkpoint = .{ .computer = cid(f.id), .checkpoint = @fromBackingInt(f.id), .label = null, .trigger = .asked } });
                    try f.waitSent(.checkpoint, 1);
                }
                issue(&b, start_ten);
                issue(&b, start_eleven);
                issue(&b, start_twelve);
                try ten.waitSent(.status, 1);
                try eleven.waitSent(.status, 1);
            },
            .answers => for ([_]*Fake{ &one, &two }) |f| {
                f.keep(.answer);
                for (0..2) |_| issue(&b, answerOf(f.id));
                try f.waitSent(.answer, 2);
            },
        }
        // Each ends while those still wait.
        try testing.expectEqual(ok, try b.run(answerOf(65)));
        switch (case) {
            .starts_and_fork, .answers => {},
            // The one worker left is for what takes no lock.
            .checkpoints => continue,
        }
        try testing.expectEqual(ok, try b.run(narrowingOf(65, 2)));
        try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(65) } }));
    }
}

test "a checkpoint is waited for longer than another command, and holds up no narrowing of its computer meanwhile" {
    const command_ms = 300;
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = command_ms, .workers = engine_workers });
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    // The disk is slow: two flushes, the guest's own and the checkpoint's, take longer than a command may.
    f.keep(.checkpoint);
    const begun = try sys.tryAwakeNs();
    const checkpoint = rowOf(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } });
    b.driver.driver().issue(&checkpoint, b.sink);
    try f.waitSent(.checkpoint, 1);
    try testing.expectEqual(ok, try b.run(narrowingOf(1, 2)));
    while (try msSince(begun) < 3 * command_ms) {
        while (b.sink.take()) |p| switch (p) {
            .driver => |d| {
                std.debug.print("the checkpoint ended {t} before its helper answered\n", .{d.outcome});
                return error.TestUnexpectedResult;
            },
            .observation, .said => {},
        };
        sleepUs(2_000);
    }
    f.letGo(.checkpoint);
    try testing.expectEqual(ok, try b.outcomeOf(&checkpoint));
}

test "a fork asked again while its helper was still making it is made, once its disk is there" {
    for ([_]bool{ true, false }) |landed| {
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        var f: Fake = undefined;
        try runFake(&b, &f, 1, "main");
        defer f.stop();
        // An engine asked for the fork and stopped; the helper went on, and ends it while this one asks.
        // It puts no fork over a disk that is there.
        f.keep(.fork);
        f.fork_reply = .{ .err = .{ .code = .refused } };
        const fork = rowOf(try forkOf(&b, 1, 20));
        b.driver.driver().issue(&fork, b.sink);
        try f.waitSent(.fork, 1);
        if (landed) {
            var buf: sys.PathBuf = undefined;
            var name: [18]u8 = undefined;
            const fd = try sys.open(try sys.pathZ(&buf, "{s}/computers/{s}/{s}", .{ b.tmp.path(), lease_mod.folderName(&name, 20), storage.chain.disk_name }), .create_exclusive);
            sys.close(fd);
        }
        f.letGo(.fork);
        try testing.expectEqual(if (landed) ok else failed, try b.outcomeOf(&fork));
    }
}

test "an engine that stops waits for no helper that is at a checkpoint or a fork" {
    const long_ms = 8_000;
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = long_ms, .checkpoint_timeout_ms = long_ms, .fork_timeout_ms = long_ms, .workers = engine_workers });
    defer b.deinit();
    var one: Fake = undefined;
    try runFake(&b, &one, 1, "main");
    defer one.stop();
    var two: Fake = undefined;
    try runFake(&b, &two, 2, "second");
    defer two.stop();
    b.sink.setLive(&.{ cid(1), cid(2), cid(20) });
    one.keep(.checkpoint);
    issue(&b, .{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } });
    try one.waitSent(.checkpoint, 1);
    two.keep(.fork);
    issue(&b, try forkOf(&b, 2, 20));
    try two.waitSent(.fork, 1);
    const begun = try sys.tryAwakeNs();
    b.driver.driver().setView(null);
    b.driver.driver().attach(null);
    const took = try msSince(begun);
    if (took >= long_ms / 2) {
        std.debug.print("the stop took {d} ms\n", .{took});
        return error.TestUnexpectedResult;
    }
    // Neither has an answer: the next engine asks again.
    while (b.sink.take()) |p| switch (p) {
        .driver => return error.TestUnexpectedResult,
        .observation, .said => {},
    };
}

test "an engine that stops waits for a narrowing under way, and cuts the network of a computer that did not take it" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 300, .workers = engine_workers });
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    const lineHeld = struct {
        fn of(d: *HelperDriver) bool {
            d.watch_mutex.lock();
            defer d.watch_mutex.unlock();
            for (&d.watched) |*w| if (w.used and w.computer == 1) return w.lifeline != null;
            return false;
        }
    }.of;
    try testing.expect(lineHeld(b.driver));
    f.keep(.apply_policy);
    issue(&b, narrowingOf(1, 2));
    try f.waitSent(.apply_policy, 1);
    b.driver.driver().setView(null);
    b.driver.driver().attach(null);
    try testing.expect(!lineHeld(b.driver));
}

test "a deletion reaches each holder as soon as it is free, and answers once all are done, with the worst outcome" {
    const Case = enum {
        /// A change of the first holder is under way, or of the last.
        first_busy,
        last_busy,
        /// The first holder leaves the wipe itself unanswered.
        first_hangs,
        /// One holder refuses the wipe: the one that is done first, or last.
        first_done_refuses,
        last_done_refuses,
    };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .cmd_timeout_ms = kept_ms, .fork_timeout_ms = kept_ms, .workers = engine_workers });
        defer b.deinit();
        var kept: Fake = undefined;
        try runFake(&b, &kept, 1, "main");
        defer kept.stop();
        var free: Fake = undefined;
        try runFake(&b, &free, 65, "other");
        defer free.stop();
        b.sink.setLive(&.{ cid(1), cid(65), cid(20) });
        const refused: control.Reply = .{ .err = .{ .code = .failed } };
        const by: CommandTag = switch (case) {
            .first_busy, .last_busy, .first_done_refuses, .last_done_refuses => .apply_policy,
            .first_hangs => .wipe_secret,
        };
        kept.keep(by);
        if (by == .apply_policy) {
            issue(&b, narrowingOf(1, 2));
            try kept.waitSent(.apply_policy, 1);
        }
        switch (case) {
            .first_busy, .last_busy, .first_hangs => {},
            .first_done_refuses => free.wipe_reply = refused,
            .last_done_refuses => kept.wipe_reply = refused,
        }
        const deletion = rowOf(try deletionOf(30, if (case == .last_busy) &.{ 65, 1 } else &.{ 1, 65 }));
        b.driver.driver().issue(&deletion, b.sink);
        try free.waitSent(.wipe_secret, 1);
        // Nor does it hold up a change of the holder it is done with.
        try testing.expectEqual(ok, try b.run(narrowingOf(65, 2)));
        try testing.expectEqual(@as(usize, 0), kept.asked(.wipe_secret));

        kept.letGo(by);
        try testing.expectEqual(switch (case) {
            .first_busy, .last_busy, .first_hangs => ok,
            .first_done_refuses, .last_done_refuses => failed,
        }, try b.outcomeOf(&deletion));
        for ([_]*Fake{ &kept, &free }) |f| try testing.expectEqual(@as(usize, 1), f.asked(.wipe_secret));
    }
}

test "no change of a holder passes a deletion asked before it, when the holders are never free together" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = kept_ms, .fork_timeout_ms = kept_ms, .workers = engine_workers });
    defer b.deinit();
    var one: Fake = undefined;
    try runFake(&b, &one, 1, "main");
    defer one.stop();
    var two: Fake = undefined;
    try runFake(&b, &two, 2, "second");
    defer two.stop();
    b.sink.setLive(&.{ cid(1), cid(2) });
    for ([_]*Fake{ &one, &two }) |f| {
        f.keep(.apply_policy);
        issue(&b, narrowingOf(f.id, 2));
        try f.waitSent(.apply_policy, 1);
    }
    issue(&b, try deletionOf(30, &.{ 1, 2 }));
    const last = [_]EffectRow{ rowOf(narrowingOf(1, 3)), rowOf(narrowingOf(2, 3)) };
    for (&last) |*row| b.driver.driver().issue(row, b.sink);
    // The first holder's own changes go on, the second's still waiting.
    one.letGo(.apply_policy);
    try testing.expectEqual(ok, try b.outcomeOf(&last[0]));
    two.letGo(.apply_policy);
    try testing.expectEqual(ok, try b.outcomeOf(&last[1]));
    for ([_]*Fake{ &one, &two }) |f| {
        try testing.expectEqual(@as(usize, 1), f.asked(.wipe_secret));
        try testing.expectEqual(@as(u64, 2), f.wiped_at_epoch);
    }
}

test "a deletion some of whose holders are done when the driver is let go answers nothing, and is asked of each again" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = kept_ms, .fork_timeout_ms = kept_ms, .workers = engine_workers });
    defer b.deinit();
    var kept: Fake = undefined;
    try runFake(&b, &kept, 1, "main");
    defer kept.stop();
    var free: Fake = undefined;
    try runFake(&b, &free, 65, "other");
    defer free.stop();
    b.sink.setLive(&.{ cid(1), cid(65), cid(20) });
    kept.keep(.apply_policy);
    issue(&b, narrowingOf(1, 2));
    try kept.waitSent(.apply_policy, 1);
    const deletion = rowOf(try deletionOf(30, &.{ 1, 65 }));
    b.driver.driver().issue(&deletion, b.sink);
    try free.waitSent(.wipe_secret, 1);
    // The change is answered once the driver is being let go, so no worker takes the holder left.
    const Ender = struct {
        fn run(driver: *HelperDriver, f: *Fake) void {
            while (!driver.stopping.load(.acquire)) sleepUs(500);
            f.letGo(.apply_policy);
        }
    };
    const ender = try std.Thread.spawn(.{}, Ender.run, .{ b.driver, &kept });
    b.driver.driver().attach(null);
    ender.join();
    while (b.sink.take()) |p| switch (p) {
        .driver => |d| try testing.expect(d.effect != deletion.id),
        .observation, .said => {},
    };
    try testing.expectEqual(@as(usize, 0), kept.asked(.wipe_secret));

    b.driver.driver().attach(b.sink);
    try testing.expectEqual(ok, try b.runRow(&deletion));
    try testing.expectEqual(@as(usize, 1), kept.asked(.wipe_secret));
    try testing.expectEqual(@as(usize, 2), free.asked(.wipe_secret));
}

test "computers whose helpers hang leave a worker to the others, whatever is asked of them" {
    if (!spawns_helpers) return error.SkipZigTest;
    const Case = enum {
        /// One hangs: a change of it, and deletions of secrets it holds.
        deletions,
        /// The same, with a stop of it.
        stop_and_deletions,
        /// The same deletion is asked of the other computer too.
        shared,
        /// Two hang: a stop and two changes of each.
        two,
        /// Two that have let something time out: a stop and two answers of each.
        two_silent,
    };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .cmd_timeout_ms = @as(u32, if (case == .two_silent) 1_500 else 3_000), .lifeline_retry_ms = 20, .workers = engine_workers });
        defer b.deinit();
        const h = try takeBack(&b);
        defer h.end();
        const second: ?Stubborn = if (case == .two or case == .two_silent) try takeBackAt(&b, 2, "second") else null;
        defer if (second) |s| s.end();
        var f: Fake = undefined;
        try runFake(&b, &f, 65, "other");
        defer f.stop();
        b.sink.setLive(&.{ cid(1), cid(2), cid(65) });
        // Both lines held, so that what waits is what is asked here.
        sys.sleepMs(50);
        try testing.expectEqual(@as(c_int, 0), c.kill(h.pid, c.SIG.STOP));
        if (second) |s| try testing.expectEqual(@as(c_int, 0), c.kill(s.pid, c.SIG.STOP));
        switch (case) {
            .deletions, .stop_and_deletions => {
                issue(&b, if (case == .deletions) detachOf(1, 2) else .{ .stop_computer = .{ .computer = cid(1) } });
                sys.sleepMs(30);
                for (10..13) |secret| issue(&b, try deletionOf(secret, &.{1}));
            },
            .shared => for (10..13) |secret| issue(&b, try deletionOf(secret, &.{ 1, 65 })),
            .two => for ([_]u64{ 1, 2 }) |id| {
                issue(&b, .{ .stop_computer = .{ .computer = cid(id) } });
                for (2..4) |epoch| issue(&b, detachOf(id, epoch));
            },
            .two_silent => {
                for ([_]u64{ 1, 2 }) |id| try testing.expect(try b.run(detachOf(id, 2)) != .ok);
                for ([_]u64{ 1, 2 }) |id| {
                    issue(&b, .{ .stop_computer = .{ .computer = cid(id) } });
                    sys.sleepMs(30);
                    for (0..2) |_| issue(&b, answerOf(id));
                }
            },
        }
        sys.sleepMs(100);
        const begun = try sys.tryAwakeNs();
        try testing.expectEqual(ok, try b.run(narrowingOf(65, 2)));
        const took = try msSince(begun);
        errdefer std.debug.print("took {d} ms\n", .{took});
        try testing.expect(took < 700);
    }
}

fn msSince(begun: u64) !u64 {
    return (try sys.tryAwakeNs() - begun) / std.time.ns_per_ms;
}

test "a helper that hangs holds up no other computer, whatever is asked of its own" {
    if (!spawns_helpers) return error.SkipZigTest;
    // What the hung helper's own computer waits for meanwhile: nothing but its lifeline, a stop
    // asked of it, more changes than there are workers, or the stop of a computer whose lease is
    // wider than asked.
    const Case = enum { idle, stopping, asked, stale };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .cmd_timeout_ms = 3_000, .lifeline_retry_ms = 20, .workers = engine_workers });
        defer b.deinit();
        const h = try takeBack(&b);
        defer h.end();
        // Its number is 64 past the other's.
        try b.setUp(65, "other", .open);
        var f: Fake = undefined;
        try b.fake(&f, 65);
        defer f.stop();
        f.relaunch = true;
        b.computerRow(1).state = .starting;
        try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(65), .helper_gen = 1, .policy_epoch = 1 } }));
        b.computerRow(1).state = .running;
        b.computerRow(1).helper_gen = 1;
        b.sink.setLive(&.{ cid(1), cid(65) });

        try testing.expectEqual(@as(c_int, 0), c.kill(h.pid, c.SIG.STOP));
        var stopping = rowOf(.{ .stop_computer = .{ .computer = cid(1) } });
        switch (case) {
            .idle => {},
            .stopping => b.driver.driver().issue(&stopping, b.sink),
            .asked => for (2..6) |epoch| {
                const row = rowOf(.{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = epoch } });
                b.driver.driver().issue(&row, b.sink);
            },
            .stale => {
                try b.world.state.computer_marks.append(core.ComputerMark.init(cid(1)));
                b.world.state.computer_marks.items[0].last_narrowing = 5;
                const begun = try sys.tryAwakeNs();
                b.driver.driver().setView(b.world.view());
                try testing.expect(try msSince(begun) < 1_000);
            },
        }
        // The monitor comes to the hung one.
        sys.sleepMs(100);
        const begun = try sys.tryAwakeNs();
        for (2..7) |epoch| {
            try testing.expectEqual(ok, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(65), .mode = .limited }, .epoch = epoch, .narrowing = true } }));
        }
        try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(65) } }));
        try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(65), .helper_gen = 2, .policy_epoch = 6 } }));
        // And what the other's helper does is seen: here, that it ended.
        f.goDown();
        try waitSeen(b.sink, &b.seen, struct {
            fn ended(s: *const Seen) bool {
                return s.exitOf(65) == 2;
            }
        }.ended);
        const took = try msSince(begun);
        errdefer std.debug.print("took {d} ms\n", .{took});
        try testing.expect(took < 1_500);
    }
}

test "a computer whose lease is behind is dropped while the monitor looks at it again and again" {
    for (0..60) |i| {
        errdefer std.debug.print("drop {d}\n", .{i});
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        // As an engine finds it that starts after the helper ended with the narrowing not leased.
        b.computerRow(0).state = .running;
        b.computerRow(0).helper_gen = 1;
        try b.world.state.computer_marks.append(core.ComputerMark.init(cid(1)));
        b.world.state.computer_marks.items[0].last_narrowing = 5;
        b.driver.driver().setView(b.world.view());
        try testing.expect(b.driver.leaseStale(1));
        try testing.expectEqual(ok, try b.run(.{ .drop_computer = .{ .computer = cid(1) } }));
        var dir_buf: sys.PathBuf = undefined;
        try testing.expect(!exists(try computerDir(&dir_buf, b.tmp.path(), 1)));
    }
}

test "the monitor does not look at a stale computer while a job holds its lock" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = kept_ms, .fork_timeout_ms = kept_ms });
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    f.keep(.apply_policy);
    const narrowing = rowOf(narrowingOf(1, 2));
    b.driver.driver().issue(&narrowing, b.sink);
    try f.waitSent(.apply_policy, 1);
    try b.world.state.computer_marks.append(core.ComputerMark.init(cid(1)));
    b.world.state.computer_marks.items[0].last_narrowing = 5;
    b.driver.driver().setView(b.world.view());
    try testing.expect(b.driver.leaseStale(1));
    // A look finds the helper alive, and has a thread stop it. The monitor turns every `poll_ms`.
    for (0..300) |_| {
        for (&b.driver.stoppers) |*slot| try testing.expectEqual(null, @atomicLoad(?*anyopaque, @as(*?*anyopaque, @ptrCast(slot)), .acquire));
        sys.sleepMs(1);
    }
    f.letGo(.apply_policy);
    try testing.expect(stopsRunning(&f));
}

test "a helper nothing watches is stopped at once when a narrowing reaches neither it nor its lease" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    // As after a stop that the engine before began, and that gave up.
    b.computerRow(0).state = .stopping;
    b.driver.driver().setView(b.world.view());
    try testing.expect(b.driver.watching(1) == null);
    // The monitor has nothing to watch, and sleeps.
    sys.sleepMs(50);
    b.driver.driver().setView(null);
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    try testing.expect(stopsRunning(&f));
}

/// How many more connections the helper of computer 1 has room for, up to `want`: each is made, and
/// closed once they are counted.
fn roomLeft(b: *Bench, want: usize) !usize {
    var buf: [socket.path_len_max + 1]u8 = undefined;
    const path = try control.socketPath(&buf, b.tmp.path(), 1);
    var held: [80]sys.Fd = undefined;
    var n: usize = 0;
    defer for (held[0..n]) |fd| sys.close(fd);
    while (n < want) {
        const conn = socket.connectStarted(path) catch break;
        if (conn.pending) {
            sys.close(conn.fd);
            break;
        }
        held[n] = conn.fd;
        n += 1;
    }
    return n;
}

test "a helper that has hung until its queue of connections is full is killed all the same" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 200 });
    defer b.deinit();
    const h = try takeBack(&b);
    var gone = false;
    defer if (!gone) h.end();
    try testing.expectEqual(@as(c_int, 0), c.kill(h.pid, c.SIG.STOP));
    try testing.expect(try roomLeft(&b, 80) < 80);
    try testing.expectEqual(@as(usize, 0), try roomLeft(&b, 80));
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    gone = true;
    try testing.expectEqual(@as(u32, 9), ((try h.ended()) orelse return error.TestUnexpectedResult).signal);
}

test "what is asked of a helper that does not answer does not fill its queue" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 10, .lifeline_retry_ms = 1 });
    defer b.deinit();
    const h = try takeBack(&b);
    defer h.end();
    try testing.expectEqual(@as(c_int, 0), c.kill(h.pid, c.SIG.STOP));
    // As a person, or the core, that asks again and again for as long as nothing comes of it.
    for (2..102) |epoch| {
        try testing.expect(try b.run(.{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = epoch } }) != .ok);
    }
    sys.sleepMs(500);
    try testing.expectEqual(@as(usize, 40), try roomLeft(&b, 40));
    // One that answers again is asked again, and the engine told that it is reached.
    b.seen = .{};
    try testing.expectEqual(@as(c_int, 0), c.kill(h.pid, c.SIG.CONT));
    try waitSeen(b.sink, &b.seen, isReached);
    b.driver.config.cmd_timeout_ms = 2_000;
    for (0..2_000) |_| {
        if (try b.run(.{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = 200 } }) == .ok) break;
        sys.sleepMs(1);
    } else return error.TestUnexpectedResult;
}

test "a stop, a restore and a drop asked again by the engine started next, which end the helper and fail, say the computer stopped" {
    const Case = enum { stop, restore, drop };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        // The lease of the helper the engine before started: nothing in this driver watches it.
        var l = try b.leaseOf(1);
        l.generation = 3;
        l.run = true;
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
        try lease_mod.write(dir, &l);
        const row = b.computerRow(0);
        row.helper_gen = 3;
        row.state = switch (case) {
            .stop => .stopping,
            .restore => .restoring,
            .drop => .dropping,
        };
        b.driver.driver().setView(b.world.view());
        try testing.expect(b.driver.watching(1) == null);
        b.sink.setLive(&.{cid(1)});
        const outcome = switch (case) {
            .stop, .drop => outcome: {
                try sys.chmod(dir, 0o500);
                defer sys.chmod(dir, 0o700) catch |err| switch (err) {
                    else => {},
                };
                break :outcome try b.run(if (case == .stop) .{ .stop_computer = .{ .computer = cid(1) } } else .{ .drop_computer = .{ .computer = cid(1) } });
            },
            .restore => outcome: {
                try writeCheckpoints(dir, 4);
                try testing.expectEqual(ok, try b.run(checkpointOf(5, .before_restore)));
                try lockDisk(dir);
                try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .running, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = 4 } });
                var again = rowOf(.{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = 4 } });
                again.op = @fromBackingInt(70);
                break :outcome try b.runRow(&again);
            },
        };
        try testing.expect(outcome == .failed);
        try testing.expect(!f.isUp());
        try testing.expectEqual(@as(?u32, 3), b.seen.exitOf(1));
    }
}

test "a stop and a restore asked again say the exit of the generation the engine takes, and of the lease's when it says none" {
    const Case = enum {
        /// The restore's first try wrote its own generation in the lease; the engine has the one
        /// before.
        restore,
        /// The engine's state is not at hand.
        stop,
    };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .start_timeout_ms = 200 });
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        var l = try b.leaseOf(1);
        l.generation = 4;
        l.run = true;
        l.disk = 71;
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
        try lease_mod.write(dir, &l);
        const row = b.computerRow(0);
        row.helper_gen = 3;
        row.state = if (case == .restore) .restoring else .stopping;
        b.driver.driver().setView(b.world.view());
        b.sink.setLive(&.{cid(1)});
        switch (case) {
            .restore => {
                try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .running, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = 4 } });
                const again: EffectRow = .{ .id = @fromBackingInt(71), .op = @fromBackingInt(70), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = 4 } } };
                // Its swap ran; the helper it starts then does not come, and the exit that counts is
                // of the generation the swap gave.
                try testing.expectEqual(ok, try b.runRow(&again));
                try testing.expect(b.seen.exited(1, 4));
            },
            .stop => {
                b.driver.driver().setView(null);
                try sys.chmod(dir, 0o500);
                defer sys.chmod(dir, 0o700) catch |err| switch (err) {
                    else => {},
                };
                try testing.expectEqual(failed, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
                try testing.expect(b.seen.exited(1, 4));
            },
        }
        try testing.expect(!f.isUp());
    }
}

/// Computer 1 runs with the helper `f`, of generation `gen`, as an engine that starts again finds it.
fn runsAgain(b: *Bench, gen: u32) void {
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = gen;
    b.driver.driver().setView(b.world.view());
}

fn openPreview(b: *Bench, port: u64, gen: u32) !Outcome {
    return b.run(.{ .open_port = .{ .port = @fromBackingInt(port), .computer = cid(1), .guest_port = 0, .host_port = 20001, .kind = .preview, .helper_gen = gen } });
}

fn closePreview(b: *Bench, port: u64, op: u64) !Outcome {
    try b.world.operation(op, .{ .close_port = .{ .port = @fromBackingInt(port), .computer = cid(1), .port_finished = false, .helper_gen = 1, .must = false } });
    return b.runRow(&.{ .id = @fromBackingInt(op), .op = @fromBackingInt(op), .effect = .{ .close_port = .{ .port = @fromBackingInt(port) } } });
}

fn keyOfPreview(b: *Bench, computer: u64, port: u64) !api.PreviewKey {
    const d = b.driver.driver();
    const key_fn = d.preview_key_fn orelse return error.TestUnexpectedResult;
    return key_fn(d.ctx, cid(computer), @fromBackingInt(port));
}

fn expectKey(want: []const u8, got: api.PreviewKey) !void {
    switch (got) {
        .key => |*key| try testing.expectEqualStrings(want, key.slice()),
        .none, .forgotten => return error.TestUnexpectedResult,
    }
}

test "a preview opens behind its helper's key, which the driver holds until the preview is closed" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 500 });
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    runsAgain(&b, 1);
    try testing.expectEqual(api.PreviewKey.forgotten, try keyOfPreview(&b, 1, 7));

    try testing.expectEqual(ok, try openPreview(&b, 7, 1));
    try testing.expectEqual(.{ @as(u16, 0), @as(u16, 20001), @as(u64, 1) }, f.forward);
    try testing.expectEqual(@as(usize, 1), f.asked(.open_keyed_preview));
    try testing.expectEqual(@as(usize, 0), f.asked(.open_preview));
    try expectKey(f.preview_key, try keyOfPreview(&b, 1, 7));
    // Another port, and another computer, have none of it.
    try testing.expectEqual(api.PreviewKey.forgotten, try keyOfPreview(&b, 1, 8));
    try testing.expectEqual(api.PreviewKey.forgotten, try keyOfPreview(&b, 2, 7));

    // A stop its helper sat out: watched again, it has its preview open still.
    f.ignores_stop = true;
    try testing.expect(try b.run(.{ .stop_computer = .{ .computer = cid(1) } }) != .ok);
    try testing.expectEqual(@as(?u32, 1), b.driver.watching(1));
    try expectKey(f.preview_key, try keyOfPreview(&b, 1, 7));

    // A close the helper did not carry out leaves the port open: its key is still the one.
    f.close_port_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try closePreview(&b, 7, 80));
    try expectKey(f.preview_key, try keyOfPreview(&b, 1, 7));
    // The close of another port is not this one's.
    f.close_port_reply = .ok;
    try testing.expectEqual(ok, try closePreview(&b, 6, 81));
    try expectKey(f.preview_key, try keyOfPreview(&b, 1, 7));
    try testing.expectEqual(ok, try closePreview(&b, 7, 82));
    try testing.expectEqual(api.PreviewKey.forgotten, try keyOfPreview(&b, 1, 7));

    // A helper of a later generation has opened nothing.
    try testing.expectEqual(ok, try openPreview(&b, 9, 1));
    try expectKey(f.preview_key, try keyOfPreview(&b, 1, 9));
    runsAgain(&b, 2);
    try testing.expectEqual(api.PreviewKey.forgotten, try keyOfPreview(&b, 1, 9));
}

test "an engine that started again has forgotten a preview's key, and has the same one when it opens it again" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    runsAgain(&b, 1);
    try testing.expectEqual(ok, try openPreview(&b, 7, 1));
    try expectKey(f.preview_key, try keyOfPreview(&b, 1, 7));

    const config = b.driver.config;
    b.driver.driver().setView(null);
    b.driver.driver().attach(null);
    b.driver.deinit();
    b.driver = try HelperDriver.init(testing.allocator, config);
    b.driver.driver().attach(b.sink);
    runsAgain(&b, 1);
    try testing.expectEqual(api.PreviewKey.forgotten, try keyOfPreview(&b, 1, 7));
    // The open it was asking when it stopped, asked again.
    try testing.expectEqual(ok, try openPreview(&b, 7, 1));
    try expectKey(f.preview_key, try keyOfPreview(&b, 1, 7));
}

test "a preview is asked for without a key only of a helper that says it knows none" {
    const Case = enum { older, older_refuses, refused, failed, lost, no_key };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .cmd_timeout_ms = 300 });
        defer b.deinit();
        try b.setUp(1, "main", .open);
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        runsAgain(&b, 1);
        switch (case) {
            .older => f.knows_preview_keys = false,
            .older_refuses => {
                f.knows_preview_keys = false;
                f.open_port_reply = .{ .err = .{ .code = .refused } };
            },
            .refused => f.open_port_reply = .{ .err = .{ .code = .refused } },
            .failed => f.open_port_reply = .{ .err = .{ .code = .failed } },
            .lost => f.loses_preview_key = true,
            .no_key => f.preview_key = "5e5e",
        }
        const want: Outcome = switch (case) {
            .older => ok,
            .older_refuses, .refused => .{ .failed = .port_busy },
            .failed, .lost, .no_key => .gave_up,
        };
        try testing.expectEqual(want, try openPreview(&b, 7, 1));
        try testing.expectEqual(@as(usize, 1), f.asked(.open_keyed_preview));
        const keyless: usize = switch (case) {
            .older, .older_refuses => 1,
            .refused, .failed, .lost, .no_key => 0,
        };
        try testing.expectEqual(keyless, f.asked(.open_preview));
        const key: api.PreviewKey = switch (case) {
            .older => .none,
            .older_refuses, .refused, .failed, .lost, .no_key => .forgotten,
        };
        try testing.expectEqual(key, try keyOfPreview(&b, 1, 7));
    }
}

test "a preview whose key the driver has no place to keep gives up, so that the engine closes it" {
    for ([_]bool{ true, false }) |knows_keys| {
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        try b.setUp(1, "main", .open);
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        f.knows_preview_keys = knows_keys;
        // No helper is watched yet, then one of another generation.
        try testing.expectEqual(Outcome.gave_up, try openPreview(&b, 7, 1));
        runsAgain(&b, 2);
        try testing.expectEqual(Outcome.gave_up, try openPreview(&b, 8, 1));
        try testing.expectEqual(api.PreviewKey.forgotten, try keyOfPreview(&b, 1, 8));
    }
}

test "the line of a stale computer is closed as it comes, for as long as its helper runs" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 5_000, .lifeline_retry_ms = 5 });
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    // Its gvproxy starts again on the lease that is too wide, each time it is ended.
    f.ignores_stop = true;
    b.driver.driver().setView(null);
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    // The mark and the stop end a line each: those that come after are ended for the mark alone.
    try testing.expect(f.linesEnded(6, 2_500) >= 6);
    try testing.expect(b.driver.leaseStale(1));
}

test "a lifeline refused to an ask sent before a cut does not count for the cut" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 5_000, .lifeline_retry_ms = 5 });
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    // Taken back while its gvproxy starts again: its first refusal takes long to come.
    f.refuse_lifelines = 1;
    f.delay_lifeline_ms = 400;
    f.apply_reply = .{ .err = .{ .code = .failed } };
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.sink.setLive(&.{cid(1)});
    b.driver.driver().setView(b.world.view());
    try waitSeen(b.sink, &b.seen, isReached);
    try f.waitSent(.lifeline, 1);
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    // What the helper gave next is of a gvproxy that may be of before the narrowing.
    try testing.expectEqual(@as(usize, 1), f.linesEnded(1, 0));
}

test "a helper too slow to hand over its lifeline is asked for it less and less often, and is not said to be back" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    f.delay_lifeline_ms = 400;
    b.driver.config.cmd_timeout_ms = 200;
    b.driver.config.lifeline_retry_ms = 20;
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.sink.setLive(&.{cid(1)});
    b.driver.driver().setView(b.world.view());
    sys.sleepMs(4_000);
    // Each asks for 200 ms; the pauses between them are 20, 40, 80, 160, 320, 640 and 1280 ms. At
    // one pause for all there would be 18.
    const asked = f.asked(.lifeline);
    errdefer std.debug.print("asked {d} times\n", .{asked});
    try testing.expect(asked >= 2 and asked <= 11);
    try waitSeen(b.sink, &b.seen, isReached);
    try testing.expectEqual(@as(usize, 1), b.seen.listened(1));
}

test "a helper slow over one answer after another is not said to be back after each" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 500 });
    defer b.deinit();
    var f: Fake = undefined;
    b.sink.setLive(&.{cid(1)});
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    f.delay_answer_ms = 800;
    for (0..3) |_| {
        try testing.expectEqual(.gave_up, try b.run(answerOf(1)));
        // It answers a ping in between, and is asked again.
        sys.sleepMs(100);
    }
    // Each was asked: the fake counts one once its time over it passed.
    for (0..5_000) |_| {
        if (f.asked(.answer) == 3) break;
        sys.sleepMs(1);
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), b.seen.listened(1));
}

test "a start asked again while the helper the engine before started still boots holds that helper's lifeline" {
    var b: Bench = undefined;
    try b.make(.{ .lifeline_retry_ms = 10 });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    f.waiting_statuses = 3;
    b.computerRow(0).state = .starting;
    var l = try b.leaseOf(1);
    l.generation = 1;
    l.run = true;
    var dir_buf: sys.PathBuf = undefined;
    try lease_mod.write(try computerDir(&dir_buf, b.tmp.path(), 1), &l);
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 0));
    f.apply_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    try testing.expectEqual(@as(usize, 1), f.linesEnded(1, 1_500));
}

test "a start and a stop are done soon after their helper is, however rarely a wait may look" {
    var b: Bench = undefined;
    const poll_ms = 10_000;
    try b.make(.{ .poll_ms = poll_ms });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    // The looks of the wait for its boot, and one at least for its end: one of them asleep for
    // `poll_ms` is too long.
    f.waiting_statuses = 3;
    f.delay_stop_ms = 20;
    b.computerRow(0).state = .starting;
    var l = try b.leaseOf(1);
    l.generation = 1;
    l.run = true;
    var dir_buf: sys.PathBuf = undefined;
    try lease_mod.write(try computerDir(&dir_buf, b.tmp.path(), 1), &l);
    const asked = try sys.tryAwakeNs();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    // The engine had its lifeline from the helper meanwhile, which takes a wait of its own.
    try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 0));
    b.computerRow(0).state = .stopping;
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    try testing.expect(try sys.tryAwakeNs() - asked < poll_ms * std.time.ns_per_ms);
}

test "a wait on a helper that takes long to boot looks less and less often" {
    var b: Bench = undefined;
    try b.make(.{ .poll_ms = 50 });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    b.computerRow(0).state = .starting;
    var l = try b.leaseOf(1);
    l.generation = 1;
    l.run = true;
    var dir_buf: sys.PathBuf = undefined;
    try lease_mod.write(try computerDir(&dir_buf, b.tmp.path(), 1), &l);
    f.booted_at_ns = try sys.tryAwakeNs() + 400 * std.time.ns_per_ms;
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    // At a look each millisecond there would be hundreds; sleeping an eighth of what it waited, about 40.
    const asked = f.asked(.status);
    errdefer std.debug.print("asked {d} times\n", .{asked});
    try testing.expect(asked <= 80);
}

test "a cut the monitor makes is waited for no longer than it takes, however rarely a wait may look" {
    var b: Bench = undefined;
    const poll_ms = 10_000;
    try b.make(.{ .cmd_timeout_ms = 5_000, .lifeline_retry_ms = 5, .poll_ms = poll_ms });
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    // The monitor asks for its lifeline while the narrowing fails: the cut is the monitor's to make.
    f.refuse_lifelines = 1;
    f.delay_lifeline_ms = 400;
    f.apply_reply = .{ .err = .{ .code = .failed } };
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.sink.setLive(&.{cid(1)});
    b.driver.driver().setView(b.world.view());
    try waitSeen(b.sink, &b.seen, isReached);
    try f.waitSent(.lifeline, 1);
    const begun = try sys.tryAwakeNs();
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    try testing.expectEqual(@as(usize, 1), f.linesEnded(1, 0));
    try testing.expect(try msSince(begun) < poll_ms / 2);
}

/// The process number a script wrote in `path`; null while it has not written it whole.
fn writtenPid(path: [:0]const u8) !?c.pid_t {
    const text = readAll(path) catch |err| switch (err) {
        error.NotFound => return null,
        else => |e| return e,
    };
    defer testing.allocator.free(text);
    if (!std.mem.endsWith(u8, text, "\n")) return null;
    return try std.fmt.parseInt(c.pid_t, text[0 .. text.len - 1], 10);
}

test "a start given up before its helper took the computer ends that helper" {
    var b: Bench = undefined;
    try b.make(.{ .start_timeout_ms = 300 });
    defer b.deinit();
    // A helper that comes to nothing, and ends by itself long after.
    var bin_buf: sys.PathBuf = undefined;
    var pid_buf: sys.PathBuf = undefined;
    const pid_file = try b.tmp.sub(&pid_buf, "helper.pid");
    var text_buf: [sys.path_max + 64]u8 = undefined;
    try writeTestFile(b.tmp.path(), "late-helper", try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho $$ > '{s}'\nexec sleep 30\n", .{pid_file}), 0o700);
    b.driver.config.helper_bin = try b.tmp.sub(&bin_buf, "late-helper");
    try b.setUp(1, "main", .limited);
    b.computerRow(0).state = .starting;
    try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    // It may have been ended before it wrote its number, on a busy computer: one that was not ended
    // writes it a moment later.
    const pid = for (0..200) |_| {
        if (try writtenPid(pid_file)) |pid| break pid;
        sys.sleepMs(10);
    } else return;
    const lives = c.kill(pid, @fromBackingInt(0)) == 0;
    if (lives) _ = c.kill(pid, c.SIG.KILL);
    try testing.expect(!lives);
}

fn waitFor(ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) !void {
    var wait: Wait = .upTo(hang_ms);
    while (!done(ctx)) if (!wait.more()) return error.TestUnexpectedResult;
}

fn statusAsked(f: *Fake) bool {
    return f.asked(.status_why) >= 1;
}

/// No effect is under way: what comes after its result was done too.
fn idle(d: *HelperDriver) bool {
    d.mutex.lock();
    defer d.mutex.unlock();
    for (d.busy) |e| if (e != null) return false;
    return true;
}

/// The helper of computer 1 answered its last `status`, and is not to be asked another.
fn asksNothing(d: *HelperDriver) bool {
    d.watch_mutex.lock();
    defer d.watch_mutex.unlock();
    for (&d.watched) |*w| if (w.used and w.computer == 1) return !w.look and !w.asked;
    return false;
}

const resume_1: core.Effect = .{ .resume_computer = .{ .computer = @fromBackingInt(1) } };

test "a computer its helper paused for a full disk is seen paused, with why" {
    for ([_]struct { []const u8, ?api.PauseCause, bool }{
        .{ "no_space", .disk_full, false },
        .{ "failed", .disk_failed, false },
        // A newer helper's word for it.
        .{ "worn_out", .disk_failed, false },
        // An older helper names none, and is asked `status` once it refused to say why.
        .{ "no_space", null, true },
    }) |case| {
        const fault, const cause, const older = case;
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        var f: Fake = undefined;
        try runFake(&b, &f, 1, "main");
        defer f.stop();
        {
            f.mutex.lock();
            defer f.mutex.unlock();
            f.says_no_why = older;
        }
        b.sink.setLive(&.{cid(1)});
        try waitFor(&f, statusAsked);
        try testing.expect(b.seen.pausedOf(1) == null);
        f.pauseForFault(fault);
        try waitSeen(b.sink, &b.seen, isPaused);
        const p = b.seen.pausedOf(1) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(core.input.ComputerPaused{ .computer = cid(1), .helper_gen = 1, .cause = cause }, p);
        if (older) try testing.expect(f.asked(.status) > 0);
    }
}

test "a computer paused while no engine was there is seen paused by the next one" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    // The engine ends, and the disk fills before the next one starts.
    const config = b.driver.config;
    b.driver.driver().setView(null);
    b.driver.driver().attach(null);
    b.driver.deinit();
    b.driver = try HelperDriver.init(testing.allocator, config);
    f.pauseForFault("no_space");
    b.driver.driver().attach(b.sink);
    b.driver.driver().setView(b.world.view());
    try waitSeen(b.sink, &b.seen, isPaused);
    try testing.expectEqual(api.PauseCause.disk_full, (b.seen.pausedOf(1) orelse return error.TestUnexpectedResult).cause);
}

test "a pause whose answer is lost, though it was done, is seen" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    try waitFor(&f, statusAsked);
    f.loses_pause = true;
    try testing.expectEqual(.gave_up, try b.run(.{ .pause_computer = .{ .computer = cid(1) } }));
    b.seen = .{};
    try waitSeen(b.sink, &b.seen, isPaused);
    try testing.expectEqual(null, (b.seen.pausedOf(1) orelse return error.TestUnexpectedResult).cause);
}

test "a status older than a resume changes nothing, and is asked again" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    try waitFor(&f, statusAsked);
    // The helper answers that the computer is paused, and the answer is on its way as a resume is
    // asked and done.
    {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.holds_status = true;
    }
    f.pauseForFault("no_space");
    try waitFor(&f, Fake.holdsAnswer);
    const before = f.asked(.status_why);
    try testing.expectEqual(ok, try b.run(resume_1));
    try testing.expectEqual(before, f.asked(.status_why));
    try f.sendHeld();
    const Again = struct { f: *Fake, before: usize };
    try waitFor(Again{ .f = &f, .before = before }, struct {
        fn done(a: Again) bool {
            return a.f.asked(.status_why) > a.before;
        }
    }.done);
    try testing.expectEqual(ok, try b.run(.{ .pause_computer = .{ .computer = cid(1) } }));
    try waitSeen(b.sink, &b.seen, isPaused);
    // Paused by you, and not for the disk: the answer from before the resume was never told.
    for (b.seen.all()) |o| switch (o) {
        .computer_paused => |p| try testing.expectEqual(null, p.cause),
        else => {},
    };
}

test "a pause that no thread took has the helper asked again, after its result" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    try waitFor(&f, statusAsked);
    // The engine took a pause of yours, and the disk fills before the driver is handed it: the
    // engine lets go of what the helper says, since the pause holds the computer.
    f.pauseForFault("no_space");
    try waitFor(b.driver, idle);
    try waitSeen(b.sink, &b.seen, isPaused);
    try waitFor(b.driver, asksNothing);
    while (b.sink.take()) |_| {}
    b.seen = .{};
    const row = rowOf(.{ .pause_computer = .{ .computer = cid(1) } });
    const gpa = b.driver.gpa;
    b.driver.gpa = testing.failing_allocator;
    b.driver.driver().issue(&row, b.sink);
    b.driver.gpa = gpa;
    // The failure puts the row back to running: only a pause seen after it shows it paused.
    switch (b.sink.take() orelse return error.TestUnexpectedResult) {
        .driver => |d| try testing.expectEqual(Outcome{ .failed = .failed }, d.outcome),
        .observation, .said => return error.TestUnexpectedResult,
    }
    try waitSeen(b.sink, &b.seen, isPaused);
}

test "no status is asked while a resume is out, and one is asked once it is answered" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    b.sink.setLive(&.{cid(1)});
    try waitFor(&f, statusAsked);
    f.pauseForFault("no_space");
    try waitSeen(b.sink, &b.seen, isPaused);
    // The connection, the start's end and the pause each had it asked: the last answer is in too.
    const Port = struct {
        fn at(comptime port: u64) fn (*const Seen) bool {
            return struct {
                fn has(s: *const Seen) bool {
                    for (s.all()) |o| switch (o) {
                        .port_finished => |p| if (@backingInt(p.port) == port) return true,
                        else => {},
                    };
                    return false;
                }
            }.has;
        }
    };
    try waitFor(b.driver, idle);
    try f.emit(.{ .port_finished = .{ .port_id = 49 } });
    try waitSeen(b.sink, &b.seen, Port.at(49));
    try waitFor(b.driver, asksNothing);
    while (b.sink.take()) |_| {}
    b.seen = .{};
    {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.holds_resume = true;
    }
    const before = f.asked(.status_why);
    const row = rowOf(resume_1);
    b.driver.driver().issue(&row, b.sink);
    try waitFor(&f, Fake.holdsAnswer);
    // The computer runs, and its disk is full again at once, before the resume is answered.
    f.pauseForFault("no_space");
    const Looks = struct { d: *HelperDriver };
    try waitFor(Looks{ .d = b.driver }, struct {
        fn done(l: Looks) bool {
            l.d.watch_mutex.lock();
            defer l.d.watch_mutex.unlock();
            const w = for (&l.d.watched) |*w| {
                if (w.used and w.computer == 1) break w;
            } else return false;
            return w.look and w.resume_out;
        }
    }.done);
    // Two whole turns of the monitor, each woken and ended by a line of the helper's.
    for (0..2) |n| {
        try f.emit(.{ .port_finished = .{ .port_id = 50 + n } });
        try if (n == 0) waitSeen(b.sink, &b.seen, Port.at(50)) else waitSeen(b.sink, &b.seen, Port.at(51));
    }
    try testing.expectEqual(before, f.asked(.status_why));
    try testing.expect(b.seen.pausedOf(1) == null);
    try f.sendHeld();
    try waitSeen(b.sink, &b.seen, isPaused);
    try testing.expectEqual(api.PauseCause.disk_full, (b.seen.pausedOf(1) orelse return error.TestUnexpectedResult).cause);
}

test "a secret being attached when a start or a restore is asked is in the computer once both are done, and one that is refused is not" {
    if (!spawns_helpers) return error.SkipZigTest;
    const Case = enum { start, start_refused, restore, restore_refused };
    for (std.enums.values(Case)) |case| {
        const restores = case == .restore or case == .restore_refused;
        const refused = case == .start_refused or case == .restore_refused;
        var b: Bench = undefined;
        try b.make(.{ .workers = engine_workers });
        defer b.deinit();
        var script_buf: sys.PathBuf = undefined;
        const script = try b.tmp.sub(&script_buf, "ravine-helper");
        var text_buf: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" > {s}/args\nexit 0\n", .{b.tmp.path()});
        try writeTestFile(b.tmp.path(), "ravine-helper", text, 0o700);
        b.driver.config.helper_bin = script;
        try b.setUp(1, "main", .limited);
        try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
        // The engine holds no value of it: the attach is refused.
        if (refused) b.world.n_values = 0;
        b.sink.setLive(&.{cid(1)});
        var args_buf: sys.PathBuf = undefined;
        const args_path = try b.tmp.sub(&args_buf, "args");
        var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = args_path, .needs_generation = true };
        try f.loop();
        defer f.stop();
        if (restores) {
            for ([_]u64{ 4, 5 }) |n| try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(n), .label = null, .trigger = .asked } }));
            b.computerRow(0).state = .starting;
            b.computerRow(0).helper_gen = 1;
            try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
        }
        // `ravine secrets attach` returned, and what comes next is asked at once.
        const change: api.Attach = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") };
        const attach: EffectRow = .{ .id = @fromBackingInt(71), .op = @fromBackingInt(71), .effect = .{ .attach_secret = .{ .change = change, .epoch = 2 } } };
        try b.world.operation(71, .{ .attach_secret = .{ .change = change, .epoch = 2 } });
        b.driver.driver().issue(&attach, b.sink);
        const gen: u32 = if (restores) 2 else 1;
        b.computerRow(0).state = if (restores) .restoring else .starting;
        b.computerRow(0).helper_gen = gen;
        if (restores) try b.world.operation(90, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .running, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = gen } });
        const next: EffectRow = .{ .id = @fromBackingInt(90), .op = @fromBackingInt(90), .effect = if (restores)
            .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = gen } }
        else
            .{ .start_computer = .{ .computer = cid(1), .helper_gen = gen, .policy_epoch = 1 } } };
        b.driver.driver().issue(&next, b.sink);
        const said = try b.outcomesOf(&.{ attach, next });
        try testing.expectEqual(if (refused) failed else ok, said[0]);
        try testing.expectEqual(ok, said[1]);
        try testing.expect(f.isUp());
        try testing.expectEqual(!refused, (try b.leaseOf(1)).attaches(9));
        // A restore's was handed to the helper of before too.
        const handed: usize = if (refused) 0 else if (restores) 2 else 1;
        try testing.expectEqual(handed, f.asked(.attach_secret));
    }
}

test "a computer being restored is watched by the engine that starts, until its swap began" {
    const Case = enum { save_not_taken, swap_not_begun, swap_begun };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        var l = try b.leaseOf(1);
        l.generation = 3;
        l.run = true;
        if (case == .swap_begun) l.disk = 70;
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
        try lease_mod.write(dir, &l);
        try writeCheckpoints(dir, 4);
        b.sink.setLive(&.{cid(1)});
        const row = b.computerRow(0);
        row.helper_gen = 3;
        row.state = .restoring;
        try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .running, .save = .{ .checkpoint = @fromBackingInt(5), .taken = case != .save_not_taken }, .helper_gen = 3 } });
        // The engine that starts takes back the helpers of the computers it holds.
        b.driver.driver().setView(b.world.view());
        try testing.expectEqual(case != .swap_begun, b.driver.watching(1) != null);
        if (case == .swap_begun) continue;
        // The restore ends with nothing changed, so the computer runs on; then it powers off.
        f.checkpoint_reply = .{ .err = .{ .code = .failed } };
        try testing.expectEqual(failed, try b.runRow(&b.world.state.operations.items[0].effectRow()));
        try testing.expect(f.isUp());
        row.state = .running;
        f.goDown();
        try waitSeen(b.sink, &b.seen, struct {
            fn gone(s: *const Seen) bool {
                return s.exited(1, 3);
            }
        }.gone);
    }
}

test "the engines of two data folders name the helpers of their computers apart, and one stops none of the other's" {
    for ([_]helper.LaunchMode{ .launchd, .systemd_scope }) |mode| {
        var said: [2][]u8 = undefined;
        var n: usize = 0;
        defer for (said[0..n]) |text| testing.allocator.free(text);
        for (0..2) |_| {
            var b: Bench = undefined;
            try b.make(.{ .launch_mode = mode, .runtime_dir = "/run/user/4242" });
            defer b.deinit();
            var tool_buf: sys.PathBuf = undefined;
            const tool = try b.tmp.sub(&tool_buf, "tool");
            var text_buf: [512]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" >> {s}/tool.log\nexit 0\n", .{b.tmp.path()});
            try writeTestFile(b.tmp.path(), "tool", text, 0o700);
            b.driver.config.launchctl_path = tool;
            b.driver.config.systemctl_path = tool;
            // Each folder counts its computers from 1. What is left of a helper that is gone is let go of.
            try b.setUp(1, "main", .limited);
            try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
            var log_buf: sys.PathBuf = undefined;
            said[n] = try readAll(try b.tmp.sub(&log_buf, "tool.log"));
            n += 1;
        }
        for (said) |text| try testing.expect(holds(text, "0000000000000001"));
        try testing.expect(!std.mem.eql(u8, said[0], said[1]));
    }
}

test "a helper no job or scope of its folder's name holds, as one an older engine started, is killed when it ignores stop" {
    if (!spawns_helpers) return error.SkipZigTest;
    for ([_]helper.LaunchMode{ .launchd, .systemd_scope }) |mode| {
        var b: Bench = undefined;
        try b.make(.{ .launch_mode = mode, .cmd_timeout_ms = 200, .runtime_dir = "/run/user/4242" });
        defer b.deinit();
        var tool_buf: sys.PathBuf = undefined;
        const tool = try b.tmp.sub(&tool_buf, "tool");
        // Neither knows a job or a unit of the name it is asked of.
        try writeTestFile(b.tmp.path(), "tool", "#!/bin/sh\nexit 5\n", 0o700);
        b.driver.config.launchctl_path = tool;
        b.driver.config.systemctl_path = tool;
        try b.setUp(1, "main", .limited);
        const h = try Stubborn.start(b.tmp.path(), 1);
        var gone = false;
        defer if (!gone) h.end();
        b.computerRow(0).state = .running;
        b.computerRow(0).helper_gen = 1;
        b.driver.driver().setView(b.world.view());
        try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
        gone = true;
        try testing.expectEqual(@as(u32, 9), ((try h.ended()) orelse return error.TestUnexpectedResult).signal);
    }
}

test "an import into a computer whose helper is gone does not wait for its SSH" {
    var b: Bench = undefined;
    try b.make(.{ .workers = 1 });
    defer b.deinit();
    try b.setUp(1, "main", .open);
    // As after the machine lost power: the row says running, and no helper is there.
    b.computerRow(0).state = .running;
    var src_buf: sys.PathBuf = undefined;
    const src = try importSource(&b, &src_buf);
    var script_buf: sys.PathBuf = undefined;
    const script = try refusedSsh(&b, &script_buf);
    var dir_buf: sys.PathBuf = undefined;
    b.driver.config.import_guest = .{ .ssh = .{ .ssh_path = script, .ravine = "/usr/local/bin/ravine", .dir = try computerDir(&dir_buf, b.tmp.path(), 1), .computer = 1, .user = "ravine" } };
    b.driver.config.import_excludes_home = .none;
    b.driver.config.import_ssh_retry_ms = 1;
    b.driver.config.import_ssh_wait_ms = 2_000;
    const row = rowOf(try importOf(src));
    b.driver.driver().issue(&row, b.sink);
    try testing.expectEqual(Outcome{ .failed = .failed }, (try b.resultOf(&row)).outcome);
    // One try to see that it does not answer, and the import's own session.
    try testing.expectEqual(@as(usize, 2), try countTries(&b));
}

test "a restore of a computer that ran is not gone on with by a later engine, which knows nothing of what it did since its save" {
    const Case = enum { save_asked_again, swap_asked_again, swap_begun, was_stopped };
    for (std.enums.values(Case)) |case| for ([_]bool{ true, false }) |up| {
        errdefer std.debug.print("case: {t}, up: {}\n", .{ case, up });
        var b: Bench = undefined;
        try b.make(.{ .start_timeout_ms = 200 });
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
        try guestWrites(dir, 0x44);
        try testing.expectEqual(ok, try b.run(checkpointOf(4, .asked)));
        // 14:00. The restore's save is made, and the engine ends.
        try guestWrites(dir, 0x55);
        try testing.expectEqual(ok, try b.run(checkpointOf(5, .before_restore)));
        b.driver.driver().setView(null);
        b.driver.driver().attach(null);
        const config = b.driver.config;
        b.driver.deinit();
        b.driver = try HelperDriver.init(testing.allocator, config);
        b.driver.driver().attach(b.sink);
        const goes_on = case == .swap_begun or case == .was_stopped;
        // The computer works on until 18:00, when the next engine starts. One whose swap began was
        // stopped by then, as one that did not run.
        if (!goes_on) try guestWrites(dir, 0x66);
        if (goes_on and up) continue;
        b.sink.setLive(&.{cid(1)});
        b.computerRow(0).state = .restoring;
        b.computerRow(0).helper_gen = 3;
        try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = if (case == .was_stopped) .stopped else .running, .save = .{ .checkpoint = @fromBackingInt(5), .taken = case != .save_asked_again }, .helper_gen = 4 } });
        var l = try b.leaseOf(1);
        l.generation = 3;
        try lease_mod.write(dir, &l);
        if (case == .swap_begun) try helper.markRestore(dir, 70, 5);
        var f: Fake = undefined;
        if (up) try b.fake(&f, 1);
        defer if (up) f.stop();
        b.driver.driver().setView(b.world.view());
        const said = try b.runRow(&b.world.state.operations.items[0].effectRow());
        if (goes_on) {
            try testing.expectEqual(ok, said);
            try testing.expectEqual(@as(u8, 0x44), try firstByte(dir));
            continue;
        }
        try testing.expectEqual(failed, said);
        try testing.expectEqual(@as(u8, 0x66), try firstByte(dir));
        if (up) try testing.expect(f.isUp());
        // One that is off is said to be.
        if (!up and !b.seen.exited(1, 3)) try waitSeen(b.sink, &b.seen, struct {
            fn gone(s: *const Seen) bool {
                return s.exited(1, 3);
            }
        }.gone);
    };
}

test "a computer whose network you closed as the engine ended has it cut by the next engine, and runs on, closed" {
    const Case = enum { closed, detached, deleted, reaches_neither };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .lifeline_retry_ms = 10 });
        defer b.deinit();
        try b.setUp(1, "main", .open);
        try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        b.sink.setLive(&.{cid(1)});
        const change: api.Attach = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") };
        try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = change, .epoch = 1 } }));
        // What you asked is in the engine's log, and it ended before the lease held it.
        const row = b.computerRow(0);
        row.state = .running;
        row.helper_gen = 1;
        try b.world.state.computer_marks.append(core.ComputerMark.init(cid(1)));
        switch (case) {
            .closed, .reaches_neither => {
                try b.world.attach(9, 1);
                row.network_mode = .closed;
                row.policy_epoch = 5;
                b.world.state.computer_marks.items[0].last_narrowing = 5;
                try b.world.operation(70, .{ .set_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 5, .narrowing = true } });
            },
            .detached => try b.world.operation(70, .{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = 5, .narrowing = true } }),
            .deleted => {
                var holders: @FieldType(core.effects.DeleteSecret, "holders") = .{};
                try holders.append(cid(1));
                try b.world.operation(70, .{ .delete_secret = .{ .secret = @fromBackingInt(9), .holders = holders } });
            },
        }
        b.driver.driver().setView(b.world.view());
        // Each network stack the helper starts is ended, and the helper is not.
        var waited_us: u64 = 0;
        while (f.linesEnded(2, 0) < 2 and f.isUp() and waited_us < 5_000_000) : (waited_us += 500) sleepUs(500);
        try testing.expect(f.isUp());
        try testing.expectEqual(@as(usize, 0), f.asked(.stop));
        try testing.expect(f.linesEnded(2, 0) >= 2);
        // The engine hands out what was under way.
        const op = b.world.state.operations.items[0].effectRow();
        if (case == .reaches_neither) {
            f.apply_reply = .{ .err = .{ .code = .failed } };
            try lockFolder(&b, 1, true);
            defer lockFolder(&b, 1, false) catch |err| std.debug.panic("{t}", .{err});
            try testing.expectEqual(failed, try b.runRow(&op));
            try testing.expect(stopsRunning(&f));
            continue;
        }
        try testing.expectEqual(ok, try b.runRow(&op));
        try testing.expect(!b.driver.leaseStale(1));
        const l = try b.leaseOf(1);
        try testing.expect(if (case == .closed) l.policy.mode == .closed and l.policy.epoch == 5 else !l.attaches(9));
        // The next network stack stays.
        const ended = f.linesEnded(std.math.maxInt(usize), 0);
        try testing.expect(f.linesGiven(ended + 1, 5_000) > ended);
        try testing.expectEqual(ended, f.linesEnded(ended + 1, 60));
        try testing.expect(f.isUp());
        try testing.expectEqual(@as(usize, 0), f.asked(.stop));
    }
}

test "a computer being forked is closed, stopped and handed a secret meanwhile, and its fork is made all the same" {
    const Case = enum { closed, secret, stopped };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .fork_timeout_ms = kept_ms, .workers = engine_workers });
        defer b.deinit();
        try b.setUp(1, "main", .open);
        try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
        try testing.expectEqual(ok, try b.run(checkpointOf(7, .asked)));
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        b.computerRow(0).state = .starting;
        try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
        b.computerRow(0).state = .running;
        b.computerRow(0).helper_gen = 1;
        b.sink.setLive(&.{ cid(1), cid(20) });
        // The helper is at the fork, which reads its whole disk.
        f.keep(.fork);
        const fork = rowOf(try forkOf(&b, 1, 20));
        b.driver.driver().issue(&fork, b.sink);
        try f.waitSent(.fork, 1);
        try testing.expectEqual(ok, try b.run(switch (case) {
            .closed => .{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } },
            .secret => .{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } },
            .stopped => .{ .stop_computer = .{ .computer = cid(1) } },
        }));
        switch (case) {
            .closed => try testing.expectEqual(lease_mod.Mode.closed, f.policy.?.mode),
            .secret => try testing.expect(f.secret_len > 0),
            // Its helper is gone in the middle of the fork: the fork is made from the stopped disk.
            .stopped => try testing.expect(!f.isUp()),
        }
        f.letGo(.fork);
        try testing.expectEqual(ok, (try b.resultOf(&fork)).outcome);
        var dir_buf: sys.PathBuf = undefined;
        var disk_buf: sys.PathBuf = undefined;
        const disk = try sys.pathZ(&disk_buf, "{s}/{s}", .{ try computerDir(&dir_buf, b.tmp.path(), 20), storage.chain.disk_name });
        // The fake makes no disk of its own.
        try testing.expectEqual(case == .stopped, exists(disk));
    }
}

test "what else is asked of a computer's disk waits for the fork asked before it" {
    const Case = enum { checkpoint, drop, fork };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .fork_timeout_ms = kept_ms, .workers = engine_workers });
        defer b.deinit();
        var f: Fake = undefined;
        try runFake(&b, &f, 1, "main");
        defer f.stop();
        b.sink.setLive(&.{ cid(1), cid(20), cid(21) });
        f.keep(.fork);
        const fork = rowOf(try forkOf(&b, 1, 20));
        b.driver.driver().issue(&fork, b.sink);
        try f.waitSent(.fork, 1);
        const next = rowOf(switch (case) {
            .checkpoint => checkpointOf(8, .asked),
            .drop => .{ .drop_computer = .{ .computer = cid(1) } },
            .fork => .{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(21), .name = try api.ComputerName.init("again") } },
        });
        if (case == .fork) try b.world.computer(21, "again", .setting_up, .open, 0);
        b.driver.driver().issue(&next, b.sink);
        // One asked after it is taken and done, so it was passed over.
        try testing.expectEqual(ok, try b.run(narrowingOf(1, 2)));
        try testing.expect(f.isUp());
        try testing.expectEqual(@as(usize, 0), f.came.getPtr(.checkpoint).load(.acquire));
        try testing.expectEqual(@as(usize, 1), f.came.getPtr(.fork).load(.acquire));
        f.letGo(.fork);
        const said = try b.outcomesOf(&.{ fork, next });
        try testing.expectEqual(ok, said[0]);
        try testing.expectEqual(ok, said[1]);
    }
}

test "a start given up once its helper holds the computer says when that helper is gone" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .start_timeout_ms = 4_000 });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
    // A helper that takes its computer's lock and is still at its disk when its time is over.
    var text_buf: [2 * sys.path_max + 256]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\nexec /usr/bin/python3 -I -c 'import fcntl,time; h=open(\"{s}/{s}\",\"a\"); fcntl.flock(h, fcntl.LOCK_EX); time.sleep(60)'\n", .{ dir, lock_mod.file_name });
    try writeTestFile(b.tmp.path(), "slow-helper", text, 0o700);
    var bin_buf: sys.PathBuf = undefined;
    b.driver.config.helper_bin = try b.tmp.sub(&bin_buf, "slow-helper");
    b.computerRow(0).state = .starting;
    b.computerRow(0).helper_gen = 1;
    b.sink.setLive(&.{cid(1)});
    try testing.expectEqual(Outcome.gave_up, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    // The core shows it so until it hears of the exit: nothing else would let it be started again.
    b.computerRow(0).state = .not_observed;
    try waitSeen(b.sink, &b.seen, struct {
        fn gone(s: *const Seen) bool {
            return s.exitOf(1) != null;
        }
    }.gone);
    try testing.expectEqual(1, b.seen.exitOf(1).?);
}

/// Computer 1 on a helper of launchd's, limited to one host, as `launchdStarted` leaves it.
fn wideningOf(host: []const u8, epoch: u64) !core.Effect {
    return .{ .allow_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init(host) }, .epoch = epoch } };
}

/// Whether the fake's helper applies policy `epoch`, and lets `host` through.
fn applies(f: *Fake, epoch: u64, host: []const u8) !bool {
    f.mutex.lock();
    defer f.mutex.unlock();
    const p = if (f.policy) |*p| p else return error.TestUnexpectedResult;
    try testing.expectEqual(epoch, p.epoch);
    return p.hosts.contains(host);
}

/// Waits until computer 1 is marked, or not.
fn waitStale(b: *Bench, want: bool) !void {
    const begun = try sys.tryAwakeNs();
    while (b.driver.leaseStale(1) != want) {
        if (try msSince(begun) > hang_ms) return error.TimedOut;
        sleepUs(500);
    }
}

test "a host, a mode or a service allowed while the disk is full is told failed, and is in force nowhere" {
    var b: Bench = undefined;
    try b.make(.{ .lifeline_retry_ms = 10 });
    defer b.deinit();
    var f: Fake = undefined;
    try adoptLaunchd(&b, &f);
    defer f.stop();
    try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 5_000));
    try lockFolder(&b, 1, true);
    defer lockFolder(&b, 1, false) catch {};
    const change: api.HostChange = .{ .computer = cid(1), .host = try api.Host.init("api.anthropic.com") };
    const web: api.ServiceGrantChange = .{ .computer = cid(1), .port = 8080, .name = try api.ServiceName.init("web") };
    for ([_]core.Effect{
        .{ .allow_host = .{ .change = change, .epoch = 2 } },
        .{ .read_host = .{ .change = change, .epoch = 3 } },
        .{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .open }, .epoch = 4, .narrowing = false } },
        .{ .grant_service = .{ .change = web, .epoch = 5 } },
    }, 2..) |effect, epoch| {
        errdefer std.debug.print("{t}\n", .{std.meta.activeTag(effect)});
        try testing.expectEqual(failed, try b.run(effect));
        f.mutex.lock();
        defer f.mutex.unlock();
        const p = if (f.policy) |*p| p else return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u64, epoch), p.epoch);
        try testing.expectEqual(lease_mod.Mode.limited, p.mode);
        try testing.expectEqual(@as(usize, 0), p.hosts.len + p.read_hosts.len + p.services.slice().len);
    }
    // The network was never cut for it, and the change is done once there is room.
    try testing.expect(!b.driver.leaseStale(1));
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 0));
    try lockFolder(&b, 1, false);
    try testing.expectEqual(ok, try b.run(.{ .allow_host = .{ .change = change, .epoch = 6 } }));
    try testing.expect(try applies(&f, 6, "api.anthropic.com"));
    try testing.expect((try b.leaseOf(1)).policy.allows("api.anthropic.com"));
}

test "a host whose helper's answer was lost is told failed, and taken back until the helper confirms, with the network off and the computer running" {
    var b: Bench = undefined;
    try b.make(.{ .lifeline_retry_ms = 10 });
    defer b.deinit();
    var f: Fake = undefined;
    try adoptLaunchd(&b, &f);
    defer f.stop();
    try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 5_000));
    // Taken back at once.
    f.loses_applies = 1;
    try testing.expectEqual(failed, try b.run(try wideningOf("api.one.com", 2)));
    try testing.expect(!try applies(&f, 2, "api.one.com"));
    try testing.expect(!b.driver.leaseStale(1));
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 0));
    // Not taken back when asked: its network goes off, and stays off however often gvproxy starts.
    f.mutex.lock();
    f.loses_applies = 1;
    f.refuses_narrowings = true;
    f.mutex.unlock();
    try testing.expectEqual(Outcome.gave_up, try b.run(try wideningOf("api.two.com", 3)));
    try testing.expect(b.driver.leaseStale(1));
    try testing.expectEqual(@as(usize, 3), f.linesEnded(3, 5_000));
    try testing.expect(try applies(&f, 3, "api.two.com"));
    // Once the helper takes it, the network is let on again.
    f.mutex.lock();
    f.refuses_narrowings = false;
    f.mutex.unlock();
    try waitStale(&b, false);
    try testing.expect(!try applies(&f, 3, "api.two.com"));
    const ended = f.linesEnded(0, 0);
    try testing.expectEqual(ended + 1, f.linesGiven(ended + 1, 5_000));
    sys.sleepMs(40);
    try testing.expectEqual(ended, f.linesEnded(ended + 1, 0));
    try testing.expectEqual(@as(usize, 0), f.asked(.stop));
    try testing.expect(f.isUp());
}

test "a policy the helper confirms ends what it was asked back" {
    var b: Bench = undefined;
    // Asked back once a minute: the next change comes first.
    try b.make(.{ .lifeline_retry_ms = 60_000 });
    defer b.deinit();
    var f: Fake = undefined;
    try adoptLaunchd(&b, &f);
    defer f.stop();
    f.loses_applies = 1;
    f.refuses_narrowings = true;
    try testing.expectEqual(Outcome.gave_up, try b.run(try wideningOf("api.one.com", 2)));
    try testing.expect(b.driver.leaseStale(1));
    try testing.expectEqual(ok, try b.run(try wideningOf("api.two.com", 3)));
    try testing.expect(!b.driver.leaseStale(1));
    try testing.expect(try applies(&f, 3, "api.two.com"));
    try testing.expect(!try applies(&f, 3, "api.one.com"));
}

test "a helper of the last release takes back an extension's host, and keeps what it denies until the next change" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var f: Fake = undefined;
    try adoptLaunchd(&b, &f);
    defer f.stop();
    f.keeps_narrowest = true;
    // What an extension's install leaves: a host, and a rule that denies.
    const wide: lease_mod.Policy = wide: {
        var p: lease_mod.Policy = .{ .epoch = 2, .mode = .limited };
        try p.hosts.add("api.one.com");
        try p.rules.add(try lease_mod.Rule.init(.deny, "x-deny", "api.one.com", "", "", ""));
        break :wide p;
    };
    f.mutex.lock();
    f.policy = wide;
    f.mutex.unlock();
    var client: control.Client = .{ .fd = -1 };
    const before: lease_mod.Policy = .{ .epoch = 2, .mode = .limited };
    try testing.expect(try b.driver.askBackForTest(&client, 1, &wide, &before));
    try testing.expect(!try applies(&f, 2, "api.one.com"));
    f.mutex.lock();
    defer f.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), f.policy.?.rules.slice().len);
}

test "an engine that starts takes back what a helper applies beyond its lease, and leaves alone one that applies its lease" {
    for ([_]bool{ true, false }) |beyond| {
        errdefer std.debug.print("beyond the lease: {}\n", .{beyond});
        var b: Bench = undefined;
        try b.make(.{ .lifeline_retry_ms = 10 });
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var f: Fake = undefined;
        try b.fake(&f, 1);
        defer f.stop();
        var l = try b.leaseOf(1);
        l.generation = 1;
        l.run = true;
        var dir_buf: sys.PathBuf = undefined;
        try lease_mod.write(try computerDir(&dir_buf, b.tmp.path(), 1), &l);
        // An earlier engine told this one failed, and ended before the helper confirmed.
        var wide: lease_mod.Policy = .{ .epoch = l.policy.epoch + @intFromBool(beyond), .mode = .limited };
        try wide.hosts.add("api.one.com");
        f.policy = wide;
        const row = b.computerRow(0);
        row.state = .running;
        row.helper_gen = 1;
        row.policy_epoch = wide.epoch;
        try b.world.state.computer_marks.append(core.ComputerMark.init(cid(1)));
        b.driver.driver().setView(b.world.view());
        if (beyond) {
            try f.waitSent(.apply_policy, 1);
            const begun = try sys.tryAwakeNs();
            while (try applies(&f, wide.epoch, "api.one.com")) {
                if (try msSince(begun) > hang_ms) return error.TimedOut;
                sleepUs(500);
            }
        } else {
            try f.waitSent(.status_why, 1);
            sys.sleepMs(40);
            try testing.expectEqual(@as(usize, 0), f.asked(.apply_policy));
        }
        // Its network was never cut for it.
        try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 5_000));
        try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 20));
        try testing.expect(!b.driver.leaseStale(1));
    }
}

test "a host allowed while its helper answers nothing costs the computer no network, and is asked back once the helper answers" {
    var b: Bench = undefined;
    try b.make(.{ .lifeline_retry_ms = 10, .cmd_timeout_ms = 200 });
    defer b.deinit();
    var f: Fake = undefined;
    try adoptLaunchd(&b, &f);
    defer f.stop();
    try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 5_000));
    // It leaves a pause unanswered, and its pings with it: it is asked nothing more.
    f.keep(.pause);
    f.keep(.ping);
    try testing.expectEqual(Outcome.gave_up, try b.run(.{ .pause_computer = .{ .computer = cid(1) } }));
    try testing.expectEqual(Outcome.gave_up, try b.run(try wideningOf("api.one.com", 2)));
    try testing.expectEqual(@as(usize, 0), f.came.getPtr(.apply_policy).load(.acquire));
    sys.sleepMs(40);
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 0));
    f.letGo(.pause);
    f.letGo(.ping);
    try f.waitSent(.apply_policy, 1);
    sys.sleepMs(40);
    try testing.expect(!try applies(&f, 2, "api.one.com"));
    try testing.expect(!b.driver.leaseStale(1));
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 0));
}

test "a secret whose helper's answer was lost is told not attached, and given back until the helper confirms, with the computer running" {
    var b: Bench = undefined;
    try b.make(.{ .lifeline_retry_ms = 10 });
    defer b.deinit();
    var f: Fake = undefined;
    try adoptLaunchd(&b, &f);
    defer f.stop();
    try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 5_000));
    try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
    try b.world.secret(10, "other", "sk-ant-other", "api.anthropic.com");
    // Given back at once.
    f.loses_attaches = 1;
    const env = try api.EnvVar.init("KEY");
    try testing.expectEqual(failed, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = env }, .epoch = 2 } }));
    try testing.expectEqual(control.DetachSecret{ .id = 9, .epoch = 2 }, f.detached orelse return error.TestUnexpectedResult);
    try testing.expect(!(try b.leaseOf(1)).attaches(9));
    try testing.expect(!b.driver.leaseStale(1));
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 0));
    // Not given back when asked: its network goes off until it is.
    f.mutex.lock();
    f.loses_attaches = 1;
    f.detach_reply = .{ .err = .{ .code = .failed } };
    f.mutex.unlock();
    try testing.expectEqual(Outcome.gave_up, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(10), .computer = cid(1), .env_var = env }, .epoch = 3 } }));
    try testing.expect(b.driver.leaseStale(1));
    try testing.expectEqual(@as(usize, 2), f.linesEnded(2, 5_000));
    f.mutex.lock();
    f.detach_reply = .ok;
    f.mutex.unlock();
    try waitStale(&b, false);
    try testing.expectEqual(control.DetachSecret{ .id = 10, .epoch = 3 }, f.detached orelse return error.TestUnexpectedResult);
    // The lease is written a moment after the helper confirmed.
    const begun = try sys.tryAwakeNs();
    while ((try b.leaseOf(1)).attaches(10)) {
        if (try msSince(begun) > hang_ms) return error.TimedOut;
        sleepUs(500);
    }
    // The engine started next finds nothing to stop the computer over.
    b.driver.driver().setView(b.world.view());
    try testing.expect(!b.driver.leaseStale(1));
    try testing.expectEqual(@as(usize, 0), f.asked(.stop));
    try testing.expect(f.isUp());
}

/// A helper as v0.1.0-preview.1 has them, a process of its own: one lock (`Runner.mutex`) is held for
/// the whole of a fork, so nothing else it is asked is answered until the fork is made. Told to stop, its
/// guest writes its files out (`written`) and it ends.
const OlderHelper = struct {
    pid: c.pid_t,

    const script =
        \\import fcntl, os, select, signal, socket, sys, time
        \\lock, path, status, ok, fork_ms, forking, written = sys.argv[1:8]
        \\signal.signal(signal.SIGTERM, signal.SIG_IGN)
        \\held = open(lock, "a")
        \\fcntl.flock(held, fcntl.LOCK_EX)
        \\s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        \\s.bind(path + ".new")
        \\s.listen(64)
        \\os.rename(path + ".new", path)
        \\conns = {}
        \\while True:
        \\    ready, _, _ = select.select([s] + list(conns), [], [])
        \\    for r in ready:
        \\        if r is s:
        \\            conns[s.accept()[0]] = b""
        \\            continue
        \\        try:
        \\            got = r.recv(65536)
        \\        except OSError:
        \\            got = b""
        \\        lines = (conns[r] + got).split(b"\n")
        \\        conns[r] = lines.pop()
        \\        try:
        \\            for line in lines:
        \\                if b'"fork"' in line:
        \\                    open(forking, "w").close()
        \\                    time.sleep(int(fork_ms) / 1000)
        \\                r.sendall((status if b'"status"' in line else ok).encode())
        \\                if b'"stop"' in line:
        \\                    open(written, "w").close()
        \\                    os._exit(0)
        \\        except OSError:
        \\            got = b""
        \\        if not got:
        \\            del conns[r]
        \\            r.close()
        \\
    ;

    /// The one of computer `id`, whose fork takes `fork_ms`. It makes the file `forking` as a fork begins.
    fn start(data: []const u8, id: u64, fork_ms: [:0]const u8, forking: [:0]const u8, written: [:0]const u8) !OlderHelper {
        var dir_buf: sys.PathBuf = undefined;
        var lock_buf: sys.PathBuf = undefined;
        const lock = try sys.pathZ(&lock_buf, "{s}/{s}", .{ try computerDir(&dir_buf, data, id), lock_mod.file_name });
        var sock_buf: [socket.path_len_max + 1]u8 = undefined;
        const path = try control.socketPath(&sock_buf, data, id);
        var status_buf: [512:0]u8 = undefined;
        const status = try control_json.writeLine(status_buf[0..511], control.Reply{ .status = .{ .generation = 1, .phase = .booted, .policy_epoch = 1 } });
        status_buf[status.len] = 0;
        var ok_buf: [64:0]u8 = undefined;
        const yes = try control_json.writeLine(ok_buf[0..63], @as(control.Reply, .ok));
        ok_buf[yes.len] = 0;
        const argv = [_:null]?[*:0]const u8{ "python3", "-I", "-c", script, lock.ptr, path.ptr, &status_buf, &ok_buf, fork_ms.ptr, forking.ptr, written.ptr };
        const pid = try helper_daemon.spawn.spawn(.{ .path = "/usr/bin/python3", .argv = &argv, .env = &helper_daemon.spawn.clean_env });
        for (0..10_000) |_| {
            if (exists(path)) return .{ .pid = pid };
            sleepUs(1_000);
        }
        (Stubborn{ .pid = pid }).end();
        return error.HelperDidNotStart;
    }
};

/// Computer 1 under an `OlderHelper` that is at a fork of it, as the engine that took it over left it.
const OlderFork = struct {
    helper: OlderHelper,
    fork: EffectRow,
    written_buf: sys.PathBuf = undefined,

    fn begin(o: *OlderFork, b: *Bench) !void {
        try b.setUp(1, "main", .limited);
        var forking_buf: sys.PathBuf = undefined;
        const forking = try b.tmp.sub(&forking_buf, "forking");
        o.helper = try OlderHelper.start(b.tmp.path(), 1, "2000", forking, try b.tmp.sub(&o.written_buf, "written"));
        errdefer o.process().end();
        b.computerRow(0).state = .running;
        b.computerRow(0).helper_gen = 1;
        b.sink.setLive(&.{ cid(1), cid(20) });
        b.driver.driver().setView(b.world.view());
        try waitSeen(b.sink, &b.seen, isReachedAt(1));
        o.fork = rowOf(try forkOf(b, 1, 20));
        b.driver.driver().issue(&o.fork, b.sink);
        for (0..10_000) |_| {
            if (exists(forking)) return;
            sleepUs(1_000);
        }
        return error.TestUnexpectedResult;
    }

    fn process(o: *const OlderFork) Stubborn {
        return .{ .pid = o.helper.pid };
    }
};

test "a computer under an older helper is stopped as it is forked, and writes its files out first" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 400, .fork_timeout_ms = 60_000, .workers = engine_workers });
    defer b.deinit();
    var o: OlderFork = undefined;
    try o.begin(&b);
    var gone = false;
    defer if (!gone) o.process().end();
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    const how = (try o.process().ended()) orelse return error.TestUnexpectedResult;
    gone = true;
    var written_buf: sys.PathBuf = undefined;
    try testing.expect(exists(try b.tmp.sub(&written_buf, "written")));
    try testing.expectEqual(helper_daemon.spawn.Exit{ .code = 0 }, how);
}

test "a secret or a host given to a computer that an older helper forks is given once the fork is made" {
    if (!spawns_helpers) return error.SkipZigTest;
    const Case = enum { secret, host };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .cmd_timeout_ms = 400, .fork_timeout_ms = 60_000, .workers = engine_workers });
        defer b.deinit();
        try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
        var o: OlderFork = undefined;
        try o.begin(&b);
        defer o.process().end();
        try testing.expectEqual(ok, try b.run(switch (case) {
            .secret => .{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } },
            .host => try wideningOf("example.com", 2),
        }));
        try testing.expect(!b.driver.leaseStale(1));
        const l = try b.leaseOf(1);
        try testing.expect(switch (case) {
            .secret => l.attaches(9),
            .host => l.policy.epoch == 2,
        });
    }
}

test "what an engine still owes a computer as it starts is done at once, though four others are forked" {
    const Case = enum { closed, deleted };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .fork_timeout_ms = kept_ms, .lifeline_retry_ms = 10, .workers = engine_workers });
        defer b.deinit();
        try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
        var fakes: [engine_workers]Fake = undefined;
        var up: usize = 0;
        defer for (fakes[0..up]) |*f| f.stop();
        const names = [engine_workers][]const u8{ "one", "two", "three", "four", "five" };
        for (&fakes, names, 1..) |*f, name, id| {
            try b.setUp(id, name, .open);
            try b.fake(f, id);
            up += 1;
        }
        const last = engine_workers;
        const change: api.Attach = .{ .secret = @fromBackingInt(9), .computer = cid(last), .env_var = try api.EnvVar.init("KEY") };
        try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = change, .epoch = 1 } }));
        for (0..last) |i| {
            b.computerRow(i).state = .running;
            b.computerRow(i).helper_gen = 1;
        }
        // The others are forked, and what was asked of the last had not reached its lease.
        for (1..last) |id| {
            try b.world.computer(20 + id, names[id - 1], .setting_up, .open, 0);
            try b.world.operation(60 + id, .{ .fork = .{ .source = cid(id), .checkpoint = @fromBackingInt(7), .fork = cid(20 + id), .name = try api.ComputerName.init(names[id - 1]) } });
            fakes[id - 1].keep(.fork);
        }
        switch (case) {
            .closed => {
                try b.world.attach(9, last);
                try b.world.state.computer_marks.append(core.ComputerMark.init(cid(last)));
                b.world.state.computer_marks.items[0].last_narrowing = 5;
                b.computerRow(last - 1).network_mode = .closed;
                b.computerRow(last - 1).policy_epoch = 5;
                try b.world.operation(70, .{ .set_mode = .{ .change = .{ .computer = cid(last), .mode = .closed }, .epoch = 5, .narrowing = true } });
            },
            .deleted => {
                var holders: @FieldType(core.effects.DeleteSecret, "holders") = .{};
                try holders.append(cid(last));
                try b.world.operation(70, .{ .delete_secret = .{ .secret = @fromBackingInt(9), .holders = holders } });
            },
        }
        b.sink.setLive(&.{ cid(1), cid(2), cid(3), cid(4), cid(5) });
        b.driver.driver().setView(b.world.view());
        try testing.expect(b.driver.leaseStale(last));
        const operations = b.world.state.operations.constSlice();
        for (operations) |*op| b.driver.driver().issue(&op.effectRow(), b.sink);
        for (fakes[0 .. last - 1]) |*f| try f.waitSent(.fork, 1);
        try testing.expectEqual(ok, try b.outcomeOf(&operations[operations.len - 1].effectRow()));
        const l = try b.leaseOf(last);
        try testing.expect(if (case == .closed) l.policy.mode == .closed else !l.attaches(9));
        try testing.expect(fakes[last - 1].isUp());
        for (fakes[0 .. last - 1]) |*f| f.letGo(.fork);
    }
}

test "a stop after a start given up reaches the helper that holds the computer, which another engine started" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .start_timeout_ms = 1_000, .cmd_timeout_ms = 200 });
    defer b.deinit();
    var script_buf: sys.PathBuf = undefined;
    try writeTestFile(b.tmp.path(), "ravine-helper", "#!/bin/sh\necho $$ >&2\nexec sleep 600\n", 0o700);
    b.driver.config.helper_bin = try b.tmp.sub(&script_buf, "ravine-helper");
    try b.setUp(1, "main", .limited);
    // It holds the lock, has not booted the generation asked, and ignores stop.
    const h = try Stubborn.start(b.tmp.path(), 1);
    var gone = false;
    defer if (!gone) h.end();
    b.computerRow(0).state = .starting;
    b.computerRow(0).helper_gen = 2;
    b.sink.setLive(&.{cid(1)});
    try testing.expectEqual(Outcome.gave_up, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 2, .policy_epoch = 1 } }));
    b.computerRow(0).state = .not_observed;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
    var log_buf: sys.PathBuf = undefined;
    const said = try readAll(try sys.pathZ(&log_buf, "{s}/helper.log", .{dir}));
    defer testing.allocator.free(said);
    // The one launched was killed and collected: its number is the system's to give again.
    try testing.expect(collected(try std.fmt.parseInt(c.pid_t, std.mem.trim(u8, said, "\n"), 10)));
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    gone = true;
    try testing.expectEqual(@as(u32, 9), ((try h.ended()) orelse return error.TestUnexpectedResult).signal);
}

/// What the engine says of computer `id`, named `name`: whether a list gives its alias, and how ssh reaches it.
fn sshSaid(b: *Bench, id: u64, name: []const u8) struct { alias: bool, info: api.SshInfo } {
    const d = b.driver.driver();
    return .{ .alias = d.ssh_alias_fn.?(d.ctx, cid(id), name) != null, .info = d.ssh_info_fn.?(d.ctx, cid(id), name).? };
}

/// Makes the driver anew over the same data, as a start of the engine does, and waits for nothing.
fn startAgain(b: *Bench) !void {
    const d = b.driver.driver();
    d.setView(null);
    d.attach(null);
    const next = b.driver.config;
    b.driver.deinit();
    b.driver = try HelperDriver.init(testing.allocator, next);
    b.driver.driver().attach(b.sink);
    b.driver.driver().setView(b.world.view());
}

/// Computers `main` and `prod`, beside settings that include Ravine's entries and have the hosts `prod` and `stage`.
fn besideProd(b: *Bench, user_cfg_buf: *sys.PathBuf) !void {
    b.driver.config.user_ssh_config = try b.tmp.sub(user_cfg_buf, "user_ssh_config");
    var text_buf: [sys.path_max + 128]u8 = undefined;
    try writeTestFile(b.tmp.path(), "user_ssh_config", try std.fmt.bufPrint(&text_buf, "Include \"{s}/ssh/ravine.conf\"\nHost prod stage\n  HostName prod.example.com\n", .{b.tmp.path()}), 0o600);
    try b.setUp(1, "main", .limited);
    try b.setUp(2, "prod", .limited);
    for (0..2) |i| b.computerRow(i).state = .stopped;
    try expectEntry(b, 1, "main", .included);
    try expectEntry(b, 2, "prod", .aside);
}

test "as the engine starts, a computer named as a host of the user is not said to answer ssh by its name" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var user_cfg_buf: sys.PathBuf = undefined;
    try besideProd(&b, &user_cfg_buf);
    var wrong: usize = 0;
    for (0..20) |_| {
        try startAgain(&b);
        // Asked at once, as the first client of the engine does.
        const told = sshSaid(&b, 2, "prod");
        if (told.alias or told.info.config_installed) wrong += 1;
        b.driver.finishSshStart();
        try expectEntry(&b, 2, "prod", .aside);
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "SSH entries that cannot be written do not hide which names are the user's, as the engine starts and as a computer is made" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var user_cfg_buf: sys.PathBuf = undefined;
    try besideProd(&b, &user_cfg_buf);
    // Nothing new can be written there, as on a full drive.
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try b.tmp.sub(&ssh_buf, "ssh");
    try sys.chmod(ssh_dir, 0o500);
    defer sys.chmod(ssh_dir, 0o700) catch {};
    try startAgain(&b);
    b.driver.finishSshStart();
    const told = sshSaid(&b, 2, "prod");
    try testing.expect(!told.alias and !told.info.config_installed);
    const main = sshSaid(&b, 1, "main");
    try testing.expect(main.alias and main.info.config_installed);
    try b.setUp(3, "stage", .limited);
    const made = sshSaid(&b, 3, "stage");
    try testing.expect(!made.alias and !made.info.config_installed);
}

test "a fork that takes longer than every limit of the driver is waited for, and made" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 400, .fork_timeout_ms = 100, .workers = engine_workers });
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    f.keep(.fork);
    const fork = rowOf(try forkOf(&b, 1, 20));
    b.driver.driver().issue(&fork, b.sink);
    try f.waitSent(.fork, 1);
    sys.sleepMs(1_200);
    try testing.expect(b.underWay(fork.id));
    f.letGo(.fork);
    try testing.expectEqual(ok, try b.outcomeOf(&fork));
    try testing.expectEqual(@as(usize, 1), f.asked(.fork));
}

test "a fork whose helper ends without an answer is not waited for" {
    var b: Bench = undefined;
    try b.make(.{ .workers = engine_workers });
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    f.keep(.fork);
    const fork = rowOf(try forkOf(&b, 1, 20));
    b.driver.driver().issue(&fork, b.sink);
    try f.waitSent(.fork, 1);
    f.goDown();
    // The checkpoint is not in the folder of the computer, which is stopped now.
    try testing.expectEqual(Outcome{ .failed = .unknown_checkpoint }, try b.outcomeOf(&fork));
}

/// What `helper.log` of computer `id` holds, or nothing.
fn logOf(b: *Bench, id: u64) ![]u8 {
    var dir_buf: sys.PathBuf = undefined;
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/helper.log", .{try computerDir(&dir_buf, b.tmp.path(), id)});
    if (!exists(path)) return testing.allocator.dupe(u8, "");
    return readAll(path);
}

fn powerCutNoted(b: *Bench, id: u64) !bool {
    var dir_buf: sys.PathBuf = undefined;
    var buf: sys.PathBuf = undefined;
    return exists(try sys.pathZ(&buf, "{s}/{s}", .{ try computerDir(&dir_buf, b.tmp.path(), id), storage.chain.power_cut }));
}

test "a computer is given its time to shut down, which is more than a command's, and its power is not cut" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 200, .stop_timeout_ms = 30_000 });
    defer b.deinit();
    var f: Fake = undefined;
    try runFake(&b, &f, 1, "main");
    defer f.stop();
    // Its programs take longer to end than a command may take.
    f.keep(.stop);
    const stop = rowOf(.{ .stop_computer = .{ .computer = cid(1) } });
    b.driver.driver().issue(&stop, b.sink);
    try f.waitSent(.stop, 1);
    sys.sleepMs(900);
    try testing.expect(b.underWay(stop.id));
    f.letGo(.stop);
    try testing.expectEqual(ok, try b.outcomeOf(&stop));
    const said = try logOf(&b, 1);
    defer testing.allocator.free(said);
    try testing.expect(!holds(said, "power"));
    try testing.expect(!try powerCutNoted(&b, 1));
}

test "the time a computer has to shut down is thirty seconds" {
    try testing.expectEqual(@as(u32, 30_000), (helper.Config{ .data_dir = "", .helper_bin = "", .base_disk_path = "" }).stop_timeout_ms);
}

test "a computer whose power was cut says so in its log, and leaves word of it for its next start" {
    if (!spawns_helpers) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 200, .stop_timeout_ms = 1_000 });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    const h = try Stubborn.start(b.tmp.path(), 1);
    var gone = false;
    defer if (!gone) h.end();
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.driver.driver().setView(b.world.view());
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    gone = true;
    try testing.expectEqual(@as(u32, 9), ((try h.ended()) orelse return error.TestUnexpectedResult).signal);
    const said = try logOf(&b, 1);
    defer testing.allocator.free(said);
    try testing.expectEqualStrings("ravine-engine: the computer had not shut down after 1 s: its power was cut, and what it had not written to its disk yet is lost\n", said);
    try testing.expect(try powerCutNoted(&b, 1));
}

/// The token computer `id` was made with, or null when it has none.
fn tokenOf(b: *Bench, id: u64) !?[17]u8 {
    var dir_buf: sys.PathBuf = undefined;
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/fork.token", .{try computerDir(&dir_buf, b.tmp.path(), id)});
    if (!exists(path)) return null;
    const text = try readAll(path);
    defer testing.allocator.free(text);
    if (text.len != 17) return error.TestUnexpectedResult;
    return text[0..17].*;
}

test "each computer made from the base disk makes a host key and a machine id of its own, and one from before keeps the base's" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try writeSidecars(&b, "ssh-ed25519 " ++ test_host_key ++ "\n");
    var kh_buf: sys.PathBuf = undefined;
    for ([_]u64{ 1, 2 }, [_][]const u8{ "main", "second" }) |id, name| {
        try b.setUp(id, name, .limited);
        // It answers with a key it makes at its first boot, never the base's.
        try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), id, "known_hosts")));
    }
    const one = (try tokenOf(&b, 1)) orelse return error.TestUnexpectedResult;
    const two = (try tokenOf(&b, 2)) orelse return error.TestUnexpectedResult;
    try testing.expect(!std.mem.eql(u8, &one, &two));
    for (one[0..16]) |ch| try testing.expect(std.ascii.isHex(ch) and !std.ascii.isUpper(ch));
    try testing.expectEqual(@as(u8, '\n'), one[16]);
    // The same setup, issued again after a restart, changes nothing: the computer may have booted.
    try testing.expectEqual(ok, try b.run(.{ .setup_computer = .{ .computer = cid(1), .name = try api.ComputerName.init("main"), .network_mode = .limited } }));
    try testing.expectEqualStrings(&one, &((try tokenOf(&b, 1)) orelse return error.TestUnexpectedResult));
    // A disk an older Ravine made has the base's keys, and no token.
    var dir_buf: sys.PathBuf = undefined;
    try olderDisk(&b, try computerDir(&dir_buf, b.tmp.path(), 3));
    try b.setUp(3, "old", .limited);
    try testing.expectEqual(@as(?[17]u8, null), try tokenOf(&b, 3));
    try testing.expect(exists(try sshFile(&kh_buf, b.tmp.path(), 3, "known_hosts")));
}

/// The lines the driver said of what it did by itself.
const Said = struct {
    var mutex: sys.Mutex = .{};
    var buf: [4096]u8 = undefined;
    var len: usize = 0;

    fn say(line: []const u8) void {
        mutex.lock();
        defer mutex.unlock();
        const n = @min(line.len, buf.len - len);
        @memcpy(buf[len..][0..n], line[0..n]);
        len += n;
    }

    fn clear() void {
        mutex.lock();
        defer mutex.unlock();
        len = 0;
    }

    fn has(want: []const u8) bool {
        mutex.lock();
        defer mutex.unlock();
        return holds(buf[0..len], want);
    }

    fn lines() usize {
        mutex.lock();
        defer mutex.unlock();
        return std.mem.count(u8, buf[0..len], "\n");
    }
};

/// Leaves in `dir` what a fork stopped before its end leaves.
fn writeUnfinished(dir: [:0]const u8) !void {
    try sys.mkdirPrivate(dir);
    try writeTestFile(dir, "fork.token", "00112233445566aa\n", 0o600);
    try writeTestFile(dir, "disk.raw", "a fork's disk", 0o600);
}

fn fileIn(dir: [:0]const u8, name: []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    return sys.pathZ(buf, "{s}/{s}", .{ dir, name });
}

/// Starts the engine again and waits until what it does by itself is done.
fn startAgainAndSweep(b: *Bench) !void {
    try startAgain(b);
    b.driver.finishSshStart();
    b.driver.finishSweep();
}

test "an engine that starts removes the folder of a fork that was never finished, and says which" {
    var b: Bench = undefined;
    try b.make(.{ .say = Said.say });
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    Said.clear();
    var dir_buf: sys.PathBuf = undefined;
    // Cut after its disk, and with all a fork is given before its lease.
    try writeUnfinished(try computerDir(&dir_buf, b.tmp.path(), 0x2a));
    const whole = try computerDir(&dir_buf, b.tmp.path(), 0x2b);
    try writeUnfinished(whole);
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try fileIn(whole, "ssh", &ssh_buf);
    try sys.mkdirPrivate(ssh_dir);
    try writeTestFile(ssh_dir, "id_ed25519", test_identity, 0o600);
    try writeTestFile(whole, "machine.json", "{}", 0o600);
    try writeTestFile(whole, "journal.place", "x", 0o600);
    try writeTestFile(whole, ".new-00112233445566aa", "cut", 0o600);
    // One whose removal an engine that stopped had begun.
    var begun_buf: sys.PathBuf = undefined;
    const begun = try b.tmp.sub(&begun_buf, "computers/c-000000000000002c.fork");
    try sys.mkdirPrivate(begun);
    try writeTestFile(begun, "disk.raw", "a fork's disk", 0o600);

    try startAgainAndSweep(&b);

    for ([_]u64{ 0x2a, 0x2b }) |id| try testing.expect(!exists(try computerDir(&dir_buf, b.tmp.path(), id)));
    try testing.expect(!exists(begun));
    var left_buf: sys.PathBuf = undefined;
    try testing.expect(!exists(try b.tmp.sub(&left_buf, "computers/c-000000000000002a.fork")));
    for ([_][]const u8{ "c-000000000000002a", "c-000000000000002b", "c-000000000000002c" }) |name| try testing.expect(Said.has(name));
    try testing.expectEqual(@as(usize, 3), Said.lines());
    try testing.expect(exists(try computerDir(&dir_buf, b.tmp.path(), 1)));
}

test "an engine that starts removes no folder that may be a computer's, or that holds anything but an unfinished fork" {
    const Case = enum {
        no_token,
        listed,
        leased,
        lease_damaged,
        booted,
        locked,
        checkpoint,
        users_file,
        folder,
        pinned,
        linked_disk,
        linked_ssh,
        linked_folder,
        other_name,
        mark_with_more,
        mark_of_listed,
    };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var b: Bench = undefined;
        try b.make(.{ .say = Said.say });
        defer b.deinit();
        Said.clear();
        var kept_buf: sys.PathBuf = undefined;
        const at: []const u8 = switch (case) {
            .other_name => "computers/c-2A",
            .mark_with_more, .mark_of_listed => "computers/c-000000000000002a.fork",
            else => "computers/c-000000000000002a",
        };
        var computers_buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try b.tmp.sub(&computers_buf, "computers"));
        const dir = try b.tmp.sub(&kept_buf, at);
        var buf: sys.PathBuf = undefined;
        if (case == .linked_folder) {
            const real = try b.tmp.sub(&buf, "elsewhere");
            try writeUnfinished(real);
            try testing.expectEqual(@as(c_int, 0), c.symlink(real.ptr, dir.ptr));
        } else try writeUnfinished(dir);
        var held: ?lock_mod.Lock = null;
        defer if (held) |*h| h.release();
        switch (case) {
            .no_token => try sys.unlink(try fileIn(dir, "fork.token", &buf)),
            .listed, .mark_of_listed => try b.world.computer(0x2a, "fork", .stopped, .limited, 0),
            .leased => {
                const l: lease_mod.Lease = .{ .computer = 0x2a };
                try lease_mod.write(dir, &l);
            },
            .lease_damaged => try writeTestFile(dir, "lease", "not a lease", 0o600),
            .booted => try writeTestFile(dir, "booted", "1", 0o600),
            .locked => held = (try lock_mod.tryTake(try fileIn(dir, lock_mod.file_name, &buf))) orelse return error.TestUnexpectedResult,
            .checkpoint => try writeTestFile(dir, "ckpt-000000000001.idx", "", 0o600),
            .users_file, .mark_with_more => try writeTestFile(dir, "notes.txt", "mine", 0o600),
            .folder => try sys.mkdirPrivate(try fileIn(dir, "imports", &buf)),
            .pinned => {
                const ssh_dir = try fileIn(dir, "ssh", &buf);
                try sys.mkdirPrivate(ssh_dir);
                try writeTestFile(ssh_dir, "known_hosts", "ravine-42 ssh-ed25519 K\n", 0o600);
            },
            .linked_disk => {
                const disk = try fileIn(dir, "disk.raw", &buf);
                try sys.unlink(disk);
                try testing.expectEqual(@as(c_int, 0), c.symlink("/etc/hosts", disk.ptr));
            },
            .linked_ssh => try testing.expectEqual(@as(c_int, 0), c.symlink("/etc", (try fileIn(dir, "ssh", &buf)).ptr)),
            .linked_folder, .other_name => {},
        }
        const before = try sys.listDir(testing.allocator, dir);
        defer sys.freeNames(testing.allocator, before);

        try startAgainAndSweep(&b);

        try testing.expect(exists(dir));
        const after = try sys.listDir(testing.allocator, dir);
        defer sys.freeNames(testing.allocator, after);
        try testing.expectEqual(before.len, after.len);
        try testing.expectEqual(@as(usize, 0), Said.lines());
    }
}

test "L1: preview key bytes are zeroized on closePort, overwrite, and releaseWatched" {
    var b: Bench = undefined;
    try b.make(.{ .cmd_timeout_ms = 500 });
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    runsAgain(&b, 1);

    const key1 = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90";
    const key2 = "f0e1d2c3b4a5968778695a4b3c2d1e0ff0e1d2c3b4a5968778695a4b3c2d1e0f";
    const key3 = "13579bdf02468ace13579bdf02468ace13579bdf02468ace13579bdf02468ace";
    comptime std.debug.assert(key1.len == 64);
    comptime std.debug.assert(key2.len == 64);
    comptime std.debug.assert(key3.len == 64);

    f.preview_key = key1;
    try testing.expectEqual(ok, try openPreview(&b, 7, 1));
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&b.driver.watched), key1) != null);

    // closePort must wipe key1 from watched slot memory.
    try testing.expectEqual(ok, try closePreview(&b, 7, 82));
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&b.driver.watched), key1) == null);

    // Overwriting preview in keepPreview must wipe previous key2.
    f.preview_key = key2;
    try testing.expectEqual(ok, try openPreview(&b, 8, 1));
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&b.driver.watched), key2) != null);
    f.preview_key = key3;
    try testing.expectEqual(ok, try openPreview(&b, 9, 1));
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&b.driver.watched), key2) == null);
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&b.driver.watched), key3) != null);

    // Replacing watched generation calls releaseWatched and must wipe key3.
    runsAgain(&b, 2);
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&b.driver.watched), key3) == null);
}

test "a restore accepts a base-only checkpoint whose delta was thinned" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .limited);

    // Take checkpoint 7, overwrite block 1 with a distinctive pattern, then take save 8 and restore 7
    // so `base-000000000008.raw` holds the distinctive pattern while `disk.raw` holds checkpoint 7.
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } }));

    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 1);
    const bs = storage.image.block_size;
    var marked: [bs]u8 = @splat(0x5a);
    {
        var posix = try storage.io.PosixStorageIo.init(dir);
        defer posix.deinit();
        const s = posix.storage();
        const chain = try storage.chain.Chain.load(s);
        var store = try storage.Store.init(testing.allocator, s, .{}, .{ .kept = chain.deltaIds() });
        defer store.deinit();
        _ = try store.submit(1, .write, bs, bs);
        try store.flushBatch();
        try store.land(1, &marked);
    }

    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(8), .label = null, .trigger = .before_restore } }));
    try b.world.operation(50, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .before = .stopped, .save = .{ .checkpoint = @fromBackingInt(8), .taken = true }, .helper_gen = 2 } });
    const first_restore: EffectRow = .{ .id = @fromBackingInt(50), .op = @fromBackingInt(50), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .save = @fromBackingInt(8), .helper_gen = 2 } } };
    try testing.expectEqual(ok, try b.runRow(&first_restore));

    // Remove checkpoint 8's zero-copy delta files so checkpoint 8 exists only in `chain.baseIds()`.
    var pbuf: sys.PathBuf = undefined;
    try sys.unlink(try sys.pathZ(&pbuf, "{s}/ckpt-000000000008.idx", .{dir}));
    try sys.unlink(try sys.pathZ(&pbuf, "{s}/ckpt-000000000008.data", .{dir}));
    {
        var posix = try storage.io.PosixStorageIo.init(dir);
        defer posix.deinit();
        const chain = try storage.chain.Chain.load(posix.storage());
        try testing.expect(std.mem.indexOfScalar(u64, chain.deltaIds(), 8) == null);
        try testing.expect(std.mem.indexOfScalar(u64, chain.baseIds(), 8) != null);
    }

    // Restoring back to base-only checkpoint 8 (both the pre-restore save and the swap) must succeed
    // and restore the distinctive block from `base-000000000008.raw`.
    b.world.state.operations.len = 0;
    try b.world.operation(60, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(8), .before = .stopped, .save = .{ .checkpoint = @fromBackingInt(9), .taken = false }, .helper_gen = 3 } });
    const save_9: EffectRow = .{ .id = @fromBackingInt(60), .op = @fromBackingInt(60), .effect = .{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(9), .label = null, .trigger = .before_restore } } };
    try testing.expectEqual(ok, try b.runRow(&save_9));
    b.world.state.operations.len = 0;
    try b.world.operation(61, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(8), .before = .stopped, .save = .{ .checkpoint = @fromBackingInt(9), .taken = true }, .helper_gen = 3 } });
    const restore_base: EffectRow = .{ .id = @fromBackingInt(61), .op = @fromBackingInt(61), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(8), .save = @fromBackingInt(9), .helper_gen = 3 } } };
    try testing.expectEqual(ok, try b.runRow(&restore_base));

    var disk_buf: sys.PathBuf = undefined;
    const disk_fd = try sys.open(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir}), .read);
    defer sys.close(disk_fd);
    var got: [bs]u8 = undefined;
    try testing.expectEqual(bs, try sys.preadFull(disk_fd, &got, bs));
    try testing.expectEqualSlices(u8, &marked, &got);
    try testing.expect(exists(try sys.pathZ(&pbuf, "{s}/base-000000000009.raw", .{dir})));
}

test "a fork failed by the helper removes its disk and adopting an existing disk flushes both folders" {
    const Spy = struct {
        var dst_path: []const u8 = "";
        var src_path: []const u8 = "";
        var flushed_dst = false;
        var flushed_src = false;
        var fail_on: enum { none, dst, src } = .none;

        fn reset(src: []const u8, dst: []const u8, fail_which: @TypeOf(fail_on)) void {
            src_path = src;
            dst_path = dst;
            flushed_dst = false;
            flushed_src = false;
            fail_on = fail_which;
        }

        fn flushDir(path: [:0]const u8) sys.WriteError!void {
            if (std.mem.eql(u8, path, dst_path)) {
                flushed_dst = true;
                if (fail_on == .dst) return error.WriteFailed;
            } else if (std.mem.eql(u8, path, src_path)) {
                flushed_src = true;
                if (fail_on == .src) return error.WriteFailed;
            }
            return sys.flushDir(path);
        }
    };

    // 1. Helper returns `.failed` with `dst/disk.raw` left in place (e.g. post-rename flushDir failed):
    // `forkDisk` must propagate failure and `forkComputer` must remove the unmade fork folder.
    {
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        var f: Fake = undefined;
        try runFake(&b, &f, 1, "main");
        defer f.stop();
        f.keep(.fork);
        f.fork_reply = .{ .err = .{ .code = .failed } };
        const fork = rowOf(try forkOf(&b, 1, 20));
        b.driver.driver().issue(&fork, b.sink);
        try f.waitSent(.fork, 1);

        var dst_buf: sys.PathBuf = undefined;
        const dst = try computerDir(&dst_buf, b.tmp.path(), 20);
        var disk_buf: sys.PathBuf = undefined;
        const disk = try sys.pathZ(&disk_buf, "{s}/{s}", .{ dst, storage.chain.disk_name });
        const fd = try sys.open(disk, .create_exclusive);
        sys.close(fd);
        try writeTestFile(dst, "fork.token", "0011223344556677\n", 0o600);

        f.letGo(.fork);
        try testing.expectEqual(failed, try b.outcomeOf(&fork));
        try testing.expect(!exists(dst));
    }

    // 2. Contrast with `.refused` while `dst/disk.raw` landed from an earlier ask: adopts the disk
    // and flushes both `dst` and `src` (and fails + removes `dst` if either directory flush fails).
    for ([_]@TypeOf(Spy.fail_on){ .none, .dst, .src }) |fail_which| {
        var b: Bench = undefined;
        try b.make(.{ .flush_dir = Spy.flushDir });
        defer b.deinit();
        var f: Fake = undefined;
        try runFake(&b, &f, 1, "main");
        defer f.stop();
        var src_buf: sys.PathBuf = undefined;
        const src = try computerDir(&src_buf, b.tmp.path(), 1);
        var dst_buf: sys.PathBuf = undefined;
        const dst = try computerDir(&dst_buf, b.tmp.path(), 20);
        Spy.reset(src, dst, fail_which);

        f.keep(.fork);
        f.fork_reply = .{ .err = .{ .code = .refused } };
        const fork = rowOf(try forkOf(&b, 1, 20));
        b.driver.driver().issue(&fork, b.sink);
        try f.waitSent(.fork, 1);

        var disk_buf: sys.PathBuf = undefined;
        const disk = try sys.pathZ(&disk_buf, "{s}/{s}", .{ dst, storage.chain.disk_name });
        const fd = try sys.open(disk, .create_exclusive);
        sys.close(fd);

        f.letGo(.fork);
        if (fail_which == .none) {
            try testing.expectEqual(ok, try b.outcomeOf(&fork));
            try testing.expect(Spy.flushed_dst);
            try testing.expect(Spy.flushed_src);
            try testing.expect(exists(disk));
        } else {
            try testing.expectEqual(failed, try b.outcomeOf(&fork));
            try testing.expect(!exists(dst));
        }
    }

    // 3. Restart-adopt: `dst/disk.raw` already exists before `fork_computer` runs (`forkLocked`
    // skips `forkDisk`). Adopting it must flush both `dst` and `src` (and fail + remove `dst` if
    // either flush fails).
    for ([_]@TypeOf(Spy.fail_on){ .none, .dst, .src }) |fail_which| {
        var b: Bench = undefined;
        try b.make(.{ .flush_dir = Spy.flushDir });
        defer b.deinit();
        try b.setUp(1, "main", .limited);
        var src_buf: sys.PathBuf = undefined;
        const src = try computerDir(&src_buf, b.tmp.path(), 1);
        var dst_buf: sys.PathBuf = undefined;
        const dst = try computerDir(&dst_buf, b.tmp.path(), 20);
        try sys.mkdirPrivate(dst);
        var disk_buf: sys.PathBuf = undefined;
        const disk = try sys.pathZ(&disk_buf, "{s}/{s}", .{ dst, storage.chain.disk_name });
        const fd = try sys.open(disk, .create_exclusive);
        sys.close(fd);
        Spy.reset(src, dst, fail_which);

        const got = try b.run(try forkOf(&b, 1, 20));
        if (fail_which == .none) {
            try testing.expectEqual(ok, got);
            try testing.expect(Spy.flushed_dst);
            try testing.expect(Spy.flushed_src);
            try testing.expect(exists(disk));
        } else {
            try testing.expectEqual(failed, got);
            try testing.expect(!exists(dst));
        }
    }
}
