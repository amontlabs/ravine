//! The storage's calls to the system, in the one folder that holds a computer's disk, its deltas,
//! its bases and its forks. `StorageIo` puts every call behind one interface so that the same
//! store runs on the Mac (`PosixStorageIo`) and on a simulated machine that loses, tears, zeroes
//! and reorders what was not flushed, and runs out of space where a test says (`SimStorageIo`).
//!
//! A flush is `F_FULLFSYNC` on macOS: plain `fsync` leaves the bytes in the drive's cache, out of
//! order. A flush that fails is a write that failed: on APFS a write over a block shared with a
//! clone is accepted, then fails at the flush with `ENOSPC`, while reads already see it.
//!
//! A clone shares every block of its source (`fork-shares-disk-blocks-v3`): `clonefile` on APFS,
//! and `FICLONE` on Linux, which XFS and Btrfs take and ext4 refuses. A fork is never a copy of
//! the whole disk: where the file system shares no blocks the clone fails, and the engine does
//! not start on such a folder (`probeReflink`). Only a test, which runs wherever its machine
//! keeps temporary files, copies instead.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    /// The volume is full: `ENOSPC`, at a write, a flush, a reservation, a clone or a punch.
    NoSpace,
    NotFound,
    AlreadyExists,
    /// Any other failure of the system.
    Failed,
    /// The simulated machine stopped: every call fails until it starts again.
    Crashed,
};

/// A file opened in the folder.
pub const Handle = struct { id: u32 };

/// The longest name of a file in the folder.
pub const name_max = 64;
/// The most names a listing of the folder holds; a folder with more is refused. It holds the
/// two files of each of the 256 deltas a chain reads, 128 bases, the files of 128 forks, the
/// disk and a restore's two files (`chain.zig`), with room to spare.
pub const names_max = 1024;

pub const Name = struct {
    buf: [name_max]u8 = @splat(0),
    len: u8 = 0,

    pub fn of(text: []const u8) Error!Name {
        if (text.len > name_max) return error.Failed;
        var n: Name = .{};
        @memcpy(n.buf[0..text.len], text);
        n.len = @intCast(text.len);
        return n;
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.buf[0..self.len];
    }
};

/// The names of a folder, in no order.
pub const Names = struct {
    items: [names_max]Name = undefined,
    len: usize = 0,

    pub fn add(self: *Names, text: []const u8) Error!void {
        if (self.len == names_max) return error.Failed;
        self.items[self.len] = try Name.of(text);
        self.len += 1;
    }

    pub fn slice(self: *const Names) []const Name {
        return self.items[0..self.len];
    }
};

pub const StorageIo = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Makes the file `name`; with `exclusive`, a file already there is `AlreadyExists`
        /// (`O_EXCL`), else it is opened as it is.
        create: *const fn (*anyopaque, []const u8, bool) Error!Handle,
        open: *const fn (*anyopaque, []const u8) Error!Handle,
        close: *const fn (*anyopaque, Handle) void,
        pwrite: *const fn (*anyopaque, Handle, []const u8, u64) Error!void,
        /// Reads until `buf` is full or the end; returns the bytes read.
        pread: *const fn (*anyopaque, Handle, []u8, u64) Error!usize,
        size: *const fn (*anyopaque, Handle) Error!u64,
        /// `F_FULLFSYNC`: what was written to the file reaches the drive.
        fullsync: *const fn (*anyopaque, Handle) Error!void,
        /// Sets space aside for `len` more bytes past the end (`F_PREALLOCATE`).
        reserve: *const fn (*anyopaque, Handle, u64) Error!void,
        /// Frees the 4 KiB-aligned range, which then reads as zeros (`F_PUNCHHOLE`).
        punch: *const fn (*anyopaque, Handle, u64, u64) Error!void,
        /// Makes the folder's entries durable: files made, renamed and removed.
        sync_dir: *const fn (*anyopaque) Error!void,
        rename: *const fn (*anyopaque, []const u8, []const u8) Error!void,
        unlink: *const fn (*anyopaque, []const u8) Error!void,
        /// A block-sharing clone of `from` at `to`, which must not exist (`clonefile`).
        clone: *const fn (*anyopaque, []const u8, []const u8) Error!void,
        exists: *const fn (*anyopaque, []const u8) Error!bool,
        list: *const fn (*anyopaque, *Names) Error!void,
        /// Byte offset `>= off` of the next non-hole data region, or `null` at/past EOF or in a
        /// trailing hole (`SEEK_DATA`). Falls back to `off` when unsupported.
        next_data: *const fn (*anyopaque, Handle, u64) Error!?u64,
        /// The bytes the volume has left for this user (`fstatvfs`), or null when it does not say.
        free: *const fn (*anyopaque) ?u64 = freeUnknown,
    };

    fn freeUnknown(_: *anyopaque) ?u64 {
        return null;
    }

    pub fn create(s: StorageIo, name: []const u8, exclusive: bool) Error!Handle {
        return s.vtable.create(s.ptr, name, exclusive);
    }
    pub fn open(s: StorageIo, name: []const u8) Error!Handle {
        return s.vtable.open(s.ptr, name);
    }
    pub fn close(s: StorageIo, h: Handle) void {
        s.vtable.close(s.ptr, h);
    }
    pub fn pwrite(s: StorageIo, h: Handle, bytes: []const u8, off: u64) Error!void {
        return s.vtable.pwrite(s.ptr, h, bytes, off);
    }
    pub fn pread(s: StorageIo, h: Handle, buf: []u8, off: u64) Error!usize {
        return s.vtable.pread(s.ptr, h, buf, off);
    }
    pub fn size(s: StorageIo, h: Handle) Error!u64 {
        return s.vtable.size(s.ptr, h);
    }
    pub fn fullsync(s: StorageIo, h: Handle) Error!void {
        return s.vtable.fullsync(s.ptr, h);
    }
    pub fn reserve(s: StorageIo, h: Handle, len: u64) Error!void {
        return s.vtable.reserve(s.ptr, h, len);
    }
    pub fn punch(s: StorageIo, h: Handle, off: u64, len: u64) Error!void {
        return s.vtable.punch(s.ptr, h, off, len);
    }
    pub fn syncDir(s: StorageIo) Error!void {
        return s.vtable.sync_dir(s.ptr);
    }
    pub fn rename(s: StorageIo, from: []const u8, to: []const u8) Error!void {
        return s.vtable.rename(s.ptr, from, to);
    }
    pub fn free(s: StorageIo) ?u64 {
        return s.vtable.free(s.ptr);
    }
    pub fn unlink(s: StorageIo, name: []const u8) Error!void {
        return s.vtable.unlink(s.ptr, name);
    }
    pub fn clone(s: StorageIo, from: []const u8, to: []const u8) Error!void {
        return s.vtable.clone(s.ptr, from, to);
    }
    pub fn exists(s: StorageIo, name: []const u8) Error!bool {
        return s.vtable.exists(s.ptr, name);
    }
    pub fn list(s: StorageIo, out: *Names) Error!void {
        out.len = 0;
        return s.vtable.list(s.ptr, out);
    }
    pub fn nextData(s: StorageIo, h: Handle, off: u64) Error!?u64 {
        return s.vtable.next_data(s.ptr, h, off);
    }

    /// Reads exactly `buf.len` bytes; a file that ends first fails.
    pub fn preadExact(s: StorageIo, h: Handle, buf: []u8, off: u64) Error!void {
        const got = try s.pread(h, buf, off);
        if (got != buf.len) return error.Failed;
    }

    /// Removes `name`, and says nothing when it is not there.
    pub fn unlinkIfThere(s: StorageIo, name: []const u8) Error!void {
        s.unlink(name) catch |err| switch (err) {
            error.NotFound => {},
            error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
        };
    }
};

