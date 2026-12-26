//! How a computer the engine sets up gets a recipe's disk (`made-from-a-recipe`).
//!
//! The engine gives a computer its number when it takes the setup, so no disk can be put in
//! the computer's folder before. What is known before is the computer's name, and an engine
//! holds no two computers of one name. So the `ravine` that makes a computer from a recipe
//! lays a claim under that name, then asks for the setup as for any computer:
//!
//! ```
//! {data}/recipes/claims/<name>.lock      makers of one name take turns: held by the one at work
//! {data}/recipes/claims/<name>/          the stamp: disk.raw, machine.json and fork.token (`builder.stamp`)
//! {data}/recipes/claims/<name>/held      made last and locked by the maker: the stamp is live
//! {data}/recipes/claims/<name>/asked     the computer whose setup the engine took for it
//! {data}/recipes/claims/.taken-<hex16>/  a stamp on its way into computer <hex16>'s folder
//! ```
//!
//! **A claim is live while its maker waits.** `held` appears once the stamp is whole, already
//! locked, and the lock is the maker's for as long as it runs: the system lets go of it when
//! the process ends, however it ends. Nobody else ever holds that lock for longer than it
//! takes to find it free. So a `held` that is locked says three things at once: a `ravine`
//! is waiting for this setup, the stamp beside it is whole, and it is that `ravine`'s own. A
//! stamp whose maker is gone is never put in a computer: the next maker removes it.
//!
//! **A setup the engine took keeps its stamp.** The engine may carry a setup out after the
//! maker stopped waiting: it was stopped, or lost the engine, which issues the setup again once
//! it is back. So once the engine took the setup, the maker writes the computer's number in
//! `asked`, and leaves the stamp when it goes without knowing how the setup ended. The setup of
//! that very computer takes the stamp, maker or no maker. The computer is then never set up
//! from the base system in the recipe's place.
//!
//! **A setup takes a claim in one step.** `take` renames the stamp's folder to the computer's
//! number. From that step on the setup is one from a recipe whatever stops the machine: run
//! again, it finds the folder under its number and finishes, the CPUs and the memory first, then
//! the token, then the disk, as `builder.stamp` orders them. Before that step the maker still has its stamp, and removes it
//! when the setup is refused.
//!
//! **The maker checks what its computer was given.** A computer of the name can be set up by
//! another client at the same moment, and take the stamp. The maker holds the token it
//! stamped, and reads the token of the computer its own setup made (`Claim.placedIn`): they
//! are the same only when that computer has this stamp.
//!
//! A computer's name holds lower-case letters, digits and `-` (`store.validName`), so it is a
//! folder's name, and none starts with the `.` a taken stamp's does.

const std = @import("std");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const builder = @import("builder.zig");
const store = @import("store.zig");
const machine = @import("machine.zig");

const sys = io.sys;
const Sys = sys.Sys;

/// Where claims are kept, under the data directory.
pub const claims_dir = "recipes/claims";
/// The file whose lock says a stamp is live.
pub const held_file = "held";
/// The file that names the computer a stamp was asked for: its number, as 16 hex digits.
pub const asked_file = "asked";
const held_new_prefix = "held-";
const lock_suffix = ".lock";
const taken_prefix = ".taken-";

pub const Error = builder.Error;

fn claimsPath(buf: *sys.PathBuf, data_dir: []const u8) error{NameTooLong}![:0]const u8 {
    return sys.pathZ(buf, "{s}/" ++ claims_dir, .{data_dir});
}

fn stampPath(buf: *sys.PathBuf, data_dir: []const u8, name: []const u8) error{NameTooLong}![:0]const u8 {
    return sys.pathZ(buf, "{s}/" ++ claims_dir ++ "/{s}", .{ data_dir, name });
}

fn lockPath(buf: *sys.PathBuf, data_dir: []const u8, name: []const u8) error{NameTooLong}![:0]const u8 {
    return sys.pathZ(buf, "{s}/" ++ claims_dir ++ "/{s}" ++ lock_suffix, .{ data_dir, name });
}

