//! Processes and runs (`processes-in-the-record`). A process belongs to a run when the walk up
//! the processes that made it reaches that run's launch. A launch is an exec that carries a value
//! the helper put in it, outside the computer, for that run, and no exec before it carried: any
//! other exec that names `ravine-run` starts nothing (`matching-reports-to-facts-v2`).
//!
//! Reports come in the order of their numbers, and a loss is told before the reports numbered
//! after it, so the walk is made once, as a process is made: it keeps what its creator was at that
//! moment. Who made a report is read as the report comes (`authorOf`) and kept with it, so a
//! process can be let go once it has ended.
//!
//! A process that ended stays until its place is needed, the one that ended first going first: the
//! ring of files can hand a report of it after its exit. A report of a process let go is a `gap`,
//! never "of no run".

const std = @import("std");
const types = @import("types.zig");
const counts_mod = @import("counts.zig");

const Count = types.Count;
const Number = types.Number;
const Serial = types.Serial;
const RunId = types.RunId;
const Reason = types.Reason;
const limits = types.limits;
const Error = types.Error;

/// A point in the history of a count: a report's place.
pub const At = struct { count: Count, n: Number };

/// A value the helper put in a run's launch.
pub const Launch = struct {
    run: RunId,
    name: types.Name,
    value: types.Name,
};

/// Who made a report, as of the report.
pub const Author = struct {
    /// Its run, or why it has none.
    of: Of = .{ .none = .no_run },
    /// It, or a process it came from, was touched by another before the report.
    touched: bool = false,

    pub const Of = union(enum) { run: RunId, none: Reason };
};

const none = std.math.maxInt(u32);

const Proc = struct {
    serial: Serial,
    /// The next process of the same bucket, or the next free place.
    next: u32,
    /// The next process to have ended after this one.
    ended_next: u32 = none,
    /// What its creator was when it made it; of no run while no fork of it was reported.
    from: Author = .{},
    /// The run whose launch it is.
    root: ?RunId = null,
    /// Its fork was reported.
    made: bool = false,
    /// Its serial was given twice: from the second fork on, it names no one process.
    reused: bool = false,
    touched: bool = false,
    ended: bool = false,
};

const Event = struct {
    at: At,
    what: union(enum) {
        fork: struct { creator: Serial, child: Serial },
        root: struct { serial: Serial, run: RunId },
        touch: Serial,
        exit: Serial,
    },
};

pub const Procs = ProcsSized(.{});

