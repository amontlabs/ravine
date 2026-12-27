//! What the engine keeps in memory of a computer's record to answer `checkpoints.list`,
//! `receipts.*` and `network.list_hosts` without reading the whole record for each read
//! (`mvp-api`): the checkpoints its record shows taken, where each one's line is, where its first
//! `computer_added` line is, the time of its first line, and the hosts its boundary's
//! `host_reached` facts name, seen and denied, and where the marks and gaps of its helper's
//! sources are. Of a line's text it keeps only those hosts, which reached the record through the secret vault's filter: a secret's value in one was replaced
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

/// The most hosts kept seen, and denied: of those let go it is only known that there are more.
pub const hosts_max = 4096;

/// Hosts, each once, in the order the record first names those it keeps, each the key of its name
/// (`recorder.named`).
pub const Hosts = struct {
    /// The hosts by their keys, which it owns.
    items: std.StringArrayHashMapUnmanaged(Host) = .empty,
    /// The last line that made hosts go (`dropOldest`), null when every host is kept.
    past_at: ?u64 = null,

    pub const Host = struct {
        /// The first line that names it.
        at: u64,
        /// The first line that holds its name as text, null when every one holds only the list of
        /// its bytes.
        text_at: ?u64,
        /// The last line that names it.
        last: u64,
        /// The last of those the record keeps when it goes back (`Index.durable`).
        last_durable: u64,
    };

    pub fn deinit(self: *Hosts, gpa: std.mem.Allocator) void {
        for (self.items.keys()) |key| gpa.free(key);
        self.items.deinit(gpa);
    }

    pub fn has(self: *const Hosts, host: []const u8) bool {
        return self.items.contains(host);
    }

    /// Keeps `host`, which line `at` names; the lines up to `durable` stay when the record goes back.
    /// When there is no room for a new one, a quarter of the hosts go, those not named for the longest:
    /// a program that names one host after another has them all looked at once in a thousand lines.
    fn note(self: *Hosts, gpa: std.mem.Allocator, host: []const u8, at: u64, as_text: bool, durable: u64) error{OutOfMemory}!void {
        const text_at = if (as_text) at else null;
        if (self.items.getPtr(host)) |h| {
            h.text_at = h.text_at orelse text_at;
            if (h.last <= durable) h.last_durable = h.last;
            h.last = at;
            return;
        }
        if (self.items.count() >= hosts_max) {
            try self.dropOldest(gpa, hosts_max / 4);
            self.past_at = at;
        }
        try self.items.ensureUnusedCapacity(gpa, 1);
        self.items.putAssumeCapacityNoClobber(try gpa.dupe(u8, host), .{ .at = at, .text_at = text_at, .last = at, .last_durable = at });
    }

    /// Lets go of the `n` hosts not named for the longest, of more than `n`.
    fn dropOldest(self: *Hosts, gpa: std.mem.Allocator, n: usize) error{OutOfMemory}!void {
        const lasts = try gpa.alloc(u64, self.items.count());
        defer gpa.free(lasts);
        for (lasts, self.items.values()) |*l, h| l.* = h.last;
        std.mem.sort(u64, lasts, {}, std.sort.asc(u64));
        var kept: std.StringArrayHashMapUnmanaged(Host) = .empty;
        try kept.ensureTotalCapacity(gpa, hosts_max);
        // A line names one host, so no two hosts have one last line.
        for (self.items.keys(), self.items.values()) |key, h| {
            if (h.last >= lasts[n]) kept.putAssumeCapacityNoClobber(key, h) else gpa.free(key);
        }
        self.items.deinit(gpa);
        self.items = kept;
    }

    /// The places in `items` of the hosts, the one named last first.
    pub fn newestFirst(self: *const Hosts, gpa: std.mem.Allocator) error{OutOfMemory}![]usize {
        const order = try gpa.alloc(usize, self.items.count());
        for (order, 0..) |*o, i| o.* = i;
        std.mem.sort(usize, order, self.items.values(), struct {
            fn later(hosts: []const Host, a: usize, b: usize) bool {
                return hosts[a].last > hosts[b].last;
            }
        }.later);
        return order;
    }

    /// Forgets what the lines after `last`, the last durable one, say. None of them made a host go
    /// (`Index.refresh`).
    fn keepTo(self: *Hosts, gpa: std.mem.Allocator, last: u64) void {
        std.debug.assert(self.past_at orelse 0 <= last);
        while (self.items.count() > 0) {
            if (self.items.values()[self.items.count() - 1].at <= last) break;
            gpa.free(self.items.pop().?.key);
        }
        for (self.items.values()) |*h| {
            if (h.text_at) |at| if (at > last) {
                h.text_at = null;
            };
            if (h.last > last) h.last = h.last_durable;
        }
    }
};