fn takenPath(buf: *sys.PathBuf, data_dir: []const u8, computer: u64) error{NameTooLong}![:0]const u8 {
    var hex: [16]u8 = undefined;
    helper_daemon.lease.hex16(&hex, computer);
    return sys.pathZ(buf, "{s}/" ++ claims_dir ++ "/" ++ taken_prefix ++ "{s}", .{ data_dir, &hex });
}

const Kind = enum { absent, file, directory, other };

fn kindOf(s: *const Sys, path: [:0]const u8) error{IoFailed}!Kind {
    const info = s.stat(path) catch |err| switch (err) {
        error.NotFound => return .absent,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
    };
    return switch (info.kind) {
        .file => .file,
        .directory => .directory,
        .socket, .symlink, .other => .other,
    };
}

fn kindIn(s: *const Sys, dir: [:0]const u8, leaf: []const u8) error{IoFailed}!Kind {
    var buf: sys.PathBuf = undefined;
    return kindOf(s, sys.pathZ(&buf, "{s}/{s}", .{ dir, leaf }) catch return error.IoFailed);
}

/// Removes a stamp's folder with what it holds. `held` goes first, so the stamp is no longer
/// live before it is no longer whole, then the disk, then the rest: the token, and a file a
/// write left before its rename.
fn removeStamp(s: *const Sys, gpa: std.mem.Allocator, dir: [:0]const u8) error{ IoFailed, OutOfMemory }!void {
    const names = s.listDir(gpa, dir) catch |err| switch (err) {
        error.NotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
    };
    defer sys.freeNames(gpa, names);
    var buf: sys.PathBuf = undefined;
    for ([_][]const u8{ held_file, store.disk_file }) |first| {
        s.unlink(sys.pathZ(&buf, "{s}/{s}", .{ dir, first }) catch return error.IoFailed) catch return error.IoFailed;
    }
    for (names) |name| {
        s.unlink(sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch return error.IoFailed) catch return error.IoFailed;
    }
    s.rmdir(dir) catch return error.IoFailed;
}

// ---------------------------------------------------------------------------------------------
// The maker's side
// ---------------------------------------------------------------------------------------------

