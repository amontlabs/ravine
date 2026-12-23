//! The names on a disk, for the paths of its file changes (`file-changes-from-outside-v2`): each
//! directory, the blocks its entries lie in, and a compact copy of each block's entries as its
//! newest commit left them. An inode's path is walked from the block that names it to that
//! block's directory, and so on up to the root (`of`), with nothing read from the disk.
//!
//! What is known of a directory is always whole blocks: a block's entries replace those kept of
//! it before, so an inode is named here only while an entry of the disk names it. A directory or
//! a block whose content is not known yet is `unread`: `nextUnread` gives it to who reads the
//! disk, and it names nothing until then.
//!
//! Every table is fixed at the start and takes memory as it fills: 4 to 5 MB for the 108,000
//! names of Ubuntu's own disk, 8 MB for 200,000. Past their room, the names of plain files are left out
//! first, then those of directories: a name left out is never given, and never a wrong one. `left_out`
//! says that there are some, for `name_search.zig` to find on the disk.

const std = @import("std");
const ext4 = @import("ext4.zig");

const Block = ext4.Block;
const block_size = ext4.block_size;

pub const Limits = struct {
    /// Entries found by their inode.
    names: u32 = 1 << 18,
    /// Bytes of the blocks' entries: a name, 5 bytes beside it, and 8 bytes a block.
    bytes: u32 = 6 << 20,
    dirs: u32 = 1 << 16,
    blocks: u32 = 3 << 15,
    /// Chooses the chains the tables' keys lie in: drawn at the start, so that no guest can make
    /// its inodes or blocks share one.
    key: u64 = 0x9E37_79B9_7F4A_7C15,
};

const none = std.math.maxInt(u32);
/// The blocks of one directory whose entries are kept.
pub const dir_blocks_max = 4096;
/// Entries of one inode found by it: a file of more names is known by some of them.
const links_max = 64;
/// Before a block's entries in `pool`: its slot, and the bytes kept for it.
const head_len = 8;
/// Before a name in a block's entries: its inode and its length.
const entry_head = 5;

const State = enum { free, unread, read };

const Dir = struct {
    ino: u32,
    gen: u32,
    /// The first of its blocks, in their order in the directory.
    first: u32,
    state: State,
    /// Its blocks could not be read, or are more than are kept.
    refused: bool = false,
    next: u32,

    fn key(d: *const Dir) u32 {
        return d.ino;
    }
};

const Blk = struct {
    block: u32,
    /// The slot of its directory.
    dir: u32,
    /// Where its entries lie in `pool`, past their head, or `none`.
    at: u32,
    len: u32,
    /// It lists blocks of the directory, and holds no entry.
    lists: bool = false,
    /// Each entry of the block is kept.
    whole: bool,
    /// Some entry kept is not found by its inode.
    unfound: bool = false,
    /// The next of its directory's blocks.
    after: u32,
    state: State,
    next: u32,

    fn key(b: *const Blk) u32 {
        return b.block;
    }
};

/// An entry of block slot `blk` names inode `ino`.
const Pair = struct {
    ino: u32,
    blk: u32,
    next: u32,

    fn key(p: *const Pair) u32 {
        return p.ino;
    }
};

/// Memory for `n` of `T`, which nothing touches before it is used: `alloc` fills it in a build
/// with safety checks, and every page of a table would be taken for one that stays near empty.
pub fn untouched(gpa: std.mem.Allocator, comptime T: type, n: usize) error{OutOfMemory}![]T {
    if (n == 0) return &.{};
    const p = gpa.rawAlloc(n * @sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
    return @as([*]T, @ptrCast(@alignCast(p)))[0..n];
}

pub fn release(gpa: std.mem.Allocator, comptime T: type, items: []T) void {
    if (items.len > 0) gpa.rawFree(@ptrCast(items), .of(T), @returnAddress());
}

/// Items of a fixed table, found by their key: each lies in the chain of its key's bucket. A slot
/// is given in order, and again once let go.
fn Slab(comptime T: type, comptime buckets: u32) type {
    return struct {
        const Self = @This();
        /// Leaves of a product of 64 bits as many as number the buckets.
        const shift: u6 = 64 - @as(u7, @ctz(buckets));
        items: []T = &.{},
        heads: []u32 = &.{},
        key: u64 = 1,
        high: u32 = 0,
        free: u32 = none,
        used: u32 = 0,

        fn init(gpa: std.mem.Allocator, n: u32, seed: u64) error{OutOfMemory}!Self {
            const heads = try gpa.alloc(u32, buckets);
            errdefer gpa.free(heads);
            @memset(heads, none);
            return .{ .heads = heads, .items = try untouched(gpa, T, n), .key = seed | 1 };
        }

        fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.heads);
            release(gpa, T, self.items);
        }

        /// The first slot of the chain `k` is in: the high bits of its product with an odd number
        /// no guest knows, by which any two keys share a chain as seldom as two drawn at random.
        fn head(self: *const Self, k: u32) *u32 {
            return &self.heads[@intCast((k *% self.key) >> shift)];
        }

        /// The slot of key `k` put in last.
        fn find(self: *const Self, k: u32) ?u32 {
            var at = self.head(k).*;
            for (0..self.items.len) |_| {
                if (at == none) return null;
                if (self.items[at].key() == k) return at;
                at = self.items[at].next;
            }
            return null;
        }

        /// Puts `item` in, before the others of its chain; null when the table is full.
        fn add(self: *Self, item: T) ?u32 {
            const i = self.take() orelse return null;
            const h = self.head(item.key());
            self.items[i] = item;
            self.items[i].next = h.*;
            h.* = i;
            return i;
        }

        /// Takes slot `i` out of its chain and lets it go.
        fn remove(self: *Self, i: u32) void {
            var link = self.head(self.items[i].key());
            for (0..self.items.len) |_| {
                if (link.* == none) return;
                if (link.* == i) break;
                link = &self.items[link.*].next;
            }
            link.* = self.items[i].next;
            self.give(i);
        }

        fn take(self: *Self) ?u32 {
            const i = if (self.free != none) i: {
                const f = self.free;
                self.free = self.items[f].next;
                break :i f;
            } else i: {
                if (self.high == self.items.len) return null;
                self.high += 1;
                break :i self.high - 1;
            };
            self.used += 1;
            return i;
        }

        fn give(self: *Self, i: u32) void {
            self.items[i].next = self.free;
            self.free = i;
            self.used -= 1;
        }

        fn clear(self: *Self) void {
            @memset(self.heads, none);
            self.high = 0;
            self.free = none;
            self.used = 0;
        }
    };
}

