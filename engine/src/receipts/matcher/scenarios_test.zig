//! The synthetic runs of `research/2026-12-01-vm-kernel-wave2-counter-audit/poc/matcher`
//! (M1 to M12; the audit has no M5) and Track 7's control, each with the verdict the rules
//! expect, then the cases the decision and the trial `MatcherRing` add: `ptrace`, UDP by source
//! port, overlayfs copy-up, restores, the window from the moment, and "not matched yet".
//!
//! Every case has two runs: process 100 launches run A, process 200 run B. The kernel numbers
//! every report in order; a fact's mark is the kernel's next number when the fact is delivered.

const std = @import("std");
const types = @import("types.zig");
const match = @import("match.zig");

const testing = std.testing;
const FileFact = types.FileFact;
const FileKey = types.FileKey;
const Body = types.Body;
const FactOpinion = types.FactOpinion;
const ReportOpinion = types.ReportOpinion;

const root_dev: u32 = 0xFD00001;
const vda_offset: u64 = 1048576;
const run_a: types.RunId = 1;
const run_b: types.RunId = 2;
const value_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const value_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const notes: FileKey = .{ .dev = root_dev, .ino = 1000, .gen = 7 };

fn ip4(a: u8, b: u8, c: u8, d: u8) u128 {
    return 0xffff_0000_0000 | (@as(u128, a) << 24) | (@as(u128, b) << 16) | (@as(u128, c) << 8) | d;
}

fn World(comptime planted: match.Planted) type {
    return WorldSized(planted, .{});
}

fn WorldSized(comptime planted: match.Planted, comptime size: match.Size) type {
    return struct {
        const Self = @This();
        const M = match.MatcherSized(planted, size);

        m: *M,
        n: types.Number = 0,
        line: u64 = 0,
        /// The first fact's index of each commit or connection given, for the checks.
        given: [64]u32 = undefined,
        given_len: u32 = 0,

        fn init() !Self {
            const m = try testing.allocator.create(M);
            errdefer testing.allocator.destroy(m);
            try m.init(root_dev, vda_offset, 7);
            var w: Self = .{ .m = m };
            try m.procs.launch(run_a, "A", value_a);
            try m.procs.launch(run_b, "B", value_b);
            try w.launch(100, "A", value_a);
            try w.launch(200, "B", value_b);
            return w;
        }

        fn deinit(self: *Self) void {
            testing.allocator.destroy(self.m);
        }

        fn launch(self: *Self, pser: types.Serial, name: []const u8, value: []const u8) !void {
            try self.rep(1, .{ .fork = .{ .child = pser } });
            var buf: [128]u8 = undefined;
            const argv = try std.fmt.bufPrint(&buf, "/usr/local/bin/ravine-run\x00--token\x00{s}\x00{s}\x00sh\x00", .{ value, name });
            try self.rep(pser, .{ .exec = .{ .argv = try .of(argv) } });
        }

        /// A report, drained at once.
        fn rep(self: *Self, pser: types.Serial, body: Body) !void {
            try self.m.report(.{ .count = self.m.count(), .n = self.n, .pser = pser, .body = body });
            self.n += 1;
            try self.m.drained(self.m.count(), self.n);
        }

        /// A report the full ring lost: it takes a number, and the gap shows.
        fn lostOne(self: *Self, ring: types.Ring) !void {
            try self.m.lost(self.m.count(), ring, self.n, 1);
            self.n += 1;
            try self.m.drained(self.m.count(), self.n);
        }

        /// A report of the lifecycle ring (fork, exec, exit, ptrace) the ring lost.
        fn lostLifecycle(self: *Self) !void {
            try self.lostOne(.lifecycle);
        }

        /// A report of the act ring (files, sockets) the ring lost.
        fn lostAct(self: *Self) !void {
            try self.lostOne(.act);
        }

        fn commit(self: *Self, tid: types.Tid, facts: []const FileFact) !u64 {
            const first = self.m.nextFact();
            try self.m.commit(self.m.count(), tid, self.n, self.line, facts);
            try self.m.delivered(self.m.count(), tid);
            self.line += facts.len;
            _ = try self.m.decide();
            return first;
        }

        /// A commit the disk source read the time of, in nanoseconds of the guest's clock.
        fn commitAt(self: *Self, tid: types.Tid, time: u64, facts: []const FileFact) !u64 {
            const first = self.m.nextFact();
            try self.m.commitTimed(self.m.count(), tid, time, self.n, self.line, facts);
            try self.m.delivered(self.m.count(), tid);
            self.line += facts.len;
            _ = try self.m.decide();
            return first;
        }

        fn conn(self: *Self, c: types.Connection) !u64 {
            const first = self.m.nextFact();
            try self.m.connection(self.m.count(), self.n, self.line, c);
            self.line += 1;
            _ = try self.m.decide();
            return first;
        }

        /// Takes the opinions as the helper does, counts them, and has the matcher let go.
        fn take(self: *Self, tally: *Tally) !void {
            var at = self.m.untaken();
            while (self.m.next(&at)) |said| switch (said) {
                .fact => |f| {
                    try testing.expectEqual(@as(u64, tally.facts), f.index);
                    tally.facts += 1;
                    switch (f.opinion) {
                        .matched => |r| if (r == run_a) {
                            tally.of_a += 1;
                        },
                        .unattributed => |why| switch (why) {
                            .gap => tally.gaps += 1,
                            .no_report => tally.no_report += 1,
                            .several_runs, .no_run, .serial_reused, .no_serial, .no_key => {},
                        },
                        .unverified_touched => {},
                    }
                },
                .report => |r| {
                    tally.reports += 1;
                    switch (r.opinion) {
                        .matched => tally.reports_matched += 1,
                        .mismatch => tally.mismatches += 1,
                        .none => {},
                    }
                },
            };
            self.m.took(at);
            try self.m.letGo();
        }

        fn expect(self: *Self, fact: u64, want: FactOpinion) !void {
            const got = self.m.ofFact(fact) orelse {
                std.debug.print("fact {d}: not matched yet, wanted {any}\n", .{ fact, want });
                return error.TestExpectedEqual;
            };
            if (!got.eql(want)) {
                std.debug.print("fact {d}: {any}, wanted {any}\n", .{ fact, got, want });
                return error.TestExpectedEqual;
            }
        }
    };
}

/// The opinions taken so far.
const Tally = struct {
    facts: u32 = 0,
    of_a: u32 = 0,
    gaps: u32 = 0,
    no_report: u32 = 0,
    reports: u32 = 0,
    reports_matched: u32 = 0,
    mismatches: u32 = 0,
};

const W = World(.none);

fn write(file: FileKey, tid: types.Tid) Body {
    return .{ .write = .{ .file = file, .tid = tid } };
}

fn raw(block: u64) Body {
    return .{ .blkwrite = .{ .offset = vda_offset + block * types.block_size, .len = types.block_size } };
}

fn wfact(file: FileKey, block: u64) FileFact {
    var f: FileFact = .{ .op = .write, .file = file };
    f.ranges[0] = .{ .start = block, .len = 1 };
    f.range_count = 1;
    return f;
}

fn entry(parent: u64, name: []const u8) !types.Entry {
    return .{ .parent = parent, .name = try types.Name.of(name) };
}

test "M1: a raw write to a block of a file run A wrote once is B's, never A's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, raw(5000));
    const c50 = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c50, .{ .matched = run_b });
}

test "M2: a new file's data lands as a change of blocks; a later raw write is B's" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2000, .gen = 9 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 10, .entry = try entry(500, "new.bin") } });
    try w.rep(100, write(key, 10));
    const c10 = try w.commit(10, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = try entry(500, "new.bin") }});
    const c11 = try w.commit(11, &.{.{ .op = .change, .file = key, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 4096 }});
    try w.rep(200, raw(6000));
    const c50 = try w.commit(50, &.{wfact(key, 6000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c11, .{ .matched = run_a });
    try w.expect(c50, .{ .matched = run_b });
}

test "M3: B's raw write lands before A's writeback; neither takes the other's commit" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    try w.rep(200, raw(5000));
    const c10 = try w.commit(10, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644, .size = 8192 }});
    const c11 = try w.commit(11, &.{wfact(notes, 5000)});
    const c16 = try w.commit(16, &.{wfact(notes, 5001)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c11, .{ .matched = run_b });
    try w.expect(c16, .{ .matched = run_a });
}

test "M4: an append whose data lands at a later writeback is A's in both commits" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{.{ .op = .change, .file = notes, .what = .{ .size = true, .mtime = true }, .mode = 0o644, .size = 12288 }});
    const c16 = try w.commit(16, &.{wfact(notes, 5002)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c16, .{ .matched = run_a });
}

test "M6: overlayfs copy-up writes the data with no write report; the creator's report accounts for it" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 3000, .gen = 4 };
    try w.rep(200, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = try entry(600, "copied.bin") } });
    try w.rep(200, .{ .setattr = .{ .file = key, .tid = 20, .mode = 0o600 } });
    const c20 = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o600, .entry = try entry(600, "copied.bin") }});
    const c21 = try w.commit(21, &.{.{ .op = .change, .file = key, .what = .{ .size = true, .blocks = true }, .mode = 0o600, .size = 100000 }});
    try w.expect(c20, .{ .matched = run_b });
    try w.expect(c21, .{ .matched = run_b });
}

test "M7: B writes A's file 20 transactions later; the later commit is B's alone" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, write(notes, 30));
    const c32 = try w.commit(32, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c32, .{ .matched = run_b });
}

fn udpCase(nat: bool) !void {
    var w = try W.init();
    defer w.deinit();
    const dns = ip4(1, 1, 1, 1);
    try w.rep(100, .{ .connect = .{ .proto = .udp, .flow = .{ .dst = dns, .dport = 53 } } });
    try w.rep(200, .{ .fork = .{ .child = 300 } });
    const src: u128 = if (nat) ip4(172, 17, 0, 2) else ip4(192, 168, 127, 2);
    const sport: u16 = if (nat) 5353 else 41000;
    try w.rep(300, .{ .udp_send = .{ .flow = .{ .src = src, .sport = sport, .dst = dns, .dport = 53 } } });
    const seen: types.Flow = .{ .src = ip4(192, 168, 127, 2), .sport = 41000, .dst = dns, .dport = 53 };
    try w.rep(0, .{ .egress = .{ .proto = .udp, .flow = seen, .original_sport = sport } });
    const f = try w.conn(.{ .proto = .udp, .flow = seen, .boundary_n = 1 });
    try w.expect(f, .{ .matched = run_b });
}

test "M8: UDP is joined by source port: B's unconnected send to a server A connect()ed is B's" {
    try udpCase(false);
}

test "M9: the same behind Docker's translation, by the original source port" {
    try udpCase(true);
}

test "M10: a serial given twice names no one process from the second fork on" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, .{ .fork = .{ .child = 100 } });
    try w.rep(100, write(notes, 60));
    const c60 = try w.commit(60, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c60, .{ .unattributed = .serial_reused });
}

test "M11: an exec that names ravine-run with no value the helper put in starts nothing" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, .{ .fork = .{ .child = 300 } });
    try w.rep(300, .{ .exec = .{ .argv = try .of("/bin/true\x00/tmp/ravine-run\x00A\x00") } });
    try w.rep(300, write(notes, 70));
    const c70 = try w.commit(70, &.{wfact(notes, 5000)});
    try w.expect(c70, .{ .matched = run_b });
}

test "M12: A's launch value read and exec'd again by B starts nothing: a value is spent once" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, .{ .fork = .{ .child = 300 } });
    try w.rep(300, .{ .exec = .{ .argv = try .of("/usr/local/bin/ravine-run\x00--token\x00" ++ value_a ++ "\x00A\x00sh\x00") } });
    try w.rep(300, write(notes, 70));
    const c70 = try w.commit(70, &.{wfact(notes, 5000)});
    try w.expect(c70, .{ .matched = run_b });
    try testing.expectEqual(@as(u32, 1), w.m.procs.forged);
}

test "Track 7's control: a raw write to a file no run wrote is the raw writer's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, raw(5000));
    const c50 = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c50, .{ .matched = run_b });
}

test "a hidden write: a fact no report accounts for, with no gap, is unattributed: no report" {
    var w = try W.init();
    defer w.deinit();
    const c50 = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c50, .{ .unattributed = .no_report });
    var u: FileFact = .{ .op = .unowned };
    u.ranges[0] = .{ .start = 9000, .len = 1 };
    u.range_count = 1;
    const c51 = try w.commit(51, &.{u});
    try w.expect(c51, .{ .unattributed = .no_report });
}

test "two runs write one file in one transaction: several runs, never split" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    try w.rep(200, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .unattributed = .several_runs });
}

test "ptrace: a process touched by another makes its later facts unverified, never its run's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, .{ .touch = .{ .target = 100 } });
    try w.rep(100, write(notes, 20));
    const c20 = try w.commit(20, &.{wfact(notes, 5001)});
    // A child made after the touch carries the touched memory.
    try w.rep(100, .{ .fork = .{ .child = 101 } });
    const other: FileKey = .{ .dev = root_dev, .ino = 1001, .gen = 1 };
    try w.rep(101, write(other, 30));
    const c30 = try w.commit(30, &.{wfact(other, 5100)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c20, .unverified_touched);
    try w.expect(c30, .unverified_touched);
}

test "UDP by source port: two runs to one server are told apart" {
    var w = try W.init();
    defer w.deinit();
    const dns = ip4(1, 1, 1, 1);
    const me = ip4(192, 168, 127, 2);
    try w.rep(100, .{ .udp_send = .{ .flow = .{ .src = me, .sport = 41001, .dst = dns, .dport = 53 } } });
    try w.rep(200, .{ .udp_send = .{ .flow = .{ .src = me, .sport = 41000, .dst = dns, .dport = 53 } } });
    const fb = try w.conn(.{ .proto = .udp, .flow = .{ .src = me, .sport = 41000, .dst = dns, .dport = 53 }, .boundary_n = 1 });
    const fa = try w.conn(.{ .proto = .udp, .flow = .{ .src = me, .sport = 41001, .dst = dns, .dport = 53 }, .boundary_n = 2 });
    try w.expect(fb, .{ .matched = run_b });
    try w.expect(fa, .{ .matched = run_a });
}

test "TCP is joined by its initial sequence number and remote address and port" {
    var w = try W.init();
    defer w.deinit();
    const web = ip4(1, 1, 1, 1);
    try w.rep(100, .{ .tcp_syn = .{ .flow = .{ .src = ip4(172, 17, 0, 2), .sport = 40000, .dst = web, .dport = 80 }, .isn = 77 } });
    const f = try w.conn(.{ .proto = .tcp, .flow = .{ .src = ip4(192, 168, 127, 3), .sport = 40945, .dst = web, .dport = 80 }, .isn = 77, .boundary_n = 1 });
    const g = try w.conn(.{ .proto = .tcp, .flow = .{ .src = ip4(192, 168, 127, 3), .sport = 40946, .dst = web, .dport = 80 }, .isn = 78, .boundary_n = 2 });
    try w.expect(f, .{ .matched = run_a });
    try w.expect(g, .{ .unattributed = .no_report });
}

test "a connection whose line names no key is not a hidden act: nothing could be held against it" {
    var w = try W.init();
    defer w.deinit();
    const web = ip4(1, 1, 1, 1);
    // Run A connects, and the boundary's line gives the address alone.
    try w.rep(100, .{ .tcp_syn = .{ .flow = .{ .src = ip4(10, 0, 0, 2), .sport = 40000, .dst = web, .dport = 443 }, .isn = 77 } });
    try w.rep(100, .{ .udp_send = .{ .flow = .{ .src = ip4(10, 0, 0, 2), .sport = 5353, .dst = web, .dport = 53 } } });
    const tcp = try w.conn(.{ .proto = .tcp, .flow = .{ .dst = web, .dport = 443 }, .boundary_n = 1 });
    const udp = try w.conn(.{ .proto = .udp, .flow = .{ .dst = web, .dport = 53 }, .boundary_n = 2 });
    try w.expect(tcp, .{ .unattributed = .no_key });
    try w.expect(udp, .{ .unattributed = .no_key });
    // One that names its key and has no report is still the sign of a hidden act.
    const hidden = try w.conn(.{ .proto = .tcp, .flow = .{ .dst = web, .dport = 443 }, .isn = 78, .boundary_n = 3 });
    try w.expect(hidden, .{ .unattributed = .no_report });
    // A raw socket chooses both, and 0 is a choice like another.
    const zero = try w.conn(.{ .proto = .tcp, .flow = .{ .dst = web, .dport = 443 }, .isn = 0, .boundary_n = 4 });
    try w.expect(zero, .{ .unattributed = .no_report });
    const port = try w.conn(.{ .proto = .udp, .flow = .{ .sport = 0, .dst = web, .dport = 53 }, .boundary_n = 5 });
    try w.expect(port, .{ .unattributed = .no_report });
}

test "a restore opens a new count: a report of one side never matches a fact of the other" {
    var w = try W.init();
    defer w.deinit();
    const moment: types.Moment = .{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 4, .boundary = 0 };
    try w.m.checkpoint(moment);
    // After the checkpoint, B writes file 1000 hidden from the kernel.
    const hidden = try w.commit(6, &.{wfact(notes, 5000)});
    try w.expect(hidden, .{ .unattributed = .no_report });
    // The restore takes the kernel's numbers and the file keys back; A writes the same key.
    try testing.expectError(error.RingNotDrained, w.m.restore(moment, w.n + 1, 6));
    // The paused guest committed transaction 7, which the disk source has not delivered.
    try testing.expectError(error.DiskNotDelivered, w.m.restore(moment, w.n, 7));
    _ = try w.m.restore(moment, w.n, 6);
    w.n = moment.kernel;
    try w.rep(100, write(notes, 5));
    const again = try w.commit(5, &.{wfact(notes, 5000)});
    try w.expect(again, .{ .matched = run_a });
    // The processes of the checkpoint's past are still known in the new count.
    try testing.expectEqual(@as(types.Count, 1), w.m.count());
}

/// A checkpoint taken now, with transactions `applied + 1` to `commit` under way.
fn checkpointNow(w: anytype, applied: types.Tid, commit_n: types.Tid) !types.Moment {
    const moment: types.Moment = .{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = commit_n, .applied = applied, .boundary = 0 };
    try w.m.checkpoint(moment);
    return moment;
}

/// The computer goes back to `moment`, everything of its paused guest delivered up to `disk_head`.
fn restoreTo(w: anytype, moment: types.Moment, disk_head: types.Tid) !void {
    _ = try w.m.restore(moment, w.n, disk_head);
    w.n = moment.kernel;
}

test "after a restore, what a program does in a transaction under way at the checkpoint is its own" {
    for ([_]bool{ false, true }) |taken| {
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        _ = try w.commit(20, &.{});
        // Two transactions are under way, the kernel's most.
        try restoreTo(&w, try checkpointNow(&w, 20, 22), 20);
        const key: FileKey = .{ .dev = root_dev, .ino = 2900, .gen = 1 };
        const name = try entry(500, "r");
        try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 21, .entry = name } });
        const created = w.m.nextReport() - 1;
        try w.rep(100, write(notes, 22));
        const written = w.m.nextReport() - 1;
        const made = try w.commit(21, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = name }});
        try w.expect(made, .{ .matched = run_a });
        try testing.expectEqual(ReportOpinion.matched, w.m.ofReport(created).?);
        if (taken) try w.take(&tally);
        try w.expect(try w.commit(22, &.{inodeChange(notes, .{ .mtime = true }, 9000)}), .{ .matched = run_a });
        if (taken) try w.take(&tally);
        // Its data lands later, once.
        try w.expect(try w.commit(24, &.{wfact(notes, 5000)}), .{ .matched = run_a });
        if (!taken) try testing.expectEqual(ReportOpinion.matched, w.m.ofReport(written).?);
    }
}

const gap_said: FactOpinion = .{ .unattributed = .gap };
const hidden_said: FactOpinion = .{ .unattributed = .no_report };

fn unowned(block: u64) FileFact {
    var f: FileFact = .{ .op = .unowned };
    f.ranges[0] = .{ .start = block, .len = 1 };
    f.range_count = 1;
    return f;
}

test "after a restore, what was reported just before its checkpoint is a gap when it lands, never a hidden act" {
    // The opinions taken as they are written or not; the checkpoint the last or not.
    for ([_]bool{ false, true }) |taken| for ([_]bool{ false, true }) |older| {
        errdefer std.debug.print("taken {any}, a later checkpoint {any}\n", .{ taken, older });
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const made: FileKey = .{ .dev = root_dev, .ino = 2900, .gen = 1 };
        const cut: FileKey = .{ .dev = root_dev, .ino = 2901, .gen = 1 };
        const linked: FileKey = .{ .dev = root_dev, .ino = 2902, .gen = 1 };
        const a = try entry(500, "a");
        const web = ip4(1, 1, 1, 1);
        const tcp: types.Connection = .{ .proto = .tcp, .flow = .{ .dst = web, .dport = 443 }, .isn = 77, .boundary_n = 1 };
        const udp: types.Connection = .{ .proto = .udp, .flow = .{ .sport = 4000, .dst = web, .dport = 53 }, .boundary_n = 2 };
        // Written, and its data waits in memory; then, in the transactions under way, a file made, one cut
        // and written, one made that is linked after the restore. A block written raw, and two packets.
        try w.rep(100, write(notes, 20));
        try w.expect(try w.commitAt(20, 100 * second, &.{inodeChange(notes, .{ .mtime = true }, 9000)}), .{ .matched = run_a });
        try w.rep(100, .{ .name = .{ .op = .create, .file = made, .tid = 21, .entry = a } });
        try w.rep(100, write(made, 21));
        try w.rep(100, .{ .setattr = .{ .file = cut, .tid = 22, .size = 0 } });
        try w.rep(100, write(cut, 22));
        try w.rep(100, .{ .name = .{ .op = .create, .file = linked, .tid = 22, .entry = a } });
        try w.rep(200, raw(8000));
        try w.rep(100, .{ .tcp_syn = .{ .flow = tcp.flow, .isn = 77 } });
        try w.rep(100, .{ .udp_send = .{ .flow = udp.flow } });
        const moment = try checkpointNow(&w, 20, 22);
        if (older) {
            _ = try w.commitAt(21, 105 * second, &.{});
            if (taken) try w.take(&tally);
            _ = try checkpointNow(&w, 21, 23);
        }
        if (taken) try w.take(&tally);
        try restoreTo(&w, moment, if (older) 21 else 20);

        // A writes the file it made once more, and links the other: the makings stay without a report.
        try w.rep(100, write(made, 21));
        try w.rep(100, .{ .name = .{ .op = .link, .file = linked, .tid = 22, .entry = try entry(500, "b") } });
        const link = w.m.nextReport() - 1;
        const making = try w.commitAt(21, 1 * second, &.{.{ .op = .create, .file = made, .mode = 0o644, .entry = a, .links = 1 }});
        try w.expect(making, gap_said);
        if (taken) try w.take(&tally);
        const under_way = try w.commitAt(22, 6 * second, &.{
            inodeChange(cut, .{ .size = true, .mtime = true }, 0),
            .{ .op = .create, .file = linked, .mode = 0o644, .entry = a, .links = 2 },
            .{ .op = .link, .file = linked, .mode = 0o644, .entry = try entry(500, "b"), .links = 2 },
        });
        try w.expect(under_way, gap_said);
        try w.expect(under_way + 1, gap_said);
        try w.expect(under_way + 2, .{ .matched = run_a });
        try testing.expectEqual(ReportOpinion{ .none = .kernel_gap }, w.m.ofReport(link).?);
        if (taken) try w.take(&tally);
        // The data, with the inode's change beside it; the block; the packets, sent again.
        const landed = try w.commitAt(24, 20 * second, &.{
            inodeChange(notes, .{}, 9000), blocksFact(notes, 9000, 6200, 3), wfact(cut, 7000), wfact(.{ .dev = root_dev, .ino = 2903, .gen = 1 }, 8000), unowned(8001),
        });
        for (0..5) |k| try w.expect(landed + k, gap_said);
        try w.expect(try w.conn(tcp), gap_said);
        try w.expect(try w.conn(udp), gap_said);
        if (taken) try w.take(&tally);

        // What a transaction begun since shows was done since, and so was a mode set beside data that lands.
        const other: FileKey = .{ .dev = root_dev, .ino = 2904, .gen = 1 };
        const since = try w.commitAt(25, 30 * second, &.{
            .{ .op = .create, .file = other, .mode = 0o644, .entry = try entry(500, "h") },
            inodeChange(notes, .{ .mode = true }, 9000),
            inodeChange(cut, .{ .size = true }, 0),
            wfact(cut, 7000),
        });
        for (0..3) |k| try w.expect(since + k, hidden_said);
        try w.expect(since + 3, gap_said);
        if (taken) try w.take(&tally);
        // Past the minute of the last transaction under way, all that lands was written since.
        const late = try w.commitAt(40, 67 * second, &.{ wfact(other, 7100), wfact(notes, 6200), unowned(8001) });
        for (0..3) |k| try w.expect(late + k, hidden_said);
        // A packet goes out again for a little longer, and the boundary says a connection when it ends: one
        // it had begun by then can be of such a packet however late its line. A UDP socket can speak again
        // for good.
        var again = tcp;
        again.isn = 78;
        for ([_]u64{ 10, 11, 12 }) |n| {
            again.boundary_n = n;
            if (n == 11) try w.m.mark(.{ .count = 1, .drained = w.n, .boundary = 11 });
            _ = try w.commitAt(@intCast(31 + n), (59 + 10 * (n - 9)) * second, &.{});
            if (n == 12) try w.m.mark(.{ .count = 1, .drained = w.n, .boundary = 11 });
            try w.expect(try w.conn(again), if (n == 12) hidden_said else gap_said);
        }
        again.boundary_n = 11;
        try w.expect(try w.conn(again), gap_said);
        var speaks = udp;
        speaks.boundary_n = 13;
        try w.expect(try w.conn(speaks), gap_said);
    };
}

