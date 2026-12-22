//! Resolving a recipe to a v2 lock (`nix-under-recipes-v2`, `packages-from-outside-nixpkgs`,
//! `recipe-lock-moves-on-update`).
//!
//! Resolving needs Nix (attribute existence, version, `meta.unfree`, cache substitution and
//! stated `fetchurl` download URLs) and downloads from GitHub or direct https addresses, so it
//! runs where a build runs: inside a secret-free blank computer reaching only `nix.resolveHosts`.
//!
//! What the resolve computer writes (`/var/lib/ravine/recipe/resolved.json`) is untrusted: the
//! host reads it as ext4 from outside, validates every field, merges unchanged or pinned entries
//! from any previous lock, and verifies the resulting `nix.Resolved` against the recipe before
//! returning it for preflight approval.

const std = @import("std");
const io = @import("io");
const catalog = @import("catalog.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");
const builder = @import("builder.zig");

const sys = io.sys;
const Sys = sys.Sys;
const Writer = std.Io.Writer;
const Recipe = toml.Recipe;
const Arch = catalog.Arch;

/// Where the resolve computer writes its JSON output inside its ext4 root filesystem.
pub const guest_output_path = nix.guest_dir ++ "/resolved.json";
pub const output_max: usize = 256 * 1024;
const script_end = "RAVINE_RESOLVE_END";
/// The program that resolves the packages in the resolve computer: Python's standard library
/// alone, which the base system always has.
const resolver = @embedFile("resolve.py");
const resolver_end = "RAVINE_PY_END";
/// Where GitHub is asked whether a commit is on a branch.
const github_api = "api.github.com";

pub const Mode = enum {
    /// `recipe add`: keep unchanged lines from `previous` if present; resolve new/changed lines.
    add,
    /// `recipe update`: move `latest` lines forward; keep exact nixpkgs pins on their prior
    /// locked commit when upstream moved past them (coalesce if newest still matches).
    update,
};

pub const Scope = union(enum) {
    all,
    one: []const u8,
};

pub const Error = error{
    PackageNotFound,
    PinUnsatisfied,
    AmbiguousAsset,
    UnstatedDownloads,
    DownloadFailed,
    BranchUnverified,
    ResolveFailed,
    ResolveTimedOut,
    BaseMissing,
    Cancelled,
    TooManyCommits,
    TooManyBuildHosts,
    IoFailed,
    OutOfMemory,
};

/// Human-readable details of a resolve refusal or failure. Much of it is what the resolve
/// computer said, which is untrusted and kept as it came: whoever prints it escapes it.
pub const Report = struct {
    package_buf: [catalog.package_name_max]u8 = undefined,
    package_len: u8 = 0,
    detail_buf: [1024]u8 = undefined,
    detail_len: usize = 0,
    log_tail_buf: [builder.log_tail_max]u8 = undefined,
    log_tail_len: usize = 0,

    pub fn package(r: *const Report) []const u8 {
        return r.package_buf[0..r.package_len];
    }

    pub fn detail(r: *const Report) []const u8 {
        return r.detail_buf[0..r.detail_len];
    }

    pub fn logTail(r: *const Report) []const u8 {
        return r.log_tail_buf[0..r.log_tail_len];
    }

    fn setLogTail(r: *Report, tail: []const u8) void {
        @memcpy(r.log_tail_buf[0..tail.len], tail);
        r.log_tail_len = tail.len;
    }

    pub fn setPackage(r: *Report, name: []const u8) void {
        const n = @min(name.len, r.package_buf.len);
        @memcpy(r.package_buf[0..n], name[0..n]);
        r.package_len = @intCast(n);
    }

    /// Says that `name` is refused for `why`, and gives `err` back.
    fn refuse(r: *Report, name: []const u8, why: []const u8, err: Error) Error {
        r.setPackage(name);
        r.setDetail(why);
        return err;
    }

    /// `refuse` with a reason that names what was found.
    fn refuseFmt(r: *Report, name: []const u8, comptime fmt: []const u8, args: anytype, err: Error) Error {
        r.setPackage(name);
        r.setDetailFmt(fmt, args);
        return err;
    }

    pub fn setDetail(r: *Report, msg: []const u8) void {
        const n = @min(msg.len, r.detail_buf.len);
        @memcpy(r.detail_buf[0..n], msg[0..n]);
        r.detail_len = n;
    }

    pub fn setDetailFmt(r: *Report, comptime fmt: []const u8, args: anytype) void {
        var w: Writer = .fixed(&r.detail_buf);
        w.print(fmt, args) catch |err| switch (err) {
            // What fits is what is said.
            error.WriteFailed => {},
        };
        r.detail_len = w.end;
    }
};

/// Seam for resolving a recipe: `VmResolver` in production, or a stand-in in tests.
pub const Resolver = struct {
    ctx: *anyopaque,
    resolve_fn: *const fn (*anyopaque, std.mem.Allocator, *const Recipe, ?*const nix.Resolved, Mode, Scope, *Report) Error!nix.OwnedResolved,

    pub fn resolve(
        self: Resolver,
        gpa: std.mem.Allocator,
        recipe: *const Recipe,
        previous: ?*const nix.Resolved,
        mode: Mode,
        scope: Scope,
        report: *Report,
    ) Error!nix.OwnedResolved {
        return self.resolve_fn(self.ctx, gpa, recipe, previous, mode, scope, report);
    }
};

// ---------------------------------------------------------------------------------------------
// Reading `/var/lib/ravine/recipe/resolved.json` from an ext4 disk image
// ---------------------------------------------------------------------------------------------

pub const Ext4ReadError = builder.Ext4Error;

/// Reads the regular file at `path` inside the whole-disk ext4 image `disk_path`, bounded by
/// `max_bytes`. Verifies clean ext4 superblock and parses `ext4.Geo` once.
pub fn readExt4RegularFile(gpa: std.mem.Allocator, disk_path: [:0]const u8, path: []const u8, max_bytes: usize) Ext4ReadError![]u8 {
    const fd = sys.open(disk_path, .read) catch return error.IoFailed;
    defer sys.close(fd);
    var disk = try builder.Ext4Disk.openClean(gpa, fd);
    defer disk.deinit(gpa);
    return disk.readRegularFile(gpa, path, max_bytes);
}

