//! A private directory a test makes under the system's temporary directory and removes. A test
//! writes only there: never in the user's own `~/.ssh` or data.

const std = @import("std");
const sys = @import("sys.zig");
const proc = @import("proc.zig");

pub const TestDir = struct {
    buf: sys.PathBuf,
    len: usize,

    pub fn path(self: *const TestDir) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    /// Removes the directory and every file and directory of it, up to 16 levels deep.
    pub fn remove(self: *TestDir) void {
        sys.removeTreeQuiet(std.testing.allocator, self.path(), 16);
    }
};

/// Makes the directory. Its path has no link in it, but for `/tmp` itself on a Mac.
pub fn make() error{TestUnexpectedResult}!TestDir {
    var out: TestDir = .{ .buf = undefined, .len = 0 };
    var name_buf: [32]u8 = undefined;
    const name = sys.uniqueName(&name_buf, "ravine-test-") catch return error.TestUnexpectedResult;
    const p = sys.pathZ(&out.buf, "/tmp/{s}", .{name}) catch return error.TestUnexpectedResult;
    out.len = p.len;
    sys.mkdirExclusive(p) catch return error.TestUnexpectedResult;
    return out;
}

/// Writes `bytes` as the file `name` of `dir`, in place of what it held.
pub fn writeFile(dir: []const u8, name: []const u8, bytes: []const u8) !void {
    var buf: sys.PathBuf = undefined;
    const fd = try sys.open(try sys.pathZ(&buf, "{s}/{s}", .{ dir, name }), .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

/// Runs the program at `argv[0]`, which must end well, and returns what it said on both its streams,
/// in `out`.
pub fn outputOf(out: []u8, argv: [:null]const ?[*:0]const u8) ![]const u8 {
    const read_end, const write_end = try sys.pipe();
    defer sys.close(read_end);
    const started = proc.spawn(.{
        .path = std.mem.span(argv[0].?),
        .argv = argv.ptr,
        .stdin = .dev_null,
        .stdout = .{ .fd = write_end },
        .stderr = .{ .fd = write_end },
    });
    sys.close(write_end);
    const pid = try started;
    const said = out[0..try sys.readFull(read_end, out)];
    try std.testing.expectEqual(proc.Ended{ .exited = 0 }, proc.wait(pid));
    return said;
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
    const started = for (&workers, &threads, 0..) |*w, *thread, i| {
        w.idx = i;
        w.ctx = ctx;
        thread.* = std.Thread.spawn(.{}, Worker.run, .{w}) catch |err| break err;
        spawned += 1;
    } else {};
    for (threads[0..spawned]) |thread| thread.join();
    var leaked = false;
    for (&workers) |*w| switch (w.gpa.deinit()) {
        .leak => leaked = true,
        .ok => {},
    };
    try started;
    for (workers) |w| {
        if (w.err) |err| return err;
    }
    try std.testing.expect(!leaked);
}
