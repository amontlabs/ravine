const std = @import("std");
const io = @import("io");
const recorder = @import("recorder.zig");
const parallel = @import("parallel_test.zig");

const sys = io.sys;
const SimSys = io.sim_sys.SimSys;
const Scope = recorder.Scope;
const Query = recorder.Query;
const testing = std.testing;

/// Parallel version of `expectSameReads` for multi-megabyte scopes: snapshots the immutable
/// record once and fans the 200 queries across worker threads with per-worker `SimSys` clones.
pub fn expectSameReadsParallel(
    comptime Thread: type,
    ops: *const sys.Sys,
    scope: *const Scope,
    r: std.Random,
    t0: i64,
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

    const n_workers = parallel.workersFor(Thread, queries.len);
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
        workers: [parallel.workers_max]Worker = @splat(.{}),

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
    try parallel.onThreads(Thread, n_workers, &ctx, WorkersCtx.step);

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
