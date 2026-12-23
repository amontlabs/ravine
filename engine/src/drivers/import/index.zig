//! What Git tracks in a repository, read from its index (`gitformat-index`): Git ignores nothing it
//! tracks, whatever its patterns say, and a name it tracks is one string of bytes, where a Mac takes
//! two spellings of an accent for one name (`compose.zig`). So a path is looked for by its composed
//! spelling, and the one Git tracks it by is given.
//!
//! An index that does not read whole as Git writes it says nothing, and neither does one split in
//! two files (`core.splitIndex`): what a pattern ignores then stays behind.

const std = @import("std");
const compose = @import("compose.zig");

pub const Index = struct {
    /// Holds the paths.
    arena: ?std.heap.ArenaAllocator = null,
    /// By the composed spelling of each path.
    entries: std.StringHashMapUnmanaged(Tracked) = .empty,

    pub const Tracked = struct {
        /// As Git tracks it; null when it tracks more than one spelling.
        path: ?[]const u8,
        file: bool = false,
        /// A folder of what is tracked.
        folder: bool = false,
        /// Another repository, tracked by its commit.
        submodule: bool = false,
    };

    pub fn deinit(x: *Index) void {
        if (x.arena) |*arena| arena.deinit();
    }

    pub fn find(x: *const Index, composed: []const u8) ?Tracked {
        return x.entries.get(composed);
    }

    /// The index `bytes` are, or one that tracks nothing when they are none.
    pub fn read(gpa: std.mem.Allocator, bytes: []const u8) compose.Error!Index {
        // The names of its objects are of one length or the other, which only the repository's
        // config says: an index read by the wrong one does not end where it should.
        for ([_]usize{ 20, 32 }) |id_len| {
            var x: Index = .{ .arena = .init(gpa) };
            errdefer x.deinit();
            if (try x.readWith(gpa, bytes, id_len)) return x;
            x.deinit();
        }
        return .{};
    }

    /// Whether `bytes` read whole.
    fn readWith(x: *Index, gpa: std.mem.Allocator, bytes: []const u8, id_len: usize) compose.Error!bool {
        const header_len = 12;
        // Each entry is ten numbers of the file as it was, its object, and its flags.
        const stat_len = 40;
        if (bytes.len < header_len + id_len or !std.mem.startsWith(u8, bytes, "DIRC")) return false;
        const end = bytes.len - id_len;
        const version = number(bytes[4..]);
        if (version < 2 or version > 4) return false;
        const arena = x.arena.?.allocator();
        var spelled: compose.Path = .{};
        defer spelled.deinit(gpa);
        var pos: usize = header_len;
        var before: []const u8 = "";
        const path_max: usize = 4096;
        // Cap expanded v4 path bytes and total tracked entries so a crafted index cannot blow up memory or CPU.
        const paths_total_max: usize = @min(@as(usize, 64 * 1024 * 1024), @max(@as(usize, 64 * 1024), @as(usize, @min(bytes.len, @as(usize, 8 * 1024 * 1024))) * 8));
        var total_paths: usize = 0;
        for (0..number(bytes[8..])) |_| {
            const start = pos;
            pos += stat_len + id_len + 2;
            if (pos > end) return false;
            const mode = number(bytes[start + 24 ..]);
            const flags = std.mem.readInt(u16, bytes[pos - 2 ..][0..2], .big);
            if (flags & 0x4000 != 0) {
                if (version < 3) return false;
                pos += 2;
            }
            // From version 4 a path is what it does not share with the one before it.
            const shared = if (version < 4) 0 else before.len - (cutOf(bytes[0..end], &pos, before.len) orelse return false);
            if (pos >= end) return false;
            const rest = bytes[pos .. std.mem.indexOfScalarPos(u8, bytes[0..end], pos, 0) orelse return false];
            const path_len = std.math.add(usize, shared, rest.len) catch return false;
            if (path_len > path_max) return false;
            total_paths += path_len;
            if (total_paths > paths_total_max) return false;
            const path = try std.mem.concat(arena, u8, &.{ before[0..shared], rest });
            if (flags & 0x0fff != @min(path.len, 0x0fff)) return false;
            // An entry ends with a zero byte, and before version 4 with as many as align it.
            pos += rest.len + 1;
            if (version < 4) pos = start + std.mem.alignForward(usize, pos - start, 8);
            if (pos > end or std.mem.lessThan(u8, path, before)) return false;
            before = path;
            if (!try x.add(arena, gpa, &spelled, path, mode)) return false;
        }
        while (pos < end) {
            if (end - pos < 8) return false;
            const len = number(bytes[pos + 4 ..]);
            // The rest of the entries is in another file.
            if (std.mem.startsWith(u8, bytes[pos..], "link")) return false;
            pos += 8;
            if (len > end - pos) return false;
            pos += len;
        }
        return isSumOf(bytes[0..end], bytes[end..]);
    }

    /// Adds `path`, and each folder on its way; false when it is no path of an index.
    fn add(x: *Index, arena: std.mem.Allocator, gpa: std.mem.Allocator, spelled: *compose.Path, given: []const u8, mode: u32) compose.Error!bool {
        const entries_max: usize = 512_000;
        var tracked: Tracked = .{ .path = null };
        switch (mode & 0o170000) {
            // A folder that a sparse checkout left out whole.
            0o040000 => tracked.folder = true,
            0o160000 => tracked.submodule = true,
            0o100000, 0o120000 => tracked.file = true,
            else => return false,
        }
        const path = if (tracked.folder) std.mem.trimEnd(u8, given, "/") else given;
        spelled.shrinkTo(.{});
        var names = std.mem.splitScalar(u8, path, '/');
        while (names.next()) |name| {
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
            try spelled.push(gpa, name);
        }
        const one = spelled.below(.{}).isOne();
        const composed = if (one) path else try arena.dupe(u8, spelled.below(.{}).composed);
        tracked.path = path;
        if (x.entries.count() >= entries_max) return false;
        _ = try x.put(arena, composed, tracked);
        // The folders, the deepest first: above one that is there already, all are.
        var written = path;
        var key = composed;
        while (std.mem.lastIndexOfScalar(u8, key, '/')) |slash| {
            key = key[0..slash];
            written = written[0..std.mem.lastIndexOfScalar(u8, written, '/').?];
            if (x.entries.count() >= entries_max) return false;
            if (!try x.put(arena, key, .{ .path = written, .folder = true })) break;
        }
        return true;
    }

    /// Whether it says something new.
    fn put(x: *Index, arena: std.mem.Allocator, key: []const u8, tracked: Tracked) error{OutOfMemory}!bool {
        const slot = try x.entries.getOrPut(arena, key);
        if (!slot.found_existing) {
            slot.value_ptr.* = tracked;
            return true;
        }
        const old = slot.value_ptr.*;
        const same = if (old.path) |path| std.mem.eql(u8, path, tracked.path.?) else false;
        slot.value_ptr.* = .{
            .path = if (same) old.path else null,
            .file = old.file or tracked.file,
            .folder = old.folder or tracked.folder,
            .submodule = old.submodule or tracked.submodule,
        };
        return !same or !old.folder;
    }
};

