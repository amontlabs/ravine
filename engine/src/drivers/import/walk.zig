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
//! - A link is sent as a link only when its text stays inside the root, read from the link's
//!   folder with every link it passes through inside the root followed (`s -> .` makes
//!   `s/s/..` climb out); one that is absolute or climbs out is left behind, and its text with
//!   it.
//! - FIFOs, sockets and devices are left behind without being opened for reading, and so are
//!   AppleDouble files (`._name` starting with `00 05 16 07`). An entry the system will not let
//!   the walk read is left behind and counted.
//! - Env files (`.env`, `.envrc`, `.env.*`) are left behind unless asked for, and then go though Git
//!   ignores them. Other Git-ignored entries are left behind unless asked for, but for what Git
//!   tracks all the same (`index.zig`): an ignored folder is entered only for that. A root is an env
//!   file by the name it was given or by the name its links lead to. On a volume that does not tell
//!   case apart, those names are matched without regard to case, and so is a pattern, which is
//!   matched exactly too unless the configs say that Git does not.
//! - Git's patterns are read where Git reads them: `.gitignore` files, `info/exclude` of the
//!   repository's Git directory (found through a `.git` file and a `commondir` for a linked
//!   worktree or a submodule), and the excludes file its configs name (`Settings`). Git reads one
//!   excludes file, the repository's own in place of the user's; here the user's stays in force
//!   beside it, so that a project never takes back in what its user keeps out. Those
//!   outside the root are read only as patterns, bounded, and never sent. A `.git` file or link
//!   may name any folder of the Mac, and a config any file: a `.git` is followed only to a Git
//!   directory (`Repository`), and only plain files of a bounded size are opened. What a config
//!   that came with the folder names, or a link in its Git directory leads to, is read only in
//!   the repository and in the person's own Git setup (`Reach`): which files stay behind would
//!   tell the project's code what stands in any other. What is a config there is read as one
//!   alone, never as patterns.
//! - A file that changes while it is read (size, time, inode) ends the walk: what was sent is not
//!   a copy of any state the file was in.
//! - An entry is sent under the name Git tracks it by, when the Mac spells its accents another way:
//!   a computer takes the two for two files.
//! - Git configs are sent without their credentials, and with their SSH remotes rewritten to
//!   HTTPS when asked (`remotes.zig`): `config` and `config.worktree` in a Git directory or below
//!   one (`Place`), and a root that is a Git config of its own (`isGitConfigFile`). So are the logs
//!   of a Git directory, whose messages hold the URLs of clones and pulls (`free_text.zig`).
//! - Nothing found in the source is ever run: no git, no hooks, no filters.
//!
//! The walk runs twice: a plan that counts what would be sent under the bounds, and the stream,
//! which sends it, each file checked again as it is read.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const tar = @import("tar.zig");
const compose = @import("compose.zig");
const free_text = @import("free_text.zig");
const ignore = @import("ignore.zig");
const Index = @import("index.zig").Index;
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
    /// The index of a repository. One that is larger is not read.
    index_file: u32 = 256 << 20,
    /// One log of a Git directory, read whole for its credentials. One that is larger stays behind.
    log_file: u32 = 64 << 20,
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
    /// `.git` folders sent: each is a repository whose history goes whole. A `.git` file (a
    /// linked worktree's or a submodule's) is not one: the history it names stays on the Mac.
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

/// Why a walk ended `SourceUnreadable` over one file, in words for the person who asked for the
/// import; empty when it was over what was chosen itself. After a walk that went on, what it could
/// not look at above the root.
pub const Why = struct {
    buf: [3 * sys.path_max]u8 = undefined,
    len: usize = 0,

    pub fn text(w: *const Why) []const u8 {
        return w.buf[0..w.len];
    }
};

/// Ends the walk, saying why.
fn stop(opts: *const Options, comptime fmt: []const u8, args: anytype) error{SourceUnreadable} {
    say(opts, fmt, args);
    return error.SourceUnreadable;
}

fn say(opts: *const Options, comptime fmt: []const u8, args: anytype) void {
    if (opts.why) |why| {
        var w: Writer = .fixed(&why.buf);
        w.print(fmt, args) catch |err| switch (err) {
            // What fits is what is said.
            error.WriteFailed => {},
        };
        why.len = w.end;
    }
}

/// The line of a config that names a file.
const Asked = struct { config: []const u8, line: usize };

/// Ends the walk over the file at `path`, of which `what` is said: it holds what Git ignores, and
/// the walk never goes on without it. `asked` is what names it, when a config does.
fn stopOver(opts: *const Options, path: []const u8, asked: ?Asked, what: []const u8) error{SourceUnreadable} {
    if (asked) |by| return stop(opts, "Line {d} of {s} names {s}, which {s}.", .{ by.line, by.config, path, what });
    return stop(opts, "{s} says what Git ignores here, and it {s}.", .{ path, what });
}

/// `stopOver` for `name` under the folder open on `dir`.
fn stopAt(opts: *const Options, dir: Fd, name: [*:0]const u8, what: []const u8) error{SourceUnreadable} {
    var dir_buf: [sys.path_max]u8 = undefined;
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/{s}", .{ realPathOf(dir, &dir_buf) orelse "", name }) catch return error.SourceUnreadable;
    return stopOver(opts, path, null, what);
}

const unreadable = "cannot be read";
const too_large = "is too large for one";
const too_complex = "holds a rule with too many stars or letters for Ravine to read";
const in_icloud = "is only in iCloud: open it once, so that it comes to this Mac";
const no_file = "is not a file";

/// Points where a test acts on the tree while the walk runs.
pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    /// After an entry is classified, before it is opened.
    before_open: ?*const fn (ctx: ?*anyopaque, dir: Fd, name: []const u8) void = null,
    /// After the first piece of a file is read.
    mid_read: ?*const fn (ctx: ?*anyopaque, dir: Fd, name: []const u8) void = null,
    /// Before each entry of the stream.
    between: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Once the root is open, before the folders above it are looked at.
    above: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Whether the entry `name` is taken for one whose data is not on this Mac: a test can make
    /// none.
    in_icloud: ?*const fn (ctx: ?*anyopaque, name: []const u8) bool = null,
};

pub const Options = struct {
    include_ignored: bool = false,
    include_env: bool = false,
    https_remotes: bool = false,
    limits: Limits = .{},
    stopping: ?*const std.atomic.Value(bool) = null,
    /// The home whose global excludes are read (`readGlobalExcludes`); with no home and no
    /// `xdg_config_home`, none are.
    home: ?[]const u8 = null,
    /// `$XDG_CONFIG_HOME`, when it is set: where Git's global `config` and `ignore` are, in
    /// `git/`, in place of `~/.config/git/`.
    xdg_config_home: ?[]const u8 = null,
    /// The configs of the whole machine that a Git installed on it may read: that of the system's
    /// Git, on Linux and on a Mac, then those of Homebrew's and of one built there.
    system_configs: []const []const u8 = &.{ "/etc/gitconfig", "/opt/homebrew/etc/gitconfig", "/usr/local/etc/gitconfig" },
    hooks: Hooks = .{},
    /// Where a walk that ends over one file says which, and why.
    why: ?*Why = null,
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
        // A loop of links leads to nothing.
        .NOENT, .NOTDIR, .LOOP => error.NotFound,
        .ACCES, .PERM => error.AccessDenied,
        else => error.Failed,
    };
}

/// Whether a link is taken for what it is, or for what it leads to.
const Links = enum { not_followed, followed };

/// What `name` under `dir` is, without following a link; `dir` itself when `name` is null.
fn statAt(dir: Fd, name: ?[*:0]const u8) StatError!Meta {
    return statWith(dir, name, .not_followed);
}

