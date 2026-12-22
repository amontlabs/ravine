//! What one transaction of the guest's journal costs at most: root inside writes its journal as it
//! likes, and the observer reads, compares and says what is in it while the guest's disk, and a
//! checkpoint that waits for it, stand still.

const std = @import("std");
const observer = @import("observer.zig");
const ext4 = @import("ext4.zig");
const jbd2 = @import("jbd2.zig");
const testing = std.testing;
const gpa = testing.allocator;
const bs = ext4.block_size;

fn le16(b: []u8, o: usize, v: u16) void {
    std.mem.writeInt(u16, b[o..][0..2], v, .little);
}
fn le32(b: []u8, o: usize, v: u32) void {
    std.mem.writeInt(u32, b[o..][0..4], v, .little);
}
fn be16(b: []u8, o: usize, v: u16) void {
    std.mem.writeInt(u16, b[o..][0..2], v, .big);
}
fn be32(b: []u8, o: usize, v: u32) void {
    std.mem.writeInt(u32, b[o..][0..4], v, .big);
}

/// The root of an extent tree whose entries are pairs: `(logical block, physical block)` of one
/// block each in a leaf, `(logical block, child)` above.
fn root(depth: u16, entries: []const [2]u32) [60]u8 {
    var b: [60]u8 = @splat(0);
    node(&b, 4, depth, entries);
    return b;
}

fn node(b: []u8, max: u16, depth: u16, entries: []const [2]u32) void {
    le16(b, 0, 0xF30A);
    le16(b, 2, @intCast(entries.len));
    le16(b, 4, max);
    le16(b, 6, depth);
    for (entries, 0..) |e, i| {
        const at = 12 + 12 * i;
        le32(b, at, e[0]);
        if (depth == 0) {
            le16(b, at + 4, 1);
            le32(b, at + 8, e[1]);
        } else le32(b, at + 4, e[1]);
    }
}

/// An inode of 128 bytes, the `index`th of `table`.
fn inode(table: []u8, index: usize, mode: u16, size: u32, iblock: *const [60]u8, gen: u32) void {
    const b = table[index * 128 ..][0..128];
    @memset(b, 0);
    le16(b, 0, mode);
    le32(b, 4, size);
    le16(b, 26, 1);
    le32(b, 32, ext4.extents_flag);
    b[40..100].* = iblock.*;
    le32(b, 100, gen);
}

/// Directory entries of 12 bytes, `names` of them, each two letters for inode `ino`; the last
/// takes the rest of the block.
fn dirBlock(b: []u8, names: usize, ino: u32) void {
    @memset(b, 0);
    for (0..names) |i| {
        const e = b[i * 12 ..];
        le32(e, 0, ino);
        le16(e, 4, if (i + 1 == names) @intCast(bs - i * 12) else 12);
        e[6] = 3;
        e[7] = 1;
        e[8] = @intCast('0' + i % 64);
        e[9] = @intCast('0' + i / 64);
        e[10] = 'x';
    }
}

