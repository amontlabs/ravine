//! The held-request table against the invariants of the protocol model
//! (`research/2026-12-08-holds-and-unlisted-hosts-tla/`): fixed cases for each, and random
//! histories checked after every step.

const std = @import("std");
const hold = @import("../hold.zig");
const testing = std.testing;

const Table = hold.Table;
const Waiter = hold.Waiter;
const Fingerprint = hold.Fingerprint;

/// The rules in force, as the test sets them: a host denied, a host listed, anything else held.
const Rules = struct {
    denied: [4]?[]const u8 = @splat(null),
    /// Held by a rule of its own, listed or not.
    held_rule: [4]?[]const u8 = @splat(null),
    listed: [4]?[]const u8 = @splat(null),
    /// What the engine was told.
    held_n: usize = 0,
    /// How many times the engine was told a yes was spent.
    spent_told: usize = 0,
    /// The copies the engine was told last.
    copies: u16 = 0,
    /// What the engine was told, in order: 'h' for held, 's' for spent.
    told: [16]u8 = @splat(0),
    told_n: usize = 0,

    fn tell(r: *Rules, what: u8) void {
        if (r.told_n < r.told.len) r.told[r.told_n] = what;
        r.told_n += 1;
    }
    fn toldSoFar(r: *const Rules) []const u8 {
        return r.told[0..@min(r.told_n, r.told.len)];
    }

    fn has(list: []const ?[]const u8, host: []const u8) bool {
        for (list) |h| if (h) |x| if (std.mem.eql(u8, x, host)) return true;
        return false;
    }

    fn action(r: *const Rules, host: []const u8) hold.Action {
        if (has(&r.denied, host)) return .deny;
        if (has(&r.held_rule, host)) return .hold;
        if (has(&r.listed, host)) return .allow;
        return .hold;
    }

    fn hooks(r: *Rules) hold.Hooks {
        return .{ .ctx = r, .held = held, .spent = spent, .decide = decide };
    }
    fn held(ctx: *anyopaque, _: *const Fingerprint, copies: u16) void {
        const r: *Rules = @ptrCast(@alignCast(ctx));
        r.held_n += 1;
        r.copies = copies;
        r.tell('h');
    }
    fn spent(ctx: *anyopaque, key: hold.Key, gen: u32) void {
        const r: *Rules = @ptrCast(@alignCast(ctx));
        _ = key;
        _ = gen;
        r.spent_told += 1;
        r.tell('s');
    }
    fn decide(ctx: *anyopaque, fp: *const Fingerprint) ?hold.Action {
        const r: *Rules = @ptrCast(@alignCast(ctx));
        return r.action(fp.host());
    }
    fn deinit(r: *Rules) void {
        r.* = undefined;
    }
};

fn never(_: void) bool {
    return false;
}
fn always(_: void) bool {
    return true;
}
fn flag(b: bool) bool {
    return b;
}

/// A slot neither parked nor carrying a released request's yes.
fn freeSlot(live: []const bool, carried: []const ?hold.Yes) ?usize {
    for (live, carried, 0..) |l, cy, i| if (!l and cy == null) return i;
    return null;
}

fn request(host: []const u8, body: []const u8) Fingerprint {
    return Fingerprint.ofRequest(host, "POST", "/v1/upload", hold.bodyHash(body));
}

/// The requests random histories make: two hosts, two bodies each.
const model_hosts = [_][]const u8{ "h1.example", "h2.example" };
const model_bodies = [_][]const u8{ "b1", "b2" };

fn modelFp(i: usize) Fingerprint {
    return request(model_hosts[i / 2], model_bodies[i % 2]);
}

/// The laws of the protocol model (`HoldsAndUnlistedHosts.tla`) a history must keep.
const Law = enum {
    no_unlisted_upstream,
    deny_always_wins,
    approval_binds_exact_body,
    yes_spent_once,
    answer_version_fence,
    always_deny_no_upstream,
    every_hold_ends,
    policy_converges,
    yes_never_lost,
    no_fault_progress,
};

/// Checks the laws on what a history does: each forward, each hold that should have ended, and
/// what is left once it settles. A law broken is recorded, so a planted history shows that each
/// one is checked.
const Laws = struct {
    broken: std.EnumSet(Law) = .empty,
    /// Requests forwarded by a yes, per (fingerprint, generation).
    forwarded: [4][8]u8 = @splat(@splat(0)),
    /// Fingerprints with a parked copy you answered with a yes, not yet forwarded.
    owed: [4]bool = @splat(false),

    /// A request of fingerprint `fi` goes upstream carrying `yes`, while the rules in force give
    /// its host `action`, the helper holds rule version `version`, and `always_denied` says an
    /// Always deny of yours on its host is in force.
    fn forward(l: *Laws, fi: usize, yes: ?hold.Yes, action: hold.Action, always_denied: bool, version: u64) void {
        switch (action) {
            .deny => l.broken.insert(.deny_always_wins),
            .allow, .hold => {},
        }
        if (always_denied) l.broken.insert(.always_deny_no_upstream);
        if (yes) |y| {
            if (!std.mem.eql(u8, &y.key, &modelFp(fi).key)) l.broken.insert(.approval_binds_exact_body);
            if (version < y.version) l.broken.insert(.answer_version_fence);
            const n = &l.forwarded[fi][@min(y.gen, 7)];
            n.* += 1;
            if (n.* > 1) l.broken.insert(.yes_spent_once);
        } else switch (action) {
            .allow => {},
            .deny, .hold => l.broken.insert(.no_unlisted_upstream),
        }
        l.owed[fi] = false;
    }
    /// A parked request's limit passed or its program left: `ended` says its hold is over.
    fn holdEnded(l: *Laws, ended: bool) void {
        if (!ended) l.broken.insert(.every_hold_ends);
    }
    /// An Allow once is still spent, kept for the next copy, waiting, or carried.
    fn yesKept(l: *Laws, kept: bool) void {
        if (!kept) l.broken.insert(.yes_never_lost);
    }
    /// Once the newest version reached the helper, it holds it and no answer waits.
    fn settled(l: *Laws, version: u64, issued: u64, pending: usize) void {
        if (version != issued or pending != 0) l.broken.insert(.policy_converges);
    }
    /// The table let a request go with a yes while the rules in force give its host `action`.
    fn released(l: *Laws, action: hold.Action) void {
        switch (action) {
            .deny => l.broken.insert(.deny_always_wins),
            .allow, .hold => {},
        }
    }
    /// You answered fingerprint `fi` with a yes while a copy of it was parked, with no fault.
    fn answeredParked(l: *Laws, fi: usize) void {
        l.owed[fi] = true;
    }
    /// With no fault, every parked request answered with a yes is forwarded.
    fn progressed(l: *Laws) void {
        for (l.owed) |o| if (o) l.broken.insert(.no_fault_progress);
    }
    /// Fails with the first law broken, named.
    fn check(l: *const Laws) !void {
        var it = l.broken.iterator();
        if (it.next()) |law| return switch (law) {
            .no_unlisted_upstream => error.NoUnlistedUpstream,
            .deny_always_wins => error.DenyAlwaysWins,
            .approval_binds_exact_body => error.ApprovalBindsExactBody,
            .yes_spent_once => error.YesSpentOnce,
            .answer_version_fence => error.AnswerVersionFence,
            .always_deny_no_upstream => error.AlwaysDenyNoUpstream,
            .every_hold_ends => error.EveryHoldEnds,
            .policy_converges => error.PolicyConverges,
            .yes_never_lost => error.YesNeverLost,
            .no_fault_progress => error.NoFaultProgress,
        };
    }
};