// ---------------------------------------------------------------------------------------------
// The Mac and Linux: libc in one folder.

const c = std.c;
const linux = std.os.linux;
const is_darwin = builtin.os.tag.isDarwin();
const is_linux = switch (builtin.os.tag) {
    .linux => true,
    else => false,
};
const path_max = 1024;

/// The most times a call cut short by a signal is made again.
const intr_max = 1000;
/// `SEEK_DATA`: `4` on Darwin (`<sys/_types/_seek_set.h>`), `3` on Linux (`<linux/fs.h>`).
const seek_data: c_int = if (is_darwin) 4 else 3;

pub fn errorOfErrno(e: c.E) Error {
    return switch (e) {
        .NOSPC, .DQUOT => error.NoSpace,
        .NOENT => error.NotFound,
        .EXIST => error.AlreadyExists,
        else => error.Failed,
    };
}

pub fn pwriteFd(fd: c.fd_t, bytes: []const u8, off: u64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const at = std.math.cast(c.off_t, off + done) orelse return error.Failed;
        const rc = c.pwrite(fd, bytes[done..].ptr, bytes.len - done, at);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => |e| return errorOfErrno(e),
        };
        if (rc == 0) return error.Failed;
        done += @intCast(rc);
    }
}

pub fn preadFd(fd: c.fd_t, buf: []u8, off: u64) Error!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const at = std.math.cast(c.off_t, off + done) orelse return error.Failed;
        const rc = c.pread(fd, buf[done..].ptr, buf.len - done, at);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => |e| return errorOfErrno(e),
        };
        if (rc == 0) break;
        done += @intCast(rc);
    }
    return done;
}

pub fn fileSizeFd(fd: c.fd_t) Error!u64 {
    const end = c.lseek(fd, 0, c.SEEK.END);
    if (end < 0) return error.Failed;
    return @intCast(end);
}

pub fn flushFd(fd: c.fd_t) Error!void {
    while (true) {
        const rc = if (is_darwin) c.fcntl(fd, c.F.FULLFSYNC) else c.fsync(fd);
        if (rc != -1) return;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => |e| return errorOfErrno(e),
        }
    }
}

extern "c" fn clonefileat(src_dirfd: c.fd_t, src: [*:0]const u8, dst_dirfd: c.fd_t, dst: [*:0]const u8, flags: u32) c_int;

/// Why a block-sharing clone was not made.
pub const ShareError = error{
    /// The file system makes no block-sharing clone of these two files: it shares no blocks at
    /// all, as ext4 and tmpfs, or the files are on two volumes.
    Unsupported,
    NoSpace,
    NotFound,
    AlreadyExists,
    Failed,
};

/// `FICLONE` of `<linux/fs.h>`, `_IOW(0x94, 9, int)`: the file it is called on comes to share
/// every block of the file whose descriptor it is given.
const ficlone: u32 = linux.IOCTL.IOW(0x94, 9, c_int);

comptime {
    switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => std.debug.assert(ficlone == 0x40049409),
        else => {},
    }
}

/// A block-sharing clone of `from` at `to`, which must not exist, both named under `dir`. A
/// link at the end of either name is refused, never followed.
fn shareAt(dir: c.fd_t, from: [*:0]const u8, to: [*:0]const u8) ShareError!void {
    if (is_darwin) return clonefileAt(dir, from, to);
    if (is_linux) return reflinkAt(dir, from, to);
    return error.Unsupported;
}

fn clonefileAt(dir: c.fd_t, from: [*:0]const u8, to: [*:0]const u8) ShareError!void {
    for (0..intr_max) |_| {
        // CLONE_NOFOLLOW.
        const rc = clonefileat(dir, from, dir, to, 1);
        if (rc == 0) return;
        switch (c.errno(rc)) {
            .INTR => continue,
            .NOSPC, .DQUOT => return error.NoSpace,
            .NOENT => return error.NotFound,
            .EXIST => return error.AlreadyExists,
            .OPNOTSUPP, .XDEV => return error.Unsupported,
            else => return error.Failed,
        }
    }
    return error.Failed;
}

/// `shareAt` on Linux: `to` is made, alone and empty, then given the blocks of `from`. When the
/// file system gives it none, the empty file is removed: no name is left for a fork not made.
fn reflinkAt(dir: c.fd_t, from: [*:0]const u8, to: [*:0]const u8) ShareError!void {
    const src = try openAgain(dir, from, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true });
    defer _ = c.close(src);
    const dst = try openAgain(dir, to, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true });
    defer _ = c.close(dst);
    errdefer _ = c.unlinkat(dir, to, 0);
    for (0..intr_max) |_| {
        switch (linux.errno(linux.ioctl(dst, ficlone, @intCast(src)))) {
            .SUCCESS => return,
            .INTR => continue,
            .NOSPC, .DQUOT => return error.NoSpace,
            // The file system has no reflink, or the two files are on two of them.
            .OPNOTSUPP, .XDEV, .NOSYS, .NOTTY, .INVAL => return error.Unsupported,
            else => return error.Failed,
        }
    }
    return error.Failed;
}

/// Opens `name` under `dir` for a clone or its probe, again while a signal cuts it short, a
/// bounded number of times as the clone itself is tried.
fn openAgain(dir: c.fd_t, name: [*:0]const u8, flags: c.O) ShareError!c.fd_t {
    for (0..intr_max) |_| {
        const fd = c.openat(dir, name, flags, @as(c.mode_t, 0o600));
        if (fd >= 0) return fd;
        switch (c.errno(fd)) {
            .INTR => continue,
            .NOSPC, .DQUOT => return error.NoSpace,
            .NOENT => return error.NotFound,
            .EXIST => return error.AlreadyExists,
            else => return error.Failed,
        }
    }
    return error.Failed;
}

/// A block-sharing clone of the file at `from` at the path `to`, which must not exist: what the
/// driver sets a computer's disk up with. `Unsupported` when the two are on two volumes, or on
/// one that shares no blocks.
pub fn sharePath(from: [*:0]const u8, to: [*:0]const u8) ShareError!void {
    return shareAt(c.AT.FDCWD, from, to);
}

pub const ProbeError = error{
    /// The folder's file system shares no blocks between files.
    Unsupported,
    /// The probe could not run: the folder is not there, or cannot be written.
    Failed,
    /// The probe could not run: the volume has no room for its one block.
    NoSpace,
};

const probe_names = [2][*:0]const u8{ ".ravine-reflink-probe.src", ".ravine-reflink-probe.dst" };

/// Whether the folder at `dir_path` shares blocks between a file and its clone, asked of the
/// file system itself: a file of one block is made there and cloned the way a fork is, and both
/// are removed. The two names are fixed, so what a probe cut short left is removed by the next.
pub fn probeReflink(dir_path: []const u8) ProbeError!void {
    if (dir_path.len == 0 or dir_path.len >= path_max) return error.Failed;
    var z: [path_max:0]u8 = @splat(0);
    @memcpy(z[0..dir_path.len], dir_path);
    const dir = c.open(&z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true }, @as(c.mode_t, 0));
    if (dir < 0) return error.Failed;
    defer _ = c.close(dir);
    for (probe_names) |name| _ = c.unlinkat(dir, name, 0);
    defer for (probe_names) |name| {
        _ = c.unlinkat(dir, name, 0);
    };
    {
        const src = openAgain(dir, probe_names[0], .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }) catch |err| return notProbed(err);
        defer _ = c.close(src);
        // One whole block: a file system that keeps a few bytes inside the inode has no block
        // of them to share.
        const block: [4096]u8 = @splat(0x5A);
        pwriteFd(src, &block, 0) catch |err| return notProbed(err);
    }
    shareAt(dir, probe_names[0], probe_names[1]) catch |err| switch (err) {
        error.Unsupported => return error.Unsupported,
        error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => |e| return notProbed(e),
    };
}

