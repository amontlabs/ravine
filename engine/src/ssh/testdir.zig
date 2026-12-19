//! A private directory a test makes under the system's temporary directory and removes. The tests
//! of this module write only here: never in the user's own `~/.ssh`.

const std = @import("std");
const io = @import("io");

const sys = io.sys;

pub const TestDir = struct {
    buf: sys.PathBuf,
    len: usize,

    pub fn path(self: *const TestDir) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    /// Removes the directory and every file and directory of it, up to 5 levels deep.
    pub fn remove(self: *TestDir) void {
        sys.removeTreeQuiet(std.testing.allocator, self.path(), 5);
    }
};

/// Makes the directory.
pub fn make() error{TestUnexpectedResult}!TestDir {
    var out: TestDir = .{ .buf = undefined, .len = 0 };
    var rnd: [8]u8 = undefined;
    sys.randomBytes(&rnd) catch return error.TestUnexpectedResult;
    const p = sys.pathZ(&out.buf, "/tmp/ravine-ssh-{x}", .{std.mem.readInt(u64, &rnd, .little)}) catch return error.TestUnexpectedResult;
    out.len = p.len;
    sys.mkdirExclusive(p) catch return error.TestUnexpectedResult;
    return out;
}

/// Runs `count` indexed test cases in parallel threads, each with its own leak-checked allocator.
pub fn runCasesParallel(
    comptime count: usize,
    ctx: anytype,
    comptime func: fn (usize, std.mem.Allocator, @TypeOf(ctx)) anyerror!void,
) !void {
    const Worker = struct {
        idx: usize = 0,
        ctx: @TypeOf(ctx) = undefined,
        gpa: std.heap.DebugAllocator(.{}) = .init,
        err: ?anyerror = null,

        fn run(w: *@This()) void {
            func(w.idx, w.gpa.allocator(), w.ctx) catch |err| {
                w.err = err;
            };
        }
    };
    var workers: [count]Worker = @splat(.{});
    var threads: [count]std.Thread = undefined;
    var spawned: usize = 0;
    var deinited = false;
    defer {
        for (0..spawned) |i| threads[i].join();
        if (!deinited) {
            for (0..count) |i| _ = workers[i].gpa.deinit();
        }
    }
    for (0..count) |i| {
        workers[i] = .{ .idx = i, .ctx = ctx };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    spawned = 0;
    deinited = true;
    var leaked = false;
    for (0..count) |i| {
        switch (workers[i].gpa.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    for (workers) |w| {
        if (w.err) |err| return err;
    }
    try std.testing.expect(!leaked);
}
