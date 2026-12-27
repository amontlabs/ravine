//! The builder (`builder.zig`) on the machine's own disk, with a stand-in for the build
//! computer: the four scenarios of `made-from-a-recipe`, a built disk refused for what it holds
//! or lacks, a build stopped at every call, two callers at once, and what a stopped build left.
//!
//! The stand-in (`FakeBuild`) does to a real ext4 image what the build script does in a guest:
//! it enforces the build launch's `allow_hosts` on every fetch (including redirects), holds each
//! direct package the flake names to its locked SHA-256 as Nix's fixed-output fetch does,
//! removes the identity files, and writes the marker. The builder's own check then reads that
//! image with the storage's ext4 reader. No virtual machine runs here: what a real guest does
//! with the script is not shown by these tests.

const std = @import("std");
const io = @import("io");
const storage = @import("storage");
const builder = @import("builder.zig");
const store = @import("store.zig");
const machine = @import("machine.zig");
const preflight = @import("preflight.zig");
const nix = @import("nix.zig");
const toml = @import("toml.zig");
const catalog = @import("catalog.zig");
const resolve = @import("resolve.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;
const sys = io.sys;
const image = storage.image;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// A Mac that gives a computer up to 8 CPUs, 16 GiB of memory and 100 GiB of disk.
const mac: preflight.HostBounds = .{ .cpus = 8, .memory_mib = 16 * 1024, .disk_mib = 100 * 1024 };

// ---------------------------------------------------------------------------------------------
// The base system's disk, and what a build does to it
// ---------------------------------------------------------------------------------------------

const disk_blocks = 64;
const etc_block = 25;
const ssh_block = 26;
const var_block = 27;
const lib_block = 28;
const dbus_block = 29;
const systemd_block = 30;
const ravine_block = 31;
const recipe_block = 32;
const machine_id_ino = 19;
const machine_id_block = 33;

/// A small ext4 disk that holds what a booted base system does: a machine id, SSH host keys,
/// a D-Bus machine id and a random seed.
fn makeBaseDisk() ![]u8 {
    const img = try gpa.alloc(u8, disk_blocks * image.block_size);
    errdefer gpa.free(img);
    try image.format(img, true);
    try image.makeDir(img, 11, etc_block, image.root_ino, image.root_block, "etc");
    try image.makeDir(img, 12, ssh_block, 11, etc_block, "ssh");
    try image.makeDir(img, 13, var_block, image.root_ino, image.root_block, "var");
    try image.makeDir(img, 14, lib_block, 13, var_block, "lib");
    try image.makeDir(img, 15, dbus_block, 14, lib_block, "dbus");
    try image.makeDir(img, 16, systemd_block, 14, lib_block, "systemd");
    try image.makeDir(img, 17, ravine_block, 14, lib_block, "ravine");
    try image.makeDir(img, 18, recipe_block, 17, ravine_block, "recipe");
    try image.makeFile(img, machine_id_ino, machine_id_block, etc_block, "machine-id", "0123456789abcdef0123456789abcdef\n");
    try image.makeFile(img, 20, 34, ssh_block, "ssh_host_ed25519_key", "the base system's own private host key\n");
    try image.makeFile(img, 21, 35, ssh_block, "ssh_host_ed25519_key.pub", "ssh-ed25519 AAAA the base system's host key\n");
    try image.makeFile(img, 22, 36, dbus_block, "machine-id", "0123456789abcdef0123456789abcdef\n");
    try image.makeFile(img, 23, 37, systemd_block, "random-seed", "the base system's random seed");
    return img;
}

const Leaves = struct {
    /// Whether the identity files stay.
    identity: bool = false,
    /// Whether the marker is written.
    marker: bool = true,
    /// Whether the file system is left as one that was not unmounted.
    unclean: bool = false,
};

/// What the build script does to the disk it runs on, done to its image.
fn buildOnDisk(img: []u8, hash: *const [nix.hash_hex_len]u8, leaves: Leaves) !void {
    if (!leaves.identity) {
        // `: > /etc/machine-id`, then the files removed.
        image.writeInode(img, machine_id_ino, 0x8180, 0, 1, machine_id_block, 1, 2);
        image.removeEntry(img, dbus_block, "machine-id");
        image.removeEntry(img, ssh_block, "ssh_host_ed25519_key");
        image.removeEntry(img, ssh_block, "ssh_host_ed25519_key.pub");
        image.removeEntry(img, systemd_block, "random-seed");
    }
    if (leaves.marker) {
        var name_buf: ["built-".len + nix.hash_hex_len]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "built-{s}", .{hash});
        try image.makeFile(img, 24, 38, recipe_block, name, hash);
    }
    if (leaves.unclean) {
        const incompat = img[1024 + 0x60 ..][0..4];
        std.mem.writeInt(u32, incompat, std.mem.readInt(u32, incompat, .little) | storage.ext4.incompat_recover, .little);
    }
}

// ---------------------------------------------------------------------------------------------
// The stand-in build computer
// ---------------------------------------------------------------------------------------------

/// A file a vendor serves, with an optional redirect host enforced against `launch.allow_hosts`.
const VendorFile = struct {
    url: []const u8,
    bytes: []const u8,
    redirect_host: ?[]const u8 = null,
};

fn hexOf(bytes: []const u8) [nix.hash_hex_len]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const codex_arm64_v1 = "the codex archive v1, for arm64\n";
const codex_x86_64_v1 = "the codex archive v1, for x86_64\n";
const codex_arm64_v2 = "the codex archive v2, for arm64\n";
const codex_x86_64_v2 = "the codex archive v2, for x86_64\n";

const codex_url_arm64_v1 = "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-aarch64-unknown-linux-musl.tar.gz";
const codex_url_x86_64_v1 = "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-x86_64-unknown-linux-musl.tar.gz";
const codex_url_arm64_v2 = "https://github.com/openai/codex/releases/download/rust-v0.179.0/codex-aarch64-unknown-linux-musl.tar.gz";
const codex_url_x86_64_v2 = "https://github.com/openai/codex/releases/download/rust-v0.179.0/codex-x86_64-unknown-linux-musl.tar.gz";

const vendor_default = [_]VendorFile{
    .{ .url = codex_url_arm64_v1, .bytes = codex_arm64_v1, .redirect_host = "release-assets.githubusercontent.com" },
    .{ .url = codex_url_x86_64_v1, .bytes = codex_x86_64_v1, .redirect_host = "release-assets.githubusercontent.com" },
    .{ .url = codex_url_arm64_v2, .bytes = codex_arm64_v2, .redirect_host = "release-assets.githubusercontent.com" },
    .{ .url = codex_url_x86_64_v2, .bytes = codex_x86_64_v2, .redirect_host = "release-assets.githubusercontent.com" },
};

const claude_arm64_dl = [_][]const u8{"https://downloads.claude.ai/claude-code-releases/2.1.337/linux-arm64/claude.zst"};
const claude_x86_dl = [_][]const u8{"https://downloads.claude.ai/claude-code-releases/2.1.337/linux-x64/claude.zst"};
const agy_arm64_dl = [_][]const u8{"https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.29/cli_linux_arm64.tar.gz"};
const agy_x86_dl = [_][]const u8{"https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.29/cli_linux_x64.tar.gz"};
const codex_hosts = [_][]const u8{ "github.com", "release-assets.githubusercontent.com" };

/// Builds a `nix.OwnedResolved` matching `fixtures.full` with the real SHA-256 of `vendor_default`
/// for `codex` (or custom arm64 hex when testing mismatch).
fn fullResolvedWith(codex_arm64_hex: *const [nix.hash_hex_len]u8) !nix.OwnedResolved {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();
    const commits = try a.dupe(nix.NixpkgsCommit, &.{fixtures.commit_a});
    const x86_hex = hexOf(codex_x86_64_v1);
    const pkgs = try a.dupe(nix.ResolvedPackage, &.{
        .{
            .name = "antigravity-cli",
            .version = "1.5.29",
            .kind = .{ .nixpkgs = .{
                .nixpkgs_index = 0,
                .unfree = true,
                .arm64 = .{ .prebuilt = false, .downloads = &agy_arm64_dl },
                .x86_64 = .{ .prebuilt = false, .downloads = &agy_x86_dl },
            } },
        },
        .{
            .name = "claude-code",
            .version = "2.1.337",
            .kind = .{ .nixpkgs = .{
                .nixpkgs_index = 0,
                .unfree = true,
                .arm64 = .{ .prebuilt = false, .downloads = &claude_arm64_dl },
                .x86_64 = .{ .prebuilt = false, .downloads = &claude_x86_dl },
            } },
        },
        .{
            .name = "codex",
            .version = "0.177.4",
            .kind = .{ .direct = .{
                .arm64 = .{ .url = codex_url_arm64_v1, .sha256 = codex_arm64_hex.*, .hosts = &codex_hosts },
                .x86_64 = .{ .url = codex_url_x86_64_v1, .sha256 = x86_hex, .hosts = &codex_hosts },
            } },
        },
        .{
            .name = "lychee",
            .version = "0.24.2",
            .kind = .{ .nixpkgs = .{ .nixpkgs_index = 0, .unfree = false, .arm64 = .{ .prebuilt = true }, .x86_64 = .{ .prebuilt = true } } },
        },
        .{
            .name = "nodejs_26",
            .version = "26.14.0",
            .kind = .{ .nixpkgs = .{ .nixpkgs_index = 0, .unfree = false, .arm64 = .{ .prebuilt = true }, .x86_64 = .{ .prebuilt = true } } },
        },
        .{
            .name = "zig_0_17",
            .version = "0.17.1",
            .kind = .{ .nixpkgs = .{ .nixpkgs_index = 0, .unfree = false, .arm64 = .{ .prebuilt = true }, .x86_64 = .{ .prebuilt = true } } },
        },
    });
    return .{
        .arena = arena_state,
        .value = .{ .nix_version = nix.default_nix_version, .nixpkgs = commits, .packages = pkgs },
    };
}

fn validFullResolved() !nix.OwnedResolved {
    const arm64_hex = hexOf(codex_arm64_v1);
    return fullResolvedWith(&arm64_hex);
}

const Mode = enum {
    /// The build runs to its end.
    ok,
    /// The script's identity step did nothing.
    keeps_identity,
    /// The computer powered off before the script wrote its marker.
    no_marker,
    /// The computer was ended without unmounting its disk.
    unclean,
    /// The computer never powers off.
    hangs,
    /// The computer cannot be started.
    cannot_start,
};

/// What the last launch held, kept for the test to look at.
const Seen = struct {
    hosts: [nix.build_hosts_max][]const u8 = undefined,
    host_count: usize = 0,
    script: []u8 = &.{},
    cpus: u8 = 0,
    mem_mib: u32 = 0,
    /// The hash the script names its marker for.
    hash: [nix.hash_hex_len]u8 = undefined,
    disk_bytes: u64 = 0,
    /// Whether the disk it was handed held, byte for byte, what the base system's disk does.
    disk_was_base: bool = false,
};

