//! Safe local `ravine` CLI symlink inspector, installer and remover
//! (`ravine-command-installed-from-the-app`).
//!
//! Links `ravine` into an existing user-writable directory already on `$PATH` (preferring
//! `/opt/homebrew/bin` or `/usr/local/bin`, falling back to `~/.local/bin`) pointing to
//! `Contents/Helpers/ravine` inside `Ravine.app`. Never uses sudo, never replaces a regular file
//! or a symlink pointing outside a Ravine app bundle, and creates no directory other than the
//! `~/.local/bin` fallback.

const std = @import("std");
const sys = @import("sys.zig");

const c = std.c;

/// The state of the `ravine` command link.
pub const Status = enum {
    /// No `ravine` entry exists at the chosen target path, or it is a link of Ravine's to an app that
    /// is gone.
    absent,
    /// A symlink pointing into a Ravine app bundle exists at `link_path`.
    linked,
    /// A regular file, directory, or foreign symlink exists at `link_path` and was left untouched.
    file_in_way,
};

/// Result of inspecting, installing, or removing the `ravine` CLI link.
pub const State = struct {
    status: Status,
    /// Chosen or discovered full path of the `ravine` entry (e.g. `/opt/homebrew/bin/ravine`).
    link_path: []u8,
    /// Existing symlink target when `status` is `.linked`, or when `.file_in_way` is a foreign symlink.
    target_path: ?[]u8,
    /// Whether the directory holding `link_path` is present in `$PATH`.
    dir_on_path: bool,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        gpa.free(self.link_path);
        if (self.target_path) |t| gpa.free(t);
    }

    /// Takes `target`, the caller's, in place of the target held, with the new status.
    fn become(self: *State, gpa: std.mem.Allocator, status: Status, target: ?[]u8) void {
        if (self.target_path) |t| gpa.free(t);
        self.target_path = target;
        self.status = status;
    }
};

/// Options controlling where `ravine` is looked for and linked.
pub const Options = struct {
    /// Absolute path to the bundled `ravine` binary inside `Ravine.app` (e.g.
    /// `/Applications/Ravine.app/Contents/Helpers/ravine`).
    app_ravine_path: []const u8,
    /// Override for `$PATH`; when null, reads the process environment's `PATH`.
    path_env: ?[]const u8 = null,
    /// Absolute path to the current user's home directory.
    home_dir: []const u8,
    /// Whether to consider `/opt/homebrew/bin` and `/usr/local/bin` on macOS even if absent from `path_env`.
    include_macos_standard_dirs: bool = true,
};

pub const Error = error{
    InvalidAppPath,
    InvalidHomeDir,
    AccessDenied,
    NameTooLong,
    ReadFailed,
    WriteFailed,
    OutOfMemory,
};

const preferred_standard_dirs = [_][]const u8{
    "/opt/homebrew/bin",
    "/usr/local/bin",
};

const system_dirs = [_][]const u8{
    "/",
    "/bin",
    "/sbin",
    "/usr/bin",
    "/usr/sbin",
};

const ravine_helpers_suffix = "/Contents/Helpers/ravine";

const Candidate = struct {
    dir: []const u8,
    on_path: bool,
};

/// Whether `target` points to `app_ravine_path` or into an absolute
/// `/.../Ravine.app/Contents/Helpers/ravine` bundle (`Ravine.app` matched case-insensitively).
pub fn isRavineTarget(target: []const u8, app_ravine_path: []const u8) bool {
    if (target.len == 0) return false;
    if (app_ravine_path.len > 0 and std.mem.eql(u8, target, app_ravine_path)) return true;
    if (target[0] != '/') return false;
    if (!std.mem.endsWith(u8, target, ravine_helpers_suffix)) return false;
    const before = target[0 .. target.len - ravine_helpers_suffix.len];
    const slash = std.mem.lastIndexOfScalar(u8, before, '/') orelse return false;
    return std.ascii.eqlIgnoreCase(before[slash + 1 ..], "Ravine.app");
}

/// Inspects candidate directories and reports whether `ravine` is already linked, absent, or
/// blocked by a file in the way. Makes no changes on disk. A link of Ravine's to an app that is gone,
/// as one opened from its disk image or moved since, runs nothing: it is said to be absent, and
/// `install` moves it to the app that asks.
pub fn state(gpa: std.mem.Allocator, opts: Options) Error!State {
    var found = try find(gpa, opts);
    if (found.status == .linked and !std.mem.eql(u8, found.target_path.?, opts.app_ravine_path) and isGone(found.target_path.?)) {
        found.become(gpa, .absent, null);
    }
    return found;
}

