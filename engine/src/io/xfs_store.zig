//! The store a Linux host keeps its computers' disks in (`fork-shares-disk-blocks-v3`): what file
//! system the data directory is on, how much room it has, and how a store made from a file
//! grows.
//!
//! A fork shares its source's blocks, which XFS and Btrfs do and ext4 does not. On a host whose
//! drive is ext4, the data directory is an XFS file system kept in one file of that drive, of a
//! size the user chose, mounted through a loop device:
//!
//! ```
//! ~/.local/share/ravine.xfs   the store's file, allocated whole
//!   -> /dev/loop7             the loop device the kernel reads it through
//!   -> ~/.local/share/ravine  the data directory, an XFS file system
//! ```
//!
//! `engine/scripts/linux-setup-xfs-store.sh init` makes it once, as root. `status` says what a
//! directory is on, and needs no privilege. `growStore` makes the store larger while computers
//! run: the file is extended (`fallocate`), the loop device is told its new size (`losetup -c`)
//! and the file system grown to it (`xfs_growfs`). The last two are root's alone, so `growStore`
//! refuses with `NeedsRoot`, having changed nothing, when it is not run as root. A store only
//! grows: to make one smaller, a new one is made and the computers moved.
//!
//! Whether a directory does share blocks is not read from its file system's name: an XFS made
//! without reflink shares none. The engine asks the file system itself (`probeReflink`, in the
//! helper's storage).

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const proc = @import("proc.zig");

const c = std.c;
const is_linux = builtin.os.tag == .linux;

/// The file systems Ravine tells apart.
pub const Filesystem = enum {
    xfs,
    btrfs,
    apfs,
    /// ext2, ext3 or ext4, which the kernel gives one number: no block sharing.
    ext4,
    tmpfs,
    other,

    /// Whether the kind of file system can share blocks between a file and its clone. For XFS it
    /// depends on how it was made: asked of the file system itself, never assumed.
    pub fn sharing(fs: Filesystem) enum { always, when_made_so, never, unknown } {
        return switch (fs) {
            .btrfs, .apfs => .always,
            .xfs => .when_made_so,
            .ext4, .tmpfs => .never,
            .other => .unknown,
        };
    }
};

pub const text_max = sys.path_max;

/// A path or a name the system gave, kept without allocating.
pub const Text = struct {
    buf: [text_max]u8 = undefined,
    len: usize = 0,

    pub fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }

    fn of(bytes: []const u8) ?Text {
        if (bytes.len > text_max) return null;
        var t: Text = .{};
        @memcpy(t.buf[0..bytes.len], bytes);
        t.len = bytes.len;
        return t;
    }
};

/// What a directory is stored on.
pub const Status = struct {
    filesystem: Filesystem,
    /// The file system's size, and what of it a user who is not root may still write.
    total_bytes: u64,
    free_bytes: u64,
    /// On Linux: where the file system is mounted, what it is mounted from, and its type as the
    /// kernel names it (`xfs`, `ext4`). Empty where the system does not say.
    mount_point: Text = .{},
    source: Text = .{},
    type_name: Text = .{},
    /// The file behind the loop device the file system is mounted from: a store made from a
    /// file. Null for a file system on a drive of its own.
    backing_file: ?Text = null,

    /// Whether this is a store `growStore` grows: XFS, on a loop device, over a file.
    pub fn growable(s: *const Status) bool {
        return switch (s.filesystem) {
            .xfs => s.backing_file != null,
            .btrfs, .apfs, .ext4, .tmpfs, .other => false,
        };
    }
};

pub const StatusError = error{
    /// The directory is not there.
    NotFound,
    /// The system did not say, or this system is neither Linux nor a Mac.
    Unavailable,
};

/// What the directory at `path` is stored on.
pub fn status(path: [:0]const u8) StatusError!Status {
    if (is_linux) return linuxStatus(path);
    if (sys.is_darwin) return darwinStatus(path);
    return error.Unavailable;
}

// ---------------------------------------------------------------------------------------------
// Linux
// ---------------------------------------------------------------------------------------------

/// `struct statfs` of a 64-bit Linux, where every field but the id is a `long`.
const LinuxStatfs = extern struct {
    type: c_long,
    bsize: c_long,
    blocks: c_ulong,
    bfree: c_ulong,
    bavail: c_ulong,
    files: c_ulong,
    ffree: c_ulong,
    fsid: [2]c_int,
    namelen: c_long,
    frsize: c_long,
    flags: c_long,
    spare: [4]c_long,
};

comptime {
    if (is_linux) switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => std.debug.assert(@sizeOf(LinuxStatfs) == 120),
        else => @compileError("struct statfs is declared here for a 64-bit Linux on x86_64 or aarch64 only"),
    };
}

/// The numbers the kernel gives file systems (`<linux/magic.h>`).
const xfs_magic = 0x58465342;
const btrfs_magic = 0x9123683E;
const ext_magic = 0xEF53;
const tmpfs_magic = 0x01021994;

fn linuxKind(magic: u64) Filesystem {
    return switch (magic) {
        xfs_magic => .xfs,
        btrfs_magic => .btrfs,
        ext_magic => .ext4,
        tmpfs_magic => .tmpfs,
        else => .other,
    };
}

