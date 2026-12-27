//! The fork's scrub over SQLite databases (`scrub_sqlite.zig`). The databases are made here, byte
//! for byte as SQLite writes them, and read back by a reader that shares nothing with the scrub's.
//! The law: every value read in the fork is what the rule for a token and a key makes of that value
//! alone.

const std = @import("std");
const io_mod = @import("io.zig");
const image = @import("image.zig");
const scrub = @import("scrub.zig");
const files = @import("scrub_files.zig");
const sqlite = @import("scrub_sqlite.zig");
const prefixes = scrub.login_token_prefixes;
const testing = std.testing;
const gpa = testing.allocator;
const block_size = @import("ext4.zig").block_size;

const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

pub fn put32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .big);
}

fn put16(b: []u8, at: usize, v: usize) void {
    std.mem.writeInt(u16, b[at..][0..2], @truncate(v), .big);
}

pub fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

fn get16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

fn addVarint(out: *std.ArrayList(u8), a: std.mem.Allocator, v: u64) !void {
    var n: u6 = 1;
    while (n < 8 and v >> (7 * n) != 0) n += 1;
    while (n > 0) {
        n -= 1;
        try out.append(a, @as(u8, @truncate(v >> (7 * n) & 0x7F)) | @as(u8, if (n > 0) 0x80 else 0));
    }
}

/// The bytes that a number goes on after.
const high_bytes = blk: {
    var out: [128]u8 = undefined;
    for (&out, 128..) |*c, v| c.* = v;
    break :blk out;
};

fn readVarint(b: []const u8, at: *usize) error{Malformed}!u64 {
    if (at.* + 9 > b.len and std.mem.indexOfNone(u8, b[@min(at.*, b.len)..], &high_bytes) == null) return error.Malformed;
    var v: u64 = 0;
    for (0..8) |_| {
        const c = b[at.*];
        at.* += 1;
        v = v << 7 | (c & 0x7F);
        if (c < 0x80) return v;
    }
    at.* += 1;
    return v << 8 | b[at.* - 1];
}

const Column = struct { text: bool, bytes: []const u8 };

const Value = union(enum) { text: []const u8, number: u32, nothing };

/// The bytes of a row of `values`.
pub fn record(a: std.mem.Allocator, values: []const Value) ![]u8 {
    var types: std.ArrayList(u8) = .empty;
    for (values) |v| try addVarint(&types, a, switch (v) {
        .text => |t| 13 + 2 * t.len,
        .number => 4,
        .nothing => 0,
    });
    var out: std.ArrayList(u8) = .empty;
    // The length counts itself.
    try addVarint(&out, a, types.items.len + @as(usize, if (types.items.len < 127) 1 else 2));
    try out.appendSlice(a, types.items);
    for (values) |v| switch (v) {
        .text => |t| try out.appendSlice(a, t),
        .number => |n| {
            var b: [4]u8 = undefined;
            put32(&b, 0, n);
            try out.appendSlice(a, &b);
        },
        .nothing => {},
    };
    return out.items;
}

pub const Shape = struct {
    page: u32 = 4096,
    keep: u8 = 0,
    maps: bool = false,
    /// The rows are an index's, or those of a table without row numbers.
    index: bool = false,
    /// How many of a page's rows there are for each that was deleted, after they were all written.
    deleted: usize = 0,
    /// Pages that no row took.
    spare: usize = 0,
    seed: u64 = 1,
};

/// A database as it is written: its rows in a tree of one page or two levels, whose long rows go on
/// in pages anywhere in the file.
pub const Db = struct {
    a: std.mem.Allocator,
    shape: Shape,
    usable: usize,
    pages: std.ArrayList([]u8) = .empty,
    /// The pages not in use yet, in no order; those left at the end are free.
    pool: std.ArrayList(u32) = .empty,
    kinds: std.ArrayList([5]u8) = .empty,
    /// The free pages, but for the first two.
    pool_was: []const u32 = &.{},
    /// The first of the pages that a cell's row goes on in.
    goes_on: std.AutoHashMapUnmanaged([*]const u8, u32) = .empty,

    const root = 3;

    fn at(db: *const Db, p: u32) []u8 {
        return db.pages.items[p - 1];
    }

    fn isMap(db: *const Db, p: u32) bool {
        return db.shape.maps and p >= 2 and (p - 2) % (db.usable / 5 + 1) == 0;
    }

    fn take(db: *Db, kind: u8, parent: u32) !u32 {
        if (db.pool.items.len == 0) {
            // Some more, in another order.
            var prng = std.Random.DefaultPrng.init(db.shape.seed +% db.pages.items.len);
            for (0..64) |_| {
                try db.grow();
                const p: u32 = @intCast(db.pages.items.len);
                if (!db.isMap(p)) try db.pool.append(db.a, p);
            }
            prng.random().shuffle(u32, db.pool.items);
        }
        const p = db.pool.pop() orelse return error.TestUnexpectedResult;
        db.setKind(p, kind, parent);
        return p;
    }

    fn setKind(db: *Db, p: u32, kind: u8, parent: u32) void {
        db.kinds.items[p - 1][0] = kind;
        put32(&db.kinds.items[p - 1], 1, parent);
    }

    fn grow(db: *Db) !void {
        const page = try db.a.alloc(u8, db.shape.page);
        @memset(page, 0);
        try db.pages.append(db.a, page);
        try db.kinds.append(db.a, @splat(0));
    }

    /// What a page keeps of a row of `size` bytes.
    fn local(db: *const Db, size: usize) usize {
        const u = db.usable;
        const x = if (db.shape.index) (u - 12) * 64 / 255 - 23 else u - 35;
        if (size <= x) return size;
        const m = (u - 12) * 32 / 255 - 23;
        const k = m + (size - m) % (u - 4);
        return if (k <= x) k else m;
    }

    /// The cell of a row, whose rest is written in pages of its own; `stale` is what those held.
    fn cell(db: *Db, payload: []const u8, number: usize, stale: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try addVarint(&out, db.a, payload.len);
        if (!db.shape.index) try addVarint(&out, db.a, number);
        const here = db.local(payload.len);
        try out.appendSlice(db.a, payload[0..here]);
        if (here < payload.len) {
            var left = payload[here..];
            const start = try db.take(3, 0);
            var p = start;
            var first: [4]u8 = undefined;
            put32(&first, 0, p);
            try out.appendSlice(db.a, &first);
            while (true) {
                const page = db.at(p);
                const n = @min(left.len, db.usable - 4);
                for (page, 0..) |*c, i| c.* = if (stale.len > 0) stale[i % stale.len] else 0;
                @memcpy(page[4..][0..n], left[0..n]);
                left = left[n..];
                if (left.len == 0) {
                    put32(page, 0, 0);
                    break;
                }
                const next = try db.take(4, p);
                put32(page, 0, next);
                p = next;
            }
            try db.goes_on.put(db.a, out.items.ptr, start);
        }
        while (out.items.len < 4) try out.append(db.a, 0);
        return out.items;
    }

    /// The page of a tree that holds `cells`, of which those `gone` were deleted.
    fn fill(db: *Db, p: u32, kind: u8, cells: []const []const u8, gone: []const bool, right: u32, stale: []const u8) void {
        const b = db.at(p);
        const head: usize = if (p == 1) 100 else 0;
        const list = head + @as(usize, if (kind == 2 or kind == 5) 12 else 8);
        for (b[head..], head..) |*c, i| c.* = if (stale.len > 0) stale[i % stale.len] else 0;
        b[head] = kind;
        put16(b, head + 1, 0);
        b[head + 7] = 0;
        if (kind == 2 or kind == 5) put32(b, head + 8, right);
        var end = db.usable;
        var n: usize = 0;
        for (cells, gone) |c, g| {
            end -= c.len;
            @memcpy(b[end..][0..c.len], c);
            if (g) {
                // A freed block starts with the place of the next in the page and its own length.
                put16(b, end, get16(b, head + 1));
                put16(b, end + 2, c.len);
                put16(b, head + 1, end);
            } else {
                put16(b, list + 2 * n, end);
                n += 1;
                // The cell itself, or in a page above others the row behind the number of one.
                if (db.goes_on.get(c.ptr)) |q| db.setKind(q, 3, p);
            }
        }
        put16(b, head + 3, n);
        put16(b, head + 5, end);
        std.debug.assert(list + 2 * n <= end);
    }

    /// Writes `rows` in the tree of page `root`, and what `stale` holds wherever nothing is.
    pub fn make(a: std.mem.Allocator, shape: Shape, rows: []const []const u8, stale: []const u8) !Db {
        var db: Db = .{ .a = a, .shape = shape, .usable = shape.page - shape.keep };
        for (0..root) |_| try db.grow();
        db.setKind(root, 1, 0);
        const Leaf = struct { p: u32, last: usize };
        var leaves: std.ArrayList(Leaf) = .empty;
        var between: std.ArrayList([]const u8) = .empty;
        var cells: std.ArrayList([]const u8) = .empty;
        var gone: std.ArrayList(bool) = .empty;
        const kind: u8 = if (shape.index) 10 else 13;
        var p = try db.take(5, root);
        var room = db.usable - 8;
        for (rows, 1..) |payload, number| {
            const c = try db.cell(payload, number, stale);
            if (c.len + 2 > room) {
                db.fill(p, kind, cells.items, gone.items, 0, stale);
                try leaves.append(a, .{ .p = p, .last = number - 1 });
                cells.clearRetainingCapacity();
                gone.clearRetainingCapacity();
                p = try db.take(5, root);
                room = db.usable - 8;
                if (shape.index) {
                    // The row between two leaves is on the page above them.
                    var under: std.ArrayList(u8) = .empty;
                    try under.appendNTimes(a, 0, 4);
                    try under.appendSlice(a, c);
                    if (db.goes_on.get(c.ptr)) |q| try db.goes_on.put(a, under.items.ptr, q);
                    try between.append(a, under.items);
                    continue;
                }
            }
            room -= c.len + 2;
            // A page of a tree holds a row at least.
            const drop = cells.items.len > 0 and shape.deleted > 0 and number % shape.deleted == 0;
            try cells.append(a, c);
            try gone.append(a, drop);
            if (drop) try db.release(c, payload.len);
        }
        if (leaves.items.len == 0) {
            // One page is the whole tree.
            db.fill(root, kind, cells.items, gone.items, 0, stale);
            try db.pool.insert(a, 0, p);
            return db.finish(shape.spare, stale);
        }
        db.fill(p, kind, cells.items, gone.items, 0, stale);
        if (!shape.index) for (leaves.items) |leaf| {
            var under: std.ArrayList(u8) = .empty;
            try under.appendNTimes(a, 0, 4);
            try addVarint(&under, a, leaf.last);
            try between.append(a, under.items);
        };
        for (between.items, leaves.items) |c, leaf| put32(@constCast(c), 0, leaf.p);
        const none = try a.alloc(bool, between.items.len);
        @memset(none, false);
        db.fill(root, if (shape.index) 2 else 5, between.items, none, p, stale);
        return db.finish(shape.spare, stale);
    }

    /// Frees the pages that a deleted row went on in, as they are.
    fn release(db: *Db, c: []const u8, size: usize) !void {
        const here = db.local(size);
        if (here == size) return;
        var p = get32(c, c.len - 4);
        while (p != 0) {
            const next = get32(db.at(p), 0);
            try db.pool.insert(db.a, 0, p);
            p = next;
        }
    }

    fn finish(db: *Db, spare: usize, stale: []const u8) !Db {
        for (0..spare) |_| {
            const q = try db.take(2, 0);
            for (db.at(q), 0..) |*c, i| c.* = if (stale.len > 0) stale[(i + q) % stale.len] else 0;
            try db.pool.insert(db.a, 0, q);
        }
        const one = db.at(1);
        const sql = if (db.shape.index) "CREATE TABLE m(a,b,c,PRIMARY KEY(a,b)) WITHOUT ROWID" else "CREATE TABLE m(a,b,c)";
        const schema = try record(db.a, &.{ .{ .text = "table" }, .{ .text = "m" }, .{ .text = "m" }, .{ .number = root }, .{ .text = sql } });
        const index = db.shape.index;
        db.shape.index = false;
        db.fill(1, 13, &.{try db.cell(schema, 1, "")}, &.{false}, 0, stale);
        db.shape.index = index;
        @memcpy(one[0..16], sqlite.magic);
        put16(one, 16, if (db.shape.page == 65536) 1 else db.shape.page);
        @memcpy(one[18..24], &[_]u8{ 1, 1, db.shape.keep, 64, 32, 32 });
        put32(one, 24, 7);
        put32(one, 28, @intCast(db.pages.items.len));
        put32(one, 36, @intCast(db.pool.items.len));
        put32(one, 44, 4);
        put32(one, 52, if (db.shape.maps) root else 0);
        put32(one, 56, 1);
        put32(one, 92, 7);
        put32(one, 96, 3046000);
        // With no page maps, the second page is free.
        if (!db.shape.maps) {
            try db.pool.append(db.a, 2);
            put32(one, 36, @intCast(db.pool.items.len));
        }
        db.pool_was = try db.a.dupe(u32, db.pool.items[0..db.pool.items.len -| 2]);
        var from: usize = 32;
        var in: u32 = 1;
        while (db.pool.pop()) |trunk| {
            put32(db.at(in), from, trunk);
            const b = db.at(trunk);
            db.setKind(trunk, 2, 0);
            const n = @min(db.pool.items.len, db.usable / 4 - 8);
            put32(b, 0, 0);
            put32(b, 4, @intCast(n));
            for (0..n) |i| {
                const leaf = db.pool.pop() orelse break;
                put32(b, 8 + 4 * i, leaf);
                db.setKind(leaf, 2, 0);
            }
            in = trunk;
            from = 0;
        }
        for (1..db.pages.items.len + 1) |n| {
            const p: u32 = @intCast(n);
            if (!db.isMap(p)) continue;
            const b = db.at(p);
            @memset(b, 0);
            for (0..db.usable / 5) |i| {
                if (p + i >= db.pages.items.len) break;
                @memcpy(b[5 * i ..][0..5], &db.kinds.items[p + i]);
            }
        }
        return db.*;
    }

    pub fn bytes(db: *const Db) ![]u8 {
        return std.mem.concat(db.a, u8, db.pages.items);
    }
};

