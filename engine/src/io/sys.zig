//! The engine's calls to the operating system, through libc. Every failure is named; a write or a
//! flush that fails is `WriteFailed`, which stops the engine.
//!
//! A flush on macOS is `fcntl(F_FULLFSYNC)`: plain `fsync` hands the data to the drive, which may
//! keep it in its cache and write it out of order, so nothing would survive a power cut. A volume
//! that refuses `F_FULLFSYNC` makes the flush fail: the engine never acknowledges a write that
//! is not durable. On Linux a flush is `fdatasync`, and `fsync` for a directory.
//!
//! `Sys` puts every call the engine's files, clocks, user and entropy need behind one interface,
//! so that a test can run the same code on a simulated machine (`sim_sys.zig`). `real` is libc,
//! through the functions of this file.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
/// This file, so that the functions of `real` can call the free functions they share names with.
const file = @This();
const peer_auth = @import("peer_auth.zig");
const testdir = @import("testdir.zig");

pub const Fd = c.fd_t;
pub const Uid = c.uid_t;

pub const is_darwin = builtin.os.tag.isDarwin();

pub const path_max = 1024;
/// A path as libc takes it, ended by a zero byte.
pub const PathBuf = [path_max:0]u8;

pub const WriteError = error{WriteFailed};
pub const ReadError = error{ReadFailed};
pub const OpenError = error{ NotFound, AccessDenied, OpenFailed, NameTooLong, AlreadyExists };
/// A clock that cannot be read: never a time of 0 in its place.
pub const ClockError = error{ClockFailed};
/// The system gave no random bytes: the engine makes no id or key of its own without them.
pub const EntropyError = error{EntropyFailed};
pub const ListError = OpenError || error{OutOfMemory};
pub const ReadFileError = OpenError || ReadError || error{ OutOfMemory, TooLarge };

/// Builds a zero-ended path from `fmt` in `buf`.
pub fn pathZ(buf: *PathBuf, comptime fmt: []const u8, args: anytype) error{NameTooLong}![:0]const u8 {
    return std.mem.printSentinel(buf[0..path_max], fmt, args, 0) catch |err| switch (err) {
        error.NoSpaceLeft => error.NameTooLong,
    };
}

fn errnoOf(rc: anytype) c.E {
    return c.errno(rc);
}

pub fn close(fd: Fd) void {
    _ = c.close(fd);
}

pub const OpenMode = enum { read, write_create, write_existing, read_write_create, read_write_new, create_exclusive, append_create };

/// Opens the regular file at `path`. Anything else there, a FIFO, a device, a socket or a
/// directory, is `AccessDenied`, and never waited on: it is opened without waiting, which a
/// regular file ignores, and looked at before it is handed out. `.create_exclusive` can only
/// succeed by creating a new regular file (`O_CREAT|O_EXCL|O_NOFOLLOW`), so it needs 1 syscall.
pub fn open(path: [:0]const u8, mode: OpenMode) OpenError!Fd {
    return openUnder(c.AT.FDCWD, path, mode);
}

/// `open` of a path under an already-open directory descriptor `dir`, without following symlinks.
pub fn openAt(dir: Fd, name: [:0]const u8, mode: OpenMode) OpenError!Fd {
    return openUnder(dir, name, mode);
}

/// `open` of a path under the directory `dir`.
fn openUnder(dir: Fd, path: [:0]const u8, mode: OpenMode) OpenError!Fd {
    var flags: c.O = .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = mode != .create_exclusive };
    switch (mode) {
        .read => flags.ACCMODE = .RDONLY,
        .write_create => {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.TRUNC = true;
        },
        .write_existing => flags.ACCMODE = .WRONLY,
        .read_write_create => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
        },
        .read_write_new => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
            flags.TRUNC = true;
        },
        // A file that must not exist yet: never one an attacker or an older run put there.
        .create_exclusive => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
            flags.EXCL = true;
        },
        .append_create => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
            flags.APPEND = true;
        },
    }
    while (true) {
        const rc = c.openat(dir, path.ptr, flags, @as(c.mode_t, 0o600));
        if (rc >= 0) {
            if (mode == .create_exclusive) return rc;
            return regularFile(rc, mode == .append_create);
        }
        switch (errnoOf(rc)) {
            .INTR => continue,
            .NOENT => return error.NotFound,
            .ACCES, .PERM, .LOOP => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .EXIST => return error.AlreadyExists,
            else => return error.OpenFailed,
        }
    }
}

/// `fd` when it is a regular file, set to wait again as a file opened plainly does; else it is
/// closed and refused. Status flags are set directly without a redundant `F_GETFL`.
fn regularFile(fd: Fd, append: bool) OpenError!Fd {
    errdefer close(fd);
    const st = rawStatAt(fd, null) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.NameTooLong, error.StatFailed => return error.OpenFailed,
    };
    if (st.mode & c.S.IFMT != c.S.IFREG) return error.AccessDenied;
    const status_flags: c.O = .{ .APPEND = append };
    if (c.fcntl(fd, c.F.SETFL, @as(c_int, @bitCast(status_flags))) < 0) return error.OpenFailed;
    return fd;
}

pub fn openDir(path: [:0]const u8) OpenError!Fd {
    return openDirAs(c.AT.FDCWD, path, false);
}

/// Opens the directory `name` under an already-open directory descriptor `dir`, with
/// `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`.
pub fn openDirAt(dir: Fd, name: [:0]const u8) OpenError!Fd {
    return openDirUnder(dir, name);
}

/// Opens the directory `name` of the directory `dir`, which is no link.
fn openDirUnder(dir: Fd, name: [:0]const u8) OpenError!Fd {
    return openDirAs(dir, name, false);
}

fn openDirAs(dir: Fd, path: [:0]const u8, follow: bool) OpenError!Fd {
    const flags: c.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true, .NOFOLLOW = !follow };
    while (true) {
        const rc = c.openat(dir, path.ptr, flags, @as(c.mode_t, 0));
        if (rc >= 0) return rc;
        switch (errnoOf(rc)) {
            .INTR => continue,
            .NOENT => return error.NotFound,
            .ACCES, .PERM, .LOOP, .NOTDIR => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            else => return error.OpenFailed,
        }
    }
}

pub fn writeAll(fd: Fd, bytes: []const u8) WriteError!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.WriteFailed,
        };
        if (rc == 0) return error.WriteFailed;
        done += @intCast(rc);
    }
}

pub fn pwriteAll(fd: Fd, bytes: []const u8, offset: u64) WriteError!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const at = std.math.cast(c.off_t, offset + done) orelse return error.WriteFailed;
        const rc = c.pwrite(fd, bytes[done..].ptr, bytes.len - done, at);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.WriteFailed,
        };
        if (rc == 0) return error.WriteFailed;
        done += @intCast(rc);
    }
}

/// Reads until `buf` is full or the end of the file; returns the bytes read.
pub fn readFull(fd: Fd, buf: []u8) ReadError!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = c.read(fd, buf[done..].ptr, buf.len - done);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.ReadFailed,
        };
        if (rc == 0) break;
        done += @intCast(rc);
    }
    return done;
}

/// A pipe, its read end first, that no program this process starts keeps: a copy of the write end
/// held by one would keep the read from ever ending.
pub fn pipe() error{OpenFailed}![2]Fd {
    var ends: [2]Fd = undefined;
    if (c.pipe(&ends) != 0) return error.OpenFailed;
    errdefer for (ends) |end| close(end);
    for (ends) |end| {
        if (c.fcntl(end, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.OpenFailed;
    }
    return ends;
}

/// Whether `fd` is an open file descriptor of the process.
pub fn isOpen(fd: Fd) bool {
    return fd >= 0 and c.fcntl(fd, c.F.GETFD) != -1;
}

/// Opens `/dev/null` on each of descriptors 0, 1 and 2 that is closed. A process started with
/// one of them closed would otherwise hand its number to the next file it opens, and what it
/// writes to standard output or error would be written into that file.
pub fn openStandardFds() error{OpenFailed}!void {
    for ([_]Fd{ c.STDIN_FILENO, c.STDOUT_FILENO, c.STDERR_FILENO }) |want| {
        if (isOpen(want)) continue;
        while (true) {
            // The lowest free number: `want`, since every lower one is open.
            const rc = c.open("/dev/null", .{ .ACCMODE = .RDWR });
            if (rc == want) break;
            if (rc >= 0) {
                close(rc);
                return error.OpenFailed;
            }
            switch (errnoOf(rc)) {
                .INTR => continue,
                else => return error.OpenFailed,
            }
        }
    }
}

/// The columns of the terminal `fd` is, or null when it is none.
pub fn terminalColumns(fd: Fd) ?u16 {
    if (c.isatty(fd) != 1) return null;
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    if (ioctl(fd, std.posix.T.IOCGWINSZ, &ws) != 0 or ws.col == 0) return null;
    return ws.col;
}

extern "c" fn ioctl(fd: Fd, request: c_ulong, ...) c_int;

/// One `read`, again when a signal cut it short: the bytes it read, 0 at the end of the file.
/// For a terminal, which hands out a line at a time.
pub fn readSome(fd: Fd, buf: []u8) ReadError!usize {
    while (true) {
        const rc = c.read(fd, buf.ptr, buf.len);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.ReadFailed,
        };
        return @intCast(rc);
    }
}

pub fn preadFull(fd: Fd, buf: []u8, offset: u64) ReadError!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const at = std.math.cast(c.off_t, offset + done) orelse return error.ReadFailed;
        const rc = c.pread(fd, buf[done..].ptr, buf.len - done, at);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.ReadFailed,
        };
        if (rc == 0) break;
        done += @intCast(rc);
    }
    return done;
}