const TmpDir = struct {
    buf: [256]u8 = undefined,
    path: [:0]const u8 = undefined,

    fn make(d: *TmpDir, name: []const u8) !void {
        var rnd: [6]u8 = undefined;
        @import("../net.zig").entropy(&rnd);
        d.path = try std.mem.printSentinel(&d.buf, "/tmp/ravine-hold-{s}-{x}", .{ name, rnd }, 0);
        if (std.c.mkdir(d.path.ptr, 0o700) != 0) return error.MkdirFailed;
    }
    fn remove(d: *const TmpDir) void {
        var p: [300]u8 = undefined;
        for ([_][]const u8{ hold.log_name, hold.log_name ++ ".new" }) |n| {
            const f = std.mem.printSentinel(&p, "{s}/{s}", .{ d.path, n }, 0) catch continue;
            _ = std.c.unlink(f.ptr);
        }
        _ = std.c.rmdir(d.path.ptr);
    }
};

test "only the exact body a yes was given for passes: a copy with another body under the same request id stays held" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    // Two copies of one call, same client request id, different bodies: two fingerprints.
    var a: Waiter = .{ .fp = request("new.example", "{\"amount\":1}") };
    var b: Waiter = .{ .fp = request("new.example", "{\"amount\":1000}") };
    try testing.expect(!std.mem.eql(u8, &a.fp.key, &b.fp.key));
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&a, .hold));
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&b, .hold));
    try testing.expectEqual(@as(usize, 2), rules.held_n);
    // Allow once on a's line.
    try testing.expectEqual(Table.Applied.applied, try t.answer(.{ .key = a.fp.key, .gen = 1, .answer = .once, .version = 1 }));
    const oa = t.wait(&a, hold.monotonicMs() + 1000, {}, never, 10);
    try testing.expect(std.mem.eql(u8, &oa.go.?.key, &a.fp.key));
    // b is still held, and ends at the limit.
    try testing.expect(t.parked(&b));
    try testing.expectEqual(hold.Outcome{ .refuse = .limit }, t.wait(&b, hold.monotonicMs() + 20, {}, never, 5));
}

test "a hold ends at Ravine's limit and when the program leaves; a late yes then lets the next exact copy pass, once" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    var w: Waiter = .{ .fp = request("new.example", "x") };
    _ = try t.admit(&w, .hold);
    try testing.expectEqual(hold.Outcome{ .refuse = .limit }, t.wait(&w, hold.monotonicMs() + 20, {}, never, 5));
    var gone: Waiter = .{ .fp = request("new.example", "x") };
    _ = try t.admit(&gone, .hold);
    try testing.expectEqual(hold.Outcome{ .refuse = .closed }, t.wait(&gone, hold.monotonicMs() + 5000, {}, always, 5));
    try testing.expectEqual(@as(usize, 0), t.counts().parked);
    // The yes comes late: kept for the next exact copy.
    _ = try t.answer(.{ .key = w.fp.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(@as(usize, 1), t.counts().late);
    // Another body is not that copy: it is held again.
    var other: Waiter = .{ .fp = request("new.example", "y") };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&other, .hold));
    t.endAll();
    var copy: Waiter = .{ .fp = request("new.example", "x") };
    const got = try t.admit(&copy, .hold);
    _ = try t.spend(got.go.?);
    // Once: the copy after is held.
    var again: Waiter = .{ .fp = request("new.example", "x") };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&again, .hold));
    t.endAll();
    try testing.expectEqual(@as(usize, 1), rules.spent_told);
}

test "a deny rule wins at release and on a late yes, and uses the yes up" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    var w: Waiter = .{ .fp = request("new.example", "x") };
    _ = try t.admit(&w, .hold);
    // A deny rule comes in force without a new version reaching the table first: the recheck at
    // release still refuses.
    rules.denied[0] = "new.example";
    _ = try t.answer(.{ .key = w.fp.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(hold.Outcome{ .refuse = .rule }, t.wait(&w, hold.monotonicMs() + 1000, {}, never, 5));
    try testing.expect(t.spentYes(w.fp.key, 1));
    // A late yes a denied copy matches is used up too.
    rules.denied[0] = null;
    _ = try t.answer(.{ .key = w.fp.key, .gen = 2, .answer = .once, .version = 1 });
    try testing.expectEqual(@as(usize, 1), t.counts().late);
    var copy: Waiter = .{ .fp = w.fp };
    try testing.expectEqual(hold.Admitted{ .refuse = .rule }, try t.admit(&copy, .deny));
    try testing.expectEqual(@as(usize, 0), t.counts().late);
    try testing.expect(t.spentYes(w.fp.key, 2));
}

test "an answer waits until the helper holds its rule version, and a new version decides every parked request again" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    var w: Waiter = .{ .fp = Fingerprint.ofConnection("new.example", 443) };
    var other: Waiter = .{ .fp = Fingerprint.ofConnection("other.example", 443) };
    var third: Waiter = .{ .fp = Fingerprint.ofConnection("noisy.example", 443) };
    _ = try t.admit(&w, .hold);
    _ = try t.admit(&other, .hold);
    _ = try t.admit(&third, .hold);
    // Allow & add, given under version 2, reaches the helper before version 2 does.
    try testing.expectEqual(Table.Applied.waiting, try t.answer(.{ .key = w.fp.key, .gen = 1, .answer = .add, .version = 2 }));
    try testing.expect(t.parked(&w));
    // Version 2 lists new.example and denies noisy.example.
    rules.listed[0] = "new.example";
    rules.denied[0] = "noisy.example";
    try t.applyVersion(2);
    // The new rule lets the request go; the yes then finds nothing parked and is spent.
    try testing.expectEqual(hold.Outcome{ .go = null }, t.wait(&w, hold.monotonicMs() + 100, {}, never, 5));
    try testing.expect(t.spentYes(w.fp.key, 1));
    try testing.expectEqual(hold.Outcome{ .refuse = .rule }, t.wait(&third, hold.monotonicMs() + 100, {}, never, 5));
    try testing.expect(t.parked(&other));
    t.endAll();
    try testing.expectEqual(hold.Outcome{ .refuse = .stopped }, t.wait(&other, hold.monotonicMs() + 100, {}, never, 5));
}

test "a yes lets pass only the newest parked copy; the others end" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    var first: Waiter = .{ .fp = request("new.example", "x") };
    _ = try t.admit(&first, .hold);
    var pause: std.c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
    _ = std.c.nanosleep(&pause, null);
    var second: Waiter = .{ .fp = request("new.example", "x") };
    _ = try t.admit(&second, .hold);
    _ = try t.answer(.{ .key = first.fp.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(hold.Outcome{ .refuse = .other_copy }, first.outcome.?);
    try testing.expect(second.outcome.?.go != null);
}

test "a yes given back goes to the next exact copy, or is spent when the host is listed now" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("new.example", "x");
    const y: hold.Yes = .{ .key = fp.key, .gen = 1, .version = 1 };
    try t.giveBack(y, &fp);
    try testing.expectEqual(@as(usize, 1), t.counts().late);
    var copy: Waiter = .{ .fp = fp };
    const got = try t.admit(&copy, .hold);
    try testing.expectEqual(@as(u32, 1), got.go.?.gen);
    rules.listed[0] = "new.example";
    try t.giveBack(got.go.?, &fp);
    try testing.expect(t.spentYes(fp.key, 1));
    try testing.expectEqual(@as(usize, 0), t.counts().late);
}