/// What a probe that could not make its file says of the folder.
fn notProbed(err: (Error || ShareError)) ProbeError {
    return switch (err) {
        error.NoSpace => error.NoSpace,
        error.NotFound, error.AlreadyExists, error.Failed, error.Crashed, error.Unsupported => error.Failed,
    };
}

pub const PosixStorageIo = struct {
    dir: [path_max:0]u8 = @splat(0),
    dir_len: usize = 0,
    dir_fd: c.fd_t,

    /// Opens the folder at `path`, which must exist.
    pub fn init(path: []const u8) Error!PosixStorageIo {
        if (path.len == 0 or path.len >= path_max - name_max - 2) return error.Failed;
        var self: PosixStorageIo = .{ .dir_fd = -1 };
        @memcpy(self.dir[0..path.len], path);
        self.dir_len = path.len;
        const flags: c.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true };
        const fd = c.open(&self.dir, flags, @as(c.mode_t, 0));
        if (fd < 0) return errorOfErrno(c.errno(fd));
        self.dir_fd = fd;
        return self;
    }

    pub fn deinit(self: *PosixStorageIo) void {
        _ = c.close(self.dir_fd);
    }

    pub fn storage(self: *PosixStorageIo) StorageIo {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: StorageIo.VTable = .{
        .create = create,
        .open = open,
        .close = close,
        .pwrite = pwrite,
        .pread = pread,
        .size = size,
        .fullsync = fullsync,
        .reserve = reserve,
        .punch = punch,
        .sync_dir = syncDir,
        .rename = rename,
        .unlink = unlink,
        .clone = clone,
        .exists = exists,
        .list = list,
        .next_data = nextData,
        .free = free,
    };

    fn of(p: *anyopaque) *PosixStorageIo {
        return @ptrCast(@alignCast(p));
    }

    /// The name, ended by a zero byte, refused when it could leave the folder.
    fn nameZ(buf: *[name_max + 1]u8, name: []const u8) Error![*:0]const u8 {
        if (name.len == 0 or name.len > name_max) return error.Failed;
        if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.indexOfScalar(u8, name, 0) != null) return error.Failed;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.Failed;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        return buf[0..name.len :0];
    }

    fn fdOf(h: Handle) c.fd_t {
        return @intCast(h.id);
    }

    fn create(p: *anyopaque, name: []const u8, exclusive: bool) Error!Handle {
        const self = of(p);
        var buf: [name_max + 1]u8 = undefined;
        const z = try nameZ(&buf, name);
        return openFile(self.dir_fd, z, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = exclusive, .CLOEXEC = true, .NOFOLLOW = true });
    }

    fn open(p: *anyopaque, name: []const u8) Error!Handle {
        const self = of(p);
        var buf: [name_max + 1]u8 = undefined;
        const z = try nameZ(&buf, name);
        return openFile(self.dir_fd, z, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOFOLLOW = true });
    }

    /// Opens a file of the folder, again for as long as signals cut it short.
    fn openFile(dir: c.fd_t, name: [*:0]const u8, flags: c.O) Error!Handle {
        while (true) {
            const fd = c.openat(dir, name, flags, @as(c.mode_t, 0o600));
            if (fd >= 0) return .{ .id = @intCast(fd) };
            switch (c.errno(fd)) {
                .INTR => continue,
                else => |e| return errorOfErrno(e),
            }
        }
    }

    fn close(_: *anyopaque, h: Handle) void {
        _ = c.close(fdOf(h));
    }

    fn pwrite(_: *anyopaque, h: Handle, bytes: []const u8, off: u64) Error!void {
        return pwriteFd(fdOf(h), bytes, off);
    }

    fn pread(_: *anyopaque, h: Handle, buf: []u8, off: u64) Error!usize {
        return preadFd(fdOf(h), buf, off);
    }

    fn size(_: *anyopaque, h: Handle) Error!u64 {
        return fileSizeFd(fdOf(h));
    }

    fn fullsync(_: *anyopaque, h: Handle) Error!void {
        return flushFd(fdOf(h));
    }

    /// `struct statvfs` of a 64-bit macOS, whose counts are 32 bits, and of a 64-bit Linux.
    const Statvfs = extern struct {
        const Count = if (is_darwin) c_uint else c_ulong;
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: Count,
        bfree: Count,
        bavail: Count,
        /// What is not read, and all a Linux library may write after it.
        rest: [32]c_ulong,
    };
    extern "c" fn fstatvfs(fd: c.fd_t, out: *Statvfs) c_int;

    fn free(p: *anyopaque) ?u64 {
        if (!is_darwin and !is_linux) return null;
        var st: Statvfs = undefined;
        if (fstatvfs(of(p).dir_fd, &st) != 0) return null;
        return std.math.mul(u64, st.bavail, st.frsize) catch |err| switch (err) {
            error.Overflow => std.math.maxInt(u64),
        };
    }

    fn nextData(p: *anyopaque, h: Handle, off: u64) Error!?u64 {
        const end = try size(p, h);
        if (off >= end) return null;
        if (!is_darwin and !is_linux) return off;
        const at = std.math.cast(c.off_t, off) orelse return error.Failed;
        const rc = c.lseek(fdOf(h), at, seek_data);
        if (rc >= 0) {
            const found: u64 = @intCast(rc);
            return if (found >= end) null else @max(found, off);
        }
        return switch (c.errno(rc)) {
            .NXIO => null,
            .INVAL, .OPNOTSUPP, .NOSYS, .SPIPE => off,
            else => |e| errorOfErrno(e),
        };
    }

    const Fstore = extern struct { flags: u32, posmode: c_int, offset: c.off_t, length: c.off_t, bytesalloc: c.off_t };
    const Punchhole = extern struct { flags: u32, reserved: u32, offset: c.off_t, length: c.off_t };
    const linux_keep_size = 0x01;
    const linux_punch_hole = 0x02;

    fn reserve(_: *anyopaque, h: Handle, len: u64) Error!void {
        const n = std.math.cast(c.off_t, len) orelse return error.Failed;
        if (is_darwin) {
            // F_ALLOCATEALL from the end of the file (F_PEOFPOSMODE).
            var st: Fstore = .{ .flags = 4, .posmode = 3, .offset = 0, .length = n, .bytesalloc = 0 };
            return again(c.fcntl, .{ fdOf(h), c.F.PREALLOCATE, &st });
        }
        const end = std.math.cast(c.off_t, try fileSizeFd(fdOf(h))) orelse return error.Failed;
        return again(fallocate, .{ fdOf(h), linux_keep_size, end, n });
    }

    fn punch(_: *anyopaque, h: Handle, off: u64, len: u64) Error!void {
        if (off % 4096 != 0 or len % 4096 != 0) return error.Failed;
        if (len == 0) return;
        const at = std.math.cast(c.off_t, off) orelse return error.Failed;
        const n = std.math.cast(c.off_t, len) orelse return error.Failed;
        if (is_darwin) {
            var ph: Punchhole = .{ .flags = 0, .reserved = 0, .offset = at, .length = n };
            return again(c.fcntl, .{ fdOf(h), c.F.PUNCHHOLE, &ph });
        }
        return again(fallocate, .{ fdOf(h), linux_keep_size | linux_punch_hole, at, n });
    }

    /// Calls `f` with `args`, again while a signal cuts it short.
    fn again(comptime f: anytype, args: anytype) Error!void {
        for (0..intr_max) |_| {
            const rc = @call(.auto, f, args);
            if (rc >= 0) return;
            switch (c.errno(rc)) {
                .INTR => continue,
                else => |e| return errorOfErrno(e),
            }
        }
        return error.Failed;
    }

    extern "c" fn fdopendir(fd: c.fd_t) ?*c.DIR;
    extern "c" fn rewinddir(d: *c.DIR) void;
    extern "c" fn fallocate(fd: c.fd_t, mode: c_int, offset: c.off_t, len: c.off_t) c_int;

    fn syncDir(p: *anyopaque) Error!void {
        return flushFd(of(p).dir_fd);
    }

    fn rename(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const self = of(p);
        var a: [name_max + 1]u8 = undefined;
        var b: [name_max + 1]u8 = undefined;
        return again(c.renameat, .{ self.dir_fd, try nameZ(&a, from), self.dir_fd, try nameZ(&b, to) });
    }

    fn unlink(p: *anyopaque, name: []const u8) Error!void {
        const self = of(p);
        var a: [name_max + 1]u8 = undefined;
        return again(c.unlinkat, .{ self.dir_fd, try nameZ(&a, name), @as(u32, 0) });
    }

    fn clone(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const self = of(p);
        var a: [name_max + 1]u8 = undefined;
        var b: [name_max + 1]u8 = undefined;
        shareAt(self.dir_fd, try nameZ(&a, from), try nameZ(&b, to)) catch |err| switch (err) {
            error.NoSpace => return error.NoSpace,
            error.NotFound => return error.NotFound,
            error.AlreadyExists => return error.AlreadyExists,
            error.Failed => return error.Failed,
            // The engine does not start on a folder that shares no blocks, so this is a folder
            // that stopped sharing them, and the fork fails. A test copies: it runs wherever
            // its machine keeps temporary files.
            error.Unsupported => return if (builtin.is_test) copyWhole(p, from, to) else error.Failed,
        };
    }

    /// A copy of every byte of `from` at `to`, which must not exist: for the tests alone.
    fn copyWhole(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const src = try open(p, from);
        defer close(p, src);
        const dst = try create(p, to, true);
        defer close(p, dst);
        var buf: [65536]u8 = undefined;
        var off: u64 = 0;
        const total = try size(p, src);
        while (off < total) {
            const got = try pread(p, src, &buf, off);
            if (got == 0) return error.Failed;
            try pwrite(p, dst, buf[0..got], off);
            off += got;
        }
    }

    fn exists(p: *anyopaque, name: []const u8) Error!bool {
        const self = of(p);
        var a: [name_max + 1]u8 = undefined;
        // A link is the name itself, never what it points at.
        const rc = c.faccessat(self.dir_fd, try nameZ(&a, name), c.F_OK, c.AT.SYMLINK_NOFOLLOW);
        if (rc == 0) return true;
        return switch (c.errno(rc)) {
            .NOENT => false,
            else => |e| errorOfErrno(e),
        };
    }

    fn list(p: *anyopaque, out: *Names) Error!void {
        const self = of(p);
        // The folder opened at the start, never its path again: a path can be made to lead
        // elsewhere since.
        const fd = c.dup(self.dir_fd);
        if (fd < 0) return error.Failed;
        const d = fdopendir(fd) orelse {
            _ = c.close(fd);
            return error.Failed;
        };
        defer _ = c.closedir(d);
        return namesOf(d, out);
    }

    /// Adds to `out` the names in the open folder `d`, read from its start. A reading that fails part
    /// way is an error, never a folder with fewer files: a start folds away every delta that its first
    /// listing does not name.
    fn namesOf(d: *c.DIR, out: *Names) Error!void {
        rewinddir(d);
        // One entry per name of the folder, and at most the names a listing holds and two more.
        for (0..names_max + 3) |_| {
            // `readdir` returns null both at the end and on a failure; only errno tells them apart.
            c._errno().* = 0;
            const e = c.readdir(d) orelse {
                if (c._errno().* != 0) return error.Failed;
                return;
            };
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            // None the store gives is as long: it is another program's, and says nothing here.
            if (name.len > name_max) continue;
            try out.add(name);
        }
        return error.Failed;
    }
};

