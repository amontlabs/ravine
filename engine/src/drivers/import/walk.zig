//! The walk of what an import sends: the file or folder you chose, read on the Mac through one
//! directory descriptor pinned to it, filtered, bounded, and written as a tar archive
//! (`nothing-shared-from-your-device`, `files-cross-only-by-channel`).
//!
//! - The root is opened once by the path you gave, its links followed, since you named it. It
//!   must be a folder or a regular file on a local volume. Everything below it is reached only
//!   by `openat` and `fstatat` relative to an open directory, never following a link
//!   (`O_NOFOLLOW`, `AT_SYMLINK_NOFOLLOW`), and each entry opened must still be what `fstatat`
//!   classified: the same kind, device and inode, else the source changed and the walk ends. No
//!   path below the root is ever resolved again, and no folder on another device is entered.
//! - A link is sent as a link only when its text stays inside the root, read lexically from the
//!   link's folder; one that is absolute or climbs out is left behind, and its text with it.
//! - FIFOs, sockets and devices are left behind without being opened for reading, and so are
//!   AppleDouble files (`._name` starting with `00 05 16 07`). An entry the system will not let
//!   the walk read is left behind and counted.
//! - Env files (`.env`, `.envrc`, `.env.*`) and Git-ignored entries are left behind unless asked
//!   for; an ignored folder is not entered. On a volume that does not tell case apart, names and
//!   patterns are matched without regard to case.
//! - A file that changes while it is read (size, time, inode) ends the walk: what was sent is not
//!   a copy of any state the file was in.
//! - Git configs inside `.git` are sent without their credentials, and with their SSH remotes
//!   rewritten to HTTPS when asked (`remotes.zig`).
//! - Nothing found in the source is ever run: no git, no hooks, no filters.
//!
//! The walk runs twice: a plan that counts what would be sent under the bounds, and the stream,
//! which sends it, each file checked again as it is read.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const tar = @import("tar.zig");
const ignore = @import("ignore.zig");
const remotes = @import("remotes.zig");

const c = std.c;
const sys = io.sys;
const Writer = std.Io.Writer;
const Fd = sys.Fd;
const is_darwin = sys.is_darwin;
const is_linux = switch (builtin.os.tag) {
    .linux => true,
    else => false,
};

pub const Limits = struct {
    /// Files, folders and links sent, and names in one folder.
    entries: u32 = 200_000,
    bytes: u64 = 16 << 30,
    /// One path in the archive, `item/...`, and one link's text.
    path: u32 = 1024,
    /// Folders below the root.
    depth: u32 = 64,
    /// One file of patterns or one Git config read whole.
    ignore_file: u32 = 1 << 20,
};

/// What the Mac sent and what it left behind.
pub const Summary = struct {
    files: u32 = 0,
    dirs: u32 = 0,
    links: u32 = 0,
    bytes: u64 = 0,
    skipped_ignored: u32 = 0,
    skipped_env: u32 = 0,
    skipped_links_outside: u32 = 0,
    skipped_special: u32 = 0,
    skipped_unreadable: u32 = 0,
    /// `.git` folders, and `.git` files of worktrees and submodules, sent: each is a repository
    /// whose history goes whole.
    repositories: u16 = 0,
    ssh_remotes: u16 = 0,
    remotes_rewritten: u16 = 0,
    credentials_removed: u16 = 0,
    attempts: u8 = 0,
};

pub const Error = error{
    /// The root cannot be opened or is not a folder or a regular file on a local volume; a file
    /// of patterns cannot be read whole; an entry is not on this Mac (dataless).
    SourceUnreadable,
    TooLarge,
    SourceChanged,
    /// The root itself is left behind.
    NothingToImport,
    /// The teardown asked the walk to end.
    Stopping,
    OutOfMemory,
    /// The archive's reader failed: the session says why.
    WriteFailed,
};

/// Points where a test acts on the tree while the walk runs.
pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    /// After an entry is classified, before it is opened.
    before_open: ?*const fn (ctx: ?*anyopaque, dir: Fd, name: []const u8) void = null,
    /// After the first piece of a file is read.
    mid_read: ?*const fn (ctx: ?*anyopaque, dir: Fd, name: []const u8) void = null,
    /// Before each entry of the stream.
    between: ?*const fn (ctx: ?*anyopaque) void = null,
};

pub const Options = struct {
    include_ignored: bool = false,
    include_env: bool = false,
    https_remotes: bool = false,
    limits: Limits = .{},
    stopping: ?*const std.atomic.Value(bool) = null,
    /// The home whose global excludes are read (`~/.gitconfig`'s `core.excludesFile`, else
    /// `~/.config/git/ignore`); null reads none.
    home: ?[]const u8 = null,
    /// `$XDG_CONFIG_HOME`, when it is set.
    xdg_config_home: ?[]const u8 = null,
    hooks: Hooks = .{},
};

const Kind = enum { file, directory, symlink, other };

const Meta = struct {
    kind: Kind,
    dev: u64,
    ino: u64,
    mode: u32,
    size: u64,
    mtime_ns: i128,
    ctime_ns: i128,
    /// Its data is not on this Mac (an iCloud placeholder): reading it would fetch it.
    dataless: bool,

    fn sameFile(a: Meta, b: Meta) bool {
        return a.dev == b.dev and a.ino == b.ino and kindIndex(a.kind) == kindIndex(b.kind);
    }

    fn sameContent(a: Meta, b: Meta) bool {
        return a.sameFile(b) and a.size == b.size and a.mtime_ns == b.mtime_ns and a.ctime_ns == b.ctime_ns;
    }
};

fn kindIndex(k: Kind) u8 {
    return switch (k) {
        .file => 0,
        .directory => 1,
        .symlink => 2,
        .other => 3,
    };
}

fn isDirectory(k: Kind) bool {
    return switch (k) {
        .directory => true,
        .file, .symlink, .other => false,
    };
}

const sf_dataless: u32 = 0x40000000;

const StatError = error{ NotFound, AccessDenied, Failed };

fn kindOf(mode: u32) Kind {
    return switch (mode & c.S.IFMT) {
        c.S.IFREG => .file,
        c.S.IFDIR => .directory,
        c.S.IFLNK => .symlink,
        else => .other,
    };
}

fn statError(e: c.E) StatError {
    return switch (e) {
        .NOENT, .NOTDIR => error.NotFound,
        .ACCES, .PERM => error.AccessDenied,
        else => error.Failed,
    };
}

/// What `name` under `dir` is, without following a link; `dir` itself when `name` is null.
fn statAt(dir: Fd, name: ?[*:0]const u8) StatError!Meta {
    if (is_linux) {
        const linux = std.os.linux;
        const want: linux.STATX = .{ .TYPE = true, .MODE = true, .INO = true, .SIZE = true, .MTIME = true, .CTIME = true };
        const flags: u32 = if (name == null) linux.AT.SYMLINK_NOFOLLOW | linux.AT.EMPTY_PATH else linux.AT.SYMLINK_NOFOLLOW;
        var stx: linux.Statx = undefined;
        if (c.statx(dir, name orelse "", flags, want, &stx) != 0) return statError(c.errno(@as(c_int, -1)));
        const got = stx.mask;
        if (!(got.TYPE and got.MODE and got.INO and got.SIZE and got.MTIME and got.CTIME)) return error.Failed;
        return .{
            .kind = kindOf(stx.mode),
            .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor,
            .ino = stx.ino,
            .mode = stx.mode & 0o7777,
            .size = stx.size,
            .mtime_ns = @as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec,
            .ctime_ns = @as(i128, stx.ctime.sec) * std.time.ns_per_s + stx.ctime.nsec,
            .dataless = false,
        };
    }
    var st: c.Stat = undefined;
    const rc = if (name) |n| c.fstatat(dir, n, &st, c.AT.SYMLINK_NOFOLLOW) else c.fstat(dir, &st);
    if (rc != 0) return statError(c.errno(rc));
    const m = st.mtime();
    const ct = st.ctime();
    return .{
        .kind = kindOf(@intCast(st.mode)),
        .dev = @intCast(@as(i128, st.dev) & 0xffff_ffff_ffff_ffff),
        .ino = @intCast(st.ino),
        .mode = @as(u32, @intCast(st.mode)) & 0o7777,
        .size = std.math.cast(u64, st.size) orelse return error.Failed,
        .mtime_ns = @as(i128, m.sec) * std.time.ns_per_s + m.nsec,
        .ctime_ns = @as(i128, ct.sec) * std.time.ns_per_s + ct.nsec,
        .dataless = if (is_darwin) st.flags & sf_dataless != 0 else false,
    };
}

const OpenError = error{ AccessDenied, Changed, Failed };