/// Reads a database as SQLite does, for what a row holds.
const Reader = struct {
    a: std.mem.Allocator,
    bytes: []const u8,
    page: usize,
    usable: usize,
    rows: std.ArrayList([]const u8) = .empty,

    fn image(r: *const Reader, p: usize) ![]const u8 {
        if (p == 0 or p * r.page > r.bytes.len) return error.Malformed;
        return r.bytes[(p - 1) * r.page ..][0..r.page];
    }

    fn read(a: std.mem.Allocator, file: []const u8) !Reader {
        const size: usize = get16(file, 16);
        var r: Reader = .{ .a = a, .bytes = file, .page = if (size == 1) 65536 else size, .usable = 0 };
        r.usable = r.page - file[20];
        try r.tree(Db.root, 0);
        // The list of free pages holds as many as it says.
        var p = get32(file, 32);
        var n: usize = 0;
        while (p != 0) {
            const b = try r.image(p);
            if (get32(b, 4) > r.usable / 4 - 2) return error.Malformed;
            for (0..get32(b, 4)) |i| _ = try r.image(get32(b, 8 + 4 * i));
            n += 1 + get32(b, 4);
            p = get32(b, 0);
            if (n > file.len / r.page) return error.Malformed;
        }
        if (n != get32(file, 36)) return error.Malformed;
        return r;
    }

    fn tree(r: *Reader, p: usize, depth: usize) !void {
        if (depth > 8) return error.Malformed;
        const b = (try r.image(p))[0..r.usable];
        const inner = b[0] == 2 or b[0] == 5;
        if (!inner and b[0] != 10 and b[0] != 13) return error.Malformed;
        const list: usize = if (inner) 12 else 8;
        var free: usize = get16(b, 1);
        while (free != 0) {
            const next: usize = get16(b, free);
            const len: usize = get16(b, free + 2);
            if (free + len > r.usable or (next != 0 and next < free + len)) return error.Malformed;
            free = next;
        }
        for (0..get16(b, 3)) |i| {
            var at: usize = get16(b, list + 2 * i);
            if (at < list or at + 4 > r.usable) return error.Malformed;
            if (inner) {
                try r.tree(get32(b, at), depth + 1);
                at += 4;
            }
            if (b[0] == 5) continue;
            const size: usize = @intCast(try readVarint(b, &at));
            if (b[0] == 13) _ = try readVarint(b, &at);
            const m = (r.usable - 12) * 32 / 255 - 23;
            const x = if (b[0] == 13) r.usable - 35 else (r.usable - 12) * 64 / 255 - 23;
            const k = if (size > m) m + (size - m) % (r.usable - 4) else 0;
            const here = if (size <= x) size else if (k <= x) k else m;
            if (at + here > r.usable) return error.Malformed;
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(r.a, b[at..][0..here]);
            var next: usize = if (here < size) get32(b, at + here) else 0;
            while (out.items.len < size) {
                const o = try r.image(next);
                try out.appendSlice(r.a, o[4..][0..@min(size - out.items.len, r.usable - 4)]);
                next = get32(o, 0);
            }
            if (next != 0) return error.Malformed;
            try r.rows.append(r.a, out.items);
        }
        if (inner) try r.tree(get32(b, 8), depth + 1);
    }
};

/// The values of a row's bytes: the bytes of a text, and those of anything else.
fn split(a: std.mem.Allocator, payload: []const u8) ![]const Column {
    var out: std.ArrayList(Column) = .empty;
    var h: usize = 0;
    const head: usize = @intCast(try readVarint(payload, &h));
    var at = head;
    while (h < head) {
        const t = try readVarint(payload, &h);
        const n: usize = @intCast(if (t >= 12) (t - 12) / 2 else ([_]u64{ 0, 1, 2, 3, 4, 6, 8, 8, 0, 0, 0, 0 })[@intCast(t)]);
        try out.append(a, .{ .text = t >= 12, .bytes = payload[at..][0..n] });
        at += n;
    }
    if (at != payload.len) return error.Malformed;
    return out.items;
}

/// That the rows of `is` are those of `was`, each text as the rule makes it alone.
fn expectLaw(a: std.mem.Allocator, was: []const []const u8, is: []const []const u8) !void {
    try testing.expectEqual(was.len, is.len);
    for (was, is) |w, i| {
        const before = try split(a, w);
        const after = try split(a, i);
        try testing.expectEqual(before.len, after.len);
        for (before, after) |b, c| {
            const want = try a.dupe(u8, b.bytes);
            if (b.text) _ = files.scrubWindow(want, 0, want.len, &prefixes, &.{});
            try testing.expect(std.mem.eql(u8, want, c.bytes));
        }
    }
}

/// The parts of the secrets that a database was made of: any eight characters in a row.
pub const Secrets = struct {
    a: std.mem.Allocator,
    r: std.Random,
    parts: std.AutoHashMapUnmanaged([8]u8, void) = .empty,

    fn letter(s: *Secrets) u8 {
        return letters[s.r.uintLessThan(usize, letters.len)];
    }

    fn know(s: *Secrets, text: []const u8) !void {
        for (0..text.len - 7) |i| try s.parts.put(s.a, text[i..][0..8].*, {});
    }

    fn token(s: *Secrets, prefix: []const u8) ![]const u8 {
        const t = try s.a.alloc(u8, prefix.len + 36);
        @memcpy(t[0..prefix.len], prefix);
        for (t[prefix.len..]) |*c| c.* = s.letter();
        try s.know(t[prefix.len..]);
        return t;
    }

    /// A made-up private key of `lines` lines, which end in `end`.
    fn key(s: *Secrets, lines: usize, end: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(s.a, "-----BEGIN " ++ "PRIVATE KEY-----");
        try out.appendSlice(s.a, end);
        for (0..lines) |i| {
            const from = out.items.len;
            for (0..if (i + 1 == lines) 24 else 64) |_| try out.append(s.a, s.letter());
            try s.know(out.items[from..]);
            try out.appendSlice(s.a, end);
        }
        try out.appendSlice(s.a, "-----END " ++ "PRIVATE KEY-----");
        try out.appendSlice(s.a, end);
        return out.items;
    }

    fn expectGone(s: *const Secrets, file: []const u8) !void {
        if (file.len < 8) return;
        for (0..file.len - 7) |i| try testing.expect(!s.parts.contains(file[i..][0..8].*));
    }
};

/// A disk whose root folder holds files, each in many pieces that lie in no order.
const Disk = struct {
    a: std.mem.Allocator,
    bytes: []u8,
    /// The next block and the next inode.
    block: u64 = image.first_data,
    ino: u32 = image.first_ino,
    piece: u16 = 1,

    fn make(a: std.mem.Allocator, room: usize) !Disk {
        const d: Disk = .{ .a = a, .bytes = try a.alloc(u8, (@divFloor(room, block_size) + 60) * block_size) };
        try image.format(d.bytes, true);
        return d;
    }

    /// The runs a file of `blocks` blocks is in: the file goes on in the run before.
    fn runs(d: *Disk, blocks: usize) ![]const image.Run {
        var out: std.ArrayList(image.Run) = .empty;
        var left = blocks;
        while (left > 0) {
            // A leaf of the tree has room for 340.
            const most: u16 = @intCast(@max(d.piece, blocks / 300 + 1));
            const n: u16 = @intCast(@min(left, most));
            d.piece = d.piece % 7 + 1;
            left -= n;
            try out.append(d.a, .{ .start = d.block + left, .len = n });
        }
        for (0..blocks) |k| image.setBlockUsed(d.bytes, d.block + k, true);
        d.block += blocks;
        return out.items;
    }

    fn add(d: *Disk, name: []const u8, file: []const u8) ![]const image.Run {
        const at = try d.runs((file.len + block_size - 1) / block_size);
        const leaf = d.block;
        image.setBlockUsed(d.bytes, leaf, true);
        d.block += 1;
        image.writeInodeTree(d.bytes, d.ino, 0x8180, file.len, 1, leaf, at, 1);
        image.setInodeUsed(d.bytes, d.ino, true);
        try image.addEntry(d.bytes, image.root_block, d.ino, name, 1);
        d.ino += 1;
        var from: usize = 0;
        for (at) |r| {
            const n = @min(file.len - from, @as(usize, r.len) * block_size);
            @memcpy(d.bytes[@intCast(r.start * block_size)..][0..n], file[from..][0..n]);
            from += n;
        }
        return at;
    }

    fn get(d: *const Disk, at: []const image.Run, file: []u8) void {
        var from: usize = 0;
        for (at) |r| {
            const n = @min(file.len - from, @as(usize, r.len) * block_size);
            @memcpy(file[from..][0..n], d.bytes[@intCast(r.start * block_size)..][0..n]);
            from += n;
        }
    }

    /// Scrubs the disk as a fork's; how many of its blocks changed.
    fn fork(d: *Disk) !usize {
        var sim = io_mod.SimStorageIo.init(gpa, 1);
        defer sim.deinit();
        image.sealAll(d.bytes);
        const s = sim.storage();
        const h = try s.create("fork.tmp", true);
        defer s.close(h);
        try s.pwrite(h, d.bytes, 0);
        try scrub.scrub(gpa, s, h, &prefixes);
        const out = sim.contents("fork.tmp") orelse return error.TestUnexpectedResult;
        var changed: usize = 0;
        for (0..d.bytes.len / block_size) |b| {
            const to = d.bytes[b * block_size ..][0..block_size];
            const from = out[b * block_size ..][0..block_size];
            if (std.mem.eql(u8, to, from)) continue;
            changed += 1;
            @memcpy(to, from);
        }
        return changed;
    }
};

