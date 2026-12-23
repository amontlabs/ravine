//! The observer against root in the guest, who writes any block at any time: the journal's copies,
//! its own blocks and its superblock among them, sealed as the kernel seals them or not, parts of
//! blocks, several blocks in one write, and transactions that revoke. The kernel beside it is honest:
//! it commits, writes in place, moves the journal's tail, and after a reset writes back the log it
//! finds. The names are read between any two of these writes, and between a write's landing and its
//! telling; root also waits for the reader to be at a step of its choice.
//!
//! Each write is judged by the rule of the protocol's model (`JournalTrust`): what a disk is worth
//! is what it holds once its log is written back. A write that changes what a block is worth, or
//! puts in its place what the log does not, is said as it is told, as a fact of the block or a gap that
//! names it, or as a gap of the log, unless what was said last of the block is what it holds now. A name believed is one that the log, the
//! block's place or the kernel's memory has. And once root is done, every name is known again.

const std = @import("std");
const csum = @import("csum.zig");
const ext4 = @import("ext4.zig");
const image = @import("image.zig");
const jbd2 = @import("jbd2.zig");
const observer = @import("observer.zig");
const testing = std.testing;
const gpa = testing.allocator;
const bs = ext4.block_size;

const Block = ext4.Block;
const blocks = 48;
const journal = image.journal_block;
const journal_len = image.journal_blocks;