fn linuxStatus(path: [:0]const u8) StatusError!Status {
    const statfs = @extern(*const fn ([*:0]const u8, *LinuxStatfs) callconv(.c) c_int, .{ .name = "statfs" });
    var st: LinuxStatfs = undefined;
    if (statfs(path.ptr, &st) != 0) return switch (c.errno(@as(c_int, -1))) {
        .NOENT, .NOTDIR => error.NotFound,
        else => error.Unavailable,
    };
    // Blocks are counted in fragments, which most file systems make as large as a block.
    const unit: u64 = @intCast(if (st.frsize > 0) st.frsize else st.bsize);
    var out: Status = .{
        .filesystem = linuxKind(@as(u64, @bitCast(@as(i64, st.type))) & 0xffff_ffff),
        .total_bytes = std.math.mul(u64, st.blocks, unit) catch return error.Unavailable,
        .free_bytes = std.math.mul(u64, st.bavail, unit) catch return error.Unavailable,
    };
    // Where it is mounted, by the path with every link resolved: the mount whose point is the
    // longest start of it.
    var real_buf: [sys.path_max]u8 = undefined;
    const real = sys.realpath(path, &real_buf) catch |err| switch (err) {
        error.NotFound => return error.NotFound,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.Unavailable,
    };
    const table = c.open("/proc/self/mountinfo", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    if (table < 0) return error.Unavailable;
    defer sys.close(table);
    const mount = mountOf(table, real) orelse return error.Unavailable;
    out.mount_point = mount.point;
    out.source = mount.source;
    out.type_name = mount.type_name;
    if (loopName(mount.source.slice())) |loop| {
        var sys_buf: sys.PathBuf = undefined;
        const backing_path = sys.pathZ(&sys_buf, "/sys/block/{s}/loop/backing_file", .{loop}) catch return error.Unavailable;
        var file_buf: [text_max + 1]u8 = undefined;
        if (readSmall(backing_path, &file_buf)) |text| {
            out.backing_file = Text.of(std.mem.trimEnd(u8, text, "\n")) orelse return error.Unavailable;
        }
    }
    return out;
}

/// The whole of a small file of `/proc` or `/sys`; null when it does not read or does not fit.
fn readSmall(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    if (fd < 0) return null;
    defer sys.close(fd);
    const n = sys.readFull(fd, buf) catch return null;
    // Full to the last byte: there may be more than was read.
    if (n == buf.len) return null;
    return buf[0..n];
}

/// A mount, as a line of `/proc/self/mountinfo` says it.
const Mount = struct { point: Text, type_name: Text, source: Text };

/// The first `max` bytes of a word, and how long the word was.
fn Word(comptime max: usize) type {
    return struct {
        buf: [max]u8 = undefined,
        len: usize = 0,

        fn add(self: *@This(), byte: u8) void {
            if (self.len < max) self.buf[self.len] = byte;
            self.len += 1;
        }

        /// The word, or null when it was longer than what is kept.
        fn whole(self: *const @This()) ?[]const u8 {
            return if (self.len <= max) self.buf[0..self.len] else null;
        }
    };
}

/// A line of `/proc/self/mountinfo`, read a byte at a time: `id parent major:minor root point
/// options [tags...] - type source options`, one space between two words. Its root, its tags and
/// its last options have no limit, and a source may have no byte.
const MountLine = struct {
    at: enum { id, parent, device, root, point, options, tag, type_name, source, last_options } = .id,
    /// Each byte of a path may be written as four.
    point: Word(4 * text_max) = .{},
    tag: Word(1) = .{},
    type_name: Word(text_max) = .{},
    source: Word(text_max) = .{},

    fn add(self: *MountLine, byte: u8) void {
        if (byte == ' ') {
            self.at = switch (self.at) {
                .id => .parent,
                .parent => .device,
                .device => .root,
                .root => .point,
                .point => .options,
                .options => .tag,
                // A dash alone ends the tags, whose number varies.
                .tag => if (std.mem.eql(u8, self.tag.whole() orelse "", "-")) .type_name else .tag,
                .type_name => .source,
                .source, .last_options => .last_options,
            };
            self.tag = .{};
            return;
        }
        switch (self.at) {
            .point => self.point.add(byte),
            .tag => self.tag.add(byte),
            .type_name => self.type_name.add(byte),
            .source => self.source.add(byte),
            .id, .parent, .device, .root, .options, .last_options => {},
        }
    }

    /// The mount this whole line says when it holds `path`; null when it does not, and when a word
    /// is missing.
    fn holding(self: *const MountLine, path: []const u8) ?Found {
        if (self.at != .last_options) return null;
        // A point longer than any path holds none.
        const point = unescape(self.point.whole() orelse return null) orelse return null;
        if (!holds(point.slice(), path)) return null;
        var found: Found = .{ .depth = point.len, .mount = null };
        const type_name = Text.of(self.type_name.whole() orelse return found) orelse return found;
        const source = Text.of(self.source.whole() orelse return found) orelse return found;
        found.mount = .{ .point = point, .type_name = type_name, .source = source };
        return found;
    }
};

/// A mount that holds a path, its point `depth` bytes long. `mount` is null when its type or its
/// source is too long to keep.
const Found = struct { depth: usize, mount: ?Mount };

/// The mount that holds `path`, which has every link resolved, among the lines of
/// `/proc/self/mountinfo` read from `fd`: the one whose mount point is the longest start of the
/// path, and of two on one point the later, which covers the earlier. Null when none does, and
/// when that one is too long to keep: never an outer mount in its place.
fn mountOf(fd: sys.Fd, path: []const u8) ?Mount {
    var best: ?Found = null;
    var line: MountLine = .{};
    var buf: [4096]u8 = undefined;
    while (true) {
        const got = sys.readSome(fd, &buf) catch return null;
        if (got == 0) break;
        for (buf[0..got]) |byte| {
            if (byte != '\n') {
                line.add(byte);
                continue;
            }
            if (line.holding(path)) |found| {
                if (best == null or found.depth >= best.?.depth) best = found;
            }
            line = .{};
        }
    }
    return (best orelse return null).mount;
}

/// Whether the directory `point` is `path` or holds it.
fn holds(point: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, point, "/")) return std.mem.startsWith(u8, path, "/");
    if (!std.mem.startsWith(u8, path, point)) return false;
    return path.len == point.len or path[point.len] == '/';
}

