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

/// What gives a key its place in the matcher's tables. A guest chooses keys (a file's generation, the
/// sequence number of a connection) but never sees the secret, so it cannot choose many that share a
/// place and make each question walk them all.
pub const Hasher = struct {
    a: u64,
    b: u64,

    pub fn of(secret: u128) Hasher {
        // A secret with few bits set spreads keys as well as any.
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(u128, &bytes, secret, .little);
        return .{ .a = std.hash.Wyhash.hash(1, &bytes) | 1, .b = std.hash.Wyhash.hash(2, &bytes) | 1 };
    }

    /// Both halves of a product of two secret numbers: every bit hangs on every bit of both.
    fn mix(x: u64, y: u64) u64 {
        const p = @as(u128, x) *% y;
        return @as(u64, @truncate(p)) ^ @as(u64, @truncate(p >> 64));
    }

    fn pair(self: Hasher, x: u64, y: u64) u64 {
        return mix(mix(x ^ self.a, y ^ self.b) ^ self.b, self.a);
    }

    pub fn file(self: Hasher, count: Count, key: FileKey) u64 {
        const h = mix(key.ino ^ self.a, ((@as(u64, key.dev) << 32) | key.gen) ^ self.b);
        return mix(h ^ self.b ^ count, self.a);
    }

    /// The names in directory `dir` that transaction `tid` made or removed.
    pub fn names(self: Hasher, dir: u64, tid: Tid) u64 {
        return self.pair(dir, tid);
    }

    pub fn inode(self: Hasher, ino: u64) u64 {
        return self.pair(ino, 0);
    }

    pub fn connection(self: Hasher, proto: types.Proto, dst: u128, dport: u16, isn: u32) u64 {
        const to = self.pair(@truncate(dst), @truncate(dst >> 64));
        return self.pair(to, (@as(u64, @backingInt(proto)) << 48) | (@as(u64, dport) << 32) | isn);
    }
};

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

/// The names of a file: one count for all that ask.
pub const Names = struct {
    /// Its creation was seen, so `count` is of every name it has that the disk source said; and the commit
    /// that showed it.
    whole: bool = false,
    made_at: Tid = 0,
    /// One was made where the disk source did not see it, or can have been.
    unseen: bool = false,
    dir_len: u8 = 0,
    /// Names made less names removed.
    count: i32 = 0,
    /// The directories they can stand in, each with the first commit one was made there in; and the
    /// first one was made in a directory there was no place for.
    dirs: [2]u64 = @splat(0),
    since: [2]Tid = @splat(0),
    more: ?Tid = null,
    /// The commit its freeing began in, since the last change of its names; 0 when it did not.
    freed_at: Tid = 0,

    /// One was made in directory `dir`, in commit `commit`.
    pub fn make(self: *Names, dir: u64, commit: Tid) void {
        self.count +|= 1;
        if (self.count <= 1) self.none();
        for (self.dirs[0..self.dir_len], self.since[0..self.dir_len]) |d, *t| {
            if (d != dir) continue;
            t.* = @min(t.*, commit);
            return;
        }
        if (self.dir_len == self.dirs.len) {
            self.more = @min(self.more orelse commit, commit);
            return;
        }
        self.dirs[self.dir_len] = dir;
        self.since[self.dir_len] = commit;
        self.dir_len += 1;
    }

    pub fn remove(self: *Names) void {
        self.count -|= 1;
        if (self.count <= 0) self.none();
    }

    fn none(self: *Names) void {
        self.dir_len = 0;
        self.more = null;
    }
};

/// The commit that ended the account of a file's reports, those of its own transaction only when
/// numbered below `below`. None does with `at` 0.
pub const Ended = struct {
    at: Tid = 0,
    below: Number = 0,

    pub fn ends(self: Ended, tid: Tid, n: Number) bool {
        return tid < self.at or (tid == self.at and n < self.below);
    }

    pub fn later(a: Ended, b: Ended) Ended {
        if (a.at != b.at) return if (a.at > b.at) a else b;
        return .{ .at = a.at, .below = @max(a.below, b.below) };
    }
};