const FakeBuild = struct {
    mode: Mode = .ok,
    vendor: []const VendorFile = &vendor_default,
    /// The base system's disk, to say whether a build was handed a copy of it.
    base: []const u8 = &.{},
    /// How many times `poll` says the computer still runs before it says how it ended.
    running_polls: u32 = 0,
    /// Set once the computer has been polled `stop_after` times: a build called off under way.
    stop_flag: ?*std.atomic.Value(bool) = null,
    stop_after: u32 = 0,

    spawns: std.atomic.Value(u32) = .init(0),
    kills: std.atomic.Value(u32) = .init(0),
    polls: u32 = 0,
    status: builder.ChildStatus = .exited_failed,
    seen: Seen = .{},

    fn deinit(self: *FakeBuild) void {
        gpa.free(self.seen.script);
    }

    fn runner(self: *FakeBuild) builder.BuildRunner {
        return .{ .ctx = self, .spawn_fn = doSpawn };
    }

    fn doSpawn(ctx: *anyopaque, launch: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
        const self: *FakeBuild = @ptrCast(@alignCast(ctx));
        _ = self.spawns.fetchAdd(1, .acq_rel);
        self.polls = 0;
        gpa.free(self.seen.script);
        self.seen = .{ .cpus = launch.cpus, .mem_mib = launch.mem_mib };
        self.seen.script = gpa.dupe(u8, launch.script) catch return error.RunnerFailed;
        const marker = "\"$dir/built-";
        const hash_at = (std.mem.indexOf(u8, launch.script, marker) orelse return error.RunnerFailed) + marker.len;
        self.seen.hash = launch.script[hash_at..][0..nix.hash_hex_len].*;
        self.seen.disk_bytes = (sys.stat(launch.disk_path) catch return error.RunnerFailed).size;
        for (launch.allow_hosts) |host| {
            self.seen.hosts[self.seen.host_count] = host;
            self.seen.host_count += 1;
        }
        if (self.mode == .cannot_start) {
            fixtures.writeFile(launch.log_path, "ravine-helper: libkrun is not there\n") catch return error.RunnerFailed;
            return error.RunnerFailed;
        }
        // As the real script does: one that fails powers its computer off too, and the disk it
        // leaves lacks its marker.
        const built = self.build(launch) catch null;
        self.status = if (built != null) .exited_ok else .exited_failed;
        return .{ .ctx = self, .poll_fn = doPoll, .kill_and_wait_fn = doKill };
    }

    fn hostAllowed(allow_hosts: []const []const u8, host: []const u8) bool {
        for (allow_hosts) |h| {
            if (std.mem.eql(u8, h, host)) return true;
        }
        return false;
    }

    /// The build as the script runs it: each direct fetch checked against `allow_hosts` (and any
    /// redirect host) and held to its locked SHA-256, then the disk.
    fn build(self: *FakeBuild, launch: *const builder.BuildLaunch) !bool {
        var log: std.ArrayList(u8) = .empty;
        defer log.deinit(gpa);
        defer fixtures.writeFile(launch.log_path, log.items) catch |err| std.debug.print("the build's log was not written: {t}\n", .{err});
        // What the computer says as it powers off, after its script's last word.
        defer for (0..200) |_| log.appendSlice(gpa, "[  OK  ] Stopped a unit of the base system.\r\n") catch |err| std.debug.print("the build's log is cut: {t}\n", .{err});

        // The script kept beside the disk is the one the launch holds.
        var kept_buf: sys.PathBuf = undefined;
        const on_disk = try fixtures.readFile(try sys.pathZ(&kept_buf, "{s}/{s}", .{ std.fs.path.dirname(launch.disk_path).?, builder.script_file }));
        defer gpa.free(on_disk);
        try testing.expectEqualStrings(launch.script, on_disk);

        try log.appendSlice(gpa, "ravine-recipe: building the recipe\n");
        var fetches = Fetches.of(launch.script);
        while (fetches.next()) |fetch| {
            if (catalog.parseHttpsUrl(fetch.url)) |parsed| {
                if (!hostAllowed(launch.allow_hosts, parsed.host)) {
                    try log.print(gpa, "error: blocked fetch for '{s}': host '{s}' is not allowed\nravine-recipe: failed at stage nix-build (exit 1)\n", .{ fetch.url, parsed.host });
                    return false;
                }
            }
            const served: ?VendorFile = for (self.vendor) |file| {
                if (std.mem.eql(u8, file.url, fetch.url)) break file;
            } else null;
            const file = served orelse {
                try log.print(gpa, "error: unable to download '{s}': HTTP error 404\nravine-recipe: failed at stage nix-build (exit 1)\n", .{fetch.url});
                return false;
            };
            if (file.redirect_host) |rhost| {
                if (!hostAllowed(launch.allow_hosts, rhost)) {
                    try log.print(gpa, "error: unable to download '{s}': redirect to unapproved host '{s}' blocked\nravine-recipe: failed at stage nix-build (exit 1)\n", .{ fetch.url, rhost });
                    return false;
                }
            }
            var sri: [nix.sri_len]u8 = undefined;
            const served_hex = hexOf(file.bytes);
            const got = nix.sriOf(&sri, &served_hex);
            if (!std.mem.eql(u8, got, fetch.hash)) {
                try log.print(gpa, "error: hash mismatch in fixed-output derivation for '{s}':\n         specified: {s}\n            got:    {s}\nravine-recipe: failed at stage nix-build (exit 1)\n", .{ fetch.url, fetch.hash, got });
                return false;
            }
        }

        // The stand-in leaves its file system at the size it had, at the start of the disk.
        const img = try headOf(launch.disk_path, self.base.len);
        defer gpa.free(img);
        self.seen.disk_was_base = std.mem.eql(u8, img, self.base);
        try buildOnDisk(img, &self.seen.hash, .{
            .identity = self.mode == .keeps_identity,
            .marker = self.mode != .no_marker,
            .unclean = self.mode == .unclean,
        });
        const fd = try sys.open(launch.disk_path, .write_existing);
        defer sys.close(fd);
        try sys.pwriteAll(fd, img, 0);
        try log.print(gpa, "ravine-recipe: built {s}\n", .{&self.seen.hash});
        return true;
    }

    fn doPoll(ctx: *anyopaque) builder.ChildStatus {
        const self: *FakeBuild = @ptrCast(@alignCast(ctx));
        self.polls += 1;
        if (self.stop_flag) |flag| {
            if (self.polls >= self.stop_after) flag.store(true, .release);
        }
        if (self.mode == .hangs) return .running;
        if (self.polls <= self.running_polls) return .running;
        return self.status;
    }

    fn doKill(ctx: *anyopaque) void {
        const self: *FakeBuild = @ptrCast(@alignCast(ctx));
        _ = self.kills.fetchAdd(1, .acq_rel);
    }
};

/// The fixed-output fetches the flake inside a build script names for arm64, the processor of the
/// computer the stand-in runs.
const Fetches = struct {
    section: []const u8,
    at: usize = 0,

    const Fetch = struct { url: []const u8, hash: []const u8 };

    fn of(script: []const u8) Fetches {
        const head = "packages.\"aarch64-linux\".default";
        const start = std.mem.indexOf(u8, script, head) orelse return .{ .section = "" };
        const rest = script[start + head.len ..];
        const end = std.mem.indexOf(u8, rest, "packages.\"") orelse std.mem.indexOf(u8, rest, "RAVINE_FLAKE_END") orelse rest.len;
        return .{ .section = rest[0..end] };
    }

    fn quoted(f: *Fetches, key: []const u8) ?[]const u8 {
        const found = std.mem.indexOfPos(u8, f.section, f.at, key) orelse return null;
        const start = found + key.len;
        const end = std.mem.indexOfScalarPos(u8, f.section, start, '"') orelse return null;
        f.at = end;
        return f.section[start..end];
    }

    fn next(f: *Fetches) ?Fetch {
        const url = f.quoted("url = \"") orelse return null;
        const hash = f.quoted("hash = \"") orelse return null;
        return .{ .url = url, .hash = hash };
    }
};

// ---------------------------------------------------------------------------------------------
// The machine, with its flushes left out, a call that fails, and a list of what was done
// ---------------------------------------------------------------------------------------------

const TestSys = struct {
    calls: u64 = 0,
    fail_at: u64 = 0,
    dies: bool = false,
    dead: bool = false,
    trace: std.ArrayList([]u8) = .empty,
    open_files: std.AutoHashMapUnmanaged(sys.Fd, []u8) = .empty,

    fn deinit(self: *TestSys) void {
        for (self.trace.items) |line| gpa.free(line);
        self.trace.deinit(gpa);
        var names = self.open_files.valueIterator();
        while (names.next()) |name| gpa.free(name.*);
        self.open_files.deinit(gpa);
    }

    fn ops(self: *TestSys) sys.Sys {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn of(ctx: *anyopaque) *TestSys {
        return @ptrCast(@alignCast(ctx));
    }

    fn struck(self: *TestSys) bool {
        if (self.dead) return true;
        self.calls += 1;
        if (self.calls != self.fail_at) return false;
        if (self.dies) self.dead = true;
        return true;
    }

    fn note(self: *TestSys, comptime fmt: []const u8, args: anytype) void {
        const line = std.fmt.allocPrint(gpa, fmt, args) catch @panic("out of memory in a test");
        self.trace.append(gpa, line) catch @panic("out of memory in a test");
    }

    fn indexOf(self: *const TestSys, from: usize, line: []const u8) ?usize {
        for (self.trace.items[from..], from..) |had, i| {
            if (std.mem.eql(u8, had, line)) return i;
        }
        return null;
    }

    const vtable: sys.Sys.VTable = .{
        .open = open,
        .openAt = openAt,
        .openDir = openDir,
        .openDirAt = openDirAt,
        .close = close,
        .writeAll = writeAll,
        .pwriteAll = pwriteAll,
        .readFull = readFull,
        .preadFull = preadFull,
        .flush = flush,
        .flushDir = flushDir,
        .flushDirFd = flushDirFd,
        .truncate = truncate,
        .unlink = unlink,
        .unlinkAt = unlinkAt,
        .rmdir = rmdir,
        .rmdirAt = rmdirAt,
        .rename = rename,
        .renameAt = renameAt,
        .renamePreserveAt = renamePreserveAt,
        .renameOrSwap = renameOrSwap,
        .renameOrSwapAt = renameOrSwapAt,
        .mkdirPrivate = mkdirPrivate,
        .mkdirExclusive = mkdirExclusive,
        .mkdirExclusiveAt = mkdirExclusiveAt,
        .stat = stat,
        .statAt = statAt,
        .fstat = fstat,
        .listDir = listDir,
        .filesAmong = filesAmong,
        .filesAmongAt = filesAmongAt,
        .lockExclusive = lockExclusive,
        .realpath = realpath,
        .geteuid = geteuid,
        .wallNs = wallNs,
        .awakeNs = awakeNs,
        .randomBytes = randomBytes,
    };

    fn open(ctx: *anyopaque, path: [:0]const u8, mode: sys.OpenMode) sys.OpenError!sys.Fd {
        const self = of(ctx);
        if (self.struck()) return error.OpenFailed;
        const fd = try sys.real.open(path, mode);
        const name = gpa.dupe(u8, path) catch @panic("out of memory in a test");
        self.open_files.put(gpa, fd, name) catch @panic("out of memory in a test");
        return fd;
    }
    fn openAt(ctx: *anyopaque, dir: sys.Fd, leaf: [:0]const u8, mode: sys.OpenMode) sys.OpenError!sys.Fd {
        const self = of(ctx);
        if (self.struck()) return error.OpenFailed;
        const fd = try sys.real.openAt(dir, leaf, mode);
        const name = std.fmt.allocPrint(gpa, "{s}/{s}", .{ self.open_files.get(dir) orelse "?", leaf }) catch @panic("out of memory in a test");
        self.open_files.put(gpa, fd, name) catch @panic("out of memory in a test");
        return fd;
    }
    fn openDir(ctx: *anyopaque, path: [:0]const u8) sys.OpenError!sys.Fd {
        const self = of(ctx);
        if (self.struck()) return error.OpenFailed;
        const fd = try sys.real.openDir(path);
        const name = gpa.dupe(u8, path) catch @panic("out of memory in a test");
        self.open_files.put(gpa, fd, name) catch @panic("out of memory in a test");
        return fd;
    }
    fn openDirAt(ctx: *anyopaque, dir: sys.Fd, leaf: [:0]const u8) sys.OpenError!sys.Fd {
        const self = of(ctx);
        if (self.struck()) return error.OpenFailed;
        const fd = try sys.real.openDirAt(dir, leaf);
        const name = std.fmt.allocPrint(gpa, "{s}/{s}", .{ self.open_files.get(dir) orelse "?", leaf }) catch @panic("out of memory in a test");
        self.open_files.put(gpa, fd, name) catch @panic("out of memory in a test");
        return fd;
    }
    fn close(ctx: *anyopaque, fd: sys.Fd) void {
        const self = of(ctx);
        if (self.open_files.fetchRemove(fd)) |had| gpa.free(had.value);
        sys.real.close(fd);
    }
    fn writeAll(ctx: *anyopaque, fd: sys.Fd, bytes: []const u8) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.writeAll(fd, bytes);
    }
    fn pwriteAll(ctx: *anyopaque, fd: sys.Fd, bytes: []const u8, offset: u64) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.pwriteAll(fd, bytes, offset);
    }
    fn readFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8) sys.ReadError!usize {
        if (of(ctx).struck()) return error.ReadFailed;
        return sys.real.readFull(fd, buf);
    }
    fn preadFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8, offset: u64) sys.ReadError!usize {
        if (of(ctx).struck()) return error.ReadFailed;
        return sys.real.preadFull(fd, buf, offset);
    }
    fn flush(ctx: *anyopaque, fd: sys.Fd) sys.WriteError!void {
        const self = of(ctx);
        if (self.struck()) return error.WriteFailed;
        self.note("flush {s}", .{self.open_files.get(fd) orelse "?"});
    }
    fn flushDir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        if (self.struck()) return error.WriteFailed;
        self.note("flushdir {s}", .{path});
    }
    fn flushDirFd(ctx: *anyopaque, fd: sys.Fd) sys.WriteError!void {
        const self = of(ctx);
        if (self.struck()) return error.WriteFailed;
        self.note("flushdir {s}", .{self.open_files.get(fd) orelse "?"});
    }
    fn truncate(ctx: *anyopaque, fd: sys.Fd, len: u64) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.truncate(fd, len);
    }
    fn unlink(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.unlink(path);
    }
    fn unlinkAt(ctx: *anyopaque, dir: sys.Fd, leaf: [:0]const u8) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.unlinkAt(dir, leaf);
    }
    fn rmdir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.rmdir(path);
    }
    fn rmdirAt(ctx: *anyopaque, dir: sys.Fd, leaf: [:0]const u8) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.rmdirAt(dir, leaf);
    }
    fn rename(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        if (self.struck()) return error.WriteFailed;
        try sys.real.rename(from, to);
        self.note("rename {s} -> {s}", .{ from, to });
    }
    fn renameAt(ctx: *anyopaque, from_dir: sys.Fd, from: [:0]const u8, to_dir: sys.Fd, to: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        if (self.struck()) return error.WriteFailed;
        try sys.real.renameAt(from_dir, from, to_dir, to);
        self.note("rename {s}/{s} -> {s}/{s}", .{ self.open_files.get(from_dir) orelse "?", from, self.open_files.get(to_dir) orelse "?", to });
    }
    fn renamePreserveAt(ctx: *anyopaque, from_dir: sys.Fd, from: [:0]const u8, to_dir: sys.Fd, to: [:0]const u8) (sys.WriteError || error{AlreadyExists})!void {
        const self = of(ctx);
        if (self.struck()) return error.WriteFailed;
        try sys.real.renamePreserveAt(from_dir, from, to_dir, to);
        self.note("rename {s}/{s} -> {s}/{s}", .{ self.open_files.get(from_dir) orelse "?", from, self.open_files.get(to_dir) orelse "?", to });
    }
    fn renameOrSwap(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!sys.Placed {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.renameOrSwap(from, to);
    }
    fn renameOrSwapAt(ctx: *anyopaque, dir: sys.Fd, from: [:0]const u8, to: [:0]const u8) sys.WriteError!sys.Placed {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.renameOrSwapAt(dir, from, to);
    }
    fn mkdirPrivate(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.mkdirPrivate(path);
    }
    fn mkdirExclusive(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.mkdirExclusive(path);
    }
    fn mkdirExclusiveAt(ctx: *anyopaque, dir: sys.Fd, leaf: [:0]const u8) sys.WriteError!void {
        if (of(ctx).struck()) return error.WriteFailed;
        return sys.real.mkdirExclusiveAt(dir, leaf);
    }
    fn stat(ctx: *anyopaque, path: [:0]const u8) sys.OpenError!sys.Info {
        if (of(ctx).struck()) return error.OpenFailed;
        return sys.real.stat(path);
    }
    fn statAt(ctx: *anyopaque, dir: sys.Fd, leaf: [:0]const u8) sys.OpenError!sys.Info {
        if (of(ctx).struck()) return error.OpenFailed;
        return sys.real.statAt(dir, leaf);
    }
    fn fstat(ctx: *anyopaque, fd: sys.Fd) sys.ReadError!sys.Info {
        if (of(ctx).struck()) return error.ReadFailed;
        return sys.real.fstat(fd);
    }
    fn listDir(ctx: *anyopaque, alloc: std.mem.Allocator, path: [:0]const u8) sys.ListError![][]u8 {
        if (of(ctx).struck()) return error.OpenFailed;
        return sys.real.listDir(alloc, path);
    }
    fn filesAmong(ctx: *anyopaque, path: [:0]const u8, names: []const []const u8) sys.OpenError!?u32 {
        if (of(ctx).struck()) return error.OpenFailed;
        return sys.real.filesAmong(path, names);
    }
    fn filesAmongAt(ctx: *anyopaque, dir: sys.Fd, leaf: [:0]const u8, names: []const []const u8) sys.OpenError!?u32 {
        if (of(ctx).struck()) return error.OpenFailed;
        return sys.real.filesAmongAt(dir, leaf, names);
    }
    fn lockExclusive(ctx: *anyopaque, fd: sys.Fd) sys.LockError!void {
        if (of(ctx).struck()) return error.LockFailed;
        return sys.real.lockExclusive(fd);
    }
    fn realpath(ctx: *anyopaque, path: [:0]const u8, buf: *[sys.path_max]u8) sys.OpenError![]const u8 {
        if (of(ctx).struck()) return error.OpenFailed;
        return sys.real.realpath(path, buf);
    }
    fn geteuid(_: *anyopaque) sys.Uid {
        return sys.real.geteuid();
    }
    fn wallNs(ctx: *anyopaque) sys.ClockError!i64 {
        if (of(ctx).struck()) return error.ClockFailed;
        return sys.real.wallNs();
    }
    fn awakeNs(ctx: *anyopaque) sys.ClockError!u64 {
        if (of(ctx).struck()) return error.ClockFailed;
        return sys.real.awakeNs();
    }
    fn randomBytes(ctx: *anyopaque, buf: []u8) sys.EntropyError!void {
        if (of(ctx).struck()) return error.EntropyFailed;
        return sys.real.randomBytes(buf);
    }
};