/// Makes what was written to `fd` durable.
pub fn flush(fd: Fd) WriteError!void {
    if (is_darwin) {
        while (true) {
            const rc = c.fcntl(fd, c.F.FULLFSYNC);
            if (rc != -1) return;
            switch (errnoOf(rc)) {
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    } else {
        while (true) {
            const rc = c.fdatasync(fd);
            if (rc != -1) return;
            switch (errnoOf(rc)) {
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    }
}

/// Hands what was written to the file to its drive, which may still lose any of it: the next `flush`
/// that passes of any file of the same device makes it durable with its own. After one that fails it
/// is to be written again. So says macOS of `F_FULLFSYNC`: "data that had been fsync'd on the same
/// device before is guaranteed to be persisted when this call returns" (`fcntl(2)`). It says it of
/// data: a folder's entries are flushed for themselves. No other system says it: there this is a flush.
pub fn handOver(fd: Fd) WriteError!void {
    if (!is_darwin) return flush(fd);
    while (true) {
        if (c.fsync(fd) != -1) return;
        switch (errnoOf(@as(c_int, -1))) {
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

/// Makes the entries of a directory durable, after a file in it was made, renamed or removed.
pub fn flushDir(path: [:0]const u8) WriteError!void {
    // The names it flushes were written through the same path, a link at its end followed.
    const fd = openDirAs(c.AT.FDCWD, path, true) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
    };
    defer close(fd);
    return flushDirFd(fd);
}

pub fn flushDirFd(fd: Fd) WriteError!void {
    if (is_darwin) return flush(fd);
    while (true) {
        if (c.fsync(fd) != -1) return;
        switch (errnoOf(@as(c_int, -1))) {
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

pub fn truncate(fd: Fd, len: u64) WriteError!void {
    const at = std.math.cast(c.off_t, len) orelse return error.WriteFailed;
    while (true) {
        const rc = c.ftruncate(fd, at);
        if (rc != -1) return;
        switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

pub const Info = struct {
    /// The device and the inode: together they name one file, whatever path reaches it.
    dev: u64,
    ino: u64,
    uid: Uid,
    mode: u32,
    size: u64,
    kind: Kind,
    mtime_ns: i128,

    pub const Kind = enum { file, directory, socket, symlink, other };

    /// Whether anyone but the owner may read, write or enter it.
    pub fn sharedWithOthers(self: Info) bool {
        return self.mode & 0o077 != 0;
    }

    pub fn sameFile(a: Info, b: Info) bool {
        return a.dev == b.dev and a.ino == b.ino;
    }
};

/// What the system says of a file, before it is read as an `Info`. It comes from libc's
/// `struct stat` where Zig's `std.c` declares one, and from `statx` on Linux, where `std.c`
/// declares neither `struct stat` nor `fstat` and `fstatat`: glibc's `struct stat` differs by
/// architecture, and `statx` is the same on all of them.
const Stat = struct {
    dev: u64,
    ino: u64,
    uid: Uid,
    mode: u32,
    /// As the system gave it: `struct stat` holds a signed size.
    size: i128,
    mtime_ns: i128,
};

/// The size of a file is never negative: a stat that says so is refused, never read as empty.
fn infoOf(st: Stat) error{BadSize}!Info {
    return .{
        .dev = st.dev,
        .ino = st.ino,
        .uid = st.uid,
        .mode = st.mode & 0o7777,
        .size = std.math.cast(u64, st.size) orelse return error.BadSize,
        .kind = kindOf(st.mode),
        .mtime_ns = st.mtime_ns,
    };
}

fn kindOf(mode: u32) Info.Kind {
    return switch (mode & c.S.IFMT) {
        c.S.IFREG => .file,
        c.S.IFDIR => .directory,
        c.S.IFSOCK => .socket,
        c.S.IFLNK => .symlink,
        else => .other,
    };
}

const StatError = error{ NotFound, AccessDenied, NameTooLong, StatFailed };

fn statError(e: c.E) StatError {
    return switch (e) {
        .NOENT, .NOTDIR => error.NotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        else => error.StatFailed,
    };
}

/// The file `path` names under the directory `dir`, without following a link at its end; the
/// file `dir` is open on when `path` is null.
fn rawStatAt(dir: Fd, path: ?[*:0]const u8) StatError!Stat {
    if (builtin.os.tag == .linux) return statxAt(dir, path);
    var st: c.Stat = undefined;
    const rc = if (path) |p| c.fstatat(dir, p, &st, c.AT.SYMLINK_NOFOLLOW) else c.fstat(dir, &st);
    if (rc != 0) return statError(errnoOf(rc));
    const m = st.mtime();
    return .{
        .dev = @intCast(@as(i128, st.dev) & 0xffff_ffff_ffff_ffff),
        .ino = @intCast(st.ino),
        .uid = st.uid,
        .mode = @intCast(st.mode),
        .size = st.size,
        .mtime_ns = @as(i128, m.sec) * std.time.ns_per_s + m.nsec,
    };
}

/// `statAt` on Linux, through the `statx` system call.
fn statxAt(dir: Fd, path: ?[*:0]const u8) StatError!Stat {
    const linux = std.os.linux;
    const want: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .INO = true, .SIZE = true, .MTIME = true };
    const flags: u32 = if (path == null) linux.AT.SYMLINK_NOFOLLOW | linux.AT.EMPTY_PATH else linux.AT.SYMLINK_NOFOLLOW;
    var stx: linux.Statx = undefined;
    const rc = linux.statx(dir, path orelse "", flags, want, &stx);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| return statError(e),
    }
    // A file system may leave out a field it was asked for: one left out is never read as 0.
    const got = stx.mask;
    if (!(got.TYPE and got.MODE and got.UID and got.INO and got.SIZE and got.MTIME)) return error.StatFailed;
    return .{
        // Major and minor together name the device: `Info` only compares it.
        .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor,
        .ino = stx.ino,
        .uid = stx.uid,
        .mode = stx.mode,
        .size = stx.size,
        .mtime_ns = @as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec,
    };
}

pub fn stat(path: [:0]const u8) OpenError!Info {
    return statUnder(c.AT.FDCWD, path);
}

/// `stat` of `name` under an already-open directory descriptor `dir`, without following symlinks.
pub fn statAt(dir: Fd, name: [:0]const u8) OpenError!Info {
    return statUnder(dir, name);
}

fn statUnder(dir: Fd, path: [:0]const u8) OpenError!Info {
    const st = rawStatAt(dir, path.ptr) catch |err| switch (err) {
        error.NotFound => return error.NotFound,
        error.AccessDenied => return error.AccessDenied,
        error.NameTooLong => return error.NameTooLong,
        error.StatFailed => return error.OpenFailed,
    };
    return infoOf(st) catch |err| switch (err) {
        error.BadSize => error.OpenFailed,
    };
}

pub fn fstat(fd: Fd) ReadError!Info {
    const st = rawStatAt(fd, null) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.NameTooLong, error.StatFailed => return error.ReadFailed,
    };
    return infoOf(st) catch |err| switch (err) {
        error.BadSize => error.ReadFailed,
    };
}

pub fn geteuid() Uid {
    return c.geteuid();
}

/// Makes a directory only its owner can use. One that is already there is left as it is.
pub fn mkdirPrivate(path: [:0]const u8) WriteError!void {
    const rc = c.mkdir(path.ptr, 0o700);
    if (rc == 0) return;
    switch (errnoOf(rc)) {
        .EXIST => return,
        else => return error.WriteFailed,
    }
}

/// Makes a directory only its owner can use; one already there is a failure.
pub fn mkdirExclusive(path: [:0]const u8) WriteError!void {
    if (c.mkdir(path.ptr, 0o700) != 0) return error.WriteFailed;
}

/// `mkdirExclusive` of `name` under an already-open directory descriptor `dir`.
pub fn mkdirExclusiveAt(dir: Fd, name: [:0]const u8) WriteError!void {
    if (c.mkdirat(dir, name.ptr, 0o700) != 0) return error.WriteFailed;
}

pub fn chmod(path: [:0]const u8, mode: c.mode_t) WriteError!void {
    if (c.fchmodat(c.AT.FDCWD, path.ptr, mode, 0) != 0) return error.WriteFailed;
}

pub fn rename(from: [:0]const u8, to: [:0]const u8) WriteError!void {
    if (c.rename(from.ptr, to.ptr) != 0) return error.WriteFailed;
}

/// Renames `from` under `from_dir` to `to` under `to_dir`.
pub fn renameAt(from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) WriteError!void {
    if (c.renameat(from_dir, from.ptr, to_dir, to.ptr) != 0) return error.WriteFailed;
}

/// Renames `from` under `from_dir` to `to` under `to_dir`, refusing to overwrite an existing entry.
pub fn renamePreserveAt(from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) (WriteError || error{AlreadyExists})!void {
    if (is_darwin) {
        const rc = renameatx_np(from_dir, from.ptr, to_dir, to.ptr, RENAME_EXCL);
        if (rc == 0) return;
        return switch (errnoOf(rc)) {
            .EXIST => error.AlreadyExists,
            else => error.WriteFailed,
        };
    } else {
        const rc = std.os.linux.renameat2(from_dir, from.ptr, to_dir, to.ptr, .{ .NOREPLACE = true });
        return switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            .EXIST => error.AlreadyExists,
            else => error.WriteFailed,
        };
    }
}

/// Removes a file; one that is not there is not a failure.
pub fn unlink(path: [:0]const u8) WriteError!void {
    if (c.unlink(path.ptr) == 0) return;
    switch (errnoOf(@as(c_int, -1))) {
        .NOENT => return,
        else => return error.WriteFailed,
    }
}

/// `unlink` of `name` under an already-open directory descriptor `dir`.
pub fn unlinkAt(dir: Fd, name: [:0]const u8) WriteError!void {
    return unlinkUnder(dir, name, 0);
}

/// Removes an empty directory; one that is not there is not a failure, and one that holds
/// anything is.
pub fn rmdir(path: [:0]const u8) WriteError!void {
    if (c.rmdir(path.ptr) == 0) return;
    switch (errnoOf(@as(c_int, -1))) {
        .NOENT => return,
        else => return error.WriteFailed,
    }
}

/// `rmdir` of `name` under an already-open directory descriptor `dir`.
pub fn rmdirAt(dir: Fd, name: [:0]const u8) WriteError!void {
    return unlinkUnder(dir, name, c.AT.REMOVEDIR);
}

pub const LockError = error{ AlreadyLocked, LockFailed };

/// Takes the one exclusive lock on `fd`, without waiting.
pub fn lockExclusive(fd: Fd) LockError!void {
    while (true) {
        const rc = c.flock(fd, c.LOCK.EX | c.LOCK.NB);
        if (rc == 0) return;
        switch (errnoOf(rc)) {
            .INTR => continue,
            .AGAIN => return error.AlreadyLocked,
            else => return error.LockFailed,
        }
    }
}

/// Takes the one exclusive lock on `fd`, waiting until any holder releases it.
pub fn lockExclusiveWait(fd: Fd) error{LockFailed}!void {
    while (true) {
        const rc = c.flock(fd, c.LOCK.EX);
        if (rc == 0) return;
        switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.LockFailed,
        }
    }
}

pub const FileLockError = error{ AlreadyLocked, NameTooLong, LockFailed };

/// Cross-process exclusive `flock` lock on a regular file, released on `release()`.
pub const FileLock = struct {
    fd: Fd = -1,

    pub fn acquire(path: [:0]const u8, blocking: bool) FileLockError!FileLock {
        return acquireUnder(c.AT.FDCWD, path, blocking);
    }

    fn acquireUnder(dir: Fd, path: [:0]const u8, blocking: bool) FileLockError!FileLock {
        const fd = openUnder(dir, path, .read_write_create) catch |err| switch (err) {
            error.NameTooLong => return error.NameTooLong,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.LockFailed,
        };
        errdefer close(fd);
        if (blocking) {
            lockExclusiveWait(fd) catch |err| switch (err) {
                error.LockFailed => return error.LockFailed,
            };
        } else {
            lockExclusive(fd) catch |err| switch (err) {
                error.AlreadyLocked => return error.AlreadyLocked,
                error.LockFailed => return error.LockFailed,
            };
        }
        return .{ .fd = fd };
    }

    pub fn release(self: *FileLock) void {
        if (self.fd >= 0) {
            _ = c.flock(self.fd, c.LOCK.UN);
            close(self.fd);
            self.fd = -1;
        }
    }
};

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;
extern "c" fn chflags(path: [*:0]const u8, flags: c_uint) c_int;

/// `UF_IMMUTABLE`, what "Locked" of a file's Finder window sets: it can be neither changed nor
/// removed, its owner included.
const uf_immutable: c_uint = 0x2;
/// `UF_APPEND`: it can only be added to, and not removed.
const uf_append: c_uint = 0x4;

/// Takes the owner's locks off the file at `path`, which a clone has from the file it was made
/// of: without this it could be neither given a mode, written nor removed.
fn unlock(path: [:0]const u8) WriteError!void {
    var st: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, path.ptr, &st, c.AT.SYMLINK_NOFOLLOW) != 0) return error.WriteFailed;
    if (st.flags & (uf_immutable | uf_append) == 0) return;
    if (chflags(path.ptr, st.flags & ~(uf_immutable | uf_append)) != 0) return error.WriteFailed;
}

pub const ShareError = error{
    Unsupported,
    NoSpace,
    NotFound,
    AlreadyExists,
    Failed,
};

/// Block-sharing clone of the file `from`, and no link to one, at `to` (which must not exist): `clonefile(..., CLONE_NOFOLLOW)`
/// on Darwin, `FICLONE` ioctl on Linux. Returns `Unsupported` across volumes or non-CoW filesystems.
pub fn sharePath(from: [:0]const u8, to: [:0]const u8) ShareError!void {
    if (comptime is_darwin) {
        // `clonefile` makes of a link another link, and of a directory a whole tree.
        const info = stat(from) catch |err| return switch (err) {
            error.NotFound => error.NotFound,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => error.Failed,
        };
        if (info.kind != .file) return error.Failed;
        for (0..64) |_| {
            // CLONE_NOFOLLOW = 1
            const rc = clonefile(from.ptr, to.ptr, 1);
            if (rc == 0) return;
            switch (errnoOf(rc)) {
                .INTR => continue,
                .NOSPC, .DQUOT => return error.NoSpace,
                .NOENT => return error.NotFound,
                .EXIST => return error.AlreadyExists,
                .OPNOTSUPP, .XDEV => return error.Unsupported,
                else => return error.Failed,
            }
        }
        return error.Failed;
    } else if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const ficlone: u32 = linux.IOCTL.IOW(0x94, 9, c_int);
        const src = open(from, .read) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.Failed,
        };
        defer close(src);
        const dst = open(to, .create_exclusive) catch |err| switch (err) {
            error.AlreadyExists => return error.AlreadyExists,
            error.NotFound => return error.NotFound,
            error.AccessDenied, error.OpenFailed, error.NameTooLong => return error.Failed,
        };
        defer close(dst);
        errdefer unlink(to) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        for (0..64) |_| {
            switch (linux.errno(linux.ioctl(dst, ficlone, @intCast(src)))) {
                .SUCCESS => return,
                .INTR => continue,
                .NOSPC, .DQUOT => return error.NoSpace,
                .OPNOTSUPP, .XDEV, .NOSYS, .NOTTY, .INVAL => return error.Unsupported,
                else => return error.Failed,
            }
        }
        return error.Failed;
    }
    return error.Unsupported;
}

pub const CloneError = error{ NoSpace, AlreadyExists, OutOfMemory, IoFailed };
pub const CloneCancelableError = CloneError || error{Cancelled};

/// Copies `from` to `to` (which must not exist): tries a block-sharing clone (`clonefile` on
/// Darwin, `FICLONE` on Linux) when `s == &real`, else falls back to a 1 MiB buffered copy
/// through `s`, flushed. When `mode` is non-null and `s == &real`, applies `chmod(to, mode.?)`. A
/// copy of a locked file is not locked, and whatever fails, `to` is removed again.
pub fn cloneOrCopy(s: *const Sys, from: [:0]const u8, to: [:0]const u8, mode: ?c.mode_t) CloneError!void {
    cloneOrCopyCancelable(s, from, to, mode, null) catch |err| return switch (err) {
        error.NoSpace => error.NoSpace,
        error.AlreadyExists => error.AlreadyExists,
        error.OutOfMemory => error.OutOfMemory,
        error.IoFailed => error.IoFailed,
        // `stopping` is null, so cancellation cannot occur.
        error.Cancelled => error.IoFailed,
    };
}

/// As `cloneOrCopy`, checking `stopping` between chunks of the non-CoW fallback copy loop. When
/// `stopping` becomes true, closes and unlinks `to` and returns `error.Cancelled`.
pub fn cloneOrCopyCancelable(
    s: *const Sys,
    from: [:0]const u8,
    to: [:0]const u8,
    mode: ?c.mode_t,
    stopping: ?*const std.atomic.Value(bool),
) CloneCancelableError!void {
    if (stopping) |flag| if (flag.load(.acquire)) return error.Cancelled;
    if (s == &real) {
        if (sharePath(from, to)) |_| {
            errdefer unlink(to) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            if (comptime is_darwin) unlock(to) catch return error.IoFailed;
            if (mode) |m| chmod(to, m) catch return error.IoFailed;
            return;
        } else |err| switch (err) {
            error.NoSpace => return error.NoSpace,
            error.AlreadyExists => return error.AlreadyExists,
            error.Unsupported => {},
            error.NotFound, error.Failed => {},
        }
    }
    const src = s.open(from, .read) catch return error.IoFailed;
    defer s.close(src);
    const dst = s.open(to, .create_exclusive) catch |err| switch (err) {
        error.AlreadyExists => return error.AlreadyExists,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong => return error.IoFailed,
    };
    var ok = false;
    defer {
        s.close(dst);
        if (!ok) s.unlink(to) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }
    const buf = std.heap.page_allocator.alloc(u8, 1024 * 1024) catch return error.OutOfMemory;
    defer std.heap.page_allocator.free(buf);
    while (true) {
        if (stopping) |flag| if (flag.load(.acquire)) return error.Cancelled;
        const n = s.readFull(src, buf) catch return error.IoFailed;
        if (n == 0) break;
        if (stopping) |flag| if (flag.load(.acquire)) return error.Cancelled;
        if (s == &real) {
            var done: usize = 0;
            while (done < n) {
                if (stopping) |flag| if (flag.load(.acquire)) return error.Cancelled;
                const rc = c.write(dst, buf[done..n].ptr, n - done);
                if (rc < 0) switch (errnoOf(rc)) {
                    .INTR => continue,
                    .NOSPC, .DQUOT => return error.NoSpace,
                    else => return error.IoFailed,
                };
                if (rc == 0) return error.IoFailed;
                done += @intCast(rc);
            }
        } else {
            s.writeAll(dst, buf[0..n]) catch return error.IoFailed;
        }
        if (n < buf.len) break;
    }
    if (stopping) |flag| if (flag.load(.acquire)) return error.Cancelled;
    s.flush(dst) catch return error.IoFailed;
    if (mode) |m| if (s == &real) {
        chmod(to, m) catch return error.IoFailed;
    };
    ok = true;
}

pub const RemoveTreeError = error{ WriteFailed, NameTooLong, OutOfMemory };

/// Removes directory `path` and everything under it up to `depth` nested subdirectories.
/// Missing `path` is not an error; symlinks are unlinked without following, `path` itself too, with
/// a slash at its end or without. Each directory is opened once, and what is in it is removed under
/// that descriptor: one swapped for a link meanwhile is never gone through.
pub fn removeTree(gpa: std.mem.Allocator, path: [:0]const u8, depth: u8) RemoveTreeError!void {
    var buf: PathBuf = undefined;
    const top = try pathZ(&buf, "{s}", .{std.mem.trimEnd(u8, path, "/")});
    if (top.len == 0) return error.WriteFailed;
    switch (try kindUnder(c.AT.FDCWD, top) orelse return) {
        .directory => try removeDirUnder(gpa, c.AT.FDCWD, top, depth),
        .symlink => try unlinkUnder(c.AT.FDCWD, top, 0),
        .file, .socket, .other => return error.WriteFailed,
    }
}

/// `removeTree` of the directory `name` of the directory `dir`.
fn removeDirUnder(gpa: std.mem.Allocator, dir: Fd, name: [:0]const u8, depth: u8) RemoveTreeError!void {
    const fd = openDirUnder(dir, name) catch |err| switch (err) {
        error.NotFound => return,
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
    };
    const stream = c.fdopendir(fd) orelse {
        close(fd);
        return error.WriteFailed;
    };
    {
        // `closedir` closes `fd` too.
        defer _ = c.closedir(stream);
        const names = namesOf(gpa, stream) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.OpenFailed => return error.WriteFailed,
        };
        defer freeNames(gpa, names);
        for (names) |child| {
            var buf: PathBuf = undefined;
            const child_z = try pathZ(&buf, "{s}", .{child});
            switch (try kindUnder(fd, child_z) orelse continue) {
                .directory => {
                    if (depth == 0) return error.WriteFailed;
                    try removeDirUnder(gpa, fd, child_z, depth - 1);
                },
                .file, .socket, .symlink, .other => try unlinkUnder(fd, child_z, 0),
            }
        }
    }
    try unlinkUnder(dir, name, c.AT.REMOVEDIR);
}

/// What `name` is under the directory `dir`, a link read as itself; null when nothing is there.
fn kindUnder(dir: Fd, name: [:0]const u8) error{ WriteFailed, NameTooLong }!?Info.Kind {
    const st = rawStatAt(dir, name.ptr) catch |err| return switch (err) {
        error.NotFound => null,
        error.NameTooLong => error.NameTooLong,
        error.AccessDenied, error.StatFailed => error.WriteFailed,
    };
    return kindOf(st.mode);
}

/// Removes `name` under the directory `dir`, with `flags` as `unlinkat` takes them; one that is
/// not there is not a failure.
fn unlinkUnder(dir: Fd, name: [:0]const u8, flags: c_uint) WriteError!void {
    if (c.unlinkat(dir, name.ptr, flags) == 0) return;
    switch (errnoOf(@as(c_int, -1))) {
        .NOENT => return,
        else => return error.WriteFailed,
    }
}

/// Best-effort recursive removal for cleanup paths that cannot propagate errors.
pub fn removeTreeQuiet(gpa: std.mem.Allocator, path: [:0]const u8, depth: u8) void {
    removeTree(gpa, path, depth) catch |err| switch (err) {
        error.WriteFailed, error.NameTooLong, error.OutOfMemory => {},
    };
}

pub const TrustedReadOpts = struct {
    allow_root: bool = false,
    forbidden_mode: u32 = 0o022,
    max_bytes: usize,
    wipe_on_err: bool = false,
};

pub const TrustedFile = struct {
    bytes: []u8,
    info: Info,
};

pub const TrustedReadError = error{
    NotRegular,
    NotYours,
    ModeForbidden,
    TooLarge,
    NameTooLong,
    ReadFailed,
    OutOfMemory,
};

/// Reads a regular file with `O_NOFOLLOW`, checking ownership (`geteuid()`, optionally root),
/// mode bits (`info.mode & opts.forbidden_mode == 0`), and `opts.max_bytes`. Returns `null` when
/// the file does not exist.
pub fn readTrustedFile(gpa: std.mem.Allocator, path: [:0]const u8, opts: TrustedReadOpts) TrustedReadError!?TrustedFile {
    return readTrustedUnder(gpa, c.AT.FDCWD, path, opts);
}

fn readTrustedUnder(gpa: std.mem.Allocator, dir: Fd, path: [:0]const u8, opts: TrustedReadOpts) TrustedReadError!?TrustedFile {
    const fd = openUnder(dir, path, .read) catch |err| switch (err) {
        error.NotFound => return null,
        error.NameTooLong => return error.NameTooLong,
        error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.AccessDenied => {
            const info = statUnder(dir, path) catch return error.ReadFailed;
            return switch (info.kind) {
                .file => error.ReadFailed,
                .symlink, .directory, .socket, .other => error.NotRegular,
            };
        },
    };
    defer close(fd);
    const info = fstat(fd) catch return error.ReadFailed;
    switch (info.kind) {
        .file => {},
        .symlink, .directory, .socket, .other => return error.NotRegular,
    }
    const yours = info.uid == geteuid() or (opts.allow_root and info.uid == 0);
    if (!yours) return error.NotYours;
    if (info.mode & opts.forbidden_mode != 0) return error.ModeForbidden;
    if (info.size > opts.max_bytes) return error.TooLarge;
    const size: usize = @intCast(info.size);
    const bytes = try gpa.alloc(u8, size);
    errdefer {
        if (opts.wipe_on_err) std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }
    const n = readFull(fd, bytes) catch return error.ReadFailed;
    if (n != size) return error.ReadFailed;
    return .{ .bytes = bytes, .info = info };
}

/// A directory opened once, for steps that must all happen in the same one: what its path becomes
/// meanwhile, a link made to lead elsewhere, changes none of them.
pub const Dir = struct {
    fd: Fd,

    /// Opens the directory at `path`, a link at its end followed.
    pub fn open(path: [:0]const u8) OpenError!Dir {
        return .{ .fd = try openDirAs(c.AT.FDCWD, path, true) };
    }

    // `sys.close`, which this name hides.
    pub fn deinit(self: Dir) void {
        close(self.fd);
    }

    /// `FileLock.acquire` of the file `name` in it.
    pub fn lock(self: Dir, name: [:0]const u8, blocking: bool) FileLockError!FileLock {
        return FileLock.acquireUnder(self.fd, name, blocking);
    }

    /// `readTrustedFile` of the file `name` in it.
    pub fn readTrusted(self: Dir, gpa: std.mem.Allocator, name: [:0]const u8, opts: TrustedReadOpts) TrustedReadError!?TrustedFile {
        return readTrustedUnder(gpa, self.fd, name, opts);
    }

    /// Writes `bytes` as `name` in it in place of any file there, with `mode`: a new file beside it
    /// under a name of its own, flushed, then renamed over it, then the directory flushed.
    pub fn replace(self: Dir, name: [:0]const u8, bytes: []const u8, mode: u32) (WriteError || error{NameTooLong})!void {
        var name_buf: [96]u8 = undefined;
        const unique = uniqueName(&name_buf, ".ravine-new-") catch |err| switch (err) {
            error.EntropyFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        var new_buf: PathBuf = undefined;
        const new = try pathZ(&new_buf, "{s}", .{unique});
        const fd = openUnder(self.fd, new, .create_exclusive) catch |err| switch (err) {
            error.NameTooLong => return error.NameTooLong,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
        };
        errdefer unlinkUnder(self.fd, new, 0) catch |err| switch (err) {
            // The write failed and says so; the new file left beside the old one is never read.
            error.WriteFailed => {},
        };
        {
            defer close(fd);
            try writeAll(fd, bytes);
            if (c.fchmod(fd, @intCast(mode)) != 0) return error.WriteFailed;
            try flush(fd);
        }
        if (c.renameat(self.fd, new.ptr, self.fd, name.ptr) != 0) return error.WriteFailed;
        try flushDirFd(self.fd);
    }
};

/// Hardens the process before it opens files or holds secrets: ensures descriptors 0, 1, and 2
/// are open, disables core dumps, and ignores `SIGPIPE`.
pub fn hardenProcess() error{ OpenFailed, LimitFailed }!void {
    try openStandardFds();
    try disableCoreDumps();
    const ign: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ign, null);
}

/// Resolved path of the running executable, or `null` when the OS cannot report it.
pub fn selfPath(buf: *PathBuf) ?[]const u8 {
    var raw: PathBuf = undefined;
    if (comptime is_darwin) {
        var size: u32 = raw.len;
        if (c._NSGetExecutablePath(&raw, &size) != 0) return null;
    } else {
        const n = c.readlink("/proc/self/exe", &raw, raw.len);
        if (n <= 0 or @as(usize, @intCast(n)) >= raw.len) return null;
        raw[@intCast(n)] = 0;
    }
    return realpath(std.mem.sliceTo(&raw, 0), buf[0..path_max]) catch null;
}

/// Reads a whole file, of at most `max` bytes.
pub fn readFileAlloc(gpa: std.mem.Allocator, path: [:0]const u8, max: usize) ReadFileError![]u8 {
    return real.readFileAlloc(gpa, path, max);
}

/// Room for a `T`, none of it written. The system finds memory for a page at its first write:
/// a large table left mostly empty takes what was put in it, and no more. `Allocator.create` and
/// `alloc` write over the whole of it in a build with safety checks, and so does `free`:
/// `destroyUnwritten` frees this.
pub fn createUnwritten(gpa: std.mem.Allocator, comptime T: type) error{OutOfMemory}!*T {
    const room = try allocUnwritten(gpa, T, 1);
    return &room[0];
}

pub fn destroyUnwritten(gpa: std.mem.Allocator, one: anytype) void {
    const info = @typeInfo(@TypeOf(one)).pointer;
    comptime std.debug.assert(info.size == .one);
    freeUnwritten(gpa, @as(*[1]info.child, one));
}

/// `createUnwritten` for `n` of them, which `freeUnwritten` frees.
pub fn allocUnwritten(gpa: std.mem.Allocator, comptime T: type, n: usize) error{OutOfMemory}![]T {
    comptime std.debug.assert(@sizeOf(T) > 0);
    const len = std.math.mul(usize, n, @sizeOf(T)) catch return error.OutOfMemory;
    if (len == 0) return &.{};
    const bytes = gpa.rawAlloc(len, .of(T), @returnAddress()) orelse return error.OutOfMemory;
    return @as([*]T, @ptrCast(@alignCast(bytes)))[0..n];
}

pub fn freeUnwritten(gpa: std.mem.Allocator, room: anytype) void {
    const bytes = std.mem.sliceAsBytes(@as([]std.meta.Elem(@TypeOf(room)), room));
    if (bytes.len == 0) return;
    gpa.rawFree(bytes, .of(std.meta.Elem(@TypeOf(room))), @returnAddress());
}

/// A name no other file has: `prefix`, then random hex.
pub fn uniqueName(buf: []u8, prefix: []const u8) (EntropyError || error{NameTooLong})![]const u8 {
    return real.uniqueName(buf, prefix);
}

/// Writes a whole file in place of any older one, as `Sys.writeFileAtomic` does.
pub fn writeFileAtomic(dir: [:0]const u8, name: []const u8, bytes: []const u8) (WriteError || error{NameTooLong})!void {
    return real.writeFileAtomic(dir, name, bytes);
}

/// What `writeFileNew` did: wrote the file, or found one there and left it.
pub const Created = enum { written, kept };

/// Writes a whole file at `dir/name` only when none is there, in one step that never replaces
/// one: a new file beside it, under a random name made with `O_EXCL`, flushed, then linked to
/// `name`, which fails when `name` exists, then the new name removed and the directory flushed. A
/// file another writer put there first, even after any check of the caller, is `kept`.
pub fn writeFileNew(dir: [:0]const u8, name: []const u8, bytes: []const u8) (WriteError || error{NameTooLong})!Created {
    var tmp_buf: PathBuf = undefined;
    var dst_buf: PathBuf = undefined;
    const dst = try pathZ(&dst_buf, "{s}/{s}", .{ dir, name });
    const new = try real.newFile(&tmp_buf, new_file_prefix, dir);
    // A failure before the new name is removed below removes it here. `unlink` takes a name
    // already gone, so a failure after it changes nothing.
    errdefer unlink(new.path) catch |err| switch (err) {
        // The call already failed and says so. A new file left beside the target is never read:
        // readers open only `name`.
        error.WriteFailed => {},
    };
    {
        defer close(new.fd);
        try writeAll(new.fd, bytes);
        try flush(new.fd);
    }
    const made: Created = if (c.link(new.path.ptr, dst.ptr) == 0) .written else switch (errnoOf(@as(c_int, -1))) {
        .EXIST => .kept,
        else => return error.WriteFailed,
    };
    // The new name goes before the directory is flushed, so no crash leaves it on the disk:
    // `name` is the file's only name, or the file is gone.
    try unlink(new.path);
    try flushDir(dir);
    return made;
}

/// How `renameOrSwap` put a file in place.
pub const Placed = enum { renamed, swapped };

extern "c" fn renamex_np(from: [*:0]const u8, to: [*:0]const u8, flags: c_uint) c_int;
extern "c" fn renameatx_np(fromfd: Fd, from: [*:0]const u8, tofd: Fd, to: [*:0]const u8, flags: c_uint) c_int;
const RENAME_SWAP: c_uint = 0x2;
const RENAME_EXCL: c_uint = 0x4;

/// Puts `from` at `to` in one step: renamed when `to` is not there, else the two swapped, so that
/// the old content is then at `from`. A reader of `to` sees the old or the new, never a mix.
pub fn renameOrSwap(from: [:0]const u8, to: [:0]const u8) WriteError!Placed {
    _ = stat(to) catch |err| switch (err) {
        error.NotFound => {
            try rename(from, to);
            return .renamed;
        },
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.WriteFailed,
    };
    if (is_darwin) {
        if (renamex_np(from.ptr, to.ptr, RENAME_SWAP) != 0) return error.WriteFailed;
    } else {
        const rc = std.os.linux.renameat2(c.AT.FDCWD, from.ptr, c.AT.FDCWD, to.ptr, .{ .EXCHANGE = true });
        if (std.os.linux.errno(rc) != .SUCCESS) return error.WriteFailed;
    }
    return .swapped;
}

/// `renameOrSwap` of two names strictly under an already-open directory descriptor `dir`:
/// tries non-overwriting rename first (`RENAME_EXCL` / `RENAME_NOREPLACE`), and if `to` already
/// exists swaps them atomically (`RENAME_SWAP` / `RENAME_EXCHANGE`).
pub fn renameOrSwapAt(dir: Fd, from: [:0]const u8, to: [:0]const u8) WriteError!Placed {
    if (renamePreserveAt(dir, from, dir, to)) |_| {
        return .renamed;
    } else |err| switch (err) {
        error.AlreadyExists => {},
        error.WriteFailed => return error.WriteFailed,
    }
    if (is_darwin) {
        if (renameatx_np(dir, from.ptr, dir, to.ptr, RENAME_SWAP) != 0) return error.WriteFailed;
    } else {
        const rc = std.os.linux.renameat2(dir, from.ptr, dir, to.ptr, .{ .EXCHANGE = true });
        if (std.os.linux.errno(rc) != .SUCCESS) return error.WriteFailed;
    }
    return .swapped;
}

/// The path with every symbolic link and `.` and `..` resolved, of a file that exists.
pub fn realpath(path: [:0]const u8, buf: *[path_max]u8) OpenError![]const u8 {
    // The C library writes up to the system's own longest path, on Linux four times a path here.
    var whole: [c.PATH_MAX]u8 = undefined;
    const p = c.realpath(path.ptr, &whole) orelse return switch (c.errno(@as(c_int, -1))) {
        .NOENT, .NOTDIR => error.NotFound,
        .ACCES, .PERM, .LOOP => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        else => error.OpenFailed,
    };
    const real_path = std.mem.sliceTo(p, 0);
    if (real_path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..real_path.len], real_path);
    return buf[0..real_path.len];
}

