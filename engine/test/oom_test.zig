//! Every allocation that can fail, failed (`tigerstyle-by-place`: the loop, the recorder and the
//! client allocate under a cap, and never swallow a failure). Each entry point that allocates
//! is run twice for every allocation it makes, that allocation failing alone, then with every one
//! after it: it must return `OutOfMemory`, free everything it took, close every descriptor it
//! opened and stop on no assertion. One that carries on after an allocation failed, without
//! saying so, is caught too (`SwallowedOutOfMemoryError`); the runtime may, which writes a line of
//! the record it had no memory for before the next input, and then its record must be whole.
//!
//! The entry points run so: the vault's redaction; JSON of a whole state, plain and through a
//! filter; receipts read, rendered and bundled, from lines whose text must be escaped; a scope of the record opened with lines past its
//! head, written, committed, queried whole and from its blocks, a line of it read again, and
//! verified; a store replayed with the record caught up;
//! the runtime (`loop/runtime.zig`) opened, given a call of every kind that allocates on its way
//! to the disk (a computer, whose record opens its scope, a secret, a labelled checkpoint, whose
//! label the record learns from its effect, a host allowed and read), driver results, a URL a secret's value is
//! taken out of, a tick, then stopped and opened again; the client, its read client and its C
//! interface opened with no engine; the list of hosts read and changed, the recipes listed, and
//! what a window checks and draws, and shows, asks and reads of a presenter, through the C interface; a client's call, read of the whole state and read against a live engine, after which the same client must carry on as if nothing had failed; and the
//! `ravine` command against a live engine: its reads of the status, the whole state, rows, pages,
//! the record of a computer and the engine's own, a receipt and its exports, the panels listed and
//! one folded over a computer's record, and a mutating call,
//! each with nothing leaked, its JSON lines whole, the engine's events moved by what it carried
//! out alone, never an unknown outcome, and the command run again unfailed after. The server's
//! answers to reads and exports are run so by a test of
//! `loop/server.zig`, which reaches them without a socket; the server on its socket, by
//! `test/server_oom_test.zig`.
//!
//! The core, the protocol's codec and the saved formats allocate nothing: they read into and
//! write from buffers given to them. They are reached here through the store and the record,
//! which allocate those buffers.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const receipts = @import("receipts");
const loop = @import("loop");
const client_mod = @import("client");
const ravine = @import("ravine_client");
const drivers = @import("drivers");
const support = @import("support");
const command = @import("command");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const json = io.json;
const SimSys = io.sim_sys.SimSys;
const Failing = support.Failing;
const Vault = loop.secret_vault.Vault;
const testing = std.testing;

/// Runs `step(gpa, extra...)` once for every allocation it makes, that one failing with every one
/// after it, then alone.
fn failEach(comptime step: anytype, extra: anytype) !void {
    try testing.checkAllAllocationFailures(testing.allocator, step, extra);
    try failAlone(.stops, step, extra);
}

/// Runs `step` once for every allocation it makes, that one failing alone. A step that `stops` must
/// return `OutOfMemory`; one that `recovers` may go on, and then checks itself that nothing is lost.
fn failAlone(what: enum { stops, recovers }, comptime step: anytype, extra: anytype) !void {
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: Failing = .{ .child = testing.allocator, .on = false, .fail_at = at };
        const result = @call(.auto, step, .{failing.allocator()} ++ extra);
        if (failing.live != 0) return error.MemoryLeakDetected;
        if (!failing.failed) return result;
        if (result) |_| {
            if (what == .stops) return error.SwallowedOutOfMemoryError;
        } else |err| if (err != error.OutOfMemory) {
            std.debug.print("allocation {d} failed alone: {t}\n", .{ at, err });
            return err;
        }
    }
}

/// The machine of one run: allocated by the test's own allocator, never the one that fails, so
/// that only the code under test meets the failure.
fn machine() SimSys {
    return .init(testing.allocator, .{});
}

/// Fails unless every descriptor the code under test opened is closed.
fn expectClosed(sim: *const SimSys) !void {
    if (sim.openFds() != 0) return error.DescriptorLeaked;
}

const value = "TOPSECRET_ALPHA_9999";

// ---------------------------------------------------------------------------------------------
// The vault, JSON, receipts
// ---------------------------------------------------------------------------------------------

fn vaultRedact(gpa: std.mem.Allocator) !void {
    var v = try Vault.init(gpa);
    defer v.deinit();
    try v.put(@fromBackingInt(1), value);
    try v.put(@fromBackingInt(2), "ALPHA_9999_TAILPIECE");
    const text = "u=" ++ value ++ "&b=VE9QU0VDUkVUX0FMUEhBXzk5OTk&o=TOPSECRET_ALPHA_9999_TAILPIECE";
    const out = try v.redact(gpa, text);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "ALPHA") == null);
}

test "the vault's redaction, every allocation failed" {
    try failEach(vaultRedact, .{});
}

fn jsonOfState(gpa: std.mem.Allocator, state: *const core.State) !void {
    const view = try gpa.create(core.projection.Projection);
    defer gpa.destroy(view);
    view.fill(state);
    const bytes = try json.alloc(gpa, core.projection.Projection, view);
    defer gpa.free(bytes);
    try testing.expect(bytes.len > 0);
}

/// A filter that allocates for every string, as the record's does.
const Upper = struct {
    fn filter(_: *const anyopaque, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
        const out = try gpa.dupe(u8, text);
        for (out) |*c| c.* = std.ascii.toUpper(c.*);
        return out;
    }
};

fn jsonFiltered(gpa: std.mem.Allocator, state: *const core.State) !void {
    const view = try gpa.create(core.projection.Projection);
    defer gpa.destroy(view);
    view.fill(state);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    const marker: u8 = 0;
    json.writeFiltered(&jw, core.projection.Projection, view, .{ .ctx = &marker, .filter_fn = Upper.filter, .gpa = gpa }) catch |err| switch (err) {
        // The writer and the filter fail only for memory.
        error.WriteFailed => return error.OutOfMemory,
    };
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"MAIN\"") != null);
}

test "JSON of a whole state, plain and through a filter that allocates, every allocation failed" {
    const state = try testing.allocator.create(core.State);
    defer testing.allocator.destroy(state);
    core.invariants.fixture(state);
    try failEach(jsonOfState, .{state});
    try failEach(jsonFiltered, .{state});
}

