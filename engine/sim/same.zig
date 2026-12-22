//! Values compared, copied and printed as the protocol's codec reads them: a list up to its
//! length and a text up to its length, never the bytes past them, which hold nothing. Two values
//! are the same here exactly when their encodings are the same bytes.

const std = @import("std");
const engine = @import("engine");
const api = engine.api;
const core = engine.core;
const meta = core.meta;

const Ring = core.events.Ring;
const State = core.State;

fn noForm(comptime T: type) noreturn {
    @compileError("the simulator has no way to read a " ++ @typeName(T));
}

/// Whether `a` and `b` encode to the same bytes.
pub fn eql(comptime T: type, a: *const T, b: *const T) bool {
    switch (@typeInfo(T)) {
        .void => return true,
        .bool, .int, .@"enum" => return a.* == b.*,
        .optional => |o| {
            if (a.*) |*x| {
                if (b.*) |*y| return eql(o.child, x, y);
                return false;
            }
            return b.* == null;
        },
        .array => |array| {
            if (array.child == u8) return std.mem.eql(u8, a, b);
            for (a, b) |*x, *y| {
                if (!eql(array.child, x, y)) return false;
            }
            return true;
        },
        .@"struct" => |s| {
            if (T == Ring) return eqlRingSince(a, b, 0);
            if (comptime meta.isText(T)) return std.mem.eql(u8, a.slice(), b.slice());
            if (comptime meta.isList(T)) {
                if (a.len != b.len) return false;
                for (a.constSlice(), b.constSlice()) |*x, *y| {
                    if (!eql(T.Item, x, y)) return false;
                }
                return true;
            }
            inline for (s.field_names, s.field_types) |name, F| {
                if (!eql(F, &@field(a.*, name), &@field(b.*, name))) return false;
            }
            return true;
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse noForm(T);
            const tag = std.meta.activeTag(a.*);
            if (tag != std.meta.activeTag(b.*)) return false;
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name)) return eql(F, &@field(a.*, name), &@field(b.*, name));
            }
            // A tag is always one of the union's fields.
            return false;
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noForm(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noForm(T),
        .enum_literal, .spirv => noForm(T),
    }
}

/// Whether two rings hold the same last number and the same events after `since`. Events up to
/// `since` are taken as already compared. An event no client is given from one of them
/// (`Ring.clients_from`) may have lost why its computer was paused, and nothing else.
pub fn eqlRingSince(a: *const Ring, b: *const Ring, since: u64) bool {
    if (a.last != b.last) return false;
    var seq = @max(since +| 1, a.oldest());
    while (seq <= a.last) : (seq += 1) {
        const x = a.get(seq) orelse return false;
        const y = b.get(seq) orelse return false;
        if (eql(api.EventRecord, x, y)) continue;
        if (seq > @max(a.clients_from, b.clients_from)) return false;
        var bare = [_]api.EventRecord{ x.*, y.* };
        for (&bare) |*r| switch (r.event) {
            .computer_state => |*e| e.pause_cause = null,
            else => return false,
        };
        if (!eql(api.EventRecord, &bare[0], &bare[1])) return false;
    }
    return true;
}

/// Whether two states are the same, their events after `since` included.
pub fn eqlStateSince(a: *const State, b: *const State, since: u64) bool {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == Ring) {
            if (!eqlRingSince(&@field(a, name), &@field(b, name), since)) return false;
        } else {
            if (!eql(F, &@field(a, name), &@field(b, name))) return false;
        }
    }
    return true;
}