/// Sets `fd` to return at once from reads and writes that would wait. One that cannot be set
/// would hold up whoever waits on it, so it is a failure.
pub fn setNonBlocking(fd: Fd) error{NonBlockingFailed}!void {
    const fl = c.fcntl(fd, c.F.GETFL);
    if (fl < 0) return error.NonBlockingFailed;
    if (c.fcntl(fd, c.F.SETFL, fl | @as(c_int, @bitCast(c.O{ .NONBLOCK = true }))) < 0) return error.NonBlockingFailed;
}

/// The names in a directory, but `.` and `..`. The caller frees each name and the list. A
/// directory that is not there is `NotFound`; one that cannot be opened or read is never taken
/// for an empty or a missing one.
pub fn listDir(gpa: std.mem.Allocator, path: [:0]const u8) ListError![][]u8 {
    const dir = c.opendir(path.ptr) orelse return switch (c.errno(@as(c_int, -1))) {
        .NOENT => error.NotFound,
        .ACCES, .PERM, .LOOP, .NOTDIR => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        else => error.OpenFailed,
    };
    defer _ = c.closedir(dir);
    return namesOf(gpa, dir);
}

/// The names the open directory `dir` holds, as `listDir` gives them.
fn namesOf(gpa: std.mem.Allocator, dir: *c.DIR) error{ OpenFailed, OutOfMemory }![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (true) {
        // `readdir` returns null both at the end and on a failure; only errno tells them apart.
        c._errno().* = 0;
        const entry = c.readdir(dir) orelse {
            if (c._errno().* != 0) return error.OpenFailed;
            break;
        };
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const copy = try gpa.dupe(u8, name);
        names.append(gpa, copy) catch |err| {
            gpa.free(copy);
            return err;
        };
    }
    return names.toOwnedSlice(gpa);
}

