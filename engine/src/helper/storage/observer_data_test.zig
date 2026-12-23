//! What is said of the data a guest writes, from the writes that land to the matcher's opinions. The
//! guest writes in the order ext4 does: a file is given its blocks in the running transaction and its data
//! is sent at once, so the data lands before the transaction that says whose it is; and a transaction can be
//! on its way to the log while the next one runs. It discards the blocks a transaction freed once it
//! committed, as Ubuntu mounts its root, and empties its log when it has nothing left to do. Its kernel
//! reports what each program does, but for what root writes to the disk behind it.
//!
//! What must hold, whatever the history: no honest act is called hidden, each block of a file's data is said
//! to be that file's, and a block root wrote in hiding is said to be no file's.

const std = @import("std");
const matcher = @import("matcher");
const observer = @import("observer.zig");
const image = @import("image.zig");
const ext4 = @import("ext4.zig");
const testing = std.testing;
const gpa = testing.allocator;
const types = matcher.types;
const bs = ext4.block_size;

const dev = 7;
const blocks = 1024;
const journal_at = 400;
const journal_len = 512;
const files_max = 48;

const File = struct {
    ino: u32 = 0,
    gen: u32 = 0,
    start: u64 = 0,
    len: u16 = 0,
    /// Its data waits in memory.
    dirty: bool = false,
    there: bool = false,
    /// When a program last wrote it: its data moves no time as it lands.
    written: u64 = 0,
    /// The transaction the kernel last reported a write of it in.
    said: types.Tid = 0,
};

const Landing = struct { block: u64, file: types.FileKey, tid: types.Tid, event: usize };