// ---------------------------------------------------------------------------------------------
// Parsing untrusted `resolved.json` and merging with a previous lock
// ---------------------------------------------------------------------------------------------

/// Raw untrusted result emitted by the resolve computer (`resolved.json`).
const GuestOutput = struct {
    nixpkgs_head: CommitRaw,
    explicit_commits: []const ExplicitCommitRaw = &.{},
    packages: []const PkgRaw = &.{},
};

const CommitRaw = struct {
    rev: []const u8,
    nar_hash: []const u8,
};

const ExplicitCommitRaw = struct {
    rev: []const u8,
    nar_hash: []const u8,
    on_branch: bool = false,
    /// Why whether it is on the branch could not be told; empty when it was.
    detail: []const u8 = "",
};

const ArchRaw = struct {
    prebuilt: ?bool = null,
    downloads: []const []const u8 = &.{},
    url: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    hosts: []const []const u8 = &.{},
};

const PkgRaw = struct {
    name: []const u8,
    status: []const u8,
    detail: []const u8 = "",
    version: []const u8 = "",
    unfree: bool = false,
    unfree_names: []const []const u8 = &.{},
    rev: []const u8 = "",
    arm64: ?ArchRaw = null,
    x86_64: ?ArchRaw = null,
};

/// Whether package `rp` should keep its exact entry from `previous` rather than moving to new
/// resolved facts.
pub fn shouldKeepPrevious(
    rp: *const toml.Package,
    prev: ?*const nix.Resolved,
    mode: Mode,
    scope: Scope,
) ?*const nix.ResolvedPackage {
    const previous = prev orelse return null;
    const prev_pkg = previous.findPackage(rp.name) orelse return null;
    // Check scope: `update <recipe> <pkg>` keeps every OTHER package untouched.
    switch (scope) {
        .all => {},
        .one => |target| if (!std.mem.eql(u8, rp.name, target)) return prev_pkg,
    }
    // Verify the previous entry still matches the recipe's current origin and pin.
    if (!previousMatchesRecipe(rp, prev_pkg, previous)) return null;
    switch (mode) {
        // On `add` of an edited recipe, unchanged lines keep their lock facts.
        .add => return prev_pkg,
        .update => {
            switch (scope) {
                .one => return null, // explicitly asked to update this package
                .all => {
                    // Exact-pinned direct packages do not move on `update`.
                    // Exact-pinned nixpkgs packages are checked against the newest commit below
                    // so they coalesce onto the newest commit when it still matches, and stay
                    // on their earlier commit when nixpkgs moved past them.
                    if (rp.isDirect() and !rp.isLatest()) return prev_pkg;
                    return null;
                },
            }
        },
    }
}

fn previousMatchesRecipe(rp: *const toml.Package, prev_pkg: *const nix.ResolvedPackage, previous: *const nix.Resolved) bool {
    if (rp.asks.len != 0 and !rp.isLatest()) {
        if (!std.mem.eql(u8, prev_pkg.version, rp.asks)) return false;
    }
    // A pin taken off the line asks for the newest again.
    if (prev_pkg.asked) |asked| {
        if (asked.exact and rp.isLatest()) return false;
        const rev = switch (rp.origin) {
            .nixpkgs => |n| n.rev != null,
            .github, .url => false,
        };
        if (asked.rev and !rev) return false;
        // And a file no longer named asks the release which one it is.
        const asset = switch (rp.origin) {
            .github => |g| g.asset != null,
            .nixpkgs, .url => false,
        };
        if (asked.asset and !asset) return false;
    }
    return switch (rp.origin) {
        .nixpkgs => |n| switch (prev_pkg.kind) {
            .nixpkgs => |pn| {
                if (pn.nixpkgs_index >= previous.nixpkgs.len) return false;
                if (n.rev) |want_rev| {
                    if (!std.mem.eql(u8, &previous.nixpkgs[pn.nixpkgs_index].rev, want_rev)) return false;
                }
                return true;
            },
            .direct => false,
        },
        .github => |gh| switch (prev_pkg.kind) {
            .direct => {
                var prefix_buf: [catalog.repo_max + 32]u8 = undefined;
                const want_prefix = std.fmt.bufPrint(&prefix_buf, "/{s}/releases/download/", .{gh.repo}) catch return false;
                var any = false;
                for (std.enums.values(Arch)) |arch| {
                    const da = prev_pkg.directArch(arch) orelse continue;
                    any = true;
                    const parsed = catalog.parseHttpsUrl(da.url) orelse return false;
                    if (!std.mem.eql(u8, parsed.host, "github.com")) return false;
                    if (!std.mem.startsWith(u8, parsed.path, want_prefix)) return false;
                    if (gh.asset) |pat| {
                        if (!catalog.assetMatch(pat, arch, catalog.binBasename(parsed.path))) return false;
                    }
                }
                return any;
            },
            .nixpkgs => false,
        },
        .url => switch (prev_pkg.kind) {
            .direct => |pd| {
                for (std.enums.values(Arch)) |arch| {
                    const want = rp.directUrl(arch);
                    const got = switch (arch) {
                        .arm64 => pd.arm64,
                        .x86_64 => pd.x86_64,
                    };
                    if (want) |u| {
                        const da = got orelse return false;
                        if (!std.mem.eql(u8, da.url, u)) return false;
                    } else if (got != null) return false;
                }
                return true;
            },
            .nixpkgs => false,
        },
    };
}

/// The entry an exact version of nixpkgs stays on through an update when the newest commit does
/// not give it: `previous`'s own, when it already holds what the line asks.
fn pinnedPrevious(rp: *const toml.Package, prev: ?*const nix.Resolved, mode: Mode) ?*const nix.ResolvedPackage {
    if (mode != .update or rp.isDirect() or rp.asks.len == 0 or rp.isLatest()) return null;
    const previous = prev orelse return null;
    const prev_pkg = previous.findPackage(rp.name) orelse return null;
    return if (previousMatchesRecipe(rp, prev_pkg, previous)) prev_pkg else null;
}