/// Which of `names` the directory `path` holds, one bit each in their order, when it holds
/// nothing else and each of them is a regular file; null when it holds anything else. The
/// directory is opened without following a link, and each entry is looked at without following
/// one. The read stops at the first entry that is not one of `names`, so a directory of any size
/// costs at most `names.len + 1` entries read, and nothing is allocated.
pub fn filesAmong(path: [:0]const u8, names: []const []const u8) OpenError!?u32 {
    return filesAmongAt(c.AT.FDCWD, path, names);
}

/// `filesAmong` of the directory `name` under an already-open directory descriptor `dir_fd`,
/// opened without following a link.
pub fn filesAmongAt(dir_fd: Fd, name: [:0]const u8, names: []const []const u8) OpenError!?u32 {
    std.debug.assert(names.len <= 32);
    const fd = try openDirUnder(dir_fd, name);
    const dir = c.fdopendir(fd) orelse {
        close(fd);
        return error.OpenFailed;
    };
    // `closedir` closes `fd` too.
    defer _ = c.closedir(dir);
    var held: u32 = 0;
    while (true) {
        // `readdir` returns null both at the end and on a failure; only errno tells them apart.
        c._errno().* = 0;
        const entry = c.readdir(dir) orelse {
            if (c._errno().* != 0) return error.OpenFailed;
            return held;
        };
        const name_z: [*:0]const u8 = @ptrCast(&entry.name);
        const entry_name = std.mem.sliceTo(name_z, 0);
        if (std.mem.eql(u8, entry_name, ".") or std.mem.eql(u8, entry_name, "..")) continue;
        const i = for (names, 0..) |n, i| {
            if (std.mem.eql(u8, n, entry_name)) break i;
        } else return null;
        const bit = @as(u32, 1) << @intCast(i);
        if (held & bit != 0) return null;
        const st = rawStatAt(fd, name_z) catch |err| switch (err) {
            error.AccessDenied => return error.AccessDenied,
            error.NotFound, error.NameTooLong, error.StatFailed => return error.OpenFailed,
        };
        if (st.mode & c.S.IFMT != c.S.IFREG) return null;
        held |= bit;
    }
}

pub fn freeNames(gpa: std.mem.Allocator, names: [][]u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

/// Wall-clock time, in nanoseconds since 1970.
pub fn tryWallNs() ClockError!i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.REALTIME, &ts) != 0) return error.ClockFailed;
    return std.math.cast(i64, @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec) orelse error.ClockFailed;
}

/// Time the machine has been awake, in nanoseconds: it stops while the Mac sleeps.
pub fn tryAwakeNs() ClockError!u64 {
    var ts: c.timespec = undefined;
    const clock = if (is_darwin) c.CLOCK.UPTIME_RAW else c.CLOCK.MONOTONIC;
    if (c.clock_gettime(clock, &ts) != 0) return error.ClockFailed;
    return std.math.cast(u64, @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec) orelse error.ClockFailed;
}

/// Fills `buf` with random bytes from the system. On Linux it is the `getrandom` system call,
/// which waits until the kernel's pool is ready and fails only on a kernel without it: that
/// leaves the engine no way to make an id or a key, a failure, by name. Zig's `std.c` declares
/// glibc's `getentropy` on no Linux but Android.
pub fn randomBytes(buf: []u8) EntropyError!void {
    if (is_darwin) {
        c.arc4random_buf(buf.ptr, buf.len);
    } else {
        const linux = std.os.linux;
        var done: usize = 0;
        while (done < buf.len) {
            const rc = linux.getrandom(buf[done..].ptr, buf.len - done, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.EntropyFailed,
            }
            if (rc == 0) return error.EntropyFailed;
            done += rc;
        }
    }
}

/// A terminal's settings. On Linux it is the kernel's layout, the one Zig's `std.c.termios` has
/// there: 19 control characters, where glibc's own `struct termios` has 32.
pub const Termios = c.termios;

/// Reads the settings of the terminal `fd` into `t`: 0, or -1 when `fd` is no terminal or the call
/// fails. On Linux it is the kernel's call: glibc's `tcgetattr` writes its own 60-byte layout,
/// past the end of the 44 bytes of `Termios`.
pub fn tcgetattr(fd: Fd, t: *Termios) c_int {
    if (is_darwin) return c.tcgetattr(fd, t);
    const linux = std.os.linux;
    return if (linux.errno(linux.tcgetattr(fd, t)) == .SUCCESS) 0 else -1;
}

/// Sets the terminal `fd` to `t`, at the moment `when` names: 0, or -1 when the call fails. It
/// makes one system call, so a signal handler may call it. On Linux it is the kernel's call, which
/// reads the layout of `Termios`; glibc's would read 16 bytes past its end.
pub fn tcsetattr(fd: Fd, when: c.TCSA, t: *const Termios) c_int {
    if (is_darwin) return c.tcsetattr(fd, when, t);
    const linux = std.os.linux;
    return if (linux.errno(linux.tcsetattr(fd, when, t)) == .SUCCESS) 0 else -1;
}

/// Turns core dumps off for the rest of the process: an abort never writes its memory, the
/// values of secrets among it, to a file. The hard limit goes to 0 with the soft one, so nothing
/// the process runs raises it again. On Linux the process is made not dumpable too: a core
/// pattern that pipes the core to a program ignores the limit, and the kernel dumps no core of a
/// process that is not dumpable, nor lets another process of the user attach to it.
pub fn disableCoreDumps() error{LimitFailed}!void {
    const none: c.rlimit = .{ .cur = 0, .max = 0 };
    if (c.setrlimit(.CORE, &none) != 0) return error.LimitFailed;
    if (builtin.os.tag == .linux) {
        // The raw call takes its five arguments by fixed arity: the C wrapper is variadic, and
        // reads four `unsigned long`s whether passed or not.
        const linux = std.os.linux;
        if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0)) != .SUCCESS) return error.LimitFailed;
    }
}

pub fn sleepMs(ms: u32) void {
    const ts: c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms) };
    _ = c.nanosleep(&ts, null);
}

pub fn getenv(name: [:0]const u8) ?[]const u8 {
    const v = c.getenv(name.ptr) orelse return null;
    return std.mem.sliceTo(v, 0);
}