const Guest = struct {
    /// The disk as written, and as the observer reads it: with each write once it was told.
    disk: []u8,
    seen: []u8,
    /// The filesystem as the running transaction has it, and as the last one that was closed left it.
    now: []u8,
    closed: []u8,
    mr: image.MemReader,
    j: image.Journal = .{ .base = journal_at },
    obs: observer.Observer,
    m: *matcher.Matcher,
    events: std.ArrayList(observer.Event) = .empty,
    /// The second each was said.
    said_at: std.ArrayList(u64) = .empty,
    /// The opinion of each event that is a fact.
    fed: usize = 0,
    omit_data_fact: bool = false,
    /// There was no memory for an event.
    missed: bool = false,
    given: std.ArrayList(usize) = .empty,
    touched: std.ArrayList(u64) = .empty,
    /// The blocks of the transaction on its way to the log.
    closing: std.ArrayList(u64) = .empty,
    is_closing: bool = false,
    /// The blocks the log holds that are not written in place yet.
    logged: std.StaticBitSet(blocks) = .empty,
    bitmap_dirty: bool = false,
    n: u64 = 0,
    second: u64 = 0,
    files: [files_max]File = @splat(.{}),
    gens: u32 = 1,
    /// Blocks freed by a transaction that did not commit yet are given to nobody.
    freed: [blocks]types.Tid = @splat(0),
    landings: std.ArrayList(Landing) = .empty,
    /// The blocks root wrote in hiding, and the commits left until each must be said.
    hidden: [blocks]bool = @splat(false),

    fn emit(ctx: *anyopaque, e: observer.Event) void {
        const g: *Guest = @ptrCast(@alignCast(ctx));
        if (g.omit_data_fact) switch (e) {
            .fact => |*f| if (isOf(&f.fact, .write)) return,
            .commit, .gap => {},
        };
        g.events.append(gpa, e) catch {
            g.missed = true;
        };
        g.said_at.append(gpa, g.second) catch {
            g.missed = true;
        };
    }

    /// Whether the fact is of data, and a write in place or of no file, as `op` says.
    fn isOf(f: *const types.FileFact, op: enum { write, unowned }) bool {
        return !f.metadata and switch (f.op) {
            .write => switch (op) {
                .write => true,
                .unowned => false,
            },
            .unowned => switch (op) {
                .write => false,
                .unowned => true,
            },
            .create, .change, .link, .unlink, .rename => false,
        };
    }

    /// `before`: files 11 up to that many were made before the observer started, one block each.
    fn init(before: u32) !*Guest {
        const g = try gpa.create(Guest);
        g.* = .{ .disk = try gpa.alloc(u8, blocks * bs), .seen = undefined, .now = undefined, .closed = undefined, .mr = undefined, .obs = undefined, .m = undefined };
        try image.format(g.disk, true);
        try image.placeJournal(g.disk, true, journal_at, journal_len, journal_len);
        for (0..before) |i| {
            var name: [8]u8 = undefined;
            const ino: u32 = @intCast(image.first_ino + i);
            try image.makeFile(g.disk, ino, 40 + i, image.root_block, try std.fmt.bufPrint(&name, "f{d}", .{ino}), "old");
            const gen = std.mem.readInt(u32, image.inodeBytes(g.disk, ino)[100..104], .little);
            g.files[i] = .{ .ino = ino, .gen = gen, .start = 40 + i, .len = 1, .there = true };
            image.writeInode(g.disk, ino, 0x81A4, bs, 1, 40 + i, 1, gen);
        }
        g.seen = try gpa.dupe(u8, g.disk);
        g.now = try gpa.dupe(u8, g.disk);
        g.closed = try gpa.dupe(u8, g.disk);
        g.mr = .{ .img = g.seen };
        g.obs = try observer.Observer.init(gpa, g.mr.reader(), .{ .ctx = g, .emit = emit }, dev, .{});
        var reader = try observer.NameReader.init(gpa, &g.obs, .alone);
        defer reader.deinit();
        while (reader.step()) {}
        g.m = try gpa.create(matcher.Matcher);
        try g.m.init(dev, 0, 7);
        try g.m.procs.launch(1, "A", "value");
        try g.report(1, .{ .fork = .{ .child = 100 } });
        try g.report(100, .{ .exec = .{ .argv = try .of("/x/ravine-run\x00--token\x00value\x00A\x00") } });
        return g;
    }

    fn deinit(g: *Guest) void {
        g.obs.deinit();
        gpa.destroy(g.m);
        for ([_][]u8{ g.disk, g.seen, g.now, g.closed }) |x| gpa.free(x);
        g.events.deinit(gpa);
        g.said_at.deinit(gpa);
        g.given.deinit(gpa);
        g.touched.deinit(gpa);
        g.closing.deinit(gpa);
        g.landings.deinit(gpa);
        gpa.destroy(g);
    }

    fn report(g: *Guest, pser: u64, body: types.Body) !void {
        try g.m.report(.{ .count = 0, .n = g.n, .pser = pser, .body = body });
        g.n += 1;
        try g.m.drained(0, g.n);
    }

    /// The transaction that runs.
    fn tid(g: *const Guest) types.Tid {
        return g.j.seq + @intFromBool(g.is_closing);
    }

    fn key(f: *const File) types.FileKey {
        return .{ .dev = dev, .ino = f.ino, .gen = f.gen };
    }

    fn entry(f: *const File) !types.Entry {
        var name: [8]u8 = undefined;
        return .{ .parent = image.root_ino, .name = try .of(try std.fmt.bufPrint(&name, "f{d}", .{f.ino})) };
    }

    /// Block `b` lands with `data`, and the observer is told.
    fn land(g: *Guest, b: u64, data: *const [bs]u8) void {
        const at: usize = @intCast(b * bs);
        g.disk[at..][0..bs].* = data.*;
        g.seen[at..][0..bs].* = data.*;
        g.obs.written(b, g.seen[at..][0..bs]);
    }

    /// The inode of `f` as the running transaction has it.
    fn putInode(g: *Guest, f: *const File) void {
        const size: u64 = @as(u64, f.len) * bs;
        image.writeInode(g.now, f.ino, 0x81A4, size, 1, f.start, f.len, f.gen);
        std.mem.writeInt(u32, image.inodeBytes(g.now, f.ino)[16..20], @intCast(1_700_000_000 + f.written), .little);
    }

    /// A program makes a file and writes it: its data waits.
    fn make(g: *Guest, i: usize) !void {
        const f = &g.files[i];
        g.gens += 1;
        f.* = .{ .ino = @intCast(image.first_ino + i), .gen = g.gens, .there = true, .dirty = true, .written = g.second };
        g.putInode(f);
        image.setInodeUsed(g.now, f.ino, true);
        const e = try entry(f);
        try image.addEntry(g.now, image.root_block, f.ino, e.name.slice(), 1);
        try g.report(100, .{ .name = .{ .op = .create, .file = key(f), .tid = g.tid(), .entry = e } });
        try g.sayWrite(f);
    }

    /// The kernel reports the writes of a program to a file once a transaction.
    fn sayWrite(g: *Guest, f: *File) !void {
        if (f.said == g.tid()) return;
        f.said = g.tid();
        try g.report(100, .{ .write = .{ .file = key(f), .tid = g.tid() } });
    }

    /// A program writes over the file.
    fn overwrite(g: *Guest, i: usize) !void {
        const f = &g.files[i];
        f.dirty = true;
        f.written = g.second;
        g.putInode(f);
        try g.sayWrite(f);
    }

    /// Linux writes the file's data back: to blocks it is given now, when it has none.
    fn writeBack(g: *Guest, i: usize, len: u16) !void {
        const f = &g.files[i];
        if (!f.dirty) return;
        if (f.len == 0) {
            f.start = g.freeRun(len) orelse return;
            f.len = len;
            for (0..len) |k| image.setBlockUsed(g.now, f.start + k, true);
            g.bitmap_dirty = true;
            g.putInode(f);
        }
        f.dirty = false;
        for (0..f.len) |k| {
            const b = f.start + k;
            try g.landings.append(gpa, .{ .block = b, .file = key(f), .tid = g.tid(), .event = g.events.items.len });
            g.hidden[@intCast(b)] = false;
            g.land(b, &@as([bs]u8, @splat(@truncate(g.second + k))));
        }
    }

    /// The first run of `len` blocks nobody holds, nor held before a transaction that did not commit.
    fn freeRun(g: *const Guest, len: u16) ?u64 {
        var at: u64 = 100;
        while (at + len < journal_at) : (at += 1) {
            for (0..len) |k| {
                const b: usize = @intCast(at + k);
                if (image.blockUsed(g.now, b) or g.freed[b] >= g.j.seq or g.hidden[b]) break;
            } else return at;
        }
        return null;
    }

    /// A program removes a file nobody holds open.
    fn remove(g: *Guest, i: usize) !void {
        const f = &g.files[i];
        const e = try entry(f);
        try g.report(100, .{ .name = .{ .op = .unlink, .file = key(f), .tid = g.tid(), .entry = e } });
        image.removeEntry(g.now, image.root_block, e.name.slice());
        image.writeInode(g.now, f.ino, 0x81A4, 0, 0, 0, 0, f.gen);
        std.mem.writeInt(u32, image.inodeBytes(g.now, f.ino)[20..24], @intCast(1_700_000_000 + g.second), .little);
        image.setInodeUsed(g.now, f.ino, false);
        for (0..f.len) |k| {
            image.setBlockUsed(g.now, f.start + k, false);
            g.freed[@intCast(f.start + k)] = g.tid();
            g.bitmap_dirty = true;
        }
        f.there = false;
        f.dirty = false;
    }

    /// Root writes a block no file holds, and nothing reports it.
    fn hide(g: *Guest, b: u64) void {
        g.hidden[@intCast(b)] = true;
        g.land(b, &@as([bs]u8, @splat(0xEE)));
    }

    /// The running transaction is closed, and the next one runs from now on. Whether it changed anything.
    fn close(g: *Guest) !bool {
        g.closing.clearRetainingCapacity();
        for ([_][2]u64{ .{ image.bbitmap_block, image.journal_block }, .{ image.root_block, image.root_block + 1 } }) |range| {
            for (range[0]..range[1]) |b| {
                const bitmap_changed = b == image.bbitmap_block and g.bitmap_dirty;
                if (bitmap_changed or !std.mem.eql(u8, g.now[b * bs ..][0..bs], g.closed[b * bs ..][0..bs])) try g.closing.append(gpa, b);
            }
        }
        if (g.closing.items.len == 0) return false;
        @memcpy(g.closed, g.now);
        g.bitmap_dirty = false;
        g.is_closing = true;
        return true;
    }

    /// The transaction closed lands in the log, its commit block last, and all said by then is judged.
    fn commit(g: *Guest) !void {
        try g.j.commit(g.closed, g.disk, g.closing.items, &g.touched, gpa);
        g.is_closing = false;
        for (g.touched.items) |b| {
            const at: usize = @intCast(b * bs);
            g.land(b, &@as([bs]u8, g.disk[at..][0..bs].*));
        }
        g.touched.clearRetainingCapacity();
        for (g.closing.items) |b| g.logged.set(@intCast(b));
        for (g.freed, 0..) |t, b| if (t == g.j.seq - 1) g.discard(b, 1);
        try g.judge();
    }

    /// The guest gives up blocks `first..first+n` of the disk, and the write hook tells the observer.
    fn discard(g: *Guest, first: u64, n: u64) void {
        const at: usize = @intCast(first * bs);
        const len: usize = @intCast(n * bs);
        for ([_][]u8{ g.disk, g.seen }) |x| @memset(x[at..][0..len], 0);
        if (!g.obs.areFree(first, n)) g.obs.written(first, g.seen[at..][0..len]);
    }

    /// The kernel commits what runs, writes all of the log in place and empties it, as it does before it
    /// powers off.
    fn empty(g: *Guest) !void {
        if (g.is_closing) try g.commit();
        if (try g.close()) try g.commit();
        g.closing.clearRetainingCapacity();
        var it = g.logged.iterator(.{});
        while (it.next()) |b| try g.closing.append(gpa, b);
        g.logged = .empty;
        try g.j.checkpoint(g.closed, g.disk, g.closing.items, &g.touched, gpa);
        for (g.touched.items) |b| {
            const at: usize = @intCast(b * bs);
            g.land(b, &@as([bs]u8, g.disk[at..][0..bs].*));
        }
        g.touched.clearRetainingCapacity();
        try g.judge();
    }

    fn judge(g: *Guest) !void {
        var last: ?types.Tid = null;
        while (g.fed < g.events.items.len) : (g.fed += 1) switch (g.events.items[g.fed]) {
            .fact => |*f| {
                if (g.missed) return error.OutOfMemory;
                if (f.commit == 0) g.m.landsAt(g.said_at.items[g.fed] * std.time.ns_per_s);
                try g.m.fact(0, f.commit, g.given.items.len + 1, &f.fact);
                try g.given.append(gpa, g.fed);
            },
            .commit => |t| {
                try g.m.applied(0, t);
                last = t;
            },
            .gap => return error.Gap,
        };
        if (g.missed) return error.OutOfMemory;
        const t = last orelse return;
        try g.m.flush(0, g.n, g.second * std.time.ns_per_s, t);
        try g.m.delivered(0, t);
        _ = try g.m.decide();
    }

    /// Whether the fact holds a block root wrote in hiding.
    fn holdsHidden(g: *const Guest, f: *const types.FileFact) bool {
        for (f.blocks()) |r| for (r.start..r.start + r.len) |b| if (b < blocks and g.hidden[b]) return true;
        return false;
    }

    /// Fails when an honest act is called hidden, or when data that landed for a transaction that committed
    /// is said to be no file's or is not said.
    fn check(g: *const Guest) !void {
        for (g.given.items, 0..) |e, i| {
            const f = &g.events.items[e].fact;
            const o = g.m.ofFact(i) orelse continue;
            if (!o.eql(.{ .unattributed = .no_report }) or g.holdsHidden(&f.fact)) continue;
            return error.HonestActCalledHidden;
        }
        for (g.landings.items) |x| {
            if (x.tid >= g.j.seq) continue;
            for (&g.files) |*f| {
                if (f.there and key(f).eql(x.file) and x.block >= f.start and x.block < f.start + f.len) break;
            } else continue;
            for (g.events.items[x.event..]) |*e| switch (e.*) {
                .fact => |*y| {
                    const file = y.fact.file orelse continue;
                    if (!file.eql(x.file)) continue;
                    const names = for (y.fact.blocks()) |r| {
                        if (x.block >= r.start and x.block < r.start + r.len) break true;
                    } else false;
                    if (names and !y.fact.metadata) break;
                },
                .commit, .gap => {},
            } else return error.DataNotSaid;
        }
    }

    /// How many facts say that block `b` is no file's.
    fn ownerless(g: *const Guest, b: u64) usize {
        var n: usize = 0;
        for (g.events.items) |*e| switch (e.*) {
            .fact => |*f| if (isOf(&f.fact, .unowned)) for (f.fact.blocks()) |r| {
                if (b >= r.start and b < r.start + r.len) n += 1;
            },
            .commit, .gap => {},
        };
        return n;
    }

    fn unownedData(g: *const Guest) usize {
        var n: usize = 0;
        for (g.events.items) |*e| switch (e.*) {
            .fact => |*f| if (isOf(&f.fact, .unowned)) {
                n += 1;
            },
            .commit, .gap => {},
        };
        return n;
    }
};

