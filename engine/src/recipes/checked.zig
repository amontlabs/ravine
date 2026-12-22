//! The nixpkgs commits this Ravine knows to be on the branch recipes are built from
//! (`nix-under-recipes-v2`), under the engine's data directory:
//!
//! ```
//! {data}/recipes/on-nixpkgs-unstable/<commit>     GitHub said this commit is on the branch
//! ```
//!
//! GitHub serves a commit that is only in a fork of nixpkgs under the name of nixpkgs itself, so
//! a lock proves nothing by naming one. A commit is noted here once a resolve of this Ravine
//! found it on the branch, or once GitHub was asked about it; one that is not is asked about
//! before a lock that names it is used. The branch only moves forward, so none is asked about
//! twice.

const std = @import("std");
const io = @import("io");
const nix = @import("nix.zig");

const sys = io.sys;
const Sys = sys.Sys;

pub const Rev = [nix.rev_len]u8;

const dir_name = "on-" ++ nix.nixpkgs_branch;

/// Some commits of one lock.
pub const Revs = struct {
    buf: [nix.nixpkgs_max]Rev = undefined,
    len: usize = 0,

    pub fn slice(r: *const Revs) []const Rev {
        return r.buf[0..r.len];
    }

    fn add(r: *Revs, rev: *const Rev) void {
        r.buf[r.len] = rev.*;
        r.len += 1;
    }
};

/// The commits of `resolved`, which holds `nix.nixpkgs_max` at most, that are not noted. One whose
/// note cannot be looked at counts as such: it is asked about again.
pub fn unknown(s: *const Sys, data_dir: []const u8, resolved: *const nix.Resolved) Revs {
    var out: Revs = .{};
    for (resolved.nixpkgs) |*commit| {
        var buf: sys.PathBuf = undefined;
        const noted = if (sys.pathZ(&buf, "{s}/recipes/{s}/{s}", .{ data_dir, dir_name, &commit.rev })) |path|
            (if (s.stat(path)) |_| true else |_| false)
        else |_|
            false;
        if (!noted) out.add(&commit.rev);
    }
    return out;
}

/// The commits of `resolved` that `previous`, the lock its resolve went on from, does not hold:
/// the resolve found each of them on the branch itself.
pub fn found(resolved: *const nix.Resolved, previous: ?*const nix.Resolved) Revs {
    var out: Revs = .{};
    for (resolved.nixpkgs) |*commit| {
        const kept = if (previous) |prev| for (prev.nixpkgs) |*had| {
            if (std.mem.eql(u8, &had.rev, &commit.rev)) break true;
        } else false else false;
        if (!kept) out.add(&commit.rev);
    }
    return out;
}

/// Notes that each of `revs` is on the branch. The data directory is there.
pub fn note(s: *const Sys, data_dir: []const u8, revs: []const Rev) error{IoFailed}!void {
    if (revs.len == 0) return;
    var recipes_buf: sys.PathBuf = undefined;
    const recipes = sys.pathZ(&recipes_buf, "{s}/recipes", .{data_dir}) catch return error.IoFailed;
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}/{s}", .{ recipes, dir_name }) catch return error.IoFailed;
    s.mkdirPrivate(recipes) catch return error.IoFailed;
    s.mkdirPrivate(dir) catch return error.IoFailed;
    for (revs) |*rev| s.writeFileAtomic(dir, rev, "") catch return error.IoFailed;
}