/// What a block holds, as far as the record tells of it: a directory's block by the names it
/// gives, whatever their order and however often, any other by its bytes.
fn meaning(b: u64, data: *const Block) u64 {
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

    fn of(d: *const Disk, b: u64) *Block {
        return d.img[@intCast(b * bs)..][0..bs];
    }

    fn get(ctx: *anyopaque, pos: u32) ?*const Block {
        const d: *const Disk = @ptrCast(@alignCast(ctx));
        return if (pos < journal_len) d.of(journal + pos) else null;
    }

    /// Writes the log back into `out`, a copy of the disk; returns the sequence after its end.
    fn writeBack(d: *Disk, out: *const Disk) u32 {
        @memcpy(out.img, d.img);
        const sup = jbd2.Super.parse(d.of(journal)) orelse return 0;
        if (sup.start == 0 or sup.maxlen != journal_len) return sup.sequence;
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

/// Block `b` written: `joined` when it lands and is told with the one before it, which lies before it
/// on the disk, and `part` when only the first 512 bytes are.
const Write = struct { b: u64, data: Block, joined: bool = false, part: bool = false };
/// What landed and is not told yet: `n` blocks from `b` on.
const Landed = struct { b: u64, n: u64 = 1, part: bool = false };
const Txn = struct { start: u32, seq: u32 };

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
    said: [blocks]bool = @splat(false),
    /// The inode the last fact of a making was of.
    made_ino: u64 = 0,
    failed: ?anyerror = null,
    next_file: u32 = 0,

    fn emit(ctx: *anyopaque, e: observer.Event) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        switch (e) {
            .gap => |g| switch (g.reason) {
                // It names the block, and is of no other.
                .metadata_outside_journal => if (g.block < blocks) {
                    w.said[@intCast(g.block)] = true;
                },
                // Nothing is missing, so it stands for no change.
                .written_back => {},
                else => w.gap = true,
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
                    .write, .change, .unowned, .link, .unlink, .rename => {},
                }
            },
            .commit => w.commits = true,
        }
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
            while (w.queue.items.len > 0) w.move();
            if (all) while (w.landed != null) w.move();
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
        while (w.landed != null or w.queue.items.len > 0) w.move();
    }

    fn value(w: *World) void {
        _ = w.disk.writeBack(&w.worth);
        for (&w.is, 0..) |*x, b| x.* = meaning(b, w.worth.of(b));
    }

    fn land(w: *World) void {
        if (w.queue.items.len == 0) return;
        w.was = w.is;
        var l: Landed = .{ .b = w.queue.items[0].b, .n = 0 };
        while (w.queue.items.len > 0 and (l.n == 0 or w.queue.items[0].joined)) {
            var x = w.queue.orderedRemove(0);
            // A copy of the journal's torn, as a crash of the Mac leaves one: its checksum tells.
            const copy = x.b > journal and x.b < journal + journal_len and ext4.be32(&x.data, 0) != jbd2.magic;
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
    }

    fn tell(w: *World) void {
        const x = w.landed orelse return;
        w.landed = null;
        w.gap = false;
        w.commits = false;
        w.said = @splat(false);
        w.made_ino = 0;
        const from: usize = @intCast(x.b * bs);
        w.obs.written(x.b, w.disk.img[from..][0..if (x.part) 512 else @as(usize, @intCast(x.n * bs))]);
        for (0..blocks) |b| {
            if (b >= journal and b < journal + journal_len) continue;
            const placed = b >= x.b and b < x.b + x.n;
            const now = if (w.said[b]) (if (placed) meaning(b, w.disk.of(b)) else w.given(b)) else if (placed) meaning(b, w.disk.of(b)) else w.is[b];
            const needs = w.was[b] != w.is[b] or (placed and now != w.is[b]);
            if (w.gap) {
                w.told[b] = if (w.said[b]) now else if (needs) 0 else w.told[b];
                continue;
            }
            if (needs and !w.said[b] and w.told[b] != w.is[b] and w.told[b] != now) w.failed = error.Silent;
            if (w.said[b]) w.told[b] = now;
        }
        if (w.gap and w.commits and x.n == 1) w.applied();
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
            jbd2.Txn.dataOf(tag, w.disk.of(journal + tag.pos), &data);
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
        w.obs = try observer.Observer.init(gpa, .{ .ctx = w, .read = read }, .{ .ctx = w, .emit = emit }, 1, .{
            .journal_blocks = 5,
            .shadows = @intCast(1 + w.rand.uintLessThan(usize, 6)),
            .names = .{ .names = 256, .bytes = 1 << 16, .dirs = 16, .blocks = 32, .key = w.rand.int(u64) },
            .logged = 32,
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
        for (0..n) |_| if (!w.reader.step()) return;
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
        const all = [_]u64{ image.inodeBlock(ino), image.root_block, image.bbitmap_block, image.gdt_block };
        const some = all[0 .. 2 + w.rand.uintLessThan(usize, 3)];
        try w.log(some);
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
        const js = w.own.of(journal);
        w.j.start = if (w.txns.items.len > 0) w.txns.items[0].start else 0;
        std.mem.writeInt(u32, js[0x18..0x1C], if (w.txns.items.len > 0) w.txns.items[0].seq else w.j.seq, .big);
        std.mem.writeInt(u32, js[0x1C..0x20], w.j.start, .big);
        image.sealJournal(js);
        try w.put(journal, js);
    }

    /// The computer is reset. The kernel that starts writes back the log it finds, and starts its
    /// own. False when root left it a disk it cannot use.
    fn reset(w: *World) !bool {
        w.settleAll();
        w.stop();
        const end = w.disk.writeBack(&w.mem);
        const sup = jbd2.Super.parse(w.disk.of(journal)) orelse return false;
        // A kernel does not start on a journal of another length, nor on a superblock whose checksum is
        // wrong.
        if (sup.maxlen != journal_len or sup.first != 1) return false;
        if (sup.checksummed() and !csum.journalSuperOk(w.disk.of(journal)[0..1024])) return false;
        // The kernel of this test does not count past the end of a sequence.
        if (end > 1 << 30) return false;
        var it: ext4.Dirents = .{ .block = w.mem.of(image.root_block) };
        while (it.next() catch return false) |_| {}
        const top = ext4.Inode.parse(w.mem.of(image.itable_block)[image.inode_size..][0..image.inode_size]) catch return false;
        const top_at = image.inode_size;
        if (top.mode != 0x41ED or !std.mem.eql(u8, &top.iblock, w.made.of(image.itable_block)[top_at + 40 ..][0..60])) return false;
        // The kernel finds its journal by the group's and the inode's own places, before it writes
        // anything back.
        if (!std.mem.eql(u8, w.disk.of(image.gdt_block)[0..32], w.made.of(image.gdt_block)[0..32])) return false;
        const log_inode = (image.journal_ino - 1) * image.inode_size;
        if (!std.mem.eql(u8, w.disk.of(image.itable_block)[log_inode..][0..128], w.made.of(image.itable_block)[log_inode..][0..128])) return false;
        w.start() catch |err| switch (err) {
            error.OutOfMemory => return err,
            // No filesystem any more, for the kernel either.
            else => return false,
        };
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
        for (found, 0..) |f, b| if (f and (b < journal or b >= journal + journal_len)) try w.put(b, w.mem.of(b));
        @memcpy(w.own.img, w.mem.img);
        @memcpy(w.kept.img, w.mem.img);
        w.txns.clearRetainingCapacity();
        w.waits = @splat(0);
        w.drained = false;
        w.j = .{ .seq = end +% @intFromBool(sup.start != 0 and w.rand.boolean()), .head = 1 + w.rand.uintLessThan(u32, journal_len - 1) };
        if (sup.start != 0) {
            const js = w.own.of(journal);
            std.mem.writeInt(u32, js[0x18..0x1C], w.j.seq, .big);
            std.mem.writeInt(u32, js[0x1C..0x20], 0, .big);
            image.sealJournal(js);
            try w.put(journal, js);
        }
        w.busy = w.rand.boolean();
        if (w.busy) w.steps(40);
        w.busy = false;
        w.settleAll();
        return true;
    }

    // --- Root.

    fn root(w: *World) !void {
        const rand = w.rand;
        const pos = 1 + rand.uintLessThan(u32, journal_len - 1);
        const spare = w.spare.of(0);
        switch (rand.uintLessThan(u8, 14)) {
            // A block as it was, in its place or over a copy in the journal, or in both.
            0...3 => {
                const x = w.past.items[rand.uintLessThan(usize, w.past.items.len)];
                spare.* = x.data;
                if (rand.uintLessThan(u8, 3) == 0) spare[rand.uintLessThan(usize, bs)] ^= 1;
                const how = rand.uintLessThan(u8, 3);
                if (how != 0) try w.put(journal + pos, spare);
                if (how != 1 and x.b != 0) try w.put(x.b, spare);
            },
            // The journal's superblock, saying the log starts elsewhere.
            4, 5 => {
                spare.* = w.disk.of(journal).*;
                const t: Txn = if (w.txns.items.len > 0 and rand.boolean())
                    w.txns.items[rand.uintLessThan(usize, w.txns.items.len)]
                else
                    .{ .start = pos, .seq = w.j.seq -% 2 +% rand.uintLessThan(u32, 4) };
                std.mem.writeInt(u32, spare[0x18..0x1C], t.seq, .big);
                std.mem.writeInt(u32, spare[0x1C..0x20], if (rand.uintLessThan(u8, 4) == 0) 0 else t.start, .big);
                image.sealJournal(spare);
                try w.put(journal, spare);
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
                w.spare.of(journal).* = w.own.of(journal).*;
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
                if (gives[1] >= journal and gives[1] < journal + journal_len) gives[1] = image.root_block;
                var touched: std.ArrayList(u64) = .empty;
                defer touched.deinit(gpa);
                forged.revoke(w.spare.img, list[0 .. 1 + rand.uintLessThan(usize, 2)], &touched, gpa) catch return;
                forged.commit(w.spare.img, w.spare.img, gives[rand.uintLessThan(usize, 2)..], &touched, gpa) catch return;
                for (touched.items) |b| try w.put(b, w.spare.of(b));
            },
            // The journal's superblock in another shape, or a part of it alone.
            11 => {
                spare.* = w.disk.of(journal).*;
                std.mem.writeInt(u32, spare[0x1C..0x20], if (rand.boolean()) pos else 0, .big);
                const part = rand.uintLessThan(u8, 3) == 0;
                if (!part) spare[([_]usize{ 0x17, 0x23, 0x27, 0x50, 0x103, 0x800 })[rand.uintLessThan(usize, 6)]] ^= 1;
                if (rand.uintLessThan(u8, 3) > 0) image.sealJournal(spare);
                try w.queue.append(gpa, .{ .b = journal, .data = spare.*, .part = part });
            },
            12 => try w.twice(),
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
        w.spare.of(journal).* = w.own.of(journal).*;
        const sup = w.j.super(w.own.img) orelse return;
        const copy = journal + sup.next(w.j.head);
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
        w.txns.deinit(gpa);
        w.past.deinit(gpa);
        w.queue.deinit(gpa);
    }
};

fn play(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var w: World = .{ .rand = rand, .disk = undefined, .worth = undefined, .mem = undefined, .kept = undefined, .own = undefined, .spare = undefined, .made = undefined };
    w.disk.img = try gpa.alloc(u8, blocks * bs);
    try image.format(w.disk.img, seed % 4 != 0);
    for ([_]*Disk{ &w.worth, &w.mem, &w.kept, &w.own, &w.spare, &w.made }) |d| d.img = try gpa.dupe(u8, w.disk.img);
    defer w.deinit();
    w.value();
    w.told = w.is;
    w.tears = seed % 4 == 1;
    try w.past.append(gpa, .{ .b = image.root_block, .data = w.disk.of(image.root_block).* });
    try w.start();
    for (0..60) |_| {
        switch (rand.uintLessThan(u8, 16)) {
            0...5 => try w.commit(),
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
        try w.namesTrue();
    }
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