pub fn ProcsSized(comptime size: types.Size) type {
    return struct {
        const Self = @This();
        const buckets = size.processes / 2;

        table: [size.processes]Proc = undefined,
        heads: [buckets]u32 = @splat(none),
        /// Places never used start here.
        used: u32 = 0,
        free: u32 = none,
        ended_first: u32 = none,
        ended_last: u32 = none,
        /// Every serial of a process let go, or never kept, is in this range.
        gone: ?struct { lo: Serial, hi: Serial } = null,
        /// A process with no serial was touched.
        zero_touched: bool = false,
        launches: [size.launches]Launch = undefined,
        launch_len: u32 = 0,
        /// Execs that named `ravine-run` and carried no value the helper put in, or a spent one.
        forged: u32 = 0,
        /// The reports of processes so far, for the past of a count restored to a moment of theirs.
        history: [size.history]Event = undefined,
        history_len: u32 = 0,
        history_whole: bool = true,

        /// Sets it up in place, with no literal of the whole on the stack.
        pub fn init(self: *Self) void {
            self.clear();
            self.launch_len = 0;
            self.forged = 0;
            self.history_len = 0;
            self.history_whole = true;
        }

        fn clear(self: *Self) void {
            @memset(&self.heads, none);
            self.used = 0;
            self.free = none;
            self.ended_first = none;
            self.ended_last = none;
            self.gone = null;
            self.zero_touched = false;
        }

        /// The helper put `value` in the launch of run `run`, named `name`. A launch whose exec never
        /// came gives its place to a newer one once every place is taken.
        pub fn launch(self: *Self, run: RunId, name: []const u8, value: []const u8) Error!void {
            const l: Launch = .{ .run = run, .name = try .of(name), .value = try .of(value) };
            if (self.launch_len == size.launches) self.dropLaunch(0);
            self.launches[self.launch_len] = l;
            self.launch_len += 1;
        }

        fn dropLaunch(self: *Self, i: u32) void {
            std.mem.copyForwards(Launch, self.launches[i .. self.launch_len - 1], self.launches[i + 1 .. self.launch_len]);
            self.launch_len -= 1;
        }

        pub fn fork(self: *Self, at: At, creator: Serial, child: Serial) void {
            self.remember(.{ .at = at, .what = .{ .fork = .{ .creator = creator, .child = child } } });
            self.made(creator, child);
        }

        fn made(self: *Self, creator: Serial, child: Serial) void {
            const from: Author = if (creator == 0 or creator == child) .{} else self.authorOf(creator);
            const p = self.get(child) orelse return;
            if (p.made) p.reused = true;
            p.made = true;
            p.from = from;
        }

        /// An exec: the process becomes a run's root when its arguments hold
        /// `…/ravine-run --token VALUE NAME`, the helper put VALUE in the launch of the run named NAME,
        /// and no exec carried VALUE before. A value is spent once, whatever count saw it: the helper
        /// puts a new one in every launch.
        pub fn exec(self: *Self, at: At, serial: Serial, argv: []const u8) void {
            var args: [8][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, argv, 0);
            while (it.next()) |a| {
                if (a.len == 0) continue;
                if (n == args.len) break;
                args[n] = a;
                n += 1;
            }
            for (args[0..n], 0..) |arg, i| {
                if (!std.mem.endsWith(u8, arg, "/ravine-run")) continue;
                if (i + 3 >= n or !std.mem.eql(u8, args[i + 1], "--token")) {
                    self.forged +|= 1;
                    return;
                }
                const value = args[i + 2];
                const name = args[i + 3];
                for (self.launches[0..self.launch_len], 0..) |*l, k| {
                    if (!std.mem.eql(u8, l.value.slice(), value)) continue;
                    if (!std.mem.eql(u8, l.name.slice(), name)) continue;
                    const run = l.run;
                    self.dropLaunch(@intCast(k));
                    self.remember(.{ .at = at, .what = .{ .root = .{ .serial = serial, .run = run } } });
                    self.rooted(serial, run);
                    return;
                }
                self.forged +|= 1;
                return;
            }
        }

        fn rooted(self: *Self, serial: Serial, run: RunId) void {
            const p = self.get(serial) orelse return;
            if (p.root == null) p.root = run;
        }

        pub fn touch(self: *Self, at: At, target: Serial) void {
            self.remember(.{ .at = at, .what = .{ .touch = target } });
            self.wasTouched(target);
        }

        fn wasTouched(self: *Self, target: Serial) void {
            if (target == 0) {
                self.zero_touched = true;
                return;
            }
            const p = self.get(target) orelse return;
            p.touched = true;
        }

        /// The process `serial` ended: it makes no more reports, though some may still be in the ring
        /// of files.
        pub fn exit(self: *Self, at: At, serial: Serial) void {
            self.remember(.{ .at = at, .what = .{ .exit = serial } });
            self.hasEnded(serial);
        }

        fn hasEnded(self: *Self, serial: Serial) void {
            const i = self.find(serial) orelse return;
            const p = &self.table[i];
            if (p.ended) return;
            p.ended = true;
            p.ended_next = none;
            if (self.ended_last == none) self.ended_first = i else self.table[self.ended_last].ended_next = i;
            self.ended_last = i;
        }

        /// Who the process `serial` is, from every report given so far.
        pub fn authorOf(self: *const Self, serial: Serial) Author {
            if (serial == 0) return .{ .of = .{ .none = .no_serial }, .touched = self.zero_touched };
            const i = self.find(serial) orelse return .{ .of = .{ .none = if (self.isGone(serial)) .gap else .no_run } };
            const p = &self.table[i];
            return .{
                .of = if (p.reused) .{ .none = .serial_reused } else if (p.root) |r| .{ .run = r } else p.from.of,
                .touched = p.touched or (p.root == null and p.from.touched),
            };
        }

        /// Whether the process may be one let go: serials are given in order and never again, so those
        /// from before the ring lie below every one let go.
        fn isGone(self: *const Self, serial: Serial) bool {
            const g = self.gone orelse return false;
            return serial >= g.lo and serial <= g.hi;
        }

        fn bucketOf(serial: Serial) usize {
            const bits = comptime std.math.log2_int(usize, buckets);
            return @intCast((serial *% 0x9e3779b97f4a7c15) >> @intCast(64 - @as(u7, bits)));
        }

        fn find(self: *const Self, serial: Serial) ?u32 {
            var i = self.heads[bucketOf(serial)];
            while (i != none) : (i = self.table[i].next) {
                if (self.table[i].serial == serial) return i;
            }
            return null;
        }

        /// The process's place, made when it has none. Null when every place holds a process that
        /// still runs: it counts as gone.
        fn get(self: *Self, serial: Serial) ?*Proc {
            if (self.find(serial)) |i| return &self.table[i];
            const was_gone = self.isGone(serial);
            if (self.free == none and self.used == size.processes) self.letGoEnded();
            const i = if (self.free != none) blk: {
                const i = self.free;
                self.free = self.table[i].next;
                break :blk i;
            } else if (self.used < size.processes) blk: {
                self.used += 1;
                break :blk self.used - 1;
            } else {
                self.markGone(serial);
                return null;
            };
            const b = bucketOf(serial);
            self.table[i] = .{ .serial = serial, .next = self.heads[b] };
            self.heads[b] = i;
            // What was known of it is not any more.
            if (was_gone) self.table[i].from = .{ .of = .{ .none = .gap } };
            return &self.table[i];
        }

        fn markGone(self: *Self, serial: Serial) void {
            self.gone = if (self.gone) |g| .{ .lo = @min(g.lo, serial), .hi = @max(g.hi, serial) } else .{ .lo = serial, .hi = serial };
        }

        /// Lets go of the process that ended first.
        fn letGoEnded(self: *Self) void {
            const i = self.ended_first;
            if (i == none) return;
            const p = &self.table[i];
            self.ended_first = p.ended_next;
            if (self.ended_first == none) self.ended_last = none;
            self.markGone(p.serial);
            var link = &self.heads[bucketOf(p.serial)];
            while (link.* != i) link = &self.table[link.*].next;
            link.* = p.next;
            p.next = self.free;
            self.free = i;
        }

        fn remember(self: *Self, e: Event) void {
            if (self.history_len == size.history) {
                self.history_whole = false;
                return;
            }
            self.history[self.history_len] = e;
            self.history_len += 1;
        }

        /// The processes as count `c`, just opened from a moment, has them: those reported in its
        /// past. False when that past is no longer whole, and nothing is known of its processes.
        pub fn restored(self: *Self, counts: *const counts_mod.CountsSized(size), c: Count) bool {
            self.clear();
            if (!self.history_whole) return false;
            for (self.history[0..self.history_len]) |e| {
                if (!counts.visible(c, e.at.count, e.at.n)) continue;
                switch (e.what) {
                    .fork => |f| self.made(f.creator, f.child),
                    .root => |r| self.rooted(r.serial, r.run),
                    .touch => |t| self.wasTouched(t),
                    .exit => |s| self.hasEnded(s),
                }
            }
            return true;
        }
    };
}