test "after a restore, content that can hold what another wrote before its checkpoint is no run's alone" {
    for ([_]bool{ false, true }) |taken| {
        errdefer std.debug.print("taken {any}\n", .{taken});
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const other: FileKey = .{ .dev = root_dev, .ino = 2910, .gen = 1 };
        const since: FileKey = .{ .dev = root_dev, .ino = 2911, .gen = 1 };
        const name = try entry(500, "s");
        // B writes two files just before the checkpoint, one of them in the transaction under way.
        try w.rep(200, write(notes, 20));
        _ = try w.commitAt(20, 100 * second, &.{inodeChange(notes, .{ .mtime = true }, 9000)});
        try w.rep(200, write(other, 22));
        try restoreTo(&w, try checkpointNow(&w, 20, 22), 20);
        // A writes both just after the restore, and the data of the two runs lands at once.
        try w.rep(100, write(other, 22));
        try w.rep(100, write(notes, 23));
        const cut = try w.commitAt(22, 5 * second, &.{ inodeChange(other, .{ .mtime = true }, 9000), wfact(other, 7000) });
        // The time of its last change is A's: A wrote it last.
        try w.expect(cut, .{ .matched = run_a });
        try w.expect(cut + 1, gap_said);
        if (taken) try w.take(&tally);
        const both = try w.commitAt(23, 10 * second, &.{ inodeChange(notes, .{ .size = true, .mtime = true }, 9500), wfact(notes, 5000) });
        for (0..2) |k| try w.expect(both + k, gap_said);
        // A file made since holds nothing older, whoever writes it; nor does one A cuts.
        try w.rep(100, .{ .name = .{ .op = .create, .file = since, .tid = 24, .entry = name } });
        try w.rep(100, write(since, 24));
        try w.rep(100, .{ .setattr = .{ .file = other, .tid = 24, .size = 0 } });
        const made = try w.commitAt(24, 15 * second, &.{ .{ .op = .create, .file = since, .mode = 0o644, .entry = name }, inodeChange(other, .{ .size = true, .mtime = true }, 0) });
        for (0..2) |k| try w.expect(made + k, .{ .matched = run_a });
        if (taken) try w.take(&tally);
        try w.expect(try w.commitAt(26, 25 * second, &.{wfact(since, 7300)}), .{ .matched = run_a });
        if (taken) try w.take(&tally);
        // Once synced, nothing of it is left to land.
        try w.rep(100, .{ .sync = .{ .file = since, .next_tid = 26, .head = w.n } });
        try w.expect(try w.commitAt(27, 30 * second, &.{wfact(since, 7300)}), hidden_said);
        // Past the minute, what A writes is A's.
        try w.rep(100, write(notes, 40));
        try w.expect(try w.commitAt(40, 70 * second, &.{wfact(notes, 5000)}), .{ .matched = run_a });
    }
}

test "after a restore, a loss from long before its checkpoint can have been a UDP socket's, and nothing else" {
    for ([_]bool{ false, true }) |lost| {
        errdefer std.debug.print("a report lost {any}\n", .{lost});
        var w = try W.init();
        defer w.deinit();
        if (lost) try w.lostAct();
        for (10..21) |t| {
            const name = try entry(500, "x");
            try w.rep(100, .{ .name = .{ .op = .create, .file = .{ .dev = root_dev, .ino = 3000 + t, .gen = 1 }, .tid = @intCast(t), .entry = name } });
            _ = try w.commitAt(@intCast(t), 20 * t * second, &.{.{ .op = .create, .file = .{ .dev = root_dev, .ino = 3000 + t, .gen = 1 }, .mode = 0o644, .entry = name }});
        }
        try restoreTo(&w, try checkpointNow(&w, 20, 22), 20);
        const web = ip4(1, 1, 1, 1);
        try w.expect(try w.conn(.{ .proto = .udp, .flow = .{ .sport = 4000, .dst = web, .dport = 53 }, .boundary_n = 1 }), if (lost) gap_said else hidden_said);
        try w.expect(try w.conn(.{ .proto = .tcp, .flow = .{ .dst = web, .dport = 443 }, .isn = 5, .boundary_n = 2 }), hidden_said);
        const f = try w.commitAt(22, 5 * second, &.{ wfact(notes, 5000), unowned(8001) });
        for (0..2) |k| try w.expect(f + k, hidden_said);
    }
}

test "after a restore, a write accounts for no change of the transaction before it that another could have made" {
    for ([_]bool{ false, true }) |of_b| {
        errdefer std.debug.print("B wrote it before the checkpoint {any}\n", .{of_b});
        var w = try W.init();
        defer w.deinit();
        _ = try w.commit(20, &.{});
        // The time B's write sets joins the transaction under way; A writes the file in the next.
        if (of_b) try w.rep(200, write(notes, 22));
        try restoreTo(&w, try checkpointNow(&w, 20, 22), 20);
        try w.rep(100, write(notes, 23));
        try w.expect(try w.commit(22, &.{inodeChange(notes, .{ .mtime = true }, 9000)}), if (of_b) gap_said else .{ .matched = run_a });
        try w.expect(try w.commit(23, &.{inodeChange(notes, .{ .mtime = true }, 9000)}), .{ .matched = run_a });
    }
}

test "after a restore, only what was reported in the minutes before its checkpoint is in doubt" {
    // Long before the checkpoint, B wrote one file; just before it, A wrote another, or a report was lost, or
    // the checkpoint gave its place to later ones.
    const Before = enum { quiet, lost, forgotten };
    for (std.enums.values(Before)) |before| {
        errdefer std.debug.print("{t}\n", .{before});
        var w = try W.init();
        defer w.deinit();
        const long: FileKey = .{ .dev = root_dev, .ino = 2920, .gen = 1 };
        const never_named: FileKey = .{ .dev = root_dev, .ino = 2921, .gen = 1 };
        const tcp: types.Connection = .{ .proto = .tcp, .flow = .{ .dst = ip4(1, 1, 1, 1), .dport = 443 }, .isn = 5, .boundary_n = 3 };
        const udp: types.Connection = .{ .proto = .udp, .flow = .{ .sport = 4000, .dst = ip4(1, 1, 1, 1), .dport = 53 }, .boundary_n = 4 };
        try w.rep(200, write(long, 10));
        for (10..21) |t| _ = try w.commitAt(@intCast(t), 20 * (t - 9) * second, if (t == 10) &.{wfact(long, 7000)} else &.{});
        try w.rep(100, write(notes, 21));
        if (before == .lost) try w.lostAct();
        const moment = try checkpointNow(&w, 20, 22);
        if (before == .forgotten) for (0..types.limits.moments) |_| {
            try w.rep(100, .exit);
            _ = try checkpointNow(&w, 20, 22);
        };
        try restoreTo(&w, moment, 20);
        const hidden = if (before == .quiet) hidden_said else gap_said;
        const under_way = try w.commitAt(22, 5 * second, &.{
            .{ .op = .create, .file = never_named, .mode = 0o644, .entry = try entry(500, "n") },
            inodeChange(notes, .{ .mtime = true }, 9000),
        });
        try w.expect(under_way, hidden);
        try w.expect(under_way + 1, gap_said);
        // Data of each, with no report; then the same by A.
        const landed = try w.commitAt(23, 10 * second, &.{ wfact(notes, 5000), wfact(long, 7000), unowned(8001) });
        try w.expect(landed, gap_said);
        for (1..3) |k| try w.expect(landed + k, hidden);
        try w.expect(try w.conn(tcp), hidden);
        try w.expect(try w.conn(udp), hidden);
        try w.rep(100, write(long, 24));
        try w.expect(try w.commitAt(24, 15 * second, &.{wfact(long, 7000)}), if (before == .quiet) .{ .matched = run_a } else gap_said);
    }
}

test "a checkpoint keeps what was reported of a transaction under way, however late the commits before it come" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2930, .gen = 1 };
    const early = try checkpointNow(&w, 1, 1);
    try w.rep(100, .{ .setattr = .{ .file = key, .tid = 24, .mode = 0o600 } });
    try w.rep(100, .{ .tcp_syn = .{ .flow = .{ .dst = ip4(1, 1, 1, 1), .dport = 443 }, .isn = 9 } });
    // The commits before its transaction come after it, each with its own time: four minutes of them.
    for (2..24) |t| _ = try w.commitAt(@intCast(t), 12 * t * second, &.{});
    const save = try checkpointNow(&w, 23, 24);
    // A restore to another checkpoint in between, and one there.
    try restoreTo(&w, early, 23);
    try w.rep(200, write(notes, 2));
    _ = try checkpointNow(&w, 1, 2);
    try restoreTo(&w, save, 1);
    const f = try w.commitAt(24, 1 * second, &.{ inodeChange(key, .{ .mode = true }, 10), inodeChange(notes, .{ .mtime = true }, 9000) });
    try w.expect(f, gap_said);
    try w.expect(try w.conn(.{ .proto = .tcp, .flow = .{ .dst = ip4(1, 1, 1, 1), .dport = 443 }, .isn = 9, .boundary_n = 1 }), gap_said);
    // What was reported on the branch it left is of none of it.
    try w.expect(f + 1, hidden_said);
}

test "after a restore, a sync brings data written before its checkpoint past its minute, once" {
    for ([_]bool{ false, true }) |taken| {
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        try w.rep(100, write(notes, 20));
        _ = try w.commitAt(20, 100 * second, &.{inodeChange(notes, .{ .mtime = true }, 9000)});
        try restoreTo(&w, try checkpointNow(&w, 20, 22), 20);
        _ = try w.commitAt(22, 1 * second, &.{});
        _ = try w.commitAt(40, 100 * second, &.{});
        if (taken) try w.take(&tally);
        try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 41, .head = w.n } });
        try w.expect(try w.commitAt(41, 105 * second, &.{wfact(notes, 5000)}), gap_said);
        if (taken) try w.take(&tally);
        try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 43, .head = w.n } });
        try w.expect(try w.commitAt(43, 110 * second, &.{wfact(notes, 5000)}), hidden_said);
    }
}

test "after a restore, a report in a transaction under way at its checkpoint is no lie for what was made before" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2905, .gen = 1 };
    const b = try entry(600, "b");
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 19, .entry = try entry(500, "a") } });
    _ = try w.commit(19, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = try entry(500, "a") }});
    // B links the file just before the checkpoint; A links it just after the restore, in the same transaction.
    try w.rep(200, .{ .name = .{ .op = .link, .file = key, .tid = 21, .entry = b } });
    try restoreTo(&w, try checkpointNow(&w, 20, 22), 19);
    try w.rep(100, .{ .name = .{ .op = .link, .file = key, .tid = 21, .entry = try entry(500, "c") } });
    const said = w.m.nextReport() - 1;
    const f = try w.commit(21, &.{ .{ .op = .link, .file = key, .mode = 0o644, .entry = b }, .{ .op = .link, .file = key, .mode = 0o644, .entry = try entry(500, "c") } });
    for (0..2) |k| try w.expect(f + k, gap_said);
    try testing.expectEqual(ReportOpinion{ .none = .kernel_gap }, w.m.ofReport(said).?);
}

test "a commit a crash gives back late, with its own time, dates no checkpoint" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.lostAct();
    try w.m.commitTimed(c, 22, 154 * second, w.n, 0, &.{});
    try w.m.commitTimed(c, 14, 98 * second, w.n, 0, &.{});
    try w.m.delivered(c, 22);
    // Nothing is under way at the checkpoint: it is of the time of transaction 22.
    try w.m.checkpoint(.{ .count = c, .kernel = w.n, .kernel_at_line = w.n, .commit = 22, .boundary = 0 });
    try w.expect(try w.commitAt(30, 210 * second, &.{wfact(notes, 5000)}), gap_said);
    try w.expect(try w.commitAt(31, 217 * second, &.{wfact(notes, 5000)}), hidden_said);
}

test "what lands after a checkpoint is a gap when its report was lost before it, never a hidden act" {
    // The report of a write, of a raw write or of a UDP socket's first send; and what shows it.
    for ([_]bool{ false, true }) |taken| for ([_]bool{ false, true }) |lost| {
        errdefer std.debug.print("taken {any}, a report lost {any}\n", .{ taken, lost });
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const want: FactOpinion = if (lost) gap_said else hidden_said;
        const udp: types.Connection = .{ .proto = .udp, .flow = .{ .sport = 4000, .dst = ip4(1, 1, 1, 1), .dport = 53 }, .boundary_n = 1 };
        _ = try w.commitAt(10, 10 * second, &.{});
        // A checkpoint more than a minute before the facts: what was lost before it is of none of them,
        // but for the socket.
        if (lost) try w.lostAct();
        _ = try checkpointNow(&w, 10, 12);
        _ = try w.commitAt(12, 20 * second, &.{});
        const quiet = try w.commitAt(21, 105 * second, &.{ wfact(notes, 5000), unowned(8001) });
        for (0..2) |k| try w.expect(quiet + k, hidden_said);
        try w.expect(try w.conn(udp), want);
        if (taken) try w.take(&tally);

        if (lost) try w.lostAct();
        _ = try checkpointNow(&w, 21, 23);
        const landed = try w.commitAt(24, 110 * second, &.{
            inodeChange(notes, .{}, 9000), blocksFact(notes, 9000, 6200, 3), wfact(.{ .dev = root_dev, .ino = 2903, .gen = 1 }, 8000), unowned(8001),
        });
        for (0..4) |k| try w.expect(landed + k, want);
        // What a transaction begun since the checkpoint shows was done since; so was a mode set beside data
        // that lands, and a cut.
        const since = try w.commitAt(25, 115 * second, &.{
            .{ .op = .create, .file = .{ .dev = root_dev, .ino = 2904, .gen = 1 }, .mode = 0o644, .entry = try entry(500, "h") },
            inodeChange(notes, .{ .mode = true }, 9000),
            inodeChange(notes, .{ .size = true }, 0),
        });
        for (0..3) |k| try w.expect(since + k, hidden_said);
        // A report from after the checkpoint is its run's, whatever was lost before.
        try w.rep(100, write(notes, 26));
        try w.expect(try w.commitAt(26, 120 * second, &.{wfact(notes, 5000)}), .{ .matched = run_a });
        if (taken) try w.take(&tally);
        const late = try w.commitAt(40, 185 * second, &.{ wfact(notes, 5000), unowned(8001) });
        for (0..2) |k| try w.expect(late + k, hidden_said);
        // A socket's port can come again for good.
        var again = udp;
        again.boundary_n = 2;
        try w.expect(try w.conn(again), want);
    };
}

test "one count across a restore frames the innocent run (planted)" {
    var w = try World(.one_count_across_restore).init();
    defer w.deinit();
    const moment: types.Moment = .{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 4, .boundary = 0 };
    try w.m.checkpoint(moment);
    // B's hidden write; its fact is delivered but not yet decided when the restore comes.
    try w.m.commit(w.m.count(), 6, w.n + 1, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(w.m.count(), 6);
    _ = try w.m.restore(moment, w.n, 6);
    w.n = moment.kernel;
    try w.rep(100, write(notes, 6));
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_a });
}

/// The trial's counterexample (9 states): the moment at kernel number 0; A writes a file (its
/// report fills the ring) and opens a connection (its report lost: a gap at 1); the line is
/// written at 2; the connection's fact lands after the line.
fn momentCase(comptime planted: match.Planted) !FactOpinion {
    var w = try World(planted).init();
    defer w.deinit();
    const at_moment = w.n;
    const key: FileKey = .{ .dev = root_dev, .ino = 4000, .gen = 1 };
    try w.rep(100, write(key, 1));
    try w.lostAct();
    try w.m.checkpoint(.{ .count = w.m.count(), .kernel = at_moment, .kernel_at_line = w.n, .commit = 0, .boundary = 0 });
    const file = try w.commit(1, &.{wfact(key, 7000)});
    if (planted == .none) try w.expect(file, .{ .unattributed = .gap });
    const c = try w.conn(.{ .proto = .tcp, .flow = .{ .dst = ip4(1, 1, 1, 1), .dport = 80 }, .isn = 5, .boundary_n = 1 });
    return w.m.ofFact(c) orelse error.TestUnexpectedResult;
}

test "a fact's gap window starts at the checkpoint's moment, never at its line" {
    try testing.expect((try momentCase(.none)).eql(.{ .unattributed = .gap }));
    // From the line, the gap is outside the window and the honest connection looks hidden.
    try testing.expect((try momentCase(.window_at_line)).eql(.{ .unattributed = .no_report }));
}

test "a gap reaches only the facts whose window holds it" {
    var w = try W.init();
    defer w.deinit();
    try w.lostAct();
    try w.m.checkpoint(.{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 5, .boundary = 0 });
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
}

test "a fact stays not matched yet until the ring is drained past its mark, then gets one opinion" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    // A's write is still in the ring: numbered, not drained.
    const n = w.n;
    w.n += 1;
    try w.m.commit(c, 10, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    try testing.expect(w.m.ofFact(0) == null);
    try w.m.report(.{ .count = c, .n = n, .pser = 100, .body = write(notes, 10) });
    try w.m.drained(c, w.n);
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_a });
}

test "an opinion before the ring drained calls an honest write hidden (planted)" {
    var w = try World(.opinion_before_drain).init();
    defer w.deinit();
    const c = w.m.count();
    w.n += 1;
    try w.m.commit(c, 10, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    try w.expect(0, .{ .unattributed = .no_report });
}

test "a hidden act in a gap's window is never smeared onto a run (planted)" {
    var w = try World(.smear_onto_latest_run).init();
    defer w.deinit();
    try w.lostAct();
    try w.rep(100, .{ .exit = {} });
    const f = try w.commit(9, &.{wfact(notes, 5000)});
    try w.expect(f, .{ .matched = run_a });
    var v = try W.init();
    defer v.deinit();
    try v.lostAct();
    try v.rep(100, .{ .exit = {} });
    const g = try v.commit(9, &.{wfact(notes, 5000)});
    try v.expect(g, .{ .unattributed = .gap });
}

test "names: a file created and removed in one transaction gets no opinion; a lie is a mismatch" {
    var w = try W.init();
    defer w.deinit();
    const tmp: FileKey = .{ .dev = root_dev, .ino = 5000, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = tmp, .tid = 12, .entry = try entry(500, "t") } });
    const first_cancel = w.m.nextReport() - 1;
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = tmp, .tid = 12, .entry = try entry(500, "t") } });
    const lie: FileKey = .{ .dev = root_dev, .ino = 5001, .gen = 1 };
    try w.rep(200, .{ .name = .{ .op = .create, .file = lie, .tid = 12, .entry = try entry(600, "never") } });
    const lie_report = w.m.nextReport() - 1;
    _ = try w.commit(12, &.{});
    try testing.expectEqual(types.ReportOpinion{ .none = .cancelled_out }, w.m.ofReport(first_cancel).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.ofReport(lie_report).?);
}

test "names: a rename and a chmod the disk shows are matched and account for the facts" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .name = .{ .op = .rename, .file = notes, .tid = 14, .entry = try entry(500, "n2"), .old = try entry(500, "notes.txt") } });
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 14, .mode = 0o600 } });
    const f = try w.commit(14, &.{
        .{ .op = .rename, .file = notes, .entry = try entry(500, "n2"), .old = try entry(500, "notes.txt") },
        .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600, .size = 8192 },
    });
    try w.expect(f, .{ .matched = run_a });
    try w.expect(f + 1, .{ .matched = run_a });
    try testing.expectEqual(types.ReportOpinion.matched, w.m.ofReport(w.m.nextReport() - 1).?);
}

test "a sync that returned with no content change makes it and its writes mismatches" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, write(notes, 20));
    const wr = w.m.nextReport() - 1;
    try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 21, .head = w.n } });
    const sy = w.m.nextReport() - 1;
    _ = try w.commit(20, &.{});
    _ = try w.commit(21, &.{});
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.ofReport(sy).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.ofReport(wr).?);
}

test "tmpfs and other filesystems the disk source does not read get no opinion" {
    var w = try W.init();
    defer w.deinit();
    const shm: FileKey = .{ .dev = 0x16, .ino = 3, .gen = 0 };
    try w.rep(100, write(shm, 1));
    _ = try w.m.decide();
    try testing.expectEqual(types.ReportOpinion{ .none = .not_read_from_outside }, w.m.ofReport(w.m.nextReport() - 1).?);
}

test "an egress report the boundary never saw is a mismatch once the boundary passed the next mark" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(0, .{ .egress = .{ .proto = .tcp, .flow = .{ .dst = ip4(9, 9, 9, 9), .dport = 443 }, .isn = 1234 } });
    const e = w.m.nextReport() - 1;
    try w.m.mark(.{ .count = c, .drained = w.n, .boundary = 0 });
    try w.m.mark(.{ .count = c, .drained = w.n, .boundary = 1 });
    _ = try w.conn(.{ .proto = .tcp, .flow = .{ .dst = ip4(1, 1, 1, 1), .dport = 80 }, .isn = 9, .boundary_n = 1 });
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.ofReport(e).?);
}

