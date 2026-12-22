//! What the engine keeps in memory of a computer's record to answer `checkpoints.list`,
//! `receipts.*` and `network.list_hosts` without reading the whole record for each read
//! (`mvp-api`): the checkpoints its record shows taken, where each one's line is, where its first
//! `computer_added` line is, the time of its first line, and the hosts its boundary's
//! `host_reached` facts name, seen and denied. Of a line's text it keeps only those hosts, which
//! reached the record through the secret vault's filter: a secret's value in one was replaced
//! before it was written. It is made the first time a read needs it, then brought up to the
//! record's last line before each read: every line is read once, through the scope's checked
//! reader (`recorder.Scope.walk`), and read as a receipt reads it (`receipts.parseLines`).

const std = @import("std");
const io = @import("io");
const recorder = @import("recorder");
const receipts = @import("receipts");

/// A checkpoint the record shows taken: its number, the time of its line, and where its line is.
pub const Taken = struct {
    checkpoint: u64,
    time_ns: i64,
    parent: ?u64,
    restored_at: u64,
    at: recorder.Located,
    has_cutoffs: bool = false,
};

/// The most hosts kept seen, and denied: those past them are not kept.
pub const hosts_max = 64;

/// Hosts, each once, in the order the record first names them, each the key of its name
/// (`recorder.named`).
pub const Hosts = struct {
    items: std.ArrayList(Host) = .empty,

    pub const Host = struct {
        key: []u8,
        /// A line holds its name as text, and not only as the list of its bytes.
        as_text: bool,
    };

    pub fn deinit(self: *Hosts, gpa: std.mem.Allocator) void {
        for (self.items.items) |h| gpa.free(h.key);
        self.items.deinit(gpa);
    }

    pub fn has(self: *const Hosts, host: []const u8) bool {
        return self.find(host) != null;
    }

    fn find(self: *const Hosts, host: []const u8) ?*Host {
        for (self.items.items) |*h| if (std.mem.eql(u8, h.key, host)) return h;
        return null;
    }

    /// Keeps `host` when it is new and there is room.
    fn note(self: *Hosts, gpa: std.mem.Allocator, host: []const u8, as_text: bool) error{OutOfMemory}!void {
        if (self.find(host)) |h| {
            h.as_text = h.as_text or as_text;
            return;
        }
        if (self.items.items.len >= hosts_max) return;
        try self.items.ensureUnusedCapacity(gpa, 1);
        self.items.appendAssumeCapacity(.{ .key = try gpa.dupe(u8, host), .as_text = as_text });
    }
};

pub const Index = struct {
    /// The index holds what lines 1 to `upto` say.
    upto: u64 = 0,
    /// The times the scope had gone back when it was read (`recorder.Scope.backs`): lines the index
    /// read may since be others.
    backs: u64 = 0,
    /// The checkpoints taken, oldest first.
    taken: std.ArrayList(Taken) = .empty,
    /// The first fact `computer_added` the engine wrote, if the record holds one.
    added: ?recorder.Located = null,
    /// The time of the record's first line.
    first_time_ns: ?i64 = null,
    /// A line that does not read as a receipt reads a line: every read of the checkpoints and
    /// receipts of the record is refused, as when it was read whole. A line once read and checked
    /// never changes while the scope does not go back (`backs`), so neither does this.
    unreadable: bool = false,
    restored_at: u64 = 0,
    restored_to: ?u64 = null,
    /// The hosts the computer reached, and those the boundary refused it.
    seen: Hosts = .{},
    denied: Hosts = .{},

    pub fn deinit(self: *Index, gpa: std.mem.Allocator) void {
        self.taken.deinit(gpa);
        self.seen.deinit(gpa);
        self.denied.deinit(gpa);
        self.* = .{};
    }

    /// Reads the lines of `scope` the index does not hold yet. A read that fails part way keeps
    /// the lines read before it, each whole. A scope that went back since is read from its start.
    pub fn refresh(self: *Index, gpa: std.mem.Allocator, scope: *const recorder.Scope) recorder.QueryError!void {
        if (scope.backs != self.backs) {
            self.deinit(gpa);
            self.backs = scope.backs;
        }
        if (self.unreadable) return;
        const head = scope.head() orelse return;
        if (head.seq <= self.upto) return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var reader: Reader = .{ .gpa = gpa, .arena = &arena, .index = self };
        try scope.walk(gpa, self.upto + 1, .{}, &reader, Reader.take);
    }

    /// The checkpoint `checkpoint` among those taken, the first if the record shows it twice.
    pub fn takenOf(self: *const Index, checkpoint: u64) ?usize {
        for (self.taken.items, 0..) |t, i| {
            if (t.checkpoint == checkpoint) return i;
        }
        return null;
    }
};

