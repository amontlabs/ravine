//! A log an older build wrote replays to what that build held: the same rules, computers, asks and
//! ports, and the same input, event, operation and effect numbers, with the record beside it.
//!
//! Each file of `fixtures/log-preview-1/` is a data directory as the engine of v0.1.0-preview.1
//! left it: the state, the log and the record its runtime wrote on the simulated machine
//! (`io.sim_sys`), which then stopped with no save. The first file in it, `held`, is not of the
//! directory: it is the state that engine held when it stopped, as its own codec writes it, read
//! and written again in today's format to be compared. The directories were made by tests added to
//! `src/loop/runtime.zig` in a copy of the tag, which drove its `Caller` through the steps named
//! below, called `SimSys.crash`, then wrote `SimSys.files`. They are frozen: no build but that one
//! can write them again.
//!
//! Those of `fixtures/log-4a713b6c1/` and `fixtures/log-b624ef145/` were left the same way by the
//! engines of those commits. The first writes every slot in format 8, where a fork of an open computer
//! is limited. The second makes such a fork open, and writes a slot in format 7, or in format 8 when it
//! says that a computer is paused for its disk.
//!
//! A file: `RVNDIR1\n`, then for each file its path (a length, then the bytes), its size, and each
//! run of bytes that is not all zeros: its offset, its length and its bytes, up to a length of 0.
//! Every number is 4 bytes, little-endian.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const SimSys = io.sim_sys.SimSys;
const Runtime = loop.runtime.Runtime;
const testing = std.testing;
const gpa = testing.allocator;

/// Whether this build has the limits the older engine shipped with. With the tiny ones a computer
/// holds fewer lines of an ask and a link waits less, so a log that reaches either replays to
/// what such an engine would have held.
const limits_as_shipped = switch (api.limits_profile) {
    .prod => true,
    .tiny => false,
};

const Case = struct {
    bytes: []const u8,
    /// What the older engine had counted when it stopped.
    last_input: u64,
    last_event: u64,
    next_operation: u64,
    next_effect: u64,
    rules: usize = 0,
};

/// A log by its bytes. The gate's cache reads which files a test embeds from the source, so each is
/// named whole where it is embedded.
fn case(bytes: []const u8, last_input: u64, last_event: u64, next_operation: u64, next_effect: u64, rules: usize) Case {
    return .{ .bytes = bytes, .last_input = last_input, .last_event = last_event, .next_operation = next_operation, .next_effect = next_effect, .rules = rules };
}

const Reader = struct {
    bytes: []const u8,
    at: usize,

    fn int(r: *Reader) u32 {
        defer r.at += 4;
        return std.mem.readInt(u32, r.bytes[r.at..][0..4], .little);
    }

    fn take(r: *Reader, len: usize) []const u8 {
        defer r.at += len;
        return r.bytes[r.at..][0..len];
    }

    /// The next file, its bytes the caller's to free.
    fn file(r: *Reader) !?struct { path: []const u8, bytes: []u8 } {
        if (r.at == r.bytes.len) return null;
        const path = r.take(r.int());
        const bytes = try gpa.alloc(u8, r.int());
        @memset(bytes, 0);
        while (true) {
            const offset = r.int();
            const len = r.int();
            if (len == 0) break;
            @memcpy(bytes[offset..][0..len], r.take(len));
        }
        return .{ .path = path, .bytes = bytes };
    }
};

/// The state `written` holds, as this build writes it: the files stay as they are when the state
/// takes a new format, for as long as the one they were written in is read.
fn inTodaysFormat(written: []const u8) ![]u8 {
    const st = try gpa.create(core.State);
    defer gpa.destroy(st);
    const saved = try core.codec.decodeState(written, st);
    const buf = try gpa.alloc(u8, core.codec.state_size_max);
    defer gpa.free(buf);
    return gpa.dupe(u8, try core.codec.encodeState(st, saved.save, buf));
}

/// Lays the directory of `c` on `sim`, and gives the state its engine held, in today's format.
fn lay(sim: *SimSys, c: Case) ![]u8 {
    const magic = "RVNDIR1\n";
    try testing.expectEqualStrings(magic, c.bytes[0..magic.len]);
    var r: Reader = .{ .bytes = c.bytes, .at = magic.len };
    const written = (try r.file()).?;
    defer gpa.free(written.bytes);
    try testing.expectEqualStrings("held", written.path);
    while (try r.file()) |f| {
        defer gpa.free(f.bytes);
        var end: usize = 1;
        while (std.mem.indexOfScalarPos(u8, f.path, end, '/')) |slash| : (end = slash + 1) {
            if (!sim.exists(f.path[0..slash])) sim.mkdirDurable(f.path[0..slash]);
        }
        sim.writeDurable(f.path, f.bytes);
    }
    return inTodaysFormat(written.bytes);
}