const Opening = enum { directory, file };

/// Opens `name` under `dir`, never following a link, never waiting on a FIFO.
fn openAt(dir: Fd, name: [*:0]const u8, what: Opening) OpenError!Fd {
    var flags: c.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true };
    flags.DIRECTORY = switch (what) {
        .directory => true,
        .file => false,
    };
    while (true) {
        const fd = c.openat(dir, name, flags);
        if (fd >= 0) return fd;
        switch (c.errno(fd)) {
            .INTR => continue,
            .ACCES, .PERM => return error.AccessDenied,
            .NOENT, .LOOP, .NOTDIR, .MLINK, .NXIO => return error.Changed,
            else => return error.Failed,
        }
    }
}

/// Whether the volume of `fd` tells names apart only by case: macOS's default volumes.
pub fn caseInsensitive(fd: Fd) bool {
    if (!is_darwin) return false;
    const pc_case_sensitive: c_int = 11;
    // A volume that will not say is read as one that does not tell case apart: it filters more.
    return fpathconf(fd, pc_case_sensitive) != 1;
}

extern "c" fn fpathconf(fd: c_int, name: c_int) c_long;

const Statfs = extern struct {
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
const mnt_local: u32 = 0x00001000;
const fstatfs_name = switch (builtin.cpu.arch) {
    .x86_64 => "fstatfs$INODE64",
    else => "fstatfs",
};

/// Whether `fd` is on a volume of this Mac: not a network share.
fn onLocalVolume(fd: Fd) bool {
    if (!is_darwin) return true;
    const f = @extern(*const fn (c_int, *Statfs) callconv(.c) c_int, .{ .name = fstatfs_name });
    var st: Statfs = undefined;
    if (f(fd, &st) != 0) return false;
    return st.flags & mnt_local != 0;
}

extern "c" fn setiopolicy_np(iotype: c_int, scope: c_int, policy: c_int) c_int;
extern "c" fn getiopolicy_np(iotype: c_int, scope: c_int) c_int;

/// Keeps the calling thread from fetching a file that is not on this Mac when it reads it: such
/// a read fails, so the walk never pulls an iCloud placeholder's data down.
pub const NoMaterialize = struct {
    old: c_int,

    const iopol_type_vfs_materialize_dataless_files: c_int = 3;
    const iopol_scope_thread: c_int = 1;
    const iopol_materialize_dataless_files_off: c_int = 1;

    pub fn set() NoMaterialize {
        if (!is_darwin) return .{ .old = -1 };
        const old = getiopolicy_np(iopol_type_vfs_materialize_dataless_files, iopol_scope_thread);
        _ = setiopolicy_np(iopol_type_vfs_materialize_dataless_files, iopol_scope_thread, iopol_materialize_dataless_files_off);
        return .{ .old = old };
    }

    pub fn restore(p: NoMaterialize) void {
        if (!is_darwin or p.old < 0) return;
        _ = setiopolicy_np(iopol_type_vfs_materialize_dataless_files, iopol_scope_thread, p.old);
    }
};

/// Whether `name` is an env file's: `.env`, `.envrc`, or `.env.` and more.
pub fn isEnvName(name: []const u8, fold: bool) bool {
    var buf: [8]u8 = undefined;
    const head_len = @min(name.len, buf.len);
    for (name[0..head_len], 0..) |ch, i| buf[i] = if (fold) std.ascii.toLower(ch) else ch;
    const head = buf[0..head_len];
    if (name.len == 4 and std.mem.eql(u8, head, ".env")) return true;
    if (name.len == 6 and std.mem.eql(u8, head, ".envrc")) return true;
    return name.len > 5 and std.mem.eql(u8, head[0..5], ".env.");
}

fn sameName(a: []const u8, b: []const u8, fold: bool) bool {
    return if (fold) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

const apple_double_magic = [4]u8{ 0x00, 0x05, 0x16, 0x07 };

/// A file of patterns, with the folder it applies from.
const PatternFile = struct { base: []u8, bytes: []u8 };

/// The root, opened once, and what the walk takes from above it.
pub const Root = struct {
    gpa: std.mem.Allocator,
    fd: Fd,
    meta: Meta,
    /// The last component of the path given: what the env rule reads.
    name: []u8,
    fold: bool,
    /// The root's path from the top of the repository that holds it ("" when it is the top or
    /// in none), and the files of patterns from that top down to the root's folder.
    prefix: []u8,
    above: []PatternFile,
    /// The user's global excludes, read as patterns only.
    global_bytes: ?[]u8,
    global: std.ArrayList(ignore.Pattern) = .empty,

    /// Opens `source`, an absolute path, and reads what the walk needs from outside it.
    pub fn open(gpa: std.mem.Allocator, source: []const u8, opts: *const Options) Error!Root {
        var buf: sys.PathBuf = undefined;
        const z = sys.pathZ(&buf, "{s}", .{source}) catch return error.SourceUnreadable;
        if (source.len == 0 or source[0] != '/') return error.SourceUnreadable;
        const fd = while (true) {
            const rc = c.open(z.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true });
            if (rc >= 0) break rc;
            switch (c.errno(rc)) {
                .INTR => continue,
                else => return error.SourceUnreadable,
            }
        };
        errdefer sys.close(fd);
        const meta = statAt(fd, null) catch return error.SourceUnreadable;
        switch (meta.kind) {
            .file, .directory => {},
            .symlink, .other => return error.SourceUnreadable,
        }
        if (meta.dataless or !onLocalVolume(fd)) return error.SourceUnreadable;
        var trimmed = source;
        while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
        const base = std.fs.path.basenamePosix(trimmed);
        const name = try gpa.dupe(u8, base);
        errdefer gpa.free(name);
        var root: Root = .{
            .gpa = gpa,
            .fd = fd,
            .meta = meta,
            .name = name,
            .fold = caseInsensitive(fd),
            .prefix = &.{},
            .above = &.{},
            .global_bytes = null,
        };
        errdefer root.freeContext();
        if (isDirectory(meta.kind)) {
            root.global_bytes = try readGlobalExcludes(gpa, opts);
            if (root.global_bytes) |g| ignore.parse(gpa, &root.global, "", g) catch |err| switch (err) {
                error.TooComplex => return error.SourceUnreadable,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (!hasEntry(fd, ".git")) try root.findRepository(opts);
        }
        return root;
    }

    pub fn close(r: *Root) void {
        r.freeContext();
        r.gpa.free(r.name);
        sys.close(r.fd);
    }

    fn freeContext(r: *Root) void {
        for (r.above) |f| {
            r.gpa.free(f.base);
            r.gpa.free(f.bytes);
        }
        r.gpa.free(r.above);
        r.above = &.{};
        r.gpa.free(r.prefix);
        r.prefix = &.{};
        r.global.deinit(r.gpa);
        r.global = .empty;
        if (r.global_bytes) |g| r.gpa.free(g);
        r.global_bytes = null;
    }

    /// Looks up through the physical parents of the root, device and inode, for the top of a
    /// repository that holds it; reads its `info/exclude` and each `.gitignore` from there down
    /// to the root's folder.
    fn findRepository(r: *Root, opts: *const Options) Error!void {
        const gpa = r.gpa;
        const Level = struct { fd: Fd, name: []u8 };
        var levels: std.ArrayList(Level) = .empty;
        defer {
            for (levels.items) |l| {
                sys.close(l.fd);
                gpa.free(l.name);
            }
            levels.deinit(gpa);
        }
        var cur_fd = r.fd;
        var cur = r.meta;
        var found = false;
        while (levels.items.len < opts.limits.depth) {
            const parent = openAt(cur_fd, "..", .directory) catch break;
            const pm = statAt(parent, null) catch {
                sys.close(parent);
                break;
            };
            if ((pm.dev == cur.dev and pm.ino == cur.ino) or pm.dev != r.meta.dev) {
                sys.close(parent);
                break;
            }
            const name = nameOf(gpa, parent, cur, opts.limits.entries) catch |err| {
                sys.close(parent);
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.NotThere => break,
                }
            };
            levels.append(gpa, .{ .fd = parent, .name = name }) catch |err| {
                sys.close(parent);
                gpa.free(name);
                return err;
            };
            if (hasEntry(parent, ".git")) {
                found = true;
                break;
            }
            cur_fd = parent;
            cur = pm;
        }
        if (!found) return;
        const n = levels.items.len;
        // The root's path from the top: the names from the top down.
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(gpa);
        var i = n;
        while (i > 0) {
            i -= 1;
            if (prefix.items.len > 0) try prefix.append(gpa, '/');
            try prefix.appendSlice(gpa, levels.items[i].name);
        }
        var files: std.ArrayList(PatternFile) = .empty;
        errdefer {
            for (files.items) |f| {
                gpa.free(f.base);
                gpa.free(f.bytes);
            }
            files.deinit(gpa);
        }
        const top = levels.items[n - 1].fd;
        if (try readInfoExclude(gpa, top, opts.limits.ignore_file)) |bytes| {
            errdefer gpa.free(bytes);
            try files.append(gpa, .{ .base = try gpa.dupe(u8, ""), .bytes = bytes });
        }
        // From the top (the last level) down to the root's folder (the first).
        var base_len: usize = 0;
        i = n;
        while (i > 0) {
            i -= 1;
            const dir_fd = levels.items[i].fd;
            if (try readPatternFile(gpa, dir_fd, ".gitignore", opts.limits.ignore_file)) |bytes| {
                errdefer gpa.free(bytes);
                try files.append(gpa, .{ .base = try gpa.dupe(u8, prefix.items[0..base_len]), .bytes = bytes });
            }
            // The next folder down is named by this level's child.
            const child = levels.items[i].name;
            base_len = if (base_len == 0) child.len else base_len + 1 + child.len;
        }
        r.prefix = try prefix.toOwnedSlice(gpa);
        r.above = try files.toOwnedSlice(gpa);
    }
};

/// The name under which `parent` holds the file `child` is, found by device and inode.
fn nameOf(gpa: std.mem.Allocator, parent: Fd, child: Meta, max: u32) error{ OutOfMemory, NotThere }![]u8 {
    const names = listNames(gpa, parent, max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SourceUnreadable, error.TooLarge, error.SourceChanged, error.NothingToImport, error.Stopping, error.WriteFailed => return error.NotThere,
    };
    defer freeNames(gpa, names);
    var zb: [1024]u8 = undefined;
    for (names) |name| {
        const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{name}, 0) catch continue;
        const m = statAt(parent, z.ptr) catch continue;
        if (m.dev == child.dev and m.ino == child.ino) return gpa.dupe(u8, name);
    }
    return error.NotThere;
}