fn statWith(dir: Fd, name: ?[*:0]const u8, links: Links) StatError!Meta {
    const nofollow: u32 = switch (links) {
        .not_followed => c.AT.SYMLINK_NOFOLLOW,
        .followed => 0,
    };
    if (is_linux) {
        const linux = std.os.linux;
        const want: linux.STATX = .{ .TYPE = true, .MODE = true, .INO = true, .SIZE = true, .MTIME = true, .CTIME = true };
        const flags: u32 = if (name == null) nofollow | linux.AT.EMPTY_PATH else nofollow;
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
    const rc = if (name) |n| c.fstatat(dir, n, &st, nofollow) else c.fstat(dir, &st);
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
    return openWith(dir, name, what, .not_followed);
}

fn openWith(dir: Fd, name: [*:0]const u8, what: Opening, links: Links) OpenError!Fd {
    var flags: c.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true };
    flags.DIRECTORY = switch (what) {
        .directory => true,
        .file => false,
    };
    flags.NOFOLLOW = switch (links) {
        .not_followed => true,
        .followed => false,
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

/// Opens the folder above `dir` to look for what it holds by name, never to list it: a folder one
/// may only pass through is opened too, as Git passes through it.
fn openAbove(dir: Fd) OpenError!Fd {
    return openPassing(dir, "..");
}

/// `openAbove` for the folder at `path`.
fn openThrough(path: []const u8) OpenError!Fd {
    var buf: sys.PathBuf = undefined;
    return openPassing(c.AT.FDCWD, sys.pathZ(&buf, "{s}", .{path}) catch return error.Failed);
}

/// Fails with `AccessDenied` for a folder one may not pass through.
fn openPassing(dir: Fd, name: [*:0]const u8) OpenError!Fd {
    const flags: c.O = if (is_darwin)
        // `O_SEARCH`, which is `O_EXEC` for a folder.
        @bitCast(@as(u32, @bitCast(c.O{ .DIRECTORY = true, .CLOEXEC = true })) | 0x4000_0000)
    else
        .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true };
    while (true) {
        const fd = c.openat(dir, name, flags);
        if (fd >= 0) {
            // Linux opens any folder so, and refuses only what is then looked for in it.
            if (is_darwin) return fd;
            _ = statAt(fd, ".") catch |err| switch (err) {
                error.AccessDenied => {
                    sys.close(fd);
                    return error.AccessDenied;
                },
                error.NotFound, error.Failed => {},
            };
            return fd;
        }
        switch (c.errno(fd)) {
            .INTR => continue,
            .ACCES, .PERM => return error.AccessDenied,
            .NOENT, .LOOP, .NOTDIR => return error.Changed,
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

/// The most bytes of a name that a computer's disk takes: Linux's `NAME_MAX`. A Mac counts
/// characters, and takes names that are longer.
const guest_name_max = 255;

const apple_double_magic = [4]u8{ 0x00, 0x05, 0x16, 0x07 };

/// The most folders looked at above the root: more than a path the system takes can name.
const above_max = sys.path_max / 2;

/// A file of patterns, with the folder it applies from.
const PatternFile = struct { base: compose.Spelled, bytes: []u8 };

/// The root, opened once, and what the walk takes from above it.
pub const Root = struct {
    gpa: std.mem.Allocator,
    fd: Fd,
    meta: Meta,
    /// The last component of the path given: what the env rule reads.
    name: []u8,
    /// The last component of the path the root really has, its links resolved: what the env
    /// rule reads too, so that a link of another name does not carry an env file out.
    real_name: []u8,
    fold: bool,
    /// Where the root sits with regard to Git's own files, when it is a folder.
    place: Place = .{},
    /// What the root is when it is a file (`isGitConfigFile`, `isLogFile`).
    content: Content = .plain,
    /// The root's path from the top of the repository that holds it ("" when it is the top or
    /// in none), and the `.gitignore` files from that top down to the root's folder.
    prefix: compose.Path = .{},
    above: []PatternFile,
    /// The repositories above whose patterns apply to it, from the top down: the one that holds it,
    /// and each folder on the way that may be one for Git. In none, what the person's configs say.
    holders: []Holder = &.{},

    /// Where its top is in `prefix`, and the first file of `above` in it.
    /// `plain` is that of its `Repository`.
    const Holder = struct { top: compose.Path.Length = .{}, first: usize = 0, plain: bool = true, settings: Settings };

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
        if (meta.dataless) return stop(opts, "{s} " ++ in_icloud ++ ", then import again.", .{source});
        if (!onLocalVolume(fd)) return error.SourceUnreadable;
        var trimmed = source;
        while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
        const base = std.fs.path.basenamePosix(trimmed);
        const name = try gpa.dupe(u8, base);
        errdefer gpa.free(name);
        var real_buf: [sys.path_max]u8 = undefined;
        const real = realPathOf(fd, &real_buf) orelse return error.SourceUnreadable;
        const real_name = try gpa.dupe(u8, std.fs.path.basenamePosix(real));
        errdefer gpa.free(real_name);
        const fold = caseInsensitive(fd);
        var root: Root = .{
            .gpa = gpa,
            .fd = fd,
            .meta = meta,
            .name = name,
            .real_name = real_name,
            .fold = fold,
            .above = &.{},
        };
        errdefer root.freeContext();
        if (isDirectory(meta.kind)) {
            root.place = placeOf(fd, meta, opts.limits.depth);
            if (root.isDotGit()) root.place = .{ .dot_git = true, .gitdir = true, .gitdir_top = true };
            root.place.git_named = sameName(name, "git", fold) or sameName(real_name, "git", fold);
            if (root.place.dot_git and !root.isDotGit() and !opts.include_ignored and try inWorktree(gpa, fd, meta, opts)) root.place.dot_git = false;
            // Inside a `.git` folder no pattern applies: none is read from above. The top of a
            // repository reads its own when it is walked. With what Git ignores asked for no pattern
            // is asked: one that cannot be read keeps nothing from being sent.
            if (!root.place.dot_git and !opts.include_ignored) {
                const plain = try topOf(gpa, fd, opts) orelse false;
                if (!plain) try root.findRepository(opts);
            }
        } else {
            root.content = if (sameName(name, ".gitconfig", fold) or isGitConfigFile(real, fold, opts.limits) or isGitConfigFile(trimmed, fold, opts.limits))
                .git_config
            else if (isLogFile(meta, real, opts.limits)) .git_log else .plain;
        }
        return root;
    }

    pub fn close(r: *Root) void {
        r.freeContext();
        r.gpa.free(r.name);
        r.gpa.free(r.real_name);
        sys.close(r.fd);
    }

    /// Whether the root is a `.git` folder, by the name given or the name its links lead to.
    fn isDotGit(r: *const Root) bool {
        return isDirectory(r.meta.kind) and (sameName(r.name, ".git", r.fold) or sameName(r.real_name, ".git", r.fold));
    }

    fn freeContext(r: *Root) void {
        for (r.above) |f| {
            f.base.free(r.gpa);
            r.gpa.free(f.bytes);
        }
        r.gpa.free(r.above);
        r.above = &.{};
        r.prefix.deinit(r.gpa);
        r.prefix = .{};
        for (r.holders) |*holder| holder.settings.deinit(r.gpa);
        r.gpa.free(r.holders);
        r.holders = &.{};
    }

    /// Looks up through the physical parents of the root, device and inode, for the top of a
    /// repository that holds it; reads its settings, its `info/exclude` and each `.gitignore`
    /// from there down to the root's folder. With no repository, only the user's settings hold.
    /// What keeps it from telling whether there is one, or from reading what it says, ends the
    /// walk: it never goes on without the patterns above. Of a folder that cannot be opened nothing
    /// is known: the walk ends when what is found around it may be a repository's, and else goes on
    /// and says which folder that was.
    fn findRepository(r: *Root, opts: *const Options) Error!void {
        const gpa = r.gpa;
        // `below` is how long the prefix is with the name of the level's child.
        // `name` is null when that child is not found by its name: only a repository above needs it.
        const Level = struct { fd: Fd, name: ?[]u8, top: ?bool = null, below: compose.Path.Length = .{} };
        var levels: std.ArrayList(Level) = .empty;
        defer {
            for (levels.items) |l| {
                sys.close(l.fd);
                if (l.name) |name| gpa.free(name);
            }
            levels.deinit(gpa);
        }
        // The folder whose parent is looked at; null for one that could not be opened.
        var cur: ?struct { fd: Fd, meta: Meta } = .{ .fd = r.fd, .meta = r.meta };
        var path_buf: [sys.path_max]u8 = undefined;
        const root_path = realPathOf(r.fd, &path_buf) orelse "";
        // The path of `cur`.
        var path: []const u8 = root_path;
        if (opts.hooks.above) |h| h(opts.hooks.ctx);
        // How many levels up the outermost repository found is.
        var n: usize = 0;
        // The first folder that could not be opened.
        var closed: ?[]const u8 = null;
        const shut = "Ravine cannot open {s}, a folder above {s}, so it cannot tell what Git ignores there. Let Ravine read that folder, then import again.";
        while (true) {
            const cannot = "Ravine cannot look through the folders above {s} for what Git ignores in it.";
            if (levels.items.len == above_max) return stop(opts, cannot, .{path});
            const up = std.fs.path.dirnamePosix(path) orelse if (cur == null) break else "";
            const parent = (if (cur) |here| openAbove(here.fd) else openThrough(up)) catch |err| switch (err) {
                error.Changed => return error.SourceChanged,
                error.AccessDenied, error.Failed => {
                    if (up.len == 0) return stop(opts, cannot, .{path});
                    closed = closed orelse up;
                    // It may be the top of a repository that the patterns below it are of.
                    for (levels.items) |l| {
                        if (hasKind(l.fd, ".gitignore", .file, .not_followed)) return stop(opts, shut, .{ closed.?, root_path });
                    }
                    path = up;
                    cur = null;
                    continue;
                },
            };
            const pm = statAt(parent, null) catch {
                sys.close(parent);
                return stop(opts, cannot, .{path});
            };
            if ((if (cur) |here| pm.sameFile(here.meta) else false) or pm.dev != r.meta.dev) {
                sys.close(parent);
                break;
            }
            // Past one that could not be opened no name is needed: no repository there is gone into.
            const name: ?[]u8 = if (cur) |here| nameOf(gpa, parent, here.meta, std.fs.path.basenamePosix(path)) catch |err| switch (err) {
                error.OutOfMemory => {
                    sys.close(parent);
                    return error.OutOfMemory;
                },
                error.NotThere => null,
            } else null;
            levels.append(gpa, .{ .fd = parent, .name = name }) catch |err| {
                sys.close(parent);
                if (name) |text| gpa.free(text);
                return err;
            };
            const top = try topOf(gpa, parent, opts);
            levels.items[levels.items.len - 1].top = top;
            if (top) |plain| {
                if (closed) |folder| return stop(opts, shut, .{ folder, root_path });
                n = levels.items.len;
                if (plain) break;
            }
            cur = .{ .fd = parent, .meta = pm };
            path = up;
        }
        if (closed) |folder| say(opts, "Ravine could not open {s}, a folder above what was copied. If a Git repository starts there, what it ignores was copied too.", .{folder});
        var holders: std.ArrayList(Holder) = .empty;
        errdefer {
            for (holders.items) |*holder| holder.settings.deinit(gpa);
            holders.deinit(gpa);
        }
        if (n == 0) {
            try holders.ensureTotalCapacityPrecise(gpa, 1);
            holders.appendAssumeCapacity(.{ .settings = try Settings.read(gpa, opts, null, r.fd) });
            r.holders = try holders.toOwnedSlice(gpa);
            return;
        }
        // The root's path from the top: the names from the top down.
        var prefix: compose.Path = .{};
        errdefer prefix.deinit(gpa);
        var i = n;
        while (i > 0) {
            i -= 1;
            const name = levels.items[i].name orelse {
                var above_buf: [sys.path_max]u8 = undefined;
                return stop(opts, "The folder you import is in the Git repository above it, {s}, and Ravine cannot find the way between the two: a folder was moved meanwhile. Import again.", .{realPathOf(levels.items[n - 1].fd, &above_buf) orelse ""});
            };
            prefix.push(gpa, name) catch |err| return composeError(err);
            levels.items[i].below = prefix.length();
        }
        var files: std.ArrayList(PatternFile) = .empty;
        errdefer {
            for (files.items) |f| {
                f.base.free(gpa);
                gpa.free(f.bytes);
            }
            files.deinit(gpa);
        }
        try holders.ensureTotalCapacityPrecise(gpa, n);
        // From the top (the last level) down to the root's folder (the first).
        var base: compose.Path.Length = .{};
        i = n;
        while (i > 0) {
            i -= 1;
            const dir_fd = levels.items[i].fd;
            if (levels.items[i].top != null) {
                const repository = (try Repository.open(gpa, dir_fd, opts)) orelse return error.SourceChanged;
                defer repository.close();
                holders.appendAssumeCapacity(.{ .top = base, .first = files.items.len, .plain = repository.plain, .settings = try Settings.read(gpa, opts, &repository, dir_fd) });
            }
            if (try readPatterns(gpa, dir_fd, ".gitignore", opts, .not_followed, null)) |bytes| {
                try addPatterns(gpa, &files, prefix.upTo(base), bytes);
            }
            // The next folder down is named by this level's child.
            base = levels.items[i].below;
        }
        r.holders = try holders.toOwnedSlice(gpa);
        r.above = try files.toOwnedSlice(gpa);
        r.prefix = prefix;
    }
};

/// Whether `parent` holds the file `child` is under `name`.
fn hasFile(parent: Fd, name: []const u8, child: Meta) bool {
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{name}) catch return false;
    const m = statAt(parent, z.ptr) catch return false;
    return m.dev == child.dev and m.ino == child.ino;
}

/// Adds a file of patterns whose folder is `base` to `files`, which own `bytes` from here on.
/// They are freed when they cannot be added.
fn addPatterns(gpa: std.mem.Allocator, files: *std.ArrayList(PatternFile), base: compose.Spelled, bytes: []u8) error{OutOfMemory}!void {
    errdefer gpa.free(bytes);
    const own_base = try base.dupe(gpa);
    errdefer own_base.free(gpa);
    try files.append(gpa, .{ .base = own_base, .bytes = bytes });
}

/// The name under which `parent` holds the file `child` is: `likely`, the one its path gives, when
/// it is there by that name, else the one found by device and inode among all it holds.
fn nameOf(gpa: std.mem.Allocator, parent: Fd, child: Meta, likely: []const u8) error{ OutOfMemory, NotThere }![]u8 {
    if (hasFile(parent, likely, child)) return gpa.dupe(u8, likely);
    // It was opened to pass through it, and is opened again to be listed.
    const folder = openAt(parent, ".", .directory) catch return error.NotThere;
    defer sys.close(folder);
    var slab: NameSlab = .{};
    defer slab.deinit(gpa);
    const listed = listInto(&slab, gpa, folder, std.math.maxInt(u32), false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SourceUnreadable, error.TooLarge, error.SourceChanged, error.NothingToImport, error.Stopping, error.WriteFailed => return error.NotThere,
    };
    for (slab.spans.items[listed.start..listed.end]) |span| {
        const z = slab.nameZ(span);
        const m = statAt(parent, z.ptr) catch continue;
        if (m.dev == child.dev and m.ino == child.ino) return gpa.dupe(u8, z);
    }
    return error.NotThere;
}

/// What a name that could not be read both ways ends the walk with.
fn composeError(err: compose.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Read one way alone, the walk could send what Git ignores.
        error.Unavailable => error.SourceUnreadable,
    };
}

/// The path a file of patterns was reached by, links and all, and how far it may lead.
const Led = struct { path: []const u8, reach: *const Reach };

/// The bytes of the regular file `name` under `dir`, read whole; null when there is none, when it
/// is no plain file, or when it is a link and `links` are not followed: Git follows none for a
/// `.gitignore`, and follows them for what it keeps in its own directory. One that cannot be read
/// whole fails: the walk never goes on without its patterns.
fn readPatternFile(gpa: std.mem.Allocator, dir: Fd, name: [*:0]const u8, opts: *const Options, links: Links, led: ?Led) Error!?[]u8 {
    const max = opts.limits.ignore_file;
    const m = statWith(dir, name, links) catch |err| switch (err) {
        error.NotFound => return null,
        error.AccessDenied, error.Failed => return stopAt(opts, dir, name, unreadable),
    };
    switch (m.kind) {
        .file => {},
        .symlink, .directory, .other => return null,
    }
    if (m.dataless) return stopAt(opts, dir, name, in_icloud);
    if (m.size > max) return stopAt(opts, dir, name, too_large);
    const fd = openWith(dir, name, .file, links) catch return stopAt(opts, dir, name, unreadable);
    defer sys.close(fd);
    const now = statAt(fd, null) catch return stopAt(opts, dir, name, unreadable);
    if (!now.sameFile(m)) return error.SourceChanged;
    if (led) |l| if (!l.reach.covers(fd, now, l.path, .patterns)) return stopBeyond(opts, fd, l.path, null);
    return readWhole(gpa, fd, now, max) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SourceChanged => error.SourceChanged,
        error.Unreadable => stopAt(opts, dir, name, unreadable),
    };
}

/// `readPatternFile` for one that holds patterns, each of which the matcher takes.
fn readPatterns(gpa: std.mem.Allocator, dir: Fd, name: [*:0]const u8, opts: *const Options, links: Links, led: ?Led) Error!?[]u8 {
    const bytes = (try readPatternFile(gpa, dir, name, opts, links, led)) orelse return null;
    if (ignore.readsWhole(bytes)) return bytes;
    gpa.free(bytes);
    return stopAt(opts, dir, name, too_complex);
}

/// The repository a folder is the top of, as Git tells one (`is_git_directory`): its Git
/// directory has a `HEAD` Git takes (`headOf`), and `objects` and `refs`, where its `commondir`
/// says or in itself, that may be entered. A `.git` that leads to none makes no repository: the
/// one above goes on through it.
const Repository = struct {
    /// The Git directory: the `.git` folder, or the folder a `.git` file names.
    gitdir: Fd,
    /// Where `info` and the objects are when it is not there: a linked worktree's `commondir`.
    common: ?Fd,
    /// The ref its `HEAD` names, empty for a commit; null when that cannot be told.
    head_buf: [head_max]u8 = undefined,
    head_len: ?usize = null,
    /// Whether it is made as Git makes one. Where it is not, Git may take its folder for a part of
    /// the repository above, now or in another version, and what either reading ignores stays
    /// behind.
    plain: bool = true,

    fn open(gpa: std.mem.Allocator, top: Fd, opts: *const Options) Error!?Repository {
        var found: Repository = .{ .gitdir = undefined, .common = null };
        found.gitdir = (try openGitDir(gpa, top, opts, &found.plain)) orelse return null;
        var kept = false;
        defer if (!kept) found.close();
        if (hasKind(found.gitdir, "commondir", .file, .followed)) {
            found.common = (try openCommonDir(gpa, found.gitdir, opts, &found.plain)) orelse return null;
        }
        switch (headOf(found.gitdir, &found.head_buf)) {
            .none => return null,
            .unread => found.plain = false,
            .unknown => {},
            .ref => |named| {
                // The ref stands somewhere in what was read: it is moved to where it is kept.
                std.mem.copyForwards(u8, &found.head_buf, named);
                found.head_len = named.len;
            },
        }
        for ([_][*:0]const u8{ "objects", "refs" }) |name| {
            if (!mayEnter(found.shared(), name)) return null;
            if (!hasKind(found.shared(), name, .directory, .followed)) found.plain = false;
        }
        kept = true;
        return found;
    }

    fn close(r: Repository) void {
        if (r.common) |fd| sys.close(fd);
        sys.close(r.gitdir);
    }

    fn shared(r: Repository) Fd {
        return r.common orelse r.gitdir;
    }

    fn head(r: *const Repository) ?[]const u8 {
        return r.head_buf[0 .. r.head_len orelse return null];
    }

    /// What it tracks. Without an index that can be read, nothing: what a pattern ignores stays
    /// behind.
    fn readIndex(r: Repository, gpa: std.mem.Allocator, opts: *const Options) Error!Index {
        const m = statAt(r.gitdir, "index") catch return .{};
        switch (m.kind) {
            .file => {},
            .symlink, .directory, .other => return .{},
        }
        if (m.dataless or m.size > opts.limits.index_file) return .{};
        const fd = openAt(r.gitdir, "index", .file) catch return .{};
        defer sys.close(fd);
        const now = statAt(fd, null) catch return .{};
        const bytes = readWhole(gpa, fd, now, opts.limits.index_file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SourceChanged => return error.SourceChanged,
            error.Unreadable => return .{},
        };
        defer gpa.free(bytes);
        return Index.read(gpa, bytes) catch |err| composeError(err);
    }

    /// The patterns of its `info/exclude`, each link on the way followed.
    fn infoExclude(r: Repository, gpa: std.mem.Allocator, opts: *const Options, reach: *const Reach) Error!?[]u8 {
        const info = (try openDirFollowing(r.shared(), "info", opts)) orelse return null;
        defer sys.close(info);
        var dir_buf: [sys.path_max]u8 = undefined;
        var buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&buf, "{s}/info/exclude", .{realPathOf(r.shared(), &dir_buf) orelse ""}) catch return stopAt(opts, info, "exclude", unreadable);
        return readPatterns(gpa, info, "exclude", opts, .followed, .{ .path = path, .reach = reach });
    }
};

/// `Repository.plain` of the one the folder open on `fd` is the top of; null when it is of none.
fn topOf(gpa: std.mem.Allocator, fd: Fd, opts: *const Options) Error!?bool {
    const repository = (try Repository.open(gpa, fd, opts)) orelse return null;
    defer repository.close();
    return repository.plain;
}

/// What the `.git` of the folder `top` leads to: the folder itself, or the one its file names
/// (`gitdir: <path>`, read from `top` when relative); null when that is no folder.
fn openGitDir(gpa: std.mem.Allocator, top: Fd, opts: *const Options, plain: *bool) Error!?Fd {
    const m = statWith(top, ".git", .followed) catch |err| switch (err) {
        error.NotFound => return null,
        error.AccessDenied, error.Failed => return stopAt(opts, top, ".git", unreadable),
    };
    switch (m.kind) {
        .directory => return openDirFollowing(top, ".git", opts),
        .file => {},
        .symlink, .other => return null,
    }
    const bytes = (try readPatternFile(gpa, top, ".git", opts, .followed, null)) orelse return null;
    defer gpa.free(bytes);
    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, bytes, prefix)) return null;
    return openNamed(top, bytes[prefix.len..], opts, plain);
}

