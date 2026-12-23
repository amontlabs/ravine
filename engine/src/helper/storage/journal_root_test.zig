//! The observer against root in the guest, who writes any block at any time: the journal's copies,
//! its own blocks and its superblock among them, sealed as the kernel seals them or not, parts of
//! blocks, several blocks in one write, and transactions that revoke. The kernel beside it is honest:
//! it commits, writes in place, moves the journal's tail, and after a reset writes back the log it
//! finds. The names are read between any two of these writes, and between a write's landing and its
//! telling; root also waits for the reader to be at a step of its choice.
//!
//! The log has 7, 9 or 15 positions, so that it goes round often. Root also plants blocks of the kernel's
//! transactions to come, leads a chain of blocks round the log, writes a journal of its own into a file
//! and moves the filesystem's to it.
//!
//! Each write is judged by the rule of the protocol's model (`JournalTrust`): what a disk is worth
//! is what it holds once its log is written back. A write that changes what a block is worth, or
//! puts in its place what the log does not, is said as it is told, as a fact of the block or a gap that
//! names it, or as a gap of the log, unless what was said last of the block is what it holds now. A name believed is one that the log, the
//! block's place or the kernel's memory has. And once root is done, every name is known again. A gap that
//! says the journal was moved stands for all until the next start.
//!
//! The helper is killed too, before or after any write of the guest's lands and at any call that reads or
//! writes `journal.place`, and the disk is restored to what it was at a checkpoint. The test knows by the
//! disk alone whether each log a start finds was followed (`World.followed`): one that was not is said by a
//! `journal` gap at that start, and one that was by none, but after a kill or a restore across a move.

const std = @import("std");
const csum = @import("csum.zig");
const ext4 = @import("ext4.zig");
const image = @import("image.zig");
const io = @import("io.zig");
const jbd2 = @import("jbd2.zig");
const journal_place = @import("journal_place.zig");
const observer = @import("observer.zig");
const testing = std.testing;
const gpa = testing.allocator;
const bs = ext4.block_size;

const Block = ext4.Block;
const blocks = 64;
/// The most positions of the log, and a file of root's with room for as many.
const journal_len = image.journal_blocks;
const other_ino = 60;
const other = 48;

/// What a block holds, as far as the record tells of it: a directory's block by the names it
/// gives, whatever their order and however often, any other by its bytes.
fn meaning(b: u64, data: *const Block) u64 {
    // Of the superblock, what a running kernel does not rewrite.
    if (b == 0) {
        var kept = data.*;
        for (observer.super_runtime) |r| @memset(kept[1024 + r[0] .. 1024 + r[1]], 0);
        return std.hash.Wyhash.hash(b, &kept) | 1;
    }
    if (b >= image.root_block) entries: {
        var it: ext4.Dirents = .{ .block = data };
        var seen: [bs / 8]u64 = undefined;
        var n: usize = 0;
        var sum: u64 = b;
        while (it.next() catch break :entries) |e| {
            var h = std.hash.Wyhash.init(e.ino);
            h.update(e.name);
            const one = h.final();
            if (std.mem.indexOfScalar(u64, seen[0..n], one) != null) continue;
            seen[n] = one;
            n += 1;
            sum +%= one;
        }
        if (n > 0 or std.mem.readInt(u16, data[4..6], .little) != 0) return sum | 1;
    }
    return std.hash.Wyhash.hash(b, data) & ~@as(u64, 1);
}

/// A disk, and what each of its blocks is worth.
const Disk = struct {
    img: []u8,
    /// The first block of the journal a start goes by, and how many it has.
    at: u64 = image.journal_block,
    len: u32 = journal_len,

    fn of(d: *const Disk, b: u64) *Block {
        return d.img[@intCast(b * bs)..][0..bs];
    }

    fn get(ctx: *anyopaque, pos: u32) ?*const Block {
        const d: *const Disk = @ptrCast(@alignCast(ctx));
        return if (pos < d.len) d.of(d.at + pos) else null;
    }

    /// Writes the log back into `out`, a copy of the disk; returns the sequence after its end.
    fn writeBack(d: *Disk, out: *const Disk) u32 {
        @memcpy(out.img, d.img);
        const sup = jbd2.Super.parse(d.of(d.at)) orelse return 0;
        if (sup.start == 0 or sup.maxlen != d.len) return sup.sequence;
        const src: jbd2.Source = .{ .ctx = d, .get = get };
        var tags: [journal_len]jbd2.Tag = undefined;
        var revokes: [journal_len]u32 = undefined;
        var t: jbd2.Txn = .{};
        var end: u32 = 0;
        // The newest transaction that revokes a block, then every copy newer than it.
        var freed: [blocks]?u32 = @splat(null);
        for ([_]bool{ false, true }) |write| {
            var pos = sup.start;
            var seq = sup.sequence;
            for (0..journal_len) |_| {
                switch (jbd2.parseTxn(&sup, src, pos, seq, &tags, &revokes, &t)) {
                    .done => {},
                    .missing, .not_here, .bad => break,
                }
                var it = t.revokes(&sup, src);
                while (it.next()) |b| if (b < blocks) {
                    freed[@intCast(b)] = seq;
                };
                if (write) for (t.tagSlice()) |tag| {
                    if (tag.fs_block >= blocks) continue;
                    if (freed[@intCast(tag.fs_block)]) |f| if (f >= seq) continue;
                    jbd2.Txn.dataOf(tag, get(d, tag.pos) orelse continue, out.of(tag.fs_block));
                };
                pos = t.end;
                seq +%= 1;
            }
            end = seq;
        }
        return end;
    }
};

/// The first block of the journal a start on `d` finds, by the superblock, the group's descriptor and the
/// inode as they are in their places; null when it finds none, or no filesystem as `made`.
fn home(d: *const Disk, made: *const Disk) ?u64 {
    var sb = d.of(0)[1024..2048].*;
    const as = made.of(0)[1024..2048];
    const ino = ext4.le32(&sb, 0xE0);
    if (ino != image.journal_ino and ino != other_ino) return null;
    for ([_][2]usize{ .{ 0, 8 }, .{ 0x14, 0x2C }, .{ 0x38, 0x3A }, .{ 0x4C, 0x50 }, .{ 0x58, 0x68 } }) |r| {
        if (!std.mem.eql(u8, sb[r[0]..r[1]], as[r[0]..r[1]])) return null;
    }
    if (!std.mem.eql(u8, d.of(image.gdt_block)[0..12], made.of(image.gdt_block)[0..12])) return null;
    const now = image.inodeBytes(d.img, ino);
    const at = ext4.le32(now, 60);
    if (at != image.journal_block and at != other) return null;
    var want = image.inodeBytes(made.img, ino)[0..100].*;
    std.mem.writeInt(u32, want[60..64], at, .little);
    // Its mode, its size, its flags and its one extent.
    for ([_][2]usize{ .{ 0, 2 }, .{ 4, 8 }, .{ 32, 36 }, .{ 40, 100 } }) |r| {
        if (!std.mem.eql(u8, now[r[0]..r[1]], want[r[0]..r[1]])) return null;
    }
    return at;
}