const record_text =
    \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"label":"first"}
    \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"pypi.org","bytes_out":10,"bytes_in":2000}
    \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:01:30.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"fact","kind":"file_change","path":"/src/a.zig"}
    \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:01:40.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"a|b<i>``\u009b\u202e","bytes_out":1,"bytes_in":2}
    \\{"v":1,"seq":5,"prev":"00","time":"2026-11-28T10:01:50.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"fact","kind":"file_change","path":"```</code>\u2028\udb40\udc41"}
    \\{"v":1,"seq":6,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"I fixed the tests."}
    \\{"v":1,"seq":7,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":2,"parent":1}
    \\
;

fn receiptsEveryFormat(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try receipts.parseLines(a, record_text);
    const all = try receipts.marks(a, lines);
    const r = try receipts.receiptEndingAt("c1", lines, all, 2);
    for ([_]receipts.Format{ .markdown, .jsonl }) |format| {
        const text = try receipts.render(a, &r, format, true, true);
        try testing.expect(text.len > 0);
    }
    const b = try receipts.bundle(a, &r, true, true);
    try testing.expect(b.receipt_md.len > 0);
}

test "receipts read, rendered and bundled, every allocation failed" {
    try failEach(receiptsEveryFormat, .{});
}

// ---------------------------------------------------------------------------------------------
// The recorder
// ---------------------------------------------------------------------------------------------

const Note = struct {
    n: u64,

    pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(f.n);
    }
};

const t0: i64 = 1_764_288_000_000_000_000;

/// A scope with committed lines over three segments, and two lines past its head, as a stop
/// leaves them: its open recovers them.
fn writtenScope(sim: *SimSys) !void {
    sim.mkdirDurable("/r");
    const ops = sim.ops();
    var scope = try recorder.Scope.openWithSys(testing.allocator, &ops, "/r/c1", 1);
    defer scope.close();
    scope.segment_size_max = 400;
    for (1..9) |n| try scope.append(t0 + @as(i64, @intCast(n)), "note", .{ .outside_fact = .recorder }, Note{ .n = n });
    try scope.commit();
    try scope.append(t0 + 10, "note", .{ .outside_fact = .recorder }, Note{ .n = 10 });
    try scope.append(t0 + 11, "note", .{ .outside_fact = .recorder }, Note{ .n = 11 });
    scope.closeFd();
}

fn scopeLife(gpa: std.mem.Allocator) !void {
    var sim = machine();
    defer sim.deinit();
    try writtenScope(&sim);
    const ops = sim.ops();
    // What the scope opened is closed whether it ends well or not.
    scopeWork(gpa, &ops) catch |err| {
        try expectClosed(&sim);
        return err;
    };
    try expectClosed(&sim);
}

fn scopeWork(gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    {
        var scope = try recorder.Scope.openWithSys(gpa, ops, "/r/c1", 1);
        defer scope.close();
        scope.segment_size_max = 400;
        try scope.append(t0 + 12, "note", .{ .outside_fact = .recorder }, Note{ .n = 12 });
        try scope.commit();
        const report = try scope.verify();
        try testing.expectEqual(recorder.Outcome.intact, report.outcome);
        // A page from the blocks that hold it, over two segments, and a line of it read again.
        var lines: std.ArrayList(u8) = .empty;
        defer lines.deinit(gpa);
        const from_blocks = try scope.query(gpa, .{ .after_seq = 3, .limit = 5 }, &lines);
        try testing.expectEqual(@as(?u64, 8), from_blocks.next_seq);
        const First = struct {
            at: ?recorder.Located = null,
            fn take(f: *@This(), line: *const recorder.Line) recorder.QueryError!bool {
                f.at = line.at;
                return false;
            }
        };
        var first: First = .{};
        try scope.walk(gpa, 10, .{}, &first, First.take);
        const again = try scope.readLine(gpa, first.at.?);
        defer gpa.free(again);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const page = try recorder.queryWithSys(gpa, ops, "/r/c1", 1, .{ .limit = 5 }, &out);
    try testing.expectEqual(@as(u64, 5), page.lines);
    const report = try recorder.verifyWithSys(gpa, ops, "/r/c1", 1);
    try testing.expectEqual(@as(u64, 11), report.lines);
    _ = (try recorder.readHeadFileWithSys(gpa, ops, "/r/c1")).?;
}

test "a scope opened with lines past its head, written, committed, queried and verified, every allocation failed" {
    try failEach(scopeLife, .{});
}

// ---------------------------------------------------------------------------------------------
// The store and the record of the engine
// ---------------------------------------------------------------------------------------------

fn registerBody() core.input.Body {
    return .{ .register = .{ .origin = .host } };
}

/// A data directory whose store holds a save and inputs after it, and whose record holds their
/// events but the last input's, as a stop between the log and the record leaves them.
fn writtenData(sim: *SimSys) !void {
    const gpa = testing.allocator;
    const ops = sim.ops();
    var dir = try loop.datadir.openWithSys(&ops, "/data");
    defer dir.release();
    var store = try loop.store_mod.Store.open(gpa, &dir, 2);
    defer store.deinit();
    var vault = try Vault.init(gpa);
    defer vault.deinit();
    var rec = try loop.recording.Recording.open(gpa, &dir, &vault, @backingInt(store.state.history));
    defer rec.close();
    const out = try gpa.create(core.Outputs);
    defer gpa.destroy(out);
    for (0..5) |i| {
        const body = registerBody();
        const in = try core.input.fromLog(&body);
        try core.apply(store.state, &in, out);
        const wall = try store.append(&in.body, out.by_new_rule);
        if (i < 4) try rec.record(store.state, out.events.?, wall);
        try store.saveIfDue();
    }
}

fn startEngineData(gpa: std.mem.Allocator) !void {
    var sim = machine();
    defer sim.deinit();
    try writtenData(&sim);
    const ops = sim.ops();
    startWork(gpa, &ops) catch |err| {
        try expectClosed(&sim);
        return err;
    };
    try expectClosed(&sim);
}

fn startWork(gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    var dir = try loop.datadir.openWithSys(ops, "/data");
    defer dir.release();
    var store = try loop.store_mod.Store.open(gpa, &dir, 2);
    defer store.deinit();
    var vault = try Vault.init(gpa);
    defer vault.deinit();
    var rec = try loop.recording.Recording.open(gpa, &dir, &vault, @backingInt(store.state.history));
    defer rec.close();
    // The record catches up with the input its lines did not reach.
    try rec.catchUp(store.state, store.last_wall_ns);
    try testing.expectEqual(store.state.ring.last, rec.engine_scope.last_engine_event);
    const out = try gpa.create(core.Outputs);
    defer gpa.destroy(out);
    const body = registerBody();
    const in = try core.input.fromLog(&body);
    try core.apply(store.state, &in, out);
    const wall = try store.append(&in.body, out.by_new_rule);
    try rec.record(store.state, out.events.?, wall);
    try store.state.check();
}

test "a store replayed and a record caught up and written, every allocation failed" {
    try failEach(startEngineData, .{});
}

// ---------------------------------------------------------------------------------------------
// The runtime: every input the server takes, in the order it takes them
// ---------------------------------------------------------------------------------------------

const Runtime = loop.runtime.Runtime;

/// What the runtime hands out: the answer to the last call.
const Sink = struct {
    answered: ?loop.runtime.Answer = null,

    pub fn applied(_: *Sink, _: *const core.State) void {}
    pub fn answer(s: *Sink, a: loop.runtime.Answer) void {
        s.answered = a;
    }
    pub fn publish(_: *Sink, _: *const core.Outputs) void {}
};

/// A caller of a runtime, as a client on the socket.
const Caller = struct {
    rt: *Runtime,
    sink: Sink = .{},
    session: u64 = 0,
    number: u64 = 1,
    body: *[api.body_size_max]u8,

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    fn register(c: *Caller) !void {
        try c.rt.call(.host, header(.register, 0, 0, ""), "", &c.sink);
        c.session = @backingInt(c.sink.answered.?.registered);
    }

    fn call(c: *Caller, m: api.MutationCall) !void {
        const request: api.Request = .{ .history = c.rt.state().history, .call = m };
        const body = try api.encodeToBuffer(api.Request, &request, c.body);
        c.rt.call(.host, header(.request, c.session, c.number, body), body, &c.sink) catch |err| switch (err) {
            // A call there was no memory to check is not taken, and the engine goes on: the life
            // it is part of ends here all the same.
            error.CallNotTaken => return error.OutOfMemory,
            else => |e| return e,
        };
        switch (c.sink.answered.?) {
            .reply => c.number += 1,
            .refused, .registered => return error.TestUnexpectedResult,
        }
    }

    /// The driver answers every effect under way: done.
    fn drive(c: *Caller) !void {
        var rows: [core.limits.operations]core.EffectRow = undefined;
        var n: usize = 0;
        for (c.rt.state().operations.constSlice()) |*op| {
            rows[n] = op.effectRow();
            n += 1;
        }
        for (rows[0..n]) |*row| try c.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } }, &c.sink);
    }
};

fn runtimeLife(gpa: std.mem.Allocator) !void {
    var sim = machine();
    defer sim.deinit();
    const ops = sim.ops();
    runtimeWork(gpa, &ops) catch |err| {
        try expectClosed(&sim);
        return err;
    };
    try expectClosed(&sim);
}

/// A start, every kind of input that allocates on its way to the disk, a clean stop, and a start
/// that learns again what the inputs left under way.
fn runtimeWork(gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    const body = try testing.allocator.create([api.body_size_max]u8);
    defer testing.allocator.destroy(body);
    const rt = try gpa.create(Runtime);
    defer gpa.destroy(rt);
    try rt.open(gpa, ops, .{ .data = "/data", .segment_size_max = 600 });
    var open = true;
    defer if (open) rt.close(.crash);
    var c: Caller = .{ .rt = rt, .body = body };
    try c.register();
    // A computer: the record opens its scope.
    try c.call(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    try c.drive();
    const main = rt.state().computers.items[0].id;
    // It runs, so a program inside it may ask for a link.
    try c.call(.{ .computers = .{ .start = .{ .computer = main } } });
    try c.drive();
    // A secret: the vault keeps its value.
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    try c.call(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("github"), .allowed_hosts = hosts, .value = try api.SecretValue.init(value) } } });
    // A checkpoint with a label, still being made when the engine stops.
    try c.call(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("first") } } });
    try c.call(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } });
    try c.call(.{ .network = .{ .read_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } });
    // A URL that holds the value is dropped without entering state or the record (`link-channel-rule`).
    try rt.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main, .helper_gen = 1, .url = try api.Url.init("https://login.example.com/?code=" ++ value) } } }, &c.sink);
    try testing.expectEqual(@as(u64, 1), rt.stats.dropped);
    try testing.expectEqual(@as(usize, 0), rt.state().links.len);
    try testing.expectEqual(@as(usize, 1), rt.vault.count());
    try rt.tick(try ops.awakeNs(), &c.sink);
    // Made after the start that follows a clean stop: its event carries its label, which its
    // line is made from.
    open = false;
    rt.close(.clean);
    try rt.open(gpa, ops, .{ .data = "/data", .segment_size_max = 600 });
    open = true;
    try c.drive();
    var seq = rt.state().ring.last;
    const reached = while (seq > 0) : (seq -= 1) {
        const r = rt.state().ring.get(seq) orelse break null;
        switch (r.event) {
            .computer_checkpoint => |e| break e,
            else => {},
        }
    } else null;
    try testing.expectEqualStrings("first", reached.?.label.?.slice());
    try testing.expect(reached.?.taken);
    // What a want of memory kept from the record is written before the next input.
    try c.register();
    try testing.expect(!rt.record_behind);
    try testing.expectEqual(rt.state().ring.last, rt.recording.engine_scope.last_engine_event);
    try testing.expectEqual(recorder.Outcome.intact, (try rt.recording.engine_scope.verify()).outcome);
    try testing.expectEqual(recorder.Outcome.intact, (try rt.recording.existingScope(@backingInt(main)).?.verify()).outcome);
}

test "the runtime: a start, every input that allocates, a stop and a start again, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, runtimeLife, .{});
    // An input that is durable and lacks the memory for its lines is answered, and the next writes
    // them (`Runtime.catchUpRecord`).
    try failAlone(.recovers, runtimeLife, .{});
}

// ---------------------------------------------------------------------------------------------
// The client and its C interface
// ---------------------------------------------------------------------------------------------

fn clientWithNoEngine(gpa: std.mem.Allocator) !void {
    var tmp_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&tmp_buf, "/tmp/ravine-oom-none-{d}", .{std.c.getpid()});
    const c = client_mod.Client.open(gpa, data, .{ .retries = 0, .io_timeout_ms = 100 }) catch |err| switch (err) {
        error.EngineUnreachable => null,
        error.OutOfMemory => return error.OutOfMemory,
        error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
    };
    if (c) |found| {
        found.close();
        return error.TestUnexpectedResult;
    }
    const r = client_mod.ReadClient.open(gpa, data, .{ .retries = 0, .io_timeout_ms = 100 }) catch |err| switch (err) {
        error.EngineUnreachable => return,
        error.OutOfMemory => return error.OutOfMemory,
        error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
    };
    r.close();
    return error.TestUnexpectedResult;
}

test "a client that finds no engine, every allocation failed" {
    try failEach(clientWithNoEngine, .{});
}

/// The status of a call, as the allocation that failed in it shows: `out_of_memory`, or a failure
/// with no message, whose message is the one allocation it could not make.
fn statusOf(st: ravine.RavineStatus) !void {
    var s = st;
    defer _ = ravine.ravine_buf_free(&s.message);
    if (s.code == @backingInt(ravine.Code.out_of_memory)) return error.OutOfMemory;
    if (s.code != 0 and s.message.ptr == null) return error.OutOfMemory;
}

fn cInterfaceWithNoEngine(gpa: std.mem.Allocator) !void {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    try statusOf(ravine.ravine_client_init());
    defer {
        const st = ravine.ravine_client_deinit();
        if (st.code != 0) std.debug.panic("ravine_client_deinit: {d}: a handle or a buffer was left open", .{st.code});
    }
    var tmp_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&tmp_buf, "/tmp/ravine-oom-none-{d}", .{std.c.getpid()});
    var handle: ravine.RavineClient = 0;
    // No engine: the open fails by name, its message a buffer the caller frees.
    const st = ravine.ravine_client_open(.{ .ptr = data.ptr, .len = data.len }, &handle);
    try statusOf(st);
    try testing.expectEqual(@as(ravine.RavineClient, 0), handle);
}

test "the C interface's open with no engine, every allocation failed" {
    try failEach(cInterfaceWithNoEngine, .{});
}

/// The list of hosts through the C interface: read, and changed in every way a change is asked for.
fn hostsOverC(gpa: std.mem.Allocator) !void {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("oom-hosts");
    defer tmp.remove();
    // The entries a new server's address is looked for in.
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/ssh", .{tmp.path()});
    try sys.mkdirPrivate(ssh_dir);
    try sys.writeFileAtomic(ssh_dir, "config", "Host main\n");
    const data: ravine.RavineStr = .{ .ptr = tmp.path().ptr, .len = tmp.path().len };
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    for ([_][]const u8{ "check", "add", "seen", "update_path", "remove" }) |what| {
        var buf: [256]u8 = undefined;
        const change = try std.fmt.bufPrint(&buf, "{{\"change\":\"{s}\",\"host\":{{\"name\":\"devbox\",\"ssh_target\":\"me@devbox\",\"remote_data_dir\":\"/srv/ravine\",\"last_seen_ns\":1,\"os\":\"linux\"}}}}", .{what});
        try statusOf(ravine.ravine_hosts_change(data, .{ .ptr = change.ptr, .len = change.len }, &out));
        errdefer _ = ravine.ravine_buf_free(&out);
        try testing.expectEqualStrings("{\"v\":10,\"error\":null}", out.ptr.?[0..out.len]);
        try statusOf(ravine.ravine_buf_free(&out));
        try statusOf(ravine.ravine_hosts_read(data, &out));
        try statusOf(ravine.ravine_buf_free(&out));
    }
    try statusOf(ravine.ravine_hosts_infer_name(.{ .ptr = "me@dev.example.com", .len = 18 }, &out));
    try statusOf(ravine.ravine_buf_free(&out));
}

test "the list of hosts read and changed through the C interface, every allocation failed" {
    try failEach(hostsOverC, .{});
}

/// The recipes registered in `data`, listed through the C interface with an answer that holds `held`.
fn recipesOverC(gpa: std.mem.Allocator, data: []const u8, held: []const u8) !void {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try statusOf(ravine.ravine_recipes_list(.{ .ptr = data.ptr, .len = data.len }, &out));
    errdefer _ = ravine.ravine_buf_free(&out);
    try testing.expect(std.mem.indexOf(u8, out.ptr.?[0..out.len], held) != null);
    try statusOf(ravine.ravine_buf_free(&out));
}

test "the recipes listed through the C interface, every allocation failed" {
    var tmp = try support.TmpDir.make("oom-recipes");
    defer tmp.remove();
    try support.registerRecipe(tmp.path(), "dev", support.recipe_lock);
    try support.registerRecipe(tmp.path(), "old", "{\"lock_version\":1}");
    try failEach(recipesOverC, .{ @as([]const u8, tmp.path()), "\"allowed_hosts\":[\"github.com\"],\"required_secrets\":[\"GITHUB_TOKEN\"]" });
    // A file where the recipes are to be is no folder of them.
    var unread = try support.TmpDir.make("oom-recipes-unread");
    defer unread.remove();
    try sys.writeFileAtomic(unread.path(), "recipes", "");
    try failEach(recipesOverC, .{ @as([]const u8, unread.path()), "\"error\":\"read_failed\"" });
}

/// What a window checks through the C interface that takes memory to answer: the place of an export, what a
/// preview loads, and the word of each check that refuses.
fn checksOverC(gpa: std.mem.Allocator) !void {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try statusOf(ravine.ravine_export_path(.{ .ptr = "/r.md", .len = 5 }, &out));
    try statusOf(ravine.ravine_buf_free(&out));
    const request = "{\"history\":\"h\",\"computer\":7,\"url\":\"\",\"addresses\":[{\"guest_port\":3000,\"host_port\":49152}]}";
    try statusOf(ravine.ravine_preview_check(.{ .ptr = request, .len = request.len }, &out));
    try statusOf(ravine.ravine_buf_free(&out));
    const invalid_input = @backingInt(api.ErrorCode.invalid_input);
    try refusedOf(invalid_input, ravine.ravine_text_check(@backingInt(ravine.appcore.validate.TextKind.link), .{ .ptr = "x", .len = 1 }));
    try refusedOf(invalid_input, ravine.ravine_attach_check(core.limits.secrets_per_computer, 0, 0));
    try refusedOf(invalid_input, ravine.ravine_export_path(.{ .ptr = "r.md", .len = 4 }, &out));
    try refusedOf(@backingInt(ravine.Code.invalid_argument), ravine.ravine_preview_check(.{ .ptr = "{}", .len = 2 }, &out));
}

/// `statusOf` of a call that must refuse with `code`.
fn refusedOf(code: i32, st: ravine.RavineStatus) !void {
    try statusOf(st);
    try testing.expectEqual(code, st.code);
}

test "what a window checks through the C interface, every allocation failed" {
    try failEach(checksOverC, .{});
}

/// An allocator for a step with threads of its own: it takes them one at a time, and never grows a block in
/// its place, which would depend on what another took beside it. The step then allocates as often each time.
const Steady = struct {
    child: std.mem.Allocator,
    mutex: sys.Mutex = .{},

    fn allocator(s: *Steady) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *Steady = @ptrCast(@alignCast(ctx));
        s.mutex.lock();
        defer s.mutex.unlock();
        return s.child.rawAlloc(len, alignment, ra);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const s: *Steady = @ptrCast(@alignCast(ctx));
        s.mutex.lock();
        defer s.mutex.unlock();
        s.child.rawFree(memory, alignment, ra);
    }
};

/// How many descriptors this process has open.
fn openDescriptors() usize {
    var count: usize = 0;
    for (0..256) |fd| count += @intFromBool(sys.isOpen(@intCast(fd)));
    return count;
}

/// A record read, put in a presenter and drawn through the C interface: its receipts are cut in memory.
fn presenterOverC(failing: std.mem.Allocator) !void {
    var steady: Steady = .{ .child = failing };
    const gpa = steady.allocator();
    const descriptors = openDescriptors();
    defer std.debug.assert(openDescriptors() == descriptors);
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    const config = "{\"hosts\":[{}]}";
    var p: ravine.RavinePresenter = 0;
    try codeOf(ravine.ravine_presenter_open(config, config.len, &p));
    defer _ = ravine.ravine_presenter_close(p, 0, 0);
    try ravine.withPresenter(p, {}, struct {
        fn put(_: void, presenter: *ravine.appcore.presenter.Presenter) anyerror!void {
            const head = "\"prev\":\"" ++ @as([64]u8, @splat('0')) ++ "\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"is\":\"fact\",\"source\":";
            presenter.mu.lock();
            defer presenter.mu.unlock();
            const f = try presenter.feedFor(0, 1);
            var reading: ravine.appcore.feed.Reading = .ofAll(0);
            defer reading.deinit(presenter.gpa);
            try reading.take(presenter.gpa, "{\"v\":1,\"seq\":1," ++ head ++ "{\"outside\":\"boundary\"},\"kind\":\"model_call\",\"model\":\"opus\"}\n" ++
                "{\"v\":1,\"seq\":2," ++ head ++ "{\"engine_event\":1},\"kind\":\"computer_checkpoint\",\"checkpoint\":1,\"parent\":null,\"taken\":true}\n" ++
                "{\"v\":1,\"seq\":3," ++ head ++ "{\"outside\":\"disk_tap\"},\"kind\":\"file_change\",\"path\":\"/a\"}\n" ++
                "{\"v\":1,\"seq\":4," ++ head ++ "{\"outside\":\"disk_tap\"},\"kind\":\"disk_gap\"}\n");
            try f.settle(presenter.gpa, &reading);
        }
    }.put);
    var len: usize = 0;
    var counts: ravine.RavineStratumCounts = undefined;
    var slots: [1]ravine.RavineReceiptSlot = undefined;
    try codeOf(ravine.ravine_presenter_receipt_aperture(p, 0, 1, 0, 1, &counts, &slots, slots.len, &len));
    try testing.expectEqual(@as(u64, 1), counts.total);
    var columns: [1]ravine.RavineGrainCol = undefined;
    const asked: ravine.RavineGrainReq = .{ .computer = 1, .t0_ns = 0, .t1_ns = std.math.maxInt(i64), .from_checkpoint = 0, .to_checkpoint = 1, .host = 0, .keeps_later = false };
    try codeOf(ravine.ravine_presenter_grain_project(p, &asked, &columns, columns.len, &len));
    try testing.expectEqual(@as(u64, 1), columns[0].counts[0]);

    // What a window shows, asks and reads: another host followed, and a job of this Mac waited for.
    const view = "{\"computer\":1,\"record\":{\"search\":\"opus\"},\"docks\":[{\"kind\":\"secrets\"}]}";
    try codeOf(ravine.ravine_presenter_show(p, view, view.len));
    var id: u64 = 0;
    const follow = "{\"do\":{\"kind\":\"follow_host\",\"data\":{\"name\":\"dev\"}}}";
    try codeOf(ravine.ravine_presenter_act(p, follow, follow.len, null, 0, &id));
    try testing.expectEqual(@as(u64, 1), id);
    const local = "{\"do\":{\"kind\":\"local\",\"data\":{\"op\":\"hosts_read\",\"args\":{\"data_dir\":\"/nonexistent\"}}}}";
    try codeOf(ravine.ravine_presenter_act(p, local, local.len, null, 0, &id));
    var out: [4096]u8 = undefined;
    const rows = "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"to\":1,\"count\":5}}";
    try codeOf(ravine.ravine_presenter_read(p, rows, rows.len, &out, out.len, &len));
    for ([_][]const u8{ "\"seq\":2,", "\"seq\":1,", "\"held\":4,", "\"receipt_status\":\"cut\",\"segments\":[{\"computer\":1,\"name\":\"computer #1\"," }) |holds| try testing.expect(std.mem.indexOf(u8, out[0..len], holds) != null);
    for ([_][2][]const u8{
        .{ "{\"kind\":\"record_rows\",\"data\":{\"computer\":1,\"to\":9,\"count\":5}}", "\"receipt_status\":\"unknown\",\"segments\":[]}" },
        .{ "{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":1}}", "{\"v\":10,\"checkpoint\":1,\"file_changes\":[{\"seq\":3,\"sub\":0,\"row\":" },
        .{ "{\"kind\":\"since_checkpoint\",\"data\":{\"computer\":1}}", "\"file_gaps\":[{\"seq\":4," },
        .{ "{\"kind\":\"grain_gaps\",\"data\":{\"computer\":1}}", "{\"v\":10,\"gap_times\":[1795860000000000000]}" },
        .{ "{\"kind\":\"history_rows\",\"data\":{\"count\":5}}", "\"computer_names\":{}}" },
        .{ "{\"kind\":\"fleet\"}", "\"hosts\":[{" },
    }) |case| {
        try codeOf(ravine.ravine_presenter_read(p, case[0].ptr, case[0].len, &out, out.len, &len));
        try testing.expect(std.mem.indexOf(u8, out[0..len], case[1]) != null);
    }
    // No engine is there to check a record.
    const verify = "{\"do\":{\"kind\":\"verify_record\",\"data\":{\"computer\":1}}}";
    var checked: u64 = 0;
    const code = ravine.ravine_presenter_act(p, verify, verify.len, null, 0, &checked);
    if (code != @backingInt(api.ErrorCode.engine_unreachable)) try codeOf(code);
    // From here on this thread allocates nothing, however often it looks.
    var versions: ravine.RavineVersions = undefined;
    while (true) {
        try codeOf(ravine.ravine_presenter_poll_versions(p, &versions));
        var query: [64]u8 = undefined;
        const asks = try std.fmt.bufPrint(&query, "{{\"kind\":\"job_result\",\"data\":{{\"id\":{d}}}}}", .{id});
        try codeOf(ravine.ravine_presenter_read(p, asks.ptr, asks.len, &out, out.len, &len));
        if (std.mem.indexOf(u8, out[0..len], "\"state\":\"ended\"") != null) {
            const no_memory = std.fmt.comptimePrint("\"code\":{d}", .{@backingInt(ravine.Code.out_of_memory)});
            if (std.mem.indexOf(u8, out[0..len], no_memory) != null) return error.OutOfMemory;
            break;
        }
        try testing.expect(try io.socket.pollReadable(ravine.ravine_presenter_wake_fd(p), 5_000));
    }
}

/// The fleet read through the C interface, its length first, of a host shown at `state`, where a request waits
/// for an answer.
fn fleetOverC(failing: std.mem.Allocator, state: *const core.State) !void {
    var steady: Steady = .{ .child = failing };
    const descriptors = openDescriptors();
    defer std.debug.assert(openDescriptors() == descriptors);
    ravine.useAllocator(steady.allocator());
    defer ravine.useAllocator(null);
    const config = "{\"hosts\":[{}]}";
    var p: ravine.RavinePresenter = 0;
    try codeOf(ravine.ravine_presenter_open(config, config.len, &p));
    defer _ = ravine.ravine_presenter_close(p, 0, 0);
    try ravine.withPresenter(p, state, struct {
        fn put(of: *const core.State, presenter: *ravine.appcore.presenter.Presenter) anyerror!void {
            presenter.mu.lock();
            defer presenter.mu.unlock();
            const host = presenter.hosts.items[0];
            host.shown = try presenter.gpa.create(core.projection.Projection);
            host.shown.?.fill(of);
            host.epoch = 1;
        }
    }.put);
    const fleet = "{\"kind\":\"fleet\"}";
    var out: [4096]u8 = undefined;
    var needed: usize = 0;
    const code = ravine.ravine_presenter_read(p, fleet, fleet.len, &out, 1, &needed);
    if (code != @backingInt(ravine.Code.buffer_too_small)) {
        try codeOf(code);
        return error.TestUnexpectedResult;
    }
    var len: usize = 0;
    try codeOf(ravine.ravine_presenter_read(p, fleet, fleet.len, &out, out.len, &len));
    try testing.expectEqual(needed, len);
    for ([_][]const u8{ "\"waiting_asks\":1,\"ask_revision\":1}", "\"held_asks\":[{\"computer\":1,\"fingerprint\":\"0707", "\"host\":\"unlisted.example\"" }) |holds| {
        try testing.expect(std.mem.indexOf(u8, out[0..len], holds) != null);
    }
}

test "the fleet read while a request waits for an answer, every allocation failed" {
    const state = try testing.allocator.create(core.State);
    defer testing.allocator.destroy(state);
    core.invariants.fixture(state);
    try failEach(fleetOverC, .{@as(*const core.State, state)});
}

/// `statusOf` of a call that answers a code alone.
fn codeOf(code: i32) !void {
    if (code == @backingInt(ravine.Code.out_of_memory)) return error.OutOfMemory;
    try testing.expectEqual(@as(i32, 0), code);
}

test "a record drawn through the C interface, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, presenterOverC, .{});
    // A line read lacks nothing when no memory could be kept for it from the one before.
    try failAlone(.recovers, presenterOverC, .{});
}

/// What a host reads of a record's lines, and asks of the files and the receipts they hold.
fn recordOverC(gpa: std.mem.Allocator) !void {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    const head = "\"prev\":\"" ++ @as([64]u8, @splat('0')) ++ "\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"is\":\"fact\",\"source\":";
    const opened = "{\"v\":1,\"seq\":1," ++ head ++ "{\"outside\":\"recorder\"},\"kind\":\"mark\",\"mark\":\"count_open\",\"count\":{\"id\":7,\"source\":{\"outside\":\"disk_tap\"}},\"process\":70,\"source_version\":2}";
    const taken = "{\"v\":1,\"seq\":2," ++ head ++ "{\"engine_event\":1},\"kind\":\"computer_checkpoint\",\"checkpoint\":1,\"parent\":null,\"taken\":true}";
    const gap = "{\"v\":1,\"seq\":3," ++ head ++ "{\"outside\":\"recorder\"},\"kind\":\"gap\",\"count\":{\"id\":7},\"first\":1,\"missing\":1}";
    const again = "{\"v\":1,\"seq\":4," ++ head ++ "{\"engine_event\":2},\"kind\":\"computer_checkpoint\",\"checkpoint\":2,\"parent\":1,\"taken\":true}";
    const told = "\"lines\":[" ++ opened ++ "," ++ taken ++ "," ++ gap ++ "," ++ again ++ "],\"places\":[{\"source\":\"disk_tap\",\"count\":7,\"since\":0}]";
    const cut = "{\"computer\":1,\"from\":1,\"to\":2,\"records\":[{\"computer\":1,\"origin\":{\"set_up\":{}}," ++ told ++ ",\"held_from\":0,\"first\":1,\"let_go\":null,\"unreadable\":[{\"seq\":null,\"after\":null}]}]}";
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    const lines = opened ++ "\n{\"seq\":9,\"seq\":9}\n" ++ gap;
    try statusOf(ravine.ravine_record_read(.{ .ptr = lines, .len = lines.len }, .{ .present = false, .value = 0 }, &out));
    const read = std.mem.count(u8, out.ptr.?[0..out.len], "\n");
    try statusOf(ravine.ravine_buf_free(&out));
    try testing.expectEqual(@as(usize, 3), read);
    try statusOf(ravine.ravine_line_places(.{ .ptr = "{" ++ told ++ "}", .len = told.len + 2 }, &out));
    try statusOf(ravine.ravine_buf_free(&out));
    try statusOf(ravine.ravine_receipt_cut(.{ .ptr = cut, .len = cut.len }, &out));
    errdefer _ = ravine.ravine_buf_free(&out);
    try testing.expect(std.mem.indexOf(u8, out.ptr.?[0..out.len], "\"after\":2,\"through\":4,\"kept\":{") != null);
    try statusOf(ravine.ravine_buf_free(&out));
}

test "a record's lines read and its receipts cut through the C interface, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, recordOverC, .{});
    // As above: each line is read with memory of its own when none was kept for it.
    try failAlone(.recovers, recordOverC, .{});
}

/// The engine found, started and seen through the C interface.
fn launchOverC(gpa: std.mem.Allocator, data: []const u8) !void {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    const config = "{\"data_dir\":\"/d\",\"executable_dir\":\"/App/Contents/MacOS\",\"environment\":{\"RAVINE_ENGINE_BIN\":\"/bin/sh\"},\"keychain_in_memory\":true,\"log_path\":\"/l\"}";
    try statusOf(ravine.ravine_launcher_resolve(.{ .ptr = config, .len = config.len }, &out));
    try statusOf(ravine.ravine_buf_free(&out));
    const plan = "{\"executable\":\"/usr/bin/true\",\"arguments\":[\"--data\"]}";
    const env = "{\"HOME\":\"/h\"}";
    var pid: i32 = 0;
    try statusOf(ravine.ravine_launcher_spawn(.{ .ptr = plan, .len = plan.len }, .{ .ptr = null, .len = 0 }, .{ .ptr = env, .len = env.len }, &pid));
    try testing.expectEqual(io.proc.Ended{ .exited = 0 }, io.proc.wait(pid));
    try statusOf(ravine.ravine_base_image_status(.{ .ptr = data.ptr, .len = data.len }, .{ .present = false, .value = 0 }, &out));
    errdefer _ = ravine.ravine_buf_free(&out);
    try testing.expect(std.mem.indexOf(u8, out.ptr.?[0..out.len], "\"state\":\"ready\"") != null);
    try statusOf(ravine.ravine_buf_free(&out));
}

test "the engine found and started through the C interface, every allocation failed" {
    var tmp = try support.TmpDir.make("oom-launch");
    defer tmp.remove();
    var buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&buf, "{s}/base", .{tmp.path()});
    try sys.mkdirPrivate(base);
    try sys.writeFileAtomic(base, "status.json", "{\"state\":\"ready\",\"downloaded_bytes\":9,\"total_bytes\":9,\"image\":\"Ubuntu\",\"message\":\"\"}");
    try failEach(launchOverC, .{@as([]const u8, tmp.path())});
}

/// A call, a read of the whole state and a read, each answered as it should be.
fn clientSteps(c: *client_mod.Client, gpa: std.mem.Allocator, computer: api.ComputerId, mode: api.NetworkMode) !void {
    const set: api.MutationCall = .{ .network = .{ .set_mode = .{ .computer = computer, .mode = mode } } };
    switch (try c.call(&set)) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("set_mode refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    }
    switch (try c.snapshot()) {
        .ok => |whole| gpa.destroy(whole),
        .refused => |code| {
            std.debug.print("snapshot refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    }
    const list = try c.readReply(&.{ .computers = .list });
    defer gpa.destroy(list);
    try testing.expectEqual(std.meta.Tag(api.ReadReply).computers_list, api.tagOf(api.ReadReply, list));
}

test "a client against a live engine, every allocation failed, then carrying on" {
    const gpa = testing.allocator;
    var tmp = try support.TmpDir.make("oom-client");
    defer tmp.remove();
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var running = true;
    defer if (running) r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    const computer = blk: {
        const c = try client_mod.Client.open(gpa, tmp.path(), .{});
        defer c.close();
        const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } };
        const id = (try c.call(&setup)).accepted.computer.computer;
        // Secrets with long hosts, so the whole state comes in more than one message, and a
        // read of it can be cut short with the rest of it still on the connection.
        const secrets = @min(core.limits.secrets, 40);
        for (0..secrets) |i| {
            var hosts: api.SecretHosts = .{};
            for (0..api.secret_hosts_max) |j| {
                var host_buf: [api.Host.capacity]u8 = undefined;
                const label: [60]u8 = @splat('a' + @as(u8, @intCast(j)));
                try hosts.append(try api.Host.init(try std.fmt.bufPrint(&host_buf, "s{d}{s}.{s}.{s}.example.com", .{ i, label, label, label })));
            }
            var name_buf: [16]u8 = undefined;
            var value_buf: [24]u8 = undefined;
            const add: api.MutationCall = .{ .secrets = .{ .add = .{
                .name = try api.SecretName.init(try std.fmt.bufPrint(&name_buf, "secret{d}", .{i})),
                .allowed_hosts = hosts,
                .value = try api.SecretValue.init(try std.fmt.bufPrint(&value_buf, "tok_{d}_value", .{i})),
            } } };
            _ = (try c.call(&add)).accepted.secret;
        }
        if (core.limits.secrets >= 40) {
            const whole = try c.read(&.{ .engine = .snapshot });
            defer whole.deinit(gpa);
            try testing.expect(whole.bytes.len > api.ChunkBytes.capacity);
        }
        break :blk id;
    };
    const modes = [_]api.NetworkMode{ .open, .closed, .limited };
    for ([_]bool{ false, true }) |on| for (0..5000) |k| {
        errdefer std.debug.print("allocation {d} failed, and those after it: {}\n", .{ k, on });
        var failing: Failing = .{ .child = gpa, .on = on };
        const c = try client_mod.Client.open(failing.allocator(), tmp.path(), .{ .retry_delay_ms = 10, .io_timeout_ms = 5000 });
        defer c.close();
        // Allocation `k` from here on fails, whichever of the three it is in.
        failing.fail_at = failing.count + k;
        try support.waitIdle(tmp.path());
        const result = clientSteps(c, failing.allocator(), computer, modes[k % modes.len]);
        const failed = failing.failed;
        failing.fail_at = Failing.never;
        if (result) |_| {
            if (failed) return error.SwallowedOutOfMemoryError;
        } else |err| if (err != error.OutOfMemory) return err;
        // The same client carries on: a call that took a number is never sent again as another
        // call, and a read cut short leaves nothing for the next one to read.
        try support.waitIdle(tmp.path());
        try clientSteps(c, failing.allocator(), computer, modes[(k + 1) % modes.len]);
        if (!failed) break;
    } else return error.TestUnexpectedResult;
    running = false;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// The command
// ---------------------------------------------------------------------------------------------

/// The number of the engine's last event, read without a session, so that reading it moves
/// nothing.
fn lastEvent(reads: *client_mod.ReadClient) !u64 {
    const r = try reads.readReply(&.{ .engine = .status });
    defer testing.allocator.destroy(r);
    return switch (client_mod.replyAs(.engine_status, r)) {
        .answer => |st| @backingInt(st.event_seq),
        .refused, .other => error.TestUnexpectedResult,
    };
}

/// Runs the command line `args` with `gpa`, its output written apart from it.
fn runCommand(gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer.Allocating) error{OutOfMemory}!?command.failure.Failure {
    var err_buf: [4096]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const env: io.default_data.TestEnv = .{ .pairs = &.{} };
    const world: command.World = .{ .gpa = gpa, .out = &out.writer, .err = &err, .env = env.env(), .stdin = -1, .cwd = "/tmp" };
    const req = command.parse.parse(args);
    return command.execute(&world, &req);
}

/// Each line of `text` is one JSON object with its version: the record's own for a line of the
/// record, the form's for any other; and there is one at least.
fn expectWholeLines(text: []const u8, version: u16) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var seen: usize = 0;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        seen += 1;
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        try testing.expectEqual(@as(i64, version), parsed.value.object.get("v").?.integer);
    }
    try testing.expect(seen > 0);
}

test "the command against a live engine, every allocation failed, then carrying on" {
    const gpa = testing.allocator;
    var tmp = try support.TmpDir.make("oom-command");
    defer tmp.remove();
    var out_dir = try support.TmpDir.make("oom-command-out");
    defer out_dir.remove();
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var running = true;
    defer if (running) r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    const d = tmp.path();
    // A computer and two checkpoints of it: receipt 2 ends at the second.
    for ([_][]const []const u8{
        &.{ "--data", d, "computers", "setup", "main", "limited" },
        &.{ "--data", d, "checkpoints", "create", "1", "--label", "before" },
        &.{ "--data", d, "checkpoints", "create", "1" },
    }) |args| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try testing.expectEqual(@as(?command.failure.Failure, null), try runCommand(gpa, args, &out));
        try support.waitIdle(d);
    }
    var dest_buf: sys.PathBuf = undefined;
    const dest = try out_dir.sub(&dest_buf, "receipt.md");
    const reads = try client_mod.ReadClient.open(gpa, d, .{});
    defer reads.close();
    const Case = struct { args: []const []const u8, json: ?u16 = null, mutates: bool = false };
    const cases = [_]Case{
        .{ .args = &.{ "engine", "status", "--json" }, .json = api.version },
        .{ .args = &.{ "engine", "snapshot" } },
        .{ .args = &.{ "computers", "list" } },
        .{ .args = &.{ "checkpoints", "list", "1" } },
        .{ .args = &.{ "record", "query", "1" } },
        .{ .args = &.{ "record", "query", "--json" }, .json = 1 },
        .{ .args = &.{ "receipts", "get", "2" } },
        .{ .args = &.{ "receipts", "export", "2" } },
        .{ .args = &.{ "receipts", "export", "2", "--dest-path", dest, "--json" }, .json = api.version },
        .{ .args = &.{ "panels", "list" } },
        .{ .args = &.{ "panels", "list", "--json" }, .json = api.version },
        .{ .args = &.{ "panels", "show", "1", "anthropic", "anthropic-traffic" } },
        .{ .args = &.{ "panels", "show", "1", "anthropic", "anthropic-traffic", "--json" }, .json = api.version },
        .{ .args = &.{ "extensions", "list" } },
        .{ .args = &.{ "extensions", "list", "--json" }, .json = api.version },
        .{ .args = &.{ "extensions", "inspect", "anthropic", "--computer", "1" } },
        .{ .args = &.{ "extensions", "inspect", "anthropic", "--json" }, .json = api.version },
        .{ .args = &.{ "ports", "list", "1" } },
        .{ .args = &.{ "network", "allow_host", "1", "pypi.org", "--json" }, .json = api.version, .mutates = true },
        .{ .args = &.{ "network", "read_host", "1", "pypi.org", "--json" }, .json = api.version, .mutates = true },
    };
    for (cases) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--data", d });
        try full.appendSlice(gpa, case.args);
        for ([_]bool{ false, true }) |on| for (0..5000) |k| {
            errdefer std.debug.print("ravine {s} {s}, allocation {d} failed, and those after it: {}\n", .{ case.args[0], case.args[1], k, on });
            var failing: Failing = .{ .child = gpa, .on = on, .fail_at = k };
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            const before = try lastEvent(reads);
            const got = runCommand(failing.allocator(), full.items, &out);
            const moved = try lastEvent(reads) - before;
            if (!failing.failed) {
                // Every allocation the command makes was failed in turn: this run failed none.
                try testing.expectEqual(@as(?command.failure.Failure, null), try got);
                if (case.json) |v| try expectWholeLines(out.written(), v);
                break;
            }
            if (got) |failed| {
                const f = failed orelse return error.TestUnexpectedResult;
                switch (f) {
                    .out_of_memory => {},
                    // Never a call sent and its outcome unknown, nor any other failure.
                    else => {
                        std.debug.print("failed with {s}\n", .{command.failure.nameOf(f)});
                        return error.TestUnexpectedResult;
                    },
                }
            } else |err| switch (err) {
                error.OutOfMemory => {},
            }
            // A read moves no event. A mutating call whose allocation failed was never sent:
            // at most its session was opened.
            if (case.mutates) try testing.expect(moved <= 1) else try testing.expectEqual(@as(u64, 0), moved);
            // The same command, run again unfailed, does what it is asked.
            var again: std.Io.Writer.Allocating = .init(gpa);
            defer again.deinit();
            const before_again = try lastEvent(reads);
            try testing.expectEqual(@as(?command.failure.Failure, null), try runCommand(gpa, full.items, &again));
            if (case.json) |v| try expectWholeLines(again.written(), v);
            if (!case.mutates) try testing.expectEqual(before_again, try lastEvent(reads));
        } else return error.TestUnexpectedResult;
    }
    // And the engine answers as before.
    var status: std.Io.Writer.Allocating = .init(gpa);
    defer status.deinit();
    try testing.expectEqual(@as(?command.failure.Failure, null), try runCommand(gpa, &.{ "--data", d, "engine", "status", "--json" }, &status));
    try expectWholeLines(status.written(), api.version);
    running = false;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Planted: what the sweep catches
// ---------------------------------------------------------------------------------------------

fn swallows(gpa: std.mem.Allocator) !void {
    const buf = gpa.alloc(u8, 16) catch return;
    gpa.free(buf);
}

test "planted: an allocation failure carried on from without a word is caught" {
    try testing.expectError(error.SwallowedOutOfMemoryError, failEach(swallows, .{}));
}

/// Takes a failed allocation for nothing to read, then allocates again.
fn takesForNothing(gpa: std.mem.Allocator) !void {
    if (gpa.alloc(u8, 16)) |buf| gpa.free(buf) else |_| {}
    gpa.free(try gpa.alloc(u8, 16));
}

test "planted: an allocation failure hidden by the next one is caught" {
    try testing.checkAllAllocationFailures(testing.allocator, takesForNothing, .{});
    try testing.expectError(error.SwallowedOutOfMemoryError, failEach(takesForNothing, .{}));
}

fn opensThenFails(gpa: std.mem.Allocator) !void {
    var sim = machine();
    defer sim.deinit();
    sim.mkdirDurable("/r");
    const ops = sim.ops();
    const fd = try ops.open("/r/f", .write_create);
    const buf = gpa.alloc(u8, 16) catch |err| {
        try expectClosed(&sim);
        return err;
    };
    defer gpa.free(buf);
    ops.close(fd);
}

test "planted: a descriptor left open when an allocation fails is caught" {
    try testing.expectError(error.DescriptorLeaked, failEach(opensThenFails, .{}));
}