// ---------------------------------------------------------------------------------------------
// A data directory, a base disk and a recipe
// ---------------------------------------------------------------------------------------------

const Harness = struct {
    tmp: fixtures.TmpDir,
    base: []u8,
    data_buf: sys.PathBuf = undefined,
    data_len: usize = 0,
    base_buf: sys.PathBuf = undefined,
    base_len: usize = 0,

    fn init() !Harness {
        var h: Harness = .{ .tmp = try fixtures.TmpDir.init(), .base = &.{} };
        errdefer h.tmp.deinit();
        const data = try sys.pathZ(&h.data_buf, "{s}/data", .{h.tmp.path()});
        h.data_len = data.len;
        try sys.mkdirExclusive(data);
        const base_path = try sys.pathZ(&h.base_buf, "{s}/base.raw", .{h.tmp.path()});
        h.base_len = base_path.len;
        h.base = try makeBaseDisk();
        errdefer gpa.free(h.base);
        try fixtures.writeFile(base_path, h.base);
        return h;
    }

    fn deinit(h: *Harness) void {
        gpa.free(h.base);
        h.tmp.deinit();
    }

    fn dataDir(h: *const Harness) [:0]const u8 {
        return h.data_buf[0..h.data_len :0];
    }

    fn basePath(h: *const Harness) [:0]const u8 {
        return h.base_buf[0..h.base_len :0];
    }

    fn config(h: *const Harness, s: *const sys.Sys, fake: *FakeBuild) builder.Config {
        if (fake.base.ptr != h.base.ptr) fake.base = h.base;
        return .{
            .s = s,
            .data_dir = h.dataDir(),
            .base_disk_path = h.basePath(),
            .base_id = "base-1",
            .runner = fake.runner(),
            .build_timeout_ms = 10_000,
            .lock_wait_ms = 20_000,
            .poll_ms = 1,
        };
    }

    fn entry(h: *const Harness, buf: *sys.PathBuf, key: *const store.CacheKey, leaf: []const u8) ![:0]const u8 {
        return store.cachePath(buf, h.dataDir(), key, leaf);
    }

    fn computer(h: *const Harness, buf: *sys.PathBuf, name: []const u8) ![:0]const u8 {
        var computers_buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&computers_buf, "{s}/computers", .{h.dataDir()}));
        const dir = try sys.pathZ(buf, "{s}/computers/{s}", .{ h.dataDir(), name });
        try sys.mkdirExclusive(dir);
        return dir;
    }

    fn builtDisk(h: *const Harness, hash: *const [nix.hash_hex_len]u8) ![]u8 {
        const disk = try gpa.alloc(u8, small_disk);
        errdefer gpa.free(disk);
        @memset(disk, 0);
        @memcpy(disk[0..h.base.len], h.base);
        try buildOnDisk(disk[0..h.base.len], hash, .{});
        return disk;
    }

    fn published(h: *const Harness, key: *const store.CacheKey) !bool {
        return store.published(&sys.real, gpa, h.dataDir(), key, "base-1", small_disk);
    }

    fn entryNames(h: *const Harness, key: *const store.CacheKey) ![]u8 {
        var buf: sys.PathBuf = undefined;
        const names = try sys.listDir(gpa, try h.entry(&buf, key, ""));
        defer sys.freeNames(gpa, names);
        std.mem.sort([]u8, names, {}, struct {
            fn before(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.before);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (names) |name| {
            if (std.mem.eql(u8, name, store.build_lock_file)) continue;
            if (out.items.len != 0) try out.append(gpa, ' ');
            try out.appendSlice(gpa, name);
        }
        return out.toOwnedSlice(gpa);
    }
};

/// How large `smallPlan` makes a disk, in bytes: larger than the base system's stand-in.
const small_disk: u64 = 1024 * 1024;

/// The plan of `source` at `resolved`, for a disk that is copied whole in no time.
fn smallPlan(report: *preflight.Report, source: []const u8, resolved: *const nix.Resolved, arch: catalog.Arch) !*const preflight.Plan {
    _ = try preflight.check(report, source, resolved, arch, mac);
    report.outcome.plan.disk_mib = small_disk / (1024 * 1024);
    return &report.outcome.plan;
}

/// What a computer of `plan` is given.
fn askedOf(plan: *const preflight.Plan) builder.Asked {
    return .{ .disk_mib = plan.disk_mib, .machine = builder.Asked.of(plan.recipe).machine };
}

/// What a published entry's folder holds, and nothing else.
const published_names = "build.log build.sh disk.raw flake.nix lock.json meta.json";

fn keyOf(plan: *const preflight.Plan, resolved: *const nix.Resolved) !store.CacheKey {
    var lock = try nix.lockAlloc(gpa, plan.recipe, resolved);
    defer lock.deinit(gpa);
    return .{ .arch = plan.arch, .content_hash = lock.content_hash };
}

fn expectHolds(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    }
}

