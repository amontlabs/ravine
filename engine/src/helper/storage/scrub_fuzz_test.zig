//! The fork's scrub as a fuzz target (`fuzz-untrusted-parsers`): its journal replay, its walk of
//! directories, inodes and the orphan list, its punch of free blocks and its token overwrite all
//! read bytes the guest wrote. Any bytes laid over a formatted disk take the scrub to an answer,
//! with no crash or hang; when it says the disk is scrubbed, no token is left on it but in a block
//! of names, where one can start in a name and read on past it, and a second scrub changes nothing.
//!
//! An input is the bytes, and eight bytes: which block of the disk they start at, and how they
//! are laid.
//!
//! The second target lays them over a database, its log or its journal, in memory, whose two states may
//! say other things of the database: the scrub ends, a second one changes nothing, and each byte it
//! changed is a zero or part of a checksum.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const image = @import("image.zig");
const scrub = @import("scrub.zig");
const sqlite = @import("scrub_sqlite.zig");
const make = @import("scrub_sqlite_test.zig");
const Smith = std.testing.Smith;
const testing = std.testing;
const gpa = testing.allocator;
const bs = image.block_size;
const blocks = 40;
const token = "RAVINETOK-";

fn take(smith: *Smith, buf: []u8) struct { data: []const u8, knob: u64 } {
    const n = smith.sliceWithHash(buf, 0x5401);
    var knob: [8]u8 = @splat(0);
    _ = smith.sliceWithHash(&knob, 0x5402);
    return .{ .data = buf[0..n], .knob = std.mem.readInt(u64, &knob, .little) };
}

fn entry(list: *std.ArrayList([]const u8), data: []const u8, knob: u64) error{OutOfMemory}!void {
    const out = try gpa.alloc(u8, 4 + data.len + 4 + 8);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..][0..data.len], data);
    std.mem.writeInt(u32, out[4 + data.len ..][0..4], 8, .little);
    std.mem.writeInt(u64, out[8 + data.len ..][0..8], knob, .little);
    try list.append(gpa, out);
}

/// A formatted disk holding a token in a file, which links lead to, and committed transactions that go round the end
/// of the journal and wait for their replay.
fn seed() ![]u8 {
    const disk = try gpa.alloc(u8, blocks * bs);
    try image.format(disk, true);
    try image.makeFile(disk, 11, 30, image.root_block, "login.json", token ++ "v1abc");
    // The scrub looks for logins under `/root`, through a link held in its inode and one in a block.
    try image.makeDir(disk, 12, 37, image.root_ino, image.root_block, "root");
    try image.makeLink(disk, 13, 37, ".codex", ".", 0);
    try image.makeLink(disk, 14, 37, "auth.json", "/root/.codex/.codex/.codex/.codex/.codex/.codex/.codex/../login.json", 38);
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    for (0..5) |i| {
        image.setBlockUsed(logical, 31 + i, true);
        j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa) catch |err| switch (err) {
            error.JournalFull => try j.checkpoint(logical, disk, &.{image.bbitmap_block}, &touched, gpa),
            else => return err,
        };
    }
    return disk;
}

fn fuzzScrub(_: void, smith: *Smith) anyerror!void {
    var buf: [4 * bs]u8 = undefined;
    const in = take(smith, &buf);
    const disk = try seed();
    defer gpa.free(disk);
    // The bytes land from a block the knob picks, at an offset in it the knob picks.
    const at = (in.knob % blocks) * bs + (in.knob >> 8) % bs;
    const n = @min(in.data.len, disk.len - at);
    @memcpy(disk[at..][0..n], in.data[0..n]);
    var sim = io_mod.SimStorageIo.init(gpa, in.knob);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    scrub.scrub(gpa, s, h, &.{token}) catch return;
    try expectScrubbed(&sim, s, h);
}