/// The common directory that the `commondir` of the Git directory `gitdir` names (a linked
/// worktree's: where `info` and the objects are), read from `gitdir` when relative; null when it
/// has none.
fn openCommonDir(gpa: std.mem.Allocator, gitdir: Fd, opts: *const Options, plain: *bool) Error!?Fd {
    const bytes = (try readPatternFile(gpa, gitdir, "commondir", opts, .followed, null)) orelse return null;
    defer gpa.free(bytes);
    return openNamed(gitdir, bytes, opts, plain);
}

/// The folder that `text`, all of a `.git` file's path or of a `commondir`, names from `dir`. Git
/// takes the line ends off it, then reads it up to its first zero byte, which it never writes: one
/// that has any is not `plain`.
fn openNamed(dir: Fd, text: []const u8, opts: *const Options, plain: *bool) Error!?Fd {
    const whole = std.mem.trimEnd(u8, text, "\r\n");
    if (whole.len == 0) return null;
    const path = std.mem.sliceTo(whole, 0);
    if (path.len < whole.len) plain.* = false;
    return openDirFollowing(dir, if (path.len == 0) "." else path, opts);
}

/// The folder `path` names from `dir`, its links followed as Git follows them; null when it is
/// not there.
fn openDirFollowing(dir: Fd, path: []const u8, opts: *const Options) Error!?Fd {
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{path}) catch return error.SourceUnreadable;
    while (true) {
        const fd = c.openat(dir, z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true });
        if (fd >= 0) return fd;
        switch (c.errno(fd)) {
            .INTR => continue,
            .NOENT, .NOTDIR, .LOOP => return null,
            else => return if (path[0] == '/') stopOver(opts, path, null, unreadable) else stopAt(opts, dir, z.ptr, unreadable),
        }
    }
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

/// The patterns of the excludes file at `path`, which `asked` names; null when it is not there.
fn readExcludesFile(gpa: std.mem.Allocator, path: []const u8, opts: *const Options, asked: ?Asked, reach: ?*const Reach) Error!?[]u8 {
    const file = (try readUserFile(gpa, path, opts, asked, reach, .patterns)) orelse return null;
    if (ignore.readsWhole(file.bytes)) return file.bytes;
    gpa.free(file.bytes);
    return stopOver(opts, path, asked, too_complex);
}

/// What Git's configs say of a repository, or of a folder in none: the machine's
/// (`Options.system_configs`), the user's (`$XDG_CONFIG_HOME` or `~/.config`, `git/config`, then
/// `~/.gitconfig`) and the repository's own.
const Settings = struct {
    /// The excludes files in force. Git reads one; where Ravine cannot tell which, or where the
    /// repository's stands in place of the user's, each is read, and what any of them ignores
    /// stays behind.
    excludes: std.ArrayList(Patterns) = .empty,
    /// The ways to match case: the disk's own, and any other a config may ask for. What is ignored
    /// in either stays behind.
    exact: bool = true,
    folded: bool = false,
    /// The patterns of the repository's `info/exclude`.
    info: ?Patterns = null,
    /// What Git goes by, which only what is said of the folder chosen asks: its one excludes file,
    /// and its way to match case, both where Ravine cannot tell.
    git: struct { excludes: ?usize = null, exact: bool = true, folded: bool = false } = .{},
    /// What the repository tracks, whatever its patterns say.
    index: Index = .{},

    /// The patterns of one file, which apply from the top of the repository.
    const Patterns = struct {
        bytes: []u8,
        list: std.ArrayList(ignore.Pattern) = .empty,
        /// Whether one of them is read otherwise by some Gits (`ignore.Git`).
        cuts: bool = false,

        /// Those of `bytes`, which it owns from here on.
        fn of(gpa: std.mem.Allocator, bytes: []u8) ignore.ParseError!Patterns {
            var p: Patterns = .{ .bytes = bytes };
            errdefer p.deinit(gpa);
            try ignore.parse(gpa, &p.list, .top, bytes);
            p.cuts = ignore.cutsIn(p.list.items) > 0;
            return p;
        }

        fn deinit(p: *Patterns, gpa: std.mem.Allocator) void {
            p.list.deinit(gpa);
            gpa.free(p.bytes);
        }
    };

    fn deinit(s: *Settings, gpa: std.mem.Allocator) void {
        for (s.excludes.items) |*e| e.deinit(gpa);
        s.excludes.deinit(gpa);
        if (s.info) |*info| info.deinit(gpa);
        s.index.deinit();
    }

    /// Reads them for the repository whose top is `top`; with none, only the user's.
    fn read(gpa: std.mem.Allocator, opts: *const Options, repository: ?*const Repository, top: Fd) Error!Settings {
        var where: Config.Where = .{};
        if (repository) |r| {
            where.top = realPathOf(top, &where.top_buf) orelse return stop(opts, "The path of the folder you import cannot be read.", .{});
            where.gitdir = realPathOf(r.gitdir, &where.gitdir_buf) orelse return stop(opts, "The path of the .git of {s} cannot be read.", .{where.top.?});
            where.head = r.head();
        }
        // Git's folder of the XDG layout: `$XDG_CONFIG_HOME/git` when it is set, else `~/.config/git`.
        var xdg_buf: sys.PathBuf = undefined;
        const xdg_git: ?[]const u8 = blk: {
            if (opts.xdg_config_home) |x| if (x.len > 0 and x[0] == '/') {
                break :blk sys.pathZ(&xdg_buf, "{s}/git", .{x}) catch return error.SourceUnreadable;
            };
            const home = opts.home orelse break :blk null;
            break :blk sys.pathZ(&xdg_buf, "{s}/.config/git", .{home}) catch return error.SourceUnreadable;
        };
        var buf: sys.PathBuf = undefined;
        var user: Config = .{ .gpa = gpa, .opts = opts, .where = &where, .to_default = true };
        defer user.deinit();
        // Git reads its machine's config before the person's, whose settings take the place of its
        // own. Which of these is that of the Git in use is not known.
        user.doubted = true;
        for (opts.system_configs) |path| try user.read(path, null);
        user.doubted = false;
        if (xdg_git) |d| try user.read(sys.pathZ(&buf, "{s}/config", .{d}) catch return error.SourceUnreadable, null);
        if (opts.home) |home| try user.read(sys.pathZ(&buf, "{s}/.gitconfig", .{home}) catch return error.SourceUnreadable, null);

        // What the person's configs name, a project's may name too.
        for (user.excludes.items) |*named| try user.know(named.path, .patterns);
        var reach: ?Reach = if (repository) |r| try Reach.init(opts, r, top, &user.known) else null;
        var s: Settings = .{};
        errdefer s.deinit(gpa);
        var own: Config = .{ .gpa = gpa, .opts = opts, .where = &where, .reach = if (reach) |*r| r else null };
        defer own.deinit();
        if (repository) |r| {
            var dir_buf: [sys.path_max]u8 = undefined;
            const shared = realPathOf(r.shared(), &dir_buf) orelse return stop(opts, "The path of the .git of {s} cannot be read.", .{where.top.?});
            try own.read(sys.pathZ(&buf, "{s}/config", .{shared}) catch return error.SourceUnreadable, null);
            const each_its_own = own.worktree_config;
            const placed = own.versioned and (r.common == null or each_its_own);
            // Git reads no config of a worktree beside one that `placed` passes over.
            const without = if (own.versioned) null else own.in_force;
            if (each_its_own) try own.read(sys.pathZ(&buf, "{s}/config.worktree", .{where.gitdir.?}) catch return error.SourceUnreadable, null);
            if (without) |in_force| own.in_force = in_force;
            // The config a linked worktree shares says where the repository's own files are, and
            // Git goes by it in the linked one only where each may have a config of its own.
            if (placed) try own.checkWorktree(r.common != null or isSubmodules(where.gitdir.?));
        }

        const excludes_by: *const Config = switch (own.in_force.excludes) {
            .unset => &user,
            .default, .none, .file, .unknown => &own,
        };
        for ([_]*const Config{ &user, &own }) |config| {
            for (config.excludes.items, 0..) |*named, i| {
                if (named.replaced) if (config.reach) |from| if (!from.inRepository(named.path)) continue;
                const added = try s.addExcludes(gpa, opts, named.path, named.asked(), config.reach);
                switch (excludes_by.in_force.excludes) {
                    .file => |n| if (config == excludes_by and n == i) {
                        s.git.excludes = added;
                    },
                    .unset, .default, .none, .unknown => {},
                }
            }
        }
        if (repository) |r| s.index = try r.readIndex(gpa, opts);
        if (repository) |r| if (try r.infoExclude(gpa, opts, &reach.?)) |bytes| {
            s.info = try patternsOf(gpa, bytes);
        };
        if (user.to_default or own.to_default) if (xdg_git) |d| {
            const added = try s.addExcludes(gpa, opts, sys.pathZ(&buf, "{s}/ignore", .{d}) catch return error.SourceUnreadable, null, null);
            switch (excludes_by.in_force.excludes) {
                .unset, .default => s.git.excludes = added,
                .none, .file, .unknown => {},
            }
        };
        // The disk's way stays whatever a config says: one that came with the folder could say to
        // Ravine what it does not say to Git. Where none says anything Git tells case apart, as in
        // a repository made on Linux; outside a repository there is only the disk to go by.
        const disk_folds = caseInsensitive(top);
        const said = user.exact or user.folded or own.exact or own.folded;
        s.folded = disk_folds or user.folded or own.folded;
        s.exact = !disk_folds or user.exact or own.exact or (repository != null and !said);
        const case = switch (own.in_force.case) {
            .unset => user.in_force.case,
            .exact, .folded, .unknown => |case| case,
        };
        s.git.exact, s.git.folded = switch (case) {
            .unset, .exact => .{ true, false },
            .folded => .{ false, true },
            .unknown => .{ true, true },
        };
        return s;
    }

    /// Its place in `excludes`; null when it is not there.
    fn addExcludes(s: *Settings, gpa: std.mem.Allocator, opts: *const Options, path: []const u8, asked: ?Asked, reach: ?*const Reach) Error!?usize {
        const bytes = (try readExcludesFile(gpa, path, opts, asked, reach)) orelse return null;
        var patterns = try patternsOf(gpa, bytes);
        errdefer patterns.deinit(gpa);
        try s.excludes.append(gpa, patterns);
        return s.excludes.items.len - 1;
    }

    fn patternsOf(gpa: std.mem.Allocator, bytes: []u8) Error!Patterns {
        return Patterns.of(gpa, bytes) catch |err| switch (err) {
            // A file is read only when the matcher takes all of it (`ignore.readsWhole`).
            error.TooComplex => error.SourceUnreadable,
            error.OutOfMemory => error.OutOfMemory,
        };
    }
};

/// How far the Git files that came with a folder may lead: which files of the Mac their configs may
/// name, and their links lead to. A person's own configs may name any.
const Reach = struct {
    opts: *const Options,
    /// Where the repository is: its top, its Git directory and, for a linked worktree, the
    /// repository it is one of. Their real paths.
    dirs_buf: [4][sys.path_max]u8 = undefined,
    dirs_len: [4]usize = undefined,
    dirs: usize = 0,
    known: *const std.ArrayList(Known),

    /// What a file is read as.
    const Role = enum { config, patterns };
    /// A file the person's configs are or name, by device and inode.
    const Known = struct { dev: u64, ino: u64, role: Role };

    fn init(opts: *const Options, repository: *const Repository, top: Fd, known: *const std.ArrayList(Known)) Error!Reach {
        var r: Reach = .{ .opts = opts, .known = known };
        try r.addDir(top);
        try r.addDir(repository.gitdir);
        const common = repository.common orelse return r;
        // Git keeps a linked worktree's directory in the repository's own. One that is elsewhere
        // only says that it belongs to that repository.
        try r.addDir(common);
        const at = r.dir(2);
        if (!isIn(r.dir(1), at)) {
            r.dirs = 2;
        } else if (std.mem.eql(u8, std.fs.path.basenamePosix(at), ".git")) {
            const main = std.fs.path.dirnamePosix(at) orelse return r;
            @memcpy(r.dirs_buf[3][0..main.len], main);
            r.dirs_len[3] = main.len;
            r.dirs = 4;
        }
        return r;
    }

    fn addDir(r: *Reach, fd: Fd) Error!void {
        const path = realPathOf(fd, &r.dirs_buf[r.dirs]) orelse return stop(r.opts, "The path of a folder of the repository cannot be read.", .{});
        r.dirs_len[r.dirs] = path.len;
        r.dirs += 1;
    }

    fn dir(r: *const Reach, i: usize) []const u8 {
        return r.dirs_buf[i][0..r.dirs_len[i]];
    }

    fn isIn(path: []const u8, folder: []const u8) bool {
        return std.mem.startsWith(u8, path, folder) and (path.len == folder.len or path[folder.len] == '/' or folder.len == 1);
    }

    /// Whether `real`, a real path, is in the repository.
    fn isOwn(r: *const Reach, real: []const u8) bool {
        for (0..r.dirs) |i| {
            if (isIn(real, r.dir(i))) return true;
        }
        return false;
    }

    /// Whether what `path` leads to is there, in the repository.
    fn inRepository(r: *const Reach, path: []const u8) bool {
        var buf: [sys.path_max]u8 = undefined;
        return r.isOwn(realPath(path, &buf) orelse return false);
    }

    /// Whether the file open on `fd`, which `m` describes and `path` led to, may be read as `role`.
    fn covers(r: *const Reach, fd: Fd, m: Meta, path: []const u8, role: Role) bool {
        for (r.known.items) |known| {
            if (known.dev == m.dev and known.ino == m.ino and known.role == role) return true;
        }
        var real_buf: [sys.path_max]u8 = undefined;
        const real = realPathOf(fd, &real_buf) orelse return false;
        if (r.isOwn(real) or isGitFile(real, role) or r.isKept(real, role)) return true;
        // A link in the person's own setup is theirs, wherever it leads.
        var folder_buf: [sys.path_max]u8 = undefined;
        const folder = realPath(std.fs.path.dirnamePosix(path) orelse "/", &folder_buf) orelse return false;
        var named_buf: sys.PathBuf = undefined;
        return r.isKept(sys.pathZ(&named_buf, "{s}/{s}", .{ folder, std.fs.path.basenamePosix(path) }) catch return false, role);
    }

    /// Whether `path` is where another repository keeps its patterns, or its config, as those that
    /// share one Git directory through links have it.
    fn isGitFile(path: []const u8, role: Role) bool {
        const name = std.fs.path.basenamePosix(path);
        const folder = std.fs.path.dirnamePosix(path) orelse return false;
        return isGitDirAt(switch (role) {
            .patterns => if (std.mem.eql(u8, name, "exclude") and std.mem.eql(u8, std.fs.path.basenamePosix(folder), "info")) std.fs.path.dirnamePosix(folder) orelse return false else return false,
            .config => if (isConfigName(name, false)) folder else return false,
        });
    }

    /// Whether `path` is where a person keeps their Git setup: `~/.gitconfig`, `~/.gitignore` and
    /// names that start so, and Git's folder of the XDG layout, but for the passwords Git may keep
    /// there.
    fn isKept(r: *const Reach, path: []const u8, role: Role) bool {
        var buf: [sys.path_max]u8 = undefined;
        const name = std.fs.path.basenamePosix(path);
        const folder = std.fs.path.dirnamePosix(path) orelse return false;
        if (r.opts.home) |home| if (realPath(home, &buf)) |at| {
            if (std.mem.eql(u8, folder, at) and switch (role) {
                .config => std.mem.eql(u8, name, ".gitconfig"),
                .patterns => std.mem.startsWith(u8, name, ".gitignore"),
            }) return true;
        };
        if (sameName(name, "credentials", true)) return false;
        switch (role) {
            .config => {},
            .patterns => if (sameName(name, "config", true)) return false,
        }
        for ([_]struct { ?[]const u8, []const u8 }{ .{ r.opts.xdg_config_home, "git" }, .{ r.opts.home, ".config/git" } }) |place| {
            const base = place[0] orelse continue;
            if (base.len == 0 or base[0] != '/') continue;
            var joined: sys.PathBuf = undefined;
            const at = realPath(sys.pathZ(&joined, "{s}/{s}", .{ base, place[1] }) catch continue, &buf) orelse continue;
            if (isIn(path, at)) return true;
        }
        return false;
    }

    const beyond = "is neither in the repository nor a part of your own Git setup made for this: Ravine reads no such file for a project. Take it out of the project's Git files, or copy its rules into the project's .gitignore";
};

