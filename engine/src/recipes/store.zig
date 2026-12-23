//! Where Ravine keeps recipes and the disks built from them (`recipe-stored-by-ravine`,
//! `nix-store-shared`, `made-from-a-recipe`), under the engine's data directory:
//!
//! ```
//! {data}/recipes/definitions/<name>/recipe.toml   the recipe, as it was given
//! {data}/recipes/definitions/<name>/lock.json     its lock
//! {data}/recipes/cache/<arch>-<hash>/disk.raw     the disk built from it, once whole
//! {data}/recipes/cache/<arch>-<hash>/meta.json    what that disk was built from
//! {data}/recipes/cache/<arch>-<hash>/build.lock   held by the one build under way
//! ```
//!
//! **A recipe and its lock are one thing.** `register` writes both into a new folder, each file
//! flushed, and puts the folder in place in one step: a reader sees the old pair or the new
//! pair, never a recipe with another recipe's lock, whatever stops the machine. `load` holds
//! the lock to the recipe again before it gives either.
//!
//! **A kept disk is there or it is not.** A cache entry is published when its `disk.raw` exists
//! and its `meta.json` names the same recipe, architecture and base system. The builder writes
//! `meta.json` first and renames the finished disk into place last (`builder.zig`), so a disk
//! that is there is whole.
//!
//! Every call goes through the `sys.Sys` it is given, so the same code runs on the simulated
//! machine of the tests, which stops it at every call.

const std = @import("std");
const io = @import("io");
const catalog = @import("catalog.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");

const sys = io.sys;
const Sys = sys.Sys;
const Arch = catalog.Arch;

pub const recipe_file = "recipe.toml";
pub const lock_file = "lock.json";
pub const disk_file = "disk.raw";
pub const disk_tmp_file = "disk.raw.tmp";
pub const meta_file = "meta.json";
pub const build_lock_file = "build.lock";
/// The folder a recipe is written in before it is put in place: no recipe has such a name.
const new_dir_prefix = ".new-";
const registry_lock_file = ".lock";

/// The longest name a recipe is registered under.
pub const name_max = 63;