/// That the disk just scrubbed holds no token, but in the blocks of names, and that a second scrub
/// finds nothing to change.
fn expectScrubbed(sim: *io_mod.SimStorageIo, s: io_mod.StorageIo, h: io_mod.Handle) !void {
    const out = try gpa.dupe(u8, sim.contents("fork.tmp") orelse return error.TestUnexpectedResult);
    defer gpa.free(out);
    const named = blocksOfNames(s, h, out) catch |err| switch (err) {
        // The bytes put a token over the superblock's magic, which went with it: no fork mounts it.
        error.NotExt4 => return,
        else => |e| return e,
    };
    for (0..blocks) |b| {
        if (!named.isSet(b)) try testing.expect(!scrub.holdsToken(out[b * bs ..][0..bs], &.{token}));
    }
    scrub.scrub(gpa, s, h, &.{token}) catch return;
    try testing.expectEqualSlices(u8, out, sim.contents("fork.tmp") orelse "");
}

/// The blocks of the inode table, and those of folders, targets and attributes.
fn blocksOfNames(s: io_mod.StorageIo, h: io_mod.Handle, disk: []const u8) !std.StaticBitSet(blocks) {
    var named: std.StaticBitSet(blocks) = .empty;
    var from: ext4.IoBlockReader = .{ .s = s, .h = h, .blocks = blocks };
    var geo = try ext4.Geo.parse(gpa, disk[1024..2048], from.reader());
    defer geo.deinit(gpa);
    for (1..geo.inodes_count + 1) |i| {
        const loc = try geo.inodeLoc(@intCast(i));
        const bytes = disk[@intCast(loc.block * bs + loc.off)..][0..geo.inode_size];
        named.set(@intCast(loc.block));
        const inode = try ext4.Inode.parse(bytes);
        const attributes = ext4.le32(bytes, 104);
        if (attributes < blocks) named.set(attributes);
        switch (inode.kind()) {
            .dir, .link => {},
            .file, .other => continue,
        }
        if (inode.flags & ext4.extents_flag == 0) {
            for (0..15) |k| if (ext4.le32(&inode.iblock, 4 * k) < blocks) named.set(ext4.le32(&inode.iblock, 4 * k));
            continue;
        }
        var exts: [16]ext4.Extent = undefined;
        var tree: [16]u64 = undefined;
        const got = ext4.extents(&geo, &inode, from.reader(), &exts, &tree) catch continue;
        for (exts[0..got.extents]) |e| named.setRangeValue(.{ .start = @intCast(e.pblk), .end = @intCast(e.pblk + e.len) }, true);
    }
    return named;
}

test "fuzz the fork's scrub" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer {
        for (corpus.items) |e| gpa.free(e);
        corpus.deinit(gpa);
    }
    const disk = try seed();
    defer gpa.free(disk);
    // The journal as it is, and its superblock with a length shorter than the journal inode.
    try entry(&corpus, disk[image.journal_block * bs ..][0 .. 2 * bs], image.journal_block);
    var short = try gpa.dupe(u8, disk[image.journal_block * bs ..][0..bs]);
    defer gpa.free(short);
    std.mem.writeInt(u32, short[0x10..0x14], 4, .big);
    try entry(&corpus, short, image.journal_block);
    // An inode table whose root names a loop, and an orphan list that names itself.
    try entry(&corpus, disk[image.itable_block * bs ..][0..bs], image.itable_block);
    var sb = try gpa.dupe(u8, disk[0..2048]);
    defer gpa.free(sb);
    std.mem.writeInt(u32, sb[1024 + 0xE8 ..][0..4], 11, .little);
    try entry(&corpus, sb, 0);
    // The folder that holds the links, and the target held in a block, which leads to itself.
    try entry(&corpus, disk[37 * bs ..][0..bs], 37);
    try entry(&corpus, "/root/auth.json/../auth.json", 38);
    try testing.fuzz({}, fuzzScrub, .{ .corpus = corpus.items });
}

test "a journal shorter than its inode is replayed and punched whole" {
    const disk = try seed();
    defer gpa.free(disk);
    var sim = io_mod.SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    // The journal says it is 12 blocks long; its inode holds 16. Its tail holds a token.
    std.mem.writeInt(u32, disk[image.journal_block * bs + 0x10 ..][0..4], 12, .big);
    @memcpy(disk[(image.journal_block + 14) * bs ..][0..token.len], token);
    try s.pwrite(h, disk, 0);
    try scrub.scrub(gpa, s, h, &.{"NOT-THE-TOKEN"});
    const out = sim.contents("fork.tmp") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.allEqual(u8, out[(image.journal_block + 12) * bs ..][0 .. 4 * bs], 0));
}