fn expectLacks(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) {
        std.debug.print("holds, and should not:\n{s}\nin:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    }
}

fn headOf(path: [:0]const u8, len: usize) ![]u8 {
    const fd = try sys.open(path, .read);
    defer sys.close(fd);
    const buf = try gpa.alloc(u8, len);
    errdefer gpa.free(buf);
    try testing.expectEqual(len, try sys.preadFull(fd, buf, 0));
    return buf;
}

// ---------------------------------------------------------------------------------------------
// The four scenarios of `made-from-a-recipe`
// ---------------------------------------------------------------------------------------------

test "recipe-builds-in-isolated-vm-and-stamps-unique-computers" {
    var h = try Harness.init();
    defer h.deinit();
    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    const cfg = h.config(&s, &fake);
    var resolved = try validFullResolved();
    defer resolved.deinit();

    // Given a valid Ravine TOML recipe naming free nixpkgs packages, unfree nixpkgs packages,
    // a direct GitHub package, resources, and allowed hosts; when it is registered, preflighted,
    // and two computers are made from it.
    const registry: store.Registry = .{ .s = &s, .data_dir = h.dataDir() };
    var diag: toml.Diagnostic = .{};
    const registered = try registry.register(gpa, "dev", fixtures.full, &resolved.value, &diag);
    var loaded = try registry.load(gpa, "dev");
    defer loaded.deinit(gpa);
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try smallPlan(report, loaded.source, &loaded.resolved.value, .arm64);

    var build: builder.Report = .{};
    const first = try builder.ensureBuilt(gpa, &cfg, plan, &loaded.resolved.value, &build);
    var dir_a_buf: sys.PathBuf = undefined;
    const dir_a = try h.computer(&dir_a_buf, "c-000000000000000a");
    const a = try builder.stamp(gpa, &cfg, &first.key, dir_a, askedOf(plan));
    const second = try builder.ensureBuilt(gpa, &cfg, plan, &loaded.resolved.value, &build);
    var dir_b_buf: sys.PathBuf = undefined;
    const dir_b = try h.computer(&dir_b_buf, "c-000000000000000b");
    const b = try builder.stamp(gpa, &cfg, &second.key, dir_b, askedOf(plan));

    // then: isolated-build-and-cache. The recipe was built once, for the hash its lock gives.
    try testing.expect(first.built);
    try testing.expect(!second.built);
    try testing.expectEqual(@as(u32, 1), fake.spawns.load(.acquire));
    try testing.expectEqualStrings(&registered.content_hash, &first.key.content_hash);
    try testing.expectEqualStrings(&registered.content_hash, &fake.seen.hash);
    try testing.expectEqual(catalog.Arch.arm64, first.key.arch);

    // The build computer was handed a copy of the base system's disk, and the base is as it was.
    try testing.expect(fake.seen.disk_was_base);
    const base_now = try fixtures.readFile(h.basePath());
    defer gpa.free(base_now);
    try testing.expectEqualSlices(u8, h.base, base_now);

    // It could reach only the hosts the build needs (Nix + unfree stated downloads + direct hosts),
    // and none the recipe allows its computer alone (`api.anthropic.com`).
    const hosts = fake.seen.hosts[0..fake.seen.host_count];
    try testing.expectEqual(plan.build_hosts.slice().len, hosts.len);
    for (hosts) |host| {
        try testing.expect(plan.build_hosts.contains(host));
        try testing.expect(!std.mem.eql(u8, host, "api.anthropic.com"));
    }
    try testing.expect(plan.build_hosts.contains("downloads.claude.ai"));
    try testing.expect(plan.build_hosts.contains("storage.googleapis.com"));
    try testing.expect(plan.build_hosts.contains("release-assets.githubusercontent.com"));
    // It was handed no secret: the script names none, and a launch has no member for one.
    for ([_][]const u8{ "GITHUB_TOKEN", "api.anthropic.com", "SECRET", "TOKEN" }) |refused| try expectLacks(fake.seen.script, refused);
    // The build is Nix's, evaluated pure, of the recipe's flake with scoped unfree predicate.
    try expectHolds(fake.seen.script, "--pure-eval");
    try expectHolds(fake.seen.script, "pkgs_a.\"nodejs_26\"\n");
    try expectHolds(fake.seen.script, "allowUnfreePredicate");
    try expectHolds(fake.seen.script, "$HOME/.local/bin:/nix/var/nix/profiles/ravine/bin:$PATH");
    try expectHolds(fake.seen.script, "built-" ++ registered.content_hash);

    // The disk is kept whole, with what it was built from, and nothing a build leaves half done.
    try testing.expect(try h.published(&first.key));
    const names = try h.entryNames(&first.key);
    defer gpa.free(names);
    try testing.expectEqualStrings(published_names, names);
    var disk_buf: sys.PathBuf = undefined;
    const disk_path = try h.entry(&disk_buf, &first.key, store.disk_file);
    const kept = try fixtures.readFile(disk_path);
    defer gpa.free(kept);
    const want = try h.builtDisk(&registered.content_hash);
    defer gpa.free(want);
    try testing.expectEqualSlices(u8, want, kept);
    var lock_buf: sys.PathBuf = undefined;
    const lock_kept = try fixtures.readFile(try h.entry(&lock_buf, &first.key, store.lock_file));
    defer gpa.free(lock_kept);
    try testing.expectEqualStrings(loaded.lock_text, lock_kept);
    // Read as ext4 from outside, it holds the marker and none of the base's identity.
    var checked: builder.Report = .{};
    try builder.checkDisk(gpa, disk_path, &first.key.content_hash, &checked);

    // It was published in order: what it was built from, the disk flushed, the disk renamed
    // into place, the folder flushed.
    var tmp_buf: sys.PathBuf = undefined;
    const tmp_path = try h.entry(&tmp_buf, &first.key, store.disk_tmp_file);
    var entry_buf: sys.PathBuf = undefined;
    const entry_dir = try h.entry(&entry_buf, &first.key, "");
    var line_buf: [3 * sys.path_max]u8 = undefined;
    const meta_at = blk: {
        for (ts.trace.items, 0..) |line, i| {
            if (std.mem.startsWith(u8, line, "rename ") and std.mem.endsWith(u8, line, "/meta.json")) break :blk i;
        }
        return error.TestUnexpectedResult;
    };
    const flush_at = ts.indexOf(meta_at, try std.fmt.bufPrint(&line_buf, "flush {s}", .{tmp_path})) orelse return error.TestUnexpectedResult;
    const rename_at = ts.indexOf(flush_at, try std.fmt.bufPrint(&line_buf, "rename {s} -> {s}", .{ tmp_path, disk_path })) orelse return error.TestUnexpectedResult;
    _ = ts.indexOf(rename_at, try std.fmt.bufPrint(&line_buf, "flushdir {s}", .{entry_dir})) orelse return error.TestUnexpectedResult;

    // then: fresh-identity-per-computer. Each computer has a token of its own, durable in its
    // folder before its disk.
    for ([_]builder.Stamped{ a, b }) |stamped| {
        for (stamped.token) |digit| try testing.expect(std.ascii.isDigit(digit) or (digit >= 'a' and digit <= 'f'));
        try testing.expectEqual(small_disk, stamped.disk_bytes);
    }
    try testing.expect(!std.mem.eql(u8, &a.token, &b.token));
    for ([_]struct { [:0]const u8, builder.Stamped }{ .{ dir_a, a }, .{ dir_b, b } }) |made| {
        var path_buf: sys.PathBuf = undefined;
        const token = try fixtures.readFile(try sys.pathZ(&path_buf, "{s}/fork.token", .{made[0]}));
        defer gpa.free(token);
        try testing.expectEqualStrings(&made[1].token, token);
        // The CPUs and the memory the plan was approved with.
        const given = (try machine.read(&sys.real, made[0])).?;
        try testing.expectEqual(plan.cpus, given.cpus);
        try testing.expectEqual(plan.memory_mib, given.memory_mib);
        const computer_disk = try sys.pathZ(&path_buf, "{s}/disk.raw", .{made[0]});
        try testing.expectEqual(small_disk, (try sys.stat(computer_disk)).size);
        const head = try headOf(computer_disk, kept.len);
        defer gpa.free(head);
        try testing.expectEqualSlices(u8, kept, head);
        try builder.checkDisk(gpa, computer_disk, &first.key.content_hash, &checked);
        const token_at = ts.indexOf(0, try std.fmt.bufPrint(&line_buf, "flushdir {s}", .{made[0]})) orelse return error.TestUnexpectedResult;
        var renamed: ?usize = null;
        for (ts.trace.items, 0..) |line, i| {
            if (std.mem.startsWith(u8, line, "rename ") and std.mem.endsWith(u8, line, try std.fmt.bufPrint(&line_buf, " -> {s}", .{computer_disk}))) renamed = i;
        }
        try testing.expect(token_at < (renamed orelse return error.TestUnexpectedResult));
    }
    // A computer's disk is its own: what one writes, the other and the kept disk do not see.
    {
        var path_buf: sys.PathBuf = undefined;
        const fd = try sys.open(try sys.pathZ(&path_buf, "{s}/disk.raw", .{dir_a}), .write_existing);
        defer sys.close(fd);
        try sys.pwriteAll(fd, "computer a was here", 60 * image.block_size);
        const kept_after = try fixtures.readFile(disk_path);
        defer gpa.free(kept_after);
        try testing.expectEqualSlices(u8, kept, kept_after);
        const b_head = try headOf(try sys.pathZ(&path_buf, "{s}/disk.raw", .{dir_b}), kept.len);
        defer gpa.free(b_head);
        try testing.expectEqualSlices(u8, kept, b_head);
    }
    // The rules the recipe declares are the plan's, for the computer and not for the build.
    try testing.expectEqual(@as(usize, 2), plan.allow().len);
    try testing.expectEqualStrings("api.anthropic.com", plan.allow()[0].text);
    try testing.expectEqualStrings("github.com", plan.allow()[1].text);
    try testing.expectEqualStrings("GITHUB_TOKEN", plan.secrets()[0].text);

    // A folder that holds a disk is never given another.
    try testing.expectError(error.AlreadyThere, builder.stamp(gpa, &cfg, &first.key, dir_a, askedOf(plan)));
    var path_buf: sys.PathBuf = undefined;
    const token_after = try fixtures.readFile(try sys.pathZ(&path_buf, "{s}/fork.token", .{dir_a}));
    defer gpa.free(token_after);
    try testing.expectEqualStrings(&a.token, token_after);
    const names_after = try h.entryNames(&first.key);
    defer gpa.free(names_after);
    try testing.expectEqualStrings(published_names, names_after);
}

test "recipe-preflight-refuses-unknown-capability-or-bad-package" {
    var h = try Harness.init();
    defer h.deinit();
    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    const cfg = h.config(&s, &fake);
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    // Given a recipe with an unsupported capability, unknown key, [agents]/[tools], nested
    // [packages.foo], or bad direct URL; when preflight runs. then: refused-fail-closed.
    const Case = struct { from: []const u8, to: []const u8, line: u32, reason: toml.Reason, key: []const u8 };
    const unreadable = [_]Case{
        .{ .from = "[packages]\n", .to = "modules = [\"rust\"]\n[packages]\n", .line = 4, .reason = .modules, .key = "modules" },
        .{ .from = "[packages]\n", .to = "pieces = [\"claude-code\"]\n[packages]\n", .line = 4, .reason = .pieces, .key = "pieces" },
        .{ .from = "cpus = 4\n", .to = "cpus = 4\ngpu = 1\n", .line = 14, .reason = .unknown_key, .key = "gpu" },
        .{ .from = "[rules]\n", .to = "[mounts]\nhome = \"/Users/me\"\n[rules]\n", .line = 17, .reason = .unknown_section, .key = "mounts" },
        .{ .from = "[rules]\n", .to = "[agents]\nclaude-code = \"latest\"\n[rules]\n", .line = 17, .reason = .agents_section, .key = "agents" },
        .{ .from = "[rules]\n", .to = "[tools]\ncodex = \"github:openai/codex\"\n[rules]\n", .line = 17, .reason = .tools_section, .key = "tools" },
        .{ .from = "[rules]\n", .to = "[packages.codex]\nfrom = \"github:openai/codex\"\n[rules]\n", .line = 17, .reason = .nested_package, .key = "packages" },
        .{ .from = "codex = \"github:openai/codex\"\n", .to = "codex = \"http://example.com/codex\"\n", .line = 10, .reason = .package_url, .key = "codex" },
    };
    for (unreadable) |case| {
        const source = try std.mem.replaceOwned(u8, gpa, fixtures.full, case.from, case.to);
        defer gpa.free(source);
        try testing.expect(!std.mem.eql(u8, source, fixtures.full));
        try testing.expectError(error.Unreadable, preflight.check(report, source, null, .arm64, mac));
        const diag = report.outcome.unreadable;
        try testing.expectEqual(case.reason, diag.reason);
        try testing.expectEqual(case.line, diag.line);
        try testing.expectEqualStrings(case.key, diag.key);
        out.clearRetainingCapacity();
        try report.writeText(&out.writer);
        var line_buf: [32]u8 = undefined;
        try expectHolds(out.written(), try std.fmt.bufPrint(&line_buf, "  line {d}, ", .{case.line}));
        try expectHolds(out.written(), "No computer is made from this recipe:\n");
    }

    // Direct URL targeting a non-public host or missing the computer's architecture is refused.
    {
        const bad_host =
            \\system = "ubuntu-26.04"
            \\[packages]
            \\codex = "https://127.0.0.1/codex.tar.gz"
            \\
        ;
        try testing.expectError(error.Refused, preflight.check(report, bad_host, null, .arm64, mac));
        const problems = report.outcome.refused.slice();
        try testing.expectEqual(@as(usize, 1), problems.len);
        try testing.expectEqual(preflight.Reason.host_loopback, problems[0].reason);
        try testing.expectEqualStrings("127.0.0.1", problems[0].subject);
    }
    {
        const missing_arch =
            \\system = "ubuntu-26.04"
            \\[packages]
            \\codex = { x86_64 = "https://example.com/codex-x86_64.tar.gz" }
            \\
        ;
        try testing.expectError(error.Refused, preflight.check(report, missing_arch, null, .arm64, mac));
        const problems = report.outcome.refused.slice();
        try testing.expectEqual(@as(usize, 1), problems.len);
        try testing.expectEqual(preflight.Reason.package_arch_missing, problems[0].reason);
        try testing.expectEqualStrings("codex", problems[0].subject);
    }

    // Ambiguous GitHub release and uncached nixpkgs with unstated downloads fail closed in resolver.
    {
        const recipe = try gpa.create(toml.Recipe);
        defer gpa.destroy(recipe);
        var diag: toml.Diagnostic = .{};
        try toml.parseInto(recipe, fixtures.full, &diag);
        var res_report: resolve.Report = .{};
        const ambig =
            "{\"nixpkgs_head\":{\"rev\":\"" ++ fixtures.rev_a ++ "\",\"nar_hash\":\"" ++ fixtures.nar_a ++ "\"}," ++
            "\"packages\":[{\"name\":\"codex\",\"status\":\"ambiguous_asset\",\"detail\":\"multiple arm64 assets\"}]}";
        try testing.expectError(error.AmbiguousAsset, resolve.parseAndMerge(gpa, recipe, null, .add, .all, ambig, &res_report));
        try testing.expectEqualStrings("codex", res_report.package());

        const unstated =
            "{\"nixpkgs_head\":{\"rev\":\"" ++ fixtures.rev_a ++ "\",\"nar_hash\":\"" ++ fixtures.nar_a ++ "\"}," ++
            "\"packages\":[{\"name\":\"claude-code\",\"status\":\"unstated_downloads\",\"detail\":\"uncached compile\"}]}";
        try testing.expectError(error.UnstatedDownloads, resolve.parseAndMerge(gpa, recipe, null, .add, .all, unstated, &res_report));
        try testing.expectEqualStrings("claude-code", res_report.package());
    }

    // No refusal reached a build: nothing was started, and no folder was made for a lock or disk.
    try testing.expectEqual(@as(u32, 0), fake.spawns.load(.acquire));
    var recipes_buf: sys.PathBuf = undefined;
    try testing.expect(!fixtures.exists(try sys.pathZ(&recipes_buf, "{s}/recipes", .{h.dataDir()})));

    // contrast: the valid recipe with free nixpkgs, unfree stated-download nixpkgs, and an
    // unambiguous direct package passes preflight, builds, and stamps a computer.
    var resolved = try validFullResolved();
    defer resolved.deinit();
    const plan = try smallPlan(report, fixtures.full, &resolved.value, .arm64);
    out.clearRetainingCapacity();
    try report.writeText(&out.writer);
    try expectHolds(out.written(), "A computer of ubuntu-26.04 on arm64 (Nix ");
    try expectHolds(out.written(), "Read before you say yes\n");
    var build: builder.Report = .{};
    const built = try builder.ensureBuilt(gpa, &cfg, plan, &resolved.value, &build);
    try testing.expect(built.built);
    try testing.expectEqual(builder.Report.Failure.none, build.failure);
    try testing.expect(try h.published(&built.key));
    var dir_buf: sys.PathBuf = undefined;
    const dir = try h.computer(&dir_buf, "c-0000000000000001");
    const stamped = try builder.stamp(gpa, &cfg, &built.key, dir, askedOf(plan));
    var path_buf: sys.PathBuf = undefined;
    try testing.expect(fixtures.exists(try sys.pathZ(&path_buf, "{s}/disk.raw", .{dir})));
    try testing.expectEqual(@as(usize, builder.token_len), stamped.token.len);
}

test "package-download-differs-from-the-lock" {
    var h = try Harness.init();
    defer h.deinit();
    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    const cfg = h.config(&s, &fake);
    const registry: store.Registry = .{ .s = &s, .data_dir = h.dataDir() };
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);

    // Register a recipe with a valid lock.
    var resolved = try validFullResolved();
    defer resolved.deinit();
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "dev", fixtures.full, &resolved.value, &diag);
    var loaded = try registry.load(gpa, "dev");
    defer loaded.deinit(gpa);
    const lock_before = try gpa.dupe(u8, loaded.lock_text);
    defer gpa.free(lock_before);
    const plan = try smallPlan(report, loaded.source, &loaded.resolved.value, .arm64);
    const key = try keyOf(plan, &loaded.resolved.value);

    var build: builder.Report = .{};
    var path_buf: sys.PathBuf = undefined;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try h.computer(&dir_buf, "c-0000000000000001");

    // 1. Upstream now serves different bytes for `codex` than the lock's SHA-256.
    const tampered_vendor = [_]VendorFile{
        .{ .url = codex_url_arm64_v1, .bytes = "tampered bytes served by upstream\n", .redirect_host = "release-assets.githubusercontent.com" },
    };
    fake.vendor = &tampered_vendor;
    try testing.expectError(error.BuildFailed, builder.ensureBuilt(gpa, &cfg, plan, &loaded.resolved.value, &build));
    try testing.expectEqual(builder.Report.Failure.exited, build.failure);
    try testing.expectEqualStrings("nix-build", build.stage());
    // then: names-the-package & checksum mismatch.
    try expectHolds(build.logTail(), codex_url_arm64_v1);
    try expectHolds(build.logTail(), "hash mismatch");
    // then: no-disk-kept.
    try testing.expect(!try h.published(&key));
    try testing.expect(!fixtures.exists(try h.entry(&path_buf, &key, store.disk_file)));
    try testing.expectError(error.NotBuilt, builder.stamp(gpa, &cfg, &key, dir, askedOf(plan)));
    // then: lock-unchanged.
    var after_mismatch = try registry.load(gpa, "dev");
    defer after_mismatch.deinit(gpa);
    try testing.expectEqualStrings(lock_before, after_mismatch.lock_text);

    // 2. Upstream now redirects `codex` to an unapproved host (`evil.example.com`).
    const redirect_vendor = [_]VendorFile{
        .{ .url = codex_url_arm64_v1, .bytes = codex_arm64_v1, .redirect_host = "evil.example.com" },
    };
    fake.vendor = &redirect_vendor;
    try testing.expectError(error.BuildFailed, builder.ensureBuilt(gpa, &cfg, plan, &loaded.resolved.value, &build));
    try expectHolds(build.logTail(), "unapproved host 'evil.example.com'");
    try testing.expect(!try h.published(&key));
    var after_redirect = try registry.load(gpa, "dev");
    defer after_redirect.deinit(gpa);
    try testing.expectEqualStrings(lock_before, after_redirect.lock_text);

    // contrast: with the bytes and approved redirect host the lock names, the same build succeeds.
    fake.vendor = &vendor_default;
    const built = try builder.ensureBuilt(gpa, &cfg, plan, &loaded.resolved.value, &build);
    try testing.expect(built.built);
    try testing.expect(try h.published(&built.key));
    _ = try builder.stamp(gpa, &cfg, &built.key, dir, askedOf(plan));
    try testing.expect(fixtures.exists(try sys.pathZ(&path_buf, "{s}/disk.raw", .{dir})));
}

