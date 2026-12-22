//! What the tests of the recorder and of the loop that share out work between threads use.

const std = @import("std");

/// Runs `step(ctx, i)` for each `i` below `n`, each on a thread of its own, and waits for them
/// all. `Thread` is `std.Thread`, which only a test names.
pub fn onThreads(comptime Thread: type, n: usize, ctx: *anyopaque, comptime step: fn (*anyopaque, usize) void) !void {
    var threads: [workers_max]Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    while (spawned < n) : (spawned += 1) threads[spawned] = try Thread.spawn(.{}, step, .{ ctx, spawned });
}

pub const workers_max = 16;

/// The workers that share `tasks` tasks: one for each processor, and none idle.
pub fn workersFor(comptime Thread: type, tasks: usize) usize {
    return @min(workers_max, @max(tasks, 1), Thread.getCpuCount() catch 4);
}

/// Thread-local size-class block cache over a `DebugAllocator` so parallel OOM/SimSys test workers
/// reuse arena/state buffers across iterations without `mmap`/`munmap` contention while tracking
/// exact live allocation counts per run.
pub const PoolAllocator = struct {
    backing: std.mem.Allocator,
    buckets: [num_buckets][cap_per_bucket]?[*]u8 = @splat(@splat(null)),
    counts: [num_buckets]u8 = @splat(0),
    live_allocs: usize = 0,

    const min_shift = 6; // 64 bytes
    const max_shift = 24; // 16 MiB (covers prod core.State and Engine allocations)
    const num_buckets = max_shift - min_shift + 1;
    const cap_per_bucket = 16;
    const large_shift = 20; // > 1 MiB cached with smaller per-worker cap
    const large_cap = 2;

    fn capFor(b: usize) u8 {
        return if (b + min_shift > large_shift) large_cap else cap_per_bucket;
    }

    pub fn init(backing: std.mem.Allocator) PoolAllocator {
        return .{ .backing = backing };
    }

    pub fn deinit(self: *PoolAllocator) void {
        for (0..num_buckets) |b| {
            const sz: usize = @as(usize, 1) << @intCast(b + min_shift);
            const n = self.counts[b];
            for (0..n) |i| {
                if (self.buckets[b][i]) |ptr| self.backing.rawFree(ptr[0..sz], .@"16", 0);
            }
            self.counts[b] = 0;
        }
    }

    pub fn allocator(self: *PoolAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn bucketFor(len: usize, alignment: std.mem.Alignment) ?usize {
        if (len == 0 or len > (@as(usize, 1) << max_shift) or alignment.toByteUnits() > 16) return null;
        const min_sz: usize = @as(usize, 1) << min_shift;
        if (len <= min_sz) return 0;
        const ceil_pow2 = std.math.ceilPowerOfTwo(usize, len) catch return null;
        return @intCast(@ctz(ceil_pow2) - min_shift);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *PoolAllocator = @ptrCast(@alignCast(ctx));
        if (bucketFor(len, alignment)) |b| {
            if (self.counts[b] > 0) {
                self.counts[b] -= 1;
                const slot = self.buckets[b][self.counts[b]];
                self.buckets[b][self.counts[b]] = null;
                if (slot) |ptr| {
                    @memset(ptr[0..len], undefined);
                    self.live_allocs += 1;
                    return ptr;
                }
            }
            const sz: usize = @as(usize, 1) << @intCast(b + min_shift);
            const ptr = self.backing.rawAlloc(sz, .@"16", ra) orelse return null;
            self.live_allocs += 1;
            return ptr;
        }
        const ptr = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        if (len > 0) self.live_allocs += 1;
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *PoolAllocator = @ptrCast(@alignCast(ctx));
        if (bucketFor(memory.len, alignment) != null or bucketFor(new_len, alignment) != null) return false;
        if (!self.backing.rawResize(memory, alignment, new_len, ra)) return false;
        if (memory.len > 0 and new_len == 0) {
            std.debug.assert(self.live_allocs > 0);
            self.live_allocs -= 1;
        } else if (memory.len == 0 and new_len > 0) {
            self.live_allocs += 1;
        }
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *PoolAllocator = @ptrCast(@alignCast(ctx));
        if (bucketFor(memory.len, alignment) != null or bucketFor(new_len, alignment) != null) return null;
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ra) orelse return null;
        if (memory.len > 0 and new_len == 0) {
            std.debug.assert(self.live_allocs > 0);
            self.live_allocs -= 1;
        } else if (memory.len == 0 and new_len > 0) {
            self.live_allocs += 1;
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *PoolAllocator = @ptrCast(@alignCast(ctx));
        if (memory.len > 0) {
            std.debug.assert(self.live_allocs > 0);
            self.live_allocs -= 1;
        }
        if (bucketFor(memory.len, alignment)) |b| {
            for (0..self.counts[b]) |i| {
                std.debug.assert(self.buckets[b][i] != memory.ptr);
            }
            @memset(memory, undefined);
            if (self.counts[b] < capFor(b)) {
                self.buckets[b][self.counts[b]] = memory.ptr;
                self.counts[b] += 1;
                return;
            }
            const sz: usize = @as(usize, 1) << @intCast(b + min_shift);
            self.backing.rawFree(memory.ptr[0..sz], .@"16", ra);
            return;
        }
        self.backing.rawFree(memory, alignment, ra);
    }
};