/// A write-ahead log as it is written: the pages that each commit changed, one behind the other.
pub const Log = struct {
    a: std.mem.Allocator,
    page: usize,
    big: bool,
    salt: u32,
    sum: [2]u32,
    out: std.ArrayList(u8) = .empty,

    pub fn start(a: std.mem.Allocator, page: usize, big: bool, salt: u32) !Log {
        var l: Log = .{ .a = a, .page = page, .big = big, .salt = salt, .sum = .{ 0, 0 } };
        var head: [32]u8 = undefined;
        for ([_]u32{ 0x377f0682 + @as(u32, @intFromBool(big)), 3007000, @intCast(page), 0, salt, salt +% 77 }, 0..) |v, i| put32(&head, 4 * i, v);
        l.sum = sumOf(l.sum, head[0..24], big);
        put32(&head, 24, l.sum[0]);
        put32(&head, 28, l.sum[1]);
        try l.out.appendSlice(a, &head);
        return l;
    }

    pub fn sumOf(before: [2]u32, bytes: []const u8, big: bool) [2]u32 {
        var s = before;
        for (0..bytes.len / 4) |i| {
            const word = bytes[4 * i ..][0..4];
            s[i % 2] +%= std.mem.readInt(u32, word, if (big) .big else .little) +% s[1 - i % 2];
        }
        return s;
    }

    /// Adds the image `is` of page `p`; with it ends a commit after which there are `pages`, or none
    /// at 0.
    fn frame(l: *Log, p: u32, is: []const u8, pages: u32) !void {
        var head: [24]u8 = undefined;
        for ([_]u32{ p, pages, l.salt, l.salt +% 77 }, 0..) |v, i| put32(&head, 4 * i, v);
        l.sum = sumOf(sumOf(l.sum, head[0..8], l.big), is, l.big);
        put32(&head, 16, l.sum[0]);
        put32(&head, 20, l.sum[1]);
        try l.out.appendSlice(l.a, &head);
        try l.out.appendSlice(l.a, is);
    }

    /// Adds what changes `was` into `is`, as one commit, or as one that was not finished.
    pub fn commit(l: *Log, was: []const u8, is: []const u8, whole: bool) !void {
        const pages = is.len / l.page;
        var changed: std.ArrayList(u32) = .empty;
        for (0..pages) |i| {
            const now = is[i * l.page ..][0..l.page];
            if (i * l.page < was.len and std.mem.eql(u8, was[i * l.page ..][0..l.page], now)) continue;
            try changed.append(l.a, @intCast(i + 1));
        }
        for (changed.items, 1..) |p, n| {
            const last = whole and n == changed.items.len;
            try l.frame(p, is[(p - 1) * l.page ..][0..l.page], if (last) @intCast(pages) else 0);
        }
    }
};

/// What a reader of `db` with `wal` beside it gets, and after how many commits.
fn through(a: std.mem.Allocator, db: []const u8, wal: []const u8) !struct { bytes: []u8, commits: usize } {
    const page = get32(wal, 8);
    const big = get32(wal, 0) & 1 != 0;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, db);
    var pending: std.ArrayList(usize) = .empty;
    var commits: usize = 0;
    var sum = Log.sumOf(.{ 0, 0 }, wal[0..24], big);
    if (sum[0] != get32(wal, 24) or sum[1] != get32(wal, 28)) return .{ .bytes = out.items, .commits = 0 };
    var at: usize = 32;
    while (at + 24 + page <= wal.len) : (at += 24 + page) {
        const f = wal[at..];
        sum = Log.sumOf(Log.sumOf(sum, f[0..8], big), f[24..][0..page], big);
        if (!std.mem.eql(u8, f[8..16], wal[16..24]) or sum[0] != get32(f, 16) or sum[1] != get32(f, 20)) break;
        try pending.append(a, at);
        const pages = get32(f, 4);
        if (pages == 0) continue;
        commits += 1;
        const had = out.items.len;
        try out.resize(a, pages * page);
        if (out.items.len > had) @memset(out.items[had..], 0);
        for (pending.items) |i| {
            const p = get32(wal, i);
            if (p <= pages) @memcpy(out.items[(p - 1) * page ..][0..page], wal[i + 24 ..][0..page]);
        }
        pending.clearRetainingCapacity();
    }
    return .{ .bytes = out.items, .commits = commits };
}

/// A rollback journal of the change of `was` into `is`, in pages of `page`: the images before it, of
/// which `each` stand behind one header, or all of them when that is 0 and the file was not flushed.
pub fn journalOf(a: std.mem.Allocator, page: usize, was: []const u8, is: []const u8, each: u32) ![]u8 {
    const sector = 512;
    var out: std.ArrayList(u8) = .empty;
    var nonce: u32 = 0xF7000000;
    var n: u32 = 0;
    var head: usize = 0;
    for (0..was.len / page) |i| {
        const old = was[i * page ..][0..page];
        if ((i + 1) * page <= is.len and std.mem.eql(u8, is[i * page ..][0..page], old)) continue;
        if (n == 0 or n == each) {
            try out.appendNTimes(a, 0, std.mem.alignForward(usize, out.items.len, sector) - out.items.len);
            head = out.items.len;
            n = 0;
            nonce +%= 0x01010101;
            try out.appendNTimes(a, 0, sector);
            @memcpy(out.items[head..][0..8], &[8]u8{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 });
            for ([_]u32{ if (each == 0) 0xFFFFFFFF else 0, nonce, @intCast(was.len / page), sector, @intCast(page) }, 0..) |v, k| put32(out.items[head..], 8 + 4 * k, v);
        }
        n += 1;
        if (each > 0) put32(out.items[head..], 8, n);
        var sum = nonce;
        var k = page - 200;
        while (k > 0) : (k -|= 200) sum +%= old[k];
        var number: [4]u8 = undefined;
        put32(&number, 0, @intCast(i + 1));
        try out.appendSlice(a, &number);
        try out.appendSlice(a, old);
        put32(&number, 0, sum);
        try out.appendSlice(a, &number);
        if (each == 0) n = 1;
    }
    return out.items;
}

/// The database `db` once SQLite put back what `journal` holds, and how many pages it did.
fn putBack(a: std.mem.Allocator, db: []const u8, journal: []const u8) !struct { bytes: []u8, pages: usize } {
    const sector = get32(journal, 20);
    const page = get32(journal, 24);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, db);
    try out.resize(a, get32(journal, 16) * page);
    if (out.items.len > db.len) @memset(out.items[db.len..], 0);
    var at: usize = 0;
    var pages: usize = 0;
    all: while (at + sector <= journal.len and get32(journal, at) == 0xd9d505f9 and get32(journal, at + 4) == 0x20a163d7) {
        const nonce = get32(journal, at + 12);
        var left = get32(journal, at + 8);
        at += sector;
        while (left > 0 and at + page + 8 <= journal.len) : (left -= 1) {
            const p = get32(journal, at);
            const old = journal[at + 4 ..][0..page];
            var sum = nonce;
            var k = page - 200;
            while (k > 0) : (k -|= 200) sum +%= old[k];
            if (p == 0 or sum != get32(journal, at + 4 + page)) break :all;
            if (p * page <= out.items.len) @memcpy(out.items[(p - 1) * page ..][0..page], old);
            pages += 1;
            at += page + 8;
        }
        at = std.mem.alignForward(usize, at, sector);
    }
    return .{ .bytes = out.items, .pages = pages };
}

/// A file in memory. The scrub writes in its blocks and nowhere else.
pub const Memory = struct {
    blocks: []u8,
    size: usize,

    pub fn of(a: std.mem.Allocator, bytes: []const u8) !Memory {
        const blocks = try a.alloc(u8, std.mem.alignForward(usize, bytes.len, block_size));
        @memset(blocks, 0);
        @memcpy(blocks[0..bytes.len], bytes);
        return .{ .blocks = blocks, .size = bytes.len };
    }

    pub fn file(m: *Memory) sqlite.File {
        return .{ .blocks = .{ .ctx = m, .read = readAt, .write = writeAt }, .size = m.size, .count = m.blocks.len / block_size };
    }

    fn readAt(ctx: *anyopaque, first: u64, out: []u8) sqlite.Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        @memset(out, 0);
        const from = @min(first * block_size, m.blocks.len);
        const n = @min(out.len, m.blocks.len - from);
        @memcpy(out[0..n], m.blocks[@intCast(from)..][0..n]);
    }

    fn writeAt(ctx: *anyopaque, first: u64, bytes: []const u8) sqlite.Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        @memcpy(m.blocks[@intCast(first * block_size)..][0..bytes.len], bytes);
    }
};

/// Forks a computer that holds `journal` beside the database `db`, or alone, and reads the fork's back
/// in their place.
fn forkJournal(db: ?[]u8, journal: []u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var disk = try Disk.make(arena.allocator(), if (db) |d| d.len + journal.len else journal.len);
    const db_at = if (db) |d| try disk.add("state.db", d) else null;
    const at = try disk.add("state.db-journal", journal);
    _ = try disk.fork();
    disk.get(at, journal);
    if (db_at) |x| if (db) |d| disk.get(x, d);
}

/// Forks a computer with `wal` beside the database `db`, or alone, and reads the fork's back in
/// their place.
fn forkLog(db: ?[]u8, wal: []u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var disk = try Disk.make(arena.allocator(), if (db) |d| d.len + wal.len else wal.len);
    // The one or the other comes first on the disk.
    const log_first = wal.len % 3 == 0;
    var log_at: []const image.Run = &.{};
    if (log_first) log_at = try disk.add("state.db-wal", wal);
    const db_at = if (db) |d| try disk.add("state.db", d) else null;
    if (!log_first) log_at = try disk.add("state.db-wal", wal);
    _ = try disk.fork();
    disk.get(log_at, wal);
    if (db_at) |at| if (db) |d| disk.get(at, d);
}

/// Forks a computer with `db` and `wal`, and holds what is read with the wal, and without it, to the
/// law; no commit is lost, and no part of a secret is in either file.
fn expectLogFork(a: std.mem.Allocator, db: []const u8, wal: []const u8, commits: usize, secrets: *const Secrets) !void {
    const was = try through(a, db, wal);
    try testing.expectEqual(commits, was.commits);
    const new_db = try a.dupe(u8, db);
    const new_log = try a.dupe(u8, wal);
    try forkLog(new_db, new_log);
    const is = try through(a, new_db, new_log);
    try testing.expectEqual(commits, is.commits);
    try expectLaw(a, (try Reader.read(a, was.bytes)).rows.items, (try Reader.read(a, is.bytes)).rows.items);
    try expectLaw(a, (try Reader.read(a, db)).rows.items, (try Reader.read(a, new_db)).rows.items);
    try secrets.expectGone(new_db);
    try secrets.expectGone(new_log);
}

/// Forks a computer that holds the database `db`, and reads the fork's back in its place; how many
/// blocks changed.
pub fn fork(db: []u8) !usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var disk = try Disk.make(arena.allocator(), db.len);
    const at = try disk.add("state.db", db);
    const changed = try disk.fork();
    disk.get(at, db);
    return changed;
}

/// `len` characters of words.
fn words(a: std.mem.Allocator, r: std.Random, len: usize) ![]u8 {
    const out = try a.alloc(u8, len);
    for (out) |*c| c.* = if (r.uintLessThan(u8, 6) == 0) ' ' else 'a' + r.uintLessThan(u8, 26);
    return out;
}

fn join(a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    return std.mem.concat(a, u8, parts);
}

/// Writes `rows` in a database, forks the computer that holds it, and reads them back: the law holds,
/// and no part of a secret is anywhere in the file.
fn expectFork(a: std.mem.Allocator, shape: Shape, rows: []const []const u8, stale: []const u8, secrets: *const Secrets) !void {
    const db = try (try Db.make(a, shape, rows, stale)).bytes();
    const was = try Reader.read(a, db);
    if (shape.deleted == 0) {
        try testing.expectEqual(rows.len, was.rows.items.len);
        for (rows, was.rows.items) |w, r| try testing.expect(std.mem.eql(u8, w, r));
    }
    _ = try fork(db);
    const is = try Reader.read(a, db);
    try expectLaw(a, was.rows.items, is.rows.items);
    try secrets.expectGone(db);
}