/// The last write of a file up to some commit: what can still land of one before it can be of it.
pub const Last = struct {
    tid: Tid,
    n: Number,
    /// The time of its transaction, when it is known.
    time: ?u64,
    /// The last commit its data can land in, by the syncs of the file after it.
    reach: Tid = std.math.maxInt(Tid),

    pub fn isBefore(a: *const Last, tid: Tid, n: Number) bool {
        return a.tid < tid or (a.tid == tid and a.n < n);
    }
};

/// What the facts let go said of one file of one count, and its reports let go.
pub const File = struct {
    key: FileKey,
    count: Count,
    /// When it was last used.
    used: u32 = 0,
    /// It can have had a place before: what the disk showed of it up to this commit is not known.
    unknown_to: Tid = 0,
    names: Names = .{},
    /// The last commit that removed one of its names while one more could stand unseen, or be gone
    /// unseen, or that landed data that could be a raw write's; 0 when none did.
    doubt_at: Tid = 0,
    /// Its mode and size after commit `state_at`; null when no fact said them.
    state: ?State = null,
    state_at: Tid = 0,
    /// The last commit that ended the open account of its writes, and the last that changed its
    /// content; 0 when none did.
    ended_at: Tid = 0,
    content_at: Tid = 0,
    /// The last commit that cut it, or removed its last name: nothing written before is left to land. And the
    /// last write of it let go, whose data can be in more than one commit.
    cut: Ended = .{},
    last_write: ?Last = null,
    /// Past the last write a fact accounted for, and past the last write a sync settled; 0 when
    /// none was.
    accounted_below: Number = 0,
    synced_below: Number = 0,
    /// The transaction of the last write of it let go before its data was seen to land: a sync could
    /// still bring it. 0 for none.
    waiting: Tid = 0,
    /// A write of it with no opinion was let go for room: a sync is held against the oldest, and may
    /// have settled that one.
    short: bool = false,
    /// Past the last sync of it let go for room: how far a write before it reaches is not known.
    unsynced_below: Number = 0,
    /// The last commit that removed one of its names, or that made it with none, and what was said of
    /// that: the freeing of its inode is its last remover's, or its maker's.
    removed_at: Tid = 0,
    removed: ?types.FactOpinion = null,
};

pub const Files = FilesSized(.{});

pub fn FilesSized(comptime size: types.Size) type {
    return struct {
        const Self = @This();
        const ways = @min(8, size.files);
        const rows = size.files / ways;

        table: [rows][ways]File = undefined,
        filled: [rows]u8 = @splat(0),
        clock: u32 = 0,
        hasher: Hasher = .of(0),
        /// By count, what the files that gave their place leave: any of the count can be one of them.
        forgotten: [size.counts]Forgotten = @splat(.{}),
        /// The same as it was when every file was last forgotten at once: each file since then can be one of
        /// those. One that gave its place alone is not looked for among the files that came after it.
        cleared: [size.counts]Forgotten = @splat(.{}),

        pub const Forgotten = struct {
            /// The last commit one was changed by.
            to: Tid = 0,
            /// The last write one was waiting for the data of, and whether one had a write let go open.
            waiting: Tid = 0,
            short: bool = false,
            /// What bounds the last write of each, but for the syncs of one, which bring no other's data.
            last_write: ?Last = null,
            /// Past the last sync of one let go for room.
            unsynced_below: Number = 0,
            /// The last commit that may have ended the account of the writes of one.
            doubt_at: Tid = 0,
            /// One gave its place to another.
            replaced: bool = false,
        };

        pub fn init(self: *Self, hasher: Hasher) void {
            self.hasher = hasher;
            self.clear();
        }

        /// Forgets every file.
        pub fn clear(self: *Self) void {
            @memset(&self.filled, 0);
            self.clock = 0;
            self.forgotten = @splat(.{});
            self.cleared = @splat(.{});
        }

        fn noteForgotten(self: *Self, f: *const File) void {
            const x = &self.forgotten[f.count];
            x.to = @max(x.to, f.state_at, f.ended_at, f.content_at);
            x.waiting = @max(x.waiting, f.waiting);
            x.short = x.short or f.short;
            x.doubt_at = @max(x.doubt_at, f.doubt_at);
            x.unsynced_below = @max(x.unsynced_below, f.unsynced_below);
            if (f.last_write) |w| if (!f.cut.ends(w.tid, w.n)) {
                const y: Last = x.last_write orelse .{ .tid = 0, .n = 0, .time = 0 };
                x.last_write = .{
                    .tid = @max(y.tid, w.tid),
                    .n = @max(y.n, w.n),
                    .time = if (y.time == null or w.time == null) null else @max(y.time.?, w.time.?),
                };
            };
        }

        /// Forgets every file, for what commit `to` of count `count` did not say of any.
        pub fn forgetAll(self: *Self, count: Count, to: Tid) void {
            // None was looked at since the last time.
            if (self.clock > 0) {
                for (&self.table, self.filled) |*row, n| for (row[0..n]) |*f| self.noteForgotten(f);
                @memset(&self.filled, 0);
                self.clock = 0;
            }
            const x = &self.forgotten[count];
            x.to = @max(x.to, to);
            self.cleared = self.forgotten;
        }

        fn rowOf(self: *const Self, count: Count, key: FileKey) usize {
            return @intCast(self.hasher.file(count, key) & (rows - 1));
        }

        pub fn find(self: *const Self, count: Count, key: FileKey) ?*const File {
            const r = self.rowOf(count, key);
            for (self.table[r][0..self.filled[r]]) |*f| {
                if (f.count == count and f.key.eql(key)) return f;
            }
            return null;
        }

        /// Up to which commit what the disk showed of the file can be forgotten; 0 when nothing is.
        pub fn unknownTo(self: *const Self, count: Count, key: FileKey) Tid {
            return if (self.find(count, key)) |x| x.unknown_to else self.forgotten[count].to;
        }

        /// The file's place, made when it has none.
        pub fn get(self: *Self, count: Count, key: FileKey) *File {
            const r = self.rowOf(count, key);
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
                self.noteForgotten(&row[oldest]);
                self.forgotten[row[oldest].count].replaced = true;
                break :blk oldest;
            };
            const gone = &self.cleared[count];
            row[at] = .{ .key = key, .count = count, .used = self.clock, .unknown_to = self.forgotten[count].to, .doubt_at = self.forgotten[count].doubt_at, .waiting = gone.waiting, .short = self.forgotten[count].short, .unsynced_below = gone.unsynced_below, .last_write = self.forgotten[count].last_write };
            return &row[at];
        }
    };
}

