//! The files of a fork's disk that hold SQLite databases (`scrub_sqlite.zig`), as the scrub's pass over
//! files (`scrub_files.zig`) meets them. That pass knows one by its first bytes and puts it aside;
//! once it went over every other file, each is scrubbed here as a database. One that does not read
//! as SQLite's format goes by the rule of every other file, and so does one past `aside_max`.
//!
//! A database is read with the log or the journal beside it, which the pass over folders notes by their
//! names. One whose database is not found is a database's state by itself when it holds the first page. When it
//! does not, it goes by the plain rule, and its checksums hold: its database is still beside it in the
//! fork.

const std = @import("std");
const ext4 = @import("ext4.zig");
const files = @import("scrub_files.zig");
const sqlite = @import("scrub_sqlite.zig");
const io_mod = @import("io.zig");

const block_size = ext4.block_size;
const Block = ext4.Block;
const Fs = files.Fs;
const Error = files.Error;

/// How many times the blocks it holds a file may say it is long, and end: no work or memory follows a
/// size alone, which costs a guest nothing. A database has one hole at most, SQLite's locked page.
const size_per_held = 2;

/// The most logs and journals whose names are kept, and the most blocks of folders read to find the
/// files beside them: past them a log is one that found no database.
const notes_max = 4096;
const search_blocks_max = 1 << 18;
/// The most files put aside. An inode costs a guest little, and many may name one block: past them a
/// file goes by the plain rule as the pass over files meets it.
pub const aside_max = 65536;

/// What the first bytes of a file say it is.
pub const Kind = enum {
    database,
    log,
    journal,
    /// The journal of a database, which SQLite is done with and kept, or any file that starts with
    /// zeros.
    blank,
};

pub fn kindOf(start: []const u8) ?Kind {
    if (std.mem.startsWith(u8, start, sqlite.magic)) return .database;
    if (sqlite.Log.isStart(start)) return .log;
    if (sqlite.Journal.isStart(start)) return .journal;
    if (sqlite.Journal.isBlank(start)) return .blank;
    return null;
}

/// A file put aside, and those beside it, by their places in the list.
pub const Aside = struct { ino: u32, kind: Kind, log: ?usize = null, journal: ?usize = null, taken: bool = false };

/// The name of a log or a journal, in folder `folder`.
pub const Note = struct {
    const Suffix = enum { log, journal };

    folder: u32,
    ino: u32,
    /// The name of the database beside it, as its own starts.
    len: u8,
    name: [files.name_max]u8,
    suffix: Suffix,

    fn suffixOf(name: []const u8) ?struct { is: Suffix, text: []const u8 } {
        if (std.mem.endsWith(u8, name, "-wal")) return .{ .is = .log, .text = "-wal" };
        if (std.mem.endsWith(u8, name, "-journal")) return .{ .is = .journal, .text = "-journal" };
        return null;
    }
};

/// Notes the names of logs and journals in `block`, one of folder `folder`.
pub fn note(fs: *Fs, folder: u32, block: *const Block) error{OutOfMemory}!void {
    if (std.mem.indexOf(u8, block, "-wal") == null and std.mem.indexOf(u8, block, "-journal") == null) return;
    var it: ext4.Dirents = .{ .block = block };
    // A folder that does not read on holds no more names for the kernel either.
    while (it.next() catch null) |e| {
        if (fs.notes.items.len == notes_max) return;
        const suffix = Note.suffixOf(e.name) orelse continue;
        const len = e.name.len - suffix.text.len;
        if (len == 0) continue;
        var n: Note = .{ .folder = folder, .ino = e.ino, .len = @intCast(len), .name = undefined, .suffix = suffix.is };
        @memcpy(n.name[0..len], e.name[0..len]);
        try fs.notes.append(fs.gpa, n);
    }
}

/// The place of file `ino` of kind `kind` in the list, which is in the order of the numbers, unless
/// another has it already.
fn placeOf(fs: *const Fs, ino: u32, kind: Kind) ?usize {
    const list = fs.aside.items;
    const i = std.sort.lowerBound(Aside, list, ino, struct {
        fn order(want: u32, a: Aside) std.math.Order {
            return std.math.order(want, a.ino);
        }
    }.order);
    return if (i < list.len and list[i].ino == ino and list[i].kind == kind and !list[i].taken) i else null;
}