/// Whether `sum` is the hash of `bytes`, or the zeros Git writes in its place when it is told to skip
/// it (`index.skipHash`).
fn isSumOf(bytes: []const u8, sum: []const u8) bool {
    if (std.mem.allEqual(u8, sum, 0)) return true;
    if (sum.len == 20) {
        var sha1: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(bytes, &sha1, .{});
        return std.mem.eql(u8, sum, &sha1);
    }
    var sha256: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sha256, .{});
    return std.mem.eql(u8, sum, &sha256);
}

fn number(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .big);
}

/// How many bytes of the path before go, of the `most` there are: a number of seven bits a byte, as
/// Git writes the offsets of its packs.
fn cutOf(bytes: []const u8, pos: *usize, most: usize) ?usize {
    var value: usize = 0;
    while (pos.* < bytes.len) {
        const byte = bytes[pos.*];
        pos.* += 1;
        value += byte & 0x7f;
        if (value > most) return null;
        if (byte & 0x80 == 0) return value;
        value = (value + 1) << 7;
    }
    return null;
}

test "bytes that are no index track nothing, whatever they are" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x1DE7);
    const r = prng.random();
    // One entry, `a/b`, as Git writes it.
    var whole: [12 + 72 + 20]u8 = @splat(0);
    @memcpy(whole[0..12], "DIRC\x00\x00\x00\x02\x00\x00\x00\x01");
    @memcpy(whole[12 + 24 ..][0..4], "\x00\x00\x81\xa4");
    @memcpy(whole[12 + 60 ..][0..5], "\x00\x03a/b");
    {
        var x = try Index.read(gpa, &whole);
        defer x.deinit();
        try testing.expect(x.find("a/b").?.file and x.find("a").?.folder and x.find("b") == null);
    }
    try testing.checkAllAllocationFailures(gpa, struct {
        fn readOnce(failing: std.mem.Allocator, bytes: []const u8) !void {
            var x = try Index.read(failing, bytes);
            x.deinit();
        }
    }.readOnce, .{@as([]const u8, &whole)});
    for ([_][]const u8{ "../", "./b", "a//", "/ab" }) |path| {
        var bytes = whole;
        @memcpy(bytes[12 + 62 ..][0..3], path[0..3]);
        var x = try Index.read(gpa, &bytes);
        defer x.deinit();
        try testing.expectEqual(@as(usize, 0), x.entries.count());
    }
    for (0..20_000) |_| {
        var bytes = whole;
        for (0..1 + r.uintLessThan(usize, 4)) |_| bytes[r.uintLessThan(usize, 90)] = r.int(u8);
        var x = try Index.read(gpa, bytes[0 .. bytes.len - r.uintLessThan(usize, 3)]);
        x.deinit();
    }
}

