//! The nixpkgs commits this Ravine knows to be on the branch recipes are built from
//! (`nix-under-recipes-v2`), under the engine's data directory:
//!
//! ```
//! {data}/recipes/on-nixpkgs-unstable/<commit>-<checksum>
//! ```
//!
//! GitHub serves a commit that is only in a fork of nixpkgs under the name of nixpkgs itself, so
//! a lock proves nothing by naming one. A commit is noted here once a resolve of this Ravine
//! found it on the branch, or once GitHub was asked about it; one that is not is asked about
//! before a lock that names it is used. The branch only moves forward, so none is asked about
//! twice.
//!
//! It is noted with the checksum the lock gives for it, so that another checksum for the same
//! commit is another question. The checksum itself is not computed here: that takes a Nix and a
//! download of the whole commit, a minute or more for each, and the build does it anyway, with a
//! Nix that holds the commit to it (`nix.holdsCommits`).

const std = @import("std");
const io = @import("io");
const nix = @import("nix.zig");

const sys = io.sys;
const Sys = sys.Sys;

const Commit = nix.NixpkgsCommit;

const dir_name = "on-" ++ nix.nixpkgs_branch;

/// Some commits of one lock.
pub const Commits = struct {
    buf: [nix.nixpkgs_max]Commit = undefined,
    len: usize = 0,

    pub fn slice(r: *const Commits) []const Commit {
        return r.buf[0..r.len];
    }

    fn add(r: *Commits, commit: *const Commit) void {
        r.buf[r.len] = commit.*;
        r.len += 1;
    }
};

const name_len = nix.rev_len + 1 + nix.hash_hex_len;

/// The name of the note of `commit`: its id, and a digest of its checksum as the lock writes it. The
/// checksum itself would not do: it tells upper case from lower, and a Mac's disk does not.
fn nameOf(buf: *[name_len]u8, commit: *const Commit) []const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&commit.nar_hash, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    @memcpy(buf[0..nix.rev_len], &commit.rev);
    buf[nix.rev_len] = '-';
    @memcpy(buf[nix.rev_len + 1 ..], &hex);
    return buf;
}

/// The commits of `resolved`, which holds `nix.nixpkgs_max` at most, that are not noted. One whose
/// note cannot be looked at counts as such: it is asked about again.
pub fn unknown(s: *const Sys, data_dir: []const u8, resolved: *const nix.Resolved) Commits {
    var out: Commits = .{};
    for (resolved.nixpkgs) |*commit| {
        var buf: sys.PathBuf = undefined;
        var name_buf: [name_len]u8 = undefined;
        const noted = if (sys.pathZ(&buf, "{s}/recipes/{s}/{s}", .{ data_dir, dir_name, nameOf(&name_buf, commit) })) |path|
            (if (s.stat(path)) |_| true else |_| false)
        else |_|
            false;
        if (!noted) out.add(commit);
    }
    return out;
}

/// The commits of `resolved` that `previous`, the lock its resolve went on from, does not hold:
/// the resolve found each of them on the branch itself.
pub fn found(resolved: *const nix.Resolved, previous: ?*const nix.Resolved) Commits {
    var out: Commits = .{};
    for (resolved.nixpkgs) |*commit| {
        const kept = if (previous) |prev| for (prev.nixpkgs) |*had| {
            if (std.mem.eql(u8, &had.rev, &commit.rev) and std.mem.eql(u8, &had.nar_hash, &commit.nar_hash)) break true;
        } else false else false;
        if (!kept) out.add(commit);
    }
    return out;
}

/// Notes that each of `commits` is on the branch. The data directory is there.
pub fn note(s: *const Sys, data_dir: []const u8, commits: []const Commit) error{IoFailed}!void {
    if (commits.len == 0) return;
    var recipes_buf: sys.PathBuf = undefined;
    const recipes = sys.pathZ(&recipes_buf, "{s}/recipes", .{data_dir}) catch return error.IoFailed;
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}/{s}", .{ recipes, dir_name }) catch return error.IoFailed;
    s.mkdirPrivate(recipes) catch return error.IoFailed;
    s.mkdirPrivate(dir) catch return error.IoFailed;
    for (commits) |*commit| {
        var name_buf: [name_len]u8 = undefined;
        s.writeFileAtomic(dir, nameOf(&name_buf, commit), "") catch return error.IoFailed;
    }
}