test "a table of keys reads in the fork, row for row" {
    for ([_][]const u8{ "ghp_", "sk-proj-", "sk-ant-api03-", "xoxb-", "ya29." }) |prefix| for ([_]usize{ 200, 3 }) |count| {
        errdefer std.debug.print("{d} rows of {s}\n", .{ count, prefix });
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(count);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        var rows: std.ArrayList([]const u8) = .empty;
        for (0..count) |i| try rows.append(a, try record(a, &.{ .nothing, .{ .text = try words(a, r, 3 + i % 9) }, .{ .text = try secrets.token(prefix) } }));
        try expectFork(a, .{}, rows.items, "", &secrets);
    };
}

test "what stands beside a token in a row stays" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(2);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    var rows: std.ArrayList([]const u8) = .empty;
    // The mail address of a table of accounts, and the time of a message that ends in a token: from
    // 2021 to 2034 its first byte is a letter.
    for (0..200) |_| try rows.append(a, try record(a, &.{ .nothing, .{ .text = try secrets.token("ghp_") }, .{ .text = try join(a, &.{ try words(a, r, 8), "@mail.example" }) } }));
    for (0..200) |i| try rows.append(a, try record(a, &.{ .nothing, .{ .text = try join(a, &.{ try words(a, r, 20 + i * 13), " ", try secrets.token("ghp_") }) }, .{ .number = @intCast(1797900000 + i) } }));
    try expectFork(a, .{}, rows.items, "", &secrets);
}

test "an index of titles is in order in the fork when one starts with a token, and says what its table says" {
    for ([_]u32{ 512, 4096 }) |page| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(page);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        // One title starts with a token; those around it start with other words, and with less and
        // more than a page of an index keeps.
        const token = try secrets.token("ghp_");
        var titles: std.ArrayList([]const u8) = .empty;
        for (0..60) |i| try titles.append(a, try join(a, &.{ &.{@as(u8, @intCast('A' + i))}, try words(a, r, 5 + i * 11) }));
        try titles.append(a, try join(a, &.{ token, " what is this ", try words(a, r, 700) }));
        std.mem.sort([]const u8, titles.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        var rows: std.ArrayList([]const u8) = .empty;
        var entries: std.ArrayList([]const u8) = .empty;
        for (titles.items, 1..) |t, n| {
            try rows.append(a, try record(a, &.{ .nothing, .{ .text = t } }));
            try entries.append(a, try record(a, &.{ .{ .text = t }, .{ .number = @intCast(n) } }));
        }
        var in_table: std.ArrayList([]const u8) = .empty;
        var in_index: std.ArrayList([]const u8) = .empty;
        for ([_]*std.ArrayList([]const u8){ &in_table, &in_index }, [_][]const []const u8{ rows.items, entries.items }, [_]usize{ 1, 0 }, [_]bool{ false, true }) |out, of, column, index| {
            const db = try (try Db.make(a, .{ .page = page, .index = index }, of, "")).bytes();
            _ = try fork(db);
            try secrets.expectGone(db);
            for ((try Reader.read(a, db)).rows.items) |row| try out.append(a, (try split(a, row))[column].bytes);
            // A second scrub finds nothing to do.
            try testing.expectEqual(0, try fork(db));
        }
        // The reader goes over an index by its pages, and its inner entries come first or last.
        try testing.expectEqual(titles.items.len, in_index.items.len);
        const stars = "ghp_" ++ @as([36]u8, @splat('*')) ++ " what is this ";
        var found: usize = 0;
        for (in_table.items, titles.items) |is, was| {
            if (std.mem.startsWith(u8, was, token)) {
                try testing.expect(std.mem.startsWith(u8, is, stars));
                try testing.expectEqualStrings(was[token.len..], is[token.len..]);
                found += 1;
            } else try testing.expectEqualStrings(was, is);
        }
        try testing.expectEqual(1, found);
        for (in_index.items, 0..) |t, i| {
            if (i > 0) try testing.expect(std.mem.lessThan(u8, in_index.items[i - 1], t));
        }
        for (in_table.items, in_index.items) |t, i| try testing.expectEqualStrings(t, i);
    }
}

test "a text is one text wherever a page cuts it" {
    const Kept = struct { page: u32, keep: u8 };
    for ([_]Kept{ .{ .page = 512, .keep = 0 }, .{ .page = 512, .keep = 8 }, .{ .page = 512, .keep = 32 }, .{ .page = 1024, .keep = 0 }, .{ .page = 4096, .keep = 0 }, .{ .page = 4096, .keep = 32 }, .{ .page = 65536, .keep = 8 } }) |k| {
        for ([_]Shape{ .{}, .{ .index = true }, .{ .maps = true } }) |form| for (0..4) |kind| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var prng = std.Random.DefaultPrng.init(k.page + kind);
            var secrets: Secrets = .{ .a = a, .r = prng.random() };
            var shape = form;
            shape.page = k.page;
            shape.keep = k.keep;
            const db: Db = .{ .a = a, .shape = shape, .usable = k.page - k.keep };
            // The end of what the row's own page keeps, and the end of the next page of the row.
            for (0..2) |cut_page| {
                var rows: std.ArrayList([]const u8) = .empty;
                const first = try secretOf(&secrets, kind);
                const step: usize = if (kind == 0) 1 else if (k.page < 65536) 7 else 97;
                var cut: usize = 1;
                while (cut < first.len) : (cut += step) {
                    const secret = if (cut == 1) first else try secretOf(&secrets, kind);
                    // Its length says how much the first page keeps, so it stays the same as the
                    // secret moves.
                    const len = 2 * db.usable + 2 * first.len + 40;
                    const text = try words(a, prng.random(), len);
                    const row = try record(a, &.{ .nothing, .{ .text = text }, .{ .number = 1797900000 } });
                    const from = row.len - 4 - len;
                    const edge = db.local(row.len) + cut_page * (db.usable - 4);
                    if (edge < from + cut + 1) continue;
                    const at = edge - cut;
                    @memcpy(row[at..][0..secret.len], secret);
                    row[at - 1] = ' ';
                    row[at + secret.len] = ' ';
                    try rows.append(a, row);
                }
                // An index of no more rows than one page above its leaves holds.
                while (rows.items.len > 40) {
                    const last = rows.items[rows.items.len - 40 ..];
                    try expectFork(a, shape, last, "", &secrets);
                    rows.items.len -= 40;
                }
                try expectFork(a, shape, rows.items, "", &secrets);
            }
        };
    }
}

/// A token, or a key of the size of one of RSA's, of ECDSA's or of Ed25519's.
fn secretOf(secrets: *Secrets, kind: usize) ![]const u8 {
    return switch (kind) {
        0 => secrets.token("github_pat_"),
        1 => secrets.key(26, "\n"),
        2 => secrets.key(3, "\\n"),
        else => secrets.key(2, "\n"),
    };
}

test "what a database does not use is emptied when it held a secret, and one with no sign of a secret is not written" {
    for ([_]u32{ 512, 4096 }) |page| for ([_]bool{ false, true }) |holds| for ([_]bool{ false, true }) |maps| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(page);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        var rows: std.ArrayList([]const u8) = .empty;
        // Rows that go on in other pages: those deleted leave theirs free, with all they held.
        for (0..40) |i| {
            const secret = if (!holds) "nothing" else if (i % 2 == 0) try secrets.key(26, "\n") else try secrets.token("gho_");
            try rows.append(a, try record(a, &.{ .nothing, .{ .text = try join(a, &.{ try words(a, r, r.uintLessThan(usize, 3 * page)), " ", secret, " ", try words(a, r, 30) }) } }));
        }
        // What the pages held before: the middle of a key.
        const stale = if (holds) (try secrets.key(8, "\n"))[60..400] else "a row of before! ";
        const shape: Shape = .{ .page = page, .maps = maps, .deleted = 3, .spare = 30 };
        try expectFork(a, shape, rows.items, stale, &secrets);
        const db = try (try Db.make(a, shape, rows.items, stale)).bytes();
        const wrote = try fork(db);
        if (!holds) try testing.expectEqual(0, wrote);
        // A second fork finds nothing.
        try testing.expectEqual(0, try fork(db));
    };
}

test "a token cut inside its prefix in a page that nothing uses goes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (1..4) |cut| {
        var prng = std.Random.DefaultPrng.init(cut);
        var secrets: Secrets = .{ .a = a, .r = prng.random() };
        const token = try secrets.token("ghp_");
        const rows = [_][]const u8{try record(a, &.{ .nothing, .{ .text = "hello" } })};
        const made = try Db.make(a, .{ .spare = 4 }, &rows, "");
        const db = try made.bytes();
        // Two pages that a deleted row went on in.
        const one = made.pool_was[0];
        const two = made.pool_was[1];
        const p = db[(one - 1) * 4096 ..][0..4096];
        const q = db[(two - 1) * 4096 ..][0..4096];
        put32(p, 0, two);
        @memcpy(p[4096 - cut ..], token[0..cut]);
        put32(q, 0, 0);
        @memcpy(q[4..][0 .. token.len - cut], token[cut..]);
        _ = try fork(db);
        try secrets.expectGone(db);
        try testing.expect(std.mem.allEqual(u8, p[4096 - cut ..], 0));
        try testing.expectEqual(1, (try Reader.read(a, db)).rows.items.len);
    }
}

test "a row whose header is wrong hides nothing on its further pages" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    const row = try record(a, &.{ .nothing, .{ .text = try join(a, &.{ try words(a, r, 6000), " ", try secrets.token("ghp_"), " ", try words(a, r, 3000) }) } });
    // It says that its header is longer than itself, that a value goes past its end, and that its
    // header goes on over two pages, where its text is.
    for ([_][3]u8{ .{ 0xFF, 0xFF, 0x7F }, .{ 0x04, 0x00, 0xFF }, .{ 0xA7, 0x08, 0x00 } }) |wrong| {
        const bad = try a.dupe(u8, row);
        @memcpy(bad[0..3], &wrong);
        const db = try (try Db.make(a, .{}, &.{bad}, "")).bytes();
        _ = try fork(db);
        try secrets.expectGone(db);
        try testing.expectEqual(1, (try Reader.read(a, db)).rows.items.len);
    }
}

/// The states of a database that grows by some rows at a time, each with a secret, up to `count` rows.
pub fn growing(a: std.mem.Allocator, r: std.Random, secrets: *Secrets, shape: Shape, count: usize, step: usize) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    for (0..count) |i| {
        const secret = if (i % 5 == 0) try secrets.key(12, "\\n") else try secrets.token("sk-proj-");
        const before = r.uintLessThan(usize, 2 * shape.page);
        try rows.append(a, try record(a, &.{ .nothing, .{ .text = try join(a, &.{ try words(a, r, before), " ", secret, " ", try words(a, r, 9) }) }, .{ .number = @intCast(1797900000 + i) } }));
        if ((i + 1) % step == 0) try out.append(a, try (try Db.make(a, shape, rows.items, "")).bytes());
    }
    return out.items;
}

test "a log keeps every commit" {
    for ([_]u32{ 512, 4096 }) |page| for ([_]bool{ false, true }) |big| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(page);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const states = try growing(a, r, &secrets, .{ .page = page }, 40, 5);
        var wal = try Log.start(a, page, big, 1000);
        for (states[1..6], states[0..5]) |is, was| try wal.commit(was, is, true);
        // A commit that was not finished, and behind it one of the log as it was before it started
        // anew, whose frames held then.
        try wal.commit(states[5], states[6], false);
        var old = try Log.start(a, page, big, 999);
        for (states[1..], states[0 .. states.len - 1]) |is, was| try old.commit(was, is, true);
        const behind = try join(a, &.{ wal.out.items, old.out.items[wal.out.items.len..] });
        try expectLogFork(a, states[0], behind, 5, &secrets);
        // The same with no more than one frame of the old wal, not whole.
        try expectLogFork(a, states[0], behind[0 .. wal.out.items.len + page / 2], 5, &secrets);
    };
}

