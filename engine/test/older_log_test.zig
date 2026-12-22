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

fn case(comptime name: []const u8, last_input: u64, last_event: u64, next_operation: u64, next_effect: u64, rules: usize) Case {
    return .{ .bytes = @embedFile("fixtures/log-preview-1/" ++ name ++ ".bin"), .last_input = last_input, .last_event = last_event, .next_operation = next_operation, .next_effect = next_effect, .rules = rules };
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

/// Starts this engine on the directory of `c`, and holds it to what the older one held.
fn replays(c: Case) !void {
    const magic = "RVNDIR1\n";
    try testing.expectEqualStrings(magic, c.bytes[0..magic.len]);
    var r: Reader = .{ .bytes = c.bytes, .at = magic.len };
    const written = (try r.file()).?;
    defer gpa.free(written.bytes);
    try testing.expectEqualStrings("held", written.path);
    const held = try inTodaysFormat(written.bytes);
    defer gpa.free(held);

    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    while (try r.file()) |f| {
        defer gpa.free(f.bytes);
        var end: usize = 1;
        while (std.mem.indexOfScalarPos(u8, f.path, end, '/')) |slash| : (end = slash + 1) {
            if (!sim.exists(f.path[0..slash])) sim.mkdirDurable(f.path[0..slash]);
        }
        sim.writeDurable(f.path, f.bytes);
    }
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
    try replays(case("always-deny", 14, 25, 6, 6, 1));
}

test "a log of preview.1 with an Allow & add replays to the state that build held" {
    try replays(case("allow-and-add", 14, 25, 6, 6, 1));
}

test "a log of preview.1 with an Allow once replays to the state that build held" {
    try replays(case("allow-once", 13, 20, 5, 5, 0));
}

// The other way round: a rule holds the request first and asking alone holds its copy before the
// line is shown, so an Allow & add is refused. A pause follows.
test "a log of preview.1 with an Allow & add it refused replays to the state that build held" {
    try replays(case("allow-and-add-refused", 11, 16, 4, 4, 0));
}

// Told twice at one awake time, once before the line is shown and once after, then answered.
test "a log of preview.1 with a held request told again replays to the state that build held" {
    try replays(case("told-again", 14, 18, 5, 5, 0));
}

// Two more requests are told to an ask whose lines all wait, then a line is answered.
test "a log of preview.1 with a request told to a full ask replays to the state that build held" {
    if (!limits_as_shipped) return;
    try replays(case("full-ask", 18, 31, 6, 6, 1));
}

// A callback port's bind gives up and waits to be asked again; the port finishes; the clock asks
// the bind again; and its answer ends it. In the last two a secret is added before the answer.
test "logs of preview.1 with a bind asked again after its port finished replay to the state that build held" {
    if (!limits_as_shipped) return;
    try replays(case("bind-failed", 13, 20, 5, 6, 0));
    try replays(case("bind-done", 14, 22, 5, 6, 0));
    try replays(case("bind-gave-up", 14, 22, 5, 6, 0));
}

// The same of the close of a callback port whose time passed.
test "logs of preview.1 with a close asked again after its port finished replay to the state that build held" {
    if (!limits_as_shipped) return;
    try replays(case("close-done", 17, 28, 7, 8, 0));
    try replays(case("close-failed", 17, 28, 7, 8, 0));
}