test "lock-moves-only-on-update" {
    var h = try Harness.init();
    defer h.deinit();
    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    const cfg = h.config(&s, &fake);
    const registry: store.Registry = .{ .s = &s, .data_dir = h.dataDir() };
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);

    const src =
        \\system = "ubuntu-26.04"
        \\
        \\[packages]
        \\nodejs_26 = "latest"
        \\lychee = "0.24.2"
        \\codex = "github:openai/codex"
        \\
    ;
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, src, &diag);

    const codex_arm_v1 = hexOf(codex_arm64_v1);
    const codex_x86_v1 = hexOf(codex_x86_64_v1);
    const codex_arm_v2 = hexOf(codex_arm64_v2);
    const codex_x86_v2 = hexOf(codex_x86_64_v2);

    const guest_v1 = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "nixpkgs_head": {{ "rev": "{s}", "nar_hash": "{s}" }},
        \\  "packages": [
        \\    {{ "name": "codex", "status": "ok", "version": "0.177.4",
        \\      "arm64": {{ "url": "{s}", "sha256": "{s}", "hosts": ["github.com", "release-assets.githubusercontent.com"] }},
        \\      "x86_64": {{ "url": "{s}", "sha256": "{s}", "hosts": ["github.com", "release-assets.githubusercontent.com"] }} }},
        \\    {{ "name": "lychee", "status": "ok", "version": "0.24.2", "unfree": false, "arm64": {{ "prebuilt": true }}, "x86_64": {{ "prebuilt": true }} }},
        \\    {{ "name": "nodejs_26", "status": "ok", "version": "26.14.0", "unfree": false, "arm64": {{ "prebuilt": true }}, "x86_64": {{ "prebuilt": true }} }}
        \\  ]
        \\}}
    , .{ fixtures.rev_a, fixtures.nar_a, codex_url_arm64_v1, &codex_arm_v1, codex_url_x86_64_v1, &codex_x86_v1 });
    defer gpa.free(guest_v1);

    const guest_v2 = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "nixpkgs_head": {{ "rev": "{s}", "nar_hash": "{s}" }},
        \\  "packages": [
        \\    {{ "name": "codex", "status": "ok", "version": "0.179.0",
        \\      "arm64": {{ "url": "{s}", "sha256": "{s}", "hosts": ["github.com", "release-assets.githubusercontent.com"] }},
        \\      "x86_64": {{ "url": "{s}", "sha256": "{s}", "hosts": ["github.com", "release-assets.githubusercontent.com"] }} }},
        \\    {{ "name": "lychee", "status": "ok", "version": "0.25.0", "unfree": false, "arm64": {{ "prebuilt": true }}, "x86_64": {{ "prebuilt": true }} }},
        \\    {{ "name": "nodejs_26", "status": "ok", "version": "26.15.1", "unfree": false, "arm64": {{ "prebuilt": true }}, "x86_64": {{ "prebuilt": true }} }}
        \\  ]
        \\}}
    , .{ fixtures.rev_b, fixtures.nar_b, codex_url_arm64_v2, &codex_arm_v2, codex_url_x86_64_v2, &codex_x86_v2 });
    defer gpa.free(guest_v2);

    // 1. Add, build, and stamp the first computer.
    var res_report: resolve.Report = .{};
    var res1 = try resolve.parseAndMerge(gpa, recipe, null, .add, .all, guest_v1, &res_report);
    defer res1.deinit();
    const reg1 = try registry.register(gpa, "dev", src, &res1.value, &diag);
    var loaded1 = try registry.load(gpa, "dev");
    defer loaded1.deinit(gpa);
    const lock1 = try gpa.dupe(u8, loaded1.lock_text);
    defer gpa.free(lock1);

    const plan1 = try smallPlan(report, loaded1.source, &loaded1.resolved.value, .arm64);
    var build: builder.Report = .{};
    const b1 = try builder.ensureBuilt(gpa, &cfg, plan1, &loaded1.resolved.value, &build);
    try testing.expect(b1.built);
    var dir1_buf: sys.PathBuf = undefined;
    const dir1 = try h.computer(&dir1_buf, "c-0000000000000001");
    _ = try builder.stamp(gpa, &cfg, &b1.key, dir1, askedOf(plan1));

    // then: build-does-not-move-the-lock (building again reuses the kept disk and leaves lock unchanged).
    const b1_again = try builder.ensureBuilt(gpa, &cfg, plan1, &loaded1.resolved.value, &build);
    try testing.expect(!b1_again.built);
    try testing.expectEqual(@as(u32, 1), fake.spawns.load(.acquire));
    var reloaded1 = try registry.load(gpa, "dev");
    defer reloaded1.deinit(gpa);
    try testing.expectEqualStrings(lock1, reloaded1.lock_text);

    // 2. Upstream moves all three forward; user runs `update` and stamps a second computer.
    var res2 = try resolve.parseAndMerge(gpa, recipe, &loaded1.resolved.value, .update, .all, guest_v2, &res_report);
    defer res2.deinit();
    const reg2 = try registry.register(gpa, "dev", src, &res2.value, &diag);
    var loaded2 = try registry.load(gpa, "dev");
    defer loaded2.deinit(gpa);

    // then: update-moves-latest-and-keeps-pin.
    try testing.expect(!std.mem.eql(u8, &reg1.content_hash, &reg2.content_hash));
    try testing.expectEqualStrings("26.15.1", loaded2.resolved.value.findPackage("nodejs_26").?.version);
    try testing.expectEqualStrings("0.179.0", loaded2.resolved.value.findPackage("codex").?.version);
    try testing.expectEqualStrings("0.24.2", loaded2.resolved.value.findPackage("lychee").?.version);
    try testing.expectEqual(@as(usize, 2), loaded2.resolved.value.nixpkgs.len);

    const plan2 = try smallPlan(report, loaded2.source, &loaded2.resolved.value, .arm64);
    const b2 = try builder.ensureBuilt(gpa, &cfg, plan2, &loaded2.resolved.value, &build);
    try testing.expect(b2.built);
    try testing.expectEqual(@as(u32, 2), fake.spawns.load(.acquire));
    var dir2_buf: sys.PathBuf = undefined;
    const dir2 = try h.computer(&dir2_buf, "c-0000000000000002");
    _ = try builder.stamp(gpa, &cfg, &b2.key, dir2, askedOf(plan2));

    // then: old-computer-untouched (computer 1's disk still carries the old hash marker while
    // computer 2's disk carries the new hash marker).
    var p1_buf: sys.PathBuf = undefined;
    var p2_buf: sys.PathBuf = undefined;
    const disk1 = try sys.pathZ(&p1_buf, "{s}/disk.raw", .{dir1});
    const disk2 = try sys.pathZ(&p2_buf, "{s}/disk.raw", .{dir2});
    var checked: builder.Report = .{};
    try builder.checkDisk(gpa, disk1, &reg1.content_hash, &checked);
    try testing.expectError(error.DiskRefused, builder.checkDisk(gpa, disk1, &reg2.content_hash, &checked));
    try builder.checkDisk(gpa, disk2, &reg2.content_hash, &checked);
    try testing.expectError(error.DiskRefused, builder.checkDisk(gpa, disk2, &reg1.content_hash, &checked));
}