/// A checkpoint the record shows the computer went back to: its number, and its line's.
pub const Restored = struct { checkpoint: u64, at: u64 };

pub const Index = struct {
    /// The index holds what lines 1 to `upto` say.
    upto: u64 = 0,
    /// Lines 1 to `durable` were durable when they were read: a scope that goes back keeps them.
    durable: u64 = 0,
    /// The times the scope had gone back when it was read (`recorder.Scope.backs`): lines the index
    /// read after `durable` may since be others.
    backs: u64 = 0,
    /// The checkpoints taken, oldest first.
    taken: std.ArrayList(Taken) = .empty,
    /// The first fact `computer_added` the engine wrote, if the record holds one.
    added: ?recorder.Located = null,
    /// The time of the record's first line.
    first_time_ns: ?i64 = null,
    /// A line that does not read as a receipt reads a line: every read of the checkpoints and
    /// receipts of the record is refused, as when it was read whole. It is the line after `upto`,
    /// and stays so while the scope does not go back (`backs`).
    unreadable: bool = false,
    /// The checkpoints the computer went back to, oldest first.
    restored: std.ArrayList(Restored) = .empty,
    /// The hosts the computer reached, and those the boundary refused it.
    seen: Hosts = .{},
    denied: Hosts = .{},
    /// What the marks and gaps of the helper's sources say of where each checkpoint's lines are.
    taps: receipts.tap.Taps = .init(false),
    /// The same of lines 1 to `durable`, while the index holds lines after them: one line changes
    /// what earlier ones said, so what it said is not taken back by itself.
    durable_taps: ?receipts.tap.Taps = null,

    pub fn deinit(self: *Index, gpa: std.mem.Allocator) void {
        self.taken.deinit(gpa);
        self.restored.deinit(gpa);
        self.seen.deinit(gpa);
        self.denied.deinit(gpa);
        self.taps.deinit(gpa);
        self.dropDurableTaps(gpa);
        self.* = .{};
    }

    /// Reads the lines of `scope` the index does not hold yet. A read that fails part way keeps
    /// the lines read before it, each whole. Of a scope that went back since, the lines that were
    /// not durable are read again, or every line when one of them made a host go, which lines before
    /// it name.
    pub fn refresh(self: *Index, gpa: std.mem.Allocator, scope: *const recorder.Scope) recorder.QueryError!void {
        if (scope.backs != self.backs) {
            if (@max(self.seen.past_at orelse 0, self.denied.past_at orelse 0) > self.durable) self.startOver(gpa) else self.keepTo(gpa, self.durable);
            self.backs = scope.backs;
        }
        const flushed = scope.mark.next_seq - 1;
        if (self.upto <= flushed) self.dropDurableTaps(gpa);
        defer if (self.durable_taps == null) {
            self.durable = self.upto;
        };
        if (self.unreadable) return;
        const head = scope.head() orelse return;
        if (head.seq <= self.upto) return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var reader: Reader = .{ .gpa = gpa, .arena = &arena, .index = self, .last = @min(head.seq, flushed) };
        if (self.upto < reader.last) try scope.walk(gpa, self.upto + 1, .{}, &reader, Reader.take);
        if (self.unreadable or head.seq <= flushed) return;
        if (self.durable_taps == null) {
            self.durable_taps = try self.taps.clone(gpa);
            self.durable = self.upto;
        }
        reader.last = head.seq;
        try scope.walk(gpa, self.upto + 1, .{}, &reader, Reader.take);
    }

    fn startOver(self: *Index, gpa: std.mem.Allocator) void {
        const expected = self.taps.of.values[0].expected;
        self.deinit(gpa);
        self.taps = .init(expected);
    }

    fn dropDurableTaps(self: *Index, gpa: std.mem.Allocator) void {
        if (self.durable_taps) |*t| t.deinit(gpa);
        self.durable_taps = null;
    }

    /// Forgets what the lines after `last`, the last durable one, say.
    fn keepTo(self: *Index, gpa: std.mem.Allocator, last: u64) void {
        if (self.durable_taps) |t| {
            self.taps.deinit(gpa);
            self.taps = t;
            self.durable_taps = null;
        }
        while (self.taken.getLastOrNull()) |t| {
            if (t.at.seq <= last) break;
            self.taken.items.len -= 1;
        }
        while (self.restored.getLastOrNull()) |r| {
            if (r.at <= last) break;
            self.restored.items.len -= 1;
        }
        if (self.added) |at| if (at.seq > last) {
            self.added = null;
        };
        if (last == 0) self.first_time_ns = null;
        self.seen.keepTo(gpa, last);
        self.denied.keepTo(gpa, last);
        self.unreadable = false;
        self.upto = last;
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
    /// The last line to read.
    last: u64,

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
            receipts.tap.Taps.reads(line.kind_name, line.is_report) or
            (index.added == null and !line.is_report and std.mem.eql(u8, line.kind_name, "computer_added"));
        if (!interesting) {
            if (!line.read_whole) {
                _ = r.arena.reset(.retain_capacity);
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
            }
            if (receipts.tap.Tag.of(line.bytes)) |tag| try index.taps.fact(r.gpa, line.at.seq, tag);
            if (index.first_time_ns == null) index.first_time_ns = line.time_ns;
            index.upto = line.at.seq;
            return line.at.seq < r.last;
        }
        _ = r.arena.reset(.retain_capacity);
        // Room for the line's checkpoint first: a line read is noted whole, or not at all.
        try index.taken.ensureUnusedCapacity(r.gpa, 1);
        try index.restored.ensureUnusedCapacity(r.gpa, 1);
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
        const is_checkpoint = receipts.fromEngine(l) and std.mem.eql(u8, l.kind, "computer_checkpoint");
        const taken: ?Taken = if (is_checkpoint and takenMark(l)) blk: {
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
            const restored = index.restored.getLastOrNull();
            break :blk .{
                .checkpoint = receipts.intField(l.object, "checkpoint").?,
                .time_ns = l.time_ns,
                .at = line.at,
                .parent = parent,
                .restored_at = if (restored) |last| (if (parent == last.checkpoint) last.at else 0) else 0,
                .has_cutoffs = receipts.Cutoffs.of(l).len > 0,
            };
        } else null;
        if (l.is_fact and std.mem.eql(u8, l.kind, "host_reached")) {
            var name_buf: std.ArrayList(u8) = .empty;
            // A connection that ended before it named a host has an address alone: it is of no host.
            if (try recorder.named.keyOf(r.arena.allocator(), &name_buf, l.object, "host")) |host| if (host.len > 0) {
                const list: ?*Hosts = switch (receipts.connectionOutcome(l)) {
                    .reached => &index.seen,
                    .refused => &index.denied,
                    // Nobody refused it, and it was not reached.
                    .failed => null,
                };
                if (list) |of| try of.note(r.gpa, host, line.at.seq, receipts.strField(l.object, "host") != null, index.durable);
            };
        }
        // The taps take a line whole or not at all, last of what may fail: a line the index does not
        // count as read is not in them, and the next read takes it once.
        try index.taps.take(r.gpa, l);
        if (taken) |t| {
            index.taken.appendAssumeCapacity(t);
        } else if (is_checkpoint) {
            index.restored.appendAssumeCapacity(.{ .checkpoint = receipts.intField(l.object, "checkpoint").?, .at = line.at.seq });
        }
        if (index.added == null and receipts.fromEngine(l) and std.mem.eql(u8, l.kind, "computer_added")) index.added = line.at;
        if (index.first_time_ns == null) index.first_time_ns = l.time_ns;
        index.upto = line.at.seq;
        return line.at.seq < r.last;
    }
};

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
    // A receipt leaves out its checkpoint's own line where it puts the others: that one, no other.
    try std.testing.expectEqual(@as(u64, 3), index.taps.stretchOf(7).?.seq);
    try std.testing.expectEqual(@as(u64, 1), index.added.?.seq);
}