/// `many` connections made in the open, each with its socket's report, the opinions taken; then
/// one with no report. `packet` is what is said of one the device reports and the boundary never saw.
fn hiddenAfter(many: u32, packet: ?ReportOpinion) !FactOpinion {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    const flow: types.Flow = .{ .dst = ip4(203, 0, 113, 9), .dport = 443 };
    for (0..many) |i| {
        const isn: u32 = @intCast(i + 1);
        try w.rep(100, .{ .tcp_syn = .{ .flow = flow, .isn = isn } });
        _ = try w.conn(.{ .proto = .tcp, .flow = flow, .isn = isn, .boundary_n = isn });
        if (i % 64 == 0) try w.take(&tally);
    }
    try w.take(&tally);
    try w.rep(0, .{ .egress = .{ .proto = .tcp, .flow = .{ .dst = ip4(9, 9, 9, 9), .dport = 443 }, .isn = 0x7000_1234 } });
    const left = w.m.nextReport() - 1;
    try w.m.mark(.{ .count = 0, .drained = w.n, .boundary = many });
    try w.m.mark(.{ .count = 0, .drained = w.n, .boundary = many + 1 });
    const hidden = try w.conn(.{ .proto = .tcp, .flow = flow, .isn = 0x7000_0001, .boundary_n = many + 1 });
    try testing.expectEqual(packet, w.m.ofReport(left));
    return w.m.ofFact(hidden).?;
}

/// What is said of a hidden connection after others in the open and the writes of another run.
fn hiddenBeside(connections: u32, writes: u32, checkpoint: bool) !FactOpinion {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    const flow: types.Flow = .{ .dst = ip4(203, 0, 113, 9), .dport = 443 };
    for (0..connections) |i| {
        const isn: u32 = @intCast(i + 1);
        try w.rep(100, .{ .tcp_syn = .{ .flow = flow, .isn = isn } });
        _ = try w.conn(.{ .proto = .tcp, .flow = flow, .isn = isn, .boundary_n = isn });
        if (i % 64 == 0) try w.take(&tally);
    }
    try w.take(&tally);
    _ = try w.commitAt(19, 1 * second, &.{});
    for (0..writes) |i| try w.rep(200, write(.{ .dev = root_dev, .ino = 300_000 + i, .gen = 1 }, 20));
    _ = try w.commitAt(20, 2 * second, &.{});
    try w.take(&tally);
    if (checkpoint) try w.m.checkpoint(.{ .count = 0, .kernel = w.n, .kernel_at_line = w.n, .commit = 22, .boundary = connections });
    const hidden = try w.conn(.{ .proto = .tcp, .flow = flow, .isn = 0x7000_0001, .boundary_n = connections + 1 });
    return w.m.ofFact(hidden).?;
}

test "a hidden connection is one whatever was let go for room, once each socket's line came" {
    const hidden: FactOpinion = .{ .unattributed = .no_report };
    try testing.expectEqual(hidden, try hiddenBeside(100, 1000, false));
    try testing.expectEqual(hidden, try hiddenBeside(100, 100_000, false));
    try testing.expectEqual(hidden, try hiddenBeside(100, 100_000, true));
    try testing.expectEqual(hidden, try hiddenBeside(99_000, 0, false));
}

test "a socket's report let go before its connection's line is a gap up to the next checkpoint" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    const flow: types.Flow = .{ .dst = ip4(203, 0, 113, 9), .dport = 443 };
    _ = try w.commitAt(19, 1 * second, &.{});
    // Its packet waits in the computer while another run writes.
    try w.rep(100, .{ .tcp_syn = .{ .flow = flow, .isn = 5 } });
    for (0..100_000) |i| try w.rep(200, write(.{ .dev = root_dev, .ino = 300_000 + i, .gen = 1 }, 20));
    _ = try w.commitAt(20, 2 * second, &.{});
    try w.take(&tally);
    // Let go with its opinion, once that was taken.
    try w.take(&tally);
    const late = try w.conn(.{ .proto = .tcp, .flow = flow, .isn = 5, .boundary_n = 1 });
    try w.expect(late, .{ .unattributed = .gap });
    // One of the other protocol cannot be it.
    const udp = try w.conn(.{ .proto = .udp, .flow = .{ .dst = flow.dst, .dport = 53, .sport = 4000 }, .boundary_n = 2 });
    try w.expect(udp, .{ .unattributed = .no_report });
    try w.m.checkpoint(.{ .count = 0, .kernel = w.n, .kernel_at_line = w.n, .commit = 22, .boundary = 2 });
    const hidden = try w.conn(.{ .proto = .tcp, .flow = flow, .isn = 6, .boundary_n = 3 });
    try w.expect(hidden, .{ .unattributed = .no_report });
}

/// What the next line of a UDP socket says after a checkpoint, its report from its first send let go for
/// want of room, or refused.
fn udpPastCheckpoint(refused: bool) !FactOpinion {
    var w = try WorldSized(.none, .{ .reports = 64 }).init();
    defer w.deinit();
    var tally: Tally = .{};
    const flow: types.Flow = .{ .dst = ip4(203, 0, 113, 9), .dport = 123, .sport = 4000 };
    var ino: u64 = 300_000;
    if (refused) {
        while (w.m.report_len < 64) : (ino += 1) try w.rep(200, write(.{ .dev = root_dev, .ino = ino, .gen = 1 }, 20));
        const send: Body = .{ .udp_send = .{ .flow = flow } };
        try testing.expectError(error.TooMany, w.m.report(.{ .count = 0, .n = w.n, .pser = 100, .body = send }));
        try w.lostAct();
    } else {
        try w.rep(100, .{ .udp_send = .{ .flow = flow } });
        const first = try w.conn(.{ .proto = .udp, .flow = flow, .boundary_n = 1 });
        try w.expect(first, .{ .matched = run_a });
        try w.take(&tally);
        for (0..50) |_| {
            try w.rep(200, write(.{ .dev = root_dev, .ino = ino, .gen = 1 }, 20));
            ino += 1;
        }
    }
    _ = try w.commitAt(20, 2 * second, &.{});
    try w.take(&tally);
    try w.take(&tally);
    try w.m.checkpoint(.{ .count = 0, .kernel = w.n, .kernel_at_line = w.n, .commit = 22, .boundary = 1 });
    return w.m.ofFact(try w.conn(.{ .proto = .udp, .flow = flow, .boundary_n = 2 })).?;
}

test "a UDP socket whose report there was no room for is a gap past every checkpoint, never hidden" {
    for ([_]bool{ false, true }) |refused| try testing.expectEqual(FactOpinion{ .unattributed = .gap }, try udpPastCheckpoint(refused));
}

test "a freeing seen before the making of its file, given back after a crash, says what the making does" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    const key: FileKey = .{ .dev = root_dev, .ino = 2801, .gen = 1 };
    // A makes a file with no name, and B says it wrote it too: the making is of neither alone.
    try w.rep(100, .{ .name = .{ .op = .tmpfile, .file = key, .tid = 21, .entry = try entry(500, "") } });
    try w.rep(200, write(key, 21));
    const freed = w.m.nextFact();
    try w.m.commit(c, 24, w.n, 50, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })});
    _ = try w.m.decide();
    try w.m.commit(c, 21, w.n, 51, &.{.{ .op = .create, .file = key, .mode = 0o600, .metadata = true }});
    try w.m.delivered(c, 24);
    _ = try w.m.decide();
    try w.expect(freed + 1, .{ .unattributed = .several_runs });
    try w.expect(freed, .{ .unattributed = .several_runs });
}

/// What is said of a file made with no name, or of a name removed, and of its inode freed three commits
/// later, past a checkpoint; a report was lost before that of the first. `freed_first`: the freeing is
/// given before it, as after a crash.
fn freedPastCheckpoint(op: types.NameOp, freed_first: bool) ![2]FactOpinion {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    const key: FileKey = .{ .dev = root_dev, .ino = 2801, .gen = 1 };
    const name = try entry(500, "x");
    try w.lostAct();
    try w.rep(100, .{ .name = .{ .op = op, .file = key, .tid = 21, .entry = name } });
    const mark = w.n;
    try w.rep(100, write(notes, 22));
    try w.m.checkpoint(.{ .count = c, .kernel = w.n, .kernel_at_line = w.n, .commit = 22, .boundary = 0 });
    const gone: FileFact = if (op == .tmpfile) .{ .op = .create, .file = key, .mode = 0o600, .metadata = true } else .{ .op = .unlink, .file = key, .entry = name };
    const freed = inodeBeside(key, .{ .size = true }, 0, .{ .freed = true, .time = true });
    if (freed_first) {
        try w.m.commit(c, 24, w.n, 50, &.{freed});
        _ = try w.m.decide();
        try w.m.commit(c, 21, mark, 51, &.{gone});
    } else {
        try w.m.commit(c, 21, mark, 51, &.{gone});
        try w.m.commit(c, 24, w.n, 50, &.{freed});
    }
    try w.m.delivered(c, 24);
    _ = try w.m.decide();
    const given = [2]FactOpinion{ w.m.ofFact(0).?, w.m.ofFact(1).? };
    return if (freed_first) .{ given[1], given[0] } else given;
}

test "an inode freed past a checkpoint is what its making or its last removal is, whichever came first" {
    for ([_]types.NameOp{ .tmpfile, .unlink }) |op| for ([_]bool{ false, true }) |freed_first| {
        try testing.expectEqual([2]FactOpinion{ .{ .unattributed = .gap }, .{ .unattributed = .gap } }, try freedPastCheckpoint(op, freed_first));
    };
}

test "a making decided after its freeing says the same, whatever there was no room for between the two" {
    var w = try WorldSized(.none, .{ .facts = 8, .skips = 2 }).init();
    defer w.deinit();
    const c = w.m.count();
    const key: FileKey = .{ .dev = root_dev, .ino = 2801, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .tmpfile, .file = key, .tid = 21, .entry = try entry(500, "") } });
    // The freeing is given first, then a fact of a commit that waits for others, then the making.
    try w.m.commit(c, 24, w.n, 50, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })});
    try w.m.commit(c, 26, w.n, 51, &.{wfact(notes, 5000)});
    try w.m.commit(c, 21, w.n, 52, &.{.{ .op = .create, .file = key, .mode = 0o600, .metadata = true }});
    try w.m.delivered(c, 24);
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_a });
    // More facts than there is room for.
    try w.m.commit(c, 27, w.n, 53, &@as([5]FileFact, @splat(wfact(notes, 5001))));
    try testing.expect(!w.m.hadRoom(c));
    try w.m.delivered(c, 27);
    _ = try w.m.decide();
    try w.expect(2, .{ .matched = run_a });
}

/// The inode's slot of a file made and removed within one transaction: free before it and after it.
fn slotOf(file: FileKey) FileFact {
    return inodeBeside(file, .{ .mode = true, .mtime = true }, 0, .{ .freed = true, .unused = true, .time = true });
}

test "a temporary file made and removed within one transaction is its maker's, and a hidden one is seen" {
    const dir: FileKey = .{ .dev = root_dev, .ino = 500, .gen = 3 };
    const dir_change = inodeChange(dir, .{ .mtime = true }, 4096);
    // A here-document's file or a compiler's: made, written, opened again, removed and closed.
    for ([_]bool{ false, true }) |forgotten| {
        var w = try W.init();
        defer w.deinit();
        if (forgotten) w.m.forgetBlocks(500, 19);
        const key: FileKey = .{ .dev = root_dev, .ino = 2800, .gen = 1 };
        const name = try entry(500, "sh-thd.1");
        try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = name } });
        const made = w.m.nextReport() - 1;
        try w.rep(100, write(key, 20));
        try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 20, .entry = name } });
        const f = try w.commit(20, &.{ slotOf(key), dir_change });
        try w.expect(f, .{ .matched = run_a });
        if (!forgotten) try w.expect(f + 1, .{ .matched = run_a });
        try testing.expectEqual(ReportOpinion{ .none = .cancelled_out }, w.m.ofReport(made).?);
    }
    // The same with no report, alone and beside B's own file in the same directory.
    var w = try W.init();
    defer w.deinit();
    const alone = try w.commit(20, &.{ slotOf(.{ .dev = root_dev, .ino = 2700, .gen = 9 }), dir_change });
    for (0..2) |k| try w.expect(alone + k, .{ .unattributed = .no_report });
    const key: FileKey = .{ .dev = root_dev, .ino = 2701, .gen = 1 };
    const name = try entry(500, "a");
    try w.rep(200, .{ .name = .{ .op = .create, .file = key, .tid = 22, .entry = name } });
    const beside = try w.commit(22, &.{ .{ .op = .create, .file = key, .mode = 0o644, .entry = name }, dir_change, slotOf(.{ .dev = root_dev, .ino = 2703, .gen = 5 }) });
    try w.expect(beside + 1, .{ .matched = run_b });
    try w.expect(beside + 2, .{ .unattributed = .no_report });
    // Made by A in the open, and removed with no report: what is said of it is not that A removed it.
    const third: FileKey = .{ .dev = root_dev, .ino = 2704, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = third, .tid = 23, .entry = try entry(500, "b") } });
    try w.expect(try w.commit(23, &.{slotOf(third)}), .{ .unattributed = .no_report });
    // Made by A and removed by B: of neither alone.
    const shared: FileKey = .{ .dev = root_dev, .ino = 2705, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = shared, .tid = 24, .entry = try entry(500, "c") } });
    try w.rep(200, .{ .name = .{ .op = .unlink, .file = shared, .tid = 24, .entry = try entry(500, "c") } });
    try w.expect(try w.commit(24, &.{slotOf(shared)}), .{ .unattributed = .several_runs });
    // A lost report could be the one that is missing.
    try w.lostOne(.act);
    try w.expect(try w.commit(25, &.{slotOf(.{ .dev = root_dev, .ino = 2706, .gen = 1 })}), .{ .unattributed = .gap });
}

test "a file made with no report is a hidden act, whoever writes or removes it in its transaction" {
    // B makes files with no report in a tree A removes, moves over or cleans; each is gone with its inode
    // at the commit, or held open.
    for ([_]types.NameOp{ .unlink, .rename_over }) |op| for ([_]bool{ false, true }) |held| {
        var w = try W.init();
        defer w.deinit();
        const key: FileKey = .{ .dev = root_dev, .ino = 2710, .gen = 4 };
        try w.rep(100, .{ .name = .{ .op = op, .file = key, .tid = 20, .entry = try entry(500, "x") } });
        const removal = w.m.nextReport() - 1;
        const f = try w.commit(20, &.{if (held) .{ .op = .create, .file = key, .mode = 0o600 } else slotOf(key)});
        try w.expect(f, .{ .unattributed = .no_report });
        // Of an inode free before and after, the disk cannot say that A's removal is so.
        if (!held) try testing.expectEqual(ReportOpinion{ .none = .nothing_to_compare }, w.m.ofReport(removal).?);
    };
    // One A writes in the open: its data is A's, its making is not.
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2711, .gen = 4 };
    try w.rep(100, write(key, 20));
    const f = try w.commit(20, &.{ .{ .op = .create, .file = key, .mode = 0o600, .entry = try entry(500, "y") }, blocksFact(key, 9000, 6200, 3) });
    try w.expect(f, .{ .unattributed = .no_report });
    try w.expect(f + 1, .{ .matched = run_a });
}

test "what a program says of the names of a file made in hiding in its transaction is no lie" {
    const key: FileKey = .{ .dev = root_dev, .ino = 2712, .gen = 4 };
    const x = try entry(500, "x");
    const y = try entry(500, "y");
    const nothing: ReportOpinion = .{ .none = .nothing_to_compare };
    // B makes the file with no report, and holds it open or not. A removes its name, moves it or links it;
    // `hides`: B gives it one more name with no report.
    const Does = enum { removes, moves, links, sets };
    for (std.enums.values(Does)) |does| for ([_]bool{ false, true }) |hides| {
        errdefer std.debug.print("{t}, one more name in hiding {any}\n", .{ does, hides });
        var w = try W.init();
        defer w.deinit();
        try w.rep(100, switch (does) {
            .removes => .{ .name = .{ .op = .unlink, .file = key, .tid = 20, .entry = x } },
            .moves => .{ .name = .{ .op = .rename, .file = key, .tid = 20, .entry = y, .old = x } },
            .links => .{ .name = .{ .op = .link, .file = key, .tid = 20, .entry = y } },
            .sets => .{ .setattr = .{ .file = key, .tid = 20, .mode = 0o600 } },
        });
        const said = w.m.nextReport() - 1;
        const first: ?types.Entry = switch (does) {
            .removes => null,
            .moves => y,
            .links, .sets => x,
        };
        const made: FileFact = .{ .op = .create, .file = key, .mode = 0o600, .entry = first };
        const linked: FileFact = .{ .op = .link, .file = key, .mode = 0o600, .entry = y };
        const hidden: FileFact = .{ .op = .link, .file = key, .mode = 0o600, .entry = try entry(600, "z") };
        var facts: [3]FileFact = undefined;
        facts[0] = made;
        var n: usize = 1;
        for ([_]FileFact{ linked, hidden }, [_]bool{ does == .links, hides }) |fact, shown| if (shown) {
            facts[n] = fact;
            n += 1;
        };
        const f = try w.commit(20, facts[0..n]);
        try testing.expectEqual(nothing, w.m.ofReport(said).?);
        // The making is no other act's, and the name in hiding is not A's.
        try w.expect(f, .{ .unattributed = .no_report });
        if (does == .links) try w.expect(f + 1, .{ .matched = run_a });
        if (hides) try w.expect(f + n - 1, .{ .unattributed = .no_report });
    };
    // Of a file whose making is said, a name the disk does not show is one.
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = x } });
    try w.rep(100, .{ .name = .{ .op = .link, .file = key, .tid = 20, .entry = y } });
    const lie = w.m.nextReport() - 1;
    _ = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o600, .entry = x }});
    try testing.expectEqual(ReportOpinion.mismatch, w.m.ofReport(lie).?);
    // And so is a mode it does not have, whoever made it.
    const other: FileKey = .{ .dev = root_dev, .ino = 2713, .gen = 4 };
    try w.rep(100, .{ .setattr = .{ .file = other, .tid = 21, .mode = 0o600 } });
    const mode = w.m.nextReport() - 1;
    _ = try w.commit(21, &.{.{ .op = .create, .file = other, .mode = 0o644, .entry = x }});
    try testing.expectEqual(ReportOpinion.mismatch, w.m.ofReport(mode).?);
}

test "a file that never had a name at a commit is its maker's from its making to its freeing" {
    // `mkstemp` then `unlink`, and `O_TMPFILE`; written, or not; held open over the commit. And the same
    // with no report.
    const How = enum { removed, unnamed, hidden };
    for (std.enums.values(How)) |how| for ([_]bool{ false, true }) |written| for ([_]bool{ false, true }) |taken| for ([_]bool{ false, true }) |forgotten| {
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        if (forgotten) w.m.forgetBlocks(500, 19);
        const key: FileKey = .{ .dev = root_dev, .ino = 2801, .gen = 1 };
        const name = try entry(500, "tmpf2");
        switch (how) {
            .removed => {
                try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 21, .entry = name } });
                try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 21, .entry = name } });
            },
            .unnamed => try w.rep(100, .{ .name = .{ .op = .tmpfile, .file = key, .tid = 21, .entry = try entry(500, "") } }),
            .hidden => {},
        }
        if (written and how != .hidden) try w.rep(100, write(key, 21));
        const want: FactOpinion = if (how == .hidden) .{ .unattributed = .no_report } else .{ .matched = run_a };
        errdefer std.debug.print("{t}, written {any}, taken {any}, forgotten {any}\n", .{ how, written, taken, forgotten });
        // Made with no report where some names are not seen, it has one there.
        const links: u16 = @intFromBool(how == .hidden and forgotten);
        try w.expect(try w.commit(21, &.{.{ .op = .create, .file = key, .mode = 0o600, .links = links, .metadata = true }}), want);
        if (taken) try w.take(&tally);
        var grown = inodeChange(key, .{ .size = true }, 9000);
        grown.links = links;
        if (written) try w.expect(try w.commit(23, &.{ grown, blocksFact(key, 9000, 6000, 3) }), want);
        if (taken) try w.take(&tally);
        // Closed: freed over two transactions.
        const freed: FactOpinion = if (how == .hidden and forgotten) .{ .unattributed = .gap } else want;
        try w.expect(try w.commit(24, &.{inodeBeside(key, .{ .size = true }, 0, .{ .freed = true })}), freed);
        if (taken) try w.take(&tally);
        try w.expect(try w.commit(25, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })}), freed);
    };
}

/// A file of A's with a name in directory 500 and one of B's in 700, A's removed by A in commit 23.
fn twoNames(w: *W, tally: *Tally, forgotten: ?types.Tid) !FileKey {
    const key: FileKey = .{ .dev = root_dev, .ino = 2400, .gen = 1 };
    const a = try entry(500, "a");
    const b = try entry(700, "b");
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = a } });
    _ = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = a }});
    try w.rep(200, .{ .name = .{ .op = .link, .file = key, .tid = 21, .entry = b } });
    _ = try w.commit(21, &.{.{ .op = .link, .file = key, .mode = 0o644, .entry = b }});
    try w.take(tally);
    if (forgotten) |t| w.m.forgetBlocks(700, t);
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 23, .entry = a } });
    try w.expect(try w.commit(23, &.{.{ .op = .unlink, .file = key, .entry = a }}), .{ .matched = run_a });
    return key;
}

test "an inode freed with a name left is not its last remover's, and is a gap where the name could have gone unseen" {
    for ([_]bool{ false, true }) |taken| for ([_]?types.Tid{ null, 22 }) |forgotten| {
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const key = try twoNames(&w, &tally, forgotten);
        if (taken) try w.take(&tally);
        // The directory changed since: what was removed from it before that was never said.
        if (forgotten != null) _ = try w.commit(24, &.{inodeChange(.{ .dev = root_dev, .ino = 700, .gen = 1 }, .{ .mtime = true }, 4096)});
        if (taken) try w.take(&tally);
        const freed = try w.commit(25, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })});
        try w.expect(freed, .{ .unattributed = if (forgotten == null) .no_report else .gap });
    };
}

test "a name made with no report where the disk source does not see leaves the count not known" {
    // A link into directory 700, which only the inode shows; or a change that is no link. Alone; in the
    // commit where data A wrote before lands, and then the inode's change is the data's; or in the
    // transaction where A sets the mode, and its report is of that change. `said`: the disk source says
    // how many names the inode has.
    const Beside = enum { nothing, landing, mode };
    for (std.enums.values(Beside)) |beside| for ([_]bool{ false, true }) |linked| for ([_]bool{ false, true }) |said| for ([_]bool{ false, true }) |taken| for ([_]bool{ false, true }) |forgotten| {
        // With no number said, a change A's report is of is taken for that alone.
        if (beside == .mode and linked and !said) continue;
        errdefer std.debug.print("beside {t}, linked {any}, said {any}, taken {any}, forgotten {any}\n", .{ beside, linked, said, taken, forgotten });
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const key: FileKey = .{ .dev = root_dev, .ino = 2400, .gen = 1 };
        const a = try entry(500, "a");
        try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = a } });
        if (beside == .landing) try w.rep(100, write(key, 20));
        _ = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = a, .links = if (said) 1 else null }});
        if (forgotten) w.m.forgetBlocks(700, 20);
        if (beside == .mode) try w.rep(100, .{ .setattr = .{ .file = key, .tid = 21, .mode = 0o600 } });
        var changed = inodeChange(key, .{ .size = beside == .landing, .mode = beside == .mode }, 9000);
        changed.mode = 0o600;
        if (said) changed.links = if (linked) 2 else 1;
        const change = try w.commit(21, if (beside == .landing) &.{ changed, blocksFact(key, 9000, 6200, 3) } else &.{changed});
        try w.expect(change, if (beside == .nothing) .{ .unattributed = .no_report } else .{ .matched = run_a });
        if (taken) try w.take(&tally);
        try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 22, .entry = a } });
        var left = inodeChange(key, .{}, 10);
        if (said) left.links = if (linked) 1 else 0;
        try w.expect(try w.commit(22, &.{ .{ .op = .unlink, .file = key, .entry = a }, left }), .{ .matched = run_a });
        if (taken) try w.take(&tally);
        // The link removed with no report, the inode is freed: A did not free it.
        var freed = inodeBeside(key, truncated, 0, .{ .freed = true, .time = true });
        if (said) freed.links = 0;
        const unknown = forgotten and (linked or !said) and !(beside == .mode and !said);
        try w.expect(try w.commit(24, &.{freed}), if (unknown) .{ .unattributed = .gap } else .{ .matched = run_a });
    };
}