/// Whether nothing is at `path`, every link of it followed.
fn isGone(path: []const u8) bool {
    var path_buf: sys.PathBuf = undefined;
    const path_z = sys.pathZ(&path_buf, "{s}", .{path}) catch return false;
    var real_buf: [sys.path_max]u8 = undefined;
    _ = sys.realpath(path_z, &real_buf) catch |err| return switch (err) {
        error.NotFound => true,
        // It is there, or it cannot be told.
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => false,
    };
    return false;
}

/// `state`, a link of Ravine's said to be linked whether its app is there or not.
fn find(gpa: std.mem.Allocator, opts: Options) Error!State {
    if (!validHomeDir(opts.home_dir)) return error.InvalidHomeDir;
    const path_env = opts.path_env orelse (sys.getenv("PATH") orelse "");

    var fallback_buf: sys.PathBuf = undefined;
    const fallback_dir = fallbackDir(&fallback_buf, opts.home_dir) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
    };

    var candidates: std.ArrayList(Candidate) = .empty;
    defer candidates.deinit(gpa);
    try collectCandidates(gpa, &candidates, path_env, fallback_dir, opts.include_macos_standard_dirs);

    // First pass: if any candidate already has `ravine` linked into a Ravine app bundle, report it.
    for (candidates.items) |cand| {
        var link_buf: sys.PathBuf = undefined;
        const link_z = sys.pathZ(&link_buf, "{s}/ravine", .{cand.dir}) catch |err| switch (err) {
            error.NameTooLong => continue,
        };
        const info = sys.stat(link_z) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => continue,
        };
        if (info.kind != .symlink) continue;
        const target = readlinkAlloc(gpa, link_z) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => continue,
        };
        if (isRavineTarget(target, opts.app_ravine_path)) {
            const owned_link = gpa.dupe(u8, link_z) catch |err| {
                gpa.free(target);
                return err;
            };
            return .{
                .status = .linked,
                .link_path = owned_link,
                .target_path = target,
                .dir_on_path = cand.on_path,
            };
        }
        gpa.free(target);
    }

    // Second pass: pick the first candidate (highest-priority writable PATH dir, standard dir, or fallback).
    std.debug.assert(candidates.items.len > 0);
    const chosen = candidates.items[0];
    return inspectAt(gpa, chosen, opts.app_ravine_path);
}

/// Links `ravine` to `opts.app_ravine_path` in the chosen user-writable directory.
/// Refuses without modification if a regular file, directory, or foreign symlink is in the way.
pub fn install(gpa: std.mem.Allocator, opts: Options) Error!State {
    if (!validHomeDir(opts.home_dir)) return error.InvalidHomeDir;
    try validateAppRavinePath(opts.app_ravine_path);

    var cur = try find(gpa, opts);
    errdefer cur.deinit(gpa);
    switch (cur.status) {
        .file_in_way => return cur,
        .linked => {
            if (std.mem.eql(u8, cur.target_path.?, opts.app_ravine_path)) return cur;
            try atomicRelink(gpa, cur.link_path, opts.app_ravine_path);
        },
        .absent => {
            var fallback_buf: sys.PathBuf = undefined;
            const fallback_dir = try fallbackDir(&fallback_buf, opts.home_dir);
            if (std.mem.eql(u8, parentDir(cur.link_path), fallback_dir)) try ensureFallbackDir(opts.home_dir);

            var app_buf: sys.PathBuf = undefined;
            const app_z = try sys.pathZ(&app_buf, "{s}", .{opts.app_ravine_path});
            var link_buf: sys.PathBuf = undefined;
            const link_z = try sys.pathZ(&link_buf, "{s}", .{cur.link_path});
            if (c.symlink(app_z.ptr, link_z.ptr) != 0) switch (c.errno(@as(c_int, -1))) {
                // Another file appeared meanwhile: it is looked at again, and left as it is.
                .EXIST => {
                    const found = try find(gpa, opts);
                    cur.deinit(gpa);
                    return found;
                },
                .ACCES, .PERM => return error.AccessDenied,
                .NAMETOOLONG => return error.NameTooLong,
                else => return error.WriteFailed,
            };
        },
    }
    cur.become(gpa, .linked, try gpa.dupe(u8, opts.app_ravine_path));
    return cur;
}