/// The entries of a block as `pool` keeps them, one at a time.
const Kept = struct {
    bytes: []const u8,
    at: usize = 0,

    const Name = struct { ino: u32, name: []const u8 };

    fn next(self: *Kept) ?Name {
        if (self.at + entry_head > self.bytes.len) return null;
        const len = self.bytes[self.at + 4];
        const name = self.bytes[self.at + entry_head ..][0..len];
        defer self.at += entry_head + name.len;
        return .{ .ino = ext4.le32(self.bytes, self.at), .name = name };
    }
};

pub const Item = union(enum) {
    /// The inode of a directory, whose blocks are not known.
    dir: u32,
    /// A block of a directory, whose entries are not known.
    block: u64,
};

/// What was read of an inode that may be a directory.
pub const Read = union(enum) {
    /// The blocks of its entries, and those that list them.
    blocks: struct { gen: u32, exts: []const ext4.Extent, tree: []const u64 = &.{} },
    no_directory,
    /// Its inode or its extents cannot be read.
    refused,
};

/// What names an inode: an entry `name` of directory `parent`.
pub const Found = struct { parent: u32, name: []const u8 };

pub const Names = struct {
    dirs: Slab(Dir, 1 << 15) = .{},
    blks: Slab(Blk, 1 << 15) = .{},
    pairs: Slab(Pair, 1 << 16) = .{},
    pool: []u8 = &.{},
    end: usize = 0,
    /// The bytes of `pool` in use before `end`.
    live: usize = 0,
    unread_dirs: u32 = 0,
    unread_blks: u32 = 0,
    /// The filesystem's count of inodes: an entry that names one past it names nothing.
    inodes: u32 = std.math.maxInt(u32),
    /// Some name of the disk had no room since the names were last let go of.
    left_out: bool = false,
    /// No slot before these is unread.
    dir_from: u32 = 0,
    blk_from: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, limits: Limits, inodes: u32) error{OutOfMemory}!Names {
        var n: Names = .{ .inodes = inodes };
        errdefer n.deinit(gpa);
        n.dirs = try .init(gpa, limits.dirs, limits.key);
        n.blks = try .init(gpa, limits.blocks, limits.key);
        n.pairs = try .init(gpa, limits.names, limits.key);
        n.pool = try untouched(gpa, u8, limits.bytes);
        return n;
    }

    pub fn deinit(self: *Names, gpa: std.mem.Allocator) void {
        self.dirs.deinit(gpa);
        self.blks.deinit(gpa);
        self.pairs.deinit(gpa);
        release(gpa, u8, self.pool);
    }

    /// Forgets every name.
    pub fn clear(self: *Names) void {
        self.dirs.clear();
        self.blks.clear();
        self.pairs.clear();
        self.end = 0;
        self.live = 0;
        self.unread_dirs = 0;
        self.unread_blks = 0;
        self.left_out = false;
        self.dir_from = 0;
        self.blk_from = 0;
    }

    /// Nothing is known but, at most, that directories are to be read.
    pub fn isEmpty(self: *const Names) bool {
        return self.dirs.high <= 1 and self.unread_dirs == self.dirs.high and self.blks.high == 0;
    }

    pub fn unread(self: *const Names) bool {
        return self.unread_dirs > 0 or self.unread_blks > 0;
    }

    /// A directory not read yet, or a block of one once every directory known is: read in this
    /// order, the disk's inodes and its directories' blocks each come in long runs.
    pub fn nextUnread(self: *Names) ?Item {
        if (self.unread_dirs > 0) {
            for (self.dirs.items[self.dir_from..self.dirs.high]) |*d| {
                if (isUnread(d.state)) return .{ .dir = d.ino };
                self.dir_from += 1;
            }
        }
        if (self.unread_blks > 0) {
            for (self.blks.items[self.blk_from..self.blks.high]) |*b| {
                if (isUnread(b.state)) return .{ .block = b.block };
                self.blk_from += 1;
            }
        }
        return null;
    }

    fn isUnread(s: State) bool {
        return switch (s) {
            .unread => true,
            .free, .read => false,
        };
    }

    // --- Directories.

    /// There is a directory `ino`: its blocks are to be read, unless it is known already.
    pub fn expect(self: *Names, ino: u32) void {
        if (self.dirs.find(ino) == null) _ = self.addDir(ino);
    }

    pub fn isDir(self: *const Names, ino: u32) bool {
        return self.dirs.find(ino) != null;
    }

    fn addDir(self: *Names, ino: u32) ?u32 {
        const i = self.dirs.add(.{ .ino = ino, .gen = 0, .first = none, .state = .unread, .next = none }) orelse {
            self.left_out = true;
            return null;
        };
        self.unread_dirs += 1;
        self.dir_from = @min(self.dir_from, i);
        return i;
    }

    fn dirRead(self: *Names, i: u32) void {
        const d = &self.dirs.items[i];
        if (isUnread(d.state)) self.unread_dirs -= 1;
        d.state = .read;
    }

    /// Takes what was read of inode `ino`.
    pub fn take(self: *Names, ino: u32, read: Read) void {
        switch (read) {
            .blocks => |b| self.learn(ino, b.gen, b.exts, b.tree),
            .no_directory => self.gone(ino),
            .refused => self.refuse(ino),
        }
    }

    /// The blocks of directory `ino` are those of `exts`: those it had already keep their
    /// entries, the others are to be read. Those of `tree` are its own too, and name nothing.
    fn learn(self: *Names, ino: u32, gen: u32, exts: []const ext4.Extent, tree: []const u64) void {
        const i = self.dirs.find(ino) orelse self.addDir(ino) orelse return;
        self.dirRead(i);
        const d = &self.dirs.items[i];
        // Another directory took the inode: nothing of the one before is its own.
        if (d.gen != gen) self.dropFrom(i, none);
        d.gen = gen;
        d.refused = true;
        var last: u32 = none;
        var left: u32 = dir_blocks_max;
        for (exts) |e| {
            for (0..@min(e.len, left)) |k| last = self.follow(i, last, e.pblk + k, false) orelse return;
            left -= @min(e.len, left);
            if (left == 0) break;
        }
        for (tree[0..@min(tree.len, left)]) |b| last = self.follow(i, last, b, true) orelse return;
        self.dropFrom(i, last);
        d.refused = left == 0;
        if (d.refused) self.left_out = true;
    }

    /// Block `block` comes after block `last` in directory slot `i`; returns its slot, or null when
    /// there is no room for it.
    fn follow(self: *Names, i: u32, last: u32, block: u64, lists: bool) ?u32 {
        const b = std.math.cast(u32, block) orelse {
            self.dropFrom(i, last);
            return null;
        };
        const at = if (last == none) self.dirs.items[i].first else self.blks.items[last].after;
        if (at != none and self.blks.items[at].block == b and self.blks.items[at].lists == lists) return at;
        // The directory no longer goes on as it did: what follows is read again.
        self.dropFrom(i, last);
        // A block given twice, which no kernel does, is known once.
        if (self.blks.find(b)) |old| if (self.blks.items[old].dir == i) return last;
        const added = self.addBlk(i, last, b) orelse return null;
        if (lists) {
            const blk = &self.blks.items[added];
            blk.lists = true;
            blk.whole = true;
            blk.state = .read;
            self.unread_blks -= 1;
        }
        return added;
    }

    /// Directory `ino` cannot be read: it is known, and none of its entries.
    fn refuse(self: *Names, ino: u32) void {
        const i = self.dirs.find(ino) orelse self.addDir(ino) orelse return;
        self.dirRead(i);
        self.dirs.items[i].refused = true;
        self.dropFrom(i, none);
    }

    /// Inode `ino` is no directory, or no longer one.
    fn gone(self: *Names, ino: u32) void {
        const i = self.dirs.find(ino) orelse return;
        self.dirRead(i);
        self.dropFrom(i, none);
        self.dirs.items[i].state = .free;
        self.dirs.remove(i);
    }

    // --- Blocks.

    pub fn holds(self: *const Names, b: u64) bool {
        const k = std.math.cast(u32, b) orelse return false;
        return self.blks.find(k) != null;
    }

    /// Adds block `b` to directory slot `i`, after its block `last`.
    fn addBlk(self: *Names, i: u32, last: u32, b: u32) ?u32 {
        // Another directory had it: a block is of the directory that took it last.
        if (self.blks.find(b)) |old| self.unlink(old);
        const at = self.blks.add(.{ .block = b, .dir = i, .at = none, .len = 0, .whole = false, .after = none, .state = .unread, .next = none }) orelse {
            self.left_out = true;
            return null;
        };
        if (last == none) self.dirs.items[i].first = at else self.blks.items[last].after = at;
        self.unread_blks += 1;
        self.blk_from = @min(self.blk_from, at);
        return at;
    }

    /// Takes block slot `at` out of its directory, and lets it go.
    fn unlink(self: *Names, at: u32) void {
        const d = &self.dirs.items[self.blks.items[at].dir];
        const next = self.blks.items[at].after;
        var p = d.first;
        if (p == at) {
            d.first = next;
        } else for (0..dir_blocks_max) |_| {
            if (p == none) break;
            const b = &self.blks.items[p];
            if (b.after == at) {
                b.after = next;
                break;
            }
            p = b.after;
        }
        self.dropBlk(at);
    }

    /// Lets go every block of directory slot `i` after its block `last`, or all of them.
    fn dropFrom(self: *Names, i: u32, last: u32) void {
        const from = if (last == none) &self.dirs.items[i].first else &self.blks.items[last].after;
        var at = from.*;
        from.* = none;
        for (0..dir_blocks_max) |_| {
            if (at == none) break;
            const next = self.blks.items[at].after;
            self.dropBlk(at);
            at = next;
        }
    }

    fn dropBlk(self: *Names, at: u32) void {
        self.forget(at, 0);
        const b = &self.blks.items[at];
        if (isUnread(b.state)) self.unread_blks -= 1;
        if (b.at != none) self.live -= head_len + self.roomOf(b.at);
        b.state = .free;
        self.blks.remove(at);
    }

    fn listOf(self: *const Names, b: *const Blk) []const u8 {
        return if (b.at == none) "" else self.pool[b.at..][0..b.len];
    }

    /// The bytes kept for the entries that lie at `at`.
    fn roomOf(self: *const Names, at: u32) u32 {
        return ext4.le32(self.pool, at - 4);
    }

    /// Block `b` holds the entries of `data`. `reserve` leaves the last quarter of the room to
    /// the names that change. A block whose entries are refused names nothing.
    pub fn store(self: *Names, b: u64, data: *const Block, reserve: bool) void {
        const key = std.math.cast(u32, b) orelse return;
        const at = self.blks.find(key) orelse return;
        const blk = &self.blks.items[at];
        if (blk.lists) return;
        if (isUnread(blk.state)) self.unread_blks -= 1;
        blk.state = .read;
        var buf: Block = undefined;
        // Plain files are left out once their room is used; past the rest, everything is.
        const share: usize = if (reserve) 3 else 4;
        const list = for ([_]bool{ false, true }) |dirs_only| {
            blk.whole = !dirs_only;
            const l = self.pack(data, dirs_only, &buf) catch {
                blk.whole = false;
                return self.replace(at, "");
            };
            if (dirs_only) self.left_out = true;
            const parts: usize = if (dirs_only) @min(share * 2 + 1, 8) else share * 2;
            const more = l.count -| self.countOf(blk);
            if (self.pairs.used + more > self.pairs.items.len / 8 * parts) continue;
            // The last eighth stays free, so `compact` always wins as much before the next one.
            const kept = if (blk.at == none) 0 else head_len + self.roomOf(blk.at);
            if (self.live - kept + head_len + slack(l.bytes.len) > self.pool.len / 64 * 7 * parts) continue;
            break l.bytes;
        } else none: {
            blk.whole = false;
            break :none "";
        };
        self.replace(at, list);
        var it: ext4.Dirents = .{ .block = data };
        for (0..block_size / 8 + 1) |_| {
            const e = (it.next() catch break) orelse break;
            if (maybeDir(e.file_type) and e.ino <= self.inodes) self.expect(e.ino);
        }
    }

    /// Block `b` cannot be read: it names nothing.
    pub fn refuseBlock(self: *Names, b: u64) void {
        const key = std.math.cast(u32, b) orelse return;
        const at = self.blks.find(key) orelse return;
        const blk = &self.blks.items[at];
        if (isUnread(blk.state)) self.unread_blks -= 1;
        blk.state = .read;
        blk.whole = false;
        self.replace(at, "");
    }

    /// Whether an entry of type `t` may name a directory: ext4's type 2, or none kept.
    fn maybeDir(t: u8) bool {
        return t == 2 or t == 0;
    }

    /// The live entries of `data`, or only the directories', as `pool` keeps them.
    fn pack(self: *const Names, data: *const Block, dirs_only: bool, out: *Block) ext4.Error!struct { bytes: []const u8, count: u32 } {
        var it: ext4.Dirents = .{ .block = data };
        var n: usize = 0;
        var count: u32 = 0;
        for (0..block_size / 8 + 1) |_| {
            const e = (try it.next()) orelse break;
            if (e.ino > self.inodes or (dirs_only and !maybeDir(e.file_type))) continue;
            // An entry of the disk takes 8 bytes and its name at least: these take fewer.
            std.mem.writeInt(u32, out[n..][0..4], e.ino, .little);
            out[n + 4] = @intCast(e.name.len);
            @memcpy(out[n + entry_head ..][0..e.name.len], e.name);
            n += entry_head + e.name.len;
            count += 1;
        }
        return .{ .bytes = out[0..n], .count = count };
    }

    fn countOf(self: *const Names, b: *const Blk) u32 {
        var it: Kept = .{ .bytes = self.listOf(b) };
        var n: u32 = 0;
        while (it.next()) |_| n += 1;
        return n;
    }

    /// The bytes kept for a list of `len` that grew: some to spare, for the entries it takes next.
    fn slack(len: usize) usize {
        return std.mem.alignForward(usize, len + len / 8, 4);
    }

    /// Puts `list` in the place of the entries of block slot `at`; the room for it was checked.
    fn replace(self: *Names, at: u32, list: []const u8) void {
        const b = &self.blks.items[at];
        const same = sharedStart(self.listOf(b), list);
        if (same == b.len and same == list.len) return;
        self.forget(at, same);
        if (same == 0) b.unfound = false;
        if (list.len == 0) {
            if (b.at != none) self.live -= head_len + self.roomOf(b.at);
            b.at = none;
            b.len = 0;
            return;
        }
        const had = b.at != none;
        if (!had or self.roomOf(b.at) < list.len) {
            if (had) self.live -= head_len + self.roomOf(b.at);
            b.at = none;
            b.len = 0;
            const room = if (had) slack(list.len) else std.mem.alignForward(usize, list.len, 4);
            if (self.end + head_len + room > self.pool.len) self.compact();
            const head = self.pool[self.end..][0..head_len];
            std.mem.writeInt(u32, head[0..4], at, .little);
            std.mem.writeInt(u32, head[4..8], @intCast(room), .little);
            b.at = @intCast(self.end + head_len);
            self.end += head_len + room;
            self.live += head_len + room;
        }
        @memcpy(self.pool[b.at..][0..list.len], list);
        b.len = @intCast(list.len);
        var it: Kept = .{ .bytes = list, .at = same };
        while (it.next()) |e| {
            if (!self.addPair(e.ino, at)) b.unfound = true;
        }
    }

    /// The bytes of the entries the two lists share at their start.
    fn sharedStart(a: []const u8, b: []const u8) usize {
        var x: Kept = .{ .bytes = a };
        var y: Kept = .{ .bytes = b };
        while (true) {
            const at = x.at;
            const e = x.next() orelse return at;
            const f = y.next() orelse return at;
            if (e.ino != f.ino or !std.mem.eql(u8, e.name, f.name)) return at;
        }
    }

    /// Moves the entries kept together at the start of `pool`.
    fn compact(self: *Names) void {
        var from: usize = 0;
        var to: usize = 0;
        while (from < self.end) {
            const slot = ext4.le32(self.pool, from);
            const size = head_len + ext4.le32(self.pool, from + 4);
            const b = &self.blks.items[slot];
            const mine = switch (b.state) {
                .free => false,
                .unread, .read => b.at == from + head_len,
            };
            if (mine) {
                @memmove(self.pool[to..][0..size], self.pool[from..][0..size]);
                b.at = @intCast(to + head_len);
                to += size;
            }
            from += size;
        }
        self.end = to;
    }

    // --- Entries by inode.

    /// False when the inode is not found by this entry: it has `links_max` others, or the table
    /// is full.
    fn addPair(self: *Names, ino: u32, blk: u32) bool {
        var p = self.pairs.head(ino).*;
        var links: u32 = 0;
        for (0..self.pairs.items.len) |_| {
            if (p == none) break;
            if (self.pairs.items[p].ino == ino) links += 1;
            if (links == links_max) return false;
            p = self.pairs.items[p].next;
        }
        if (self.pairs.add(.{ .ino = ino, .blk = blk, .next = none }) != null) return true;
        self.left_out = true;
        return false;
    }

    /// Forgets the entries of block slot `blk` from byte `from` of its list.
    fn forget(self: *Names, blk: u32, from: usize) void {
        var it: Kept = .{ .bytes = self.listOf(&self.blks.items[blk]), .at = from };
        while (it.next()) |e| self.removePair(e.ino, blk);
    }

    fn removePair(self: *Names, ino: u32, blk: u32) void {
        var at = self.pairs.head(ino).*;
        for (0..self.pairs.items.len) |_| {
            if (at == none) return;
            const p = &self.pairs.items[at];
            if (p.ino == ino and p.blk == blk) return self.pairs.remove(at);
            at = p.next;
        }
    }

    /// The directory whose entries block `b` holds.
    pub fn holder(self: *const Names, b: u64) ?u32 {
        const at = self.blks.find(std.math.cast(u32, b) orelse return null) orelse return null;
        const blk = &self.blks.items[at];
        return if (blk.lists) null else self.dirs.items[blk.dir].ino;
    }

    /// The directory whose blocks block `b` lists.
    pub fn lister(self: *const Names, b: u64) ?u32 {
        const at = self.blks.find(std.math.cast(u32, b) orelse return null) orelse return null;
        const blk = &self.blks.items[at];
        return if (blk.lists) self.dirs.items[blk.dir].ino else null;
    }

    /// Whether some block of `r` is a directory's.
    pub fn holdsAny(self: *const Names, r: ext4.Range) bool {
        for (self.blks.items[0..self.blks.high]) |*b| {
            switch (b.state) {
                .free => {},
                .unread, .read => if (b.block >= r.start and b.block - r.start < r.len) return true,
            }
        }
        return false;
    }

    /// Whether each entry of directory `ino` is known, and found by `has`.
    pub fn whole(self: *const Names, ino: u32) bool {
        const d = &self.dirs.items[self.dirs.find(ino) orelse return false];
        if (isUnread(d.state) or d.refused) return false;
        var at = d.first;
        for (0..dir_blocks_max) |_| {
            if (at == none) return true;
            const b = &self.blks.items[at];
            if (!b.whole or b.unfound) return false;
            at = b.after;
        }
        return at == none;
    }

    /// Whether an entry `name` of directory `parent` names inode `ino`.
    pub fn has(self: *const Names, parent: u32, ino: u32, name: []const u8) bool {
        const d = self.dirs.find(parent) orelse return false;
        var at = self.pairs.head(ino).*;
        for (0..self.pairs.items.len) |_| {
            if (at == none) return false;
            const p = &self.pairs.items[at];
            at = p.next;
            if (p.ino != ino) continue;
            const b = &self.blks.items[p.blk];
            if (b.dir != d) continue;
            var it: Kept = .{ .bytes = self.listOf(b) };
            while (it.next()) |e| {
                if (e.ino == ino and std.mem.eql(u8, e.name, name)) return true;
            }
        }
        return false;
    }

    /// The entries known of directory `ino`, one at a time.
    pub fn entries(self: *const Names, ino: u32) Entries {
        const d = self.dirs.find(ino) orelse return .{ .names = self, .blk = none };
        return .{ .names = self, .blk = self.dirs.items[d].first };
    }

    pub const Entries = struct {
        names: *const Names,
        /// The block being read, and the entry in it.
        blk: u32,
        at: usize = 0,

        pub const Entry = struct { block: u64, ino: u32, name: []const u8 };

        pub fn next(self: *Entries) ?Entry {
            for (0..dir_blocks_max + 1) |_| {
                if (self.blk == none) return null;
                const b = &self.names.blks.items[self.blk];
                var it: Kept = .{ .bytes = self.names.listOf(b), .at = self.at };
                if (it.next()) |e| {
                    self.at = it.at;
                    return .{ .block = b.block, .ino = e.ino, .name = e.name };
                }
                self.blk = b.after;
                self.at = 0;
            }
            return null;
        }
    };

    /// The entries known that name inode `ino`, one at a time: first the one `of` gives.
    pub fn named(self: *const Names, ino: u32) ByInode {
        return .{ .names = self, .ino = ino, .pair = self.pairs.head(ino).* };
    }

    pub const ByInode = struct {
        names: *const Names,
        ino: u32,
        /// The next pair to look at, the block being read, and the place in it.
        pair: u32,
        blk: u32 = none,
        at: usize = 0,
        /// The blocks read: one that names the inode twice has two pairs.
        read: [links_max]u32 = undefined,
        read_len: usize = 0,

        pub fn next(self: *ByInode) ?Found {
            while (true) {
                if (self.blk != none) {
                    const b = &self.names.blks.items[self.blk];
                    var it: Kept = .{ .bytes = self.names.listOf(b), .at = self.at };
                    while (it.next()) |e| {
                        if (e.ino != self.ino) continue;
                        self.at = it.at;
                        return .{ .parent = self.names.dirs.items[b.dir].ino, .name = e.name };
                    }
                }
                self.blk = self.nextBlk() orelse return null;
                self.at = 0;
            }
        }

        fn nextBlk(self: *ByInode) ?u32 {
            for (0..self.names.pairs.items.len) |_| {
                if (self.pair == none) return null;
                const p = &self.names.pairs.items[self.pair];
                self.pair = p.next;
                if (p.ino != self.ino) continue;
                if (std.mem.indexOfScalar(u32, self.read[0..self.read_len], p.blk) != null) continue;
                if (self.read_len == self.read.len) return null;
                self.read[self.read_len] = p.blk;
                self.read_len += 1;
                return p.blk;
            }
            return null;
        }
    };

    /// The entry that names inode `ino`, or null when none known does. Of several, the newest.
    pub fn of(self: *const Names, ino: u32) ?Found {
        const b = &self.blks.items[self.pairs.items[self.pairs.find(ino) orelse return null].blk];
        var it: Kept = .{ .bytes = self.listOf(b) };
        while (it.next()) |e| {
            if (e.ino == ino) return .{ .parent = self.dirs.items[b.dir].ino, .name = e.name };
        }
        return null;
    }
};

// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// Directories for the tests: each of one block, its entries as ext4 writes them.
pub const testing_dirs = struct {
    pub const Entry = struct { ino: u32, name: []const u8, file_type: u8 = 2 };

    /// A directory block of `entries`, the last taking the rest of it.
    pub fn block(entries: []const Entry) Block {
        var b: Block = @splat(0);
        var at: usize = 0;
        for (entries, 0..) |e, i| {
            const rec = if (i + 1 == entries.len) block_size - at else std.mem.alignForward(usize, 8 + e.name.len, 4);
            std.mem.writeInt(u32, b[at..][0..4], e.ino, .little);
            std.mem.writeInt(u16, b[at + 4 ..][0..2], @intCast(rec), .little);
            b[at + 6] = @intCast(e.name.len);
            b[at + 7] = e.file_type;
            @memcpy(b[at + 8 ..][0..e.name.len], e.name);
            at += rec;
        }
        if (entries.len == 0) std.mem.writeInt(u16, b[4..6], block_size, .little);
        return b;
    }

    /// Directory `ino` is block `b`, which holds `entries`.
    pub fn dir(n: *Names, ino: u32, b: u64, entries: []const Entry) void {
        n.take(ino, .{ .blocks = .{ .gen = 1, .exts = &.{.{ .lblk = 0, .pblk = b, .len = 1 }} } });
        n.store(b, &block(entries), false);
    }
};
const dir = testing_dirs.dir;
const dirBlock = testing_dirs.block;
const Named = testing_dirs.Entry;

