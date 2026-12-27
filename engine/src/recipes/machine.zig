//! The CPUs and the memory of a computer made from a recipe (`recipe-format-v2`: the resources its
//! computer needs).
//!
//! What the recipe asks for stays with the computer, in the file `machine.json` of its folder:
//! `builder.stamp` lays it beside the disk, the setup moves it with them (`claim.take`), a fork gets
//! its source's, and every start of the computer's helper is given what it says. A computer set up
//! from the base system has no such file, and starts with the helper's own CPUs and memory, as one
//! made by a Ravine that did not keep them does.

const std = @import("std");
const io = @import("io");
const toml = @import("toml.zig");

const sys = io.sys;
const Sys = sys.Sys;

pub const file_name = "machine.json";

pub const Machine = struct {
    cpus: u8,
    memory_mib: u32,
};

/// The file is a few numbers: one longer than this was not written here.
const text_max = 256;

pub const WriteError = error{IoFailed};

/// Writes `m` in the folder `dir`, whole or not at all.
pub fn write(s: *const Sys, dir: [:0]const u8, m: Machine) WriteError!void {
    var buf: [text_max]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{{\"cpus\":{d},\"memory_mib\":{d}}}\n", .{ m.cpus, m.memory_mib }) catch return error.IoFailed;
    s.writeFileAtomic(dir, file_name, text) catch return error.IoFailed;
}

/// Writes `m` in the already-open folder `dir_fd`, refusing to overwrite an existing `machine.json`.
pub fn writeExclusiveAt(s: *const Sys, dir_fd: sys.Fd, m: Machine) (WriteError || error{AlreadyExists})!void {
    var buf: [text_max]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{{\"cpus\":{d},\"memory_mib\":{d}}}\n", .{ m.cpus, m.memory_mib }) catch return error.IoFailed;
    s.writeFileExclusiveAt(dir_fd, file_name, text) catch |err| return switch (err) {
        error.AlreadyExists => error.AlreadyExists,
        error.WriteFailed, error.NameTooLong => error.IoFailed,
    };
}

pub const ReadError = error{
    IoFailed,
    /// The file is there and holds no CPUs and memory a recipe may ask for.
    Damaged,
};

/// What the folder `dir` says of its computer, or null when it says nothing. A member a newer
/// Ravine added is passed over.
pub fn read(s: *const Sys, dir: []const u8) ReadError!?Machine {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/" ++ file_name, .{dir}) catch return error.IoFailed;
    const fd = s.open(path, .read) catch |err| return switch (err) {
        error.NotFound => null,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => error.IoFailed,
    };
    defer s.close(fd);
    var buf: [text_max + 1]u8 = undefined;
    const n = s.readFull(fd, &buf) catch return error.IoFailed;
    if (n > text_max) return error.Damaged;
    var room: [2048]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&room);
    const m = std.json.parseFromSliceLeaky(Machine, fixed.allocator(), buf[0..n], .{ .ignore_unknown_fields = true }) catch return error.Damaged;
    if (m.cpus < 1 or m.cpus > toml.limits.cpus_max) return error.Damaged;
    if (m.memory_mib < toml.limits.memory_mib_min or m.memory_mib > toml.limits.memory_mib_max) return error.Damaged;
    return m;
}

/// Gives the computer of folder `to` the CPUs and the memory of the one of folder `from`, when that
/// one has any said.
pub fn copy(s: *const Sys, from: []const u8, to: [:0]const u8) ReadError!void {
    const m = try read(s, from) orelse return;
    return write(s, to, m);
}

const testing = std.testing;
const fixtures = @import("fixtures_test.zig");

test "a computer's CPUs and memory read back as written, and a file that holds none a recipe may ask for is not taken" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();
    const s = &sys.real;
    const dir = tmp.path();
    try testing.expectEqual(@as(?Machine, null), try read(s, dir));
    for ([_]Machine{
        .{ .cpus = 1, .memory_mib = toml.limits.memory_mib_min },
        .{ .cpus = 8, .memory_mib = 16 * 1024 },
        .{ .cpus = toml.limits.cpus_max, .memory_mib = toml.limits.memory_mib_max },
    }) |m| {
        try write(s, dir, m);
        try testing.expectEqual(@as(?Machine, m), try read(s, dir));
    }
    try sys.writeFileAtomic(dir, file_name, "{\"cpus\":2,\"memory_mib\":2048,\"later\":[1,\"x\"]}");
    try testing.expectEqual(@as(?Machine, .{ .cpus = 2, .memory_mib = 2048 }), try read(s, dir));
    for ([_][]const u8{
        "",
        "{}",
        "{\"cpus\":2}",
        "{\"cpus\":0,\"memory_mib\":2048}",
        "{\"cpus\":65,\"memory_mib\":2048}",
        "{\"cpus\":256,\"memory_mib\":2048}",
        "{\"cpus\":2,\"memory_mib\":511}",
        "{\"cpus\":2,\"memory_mib\":1048577}",
        "{\"cpus\":2,\"memory_mib\":4294967296}",
        "{\"cpus\":2,\"memory_mib\":2048}" ++ fixtures.repeat(" ", text_max).*,
    }) |bad| {
        try sys.writeFileAtomic(dir, file_name, bad);
        try testing.expectError(error.Damaged, read(s, dir));
    }
}
