//! The names `names.zig` has no room for, read from the disk when a path needs one
//! (`file-changes-from-outside-v2`).
//!
//! A directory is found through its "..", and any other file, which says nowhere what names it, through
//! the directory it was last seen in. Where that is not known, one walk of the inode tables notes the
//! directory of each entry of the disk, made as far as a name is missed. What is noted is only where to
//! look: a name is always one its directory holds now.
//!
//! The guest's write is held meanwhile, so each call of the write hook has a budget of blocks read here
//! (`reads_max`). Past it a name is not found, and the walk goes on at the next call that misses one.

const std = @import("std");
const ext4 = @import("ext4.zig");
const names = @import("names.zig");

const Block = ext4.Block;
const block_size = ext4.block_size;

/// Blocks read in one call of the write hook: more than any one block of an inode table leads to, which
/// holds 32 inodes at most.
pub const reads_max = 36 << 10;
/// The most blocks of one directory read for a name.
const dir_blocks_max = 1024;
/// The most blocks of an extent tree read for one directory.
const tree_max = 64;
/// The most inodes whose directory is noted: at most one a slot, by the inode's number.
const parents_max = 1 << 20;

/// `ino` is 0 in a slot that holds none.
const Parent = struct { ino: u32 = 0, dir: u32 = 0 };