/// Removes the `ravine` symlink if and only if it is a symlink pointing to `opts.app_ravine_path`
/// or into a Ravine app bundle (`isRavineTarget`). Leaves regular files and foreign symlinks intact.
pub fn remove(gpa: std.mem.Allocator, opts: Options) Error!State {
    if (!validHomeDir(opts.home_dir)) return error.InvalidHomeDir;

    var cur = try find(gpa, opts);
    switch (cur.status) {
        .absent, .file_in_way => return cur,
        .linked => {},
    }
    errdefer cur.deinit(gpa);

    var link_buf: sys.PathBuf = undefined;
    const link_z = try sys.pathZ(&link_buf, "{s}", .{cur.link_path});
    const info = sys.stat(link_z) catch |err| switch (err) {
        error.NotFound => {
            cur.become(gpa, .absent, null);
            return cur;
        },
        error.AccessDenied => return error.AccessDenied,
        error.NameTooLong => return error.NameTooLong,
        error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };
    if (info.kind != .symlink) {
        cur.become(gpa, .file_in_way, null);
        return cur;
    }
    const target = try readlinkAlloc(gpa, link_z);
    if (!isRavineTarget(target, opts.app_ravine_path)) {
        cur.become(gpa, .file_in_way, target);
        return cur;
    }
    gpa.free(target);

    try sys.unlink(link_z);
    cur.become(gpa, .absent, null);
    return cur;
}

// ---------------------------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------------------------

fn validHomeDir(home_dir: []const u8) bool {
    if (home_dir.len == 0 or home_dir[0] != '/') return false;
    return std.mem.indexOfScalar(u8, home_dir, 0) == null;
}

fn validateAppRavinePath(path: []const u8) Error!void {
    if (path.len < 2 or path[0] != '/') return error.InvalidAppPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidAppPath;
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{path}) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
    };
    const info = sys.stat(z) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.InvalidAppPath,
        error.NameTooLong => return error.NameTooLong,
    };
    if (info.kind != .file) return error.InvalidAppPath;
}

fn normalizeDir(dir: []const u8) []const u8 {
    if (dir.len <= 1) return dir;
    return std.mem.trimEnd(u8, dir, "/");
}

fn isSystemDir(dir: []const u8) bool {
    if (dir.len == 0 or dir[0] != '/') return true;
    for (system_dirs) |s| {
        if (std.mem.eql(u8, dir, s)) return true;
    }
    if (std.mem.startsWith(u8, dir, "/System/")) return true;
    return false;
}

fn hasDotDot(dir: []const u8) bool {
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

fn isWritableDir(dir: []const u8) bool {
    if (dir.len == 0 or dir[0] != '/' or hasDotDot(dir)) return false;
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{dir}) catch |err| switch (err) {
        error.NameTooLong => return false,
    };
    if (c.access(z.ptr, c.W_OK | c.X_OK) != 0) return false;
    const dp = c.opendir(z.ptr) orelse return false;
    _ = c.closedir(dp);
    return true;
}

fn isInPath(path_env: []const u8, dir: []const u8) bool {
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |raw| {
        const clean = normalizeDir(raw);
        if (clean.len == 0) continue;
        if (std.mem.eql(u8, clean, dir)) return true;
    }
    return false;
}

fn fallbackDir(buf: *sys.PathBuf, home_dir: []const u8) error{NameTooLong}![:0]const u8 {
    const clean = std.mem.trimEnd(u8, home_dir, "/");
    return sys.pathZ(buf, "{s}/.local/bin", .{clean});
}

fn appendUnique(gpa: std.mem.Allocator, list: *std.ArrayList(Candidate), cand: Candidate) error{OutOfMemory}!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing.dir, cand.dir)) return;
    }
    try list.append(gpa, cand);
}

fn collectCandidates(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(Candidate),
    path_env: []const u8,
    fallback_dir: []const u8,
    include_macos_standard_dirs: bool,
) error{OutOfMemory}!void {
    // Tier 1: preferred standard dirs present on PATH and writable.
    for (preferred_standard_dirs) |std_dir| {
        if (isInPath(path_env, std_dir) and isWritableDir(std_dir)) {
            try appendUnique(gpa, list, .{ .dir = std_dir, .on_path = true });
        }
    }

    // Tier 2: other user-writable non-system directories already on PATH, in PATH order.
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |raw| {
        const clean = normalizeDir(raw);
        if (isSystemDir(clean) or hasDotDot(clean)) continue;
        if (!isWritableDir(clean)) continue;
        try appendUnique(gpa, list, .{
            .dir = clean,
            .on_path = true,
        });
    }

    // Tier 3: macOS standard dirs when writable, even if not on the current process's PATH.
    if (include_macos_standard_dirs and sys.is_darwin) {
        for (preferred_standard_dirs) |std_dir| {
            if (isWritableDir(std_dir)) {
                try appendUnique(gpa, list, .{
                    .dir = std_dir,
                    .on_path = isInPath(path_env, std_dir),
                });
            }
        }
    }

    // Tier 4: fallback `<home_dir>/.local/bin` (always appended if not already listed).
    try appendUnique(gpa, list, .{
        .dir = fallback_dir,
        .on_path = isInPath(path_env, fallback_dir),
    });
}

