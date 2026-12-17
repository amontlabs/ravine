const std = @import("std");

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
    const large_cap = 4;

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

pub const WorkerStep = *const fn (*anyopaque, usize) void;
pub const ParallelSpawn = *const fn (n: usize, ctx: *anyopaque, step: WorkerStep) anyerror!void;

/// Parallel equivalent of `std.testing.checkAllAllocationFailures` for pure `SimSys`-based
/// functions that accept `(setup_gpa, fail_gpa)`.
pub fn checkAllAllocationFailuresParallel(
    comptime test_fn: fn (setup_gpa: std.mem.Allocator, gpa: std.mem.Allocator) anyerror!void,
    cpus: usize,
    spawn_workers: ParallelSpawn,
) !void {
    const needed_alloc_count = blk: {
        var setup_pool = PoolAllocator.init(std.testing.allocator);
        defer setup_pool.deinit();
        var probe_fail_pool = PoolAllocator.init(std.testing.allocator);
        defer probe_fail_pool.deinit();
        var failing = std.testing.FailingAllocator.init(probe_fail_pool.allocator(), .{
            .resize_fail_index = 0,
        });
        try test_fn(setup_pool.allocator(), failing.allocator());
        try std.testing.expectEqual(@as(usize, 0), setup_pool.live_allocs);
        try std.testing.expectEqual(@as(usize, 0), probe_fail_pool.live_allocs);
        break :blk failing.alloc_index;
    };
    if (needed_alloc_count == 0) return;

    const workers_max = 16;
    const n_workers = @min(workers_max, @min(needed_alloc_count, @max(cpus, @as(usize, 1))));
    var next_idx: std.atomic.Value(usize) = .init(0);
    var stop_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize));

    const Worker = struct {
        setup_dbg: std.heap.DebugAllocator(.{}) = .init,
        fail_dbg: std.heap.DebugAllocator(.{}) = .init,
        fail_idx: usize = std.math.maxInt(usize),
        err: ?anyerror = null,

        fn run(self: *@This(), total: usize, next: *std.atomic.Value(usize), stop: *std.atomic.Value(usize)) void {
            var setup_pool = PoolAllocator.init(self.setup_dbg.allocator());
            defer setup_pool.deinit();
            var fail_pool = PoolAllocator.init(self.fail_dbg.allocator());
            defer fail_pool.deinit();

            while (true) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= total or idx >= stop.load(.acquire)) return;
                var failing = std.testing.FailingAllocator.init(fail_pool.allocator(), .{
                    .fail_index = idx,
                    .resize_fail_index = 0,
                });
                if (test_fn(setup_pool.allocator(), failing.allocator())) |_| {
                    self.err = if (failing.has_induced_failure)
                        error.SwallowedOutOfMemoryError
                    else
                        error.NondeterministicMemoryUsage;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                } else |err| switch (err) {
                    error.OutOfMemory => {
                        if (failing.allocated_bytes != failing.freed_bytes or setup_pool.live_allocs != 0 or fail_pool.live_allocs != 0) {
                            self.err = error.MemoryLeakDetected;
                            self.fail_idx = idx;
                            _ = stop.fetchMin(idx, .acq_rel);
                            return;
                        }
                    },
                    else => {
                        self.err = err;
                        self.fail_idx = idx;
                        _ = stop.fetchMin(idx, .acq_rel);
                        return;
                    },
                }
            }
        }
    };

    const WorkersCtx = struct {
        workers: [workers_max]Worker = @splat(.{}),
        total: usize,
        next: *std.atomic.Value(usize),
        stop: *std.atomic.Value(usize),

        fn step(raw: *anyopaque, idx: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.workers[idx].run(self.total, self.next, self.stop);
        }
    };

    var ctx: WorkersCtx = .{
        .total = needed_alloc_count,
        .next = &next_idx,
        .stop = &stop_at,
    };
    var deinited = false;
    defer if (!deinited) {
        for (0..n_workers) |i| {
            _ = ctx.workers[i].setup_dbg.deinit();
            _ = ctx.workers[i].fail_dbg.deinit();
        }
    };
    try spawn_workers(n_workers, &ctx, WorkersCtx.step);

    deinited = true;
    var leaked = false;
    for (0..n_workers) |i| {
        switch (ctx.workers[i].setup_dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
        switch (ctx.workers[i].fail_dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    var best_idx: usize = std.math.maxInt(usize);
    var best_err: ?anyerror = null;
    for (ctx.workers[0..n_workers]) |w| {
        if (w.err) |err| if (w.fail_idx < best_idx) {
            best_idx = w.fail_idx;
            best_err = err;
        };
    }
    if (best_err) |err| {
        std.debug.print("fail_index {d}/{d} failed: {t}\n", .{ best_idx, needed_alloc_count, err });
        return err;
    }
    if (leaked) return error.MemoryLeakDetected;
}

/// Parallel equivalent of `std.testing.checkAllAllocationFailures` that initializes one reusable
/// `Fixture` per worker thread (`init(setup_gpa)` once, `step(fail_gpa)` per allocation index,
/// `deinit()` once), while verifying zero leaks on both pools and probe/worker allocator parity.
pub fn checkAllAllocationFailuresWithFixture(
    comptime Fixture: type,
    cpus: usize,
    spawn_workers: ParallelSpawn,
) !void {
    const needed_alloc_count = blk: {
        var setup_pool = PoolAllocator.init(std.testing.allocator);
        defer setup_pool.deinit();
        var probe_fail_pool = PoolAllocator.init(std.testing.allocator);
        defer probe_fail_pool.deinit();
        var count: usize = 0;
        {
            var fixture: Fixture = undefined;
            try fixture.init(setup_pool.allocator());
            defer fixture.deinit();
            var failing = std.testing.FailingAllocator.init(probe_fail_pool.allocator(), .{
                .resize_fail_index = 0,
            });
            try fixture.step(failing.allocator());
            try std.testing.expectEqual(@as(usize, 0), probe_fail_pool.live_allocs);
            count = failing.alloc_index;
        }
        try std.testing.expectEqual(@as(usize, 0), setup_pool.live_allocs);
        break :blk count;
    };
    if (needed_alloc_count == 0) return;

    const workers_max = 16;
    const n_workers = @min(workers_max, @min(needed_alloc_count, @max(cpus, @as(usize, 1))));
    var next_idx: std.atomic.Value(usize) = .init(0);
    var stop_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize));

    const Worker = struct {
        setup_dbg: std.heap.DebugAllocator(.{}) = .init,
        fail_dbg: std.heap.DebugAllocator(.{}) = .init,
        fail_idx: usize = std.math.maxInt(usize),
        err: ?anyerror = null,

        fn run(self: *@This(), total: usize, next: *std.atomic.Value(usize), stop: *std.atomic.Value(usize)) void {
            var setup_pool = PoolAllocator.init(self.setup_dbg.allocator());
            defer setup_pool.deinit();
            var fail_pool = PoolAllocator.init(self.fail_dbg.allocator());
            defer fail_pool.deinit();

            {
                var fixture: Fixture = undefined;
                fixture.init(setup_pool.allocator()) catch |err| {
                    self.err = err;
                    self.fail_idx = 0;
                    _ = stop.fetchMin(0, .acq_rel);
                    return;
                };
                defer fixture.deinit();

                while (true) {
                    const idx = next.fetchAdd(1, .monotonic);
                    if (idx >= total or idx >= stop.load(.acquire)) break;
                    var failing = std.testing.FailingAllocator.init(fail_pool.allocator(), .{
                        .fail_index = idx,
                        .resize_fail_index = 0,
                    });
                    if (fixture.step(failing.allocator())) |_| {
                        self.err = if (failing.has_induced_failure)
                            error.SwallowedOutOfMemoryError
                        else
                            error.NondeterministicMemoryUsage;
                        self.fail_idx = idx;
                        _ = stop.fetchMin(idx, .acq_rel);
                        break;
                    } else |err| switch (err) {
                        error.OutOfMemory => {
                            if (failing.allocated_bytes != failing.freed_bytes or fail_pool.live_allocs != 0) {
                                self.err = error.MemoryLeakDetected;
                                self.fail_idx = idx;
                                _ = stop.fetchMin(idx, .acq_rel);
                                break;
                            }
                        },
                        else => {
                            self.err = err;
                            self.fail_idx = idx;
                            _ = stop.fetchMin(idx, .acq_rel);
                            break;
                        },
                    }
                }
            }
            if (self.err == null and (setup_pool.live_allocs != 0 or fail_pool.live_allocs != 0)) {
                self.err = error.MemoryLeakDetected;
                self.fail_idx = total;
            }
        }
    };

    const WorkersCtx = struct {
        workers: [workers_max]Worker = @splat(.{}),
        total: usize,
        next: *std.atomic.Value(usize),
        stop: *std.atomic.Value(usize),

        fn step(raw: *anyopaque, idx: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.workers[idx].run(self.total, self.next, self.stop);
        }
    };

    var ctx: WorkersCtx = .{
        .total = needed_alloc_count,
        .next = &next_idx,
        .stop = &stop_at,
    };
    var deinited = false;
    defer if (!deinited) {
        for (0..n_workers) |i| {
            _ = ctx.workers[i].setup_dbg.deinit();
            _ = ctx.workers[i].fail_dbg.deinit();
        }
    };
    try spawn_workers(n_workers, &ctx, WorkersCtx.step);

    deinited = true;
    var leaked = false;
    for (0..n_workers) |i| {
        switch (ctx.workers[i].setup_dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
        switch (ctx.workers[i].fail_dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    var best_idx: usize = std.math.maxInt(usize);
    var best_err: ?anyerror = null;
    for (ctx.workers[0..n_workers]) |w| {
        if (w.err) |err| if (w.fail_idx < best_idx) {
            best_idx = w.fail_idx;
            best_err = err;
        };
    }
    if (best_err) |err| {
        std.debug.print("fail_index {d}/{d} failed: {t}\n", .{ best_idx, needed_alloc_count, err });
        return err;
    }
    if (leaked) return error.MemoryLeakDetected;
}

/// Parallel indexed OOM sweep for multi-read fixtures where each item `0..Fixture.item_count`
/// must be checked at every allocation `0..needed[item]` (failing) plus `needed[item]` (succeeding
/// with memory on the same engine), keeping probe and worker allocator parity and zero leaks.
pub fn runIndexedOomSweepParallel(
    comptime Fixture: type,
    cpus: usize,
    spawn_workers: ParallelSpawn,
) !void {
    var counts: [Fixture.item_count]usize = @splat(0);
    var total_work: usize = 0;
    {
        var setup_pool = PoolAllocator.init(std.testing.allocator);
        defer setup_pool.deinit();
        var probe_fail_pool = PoolAllocator.init(std.testing.allocator);
        defer probe_fail_pool.deinit();
        {
            var fixture: Fixture = undefined;
            try fixture.init(setup_pool.allocator());
            defer fixture.deinit();
            for (0..Fixture.item_count) |item_idx| {
                var failing = std.testing.FailingAllocator.init(probe_fail_pool.allocator(), .{
                    .resize_fail_index = 0,
                });
                const needed = try fixture.probeItem(item_idx, &failing);
                try std.testing.expectEqual(@as(usize, 0), probe_fail_pool.live_allocs);
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                counts[item_idx] = needed;
                total_work += needed + 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 0), setup_pool.live_allocs);
    }
    if (total_work == 0) return;

    const workers_max = 16;
    const n_workers = @min(workers_max, @min(total_work, @max(cpus, @as(usize, 1))));
    var next_work: std.atomic.Value(usize) = .init(0);
    var stop_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize));

    const Worker = struct {
        setup_dbg: std.heap.DebugAllocator(.{}) = .init,
        fail_dbg: std.heap.DebugAllocator(.{}) = .init,
        fail_work: usize = std.math.maxInt(usize),
        fail_item: usize = 0,
        fail_at: usize = 0,
        err: ?anyerror = null,

        fn run(
            self: *@This(),
            item_counts: *const [Fixture.item_count]usize,
            total: usize,
            next: *std.atomic.Value(usize),
            stop: *std.atomic.Value(usize),
        ) void {
            var setup_pool = PoolAllocator.init(self.setup_dbg.allocator());
            defer setup_pool.deinit();
            var fail_pool = PoolAllocator.init(self.fail_dbg.allocator());
            defer fail_pool.deinit();

            {
                var fixture: Fixture = undefined;
                fixture.init(setup_pool.allocator()) catch |err| {
                    self.err = err;
                    self.fail_work = 0;
                    _ = stop.fetchMin(0, .acq_rel);
                    return;
                };
                defer fixture.deinit();

                while (true) {
                    const w = next.fetchAdd(1, .monotonic);
                    if (w >= total or w >= stop.load(.acquire)) break;
                    var rem = w;
                    var item_idx: usize = 0;
                    while (item_idx < Fixture.item_count) : (item_idx += 1) {
                        const span = item_counts[item_idx] + 1;
                        if (rem < span) break;
                        rem -= span;
                    }
                    const at = rem;
                    const is_final = at == item_counts[item_idx];
                    var failing = std.testing.FailingAllocator.init(fail_pool.allocator(), .{
                        .resize_fail_index = 0,
                    });
                    fixture.checkAt(item_idx, &failing, at, is_final) catch |err| {
                        self.err = err;
                        self.fail_work = w;
                        self.fail_item = item_idx;
                        self.fail_at = at;
                        _ = stop.fetchMin(w, .acq_rel);
                        break;
                    };
                    if (failing.allocated_bytes != failing.freed_bytes or fail_pool.live_allocs != 0) {
                        self.err = error.MemoryLeakDetected;
                        self.fail_work = w;
                        self.fail_item = item_idx;
                        self.fail_at = at;
                        _ = stop.fetchMin(w, .acq_rel);
                        break;
                    }
                }
            }
            if (self.err == null and (setup_pool.live_allocs != 0 or fail_pool.live_allocs != 0)) {
                self.err = error.MemoryLeakDetected;
                self.fail_work = total;
            }
        }
    };

    const WorkersCtx = struct {
        workers: [workers_max]Worker = @splat(.{}),
        counts: *const [Fixture.item_count]usize,
        total: usize,
        next: *std.atomic.Value(usize),
        stop: *std.atomic.Value(usize),

        fn step(raw: *anyopaque, idx: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.workers[idx].run(self.counts, self.total, self.next, self.stop);
        }
    };

    var ctx: WorkersCtx = .{
        .counts = &counts,
        .total = total_work,
        .next = &next_work,
        .stop = &stop_at,
    };
    var deinited = false;
    defer if (!deinited) {
        for (0..n_workers) |i| {
            _ = ctx.workers[i].setup_dbg.deinit();
            _ = ctx.workers[i].fail_dbg.deinit();
        }
    };
    try spawn_workers(n_workers, &ctx, WorkersCtx.step);

    deinited = true;
    var leaked = false;
    for (0..n_workers) |i| {
        switch (ctx.workers[i].setup_dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
        switch (ctx.workers[i].fail_dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    var best_work: usize = std.math.maxInt(usize);
    var best_err: ?anyerror = null;
    var best_item: usize = 0;
    var best_at: usize = 0;
    for (ctx.workers[0..n_workers]) |w| {
        if (w.err) |err| if (w.fail_work < best_work) {
            best_work = w.fail_work;
            best_err = err;
            best_item = w.fail_item;
            best_at = w.fail_at;
        };
    }
    if (best_err) |err| {
        std.debug.print("item {d} fail_index {d} failed: {t}\n", .{ best_item, best_at, err });
        return err;
    }
    if (leaked) return error.MemoryLeakDetected;
}