test "YesSpentOnce and YesNeverLost across a helper crash: the log keeps spent yeses, late yeses and answers not yet used" {
    var dir: TmpDir = .{};
    try dir.make("crash");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    const spent_fp = request("a.example", "1");
    const late_fp = request("b.example", "2");
    const released_fp = request("c.example", "3");
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        // a: answered, released, spent before forwarding.
        var a: Waiter = .{ .fp = spent_fp };
        _ = try t.admit(&a, .hold);
        _ = try t.answer(.{ .key = spent_fp.key, .gen = 1, .answer = .once, .version = 1 });
        _ = try t.spend(a.outcome.?.go.?);
        // b: answered after its hold ended: a late yes.
        _ = try t.answer(.{ .key = late_fp.key, .gen = 1, .answer = .once, .version = 1 });
        // c: answered and released, and the helper crashes before it is forwarded.
        var cw: Waiter = .{ .fp = released_fp };
        _ = try t.admit(&cw, .hold);
        _ = try t.answer(.{ .key = released_fp.key, .gen = 1, .answer = .once, .version = 1 });
        try testing.expect(cw.outcome.?.go != null);
        // An answer under a version the helper does not hold yet.
        _ = try t.answer(.{ .key = late_fp.key, .gen = 2, .answer = .once, .version = 5 });
    }
    // The helper starts again.
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    // The spent yes is still spent: resent, it forwards nothing and is confirmed again.
    try testing.expectEqual(Table.Applied.spent, try t.answer(.{ .key = spent_fp.key, .gen = 1, .answer = .once, .version = 1 }));
    var again: Waiter = .{ .fp = spent_fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&again, .hold));
    t.endAll();
    // The late yes and the yes the crash cut short both let their next copy through.
    var b: Waiter = .{ .fp = late_fp };
    try testing.expect((try t.admit(&b, .hold)).go != null);
    var cw: Waiter = .{ .fp = released_fp };
    try testing.expect((try t.admit(&cw, .hold)).go != null);
    // The answer under version 5 still waits for it.
    try testing.expectEqual(@as(usize, 1), t.counts().pending);
}

// A random history of requests, answers, rule versions, limits and crashes, checked after every
// step against the model's safety invariants, and at the end against `YesNeverLost`.
/// What the relay does with the requests the table lets go, with faults planted in it: each
/// breaks a law the relay keeps.
const RelayFaults = struct {
    /// Forwards a released request a second time, its yes not spent again.
    forward_twice: bool = false,
    /// Forwards a parked request as if it were let go.
    forward_parked: bool = false,
    /// Forwards a released request's yes with another body.
    forward_other_body: bool = false,
    /// Forwards a released request without deciding it again.
    skip_deny_check: bool = false,
};

const Planted = struct { table: hold.Faults = .{}, relay: RelayFaults = .{} };

/// Sees what parked requests ended with. A yes the table lets go is checked against the rules
/// at once (`DenyAlwaysWins` at release), then carried until the history forwards it or gives
/// it back; a go without a yes is forwarded at once, as the relay would.
fn collect(waiters: []Waiter, waiter_fp: []const usize, live: []bool, carried: []?hold.Yes, carried_fp: []usize, laws: *Laws, rules: *const Rules, version: u64) void {
    for (waiters, 0..) |*w, s| if (live[s]) if (w.outcome) |outcome| {
        live[s] = false;
        const fi = waiter_fp[s];
        const action = rules.action(model_hosts[fi / 2]);
        switch (outcome) {
            .go => |y| if (y) |yes| {
                laws.released(action);
                carried[s] = yes;
                carried_fp[s] = fi;
            } else laws.forward(fi, null, action, rules.denied[fi / 2] != null, version),
            .refuse => {},
        }
    };
}

/// What happens at one step of a random history; arriving and answering come twice as often.
const Step = enum { arrive, arrive_too, answer, answer_too, version, rule, end, forward, crash };

/// One random history from `seed`, with `planted` faults: the laws it broke.
fn history(dir: *TmpDir, seed: u64, planted: Planted) !Laws {
    return historyWith(testing.allocator, dir, seed, planted);
}

fn historyWith(gpa: std.mem.Allocator, dir: *TmpDir, seed: u64, planted: Planted) !Laws {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var rules: Rules = .{};
    defer rules.deinit();
    var laws: Laws = .{};
    // The log is the helper's for one computer: a new history starts from none.
    dir.remove();
    if (std.c.mkdir(dir.path.ptr, 0o700) != 0) return error.MkdirFailed;
    var t = try Table.init(gpa, rules.hooks(), 1, dir.path);
    defer t.deinit();
    var faults = planted.table;
    faults.unflushed = true;
    t.faults = faults;
    var version: u64 = 1;
    var issued: u64 = 1;
    var waiters: [6]Waiter = undefined;
    var waiter_fp: [6]usize = @splat(0);
    var live: [6]bool = @splat(false);
    // Allow once answers given, per (fingerprint, generation), and the next generation.
    var onces: [4][8]bool = @splat(@splat(false));
    var gens: [4]u32 = @splat(1);
    // Released requests still carrying their yes, as the relay would hold them.
    var carried: [6]?hold.Yes = @splat(null);
    var carried_fp: [6]usize = @splat(0);

    var step: usize = 0;
    while (step < 200) : (step += 1) {
        switch (r.enumValue(Step)) {
            // A request arrives.
            .arrive, .arrive_too => if (freeSlot(&live, &carried)) |s| {
                const fi = r.uintLessThan(usize, 4);
                waiters[s] = .{ .fp = modelFp(fi) };
                waiter_fp[s] = fi;
                const action = rules.action(model_hosts[fi / 2]);
                switch (try t.admit(&waiters[s], action)) {
                    .go => |y| if (y) |yes| {
                        carried[s] = yes;
                        carried_fp[s] = fi;
                    } else laws.forward(fi, null, action, rules.denied[fi / 2] != null, t.version),
                    .refuse => {},
                    .parked => live[s] = true,
                }
            },
            // You answer the line of a fingerprint.
            .answer, .answer_too => {
                const fi = r.uintLessThan(usize, 4);
                // Mostly Allow once, so that late yeses and copies meet often.
                const a: hold.Answer = switch (r.uintLessThan(u8, 10)) {
                    0...4 => .once,
                    5, 6 => .deny,
                    7, 8 => .add,
                    else => .always,
                };
                const g = gens[fi];
                gens[fi] += 1;
                if (g >= 8) continue;
                // Allow & add and Always deny change the rules, at a new version.
                switch (a) {
                    .once => onces[fi][g] = true,
                    .deny => {},
                    .add => {
                        issued += 1;
                        rules.listed[fi / 2] = model_hosts[fi / 2];
                    },
                    .always => {
                        issued += 1;
                        rules.denied[fi / 2] = model_hosts[fi / 2];
                    },
                }
                const va = issued;
                _ = try t.answer(.{ .key = modelFp(fi).key, .gen = g, .answer = a, .version = va });
            },
            // A newer version reaches the helper.
            .version => if (version < issued) {
                version += 1;
                try t.applyVersion(version);
            },
            // You add a deny rule outside an ask, or take a rule away.
            .rule => {
                issued += 1;
                switch (r.uintLessThan(u8, 3)) {
                    0 => rules.denied[2 + r.uintLessThan(usize, 2)] = model_hosts[r.uintLessThan(usize, 2)],
                    1 => rules.denied[r.uintLessThan(usize, 4)] = null,
                    else => rules.listed[r.uintLessThan(usize, 2)] = null,
                }
            },
            // A parked request's limit passes, or its program leaves: its hold ends.
            .end => if (std.mem.indexOfScalar(bool, &live, true)) |s| {
                if (planted.relay.forward_parked) {
                    const fi = waiter_fp[s];
                    laws.forward(fi, null, rules.action(model_hosts[fi / 2]), rules.denied[fi / 2] != null, t.version);
                }
                const leave = r.boolean();
                _ = t.wait(&waiters[s], if (leave) hold.monotonicMs() + 1000 else 0, leave, flag, 1);
                laws.holdEnded(waiters[s].outcome != null and !t.parked(&waiters[s]));
            },
            // A released request is forwarded, the relay deciding it again first, or ends
            // without it.
            .forward => for (&carried, 0..) |*cy, s| if (cy.*) |y| {
                const fi = if (planted.relay.forward_other_body) carried_fp[s] ^ 1 else carried_fp[s];
                const host = model_hosts[fi / 2];
                const denied = switch (rules.action(host)) {
                    .deny => !planted.relay.skip_deny_check,
                    .allow, .hold => false,
                };
                if (r.boolean()) {
                    if (denied) {
                        // A deny before forwarding uses the yes up.
                        _ = try t.spend(y);
                    } else if (try t.spend(y) or planted.relay.forward_twice) {
                        // Forwarded only by a yes spent now.
                        laws.forward(fi, y, rules.action(host), rules.denied[fi / 2] != null, t.version);
                        if (planted.relay.forward_twice) break;
                    }
                } else {
                    const fp = modelFp(fi);
                    try t.giveBack(y, &fp);
                }
                cy.* = null;
                break;
            },
            // The helper crashes and starts again: parked requests end, released ones end
            // without their yes being spent, and the table is read back from its log.
            .crash => if (r.uintLessThan(u8, 6) == 0) {
                t.endAll();
                live = @splat(false);
                carried = @splat(null);
                const v = t.version;
                t.deinit();
                t = try Table.init(gpa, rules.hooks(), v, dir.path);
                t.faults = faults;
            },
        }
        collect(&waiters, &waiter_fp, &live, &carried, &carried_fp, &laws, &rules, t.version);
    }
    // The newest version reaches the helper and every hold ends.
    while (version < issued) {
        version += 1;
        try t.applyVersion(version);
    }
    laws.settled(t.version, issued, t.counts().pending);
    collect(&waiters, &waiter_fp, &live, &carried, &carried_fp, &laws, &rules, t.version);
    t.endAll();
    laws.holdEnded(t.counts().parked == 0);
    collect(&waiters, &waiter_fp, &live, &carried, &carried_fp, &laws, &rules, t.version);
    // YesNeverLost: every Allow once given is spent, kept for the next copy, or carried by a
    // released request.
    for (0..4) |fi| for (1..8) |g| if (onces[fi][g]) {
        const key = modelFp(fi).key;
        const gen: u32 = @intCast(g);
        var kept = t.spentYes(key, gen) or t.findLate(key, gen) != null;
        for (carried) |cy| if (cy) |y| {
            kept = kept or (y.gen == gen and std.mem.eql(u8, &y.key, &key));
        };
        laws.yesKept(kept);
    };
    return laws;
}