// ---------------------------------------------------------------------------------------------
// What a build is handed, and what is kept of it
// ---------------------------------------------------------------------------------------------

test "what a build computer is started with has no member for a secret" {
    const want = [_][]const u8{ "disk_path", "script", "allow_hosts", "cpus", "mem_mib", "log_path" };
    const names = @typeInfo(builder.BuildLaunch).@"struct".field_names;
    try testing.expectEqual(want.len, names.len);
    inline for (names, want) |name, wanted| try testing.expectEqualStrings(wanted, name);
}

test "a build has the disk its recipe asks for, and grows the file system to it before it builds" {
    var h = try Harness.init();
    defer h.deinit();
    var fake: FakeBuild = .{ .mode = .cannot_start };
    defer fake.deinit();
    const cfg = h.config(&sys.real, &fake);
    var resolved = try validFullResolved();
    defer resolved.deinit();
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try preflight.check(report, fixtures.full, &resolved.value, .arm64, mac);
    var build: builder.Report = .{};
    try testing.expectError(error.BuildFailed, builder.ensureBuilt(gpa, &cfg, plan, &resolved.value, &build));
    try testing.expectEqual(@as(u64, 20 * 1024 * 1024 * 1024), fake.seen.disk_bytes);
    const grown = std.mem.indexOf(u8, fake.seen.script, "systemctl start systemd-growfs-root.service\n") orelse return error.TestUnexpectedResult;
    try testing.expect(grown < std.mem.indexOf(u8, fake.seen.script, "stage='nix-install'").?);
}

test "a disk kept smaller than its recipe asks for is built again, once, and one of a recipe that names no size is kept" {
    var h = try Harness.init();
    defer h.deinit();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    const cfg = h.config(&sys.real, &fake);
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    var plan = (try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64)).*;
    var build: builder.Report = .{};
    // The recipe names no size: it takes the base system's own, whatever that is.
    const unnamed = try builder.ensureBuilt(gpa, &cfg, &plan, &fixtures.packages_only_resolved, &build);
    plan.disk_mib = 2;
    try testing.expect(unnamed.built);
    try testing.expect(!(try builder.ensureBuilt(gpa, &cfg, &plan, &fixtures.packages_only_resolved, &build)).built);

    const sized = try gpa.create(toml.Recipe);
    defer gpa.destroy(sized);
    sized.* = plan.recipe.*;
    sized.computer.disk_mib = 30 * 1024;
    plan.recipe = sized;
    plan.disk_mib = 1;
    const first = try builder.ensureBuilt(gpa, &cfg, &plan, &fixtures.packages_only_resolved, &build);
    plan.disk_mib = 2;
    const second = try builder.ensureBuilt(gpa, &cfg, &plan, &fixtures.packages_only_resolved, &build);
    try testing.expectEqual(first.key, second.key);
    try testing.expect(second.built);
    try testing.expect(!(try builder.ensureBuilt(gpa, &cfg, &plan, &fixtures.packages_only_resolved, &build)).built);

    // A computer may be given a disk larger still, of the disk that is kept.
    var dir_buf: sys.PathBuf = undefined;
    const stamped = try builder.stamp(gpa, &cfg, &second.key, try h.computer(&dir_buf, "c-0000000000000001"), .{ .disk_mib = 3, .machine = askedOf(&plan).machine });
    try testing.expectEqual(@as(u64, 3 * 1024 * 1024), stamped.disk_bytes);
}

test "a built disk that holds an identity, lacks its marker or was not unmounted is not kept" {
    const Case = struct { mode: Mode, failure: builder.Report.Failure, refused: []const u8 };
    const cases = [_]Case{
        .{ .mode = .keeps_identity, .failure = .disk_identity, .refused = "/var/lib/dbus/machine-id" },
        .{ .mode = .no_marker, .failure = .disk_unfinished, .refused = "/var/lib/ravine/recipe/built-<hash>" },
        .{ .mode = .unclean, .failure = .disk_unclean, .refused = "" },
    };
    for (cases) |case| {
        var h = try Harness.init();
        defer h.deinit();
        var ts: TestSys = .{};
        defer ts.deinit();
        const s = ts.ops();
        var fake: FakeBuild = .{ .mode = case.mode };
        defer fake.deinit();
        const cfg = h.config(&s, &fake);
        const report = try gpa.create(preflight.Report);
        defer gpa.destroy(report);
        const plan = try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64);
        const key = try keyOf(plan, &fixtures.packages_only_resolved);

        var build: builder.Report = .{};
        try testing.expectError(error.DiskRefused, builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build));
        try testing.expectEqual(case.failure, build.failure);
        try testing.expectEqualStrings(case.refused, build.refused);
        try testing.expect(!try h.published(&key));
        var path_buf: sys.PathBuf = undefined;
        try testing.expect(!fixtures.exists(try h.entry(&path_buf, &key, store.disk_file)));
        try testing.expect(!fixtures.exists(try h.entry(&path_buf, &key, store.disk_tmp_file)));
        try testing.expect(!fixtures.exists(try h.entry(&path_buf, &key, store.meta_file)));

        fake.mode = .ok;
        const built = try builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build);
        try testing.expect(built.built);
        try testing.expect(try h.published(&key));
        try testing.expectEqual(@as(u32, 2), fake.spawns.load(.acquire));
    }
}

test "each identity file a kept disk may not hold is one the check finds" {
    var h = try Harness.init();
    defer h.deinit();
    const hash: [nix.hash_hex_len]u8 = fixtures.sha_a.*;
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/disk.raw", .{h.tmp.path()});

    const built = try h.builtDisk(&hash);
    defer gpa.free(built);
    try fixtures.writeFile(path, built);
    var report: builder.Report = .{};
    try builder.checkDisk(gpa, path, &hash, &report);
    try testing.expectError(error.DiskRefused, builder.checkDisk(gpa, h.basePath(), &hash, &report));
    report = .{};
    try testing.expectError(error.DiskRefused, builder.checkDisk(gpa, path, fixtures.sha_b, &report));
    try testing.expectEqual(builder.Report.Failure.disk_unfinished, report.failure);

    const Planted = struct { dir: u64, name: []const u8, path: []const u8 };
    const planted = [_]Planted{
        .{ .dir = dbus_block, .name = "machine-id", .path = "/var/lib/dbus/machine-id" },
        .{ .dir = ssh_block, .name = "ssh_host_ed25519_key", .path = "/etc/ssh/ssh_host_ed25519_key" },
        .{ .dir = ssh_block, .name = "ssh_host_ed25519_key.pub", .path = "/etc/ssh/ssh_host_ed25519_key.pub" },
        .{ .dir = ssh_block, .name = "ssh_host_ecdsa_key", .path = "/etc/ssh/ssh_host_ecdsa_key" },
        .{ .dir = ssh_block, .name = "ssh_host_ecdsa_key.pub", .path = "/etc/ssh/ssh_host_ecdsa_key.pub" },
        .{ .dir = ssh_block, .name = "ssh_host_rsa_key", .path = "/etc/ssh/ssh_host_rsa_key" },
        .{ .dir = ssh_block, .name = "ssh_host_rsa_key.pub", .path = "/etc/ssh/ssh_host_rsa_key.pub" },
        .{ .dir = systemd_block, .name = "random-seed", .path = "/var/lib/systemd/random-seed" },
    };
    try testing.expectEqual(nix.identity_files.len, planted.len);
    for (planted, nix.identity_files) |plant, listed| {
        try testing.expectEqualStrings(listed, plant.path);
        const img = try gpa.dupe(u8, built);
        defer gpa.free(img);
        try image.makeFile(img, 25, 39, plant.dir, plant.name, "left behind");
        try fixtures.writeFile(path, img);
        report = .{};
        try testing.expectError(error.DiskRefused, builder.checkDisk(gpa, path, &hash, &report));
        try testing.expectEqual(builder.Report.Failure.disk_identity, report.failure);
        try testing.expectEqualStrings(plant.path, report.refused);
    }

    try fixtures.writeFile(path, "not a disk");
    report = .{};
    try testing.expectError(error.DiskRefused, builder.checkDisk(gpa, path, &hash, &report));
    try testing.expectEqual(builder.Report.Failure.disk_unclean, report.failure);
}

test "a build computer that cannot start, never ends, or is called off keeps nothing" {
    var h = try Harness.init();
    defer h.deinit();
    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64);
    const key = try keyOf(plan, &fixtures.packages_only_resolved);
    var build: builder.Report = .{};
    var path_buf: sys.PathBuf = undefined;

    {
        var fake: FakeBuild = .{ .mode = .cannot_start };
        defer fake.deinit();
        const cfg = h.config(&s, &fake);
        try testing.expectError(error.BuildFailed, builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build));
        try testing.expectEqual(builder.Report.Failure.runner, build.failure);
        try expectHolds(build.logTail(), "libkrun is not there");
        try testing.expectEqual(@as(u32, 0), fake.kills.load(.acquire));
    }
    {
        var fake: FakeBuild = .{ .mode = .hangs };
        defer fake.deinit();
        var cfg = h.config(&s, &fake);
        cfg.build_timeout_ms = 20;
        try testing.expectError(error.BuildTimedOut, builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build));
        try testing.expectEqual(builder.Report.Failure.timed_out, build.failure);
        try testing.expectEqual(@as(u32, 1), fake.kills.load(.acquire));
    }
    {
        var stop: std.atomic.Value(bool) = .init(false);
        var fake: FakeBuild = .{ .mode = .hangs, .stop_flag = &stop, .stop_after = 3 };
        defer fake.deinit();
        var cfg = h.config(&s, &fake);
        cfg.stopping = &stop;
        try testing.expectError(error.Cancelled, builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build));
        try testing.expectEqual(@as(u32, 1), fake.kills.load(.acquire));
        try testing.expectError(error.Cancelled, builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build));
        try testing.expectEqual(@as(u32, 1), fake.spawns.load(.acquire));
    }
    {
        var fake: FakeBuild = .{};
        defer fake.deinit();
        var cfg = h.config(&s, &fake);
        cfg.base_disk_path = "/nonexistent/base/disk.raw";
        try testing.expectError(error.BaseMissing, builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build));
        try testing.expectEqual(@as(u32, 0), fake.spawns.load(.acquire));
    }
    try testing.expect(!try h.published(&key));
    try testing.expect(!fixtures.exists(try h.entry(&path_buf, &key, store.disk_file)));
    try testing.expect(!fixtures.exists(try h.entry(&path_buf, &key, store.disk_tmp_file)));
    var dir_buf: sys.PathBuf = undefined;
    var fake: FakeBuild = .{};
    defer fake.deinit();
    const cfg = h.config(&s, &fake);
    try testing.expectError(error.NotBuilt, builder.stamp(gpa, &cfg, &key, try h.computer(&dir_buf, "c-0000000000000002"), askedOf(plan)));
}

