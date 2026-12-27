//! A recipe built into a disk, once, and that disk copied for every computer made from the
//! recipe (`made-from-a-recipe`, `nix-under-recipes`, `nix-store-shared`).
//!
//! **The build runs in a computer of its own.** `ensureBuilt` copies the base system's disk,
//! hands it with the build script to a `BuildRunner`, and waits for the build computer to power
//! off. What a runner is handed, a `BuildLaunch`, has no member that holds a secret, and the
//! only hosts it names are ones of `nix.build_hosts`: nothing of `[rules]` and `[secrets]`
//! reaches a build. It is made from a `preflight.Plan`, which only a recipe that passed
//! preflight has.
//!
//! **A disk is kept only once it is checked.** Before a built disk is published, it is read as
//! ext4 from outside: it was unmounted cleanly, it holds the marker the script writes last,
//! named for the recipe's hash, and it holds no SSH host key, no D-Bus machine id and no random
//! seed. A disk that fails any of these is removed, and the recipe has no kept disk.
//!
//! **A kept disk is whole or absent.** Under the entry's `build.lock`: `meta.json` is written
//! and flushed, the built disk is flushed, then renamed from `disk.raw.tmp` to `disk.raw`, and
//! the folder flushed. A stop at any step leaves no `disk.raw`, or the whole one; what a
//! stopped build left is removed by the next one. A second caller waits for the lock and finds
//! the disk kept.
//!
//! **Every computer gets its own identity.** `stamp` copies the kept disk into a computer's
//! folder, a copy that shares the disk's blocks where the volume can, and writes the folder a
//! new random `fork.token`. The helper puts the token on the kernel's command line, and the
//! guest's `ravine-fork-identity` makes a machine id and SSH host keys for a token its disk has
//! not seen (`vm/image/guest-setup.sh`). The kept disk holds neither, so no two computers share
//! one.
//!
//! Folders, files and renames go through the `sys.Sys` of the configuration. Two calls reach
//! the machine itself: the copy that shares blocks (`clonefile`), and the read of the built
//! disk as ext4.

const std = @import("std");
const io = @import("io");
const storage = @import("storage");
const catalog = @import("catalog.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");
const preflight = @import("preflight.zig");
const store = @import("store.zig");
const machine = @import("machine.zig");

const c = std.c;
const sys = io.sys;
const Sys = sys.Sys;

pub const flake_file = "flake.nix";
pub const script_file = "build.sh";
pub const log_file = "build.log";
/// The token of a computer's own identity, in its folder: what `ravine-helper run` reads.
pub const fork_token_file = "fork.token";
/// What a copy for a computer is called in the entry's folder until it is moved to the
/// computer's.
const stamp_prefix = "stamp-";

pub const Error = error{
    /// The base system's disk is not there to copy.
    BaseMissing,
    /// The build computer could not be started, or its build failed: `Report` says which, and
    /// holds the end of its log.
    BuildFailed,
    BuildTimedOut,
    /// The built disk failed its check and was removed: `Report.refused` says what it held or
    /// lacked.
    DiskRefused,
    /// The recipe has no kept disk to copy: it is built first.
    NotBuilt,
    /// The computer's folder already holds a disk: none is ever written over.
    AlreadyThere,
    /// Another build or copy of this recipe held the lock for the whole wait.
    Busy,
    Cancelled,
    NoSpace,
    IoFailed,
    OutOfMemory,
};

// ---------------------------------------------------------------------------------------------
// What runs a build
// ---------------------------------------------------------------------------------------------

/// Everything a build computer is started with. No member holds a secret or names one: a
/// build has none.
pub const BuildLaunch = struct {
    /// The disk the build computer boots from and leaves its result on: a copy of the base
    /// system's, as large as the recipe asks for. When the build has ended well, the built disk is at this path.
    disk_path: [:0]const u8,
    /// The script to run as root in the build computer, once.
    script: []const u8,
    /// The only hosts the build computer may reach, each one approved in the preflight plan.
    allow_hosts: []const []const u8,
    cpus: u8,
    mem_mib: u32,
    /// Where what the build computer prints goes.
    log_path: [:0]const u8,
};

pub const ChildStatus = enum { running, exited_ok, exited_failed };

/// A build computer under way.
pub const BuildChild = struct {
    ctx: *anyopaque,
    poll_fn: *const fn (*anyopaque) ChildStatus,
    kill_and_wait_fn: *const fn (*anyopaque) void,

    pub fn poll(self: BuildChild) ChildStatus {
        return self.poll_fn(self.ctx);
    }

    pub fn killAndWait(self: BuildChild) void {
        self.kill_and_wait_fn(self.ctx);
    }
};