/// Whether `name` is one a recipe is registered under: lower-case letters, digits and `-`,
/// starting with a letter or a digit. It is a folder's name, so it holds no `/` and no `.`.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > name_max) return false;
    if (name[0] == '-') return false;
    for (name) |b| {
        if (!(std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '-')) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// A lock two writers of one folder take in turn
// ---------------------------------------------------------------------------------------------

pub const LockError = error{
    /// Another writer held the lock for the whole wait.
    Busy,
    /// The wait was called off.
    Cancelled,
    IoFailed,
};

/// An exclusive lock on a file, held until `release`, or until the process ends.
pub const FileLock = struct {
    s: *const Sys,
    fd: sys.Fd,

    /// Takes the lock on `path`, made if it is not there, waiting up to `wait_ms` for another
    /// holder to let go and asking `stopping` each `poll_ms`.
    pub fn acquire(s: *const Sys, path: [:0]const u8, wait_ms: u32, poll_ms: u32, stopping: ?*const std.atomic.Value(bool)) LockError!FileLock {
        const fd = s.open(path, .read_write_create) catch return error.IoFailed;
        errdefer s.close(fd);
        const start = s.awakeNs() catch return error.IoFailed;
        while (true) {
            if (s.lockExclusive(fd)) |_| {
                return .{ .s = s, .fd = fd };
            } else |err| switch (err) {
                error.AlreadyLocked => {},
                error.LockFailed => return error.IoFailed,
            }
            if (stopping) |flag| {
                if (flag.load(.acquire)) return error.Cancelled;
            }
            const now = s.awakeNs() catch return error.IoFailed;
            if (now - start >= @as(u64, wait_ms) * std.time.ns_per_ms) return error.Busy;
            sys.sleepMs(@max(poll_ms, 1));
        }
    }

    /// Lets go of the lock: closing the descriptor is what releases it.
    pub fn release(l: *FileLock) void {
        l.s.close(l.fd);
        l.* = undefined;
    }
};

/// Whose something in a data directory is, as the lock on the file that marks it says.
pub const Owner = enum {
    /// A process that runs, or one that cannot be told of.
    held,
    /// A process that ended.
    gone,
    /// It has no mark: an earlier version of Ravine made it, which may still be at work on it.
    unmarked,
};

/// Whose the thing is that the file at `path` marks.
pub fn ownerOf(s: *const Sys, path: [:0]const u8) Owner {
    const fd = s.open(path, .write_existing) catch |err| return switch (err) {
        error.NotFound => .unmarked,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => .held,
    };
    // Found free, the lock is let go at once: closing the descriptor does it.
    defer s.close(fd);
    s.lockExclusive(fd) catch |err| return switch (err) {
        error.AlreadyLocked, error.LockFailed => .held,
    };
    return .gone;
}

/// Whether `name` is `prefix` and the hex digits Ravine puts after it, from 1 to 16: what only
/// looks like one of its names is not its to remove.
pub fn isMadeName(name: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    const digits = name[prefix.len..];
    if (digits.len == 0 or digits.len > 16) return false;
    for (digits) |b| switch (b) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// How long what has no mark is left alone after it last changed: longer than any build runs.
const unmarked_rest_ns: i128 = std.time.ns_per_day;

/// Whether the file or folder at `path` changed so lately that, unmarked, it may be at work. One
/// that cannot be looked at, or that changed after now by the clock, may be.
pub fn changedLately(s: *const Sys, path: [:0]const u8) bool {
    const info = s.stat(path) catch |err| return switch (err) {
        error.NotFound => false,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => true,
    };
    const now = s.wallNs() catch return true;
    return @as(i128, now) - info.mtime_ns < unmarked_rest_ns;
}

// ---------------------------------------------------------------------------------------------
// The registry of recipes
// ---------------------------------------------------------------------------------------------

pub const RegisterError = error{
    BadName,
    /// The text is not a recipe: the diagnostic says the line and why.
    Unreadable,
    /// The lock given with the recipe is not this recipe's (`nix.verifyLock`).
    BadLock,
    LockMismatch,
    /// The lock given with the recipe is one an earlier Ravine made (`nix.olderForm`).
    Older,
    Busy,
    IoFailed,
    OutOfMemory,
};

pub const LoadError = error{
    BadName,
    NotFound,
    /// What is stored is no recipe, or its lock is not its own: neither is given.
    Corrupt,
    /// An earlier Ravine registered it, with a lock of a form this one does not read
    /// (`nix.olderForm`). Its text is whole (`Registry.textPath`): the recipe is registered again.
    Older,
    IoFailed,
    OutOfMemory,
};

pub const RemoveError = error{ BadName, NotFound, Busy, IoFailed, OutOfMemory };
pub const ListError = error{ IoFailed, OutOfMemory };

/// What a registration gave.
pub const Registered = struct {
    pin: nix.Pin,
    content_hash: [nix.hash_hex_len]u8,
};

/// A recipe read from the registry with its lock, the lock held to it.
pub const Loaded = struct {
    /// The recipe's text as it was given, which `recipe` points into.
    source: []u8,
    lock_text: []u8,
    recipe: *toml.Recipe,
    resolved: nix.OwnedResolved,
    pin: nix.Pin,
    content_hash: [nix.hash_hex_len]u8,

    pub fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
        l.resolved.deinit();
        gpa.destroy(l.recipe);
        gpa.free(l.lock_text);
        gpa.free(l.source);
        l.* = undefined;
    }
};

pub const Registry = struct {
    s: *const Sys,
    /// The engine's data directory, which is there.
    data_dir: []const u8,
    /// How long a writer waits for another to finish.
    lock_wait_ms: u32 = 10_000,

    fn definitionsDir(r: *const Registry, buf: *sys.PathBuf) error{IoFailed}![:0]const u8 {
        return sys.pathZ(buf, "{s}/recipes/definitions", .{r.data_dir}) catch return error.IoFailed;
    }

    /// Makes `{data}/recipes/definitions`, each folder made durable in its parent.
    fn ensureDirs(r: *const Registry, definitions: [:0]const u8) error{IoFailed}!void {
        var data_buf: sys.PathBuf = undefined;
        const data = sys.pathZ(&data_buf, "{s}", .{r.data_dir}) catch return error.IoFailed;
        var recipes_buf: sys.PathBuf = undefined;
        const recipes = sys.pathZ(&recipes_buf, "{s}/recipes", .{r.data_dir}) catch return error.IoFailed;
        r.s.mkdirPrivate(recipes) catch return error.IoFailed;
        r.s.flushDir(data) catch return error.IoFailed;
        r.s.mkdirPrivate(definitions) catch return error.IoFailed;
        r.s.flushDir(recipes) catch return error.IoFailed;
    }

    fn lockPath(buf: *sys.PathBuf, definitions: [:0]const u8) error{IoFailed}![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ definitions, registry_lock_file }) catch return error.IoFailed;
    }

    /// Registers `source` under `name` at `resolved`, in place of any recipe of that name. `diag`
    /// says why a text that is no recipe was refused.
    pub fn register(r: *const Registry, gpa: std.mem.Allocator, name: []const u8, source: []const u8, resolved: *const nix.Resolved, diag: *toml.Diagnostic) RegisterError!Registered {
        if (!validName(name)) return error.BadName;
        const recipe = try gpa.create(toml.Recipe);
        defer gpa.destroy(recipe);
        toml.parseInto(recipe, source, diag) catch return error.Unreadable;
        if (!nix.validateResolved(recipe, resolved)) return error.BadLock;
        const pin = resolved.primaryPin() orelse return error.BadLock;
        var lock = try nix.lockAlloc(gpa, recipe, resolved);
        defer lock.deinit(gpa);
        // One larger is one `load` would not read back.
        if (lock.text.len > nix.lock_max) return error.BadLock;
        try r.place(gpa, name, source, lock.text);
        return .{ .pin = pin, .content_hash = lock.content_hash };
    }

    /// Registers a recipe that came with its lock, as from another host: the lock is taken only
    /// when it is this recipe's own, and the recipe is then built at the lock's resolved facts.
    pub fn import(r: *const Registry, gpa: std.mem.Allocator, name: []const u8, source: []const u8, lock_text: []const u8, diag: *toml.Diagnostic) RegisterError!Registered {
        if (!validName(name)) return error.BadName;
        const recipe = try gpa.create(toml.Recipe);
        defer gpa.destroy(recipe);
        toml.parseInto(recipe, source, diag) catch return error.Unreadable;
        var held = nix.verifyLock(gpa, recipe, lock_text) catch |err| switch (err) {
            error.TooLarge, error.BadLock => return error.BadLock,
            error.LockMismatch, error.Older => |e| return e,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer held.deinit();
        try r.place(gpa, name, source, lock_text);
        return .{ .pin = held.pin, .content_hash = held.content_hash };
    }

    /// Writes the pair into a new folder and puts the folder at `definitions/<name>` in one
    /// step.
    fn place(r: *const Registry, gpa: std.mem.Allocator, name: []const u8, source: []const u8, lock_text: []const u8) error{ Busy, IoFailed, OutOfMemory }!void {
        const s = r.s;
        var defs_buf: sys.PathBuf = undefined;
        const definitions = try r.definitionsDir(&defs_buf);
        try r.ensureDirs(definitions);

        var lock_buf: sys.PathBuf = undefined;
        var held = FileLock.acquire(s, try lockPath(&lock_buf, definitions), r.lock_wait_ms, 10, null) catch |err| switch (err) {
            error.Busy => return error.Busy,
            error.Cancelled, error.IoFailed => return error.IoFailed,
        };
        defer held.release();

        // Folders an earlier writer left when the machine stopped under it.
        try r.sweep(gpa, definitions);

        var name_buf: [64]u8 = undefined;
        const new_name = s.uniqueName(&name_buf, new_dir_prefix) catch return error.IoFailed;
        var new_buf: sys.PathBuf = undefined;
        const new_dir = sys.pathZ(&new_buf, "{s}/{s}", .{ definitions, new_name }) catch return error.IoFailed;
        var final_buf: sys.PathBuf = undefined;
        const final_dir = sys.pathZ(&final_buf, "{s}/{s}", .{ definitions, name }) catch return error.IoFailed;

        s.mkdirExclusive(new_dir) catch return error.IoFailed;
        errdefer removeDefinition(s, new_dir);
        // The new folder is on the disk before it is put in place: the step that puts it there
        // is then the only change a stop can keep or lose.
        s.flushDir(definitions) catch return error.IoFailed;
        s.writeFileAtomic(new_dir, recipe_file, source) catch return error.IoFailed;
        s.writeFileAtomic(new_dir, lock_file, lock_text) catch return error.IoFailed;

        const placed = s.renameOrSwap(new_dir, final_dir) catch return error.IoFailed;
        s.flushDir(definitions) catch return error.IoFailed;
        switch (placed) {
            .renamed => {},
            // The folder that was in place is now at the new name: it goes.
            .swapped => removeDefinition(s, new_dir),
        }
        // The disks built from it, and those a removal that was stopped left.
        r.removeUnusedDisks(gpa);
    }

    /// Removes the disks kept for no registered recipe: gigabytes each, which nothing would ever copy
    /// again. A computer made from one has a copy of its own. The caller holds the registry's lock,
    /// so no recipe comes or goes meanwhile, and what it registered or removed is on the drive.
    ///
    /// One a build or a copy is at stays, and so does each while a registered recipe cannot be read,
    /// for it may be that recipe's: the next recipe registered or removed looks again. So does whatever a
    /// failure left.
    fn removeUnusedDisks(r: *const Registry, gpa: std.mem.Allocator) void {
        const s = r.s;
        var cache_buf: sys.PathBuf = undefined;
        const cache = sys.pathZ(&cache_buf, "{s}/recipes/cache", .{r.data_dir}) catch return;
        const kept = s.listDir(gpa, cache) catch return;
        defer sys.freeNames(gpa, kept);
        if (kept.len == 0) return;
        const names = r.list(gpa) catch return;
        defer sys.freeNames(gpa, names);
        const used = gpa.alloc([nix.hash_hex_len]u8, names.len) catch return;
        defer gpa.free(used);
        var defs_buf: sys.PathBuf = undefined;
        const definitions = r.definitionsDir(&defs_buf) catch return;
        for (names, used) |name, *hash| {
            var loaded = r.loadPair(gpa, definitions, name) catch return;
            defer loaded.deinit(gpa);
            hash.* = loaded.content_hash;
        }
        for (kept) |entry| {
            const key = keyOf(entry) orelse continue;
            for (used) |*hash| {
                if (std.mem.eql(u8, hash, &key.content_hash)) break;
            } else r.removeDisk(gpa, &key);
        }
    }

    /// Removes the disk kept for `key` with all that was built with it, unless a build or a copy has its
    /// lock. The folder and the lock stay, and take no room: whoever waits for the lock and whoever comes
    /// later take the same one, and find a disk that was never built.
    fn removeDisk(r: *const Registry, gpa: std.mem.Allocator, key: *const CacheKey) void {
        const s = r.s;
        var buf: sys.PathBuf = undefined;
        const lock = cachePath(&buf, r.data_dir, key, build_lock_file) catch return;
        var held = FileLock.acquire(s, lock, 0, 1, null) catch return;
        defer held.release();
        var dir_buf: sys.PathBuf = undefined;
        const dir = cachePath(&dir_buf, r.data_dir, key, "") catch return;
        const names = s.listDir(gpa, dir) catch return;
        defer sys.freeNames(gpa, names);
        for (names) |name| {
            if (std.mem.eql(u8, name, build_lock_file)) continue;
            const path = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
            s.unlink(path) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        }
        s.flushDir(dir) catch |err| switch (err) {
            // What comes back after a power cut goes the next time.
            error.WriteFailed => {},
        };
    }

    /// Removes a recipe's folder and the two files it holds. A failure leaves a folder the
    /// next writer sweeps, or one `load` reports as it finds it.
    fn removeDefinition(s: *const Sys, dir: [:0]const u8) void {
        for ([_][]const u8{ recipe_file, lock_file }) |file| {
            var buf: sys.PathBuf = undefined;
            const path = sys.pathZ(&buf, "{s}/{s}", .{ dir, file }) catch continue;
            s.unlink(path) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        }
        s.rmdir(dir) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }

    /// Removes every folder a writer left before it could put it in place. The caller holds
    /// the registry's lock, so none is another writer's.
    fn sweep(r: *const Registry, gpa: std.mem.Allocator, definitions: [:0]const u8) error{ IoFailed, OutOfMemory }!void {
        const names = r.s.listDir(gpa, definitions) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer sys.freeNames(gpa, names);
        for (names) |entry| {
            if (!std.mem.startsWith(u8, entry, new_dir_prefix)) continue;
            var buf: sys.PathBuf = undefined;
            const dir = sys.pathZ(&buf, "{s}/{s}", .{ definitions, entry }) catch return error.IoFailed;
            // A file `writeFileAtomic` left inside before its rename goes with the folder.
            r.s.removeNewFiles(gpa, dir) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
            removeDefinition(r.s, dir);
        }
    }

    /// Reads the recipe registered under `name` with its lock, and holds the lock to it. The two
    /// are read one after the other, so another writer may put a pair in place in between: a pair
    /// that does not hold together is read again with no writer at work before it is `Corrupt`.
    pub fn load(r: *const Registry, gpa: std.mem.Allocator, name: []const u8) LoadError!Loaded {
        if (!validName(name)) return error.BadName;
        var defs_buf: sys.PathBuf = undefined;
        const definitions = try r.definitionsDir(&defs_buf);
        return r.loadPair(gpa, definitions, name) catch |err| switch (err) {
            error.Corrupt => {
                var lock_buf: sys.PathBuf = undefined;
                var held = FileLock.acquire(r.s, try lockPath(&lock_buf, definitions), r.lock_wait_ms, 10, null) catch return error.Corrupt;
                defer held.release();
                return r.loadPair(gpa, definitions, name);
            },
            else => |e| return e,
        };
    }

    fn loadPair(r: *const Registry, gpa: std.mem.Allocator, definitions: [:0]const u8, name: []const u8) LoadError!Loaded {
        var recipe_buf: sys.PathBuf = undefined;
        const recipe_path = sys.pathZ(&recipe_buf, "{s}/{s}/{s}", .{ definitions, name, recipe_file }) catch return error.IoFailed;
        var lock_buf: sys.PathBuf = undefined;
        const lock_path = sys.pathZ(&lock_buf, "{s}/{s}/{s}", .{ definitions, name, lock_file }) catch return error.IoFailed;

        const source = r.s.readFileAlloc(gpa, recipe_path, toml.limits.source_max) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return error.Corrupt,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => return error.IoFailed,
        };
        errdefer gpa.free(source);
        const lock_text = r.s.readFileAlloc(gpa, lock_path, nix.lock_max) catch |err| switch (err) {
            // A recipe is never in place without its lock.
            error.NotFound, error.TooLarge => return error.Corrupt,
            error.OutOfMemory => return error.OutOfMemory,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => return error.IoFailed,
        };
        errdefer gpa.free(lock_text);

        // Asked before the text is read: a recipe of then may be one this Ravine does not read.
        if (try nix.olderForm(gpa, lock_text)) return error.Older;

        const recipe = try gpa.create(toml.Recipe);
        errdefer gpa.destroy(recipe);
        var diag: toml.Diagnostic = .{};
        toml.parseInto(recipe, source, &diag) catch return error.Corrupt;
        const held = nix.verifyLock(gpa, recipe, lock_text) catch |err| switch (err) {
            error.OutOfMemory, error.Older => |e| return e,
            error.TooLarge, error.BadLock, error.LockMismatch => return error.Corrupt,
        };
        return .{ .source = source, .lock_text = lock_text, .recipe = recipe, .resolved = held.resolved, .pin = held.pin, .content_hash = held.content_hash };
    }

    /// Where the text of the recipe registered under `name` is kept.
    pub fn textPath(r: *const Registry, buf: *sys.PathBuf, name: []const u8) error{IoFailed}![:0]const u8 {
        return sys.pathZ(buf, "{s}/recipes/definitions/{s}/{s}", .{ r.data_dir, name, recipe_file }) catch return error.IoFailed;
    }

    /// Removes the recipe registered under `name`, and the disks built from it that no other
    /// registered recipe has. A computer made from one keeps running, on a copy of its own.
    pub fn remove(r: *const Registry, gpa: std.mem.Allocator, name: []const u8) RemoveError!void {
        if (!validName(name)) return error.BadName;
        const s = r.s;
        var defs_buf: sys.PathBuf = undefined;
        const definitions = try r.definitionsDir(&defs_buf);
        var final_buf: sys.PathBuf = undefined;
        const final_dir = sys.pathZ(&final_buf, "{s}/{s}", .{ definitions, name }) catch return error.IoFailed;
        try mustBeThere(s, final_dir);

        var lock_buf: sys.PathBuf = undefined;
        var held = FileLock.acquire(s, try lockPath(&lock_buf, definitions), r.lock_wait_ms, 10, null) catch |err| switch (err) {
            error.Busy => return error.Busy,
            error.Cancelled, error.IoFailed => return error.IoFailed,
        };
        defer held.release();
        // Another may have removed it while this one waited.
        try mustBeThere(s, final_dir);
        try r.sweep(gpa, definitions);

        // The folder leaves its name in one step, then goes: a stop in between leaves a folder
        // the next writer sweeps, never half a recipe under its name.
        var name_buf: [64]u8 = undefined;
        const gone_name = s.uniqueName(&name_buf, new_dir_prefix) catch return error.IoFailed;
        var gone_buf: sys.PathBuf = undefined;
        const gone_dir = sys.pathZ(&gone_buf, "{s}/{s}", .{ definitions, gone_name }) catch return error.IoFailed;
        s.rename(final_dir, gone_dir) catch return error.IoFailed;
        s.flushDir(definitions) catch return error.IoFailed;
        removeDefinition(s, gone_dir);
        r.removeUnusedDisks(gpa);
    }

    fn mustBeThere(s: *const Sys, dir: [:0]const u8) error{ NotFound, IoFailed }!void {
        _ = s.stat(dir) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
        };
    }

    /// The names recipes are registered under, sorted, in memory the caller frees with
    /// `sys.freeNames`.
    pub fn list(r: *const Registry, gpa: std.mem.Allocator) ListError![][]u8 {
        var defs_buf: sys.PathBuf = undefined;
        const definitions = try r.definitionsDir(&defs_buf);
        const names = r.s.listDir(gpa, definitions) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Nothing was registered yet.
            error.NotFound => return gpa.alloc([]u8, 0),
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
        };
        var kept: usize = 0;
        for (names) |entry| {
            if (validName(entry)) {
                names[kept] = entry;
                kept += 1;
            } else gpa.free(entry);
        }
        std.mem.sort([]u8, names[0..kept], {}, struct {
            fn before(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.before);
        if (kept == names.len) return names;
        return gpa.realloc(names, kept) catch |err| switch (err) {
            error.OutOfMemory => {
                for (names[0..kept]) |entry| gpa.free(entry);
                gpa.free(names);
                return error.OutOfMemory;
            },
        };
    }
};

