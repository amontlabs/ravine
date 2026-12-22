const std = @import("std");

const parallel = @import("recorder").parallel_test;

/// Fails each allocation of `Fixture.step(gpa)` in turn, as `std.testing.checkAllAllocationFailures`
/// does, on one fixture for each worker: `init(setup_gpa)` once, `step` for each allocation, and
/// `deinit()` once. A step whose allocation failed returns `OutOfMemory` and leaks nothing.
pub fn checkAllAllocationFailures(comptime Thread: type, comptime Fixture: type) !void {
    try sweepAllocations(Thread, struct {
        fixture: Fixture,

        pub const item_count = 1;

        pub fn init(self: *@This(), setup_gpa: std.mem.Allocator) !void {
            try self.fixture.init(setup_gpa);
        }

        pub fn deinit(self: *@This()) void {
            self.fixture.deinit();
        }

        pub fn probeItem(self: *@This(), _: usize, failing: *std.testing.FailingAllocator) !usize {
            try self.fixture.step(failing.allocator());
            return failing.alloc_index;
        }

        pub fn checkAt(self: *@This(), _: usize, failing: *std.testing.FailingAllocator, at: usize, is_final: bool) !void {
            failing.fail_index = at;
            if (self.fixture.step(failing.allocator())) |_| {
                if (is_final) return;
                return if (failing.has_induced_failure) error.SwallowedOutOfMemoryError else error.NondeterministicMemoryUsage;
            } else |err| switch (err) {
                error.OutOfMemory => if (is_final) return err,
                else => return err,
            }
        }
    });
}

/// Checks each item `0..Fixture.item_count` of a fixture at every allocation it makes: each
/// failed in turn, then none, on one fixture for each worker. What an item allocates in the
/// probe and in a worker is the same, and nothing leaks.
pub fn sweepAllocations(comptime Thread: type, comptime Fixture: type) !void {
    var counts: [Fixture.item_count]usize = @splat(0);
    var total_work: usize = 0;
    {
        var setup_pool = parallel.PoolAllocator.init(std.testing.allocator);
        defer setup_pool.deinit();
        var probe_fail_pool = parallel.PoolAllocator.init(std.testing.allocator);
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

    const n_workers = parallel.workersFor(Thread, total_work);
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
            var setup_pool = parallel.PoolAllocator.init(self.setup_dbg.allocator());
            defer setup_pool.deinit();
            var fail_pool = parallel.PoolAllocator.init(self.fail_dbg.allocator());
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
        workers: [parallel.workers_max]Worker = @splat(.{}),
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
    try parallel.onThreads(Thread, n_workers, &ctx, WorkersCtx.step);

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