/// A pipe that wakes a thread waiting in `poll`.
pub const Wake = struct {
    read_fd: Fd,
    write_fd: Fd,

    /// A pipe that does not wait: a signal never blocks on a full pipe, nor a drain on an empty
    /// one. One that cannot be set so is not made.
    pub fn init() error{OpenFailed}!Wake {
        const fds = try pipe();
        errdefer for (fds) |fd| close(fd);
        for (fds) |fd| setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => return error.OpenFailed,
        };
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn deinit(self: *Wake) void {
        close(self.read_fd);
        close(self.write_fd);
    }

    pub fn signal(self: *Wake) void {
        const b = [1]u8{1};
        _ = c.write(self.write_fd, &b, 1);
    }

    pub fn drain(self: *Wake) void {
        var buf: [64]u8 = undefined;
        while (c.read(self.read_fd, &buf, buf.len) > 0) {}
    }
};

/// A lock between threads.
pub const Mutex = struct {
    inner: c.pthread_mutex_t = .{},

    pub fn lock(m: *Mutex) void {
        switch (c.pthread_mutex_lock(&m.inner)) {
            .SUCCESS => {},
            else => @panic("pthread_mutex_lock"),
        }
    }

    pub fn unlock(m: *Mutex) void {
        switch (c.pthread_mutex_unlock(&m.inner)) {
            .SUCCESS => {},
            else => @panic("pthread_mutex_unlock"),
        }
    }

    /// Takes the lock when it is free: false, at once, when another thread holds it.
    pub fn tryLock(m: *Mutex) bool {
        return switch (c.pthread_mutex_trylock(&m.inner)) {
            .SUCCESS => true,
            .BUSY => false,
            else => @panic("pthread_mutex_trylock"),
        };
    }
};

/// A wait between threads, under a `Mutex`: `wait` lets the mutex go while it waits and takes it
/// again before it returns. A wait may end with nothing signalled, so a waiter checks its
/// condition again in a loop.
pub const Cond = struct {
    inner: c.pthread_cond_t = .{},

    pub fn wait(cv: *Cond, m: *Mutex) void {
        switch (c.pthread_cond_wait(&cv.inner, &m.inner)) {
            .SUCCESS => {},
            else => @panic("pthread_cond_wait"),
        }
    }

    pub fn broadcast(cv: *Cond) void {
        switch (c.pthread_cond_broadcast(&cv.inner)) {
            .SUCCESS => {},
            else => @panic("pthread_cond_broadcast"),
        }
    }

    /// Frees the condition, which no thread waits on any more.
    pub fn deinit(cv: *Cond) void {
        switch (c.pthread_cond_destroy(&cv.inner)) {
            .SUCCESS => {},
            else => @panic("pthread_cond_destroy"),
        }
    }
};

// ---------------------------------------------------------------------------------------------
// The interface
// ---------------------------------------------------------------------------------------------