/// Whether `dir` holds an entry `name`, of any kind.
fn hasEntry(dir: Fd, name: [*:0]const u8) bool {
    _ = statAt(dir, name) catch return false;
    return true;
}

/// The bytes of the regular file `name` under `dir`, read whole; null when there is none, or
/// when it is a link, which Git does not follow for a file of patterns. One that cannot be read
/// whole fails: the walk never goes on without its patterns.
fn readPatternFile(gpa: std.mem.Allocator, dir: Fd, name: [*:0]const u8, max: u32) Error!?[]u8 {
    const m = statAt(dir, name) catch |err| switch (err) {
        error.NotFound => return null,
        error.AccessDenied, error.Failed => return error.SourceUnreadable,
    };
    switch (m.kind) {
        .file => {},
        .symlink, .directory, .other => return null,
    }
    if (m.dataless or m.size > max) return error.SourceUnreadable;
    const fd = openAt(dir, name, .file) catch return error.SourceUnreadable;
    defer sys.close(fd);
    const now = statAt(fd, null) catch return error.SourceUnreadable;
    if (!now.sameFile(m)) return error.SourceChanged;
    return readWhole(gpa, fd, now, max) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SourceChanged => error.SourceChanged,
        error.Unreadable => error.SourceUnreadable,
    };
}

/// `.git/info/exclude` under `top`, through folders opened without following a link.
fn readInfoExclude(gpa: std.mem.Allocator, top: Fd, max: u32) Error!?[]u8 {
    const git = openAt(top, ".git", .directory) catch |err| switch (err) {
        // A `.git` file (a worktree's or a submodule's) points elsewhere by a path: not read.
        error.Changed => return null,
        error.AccessDenied, error.Failed => return error.SourceUnreadable,
    };
    defer sys.close(git);
    const info = openAt(git, "info", .directory) catch |err| switch (err) {
        error.Changed => return null,
        error.AccessDenied, error.Failed => return error.SourceUnreadable,
    };
    defer sys.close(info);
    return readPatternFile(gpa, info, "exclude", max);
}

/// All of the file open on `fd`, which `m` describes; it must not change while it is read.
fn readWhole(gpa: std.mem.Allocator, fd: Fd, m: Meta, max: u32) error{ OutOfMemory, SourceChanged, Unreadable }![]u8 {
    if (m.size > max) return error.Unreadable;
    const bytes = try gpa.alloc(u8, @intCast(m.size));
    errdefer gpa.free(bytes);
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.pread(fd, bytes[off..].ptr, bytes.len - off, @intCast(off));
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            else => return error.Unreadable,
        };
        if (n == 0) return error.SourceChanged;
        off += @intCast(n);
    }
    var one: [1]u8 = undefined;
    const extra = c.pread(fd, &one, 1, @intCast(off));
    if (extra != 0) return if (extra > 0) error.SourceChanged else error.Unreadable;
    const after = statAt(fd, null) catch return error.Unreadable;
    if (!after.sameContent(m)) return error.SourceChanged;
    return bytes;
}

/// The user's global excludes, as Git finds them: `core.excludesFile` of `~/.gitconfig` when it
/// is a plain path, else `$XDG_CONFIG_HOME/git/ignore` or `~/.config/git/ignore`. Only patterns
/// are read from them; a file there that cannot be read whole fails the walk.
fn readGlobalExcludes(gpa: std.mem.Allocator, opts: *const Options) Error!?[]u8 {
    const home = opts.home orelse return null;
    const max = opts.limits.ignore_file;
    var path_buf: sys.PathBuf = undefined;
    const gitconfig = sys.pathZ(&path_buf, "{s}/.gitconfig", .{home}) catch return error.SourceUnreadable;
    var chosen: ?[:0]const u8 = null;
    var chosen_buf: sys.PathBuf = undefined;
    if (try readUserFile(gpa, gitconfig, max)) |cfg| {
        defer gpa.free(cfg);
        if (try remotes.find(gpa, cfg, "core", "excludesfile")) |v| {
            defer gpa.free(v);
            if (v.len > 0 and v[0] == '/') {
                chosen = sys.pathZ(&chosen_buf, "{s}", .{v}) catch return error.SourceUnreadable;
            } else if (std.mem.startsWith(u8, v, "~/")) {
                chosen = sys.pathZ(&chosen_buf, "{s}{s}", .{ home, v[1..] }) catch return error.SourceUnreadable;
            }
        }
    }
    const path = chosen orelse blk: {
        if (opts.xdg_config_home) |x| if (x.len > 0 and x[0] == '/') {
            break :blk sys.pathZ(&chosen_buf, "{s}/git/ignore", .{x}) catch return error.SourceUnreadable;
        };
        break :blk sys.pathZ(&chosen_buf, "{s}/.config/git/ignore", .{home}) catch return error.SourceUnreadable;
    };
    return readUserFile(gpa, path, max);
}

/// A file of the user's own settings, its links followed: null when it is not there.
fn readUserFile(gpa: std.mem.Allocator, path: [:0]const u8, max: u32) Error!?[]u8 {
    const fd = while (true) {
        const rc = c.open(path.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true });
        if (rc >= 0) break rc;
        switch (c.errno(rc)) {
            .INTR => continue,
            .NOENT, .NOTDIR => return null,
            else => return error.SourceUnreadable,
        }
    };
    defer sys.close(fd);
    const m = statAt(fd, null) catch return error.SourceUnreadable;
    switch (m.kind) {
        .file => {},
        .directory, .symlink, .other => return error.SourceUnreadable,
    }
    if (m.dataless) return error.SourceUnreadable;
    return readWhole(gpa, fd, m, max) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SourceChanged, error.Unreadable => error.SourceUnreadable,
    };
}