test "a row in the log whose text goes on in the database is one text" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // A token, and a key whose lines the page cuts.
    for ([_]usize{ 1, 2, 3, 8, 20, 30, 50, 100, 200, 333 }) |cut| {
        var prng = std.Random.DefaultPrng.init(cut);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const row = try record(a, &.{ .nothing, .{ .text = try words(a, r, 6000) } });
        const secret = if (cut < 30) try secrets.token("ghp_") else try secrets.key(6, "\n");
        const db: Db = .{ .a = a, .shape = .{}, .usable = 4096 };
        @memcpy(row[db.local(row.len) - cut ..][0..secret.len], secret);
        const was = try (try Db.make(a, .{ .spare = 9 }, &.{row}, "")).bytes();
        // One more row beside it: its own page is new, and the one it goes on in is not.
        const is = try (try Db.make(a, .{ .spare = 9 }, &.{ row, try record(a, &.{ .nothing, .{ .text = "hello" } }) }, "")).bytes();
        var wal = try Log.start(a, 4096, false, 5);
        try wal.commit(was, is, true);
        try testing.expectEqual(32 + 24 + 4096, wal.out.items.len);
        try expectLogFork(a, was, wal.out.items, 1, &secrets);
    }
}

test "a page map that lives in the log is still one, and so is one of a database that a commit made shorter" {
    for ([_]u32{ 512, 4096 }) |page| for ([_]bool{ false, true }) |shorter| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(page);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const states = try growing(a, r, &secrets, .{ .page = page, .maps = true }, 40, 20);
        const was, const is = if (shorter) .{ states[1], states[0] } else .{ states[0], states[1] };
        if (page == 512) try testing.expect(states[0].len < states[1].len);
        var wal = try Log.start(a, page, false, 5);
        try wal.commit(was, is, true);
        try expectLogFork(a, was, wal.out.items, 1, &secrets);
        // Every map is as it was.
        const before = try through(a, was, wal.out.items);
        const new = try a.dupe(u8, was);
        try forkLog(new, wal.out.items);
        const after = try through(a, new, wal.out.items);
        const each = page / 5 + 1;
        var p: usize = 2;
        while (p * page <= before.bytes.len) : (p += each) try testing.expect(std.mem.eql(u8, before.bytes[(p - 1) * page ..][0..page], after.bytes[(p - 1) * page ..][0..page]));
    };
}

test "a log that found no database keeps every commit" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(8);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    // Twenty states of a table of tokens, whose first page never changes; the text behind a token is
    // no part of one.
    var states: std.ArrayList([]const u8) = .empty;
    for (0..20) |_| {
        var rows: std.ArrayList([]const u8) = .empty;
        for (0..20) |_| try rows.append(a, try record(a, &.{ .nothing, .{ .text = try join(a, &.{ "say ", try secrets.token("ghp_"), "                " }) } }));
        try states.append(a, try (try Db.make(a, .{}, rows.items, "")).bytes());
    }
    var wal = try Log.start(a, 4096, false, 5);
    for (states.items[1..], states.items[0..19]) |is, was| try wal.commit(was, is, true);
    for (0..(wal.out.items.len - 32) / 4120) |k| try testing.expect(get32(wal.out.items, 32 + k * 4120) != 1);
    const was = try through(a, states.items[0], wal.out.items);
    try testing.expectEqual(19, was.commits);
    try forkLog(null, wal.out.items);
    const is = try through(a, states.items[0], wal.out.items);
    try testing.expectEqual(19, is.commits);
    try expectLaw(a, (try Reader.read(a, was.bytes)).rows.items, (try Reader.read(a, is.bytes)).rows.items);
    try secrets.expectGone(wal.out.items);
}

test "a log that holds the first page but found no database keeps every commit and every row" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(9);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    const states = try growing(a, r, &secrets, .{}, 40, 5);
    var wal = try Log.start(a, 4096, true, 5);
    for (states[1..], states[0 .. states.len - 1]) |is, was| try wal.commit(was, is, true);
    try testing.expectEqual(1, get32(wal.out.items, 32));
    const was = try through(a, states[0], wal.out.items);
    try forkLog(null, wal.out.items);
    const is = try through(a, states[0], wal.out.items);
    try testing.expectEqual(was.commits, is.commits);
    const rows = (try Reader.read(a, was.bytes)).rows.items;
    const new = (try Reader.read(a, is.bytes)).rows.items;
    try testing.expectEqual(rows.len, new.len);
    // The time behind each text is there.
    for (rows, new) |x, y| try testing.expect(std.mem.eql(u8, x[x.len - 4 ..], y[y.len - 4 ..]));
}

test "a journal puts back every page" {
    for ([_]u32{ 512, 4096 }) |page| for ([_]u32{ 0, 7 }) |each| for ([_]bool{ false, true }) |maps| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(page + each);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const states = try growing(a, r, &secrets, .{ .page = page, .maps = maps }, 40, 10);
        // A change that was cut short: its new pages are in the file, and the old ones in the journal.
        for ([_][2]usize{ .{ 1, 3 }, .{ 3, 1 } }) |change| {
            const was = states[change[0]];
            const db = try a.dupe(u8, states[change[1]]);
            const journal = try journalOf(a, page, was, db, each);
            const before = try putBack(a, db, journal);
            if (db.len >= was.len) try testing.expect(std.mem.eql(u8, was, before.bytes));
            try forkJournal(db, journal);
            const after = try putBack(a, db, journal);
            try testing.expectEqual(before.pages, after.pages);
            try expectLaw(a, (try Reader.read(a, before.bytes)).rows.items, (try Reader.read(a, after.bytes)).rows.items);
            try secrets.expectGone(db);
            try secrets.expectGone(journal);
        }
    };
}

test "a journal that SQLite is done with is emptied when it held a secret, or the database did" {
    for (0..3) |case| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(case);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const states = try growing(a, r, &secrets, .{}, 20, 10);
        const db = try a.dupe(u8, states[1]);
        const journal = try journalOf(a, 4096, states[0], db, 0);
        @memset(journal[0..28], 0);
        if (case > 0) {
            // A token cut inside its prefix, or a key inside its header, and nothing else.
            const clean = try (try Db.make(a, .{}, &.{try record(a, &.{ .nothing, .{ .text = "hello" } })}, "")).bytes();
            const secret = if (case == 1) try secrets.token("ghp_") else try secrets.key(9, "\n");
            const cut: usize = if (case == 1) 2 else 9;
            const old = try a.alloc(u8, 9000);
            for (old) |*c| c.* = ' ';
            put32(old, 600, 1);
            put32(old, 604, 2);
            put32(old, 604 + 4096 + 4, 2);
            put32(old, 604 + 4096 + 8, 0);
            @memcpy(old[604 + 4096 - cut ..][0..cut], secret[0..cut]);
            @memcpy(old[604 + 4096 + 12 ..][0 .. secret.len - cut], secret[cut..]);
            @memset(old[0..512], 0);
            const db_was = try a.dupe(u8, clean);
            try forkJournal(clean, old);
            try testing.expect(std.mem.eql(u8, db_was, clean));
            try secrets.expectGone(old);
            continue;
        }
        try forkJournal(db, journal);
        try expectLaw(a, (try Reader.read(a, states[1])).rows.items, (try Reader.read(a, db)).rows.items);
        try secrets.expectGone(db);
        try secrets.expectGone(journal);
    }
}

test "a change of the size of the pages that was cut short is put back" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    const was = (try growing(a, r, &secrets, .{ .page = 1024 }, 30, 30))[0];
    // `VACUUM` writes the whole database anew, and stopped after some pages of 4096.
    const new = (try growing(a, r, &secrets, .{ .page = 4096 }, 30, 30))[0];
    const db = try a.dupe(u8, was);
    @memcpy(db[0 .. 8 * 4096], new[0 .. 8 * 4096]);
    const journal = try journalOf(a, 1024, was, db, 0);
    const before = try putBack(a, db, journal);
    try testing.expect(std.mem.eql(u8, was, before.bytes));
    try forkJournal(db, journal);
    const after = try putBack(a, db, journal);
    try testing.expectEqual(before.pages, after.pages);
    try expectLaw(a, (try Reader.read(a, was)).rows.items, (try Reader.read(a, after.bytes)).rows.items);
}

/// `journal` with the name behind it of the file that joins the changes of many databases.
fn joined(a: std.mem.Allocator, page: u32, journal: []const u8) !struct { bytes: []u8, end: []const u8 } {
    const name = "/root/state.db-mj01234567";
    const end = try a.alloc(u8, 4 + name.len + 16);
    put32(end, 0, (1 << 30) / page + 1);
    @memcpy(end[4..][0..name.len], name);
    var sum: u32 = 0;
    for (name) |c| sum += c;
    put32(end, 4 + name.len, name.len);
    put32(end, 8 + name.len, sum);
    @memcpy(end[12 + name.len ..], &[8]u8{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 });
    return .{ .bytes = try join(a, &.{ journal, end }), .end = end };
}

/// Forks a computer with the database `is` and the journal of its change from `was`, which is one over many
/// databases: what is read is held to the law when the change holds and when it is put back, and
/// no part of a secret is in either file.
fn expectJoinedFork(a: std.mem.Allocator, page: u32, was: []const u8, is: []const u8, secrets: *const Secrets) !void {
    const db = try a.dupe(u8, is);
    const journal = (try joined(a, page, try journalOf(a, page, was, is, 0))).bytes;
    try testing.expect(std.mem.eql(u8, was, (try putBack(a, db, journal)).bytes));
    try forkJournal(db, journal);
    try expectLaw(a, (try Reader.read(a, is)).rows.items, (try Reader.read(a, db)).rows.items);
    try expectLaw(a, (try Reader.read(a, was)).rows.items, (try Reader.read(a, (try putBack(a, db, journal)).bytes)).rows.items);
    try secrets.expectGone(db);
    try secrets.expectGone(journal);
}

test "the name at the end of a journal, which joins the changes of many databases, stays" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    const states = try growing(a, r, &secrets, .{}, 20, 10);
    const db = try a.dupe(u8, states[1]);
    const journal = try joined(a, 4096, try journalOf(a, 4096, states[0], db, 0));
    try forkJournal(db, journal.bytes);
    try testing.expect(std.mem.endsWith(u8, journal.bytes, journal.end));
    // Without the journal it names, the change holds.
    try expectLaw(a, (try Reader.read(a, states[1])).rows.items, (try Reader.read(a, db)).rows.items);
    try secrets.expectGone(journal.bytes);
}

test "a row whose own page did not change goes on in the pages of both states" {
    for ([_]u32{ 512, 4096 }) |page| for (0..6) |case| {
        errdefer std.debug.print("pages of {}, case {}\n", .{ page, case });
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(case);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        // A secret in a row of its own; in some the long text holds one that a page cuts.
        const own = if (case % 2 == 0) try secrets.token("ghp_") else try secrets.key(9, "\n");
        const text = try words(a, r, 14000);
        const usable = page - 4;
        const cut = 13000 - (13000 - try firstPart(page, try record(a, &.{ .nothing, .{ .text = text } }))) % usable;
        if (case > 1) {
            const cuts = if (case < 4) try secrets.token("sk-ant-api03-") else try secrets.key(5, "\n");
            @memcpy(text[cut - 20 ..][0..cuts.len], cuts);
        }
        const new = try a.dupe(u8, text);
        // SQLite writes only the pages that differ of a row that stays as long as it was.
        @memcpy(new[cut + usable - 80 ..][0..10], "0123456789");
        const first = try record(a, &.{ .nothing, .{ .text = own } });
        const was = try (try Db.make(a, .{ .page = page, .spare = 3 }, &.{ first, try record(a, &.{ .nothing, .{ .text = text } }) }, "")).bytes();
        const is = try (try Db.make(a, .{ .page = page, .spare = 3 }, &.{ first, try record(a, &.{ .nothing, .{ .text = new } }) }, "")).bytes();
        var wal = try Log.start(a, page, false, 5);
        try wal.commit(was, is, true);
        try testing.expectEqual(32 + 24 + page, wal.out.items.len);
        try expectLogFork(a, was, wal.out.items, 1, &secrets);
        try expectJoinedFork(a, page, was, is, &secrets);
    };
}

/// How many bytes of the text of `row`, its last value, its own page holds.
fn firstPart(page: u32, row: []const u8) !usize {
    const db: Db = .{ .a = gpa, .shape = .{ .page = page }, .usable = page };
    var at: usize = 0;
    return db.local(row.len) - @as(usize, @intCast(try readVarint(row, &at)));
}