/// The engine's calls to the machine, by a table of functions: `real` for libc, or a simulated
/// machine for a test. Each call means what the free function of the same name does; the
/// composite calls below are made only of these, so a simulation sees every step of them.
pub const Sys = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        open: *const fn (ctx: *anyopaque, path: [:0]const u8, mode: OpenMode) OpenError!Fd,
        openAt: *const fn (ctx: *anyopaque, dir: Fd, name: [:0]const u8, mode: OpenMode) OpenError!Fd,
        openDir: *const fn (ctx: *anyopaque, path: [:0]const u8) OpenError!Fd,
        openDirAt: *const fn (ctx: *anyopaque, dir: Fd, name: [:0]const u8) OpenError!Fd,
        close: *const fn (ctx: *anyopaque, fd: Fd) void,
        writeAll: *const fn (ctx: *anyopaque, fd: Fd, bytes: []const u8) WriteError!void,
        pwriteAll: *const fn (ctx: *anyopaque, fd: Fd, bytes: []const u8, offset: u64) WriteError!void,
        readFull: *const fn (ctx: *anyopaque, fd: Fd, buf: []u8) ReadError!usize,
        preadFull: *const fn (ctx: *anyopaque, fd: Fd, buf: []u8, offset: u64) ReadError!usize,
        flush: *const fn (ctx: *anyopaque, fd: Fd) WriteError!void,
        flushDir: *const fn (ctx: *anyopaque, path: [:0]const u8) WriteError!void,
        flushDirFd: *const fn (ctx: *anyopaque, fd: Fd) WriteError!void,
        truncate: *const fn (ctx: *anyopaque, fd: Fd, len: u64) WriteError!void,
        unlink: *const fn (ctx: *anyopaque, path: [:0]const u8) WriteError!void,
        unlinkAt: *const fn (ctx: *anyopaque, dir: Fd, name: [:0]const u8) WriteError!void,
        rmdir: *const fn (ctx: *anyopaque, path: [:0]const u8) WriteError!void,
        rmdirAt: *const fn (ctx: *anyopaque, dir: Fd, name: [:0]const u8) WriteError!void,
        rename: *const fn (ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) WriteError!void,
        renameAt: *const fn (ctx: *anyopaque, from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) WriteError!void,
        renamePreserveAt: *const fn (ctx: *anyopaque, from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) (WriteError || error{AlreadyExists})!void,
        renameOrSwap: *const fn (ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) WriteError!Placed,
        renameOrSwapAt: *const fn (ctx: *anyopaque, dir: Fd, from: [:0]const u8, to: [:0]const u8) WriteError!Placed,
        mkdirPrivate: *const fn (ctx: *anyopaque, path: [:0]const u8) WriteError!void,
        mkdirExclusive: *const fn (ctx: *anyopaque, path: [:0]const u8) WriteError!void,
        mkdirExclusiveAt: *const fn (ctx: *anyopaque, dir: Fd, name: [:0]const u8) WriteError!void,
        stat: *const fn (ctx: *anyopaque, path: [:0]const u8) OpenError!Info,
        statAt: *const fn (ctx: *anyopaque, dir: Fd, name: [:0]const u8) OpenError!Info,
        fstat: *const fn (ctx: *anyopaque, fd: Fd) ReadError!Info,
        listDir: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, path: [:0]const u8) ListError![][]u8,
        filesAmong: *const fn (ctx: *anyopaque, path: [:0]const u8, names: []const []const u8) OpenError!?u32,
        filesAmongAt: *const fn (ctx: *anyopaque, dir: Fd, name: [:0]const u8, names: []const []const u8) OpenError!?u32,
        lockExclusive: *const fn (ctx: *anyopaque, fd: Fd) LockError!void,
        realpath: *const fn (ctx: *anyopaque, path: [:0]const u8, buf: *[path_max]u8) OpenError![]const u8,
        geteuid: *const fn (ctx: *anyopaque) Uid,
        wallNs: *const fn (ctx: *anyopaque) ClockError!i64,
        awakeNs: *const fn (ctx: *anyopaque) ClockError!u64,
        randomBytes: *const fn (ctx: *anyopaque, buf: []u8) EntropyError!void,
        /// Fills its last argument with who the peer of a Unix socket is (`peer_auth`). A machine
        /// that cannot tell leaves it unknown.
        peerIdentity: *const fn (ctx: *anyopaque, fd: Fd, out: *peer_auth.Identity) void = unknownPeer,
        /// A machine that has none flushes instead.
        handOver: ?*const fn (ctx: *anyopaque, fd: Fd) WriteError!void = null,
    };

    fn unknownPeer(_: *anyopaque, _: Fd, out: *peer_auth.Identity) void {
        out.* = .{};
    }

    pub fn peerIdentity(s: *const Sys, fd: Fd, out: *peer_auth.Identity) void {
        s.vtable.peerIdentity(s.ctx, fd, out);
    }

    pub fn open(s: *const Sys, path: [:0]const u8, mode: OpenMode) OpenError!Fd {
        return s.vtable.open(s.ctx, path, mode);
    }

    pub fn openAt(s: *const Sys, dir: Fd, name: [:0]const u8, mode: OpenMode) OpenError!Fd {
        return s.vtable.openAt(s.ctx, dir, name, mode);
    }

    pub fn openDir(s: *const Sys, path: [:0]const u8) OpenError!Fd {
        return s.vtable.openDir(s.ctx, path);
    }

    pub fn openDirAt(s: *const Sys, dir: Fd, name: [:0]const u8) OpenError!Fd {
        return s.vtable.openDirAt(s.ctx, dir, name);
    }

    pub fn close(s: *const Sys, fd: Fd) void {
        s.vtable.close(s.ctx, fd);
    }

    pub fn writeAll(s: *const Sys, fd: Fd, bytes: []const u8) WriteError!void {
        return s.vtable.writeAll(s.ctx, fd, bytes);
    }

    pub fn pwriteAll(s: *const Sys, fd: Fd, bytes: []const u8, offset: u64) WriteError!void {
        return s.vtable.pwriteAll(s.ctx, fd, bytes, offset);
    }

    pub fn readFull(s: *const Sys, fd: Fd, buf: []u8) ReadError!usize {
        return s.vtable.readFull(s.ctx, fd, buf);
    }

    pub fn preadFull(s: *const Sys, fd: Fd, buf: []u8, offset: u64) ReadError!usize {
        return s.vtable.preadFull(s.ctx, fd, buf, offset);
    }

    pub fn flush(s: *const Sys, fd: Fd) WriteError!void {
        return s.vtable.flush(s.ctx, fd);
    }

    pub fn flushDir(s: *const Sys, path: [:0]const u8) WriteError!void {
        return s.vtable.flushDir(s.ctx, path);
    }

    pub fn flushDirFd(s: *const Sys, fd: Fd) WriteError!void {
        return s.vtable.flushDirFd(s.ctx, fd);
    }

    pub fn handOver(s: *const Sys, fd: Fd) WriteError!void {
        return if (s.vtable.handOver) |f| f(s.ctx, fd) else s.flush(fd);
    }

    pub fn truncate(s: *const Sys, fd: Fd, len: u64) WriteError!void {
        return s.vtable.truncate(s.ctx, fd, len);
    }

    pub fn unlink(s: *const Sys, path: [:0]const u8) WriteError!void {
        return s.vtable.unlink(s.ctx, path);
    }

    pub fn unlinkAt(s: *const Sys, dir: Fd, name: [:0]const u8) WriteError!void {
        return s.vtable.unlinkAt(s.ctx, dir, name);
    }

    pub fn rmdir(s: *const Sys, path: [:0]const u8) WriteError!void {
        return s.vtable.rmdir(s.ctx, path);
    }

    pub fn rmdirAt(s: *const Sys, dir: Fd, name: [:0]const u8) WriteError!void {
        return s.vtable.rmdirAt(s.ctx, dir, name);
    }

    pub fn rename(s: *const Sys, from: [:0]const u8, to: [:0]const u8) WriteError!void {
        return s.vtable.rename(s.ctx, from, to);
    }

    pub fn renameAt(s: *const Sys, from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) WriteError!void {
        return s.vtable.renameAt(s.ctx, from_dir, from, to_dir, to);
    }

    pub fn renamePreserveAt(s: *const Sys, from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) (WriteError || error{AlreadyExists})!void {
        return s.vtable.renamePreserveAt(s.ctx, from_dir, from, to_dir, to);
    }

    pub fn renameOrSwap(s: *const Sys, from: [:0]const u8, to: [:0]const u8) WriteError!Placed {
        return s.vtable.renameOrSwap(s.ctx, from, to);
    }

    pub fn renameOrSwapAt(s: *const Sys, dir: Fd, from: [:0]const u8, to: [:0]const u8) WriteError!Placed {
        return s.vtable.renameOrSwapAt(s.ctx, dir, from, to);
    }

    pub fn mkdirPrivate(s: *const Sys, path: [:0]const u8) WriteError!void {
        return s.vtable.mkdirPrivate(s.ctx, path);
    }

    pub fn mkdirExclusive(s: *const Sys, path: [:0]const u8) WriteError!void {
        return s.vtable.mkdirExclusive(s.ctx, path);
    }

    pub fn mkdirExclusiveAt(s: *const Sys, dir: Fd, name: [:0]const u8) WriteError!void {
        return s.vtable.mkdirExclusiveAt(s.ctx, dir, name);
    }

    pub fn stat(s: *const Sys, path: [:0]const u8) OpenError!Info {
        return s.vtable.stat(s.ctx, path);
    }

    pub fn statAt(s: *const Sys, dir: Fd, name: [:0]const u8) OpenError!Info {
        return s.vtable.statAt(s.ctx, dir, name);
    }

    pub fn fstat(s: *const Sys, fd: Fd) ReadError!Info {
        return s.vtable.fstat(s.ctx, fd);
    }

    pub fn listDir(s: *const Sys, gpa: std.mem.Allocator, path: [:0]const u8) ListError![][]u8 {
        return s.vtable.listDir(s.ctx, gpa, path);
    }

    pub fn filesAmong(s: *const Sys, path: [:0]const u8, names: []const []const u8) OpenError!?u32 {
        return s.vtable.filesAmong(s.ctx, path, names);
    }

    pub fn filesAmongAt(s: *const Sys, dir: Fd, name: [:0]const u8, names: []const []const u8) OpenError!?u32 {
        return s.vtable.filesAmongAt(s.ctx, dir, name, names);
    }

    pub fn lockExclusive(s: *const Sys, fd: Fd) LockError!void {
        return s.vtable.lockExclusive(s.ctx, fd);
    }

    pub fn realpath(s: *const Sys, path: [:0]const u8, buf: *[path_max]u8) OpenError![]const u8 {
        return s.vtable.realpath(s.ctx, path, buf);
    }

    pub fn geteuid(s: *const Sys) Uid {
        return s.vtable.geteuid(s.ctx);
    }

    pub fn wallNs(s: *const Sys) ClockError!i64 {
        return s.vtable.wallNs(s.ctx);
    }

    pub fn awakeNs(s: *const Sys) ClockError!u64 {
        return s.vtable.awakeNs(s.ctx);
    }

    pub fn randomBytes(s: *const Sys, buf: []u8) EntropyError!void {
        return s.vtable.randomBytes(s.ctx, buf);
    }

    /// Reads a whole file, of at most `max` bytes.
    pub fn readFileAlloc(s: *const Sys, gpa: std.mem.Allocator, path: [:0]const u8, max: usize) ReadFileError![]u8 {
        const fd = try s.open(path, .read);
        defer s.close(fd);
        const info = try s.fstat(fd);
        if (info.size > max) return error.TooLarge;
        const size: usize = @intCast(info.size);
        const buf = try gpa.alloc(u8, size);
        errdefer gpa.free(buf);
        const n = try s.readFull(fd, buf);
        if (n != size) return error.ReadFailed;
        return buf;
    }

    /// A name no other file has: `prefix`, then random hex.
    pub fn uniqueName(s: *const Sys, buf: []u8, prefix: []const u8) (EntropyError || error{NameTooLong})![]const u8 {
        var rnd: [8]u8 = undefined;
        try s.randomBytes(&rnd);
        return std.fmt.bufPrint(buf, "{s}{x}", .{ prefix, std.mem.readInt(u64, &rnd, .little) }) catch |err| switch (err) {
            error.NoSpaceLeft => error.NameTooLong,
        };
    }

    /// Writes a whole file in place of any older one: a new file beside it, under a random name
    /// made with `O_EXCL` and `O_NOFOLLOW`, flushed, then renamed over it, then the directory
    /// flushed. A reader sees the old file or the new one, never a part.
    pub fn writeFileAtomic(s: *const Sys, dir: [:0]const u8, name: []const u8, bytes: []const u8) (WriteError || error{NameTooLong})!void {
        try s.replaceFile(dir, name, bytes);
        try s.flushDir(dir);
    }

    /// `writeFileAtomic` up to the rename. After an error the old file is there as it was; after
    /// none the new one is, and is surely on the disk under its name once `dir` is flushed.
    pub fn replaceFile(s: *const Sys, dir: [:0]const u8, name: []const u8, bytes: []const u8) (WriteError || error{NameTooLong})!void {
        return s.replaceFileThrough(new_file_prefix, dir, name, bytes);
    }

    /// `replaceFile`, the name of its new file beginning with `prefix`: for a file of `dir` that
    /// another process than the one that calls `removeNewFiles` there writes.
    pub fn replaceFileThrough(s: *const Sys, prefix: []const u8, dir: [:0]const u8, name: []const u8, bytes: []const u8) (WriteError || error{NameTooLong})!void {
        var tmp_buf: PathBuf = undefined;
        var dst_buf: PathBuf = undefined;
        const dst = try pathZ(&dst_buf, "{s}/{s}", .{ dir, name });
        const new = try s.newFile(&tmp_buf, prefix, dir);
        errdefer s.unlink(new.path) catch |err| switch (err) {
            // The write already failed and says so. A new file left beside the old one is never
            // read: readers open only `name`.
            error.WriteFailed => {},
        };
        {
            defer s.close(new.fd);
            try s.writeAll(new.fd, bytes);
            try s.flush(new.fd);
        }
        try s.rename(new.path, dst);
    }

    /// `replaceFile` in parts, for files flushed together: written beside the one it is to replace, it is
    /// flushed by who staged it, then put in its place (`place`) or taken away (`unstage`).
    pub const Staged = struct { fd: Fd, tmp_buf: PathBuf, tmp_len: usize, dst_buf: PathBuf, dst_len: usize };

    pub fn stageFile(s: *const Sys, out: *Staged, dir: [:0]const u8, name: []const u8, bytes: []const u8) (WriteError || error{NameTooLong})!void {
        out.dst_len = (try pathZ(&out.dst_buf, "{s}/{s}", .{ dir, name })).len;
        const new = try s.newFile(&out.tmp_buf, new_file_prefix, dir);
        out.tmp_len = new.path.len;
        out.fd = new.fd;
        errdefer s.unstage(out);
        try s.writeAll(new.fd, bytes);
    }

    pub fn place(s: *const Sys, new: *const Staged) WriteError!void {
        errdefer s.unstage(new);
        try s.rename(new.tmp_buf[0..new.tmp_len :0], new.dst_buf[0..new.dst_len :0]);
        s.close(new.fd);
    }

    pub fn unstage(s: *const Sys, new: *const Staged) void {
        s.close(new.fd);
        s.unlink(new.tmp_buf[0..new.tmp_len :0]) catch |err| switch (err) {
            // One left there is never read, as in `replaceFileThrough`.
            error.WriteFailed => {},
        };
    }

    /// `writeFileAtomic`, its bytes made by `write(ctx, writer)` and written as they are made,
    /// through a buffer of 64 KiB: a file of any size is never held whole.
    pub fn writeFileAtomicWith(s: *const Sys, dir: [:0]const u8, name: []const u8, ctx: anytype, comptime write: anytype) !void {
        var tmp_buf: PathBuf = undefined;
        var dst_buf: PathBuf = undefined;
        const dst = try pathZ(&dst_buf, "{s}/{s}", .{ dir, name });
        const new = try s.newFile(&tmp_buf, new_file_prefix, dir);
        errdefer s.unlink(new.path) catch |err| switch (err) {
            // The write already failed and says so. A new file left beside the old one is never
            // read: readers open only `name`.
            error.WriteFailed => {},
        };
        {
            defer s.close(new.fd);
            var buf: [64 << 10]u8 = undefined;
            var fw: FdWriter = .{ .sys = s, .fd = new.fd, .interface = .{ .vtable = &.{ .drain = FdWriter.drain }, .buffer = &buf } };
            try write(ctx, &fw.interface);
            try fw.interface.flush();
            try s.flush(new.fd);
        }
        try s.rename(new.path, dst);
        try s.flushDir(dir);
    }

    /// `writeFileAtomic`, strictly under an already-open directory descriptor `dir`.
    pub fn writeFileAtomicAt(s: *const Sys, dir: Fd, name: [:0]const u8, bytes: []const u8) (WriteError || error{NameTooLong})!void {
        var tmp_buf: PathBuf = undefined;
        const new = try s.newFileAt(&tmp_buf, new_file_prefix, dir);
        errdefer s.unlinkAt(dir, new.name) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        {
            defer s.close(new.fd);
            try s.writeAll(new.fd, bytes);
            try s.flush(new.fd);
        }
        try s.renameAt(dir, new.name, dir, name);
        try s.flushDirFd(dir);
    }

    /// `writeFileAtomicWith`, strictly under an already-open directory descriptor `dir`.
    pub fn writeFileAtomicAtWith(s: *const Sys, dir: Fd, name: [:0]const u8, ctx: anytype, comptime write: anytype) !void {
        var tmp_buf: PathBuf = undefined;
        const new = try s.newFileAt(&tmp_buf, new_file_prefix, dir);
        errdefer s.unlinkAt(dir, new.name) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        {
            defer s.close(new.fd);
            var buf: [64 << 10]u8 = undefined;
            var fw: FdWriter = .{ .sys = s, .fd = new.fd, .interface = .{ .vtable = &.{ .drain = FdWriter.drain }, .buffer = &buf } };
            try write(ctx, &fw.interface);
            try fw.interface.flush();
            try s.flush(new.fd);
        }
        try s.renameAt(dir, new.name, dir, name);
        try s.flushDirFd(dir);
    }

    /// Writes `bytes` as `name` strictly under `dir`, creating a temp file with
    /// `O_CREAT | O_EXCL | O_NOFOLLOW`, flushing it, placing it with `renamePreserveAt`
    /// (refusing to overwrite any existing entry), and flushing `dir`.
    pub fn writeFileExclusiveAt(s: *const Sys, dir: Fd, name: [:0]const u8, bytes: []const u8) (WriteError || error{ AlreadyExists, NameTooLong })!void {
        var tmp_buf: PathBuf = undefined;
        const new = try s.newFileAt(&tmp_buf, new_file_prefix, dir);
        errdefer s.unlinkAt(dir, new.name) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        {
            defer s.close(new.fd);
            try s.writeAll(new.fd, bytes);
            try s.flush(new.fd);
        }
        try s.renamePreserveAt(dir, new.name, dir, name);
        try s.flushDirFd(dir);
    }

    /// Makes an empty file under `dir`, under a name that begins with `prefix` and no other file has.
    fn newFileAt(s: *const Sys, name_buf: *PathBuf, prefix: []const u8, dir: Fd) (WriteError || error{NameTooLong})!struct { name: [:0]const u8, fd: Fd } {
        var raw_buf: [96]u8 = undefined;
        const raw_name = s.uniqueName(&raw_buf, prefix) catch |err| switch (err) {
            error.EntropyFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        const name = try pathZ(name_buf, "{s}", .{raw_name});
        const fd = s.openAt(dir, name, .create_exclusive) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        return .{ .name = name, .fd = fd };
    }

    /// Makes an empty file in `dir`, under a name that begins with `prefix` and no other file has.
    fn newFile(s: *const Sys, path_buf: *PathBuf, prefix: []const u8, dir: [:0]const u8) (WriteError || error{NameTooLong})!struct { path: [:0]const u8, fd: Fd } {
        var name_buf: [96]u8 = undefined;
        // A file of no name of its own is not written.
        const name = s.uniqueName(&name_buf, prefix) catch |err| switch (err) {
            error.EntropyFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        const path = try pathZ(path_buf, "{s}/{s}", .{ dir, name });
        const fd = s.open(path, .create_exclusive) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        return .{ .path = path, .fd = fd };
    }

    /// Removes from `dir` every new file `writeFileAtomic` wrote there and a stop left before its
    /// rename. Nothing reads one, and it holds a copy of what was to replace its target: the seal
    /// key, the log or a segment. Only the one process that writes in `dir` calls it, before it
    /// writes there, so no rename of its own is under way. The removals are not flushed: one a
    /// crash undoes is removed by the next start.
    pub fn removeNewFiles(s: *const Sys, gpa: std.mem.Allocator, dir: [:0]const u8) (ListError || WriteError)!void {
        return s.removeNewFilesOf(gpa, new_file_prefix, dir);
    }

    /// `removeNewFiles`, of those `replaceFileThrough` names with `prefix`.
    pub fn removeNewFilesOf(s: *const Sys, gpa: std.mem.Allocator, prefix: []const u8, dir: [:0]const u8) (ListError || WriteError)!void {
        const names = try s.listDir(gpa, dir);
        defer freeNames(gpa, names);
        for (names) |name| {
            if (!isUniqueName(name, prefix)) continue;
            var buf: PathBuf = undefined;
            try s.unlink(try pathZ(&buf, "{s}/{s}", .{ dir, name }));
        }
    }
};

/// The start of the name of the new file `Sys.writeFileAtomic` writes beside its target.
const new_file_prefix = ".new-";

/// Whether `name` is one `Sys.writeFileAtomic` gives a new file: the prefix, then the 64 random
/// bits of `Sys.uniqueName` in lower-case hex.
pub fn isNewFileName(name: []const u8) bool {
    return isUniqueName(name, new_file_prefix);
}

fn isUniqueName(name: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    const hex = name[prefix.len..];
    if (hex.len == 0 or hex.len > 16) return false;
    for (hex) |ch| {
        if (std.mem.indexOfScalar(u8, "0123456789abcdef", ch) == null) return false;
    }
    return true;
}

/// The machine itself, through libc.
pub const real: Sys = .{ .ctx = &real_ctx, .vtable = &real_vtable };

var real_ctx: u8 = 0;

const real_vtable: Sys.VTable = .{
    .open = Real.open,
    .openAt = Real.openAt,
    .openDir = Real.openDir,
    .openDirAt = Real.openDirAt,
    .close = Real.close,
    .writeAll = Real.writeAll,
    .pwriteAll = Real.pwriteAll,
    .readFull = Real.readFull,
    .preadFull = Real.preadFull,
    .flush = Real.flush,
    .flushDir = Real.flushDir,
    .flushDirFd = Real.flushDirFd,
    .truncate = Real.truncate,
    .unlink = Real.unlink,
    .unlinkAt = Real.unlinkAt,
    .rmdir = Real.rmdir,
    .rmdirAt = Real.rmdirAt,
    .rename = Real.rename,
    .renameAt = Real.renameAt,
    .renamePreserveAt = Real.renamePreserveAt,
    .renameOrSwap = Real.renameOrSwap,
    .renameOrSwapAt = Real.renameOrSwapAt,
    .mkdirPrivate = Real.mkdirPrivate,
    .mkdirExclusive = Real.mkdirExclusive,
    .mkdirExclusiveAt = Real.mkdirExclusiveAt,
    .stat = Real.stat,
    .statAt = Real.statAt,
    .fstat = Real.fstat,
    .listDir = Real.listDir,
    .filesAmong = Real.filesAmong,
    .filesAmongAt = Real.filesAmongAt,
    .lockExclusive = Real.lockExclusive,
    .realpath = Real.realpath,
    .geteuid = Real.geteuid,
    .wallNs = Real.wallNs,
    .awakeNs = Real.awakeNs,
    .randomBytes = Real.randomBytes,
    .peerIdentity = Real.peerIdentity,
    .handOver = Real.handOver,
};

/// A writer to a descriptor of a machine, through a buffer: what `writeFileAtomicWith` writes
/// through.
const FdWriter = struct {
    sys: *const Sys,
    fd: Fd,
    interface: std.Io.Writer,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FdWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.put(w.buffer[0..w.end]);
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.put(bytes);
            n += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.put(pattern);
            n += pattern.len;
        }
        return n;
    }

    fn put(self: *FdWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        self.sys.writeAll(self.fd, bytes) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
        };
    }
};

