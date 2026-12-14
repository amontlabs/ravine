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
const storage = @import("storage");
const catalog = @import("catalog.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");
const builder = @import("builder.zig");

const sys = io.sys;
const Sys = sys.Sys;
const ext4 = storage.ext4;
const Writer = std.Io.Writer;
const Recipe = toml.Recipe;
const Arch = catalog.Arch;

/// Where the resolve computer writes its JSON output inside its ext4 root filesystem.
pub const guest_output_path = nix.guest_dir ++ "/resolved.json";
pub const output_max: usize = 256 * 1024;
const script_end = "RAVINE_RESOLVE_END";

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

/// Human-readable details of a resolve refusal or failure.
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

    pub fn setPackage(r: *Report, name: []const u8) void {
        const n = @min(name.len, r.package_buf.len);
        @memcpy(r.package_buf[0..n], name[0..n]);
        r.package_len = @intCast(n);
    }

    pub fn setDetail(r: *Report, msg: []const u8) void {
        const n = @min(msg.len, r.detail_buf.len);
        @memcpy(r.detail_buf[0..n], msg[0..n]);
        r.detail_len = n;
    }

    pub fn setDetailFmt(r: *Report, comptime fmt: []const u8, args: anytype) void {
        const slice = std.fmt.bufPrint(&r.detail_buf, fmt, args) catch r.detail_buf[0..];
        r.detail_len = slice.len;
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

pub const Ext4ReadError = error{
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

/// Reads the regular file at `path` inside the whole-disk ext4 image `disk_path`, bounded by
/// `max_bytes`. Verifies clean ext4 superblock first (`storage.diskprep.checkWholeDiskExt4`).
pub fn readExt4RegularFile(gpa: std.mem.Allocator, disk_path: [:0]const u8, path: []const u8, max_bytes: usize) Ext4ReadError![]u8 {
    const fd = sys.open(disk_path, .read) catch return error.IoFailed;
    defer sys.close(fd);
    _ = storage.diskprep.checkWholeDiskExt4(gpa, fd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Refused => return error.Refused,
        error.IoFailed => return error.IoFailed,
    };
    const info = sys.fstat(fd) catch return error.IoFailed;
    if (info.size < 2048) return error.Refused;
    var sb: [1024]u8 = undefined;
    if ((sys.preadFull(fd, &sb, 1024) catch return error.IoFailed) != sb.len) return error.IoFailed;
    var br: FdBlockReader = .{ .fd = fd, .size = info.size };
    const r = br.reader();
    var geo = ext4.Geo.parse(gpa, &sb, r) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => return error.IoFailed,
        else => return error.Refused,
    };
    defer geo.deinit(gpa);

    const ino_num = (try lookupExt4Path(&geo, r, path)) orelse return error.NotFound;
    const node = try loadExt4Inode(&geo, r, ino_num);
    switch (node.kind()) {
        .file => {},
        .dir, .link, .other => return error.Refused,
    }
    if (node.size > max_bytes) return error.TooLarge;
    const size: usize = @intCast(node.size);
    if (size == 0) return gpa.alloc(u8, 0);

    var ext_buf: [ext4.extents_max]ext4.Extent = undefined;
    var tree_buf: [ext4.extents_max]u64 = undefined;
    const walked = ext4.extents(&geo, &node, r, &ext_buf, &tree_buf) catch |err| switch (err) {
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
        const got = sys.preadFull(fd, data[@intCast(want)..][0..n], disk_off) catch return error.IoFailed;
        if (got != n) return error.IoFailed;
        want += n;
    }
    if (want != size) return error.Refused;
    return data;
}

fn loadExt4Inode(geo: *const ext4.Geo, r: ext4.Reader, ino: u32) Ext4ReadError!ext4.Inode {
    const loc = geo.inodeLoc(ino) catch return error.Refused;
    var blk: ext4.Block = undefined;
    r.get(loc.block, &blk) catch |err| switch (err) {
        error.Unreadable => return error.IoFailed,
        else => return error.Refused,
    };
    return ext4.Inode.parse(blk[loc.off .. loc.off + geo.inode_size]) catch return error.Refused;
}

fn lookupExt4Path(geo: *const ext4.Geo, r: ext4.Reader, path: []const u8) Ext4ReadError!?u32 {
    if (path.len == 0 or path[0] != '/') return error.Refused;
    var cur: u32 = 2; // ext4 root inode
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        const dir = try loadExt4Inode(geo, r, cur);
        switch (dir.kind()) {
            .dir => {},
            .file, .link, .other => return null,
        }
        var ext_buf: [ext4.extents_max]ext4.Extent = undefined;
        var tree_buf: [ext4.extents_max]u64 = undefined;
        const walked = ext4.extents(geo, &dir, r, &ext_buf, &tree_buf) catch |err| switch (err) {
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
            .direct => |pd| {
                var prefix_buf: [catalog.repo_max + 32]u8 = undefined;
                const want_prefix = std.fmt.bufPrint(&prefix_buf, "/{s}/releases/download/", .{gh.repo}) catch return false;
                var any = false;
                for ([_]?nix.DirectArch{ pd.arm64, pd.x86_64 }) |maybe| {
                    const da = maybe orelse continue;
                    any = true;
                    const parsed = catalog.parseHttpsUrl(da.url) orelse return false;
                    if (!std.mem.eql(u8, parsed.host, "github.com")) return false;
                    if (!std.mem.startsWith(u8, parsed.path, want_prefix)) return false;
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

    // Commit pool (up to nix.nixpkgs_max): index 0 is the primary/head commit (or kept primary).
    var commits_buf: [nix.nixpkgs_max]nix.NixpkgsCommit = undefined;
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
        if (std.mem.eql(u8, raw.status, "not_found")) {
            report.setPackage(rp.name);
            report.setDetail(if (raw.detail.len != 0) raw.detail else "package not found");
            return error.PackageNotFound;
        }
        if (std.mem.eql(u8, raw.status, "ambiguous_asset")) {
            report.setPackage(rp.name);
            report.setDetail(if (raw.detail.len != 0) raw.detail else "multiple release assets matched; set asset = \"...\"");
            return error.AmbiguousAsset;
        }
        if (std.mem.eql(u8, raw.status, "unstated_downloads")) {
            report.setPackage(rp.name);
            report.setDetail(if (raw.detail.len != 0) raw.detail else "package is not prebuilt and requires unstated downloads or compilation");
            return error.UnstatedDownloads;
        }
        if (std.mem.eql(u8, raw.status, "download_failed")) {
            report.setPackage(rp.name);
            report.setDetail(if (raw.detail.len != 0) raw.detail else "download failed");
            return error.DownloadFailed;
        }
        if (!std.mem.eql(u8, raw.status, "ok")) {
            report.setPackage(rp.name);
            report.setDetail("resolve computer reported an unknown status");
            return error.ResolveFailed;
        }
    }

    const pkgs = try a.alloc(nix.ResolvedPackage, recipe.packages().len);
    for (recipe.packages(), pkgs) |*rp, *dst| {
        if (shouldKeepPrevious(rp, previous, mode, scope)) |prev_pkg| {
            dst.* = try copyPreviousPackage(a, prev_pkg, previous.?, &commits_buf, &commits_len);
            continue;
        }

        const raw = findPkgRaw(doc.packages, rp.name) orelse {
            report.setPackage(rp.name);
            report.setDetail("resolve computer returned no result for this package");
            return error.ResolveFailed;
        };

        switch (rp.origin) {
            .nixpkgs => |orig| {
                // Exact version pin check!
                const exact_pin = rp.asks.len != 0 and !rp.isLatest();
                if (exact_pin and !std.mem.eql(u8, raw.version, rp.asks)) {
                    // On `update`, if `previous` already satisfied this pin, keep it on its earlier commit!
                    if (mode == .update) {
                        if (previous) |prev| {
                            if (prev.findPackage(rp.name)) |prev_pkg| {
                                if (previousMatchesRecipe(rp, prev_pkg, prev)) {
                                    dst.* = try copyPreviousPackage(a, prev_pkg, prev, &commits_buf, &commits_len);
                                    continue;
                                }
                            }
                        }
                    }
                    report.setPackage(rp.name);
                    report.setDetailFmt("asked {s}, {s} holds {s}", .{ rp.asks, nix.nixpkgs_branch, raw.version });
                    return error.PinUnsatisfied;
                }
                const chosen_commit: nix.NixpkgsCommit = if (orig.rev) |want_rev|
                    findExplicitCommit(doc.explicit_commits, want_rev) orelse {
                        report.setPackage(rp.name);
                        report.setDetail("explicit nixpkgs commit was not resolved");
                        return error.ResolveFailed;
                    }
                else
                    head_commit;
                const cidx = try internCommit(&commits_buf, &commits_len, chosen_commit);
                dst.* = .{
                    .name = try a.dupe(u8, rp.name),
                    .version = try a.dupe(u8, raw.version),
                    .kind = .{ .nixpkgs = .{
                        .nixpkgs_index = cidx,
                        .unfree = raw.unfree,
                        .arm64 = if (raw.arm64) |ar| try dupNixpkgsArch(a, ar) else null,
                        .x86_64 = if (raw.x86_64) |ar| try dupNixpkgsArch(a, ar) else null,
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
                    report.setPackage(rp.name);
                    report.setDetailFmt("asked {s}, resolved {s}", .{ rp.asks, ver_text });
                    return error.PinUnsatisfied;
                }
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

    // Compact commits: keep only commits referenced by nixpkgs packages (or at least primary).
    var used: [nix.nixpkgs_max]bool = @splat(false);
    var any_nixpkgs = false;
    for (pkgs) |*p| {
        switch (p.kind) {
            .nixpkgs => |n| {
                used[n.nixpkgs_index] = true;
                any_nixpkgs = true;
            },
            .direct => {},
        }
    }
    if (!any_nixpkgs) used[0] = true;

    var remap: [nix.nixpkgs_max]u8 = @splat(0);
    var final_commits: [nix.nixpkgs_max]nix.NixpkgsCommit = undefined;
    var final_len: usize = 0;
    for (0..commits_len) |i| {
        if (!used[i]) continue;
        remap[i] = @intCast(final_len);
        final_commits[final_len] = commits_buf[i];
        final_len += 1;
    }
    for (pkgs) |*p| {
        switch (p.kind) {
            .nixpkgs => |*n| n.nixpkgs_index = remap[n.nixpkgs_index],
            .direct => {},
        }
    }

    const commits_slice = try a.dupe(nix.NixpkgsCommit, final_commits[0..final_len]);
    const nix_ver = try a.dupe(u8, nix.default_nix_version);
    const resolved: nix.Resolved = .{
        .nix_version = nix_ver,
        .nixpkgs = commits_slice,
        .packages = pkgs,
    };

    for (std.enums.values(Arch)) |arch| {
        _ = nix.buildHosts(recipe, &resolved, arch) catch return error.TooManyBuildHosts;
    }
    if (!nix.validateResolved(recipe, &resolved)) {
        report.setDetail("resolved facts failed lock verification against recipe");
        return error.ResolveFailed;
    }

    return .{ .arena = arena_state, .value = resolved };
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

fn internCommit(buf: *[nix.nixpkgs_max]nix.NixpkgsCommit, len: *usize, commit: nix.NixpkgsCommit) Error!u8 {
    for (buf[0..len.*], 0..) |*had, idx| {
        if (std.mem.eql(u8, &had.rev, &commit.rev)) return @intCast(idx);
    }
    if (len.* == nix.nixpkgs_max) return error.TooManyCommits;
    const idx = len.*;
    buf[idx] = commit;
    len.* += 1;
    return @intCast(idx);
}

fn copyPreviousPackage(
    a: std.mem.Allocator,
    prev_pkg: *const nix.ResolvedPackage,
    prev: *const nix.Resolved,
    commits_buf: *[nix.nixpkgs_max]nix.NixpkgsCommit,
    commits_len: *usize,
) Error!nix.ResolvedPackage {
    const name = try a.dupe(u8, prev_pkg.name);
    const version = try a.dupe(u8, prev_pkg.version);
    const kind: nix.ResolvedPackage.Kind = switch (prev_pkg.kind) {
        .nixpkgs => |n| blk: {
            const cidx = try internCommit(commits_buf, commits_len, prev.nixpkgs[n.nixpkgs_index]);
            break :blk .{ .nixpkgs = .{
                .nixpkgs_index = cidx,
                .unfree = n.unfree,
                .arm64 = if (n.arm64) |na| try dupNixpkgsArchSlice(a, na) else null,
                .x86_64 = if (n.x86_64) |na| try dupNixpkgsArchSlice(a, na) else null,
            } };
        },
        .direct => |d| .{ .direct = .{
            .arm64 = if (d.arm64) |da| try dupDirectArchSlice(a, da) else null,
            .x86_64 = if (d.x86_64) |da| try dupDirectArchSlice(a, da) else null,
        } },
    };
    return .{ .name = name, .version = version, .kind = kind };
}

fn dupNixpkgsArchSlice(a: std.mem.Allocator, src: nix.NixpkgsArch) error{OutOfMemory}!nix.NixpkgsArch {
    const dls = try a.alloc([]const u8, src.downloads.len);
    for (src.downloads, dls) |u, *dst| dst.* = try a.dupe(u8, u);
    return .{ .prebuilt = src.prebuilt, .downloads = dls };
}

fn dupDirectArchSlice(a: std.mem.Allocator, src: nix.DirectArch) error{OutOfMemory}!nix.DirectArch {
    const hs = try a.alloc([]const u8, src.hosts.len);
    for (src.hosts, hs) |h, *dst| dst.* = try a.dupe(u8, h);
    return .{ .url = try a.dupe(u8, src.url), .sha256 = src.sha256, .hosts = hs };
}

fn dupNixpkgsArch(a: std.mem.Allocator, ar: ArchRaw) Error!nix.NixpkgsArch {
    const prebuilt = ar.prebuilt orelse return error.ResolveFailed;
    if (ar.downloads.len > nix.pkg_downloads_max) return error.ResolveFailed;
    const dls = try a.alloc([]const u8, ar.downloads.len);
    for (ar.downloads, dls) |u, *dst| {
        const parsed = catalog.parseHttpsUrl(u) orelse return error.ResolveFailed;
        if (catalog.classifyHost(parsed.host) != .public) return error.ResolveFailed;
        dst.* = try a.dupe(u8, u);
    }
    return .{ .prebuilt = prebuilt, .downloads = dls };
}

fn dupDirectArch(a: std.mem.Allocator, ar: ArchRaw, pkg_name: []const u8, report: *Report) Error!nix.DirectArch {
    const url = ar.url orelse return error.ResolveFailed;
    const sha = ar.sha256 orelse return error.ResolveFailed;
    if (!catalog.validSha256(sha)) {
        report.setPackage(pkg_name);
        report.setDetail("resolve computer produced an invalid SHA-256");
        return error.ResolveFailed;
    }
    const parsed = catalog.parseHttpsUrl(url) orelse {
        report.setPackage(pkg_name);
        report.setDetail("resolved URL is not a valid https address");
        return error.DownloadFailed;
    };
    if (catalog.classifyHost(parsed.host) != .public) {
        report.setPackage(pkg_name);
        report.setDetail("resolved URL points to a non-public host");
        return error.DownloadFailed;
    }
    if (ar.hosts.len == 0 or ar.hosts.len > nix.pkg_hosts_max) return error.ResolveFailed;
    const hs = try a.alloc([]const u8, ar.hosts.len);
    for (ar.hosts, hs) |h, *dst| {
        if (!catalog.validHost(h) or catalog.classifyHost(h) != .public) {
            report.setPackage(pkg_name);
            report.setDetailFmt("download redirected to non-public host {s}", .{h});
            return error.DownloadFailed;
        }
        dst.* = try a.dupe(u8, h);
    }
    var sha_buf: [nix.hash_hex_len]u8 = undefined;
    @memcpy(&sha_buf, sha);
    return .{ .url = try a.dupe(u8, url), .sha256 = sha_buf, .hosts = hs };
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
        \\stage='network'
        \\i=0
        \\while [ "$i" -lt 60 ]; do
        \\  if getent ahosts releases.nixos.org >/dev/null 2>&1; then
        \\    break
        \\  fi
        \\  i=$((i + 1))
        \\  sleep 0.5
        \\done
        \\if ! getent ahosts releases.nixos.org >/dev/null 2>&1; then
        \\  say "network did not become ready"
        \\  exit 1
        \\fi
        \\
        \\stage='nix-install'
        \\find_nix() {{
        \\  for candidate in /nix/store/*-nix-{[v]s}/bin/nix; do
        \\    if [ -x "$candidate" ]; then
        \\      printf '%s\n' "$candidate"
        \\      return 0
        \\    fi
        \\  done
        \\  return 1
        \\}}
        \\if ! find_nix >/dev/null; then
        \\  say "installing Nix {[v]s} for one user"
        \\  mkdir -p /etc/nix
        \\  printf '%s\n' 'build-users-group =' > /etc/nix/nix.conf
        \\  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
        \\    --output "$dir/nix-install" "https://releases.nixos.org/nix/nix-{[v]s}/install"
        \\  sh "$dir/nix-install" --no-daemon
        \\  rm -f "$dir/nix-install"
        \\fi
        \\nix=$(find_nix) || {{ say "Nix {[v]s} is not installed"; exit 1; }}
        \\
        \\stage='request'
        \\cat > "$dir/request.json" <<'{[end]s}'
        \\
    , .{ .dir = nix.guest_dir, .v = nix_version, .end = script_end });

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
    try w.print("\n{s}\n", .{script_end});

    // Self-contained Python 3 resolver (Ubuntu base always has /usr/bin/python3 -I).
    try w.writeAll(
        \\
        \\stage='resolve'
        \\say "resolving packages"
        \\NIX_BIN="$nix" /usr/bin/python3 -I - <<'RAVINE_PY_END'
        \\import fnmatch, hashlib, json, os, re, subprocess, sys, tempfile, urllib.parse
        \\
        \\NIX = os.environ["NIX_BIN"]
        \\NIX_FLAGS = ["--extra-experimental-features", "nix-command flakes"]
        \\DIR = "/var/lib/ravine/recipe"
        \\
        \\def run(cmd, check=True):
        \\    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=check)
        \\
        \\def flake_meta(ref):
        \\    p = run([NIX, *NIX_FLAGS, "flake", "metadata", "--json", ref])
        \\    d = json.loads(p.stdout)
        \\    locked = d.get("locked", {})
        \\    return locked["rev"], locked["narHash"]
        \\
        \\def check_on_branch(rev, branch):
        \\    url = f"https://api.github.com/repos/NixOS/nixpkgs/compare/{branch}...{rev}?per_page=1"
        \\    p = run(["curl", "--proto", "=https", "--tlsv1.2", "-fsSL", "-H", "Accept: application/vnd.github+json", url], check=False)
        \\    if p.returncode != 0:
        \\        return False
        \\    data = json.loads(p.stdout)
        \\    return data.get("status") in ("behind", "identical") and data.get("ahead_by") == 0
        \\
        \\def eval_nixpkgs_batch(rev, nar_hash, attrs, nix_sys):
        \\    if not attrs:
        \\        return {}
        \\    ref = f"github:NixOS/nixpkgs/{rev}?narHash={nar_hash}"
        \\    nix_attrs = "[" + " ".join(json.dumps(a) for a in attrs) + "]"
        \\    expr = (
        \\        'let pkgs = import (builtins.getFlake ' + json.dumps(ref) + ') '
        \\        '{ system = ' + json.dumps(nix_sys) + '; config.allowUnfree = true; }; '
        \\        'evalOne = attr: let '
        \\        '  parts = builtins.filter builtins.isString (builtins.split "\\\\." attr); '
        \\        '  val = builtins.foldl\' (acc: k: if acc != null && builtins.isAttrs acc && builtins.hasAttr k acc then acc.${k} else null) pkgs parts; '
        \\        'in if val == null then { found = false; } else '
        \\        'let res = builtins.tryEval ( '
        \\        '  let meta = val.meta or {}; lic = meta.license or {}; '
        \\        '      isUnfree = (meta.unfree or false) || (if builtins.isList lic then builtins.any (x: !(x.free or true)) lic else if builtins.isAttrs lic then !(lic.free or true) else false); '
        \\        '      drv = builtins.unsafeDiscardStringContext val.drvPath; '
        \\        '      out = builtins.unsafeDiscardStringContext val.outPath; '
        \\        '      ver = val.version or (builtins.parseDrvName (val.name or "")).version; '
        \\        '  in builtins.seq drv (builtins.seq out { found = true; version = ver; unfree = isUnfree; inherit drv out; }) '
        \\        '); in if res.success then res.value else { found = false; }; '
        \\        'in builtins.listToAttrs (map (a: { name = a; value = evalOne a; }) ' + nix_attrs + ')'
        \\    )
        \\    p = run([NIX, *NIX_FLAGS, "eval", "--impure", "--json", "--expr", expr], check=False)
        \\    if p.returncode != 0:
        \\        lines = [ln.strip() for ln in p.stderr.splitlines() if ln.strip() and not set(ln.strip()) <= {"^", "~"}]
        \\        err = " | ".join(lines)[:400] or p.stderr.strip()[:400]
        \\        print(f"ravine-resolve: nix eval failed ({nix_sys}): {err}", flush=True)
        \\        return {a: {"found": False, "err": err} for a in attrs}
        \\    return json.loads(p.stdout)
        \\
        \\def is_cached(out_path):
        \\    p = run([NIX, *NIX_FLAGS, "path-info", "--store", "https://cache.nixos.org", out_path], check=False)
        \\    return p.returncode == 0
        \\
        \\def inspect_uncached(drv_path):
        \\    p = run([NIX, *NIX_FLAGS, "build", "--dry-run", "--option", "extra-platforms", "aarch64-linux x86_64-linux", f"{drv_path}^*"], check=False)
        \\    if p.returncode != 0:
        \\        lines = [ln.strip() for ln in p.stderr.splitlines() if ln.strip()]
        \\        err = " | ".join(lines)[:300] or f"exit {p.returncode}"
        \\        return False, [], f"dry-run failed for {drv_path}: {err}"
        \\    to_build = []
        \\    in_build = False
        \\    for line in (p.stderr + "\n" + p.stdout).splitlines():
        \\        if "will be built:" in line:
        \\            in_build = True
        \\            continue
        \\        if in_build:
        \\            s = line.strip()
        \\            if s.startswith("/nix/store/") and s.endswith(".drv"):
        \\                to_build.append(s)
        \\            else:
        \\                in_build = False
        \\    if not to_build:
        \\        return True, [], ""
        \\    downloads = []
        \\    non_fod = 0
        \\    for drv in to_build:
        \\        sp = run([NIX, *NIX_FLAGS, "derivation", "show", drv], check=False)
        \\        if sp.returncode != 0:
        \\            return False, [], f"could not inspect derivation {drv}"
        \\        shown = json.loads(sp.stdout)
        \\        for _, body in shown.items():
        \\            outs = body.get("outputs", {})
        \\            env = body.get("env", {})
        \\            sa = {}
        \\            if isinstance(body.get("structuredAttrs"), dict):
        \\                sa = body["structuredAttrs"]
        \\            elif isinstance(env.get("__json"), str) and env["__json"]:
        \\                try:
        \\                    parsed_sa = json.loads(env["__json"])
        \\                    if isinstance(parsed_sa, dict):
        \\                        sa = parsed_sa
        \\                except Exception:
        \\                    pass
        \\            is_fod = any(isinstance(v, dict) and v.get("hash") for v in outs.values())
        \\            if is_fod:
        \\                urls = []
        \\                raw_urls = sa.get("urls") if "urls" in sa else env.get("urls")
        \\                if isinstance(raw_urls, list):
        \\                    urls.extend(u for u in raw_urls if isinstance(u, str))
        \\                elif isinstance(raw_urls, str) and raw_urls.strip():
        \\                    urls.extend(raw_urls.split())
        \\                raw_url = sa.get("url") if "url" in sa else env.get("url")
        \\                if not urls and isinstance(raw_url, str) and raw_url.strip():
        \\                    urls.append(raw_url.strip())
        \\                if not urls:
        \\                    return False, [], f"uncached fetch derivation {drv} states no download URL (env={sorted(env.keys())[:8]}, sa={sorted(sa.keys())[:8]})"
        \\                first_https = next((u for u in urls if u.startswith("https://")), None)
        \\                if not first_https:
        \\                    return False, [], f"uncached fetch derivation {drv} has no https URL"
        \\                if first_https not in downloads:
        \\                    downloads.append(first_https)
        \\            else:
        \\                non_fod += 1
        \\    if non_fod > 4 or not downloads:
        \\        return False, [], f"requires building {non_fod} uncached derivation(s) from source"
        \\    return True, downloads, ""
        \\
        \\def download_and_hash(url):
        \\    with tempfile.TemporaryDirectory() as td:
        \\        hdr = os.path.join(td, "headers.txt")
        \\        out = os.path.join(td, "file.bin")
        \\        p = run(["curl", "--proto", "=https", "--tlsv1.2", "-fsSL", "-D", hdr, "-o", out, url], check=False)
        \\        if p.returncode != 0:
        \\            return None, [], p.stderr.strip()[-300:]
        \\        h = hashlib.sha256()
        \\        with open(out, "rb") as f:
        \\            for chunk in iter(lambda: f.read(1024 * 1024), b""):
        \\                h.update(chunk)
        \\        hosts = []
        \\        u_host = urllib.parse.urlparse(url).hostname
        \\        if u_host:
        \\            hosts.append(u_host.lower())
        \\        with open(hdr, "r", errors="replace") as f:
        \\            for line in f:
        \\                if line.lower().startswith("location:"):
        \\                    loc = line.split(":", 1)[1].strip()
        \\                    lh = urllib.parse.urlparse(loc).hostname
        \\                    if lh and lh.lower() not in hosts:
        \\                        hosts.append(lh.lower())
        \\        return h.hexdigest(), hosts, ""
        \\
        \\def strip_tag_version(tag):
        \\    m = re.search(r"(\d+\.\d[\w.+-]*)$", tag)
        \\    return m.group(1) if m else tag.lstrip("v")
        \\
        \\def match_github_asset(assets, arch, pattern):
        \\    bad_ext = (".sha256", ".sha256sum", ".sig", ".asc", ".sbom", ".deb", ".rpm", ".apk", ".dmg", ".pkg", ".msi", ".exe", ".appimage", ".zsync", ".txt", ".json")
        \\    bad_os = ("darwin", "macos", "osx", "apple", "windows", "win32", "win64", "freebsd", "openbsd", "netbsd")
        \\    arch_tokens = ("aarch64", "arm64") if arch == "arm64" else ("x86_64", "amd64", "x64")
        \\    other_arch = ("x86_64", "amd64", "x64", "i386", "i686", "armv7", "armhf") if arch == "arm64" else ("aarch64", "arm64", "armv7", "armhf", "i386", "i686")
        \\    matched = []
        \\    for a in assets:
        \\        name = a.get("name", "")
        \\        low = name.lower()
        \\        if any(low.endswith(e) for e in bad_ext):
        \\            continue
        \\        if any(o in low for o in bad_os):
        \\            continue
        \\        if pattern:
        \\            if "{arch}" in pattern:
        \\                if not any(fnmatch.fnmatchcase(name, pattern.replace("{arch}", t)) for t in arch_tokens):
        \\                    continue
        \\            elif not fnmatch.fnmatchcase(name, pattern):
        \\                continue
        \\        if "linux" not in low:
        \\            continue
        \\        if not any(t in low for t in arch_tokens):
        \\            continue
        \\        if any(t in low for t in other_arch):
        \\            continue
        \\        matched.append(a)
        \\    return matched
        \\
        \\def resolve_github(pkg):
        \\    repo = pkg["repo"]
        \\    asks = pkg["asks"]
        \\    pat = pkg.get("asset")
        \\    if asks == "latest":
        \\        p = run(["curl", "--proto", "=https", "--tlsv1.2", "-fsSL", "-H", "Accept: application/vnd.github+json", f"https://api.github.com/repos/{repo}/releases/latest"], check=False)
        \\        if p.returncode != 0:
        \\            return {"name": pkg["name"], "status": "not_found", "detail": f"GitHub latest release lookup failed for {repo}"}
        \\        rel = json.loads(p.stdout)
        \\    else:
        \\        p = run(["curl", "--proto", "=https", "--tlsv1.2", "-fsSL", "-H", "Accept: application/vnd.github+json", f"https://api.github.com/repos/{repo}/releases?per_page=50"], check=False)
        \\        if p.returncode != 0:
        \\            return {"name": pkg["name"], "status": "not_found", "detail": f"GitHub releases lookup failed for {repo}"}
        \\        rel = None
        \\        for r in json.loads(p.stdout):
        \\            if strip_tag_version(r.get("tag_name", "")) == asks:
        \\                rel = r
        \\                break
        \\        if rel is None:
        \\            return {"name": pkg["name"], "status": "not_found", "detail": f"no GitHub release matching {asks} in {repo}"}
        \\    ver = strip_tag_version(rel.get("tag_name", ""))
        \\    assets = rel.get("assets", [])
        \\    res = {"name": pkg["name"], "status": "ok", "version": ver}
        \\    any_arch = False
        \\    for arch in ("arm64", "x86_64"):
        \\        cands = match_github_asset(assets, arch, pat)
        \\        if len(cands) > 1:
        \\            names = ", ".join(c["name"] for c in cands[:6])
        \\            return {"name": pkg["name"], "status": "ambiguous_asset", "detail": f"multiple {arch} assets matched: {names}"}
        \\        if len(cands) == 1:
        \\            dl_url = cands[0]["browser_download_url"]
        \\            sha, hosts, err = download_and_hash(dl_url)
        \\            if not sha:
        \\                return {"name": pkg["name"], "status": "download_failed", "detail": err or f"failed to download {dl_url}"}
        \\            res[arch] = {"url": dl_url, "sha256": sha, "hosts": hosts}
        \\            any_arch = True
        \\    if not any_arch:
        \\        return {"name": pkg["name"], "status": "not_found", "detail": f"no Linux release assets found in {repo}@{ver}"}
        \\    return res
        \\
        \\with open(os.path.join(DIR, "request.json")) as f:
        \\    req = json.load(f)
        \\
        \\branch = req["branch"]
        \\head_rev, head_hash = flake_meta(f"github:NixOS/nixpkgs/{branch}")
        \\explicit_map = {}
        \\explicit_out = []
        \\branch_rejected = False
        \\for pkg in req["packages"]:
        \\    if pkg["origin"] == "nixpkgs" and pkg.get("rev"):
        \\        r = pkg["rev"]
        \\        if r not in explicit_map:
        \\            ok_branch = check_on_branch(r, branch)
        \\            if not ok_branch:
        \\                explicit_map[r] = (r, "", False)
        \\                explicit_out.append({"rev": r, "nar_hash": "", "on_branch": False})
        \\                branch_rejected = True
        \\            else:
        \\                er, eh = flake_meta(f"github:NixOS/nixpkgs/{r}")
        \\                explicit_map[r] = (er, eh, True)
        \\                explicit_out.append({"rev": er, "nar_hash": eh, "on_branch": True})
        \\
        \\# Batch-evaluate all nixpkgs packages per (commit, arch) so nixpkgs is imported at most twice per commit.
        \\eval_cache = {}
        \\if not branch_rejected:
        \\    by_commit = {}
        \\    for pkg in req["packages"]:
        \\        if pkg["origin"] == "nixpkgs":
        \\            if pkg.get("rev"):
        \\                rev, nar_hash, _ = explicit_map[pkg["rev"]]
        \\            else:
        \\                rev, nar_hash = head_rev, head_hash
        \\            by_commit.setdefault((rev, nar_hash), []).append(pkg["name"])
        \\    for (rev, nar_hash), attrs in by_commit.items():
        \\        for arch, nix_sys in (("arm64", "aarch64-linux"), ("x86_64", "x86_64-linux")):
        \\            eval_cache[(rev, arch)] = eval_nixpkgs_batch(rev, nar_hash, attrs, nix_sys)
        \\
        \\pkg_out = []
        \\for pkg in ([] if branch_rejected else req["packages"]):
        \\    origin = pkg["origin"]
        \\    if origin == "nixpkgs":
        \\        if pkg.get("rev"):
        \\            rev, nar_hash, _ = explicit_map[pkg["rev"]]
        \\        else:
        \\            rev, nar_hash = head_rev, head_hash
        \\        entry = {"name": pkg["name"], "status": "ok", "rev": rev, "unfree": False}
        \\        found_any = False
        \\        failed = None
        \\        for arch, nix_sys in (("arm64", "aarch64-linux"), ("x86_64", "x86_64-linux")):
        \\            info = eval_cache.get((rev, arch), {}).get(pkg["name"], {"found": False})
        \\            if not info.get("found"):
        \\                continue
        \\            found_any = True
        \\            entry["version"] = info["version"]
        \\            if info.get("unfree"):
        \\                entry["unfree"] = True
        \\            if is_cached(info["out"]):
        \\                entry[arch] = {"prebuilt": True, "downloads": []}
        \\            else:
        \\                ok_dl, dls, reason = inspect_uncached(info["drv"])
        \\                if not ok_dl:
        \\                    failed = {"name": pkg["name"], "status": "unstated_downloads", "detail": reason}
        \\                    break
        \\                entry[arch] = {"prebuilt": False, "downloads": dls}
        \\        if failed:
        \\            pkg_out.append(failed)
        \\        elif not found_any:
        \\            err = eval_cache.get((rev, "arm64"), {}).get(pkg["name"], {}).get("err") or eval_cache.get((rev, "x86_64"), {}).get(pkg["name"], {}).get("err") or ""
        \\            if err:
        \\                pkg_out.append({"name": pkg["name"], "status": "download_failed", "detail": f"nix eval failed: {err}"})
        \\            else:
        \\                pkg_out.append({"name": pkg["name"], "status": "not_found", "detail": f"attribute {pkg['name']} not found in nixpkgs"})
        \\        else:
        \\            pkg_out.append(entry)
        \\    elif origin == "github":
        \\        pkg_out.append(resolve_github(pkg))
        \\    elif origin == "url":
        \\        entry = {"name": pkg["name"], "status": "ok", "version": pkg["asks"] or "direct"}
        \\        err_entry = None
        \\        for arch in ("arm64", "x86_64"):
        \\            u = pkg.get(arch)
        \\            if not u:
        \\                continue
        \\            sha, hosts, err = download_and_hash(u)
        \\            if not sha:
        \\                err_entry = {"name": pkg["name"], "status": "download_failed", "detail": err or f"failed to download {u}"}
        \\                break
        \\            entry[arch] = {"url": u, "sha256": sha, "hosts": hosts}
        \\        pkg_out.append(err_entry or entry)
        \\
        \\out = {"nixpkgs_head": {"rev": head_rev, "nar_hash": head_hash}, "explicit_commits": explicit_out, "packages": pkg_out}
        \\tmp = os.path.join(DIR, "resolved.json.tmp")
        \\with open(tmp, "w") as f:
        \\    json.dump(out, f, indent=2)
        \\    f.write("\n")
        \\os.replace(tmp, os.path.join(DIR, "resolved.json"))
        \\print("ravine-resolve: done")
        \\RAVINE_PY_END
        \\
    );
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

/// Runs the isolated resolve VM using `cfg`, reads `/var/lib/ravine/recipe/resolved.json` from
/// its ext4 disk, validates & merges with `previous`, and removes the temporary resolve disk.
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
    const s = cfg.s;
    const hosts = nix.resolveHosts(recipe) catch return error.TooManyBuildHosts;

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

    const script = try resolveScriptAlloc(gpa, recipe, previous, mode, scope, nix.default_nix_version);
    defer gpa.free(script);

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
        .allow_hosts = hosts.slice(),
        .arch = Arch.native,
        .content_hash = &zero_hash,
        .cpus = cfg.build_cpus,
        .mem_mib = cfg.build_mem_mib,
        .log_path = log_path,
    };

    const child = cfg.runner.spawn(&launch) catch return error.ResolveFailed;
    var reaped = false;
    defer if (!reaped) child.killAndWait();
    const start = s.awakeNs() catch return error.IoFailed;
    while (true) {
        switch (child.poll()) {
            .running => {},
            .exited_ok => {
                reaped = true;
                break;
            },
            .exited_failed => {
                reaped = true;
                readLogTail(s, log_path, report);
                report.setDetail("resolve computer exited with a failure");
                return error.ResolveFailed;
            },
        }
        if (cfg.stopping) |flag| if (flag.load(.acquire)) return error.Cancelled;
        const now = s.awakeNs() catch return error.IoFailed;
        if (now - start >= @as(u64, cfg.build_timeout_ms) * std.time.ns_per_ms) {
            readLogTail(s, log_path, report);
            report.setDetail("resolve computer timed out");
            return error.ResolveTimedOut;
        }
        sys.sleepMs(@max(cfg.poll_ms, 1));
    }

    const raw_json = readExt4RegularFile(gpa, disk_path, guest_output_path, output_max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound, error.TooLarge, error.Refused, error.IoFailed => {
            readGuestLogTail(gpa, s, disk_path, log_path, report);
            report.setDetailFmt("resolve computer left no valid resolved.json on its disk ({s})", .{@errorName(err)});
            return error.ResolveFailed;
        },
    };
    defer gpa.free(raw_json);

    return parseAndMerge(gpa, recipe, previous, mode, scope, raw_json, report);
}

fn readGuestLogTail(gpa: std.mem.Allocator, s: *const Sys, disk_path: [:0]const u8, host_log_path: [:0]const u8, report: *Report) void {
    if (readExt4RegularFile(gpa, disk_path, nix.guest_dir ++ "/resolve.log", 256 * 1024)) |bytes| {
        defer gpa.free(bytes);
        if (bytes.len != 0) {
            const from = if (bytes.len > builder.log_tail_max) bytes.len - builder.log_tail_max else 0;
            const slice = bytes[from..];
            @memcpy(report.log_tail_buf[0..slice.len], slice);
            report.log_tail_len = slice.len;
            return;
        }
    } else |err| switch (err) {
        error.OutOfMemory, error.NotFound, error.TooLarge, error.Refused, error.IoFailed => {},
    }
    readLogTail(s, host_log_path, report);
}

const store = @import("store.zig");
const c = std.c;
extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

fn copyBaseDisk(s: *const Sys, from: [:0]const u8, to: [:0]const u8) Error!void {
    if (sys.is_darwin) {
        if (clonefile(from.ptr, to.ptr, 0) == 0) return;
    }
    const src = s.open(from, .read) catch return error.IoFailed;
    defer s.close(src);
    const dst = s.open(to, .create_exclusive) catch return error.IoFailed;
    defer s.close(dst);
    errdefer s.unlink(to) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    const buf = std.heap.page_allocator.alloc(u8, 1024 * 1024) catch return error.OutOfMemory;
    defer std.heap.page_allocator.free(buf);
    while (true) {
        const n = s.readFull(src, buf) catch return error.IoFailed;
        if (n == 0) break;
        s.writeAll(dst, buf[0..n]) catch return error.IoFailed;
        if (n < buf.len) break;
    }
    s.flush(dst) catch return error.IoFailed;
}

fn readLogTail(s: *const Sys, log_path: [:0]const u8, report: *Report) void {
    const fd = s.open(log_path, .read) catch return;
    defer s.close(fd);
    const info = s.fstat(fd) catch return;
    const from = if (info.size > builder.log_tail_max) info.size - builder.log_tail_max else 0;
    const n = s.preadFull(fd, &report.log_tail_buf, from) catch return;
    report.log_tail_len = n;
}
