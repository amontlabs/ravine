//! What one call of the write hook costs at most: root inside writes its disk's journal as it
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

/// An inode of `inode_size` bytes, the `index`th of `table`.
fn inode(table: []u8, inode_size: u32, index: usize, mode: u16, size: u32, iblock: *const [60]u8, gen: u32) void {
    const b = table[index * inode_size ..][0..inode_size];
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

/// A filesystem of one group: an inode table of 1,024 blocks at 100, a journal of 1,100 blocks at
/// 1,200, the root directory's 1,018 blocks at 2,400, and 64 blocks for the nodes of extent trees at
/// 3,500. With inodes of 128 bytes, as root inside may make it, or of 256, as mke2fs does.
const Guest = struct {
    const itable: u32 = 100;
    const journal: u32 = 1200;
    const journal_len: u32 = 1100;
    const dirs: u32 = 2400;
    const nodes: u32 = 3500;
    const files_at: u32 = 4096;
    /// The most blocks one transaction can hold: the observer keeps 1,024, the descriptors and the
    /// commit among them.
    const tags_max: u32 = 1018;
    /// The most libkrun hands on in one call.
    const piece: usize = 1 << 20;

    const Of = struct { blocks: u32 = files_at, inode_size: u32 = 128 };

    disk: []u8,
    inode_size: u32,
    obs: observer.Observer = undefined,
    facts: u64 = 0,
    gaps: u64 = 0,
    /// What the gaps of events left out stand for, and how many there were.
    left_out: u64 = 0,
    left_out_gaps: u64 = 0,
    /// The transaction the last of those gaps named.
    last_cut: u32 = 0,
    /// The gaps that say a transaction was given up, or the log followed again.
    log_gaps: u64 = 0,
    reads: u64 = 0,

    fn init(g: *Guest, dir_names: usize, limits: observer.Limits) !void {
        return g.initOf(.{}, dir_names, limits);
    }

    fn initOf(g: *Guest, of: Of, dir_names: usize, limits: observer.Limits) !void {
        const inodes = 1024 * bs / of.inode_size;
        g.* = .{ .disk = try gpa.alloc(u8, @as(usize, of.blocks) * bs), .inode_size = of.inode_size };
        @memset(g.disk, 0);
        const sb = g.disk[1024..2048];
        le32(sb, 0, @intCast(inodes));
        le32(sb, 4, of.blocks);
        le32(sb, 24, 2);
        le32(sb, 32, 32768);
        le32(sb, 40, @intCast(inodes));
        le16(sb, 56, 0xEF53);
        le32(sb, 76, 1);
        le16(sb, 88, @intCast(of.inode_size));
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
        inode(table, of.inode_size, 1, 0x41ED, tags_max * bs, &dir_root, 1);
        for (0..tags_max) |i| dirBlock(g.at(dirs + @as(u32, @intCast(i))), dir_names, 40);
        var journal_root = root(0, &.{.{ 0, journal }});
        le16(&journal_root, 12 + 4, journal_len);
        inode(table, of.inode_size, 7, 0x8180, journal_len * bs, &journal_root, 1);
        const js = g.at(journal);
        be32(js, 0, jbd2.magic);
        be32(js, 4, jbd2.block_super_v2);
        be32(js, 0xC, bs);
        be32(js, 0x10, journal_len);
        be32(js, 0x14, 1);
        be32(js, 0x18, 1);
        g.obs = try observer.Observer.init(gpa, .{ .ctx = g, .read = read }, .{ .ctx = g, .emit = emit }, 7, limits);
        // The kernel says where its log starts before it writes its first transaction.
        be32(js, 0x1C, 1);
        g.obs.written(journal, js);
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
                    g.last_cut = gap.commit;
                },
                .transaction, .replayed_transaction, .resync => {
                    g.log_gaps += 1;
                    g.gaps += 1;
                },
                else => g.gaps += 1,
            },
            .commit => {},
        }
    }

    /// Adds to `out` transaction `seq` of `tags` blocks as the journal holds it: `ctx` says which
    /// block of the filesystem each is, and what it holds.
    fn log(out: *std.ArrayList(u8), seq: u32, tags: u32, ctx: anytype) !void {
        var tag: u32 = 0;
        while (tag < tags) {
            const here = @min(500, tags - tag);
            const desc = try control(out, jbd2.block_descriptor, seq);
            var o: usize = 12;
            for (0..here) |i| {
                be32(desc, o, ctx.at(tag + @as(u32, @intCast(i))));
                var flags: u16 = if (i == 0) 0 else jbd2.flag_same_uuid;
                if (i + 1 == here) flags |= jbd2.flag_last;
                be16(desc, o + 6, flags);
                o += if (i == 0) 8 + 16 else 8;
            }
            for (0..here) |i| ctx.fill(try block(out), tag + @as(u32, @intCast(i)));
            tag += here;
        }
        _ = try control(out, jbd2.block_commit, seq);
    }

    fn block(out: *std.ArrayList(u8)) !*ext4.Block {
        const b = try out.addManyAsSlice(gpa, bs);
        @memset(b, 0);
        return b[0..bs];
    }

    fn control(out: *std.ArrayList(u8), kind: u32, seq: u32) !*ext4.Block {
        const b = try block(out);
        be32(b, 0, jbd2.magic);
        be32(b, 4, kind);
        be32(b, 8, seq);
        return b;
    }

    /// The guest writes `bytes` at the start of its journal, and what is said and read is counted.
    fn write(g: *Guest, bytes: []const u8) void {
        g.writeAt(1, bytes);
    }

    /// As `write`, from position `pos` of the journal.
    fn writeAt(g: *Guest, pos: usize, bytes: []const u8) void {
        g.facts = 0;
        g.gaps = 0;
        g.left_out = 0;
        g.left_out_gaps = 0;
        g.reads = 0;
        var at_byte: usize = 0;
        while (at_byte < bytes.len) {
            const n = @min(piece, bytes.len - at_byte);
            g.obs.beginCall();
            defer g.obs.endCall();
            // One block after another: a kernel writes nothing of a transaction before the one
            // before it is on the disk.
            for (0..n / bs) |i| {
                const b = journal + @as(u32, @intCast(pos + at_byte / bs + i));
                @memcpy(g.at(b), bytes[at_byte + i * bs ..][0..bs]);
                g.obs.written(b, g.at(b));
            }
            at_byte += n;
        }
    }

    /// The guest writes one transaction of `tags` blocks.
    fn commit(g: *Guest, tags: u32, ctx: anytype) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try log(&out, 1, tags, ctx);
        g.write(out.items);
    }

    fn said(g: *const Guest) u64 {
        return g.facts + g.gaps;
    }
};