/// What the resolve computer may say of a package in place of "ok", and what stands for its reason
/// when it gives none.
const refusals = [_]struct { status: []const u8, err: Error, why: []const u8 }{
    .{ .status = "not_found", .err = error.PackageNotFound, .why = "package not found" },
    .{ .status = "ambiguous_asset", .err = error.AmbiguousAsset, .why = "multiple release assets matched; set asset = \"...\"" },
    .{ .status = "unstated_downloads", .err = error.UnstatedDownloads, .why = "package is not prebuilt and requires unstated downloads or compilation" },
    .{ .status = "download_failed", .err = error.DownloadFailed, .why = "download failed" },
};

/// Parses untrusted `raw_json` from the resolve computer, merges with `previous` per `mode` and
/// `scope`, compacts the nixpkgs commit list, and validates the resulting `nix.Resolved`.
pub fn parseAndMerge(
    gpa: std.mem.Allocator,
    recipe: *const Recipe,
    previous: ?*const nix.Resolved,
    mode: Mode,
    scope: Scope,
    raw_json: []const u8,
    report: *Report,
) Error!nix.OwnedResolved {
    report.* = .{};
    if (raw_json.len > output_max) {
        report.setDetail("resolve output exceeds limit");
        return error.ResolveFailed;
    }
    const parsed = std.json.parseFromSlice(GuestOutput, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            report.setDetail("resolve computer wrote malformed JSON");
            return error.ResolveFailed;
        },
    };
    defer parsed.deinit();
    const doc = parsed.value;

    const head_commit = nix.NixpkgsCommit.init(doc.nixpkgs_head.rev, doc.nixpkgs_head.nar_hash) orelse {
        report.setDetail("resolve computer returned an invalid nixpkgs commit or narHash");
        return error.ResolveFailed;
    };

    // Validate any explicit commits requested in recipe.toml.
    for (doc.explicit_commits) |ec| {
        if (!ec.on_branch and ec.detail.len != 0) {
            report.setDetailFmt("nixpkgs commit {s} could not be checked: {s}", .{ ec.rev, ec.detail });
            return error.DownloadFailed;
        }
        if (!ec.on_branch) {
            report.setDetailFmt("nixpkgs commit {s} is not on branch {s}", .{ ec.rev, nix.nixpkgs_branch });
            return error.BranchUnverified;
        }
        if (nix.NixpkgsCommit.init(ec.rev, ec.nar_hash) == null) {
            report.setDetail("invalid explicit nixpkgs commit or narHash");
            return error.ResolveFailed;
        }
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();

    // Index 0 is the primary/head commit (or kept primary), whether a package ends on it or not.
    var commits_buf: CommitPool = undefined;
    var commits_len: usize = 0;

    // On `update <recipe> <pkg>`, keep the previous primary commit first if other packages stay on it.
    const primary_commit: nix.NixpkgsCommit = blk: {
        switch (scope) {
            .one => if (previous) |prev| if (prev.nixpkgs.len > 0) break :blk prev.nixpkgs[0],
            .all => {},
        }
        break :blk head_commit;
    };
    commits_buf[0] = primary_commit;
    commits_len = 1;

    // First pass: surface any explicit refusal reported by the resolve guest before complaining
    // about packages the guest did not get to because it stopped on that refusal.
    for (recipe.packages()) |*rp| {
        if (shouldKeepPrevious(rp, previous, mode, scope) != null) continue;
        const raw = findPkgRaw(doc.packages, rp.name) orelse continue;
        if (std.mem.eql(u8, raw.status, "ok")) continue;
        if (pinnedPrevious(rp, previous, mode) != null) continue;
        for (refusals) |refusal| {
            if (!std.mem.eql(u8, raw.status, refusal.status)) continue;
            return report.refuse(rp.name, if (raw.detail.len != 0) raw.detail else refusal.why, refusal.err);
        }
        return report.refuse(rp.name, "resolve computer reported an unknown status", error.ResolveFailed);
    }

    const pkgs = try a.alloc(nix.ResolvedPackage, recipe.packages().len);
    for (recipe.packages(), pkgs) |*rp, *dst| {
        if (shouldKeepPrevious(rp, previous, mode, scope)) |prev_pkg| {
            dst.* = try copyPreviousPackage(a, prev_pkg, previous.?, &commits_buf, &commits_len);
            continue;
        }

        const raw = findPkgRaw(doc.packages, rp.name) orelse
            return report.refuse(rp.name, "resolve computer returned no result for this package", error.ResolveFailed);

        switch (rp.origin) {
            .nixpkgs => |orig| {
                // Exact version pin check!
                const exact_pin = rp.asks.len != 0 and !rp.isLatest();
                const refused = !std.mem.eql(u8, raw.status, "ok");
                if (exact_pin and (refused or !std.mem.eql(u8, raw.version, rp.asks))) {
                    // On `update`, if `previous` already satisfied this pin, keep it on its earlier commit!
                    if (pinnedPrevious(rp, previous, mode)) |prev_pkg| {
                        dst.* = try copyPreviousPackage(a, prev_pkg, previous.?, &commits_buf, &commits_len);
                        continue;
                    }
                    return report.refuseFmt(rp.name, "asked {s}, {s} holds {s}", .{ rp.asks, nix.nixpkgs_branch, raw.version }, error.PinUnsatisfied);
                }
                try checkVersion(rp.name, raw.version, report);
                const chosen_commit: nix.NixpkgsCommit = if (orig.rev) |want_rev|
                    findExplicitCommit(doc.explicit_commits, want_rev) orelse
                        return report.refuse(rp.name, "explicit nixpkgs commit was not resolved", error.ResolveFailed)
                else
                    head_commit;
                const cidx = internCommit(&commits_buf, &commits_len, chosen_commit);
                if (raw.unfree_names.len > nix.pkg_unfree_names_max) {
                    return report.refuseFmt(rp.name, "this package is made of {d} unfree packages, and a lock names at most {d} for one package", .{ raw.unfree_names.len, nix.pkg_unfree_names_max }, error.ResolveFailed);
                }
                for (raw.unfree_names) |un| {
                    if (!nix.validUnfreeName(un)) return report.refuseFmt(rp.name, "a lock cannot hold the unfree package name \"{s}\"", .{un}, error.ResolveFailed);
                }
                dst.* = .{
                    .name = try a.dupe(u8, rp.name),
                    .version = try a.dupe(u8, raw.version),
                    .kind = .{ .nixpkgs = .{
                        .nixpkgs_index = cidx,
                        .unfree = raw.unfree,
                        .unfree_names = if (raw.unfree) try nix.OwnedResolved.cloneStringSlice(a, raw.unfree_names) else &.{},
                        .arm64 = if (raw.arm64) |ar| try dupNixpkgsArch(a, ar, rp.name, report) else null,
                        .x86_64 = if (raw.x86_64) |ar| try dupNixpkgsArch(a, ar, rp.name, report) else null,
                    } },
                };
            },
            .github, .url => {
                const ver_text: []const u8 = if (raw.version.len != 0)
                    raw.version
                else if (rp.asks.len != 0 and !rp.isLatest())
                    rp.asks
                else
                    "direct";
                if (rp.asks.len != 0 and !rp.isLatest() and !std.mem.eql(u8, ver_text, rp.asks)) {
                    return report.refuseFmt(rp.name, "asked {s}, resolved {s}", .{ rp.asks, ver_text }, error.PinUnsatisfied);
                }
                if (raw.version.len != 0) switch (rp.origin) {
                    .github => try checkVersion(rp.name, ver_text, report),
                    .nixpkgs, .url => {},
                };
                dst.* = .{
                    .name = try a.dupe(u8, rp.name),
                    .version = try a.dupe(u8, ver_text),
                    .kind = .{ .direct = .{
                        .arm64 = if (raw.arm64) |ar| try dupDirectArch(a, ar, rp.name, report) else null,
                        .x86_64 = if (raw.x86_64) |ar| try dupDirectArch(a, ar, rp.name, report) else null,
                    } },
                };
            },
        }
    }

    const resolved = settle(a, recipe, nix.default_nix_version, pkgs, commits_buf[0..commits_len]) catch |err| {
        switch (err) {
            error.TooManyCommits => report.setDetailFmt("this recipe's packages are on more than {d} nixpkgs commits, the most a lock holds: unpin one, or remove a nixpkgs = \"...\"", .{nix.nixpkgs_max}),
            error.TooManyBuildHosts => report.setDetail(too_many_hosts),
            else => {},
        }
        return err;
    } orelse {
        report.setDetail("resolved facts failed lock verification against recipe");
        return error.ResolveFailed;
    };
    return .{ .arena = arena_state, .value = resolved };
}