/// A database of small pages, the log of its commits and the journal of the last of them.
const Files = struct {
    const page = 512;

    database: []const u8,
    log: []const u8,
    journal: []const u8,

    fn build(a: std.mem.Allocator) !Files {
        var prng = std.Random.DefaultPrng.init(3);
        const r = prng.random();
        var secrets: make.Secrets = .{ .a = a, .r = r };
        const states = try make.growing(a, r, &secrets, .{ .page = page, .maps = true, .spare = 4, .deleted = 3 }, 24, 6);
        var wal = try make.Log.start(a, page, true, 5);
        for (states[2..], states[1 .. states.len - 1]) |is, was| try wal.commit(was, is, true);
        return .{ .database = states[1], .log = wal.out.items, .journal = try make.journalOf(a, page, states[0], states[1], 5) };
    }
};

/// How the bytes are laid: in one piece, or eight by eight at places the knob picks.
fn lay(file: []u8, data: []const u8, knob: u64) void {
    if (knob & 4 == 0) {
        const at = (knob >> 8) % file.len;
        const n = @min(data.len, file.len - at);
        @memcpy(file[@intCast(at)..][0..n], data[0..n]);
        return;
    }
    var prng = std.Random.DefaultPrng.init(knob);
    var rest = data;
    while (rest.len > 0) {
        const at = prng.random().uintLessThan(usize, file.len);
        const n = @min(rest.len, 8, file.len - at);
        @memcpy(file[at..][0..n], rest[0..n]);
        rest = rest[n..];
    }
}

/// Gives the database's file and the state beside it numbers of their own where they say the same
/// things of one database: the size of a page, the bytes left at its end, how many pages there are,
/// which of them are free, and whether there are page maps.
fn disagree(r: std.Random, database: []u8, beside: []u8, is_log: bool) void {
    const page = Files.page;
    const pages: u32 = @intCast(database.len / page);
    var at: usize = 0;
    while (at + page <= database.len) : (at += page) forge(r, database[at..][0..page], @intCast(at / page + 1), pages);
    // Each image lies behind the number of its page.
    const head: usize = if (is_log) 24 else 4;
    const behind: usize = if (is_log) 0 else 4;
    at = if (is_log) 32 else 512;
    while (at + head + page + behind <= beside.len) : (at += head + page + behind) {
        if (!is_log and sqlite.Journal.isStart(beside[at..])) at += 512;
        if (at + head + page + behind > beside.len) break;
        forge(r, beside[at + head ..][0..page], make.get32(beside, at), pages);
        // How many pages the commit says there are.
        if (is_log and make.get32(beside, at + 4) != 0 and r.uintLessThan(u8, 4) == 0) make.put32(beside, at + 4, some(r, pages));
        // The journal's next header starts at a multiple of its sector.
        if (!is_log) {
            const next = std.mem.alignForward(usize, at + head + page + behind, 512);
            if (next + 28 <= beside.len and sqlite.Journal.isStart(beside[next..])) at = next - (head + page + behind);
        }
    }
    if (r.uintLessThan(u8, 4) != 0) return;
    // How many pages there were, or the size of one.
    if (is_log) make.put32(beside, 8, @as(u32, 256) << r.uintLessThan(u5, 4)) else make.put32(beside, if (r.boolean()) 16 else 24, some(r, pages));
}

/// The number of a page, or one near those of `pages`.
fn some(r: std.Random, pages: u32) u32 {
    return if (r.uintLessThan(u8, 8) == 0) r.int(u32) else r.uintLessThan(u32, pages + 4);
}