fn inspectAt(gpa: std.mem.Allocator, cand: Candidate, app_ravine_path: []const u8) Error!State {
    var link_buf: sys.PathBuf = undefined;
    const link_z = try sys.pathZ(&link_buf, "{s}/ravine", .{cand.dir});
    const info = sys.stat(link_z) catch |err| switch (err) {
        error.NotFound => {
            return .{
                .status = .absent,
                .link_path = try gpa.dupe(u8, link_z),
                .target_path = null,
                .dir_on_path = cand.on_path,
            };
        },
        error.AccessDenied => return error.AccessDenied,
        error.NameTooLong => return error.NameTooLong,
        error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };

    if (info.kind == .symlink) {
        const target = try readlinkAlloc(gpa, link_z);
        errdefer gpa.free(target);
        const owned_link = try gpa.dupe(u8, link_z);
        return .{
            .status = if (isRavineTarget(target, app_ravine_path)) .linked else .file_in_way,
            .link_path = owned_link,
            .target_path = target,
            .dir_on_path = cand.on_path,
        };
    }

    return .{
        .status = .file_in_way,
        .link_path = try gpa.dupe(u8, link_z),
        .target_path = null,
        .dir_on_path = cand.on_path,
    };
}

fn readlinkAlloc(gpa: std.mem.Allocator, path: [:0]const u8) error{ ReadFailed, OutOfMemory }![]u8 {
    var buf: [sys.path_max]u8 = undefined;
    const n = c.readlink(path.ptr, &buf, buf.len);
    if (n < 0 or @as(usize, @intCast(n)) >= buf.len) return error.ReadFailed;
    return gpa.dupe(u8, buf[0..@intCast(n)]);
}

fn parentDir(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    if (slash == 0) return "/";
    return path[0..slash];
}

fn mkdirPublic(path: [:0]const u8) Error!void {
    if (c.mkdir(path.ptr, 0o755) == 0) return;
    switch (c.errno(@as(c_int, -1))) {
        .EXIST => {
            const dp = c.opendir(path.ptr) orelse return error.WriteFailed;
            _ = c.closedir(dp);
        },
        .ACCES, .PERM => return error.AccessDenied,
        .NAMETOOLONG => return error.NameTooLong,
        else => return error.WriteFailed,
    }
}

fn ensureFallbackDir(home_dir: []const u8) Error!void {
    const clean = std.mem.trimEnd(u8, home_dir, "/");
    var local_buf: sys.PathBuf = undefined;
    const local_z = try sys.pathZ(&local_buf, "{s}/.local", .{clean});
    try mkdirPublic(local_z);
    var bin_buf: sys.PathBuf = undefined;
    const bin_z = try sys.pathZ(&bin_buf, "{s}/.local/bin", .{clean});
    try mkdirPublic(bin_z);
}