/// The names in the folder open on `fd`, sorted bytewise.
fn listNames(gpa: std.mem.Allocator, fd: Fd, max: u32) Error![][]u8 {
    const d = c.dup(fd);
    if (d < 0) return error.SourceUnreadable;
    const dir = c.fdopendir(d) orelse {
        sys.close(d);
        return error.SourceUnreadable;
    };
    defer _ = c.closedir(dir);
    // The copy shares its offset with `fd`: the listing starts at the beginning however often
    // the folder was read before.
    c.rewinddir(dir);
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (true) {
        // `readdir` returns null both at the end and on a failure; only errno tells them apart.
        c._errno().* = 0;
        const entry = c.readdir(dir) orelse {
            if (c._errno().* != 0) return error.SourceUnreadable;
            break;
        };
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        // A name never holds a slash: one that does is no name this walk can trust.
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return error.SourceUnreadable;
        if (names.items.len >= max) return error.TooLarge;
        const copy = try gpa.dupe(u8, name);
        names.append(gpa, copy) catch |err| {
            gpa.free(copy);
            return err;
        };
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return names.toOwnedSlice(gpa);
}

fn freeNames(gpa: std.mem.Allocator, names: [][]u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

/// Whether a link whose folder lies `depth` folders below the root, with text `text`, reaches
/// outside the root, read lexically.
pub fn linkLeaves(depth: usize, text: []const u8) bool {
    if (text.len == 0 or text[0] == '/') return true;
    var d = depth;
    var it = std.mem.splitScalar(u8, text, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (d == 0) return true;
            d -= 1;
        } else {
            d += 1;
        }
    }
    return false;
}

/// Where a folder sits with regard to a `.git` folder: what its `config` files are.
const Git = enum {
    none,
    /// The `.git` folder itself: its `config` is a repository's.
    top,
    /// Below `.git/modules`: each `config` is a submodule's.
    modules,
    inner,

    fn child(g: Git, name: []const u8, fold: bool) Git {
        return switch (g) {
            .none => if (sameName(name, ".git", fold)) .top else .none,
            .top => if (sameName(name, "modules", fold)) .modules else .inner,
            .modules => .modules,
            .inner => .inner,
        };
    }

    fn outside(g: Git) bool {
        return switch (g) {
            .none => true,
            .top, .modules, .inner => false,
        };
    }

    fn holdsConfig(g: Git) bool {
        return switch (g) {
            .top, .modules => true,
            .none, .inner => false,
        };
    }
};

const Mode = enum { plan, stream };

/// What the plan found: what the stream will send at most.
pub const Plan = struct { entries: u64, bytes: u64, summary: Summary };

const Walker = struct {
    gpa: std.mem.Allocator,
    opts: *const Options,
    root: *const Root,
    mode: Mode,
    out: ?*Writer,
    summary: Summary = .{},
    entries: u64 = 0,
    /// Where the stream says how far it went.
    progress: ?*Progress = null,
    /// `item/...`: the path in the archive.
    path: std.ArrayList(u8) = .empty,
    /// The root's prefix then the path below the root: the path from the outermost top.
    full: std.ArrayList(u8) = .empty,
    set: ignore.Set,
    /// Where the paths of the repository in force start in `full`, and its first pattern.
    scope_offset: usize = 0,
    scope_first: usize = 0,

    fn deinit(w: *Walker) void {
        w.path.deinit(w.gpa);
        w.full.deinit(w.gpa);
        w.set.deinit();
    }

    fn checkStop(w: *Walker) Error!void {
        if (w.opts.stopping) |s| if (s.load(.acquire)) return error.Stopping;
    }

    fn ignored(w: *Walker, rel: []const u8, is_dir: bool) bool {
        const fold = w.root.fold;
        return w.set.decide(w.scope_first, rel, is_dir, fold) orelse ignore.decideIn(w.root.global.items, rel, is_dir, fold) orelse false;
    }

    /// Counts one more entry sent, and checks the bounds.
    fn count(w: *Walker, size: u64) Error!void {
        w.entries += 1;
        if (w.entries > w.opts.limits.entries) return error.TooLarge;
        const total = std.math.add(u64, w.summary.bytes, size) catch return error.TooLarge;
        if (total > w.opts.limits.bytes) return error.TooLarge;
        w.summary.bytes = total;
        if (w.path.items.len > w.opts.limits.path) return error.TooLarge;
    }

    fn header(w: *Walker, e: tar.Entry) Error!void {
        const out = w.out orelse return;
        tar.writeHeader(out, e) catch return error.WriteFailed;
    }

    fn data(w: *Walker, bytes: []const u8) Error!void {
        const out = w.out orelse return;
        out.writeAll(bytes) catch return error.WriteFailed;
    }

    fn pad(w: *Walker, size: u64) Error!void {
        const out = w.out orelse return;
        tar.pad(out, size) catch return error.WriteFailed;
    }

    fn mtimeOf(m: Meta) i64 {
        return std.math.cast(i64, @divFloor(m.mtime_ns, std.time.ns_per_s)) orelse 0;
    }

    fn run(w: *Walker) Error!void {
        const root = w.root;
        if (!w.opts.include_env and isEnvName(root.name, root.fold)) return error.NothingToImport;
        try w.path.appendSlice(w.gpa, "item");
        try w.full.appendSlice(w.gpa, root.prefix);
        for (root.above) |f| w.set.push(f.base, f.bytes) catch |err| switch (err) {
            error.TooComplex => return error.SourceUnreadable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        switch (root.meta.kind) {
            .directory => {
                try w.count(0);
                w.summary.dirs += 1;
                try w.header(.{ .path = "item", .kind = .directory, .mode = root.meta.mode, .mtime = mtimeOf(root.meta) });
                const is_git = sameName(root.name, ".git", root.fold);
                const git: Git = if (is_git) .top else .none;
                if (is_git) w.summary.repositories +|= 1;
                try w.walkDir(root.fd, 0, git);
            },
            .file => try w.sendFile(root.fd, root.meta, null, "item", .none),
            .symlink, .other => return error.SourceUnreadable,
        }
        if (w.progress) |p| {
            p.summary = w.summary;
            p.ended = true;
        }
        if (w.out) |out| tar.finish(out) catch return error.WriteFailed;
    }

    fn walkDir(w: *Walker, fd: Fd, depth: u32, git: Git) Error!void {
        const set_mark = w.set.mark();
        defer w.set.popTo(set_mark);
        const saved_offset = w.scope_offset;
        const saved_first = w.scope_first;
        defer {
            w.scope_offset = saved_offset;
            w.scope_first = saved_first;
        }
        if (git.outside()) {
            // The top of a repository starts a scope of its own; above the root, `Root` read it.
            if (hasEntry(fd, ".git")) {
                w.scope_offset = if (w.full.items.len == 0) 0 else w.full.items.len + 1;
                w.scope_first = w.set.patterns.items.len;
                if (try readInfoExclude(w.gpa, fd, w.opts.limits.ignore_file)) |bytes| {
                    defer w.gpa.free(bytes);
                    try w.push("", bytes);
                }
            }
            if (try readPatternFile(w.gpa, fd, ".gitignore", w.opts.limits.ignore_file)) |bytes| {
                defer w.gpa.free(bytes);
                const base = if (w.full.items.len > w.scope_offset) w.full.items[w.scope_offset..] else "";
                try w.push(base, bytes);
            }
        }
        const names = try listNames(w.gpa, fd, w.opts.limits.entries);
        defer freeNames(w.gpa, names);
        for (names) |name| try w.entry(fd, name, depth, git);
    }

    fn push(w: *Walker, base: []const u8, bytes: []const u8) Error!void {
        w.set.push(base, bytes) catch |err| switch (err) {
            error.TooComplex => return error.SourceUnreadable,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn entry(w: *Walker, dir: Fd, name: []const u8, depth: u32, git: Git) Error!void {
        try w.checkStop();
        switch (w.mode) {
            .stream => if (w.opts.hooks.between) |h| h(w.opts.hooks.ctx),
            .plan => {},
        }
        const fold = w.root.fold;
        if (!w.opts.include_env and isEnvName(name, fold)) {
            w.summary.skipped_env += 1;
            return;
        }
        var zb: [1024]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{name}, 0) catch return error.TooLarge;
        const meta = statAt(dir, z.ptr) catch |err| switch (err) {
            error.NotFound => return error.SourceChanged,
            error.AccessDenied => {
                w.summary.skipped_unreadable += 1;
                return;
            },
            error.Failed => return error.SourceUnreadable,
        };
        if (meta.dataless) return error.SourceUnreadable;
        const path_mark = w.path.items.len;
        const full_mark = w.full.items.len;
        defer {
            w.path.shrinkRetainingCapacity(path_mark);
            w.full.shrinkRetainingCapacity(full_mark);
        }
        try w.path.append(w.gpa, '/');
        try w.path.appendSlice(w.gpa, name);
        if (w.full.items.len > 0) try w.full.append(w.gpa, '/');
        try w.full.appendSlice(w.gpa, name);
        if (git.outside() and !sameName(name, ".git", fold) and !w.opts.include_ignored) {
            if (w.ignored(w.full.items[w.scope_offset..], isDirectory(meta.kind))) {
                w.summary.skipped_ignored += 1;
                return;
            }
        }
        switch (meta.kind) {
            .directory => {
                if (meta.dev != w.root.meta.dev) {
                    w.summary.skipped_special += 1;
                    return;
                }
                if (depth + 1 > w.opts.limits.depth) return error.TooLarge;
                if (w.opts.hooks.before_open) |h| h(w.opts.hooks.ctx, dir, name);
                const sub = openAt(dir, z.ptr, .directory) catch |err| switch (err) {
                    error.AccessDenied => {
                        w.summary.skipped_unreadable += 1;
                        return;
                    },
                    error.Changed => return error.SourceChanged,
                    error.Failed => return error.SourceUnreadable,
                };
                defer sys.close(sub);
                const now = statAt(sub, null) catch return error.SourceUnreadable;
                if (!now.sameFile(meta)) return error.SourceChanged;
                try w.count(0);
                w.summary.dirs += 1;
                if (git.outside() and sameName(name, ".git", fold)) w.summary.repositories +|= 1;
                try w.header(.{ .path = w.path.items, .kind = .directory, .mode = now.mode, .mtime = mtimeOf(now) });
                try w.walkDir(sub, depth + 1, git.child(name, fold));
            },
            .file => try w.sendFile(dir, meta, z, name, git),
            .symlink => {
                var lb: [4096]u8 = undefined;
                const cap = @min(lb.len, @as(usize, w.opts.limits.path) + 1);
                const n = c.readlinkat(dir, z.ptr, &lb, cap);
                if (n < 0) switch (c.errno(n)) {
                    .ACCES, .PERM => {
                        w.summary.skipped_unreadable += 1;
                        return;
                    },
                    .NOENT, .INVAL => return error.SourceChanged,
                    else => return error.SourceUnreadable,
                };
                const len: usize = @intCast(n);
                if (len >= cap) return error.TooLarge;
                const text = lb[0..len];
                if (linkLeaves(depth, text)) {
                    w.summary.skipped_links_outside += 1;
                    return;
                }
                try w.count(0);
                w.summary.links += 1;
                try w.header(.{ .path = w.path.items, .kind = .symlink, .mode = 0o777, .mtime = mtimeOf(meta), .link = text });
            },
            .other => w.summary.skipped_special += 1,
        }
    }

    /// Sends a regular file: `z` named under `dir`, or `dir` itself, open, when `z` is null.
    fn sendFile(w: *Walker, dir: Fd, meta: Meta, z: ?[:0]const u8, name: []const u8, git: Git) Error!void {
        switch (w.mode) {
            .plan => {
                try w.count(meta.size);
                w.summary.files += 1;
                if (z != null and git.outside() and sameName(name, ".git", w.root.fold)) w.summary.repositories +|= 1;
                return;
            },
            .stream => {},
        }
        var opened: ?Fd = null;
        defer if (opened) |fd| sys.close(fd);
        const fd = if (z) |zn| blk: {
            if (w.opts.hooks.before_open) |h| h(w.opts.hooks.ctx, dir, name);
            const fd = openAt(dir, zn.ptr, .file) catch |err| switch (err) {
                error.AccessDenied => {
                    w.summary.skipped_unreadable += 1;
                    return;
                },
                error.Changed => return error.SourceChanged,
                error.Failed => return error.SourceUnreadable,
            };
            opened = fd;
            break :blk fd;
        } else dir;
        const before = statAt(fd, null) catch return error.SourceUnreadable;
        if (!before.sameFile(meta)) return error.SourceChanged;
        if (before.dataless) return error.SourceUnreadable;
        if (z != null and std.mem.startsWith(u8, name, "._") and before.size >= 4) {
            var head: [4]u8 = undefined;
            const n = c.pread(fd, &head, 4, 0);
            if (n < 0) return error.SourceUnreadable;
            if (n == 4 and std.mem.eql(u8, &head, &apple_double_magic)) {
                w.summary.skipped_special += 1;
                return;
            }
        }
        if (z != null and git.holdsConfig() and sameName(name, "config", w.root.fold)) {
            const bytes = readWhole(w.gpa, fd, before, w.opts.limits.ignore_file) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.SourceChanged => return error.SourceChanged,
                error.Unreadable => return error.SourceUnreadable,
            };
            defer w.gpa.free(bytes);
            const scanned = try remotes.scan(w.gpa, bytes, .{ .https_remotes = w.opts.https_remotes });
            defer w.gpa.free(scanned.text);
            w.summary.ssh_remotes +|= scanned.ssh_remotes;
            w.summary.remotes_rewritten +|= scanned.remotes_rewritten;
            w.summary.credentials_removed +|= scanned.credentials_removed;
            try w.count(scanned.text.len);
            w.summary.files += 1;
            try w.header(.{ .path = w.path.items, .kind = .file, .mode = before.mode, .mtime = mtimeOf(before), .size = scanned.text.len });
            try w.data(scanned.text);
            try w.pad(scanned.text.len);
            return;
        }
        try w.count(before.size);
        w.summary.files += 1;
        if (z != null and git.outside() and sameName(name, ".git", w.root.fold)) w.summary.repositories +|= 1;
        try w.header(.{ .path = w.path.items, .kind = .file, .mode = before.mode, .mtime = mtimeOf(before), .size = before.size });
        var buf: [64 * 1024]u8 = undefined;
        var off: u64 = 0;
        var first = true;
        while (off < before.size) {
            try w.checkStop();
            const want: usize = @intCast(@min(@as(u64, buf.len), before.size - off));
            const n = c.pread(fd, &buf, want, @intCast(off));
            if (n < 0) switch (c.errno(n)) {
                .INTR => continue,
                else => return error.SourceUnreadable,
            };
            if (n == 0) return error.SourceChanged;
            const got: usize = @intCast(n);
            try w.data(buf[0..got]);
            off += got;
            if (first) {
                first = false;
                if (w.opts.hooks.mid_read) |h| h(w.opts.hooks.ctx, dir, name);
            }
        }
        var one: [1]u8 = undefined;
        const extra = c.pread(fd, &one, 1, @intCast(off));
        if (extra > 0) return error.SourceChanged;
        if (extra < 0) return error.SourceUnreadable;
        const after = statAt(fd, null) catch return error.SourceUnreadable;
        if (!after.sameContent(before)) return error.SourceChanged;
        try w.pad(before.size);
    }
};

/// Counts what the stream would send, under the bounds: stat only, nothing read but the files of
/// patterns.
pub fn plan(gpa: std.mem.Allocator, root: *const Root, opts: *const Options) Error!Plan {
    var w: Walker = .{ .gpa = gpa, .opts = opts, .root = root, .mode = .plan, .out = null, .set = ignore.Set.init(gpa) };
    defer w.deinit();
    try w.run();
    return .{ .entries = w.entries, .bytes = w.summary.bytes, .summary = w.summary };
}

/// How far a stream went: whether every entry was written, and what they were.
pub const Progress = struct {
    /// Every entry is written; the end of the archive follows.
    ended: bool = false,
    summary: Summary = .{},
};

/// Writes the archive of the root to `out`, each file checked again as it is read.
pub fn stream(gpa: std.mem.Allocator, root: *const Root, opts: *const Options, out: *Writer) Error!Summary {
    return streamTracked(gpa, root, opts, out, null);
}

/// `stream`, saying in `progress` how far it went even when it fails.
pub fn streamTracked(gpa: std.mem.Allocator, root: *const Root, opts: *const Options, out: *Writer, progress: ?*Progress) Error!Summary {
    var w: Walker = .{ .gpa = gpa, .opts = opts, .root = root, .mode = .stream, .out = out, .set = ignore.Set.init(gpa), .progress = progress };
    defer w.deinit();
    try w.run();
    out.flush() catch return error.WriteFailed;
    return w.summary;
}

const testing = std.testing;
const fixture = @import("fixture_test.zig");

extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;

/// The archive of `source` under `opts`, after its plan.
const Walked = struct {
    summary: Summary,
    archive: []u8,

    fn deinit(w: *Walked) void {
        testing.allocator.free(w.archive);
    }
};

fn walkTo(source: []const u8, opts: *const Options) (Error || error{TestUnexpectedResult})!Walked {
    const gpa = testing.allocator;
    var root = try Root.open(gpa, source, opts);
    defer root.close();
    const p = try plan(gpa, &root, opts);
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const summary = try stream(gpa, &root, opts, &out.writer);
    // The plan counts by `fstatat` alone: what the stream sends is never more.
    try testing.expect(summary.files + summary.dirs + summary.links <= p.entries);
    try testing.expect(summary.repositories == p.summary.repositories);
    return .{ .summary = summary, .archive = out.toOwnedSlice() catch return error.OutOfMemory };
}

/// One entry of an extracted tree, read back.
const Got = struct { kind: Kind, data: []const u8 };

/// Extracts `archive` with the system's tar into a new folder `into` of `tmp`, and reads back
/// every entry under it by its path below `item`.
fn extract(tmp: *fixture.Tmp, archive: []const u8, into: []const u8, out: *std.StringArrayHashMapUnmanaged(Got)) !void {
    const a = tmp.arena.allocator();
    const file = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}.tar", .{into}), archive);
    const dir = try tmp.mkdir(into);
    try fixture.expectRun(&.{ "tar", "-x", "-f", file, "-C", dir });
    try readTree(a, try std.fmt.allocPrint(a, "{s}/item", .{dir}), "", out);
}

fn readTree(a: std.mem.Allocator, abs: []const u8, rel: []const u8, out: *std.StringArrayHashMapUnmanaged(Got)) !void {
    var buf: sys.PathBuf = undefined;
    const z = try sys.pathZ(&buf, "{s}", .{abs});
    const info = try sys.stat(z);
    switch (info.kind) {
        .directory => {
            try out.put(a, rel, .{ .kind = .directory, .data = "" });
            const names = try sys.listDir(a, z);
            for (names) |n| {
                const child_rel = if (rel.len == 0) n else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, n });
                try readTree(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ abs, n }), child_rel, out);
            }
        },
        .file => try out.put(a, rel, .{ .kind = .file, .data = try sys.readFileAlloc(a, z, 1 << 20) }),
        .symlink => {
            var lb: [4096]u8 = undefined;
            const n = c.readlink(z.ptr, &lb, lb.len);
            if (n < 0) return error.TestUnexpectedResult;
            try out.put(a, rel, .{ .kind = .symlink, .data = try a.dupe(u8, lb[0..@intCast(n)]) });
        },
        .socket, .other => try out.put(a, rel, .{ .kind = .other, .data = "" }),
    }
}

