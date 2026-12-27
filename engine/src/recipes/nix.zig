//! A recipe turned into what Nix builds (`nix-under-recipes-v2`, `packages-from-outside-nixpkgs`,
//! `nix-store-shared`, `computer-keeps-its-lock`): its flake, its v2 lock, its build hosts, and
//! the script that builds it inside the blank computer made for the build. Nobody writes Nix for
//! a recipe: all of these are derived from the recipe and its resolved lock.
//!
//! - **The lock (`lock_version = 2`)** holds the `nixpkgs-unstable` commit(s) with their SRI
//!   `nar_hash`, and each package's exact resolved version, licence, prebuilt status, stated
//!   download URLs or per-architecture direct URL + SHA-256 + build hosts. `verifyLock` trusts
//!   only resolved facts (checked to form, exact-version pins, public hosts and recipe origins),
//!   rebuilds the canonical JSON, and compares byte for byte.
//! - **The flake** declares one `nixpkgs_<id>` input per locked commit (`?narHash=...`), scopes
//!   `allowUnfreePredicate` strictly to the approved unfree package names locked on that commit,
//!   and fetches each direct package via fixed-output `pkgs.fetchurl`, unpacking archives whole
//!   into `$out/libexec/<name>` with the target executable linked under `$out/bin/<cmd>`.
//!   A lock names the Nix that builds it, and only one that holds the commit to its hash is used
//!   (`holdsCommits`).
//! - **The build script** runs as root in the isolated build computer, installs Nix for one user,
//!   builds the flake evaluated pure, sets `/nix/var/nix/profiles/ravine`, puts `$HOME/.local/bin`
//!   ahead of the recipe profile on `PATH`, strips identity files, writes the marker, and powers
//!   off.

const std = @import("std");
const builtin = @import("builtin");
const catalog = @import("catalog.zig");
const toml = @import("toml.zig");

const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Recipe = toml.Recipe;
const Arch = catalog.Arch;

/// The version of Nix the build and resolve computers install.
pub const default_nix_version = "2.31.3";
/// The versions of Nix a lock may be built with: those known to fetch the commit the flake names
/// and to hold it to the lock's `nar_hash`. Up to 2.24 Nix first looks a tree up by its hash, in
/// the store and on cache.nixos.org, and never fetches the commit when it finds one; that cache
/// also serves the sources nixpkgs packages are built from, so a lock could name a true commit of
/// nixpkgs and the hash of anyone's packaged source, and build that. From 2.25.0 on
/// (`libfetchers/fetchers.cc`, `Input::getAccessorUnchecked`) only an input marked final is looked
/// up so, which one a flake names never is. A version goes in this list once that was read in its
/// source and tried; every version Ravine ever put in a lock is in it.
const trusted_nix = [_][]const u8{"2.31.3"};

/// Whether Nix `version` is one that holds each commit it fetches to its hash.
pub fn holdsCommits(version: []const u8) bool {
    for (trusted_nix) |known| {
        if (std.mem.eql(u8, known, version)) return true;
    }
    return false;
}

comptime {
    if (!holdsCommits(default_nix_version)) @compileError("Ravine installs a Nix no lock may be built with");
}
/// The branch recipes resolve nixpkgs commits from.
pub const nixpkgs_branch = "nixpkgs-unstable";
/// The version of the lock's own format.
pub const lock_version: u32 = 2;
/// The largest lock, in bytes.
pub const lock_max: usize = 256 * 1024;

pub const rev_len = catalog.rev_len;
pub const sri_len = catalog.sri_len;
pub const hash_hex_len = catalog.sha256_hex_len;
pub const nix_version_max = 16;

/// At most 8 distinct nixpkgs commits in one lock (1 in the common case; additional commits
/// hold exact version pins across updates).
pub const nixpkgs_max = 8;
/// Matches `helper/daemon/lease.zig` `hosts_max`.
pub const build_hosts_max = 64;
/// Every package beside each host it downloads from: only the hosts themselves are few.
pub const build_hosts_entries_max = 8 + toml.limits.packages_max * pkg_downloads_max + toml.limits.direct_packages_max * pkg_hosts_max;
pub const pkg_downloads_max = 4;
pub const pkg_hosts_max = 8;
pub const pkg_unfree_names_max = 16;

/// What a cached disk's `meta.json` records beside its content hash: primary nixpkgs commit and
/// Nix version. Production code never fixes a default nixpkgs commit (`nix-under-recipes-v2`).
pub const Pin = struct {
    nixpkgs_rev: [rev_len]u8,
    nix_version_buf: [nix_version_max]u8,
    nix_version_len: u8,

    /// Test-only dummy pin for `drivers/helper_test.zig` cache-metadata fixture compatibility.
    /// Production builds have no fixed nixpkgs commit.
    pub const pinned: Pin = if (builtin.is_test)
        (init("0000000000000000000000000000000000000000", default_nix_version) orelse @compileError("invalid test pin"))
    else
        @compileError("Ravine fixes no nixpkgs commit of its own");

    /// A commit of 40 lower-case hex digits, and a version of three numbers; null otherwise.
    pub fn init(rev: []const u8, version: []const u8) ?Pin {
        if (!catalog.validRev(rev)) return null;
        if (!validNixVersion(version)) return null;
        var pin: Pin = .{ .nixpkgs_rev = undefined, .nix_version_buf = @splat(0), .nix_version_len = @intCast(version.len) };
        @memcpy(&pin.nixpkgs_rev, rev);
        @memcpy(pin.nix_version_buf[0..version.len], version);
        return pin;
    }

    pub fn nixVersion(p: *const Pin) []const u8 {
        return p.nix_version_buf[0..p.nix_version_len];
    }
};

/// Whether `version` is a three-part numeric Nix version (e.g. `"2.31.3"`).
pub fn validNixVersion(version: []const u8) bool {
    if (version.len == 0 or version.len > nix_version_max) return false;
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, version, '.');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        for (part) |b| {
            if (!std.ascii.isDigit(b)) return false;
        }
        parts += 1;
    }
    return parts == 3;
}

// ---------------------------------------------------------------------------------------------
// Resolved lock facts
// ---------------------------------------------------------------------------------------------

/// One locked commit of `nixpkgs-unstable`.
pub const NixpkgsCommit = struct {
    rev: [rev_len]u8,
    nar_hash: [sri_len]u8,

    pub fn init(rev: []const u8, nar_hash: []const u8) ?NixpkgsCommit {
        if (!catalog.validRev(rev) or !catalog.validSri(nar_hash)) return null;
        var out: NixpkgsCommit = undefined;
        @memcpy(&out.rev, rev);
        @memcpy(&out.nar_hash, nar_hash);
        return out;
    }

    /// Canonical id of commit `index` (`"a"` .. `"h"`).
    pub fn idByte(index: usize) u8 {
        std.debug.assert(index < nixpkgs_max);
        return 'a' + @as(u8, @intCast(index));
    }
};