// ---------------------------------------------------------------------------------------------
// The disks kept for recipes
// ---------------------------------------------------------------------------------------------

/// What names a kept disk: the architecture it runs on, and the hash of the recipe's lock.
pub const CacheKey = struct {
    arch: Arch,
    content_hash: [nix.hash_hex_len]u8,
};

/// What the folder `name` of the cache is kept for; null for a name `cachePath` does not make.
fn keyOf(name: []const u8) ?CacheKey {
    const dash = std.mem.indexOfScalar(u8, name, '-') orelse return null;
    const hash = name[dash + 1 ..];
    if (!catalog.validSha256(hash)) return null;
    var key: CacheKey = .{ .arch = Arch.parse(name[0..dash]) orelse return null, .content_hash = undefined };
    @memcpy(&key.content_hash, hash);
    return key;
}

/// `{data}/recipes/cache/<arch>-<hash>`, and `leaf` under it when it is not empty.
pub fn cachePath(buf: *sys.PathBuf, data_dir: []const u8, key: *const CacheKey, leaf: []const u8) error{NameTooLong}![:0]const u8 {
    if (leaf.len == 0) return sys.pathZ(buf, "{s}/recipes/cache/{s}-{s}", .{ data_dir, key.arch.name(), &key.content_hash });
    return sys.pathZ(buf, "{s}/recipes/cache/{s}-{s}/{s}", .{ data_dir, key.arch.name(), &key.content_hash, leaf });
}