/// A stamp laid for the computer of one name, live until `release`.
pub const Claim = struct {
    s: *const Sys,
    /// The turn among makers of this name.
    turn: store.FileLock,
    /// `held`, locked.
    held: sys.Fd,
    stamp_buf: sys.PathBuf = undefined,
    stamp_len: usize = 0,
    /// What the computer is given: its token and the size of its disk.
    stamped: builder.Stamped,

    /// How long a maker waits for its turn, unless it says otherwise: another maker of the
    /// name holds it for the whole of its setup.
    pub const turn_wait_ms: u32 = 2000;

    /// Lays the claim of the computer `name`, which the engine holds no computer of: a copy of
    /// the kept disk of `key`, with what else is `asked` and a token of its own (`builder.stamp`). A stamp already under the name goes: with no computer of the name, no setup
    /// waits for it. `Busy` when another `ravine` is still making a computer of that name after
    /// `wait_ms`.
    pub fn make(gpa: std.mem.Allocator, cfg: *const builder.Config, key: *const store.CacheKey, name: []const u8, asked_for: builder.Asked, wait_ms: u32) Error!Claim {
        const s = cfg.s;
        if (!store.validName(name)) return error.IoFailed;
        var recipes_buf: sys.PathBuf = undefined;
        const recipes = sys.pathZ(&recipes_buf, "{s}/recipes", .{cfg.data_dir}) catch return error.IoFailed;
        var claims_buf: sys.PathBuf = undefined;
        const claims = claimsPath(&claims_buf, cfg.data_dir) catch return error.IoFailed;
        s.mkdirPrivate(recipes) catch return error.IoFailed;
        s.mkdirPrivate(claims) catch return error.IoFailed;

        var lock_buf: sys.PathBuf = undefined;
        const lock = lockPath(&lock_buf, cfg.data_dir, name) catch return error.IoFailed;
        var turn = store.FileLock.acquire(s, lock, wait_ms, 10, cfg.stopping) catch |err| switch (err) {
            error.Busy => return error.Busy,
            error.Cancelled => return error.Cancelled,
            error.IoFailed => return error.IoFailed,
        };
        errdefer turn.release();

        var claim: Claim = .{ .s = s, .turn = turn, .held = undefined, .stamped = undefined };
        const dir = stampPath(&claim.stamp_buf, cfg.data_dir, name) catch return error.IoFailed;
        claim.stamp_len = dir.len;
        // A stamp under this name is one whose maker is gone: this maker has the name's turn.
        try removeStamp(s, gpa, dir);
        sweep(s, gpa, cfg.data_dir, name);

        s.mkdirExclusive(dir) catch return error.IoFailed;
        errdefer removeStamp(s, gpa, dir) catch |err| switch (err) {
            // What is left is removed by the next maker of this name, at its turn.
            error.IoFailed, error.OutOfMemory => {},
        };
        const dir_fd = s.openDir(dir) catch return error.IoFailed;
        defer s.close(dir_fd);
        claim.stamped = try builder.stampAt(gpa, cfg, key, dir_fd, asked_for);

        // `held` is locked before it has its name: nobody finds it there and free.
        var new_buf: [64]u8 = undefined;
        const new_name = s.uniqueName(&new_buf, held_new_prefix) catch return error.IoFailed;
        var new_path_buf: sys.PathBuf = undefined;
        const new_path = sys.pathZ(&new_path_buf, "{s}/{s}", .{ dir, new_name }) catch return error.IoFailed;
        var held_path_buf: sys.PathBuf = undefined;
        const held_path = sys.pathZ(&held_path_buf, "{s}/{s}", .{ dir, held_file }) catch return error.IoFailed;
        const held = s.open(new_path, .create_exclusive) catch return error.IoFailed;
        errdefer s.close(held);
        s.lockExclusive(held) catch return error.IoFailed;
        s.rename(new_path, held_path) catch return error.IoFailed;
        s.flushDir(dir) catch return error.IoFailed;
        s.flushDir(claims) catch return error.IoFailed;
        claim.held = held;
        return claim;
    }

    fn stampDir(c: *const Claim) [:0]const u8 {
        return c.stamp_buf[0..c.stamp_len :0];
    }

    /// Whether the computer whose folder is `computer_dir` has this stamp: its token is the
    /// one this claim stamped. False for a computer set up from the base system, and for one
    /// that took another maker's stamp.
    pub fn placedIn(c: *const Claim, computer_dir: []const u8) bool {
        var path_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&path_buf, "{s}/{s}", .{ computer_dir, builder.fork_token_file }) catch return false;
        const fd = c.s.open(path, .read) catch return false;
        defer c.s.close(fd);
        var buf: [builder.token_len + 1]u8 = undefined;
        const n = c.s.readFull(fd, &buf) catch return false;
        return std.mem.eql(u8, buf[0..n], &c.stamped.token);
    }

    /// `placedIn` for the computer `computer` of the data directory `data_dir`.
    pub fn placed(c: *const Claim, data_dir: []const u8, computer: u64) bool {
        var name: [18]u8 = undefined;
        var buf: sys.PathBuf = undefined;
        const dir = sys.pathZ(&buf, "{s}/computers/{s}", .{ data_dir, helper_daemon.lease.folderName(&name, computer) }) catch return false;
        return c.placedIn(dir);
    }

    /// Says the engine took the setup of computer `computer` for this claim: from here on the
    /// stamp is that computer's, whether or not this maker lives to see it placed. A stamp the
    /// setup already took needs no saying.
    pub fn asked(c: *const Claim, computer: u64) error{IoFailed}!void {
        if (try kindOf(c.s, c.stampDir()) == .absent) return;
        var hex: [16]u8 = undefined;
        helper_daemon.lease.hex16(&hex, computer);
        c.s.writeFileAtomic(c.stampDir(), asked_file, &hex) catch {
            // Taken between the look and the write: the setup has it.
            if (try kindOf(c.s, c.stampDir()) == .absent) return;
            return error.IoFailed;
        };
    }

    /// Lets go of the claim and leaves its stamp, for a setup the engine took whose end this
    /// maker did not see: the setup of the computer `asked` names takes it.
    pub fn leave(c: *Claim) void {
        c.s.close(c.held);
        c.turn.release();
        c.* = undefined;
    }

    /// Lets the claim go: a stamp no setup took is removed, and the name is free for another
    /// maker.
    pub fn release(c: *Claim, gpa: std.mem.Allocator) void {
        removeStamp(c.s, gpa, c.stampDir()) catch |err| switch (err) {
            // What is left is removed by the next maker of this name, at its turn.
            error.IoFailed, error.OutOfMemory => {},
        };
        c.s.close(c.held);
        c.turn.release();
        c.* = undefined;
    }
};