/// Resolved nixpkgs build facts for one architecture.
pub const NixpkgsArch = struct {
    /// True when `cache.nixos.org` substitutes this derivation (zero upstream downloads).
    prebuilt: bool = true,
    /// Explicitly stated `fetchurl` download URLs when `prebuilt == false` (empty when prebuilt).
    downloads: []const []const u8 = &.{},
};

/// Resolved direct download facts (`github:` or `https://`) for one architecture.
pub const DirectArch = struct {
    url: []const u8,
    sha256: [hash_hex_len]u8,
    /// All public hosts required to download `url` (including redirect targets).
    hosts: []const []const u8 = &.{},
};

/// Resolved facts for one package in a recipe, matching `recipe.packages()` in sorted order.
pub const ResolvedPackage = struct {
    name: []const u8,
    /// Exact resolved version (or `"direct"` for an unversioned direct URL).
    version: []const u8,
    kind: Kind,
    /// What the recipe's line asked when these facts were locked, as `verifyLock` reads it from
    /// the recipe it holds the lock to; null for facts just resolved. The lock itself holds it in
    /// the recipe beside it.
    asked: ?Asked = null,

    pub const Asked = struct {
        /// The line named one exact version.
        exact: bool,
        /// The line named the nixpkgs commit itself.
        rev: bool,
        /// The line named the release file it takes.
        asset: bool,
    };

    pub const Kind = union(enum) {
        nixpkgs: struct {
            nixpkgs_index: u8 = 0,
            unfree: bool = false,
            /// Actual Nix derivation `lib.getName` values (the package's `pname` plus any unfree
            /// transitive inputs) allowed in `config.allowUnfreePredicate`. Empty falls back to `name`.
            unfree_names: []const []const u8 = &.{},
            arm64: ?NixpkgsArch = null,
            x86_64: ?NixpkgsArch = null,
        },
        direct: struct {
            arm64: ?DirectArch = null,
            x86_64: ?DirectArch = null,
        },
    };

    pub fn isUnfree(p: *const ResolvedPackage) bool {
        return switch (p.kind) {
            .nixpkgs => |n| n.unfree,
            .direct => false,
        };
    }

    pub fn hasArch(p: *const ResolvedPackage, arch: Arch) bool {
        return switch (p.kind) {
            .nixpkgs => |n| switch (arch) {
                .arm64 => n.arm64 != null,
                .x86_64 => n.x86_64 != null,
            },
            .direct => |d| switch (arch) {
                .arm64 => d.arm64 != null,
                .x86_64 => d.x86_64 != null,
            },
        };
    }

    pub fn nixpkgsArch(p: *const ResolvedPackage, arch: Arch) ?NixpkgsArch {
        return switch (p.kind) {
            .nixpkgs => |n| switch (arch) {
                .arm64 => n.arm64,
                .x86_64 => n.x86_64,
            },
            .direct => null,
        };
    }

    pub fn directArch(p: *const ResolvedPackage, arch: Arch) ?DirectArch {
        return switch (p.kind) {
            .direct => |d| switch (arch) {
                .arm64 => d.arm64,
                .x86_64 => d.x86_64,
            },
            .nixpkgs => null,
        };
    }
};

/// Every resolved fact needed to write a v2 lock, preflight plan and flake for a recipe.
pub const Resolved = struct {
    nix_version: []const u8 = default_nix_version,
    nixpkgs: []const NixpkgsCommit,
    packages: []const ResolvedPackage = &.{},

    pub fn primaryPin(r: *const Resolved) ?Pin {
        if (r.nixpkgs.len == 0) return null;
        return Pin.init(&r.nixpkgs[0].rev, r.nix_version);
    }

    pub fn findPackage(r: *const Resolved, name: []const u8) ?*const ResolvedPackage {
        for (r.packages) |*p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }
};

/// A heap-owned `Resolved` backed by an arena; `deinit` frees every slice in one step.
pub const OwnedResolved = struct {
    arena: std.heap.ArenaAllocator,
    value: Resolved,

    pub fn deinit(self: *OwnedResolved) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn clone(gpa: std.mem.Allocator, src: *const Resolved) error{OutOfMemory}!OwnedResolved {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const a = arena_state.allocator();
        const nix_ver = try a.dupe(u8, src.nix_version);
        const commits = try a.dupe(NixpkgsCommit, src.nixpkgs);
        const pkgs = try a.alloc(ResolvedPackage, src.packages.len);
        for (src.packages, pkgs) |sp, *dp| {
            dp.name = try a.dupe(u8, sp.name);
            dp.version = try a.dupe(u8, sp.version);
            dp.asked = sp.asked;
            dp.kind = switch (sp.kind) {
                .nixpkgs => |n| .{ .nixpkgs = .{
                    .nixpkgs_index = n.nixpkgs_index,
                    .unfree = n.unfree,
                    .unfree_names = try cloneStringSlice(a, n.unfree_names),
                    .arm64 = if (n.arm64) |na| try cloneNixpkgsArch(a, na) else null,
                    .x86_64 = if (n.x86_64) |na| try cloneNixpkgsArch(a, na) else null,
                } },
                .direct => |d| .{ .direct = .{
                    .arm64 = if (d.arm64) |da| try cloneDirectArch(a, da) else null,
                    .x86_64 = if (d.x86_64) |da| try cloneDirectArch(a, da) else null,
                } },
            };
        }
        return .{
            .arena = arena_state,
            .value = .{ .nix_version = nix_ver, .nixpkgs = commits, .packages = pkgs },
        };
    }

    pub fn cloneStringSlice(a: std.mem.Allocator, src: []const []const u8) error{OutOfMemory}![]const []const u8 {
        if (src.len == 0) return &.{};
        const out = try a.alloc([]const u8, src.len);
        for (src, out) |s, *dst| dst.* = try a.dupe(u8, s);
        return out;
    }

    pub fn cloneNixpkgsArch(a: std.mem.Allocator, src: NixpkgsArch) error{OutOfMemory}!NixpkgsArch {
        return .{ .prebuilt = src.prebuilt, .downloads = try cloneStringSlice(a, src.downloads) };
    }

    pub fn cloneDirectArch(a: std.mem.Allocator, src: DirectArch) error{OutOfMemory}!DirectArch {
        return .{ .url = try a.dupe(u8, src.url), .sha256 = src.sha256, .hosts = try cloneStringSlice(a, src.hosts) };
    }
};

/// Whether `name` is a safe Nix derivation `pname` (`lib.getName`) for `allowUnfreePredicate`.
pub fn validUnfreeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |ch| {
        if (ch < 0x21 or ch > 0x7e) return false;
        if (ch == '"' or ch == '\\' or ch == '$' or ch == ';') return false;
    }
    return true;
}