/// Whether `T` contains any bounded `Text` or `List` directly inside structs/lists so copying
/// only used bytes/items avoids copying unused fixed-capacity buffers.
fn needsSlimCopy(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .@"enum", .@"union", .optional => false,
        .array => |a| a.child != u8 and needsSlimCopy(a.child),
        .@"struct" => |s| blk: {
            if (meta.isText(T) or meta.isList(T)) break :blk true;
            for (s.field_types) |F| {
                if (needsSlimCopy(F)) break :blk true;
            }
            break :blk false;
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noForm(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noForm(T),
        .enum_literal, .spirv => noForm(T),
    };
}

/// Makes `to` equal `from` up to each list's and text's active length, avoiding copies of unused
/// trailing bytes past `len`.
pub fn copyValue(comptime T: type, to: *T, from: *const T) void {
    if (comptime !needsSlimCopy(T)) {
        to.* = from.*;
        return;
    }
    switch (@typeInfo(T)) {
        .array => |a| {
            for (from, to) |*src, *dst| copyValue(a.child, dst, src);
        },
        .@"struct" => |s| {
            if (comptime meta.isText(T)) {
                const n = from.len;
                to.len = n;
                if (n <= 16) {
                    for (0..n) |i| to.bytes[i] = from.bytes[i];
                } else {
                    @memcpy(to.bytes[0..n], from.bytes[0..n]);
                }
                return;
            }
            if (comptime meta.isList(T)) {
                to.len = from.len;
                if (comptime needsSlimCopy(T.Item)) {
                    for (from.constSlice(), to.items[0..from.len]) |*src, *dst| copyValue(T.Item, dst, src);
                } else {
                    @memcpy(to.items[0..from.len], from.items[0..from.len]);
                }
                return;
            }
            inline for (s.field_names, s.field_types) |name, F| {
                copyValue(F, &@field(to.*, name), &@field(from.*, name));
            }
        },
        else => to.* = from.*,
    }
}

/// Makes the table `to` equal `from`, copying only the rows in use and each text/list up to its length.
pub fn copyTable(to: anytype, from: anytype) void {
    const T = @TypeOf(to.*);
    copyValue(T, to, from);
}

/// The slot of the event numbered `seq`.
fn slotOf(seq: u64) usize {
    return @intCast(seq % core.events.capacity);
}

/// Makes `to` equal `from`: every table up to its length, and the events the ring still holds.
pub fn copyState(to: *State, from: *const State) void {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == Ring) {
            to.ring.last = from.ring.last;
            to.ring.clients_from = from.ring.clients_from;
            if (from.ring.last > 0) {
                var seq = from.ring.oldest();
                while (seq <= from.ring.last) : (seq += 1) to.ring.slots[slotOf(seq)] = from.ring.slots[slotOf(seq)];
            }
        } else if (comptime meta.isList(F)) {
            copyTable(&@field(to, name), &@field(from, name));
        } else {
            @field(to, name) = @field(from, name);
        }
    }
}

/// Takes `to`, which was a copy of `from` and only changed its `sessions`, `last_input`, and
/// appended ring slots, back to `from`.
pub fn rewindSessionOnly(to: *State, from: *const State) void {
    var seq = from.ring.last + 1;
    while (seq <= to.ring.last) : (seq += 1) to.ring.slots[slotOf(seq)] = from.ring.slots[slotOf(seq)];
    to.ring.last = from.ring.last;
    to.ring.clients_from = from.ring.clients_from;
    copyTable(&to.sessions, &from.sessions);
    to.last_input = from.last_input;
}

/// Takes `to`, which was a copy of `from` and has since had inputs applied, back to `from`:
/// every table, and only the slots of the ring those inputs wrote.
pub fn rewindState(to: *State, from: *const State) void {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == Ring) {
            var seq = from.ring.last + 1;
            while (seq <= to.ring.last) : (seq += 1) to.ring.slots[slotOf(seq)] = from.ring.slots[slotOf(seq)];
            to.ring.last = from.ring.last;
            to.ring.clients_from = from.ring.clients_from;
        } else if (comptime meta.isList(F)) {
            copyTable(&@field(to, name), &@field(from, name));
        } else {
            @field(to, name) = @field(from, name);
        }
    }
}

/// Resets `f` to `whole` using `copyValue`, copying only active rows and text bytes.
pub fn resetFollowerTo(f: *core.projection.Follower, whole: *const core.projection.Projection) void {
    f.shown = 0;
    f.synced = false;
    copyValue(core.projection.Projection, &f.views[0], whole);
    f.staged.len = 0;
}

/// Makes `view` what a client is sent of `state`, copying only the rows in use.
pub fn project(view: *core.projection.Projection, state: *const State) void {
    view.history = state.history;
    view.seq = state.lastEvent();
    inline for (.{ "computers", "secrets", "attachments", "links", "ports", "rules", "extensions", "listeners", "port_grants" }) |table| {
        copyTable(&@field(view, table), &@field(state, table));
    }
    // A line still gathered is on no ask yet.
    view.ask_lines.len = 0;
    for (state.ask_lines.constSlice(), state.ask_times.constSlice()) |*row, *t| {
        if (t.shown) view.ask_lines.appendAssumeCapacity(row.*);
    }
    view.operations.len = 0;
    // Both tables have as many rows.
    for (state.operations.constSlice()) |*op| {
        view.operations.appendAssumeCapacity(.{ .id = op.id, .computer = op.computer(), .kind = op.kind() });
    }
}