test "a file from before anything was seen, freed after its name was removed, may have had another unseen" {
    const freed = inodeBeside(notes, .{ .size = true }, 0, .{ .freed = true });
    const name = try entry(500, "old");
    for ([_]bool{ false, true }) |taken| for ([_]bool{ false, true }) |forgotten| for ([_]bool{ false, true }) |at_once| {
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        if (forgotten) w.m.forgetBlocks(700, 19);
        try w.rep(100, .{ .name = .{ .op = .unlink, .file = notes, .tid = 20, .entry = name } });
        const gone: FileFact = .{ .op = .unlink, .file = notes, .entry = name };
        const f = try w.commit(20, if (at_once) &.{ gone, freed } else &.{ gone, inodeChange(notes, .{}, 10) });
        for (0..2) |k| try w.expect(f + k, .{ .matched = run_a });
        if (taken) try w.take(&tally);
        // Over two transactions more.
        for ([_]types.Tid{ 23, 24 }) |tid| {
            try w.expect(try w.commit(tid, &.{freed}), if (forgotten and !at_once) .{ .unattributed = .gap } else .{ .matched = run_a });
            if (taken) try w.take(&tally);
        }
    };
}

test "an inode freed once its names in every directory were removed is its last remover's" {
    for ([_]bool{ false, true }) |taken| {
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const key = try twoNames(&w, &tally, null);
        if (taken) try w.take(&tally);
        const b = try entry(700, "b");
        try w.rep(200, .{ .name = .{ .op = .unlink, .file = key, .tid = 24, .entry = b } });
        try w.expect(try w.commit(24, &.{.{ .op = .unlink, .file = key, .entry = b }}), .{ .matched = run_b });
        if (taken) try w.take(&tally);
        // One forgotten once no name of the file was in it any more.
        w.m.forgetBlocks(700, 25);
        try w.expect(try w.commit(26, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })}), .{ .matched = run_b });
    }
}

test "mail delivered by a link into a directory the disk source forgot: its data is a gap, never a hidden act" {
    for ([_]bool{ false, true }) |taken| for ([_]bool{ false, true }) |forgotten| {
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const key: FileKey = .{ .dev = root_dev, .ino = 3100, .gen = 1 };
        const tmp = try entry(500, "tmp.1");
        const new = try entry(700, "new.1");
        try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = tmp } });
        try w.rep(100, write(key, 20));
        _ = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o600, .entry = tmp }});
        if (forgotten) w.m.forgetBlocks(700, 20);
        try w.rep(100, .{ .name = .{ .op = .link, .file = key, .tid = 21, .entry = new } });
        try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 21, .entry = tmp } });
        const link: FileFact = .{ .op = .link, .file = key, .mode = 0o600, .entry = new };
        const rest = [_]FileFact{ .{ .op = .unlink, .file = key, .entry = tmp }, inodeChange(key, .{}, 0) };
        _ = try w.commit(21, if (forgotten) &rest else &.{ link, rest[0], rest[1] });
        if (taken) try w.take(&tally);
        const size = try w.commit(24, &.{ inodeChange(key, .{ .size = true }, 9000), blocksFact(key, 9000, 6200, 3) });
        const want: FactOpinion = if (forgotten) .{ .unattributed = .gap } else .{ .matched = run_a };
        try w.expect(size, want);
        try w.expect(size + 1, want);
        // What is written after it is its writer's again.
        try w.rep(200, write(key, 26));
        if (taken) try w.take(&tally);
        const after = try w.commit(26, &.{ inodeChange(key, .{ .size = true }, 9500), blocksFact(key, 9500, 6300, 3) });
        try w.expect(after, .{ .matched = run_b });
        try w.expect(after + 1, .{ .matched = run_b });
    };
}

fn blocksFact(file: FileKey, size: u64, start: u64, len: u64) FileFact {
    var f: FileFact = .{ .op = .change, .file = file, .what = .{ .blocks = true }, .mode = 0o644, .size = size };
    f.ranges[0] = .{ .start = start, .len = len };
    f.range_count = @intFromBool(len > 0);
    return f;
}

test "a hidden connection is one however many came before it" {
    try testing.expectEqual(FactOpinion{ .unattributed = .no_report }, try hiddenAfter(10, .mismatch));
    // One was let go by then, and the packet could be of it.
    try testing.expectEqual(FactOpinion{ .unattributed = .no_report }, try hiddenAfter(types.limits.facts / 16 + 1, null));
}

test "a write report never stays open: its count closing gives it its last opinion" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 30));
    const wr = w.m.nextReport() - 1;
    _ = try w.m.decide();
    try testing.expect(w.m.ofReport(wr) == null);
    try w.m.finish();
    try testing.expectEqual(types.ReportOpinion{ .none = .count_closed }, w.m.ofReport(wr).?);
}

// --- the review's cases ----------------------------------------------------------------------

test "65 reports of one fact: the 65th, of another run, still makes it several runs" {
    var w = try W.init();
    defer w.deinit();
    for (0..64) |_| try w.rep(100, write(notes, 10));
    try w.rep(200, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .unattributed = .several_runs });
}

test "a file removed and one made with its inode in one transaction are two files, each with its reports" {
    var w = try W.init();
    defer w.deinit();
    const dir: FileKey = .{ .dev = root_dev, .ino = 500, .gen = 3 };
    const a = try entry(500, "a");
    // `rm a; touch b`, then `rm a; touch a`: npm, git and editors.
    for ([_]types.Entry{ try entry(500, "b"), a }, 20..) |b, t| {
        const tid: types.Tid = @intCast(t);
        const old: FileKey = .{ .dev = root_dev, .ino = 1000 + t, .gen = 7 };
        const new: FileKey = .{ .dev = root_dev, .ino = 1000 + t, .gen = 8 };
        const first = w.m.nextReport();
        try w.rep(100, .{ .name = .{ .op = .unlink, .file = old, .tid = tid, .entry = a } });
        try w.rep(100, .{ .name = .{ .op = .create, .file = new, .tid = tid, .entry = b } });
        try w.rep(100, write(new, tid));
        const f = try w.commit(tid, &.{
            .{ .op = .unlink, .file = old, .entry = a },
            .{ .op = .create, .file = new, .mode = 0o644, .entry = b, .metadata = true },
            blocksFact(new, 9, 6000, 1),
            inodeChange(dir, .{ .mtime = true }, 4096),
        });
        for (0..4) |k| try w.expect(f + k, .{ .matched = run_a });
        for (first..first + 3) |j| try testing.expectEqual(ReportOpinion.matched, w.m.ofReport(j).?);
    }
}

test "a restore puts nothing in doubt of a file the disk source knew before it" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    // The blocks of one file are forgotten, then A writes another, just before the restore.
    w.m.forgetBlocks(4000, 19);
    try w.rep(100, write(notes, 20));
    const f = w.m.nextFact();
    try w.m.commit(c, 20, w.n, 60, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 20);
    const to: types.Moment = .{ .count = c, .kernel = 4, .kernel_at_line = 4, .commit = 10, .boundary = 0 };
    _ = try w.m.restore(to, w.n, 20);
    _ = try w.m.decide();
    try w.expect(f, .{ .matched = run_a });
}

test "names in a directory the disk source forgot put no name in doubt that it sees" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2600, .gen = 1 };
    const tmp = try entry(700, "tmp");
    w.m.forgetBlocks(700, 0);
    // Run B makes and removes a name there; another appears in a directory that is seen.
    try w.rep(200, .{ .name = .{ .op = .link, .file = key, .tid = 20, .entry = tmp } });
    try w.rep(200, .{ .name = .{ .op = .unlink, .file = key, .tid = 20, .entry = tmp } });
    const hidden = try w.commit(20, &.{.{ .op = .link, .file = key, .mode = 0o644, .entry = try entry(800, "z") }});
    try w.expect(hidden, .{ .unattributed = .no_report });
    // Run B's name there is not seen; run A's in the other directory is, and is no lie.
    try w.rep(200, .{ .name = .{ .op = .link, .file = key, .tid = 21, .entry = tmp } });
    try w.rep(100, .{ .name = .{ .op = .link, .file = key, .tid = 21, .entry = try entry(800, "y") } });
    const at = w.m.nextReport();
    const open = try w.commit(21, &.{.{ .op = .link, .file = key, .mode = 0o644, .entry = try entry(800, "y") }});
    try w.expect(open, .{ .matched = run_a });
    try testing.expectEqual(ReportOpinion{ .none = .disk_gap }, w.m.ofReport(at - 2).?);
    try testing.expectEqual(ReportOpinion.matched, w.m.ofReport(at - 1).?);
    // A file no report speaks of.
    const quiet: FileKey = .{ .dev = root_dev, .ino = 2601, .gen = 1 };
    try w.expect(try w.commit(22, &.{.{ .op = .link, .file = quiet, .mode = 0o644, .entry = try entry(800, "x") }}), .{ .unattributed = .no_report });
}

test "a file the disk source forgot and read again is in doubt no longer" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    w.m.forgetBlocks(notes.ino, 19);
    // A write that could have landed unseen meanwhile is in doubt.
    try w.rep(100, write(notes, 20));
    var lands: FileFact = .{ .op = .change, .file = notes, .what = .{ .blocks = true }, .mode = 0o644, .size = 9000 };
    lands.ranges[0] = .{ .start = 5000, .len = 3 };
    lands.range_count = 1;
    const back = try w.commit(20, &.{ inodeChange(notes, .{ .size = true, .mtime = true }, 9000), lands });
    try w.expect(back + 1, .{ .unattributed = .gap });
    try w.take(&tally);
    for (21..60) |t| _ = try w.commit(@intCast(t), &.{});
    try w.take(&tally);
    try w.rep(100, write(notes, 60));
    const honest = try w.commit(60, &.{ inodeChange(notes, .{ .mtime = true }, 9000), wfact(notes, 5000) });
    try w.expect(honest + 1, .{ .matched = run_a });
    try w.take(&tally);
    for (61..125) |t| _ = try w.commit(@intCast(t), &.{});
    try w.expect(try w.commit(125, &.{wfact(notes, 5001)}), .{ .unattributed = .no_report });
    // A block of no file is no longer one of a file forgotten.
    var loose: FileFact = .{ .op = .unowned };
    loose.ranges[0] = .{ .start = 7000, .len = 1 };
    loose.range_count = 1;
    try w.expect(try w.commit(126, &.{loose}), .{ .unattributed = .no_report });
}

test "data that lands in a file whose blocks the disk source does not know is a gap, never a hidden act" {
    for ([_]bool{ true, false }) |reported| {
        var w = try W.init();
        defer w.deinit();
        if (reported) try w.rep(100, write(notes, 20));
        if (reported) try w.expect(try w.commit(20, &.{inodeChange(notes, .{ .mtime = true }, 9000)}), .{ .matched = run_a });
        // It lands in the next commit, in a hole: all that is seen of it is that the inode counts more blocks.
        w.m.forgetBlocks(notes.ino, 21);
        const counted = try w.commit(21, &.{inodeChange(notes, .{}, 9000)});
        try w.expect(counted, .{ .unattributed = if (reported) .gap else .no_report });
    }
}

test "what lands late in a file whose blocks the disk source does not know is a gap, never a hidden act" {
    const When = enum { some_landed_before, before_a_checkpoint, brought_by_a_sync };
    for (std.enums.values(When)) |when| for ([_]bool{ false, true }) |let_go| {
        errdefer std.debug.print("{t}, facts let go {any}\n", .{ when, let_go });
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        try w.rep(100, write(notes, 20));
        // A hole of the file is filled: the inode counts more blocks, and nothing else of it changes.
        const counted = inodeChange(notes, .{}, 81920);
        const changed = inodeChange(notes, .{ .mtime = true }, 81920);
        const at = switch (when) {
            .some_landed_before => at: {
                const part = try w.commitAt(20, 60 * second, &.{ changed, blocksFact(notes, 40960, 5000, 10) });
                for (0..2) |k| try w.expect(part + k, .{ .matched = run_a });
                if (let_go) try w.take(&tally);
                w.m.forgetBlocks(notes.ino, 21);
                break :at try w.commitAt(21, 65 * second, &.{counted});
            },
            .before_a_checkpoint => at: {
                w.m.forgetBlocks(notes.ino, 20);
                _ = try w.commitAt(20, 100 * second, &.{changed});
                const moment = try checkpointNow(&w, 20, 22);
                if (let_go) try w.take(&tally);
                try restoreTo(&w, moment, 20);
                w.m.forgetBlocks(notes.ino, 24);
                break :at try w.commitAt(24, 20 * second, &.{counted});
            },
            .brought_by_a_sync => at: {
                w.m.forgetBlocks(notes.ino, 20);
                _ = try w.commitAt(20, 200 * second, &.{changed});
                for (21..40) |t| {
                    _ = try w.commitAt(@intCast(t), @as(u64, t) * 10 * second, &.{});
                    if (let_go) try w.take(&tally);
                }
                try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 40, .head = w.n } });
                w.m.forgetBlocks(notes.ino, 40);
                break :at try w.commitAt(40, 400 * second, &.{counted});
            },
        };
        try w.expect(at, .{ .unattributed = .gap });
    };
}

test "with no commit times, a write's account ends past its commits: a first landing 65 commits later is no report" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c75 = try w.commit(10 + match.write_commits + 1, &.{wfact(notes, 5000)});
    try w.expect(c75, .{ .unattributed = .no_report });
}

const second: u64 = std.time.ns_per_s;

test "a write's account is bounded by time: 20 fsync commits in 5 s still leave A's writeback A's" {
    var w = try W.init();
    defer w.deinit();
    const other: FileKey = .{ .dev = root_dev, .ino = 3000, .gen = 1 };
    try w.rep(100, write(notes, 10));
    _ = try w.commitAt(10, 100 * second, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644 }});
    var t: types.Tid = 11;
    while (t <= 30) : (t += 1) {
        try w.rep(200, write(other, t));
        _ = try w.commitAt(t, 100 * second + (t - 10) * second / 4, &.{wfact(other, 7000 + t)});
    }
    const c31 = try w.commitAt(31, 105 * second, &.{wfact(notes, 5000)});
    try w.expect(c31, .{ .matched = run_a });
}

test "a write's account is bounded by time: a first landing 90 s later is no report" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    _ = try w.commitAt(10, 100 * second, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644 }});
    const c12 = try w.commitAt(12, 190 * second, &.{wfact(notes, 5000)});
    try w.expect(c12, .{ .unattributed = .no_report });
}

test "a create's account of its data's landing is bounded: B's hidden write 35 commits later is not A's" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2100, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 5, .entry = try entry(500, "touched") } });
    const c5 = try w.commit(5, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = try entry(500, "touched") }});
    const c40 = try w.commit(40, &.{.{ .op = .change, .file = key, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 4096 }});
    try w.expect(c5, .{ .matched = run_a });
    try w.expect(c40, .{ .unattributed = .no_report });
}

test "a truncate ends a write's open account: B's later hidden write is not A's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    try w.rep(200, .{ .setattr = .{ .file = notes, .tid = 11, .size = 0 } });
    _ = try w.commit(10, &.{.{ .op = .change, .file = notes, .what = .{ .size = true, .mtime = true }, .mode = 0o644, .size = 9000 }});
    const c11 = try w.commit(11, &.{.{ .op = .change, .file = notes, .what = .{ .size = true }, .mode = 0o644, .size = 0 }});
    const c13 = try w.commit(13, &.{wfact(notes, 5000)});
    try w.expect(c11, .{ .matched = run_b });
    try w.expect(c13, .{ .unattributed = .no_report });
}

test "a write after a cut in one transaction keeps its account: its data lands a commit later" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    const none: FileFact = .{ .op = .change, .file = notes, .what = .{ .blocks = true }, .mode = 0o644 };
    var lands: FileFact = .{ .op = .change, .file = notes, .what = .{ .blocks = true }, .mode = 0o644, .size = 3 };
    lands.ranges[0] = .{ .start = 5000, .len = 1 };
    lands.range_count = 1;
    for ([_]bool{ false, true }, 0..) |let_go, i| {
        const tid: types.Tid = @intCast(20 + 10 * i);
        // Run B's write came before run A's `echo hi > notes`: the cut ended it.
        try w.rep(200, write(notes, tid));
        try w.rep(100, .{ .setattr = .{ .file = notes, .tid = tid, .size = 0 } });
        try w.rep(100, write(notes, tid));
        const cut = try w.commit(tid, &.{ inodeChange(notes, .{ .size = true, .mtime = true }, 0), none });
        for (0..2) |k| try w.expect(cut + k, .{ .matched = run_a });
        if (let_go) try w.take(&tally);
        const f = try w.commit(tid + 1, &.{ inodeChange(notes, .{ .size = true }, 3), lands });
        for (0..2) |k| try w.expect(f + k, .{ .matched = run_a });
    }
}

test "a write after a cut keeps its account also where other data landed in the commit before" {
    var w = try W.init();
    defer w.deinit();
    // B's data lands, which ends the account of every write before it.
    try w.rep(200, write(notes, 20));
    try w.expect(try w.commit(20, &.{ inodeChange(notes, .{ .size = true, .mtime = true }, 7), blocksFact(notes, 7, 6000, 1) }), .{ .matched = run_b });
    // B writes again, then A cuts the file and writes it: `echo hi > notes`.
    try w.rep(200, write(notes, 21));
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 21, .size = 0 } });
    try w.rep(100, write(notes, 21));
    const cut = try w.commit(21, &.{inodeChange(notes, .{ .size = true, .mtime = true }, 0)});
    try w.expect(cut, .{ .matched = run_a });
    const lands = try w.commit(22, &.{ inodeChange(notes, .{ .size = true }, 3), blocksFact(notes, 3, 6001, 1) });
    for (0..2) |k| try w.expect(lands + k, .{ .matched = run_a });
}

test "a file's creation with no name shown and one with a name in one commit each have their own answer" {
    // Where the disk source forgot a directory, a file made with no name shown can be the one a report
    // names there; one made with a name it shows cannot.
    for ([_]bool{ false, true }) |named_first| {
        var w = try W.init();
        defer w.deinit();
        w.m.forgetBlocks(700, 19);
        const key: FileKey = .{ .dev = root_dev, .ino = 3300, .gen = 1 };
        try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = try entry(700, "unseen") } });
        const nameless: FileFact = .{ .op = .create, .file = key, .mode = 0o600 };
        const named: FileFact = .{ .op = .create, .file = key, .mode = 0o600, .entry = try entry(500, "seen") };
        const f = try w.commit(20, if (named_first) &.{ named, nameless } else &.{ nameless, named });
        try w.expect(f + @intFromBool(named_first), .{ .unattributed = .gap });
        try w.expect(f + @intFromBool(!named_first), .{ .unattributed = .no_report });
    }
}

test "a raw write is spent on the first commit after it: A's later writeback of the block is A's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, raw(5000));
    const c20 = try w.commit(20, &.{wfact(notes, 5000)});
    try w.rep(100, write(notes, 56));
    const c60 = try w.commit(60, &.{wfact(notes, 5000)});
    try w.expect(c20, .{ .matched = run_b });
    try w.expect(c60, .{ .matched = run_a });
}

test "a raw write after A's writeback is B's, and A's commit stays A's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, raw(5000));
    const c50 = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c50, .{ .matched = run_b });
}

test "a ptrace touch the lifecycle ring lost before a checkpoint makes A's later facts a gap" {
    var w = try W.init();
    defer w.deinit();
    try w.lostLifecycle();
    try w.m.checkpoint(.{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 5, .boundary = 0 });
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .unattributed = .gap });
}

test "a rename accounts for the name it moved, not for data landing in its commit" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .name = .{ .op = .rename, .file = notes, .tid = 14, .entry = try entry(500, "notes.txt.1"), .old = try entry(500, "notes.txt") } });
    const c14 = try w.commit(14, &.{
        .{ .op = .rename, .file = notes, .entry = try entry(500, "notes.txt.1"), .old = try entry(500, "notes.txt") },
        wfact(notes, 5000),
    });
    try w.expect(c14, .{ .matched = run_a });
    try w.expect(c14 + 1, .{ .unattributed = .no_report });
}

test "a chmod accounts for the change of mode, not for data landing in its commit" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 14, .mode = 0o600 } });
    const c14 = try w.commit(14, &.{
        .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600, .size = 8192 },
        wfact(notes, 5000),
    });
    try w.expect(c14, .{ .matched = run_a });
    try w.expect(c14 + 1, .{ .unattributed = .no_report });
}

test "a hard link accounts for its name, never for the file's data" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .name = .{ .op = .link, .file = notes, .tid = 14, .entry = try entry(600, "mine") } });
    const c14 = try w.commit(14, &.{.{ .op = .link, .file = notes, .entry = try entry(600, "mine") }});
    const c15 = try w.commit(15, &.{.{ .op = .change, .file = notes, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 16384 }});
    try w.expect(c14, .{ .matched = run_a });
    try w.expect(c15, .{ .unattributed = .no_report });
}

test "a sync is held against the writes it settles alone, not an earlier matched one" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 2));
    const early = w.m.nextReport() - 1;
    _ = try w.commit(2, &.{wfact(notes, 5000)});
    try testing.expectEqual(types.ReportOpinion.matched, w.m.ofReport(early).?);
    try w.rep(200, write(notes, 9));
    const late = w.m.nextReport() - 1;
    try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 10, .head = w.n } });
    const sy = w.m.nextReport() - 1;
    _ = try w.commit(9, &.{});
    _ = try w.commit(10, &.{});
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.ofReport(sy).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.ofReport(late).?);
}

test "a write report is not matched before the fact it accounts for is decided" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(100, write(notes, 10));
    const a_write = w.m.nextReport() - 1;
    // B's raw write of the block is numbered, still in the ring.
    const raw_n = w.n;
    w.n += 1;
    try w.m.commit(c, 10, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    try testing.expect(w.m.ofReport(a_write) == null);
    try w.m.report(.{ .count = c, .n = raw_n, .pser = 200, .body = raw(5000) });
    try w.m.drained(c, w.n);
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_b });
    try w.m.finish();
    try testing.expectEqual(types.ReportOpinion{ .none = .count_closed }, w.m.ofReport(a_write).?);
}

test "a gap between a report from before the moment and its fact's mark reaches the fact" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    try w.lostAct();
    try w.m.checkpoint(.{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 10, .boundary = 0 });
    const c12 = try w.commit(12, &.{wfact(notes, 5000)});
    try w.expect(c12, .{ .unattributed = .gap });
}

test "a raw write to a metadata block is a gap, not a hidden act" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, raw(300));
    var f: FileFact = .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o777, .size = 8192, .metadata = true };
    f.ranges[0] = .{ .start = 300, .len = 1 };
    f.range_count = 1;
    const c20 = try w.commit(20, &.{f});
    try w.expect(c20, .{ .unattributed = .gap });
}

/// A process with no fork record writes; a lifecycle report numbered after its fact's mark is
/// lost. The fact's opinion is the same whether it is decided before or after the loss is known.
fn futureGap(decide_first: bool) !FactOpinion {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(300, write(notes, 10));
    try w.m.commit(c, 10, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 10);
    if (decide_first) _ = try w.m.decide();
    try w.lostLifecycle();
    _ = try w.m.decide();
    return w.m.ofFact(0) orelse error.TestUnexpectedResult;
}

test "a gap numbered after a report never changes what the report's process is" {
    const early = try futureGap(true);
    const late = try futureGap(false);
    try testing.expect(early.eql(late));
    try testing.expect(early.eql(.{ .unattributed = .no_run }));
}