/// Validates that `resolved` is well-formed and matches `recipe` strictly.
pub fn validateResolved(recipe: *const Recipe, resolved: *const Resolved) bool {
    if (!validNixVersion(resolved.nix_version)) return false;
    if (resolved.nixpkgs.len == 0 or resolved.nixpkgs.len > nixpkgs_max) return false;
    for (resolved.nixpkgs) |*c| {
        if (!catalog.validRev(&c.rev)) return false;
        if (!catalog.validSri(&c.nar_hash)) return false;
    }
    if (resolved.packages.len != recipe.packages().len) return false;
    for (recipe.packages(), resolved.packages) |*rp, *lp| {
        if (!std.mem.eql(u8, rp.name, lp.name)) return false;
        // Validate version string and exact pin assertions.
        const version_ok = catalog.validVersion(lp.version) or
            (rp.asks.len == 0 and std.mem.eql(u8, lp.version, "direct"));
        if (!version_ok) return false;
        if (rp.asks.len != 0 and !rp.isLatest()) {
            if (!std.mem.eql(u8, lp.version, rp.asks)) return false;
        }
        switch (rp.origin) {
            .nixpkgs => |orig| {
                const ln = switch (lp.kind) {
                    .nixpkgs => |n| n,
                    .direct => return false,
                };
                if (ln.nixpkgs_index >= resolved.nixpkgs.len) return false;
                if (orig.rev) |want_rev| {
                    if (!std.mem.eql(u8, &resolved.nixpkgs[ln.nixpkgs_index].rev, want_rev)) return false;
                }
                if (!ln.unfree and ln.unfree_names.len != 0) return false;
                if (ln.unfree_names.len > pkg_unfree_names_max) return false;
                for (ln.unfree_names) |un| {
                    if (!validUnfreeName(un)) return false;
                }
                if (ln.arm64 == null and ln.x86_64 == null) return false;
                for ([_]?NixpkgsArch{ ln.arm64, ln.x86_64 }) |maybe| {
                    const na = maybe orelse continue;
                    if (na.prebuilt and na.downloads.len != 0) return false;
                    if (na.downloads.len > pkg_downloads_max) return false;
                    for (na.downloads) |dl| {
                        const parsed = catalog.parseHttpsUrl(dl) orelse return false;
                        if (catalog.classifyHost(parsed.host) != .public) return false;
                    }
                }
            },
            .github => |gh| {
                const ld = switch (lp.kind) {
                    .direct => |d| d,
                    .nixpkgs => return false,
                };
                if (ld.arm64 == null and ld.x86_64 == null) return false;
                var prefix_buf: [catalog.repo_max + 32]u8 = undefined;
                const want_prefix = std.fmt.bufPrint(&prefix_buf, "/{s}/releases/download/", .{gh.repo}) catch return false;
                for (std.enums.values(Arch)) |arch| {
                    const maybe = switch (arch) {
                        .arm64 => ld.arm64,
                        .x86_64 => ld.x86_64,
                    };
                    const da = maybe orelse continue;
                    const parsed = catalog.parseHttpsUrl(da.url) orelse return false;
                    if (!std.mem.eql(u8, parsed.host, "github.com")) return false;
                    if (!std.mem.startsWith(u8, parsed.path, want_prefix)) return false;
                    if (gh.asset) |pat| {
                        if (!catalog.assetMatch(pat, arch, catalog.binBasename(parsed.path))) return false;
                    }
                    if (!validDirectArch(da, parsed.host)) return false;
                }
            },
            .url => {
                const ld = switch (lp.kind) {
                    .direct => |d| d,
                    .nixpkgs => return false,
                };
                for (std.enums.values(Arch)) |arch| {
                    const want_url = rp.directUrl(arch);
                    const got = switch (arch) {
                        .arm64 => ld.arm64,
                        .x86_64 => ld.x86_64,
                    };
                    if (want_url) |u| {
                        const da = got orelse return false;
                        if (!std.mem.eql(u8, da.url, u)) return false;
                        const parsed = catalog.parseHttpsUrl(da.url) orelse return false;
                        if (!validDirectArch(da, parsed.host)) return false;
                    } else {
                        if (got != null) return false;
                    }
                }
            },
        }
    }
    // Check build host capacity for both architectures.
    for (std.enums.values(Arch)) |arch| {
        _ = buildHosts(recipe, resolved, arch) catch return false;
    }
    return true;
}

fn validDirectArch(da: DirectArch, url_host: []const u8) bool {
    if (!catalog.validSha256(&da.sha256)) return false;
    if (catalog.classifyHost(url_host) != .public) return false;
    if (da.hosts.len == 0 or da.hosts.len > pkg_hosts_max) return false;
    var saw_url_host = false;
    for (da.hosts) |h| {
        if (!catalog.validHost(h)) return false;
        if (catalog.classifyHost(h) != .public) return false;
        if (std.mem.eql(u8, h, url_host)) saw_url_host = true;
    }
    return saw_url_host;
}

// ---------------------------------------------------------------------------------------------
// Build and resolve hosts
// ---------------------------------------------------------------------------------------------

/// The hosts every Nix build or resolve reaches. No vendor coding-agent host is fixed here.
pub const nix_hosts = [_][]const u8{
    "releases.nixos.org",
    "cache.nixos.org",
    "github.com",
    "codeload.github.com",
    "api.github.com",
};

/// The hosts a GitHub release is looked up at and downloaded from.
const github_hosts = [_][]const u8{
    "github.com",
    "api.github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
};

pub fn isNixHost(host: []const u8) bool {
    for (nix_hosts) |h| {
        if (std.mem.eql(u8, h, host)) return true;
    }
    return false;
}

/// One host a build reaches, paired with who asks for it (`"nix"` or a package's name).
pub const HostEntry = struct {
    host: []const u8,
    asked_by: []const u8,
};

pub const BuildHosts = struct {
    entries_buf: [build_hosts_entries_max]HostEntry = undefined,
    entries_len: usize = 0,
    unique_buf: [build_hosts_max][]const u8 = undefined,
    unique_len: usize = 0,

    pub fn slice(h: *const BuildHosts) []const []const u8 {
        return h.unique_buf[0..h.unique_len];
    }

    pub fn entries(h: *const BuildHosts) []const HostEntry {
        return h.entries_buf[0..h.entries_len];
    }

    pub fn contains(h: *const BuildHosts, host: []const u8) bool {
        for (h.slice()) |had| {
            if (std.mem.eql(u8, had, host)) return true;
        }
        return false;
    }

    pub fn add(h: *BuildHosts, host: []const u8, asked_by: []const u8) error{TooManyBuildHosts}!void {
        if (!h.contains(host)) {
            if (h.unique_len == build_hosts_max) return error.TooManyBuildHosts;
            h.unique_buf[h.unique_len] = host;
            h.unique_len += 1;
        }
        for (h.entries()) |e| {
            if (std.mem.eql(u8, e.host, host) and std.mem.eql(u8, e.asked_by, asked_by)) return;
        }
        if (h.entries_len == build_hosts_entries_max) return error.TooManyBuildHosts;
        h.entries_buf[h.entries_len] = .{ .host = host, .asked_by = asked_by };
        h.entries_len += 1;
    }
};

