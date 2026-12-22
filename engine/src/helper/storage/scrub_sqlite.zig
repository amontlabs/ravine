//! A SQLite database to a fork's scrub (`scrub.zig`), with its write-ahead log: which of their bytes
//! are one text. What a token or a private key is stays in `scrub_tokens.zig` and `scrub_pem.zig`.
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
//! 5. A checksum that held is written again, and one that did not is left wrong: a log ends where it
//!    ended.
//!
//! A log holds newer images of pages. A reader gets those, and the database's file for the rest;
//! someone who removes the log gets the file alone. Both states are gone over, so both stay sound. A
//! long row that both hold may start on two images of one page and go on in the same others. The file
//! alone is gone over first, and nothing is written there that a reader of both gets: each of the two
//! is judged by the whole text, before a part of it is gone.
//!
//! Every byte is the guest's. What does not read as SQLite's own format is left to the plain rule,
//! which reads a file as a run of bytes. Each page joins one row at most and the list of free pages
//! goes through each once, so no loop of numbers goes on, and the work is bounded by the blocks the
//! files hold.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const files = @import("scrub_files.zig");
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
pub const Group = struct { database: ?*File = null, log: ?*File = null };

/// How a group was scrubbed.
pub const Outcome = union(enum) {
    /// As a database.
    read,
    /// Not at all: it is the plain rule's, nothing was written, and once that rule went over the files
    /// their checksums are written again (`seal`).
    plain: Held,
};

/// The files whose checksums held.
pub const Held = struct { log: ?Log = null };