pub const meta_version: u32 = 1;
/// The longest name of a base system's disk.
pub const base_id_max = 128;
const meta_max: usize = 4096;

/// What a kept disk was built from.
pub const Meta = struct {
    key: CacheKey,
    pin: nix.Pin,
    base_id_buf: [base_id_max]u8 = undefined,
    base_id_len: u8 = 0,
    /// The size of the disk file, in bytes.
    disk_bytes: u64,

    pub fn baseId(m: *const Meta) []const u8 {
        return m.base_id_buf[0..m.base_id_len];
    }

    pub fn init(key: CacheKey, pin: nix.Pin, base_id: []const u8, disk_bytes: u64) error{NameTooLong}!Meta {
        if (base_id.len > base_id_max) return error.NameTooLong;
        var m: Meta = .{ .key = key, .pin = pin, .disk_bytes = disk_bytes, .base_id_len = @intCast(base_id.len) };
        @memcpy(m.base_id_buf[0..base_id.len], base_id);
        return m;
    }
};

pub const MetaError = error{ NotFound, Corrupt, IoFailed, OutOfMemory };

/// Writes `meta` as the entry's `meta.json`, whole and durable.
pub fn writeMeta(s: *const Sys, entry_dir: [:0]const u8, meta: *const Meta) error{IoFailed}!void {
    var buf: [meta_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var jw: std.json.Stringify = .{ .writer = &w, .options = .{ .whitespace = .indent_2 } };
    const written = blk: {
        jw.beginObject() catch break :blk false;
        jw.objectField("meta_version") catch break :blk false;
        jw.write(meta_version) catch break :blk false;
        jw.objectField("content_hash") catch break :blk false;
        jw.write(@as([]const u8, &meta.key.content_hash)) catch break :blk false;
        jw.objectField("arch") catch break :blk false;
        jw.write(meta.key.arch.name()) catch break :blk false;
        jw.objectField("base_id") catch break :blk false;
        jw.write(meta.baseId()) catch break :blk false;
        jw.objectField("nixpkgs_rev") catch break :blk false;
        jw.write(@as([]const u8, &meta.pin.nixpkgs_rev)) catch break :blk false;
        jw.objectField("nix_version") catch break :blk false;
        jw.write(meta.pin.nixVersion()) catch break :blk false;
        jw.objectField("disk_bytes") catch break :blk false;
        jw.write(meta.disk_bytes) catch break :blk false;
        jw.endObject() catch break :blk false;
        w.writeAll("\n") catch break :blk false;
        break :blk true;
    };
    if (!written) return error.IoFailed;
    s.writeFileAtomic(entry_dir, meta_file, w.buffered()) catch return error.IoFailed;
}

/// Reads the entry's `meta.json`. One that is not what `writeMeta` writes is `Corrupt`.
pub fn readMeta(s: *const Sys, gpa: std.mem.Allocator, entry_dir: [:0]const u8) MetaError!Meta {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/{s}", .{ entry_dir, meta_file }) catch return error.IoFailed;
    const text = s.readFileAlloc(gpa, path, meta_max) catch |err| switch (err) {
        error.NotFound => return error.NotFound,
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return error.Corrupt,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => return error.IoFailed,
    };
    defer gpa.free(text);
    const Stored = struct {
        meta_version: u32,
        content_hash: []const u8,
        arch: []const u8,
        base_id: []const u8,
        nixpkgs_rev: []const u8,
        nix_version: []const u8,
        disk_bytes: u64,
    };
    const parsed = std.json.parseFromSlice(Stored, gpa, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Corrupt,
    };
    defer parsed.deinit();
    const v = parsed.value;
    if (v.meta_version != meta_version) return error.Corrupt;
    if (!catalog.validSha256(v.content_hash)) return error.Corrupt;
    const arch = Arch.parse(v.arch) orelse return error.Corrupt;
    const pin = nix.Pin.init(v.nixpkgs_rev, v.nix_version) orelse return error.Corrupt;
    var key: CacheKey = .{ .arch = arch, .content_hash = undefined };
    @memcpy(&key.content_hash, v.content_hash);
    return Meta.init(key, pin, v.base_id, v.disk_bytes) catch return error.Corrupt;
}

/// Whether `path` is a regular file that holds something.
pub fn nonEmptyFile(s: *const Sys, path: [:0]const u8) bool {
    const info = s.stat(path) catch return false;
    return switch (info.kind) {
        .file => info.size > 0,
        .directory, .socket, .symlink, .other => false,
    };
}

pub const PublishedError = error{ IoFailed, OutOfMemory };

/// Whether the entry of `key` is published for the base system `base_id`: its disk is there,
/// of the size its `meta.json` says and `disk_min` bytes at least, and its `meta.json` names this
/// recipe, this architecture and this base. A disk's file system is as large as the disk was when
/// it was built: an older Ravine built every disk at the size of the base system's, and one of
/// those smaller than its recipe asks for is not kept for it.
pub fn published(s: *const Sys, gpa: std.mem.Allocator, data_dir: []const u8, key: *const CacheKey, base_id: []const u8, disk_min: u64) PublishedError!bool {
    var dir_buf: sys.PathBuf = undefined;
    const dir = cachePath(&dir_buf, data_dir, key, "") catch return error.IoFailed;
    var disk_buf: sys.PathBuf = undefined;
    const disk = cachePath(&disk_buf, data_dir, key, disk_file) catch return error.IoFailed;
    const info = s.stat(disk) catch |err| switch (err) {
        error.NotFound => return false,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
    };
    switch (info.kind) {
        .file => {},
        .directory, .socket, .symlink, .other => return false,
    }
    const meta = readMeta(s, gpa, dir) catch |err| switch (err) {
        error.NotFound, error.Corrupt => return false,
        error.IoFailed => return error.IoFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (info.size == 0 or info.size != meta.disk_bytes or info.size < disk_min) return false;
    if (meta.key.arch != key.arch) return false;
    if (!std.mem.eql(u8, &meta.key.content_hash, &key.content_hash)) return false;
    return sameBase(meta.baseId(), base_id);
}

/// Whether `kept`, which a `meta.json` holds, names the base system `asked`: its inode, its size
/// and its time. One of four parts, as an older Ravine wrote it, has the number of its volume
/// before those, which is another one once the volume was mounted again.
fn sameBase(kept: []const u8, asked: []const u8) bool {
    if (std.mem.eql(u8, kept, asked)) return true;
    if (std.mem.countScalar(u8, kept, ':') != 3 or std.mem.countScalar(u8, asked, ':') != 2) return false;
    return std.mem.eql(u8, kept[std.mem.indexOfScalar(u8, kept, ':').? + 1 ..], asked);
}