/// The hosts the build of `recipe` reaches for `arch`: Nix's base hosts plus every package's
/// locked download hosts (or statically known direct hosts when `resolved == null`).
pub fn buildHosts(recipe: *const Recipe, resolved: ?*const Resolved, arch: Arch) error{TooManyBuildHosts}!BuildHosts {
    var hosts: BuildHosts = .{};
    for (nix_hosts) |h| try hosts.add(h, "nix");
    if (resolved) |res| {
        for (res.packages) |*lp| {
            switch (lp.kind) {
                .nixpkgs => {
                    if (lp.nixpkgsArch(arch)) |na| {
                        for (na.downloads) |dl| {
                            if (catalog.parseHttpsUrl(dl)) |parsed| try hosts.add(parsed.host, lp.name);
                        }
                    }
                },
                .direct => {
                    if (lp.directArch(arch)) |da| {
                        for (da.hosts) |h| try hosts.add(h, lp.name);
                    }
                },
            }
        }
    } else {
        for (recipe.packages()) |*rp| {
            switch (rp.origin) {
                .nixpkgs => {},
                .github => for (github_hosts) |h| try hosts.add(h, rp.name),
                .url => {
                    if (rp.directUrl(arch)) |u| {
                        if (catalog.parseHttpsUrl(u)) |parsed| try hosts.add(parsed.host, rp.name);
                    }
                },
            }
        }
    }
    return hosts;
}

/// The hosts the isolated resolve computer needs when resolving `recipe` for both architectures.
pub fn resolveHosts(recipe: *const Recipe) error{TooManyBuildHosts}!BuildHosts {
    var hosts: BuildHosts = .{};
    for (nix_hosts) |h| try hosts.add(h, "nix");
    for (recipe.packages()) |*rp| {
        switch (rp.origin) {
            .nixpkgs => {},
            .github => for (github_hosts) |h| try hosts.add(h, rp.name),
            .url => |u| {
                for ([_]?[]const u8{ u.any, u.arm64, u.x86_64 }) |maybe| {
                    const url = maybe orelse continue;
                    if (catalog.parseHttpsUrl(url)) |parsed| try hosts.add(parsed.host, rp.name);
                }
            },
        }
    }
    return hosts;
}

// ---------------------------------------------------------------------------------------------
// The flake
// ---------------------------------------------------------------------------------------------

pub fn sriOf(buf: *[sri_len]u8, hex: []const u8) []const u8 {
    std.debug.assert(catalog.validSha256(hex));
    var raw: [32]u8 = undefined;
    for (&raw, 0..) |*out, i| out.* = (nibble(hex[i * 2]) << 4) | nibble(hex[i * 2 + 1]);
    @memcpy(buf[0..7], "sha256-");
    const written = std.base64.standard.Encoder.encode(buf[7..], &raw);
    std.debug.assert(written.len == sri_len - 7);
    return buf;
}

fn nibble(b: u8) u8 {
    return if (b <= '9') b - '0' else b - 'a' + 10;
}

fn writeAttr(w: *Writer, pkgs_var: u8, attr: []const u8) Writer.Error!void {
    std.debug.assert(catalog.validAttr(attr));
    try w.print("pkgs_{c}", .{pkgs_var});
    var names = std.mem.splitScalar(u8, attr, '.');
    while (names.next()) |name| try w.print(".\"{s}\"", .{name});
}