/// The facts of `recipe` at `pkgs`, with only the commits a package is locked on; null when they
/// do not hold against the recipe.
fn settle(a: std.mem.Allocator, recipe: *const Recipe, nix_version: []const u8, pkgs: []nix.ResolvedPackage, commits: []const nix.NixpkgsCommit) Error!?nix.Resolved {
    const resolved: nix.Resolved = .{
        .nix_version = try a.dupe(u8, nix_version),
        .nixpkgs = try compactCommits(a, pkgs, commits) orelse return error.TooManyCommits,
        .packages = pkgs,
    };
    for (std.enums.values(Arch)) |arch| {
        _ = nix.buildHosts(recipe, &resolved, arch) catch return error.TooManyBuildHosts;
    }
    return if (nix.validateResolved(recipe, &resolved)) resolved else null;
}

/// The commits a resolve meets, more than a lock holds: the newest one, or each one a line names,
/// may be left by the end.
const CommitPool = [1 + toml.limits.packages_max]nix.NixpkgsCommit;

const too_many_hosts = std.fmt.comptimePrint("this recipe downloads from more than {d} hosts, the most a build computer may reach", .{nix.build_hosts_max});

/// `commits` without those no package is on, `pkgs` pointed at what is left; null when that is
/// still more than a lock holds.
fn compactCommits(
    a: std.mem.Allocator,
    pkgs: []nix.ResolvedPackage,
    commits: []const nix.NixpkgsCommit,
) error{OutOfMemory}!?[]const nix.NixpkgsCommit {
    var used: [@typeInfo(CommitPool).array.len]bool = @splat(false);
    var any_nixpkgs = false;
    for (pkgs) |*p| switch (p.kind) {
        .nixpkgs => |n| {
            used[n.nixpkgs_index] = true;
            any_nixpkgs = true;
        },
        .direct => {},
    };
    if (!any_nixpkgs) used[0] = true;

    var remap: [used.len]u8 = @splat(0);
    var final_commits: [nix.nixpkgs_max]nix.NixpkgsCommit = undefined;
    var final_len: usize = 0;
    for (commits, 0..) |c, i| {
        if (!used[i]) continue;
        if (final_len == final_commits.len) return null;
        remap[i] = @intCast(final_len);
        final_commits[final_len] = c;
        final_len += 1;
    }
    for (pkgs) |*p| switch (p.kind) {
        .nixpkgs => |*n| n.nixpkgs_index = remap[n.nixpkgs_index],
        .direct => {},
    };
    return try a.dupe(nix.NixpkgsCommit, final_commits[0..final_len]);
}