/// Puts each log and each journal beside its database. A folder that is broken finds none.
fn pair(fs: *Fs) Error!void {
    fs.past_link = false;
    const before = fs.counter.blocks;
    for (fs.notes.items) |*n| {
        if (fs.counter.blocks - before > search_blocks_max) return;
        const beside = switch (n.suffix) {
            .log => placeOf(fs, n.ino, .log),
            .journal => placeOf(fs, n.ino, .journal) orelse placeOf(fs, n.ino, .blank),
        } orelse continue;
        const found = fs.find(n.folder, n.name[0..n.len], null) catch |err| switch (err) {
            // The folder's blocks were read when its names were: one that does not read now is the
            // Mac's disk failing.
            error.OutOfMemory, error.Unreadable => |e| return e,
            else => continue,
        } orelse continue;
        const db = &fs.aside.items[placeOf(fs, found.ino, .database) orelse continue];
        const place = switch (n.suffix) {
            .log => &db.log,
            .journal => &db.journal,
        };
        if (place.* != null) continue;
        place.* = beside;
        fs.aside.items[beside].taken = true;
    }
}

/// Where the blocks of a file lie on the disk, found in its extent tree as they are asked for. The
/// tree was walked whole once (`open`); what a forged disk makes of it since reads as a hole.
const Map = struct {
    const Node = struct { block: u64 = 0, bytes: Block = undefined };

    /// The blocks from `first` on that lie together; at null, what the file does not hold: a hole, or
    /// blocks it was given and never wrote, which hold what they held before.
    const Run = struct { first: u64 = 0, len: u64 = 0, at: ?u64 = null };

    fs: *Fs,
    root: [60]u8,
    nodes: [ext4.depth_max]Node = @splat(.{}),
    last: Run = .{},
    /// The blocks it holds, and where the last of them ends.
    held: u64 = 0,
    end: u64 = 0,

    /// Walks the tree of `inode` once, which counts what it says it holds and empties what the file
    /// never wrote.
    fn open(m: *Map, fs: *Fs, inode: *const ext4.Inode, tokens: []const []const u8) Error!void {
        m.* = .{ .fs = fs, .root = inode.iblock };
        var pieces = try fs.piecesOf(inode);
        pieces.kept_from = tokens;
        while (try pieces.next()) |e| {
            if (!e.written) try fs.empty(e);
            m.held += e.len;
            m.end = @as(u64, e.lblk) + e.len;
        }
    }

    fn file(m: *Map, size: u64) sqlite.File {
        return .{
            .blocks = .{ .ctx = m, .read = read, .write = write },
            .size = size,
            .count = @max(m.end, size / block_size + @intFromBool(size % block_size != 0)),
        };
    }

    /// Whether the file is as long as what it holds lets it be.
    fn isDense(m: *const Map, size: u64) bool {
        return m.end <= size_per_held * m.held and size / block_size <= size_per_held * m.held;
    }

    /// The run that block `b` of the file is in, or the hole: one that a broken tree leaves goes as far as
    /// what is broken, since a file may say that it ends at any block.
    fn find(m: *Map, b: u64) ext4.Error!Run {
        if (b >= m.last.first and b - m.last.first < m.last.len) return m.last;
        m.last = try m.search(b);
        return m.last;
    }

    fn search(m: *Map, b: u64) ext4.Error!Run {
        var bytes: []const u8 = &m.root;
        var hole: Run = .{ .first = b, .len = std.math.maxInt(u64) - b };
        var depth: ?u16 = null;
        // Each turn goes one level down.
        for (0..ext4.depth_max + 1) |level| {
            const count = ext4.le16(bytes, 2);
            const below = ext4.le16(bytes, 6);
            if (ext4.le16(bytes, 0) != 0xF30A or 12 + 12 * @as(usize, count) > bytes.len or below != depth orelse below) return hole;
            // The last entry that starts at the block or before it.
            var from: usize = 0;
            var to: usize = count;
            while (from < to) {
                const mid = (from + to) / 2;
                if (ext4.le32(bytes, 12 + 12 * mid) <= b) from = mid + 1 else to = mid;
            }
            if (from < count) hole.len = @min(hole.len, ext4.le32(bytes, 12 + 12 * from) - b);
            if (from == 0) return hole;
            const e = bytes[12 + 12 * (from - 1) ..][0..12];
            const first = ext4.le32(e, 0);
            if (below == 0) {
                const said = ext4.le16(e, 4);
                const written = said <= 32768;
                const len: u64 = if (written) said else said - 32768;
                if (b - first >= len) return hole;
                const at = @as(u64, ext4.le32(e, 8)) | @as(u64, ext4.le16(e, 6)) << 32;
                if (!m.fs.geo.within(at, len)) return hole;
                return .{ .first = first, .len = len, .at = if (written) at else null };
            }
            if (level == ext4.depth_max) break;
            const node = &m.nodes[level];
            const at = @as(u64, ext4.le32(e, 4)) | @as(u64, ext4.le16(e, 8)) << 32;
            if (!m.fs.geo.within(at, 1)) break;
            if (node.block != at) {
                node.block = 0;
                try m.fs.reader.get(at, &node.bytes);
                node.block = at;
            }
            bytes = &node.bytes;
            depth = below - 1;
        }
        return hole;
    }

    fn read(ctx: *anyopaque, first: u64, out: []u8) sqlite.Error!void {
        const m: *Map = @ptrCast(@alignCast(ctx));
        var n: usize = 0;
        while (n < out.len) {
            const b = first + n / block_size;
            const run = try m.find(b);
            const len: usize = @intCast(@min((out.len - n) / block_size, run.len - (b - run.first)) * block_size);
            if (run.at) |at| {
                // Read as the pass over files reads: a block it cannot get is unreadable.
                m.fs.s.preadExact(m.fs.h, out[n..][0..len], (at + (b - run.first)) * block_size) catch return error.Unreadable;
            } else @memset(out[n..][0..len], 0);
            n += len;
        }
    }

    fn write(ctx: *anyopaque, first: u64, bytes: []const u8) sqlite.Error!void {
        const m: *Map = @ptrCast(@alignCast(ctx));
        var n: usize = 0;
        while (n < bytes.len) {
            const b = first + n / block_size;
            const run = try m.find(b);
            const len: usize = @intCast(@min((bytes.len - n) / block_size, run.len - (b - run.first)) * block_size);
            if (run.at) |at| try m.fs.s.pwrite(m.fs.h, bytes[n..][0..len], (at + (b - run.first)) * block_size);
            n += len;
        }
    }

    /// Keeps the blocks the file wrote from the pass over the disk, which would read them as a run of
    /// bytes.
    fn keep(m: *Map) Error!void {
        var b: u64 = 0;
        while (b < m.end) {
            const run = try m.find(b);
            const len = @min(run.first + run.len, m.end) - b;
            if (run.at) |at| {
                const from: usize = @intCast(at + (b - run.first));
                m.fs.kept.setRangeValue(.{ .start = from, .end = from + @as(usize, @intCast(len)) }, true);
            }
            b += len;
        }
    }
};