/// A path of `mountinfo` as it is: a space, a tab, a newline and a backslash are written there
/// as a backslash and three octal digits.
fn unescape(text: []const u8) ?Text {
    var out: Text = .{};
    var i: usize = 0;
    while (i < text.len) {
        if (out.len == text_max) return null;
        if (text[i] == '\\') {
            if (text.len - i < 4) return null;
            out.buf[out.len] = std.fmt.parseInt(u8, text[i + 1 .. i + 4], 8) catch return null;
            i += 4;
        } else {
            out.buf[out.len] = text[i];
            i += 1;
        }
        out.len += 1;
    }
    return out;
}

/// `loop7` for `/dev/loop7`: the name of a loop device, or null for any other source.
pub fn loopName(source: []const u8) ?[]const u8 {
    const prefix = "/dev/";
    if (!std.mem.startsWith(u8, source, prefix ++ "loop")) return null;
    const name = source[prefix.len..];
    if (name.len == "loop".len) return null;
    for (name["loop".len..]) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    return name;
}

// ---------------------------------------------------------------------------------------------
// A Mac
// ---------------------------------------------------------------------------------------------

/// `struct statfs` of macOS, with 64-bit inodes.
const DarwinStatfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    fssubtype: u32,
    fstypename: [16]u8,
    mntonname: [1024]u8,
    mntfromname: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
};

comptime {
    std.debug.assert(@sizeOf(DarwinStatfs) == 2168);
}

fn darwinStatus(path: [:0]const u8) StatusError!Status {
    // An Intel Mac keeps the older layout under the plain name.
    const name = if (builtin.cpu.arch == .x86_64) "statfs$INODE64" else "statfs";
    const statfs = @extern(*const fn ([*:0]const u8, *DarwinStatfs) callconv(.c) c_int, .{ .name = name });
    var st: DarwinStatfs = undefined;
    if (statfs(path.ptr, &st) != 0) return switch (c.errno(@as(c_int, -1))) {
        .NOENT, .NOTDIR => error.NotFound,
        else => error.Unavailable,
    };
    const type_name = std.mem.sliceTo(&st.fstypename, 0);
    return .{
        .filesystem = if (std.mem.eql(u8, type_name, "apfs")) .apfs else .other,
        .total_bytes = std.math.mul(u64, st.blocks, st.bsize) catch return error.Unavailable,
        .free_bytes = std.math.mul(u64, st.bavail, st.bsize) catch return error.Unavailable,
        .mount_point = Text.of(std.mem.sliceTo(&st.mntonname, 0)) orelse return error.Unavailable,
        .source = Text.of(std.mem.sliceTo(&st.mntfromname, 0)) orelse return error.Unavailable,
        .type_name = Text.of(type_name) orelse return error.Unavailable,
    };
}

// ---------------------------------------------------------------------------------------------
// Growing a store
// ---------------------------------------------------------------------------------------------

/// A size as a person writes it: a whole number of bytes, or one followed by `K`, `M`, `G` or
/// `T`, each 1024 of the one before. Null for anything else, and for a size no `u64` holds.
pub fn parseSize(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    const unit: u64 = switch (text[text.len - 1]) {
        'K', 'k' => 1 << 10,
        'M', 'm' => 1 << 20,
        'G', 'g' => 1 << 30,
        'T', 't' => 1 << 40,
        else => 1,
    };
    const digits = if (unit == 1) text else text[0 .. text.len - 1];
    if (digits.len == 0) return null;
    for (digits) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    return std.math.mul(u64, n, unit) catch null;
}

/// How much larger a store is asked to be.
pub const Growth = union(enum) {
    /// The store's new size.
    to: u64,
    /// What is added to the size it has.
    by: u64,
};

/// The smallest step a store grows by, and what its size is a multiple of: one megabyte.
pub const grow_unit: u64 = 1 << 20;

pub const GrowError = error{
    /// The directory is not there.
    NotFound,
    /// The directory is not on a store made from a file: there is no file of Ravine's to grow.
    NotAStoreFile,
    /// The size asked is not larger than the store's, by at least `grow_unit`.
    NotLarger,
    /// Growing a store is root's alone: nothing was changed.
    NeedsRoot,
    /// The drive that holds the store's file has no room for it at that size: nothing was
    /// changed.
    NoSpace,
    /// `losetup` or `xfs_growfs` is not installed (`util-linux`, `xfsprogs`).
    ToolMissing,
    /// A step failed. The store is as large as it was, or larger, and never smaller: it can be
    /// grown again.
    Failed,
    /// This system has no such store.
    Unsupported,
};

/// The size a store of `current` bytes has once grown as `growth` asks: a multiple of
/// `grow_unit`, rounded up. `NotLarger` unless it is at least one unit more.
pub fn grownSize(current: u64, growth: Growth) error{NotLarger}!u64 {
    const asked = switch (growth) {
        .to => |size| size,
        .by => |more| std.math.add(u64, current, more) catch return error.NotLarger,
    };
    const rounded = std.mem.alignBackward(u64, std.math.add(u64, asked, grow_unit - 1) catch return error.NotLarger, grow_unit);
    const floor = std.math.add(u64, std.mem.alignBackward(u64, current, grow_unit), grow_unit) catch return error.NotLarger;
    if (rounded < floor) return error.NotLarger;
    return rounded;
}

/// What a growth did, in exact bytes.
pub const Grown = struct {
    /// The store's file, before and after.
    file_before: u64,
    file_after: u64,
    /// The file system, before and after.
    total_before: u64,
    total_after: u64,
};

/// A program a growth runs, and how: its exit code, or why it did not run.
pub const Tool = *const fn (argv: [*:null]const ?[*:0]const u8) error{ ToolMissing, Failed }!u8;