fn findPkgRaw(list: []const PkgRaw, name: []const u8) ?PkgRaw {
    for (list) |item| {
        if (std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

fn findExplicitCommit(list: []const ExplicitCommitRaw, rev: []const u8) ?nix.NixpkgsCommit {
    for (list) |ec| {
        if (std.mem.eql(u8, ec.rev, rev)) return nix.NixpkgsCommit.init(ec.rev, ec.nar_hash);
    }
    return null;
}

fn internCommit(buf: *CommitPool, len: *usize, commit: nix.NixpkgsCommit) u8 {
    for (buf[0..len.*], 0..) |*had, idx| {
        if (std.mem.eql(u8, &had.rev, &commit.rev)) return @intCast(idx);
    }
    // One for each package at most, after the first.
    const idx = len.*;
    buf[idx] = commit;
    len.* += 1;
    return @intCast(idx);
}

fn copyPreviousPackage(
    a: std.mem.Allocator,
    prev_pkg: *const nix.ResolvedPackage,
    prev: *const nix.Resolved,
    commits_buf: *CommitPool,
    commits_len: *usize,
) Error!nix.ResolvedPackage {
    const name = try a.dupe(u8, prev_pkg.name);
    const version = try a.dupe(u8, prev_pkg.version);
    const kind: nix.ResolvedPackage.Kind = switch (prev_pkg.kind) {
        .nixpkgs => |n| blk: {
            const cidx = internCommit(commits_buf, commits_len, prev.nixpkgs[n.nixpkgs_index]);
            break :blk .{ .nixpkgs = .{
                .nixpkgs_index = cidx,
                .unfree = n.unfree,
                .unfree_names = try nix.OwnedResolved.cloneStringSlice(a, n.unfree_names),
                .arm64 = if (n.arm64) |na| try nix.OwnedResolved.cloneNixpkgsArch(a, na) else null,
                .x86_64 = if (n.x86_64) |na| try nix.OwnedResolved.cloneNixpkgsArch(a, na) else null,
            } };
        },
        .direct => |d| .{ .direct = .{
            .arm64 = if (d.arm64) |da| try nix.OwnedResolved.cloneDirectArch(a, da) else null,
            .x86_64 = if (d.x86_64) |da| try nix.OwnedResolved.cloneDirectArch(a, da) else null,
        } },
    };
    return .{ .name = name, .version = version, .kind = kind };
}

/// Refuses a version a lock cannot hold, by the package's name.
fn checkVersion(pkg_name: []const u8, version: []const u8, report: *Report) Error!void {
    if (catalog.validVersion(version)) return;
    if (version.len == 0) return report.refuse(pkg_name, "this package states no version, and a lock holds each package's exact one", error.ResolveFailed);
    return report.refuseFmt(pkg_name, "a lock cannot hold the version \"{s}\": one starts with a digit and holds letters, digits, ., - and +", .{version}, error.ResolveFailed);
}

fn dupNixpkgsArch(a: std.mem.Allocator, ar: ArchRaw, pkg_name: []const u8, report: *Report) Error!nix.NixpkgsArch {
    const prebuilt = ar.prebuilt orelse return report.refuse(pkg_name, "resolve computer did not say whether this package is prebuilt", error.ResolveFailed);
    if (ar.downloads.len > nix.pkg_downloads_max) {
        return report.refuseFmt(pkg_name, "this package is not prebuilt and needs {d} downloads, and a lock holds at most {d} for one package", .{ ar.downloads.len, nix.pkg_downloads_max }, error.ResolveFailed);
    }
    for (ar.downloads) |u| {
        const parsed = catalog.parseHttpsUrl(u) orelse
            return report.refuseFmt(pkg_name, "this package downloads from {s}, which is not a plain https address a lock can hold", .{u}, error.ResolveFailed);
        if (catalog.classifyHost(parsed.host) != .public) return report.refuseFmt(pkg_name, "this package downloads from non-public host {s}", .{parsed.host}, error.ResolveFailed);
    }
    return nix.OwnedResolved.cloneNixpkgsArch(a, .{ .prebuilt = prebuilt, .downloads = ar.downloads });
}

fn dupDirectArch(a: std.mem.Allocator, ar: ArchRaw, pkg_name: []const u8, report: *Report) Error!nix.DirectArch {
    const url = ar.url orelse return report.refuse(pkg_name, "resolve computer returned no address for this package", error.ResolveFailed);
    const sha = ar.sha256 orelse return report.refuse(pkg_name, "resolve computer returned no checksum for this package", error.ResolveFailed);
    if (!catalog.validSha256(sha)) return report.refuse(pkg_name, "resolve computer produced an invalid SHA-256", error.ResolveFailed);
    const parsed = catalog.parseHttpsUrl(url) orelse return report.refuse(pkg_name, "resolved URL is not a valid https address", error.DownloadFailed);
    if (catalog.classifyHost(parsed.host) != .public) return report.refuse(pkg_name, "resolved URL points to a non-public host", error.DownloadFailed);
    if (catalog.unknownArchive(url)) {
        return report.refuseFmt(pkg_name, "{s} is an archive Ravine does not unpack: it takes .tar.gz, .tar.xz, .tar.zst, .zip, or the program itself", .{catalog.binBasename(url)}, error.ResolveFailed);
    }
    if (ar.hosts.len == 0) return report.refuse(pkg_name, "resolve computer returned no download host for this package", error.ResolveFailed);
    if (ar.hosts.len > nix.pkg_hosts_max) {
        return report.refuseFmt(pkg_name, "this download goes through {d} hosts, and a lock holds at most {d} for one package", .{ ar.hosts.len, nix.pkg_hosts_max }, error.ResolveFailed);
    }
    for (ar.hosts) |h| {
        if (!catalog.validHost(h) or catalog.classifyHost(h) != .public) {
            return report.refuseFmt(pkg_name, "download redirected to non-public host {s}", .{h}, error.DownloadFailed);
        }
    }
    return nix.OwnedResolved.cloneDirectArch(a, .{ .url = url, .sha256 = sha[0..nix.hash_hex_len].*, .hosts = ar.hosts });
}

// ---------------------------------------------------------------------------------------------
// Resolve script for the isolated VM
// ---------------------------------------------------------------------------------------------

/// Writes the resolve script that runs inside a secret-free blank computer, resolves every
/// package needing resolution in `recipe`, writes `/var/lib/ravine/recipe/resolved.json`, and
/// powers off.
pub fn writeResolveScript(
    w: *Writer,
    recipe: *const Recipe,
    previous: ?*const nix.Resolved,
    mode: Mode,
    scope: Scope,
    nix_version: []const u8,
) Writer.Error!void {
    try writeScriptStart(w);
    try nix.writeNixInstall(w, nix_version);
    try writeRequestStart(w);
    // Emit the resolve request as canonical JSON so Python never interpolates shell strings.
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("branch");
    try jw.write(nix.nixpkgs_branch);
    try jw.objectField("packages");
    try jw.beginArray();
    for (recipe.packages()) |*rp| {
        if (shouldKeepPrevious(rp, previous, mode, scope) != null) continue;
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(rp.name);
        try jw.objectField("asks");
        try jw.write(rp.asks);
        switch (rp.origin) {
            .nixpkgs => |n| {
                try jw.objectField("origin");
                try jw.write("nixpkgs");
                if (n.rev) |rev| {
                    try jw.objectField("rev");
                    try jw.write(rev);
                }
            },
            .github => |g| {
                try jw.objectField("origin");
                try jw.write("github");
                try jw.objectField("repo");
                try jw.write(g.repo);
                if (g.asset) |pat| {
                    try jw.objectField("asset");
                    try jw.write(pat);
                }
            },
            .url => {
                try jw.objectField("origin");
                try jw.write("url");
                if (rp.directUrl(.arm64)) |u| {
                    try jw.objectField("arm64");
                    try jw.write(u);
                }
                if (rp.directUrl(.x86_64)) |u| {
                    try jw.objectField("x86_64");
                    try jw.write(u);
                }
            },
        }
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try writeRun(w);
}

/// Writes what each script of a resolve computer begins with: where it writes, and how it ends.
fn writeScriptStart(w: *Writer) Writer.Error!void {
    try w.print(
        \\#!/bin/sh
        \\# Made by Ravine to resolve a recipe inside an isolated, secret-free blank computer.
        \\set -eu
        \\umask 022
        \\export HOME=/root USER=root LC_ALL=C
        \\
        \\dir={[dir]s}
        \\stage='start'
        \\log="$dir/resolve.log"
        \\say() {{ printf 'ravine-resolve: %s\n' "$*"; }}
        \\finish() {{
        \\  status=$?
        \\  trap - EXIT
        \\  if [ "$status" -ne 0 ]; then
        \\    say "failed at stage $stage (exit $status)"
        \\  fi
        \\  sync
        \\  systemctl poweroff || poweroff || true
        \\  exit "$status"
        \\}}
        \\trap finish EXIT
        \\
        \\[ "$(id -u)" -eq 0 ] || {{ say "this runs as root"; exit 1; }}
        \\mkdir -p "$dir"
        \\cd "$dir"
        \\rm -f "$dir/resolved.json" "$log"
        \\exec >>"$log" 2>&1
        \\
    , .{ .dir = nix.guest_dir });
}

/// Writes the start of the request the resolver reads; its JSON follows, then `writeRun`.
fn writeRequestStart(w: *Writer) Writer.Error!void {
    try w.print(
        \\stage='request'
        \\cat > "$dir/request.json" <<'{[end]s}'
        \\
    , .{ .end = script_end });
}

/// Ends the request, and runs the resolver on it.
fn writeRun(w: *Writer) Writer.Error!void {
    try w.print("\n{s}\n", .{script_end});

    try w.print(
        \\
        \\stage='resolve'
        \\say "resolving packages"
        \\NIX_BIN="$nix" /usr/bin/python3 -I - <<'{[end]s}'
        \\{[resolver]s}{[end]s}
        \\
    , .{ .end = resolver_end, .resolver = resolver });
}

/// Writes the script that asks only whether `commits` are on `nix.nixpkgs_branch`. It needs no Nix,
/// so none is installed.
fn writeCheckScript(w: *Writer, commits: []const nix.NixpkgsCommit) Writer.Error!void {
    try writeScriptStart(w);
    try w.print(
        \\
        \\stage='network'
        \\i=0
        \\while [ "$i" -lt 60 ] && ! getent ahosts {[host]s} >/dev/null 2>&1; do
        \\  i=$((i + 1))
        \\  sleep 0.5
        \\done
        \\# A server that goes silent is given up, and the resolver says so.
        \\printf 'connect-timeout = 20\nmax-time = 60\n' > "$HOME/.curlrc"
        \\nix=''
        \\
    , .{ .host = github_api });
    try writeRequestStart(w);
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("branch");
    try jw.write(nix.nixpkgs_branch);
    try jw.objectField("check");
    try jw.beginArray();
    for (commits) |*commit| try jw.write(@as([]const u8, &commit.rev));
    try jw.endArray();
    try jw.endObject();
    try writeRun(w);
}

pub fn checkScriptAlloc(gpa: std.mem.Allocator, commits: []const nix.NixpkgsCommit) error{OutOfMemory}![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeCheckScript(&aw.writer, commits) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}

pub fn resolveScriptAlloc(
    gpa: std.mem.Allocator,
    recipe: *const Recipe,
    previous: ?*const nix.Resolved,
    mode: Mode,
    scope: Scope,
    nix_version: []const u8,
) error{OutOfMemory}![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeResolveScript(&aw.writer, recipe, previous, mode, scope, nix_version) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------------------------------------
// Real isolated-VM resolver (`VmResolver`)
// ---------------------------------------------------------------------------------------------

pub const VmResolver = struct {
    cfg: *const builder.Config,

    pub fn resolver(self: *VmResolver) Resolver {
        return .{ .ctx = self, .resolve_fn = doResolve };
    }

    fn doResolve(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        recipe: *const Recipe,
        previous: ?*const nix.Resolved,
        mode: Mode,
        scope: Scope,
        report: *Report,
    ) Error!nix.OwnedResolved {
        const self: *VmResolver = @ptrCast(@alignCast(ctx));
        return resolveInVm(gpa, self.cfg, recipe, previous, mode, scope, report);
    }
};

/// Zero-VM fast path: when `previous` already satisfies every package in `recipe` per
/// `shouldKeepPrevious`, reconstructs and validates `nix.OwnedResolved` directly without spawning
/// a resolve VM. Returns `null` when any package still requires live resolution.
fn tryInstantResolve(
    gpa: std.mem.Allocator,
    recipe: *const Recipe,
    previous: ?*const nix.Resolved,
    mode: Mode,
    scope: Scope,
) Error!?nix.OwnedResolved {
    const prev = previous orelse return null;
    if (prev.nixpkgs.len == 0) return null;
    // A lock no build may use is made anew.
    if (!nix.holdsCommits(prev.nix_version)) return null;
    // An update of the whole recipe moves the lock to the newest nixpkgs commit, whatever its
    // packages: only the resolve computer finds which one that is.
    switch (scope) {
        .all => if (mode == .update) return null,
        .one => {},
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    var kept = false;
    defer if (!kept) arena_state.deinit();
    const a = arena_state.allocator();

    var commits_buf: CommitPool = undefined;
    commits_buf[0] = prev.nixpkgs[0];
    var commits_len: usize = 1;

    const pkgs = try a.alloc(nix.ResolvedPackage, recipe.packages().len);
    for (recipe.packages(), pkgs) |*rp, *dst| {
        const prev_pkg = shouldKeepPrevious(rp, prev, mode, scope) orelse return null;
        dst.* = try copyPreviousPackage(a, prev_pkg, prev, &commits_buf, &commits_len);
    }

    const resolved = try settle(a, recipe, prev.nix_version, pkgs, commits_buf[0..commits_len]) orelse return null;
    kept = true;
    return .{ .arena = arena_state, .value = resolved };
}

/// Resolves `recipe` in a computer of its own, and validates and merges what it says with
/// `previous`.
pub fn resolveInVm(
    gpa: std.mem.Allocator,
    cfg: *const builder.Config,
    recipe: *const Recipe,
    previous: ?*const nix.Resolved,
    mode: Mode,
    scope: Scope,
    report: *Report,
) Error!nix.OwnedResolved {
    report.* = .{};
    if (try tryInstantResolve(gpa, recipe, previous, mode, scope)) |instant| return instant;
    const hosts = nix.resolveHosts(recipe) catch {
        report.setDetail(too_many_hosts);
        return error.TooManyBuildHosts;
    };
    const script = try resolveScriptAlloc(gpa, recipe, previous, mode, scope, nix.default_nix_version);
    defer gpa.free(script);
    const raw_json = try runInVm(gpa, cfg, script, hosts.slice(), report);
    defer gpa.free(raw_json);
    return parseAndMerge(gpa, recipe, previous, mode, scope, raw_json, report);
}

/// Asks, in a computer of its own that reaches GitHub alone, whether each of `commits` is on
/// `nix.nixpkgs_branch`, as a resolve asks of a commit a recipe names. Returns when all are.
/// `BranchUnverified` is GitHub's word that one is not; any other error leaves it unanswered, and
/// none of the commits may be used then either.
pub fn checkCommits(gpa: std.mem.Allocator, cfg: *const builder.Config, commits: []const nix.NixpkgsCommit, report: *Report) Error!void {
    report.* = .{};
    const script = try checkScriptAlloc(gpa, commits);
    defer gpa.free(script);
    const raw_json = try runInVm(gpa, cfg, script, &.{github_api}, report);
    defer gpa.free(raw_json);
    return readChecked(gpa, commits, raw_json, report);
}

/// What the resolve computer writes when it was asked about commits alone.
const CheckOutput = struct {
    checked_commits: []const struct {
        rev: []const u8,
        on_branch: bool = false,
        /// Why whether it is on the branch could not be told; empty when it was.
        detail: []const u8 = "",
    },
};

/// Holds the untrusted `raw_json` to `commits`: each is there, and said to be on the branch.
pub fn readChecked(gpa: std.mem.Allocator, commits: []const nix.NixpkgsCommit, raw_json: []const u8, report: *Report) Error!void {
    const parsed = std.json.parseFromSlice(CheckOutput, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            report.setDetail("resolve computer wrote malformed JSON");
            return error.ResolveFailed;
        },
    };
    defer parsed.deinit();
    for (commits) |*commit| {
        const rev = &commit.rev;
        const answer = for (parsed.value.checked_commits) |c| {
            if (std.mem.eql(u8, c.rev, rev)) break c;
        } else {
            report.setDetailFmt("nixpkgs commit {s} was not checked", .{rev});
            return error.DownloadFailed;
        };
        if (answer.on_branch) continue;
        if (answer.detail.len == 0) {
            report.setDetailFmt("nixpkgs commit {s} is not on branch {s}", .{ rev, nix.nixpkgs_branch });
            return error.BranchUnverified;
        }
        report.setDetailFmt("nixpkgs commit {s} could not be checked: {s}", .{ rev, answer.detail });
        return error.DownloadFailed;
    }
}

/// Runs `script` in a computer of its own that reaches `hosts` alone, using `cfg`, and reads the
/// `/var/lib/ravine/recipe/resolved.json` it leaves on its ext4 disk, in memory the caller frees.
/// The disk is removed.
fn runInVm(gpa: std.mem.Allocator, cfg: *const builder.Config, script: []const u8, hosts: []const []const u8, report: *Report) Error![]u8 {
    const s = cfg.s;

    var base_buf: sys.PathBuf = undefined;
    const base = sys.pathZ(&base_buf, "{s}", .{cfg.base_disk_path}) catch return error.IoFailed;
    if (!store.nonEmptyFile(s, base)) return error.BaseMissing;

    // Make `{data}/recipes/resolve/` for transient resolve disks, logs and scripts.
    var recipes_buf: sys.PathBuf = undefined;
    const recipes_dir = sys.pathZ(&recipes_buf, "{s}/recipes", .{cfg.data_dir}) catch return error.IoFailed;
    var resolve_dir_buf: sys.PathBuf = undefined;
    const resolve_dir = sys.pathZ(&resolve_dir_buf, "{s}/recipes/resolve", .{cfg.data_dir}) catch return error.IoFailed;
    s.mkdirPrivate(recipes_dir) catch return error.IoFailed;
    s.mkdirPrivate(resolve_dir) catch return error.IoFailed;

    var run_name_buf: [64]u8 = undefined;
    const run_name = s.uniqueName(&run_name_buf, "run-") catch return error.IoFailed;
    var disk_buf: sys.PathBuf = undefined;
    const disk_path = sys.pathZ(&disk_buf, "{s}/{s}.raw", .{ resolve_dir, run_name }) catch return error.IoFailed;
    var script_buf: sys.PathBuf = undefined;
    const script_path = sys.pathZ(&script_buf, "{s}/{s}.sh", .{ resolve_dir, run_name }) catch return error.IoFailed;
    var log_buf: sys.PathBuf = undefined;
    const log_path = sys.pathZ(&log_buf, "{s}/{s}.log", .{ resolve_dir, run_name }) catch return error.IoFailed;

    // Held for as long as this resolve runs: its files are its own, and are left once it is free.
    var own_buf: sys.PathBuf = undefined;
    const own_path = sys.pathZ(&own_buf, "{s}/{s}" ++ run_lock_suffix, .{ resolve_dir, run_name }) catch return error.IoFailed;
    var own = own: {
        // One at a time marks its files and removes those of others, so none is taken for left
        // between its making and its lock.
        var turn_buf: sys.PathBuf = undefined;
        const turn_path = sys.pathZ(&turn_buf, "{s}/recipes/resolve.lock", .{cfg.data_dir}) catch return error.IoFailed;
        var turn = try takeLock(cfg, turn_path);
        defer turn.release();
        sweepRuns(gpa, s, resolve_dir);
        break :own try takeLock(cfg, own_path);
    };
    defer own.release();
    defer s.unlink(own_path) catch |err| switch (err) {
        error.WriteFailed => {},
    };

    var script_name_buf: [72]u8 = undefined;
    const script_leaf = std.fmt.bufPrint(&script_name_buf, "{s}.sh", .{run_name}) catch return error.IoFailed;
    s.writeFileAtomic(resolve_dir, script_leaf, script) catch return error.IoFailed;
    defer s.unlink(script_path) catch |err| switch (err) {
        error.WriteFailed => {},
    };

    try copyBaseDisk(s, base, disk_path);
    defer s.unlink(disk_path) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    defer s.unlink(log_path) catch |err| switch (err) {
        error.WriteFailed => {},
    };

    const zero_hash: [nix.hash_hex_len]u8 = @splat('0');
    const launch: builder.BuildLaunch = .{
        .disk_path = disk_path,
        .script = script,
        .script_path = script_path,
        .allow_hosts = hosts,
        .arch = Arch.native,
        .content_hash = &zero_hash,
        .cpus = cfg.build_cpus,
        .mem_mib = cfg.build_mem_mib,
        .log_path = log_path,
    };

    var run: builder.Report = .{};
    builder.runBuild(cfg, &launch, &run) catch |err| switch (err) {
        error.BuildFailed => {
            // What started the computer says in its log why it did not.
            report.setLogTail(run.logTail());
            report.setDetail(if (run.failure == .runner) "resolve computer could not be started" else "resolve computer exited with a failure");
            return error.ResolveFailed;
        },
        error.BuildTimedOut => {
            report.setLogTail(run.logTail());
            report.setDetail("resolve computer timed out");
            return error.ResolveTimedOut;
        },
        error.Cancelled => return error.Cancelled,
        else => return error.IoFailed,
    };

    return readExt4RegularFile(gpa, disk_path, guest_output_path, output_max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound, error.TooLarge, error.Refused, error.IoFailed => {
            readGuestLogTail(gpa, s, disk_path, log_path, report);
            report.setDetailFmt("resolve computer left no valid resolved.json on its disk ({s})", .{@errorName(err)});
            return error.ResolveFailed;
        },
    };
}

const run_lock_suffix = ".lock";

fn takeLock(cfg: *const builder.Config, path: [:0]const u8) Error!store.FileLock {
    return store.FileLock.acquire(cfg.s, path, 10_000, 10, cfg.stopping) catch |err| switch (err) {
        error.Cancelled => error.Cancelled,
        error.Busy, error.IoFailed => error.IoFailed,
    };
}

/// Removes the disks, scripts and logs of resolves whose process ended without removing them. The
/// caller has the turn. What cannot be removed stays for the next, and so do the files of a
/// resolve with no lock while one of them changed lately (`store.changedLately`).
fn sweepRuns(gpa: std.mem.Allocator, s: *const Sys, resolve_dir: [:0]const u8) void {
    const names = s.listDir(gpa, resolve_dir) catch return;
    defer sys.freeNames(gpa, names);
    // A run's lock goes last: until then its other files are known for left.
    for ([_]bool{ false, true }) |locks| {
        for (names) |name| {
            const run = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
            if (!store.isMadeName(run, "run-") or std.mem.endsWith(u8, name, run_lock_suffix) != locks) continue;
            var buf: sys.PathBuf = undefined;
            switch (store.ownerOf(s, sys.pathZ(&buf, "{s}/{s}" ++ run_lock_suffix, .{ resolve_dir, run }) catch continue)) {
                .held => continue,
                .gone => {},
                .unmarked => if (runChangedLately(s, resolve_dir, names, run)) continue,
            }
            s.unlink(sys.pathZ(&buf, "{s}/{s}", .{ resolve_dir, name }) catch continue) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        }
    }
}

/// Whether a file of resolve `run`, among `names`, changed lately.
fn runChangedLately(s: *const Sys, resolve_dir: [:0]const u8, names: []const []const u8, run: []const u8) bool {
    for (names) |name| {
        if (!std.mem.startsWith(u8, name, run) or name.len == run.len or name[run.len] != '.') continue;
        var buf: sys.PathBuf = undefined;
        if (store.changedLately(s, sys.pathZ(&buf, "{s}/{s}", .{ resolve_dir, name }) catch return true)) return true;
    }
    return false;
}

fn readGuestLogTail(gpa: std.mem.Allocator, s: *const Sys, disk_path: [:0]const u8, host_log_path: [:0]const u8, report: *Report) void {
    if (readExt4RegularFile(gpa, disk_path, nix.guest_dir ++ "/resolve.log", 256 * 1024)) |bytes| {
        defer gpa.free(bytes);
        if (bytes.len != 0) {
            return report.setLogTail(bytes[bytes.len -| builder.log_tail_max..]);
        }
    } else |err| switch (err) {
        error.OutOfMemory, error.NotFound, error.TooLarge, error.Refused, error.IoFailed => {},
    }
    var tail: [builder.log_tail_max]u8 = undefined;
    report.setLogTail(builder.readTail(s, host_log_path, &tail));
}

const store = @import("store.zig");

fn copyBaseDisk(s: *const Sys, from: [:0]const u8, to: [:0]const u8) Error!void {
    sys.cloneOrCopy(s, from, to, null) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSpace, error.AlreadyExists, error.IoFailed => error.IoFailed,
    };
}