test "a page that holds the numbers of free ones in one state keeps them when it is only free in the other" {
    for ([_]u32{ 512, 4096 }) |page| for ([_]bool{ false, true }) |in_log| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(page);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const row = try record(a, &.{ .nothing, .{ .text = try secrets.key(9, "\n") } });
        const old = (try secrets.key(8, "\n"))[60..400];
        const one = try (try Db.make(a, .{ .page = page, .spare = 9 }, &.{row}, old)).bytes();
        // The first of those numbers takes the place of the page that holds them, which is a free page
        // as any other then: SQLite writes nothing in it.
        const trunk = get32(one, 32);
        const from = one[(trunk - 1) * page ..][0..page];
        const leaf = get32(from, 8);
        const other = try a.dupe(u8, one);
        put32(other, 32, leaf);
        const to = other[(leaf - 1) * page ..][0..page];
        @memcpy(to[0 .. 8 + 4 * get32(from, 4)], from[0 .. 8 + 4 * get32(from, 4)]);
        put32(to, 8, trunk);
        if (in_log) {
            var wal = try Log.start(a, page, false, 5);
            try wal.commit(one, other, true);
            try testing.expectEqual(32 + 2 * (24 + page), wal.out.items.len);
            try expectLogFork(a, one, wal.out.items, 1, &secrets);
        } else try expectJoinedFork(a, page, other, one, &secrets);
    };
}

test "what a journal that is kept held before goes from between its parts when it was a part of a key" {
    for ([_]u32{ 512, 4096 }) |page| for ([_]bool{ false, true }) |empty_part| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(page);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const states = try growing(a, r, &secrets, .{ .page = page }, 40, 10);
        const old = (try secrets.key(30, "\n"))[40..1900];
        const db = try a.dupe(u8, states[3]);
        var journal = try journalOf(a, page, states[1], db, 3);
        // With `journal_mode=persist` SQLite writes over the file as it is, and each part starts at a
        // multiple of the sector.
        var at: usize = 0;
        var gaps: usize = 0;
        while (at < journal.len) {
            const end = at + 512 + get32(journal, at + 8) * (page + 8);
            at = @min(std.mem.alignForward(usize, end, 512), journal.len);
            for (journal[end..at], 0..) |*c, i| c.* = old[i % old.len];
            gaps += @intFromBool(at > end);
        }
        try testing.expect(gaps > 3);
        if (empty_part) {
            // A part with no image: SQLite goes on with the next.
            const head = try a.dupe(u8, journal[0..512]);
            put32(head, 8, 0);
            journal = try join(a, &.{ head, journal });
        }
        const before = try putBack(a, db, journal);
        try testing.expect(std.mem.eql(u8, states[1], before.bytes));
        try forkJournal(db, journal);
        const after = try putBack(a, db, journal);
        try testing.expectEqual(before.pages, after.pages);
        try expectLaw(a, (try Reader.read(a, before.bytes)).rows.items, (try Reader.read(a, after.bytes)).rows.items);
        try secrets.expectGone(db);
        try secrets.expectGone(journal);
    };
}

test "a journal whose database is not on the disk keeps every page and every row" {
    for (0..4) |seed| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const states = try growing(a, r, &secrets, .{}, 40, 10);
        const journal = try journalOf(a, 4096, states[2], states[0], 7);
        const was = try putBack(a, states[0], journal);
        try forkJournal(null, journal);
        const is = try putBack(a, states[0], journal);
        try testing.expectEqual(was.pages, is.pages);
        const rows = (try Reader.read(a, was.bytes)).rows.items;
        const new = (try Reader.read(a, is.bytes)).rows.items;
        try testing.expectEqual(rows.len, new.len);
        for (rows, new) |x, y| try testing.expect(std.mem.eql(u8, x[x.len - 4 ..], y[y.len - 4 ..]));
        try secrets.expectGone(journal);
    }
}

test "a forged database ends the scrub and writes in its own blocks only" {
    const Lie = enum { child_loop, chain_loop, one_cell, long_header, free_loop, free_count, map_loop, short_file, long_size, page_size };
    for (std.enums.values(Lie)) |lie| for ([_]u32{ 512, 4096 }) |page| for ([_]bool{ false, true }) |index| {
        errdefer std.debug.print("{t}, pages of {}, index {}\n", .{ lie, page, index });
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(@backingInt(lie));
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        var rows: std.ArrayList([]const u8) = .empty;
        var some: [60][]const u8 = undefined;
        const known = some[0..if (index) 12 else 60];
        for (known, 0..) |*token, i| {
            token.* = try secrets.token("ghp_");
            try rows.append(a, try record(a, &.{ .nothing, .{ .text = try join(a, &.{ try words(a, r, r.uintLessThan(usize, 3 * page)), " ", token.*, " " }) }, .{ .number = @intCast(i) } }));
        }
        var db = try (try Db.make(a, .{ .page = page, .maps = true, .index = index, .spare = 20 }, rows.items, "")).bytes();
        const pages = db.len / page;
        for (1..pages) |p| {
            const b = db[p * page ..][0..page];
            switch (lie) {
                // Every interior page has itself as each of its children, or the root of all.
                .child_loop => if (b[0] == 2 or b[0] == 5) {
                    for (0..get16(b, 3)) |i| put32(b, @min(get16(b, 12 + 2 * i), page - 4), if (i % 2 == 0) @intCast(p + 1) else 2);
                    put32(b, 8, @intCast(p + 1));
                },
                // Every page is a further page of a text, and leads to itself or the one before.
                .chain_loop => if (b[0] == 0) put32(b, 0, @intCast(p + p % 2)),
                .one_cell => if (b[0] == 13 or b[0] == 10) {
                    const n = (page - 8) / 4;
                    put16(b, 3, n);
                    const at = get16(b, 8);
                    for (0..n) |i| put16(b, 8 + 2 * i, at);
                },
                .long_header => if (b[0] == 13) {
                    for (0..get16(b, 3)) |i| {
                        const at = get16(b, 8 + 2 * i);
                        @memset(b[at..@min(at + 40, page)], 0xFF);
                    }
                },
                .short_file => if (p == 1) {
                    db = db[0 .. db.len / 3 + 7];
                    break;
                },
                .free_loop, .free_count, .map_loop, .long_size, .page_size => {},
            }
        }
        switch (lie) {
            .free_loop => {
                const trunk = get32(db, 32);
                put32(db, (trunk - 1) * page, trunk);
                for (0..page / 4 - 2) |i| put32(db, (trunk - 1) * page + 8 + 4 * i, trunk);
                put32(db, (trunk - 1) * page + 4, @intCast(page / 4 - 2));
            },
            .free_count => {
                put32(db, 36, 0xFFFFFFFF);
                put32(db, (get32(db, 32) - 1) * page + 4, 0xFFFFFFFF);
            },
            .map_loop => for (db[page..][0..page], 0..) |*b, i| {
                b.* = if (i % 5 == 0) 5 else if (i % 5 == 4) 2 else 0;
            },
            .long_size => {
                put32(db, 28, 0xFFFFFFFF);
                put32(db, 32, 0xFFFFFFFE);
            },
            .page_size => put16(db, 16, 1),
            else => {},
        }
        var disk = try Disk.make(a, db.len + 40 * block_size);
        const at = try disk.add("state.db", db);
        const beside = try a.alloc(u8, 30 * block_size);
        for (beside, 0..) |*c, i| c.* = letters[(i * 7 + i / 61) % letters.len];
        const other = try a.dupe(u8, beside);
        const other_at = try disk.add("notes.txt", beside);
        _ = try disk.fork();
        const is = try a.dupe(u8, db);
        disk.get(at, is);
        for (db, is) |x, y| try testing.expect(x == y or y == 0 or y == '*');
        disk.get(other_at, other);
        try testing.expect(std.mem.eql(u8, beside, other));
        // A text whose pages lead elsewhere is in pieces, and so is a token that lay over two of them.
        for (known) |token| try testing.expect(std.mem.find(u8, is, token) == null);
    };
}

test "a scrub that meets a call that fails says so, whatever it was reading" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(6);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    const states = try growing(a, r, &secrets, .{ .page = 512 }, 10, 5);
    var wal = try Log.start(a, 512, true, 5);
    try wal.commit(states[0], states[1], true);
    var disk = try Disk.make(a, states[0].len + wal.out.items.len);
    _ = try disk.add("state.db", states[0]);
    _ = try disk.add("state.db-wal", wal.out.items);
    image.sealAll(disk.bytes);
    for (1..100_000) |call| {
        var sim = io_mod.SimStorageIo.init(gpa, 1);
        defer sim.deinit();
        const s = sim.storage();
        const h = try s.create("fork.tmp", true);
        defer s.close(h);
        try s.pwrite(h, disk.bytes, 0);
        sim.fault = .{ .at = sim.calls + call, .effect = .no_space };
        const done = scrub.scrub(gpa, s, h, &prefixes);
        if (!sim.struck) {
            try testing.expect(call > 20);
            return done;
        }
        if (done) |_| return error.TestUnexpectedResult else |_| {}
    }
    return error.TestUnexpectedResult;
}

test "a journal that SQLite has not flushed yet, which nothing reads, is emptied after a secret" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    const states = try growing(a, r, &secrets, .{ .page = 512 }, 40, 10);
    const db = try a.dupe(u8, states[3]);
    const journal = try journalOf(a, 512, states[3], states[0], 0);
    // It writes the start bytes and the number of images once all of them are on the disk.
    @memset(journal[0..12], 0);
    try forkJournal(db, journal);
    try expectLaw(a, (try Reader.read(a, states[3])).rows.items, (try Reader.read(a, db)).rows.items);
    try secrets.expectGone(db);
    try secrets.expectGone(journal);
}

test "the pages of a change that was half written, which the journal takes back, hold no part of a key" {
    for (0..12) |seed| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const page: u32 = if (seed % 2 == 0) 512 else 4096;
        const states = try growing(a, r, &secrets, .{ .page = page, .spare = 6 }, 60, 20);
        const was = states[0];
        const db = try a.dupe(u8, states[2]);
        const journal = try journalOf(a, page, was, db, 0);
        // Some of its pages were not in the file yet: what they go on in is another text, or nothing.
        for (1..db.len / page) |i| if (r.boolean()) {
            const at = i * page;
            if (at < was.len) @memcpy(db[at..][0..page], was[at..][0..page]) else @memset(db[at..][0..page], 0);
        };
        try forkJournal(db, journal);
        const after = try putBack(a, db, journal);
        try expectLaw(a, (try Reader.read(a, was)).rows.items, (try Reader.read(a, after.bytes)).rows.items);
        try secrets.expectGone(db);
        try secrets.expectGone(journal);
    }
}

test "a database whose file and log leave other bytes of a page free ends the scrub" {
    for ([_][2]u8{ .{ 0, 24 }, .{ 24, 0 } }) |keep| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(5);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        // `VACUUM` can write the database anew with other bytes left at the end of each page.
        const was = (try growing(a, r, &secrets, .{ .keep = keep[0] }, 20, 20))[0];
        const is = (try growing(a, r, &secrets, .{ .keep = keep[1] }, 30, 30))[0];
        var wal = try Log.start(a, 4096, true, 5);
        try wal.commit(was, is, true);
        try expectLogFork(a, was, wal.out.items, 1, &secrets);
    }
}

/// The first page of a database of `pages` pages with no table, which leaves `keep` bytes at the end of
/// each and whose list of free pages starts at page 2.
fn firstPage(a: std.mem.Allocator, page: u32, keep: u8, pages: u32) ![]u8 {
    const one = (try Db.make(a, .{ .page = page, .keep = keep }, &.{}, "")).at(1);
    put32(one, 28, pages);
    put32(one, 32, 2);
    return one;
}