/// Grows the store that holds the directory at `path`, while it is mounted and in use. Root
/// alone can: anyone else is refused before anything changes.
pub fn growStore(path: [:0]const u8, growth: Growth) GrowError!Grown {
    return growStoreWith(path, growth, sys.geteuid() == 0, runTool);
}

/// `growStore`, told whether it runs as root and what runs its tools.
pub fn growStoreWith(path: [:0]const u8, growth: Growth, root: bool, tool: Tool) GrowError!Grown {
    if (!is_linux) return error.Unsupported;
    const before = status(path) catch |err| switch (err) {
        error.NotFound => return error.NotFound,
        error.Unavailable => return error.Failed,
    };
    if (!before.growable()) return error.NotAStoreFile;
    const backing = before.backing_file orelse return error.NotAStoreFile;
    var file_buf: sys.PathBuf = undefined;
    const file = sys.pathZ(&file_buf, "{s}", .{backing.slice()}) catch return error.Failed;
    var source_buf: sys.PathBuf = undefined;
    const source = sys.pathZ(&source_buf, "{s}", .{before.source.slice()}) catch return error.Failed;
    var point_buf: sys.PathBuf = undefined;
    const point = sys.pathZ(&point_buf, "{s}", .{before.mount_point.slice()}) catch return error.Failed;
    const file_before, const file_after = try growFile(file, source, point, growth, root, tool, .{});
    const after = status(path) catch return error.Failed;
    if (after.total_bytes <= before.total_bytes) return error.Failed;
    return .{
        .file_before = file_before,
        .file_after = file_after,
        .total_before = before.total_bytes,
        .total_after = after.total_bytes,
    };
}

/// The size of the loop device `name` (`loop7`), which the kernel says in sectors of 512 bytes.
fn loopBytes(_: ?*anyopaque, name: []const u8) ?u64 {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "/sys/block/{s}/size", .{name}) catch return null;
    var text_buf: [32]u8 = undefined;
    const text = readSmall(path, &text_buf) orelse return null;
    const sectors = std.fmt.parseInt(u64, std.mem.trimEnd(u8, text, "\n"), 10) catch return null;
    return std.math.mul(u64, sectors, 512) catch null;
}

/// The size of the XFS file system mounted at `point`, its log and its own tables with it, as
/// `statfs` does not give it.
fn fsBytes(_: ?*anyopaque, point: [:0]const u8) ?u64 {
    // `struct xfs_fsop_geom_v1`, which `XFS_IOC_FSGEOMETRY_V1` fills.
    const Geometry = extern struct { blocksize: u32, others: [7]u32, datablocks: u64, rest: [9]u64 };
    comptime std.debug.assert(@sizeOf(Geometry) == 112);
    const fd = sys.openDir(point) catch return null;
    defer sys.close(fd);
    var geometry: Geometry = undefined;
    if (ioctl(fd, std.os.linux.IOCTL.IOR('X', 100, Geometry), &geometry) != 0) return null;
    return std.math.mul(u64, geometry.datablocks, geometry.blocksize) catch null;
}

extern "c" fn ioctl(fd: c.fd_t, request: c_ulong, ...) c_int;

const AllocateError = error{ NoSpace, Unsupported, Failed };

/// Gives the file `fd` the blocks of `[from, to)`, and that length.
fn allocateBlocks(_: ?*anyopaque, fd: sys.Fd, from: u64, to: u64) AllocateError!void {
    if (!is_linux) return error.Unsupported;
    const at = std.math.cast(c.off_t, from) orelse return error.Failed;
    const more = std.math.cast(c.off_t, to - from) orelse return error.Failed;
    while (true) {
        const rc = fallocate(fd, 0, at, more);
        if (rc == 0) return;
        return switch (c.errno(rc)) {
            .INTR => continue,
            .NOSPC, .DQUOT => error.NoSpace,
            .OPNOTSUPP => error.Unsupported,
            else => error.Failed,
        };
    }
}

extern "c" fn fallocate(fd: c.fd_t, mode: c_int, offset: c.off_t, len: c.off_t) c_int;

/// What a growth asks of the kernel.
const Kernel = struct {
    ctx: ?*anyopaque = null,
    fs_bytes: *const fn (ctx: ?*anyopaque, point: [:0]const u8) ?u64 = fsBytes,
    loop_bytes: *const fn (ctx: ?*anyopaque, name: []const u8) ?u64 = loopBytes,
    allocate: *const fn (ctx: ?*anyopaque, fd: sys.Fd, from: u64, to: u64) AllocateError!void = allocateBlocks,
};

/// Grows the file at `file`, the store of the loop device `source` mounted at `point`, and all that
/// is on it. The sizes of the file, before and after. The file is locked from the look at its size
/// until the file system took the new one: of two growths, the second starts from what the first
/// made.
fn growFile(file: [:0]const u8, source: [:0]const u8, point: [:0]const u8, growth: Growth, root: bool, tool: Tool, kernel: Kernel) GrowError![2]u64 {
    const loop = loopName(source) orelse return error.NotAStoreFile;
    if (!root) {
        _ = try grownSize(kernel.fs_bytes(kernel.ctx, point) orelse return error.Failed, growth);
        return error.NeedsRoot;
    }
    const fd = c.open(file.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0));
    if (fd < 0) return switch (c.errno(fd)) {
        .ACCES, .PERM => error.NeedsRoot,
        else => error.Failed,
    };
    // The lock goes with it.
    defer sys.close(fd);
    sys.lockExclusiveWait(fd) catch return error.Failed;
    const before = (sys.fstat(fd) catch return error.Failed).size;
    const held = kernel.loop_bytes(kernel.ctx, loop) orelse return error.Failed;
    // The store's size is its file system's, which is its loop device's and its file's unless a
    // growth was cut short once one of them was larger: the same request then finishes it.
    const target = try grownSize(kernel.fs_bytes(kernel.ctx, point) orelse return error.Failed, growth);
    if (before < target) try extendFile(fd, before, target, loop, held, kernel);
    // The loop device reads its file's new size, then XFS takes all of the device.
    if (try tool(&[_:null]?[*:0]const u8{ "losetup", "-c", source.ptr }) != 0) return error.Failed;
    if (try tool(&[_:null]?[*:0]const u8{ "xfs_growfs", point.ptr }) != 0) return error.Failed;
    return .{ before, (sys.fstat(fd) catch return error.Failed).size };
}

