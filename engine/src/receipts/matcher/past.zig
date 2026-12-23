//! What was reported in the minutes before a checkpoint, kept with its moment. A computer restored to it
//! goes on with what its memory held then: a transaction under way, data not written back, a packet to be
//! sent again. The reports of those are in the count the restore left, and were let go long since when the
//! checkpoint is old. What stays of them is which inodes they named, so that a fact of another one is judged
//! as if nothing had come before.
//!
//! It is what was reported, not what was still waiting: it hangs on what the helper gave alone, never on when
//! the matcher decided or let go.

const std = @import("std");
const files_mod = @import("files.zig");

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

/// What was reported lately in the open count, in four turns. A turn lasts at least a quarter of what is kept,
/// and the oldest is let go when a fifth begins: what a turn holds is kept for three more. A computer with
/// nothing to commit has no turn that ends, and forgets nothing meanwhile.
pub const Recent = struct {
    turns: [4]Past,
    at: u2,
    /// When the turn began, on the clock of the commits; null before the first of them.
    since: ?u64,

    /// Starts from what a checkpoint kept, or from nothing.
    pub fn begin(self: *Recent, from: ?*const Past) void {
        for (&self.turns) |*t| t.clear();
        self.at = 0;
        self.since = null;
        if (from) |p| self.turns[0].join(p);
    }

    pub fn now(self: *Recent) *Past {
        return &self.turns[self.at];
    }

    /// It is `time`; a turn lasts `turn`.
    pub fn pass(self: *Recent, time: u64, turn: u64) void {
        const since = self.since orelse {
            self.since = time;
            return;
        };
        if (time -| since < turn) return;
        self.since = time;
        self.at +%= 1;
        // A UDP socket can speak again however long after.
        const datagram = self.turns[self.at].datagram;
        self.turns[self.at].clear();
        self.turns[self.at].datagram = datagram;
    }

    pub fn all(self: *const Recent, out: *Past) void {
        out.clear();
        for (&self.turns) |*t| out.join(t);
    }
};

const testing = std.testing;

test "an inode named stays for three turns after its own, and a socket for good" {
    const r = try testing.allocator.create(Recent);
    defer testing.allocator.destroy(r);
    const p = try testing.allocator.create(Past);
    defer testing.allocator.destroy(p);
    const h: Hasher = .of(7);
    r.begin(null);
    r.pass(1000, 30);
    // Named long after the turn began, just before it ends.
    r.now().add(h, 5);
    r.now().datagram = true;
    r.now().raw = true;
    for ([_]u64{ 1500, 1530, 1560, 1589 }) |t| {
        r.pass(t, 30);
        r.all(p);
        try testing.expect(p.has(h, 5) and !p.has(h, 6) and p.raw and p.datagram);
    }
    r.pass(1590, 30);
    r.all(p);
    try testing.expect(!p.has(h, 5) and !p.raw and p.datagram);
    // A count that starts from there has what was kept.
    p.add(h, 8);
    r.begin(p);
    r.all(p);
    try testing.expect(p.has(h, 8) and !p.has(h, 5) and p.datagram);
    p.setUnknown();
    try testing.expect(p.has(h, 6));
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