fn writeDirectPackage(w: *Writer, rp: *const toml.Package, lp: *const ResolvedPackage, arch: Arch) Writer.Error!void {
    const da = lp.directArch(arch) orelse {
        try w.print("          (throw \"the lock holds no {s} for {s}\")\n", .{ rp.name, arch.name() });
        return;
    };
    var sri_buf: [sri_len]u8 = undefined;
    const fmt = catalog.formatOfUrl(da.url);
    const bin_path = rp.binPath();
    const cmd = rp.commandName();
    const tools: []const u8 = switch (fmt) {
        .binary => "",
        .tar_gz => "          nativeBuildInputs = [ pkgs_a.gnutar pkgs_a.gzip ];\n",
        .tar_xz => "          nativeBuildInputs = [ pkgs_a.gnutar pkgs_a.xz ];\n",
        .tar_zst => "          nativeBuildInputs = [ pkgs_a.gnutar pkgs_a.zstd ];\n",
        .zip => "          nativeBuildInputs = [ pkgs_a.unzip ];\n",
    };
    try w.print(
        \\          (pkgs_a.runCommand "{s}-{s}" {{
        \\            src = pkgs_a.fetchurl {{
        \\              url = "{s}";
        \\              hash = "{s}";
        \\            }};
        \\{s}          }} ''
        \\
    , .{ rp.name, lp.version, da.url, sriOf(&sri_buf, &da.sha256), tools });

    switch (fmt) {
        .binary => try w.print(
            \\            install -D -m 0755 "$src" "$out/bin/{s}"
            \\
        , .{cmd}),
        .tar_gz, .tar_xz, .tar_zst, .zip => {
            try w.print(
                \\            mkdir -p "$out/libexec/{s}" "$out/bin"
                \\
            , .{rp.name});
            const unpack: []const u8 = switch (fmt) {
                .tar_gz => "tar -xzf",
                .tar_xz => "tar -xJf",
                .tar_zst => "tar --zstd -xf",
                .zip, .binary => "",
            };
            if (fmt == .zip) {
                try w.print("            unzip -q \"$src\" -d \"$out/libexec/{s}\"\n", .{rp.name});
            } else {
                try w.print("            {s} \"$src\" -C \"$out/libexec/{s}\"\n", .{ unpack, rp.name });
            }
            // Locate the executable in the unpacked directory (at root, inside a single
            // top-level folder, or — when bin was not explicitly overridden — as the sole
            // regular file in the archive, e.g. `codex-aarch64-unknown-linux-musl`). Check it
            // is a regular file (never a symlink) and link it under `$out/bin/<cmd>`.
            try w.print(
                \\            root="$out/libexec/{[name]s}"
                \\            target="$root/{[bin]s}"
                \\            if [ ! -e "$target" ]; then
                \\              for sub in "$root"/*; do
                \\                if [ -d "$sub" ] && [ -e "$sub/{[bin]s}" ]; then
                \\                  target="$sub/{[bin]s}"
                \\                  break
                \\                fi
                \\              done
                \\            fi
                \\
            , .{ .name = rp.name, .bin = bin_path });
            const has_explicit_bin = switch (rp.origin) {
                .nixpkgs => false,
                .github => |g| g.bin != null,
                .url => |u| u.bin != null,
            };
            if (!has_explicit_bin) {
                try w.writeAll(
                    \\            if [ ! -e "$target" ]; then
                    \\              only=""
                    \\              count=0
                    \\              for f in "$root"/*; do
                    \\                if [ -f "$f" ] && [ ! -L "$f" ]; then
                    \\                  only="$f"
                    \\                  count=$((count + 1))
                    \\                fi
                    \\              done
                    \\              if [ "$count" -eq 1 ]; then
                    \\                target="$only"
                    \\              fi
                    \\            fi
                    \\
                );
            }
            try w.print(
                \\            [ -f "$target" ] && [ ! -L "$target" ] || {{ echo "missing executable {[bin]s} in {[name]s}" >&2; exit 1; }}
                \\            chmod 0755 "$target"
                \\            ln -s "$target" "$out/bin/{[cmd]s}"
                \\
            , .{ .name = rp.name, .bin = bin_path, .cmd = cmd });
        },
    }
    try w.writeAll("          '')\n");
}

/// Writes the flake of `recipe` at `resolved`.
pub fn writeFlake(w: *Writer, recipe: *const Recipe, resolved: *const Resolved) Writer.Error!void {
    std.debug.assert(resolved.nixpkgs.len > 0);
    std.debug.assert(resolved.packages.len == recipe.packages().len);
    try w.writeAll(
        \\# Made by Ravine from a recipe and its lock: change the recipe, never this file.
        \\{
        \\  description = "A Ravine recipe";
        \\
        \\
    );
    for (resolved.nixpkgs, 0..) |*c, idx| {
        const id = NixpkgsCommit.idByte(idx);
        try w.print("  inputs.nixpkgs_{c}.url = \"github:NixOS/nixpkgs/{s}?narHash={s}\";\n", .{ id, &c.rev, &c.nar_hash });
    }
    try w.writeAll("\n  outputs = { self");
    for (0..resolved.nixpkgs.len) |idx| {
        try w.print(", nixpkgs_{c}", .{NixpkgsCommit.idByte(idx)});
    }
    try w.writeAll(" }:\n    {\n");

    for (std.enums.values(Arch)) |arch| {
        try w.print("      packages.\"{s}\".default =\n        let\n", .{arch.nixSystem()});
        for (0..resolved.nixpkgs.len) |idx| {
            const id = NixpkgsCommit.idByte(idx);
            // Collect unfree packages locked on this commit.
            var unfree_count: usize = 0;
            for (resolved.packages) |*lp| {
                switch (lp.kind) {
                    .nixpkgs => |n| if (n.nixpkgs_index == idx and n.unfree) {
                        unfree_count += 1;
                    },
                    .direct => {},
                }
            }
            if (unfree_count == 0) {
                try w.print("          pkgs_{c} = nixpkgs_{c}.legacyPackages.\"{s}\";\n", .{ id, id, arch.nixSystem() });
            } else {
                try w.print(
                    \\          pkgs_{c} = import nixpkgs_{c} {{
                    \\            system = "{s}";
                    \\            config.allowUnfreePredicate = pkg: builtins.elem (nixpkgs_{c}.lib.getName pkg) [
                , .{ id, id, arch.nixSystem(), id });
                var emitted: [256][]const u8 = undefined;
                var emitted_len: usize = 0;
                for (resolved.packages) |*lp| {
                    switch (lp.kind) {
                        .nixpkgs => |n| if (n.nixpkgs_index == idx and n.unfree) {
                            const names: []const []const u8 = if (n.unfree_names.len != 0) n.unfree_names else &.{lp.name};
                            for (names) |uname| {
                                var seen = false;
                                for (emitted[0..emitted_len]) |had| {
                                    if (std.mem.eql(u8, had, uname)) {
                                        seen = true;
                                        break;
                                    }
                                }
                                if (seen) continue;
                                if (emitted_len < emitted.len) {
                                    emitted[emitted_len] = uname;
                                    emitted_len += 1;
                                }
                                try w.print(" \"{s}\"", .{uname});
                            }
                        },
                        .direct => {},
                    }
                }
                try w.writeAll(" ];\n          };\n");
            }
        }
        try w.writeAll(
            \\        in
            \\        pkgs_a.symlinkJoin {
            \\          name = "ravine-recipe";
            \\          paths = [
            \\
        );
        for (recipe.packages(), resolved.packages) |*rp, *lp| {
            switch (lp.kind) {
                .nixpkgs => |n| {
                    if (lp.nixpkgsArch(arch) == null) {
                        try w.print("            (throw \"the lock holds no {s} for {s}\")\n", .{ rp.name, arch.name() });
                    } else {
                        try w.writeAll("            ");
                        try writeAttr(w, NixpkgsCommit.idByte(n.nixpkgs_index), rp.name);
                        try w.writeAll("\n");
                    }
                },
                .direct => try writeDirectPackage(w, rp, lp, arch),
            }
        }
        try w.writeAll(
            \\          ];
            \\        };
            \\
        );
    }
    try w.writeAll("    };\n}\n");
}

pub fn flakeAlloc(gpa: std.mem.Allocator, recipe: *const Recipe, resolved: *const Resolved) error{OutOfMemory}![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeFlake(&aw.writer, recipe, resolved) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------------------------------------
// The lock (`lock_version = 2`)
// ---------------------------------------------------------------------------------------------

const hash_domain = "ravine recipe lock v2\n";

fn hexOf(digest: [Sha256.digest_length]u8) [hash_hex_len]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

fn writeLockBody(jw: *std.json.Stringify, recipe: *const Recipe, resolved: *const Resolved, recipe_sha256: []const u8) Writer.Error!void {
    try jw.objectField("lock_version");
    try jw.write(lock_version);
    try jw.objectField("system");
    try jw.write(recipe.system.name());
    try jw.objectField("nix_version");
    try jw.write(resolved.nix_version);

    try jw.objectField("nixpkgs");
    try jw.beginArray();
    for (resolved.nixpkgs, 0..) |*c, idx| {
        const id_str = [1]u8{NixpkgsCommit.idByte(idx)};
        try jw.write(.{
            .id = @as([]const u8, &id_str),
            .branch = nixpkgs_branch,
            .rev = @as([]const u8, &c.rev),
            .nar_hash = @as([]const u8, &c.nar_hash),
        });
    }
    try jw.endArray();

    try jw.objectField("packages");
    try jw.beginArray();
    for (recipe.packages(), resolved.packages) |*rp, *lp| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(rp.name);
        try jw.objectField("origin");
        try jw.write(switch (rp.origin) {
            .nixpkgs => "nixpkgs",
            .github => "github",
            .url => "url",
        });
        switch (rp.origin) {
            .github => |g| {
                try jw.objectField("repo");
                try jw.write(g.repo);
            },
            .nixpkgs, .url => {},
        }
        try jw.objectField("asks");
        try jw.write(rp.asks);
        try jw.objectField("version");
        try jw.write(lp.version);
        switch (lp.kind) {
            .nixpkgs => |n| {
                const id_str = [1]u8{NixpkgsCommit.idByte(n.nixpkgs_index)};
                try jw.objectField("nixpkgs");
                try jw.write(&id_str);
                try jw.objectField("licence");
                try jw.write(if (n.unfree) "unfree" else "free");
                if (n.unfree_names.len != 0) {
                    try jw.objectField("unfree_names");
                    try jw.write(n.unfree_names);
                }
                for (std.enums.values(Arch)) |arch| {
                    const na = lp.nixpkgsArch(arch) orelse continue;
                    try jw.objectField(arch.name());
                    try jw.beginObject();
                    try jw.objectField("prebuilt");
                    try jw.write(na.prebuilt);
                    if (na.downloads.len != 0) {
                        try jw.objectField("downloads");
                        try jw.write(na.downloads);
                    }
                    try jw.endObject();
                }
            },
            .direct => {
                try jw.objectField("bin");
                try jw.write(rp.binPath());
                for (std.enums.values(Arch)) |arch| {
                    const da = lp.directArch(arch) orelse continue;
                    try jw.objectField(arch.name());
                    try jw.write(.{ .url = da.url, .sha256 = @as([]const u8, &da.sha256), .hosts = da.hosts });
                }
            },
        }
        try jw.endObject();
    }
    try jw.endArray();

    try jw.objectField("recipe_sha256");
    try jw.write(recipe_sha256);
}

fn writeLock(w: *Writer, recipe: *const Recipe, resolved: *const Resolved, recipe_sha256: []const u8, content_hash: ?[]const u8) Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try writeLockBody(&jw, recipe, resolved, recipe_sha256);
    if (content_hash) |hash| {
        try jw.objectField("content_hash");
        try jw.write(hash);
    }
    try jw.endObject();
    try w.writeAll("\n");
}

/// A recipe's lock: its canonical JSON text, and the hashes over recipe and lock.
pub const Lock = struct {
    text: []u8,
    recipe_sha256: [hash_hex_len]u8,
    content_hash: [hash_hex_len]u8,

    pub fn deinit(l: *Lock, gpa: std.mem.Allocator) void {
        gpa.free(l.text);
        l.* = undefined;
    }
};

/// Makes the canonical v2 lock of `recipe` at `resolved`.
pub fn lockAlloc(gpa: std.mem.Allocator, recipe: *const Recipe, resolved: *const Resolved) error{OutOfMemory}!Lock {
    std.debug.assert(resolved.nixpkgs.len > 0);
    std.debug.assert(resolved.packages.len == recipe.packages().len);
    const canonical = try toml.canonicalAlloc(gpa, recipe);
    defer gpa.free(canonical);
    var recipe_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(canonical, &recipe_digest, .{});
    const recipe_sha256 = hexOf(recipe_digest);

    var body: Writer.Allocating = .init(gpa);
    defer body.deinit();
    writeLock(&body.writer, recipe, resolved, &recipe_sha256, null) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };

    var hasher = Sha256.init(.{});
    hasher.update(hash_domain);
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, canonical.len, .little);
    hasher.update(&len_buf);
    hasher.update(canonical);
    hasher.update(body.written());
    const content_hash = hexOf(hasher.finalResult());

    var full: Writer.Allocating = .init(gpa);
    defer full.deinit();
    writeLock(&full.writer, recipe, resolved, &recipe_sha256, &content_hash) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return .{ .text = try full.toOwnedSlice(), .recipe_sha256 = recipe_sha256, .content_hash = content_hash };
}

pub const VerifyError = error{
    TooLarge,
    BadLock,
    /// The lock is of a form an earlier Ravine wrote and this one does not read (`olderForm`).
    Older,
    LockMismatch,
    OutOfMemory,
};

/// What a verified v2 lock yields.
pub const Verified = struct {
    resolved: OwnedResolved,
    pin: Pin,
    content_hash: [hash_hex_len]u8,

    pub fn deinit(v: *Verified) void {
        v.resolved.deinit();
        v.* = undefined;
    }
};

/// A string of a lock. `std.json` would read a `[]const u8` from a list of numbers too, and a number
/// into an integer's type through `f128`'s helpers, which `libravine_client.a` has none of.
const Text = struct {
    bytes: []const u8,

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!Text {
        return switch (try std.json.innerParse(std.json.Value, a, source, options)) {
            .string => |bytes| .{ .bytes = bytes },
            .null, .bool, .integer, .float, .number_string, .array, .object => error.UnexpectedToken,
        };
    }

    fn dupeAll(a: std.mem.Allocator, texts: []const Text) error{OutOfMemory}![]const []const u8 {
        const out = try a.alloc([]const u8, texts.len);
        for (texts, out) |text, *dst| dst.* = try a.dupe(u8, text.bytes);
        return out;
    }
};

/// The number a `lock_version` is, if it is one.
fn formOf(version: std.json.Value) ?i64 {
    return switch (version) {
        .integer => |form| form,
        .null, .bool, .float, .number_string, .string, .array, .object => null,
    };
}

/// Whether `lock_text` says that it is a lock of an earlier form than `lock_version`: whole, as far
/// as it says, and not read here. Its recipe may be one this Ravine does not read either.
pub fn olderForm(gpa: std.mem.Allocator, lock_text: []const u8) error{OutOfMemory}!bool {
    const Form = struct { lock_version: std.json.Value };
    const parsed = std.json.parseFromSlice(Form, gpa, lock_text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // It says no form: `verifyLock` says what is wrong with it.
        else => return false,
    };
    defer parsed.deinit();
    const form = formOf(parsed.value.lock_version) orelse return false;
    return form >= 1 and form < lock_version;
}

/// Holds `lock_text` to `recipe`: parses only the resolved facts, checks every form, pin,
/// origin, URL and host against `recipe`, re-derives the canonical v2 lock, and requires byte-
/// for-byte equality. Refuses v1 locks and any tampered or extra field.
pub fn verifyLock(gpa: std.mem.Allocator, recipe: *const Recipe, lock_text: []const u8) VerifyError!Verified {
    if (lock_text.len > lock_max) return error.TooLarge;
    if (try olderForm(gpa, lock_text)) return error.Older;

    const CommitJson = struct {
        id: Text,
        branch: Text,
        rev: Text,
        nar_hash: Text,
    };
    const ArchJson = struct {
        prebuilt: ?bool = null,
        downloads: ?[]const Text = null,
        url: ?Text = null,
        sha256: ?Text = null,
        hosts: ?[]const Text = null,
    };
    const PkgJson = struct {
        name: Text,
        origin: Text,
        repo: ?Text = null,
        asks: Text,
        version: Text,
        nixpkgs: ?Text = null,
        licence: ?Text = null,
        unfree_names: ?[]const Text = null,
        bin: ?Text = null,
        arm64: ?ArchJson = null,
        x86_64: ?ArchJson = null,
    };
    const LockJson = struct {
        lock_version: std.json.Value,
        system: Text,
        nix_version: Text,
        nixpkgs: []const CommitJson,
        packages: []const PkgJson,
        recipe_sha256: Text,
        content_hash: Text,
    };

    const parsed = std.json.parseFromSlice(LockJson, gpa, lock_text, .{ .ignore_unknown_fields = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadLock,
    };
    defer parsed.deinit();
    const doc = parsed.value;
    if (formOf(doc.lock_version) != lock_version) return error.BadLock;
    if (!std.mem.eql(u8, doc.system.bytes, recipe.system.name())) return error.LockMismatch;
    if (!validNixVersion(doc.nix_version.bytes)) return error.BadLock;
    if (doc.nixpkgs.len == 0 or doc.nixpkgs.len > nixpkgs_max) return error.BadLock;
    if (doc.packages.len != recipe.packages().len) return error.LockMismatch;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();

    const commits = try a.alloc(NixpkgsCommit, doc.nixpkgs.len);
    for (doc.nixpkgs, commits, 0..) |cj, *dst, idx| {
        const want_id = [1]u8{NixpkgsCommit.idByte(idx)};
        if (!std.mem.eql(u8, cj.id.bytes, &want_id)) return error.BadLock;
        if (!std.mem.eql(u8, cj.branch.bytes, nixpkgs_branch)) return error.BadLock;
        dst.* = NixpkgsCommit.init(cj.rev.bytes, cj.nar_hash.bytes) orelse return error.BadLock;
    }

    const pkgs = try a.alloc(ResolvedPackage, doc.packages.len);
    for (recipe.packages(), doc.packages, pkgs) |*rp, pj, *dst| {
        if (!std.mem.eql(u8, pj.name.bytes, rp.name)) return error.LockMismatch;
        if (!std.mem.eql(u8, pj.asks.bytes, rp.asks)) return error.LockMismatch;
        dst.name = try a.dupe(u8, pj.name.bytes);
        dst.version = try a.dupe(u8, pj.version.bytes);
        dst.asked = .{
            .exact = rp.asks.len != 0 and !rp.isLatest(),
            .rev = switch (rp.origin) {
                .nixpkgs => |n| n.rev != null,
                .github, .url => false,
            },
            .asset = switch (rp.origin) {
                .github => |g| g.asset != null,
                .nixpkgs, .url => false,
            },
        };

        switch (rp.origin) {
            .nixpkgs => {
                if (!std.mem.eql(u8, pj.origin.bytes, "nixpkgs")) return error.LockMismatch;
                if (pj.repo != null or pj.bin != null) return error.BadLock;
                const id_text = (pj.nixpkgs orelse return error.BadLock).bytes;
                if (id_text.len != 1 or id_text[0] < 'a') return error.BadLock;
                const idx = id_text[0] - 'a';
                if (idx >= commits.len) return error.BadLock;
                const lic = (pj.licence orelse return error.BadLock).bytes;
                const unfree = if (std.mem.eql(u8, lic, "unfree")) true else if (std.mem.eql(u8, lic, "free")) false else return error.BadLock;
                const raw_un = pj.unfree_names orelse &.{};
                if (raw_un.len > pkg_unfree_names_max) return error.BadLock;
                dst.kind = .{ .nixpkgs = .{
                    .nixpkgs_index = idx,
                    .unfree = unfree,
                    .unfree_names = try Text.dupeAll(a, raw_un),
                    .arm64 = if (pj.arm64) |aj| (try parseNixpkgsArchJson(a, aj)) else null,
                    .x86_64 = if (pj.x86_64) |aj| (try parseNixpkgsArchJson(a, aj)) else null,
                } };
            },
            .github, .url => {
                const repo: ?[]const u8 = switch (rp.origin) {
                    .github => |g| g.repo,
                    .nixpkgs, .url => null,
                };
                if (!std.mem.eql(u8, pj.origin.bytes, if (repo == null) "url" else "github")) return error.LockMismatch;
                if (pj.nixpkgs != null or pj.licence != null or pj.unfree_names != null) return error.BadLock;
                if (repo) |want| {
                    const got = (pj.repo orelse return error.BadLock).bytes;
                    if (!std.mem.eql(u8, got, want)) return error.LockMismatch;
                } else if (pj.repo != null) return error.BadLock;
                const bin = (pj.bin orelse return error.BadLock).bytes;
                if (!std.mem.eql(u8, bin, rp.binPath())) return error.LockMismatch;
                dst.kind = .{ .direct = .{
                    .arm64 = if (pj.arm64) |aj| (try parseDirectArchJson(a, aj)) else null,
                    .x86_64 = if (pj.x86_64) |aj| (try parseDirectArchJson(a, aj)) else null,
                } };
            },
        }
    }

    const nix_ver = try a.dupe(u8, doc.nix_version.bytes);
    const resolved: Resolved = .{ .nix_version = nix_ver, .nixpkgs = commits, .packages = pkgs };
    if (!validateResolved(recipe, &resolved)) return error.LockMismatch;

    var lock = try lockAlloc(gpa, recipe, &resolved);
    defer lock.deinit(gpa);
    if (!std.mem.eql(u8, lock.text, lock_text)) return error.LockMismatch;

    const pin = resolved.primaryPin() orelse return error.BadLock;
    return .{
        .resolved = .{ .arena = arena_state, .value = resolved },
        .pin = pin,
        .content_hash = lock.content_hash,
    };
}

fn parseNixpkgsArchJson(a: std.mem.Allocator, aj: anytype) VerifyError!NixpkgsArch {
    if (aj.url != null or aj.sha256 != null or aj.hosts != null) return error.BadLock;
    const prebuilt = aj.prebuilt orelse return error.BadLock;
    const raw_dls = aj.downloads orelse &.{};
    if (raw_dls.len > pkg_downloads_max) return error.BadLock;
    return .{ .prebuilt = prebuilt, .downloads = try Text.dupeAll(a, raw_dls) };
}

fn parseDirectArchJson(a: std.mem.Allocator, aj: anytype) VerifyError!DirectArch {
    if (aj.prebuilt != null or aj.downloads != null) return error.BadLock;
    const url = (aj.url orelse return error.BadLock).bytes;
    const sha = (aj.sha256 orelse return error.BadLock).bytes;
    if (!catalog.validSha256(sha)) return error.BadLock;
    const raw_hosts = aj.hosts orelse return error.BadLock;
    if (raw_hosts.len == 0 or raw_hosts.len > pkg_hosts_max) return error.BadLock;
    return .{ .url = try a.dupe(u8, url), .sha256 = sha[0..hash_hex_len].*, .hosts = try Text.dupeAll(a, raw_hosts) };
}

// ---------------------------------------------------------------------------------------------
// The build script
// ---------------------------------------------------------------------------------------------

/// Where the build keeps its files in the build computer, and what it leaves there.
pub const guest_dir = "/var/lib/ravine/recipe";
/// The profile that holds what the recipe added.
pub const guest_profile = "/nix/var/nix/profiles/ravine";
/// What puts `~/.local/bin` and the profile on the `PATH` of login shells.
pub const guest_profile_script = "/etc/profile.d/ravine-recipe.sh";
/// What a build removes, so that no two computers made from its disk are the same computer.
pub const identity_files = [_][]const u8{
    "/var/lib/dbus/machine-id",
    "/etc/ssh/ssh_host_ed25519_key",
    "/etc/ssh/ssh_host_ed25519_key.pub",
    "/etc/ssh/ssh_host_ecdsa_key",
    "/etc/ssh/ssh_host_ecdsa_key.pub",
    "/etc/ssh/ssh_host_rsa_key",
    "/etc/ssh/ssh_host_rsa_key.pub",
    "/var/lib/systemd/random-seed",
};

pub const marker_max = guest_dir.len + "/built-".len + hash_hex_len;

pub fn markerPath(buf: *[marker_max]u8, content_hash: *const [hash_hex_len]u8) []const u8 {
    const prefix = guest_dir ++ "/built-";
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..], content_hash);
    return buf;
}

const flake_end = "RAVINE_FLAKE_END";

/// Writes the two stages with which a script gets Nix `version` in a blank computer: it waits for
/// the network, then installs Nix for one user, and leaves its path in `$nix`. The script has set
/// `$dir`, and `say` and `$stage` say where it failed.
pub fn writeNixInstall(w: *Writer, version: []const u8) Writer.Error!void {
    try w.print(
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
        \\# A server that goes silent is given up: every curl from here on reads this, and none of a
        \\# computer made from this disk does.
        \\printf 'connect-timeout = 20\nspeed-limit = 1\nspeed-time = 60\n' > "$dir/.curlrc"
        \\export CURL_HOME="$dir"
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
        \\  # Nix run by root alone builds as root: there is no group of build users to hand a build to.
        \\  printf '%s\n' 'build-users-group =' > /etc/nix/nix.conf
        \\  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
        \\    --output "$dir/nix-install" "https://releases.nixos.org/nix/nix-{[v]s}/install"
        \\  sh "$dir/nix-install" --no-daemon
        \\  rm -f "$dir/nix-install"
        \\fi
        \\nix=$(find_nix) || {{ say "Nix {[v]s} is not installed"; exit 1; }}
        \\
        \\
    , .{ .v = version });
}

pub const ScriptError = Writer.Error || error{
    /// `holdsCommits` does not know this version of Nix.
    UntrustedNix,
    FlakeEndsScript,
};

/// Writes the script that builds `flake` in the build computer, for the lock whose hash is
/// `content_hash`. It runs as root, once, and holds no secret and reads none.
pub fn writeBuildScript(w: *Writer, flake: []const u8, nix_version: []const u8, content_hash: *const [hash_hex_len]u8) ScriptError!void {
    if (!holdsCommits(nix_version)) return error.UntrustedNix;
    if (std.mem.indexOf(u8, flake, flake_end) != null) return error.FlakeEndsScript;
    try w.print(
        \\#!/bin/sh
        \\# Made by Ravine from a recipe. It runs once, as root, in the blank computer made to build
        \\# that recipe, and reaches only the hosts the build is allowed. It installs Nix for one
        \\# user, builds the recipe's flake evaluated pure, sets the profile and puts ~/.local/bin
        \\# ahead of it on PATH, removes what would make two computers the same computer, and powers
        \\# off. A step that fails ends it: no marker is left, and the disk is not kept.
        \\set -eu
        \\umask 022
        \\export HOME=/root USER=root LC_ALL=C
        \\
        \\dir={[dir]s}
        \\stage='start'
        \\say() {{ printf 'ravine-recipe: %s\n' "$*"; }}
        \\finish() {{
        \\  status=$?
        \\  trap - EXIT
        \\  if [ "$status" -ne 0 ]; then
        \\    say "failed at stage $stage (exit $status)"
        \\    rm -f "$dir"/built-*
        \\  fi
        \\  sync
        \\  systemctl poweroff || poweroff || true
        \\  exit "$status"
        \\}}
        \\trap finish EXIT
        \\
        \\[ "$(id -u)" -eq 0 ] || {{ say "this runs as root"; exit 1; }}
        \\mkdir -p "$dir/flake"
        \\cd "$dir"
        \\rm -f "$dir"/built-*
        \\
        \\stage='disk'
        \\# The disk is as large as the recipe asks, and its file system as large as the base
        \\# system's: it grows now, for the build, and at each start of a computer given a disk
        \\# larger still.
        \\systemctl start systemd-growfs-root.service
        \\systemctl --no-reload add-wants local-fs.target systemd-growfs-root.service
        \\
        \\stage='flake'
        \\cat > "$dir/flake/flake.nix" <<'{[end]s}'
        \\
    , .{ .dir = guest_dir, .end = flake_end });
    try w.writeAll(flake);
    if (flake.len == 0 or flake[flake.len - 1] != '\n') try w.writeAll("\n");
    try w.writeAll(flake_end ++ "\n");
    try writeNixInstall(w, nix_version);
    try w.print(
        \\stage='nix-build'
        \\say "building the recipe"
        \\out=$("$nix" build --extra-experimental-features 'nix-command flakes' --pure-eval \
        \\  --no-write-lock-file --no-link --print-out-paths "path:$dir/flake#default")
        \\[ -n "$out" ] && [ -e "$out" ] || {{ say "Nix built nothing"; exit 1; }}
        \\
        \\stage='profile'
        \\"${{nix%/nix}}/nix-env" --profile {[profile]s} --set "$out"
        \\cat > {[profile_script]s} <<'RAVINE_PROFILE_END'
        \\# Made by Ravine: what the computer's recipe added.
        \\# ~/.local/bin precedes the recipe profile so intentional local installs win (`computer-keeps-its-lock`).
        \\case ":$PATH:" in
        \\  *":$HOME/.local/bin:{[profile]s}/bin:"*) ;;
        \\  *) export PATH="$HOME/.local/bin:{[profile]s}/bin:$PATH" ;;
        \\esac
        \\RAVINE_PROFILE_END
        \\chmod 0644 {[profile_script]s}
        \\if [ -f /etc/profile.d/ravine.sh ] && ! grep -q '{[profile_script]s}' /etc/profile.d/ravine.sh; then
        \\  printf '\n[ -r {[profile_script]s} ] && . {[profile_script]s}\n' >> /etc/profile.d/ravine.sh
        \\fi
        \\
        \\stage='identity'
        \\# The seed is saved now, by its own unit, so that powering off does not write it again.
        \\systemctl stop systemd-random-seed.service 2>/dev/null || true
        \\: > /etc/machine-id
        \\rm -f /var/lib/dbus/machine-id
        \\rm -f /etc/ssh/ssh_host_*
        \\rm -f /var/lib/systemd/random-seed
        \\
        \\stage='marker'
        \\printf '%s\n' '{[hash]s}' > "$dir/built-{[hash]s}"
        \\say "built {[hash]s}"
        \\
    , .{ .profile = guest_profile, .profile_script = guest_profile_script, .hash = content_hash });
}

pub fn buildScriptAlloc(gpa: std.mem.Allocator, flake: []const u8, nix_version: []const u8, content_hash: *const [hash_hex_len]u8) (error{ OutOfMemory, FlakeEndsScript, UntrustedNix })![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeBuildScript(&aw.writer, flake, nix_version, content_hash) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.FlakeEndsScript => return error.FlakeEndsScript,
        error.UntrustedNix => return error.UntrustedNix,
    };
    return aw.toOwnedSlice();
}