/// A node of a random tree, by its path below the root.
const Node = struct { rel: []const u8, kind: enum { dir, file, link, fifo, socket }, data: []const u8 = "" };

/// The reference: what the walk must send and leave behind, read from the tree as it was made
/// and from what git says is ignored, with none of the walk's code.
fn reference(a: std.mem.Allocator, nodes: []const Node, ignored: *const std.StringHashMapUnmanaged(void), opts: Options, fold: bool, want: *std.StringArrayHashMapUnmanaged(Got)) !Summary {
    var s: Summary = .{ .dirs = 1 };
    try want.put(a, "", .{ .kind = .directory, .data = "" });
    for (nodes) |n| {
        // Under a folder left behind, nothing is reached.
        var reached = true;
        var it = std.mem.splitScalar(u8, n.rel, '/');
        var at: usize = 0;
        while (it.next()) |part| {
            at += part.len;
            if (at < n.rel.len) {
                if (!want.contains(n.rel[0..at])) reached = false;
                at += 1;
            }
        }
        if (!reached) continue;
        const name = std.fs.path.basenamePosix(n.rel);
        var lower_buf: [64]u8 = undefined;
        const lowered = if (fold) std.ascii.lowerString(&lower_buf, name) else name;
        const env = std.mem.eql(u8, lowered, ".env") or std.mem.eql(u8, lowered, ".envrc") or std.mem.startsWith(u8, lowered, ".env.");
        if (env and !opts.include_env) {
            s.skipped_env += 1;
            continue;
        }
        if (ignored.contains(n.rel) and !opts.include_ignored) {
            s.skipped_ignored += 1;
            continue;
        }
        switch (n.kind) {
            .dir => {
                s.dirs += 1;
                try want.put(a, n.rel, .{ .kind = .directory, .data = "" });
            },
            .file => {
                s.files += 1;
                s.bytes += n.data.len;
                try want.put(a, n.rel, .{ .kind = .file, .data = n.data });
            },
            .fifo, .socket => s.skipped_special += 1,
            .link => {
                // Inside when, read from the link's folder, it never climbs above the root.
                var depth: i32 = @intCast(std.mem.count(u8, n.rel, "/"));
                var leaves = n.data.len == 0 or n.data[0] == '/';
                var parts = std.mem.splitScalar(u8, n.data, '/');
                while (parts.next()) |p| {
                    if (leaves) break;
                    if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
                    depth += if (std.mem.eql(u8, p, "..")) -1 else 1;
                    if (depth < 0) leaves = true;
                }
                if (leaves) {
                    s.skipped_links_outside += 1;
                } else {
                    s.links += 1;
                    try want.put(a, n.rel, .{ .kind = .symlink, .data = n.data });
                }
            },
        }
    }
    return s;
}