/// Starts this engine on the directory of `c`, and holds it to what the older one held.
fn replays(c: Case) !void {
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    const held = try lay(&sim, c);
    defer gpa.free(held);
    const ops = sim.ops();
    const buf = try gpa.alloc(u8, core.codec.state_size_max);
    defer gpa.free(buf);
    const rt = try gpa.create(Runtime);
    defer gpa.destroy(rt);
    // The second start reads what the first one saved.
    for (0..2) |_| {
        try rt.open(gpa, &ops, .{ .data = "/data" });
        defer rt.close(.crash);
        const st = rt.state();
        try testing.expectEqual(c.last_input, st.last_input);
        try testing.expectEqual(c.last_event, st.ring.last);
        try testing.expectEqual(c.next_operation, st.next.operation);
        try testing.expectEqual(c.next_effect, st.next.effect);
        try testing.expectEqual(c.rules, st.rules.len);
        try testing.expectEqualSlices(u8, held, try core.codec.encodeState(st, 1, buf));
        // The record beside it ends at the same event, whole.
        try testing.expectEqual(c.last_event, rt.recording.engine_scope.last_engine_event);
        try testing.expectEqual(.intact, (try rt.recording.engine_scope.verify()).outcome);
    }
}

// A request is held by asking on unlisted hosts, and its hold ends. It is held again by a rule,
// and joins its line, which keeps saying that no rule holds it. The answer is accepted, its
// drivers answer, and the computer stops.
test "a log of preview.1 with an Always deny replays to the state that build held" {
    try replays(case(@embedFile("fixtures/log-preview-1/always-deny.bin"), 14, 25, 6, 6, 1));
}

test "a log of preview.1 with an Allow & add replays to the state that build held" {
    try replays(case(@embedFile("fixtures/log-preview-1/allow-and-add.bin"), 14, 25, 6, 6, 1));
}

test "a log of preview.1 with an Allow once replays to the state that build held" {
    try replays(case(@embedFile("fixtures/log-preview-1/allow-once.bin"), 13, 20, 5, 5, 0));
}

// The other way round: a rule holds the request first and asking alone holds its copy before the
// line is shown, so an Allow & add is refused. A pause follows.
test "a log of preview.1 with an Allow & add it refused replays to the state that build held" {
    try replays(case(@embedFile("fixtures/log-preview-1/allow-and-add-refused.bin"), 11, 16, 4, 4, 0));
}

// Told twice at one awake time, once before the line is shown and once after, then answered.
test "a log of preview.1 with a held request told again replays to the state that build held" {
    try replays(case(@embedFile("fixtures/log-preview-1/told-again.bin"), 14, 18, 5, 5, 0));
}

// Two more requests are told to an ask whose lines all wait, then a line is answered.
test "a log of preview.1 with a request told to a full ask replays to the state that build held" {
    if (!limits_as_shipped) return;
    try replays(case(@embedFile("fixtures/log-preview-1/full-ask.bin"), 18, 31, 6, 6, 1));
}

// A callback port's bind gives up and waits to be asked again; the port finishes; the clock asks
// the bind again; and its answer ends it. In the last two a secret is added before the answer.
test "logs of preview.1 with a bind asked again after its port finished replay to the state that build held" {
    if (!limits_as_shipped) return;
    try replays(case(@embedFile("fixtures/log-preview-1/bind-failed.bin"), 13, 20, 5, 6, 0));
    try replays(case(@embedFile("fixtures/log-preview-1/bind-done.bin"), 14, 22, 5, 6, 0));
    try replays(case(@embedFile("fixtures/log-preview-1/bind-gave-up.bin"), 14, 22, 5, 6, 0));
}

// The same of the close of a callback port whose time passed.
test "logs of preview.1 with a close asked again after its port finished replay to the state that build held" {
    if (!limits_as_shipped) return;
    try replays(case(@embedFile("fixtures/log-preview-1/close-done.bin"), 17, 28, 7, 8, 0));
    try replays(case(@embedFile("fixtures/log-preview-1/close-failed.bin"), 17, 28, 7, 8, 0));
}