test "a session longer than every table: each fact and each report still gets its opinion" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    // Each file is one step of a build: a process starts, makes it, writes it, syncs it and
    // ends; its data lands three commits later. Files, processes, reports and commits all come
    // to more than their tables hold.
    const steps = limits_most() + 3000;
    var tid: types.Tid = 1;
    var i: u32 = 0;
    var writes: [3]?FileKey = @splat(null);
    while (i < steps) : (i += 1) {
        const p: types.Serial = 1000 + i;
        const key: FileKey = .{ .dev = root_dev, .ino = 10_000 + i, .gen = 1 };
        var buf: [16]u8 = undefined;
        const name = try entry(500, try std.fmt.bufPrint(&buf, "f{d}", .{i}));
        try w.rep(100, .{ .fork = .{ .child = p } });
        try w.rep(p, .{ .exec = .{ .argv = try .of("/usr/bin/cc\x00-c\x00") } });
        try w.rep(p, .{ .name = .{ .op = .create, .file = key, .tid = tid, .entry = name } });
        try w.rep(p, write(key, tid));
        try w.rep(p, .{ .exit = {} });
        const made: FileFact = .{ .op = .create, .file = key, .mode = 0o644, .entry = name };
        const lands = writes[tid % 3];
        writes[tid % 3] = key;
        if (lands) |k| _ = try w.commit(tid, &.{ made, wfact(k, 9000 + i) }) else _ = try w.commit(tid, &.{made});
        try w.take(&tally);
        tid += 1;
        // What is kept does not grow with the session.
        try testing.expect(w.m.report_live < 40 and w.m.fact_len < 10);
    }
    try testing.expectEqual(2 * steps - 3, tally.facts);
    try testing.expectEqual(tally.facts, tally.of_a);
    // The launches' four reports, then five a step, of which the name and the write are matched:
    // the file's creation shows its content too.
    try testing.expectEqual(4 + 5 * steps, tally.reports);
    try testing.expectEqual(2 * steps, tally.reports_matched);
}

/// A number of steps that fills the largest of the tables of one a step.
fn limits_most() u32 {
    return @max(types.limits.reports / 5, types.limits.processes, types.limits.files, types.limits.commits);
}

test "reports that stay open for good fill the table: room is made, and no honest fact is called hidden" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    // Run A writes files whose data never lands, more than the table holds, and all the while
    // one whose data does, a commit later.
    const each = 400;
    const commits = 2 * types.limits.reports / each;
    var late: ?FileKey = null;
    for (1..commits + 1) |t| {
        const tid: types.Tid = @intCast(t);
        for (0..each) |i| try w.rep(100, write(.{ .dev = root_dev, .ino = 1 << 32 | (t * each + i), .gen = 1 }, tid));
        const key: FileKey = .{ .dev = root_dev, .ino = t, .gen = 1 };
        try w.rep(100, write(key, tid));
        if (late) |k| _ = try w.commit(tid, &.{wfact(k, 5000)}) else _ = try w.commit(tid, &.{});
        late = key;
        try w.take(&tally);
        try testing.expect(w.m.report_live <= types.limits.reports / 4 * 3 + 2 * each);
    }
    // Those written more than 64 commits before could match no fact any more: they went first,
    // and nothing of what is still to come was lost with them.
    try testing.expectEqual(@as(u32, @intCast(commits - 1)), tally.facts);
    try testing.expectEqual(tally.facts, tally.of_a);
}

test "room is made with writes whose minute is over, never with one whose data can still land" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    // B's writes never land, and fill the table. A writes one file, and its data lands 30 s and
    // 300 commits later: more than any count of commits would allow.
    const each = types.limits.reports / 1500;
    const key: FileKey = .{ .dev = root_dev, .ino = 7, .gen = 1 };
    var most: u32 = 0;
    for (1..1501) |t| {
        const tid: types.Tid = @intCast(t);
        for (0..each) |i| try w.rep(200, write(.{ .dev = root_dev, .ino = 1 << 32 | (t * each + i), .gen = 1 }, tid));
        if (t == 1120) try w.rep(100, write(key, tid));
        const lands: []const FileFact = if (t == 1420) &.{wfact(key, 5000)} else &.{};
        _ = try w.commitAt(tid, @as(u64, t) * second / 10, lands);
        most = @max(most, w.m.report_live);
        try w.take(&tally);
    }
    try testing.expectEqual(@as(u32, 1), tally.facts);
    try testing.expectEqual(@as(u32, 1), tally.of_a);
    // Room was made while its data was still to land.
    try testing.expect(most > types.limits.reports / 4 * 3 and w.m.report_live < most);
}

test "a write's reach ends at the first of its file's syncs after it, however many there are" {
    var w = try W.init();
    defer w.deinit();
    // Two writes, one before 40 syncs and one between the last two, which made commits 21 to 60.
    try w.rep(100, write(notes, 20));
    for (0..40) |i| {
        if (i == 39) try w.rep(200, write(notes, 59));
        try w.rep(100, .{ .sync = .{ .file = notes, .next_tid = @intCast(21 + i), .head = w.n } });
    }
    for (20..60) |t| _ = try w.commit(@intCast(t), &.{});
    // A's was on the disk by 21: what lands in 60 is B's alone.
    const f = try w.commit(60, &.{wfact(notes, 5000)});
    try w.expect(f, .{ .matched = run_b });
}

test "matched writes whose data is never seen to land leave room, and one a sync brings late is a gap" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    // Each write is matched by its inode's time; its data lands in blocks of no known file.
    const each = types.limits.reports / 200;
    const facts = try testing.allocator.alloc(FileFact, each);
    defer testing.allocator.free(facts);
    for (1..301) |t| {
        const tid: types.Tid = @intCast(t);
        for (facts, 0..) |*f, i| {
            const key: FileKey = .{ .dev = root_dev, .ino = t * each + i, .gen = 1 };
            try w.rep(100, write(key, tid));
            f.* = .{ .op = .change, .file = key, .what = .{ .mtime = true }, .mode = 0o644, .size = 9 };
        }
        _ = try w.commitAt(tid, @as(u64, t) * second, facts);
        try w.take(&tally);
        try testing.expect(w.m.report_live <= types.limits.reports / 4 * 3);
    }
    try testing.expectEqual(@as(u32, 300 * each), tally.of_a);
    // Files 10 and 299 are synced now: 10's data was written minutes ago, and what is known of it
    // is that it was; 299's within the minute.
    const old: FileKey = .{ .dev = root_dev, .ino = 10 * each, .gen = 1 };
    const new: FileKey = .{ .dev = root_dev, .ino = 299 * each, .gen = 1 };
    for ([_]FileKey{ old, new }) |key| try w.rep(200, .{ .sync = .{ .file = key, .next_tid = 301, .head = w.n } });
    const f = try w.commitAt(301, 301 * second, &.{ wfact(old, 5000), wfact(new, 5001) });
    try w.expect(f, .{ .unattributed = .gap });
    try w.expect(f + 1, .{ .matched = run_a });
}

test "a sync brings a write's data past its minute: it is still its writer's" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    try w.rep(100, write(notes, 20));
    _ = try w.commitAt(20, 20 * second, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644, .size = 9 }});
    try w.take(&tally);
    for (21..40) |t| {
        _ = try w.commitAt(@intCast(t), @as(u64, t) * 10 * second, &.{});
        try w.take(&tally);
    }
    try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 40, .head = w.n } });
    const f = try w.commitAt(40, 400 * second, &.{wfact(notes, 5000)});
    try w.expect(f, .{ .matched = run_a });
}

test "more open reports than the table holds: the oldest go, and what they could have said is a gap" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    const old: FileKey = .{ .dev = root_dev, .ino = 5, .gen = 1 };
    try w.rep(200, write(old, 1));
    // One transaction holds more writes than there is room for.
    var refused: u32 = 0;
    for (0..types.limits.reports + 1000) |i| {
        w.m.report(.{ .count = 0, .n = w.n, .pser = 100, .body = write(.{ .dev = root_dev, .ino = 100 + i, .gen = 1 }, 1) }) catch |err| switch (err) {
            error.TooMany => {
                refused += 1;
                try w.m.lost(0, .act, w.n, 1);
            },
            else => return err,
        };
        w.n += 1;
        if (i % 8192 == 0) try w.take(&tally);
    }
    try w.m.drained(0, w.n);
    // B's write was the oldest: its data landing is a gap, not A's and not a hidden act.
    const f = try w.commit(1, &.{wfact(old, 5000)});
    try w.expect(f, .{ .unattributed = .gap });
    try testing.expectEqual(@as(u32, 0), refused);
    try w.take(&tally);
    try testing.expectEqual(@as(u32, 1), tally.gaps);
}

/// What the disk source says of a file's inode or of a directory's when a name or an attribute
/// changes: the inode's own change, with nothing of the act that made it.
fn inodeChange(file: FileKey, what: types.What, size: u64) FileFact {
    var f: FileFact = .{ .op = .change, .file = file, .what = what, .mode = 0o644, .size = size, .metadata = true };
    f.ranges[0] = .{ .start = 900, .len = 1 };
    f.range_count = 1;
    return f;
}

const truncated: types.What = .{ .size = true, .mtime = true };

/// The same, with what the disk source tells the matcher beside the line.
fn inodeBeside(file: FileKey, what: types.What, size: u64, beside: types.Beside) FileFact {
    var f = inodeChange(file, what, size);
    f.beside = beside;
    return f;
}

/// A block of the filesystem's own (a bitmap, a group descriptor) in a commit.
fn ownBlock(block: u64) FileFact {
    var f: FileFact = .{ .op = .unowned, .metadata = true };
    f.ranges[0] = .{ .start = block, .len = 1 };
    f.range_count = 1;
    return f;
}

test "making, linking, renaming and removing a file accounts for what each leaves on its inode and its directories" {
    var w = try W.init();
    defer w.deinit();
    const dir: FileKey = .{ .dev = root_dev, .ino = 500, .gen = 3 };
    const other: FileKey = .{ .dev = root_dev, .ino = 600, .gen = 3 };
    const key: FileKey = .{ .dev = root_dev, .ino = 2200, .gen = 1 };
    const a = try entry(500, "a");
    const b = try entry(600, "b");
    const c = try entry(600, "c");
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = a } });
    const made = try w.commit(20, &.{
        .{ .op = .create, .file = key, .mode = 0o644, .entry = a },
        inodeChange(dir, .{ .mtime = true }, 4096),
        ownBlock(3),
    });
    try w.expect(made, .{ .matched = run_a });
    try w.expect(made + 1, .{ .matched = run_a });
    // A bitmap's block names no file: no report could be held against it.
    try w.expect(made + 2, .{ .unattributed = .no_key });
    try w.rep(100, .{ .name = .{ .op = .link, .file = key, .tid = 21, .entry = b } });
    const linked = try w.commit(21, &.{ .{ .op = .link, .file = key, .mode = 0o644, .entry = b }, inodeChange(key, .{}, 0), inodeChange(other, .{ .mtime = true, .size = true }, 8192) });
    for (0..3) |i| try w.expect(linked + i, .{ .matched = run_a });
    // A rename changes both directories.
    try w.rep(100, .{ .name = .{ .op = .rename, .file = key, .tid = 22, .entry = c, .old = a } });
    const moved = try w.commit(22, &.{ .{ .op = .link, .file = key, .mode = 0o644, .entry = c }, .{ .op = .unlink, .file = key, .entry = a }, inodeChange(key, .{}, 0), inodeChange(dir, .{ .mtime = true }, 4096), inodeChange(other, .{ .mtime = true }, 8192) });
    for (0..5) |i| try w.expect(moved + i, .{ .matched = run_a });
    // Its last names removed, its inode is freed.
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 23, .entry = b } });
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 23, .entry = c } });
    const gone = try w.commit(23, &.{ .{ .op = .unlink, .file = key, .entry = b }, .{ .op = .unlink, .file = key, .entry = c }, inodeBeside(key, truncated, 0, .{ .freed = true, .time = true }), inodeChange(other, .{ .mtime = true }, 8192) });
    for (0..4) |i| try w.expect(gone + i, .{ .matched = run_a });
}

test "an attribute report accounts for what it says was set, and a read for nothing" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 20, .also = .{ .owner = true } } });
    try w.expect(try w.commit(20, &.{inodeBeside(notes, .{}, 10, .{ .owner = true })}), .{ .matched = run_a });
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 21, .also = .{ .time = true } } });
    try w.expect(try w.commit(21, &.{inodeChange(notes, .{ .mtime = true }, 10)}), .{ .matched = run_a });
    // A mode set to what it was moves the inode's change time alone.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 22, .mode = 0o644 } });
    try w.expect(try w.commit(22, &.{inodeChange(notes, .{}, 10)}), .{ .matched = run_a });
    // A size set frees blocks, and moves the time.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 23, .size = 0 } });
    const cut = try w.commit(23, &.{ inodeChange(notes, truncated, 0), .{ .op = .change, .file = notes, .what = .{ .blocks = true }, .mode = 0o644 } });
    try w.expect(cut, .{ .matched = run_a });
    try w.expect(cut + 1, .{ .matched = run_a });
    // With no report, a time that changed is the sign of a hidden act. A file only read is not.
    try w.expect(try w.commit(24, &.{inodeChange(notes, .{ .mtime = true }, 10)}), .{ .unattributed = .no_report });
    try w.expect(try w.commit(25, &.{inodeBeside(notes, .{}, 10, .{ .accessed = true })}), .{ .unattributed = .no_key });
    // A report of the mode does not say who moved the time.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 26, .mode = 0o600 } });
    try w.expect(try w.commit(26, &.{.{ .op = .change, .file = notes, .what = .{ .mode = true, .mtime = true }, .mode = 0o600, .metadata = true }}), .{ .unattributed = .no_report });
}

test "a hidden change of an owner, an extended attribute or a flag has no report, whatever stands beside it" {
    var w = try W.init();
    defer w.deinit();
    const dir: FileKey = .{ .dev = root_dev, .ino = 500, .gen = 3 };
    const key: FileKey = .{ .dev = root_dev, .ino = 2200, .gen = 1 };
    const hidden = [_]types.Beside{ .{}, .{ .owner = true }, .{ .attributes = true } };
    for (hidden, 0..) |beside, i| {
        const tid: types.Tid = @intCast(20 + 4 * i);
        try w.expect(try w.commit(tid, &.{inodeBeside(notes, .{}, 10, beside)}), .{ .unattributed = .no_report });
        // The change time alone says as much beside a report that moves it too.
        if (i == 0) continue;
        // Run A makes a file in a directory, and writes to a file, in the same commit.
        const a = try entry(500, &.{@intCast('a' + i)});
        try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = tid + 1, .entry = a } });
        const made = try w.commit(tid + 1, &.{ .{ .op = .create, .file = key, .mode = 0o644, .entry = a }, inodeBeside(dir, .{ .mtime = true }, 4096, beside) });
        try w.expect(made, .{ .matched = run_a });
        try w.expect(made + 1, .{ .unattributed = .no_report });
        try w.rep(100, write(notes, tid + 2));
        try w.expect(try w.commit(tid + 2, &.{inodeBeside(notes, truncated, 10, beside)}), .{ .unattributed = .no_report });
    }
}

test "a hidden truncate is no other act's: not a name's removed in its commit, not a mode's, not of a link removed before" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    const key: FileKey = .{ .dev = root_dev, .ino = 2400, .gen = 1 };
    const a = try entry(500, "a");
    const b = try entry(500, "b");
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = a } });
    _ = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = a }});
    try w.rep(100, .{ .name = .{ .op = .link, .file = key, .tid = 21, .entry = b } });
    _ = try w.commit(21, &.{.{ .op = .link, .file = key, .mode = 0o644, .entry = b }});
    try w.take(&tally);
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 22, .entry = b } });
    const beside = try w.commit(22, &.{ .{ .op = .unlink, .file = key, .entry = b }, inodeChange(key, truncated, 0) });
    try w.expect(beside, .{ .matched = run_a });
    try w.expect(beside + 1, .{ .unattributed = .no_report });
    try w.expect(try w.commit(23, &.{inodeChange(key, truncated, 0)}), .{ .unattributed = .no_report });
    // Beside a chmod of run A.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 24, .mode = 0o600 } });
    try w.expect(try w.commit(24, &.{.{ .op = .change, .file = notes, .what = .{ .mode = true, .size = true, .mtime = true }, .mode = 0o600, .size = 0, .metadata = true }}), .{ .unattributed = .no_report });
    // After run B linked and unlinked it, a file of the image.
    const x = try entry(500, "x");
    try w.rep(200, .{ .name = .{ .op = .link, .file = notes, .tid = 25, .entry = x } });
    _ = try w.commit(25, &.{.{ .op = .link, .file = notes, .mode = 0o644, .entry = x }});
    try w.rep(200, .{ .name = .{ .op = .unlink, .file = notes, .tid = 26, .entry = x } });
    _ = try w.commit(26, &.{.{ .op = .unlink, .file = notes, .entry = x }});
    try w.take(&tally);
    for (27..46) |t| _ = try w.commit(@intCast(t), &.{});
    try w.take(&tally);
    try w.expect(try w.commit(46, &.{inodeChange(notes, truncated, 0)}), .{ .unattributed = .no_report });
    // The same of a file run B never linked.
    const other: FileKey = .{ .dev = root_dev, .ino = 1001, .gen = 7 };
    try w.expect(try w.commit(47, &.{inodeChange(other, truncated, 0)}), .{ .unattributed = .no_report });
}

/// Run A makes a file and removes its name while a program holds it open; `churn` other files
/// change; then the inode is freed.
fn freedAfter(churn: u32) !FactOpinion {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    const key: FileKey = .{ .dev = root_dev, .ino = 2400, .gen = 1 };
    const tmp = try entry(500, "tmp");
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = tmp } });
    _ = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o600, .entry = tmp }});
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 21, .entry = tmp } });
    _ = try w.commit(21, &.{.{ .op = .unlink, .file = key, .entry = tmp }});
    try w.take(&tally);
    var tid: types.Tid = 22;
    var made: u32 = 0;
    var facts: [64]FileFact = undefined;
    while (made < churn) : (tid += 1) {
        for (&facts, 0..) |*f, i| f.* = inodeChange(.{ .dev = root_dev, .ino = 100_000 + made + i, .gen = 1 }, .{ .mtime = true }, 10);
        made += facts.len;
        _ = try w.commit(tid, &facts);
        try w.take(&tally);
    }
    return w.m.ofFact(try w.commit(tid, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })})).?;
}

test "an inode freed is its last remover's, and a gap once who that was is let go" {
    try testing.expectEqual(FactOpinion{ .matched = run_a }, try freedAfter(0));
    try testing.expectEqual(FactOpinion{ .unattributed = .gap }, try freedAfter(40_000));
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    // The last name goes with no report: so does the inode, though run A removed another.
    const a = try entry(500, "a");
    const b = try entry(500, "b");
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = notes, .tid = 20, .entry = a } });
    try w.expect(try w.commit(20, &.{.{ .op = .unlink, .file = notes, .entry = a }}), .{ .matched = run_a });
    const last = try w.commit(21, &.{ .{ .op = .unlink, .file = notes, .entry = b }, inodeBeside(notes, .{}, 0, .{ .freed = true }) });
    try w.expect(last, .{ .unattributed = .no_report });
    try w.expect(last + 1, .{ .unattributed = .no_report });
    try w.take(&tally);
    try w.expect(try w.commit(22, &.{inodeBeside(notes, truncated, 0, .{ .freed = true })}), .{ .unattributed = .no_report });
    // Freed with the name it was made with still there: no removal was ever seen.
    const key: FileKey = .{ .dev = root_dev, .ino = 2401, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 23, .entry = a } });
    _ = try w.commit(23, &.{.{ .op = .create, .file = key, .mode = 0o600, .entry = a }});
    try w.expect(try w.commit(24, &.{inodeBeside(key, truncated, 0, .{ .freed = true })}), .{ .unattributed = .no_report });
}

test "two runs that make files in one directory in one commit: its change is several runs'" {
    var w = try W.init();
    defer w.deinit();
    const dir: FileKey = .{ .dev = root_dev, .ino = 500, .gen = 3 };
    var facts: [3]FileFact = undefined;
    for ([_]types.Serial{ 100, 200 }, facts[0..2], 0..) |p, *f, i| {
        const key: FileKey = .{ .dev = root_dev, .ino = 2300 + i, .gen = 1 };
        const name = try entry(500, if (i == 0) "f" else "g");
        try w.rep(p, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = name } });
        f.* = .{ .op = .create, .file = key, .mode = 0o644, .entry = name };
    }
    facts[2] = inodeChange(dir, .{ .mtime = true }, 4096);
    const f = try w.commit(20, &facts);
    try w.expect(f, .{ .matched = run_a });
    try w.expect(f + 1, .{ .matched = run_b });
    try w.expect(f + 2, .{ .unattributed = .several_runs });
    // A directory's mode is no name's doing.
    const key: FileKey = .{ .dev = root_dev, .ino = 2310, .gen = 1 };
    const name = try entry(500, "h");
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 21, .entry = name } });
    const mode = try w.commit(21, &.{ .{ .op = .create, .file = key, .mode = 0o644, .entry = name }, inodeChange(dir, .{ .mode = true, .mtime = true }, 4096) });
    try w.expect(mode + 1, .{ .unattributed = .no_report });
}

test "data that lands with no change of size changes the inode too: both are the writer's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 20));
    _ = try w.commit(20, &.{inodeChange(notes, .{ .mtime = true, .size = true }, 9000)});
    // The blocks are allocated at the writeback, three commits later.
    var lands: FileFact = .{ .op = .change, .file = notes, .what = .{ .blocks = true }, .mode = 0o644, .size = 9000 };
    lands.ranges[0] = .{ .start = 5000, .len = 3 };
    lands.range_count = 1;
    const f = try w.commit(23, &.{ inodeChange(notes, .{}, 9000), lands });
    try w.expect(f, .{ .matched = run_a });
    try w.expect(f + 1, .{ .matched = run_a });
}

test "a gap after a name's report, before a checkpoint its commit comes after, is a gap and no hidden act" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2500, .gen = 1 };
    const name = try entry(500, "made");
    // The transaction runs on past a checkpoint: the file was made before its moment, and the ring
    // lost a report between the two.
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = name } });
    try w.lostAct();
    try w.m.checkpoint(.{ .count = 0, .kernel = w.n, .kernel_at_line = w.n, .commit = 19, .boundary = 0 });
    const f = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = name }});
    try w.expect(f, .{ .unattributed = .gap });
}

test "a report the disk shows nothing about, of a file it never spoke of, is not matched" {
    var w = try W.init();
    defer w.deinit();
    // A mode said to be set on a file of the image, and a name of it said to be removed: the disk
    // passes the transaction and shows neither.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 20, .mode = 0o600 } });
    const mode = w.m.nextReport() - 1;
    const other: FileKey = .{ .dev = root_dev, .ino = 1001, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = other, .tid = 20, .entry = try entry(500, "old") } });
    const gone = w.m.nextReport() - 1;
    _ = try w.commit(20, &.{});
    try testing.expectEqual(types.ReportOpinion{ .none = .nothing_to_compare }, w.m.ofReport(mode).?);
    try testing.expectEqual(types.ReportOpinion{ .none = .nothing_to_compare }, w.m.ofReport(gone).?);
}