test "random histories keep every law of the protocol model, through crashes, limits and late versions" {
    const parallel = @import("parallel_test.zig");
    const rounds: usize = 12;
    var next: std.atomic.Value(usize) = .init(0);
    const Runner = struct {
        fn run(_: usize, _: usize, gpa: std.mem.Allocator, next_p: *std.atomic.Value(usize)) anyerror!void {
            var dir: TmpDir = .{};
            try dir.make("model");
            defer dir.remove();
            while (true) {
                const round = next_p.fetchAdd(1, .monotonic);
                if (round >= rounds) return;
                const laws = try historyWith(gpa, &dir, 0x20261208 + round, .{});
                try laws.check();
            }
        }
    };
    try parallel.parallelWorkers(12, rounds, &next, Runner.run);
}

/// One history with no fault, no limit and no deny, from `seed`: every released request is
/// forwarded at once, and every new version reaches the helper at once.
fn progress(seed: u64, faults: hold.Faults) !Laws {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var rules: Rules = .{};
    defer rules.deinit();
    var laws: Laws = .{};
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    t.faults = faults;
    var issued: u64 = 1;
    var waiters: [6]Waiter = undefined;
    var waiter_fp: [6]usize = @splat(0);
    var live: [6]bool = @splat(false);
    var gens: [4]u32 = @splat(1);
    var carried: [6]?hold.Yes = @splat(null);
    var carried_fp: [6]usize = @splat(0);
    var step: usize = 0;
    while (step < 120) : (step += 1) {
        if (r.boolean()) {
            if (freeSlot(&live, &carried)) |s| {
                const fi = r.uintLessThan(usize, 4);
                waiters[s] = .{ .fp = modelFp(fi) };
                waiter_fp[s] = fi;
                const action = rules.action(model_hosts[fi / 2]);
                switch (try t.admit(&waiters[s], action)) {
                    .go => |y| if (y) |yes| {
                        carried[s] = yes;
                        carried_fp[s] = fi;
                    } else laws.forward(fi, null, action, false, t.version),
                    .refuse => {},
                    .parked => live[s] = true,
                }
            }
        } else {
            const fi = r.uintLessThan(usize, 4);
            const g = gens[fi];
            gens[fi] += 1;
            const add = r.uintLessThan(u8, 4) == 0;
            if (add) {
                issued += 1;
                rules.listed[fi / 2] = model_hosts[fi / 2];
            }
            var parked = false;
            for (&waiters, 0..) |*w, s| parked = parked or (live[s] and std.mem.eql(u8, &w.fp.key, &modelFp(fi).key));
            if (parked) laws.answeredParked(fi);
            _ = try t.answer(.{ .key = modelFp(fi).key, .gen = g, .answer = if (add) .add else .once, .version = issued });
            try t.applyVersion(issued);
        }
        collect(&waiters, &waiter_fp, &live, &carried, &carried_fp, &laws, &rules, t.version);
        // Every released request is forwarded at once: its upstream answers.
        for (&carried, 0..) |*cy, s| if (cy.*) |y| {
            const fi = carried_fp[s];
            if (try t.spend(y)) laws.forward(fi, y, rules.action(model_hosts[fi / 2]), false, t.version);
            cy.* = null;
        };
        laws.progressed();
    }
    t.endAll();
    return laws;
}

test "with no fault, no limit and no deny, every parked request you answer with a yes is forwarded (NoFaultProgress)" {
    for (0..12) |round| {
        const laws = try progress(0x20261209 + round, .{});
        try laws.check();
    }
}

test "each law reports a history whose table or relay was planted with a fault that breaks it" {
    const parallel = @import("parallel_test.zig");
    const cases = [_]struct { law: Law, planted: Planted }{
        .{ .law = .answer_version_fence, .planted = .{ .table = .{ .ignore_version = true } } },
        .{ .law = .deny_always_wins, .planted = .{ .table = .{ .release_under_deny = true } } },
        .{ .law = .every_hold_ends, .planted = .{ .table = .{ .keep_parked = true } } },
        .{ .law = .yes_never_lost, .planted = .{ .table = .{ .forget_late = true } } },
        .{ .law = .policy_converges, .planted = .{ .table = .{ .stale_version = true } } },
        .{ .law = .yes_spent_once, .planted = .{ .relay = .{ .forward_twice = true } } },
        .{ .law = .no_unlisted_upstream, .planted = .{ .relay = .{ .forward_parked = true } } },
        .{ .law = .approval_binds_exact_body, .planted = .{ .relay = .{ .forward_other_body = true } } },
        .{ .law = .always_deny_no_upstream, .planted = .{ .relay = .{ .skip_deny_check = true } } },
    };
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = struct {
        cases: []const @TypeOf(cases[0]),
        next: *std.atomic.Value(usize),
    };
    const Runner = struct {
        fn run(_: usize, _: usize, gpa: std.mem.Allocator, ctx: Ctx) anyerror!void {
            var dir: TmpDir = .{};
            try dir.make("planted");
            defer dir.remove();
            while (true) {
                const idx = ctx.next.fetchAdd(1, .monotonic);
                if (idx >= ctx.cases.len + 1) return;
                if (idx == ctx.cases.len) {
                    var found = false;
                    for (0..12) |round| {
                        const laws = try progress(0x20261209 + round, .{ .hold_released = true });
                        if (laws.broken.contains(.no_fault_progress)) {
                            found = true;
                            break;
                        }
                    }
                    try testing.expect(found);
                } else {
                    const case = ctx.cases[idx];
                    var found = false;
                    for (0..12) |round| {
                        const laws = try historyWith(gpa, &dir, 0x20261208 + round, case.planted);
                        if (laws.broken.contains(case.law)) {
                            found = true;
                            break;
                        }
                    }
                    try testing.expect(found);
                }
            }
        }
    };
    try parallel.parallelWorkers(10, cases.len + 1, Ctx{ .cases = &cases, .next = &next }, Runner.run);
}