/// Hashes what is written, to tell two encodings apart without holding them.
pub const Fingerprint = struct {
    hasher: std.hash.Wyhash = .init(0x51_10),
    buf: [1024]u8 = undefined,
    len: usize = 0,

    /// Inline, so that the many writes of one integer, whose length the compiler then knows, are
    /// one store each.
    pub inline fn writeAll(self: *Fingerprint, bytes: []const u8) api.EncodeError!void {
        if (bytes.len > self.buf.len - self.len) return self.writePast(bytes);
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    noinline fn writePast(self: *Fingerprint, bytes: []const u8) void {
        self.flush();
        if (bytes.len > self.buf.len) return self.hasher.update(bytes);
        @memcpy(self.buf[0..bytes.len], bytes);
        self.len = bytes.len;
    }

    pub fn flush(self: *Fingerprint) void {
        self.hasher.update(self.buf[0..self.len]);
        self.len = 0;
    }
};

/// A hash of the encoding of `value`.
pub fn fingerprint(comptime T: type, value: *const T) u64 {
    var w: Fingerprint = .{};
    api.encode(&w, T, value) catch |err| switch (err) {
        // A hash has no end, so it never runs out of space.
        error.NoSpace => {},
    };
    w.flush();
    return w.hasher.final();
}

// ---------------------------------------------------------------------------------------------
// Printing
// ---------------------------------------------------------------------------------------------

/// Prints `value` on one line: a text as its bytes, a list as its items, an id as its number.
pub fn print(comptime T: type, value: *const T) void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => std.debug.print("{}", .{value.*}),
        .int => std.debug.print("{d}", .{value.*}),
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => std.debug.print("{d}", .{@backingInt(value.*)}),
            .exhaustive => std.debug.print("{s}", .{@tagName(value.*)}),
        },
        .optional => |o| if (value.*) |*inner| print(o.child, inner) else std.debug.print("none", .{}),
        .array => |array| if (array.child == u8) {
            // A hash: its first bytes tell two apart.
            const shown = @min(array.len, 4);
            for (value[0..shown]) |byte| std.debug.print("{x:0>2}", .{byte});
            if (shown < array.len) std.debug.print("..", .{});
        } else {
            std.debug.print("[", .{});
            for (value, 0..) |*item, i| {
                if (i > 0) std.debug.print(", ", .{});
                print(array.child, item);
            }
            std.debug.print("]", .{});
        },
        .@"struct" => |s| if (comptime meta.isText(T)) {
            const bytes = value.checkedSlice() orelse "<longer than its bound>";
            std.debug.print("\"{s}\"", .{bytes[0..@min(bytes.len, 96)]});
        } else if (comptime meta.isList(T)) {
            std.debug.print("[", .{});
            for (value.constSlice(), 0..) |*item, i| {
                if (i > 0) std.debug.print(", ", .{});
                print(T.Item, item);
            }
            std.debug.print("]", .{});
        } else {
            std.debug.print("{{", .{});
            inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                if (i > 0) std.debug.print(", ", .{});
                std.debug.print("{s}=", .{name});
                print(F, &@field(value.*, name));
            }
            std.debug.print("}}", .{});
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse noForm(T);
            const tag = std.meta.activeTag(value.*);
            std.debug.print("{s}", .{@tagName(tag)});
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name) and F != void) {
                    std.debug.print("(", .{});
                    print(F, &@field(value.*, name));
                    std.debug.print(")", .{});
                }
            }
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noForm(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noForm(T),
        .enum_literal, .spirv => noForm(T),
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "two states are the same exactly when their encodings are" {
    const a = try testing.allocator.create(State);
    defer testing.allocator.destroy(a);
    const b = try testing.allocator.create(State);
    defer testing.allocator.destroy(b);
    core.invariants.fixture(a);
    copyState(b, a);
    try testing.expect(eqlStateSince(a, b, 0));
    try testing.expectEqual(fingerprint(State, a), fingerprint(State, b));

    // What lies past a list's length is no part of the value.
    b.sessions.items[b.sessions.len].id = @fromBackingInt(77);
    try testing.expect(eqlStateSince(a, b, 0));
    try testing.expectEqual(fingerprint(State, a), fingerprint(State, b));

    // One byte of one text, one field of one row and one event each make two states differ.
    b.computers.items[0].name.bytes[0] ^= 1;
    try testing.expect(!eqlStateSince(a, b, 0));
    try testing.expect(fingerprint(State, a) != fingerprint(State, b));
    copyState(b, a);
    b.ports.items[0].state = .closing;
    try testing.expect(!eqlStateSince(a, b, 0));
    copyState(b, a);
    b.ring.slots[slotOf(b.ring.last)].ends_input = false;
    try testing.expect(!eqlStateSince(a, b, 0));
    // The same event, taken as already compared, is not read again.
    try testing.expect(eqlStateSince(a, b, b.ring.last));
}

test "a state goes back to the one it was copied from" {
    const a = try testing.allocator.create(State);
    defer testing.allocator.destroy(a);
    const b = try testing.allocator.create(State);
    defer testing.allocator.destroy(b);
    core.invariants.fixture(a);
    copyState(b, a);
    const event: api.Event = .{ .computer_dropped = .{ .computer = @fromBackingInt(3) } };
    for (0..core.events.capacity + 3) |_| _ = try b.ring.append(&event);
    b.ring.markEnd();
    b.computers.len -= 1;
    b.awake_ns += 5;
    try testing.expect(!eqlStateSince(a, b, 0));
    rewindState(b, a);
    try testing.expect(eqlStateSince(a, b, 0));
}