/// Every inode of the table's blocks after the first taken into use, all with one extent tree.
const Files = struct {
    tree: [60]u8,

    fn at(_: Files, i: u32) u32 {
        return Guest.itable + 1 + i;
    }

    fn fill(f: Files, b: *ext4.Block, i: u32) void {
        for (0..32) |j| inode(b, 128, j, 0x8180, 512 * bs, &f.tree, (1 + i) * 32 + @as(u32, @intCast(j)) + 1);
    }
};

/// As `Files`, each inode changed again by each transaction.
const Generation = struct {
    files: Files,
    n: u32,

    fn at(g: Generation, i: u32) u32 {
        return g.files.at(i);
    }

    fn fill(g: Generation, b: *ext4.Block, i: u32) void {
        // Taken from use and into it again, so that its blocks are said again.
        g.files.fill(b, i);
        for (0..32) |j| {
            le32(b, j * 128 + 100, g.n);
            le32(b, j * 128 + 40 + 56, g.n);
        }
    }
};

/// Every block of the root directory given more names of one inode.
const Names = struct {
    names: usize,

    fn at(_: Names, i: u32) u32 {
        return Guest.dirs + i;
    }

    fn fill(n: Names, b: *ext4.Block, _: u32) void {
        dirBlock(b, n.names, 40);
    }
};

/// One file taken into use in the table's second block, with `tree`.
const OneFile = struct {
    tree: [60]u8,

    fn at(_: OneFile, _: u32) u32 {
        return Guest.itable + 1;
    }

    fn fill(f: OneFile, b: *ext4.Block, _: u32) void {
        inode(b, 128, 0, 0x8180, 512 * bs, &f.tree, 33);
    }
};