const small: Limits = .{ .names = 64, .bytes = 1 << 16, .dirs = 16, .blocks = 32 };

fn expectNamed(n: *const Names, ino: u32, parent: u32, name: []const u8) !void {
    const f = n.of(ino) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(parent, f.parent);
    try testing.expectEqualStrings(name, f.name);
}

test "an inode is named while an entry names it, by whichever of its names is left" {
    var n = try Names.init(testing.allocator, small, 1000);
    defer n.deinit(testing.allocator);
    dir(&n, 2, 10, &.{ .{ .ino = 11, .name = "a", .file_type = 1 }, .{ .ino = 12, .name = "d" }, .{ .ino = 11, .name = "b", .file_type = 1 } });
    dir(&n, 12, 20, &.{.{ .ino = 11, .name = "c", .file_type = 1 }});
    try expectNamed(&n, 11, 12, "c");
    // The newest name goes: one it had before is still its own.
    dir(&n, 12, 20, &.{});
    try expectNamed(&n, 11, 2, "a");
    dir(&n, 2, 10, &.{ .{ .ino = 12, .name = "d" }, .{ .ino = 11, .name = "b", .file_type = 1 } });
    try expectNamed(&n, 11, 2, "b");
    dir(&n, 2, 10, &.{.{ .ino = 12, .name = "d" }});
    try testing.expect(n.of(11) == null);
    try testing.expectEqual(@as(u32, 1), n.pairs.used);
    // A directory that goes takes the names in it along.
    dir(&n, 12, 20, &.{.{ .ino = 13, .name = "x", .file_type = 1 }});
    n.take(12, .no_directory);
    try testing.expect(n.of(13) == null);
    try testing.expect(!n.holds(20));
    // Its inode taken again by another directory starts with none of its entries.
    dir(&n, 12, 20, &.{.{ .ino = 13, .name = "x", .file_type = 1 }});
    n.take(12, .{ .blocks = .{ .gen = 2, .exts = &.{.{ .lblk = 0, .pblk = 20, .len = 1 }} } });
    try testing.expect(n.of(13) == null);
}