// ---------------------------------------------------------------------------------------------
// The simulated machine.

/// How a crash stops the simulated machine, as `io.sim_sys.Crash` does for the engine.
pub const Crash = enum {
    /// Everything not flushed is lost.
    lose_all,
    /// A first part of the changes not flushed is kept, in order; the last kept write may be cut.
    keep_first,
    /// Every length and entry change is kept but no byte of a write: a file grown reads zeros.
    zero_fill,
    /// Each change not flushed is lost or kept on its own; flushes are the only order.
    out_of_order,
};

pub const Op = enum { create, open, write, read, size, fullsync, reserve, punch, sync_dir, rename, unlink, clone, exists, list };

/// What a fault does to the call it strikes.
pub const Effect = enum {
    /// The call fails with `NoSpace` and changes nothing.
    no_space,
    /// The machine stops before the call, as the crash says.
    crash,
    /// A write puts a first part of its bytes in the page cache, then fails with `NoSpace`. Any
    /// other call fails as `no_space`.
    short_write,
    /// A flush fails with `NoSpace` and drops the file's dirty pages: reads still see them, and
    /// no later flush puts them on the drive. Any other call fails as `no_space`.
    fail_dropping,
};

/// What a call that a fault struck does, beyond failing.
const Special = enum { none, short_write, fail_dropping };

pub const Fault = struct {
    /// The call it strikes, counted from 1 among the calls of `op`, or among every call.
    at: u64,
    op: ?Op = null,
    effect: Effect,
    crash: Crash = .lose_all,
};