/// Changes some of the numbers of the first page, and makes some of the others a page of free ones.
fn forge(r: std.Random, image_of: []u8, p: u32, pages: u32) void {
    if (p == 1) {
        if (r.boolean()) image_of[20] = ([_]u8{ 1, 8, 24, 31, 32, 33 })[r.uintLessThan(usize, 6)];
        if (r.boolean()) make.put32(image_of, 32, some(r, pages));
        if (r.uintLessThan(u8, 4) == 0) make.put32(image_of, 28, some(r, pages));
        if (r.uintLessThan(u8, 4) == 0) make.put32(image_of, 52, r.uintLessThan(u32, 3));
        if (r.uintLessThan(u8, 16) == 0) image_of[16] = @as(u8, 1) << r.uintLessThan(u3, 7);
    } else if (r.uintLessThan(u8, 6) == 0) {
        const most: u32 = Files.page / 4 - 2;
        const n = if (r.boolean()) most - r.uintLessThan(u32, 12) else r.uintLessThan(u32, most + 2);
        make.put32(image_of, 0, some(r, pages));
        make.put32(image_of, 4, n);
        for (0..@min(n, most)) |i| make.put32(image_of, 8 + 4 * i, some(r, pages));
    }
}

/// Writes the checksums that a guest would, which knows them: SQLite and the scrub read on past what
/// was laid.
fn seal(file: []u8, is_log: bool) void {
    const page: usize = make.get32(file, if (is_log) 8 else 24);
    if (page < 512 or page > 65536) return;
    if (is_log) {
        const big = file[3] & 1 != 0;
        var sum = make.Log.sumOf(.{ 0, 0 }, file[0..24], big);
        for (sum, 0..) |v, i| make.put32(file, 24 + 4 * i, v);
        var at: usize = 32;
        while (at + 24 + page <= file.len) : (at += 24 + page) {
            @memcpy(file[at + 8 ..][0..8], file[16..24]);
            sum = make.Log.sumOf(sum, file[at..][0..8], big);
            sum = make.Log.sumOf(sum, file[at + 24 ..][0..page], big);
            for (sum, 0..) |v, i| make.put32(file, at + 16 + 4 * i, v);
        }
        return;
    }
    const sector: usize = make.get32(file, 20);
    if (sector < 32 or sector > 65536) return;
    var at = sector;
    while (at + 8 + page <= file.len) : (at += 8 + page) {
        var sum = make.get32(file, 12);
        var k = page - 200;
        while (k > 0) : (k -|= 200) sum +%= file[at + 4 + k];
        make.put32(file, at + 4 + page, sum);
    }
}

fn fuzzDatabase(_: void, smith: *Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    const in = take(smith, &buf);
    try scrubLaid(in.data, in.knob);
}

/// The two lowest bits of the knob pick the file the bytes land in, and whether the log or the journal
/// is there, the fourth gives that one checksums that hold, and the fifth has the two disagree on
/// what both say, with checksums that hold.
fn scrubLaid(data: []const u8, knob: u64) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const from: Files = try .build(a);
    const beside = if (knob & 1 == 0) from.log else from.journal;
    const laid = [2][]u8{ try a.dupe(u8, from.database), try a.dupe(u8, beside) };
    if (knob & 16 != 0) {
        var prng = std.Random.DefaultPrng.init(knob);
        disagree(prng.random(), laid[0], laid[1], knob & 1 == 0);
    }
    lay(laid[@intCast(knob >> 1 & 1)], data, knob);
    if (knob & (8 | 16) != 0) seal(laid[1], knob & 1 == 0);
    var held = [2]make.Memory{ try .of(a, laid[0]), try .of(a, laid[1]) };
    try scrubPair(&held, knob & 1 == 0);
    // The checksums are in the log's frames and at the end of each of the journal's pages.
    var sums: std.DynamicBitSetUnmanaged = try .initEmpty(a, held[1].blocks.len);
    if (knob & 1 == 0) {
        const page = make.get32(laid[1], 8);
        var at: usize = 32;
        while (page > 0 and at + 24 <= laid[1].len) : (at += 24 + @as(usize, page)) sums.setRangeValue(.{ .start = at + 16, .end = at + 24 }, true);
    } else {
        const sector = @max(make.get32(laid[1], 20), 1);
        const page = make.get32(laid[1], 24);
        var at: usize = sector;
        while (std.math.isPowerOfTwo(sector) and at + 4 + page + 4 <= laid[1].len) {
            sums.setRangeValue(.{ .start = at + 4 + page, .end = at + 8 + page }, true);
            at += 8 + @as(usize, page);
            const head = std.mem.alignForward(usize, at, sector);
            if (head + 28 <= laid[1].len and sqlite.Journal.isStart(laid[1][head..])) at = head + sector;
        }
    }
    for (laid, held, 0..) |was, is, i| {
        for (was, is.blocks[0..was.len], 0..) |x, y, k| {
            if (x != y and y != 0 and y != '*' and !(i == 1 and sums.isSet(k))) return error.TestUnexpectedResult;
        }
        try testing.expect(std.mem.allEqual(u8, is.blocks[was.len..], 0));
    }
    const once = [2][]const u8{ try a.dupe(u8, held[0].blocks), try a.dupe(u8, held[1].blocks) };
    try scrubPair(&held, knob & 1 == 0);
    for (once, held) |x, y| try testing.expect(std.mem.eql(u8, x, y.blocks));
}