fn atomicRelink(gpa: std.mem.Allocator, link_path: []const u8, app_ravine_path: []const u8) Error!void {
    const dir = parentDir(link_path);
    var name_buf: [64]u8 = undefined;
    const tmp_name = sys.uniqueName(&name_buf, ".ravine-link-") catch |err| switch (err) {
        error.EntropyFailed => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    var tmp_buf: sys.PathBuf = undefined;
    const tmp_z = try sys.pathZ(&tmp_buf, "{s}/{s}", .{ dir, tmp_name });
    var app_buf: sys.PathBuf = undefined;
    const app_z = try sys.pathZ(&app_buf, "{s}", .{app_ravine_path});
    var link_buf: sys.PathBuf = undefined;
    const link_z = try sys.pathZ(&link_buf, "{s}", .{link_path});

    if (c.symlink(app_z.ptr, tmp_z.ptr) != 0) {
        return switch (c.errno(@as(c_int, -1))) {
            .ACCES, .PERM => error.AccessDenied,
            .NAMETOOLONG => error.NameTooLong,
            else => error.WriteFailed,
        };
    }
    errdefer sys.unlink(tmp_z) catch |err| switch (err) {
        // Best-effort cleanup of our temporary symlink on failure.
        error.WriteFailed => {},
    };

    // Re-check before atomic swap so we never replace a regular file or foreign symlink.
    const info = sys.stat(link_z) catch |err| switch (err) {
        error.NotFound => return error.WriteFailed,
        error.AccessDenied => return error.AccessDenied,
        error.NameTooLong => return error.NameTooLong,
        error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };
    if (info.kind != .symlink) return error.WriteFailed;
    const existing = try readlinkAlloc(gpa, link_z);
    defer gpa.free(existing);
    if (!isRavineTarget(existing, app_ravine_path)) return error.WriteFailed;

    sys.rename(tmp_z, link_z) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const testdir = @import("testdir.zig");

fn makeFakeAppRavine(dir: [:0]const u8, app_name: []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    var sub: sys.PathBuf = undefined;
    try mkdirPublic(try sys.pathZ(&sub, "{s}/{s}", .{ dir, app_name }));
    try mkdirPublic(try sys.pathZ(&sub, "{s}/{s}/Contents", .{ dir, app_name }));
    const helpers = try sys.pathZ(&sub, "{s}/{s}/Contents/Helpers", .{ dir, app_name });
    try mkdirPublic(helpers);
    try sys.writeFileAtomic(helpers, "ravine", "#!/bin/sh\necho ravine 0.2.0, protocol 9\n");
    const bin = try sys.pathZ(buf, "{s}/{s}/Contents/Helpers/ravine", .{ dir, app_name });
    try sys.chmod(bin, 0o755);
    return bin;
}

test "install prefers writable PATH dir over ~/.local/bin and points symlink into Ravine.app" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();

    var home_buf: sys.PathBuf = undefined;
    const home = try sys.pathZ(&home_buf, "{s}/home", .{root});
    try mkdirPublic(home);

    var bin_buf: sys.PathBuf = undefined;
    const writable_bin = try sys.pathZ(&bin_buf, "{s}/path-bin", .{root});
    try mkdirPublic(writable_bin);

    var app_buf: sys.PathBuf = undefined;
    const app_ravine = try makeFakeAppRavine(root, "Ravine.app", &app_buf);

    var path_env_buf: sys.PathBuf = undefined;
    const path_env = try sys.pathZ(&path_env_buf, "/usr/bin:/bin:relative/bin:{s}", .{writable_bin});

    const opts: Options = .{
        .app_ravine_path = app_ravine,
        .path_env = path_env,
        .home_dir = home,
        .include_macos_standard_dirs = false,
    };

    var before = try state(gpa, opts);
    defer before.deinit(gpa);
    try testing.expectEqual(Status.absent, before.status);
    try testing.expect(before.dir_on_path);
    try testing.expectEqual(@as(?[]u8, null), before.target_path);

    var want_link_buf: sys.PathBuf = undefined;
    const want_link = try sys.pathZ(&want_link_buf, "{s}/ravine", .{writable_bin});
    try testing.expectEqualStrings(want_link, before.link_path);

    var installed = try install(gpa, opts);
    defer installed.deinit(gpa);
    try testing.expectEqual(Status.linked, installed.status);
    try testing.expect(installed.dir_on_path);
    try testing.expectEqualStrings(want_link, installed.link_path);
    try testing.expectEqualStrings(app_ravine, installed.target_path.?);

    // Verify actual symlink on disk points into Contents/Helpers/ravine and ~/.local/bin was not created.
    const on_disk = try readlinkAlloc(gpa, want_link);
    defer gpa.free(on_disk);
    try testing.expectEqualStrings(app_ravine, on_disk);
    var local_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&local_buf, "{s}/.local", .{home})));

    // Second install is an idempotent no-op.
    var again = try install(gpa, opts);
    defer again.deinit(gpa);
    try testing.expectEqual(Status.linked, again.status);
    try testing.expectEqualStrings(app_ravine, again.target_path.?);
}

test "install falls back to ~/.local/bin/ravine when no PATH dir is writable" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();

    var home_buf: sys.PathBuf = undefined;
    const home = try sys.pathZ(&home_buf, "{s}/home", .{root});
    try mkdirPublic(home);

    var ro_buf: sys.PathBuf = undefined;
    const ro_bin = try sys.pathZ(&ro_buf, "{s}/ro-bin", .{root});
    try mkdirPublic(ro_bin);
    if (sys.geteuid() != 0) try sys.chmod(ro_bin, 0o555);
    defer if (sys.geteuid() != 0) sys.chmod(ro_bin, 0o755) catch {};

    var app_buf: sys.PathBuf = undefined;
    const app_ravine = try makeFakeAppRavine(root, "Ravine.app", &app_buf);

    var path_env_buf: sys.PathBuf = undefined;
    const path_env = if (sys.geteuid() != 0)
        try sys.pathZ(&path_env_buf, "/usr/bin:/nonexistent-ravine-dir:{s}", .{ro_bin})
    else
        try sys.pathZ(&path_env_buf, "/usr/bin:/nonexistent-ravine-dir", .{});

    const opts: Options = .{
        .app_ravine_path = app_ravine,
        .path_env = path_env,
        .home_dir = home,
        .include_macos_standard_dirs = false,
    };

    var installed = try install(gpa, opts);
    defer installed.deinit(gpa);
    try testing.expectEqual(Status.linked, installed.status);
    try testing.expect(!installed.dir_on_path);

    var want_buf: sys.PathBuf = undefined;
    const want = try sys.pathZ(&want_buf, "{s}/.local/bin/ravine", .{home});
    try testing.expectEqualStrings(want, installed.link_path);
    try testing.expectEqualStrings(app_ravine, installed.target_path.?);

    var bin_dir_buf: sys.PathBuf = undefined;
    const bin_info = try sys.stat(try sys.pathZ(&bin_dir_buf, "{s}/.local/bin", .{home}));
    try testing.expectEqual(sys.Info.Kind.directory, bin_info.kind);
}