/// What an install writes in one transaction: files made one after another, each of one run of
/// blocks of its own, and their names in the root directory, on a filesystem as mke2fs makes it.
const Install = struct {
    const per_block = bs / 256;
    const names_per_block = 256;
    const inode_blocks = 958;
    const files = inode_blocks * per_block;
    const tags = inode_blocks + (files + names_per_block - 1) / names_per_block;

    fn at(_: Install, i: u32) u32 {
        return if (i < inode_blocks) Guest.itable + 1 + i else Guest.dirs + i - inode_blocks;
    }

    fn fill(_: Install, b: *ext4.Block, i: u32) void {
        if (i < inode_blocks) {
            for (0..per_block) |j| {
                const n = i * per_block + @as(u32, @intCast(j));
                inode(b, 256, j, 0x81A4, bs, &root(0, &.{.{ 0, Guest.files_at + n }}), n + 1);
            }
            return;
        }
        const first = (i - inode_blocks) * names_per_block;
        const n = @min(names_per_block, files - first);
        for (0..n) |k| {
            const e = b[k * 16 ..];
            const file = first + @as(u32, @intCast(k));
            le32(e, 0, per_block + 1 + file);
            le16(e, 4, if (k + 1 == n) @intCast(bs - k * 16) else 16);
            e[6] = 8;
            e[7] = 1;
            e[8] = 'f';
            var rest = file;
            for (0..7) |d| {
                e[15 - d] = @intCast('0' + rest % 10);
                rest /= 10;
            }
        }
    }
};

/// The nodes of a tree of `extents` extents in the guest's blocks for them, and its root: a leaf
/// holds 340, as the kernel fills them.
fn treeOf(g: *Guest, extents: u32) [60]u8 {
    var tops: [2][2]u32 = undefined;
    var n: usize = 0;
    var from: u32 = 0;
    while (from < extents) : (n += 1) {
        const here = @min(340, extents - from);
        var e: [340][2]u32 = undefined;
        for (e[0..here], 0..) |*x, i| x.* = .{ from + @as(u32, @intCast(i)), 3570 + from + @as(u32, @intCast(i)) };
        const b = Guest.nodes + @as(u32, @intCast(n));
        node(g.at(b), 340, 0, e[0..here]);
        tops[n] = .{ from, b };
        from += here;
    }
    return root(1, tops[0..n]);
}

fn wideTree(g: *Guest) [60]u8 {
    return treeOf(g, 512);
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
                .files => try g.commit(12, Files{ .tree = wideTree(&g) }),
                .hollow_files => try g.commit(12, Files{ .tree = hollowTree(&g) }),
                .names => try g.commit(12, Names{ .names = 340 }),
            }
            if (whole == 0) whole = g.said() + g.left_out;
            try testing.expect(whole > 700);
            try testing.expectEqual(whole, g.said() + g.left_out);
            try testing.expectEqual(@min(whole, said), g.said());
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
        try g.commit(Guest.tags_max, Files{ .tree = tree });
        try testing.expect(g.said() <= limits.said);
        // The trees, and each block as it was: once for what the transaction does to its inodes, and
        // once to say it.
        try testing.expect(g.reads <= limits.tree_reads + 2 * Guest.tags_max + 64);
        // The observer goes on: the next transaction has a budget of its own.
        try testing.expectEqual(@as(u32, 2), g.obs.next.seq);
    }
}

test "names of one inode that come to a block beside others of it are links, none a rename" {
    var g: Guest = undefined;
    try g.init(170, .{});
    defer g.deinit();
    // 170 names of one inode stay, and 170 more come: each is a link, none a rename.
    try g.commit(1, Names{ .names = 340 });
    try testing.expectEqual(@as(u64, 170), g.facts);
    try testing.expectEqual(@as(u64, 0), g.gaps);
}

