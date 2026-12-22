//! A computer's helper lock (`computers-linux-main-on-a-mac`, rule 1): an exclusive `flock` on the
//! file `lock` of the computer's folder, taken without waiting and held by the helper for as long
//! as it lives. The kernel lets go of it when the helper's process ends, however it ends, so a
//! free lock is the one proof that a helper is gone: never a pid, a socket path, or
//! `launchctl bootout` returning.
//!
//! `flock` locks belong to an open file, not to a process: two opens of the same file in one
//! process exclude each other, which is how the tests hold a lock against themselves.

const std = @import("std");
const io = @import("io");

const c = std.c;
const sys = io.sys;

/// The name of the lock file in a computer's folder.
pub const file_name = "lock";

pub const TakeError = sys.OpenError || error{LockFailed};
pub const ProbeError = TakeError;

/// A held lock. Closing its file lets it go.
pub const Lock = struct {
    fd: sys.Fd,

    pub fn release(l: *Lock) void {
        sys.close(l.fd);
        l.fd = -1;
    }
};

/// Takes the lock at `path` without waiting: null when another open file holds it. The file is
/// made when it is not there.
pub fn tryTake(path: [:0]const u8) TakeError!?Lock {
    const fd = try sys.open(path, .read_write_create);
    sys.lockExclusive(fd) catch |err| switch (err) {
        error.AlreadyLocked => {
            sys.close(fd);
            return null;
        },
        error.LockFailed => {
            sys.close(fd);
            return error.LockFailed;
        },
    };
    return .{ .fd = fd };
}

/// Whether no helper holds the lock at `path`: the engine takes a share of it and lets it go at
/// once. A helper that tries in that moment finds it held and tries again. A share, for only a
/// holder may be taken for one: two looks at once are not, and neither is the copy of a look's
/// descriptor that a program just forked has until it starts. A lock whose file is not there is
/// held by nobody, and the look does not make it: its computer's folder may be on its way out.
pub fn probeFree(path: [:0]const u8) ProbeError!bool {
    const fd = look(path) catch |err| switch (err) {
        error.NotFound => return true,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.LockFailed => |e| return e,
    } orelse return false;
    sys.close(fd);
    return true;
}

/// The lock file at `path`, open with a share of its lock; null when a helper holds it.
fn look(path: [:0]const u8) ProbeError!?sys.Fd {
    const fd = try sys.open(path, .read);
    while (true) {
        const rc = c.flock(fd, c.LOCK.SH | c.LOCK.NB);
        if (rc == 0) return fd;
        switch (c.errno(rc)) {
            .INTR => continue,
            .AGAIN => {
                sys.close(fd);
                return null;
            },
            else => {
                sys.close(fd);
                return error.LockFailed;
            },
        }
    }
}

const testing = std.testing;

test "one holder at a time, and a lock let go is free again" {
    const dir = try TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/{s}", .{ dir.path(), file_name });
    try testing.expect(try probeFree(path));
    var first = try tryTake(path) orelse return error.TestUnexpectedResult;
    try testing.expect((try tryTake(path)) == null);
    try testing.expect(!try probeFree(path));
    first.release();
    try testing.expect(try probeFree(path));
    var second = try tryTake(path) orelse return error.TestUnexpectedResult;
    second.release();
}

test "a look at the lock is not taken for a holder, by another look or by a copy of it" {
    const dir = try TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/{s}", .{ dir.path(), file_name });
    var first = (try tryTake(path)).?;
    first.release();
    // One that has not let go yet, as the descriptor a forked program has until it starts.
    const looking = (try look(path)).?;
    try testing.expect(try probeFree(path));
    // A helper that comes meanwhile tries again, and holds it once the look is over.
    try testing.expect((try tryTake(path)) == null);
    sys.close(looking);
    var held = (try tryTake(path)).?;
    defer held.release();
    try testing.expect((try look(path)) == null);
    try testing.expect(!try probeFree(path));
}

test "a look at a lock that is not there finds it free, and makes no file" {
    const dir = try TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/{s}", .{ dir.path(), file_name });
    try testing.expect(try probeFree(path));
    try testing.expectError(error.NotFound, sys.open(path, .read));
    // Nor where its folder is not there either.
    try testing.expect(try probeFree(try sys.pathZ(&buf, "{s}/gone/{s}", .{ dir.path(), file_name })));
}

/// A private directory for one test, removed with what it holds.
pub const TestDir = struct {
    buf: sys.PathBuf,
    len: usize,

    pub fn make() !TestDir {
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const base = sys.getenv("ATELIER_TMP") orelse "/tmp";
        var d: TestDir = .{ .buf = undefined, .len = 0 };
        const p = try sys.pathZ(&d.buf, "{s}/ravine-helper-{x}", .{ std.mem.trimEnd(u8, base, "/"), std.mem.readInt(u64, &rnd, .little) });
        d.len = p.len;
        try sys.mkdirExclusive(p);
        return d;
    }

    pub fn path(d: *const TestDir) [:0]const u8 {
        return d.buf[0..d.len :0];
    }

    pub fn remove(d: *const TestDir) void {
        const names = sys.listDir(testing.allocator, d.path()) catch return;
        defer sys.freeNames(testing.allocator, names);
        for (names) |name| {
            var buf: sys.PathBuf = undefined;
            const p = sys.pathZ(&buf, "{s}/{s}", .{ d.path(), name }) catch continue;
            sys.unlink(p) catch continue;
        }
        sys.rmdir(d.path()) catch return;
    }
};