/// Removes every stamp whose maker is gone before the engine took its setup, but the one of
/// `own`, whose turn the caller has. A stamp left for a setup the engine took stays: only a
/// maker of its own name, which knows no computer of that name is being set up, removes it. A
/// stamp that cannot be looked at or removed stays for the next maker.
fn sweep(s: *const Sys, gpa: std.mem.Allocator, data_dir: []const u8, own: []const u8) void {
    var claims_buf: sys.PathBuf = undefined;
    const claims = claimsPath(&claims_buf, data_dir) catch return;
    const names = s.listDir(gpa, claims) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |entry| {
        if (!std.mem.endsWith(u8, entry, lock_suffix)) continue;
        const name = entry[0 .. entry.len - lock_suffix.len];
        if (!store.validName(name) or std.mem.eql(u8, name, own)) continue;
        var lock_buf: sys.PathBuf = undefined;
        const lock = lockPath(&lock_buf, data_dir, name) catch continue;
        // The turn of a name whose maker lives is not free: its stamp stays.
        var turn = store.FileLock.acquire(s, lock, 0, 1, null) catch continue;
        defer turn.release();
        var dir_buf: sys.PathBuf = undefined;
        const dir = stampPath(&dir_buf, data_dir, name) catch continue;
        const left = kindIn(s, dir, asked_file) catch continue;
        if (left != .absent) continue;
        removeStamp(s, gpa, dir) catch |err| switch (err) {
            error.IoFailed, error.OutOfMemory => {},
        };
    }
}

// ---------------------------------------------------------------------------------------------
// The setup's side
// ---------------------------------------------------------------------------------------------

/// What a setup found for its computer.
pub const Found = enum {
    /// No live claim of the computer's name: it is set up from the base system.
    none,
    /// The claim's token and disk are in the computer's folder.
    placed,
};

/// Whether the stamp of `name` is live: its `held` is there, and locked by its maker.
fn live(s: *const Sys, data_dir: []const u8, name: []const u8) error{IoFailed}!bool {
    var buf: sys.PathBuf = undefined;
    const held = sys.pathZ(&buf, "{s}/" ++ claims_dir ++ "/{s}/" ++ held_file, .{ data_dir, name }) catch return error.IoFailed;
    // Opened as it is, never made: a name nobody claimed leaves nothing behind.
    const fd = s.open(held, .write_existing) catch |err| switch (err) {
        error.NotFound => return false,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
    };
    // Found free, the lock is let go at once: closing the descriptor does it.
    defer s.close(fd);
    if (s.lockExclusive(fd)) |_| {
        return false;
    } else |err| switch (err) {
        error.AlreadyLocked => return true,
        error.LockFailed => return error.IoFailed,
    }
}

/// Whether the stamp of `name` was asked for computer `computer`: the engine took that
/// computer's setup for it.
fn askedFor(s: *const Sys, data_dir: []const u8, name: []const u8, computer: u64) error{IoFailed}!bool {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/" ++ claims_dir ++ "/{s}/" ++ asked_file, .{ data_dir, name }) catch return error.IoFailed;
    const fd = s.open(path, .read) catch |err| switch (err) {
        error.NotFound => return false,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.IoFailed,
    };
    defer s.close(fd);
    var text: [17]u8 = undefined;
    const n = s.readFull(fd, &text) catch return error.IoFailed;
    var hex: [16]u8 = undefined;
    helper_daemon.lease.hex16(&hex, computer);
    return std.mem.eql(u8, text[0..n], &hex);
}

/// Whether the folder of a taken stamp can still give `computer_dir` a whole stamp: it holds
/// the disk, and the token is in it or already in the computer's folder.
fn whole(s: *const Sys, taken: [:0]const u8, computer_dir: [:0]const u8) error{IoFailed}!bool {
    if (try kindIn(s, taken, store.disk_file) != .file) return false;
    if (try kindIn(s, taken, builder.fork_token_file) == .file) return true;
    return try kindIn(s, computer_dir, builder.fork_token_file) == .file;
}