pub const SimStorageIo = struct {
    gpa: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    files: std.ArrayList(File) = .empty,
    /// The folder as reads see it, and as it is on the drive.
    entries: std.ArrayList(Entry) = .empty,
    durable: std.ArrayList(Entry) = .empty,
    /// The changes not flushed, in the order they were made.
    pending: std.ArrayList(Change) = .empty,
    handles: std.ArrayList(?u32) = .empty,
    calls: u64 = 0,
    op_calls: [std.enums.values(Op).len]u64 = @splat(0),
    fault: ?Fault = null,
    /// A second fault, for histories struck twice: a full volume, then a power cut.
    fault2: ?Fault = null,
    crashed: bool = false,
    /// Whether a fault struck.
    struck: bool = false,
    /// Calls not counted and never struck: a check reading the machine.
    quiet: bool = false,
    /// Bytes the drive cannot read: a read that asks for any of them fails, each time.
    unreadable: ?struct { name: []const u8, off: u64, len: u64 } = null,
    /// What the volume says it has left; null when it does not say.
    free: ?u64 = std.math.maxInt(u64),

    /// The largest file the machine holds.
    pub const file_max = 64 << 20;

    const File = struct { cur: std.ArrayList(u8) = .empty, dur: std.ArrayList(u8) = .empty };
    const Entry = struct { name: Name, file: u32 };
    const Change = union(enum) {
        /// Bytes written at an offset; the length may grow the file.
        write: struct { file: u32, off: u64, bytes: []u8 },
        /// A name set to a file, or removed when `file` is null; a rename also removes `unset`,
        /// in the same change, as a rename is one change on the drive.
        entry: struct { name: Name, file: ?u32, unset: ?Name = null },
    };

    pub fn init(gpa: std.mem.Allocator, seed: u64) SimStorageIo {
        return .{ .gpa = gpa, .prng = .init(seed) };
    }

    pub fn deinit(self: *SimStorageIo) void {
        for (self.files.items) |*f| {
            f.cur.deinit(self.gpa);
            f.dur.deinit(self.gpa);
        }
        self.files.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.durable.deinit(self.gpa);
        for (self.pending.items) |ch| self.freeChange(ch);
        self.pending.deinit(self.gpa);
        self.handles.deinit(self.gpa);
    }

    pub fn storage(self: *SimStorageIo) StorageIo {
        return .{ .ptr = self, .vtable = &sim_vtable };
    }

    const sim_vtable: StorageIo.VTable = .{
        .create = simCreate,
        .open = simOpen,
        .close = simClose,
        .pwrite = simPwrite,
        .pread = simPread,
        .size = simSize,
        .fullsync = simFullsync,
        .reserve = simReserve,
        .punch = simPunch,
        .sync_dir = simSyncDir,
        .rename = simRename,
        .unlink = simUnlink,
        .clone = simClone,
        .exists = simExists,
        .list = simList,
        .next_data = simNextData,
        .free = simFree,
    };

    fn ofPtr(p: *anyopaque) *SimStorageIo {
        return @ptrCast(@alignCast(p));
    }

    fn simFree(p: *anyopaque) ?u64 {
        return ofPtr(p).free;
    }

    fn freeChange(self: *SimStorageIo, ch: Change) void {
        switch (ch) {
            .write => |w| self.gpa.free(w.bytes),
            .entry => {},
        }
    }

    fn oom() Error {
        return error.Failed;
    }

    /// Counts the call and strikes it when the fault says so.
    fn enter(self: *SimStorageIo, op: Op) Error!Special {
        if (self.crashed) return error.Crashed;
        if (self.quiet) return .none;
        self.calls += 1;
        self.op_calls[@backingInt(op)] += 1;
        const have: usize = @backingInt(op);
        for ([_]?Fault{ self.fault, self.fault2 }) |maybe| {
            const f = maybe orelse continue;
            const n = if (f.op) |o| blk: {
                const want: usize = @backingInt(o);
                if (want != have) continue;
                break :blk self.op_calls[have];
            } else self.calls;
            if (n != f.at) continue;
            self.struck = true;
            switch (f.effect) {
                .no_space => return error.NoSpace,
                .crash => {
                    self.crashAs(f.crash);
                    return error.Crashed;
                },
                .short_write => return switch (op) {
                    .write => .short_write,
                    else => error.NoSpace,
                },
                .fail_dropping => return switch (op) {
                    .fullsync => .fail_dropping,
                    else => error.NoSpace,
                },
            }
        }
        return .none;
    }

    // --- The folder.

    fn find(list_: []const Entry, name: []const u8) ?usize {
        for (list_, 0..) |e, i| {
            if (std.mem.eql(u8, e.name.slice(), name)) return i;
        }
        return null;
    }

    fn setIn(self: *SimStorageIo, list_: *std.ArrayList(Entry), name: Name, file: ?u32) Error!void {
        const at = find(list_.items, name.slice());
        if (file) |f| {
            if (at) |i| {
                list_.items[i].file = f;
            } else {
                list_.append(self.gpa, .{ .name = name, .file = f }) catch return oom();
            }
        } else if (at) |i| {
            _ = list_.swapRemove(i);
        }
    }

    fn setEntry(self: *SimStorageIo, name: Name, file: ?u32) Error!void {
        try self.setIn(&self.entries, name, file);
        self.pending.append(self.gpa, .{ .entry = .{ .name = name, .file = file } }) catch return oom();
    }

    fn applyEntry(self: *SimStorageIo, list_: *std.ArrayList(Entry), e: anytype) Error!void {
        try self.setIn(list_, e.name, e.file);
        if (e.unset) |u| try self.setIn(list_, u, null);
    }

    fn newFile(self: *SimStorageIo) Error!u32 {
        self.files.append(self.gpa, .{}) catch return oom();
        return @intCast(self.files.items.len - 1);
    }

    fn handleFor(self: *SimStorageIo, file: u32) Error!Handle {
        self.handles.append(self.gpa, file) catch return oom();
        return .{ .id = @intCast(self.handles.items.len - 1) };
    }

    fn fileOf(self: *SimStorageIo, h: Handle) Error!u32 {
        if (h.id >= self.handles.items.len) return error.Failed;
        return self.handles.items[h.id] orelse error.Failed;
    }

    fn simCreate(p: *anyopaque, name: []const u8, exclusive: bool) Error!Handle {
        const self = ofPtr(p);
        _ = try self.enter(.create);
        const n = try Name.of(name);
        if (find(self.entries.items, name)) |i| {
            if (exclusive) return error.AlreadyExists;
            return self.handleFor(self.entries.items[i].file);
        }
        const f = try self.newFile();
        try self.setEntry(n, f);
        return self.handleFor(f);
    }

    fn simOpen(p: *anyopaque, name: []const u8) Error!Handle {
        const self = ofPtr(p);
        _ = try self.enter(.open);
        const i = find(self.entries.items, name) orelse return error.NotFound;
        return self.handleFor(self.entries.items[i].file);
    }

    fn simClose(p: *anyopaque, h: Handle) void {
        const self = ofPtr(p);
        if (h.id < self.handles.items.len) self.handles.items[h.id] = null;
    }

    fn writeInto(self: *SimStorageIo, buf: *std.ArrayList(u8), bytes: []const u8, off: u64) Error!void {
        const end = off + bytes.len;
        if (end > file_max) return error.Failed;
        const e: usize = @intCast(end);
        if (buf.items.len < e) {
            const old = buf.items.len;
            buf.resize(self.gpa, e) catch return oom();
            @memset(buf.items[old..e], 0);
        }
        @memcpy(buf.items[@intCast(off)..e], bytes);
    }

    fn simPwrite(p: *anyopaque, h: Handle, bytes: []const u8, off: u64) Error!void {
        const self = ofPtr(p);
        const special = try self.enter(.write);
        const f = try self.fileOf(h);
        const n = switch (special) {
            .short_write => self.prng.random().uintLessThan(usize, bytes.len + 1),
            .none, .fail_dropping => bytes.len,
        };
        try self.writeInto(&self.files.items[f].cur, bytes[0..n], off);
        const copy = self.gpa.dupe(u8, bytes[0..n]) catch return oom();
        self.pending.append(self.gpa, .{ .write = .{ .file = f, .off = off, .bytes = copy } }) catch {
            self.gpa.free(copy);
            return oom();
        };
        switch (special) {
            .short_write => return error.NoSpace,
            .none, .fail_dropping => {},
        }
    }

    fn simPread(p: *anyopaque, h: Handle, buf: []u8, off: u64) Error!usize {
        const self = ofPtr(p);
        _ = try self.enter(.read);
        const f = try self.fileOf(h);
        if (self.unreadable) |bad| {
            if (find(self.entries.items, bad.name)) |i| {
                if (self.entries.items[i].file == f and off < bad.off + bad.len and bad.off < off + buf.len) return error.Failed;
            }
        }
        const data = self.files.items[f].cur.items;
        if (off >= data.len) return 0;
        const n = @min(buf.len, data.len - @as(usize, @intCast(off)));
        @memcpy(buf[0..n], data[@intCast(off)..][0..n]);
        return n;
    }

    fn simSize(p: *anyopaque, h: Handle) Error!u64 {
        const self = ofPtr(p);
        _ = try self.enter(.size);
        return self.files.items[try self.fileOf(h)].cur.items.len;
    }

    fn simFullsync(p: *anyopaque, h: Handle) Error!void {
        const self = ofPtr(p);
        const special = try self.enter(.fullsync);
        const f = try self.fileOf(h);
        const dropping = switch (special) {
            .fail_dropping => true,
            .none, .short_write => false,
        };
        var i: usize = 0;
        while (i < self.pending.items.len) {
            switch (self.pending.items[i]) {
                .write => |w| if (w.file == f) {
                    if (!dropping) try self.writeInto(&self.files.items[f].dur, w.bytes, w.off);
                    self.gpa.free(w.bytes);
                    _ = self.pending.orderedRemove(i);
                    continue;
                },
                .entry => {},
            }
            i += 1;
        }
        if (dropping) return error.NoSpace;
    }

    fn simReserve(p: *anyopaque, h: Handle, len: u64) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.reserve);
        _ = try self.fileOf(h);
        if (len > file_max) return error.NoSpace;
    }

    fn simPunch(p: *anyopaque, h: Handle, off: u64, len: u64) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.punch);
        if (off % 4096 != 0 or len % 4096 != 0) return error.Failed;
        const f = try self.fileOf(h);
        const have: u64 = self.files.items[f].cur.items.len;
        if (off >= have or len == 0) return;
        const n: usize = @intCast(@min(len, have - off));
        const zeros = self.gpa.alloc(u8, n) catch return oom();
        @memset(zeros, 0);
        @memset(self.files.items[f].cur.items[@intCast(off)..][0..n], 0);
        self.pending.append(self.gpa, .{ .write = .{ .file = f, .off = off, .bytes = zeros } }) catch {
            self.gpa.free(zeros);
            return oom();
        };
    }

    fn simSyncDir(p: *anyopaque) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.sync_dir);
        var i: usize = 0;
        while (i < self.pending.items.len) {
            switch (self.pending.items[i]) {
                .entry => |e| {
                    try self.applyEntry(&self.durable, e);
                    _ = self.pending.orderedRemove(i);
                    continue;
                },
                .write => {},
            }
            i += 1;
        }
    }

    fn simRename(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.rename);
        const i = find(self.entries.items, from) orelse return error.NotFound;
        const f = self.entries.items[i].file;
        const to_name = try Name.of(to);
        const from_name = try Name.of(from);
        try self.setIn(&self.entries, to_name, f);
        try self.setIn(&self.entries, from_name, null);
        self.pending.append(self.gpa, .{ .entry = .{ .name = to_name, .file = f, .unset = from_name } }) catch return oom();
    }

    fn simUnlink(p: *anyopaque, name: []const u8) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.unlink);
        if (find(self.entries.items, name) == null) return error.NotFound;
        try self.setEntry(try Name.of(name), null);
    }

    fn simClone(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.clone);
        const i = find(self.entries.items, from) orelse return error.NotFound;
        if (find(self.entries.items, to) != null) return error.AlreadyExists;
        const src = self.entries.items[i].file;
        const f = try self.newFile();
        const s = &self.files.items[src];
        const dst = &self.files.items[f];
        dst.cur.appendSlice(self.gpa, s.cur.items) catch return oom();
        // On the drive, a clone not flushed holds no more than its source's drive bytes.
        dst.dur.appendSlice(self.gpa, s.dur.items) catch return oom();
        const copy = self.gpa.dupe(u8, s.cur.items) catch return oom();
        self.pending.append(self.gpa, .{ .write = .{ .file = f, .off = 0, .bytes = copy } }) catch {
            self.gpa.free(copy);
            return oom();
        };
        try self.setEntry(try Name.of(to), f);
    }

    fn simExists(p: *anyopaque, name: []const u8) Error!bool {
        const self = ofPtr(p);
        _ = try self.enter(.exists);
        return find(self.entries.items, name) != null;
    }

    fn simList(p: *anyopaque, out: *Names) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.list);
        for (self.entries.items) |e| try out.add(e.name.slice());
    }

    fn simNextData(p: *anyopaque, h: Handle, off: u64) Error!?u64 {
        const self = ofPtr(p);
        if (self.crashed) return error.Crashed;
        const len: u64 = self.files.items[try self.fileOf(h)].cur.items.len;
        return if (off < len) off else null;
    }

    // --- Crashes and writeback.

    /// What a crash keeps of one change.
    const Keep = union(enum) { lost, whole, cut: usize, zeros };

    fn toDisk(self: *SimStorageIo, ch: Change, keep: Keep) void {
        switch (keep) {
            .lost => {},
            .whole => switch (ch) {
                .write => |w| self.applyDurable(ch, w.bytes.len),
                .entry => self.applyDurable(ch, 0),
            },
            .cut => |n| self.applyDurable(ch, n),
            .zeros => switch (ch) {
                .write => |w| {
                    const d = &self.files.items[w.file].dur;
                    const end: usize = @intCast(w.off + w.bytes.len);
                    if (d.items.len < end) {
                        const old = d.items.len;
                        d.resize(self.gpa, end) catch return;
                        @memset(d.items[old..end], 0);
                    }
                },
                .entry => self.applyDurable(ch, 0),
            },
        }
    }

    fn applyDurable(self: *SimStorageIo, ch: Change, n: usize) void {
        switch (ch) {
            .write => |w| self.writeInto(&self.files.items[w.file].dur, w.bytes[0..n], w.off) catch return,
            .entry => |e| self.applyEntry(&self.durable, e) catch return,
        }
    }

    fn keepWhole(ch: Change) Keep {
        return switch (ch) {
            .write => .whole,
            .entry => .{ .cut = 0 },
        };
    }

    /// The machine stops as `how` says: reads then see the drive, every handle is dead.
    pub fn crashAs(self: *SimStorageIo, how: Crash) void {
        const r = self.prng.random();
        const items = self.pending.items;
        switch (how) {
            .lose_all => {},
            .keep_first => {
                const k = r.uintAtMost(usize, items.len);
                for (items[0..k]) |ch| self.toDisk(ch, keepWhole(ch));
                if (k < items.len) switch (items[k]) {
                    .write => |w| self.toDisk(items[k], .{ .cut = r.uintAtMost(usize, w.bytes.len) }),
                    .entry => {},
                };
            },
            .zero_fill => for (items) |ch| self.toDisk(ch, .zeros),
            .out_of_order => for (items) |ch| {
                const keep: Keep = switch (ch) {
                    .write => |w| switch (r.uintLessThan(u8, 4)) {
                        0 => .lost,
                        1 => .whole,
                        2 => .{ .cut = r.uintAtMost(usize, w.bytes.len) },
                        else => .zeros,
                    },
                    .entry => if (r.boolean()) Keep{ .cut = 0 } else .lost,
                };
                self.toDisk(ch, keep);
            },
        }
        for (self.pending.items) |ch| self.freeChange(ch);
        self.pending.clearRetainingCapacity();
        for (self.files.items) |*f| {
            f.cur.clearRetainingCapacity();
            f.cur.appendSlice(self.gpa, f.dur.items) catch |err| switch (err) {
                error.OutOfMemory => return,
            };
        }
        self.entries.clearRetainingCapacity();
        for (self.handles.items) |*h| h.* = null;
        self.crashed = true;
        self.entries.appendSlice(self.gpa, self.durable.items) catch |err| switch (err) {
            error.OutOfMemory => return,
        };
    }

    /// The machine starts again; the fault is spent.
    pub fn restart(self: *SimStorageIo) void {
        self.crashed = false;
        self.fault = null;
        self.fault2 = null;
    }

    /// The page cache writes one change of a file out on its own (`WbLive` for `disk.raw`,
    /// `WbEnt` for a delta's data or index): a pending write to `name`, if any, picked by the
    /// seed. The pages it writes hold its bytes, newer than those of any older pending write
    /// they overlap: those older writes take its bytes where they overlap, so no later flush or
    /// crash puts the older bytes back over what the drive now holds.
    pub fn writeback(self: *SimStorageIo, name: []const u8) void {
        const i = find(self.entries.items, name) orelse return;
        const f = self.entries.items[i].file;
        var seen: usize = 0;
        for (self.pending.items) |ch| switch (ch) {
            .write => |w| seen += @intFromBool(w.file == f),
            .entry => {},
        };
        if (seen == 0) return;
        var pick = self.prng.random().uintLessThan(usize, seen);
        for (self.pending.items, 0..) |ch, at| switch (ch) {
            .write => |w| if (w.file == f) {
                if (pick == 0) {
                    for (self.pending.items[0..at]) |older| switch (older) {
                        .write => |o| if (o.file == f) overlay(o.bytes, o.off, w.bytes, w.off),
                        .entry => {},
                    };
                    self.applyDurable(ch, w.bytes.len);
                    self.gpa.free(w.bytes);
                    _ = self.pending.orderedRemove(at);
                    return;
                }
                pick -= 1;
            },
            .entry => {},
        };
    }

    /// Copies into `dst`, a write at `dst_off`, the bytes of `src`, a write at `src_off`, where
    /// the two overlap.
    fn overlay(dst: []u8, dst_off: u64, src: []const u8, src_off: u64) void {
        const start = @max(dst_off, src_off);
        const end = @min(dst_off + dst.len, src_off + src.len);
        if (start >= end) return;
        const n: usize = @intCast(end - start);
        @memcpy(dst[@intCast(start - dst_off)..][0..n], src[@intCast(start - src_off)..][0..n]);
    }

    /// A file at `name` with `bytes`, already on the drive, as a disk made long ago. Not counted.
    pub fn writeDurable(self: *SimStorageIo, name: []const u8, bytes: []const u8) Error!void {
        const n = try Name.of(name);
        const f = try self.newFile();
        self.files.items[f].cur.appendSlice(self.gpa, bytes) catch return oom();
        self.files.items[f].dur.appendSlice(self.gpa, bytes) catch return oom();
        try self.setIn(&self.entries, n, f);
        try self.setIn(&self.durable, n, f);
    }

    /// The bytes of `name` as a read sees them, or null. Not counted.
    pub fn contents(self: *const SimStorageIo, name: []const u8) ?[]const u8 {
        const i = find(self.entries.items, name) orelse return null;
        return self.files.items[self.entries.items[i].file].cur.items;
    }

    pub fn pendingCount(self: *const SimStorageIo) usize {
        return self.pending.items.len;
    }
};