test "install refuses to replace an existing regular file and leaves its bytes untouched, with clean contrast" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();

    var home_buf: sys.PathBuf = undefined;
    const home = try sys.pathZ(&home_buf, "{s}/home", .{root});
    try mkdirPublic(home);

    var bin_buf: sys.PathBuf = undefined;
    const bin = try sys.pathZ(&bin_buf, "{s}/bin", .{root});
    try mkdirPublic(bin);

    var app_buf: sys.PathBuf = undefined;
    const app_ravine = try makeFakeAppRavine(root, "Ravine.app", &app_buf);

    const user_bytes = "#!/bin/sh\necho user-owned-ravine\n";
    try sys.writeFileAtomic(bin, "ravine", user_bytes);

    const opts: Options = .{
        .app_ravine_path = app_ravine,
        .path_env = bin,
        .home_dir = home,
        .include_macos_standard_dirs = false,
    };

    var want_buf: sys.PathBuf = undefined;
    const want = try sys.pathZ(&want_buf, "{s}/ravine", .{bin});

    // Regular file in the way: refused and untouched.
    var res = try install(gpa, opts);
    defer res.deinit(gpa);
    try testing.expectEqual(Status.file_in_way, res.status);
    try testing.expectEqualStrings(want, res.link_path);
    try testing.expectEqual(@as(?[]u8, null), res.target_path);

    const after_bytes = try sys.readFileAlloc(gpa, want, 1024);
    defer gpa.free(after_bytes);
    try testing.expectEqualStrings(user_bytes, after_bytes);

    // Contrast: once the user removes their file, install succeeds cleanly.
    try sys.unlink(want);
    var ok = try install(gpa, opts);
    defer ok.deinit(gpa);
    try testing.expectEqual(Status.linked, ok.status);
    try testing.expectEqualStrings(want, ok.link_path);
    try testing.expectEqualStrings(app_ravine, ok.target_path.?);
}

test "install refuses to replace a symlink pointing outside Ravine.app and leaves it untouched" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();

    var home_buf: sys.PathBuf = undefined;
    const home = try sys.pathZ(&home_buf, "{s}/home", .{root});
    try mkdirPublic(home);

    var bin_buf: sys.PathBuf = undefined;
    const bin = try sys.pathZ(&bin_buf, "{s}/bin", .{root});
    try mkdirPublic(bin);

    var app_buf: sys.PathBuf = undefined;
    const app_ravine = try makeFakeAppRavine(root, "Ravine.app", &app_buf);

    var foreign_buf: sys.PathBuf = undefined;
    const foreign = try sys.pathZ(&foreign_buf, "{s}/other-tool", .{root});
    try sys.writeFileAtomic(root, "other-tool", "foreign");

    var link_buf: sys.PathBuf = undefined;
    const link = try sys.pathZ(&link_buf, "{s}/ravine", .{bin});
    try testing.expectEqual(@as(c_int, 0), c.symlink(foreign.ptr, link.ptr));

    const opts: Options = .{
        .app_ravine_path = app_ravine,
        .path_env = bin,
        .home_dir = home,
        .include_macos_standard_dirs = false,
    };

    var res = try install(gpa, opts);
    defer res.deinit(gpa);
    try testing.expectEqual(Status.file_in_way, res.status);
    try testing.expectEqualStrings(link, res.link_path);
    try testing.expectEqualStrings(foreign, res.target_path.?);

    const on_disk = try readlinkAlloc(gpa, link);
    defer gpa.free(on_disk);
    try testing.expectEqualStrings(foreign, on_disk);
}

