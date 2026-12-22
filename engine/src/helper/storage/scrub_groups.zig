//! The files of a fork's disk that hold SQLite databases (`scrub_sqlite.zig`), as the scrub's pass over
//! files (`scrub_files.zig`) meets them. That pass knows one by its first bytes and puts it aside;
//! once it went over every other file, each is scrubbed here as a database. One that does not read
//! as SQLite's format goes by the rule of every other file.

const std = @import("std");
const ext4 = @import("ext4.zig");
const files = @import("scrub_files.zig");
const sqlite = @import("scrub_sqlite.zig");

const block_size = ext4.block_size;
const Block = ext4.Block;
const Fs = files.Fs;
const Error = files.Error;

/// How many times the blocks it holds a file may say it is long, and end: no work or memory follows a
/// size alone, which costs a guest nothing. A database has one hole at most, SQLite's locked page.
const size_per_held = 2;

/// What the first bytes of a file say it is.
pub const Kind = enum { database };

pub fn kindOf(start: []const u8) ?Kind {
    if (std.mem.startsWith(u8, start, sqlite.magic)) return .database;
    return null;
}

/// A file put aside.
pub const Aside = struct { ino: u32, kind: Kind };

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

    /// Walks the tree of `inode` once, which counts what it says it holds.
    fn open(m: *Map, fs: *Fs, inode: *const ext4.Inode, tokens: []const []const u8) Error!void {
        m.* = .{ .fs = fs, .root = inode.iblock };
        var pieces = try fs.piecesOf(inode);
        pieces.kept_from = tokens;
        while (try pieces.next()) |e| {
            m.held += e.len;
            m.end = @as(u64, e.lblk) + e.len;
        }
    }

    fn file(m: *Map, size: u64) sqlite.File {
        return .{
            .blocks = .{ .ctx = m, .read = read, .write = write },
            .size = size,
            .count = @max(m.end, (size + block_size - 1) / block_size),
        };
    }

    /// Whether the file is as long as what it holds lets it be.
    fn isDense(m: *const Map, size: u64) bool {
        return m.end <= size_per_held * m.held and size / block_size <= size_per_held * m.held;
    }

    /// The run that block `b` of the file is in, or the hole.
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
            if (ext4.le16(bytes, 0) != 0xF30A or 12 + 12 * @as(usize, count) > bytes.len or below != depth orelse below) return .{ .first = b, .len = 1 };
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
                if (!m.fs.geo.within(at, len)) return .{ .first = b, .len = 1 };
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
        return .{ .first = b, .len = 1 };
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
    const room = try sqlite.Room.create(fs.gpa);
    defer fs.gpa.destroy(room);
    const map = try fs.gpa.create(Map);
    defer fs.gpa.destroy(map);
    for (fs.aside.items) |a| {
        fs.where.ino = a.ino;
        var raw: Block = undefined;
        const inode = (try fs.load(a.ino, &raw)).inode;
        try map.open(fs, &inode, tokens);
        var file = map.file(inode.size);
        const outcome: sqlite.Outcome = if (map.isDense(inode.size)) try sqlite.scrub(fs.gpa, room, tokens, .{ .database = &file }) else .plain;
        switch (outcome) {
            .read => try map.keep(),
            .plain => {
                try fs.scrubFile(stream, &inode, tokens, clean, null);
                if (stream.cut) fs.where.cut.add(a.ino);
            },
        }
    }
}