test "the simulated machine keeps only what was flushed after a crash" {
    const gpa = std.testing.allocator;
    var sim = SimStorageIo.init(gpa, 7);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("a", true);
    try std.testing.expectError(error.AlreadyExists, s.create("a", true));
    try s.pwrite(h, "hello", 0);
    try s.fullsync(h);
    try s.syncDir();
    try s.pwrite(h, "J", 0);
    sim.crashAs(.lose_all);
    try std.testing.expectError(error.Crashed, s.open("a"));
    sim.restart();
    try std.testing.expectEqualStrings("hello", sim.contents("a").?);
    // A file never named durably is gone.
    const b = try s.create("b", true);
    try s.pwrite(b, "x", 0);
    try s.fullsync(b);
    sim.crashAs(.lose_all);
    sim.restart();
    try std.testing.expect(sim.contents("b") == null);
}

test "a fault strikes the call it names" {
    const gpa = std.testing.allocator;
    var sim = SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const s = sim.storage();
    sim.fault = .{ .at = 2, .op = .write, .effect = .no_space };
    const h = try s.create("a", true);
    try s.pwrite(h, "1", 0);
    try std.testing.expectError(error.NoSpace, s.pwrite(h, "2", 1));
    try s.pwrite(h, "3", 1);
    try std.testing.expectEqualStrings("13", sim.contents("a").?);
}