/// Makes a unix socket at `at`: bound where its path is short, then moved there.
fn makeSocket(at: [:0]const u8) !void {
    var rnd: [4]u8 = undefined;
    try sys.randomBytes(&rnd);
    var short: [64]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&short, "/tmp/rv-{x}.sock", .{std.mem.readInt(u32, &rnd, .little)}, 0);
    const fd = try io.socket.listen(p);
    sys.close(fd);
    if (c.rename(p.ptr, at.ptr) != 0) {
        _ = c.unlink(p.ptr);
        return error.SocketNotMoved;
    }
}

test "files imported: the walk sends exactly what a reference filter keeps, over random trees" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x00C0_FFEE_2026);
    const r = prng.random();
    const names = [_][]const u8{ "a", "b", "c.txt", "d.log", ".env", ".env.local", ".envrc", ".Env.prod", "sub", "x" };
    const pattern_pool = [_][]const u8{ "*.log", "b", "/a", "sub/", "x", "!d.log", "*.txt", "a/**", "**/b", "[ab]", ".env*", "!b", "c.*", "sub/x", "#c", "s?b" };
    const link_pool = [_][]const u8{ "a", "../a", "../../outside/secret", "sub/../c.txt", "/etc/hosts", "", "./b", "x/../../..", ".." };
    for (0..30) |case| {
        var tmp = try fixture.Tmp.make();
        defer tmp.remove();
        const a = tmp.arena.allocator();
        const repo = try tmp.mkdir("repo");
        _ = try tmp.mkdir("repo/root");
        _ = try tmp.mkdir("outside");
        _ = try tmp.writeFile("outside/secret", "THE-SECRET-OUTSIDE");
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        const root_path = try tmp.path("repo/root");
        const fold = try fixture.caseInsensitive(root_path);
        var nodes: std.ArrayList(Node) = .empty;
        var dirs: std.ArrayList([]const u8) = .empty;
        try dirs.append(a, "");
        // Patterns at the top of the repository, above the root.
        if (r.boolean()) _ = try tmp.writeFile("repo/.gitignore", try std.fmt.allocPrint(a, "{s}\nroot/{s}\n", .{ pattern_pool[r.uintLessThan(usize, pattern_pool.len)], names[r.uintLessThan(usize, names.len)] }));
        var made: usize = 0;
        while (made < 35) : (made += 1) {
            const parent = dirs.items[r.uintLessThan(usize, dirs.items.len)];
            const name = names[r.uintLessThan(usize, names.len)];
            const rel = if (parent.len == 0) name else try std.fmt.allocPrint(a, "{s}/{s}", .{ parent, name });
            const abs = try tmp.join("repo/root", rel);
            if (fixture.lexists(abs)) continue;
            const roll = r.uintLessThan(u8, 20);
            if (roll < 6 and std.mem.count(u8, rel, "/") < 3) {
                if (c.mkdir(abs.ptr, 0o755) != 0) return error.TestUnexpectedResult;
                try nodes.append(a, .{ .rel = rel, .kind = .dir });
                try dirs.append(a, rel);
            } else if (roll < 14) {
                const data = try std.fmt.allocPrint(a, "content of {s} #{d}\n", .{ rel, case });
                _ = try tmp.writeFile(try std.fmt.allocPrint(a, "repo/root/{s}", .{rel}), data);
                try nodes.append(a, .{ .rel = rel, .kind = .file, .data = data });
            } else if (roll < 17) {
                const text = link_pool[r.uintLessThan(usize, link_pool.len)];
                try fixture.symlink(text, abs);
                try nodes.append(a, .{ .rel = rel, .kind = .link, .data = text });
            } else if (roll < 19) {
                if (mkfifo(abs.ptr, 0o644) != 0) return error.TestUnexpectedResult;
                try nodes.append(a, .{ .rel = rel, .kind = .fifo });
            } else {
                makeSocket(abs) catch continue;
                try nodes.append(a, .{ .rel = rel, .kind = .socket });
            }
        }
        // A `.gitignore` in some folders of the root.
        for (dirs.items) |d| {
            if (r.uintLessThan(u8, 3) == 0) continue;
            var text: std.ArrayList(u8) = .empty;
            for (0..1 + r.uintLessThan(usize, 3)) |_| {
                try text.appendSlice(a, pattern_pool[r.uintLessThan(usize, pattern_pool.len)]);
                try text.append(a, '\n');
            }
            const rel = if (d.len == 0) ".gitignore" else try std.fmt.allocPrint(a, "{s}/.gitignore", .{d});
            if (fixture.lexists(try tmp.join("repo/root", rel))) continue;
            _ = try tmp.writeFile(try std.fmt.allocPrint(a, "repo/root/{s}", .{rel}), text.items);
            try nodes.append(a, .{ .rel = rel, .kind = .file, .data = text.items });
        }
        // Folders before what they hold, as a walk reaches them.
        std.mem.sort(Node, nodes.items, {}, struct {
            fn lt(_: void, x: Node, y: Node) bool {
                return std.mem.order(u8, x.rel, y.rel) == .lt;
            }
        }.lt);

        // What git says is ignored, path by path.
        var input: std.ArrayList(u8) = .empty;
        for (nodes.items) |n| {
            try input.appendSlice(a, "root/");
            try input.appendSlice(a, n.rel);
            try input.append(a, 0);
        }
        const case_opt = if (fold) "core.ignoreCase=true" else "core.ignoreCase=false";
        const home = try tmp.mkdir("home");
        const ran = try fixture.run(gpa, &.{ "git", "-C", repo, "-c", "core.excludesFile=/dev/null", "-c", case_opt, "check-ignore", "--no-index", "-v", "-n", "-z", "--stdin" }, input.items, home);
        defer gpa.free(ran.out);
        var ignored: std.StringHashMapUnmanaged(void) = .empty;
        var fields = std.mem.splitScalar(u8, ran.out, 0);
        while (fields.next()) |source| {
            if (source.len == 0 and fields.peek() == null) break;
            _ = fields.next().?;
            const pattern = fields.next().?;
            const path = fields.next().?;
            if (pattern.len > 0 and pattern[0] != '!') try ignored.put(a, try a.dupe(u8, path["root/".len..]), {});
        }

        const opts: Options = .{ .include_env = r.uintLessThan(u8, 4) == 0, .include_ignored = r.uintLessThan(u8, 4) == 0, .home = home };
        var want: std.StringArrayHashMapUnmanaged(Got) = .empty;
        const want_summary = try reference(a, nodes.items, &ignored, opts, fold, &want);
        var walked = try walkTo(root_path, &opts);
        defer walked.deinit();
        try testing.expect(std.mem.indexOf(u8, walked.archive, "THE-SECRET-OUTSIDE") == null);
        var got: std.StringArrayHashMapUnmanaged(Got) = .empty;
        try extract(&tmp, walked.archive, "out", &got);
        for (want.keys(), want.values()) |k, v| {
            const g = got.get(k) orelse {
                std.debug.print("case {d}: {s} missing from the archive\n", .{ case, k });
                return error.TestUnexpectedResult;
            };
            try testing.expectEqual(v.kind, g.kind);
            try testing.expectEqualStrings(v.data, g.data);
        }
        for (got.keys()) |k| {
            if (!want.contains(k)) {
                std.debug.print("case {d}: {s} sent, the reference leaves it behind\n", .{ case, k });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expectEqual(want_summary, walked.summary);
    }
}

test "files imported: a link to a file outside the folder is left behind, and the file's bytes never sent" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    _ = try tmp.mkdir("outside");
    const secret = try tmp.writeFile("outside/secret", "OUTSIDE-BYTES-7f3a");
    _ = try tmp.writeFile("root/clean", "clean");
    try fixture.symlink("../outside/secret", try tmp.path("root/rel"));
    try fixture.symlink(secret, try tmp.path("root/abs"));
    try fixture.symlink("clean", try tmp.path("root/inside"));
    var walked = try walkTo(try tmp.path("root"), &.{});
    defer walked.deinit();
    try testing.expect(std.mem.indexOf(u8, walked.archive, "OUTSIDE-BYTES-7f3a") == null);
    try testing.expect(std.mem.indexOf(u8, walked.archive, "outside/secret") == null);
    try testing.expectEqual(@as(u32, 2), walked.summary.skipped_links_outside);
    try testing.expectEqual(@as(u32, 1), walked.summary.links);
    try testing.expectEqual(@as(u32, 1), walked.summary.files);
}