test "a repeated change the kernel reports once is no lie: a mode set back, a file cut and written again" {
    var w = try W.init();
    defer w.deinit();
    // One program sets 600, then 644, then 600 again, in one transaction: the third is not
    // reported, since the first says the same.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 20, .mode = 0o600 } });
    const mode = w.m.nextReport() - 1;
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 20, .mode = 0o644 } });
    // It appends to a file, then cuts it and writes again: the second write is not reported.
    const log: FileKey = .{ .dev = root_dev, .ino = 1002, .gen = 1 };
    try w.rep(100, write(log, 20));
    try w.rep(100, .{ .setattr = .{ .file = log, .tid = 20, .size = 0 } });
    const cut = w.m.nextReport() - 1;
    _ = try w.commit(20, &.{
        .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600, .size = 10 },
        .{ .op = .change, .file = log, .what = .{ .size = true, .mtime = true }, .mode = 0o644, .size = 5 },
    });
    try testing.expectEqual(types.ReportOpinion.matched, w.m.ofReport(mode).?);
    try testing.expectEqual(types.ReportOpinion.matched, w.m.ofReport(mode + 1).?);
    try testing.expectEqual(types.ReportOpinion.matched, w.m.ofReport(cut).?);
    // A mode none of them said is a lie still, and a size with no write.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 21, .mode = 0o600 } });
    try w.rep(100, .{ .setattr = .{ .file = log, .tid = 21, .size = 9 } });
    _ = try w.commit(21, &.{
        .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o4777, .size = 10 },
        .{ .op = .change, .file = log, .what = .{ .size = true }, .mode = 0o644, .size = 5 },
    });
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.ofReport(cut + 1).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.ofReport(cut + 2).?);
}

test "a file with more names than four keeps its opinions, and so does everything after it" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 3000, .gen = 1 };
    for (0..12) |i| {
        var buf: [16]u8 = undefined;
        const name = try entry(500, try std.fmt.bufPrint(&buf, "name{d}", .{i}));
        const tid: types.Tid = @intCast(20 + i);
        try w.rep(100, .{ .name = .{ .op = if (i == 0) .create else .link, .file = key, .tid = tid, .entry = name } });
        const report = w.m.nextReport() - 1;
        const f = try w.commit(tid, &.{.{ .op = if (i == 0) .create else .link, .file = key, .mode = 0o644, .entry = name }});
        try w.expect(f, .{ .matched = run_a });
        try testing.expectEqual(types.ReportOpinion.matched, w.m.ofReport(report).?);
    }
    try w.rep(100, write(notes, 40));
    const after = try w.commit(40, &.{wfact(notes, 5000)});
    try w.expect(after, .{ .matched = run_a });
}

test "a transaction of more facts than the table holds: each has its line's opinion, and later ones their own" {
    var w = try W.init();
    defer w.deinit();
    var tally: Tally = .{};
    const many = types.limits.facts + 5000;
    for (0..many) |i| {
        const f: FileFact = .{ .op = .change, .file = .{ .dev = root_dev, .ino = 100 + i, .gen = 1 }, .what = .{ .mode = true }, .mode = 0o600 };
        try w.m.fact(0, 5, 1 + i, &f);
    }
    // A write before it, which could have landed among the facts left out.
    try w.rep(100, write(notes, 4));
    try w.m.applied(0, 5);
    try w.m.flush(0, w.n, null, 5);
    try w.m.delivered(0, 5);
    _ = try w.m.decide();
    try w.take(&tally);
    try testing.expectEqual(@as(u32, many), tally.facts);
    try testing.expectEqual(tally.facts, tally.gaps);
    w.line = many + 1;
    const doubt = try w.commit(6, &.{wfact(notes, 5000)});
    try w.expect(doubt, .{ .unattributed = .gap });
    const key: FileKey = .{ .dev = root_dev, .ino = 7, .gen = 1 };
    try w.rep(100, write(key, 7));
    const sure = try w.commit(7, &.{wfact(key, 5001)});
    try w.expect(sure, .{ .matched = run_a });
}

test "of the facts left out, those whose line the record kept are said, and no other line is" {
    var w = try W.init();
    defer w.deinit();
    // One line of three was dropped, and once a hundred thousand in a row.
    const many = types.limits.facts + 5000;
    var line: u64 = 0;
    for (0..many) |i| {
        line += if (i == many - 1000) 100_000 else 1;
        const f: FileFact = .{ .op = .change, .file = .{ .dev = root_dev, .ino = 100 + i, .gen = 1 }, .what = .{ .mode = true }, .mode = 0o600 };
        try w.m.fact(0, 5, if (line % 3 == 0) 0 else line, &f);
    }
    try w.m.applied(0, 5);
    try w.m.flush(0, w.n, null, 5);
    try w.m.delivered(0, 5);
    _ = try w.m.decide();
    var at = w.m.untaken();
    var want: u64 = 0;
    var said: u32 = 0;
    while (w.m.next(&at)) |s| switch (s) {
        .fact => |f| {
            if (f.line == 0) continue;
            want += 1;
            if (want == many - 1000 + 1) want += 100_000 - 1;
            if (want % 3 == 0) want += 1;
            try testing.expectEqual(want, f.line);
            try testing.expectEqual(FactOpinion{ .unattributed = .gap }, f.opinion);
            said += 1;
        },
        .report => {},
    };
    try testing.expectEqual(line - @intFromBool(line % 3 == 0), want);
    try testing.expect(said > many / 3 * 2 - 2 and said <= many / 3 * 2 + 2);
}

test "a file that lost its place and has one again is not held to what it was before" {
    var w = try WorldSized(.none, .{ .files = 4 }).init();
    defer w.deinit();
    var tally: Tally = .{};
    try w.rep(100, write(notes, 10));
    _ = try w.commit(10, &.{wfact(notes, 5000)});
    try w.take(&tally);
    for (0..4) |i| {
        const other: FileKey = .{ .dev = root_dev, .ino = 2000 + i, .gen = 1 };
        try w.rep(100, write(other, 11));
        _ = try w.commit(@intCast(11 + i), &.{wfact(other, 6000 + i)});
        try w.take(&tally);
    }
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 15, .mode = 0o600 } });
    _ = try w.commit(15, &.{.{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600 }});
    try w.take(&tally);
    // The same bytes written again within a tick of the clock: the report names the transaction the time
    // changed in, and the disk shows nothing new.
    try w.rep(100, write(notes, 10));
    try w.rep(100, .{ .sync = .{ .file = notes, .next_tid = 15, .head = w.n } });
    _ = try w.commit(16, &.{});
    try w.take(&tally);
    try testing.expectEqual(@as(u32, 0), tally.mismatches);
}

test "facts left out past the last row are said in it" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 12, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    // Each far past the one before, so none joins its row while there is room for another.
    const many = 20;
    for (0..many) |i| {
        const f: FileFact = .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600 };
        try m.fact(0, 5, 1 + 1000 * @as(u64, @intCast(i)), &f);
    }
    try m.applied(0, 5);
    try m.flush(0, 0, null, 5);
    try m.delivered(0, 5);
    _ = try m.decide();
    var at = m.untaken();
    var seen: [many]bool = @splat(false);
    while (m.next(&at)) |s| {
        if (s.fact.line % 1000 == 1) seen[@intCast(s.fact.line / 1000)] = true;
        try testing.expectEqual(FactOpinion{ .unattributed = .gap }, s.fact.opinion);
    }
    for (seen) |x| try testing.expect(x);
}

test "each line the record kept has one opinion, however many were left out and dropped" {
    // The rows of facts left out run out in most of these, with the lines of two sources mixed.
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 24, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    const State = enum(u8) { none, dropped, kept, said };
    const lines = try testing.allocator.alloc([2]State, 60_000);
    defer testing.allocator.free(lines);
    var past: u64 = 0;
    for (0..60) |seed| {
        try m.init(root_dev, vda_offset, seed);
        @memset(lines, @splat(.none));
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var at: [2]u32 = @splat(1);
        var tid: types.Tid = 5;
        const far = seed % 2 == 0;
        for (0..12) |_| {
            for (0..r.uintLessThan(u32, 120)) |i| {
                const disk = r.uintLessThan(u8, 5) > 0;
                const which = @intFromBool(disk);
                const kept = r.uintLessThan(u8, 4) > 0;
                const line = at[which];
                lines[line][which] = if (kept) .kept else .dropped;
                const n = if (kept) line else 0;
                if (disk) {
                    try m.fact(0, tid, n, &.{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600 });
                } else try m.connection(0, 0, n, .{ .proto = .tcp, .flow = .{ .dst = 9, .dport = 443 }, .isn = @intCast(i), .boundary_n = line });
                at[which] += 1;
                // The record is full for a while.
                if (r.uintLessThan(u8, 40) == 0) for (0..r.uintLessThan(u32, if (far) 1500 else 50)) |_| {
                    if (at[which] + 200 == lines.len) break;
                    lines[at[which]][which] = .dropped;
                    at[which] += 1;
                };
            }
            try m.applied(0, tid);
            tid += 1;
            if (r.uintLessThan(u8, 4) > 0) continue;
            try m.flush(0, 0, null, tid);
            try m.delivered(0, tid);
            _ = try m.decide();
            if (r.uintLessThan(u8, 3) > 0) try sayAll(m, lines, &past);
        }
        try m.flush(0, 0, null, tid);
        try m.delivered(0, tid);
        // What had no room to be said is said once what was said before it is taken.
        for (0..8) |_| {
            _ = try m.decide();
            try sayAll(m, lines, &past);
        }
        for (lines, 0..) |x, line| for (x) |y| {
            errdefer std.debug.print("history {d}: line {d} has no opinion\n", .{ seed, line });
            try testing.expect(y != .kept);
        };
    }
    // A dropped line gets one only past the last row, close to a line that was kept.
    try testing.expect(past < 60 * 100);
}

/// Takes the opinions, each of a line that has none yet. `past`: how many are of a line the record
/// dropped.
fn sayAll(m: anytype, lines: anytype, past: *u64) !void {
    var at = m.untaken();
    while (m.next(&at)) |s| switch (s) {
        .fact => |f| if (f.line > 0) {
            const x = &lines[@intCast(f.line)][@intFromBool(f.disk)];
            errdefer std.debug.print("line {d} of the disk's {any} is {t}\n", .{ f.line, f.disk, x.* });
            try testing.expect(x.* == .kept or x.* == .dropped);
            if (x.* == .dropped) past.* += 1;
            x.* = .said;
        },
        .report => {},
    };
    m.took(at);
    try m.letGo();
}

test "a file whose removal there was no room for is not taken to have its name still" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 12, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    const key: FileKey = .{ .dev = root_dev, .ino = 40, .gen = 1 };
    const name = try entry(500, "a");
    try m.commit(0, 20, 0, 1, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = name }});
    // The next transaction fills the table before it says that the name is gone.
    for (0..8) |i| try m.fact(0, 21, 2 + i, &.{ .op = .change, .file = .{ .dev = root_dev, .ino = 50 + i, .gen = 1 }, .what = .{ .mode = true }, .mode = 0o600 });
    try m.fact(0, 21, 10, &.{ .op = .unlink, .file = key, .entry = name });
    try m.applied(0, 21);
    try m.flush(0, 0, null, 21);
    try m.delivered(0, 21);
    for (0..2) |_| {
        _ = try m.decide();
        var at = m.untaken();
        while (m.next(&at)) |_| {}
        m.took(at);
        try m.letGo();
    }
    const freed = m.nextFact();
    try m.commit(0, 23, 0, 11, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })});
    try m.delivered(0, 23);
    _ = try m.decide();
    try testing.expectEqual(FactOpinion{ .unattributed = .gap }, m.ofFact(freed).?);
}

test "the last remover of a file is not known past a removal there was no room for" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 12, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    const key: FileKey = .{ .dev = root_dev, .ino = 40, .gen = 1 };
    const a = try entry(500, "a");
    const b = try entry(500, "b");
    try m.commit(0, 20, 0, 1, &.{ .{ .op = .create, .file = key, .mode = 0o644, .entry = a }, .{ .op = .link, .file = key, .entry = b } });
    // One name goes with no report, and the other in a transaction that fills the table first.
    try m.commit(0, 21, 0, 3, &.{.{ .op = .unlink, .file = key, .entry = a }});
    for (0..5) |i| try m.fact(0, 22, 4 + i, &.{ .op = .change, .file = .{ .dev = root_dev, .ino = 50 + i, .gen = 1 }, .what = .{ .mode = true }, .mode = 0o600 });
    try m.fact(0, 22, 9, &.{ .op = .unlink, .file = key, .entry = b });
    try m.applied(0, 22);
    try m.flush(0, 0, null, 22);
    try m.delivered(0, 22);
    for (0..2) |_| {
        _ = try m.decide();
        var at = m.untaken();
        while (m.next(&at)) |_| {}
        m.took(at);
        try m.letGo();
    }
    const freed = m.nextFact();
    try m.commit(0, 23, 0, 10, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })});
    try m.delivered(0, 23);
    _ = try m.decide();
    try testing.expectEqual(FactOpinion{ .unattributed = .gap }, m.ofFact(freed).?);
}

test "what was not decided at a restore does not hang on what there is no room for after it" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 12, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    const key: FileKey = .{ .dev = root_dev, .ino = 40, .gen = 1 };
    // A file with no name is made, and what is said of that is taken.
    try m.report(.{ .count = 0, .n = 0, .pser = 100, .body = .{ .name = .{ .op = .tmpfile, .file = key, .tid = 20, .entry = try entry(500, "") } } });
    try m.commit(0, 20, 1, 1, &.{.{ .op = .create, .file = key, .mode = 0o600 }});
    try m.drained(0, 1);
    try m.delivered(0, 20);
    _ = try m.decide();
    try testing.expectEqual(FactOpinion{ .unattributed = .no_run }, m.ofFact(0).?);
    var at = m.untaken();
    while (m.next(&at)) |_| {}
    m.took(at);
    try m.letGo();
    // Its inode is freed just before a restore, and the restored computer changes more than there is
    // room for.
    try m.commit(0, 21, 1, 2, &.{inodeBeside(key, truncated, 0, .{ .freed = true, .time = true })});
    try m.delivered(0, 21);
    const c = try m.restore(.{ .count = 0, .kernel = 0, .kernel_at_line = 0, .commit = 10, .boundary = 0 }, 1, 21);
    for (0..12) |i| try m.fact(c, 11, 3 + i, &.{ .op = .change, .file = .{ .dev = root_dev, .ino = 50 + i, .gen = 1 }, .what = .{ .mode = true }, .mode = 0o600 });
    _ = try m.decide();
    try testing.expectEqual(FactOpinion{ .unattributed = .no_run }, m.ofFact(1).?);
}

test "a write there was no room for before a checkpoint can land after it" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 12, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    // Sockets whose lines did not come fill the table, and one run's write of a file has no place.
    var n: types.Number = 0;
    while (n < 16) : (n += 1) try m.report(.{ .count = 0, .n = n, .pser = 100, .body = .{ .tcp_syn = .{ .flow = .{ .dst = 9, .dport = 443 }, .isn = @intCast(n) } } });
    try testing.expectError(error.TooMany, m.report(.{ .count = 0, .n = n, .pser = 100, .body = write(notes, 23) }));
    try m.lost(0, .act, n, 1);
    n += 1;
    try m.checkpoint(.{ .count = 0, .kernel = n, .kernel_at_line = n, .commit = 23, .boundary = 0 });
    try m.drained(0, n);
    for (0..2) |_| {
        _ = try m.decide();
        var at = m.untaken();
        while (m.next(&at)) |_| {}
        m.took(at);
        try m.letGo();
    }
    // Another run writes the file after the checkpoint, and the data of both lands.
    try m.report(.{ .count = 0, .n = n, .pser = 200, .body = write(notes, 24) });
    n += 1;
    const lands = m.nextFact();
    try m.commit(0, 24, n, 1, &.{wfact(notes, 5000)});
    try m.drained(0, n);
    try m.delivered(0, 24);
    _ = try m.decide();
    try testing.expectEqual(FactOpinion{ .unattributed = .gap }, m.ofFact(lands).?);
}

test "a raw write whose fact there was no room for does not account for the next write of its block" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 12, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    try m.report(.{ .count = 0, .n = 0, .pser = 100, .body = raw(5000) });
    // The transaction that brings it fills the table first.
    for (0..8) |i| try m.fact(0, 21, 1 + i, &.{ .op = .change, .file = .{ .dev = root_dev, .ino = 50 + i, .gen = 1 }, .what = .{ .mode = true }, .mode = 0o600 });
    try m.fact(0, 21, 9, &wfact(notes, 5000));
    try m.applied(0, 21);
    try m.flush(0, 1, null, 21);
    try m.drained(0, 1);
    try m.delivered(0, 21);
    for (0..2) |_| {
        _ = try m.decide();
        var at = m.untaken();
        while (m.next(&at)) |_| {}
        m.took(at);
        try m.letGo();
    }
    // The block is written again with no report.
    const hidden = m.nextFact();
    try m.commit(0, 22, 1, 10, &.{wfact(notes, 5000)});
    try m.delivered(0, 22);
    _ = try m.decide();
    try testing.expectEqual(FactOpinion{ .unattributed = .gap }, m.ofFact(hidden).?);
}

test "where a raw write may have been spent before, a write whose data it is given may still wait" {
    // The transactions between are given back after a crash, one of them of more facts than there is room for.
    var w = try WorldSized(.none, .{ .reports = 64, .facts = 12, .commits = 8, .raws = 4, .skips = 4 }).init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(200, raw(5000));
    const raw_mark = w.n;
    try w.rep(100, write(notes, 18));
    try w.rep(200, write(notes, 19));
    try w.m.commit(c, 18, w.n, 1, &.{wfact(notes, 5000)});
    try w.m.commit(c, 19, w.n, 2, &.{inodeChange(notes, .{ .size = true }, 9000)});
    var facts: [12]FileFact = @splat(wfact(.{ .dev = root_dev, .ino = 77, .gen = 1 }, 100));
    facts[11] = wfact(notes, 5000);
    try w.m.commit(c, 13, raw_mark, 3, &facts);
    try w.m.delivered(c, 19);
    _ = try w.m.decide();
    // The data that landed is A's or the raw write's, and A's may wait still: B's change of size can be of
    // both, or of B alone.
    for (0..2) |k| try w.expect(k, gap_said);
}

test "data a raw write may not have made is not said to be missing: a write and its sync are no lie" {
    for ([_]bool{ false, true }) |landed| {
        const M = match.MatcherSized(.none, .{ .reports = 64, .facts = 12, .commits = 8, .raws = 4, .skips = 4 });
        const m = try testing.allocator.create(M);
        defer testing.allocator.destroy(m);
        try m.init(root_dev, vda_offset, 7);
        try m.report(.{ .count = 0, .n = 0, .pser = 200, .body = raw(5000) });
        // The transaction that brings it fills the table first.
        var facts: [12]FileFact = @splat(wfact(.{ .dev = root_dev, .ino = 77, .gen = 1 }, 100));
        facts[11] = wfact(notes, 5000);
        try m.commit(0, 13, 1, 1, &facts);
        try m.drained(0, 1);
        try m.delivered(0, 13);
        for (0..2) |_| {
            _ = try m.decide();
            var at = m.untaken();
            while (m.next(&at)) |_| {}
            m.took(at);
            try m.letGo();
        }
        // Later A writes the file and syncs it, and its data lands in the block, or does not.
        try m.commit(0, 16, 1, 20, &.{});
        try m.report(.{ .count = 0, .n = 1, .pser = 100, .body = write(notes, 18) });
        const written = m.nextReport() - 1;
        try m.report(.{ .count = 0, .n = 2, .pser = 100, .body = .{ .sync = .{ .file = notes, .next_tid = 18, .head = 2 } } });
        try m.commit(0, 18, 3, 21, if (landed) &.{wfact(notes, 5000)} else &.{});
        try m.drained(0, 3);
        try m.delivered(0, 18);
        _ = try m.decide();
        for (written..written + 2) |j| try testing.expectEqual(if (landed) ReportOpinion{ .none = .disk_gap } else .mismatch, m.ofReport(j).?);
    }
}

/// What the landing of A's data says, after a checkpoint, once B wrote the same block raw with no room for
/// the report of that. `lost_place`: the file gave its place to others in between.
fn landsAfterRaw(lost_place: bool) !FactOpinion {
    var w = try WorldSized(.none, .{ .raws = 1, .files = 4 }).init();
    defer w.deinit();
    var tally: Tally = .{};
    try w.rep(100, write(notes, 10));
    // One raw write that no commit touches takes the only place.
    try w.rep(200, raw(9000));
    try testing.expectError(error.TooMany, w.m.report(.{ .count = 0, .n = w.n, .pser = 200, .body = raw(5000) }));
    try w.lostAct();
    try w.expect(try w.commit(11, &.{wfact(notes, 5000)}), .{ .unattributed = .gap });
    try w.m.checkpoint(.{ .count = 0, .kernel = w.n, .kernel_at_line = w.n, .commit = 11, .boundary = 0 });
    try w.take(&tally);
    if (lost_place) for (0..4) |i| {
        const other: FileKey = .{ .dev = root_dev, .ino = 2000 + i, .gen = 1 };
        try w.rep(100, write(other, 12));
        _ = try w.commit(12, &.{wfact(other, 6000 + i)});
        try w.take(&tally);
    };
    return w.m.ofFact(try w.commit(13, &.{wfact(notes, 5000)})).?;
}

test "data that lands after a raw write there was no room for is a gap, never a hidden act" {
    for ([_]bool{ false, true }) |lost_place| try testing.expectEqual(FactOpinion{ .unattributed = .gap }, try landsAfterRaw(lost_place));
}

test "a write let go for room can still be what a sync brings after its minute" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 24, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    // With every file forgotten in between, or other data of the file landing late that is older than the
    // write, or neither.
    const Between = enum { nothing, forgotten, older };
    for (std.enums.values(Between)) |between| {
        try m.init(root_dev, vda_offset, 7);
        var n: types.Number = 0;
        // Its writer is one process and the next of the file another's; other files' writes fill the table.
        for (0..13) |i| {
            try m.report(.{ .count = 0, .n = n, .pser = 100, .body = write(if (i == 0) notes else .{ .dev = root_dev, .ino = 50 + i, .gen = 1 }, 11) });
            n += 1;
        }
        try m.commitTimed(0, 11, 1 * second, n, 1, &.{inodeChange(.{ .dev = root_dev, .ino = 99, .gen = 1 }, .{ .mode = true }, 10)});
        try m.drained(0, n);
        try m.delivered(0, 11);
        for (0..2) |_| {
            _ = try m.decide();
            var at = m.untaken();
            while (m.next(&at)) |_| {}
            m.took(at);
            try m.letGo();
        }
        try testing.expect(m.ofReport(0) == null);
        switch (between) {
            .nothing => {},
            .forgotten => m.files.forgetAll(0, 12),
            .older => {
                try m.commitTimed(0, 5, 1 * second, n, 3, &.{wfact(notes, 4000)});
                _ = try m.decide();
                var at = m.untaken();
                while (m.next(&at)) |_| {}
                m.took(at);
                try m.letGo();
            },
        }
        try m.report(.{ .count = 0, .n = n, .pser = 200, .body = write(notes, 25) });
        try m.report(.{ .count = 0, .n = n + 1, .pser = 200, .body = .{ .sync = .{ .file = notes, .next_tid = 25, .head = n + 1 } } });
        n += 2;
        const lands = m.nextFact();
        try m.commitTimed(0, 25, 100 * second, n, 2, &.{wfact(notes, 5000)});
        try m.drained(0, n);
        try m.delivered(0, 25);
        _ = try m.decide();
        errdefer std.debug.print("{t}\n", .{between});
        try testing.expectEqual(FactOpinion{ .unattributed = .gap }, m.ofFact(lands).?);
    }
}

test "a report whose fellow the ring lost before it is not called a lie" {
    for ([_]bool{ false, true }) |before_a_checkpoint| {
        var w = try W.init();
        defer w.deinit();
        const key: FileKey = .{ .dev = root_dev, .ino = 40, .gen = 1 };
        // The report that made the temporary file is lost, and the one that removed it is not.
        try w.lostOne(.act);
        if (before_a_checkpoint) try w.m.checkpoint(.{ .count = 0, .kernel = w.n, .kernel_at_line = w.n, .commit = 19, .boundary = 0 });
        try w.rep(100, .{ .name = .{ .op = .unlink, .file = key, .tid = 20, .entry = try entry(500, "tmp") } });
        const report = w.m.nextReport() - 1;
        const made = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o600 }});
        // What was lost before the checkpoint is of no transaction after it: then the file was made in
        // hiding, and nothing says whether it had the name.
        try w.expect(made, .{ .unattributed = if (before_a_checkpoint) .no_report else .gap });
        try testing.expectEqual(ReportOpinion{ .none = if (before_a_checkpoint) .nothing_to_compare else .kernel_gap }, w.m.ofReport(report).?);
    }
}