const testing = std.testing;

fn testProcs() !*Procs {
    const p = try testing.allocator.create(Procs);
    p.init();
    return p;
}

test "a run starts only from a value the helper put in, once" {
    const p = try testProcs();
    defer testing.allocator.destroy(p);
    try p.launch(1, "A", "aaaa");
    p.fork(.{ .count = 0, .n = 0 }, 1, 100);
    p.exec(.{ .count = 0, .n = 1 }, 100, "/usr/local/bin/ravine-run\x00--token\x00aaaa\x00A\x00sh\x00");
    p.fork(.{ .count = 0, .n = 2 }, 100, 101);
    try testing.expectEqual(Author.Of{ .run = 1 }, p.authorOf(101).of);
    // The same value again, and a launch with none, start nothing.
    p.fork(.{ .count = 0, .n = 4 }, 1, 300);
    p.exec(.{ .count = 0, .n = 5 }, 300, "/usr/local/bin/ravine-run\x00--token\x00aaaa\x00A\x00sh\x00");
    p.fork(.{ .count = 0, .n = 6 }, 1, 301);
    p.exec(.{ .count = 0, .n = 7 }, 301, "/bin/true\x00/tmp/ravine-run\x00A\x00");
    try testing.expectEqual(Author.Of{ .none = .no_run }, p.authorOf(300).of);
    try testing.expectEqual(Author.Of{ .none = .no_run }, p.authorOf(301).of);
    try testing.expectEqual(@as(u32, 2), p.forged);
}