// --- Round-1 review: each case below failed before its fix.

test "a yes given back is kept once: after a restart one Allow once still lets exactly one copy through" {
    var dir: TmpDir = .{};
    try dir.make("giveback");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    const fp = request("new.example", "x");
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        // Allow once after the hold ended: a late yes.
        _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
        // A copy takes it, fails to reach its host and gives it back, twice.
        for (0..2) |_| {
            var w: Waiter = .{ .fp = fp };
            const y = (try t.admit(&w, .hold)).go.?;
            try t.giveBack(y, &fp);
        }
        try testing.expectEqual(@as(usize, 1), t.counts().late);
    }
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 1), t.counts().late);
    var first: Waiter = .{ .fp = fp };
    try testing.expect((try t.admit(&first, .hold)).go != null);
    var second: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&second, .hold));
    t.endAll();
}

test "an answer again while its released request is on its way makes no second yes, and a deny then uses that yes up" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("new.example", "x");
    var w: Waiter = .{ .fp = fp };
    _ = try t.admit(&w, .hold);
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    const y = w.outcome.?.go.?;
    // The same answer again while the request looks its host up makes no second yes.
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expect(!t.spentYes(fp.key, 1));
    // A deny then uses the yes up: the request on its way is never forwarded.
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .deny, .version = 1 });
    try testing.expectEqual(@as(usize, 0), t.counts().late);
    try testing.expect(t.spentYes(fp.key, 1));
    try testing.expect(!(try t.spend(y)));
}

test "a deny while a yes is on its way: the yes given back is not kept, and the next copy is held" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("new.example", "x");
    var w: Waiter = .{ .fp = fp };
    _ = try t.admit(&w, .hold);
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    const y = w.outcome.?.go.?;
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .deny, .version = 1 });
    try t.giveBack(y, &fp);
    try testing.expectEqual(@as(usize, 0), t.counts().late);
    try testing.expect(t.spentYes(fp.key, 1));
    var copy: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&copy, .hold));
    try testing.expect(copy.outcome == null);
    t.endAll();
}

test "a yes already used up is never spent again as fresh: its request is refused" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("new.example", "x");
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    var w: Waiter = .{ .fp = fp };
    const y = (try t.admit(&w, .hold)).go.?;
    // A deny for the line reaches the helper only as a new line's answer; here the line's yes is
    // used up by a denied copy before the released one is forwarded.
    try t.giveBack(y, &fp);
    rules.denied[0] = "new.example";
    var denied: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted{ .refuse = .rule }, try t.admit(&denied, .deny));
    try testing.expect(!(try t.spend(y)));
}

test "a deny rule put in force uses up a late yes, so removing the rule later brings no yes back" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("new.example", "x");
    // A copy is held, and its hold ends before you answer.
    var held: Waiter = .{ .fp = fp };
    _ = try t.admit(&held, .hold);
    try testing.expectEqual(hold.Outcome{ .refuse = .limit }, t.wait(&held, hold.monotonicMs() + 5, {}, never, 1));
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(@as(usize, 1), t.counts().late);
    rules.denied[0] = "new.example";
    try t.applyVersion(2);
    try testing.expectEqual(@as(usize, 0), t.counts().late);
    try testing.expect(t.spentYes(fp.key, 1));
    rules.denied[0] = null;
    try t.applyVersion(3);
    var copy: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&copy, .hold));
    t.endAll();
}

test "a yes given back is spent only when the rules let its request through without holding it" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("db.example", "x");
    // Listed, but a rule of its own holds it: the next copy would be held, so the yes stays.
    rules.listed[0] = "db.example";
    rules.held_rule[0] = "db.example";
    try t.giveBack(.{ .key = fp.key, .gen = 1, .version = 1 }, &fp);
    try testing.expect(!t.spentYes(fp.key, 1));
    try testing.expectEqual(@as(usize, 1), t.counts().late);
}

test "a log whose last line a crash cut is mended, and the helper starts again after the next write" {
    var dir: TmpDir = .{};
    try dir.make("torn");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    const fp = request("new.example", "x");
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    }
    {
        var p: [300]u8 = undefined;
        const path = try std.mem.printSentinel(&p, "{s}/{s}", .{ dir.path, hold.log_name }, 0);
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .APPEND = true }, @as(std.c.mode_t, 0));
        try testing.expect(fd >= 0);
        defer _ = std.c.close(fd);
        const torn = "S abcdef";
        try testing.expectEqual(@as(isize, torn.len), std.c.write(fd, torn, torn.len));
    }
    const other = request("other.example", "y");
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        _ = try t.answer(.{ .key = other.key, .gen = 1, .answer = .once, .version = 1 });
    }
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 2), t.counts().late);
}

test "a line the disk took only in part is taken back, so the next ones are read again after a restart" {
    var dir: TmpDir = .{};
    try dir.make("full");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    const c = std.c;
    const refused = request("refused.example", "x");
    const kept = request("kept.example", "y");
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        // A disk with room for ten more bytes: the limit on a file's size cuts a write as a full
        // disk does, and signals it.
        var act: c.Sigaction = .{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
        var old_act: c.Sigaction = undefined;
        try testing.expectEqual(@as(c_int, 0), c.sigaction(.XFSZ, &act, &old_act));
        defer _ = c.sigaction(.XFSZ, &old_act, null);
        var limit: c.rlimit = undefined;
        try testing.expectEqual(@as(c_int, 0), c.getrlimit(.FSIZE, &limit));
        {
            const ten: c.rlimit = .{ .cur = 10, .max = limit.max };
            try testing.expectEqual(@as(c_int, 0), c.setrlimit(.FSIZE, &ten));
            defer _ = c.setrlimit(.FSIZE, &limit);
            try testing.expectError(error.LogFailed, t.answer(.{ .key = refused.key, .gen = 1, .answer = .once, .version = 1 }));
        }
        _ = try t.answer(.{ .key = kept.key, .gen = 1, .answer = .once, .version = 1 });
    }
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    try testing.expect(t.findLate(kept.key, 1) != null);
    try testing.expectEqual(@as(usize, 1), t.counts().late);
}