/// Makes the store's file `fd`, of `from` bytes and locked, `to` bytes long, every block of the
/// growth allocated: a store never runs out of room its size promised. A drive that allocates
/// nothing ahead grows the file all the same, with holes. The loop device `loop` had `held` bytes.
fn extendFile(fd: sys.Fd, from: u64, to: u64, loop: []const u8, held: u64, kernel: Kernel) GrowError!void {
    kernel.allocate(kernel.ctx, fd, from, to) catch |err| switch (err) {
        error.NoSpace => {
            // What did fit was kept, and fills the drive: it is given back, unless the loop device
            // was told of it meanwhile, by a program that takes no lock, and may hold data there.
            const now = kernel.loop_bytes(kernel.ctx, loop) orelse return error.Failed;
            if (now != held or held > from) return error.Failed;
            sys.truncate(fd, from) catch return error.Failed;
            return error.NoSpace;
        },
        error.Unsupported => sys.truncate(fd, to) catch return error.Failed,
        error.Failed => return error.Failed,
    };
    sys.flush(fd) catch return error.Failed;
}

/// Where the system keeps the tools a growth runs. No `PATH` of whoever called is searched: the
/// tools run as root.
const tool_dirs = [_][]const u8{ "/usr/sbin", "/sbin", "/usr/bin", "/bin" };

/// Runs `argv[0]`, found in `tool_dirs`, with a fixed environment and no input, and waits for
/// it: its exit code.
fn runTool(argv: [*:null]const ?[*:0]const u8) error{ ToolMissing, Failed }!u8 {
    const name = std.mem.span(argv[0] orelse return error.Failed);
    var path_buf: sys.PathBuf = undefined;
    const path = for (tool_dirs) |dir| {
        const candidate = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, name }) catch return error.Failed;
        if (c.access(candidate.ptr, c.X_OK) == 0) break candidate;
    } else return error.ToolMissing;
    const pid = proc.spawn(.{
        .path = path,
        .argv = argv,
        .env = &proc.clean_env,
        .stdin = .dev_null,
    }) catch return error.Failed;
    return switch (proc.wait(pid)) {
        .exited => |code| code,
        .signalled, .gone => error.Failed,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a size is a number of bytes, or one with a unit of 1024s, and nothing else" {
    try testing.expectEqual(@as(?u64, 4096), parseSize("4096"));
    try testing.expectEqual(@as(?u64, 1 << 10), parseSize("1K"));
    try testing.expectEqual(@as(?u64, 64 << 20), parseSize("64m"));
    try testing.expectEqual(@as(?u64, 200 << 30), parseSize("200G"));
    try testing.expectEqual(@as(?u64, 2 << 40), parseSize("2T"));
    try testing.expectEqual(@as(?u64, 0), parseSize("0"));
    for ([_][]const u8{ "", "G", "-1", "+5G", "1.5G", "1 G", "10GB", "0x10", "99999999999999999999", "18014398509481984K" }) |bad| {
        try testing.expectEqual(@as(?u64, null), parseSize(bad));
    }
}

test "a store grows to a size or by one, in whole megabytes, and never to less than one more" {
    const gib: u64 = 1 << 30;
    try testing.expectEqual(64 * gib, try grownSize(32 * gib, .{ .to = 64 * gib }));
    try testing.expectEqual(40 * gib, try grownSize(32 * gib, .{ .by = 8 * gib }));
    // Rounded up to a megabyte.
    try testing.expectEqual(32 * gib + grow_unit, try grownSize(32 * gib, .{ .by = 1 }));
    try testing.expectEqual(32 * gib + 2 * grow_unit, try grownSize(32 * gib, .{ .to = 32 * gib + grow_unit + 1 }));
    // A store whose size is not a whole megabyte still grows by one at least.
    try testing.expectEqual(2 * grow_unit, try grownSize(grow_unit + 5, .{ .by = 1 }));
    // The same size, a smaller one, nothing, and sizes no number holds.
    try testing.expectError(error.NotLarger, grownSize(32 * gib, .{ .to = 32 * gib }));
    try testing.expectError(error.NotLarger, grownSize(32 * gib, .{ .to = 16 * gib }));
    try testing.expectError(error.NotLarger, grownSize(32 * gib, .{ .to = 0 }));
    try testing.expectError(error.NotLarger, grownSize(32 * gib, .{ .by = 0 }));
    try testing.expectError(error.NotLarger, grownSize(32 * gib, .{ .by = std.math.maxInt(u64) }));
    try testing.expectError(error.NotLarger, grownSize(32 * gib, .{ .to = std.math.maxInt(u64) }));
}

/// What `mountOf` finds for `path` in a table of `parts`, one after the other.
fn mountIn(parts: []const []const u8, path: []const u8) !?Mount {
    var pipe_fds: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&pipe_fds));
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(fd: sys.Fd, texts: []const []const u8) void {
            defer sys.close(fd);
            for (texts) |text| sys.writeAll(fd, text) catch return;
        }
    }.run, .{ pipe_fds[1], parts });
    // Read to its end: the writer is never left with a pipe no one reads.
    defer {
        var rest: [4096]u8 = undefined;
        while (true) {
            const n = sys.readSome(pipe_fds[0], &rest) catch break;
            if (n == 0) break;
        }
        writer.join();
        sys.close(pipe_fds[0]);
    }
    return mountOf(pipe_fds[0], path);
}