test "a report whose fellow was let go for room is not called a lie" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 24, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    // Two writes, then a temporary file made and removed, all in transactions still to come.
    const name = try entry(500, "tmp");
    const key: FileKey = .{ .dev = root_dev, .ino = 40, .gen = 1 };
    var n: types.Number = 0;
    while (n < 2) : (n += 1) try m.report(.{ .count = 0, .n = n, .pser = 100, .body = write(.{ .dev = root_dev, .ino = 45 + n, .gen = 1 }, 19) });
    for ([_]types.NameOp{ .create, .unlink }) |op| {
        try m.report(.{ .count = 0, .n = n, .pser = 100, .body = .{ .name = .{ .op = op, .file = key, .tid = 20, .entry = name } } });
        n += 1;
    }
    var at = m.untaken();
    var lies: u32 = 0;
    // Other files' reports fill the table, so the oldest three go: the writes and the one that made it.
    for (0..9) |i| {
        try m.report(.{ .count = 0, .n = n, .pser = 100, .body = write(.{ .dev = root_dev, .ino = 50 + i, .gen = 1 }, 19) });
        n += 1;
    }
    for (0..3) |round| {
        if (round == 2) {
            try m.commit(0, 20, n, 1, &.{.{ .op = .create, .file = key, .mode = 0o600 }});
            try m.delivered(0, 20);
        }
        try m.drained(0, n);
        _ = try m.decide();
        at = m.untaken();
        while (m.next(&at)) |s| switch (s) {
            .report => |r| if (r.opinion == .mismatch) {
                lies += 1;
            },
            .fact => |f| try testing.expectEqual(FactOpinion{ .unattributed = .gap }, f.opinion),
        };
        m.took(at);
        try m.letGo();
        if (round == 1) try testing.expect(m.ofReport(2) == null and m.report_live == 10);
    }
    try testing.expectEqual(@as(u32, 0), lies);
}

/// What a guest can make one file or one commit ask of the matcher.
const Load = enum {
    /// Syncs of one file with nothing to bring, then a commit.
    syncs,
    /// The same, each after a write of the file.
    synced_writes,
    /// Names of one file made in one commit and removed in another.
    names,
    /// Names of one file made and removed by turns in one commit, beside those of another file, a raw
    /// write pending.
    names_by_turns,
    /// Writes in place, each with its sync and its commit, all decided at once.
    in_place,
    /// The same, each decided as it comes.
    in_place_each,
    /// Different files, a write and a fact each.
    files,
    /// Names in a directory whose blocks the disk source forgot, with one no report says.
    unseen_names,
    /// Names of two files made by turns in one commit.
    names_of_two,
    /// The same of 40 files.
    names_of_many,
    /// Names of one file made in two commits, reported by turns.
    names_in_two_commits,
    /// Names removed in one commit, every second one of one file, the others each of a file of its own:
    /// what removing a layer of a container's files does, whose marks of removal share an inode.
    names_of_one_among_many,
    /// Names of one file made in one commit, no report saying every second one.
    names_half_told,
    /// Writes in place to one file in one commit, every second one of blocks a raw write covers.
    writes_half_raw,
    /// Writes of one file whose data does not land, then commits that each change its size, a sixteenth as
    /// many, all brought by one write of the disk.
    unlanded,
    /// The same, half of them syncs, each of the write before it, that reach further and further.
    unlanded_synced,
    /// The same with no sync, written in as many transactions, each commit a second after the one
    /// before and with a mark of its own.
    unlanded_late,
    /// Data of one file no report is of, beside as many names made for it, a sixteenth of them each time.
    hidden_among_names,
    /// The same with no names, as many writes of the transaction given only after the commit was seen.
    hidden_before_writes,

    /// Whether what was forgotten of any file changes what the matcher asks: only a name's question
    /// hangs on it.
    fn named(self: Load) bool {
        return switch (self) {
            .names, .names_by_turns, .unseen_names, .names_of_two, .names_of_many, .names_in_two_commits, .names_of_one_among_many, .names_half_told => true,
            .syncs, .synced_writes, .in_place, .in_place_each, .files, .writes_half_raw, .unlanded, .unlanded_synced, .unlanded_late, .hidden_among_names, .hidden_before_writes => false,
        };
    }

    /// The most the tables hold of it.
    fn most(self: Load) u32 {
        return switch (self) {
            .syncs => types.limits.reports - 8,
            .synced_writes => types.limits.reports / 2 - 8,
            .names, .unseen_names => 65_000,
            .names_of_two, .names_of_many, .names_in_two_commits, .names_of_one_among_many, .names_half_told, .writes_half_raw, .hidden_among_names, .hidden_before_writes => 60_000,
            .unlanded, .unlanded_synced, .unlanded_late => types.limits.commits * 16 - 16,
            .names_by_turns => 32_000,
            .in_place => types.limits.commits - 8,
            .in_place_each => 16_000,
            .files => 65_000,
        };
    }
};

/// How many reports and facts the matcher looks at one by one for `n` of a load, opinions taken and
/// what is settled let go. `forgotten`: the disk source forgot the blocks of a file, of none of these.
fn stepsOf(load: Load, n: u32, forgotten: bool) !u64 {
    var w = try W.init();
    defer w.deinit();
    const m = w.m;
    if (forgotten) m.forgetBlocks(9, 0);
    const other: FileKey = .{ .dev = root_dev, .ino = 1001, .gen = 7 };
    var tid: types.Tid = 20;
    const c = m.count();
    const T = struct {
        fn named(i: u32) !types.Entry {
            return entry(500 + i % 3, std.mem.asBytes(&i));
        }
        fn report(x: *W, body: Body) !void {
            try x.m.report(.{ .count = x.m.count(), .n = x.n, .pser = 100, .body = body });
            x.n += 1;
        }
        fn end(x: *W, t: types.Tid) !void {
            try x.m.drained(x.m.count(), x.n);
            try x.m.applied(x.m.count(), t);
            try x.m.flush(x.m.count(), x.n, @as(u64, t) * std.time.ns_per_ms, t);
            try x.m.delivered(x.m.count(), t);
        }
        fn step(x: *W) !void {
            _ = try x.m.decide();
            var at = x.m.untaken();
            while (x.m.next(&at)) |_| {}
            x.m.took(at);
            try x.m.letGo();
        }
    };
    m.steps = 0;
    switch (load) {
        .syncs, .synced_writes => {
            for (0..n) |_| {
                if (load == .synced_writes) try T.report(&w, write(notes, tid));
                try T.report(&w, .{ .sync = .{ .file = notes, .next_tid = tid, .head = w.n } });
            }
            try m.fact(c, tid, 1, &inodeChange(notes, .{ .mtime = true }, 10));
            try T.end(&w, tid);
            try T.step(&w);
        },
        .names => for ([_]types.FileOp{ .link, .unlink }) |op| {
            for (0..n) |i| {
                const e = try T.named(@intCast(i));
                try T.report(&w, .{ .name = .{ .op = if (op == .link) .link else .unlink, .file = notes, .tid = tid, .entry = e } });
                try m.fact(c, tid, 1 + i, &.{ .op = op, .file = notes, .entry = e });
            }
            try T.end(&w, tid);
            try T.step(&w);
            tid += 1;
        },
        .names_by_turns => {
            try T.report(&w, raw(70_000));
            for (0..n) |i| {
                const e = try T.named(@intCast(i));
                const key = if (i % 4 < 2) notes else other;
                const op: types.FileOp = if (i % 2 == 0) .link else .unlink;
                try T.report(&w, .{ .name = .{ .op = if (op == .link) .link else .unlink, .file = key, .tid = tid, .entry = e } });
                try m.fact(c, tid, 1 + i, &.{ .op = op, .file = key, .entry = e });
            }
            try T.end(&w, tid);
            try T.step(&w);
        },
        .in_place, .in_place_each => {
            for (0..n) |i| {
                try T.report(&w, write(notes, tid));
                try T.report(&w, .{ .sync = .{ .file = notes, .next_tid = tid, .head = w.n } });
                try m.fact(c, tid, 1 + i, &wfact(notes, 5000 + i % 7));
                try T.end(&w, tid);
                if (load == .in_place_each) try T.step(&w);
                tid += 1;
            }
            try T.step(&w);
        },
        .files => {
            for (0..n) |i| {
                const key: FileKey = .{ .dev = root_dev, .ino = 100_000 + i, .gen = 1 };
                try T.report(&w, write(key, tid));
                try m.fact(c, tid, 1 + i, &wfact(key, 5000 + i));
            }
            try T.end(&w, tid);
            try T.step(&w);
        },
        .unseen_names => {
            m.forgetBlocks(501, 0);
            for (0..n) |i| {
                const e = try T.named(@intCast(i));
                if (i > 0) try T.report(&w, .{ .name = .{ .op = .link, .file = notes, .tid = tid, .entry = e } });
                try m.fact(c, tid, 1 + i, &.{ .op = .link, .file = notes, .entry = e });
            }
            try T.end(&w, tid);
            try T.step(&w);
        },
        .unlanded, .unlanded_synced, .unlanded_late => {
            const commits = n / 16;
            for (0..n) |i| {
                const at: u32 = @intCast(i / 16);
                if (load == .unlanded_synced and i % 2 == 1) {
                    try T.report(&w, .{ .sync = .{ .file = notes, .next_tid = tid + at, .head = w.n } });
                } else try T.report(&w, write(notes, if (load == .unlanded_late) tid + at else tid));
            }
            for (0..commits) |i| {
                try m.fact(c, tid, 1 + i, &inodeChange(notes, .{ .size = true }, 10 + i));
                try m.applied(c, tid);
                if (load == .unlanded_late) {
                    try T.report(&w, .{ .connect = .{ .proto = .tcp, .flow = .{ .dst = 1, .dport = 1 } } });
                    try m.flush(c, w.n, @as(u64, tid) * std.time.ns_per_s, tid);
                }
                tid += 1;
            }
            try T.end(&w, tid);
            try T.step(&w);
        },
        .names_in_two_commits => {
            for (0..n) |i| try T.report(&w, .{ .name = .{ .op = .link, .file = notes, .tid = tid + @as(types.Tid, @intCast(i % 2)) * 4, .entry = try T.named(@intCast(i)) } });
            for ([_]u32{ 0, 1 }) |odd| {
                var i = odd;
                while (i < n) : (i += 2) try m.fact(c, tid, 1 + i, &.{ .op = .link, .file = notes, .entry = try T.named(i) });
                try m.applied(c, tid);
                tid += 4;
            }
            try T.end(&w, tid);
            try T.step(&w);
        },
        .names_of_two, .names_of_many, .names_of_one_among_many, .names_half_told => {
            const op: types.FileOp = if (load == .names_of_one_among_many) .unlink else .link;
            for (0..n) |i| {
                const e = try T.named(@intCast(i));
                const key: FileKey = if (i % 2 == 0 or load == .names_half_told) notes else if (load == .names_of_two) other else .{ .dev = root_dev, .ino = 100_000 + (if (load == .names_of_many) i % 40 else i), .gen = 1 };
                const told = i % 2 == 0 or load != .names_half_told;
                if (told) try T.report(&w, .{ .name = .{ .op = if (op == .link) .link else .unlink, .file = key, .tid = tid, .entry = e } });
                try m.fact(c, tid, 1 + i, &.{ .op = op, .file = key, .entry = e });
            }
            try T.end(&w, tid);
            try T.step(&w);
        },
        .hidden_among_names => for (0..16) |_| {
            for (0..n / 32) |_| {
                const e = try T.named(@intCast(w.line));
                try T.report(&w, .{ .name = .{ .op = .link, .file = notes, .tid = tid, .entry = e } });
                for ([_]FileFact{ .{ .op = .link, .file = notes, .entry = e }, wfact(notes, 5000 + w.line) }) |f| {
                    try m.fact(c, tid, w.line, &f);
                    w.line += 1;
                }
            }
            try T.end(&w, tid);
            tid += 1;
            try T.step(&w);
        },
        .hidden_before_writes => {
            for (0..n / 2) |i| try m.fact(c, tid, 1 + i, &wfact(notes, 5000 + i));
            try m.applied(c, tid);
            try m.flush(c, w.n, @as(u64, tid) * std.time.ns_per_ms, tid);
            for (0..n / 2) |_| try T.report(&w, write(notes, tid));
            try m.drained(c, w.n);
            try m.delivered(c, tid);
            try T.step(&w);
        },
        .writes_half_raw => {
            try T.report(&w, .{ .blkwrite = .{ .offset = vda_offset + 5000 * types.block_size, .len = n * types.block_size } });
            for (0..n) |i| {
                try T.report(&w, write(notes, tid));
                try m.fact(c, tid, 1 + i, &wfact(notes, 5000 + i + (i % 2) * n));
            }
            try T.end(&w, tid);
            try T.step(&w);
        },
    }
    return m.steps;
}

test "twice the syncs, names or writes of a file are twice the work, up to what the tables hold" {
    for (std.enums.values(Load)) |load| for ([_]bool{ false, true }) |forgotten| {
        if (forgotten and !load.named()) continue;
        const most = load.most();
        var before: ?u64 = null;
        for ([_]u32{ 16, 4, 2, 1 }) |part| {
            const steps = try stepsOf(load, most / part, forgotten);
            const by = @as(u64, if (part == 4) 4 else 2);
            errdefer std.debug.print("{t}, a file forgotten {any}: {d} of them take {d} steps, a part before that {?d}\n", .{ load, forgotten, most / part, steps, before });
            // A file that shares its place with a large one walks it too: more than twice, never four times.
            if (before) |b| try testing.expect(steps <= b * by * 3 / 2 + 1000);
            // Each is looked at a few times, never once for each of the others.
            try testing.expect(steps <= 20 * @as(u64, most / part) + 1000);
            before = steps;
        }
    };
}

test "a page synced while the transaction before is being committed is a gap, never a hidden act" {
    var w = try W.init();
    defer w.deinit();
    // Transaction 19 is on its way to the log and 20 runs: A's page changes the time in 20, and its data
    // lands before the commit block of 19.
    try w.rep(100, write(notes, 20));
    try w.rep(100, .{ .sync = .{ .file = notes, .next_tid = 20, .head = w.n } });
    const page = try w.commit(19, &.{wfact(notes, 5000)});
    const time = try w.commit(20, &.{inodeChange(notes, .{ .mtime = true }, 8192)});
    try w.expect(page, .{ .unattributed = .gap });
    try w.expect(time, .{ .matched = run_a });
    // What lands after that is not A's, and no report of one transaction further can be of what lands.
    const hidden = try w.commit(21, &.{wfact(notes, 5000)});
    try w.rep(100, write(notes, 24));
    const early = try w.commit(22, &.{wfact(notes, 5000)});
    for ([_]u64{ hidden, early }) |i| try w.expect(i, .{ .unattributed = .no_report });
}

test "data that lands beside another run's write of the next transaction can be of both" {
    for ([_]types.Serial{ 100, 200 }) |next| {
        var w = try W.init();
        defer w.deinit();
        // B writes the file in 19, and A or B again in 20, reported before the commit of 19 was seen. B also
        // writes another block raw.
        try w.rep(200, write(notes, 19));
        try w.rep(200, raw(5001));
        try w.rep(next, write(notes, 20));
        const at = try w.commit(19, &.{ wfact(notes, 5000), wfact(notes, 5001) });
        try w.expect(at, if (next == 200) .{ .matched = run_b } else .{ .unattributed = .gap });
        try w.expect(at + 1, .{ .matched = run_b });
        // A report given after the commit was seen is of what came after it.
        const later = try w.commit(22, &.{wfact(notes, 5000)});
        try w.rep(100, write(notes, 23));
        try w.rep(200, write(notes, 23));
        const both = try w.commit(23, &.{wfact(notes, 5000)});
        try w.expect(later, .{ .matched = if (next == 200) run_b else run_a });
        try w.expect(both, .{ .unattributed = .several_runs });
    }
}

test "a fact the comparer gives back after a crash is read in its commit's place" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    const key: FileKey = .{ .dev = root_dev, .ino = 8, .gen = 1 };
    try w.rep(200, .{ .name = .{ .op = .create, .file = key, .tid = 6, .entry = try entry(2, "f8") } });
    try w.rep(100, .{ .name = .{ .op = .link, .file = key, .tid = 16, .entry = try entry(3, "l16") } });
    // The create's commit was lost in a crash: the link's lands first, then the comparer's.
    try w.m.commit(c, 16, w.n, 0, &.{.{ .op = .link, .file = key, .entry = try entry(3, "l16") }});
    try w.m.delivered(c, 5);
    _ = try w.m.decide();
    try testing.expect(w.m.ofFact(0) == null);
    try w.m.commit(c, 6, w.n, 1, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = try entry(2, "f8") }});
    try w.m.delivered(c, 16);
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_a });
    try w.expect(1, .{ .matched = run_b });
}

test "a sync stretches a write's account only to its first landing, never to another run's data" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 12));
    const c12 = try w.commit(12, &.{wfact(notes, 5000)});
    try w.rep(200, write(notes, 14));
    try w.rep(100, .{ .sync = .{ .file = notes, .next_tid = 24, .head = w.n } });
    var t: types.Tid = 13;
    while (t < 14) : (t += 1) _ = try w.commit(t, &.{});
    const c14 = try w.commit(14, &.{wfact(notes, 5001)});
    t = 15;
    while (t <= 24) : (t += 1) _ = try w.commit(t, &.{});
    try w.expect(c12, .{ .matched = run_a });
    try w.expect(c14, .{ .matched = run_b });
}

test "a write reaches back one transaction for a change of time or size, never for a chmod" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 8, .mode = 0o600 } });
    try w.rep(200, write(notes, 9));
    const c8 = try w.commit(8, &.{.{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600 }});
    try w.expect(c8, .{ .matched = run_a });
}

/// B writes tx 9 and syncs; A's write of tx 2 landed in commit 2. Every commit is delivered and
/// the ring drained before one `decide`, or `decide` runs after each commit.
fn syncAgainstMatched(once: bool) !struct { sync: types.ReportOpinion, late: types.ReportOpinion } {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(100, write(notes, 2));
    try w.m.commit(c, 2, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 2);
    if (!once) _ = try w.m.decide();
    try w.rep(200, write(notes, 9));
    const late = w.m.nextReport() - 1;
    try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 10, .head = w.n } });
    const sy = w.m.nextReport() - 1;
    try w.m.commit(c, 9, w.n, 1, &.{});
    try w.m.commit(c, 10, w.n, 1, &.{});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    return .{ .sync = w.m.ofReport(sy) orelse return error.TestUnexpectedResult, .late = w.m.ofReport(late) orelse return error.TestUnexpectedResult };
}

test "a sync decided in one pass is held against the writes it settles, never an accounted one" {
    const step = try syncAgainstMatched(false);
    const once = try syncAgainstMatched(true);
    try testing.expectEqual(types.ReportOpinion.mismatch, step.sync);
    try testing.expectEqual(types.ReportOpinion.mismatch, once.sync);
    try testing.expectEqual(types.ReportOpinion.mismatch, once.late);
}

/// B writes tx 9 and syncs; A's raw write covers the block of commit 9, still in the ring when
/// the disk delivers commit 10. `decide` runs before the ring drains, or only after.
fn syncBeforeRawDrains(early: bool) !types.ReportOpinion {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(200, write(notes, 9));
    const raw_n = w.n;
    w.n += 1;
    try w.m.report(.{ .count = c, .n = w.n, .pser = 200, .body = .{ .sync = .{ .file = notes, .next_tid = 10, .head = w.n } } });
    const sy = w.m.nextReport() - 1;
    w.n += 1;
    try w.m.commit(c, 9, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.commit(c, 10, w.n, 1, &.{});
    try w.m.delivered(c, 10);
    if (early) _ = try w.m.decide();
    try w.m.report(.{ .count = c, .n = raw_n, .pser = 100, .body = raw(5000) });
    try w.m.drained(c, w.n);
    _ = try w.m.decide();
    return w.m.ofReport(sy) orelse error.TestUnexpectedResult;
}

test "a sync waits for every fact up to its commit to be decided" {
    const early = try syncBeforeRawDrains(true);
    const late = try syncBeforeRawDrains(false);
    try testing.expectEqual(types.ReportOpinion.mismatch, late);
    try testing.expectEqual(late, early);
}

test "a write never reaches back one transaction for a change that allocates blocks" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 2));
    const c1 = try w.commit(1, &.{.{ .op = .change, .file = notes, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 8192 }});
    try w.expect(c1, .{ .unattributed = .no_report });
}

test "unlinking a second hard link keeps a write's account open while the file has a name" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .name = .{ .op = .link, .file = notes, .tid = 5, .entry = try entry(3, "alias") } });
    _ = try w.commit(5, &.{.{ .op = .link, .file = notes, .entry = try entry(3, "alias") }});
    try w.rep(100, write(notes, 10));
    _ = try w.commit(10, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644 }});
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = notes, .tid = 11, .entry = try entry(3, "alias") } });
    _ = try w.commit(11, &.{.{ .op = .unlink, .file = notes, .entry = try entry(3, "alias") }});
    const c13 = try w.commit(13, &.{wfact(notes, 5000)});
    try w.expect(c13, .{ .matched = run_a });
}

test "a raw write over a file's newly allocated data blocks is the raw writer's, not a gap" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, raw(6000));
    var f: FileFact = .{ .op = .change, .file = notes, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 8192 };
    f.ranges[0] = .{ .start = 6000, .len = 1 };
    f.range_count = 1;
    const c20 = try w.commit(20, &.{f});
    try w.expect(c20, .{ .matched = run_b });
}

/// A writes tx 9 and syncs; commit 9 lands the data. `decide` runs after each commit, or once.
fn plainFsync(once: bool) !struct { write: types.ReportOpinion, sync: types.ReportOpinion } {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(100, write(notes, 9));
    const wr = w.m.nextReport() - 1;
    try w.rep(100, .{ .sync = .{ .file = notes, .next_tid = 10, .head = w.n } });
    const sy = w.m.nextReport() - 1;
    try w.m.commit(c, 9, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 9);
    if (!once) _ = try w.m.decide();
    try w.m.commit(c, 10, w.n, 1, &.{});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    return .{ .write = w.m.ofReport(wr) orelse return error.TestUnexpectedResult, .sync = w.m.ofReport(sy) orelse return error.TestUnexpectedResult };
}

test "a sync whose write a fact accounts for is matched, like the write" {
    for ([_]bool{ false, true }) |once| {
        const got = try plainFsync(once);
        try testing.expectEqual(types.ReportOpinion.matched, got.write);
        try testing.expectEqual(types.ReportOpinion.matched, got.sync);
    }
}