/// The free functions of this file, as the table takes them.
const Real = struct {
    fn peerIdentity(_: *anyopaque, fd: Fd, out: *peer_auth.Identity) void {
        peer_auth.identify(fd, out);
    }
    fn open(_: *anyopaque, path: [:0]const u8, mode: OpenMode) OpenError!Fd {
        return file.open(path, mode);
    }
    fn openAt(_: *anyopaque, dir: Fd, name: [:0]const u8, mode: OpenMode) OpenError!Fd {
        return file.openAt(dir, name, mode);
    }
    fn openDir(_: *anyopaque, path: [:0]const u8) OpenError!Fd {
        return file.openDir(path);
    }
    fn openDirAt(_: *anyopaque, dir: Fd, name: [:0]const u8) OpenError!Fd {
        return file.openDirAt(dir, name);
    }
    fn close(_: *anyopaque, fd: Fd) void {
        file.close(fd);
    }
    fn writeAll(_: *anyopaque, fd: Fd, bytes: []const u8) WriteError!void {
        return file.writeAll(fd, bytes);
    }
    fn pwriteAll(_: *anyopaque, fd: Fd, bytes: []const u8, offset: u64) WriteError!void {
        return file.pwriteAll(fd, bytes, offset);
    }
    fn readFull(_: *anyopaque, fd: Fd, buf: []u8) ReadError!usize {
        return file.readFull(fd, buf);
    }
    fn preadFull(_: *anyopaque, fd: Fd, buf: []u8, offset: u64) ReadError!usize {
        return file.preadFull(fd, buf, offset);
    }
    fn flush(_: *anyopaque, fd: Fd) WriteError!void {
        return file.flush(fd);
    }
    fn flushDir(_: *anyopaque, path: [:0]const u8) WriteError!void {
        return file.flushDir(path);
    }
    fn flushDirFd(_: *anyopaque, fd: Fd) WriteError!void {
        return file.flushDirFd(fd);
    }
    fn handOver(_: *anyopaque, fd: Fd) WriteError!void {
        return file.handOver(fd);
    }
    fn truncate(_: *anyopaque, fd: Fd, len: u64) WriteError!void {
        return file.truncate(fd, len);
    }
    fn unlink(_: *anyopaque, path: [:0]const u8) WriteError!void {
        return file.unlink(path);
    }
    fn unlinkAt(_: *anyopaque, dir: Fd, name: [:0]const u8) WriteError!void {
        return file.unlinkAt(dir, name);
    }
    fn rmdir(_: *anyopaque, path: [:0]const u8) WriteError!void {
        return file.rmdir(path);
    }
    fn rmdirAt(_: *anyopaque, dir: Fd, name: [:0]const u8) WriteError!void {
        return file.rmdirAt(dir, name);
    }
    fn rename(_: *anyopaque, from: [:0]const u8, to: [:0]const u8) WriteError!void {
        return file.rename(from, to);
    }
    fn renameAt(_: *anyopaque, from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) WriteError!void {
        return file.renameAt(from_dir, from, to_dir, to);
    }
    fn renamePreserveAt(_: *anyopaque, from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) (WriteError || error{AlreadyExists})!void {
        return file.renamePreserveAt(from_dir, from, to_dir, to);
    }
    fn renameOrSwap(_: *anyopaque, from: [:0]const u8, to: [:0]const u8) WriteError!Placed {
        return file.renameOrSwap(from, to);
    }
    fn renameOrSwapAt(_: *anyopaque, dir: Fd, from: [:0]const u8, to: [:0]const u8) WriteError!Placed {
        return file.renameOrSwapAt(dir, from, to);
    }
    fn mkdirPrivate(_: *anyopaque, path: [:0]const u8) WriteError!void {
        return file.mkdirPrivate(path);
    }
    fn mkdirExclusive(_: *anyopaque, path: [:0]const u8) WriteError!void {
        return file.mkdirExclusive(path);
    }
    fn mkdirExclusiveAt(_: *anyopaque, dir: Fd, name: [:0]const u8) WriteError!void {
        return file.mkdirExclusiveAt(dir, name);
    }
    fn stat(_: *anyopaque, path: [:0]const u8) OpenError!Info {
        return file.stat(path);
    }
    fn statAt(_: *anyopaque, dir: Fd, name: [:0]const u8) OpenError!Info {
        return file.statAt(dir, name);
    }
    fn fstat(_: *anyopaque, fd: Fd) ReadError!Info {
        return file.fstat(fd);
    }
    fn listDir(_: *anyopaque, gpa: std.mem.Allocator, path: [:0]const u8) ListError![][]u8 {
        return file.listDir(gpa, path);
    }
    fn filesAmong(_: *anyopaque, path: [:0]const u8, names: []const []const u8) OpenError!?u32 {
        return file.filesAmong(path, names);
    }
    fn filesAmongAt(_: *anyopaque, dir: Fd, name: [:0]const u8, names: []const []const u8) OpenError!?u32 {
        return file.filesAmongAt(dir, name, names);
    }
    fn lockExclusive(_: *anyopaque, fd: Fd) LockError!void {
        return file.lockExclusive(fd);
    }
    fn realpath(_: *anyopaque, path: [:0]const u8, buf: *[path_max]u8) OpenError![]const u8 {
        return file.realpath(path, buf);
    }
    fn geteuid(_: *anyopaque) Uid {
        return file.geteuid();
    }
    fn wallNs(_: *anyopaque) ClockError!i64 {
        return tryWallNs();
    }
    fn awakeNs(_: *anyopaque) ClockError!u64 {
        return tryAwakeNs();
    }
    fn randomBytes(_: *anyopaque, buf: []u8) EntropyError!void {
        return file.randomBytes(buf);
    }
};

test "a flush, a lock and an atomic write" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    try writeFileAtomic(dir, "f", "hello");
    var f_buf: PathBuf = undefined;
    const f = try pathZ(&f_buf, "{s}/f", .{dir});
    const back = try readFileAlloc(std.testing.allocator, f, 100);
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings("hello", back);
    const info = try stat(f);
    try std.testing.expect(!info.sharedWithOthers());

    const a = try open(f, .read_write_create);
    defer close(a);
    const b = try open(f, .read_write_create);
    defer close(b);
    try lockExclusive(a);
    try std.testing.expectError(error.AlreadyLocked, lockExclusive(b));
    try flush(a);
}

test "a directory that cannot be read is neither missing nor empty" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    const empty = try listDir(std.testing.allocator, dir);
    defer freeNames(std.testing.allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    var gone_buf: PathBuf = undefined;
    try std.testing.expectError(error.NotFound, listDir(std.testing.allocator, try pathZ(&gone_buf, "{s}/none", .{dir})));
    // Root reads every directory, whatever its mode.
    if (geteuid() == 0) return;
    try chmod(dir, 0);
    defer chmod(dir, 0o700) catch |err| switch (err) {
        error.WriteFailed => @panic("the test directory cannot be given back its mode"),
    };
    try std.testing.expectError(error.AccessDenied, listDir(std.testing.allocator, dir));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;

test "a directory read for named files stops at the first other entry and follows no link" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    const names = [_][]const u8{ "receipt.md", "record.jsonl", "diffs.json" };
    var p_buf: PathBuf = undefined;

    try std.testing.expectEqual(@as(?u32, 0), try filesAmong(dir, &names));
    try writeFileAtomic(dir, "record.jsonl", "x");
    try std.testing.expectEqual(@as(?u32, 0b010), try filesAmong(dir, &names));
    try writeFileAtomic(dir, "receipt.md", "x");
    try std.testing.expectEqual(@as(?u32, 0b011), try filesAmong(dir, &names));

    // Not a directory, not there, or reached through a link: never read.
    try std.testing.expectError(error.AccessDenied, filesAmong(try pathZ(&p_buf, "{s}/receipt.md", .{dir}), &names));
    try std.testing.expectError(error.NotFound, filesAmong(try pathZ(&p_buf, "{s}/none", .{dir}), &names));
    var link_buf: PathBuf = undefined;
    const link = try pathZ(&link_buf, "{s}-link", .{dir});
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(dir.ptr, link.ptr));
    defer _ = c.unlink(link.ptr);
    try std.testing.expectError(error.AccessDenied, filesAmong(link, &names));

    // An entry of a named name that is not a regular file.
    const third = try pathZ(&p_buf, "{s}/diffs.json", .{dir});
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(third.ptr, 0o600));
    try std.testing.expectEqual(@as(?u32, null), try filesAmong(dir, &names));
    try unlink(third);
    try std.testing.expectEqual(@as(c_int, 0), c.symlink("receipt.md", third.ptr));
    try std.testing.expectEqual(@as(?u32, null), try filesAmong(dir, &names));
    try unlink(third);
    try mkdirExclusive(third);
    try std.testing.expectEqual(@as(?u32, null), try filesAmong(dir, &names));
    try rmdir(third);
    try std.testing.expectEqual(@as(?u32, 0b011), try filesAmong(dir, &names));

    // A large directory of other files: the first of them ends the read, and the call takes no
    // allocator, so it allocates nothing whatever the directory holds.
    for (0..512) |i| {
        const fd = try open(try pathZ(&p_buf, "{s}/n-{d}", .{ dir, i }), .create_exclusive);
        close(fd);
    }
    try std.testing.expectEqual(@as(?u32, null), try filesAmong(dir, &names));

    // Root reads every directory, whatever its mode.
    if (geteuid() == 0) return;
    try chmod(dir, 0);
    defer chmod(dir, 0o700) catch |err| switch (err) {
        error.WriteFailed => @panic("the test directory cannot be given back its mode"),
    };
    try std.testing.expectError(error.AccessDenied, filesAmong(dir, &names));
}

test "a size below zero is refused, never read as an empty file" {
    var st: Stat = .{ .dev = 1, .ino = 2, .uid = 501, .mode = c.S.IFREG | 0o600, .size = -1, .mtime_ns = 0 };
    try std.testing.expectError(error.BadSize, infoOf(st));
    st.size = 7;
    try std.testing.expectEqual(@as(u64, 7), (try infoOf(st)).size);
}

test "a file, a directory and a link read the same through a path and through a descriptor" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    try writeFileAtomic(dir, "f", "hello");
    var f_buf: PathBuf = undefined;
    const f = try pathZ(&f_buf, "{s}/f", .{dir});
    var l_buf: PathBuf = undefined;
    const l = try pathZ(&l_buf, "{s}/l", .{dir});
    try std.testing.expectEqual(@as(c_int, 0), c.symlink("f", l.ptr));

    const by_path = try stat(f);
    try std.testing.expectEqual(Info.Kind.file, by_path.kind);
    try std.testing.expectEqual(@as(u64, 5), by_path.size);
    try std.testing.expectEqual(@as(u32, 0o600), by_path.mode);
    try std.testing.expectEqual(geteuid(), by_path.uid);
    const fd = try open(f, .read);
    defer close(fd);
    const by_fd = try fstat(fd);
    try std.testing.expect(by_fd.sameFile(by_path));
    try std.testing.expectEqual(by_path.mtime_ns, by_fd.mtime_ns);

    const d = try stat(dir);
    try std.testing.expectEqual(Info.Kind.directory, d.kind);
    try std.testing.expect(!d.sameFile(by_path));
    const dfd = try openDir(dir);
    defer close(dfd);
    try std.testing.expect((try fstat(dfd)).sameFile(d));
    // A link is read as itself, never followed.
    const link = try stat(l);
    try std.testing.expectEqual(Info.Kind.symlink, link.kind);
    try std.testing.expect(!link.sameFile(by_path));
    var gone_buf: PathBuf = undefined;
    try std.testing.expectError(error.NotFound, stat(try pathZ(&gone_buf, "{s}/none", .{dir})));
    try std.testing.expectError(error.NotFound, stat(try pathZ(&gone_buf, "{s}/f/none", .{dir})));
}