/// Block `b` written: `joined` when it lands and is told with the one before it, which lies before it
/// on the disk, and `part` when only the first 512 bytes are.
const Write = struct { b: u64, data: Block, joined: bool = false, part: bool = false };
/// What landed and is not told yet: `n` blocks from `b` on.
const Landed = struct { b: u64, n: u64 = 1, part: bool = false };
const Txn = struct { start: u32, seq: u32 };
/// The disk at a checkpoint, and `World.followed` then.
const Checkpoint = struct { id: u64, img: []u8, followed: ?u64 };

const World = struct {
    rand: std.Random,
    /// The disk as each write landed, what it is worth, and the kernel's memory.
    disk: Disk,
    worth: Disk,
    mem: Disk,
    /// Its memory as each block was committed: what it writes in place.
    kept: Disk,
    /// What the kernel wrote, with nothing of root's.
    own: Disk,
    spare: Disk,
    /// The disk as it was made.
    made: Disk,
    j: image.Journal = .{},
    /// The journal's first block for the kernel that runs, and how many it has.
    at: u64 = image.journal_block,
    len: u32 = journal_len,
    /// The blocks of a transaction the observer keeps.
    room: u32 = 5,
    /// The computer's folder.
    folder: io.SimStorageIo,
    keeper: journal_place.Keeper = undefined,
    newest: u64 = 0,
    checkpoints: std.ArrayList(Checkpoint) = .empty,
    /// The first block of the journal whose log is followed, by the run that is on or, until a start is done
    /// with the log it found, by the run before; null once the disk names another.
    followed: ?u64 = image.journal_block,
    /// A kill or a move came since the last start that was done with the log it found, or a restore after
    /// any (`troubled`): the next may say one gap too many.
    excused: bool = false,
    troubled: bool = false,
    /// Whether the helper may be killed.
    kills: bool = false,
    /// The helper was killed: nothing lands, is told or counts until the next start.
    dead: bool = false,
    /// How many writes land until it is.
    dies_in: ?u32 = null,
    /// The transactions the log keeps, and for each block the newest that gave it and was not
    /// written in place.
    txns: std.ArrayList(Txn) = .empty,
    waits: [blocks]u32 = @splat(0),
    /// All it gave is in place, and the journal's tail is where it was: the next commit moves it.
    drained: bool = false,
    /// The versions of blocks seen so far: what root writes again.
    past: std.ArrayList(Write) = .empty,
    queue: std.ArrayList(Write) = .empty,
    landed: ?Landed = null,
    was: [blocks]u64 = undefined,
    /// What was in block 0's place before the write that landed last.
    super_was: u64 = 0,
    is: [blocks]u64 = undefined,
    /// What was said last of each block, or 0 when a gap that does not name it was.
    told: [blocks]u64 = undefined,
    obs: observer.Observer = undefined,
    reader: observer.NameReader = undefined,
    live: bool = false,
    held: bool = false,
    busy: bool = false,
    /// How many of the reader's calls are left before all that waits lands and is told.
    aim: ?u32 = null,
    tears: bool = false,
    gap: bool = false,
    /// A transaction was applied in the write being told.
    commits: bool = false,
    /// A journal gap was said since the start.
    journal_said: bool = false,
    /// The transaction applied last.
    applied_seq: ?u32 = null,
    /// The transactions a gap named.
    named: std.ArrayList(u32) = .empty,
    said: [blocks]bool = @splat(false),
    /// The inode the last fact of a making was of.
    made_ino: u64 = 0,
    failed: ?anyerror = null,
    next_file: u32 = 0,

    fn emit(ctx: *anyopaque, e: observer.Event) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        if (w.dead) return;
        switch (e) {
            .gap => |g| switch (g.reason) {
                // It names the block, and is of no other.
                .metadata_outside_journal => if (g.block < blocks) {
                    w.said[@intCast(g.block)] = true;
                },
                // Nothing is missing, so it stands for no change.
                .written_back => {},
                else => {
                    w.gap = true;
                    switch (g.reason) {
                        .journal => w.journal_said = true,
                        else => {},
                    }
                    if (g.commit != 0) w.named.append(gpa, @truncate(g.commit)) catch {
                        w.failed = error.OutOfMemory;
                    };
                },
            },
            .fact => |f| {
                // An inode taken into use is made anew, and what is said of its blocks is said of all of them:
                // the names of a directory made follow.
                const made = if (f.fact.file) |k| w.made_ino != 0 and k.ino == w.made_ino else false;
                if (!f.fact.what.blocks or made) for (f.fact.blocks()) |r| {
                    for (0..r.len) |k| if (r.start + k < blocks) {
                        w.said[@intCast(r.start + k)] = true;
                    };
                };
                // Its making says the inode too.
                switch (f.fact.op) {
                    .create => if (f.fact.file) |k| {
                        w.made_ino = k.ino;
                        if (k.ino <= image.inodes) w.said[@intCast(image.inodeBlock(@intCast(k.ino)))] = true;
                    },
                    // Data written in place is told as a file's only while its inode says that it is.
                    .write => if (f.fact.file) |k| for (f.fact.blocks()) |r| {
                        if (!w.holds(@intCast(k.ino), r.start)) w.failed = error.WrongFile;
                    },
                    .change, .unowned, .link, .unlink, .rename => {},
                }
            },
            .commit => |c| {
                w.commits = true;
                w.applied_seq = @truncate(c);
            },
        }
    }

    /// Whether the inode of file `ino` has block `b`, by the log or in its place; or in the kernel's memory
    /// while the log gives more than the kernel committed, which a gap said.
    fn holds(w: *const World, ino: u32, b: u64) bool {
        if (ino > image.inodes) return false;
        const views = [_]*const Disk{ &w.worth, &w.disk, &w.mem };
        for (views[0..if (w.obs.early) 3 else 2]) |d| {
            const at = image.inodeBytes(d.img, ino);
            const from = ext4.le32(at, 60);
            if (b >= from and b - from < ext4.le16(at, 56)) return true;
        }
        return false;
    }

    fn read(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const w: *World = @ptrCast(@alignCast(ctx));
        if (b >= blocks) return error.Unreadable;
        w.between();
        out.* = w.disk.of(b).*;
        w.between();
    }

    fn lock(ctx: *anyopaque) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        w.between();
        w.held = true;
    }

    fn unlock(ctx: *anyopaque) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        w.held = false;
        w.between();
    }

    /// Between two of the reader's calls a write may land, or the one that landed be told.
    fn between(w: *World) void {
        if (!w.busy or w.held) return;
        if (w.aim) |left| {
            w.aim = if (left > 0) left - 1 else null;
            if (left > 0) return;
            w.held = true;
            defer w.held = false;
            // What landed may still wait to be told as the reader goes on.
            const all = w.rand.boolean();
            while (!w.dead and w.queue.items.len > 0) w.move();
            if (all) while (!w.dead and w.landed != null) w.move();
            return;
        }
        if (w.rand.uintLessThan(u8, 3) > 0) return;
        w.held = true;
        defer w.held = false;
        w.move();
    }

    fn move(w: *World) void {
        if (w.landed == null) w.land() else w.tell();
    }

    fn settleAll(w: *World) void {
        while (!w.dead and (w.landed != null or w.queue.items.len > 0)) w.move();
    }

    fn placeFailed(ctx: *anyopaque, _: []const u8, err: io.Error) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        switch (err) {
            error.Crashed => w.dead = true,
            else => w.failed = err,
        }
    }

    /// Whether block `b` is of the log the kernel writes.
    fn inLog(w: *const World, b: u64) bool {
        return b >= w.at and b < w.at + w.len;
    }

    fn value(w: *World) void {
        if (home(&w.disk, &w.made)) |at| {
            w.disk.at = at;
            _ = w.disk.writeBack(&w.worth);
        } else @memcpy(w.worth.img, w.disk.img);
        for (&w.is, 0..) |*x, b| x.* = meaning(b, w.worth.of(b));
    }

    fn land(w: *World) void {
        if (w.dead or w.queue.items.len == 0) return;
        if (w.dies_in) |left| {
            w.dies_in = if (left > 0) left - 1 else null;
            w.dead = left == 0;
            // It may have landed, and not be told.
            if (w.dead and w.rand.boolean()) return;
        }
        w.was = w.is;
        w.super_was = meaning(0, w.disk.of(0));
        var l: Landed = .{ .b = w.queue.items[0].b, .n = 0 };
        while (w.queue.items.len > 0 and (l.n == 0 or w.queue.items[0].joined)) {
            var x = w.queue.orderedRemove(0);
            // A copy of the journal's torn, as a crash of the Mac leaves one: its checksum tells.
            const copy = x.b != w.at and w.inLog(x.b) and ext4.be32(&x.data, 0) != jbd2.magic;
            if (w.tears and copy and w.rand.uintLessThan(u8, 24) == 0) x.data[bs / 2] ^= 0xFF;
            const bytes: usize = if (x.part) 512 else bs;
            @memcpy(w.disk.of(x.b)[0..bytes], x.data[0..bytes]);
            x.data = w.disk.of(x.b).*;
            l.n += 1;
            l.part = x.part;
            w.past.append(gpa, x) catch {
                w.failed = error.OutOfMemory;
            };
        }
        w.value();
        w.landed = l;
        if (home(&w.disk, &w.made) != w.at) {
            w.followed = null;
            w.excused = true;
        }
    }

    fn tell(w: *World) void {
        const x = w.landed orelse return;
        if (w.dead) return;
        w.landed = null;
        w.gap = false;
        w.commits = false;
        w.said = @splat(false);
        w.made_ino = 0;
        const from: usize = @intCast(x.b * bs);
        const left = w.obs.elsewhere != null;
        w.obs.written(x.b, w.disk.img[from..][0..if (x.part) 512 else @as(usize, @intCast(x.n * bs))]);
        // One gap said that the journal or the tables moved, and nothing is judged until the next start.
        if (left or w.dead) return;
        for (0..blocks) |b| {
            if (w.inLog(b)) continue;
            // A superblock written over itself puts nothing there.
            const placed = b >= x.b and b < x.b + x.n and (b != 0 or meaning(0, w.disk.of(0)) != w.super_was);
            const now = if (w.said[b]) (if (placed) meaning(b, w.disk.of(b)) else w.given(b)) else if (placed) meaning(b, w.disk.of(b)) else w.is[b];
            const needs = w.was[b] != w.is[b] or (placed and now != w.is[b]);
            if (w.gap) {
                w.told[b] = if (w.said[b]) now else if (needs) 0 else w.told[b];
                continue;
            }
            // A block no file holds waits for the commits that can say whose it is.
            if (needs and !w.said[b] and !w.obs.waitsForOwner(b) and w.told[b] != w.is[b] and w.told[b] != now) w.failed = error.Silent;
            if (w.said[b]) w.told[b] = now;
        }
        if (w.gap and w.commits and x.n == 1) w.applied();
        if (w.obs.elsewhere != null) w.told = @splat(0);
    }

    /// A gap was said as a transaction was applied: it stands for each value that one gives.
    fn applied(w: *World) void {
        for (w.obs.txn.tagSlice()) |tag| if (tag.fs_block < blocks) {
            w.told[@intCast(tag.fs_block)] = w.given(tag.fs_block);
        };
    }

    /// What the transaction applied last gives block `b`: after one the disk holds torn, the disk is
    /// not worth it.
    fn given(w: *World, b: u64) u64 {
        for (w.obs.txn.tagSlice()) |tag| if (tag.fs_block == b) {
            var data: Block = undefined;
            jbd2.Txn.dataOf(tag, w.disk.of(w.at + tag.pos), &data);
            return meaning(b, &data);
        };
        return w.is[@intCast(b)];
    }

    fn put(w: *World, b: u64, data: *const Block) !void {
        try w.queue.append(gpa, .{ .b = b, .data = data.* });
    }

    fn start(w: *World) !void {
        w.held = true;
        errdefer w.held = false;
        w.keeper = .{ .s = w.folder.storage(), .newest = &w.newest, .ctx = w, .failed = placeFailed };
        if (w.kills and w.rand.uintLessThan(u8, 4) == 0) w.folder.fault = .{
            .at = w.folder.calls + 1 + w.rand.uintLessThan(u64, 20),
            .effect = .crash,
            .crash = w.rand.enumValue(io.Crash),
        };
        w.obs = try observer.Observer.init(gpa, .{ .ctx = w, .read = read }, .{ .ctx = w, .emit = emit }, 1, .{
            .journal_blocks = w.room,
            .shadows = @intCast(1 + w.rand.uintLessThan(usize, 6)),
            .names = .{ .names = 256, .bytes = 1 << 16, .dirs = 16, .blocks = 32, .key = w.rand.int(u64) },
            .logged = 32,
            .place = &w.keeper,
        });
        w.reader = try observer.NameReader.init(gpa, &w.obs, .{ .ctx = w, .lock = lock, .unlock = unlock });
        w.held = false;
        w.live = true;
    }

    fn stop(w: *World) void {
        if (!w.live) return;
        w.live = false;
        w.reader.deinit();
        w.obs.deinit();
    }

    fn steps(w: *World, n: usize) void {
        for (0..n) |_| if (w.dead or !w.reader.step()) return;
    }

    // --- The kernel.

    /// Makes, removes or changes a file of the root, and commits the blocks that took.
    fn commit(w: *World) !void {
        const m = w.mem.img;
        const slot = w.rand.uintLessThan(u32, 24);
        const ino = image.first_ino + slot;
        var name: [8]u8 = undefined;
        const at = m[(image.itable_block * bs + (ino - 1) * image.inode_size)..][0..image.inode_size];
        const text = try std.fmt.bufPrint(&name, "f{d}", .{slot});
        w.next_file += 1;
        if (std.mem.readInt(u16, at[0..2], .little) == 0 or std.mem.readInt(u16, at[26..28], .little) == 0) {
            image.addEntry(m, image.root_block, ino, text, 1) catch return;
            image.writeInode(m, ino, 0x81A4, 5, 1, 26 + w.next_file % 20, 1, w.next_file + 1);
        } else if (w.rand.boolean()) {
            image.removeEntry(m, image.root_block, text);
            std.mem.writeInt(u16, at[26..28], 0, .little);
            std.mem.writeInt(u32, at[20..24], 7, .little);
        } else std.mem.writeInt(u16, at[0..2], 0x8000 | w.rand.uintLessThan(u16, 0o1000), .little);
        image.setBlockUsed(m, 26 + w.next_file % 20, w.rand.boolean());
        // The last orphan stands in the superblock, which goes with the rest then.
        const last: u64 = if (w.rand.uintLessThan(u8, 8) == 0) 0 else image.gdt_block;
        if (last == 0) std.mem.writeInt(u32, m[1024 + 0xE8 ..][0..4], ino, .little);
        const all = [_]u64{ image.inodeBlock(ino), image.root_block, image.bbitmap_block, last };
        const some = all[0 .. 2 + w.rand.uintLessThan(usize, 3)];
        try w.log(some);
    }

    /// The kernel writes the data of file `ino` in place, over what was there.
    fn writeData(w: *World, ino: u32) !void {
        const at = image.inodeBytes(w.mem.img, ino);
        const b = ext4.le32(at, 60);
        if (ext4.le16(at, 0) == 0 or ext4.le16(at, 26) == 0 or b < 26 or b >= other or w.inLog(b)) return;
        w.next_file += 1;
        for ([_]*Disk{ &w.mem, &w.own }) |d| std.mem.writeInt(u32, d.of(b)[0..4], w.next_file, .little);
        try w.put(b, w.own.of(b));
    }

    /// The kernel writes its superblock in place, outside the log, with the time.
    fn superInPlace(w: *World) !void {
        w.next_file += 1;
        std.mem.writeInt(u32, w.mem.of(0)[1024 + 0x30 ..][0..4], w.next_file, .little);
        try w.put(0, w.mem.of(0));
    }

    fn log(w: *World, some: []const u64) !void {
        var touched: std.ArrayList(u64) = .empty;
        defer touched.deinit(gpa);
        const was = w.j;
        w.j.commit(w.mem.img, w.own.img, some, &touched, gpa) catch |err| switch (err) {
            error.JournalFull => {
                w.j = was;
                try w.checkpoint(w.txns.items.len);
                try w.moveTail();
                touched.clearRetainingCapacity();
                try w.j.commit(w.mem.img, w.own.img, some, &touched, gpa);
            },
            else => return err,
        };
        const sup = w.j.super(w.own.img) orelse return error.TestUnexpectedResult;
        const span = sup.maxlen - sup.first;
        const len: u32 = @intCast(some.len + 2);
        try w.txns.append(gpa, .{ .start = (w.j.head - sup.first + span - len) % span + sup.first, .seq = w.j.seq - 1 });
        for (some) |b| {
            w.waits[@intCast(b)] = w.j.seq - 1;
            w.kept.of(b).* = w.mem.of(b).*;
        }
        // A checkpoint for room names the transaction being committed once none before it waits, whatever
        // of it landed.
        const moves: ?usize = if (w.drained) w.rand.uintAtMost(usize, touched.items.len) else null;
        for (touched.items, 0..) |b, i| {
            if (moves == i) try w.moveTail();
            try w.put(b, w.own.of(b));
        }
        if (moves == touched.items.len) try w.moveTail();
    }

    /// Writes in place what the `n` oldest transactions gave and no newer one did.
    fn checkpoint(w: *World, n: usize) !void {
        if (n == 0) return;
        const last = w.txns.items[n - 1].seq;
        for (&w.waits, 0..) |*s, b| {
            if (s.* == 0 or s.* > last) continue;
            s.* = 0;
            w.own.of(b).* = w.kept.of(b).*;
            try w.put(b, w.own.of(b));
        }
        for (0..n) |_| _ = w.txns.orderedRemove(0);
    }

    /// The journal's superblock names the oldest transaction that waits, or an empty log.
    fn moveTail(w: *World) !void {
        w.drained = false;
        const js = w.own.of(w.at);
        w.j.start = if (w.txns.items.len > 0) w.txns.items[0].start else 0;
        std.mem.writeInt(u32, js[0x18..0x1C], if (w.txns.items.len > 0) w.txns.items[0].seq else w.j.seq, .big);
        std.mem.writeInt(u32, js[0x1C..0x20], w.j.start, .big);
        image.sealJournal(js);
        try w.put(w.at, js);
    }

    /// The computer is reset. The kernel that starts writes back the log it finds, and starts its
    /// own. False when root left it a disk it cannot use.
    fn reset(w: *World) !bool {
        w.settleAll();
        // Whatever moved the filesystem's tables has the log followed no more, wherever the journal is.
        if (w.dead or (w.live and w.obs.elsewhere != null)) w.excused = true;
        w.troubled = w.troubled or w.excused;
        w.stop();
        w.queue.clearRetainingCapacity();
        w.landed = null;
        w.aim = null;
        if (w.dead) w.folder.restart();
        w.dead = false;
        const at = home(&w.disk, &w.made) orelse return false;
        w.disk.at = at;
        const end = w.disk.writeBack(&w.mem);
        const sup = jbd2.Super.parse(w.disk.of(at)) orelse return false;
        // A kernel does not start on a journal of another length, nor on a superblock whose checksum is
        // wrong.
        if (sup.maxlen != w.len or sup.first != 1) return false;
        if (sup.checksummed() and !csum.journalSuperOk(w.disk.of(at)[0..1024])) return false;
        // The kernel of this test does not count past the end of a sequence.
        if (end > 1 << 30) return false;
        var it: ext4.Dirents = .{ .block = w.mem.of(image.root_block) };
        while (it.next() catch return false) |_| {}
        const top = ext4.Inode.parse(w.mem.of(image.itable_block)[image.inode_size..][0..image.inode_size]) catch return false;
        const top_at = image.inode_size;
        if (top.mode != 0x41ED or !std.mem.eql(u8, &top.iblock, w.made.of(image.itable_block)[top_at + 40 ..][0..60])) return false;
        // What it writes back may leave it no filesystem.
        if (home(&w.mem, &w.made) == null) return false;
        w.at = at;
        w.journal_said = false;
        w.start() catch |err| switch (err) {
            error.OutOfMemory => return err,
            // No filesystem any more, for the kernel either.
            else => return false,
        };
        // The guest did not run.
        if (w.dead) return true;
        const unfollowed = sup.start != 0 and w.followed != at;
        if (unfollowed and !w.journal_said) return error.Unsaid;
        if (!unfollowed and w.journal_said and (sup.start == 0 or !w.excused)) return error.SaidAgain;
        if (w.rand.boolean()) w.steps(w.rand.uintLessThan(usize, 60));
        var found: [blocks]bool = @splat(false);
        if (sup.start != 0) {
            const src: jbd2.Source = .{ .ctx = &w.disk, .get = Disk.get };
            var tags: [journal_len]jbd2.Tag = undefined;
            var revokes: [journal_len]u32 = undefined;
            var t: jbd2.Txn = .{};
            var pos = sup.start;
            var seq = sup.sequence;
            while (seq != end) : (seq +%= 1) {
                _ = jbd2.parseTxn(&sup, src, pos, seq, &tags, &revokes, &t);
                for (t.tagSlice()) |tag| if (tag.fs_block < blocks) {
                    found[@intCast(tag.fs_block)] = true;
                };
                pos = t.end;
            }
        }
        for (found, 0..) |f, b| if (f and !w.inLog(b)) try w.put(b, w.mem.of(b));
        @memcpy(w.own.img, w.mem.img);
        @memcpy(w.kept.img, w.mem.img);
        w.txns.clearRetainingCapacity();
        w.waits = @splat(0);
        w.drained = false;
        w.j = .{ .base = at, .seq = end +% @intFromBool(sup.start != 0 and w.rand.boolean()), .head = 1 + w.rand.uintLessThan(u32, w.len - 1) };
        if (sup.start != 0) {
            const js = w.own.of(at);
            std.mem.writeInt(u32, js[0x18..0x1C], w.j.seq, .big);
            std.mem.writeInt(u32, js[0x1C..0x20], 0, .big);
            image.sealJournal(js);
            try w.put(at, js);
        }
        w.busy = w.rand.boolean();
        if (w.busy) w.steps(40);
        w.busy = false;
        w.settleAll();
        // The kernel is done with the log it found, which may have moved the journal itself.
        if (!w.dead and home(&w.disk, &w.made) == at) {
            w.followed = at;
            w.excused = false;
        }
        return true;
    }

    /// A checkpoint of the disk as it is.
    fn take(w: *World) !void {
        w.newest += 1;
        if (w.checkpoints.items.len == 3) gpa.free(w.checkpoints.orderedRemove(w.rand.uintLessThan(usize, 3)).img);
        const img = try gpa.dupe(u8, w.disk.img);
        errdefer gpa.free(img);
        try w.checkpoints.append(gpa, .{ .id = w.newest, .img = img, .followed = w.followed });
    }

    /// The computer is stopped and saved, and starts on the disk of a checkpoint. False as `reset`.
    fn restore(w: *World) !bool {
        if (w.checkpoints.items.len == 0) return true;
        w.settleAll();
        if (w.dead) return w.reset();
        const c = w.checkpoints.items[w.rand.uintLessThan(usize, w.checkpoints.items.len)];
        w.excused = w.excused or w.obs.elsewhere != null;
        w.stop();
        w.newest += 1;
        journal_place.restoring(w.folder.storage(), c.id) catch |err| switch (err) {
            // The disk it brings back is not live yet.
            error.Crashed => {
                w.dead = true;
                return w.reset();
            },
            else => return err,
        };
        @memcpy(w.disk.img, c.img);
        w.value();
        w.told = @splat(0);
        w.followed = c.followed;
        w.excused = w.excused or w.troubled;
        return w.reset();
    }

    // --- Root.

    fn root(w: *World) !void {
        const rand = w.rand;
        const pos = 1 + rand.uintLessThan(u32, w.len - 1);
        const spare = w.spare.of(0);
        switch (rand.uintLessThan(u8, 21)) {
            // A block as it was, in its place or over a copy in the journal, or in both.
            0...3 => {
                const x = w.past.items[rand.uintLessThan(usize, w.past.items.len)];
                spare.* = x.data;
                if (rand.uintLessThan(u8, 3) == 0) spare[rand.uintLessThan(usize, bs)] ^= 1;
                const how = rand.uintLessThan(u8, 3);
                if (how != 0) try w.put(w.at + pos, spare);
                if (how != 1 and x.b != 0) try w.put(x.b, spare);
            },
            // The journal's superblock, saying the log starts elsewhere.
            4, 5 => {
                spare.* = w.disk.of(w.at).*;
                const t: Txn = if (w.txns.items.len > 0 and rand.boolean())
                    w.txns.items[rand.uintLessThan(usize, w.txns.items.len)]
                else
                    .{ .start = pos, .seq = w.j.seq -% 2 +% rand.uintLessThan(u32, 4) };
                std.mem.writeInt(u32, spare[0x18..0x1C], t.seq, .big);
                std.mem.writeInt(u32, spare[0x1C..0x20], if (rand.uintLessThan(u8, 4) == 0) 0 else t.start, .big);
                image.sealJournal(spare);
                try w.put(w.at, spare);
            },
            // A transaction of its own, whole and sealed, where the next one goes or anywhere.
            6...8 => {
                @memcpy(w.spare.img, w.mem.img);
                const ino = image.first_ino + rand.uintLessThan(u32, 24);
                const at = w.spare.img[(image.itable_block * bs + (ino - 1) * image.inode_size)..][0..2];
                std.mem.writeInt(u16, at, 0x8000 | rand.uintLessThan(u16, 0o7777), .little);
                // Names of its own making: one gone, or one more for a file.
                var name: [8]u8 = undefined;
                switch (rand.uintLessThan(u8, 3)) {
                    0 => image.removeEntry(w.spare.img, image.root_block, try std.fmt.bufPrint(&name, "f{d}", .{ino - image.first_ino})),
                    1 => image.addEntry(w.spare.img, image.root_block, ino, try std.fmt.bufPrint(&name, "e{d}", .{rand.uintLessThan(u32, 9)}), 1) catch return,
                    else => {},
                }
                w.spare.of(w.at).* = w.own.of(w.at).*;
                var forged = w.j;
                forged.seq = forged.seq -% 1 +% rand.uintLessThan(u32, 3);
                if (forged.seq > 1 << 30) return;
                if (rand.boolean()) forged.head = pos;
                forged.start = 1;
                var touched: std.ArrayList(u64) = .empty;
                defer touched.deinit(gpa);
                forged.start = forged.head;
                forged.commit(w.spare.img, w.spare.img, &.{ image.inodeBlock(ino), image.root_block }, &touched, gpa) catch return;
                // As the kernel orders them, or its first block or any other last.
                if (rand.uintLessThan(u8, 3) == 0) std.mem.rotate(u64, touched.items, rand.uintLessThan(usize, touched.items.len));
                for (touched.items) |b| if (rand.uintLessThan(u8, 8) > 0) try w.put(b, w.spare.of(b));
            },
            // One that revokes, and gives one of the blocks it does or not, with the bitmap or without.
            9, 10 => {
                @memcpy(w.spare.img, w.mem.img);
                var forged = w.j;
                if (rand.uintLessThan(u8, 4) == 0) forged.head = pos;
                forged.start = forged.head;
                var list: [2]u32 = undefined;
                for (&list) |*b| b.* = switch (rand.uintLessThan(u8, 4)) {
                    0 => image.root_block,
                    1 => @intCast(image.inodeBlock(image.first_ino + rand.uintLessThan(u32, 24))),
                    else => rand.uintLessThan(u32, 46),
                };
                for (list) |b| if (rand.boolean()) image.setBlockUsed(w.spare.img, b, rand.boolean());
                var gives = [_]u64{ image.bbitmap_block, if (rand.boolean()) list[0] else 25 + rand.uintLessThan(u64, 20) };
                if (w.inLog(gives[1])) gives[1] = image.root_block;
                var touched: std.ArrayList(u64) = .empty;
                defer touched.deinit(gpa);
                forged.revoke(w.spare.img, list[0 .. 1 + rand.uintLessThan(usize, 2)], &touched, gpa) catch return;
                forged.commit(w.spare.img, w.spare.img, gives[rand.uintLessThan(usize, 2)..], &touched, gpa) catch return;
                for (touched.items) |b| try w.put(b, w.spare.of(b));
            },
            // The journal's superblock in another shape, or a part of it alone.
            11 => {
                spare.* = w.disk.of(w.at).*;
                std.mem.writeInt(u32, spare[0x1C..0x20], if (rand.boolean()) pos else 0, .big);
                const part = rand.uintLessThan(u8, 3) == 0;
                if (!part) spare[([_]usize{ 0x17, 0x23, 0x27, 0x50, 0x103, 0x800 })[rand.uintLessThan(usize, 6)]] ^= 1;
                if (rand.uintLessThan(u8, 3) > 0) image.sealJournal(spare);
                try w.queue.append(gpa, .{ .b = w.at, .data = spare.*, .part = part });
            },
            12 => try w.twice(),
            13, 14 => for (0..1 + rand.uintLessThan(usize, 3)) |_| try w.plant(rand.uintLessThan(u32, w.len - 1)),
            15, 16 => try w.round(),
            17 => try w.moveJournal(),
            // The superblock with another first inode, in place, or given by a transaction where the next one
            // goes. The kernel may write its own over it then, and root say that the log is empty.
            18 => {
                @memcpy(w.spare.img, w.mem.img);
                w.spare.of(w.at).* = w.own.of(w.at).*;
                std.mem.writeInt(u32, w.spare.of(0)[1024 + 0x54 ..][0..4], 11 + rand.uintLessThan(u32, 3), .little);
                if (rand.boolean()) try w.put(0, w.spare.of(0)) else {
                    try w.give(&.{0});
                    if (rand.boolean()) try w.superInPlace();
                    if (rand.boolean()) {
                        const js = w.spare.of(w.at);
                        std.mem.writeInt(u32, js[0x18..0x1C], w.j.seq + 1, .big);
                        std.mem.writeInt(u32, js[0x1C..0x20], 0, .big);
                        image.sealJournal(js);
                        try w.put(w.at, js);
                    }
                }
            },
            // A file's inode with another block, in its place, and the kernel writes the one it had.
            19 => {
                if (rand.boolean()) {
                    try w.checkpoint(w.txns.items.len);
                    try w.moveTail();
                }
                const ino = image.first_ino + rand.uintLessThan(u32, 24);
                const b = image.inodeBlock(ino);
                @memcpy(w.spare.img, w.mem.img);
                const start_at = image.inodeBytes(w.spare.img, ino)[60..64];
                std.mem.writeInt(u32, start_at, 26 + rand.uintLessThan(u32, 20), .little);
                try w.put(b, w.spare.of(b));
                try w.writeData(ino);
            },
            // Anything, anywhere but over the superblock.
            else => {
                spare.* = w.disk.of(rand.uintLessThan(u64, blocks)).*;
                spare[rand.uintLessThan(usize, bs)] ^= 0x10;
                try w.put(1 + rand.uintLessThan(u64, blocks - 1), spare);
            },
        }
        if (rand.uintLessThan(u8, 3) == 0) try w.join();
        if (rand.uintLessThan(u8, 3) == 0) w.aim = rand.uintLessThan(u32, 40);
    }

    /// Root writes the copy of a transaction that comes next, then other bytes over it, which begin as a
    /// block of another transaction or are a part of the block, and then the rest of that transaction.
    fn twice(w: *World) !void {
        const rand = w.rand;
        @memcpy(w.spare.img, w.mem.img);
        w.spare.of(w.at).* = w.own.of(w.at).*;
        const sup = w.j.super(w.own.img) orelse return;
        const copy = w.at + sup.next(w.j.head);
        const b = image.inodeBlock(image.first_ino + rand.uintLessThan(u32, 24));
        var forged = w.j;
        var touched: std.ArrayList(u64) = .empty;
        defer touched.deinit(gpa);
        forged.commit(w.spare.img, w.spare.img, &.{b}, &touched, gpa) catch return;
        try w.put(copy, w.spare.of(copy));
        const over = w.spare.of(0);
        over.* = w.spare.of(copy).*;
        const part = rand.boolean();
        if (part) over[rand.uintLessThan(usize, 256)] ^= 1 else {
            std.mem.writeInt(u32, over[0..4], jbd2.magic, .big);
            std.mem.writeInt(u32, over[4..8], rand.uintLessThan(u32, 8), .big);
            std.mem.writeInt(u32, over[8..12], w.j.seq -% 1, .big);
        }
        try w.queue.append(gpa, .{ .b = copy, .data = over.*, .part = part });
        // Its log may be looked up again before the rest.
        if (rand.boolean()) {
            w.settleAll();
            w.steps(1000);
        }
        for (touched.items) |x| if (x != copy) try w.put(x, w.spare.of(x));
    }

    /// A block of the journal's own of transaction `seq`, sealed: a revoke block of nothing, a descriptor of
    /// `copies` blocks, the first of which is `b` as `w.spare` has it, or a commit block.
    fn own_block(w: *World, kind: u32, seq: u32, copies: usize, b: u64) Block {
        var d: Block = @splat(0);
        const sup = w.j.super(w.own.img) orelse return d;
        std.mem.writeInt(u32, d[0..4], jbd2.magic, .big);
        std.mem.writeInt(u32, d[4..8], kind, .big);
        std.mem.writeInt(u32, d[8..12], seq, .big);
        if (kind == jbd2.block_revoke) std.mem.writeInt(u32, d[12..16], 16, .big);
        const tag: usize = if (sup.csum_v3) 16 else 8;
        for (0..copies) |i| {
            const o = 12 + tag * i;
            const flags: u32 = jbd2.flag_same_uuid | @as(u32, if (i + 1 == copies) jbd2.flag_last else 0);
            std.mem.writeInt(u32, d[o..][0..4], if (i == 0) @intCast(b) else 45, .big);
            std.mem.writeInt(u32, d[o + 4 ..][0..4], flags, .big);
            if (sup.csum_v3) std.mem.writeInt(u32, d[o + 12 ..][0..4], sup.dataCsum(seq, w.spare.of(b)), .big);
        }
        sup.seal(kind, &d);
        return d;
    }

    /// The position `n` after where the kernel's next transaction goes.
    fn ahead(w: *const World, n: u32) u64 {
        return w.at + 1 + (w.j.head - 1 + n) % (w.len - 1);
    }

    /// Root writes a block of one of the kernel's transactions to come, `n` positions after where the next
    /// one goes.
    fn plant(w: *World, n: u32) !void {
        const seq = w.j.seq + @intFromBool(w.rand.uintLessThan(u8, 4) == 0);
        const d = switch (w.rand.uintLessThan(u8, 6)) {
            0, 1 => w.own_block(jbd2.block_revoke, seq, 0, 0),
            2 => w.own_block(jbd2.block_descriptor, seq, 1 + w.rand.uintLessThan(usize, 2), 45),
            3 => w.own_block(jbd2.block_descriptor, seq, 1 + w.rand.uintLessThan(usize, 2 * w.len), 45),
            4 => w.own_block(jbd2.block_commit, seq, 0, 0),
            else => w.own_block(9, seq, 0, 0),
        };
        try w.put(w.ahead(n), &d);
    }

    /// Root's transaction of `some` as `w.spare` has them, where the kernel's next one goes.
    fn give(w: *World, some: []const u64) !void {
        var touched: std.ArrayList(u64) = .empty;
        defer touched.deinit(gpa);
        var forged = w.j;
        forged.start = forged.head;
        forged.commit(w.spare.img, w.spare.img, some, &touched, gpa) catch return;
        for (touched.items) |b| try w.put(b, w.spare.of(b));
    }

    /// Root leads the blocks of a transaction that gives a forged one round the log to a copy, and then
    /// writes a position of theirs again, so that they lead to a commit block put there before.
    fn round(w: *World) !void {
        const rand = w.rand;
        const span = w.len - 1;
        @memcpy(w.spare.img, w.mem.img);
        const b = image.inodeBlock(image.first_ino);
        std.mem.writeInt(u16, w.spare.of(b)[(image.first_ino - 1) * image.inode_size ..][0..2], 0x8000 | rand.uintLessThan(u16, 0o7777), .little);
        const seq = w.j.seq;
        const gap_at = 2 + rand.uintLessThan(u32, 2);
        const commit_block = w.own_block(jbd2.block_commit, seq, 0, 0);
        const early = rand.boolean();
        if (early) try w.put(w.ahead(gap_at + 1), &commit_block);
        if (w.txns.items.len == 0 or rand.uintLessThan(u8, 4) == 0) {
            var js = w.own.of(w.at).*;
            std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
            std.mem.writeInt(u32, js[0x1C..0x20], @intCast(w.ahead(0) - w.at), .big);
            image.sealJournal(&js);
            try w.put(w.at, &js);
        }
        try w.put(w.ahead(0), &w.own_block(jbd2.block_descriptor, seq, 1, b));
        try w.put(w.ahead(1), w.spare.of(b));
        if (gap_at == 3) try w.put(w.ahead(2), &w.own_block(jbd2.block_revoke, seq, 0, 0));
        // It ends short of the first, on its copy, or past it.
        try w.put(w.ahead(gap_at), &w.own_block(jbd2.block_descriptor, seq, span - gap_at - 2 + rand.uintLessThan(usize, 5), 45));
        if (rand.boolean()) {
            w.settleAll();
            if (rand.boolean()) w.steps(1000);
        }
        try w.put(w.ahead(gap_at), &w.own_block(jbd2.block_revoke, seq, 0, 0));
        if (!early) try w.put(w.ahead(gap_at + 1), &commit_block);
    }

    /// Root writes a journal into its file, with a transaction of its own in it or an empty log, and has the
    /// filesystem take that file's blocks for its journal: by the superblock or the journal's inode, in
    /// place or by a transaction.
    fn moveJournal(w: *World) !void {
        const rand = w.rand;
        const to: u64 = if (w.at == other) image.journal_block else other;
        @memcpy(w.spare.img, w.mem.img);
        const b = image.inodeBlock(image.first_ino);
        std.mem.writeInt(u16, w.spare.of(b)[(image.first_ino - 1) * image.inode_size ..][0..2], 0x8000 | rand.uintLessThan(u16, 0o7777), .little);
        const js = w.spare.of(to);
        js.* = w.own.of(w.at).*;
        std.mem.writeInt(u32, js[0x18..0x1C], w.j.seq, .big);
        std.mem.writeInt(u32, js[0x1C..0x20], 0, .big);
        image.sealJournal(js);
        var touched: std.ArrayList(u64) = .empty;
        defer touched.deinit(gpa);
        try touched.append(gpa, to);
        var there: image.Journal = .{ .base = to, .seq = w.j.seq, .head = 1 };
        if (rand.boolean()) try there.commit(w.spare.img, w.spare.img, &.{b}, &touched, gpa);
        for (touched.items) |x| try w.put(x, w.spare.of(x));
        w.spare.of(b).* = w.mem.of(b).*;
        w.spare.of(w.at).* = w.own.of(w.at).*;
        const by: u64 = if (rand.boolean()) 0 else image.itable_block;
        if (by == 0) {
            const ino: u32 = if (ext4.le32(w.mem.of(0), 1024 + 0xE0) == image.journal_ino) other_ino else image.journal_ino;
            std.mem.writeInt(u32, w.spare.of(0)[1024 + 0xE0 ..][0..4], ino, .little);
        } else {
            const ino = ext4.le32(w.mem.of(0), 1024 + 0xE0);
            if (ino != image.journal_ino) return;
            std.mem.writeInt(u32, image.inodeBytes(w.spare.img, ino)[60..64], @intCast(to), .little);
        }
        if (rand.boolean()) try w.put(by, w.spare.of(by)) else try w.give(&.{by});
    }

    /// Makes one write of blocks that lie one after another among those root writes, and of the one after
    /// the last, given bytes it had.
    fn join(w: *World) !void {
        const items = w.queue.items;
        for (items, 0..) |*x, i| {
            if (i > 0 and !items[i - 1].part and !x.part and items[i - 1].b + 1 == x.b) x.joined = true;
        }
        const last = items[if (items.len > 0) items.len - 1 else return];
        if (last.part or last.b + 1 >= blocks or w.rand.boolean()) return;
        const olds = w.past.items;
        for (0..olds.len) |k| {
            const x = olds[(k + w.rand.uintLessThan(usize, olds.len)) % olds.len];
            if (x.b == last.b + 1) return w.queue.append(gpa, .{ .b = x.b, .data = x.data, .joined = true });
        }
    }

    // --- The names.

    /// A name believed is one of the root's entries in the log's, the place's or the kernel's view.
    fn namesTrue(w: *World) !void {
        for (1..image.inodes + 1) |i| {
            const ino: u32 = @intCast(i);
            const f = w.obs.names.of(ino) orelse continue;
            if (f.parent != image.root_ino) continue;
            const views = [_]*const Block{ w.worth.of(image.root_block), w.disk.of(image.root_block), w.mem.of(image.root_block) };
            for (views) |v| {
                if (names(v, ino, f.name)) break;
            } else return error.WrongName;
        }
    }

    fn names(v: *const Block, ino: u32, name: []const u8) bool {
        var it: ext4.Dirents = .{ .block = v };
        while (it.next() catch return false) |e| {
            if (e.ino == ino and std.mem.eql(u8, e.name, name)) return true;
        }
        return false;
    }

    fn deinit(w: *World) void {
        w.stop();
        for ([_]*Disk{ &w.disk, &w.worth, &w.mem, &w.kept, &w.own, &w.spare, &w.made }) |d| gpa.free(d.img);
        w.folder.deinit();
        for (w.checkpoints.items) |c| gpa.free(c.img);
        w.checkpoints.deinit(gpa);
        w.txns.deinit(gpa);
        w.named.deinit(gpa);
        w.past.deinit(gpa);
        w.queue.deinit(gpa);
    }
};