/// Git's bound on nested includes (`MAX_INCLUDE_DEPTH`): Git refuses a deeper chain.
const include_depth_max = 10;
/// The most files of config read for one repository, includes counted: what includes may fan out
/// to.
const config_files_max = 64;

/// The user's Git config, or a repository's own, read as Git reads it for the keys that say what is
/// ignored: each `include.path` and each `includeIf.<condition>.path` whose condition holds is read
/// where it stands, so that in the user's a value set after an include wins over the include's. No
/// answer rests on this reader being Git's to the last corner: a config that came with the folder
/// can only add to what stays behind, and a line of it that Git may read otherwise ends the walk. A
/// cycle of includes or a chain deeper than Git's bound ends the walk, as Git refuses it; an include that
/// is not there is passed over, as Git does.
const Config = struct {
    gpa: std.mem.Allocator,
    opts: *const Options,
    where: *const Where,
    /// What a config that came with the folder may name; null for the user's own, which may name
    /// any file.
    reach: ?*const Reach = null,
    /// The files the user's own configs are and name, whether a condition holds or not.
    known: std.ArrayList(Reach.Known) = .empty,
    files: u32 = 0,
    /// The files being read, outermost first, by device and inode: one named again is a cycle.
    open: [include_depth_max + 1][2]u64 = undefined,
    depth: usize = 0,
    /// In a config of the machine, below an include whose condition Ravine cannot tell, or at a value
    /// that some Gits read otherwise: what is read there may hold for Git.
    doubted: bool = false,
    /// What `core.excludesFile` names. Git reads the last one set, and in the person's own configs
    /// each takes the place of those before it, but where `doubted`. A config that came with the
    /// folder takes none out: what looks like the last one to Ravine may not be the last to Git. It
    /// only marks those before it as `replaced`.
    excludes: std.ArrayList(Named) = .empty,
    /// Git's default file may be the one in force: none is set, or an optional one is not there.
    to_default: bool = false,
    /// The ways to match case that `core.ignoreCase` asks for, each time it is set: both where
    /// `doubted`, or when it is no boolean.
    exact: bool = false,
    folded: bool = false,
    /// `extensions.worktreeConfig`, set in the file itself: Git follows no include for it.
    worktree_config: bool = false,
    /// `core.repositoryformatversion` is set in the file itself, to no number below zero: without it
    /// Git passes over what else the file says of the repository, `core.worktree` with it. One that
    /// Git does not read, or does not know, counts as set: Git then works in no such repository.
    versioned: bool = false,
    /// `core.worktree`, the last one set in the files themselves: Git follows no include for it
    /// either. Its `path` is as it is written.
    worktree: ?Named = null,

    /// What Git goes by, where the lists above hold all that it may go by.
    in_force: InForce = .{},

    /// Each is what the last line that sets it says, `unknown` below a condition Ravine cannot tell.
    const InForce = struct {
        excludes: union(enum) {
            unset,
            /// Git's default file.
            default,
            none,
            /// The one at this place in `Config.excludes`.
            file: usize,
            unknown,
        } = .unset,
        case: enum { unset, exact, folded, unknown } = .unset,
    };

    /// The repository the config is read for, which conditions ask about; nothing in none.
    const Where = struct {
        top: ?[]const u8 = null,
        gitdir: ?[]const u8 = null,
        /// `Repository.head`.
        head: ?[]const u8 = null,
        top_buf: [sys.path_max]u8 = undefined,
        gitdir_buf: [sys.path_max]u8 = undefined,
    };

    /// A path a config names, and the line that does.
    const Named = struct {
        path: []u8,
        config: []u8,
        line: usize,
        /// An excludes file that a later line of the same config takes the place of, with no
        /// condition between the two. One outside the repository is then not read: Git reads
        /// none, and a project may not name it.
        replaced: bool = false,

        /// `path`, which it owns from here on, named at `by`.
        fn at(gpa: std.mem.Allocator, path: []u8, by: Asked) error{OutOfMemory}!Named {
            errdefer gpa.free(path);
            return .{ .path = path, .config = try gpa.dupe(u8, by.config), .line = by.line };
        }

        fn asked(n: *const Named) Asked {
            return .{ .config = n.config, .line = n.line };
        }

        fn free(n: Named, gpa: std.mem.Allocator) void {
            gpa.free(n.path);
            gpa.free(n.config);
        }
    };

    fn deinit(g: *Config) void {
        if (g.worktree) |w| w.free(g.gpa);
        for (g.excludes.items) |e| e.free(g.gpa);
        g.excludes.deinit(g.gpa);
        g.known.deinit(g.gpa);
    }

    /// Notes the file at `path`, when it is there, as one the user's setup names.
    fn know(g: *Config, path: []const u8, role: Reach.Role) error{OutOfMemory}!void {
        var buf: sys.PathBuf = undefined;
        const z = sys.pathZ(&buf, "{s}", .{path}) catch return;
        const m = statWith(c.AT.FDCWD, z.ptr, .followed) catch return;
        try g.known.append(g.gpa, .{ .dev = m.dev, .ino = m.ino, .role = role });
    }

    fn read(g: *Config, path: []const u8, asked: ?Asked) Error!void {
        const file = (try readUserFile(g.gpa, path, g.opts, asked, g.reach, .config)) orelse return;
        defer g.gpa.free(file.bytes);
        if (g.reach == null) try g.known.append(g.gpa, .{ .dev = file.meta.dev, .ino = file.meta.ino, .role = .config });
        for (g.open[0..g.depth]) |id| {
            if (id[0] == file.meta.dev and id[1] == file.meta.ino) return stopOver(g.opts, path, asked, "includes itself");
        }
        g.files += 1;
        if (g.depth > include_depth_max or g.files > config_files_max) return stopOver(g.opts, path, asked, "is one Git config too many: each includes another");
        g.open[g.depth] = .{ file.meta.dev, file.meta.ino };
        g.depth += 1;
        defer g.depth -= 1;
        var r: remotes.Reader = .init(g.gpa, file.bytes);
        defer r.deinit();
        var by: Asked = .{ .config = path, .line = 1 };
        // The first of `excludes` that a line of this file replaces.
        var since = g.excludes.items.len;
        while (try r.next()) |line| {
            defer by.line += std.mem.count(u8, file.bytes[line.start..line.end], "\n");
            // Read otherwise than Git reads it, a line could hide what Git ignores. A person's own
            // is read as far as it can be: no one else wrote it.
            if (line.odd) |at| if (g.reach != null) return stop(g.opts, "Line {d} of {s} is not written as Git writes one, so Ravine cannot tell what Git ignores here. Correct the line, or take it out.", .{ by.line + std.mem.count(u8, file.bytes[line.start..at], "\n"), path });
            const e = switch (line.kind) {
                .other, .section => continue,
                .entry => |e| e,
            };
            const section = e.header.name;
            if (e.header.sub) |condition| {
                if (!is(section, "includeif") or !is(e.key, "path")) continue;
                switch (try g.holds(condition, by)) {
                    .no => if (g.reach == null) {
                        const named = (try g.resolve(e.value orelse continue, std.fs.path.dirnamePosix(path) orelse "/", by)) orelse continue;
                        defer g.gpa.free(named);
                        try g.know(named, .config);
                    },
                    .yes => try g.takeBoth(include, e, by),
                    .unknown => {
                        const before = g.doubted;
                        g.doubted = true;
                        defer g.doubted = before;
                        try g.takeBoth(include, e, by);
                    },
                }
                since = g.excludes.items.len;
            } else if (is(section, "include") and is(e.key, "path")) {
                try g.takeBoth(include, e, by);
            } else if (is(section, "core") and is(e.key, "excludesfile")) {
                if (e.value == null) continue;
                if (g.reach != null) for (g.excludes.items[since..]) |*before| {
                    before.replaced = true;
                };
                try g.takeBoth(setExcludes, e, by);
            } else if (is(section, "core") and is(e.key, "ignorecase")) {
                const says = boolean(e.value);
                if (g.doubted or says != true) g.exact = true;
                if (g.doubted or says != false) g.folded = true;
                g.in_force.case = if (g.doubted or says == null) .unknown else if (says.?) .folded else .exact;
            } else if (is(section, "extensions") and is(e.key, "worktreeconfig") and g.depth == 1) {
                g.worktree_config = boolean(e.value) orelse true;
            } else if (is(section, "core") and is(e.key, "repositoryformatversion") and g.depth == 1) {
                const number = std.mem.trimEnd(u8, e.value orelse "", "kKmMgG");
                g.versioned = if (std.fmt.parseInt(i64, number, 0)) |n| n >= 0 else |_| true;
            } else if (is(section, "core") and is(e.key, "worktree") and g.depth == 1) {
                const named: Named = try .at(g.gpa, try g.gpa.dupe(u8, e.value orelse continue), by);
                if (g.worktree) |before| before.free(g.gpa);
                g.worktree = named;
            }
        }
    }

    /// Ends the walk when the `core.worktree` in force puts the repository's files elsewhere than in
    /// the folder that holds its `.git`: Git then takes its patterns from there. That of a submodule
    /// or a linked worktree, `placed` by Git, may name a folder that was moved or copied since: it
    /// ends the walk only when the files start above, where Git reads patterns the walk does not.
    fn checkWorktree(g: *const Config, placed: bool) Error!void {
        const by = g.worktree orelse return;
        const gitdir = g.where.gitdir orelse return;
        const top = g.where.top orelse return;
        var path_buf: sys.PathBuf = undefined;
        const path = if (by.path.len > 0 and by.path[0] == '/') by.path else sys.pathZ(&path_buf, "{s}/{s}", .{ gitdir, by.path }) catch by.path;
        // By what it is: a path may spell the folder's name otherwise than the disk does.
        if (isFolder(path, top)) return;
        var real_buf: [sys.path_max]u8 = undefined;
        const real = realPath(path, &real_buf);
        if (placed and !(if (real) |at| Reach.isIn(top, at) else false)) return;
        return stop(g.opts, "Line {d} of {s} says that the files of the repository in {s} start at {s}, and Ravine reads what Git ignores from the folder of the .git alone. Take the line out, then import again.", .{ by.line, by.config, top, real orelse path });
    }

    /// Whether both paths lead to one folder.
    fn isFolder(a: []const u8, b: []const u8) bool {
        var bufs: [2]sys.PathBuf = undefined;
        var metas: [2]Meta = undefined;
        for ([_][]const u8{ a, b }, &bufs, &metas) |path, *buf, *m| {
            m.* = statWith(c.AT.FDCWD, sys.pathZ(buf, "{s}", .{path}) catch return false, .followed) catch return false;
        }
        return metas[0].sameFile(metas[1]);
    }

    fn is(got: []const u8, key: []const u8) bool {
        return std.ascii.eqlIgnoreCase(got, key);
    }

    /// What Git takes `value` for as a boolean; null when it takes it for none.
    fn boolean(value: ?[]const u8) ?bool {
        const v = value orelse return true;
        if (v.len == 0) return false;
        for ([_][]const u8{ "true", "yes", "on" }) |word| if (is(v, word)) return true;
        for ([_][]const u8{ "false", "no", "off" }) |word| if (is(v, word)) return false;
        return if (std.fmt.parseInt(i64, v, 10)) |n| n != 0 else |_| null;
    }

    /// Has `take` read the path the entry `e` gives, and the one a Git before 2.45 has for it: which
    /// Git the config is for is not known.
    fn takeBoth(g: *Config, comptime take: fn (*Config, []const u8, Asked) Error!void, e: remotes.Entry, by: Asked) Error!void {
        const before = g.doubted;
        defer g.doubted = before;
        if (e.value_before_2_45 != null) g.doubted = true;
        for ([_]?[]const u8{ e.value, e.value_before_2_45 }) |value| if (value) |path| try take(g, path, by);
    }

    fn include(g: *Config, value: []const u8, by: Asked) Error!void {
        const included = (try g.resolve(value, std.fs.path.dirnamePosix(by.config) orelse "/", by)) orelse return;
        defer g.gpa.free(included);
        try g.read(included, by);
    }

    /// Takes `value` for the excludes file: a path from the top of the repository when it names no
    /// folder to start from.
    fn setExcludes(g: *Config, value: []const u8, by: Asked) Error!void {
        const optional = ":(optional)";
        g.in_force.excludes = .none;
        defer if (g.doubted) {
            g.in_force.excludes = .unknown;
        };
        const path = (try g.resolve(if (std.mem.startsWith(u8, value, optional)) value[optional.len..] else value, g.where.top, by)) orelse return;
        const named: Named = try .at(g.gpa, path, by);
        var kept = false;
        defer if (!kept) named.free(g.gpa);
        if (g.reach == null and !g.doubted) {
            for (g.excludes.items) |old| old.free(g.gpa);
            g.excludes.clearRetainingCapacity();
            g.to_default = false;
        }
        if (std.mem.startsWith(u8, value, optional) and !isThere(path)) {
            g.to_default = true;
            g.in_force.excludes = .default;
            return;
        }
        g.in_force.excludes = .{ .file = g.excludes.items.len };
        try g.excludes.append(g.gpa, named);
        kept = true;
    }

    fn isThere(path: []const u8) bool {
        var buf: sys.PathBuf = undefined;
        const z = sys.pathZ(&buf, "{s}", .{path}) catch return true;
        _ = statWith(c.AT.FDCWD, z.ptr, .followed) catch |err| return switch (err) {
            error.NotFound => false,
            error.AccessDenied, error.Failed => true,
        };
        return true;
    }

    /// `value` as a path: absolute, from a home after `~/` or `~user/`, or from `dir` when it is
    /// neither; null when there is no `dir`, or no home.
    fn resolve(g: *const Config, value: []const u8, dir: ?[]const u8, by: Asked) Error!?[]u8 {
        if (value.len == 0) return null;
        if (value[0] == '/') return try g.gpa.dupe(u8, value);
        // The folder Git is installed in, which only that Git knows.
        if (std.mem.startsWith(u8, value, "%(prefix)/")) return stop(g.opts, "Line {d} of {s} names {s}, a file of Git's own installation, which Ravine cannot find.", .{ by.line, by.config, value });
        if (value[0] == '~') {
            const slash = std.mem.indexOfScalar(u8, value, '/') orelse value.len;
            var user_buf: [4096]u8 = undefined;
            const home = if (slash == 1) g.opts.home orelse return null else homeOf(value[1..slash], &user_buf) orelse
                return stop(g.opts, "Line {d} of {s} names {s}, and this machine has no user of that name.", .{ by.line, by.config, value });
            return try std.fmt.allocPrint(g.gpa, "{s}{s}", .{ home, value[slash..] });
        }
        return try std.fmt.allocPrint(g.gpa, "{s}/{s}", .{ dir orelse return null, value });
    }

    fn homeOf(user: []const u8, buf: *[4096]u8) ?[]const u8 {
        var name_buf: [256]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{user}, 0) catch return null;
        var entry: c.passwd = undefined;
        var found: ?*c.passwd = null;
        if (c.getpwnam_r(z.ptr, &entry, buf, buf.len, &found) != 0 or found == null) return null;
        return std.mem.sliceTo(entry.dir orelse return null, 0);
    }

    const Holds = enum { yes, no, unknown };

    /// Whether the condition of the `includeIf` at `by` holds for the repository.
    fn holds(g: *const Config, condition: []const u8, by: Asked) Error!Holds {
        const gitdir = g.where.gitdir orelse return .no;
        if (after(condition, "gitdir:")) |pattern| return g.gitdirHolds(pattern, gitdir, by, false);
        if (after(condition, "gitdir/i:")) |pattern| return g.gitdirHolds(pattern, gitdir, by, true);
        if (after(condition, "onbranch:")) |pattern| {
            const branch = after(g.where.head orelse return .unknown, "refs/heads/") orelse return .no;
            // Git takes what is no branch's name for no branch. A repository that keeps its refs
            // in a table writes `.invalid` in place of its own.
            if (!isBranchName(branch)) return .unknown;
            const whole = try withStars(g.gpa, "", "", pattern);
            defer g.gpa.free(whole);
            return if (ignore.wildmatch(whole, branch, true, false)) .yes else .no;
        }
        // `hasconfig:remote.*.url:` holds for some of the repository's remotes, which another config
        // may add to, and a Git newer than Ravine may know others.
        return .unknown;
    }

    /// Whether Git takes `name` for a branch's (`check_refname_format`).
    fn isBranchName(name: []const u8) bool {
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or part[0] == '.' or std.mem.endsWith(u8, part, ".lock")) return false;
        }
        for (name) |ch| switch (ch) {
            0...' ', 0x7f, '~', '^', ':', '?', '*', '[', '\\' => return false,
            else => {},
        };
        return name[name.len - 1] != '.' and std.mem.indexOf(u8, name, "..") == null and std.mem.indexOf(u8, name, "@{") == null;
    }

    fn after(text: []const u8, prefix: []const u8) ?[]const u8 {
        return if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else null;
    }

    /// `folder`, every byte of it taken as it is, then `start` and `pattern`, with the `**` Git adds
    /// to what ends with a slash.
    fn withStars(gpa: std.mem.Allocator, folder: []const u8, start: []const u8, pattern: []const u8) error{OutOfMemory}![]u8 {
        var whole: std.ArrayList(u8) = .empty;
        errdefer whole.deinit(gpa);
        for (folder) |ch| {
            if (std.mem.indexOfScalar(u8, "*?[\\", ch) != null) try whole.append(gpa, '\\');
            try whole.append(gpa, ch);
        }
        for ([_][]const u8{ start, pattern }) |part| try whole.appendSlice(gpa, part);
        if (std.mem.endsWith(u8, whole.items, "/")) try whole.appendSlice(gpa, "**");
        return whole.toOwnedSlice(gpa);
    }

    /// Whether the pattern `given` matches the repository's Git directory, as Git's
    /// `include_by_gitdir` asks it of the real path. Git asks it too of the path the repository was
    /// reached by, which Ravine does not know: where a letter's case, or a link the pattern names
    /// without a star, could make that match, it is `unknown`.
    fn gitdirHolds(g: *const Config, given: []const u8, gitdir: []const u8, by: Asked, fold: bool) Error!Holds {
        var real_buf: [sys.path_max]u8 = undefined;
        const whole = if (std.mem.startsWith(u8, given, "./"))
            // From the folder the config really is in.
            try withStars(g.gpa, std.fs.path.dirnamePosix(realPath(by.config, &real_buf) orelse by.config) orelse "/", "", given[1..])
        else if (std.mem.startsWith(u8, given, "~")) blk: {
            const expanded = (try g.resolve(given, null, by)) orelse return .no;
            defer g.gpa.free(expanded);
            break :blk try withStars(g.gpa, "", "", expanded);
        } else try withStars(g.gpa, "", if (std.mem.startsWith(u8, given, "/")) "" else "**/", given);
        defer g.gpa.free(whole);
        if (ignore.wildmatch(whole, gitdir, true, fold)) return .yes;
        if (ignore.wildmatch(whole, gitdir, true, true)) return .unknown;
        // The folders before the first star, where links really lead.
        const star = std.mem.indexOfAny(u8, whole, "*?[\\") orelse whole.len;
        const slash = std.mem.lastIndexOfScalar(u8, whole[0..star], '/') orelse return .no;
        const led = realPath(whole[0..slash], &real_buf) orelse return .no;
        const through = try withStars(g.gpa, led, "", whole[slash..]);
        defer g.gpa.free(through);
        return if (ignore.wildmatch(through, gitdir, true, true)) .unknown else .no;
    }
};

