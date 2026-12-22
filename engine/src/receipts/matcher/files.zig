//! What is remembered of each file once the facts that said it are let go: how many names it has,
//! its mode and size, when its content last changed, and what its reports leave for a later sync.
//!
//! A name is a directory's inode and an entry name, so a directory renamed changes no name below
//! it. The matcher never says a name, it only compares them, so it keeps the 128-bit digest of
//! each (`NameId`).
//!
//! The table is bounded. The file used longest ago in its row gives its place, and is then as a
//! file from before the first commit: nothing is known of it, and nothing is claimed from that.

const std = @import("std");
const types = @import("types.zig");

const Count = types.Count;
const Number = types.Number;
const Tid = types.Tid;
const FileKey = types.FileKey;
const limits = types.limits;

/// The digest of a directory's inode and an entry name.
pub const NameId = u128;

pub fn nameId(e: *const types.Entry) NameId {
    var h = std.crypto.hash.Blake3.init(.{});
    var parent: [8]u8 = undefined;
    std.mem.writeInt(u64, &parent, e.parent, .little);
    h.update(&parent);
    h.update(e.name.slice());
    var out: [16]u8 = undefined;
    h.final(&out);
    return std.mem.readInt(u128, &out, .little);
}

/// What a set of names made and removed comes to: the sum of the digests of those made less those
/// removed. A name made and removed is no change, in any order; two sets of changes are the same
/// when their sums are.
pub const Change = struct {
    sum: u128 = 0,

    pub fn add(self: *Change, id: NameId) void {
        self.sum +%= id;
    }

    pub fn remove(self: *Change, id: NameId) void {
        self.sum -%= id;
    }

    pub fn eql(a: Change, b: Change) bool {
        return a.sum == b.sum;
    }

    pub fn isNone(self: Change) bool {
        return self.sum == 0;
    }
};

pub const State = struct { mode: u16, size: u64 };

/// What the facts let go said of one file of one count, and its reports let go.
pub const File = struct {
    key: FileKey,
    count: Count,
    /// When it was last used.
    used: u32 = 0,
    /// Its creation was seen, so `links` counts every name it has.
    whole: bool = false,
    /// Names made less names removed.
    links: i32 = 0,
    /// Its mode and size after commit `state_at`; null when no fact said them.
    state: ?State = null,
    state_at: Tid = 0,
    /// The last commit that ended the open account of its writes, and the last that changed its
    /// content; 0 when none did.
    ended_at: Tid = 0,
    content_at: Tid = 0,
    /// Past the last write a fact accounted for, and past the last write a sync settled; 0 when
    /// none was.
    accounted_below: Number = 0,
    synced_below: Number = 0,
    /// A write of it was let go before its data was seen to land: a sync could still bring it.
    waiting: bool = false,
    /// A write of it with no opinion was let go for room: a sync is held against the oldest, and may
    /// have settled that one.
    short: bool = false,
    /// Past the last sync of it let go for room: how far a write before it reaches is not known.
    unsynced_below: Number = 0,
    /// The last commit that removed one of its names, and what was said of that: the freeing of its
    /// inode is its last remover's.
    removed_at: Tid = 0,
    removed: ?types.FactOpinion = null,
};

const ways = 8;
const rows = limits.files / ways;

pub const Files = struct {
    table: [rows][ways]File = undefined,
    filled: [rows]u8 = @splat(0),
    clock: u32 = 0,
    /// The last commit a file that gave its place was changed by.
    forgotten_to: Tid = 0,
    /// One of them was waiting for the data of a write let go, had one let go open, or a sync.
    forgotten_waiting: bool = false,
    forgotten_short: bool = false,
    forgotten_sync: bool = false,

    pub fn init(self: *Files) void {
        self.clear();
    }

    /// Forgets every file.
    pub fn clear(self: *Files) void {
        @memset(&self.filled, 0);
        self.clock = 0;
        self.forgotten_to = 0;
        self.forgotten_waiting = false;
        self.forgotten_short = false;
        self.forgotten_sync = false;
    }

    fn rowOf(count: Count, key: FileKey) usize {
        return @intCast(hash(count, key) & (rows - 1));
    }

    pub fn hash(count: Count, key: FileKey) u64 {
        var h: u64 = key.ino *% 0x9e3779b97f4a7c15;
        h ^= (@as(u64, key.dev) << 32) | key.gen;
        h ^= @as(u64, count) *% 0xc2b2ae3d27d4eb4f;
        h ^= h >> 33;
        h *%= 0xff51afd7ed558ccd;
        return h ^ (h >> 33);
    }

    pub fn find(self: *const Files, count: Count, key: FileKey) ?*const File {
        const r = rowOf(count, key);
        for (self.table[r][0..self.filled[r]]) |*f| {
            if (f.count == count and f.key.eql(key)) return f;
        }
        return null;
    }

    /// The file's place, made when it has none.
    pub fn get(self: *Files, count: Count, key: FileKey) *File {
        const r = rowOf(count, key);
        self.clock +%= 1;
        const row = &self.table[r];
        var oldest: usize = 0;
        for (row[0..self.filled[r]], 0..) |*f, i| {
            if (f.count == count and f.key.eql(key)) {
                f.used = self.clock;
                return f;
            }
            if (self.clock -% f.used > self.clock -% row[oldest].used) oldest = i;
        }
        const at = if (self.filled[r] < ways) blk: {
            self.filled[r] += 1;
            break :blk self.filled[r] - 1;
        } else blk: {
            const f = &row[oldest];
            if (f.count == count) {
                self.forgotten_to = @max(self.forgotten_to, f.state_at, f.ended_at, f.content_at);
                if (f.waiting) self.forgotten_waiting = true;
                if (f.short) self.forgotten_short = true;
                if (f.unsynced_below > 0) self.forgotten_sync = true;
            }
            break :blk oldest;
        };
        row[at] = .{ .key = key, .count = count, .used = self.clock };
        return &row[at];
    }
};

const testing = std.testing;

test "names made and removed come to the same in any order, and to another when one differs" {
    const a = nameId(&.{ .parent = 2, .name = try .of("a") });
    const b = nameId(&.{ .parent = 2, .name = try .of("b") });
    const other_dir = nameId(&.{ .parent = 3, .name = try .of("a") });
    try testing.expect(a != b and a != other_dir);
    var x: Change = .{};
    x.add(a);
    x.remove(a);
    x.add(b);
    var y: Change = .{};
    y.add(b);
    try testing.expect(x.eql(y));
    y.add(other_dir);
    y.remove(a);
    try testing.expect(!x.eql(y));
    x.remove(b);
    try testing.expect(x.isNone());
}

test "the file used longest ago gives its place, and the last commit it knew is kept" {
    const f = try testing.allocator.create(Files);
    defer testing.allocator.destroy(f);
    f.init();
    for (0..4 * limits.files) |i| {
        const key: FileKey = .{ .dev = 7, .ino = i, .gen = 1 };
        f.get(0, key).state_at = @intCast(i + 1);
        try testing.expectEqual(@as(Tid, @intCast(i + 1)), f.find(0, key).?.state_at);
        try testing.expect(f.find(1, key) == null);
    }
    try testing.expect(f.forgotten_to > 0);
    try testing.expect(f.find(0, .{ .dev = 7, .ino = 0, .gen = 1 }) == null);
}