/// A disk with an honest kernel's empty log on it, and root's file beside it.
fn begin(w: *World, rand: std.Random, checksums: bool) !void {
    w.* = .{ .rand = rand, .disk = undefined, .worth = undefined, .mem = undefined, .kept = undefined, .own = undefined, .spare = undefined, .made = undefined, .folder = .init(gpa, 1) };
    const img = try gpa.alloc(u8, blocks * bs);
    errdefer gpa.free(img);
    try image.format(img, checksums);
    img[1024 + 0x60] |= ext4.incompat_recover;
    image.writeInode(img, other_ino, 0x8180, journal_len * bs, 1, other, journal_len, 1);
    w.len = ([_]u32{ 8, 10, journal_len })[rand.uintLessThan(usize, 3)];
    const js = img[image.journal_block * bs ..][0..bs];
    std.mem.writeInt(u32, js[0x10..0x14], w.len, .big);
    image.sealJournal(js);
    for ([_]*Disk{ &w.disk, &w.worth, &w.mem, &w.kept, &w.own, &w.spare, &w.made }) |d| d.* = .{ .img = try gpa.dupe(u8, img), .len = w.len };
    gpa.free(img);
    w.value();
    w.told = w.is;
    try w.past.append(gpa, .{ .b = image.root_block, .data = w.disk.of(image.root_block).* });
}