/// Where `path` really is, its links followed; null when it is not there.
fn realPath(path: []const u8, buf: *[sys.path_max]u8) ?[]const u8 {
    var zb: sys.PathBuf = undefined;
    const z = sys.pathZ(&zb, "{s}", .{path}) catch return null;
    return sys.realpath(z, buf) catch null;
}

/// A file of settings or patterns outside the root, read whole, and what it is.
const UserFile = struct { bytes: []u8, meta: Meta };

/// A file of the user's own settings, or one a config names at `asked`, its links followed: null
/// when it is not there. What is no plain file is not opened: a config may name a device. With a
/// `reach`, one that it does not cover ends the walk: left unread, a file Git ignores could be sent.
fn readUserFile(gpa: std.mem.Allocator, path: []const u8, opts: *const Options, asked: ?Asked, reach: ?*const Reach, role: Reach.Role) Error!?UserFile {
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{path}) catch return stopOver(opts, path, asked, unreadable);
    const there = statWith(c.AT.FDCWD, z.ptr, .followed) catch |err| switch (err) {
        error.NotFound => return null,
        error.AccessDenied, error.Failed => return stopOver(opts, path, asked, unreadable),
    };
    switch (there.kind) {
        .file => {},
        .other => return if (isNull(there)) .{ .bytes = try gpa.alloc(u8, 0), .meta = there } else stopOver(opts, path, asked, no_file),
        .directory, .symlink => return stopOver(opts, path, asked, no_file),
    }
    if (there.dataless) return stopOver(opts, path, asked, in_icloud);
    if (there.size > opts.limits.ignore_file) return stopOver(opts, path, asked, too_large);
    const fd = while (true) {
        const rc = c.open(z.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true });
        if (rc >= 0) break rc;
        switch (c.errno(rc)) {
            .INTR => continue,
            .NOENT, .NOTDIR => return null,
            else => return stopOver(opts, path, asked, unreadable),
        }
    };
    defer sys.close(fd);
    const m = statAt(fd, null) catch return stopOver(opts, path, asked, unreadable);
    if (!m.sameFile(there)) return error.SourceChanged;
    if (reach) |r| if (!r.covers(fd, m, path, role)) return stopBeyond(opts, fd, path, asked);
    const bytes = readWhole(gpa, fd, m, opts.limits.ignore_file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SourceChanged, error.Unreadable => return stopOver(opts, path, asked, unreadable),
    };
    return .{ .bytes = bytes, .meta = m };
}

/// Ends the walk over the file open on `fd`, which `path` led to and no project may name.
fn stopBeyond(opts: *const Options, fd: Fd, path: []const u8, asked: ?Asked) error{SourceUnreadable} {
    if (asked) |by| return stopOver(opts, path, by, Reach.beyond);
    var buf: [sys.path_max]u8 = undefined;
    return stop(opts, "{s} leads through a link to {s}, which {s}.", .{ path, realPathOf(fd, &buf) orelse "a file elsewhere", Reach.beyond });
}

/// Whether `m` is `/dev/null`, which a config names for no file at all. It is not opened.
fn isNull(m: Meta) bool {
    const none = statWith(c.AT.FDCWD, "/dev/null", .not_followed) catch return false;
    return m.sameFile(none);
}

/// The path the system holds for what `fd` is open on, its links resolved; null when it will not
/// say.
fn realPathOf(fd: Fd, buf: *[sys.path_max]u8) ?[]const u8 {
    if (comptime is_darwin) {
        buf[0] = 0;
        if (c.fcntl(fd, c.F.GETPATH, @as([*]u8, buf)) < 0) return null;
        const got = std.mem.sliceTo(buf, 0);
        return if (got.len == 0 or got.len == buf.len) null else got;
    }
    var proc_buf: [64]u8 = undefined;
    const proc = std.fmt.bufPrintSentinel(&proc_buf, "/proc/self/fd/{d}", .{fd}, 0) catch return null;
    const n = c.readlink(proc.ptr, buf, buf.len);
    if (n <= 0 or n >= buf.len) return null;
    return buf[0..@intCast(n)];
}

/// Whether `name` is the name of a Git directory's config: `config`, or `config.worktree`, which
/// holds a worktree's own settings.
fn isConfigName(name: []const u8, fold: bool) bool {
    return sameName(name, "config", fold) or sameName(name, "config.worktree", fold);
}

/// Whether `dir` holds `name` of kind `kind`.
fn hasKind(dir: Fd, name: [*:0]const u8, kind: Kind, links: Links) bool {
    const m = statWith(dir, name, links) catch return false;
    return kindIndex(m.kind) == kindIndex(kind);
}

/// Whether a `HEAD` is in `fd`, a file or a link, whatever it holds.
fn hasHead(fd: Fd) bool {
    return hasKind(fd, "HEAD", .file, .not_followed) or hasKind(fd, "HEAD", .symlink, .not_followed);
}

/// The most bytes of a `HEAD` that Git looks at.
const head_max = 255;

const Head = union(enum) {
    /// No head for Git.
    none,
    /// It is there and cannot be read, as one that is only in iCloud.
    unread,
    /// A head for Git, that names more than was read.
    unknown,
    /// The ref it names, empty for one that names a commit.
    ref: []const u8,
};

/// What the `HEAD` of the Git directory open on `fd` names, as `validate_headref` tells a head: a
/// link must lead into `refs/`, a file must say `ref: refs/…` or begin with a commit's id.
fn headOf(fd: Fd, buf: *[head_max]u8) Head {
    const m = statAt(fd, "HEAD") catch return .none;
    const text, const linked = switch (m.kind) {
        .symlink => .{ buf[0 .. std.math.cast(usize, c.readlinkat(fd, "HEAD", buf, buf.len)) orelse return .none], true },
        .file => blk: {
            const file = openAt(fd, "HEAD", .file) catch return .unread;
            defer sys.close(file);
            break :blk .{ buf[0 .. sys.preadFull(file, buf, 0) catch return .unread], false };
        },
        .directory, .other => return .none,
    };
    const ref = if (linked) text else if (std.mem.startsWith(u8, text, "ref:")) std.mem.trim(u8, text["ref:".len..], " \t\r\n") else "";
    if (std.mem.startsWith(u8, ref, "refs/")) return if (text.len < buf.len) .{ .ref = ref } else .unknown;
    const id_len = 40;
    if (linked or text.len < id_len) return .none;
    for (text[0..id_len]) |ch| {
        if (!std.ascii.isHex(ch)) return .none;
    }
    return .{ .ref = "" };
}

/// Whether `name` in `dir`, its links followed, may be entered: all that Git asks of the `objects`
/// and `refs` of a Git directory, whatever they are.
fn mayEnter(dir: Fd, name: [*:0]const u8) bool {
    return c.faccessat(dir, name, c.X_OK, 0) == 0;
}

/// Whether `objects` and `refs` are in `fd`, as folders or as Git takes them, or their links there:
/// the projects of an Android tree share theirs through links.
fn hasObjects(fd: Fd) bool {
    for ([_][*:0]const u8{ "objects", "refs" }) |name| {
        if (!hasKind(fd, name, .directory, .followed) and !mayEnter(fd, name)) return false;
    }
    return true;
}

/// Whether the folder open on `fd` is laid out as a Git directory, as Git's `is_git_directory`
/// tells one: a `HEAD`, with `objects` and `refs` folders or a `commondir` that says where they
/// are. A bare repository, a submodule's under `modules/` and a worktree's under `worktrees/`
/// are such folders, whatever their names. A damaged `HEAD` still makes one here: its config may
/// hold credentials all the same.
fn isGitDir(fd: Fd) bool {
    if (!hasHead(fd)) return false;
    return hasKind(fd, "commondir", .file, .followed) or hasObjects(fd);
}

/// Whether the Git directory open on `fd` keeps objects outside itself, where they are not sent
/// with it: behind a link, where its `commondir` says, or in the folders that its `alternates`
/// name, as a clone made with `--shared` has them.
fn borrows(fd: Fd) bool {
    if (hasKind(fd, "objects", .symlink, .not_followed) or hasKind(fd, "commondir", .file, .followed)) return true;
    const m = statWith(fd, "objects/info/alternates", .followed) catch return false;
    return m.size > 0;
}

/// `isGitDir` of the folder at `path`.
fn isGitDirAt(path: []const u8) bool {
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{path}) catch return false;
    const fd = c.open(z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true });
    if (fd < 0) return false;
    defer sys.close(fd);
    return isGitDir(fd);
}

/// Whether the Git directory at `gitdir` is a submodule's: below the `modules` of another, where
/// Git keeps it under the submodule's name, which may hold slashes.
fn isSubmodules(gitdir: []const u8) bool {
    var path = gitdir;
    while (std.fs.path.dirnamePosix(path)) |folder| : (path = folder) {
        if (std.mem.eql(u8, std.fs.path.basenamePosix(folder), "modules") and isGitDirAt(std.fs.path.dirnamePosix(folder) orelse return false)) return true;
    }
    return false;
}