/// A filesystem as root inside may write one: one group of 32,768 inodes in a table of 1,024
/// blocks at 100, a journal of 1,100 blocks at 1,200, the root directory's 1,018 blocks at 2,400,
/// and 64 blocks for the nodes of extent trees at 3,500.
const Guest = struct {
    const blocks: u32 = 4096;
    const itable: u32 = 100;
    const journal: u32 = 1200;
    const journal_len: u32 = 1100;
    const dirs: u32 = 2400;
    const nodes: u32 = 3500;
    /// The most blocks one transaction can hold: the observer keeps 1,024, the descriptors and the
    /// commit among them.
    const tags_max: u32 = 1018;

    disk: []u8,
    obs: observer.Observer = undefined,
    facts: u64 = 0,
    gaps: u64 = 0,
    /// What the gaps of events left out stand for, and how many there were.
    left_out: u64 = 0,
    left_out_gaps: u64 = 0,
    reads: u64 = 0,

    fn init(g: *Guest, dir_names: usize, limits: observer.Limits) !void {
        g.* = .{ .disk = try gpa.alloc(u8, @as(usize, blocks) * bs) };
        @memset(g.disk, 0);
        const sb = g.disk[1024..2048];
        le32(sb, 0, 32768);
        le32(sb, 4, blocks);
        le32(sb, 24, 2);
        le32(sb, 32, 32768);
        le32(sb, 40, 32768);
        le16(sb, 56, 0xEF53);
        le32(sb, 76, 1);
        le16(sb, 88, 128);
        le32(sb, 0x5C, ext4.compat_has_journal);
        le32(sb, 0x60, ext4.incompat_filetype | ext4.incompat_extents);
        le32(sb, 0x64, ext4.ro_sparse_super);
        le32(sb, 0xE0, 8);
        const gd = g.at(1);
        le32(gd, 0, 2);
        le32(gd, 4, 3);
        le32(gd, 8, itable);
        const table = g.disk[@as(usize, itable) * bs ..];
        var dir_root = root(0, &.{.{ 0, dirs }});
        le16(&dir_root, 12 + 4, tags_max);
        inode(table, 1, 0x41ED, tags_max * bs, &dir_root, 1);
        for (0..tags_max) |i| dirBlock(g.at(dirs + @as(u32, @intCast(i))), dir_names, 40);
        var journal_root = root(0, &.{.{ 0, journal }});
        le16(&journal_root, 12 + 4, journal_len);
        inode(table, 7, 0x8180, journal_len * bs, &journal_root, 1);
        const js = g.at(journal);
        be32(js, 0, jbd2.magic);
        be32(js, 4, jbd2.block_super_v2);
        be32(js, 0xC, bs);
        be32(js, 0x10, journal_len);
        be32(js, 0x14, 1);
        be32(js, 0x18, 1);
        g.obs = try observer.Observer.init(gpa, .{ .ctx = g, .read = read }, .{ .ctx = g, .emit = emit }, 7, limits);
    }

    fn deinit(g: *Guest) void {
        g.obs.deinit();
        gpa.free(g.disk);
    }

    fn at(g: *Guest, b: u32) []u8 {
        return g.disk[@as(usize, b) * bs ..][0..bs];
    }

    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const g: *Guest = @ptrCast(@alignCast(ctx));
        g.reads += 1;
        out.* = g.at(@intCast(b))[0..bs].*;
    }

    fn emit(ctx: *anyopaque, ev: observer.Event) void {
        const g: *Guest = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .fact => g.facts += 1,
            .gap => |gap| switch (gap.reason) {
                .left_out => {
                    g.left_out += gap.events;
                    g.left_out_gaps += 1;
                },
                else => g.gaps += 1,
            },
            .commit => {},
        }
    }

    /// The guest writes one transaction of `tags` blocks, `first` and those after it, each as
    /// `fill` makes it, and its commit.
    fn commit(g: *Guest, first: u32, tags: u32, ctx: anytype) void {
        g.facts = 0;
        g.gaps = 0;
        g.left_out = 0;
        g.left_out_gaps = 0;
        g.reads = 0;
        var one: ext4.Block = undefined;
        var pos: u32 = 1;
        var tag: u32 = 0;
        while (tag < tags) {
            const here = @min(500, tags - tag);
            @memset(&one, 0);
            be32(&one, 0, jbd2.magic);
            be32(&one, 4, jbd2.block_descriptor);
            be32(&one, 8, 1);
            var o: usize = 12;
            for (0..here) |i| {
                be32(&one, o, first + tag + @as(u32, @intCast(i)));
                var flags: u16 = if (i == 0) 0 else jbd2.flag_same_uuid;
                if (i + 1 == here) flags |= jbd2.flag_last;
                be16(&one, o + 6, flags);
                o += if (i == 0) 8 + 16 else 8;
            }
            g.obs.written(journal + pos, &one);
            pos += 1;
            for (0..here) |i| {
                @memset(&one, 0);
                ctx.fill(&one, tag + @as(u32, @intCast(i)));
                g.obs.written(journal + pos, &one);
                pos += 1;
            }
            tag += here;
        }
        @memset(&one, 0);
        be32(&one, 0, jbd2.magic);
        be32(&one, 4, jbd2.block_commit);
        be32(&one, 8, 1);
        g.obs.written(journal + pos, &one);
    }

    fn said(g: *const Guest) u64 {
        return g.facts + g.gaps;
    }
};