test "each name an inode has is given once, the one it goes by first" {
    var n = try Names.init(testing.allocator, small, 1000);
    defer n.deinit(testing.allocator);
    dir(&n, 2, 10, &.{ .{ .ino = 11, .name = "a", .file_type = 1 }, .{ .ino = 12, .name = "d" }, .{ .ino = 11, .name = "b", .file_type = 1 } });
    dir(&n, 12, 20, &.{ .{ .ino = 13, .name = "x", .file_type = 1 }, .{ .ino = 11, .name = "c", .file_type = 1 } });
    var it = n.named(11);
    const first = it.next() orelse return error.NoName;
    const goes_by = n.of(11) orelse return error.NoName;
    try testing.expectEqualStrings(goes_by.name, first.name);
    for ([_]Found{ .{ .parent = 12, .name = "c" }, .{ .parent = 2, .name = "a" }, .{ .parent = 2, .name = "b" } }, 0..) |want, i| {
        const got = if (i == 0) first else it.next() orelse return error.NoName;
        try testing.expectEqual(want.parent, got.parent);
        try testing.expectEqualStrings(want.name, got.name);
    }
    try testing.expect(it.next() == null);
    var nobody = n.named(99);
    try testing.expect(nobody.next() == null);
}

test "what is not read yet is given once, directories first, and names nothing until then" {
    var n = try Names.init(testing.allocator, small, 1000);
    defer n.deinit(testing.allocator);
    n.expect(2);
    n.expect(2);
    try testing.expectEqual(@as(u32, 2), n.nextUnread().?.dir);
    n.take(2, .{ .blocks = .{ .gen = 1, .exts = &.{.{ .lblk = 0, .pblk = 10, .len = 2 }} } });
    try testing.expectEqual(@as(u64, 10), n.nextUnread().?.block);
    n.store(10, &dirBlock(&.{.{ .ino = 12, .name = "d" }}), true);
    try testing.expectEqual(@as(u32, 12), n.nextUnread().?.dir);
    // An inode that is none after all is not asked for again.
    n.take(12, .no_directory);
    try testing.expectEqual(@as(u64, 11), n.nextUnread().?.block);
    n.refuseBlock(11);
    try testing.expect(n.nextUnread() == null);
    try testing.expect(!n.unread());
    // A directory that grows is read where it grew, and keeps what was read before.
    n.take(2, .{ .blocks = .{ .gen = 1, .exts = &.{.{ .lblk = 0, .pblk = 10, .len = 3 }} } });
    try testing.expectEqual(@as(u64, 12), n.nextUnread().?.block);
    try expectNamed(&n, 12, 2, "d");
}