test "a disk gap makes the disk's later facts unattributed and leaves the boundary's facts alone" {
    var w = try W.init();
    defer w.deinit();
    // Before the gap: A's write is A's.
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    // The disk source loses transaction 11.
    try w.m.diskGap(w.m.count(), 11);
    try w.rep(100, write(notes, 12));
    try w.rep(100, .{ .name = .{ .op = .link, .file = notes, .tid = 12, .entry = try entry(500, "copy") } });
    const c12 = try w.commit(12, &.{ wfact(notes, 5001), .{ .op = .link, .file = notes, .entry = try entry(500, "copy") } });
    // A TCP connection in the same window is the boundary's: still A's.
    const web = ip4(1, 1, 1, 1);
    try w.rep(100, .{ .tcp_syn = .{ .flow = .{ .src = ip4(172, 17, 0, 2), .sport = 40000, .dst = web, .dport = 80 }, .isn = 77 } });
    const f = try w.conn(.{ .proto = .tcp, .flow = .{ .src = ip4(192, 168, 127, 3), .sport = 40945, .dst = web, .dport = 80 }, .isn = 77, .boundary_n = 1 });
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c12, .{ .unattributed = .gap });
    try w.expect(c12 + 1, .{ .unattributed = .gap });
    try w.expect(f, .{ .matched = run_a });
    // The name report of the lost state's commit gets no opinion it cannot stand behind.
    _ = try w.m.decide();
    try w.m.finish();
    var silenced = false;
    for (0..w.m.nextReport()) |j| {
        if (w.m.ofReport(@intCast(j))) |o| switch (o) {
            .none => |why| switch (why) {
                .disk_gap => silenced = true,
                else => {},
            },
            else => {},
        };
    }
    try testing.expect(silenced);
}

/// What `files` files, each with `each` writes whose data did not land, come to once one commit shows a
/// new size and new blocks of each: every fact is the writer's.
fn manyFilesLand(files: u32, each: u32) !void {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    const tid: types.Tid = 20;
    for (0..each) |_| for (0..files) |i| {
        try w.m.report(.{ .count = c, .n = w.n, .pser = 100, .body = write(.{ .dev = root_dev, .ino = 400_000 + i, .gen = 1 }, tid) });
        w.n += 1;
    };
    for (0..files) |i| {
        const key: FileKey = .{ .dev = root_dev, .ino = 400_000 + i, .gen = 1 };
        try w.m.fact(c, tid, 1 + 2 * i, &inodeChange(key, .{ .size = true }, 9000));
        try w.m.fact(c, tid, 2 + 2 * i, &blocksFact(key, 9000, 1_000_000 + 8 * i, 3));
    }
    try w.m.drained(c, w.n);
    _ = try w.commit(tid, &.{});
    for (0..2 * files) |i| try w.expect(i, .{ .matched = run_a });
}

test "however many files wait with writes when their data lands at once, each is its writer's" {
    const most = types.limits.reports - 8;
    try manyFilesLand(most / 9, 9);
    try manyFilesLand(most / 65, 65);
}

test "a raw write whose range runs past 64 bits never traps the matcher" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, .{ .blkwrite = .{ .offset = std.math.maxInt(u64) - 10, .len = std.math.maxInt(u64) } });
    try w.rep(200, .{ .blkwrite = .{ .offset = vda_offset + 5000 * types.block_size, .len = std.math.maxInt(u64) } });
    const c = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c, .{ .matched = run_b });
}

test "no value a guest can give stops the matcher, with its tables full or not" {
    const small = match.MatcherSized(.none, .{
        .reports = 24,
        .facts = 14,
        .commits = 6,
        .processes = 4,
        .launches = 1,
        .counts = 3,
        .gaps = 4,
        .moments = 2,
        .marks = 2,
        .files = 4,
        .raws = 2,
        .skips = 3,
        .history = 8,
        .turns = 2,
        .high = 2,
        .lists = 2,
        .answers = 2,
        .runs = 3,
    });
    const m = try testing.allocator.create(small);
    defer testing.allocator.destroy(m);
    for (0..300) |seed| {
        try m.init(root_dev, if (seed % 2 == 0) 0 else std.math.maxInt(u64) - 4096, 7);
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var line: u64 = std.math.maxInt(u64) / 2;
        for (0..200) |_| {
            const c = r.uintLessThan(types.Count, m.counts.len + 1);
            const n = edge(r, u64);
            const key: FileKey = .{ .dev = if (r.uintLessThan(u8, 8) == 0) edge(r, u32) else root_dev, .ino = edge(r, u64), .gen = edge(r, u32) };
            const name: types.Entry = .{ .parent = edge(r, u64), .name = if (r.boolean()) .{} else try .of("n") };
            const flow: types.Flow = .{ .src = edge(r, u128), .sport = edge(r, u16), .dst = edge(r, u128), .dport = edge(r, u16) };
            const op = r.enumValue(types.NameOp);
            switch (r.uintLessThan(u8, 24)) {
                0...9 => m.report(.{ .count = c, .n = n, .pser = edge(r, u64), .body = switch (r.uintLessThan(u8, 13)) {
                    0 => .{ .fork = .{ .child = edge(r, u64), .thread = r.boolean() } },
                    1 => .exit,
                    2 => .{ .touch = .{ .target = edge(r, u64) } },
                    3, 4 => .{ .name = .{ .op = op, .file = key, .tid = edge(r, u32), .entry = name, .old = if (r.boolean()) name else null } },
                    5 => .{ .setattr = .{ .file = key, .tid = edge(r, u32), .mode = edge(r, u16), .size = edge(r, u64) } },
                    6, 7 => .{ .write = .{ .file = key, .tid = edge(r, u32), .may = r.boolean() } },
                    8 => .{ .sync = .{ .file = key, .next_tid = edge(r, u32), .head = edge(r, u64) } },
                    9 => .{ .blkwrite = .{ .offset = edge(r, u64), .len = edge(r, u64) } },
                    10 => .{ .tcp_syn = .{ .flow = flow, .isn = edge(r, u32) } },
                    11 => .{ .udp_send = .{ .flow = flow } },
                    else => .{ .egress = .{ .proto = r.enumValue(types.Proto), .flow = flow, .isn = edge(r, u32), .original_sport = edge(r, u16) } },
                } }) catch {},
                10, 11, 12 => {
                    var f: FileFact = .{ .op = r.enumValue(types.FileOp), .file = if (r.uintLessThan(u8, 5) == 0) null else key, .what = @bitCast(r.int(u8) & 15), .mode = edge(r, u16), .size = edge(r, u64), .entry = name, .old = name, .metadata = r.boolean() };
                    for (&f.ranges) |*b| b.* = .{ .start = edge(r, u64), .len = edge(r, u64) };
                    f.range_count = r.uintLessThan(u8, types.limits.ranges_per_fact + 1);
                    m.fact(c, edge(r, u32), line, &f) catch {};
                    line += 1;
                },
                13, 14 => m.applied(c, edge(r, u32)) catch {},
                15, 16 => m.flush(c, n, if (r.boolean()) edge(r, u64) else null, edge(r, u32)) catch {},
                17 => m.delivered(c, edge(r, u32)) catch {},
                18 => m.drained(c, n) catch {},
                19 => m.lost(c, if (r.boolean()) .act else .lifecycle, n, edge(r, u64)) catch {},
                20 => {
                    // A line's place is the helper's own number: it only grows, by the lines dropped too.
                    line += r.uintLessThan(u64, 1000);
                    m.connection(c, n, line, .{ .proto = r.enumValue(types.Proto), .flow = flow, .isn = edge(r, u32), .boundary_n = edge(r, u64) }) catch {};
                    m.mark(.{ .count = c, .drained = n, .boundary = edge(r, u64) }) catch {};
                },
                21 => {
                    const moment: types.Moment = .{ .count = c, .kernel = n, .kernel_at_line = n, .commit = edge(r, u32), .boundary = edge(r, u64) };
                    m.checkpoint(moment) catch {};
                    if (r.uintLessThan(u8, 6) == 0) _ = m.restore(moment, 0, 0) catch {};
                },
                22 => if (r.boolean()) m.procs.launch(3, "C", "value") catch {} else m.forgetBlocks(edge(r, u64), edge(r, u32)),
                else => {
                    if (r.uintLessThan(u8, 10) == 0) m.diskGap(c, edge(r, u32)) catch {};
                    _ = m.decide() catch {};
                    var at = m.untaken();
                    while (m.next(&at)) |_| {}
                    m.took(at);
                    m.letGo() catch {};
                },
            }
        }
        m.finish() catch {};
        _ = m.decide() catch {};
    }
}

/// A value at a limit of its type more often than not.
fn edge(r: std.Random, comptime I: type) I {
    return switch (r.uintLessThan(u8, 8)) {
        0 => 0,
        1 => 1,
        2 => std.math.maxInt(I),
        3 => std.math.maxInt(I) - 1,
        else => r.uintLessThan(I, 12),
    };
}

test "the rest of a write some of whose data landed a commit before is a gap, never a hidden act" {
    for ([_]bool{ false, true }) |let_go| for ([_]bool{ false, true }) |synced| {
        errdefer std.debug.print("facts let go {any}, synced {any}\n", .{ let_go, synced });
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        try w.rep(100, write(notes, 20));
        if (synced) try w.rep(100, .{ .sync = .{ .file = notes, .next_tid = 20, .head = w.n } });
        const part = try w.commitAt(20, 60 * second, &.{ inodeChange(notes, .{ .size = true }, 40960), blocksFact(notes, 40960, 5000, 10) });
        for (0..2) |k| try w.expect(part + k, .{ .matched = run_a });
        if (let_go) try w.take(&tally);
        // A sync leaves nothing of what was written before it.
        const rest = try w.commitAt(21, 90 * second, &.{ inodeChange(notes, .{ .size = true }, 81920), blocksFact(notes, 81920, 5010, 10) });
        for (0..2) |k| try w.expect(rest + k, .{ .unattributed = if (synced) .no_report else .gap });
        if (let_go) try w.take(&tally);
        // Nor of a time or a mode, which no data that lands changes, nor of what lands after its minute.
        const other = try w.commitAt(22, 100 * second, &.{ inodeChange(notes, .{ .mtime = true }, 81920), inodeChange(notes, .{ .mode = true }, 81920) });
        const late = try w.commitAt(23, 121 * second, &.{blocksFact(notes, 122880, 5020, 10)});
        for ([_]u64{ other, other + 1, late }) |i| try w.expect(i, .{ .unattributed = .no_report });
    };
}

test "data written in place is dated by its landing, however late the next commit comes" {
    for ([_]bool{ false, true }) |late| {
        var w = try W.init();
        defer w.deinit();
        const c = w.m.count();
        // A writes over a page in a transaction another program's sync commits at once.
        try w.rep(100, write(notes, 20));
        try w.expect(try w.commitAt(20, 100 * second, &.{inodeChange(notes, .{ .mtime = true }, 9000)}), .{ .matched = run_a });
        // It is written back, which asks for no transaction, and the next one commits five minutes later.
        const at = w.m.nextFact();
        w.m.landsAt(if (late) 161 * second else 133 * second);
        try w.m.fact(c, 0, w.line, &wfact(notes, 5000));
        // Data that lands later in the same time is no later for that, and a commit's own facts have its time.
        w.m.landsAt(390 * second);
        try w.m.fact(c, 0, w.line + 1, &wfact(notes, 5007));
        try w.m.fact(c, 21, w.line + 2, &blocksFact(notes, 9000, 5000, 3));
        w.line += 3;
        try w.m.applied(c, 21);
        try w.m.flush(c, w.n, 400 * second, 21);
        try w.m.delivered(c, 21);
        _ = try w.m.decide();
        for (0..2) |k| try w.expect(at + k, if (late) hidden_said else .{ .matched = run_a });
        try w.expect(at + 2, hidden_said);
        // The next commit has none of that time.
        try w.rep(100, write(notes, 22));
        _ = try w.commitAt(22, 410 * second, &.{inodeChange(notes, .{ .mtime = true }, 9000)});
        try w.m.commitTimed(c, 23, 480 * second, w.n, w.line, &.{wfact(notes, 5000)});
        try w.m.delivered(c, 23);
        _ = try w.m.decide();
        try w.expect(at + 4, hidden_said);
    }
}

test "a size set inside a block accounts for the one block the kernel zeroes the rest of" {
    var w = try W.init();
    defer w.deinit();
    const old: FileKey = .{ .dev = root_dev, .ino = 1002, .gen = 1 };
    // Cut to 1,000 bytes, the rest of its first block is zeroed; made longer from there, that block is zeroed
    // past its old end. Each is on the disk before the commit.
    for ([_]u64{ 1000, 1 << 20 }, 0..) |size, i| {
        const tid: types.Tid = @intCast(20 + 10 * i);
        try w.rep(100, .{ .setattr = .{ .file = notes, .tid = tid, .size = size } });
        const at = try w.commitAt(tid, (30 + 200 * i) * second, &.{ wfact(notes, 5000), inodeChange(notes, truncated, size), blocksFact(notes, size, 5000, 1) });
        for (0..3) |k| try w.expect(at + k, .{ .matched = run_a });
    }
    // No more than the one block, nor beside a cut to nothing, a mode, or a size set in another transaction.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 40, .size = 5000 } });
    try w.rep(100, .{ .setattr = .{ .file = old, .tid = 40, .size = 0 } });
    var two = wfact(notes, 5000);
    two.ranges[0].len = 2;
    const more = try w.commitAt(40, 600 * second, &.{ two, inodeChange(notes, truncated, 5000), wfact(old, 7000), inodeChange(old, truncated, 0) });
    try w.expect(more, gap_said);
    try w.expect(more + 2, hidden_said);
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 41, .mode = 0o600 } });
    const other = try w.commitAt(41, 605 * second, &.{wfact(notes, 5000)});
    try w.expect(other, hidden_said);
    // Another run's data in that block, or beside it, is not told from it.
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 42, .size = 1000 } });
    try w.rep(200, write(notes, 42));
    try w.expect(try w.commitAt(42, 610 * second, &.{ wfact(notes, 5000), inodeChange(notes, truncated, 1000) }), .{ .unattributed = .several_runs });
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 43, .size = 900 } });
    try w.rep(200, write(notes, 43));
    try w.expect(try w.commitAt(43, 615 * second, &.{ two, inodeChange(notes, truncated, 900) }), gap_said);
}

const Cut = enum { cut, cut_in_its_transaction, before_it, removed };

test "a cut and a last name removed leave nothing of a write to land, but for one after the cut" {
    for ([_]bool{ false, true }) |let_go| for (std.enums.values(Cut)) |how| {
        errdefer std.debug.print("facts let go {any}, {t}\n", .{ let_go, how });
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const log: FileKey = .{ .dev = root_dev, .ino = 1002, .gen = 1 };
        const name = try entry(500, "build.log");
        const none: FileFact = .{ .op = .change, .file = log, .what = .{ .blocks = true }, .mode = 0o644 };
        const cut: Body = .{ .setattr = .{ .file = log, .tid = if (how == .cut) 21 else 20, .size = 0 } };
        try w.rep(100, .{ .name = .{ .op = .create, .file = log, .tid = 19, .entry = name } });
        _ = try w.commitAt(19, 30 * second, &.{.{ .op = .create, .file = log, .mode = 0o644, .entry = name }});
        if (how == .before_it) try w.rep(100, cut);
        try w.rep(100, write(log, 20));
        if (how == .cut_in_its_transaction) try w.rep(100, cut);
        if (how == .cut or how == .removed) _ = try w.commitAt(20, 60 * second, &.{ inodeChange(log, .{ .size = true }, 40960), blocksFact(log, 40960, 5000, 10) });
        if (let_go) try w.take(&tally);
        switch (how) {
            .cut => {
                try w.rep(100, cut);
                _ = try w.commitAt(21, 70 * second, &.{ inodeChange(log, truncated, 0), none });
            },
            .cut_in_its_transaction => _ = try w.commitAt(20, 60 * second, &.{ inodeChange(log, truncated, 0), none }),
            // What was written after the cut lands, but for the rest of it.
            .before_it => {
                _ = try w.commitAt(20, 60 * second, &.{ inodeChange(log, truncated, 0), none });
                if (let_go) try w.take(&tally);
                const first = try w.commitAt(21, 70 * second, &.{ inodeChange(log, .{ .size = true }, 40960), blocksFact(log, 40960, 5000, 10) });
                for (0..2) |k| try w.expect(first + k, .{ .matched = run_a });
            },
            // The file is held open, with no name left.
            .removed => {
                try w.rep(100, .{ .name = .{ .op = .unlink, .file = log, .tid = 21, .entry = name } });
                _ = try w.commitAt(21, 70 * second, &.{.{ .op = .unlink, .file = log, .entry = name }});
            },
        }
        if (let_go) try w.take(&tally);
        const rest = try w.commitAt(22, 80 * second, &.{ inodeChange(log, .{ .size = true }, 81920), blocksFact(log, 81920, 5010, 10) });
        for (0..2) |k| try w.expect(rest + k, .{ .unattributed = if (how == .before_it) .gap else .no_report });
    };
}

test "a write let go for room after a fact leaves what could have landed before it a gap" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 12, .commits = 8, .raws = 2, .skips = 4 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    // A file is written in 20, whose first part lands with it, and again in 24. Sockets fill the table then.
    try m.report(.{ .count = 0, .n = 0, .pser = 100, .body = write(notes, 20) });
    try m.report(.{ .count = 0, .n = 1, .pser = 100, .body = .{ .sync = .{ .file = notes, .next_tid = 24, .head = 1 } } });
    try m.commit(0, 20, 2, 1, &.{wfact(notes, 5000)});
    try m.report(.{ .count = 0, .n = 2, .pser = 100, .body = write(notes, 24) });
    try m.drained(0, 3);
    // The rest lands in 22, and is decided once the writes are gone.
    const rest = m.nextFact();
    try m.commit(0, 22, 4, 2, &.{wfact(notes, 5001)});
    try m.delivered(0, 20);
    for (3..15) |n| try m.report(.{ .count = 0, .n = n, .pser = 100, .body = .{ .tcp_syn = .{ .flow = .{ .dst = 9, .dport = 443 }, .isn = @intCast(n) } } });
    for (0..3) |_| {
        _ = try m.decide();
        var at = m.untaken();
        while (m.next(&at)) |_| {}
        m.took(at);
        try m.letGo();
    }
    try m.drained(0, 15);
    try m.delivered(0, 22);
    _ = try m.decide();
    try testing.expectEqual(gap_said, m.ofFact(rest).?);
}

test "the rest of a write of a file that lost its place is a gap, and of a file made since nothing is left" {
    const M = match.MatcherSized(.none, .{ .reports = 64, .facts = 32, .commits = 16, .raws = 2, .skips = 4, .files = 1 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    const other: FileKey = .{ .dev = root_dev, .ino = 50, .gen = 1 };
    const since: FileKey = .{ .dev = root_dev, .ino = 51, .gen = 1 };
    // Two files are written, then a third is made in the open and written in hiding.
    try m.report(.{ .count = 0, .n = 0, .pser = 100, .body = write(notes, 20) });
    try m.report(.{ .count = 0, .n = 1, .pser = 100, .body = write(other, 20) });
    try m.report(.{ .count = 0, .n = 2, .pser = 100, .body = .{ .name = .{ .op = .create, .file = since, .tid = 21, .entry = try entry(500, "s") } } });
    // The second is synced, which brings no data of the first.
    try m.report(.{ .count = 0, .n = 3, .pser = 100, .body = .{ .sync = .{ .file = other, .next_tid = 20, .head = 3 } } });
    const facts = [_][]const FileFact{
        &.{ wfact(notes, 5000), wfact(other, 6000) },
        &.{ .{ .op = .create, .file = since, .mode = 0o644, .entry = try entry(500, "s") }, wfact(notes, 5001) },
        &.{wfact(notes, 5002)},
        &.{},
        &.{wfact(since, 7000)},
    };
    var line: u64 = 1;
    for (facts, 20..) |of, tid| {
        try m.commit(0, @intCast(tid), 4, line, of);
        line += of.len;
        try m.drained(0, 4);
        try m.delivered(0, @intCast(tid));
        _ = try m.decide();
        var at = m.untaken();
        while (m.next(&at)) |said| switch (said) {
            .fact => |f| switch (f.line) {
                4, 5 => try testing.expectEqual(gap_said, f.opinion),
                6 => try testing.expectEqual(hidden_said, f.opinion),
                else => {},
            },
            .report => {},
        };
        m.took(at);
        try m.letGo();
    }
}

test "no write is called a lie once one of its file was let go for room, also when the file lost its place" {
    const M = match.MatcherSized(.none, .{ .reports = 16, .facts = 12, .commits = 8, .raws = 2, .skips = 4, .files = 1 });
    const m = try testing.allocator.create(M);
    defer testing.allocator.destroy(m);
    try m.init(root_dev, vda_offset, 7);
    const other: FileKey = .{ .dev = root_dev, .ino = 50, .gen = 1 };
    const Go = struct {
        fn on(x: *M) !void {
            _ = try x.decide();
            var at = x.untaken();
            while (x.next(&at)) |_| {}
            x.took(at);
            try x.letGo();
        }
    };
    // A write of one file is let go for the sockets that fill the table.
    try m.report(.{ .count = 0, .n = 0, .pser = 100, .body = write(notes, 20) });
    for (1..14) |n| try m.report(.{ .count = 0, .n = n, .pser = 100, .body = .{ .tcp_syn = .{ .flow = .{ .dst = 9, .dport = 443 }, .isn = @intCast(n) } } });
    try m.commit(0, 20, 14, 1, &.{});
    try m.drained(0, 14);
    try m.delivered(0, 20);
    for (0..2) |_| try Go.on(m);
    // Another file takes its place, and it takes one again. Then it is written and synced with nothing to show.
    for ([_]FileKey{ other, notes }, 21..) |file, tid| {
        try m.commit(0, @intCast(tid), 14, tid - 20, &.{inodeChange(file, .{ .mode = true }, 1)});
        try m.delivered(0, @intCast(tid));
        for (0..2) |_| try Go.on(m);
    }
    const again = m.nextReport();
    try m.report(.{ .count = 0, .n = 14, .pser = 100, .body = write(notes, 30) });
    try m.report(.{ .count = 0, .n = 15, .pser = 100, .body = .{ .sync = .{ .file = notes, .next_tid = 30, .head = 15 } } });
    try m.commit(0, 30, 16, 3, &.{inodeChange(notes, .{ .mode = true }, 1)});
    try m.drained(0, 16);
    try m.delivered(0, 30);
    _ = try m.decide();
    try testing.expectEqual(ReportOpinion{ .none = .kernel_gap }, m.ofReport(again).?);
}

test "after a restore, a report of a transaction the checkpoint holds leaves nothing to land" {
    var w = try W.init();
    defer w.deinit();
    _ = try w.commitAt(20, 100 * second, &.{});
    try restoreTo(&w, try checkpointNow(&w, 20, 20), 20);
    // The write names the transaction that last changed the file, from before the checkpoint.
    try w.rep(100, write(notes, 20));
    _ = try w.commitAt(21, 5 * second, &.{});
    try w.expect(try w.commitAt(40, 70 * second, &.{wfact(notes, 5000)}), hidden_said);
}

test "the rest of a file copied up is a gap: its making stands for the write no report says" {
    for ([_]bool{ false, true }) |let_go| {
        var w = try W.init();
        defer w.deinit();
        var tally: Tally = .{};
        const image: FileKey = .{ .dev = root_dev, .ino = 1002, .gen = 1 };
        const name = try entry(500, "#1a");
        try w.rep(100, .{ .name = .{ .op = .create, .file = image, .tid = 19, .entry = name } });
        const made = try w.commitAt(19, 30 * second, &.{
            .{ .op = .create, .file = image, .mode = 0o644, .entry = name },
            blocksFact(image, 40960, 5000, 10),
        });
        for (0..2) |k| try w.expect(made + k, .{ .matched = run_a });
        if (let_go) try w.take(&tally);
        const rest = try w.commitAt(20, 35 * second, &.{ inodeChange(image, .{ .size = true }, 81920), blocksFact(image, 81920, 5010, 10) });
        for (0..2) |k| try w.expect(rest + k, .{ .unattributed = .gap });
        if (let_go) try w.take(&tally);
        const late = try w.commitAt(22, 91 * second, &.{blocksFact(image, 122880, 5020, 10)});
        try w.expect(late, .{ .unattributed = .no_report });
    }
}