/// A line's own fields, as JSON without its braces.
const RawText = struct {
    text: []const u8,

    pub fn writeFields(f: RawText, jw: *io.json.Stringify) io.json.Error!void {
        var it = std.mem.tokenizeScalar(u8, f.text, ';');
        while (it.next()) |field| {
            const at = std.mem.indexOfScalar(u8, field, '=').?;
            try jw.objectField(field[0..at]);
            try jw.print("{s}", .{field[at + 1 ..]});
        }
    }
};

test "a scope that went back is read on from its last durable line, not again from its start" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try recorder.Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    var index: Index = .{};
    defer index.deinit(gpa);
    const at = 1_764_288_000_000_000_000;
    const text: [1000]u8 = @splat('x');
    // Twenty blocks and more.
    for (0..20 * recorder.block_size / text.len) |_| try scope.append(at, "gap", .{ .outside_fact = .recorder }, RawText{ .text = "note=\"" ++ text ++ "\"" });
    try scope.commit();
    try index.refresh(gpa, &scope);
    const whole = index.upto;
    // A disk that stays broken: each try of a source ends in a failed flush, and a read follows.
    for (0..5) |_| {
        try scope.append(at, "computer_checkpoint", .{ .engine_event = .{ .seq = 1, .history = 1 } }, RawText{ .text = "checkpoint=7;taken=true" });
        try index.refresh(gpa, &scope);
        try std.testing.expectEqual(@as(usize, 1), index.taken.items.len);
        sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
        try std.testing.expectError(error.WriteFailed, scope.commit());
        const before = sim.op_calls.get(.pread);
        try index.refresh(gpa, &scope);
        try std.testing.expectEqual(@as(usize, 0), index.taken.items.len);
        try std.testing.expectEqual(whole, index.upto);
        try std.testing.expectEqual(before, sim.op_calls.get(.pread));
    }
}