/// A disk with no room left, while it lasts: the limit on a file's size cuts a write as a full
/// disk does, and signals it.
const FullDisk = struct {
    const c = std.c;
    old_act: c.Sigaction,
    old_limit: c.rlimit,

    fn begin() !FullDisk {
        var d: FullDisk = undefined;
        var act: c.Sigaction = .{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
        try testing.expectEqual(@as(c_int, 0), c.sigaction(.XFSZ, &act, &d.old_act));
        try testing.expectEqual(@as(c_int, 0), c.getrlimit(.FSIZE, &d.old_limit));
        const none: c.rlimit = .{ .cur = 0, .max = d.old_limit.max };
        try testing.expectEqual(@as(c_int, 0), c.setrlimit(.FSIZE, &none));
        return d;
    }

    fn end(d: *const FullDisk) void {
        _ = c.setrlimit(.FSIZE, &d.old_limit);
        _ = c.sigaction(.XFSZ, &d.old_act, null);
    }
};

test "a helper whose answers log holds more yeses than it keeps still starts, and loses none" {
    var dir: TmpDir = .{};
    try dir.make("many");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    var last: Fingerprint = undefined;
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        t.faults.unflushed = true;
        // Each answered once its hold ended: a yes kept for its next copy.
        for (0..hold.late_max + 1) |i| {
            var body: [8]u8 = undefined;
            std.mem.writeInt(u64, &body, i, .little);
            last = request("api.example.com", &body);
            const got = t.answer(.{ .key = last.key, .gen = 1, .answer = .once, .version = 1 });
            if (i < hold.late_max) {
                try testing.expectEqual(Table.Applied.applied, try got);
            } else try testing.expectError(error.Full, got);
        }
    }
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    try testing.expectEqual(hold.late_max, t.counts().late);
    try testing.expectEqual(@as(usize, 1), t.counts().pending);
    // Its request comes again and is held: the same answer, sent again, lets it go.
    var w: Waiter = .{ .fp = last };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&w, .hold));
    try testing.expectEqual(Table.Applied.applied, try t.answer(.{ .key = last.key, .gen = 1, .answer = .once, .version = 1 }));
    try testing.expect(w.outcome.?.go != null);
}

test "answers that waited for a version while the disk was full are applied once it has room" {
    var dir: TmpDir = .{};
    try dir.make("waiting");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    const a = request("a.example", "x");
    const b = request("b.example", "y");
    for ([_]Fingerprint{ a, b }) |f| {
        try testing.expectEqual(Table.Applied.waiting, try t.answer(.{ .key = f.key, .gen = 1, .answer = .once, .version = 2 }));
    }
    {
        const full = try FullDisk.begin();
        defer full.end();
        try testing.expectError(error.LogFailed, t.applyVersion(2));
    }
    try testing.expectEqual(@as(usize, 2), t.counts().pending);
    try t.applyVersion(3);
    try testing.expect(t.findLate(a.key, 1) != null);
    try testing.expect(t.findLate(b.key, 1) != null);
}

test "a yes given back while the disk is full still lets the next exact copy pass" {
    var dir: TmpDir = .{};
    try dir.make("back");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    const f = request("api.example.com", "x");
    var w: Waiter = .{ .fp = f };
    _ = try t.admit(&w, .hold);
    _ = try t.answer(.{ .key = f.key, .gen = 1, .answer = .once, .version = 1 });
    const y = w.outcome.?.go.?;
    {
        const full = try FullDisk.begin();
        defer full.end();
        t.giveBack(y, &f) catch |err| try testing.expectEqual(error.LogFailed, err);
    }
    var again: Waiter = .{ .fp = f };
    const got = try t.admit(&again, .hold);
    try testing.expectEqual(y, got.go.?);
    try testing.expect(try t.spend(y));
    var third: Waiter = .{ .fp = f };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&third, .hold));
}

test "an Allow & add with no request held spends its yes only when the rules in force allow the host" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("new.example", "x");
    var held: Waiter = .{ .fp = fp };
    _ = try t.admit(&held, .hold);
    try testing.expectEqual(hold.Outcome{ .refuse = .limit }, t.wait(&held, hold.monotonicMs() + 5, {}, never, 1));
    // The rule the answer added did not land: the host is still held.
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .add, .version = 1 });
    try testing.expect(!t.spentYes(fp.key, 1));
    try testing.expectEqual(@as(usize, 1), t.counts().late);
    // It landed: an Allow & add for the next line is spent at once.
    rules.listed[0] = "new.example";
    _ = try t.answer(.{ .key = fp.key, .gen = 2, .answer = .add, .version = 1 });
    try testing.expect(t.spentYes(fp.key, 2));
}

test "the fingerprint covers the query: an Allow once for ?id=1 never lets ?id=2 through" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const body = hold.bodyHash("{}");
    const one = Fingerprint.ofRequest("api.example", "POST", "/v1/charges?id=1", body);
    const two = Fingerprint.ofRequest("api.example", "POST", "/v1/charges?id=2", body);
    try testing.expect(!std.mem.eql(u8, &one.key, &two.key));
    // Both match the rules by their path alone.
    try testing.expectEqualStrings("/v1/charges", one.rulePath().?);
    try testing.expectEqualStrings("/v1/charges?id=1", one.path());
    var a: Waiter = .{ .fp = one };
    var b: Waiter = .{ .fp = two };
    _ = try t.admit(&a, .hold);
    _ = try t.admit(&b, .hold);
    _ = try t.answer(.{ .key = one.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expect(a.outcome.?.go != null);
    try testing.expect(t.parked(&b));
    t.endAll();
}

test "a computer holds at most parked_max requests at once: the next is refused at once" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    var ws: [hold.parked_max + 1]Waiter = undefined;
    for (&ws, 0..) |*w, i| {
        var body: [8]u8 = undefined;
        w.* = .{ .fp = request("new.example", try std.fmt.bufPrint(&body, "{d}", .{i})) };
    }
    for (ws[0..hold.parked_max]) |*w| try testing.expectEqual(hold.Admitted.parked, try t.admit(w, .hold));
    try testing.expectEqual(hold.Admitted{ .refuse = .full }, try t.admit(&ws[hold.parked_max], .hold));
    t.endAll();
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&ws[hold.parked_max], .hold));
    t.endAll();
}

test "each held copy is told with how many are parked, the same count told again on reconnecting, and spent yeses with them" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    var a: Waiter = .{ .fp = request("new.example", "x") };
    var b: Waiter = .{ .fp = request("new.example", "x") };
    _ = try t.admit(&a, .hold);
    try testing.expectEqual(@as(u16, 1), rules.copies);
    _ = try t.admit(&b, .hold);
    try testing.expectEqual(@as(u16, 2), rules.copies);
    // A yes spent on another line, then the engine reconnects.
    var c: Waiter = .{ .fp = request("other.example", "y") };
    _ = try t.admit(&c, .hold);
    _ = try t.answer(.{ .key = c.fp.key, .gen = 1, .answer = .once, .version = 1 });
    const oc = t.wait(&c, hold.monotonicMs() + 1000, {}, never, 10);
    try testing.expect(try t.spend(oc.go.?));
    const told = rules.spent_told;
    t.reraise();
    try testing.expectEqual(@as(u16, 2), rules.copies);
    try testing.expectEqual(told + 1, rules.spent_told);
    // An answer to the spent line is told it was spent, and lets nothing else through.
    try testing.expectEqual(Table.Applied.spent, try t.answer(.{ .key = c.fp.key, .gen = 1, .answer = .once, .version = 1 }));
    try testing.expectEqual(told + 2, rules.spent_told);
    t.endAll();
}

// --- Round-2 review: each case below failed before its fix.

test "a yes spent as the log is written again stays spent after a restart, and lets no second copy through" {
    var dir: TmpDir = .{};
    try dir.make("compact");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    const fp = request("h1.example", "b1");
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        var w: Waiter = .{ .fp = fp };
        _ = try t.admit(&w, .hold);
        _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
        const y = w.outcome.?.go.?;
        // The next line written takes the log past the size at which it is written again.
        t.compact_bytes = 1;
        t.compacted_bytes = 0;
        try testing.expect(try t.spend(y));
    }
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    try testing.expect(t.spentYes(fp.key, 1));
    try testing.expect(t.findLate(fp.key, 1) == null);
    var again: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&again, .hold));
    t.endAll();
}