/// The table of `parts` says that `path` is on the mount at `point`, a `type_name` of `source`.
fn expectMount(parts: []const []const u8, path: []const u8, point: []const u8, type_name: []const u8, source: []const u8) !void {
    const found = (try mountIn(parts, path)) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(point, found.point.slice());
    try testing.expectEqualStrings(type_name, found.type_name.slice());
    try testing.expectEqualStrings(source, found.source.slice());
}

test "the mount that holds a path is the deepest one, the later of two on one point, with its spaces read back" {
    const table =
        "25 30 0:23 / /sys rw,nosuid shared:7 - sysfs sysfs rw\n" ++
        "30 1 8:6 / / rw,relatime shared:1 - ext4 /dev/sda6 rw\n" ++
        "41 30 0:36 / /tmp rw,nosuid,nodev shared:19 - tmpfs tmpfs rw,size=7949404k\n" ++
        "98 30 7:7 / /home/u/.local/share/ravine rw,noatime shared:55 - xfs /dev/loop7 rw,attr2,inode64\n" ++
        "99 30 0:50 / /mnt/my\\040disk rw - btrfs /dev/sdb1 rw\n" ++
        "101 30 0:60 / /mnt/over rw - ext4 /dev/sdc1 rw\n" ++
        "102 101 0:61 / /mnt/over rw master:3 shared:9 - xfs /dev/sdd1 rw\n" ++
        "a line that is no mount\n";
    const store = (try mountIn(&.{table}, "/home/u/.local/share/ravine/computers/c-1")).?;
    try testing.expectEqualStrings("/home/u/.local/share/ravine", store.point.slice());
    try testing.expectEqualStrings("xfs", store.type_name.slice());
    try testing.expectEqualStrings("/dev/loop7", store.source.slice());
    try testing.expectEqualStrings("loop7", loopName(store.source.slice()).?);
    for ([_][4][]const u8{
        // The directory itself, and one whose name only starts alike.
        .{ "/home/u/.local/share/ravine", "/home/u/.local/share/ravine", "xfs", "/dev/loop7" },
        .{ "/home/u/.local/share/ravine-old", "/", "ext4", "/dev/sda6" },
        .{ "/home/u", "/", "ext4", "/dev/sda6" },
        .{ "/tmp/x", "/tmp", "tmpfs", "tmpfs" },
        .{ "/mnt/my disk/data", "/mnt/my disk", "btrfs", "/dev/sdb1" },
        .{ "/mnt/over/a", "/mnt/over", "xfs", "/dev/sdd1" },
    }) |want| try expectMount(&.{table}, want[0], want[1], want[2], want[3]);
    try testing.expect(try mountIn(&.{}, "/home") == null);
    try testing.expect(try mountIn(&.{table}, "relative") == null);
    for ([_][]const u8{ "/dev/sda6", "/dev/loop", "/dev/loop7p1", "/dev/looper", "loop7", "tmpfs" }) |source| {
        try testing.expect(loopName(source) == null);
    }
}

test "a kind of file system says whether it can share blocks, and a store that grows is XFS over a file" {
    try testing.expectEqual(Filesystem.xfs, linuxKind(xfs_magic));
    try testing.expectEqual(Filesystem.btrfs, linuxKind(btrfs_magic));
    try testing.expectEqual(Filesystem.ext4, linuxKind(ext_magic));
    try testing.expectEqual(Filesystem.tmpfs, linuxKind(tmpfs_magic));
    try testing.expectEqual(Filesystem.other, linuxKind(0x6969));
    try testing.expect(Filesystem.ext4.sharing() == .never);
    try testing.expect(Filesystem.xfs.sharing() == .when_made_so);
    try testing.expect(Filesystem.btrfs.sharing() == .always);
    var s: Status = .{ .filesystem = .xfs, .total_bytes = 1, .free_bytes = 1 };
    try testing.expect(!s.growable());
    s.backing_file = Text.of("/home/u/.local/share/ravine.xfs");
    try testing.expect(s.growable());
    s.filesystem = .ext4;
    try testing.expect(!s.growable());
}

test "a directory's status names its file system, its room and where it is mounted" {
    if (!is_linux and !sys.is_darwin) return;
    const s = try status("/tmp");
    try testing.expect(s.total_bytes > 0);
    try testing.expect(s.free_bytes <= s.total_bytes);
    try testing.expect(s.mount_point.len > 0);
    try testing.expect(s.type_name.len > 0);
    if (sys.is_darwin) try testing.expectEqual(Filesystem.apfs, s.filesystem);
    // The root of everything is mounted at itself.
    try testing.expectEqualStrings("/", (try status("/")).mount_point.slice());
    try testing.expectError(error.NotFound, status("/nowhere-at-all/ravine"));
}

/// A tool that must not run.
fn noTool(_: [*:null]const ?[*:0]const u8) error{ ToolMissing, Failed }!u8 {
    return error.Failed;
}

test "a directory that is not on a store made from a file is not grown, whoever asks" {
    if (!is_linux) {
        try testing.expectError(error.Unsupported, growStoreWith("/tmp", .{ .by = grow_unit }, true, noTool));
        return;
    }
    // The system's own temporary files are on no XFS file of Ravine's.
    try testing.expectError(error.NotAStoreFile, growStoreWith("/proc", .{ .by = grow_unit }, true, noTool));
    try testing.expectError(error.NotFound, growStoreWith("/nowhere-at-all/ravine", .{ .by = grow_unit }, true, noTool));
}