test "an index of a scope that goes back holds what one made afresh does" {
    const gpa = std.testing.allocator;
    const at = 1_764_288_000_000_000_000;
    const Case = struct { kind: []const u8, text: []const u8, engine: bool = true, by: recorder.Source = .{ .outside_fact = .boundary } };
    // The hosts are named as text in some lines and as the list of their bytes in others.
    const cases = [_]Case{
        .{ .kind = "computer_added", .text = "computer_id=1" },
        .{ .kind = "computer_checkpoint", .text = "checkpoint=1;taken=true" },
        .{ .kind = "computer_checkpoint", .text = "checkpoint=2;taken=true;parent=1" },
        .{ .kind = "computer_checkpoint", .text = "checkpoint=3;taken=true;parent=2" },
        .{ .kind = "computer_checkpoint", .text = "checkpoint=1;taken=false" },
        .{ .kind = "computer_checkpoint", .text = "checkpoint=2;taken=false" },
        .{ .kind = "computer_state", .text = "running=true" },
        .{ .kind = "host_reached", .text = "host=\"a\"", .engine = false },
        .{ .kind = "host_reached", .text = "host=[97]", .engine = false },
        .{ .kind = "host_reached", .text = "host=[98]", .engine = false },
        .{ .kind = "host_reached", .text = "host=\"b\";way=\"refused\"", .engine = false },
        .{ .kind = "host_reached", .text = "host=[98];denied=true", .engine = false },
        .{ .kind = "operation_started", .text = "op=1;operation_kind=\"create_checkpoint\"" },
        .{ .kind = "computer_state", .text = "state=\"running\"" },
        .{ .kind = "computer_state", .text = "state=\"stopped\"" },
        // A source of the helper's: its count, a mark, a change, and a gap.
        .{ .kind = "mark", .text = "mark=\"count_open\";count={\"id\":9,\"source\":{\"outside\":\"disk_tap\"}};process=7;source_version=2", .engine = false, .by = .{ .outside_fact = .recorder } },
        .{ .kind = "control", .text = "count={\"id\":9,\"n\":1};control=\"checkpoint_moment\";since=1", .engine = false, .by = .{ .outside_fact = .disk_tap } },
        .{ .kind = "file_change", .text = "count={\"id\":9,\"n\":2};op=\"create\";path=\"/f\";since=1", .engine = false, .by = .{ .outside_fact = .disk_tap } },
        .{ .kind = "gap", .text = "count={\"id\":9};first=3;missing=2", .engine = false, .by = .{ .outside_fact = .recorder } },
        .{ .kind = "gap", .text = "missing=4;first_line=2;cause=\"changed\";named={\"seq\":5,\"hash\":\"00\"};kept=null", .engine = false, .by = .{ .outside_fact = .recorder } },
        // A number no checkpoint has: the record does not read past it.
        .{ .kind = "computer_checkpoint", .text = "checkpoint=4;taken=true;parent=0" },
    };
    const same = struct {
        fn hosts(want: *const Hosts, got: *const Hosts) !void {
            try std.testing.expectEqual(want.past_at, got.past_at);
            try std.testing.expectEqual(want.items.count(), got.items.count());
            for (want.items.keys(), got.items.keys()) |w, g| try std.testing.expectEqualStrings(w, g);
            for (want.items.values(), got.items.values()) |w, g| {
                try std.testing.expectEqual(w.at, g.at);
                try std.testing.expectEqual(w.text_at, g.text_at);
                try std.testing.expectEqual(w.last, g.last);
            }
        }
    };
    var went_back: u64 = 0;
    var unreadable: u64 = 0;
    for (0..300) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var sim: io.sim_sys.SimSys = .init(gpa, .{ .seed = seed });
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        var scope = try recorder.Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        var index: Index = .{};
        defer index.deinit(gpa);
        for (0..40) |step| {
            switch (r.uintLessThan(u32, 8)) {
                0 => try scope.commit(),
                1 => if (scope.dirty) {
                    sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
                    try std.testing.expectError(error.WriteFailed, scope.commit());
                    went_back += 1;
                },
                else => {
                    // The line that does not read is a rare one.
                    const c = cases[r.uintLessThan(usize, if (r.uintLessThan(u32, 8) == 0) cases.len else cases.len - 1)];
                    const source: recorder.Source = if (c.engine) .{ .engine_event = .{ .seq = step + 1, .history = 1 } } else c.by;
                    try scope.append(at + @as(i64, @intCast(step)), c.kind, source, RawText{ .text = c.text });
                },
            }
            if (r.boolean()) continue;
            try index.refresh(gpa, &scope);
            var fresh: Index = .{};
            defer fresh.deinit(gpa);
            try fresh.refresh(gpa, &scope);
            try std.testing.expectEqual(fresh.upto, index.upto);
            try std.testing.expectEqual(fresh.unreadable, index.unreadable);
            try std.testing.expectEqual(fresh.first_time_ns, index.first_time_ns);
            try std.testing.expectEqual(fresh.added, index.added);
            try std.testing.expectEqualSlices(Restored, fresh.restored.items, index.restored.items);
            try std.testing.expectEqual(fresh.taken.items.len, index.taken.items.len);
            for (fresh.taken.items, index.taken.items) |want, got| try std.testing.expectEqual(want, got);
            try same.hosts(&fresh.seen, &index.seen);
            try same.hosts(&fresh.denied, &index.denied);
            try std.testing.expectEqualSlices(receipts.tap.Taps.Loss, fresh.taps.losses.items, index.taps.losses.items);
            for (std.enums.values(receipts.tap.Which)) |w| {
                const want = fresh.taps.of.getPtrConst(w);
                const got = index.taps.of.getPtrConst(w);
                try std.testing.expectEqual(want.time, got.time);
                try std.testing.expectEqual(want.newest_mark, got.newest_mark);
                inline for (.{ "taken", "helpers", "counts", "spans", "gaps", "unsaid" }) |list| {
                    try std.testing.expectEqualDeep(@field(want, list).items, @field(got, list).items);
                }
            }
            unreadable += @intFromBool(index.unreadable);
        }
    }
    try std.testing.expect(went_back > 300 and unreadable > 25);
}