test "a block two directories claim is the last one's, and one given twice is known once" {
    var n = try Names.init(testing.allocator, small, 1000);
    defer n.deinit(testing.allocator);
    n.take(2, .{ .blocks = .{ .gen = 1, .exts = &.{ .{ .lblk = 0, .pblk = 10, .len = 3 }, .{ .lblk = 3, .pblk = 11, .len = 1 } } } });
    try testing.expectEqual(@as(u32, 3), n.blks.used);
    n.store(11, &dirBlock(&.{.{ .ino = 20, .name = "f", .file_type = 1 }}), false);
    n.take(3, .{ .blocks = .{ .gen = 1, .exts = &.{.{ .lblk = 0, .pblk = 11, .len = 1 }} } });
    try testing.expect(n.of(20) == null);
    n.store(11, &dirBlock(&.{.{ .ino = 20, .name = "f", .file_type = 1 }}), false);
    try expectNamed(&n, 20, 3, "f");
    n.take(2, .no_directory);
    try expectNamed(&n, 20, 3, "f");
    try testing.expectEqual(@as(u32, 1), n.blks.used);
}

test "past the room, files are left out before directories, and what is left out has no name" {
    var n = try Names.init(testing.allocator, small, 1000);
    defer n.deinit(testing.allocator);
    // 40 files and 8 directories in one block: three quarters of the 64 names are 48.
    var many: [48]Named = undefined;
    var text: [48][4]u8 = undefined;
    for (&many, &text, 0..) |*e, *t, i| {
        e.* = .{ .ino = @intCast(100 + i), .name = std.fmt.bufPrint(t, "n{d}", .{i}) catch unreachable, .file_type = if (i % 6 == 0) 2 else 1 };
    }
    n.take(2, .{ .blocks = .{ .gen = 1, .exts = &.{.{ .lblk = 0, .pblk = 10, .len = 3 }} } });
    n.store(10, &dirBlock(&many), true);
    try expectNamed(&n, 101, 2, "n1");
    for (&many) |*e| e.ino += 100;
    n.store(11, &dirBlock(&many), true);
    try testing.expect(n.of(201) == null);
    try expectNamed(&n, 200, 2, "n0");
    // What changes still has the last of it.
    n.store(12, &dirBlock(&.{.{ .ino = 300, .name = "new", .file_type = 1 }}), false);
    try expectNamed(&n, 300, 2, "new");
    for (&many) |*e| e.ino += 100;
    n.store(12, &dirBlock(&many), false);
    try testing.expect(n.of(301) == null);
    try testing.expect(n.pairs.used <= 64);
    // Room comes back with the names that go.
    n.store(10, &dirBlock(&.{}), false);
    n.store(12, &dirBlock(&many), false);
    try expectNamed(&n, 301, 2, "n1");
}