test "every crash mode keeps the drive's bytes" {
    const gpa = std.testing.allocator;
    for (std.enums.values(Crash)) |how| {
        var sim = SimStorageIo.init(gpa, 3);
        defer sim.deinit();
        const s = sim.storage();
        const h = try s.create("a", true);
        try s.pwrite(h, "base", 0);
        try s.fullsync(h);
        try s.syncDir();
        try s.pwrite(h, "XXXXXXXX", 0);
        sim.crashAs(how);
        sim.restart();
        const got = sim.contents("a").?;
        try std.testing.expect(got.len >= 4);
    }
}

test "a write the page cache put on the drive is never written over by an older one" {
    const gpa = std.testing.allocator;
    // Two writes overlap in one file and the page cache writes one of them out. Whichever it
    // picks, a later flush leaves the drive as reads see the file, and a crash never puts the
    // older write's bytes over the newer one's once the newer is on the drive.
    var newer_first: usize = 0;
    for (1..33) |seed| {
        for ([_]?Crash{ null, .lose_all, .keep_first, .zero_fill, .out_of_order }) |how| {
            var sim = SimStorageIo.init(gpa, seed);
            defer sim.deinit();
            const s = sim.storage();
            const h = try s.create("a", true);
            try s.syncDir();
            try s.pwrite(h, "AAAAAAAA", 0);
            try s.pwrite(h, "BBBB", 2);
            sim.writeback("a");
            // The older write still pending means the page cache wrote the newer one out.
            const newer_out = sim.pending.items[0].write.off == 0;
            newer_first += @intFromBool(newer_out);
            if (how) |crash| {
                sim.crashAs(crash);
                sim.restart();
                const got = sim.contents("a").?;
                if (newer_out) try std.testing.expectEqualStrings("BBBB", got[2..6]);
            } else {
                try s.fullsync(h);
                sim.crashAs(.lose_all);
                sim.restart();
                try std.testing.expectEqualStrings("AABBBBAA", sim.contents("a").?);
            }
        }
    }
    // Both orders were tried.
    try std.testing.expect(newer_first != 0 and newer_first != 32 * 5);
}