/// Where the folder open on `fd`, which `meta` describes, sits: in a Git directory when it or a
/// folder above it on its volume is one, and in a `.git` folder when it or a folder above it is
/// the `.git` of its parent. At most `max_up` folders above it are looked at.
fn placeOf(fd: Fd, meta: Meta, max_up: u32) Place {
    const is_top = isGitDir(fd);
    var place: Place = .{ .gitdir = is_top, .gitdir_top = is_top };
    var cur_fd = fd;
    var cur = meta;
    var owned: ?Fd = null;
    defer if (owned) |o| sys.close(o);
    var up: u32 = 0;
    while (up < max_up and !place.dot_git) : (up += 1) {
        const parent = openAbove(cur_fd) catch break;
        const pm = statAt(parent, null) catch {
            sys.close(parent);
            break;
        };
        if ((pm.dev == cur.dev and pm.ino == cur.ino) or pm.dev != meta.dev) {
            sys.close(parent);
            break;
        }
        const dot_git: ?Meta = statAt(parent, ".git") catch null;
        if (dot_git) |g| if (g.sameFile(cur)) {
            place.dot_git = true;
            place.gitdir = true;
        };
        if (isGitDir(parent)) {
            place.gitdir = true;
            const logs: ?Meta = statAt(parent, "logs") catch null;
            if (logs) |l| if (l.sameFile(cur)) {
                place.logs = true;
            };
        }
        if (owned) |o| sys.close(o);
        owned = parent;
        cur_fd = parent;
        cur = pm;
    }
    return place;
}

/// Whether the folder open on `fd`, which `meta` describes and which is below a `.git` folder, is
/// the top of a repository or below one that starts under that folder: Git lets a linked worktree
/// stand there, and its patterns hold in it as anywhere.
fn inWorktree(gpa: std.mem.Allocator, fd: Fd, meta: Meta, opts: *const Options) Error!bool {
    var cur_fd = fd;
    var cur = meta;
    var owned: ?Fd = null;
    defer if (owned) |o| sys.close(o);
    var up: u32 = 0;
    while (up < opts.limits.depth) : (up += 1) {
        if (try topOf(gpa, cur_fd, opts) != null) return true;
        const parent = openAbove(cur_fd) catch return false;
        const old = owned;
        owned = parent;
        if (old) |o| sys.close(o);
        const pm = statAt(parent, null) catch return false;
        if (pm.sameFile(cur) or pm.dev != meta.dev) return false;
        const dot_git: ?Meta = statAt(parent, ".git") catch null;
        if (dot_git) |g| if (g.sameFile(cur)) return false;
        cur_fd = parent;
        cur = pm;
    }
    return false;
}

/// Whether the file at `path`, chosen as the root, is a Git config: `config` or
/// `config.worktree` in a Git directory or below one, or `config` in a folder `git`, where
/// `$XDG_CONFIG_HOME` keeps the user's. Its folder is opened, its links followed, only to look at
/// what it is; one that cannot be is taken for a Git directory, which only takes credentials out.
fn isGitConfigFile(path: []const u8, fold: bool, limits: Limits) bool {
    const name = std.fs.path.basenamePosix(path);
    if (sameName(name, ".gitconfig", fold)) return true;
    if (!isConfigName(name, fold)) return false;
    const dir = std.fs.path.dirnamePosix(path) orelse return false;
    if (sameName(name, "config", fold) and sameName(std.fs.path.basenamePosix(dir), "git", fold)) return true;
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{dir}) catch return true;
    const fd = c.open(z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true });
    if (fd < 0) return true;
    defer sys.close(fd);
    const m = statAt(fd, null) catch return true;
    return placeOf(fd, m, limits.depth).gitdir;
}

/// Whether the file `meta` describes, whose real path is `path`, is a log of a Git directory.
fn isLogFile(meta: Meta, path: []const u8, limits: Limits) bool {
    const folder = openThrough(std.fs.path.dirnamePosix(path) orelse return false) catch return false;
    defer sys.close(folder);
    const m = statAt(folder, null) catch return false;
    return hasFile(folder, std.fs.path.basenamePosix(path), meta) and placeOf(folder, m, limits.depth).logs;
}

const NameSpan = struct { off: u32, len: u32 };

/// Reusable contiguous buffer of null-terminated directory entry names, shrunk back on directory
/// exit so deep walks avoid per-entry heap allocations.
const NameSlab = struct {
    bytes: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(NameSpan) = .empty,

    const Mark = struct { bytes: usize, spans: usize };

    fn deinit(self: *NameSlab, gpa: std.mem.Allocator) void {
        self.bytes.deinit(gpa);
        self.spans.deinit(gpa);
    }

    fn mark(self: *const NameSlab) Mark {
        return .{ .bytes = self.bytes.items.len, .spans = self.spans.items.len };
    }

    fn popTo(self: *NameSlab, m: Mark) void {
        self.bytes.shrinkRetainingCapacity(m.bytes);
        self.spans.shrinkRetainingCapacity(m.spans);
    }

    fn nameZ(self: *const NameSlab, s: NameSpan) [:0]const u8 {
        return self.bytes.items[s.off .. s.off + s.len :0];
    }
};

/// Special Git-related entry names observed while reading a directory, avoiding speculative
/// negative `fstatat` probes on ordinary directories.
const DirPresence = struct {
    dot_git: bool = false,
    gitignore: bool = false,
    head: bool = false,
    commondir: bool = false,
    objects: bool = false,
    refs: bool = false,
};

const ListedDir = struct { start: usize, end: usize, has: DirPresence };

/// Reads the names in the folder open on `fd` into `slab`, sorted bytewise, recording whether
/// Git marker entries are present.
fn listInto(slab: *NameSlab, gpa: std.mem.Allocator, fd: Fd, max: u32, fold: bool) Error!ListedDir {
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
    const m = slab.mark();
    errdefer slab.popTo(m);
    var has: DirPresence = .{};
    var count: u32 = 0;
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
        if (count >= max) return error.TooLarge;
        count += 1;
        if (sameName(name, ".git", fold)) {
            has.dot_git = true;
        } else if (sameName(name, ".gitignore", fold)) {
            has.gitignore = true;
        } else if (sameName(name, "HEAD", fold)) {
            has.head = true;
        } else if (sameName(name, "commondir", fold)) {
            has.commondir = true;
        } else if (sameName(name, "objects", fold)) {
            has.objects = true;
        } else if (sameName(name, "refs", fold)) {
            has.refs = true;
        }
        const off = std.math.cast(u32, slab.bytes.items.len) orelse return error.TooLarge;
        const len = std.math.cast(u32, name.len) orelse return error.TooLarge;
        try slab.bytes.ensureUnusedCapacity(gpa, name.len + 1);
        slab.bytes.appendSliceAssumeCapacity(name);
        slab.bytes.appendAssumeCapacity(0);
        try slab.spans.append(gpa, .{ .off = off, .len = len });
    }
    std.mem.sort(NameSpan, slab.spans.items[m.spans..], slab.bytes.items, struct {
        fn lt(buf: []const u8, a: NameSpan, b: NameSpan) bool {
            return std.mem.lessThan(u8, buf[a.off..][0..a.len], buf[b.off..][0..b.len]);
        }
    }.lt);
    return .{ .start = m.spans, .end = slab.spans.items.len, .has = has };
}

/// What a file is, for what is taken out of it.
const Content = enum { plain, git_config, git_log };

/// Where a folder sits with regard to Git's own files.
const Place = struct {
    /// At or below a `.git` folder: Git's patterns do not apply there. The top of a worktree that
    /// stands below one ends it.
    dot_git: bool = false,
    /// At or below a Git directory (`isGitDir`, or a `.git` folder): its `config` and
    /// `config.worktree` files are Git configs, sent without their credentials.
    gitdir: bool = false,
    /// The Git directory itself.
    gitdir_top: bool = false,
    /// At or below the `logs` of a Git directory: its files are logs, sent without their
    /// credentials.
    logs: bool = false,
    /// A folder named `git`, as `$XDG_CONFIG_HOME/git`: its `config` is the user's Git config.
    git_named: bool = false,
    /// Whether Git ignores the folder and tracks something in it: only that is sent of it. A
    /// submodule goes as the repository it is.
    ignored: enum { no, but_for_tracked, but_for_submodule } = .no,

    /// The place of the folder `name` below this one, by its name alone: whether it is a Git
    /// directory by what it holds is `walkDir`'s to add, once it is listed.
    fn child(p: Place, name: []const u8, fold: bool) Place {
        const is_dot_git = sameName(name, ".git", fold);
        return .{
            .dot_git = p.dot_git or is_dot_git,
            .gitdir = p.gitdir or is_dot_git,
            .gitdir_top = is_dot_git,
            .logs = p.logs or (p.gitdir_top and sameName(name, "logs", fold)),
            .git_named = sameName(name, "git", fold),
            .ignored = p.ignored,
        };
    }

    /// What the file `name` here is.
    fn content(p: Place, name: []const u8, fold: bool) Content {
        if (p.logs) return .git_log;
        return if (p.gitConfig(name, fold)) .git_config else .plain;
    }

    /// Whether the file `name` here is a Git config, sent without its credentials: a Git
    /// directory's `config` or `config.worktree`, a `.gitconfig` (a home or a folder of dotfiles
    /// copied), or the `config` of a folder `git`.
    fn gitConfig(p: Place, name: []const u8, fold: bool) bool {
        if (p.gitdir and isConfigName(name, fold)) return true;
        if (sameName(name, ".gitconfig", fold)) return true;
        return p.git_named and sameName(name, "config", fold);
    }
};

/// Follows a link's text through the tree below the root as the system would resolve it, to tell
/// whether it stays inside. `..` climbs the folders actually reached, so a link to `.` or to a
/// folder elsewhere in the tree moves where the rest of the text is read from. A name that is no
/// folder of the root's volume (not there, a file, another volume) is stepped into as text, and
/// what follows it is read lexically: a link that climbs out is never taken for one that stays.
const Resolver = struct {
    gpa: std.mem.Allocator,
    root: Fd,
    dev: u64,
    /// The folders reached below the root, the deepest last.
    stack: std.ArrayList(Level) = .empty,
    hops: u32 = 0,
    steps: u32 = 0,

    /// A folder reached: open when it is one, null when its name was stepped into as text.
    const Level = struct { fd: ?Fd, owned: bool };
    /// The most links followed for one link (`MAXSYMLINKS`): more is a loop, left behind.
    const hops_max = 32;
    /// The most names read for one link, those of the links it follows counted.
    const steps_max = 4096;

    fn deinit(r: *Resolver) void {
        for (r.stack.items) |l| r.release(l);
        r.stack.deinit(r.gpa);
    }

    fn release(_: *const Resolver, l: Level) void {
        if (!l.owned) return;
        if (l.fd) |fd| sys.close(fd);
    }

    fn here(r: *const Resolver) ?Fd {
        const n = r.stack.items.len;
        return if (n == 0) r.root else r.stack.items[n - 1].fd;
    }

    fn follow(r: *Resolver, text: []const u8) error{ Leaves, OutOfMemory }!void {
        if (text.len == 0 or text[0] == '/') return error.Leaves;
        var it = std.mem.splitScalar(u8, text, '/');
        while (it.next()) |part| {
            r.steps += 1;
            if (r.steps > steps_max) return error.Leaves;
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                const l = r.stack.pop() orelse return error.Leaves;
                r.release(l);
                continue;
            }
            try r.step(part);
        }
    }

    fn asText(r: *Resolver) error{OutOfMemory}!void {
        try r.stack.append(r.gpa, .{ .fd = null, .owned = false });
    }

    fn step(r: *Resolver, name: []const u8) error{ Leaves, OutOfMemory }!void {
        const dir = r.here() orelse return r.asText();
        var zb: [1024]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{name}, 0) catch return error.Leaves;
        const m = statAt(dir, z.ptr) catch return r.asText();
        switch (m.kind) {
            .symlink => {
                r.hops += 1;
                if (r.hops > hops_max) return error.Leaves;
                var stack_lb: [1024]u8 = undefined;
                const n = c.readlinkat(dir, z.ptr, &stack_lb, stack_lb.len);
                if (n < 0) return error.Leaves;
                const len: usize = @intCast(n);
                if (len < stack_lb.len) {
                    // Read from the link's own folder, where the walk stands now.
                    return r.follow(stack_lb[0..len]);
                }
                const lb = try r.gpa.alloc(u8, 4096);
                defer r.gpa.free(lb);
                const n2 = c.readlinkat(dir, z.ptr, lb.ptr, lb.len);
                if (n2 < 0) return error.Leaves;
                const len2: usize = @intCast(n2);
                if (len2 >= lb.len) return error.Leaves;
                return r.follow(lb[0..len2]);
            },
            .directory => {
                if (m.dev != r.dev) return r.asText();
                const fd = openAt(dir, z.ptr, .directory) catch return r.asText();
                r.stack.append(r.gpa, .{ .fd = fd, .owned = true }) catch |err| {
                    sys.close(fd);
                    return err;
                };
            },
            .file, .other => return r.asText(),
        }
    }
};

const Mode = enum { plan, stream };

/// What the plan found: what the stream will send at most, and whether Git ignores the folder that
/// was chosen, itself or with one above it: it is sent all the same.
pub const Plan = struct { entries: u64, bytes: u64, summary: Summary, ignored: bool };

