//! What a fork, or the setup of a computer, leaves in the data directory when it is cut before it
//! ended and nobody takes it up again: a folder with a disk of gigabytes that no command names.
//!
//! `setAside` finds each as the engine starts, before anything is asked of the driver, and gives it
//! a name no computer has. `removeAsides` then removes what has such a name, on a thread of the
//! driver's. A folder that has its name still when the engine stops is removed at the next start.
//!
//! A computer's folder is one a person's work may be in. So one goes only when each of these holds:
//!
//! - the engine has no computer of that number, being made or made;
//! - `fork.token` is there, the mark of a disk nobody booted yet;
//! - there is nothing in it but what a fork or a setup puts there before the lease. A lease, the
//!   claim of a boot, a helper's lock, a log, a checkpoint and any file of a person are none of
//!   those: with one of them, or with a link where a file or a folder should be, it stays;
//! - all of it holds again once the folder has its other name, where no late request of a helper
//!   reaches it. One that changed meanwhile gets its name back.
//!
//! The other name is on the drive before anything in the folder goes: a folder half removed never
//! comes back under a computer's name.

const std = @import("std");
const io = @import("io");
const storage = @import("storage");
const helper_daemon = @import("helper_daemon");
const recipes = @import("recipes");

const sys = io.sys;
const lease = helper_daemon.lease;

/// What ends the name of a folder set aside: `c-<hex16>.fork`.
pub const suffix = ".fork";
const name_len = "c-".len + 16;

/// The computers the engine has, by number.
pub const Listed = struct {
    ctx: *const anyopaque,
    has: *const fn (ctx: *const anyopaque, computer: u64) bool,
};

/// Sets aside each folder of `{data}/computers` that an unfinished fork or setup left. Whether any
/// folder is aside now, of this start or of one before.
pub fn setAside(gpa: std.mem.Allocator, data_dir: []const u8, listed: Listed) bool {
    var computers_buf: sys.PathBuf = undefined;
    const computers = sys.pathZ(&computers_buf, "{s}/computers", .{data_dir}) catch return false;
    const names = sys.listDir(gpa, computers) catch return false;
    defer sys.freeNames(gpa, names);
    var found = false;
    for (names) |name| {
        if (asideOf(name) != null) found = true;
        const computer = computerOf(name) orelse continue;
        if (listed.has(listed.ctx, computer)) continue;
        if (setOneAside(gpa, computers, name)) found = true;
    }
    return found;
}

fn setOneAside(gpa: std.mem.Allocator, computers: [:0]const u8, name: []const u8) bool {
    var from_buf: sys.PathBuf = undefined;
    const from = sys.pathZ(&from_buf, "{s}/{s}", .{ computers, name }) catch return false;
    if (!isUnfinished(gpa, from, .token)) return false;
    var to_buf: sys.PathBuf = undefined;
    const to = sys.pathZ(&to_buf, "{s}/{s}{s}", .{ computers, name, suffix }) catch return false;
    // One aside already under this name is not written over: it goes first, and this one at the
    // next start.
    if (sys.stat(to)) |_| return false else |err| switch (err) {
        error.NotFound => {},
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    }
    sys.rename(from, to) catch return false;
    if (isUnfinished(gpa, to, .token)) return true;
    sys.rename(to, from) catch |err| switch (err) {
        // It keeps the other name, and what it holds keeps it from being removed.
        error.WriteFailed => {},
    };
    return false;
}