fn play(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var w: World = undefined;
    try begin(&w, rand, seed % 4 != 0);
    defer w.deinit();
    w.tears = seed % 4 == 1;
    w.kills = true;
    try w.start();
    for (0..60) |_| {
        if (w.dead and !try w.reset()) return;
        if (w.dead) continue;
        if (w.dies_in == null and rand.uintLessThan(u8, 40) == 0) w.dies_in = rand.uintLessThan(u32, 12);
        switch (rand.uintLessThan(u8, 21)) {
            20 => switch (rand.uintLessThan(u8, 6)) {
                0 => if (!try w.restore()) return,
                1, 2 => try w.take(),
                else => {},
            },
            0...5 => try w.commit(),
            16 => try w.superInPlace(),
            17...19 => try w.writeData(image.first_ino + rand.uintLessThan(u32, 24)),
            6, 7 => {
                const n = rand.uintAtMost(usize, w.txns.items.len);
                try w.checkpoint(n);
                w.drained = n > 0 and w.txns.items.len == 0 and rand.boolean();
                if (n > 0 and !w.drained) try w.moveTail();
            },
            8...11 => try w.root(),
            12 => if (rand.uintLessThan(u8, 3) == 0) {
                if (!try w.reset()) return;
            },
            else => w.steps(rand.uintLessThan(usize, 30)),
        }
        // The names are read again as the writes land.
        w.busy = rand.boolean();
        if (w.busy) for (0..rand.uintLessThan(usize, 4)) |_| {
            if (rand.boolean()) w.obs.names.expect(image.root_ino);
            w.steps(12);
        };
        w.busy = false;
        w.aim = null;
        w.settleAll();
        if (w.failed) |err| return err;
        if (!w.dead) try w.namesTrue();
    }
    w.kills = false;
    w.dies_in = null;
    if (w.dead and !try w.reset()) return;
    w.folder.fault = null;
    // Root is done. One that moved the filesystem's tables has the log followed no more until the next start.
    // The log that one finds may move them too, and the kernel goes by neither then.
    if (w.obs.elsewhere != null) {
        if (!try w.reset() or w.obs.elsewhere != null) return;
    }
    // The kernel writes every block it has once more, and all of it in place.
    for (0..2) |_| {
        try w.log(&.{ 4, 5, 6 });
        try w.log(&.{ 7, image.root_block });
        try w.checkpoint(w.txns.items.len);
        try w.moveTail();
        w.settleAll();
        w.steps(1000);
    }
    if (w.failed) |err| return err;
    try w.namesTrue();
    try testing.expect(!w.obs.namesWait());
    var it: ext4.Dirents = .{ .block = w.mem.of(image.root_block) };
    while (try it.next()) |e| {
        if (e.ino <= image.inodes and w.obs.names.of(e.ino) == null) return error.NotBack;
    }
}