/// Scrubs the files that the pass over files put aside.
pub fn scrubAside(fs: *Fs, stream: *files.Stream, tokens: []const []const u8, clean: ?*std.DynamicBitSetUnmanaged) Error!void {
    if (fs.aside.items.len == 0) return;
    try pair(fs);
    const work = try fs.gpa.create(Work);
    defer fs.gpa.destroy(work);
    work.* = .{ .fs = fs, .stream = stream, .tokens = tokens, .clean = clean, .room = try sqlite.Room.create(fs.gpa) };
    defer fs.gpa.destroy(work.room);
    work.room.unsealed = fs.planted.log_not_sealed;
    for (fs.aside.items) |a| {
        if (a.taken) continue;
        work.n = 0;
        var group: sqlite.Group = switch (a.kind) {
            .database => .{ .database = try work.open(a.ino) },
            .log => .{ .log = try work.open(a.ino) },
            .journal => .{ .journal = try work.open(a.ino) },
            .blank => {
                fs.where.ino = a.ino;
                try work.plain(a.ino);
                continue;
            },
        };
        if (a.log) |i| group.log = try work.open(fs.aside.items[i].ino);
        if (a.journal) |i| group.journal = try work.open(fs.aside.items[i].ino);
        fs.where.ino = a.ino;
        try work.scrub(group);
    }
}