/// Writes again the checksums of the files of a group that went by the plain rule.
pub fn seal(room: *Room, held: *const Held) Error!void {
    room.cache.drop();
    if (held.log) |*l| try l.seal(room, 0);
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

    pub fn create(gpa: std.mem.Allocator) error{OutOfMemory}!*Room {
        const room = try gpa.create(Room);
        room.cache.turn = 0;
        room.cache.drop();
        room.text.clear();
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

/// A write-ahead log: frames, each the image of a page behind a header, whose checksum goes over all
/// that lies before it.
pub const Log = struct {
    const magic_low = 0x377f0682;
    const version = 3007000;
    const head_size = 32;
    const frame_head = 24;
    /// More frames than this are not followed.
    const frames_max = 1 << 20;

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
            if (k < frames_max) try newest.append(a, @as(u64, p) << 32 | k);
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

/// One state of a database: which image of each page a reader gets, and which of them are free.
const View = struct {
    page: u32,
    usable: u32 = 0,
    /// The images that stand for the file's, in the order of the pages: the page in the high half, and
    /// the frame of `log` in the low one.
    over: []const u64 = &.{},
    log: ?*const Log = null,
    database: ?*File,
    /// The pages the database's own file holds.
    own: u32,
    /// The pages a reader sees, and the last of them that has an image.
    count: u32,
    top: u32 = 0,
    /// The state that a reader gets, when this is that of the file alone: this one's rows are gone over
    /// for the pages that the other hides, and no more.
    live: ?*const View = null,
    /// It keeps page maps.
    maps: bool = false,
    free: std.DynamicBitSetUnmanaged = .{},
    /// The free pages that hold the numbers of others.
    trunks: std.DynamicBitSetUnmanaged = .{},
    /// The pages that a row goes on in.
    seen: std.DynamicBitSetUnmanaged = .{},

    fn image(v: *const View, p: u32) ?Image {
        if (p == 0 or p > v.count) return null;
        if (v.log) |l| if (v.overAt(p)) |k| return .{ .file = l.file, .at = l.at(k) + Log.frame_head };
        if (p > v.own) return null;
        return .{ .file = v.database orelse return null, .at = @as(u64, p - 1) * v.page };
    }

    /// The frame that stands for page `p` of the file.
    fn overAt(v: *const View, p: u32) ?u32 {
        const i = std.sort.lowerBound(u64, v.over, @as(u64, p) << 32, struct {
            fn order(want: u64, x: u64) std.math.Order {
                return std.math.order(want, x);
            }
        }.order);
        if (i == v.over.len or v.over[i] >> 32 != p) return null;
        return @truncate(v.over[i]);
    }

    fn isFree(v: *const View, p: u32) bool {
        return p <= v.top and v.free.isSet(p);
    }

    /// Whether someone who reads the file without its log gets another image of page `p`, or one of
    /// another state.
    fn hides(v: *const View, p: u32) bool {
        return p > v.count or v.overAt(p) != null or v.isFree(p);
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
    write: bool = true,
    here: usize,
    held: ?[]const u8,
    /// The bytes on the pages after this part, the number of the next, and where the last one read
    /// starts.
    left: usize,
    next: u32,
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
        if (number[0] > pages_max >> 24) return false;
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
    return .{ .plain = .{ .log = s.log } };
}

const Scrub = struct {
    a: std.mem.Allocator,
    room: *Room,
    tokens: []const []const u8,
    group: Group,
    log: ?Log = null,
    page: u32 = 0,
    /// The bytes of the page held that something uses.
    taken: std.DynamicBitSetUnmanaged = .{},
    /// A secret was found, and one of them was a private key.
    found: bool = false,
    key: bool = false,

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
        if (s.group.log) |f| s.log = try Log.open(s.room, s.a, f, &newest);
        if (!dense) return false;
        var own: u32 = 0;
        if (s.group.database) |db| {
            s.page = (try s.ownPageSize(db)) orelse return false;
            own = std.math.cast(u32, db.size / s.page) orelse return false;
            try db.used.resize(s.a, @intCast(db.count * block_size / s.page + 1), false);
        }
        var over: ?*const Log = null;
        if (s.log) |*l| {
            if (l.committed > Log.frames_max) return false;
            if (s.page == 0) s.page = l.page;
            if (s.page != l.page) return false;
            if (l.committed > 0) over = l;
        }
        if (s.group.log) |f| try f.used.resize(s.a, @intCast(f.count * block_size / s.page + 1), false);
        // With a log, a reader gets as many pages as its last commit says.
        var live = (try s.view(over, newest.items, own)) orelse return false;
        s.taken = try .initEmpty(s.a, live.usable);
        // The file as someone finds it who removes the log.
        var apart: ?View = if (over != null) try s.view(null, &.{}, own) else null;
        if (apart) |*v| v.live = &live;
        const alone: ?*const View = if (over == null) &live else if (apart) |*v| v else null;

        if (apart) |*v| try s.values(v, .look);
        try s.values(&live, .look);
        try s.rest(&live, alone, .look);
        // A piece of a key, with neither its header nor its end line, looks like nothing.
        if (s.key) {
            if (apart) |*v| try s.values(v, .empty);
            try s.values(&live, .empty);
        }
        if (s.found) try s.rest(&live, alone, .empty);
        if (s.log) |*l| if (l.file.changed) |from| try l.seal(s.room, from);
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

    /// The database that a reader sees whose file holds `own` pages, those of `over` in the frames of
    /// `log`; null when its first page does not say what SQLite writes there.
    fn view(s: *Scrub, log: ?*const Log, over: []const u64, own: u32) Error!?View {
        var v: View = .{ .page = s.page, .over = over, .log = log, .database = s.group.database, .own = own, .count = if (log) |l| l.pages else own };
        const first = v.image(1) orelse return null;
        var head: [header_size]u8 = undefined;
        try s.room.cache.read(first.file, first.at, &head);
        if (!std.mem.startsWith(u8, &head, magic) or headPageSize(&head) != s.page) return null;
        v.usable = s.page - head[20];
        if (v.usable < usable_min or !std.mem.eql(u8, head[21..24], &.{ 64, 32, 32 })) return null;
        // The number of pages holds when the last to write it knew of it: a database may be shorter
        // than its file.
        const said = u32At(&head, 28);
        if (log == null and said > 0 and said < own and std.mem.eql(u8, head[24..28], head[92..96])) v.count = said;
        if (v.count >= pages_max) return null;
        v.maps = u32At(&head, 52) != 0;
        v.top = @min(v.count, own);
        for (over) |x| if (x >> 32 <= v.count) {
            v.top = @max(v.top, @as(u32, @intCast(x >> 32)));
        };
        // Every page past the file's end is in the log. A number that a guest wrote costs it nothing.
        if (v.top > 4 * (@as(u64, own) + over.len) + 1024) return null;
        v.free = try .initEmpty(s.a, v.top + 1);
        v.trunks = try .initEmpty(s.a, v.top + 1);
        v.seen = try .initEmpty(s.a, v.top + 1);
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

    /// Goes over every row that `v` holds, and the free space of its pages.
    fn values(s: *Scrub, v: *View, pass: Pass) Error!void {
        v.seen.unsetAll();
        for (1..@as(usize, v.top) + 1) |n| {
            const p: u32 = @intCast(n);
            if (v.owns(p)) try s.leaf(v, p, pass);
        }
    }

    fn leaf(s: *Scrub, v: *View, p: u32, pass: Pass) Error!void {
        if (v.isMap(p) or v.free.isSet(p) or v.seen.isSet(p)) return;
        const im = v.image(p) orelse return;
        var kind: [1]u8 = undefined;
        try s.room.cache.read(im.file, im.at + @as(u64, if (p == 1) header_size else 0), &kind);
        if (!Tree.isKind(kind[0])) return;
        const bytes = s.room.page[0..v.usable];
        try s.room.cache.read(im.file, im.at, bytes);
        const tree = Tree.parse(bytes, p == 1, &s.taken) orelse return;
        s.use(im);
        for (0..tree.cells) |i| {
            const c = tree.cell(i) orelse continue;
            if (c.row.size > 0) try s.row(v, im, &c.row, pass);
        }
        try s.gaps(v, im, &tree, pass);
    }

    /// Goes over the values of the row of `cell`, on the page held, whose image is `own`.
    fn row(s: *Scrub, v: *View, own: Image, cell: *const Cell, pass: Pass) Error!void {
        var r: Row = .{
            .s = s,
            .view = v,
            .file = own.file,
            .at = own.at + cell.at,
            .here = cell.local,
            .held = s.room.page[cell.at..][0..cell.local],
            .left = cell.size - cell.local,
            .next = cell.next,
        };
        const head = try s.header(&r, cell.size) orelse {
            // SQLite cannot read this row: its part on this page is one text, and each further page
            // is one by itself, as a page that nothing leads to.
            try s.leaveOut(v, cell.next, r.pages);
            if (pass.looks()) try s.piece(own.file, own.at + cell.at, cell.local);
            return;
        };
        var at = head.columns;
        var end: u64 = head.len;
        while (at < head.len) {
            const t = varint(s.room.head[0..head.len], at) orelse return;
            at = t.end;
            const n = columnLen(t.value);
            if (!try s.column(&r, n, t.value >= 12 and pass.looks())) return;
            end += n;
        }
        // What the row holds past its last value.
        if (!try s.column(&r, cell.size - end, pass.looks())) return;
        // What the last page of a long row held before.
        if (r.pages > 0 and r.write) try s.loose(v, r.file, r.at, r.page_at + v.usable - r.at, pass);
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
        while (nextBit(&s.taken, at, false)) |start| {
            const to = nextBit(&s.taken, start, true) orelse len;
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
    /// without its log.
    fn rest(s: *Scrub, live: *const View, alone: ?*const View, pass: Pass) Error!void {
        if (s.group.database) |db| {
            const own = live.own;
            for (1..@as(usize, own) + 1) |n| {
                const p: u32 = @intCast(n);
                const im: Image = .{ .file = db, .at = @as(u64, p - 1) * s.page };
                const replaced = p > live.count or live.overAt(p) != null;
                if (s.isUsed(im)) {
                    try s.extension(live, im, pass);
                    continue;
                }
                // The state that this image is a free page of, or a page that another took the place of.
                const of: ?*const View = if (p == 1) null else if (replaced) alone else if (live.isFree(p)) live else null;
                if (of) |v| if (!v.isMap(p)) {
                    try s.unused(live, im, try s.numbersLen(v, p), pass);
                    continue;
                };
                // A page of numbers, or one that nothing leads to.
                if (pass.looks()) try s.piece(db, im.at, s.page);
            }
            const end = @as(u64, own) * s.page;
            if (pass.looks()) try s.piece(db, end, db.count * block_size - end);
        }
        const file = s.group.log orelse return;
        const l = if (s.log) |*l| l else {
            // SQLite takes nothing of it.
            if (pass.looks()) try s.piece(file, 0, file.count * block_size);
            return;
        };
        for (0..@intCast(l.frames)) |k| {
            const im: Image = .{ .file = file, .at = l.at(k) + Log.frame_head };
            if (s.isUsed(im)) {
                try s.extension(live, im, pass);
                continue;
            }
            var number: [number_size]u8 = undefined;
            try s.room.cache.read(file, l.at(k), &number);
            const p = u32At(&number, 0);
            const newest = p <= live.count and if (live.overAt(p)) |i| i == k else false;
            if (!newest) {
                try s.unused(live, im, 0, pass);
            } else if (live.isFree(p)) {
                try s.unused(live, im, try s.numbersLen(live, p), pass);
            } else if (pass.looks()) try s.piece(file, im.at, s.page);
        }
        const end = l.at(l.frames);
        try s.loose(live, file, end, file.count * block_size - end, pass);
    }

    /// Goes over the bytes at the end of `im`, a page that a view read, which SQLite leaves to an
    /// extension.
    fn extension(s: *Scrub, v: *const View, im: Image, pass: Pass) Error!void {
        if (pass.looks()) try s.piece(im.file, im.at + v.usable, s.page - v.usable);
    }

    /// Goes over the page image `im`, which no reader gets, past its first `numbers` bytes.
    fn unused(s: *Scrub, v: *const View, im: Image, numbers: u32, pass: Pass) Error!void {
        if (pass.looks() and !s.key) {
            var start: [number_size + rest_max]u8 = undefined;
            try s.room.cache.read(im.file, im.at, &start);
            s.lookAtRest(&start, number_size);
        }
        try s.loose(v, im.file, im.at + numbers, v.usable - numbers, pass);
        try s.loose(v, im.file, im.at + v.usable, s.page - v.usable, pass);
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