test "past the most hosts kept, those named last stay, and it is known that there are more" {
    const gpa = std.testing.allocator;
    var hosts: Hosts = .{};
    defer hosts.deinit(gpa);
    var buf: [32]u8 = undefined;
    for (1..hosts_max + 1) |at| try hosts.note(gpa, try std.fmt.bufPrint(&buf, "h{d}.example", .{at}), at, true, 0);
    try std.testing.expectEqual(null, hosts.past_at);
    // Named again, one that is kept is not one more.
    try hosts.note(gpa, "h1.example", hosts_max + 1, true, 0);
    try std.testing.expectEqual(null, hosts.past_at);
    try std.testing.expectEqual(hosts_max, hosts.items.count());
    // One more has a quarter of them go: the first, but for the one named again since.
    try hosts.note(gpa, "one-more.example", hosts_max + 2, true, 0);
    try std.testing.expectEqual(hosts_max + 2, hosts.past_at.?);
    try std.testing.expectEqual(hosts_max - hosts_max / 4 + 1, hosts.items.count());
    try std.testing.expect(hosts.has("h1.example") and hosts.has("one-more.example"));
    try std.testing.expect(!hosts.has("h2.example") and !hosts.has("h1025.example") and hosts.has("h1026.example"));
    const order = try hosts.newestFirst(gpa);
    defer gpa.free(order);
    for ([_][]const u8{ "one-more.example", "h1.example", "h4096.example" }, order[0..3]) |want, at| {
        try std.testing.expectEqualStrings(want, hosts.items.keys()[at]);
    }
}