/// Every inode of the table's blocks taken into use, all with one extent tree.
const Files = struct {
    tree: [60]u8,

    fn fill(f: Files, b: *ext4.Block, i: u32) void {
        for (0..32) |j| inode(b, j, 0x8180, 512 * bs, &f.tree, (1 + i) * 32 + @as(u32, @intCast(j)) + 1);
    }
};

/// Every block of the root directory given more names of one inode.
const Names = struct {
    names: usize,

    fn fill(n: Names, b: *ext4.Block, _: u32) void {
        dirBlock(b, n.names, 40);
    }
};

/// The nodes of a tree of 512 extents in the guest's blocks for them, and its root.
fn wideTree(g: *Guest) [60]u8 {
    for (0..2) |l| {
        var e: [256][2]u32 = undefined;
        for (&e, 0..) |*x, i| x.* = .{ @intCast(l * 256 + i), @intCast(3570 + l * 256 + i) };
        node(g.at(Guest.nodes + @as(u32, @intCast(l))), 340, 0, &e);
    }
    return root(1, &.{ .{ 0, Guest.nodes }, .{ 256, Guest.nodes + 1 } });
}

/// As `wideTree`, of 63 leaves that hold nothing: all to read and nothing to say.
fn hollowTree(g: *Guest) [60]u8 {
    var e: [63][2]u32 = undefined;
    for (&e, 1..) |*x, i| {
        x.* = .{ 0, Guest.nodes + @as(u32, @intCast(i)) };
        node(g.at(Guest.nodes + @as(u32, @intCast(i))), 340, 0, &.{});
    }
    node(g.at(Guest.nodes), 340, 1, &e);
    return root(2, &.{.{ 0, Guest.nodes }});
}

test "a transaction says as many events as it may, and one gap says exactly how many more there were" {
    const all = std.math.maxInt(u32);
    const Shape = enum { files, hollow_files, names };
    for ([_]Shape{ .files, .hollow_files, .names }) |shape| {
        var whole: u64 = 0;
        for ([_]u32{ all, 0, 1, 700, all }) |said| {
            var g: Guest = undefined;
            try g.init(20, .{ .said = said });
            defer g.deinit();
            switch (shape) {
                .files => g.commit(Guest.itable + 1, 12, Files{ .tree = wideTree(&g) }),
                .hollow_files => g.commit(Guest.itable + 1, 12, Files{ .tree = hollowTree(&g) }),
                .names => g.commit(Guest.dirs, 12, Names{ .names = 340 }),
            }
            if (whole == 0) whole = g.said() + g.left_out;
            try testing.expect(whole > 700);
            try testing.expectEqual(whole, g.said() + g.left_out);
            // What one change of a file's blocks leaves out joins the transaction's one gap.
            if (said == all) {
                const of_blocks: u64 = if (shape == .files) 12 * 32 * (512 / 4 - 64) else 0;
                try testing.expectEqual(of_blocks, g.left_out);
            } else try testing.expectEqual(@as(u64, said), g.said());
            try testing.expectEqual(@as(u64, @intFromBool(g.left_out > 0)), g.left_out_gaps);
        }
    }
}

test "the largest transaction of root's own making says and reads no more than its budget" {
    const limits: observer.Limits = .{};
    for ([_]bool{ false, true }) |hollow| {
        var g: Guest = undefined;
        try g.init(1, .{});
        defer g.deinit();
        const tree = if (hollow) hollowTree(&g) else wideTree(&g);
        g.commit(Guest.itable + 1, Guest.tags_max, Files{ .tree = tree });
        try testing.expect(g.said() <= limits.said);
        // The trees, one block of each tag as it was, and the inodes said once no name came.
        try testing.expect(g.reads <= limits.tree_reads + Guest.tags_max + 64);
        // The observer goes on: the next transaction has a budget of its own.
        try testing.expectEqual(@as(u32, 2), g.obs.next_seq);
    }
}

test "names of one inode that come to a block beside others of it are links, none a rename" {
    var g: Guest = undefined;
    try g.init(170, .{});
    defer g.deinit();
    // 170 names of one inode stay, and 170 more come: each is a link, none a rename.
    g.commit(Guest.dirs, 1, Names{ .names = 340 });
    try testing.expectEqual(@as(u64, 170), g.facts);
    try testing.expectEqual(@as(u64, 0), g.gaps);
}