test "the Mac's calls in a folder" {
    var path_buf: [path_max]u8 = undefined;
    const base = std.mem.sliceTo(c.getenv("TMPDIR") orelse "/tmp", 0);
    const path = try std.fmt.bufPrint(&path_buf, "{s}/ravine-storage-io-{d}", .{ std.mem.trimEnd(u8, base, "/"), c.getpid() });
    var z: [path_max:0]u8 = @splat(0);
    @memcpy(z[0..path.len], path);
    _ = c.mkdir(&z, 0o700);
    var posix = try PosixStorageIo.init(path);
    defer {
        var names: Names = .{};
        const s = posix.storage();
        s.list(&names) catch {};
        for (names.slice()) |n| s.unlink(n.slice()) catch {};
        posix.deinit();
        _ = c.rmdir(&z);
    }
    const s = posix.storage();
    // A volume holds more than 1 MiB and less than 1 EiB: the fields are read from where they are.
    try std.testing.expect((s.free() orelse 0) >> 20 != 0 and (s.free() orelse 0) >> 60 == 0);
    const h = try s.create("disk.raw", true);
    try std.testing.expectError(error.AlreadyExists, s.create("disk.raw", true));
    var block: [8192]u8 = @splat(0xAB);
    try s.pwrite(h, &block, 0);
    try s.fullsync(h);
    try s.punch(h, 0, 4096);
    var back: [8192]u8 = undefined;
    try s.preadExact(h, &back, 0);
    try std.testing.expect(back[0] == 0 and back[4096] == 0xAB);
    try s.reserve(h, 4096);
    s.close(h);
    try s.clone("disk.raw", "fork.raw");
    try s.rename("fork.raw", "fork2.raw");
    try s.syncDir();
    try std.testing.expect(try s.exists("fork2.raw"));
    try std.testing.expect(!try s.exists("fork.raw"));
    var names: Names = .{};
    try s.list(&names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try s.unlink("fork2.raw");
    try std.testing.expectError(error.NotFound, s.unlink("fork2.raw"));
}

/// A folder of this test's own under the machine's temporary files, removed with what it holds.
const ProbeDir = struct {
    path_buf: [path_max:0]u8 = @splat(0),
    len: usize = 0,

    fn make(tag: []const u8) !ProbeDir {
        var d: ProbeDir = .{};
        const base = std.mem.sliceTo(c.getenv("TMPDIR") orelse "/tmp", 0);
        const text = try std.fmt.bufPrint(&d.path_buf, "{s}/ravine-storage-{s}-{d}", .{ std.mem.trimEnd(u8, base, "/"), tag, c.getpid() });
        d.len = text.len;
        _ = c.mkdir(&d.path_buf, 0o700);
        return d;
    }

    fn path(d: *const ProbeDir) []const u8 {
        return d.path_buf[0..d.len];
    }

    /// What is left when a removal fails is a test's files among the machine's temporary ones:
    /// nothing reads them.
    fn remove(d: *ProbeDir) void {
        var posix = PosixStorageIo.init(d.path()) catch return;
        defer posix.deinit();
        var names: Names = .{};
        const s = posix.storage();
        s.list(&names) catch return;
        for (names.slice()) |n| s.unlink(n.slice()) catch continue;
        _ = c.rmdir(&d.path_buf);
    }
};

test "a folder is asked whether it shares blocks, and nothing of the question is left in it" {
    var dir = try ProbeDir.make("probe");
    defer dir.remove();
    var posix = try PosixStorageIo.init(dir.path());
    defer posix.deinit();
    const s = posix.storage();
    // What an earlier probe, cut short, left under its names is no obstacle.
    s.close(try s.create(std.mem.span(probe_names[0]), true));
    s.close(try s.create(std.mem.span(probe_names[1]), true));
    const shares = if (probeReflink(dir.path())) |_| true else |err| switch (err) {
        error.Unsupported => false,
        error.Failed, error.NoSpace => return err,
    };
    // A Mac keeps its temporary files on APFS, which shares blocks.
    if (is_darwin) try std.testing.expect(shares);
    var names: Names = .{};
    try s.list(&names);
    try std.testing.expectEqual(@as(usize, 0), names.len);
    // A folder that is not there cannot be asked: that is not an answer of no.
    var gone_buf: [path_max]u8 = undefined;
    const gone = try std.fmt.bufPrint(&gone_buf, "{s}/nowhere", .{dir.path()});
    try std.testing.expectError(error.Failed, probeReflink(gone));
    try std.testing.expectError(error.Failed, probeReflink(""));
}

test "a file whose name is longer than any the store gives does not keep a folder from being read" {
    var dir = try ProbeDir.make("names");
    defer dir.remove();
    var posix = try PosixStorageIo.init(dir.path());
    defer posix.deinit();
    const s = posix.storage();
    s.close(try s.create("ckpt-000000000001.idx", true));
    // As a person or a program of the Mac may leave one there.
    const long: [200:0]u8 = @splat('a');
    const fd = try openAgain(posix.dir_fd, &long, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true });
    _ = c.close(fd);
    defer _ = c.unlinkat(posix.dir_fd, &long, 0);
    var names: Names = .{};
    try s.list(&names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("ckpt-000000000001.idx", names.slice()[0].slice());
    try s.unlink("ckpt-000000000001.idx");
}

test "a folder whose reading fails is never taken for one that holds fewer files" {
    var dir = try ProbeDir.make("cut");
    defer dir.remove();
    var posix = try PosixStorageIo.init(dir.path());
    defer posix.deinit();
    const s = posix.storage();
    s.close(try s.create("ckpt-000000000001.idx", true));
    const fd = c.dup(posix.dir_fd);
    try std.testing.expect(fd >= 0);
    const d = PosixStorageIo.fdopendir(fd) orelse return error.TestUnexpectedResult;
    // It closes `fd` too.
    defer _ = c.closedir(d);
    // Behind the open folder's back its descriptor becomes a file's, which the system reads no
    // names from: it answers with an error, as a drive that fails does.
    const file = try s.open("ckpt-000000000001.idx");
    defer s.close(file);
    try std.testing.expectEqual(fd, c.dup2(PosixStorageIo.fdOf(file), fd));
    var names: Names = .{};
    try std.testing.expectError(error.Failed, PosixStorageIo.namesOf(d, &names));
}

test "a clone shares its source's blocks or is not made: no copy, and no file left under its name" {
    var dir = try ProbeDir.make("share");
    defer dir.remove();
    var posix = try PosixStorageIo.init(dir.path());
    defer posix.deinit();
    const s = posix.storage();
    const h = try s.create("disk.raw", true);
    var block: [8192]u8 = @splat(0xC3);
    try s.pwrite(h, &block, 0);
    try s.fullsync(h);
    s.close(h);
    const shares = if (probeReflink(dir.path())) |_| true else |err| switch (err) {
        error.Unsupported => false,
        error.Failed, error.NoSpace => return err,
    };
    if (shares) {
        // What the helper runs: the clone holds its source's bytes, and a name taken is refused.
        try shareAt(posix.dir_fd, "disk.raw", "fork.raw");
        const f = try s.open("fork.raw");
        defer s.close(f);
        var back: [8192]u8 = undefined;
        try s.preadExact(f, &back, 0);
        try std.testing.expectEqualSlices(u8, &block, &back);
        try std.testing.expectError(error.AlreadyExists, shareAt(posix.dir_fd, "disk.raw", "fork.raw"));
        // A write to the clone leaves its source as it was.
        try s.pwrite(f, "changed", 0);
        const src = try s.open("disk.raw");
        defer s.close(src);
        try s.preadExact(src, back[0..7], 0);
        try std.testing.expectEqualSlices(u8, block[0..7], back[0..7]);
    } else {
        // A file system with no block sharing, as ext4: refused, with nothing at the name.
        try std.testing.expectError(error.Unsupported, shareAt(posix.dir_fd, "disk.raw", "fork.raw"));
        try std.testing.expect(!try s.exists("fork.raw"));
    }
    try std.testing.expectError(error.NotFound, shareAt(posix.dir_fd, "missing.raw", "fork2.raw"));
    try std.testing.expect(!try s.exists("fork2.raw"));
    // By its path, as the driver clones a base disk.
    var from_buf: [path_max]u8 = undefined;
    var to_buf: [path_max]u8 = undefined;
    const from = try std.fmt.bufPrintSentinel(&from_buf, "{s}/disk.raw", .{dir.path()}, 0);
    const to = try std.fmt.bufPrintSentinel(&to_buf, "{s}/by-path.raw", .{dir.path()}, 0);
    if (sharePath(from, to)) |_| {
        try std.testing.expect(shares);
        try std.testing.expect(try s.exists("by-path.raw"));
    } else |err| switch (err) {
        error.Unsupported => {
            try std.testing.expect(!shares);
            try std.testing.expect(!try s.exists("by-path.raw"));
        },
        error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => return err,
    }
}

test "a dropping flush loses the dirty pages for good, and a short write keeps a part" {
    const gpa = std.testing.allocator;
    var sim = SimStorageIo.init(gpa, 5);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("a", true);
    try s.syncDir();
    try s.pwrite(h, "dirty", 0);
    sim.fault = .{ .at = 1, .op = .fullsync, .effect = .fail_dropping };
    try std.testing.expectError(error.NoSpace, s.fullsync(h));
    try std.testing.expectEqualStrings("dirty", sim.contents("a").?);
    try s.fullsync(h);
    sim.crashAs(.lose_all);
    sim.restart();
    try std.testing.expectEqualStrings("", sim.contents("a").?);
    const g = try s.open("a");
    sim.fault = .{ .at = sim.op_calls[@backingInt(Op.write)] + 1, .op = .write, .effect = .short_write };
    try std.testing.expectError(error.NoSpace, s.pwrite(g, "0123456789", 0));
    try std.testing.expect(sim.contents("a").?.len <= 10);
}
