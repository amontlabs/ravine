//! Shared `RAVINE_SIM_THREADS` worker-count helper for all `engine/sim/` simulators and tests.
//! Uses `std.process.Environ.getPosix` without libc so `.libc = false` modules (`sim`, `matcher_sim`)
//! honor the exact same environment variable as libc-linked simulators.

const std = @import("std");
const builtin = @import("builtin");

/// Process-wide thread limit parsed from `RAVINE_SIM_THREADS` by `configure`.
/// `0` means unset or invalid (fall back to `std.testing.environ` in tests, or CPU count).
var configured_limit: std.atomic.Value(usize) = .init(0);

/// Parses a positive integer thread limit; returns `null` when unset, empty, zero, or invalid.
pub fn parseLimit(raw: ?[]const u8) ?usize {
    const s = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    if (s.len == 0) return null;
    const n = std.fmt.parseInt(usize, s, 10) catch return null;
    return if (n > 0) n else null;
}

/// Reads `RAVINE_SIM_THREADS` from `environ` without libc and records the process-wide limit.
pub fn configure(environ: std.process.Environ) void {
    configured_limit.store(limitFromEnviron(environ) orelse 0, .release);
}

/// Reads and parses `RAVINE_SIM_THREADS` directly from `environ` without libc.
pub fn limitFromEnviron(environ: std.process.Environ) ?usize {
    if (builtin.os.tag == .windows) return null;
    return parseLimit(environ.getPosix("RAVINE_SIM_THREADS"));
}

/// Computes the worker count clamped to `[1, workers_max]` and `<= max(tasks, 1)`.
/// When `RAVINE_SIM_THREADS` is unset or invalid, keeps the existing CPU-count behavior.
pub fn workerCount(tasks: usize, workers_max: usize, fallback_cpus: usize) usize {
    const env_limit: ?usize = blk: {
        const c = configured_limit.load(.acquire);
        if (c > 0) break :blk c;
        if (builtin.is_test) break :blk limitFromEnviron(std.testing.environ);
        break :blk null;
    };
    const cap = env_limit orelse (std.Thread.getCpuCount() catch fallback_cpus);
    return clamp(cap, tasks, workers_max);
}

fn clamp(limit: usize, tasks: usize, workers_max: usize) usize {
    return @max(@as(usize, 1), @min(workers_max, @min(@max(tasks, 1), @max(limit, 1))));
}

const testing = std.testing;

test "parseLimit parses positive integers and rejects unset, zero, or invalid values" {
    try testing.expectEqual(@as(?usize, null), parseLimit(null));
    try testing.expectEqual(@as(?usize, null), parseLimit(""));
    try testing.expectEqual(@as(?usize, null), parseLimit("   "));
    try testing.expectEqual(@as(?usize, null), parseLimit("0"));
    try testing.expectEqual(@as(?usize, null), parseLimit("-2"));
    try testing.expectEqual(@as(?usize, null), parseLimit("abc"));
    try testing.expectEqual(@as(?usize, null), parseLimit("4x"));
    try testing.expectEqual(@as(?usize, 1), parseLimit("1"));
    try testing.expectEqual(@as(?usize, 2), parseLimit(" 2 \n"));
    try testing.expectEqual(@as(?usize, 64), parseLimit("64"));
}

test "workerCount clamps configured limit to [1, workers_max] and task count" {
    const prev = configured_limit.swap(0, .acq_rel);
    defer configured_limit.store(prev, .release);

    configured_limit.store(2, .release);
    try testing.expectEqual(@as(usize, 2), workerCount(100, 16, 1));
    try testing.expectEqual(@as(usize, 1), workerCount(1, 16, 1));
    try testing.expectEqual(@as(usize, 1), workerCount(0, 16, 1));

    configured_limit.store(64, .release);
    try testing.expectEqual(@as(usize, 16), workerCount(100, 16, 1));
    try testing.expectEqual(@as(usize, 5), workerCount(5, 16, 1));
}