pub const RunnerError = error{RunnerFailed};

/// What starts a build computer: the helper on a Mac (`helper_build.zig`), or a stand-in of
/// the tests.
pub const BuildRunner = struct {
    ctx: *anyopaque,
    spawn_fn: *const fn (*anyopaque, *const BuildLaunch) RunnerError!BuildChild,

    pub fn spawn(self: BuildRunner, launch: *const BuildLaunch) RunnerError!BuildChild {
        return self.spawn_fn(self.ctx, launch);
    }
};

pub const Config = struct {
    s: *const Sys = &sys.real,
    /// The engine's data directory, which is there.
    data_dir: []const u8,
    /// The prepared disk of the base system, which every build starts from a copy of.
    base_disk_path: []const u8,
    /// What names that disk, as the checksum of the image it was prepared from: a disk kept
    /// for a recipe on another base is built again.
    base_id: []const u8 = "",
    runner: BuildRunner,
    build_cpus: u8 = 4,
    build_mem_mib: u32 = 4096,
    /// How long a build may take before its computer is ended.
    build_timeout_ms: u32 = 30 * 60 * 1000,
    /// How long a caller waits for another build or copy of the same recipe.
    lock_wait_ms: u32 = 45 * 60 * 1000,
    poll_ms: u32 = 250,
    stopping: ?*const std.atomic.Value(bool) = null,
};

pub const log_tail_max = 2048;

/// What a call to `ensureBuilt` found, for whoever tells the person.
pub const Report = struct {
    failure: Failure = .none,
    /// The stage the build script said it failed at; empty when it said none.
    stage_buf: [32]u8 = undefined,
    stage_len: u8 = 0,
    /// The end of the build's log, or what comes before and with the line that says the stage.
    log_tail_buf: [log_tail_max]u8 = undefined,
    log_tail_len: usize = 0,
    /// What the disk's check refused: the file it held and should not, or lacked and should
    /// hold. Empty when the disk passed or was not checked.
    refused: []const u8 = "",

    pub const Failure = enum {
        none,
        /// The script could not be made for this flake.
        script,
        /// The build computer could not be started.
        runner,
        /// The build computer ended with a failure, or its script did.
        exited,
        timed_out,
        /// The built disk is not a file system that was unmounted cleanly.
        disk_unclean,
        /// The built disk lacks the marker of a build that reached its end.
        disk_unfinished,
        /// The built disk holds what would make two computers the same computer.
        disk_identity,
    };

    pub fn stage(r: *const Report) []const u8 {
        return r.stage_buf[0..r.stage_len];
    }

    pub fn logTail(r: *const Report) []const u8 {
        return r.log_tail_buf[0..r.log_tail_len];
    }
};

/// A recipe's kept disk.
pub const Entry = struct {
    key: store.CacheKey,
    /// Whether this call built the disk, or found it kept.
    built: bool,
};

fn stopped(cfg: *const Config) bool {
    const flag = cfg.stopping orelse return false;
    return flag.load(.acquire);
}

fn unlinkQuiet(s: *const Sys, path: [:0]const u8) void {
    s.unlink(path) catch |err| switch (err) {
        // What is left is removed by the next build, under its lock.
        error.WriteFailed => {},
    };
}

