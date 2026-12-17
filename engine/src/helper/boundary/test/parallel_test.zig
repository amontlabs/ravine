const std = @import("std");

/// Thread-local size-class block cache over a `DebugAllocator` so parallel fuzz/model workers
/// avoid `mmap`/`munmap` contention while checking zero live leaks per task and on `deinit`.
pub const PoolAllocator = struct {
    backing: std.mem.Allocator,
    buckets: [num_buckets][cap_per_bucket]?[*]u8 = @splat(@splat(null)),
    counts: [num_buckets]u8 = @splat(0),
    live_allocs: usize = 0,

    const min_shift = 6; // 64 bytes
    const max_shift = 20; // 1 MiB
    const num_buckets = max_shift - min_shift + 1;
    const cap_per_bucket = 16;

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
            if (self.counts[b] < cap_per_bucket) {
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

/// Runs `worker_fn(worker_idx, n_workers, alloc, ctx)` across `n_workers` threads and asserts
/// zero memory leaks across all workers.
pub fn parallelWorkers(
    comptime max_workers: usize,
    item_count: usize,
    ctx: anytype,
    comptime worker_fn: fn (usize, usize, std.mem.Allocator, @TypeOf(ctx)) anyerror!void,
) !void {
    if (item_count == 0) return;
    const cpus = std.Thread.getCpuCount() catch 4;
    const n_workers = @min(max_workers, @min(item_count, @max(cpus, @as(usize, 1))));

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        idx: usize = 0,
        total_workers: usize = 1,
        ctx: @TypeOf(ctx) = undefined,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            var pool = PoolAllocator.init(self.dbg.allocator());
            defer pool.deinit();
            worker_fn(self.idx, self.total_workers, pool.allocator(), self.ctx) catch |err| {
                self.err = err;
                return;
            };
            if (pool.live_allocs != 0) {
                self.err = error.MemoryLeak;
            }
        }
    };

    var workers: [max_workers]Worker = @splat(.{});
    var threads: [max_workers]std.Thread = undefined;
    var spawned: usize = 0;
    var deinited = false;
    defer {
        for (0..spawned) |i| threads[i].join();
        if (!deinited) {
            for (0..n_workers) |i| _ = workers[i].dbg.deinit();
        }
    }
    for (0..n_workers) |i| {
        workers[i] = .{
            .idx = i,
            .total_workers = n_workers,
            .ctx = ctx,
        };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    spawned = 0;

    deinited = true;
    var leaked = false;
    for (0..n_workers) |i| {
        switch (workers[i].dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    for (workers[0..n_workers]) |w| {
        if (w.err) |err| return err;
    }
    if (leaked) return error.MemoryLeak;
}