test "a FIFO never blocks the walk, below the root or as the root" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    if (mkfifo((try tmp.path("root/pipe")).ptr, 0o644) != 0) return error.TestUnexpectedResult;
    if (mkfifo((try tmp.path("pipe")).ptr, 0o644) != 0) return error.TestUnexpectedResult;
    var walked = try walkTo(try tmp.path("root"), &.{});
    defer walked.deinit();
    try testing.expectEqual(@as(u32, 1), walked.summary.skipped_special);
    try testing.expectError(error.SourceUnreadable, Root.open(testing.allocator, try tmp.path("pipe"), &.{}));
}

const Swap = struct {
    tmp: *fixture.Tmp,
    armed: bool,
    fired: bool = false,

    /// Between the classification of `d` and its open: `d` moved away, a link to outside in its
    /// place.
    fn hook(ctx: ?*anyopaque, dir: Fd, name: []const u8) void {
        const s: *Swap = @ptrCast(@alignCast(ctx.?));
        if (!s.armed or !std.mem.eql(u8, name, "d")) return;
        s.armed = false;
        s.fired = true;
        _ = c.renameat(dir, "d", dir, "d-moved");
        const target = s.tmp.path("outside") catch return;
        _ = c.symlinkat(target.ptr, dir, "d");
    }
};

test "files imported: a folder swapped for a link between its classification and its open ends the walk, never followed" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    _ = try tmp.mkdir("root/d");
    _ = try tmp.writeFile("root/d/in", "in");
    _ = try tmp.mkdir("outside");
    _ = try tmp.writeFile("outside/secret", "SWAPPED-SECRET");
    // In the plan.
    var swap: Swap = .{ .tmp = &tmp, .armed = true };
    const opts: Options = .{ .hooks = .{ .ctx = &swap, .before_open = Swap.hook } };
    var root = try Root.open(testing.allocator, try tmp.path("root"), &opts);
    defer root.close();
    try testing.expectError(error.SourceChanged, plan(testing.allocator, &root, &opts));
    try testing.expect(swap.fired);
    // In the stream, after a plan that saw the folder.
    _ = c.unlink((try tmp.path("root/d")).ptr);
    _ = c.rename((try tmp.path("root/d-moved")).ptr, (try tmp.path("root/d")).ptr);
    swap = .{ .tmp = &tmp, .armed = false };
    _ = try plan(testing.allocator, &root, &opts);
    swap.armed = true;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.SourceChanged, stream(testing.allocator, &root, &opts, &out.writer));
    try testing.expect(swap.fired);
    try testing.expect(std.mem.indexOf(u8, out.written(), "SWAPPED-SECRET") == null);
}

const Grow = struct {
    fn hook(_: ?*anyopaque, dir: Fd, name: []const u8) void {
        var zb: [256]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{name}, 0) catch return;
        const fd = c.openat(dir, z.ptr, .{ .ACCMODE = .WRONLY, .APPEND = true });
        if (fd < 0) return;
        defer sys.close(fd);
        _ = c.write(fd, "more", 4);
    }
};

test "files imported: a file that grows while it is read ends the walk" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    _ = try tmp.writeFile("root/log", "first");
    const opts: Options = .{ .hooks = .{ .mid_read = Grow.hook } };
    try testing.expectError(error.SourceChanged, walkTo(try tmp.path("root"), &opts));
}

test "env files are left behind unless asked for, and a root that is one gives nothing to import" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    for ([_][]const u8{ ".env", ".env.local", ".envrc", "keep" }) |n| _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "root/{s}", .{n}), "SECRET=1");
    _ = try tmp.mkdir("root/.env.d");
    _ = try tmp.writeFile("root/.env.d/inner", "x");
    var left = try walkTo(try tmp.path("root"), &.{});
    defer left.deinit();
    try testing.expectEqual(@as(u32, 4), left.summary.skipped_env);
    try testing.expectEqual(@as(u32, 1), left.summary.files);
    var sent = try walkTo(try tmp.path("root"), &.{ .include_env = true });
    defer sent.deinit();
    try testing.expectEqual(@as(u32, 0), sent.summary.skipped_env);
    try testing.expectEqual(@as(u32, 5), sent.summary.files);
    try testing.expectError(error.NothingToImport, walkTo(try tmp.path("root/.env"), &.{}));
    try testing.expectError(error.NothingToImport, walkTo(try tmp.path("root/.env.d"), &.{}));
    var alone = try walkTo(try tmp.path("root/.env"), &.{ .include_env = true });
    defer alone.deinit();
    try testing.expectEqual(@as(u32, 1), alone.summary.files);
}