test "an answer written as the log is written again is applied after a restart" {
    var dir: TmpDir = .{};
    try dir.make("compact-answer");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    const fp = request("h1.example", "b1");
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        t.compact_bytes = 1;
        t.compacted_bytes = 0;
        // Waits for rule version 2.
        try testing.expectEqual(Table.Applied.waiting, try t.answer(.{ .key = fp.key, .gen = 1, .answer = .add, .version = 2 }));
    }
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 1), t.counts().pending);
}

test "a Deny on a line whose yes is kept for the next copy, or waits for its version, uses the yes up" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("h1.example", "b1");
    var w: Waiter = .{ .fp = fp };
    _ = try t.admit(&w, .hold);
    _ = t.wait(&w, 0, {}, never, 1);
    // An Allow once after the hold ended is kept for the next copy; a Deny on the same line
    // then uses it up.
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expect(t.findLate(fp.key, 1) != null);
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .deny, .version = 1 });
    try testing.expect(t.findLate(fp.key, 1) == null);
    try testing.expect(t.spentYes(fp.key, 1));
    var copy: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&copy, .hold));
    // An Allow & add waiting for its version, then a Deny on its line: the copy it holds is
    // refused, and the version comes with nothing to let go.
    try testing.expectEqual(Table.Applied.waiting, try t.answer(.{ .key = fp.key, .gen = 2, .answer = .add, .version = 2 }));
    _ = try t.answer(.{ .key = fp.key, .gen = 2, .answer = .deny, .version = 1 });
    try testing.expectEqual(@as(usize, 0), t.counts().pending);
    try testing.expect(t.spentYes(fp.key, 2));
    try testing.expectEqual(hold.Outcome{ .refuse = .you }, copy.outcome.?);
    try t.applyVersion(2);
    try testing.expectEqual(@as(usize, 0), t.counts().late);
}

test "on reconnecting, the engine is told the yeses spent before the requests still held" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const a = request("h1.example", "b1");
    const b = request("h2.example", "b2");
    var wa: Waiter = .{ .fp = a };
    _ = try t.admit(&wa, .hold);
    _ = try t.answer(.{ .key = a.key, .gen = 1, .answer = .deny, .version = 1 });
    var wb: Waiter = .{ .fp = b };
    _ = try t.admit(&wb, .hold);
    rules.told_n = 0;
    t.reraise();
    try testing.expectEqualStrings("sh", rules.toldSoFar());
    t.endAll();
}

test "a yes given back goes at once to a copy parked while it was on its way" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("h1.example", "b1");
    var first: Waiter = .{ .fp = fp };
    _ = try t.admit(&first, .hold);
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    const y = first.outcome.?.go.?;
    var second: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&second, .hold));
    try t.giveBack(y, &fp);
    try testing.expect(!t.parked(&second));
    try testing.expectEqual(hold.Outcome{ .go = y }, second.outcome.?);
    try testing.expect(t.findLate(fp.key, 1) == null);
    try testing.expect(try t.spend(y));
}

test "a copy parked while a yes was on its way is told held again once the yes is spent" {
    var rules: Rules = .{};
    defer rules.deinit();
    var t = try Table.init(testing.allocator, rules.hooks(), 1, null);
    defer t.deinit();
    const fp = request("h1.example", "b1");
    var first: Waiter = .{ .fp = fp };
    _ = try t.admit(&first, .hold);
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    const y = first.outcome.?.go.?;
    var second: Waiter = .{ .fp = fp };
    _ = try t.admit(&second, .hold);
    rules.told_n = 0;
    try testing.expect(try t.spend(y));
    // Its line is done: the copy still held asks again, on a line of its own.
    try testing.expectEqualStrings("sh", rules.toldSoFar());
    try testing.expect(t.parked(&second));
    t.endAll();
}

test "a late yes read back after a restart is used up by a deny rule, so removing the rule brings no yes back" {
    var dir: TmpDir = .{};
    try dir.make("late-fp");
    defer dir.remove();
    var rules: Rules = .{};
    defer rules.deinit();
    const fp = request("h1.example", "b1");
    {
        var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
        defer t.deinit();
        var w: Waiter = .{ .fp = fp };
        _ = try t.admit(&w, .hold);
        _ = t.wait(&w, 0, {}, never, 1);
        _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
        try testing.expect(t.findLate(fp.key, 1) != null);
    }
    var t = try Table.init(testing.allocator, rules.hooks(), 1, dir.path);
    defer t.deinit();
    rules.denied[0] = "h1.example";
    try t.applyVersion(2);
    try testing.expect(t.findLate(fp.key, 1) == null);
    try testing.expect(t.spentYes(fp.key, 1));
    rules.denied[0] = null;
    try t.applyVersion(3);
    var copy: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&copy, .hold));
    t.endAll();
}

/// What the rules were asked of a late yes's request: whether the tool rules decide it, and its
/// tools.
const ToolsSeen = struct {
    ruled: bool = false,
    overflow: bool = false,
    kinds: [4][64]u8 = undefined,
    lens: [4]usize = @splat(0),
    unclear: [4]bool = @splat(false),
    n: usize = 0,

    fn hooks(s: *ToolsSeen) hold.Hooks {
        return .{ .ctx = s, .held = held, .spent = spent, .decide = decide };
    }
    fn held(_: *anyopaque, _: *const Fingerprint, _: u16) void {}
    fn spent(_: *anyopaque, _: hold.Key, _: u32) void {}
    fn decide(ctx: *anyopaque, fp: *const Fingerprint) ?hold.Action {
        const s: *ToolsSeen = @ptrCast(@alignCast(ctx));
        s.ruled = fp.tools_ruled;
        s.overflow = fp.tools_overflow;
        s.n = fp.tools_len;
        for (fp.tools[0..@min(fp.tools_len, s.kinds.len)], 0..) |*t, i| {
            s.lens[i] = t.kind().len;
            @memcpy(s.kinds[i][0..t.kind().len], t.kind());
            s.unclear[i] = t.unclear;
        }
        return .hold;
    }
};

test "a late yes's line keeps the tools of its model call, so that the tool rules decide it again after a restart" {
    const model = @import("../model.zig");
    for ([_]bool{ false, true }) |overflow| {
        var dir: TmpDir = .{};
        try dir.make(if (overflow) "late-tools-more" else "late-tools");
        defer dir.remove();
        var seen: ToolsSeen = .{};
        var fp = request("api.anthropic.com", "b1");
        const tools = [_]model.DeclaredTool{ .of(.provider, "web_fetch_20250910"), .of(.unknown, ""), .of(.unknown, "brand_new_2030") };
        fp.ruleTools(&tools, overflow);
        fp.heldBy("hold-anthropic-web-fetch", "web_fetch_20250910");
        {
            var t = try Table.init(testing.allocator, seen.hooks(), 1, dir.path);
            defer t.deinit();
            var w: Waiter = .{ .fp = fp };
            _ = try t.admit(&w, .hold);
            _ = t.wait(&w, 0, {}, never, 1);
            _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
            try testing.expect(t.findLate(fp.key, 1) != null);
        }
        seen = .{};
        var t = try Table.init(testing.allocator, seen.hooks(), 1, dir.path);
        defer t.deinit();
        try t.applyVersion(2);
        try testing.expect(t.findLate(fp.key, 1) != null);
        try testing.expect(seen.ruled);
        try testing.expectEqual(overflow, seen.overflow);
        try testing.expectEqual(@as(usize, 3), seen.n);
        try testing.expectEqualStrings("web_fetch_20250910", seen.kinds[0][0..seen.lens[0]]);
        try testing.expect(!seen.unclear[0] and seen.unclear[1] and seen.unclear[2]);
        try testing.expectEqual(@as(usize, 0), seen.lens[1]);
        try testing.expectEqualStrings("brand_new_2030", seen.kinds[2][0..seen.lens[2]]);
    }
}

