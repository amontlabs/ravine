//! What was reported in the minutes before a checkpoint, kept with its moment. A computer restored to it
//! goes on with what its memory held then: a transaction under way, data not written back, a packet to be
//! sent again. The reports of those are in the count the restore left, and were let go long since when the
//! checkpoint is old. What stays of them is which inodes they named, so that a fact of another one is judged
//! as if nothing had come before.
//!
//! It is what was reported, not what was still waiting: it hangs on what the helper gave alone, never on when
//! the matcher decided or let go.

const std = @import("std");
const types = @import("types.zig");
const files_mod = @import("files.zig");

const Number = types.Number;
const Tid = types.Tid;
const Hasher = files_mod.Hasher;

pub const Past = struct {
    /// The inodes reports named, each by four bits of a digest of its number. One no report named can look
    /// as if one had, for one inode in a thousand with 1,500 named; never the other way.
    inodes: [words]u64,
    /// A TCP socket sent its first packet, a UDP socket its first datagram, a block was written raw.
    packet: bool,
    datagram: bool,
    raw: bool,
    /// Reports are missing: one can have been of anything.
    any: bool,

    const words = 512;
    const bits = 15;
    comptime {
        std.debug.assert(words * 64 == 1 << bits);
    }

    pub fn clear(self: *Past) void {
        @memset(&self.inodes, 0);
        self.packet = false;
        self.datagram = false;
        self.raw = false;
        self.any = false;
    }

    /// Nothing is known of what came before.
    pub fn setUnknown(self: *Past) void {
        self.clear();
        self.any = true;
    }

    /// A report is missing. It can have been a UDP socket's, which reports once and can speak however long
    /// after.
    pub fn lose(self: *Past) void {
        self.any = true;
        self.datagram = true;
    }

    pub fn add(self: *Past, hasher: Hasher, ino: u64) void {
        var h = hasher.inode(ino);
        for (0..4) |_| {
            const bit: u32 = @intCast(h & ((1 << bits) - 1));
            self.inodes[bit / 64] |= @as(u64, 1) << @intCast(bit % 64);
            h >>= bits;
        }
    }

    pub fn has(self: *const Past, hasher: Hasher, ino: u64) bool {
        if (self.any) return true;
        var h = hasher.inode(ino);
        for (0..4) |_| {
            const bit: u32 = @intCast(h & ((1 << bits) - 1));
            if (self.inodes[bit / 64] & (@as(u64, 1) << @intCast(bit % 64)) == 0) return false;
            h >>= bits;
        }
        return true;
    }

    pub fn join(self: *Past, other: *const Past) void {
        for (&self.inodes, other.inodes) |*x, y| x.* |= y;
        self.packet = self.packet or other.packet;
        self.datagram = self.datagram or other.datagram;
        self.raw = self.raw or other.raw;
        self.any = self.any or other.any;
    }
};

/// What was reported lately in the open count, in four turns. A turn is let go once the last transaction
/// its reports are of was committed for longer than any of them can still land: one of a transaction under
/// way stays, however late the commits before it come. While the next turn's place is still taken, the last
/// one goes on.
pub const Recent = struct {
    turns: [4]Turn,
    at: u2,
    /// When the turn began, on the clock of the commits; null before the first of them.
    since: ?u64,

    const Turn = struct {
        past: Past,
        /// The last transaction its reports are of; not known while `open` holds the number of one that names
        /// none, since none numbered after it said which transaction it joined.
        last: Tid,
        open: ?Number,
        /// The time of the first commits from `last` on.
        done: ?u64,

        fn clear(self: *Turn) void {
            self.past.clear();
            self.last = 0;
            self.open = null;
            self.done = null;
        }

        fn reach(self: *Turn, tid: Tid) void {
            if (tid <= self.last) return;
            self.last = tid;
            self.done = null;
        }
    };

    /// What a report says of its transaction: that it joined it, only that what it names can land from it
    /// on, or nothing.
    pub const Of = union(enum) { joined: Tid, names: Tid, unsaid };

    /// Starts from nothing, or from what checkpoint `from` kept, with transactions up to `begun` begun.
    pub fn begin(self: *Recent, from: ?*const Past, begun: Tid) void {
        for (&self.turns) |*t| t.clear();
        self.at = 0;
        self.since = null;
        self.turns[0].last = begun;
        if (from) |p| self.turns[0].past.join(p);
    }

    /// Where report `n`, of transaction `of`, is kept. A loss can come before reports numbered before it.
    pub fn now(self: *Recent, n: Number, of: Of) *Past {
        const t = &self.turns[self.at];
        switch (of) {
            // Those before it that said nothing are of it at the latest.
            .joined => |tid| {
                for (&self.turns) |*x| if (x.open) |m| if (m < n) {
                    x.open = null;
                    x.reach(tid);
                };
                t.reach(tid);
            },
            .names => |tid| t.reach(tid),
            .unsaid => t.open = @max(t.open orelse 0, n),
        }
        return &t.past;
    }

    /// The commits up to `through` came by `time`. A turn lasts `turn` at least, and is kept for `keep` past
    /// its last commit.
    pub fn pass(self: *Recent, through: Tid, time: u64, turn: u64, keep: u64) void {
        for (&self.turns) |*t| {
            if (t.done == null and t.open == null and t.last <= through) t.done = time;
        }
        const since = self.since orelse {
            self.since = time;
            return;
        };
        if (time -| since < turn) return;
        const next = &self.turns[self.at +% 1];
        if (next.open != null or time -| (next.done orelse return) <= keep) return;
        self.since = time;
        self.at +%= 1;
        // A UDP socket can speak again however long after.
        const datagram = next.past.datagram;
        next.clear();
        next.past.datagram = datagram;
    }

    pub fn all(self: *const Recent, out: *Past) void {
        out.clear();
        for (&self.turns) |*t| out.join(&t.past);
    }
};