test "execs that name ravine-run in vain without end stop nothing" {
    const p = try testProcs();
    defer testing.allocator.destroy(p);
    p.forged = std.math.maxInt(u32) - 1;
    for (0..3) |i| {
        p.exec(.{ .count = 0, .n = i }, 100, "/tmp/ravine-run\x00A\x00");
        p.exec(.{ .count = 0, .n = i }, 100, "/tmp/ravine-run\x00--token\x00aaaa\x00A\x00");
    }
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), p.forged);
}

test "runs are launched without end, and a launch that never came gives its place" {
    const p = try testProcs();
    defer testing.allocator.destroy(p);
    var argv: [96]u8 = undefined;
    for (1..4 * limits.launches) |i| {
        var name: [16]u8 = undefined;
        const who = try std.fmt.bufPrint(&name, "r{d}", .{i});
        try p.launch(@intCast(i), who, who);
        // Every other launch fails before its exec.
        if (i % 2 == 0) continue;
        p.fork(.{ .count = 0, .n = i }, 1, 1000 + i);
        p.exec(.{ .count = 0, .n = i }, 1000 + i, try std.fmt.bufPrint(&argv, "/x/ravine-run\x00--token\x00{s}\x00{s}\x00", .{ who, who }));
        try testing.expectEqual(Author.Of{ .run = @intCast(i) }, p.authorOf(1000 + i).of);
    }
}

test "processes come and go without end: each keeps its run, one let go is a gap, never of no run" {
    const p = try testProcs();
    defer testing.allocator.destroy(p);
    try p.launch(1, "A", "aaaa");
    p.fork(.{ .count = 0, .n = 0 }, 1, 100);
    p.exec(.{ .count = 0, .n = 1 }, 100, "/x/ravine-run\x00--token\x00aaaa\x00A\x00");
    const many = 5 * limits.processes;
    for (0..many) |i| {
        const s: Serial = 1000 + i;
        // Each is made by the one before, which has ended: the walk to the launch holds.
        p.fork(.{ .count = 0, .n = i }, if (i == 0) 100 else s - 1, s);
        try testing.expectEqual(Author.Of{ .run = 1 }, p.authorOf(s).of);
        p.exit(.{ .count = 0, .n = i }, s);
    }
    try testing.expectEqual(Author.Of{ .none = .gap }, p.authorOf(1000).of);
    try testing.expectEqual(Author.Of{ .run = 1 }, p.authorOf(1000 + many - 1).of);
    try testing.expectEqual(Author.Of{ .run = 1 }, p.authorOf(100).of);
    try testing.expectEqual(Author.Of{ .none = .no_run }, p.authorOf(1).of);
}

test "more processes running at once than are kept: those left out are a gap" {
    const p = try testProcs();
    defer testing.allocator.destroy(p);
    for (0..limits.processes + 10) |i| p.fork(.{ .count = 0, .n = i }, 1, 1000 + i);
    try testing.expectEqual(Author.Of{ .none = .no_run }, p.authorOf(1000).of);
    const out = 1000 + limits.processes;
    try testing.expectEqual(Author.Of{ .none = .gap }, p.authorOf(out).of);
    // One made by a process left out is as unknown, once there is room for it.
    p.exit(.{ .count = 0, .n = 0 }, 1000);
    p.fork(.{ .count = 0, .n = 0 }, out, 1 << 40);
    try testing.expectEqual(Author.Of{ .none = .gap }, p.authorOf(1 << 40).of);
}

test "a touch reaches the process, those it makes after, and none it made before" {
    const p = try testProcs();
    defer testing.allocator.destroy(p);
    p.fork(.{ .count = 0, .n = 0 }, 1, 100);
    p.fork(.{ .count = 0, .n = 1 }, 100, 101);
    p.touch(.{ .count = 0, .n = 2 }, 100);
    p.fork(.{ .count = 0, .n = 3 }, 100, 102);
    try testing.expect(p.authorOf(100).touched);
    try testing.expect(!p.authorOf(101).touched);
    try testing.expect(p.authorOf(102).touched);
    // A serial given again names no one process.
    p.fork(.{ .count = 0, .n = 4 }, 1, 101);
    try testing.expectEqual(Author.Of{ .none = .serial_reused }, p.authorOf(101).of);
}