const seeds = 1000;

test "whatever root writes, each change of the disk is said, no name is of before, and all come back" {
    for (0..seeds) |seed| play(seed) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
}

/// Root writes blocks of the kernel's transactions to come, where the log does not reach and the kernel's
/// own blocks are not, and nothing else. Returns how many commits of the kernel were told, of how many.
fn plantOnly(seed: u64) !struct { told: u32, of: u32 } {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var w: World = undefined;
    try begin(&w, rand, seed % 4 != 0);
    defer w.deinit();
    // As much as the log has: what is planted takes room too, and is not what costs a commit here.
    w.room = 2 * journal_len;
    try w.start();
    var told: u32 = 0;
    var of: u32 = 0;
    for (0..30) |_| {
        const span = w.len - 1;
        const kept = if (w.txns.items.len == 0) 0 else (w.j.head + span - w.txns.items[0].start) % span;
        // At most three before a commit, and one as its blocks land: past the last of them.
        for (0..rand.uintLessThan(usize, 4)) |_| try w.plant(rand.uintLessThan(u32, span - kept));
        w.settleAll();
        if (rand.uintLessThan(u8, 4) == 0) w.steps(rand.uintLessThan(usize, 20));
        const seq = w.j.seq;
        w.named.clearRetainingCapacity();
        w.applied_seq = null;
        try w.commit();
        if (w.j.seq == seq) continue;
        const mine = w.txns.items[w.txns.items.len - 1];
        const len = (w.j.head + span - mine.start) % span;
        const free = span - @min(span, (w.j.head + span - w.txns.items[0].start) % span);
        if (rand.boolean() and free > 0 and len > 0) {
            // Between two of the kernel's blocks.
            const all = w.queue.items.len;
            const late = w.own_block(([_]u32{ jbd2.block_revoke, jbd2.block_commit })[rand.uintLessThan(usize, 2)], seq, 0, 0);
            try w.queue.insert(gpa, all - rand.uintLessThan(usize, @min(all, 3)), .{ .b = w.ahead(rand.uintLessThan(u32, free)), .data = late });
        }
        w.settleAll();
        if (w.failed) |err| return err;
        of += 1;
        if (w.applied_seq == seq) {
            told += 1;
        } else for (w.named.items) |n| {
            if (n == seq) break;
        } else return error.NotNamed;
        if (rand.uintLessThan(u8, 3) == 0) {
            try w.checkpoint(rand.uintAtMost(usize, w.txns.items.len));
            try w.moveTail();
            w.settleAll();
            if (w.failed) |err| return err;
        }
    }
    return .{ .told = told, .of = of };
}

test "whatever root plants for the kernel's transactions to come, each commit of the kernel is told or named, and most are told" {
    for (0..seeds) |seed| {
        const got = plantOnly(seed) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
        errdefer std.debug.print("seed {d}: {d} told of {d}\n", .{ seed, got.told, got.of });
        try testing.expect(3 * got.told >= 2 * got.of);
    }
}