test "Git-ignored entries are left behind unless asked for, by the patterns above the root, of the user and of info/exclude" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("repo");
    _ = try tmp.mkdir("repo/.git");
    _ = try tmp.mkdir("repo/.git/info");
    _ = try tmp.writeFile("repo/.git/info/exclude", "*.tmp\n");
    _ = try tmp.writeFile("repo/.gitignore", "app/build/\n");
    _ = try tmp.mkdir("repo/app");
    _ = try tmp.mkdir("repo/app/build");
    _ = try tmp.writeFile("repo/app/build/out.o", "o");
    _ = try tmp.writeFile("repo/app/x.tmp", "t");
    _ = try tmp.writeFile("repo/app/x.bak", "b");
    _ = try tmp.writeFile("repo/app/main.c", "int main;");
    // The user's own excludes, named by `core.excludesFile`.
    const home = try tmp.mkdir("home");
    _ = try tmp.writeFile("home/.gitconfig", "[core]\n\texcludesFile = ~/my-ignore\n");
    _ = try tmp.writeFile("home/my-ignore", "*.bak\n");
    // A nested repository starts its own scope: the outer patterns do not reach into it.
    _ = try tmp.mkdir("repo/app/vendor");
    _ = try tmp.mkdir("repo/app/vendor/.git");
    _ = try tmp.writeFile("repo/app/vendor/y.tmp", "kept");
    var left = try walkTo(try tmp.path("repo/app"), &.{ .home = home });
    defer left.deinit();
    try testing.expectEqual(@as(u32, 3), left.summary.skipped_ignored);
    var got: std.StringArrayHashMapUnmanaged(Got) = .empty;
    try extract(&tmp, left.archive, "out", &got);
    try testing.expect(got.contains("main.c"));
    try testing.expect(!got.contains("build"));
    try testing.expect(!got.contains("x.tmp"));
    try testing.expect(!got.contains("x.bak"));
    try testing.expect(got.contains("vendor/y.tmp"));
    var sent = try walkTo(try tmp.path("repo/app"), &.{ .home = home, .include_ignored = true });
    defer sent.deinit();
    try testing.expectEqual(@as(u32, 0), sent.summary.skipped_ignored);
    // A file of patterns that cannot be read whole fails the walk, never goes on without it.
    _ = try tmp.writeFile("repo/app/.gitignore", fixture.rep("x", 2048));
    try testing.expectError(error.SourceUnreadable, walkTo(try tmp.path("repo/app"), &.{ .home = home, .limits = .{ .ignore_file = 1024 } }));
    // And so does one the walk may not read: the owner may read a file of mode 0 only as root.
    _ = c.chmod((try tmp.path("repo/app/.gitignore")).ptr, 0);
    if (c.geteuid() != 0) try testing.expectError(error.SourceUnreadable, walkTo(try tmp.path("repo/app"), &.{ .home = home }));
    _ = c.chmod((try tmp.path("home/my-ignore")).ptr, 0);
    _ = c.chmod((try tmp.path("repo/app/.gitignore")).ptr, 0o644);
    if (c.geteuid() != 0) try testing.expectError(error.SourceUnreadable, walkTo(try tmp.path("repo/app"), &.{ .home = home }));
}

test "a Git config inside .git is sent without its credentials, and with HTTPS remotes when asked" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("repo");
    _ = try tmp.mkdir("repo/.git");
    _ = try tmp.writeFile("repo/.git/config", "[remote \"origin\"]\n\turl = git@github.com:o/r.git\n[remote \"b\"]\n\turl = https://u:TOKEN-9@h/x\n[credential]\n\thelper = store\n");
    _ = try tmp.writeFile("repo/config", "url = https://u:KEEP-ME@h/x\n");
    var walked = try walkTo(try tmp.path("repo"), &.{ .https_remotes = true });
    defer walked.deinit();
    try testing.expect(std.mem.indexOf(u8, walked.archive, "TOKEN-9") == null);
    try testing.expect(std.mem.indexOf(u8, walked.archive, "helper") == null);
    try testing.expect(std.mem.indexOf(u8, walked.archive, "https://github.com/o/r.git") != null);
    // A file named `config` outside `.git` is sent as it is.
    try testing.expect(std.mem.indexOf(u8, walked.archive, "KEEP-ME") != null);
    try testing.expectEqual(@as(u16, 1), walked.summary.ssh_remotes);
    try testing.expectEqual(@as(u16, 1), walked.summary.remotes_rewritten);
    try testing.expectEqual(@as(u16, 2), walked.summary.credentials_removed);
    var got: std.StringArrayHashMapUnmanaged(Got) = .empty;
    try extract(&tmp, walked.archive, "out", &got);
    try testing.expect(std.mem.indexOf(u8, got.get(".git/config").?.data, "url = https://h/x") != null);
}

test "the walk counts the Git repositories it sends: a folder, a nested one, a worktree's file, none in a plain folder" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("plain");
    _ = try tmp.writeFile("plain/a.txt", "a");
    _ = try tmp.mkdir("plain/sub");
    {
        var walked = try walkTo(try tmp.path("plain"), &.{});
        defer walked.deinit();
        try testing.expectEqual(@as(u16, 0), walked.summary.repositories);
    }
    _ = try tmp.mkdir("one");
    _ = try tmp.mkdir("one/.git");
    _ = try tmp.writeFile("one/.git/HEAD", "ref: refs/heads/main\n");
    _ = try tmp.writeFile("one/a.txt", "a");
    {
        var walked = try walkTo(try tmp.path("one"), &.{});
        defer walked.deinit();
        try testing.expectEqual(@as(u16, 1), walked.summary.repositories);
    }
    // A repository inside one, and a `.git` file of a worktree or a submodule, each count.
    _ = try tmp.mkdir("one/vendor");
    _ = try tmp.mkdir("one/vendor/lib");
    _ = try tmp.mkdir("one/vendor/lib/.git");
    _ = try tmp.mkdir("one/wt");
    _ = try tmp.writeFile("one/wt/.git", "gitdir: ../.git/worktrees/wt\n");
    {
        var walked = try walkTo(try tmp.path("one"), &.{});
        defer walked.deinit();
        try testing.expectEqual(@as(u16, 3), walked.summary.repositories);
    }
    // A name that only contains `.git` is not one, and neither is a file inside `.git`.
    _ = try tmp.mkdir("near");
    _ = try tmp.mkdir("near/.github");
    _ = try tmp.writeFile("near/.gitignore", "x\n");
    _ = try tmp.writeFile("near/.gitmodules", "");
    {
        var walked = try walkTo(try tmp.path("near"), &.{});
        defer walked.deinit();
        try testing.expectEqual(@as(u16, 0), walked.summary.repositories);
    }
    // The `.git` folder chosen as the root is one repository.
    {
        var walked = try walkTo(try tmp.path("one/.git"), &.{});
        defer walked.deinit();
        try testing.expectEqual(@as(u16, 1), walked.summary.repositories);
    }
}

test "AppleDouble files are left behind, an unreadable entry is counted, and the bounds hold" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    _ = try tmp.writeFile("root/._f", "\x00\x05\x16\x07rest");
    _ = try tmp.writeFile("root/._plain", "just a name");
    _ = try tmp.writeFile("root/locked", "x");
    _ = c.chmod((try tmp.path("root/locked")).ptr, 0);
    var walked = try walkTo(try tmp.path("root"), &.{});
    defer walked.deinit();
    try testing.expectEqual(@as(u32, 1), walked.summary.skipped_special);
    // The owner may read a file of mode 0 only as root.
    if (c.geteuid() != 0) try testing.expectEqual(@as(u32, 1), walked.summary.skipped_unreadable);
    try testing.expectError(error.TooLarge, walkTo(try tmp.path("root"), &.{ .limits = .{ .entries = 1 } }));
    try testing.expectError(error.TooLarge, walkTo(try tmp.path("root"), &.{ .limits = .{ .bytes = 4 } }));
    _ = try tmp.mkdir("root/a");
    _ = try tmp.mkdir("root/a/b");
    try testing.expectError(error.TooLarge, walkTo(try tmp.path("root"), &.{ .limits = .{ .depth = 1 } }));
    try testing.expectError(error.SourceUnreadable, walkTo(try tmp.path("missing"), &.{}));
    try testing.expectError(error.SourceUnreadable, walkTo("relative/path", &.{}));
}

test "a link's text is read lexically from its folder" {
    try testing.expect(!linkLeaves(0, "a/b"));
    try testing.expect(linkLeaves(0, "../a"));
    try testing.expect(!linkLeaves(1, "../a"));
    try testing.expect(linkLeaves(1, "x/../../.."));
    try testing.expect(linkLeaves(3, "/abs"));
    try testing.expect(linkLeaves(0, ""));
    try testing.expect(!linkLeaves(0, "./././a"));
}
