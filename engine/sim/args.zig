//! The command line of every simulator: the values of the build's options, `--`, then what was
//! given to `zig build` after its own `--`. A build script never sees those, it only hands them
//! on, so they are laid over the options' values here, each in the place it has.

const std = @import("std");

/// The arguments the simulator runs with, its name first, or null when more than `max` are given
/// after the name.
pub fn merged(arena: std.mem.Allocator, args: []const [:0]const u8, max: usize) error{OutOfMemory}!?[]const [:0]const u8 {
    const split = for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--")) break i;
    } else return if (args.len > max + 1) null else args;
    const given = args[split + 1 ..];
    const out = try arena.alloc([:0]const u8, @max(split, given.len + 1));
    if (out.len > max + 1) return null;
    @memcpy(out[0..split], args[0..split]);
    @memcpy(out[1..][0..given.len], given);
    return out;
}

/// Whether every seed a run reaches from `first` is a `u64`: `count` seeds, and `times` as many for
/// the search of a planted fault.
pub fn seedsFit(first: u64, count: u64, times: u64) bool {
    return (std.math.maxInt(u64) - first) / times >= count;
}

fn expectMerged(want: []const [:0]const u8, args: []const [:0]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try merged(arena_state.allocator(), args, 4) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "what is given after -- takes the place of the options' values, and the rest stay" {
    try expectMerged(&.{ "sim", "1", "4", "400", "9" }, &.{ "sim", "1", "4", "2000", "9", "--", "1", "4", "400" });
    try expectMerged(&.{ "sim", "1", "4" }, &.{ "sim", "1", "4", "--" });
    try expectMerged(&.{ "sim", "7", "8" }, &.{ "sim", "7", "8" });
    try expectMerged(&.{ "sim", "7", "8", "9" }, &.{ "sim", "1", "--", "7", "8", "9" });
    try expectMerged(&.{ "sim", "7" }, &.{ "sim", "--", "7" });
    try expectMerged(&.{"sim"}, &.{"sim"});
    try std.testing.expectError(error.TestUnexpectedResult, expectMerged(&.{}, &.{ "sim", "1", "--", "1", "2", "3", "4", "5" }));
    try std.testing.expectError(error.TestUnexpectedResult, expectMerged(&.{}, &.{ "sim", "1", "2", "3", "4", "5" }));
}

test "a range of seeds past the last one is told apart before it is run" {
    const last = std.math.maxInt(u64);
    try std.testing.expect(seedsFit(1, 64, 4) and seedsFit(last - 8, 2, 4) and seedsFit(last, 0, 4));
    try std.testing.expect(!seedsFit(last, 1, 1) and !seedsFit(last - 7, 2, 4) and !seedsFit(1, last, 4));
    try std.testing.expect(seedsFit(last - 16, 2, 8) and !seedsFit(last - 15, 2, 8));
}