/// The files and directories whose blocks the disk source forgot, by inode. What is said of one, or
/// of a name in one, is in doubt up to the commit its inode next changed in, when the disk source
/// reads it again. An inode has a bit of its own up to the 4,194,304 of the largest disk there is; those
/// of a filesystem made with more are kept one by one, as many as there is room for.
pub const Blind = BlindSized(.{});

pub fn BlindSized(comptime size: types.Size) type {
    return struct {
        const Self = @This();

        now: [words]u64,
        /// Those ever forgotten: no other is in doubt.
        ever: [words]u64,
        /// When each was last forgotten and read again; a newer one takes its place, and what is said
        /// of it then is what is said of all those that lost theirs.
        turns: [size.turns]Turn,
        lost: Turn,
        /// How many of those with a place are forgotten now, and the last commit one was read again in.
        len: u32,
        learned_to: Tid,
        /// The inodes past the bits. One whose place another took is in doubt up to `high_lost`, and so is
        /// every one of them.
        high: [size.high]High,
        high_lost: ?Tid,

        const High = struct { ino: u64 = 0, now: bool = false, turn: Turn = .{} };
        const inodes = 1 << 22;
        const words = inodes / 64;
        const Turn = struct { bit: u32 = none, forgot: Tid = 0, learned: Tid = 0 };
        const none = std.math.maxInt(u32);
        const always = std.math.maxInt(Tid);

        pub fn clear(self: *Self) void {
            @memset(&self.now, 0);
            @memset(&self.ever, 0);
            @memset(&self.turns, .{});
            self.lost = .{};
            self.len = 0;
            self.learned_to = 0;
            @memset(&self.high, .{});
            self.high_lost = null;
        }

        fn has(set: *const [words]u64, bit: u32) bool {
            return set[bit / 64] & (@as(u64, 1) << @intCast(bit % 64)) != 0;
        }

        fn turnOf(self: *const Self, bit: u32) *const Turn {
            const t = &self.turns[bit % self.turns.len];
            return if (t.bit == bit) t else &self.lost;
        }

        fn turnFor(self: *Self, bit: u32) *Turn {
            const t = &self.turns[bit % self.turns.len];
            if (t.bit != bit) {
                self.lost.forgot = @max(self.lost.forgot, t.forgot);
                self.lost.learned = @max(self.lost.learned, t.learned);
                t.* = .{ .bit = bit };
            }
            return t;
        }

        /// The disk source forgot inode `ino` while it read commit `commit`.
        pub fn forget(self: *Self, ino: u64, commit: Tid) void {
            if (ino >= inodes) {
                const h = &self.high[@intCast(ino % self.high.len)];
                if (h.ino != ino) {
                    if (h.ino != 0) self.high_lost = @max(self.high_lost orelse 0, if (h.now) always else h.turn.learned);
                    if (h.now) self.len -= 1;
                    h.* = .{ .ino = ino };
                }
                if (!h.now) self.len += 1;
                h.now = true;
                h.turn.forgot = @max(h.turn.forgot, commit);
                return;
            }
            const bit: u32 = @intCast(ino);
            const word = @as(u64, 1) << @intCast(bit % 64);
            if (!has(&self.now, bit)) self.len += 1;
            self.now[bit / 64] |= word;
            self.ever[bit / 64] |= word;
            const t = self.turnFor(bit);
            t.forgot = @max(t.forgot, commit);
        }

        /// The inode changed in commit `commit`, and the disk source read it again; not when it forgot
        /// it in that commit, which could be because it found no room for it.
        pub fn changed(self: *Self, ino: u64, commit: Tid) void {
            if (ino >= inodes) {
                const h = &self.high[@intCast(ino % self.high.len)];
                if (h.ino != ino or !h.now or h.turn.forgot >= commit) return;
                h.now = false;
                h.turn.learned = @max(h.turn.learned, commit);
                self.len -= 1;
                self.learned_to = @max(self.learned_to, commit);
                return;
            }
            const bit: u32 = @intCast(ino);
            if (!has(&self.now, bit) or self.turnOf(bit).forgot >= commit) return;
            self.now[bit / 64] &= ~(@as(u64, 1) << @intCast(bit % 64));
            self.len -= 1;
            const t = self.turnFor(bit);
            t.learned = @max(t.learned, commit);
            self.learned_to = @max(self.learned_to, commit);
        }

        /// Whether what the disk showed of the inode in commit `commit` is not all said.
        pub fn is(self: *const Self, ino: u64, commit: Tid) bool {
            if (ino >= inodes) {
                if (self.high_lost) |t| if (commit <= t) return true;
                const h = &self.high[@intCast(ino % self.high.len)];
                return h.ino == ino and (h.now or commit <= h.turn.learned);
            }
            const bit: u32 = @intCast(ino);
            if (has(&self.now, bit)) return true;
            return has(&self.ever, bit) and commit <= self.turnOf(bit).learned;
        }

        /// Whether data landed in commit `commit` in a block of no file could be a file's.
        pub fn any(self: *const Self, commit: Tid) bool {
            return self.len > 0 or self.high_lost == always or commit <= self.learned_to;
        }
    };
}