test "an inode of more names than are kept is named by some of them, or by none" {
    var n = try Names.init(testing.allocator, .{ .names = 512, .bytes = 1 << 16, .dirs = 16, .blocks = 32 }, 1000);
    defer n.deinit(testing.allocator);
    var many: [links_max + 10]Named = undefined;
    var text: [links_max + 10][4]u8 = undefined;
    for (&many, &text, 0..) |*e, *t, i| e.* = .{ .ino = 50, .name = std.fmt.bufPrint(t, "l{d}", .{i}) catch unreachable, .file_type = 1 };
    dir(&n, 2, 10, &many);
    try testing.expectEqual(@as(u32, links_max), n.pairs.used);
    try testing.expect(n.of(50) != null);
    dir(&n, 2, 10, many[links_max..]);
    if (n.of(50)) |f| try testing.expect(std.mem.startsWith(u8, f.name, "l"));
    dir(&n, 2, 10, &.{});
    try testing.expect(n.of(50) == null);
    try testing.expectEqual(@as(u32, 0), n.pairs.used);
}

test "names are the disk's after any run of changes, whatever room there is" {
    for (0..40) |seed| try againstModel(seed);
}

/// Random directories changed, moved, dropped and read again, held to a plain list of what each
/// block holds: a name given is one the list has, and with room for all, each one it has is given.
fn againstModel(seed: u64) !void {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const roomy = seed % 2 == 0;
    var n = try Names.init(gpa, .{ .names = if (roomy) 4096 else 200, .bytes = if (roomy) 1 << 17 else 40 << 10, .dirs = if (roomy) 32 else 9, .blocks = if (roomy) 64 else 10, .key = seed *% 0x2545_F491_4F6C_DD1D }, 1000);
    defer n.deinit(gpa);
    const Model = struct { ino: u32, entries: [60]Named, count: usize, live: bool };
    const model = try gpa.alloc(Model, 12);
    defer gpa.free(model);
    var text: [200][40]u8 = undefined;
    for (&text, 0..) |*t, i| {
        @memset(t, 'x');
        _ = try std.fmt.bufPrint(t, "{d}-", .{i});
    }
    for (model, 0..) |*m, i| m.* = .{ .ino = @intCast(2 + i), .entries = undefined, .count = 0, .live = false };
    for (0..400) |_| {
        const i = rand.uintLessThan(usize, model.len);
        const m = &model[i];
        const block: u64 = 100 + i;
        switch (rand.uintLessThan(u8, 10)) {
            0 => {
                m.live = false;
                n.take(m.ino, .no_directory);
            },
            1 => if (rand.uintLessThan(u8, 8) == 0) {
                n.clear();
                for (model) |*x| x.live = false;
            },
            else => {
                // Entries go and come anywhere in the block, and the others keep their order.
                var next: [60]Named = undefined;
                var count: usize = 0;
                for (m.entries[0..m.count]) |e| {
                    if (rand.uintLessThan(u8, 8) == 0) continue;
                    if (rand.uintLessThan(u8, 8) == 0 and count < next.len) {
                        next[count] = random(rand, &text);
                        count += 1;
                    }
                    if (count < next.len) next[count] = e;
                    count = @min(count + 1, next.len);
                }
                for (0..rand.uintLessThan(usize, 8)) |_| if (count < next.len) {
                    next[count] = random(rand, &text);
                    count += 1;
                };
                m.live = true;
                m.count = count;
                m.entries = next;
                dir(&n, m.ino, block, m.entries[0..m.count]);
            },
        }
        for (300..420) |ino| {
            const f = n.of(@intCast(ino));
            var any = false;
            var same = false;
            for (model) |*x| if (x.live) for (x.entries[0..x.count]) |e| {
                if (e.ino != ino) continue;
                any = true;
                if (f) |g| same = same or (g.parent == x.ino and std.mem.eql(u8, g.name, e.name));
            };
            if (f != null) try testing.expect(same) else if (roomy) try testing.expect(!any);
        }
    }
    n.clear();
    try testing.expectEqual(@as(usize, 0), n.live);
}

fn random(rand: std.Random, text: *const [200][40]u8) Named {
    const t = &text[rand.uintLessThan(usize, text.len)];
    return .{ .ino = 300 + rand.uintLessThan(u32, 120), .name = t[0 .. 4 + rand.uintLessThan(usize, 36)], .file_type = 1 };
}