// An open computer with a rule that denies a host is forked. The fork is opened, or limited where it was
// made open; a host is being allowed when it is closed. In the other, the fork is narrowed while a host is
// being allowed: closed, or limited where it was made open.
test "logs with a fork of an open computer replay to the state each build held, the fork in the mode it made it in" {
    try replays(case(@embedFile("fixtures/log-4a713b6c1/fork.bin"), 13, 27, 8, 8, 1));
    try replays(case(@embedFile("fixtures/log-4a713b6c1/fork-narrowed.bin"), 13, 26, 7, 7, 1));
    try replays(case(@embedFile("fixtures/log-b624ef145/fork.bin"), 13, 27, 8, 8, 1));
    try replays(case(@embedFile("fixtures/log-b624ef145/fork-narrowed.bin"), 13, 26, 7, 7, 1));
}

// The clock asks a bind again whose port finished, its answer ends it, and a limited computer is forked.
test "a log of format 8 with a bind asked again after its port finished replays to the state that build held" {
    if (!limits_as_shipped) return;
    try replays(case(@embedFile("fixtures/log-4a713b6c1/bind-again.bin"), 15, 26, 7, 8, 1));
}

// Each is played as the engine that wrote it decided it (`codec.rulesOf`): what follows is numbered after
// that. A port you allowed in advance is opened for the program that waits for its sign-in there, and
// your yes is then refused.
test "logs with a pre-granted port opened under a sign-in that waits for it replay to the state each build held" {
    if (!limits_as_shipped) return;
    try replays(case(@embedFile("fixtures/log-preview-1/sign-in-granted.bin"), 15, 33, 7, 7, 0));
    try replays(case(@embedFile("fixtures/log-4a713b6c1/sign-in-granted.bin"), 15, 33, 7, 7, 0));
}

// The yes to a sign-in started again is refused while the port of the one given up is open.
test "logs with a yes refused to a sign-in started again replay to the state each build held" {
    if (!limits_as_shipped) return;
    try replays(case(@embedFile("fixtures/log-preview-1/sign-in-again.bin"), 16, 34, 8, 8, 0));
    try replays(case(@embedFile("fixtures/log-4a713b6c1/sign-in-again.bin"), 16, 34, 8, 8, 0));
}

// You say yes when a tenth of the link's time is left, and the port closes at the end of that time.
test "logs with a sign-in port closed at its link's time replay to the state each build held" {
    if (!limits_as_shipped) return;
    try replays(case(@embedFile("fixtures/log-preview-1/sign-in-late.bin"), 18, 33, 8, 8, 0));
    try replays(case(@embedFile("fixtures/log-4a713b6c1/sign-in-late.bin"), 18, 33, 8, 8, 0));
}

// A computer is paused for a full disk and another is set up. In the first, a fork was made before and
// nothing is saved since; in the second, the engine saved while the computer was paused.
test "logs with a computer paused for its disk in format 8 replay to the state that build held" {
    try replays(case(@embedFile("fixtures/log-b624ef145/paused.bin"), 14, 27, 7, 7, 1));
    try replays(case(@embedFile("fixtures/log-b624ef145/paused-saved.bin"), 12, 23, 6, 6, 1));
}

test "the build before opens a directory with a pause in format 8 once the computer goes on" {
    for ([_]Case{ case(@embedFile("fixtures/log-b624ef145/paused.bin"), 14, 27, 7, 7, 1), case(@embedFile("fixtures/log-b624ef145/paused-saved.bin"), 12, 23, 6, 6, 1) }) |left| {
        var sim: SimSys = .init(gpa, .{});
        defer sim.deinit();
        gpa.free(try lay(&sim, left));
        try testing.expect(!try buildBeforeOpens(&sim));
        const ops = sim.ops();
        const rt = try gpa.create(Runtime);
        defer gpa.destroy(rt);
        const c = try gpa.create(Caller);
        defer gpa.destroy(c);
        c.* = .{ .rt = rt };
        try rt.open(gpa, &ops, .{ .data = "/data" });
        defer rt.close(.crash);
        try testing.expect(!try buildBeforeOpens(&sim));
        try c.send(.register, "");
        try c.call(.{ .computers = .{ .@"resume" = .{ .computer = rt.state().computers.items[0].id } } });
        try testing.expectEqual(api.ComputerState.running, rt.state().computers.items[0].state);
        try testing.expect(try buildBeforeOpens(&sim));
    }
}