test "a host that a line since taken back made go is in the list again" {
    const gpa = std.testing.allocator;
    const at = 1_764_288_000_000_000_000;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try recorder.Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    var index: Index = .{ .taps = .init(true) };
    defer index.deinit(gpa);
    var buf: [64]u8 = undefined;
    for (0..hosts_max) |i| try scope.append(at, "host_reached", .{ .outside_fact = .boundary }, RawText{ .text = try std.fmt.bufPrint(&buf, "host=\"h{d}.example\"", .{i}) });
    try scope.commit();
    try index.refresh(gpa, &scope);
    try std.testing.expect(index.seen.has("h0.example"));
    // Named again by the line that is taken back too.
    for ([_][]const u8{ "host=\"h2000.example\"", "host=\"one-more.example\"" }) |text| try scope.append(at, "host_reached", .{ .outside_fact = .boundary }, RawText{ .text = text });
    try index.refresh(gpa, &scope);
    try std.testing.expect(!index.seen.has("h0.example") and index.seen.has("one-more.example"));
    sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
    try std.testing.expectError(error.WriteFailed, scope.commit());
    try index.refresh(gpa, &scope);
    try std.testing.expectEqual(null, index.seen.past_at);
    try std.testing.expectEqual(hosts_max, index.seen.items.count());
    try std.testing.expect(index.seen.has("h0.example") and !index.seen.has("one-more.example"));
    try std.testing.expectEqual(2001, index.seen.items.get("h2000.example").?.last);
    try std.testing.expect(index.taps.of.values[0].expected);
}

test "LOW-5: damaged non-interesting record line with duplicate keys sets index.unreadable" {
    const gpa = std.testing.allocator;
    const at = 1_764_288_000_000_000_000;
    for ([_][]const u8{
        "a=1;a=2",
        "x={\"k\":1,\"k\":2}",
    }) |bad_fields| {
        var sim: io.sim_sys.SimSys = .init(gpa, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        var scope = try recorder.Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        try scope.append(at, "model_call", .{ .outside_fact = .boundary }, RawText{ .text = bad_fields });
        try scope.commit();
        var index: Index = .{};
        defer index.deinit(gpa);
        try index.refresh(gpa, &scope);
        try std.testing.expect(index.unreadable);
    }
}