const Walker = struct {
    gpa: std.mem.Allocator,
    opts: *const Options,
    root: *const Root,
    mode: Mode,
    out: ?*Writer,
    summary: Summary = .{},
    entries: u64 = 0,
    /// `Plan.ignored`.
    chosen_ignored: bool = false,
    /// Where the stream says how far it went.
    progress: ?*Progress = null,
    /// `item/...`: the path in the archive.
    path: std.ArrayList(u8) = .empty,
    /// The root's prefix then the path below the root: the path from the outermost top.
    full: compose.Path = .{},
    /// The patterns of the `.gitignore` files on the way, each from its folder's place in `full`.
    set: ignore.Set,
    /// The repository in force; null where no pattern applies.
    scope: ?*const Scope = null,
    /// The repository whose index says the names that entries are sent under; null in none.
    named_by: ?struct { top: compose.Path.Length, index: *const Index } = null,
    /// The folders being walked, the root first: where a link's text is read from.
    dirs: std.ArrayList(Fd) = .empty,
    /// Reusable slab holding null-terminated names across directories.
    names: NameSlab = .{},
    /// What is read of a file on its way to `out`: one buffer for the whole walk.
    piece: [64 * 1024]u8 = undefined,

    /// A repository whose patterns apply.
    const Scope = struct {
        /// Where its top is in `full`, and its first pattern in `set`.
        top: compose.Path.Length,
        first: usize,
        settings: *const Settings,
        /// The one around it, when Git may take its folder for a part of that one: the patterns of
        /// both apply.
        around: ?*const Scope,
    };

    fn deinit(w: *Walker) void {
        w.path.deinit(w.gpa);
        w.full.deinit(w.gpa);
        w.set.deinit();
        w.dirs.deinit(w.gpa);
        w.names.deinit(w.gpa);
    }

    fn checkStop(w: *Walker) Error!void {
        if (w.opts.stopping) |s| if (s.load(.acquire)) return error.Stopping;
    }

    /// How Git takes an entry: what a pattern ignores may be tracked, or be a folder of what is.
    const Taken = enum { taken, ignored, tracked, submodule };

    /// Whether the entry `full` is at is ignored, in any of the ways Git may read its name, the
    /// settings of its repository, and which repository that is. `inside` an ignored folder, all is
    /// that Git does not track.
    fn takenAs(w: *Walker, is_dir: bool, inside: bool) Error!Taken {
        var taken: Taken = .taken;
        var each = w.scope;
        while (each) |scope| : (each = scope.around) {
            const rel = w.full.below(scope.top);
            const by_pattern = inside or try w.ignoredSpelled(scope, .written, is_dir) or
                (!rel.isOne() and try w.ignoredSpelled(scope, .composed, is_dir));
            if (!by_pattern) continue;
            const tracked = scope.settings.index.find(rel.composed) orelse return .ignored;
            if (is_dir and tracked.submodule) {
                taken = .submodule;
            } else if (if (is_dir) tracked.folder else tracked.file) {
                taken = .tracked;
            } else return .ignored;
        }
        return taken;
    }

    /// The name the entry `name` of `dir`, which `meta` describes, is sent under: the one Git tracks
    /// it by, `full` being its path. Only where the disk takes the two for one name, and no entry
    /// beside it has that one: no two are then sent under one name.
    fn sentName(w: *const Walker, dir: Fd, name: []const u8, meta: Meta, listed: ListedDir) []const u8 {
        const by = w.named_by orelse return name;
        const tracked = by.index.find(w.full.below(by.top).composed) orelse return name;
        const other = std.fs.path.basenamePosix(tracked.path orelse return name);
        if (std.mem.eql(u8, other, name) or !hasFile(dir, other, meta)) return name;
        const bytes = w.names.bytes.items;
        const found = std.sort.binarySearch(NameSpan, w.names.spans.items[listed.start..listed.end], .{ bytes, other }, struct {
            fn order(looked: struct { []const u8, []const u8 }, span: NameSpan) std.math.Order {
                return std.mem.order(u8, looked[1], looked[0][span.off..][0..span.len]);
            }
        }.order);
        return if (found == null) other else name;
    }

    /// Whether Git itself ignores the folder that was chosen, `full` being its path: that folder, or
    /// one above it, since Git looks into no folder it ignores. Only the repository it belongs to
    /// says so, and nothing where Ravine cannot tell which that is. One that is a repository of its
    /// own is for Git no part of the one around it, and Git's own folder is nothing it ignores.
    fn isChosenIgnored(w: *Walker) Error!bool {
        const holders = w.root.holders;
        if (w.opts.include_ignored or w.root.place.dot_git or w.full.length().written == 0) return false;
        if (!holders[holders.len - 1].plain or try topOf(w.gpa, w.root.fd, w.opts) != null) return false;
        const scope = w.scope.?;
        const answer = while (w.full.length().written > scope.top.written) : (w.full.pop()) {
            if (try w.gitIgnores(scope)) break true;
        } else false;
        w.full.shrinkTo(.{});
        try w.full.pushPath(w.gpa, w.root.prefix.below(.{}));
        return answer;
    }

    /// Whether Git ignores the folder `full` is at by what it goes by at `scope`, where `ignored`
    /// asks all that it may go by. Both spellings of the name have to be ignored: which one Git reads
    /// is a setting of its own. So has it to be for the Gits before 2.52 and since.
    fn gitIgnores(w: *Walker, scope: *const Scope) Error!bool {
        const by = scope.settings.git;
        const excludes = if (by.excludes) |i| scope.settings.excludes.items[i..][0..1] else &.{};
        for ([_]compose.Spelling{ .written, .composed }) |spelling| {
            for ([_]bool{ by.exact, by.folded }, [_]bool{ false, true }) |asked, fold| {
                if (!asked) continue;
                for ([_]ignore.Git{ .since_2_52, .before_2_52 }) |git| {
                    if (!try w.ignoredAs(scope, excludes, spelling, true, fold, git)) return false;
                }
            }
        }
        return true;
    }

    fn ignoredSpelled(w: *Walker, scope: *const Scope, spelling: compose.Spelling, is_dir: bool) Error!bool {
        const excludes = scope.settings.excludes.items;
        // Which Git the repository is for is not known: what one of them ignores stays behind.
        const gits: []const ignore.Git = if (w.gitsDiffer(scope)) &.{ .since_2_52, .before_2_52 } else &.{.since_2_52};
        for ([_]bool{ scope.settings.exact, scope.settings.folded }, [_]bool{ false, true }) |asked, fold| {
            if (!asked) continue;
            for (gits) |git| if (try w.ignoredAs(scope, excludes, spelling, is_dir, fold, git)) return true;
        }
        return false;
    }

    /// Whether some Gits read a pattern in force otherwise than others.
    fn gitsDiffer(w: *const Walker, scope: *const Scope) bool {
        if (w.set.cuts > 0) return true;
        if (scope.settings.info) |*info| if (info.cuts) return true;
        for (scope.settings.excludes.items) |*e| if (e.cuts) return true;
        return false;
    }

    fn ignoredAs(w: *Walker, scope: *const Scope, excludes: []const Settings.Patterns, spelling: compose.Spelling, is_dir: bool, fold: bool, git: ignore.Git) Error!bool {
        const stopping = w.opts.stopping;
        if (try w.set.decide(scope.first, w.full.below(.{}), spelling, is_dir, fold, git, stopping)) |says| return says;
        const rel = w.full.below(scope.top);
        if (scope.settings.info) |*info| {
            if (try ignore.decideIn(info.list.items, rel, spelling, is_dir, fold, git, stopping)) |says| return says;
        }
        for (excludes) |*e| {
            if (try ignore.decideIn(e.list.items, rel, spelling, is_dir, fold, git, stopping) orelse false) return true;
        }
        return false;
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
        if (!w.opts.include_env and (isEnvName(root.name, root.fold) or isEnvName(root.real_name, root.fold))) return error.NothingToImport;
        try w.path.appendSlice(w.gpa, "item");
        try w.full.pushPath(w.gpa, root.prefix.below(.{}));
        for (root.above) |f| w.set.push(f.base, f.bytes) catch |err| switch (err) {
            error.TooComplex => return error.SourceUnreadable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const scopes = try w.gpa.alloc(Scope, root.holders.len);
        defer w.gpa.free(scopes);
        for (root.holders, scopes) |*holder, *scope| {
            scope.* = .{ .top = holder.top, .first = w.set.firstOf(holder.first), .settings = &holder.settings, .around = w.scope };
            w.scope = scope;
            w.named_by = .{ .top = holder.top, .index = &holder.settings.index };
        }
        defer {
            w.scope = null;
            w.named_by = null;
        }
        switch (root.meta.kind) {
            .directory => {
                switch (w.mode) {
                    .plan => w.chosen_ignored = try w.isChosenIgnored(),
                    .stream => {},
                }
                try w.count(0);
                w.summary.dirs += 1;
                try w.header(.{ .path = "item", .kind = .directory, .mode = root.meta.mode, .mtime = mtimeOf(root.meta) });
                if (root.isDotGit() and !borrows(root.fd)) w.summary.repositories +|= 1;
                try w.walkDir(root.fd, 0, root.place);
            },
            .file => try w.sendFile(root.fd, root.meta, null, "item", .{}),
            .symlink, .other => return error.SourceUnreadable,
        }
        if (w.progress) |p| {
            p.summary = w.summary;
            p.ended = true;
        }
        if (w.out) |out| tar.finish(out) catch return error.WriteFailed;
    }

    fn walkDir(w: *Walker, fd: Fd, depth: u32, place: Place) Error!void {
        const set_mark = w.set.mark();
        defer w.set.popTo(set_mark);
        const around = w.scope;
        const named_around = w.named_by;
        var own_settings: Settings = .{};
        var own: Scope = undefined;
        defer {
            w.scope = around;
            w.named_by = named_around;
            own_settings.deinit(w.gpa);
        }
        try w.dirs.append(w.gpa, fd);
        defer _ = w.dirs.pop();
        const slab_mark = w.names.mark();
        defer w.names.popTo(slab_mark);
        const listed = try listInto(&w.names, w.gpa, fd, w.opts.limits.entries, w.root.fold);
        var dir_place = place;
        if (!dir_place.gitdir_top and listed.has.head and (listed.has.commondir or (listed.has.objects and listed.has.refs))) {
            if (isGitDir(fd)) {
                dir_place.gitdir = true;
                dir_place.gitdir_top = true;
            }
        }
        // A worktree that stands below a `.git` folder is one like any other.
        if (dir_place.dot_git and listed.has.dot_git and !w.opts.include_ignored and try topOf(w.gpa, fd, w.opts) != null) dir_place.dot_git = false;
        const only_tracked = switch (dir_place.ignored) {
            .no, .but_for_submodule => false,
            .but_for_tracked => true,
        };
        if (!dir_place.dot_git and w.opts.include_ignored and listed.has.dot_git) {
            // No pattern is asked, and nothing its Git files say ends the walk.
            own_settings.index = try w.indexOf(fd);
            w.named_by = .{ .top = w.full.length(), .index = &own_settings.index };
        }
        if (!dir_place.dot_git and !w.opts.include_ignored and !only_tracked) {
            // The top of a repository starts a scope of its own; above the root, `Root` read it.
            if (listed.has.dot_git) if (try Repository.open(w.gpa, fd, w.opts)) |repository| {
                defer repository.close();
                own_settings = try Settings.read(w.gpa, w.opts, &repository, fd);
                own = .{ .top = w.full.length(), .first = w.set.patterns.items.len, .settings = &own_settings, .around = if (repository.plain) null else around };
                w.scope = &own;
                w.named_by = .{ .top = own.top, .index = &own_settings.index };
                if (repository.plain) dir_place.ignored = .no;
            };
            // A submodule's folder that holds no repository is one that Git ignores.
            switch (dir_place.ignored) {
                .no, .but_for_tracked => {},
                .but_for_submodule => dir_place.ignored = .but_for_tracked,
            }
            if (listed.has.gitignore) {
                if (try readPatterns(w.gpa, fd, ".gitignore", w.opts, .not_followed, null)) |bytes| {
                    defer w.gpa.free(bytes);
                    w.set.push(w.full.below(.{}), bytes) catch |err| switch (err) {
                        error.TooComplex => return error.SourceUnreadable,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                }
            }
        }
        var idx = listed.start;
        while (idx < listed.end) : (idx += 1) {
            const span = w.names.spans.items[idx];
            try w.entry(fd, span, depth, dir_place, listed);
        }
    }

    /// What the repository whose top is open on `fd` tracks; nothing when it cannot be told.
    fn indexOf(w: *Walker, fd: Fd) Error!Index {
        var quiet = w.opts.*;
        quiet.why = null;
        const repository = Repository.open(w.gpa, fd, &quiet) catch |err| switch (err) {
            error.SourceUnreadable => return .{},
            else => |e| return e,
        } orelse return .{};
        defer repository.close();
        return repository.readIndex(w.gpa, &quiet);
    }

    fn entry(w: *Walker, dir: Fd, span: NameSpan, depth: u32, place: Place, listed: ListedDir) Error!void {
        try w.checkStop();
        switch (w.mode) {
            .stream => if (w.opts.hooks.between) |h| h(w.opts.hooks.ctx),
            .plan => {},
        }
        const z = w.names.nameZ(span);
        const name: []const u8 = z;
        const fold = w.root.fold;
        if (!w.opts.include_env and isEnvName(name, fold)) {
            w.summary.skipped_env += 1;
            return;
        }
        if (name.len >= 1024) return error.TooLarge;
        const meta = statAt(dir, z.ptr) catch |err| switch (err) {
            error.NotFound => return error.SourceChanged,
            error.AccessDenied => {
                w.summary.skipped_unreadable += 1;
                return;
            },
            error.Failed => return error.SourceUnreadable,
        };
        const path_mark = w.path.items.len;
        const full_mark = w.full.length();
        defer {
            w.path.shrinkRetainingCapacity(path_mark);
            w.full.shrinkTo(full_mark);
        }
        w.full.push(w.gpa, name) catch |err| return composeError(err);
        try w.path.append(w.gpa, '/');
        try w.path.appendSlice(w.gpa, if (place.dot_git) name else w.sentName(dir, name, meta, listed));
        const is_dir = isDirectory(meta.kind);
        var below = place.child(name, fold);
        const inside = switch (place.ignored) {
            .no => false,
            .but_for_tracked, .but_for_submodule => true,
        };
        if (!place.dot_git and !w.opts.include_ignored and (inside or !sameName(name, ".git", fold))) {
            switch (try w.takenAs(is_dir, inside)) {
                .taken => {},
                .tracked => below.ignored = .but_for_tracked,
                .submodule => below.ignored = .but_for_submodule,
                // Asked for by its name, an env file is sent whatever pattern lists it.
                .ignored => if (inside or is_dir or !isEnvName(name, fold)) {
                    w.summary.skipped_ignored += 1;
                    return;
                },
            }
        }
        // Asked only of what is sent: reading it would fetch it.
        const dataless = meta.dataless or if (w.opts.hooks.in_icloud) |h| h(w.opts.hooks.ctx, name) else false;
        if (dataless) {
            var dir_buf: [sys.path_max]u8 = undefined;
            return stop(w.opts, "{s}/{s} " ++ in_icloud ++ ", then import again.", .{ realPathOf(dir, &dir_buf) orelse "", name });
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
                try w.fits(dir, name);
                try w.count(0);
                w.summary.dirs += 1;
                if (!place.dot_git and sameName(name, ".git", fold) and !borrows(sub)) w.summary.repositories +|= 1;
                try w.header(.{ .path = w.path.items, .kind = .directory, .mode = now.mode, .mtime = mtimeOf(now) });
                try w.walkDir(sub, depth + 1, below);
            },
            .file => try w.sendFile(dir, meta, z, name, place),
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
                if (try w.linkLeaves(text)) {
                    w.summary.skipped_links_outside += 1;
                    return;
                }
                try w.fits(dir, name);
                try w.count(0);
                w.summary.links += 1;
                try w.header(.{ .path = w.path.items, .kind = .symlink, .mode = 0o777, .mtime = mtimeOf(meta), .link = text });
            },
            .other => w.summary.skipped_special += 1,
        }
    }

    /// Ends the walk over an entry of `dir` whose name the computer's disk does not take: its
    /// archive would fail there only once all of it was sent.
    fn fits(w: *Walker, dir: Fd, name: []const u8) Error!void {
        const len = w.sentLen();
        if (len <= guest_name_max) return;
        var dir_buf: [sys.path_max]u8 = undefined;
        return stop(w.opts, "{s}/{s} has a name of {d} bytes, and a computer's disk takes at most {d}: give it a shorter one, then import again.", .{ realPathOf(dir, &dir_buf) orelse "", name, len, guest_name_max });
    }

    /// How long the name is that the entry `path` is at is sent under.
    fn sentLen(w: *const Walker) usize {
        return std.fs.path.basenamePosix(w.path.items).len;
    }

    /// Whether a link in the folder being walked, with text `text`, reaches outside the root once
    /// every link it passes through is followed (`Resolver`).
    fn linkLeaves(w: *Walker, text: []const u8) Error!bool {
        var r: Resolver = .{ .gpa = w.gpa, .root = w.root.fd, .dev = w.root.meta.dev };
        defer r.deinit();
        for (w.dirs.items[1..]) |fd| try r.stack.append(w.gpa, .{ .fd = fd, .owned = false });
        r.follow(text) catch |err| switch (err) {
            error.Leaves => return true,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return false;
    }

    /// Sends a regular file: `z` named under `dir`, or `dir` itself, open, when `z` is null.
    fn sendFile(w: *Walker, dir: Fd, meta: Meta, z: ?[:0]const u8, name: []const u8, place: Place) Error!void {
        const content = if (z == null) w.root.content else place.content(name, w.root.fold);
        const is_config, const is_log = switch (content) {
            .plain => .{ false, false },
            .git_config => .{ true, false },
            .git_log => .{ false, true },
        };
        switch (w.mode) {
            // A name too long ends the import only when its file is one that is sent, which takes
            // opening it to know.
            .plan => if (w.sentLen() <= guest_name_max and (!is_config or !w.opts.https_remotes)) {
                try w.count(meta.size);
                w.summary.files += 1;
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
        try w.fits(dir, name);
        if (is_config or is_log) {
            const max = if (is_log) w.opts.limits.log_file else w.opts.limits.ignore_file;
            if (is_log and before.size > max) {
                w.summary.skipped_unreadable += 1;
                return;
            }
            const bytes = readWhole(w.gpa, fd, before, max) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.SourceChanged => return error.SourceChanged,
                error.Unreadable => return error.SourceUnreadable,
            };
            defer w.gpa.free(bytes);
            const text = if (is_log) blk: {
                const stripped = try free_text.stripAll(w.gpa, bytes, .log);
                w.summary.credentials_removed +|= stripped.removed;
                break :blk stripped.text;
            } else blk: {
                const scanned = try remotes.scan(w.gpa, bytes, .{ .https_remotes = w.opts.https_remotes });
                w.summary.ssh_remotes +|= scanned.ssh_remotes;
                w.summary.remotes_rewritten +|= scanned.remotes_rewritten;
                w.summary.credentials_removed +|= scanned.credentials_removed;
                break :blk scanned.text;
            };
            defer w.gpa.free(text);
            try w.count(text.len);
            w.summary.files += 1;
            switch (w.mode) {
                .plan => return,
                .stream => {},
            }
            try w.header(.{ .path = w.path.items, .kind = .file, .mode = before.mode, .mtime = mtimeOf(before), .size = text.len });
            try w.data(text);
            try w.pad(text.len);
            return;
        }
        try w.count(before.size);
        w.summary.files += 1;
        try w.header(.{ .path = w.path.items, .kind = .file, .mode = before.mode, .mtime = mtimeOf(before), .size = before.size });
        var off: u64 = 0;
        var ended = false;
        while (!ended) {
            try w.checkStop();
            // One byte more than is left is asked for: the read that takes the last bytes then
            // also says that the file ends there.
            const left = before.size - off;
            const want: usize = @intCast(@min(@as(u64, w.piece.len), left + 1));
            const n = c.pread(fd, &w.piece, want, @intCast(off));
            if (n < 0) switch (c.errno(n)) {
                .INTR => continue,
                else => return error.SourceUnreadable,
            };
            const got: usize = @intCast(n);
            ended = got == left and want > left;
            if (got > left or (got == 0 and !ended)) return error.SourceChanged;
            try w.data(w.piece[0..got]);
            if (off == 0) {
                if (w.opts.hooks.mid_read) |h| h(w.opts.hooks.ctx, dir, name);
            }
            off += got;
        }
        const after = statAt(fd, null) catch return error.SourceUnreadable;
        if (!after.sameContent(before)) return error.SourceChanged;
        try w.pad(before.size);
    }
};

/// Counts what the stream would send, under the bounds, from what each entry is: nothing is read
/// but the files of patterns, the Git configs when their remotes are rewritten, for their size
/// changes, and the start of a hidden `._` file whose name is too long for a computer.
pub fn plan(gpa: std.mem.Allocator, root: *const Root, opts: *const Options) Error!Plan {
    var w: Walker = .{ .gpa = gpa, .opts = opts, .root = root, .mode = .plan, .out = null, .set = ignore.Set.init(gpa) };
    defer w.deinit();
    try w.run();
    return .{ .entries = w.entries, .bytes = w.summary.bytes, .summary = w.summary, .ignored = w.chosen_ignored };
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

test {
    _ = compose;
    _ = free_text;
    _ = @import("index.zig");
    _ = @import("walk_git_test.zig");
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;

/// The archive of `source` under `opts`, after its plan.
const Walked = struct {
    summary: Summary,
    archive: []u8,
    gpa: std.mem.Allocator = testing.allocator,

    fn deinit(w: *Walked) void {
        w.gpa.free(w.archive);
    }
};

fn walkTo(source: []const u8, opts: *const Options) (Error || error{TestUnexpectedResult})!Walked {
    return walkToWith(testing.allocator, source, opts);
}

fn walkToWith(gpa: std.mem.Allocator, source: []const u8, opts: *const Options) (Error || error{TestUnexpectedResult})!Walked {
    var root = try Root.open(gpa, source, opts);
    defer root.close();
    const p = try plan(gpa, &root, opts);
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const summary = try stream(gpa, &root, opts, &out.writer);
    // The plan counts by `fstatat` (and rewritten Git configs when `https_remotes` is enabled):
    // what the stream sends is never more.
    try testing.expect(summary.files + summary.dirs + summary.links <= p.entries);
    try testing.expect(summary.bytes <= p.bytes);
    try testing.expect(summary.repositories == p.summary.repositories);
    return .{ .summary = summary, .archive = out.toOwnedSlice() catch return error.OutOfMemory, .gpa = gpa };
}

/// One entry of an extracted tree, read back.
const Got = struct { kind: Kind, data: []const u8 };

/// Extracts `archive` with the system's tar into a new folder `into` of `tmp`, and reads back
/// every entry under it by its path below `item`.
fn extract(tmp: *fixture.Tmp, archive: []const u8, into: []const u8, out: *std.StringArrayHashMapUnmanaged(Got)) !void {
    try extractWith(testing.allocator, tmp, archive, into, out);
}

fn extractWith(gpa: std.mem.Allocator, tmp: *fixture.Tmp, archive: []const u8, into: []const u8, out: *std.StringArrayHashMapUnmanaged(Got)) !void {
    const a = tmp.arena.allocator();
    const file = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}.tar", .{into}), archive);
    const dir = try tmp.mkdir(into);
    try fixture.expectRunWith(gpa, &.{ "tar", "-x", "-f", file, "-C", dir });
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
    var tree: std.StringHashMapUnmanaged(Node) = .empty;
    for (nodes) |n| try tree.put(a, n.rel, n);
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
        const env_file = env and switch (n.kind) {
            .dir => false,
            .file, .link, .fifo, .socket => true,
        };
        if (ignored.contains(n.rel) and !opts.include_ignored and !env_file) {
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
                if (try refLeaves(a, &tree, n.rel, n.data)) {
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

/// Whether the link at `rel` with text `text` climbs out of the root, read from its folder through
/// the nodes of `tree`: `..` climbs the folder reached, a link is followed from its own folder,
/// and a name that is no folder of the tree is stepped into as text.
fn refLeaves(a: std.mem.Allocator, tree: *const std.StringHashMapUnmanaged(Node), rel: []const u8, text: []const u8) !bool {
    // Each folder reached by its path below the root; null for a name stepped into as text.
    var stack: std.ArrayList(?[]const u8) = .empty;
    if (std.fs.path.dirnamePosix(rel)) |folder| {
        var it = std.mem.splitScalar(u8, folder, '/');
        var at: usize = 0;
        while (it.next()) |part| {
            at += part.len;
            try stack.append(a, folder[0..at]);
            at += 1;
        }
    }
    var hops: u32 = 0;
    return refFollow(a, tree, &stack, text, &hops);
}

fn refFollow(a: std.mem.Allocator, tree: *const std.StringHashMapUnmanaged(Node), stack: *std.ArrayList(?[]const u8), text: []const u8, hops: *u32) error{OutOfMemory}!bool {
    if (text.len == 0 or text[0] == '/') return true;
    var parts = std.mem.splitScalar(u8, text, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (stack.pop() == null) return true;
            continue;
        }
        const here: ?[]const u8 = if (stack.items.len == 0) "" else stack.items[stack.items.len - 1];
        const folder = here orelse {
            try stack.append(a, null);
            continue;
        };
        const child = if (folder.len == 0) part else try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, part });
        const node = tree.get(child) orelse {
            try stack.append(a, null);
            continue;
        };
        switch (node.kind) {
            .dir => try stack.append(a, child),
            .link => {
                hops.* += 1;
                if (hops.* > 32) return true;
                if (try refFollow(a, tree, stack, node.data, hops)) return true;
            },
            .file, .fifo, .socket => try stack.append(a, null),
        }
    }
    return false;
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
    var git_tpl = try fixture.GitTemplate.init(testing.allocator);
    defer git_tpl.deinit();
    try fixture.eachCase(16, 30, @as(*const fixture.GitTemplate, &git_tpl), struct {
        fn run(tpl: *const fixture.GitTemplate, w_gpa: std.mem.Allocator, case: usize) !void {
            var prng = std.Random.DefaultPrng.init(0x00C0_FFEE_2026 +% @as(u64, case) *% 0x9e3779b97f4a7c15);
            const r = prng.random();
            const names = [_][]const u8{ "a", "b", "c.txt", "d.log", ".env", ".env.local", ".envrc", ".Env.prod", "sub", "x" };
            const pattern_pool = [_][]const u8{ "*.log", "b", "/a", "sub/", "x", "!d.log", "*.txt", "a/**", "**/b", "[ab]", ".env*", "!b", "c.*", "sub/x", "#c", "s?b" };
            const link_pool = [_][]const u8{ "a", "../a", "../../outside/secret", "sub/../c.txt", "/etc/hosts", "", "./b", "x/../../..", ".." };

            var tmp = try fixture.Tmp.makeWith(w_gpa);
            defer tmp.remove();
            const a = tmp.arena.allocator();
            const repo = try tmp.mkdir("repo");
            _ = try tmp.mkdir("repo/root");
            _ = try tmp.mkdir("outside");
            _ = try tmp.writeFile("outside/secret", "THE-SECRET-OUTSIDE");
            try tpl.cloneInto(w_gpa, repo);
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
                    // Linux makes no link to nothing (`symlink(2)` refuses an empty target), so no
                    // tree there holds one: the case goes without it.
                    if (is_linux and text.len == 0) {
                        try testing.expectError(error.SymlinkFailed, fixture.symlink(text, abs));
                        continue;
                    }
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
            const ran = try fixture.run(w_gpa, &.{ "git", "-C", repo, "-c", "core.excludesFile=/dev/null", "-c", case_opt, "check-ignore", "--no-index", "-v", "-n", "-z", "--stdin" }, input.items, home);
            defer w_gpa.free(ran.out);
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
            var walked = try walkToWith(w_gpa, root_path, &opts);
            defer walked.deinit();
            try testing.expect(std.mem.indexOf(u8, walked.archive, "THE-SECRET-OUTSIDE") == null);
            var got: std.StringArrayHashMapUnmanaged(Got) = .empty;
            try extractWith(w_gpa, &tmp, walked.archive, "out", &got);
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
    }.run);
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

/// Raises the walk's stop as an entry of the stream begins.
fn stopNow(ctx: ?*anyopaque) void {
    const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
    flag.store(true, .release);
}

test "a stop asked while an entry is held against the patterns ends the walk before the next pattern" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    // Every pattern ignores the one file there is: a walk that went on would leave it behind and
    // end as if it had seen all of the folder.
    _ = try tmp.writeFile("root/.gitignore", "*\n");
    var stopping: std.atomic.Value(bool) = .init(false);
    const opts: Options = .{ .stopping = &stopping, .hooks = .{ .ctx = &stopping, .between = stopNow } };
    var root = try Root.open(testing.allocator, try tmp.path("root"), &opts);
    defer root.close();
    _ = try plan(testing.allocator, &root, &opts);
    var out: Writer.Discarding = .init(&.{});
    try testing.expectError(error.Stopping, stream(testing.allocator, &root, &opts, &out.writer));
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

test "walk FIFO, swap, grow, env, ignore, Git config, repository count and AppleDouble checks run concurrently" {
    const Cases = struct {
        fn fifoNeverBlocks() !void {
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

        fn swappedDirEndsWalk() !void {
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

        fn growingFileEndsWalk() !void {
            var tmp = try fixture.Tmp.make();
            defer tmp.remove();
            _ = try tmp.mkdir("root");
            _ = try tmp.writeFile("root/log", "first");
            const opts: Options = .{ .hooks = .{ .mid_read = Grow.hook } };
            try testing.expectError(error.SourceChanged, walkTo(try tmp.path("root"), &opts));
        }

        fn envFilesLeftBehind() !void {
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

        fn gitIgnoredEntries() !void {
            var tmp = try fixture.Tmp.make();
            defer tmp.remove();
            _ = try tmp.mkdir("repo");
            try fixture.makeGitDir(&tmp, "repo/.git");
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
            try fixture.makeGitDir(&tmp, "repo/app/vendor/.git");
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

        fn gitConfigCredentials() !void {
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
            // A remote rewritten to HTTPS is longer (`git@h:o/r` to `https://h/o/r` adds 4 bytes):
            // the plan counts what is sent, and holds that to the bound.
            _ = try tmp.mkdir("grow");
            _ = try tmp.mkdir("grow/.git");
            const cfg_raw = "[remote \"origin\"]\n\turl = git@github.com:o/r.git\n";
            _ = try tmp.writeFile("grow/.git/config", cfg_raw);
            const grow_opts: Options = .{ .https_remotes = true };
            var grow_root = try Root.open(testing.allocator, try tmp.path("grow"), &grow_opts);
            defer grow_root.close();
            const grow_plan = try plan(testing.allocator, &grow_root, &grow_opts);
            try testing.expectEqual(@as(u64, cfg_raw.len + 4), grow_plan.bytes);
            const tight_opts: Options = .{ .https_remotes = true, .limits = .{ .bytes = cfg_raw.len + 2 } };
            try testing.expectError(error.TooLarge, plan(testing.allocator, &grow_root, &tight_opts));
        }

        fn countsGitRepositories() !void {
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
            // A repository inside one counts; a `.git` file of a worktree or a submodule does not: the
            // history it names stays on the Mac.
            _ = try tmp.mkdir("one/vendor");
            _ = try tmp.mkdir("one/vendor/lib");
            _ = try tmp.mkdir("one/vendor/lib/.git");
            _ = try tmp.mkdir("one/wt");
            _ = try tmp.writeFile("one/wt/.git", "gitdir: ../.git/worktrees/wt\n");
            {
                var walked = try walkTo(try tmp.path("one"), &.{});
                defer walked.deinit();
                try testing.expectEqual(@as(u16, 2), walked.summary.repositories);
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

        fn appleDoubleAndBounds() !void {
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
    };

    try fixture.runCases(8, &.{
        Cases.envFilesLeftBehind,
        Cases.countsGitRepositories,
        Cases.appleDoubleAndBounds,
        Cases.gitIgnoredEntries,
        Cases.swappedDirEndsWalk,
        Cases.fifoNeverBlocks,
        Cases.growingFileEndsWalk,
        Cases.gitConfigCredentials,
    });
}