test "what a stopped build left is removed by the next, and a disk kept for another base is built again" {
    var h = try Harness.init();
    defer h.deinit();
    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    var cfg = h.config(&s, &fake);
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64);
    const key = try keyOf(plan, &fixtures.packages_only_resolved);
    var build: builder.Report = .{};

    var path_buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "recipes", "recipes/cache" }) |dir| try sys.mkdirPrivate(try sys.pathZ(&path_buf, "{s}/{s}", .{ h.dataDir(), dir }));
    try sys.mkdirPrivate(try h.entry(&path_buf, &key, ""));
    for ([_][]const u8{ store.disk_tmp_file, "stamp-1f2e3d", ".new-abc123", store.disk_file }) |left| {
        try fixtures.writeFile(try h.entry(&path_buf, &key, left), "left by a build that was stopped");
    }
    try testing.expect(!try h.published(&key));

    const first = try builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build);
    try testing.expect(first.built);
    try testing.expect(try h.published(&key));
    // A recipe with only prebuilt free nixpkgs packages reaches only Nix's 5 base hosts.
    try testing.expectEqual(@as(usize, 5), fake.seen.host_count);
    for (fake.seen.hosts[0..fake.seen.host_count]) |host| {
        try testing.expect(!std.mem.eql(u8, host, "downloads.claude.ai"));
        try testing.expect(!std.mem.eql(u8, host, "release-assets.githubusercontent.com"));
    }
    const names = try h.entryNames(&key);
    defer gpa.free(names);
    try testing.expectEqualStrings(published_names, names);
    const kept = try fixtures.readFile(try h.entry(&path_buf, &key, store.disk_file));
    defer gpa.free(kept);
    const want = try h.builtDisk(&key.content_hash);
    defer gpa.free(want);
    try testing.expectEqualSlices(u8, want, kept);

    cfg.base_id = "base-2";
    const again = try builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build);
    try testing.expect(again.built);
    try testing.expectEqual(@as(u32, 2), fake.spawns.load(.acquire));
    try testing.expect(!try h.published(&key));
    try testing.expect(try store.published(&sys.real, gpa, h.dataDir(), &key, "base-2", small_disk));
    const found = try builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build);
    try testing.expect(!found.built);
    try testing.expectEqual(@as(u32, 2), fake.spawns.load(.acquire));

    const x86 = try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .x86_64);
    const x86_built = try builder.ensureBuilt(gpa, &cfg, x86, &fixtures.packages_only_resolved, &build);
    try testing.expect(x86_built.built);
    try testing.expectEqual(catalog.Arch.x86_64, x86_built.key.arch);
    try testing.expectEqualStrings(&key.content_hash, &x86_built.key.content_hash);
    const other = try smallPlan(report, fixtures.bare, &fixtures.bare_resolved, .arm64);
    const other_built = try builder.ensureBuilt(gpa, &cfg, other, &fixtures.bare_resolved, &build);
    try testing.expect(other_built.built);
    try testing.expect(!std.mem.eql(u8, &key.content_hash, &other_built.key.content_hash));
    try testing.expectEqual(@as(u32, 4), fake.spawns.load(.acquire));
}

const Struck = enum { fails, dies };

test "a build stopped at any call leaves no disk or the whole one, and the next build keeps it" {
    var resolved = try validFullResolved();
    defer resolved.deinit();
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try smallPlan(report, fixtures.full, &resolved.value, .arm64);
    const key = try keyOf(plan, &resolved.value);

    const calls: u64 = blk: {
        var h = try Harness.init();
        defer h.deinit();
        var ts: TestSys = .{};
        defer ts.deinit();
        const s = ts.ops();
        var fake: FakeBuild = .{};
        defer fake.deinit();
        const cfg = h.config(&s, &fake);
        var build: builder.Report = .{};
        _ = try builder.ensureBuilt(gpa, &cfg, plan, &resolved.value, &build);
        break :blk ts.calls;
    };
    try testing.expect(calls > 30);

    var kept_none: usize = 0;
    var kept_whole: usize = 0;
    for ([_]Struck{ .fails, .dies }) |how| {
        var k: u64 = 1;
        while (k <= calls) : (k += 1) {
            var h = try Harness.init();
            defer h.deinit();
            var fake: FakeBuild = .{};
            defer fake.deinit();
            const want = try h.builtDisk(&key.content_hash);
            defer gpa.free(want);
            var disk_buf: sys.PathBuf = undefined;
            const disk_path = try h.entry(&disk_buf, &key, store.disk_file);

            var ts: TestSys = .{ .fail_at = k, .dies = how == .dies };
            defer ts.deinit();
            const s = ts.ops();
            const cfg = h.config(&s, &fake);
            var build: builder.Report = .{};
            const done = if (builder.ensureBuilt(gpa, &cfg, plan, &resolved.value, &build)) |_| true else |_| false;

            if (fixtures.exists(disk_path)) {
                const kept = try fixtures.readFile(disk_path);
                defer gpa.free(kept);
                try testing.expectEqualSlices(u8, want, kept);
                try testing.expect(try h.published(&key));
                kept_whole += 1;
            } else {
                try testing.expect(!try h.published(&key));
                kept_none += 1;
            }
            if (done) try testing.expect(try h.published(&key));

            var next: TestSys = .{};
            defer next.deinit();
            const next_s = next.ops();
            const next_cfg = h.config(&next_s, &fake);
            _ = try builder.ensureBuilt(gpa, &next_cfg, plan, &resolved.value, &build);
            try testing.expect(try h.published(&key));
            const kept = try fixtures.readFile(disk_path);
            defer gpa.free(kept);
            try testing.expectEqualSlices(u8, want, kept);
            const names = try h.entryNames(&key);
            defer gpa.free(names);
            try testing.expectEqualStrings(published_names, names);
            try testing.expect(fake.spawns.load(.acquire) <= 2);
            var dir_buf: sys.PathBuf = undefined;
            _ = try builder.stamp(gpa, &next_cfg, &key, try h.computer(&dir_buf, "c-0000000000000003"), askedOf(plan));
        }
    }
    try testing.expect(kept_none > 0);
    try testing.expect(kept_whole > 0);
}

test "a copy for a computer stopped at any call leaves the folder with no disk or the whole one" {
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64);
    const key = try keyOf(plan, &fixtures.packages_only_resolved);

    var h = try Harness.init();
    defer h.deinit();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    var disk_buf: sys.PathBuf = undefined;
    const kept_path = try h.entry(&disk_buf, &key, store.disk_file);
    {
        var ts: TestSys = .{};
        defer ts.deinit();
        const s = ts.ops();
        const cfg = h.config(&s, &fake);
        var build: builder.Report = .{};
        _ = try builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build);
    }
    const kept = try fixtures.readFile(kept_path);
    defer gpa.free(kept);

    const calls: u64 = blk: {
        var ts: TestSys = .{};
        defer ts.deinit();
        const s = ts.ops();
        const cfg = h.config(&s, &fake);
        var dir_buf: sys.PathBuf = undefined;
        _ = try builder.stamp(gpa, &cfg, &key, try h.computer(&dir_buf, "measure"), askedOf(plan));
        break :blk ts.calls;
    };
    try testing.expect(calls > 10);

    var with_disk: usize = 0;
    var without: usize = 0;
    var name_buf: [32]u8 = undefined;
    for ([_]Struck{ .fails, .dies }) |how| {
        var k: u64 = 1;
        while (k <= calls) : (k += 1) {
            var ts: TestSys = .{ .fail_at = k, .dies = how == .dies };
            defer ts.deinit();
            const s = ts.ops();
            const cfg = h.config(&s, &fake);
            var dir_buf: sys.PathBuf = undefined;
            const dir = try h.computer(&dir_buf, try std.fmt.bufPrint(&name_buf, "{t}-{d}", .{ how, k }));
            const done = if (builder.stamp(gpa, &cfg, &key, dir, askedOf(plan))) |_| true else |_| false;

            var path_buf: sys.PathBuf = undefined;
            const computer_disk = try sys.pathZ(&path_buf, "{s}/disk.raw", .{dir});
            if (fixtures.exists(computer_disk)) {
                const disk = try fixtures.readFile(computer_disk);
                defer gpa.free(disk);
                try testing.expectEqualSlices(u8, kept, disk[0..kept.len]);
                try testing.expectEqual(@as(usize, 1024 * 1024), disk.len);
                var token_buf: sys.PathBuf = undefined;
                const token = try fixtures.readFile(try sys.pathZ(&token_buf, "{s}/fork.token", .{dir}));
                defer gpa.free(token);
                try testing.expectEqual(@as(usize, builder.token_len), token.len);
                try testing.expectEqual(@as(?machine.Machine, askedOf(plan).machine), try machine.read(&sys.real, dir));
                with_disk += 1;
            } else {
                try testing.expect(!done);
                without += 1;
            }
            const kept_now = try fixtures.readFile(kept_path);
            defer gpa.free(kept_now);
            try testing.expectEqualSlices(u8, kept, kept_now);
        }
    }
    try testing.expect(with_disk > 0);
    try testing.expect(without > 0);

    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    const cfg = h.config(&s, &fake);
    var dir_buf: sys.PathBuf = undefined;
    _ = try builder.stamp(gpa, &cfg, &key, try h.computer(&dir_buf, "after"), askedOf(plan));
    const names = try h.entryNames(&key);
    defer gpa.free(names);
    try testing.expectEqualStrings(published_names, names);
    try testing.expectEqual(@as(u32, 1), fake.spawns.load(.acquire));
}

const Caller = struct {
    h: *const Harness,
    fake: *FakeBuild,
    plan: *const preflight.Plan,
    built: ?bool = null,

    fn run(c: *Caller) void {
        var ts: TestSys = .{};
        defer ts.deinit();
        const s = ts.ops();
        const cfg = c.h.config(&s, c.fake);
        var build: builder.Report = .{};
        const entry = builder.ensureBuilt(gpa, &cfg, c.plan, &fixtures.packages_only_resolved, &build) catch |err| {
            std.debug.print("a caller's build failed: {t}\n", .{err});
            return;
        };
        c.built = entry.built;
    }
};

test "two callers at once build a recipe once, and the second finds it kept" {
    var h = try Harness.init();
    defer h.deinit();
    var fake: FakeBuild = .{ .running_polls = 40 };
    defer fake.deinit();
    fake.base = h.base;
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64);

    var callers = [_]Caller{ .{ .h = &h, .fake = &fake, .plan = plan }, .{ .h = &h, .fake = &fake, .plan = plan } };
    var threads: [callers.len]std.Thread = undefined;
    for (&threads, &callers) |*thread, *caller| thread.* = try std.Thread.spawn(.{}, Caller.run, .{caller});
    for (threads) |thread| thread.join();

    try testing.expectEqual(@as(u32, 1), fake.spawns.load(.acquire));
    const first_built = callers[0].built orelse return error.TestUnexpectedResult;
    const second_built = callers[1].built orelse return error.TestUnexpectedResult;
    try testing.expect(first_built != second_built);
    const key = try keyOf(plan, &fixtures.packages_only_resolved);
    try testing.expect(try h.published(&key));
}

test "a kept disk is still there after a restart gave the volume another device number and there is no network" {
    var h = try Harness.init();
    defer h.deinit();
    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    var cfg = h.config(&s, &fake);
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64);
    var build: builder.Report = .{};

    // Kept by a Ravine that wrote the device's number before the rest of what names the base disk.
    const info = try sys.stat(h.basePath());
    var before_buf: [store.base_id_max]u8 = undefined;
    cfg.base_id = try std.fmt.bufPrint(&before_buf, "{x}:{x}:{x}:{x}", .{ info.dev, info.ino, info.size, info.mtime_ns });
    const first = try builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build);
    var now_buf: [store.base_id_max]u8 = undefined;
    cfg.base_id = try std.fmt.bufPrint(&now_buf, "{x}:{x}:{x}", .{ info.ino, info.size, info.mtime_ns });
    fake.mode = .cannot_start;
    const again = try builder.ensureBuilt(gpa, &cfg, plan, &fixtures.packages_only_resolved, &build);
    try testing.expect(!again.built);
    var path_buf: sys.PathBuf = undefined;
    try testing.expect(store.nonEmptyFile(&sys.real, try h.entry(&path_buf, &first.key, store.disk_file)));

    // Another base disk is another one, whatever part of the four it differs in.
    for ([_][3]u64{ .{ info.ino + 1, info.size, 1 }, .{ info.ino, info.size + 1, 1 }, .{ info.ino, info.size, 2 } }) |other| {
        var other_buf: [store.base_id_max]u8 = undefined;
        const id = try std.fmt.bufPrint(&other_buf, "{x}:{x}:{x}", .{ other[0], other[1], info.mtime_ns + other[2] - 1 });
        try testing.expect(!try store.published(&sys.real, gpa, h.dataDir(), &first.key, id, small_disk));
    }
}

