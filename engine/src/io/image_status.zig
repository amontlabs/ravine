//! What the engine says of the Linux image computers are made from while it gets it ready
//! (`base/status.json` of its data directory): `drivers/base_image.zig` writes it, and a window reads it.

const std = @import("std");
const json = @import("json.zig");
const sys = @import("sys.zig");

pub const file_name = "status.json";
/// The largest file read: what is written takes a kilobyte at most.
const file_max = 64 * 1024;

pub const State = enum { downloading, converting, preparing, ready, offline, failed };

/// The file, as it is written.
pub const Status = struct {
    state: State,
    /// Of `preparing`, the steps done and how many there are.
    downloaded_bytes: u64,
    total_bytes: u64,
    image: []const u8,
    message: []const u8,

    /// What the file of the data directory `data` says, in memory of `arena`. Null when there is none, when
    /// it is no status, and when it was last written before `since_ns`: it stays after the setup that wrote it.
    pub fn read(arena: std.mem.Allocator, data: []const u8, since_ns: ?i64) error{OutOfMemory}!?Status {
        if (std.mem.indexOfScalar(u8, data, 0) != null) return null;
        var buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&buf, "{s}/base/{s}", .{ std.mem.trimEnd(u8, data, "/"), file_name }) catch return null;
        // The engine puts a new file in its place at any moment: what is looked at is what is read.
        const fd = sys.open(path, .read) catch return null;
        defer sys.close(fd);
        const info = sys.fstat(fd) catch return null;
        if (info.size > file_max or info.mtime_ns < since_ns orelse std.math.minInt(i64)) return null;
        const text = try arena.alloc(u8, @intCast(info.size));
        const read_len = sys.readFull(fd, text) catch return null;
        return parse(arena, text[0..read_len]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return null,
        };
    }

    fn parse(arena: std.mem.Allocator, text: []const u8) error{ Damaged, OutOfMemory }!Status {
        const o = try json.objectOf(arena, text);
        return .{
            .state = std.meta.stringToEnum(State, try json.reqStr(o, "state")) orelse return error.Damaged,
            .downloaded_bytes = try json.reqInt(u64, o, "downloaded_bytes"),
            .total_bytes = try json.reqInt(u64, o, "total_bytes"),
            .image = try json.reqStr(o, "image"),
            .message = try json.reqStr(o, "message"),
        };
    }
};

test "the status of the image is read as it was written, and one written before the setup is not" {
    var dir = try @import("testdir.zig").make();
    defer dir.remove();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try std.testing.expectEqual(null, try Status.read(arena, dir.path(), null));

    var buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&buf, "{s}/base", .{dir.path()});
    try sys.mkdirPrivate(base);
    const written: Status = .{ .state = .downloading, .downloaded_bytes = 5, .total_bytes = 9, .image = "Ubuntu", .message = "" };
    try sys.writeFileAtomic(base, file_name, try std.json.Stringify.valueAlloc(arena, written, .{}));
    const now = try sys.tryWallNs();
    try std.testing.expectEqualDeep(written, (try Status.read(arena, dir.path(), null)).?);
    try std.testing.expectEqualDeep(written, (try Status.read(arena, dir.path(), now - std.time.ns_per_hour)).?);
    try std.testing.expectEqual(null, try Status.read(arena, dir.path(), now + std.time.ns_per_hour));
    try std.testing.expectEqual(null, try Status.read(arena, try std.mem.concat(arena, u8, &.{ dir.path(), "/base/status.json\x00" }), null));
    for ([_][]const u8{ "", "{}", "{\"state\":\"later\",\"downloaded_bytes\":0,\"total_bytes\":0,\"image\":\"\",\"message\":\"\"}" }) |none| {
        try sys.writeFileAtomic(base, file_name, none);
        try std.testing.expectEqual(null, try Status.read(arena, dir.path(), null));
    }
}