test "the data of a new file, which lands before the commit that gives it its blocks, is that file's" {
    // Alone, or while the transaction before it is on its way to the log.
    for ([_]bool{ false, true }) |behind| {
        errdefer std.debug.print("while another commits {any}\n", .{behind});
        const g = try Guest.init(0);
        defer g.deinit();
        if (behind) {
            try g.make(5);
            try testing.expect(try g.close());
        }
        try g.make(0);
        try g.writeBack(0, 3);
        if (behind) try g.commit();
        try testing.expect(try g.close());
        try g.commit();
        try testing.expectEqual(@as(usize, 0), g.unownedData());
        try g.check();
    }
}

test "the data of a file from before the start, written in place before anything else of it, is that file's" {
    const g = try Guest.init(3);
    defer g.deinit();
    try g.overwrite(1);
    try g.writeBack(1, 1);
    try testing.expect(try g.close());
    try g.commit();
    try testing.expectEqual(@as(usize, 0), g.unownedData());
    try g.check();
}

test "a block root writes that no file holds is said once no transaction can give it to one" {
    const g = try Guest.init(1);
    defer g.deinit();
    g.hide(300);
    // The first commit can be of the transaction before the one that ran.
    for (0..3) |i| {
        g.second += 5;
        // Another file changes, and gives and takes no block.
        try g.overwrite(0);
        try testing.expect(try g.close());
        try g.commit();
        try testing.expectEqual(@as(usize, @intFromBool(i > 0)), g.ownerless(300));
    }
    for (g.given.items, 0..) |e, i| {
        const f = &g.events.items[e].fact.fact;
        if (f.op == .unowned and !f.metadata) try testing.expectEqual(types.FactOpinion{ .unattributed = .no_report }, g.m.ofFact(i).?);
    }
    try g.check();
}