/// What the rules were asked of a late yes's call to a service.
const ServiceSeen = struct {
    service: u16 = 0,
    host_len: usize = 99,
    fields: usize = 99,
    asked: usize = 0,

    fn hooks(s: *ServiceSeen) hold.Hooks {
        return .{ .ctx = s, .held = held, .spent = spent, .decide = decide };
    }
    fn held(_: *anyopaque, _: *const Fingerprint, _: u16) void {}
    fn spent(_: *anyopaque, _: hold.Key, _: u32) void {}
    fn decide(ctx: *anyopaque, fp: *const Fingerprint) ?hold.Action {
        const s: *ServiceSeen = @ptrCast(@alignCast(ctx));
        s.service = fp.service;
        s.host_len = fp.host().len;
        s.fields = fp.fields_len;
        s.asked += 1;
        return .hold;
    }
};

test "a held call to a service is named by its port, grant, method, target and body, and its late yes's line keeps the port across a restart" {
    const rules = @import("../rules.zig");
    var b = Fingerprint.Begun.ofService(11434, 7, "POST", "/api/chat");
    var fp = b.finish(hold.bodyHash("{\"model\":\"llama3\"}"));
    fp.keepFields(&.{.{ .key = "model", .read = .{ .one = "llama3" } }});
    try testing.expectEqual(@as(u16, 11434), fp.service);
    try testing.expectEqualStrings("", fp.host());
    var kept: [hold.fields_kept]rules.FieldFact = undefined;
    const got = fp.keptFields(&kept);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("llama3", got[0].read.one);
    // Another port, another grant of the same port, another body, or the same request on the
    // network: another fingerprint.
    var other_port = Fingerprint.Begun.ofService(11435, 7, "POST", "/api/chat");
    try testing.expect(!std.mem.eql(u8, &fp.key, &other_port.finish(hold.bodyHash("{\"model\":\"llama3\"}")).key));
    var other_grant = Fingerprint.Begun.ofService(11434, 8, "POST", "/api/chat");
    try testing.expect(!std.mem.eql(u8, &fp.key, &other_grant.finish(hold.bodyHash("{\"model\":\"llama3\"}")).key));
    var other_body = Fingerprint.Begun.ofService(11434, 7, "POST", "/api/chat");
    try testing.expect(!std.mem.eql(u8, &fp.key, &other_body.finish(hold.bodyHash("{\"model\":\"qwen\"}")).key));
    try testing.expect(!std.mem.eql(u8, &fp.key, &Fingerprint.ofRequest("", "POST", "/api/chat", hold.bodyHash("{\"model\":\"llama3\"}")).key));

    var dir: TmpDir = .{};
    try dir.make("late-service");
    defer dir.remove();
    var seen: ServiceSeen = .{};
    {
        var t = try Table.init(testing.allocator, seen.hooks(), 1, dir.path);
        defer t.deinit();
        var w: Waiter = .{ .fp = fp };
        _ = try t.admit(&w, .hold);
        _ = t.wait(&w, 0, {}, never, 1);
        _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
        try testing.expect(t.findLate(fp.key, 1) != null);
    }
    seen = .{};
    var t = try Table.init(testing.allocator, seen.hooks(), 1, dir.path);
    defer t.deinit();
    try t.applyVersion(2);
    try testing.expect(t.findLate(fp.key, 1) != null);
    try testing.expect(seen.asked > 0);
    // Decided again as a call to its service, with no host, and every field unclear.
    try testing.expectEqual(@as(u16, 11434), seen.service);
    try testing.expectEqual(@as(usize, 0), seen.host_len);
    try testing.expectEqual(@as(usize, 0), seen.fields);
}

const OverrideSeen = struct {
    overridden: @import("../rules.zig").Overridden = .{},
    asked: usize = 0,

    fn hooks(s: *OverrideSeen) hold.Hooks {
        return .{ .ctx = s, .held = ServiceSeen.held, .spent = ServiceSeen.spent, .decide = decide };
    }

    fn decide(ctx: *anyopaque, fp: *const Fingerprint) ?hold.Action {
        const s: *OverrideSeen = @ptrCast(@alignCast(ctx));
        s.overridden = fp.overridden;
        s.asked += 1;
        return .hold;
    }
};

test "a request that asks its server for another method or path is another fingerprint, and its late yes's line keeps that across a restart" {
    var b = Fingerprint.Begun.of("x.com", "GET", "/users/42");
    b.override(.method, "DELETE");
    const fp = b.finish(hold.bodyHash(""));
    try testing.expect(fp.overridden.method and !fp.overridden.path);
    // The same request with no override, or another one, is another fingerprint.
    const plain = Fingerprint.ofRequest("x.com", "GET", "/users/42", hold.bodyHash(""));
    try testing.expect(!std.mem.eql(u8, &fp.key, &plain.key));
    var put = Fingerprint.Begun.of("x.com", "GET", "/users/42");
    put.override(.method, "PUT");
    try testing.expect(!std.mem.eql(u8, &fp.key, &put.finish(hold.bodyHash("")).key));
    var by_path = Fingerprint.Begun.of("x.com", "GET", "/users/42");
    by_path.override(.path, "DELETE");
    try testing.expect(!std.mem.eql(u8, &fp.key, &by_path.finish(hold.bodyHash("")).key));

    var dir: TmpDir = .{};
    try dir.make("late-override");
    defer dir.remove();
    var seen: OverrideSeen = .{};
    {
        var t = try Table.init(testing.allocator, seen.hooks(), 1, dir.path);
        defer t.deinit();
        var w: Waiter = .{ .fp = fp };
        _ = try t.admit(&w, .hold);
        _ = t.wait(&w, 0, {}, never, 1);
        _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
        try testing.expect(t.findLate(fp.key, 1) != null);
    }
    seen = .{};
    var t = try Table.init(testing.allocator, seen.hooks(), 1, dir.path);
    defer t.deinit();
    try t.applyVersion(2);
    try testing.expect(seen.asked > 0);
    try testing.expect(seen.overridden.method and !seen.overridden.path);
}

test "Table.initInPlace owns log_dir across caller buffer overwrite and breaks same-ms ties by sequence" {
    var dir: TmpDir = .{};
    try dir.make("owned-dir");
    defer dir.remove();
    var stack_dir: [256]u8 = @splat(0);
    @memcpy(stack_dir[0..dir.path.len], dir.path);
    const dir_z: [:0]const u8 = stack_dir[0..dir.path.len :0];
    var rules: Rules = .{};
    defer rules.deinit();
    var t: Table = undefined;
    try t.initInPlace(testing.allocator, rules.hooks(), 1, dir_z);
    defer t.deinit();
    // Clobber caller stack buffer to prove log_dir was heap-duped.
    @memset(&stack_dir, 'X');
    t.compact_bytes = 64;
    const fp = request("tie.example", "body");
    var w1: Waiter = .{ .fp = fp };
    var w2: Waiter = .{ .fp = fp };
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&w1, .hold));
    try testing.expectEqual(hold.Admitted.parked, try t.admit(&w2, .hold));
    // Even admitted in the same millisecond, w2 has higher seq and wins the single yes.
    _ = try t.answer(.{ .key = fp.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(hold.Outcome{ .refuse = .other_copy }, w1.outcome.?);
    const y = switch (w2.outcome.?) {
        .go => |maybe_y| maybe_y.?,
        .refuse => return error.TestUnexpectedResult,
    };
    try testing.expect(try t.spend(y));
    // Trigger compaction after clobbering stack_dir; must still succeed using owned log_dir.
    for (2..8) |g| {
        const other = request("compact.example", "b");
        _ = try t.answer(.{ .key = other.key, .gen = @intCast(g), .answer = .deny, .version = 1 });
    }
    try testing.expect(t.spentYes(fp.key, 1));
}