const testing = std.testing;

test "a forgotten inode is in doubt up to the commit it changed in, and no other is" {
    const b = try testing.allocator.create(Blind);
    defer testing.allocator.destroy(b);
    b.clear();
    b.forget(5, 10);
    try testing.expect(b.is(5, 9) and b.is(5, 99) and b.any(99) and !b.is(6, 9));
    // Changed in the commit it was forgotten in: it may have found no room.
    b.changed(5, 10);
    try testing.expect(b.is(5, 11));
    b.changed(5, 12);
    try testing.expect(b.is(5, 12) and !b.is(5, 13) and b.any(12) and !b.any(13));
    // Its place taken by newer ones, it keeps at least the doubt it had.
    b.forget(5 + 4096, 20);
    b.changed(5 + 4096, 21);
    try testing.expect(b.is(5, 12) and !b.is(5, 22) and !b.is(6, 1));
}

test "a forgotten inode is in doubt until it changes itself, whatever others share of its number" {
    const b = try testing.allocator.create(Blind);
    defer testing.allocator.destroy(b);
    b.clear();
    const far = 1 << 22;
    b.forget(1000, 10);
    b.changed(1000 + far, 11);
    b.changed(1000 + 3 * far, 11);
    try testing.expect(b.is(1000, 12) and !b.is(1000 + far, 12) and !b.is(1000 + 3 * far, 12));
    b.forget(1000 + far, 12);
    b.changed(1000, 13);
    b.changed(1000 + 2 * far, 13);
    try testing.expect(!b.is(1000, 14) and b.is(1000 + far, 14) and !b.is(1000 + 2 * far, 14));
    b.changed(1000 + far, 14);
    try testing.expect(b.is(1000 + far, 14) and !b.is(1000 + far, 15) and !b.any(15));
    // More of them than are kept one by one: in doubt for good, and those below are not.
    for (0..5000) |i| b.forget(far + i * 7, 15);
    for (0..5000) |i| try testing.expect(b.is(far + i * 7, 16) and !b.is(2000 + i, 16));
    for (0..5000) |i| b.changed(far + i * 7, 16);
    try testing.expect(b.is(far, 17) and b.any(17));
}