test "the data of a file made and removed within one transaction is said of nobody" {
    const g = try Guest.init(0);
    defer g.deinit();
    try g.make(0);
    try g.writeBack(0, 2);
    try g.remove(0);
    for (1..4) |i| {
        try g.make(i);
        try testing.expect(try g.close());
        try g.commit();
    }
    try testing.expectEqual(@as(usize, 0), g.unownedData());
    try g.check();
}

test "blocks a transaction freed are discarded once it committed, and no file is said to lose them" {
    const g = try Guest.init(1);
    defer g.deinit();
    try g.make(1);
    try g.writeBack(1, 3);
    try testing.expect(try g.close());
    try g.commit();
    const start = g.files[1].start;
    // Held by a file, the filesystem's own or the journal's, none is free; nor before the commit.
    try testing.expect(!g.obs.areFree(start, 3) and !g.obs.areFree(start - 1, 2) and !g.obs.areFree(image.bbitmap_block, 1) and !g.obs.areFree(journal_at, 1));
    try g.remove(1);
    try testing.expect(!g.obs.areFree(start, 3));
    try testing.expect(try g.close());
    try g.commit();
    try testing.expect(g.obs.areFree(start, 3) and !g.obs.areFree(blocks - 1, 2) and !g.obs.areFree(start, 0));
    // Nor has the group's bitmap to change again for them.
    for (0..3) |_| {
        g.second += 5;
        try g.overwrite(0);
        try testing.expect(try g.close());
        try g.commit();
    }
    try testing.expectEqual(@as(usize, 0), g.unownedData());
    try g.check();
}