/// Removes each folder set aside but one whose computer the engine has and whose own folder is not
/// there, telling `say` of each. `stopping` ends it between two folders.
pub fn removeAsides(gpa: std.mem.Allocator, data_dir: []const u8, kept: []const u64, stopping: *const std.atomic.Value(bool), say: *const fn (line: []const u8) void) void {
    var computers_buf: sys.PathBuf = undefined;
    const computers = sys.pathZ(&computers_buf, "{s}/computers", .{data_dir}) catch return;
    // Their names are on the drive before anything in them goes. When they cannot be, all stay for
    // the next start.
    sys.flushDir(computers) catch return;
    const names = sys.listDir(gpa, computers) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        if (stopping.load(.acquire)) return;
        const computer = asideOf(name) orelse continue;
        var buf: sys.PathBuf = undefined;
        if (std.mem.indexOfScalar(u64, kept, computer) != null) {
            const own = sys.pathZ(&buf, "{s}/{s}", .{ computers, name[0..name_len] }) catch continue;
            _ = sys.stat(own) catch continue;
        }
        const dir = sys.pathZ(&buf, "{s}/{s}", .{ computers, name }) catch continue;
        // One half removed has lost its token, maybe.
        if (!isUnfinished(gpa, dir, .maybe_token)) continue;
        // Its files, and `ssh/`: nothing deeper is in one.
        sys.removeTree(gpa, dir, 1) catch continue;
        var line: [128]u8 = undefined;
        say(std.fmt.bufPrint(&line, "ravine-engine: removed computers/{s}, a fork or a new computer that was never finished and never ran\n", .{name[0..name_len]}) catch continue);
    }
    sys.flushDir(computers) catch |err| switch (err) {
        // What comes back after a power cut is removed at the next start.
        error.WriteFailed => {},
    };
}

/// The computer whose folder is named `name`, as the driver names one; null for any other name.
fn computerOf(name: []const u8) ?u64 {
    if (name.len != name_len or !std.mem.startsWith(u8, name, "c-")) return null;
    const computer = std.fmt.parseInt(u64, name[2..], 16) catch return null;
    var buf: [name_len]u8 = undefined;
    return if (std.mem.eql(u8, lease.folderName(&buf, computer), name)) computer else null;
}

/// The computer whose unfinished folder is named `name`; null for any other name.
fn asideOf(name: []const u8) ?u64 {
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    return computerOf(name[0 .. name.len - suffix.len]);
}

/// Whether `dir` is a folder that holds only what a fork or a setup puts in it before its computer
/// has a lease, its token among it unless `need` says that it may be gone. Links are looked at, never
/// through. What cannot be looked at makes it none.
fn isUnfinished(gpa: std.mem.Allocator, dir: [:0]const u8, need: enum { token, maybe_token }) bool {
    if (!isKind(dir, .directory)) return false;
    const names = sys.listDir(gpa, dir) catch return false;
    defer sys.freeNames(gpa, names);
    var has_token = false;
    for (names) |name| {
        var buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch return false;
        if (std.mem.eql(u8, name, "ssh")) {
            if (!holdsKeyAlone(gpa, path)) return false;
            continue;
        }
        const is_ours = for (files) |file| {
            if (std.mem.eql(u8, name, file)) break true;
        } else sys.isNewFileName(name);
        if (!is_ours or !isKind(path, .file)) return false;
        if (std.mem.eql(u8, name, recipes.builder.fork_token_file)) has_token = true;
    }
    return has_token or switch (need) {
        .token => false,
        .maybe_token => true,
    };
}

/// The files of an unfinished folder, beside those `sys.writeFileAtomic` left before their rename.
const files = [_][]const u8{
    storage.chain.disk_name,
    disk_tmp_name,
    recipes.builder.fork_token_file,
    recipes.machine.file_name,
    storage.chain.journal_place,
};

/// The copy of the base disk that a setup makes, until it is whole.
pub const disk_tmp_name = "disk.raw.tmp";
/// The key `ssh` signs in to a computer with, in its `ssh/`.
pub const ssh_identity = "id_ed25519";

/// Whether `dir` is a folder with nothing in it but the key a computer is signed in to with. A host key
/// pinned there is one a computer answered with, or one of a computer from before each made its own.
fn holdsKeyAlone(gpa: std.mem.Allocator, dir: [:0]const u8) bool {
    if (!isKind(dir, .directory)) return false;
    const names = sys.listDir(gpa, dir) catch return false;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        if (!std.mem.eql(u8, name, ssh_identity) and !sys.isNewFileName(name)) return false;
        var buf: sys.PathBuf = undefined;
        if (!isKind(sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch return false, .file)) return false;
    }
    return true;
}

fn isKind(path: [:0]const u8, kind: sys.Info.Kind) bool {
    const info = sys.stat(path) catch return false;
    return info.kind == kind;
}