fn scrubPair(held: *[2]make.Memory, is_log: bool) !void {
    const room = try sqlite.Room.create(gpa);
    defer gpa.destroy(room);
    var files = [2]sqlite.File{ held[0].file(), held[1].file() };
    var group: sqlite.Group = .{};
    const start = held[1].blocks[0..sqlite.magic.len];
    if (std.mem.startsWith(u8, held[0].blocks, sqlite.magic)) group.database = &files[0];
    if (is_log and sqlite.Log.isStart(start)) group.log = &files[1];
    if (!is_log and (sqlite.Journal.isStart(held[1].blocks) or sqlite.Journal.isBlank(held[1].blocks))) group.journal = &files[1];
    if (group.database == null and group.log == null and group.journal == null) return;
    switch (try sqlite.scrub(gpa, room, &scrub.login_token_prefixes, group, true)) {
        .read => {},
        .plain => |h| try sqlite.seal(room, &h),
    }
}

test "fuzz the scrub of a database, its log and its journal" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const from: Files = try .build(arena.allocator());
    var corpus: std.ArrayList([]const u8) = .empty;
    defer {
        for (corpus.items) |e| gpa.free(e);
        corpus.deinit(gpa);
    }
    // The files as they are, a page of each laid over another, and a header of ones.
    try entry(&corpus, "", 0);
    try entry(&corpus, "", 1);
    try entry(&corpus, from.database[512..1536], 512 * 5 << 8);
    try entry(&corpus, from.log[32..600], (32 + 536 * 3) << 8 | 2);
    try entry(&corpus, from.journal[512..1024], (512 + 520 * 2) << 8 | 3);
    try entry(&corpus, &@as([24]u8, @splat(0xFF)), 28 << 8 | 1);
    try entry(&corpus, &@as([64]u8, @splat(1)), 7 << 8 | 4);
    // The same bytes in a log and a journal whose checksums hold.
    try entry(&corpus, from.database[512..1536], (32 + 536 * 3) << 8 | 10);
    try entry(&corpus, &@as([64]u8, @splat(1)), 7 << 8 | 15);
    // A file that leaves 8 bytes of each page free, below a log that leaves none.
    try entry(&corpus, &.{8}, 20 << 8);
    // Two states that disagree, one of them in the log and one in the journal.
    for (0..8) |i| try entry(&corpus, "", i << 8 | 16 | i % 2);
    try testing.fuzz({}, fuzzDatabase, .{ .corpus = corpus.items });
}

test "random bytes over a database, its log and its journal" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    for (0..200) |_| {
        var data: [600]u8 = undefined;
        const n = r.uintLessThan(usize, data.len);
        r.bytes(data[0..n]);
        // Small numbers name pages and places that are there.
        if (r.boolean()) for (data[0..n], 0..) |*c, i| {
            c.* = if (i % 4 == 3) c.* % 64 else if (i % 4 == 2) c.* % 2 else 0;
        };
        try scrubLaid(data[0..n], r.int(u64));
    }
}