test "non-CoW fallback copy aborts promptly on stopping and unlinks destination" {
    var h = try Harness.init();
    defer h.deinit();
    var ts: TestSys = .{};
    defer ts.deinit();
    const s = ts.ops();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    var plan = (try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64)).*;
    plan.disk_mib = 3; // 3 MiB kept disk -> 3 fallback 1 MiB chunks.
    const cfg_build = h.config(&s, &fake);
    var build: builder.Report = .{};
    const entry = try builder.ensureBuilt(gpa, &cfg_build, &plan, &fixtures.packages_only_resolved, &build);

    var comp_buf: sys.PathBuf = undefined;
    const comp_dir = try h.computer(&comp_buf, "cancel-copy");

    const CancelHook = struct {
        ts: *TestSys,
        stopping: *std.atomic.Value(bool),
        chunks: usize = 0,

        fn writeAll(ctx: *anyopaque, fd: sys.Fd, bytes: []const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try sys.real.writeAll(fd, bytes);
            if (bytes.len == 1024 * 1024) {
                self.chunks += 1;
                self.stopping.store(true, .release);
            }
        }
        fn open(ctx: *anyopaque, path: [:0]const u8, mode: sys.OpenMode) sys.OpenError!sys.Fd {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.open(self.ts, path, mode);
        }
        fn openAt(ctx: *anyopaque, dir: sys.Fd, name: [:0]const u8, mode: sys.OpenMode) sys.OpenError!sys.Fd {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.openAt(self.ts, dir, name, mode);
        }
        fn openDir(ctx: *anyopaque, path: [:0]const u8) sys.OpenError!sys.Fd {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.openDir(self.ts, path);
        }
        fn openDirAt(ctx: *anyopaque, dir: sys.Fd, name: [:0]const u8) sys.OpenError!sys.Fd {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.openDirAt(self.ts, dir, name);
        }
        fn close(ctx: *anyopaque, fd: sys.Fd) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            TestSys.vtable.close(self.ts, fd);
        }
        fn pwriteAll(ctx: *anyopaque, fd: sys.Fd, bytes: []const u8, offset: u64) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.pwriteAll(self.ts, fd, bytes, offset);
        }
        fn readFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8) sys.ReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.readFull(self.ts, fd, buf);
        }
        fn preadFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8, offset: u64) sys.ReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.preadFull(self.ts, fd, buf, offset);
        }
        fn flush(ctx: *anyopaque, fd: sys.Fd) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.flush(self.ts, fd);
        }
        fn flushDir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.flushDir(self.ts, path);
        }
        fn flushDirFd(ctx: *anyopaque, fd: sys.Fd) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.flushDirFd(self.ts, fd);
        }
        fn truncate(ctx: *anyopaque, fd: sys.Fd, len: u64) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.truncate(self.ts, fd, len);
        }
        fn unlink(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.unlink(self.ts, path);
        }
        fn unlinkAt(ctx: *anyopaque, dir: sys.Fd, name: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.unlinkAt(self.ts, dir, name);
        }
        fn rmdir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.rmdir(self.ts, path);
        }
        fn rmdirAt(ctx: *anyopaque, dir: sys.Fd, name: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.rmdirAt(self.ts, dir, name);
        }
        fn rename(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.rename(self.ts, from, to);
        }
        fn renameAt(ctx: *anyopaque, from_dir: sys.Fd, from: [:0]const u8, to_dir: sys.Fd, to: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.renameAt(self.ts, from_dir, from, to_dir, to);
        }
        fn renamePreserveAt(ctx: *anyopaque, from_dir: sys.Fd, from: [:0]const u8, to_dir: sys.Fd, to: [:0]const u8) (sys.WriteError || error{AlreadyExists})!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.renamePreserveAt(self.ts, from_dir, from, to_dir, to);
        }
        fn renameOrSwap(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!sys.Placed {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.renameOrSwap(self.ts, from, to);
        }
        fn renameOrSwapAt(ctx: *anyopaque, dir: sys.Fd, from: [:0]const u8, to: [:0]const u8) sys.WriteError!sys.Placed {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.renameOrSwapAt(self.ts, dir, from, to);
        }
        fn mkdirPrivate(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.mkdirPrivate(self.ts, path);
        }
        fn mkdirExclusive(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.mkdirExclusive(self.ts, path);
        }
        fn mkdirExclusiveAt(ctx: *anyopaque, dir: sys.Fd, name: [:0]const u8) sys.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.mkdirExclusiveAt(self.ts, dir, name);
        }
        fn stat(ctx: *anyopaque, path: [:0]const u8) sys.OpenError!sys.Info {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.stat(self.ts, path);
        }
        fn statAt(ctx: *anyopaque, dir: sys.Fd, name: [:0]const u8) sys.OpenError!sys.Info {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.statAt(self.ts, dir, name);
        }
        fn fstat(ctx: *anyopaque, fd: sys.Fd) sys.ReadError!sys.Info {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.fstat(self.ts, fd);
        }
        fn listDir(ctx: *anyopaque, a: std.mem.Allocator, path: [:0]const u8) (sys.OpenError || error{OutOfMemory})![][]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.listDir(self.ts, a, path);
        }
        fn filesAmong(ctx: *anyopaque, path: [:0]const u8, names: []const []const u8) sys.OpenError!?u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.filesAmong(self.ts, path, names);
        }
        fn filesAmongAt(ctx: *anyopaque, dir: sys.Fd, leaf: [:0]const u8, names: []const []const u8) sys.OpenError!?u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.filesAmongAt(self.ts, dir, leaf, names);
        }
        fn lockExclusive(ctx: *anyopaque, fd: sys.Fd) sys.LockError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.lockExclusive(self.ts, fd);
        }
        fn realpath(ctx: *anyopaque, path: [:0]const u8, out: *[sys.path_max]u8) sys.OpenError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.realpath(self.ts, path, out);
        }
        fn geteuid(ctx: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.geteuid(self.ts);
        }
        fn wallNs(ctx: *anyopaque) sys.ClockError!i64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.wallNs(self.ts);
        }
        fn awakeNs(ctx: *anyopaque) sys.ClockError!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.awakeNs(self.ts);
        }
        fn randomBytes(ctx: *anyopaque, buf: []u8) sys.EntropyError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return TestSys.vtable.randomBytes(self.ts, buf);
        }
        const vtable: sys.Sys.VTable = .{
            .open = open,
            .openAt = openAt,
            .openDir = openDir,
            .openDirAt = openDirAt,
            .close = close,
            .writeAll = writeAll,
            .pwriteAll = pwriteAll,
            .readFull = readFull,
            .preadFull = preadFull,
            .flush = flush,
            .flushDir = flushDir,
            .flushDirFd = flushDirFd,
            .truncate = truncate,
            .unlink = unlink,
            .unlinkAt = unlinkAt,
            .rmdir = rmdir,
            .rmdirAt = rmdirAt,
            .rename = rename,
            .renameAt = renameAt,
            .renamePreserveAt = renamePreserveAt,
            .renameOrSwap = renameOrSwap,
            .renameOrSwapAt = renameOrSwapAt,
            .mkdirPrivate = mkdirPrivate,
            .mkdirExclusive = mkdirExclusive,
            .mkdirExclusiveAt = mkdirExclusiveAt,
            .stat = stat,
            .statAt = statAt,
            .fstat = fstat,
            .listDir = listDir,
            .filesAmong = filesAmong,
            .filesAmongAt = filesAmongAt,
            .lockExclusive = lockExclusive,
            .realpath = realpath,
            .geteuid = geteuid,
            .wallNs = wallNs,
            .awakeNs = awakeNs,
            .randomBytes = randomBytes,
        };
    };

    var stopping: std.atomic.Value(bool) = .init(false);
    var hook: CancelHook = .{ .ts = &ts, .stopping = &stopping };
    const cancel_sys: sys.Sys = .{ .ctx = &hook, .vtable = &CancelHook.vtable };
    var cfg_stamp = h.config(&cancel_sys, &fake);
    cfg_stamp.stopping = &stopping;

    var asked = builder.Asked.of(plan.recipe);
    asked.disk_mib = 3;
    try testing.expectError(error.Cancelled, builder.stamp(gpa, &cfg_stamp, &entry.key, comp_dir, asked));
    try testing.expectEqual(@as(usize, 1), hook.chunks);

    // Neither destination disk.raw nor any stamp-* temp file remains.
    var disk_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&disk_buf, "{s}/{s}", .{ comp_dir, store.disk_file })));
    const entry_names = try h.entryNames(&entry.key);
    defer gpa.free(entry_names);
    try testing.expect(std.mem.indexOf(u8, entry_names, "stamp-") == null);
}

test "HIGH-2: builder.stamp does not overwrite disk.raw created mid-stamp or follow swapped parent symlink" {
    const c = std.c;
    var h = try Harness.init();
    defer h.deinit();
    var fake: FakeBuild = .{};
    defer fake.deinit();
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = try smallPlan(report, fixtures.packages_only, &fixtures.packages_only_resolved, .arm64);
    var build: builder.Report = .{};
    var init_cfg = h.config(&sys.real, &fake);
    const built = try builder.ensureBuilt(gpa, &init_cfg, plan, &fixtures.packages_only_resolved, &build);

    // 1. Mid-stamp race: disk.raw appears while copy/grow is in flight -> must return AlreadyThere and preserve it.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try h.computer(&dir_buf, "race-disk");
        const RaceHook = struct {
            vtable: sys.Sys.VTable,
            dir: [:0]const u8,
            fired: bool = false,

            fn truncate(ctx: *anyopaque, fd: sys.Fd, len: u64) sys.WriteError!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (!self.fired) {
                    self.fired = true;
                    sys.writeFileAtomic(self.dir, "disk.raw", "preserve-existing-disk") catch return error.WriteFailed;
                }
                return sys.real.truncate(fd, len);
            }
        };
        var hook: RaceHook = .{ .vtable = sys.real.vtable.*, .dir = dir };
        hook.vtable.truncate = RaceHook.truncate;
        const s: sys.Sys = .{ .ctx = &hook, .vtable = &hook.vtable };
        const cfg = h.config(&s, &fake);
        try testing.expectError(error.AlreadyThere, builder.stamp(gpa, &cfg, &built.key, dir, .{ .disk_mib = 3, .machine = askedOf(plan).machine }));
        try testing.expect(hook.fired);
        var p_buf: sys.PathBuf = undefined;
        const kept = try fixtures.readFile(try sys.pathZ(&p_buf, "{s}/disk.raw", .{dir}));
        defer gpa.free(kept);
        try testing.expectEqualStrings("preserve-existing-disk", kept);
    }

    // 2. Mid-stamp parent symlink swap: parent renamed away and replaced with symlink to victim dir.
    {
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        var raw_buf: sys.PathBuf = undefined;
        const raw = try sys.pathZ(&raw_buf, "/tmp/ravine-stamp-swap-{x}", .{std.mem.readInt(u64, &rnd, .little)});
        try sys.mkdirExclusive(raw);
        defer sys.removeTreeQuiet(gpa, raw, 6);
        var real_buf: [sys.path_max]u8 = undefined;
        const base = try sys.realpath(raw, &real_buf);
        var parent_buf: sys.PathBuf = undefined;
        const parent = try sys.pathZ(&parent_buf, "{s}/parent", .{base});
        var moved_buf: sys.PathBuf = undefined;
        const moved = try sys.pathZ(&moved_buf, "{s}/moved", .{base});
        var victim_buf: sys.PathBuf = undefined;
        const victim = try sys.pathZ(&victim_buf, "{s}/victim", .{base});
        try sys.mkdirExclusive(parent);
        try sys.mkdirExclusive(victim);
        var target_buf: sys.PathBuf = undefined;
        const target = try sys.pathZ(&target_buf, "{s}/c1", .{parent});
        try sys.mkdirExclusive(target);
        var vc_buf: sys.PathBuf = undefined;
        const victim_c1 = try sys.pathZ(&vc_buf, "{s}/c1", .{victim});
        try sys.mkdirExclusive(victim_c1);

        const SwapHook = struct {
            vtable: sys.Sys.VTable,
            parent: [:0]const u8,
            moved: [:0]const u8,
            victim: [:0]const u8,
            fired: bool = false,

            fn truncate(ctx: *anyopaque, fd: sys.Fd, len: u64) sys.WriteError!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (!self.fired) {
                    self.fired = true;
                    _ = c.rename(self.parent.ptr, self.moved.ptr);
                    _ = c.symlink(self.victim.ptr, self.parent.ptr);
                }
                return sys.real.truncate(fd, len);
            }
        };
        var hook: SwapHook = .{ .vtable = sys.real.vtable.*, .parent = parent, .moved = moved, .victim = victim };
        hook.vtable.truncate = SwapHook.truncate;
        const s: sys.Sys = .{ .ctx = &hook, .vtable = &hook.vtable };
        const cfg = h.config(&s, &fake);
        _ = try builder.stamp(gpa, &cfg, &built.key, target, .{ .disk_mib = 3, .machine = askedOf(plan).machine });
        try testing.expect(hook.fired);

        var p_buf: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/disk.raw", .{victim_c1})));
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/machine.json", .{victim_c1})));
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/fork.token", .{victim_c1})));
        _ = try sys.stat(try sys.pathZ(&p_buf, "{s}/c1/disk.raw", .{moved}));
    }
}