test "an ordinary file is said whole, whatever the runs of blocks it is in" {
    // 257: past what one leaf of a tree half full holds. 341: past one full leaf, so the root of
    // the tree changes. 512: the most the observer reads of one file.
    for ([_]u32{ 256, 257, 340, 341, 512 }) |extents| {
        var g: Guest = undefined;
        try g.init(1, .{});
        defer g.deinit();
        try g.commit(1, OneFile{ .tree = treeOf(&g, extents) });
        try testing.expectEqual(@as(u64, 0), g.left_out_gaps);
        try testing.expectEqual(@as(u64, 0), g.gaps);
        // That it was made, and its blocks four runs a fact.
        try testing.expectEqual(1 + (extents + 3) / 4, g.facts);
    }
}

test "the largest transaction an install makes, fifteen thousand files and their names, is said whole" {
    try testing.expect(Install.files > 15_000 and Install.tags <= Guest.tags_max);
    var g: Guest = undefined;
    try g.initOf(.{ .blocks = 32768, .inode_size = 256 }, 0, .{});
    defer g.deinit();
    try g.commit(Install.tags, Install{});
    try testing.expectEqual(@as(u64, 0), g.left_out_gaps);
    // Each file made, by its name, and holding its block.
    try testing.expectEqual(@as(u64, 2 * Install.files), g.facts);
}

test "one write of many transactions says and reads no more than one, and each it cuts has a gap of its own" {
    // Twenty-five transactions of eight blocks of inodes, under the 1 MiB libkrun hands on at once.
    const txns = 25;
    const tags = 8;
    const limits: observer.Limits = .{ .said = 5000, .tree_reads = 300 };
    for ([_]bool{ false, true }) |hollow| {
        var whole: u64 = 0;
        for ([_]observer.Limits{ .{ .said = std.math.maxInt(u32), .tree_reads = limits.tree_reads }, limits }) |l| {
            var g: Guest = undefined;
            try g.init(1, l);
            defer g.deinit();
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            const tree = if (hollow) hollowTree(&g) else wideTree(&g);
            for (1..txns + 1) |seq| try Guest.log(&out, @intCast(seq), tags, Generation{ .files = .{ .tree = tree }, .n = @intCast(seq) });
            try testing.expect(out.items.len <= Guest.piece);
            g.write(out.items);
            // Every one was applied, said or not.
            try testing.expectEqual(@as(u32, txns + 1), g.obs.next.seq);
            if (whole == 0) whole = g.said();
            try testing.expect(g.said() <= l.said);
            try testing.expectEqual(whole, g.said() + g.left_out);
            // The trees, and for each transaction the blocks as they were and the inodes said late.
            try testing.expect(g.reads <= limits.tree_reads + txns * (tags + 64));
            // A gap names the transaction it is of: the matcher doubts that one.
            try testing.expect(g.left_out_gaps <= txns);
            if (l.said == limits.said) try testing.expectEqual(@as(u32, txns), g.last_cut);
            // The next write has a budget of its own.
            out.clearRetainingCapacity();
            try Guest.log(&out, txns + 1, 1, OneFile{ .tree = root(0, &.{.{ 0, 3600 }}) });
            g.writeAt(1 + txns * (tags + 2), out.items);
            try testing.expectEqual(@as(u64, 0), g.left_out);
            try testing.expect(g.facts > 0);
        }
    }
}

test "past its budget a write still says each transaction given up and the log followed again" {
    var g: Guest = undefined;
    try g.init(1, .{ .said = 10 });
    defer g.deinit();
    const files: Files = .{ .tree = root(0, &.{.{ 0, 3600 }}) };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try Guest.log(&out, 1, 2, files);
    // The second one's last descriptor is none: its commit block comes, and it is never whole. A third is.
    const second = out.items.len;
    try Guest.log(&out, 2, 501, files);
    @memset(out.items[second + 501 * bs ..][0..bs], 0);
    try Guest.log(&out, 3, 1, files);
    g.write(out.items);
    try testing.expect(g.left_out > 0);
    // That nothing leads to the second one's commit block, that it was given up as the third begins, and
    // each of the third one's blocks, its commit block with its number: the matcher waits for no commit
    // that will not come.
    try testing.expectEqual(@as(u64, 5), g.log_gaps);
    try testing.expectEqual(@as(u32, 4), g.obs.head.seq);
}