test "a block root writes just before the guest powers off is said as the log is emptied" {
    const g = try Guest.init(1);
    defer g.deinit();
    try g.overwrite(0);
    try g.writeBack(0, 1);
    g.hide(300);
    try g.empty();
    try testing.expectEqual(@as(usize, 1), g.ownerless(300));
    try testing.expect(!g.obs.waitsForOwner(300));
    for (g.events.items) |*e| switch (e.*) {
        .fact => |*f| if (f.fact.op == .unowned and !f.fact.metadata) try testing.expect(!f.fact.beside.unsure),
        .commit, .gap => {},
    };
    try g.check();
}

/// A history of `steps` steps from `seed`. Data is written back in the transaction its report names.
fn history(seed: u64, steps: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const g = try Guest.init(r.uintLessThan(u32, 6));
    defer g.deinit();
    var commits: usize = 0;
    for (0..steps) |_| {
        g.second += 1;
        // Linux writes back what has waited for half a minute.
        for (&g.files, 0..) |*x, k| if (x.there and g.second - x.written >= 30) try g.writeBack(k, 1 + r.uintLessThan(u16, 3));
        const i = r.uintLessThan(usize, 12);
        const f = &g.files[i];
        switch (r.uintLessThan(u8, 12)) {
            0, 1, 2 => if (!f.there and g.freed[@intCast(f.start)] < g.j.seq) try g.make(i),
            3, 4 => if (f.there and !f.dirty) try g.overwrite(i),
            5, 6, 7 => if (f.there) try g.writeBack(i, 1 + r.uintLessThan(u16, 3)),
            8 => if (f.there and !f.dirty) try g.remove(i),
            9 => switch (r.uintLessThan(u8, 4)) {
                0 => g.hide(journal_at - 1),
                1 => if (commits < 40) {
                    commits += 1;
                    try g.empty();
                    try g.check();
                },
                else => {},
            },
            10, 11 => if (g.is_closing) {
                try g.commit();
                try g.check();
            } else if (commits < 40) {
                for (0..files_max) |k| try g.writeBack(k, 1 + r.uintLessThan(u16, 3));
                if (try g.close()) commits += 1;
            },
            else => {},
        }
    }
    if (g.is_closing) try g.commit();
    try g.check();
}