/// The tools of a growth, counted: for a store this test was given.
const CountedTools = struct {
    var runs: usize = 0;

    fn run(argv: [*:null]const ?[*:0]const u8) error{ ToolMissing, Failed }!u8 {
        runs += 1;
        return runTool(argv);
    }
};

test "a store named by RAVINE_TEST_XFS_STORE refuses whoever is not root and a size not larger, changing nothing, and grows for root" {
    if (!is_linux) return;
    // A real store is root's to make (`engine/scripts/linux-setup-xfs-store.sh init`): the test
    // runs on the one it is given, and on none says nothing.
    const dir = sys.getenv("RAVINE_TEST_XFS_STORE") orelse return;
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}", .{dir});
    const before = try status(path);
    try testing.expectEqual(Filesystem.xfs, before.filesystem);
    try testing.expect(before.growable());
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}", .{before.backing_file.?.slice()});
    const file_before = (try sys.stat(file)).size;

    try testing.expectError(error.NotLarger, growStoreWith(path, .{ .to = file_before }, true, noTool));
    try testing.expectEqual(file_before, fsBytes(null, path).?);
    try testing.expectError(error.NotLarger, growStoreWith(path, .{ .to = before.total_bytes }, true, noTool));
    try testing.expectError(error.NotLarger, growStoreWith(path, .{ .by = 0 }, true, noTool));
    try testing.expectError(error.NeedsRoot, growStoreWith(path, .{ .by = 64 * grow_unit }, false, noTool));
    try testing.expectEqual(file_before, (try sys.stat(file)).size);
    try testing.expectEqual(before.total_bytes, (try status(path)).total_bytes);
    if (sys.geteuid() != 0) return;

    CountedTools.runs = 0;
    const grown = try growStoreWith(path, .{ .by = 64 * grow_unit }, true, CountedTools.run);
    try testing.expectEqual(@as(usize, 2), CountedTools.runs);
    try testing.expectEqual(file_before, grown.file_before);
    try testing.expectEqual(file_before + 64 * grow_unit, grown.file_after);
    try testing.expectEqual(before.total_bytes, grown.total_before);
    try testing.expect(grown.total_after > grown.total_before);
    try testing.expectEqual(grown.total_after, (try status(path)).total_bytes);

    // Many at once, each by as much: none is lost, and none is undone by another.
    try @import("testdir.zig").runCasesParallel(4, path, struct {
        fn run(_: usize, _: std.mem.Allocator, store: [:0]const u8) !void {
            for (0..4) |_| _ = try growStoreWith(store, .{ .by = 16 * grow_unit }, true, runTool);
        }
    }.run);
    try testing.expectEqual(grown.file_after + 16 * 16 * grow_unit, (try sys.stat(file)).size);
    try testing.expectEqual(grown.file_after + 16 * 16 * grow_unit, fsBytes(null, path).?);
}

/// A machine whose store is a file of the test, its loop device and its file system two numbers.
/// Every step of a growth is refused to another meanwhile.
const FakeStore = struct {
    var file: [:0]const u8 = "";
    /// The size of the loop device, and of the file system on it.
    var loop: u64 = 0;
    var fs: u64 = 0;
    /// The drive holds no larger file.
    var room: u64 = std.math.maxInt(u64);
    /// Another program tells the loop device its file's size while blocks are being given.
    var meddled: bool = false;
    /// The tool that dies.
    var dies: []const u8 = "";
    var unlocked: usize = 0;

    const kernel: Kernel = .{ .fs_bytes = fsSize, .loop_bytes = loopSize, .allocate = allocate };

    fn step() void {
        const fd = sys.open(file, .read) catch return;
        defer sys.close(fd);
        sys.lockExclusive(fd) catch return;
        unlocked += 1;
    }

    fn loopSize(_: ?*anyopaque, _: []const u8) ?u64 {
        step();
        return loop;
    }

    fn fsSize(_: ?*anyopaque, _: [:0]const u8) ?u64 {
        step();
        return fs;
    }

    fn allocate(_: ?*anyopaque, fd: sys.Fd, from: u64, to: u64) AllocateError!void {
        step();
        if ((sys.fstat(fd) catch return error.Failed).size != from) return error.Failed;
        // What does fit is kept, as ext4 does.
        sys.truncate(fd, @min(to, room)) catch return error.Failed;
        if (meddled) loop = @min(to, room);
        if (to > room) return error.NoSpace;
    }

    fn tool(argv: [*:null]const ?[*:0]const u8) error{ ToolMissing, Failed }!u8 {
        step();
        const name = std.mem.span(argv[0].?);
        if (std.mem.eql(u8, name, dies)) return 1;
        if (std.mem.eql(u8, name, "losetup")) loop = (sys.stat(file) catch return error.Failed).size else fs = loop;
        return 0;
    }

    fn grow(growth: Growth) GrowError![2]u64 {
        return growFile(file, "/dev/loop7", "/srv/ravine", growth, true, tool, kernel);
    }

    fn expect(file_size: u64, loop_size: u64, fs_size: u64) !void {
        try testing.expectEqual(file_size, (try sys.stat(file)).size);
        try testing.expectEqual(loop_size, loop);
        try testing.expectEqual(fs_size, fs);
        try testing.expectEqual(@as(usize, 0), unlocked);
    }
};