test "a page of a state that leaves fewer bytes at the end of it than the other is as long as its own state says" {
    for ([_]bool{ false, true }) |in_log| for ([_]u32{ 512, 4096 }) |page| for ([_][2]u8{ .{ 0, 32 }, .{ 32, 0 } }) |keep| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // In the file, page 2 is full of the numbers of free pages; in the other state it is another.
        const two = try a.alloc(u8, page);
        @memset(two, 0);
        const numbers = (page - keep[0]) / 4 - 2;
        put32(two, 4, numbers);
        for (0..numbers) |i| put32(two, 8 + 4 * i, 3);
        const other = try a.alloc(u8, page);
        @memset(other, 0);
        const db = try join(a, &.{ try firstPage(a, page, keep[0], 2), two });
        const beside = try join(a, &.{ try firstPage(a, page, keep[1], 2), other });
        if (in_log) {
            var wal = try Log.start(a, page, false, 5);
            try wal.commit(db, beside, true);
            try testing.expectEqual(32 + 2 * (24 + page), wal.out.items.len);
            try forkLog(db, wal.out.items);
        } else try forkJournal(db, try journalOf(a, page, beside, db, 0));
        try testing.expect(std.mem.eql(u8, two, db[page..]));
    };
}

test "a token in the bytes that a page leaves at its end goes, whatever the other state leaves there" {
    for ([_]bool{ false, true }) |in_log| for ([_]u8{ 0, 32 }) |keep| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(3);
        const r = prng.random();
        var secrets: Secrets = .{ .a = a, .r = r };
        const row = try record(a, &.{ .nothing, .{ .text = try words(a, r, 300) } });
        const db = try (try Db.make(a, .{ .keep = 32 }, &.{row}, "")).bytes();
        const other = try (try Db.make(a, .{ .keep = keep }, &.{ row, row }, "")).bytes();
        // On the page of the row, which the other state has another of.
        const token = (try secrets.token("ghp_"))[0..30];
        @memcpy(db[3 * 4096 - 31 ..][0..token.len], token);
        if (in_log) {
            var wal = try Log.start(a, 4096, false, 5);
            try wal.commit(db, other, true);
            try forkLog(db, wal.out.items);
        } else try forkJournal(db, try journalOf(a, 4096, other, db, 0));
        try testing.expect(std.mem.find(u8, db, token[4..]) == null);
        // The file of a change that a journal takes back is no state by itself.
        if (in_log) try expectLaw(a, &.{row}, (try Reader.read(a, db)).rows.items);
    };
}

test "a scrub with no memory for a step of it says so and leaves nothing behind" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(6);
    const r = prng.random();
    var secrets: Secrets = .{ .a = a, .r = r };
    const states = try growing(a, r, &secrets, .{ .page = 512, .spare = 3 }, 10, 5);
    var wal = try Log.start(a, 512, true, 5);
    try wal.commit(states[0], states[1], true);
    var disk = try Disk.make(a, states[0].len + wal.out.items.len);
    _ = try disk.add("state.db", states[0]);
    _ = try disk.add("state.db-wal", wal.out.items);
    image.sealAll(disk.bytes);
    try testing.checkAllAllocationFailures(gpa, struct {
        fn of(short: std.mem.Allocator, bytes: []const u8) !void {
            var sim = io_mod.SimStorageIo.init(gpa, 1);
            defer sim.deinit();
            const st = sim.storage();
            const h = try st.create("fork.tmp", true);
            defer st.close(h);
            try st.pwrite(h, bytes, 0);
            try scrub.scrub(short, st, h, &prefixes);
        }
    }.of, .{disk.bytes});
}

test "a database whose size on the disk is a lie ends the scrub" {
    for ([_]u64{ std.math.maxInt(u64), std.math.maxInt(u64) - block_size + 1, std.math.maxInt(i64), 1 << 44, 1, 0 }) |size| {
        for ([_][]const u8{ "state.db", "state.db-wal", "state.db-journal" }) |lying| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var prng = std.Random.DefaultPrng.init(5);
            const r = prng.random();
            var secrets: Secrets = .{ .a = a, .r = r };
            const states = try growing(a, r, &secrets, .{}, 20, 10);
            var wal = try Log.start(a, 4096, true, 5);
            try wal.commit(states[0], states[1], true);
            const beside = if (std.mem.endsWith(u8, lying, "-journal")) try journalOf(a, 4096, states[1], states[0], 3) else wal.out.items;
            var disk = try Disk.make(a, states[0].len + beside.len);
            const names = [2][]const u8{ "state.db", if (std.mem.endsWith(u8, lying, "-journal")) lying else "state.db-wal" };
            for (names, [2][]const u8{ states[0], beside }) |name, file| {
                const ino = disk.ino;
                _ = try disk.add(name, file);
                if (!std.mem.eql(u8, name, lying)) continue;
                const inode = disk.bytes[image.itable_block * block_size + (ino - 1) * image.inode_size ..];
                std.mem.writeInt(u32, inode[4..8], @truncate(size), .little);
                std.mem.writeInt(u32, inode[108..112], @truncate(size >> 32), .little);
            }
            if (disk.fork()) |_| {} else |err| switch (err) {
                error.Extent, error.Unreadable, error.NotExt4 => {},
                else => return err,
            }
        }
    }
}

/// Appends a SQLite master-journal trailer holding `name` onto `journal`.
fn withMasterName(a: std.mem.Allocator, page: u32, journal: []const u8, name: []const u8) ![]u8 {
    const end = try a.alloc(u8, 4 + name.len + 16);
    put32(end, 0, (1 << 30) / page + 1);
    @memcpy(end[4..][0..name.len], name);
    var sum: u32 = 0;
    for (name) |c| sum +%= c;
    put32(end, 4 + name.len, @intCast(name.len));
    put32(end, 8 + name.len, sum);
    @memcpy(end[12 + name.len ..], &[8]u8{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 });
    return join(a, &.{ journal, end });
}

test "CRITICAL-1: token or PEM private key in rollback journal master-journal trailer is scrubbed" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tok = "ghp_0123456789abcdefghijABCDEFGHIJ012345";
    const pem_key = "-----BEGIN RSA PRIVATE KEY-----\n" ++
        "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n" ++
        "TUlJRXBRSUJBQUtD+/=\n" ++
        "-----END RSA PRIVATE KEY-----\n";
    for ([_][]const u8{ "/tmp/" ++ tok ++ "-mj01", pem_key }) |payload| {
        const was = try (try Db.make(a, .{}, &.{try record(a, &.{ .nothing, .{ .text = "before" } })}, "")).bytes();
        const is = try (try Db.make(a, .{}, &.{try record(a, &.{ .nothing, .{ .text = "after" } })}, "")).bytes();
        const db = try a.dupe(u8, is);
        const j = try withMasterName(a, 4096, try journalOf(a, 4096, was, is, 0), payload);
        try forkJournal(db, j);
        try testing.expect(std.mem.indexOf(u8, j, "0123456789abcdef") == null);
        try testing.expect(std.mem.indexOf(u8, j, "TUlJRXBRSUJBQUtD") == null);
    }
}

/// Builds a SQLite record packing `raw` into consecutive 8-byte INTEGER columns (serial type 6),
/// optionally preceded by `lead_text` (TEXT column) and followed by `tail_text` (TEXT column).
fn numericColumnsRecord(a: std.mem.Allocator, lead_text: ?[]const u8, raw: []const u8, tail_text: ?[]const u8) ![]u8 {
    std.debug.assert(raw.len % 8 == 0);
    const n_cols = raw.len / 8;
    var types: std.ArrayList(u8) = .empty;
    if (lead_text) |t| try addVarint(&types, a, 13 + 2 * t.len);
    for (0..n_cols) |_| try addVarint(&types, a, 6);
    if (tail_text) |t| try addVarint(&types, a, 13 + 2 * t.len);
    var head_len_bytes: usize = 1;
    if (types.items.len + 1 >= 128) head_len_bytes = 2;
    var out: std.ArrayList(u8) = .empty;
    try addVarint(&out, a, types.items.len + head_len_bytes);
    try out.appendSlice(a, types.items);
    if (lead_text) |t| try out.appendSlice(a, t);
    try out.appendSlice(a, raw);
    if (tail_text) |t| try out.appendSlice(a, t);
    return out.items;
}

test "CRITICAL-2a: token or PEM private key in contiguous 8-byte INTEGER columns or straddling text+numeric is scrubbed" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tok = "ghp_0123456789abcdefghijABCDEFGHIJ012345"; // 40 bytes = 5 x 8-byte INTEGER columns
    const pem_raw = "-----BEGIN RSA PRIVATE KEY-----\n" ++
        "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n" ++
        "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n" ++
        "-----END RSA PRIVATE KEY-----\n"; // 192 bytes = 24 x 8-byte INTEGER columns
    // Case 1: 5 consecutive 8-byte INTEGER columns spelling a GitHub token.
    {
        const row = try numericColumnsRecord(a, null, tok, null);
        const db = try (try Db.make(a, .{}, &.{row}, "")).bytes();
        _ = try fork(db);
        try testing.expect(std.mem.indexOf(u8, db, "0123456789abcdef") == null);
    }
    // Case 2: consecutive 8-byte INTEGER columns spelling a PEM private key.
    {
        const row = try numericColumnsRecord(a, null, pem_raw, null);
        const db = try (try Db.make(a, .{}, &.{row}, "")).bytes();
        _ = try fork(db);
        try testing.expect(std.mem.indexOf(u8, db, "TUlJRXBRSUJBQUtD") == null);
    }
    // Case 3: token straddling TEXT("gh") + INTEGER("p_012345") + INTEGER("6789abcd...") + TEXT.
    {
        const row = try numericColumnsRecord(a, "gh", "p_0123456789abcd", "efghijABCDEFGHIJ012345");
        const db = try (try Db.make(a, .{}, &.{row}, "")).bytes();
        _ = try fork(db);
        try testing.expect(std.mem.indexOf(u8, db, "0123456789abcdef") == null);
    }
}

