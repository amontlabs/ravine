//! A SQLite database to a fork's scrub (`scrub.zig`), with its write-ahead log or its rollback
//! journal: which of their bytes are one text. What a token or a private key is stays in `scrub_tokens.zig` and `scrub_pem.zig`.
//!
//! 1. A value is one text: each text or blob of a row is judged by itself, from its first byte to its
//!    last, over all the pages it lies on. What stands beside it, a length, a number or the next
//!    value, is no part of it.
//! 2. What SQLite reads as its own is never written: page headers, lengths and numbers of rows, page
//!    numbers, the list of free pages, page maps, and numbers in rows.
//! 3. What nothing uses is loose: free space in a page, and pages that nothing leads to by the list of
//!    free ones. There a sign of a secret is enough, and no proof is needed.
//! 4. When a secret was found, the pages that nothing uses are emptied, since a piece of one looks
//!    like nothing; when it was a private key, the free space inside pages goes too.
//! 5. A checksum that held is written again, and one that did not is left wrong: a log and a journal
//!    end where they ended.
//!
//! A log holds newer images of pages, and the journal of a change that was cut short the older ones
//! that SQLite puts back. A reader gets those, and the database's file for the rest; someone who
//! removes the log or the journal gets the file alone. Both states are gone over, so both stay sound. A
//! long row that both hold may start on two images of one page and go on in the same others, or start on
//! one page and go on in two images of another. The file alone is gone over first, and nothing is
//! written there that a reader of both gets: each of the two is judged by the whole text, before a
//! part of it is gone.
//!
//! Every byte is the guest's. What does not read as SQLite's own format is left to the plain rule,
//! which reads a file as a run of bytes. Each page joins one row at most and the list of free pages
//! goes through each once, so no loop of numbers goes on, and the work is bounded by the blocks the
//! files hold.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const files = @import("scrub_files.zig");
const names = @import("scrub_names.zig");
const pem = @import("scrub_pem.zig");
const token_forms = @import("scrub_tokens.zig");

const block_size = ext4.block_size;
const Block = ext4.Block;

/// What a database starts with.
pub const magic = "SQLite format 3\x00";
/// The bytes of a database before its first page's tree.
const header_size = 100;
const page_min = 512;
const page_max = 65536;
/// The fewest bytes of a page that SQLite uses.
const usable_min = 480;
/// Fewer pages than this, and no page number starts with the byte that a page of a tree starts with.
const pages_max = 1 << 25;
/// The byte SQLite locks: the page it lies on holds nothing.
const lock_byte = 1 << 30;
/// The bytes of the number that a page of a long row starts with.
const number_size = 4;
/// As many bytes as show the rest of a token or of a private key's header.
const rest_max = @max(token_forms.prefix_max + token_forms.token_min, pem.marker_max);

pub const Error = io_mod.Error || ext4.Error || error{OutOfMemory};

/// The blocks of a file in its own order.
pub const Blocks = struct {
    ctx: *anyopaque,
    /// Fills `out`, whole blocks, from block `first` on. What the file does not hold is zeros.
    read: *const fn (ctx: *anyopaque, first: u64, out: []u8) Error!void,
    /// Writes `bytes`, whole blocks that were read from `first` on.
    write: *const fn (ctx: *anyopaque, first: u64, bytes: []const u8) Error!void,
};

pub const File = struct {
    blocks: Blocks,
    size: u64,
    /// The blocks from its first to the last it holds, which may lie past its size.
    count: u64,
    /// The block after the last one read: a file read in its order is read ahead.
    next: u64 = 0,
    /// The page images a view read, by their place in the file: two lie a page apart or more.
    used: std.DynamicBitSetUnmanaged = .{},
    /// The first byte the scrub changed.
    changed: ?u64 = null,
};

/// The files read as one database.
pub const Group = struct { database: ?*File = null, log: ?*File = null, journal: ?*File = null };

/// How a group was scrubbed.
pub const Outcome = union(enum) {
    /// As a database.
    read,
    /// Not at all: it is the plain rule's, nothing was written, and once that rule went over the files
    /// their checksums are written again (`seal`).
    plain: Held,
};

/// The files whose checksums held.
pub const Held = struct { log: ?Log = null, journal: ?Journal = null };

/// Writes again the checksums of the files of a group that went by the plain rule.
pub fn seal(room: *Room, held: *const Held) Error!void {
    room.cache.drop();
    if (held.log) |*l| try l.seal(room, 0);
    if (held.journal) |*j| try j.seal(room);
    try room.cache.flush();
}

/// The blocks read last, of the files of a group. A changed one is written when its room is needed
/// or by `flush`; one that stays as it was is not written.
const Cache = struct {
    const slots = 16;
    const slot_blocks = 16;

    const Slot = struct {
        file: ?*File = null,
        chunk: u64 = 0,
        held: u16 = 0,
        changed: u16 = 0,
        used: u64 = 0,
    };

    slot: [slots]Slot = @splat(.{}),
    turn: u64 = 0,
    bytes: [slots][slot_blocks * block_size]u8 = undefined,

    const Place = struct { bytes: *Block, slot: *Slot, bit: u16 };

    /// Block `b` of `f`.
    fn hold(c: *Cache, f: *File, b: u64) Error!Place {
        const chunk = b / slot_blocks;
        var i: usize = 0;
        for (&c.slot, 0..) |*s, k| {
            if (s.file == f and s.chunk == chunk) {
                i = k;
                break;
            }
            if (s.used < c.slot[i].used) i = k;
        } else {
            try c.write(i);
            c.slot[i] = .{ .file = f, .chunk = chunk };
        }
        const s = &c.slot[i];
        c.turn += 1;
        s.used = c.turn;
        const at: usize = @intCast(b % slot_blocks);
        const bit = @as(u16, 1) << @intCast(at);
        if (s.held & bit == 0) {
            const most: usize = if (b == f.next) slot_blocks else at + 1;
            var to = at + 1;
            while (to < most and s.held >> @intCast(to) & 1 == 0 and chunk * slot_blocks + to < f.count) to += 1;
            try f.blocks.read(f.blocks.ctx, b, c.bytes[i][at * block_size .. to * block_size]);
            for (at..to) |k| s.held |= @as(u16, 1) << @intCast(k);
            f.next = chunk * slot_blocks + to;
        }
        return .{ .bytes = c.bytes[i][at * block_size ..][0..block_size], .slot = s, .bit = bit };
    }

    /// Writes the blocks of slot `i` that changed, each run of them in one write.
    fn write(c: *Cache, i: usize) Error!void {
        const s = &c.slot[i];
        const f = s.file orelse return;
        var k: usize = 0;
        while (k < slot_blocks) {
            var to = k;
            while (to < slot_blocks and s.changed >> @intCast(to) & 1 != 0) to += 1;
            if (to > k) try f.blocks.write(f.blocks.ctx, s.chunk * slot_blocks + k, c.bytes[i][k * block_size .. to * block_size]);
            k = to + 1;
        }
        s.changed = 0;
    }

    /// Writes every block that changed, and holds none after it.
    fn flush(c: *Cache) Error!void {
        for (0..slots) |i| try c.write(i);
        c.drop();
    }

    fn drop(c: *Cache) void {
        c.slot = @splat(.{});
    }

    fn read(c: *Cache, f: *File, at: u64, out: []u8) Error!void {
        var n: usize = 0;
        while (n < out.len) {
            const in: usize = @intCast((at + n) % block_size);
            const take = @min(out.len - n, block_size - in);
            const held = try c.hold(f, (at + n) / block_size);
            @memcpy(out[n..][0..take], held.bytes[in..][0..take]);
            n += take;
        }
    }

    /// Puts `bytes` at `at`, or `len` zeros when there are none.
    fn put(c: *Cache, f: *File, at: u64, len: usize, bytes: ?[]const u8) Error!void {
        var n: usize = 0;
        while (n < len) {
            const in: usize = @intCast((at + n) % block_size);
            const take = @min(len - n, block_size - in);
            const held = try c.hold(f, (at + n) / block_size);
            const to = held.bytes[in..][0..take];
            const same = if (bytes) |b| std.mem.eql(u8, to, b[n..][0..take]) else std.mem.allEqual(u8, to, 0);
            if (!same) {
                if (bytes) |b| @memcpy(to, b[n..][0..take]) else @memset(to, 0);
                held.slot.changed |= held.bit;
                f.changed = @min(at + n, f.changed orelse at + n);
            }
            n += take;
        }
    }
};

/// A text as it is read: a window of it at a time, and where each part of the window lies.
const Text = struct {
    const cap = 64 * block_size;
    const look = files.look_blocks * block_size;
    /// A part is what one page holds of a row, but for the first and the last.
    const parts_max = cap / (usable_min - number_size) + 4;

    /// `write` says whether what is found in it is erased there.
    const Part = struct { from: usize, file: *File, at: u64, write: bool };

    bytes: [cap]u8 = undefined,
    n: usize = 0,
    /// What starts before it was scanned already: it stays for a key that ends in what follows.
    scanned: usize = 0,
    parts: [parts_max]Part = undefined,
    parts_n: usize = 0,
    /// It holds pages that start at no known place, behind their numbers.
    shifted: bool = false,

    fn clear(t: *Text) void {
        t.n = 0;
        t.scanned = 0;
        t.parts_n = 0;
    }
};

/// What the scrub of a group works in. It is made once for all the groups of a disk.
pub const Room = struct {
    cache: Cache = .{},
    text: Text = .{},
    /// The header of a row: SQLite's most columns take 160 KiB.
    head: [64 * block_size]u8 = undefined,
    /// The page whose cells are read.
    page: [page_max]u8 = undefined,
    /// Per-byte flags for post-scrub row verification (bit 0: non-text, bit 1: column end).
    row_flags: [Text.cap]u8 = undefined,
    /// A planted fault: the checksums of a log stay as they were.
    unsealed: bool = false,

    pub fn create(gpa: std.mem.Allocator) error{OutOfMemory}!*Room {
        const room = try gpa.create(Room);
        room.cache.turn = 0;
        room.cache.drop();
        room.text.clear();
        room.unsealed = false;
        return room;
    }
};