/// Memory that runs out at `failing`'s index, and a link that someone changes under a call: once the
/// call has read the link and keeps its path, the link points to `meanwhile`.
const ChangingLink = struct {
    failing: testing.FailingAllocator,
    link: [:0]const u8,
    meanwhile: ?[:0]const u8,

    fn allocator(self: *ChangingLink) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(ctx: *anyopaque) *ChangingLink {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self = of(ctx);
        if (self.meanwhile) |target| if (len == self.link.len and alignment == .@"1") {
            sys.unlink(self.link) catch return null;
            if (c.symlink(target, self.link) != 0) return null;
            self.meanwhile = null;
        };
        return self.failing.allocator().rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        return of(ctx).failing.allocator().rawResize(memory, alignment, len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        return of(ctx).failing.allocator().rawRemap(memory, alignment, len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        of(ctx).failing.allocator().rawFree(memory, alignment, ra);
    }
};

test "a link installed, moved or removed with no memory left frees what it holds once" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();
    var bin_buf: sys.PathBuf = undefined;
    const bin = try sys.pathZ(&bin_buf, "{s}/bin", .{root});
    try mkdirPublic(bin);
    var app_buf: sys.PathBuf = undefined;
    const app = try makeFakeAppRavine(root, "Ravine.app", &app_buf);
    const opts: Options = .{ .app_ravine_path = app, .path_env = bin, .home_dir = root, .include_macos_standard_dirs = false };
    const moved = "/moved/Ravine.app/Contents/Helpers/ravine";
    const foreign = "/usr/local/bin/other";
    for ([_]struct { op: *const fn (std.mem.Allocator, Options) Error!State, before: ?[:0]const u8, meanwhile: ?[:0]const u8 = null, status: Status, target: ?[]const u8 }{
        .{ .op = install, .before = null, .status = .linked, .target = app },
        .{ .op = install, .before = moved, .status = .linked, .target = app },
        .{ .op = install, .before = foreign, .status = .file_in_way, .target = foreign },
        .{ .op = remove, .before = null, .status = .absent, .target = null },
        .{ .op = remove, .before = moved, .status = .absent, .target = null },
        .{ .op = remove, .before = foreign, .status = .file_in_way, .target = foreign },
        // Someone else's link took its place since it was looked at: it is left, and said.
        .{ .op = remove, .before = moved, .meanwhile = foreign, .status = .file_in_way, .target = foreign },
    }) |case| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var link_buf: sys.PathBuf = undefined;
            const link = try sys.pathZ(&link_buf, "{s}/ravine", .{bin});
            try sys.unlink(link);
            if (case.before) |target| try testing.expectEqual(@as(c_int, 0), c.symlink(target, link.ptr));
            var memory: ChangingLink = .{ .failing = .init(gpa, .{ .fail_index = fail_index }), .link = link, .meanwhile = case.meanwhile };
            var made = case.op(memory.allocator(), opts) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            defer made.deinit(gpa);
            try testing.expectEqual(case.status, made.status);
            try testing.expectEqualDeep(case.target, @as(?[]const u8, made.target_path));
            break;
        }
    }
}

test "install atomically relinks when an existing symlink points to a moved Ravine.app" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();

    var home_buf: sys.PathBuf = undefined;
    const home = try sys.pathZ(&home_buf, "{s}/home", .{root});
    try mkdirPublic(home);

    var bin_buf: sys.PathBuf = undefined;
    const bin = try sys.pathZ(&bin_buf, "{s}/bin", .{root});
    try mkdirPublic(bin);

    var old_dir_buf: sys.PathBuf = undefined;
    const old_dir = try sys.pathZ(&old_dir_buf, "{s}/old", .{root});
    try mkdirPublic(old_dir);
    var new_dir_buf: sys.PathBuf = undefined;
    const new_dir = try sys.pathZ(&new_dir_buf, "{s}/new", .{root});
    try mkdirPublic(new_dir);

    var old_app_buf: sys.PathBuf = undefined;
    const old_ravine = try makeFakeAppRavine(old_dir, "Ravine.app", &old_app_buf);
    var new_app_buf: sys.PathBuf = undefined;
    const new_ravine = try makeFakeAppRavine(new_dir, "Ravine.app", &new_app_buf);

    try testing.expect(isRavineTarget("/Applications/Ravine.app/Contents/Helpers/ravine", ""));
    try testing.expect(isRavineTarget("/Users/u/Downloads/ravine.app/Contents/Helpers/ravine", ""));
    try testing.expect(!isRavineTarget("Ravine.app/Contents/Helpers/ravine", ""));
    try testing.expect(!isRavineTarget("/Applications/Other.app/Contents/Helpers/ravine", ""));
    try testing.expect(!isRavineTarget("/Applications/OldRavine.app/Contents/Helpers/ravine", ""));

    var link_buf: sys.PathBuf = undefined;
    const link = try sys.pathZ(&link_buf, "{s}/ravine", .{bin});
    try testing.expectEqual(@as(c_int, 0), c.symlink(old_ravine.ptr, link.ptr));

    const opts: Options = .{
        .app_ravine_path = new_ravine,
        .path_env = bin,
        .home_dir = home,
        .include_macos_standard_dirs = false,
    };

    var res = try install(gpa, opts);
    defer res.deinit(gpa);
    try testing.expectEqual(Status.linked, res.status);
    try testing.expectEqualStrings(new_ravine, res.target_path.?);

    const on_disk = try readlinkAlloc(gpa, link);
    defer gpa.free(on_disk);
    try testing.expectEqualStrings(new_ravine, on_disk);
}