test "inodes forgotten without end are counted no further than those kept" {
    const b = try testing.allocator.create(Blind);
    defer testing.allocator.destroy(b);
    b.clear();
    for (0..5000) |i| b.forget((1 << 22) + i, 15);
    try testing.expect(b.len <= b.high.len and b.any(99));
}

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

test "keys chosen to share a place for one secret do not for another" {
    const known: Hasher = .of(0x9e3779b97f4a7c15_c2b2ae3d27d4eb4f);
    const drawn: Hasher = .of(0x2545f4914f6cdd1d_ff51afd7ed558ccd);
    const Of = enum { file, names, connection };
    for (std.enums.values(Of)) |of| for ([_]u6{ 0, 8, 13, 24, 40 }) |shift| {
        const Place = struct {
            fn at(h: Hasher, what: Of, from: u6, i: u64, chosen: u32) u64 {
                return (switch (what) {
                    .file => h.file(1, .{ .dev = 7, .ino = 1000 + i, .gen = chosen }),
                    .names => h.names(1000 + i, chosen),
                    .connection => h.connection(.tcp, 0xffff_0a00_0001 + i, 443, chosen),
                } >> from) % 2048;
            }
        };
        var held: [2048]u8 = @splat(0);
        for (0..64) |i| {
            var chosen: u32 = 0;
            while (Place.at(known, of, shift, i, chosen) != 0) chosen += 1;
            held[@intCast(Place.at(drawn, of, shift, i, chosen))] += 1;
        }
        try testing.expect(std.mem.max(u8, &held) <= 4);
    };
}

test "with every file forgotten, what one still waited for is not" {
    const f = try testing.allocator.create(Files);
    defer testing.allocator.destroy(f);
    const key: FileKey = .{ .dev = 7, .ino = 5, .gen = 1 };
    const Waits = enum { data, short, sync };
    for (std.enums.values(Waits)) |waits| {
        f.init(.of(7));
        switch (waits) {
            .data => f.get(0, key).waiting = 8,
            .short => f.get(0, key).short = true,
            .sync => f.get(0, key).unsynced_below = 9,
        }
        f.forgetAll(0, 12);
        f.forgetAll(0, 13);
        try testing.expect(f.find(0, key) == null);
        try testing.expectEqual(Files.Forgotten{ .to = 13, .waiting = if (waits == .data) 8 else 0, .short = waits == .short, .unsynced_below = if (waits == .sync) 9 else 0 }, f.forgotten[0]);
        const again = f.get(0, key);
        try testing.expect((again.waiting == 8) == (waits == .data) and again.short == (waits == .short) and (again.unsynced_below == 9) == (waits == .sync));
        // Of another count, a restored computer's, nothing was forgotten.
        try testing.expectEqual(Files.Forgotten{}, f.forgotten[1]);
    }
}

test "the file used longest ago gives its place, and the last commit it knew is kept" {
    const f = try testing.allocator.create(Files);
    defer testing.allocator.destroy(f);
    f.init(.of(7));
    for (0..4 * limits.files) |i| {
        const key: FileKey = .{ .dev = 7, .ino = i, .gen = 1 };
        f.get(0, key).state_at = @intCast(i + 1);
        try testing.expectEqual(@as(Tid, @intCast(i + 1)), f.find(0, key).?.state_at);
        try testing.expect(f.find(1, key) == null);
    }
    try testing.expect(f.forgotten[0].to > 0);
    try testing.expect(f.find(0, .{ .dev = 7, .ino = 0, .gen = 1 }) == null);
}