test "whatever order files are made, written and removed in, their data is theirs" {
    for (1..200) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try history(seed, 120);
    }
}

test "the data ownership law catches an omitted data fact" {
    const g = try Guest.init(1);
    defer g.deinit();
    g.omit_data_fact = true;
    try g.overwrite(0);
    try g.writeBack(0, 1);
    try testing.expect(try g.close());
    try g.commit();
    try testing.expectError(error.DataNotSaid, g.check());
}

test "what still waits is said once no transaction commits for a minute, and whose it is is a gap" {
    const g = try Guest.init(0);
    defer g.deinit();
    g.hide(300);
    g.obs.ageLoose(59 * std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 0), g.ownerless(300));
    g.obs.ageLoose(std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 1), g.ownerless(300));
    try testing.expect(g.events.items[0].fact.fact.beside.unsure and !g.obs.waitsForOwner(300));
    // The next commit has it judged, and says it no more.
    try g.make(0);
    try testing.expect(try g.close());
    try g.commit();
    try testing.expectEqual(types.FactOpinion{ .unattributed = .gap }, g.m.ofFact(0).?);
    try testing.expectEqual(@as(usize, 1), g.ownerless(300));
    // A commit begins the minute again, and so does a time with none that wait.
    g.obs.ageLoose(300 * std.time.ns_per_s);
    g.hide(301);
    g.obs.ageLoose(59 * std.time.ns_per_s);
    g.second += 5;
    try g.overwrite(0);
    try testing.expect(try g.close());
    try g.commit();
    g.obs.ageLoose(59 * std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 0), g.ownerless(301));
}
