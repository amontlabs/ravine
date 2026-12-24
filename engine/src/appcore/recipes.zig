//! The recipes registered in a data directory, as a window offers them (`made-from-a-recipe`): each
//! read as `ravine` reads it, its lock held to its text (`recipes.Registry.load`).

const std = @import("std");
const io = @import("io");
const recipes = @import("recipes");

const sys = io.sys;

/// How long a recipe whose two files do not hold together waits for a writer at work, to be read
/// again: a window reads them before it draws.
const lock_wait_ms = 100;

pub const Package = struct { name: []const u8, version: []const u8 };

pub const Recipe = struct {
    name: []const u8,
    system: []const u8,
    /// Each with the exact version the lock pins.
    packages: []const Package,
    allowed_hosts: []const []const u8,
    required_secrets: []const []const u8,
};

pub const List = struct {
    recipes: []const Recipe,
    /// The names of those an earlier Ravine registered, from which no computer is made until they
    /// are registered again (`recipes.nix.olderForm`).
    earlier_ravine: []const []const u8,
};

/// The recipes of `data_dir`, by name, in memory of `arena`. One that does not read is left out:
/// `ravine recipe list` says what is wrong with it.
pub fn list(arena: std.mem.Allocator, data_dir: []const u8) recipes.store.ListError!List {
    const registry: recipes.Registry = .{ .s = &sys.real, .data_dir = data_dir, .lock_wait_ms = lock_wait_ms };
    var read: std.ArrayList(Recipe) = .empty;
    var earlier: std.ArrayList([]const u8) = .empty;
    for (try registry.list(arena)) |name| {
        const loaded = registry.load(arena, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Older => {
                try earlier.append(arena, name);
                continue;
            },
            error.BadName, error.NotFound, error.Corrupt, error.IoFailed => continue,
        };
        const packages = try arena.alloc(Package, loaded.resolved.value.packages.len);
        for (packages, loaded.resolved.value.packages) |*to, from| to.* = .{ .name = from.name, .version = from.version };
        try read.append(arena, .{
            .name = name,
            .system = loaded.recipe.system.name(),
            .packages = packages,
            .allowed_hosts = try textsOf(arena, loaded.recipe.allow()),
            .required_secrets = try textsOf(arena, loaded.recipe.secrets()),
        });
    }
    return .{ .recipes = read.items, .earlier_ravine = earlier.items };
}

fn textsOf(arena: std.mem.Allocator, entries: []const recipes.toml.Entry) error{OutOfMemory}![]const []const u8 {
    const texts = try arena.alloc([]const u8, entries.len);
    for (texts, entries) |*to, from| to.* = from.text;
    return texts;
}

test "the list holds each recipe registered, names those of an earlier Ravine, and leaves out one that does not read" {
    var dir = try io.testdir.make();
    defer dir.remove();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const none = try list(arena, dir.path());
    try std.testing.expectEqualDeep(List{ .recipes = &.{}, .earlier_ravine = &.{} }, none);

    const registry: recipes.Registry = .{ .s = &sys.real, .data_dir = dir.path() };
    const commit = recipes.nix.NixpkgsCommit.init(&@as([40]u8, @splat('0')), "sha256-" ++ @as([43]u8, @splat('A')) ++ "=").?;
    const resolved: recipes.Resolved = .{ .nixpkgs = &.{commit}, .packages = &.{
        .{ .name = "git", .version = "2.49.0", .kind = .{ .nixpkgs = .{ .arm64 = .{}, .x86_64 = .{} } } },
    } };
    const source =
        \\system = "ubuntu-26.04"
        \\[packages]
        \\git = "latest"
        \\[rules]
        \\allow = ["api.anthropic.com", "github.com"]
        \\[secrets]
        \\require = ["GITHUB_TOKEN"]
        \\
    ;
    for ([_][]const u8{ "web", "dev", "old", "damaged" }) |name| {
        var diag: recipes.toml.Diagnostic = .{};
        _ = try registry.register(arena, name, source, &resolved, &diag);
    }
    try io.testdir.writeFile(dir.path(), "recipes/definitions/old/lock.json", "{\"lock_version\":1}");
    // Another recipe than the one its lock is of.
    try io.testdir.writeFile(dir.path(), "recipes/definitions/damaged/recipe.toml", "system = \"ubuntu-26.04\"\n");

    const dev: Recipe = .{
        .name = "dev",
        .system = "ubuntu-26.04",
        .packages = &.{.{ .name = "git", .version = "2.49.0" }},
        .allowed_hosts = &.{ "api.anthropic.com", "github.com" },
        .required_secrets = &.{"GITHUB_TOKEN"},
    };
    var web = dev;
    web.name = "web";
    const read = try list(arena, dir.path());
    try std.testing.expectEqualDeep(List{ .recipes = &.{ dev, web }, .earlier_ravine = &.{"old"} }, read);
}