/// The files of the group at hand.
const Work = struct {
    const Member = struct { ino: u32, inode: ext4.Inode, map: Map, file: sqlite.File };

    fs: *Fs,
    stream: *files.Stream,
    tokens: []const []const u8,
    clean: ?*std.DynamicBitSetUnmanaged,
    room: *sqlite.Room,
    member: [3]Member = undefined,
    n: usize = 0,

    fn open(w: *Work, ino: u32) Error!*sqlite.File {
        w.fs.where.ino = ino;
        const m = &w.member[w.n];
        w.n += 1;
        m.ino = ino;
        var raw: Block = undefined;
        m.inode = (try w.fs.load(ino, &raw)).inode;
        try m.map.open(w.fs, &m.inode, w.tokens);
        m.file = m.map.file(m.inode.size);
        return &m.file;
    }

    /// Scrubs file `ino` by the rule of every other file.
    fn plain(w: *Work, ino: u32) Error!void {
        w.fs.where.ino = ino;
        var raw: Block = undefined;
        const inode = (try w.fs.load(ino, &raw)).inode;
        try w.fs.scrubFile(w.stream, &inode, w.tokens, w.clean, null);
        if (w.stream.cut) w.fs.where.cut.add(ino);
    }

    fn scrub(w: *Work, group: sqlite.Group) Error!void {
        const members = w.member[0..w.n];
        const dense = for (members) |*m| {
            if (!m.map.isDense(m.inode.size)) break false;
        } else true;
        switch (try sqlite.scrub(w.fs.gpa, w.room, w.tokens, group, dense)) {
            .read => {},
            .plain => |held| {
                for (members) |*m| try w.plain(m.ino);
                try sqlite.seal(w.room, &held);
            },
        }
        // What was read as pages, or sealed, is no run of bytes for the pass over the disk.
        for (members) |*m| try m.map.keep();
    }
};

const testing = std.testing;
const image = @import("image.zig");

test "what a file's tree no longer names is one hole, however long the file says it is" {
    const disk = try testing.allocator.alloc(u8, 40 * block_size);
    defer testing.allocator.free(disk);
    try image.format(disk, true);
    // Two leaves below the inode; the second holds the file's last block.
    image.writeInodeTree(disk, 11, 0x8180, 0, 1, 30, &.{.{ .start = 32, .len = 1 }}, 1);
    const inode = image.inodeBytes(disk, 11);
    const root = inode[40..100];
    @memcpy(root[24..36], root[12..24]);
    std.mem.writeInt(u16, root[2..4], 2, .little);
    std.mem.writeInt(u32, root[24..28], 7, .little);
    std.mem.writeInt(u32, root[28..32], 31, .little);
    @memcpy(disk[31 * block_size ..][0..block_size], disk[30 * block_size ..][0..block_size]);
    std.mem.writeInt(u32, disk[31 * block_size + 12 ..][0..4], std.math.maxInt(u32), .little);
    std.mem.writeInt(u32, disk[31 * block_size + 20 ..][0..4], 33, .little);
    var mem: image.MemReader = .{ .img = disk };
    var geo = try ext4.Geo.parse(testing.allocator, disk[1024..2048], mem.reader());
    defer geo.deinit(testing.allocator);
    var counter: files.Counter = .{ .from = mem.reader() };
    var where: files.Where = .{};
    var fs = try Fs.init(testing.allocator, undefined, undefined, &geo, &counter, disk[1024..2048], &where);
    defer fs.deinit();
    var map: Map = undefined;
    try map.open(&fs, &(try ext4.Inode.parse(inode)), &.{});
    try testing.expectEqual(1 << 32, map.end);
    try testing.expectEqual(33, (try map.find(std.math.maxInt(u32))).at);
    try testing.expectEqual(32, (try map.find(0)).at);
    // A page of zeros that a database empties, on the second leaf.
    @memset(disk[31 * block_size ..][0..block_size], 0);
    try map.keep();
    try testing.expect(fs.kept.isSet(32) and !fs.kept.isSet(33));
}