/// For the setup of computer `computer`, named `name`, whose folder `computer_dir` is there
/// and holds no disk: puts the stamp of a claim of that name in the folder, the disk last, when the claim is live or was asked for this computer; or finishes doing so for a
/// setup that took one before the machine stopped.
pub fn take(s: *const Sys, gpa: std.mem.Allocator, data_dir: []const u8, name: []const u8, computer: u64, computer_dir: [:0]const u8) error{ IoFailed, OutOfMemory }!Found {
    var taken_buf: sys.PathBuf = undefined;
    const taken = takenPath(&taken_buf, data_dir, computer) catch return error.IoFailed;

    // What is under this number and is no whole stamp is not this setup's.
    if (try kindOf(s, taken) != .absent and !try whole(s, taken, computer_dir)) try removeStamp(s, gpa, taken);
    if (try kindOf(s, taken) == .absent) {
        if (!store.validName(name)) return .none;
        if (!try live(s, data_dir, name) and !try askedFor(s, data_dir, name, computer)) return .none;
        var stamp_buf: sys.PathBuf = undefined;
        const stamp = stampPath(&stamp_buf, data_dir, name) catch return error.IoFailed;
        s.rename(stamp, taken) catch {
            // The maker let its claim go meanwhile: there is none.
            if (try kindOf(s, stamp) == .absent) return .none;
            return error.IoFailed;
        };
        var claims_buf: sys.PathBuf = undefined;
        const claims = claimsPath(&claims_buf, data_dir) catch return error.IoFailed;
        s.flushDir(claims) catch return error.IoFailed;
        // A maker that was letting go while its folder was taken left less than a stamp.
        if (!try whole(s, taken, computer_dir)) {
            try removeStamp(s, gpa, taken);
            return .none;
        }
    }

    var from_buf: sys.PathBuf = undefined;
    var to_buf: sys.PathBuf = undefined;
    // Before the token, whose flush makes it durable too. A `ravine` that keeps no CPUs and memory
    // lays none.
    if (try kindIn(s, taken, machine.file_name) == .file) {
        const from = sys.pathZ(&from_buf, "{s}/{s}", .{ taken, machine.file_name }) catch return error.IoFailed;
        const to = sys.pathZ(&to_buf, "{s}/{s}", .{ computer_dir, machine.file_name }) catch return error.IoFailed;
        s.rename(from, to) catch return error.IoFailed;
    }
    if (try kindIn(s, taken, builder.fork_token_file) == .file) {
        const from = sys.pathZ(&from_buf, "{s}/{s}", .{ taken, builder.fork_token_file }) catch return error.IoFailed;
        const to = sys.pathZ(&to_buf, "{s}/{s}", .{ computer_dir, builder.fork_token_file }) catch return error.IoFailed;
        s.rename(from, to) catch return error.IoFailed;
        // The token is durable before the disk appears.
        s.flushDir(computer_dir) catch return error.IoFailed;
    }
    const from = sys.pathZ(&from_buf, "{s}/{s}", .{ taken, store.disk_file }) catch return error.IoFailed;
    const to = sys.pathZ(&to_buf, "{s}/{s}", .{ computer_dir, store.disk_file }) catch return error.IoFailed;
    s.rename(from, to) catch return error.IoFailed;
    s.flushDir(computer_dir) catch return error.IoFailed;
    try removeStamp(s, gpa, taken);
    return .placed;
}

/// Removes what the setup of `computer` left under its number once its disk is in its folder:
/// the folder a taken stamp came in. Nothing is there for a computer set up from the base
/// system.
pub fn settle(s: *const Sys, gpa: std.mem.Allocator, data_dir: []const u8, computer: u64) void {
    var taken_buf: sys.PathBuf = undefined;
    const taken = takenPath(&taken_buf, data_dir, computer) catch return;
    removeStamp(s, gpa, taken) catch |err| switch (err) {
        // Left for the setup of a computer of this number, which removes it first.
        error.IoFailed, error.OutOfMemory => {},
    };
}