const Reader = struct {
    gpa: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    index: *Index,

    fn take(r: *Reader, line: *const recorder.Line) recorder.QueryError!bool {
        const index = r.index;
        std.debug.assert(line.at.seq == index.upto + 1);
        // A stored line holds no newline and must declare `"is":"fact"` or `"is":"report"`.
        if (!line.is_valid_class or std.mem.indexOfScalar(u8, line.bytes, '\n') != null) {
            index.unreadable = true;
            return false;
        }
        const interesting = std.mem.eql(u8, line.kind_name, "computer_checkpoint") or
            (!line.is_report and std.mem.eql(u8, line.kind_name, "host_reached")) or
            (index.added == null and !line.is_report and std.mem.eql(u8, line.kind_name, "computer_added"));
        if (!interesting) {
            if (index.first_time_ns == null) index.first_time_ns = line.time_ns;
            index.upto = line.at.seq;
            return true;
        }
        _ = r.arena.reset(.retain_capacity);
        // Room for the line's checkpoint first: a line read is noted whole, or not at all.
        try index.taken.ensureUnusedCapacity(r.gpa, 1);
        const lines = receipts.parseLines(r.arena.allocator(), line.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => {
                index.unreadable = true;
                return false;
            },
        };
        if (lines.len != 1) {
            index.unreadable = true;
            return false;
        }
        const l = &lines[0];
        // A checkpoint's line, or a computer's first, counts only from the engine: the same kind
        // from any other source takes no checkpoint, goes back to none, and adds no computer.
        if (receipts.fromEngine(l) and std.mem.eql(u8, l.kind, "computer_checkpoint")) {
            const checkpoint = receipts.intField(l.object, "checkpoint").?;
            if (takenMark(l)) {
                const parent = if (l.object.get("parent")) |value| switch (value) {
                    .null => null,
                    .integer => |n| if (n > 0) @as(u64, @intCast(n)) else {
                        index.unreadable = true;
                        return false;
                    },
                    else => {
                        index.unreadable = true;
                        return false;
                    },
                } else if (index.taken.getLastOrNull()) |previous| previous.checkpoint else null;
                index.taken.appendAssumeCapacity(.{
                    .checkpoint = checkpoint,
                    .time_ns = l.time_ns,
                    .at = line.at,
                    .parent = parent,
                    .restored_at = if (parent != null and parent == index.restored_to) index.restored_at else 0,
                    .has_cutoffs = receipts.Cutoffs.of(l).len > 0,
                });
            } else {
                index.restored_at = line.at.seq;
                index.restored_to = checkpoint;
            }
        }
        if (index.added == null and receipts.fromEngine(l) and std.mem.eql(u8, l.kind, "computer_added")) index.added = line.at;
        if (l.is_fact and std.mem.eql(u8, l.kind, "host_reached")) {
            var name_buf: std.ArrayList(u8) = .empty;
            if (try recorder.named.keyOf(r.arena.allocator(), &name_buf, l.object, "host")) |host| {
                const list = if (deniedLine(l)) &index.denied else &index.seen;
                try list.note(r.gpa, host, receipts.strField(l.object, "host") != null);
            }
        }
        if (index.first_time_ns == null) index.first_time_ns = l.time_ns;
        index.upto = line.at.seq;
        return true;
    }
};

/// Whether a `host_reached` line says the boundary refused the connection.
fn deniedLine(l: *const receipts.Line) bool {
    if (l.object.get("denied")) |v| switch (v) {
        .bool => |b| if (b) return true,
        .null, .integer, .float, .number_string, .string, .array, .object => {},
    };
    const way = receipts.strField(l.object, "way") orelse return false;
    return std.mem.eql(u8, way, "refused");
}

/// Whether a checkpoint's line says it was taken, not restored.
pub fn takenMark(l: *const receipts.Line) bool {
    const v = l.object.get("taken") orelse return false;
    return switch (v) {
        .bool => |b| b,
        .null, .integer, .float, .number_string, .string, .array, .object => false,
    };
}
test "a checkpoint whose line was taken back is listed once, where its line then is" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try recorder.Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    var index: Index = .{};
    defer index.deinit(gpa);
    const Fields = struct {
        checkpoint: ?u64,

        pub fn writeFields(f: @This(), jw: *io.json.Stringify) io.json.Error!void {
            if (f.checkpoint) |c| {
                try jw.objectField("checkpoint");
                try jw.write(c);
                try jw.objectField("taken");
                try jw.write(true);
            }
        }
    };
    const at = 1_764_288_000_000_000_000;
    try scope.append(at, "computer_added", .{ .engine_event = .{ .seq = 1, .history = 1 } }, Fields{ .checkpoint = null });
    try scope.commit();
    // Read while its line waits for a flush, which then fails.
    try scope.append(at, "computer_checkpoint", .{ .engine_event = .{ .seq = 2, .history = 1 } }, Fields{ .checkpoint = 7 });
    try index.refresh(gpa, &scope);
    try std.testing.expectEqual(@as(u64, 2), index.taken.items[index.takenOf(7).?].at.seq);
    sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail_dropping };
    try std.testing.expectError(error.WriteFailed, scope.commit());
    try index.refresh(gpa, &scope);
    try std.testing.expectEqual(@as(usize, 0), index.taken.items.len);
    // Another source's line comes first, then the checkpoint's again.
    try scope.append(at, "gap", .{ .outside_fact = .recorder }, Fields{ .checkpoint = null });
    try scope.append(at, "computer_checkpoint", .{ .engine_event = .{ .seq = 2, .history = 1 } }, Fields{ .checkpoint = 7 });
    try scope.commit();
    try index.refresh(gpa, &scope);
    try std.testing.expectEqual(@as(usize, 1), index.taken.items.len);
    try std.testing.expectEqual(@as(u64, 3), index.taken.items[0].at.seq);
    try std.testing.expectEqual(@as(u64, 1), index.added.?.seq);
}
