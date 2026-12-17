const std = @import("std");
const io = @import("io");
const recorder = @import("recorder.zig");

const sys = io.sys;
const SimSys = io.sim_sys.SimSys;
const Scope = recorder.Scope;
const Query = recorder.Query;
const testing = std.testing;

pub const WorkerStep = *const fn (*anyopaque, usize) void;
pub const ParallelSpawn = *const fn (n: usize, ctx: *anyopaque, step: WorkerStep) anyerror!void;

/// Parallel version of `expectSameReads` for multi-megabyte scopes: snapshots the immutable
/// record once and fans the 200 queries across worker threads with per-worker `SimSys` clones.
pub fn expectSameReadsParallel(
    ops: *const sys.Sys,
    scope: *const Scope,
    r: std.Random,
    t0: i64,
    cpus: usize,
    spawn_workers: ParallelSpawn,
) !void {
    const gpa = testing.allocator;
    const lines = scope.next_seq - 1;
    var seq: u64 = 1;
    for (scope.blocks.items) |b| {
        try testing.expectEqual(seq, b.seq);
        seq += b.lines;
    }
    try testing.expectEqual(scope.next_seq, seq);

    var queries: [200]Query = undefined;
    for (&queries) |*q| {
        const span: i64 = @intCast(lines + 200);
        q.* = .{
            .since_ns = if (r.boolean()) t0 + r.intRangeAtMost(i64, -100, span) * std.time.ns_per_s else null,
            .until_ns = if (r.uintLessThan(u8, 3) == 0) t0 + r.intRangeAtMost(i64, -100, span) * std.time.ns_per_s else null,
            .kinds = if (r.uintLessThan(u8, 3) == 0) r.int(u64) else null,
            .is = switch (r.uintLessThan(u8, 3)) {
                0 => null,
                1 => .fact,
                else => .report,
            },
            .limit = if (r.boolean()) r.uintAtMost(u32, 300) else null,
            .after_seq = if (r.boolean()) r.uintAtMost(u64, lines + 2) else null,
            .byte_budget = if (r.boolean()) r.intRangeAtMost(usize, 1, 200_000) else null,
        };
    }

    const FileCopy = struct {
        name: []const u8,
        bytes: []u8,
    };
    const names = try ops.listDir(gpa, scope.dirZ());
    defer sys.freeNames(gpa, names);
    const files = try gpa.alloc(FileCopy, names.len);
    var filled: usize = 0;
    defer {
        for (files[0..filled]) |f| gpa.free(f.bytes);
        gpa.free(files);
    }
    for (names) |name| {
        var pbuf: sys.PathBuf = undefined;
        const p = try sys.pathZ(&pbuf, "{s}/{s}", .{ scope.dirZ(), name });
        const bytes = try ops.readFileAlloc(gpa, p, std.math.maxInt(u32));
        files[filled] = .{ .name = name, .bytes = bytes };
        filled += 1;
    }

    const workers_max = 16;
    const n_workers = @min(workers_max, @max(@as(usize, 1), cpus));
    var next_idx: std.atomic.Value(usize) = .init(0);
    var failed_flag: std.atomic.Value(bool) = .init(false);

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        files: []const FileCopy = &.{},
        base_scope: *const Scope = undefined,
        queries: []const Query = &.{},
        next_idx: *std.atomic.Value(usize) = undefined,
        failed_flag: *std.atomic.Value(bool) = undefined,
        bad_query: ?Query = null,
        mismatch: bool = false,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            const w_gpa = self.dbg.allocator();
            var w_sim: SimSys = .init(w_gpa, .{});
            defer w_sim.deinit();
            w_sim.mkdirDurable(self.base_scope.dirZ());
            const w_ops = w_sim.ops();
            for (self.files) |f| {
                w_ops.writeFileAtomic(self.base_scope.dirZ(), f.name, f.bytes) catch |err| {
                    self.err = err;
                    self.failed_flag.store(true, .release);
                    return;
                };
            }
            var w_scope = self.base_scope.*;
            w_scope.fd = -1;
            w_scope.gpa = w_gpa;
            w_scope.ops = &w_ops;
            w_scope.scratch = null;

            var want: std.ArrayList(u8) = .empty;
            defer want.deinit(w_gpa);
            var got: std.ArrayList(u8) = .empty;
            defer got.deinit(w_gpa);

            while (!self.failed_flag.load(.acquire)) {
                const i = self.next_idx.fetchAdd(1, .monotonic);
                if (i >= self.queries.len) break;
                const q = self.queries[i];
                want.clearRetainingCapacity();
                got.clearRetainingCapacity();
                const want_page = recorder.queryWithSys(w_gpa, &w_ops, w_scope.dirZ(), w_scope.computer, q, &want) catch |err| {
                    self.err = err;
                    self.failed_flag.store(true, .release);
                    return;
                };
                const got_page = w_scope.query(w_gpa, q, &got) catch |err| {
                    self.err = err;
                    self.failed_flag.store(true, .release);
                    return;
                };
                if (!std.meta.eql(want_page, got_page)) {
                    self.bad_query = q;
                    self.err = error.TestExpectedEqual;
                    self.failed_flag.store(true, .release);
                    return;
                }
                if (!std.mem.eql(u8, want.items, got.items)) {
                    self.mismatch = true;
                    self.bad_query = q;
                    self.err = error.TestExpectedEqual;
                    self.failed_flag.store(true, .release);
                    return;
                }
            }
            w_sim.expectNoLeaks() catch |err| {
                self.err = err;
                self.failed_flag.store(true, .release);
            };
        }
    };

    const WorkersCtx = struct {
        workers: [workers_max]Worker = @splat(.{}),

        fn step(raw: *anyopaque, idx: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.workers[idx].run();
        }
    };

    var ctx: WorkersCtx = .{};
    var deinited = false;
    defer if (!deinited) {
        for (0..n_workers) |i| _ = ctx.workers[i].dbg.deinit();
    };
    for (0..n_workers) |i| {
        ctx.workers[i] = .{
            .files = files,
            .base_scope = scope,
            .queries = &queries,
            .next_idx = &next_idx,
            .failed_flag = &failed_flag,
        };
    }
    try spawn_workers(n_workers, &ctx, WorkersCtx.step);

    deinited = true;
    var leaked = false;
    for (0..n_workers) |i| {
        switch (ctx.workers[i].dbg.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    if (leaked) return error.MemoryLeak;
    for (ctx.workers[0..n_workers]) |w| {
        if (w.err) |err| {
            if (w.bad_query) |q| std.debug.print("query {any} (mismatch={})\n", .{ q, w.mismatch });
            return err;
        }
    }
}

/// Thread-local size-class block cache over a `DebugAllocator` so high-churn short-lived query
/// arenas avoid millions of `mmap`/`munmap` syscalls across workers while still asserting zero
/// live allocations per task and zero leaks on `deinit`.
pub const PoolAllocator = struct {
    backing: std.mem.Allocator,
    buckets: [num_buckets][cap_per_bucket]?[*]u8 = @splat(@splat(null)),
    counts: [num_buckets]u8 = @splat(0),
    live_allocs: usize = 0,

    const min_shift = 6; // 64 bytes
    const max_shift = 18; // 256 KiB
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