test "a store's file is one growth's at a time, and never made smaller than what is on it" {
    var td = try @import("testdir.zig").make();
    defer td.remove();
    try @import("testdir.zig").writeFile(td.path(), "store", "");
    var buf: sys.PathBuf = undefined;
    const S = FakeStore;
    S.file = try sys.pathZ(&buf, "{s}/store", .{td.path()});
    const mb = grow_unit;
    {
        const fd = try sys.open(S.file, .read_write_create);
        defer sys.close(fd);
        try sys.truncate(fd, 4 * mb);
    }
    S.loop = 4 * mb;
    S.fs = 4 * mb;
    try testing.expectEqual([2]u64{ 4 * mb, 6 * mb }, try S.grow(.{ .by = 2 * mb }));
    try S.expect(6 * mb, 6 * mb, 6 * mb);

    // One with no room gives back what it took.
    S.room = 8 * mb;
    try testing.expectError(error.NoSpace, S.grow(.{ .to = 9 * mb }));
    try S.expect(6 * mb, 6 * mb, 6 * mb);

    // One cut once the file was longer, then asked again; and one asked for more than there is
    // room for in its place, which leaves the file as long as it found it.
    S.dies = "losetup";
    try testing.expectError(error.Failed, S.grow(.{ .to = 7 * mb }));
    try S.expect(7 * mb, 6 * mb, 6 * mb);
    try testing.expectError(error.NoSpace, S.grow(.{ .to = 9 * mb }));
    try S.expect(7 * mb, 6 * mb, 6 * mb);
    S.dies = "xfs_growfs";
    try testing.expectError(error.Failed, S.grow(.{ .to = 7 * mb }));
    S.dies = "";
    try S.expect(7 * mb, 7 * mb, 6 * mb);
    _ = try S.grow(.{ .to = 7 * mb });
    try S.expect(7 * mb, 7 * mb, 7 * mb);
    try testing.expectError(error.NotLarger, S.grow(.{ .to = 7 * mb }));
    _ = try S.grow(.{ .to = 8 * mb });
    try S.expect(8 * mb, 8 * mb, 8 * mb);

    // The loop device took a new size meanwhile: what it holds is not cut off.
    S.room = 10 * mb;
    S.meddled = true;
    try testing.expectError(error.Failed, S.grow(.{ .to = 12 * mb }));
    try S.expect(10 * mb, 10 * mb, 8 * mb);
}

test "a table of any length, and a line of any length, is read to its end: never an outer mount in place of the one that holds the path" {
    const root = "30 1 8:6 / / rw - ext4 /dev/sda6 rw\n";
    const others: [600][]const u8 = @splat("30 1 8:6 / /mnt/other rw - ext4 /dev/sda6 rw\n");
    try expectMount(&(.{root} ++ others ++ .{"98 30 7:7 / /home/u/ravine rw - xfs /dev/loop7 rw\n"}), "/home/u/ravine/data", "/home/u/ravine", "xfs", "/dev/loop7");

    // An overlay of many layers: the line after its long options reads too.
    const layers: [2000][]const u8 = @splat("/var/lib/layer:");
    const overlay = .{ root, "31 30 0:70 / /srv/box rw - overlay overlay rw,lowerdir=" } ++ layers ++ .{"/end\n32 30 0:71 / /srv/t rw - tmpfs tmpfs rw\n"};
    try expectMount(&overlay, "/srv/box/data", "/srv/box", "overlay", "overlay");
    try expectMount(&overlay, "/srv/t/data", "/srv/t", "tmpfs", "tmpfs");

    // A directory with a long name of spaces bound elsewhere, and a mount of many tags.
    const long_root: [6000][]const u8 = @splat("\\040");
    const tags: [2000][]const u8 = @splat(" shared:1234");
    const bound = .{"31 30 8:6 /"} ++ long_root ++ .{" /mnt/bound rw - ext4 /dev/sdb1 rw\n"};
    const tagged = .{"32 30 8:7 / /mnt/tagged rw"} ++ tags ++ .{" - btrfs /dev/sdc1 rw\n"};
    for ([_][]const []const u8{ &(.{root} ++ bound ++ tagged), &(bound ++ tagged ++ .{root}) }) |table| {
        try expectMount(table, "/home/u", "/", "ext4", "/dev/sda6");
        try expectMount(table, "/mnt/bound/a", "/mnt/bound", "ext4", "/dev/sdb1");
        try expectMount(table, "/mnt/tagged/a", "/mnt/tagged", "btrfs", "/dev/sdc1");
    }
}

test "a mount whose source does not read is no answer for what it holds, and hides no mount below it" {
    const long: [text_max + 1]u8 = @splat('s');
    const fuse_root = "30 1 0:50 / / rw - fuse.box " ++ long ++ " rw\n";
    const store = "31 30 7:7 / /srv/ravine rw - xfs /dev/loop7 rw\n";
    const empty = "32 31 0:71 / /srv/ravine/tmp rw - tmpfs  rw,size=4k\n";
    for ([_][]const []const u8{ &.{ fuse_root, store, empty }, &.{ empty, store, fuse_root } }) |table| {
        try expectMount(table, "/srv/ravine/data", "/srv/ravine", "xfs", "/dev/loop7");
        // A source of no byte is read as it is, not as the options after it.
        try expectMount(table, "/srv/ravine/tmp/a", "/srv/ravine/tmp", "tmpfs", "");
        try testing.expect(try mountIn(table, "/srv") == null);
    }

    // Below a mount that reads, it is no answer either, never that of the outer mount.
    const root = "30 1 8:6 / / rw - ext4 /dev/sda6 rw\n";
    const box = "31 30 0:50 / /srv/box rw - fuse.box " ++ long ++ " rw\n";
    for ([_][]const []const u8{ &.{ root, box }, &.{ box, root } }) |table| {
        try testing.expect(try mountIn(table, "/srv/box/a") == null);
        try expectMount(table, "/srv/boxes", "/", "ext4", "/dev/sda6");
    }
    // Of two on one point, the later covers the earlier, whether that one reads or not.
    const over = "32 31 7:7 / /srv/box rw - xfs /dev/loop7 rw\n";
    try expectMount(&.{ root, box, over }, "/srv/box/a", "/srv/box", "xfs", "/dev/loop7");
    try testing.expect(try mountIn(&.{ root, over, box }, "/srv/box/a") == null);
}