/// The image of a page.
const Image = struct { file: *File, at: u64 };

fn u16At(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

fn u32At(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

fn pageSize(v: u32) ?u32 {
    return if (v >= page_min and v <= page_max and std.math.isPowerOfTwo(v)) v else null;
}

const Varint = struct { value: u64, end: usize };

fn varint(b: []const u8, at: usize) ?Varint {
    var v: u64 = 0;
    for (0..9) |i| {
        if (at + i >= b.len) return null;
        const c = b[at + i];
        if (i == 8) return .{ .value = v << 8 | c, .end = at + 9 };
        v = v << 7 | (c & 0x7F);
        if (c < 0x80) return .{ .value = v, .end = at + i + 1 };
    }
    return null;
}

/// How many bytes a column of serial type `t` takes.
fn columnLen(t: u64) u64 {
    return switch (t) {
        0, 8...11 => 0,
        1...4 => t,
        5 => 6,
        6, 7 => 8,
        else => (t - 12) / 2,
    };
}

/// More images of a log or a journal than this are not followed.
const images_max = 1 << 20;

/// A write-ahead log: frames, each the image of a page behind a header, whose checksum goes over all
/// that lies before it.
pub const Log = struct {
    const magic_low = 0x377f0682;
    const version = 3007000;
    const head_size = 32;
    const frame_head = 24;

    file: *File,
    page: u32,
    /// Its sums read the bytes as words with the high byte first.
    big: bool,
    /// The frames it has room for, those whose checksums hold, and those up to the last commit.
    frames: u64,
    held: u64 = 0,
    committed: u64 = 0,
    /// The pages of the database after the last commit.
    pages: u32 = 0,

    /// Whether a file starts as a log does.
    pub fn isStart(start: []const u8) bool {
        return start.len >= 4 and u32At(start, 0) & ~@as(u32, 1) == magic_low;
    }

    fn at(l: *const Log, k: u64) u64 {
        return head_size + k * (frame_head + @as(u64, l.page));
    }

    /// Reads `f` as SQLite does when it opens a database after a crash; null when that takes nothing of
    /// it. `newest` gets the last committed image of each page, in the order of the pages.
    fn open(room: *Room, a: std.mem.Allocator, f: *File, newest: *std.ArrayList(u64)) Error!?Log {
        if (f.size < head_size) return null;
        var head: [head_size]u8 = undefined;
        try room.cache.read(f, 0, &head);
        if (!isStart(&head) or u32At(&head, 4) != version) return null;
        const page = pageSize(u32At(&head, 8)) orelse return null;
        var l: Log = .{ .file = f, .page = page, .big = head[3] & 1 != 0, .frames = (f.size - head_size) / (frame_head + page) };
        var sum: Sum = .{ .big = l.big };
        sum.add(head[0..24]);
        if (!sum.is(head[24..32])) return null;
        for (0..l.frames) |k| {
            var frame: [frame_head]u8 = undefined;
            try room.cache.read(f, l.at(k), &frame);
            const p = u32At(&frame, 0);
            if (p == 0 or !std.mem.eql(u8, frame[8..16], head[16..24])) break;
            sum.add(frame[0..8]);
            try room.cache.read(f, l.at(k) + frame_head, room.page[0..page]);
            sum.add(room.page[0..page]);
            if (!sum.is(frame[16..24])) break;
            l.held = k + 1;
            if (k < images_max) try newest.append(a, @as(u64, p) << 32 | k);
            const pages = u32At(&frame, 4);
            if (pages == 0) continue;
            l.committed = k + 1;
            l.pages = pages;
        }
        newest.shrinkRetainingCapacity(@min(newest.items.len, l.committed));
        // By their pages, and of the frames of one page the last: it is the one a reader gets.
        std.mem.sort(u64, newest.items, {}, std.sort.asc(u64));
        var n: usize = 0;
        for (newest.items, 0..) |x, i| {
            if (i + 1 < newest.items.len and newest.items[i + 1] >> 32 == x >> 32) continue;
            newest.items[n] = x;
            n += 1;
        }
        newest.shrinkRetainingCapacity(n);
        return l;
    }

    /// Writes again the checksum of each frame that held, from the one at byte `from` on: each goes over
    /// those before it.
    fn seal(l: *const Log, room: *Room, from: u64) Error!void {
        if (room.unsealed) return;
        const first = (from -| head_size) / (frame_head + l.page);
        if (first >= l.held) return;
        var sum: Sum = .{ .big = l.big };
        var before: [8]u8 = undefined;
        try room.cache.read(l.file, if (first == 0) 24 else l.at(first - 1) + 16, &before);
        sum.words = .{ u32At(&before, 0), u32At(&before, 4) };
        for (first..l.held) |k| {
            var frame: [frame_head]u8 = undefined;
            try room.cache.read(l.file, l.at(k), &frame);
            sum.add(frame[0..8]);
            try room.cache.read(l.file, l.at(k) + frame_head, room.page[0..l.page]);
            sum.add(room.page[0..l.page]);
            var now: [8]u8 = undefined;
            std.mem.writeInt(u32, now[0..4], sum.words[0], .big);
            std.mem.writeInt(u32, now[4..8], sum.words[1], .big);
            try room.cache.put(l.file, l.at(k) + 16, now.len, &now);
        }
    }

    /// The checksum of a log.
    const Sum = struct {
        words: [2]u32 = .{ 0, 0 },
        big: bool,

        fn add(s: *Sum, bytes: []const u8) void {
            if (s.big) s.addAs(bytes, .big) else s.addAs(bytes, .little);
        }

        fn addAs(s: *Sum, bytes: []const u8, comptime endian: std.builtin.Endian) void {
            var a, var b = s.words;
            var i: usize = 0;
            while (i + 8 <= bytes.len) : (i += 8) {
                a +%= std.mem.readInt(u32, bytes[i..][0..4], endian) +% b;
                b +%= std.mem.readInt(u32, bytes[i + 4 ..][0..4], endian) +% a;
            }
            s.words = .{ a, b };
        }

        fn is(s: *const Sum, stored: *const [8]u8) bool {
            return s.words[0] == u32At(stored, 0) and s.words[1] == u32At(stored, 4);
        }
    };
};

/// A rollback journal: the images that pages had before a change, behind a header or more of them.
pub const Journal = struct {
    const start_bytes = [8]u8{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 };
    /// The bytes of a header that say something.
    const head_size = 28;
    /// An image lies at a multiple of this in the file.
    const unit = 4;
    /// The bytes after the name at a journal's end: its length, its checksum and the start bytes.
    const name_tail = 16;

    file: *File,
    page: u32,
    sector: u32,
    /// The pages of the database before the change.
    pages: u32,
    /// The images that SQLite would put back: those before the first whose checksum is wrong. Behind the
    /// last of them, from `after` on, it reads nothing.
    held: u64 = 0,
    after: u64 = head_size,

    pub fn isStart(start: []const u8) bool {
        return std.mem.startsWith(u8, start, &start_bytes);
    }

    /// Whether a file starts as a journal that SQLite reads nothing of: one it is done with and kept, or one
    /// whose images it has not flushed yet, which gets its first 12 bytes after them.
    pub fn isBlank(start: []const u8) bool {
        if (start.len < head_size or !std.mem.allEqual(u8, start[0..12], 0)) return false;
        return std.mem.allEqual(u8, start[12..head_size], 0) or (isSector(u32At(start, 20)) and pageSize(u32At(start, 24)) != null);
    }

    fn isSector(size: u32) bool {
        return size >= 32 and size <= page_max and std.math.isPowerOfTwo(size);
    }

    /// Reads `f` as SQLite does after a crash; null when it puts nothing of it back. `images` gets each
    /// page with the place of its image.
    fn open(room: *Room, a: std.mem.Allocator, f: *File, images: *std.ArrayList(u64)) Error!?Journal {
        if (f.size < head_size) return null;
        var head: [head_size]u8 = undefined;
        try room.cache.read(f, 0, &head);
        const sector = u32At(&head, 20);
        if (!isStart(&head) or !isSector(sector)) return null;
        var j: Journal = .{ .file = f, .page = pageSize(u32At(&head, 24)) orelse return null, .sector = sector, .pages = u32At(&head, 16) };
        var walk: Walk = .{ .j = &j };
        while (try walk.next(room)) |step| switch (step) {
            .head => {},
            .image => |im| {
                if (im.page == 0 or im.page == lock_byte / j.page + 1) break;
                var stored: [4]u8 = undefined;
                try room.cache.read(f, im.at + j.page, &stored);
                if (try j.sumOf(room, im) != u32At(&stored, 0)) break;
                j.held += 1;
                j.after = im.at + j.page + stored.len;
                const place = std.math.cast(u32, im.at / unit) orelse std.math.maxInt(u32);
                if (j.held <= images_max) try images.append(a, @as(u64, im.page) << 32 | place);
            },
        };
        std.mem.sort(u64, images.items, {}, std.sort.asc(u64));
        return j;
    }

    /// Whether `images`, in the order of their pages, are those of a journal that SQLite wrote: no page
    /// twice, and none past the end that the database had.
    fn isSound(j: *const Journal, images: []const u64) bool {
        if (j.held > images_max or j.after / unit >= std.math.maxInt(u32)) return false;
        for (images, 0..) |x, i| {
            if (x >> 32 > j.pages or (i > 0 and images[i - 1] >> 32 == x >> 32)) return false;
        }
        return true;
    }

    const PageImage = struct { page: u32, at: u64, nonce: u32 };

    /// The headers and the images of a journal, one after the other.
    const Walk = struct {
        const Step = union(enum) { head: u64, image: PageImage };

        j: *const Journal,
        at: u64 = 0,
        left: u64 = 0,
        nonce: u32 = 0,

        fn next(w: *Walk, room: *Room) Error!?Step {
            const f = w.j.file;
            if (w.left == 0) {
                const start = std.mem.alignForward(u64, w.at, w.j.sector);
                if (start + w.j.sector > f.size) return null;
                var head: [head_size]u8 = undefined;
                try room.cache.read(f, start, &head);
                if (!isStart(&head)) return null;
                const n = u32At(&head, 8);
                // As many as the file has room for, when it was not flushed.
                w.left = if (n == std.math.maxInt(u32)) std.math.maxInt(u64) else n;
                w.nonce = u32At(&head, 12);
                w.at = start + w.j.sector;
                return .{ .head = start };
            }
            if (w.at + number_size + w.j.page + 4 > f.size) return null;
            var number: [number_size]u8 = undefined;
            try room.cache.read(f, w.at, &number);
            defer w.at += number_size + w.j.page + 4;
            w.left -= 1;
            return .{ .image = .{ .page = u32At(&number, 0), .at = w.at + number_size, .nonce = w.nonce } };
        }
    };

    /// The checksum of an image: of one byte in 200.
    fn sumOf(j: *const Journal, room: *Room, im: PageImage) Error!u32 {
        const bytes = room.page[0..j.page];
        try room.cache.read(j.file, im.at, bytes);
        var sum = im.nonce;
        var i = j.page - 200;
        while (i > 0) : (i -|= 200) sum +%= bytes[i];
        return sum;
    }

    /// Writes again the checksum of each image that SQLite would put back.
    fn seal(j: *const Journal, room: *Room) Error!void {
        var walk: Walk = .{ .j = j };
        var n: u64 = 0;
        while (n < j.held) switch (try walk.next(room) orelse return) {
            .head => {},
            .image => |im| {
                var now: [4]u8 = undefined;
                std.mem.writeInt(u32, &now, try j.sumOf(room, im), .big);
                try room.cache.put(j.file, im.at + j.page, now.len, &now);
                n += 1;
            },
        };
    }

    /// Where the name of the file that joins the changes of many databases starts, at the end of `f`; the
    /// file's end when there is none. By it SQLite knows whether the change was cut short.
    fn nameAt(room: *Room, f: *File) Error!u64 {
        if (f.size < head_size + name_tail) return f.size;
        var end: [name_tail]u8 = undefined;
        try room.cache.read(f, f.size - end.len, &end);
        const len = u32At(&end, 0);
        if (!isStart(end[8..]) or len == 0 or len > block_size or len + number_size > f.size - end.len - head_size) return f.size;
        var name: [block_size]u8 = undefined;
        const at = f.size - end.len - len;
        try room.cache.read(f, at, name[0..len]);
        // SQLite adds its bytes as its machine reads a character: with a sign or without.
        var plain: u32 = 0;
        var signed: u32 = 0;
        for (name[0..len]) |c| {
            plain +%= c;
            signed +%= @bitCast(@as(i32, @as(i8, @bitCast(c))));
        }
        const said = u32At(&end, 4);
        return if (said == plain or said == signed) at - number_size else f.size;
    }
};

/// What holds the images that stand for those of a database's file.
const Over = union(enum) {
    log: *const Log,
    journal: *const Journal,

    fn image(o: Over, place: u32) Image {
        return switch (o) {
            .log => |l| .{ .file = l.file, .at = l.at(place) + Log.frame_head },
            .journal => |j| .{ .file = j.file, .at = @as(u64, place) * Journal.unit },
        };
    }

    fn pages(o: Over) u32 {
        return switch (o) {
            .log => |l| l.pages,
            .journal => |j| j.pages,
        };
    }
};

/// One state of a database: which image of each page a reader gets, and which of them are free.
const View = struct {
    page: u32,
    usable: u32 = 0,
    /// The images that stand for the file's, in the order of the pages: the page in the high half, and
    /// the place of its image in `over` in the low one.
    images: []const u64 = &.{},
    over: ?Over = null,
    database: ?*File,
    /// The pages the database's own file holds.
    own: u32,
    /// The pages a reader sees, and the last of them that has an image.
    count: u32,
    top: u32 = 0,
    /// The state that a reader gets, when this is that of the file alone: this one is written only on the
    /// pages that the other hides.
    live: ?*const View = null,
    /// It keeps page maps.
    maps: bool = false,
    free: std.DynamicBitSetUnmanaged = .{},
    /// The free pages that hold the numbers of others.
    trunks: std.DynamicBitSetUnmanaged = .{},
    /// The pages that a row goes on in.
    seen: std.DynamicBitSetUnmanaged = .{},
    /// The bytes of the page held that something uses, of those SQLite uses in this state.
    taken: std.DynamicBitSetUnmanaged = .{},

    fn image(v: *const View, p: u32) ?Image {
        if (p == 0 or p > v.count) return null;
        if (v.over) |o| if (v.placeOf(p)) |place| return o.image(place);
        if (p > v.own) return null;
        return .{ .file = v.database orelse return null, .at = @as(u64, p - 1) * v.page };
    }

    /// The place of the image that stands for page `p` of the file.
    fn placeOf(v: *const View, p: u32) ?u32 {
        const i = std.sort.lowerBound(u64, v.images, @as(u64, p) << 32, struct {
            fn order(want: u64, x: u64) std.math.Order {
                return std.math.order(want, x);
            }
        }.order);
        if (i == v.images.len or v.images[i] >> 32 != p) return null;
        return @truncate(v.images[i]);
    }

    fn isFree(v: *const View, p: u32) bool {
        return p <= v.top and v.free.isSet(p);
    }

    /// Whether someone who reads the file without its log or its journal gets another image of page `p`, or one of
    /// another state.
    fn hides(v: *const View, p: u32) bool {
        return p > v.count or v.placeOf(p) != null or v.isFree(p);
    }

    /// Whether page `p` is gone over, and written, in this state.
    fn owns(v: *const View, p: u32) bool {
        return if (v.live) |l| l.hides(p) else true;
    }

    /// Whether page `p` maps others, or is the one SQLite locks: neither holds a row.
    fn isMap(v: *const View, p: u32) bool {
        const lock = lock_byte / v.page + 1;
        if (p == lock) return true;
        if (!v.maps or p < 2) return false;
        const each = v.usable / 5 + 1;
        const first = (p - 2) / each * each + 2;
        return p == first + @intFromBool(first == lock);
    }
};

/// The bytes of a page's own part of a row, and where the rest is.
const Cell = struct {
    at: u32,
    size: u32,
    local: u32,
    next: u32,
};

/// A page of a tree, whose cells lie in it apart from one another.
const Tree = struct {
    bytes: []const u8,
    kind: u8,
    head: usize,
    numbers: usize,
    cells: usize,

    /// The page of `bytes`, which are those SQLite uses; null when it is none. `taken` gets the bytes
    /// that its header, its list of cells and its cells take.
    fn parse(bytes: []const u8, first: bool, taken: *std.DynamicBitSetUnmanaged) ?Tree {
        const head: usize = if (first) header_size else 0;
        const kind = bytes[head];
        if (!isKind(kind)) return null;
        const t: Tree = .{
            .bytes = bytes,
            .kind = kind,
            .head = head,
            .numbers = head + @as(usize, if (kind == 2 or kind == 5) 12 else 8),
            .cells = u16At(bytes, head + 3),
        };
        const after = t.numbers + 2 * t.cells;
        if (after > bytes.len) return null;
        taken.unsetAll();
        taken.setRangeValue(.{ .start = 0, .end = after }, true);
        var total = after;
        for (0..t.cells) |i| {
            const c = t.cell(i) orelse return null;
            total += c.to - c.from;
            if (total > bytes.len) return null;
            taken.setRangeValue(.{ .start = c.from, .end = c.to }, true);
        }
        // Cells over one another would have a text read again and again.
        return if (taken.count() == total) t else null;
    }

    fn isKind(kind: u8) bool {
        return kind == 2 or kind == 5 or kind == 10 or kind == 13;
    }

    fn cell(t: *const Tree, i: usize) ?struct { from: usize, to: usize, row: Cell } {
        const len = t.bytes.len;
        const from: usize = u16At(t.bytes, t.numbers + 2 * i);
        // SQLite gives a cell four bytes at least.
        if (from < t.numbers + 2 * t.cells or from + 4 > len) return null;
        var at = from;
        if (t.kind == 2 or t.kind == 5) at += number_size;
        if (t.kind == 5) {
            const number = varint(t.bytes, at) orelse return null;
            return .{ .from = from, .to = @max(number.end, from + 4), .row = .{ .at = 0, .size = 0, .local = 0, .next = 0 } };
        }
        const size = varint(t.bytes, at) orelse return null;
        at = size.end;
        if (t.kind == 13) at = (varint(t.bytes, at) orelse return null).end;
        if (size.value > std.math.maxInt(i32)) return null;
        const local = localLen(size.value, len, t.kind == 13);
        const over = local < size.value;
        const to = @max(at + local + @as(usize, if (over) number_size else 0), from + 4);
        if (to > len) return null;
        return .{ .from = from, .to = to, .row = .{
            .at = @intCast(at),
            .size = @intCast(size.value),
            .local = @intCast(local),
            .next = if (over) u32At(t.bytes, at + local) else 0,
        } };
    }

    /// How many bytes of a row of `size` a page keeps, of which SQLite uses `usable`.
    fn localLen(size: u64, usable: usize, leaf_of_table: bool) usize {
        const least = (usable - 12) * 32 / 255 - 23;
        const most = if (leaf_of_table) usable - 35 else (usable - 12) * 64 / 255 - 23;
        if (size <= most) return @intCast(size);
        const local = least + @as(usize, @intCast((size - least) % (usable - number_size)));
        return if (local <= most) local else least;
    }
};

/// A row as it is read, from its own page on over the pages it goes on in.
const Row = struct {
    s: *Scrub,
    view: *View,
    /// The part it is at: where it lies, how many of its bytes are left, and the bytes themselves
    /// on the row's own page, which is held.
    file: *File,
    at: u64,
    write: bool,
    here: usize,
    held: ?[]const u8,
    /// The bytes on the pages after this part, the number of the next, and where the last one read
    /// starts.
    left: usize,
    next: u32,
    look: bool = false,
    pages: usize = 0,
    page_at: u64 = 0,

    const Part = struct { file: *File, at: u64, write: bool, len: usize, held: ?[]const u8 };

    /// The next bytes of the row that lie together, `most` of them at most; null when it ends, or
    /// its next page is none that a row can go on in.
    fn take(r: *Row, most: usize) Error!?Part {
        if (r.here == 0 and (r.left == 0 or !try r.onward())) return null;
        const n = @min(most, r.here);
        const part: Part = .{ .file = r.file, .at = r.at, .write = r.write, .len = n, .held = if (r.held) |h| h[0..n] else null };
        r.at += n;
        r.here -= n;
        if (r.held) |h| r.held = h[n..];
        return part;
    }

    fn onward(r: *Row) Error!bool {
        const v = r.view;
        const p = r.next;
        if (p < 2 or p > v.top or v.isMap(p) or v.free.isSet(p) or v.seen.isSet(p)) return false;
        const im = v.image(p) orelse return false;
        var number: [number_size]u8 = undefined;
        try r.s.room.cache.read(im.file, im.at, &number);
        // The number of another page: one of a tree starts with a greater byte.
        if (u32At(&number, 0) >= pages_max) return false;
        if (r.look) {
            const clen = @min(v.usable, number_size + 512);
            var cbuf: [number_size + 512]u8 = undefined;
            try r.s.room.cache.read(im.file, im.at, cbuf[0..clen]);
            names.refuseOver(cbuf[0..clen], number_size, r.s.tokens) catch {
                r.s.plain = true;
                return false;
            };
        }
        v.seen.set(p);
        r.write = v.owns(p);
        if (r.write) r.s.use(im);
        r.pages += 1;
        r.page_at = im.at;
        r.file = im.file;
        r.at = im.at + number_size;
        r.held = null;
        r.here = @min(r.left, v.usable - number_size);
        r.left -= r.here;
        r.next = u32At(&number, 0);
        return true;
    }

    /// Fills `out` with the next bytes; false when the row ends before.
    fn copy(r: *Row, out: []u8) Error!bool {
        var n: usize = 0;
        while (n < out.len) {
            const part = try r.take(out.len - n) orelse return false;
            if (part.held) |h| @memcpy(out[n..][0..part.len], h) else try r.s.room.cache.read(part.file, part.at, out[n..][0..part.len]);
            n += part.len;
        }
        return true;
    }
};

/// Scrubs the files of `group` as one database, or says that they are the plain rule's: they are when
/// one of them is not `dense`, longer than what it holds lets it be.
pub fn scrub(gpa: std.mem.Allocator, room: *Room, tokens: []const []const u8, group: Group, dense: bool) Error!Outcome {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: Scrub = .{ .a = arena.allocator(), .room = room, .tokens = tokens, .group = group };
    room.cache.drop();
    if (try s.run(dense)) return .read;
    return .{ .plain = .{ .log = s.log, .journal = s.journal } };
}

const Scrub = struct {
    a: std.mem.Allocator,
    room: *Room,
    tokens: []const []const u8,
    group: Group,
    log: ?Log = null,
    journal: ?Journal = null,
    page: u32 = 0,
    /// A secret was found, and one of them was a private key.
    found: bool = false,
    key: bool = false,
    /// A secret was found in non-text SQLite metadata/columns: fall back to the plain rule.
    plain: bool = false,

    /// Whether a pass reads what may hold a secret, or empties what nothing uses.
    const Pass = enum {
        look,
        empty,

        fn looks(p: Pass) bool {
            return switch (p) {
                .look => true,
                .empty => false,
            };
        }
    };

    /// Whether the group is a database; nothing is written before that is known.
    fn run(s: *Scrub, dense: bool) Error!bool {
        var newest: std.ArrayList(u64) = .empty;
        var older: std.ArrayList(u64) = .empty;
        if (s.group.log) |f| s.log = try Log.open(s.room, s.a, f, &newest);
        if (s.group.journal) |f| s.journal = try Journal.open(s.room, s.a, f, &older);
        if (!dense) return false;
        var over: ?Over = null;
        if (s.log) |*l| if (l.committed > 0) {
            if (l.committed > images_max) return false;
            over = .{ .log = l };
            s.page = l.page;
        };
        if (s.journal) |*j| if (j.held > 0) {
            // No database has both.
            if (over != null or !j.isSound(older.items)) return false;
            over = .{ .journal = j };
            // A change of the size of the pages is in the file already, and not in the journal.
            s.page = j.page;
        };
        if (s.group.database) |db| {
            const size = try s.ownPageSize(db);
            if (s.page == 0) s.page = size orelse return false;
            if (s.log) |*l| if (l.page != s.page) return false;
        }
        if (s.page == 0) return false;
        const own = if (s.group.database) |db| std.math.cast(u32, db.size / s.page) orelse return false else 0;
        for ([_]?*File{ s.group.database, s.group.log, s.group.journal }) |file| if (file) |f| {
            try f.used.resize(s.a, @intCast(f.count * block_size / s.page + 1), false);
        };
        // With a log, a reader gets as many pages as its last commit says, and with a journal, as many as
        // there were.
        const images = if (over) |o| switch (o) {
            .log => newest.items,
            .journal => older.items,
        } else &.{};
        var live = (try s.view(over, images, own)) orelse return false;
        // The file as someone finds it who removes the log or the journal.
        var apart: ?View = if (over != null) try s.view(null, &.{}, own) else null;
        if (apart) |*v| v.live = &live;
        const alone: ?*const View = if (over == null) &live else if (apart) |*v| v else null;

        // SQLite always puts a journal's pages back, but for one that names the journal of a change to many
        // databases: that change holds when the other journal is gone. What only half a change reads is
        // a part of nothing.
        const half = if (over) |o| switch (o) {
            .log => false,
            .journal => |j| try Journal.nameAt(s.room, j.file) == j.file.size,
        } else false;

        if (s.group.journal) |f| {
            if (!try s.journalTrailerAndHeadersOk(f)) return false;
        }
        if (s.log) |*l| {
            if (!try s.logHeadersOk(l)) {
                s.log = null;
                return false;
            }
        }
        var shares = false;
        if (apart) |*v| {
            try s.values(v, .look);
            if (s.plain) {
                try s.room.cache.flush();
                return false;
            }
            shares = !half and s.isLeft(v);
            if (shares) try s.shared(v, .look);
            if (s.plain) {
                try s.room.cache.flush();
                return false;
            }
        }
        if (half) if (s.group.database) |db| db.used.unsetAll();
        try s.values(&live, .look);
        if (s.plain) {
            try s.room.cache.flush();
            return false;
        }
        try s.rest(&live, alone, .look);
        if (s.plain) {
            try s.room.cache.flush();
            return false;
        }
        // A piece of a key, with neither its header nor its end line, looks like nothing.
        if (s.key) {
            if (apart) |*v| if (!half) {
                try s.values(v, .empty);
                if (shares) try s.shared(v, .empty);
            };
            try s.values(&live, .empty);
        }
        if (s.found) try s.rest(&live, alone, .empty);
        if (s.log) |*l| if (l.file.changed) |from| try l.seal(s.room, from);
        if (s.journal) |*j| if (j.file.changed != null) try j.seal(s.room);
        try s.room.cache.flush();
        return true;
    }

    fn ownPageSize(s: *Scrub, db: *File) Error!?u32 {
        if (db.size < header_size) return null;
        var head: [header_size]u8 = undefined;
        try s.room.cache.read(db, 0, &head);
        if (!std.mem.startsWith(u8, &head, magic)) return null;
        return headPageSize(&head);
    }

    fn headPageSize(head: []const u8) ?u32 {
        const size = u16At(head, 16);
        return pageSize(if (size == 1) page_max else size);
    }

    /// The database that a reader sees whose file holds `own` pages, and `over` the `images` of some; null when its first page does not say what SQLite writes there.
    fn view(s: *Scrub, over: ?Over, images: []const u64, own: u32) Error!?View {
        var v: View = .{ .page = s.page, .images = images, .over = over, .database = s.group.database, .own = own, .count = if (over) |o| o.pages() else own };
        const first = v.image(1) orelse return null;
        var head: [header_size]u8 = undefined;
        try s.room.cache.read(first.file, first.at, &head);
        if (!std.mem.startsWith(u8, &head, magic) or headPageSize(&head) != s.page) return null;
        v.usable = s.page - head[20];
        if (v.usable < usable_min or !std.mem.eql(u8, head[21..24], &.{ 64, 32, 32 })) return null;
        // The number of pages holds when the last to write it knew of it: a database may be shorter
        // than its file.
        const said = u32At(&head, 28);
        if (over == null and said > 0 and said < own and std.mem.eql(u8, head[24..28], head[92..96])) v.count = said;
        if (v.count >= pages_max) return null;
        v.maps = u32At(&head, 52) != 0;
        v.top = @min(v.count, own);
        for (images) |x| if (x >> 32 <= v.count) {
            v.top = @max(v.top, @as(u32, @intCast(x >> 32)));
        };
        // Every page past the file's end is in the log or the journal. A number that a guest wrote costs it nothing.
        if (v.top > 4 * (@as(u64, own) + images.len) + 1024) return null;
        v.free = try .initEmpty(s.a, v.top + 1);
        v.trunks = try .initEmpty(s.a, v.top + 1);
        v.seen = try .initEmpty(s.a, v.top + 1);
        v.taken = try .initEmpty(s.a, v.usable);
        try s.markFree(&v, u32At(&head, 32));
        return v;
    }

    /// Marks the free pages of `v`, from the first that holds the numbers of others. Each turn marks
    /// one more, so a loop of them ends.
    fn markFree(s: *Scrub, v: *View, first: u32) Error!void {
        var p = first;
        while (p > 1 and p <= v.top and !v.free.isSet(p)) {
            v.free.set(p);
            const im = v.image(p) orelse return;
            const bytes = s.room.page[0..v.usable];
            try s.room.cache.read(im.file, im.at, bytes);
            const n = u32At(bytes, 4);
            if (n > v.usable / number_size - 2) return;
            v.trunks.set(p);
            for (0..n) |i| {
                const q = u32At(bytes, 8 + number_size * i);
                if (q > 1 and q <= v.top) v.free.set(q);
            }
            p = u32At(bytes, 0);
        }
    }

    /// How many bytes free page `p` of `v` starts with that are numbers of others.
    fn numbersLen(s: *Scrub, v: *const View, p: u32) Error!u32 {
        if (p > v.top or !v.trunks.isSet(p)) return 0;
        const im = v.image(p) orelse return 0;
        var n: [4]u8 = undefined;
        try s.room.cache.read(im.file, im.at + 4, &n);
        return 8 + number_size * @min(u32At(&n, 0), v.usable / number_size - 2);
    }

    fn use(s: *Scrub, im: Image) void {
        im.file.used.set(@intCast(im.at / s.page));
    }

    fn isUsed(s: *const Scrub, im: Image) bool {
        return im.file.used.isSet(@intCast(im.at / s.page));
    }

    /// Checks a rollback journal's master-journal trailer (`name .. f.size`) and every held
    /// journal header for embedded tokens or PEM private keys; returns false to fall back to `.plain`.
    fn journalTrailerAndHeadersOk(s: *Scrub, f: *File) Error!bool {
        const file_end = f.count * block_size;
        const name = try Journal.nameAt(s.room, f);
        if (name < f.size) {
            const from: u64 = if (s.journal) |*j| j.after else 0;
            const scan_from = if (name > from) @max(from, name -| pem.look) else name -| pem.look;
            const scan_to = @min(file_end, f.size + pem.look);
            const len: usize = @intCast(scan_to - scan_from);
            if (len > s.room.page.len) return false;
            const buf = s.room.page[0..len];
            try s.room.cache.read(f, scan_from, buf);
            const name_off: usize = @intCast(name - scan_from);
            const starts: usize = @intCast(f.size - scan_from);
            const trailer_len = starts - name_off;
            var saved: [block_size + 20]u8 = undefined;
            if (trailer_len > saved.len) return false;
            if (names.holdsKey(buf[name_off..starts], s.tokens)) return false;
            names.refuseOver(buf[name_off..len], trailer_len, s.tokens) catch return false;
            @memcpy(saved[0..trailer_len], buf[name_off..starts]);
            _ = files.scrubWindow(buf, 0, len, s.tokens, &.{});
            if (!std.mem.eql(u8, saved[0..trailer_len], buf[name_off..starts])) return false;
        }
        if (s.journal) |*j| {
            var hbuf: [Journal.head_size + 512]u8 = undefined;
            const h0_len: usize = @intCast(@min(file_end, hbuf.len));
            try s.room.cache.read(f, 0, hbuf[0..h0_len]);
            names.refuseOver(hbuf[0..h0_len], @min(h0_len, Journal.head_size), s.tokens) catch return false;
            var walk: Journal.Walk = .{ .j = j };
            var n: u64 = 0;
            while (n < j.held) switch (try walk.next(s.room) orelse break) {
                .head => |at| {
                    const hlen: usize = @intCast(@min(file_end - at, hbuf.len));
                    try s.room.cache.read(f, at, hbuf[0..hlen]);
                    names.refuseOver(hbuf[0..hlen], @min(hlen, Journal.head_size), s.tokens) catch return false;
                },
                .image => {
                    n += 1;
                },
            };
        }
        return true;
    }

    /// Checks the 32-byte WAL header and every held frame's 24-byte `frame_head` for tokens,
    /// PEM private keys, or forged out-of-range page numbers; returns false to fall back to `.plain`.
    fn logHeadersOk(s: *Scrub, l: *const Log) Error!bool {
        const f = l.file;
        const file_end = f.count * block_size;
        var buf: [Log.head_size + 512]u8 = undefined;
        const hlen: usize = @intCast(@min(file_end, buf.len));
        try s.room.cache.read(f, 0, buf[0..hlen]);
        names.refuseOver(buf[0..hlen], @min(hlen, Log.head_size), s.tokens) catch return false;
        for (0..@intCast(l.held)) |k| {
            const at = l.at(k);
            const flen: usize = @intCast(@min(file_end - at, Log.frame_head + 512));
            try s.room.cache.read(f, at, buf[0..flen]);
            if (flen >= 4 and u32At(buf[0..4], 0) >= pages_max) return false;
            names.refuseOver(buf[0..flen], @min(flen, Log.frame_head), s.tokens) catch return false;
        }
        return true;
    }

    /// Goes over every row that `v` holds, and the free space of its pages.
    fn values(s: *Scrub, v: *View, pass: Pass) Error!void {
        v.seen.unsetAll();
        for (1..@as(usize, v.top) + 1) |n| {
            if (s.plain) return;
            const p: u32 = @intCast(n);
            if (v.owns(p)) try s.leaf(v, p, pass);
        }
    }

    /// Whether `v` has a page of its own that is not free and that nothing led to.
    fn isLeft(s: *const Scrub, v: *const View) bool {
        for (1..@as(usize, v.top) + 1) |n| {
            const p: u32 = @intCast(n);
            if (!v.owns(p) or v.isMap(p) or v.free.isSet(p)) continue;
            if (!s.isUsed(v.image(p) orelse continue)) return true;
        }
        return false;
    }

    /// Goes over the rows of `v` on the pages that are in both states: SQLite writes only the pages that
    /// differ of a long row, so one may go on in pages of `v` alone. `values` went over those before.
    fn shared(s: *Scrub, v: *View, pass: Pass) Error!void {
        for (1..@as(usize, v.top) + 1) |n| {
            if (s.plain) return;
            const p: u32 = @intCast(n);
            if (!v.owns(p)) try s.leaf(v, p, pass);
        }
    }

    /// Goes over the rows of page `p`, and over its free space when it is a page of `v` alone.
    fn leaf(s: *Scrub, v: *View, p: u32, pass: Pass) Error!void {
        if (s.plain or v.isMap(p) or v.free.isSet(p) or v.seen.isSet(p)) return;
        const im = v.image(p) orelse return;
        var kind: [1]u8 = undefined;
        try s.room.cache.read(im.file, im.at + @as(u64, if (p == 1) header_size else 0), &kind);
        if (!Tree.isKind(kind[0])) return;
        const bytes = s.room.page[0..v.usable];
        try s.room.cache.read(im.file, im.at, bytes);
        const tree = Tree.parse(bytes, p == 1, &v.taken) orelse return;
        const owned = v.owns(p);
        if (owned) s.use(im);
        if (pass.looks()) {
            const header_end = tree.numbers + 2 * tree.cells;
            names.refuseOver(bytes, header_end, s.tokens) catch {
                s.plain = true;
                return;
            };
            if (tree.kind == 5) {
                names.refuseOver(bytes, bytes.len, s.tokens) catch {
                    s.plain = true;
                    return;
                };
            }
        }
        for (0..tree.cells) |i| {
            if (s.plain) return;
            const c = tree.cell(i) orelse continue;
            if (c.row.size > 0 and (owned or c.row.local < c.row.size)) try s.row(v, im, &c.row, owned, pass);
            if (s.plain) return;
            if (pass.looks() and c.row.size > 0 and c.row.at > c.from) {
                var cbuf: [512]u8 = undefined;
                const clen = @min(cbuf.len, c.to - c.from);
                try s.room.cache.read(im.file, im.at + c.from, cbuf[0..clen]);
                names.refuseOver(cbuf[0..clen], @min(clen, c.row.at - c.from), s.tokens) catch {
                    s.plain = true;
                    return;
                };
            }
        }
        if (owned and !s.plain) {
            try s.gaps(v, im, &tree, pass);
            if (pass.looks() and !s.plain) {
                try s.extension(v, im, pass);
                try s.checkLeafPage(v, im, &tree);
            }
        }
    }

    const flag_nontext: u8 = 1;
    const flag_col_end: u8 = 2;

    const SpanChecker = struct {
        s: *Scrub,
        len: usize = 0,
        scanned: usize = 0,

        fn flush(ck: *@This(), all: bool) void {
            if (ck.len == 0 or ck.s.plain) {
                if (all) {
                    ck.len = 0;
                    ck.scanned = 0;
                }
                return;
            }
            const win = ck.s.room.text.bytes[0..ck.len];
            const flags = ck.s.room.row_flags[0..ck.len];
            const done = if (all) ck.len else ck.len -| Text.look;
            if (done > ck.scanned) {
                const first = files.scanFirst(win, ck.scanned, done, ck.s.tokens);
                if (first.tok) |tok_at| {
                    for (ck.s.tokens) |t| {
                        var pos = tok_at;
                        while (std.mem.indexOfPos(u8, win, pos, t)) |i| : (pos = i + 1) {
                            if (i >= done) break;
                            if (flags[i] & flag_nontext != 0) {
                                if (token_forms.tokenLongEnd(win, i, t, false) != null) {
                                    ck.s.plain = true;
                                    return;
                                }
                            } else if (token_forms.tokenLongEnd(win, i, t, true)) |end| {
                                const crosses = for (i..end) |k| {
                                    if (flags[k] & flag_nontext != 0) break true;
                                    if (k + 1 < end and flags[k] & flag_col_end != 0) break true;
                                } else false;
                                if (crosses) {
                                    ck.s.plain = true;
                                    return;
                                }
                            }
                        }
                    }
                }
                if (first.pem) |pem_at| {
                    var pos = pem_at;
                    while (std.mem.indexOfPos(u8, win, pos, "-----")) |i| : (pos = i + 1) {
                        if (i >= done) break;
                        if (flags[i] & flag_nontext != 0) {
                            if (pem.keyAt(win, i) or pem.endAt(win, i)) {
                                ck.s.plain = true;
                                return;
                            }
                        } else if (pem.markerSpanEnd(win, i)) |end| {
                            const crosses = for (i..end) |k| {
                                if (flags[k] & flag_nontext != 0) break true;
                                if (k + 1 < end and flags[k] & flag_col_end != 0) break true;
                            } else false;
                            if (crosses) {
                                ck.s.plain = true;
                                return;
                            }
                        }
                    }
                    if (pem.erase(win, pem_at, done, &.{}).changed) {
                        ck.s.plain = true;
                        return;
                    }
                }
            }
            if (all) {
                ck.len = 0;
                ck.scanned = 0;
                return;
            }
            const from = done -| Text.look;
            std.mem.copyForwards(u8, ck.s.room.text.bytes[0 .. ck.len - from], win[from..ck.len]);
            std.mem.copyForwards(u8, ck.s.room.row_flags[0 .. ck.len - from], flags[from..ck.len]);
            ck.len -= from;
            ck.scanned = done - from;
        }

        fn reserve(ck: *@This(), need: usize) void {
            if (ck.len + need > Text.cap) ck.flush(false);
            if (ck.len + need > Text.cap) ck.flush(true);
        }
    };

    /// Re-reads the post-scrub `0..s.page` of an owned B-tree page and checks every metadata run
    /// (page header, cell headers, overflow pointers, 4-byte freeblock headers) and every cell /
    /// gap / `v.usable` boundary for surviving tokens or PEM private keys.
    fn checkLeafPage(s: *Scrub, v: *const View, im: Image, tree: *const Tree) Error!void {
        if (s.plain) return;
        defer s.room.text.clear();
        const buf = s.room.text.bytes[0..s.page];
        const flags = s.room.row_flags[0..s.page];
        try s.room.cache.read(im.file, im.at, buf);
        @memset(flags, 0);
        const header_end = tree.numbers + 2 * tree.cells;
        @memset(flags[0..header_end], flag_nontext);
        if (header_end > 0) flags[header_end - 1] |= flag_col_end;
        for (0..tree.cells) |i| {
            const c = tree.cell(i) orelse continue;
            if (c.from > 0) flags[c.from - 1] |= flag_col_end;
            if (c.row.size == 0) {
                @memset(flags[c.from..c.to], flag_nontext);
            } else {
                @memset(flags[c.from..c.row.at], flag_nontext);
                if (c.row.at > 0) flags[c.row.at - 1] |= flag_col_end;
                const over_from = c.row.at + c.row.local;
                if (over_from < c.to) {
                    if (over_from > 0) flags[over_from - 1] |= flag_col_end;
                    @memset(flags[over_from..c.to], flag_nontext);
                }
            }
            if (c.to > 0) flags[c.to - 1] |= flag_col_end;
        }
        const len = tree.bytes.len;
        const will_zero = s.found and s.key;
        var freed: usize = u16At(tree.bytes, tree.head + 1);
        var at: usize = 0;
        while (nextBit(&v.taken, at, false)) |start| {
            const to = nextBit(&v.taken, start, true) orelse len;
            var from = start;
            while (freed != 0 and freed < to) {
                const next: usize = if (freed + 4 <= len) u16At(tree.bytes, freed) else 0;
                if (freed >= from) {
                    if (will_zero and freed > from) @memset(buf[from..freed], 0);
                    if (freed > from) flags[freed - 1] |= flag_col_end;
                    const fb_end = @min(to, freed + 4);
                    @memset(flags[freed..fb_end], flag_nontext);
                    if (fb_end > 0) flags[fb_end - 1] |= flag_col_end;
                    from = fb_end;
                }
                freed = if (next > freed) next else 0;
            }
            if (will_zero and to > from) @memset(buf[from..to], 0);
            if (to > from) flags[to - 1] |= flag_col_end;
            at = to;
        }
        if (v.usable > 0 and v.usable < s.page) flags[v.usable - 1] |= flag_col_end;
        var ck: SpanChecker = .{ .s = s, .len = s.page };
        ck.flush(true);
    }

    /// Goes over the values of the row of `cell`, on the page held, whose image is `own` and which is
    /// written when `owned`.
    fn row(s: *Scrub, v: *View, own: Image, cell: *const Cell, owned: bool, pass: Pass) Error!void {
        var r: Row = .{
            .s = s,
            .view = v,
            .file = own.file,
            .at = own.at + cell.at,
            .write = owned,
            .here = cell.local,
            .held = s.room.page[cell.at..][0..cell.local],
            .left = cell.size - cell.local,
            .next = cell.next,
            .look = pass.looks(),
        };
        const head = try s.header(&r, cell.size) orelse {
            if (s.plain) return;
            // SQLite cannot read this row: its part on this page is one text, and each further page
            // is one by itself, as a page that nothing leads to.
            try s.leaveOut(v, cell.next, r.pages);
            if (owned and pass.looks()) try s.piece(own.file, own.at + cell.at, cell.local);
            return;
        };
        var at = head.columns;
        var end: u64 = head.len;
        var stopped = false;
        while (at < head.len) {
            const t = varint(s.room.head[0..head.len], at) orelse {
                stopped = true;
                break;
            };
            at = t.end;
            const n = columnLen(t.value);
            if (!try s.column(&r, n, t.value >= 12 and pass.looks())) {
                stopped = true;
                break;
            }
            end += n;
        }
        // What the row holds past its last value.
        if (!stopped and !try s.column(&r, cell.size - end, pass.looks())) stopped = true;
        if (s.plain) return;
        if (pass.looks()) {
            try s.checkRow(v, own, cell, owned, head.len, head.columns, r.pages);
            if (s.plain) return;
        }
        // What the last page of a long row held before.
        if (!stopped and r.pages > 0 and r.write) {
            try s.loose(v, r.file, r.at, r.page_at + v.usable - r.at, pass);
            if (pass.looks() and !s.plain and !(s.found and s.key) and r.at > r.page_at + number_size and r.at < r.page_at + v.usable) {
                const boundary: usize = @intCast(r.at - r.page_at);
                const before = @min(boundary, @max(token_forms.prefix_max, pem.marker_max));
                const after = @min(@as(usize, v.usable) - boundary, token_forms.token_span_max);
                var seam: [@max(token_forms.prefix_max, pem.marker_max) + token_forms.token_span_max]u8 = undefined;
                try s.room.cache.read(r.file, r.at - before, seam[0 .. before + after]);
                names.refuseCross(seam[0 .. before + after], 0, before, s.tokens) catch {
                    s.plain = true;
                    return;
                };
            }
        }
    }

    /// Re-reads the post-scrub record header and columns of `cell` (walking the exact `r_pages`
    /// overflow pages already verified by `s.row`) and checks for tokens or PEM private keys in
    /// non-text columns/headers or straddling column boundaries. Sets `s.plain = true` if found.
    fn checkRow(s: *Scrub, v: *const View, own: Image, cell: *const Cell, owned: bool, head_len: usize, head_cols: usize, r_pages: usize) Error!void {
        const Reader = struct {
            s: *Scrub,
            v: *const View,
            file: *File,
            at: u64,
            write: bool,
            here: usize,
            left: usize,
            next: u32,
            pages_left: usize,

            fn readInto(rr: *@This(), out: []u8, any_unwritten: *bool) Error!bool {
                var got: usize = 0;
                while (got < out.len) {
                    if (rr.here == 0) {
                        if (rr.left == 0 or rr.pages_left == 0) return false;
                        const p = rr.next;
                        const im = rr.v.image(p) orelse return false;
                        var num: [number_size]u8 = undefined;
                        try rr.s.room.cache.read(im.file, im.at, &num);
                        rr.pages_left -= 1;
                        rr.file = im.file;
                        rr.at = im.at + number_size;
                        rr.write = rr.v.owns(p);
                        rr.here = @min(rr.left, rr.v.usable - number_size);
                        rr.left -= rr.here;
                        rr.next = u32At(&num, 0);
                    }
                    const take = @min(out.len - got, rr.here);
                    try rr.s.room.cache.read(rr.file, rr.at, out[got..][0..take]);
                    if (!rr.write) any_unwritten.* = true;
                    rr.at += take;
                    rr.here -= take;
                    got += take;
                }
                return true;
            }

            fn skip(rr: *@This(), count: u64) Error!bool {
                var rem = count;
                while (rem > 0) {
                    if (rr.here == 0) {
                        if (rr.left == 0 or rr.pages_left == 0) return false;
                        const p = rr.next;
                        const im = rr.v.image(p) orelse return false;
                        var num: [number_size]u8 = undefined;
                        try rr.s.room.cache.read(im.file, im.at, &num);
                        rr.pages_left -= 1;
                        rr.file = im.file;
                        rr.at = im.at + number_size;
                        rr.write = rr.v.owns(p);
                        rr.here = @min(rr.left, rr.v.usable - number_size);
                        rr.left -= rr.here;
                        rr.next = u32At(&num, 0);
                    }
                    const take: usize = @intCast(@min(rem, rr.here));
                    rr.at += take;
                    rr.here -= take;
                    rem -= take;
                }
                return true;
            }

            fn feedText(rr: *@This(), ck: *SpanChecker, n: u64) Error!bool {
                const sc = rr.s;
                if (n <= 2 * Text.look) {
                    const len: usize = @intCast(n);
                    ck.reserve(len);
                    if (sc.plain) return true;
                    const col_start = ck.len;
                    var unwritten = false;
                    if (!try rr.readInto(sc.room.text.bytes[col_start..][0..len], &unwritten)) return false;
                    if (unwritten) _ = files.scrubWindow(sc.room.text.bytes[col_start..][0..len], 0, len, sc.tokens, &.{});
                    @memset(sc.room.row_flags[col_start..][0..len], 0);
                    sc.room.row_flags[col_start + len - 1] = flag_col_end;
                    ck.len += len;
                    return true;
                }
                // Only the first and last `Text.look` bytes of a huge text column can interact
                // with neighbouring columns or non-text spans.
                ck.reserve(Text.look);
                if (sc.plain) return true;
                const lead_start = ck.len;
                var unwritten = false;
                if (!try rr.readInto(sc.room.text.bytes[lead_start..][0..Text.look], &unwritten)) return false;
                if (unwritten) _ = files.scrubWindow(sc.room.text.bytes[lead_start..][0..Text.look], 0, Text.look, sc.tokens, &.{});
                @memset(sc.room.row_flags[lead_start..][0..Text.look], 0);
                ck.len += Text.look;
                ck.flush(true);
                if (sc.plain) return true;
                if (!try rr.skip(n - 2 * Text.look)) return false;
                var tail_unwritten = false;
                if (!try rr.readInto(sc.room.text.bytes[0..Text.look], &tail_unwritten)) return false;
                if (tail_unwritten) _ = files.scrubWindow(sc.room.text.bytes[0..Text.look], 0, Text.look, sc.tokens, &.{});
                @memset(sc.room.row_flags[0..Text.look], 0);
                sc.room.row_flags[Text.look - 1] = flag_col_end;
                ck.len = Text.look;
                return true;
            }
        };

        var rr: Reader = .{
            .s = s,
            .v = v,
            .file = own.file,
            .at = own.at + cell.at,
            .write = owned,
            .here = cell.local,
            .left = cell.size - cell.local,
            .next = cell.next,
            .pages_left = r_pages,
        };
        var ck: SpanChecker = .{ .s = s };
        defer s.room.text.clear();

        if (!try rr.skip(head_len)) return;
        // Record header bytes (non-text).
        var h_off: usize = 0;
        while (h_off < head_len and !s.plain) {
            const take = @min(head_len - h_off, Text.cap - Text.look);
            ck.reserve(take);
            if (s.plain) return;
            @memcpy(s.room.text.bytes[ck.len..][0..take], s.room.head[h_off..][0..take]);
            @memset(s.room.row_flags[ck.len..][0..take], flag_nontext);
            h_off += take;
            if (h_off == head_len and take > 0) s.room.row_flags[ck.len + take - 1] |= flag_col_end;
            ck.len += take;
        }

        var at = head_cols;
        var body_end: u64 = head_len;
        var eof = false;
        while (at < head_len and !s.plain) {
            const t = varint(s.room.head[0..head_len], at) orelse {
                eof = true;
                break;
            };
            at = t.end;
            const n = columnLen(t.value);
            body_end += n;
            if (n == 0) continue;
            if (t.value < 12) {
                const len: usize = @intCast(n);
                ck.reserve(len);
                if (s.plain) return;
                var unwritten = false;
                if (!try rr.readInto(s.room.text.bytes[ck.len..][0..len], &unwritten)) {
                    eof = true;
                    break;
                }
                @memset(s.room.row_flags[ck.len..][0..len], flag_nontext);
                s.room.row_flags[ck.len + len - 1] |= flag_col_end;
                ck.len += len;
            } else if (!try rr.feedText(&ck, n)) {
                eof = true;
                break;
            }
        }
        if (!eof and !s.plain and cell.size > body_end) {
            _ = try rr.feedText(&ck, cell.size - body_end);
        }
        ck.flush(true);
    }

    /// Reads the header of row `r` of `size` bytes: how long it is, and where the types of its columns
    /// start in it. Null when it is none.
    fn header(s: *Scrub, r: *Row, size: u64) Error!?struct { len: usize, columns: usize } {
        const head = &s.room.head;
        var n: usize = 0;
        while (n < 9) {
            if (!try r.copy(head[n..][0..1])) return null;
            n += 1;
            if (head[n - 1] < 0x80) break;
        }
        const said = varint(head[0..n], 0) orelse return null;
        if (said.value < n or said.value > size or said.value > head.len) return null;
        const len: usize = @intCast(said.value);
        if (!try r.copy(head[n..len])) return null;
        var end: u64 = len;
        var at = n;
        while (at < len) {
            const t = varint(head[0..len], at) orelse return null;
            at = t.end;
            const more = columnLen(t.value);
            if (more > size - end) return null;
            end += more;
        }
        return .{ .len = len, .columns = n };
    }

    /// Goes past the next `len` bytes of `r`, one text when `is_text`; false when the row ends before.
    fn column(s: *Scrub, r: *Row, len: u64, is_text: bool) Error!bool {
        var left = len;
        while (left > 0) {
            const part = try r.take(@intCast(@min(left, Text.cap))) orelse break;
            left -= part.len;
            if (is_text) try s.add(part.file, part.at, part.len, part.held, part.write, null);
        }
        if (is_text and len > 0) try s.scan(true, null);
        return left == 0;
    }

    /// Takes the mark from the first `n` pages that a row goes on in from page `first`.
    fn leaveOut(s: *Scrub, v: *const View, first: u32, n: usize) Error!void {
        var p = first;
        for (0..n) |_| {
            const im = v.image(p) orelse return;
            im.file.used.unset(@intCast(im.at / s.page));
            var number: [number_size]u8 = undefined;
            try s.room.cache.read(im.file, im.at, &number);
            p = u32At(&number, 0);
        }
    }

    /// Goes over what nothing uses in the page held: before its cells, between them, and freed
    /// ones, but for the four bytes that lead from each of these to the next.
    fn gaps(s: *Scrub, v: *const View, im: Image, tree: *const Tree, pass: Pass) Error!void {
        const len = tree.bytes.len;
        var freed: usize = u16At(tree.bytes, tree.head + 1);
        var at: usize = 0;
        while (nextBit(&v.taken, at, false)) |start| {
            const to = nextBit(&v.taken, start, true) orelse len;
            var from = start;
            while (freed != 0 and freed < to) {
                const next: usize = if (freed + 4 <= len) u16At(tree.bytes, freed) else 0;
                if (freed >= from) {
                    try s.loose(v, im.file, im.at + from, freed - from, pass);
                    from = @min(to, freed + 4);
                }
                // They follow one another in the page.
                freed = if (next > freed) next else 0;
            }
            try s.loose(v, im.file, im.at + from, to - from, pass);
            at = to;
        }
    }

    /// Goes over every image that no view read, and what lies in none. `alone` is the database's file
    /// without its log or its journal.
    fn rest(s: *Scrub, live: *const View, alone: ?*const View, pass: Pass) Error!void {
        if (s.group.database) |db| {
            const own = live.own;
            for (1..@as(usize, own) + 1) |n| {
                const p: u32 = @intCast(n);
                const im: Image = .{ .file = db, .at = @as(u64, p - 1) * s.page };
                const replaced = p > live.count or live.placeOf(p) != null;
                if (s.isUsed(im)) {
                    // Read by the state whose page it is.
                    try s.extension(if (live.hides(p)) alone orelse live else live, im, pass);
                    continue;
                }
                // The state that this image is a free page of, or a page that another took the place of.
                const of: ?*const View = if (p == 1) null else if (replaced) alone else if (live.isFree(p)) live else null;
                if (of) |v| if (!v.isMap(p)) {
                    // The file alone may keep numbers in a page that is only free to a reader of both.
                    const numbers = @max(try s.numbersLen(v, p), if (alone) |w| try s.numbersLen(w, p) else 0);
                    try s.unused(v, im, numbers, pass);
                    continue;
                };
                // A page of numbers, or one that nothing leads to.
                if (pass.looks()) try s.piece(db, im.at, s.page);
            }
            const end = @as(u64, own) * s.page;
            if (pass.looks()) try s.piece(db, end, db.count * block_size - end);
        }
        if (s.group.log) |f| try s.restOfLog(f, live, pass);
        if (s.group.journal) |f| try s.restOfJournal(f, live, pass);
    }

    fn restOfLog(s: *Scrub, f: *File, live: *const View, pass: Pass) Error!void {
        const l = if (s.log) |*l| l else {
            // SQLite takes nothing of it.
            if (pass.looks()) try s.piece(f, 0, f.count * block_size);
            return;
        };
        for (0..@intCast(l.held)) |k| {
            if (s.plain) return;
            var number: [number_size]u8 = undefined;
            try s.room.cache.read(f, l.at(k), &number);
            try s.stood(live, .{ .file = f, .at = l.at(k) + Log.frame_head }, u32At(&number, 0), pass);
        }
        const end = l.at(l.held);
        try s.loose(live, f, end, f.count * block_size - end, pass);
    }

    fn restOfJournal(s: *Scrub, f: *File, live: *const View, pass: Pass) Error!void {
        const name = try Journal.nameAt(s.room, f);
        var from: u64 = if (s.journal != null) Journal.head_size else 0;
        if (s.journal) |*j| {
            var walk: Journal.Walk = .{ .j = j };
            var n: u64 = 0;
            var end: u64 = 0;
            while (n < j.held) switch (try walk.next(s.room) orelse break) {
                .head => |at| {
                    // SQLite writes a header's whole sector, and passes over what stands before it.
                    try s.stale(live, f, end, at, pass);
                    if (pass.looks()) try s.piece(f, at + Journal.head_size, j.sector - Journal.head_size);
                    end = at + j.sector;
                },
                .image => |im| {
                    try s.stood(live, .{ .file = f, .at = im.at }, im.page, pass);
                    end = im.at + j.page + 4;
                    n += 1;
                },
            };
            from = j.after;
        }
        if (name > from) try s.stale(live, f, from, name, pass);
        if (pass.looks()) try s.piece(f, f.size, f.count * block_size - f.size);
    }

    /// Goes over what journal `f` held before, from byte `from` to `to`: a journal that is kept is written
    /// over from its start, so a page may lie at any place in it.
    fn stale(s: *Scrub, live: *const View, f: *File, from: u64, to: u64, pass: Pass) Error!void {
        s.room.text.shifted = true;
        defer s.room.text.shifted = false;
        try s.loose(live, f, from, to - from, pass);
    }

    /// Goes over `im`, an image of page `p` in a log or a journal, when no view read it.
    fn stood(s: *Scrub, live: *const View, im: Image, p: u32, pass: Pass) Error!void {
        if (s.isUsed(im)) return s.extension(live, im, pass);
        const in_use = if (live.image(p)) |i| i.file == im.file and i.at == im.at else false;
        if (!in_use) return s.unused(live, im, 0, pass);
        if (live.isFree(p)) return s.unused(live, im, try s.numbersLen(live, p), pass);
        if (pass.looks()) try s.piece(im.file, im.at, s.page);
    }

    /// Goes over the bytes at the end of `im`, a page that `v` read, which SQLite leaves to an
    /// extension.
    fn extension(s: *Scrub, v: *const View, im: Image, pass: Pass) Error!void {
        if (!pass.looks() or s.page <= v.usable) return;
        try s.piece(im.file, im.at + v.usable, s.page - v.usable);
        if (s.plain) return;
        const before = @min(@as(usize, v.usable), @max(token_forms.prefix_max, pem.marker_max));
        const after = @min(@as(usize, s.page - v.usable), token_forms.token_span_max);
        var seam: [@max(token_forms.prefix_max, pem.marker_max) + token_forms.token_span_max]u8 = undefined;
        try s.room.cache.read(im.file, im.at + v.usable - before, seam[0 .. before + after]);
        names.refuseCross(seam[0 .. before + after], 0, before, s.tokens) catch {
            s.plain = true;
            return;
        };
    }

    /// Goes over the page image `im` of state `v`, which no reader gets, past its first `numbers` bytes.
    fn unused(s: *Scrub, v: *const View, im: Image, numbers: u32, pass: Pass) Error!void {
        if (pass.looks() and numbers > 0) {
            const check_len: usize = @intCast(@min(@as(u64, s.page), @as(u64, numbers) + 512));
            try s.room.cache.read(im.file, im.at, s.room.page[0..check_len]);
            names.refuseOver(s.room.page[0..check_len], numbers, s.tokens) catch {
                s.plain = true;
                return;
            };
        }
        if (pass.looks() and !s.key) {
            var start: [number_size + rest_max]u8 = undefined;
            try s.room.cache.read(im.file, im.at, &start);
            s.lookAtRest(&start, number_size);
        }
        // The numbers may be of a state that uses more of a page than `v`.
        const end = @max(numbers, v.usable);
        try s.loose(v, im.file, im.at + numbers, end - numbers, pass);
        try s.loose(v, im.file, im.at + end, s.page - end, pass);
    }

    /// Whether a long row goes on at `at` of `bytes`, which nothing uses, with the rest of a token or
    /// of a private key's header that the page before cut in its first characters.
    fn lookAtRest(s: *Scrub, bytes: []const u8, at: usize) void {
        if (token_forms.restAt(bytes, at, s.tokens)) s.found = true;
        if (pem.restAt(bytes, at)) {
            s.found = true;
            s.key = true;
        }
    }

    /// Reads `len` bytes from `at` on as one text.
    fn piece(s: *Scrub, f: *File, at: u64, len: u64) Error!void {
        if (len == 0) return;
        try s.add(f, at, len, null, true, null);
        try s.scan(true, null);
    }

    /// Goes over `len` bytes that nothing uses, which may hold any part of what they held before.
    fn loose(s: *Scrub, v: *const View, f: *File, at: u64, len: u64, pass: Pass) Error!void {
        if (len == 0) return;
        switch (pass) {
            .empty => try s.room.cache.put(f, at, @intCast(len), null),
            .look => {
                // All of it goes after this pass.
                if (s.found and s.key) return;
                try s.add(f, at, len, null, true, v.count);
                try s.scan(true, v.count);
            },
        }
    }

    /// Puts `len` bytes at the end of the text, scanning it as its window fills.
    fn add(s: *Scrub, f: *File, at: u64, len: u64, held: ?[]const u8, write: bool, unused_of: ?u32) Error!void {
        const t = &s.room.text;
        var done: u64 = 0;
        while (done < len) {
            if (t.n == Text.cap) try s.scan(false, unused_of);
            const n: usize = @intCast(@min(len - done, Text.cap - t.n));
            const to = t.bytes[t.n..][0..n];
            if (held) |h| @memcpy(to, h[@intCast(done)..][0..n]) else try s.room.cache.read(f, at + done, to);
            t.parts[t.parts_n] = .{ .from = t.n, .file = f, .at = at + done, .write = write };
            t.parts_n += 1;
            t.n += n;
            done += n;
        }
    }

    /// Scans the text for what starts in what was not scanned yet, all of it when `all`, else all but
    /// the last few blocks, which a key that starts earlier can still run into; writes what changed,
    /// and keeps the last at the front with what a key can come from. `unused_of` is the number of
    /// pages of the database when nothing uses the text.
    fn scan(s: *Scrub, all: bool, unused_of: ?u32) Error!void {
        const t = &s.room.text;
        const window = t.bytes[0..t.n];
        const done = if (all) t.n else t.n - Text.look;
        var dirty: [Text.cap / block_size]bool = @splat(false);
        if (t.shifted) if (unused_of) |pages| for (window[t.scanned..done], t.scanned..) |c, i| {
            if (c > pages >> 24 or t.n - i <= number_size or u32At(window, i) > pages) continue;
            s.lookAtRest(window, i + number_size);
        };
        const sign = if (unused_of) |pages| holdsKeySign(window, t.scanned, done, all, pages) else false;
        const found = s.erase(window, t.scanned, done, &dirty);
        if (found.changed or sign) s.found = true;
        if (found.key or sign) s.key = true;
        if (!found.changed and all) return t.clear();
        for (t.parts[0..t.parts_n], 0..) |part, i| {
            const end = if (i + 1 < t.parts_n) t.parts[i + 1].from else t.n;
            if (end == part.from or !part.write) continue;
            const touched = for (dirty[part.from / block_size .. (end - 1) / block_size + 1]) |d| {
                if (d) break true;
            } else false;
            if (touched) try s.room.cache.put(part.file, part.at, end - part.from, window[part.from..end]);
        }
        if (all) return t.clear();
        const from = done - Text.look;
        std.mem.copyForwards(u8, &t.bytes, window[from..]);
        var kept: usize = 0;
        for (t.parts[0..t.parts_n], 0..) |part, i| {
            const end = if (i + 1 < t.parts_n) t.parts[i + 1].from else t.n;
            if (end <= from) continue;
            const cut = from -| part.from;
            t.parts[kept] = .{ .from = part.from + cut - from, .file = part.file, .at = part.at + cut, .write = part.write };
            kept += 1;
        }
        t.parts_n = kept;
        t.n -= from;
        t.scanned = done - from;
    }

    /// Erases every token and private key that starts in `window[from..starts]`, a text by itself:
    /// the one place that says what stands in a value where a secret stood.
    fn erase(s: *Scrub, window: []u8, from: usize, starts: usize, dirty: []bool) pem.Found {
        return files.scrubWindow(window, from, starts, s.tokens, dirty);
    }

    /// Whether a part of a private key is in bytes that nothing uses, which the plain rule may not take
    /// for one: its header or its end line, or a header that a page cut.
    fn holdsKeySign(window: []const u8, from: usize, starts: usize, all: bool, pages: u32) bool {
        var at = from;
        while (pem.nextSign(window, at, starts)) |m| : (at = m.at + 1) switch (m.sign) {
            .none => {},
            .key => return true,
            .header_to => |to| if (isCut(window, to, all, pages)) return true,
        };
        return false;
    }
};

/// Whether a page may have cut a text at `at` of bytes that nothing uses: they end there, or the
/// number of another page stands there.
fn isCut(window: []const u8, at: usize, all: bool, pages: u32) bool {
    if (at == window.len) return all;
    if (window[at] > pages >> 24 or window.len - at < number_size) return false;
    const number = u32At(window, at);
    return number > 0 and number <= pages;
}

/// The first bit of `bits` from `from` on that is `set`.
fn nextBit(bits: *const std.DynamicBitSetUnmanaged, from: usize, set: bool) ?usize {
    const Mask = std.DynamicBitSetUnmanaged.MaskInt;
    var at = from;
    // Each turn goes past the rest of one word of bits.
    while (at < bits.bit_length) {
        const word = bits.masks[at / @bitSizeOf(Mask)];
        const left = (if (set) word else ~word) >> @intCast(at % @bitSizeOf(Mask));
        if (left != 0) {
            const found = at + @ctz(left);
            return if (found < bits.bit_length) found else null;
        }
        at = (at / @bitSizeOf(Mask) + 1) * @bitSizeOf(Mask);
    }
    return null;
}