/// A caller of this engine's runtime on the simulated machine, whose driver does all it is asked.
const Caller = struct {
    rt: *Runtime,
    session: u64 = 0,
    number: u64 = 0,
    body: [api.body_size_max]u8 = undefined,

    pub fn applied(_: *Caller, _: *const core.State) void {}
    pub fn publish(_: *Caller, _: *const core.Outputs) void {}
    pub fn answer(c: *Caller, a: loop.runtime.Answer) void {
        switch (a) {
            .registered => |id| c.session = @backingInt(id),
            .reply => {},
            .refused => |code| std.debug.panic("refused: {t}", .{code}),
        }
    }

    fn send(c: *Caller, kind: api.Kind, body: []const u8) !void {
        try c.rt.call(.host, .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = c.session, .number = c.number }, body, c);
        c.number += 1;
        try c.drive();
    }

    /// The driver answers every operation on its way.
    fn drive(c: *Caller) !void {
        while (c.rt.state().operations.len > 0) {
            const row = c.rt.state().operations.items[0].effectRow();
            try c.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok, .summary = null } }, c);
        }
    }

    fn call(c: *Caller, what: api.MutationCall) !void {
        const request: api.Request = .{ .history = c.rt.state().history, .call = what };
        try c.send(.request, try api.encodeToBuffer(api.Request, &request, &c.body));
    }

    fn paused(c: *Caller, cause: ?api.PauseCause) !void {
        const row = &c.rt.state().computers.items[0];
        try c.rt.fromDriver(.{ .observation = .{ .computer_paused = .{ .computer = row.id, .helper_gen = row.helper_gen, .cause = cause } } }, c);
        try testing.expectEqual(api.ComputerState.paused, row.state);
        try testing.expectEqual(cause, row.pause_cause);
    }
};

/// Whether the build before this one, which reads states of format 11 and 12 and slots of format 6
/// to 8, opens the directory: it refuses one where either saved file or any slot whose checksum
/// holds is of another, or holds what that build does not know, whichever save the slot is of. It
/// holds the host, the method and the path of a held request to what a rule can name.
fn buildBeforeOpens(sim: *SimSys) !bool {
    for ([_][]const u8{ "/data/engine/state.a", "/data/engine/state.b" }) |path| {
        const format = std.mem.readInt(u16, (sim.contents(path) orelse continue)[8..10], .little);
        if (format != 11 and format != 12) return false;
    }
    const log = sim.contents("/data/engine/log").?;
    var at: usize = 0;
    while (at < log.len) : (at += core.limits.log_slot_size) {
        var body: core.input.Body = undefined;
        const slot = core.codec.decodeSlot(log[at..@min(log.len, at + core.limits.log_slot_size)], &body) catch |err| switch (err) {
            error.Torn => continue,
            error.LogDamaged, error.VersionUnsupported => return err,
        };
        if (slot.format_version < 6 or slot.format_version > 8) return false;
        switch (body) {
            .observation => |*seen| switch (seen.*) {
                .computer_paused => return false,
                .held => |*h| {
                    const input = core.input;
                    if (h.service == 0 and !hostBefore(h.host.slice())) return false;
                    if (!input.validMethod(h.method.slice(), true) or !input.validRuleText(h.path.slice())) return false;
                },
                .link_requested, .port_finished, .computer_exited, .yes_spent, .hold_ended, .helper_listening, .listeners_seen => {},
            },
            .driver => |*said| switch (said.outcome) {
                .failed => |why| if (why == .cannot_save or why == .checkpoints_full) return false,
                .ok, .gave_up => {},
            },
            .request => |*asked| switch (asked.call) {
                .network_allow_host => |*change| if (!hostBefore(change.host.slice())) return false,
                else => {},
            },
            .register, .clock, .extension_part => {},
        }
    }
    return true;
}

/// Whether the build before takes `host` in a rule, which takes no `_`.
fn hostBefore(host: []const u8) bool {
    return core.input.validHost(host) and std.mem.indexOfScalar(u8, host, '_') == null;
}

