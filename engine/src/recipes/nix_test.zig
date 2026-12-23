//! What a recipe is turned into for Nix (`nix.zig`): multi-commit flakes with scoped unfree
//! predicates, direct whole-archive derivations, v2 lock canonicalization and tamper detection,
//! attributed build hosts, and build scripts with `~/.local/bin` first on PATH.

const std = @import("std");
const nix = @import("nix.zig");
const toml = @import("toml.zig");
const catalog = @import("catalog.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;

const sys_line = "system = \"ubuntu-26.04\"\n";

fn read(source: []const u8) !*toml.Recipe {
    const recipe = try gpa.create(toml.Recipe);
    errdefer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, source, &diag);
    return recipe;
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

test "pins validate 40-hex commits and three-part Nix versions" {
    const good_rev = fixtures.rev_a;
    try testing.expect(nix.Pin.init(good_rev, "2.31.3") != null);
    for ([_][]const u8{ "", "main", good_rev[0..39], good_rev ++ "0", fixtures.repeat("AB", 20) }) |rev| {
        try testing.expect(nix.Pin.init(rev, "2.31.3") == null);
    }
    for ([_][]const u8{ "", "2", "2.31", "2.31.3.1", "2.31.x", "latest" }) |ver| {
        try testing.expect(nix.Pin.init(good_rev, ver) == null);
    }
}

test "a flake declares locked nixpkgs inputs with narHash, scopes allowUnfreePredicate, and unpacks archives whole" {
    const recipe = try read(fixtures.full);
    defer gpa.destroy(recipe);

    const flake = try nix.flakeAlloc(gpa, recipe, &fixtures.full_resolved);
    defer gpa.free(flake);

    try expectHolds(flake, "inputs.nixpkgs_a.url = \"github:NixOS/nixpkgs/" ++ fixtures.rev_a ++ "?narHash=" ++ fixtures.nar_a ++ "\";\n");
    try expectHolds(flake, "config.allowUnfreePredicate = pkg: builtins.elem (nixpkgs_a.lib.getName pkg) [ \"antigravity-cli\" \"claude-code\" ];");
    try expectHolds(flake, "pkgs_a.\"zig_0_17\"\n");
    try expectHolds(flake, "pkgs_a.\"lychee\"\n");
    try expectHolds(flake, "pkgs_a.fetchurl {");
    try expectHolds(flake, "https://github.com/openai/codex/releases/download/rust-v0.177.4/codex-aarch64-unknown-linux-musl.tar.gz");
    try expectHolds(flake, "mkdir -p \"$out/libexec/codex\" \"$out/bin\"");
    try expectHolds(flake, "if [ \"$count\" -eq 1 ]; then");
    try expectHolds(flake, "ln -s \"$target\" \"$out/bin/codex\"");
    try expectLacks(flake, "allowUnfree = true");
}

test "a free-only recipe uses legacyPackages with no allowUnfreePredicate, and a two-commit lock emits both inputs" {
    const recipe = try read(fixtures.packages_only);
    defer gpa.destroy(recipe);

    const commits = [_]nix.NixpkgsCommit{ fixtures.commit_b, fixtures.commit_a };
    const resolved: nix.Resolved = .{
        .nix_version = nix.default_nix_version,
        .nixpkgs = &commits,
        .packages = &[_]nix.ResolvedPackage{
            .{ .name = "git", .version = "2.50.0", .kind = .{ .nixpkgs = .{ .nixpkgs_index = 0, .unfree = false, .arm64 = .{ .prebuilt = true }, .x86_64 = .{ .prebuilt = true } } } },
            .{ .name = "jq", .version = "1.7.1", .kind = .{ .nixpkgs = .{ .nixpkgs_index = 1, .unfree = false, .arm64 = .{ .prebuilt = true }, .x86_64 = .{ .prebuilt = true } } } },
        },
    };
    const flake = try nix.flakeAlloc(gpa, recipe, &resolved);
    defer gpa.free(flake);

    try expectHolds(flake, "inputs.nixpkgs_a.url = \"github:NixOS/nixpkgs/" ++ fixtures.rev_b);
    try expectHolds(flake, "inputs.nixpkgs_b.url = \"github:NixOS/nixpkgs/" ++ fixtures.rev_a);
    try expectHolds(flake, "pkgs_a = nixpkgs_a.legacyPackages.\"aarch64-linux\";");
    try expectHolds(flake, "pkgs_b = nixpkgs_b.legacyPackages.\"aarch64-linux\";");
    try expectHolds(flake, "pkgs_a.\"git\"\n");
    try expectHolds(flake, "pkgs_b.\"jq\"\n");
    try expectLacks(flake, "allowUnfree");
}

test "v2 lock round-trips through verifyLock and refuses v1, tampered URLs, unmet pins and extra fields" {
    const recipe = try read(fixtures.full);
    defer gpa.destroy(recipe);

    var lock = try nix.lockAlloc(gpa, recipe, &fixtures.full_resolved);
    defer lock.deinit(gpa);

    try expectHolds(lock.text, "\"lock_version\": 2");
    try expectHolds(lock.text, "\"branch\": \"nixpkgs-unstable\"");
    try expectLacks(lock.text, "\"channel\"");

    var verified = try nix.verifyLock(gpa, recipe, lock.text);
    defer verified.deinit();
    try testing.expectEqualStrings(&lock.content_hash, &verified.content_hash);
    try testing.expectEqualStrings(fixtures.rev_a, &verified.pin.nixpkgs_rev);
    try testing.expectEqual(@as(usize, 6), verified.resolved.value.packages.len);

    // A v1 lock is refused by name: it is whole, and of a form this Ravine does not read.
    const v1_lock = "{\"lock_version\":1,\"system\":\"ubuntu-26.04\",\"nix_version\":\"2.31.3\",\"nixpkgs_rev\":\"" ++ fixtures.rev_a ++ "\",\"packages\":[],\"agents\":[],\"recipe_sha256\":\"" ++ fixtures.sha_a ++ "\",\"content_hash\":\"" ++ fixtures.sha_b ++ "\"}\n";
    try testing.expectError(error.Older, nix.verifyLock(gpa, recipe, v1_lock));
    // One of no form, or of one not made yet, is no older one.
    for ([_][]const u8{ "{\"lock_version\":0}", "{\"lock_version\":3}", "{}", "{\"lock_version\":1" }) |other| {
        try testing.expectError(error.BadLock, nix.verifyLock(gpa, recipe, other));
    }

    // Flipping one byte of a SHA-256 fails LockMismatch.
    const tampered_sha = try std.mem.replaceOwned(u8, gpa, lock.text, fixtures.sha_b, fixtures.sha_c);
    defer gpa.free(tampered_sha);
    try testing.expectError(error.LockMismatch, nix.verifyLock(gpa, recipe, tampered_sha));

    // A lock that points a direct URL package at a different URL fails even if re-hashed!
    const url_recipe = try read(sys_line ++ "[packages]\ncli = \"https://example.com/good.tar.gz\"\n");
    defer gpa.destroy(url_recipe);
    const evil_hosts = [_][]const u8{"evil.example"};
    const bad_resolved: nix.Resolved = .{
        .nix_version = nix.default_nix_version,
        .nixpkgs = &[_]nix.NixpkgsCommit{fixtures.commit_a},
        .packages = &[_]nix.ResolvedPackage{.{
            .name = "cli",
            .version = "direct",
            .kind = .{ .direct = .{
                .arm64 = .{ .url = "https://evil.example/bad.tar.gz", .sha256 = fixtures.sha_a.*, .hosts = &evil_hosts },
                .x86_64 = .{ .url = "https://evil.example/bad.tar.gz", .sha256 = fixtures.sha_a.*, .hosts = &evil_hosts },
            } },
        }},
    };
    try testing.expect(!nix.validateResolved(url_recipe, &bad_resolved));
    var forged = try nix.lockAlloc(gpa, url_recipe, &bad_resolved);
    defer forged.deinit(gpa);
    try testing.expectError(error.LockMismatch, nix.verifyLock(gpa, url_recipe, forged.text));

    // An exact pin (`lychee = "0.24.2"`) whose lock claims `"0.25.0"` is refused.
    const pin_recipe = try read(sys_line ++ "[packages]\nlychee = \"0.24.2\"\n");
    defer gpa.destroy(pin_recipe);
    const wrong_pin_resolved: nix.Resolved = .{
        .nix_version = nix.default_nix_version,
        .nixpkgs = &[_]nix.NixpkgsCommit{fixtures.commit_a},
        .packages = &[_]nix.ResolvedPackage{.{
            .name = "lychee",
            .version = "0.25.0",
            .kind = .{ .nixpkgs = .{ .nixpkgs_index = 0, .unfree = false, .arm64 = .{ .prebuilt = true }, .x86_64 = .{ .prebuilt = true } } },
        }},
    };
    try testing.expect(!nix.validateResolved(pin_recipe, &wrong_pin_resolved));
}

test "the build script installs Nix, builds pure, puts ~/.local/bin before the profile, strips identity and powers off" {
    const recipe = try read(fixtures.full);
    defer gpa.destroy(recipe);
    const flake = try nix.flakeAlloc(gpa, recipe, &fixtures.full_resolved);
    defer gpa.free(flake);
    var lock = try nix.lockAlloc(gpa, recipe, &fixtures.full_resolved);
    defer lock.deinit(gpa);

    const script = try nix.buildScriptAlloc(gpa, flake, nix.default_nix_version, &lock.content_hash);
    defer gpa.free(script);

    try expectHolds(script, "stage='network'");
    // A server that goes silent does not hold the build to its end: before anything is downloaded,
    // each curl is told to give one up, and one that is only slow is not.
    const limits = std.mem.indexOf(u8, script, "printf 'connect-timeout = 20\\nspeed-limit = 1\\nspeed-time = 60\\n' > \"$dir/.curlrc\"\nexport CURL_HOME=\"$dir\"\n") orelse return error.TestUnexpectedResult;
    try testing.expect(limits < std.mem.indexOf(u8, script, "  curl --proto").?);
    try expectHolds(script, "--pure-eval");
    try expectHolds(script, "--no-write-lock-file");
    try expectHolds(script, "export PATH=\"$HOME/.local/bin:/nix/var/nix/profiles/ravine/bin:$PATH\"");
    try expectHolds(script, "/etc/profile.d/ravine.sh");
    try expectHolds(script, "built-" ++ lock.content_hash);
    try expectHolds(script, "systemctl poweroff || poweroff || true");
    try testing.expectError(error.FlakeEndsScript, nix.buildScriptAlloc(gpa, "RAVINE_FLAKE_END", nix.default_nix_version, &lock.content_hash));
}

test "unfree_names emits actual derivation pnames and transitive inputs in allowUnfreePredicate and round-trips through lock" {
    const recipe = try read(sys_line ++ "[packages]\nclaude-code = \"latest\"\n");
    defer gpa.destroy(recipe);
    const unfree_names = [_][]const u8{ "claude-code-bin", "unfree-runtime-dep" };
    const resolved: nix.Resolved = .{
        .nix_version = nix.default_nix_version,
        .nixpkgs = &[_]nix.NixpkgsCommit{fixtures.commit_a},
        .packages = &[_]nix.ResolvedPackage{.{
            .name = "claude-code",
            .version = "1.0.0",
            .kind = .{ .nixpkgs = .{
                .nixpkgs_index = 0,
                .unfree = true,
                .unfree_names = &unfree_names,
                .arm64 = .{ .prebuilt = true },
                .x86_64 = .{ .prebuilt = true },
            } },
        }},
    };
    try testing.expect(nix.validateResolved(recipe, &resolved));
    const flake = try nix.flakeAlloc(gpa, recipe, &resolved);
    defer gpa.free(flake);
    try expectHolds(flake, "config.allowUnfreePredicate = pkg: builtins.elem (nixpkgs_a.lib.getName pkg) [ \"claude-code-bin\" \"unfree-runtime-dep\" ];");

    var lock = try nix.lockAlloc(gpa, recipe, &resolved);
    defer lock.deinit(gpa);
    var verified = try nix.verifyLock(gpa, recipe, lock.text);
    defer verified.deinit();
    const pkg = verified.resolved.value.findPackage("claude-code").?;
    try testing.expectEqual(@as(usize, 2), pkg.kind.nixpkgs.unfree_names.len);
    try testing.expectEqualStrings("claude-code-bin", pkg.kind.nixpkgs.unfree_names[0]);
    try testing.expectEqualStrings("unfree-runtime-dep", pkg.kind.nixpkgs.unfree_names[1]);
}

test "as many packages as a recipe holds may download from the same few hosts" {
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try src.writer.writeAll(fixtures.bare ++ "[packages]\n");
    const downloads = [_][]const u8{ "https://a.example.com/x", "https://b.example.com/x", "https://c.example.com/x", "https://d.example.com/x" };
    var names: [toml.limits.packages_max][4]u8 = undefined;
    var pkgs: [toml.limits.packages_max]nix.ResolvedPackage = undefined;
    for (&names, &pkgs, 0..) |*name, *pkg, i| {
        _ = try std.fmt.bufPrint(name, "p{d:0>3}", .{i});
        try src.writer.print("{s} = \"latest\"\n", .{name});
        pkg.* = .{ .name = name, .version = "1.0", .kind = .{ .nixpkgs = .{ .unfree = true, .arm64 = .{ .prebuilt = false, .downloads = &downloads } } } };
    }
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, src.written(), &diag);
    const resolved: nix.Resolved = .{ .nixpkgs = &.{fixtures.commit_a}, .packages = &pkgs };
    const hosts = try nix.buildHosts(recipe, &resolved, .arm64);
    try testing.expectEqual(nix.nix_hosts.len + downloads.len, hosts.slice().len);
    try testing.expectEqual(nix.nix_hosts.len + downloads.len * pkgs.len, hosts.entries().len);
}

test "no build is made with a Nix that is not known to hold a commit to its checksum" {
    const hash = fixtures.sha_a.*;
    const own = try nix.buildScriptAlloc(gpa, "{ }", nix.default_nix_version, &hash);
    gpa.free(own);
    for ([_][]const u8{ "2.24.9", "2.18.1", "2.31.2", "2.32.0", "" }) |version| {
        try testing.expect(!nix.holdsCommits(version));
        try testing.expectError(error.UntrustedNix, nix.buildScriptAlloc(gpa, "{ }", version, &hash));
    }
}