pub const Search = struct {
    /// By inode number modulo the length, a power of two.
    parents: []Parent = &.{},
    /// The next inode the walk reads; 0 before the first search, and past the last once it is over.
    walk_ino: u64 = 0,
    /// Blocks that may still be read in this call.
    left: usize = reads_max,
    disk: ext4.Reader = undefined,
    exts: []ext4.Extent = &.{},
    tree: [tree_max]u64 = undefined,
    /// The name found last.
    name: [255]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, inodes: u32) error{OutOfMemory}!Search {
        var s: Search = .{};
        errdefer s.deinit(gpa);
        const slots = std.math.ceilPowerOfTwoAssert(usize, @intCast(@min(parents_max, @as(u64, inodes) + 1)));
        s.parents = try names.untouched(gpa, Parent, slots);
        s.exts = try names.untouched(gpa, ext4.Extent, ext4.extents_max);
        return s;
    }

    pub fn deinit(self: *Search, gpa: std.mem.Allocator) void {
        names.release(gpa, Parent, self.parents);
        names.release(gpa, ext4.Extent, self.exts);
    }

    /// What was noted may have been missed since: the next search walks the disk again.
    pub fn restart(self: *Search) void {
        self.walk_ino = 0;
    }

    /// Notes that directory `dir` names inode `ino`. Before the first search nothing is noted: its walk
    /// sees it.
    pub fn seen(self: *Search, ino: u32, dir: u32) void {
        if (self.walk_ino > 0) self.setParent(ino, dir);
    }

    fn setParent(self: *Search, ino: u32, dir: u32) void {
        self.parents[ino & (self.parents.len - 1)] = .{ .ino = ino, .dir = dir };
    }

    fn parentSeen(self: *const Search, ino: u32) ?u32 {
        const p = self.parents[ino & (self.parents.len - 1)];
        return if (p.ino == ino) p.dir else null;
    }

    /// What names inode `ino` on the filesystem `geo` as `disk` reads it, or null when no directory
    /// read does. The name is good until the next call.
    pub fn find(self: *Search, geo: *const ext4.Geo, disk: ext4.Reader, ino: u32) ?names.Found {
        if (ino == 0 or ino > geo.inodes_count) return null;
        self.disk = disk;
        if (self.walk_ino == 0) {
            @memset(self.parents, .{});
            self.walk_ino = 1;
        }
        var tried = self.parentSeen(ino);
        if (tried) |dir| if (self.nameIn(geo, dir, ino)) |f| return f;
        if (self.parentOfDir(geo, ino)) |dir| return self.nameIn(geo, dir, ino);
        while (self.walk_ino <= geo.inodes_count and self.left > 0) {
            self.walkBlock(geo);
            const dir = self.parentSeen(ino) orelse continue;
            if (tried == dir) continue;
            if (self.nameIn(geo, dir, ino)) |f| return f;
            tried = dir;
        }
        return null;
    }

    /// Reads a block of the disk, as long as the call may.
    fn readCounted(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *Search = @ptrCast(@alignCast(ctx));
        if (self.left == 0) return error.Unreadable;
        self.left -= 1;
        return self.disk.get(b, out);
    }

    fn reader(self: *Search) ext4.Reader {
        return .{ .ctx = self, .read = readCounted };
    }

    /// The directory that holds directory `ino`, as its ".." says; null when it is no directory.
    fn parentOfDir(self: *Search, geo: *const ext4.Geo, ino: u32) ?u32 {
        const n = ext4.readInode(geo, self.reader(), ino) catch return null;
        const exts = self.dirExtents(geo, &n) orelse return null;
        if (exts.len == 0 or exts[0].lblk != 0) return null;
        var b: Block = undefined;
        self.reader().get(exts[0].pblk, &b) catch return null;
        // "." is the first entry, 12 bytes long, and ".." the second.
        if (ext4.le16(&b, 4) != 12 or b[18] != 2 or !std.mem.eql(u8, b[20..22], "..")) return null;
        return ext4.le32(&b, 12);
    }

    /// The extents of `n` when it is a directory in use whose tree reads.
    fn dirExtents(self: *Search, geo: *const ext4.Geo, n: *const ext4.Inode) ?[]const ext4.Extent {
        switch (n.kind()) {
            .dir => {},
            .file, .link, .other => return null,
        }
        if (!n.inUse()) return null;
        const got = ext4.extents(geo, n, self.reader(), self.exts, &self.tree) catch return null;
        return self.exts[0..got.extents];
    }

    /// The name directory `dir` holds for inode `ino`.
    fn nameIn(self: *Search, geo: *const ext4.Geo, dir: u32, ino: u32) ?names.Found {
        const n = ext4.readInode(geo, self.reader(), dir) catch return null;
        var b: Block = undefined;
        var left: usize = dir_blocks_max;
        for (self.dirExtents(geo, &n) orelse return null) |e| {
            for (0..@min(e.len, left)) |i| {
                self.reader().get(e.pblk + i, &b) catch continue;
                var it: ext4.Dirents = .{ .block = &b };
                while (it.next() catch null) |d| {
                    if (d.ino != ino) continue;
                    self.setParent(ino, dir);
                    @memcpy(self.name[0..d.name.len], d.name);
                    return .{ .parent = dir, .name = self.name[0..d.name.len] };
                }
            }
            left -|= e.len;
        }
        return null;
    }

    /// Reads one block of the inode tables and notes, for each entry of the directories in it, which one
    /// names it. The tables are read in order, so the walk needs no list of the directories still to read.
    fn walkBlock(self: *Search, geo: *const ext4.Geo) void {
        const per = block_size / geo.inode_size;
        const first: u32 = @intCast(self.walk_ino);
        const gi = (first - 1) / geo.ipg;
        const in_group = (first - 1) % geo.ipg;
        var block: Block = undefined;
        // How many inodes of a group were never used goes down as the kernel makes files: it is read
        // now. Where the group cannot be read its table is walked whole.
        const unused = if (self.reader().get(geo.groupBlock(gi), &block)) unused: {
            const g = geo.group(&block, gi);
            break :unused if (g.flags & ext4.bg_inode_uninit != 0) geo.ipg else g.unused;
        } else |_| 0;
        const never_used = in_group >= geo.ipg -| unused;
        // A block of the table that cannot be read is passed over.
        const read = !never_used and if (self.reader().get(geo.groups[gi].itable + in_group / per, &block)) true else |_| false;
        if (read) {
            for (0..per) |i| self.walkDir(geo, first + @as(u32, @intCast(i)), block[i * geo.inode_size ..][0..geo.inode_size]);
        }
        // What the call had no reads left for is walked again.
        if (self.left > 0) self.walk_ino += if (never_used) geo.ipg - in_group else per;
    }

    /// Notes each entry of inode `dir`, whose bytes are `bytes`, when it is a directory.
    fn walkDir(self: *Search, geo: *const ext4.Geo, dir: u32, bytes: []const u8) void {
        const n = ext4.Inode.parse(bytes) catch return;
        var b: Block = undefined;
        var left: usize = dir_blocks_max;
        for (self.dirExtents(geo, &n) orelse return) |e| {
            for (0..@min(e.len, left)) |i| {
                self.reader().get(e.pblk + i, &b) catch continue;
                var it: ext4.Dirents = .{ .block = &b };
                while (it.next() catch null) |d| self.setParent(d.ino, dir);
            }
            left -|= e.len;
        }
    }
};