test "random bytes fill the whole buffer, of any size, and differ between two calls" {
    var a: [1000]u8 = @splat(0);
    var b: [1000]u8 = @splat(0);
    try randomBytes(&a);
    try randomBytes(&b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    // The last bytes are written too: a run of 64 zeros at the end would be a buffer cut short.
    try std.testing.expect(!std.mem.allEqual(u8, a[a.len - 64 ..], 0));
    try std.testing.expect(!std.mem.allEqual(u8, b[b.len - 64 ..], 0));
}

test "a directory is locked once, through any descriptor of it, and released when its holder closes" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    const a = try openDir(dir);
    const b = try openDir(dir);
    defer close(b);
    try lockExclusive(a);
    try std.testing.expectError(error.AlreadyLocked, lockExclusive(b));
    close(a);
    try lockExclusive(b);
}

test "a terminal's settings are read into the bytes of Termios and none past them, and written as they are" {
    const pty = struct {
        extern "c" fn posix_openpt(flags: c_int) c_int;
        extern "c" fn grantpt(fd: c_int) c_int;
        extern "c" fn unlockpt(fd: c_int) c_int;
        extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
    };
    const flags: u32 = @bitCast(c.O{ .ACCMODE = .RDWR, .NOCTTY = true });
    const master = pty.posix_openpt(@bitCast(flags));
    try std.testing.expect(master >= 0);
    defer close(master);
    try std.testing.expect(pty.grantpt(master) == 0 and pty.unlockpt(master) == 0);
    const terminal = c.open(pty.ptsname(master).?, .{ .ACCMODE = .RDWR, .NOCTTY = true });
    try std.testing.expect(terminal >= 0);
    defer close(terminal);
    const Guarded = extern struct { t: Termios, after: [64]u8 };
    var g: Guarded = .{ .t = undefined, .after = @splat(0xa5) };
    try std.testing.expectEqual(@as(c_int, 0), tcgetattr(terminal, &g.t));
    try std.testing.expectEqualSlices(u8, &@as([64]u8, @splat(0xa5)), &g.after);
    const was = g.t.lflag.ECHO;
    var changed = g.t;
    changed.lflag.ECHO = !was;
    try std.testing.expectEqual(@as(c_int, 0), tcsetattr(terminal, .NOW, &changed));
    var read: Termios = undefined;
    try std.testing.expectEqual(@as(c_int, 0), tcgetattr(terminal, &read));
    try std.testing.expectEqual(!was, read.lflag.ECHO);
    try std.testing.expectEqual(@as(c_int, 0), tcsetattr(terminal, .NOW, &g.t));
    try std.testing.expectEqual(@as(c_int, 0), tcgetattr(terminal, &read));
    try std.testing.expectEqual(was, read.lflag.ECHO);
}

test "a descriptor that cannot be set not to wait is a failure, never left as it is" {
    var fds: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    close(fds[1]);
    try setNonBlocking(fds[0]);
    close(fds[0]);
    // Closed: neither read nor set.
    try std.testing.expectError(error.NonBlockingFailed, setNonBlocking(fds[0]));
}

test "a file written only when none is there never replaces one, and leaves no new file beside it" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    var f_buf: PathBuf = undefined;
    const f = try pathZ(&f_buf, "{s}/pin", .{dir});
    try std.testing.expectEqual(Created.written, try writeFileNew(dir, "pin", "first"));
    try std.testing.expectEqual(@as(u32, 0o600), (try stat(f)).mode & 0o777);
    // No check of the caller first: the second write finds the first and leaves it.
    try std.testing.expectEqual(Created.kept, try writeFileNew(dir, "pin", "second"));
    const back = try readFileAlloc(std.testing.allocator, f, 100);
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings("first", back);
    const names = try listDir(std.testing.allocator, dir);
    defer freeNames(std.testing.allocator, names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
}

test "a locked file is copied to one that is not locked, with the mode asked for, and a copy that fails leaves nothing" {
    if (comptime !is_darwin) return error.SkipZigTest;
    var td = try @import("testdir.zig").make();
    defer td.remove();
    try @import("testdir.zig").writeFile(td.path(), "from", "the bytes");
    var from_buf: PathBuf = undefined;
    const from = try pathZ(&from_buf, "{s}/from", .{td.path()});
    try std.testing.expectEqual(@as(c_int, 0), chflags(from.ptr, uf_immutable));
    defer _ = chflags(from.ptr, 0);
    for ([_]?c.mode_t{ 0o600, null }, 0..) |mode, i| {
        var to_buf: PathBuf = undefined;
        const to = try pathZ(&to_buf, "{s}/to-{d}", .{ td.path(), i });
        // Whatever comes of the copy, the test's directory can be removed.
        defer _ = chflags(to.ptr, 0);
        cloneOrCopy(&real, from, to, mode) catch |err| {
            try std.testing.expectError(error.NotFound, stat(to));
            return err;
        };
        if (mode) |m| try std.testing.expectEqual(@as(u32, m), (try stat(to)).mode);
        try unlink(to);
    }
}

test "a copy of a file reached through a link is a file of its own, or none" {
    var td = try testdir.make();
    defer td.remove();
    try testdir.writeFile(td.path(), "elsewhere", "the base disk");
    var target_buf: PathBuf = undefined;
    const target = try pathZ(&target_buf, "{s}/elsewhere", .{td.path()});
    var from_buf: PathBuf = undefined;
    const from = try pathZ(&from_buf, "{s}/disk.raw", .{td.path()});
    var to_buf: PathBuf = undefined;
    const to = try pathZ(&to_buf, "{s}/copy.raw", .{td.path()});
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(target.ptr, from.ptr));
    try std.testing.expectError(error.IoFailed, cloneOrCopy(&real, from, to, 0o600));
    try std.testing.expectError(error.NotFound, stat(to));
}

test "cloneOrCopyCancelable aborts on stopping and removes partial destination" {
    var td = try testdir.make();
    defer td.remove();
    const size: usize = 3 * 1024 * 1024;
    const payload = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(payload);
    @memset(payload, 0x3c);
    var from_buf: PathBuf = undefined;
    const from = try pathZ(&from_buf, "{s}/src.raw", .{td.path()});
    {
        const fd = try open(from, .write_create);
        defer close(fd);
        try writeAll(fd, payload);
    }
    var to_buf: PathBuf = undefined;
    const to = try pathZ(&to_buf, "{s}/dst.raw", .{td.path()});

    const Wrapper = struct {
        stopping: *std.atomic.Value(bool),
        chunks: usize = 0,
        cancel_after: ?usize = null,

        fn writeAllHook(ctx: *anyopaque, fd: Fd, bytes: []const u8) WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try real.writeAll(fd, bytes);
            self.chunks += 1;
            if (self.cancel_after) |n| if (self.chunks >= n) self.stopping.store(true, .release);
        }
    };
    var vt = real.vtable.*;
    vt.writeAll = Wrapper.writeAllHook;

    // 1. Cancel after first 1 MiB chunk -> error.Cancelled, only 1 chunk written, dst unlinked.
    var stopping: std.atomic.Value(bool) = .init(false);
    var w: Wrapper = .{ .stopping = &stopping, .cancel_after = 1 };
    const s: Sys = .{ .ctx = &w, .vtable = &vt };
    try std.testing.expectError(error.Cancelled, cloneOrCopyCancelable(&s, from, to, null, &stopping));
    try std.testing.expectEqual(@as(usize, 1), w.chunks);
    try std.testing.expectError(error.NotFound, stat(to));

    // 2. Contrast: without cancellation, all 3 chunks copy cleanly.
    stopping.store(false, .release);
    w.chunks = 0;
    w.cancel_after = null;
    try cloneOrCopyCancelable(&s, from, to, null, &stopping);
    try std.testing.expectEqual(@as(usize, 3), w.chunks);
    try std.testing.expectEqual(@as(u64, size), (try stat(to)).size);
}

test "removing a tree that is a link removes the link, and nothing of what it leads to" {
    var td = try @import("testdir.zig").make();
    defer td.remove();
    var kept_buf: PathBuf = undefined;
    const kept = try pathZ(&kept_buf, "{s}/kept", .{td.path()});
    try mkdirPrivate(kept);
    try @import("testdir.zig").writeFile(kept, "file", "x");
    var link_buf: PathBuf = undefined;
    const link = try pathZ(&link_buf, "{s}/link", .{td.path()});
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(kept.ptr, link.ptr));
    try removeTree(std.testing.allocator, link, 4);
    try std.testing.expectError(error.NotFound, stat(link));
    var file_buf: PathBuf = undefined;
    _ = try stat(try pathZ(&file_buf, "{s}/file", .{kept}));

    // With a slash at its end the path is the same link.
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(kept.ptr, link.ptr));
    var slash_buf: PathBuf = undefined;
    try removeTree(std.testing.allocator, try pathZ(&slash_buf, "{s}//", .{link}), 4);
    try std.testing.expectError(error.NotFound, stat(link));
    _ = try stat(try pathZ(&file_buf, "{s}/file", .{kept}));
    // A directory with one goes whole, a link in it as itself.
    const deep = try pathZ(&link_buf, "{s}/deep", .{td.path()});
    try mkdirPrivate(deep);
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(kept.ptr, (try pathZ(&slash_buf, "{s}/link", .{deep})).ptr));
    try removeTree(std.testing.allocator, try pathZ(&slash_buf, "{s}/", .{deep}), 0);
    try std.testing.expectError(error.NotFound, stat(deep));
    _ = try stat(try pathZ(&file_buf, "{s}/file", .{kept}));
    try std.testing.expectError(error.WriteFailed, removeTree(std.testing.allocator, "//", 0));
}

test "a directory swapped for a link while its tree is removed is not gone through" {
    var td = try @import("testdir.zig").make();
    defer td.remove();
    var kept_buf: PathBuf = undefined;
    const kept = try pathZ(&kept_buf, "{s}/kept", .{td.path()});
    try mkdirPrivate(kept);
    try @import("testdir.zig").writeFile(kept, "file", "x");
    var top_buf: PathBuf = undefined;
    const top = try pathZ(&top_buf, "{s}/top", .{td.path()});
    try mkdirPrivate(top);
    try @import("testdir.zig").writeFile(top, "file", "y");
    // The swap comes at the first memory the removal asks for, once it has looked at the path.
    const Swap = struct {
        top: [:0]const u8,
        kept: [:0]const u8,
        moved: [:0]const u8,
        done: bool = false,

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.done) {
                self.done = true;
                _ = c.rename(self.top.ptr, self.moved.ptr);
                _ = c.symlink(self.kept.ptr, self.top.ptr);
            }
            return std.testing.allocator.rawAlloc(len, alignment, ra);
        }
        fn resize(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
            return std.testing.allocator.rawResize(m, a, n, ra);
        }
        fn remap(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
            return std.testing.allocator.rawRemap(m, a, n, ra);
        }
        fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
            std.testing.allocator.rawFree(m, a, ra);
        }
    };
    var moved_buf: PathBuf = undefined;
    var swap: Swap = .{ .top = top, .kept = kept, .moved = try pathZ(&moved_buf, "{s}/moved", .{td.path()}) };
    const gpa: std.mem.Allocator = .{ .ptr = &swap, .vtable = &.{ .alloc = Swap.alloc, .resize = Swap.resize, .remap = Swap.remap, .free = Swap.free } };
    // The link itself is no directory to remove.
    try std.testing.expectError(error.WriteFailed, removeTree(gpa, top, 4));
    var file_buf: PathBuf = undefined;
    _ = try stat(try pathZ(&file_buf, "{s}/file", .{kept}));
}

test "a file is written through a link to its directory, and the write is a success" {
    var td = try @import("testdir.zig").make();
    defer td.remove();
    var kept_buf: PathBuf = undefined;
    const kept = try pathZ(&kept_buf, "{s}/kept", .{td.path()});
    try mkdirPrivate(kept);
    var link_buf: PathBuf = undefined;
    const link = try pathZ(&link_buf, "{s}/link", .{td.path()});
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(kept.ptr, link.ptr));
    try writeFileAtomic(link, "file", "new");
    var file_buf: PathBuf = undefined;
    const got = try readFileAlloc(std.testing.allocator, try pathZ(&file_buf, "{s}/file", .{kept}), 16);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("new", got);
}

test "a path whose real one is longer than a path here is refused, and nothing past the buffer is written" {
    // A Mac makes no directory whose real path is that long.
    if (comptime is_darwin) return error.SkipZigTest;
    var td = try @import("testdir.zig").make();
    defer td.remove();
    // Three links, each to a directory deeper than the last: a short path of a long real one.
    const part: [200]u8 = @splat('d');
    var at_buf: PathBuf = undefined;
    var at: [:0]const u8 = try pathZ(&at_buf, "{s}", .{td.path()});
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        var dir_buf: PathBuf = undefined;
        const dir = try pathZ(&dir_buf, "{s}/{s}", .{ at, &part });
        try mkdirPrivate(dir);
        var link_buf: PathBuf = undefined;
        const link = try pathZ(&link_buf, "{s}/l{d}", .{ td.path(), i });
        try std.testing.expectEqual(@as(c_int, 0), c.symlink(dir.ptr, link.ptr));
        at = try pathZ(&at_buf, "{s}", .{link});
    }
    var held: struct { buf: [path_max]u8, after: [2 * path_max]u8 } = .{ .buf = undefined, .after = @splat(0xaa) };
    try std.testing.expectError(error.NameTooLong, realpath(at, &held.buf));
    for (held.after) |b| try std.testing.expectEqual(@as(u8, 0xaa), b);
}