/// Writes a disk of `groups_n` groups of 32,768 files each. They share one table of inodes, whose every
/// file is the block that starts with `start`; inode 2 is the root folder.
fn manyFiles(gpa: std.mem.Allocator, groups_n: u32, start: []const u8) ![]u8 {
    const per_group = 32768;
    const table = 40;
    const table_blocks = per_group * image.inode_size / block_size;
    const data = table + table_blocks;
    const bpg = 512;
    const disk = try gpa.alloc(u8, @max(groups_n * bpg, data + 1) * block_size);
    errdefer gpa.free(disk);
    try image.format(disk[0 .. 40 * block_size], true);
    @memset(disk[40 * block_size ..], 0);
    const sb = disk[1024..2048];
    const n: u32 = @intCast(try std.math.divCeil(usize, disk.len / block_size, bpg));
    for ([_][2]u32{ .{ 0, n * per_group }, .{ 4, @intCast(disk.len / block_size) }, .{ 32, bpg }, .{ 40, per_group }, .{ 0x5C, 0 } }) |field| std.mem.writeInt(u32, sb[field[0]..][0..4], field[1], .little);
    const root = image.inodeBytes(disk, image.root_ino).*;
    image.writeInode(disk, 11, 0x8180, block_size, 1, data, 1, 1);
    const file = image.inodeBytes(disk, 11).*;
    for (0..per_group) |i| disk[table * block_size + i * image.inode_size ..][0..image.inode_size].* = if (i + 1 == image.root_ino) root else file;
    @memset(disk[image.ibitmap_block * block_size ..][0..block_size], 0xFF);
    @memset(disk[image.bbitmap_block * block_size ..][0..block_size], 0xFF);
    for (0..n) |g| {
        const d = disk[image.gdt_block * block_size + 32 * g ..][0..32];
        @memset(d, 0);
        for ([_]u32{ image.bbitmap_block, image.ibitmap_block, table }, 0..) |b, k| std.mem.writeInt(u32, d[4 * k ..][0..4], b, .little);
    }
    @memcpy(disk[data * block_size ..][0..start.len], start);
    return disk;
}

test "a disk of many files that all start as a database takes no more memory for each" {
    const disk = try manyFiles(testing.allocator, 16, sqlite.magic);
    defer testing.allocator.free(disk);
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer testing.expect(limited.deinit() == .ok) catch @panic("leak");
    limited.requested_memory_limit = 12 << 20;
    // Together they say that they hold more blocks than the disk has.
    try testing.expectError(error.Extent, @import("scrub.zig").scrub(limited.allocator(), s, h, &.{"ghp_"}));
}

test "a database past the most that are put aside goes by the rule of every other file, and the scrub says so" {
    const disk = try testing.allocator.alloc(u8, 40 * block_size);
    defer testing.allocator.free(disk);
    try image.format(disk, true);
    try image.makeFile(disk, 11, 30, image.root_block, "state.db", sqlite.magic ++ "say ghp_0123456789abcdefghijABCDEFGHIJ012345 ");
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    var mem: image.MemReader = .{ .img = disk };
    var geo = try ext4.Geo.parse(testing.allocator, disk[1024..2048], mem.reader());
    defer geo.deinit(testing.allocator);
    var counter: files.Counter = .{ .from = mem.reader() };
    var where: files.Where = .{};
    var fs = try Fs.init(testing.allocator, s, h, &geo, &counter, disk[1024..2048], &where);
    defer fs.deinit();
    const stream = try testing.allocator.create(files.Stream);
    defer testing.allocator.destroy(stream);
    const inode = try ext4.Inode.parse(image.inodeBytes(disk, 11));
    try fs.aside.appendNTimes(testing.allocator, .{ .ino = 1, .kind = .blank }, aside_max - 1);
    for (0..3) |k| {
        try fs.scrubFile(stream, &inode, &.{"ghp_"}, null, 11 + @as(u32, @intCast(k)));
        const text = (sim.contents("fork.tmp") orelse return error.TestUnexpectedResult)[30 * block_size ..][0..64];
        try testing.expectEqual(k == 0, std.mem.find(u8, text, "ghp_0123") != null);
        try testing.expectEqual(aside_max, fs.aside.items.len);
        try testing.expectEqual(@as(u32, if (k == 0) 0 else 12), where.past_aside);
    }
}
