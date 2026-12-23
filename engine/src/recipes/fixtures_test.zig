//! What the tests of the recipes share: recipes written out, commits, hashes, resolved locks,
//! and a folder of the real disk removed when its test ends. Holds no test of its own.

const std = @import("std");
const nix = @import("nix.zig");
const toml = @import("toml.zig");
const catalog = @import("catalog.zig");

/// `text` written `n` times.
pub fn repeat(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    const made = comptime blk: {
        var out: [text.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        break :blk out;
    };
    return &made;
}

pub const sha_a = repeat("a1", 32);
pub const sha_b = repeat("b2", 32);
pub const sha_c = repeat("c3", 32);
pub const sha_d = repeat("d4", 32);

pub const rev_a = repeat("0123456789abcdef0123", 2);
pub const rev_b = repeat("fedcba9876543210fedc", 2);
pub const nar_a = "sha256-" ++ repeat("A", 43) ++ "=";
pub const nar_b = "sha256-" ++ repeat("B", 43) ++ "=";

pub const commit_a: nix.NixpkgsCommit = nix.NixpkgsCommit.init(rev_a, nar_a).?;
pub const commit_b: nix.NixpkgsCommit = nix.NixpkgsCommit.init(rev_b, nar_b).?;

/// A recipe, and the lock that v0.1.0-preview.1 made of it, byte for byte.
pub const older_recipe = "system = \"ubuntu-26.04\"\n\n[packages]\nripgrep = \"latest\"\n";
pub const older_lock =
    \\{
    \\  "lock_version": 1,
    \\  "system": "ubuntu-26.04",
    \\  "nix_version": "2.31.3",
    \\  "nixpkgs_rev": "b6018f87da91d19d0ab4cf979885689b469cdd41",
    \\  "packages": [
    \\    {
    \\      "name": "ripgrep",
    \\      "version": "latest",
    \\      "attr": "ripgrep"
    \\    }
    \\  ],
    \\  "agents": [],
    \\  "recipe_sha256": "c92ce714a4976fd92c1698061bd769b9eb857fae0808ef5b79edbb18d55f7df1",
    \\  "content_hash": "0c6088cab7311109a14a4948aa6a52c4ef639ee9a15389b8edf33a38bd1234be"
    \\}
    \\
;

/// A recipe exercising every supported path: free nixpkgs (latest + pinned), unfree nixpkgs,
/// direct GitHub release, computer bounds, allowed hosts and required secrets.
pub const full =
    \\# A development computer.
    \\system = "ubuntu-26.04"
    \\
    \\[packages]
    \\zig_0_17 = "latest"
    \\nodejs_26 = "latest"
    \\lychee = "0.24.2"
    \\claude-code = "latest"
    \\antigravity-cli = "latest"
    \\codex = "github:openai/codex"
    \\
    \\[computer]
    \\cpus = 4
    \\memory = "8G"
    \\disk = "20G"
    \\
    \\[rules]
    \\allow = ["api.anthropic.com", "github.com"]
    \\
    \\[secrets]
    \\require = ["GITHUB_TOKEN"]
    \\
;

/// The smallest recipe: a system and nothing added to it.
pub const bare = "system = \"ubuntu-26.04\"\n";

/// A recipe of two free nixpkgs packages alone.
pub const packages_only =
    \\system = "ubuntu-26.04"
    \\
    \\[packages]
    \\git = "latest"
    \\jq = "latest"
    \\
;

const agy_arm64_downloads = [_][]const u8{"https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.29-6487878381993984/linux-arm/cli_linux_arm64.tar.gz"};
const agy_x86_downloads = [_][]const u8{"https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.29-6487878381993984/linux-x64/cli_linux_x64.tar.gz"};
const claude_arm64_downloads = [_][]const u8{"https://downloads.claude.ai/claude-code-releases/2.1.337/linux-arm64/claude.zst"};
const claude_x86_downloads = [_][]const u8{"https://downloads.claude.ai/claude-code-releases/2.1.337/linux-x64/claude.zst"};
const codex_hosts = [_][]const u8{ "github.com", "release-assets.githubusercontent.com" };

const commits_only_a = [_]nix.NixpkgsCommit{commit_a};

/// Resolved facts matching `full` (packages sorted alphabetically: antigravity-cli, claude-code,
/// codex, lychee, nodejs_26, zig_0_17).
pub const full_resolved: nix.Resolved = .{
    .nix_version = nix.default_nix_version,
    .nixpkgs = &commits_only_a,
    .packages = &[_]nix.ResolvedPackage{
        .{
            .name = "antigravity-cli",
            .version = "1.5.29",
            .kind = .{ .nixpkgs = .{
                .nixpkgs_index = 0,
                .unfree = true,
                .arm64 = .{ .prebuilt = false, .downloads = &agy_arm64_downloads },
                .x86_64 = .{ .prebuilt = false, .downloads = &agy_x86_downloads },
            } },
        },
        .{
            .name = "claude-code",
            .version = "2.1.337",
            .kind = .{ .nixpkgs = .{
                .nixpkgs_index = 0,
                .unfree = true,
                .arm64 = .{ .prebuilt = false, .downloads = &claude_arm64_downloads },
                .x86_64 = .{ .prebuilt = false, .downloads = &claude_x86_downloads },
            } },
        },
        .{
            .name = "codex",
            .version = "0.177.4",
            .kind = .{ .direct = .{
                .arm64 = .{
                    .url = "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-aarch64-unknown-linux-musl.tar.gz",
                    .sha256 = sha_b.*,
                    .hosts = &codex_hosts,
                },
                .x86_64 = .{
                    .url = "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-x86_64-unknown-linux-musl.tar.gz",
                    .sha256 = sha_a.*,
                    .hosts = &codex_hosts,
                },
            } },
        },
        .{
            .name = "lychee",
            .version = "0.24.2",
            .kind = .{ .nixpkgs = .{
                .nixpkgs_index = 0,
                .unfree = false,
                .arm64 = .{ .prebuilt = true },
                .x86_64 = .{ .prebuilt = true },
            } },
        },
        .{
            .name = "nodejs_26",
            .version = "26.14.0",
            .kind = .{ .nixpkgs = .{
                .nixpkgs_index = 0,
                .unfree = false,
                .arm64 = .{ .prebuilt = true },
                .x86_64 = .{ .prebuilt = true },
            } },
        },
        .{
            .name = "zig_0_17",
            .version = "0.17.1",
            .kind = .{ .nixpkgs = .{
                .nixpkgs_index = 0,
                .unfree = false,
                .arm64 = .{ .prebuilt = true },
                .x86_64 = .{ .prebuilt = true },
            } },
        },
    },
};

pub const bare_resolved: nix.Resolved = .{
    .nix_version = nix.default_nix_version,
    .nixpkgs = &commits_only_a,
    .packages = &.{},
};

pub const packages_only_resolved: nix.Resolved = .{
    .nix_version = nix.default_nix_version,
    .nixpkgs = &commits_only_a,
    .packages = &[_]nix.ResolvedPackage{
        .{
            .name = "git",
            .version = "2.49.0",
            .kind = .{ .nixpkgs = .{ .nixpkgs_index = 0, .unfree = false, .arm64 = .{ .prebuilt = true }, .x86_64 = .{ .prebuilt = true } } },
        },
        .{
            .name = "jq",
            .version = "1.7.1",
            .kind = .{ .nixpkgs = .{ .nixpkgs_index = 0, .unfree = false, .arm64 = .{ .prebuilt = true }, .x86_64 = .{ .prebuilt = true } } },
        },
    },
};

/// Synthesizes a valid `nix.OwnedResolved` for any parsed `recipe` at `commit`, for tests that
/// do not need bespoke resolved values.
pub fn resolveRecipe(gpa: std.mem.Allocator, recipe: *const toml.Recipe, commit: nix.NixpkgsCommit) !nix.OwnedResolved {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();
    const commits = try a.dupe(nix.NixpkgsCommit, &.{commit});
    const pkgs = try a.alloc(nix.ResolvedPackage, recipe.packages().len);
    for (recipe.packages(), pkgs) |*rp, *dst| {
        const ver = if (rp.asks.len == 0) "direct" else if (rp.isLatest()) "1.0.0" else rp.asks;
        dst.name = try a.dupe(u8, rp.name);
        dst.version = try a.dupe(u8, ver);
        switch (rp.origin) {
            .nixpkgs => {
                dst.kind = .{ .nixpkgs = .{
                    .nixpkgs_index = 0,
                    .unfree = false,
                    .arm64 = .{ .prebuilt = true },
                    .x86_64 = .{ .prebuilt = true },
                } };
            },
            .github => |g| {
                const u_arm = try std.fmt.allocPrint(a, "https://github.com/{s}/releases/download/v{s}/{s}-aarch64-linux.tar.gz", .{ g.repo, ver, rp.name });
                const u_x86 = try std.fmt.allocPrint(a, "https://github.com/{s}/releases/download/v{s}/{s}-x86_64-linux.tar.gz", .{ g.repo, ver, rp.name });
                const hs = try a.dupe([]const u8, &.{ "github.com", "release-assets.githubusercontent.com" });
                dst.kind = .{ .direct = .{
                    .arm64 = .{ .url = u_arm, .sha256 = sha_b.*, .hosts = hs },
                    .x86_64 = .{ .url = u_x86, .sha256 = sha_a.*, .hosts = hs },
                } };
            },
            .url => {
                dst.kind = .{ .direct = .{
                    .arm64 = if (rp.directUrl(.arm64)) |u| blk: {
                        const parsed = catalog.parseHttpsUrl(u).?;
                        const hs = try a.dupe([]const u8, &.{try a.dupe(u8, parsed.host)});
                        break :blk .{ .url = try a.dupe(u8, u), .sha256 = sha_b.*, .hosts = hs };
                    } else null,
                    .x86_64 = if (rp.directUrl(.x86_64)) |u| blk: {
                        const parsed = catalog.parseHttpsUrl(u).?;
                        const hs = try a.dupe([]const u8, &.{try a.dupe(u8, parsed.host)});
                        break :blk .{ .url = try a.dupe(u8, u), .sha256 = sha_a.*, .hosts = hs };
                    } else null,
                } };
            },
        }
    }
    return .{
        .arena = arena_state,
        .value = .{ .nix_version = try a.dupe(u8, nix.default_nix_version), .nixpkgs = commits, .packages = pkgs },
    };
}

// ---------------------------------------------------------------------------------------------
// A folder of the machine's own disk
// ---------------------------------------------------------------------------------------------

const io = @import("io");
const sys = io.sys;

/// A new folder under `$ATELIER_TMP`, or `/tmp` without one, removed with all it holds when
/// its test ends.
pub const TmpDir = struct {
    buf: sys.PathBuf = undefined,
    len: usize = 0,

    pub fn init() !TmpDir {
        var t: TmpDir = .{};
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const root = sys.getenv("ATELIER_TMP") orelse "/tmp";
        const dir = try sys.pathZ(&t.buf, "{s}/ravine-recipes-{x}", .{ root, std.mem.readInt(u64, &rnd, .little) });
        t.len = dir.len;
        try sys.mkdirExclusive(dir);
        return t;
    }

    pub fn path(t: *const TmpDir) [:0]const u8 {
        return t.buf[0..t.len :0];
    }

    pub fn deinit(t: *TmpDir) void {
        removeTree(t.path(), 8);
    }
};

pub fn removeTree(dir: [:0]const u8, depth: u8) void {
    const gpa = std.testing.allocator;
    const names = sys.listDir(gpa, dir) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        var buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        const info = sys.stat(child) catch continue;
        switch (info.kind) {
            .directory => if (depth > 0) removeTree(child, depth - 1),
            .file, .socket, .symlink, .other => sys.unlink(child) catch |err| switch (err) {
                error.WriteFailed => {},
            },
        }
    }
    sys.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

/// Writes `bytes` as the whole file at `path`.
pub fn writeFile(path: [:0]const u8, bytes: []const u8) !void {
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

/// Makes the file or folder at `path` last changed `seconds` ago.
pub fn changedAgo(path: [:0]const u8, seconds: i64) !void {
    const at: std.c.timespec = .{ .sec = @intCast(@divFloor(try sys.tryWallNs(), std.time.ns_per_s) - seconds), .nsec = 0 };
    if (std.c.utimensat(std.c.AT.FDCWD, path.ptr, &.{ at, at }, 0) != 0) return error.TestUnexpectedResult;
}

/// The whole file at `path`, in memory the caller frees.
pub fn readFile(path: [:0]const u8) ![]u8 {
    return sys.readFileAlloc(std.testing.allocator, path, 64 * 1024 * 1024);
}

pub fn exists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch return false;
    return true;
}