test "a version-4 index whose prefix compression expands past the path or total bound is rejected" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // Case 1: growing path exceeds 4,096 bytes.
    {
        const count: u32 = 4_200;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, "DIRC\x00\x00\x00\x04");
        var count_be: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_be, count, .big);
        try buf.appendSlice(gpa, &count_be);
        var head: [62]u8 = @splat(0);
        @memcpy(head[24..28], "\x00\x00\x81\xa4");
        for (0..count) |k| {
            const plen: u16 = @intCast(@min(k + 1, 0x0fff));
            std.mem.writeInt(u16, head[60..62], plen, .big);
            try buf.appendSlice(gpa, &head);
            try buf.appendSlice(gpa, &.{ 0, 'a', 0 });
        }
        try buf.appendNTimes(gpa, 0, 20);
        var x = try Index.read(gpa, buf.items);
        defer x.deinit();
        try testing.expectEqual(@as(usize, 0), x.entries.count());
    }
    // Case 2: each path stays under 4,096 bytes, yet total expanded path bytes exceed 8x file size.
    {
        const count: u32 = 3_000;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, "DIRC\x00\x00\x00\x04");
        var count_be: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_be, count, .big);
        try buf.appendSlice(gpa, &count_be);
        var head: [62]u8 = @splat(0);
        @memcpy(head[24..28], "\x00\x00\x81\xa4");
        // First entry: 4,000-byte path `a/a/.../0000`.
        std.mem.writeInt(u16, head[60..62], 4000, .big);
        try buf.appendSlice(gpa, &head);
        try buf.append(gpa, 0);
        for (0..1998) |_| try buf.appendSlice(gpa, "a/");
        try buf.appendSlice(gpa, "0000\x00");
        // Subsequent entries replace only the last 4 digits (4,000 bytes expanded per ~69 bytes on disk).
        for (1..count) |k| {
            std.mem.writeInt(u16, head[60..62], 4000, .big);
            try buf.appendSlice(gpa, &head);
            var suffix: [6]u8 = undefined;
            suffix[0] = 4;
            _ = std.fmt.bufPrint(suffix[1..5], "{d:0>4}", .{k}) catch unreachable;
            suffix[5] = 0;
            try buf.appendSlice(gpa, &suffix);
        }
        try buf.appendNTimes(gpa, 0, 20);
        var x = try Index.read(gpa, buf.items);
        defer x.deinit();
        try testing.expectEqual(@as(usize, 0), x.entries.count());
    }
}

test "a valid version-2 index of 2 MiB or more reads cleanly without overflowing the path bound" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // 30,000 entries x 72 bytes = 2,160,032 bytes (>= 2 MiB).
    const count: u32 = 30_000;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.ensureTotalCapacityPrecise(gpa, 12 + count * 72 + 20);
    try buf.appendSlice(gpa, "DIRC\x00\x00\x00\x02");
    var count_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &count_be, count, .big);
    try buf.appendSlice(gpa, &count_be);
    var entry: [72]u8 = @splat(0);
    @memcpy(entry[24..28], "\x00\x00\x81\xa4");
    std.mem.writeInt(u16, entry[60..62], 8, .big);
    for (0..count) |k| {
        _ = std.fmt.bufPrint(entry[62..70], "f/{d:0>6}", .{k}) catch unreachable;
        try buf.appendSlice(gpa, &entry);
    }
    try buf.appendNTimes(gpa, 0, 20);
    try testing.expect(buf.items.len >= 2 * 1024 * 1024);
    var x = try Index.read(gpa, buf.items);
    defer x.deinit();
    try testing.expect(x.find("f/000000").?.file);
    try testing.expect(x.find("f/029999").?.file);
}