const testing = std.testing;

test "an inode named stays until its transaction was committed for long enough, and a socket for good" {
    const r = try testing.allocator.create(Recent);
    defer testing.allocator.destroy(r);
    const p = try testing.allocator.create(Past);
    defer testing.allocator.destroy(p);
    const h: Hasher = .of(7);
    r.begin(null, 0);
    r.pass(9, 1000, 30, 70);
    // Named long after the turn began, just before it could end.
    r.now(0, .{ .joined = 12 }).add(h, 5);
    r.now(1, .{ .joined = 12 }).datagram = true;
    r.now(2, .{ .joined = 12 }).raw = true;
    // The commits before its own come late, and then its own.
    for ([_]Tid{ 10, 11, 11, 11, 11, 12, 13, 14 }, 0..) |through, i| {
        r.pass(through, 1500 + 35 * i, 30, 70);
        r.all(p);
        try testing.expect(p.has(h, 5) and !p.has(h, 6) and p.raw and p.datagram);
    }
    for (16..30) |through| r.pass(@intCast(through), 1500 + 35 * through, 30, 70);
    r.all(p);
    try testing.expect(!p.has(h, 5) and !p.raw and p.datagram);
    // A count that starts from there has what was kept.
    p.add(h, 8);
    r.begin(p, 31);
    r.pass(30, 5000, 30, 70);
    for (0..9) |i| r.pass(30, 6000 + 100 * i, 30, 70);
    r.all(p);
    try testing.expect(p.has(h, 8) and !p.has(h, 5) and p.datagram);
    p.setUnknown();
    try testing.expect(p.has(h, 6));
}

test "a report that says no transaction stays until one after it says the transaction it joined" {
    const r = try testing.allocator.create(Recent);
    defer testing.allocator.destroy(r);
    const p = try testing.allocator.create(Past);
    defer testing.allocator.destroy(p);
    for ([_]Recent.Of{ .{ .names = 3 }, .{ .names = 90 } }) |after| {
        r.begin(null, 0);
        r.now(0, .{ .joined = 2 }).packet = true;
        r.now(5, .unsaid).any = true;
        // Another that joined none says nothing of it, nor does one numbered before it that comes late.
        _ = r.now(6, after);
        _ = r.now(4, .{ .joined = 3 });
        for (1..20) |i| r.pass(@intCast(i), 1000 * i, 30, 70);
        r.all(p);
        try testing.expect(p.any);
        // Its transaction is this one at the latest, which commits later.
        _ = r.now(7, .{ .joined = 40 });
        for (20..40) |i| r.pass(@intCast(i), 1000 * i, 30, 70);
        r.all(p);
        try testing.expect(p.any);
        for (40..100) |i| r.pass(@intCast(i), 1000 * i, 30, 70);
        r.all(p);
        try testing.expect(!p.any and !p.packet);
    }
}

test "an inode never named seldom looks as if it was" {
    const p = try testing.allocator.create(Past);
    defer testing.allocator.destroy(p);
    const h: Hasher = .of(0x9e3779b97f4a7c15_c2b2ae3d27d4eb4f);
    p.clear();
    for (0..1500) |i| p.add(h, 1000 + i);
    var wrong: u32 = 0;
    for (0..100_000) |i| wrong += @intFromBool(p.has(h, 1_000_000 + i));
    try testing.expect(wrong < 200);
    for (0..1500) |i| try testing.expect(p.has(h, 1000 + i));
}