fn isPublished(cfg: *const Config, gpa: std.mem.Allocator, key: *const store.CacheKey, disk_min: u64) Error!bool {
    return store.published(cfg.s, gpa, cfg.data_dir, key, cfg.base_id, disk_min) catch |err| switch (err) {
        error.IoFailed => error.IoFailed,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn entryPath(buf: *sys.PathBuf, cfg: *const Config, key: *const store.CacheKey, leaf: []const u8) Error![:0]const u8 {
    return store.cachePath(buf, cfg.data_dir, key, leaf) catch error.IoFailed;
}

/// Makes `{data}/recipes/cache/<arch>-<hash>`, each folder made durable in its parent.
fn ensureEntryDir(cfg: *const Config, key: *const store.CacheKey) Error!void {
    const s = cfg.s;
    var data_buf: sys.PathBuf = undefined;
    const data = sys.pathZ(&data_buf, "{s}", .{cfg.data_dir}) catch return error.IoFailed;
    var recipes_buf: sys.PathBuf = undefined;
    const recipes = sys.pathZ(&recipes_buf, "{s}/recipes", .{cfg.data_dir}) catch return error.IoFailed;
    var cache_buf: sys.PathBuf = undefined;
    const cache = sys.pathZ(&cache_buf, "{s}/recipes/cache", .{cfg.data_dir}) catch return error.IoFailed;
    var entry_buf: sys.PathBuf = undefined;
    const entry = try entryPath(&entry_buf, cfg, key, "");
    s.mkdirPrivate(recipes) catch return error.IoFailed;
    s.flushDir(data) catch return error.IoFailed;
    s.mkdirPrivate(cache) catch return error.IoFailed;
    s.flushDir(recipes) catch return error.IoFailed;
    s.mkdirPrivate(entry) catch return error.IoFailed;
    s.flushDir(cache) catch return error.IoFailed;
}

fn takeLock(cfg: *const Config, key: *const store.CacheKey) Error!store.FileLock {
    var buf: sys.PathBuf = undefined;
    const path = try entryPath(&buf, cfg, key, store.build_lock_file);
    return store.FileLock.acquire(cfg.s, path, cfg.lock_wait_ms, cfg.poll_ms, cfg.stopping) catch |err| switch (err) {
        error.Busy => error.Busy,
        error.Cancelled => error.Cancelled,
        error.IoFailed => error.IoFailed,
    };
}

/// Removes what a build or a copy that was stopped left in the entry's folder: a disk being
/// built, copies not yet moved to their computers. The caller holds the entry's lock.
fn sweepEntry(cfg: *const Config, gpa: std.mem.Allocator, key: *const store.CacheKey) Error!void {
    const s = cfg.s;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try entryPath(&dir_buf, cfg, key, "");
    const names = s.listDir(gpa, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        const stale = std.mem.eql(u8, name, store.disk_tmp_file) or std.mem.startsWith(u8, name, stamp_prefix) or sys.isNewFileName(name);
        if (!stale) continue;
        var buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch return error.IoFailed;
        s.unlink(path) catch return error.IoFailed;
    }
}

// ---------------------------------------------------------------------------------------------
// Copies of a disk
// ---------------------------------------------------------------------------------------------

/// Copies the file `from` to `to`, which is not there: a copy that shares the file's blocks
/// where the volume makes one (APFS / Linux reflink), a 1 MiB buffered copy elsewhere, flushed.
/// Aborts promptly and unlinks `to` when `stopping` becomes true.
fn copyFile(s: *const Sys, from: [:0]const u8, to: [:0]const u8, stopping: ?*const std.atomic.Value(bool)) Error!void {
    sys.cloneOrCopyCancelable(s, from, to, null, stopping) catch |err| return switch (err) {
        error.NoSpace => error.NoSpace,
        error.AlreadyExists => error.AlreadyThere,
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => error.Cancelled,
        error.IoFailed => error.IoFailed,
    };
}

/// Makes the file at `path` `bytes` long when it is shorter: the new end holds nothing and
/// takes no room.
fn growTo(s: *const Sys, path: [:0]const u8, bytes: u64) Error!void {
    const info = s.stat(path) catch return error.IoFailed;
    if (info.size >= bytes) return;
    const fd = s.open(path, .write_existing) catch return error.IoFailed;
    defer s.close(fd);
    s.truncate(fd, bytes) catch return error.IoFailed;
}

fn flushFile(s: *const Sys, path: [:0]const u8) Error!void {
    const fd = s.open(path, .write_existing) catch return error.IoFailed;
    defer s.close(fd);
    s.flush(fd) catch return error.IoFailed;
}

// ---------------------------------------------------------------------------------------------
// Whole-disk ext4 reader (parsed once, reused across checks and file reads)
// ---------------------------------------------------------------------------------------------

const ext4 = storage.ext4;

pub const Ext4Error = error{
    NotFound,
    TooLarge,
    Refused,
    IoFailed,
    OutOfMemory,
};

const FdBlockReader = struct {
    fd: sys.Fd,
    size: u64,

    fn reader(self: *FdBlockReader) ext4.Reader {
        return .{ .ctx = self, .read = readBlock };
    }

    fn readBlock(ctx: *anyopaque, block: u64, out: *ext4.Block) ext4.Error!void {
        const self: *FdBlockReader = @ptrCast(@alignCast(ctx));
        const off = std.math.mul(u64, block, ext4.block_size) catch return error.Unreadable;
        const end = std.math.add(u64, off, ext4.block_size) catch return error.Unreadable;
        if (end > self.size) return error.Unreadable;
        const n = sys.preadFull(self.fd, out, off) catch return error.Unreadable;
        if (n != out.len) return error.Unreadable;
    }
};

/// A validated whole-disk ext4 image whose superblock and block-group descriptors are parsed once.
pub const Ext4Disk = struct {
    br: FdBlockReader,
    geo: ext4.Geo,

    /// Validates that `fd` is a clean whole-disk ext4 filesystem (no MBR/GPT, extents enabled,
    /// clean journal, no inline data) and parses `ext4.Geo` once.
    pub fn openClean(gpa: std.mem.Allocator, fd: sys.Fd) Ext4Error!Ext4Disk {
        const info = sys.fstat(fd) catch return error.IoFailed;
        if (info.size < 2048) return error.Refused;
        var head: [2048]u8 = undefined;
        if ((sys.preadFull(fd, &head, 0) catch return error.IoFailed) != head.len) return error.Refused;
        if (head[510] == 0x55 and head[511] == 0xAA) return error.Refused;
        if (std.mem.eql(u8, head[512..520], "EFI PART")) return error.Refused;

        const sb = head[1024..2048];
        const incompat = ext4.le32(sb, 0x60);
        if (incompat & ext4.incompat_extents == 0) return error.Refused;
        if (incompat & ext4.incompat_recover != 0) return error.Refused;
        if (incompat & ext4.incompat_inline != 0) return error.Refused;

        var br: FdBlockReader = .{ .fd = fd, .size = info.size };
        var geo = ext4.Geo.parse(gpa, sb, br.reader()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => return error.IoFailed,
            else => return error.Refused,
        };
        errdefer geo.deinit(gpa);
        const fs_bytes = std.math.mul(u64, geo.blocks_count, ext4.block_size) catch return error.Refused;
        if (fs_bytes > info.size) return error.Refused;
        return .{ .br = br, .geo = geo };
    }

    pub fn deinit(self: *Ext4Disk, gpa: std.mem.Allocator) void {
        self.geo.deinit(gpa);
    }

    fn loadInode(self: *Ext4Disk, ino: u32) Ext4Error!ext4.Inode {
        const loc = self.geo.inodeLoc(ino) catch return error.Refused;
        var blk: ext4.Block = undefined;
        self.br.reader().get(loc.block, &blk) catch |err| switch (err) {
            error.Unreadable => return error.IoFailed,
            else => return error.Refused,
        };
        return ext4.Inode.parse(blk[loc.off .. loc.off + self.geo.inode_size]) catch return error.Refused;
    }

    pub fn lookupPath(self: *Ext4Disk, path: []const u8) Ext4Error!?u32 {
        if (path.len == 0 or path[0] != '/') return error.Refused;
        const r = self.br.reader();
        var cur: u32 = 2; // ext4 root inode
        var it = std.mem.splitScalar(u8, path[1..], '/');
        while (it.next()) |seg| {
            if (seg.len == 0) continue;
            const dir = try self.loadInode(cur);
            switch (dir.kind()) {
                .dir => {},
                .file, .link, .other => return null,
            }
            var ext_buf: [ext4.extents_max]ext4.Extent = undefined;
            var tree_buf: [ext4.extents_max]u64 = undefined;
            const walked = ext4.extents(&self.geo, &dir, r, &ext_buf, &tree_buf) catch |err| switch (err) {
                error.Unreadable => return error.IoFailed,
                else => return error.Refused,
            };
            var found: ?u32 = null;
            ext_loop: for (ext_buf[0..walked.extents]) |ex| {
                var b: u32 = 0;
                while (b < ex.len) : (b += 1) {
                    var blk: ext4.Block = undefined;
                    r.get(ex.pblk + b, &blk) catch |err| switch (err) {
                        error.Unreadable => return error.IoFailed,
                        else => return error.Refused,
                    };
                    var dirents: ext4.Dirents = .{ .block = &blk };
                    while (dirents.next() catch return error.Refused) |de| {
                        if (std.mem.eql(u8, de.name, seg)) {
                            found = de.ino;
                            break :ext_loop;
                        }
                    }
                }
            }
            cur = found orelse return null;
        }
        return cur;
    }

    pub fn hasRegularFile(self: *Ext4Disk, path: []const u8) Ext4Error!bool {
        const ino_num = (try self.lookupPath(path)) orelse return false;
        const node = try self.loadInode(ino_num);
        return switch (node.kind()) {
            .file => true,
            .dir, .link, .other => false,
        };
    }

    pub fn readRegularFile(self: *Ext4Disk, gpa: std.mem.Allocator, path: []const u8, max_bytes: usize) Ext4Error![]u8 {
        const ino_num = (try self.lookupPath(path)) orelse return error.NotFound;
        const node = try self.loadInode(ino_num);
        switch (node.kind()) {
            .file => {},
            .dir, .link, .other => return error.Refused,
        }
        if (node.size > max_bytes) return error.TooLarge;
        const size: usize = @intCast(node.size);
        if (size == 0) return gpa.alloc(u8, 0);

        var ext_buf: [ext4.extents_max]ext4.Extent = undefined;
        var tree_buf: [ext4.extents_max]u64 = undefined;
        const walked = ext4.extents(&self.geo, &node, self.br.reader(), &ext_buf, &tree_buf) catch |err| switch (err) {
            error.Unreadable => return error.IoFailed,
            else => return error.Refused,
        };

        const data = try gpa.alloc(u8, size);
        errdefer gpa.free(data);
        var want: u64 = 0;
        for (ext_buf[0..walked.extents]) |ex| {
            const expected_off = std.math.mul(u64, ex.lblk, ext4.block_size) catch return error.Refused;
            if (expected_off != want) return error.Refused;
            const max_chunk = std.math.mul(u64, ex.len, ext4.block_size) catch return error.Refused;
            const rem = size - @as(usize, @intCast(want));
            if (rem == 0) break;
            const n: usize = @intCast(@min(max_chunk, rem));
            const disk_off = std.math.mul(u64, ex.pblk, ext4.block_size) catch return error.Refused;
            const got = sys.preadFull(self.br.fd, data[@intCast(want)..][0..n], disk_off) catch return error.IoFailed;
            if (got != n) return error.IoFailed;
            want += n;
        }
        if (want != size) return error.Refused;
        return data;
    }
};

// ---------------------------------------------------------------------------------------------
// The check of a built disk
// ---------------------------------------------------------------------------------------------

/// Reads the built disk at `disk_path` as ext4, from outside: it was unmounted cleanly, it
/// holds the marker of `content_hash`, and it holds none of `nix.identity_files`. It reads the
/// machine's own disk, whatever `Sys` the builder was given. Parses `ext4.Geo` once.
pub fn checkDisk(gpa: std.mem.Allocator, disk_path: [:0]const u8, content_hash: *const [nix.hash_hex_len]u8, report: *Report) Error!void {
    const fd = sys.open(disk_path, .read) catch return error.IoFailed;
    defer sys.close(fd);
    var disk = Ext4Disk.openClean(gpa, fd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound, error.TooLarge, error.Refused, error.IoFailed => {
            report.failure = .disk_unclean;
            return error.DiskRefused;
        },
    };
    defer disk.deinit(gpa);
    var marker_buf: [nix.marker_max]u8 = undefined;
    const marker = nix.markerPath(&marker_buf, content_hash);
    if (!try holdsFile(&disk, marker, report)) {
        report.failure = .disk_unfinished;
        report.refused = nix.guest_dir ++ "/built-<hash>";
        return error.DiskRefused;
    }
    for (nix.identity_files) |path| {
        if (try holdsFile(&disk, path, report)) {
            report.failure = .disk_identity;
            report.refused = path;
            return error.DiskRefused;
        }
    }
}

fn holdsFile(disk: *Ext4Disk, path: []const u8, report: *Report) Error!bool {
    return disk.hasRegularFile(path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // A disk that cannot be read to its end is not one to keep.
        error.NotFound, error.TooLarge, error.Refused, error.IoFailed => {
            report.failure = .disk_unclean;
            return error.DiskRefused;
        },
    };
}

// ---------------------------------------------------------------------------------------------
// Building
// ---------------------------------------------------------------------------------------------

/// What the build script prints when a stage fails (`nix.writeBuildScript`), and what puts
/// the script in the computer when it cannot (`helper_build.SshDeliver`).
pub const failed_at = "ravine-recipe: failed at stage ";

/// The end of the log at `path`, in `buf`; empty when it does not read.
pub fn readTail(s: *const Sys, path: [:0]const u8, buf: []u8) []const u8 {
    const fd = s.open(path, .read) catch return "";
    defer s.close(fd);
    const info = s.fstat(fd) catch return "";
    const n = s.preadFull(fd, buf, info.size -| buf.len) catch return "";
    return buf[0..n];
}

/// How much of a log's end is looked through for the stage a script failed at: a computer that
/// powers off says much after its script's last word.
const log_searched = 256 * 1024;

/// Reads into `report` the stage the build's script failed at, and the end of the build's log:
/// up to the line that says the stage, when one does.
fn readLog(cfg: *const Config, log_path: [:0]const u8, report: *Report) void {
    const gpa = std.heap.page_allocator;
    const buf = gpa.alloc(u8, log_searched) catch return;
    defer gpa.free(buf);
    const log = readTail(cfg.s, log_path, buf);
    const said = std.mem.lastIndexOf(u8, log, failed_at);
    const until = if (said) |at| (if (std.mem.indexOfScalarPos(u8, log, at, '\n')) |nl| nl + 1 else log.len) else log.len;
    const tail = log[until -| log_tail_max..until];
    @memcpy(report.log_tail_buf[0..tail.len], tail);
    report.log_tail_len = tail.len;
    const at = said orelse return;
    const rest = log[at + failed_at.len .. until];
    const end = std.mem.indexOfAny(u8, rest, " \n") orelse rest.len;
    const name = rest[0..@min(end, report.stage_buf.len)];
    @memcpy(report.stage_buf[0..name.len], name);
    report.stage_len = @intCast(name.len);
}

/// Makes sure the disk of `plan`'s recipe at `resolved` is kept for `plan`'s architecture,
/// building it when it is not. `report` says what a failure found.
pub fn ensureBuilt(gpa: std.mem.Allocator, cfg: *const Config, plan: *const preflight.Plan, resolved: *const nix.Resolved, report: *Report) Error!Entry {
    report.* = .{};
    const s = cfg.s;
    const pin = resolved.primaryPin() orelse return error.IoFailed;
    var lock = try nix.lockAlloc(gpa, plan.recipe, resolved);
    defer lock.deinit(gpa);
    const key: store.CacheKey = .{ .arch = plan.arch, .content_hash = lock.content_hash };
    const disk_bytes = std.math.mul(u64, plan.disk_mib, 1024 * 1024) catch return error.IoFailed;

    // A kept disk is found with no write at all.
    const disk_min = if (plan.recipe.computer.disk_mib == null) 0 else disk_bytes;
    if (try isPublished(cfg, gpa, &key, disk_min)) return .{ .key = key, .built = false };
    try ensureEntryDir(cfg, &key);

    var held = try takeLock(cfg, &key);
    defer held.release();
    // Another caller built it while this one waited.
    if (try isPublished(cfg, gpa, &key, disk_min)) return .{ .key = key, .built = false };
    if (stopped(cfg)) return error.Cancelled;

    var dir_buf: sys.PathBuf = undefined;
    const dir = try entryPath(&dir_buf, cfg, &key, "");
    var disk_buf: sys.PathBuf = undefined;
    const disk = try entryPath(&disk_buf, cfg, &key, store.disk_file);
    var tmp_buf: sys.PathBuf = undefined;
    const tmp = try entryPath(&tmp_buf, cfg, &key, store.disk_tmp_file);
    var log_buf: sys.PathBuf = undefined;
    const log_path = try entryPath(&log_buf, cfg, &key, log_file);

    // What a stopped build left goes, and so does a disk kept for another base system: with it
    // gone first, no `meta.json` written below ever names a disk it was not written for.
    try sweepEntry(cfg, gpa, &key);
    s.unlink(disk) catch return error.IoFailed;
    s.unlink(log_path) catch return error.IoFailed;
    s.flushDir(dir) catch return error.IoFailed;

    var base_buf: sys.PathBuf = undefined;
    const base = sys.pathZ(&base_buf, "{s}", .{cfg.base_disk_path}) catch return error.IoFailed;
    if (!store.nonEmptyFile(s, base)) return error.BaseMissing;

    // The flake, the lock and the script, kept beside the disk for whoever reads what was built.
    const flake = try nix.flakeAlloc(gpa, plan.recipe, resolved);
    defer gpa.free(flake);
    const script = nix.buildScriptAlloc(gpa, flake, resolved.nix_version, &lock.content_hash) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FlakeEndsScript, error.UntrustedNix => {
            report.failure = .script;
            return error.BuildFailed;
        },
    };
    defer gpa.free(script);
    s.writeFileAtomic(dir, flake_file, flake) catch return error.IoFailed;
    s.writeFileAtomic(dir, store.lock_file, lock.text) catch return error.IoFailed;
    s.writeFileAtomic(dir, script_file, script) catch return error.IoFailed;

    try copyFile(s, base, tmp, cfg.stopping);
    errdefer unlinkQuiet(s, tmp);
    // The script grows the file system to the disk it finds: the build has the room the
    // recipe asks for, and so does every computer made from the disk.
    try growTo(s, tmp, disk_bytes);

    const hosts = plan.build_hosts.slice();
    for (hosts) |host| {
        std.debug.assert(plan.build_hosts.contains(host));
        std.debug.assert(catalog.classifyHost(host) == .public);
    }
    const launch: BuildLaunch = .{
        .disk_path = tmp,
        .script = script,
        .allow_hosts = hosts,
        .cpus = cfg.build_cpus,
        .mem_mib = cfg.build_mem_mib,
        .log_path = log_path,
    };
    try runBuild(cfg, &launch, report);

    checkDisk(gpa, tmp, &lock.content_hash, report) catch |err| {
        // A script that failed powers its computer off as one that ended well does: what it
        // printed says at which stage.
        if (report.failure == .disk_unfinished) {
            readLog(cfg, log_path, report);
            if (report.stage_len != 0) {
                report.failure = .exited;
                report.refused = "";
                return error.BuildFailed;
            }
        }
        return err;
    };

    // Publish: what the disk was built from, then the disk itself, whole.
    const built = s.stat(tmp) catch return error.IoFailed;
    const meta = store.Meta.init(key, pin, cfg.base_id, built.size) catch return error.IoFailed;
    store.writeMeta(s, dir, &meta) catch return error.IoFailed;
    try flushFile(s, tmp);
    s.rename(tmp, disk) catch return error.IoFailed;
    s.flushDir(dir) catch return error.IoFailed;
    return .{ .key = key, .built = true };
}

/// Starts the build computer and waits for it to power off.
pub fn runBuild(cfg: *const Config, launch: *const BuildLaunch, report: *Report) Error!void {
    const s = cfg.s;
    const child = cfg.runner.spawn(launch) catch |err| switch (err) {
        error.RunnerFailed => {
            report.failure = .runner;
            readLog(cfg, launch.log_path, report);
            return error.BuildFailed;
        },
    };
    var reaped = false;
    defer if (!reaped) child.killAndWait();
    const start = s.awakeNs() catch return error.IoFailed;
    while (true) {
        switch (child.poll()) {
            .running => {},
            .exited_ok => {
                reaped = true;
                return;
            },
            .exited_failed => {
                reaped = true;
                report.failure = .exited;
                readLog(cfg, launch.log_path, report);
                return error.BuildFailed;
            },
        }
        if (stopped(cfg)) return error.Cancelled;
        const now = s.awakeNs() catch return error.IoFailed;
        if (now - start >= @as(u64, cfg.build_timeout_ms) * std.time.ns_per_ms) {
            report.failure = .timed_out;
            // Ended first: what the computer printed is in the log once it did.
            child.killAndWait();
            reaped = true;
            readLog(cfg, launch.log_path, report);
            return error.BuildTimedOut;
        }
        sys.sleepMs(@max(cfg.poll_ms, 1));
    }
}

/// The path of the kept disk of `key`.
pub fn diskPath(buf: *sys.PathBuf, cfg: *const Config, key: *const store.CacheKey) Error![:0]const u8 {
    return entryPath(buf, cfg, key, store.disk_file);
}

// ---------------------------------------------------------------------------------------------
// A computer made from a kept disk
// ---------------------------------------------------------------------------------------------

pub const token_len = 32;

/// What a computer is to be given.
pub const Asked = struct {
    disk_mib: u64,
    machine: machine.Machine,

    /// What `recipe` asks for.
    pub fn of(recipe: *const toml.Recipe) Asked {
        return .{ .disk_mib = preflight.diskBytes(recipe) / (1024 * 1024), .machine = preflight.machineOf(recipe) };
    }
};

/// What a computer was given.
pub const Stamped = struct {
    /// The token of the computer's own identity: 32 hex digits no other computer has.
    token: [token_len]u8,
    /// The size of the computer's disk, in bytes.
    disk_bytes: u64,
};

/// Makes the disk of a new computer in `computer_dir`, which is there and holds no disk, token or
/// machine config: a copy of the kept disk of `key`, as large as `asked` when the kept disk is
/// smaller, which its file system then grows to as the computer starts (`nix.writeBuildScript`),
/// the CPUs and the memory asked for (`machine`), and a new `fork.token`. Pins `computer_dir`
/// once via `O_DIRECTORY | O_NOFOLLOW` and delegates to `stampAt`.
pub fn stamp(gpa: std.mem.Allocator, cfg: *const Config, key: *const store.CacheKey, computer_dir: []const u8, asked: Asked) Error!Stamped {
    const s = cfg.s;
    if (!try isPublished(cfg, gpa, key, 0)) return error.NotBuilt;
    var dir_buf: sys.PathBuf = undefined;
    const computer = sys.pathZ(&dir_buf, "{s}", .{computer_dir}) catch return error.IoFailed;
    const dest_fd = s.openDir(computer) catch return error.IoFailed;
    defer s.close(dest_fd);
    return stampAt(gpa, cfg, key, dest_fd, asked);
}

/// `stamp` strictly relative to an already-open, pinned directory descriptor `dest_fd`.
/// Verifies `disk.raw`, `fork.token`, and `machine.json` are all absent via `fstatat(dest_fd, ...)`,
/// writes `machine.json` and `fork.token` exclusively relative to `dest_fd`, and publishes
/// `disk.raw` via non-overwriting `renamePreserveAt`. The token is durable before the disk
/// appears, and the disk appears whole.
pub fn stampAt(gpa: std.mem.Allocator, cfg: *const Config, key: *const store.CacheKey, dest_fd: sys.Fd, asked: Asked) Error!Stamped {
    const s = cfg.s;
    if (!try isPublished(cfg, gpa, key, 0)) return error.NotBuilt;

    for ([_][:0]const u8{ store.disk_file, fork_token_file, machine.file_name }) |existing| {
        if (s.statAt(dest_fd, existing)) |_| return error.AlreadyThere else |err| switch (err) {
            error.NotFound => {},
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
        }
    }

    var held = try takeLock(cfg, key);
    defer held.release();
    // The disk may have been removed for a build on another base while this call waited.
    if (!try isPublished(cfg, gpa, key, 0)) return error.NotBuilt;
    try sweepEntry(cfg, gpa, key);

    var entry_dir_buf: sys.PathBuf = undefined;
    const entry_dir = try entryPath(&entry_dir_buf, cfg, key, "");
    var disk_buf: sys.PathBuf = undefined;
    const disk = try entryPath(&disk_buf, cfg, key, store.disk_file);
    var name_buf: [64]u8 = undefined;
    const copy_name = s.uniqueName(&name_buf, stamp_prefix) catch return error.IoFailed;
    var copy_name_z_buf: sys.PathBuf = undefined;
    const copy_name_z = sys.pathZ(&copy_name_z_buf, "{s}", .{copy_name}) catch return error.IoFailed;
    var copy_buf: sys.PathBuf = undefined;
    const copy = try entryPath(&copy_buf, cfg, key, copy_name);

    try copyFile(s, disk, copy, cfg.stopping);
    errdefer unlinkQuiet(s, copy);
    const want = std.math.mul(u64, asked.disk_mib, 1024 * 1024) catch return error.IoFailed;
    try growTo(s, copy, want);
    try flushFile(s, copy);
    const info = s.stat(copy) catch return error.IoFailed;

    var disk_placed = false;
    var wrote_machine = false;
    errdefer if (!disk_placed and wrote_machine) s.unlinkAt(dest_fd, machine.file_name) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    machine.writeExclusiveAt(s, dest_fd, asked.machine) catch |err| return switch (err) {
        error.AlreadyExists => error.AlreadyThere,
        error.IoFailed => error.IoFailed,
    };
    wrote_machine = true;

    var raw: [token_len / 2]u8 = undefined;
    s.randomBytes(&raw) catch return error.IoFailed;
    const token = std.fmt.bytesToHex(raw, .lower);
    var wrote_token = false;
    errdefer if (!disk_placed and wrote_token) s.unlinkAt(dest_fd, fork_token_file) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    s.writeFileExclusiveAt(dest_fd, fork_token_file, &token) catch |err| return switch (err) {
        error.AlreadyExists => error.AlreadyThere,
        error.WriteFailed, error.NameTooLong => error.IoFailed,
    };
    wrote_token = true;

    const entry_fd = s.openDir(entry_dir) catch return error.IoFailed;
    defer s.close(entry_fd);
    s.renamePreserveAt(entry_fd, copy_name_z, dest_fd, store.disk_file) catch |err| return switch (err) {
        error.AlreadyExists => error.AlreadyThere,
        error.WriteFailed => error.IoFailed,
    };
    disk_placed = true;
    s.flushDirFd(dest_fd) catch return error.IoFailed;
    return .{ .token = token, .disk_bytes = info.size };
}
