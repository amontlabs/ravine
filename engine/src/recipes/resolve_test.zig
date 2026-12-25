//! The resolver (`resolve.zig`): reading `resolved.json` from ext4, untrusted JSON validation,
//! exact-pin survival & coalescing on update, single-package updates, refusal cases, and
//! isolated-VM resolution via a stand-in `BuildRunner`.

const std = @import("std");
const io = @import("io");
const storage = @import("storage");
const resolve = @import("resolve.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");
const builder = @import("builder.zig");
const store = @import("store.zig");
const preflight = @import("preflight.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;
const sys = io.sys;
const image = storage.image;

fn read(source: []const u8) !*toml.Recipe {
    const recipe = try gpa.create(toml.Recipe);
    errdefer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, source, &diag);
    return recipe;
}

const recipe_update_src =
    \\system = "ubuntu-26.04"
    \\
    \\[packages]
    \\nodejs_26 = "latest"
    \\lychee = "0.24.2"
    \\codex = "github:openai/codex"
    \\
;

const initial_guest_json =
    \\{
    \\  "nixpkgs_head": { "rev": "
++ fixtures.rev_a ++ "\", \"nar_hash\": \"" ++ fixtures.nar_a ++ "\" },\n" ++
    \\  "packages": [
    \\    {
    \\      "name": "codex", "status": "ok", "version": "0.177.4",
    \\      "arm64": { "url": "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-aarch64-unknown-linux-musl.tar.gz", "sha256": "
++ fixtures.sha_b ++ "\", \"hosts\": [\"github.com\", \"release-assets.githubusercontent.com\"] },\n" ++
    \\      "x86_64": { "url": "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-x86_64-unknown-linux-musl.tar.gz", "sha256": "
++ fixtures.sha_a ++ "\", \"hosts\": [\"github.com\", \"release-assets.githubusercontent.com\"] }\n" ++
    \\    },
    \\    { "name": "lychee", "status": "ok", "version": "0.24.2", "unfree": false, "arm64": { "prebuilt": true }, "x86_64": { "prebuilt": true } },
    \\    { "name": "nodejs_26", "status": "ok", "version": "26.14.0", "unfree": false, "arm64": { "prebuilt": true }, "x86_64": { "prebuilt": true } }
    \\  ]
    \\}
;

const moved_guest_json =
    \\{
    \\  "nixpkgs_head": { "rev": "
++ fixtures.rev_b ++ "\", \"nar_hash\": \"" ++ fixtures.nar_b ++ "\" },\n" ++
    \\  "packages": [
    \\    {
    \\      "name": "codex", "status": "ok", "version": "0.179.0",
    \\      "arm64": { "url": "https://github.com/openai/codex/releases/download/rust-v0.179.0/codex-aarch64-unknown-linux-musl.tar.gz", "sha256": "
++ fixtures.sha_d ++ "\", \"hosts\": [\"github.com\", \"release-assets.githubusercontent.com\"] },\n" ++
    \\      "x86_64": { "url": "https://github.com/openai/codex/releases/download/rust-v0.179.0/codex-x86_64-unknown-linux-musl.tar.gz", "sha256": "
++ fixtures.sha_c ++ "\", \"hosts\": [\"github.com\", \"release-assets.githubusercontent.com\"] }\n" ++
    \\    },
    \\    { "name": "lychee", "status": "ok", "version": "0.25.0", "unfree": false, "arm64": { "prebuilt": true }, "x86_64": { "prebuilt": true } },
    \\    { "name": "nodejs_26", "status": "ok", "version": "26.15.1", "unfree": false, "arm64": { "prebuilt": true }, "x86_64": { "prebuilt": true } }
    \\  ]
    \\}
;

test "update moves latest packages forward while keeping pinned nixpkgs packages on their earlier commit" {
    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var report: resolve.Report = .{};

    // Initial add locks all three on commit_a.
    var first = try resolve.parseAndMerge(gpa, recipe, null, .add, .all, initial_guest_json, &report);
    defer first.deinit();
    try testing.expectEqual(@as(usize, 1), first.value.nixpkgs.len);
    try testing.expectEqualStrings(fixtures.rev_a, &first.value.nixpkgs[0].rev);

    // Full update: nixpkgs-unstable moved to commit_b with nodejs_26 26.15.1 and lychee 0.25.0,
    // and codex moved to 0.179.0. Pinned lychee 0.24.2 stays on commit_a instead of blocking!
    var updated = try resolve.parseAndMerge(gpa, recipe, &first.value, .update, .all, moved_guest_json, &report);
    defer updated.deinit();
    try testing.expectEqual(@as(usize, 2), updated.value.nixpkgs.len);
    try testing.expectEqualStrings(fixtures.rev_b, &updated.value.nixpkgs[0].rev);
    try testing.expectEqualStrings(fixtures.rev_a, &updated.value.nixpkgs[1].rev);

    const codex = updated.value.findPackage("codex").?;
    try testing.expectEqualStrings("0.179.0", codex.version);
    const node = updated.value.findPackage("nodejs_26").?;
    try testing.expectEqualStrings("26.15.1", node.version);
    try testing.expectEqual(@as(u8, 0), node.kind.nixpkgs.nixpkgs_index);
    const lychee = updated.value.findPackage("lychee").?;
    try testing.expectEqualStrings("0.24.2", lychee.version);
    try testing.expectEqual(@as(u8, 1), lychee.kind.nixpkgs.nixpkgs_index);

    // Single-package update of `codex` moves ONLY `codex`, keeping commit_a and nodejs_26 26.14.0.
    var one = try resolve.parseAndMerge(gpa, recipe, &first.value, .update, .{ .one = "codex" }, moved_guest_json, &report);
    defer one.deinit();
    try testing.expectEqual(@as(usize, 1), one.value.nixpkgs.len);
    try testing.expectEqualStrings(fixtures.rev_a, &one.value.nixpkgs[0].rev);
    try testing.expectEqualStrings("0.179.0", one.value.findPackage("codex").?.version);
    try testing.expectEqualStrings("26.14.0", one.value.findPackage("nodejs_26").?.version);
    try testing.expectEqualStrings("0.24.2", one.value.findPackage("lychee").?.version);
}

test "parseAndMerge refuses unmet pins on fresh add, ambiguous assets, unstated downloads and fork commits" {
    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var report: resolve.Report = .{};

    // Fresh add where nixpkgs holds 0.25.0 for pinned lychee = "0.24.2" -> PinUnsatisfied.
    try testing.expectError(error.PinUnsatisfied, resolve.parseAndMerge(gpa, recipe, null, .add, .all, moved_guest_json, &report));
    try testing.expectEqualStrings("lychee", report.package());
    try testing.expect(std.mem.indexOf(u8, report.detail(), "0.24.2") != null);

    // Ambiguous GitHub release asset.
    const ambig_json =
        "{\"nixpkgs_head\":{\"rev\":\"" ++ fixtures.rev_a ++ "\",\"nar_hash\":\"" ++ fixtures.nar_a ++ "\"}," ++
        "\"packages\":[{\"name\":\"codex\",\"status\":\"ambiguous_asset\",\"detail\":\"multiple arm64 assets matched: a.tar.gz, b.tar.gz\"}]}";
    try testing.expectError(error.AmbiguousAsset, resolve.parseAndMerge(gpa, recipe, null, .add, .all, ambig_json, &report));
    try testing.expectEqualStrings("codex", report.package());

    // Unstated downloads / uncached compile.
    const unstated_json =
        "{\"nixpkgs_head\":{\"rev\":\"" ++ fixtures.rev_a ++ "\",\"nar_hash\":\"" ++ fixtures.nar_a ++ "\"}," ++
        "\"packages\":[" ++
        "{\"name\":\"codex\",\"status\":\"ok\",\"version\":\"0.177.4\",\"arm64\":{\"url\":\"https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-arm64.tar.gz\",\"sha256\":\"" ++ fixtures.sha_b ++ "\",\"hosts\":[\"github.com\"]}}," ++
        "{\"name\":\"lychee\",\"status\":\"unstated_downloads\",\"detail\":\"requires building 12 uncached derivations from source\"}" ++
        "]}";
    try testing.expectError(error.UnstatedDownloads, resolve.parseAndMerge(gpa, recipe, null, .add, .all, unstated_json, &report));
    try testing.expectEqualStrings("lychee", report.package());

    // Explicit nixpkgs commit not on branch -> BranchUnverified.
    const explicit_recipe = try read("system = \"ubuntu-26.04\"\n[packages]\nlychee = { version = \"0.24.2\", nixpkgs = \"" ++ fixtures.rev_b ++ "\" }\n");
    defer gpa.destroy(explicit_recipe);
    const fork_json =
        "{\"nixpkgs_head\":{\"rev\":\"" ++ fixtures.rev_a ++ "\",\"nar_hash\":\"" ++ fixtures.nar_a ++ "\"}," ++
        "\"explicit_commits\":[{\"rev\":\"" ++ fixtures.rev_b ++ "\",\"nar_hash\":\"" ++ fixtures.nar_b ++ "\",\"on_branch\":false}],\"packages\":[]}";
    try testing.expectError(error.BranchUnverified, resolve.parseAndMerge(gpa, explicit_recipe, null, .add, .all, fork_json, &report));
}

test "readExt4RegularFile reads resolved.json from a clean ext4 image and refuses missing or oversized files" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();

    const img = try gpa.alloc(u8, 64 * image.block_size);
    defer gpa.free(img);
    try image.format(img, true);
    try image.makeDir(img, 11, 25, image.root_ino, image.root_block, "var");
    try image.makeDir(img, 12, 26, 11, 25, "lib");
    try image.makeDir(img, 13, 27, 12, 26, "ravine");
    try image.makeDir(img, 14, 28, 13, 27, "recipe");
    try image.makeFile(img, 15, 29, 28, "resolved.json", initial_guest_json);

    var path_buf: sys.PathBuf = undefined;
    const disk = try sys.pathZ(&path_buf, "{s}/disk.raw", .{tmp.path()});
    try fixtures.writeFile(disk, img);

    const bytes = try resolve.readExt4RegularFile(gpa, disk, resolve.guest_output_path, resolve.output_max);
    defer gpa.free(bytes);
    try testing.expectEqualStrings(initial_guest_json, bytes);

    try testing.expectError(error.NotFound, resolve.readExt4RegularFile(gpa, disk, "/var/lib/ravine/recipe/missing.json", resolve.output_max));
    try testing.expectError(error.TooLarge, resolve.readExt4RegularFile(gpa, disk, resolve.guest_output_path, 10));
}

test "resolveInVm runs the stand-in resolve computer, reads resolved.json, and removes the transient disk" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();

    const base_img = try gpa.alloc(u8, 64 * image.block_size);
    defer gpa.free(base_img);
    try image.format(base_img, true);
    try image.makeDir(base_img, 11, 25, image.root_ino, image.root_block, "var");
    try image.makeDir(base_img, 12, 26, 11, 25, "lib");
    try image.makeDir(base_img, 13, 27, 12, 26, "ravine");
    try image.makeDir(base_img, 14, 28, 13, 27, "recipe");

    var base_buf: sys.PathBuf = undefined;
    const base_path = try sys.pathZ(&base_buf, "{s}/base.raw", .{tmp.path()});
    try fixtures.writeFile(base_path, base_img);

    const FakeResolve = struct {
        spawns: u32 = 0,
        saw_release_assets: bool = false,

        fn spawn(ctx: *anyopaque, launch: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.spawns += 1;
            for (launch.allow_hosts) |h| {
                if (std.mem.eql(u8, h, "release-assets.githubusercontent.com")) self.saw_release_assets = true;
            }
            const img = fixtures.readFile(launch.disk_path) catch return error.RunnerFailed;
            defer gpa.free(img);
            image.makeFile(img, 15, 29, 28, "resolved.json", initial_guest_json) catch return error.RunnerFailed;
            fixtures.writeFile(launch.disk_path, img) catch return error.RunnerFailed;
            return .{ .ctx = self, .poll_fn = poll, .kill_and_wait_fn = kill };
        }
        fn poll(_: *anyopaque) builder.ChildStatus {
            return .exited_ok;
        }
        fn kill(_: *anyopaque) void {}
    };

    var fake: FakeResolve = .{};
    const cfg: builder.Config = .{
        .data_dir = tmp.path(),
        .base_disk_path = base_path,
        .base_id = "base-1",
        .runner = .{ .ctx = &fake, .spawn_fn = FakeResolve.spawn },
        .poll_ms = 1,
    };

    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var vm: resolve.VmResolver = .{ .cfg = &cfg };
    var report: resolve.Report = .{};
    var resolved = try vm.resolver().resolve(gpa, recipe, null, .add, .all, &report);
    defer resolved.deinit();

    try testing.expectEqual(@as(u32, 1), fake.spawns);
    try testing.expect(fake.saw_release_assets);
    try testing.expectEqualStrings("0.177.4", resolved.value.findPackage("codex").?.version);
    try testing.expectEqualStrings("0.24.2", resolved.value.findPackage("lychee").?.version);

    // Transient resolve disk, script and log were cleaned up.
    var rdir_buf: sys.PathBuf = undefined;
    const rdir = try sys.pathZ(&rdir_buf, "{s}/recipes/resolve", .{tmp.path()});
    const leftover = try sys.listDir(gpa, rdir);
    defer sys.freeNames(gpa, leftover);
    try testing.expectEqual(@as(usize, 0), leftover.len);
}

test "resolveInVm reads guest resolve.log from ext4 when resolved.json is missing" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();

    const base_img = try gpa.alloc(u8, 64 * image.block_size);
    defer gpa.free(base_img);
    try image.format(base_img, true);
    try image.makeDir(base_img, 11, 25, image.root_ino, image.root_block, "var");
    try image.makeDir(base_img, 12, 26, 11, 25, "lib");
    try image.makeDir(base_img, 13, 27, 12, 26, "ravine");
    try image.makeDir(base_img, 14, 28, 13, 27, "recipe");

    var base_buf: sys.PathBuf = undefined;
    const base_path = try sys.pathZ(&base_buf, "{s}/base.raw", .{tmp.path()});
    try fixtures.writeFile(base_path, base_img);

    const FailingResolve = struct {
        saw_network_stage: bool = false,
        saw_batch_eval: bool = false,

        fn spawn(ctx: *anyopaque, launch: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.saw_network_stage = std.mem.indexOf(u8, launch.script, "stage='network'") != null;
            self.saw_batch_eval = std.mem.indexOf(u8, launch.script, "eval_nixpkgs_batch") != null and
                std.mem.indexOf(u8, launch.script, "nix_attrs = \"[\" + \" \".join(") != null and
                std.mem.indexOf(u8, launch.script, "builtins.unsafeDiscardStringContext") != null and
                std.mem.indexOf(u8, launch.script, "\"extra-platforms\", \"aarch64-linux x86_64-linux\"") != null and
                std.mem.indexOf(u8, launch.script, "env.get(\"__json\")") != null and
                std.mem.indexOf(u8, launch.script, "pattern.replace(\"{arch}\", t)") != null and
                std.mem.indexOf(u8, launch.script, "compare/{branch}...{rev}?per_page=1") != null and
                std.mem.indexOf(u8, launch.script, "data.get(\"ahead_by\") == 0") != null;
            const img = fixtures.readFile(launch.disk_path) catch return error.RunnerFailed;
            defer gpa.free(img);
            image.makeFile(img, 15, 29, 28, "resolve.log", "ravine-resolve: failed at stage nix-install (exit 35)\n") catch return error.RunnerFailed;
            fixtures.writeFile(launch.disk_path, img) catch return error.RunnerFailed;
            return .{ .ctx = self, .poll_fn = poll, .kill_and_wait_fn = kill };
        }
        fn poll(_: *anyopaque) builder.ChildStatus {
            return .exited_ok;
        }
        fn kill(_: *anyopaque) void {}
    };

    var failing: FailingResolve = .{};
    const cfg: builder.Config = .{
        .data_dir = tmp.path(),
        .base_disk_path = base_path,
        .base_id = "base-1",
        .runner = .{ .ctx = &failing, .spawn_fn = FailingResolve.spawn },
        .poll_ms = 1,
    };

    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var vm: resolve.VmResolver = .{ .cfg = &cfg };
    var report: resolve.Report = .{};
    try testing.expectError(error.ResolveFailed, vm.resolver().resolve(gpa, recipe, null, .add, .all, &report));
    try testing.expect(failing.saw_network_stage);
    try testing.expect(failing.saw_batch_eval);
    try testing.expect(std.mem.indexOf(u8, report.logTail(), "failed at stage nix-install") != null);
}

test "registering and updating a recipe moves latest packages while old locks stay verifiable" {
    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var report: resolve.Report = .{};

    // 1. Register recipe with initial lock.
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();
    const registry: store.Registry = .{ .s = &sys.real, .data_dir = tmp.path() };
    var first = try resolve.parseAndMerge(gpa, recipe, null, .add, .all, initial_guest_json, &report);
    defer first.deinit();
    var diag: toml.Diagnostic = .{};
    const reg1 = try registry.register(gpa, "dev", recipe_update_src, &first.value, &diag);

    // then: build-does-not-move-the-lock (re-reading / re-hashing same lock gives identical hash).
    var loaded1 = try registry.load(gpa, "dev");
    defer loaded1.deinit(gpa);
    try testing.expectEqualStrings(&reg1.content_hash, &loaded1.content_hash);
    const lock_before = try gpa.dupe(u8, loaded1.lock_text);
    defer gpa.free(lock_before);

    // 2. Run update when upstream moved all three packages.
    var updated = try resolve.parseAndMerge(gpa, recipe, &loaded1.resolved.value, .update, .all, moved_guest_json, &report);
    defer updated.deinit();
    const reg2 = try registry.register(gpa, "dev", recipe_update_src, &updated.value, &diag);

    // then: update-moves-latest-and-keeps-pin
    var loaded2 = try registry.load(gpa, "dev");
    defer loaded2.deinit(gpa);
    try testing.expect(!std.mem.eql(u8, &reg1.content_hash, &reg2.content_hash));
    try testing.expectEqualStrings("26.15.1", loaded2.resolved.value.findPackage("nodejs_26").?.version);
    try testing.expectEqualStrings("0.179.0", loaded2.resolved.value.findPackage("codex").?.version);
    try testing.expectEqualStrings("0.24.2", loaded2.resolved.value.findPackage("lychee").?.version);
    try testing.expectEqual(@as(usize, 2), loaded2.resolved.value.nixpkgs.len);

    // then: old-computer-untouched (lock_before still verifies cleanly against the same recipe
    // and keeps its distinct content hash and cache key from reg2).
    var old_verified = try nix.verifyLock(gpa, recipe, lock_before);
    defer old_verified.deinit();
    try testing.expectEqualStrings("26.14.0", old_verified.resolved.value.findPackage("nodejs_26").?.version);
    try testing.expectEqualStrings("0.177.4", old_verified.resolved.value.findPackage("codex").?.version);
    try testing.expect(!std.mem.eql(u8, &old_verified.content_hash, &reg2.content_hash));
}

test "resolveInVm returns instantly without spawning a VM when previous lock already satisfies all packages" {
    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var report: resolve.Report = .{};
    var initial = try resolve.parseAndMerge(gpa, recipe, null, .add, .all, initial_guest_json, &report);
    defer initial.deinit();

    const NeverSpawn = struct {
        called: bool = false,
        fn spawn(ctx: *anyopaque, _: *const builder.BuildLaunch) error{RunnerFailed}!builder.BuildChild {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.called = true;
            return error.RunnerFailed;
        }
    };
    var never: NeverSpawn = .{};
    const cfg: builder.Config = .{
        .data_dir = "/nonexistent-instant-resolve-dir",
        .base_disk_path = "/nonexistent-instant-resolve-base.raw",
        .base_id = "base-1",
        .runner = .{ .ctx = &never, .spawn_fn = NeverSpawn.spawn },
    };

    var instant = try resolve.resolveInVm(gpa, &cfg, recipe, &initial.value, .add, .all, &report);
    defer instant.deinit();
    try testing.expect(!never.called);
    try testing.expect(nix.validateResolved(recipe, &instant.value));
    try testing.expectEqualStrings("26.14.0", instant.value.findPackage("nodejs_26").?.version);
    try testing.expectEqualStrings("0.24.2", instant.value.findPackage("lychee").?.version);

    // Also verify resolve script batches `path-info --json` and streams `curl` without tmpfile.
    const script = try resolve.resolveScriptAlloc(gpa, recipe, null, .add, .all, nix.default_nix_version);
    defer gpa.free(script);
    try testing.expect(std.mem.indexOf(u8, script, "def batch_cached(") != null);
    try testing.expect(std.mem.indexOf(u8, script, "\"path-info\", \"--store\", \"https://cache.nixos.org\", \"--json\"") != null);
    try testing.expect(std.mem.indexOf(u8, script, "subprocess.Popen") != null);
    try testing.expect(std.mem.indexOf(u8, script, "collectUnfree") != null);
}

test "an update of a whole recipe looks for the newest nixpkgs commit even when no package of it moves" {
    // Nothing is added, or only a package at a fixed address: the lock's own commit still moves.
    const hosts = [_][]const u8{"example.com"};
    const cli: nix.DirectArch = .{ .url = "https://example.com/cli", .sha256 = fixtures.sha_a.*, .hosts = &hosts };
    const cases = [_]struct { src: []const u8, packages: []const nix.ResolvedPackage }{
        .{ .src = fixtures.bare, .packages = &.{} },
        .{
            .src = fixtures.bare ++ "[packages]\ncli = \"https://example.com/cli\"\n",
            .packages = &.{.{ .name = "cli", .version = "direct", .kind = .{ .direct = .{ .arm64 = cli, .x86_64 = cli } } }},
        },
    };
    for (cases) |case| {
        const recipe = try read(case.src);
        defer gpa.destroy(recipe);
        const locked: nix.Resolved = .{ .nixpkgs = &.{fixtures.commit_a}, .packages = case.packages };
        try testing.expect(nix.validateResolved(recipe, &locked));
        // No base system to make the resolve computer from: a resolve that needs one says so.
        const cfg: builder.Config = .{
            .data_dir = "/nonexistent-update-dir",
            .base_disk_path = "/nonexistent-update-base.raw",
            .runner = undefined,
        };
        var report: resolve.Report = .{};
        try testing.expectError(error.BaseMissing, resolve.resolveInVm(gpa, &cfg, recipe, &locked, .update, .all, &report));
        // An add of the same lines keeps the lock, and needs none.
        var kept = try resolve.resolveInVm(gpa, &cfg, recipe, &locked, .add, .all, &report);
        defer kept.deinit();
        try testing.expectEqualStrings(fixtures.rev_a, &kept.value.nixpkgs[0].rev);
    }
}

const head_a_json = "\"nixpkgs_head\":{\"rev\":\"" ++ fixtures.rev_a ++ "\",\"nar_hash\":\"" ++ fixtures.nar_a ++ "\"}";

test "facts a lock cannot hold are refused with the package's name and the reason" {
    const names_17 = "[\"n0\"" ++ fixtures.repeat(",\"n\"", 16) ++ "]";
    const hosts_9 = "[\"example.com\"" ++ fixtures.repeat(",\"example.org\"", 8) ++ "]";
    const downloads_5 = "[\"https://example.com/a\"" ++ fixtures.repeat(",\"https://example.com/b\"", 4) ++ "]";
    const nixpkgs_line = "tool = \"latest\"\n";
    const url_line = "tool = \"https://example.com/tool\"\n";
    const cases = [_]struct { line: []const u8, facts: []const u8, why: []const u8 }{
        .{ .line = nixpkgs_line, .facts = "\"version\":\"1.0\",\"unfree\":true,\"unfree_names\":" ++ names_17 ++ ",\"arm64\":{\"prebuilt\":true}", .why = "17 unfree" },
        .{ .line = nixpkgs_line, .facts = "\"version\":\"1.0\",\"unfree\":true,\"unfree_names\":[\"a b\"],\"arm64\":{\"prebuilt\":true}", .why = "unfree" },
        .{ .line = nixpkgs_line, .facts = "\"version\":\"1.0\",\"arm64\":{\"prebuilt\":false,\"downloads\":" ++ downloads_5 ++ "}", .why = "5 downloads" },
        .{ .line = nixpkgs_line, .facts = "\"version\":\"1.0\",\"arm64\":{\"prebuilt\":false,\"downloads\":[\"https://example.com/a?b=c\"]}", .why = "https://example.com/a?b=c" },
        .{ .line = nixpkgs_line, .facts = "\"version\":\"1.0\",\"arm64\":{}", .why = "prebuilt" },
        .{ .line = nixpkgs_line, .facts = "\"version\":\"unstable-2022-03-06\",\"arm64\":{\"prebuilt\":true}", .why = "unstable-2022-03-06" },
        .{ .line = nixpkgs_line, .facts = "\"version\":\"\",\"arm64\":{\"prebuilt\":true}", .why = "no version" },
        .{ .line = url_line, .facts = "\"arm64\":{\"url\":\"https://example.com/tool\",\"sha256\":\"" ++ fixtures.sha_a ++ "\",\"hosts\":" ++ hosts_9 ++ "}", .why = "9 hosts" },
        .{ .line = url_line, .facts = "\"arm64\":{\"url\":\"https://example.com/tool\",\"hosts\":[\"example.com\"]}", .why = "checksum" },
    };
    for (cases) |case| {
        errdefer std.debug.print("facts: {s}\n", .{case.facts});
        const src = try std.mem.concat(gpa, u8, &.{ fixtures.bare, "[packages]\n", case.line });
        defer gpa.free(src);
        const recipe = try read(src);
        defer gpa.destroy(recipe);
        const json = try std.mem.concat(gpa, u8, &.{ "{" ++ head_a_json ++ ",\"packages\":[{\"name\":\"tool\",\"status\":\"ok\",", case.facts, "}]}" });
        defer gpa.free(json);
        var report: resolve.Report = .{};
        try testing.expectError(error.ResolveFailed, resolve.parseAndMerge(gpa, recipe, null, .add, .all, json, &report));
        try testing.expectEqualStrings("tool", report.package());
        errdefer std.debug.print("detail: {s}\n", .{report.detail()});
        try testing.expect(std.mem.indexOf(u8, report.detail(), case.why) != null);
    }
}

test "a reason longer than a report holds is cut, and holds nothing else" {
    const recipe = try read(fixtures.bare ++ "[packages]\ntool = \"1.0\"\n");
    defer gpa.destroy(recipe);
    const facts = "\"status\":\"ok\",\"version\":\"" ++ fixtures.repeat("9999999999", 300) ++ "\"";
    const json = try packageJson("tool", facts);
    defer gpa.free(json);
    var report: resolve.Report = .{};
    if (resolve.parseAndMerge(gpa, recipe, null, .add, .all, json, &report)) |_| return error.TestUnexpectedResult else |_| {}
    const nines = std.mem.indexOf(u8, report.detail(), "999") orelse return error.TestUnexpectedResult;
    for (report.detail()[nines..]) |b| try testing.expectEqual(@as(u8, '9'), b);
}

const codex_dir = "https://github.com/openai/codex/releases/download/rust-v0.177.4/";

fn packageJson(name: []const u8, facts: []const u8) ![]u8 {
    return std.mem.concat(gpa, u8, &.{ "{" ++ head_a_json ++ ",\"packages\":[{\"name\":\"", name, "\",", facts, "}]}" });
}

test "a line of an edited recipe that asks for other facts is resolved again, and the rest keep theirs" {
    const Case = struct { was: []const u8, is: []const u8, was_facts: []const u8, is_facts: []const u8, version: []const u8, moves: bool };
    const musl = "\"status\":\"ok\",\"version\":\"0.177.4\",\"arm64\":{\"url\":\"" ++ codex_dir ++ "codex-aarch64-linux-musl.tar.gz\",\"sha256\":\"" ++ fixtures.sha_a ++ "\",\"hosts\":[\"github.com\"]}";
    const gnu = "\"status\":\"ok\",\"version\":\"0.177.4\",\"arm64\":{\"url\":\"" ++ codex_dir ++ "codex-aarch64-linux-gnu.tar.gz\",\"sha256\":\"" ++ fixtures.sha_b ++ "\",\"hosts\":[\"github.com\"]}";
    const cases = [_]Case{
        // Another file of the same release.
        .{ .was = "tool = { from = \"github:openai/codex\", asset = \"*musl*\" }", .is = "tool = { from = \"github:openai/codex\", asset = \"*gnu*\" }", .was_facts = musl, .is_facts = gnu, .version = "0.177.4", .moves = true },
        // The file no longer named: which one is then asked of the release again.
        .{ .was = "tool = { from = \"github:openai/codex\", asset = \"*musl*\" }", .is = "tool = { from = \"github:openai/codex\" }", .was_facts = musl, .is_facts = gnu, .version = "0.177.4", .moves = true },
        // A pin taken off.
        .{ .was = "tool = \"1.0\"", .is = "tool = \"latest\"", .was_facts = "\"status\":\"ok\",\"version\":\"1.0\",\"arm64\":{\"prebuilt\":true}", .is_facts = "\"status\":\"ok\",\"version\":\"2.0\",\"arm64\":{\"prebuilt\":true}", .version = "2.0", .moves = true },
        // A pin put on the version the lock holds: nothing to look for, wherever nixpkgs is now.
        .{ .was = "tool = \"latest\"", .is = "tool = \"1.0\"", .was_facts = "\"status\":\"ok\",\"version\":\"1.0\",\"arm64\":{\"prebuilt\":true}", .is_facts = "\"status\":\"ok\",\"version\":\"2.0\",\"arm64\":{\"prebuilt\":true}", .version = "1.0", .moves = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("facts: {s} -> {s}\n", .{ case.was, case.is });
        const was_src = try std.mem.concat(gpa, u8, &.{ fixtures.bare, "[packages]\n", case.was, "\n" });
        defer gpa.free(was_src);
        const is_src = try std.mem.concat(gpa, u8, &.{ fixtures.bare, "[packages]\n", case.is, "\n" });
        defer gpa.free(is_src);
        const was = try read(was_src);
        defer gpa.destroy(was);
        const is = try read(is_src);
        defer gpa.destroy(is);
        var report: resolve.Report = .{};
        const was_json = try packageJson("tool", case.was_facts);
        defer gpa.free(was_json);
        var first = try resolve.parseAndMerge(gpa, was, null, .add, .all, was_json, &report);
        defer first.deinit();
        // The lock as the registry reads it back, which is what an add starts from.
        var lock = try nix.lockAlloc(gpa, was, &first.value);
        defer lock.deinit(gpa);
        var held = try nix.verifyLock(gpa, was, lock.text);
        defer held.deinit();

        const is_json = try packageJson("tool", case.is_facts);
        defer gpa.free(is_json);
        var second = resolve.parseAndMerge(gpa, is, &held.resolved.value, .add, .all, is_json, &report) catch |err| {
            std.debug.print("detail: {s}\n", .{report.detail()});
            return err;
        };
        defer second.deinit();
        try testing.expectEqualStrings(case.version, second.value.packages[0].version);
        const asked = resolve.shouldKeepPrevious(&is.packages()[0], &held.resolved.value, .add, .all) == null;
        try testing.expectEqual(case.moves, asked);
    }
}
test "an update keeps a pinned package on its commit when the newest one no longer gives it at all" {
    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var report: resolve.Report = .{};
    var first = try resolve.parseAndMerge(gpa, recipe, null, .add, .all, initial_guest_json, &report);
    defer first.deinit();
    const ok_line = "{ \"name\": \"lychee\", \"status\": \"ok\", \"version\": \"0.25.0\", \"unfree\": false, \"arm64\": { \"prebuilt\": true }, \"x86_64\": { \"prebuilt\": true } }";
    for ([_][]const u8{ "not_found", "unstated_downloads" }) |status| {
        const refused = try std.mem.concat(gpa, u8, &.{ "{ \"name\": \"lychee\", \"status\": \"", status, "\", \"detail\": \"gone\" }" });
        defer gpa.free(refused);
        const json = try std.mem.replaceOwned(u8, gpa, moved_guest_json, ok_line, refused);
        defer gpa.free(json);
        try testing.expect(std.mem.indexOf(u8, json, status) != null);
        var updated = try resolve.parseAndMerge(gpa, recipe, &first.value, .update, .all, json, &report);
        defer updated.deinit();
        try testing.expectEqualStrings("0.24.2", updated.value.findPackage("lychee").?.version);
        try testing.expectEqualStrings("26.15.1", updated.value.findPackage("nodejs_26").?.version);
        // With no lock to stay on, the refusal is the answer.
        try testing.expect(if (resolve.parseAndMerge(gpa, recipe, null, .add, .all, json, &report)) |_| false else |_| true);
        try testing.expectEqualStrings("lychee", report.package());
    }
}
test "a lock of as many nixpkgs commits as one holds is updated, though the newest commit is on none of them" {
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try src.writer.writeAll(fixtures.bare ++ "[packages]\n");
    var commits: [nix.nixpkgs_max]nix.NixpkgsCommit = undefined;
    var pkgs: [nix.nixpkgs_max]nix.ResolvedPackage = undefined;
    var names: [nix.nixpkgs_max][2]u8 = undefined;
    var json: std.Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    try json.writer.writeAll("{\"nixpkgs_head\":{\"rev\":\"" ++ fixtures.rev_b ++ "\",\"nar_hash\":\"" ++ fixtures.nar_b ++ "\"},\"packages\":[");
    for (&commits, &pkgs, &names, 0..) |*commit, *pkg, *name, i| {
        name.* = .{ 'p', 'a' + @as(u8, @intCast(i)) };
        var rev = fixtures.rev_a.*;
        rev[0] = '0' + @as(u8, @intCast(i));
        commit.* = nix.NixpkgsCommit.init(&rev, fixtures.nar_a).?;
        pkg.* = .{ .name = name, .version = "1.0", .kind = .{ .nixpkgs = .{ .nixpkgs_index = @intCast(i), .arm64 = .{} } } };
        try src.writer.print("{s} = \"1.0\"\n", .{name});
        if (i != 0) try json.writer.writeAll(",");
        try json.writer.print("{{\"name\":\"{s}\",\"status\":\"ok\",\"version\":\"2.0\",\"arm64\":{{\"prebuilt\":true}}}}", .{name});
    }
    try json.writer.writeAll("]}");
    const recipe = try read(src.written());
    defer gpa.destroy(recipe);
    const previous: nix.Resolved = .{ .nixpkgs = &commits, .packages = &pkgs };
    try testing.expect(nix.validateResolved(recipe, &previous));
    var report: resolve.Report = .{};
    var updated = try resolve.parseAndMerge(gpa, recipe, &previous, .update, .all, json.written(), &report);
    defer updated.deinit();
    try testing.expectEqual(@as(usize, nix.nixpkgs_max), updated.value.nixpkgs.len);
}
test "a nixpkgs commit that could not be checked is not said to be off its branch" {
    const recipe = try read(fixtures.bare ++ "[packages]\ntool = { version = \"1.0\", nixpkgs = \"" ++ fixtures.rev_b ++ "\" }\n");
    defer gpa.destroy(recipe);
    const json = "{" ++ head_a_json ++ ",\"explicit_commits\":[{\"rev\":\"" ++ fixtures.rev_b ++ "\",\"nar_hash\":\"\",\"on_branch\":false,\"detail\":\"GitHub answered 403\"}],\"packages\":[]}";
    var report: resolve.Report = .{};
    try testing.expectError(error.DownloadFailed, resolve.parseAndMerge(gpa, recipe, null, .add, .all, json, &report));
    try testing.expect(std.mem.indexOf(u8, report.detail(), "GitHub answered 403") != null);
    try testing.expect(std.mem.indexOf(u8, report.detail(), "is not on branch") == null);
}

test "the resolver names the package that failed and why, and finds a release however old" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();
    var program_buf: sys.PathBuf = undefined;
    const program = try sys.pathZ(&program_buf, "{s}/resolve.py", .{tmp.path()});
    try fixtures.writeFile(program, @embedFile("resolve.py"));
    var said_buf: sys.PathBuf = undefined;
    const said_path = try sys.pathZ(&said_buf, "{s}/said", .{tmp.path()});
    const in = try sys.open(program, .read);
    defer sys.close(in);
    const out = try sys.open(said_path, .append_create);
    defer sys.close(out);
    const argv = [_:null]?[*:0]const u8{ "python3", "-I", "-c", @embedFile("resolve_cases.py") };
    const pid = try io.proc.spawn(.{ .path = "/usr/bin/python3", .argv = &argv, .env = &io.proc.clean_env, .stdin = .{ .fd = in }, .stdout = .{ .fd = out }, .stderr = .{ .fd = out } });
    const ended = io.proc.wait(pid);
    const said = try fixtures.readFile(said_path);
    defer gpa.free(said);
    errdefer std.debug.print("detail: {s}\n", .{said});
    switch (ended) {
        .exited => |code| try testing.expectEqual(@as(u8, 0), code),
        .signalled, .gone => return error.TestUnexpectedResult,
    }
    for ([_][]const u8{ "branch-check-says-what-failed", "old-releases-are-found", "one-bad-package-is-named", "a-silent-cache-changes-no-lock", "a-failed-command-says-why" }) |group| {
        try testing.expect(std.mem.indexOf(u8, said, group) != null);
    }
}
test "an archive a recipe's build does not unpack is refused when it is resolved, and a lock that holds one still reads" {
    for ([_][]const u8{ "tool.tar.bz2", "tool.tbz", "tool.gz", "tool.zst", "tool.xz", "tool.bz2", "tool.tar", "tool.7z", "tool.deb", "tool.rpm", "tool.TAR.GZ" }) |file| {
        errdefer std.debug.print("facts: {s}\n", .{file});
        const url = try std.mem.concat(gpa, u8, &.{ "https://example.com/", file });
        defer gpa.free(url);
        const src = try std.mem.concat(gpa, u8, &.{ fixtures.bare ++ "[packages]\ntool = \"", url, "\"\n" });
        defer gpa.free(src);
        const recipe = try read(src);
        defer gpa.destroy(recipe);
        const facts = try std.mem.concat(gpa, u8, &.{ "\"status\":\"ok\",\"arm64\":{\"url\":\"", url, "\",\"sha256\":\"" ++ fixtures.sha_a ++ "\",\"hosts\":[\"example.com\"]},\"x86_64\":{\"url\":\"", url, "\",\"sha256\":\"" ++ fixtures.sha_a ++ "\",\"hosts\":[\"example.com\"]}" });
        defer gpa.free(facts);
        const json = try packageJson("tool", facts);
        defer gpa.free(json);
        var report: resolve.Report = .{};
        try testing.expectError(error.ResolveFailed, resolve.parseAndMerge(gpa, recipe, null, .add, .all, json, &report));
        try testing.expectEqualStrings("tool", report.package());
        try testing.expect(std.mem.indexOf(u8, report.detail(), ".tar.gz") != null);
        // A recipe registered with such a line is read as it was.
        const hosts = [_][]const u8{"example.com"};
        const arch: nix.DirectArch = .{ .url = url, .sha256 = fixtures.sha_a.*, .hosts = &hosts };
        try testing.expect(nix.validateResolved(recipe, &.{ .nixpkgs = &.{fixtures.commit_a}, .packages = &.{.{ .name = "tool", .version = "direct", .kind = .{ .direct = .{ .arm64 = arch, .x86_64 = arch } } }} }));
    }
}
test "a resolve computer that could not be handed its script says why" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();
    var base_buf: sys.PathBuf = undefined;
    const base_path = try sys.pathZ(&base_buf, "{s}/base.raw", .{tmp.path()});
    try fixtures.writeFile(base_path, "base");
    const Unanswered = struct {
        fn spawn(_: *anyopaque, launch: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
            fixtures.writeFile(launch.log_path, builder.failed_at ++ "deliver (the build computer did not answer on SSH within 90 s)\n") catch {};
            return error.RunnerFailed;
        }
    };
    var unused: u8 = 0;
    const cfg: builder.Config = .{ .data_dir = tmp.path(), .base_disk_path = base_path, .runner = .{ .ctx = &unused, .spawn_fn = Unanswered.spawn } };
    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var report: resolve.Report = .{};
    try testing.expectError(error.ResolveFailed, resolve.resolveInVm(gpa, &cfg, recipe, null, .add, .all, &report));
    try testing.expect(report.detail().len != 0);
    try testing.expect(std.mem.indexOf(u8, report.logTail(), "did not answer on SSH") != null);
}
test "what a resolve that was killed left is removed by the next, and one under way is left alone" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();
    var base_buf: sys.PathBuf = undefined;
    const base_path = try sys.pathZ(&base_buf, "{s}/base.raw", .{tmp.path()});
    try fixtures.writeFile(base_path, "base");
    var dir_buf: sys.PathBuf = undefined;
    const recipes_dir = try sys.pathZ(&dir_buf, "{s}/recipes", .{tmp.path()});
    try sys.mkdirPrivate(recipes_dir);
    var resolve_buf: sys.PathBuf = undefined;
    const resolve_dir = try sys.pathZ(&resolve_buf, "{s}/recipes/resolve", .{tmp.path()});
    try sys.mkdirPrivate(resolve_dir);
    // As an earlier version leaves them, with no lock beside them: some two days ago, and some of
    // a resolve it may still run, whose log alone is written now. One name is no resolve's.
    for ([_][]const u8{ "run-00000000deadbeef.raw", "run-00000000deadbeef.sh", "run-00000000deadbeef.log", "run-notes.raw", "run-00000000feedf00d.raw", "run-00000000feedf00d.log" }, 0..) |name, i| {
        var buf: sys.PathBuf = undefined;
        const path = try sys.pathZ(&buf, "{s}/{s}", .{ resolve_dir, name });
        try fixtures.writeFile(path, "left");
        if (i < 5) try fixtures.changedAgo(path, 2 * std.time.s_per_day);
    }

    const Nested = struct {
        cfg: *const builder.Config,
        recipe: *const toml.Recipe,
        depth: u8 = 0,
        kept: bool = false,
        stale_gone: bool = false,

        fn spawn(ctx: *anyopaque, launch: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.depth == 0) {
                self.depth = 1;
                // A second resolve runs, whole, while this one's computer is under way.
                var report: resolve.Report = .{};
                if (resolve.resolveInVm(gpa, self.cfg, self.recipe, null, .add, .all, &report)) |_| {} else |_| {}
                self.kept = store.nonEmptyFile(&sys.real, launch.disk_path);
                var buf: sys.PathBuf = undefined;
                const dir = std.fs.path.dirname(launch.disk_path).?;
                const stale = sys.pathZ(&buf, "{s}/run-00000000deadbeef.raw", .{dir}) catch return error.RunnerFailed;
                self.stale_gone = !store.nonEmptyFile(&sys.real, stale);
            }
            return error.RunnerFailed;
        }
    };
    const recipe = try read(recipe_update_src);
    defer gpa.destroy(recipe);
    var nested: Nested = .{ .cfg = undefined, .recipe = recipe };
    const cfg: builder.Config = .{ .data_dir = tmp.path(), .base_disk_path = base_path, .runner = .{ .ctx = &nested, .spawn_fn = Nested.spawn } };
    nested.cfg = &cfg;
    var report: resolve.Report = .{};
    try testing.expectError(error.ResolveFailed, resolve.resolveInVm(gpa, &cfg, recipe, null, .add, .all, &report));
    try testing.expect(nested.stale_gone);
    try testing.expect(nested.kept);
    const left = try sys.listDir(gpa, resolve_dir);
    defer sys.freeNames(gpa, left);
    try testing.expectEqual(@as(usize, 3), left.len);
    for (left) |name| try testing.expect(std.mem.startsWith(u8, name, "run-00000000feedf00d.") or std.mem.eql(u8, name, "run-notes.raw"));
}

test "a lock that builds with a Nix no build may use is not kept: the recipe is resolved anew" {
    const recipe = try read(fixtures.packages_only);
    defer gpa.destroy(recipe);
    // No base system is there, so a resolve that needs its computer says so.
    const cfg: builder.Config = .{ .data_dir = "/nonexistent", .base_disk_path = "/nonexistent/base.raw", .runner = undefined };
    var report: resolve.Report = .{};
    var previous = fixtures.packages_only_resolved;
    var kept = try resolve.resolveInVm(gpa, &cfg, recipe, &previous, .add, .all, &report);
    kept.deinit();
    previous.nix_version = "2.24.9";
    try testing.expectError(error.BaseMissing, resolve.resolveInVm(gpa, &cfg, recipe, &previous, .add, .all, &report));
}