test "the build before opens the directory unless a computer is paused for its disk, and again once it goes on" {
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const rt = try gpa.create(Runtime);
    defer gpa.destroy(rt);
    const c = try gpa.create(Caller);
    defer gpa.destroy(c);
    c.* = .{ .rt = rt };
    try rt.open(gpa, &ops, .{ .data = "/data" });
    var open = true;
    defer if (open) rt.close(.crash);
    try c.send(.register, "");
    try c.call(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("work"), .network_mode = .limited } } });
    const id = rt.state().computers.items[0].id;
    try c.call(.{ .computers = .{ .start = .{ .computer = id } } });
    try testing.expect(try buildBeforeOpens(&sim));

    // Paused for a full disk: the log says so, and so does each save, for as long as it is paused.
    try c.paused(.disk_full);
    try testing.expect(!try buildBeforeOpens(&sim));
    for (0..2) |_| {
        rt.close(.clean);
        open = false;
        try rt.open(gpa, &ops, .{ .data = "/data" });
        open = true;
        try testing.expectEqual(api.PauseCause.disk_full, rt.state().computers.items[0].pause_cause.?);
        try testing.expect(!try buildBeforeOpens(&sim));
    }
    // Resumed: at once, and whatever stops the engine then.
    try c.call(.{ .computers = .{ .@"resume" = .{ .computer = id } } });
    try testing.expectEqual(api.ComputerState.running, rt.state().computers.items[0].state);
    try testing.expect(try buildBeforeOpens(&sim));
    const last = rt.state().last_input;
    sim.crash();
    rt.close(.crash);
    open = false;
    sim.restart();
    try testing.expect(try buildBeforeOpens(&sim));
    try rt.open(gpa, &ops, .{ .data = "/data" });
    open = true;
    try testing.expectEqual(last, rt.state().last_input);
    try testing.expect(try buildBeforeOpens(&sim));
    // A pause no helper gave a cause of is one the build before knows how to hold.
    try c.paused(null);
    try testing.expect(try buildBeforeOpens(&sim));
}

/// What this build decides by a rule the build before does not have, or takes in where that build refuses.
const Newer = enum { granted_port_left, sign_in_again, granted_port_closed, whole_time, ruled, unused_yes, held_past_a_rule, underscore };

/// A sign-in of the computer `id`, whose browser comes back at port 1455.
fn asksForSignIn(c: *Caller, id: api.ComputerId, comptime state: []const u8) !void {
    const url = try api.Url.init("https://auth.example.com/oauth/authorize?redirect_uri=http://localhost:1455/auth/callback&state=" ++ state);
    try c.rt.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = id, .helper_gen = 1, .url = url } } }, c);
}

fn heldRequest(c: *Caller, id: api.ComputerId, host: []const u8) !void {
    try heldAs(c, id, host, 1);
}

fn heldAs(c: *Caller, id: api.ComputerId, host: []const u8, fingerprint: u8) !void {
    try c.rt.fromDriver(.{ .observation = .{ .held = .{ .computer = id, .helper_gen = 1, .fingerprint = @splat(fingerprint), .host = try api.Host.init(host), .port = 443, .method = .{}, .path = .{}, .body_sha256 = null, .rule_version = 0 } } }, c);
}

fn listensAtSignInPort(c: *Caller, id: api.ComputerId) !void {
    var seen: core.input.ListenersSeen = .{ .computer = id, .helper_gen = 1, .listeners = .{} };
    try seen.listeners.append(.{ .port = 1455, .loopback_only = true });
    try c.rt.fromDriver(.{ .observation = .{ .listeners_seen = seen } }, c);
}

fn later(c: *Caller, sim: *SimSys, ns: u64) !void {
    sim.advance(ns);
    try c.rt.tick(try sim.ops().awakeNs(), c);
}