test "a link to an app that is gone is said to be no command, is moved by an install, and is removed" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();
    var buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "home", "bin", "Applications", "Applications/Ravine.app", "Applications/Ravine.app/Contents", "Applications/Ravine.app/Contents/Helpers" }) |sub| {
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/{s}", .{ root, sub }));
    }
    var app_buf: sys.PathBuf = undefined;
    const app = try sys.pathZ(&app_buf, "{s}/Applications/Ravine.app/Contents/Helpers/ravine", .{root});
    try testdir.writeFile(root, "Applications/Ravine.app/Contents/Helpers/ravine", "x");
    var home_buf: sys.PathBuf = undefined;
    var bin_buf: sys.PathBuf = undefined;
    const opts: Options = .{
        .app_ravine_path = app,
        .path_env = try sys.pathZ(&bin_buf, "{s}/bin", .{root}),
        .home_dir = try sys.pathZ(&home_buf, "{s}/home", .{root}),
        .include_macos_standard_dirs = false,
    };
    var link_buf: sys.PathBuf = undefined;
    const link = try sys.pathZ(&link_buf, "{s}/bin/ravine", .{root});
    // As the app opened from its disk image made it, before the image was ejected.
    try testing.expectEqual(@as(c_int, 0), c.symlink("/Volumes/Ravine gone/Ravine.app/Contents/Helpers/ravine", link.ptr));
    var before = try state(gpa, opts);
    defer before.deinit(gpa);
    try testing.expectEqual(Status.absent, before.status);
    try testing.expectEqualStrings(link, before.link_path);
    var installed = try install(gpa, opts);
    defer installed.deinit(gpa);
    var after = try state(gpa, opts);
    defer after.deinit(gpa);
    for ([_]*const State{ &installed, &after }) |now| {
        try testing.expectEqual(Status.linked, now.status);
        try testing.expectEqualStrings(app, now.target_path.?);
    }
    // One whose app is gone is still Ravine's own to remove.
    try sys.unlink(link);
    try testing.expectEqual(@as(c_int, 0), c.symlink("/Volumes/Ravine gone/Ravine.app/Contents/Helpers/ravine", link.ptr));
    var removed = try remove(gpa, opts);
    defer removed.deinit(gpa);
    try testing.expectError(error.NotFound, sys.stat(link));
}

test "remove unlinks a Ravine symlink and refuses to remove a foreign file or symlink" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();

    var home_buf: sys.PathBuf = undefined;
    const home = try sys.pathZ(&home_buf, "{s}/home", .{root});
    try mkdirPublic(home);

    var bin_buf: sys.PathBuf = undefined;
    const bin = try sys.pathZ(&bin_buf, "{s}/bin", .{root});
    try mkdirPublic(bin);

    var app_buf: sys.PathBuf = undefined;
    const app_ravine = try makeFakeAppRavine(root, "Ravine.app", &app_buf);

    const opts: Options = .{
        .app_ravine_path = app_ravine,
        .path_env = bin,
        .home_dir = home,
        .include_macos_standard_dirs = false,
    };

    var link_buf: sys.PathBuf = undefined;
    const link = try sys.pathZ(&link_buf, "{s}/ravine", .{bin});

    // Install then remove Ravine symlink cleanly.
    var inst = try install(gpa, opts);
    inst.deinit(gpa);
    var rm_ok = try remove(gpa, opts);
    defer rm_ok.deinit(gpa);
    try testing.expectEqual(Status.absent, rm_ok.status);
    try testing.expectError(error.NotFound, sys.stat(link));

    // Foreign regular file: remove refuses and leaves it intact.
    try sys.writeFileAtomic(bin, "ravine", "keep-me");
    var rm_reg = try remove(gpa, opts);
    defer rm_reg.deinit(gpa);
    try testing.expectEqual(Status.file_in_way, rm_reg.status);
    const kept = try sys.readFileAlloc(gpa, link, 64);
    defer gpa.free(kept);
    try testing.expectEqualStrings("keep-me", kept);
    try sys.unlink(link);

    // Foreign symlink: remove refuses and leaves it intact.
    try testing.expectEqual(@as(c_int, 0), c.symlink("/usr/local/bin/other", link.ptr));
    var rm_sym = try remove(gpa, opts);
    defer rm_sym.deinit(gpa);
    try testing.expectEqual(Status.file_in_way, rm_sym.status);
    const still_sym = try readlinkAlloc(gpa, link);
    defer gpa.free(still_sym);
    try testing.expectEqualStrings("/usr/local/bin/other", still_sym);
}