test "CRITICAL-2b: token in WAL 24-byte frame header or straddling uncommitted tail is scrubbed" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const page: u32 = 4096;
    const was = try (try Db.make(a, .{ .page = page }, &.{try record(a, &.{ .nothing, .{ .text = "clean-1" } })}, "")).bytes();
    const is = try (try Db.make(a, .{ .page = page }, &.{try record(a, &.{ .nothing, .{ .text = "clean-2" } })}, "")).bytes();

    // Case 1: committed WAL frame with token inside its 24-byte frame_head (salt1 + salt2 + csum / straddling).
    // Place "ghp_0123" in WAL salt1..salt2 (frame_head[8..16]) and grind a page so frame_head[16..24] or
    // place a 12-byte token directly across frame_head[0..16] (pgno="ghp_", db_size="0123", salt="456789ab").
    {
        var wal = try Log.start(a, page, true, 0x34353637); // salt1 = "4567"
        // Patch salt2 in WAL header to "89ab" and recompute WAL header checksum.
        @memcpy(wal.out.items[20..24], "89ab");
        wal.sum = Log.sumOf(.{ 0, 0 }, wal.out.items[0..24], true);
        put32(wal.out.items, 24, wal.sum[0]);
        put32(wal.out.items, 28, wal.sum[1]);
        // Frame 0: forged pgno="ghp_", db_size="0123", salt="456789ab" -> 16-byte token in frame_head[0..16]!
        var fhead: [24]u8 = undefined;
        @memcpy(fhead[0..16], "ghp_0123456789ab");
        const dummy = try a.alloc(u8, page);
        @memset(dummy, 0);
        wal.sum = Log.sumOf(Log.sumOf(wal.sum, fhead[0..8], true), dummy, true);
        put32(&fhead, 16, wal.sum[0]);
        put32(&fhead, 20, wal.sum[1]);
        try wal.out.appendSlice(a, &fhead);
        try wal.out.appendSlice(a, dummy);
        // Frame 1: real commit with matching salt so WAL is recognized as live.
        try wal.commit(was, is, true);
        // Re-patch salt2 on frames added by wal.commit (since wal.commit used salt+%77) and recompute sums.
        var sum = Log.sumOf(.{ 0, 0 }, wal.out.items[0..24], true);
        var at: usize = 32;
        while (at + 24 + page <= wal.out.items.len) : (at += 24 + page) {
            @memcpy(wal.out.items[at + 8 ..][0..8], wal.out.items[16..24]);
            sum = Log.sumOf(Log.sumOf(sum, wal.out.items[at..][0..8], true), wal.out.items[at + 24 ..][0..page], true);
            put32(wal.out.items, at + 16, sum[0]);
            put32(wal.out.items, at + 20, sum[1]);
        }
        const db_copy = try a.dupe(u8, was);
        try forkLog(db_copy, wal.out.items);
        try testing.expect(std.mem.indexOf(u8, wal.out.items, "0123456789ab") == null);
    }

    // Case 2: uncommitted/unsealed tail frame past l.held holding token inside its 24-byte frame_head
    // AND straddling frame_head[12..24] + page[0..28].
    {
        var wal = try Log.start(a, page, false, 5);
        try wal.commit(was, is, true);
        const tail_tok = "ghp_0123456789abcdefghijABCDEFGHIJ012345";
        const tail_frame = try a.alloc(u8, 24 + page);
        @memset(tail_frame, 0);
        // Straddle the unsealed tail frame's 24-byte header and page body!
        @memcpy(tail_frame[12..][0..tail_tok.len], tail_tok);
        try wal.out.appendSlice(a, tail_frame);
        const db_copy = try a.dupe(u8, was);
        try forkLog(db_copy, wal.out.items);
        try testing.expect(std.mem.indexOf(u8, wal.out.items, "0123456789abcdef") == null);
    }

    // Case 3: token inside the 32-byte WAL header (checkpoint_seq + salt1 + salt2 = bytes 12..24).
    {
        var wal = try Log.start(a, page, true, 0);
        @memcpy(wal.out.items[12..24], "ghp_01234567");
        wal.sum = Log.sumOf(.{ 0, 0 }, wal.out.items[0..24], true);
        put32(wal.out.items, 24, wal.sum[0]);
        put32(wal.out.items, 28, wal.sum[1]);
        try wal.commit(was, is, true);
        // Re-patch salt on frames to match WAL header salt bytes 16..24 and recompute sums.
        var sum = Log.sumOf(.{ 0, 0 }, wal.out.items[0..24], true);
        var at: usize = 32;
        while (at + 24 + page <= wal.out.items.len) : (at += 24 + page) {
            @memcpy(wal.out.items[at + 8 ..][0..8], wal.out.items[16..24]);
            sum = Log.sumOf(Log.sumOf(sum, wal.out.items[at..][0..8], true), wal.out.items[at + 24 ..][0..page], true);
            put32(wal.out.items, at + 16, sum[0]);
            put32(wal.out.items, at + 20, sum[1]);
        }
        const db_copy = try a.dupe(u8, was);
        try forkLog(db_copy, wal.out.items);
        try testing.expect(std.mem.indexOf(u8, wal.out.items[0..32], "01234567") == null);
        try testing.expect(std.mem.indexOf(u8, wal.out.items, "ghp_01234567") == null);
    }
}

test "CRITICAL-A: SQLite freeblock 4B headers, overflow next-ptr, trailing row bytes, multi-column PEM after huge TEXT, and usable straddles are scrubbed" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tok = "ghp_0123456789abcdefghijABCDEFGHIJ012345"; // 40 bytes

    // Case 1: 10 contiguous 4-byte freeblock headers on a B-tree leaf page spelling a token.
    // Freeblock chain in leaf page 3: offsets 500, 504, ..., 536 -> next ptrs (0x01f8..0x0218) are non-ASCII,
    // OR place 4-byte freeblock at offset 0x6768? Wait: on a 4096-byte page, offsets 100..4092 have u16 big-endian
    // bytes [0x01..0x0f, ...], while `size` (bytes 2..4 of each freeblock) is ANY u16!
    // Even simpler: a 4-byte freeblock header at offset 0x0400 (1024) with next=0, size="gh" (0x6768) followed
    // immediately at offset 1028 (gap bytes!) by "p_0123456789abcdefghijABCDEFGHIJ012345"!
    // Previously `gaps` skipped 1024..1028 ("gh") and only scanned 1028.. ("p_0123...") -> missed!
    {
        const row = try record(a, &.{ .nothing, .{ .text = "benign" } });
        const db = try (try Db.make(a, .{}, &.{row}, "")).bytes();
        const leaf = db[2 * 4096 ..][0..4096]; // page 3
        const fb: usize = 512;
        put16(leaf, 1, fb); // first freeblock = 512
        put16(leaf, fb, 0); // next = 0
        @memcpy(leaf[fb + 2 ..][0..2], tok[0..2]); // size field = "gh" (0x6768)
        @memcpy(leaf[fb + 4 ..][0 .. tok.len - 2], tok[2..]); // right after 4B freeblock header!
        _ = try fork(db);
        try testing.expect(std.mem.indexOf(u8, db, "0123456789abcdef") == null);
    }

    // Case 2: trailing undeclared row bytes straddling from the last declared TEXT column ("gh")
    // into trailing `cell.size - body_end` ("p_0123456789...").
    {
        const base_row = try record(a, &.{.{ .text = tok[0..2] }});
        const row_with_trail = try join(a, &.{ base_row, tok[2..] });
        const db = try (try Db.make(a, .{}, &.{row_with_trail}, "")).bytes();
        _ = try fork(db);
        try testing.expect(std.mem.indexOf(u8, db, "0123456789abcdef") == null);
    }

    // Case 3: multi-column PEM key AFTER a huge (> 2 * Text.look = 42 KiB) TEXT column,
    // split across BEGIN / base64 / END columns so no single column triggers pem.erase on its own.
    {
        const huge = try a.alloc(u8, 42 * 1024);
        @memset(huge, 'a');
        const row = try record(a, &.{
            .{ .text = huge },
            .{ .text = "-----BEGIN RSA PRIVATE KEY-----\n" },
            .{ .text = "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n" },
            .{ .text = "-----END RSA PRIVATE KEY-----\n" },
        });
        const db = try (try Db.make(a, .{}, &.{row}, "")).bytes();
        _ = try fork(db);
        try testing.expect(std.mem.indexOf(u8, db, "TUlJRXBRSUJBQUtD") == null);
    }

    // Case 4: overflow page 4-byte `next` pointer (`0x00000067` = page 103 = 'g') straddling into
    // byte 4 of the overflow page ("hp_0123456789...")!
    {
        // Build a 110-page DB with a long row overflowing onto page 103's predecessor whose `next` = 103 ('g').
        const payload = try a.alloc(u8, 9000);
        @memset(payload, 'x');
        // After local (489) + first overflow page (4092), second overflow starts at payload offset 4581.
        // Put "hp_0123456789..." right at the start of the first overflow page (byte 4 of that page)!
        // First overflow page starts at row offset `local = db.local(row.len)` -> inside `payload` at `local - header_len`.
        const row = try record(a, &.{.{ .text = payload }});
        const db_helper: Db = .{ .a = a, .shape = .{}, .usable = 4096 };
        const local = db_helper.local(row.len);
        @memcpy(row[local..][0 .. tok.len - 1], tok[1..]); // "hp_0123456789..." right at byte 4 of overflow page 1!
        var made = try Db.make(a, .{}, &.{row}, "");
        // Grow past page 103 ('g' = 0x67) so page 103 is a fresh valid page in the DB.
        while (made.pages.items.len < 105) try made.grow();
        const db = try made.bytes();
        put32(db, 28, @intCast(made.pages.items.len));
        put32(db, 92, get32(db, 24));
        // Find overflow page 1 from leaf page 3's single cell, and rewrite its `next` pointer to 103 ('g').
        const leaf = db[2 * 4096 ..][0..4096];
        const cell_at: usize = get16(leaf, 8);
        var p = cell_at;
        _ = try readVarint(leaf, &p); // size
        _ = try readVarint(leaf, &p); // rowid
        const ov1 = get32(leaf, p + local);
        const ov1_bytes = db[(ov1 - 1) * 4096 ..][0..4096];
        // Redirect ov1's `next` to page 103 ('g' = 0x67) and copy ov2's contents there so DB stays valid.
        const old_ov2 = get32(ov1_bytes, 0);
        const target: u32 = 103;
        try testing.expect(ov1 != target);
        if (old_ov2 != target) {
            @memcpy(db[(target - 1) * 4096 ..][0..4096], db[(old_ov2 - 1) * 4096 ..][0..4096]);
            put32(ov1_bytes, 0, target);
        }
        // Verify byte 3..43 of ov1_bytes literally reads "ghp_0123456789..."
        try testing.expectEqualStrings(tok, ov1_bytes[3..][0..tok.len]);
        _ = try fork(db);
        try testing.expect(std.mem.indexOf(u8, db, "0123456789abcdef") == null);
    }

    // Case 5: cell/gap bytes straddling `v.usable` into `s.extension` (`keep = 48`, `usable = 4048`).
    {
        const row = try record(a, &.{.{ .text = "benign" }});
        const db = try (try Db.make(a, .{ .keep = 48 }, &.{row}, "")).bytes();
        const leaf = db[2 * 4096 ..][0..4096];
        // Cell 0 ends right at `usable = 4048`; patch its last 2 bytes ("gn") -> "gh" and put "p_0123..." at 4048..
        @memcpy(leaf[4046..4048], tok[0..2]);
        @memcpy(leaf[4048..][0 .. tok.len - 2], tok[2..]);
        _ = try fork(db);
        try testing.expect(std.mem.indexOf(u8, db, "0123456789abcdef") == null);
    }
}

test "CRITICAL-B: rollback journal 0..28 header (held=0 and invalid) and pem.look trailer straddle are scrubbed" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const was = try (try Db.make(a, .{}, &.{try record(a, &.{ .nothing, .{ .text = "before" } })}, "")).bytes();
    const is = try (try Db.make(a, .{}, &.{try record(a, &.{ .nothing, .{ .text = "after" } })}, "")).bytes();

    // Case 1: valid rollback journal header with j.held == 0 holding a 12-byte token in bytes 8..20.
    {
        const db = try a.dupe(u8, is);
        const j = try a.alloc(u8, 4096);
        @memset(j, 0);
        @memcpy(j[0..8], &[8]u8{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 });
        @memcpy(j[8..20], "ghp_01234567"); // page_count + nonce + db_size = 12 bytes
        put32(j, 20, 512); // sector = 512
        put32(j, 24, 4096); // page = 4096
        try forkJournal(db, j);
        try testing.expect(std.mem.indexOf(u8, j, "01234567") == null);
    }

    // Case 2: invalid rollback journal header (s.journal == null because sector=3 is invalid) holding token in 0..28.
    {
        const db = try a.dupe(u8, is);
        const j = try a.alloc(u8, 4096);
        @memset(j, 0);
        @memcpy(j[0..8], &[8]u8{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 });
        @memcpy(j[8..20], "ghp_01234567");
        put32(j, 20, 3); // invalid sector -> Journal.open returns null!
        put32(j, 24, 4096);
        try forkJournal(db, j);
        try testing.expect(std.mem.indexOf(u8, j, "01234567") == null);
    }

    // Case 3: PEM key starting > 80 bytes before `name` in stale space and ending inside master-journal trailer `name..f.size`.
    {
        const db = try a.dupe(u8, is);
        const base_j = try journalOf(a, 4096, was, is, 0);
        // Append 1000 bytes of stale space containing PEM header + base64 lines, then master-journal trailer ending the PEM key.
        var stale_pad: std.ArrayList(u8) = .empty;
        try stale_pad.appendSlice(a, "-----BEGIN RSA PRIVATE KEY-----\n");
        for (0..12) |_| try stale_pad.appendSlice(a, "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n");
        const j_with_stale = try join(a, &.{ base_j, stale_pad.items });
        // Place a 64-char base64 continuation line starting right at `name`: first 4 bytes at
        // `name..name+4` ("QUJD", unrestricted by Journal.nameAt) and remaining 60 bytes + "\n"
        // inside `name+4..` (with NO -----BEGIN and NO -----END inside `name..f.size`!).
        const secret_tail = "REVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5QUJDREVGR0hJSktM\nTUlJRXBRSUJBQUtD";
        const j = try withMasterName(a, 4096, j_with_stale, secret_tail);
        @memcpy(j[j_with_stale.len..][0..4], "QUJD");
        try forkJournal(db, j);
        try testing.expect(std.mem.indexOf(u8, j, "REVGR0hJSktM") == null);
    }
}