/// What `newer` needs to have come first, all of it as the build before decides it.
fn before(c: *Caller, sim: *SimSys, id: api.ComputerId, newer: Newer) !void {
    switch (newer) {
        .granted_port_left => {
            try c.call(.{ .ports = .{ .grant = .{ .computer = id, .first = 1024, .last = 65535 } } });
            try asksForSignIn(c, id, "first");
        },
        .sign_in_again => {
            try asksForSignIn(c, id, "first");
            try c.call(.{ .links = .{ .approve = .{ .link = c.rt.state().links.items[0].id } } });
            try asksForSignIn(c, id, "second");
        },
        .granted_port_closed => {
            try c.call(.{ .ports = .{ .grant = .{ .computer = id, .first = 1024, .last = 65535 } } });
            try listensAtSignInPort(c, id);
            try c.drive();
            try testing.expectEqual(@as(usize, 1), c.rt.state().ports.len);
            try asksForSignIn(c, id, "first");
        },
        .whole_time => {
            try asksForSignIn(c, id, "first");
            // The clock of a line to show takes the time to the core.
            sim.advance(core.limits.link_ttl_ns / 2);
            try heldRequest(c, id, "api.example.com");
            try later(c, sim, 3 * std.time.ns_per_s);
        },
        .ruled => try heldRequest(c, id, "api.example.com"),
        .unused_yes => {
            for (0..core.limits.ask_lines_per_computer) |i| {
                try heldAs(c, id, "api.example.com", @intCast(i + 2));
                try later(c, sim, 3 * std.time.ns_per_s);
                const line = c.rt.state().ask_lines.items[i];
                try c.call(.{ .network = .{ .answer_ask = .{ .computer = id, .fingerprint = line.fingerprint, .line = line.line, .action = .allow_once, .revision = c.rt.state().computers.items[0].ask_revision } } });
            }
            try later(c, sim, core.limits.ask_yes_unused_ns);
        },
        .held_past_a_rule, .underscore => {},
    }
}

fn decide(c: *Caller, id: api.ComputerId, newer: Newer) !void {
    switch (newer) {
        .granted_port_left => try listensAtSignInPort(c, id),
        .sign_in_again, .granted_port_closed, .whole_time => try c.call(.{ .links = .{ .approve = .{ .link = c.rt.state().links.items[0].id } } }),
        .ruled => try c.rt.fromDriver(.{ .observation = .{ .hold_ended = .{ .computer = id, .helper_gen = 1, .fingerprint = @splat(1), .how = .rule } } }, c),
        .unused_yes => try heldRequest(c, id, "api.example.com"),
        .held_past_a_rule => try heldRequest(c, id, "_app.example.com"),
        .underscore => try c.call(.{ .network = .{ .allow_host = .{ .computer = id, .host = try api.Host.init("my_app.example.com") } } }),
    }
}

test "the build before never plays again what a newer rule decided: it refuses the directory until that is saved" {
    for (std.enums.values(Newer)) |newer| {
        errdefer std.debug.print("case {t}\n", .{newer});
        var sim: SimSys = .init(gpa, .{});
        defer sim.deinit();
        const ops = sim.ops();
        const rt = try gpa.create(Runtime);
        defer gpa.destroy(rt);
        const c = try gpa.create(Caller);
        defer gpa.destroy(c);
        c.* = .{ .rt = rt };
        try rt.open(gpa, &ops, .{ .data = "/data" });
        var open = true;
        defer if (open) rt.close(.crash);
        try c.send(.register, "");
        try c.call(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("work"), .network_mode = .limited } } });
        const id = rt.state().computers.items[0].id;
        try c.call(.{ .computers = .{ .start = .{ .computer = id } } });
        try before(c, &sim, id, newer);
        try testing.expect(try buildBeforeOpens(&sim));

        // The engine stops once the input is in its log, before it saves.
        rt.crash_after_flushes = rt.stats.inputs_flushed + 1;
        try testing.expectError(error.Crashed, decide(c, id, newer));
        const held = core.codec.keptDigest(rt.state());
        sim.crash();
        rt.close(.crash);
        open = false;
        sim.restart();
        try testing.expect(!try buildBeforeOpens(&sim));

        try rt.open(gpa, &ops, .{ .data = "/data" });
        open = true;
        try testing.expectEqualSlices(u8, &held, &core.codec.keptDigest(rt.state()));
        switch (newer) {
            // What waits on the sign-in is itself of the newest format, until its link is gone.
            .granted_port_left, .sign_in_again, .granted_port_closed => {
                try testing.expect(!try buildBeforeOpens(&sim));
                c.* = .{ .rt = rt };
                try c.send(.register, "");
                try c.call(.{ .links = .{ .deny = .{ .link = rt.state().links.items[0].id } } });
            },
            // A host with `_` keeps the saved state in the newest format until it is revoked.
            .underscore => {
                try testing.expect(!try buildBeforeOpens(&sim));
                c.* = .{ .rt = rt };
                try c.send(.register, "");
                try c.call(.{ .network = .{ .revoke_host = .{ .computer = id, .host = try api.Host.init("my_app.example.com") } } });
            },
            .whole_time, .ruled, .unused_yes, .held_past_a_rule => {},
        }
        try testing.expect(try buildBeforeOpens(&sim));
    }
}
