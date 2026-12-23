//! The registry of recipes and what names a kept disk (`store.zig`), on the simulated machine
//! (`io.sim_sys`): a recipe registered with its v2 lock, replaced, imported with its lock and
//! removed, what is stored held to itself when read, and the machine stopped at every call of
//! every writer.

const std = @import("std");
const io = @import("io");
const store = @import("store.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;
const sys = io.sys;
const SimSys = io.sim_sys.SimSys;

const data_dir = "/data";
const defs = data_dir ++ "/recipes/definitions";

const v1 = fixtures.packages_only;
const v2 = fixtures.full;
const v3 = fixtures.bare;
const r1 = &fixtures.packages_only_resolved;
const r2 = &fixtures.full_resolved;
const r3 = &fixtures.bare_resolved;

fn resolvedForFixture(source: []const u8) *const nix.Resolved {
    if (std.mem.eql(u8, source, v1)) return r1;
    if (std.mem.eql(u8, source, v2)) return r2;
    return r3;
}

fn newSim(seed: u64) SimSys {
    var sim = SimSys.init(gpa, .{ .seed = seed });
    sim.mkdirDurable(data_dir);
    return sim;
}

fn hashOf(source: []const u8) ![nix.hash_hex_len]u8 {
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, source, &diag);
    var lock = try nix.lockAlloc(gpa, recipe, resolvedForFixture(source));
    defer lock.deinit(gpa);
    return lock.content_hash;
}

fn lockTextOf(source: []const u8, resolved: *const nix.Resolved) ![]u8 {
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, source, &diag);
    var lock = try nix.lockAlloc(gpa, recipe, resolved);
    errdefer lock.deinit(gpa);
    return lock.text;
}

fn entriesOf(s: *const sys.Sys) !usize {
    var buf: sys.PathBuf = undefined;
    const names = try s.listDir(gpa, try sys.pathZ(&buf, "{s}", .{defs}));
    defer sys.freeNames(gpa, names);
    var n: usize = 0;
    for (names) |name| {
        if (!std.mem.eql(u8, name, ".lock")) n += 1;
    }
    return n;
}

test "a recipe's name is a folder's name: lower case, digits and dashes" {
    for ([_][]const u8{ "dev", "node-22", "a", "0", "my-recipe-2", fixtures.repeat("a", 63) }) |name| try testing.expect(store.validName(name));
    for ([_][]const u8{ "", "Dev", "dev_box", "dev box", "-dev", ".new-1", ".lock", ".", "..", "a/b", "../x", "a.b", "d\x00", fixtures.repeat("a", 64) }) |name| try testing.expect(!store.validName(name));
}

test "a recipe is registered with its lock, read back held to it, replaced, listed and removed" {
    var sim = newSim(1);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};

    {
        const names = try registry.list(gpa);
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 0), names.len);
    }
    try testing.expectError(error.NotFound, registry.load(gpa, "dev"));

    const first = try registry.register(gpa, "dev", v1, r1, &diag);
    try testing.expectEqualStrings(&(try hashOf(v1)), &first.content_hash);
    try testing.expectEqualStrings(v1, sim.contents(defs ++ "/dev/recipe.toml").?);
    const want_lock = try lockTextOf(v1, r1);
    defer gpa.free(want_lock);
    try testing.expectEqualStrings(want_lock, sim.contents(defs ++ "/dev/lock.json").?);
    try testing.expectEqual(@as(usize, 1), try entriesOf(&s));

    {
        var loaded = try registry.load(gpa, "dev");
        defer loaded.deinit(gpa);
        try testing.expectEqualStrings(v1, loaded.source);
        try testing.expectEqualStrings(want_lock, loaded.lock_text);
        try testing.expectEqualStrings(&first.content_hash, &loaded.content_hash);
        try testing.expectEqualStrings(fixtures.rev_a, &loaded.pin.nixpkgs_rev);
        try testing.expectEqual(@as(usize, 2), loaded.recipe.packages().len);
        try testing.expectEqual(@as(usize, 2), loaded.resolved.value.packages.len);
    }

    const second = try registry.register(gpa, "dev", v2, r2, &diag);
    try testing.expect(!std.mem.eql(u8, &first.content_hash, &second.content_hash));
    try testing.expectEqualStrings(v2, sim.contents(defs ++ "/dev/recipe.toml").?);
    try testing.expectEqual(@as(usize, 1), try entriesOf(&s));
    {
        var loaded = try registry.load(gpa, "dev");
        defer loaded.deinit(gpa);
        try testing.expectEqualStrings(v2, loaded.source);
        try testing.expectEqualStrings(&second.content_hash, &loaded.content_hash);
    }

    _ = try registry.register(gpa, "bare", v3, r3, &diag);
    _ = try registry.register(gpa, "a-first", v1, r1, &diag);
    {
        const names = try registry.list(gpa);
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 3), names.len);
        try testing.expectEqualStrings("a-first", names[0]);
        try testing.expectEqualStrings("bare", names[1]);
        try testing.expectEqualStrings("dev", names[2]);
    }

    try registry.remove(gpa, "dev");
    try testing.expectError(error.NotFound, registry.load(gpa, "dev"));
    try testing.expectError(error.NotFound, registry.remove(gpa, "dev"));
    try testing.expect(!sim.exists(defs ++ "/dev"));
    try testing.expectEqual(@as(usize, 2), try entriesOf(&s));
    try sim.expectNoLeaks();
}

test "what is no recipe, and a name that is no name, write nothing" {
    var sim = newSim(2);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};

    try testing.expectError(error.Unreadable, registry.register(gpa, "dev", "system = \"ubuntu-26.04\"\nmodules = [\"x\"]\n", r3, &diag));
    try testing.expectEqual(toml.Reason.modules, diag.reason);
    try testing.expectEqual(@as(u32, 2), diag.line);
    for ([_][]const u8{ "", "../escape", "Dev", ".new-1", "a/b" }) |name| {
        try testing.expectError(error.BadName, registry.register(gpa, name, v1, r1, &diag));
        try testing.expectError(error.BadName, registry.load(gpa, name));
        try testing.expectError(error.BadName, registry.remove(gpa, name));
    }
    try testing.expect(!sim.exists(data_dir ++ "/recipes"));
    try sim.expectNoLeaks();
}

test "a recipe that comes with its lock is taken at the lock's resolved facts, only when the lock is its own" {
    var sim = newSim(3);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};

    var their_res = try nix.OwnedResolved.clone(gpa, r2);
    defer their_res.deinit();
    their_res.value.nix_version = "2.32.0";
    const their_lock = try lockTextOf(v2, &their_res.value);
    defer gpa.free(their_lock);

    const taken = try registry.import(gpa, "dev", v2, their_lock, &diag);
    try testing.expectEqualStrings(fixtures.rev_a, &taken.pin.nixpkgs_rev);
    try testing.expectEqualStrings("2.32.0", taken.pin.nixVersion());
    {
        var loaded = try registry.load(gpa, "dev");
        defer loaded.deinit(gpa);
        try testing.expectEqualStrings(their_lock, loaded.lock_text);
        try testing.expectEqualStrings("2.32.0", loaded.pin.nixVersion());
        try testing.expectEqualStrings(&taken.content_hash, &loaded.content_hash);
    }

    const other_lock = try lockTextOf(v1, r1);
    defer gpa.free(other_lock);
    try testing.expectError(error.LockMismatch, registry.import(gpa, "dev", v2, other_lock, &diag));
    const changed = try std.mem.replaceOwned(u8, gpa, their_lock, "https://downloads.claude.ai/", "https://downloads.example/");
    defer gpa.free(changed);
    try testing.expectError(error.LockMismatch, registry.import(gpa, "dev", v2, changed, &diag));
    try testing.expectError(error.BadLock, registry.import(gpa, "dev", v2, "{}", &diag));
    try testing.expectError(error.BadLock, registry.import(gpa, "other", v2, "not a lock", &diag));
    try testing.expectError(error.Unreadable, registry.import(gpa, "other", "nonsense", their_lock, &diag));
    try testing.expect(!sim.exists(defs ++ "/other"));
    try testing.expectEqualStrings(their_lock, sim.contents(defs ++ "/dev/lock.json").?);
    try sim.expectNoLeaks();
}

test "what is stored is held to itself when it is read" {
    var sim = newSim(4);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "dev", v2, r2, &diag);
    {
        var loaded = try registry.load(gpa, "dev");
        loaded.deinit(gpa);
    }

    const other_lock = try lockTextOf(v1, r1);
    defer gpa.free(other_lock);
    sim.writeDurable(defs ++ "/dev/lock.json", other_lock);
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));

    const own_lock = try lockTextOf(v2, r2);
    defer gpa.free(own_lock);
    sim.writeDurable(defs ++ "/dev/lock.json", own_lock);
    {
        var loaded = try registry.load(gpa, "dev");
        loaded.deinit(gpa);
    }
    const edited = try std.mem.replaceOwned(u8, gpa, v2, "lychee = \"0.24.2\"", "lychee = \"0.25.0\"");
    defer gpa.free(edited);
    sim.writeDurable(defs ++ "/dev/recipe.toml", edited);
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));

    sim.writeDurable(defs ++ "/dev/recipe.toml", "modules = 1\n");
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));
    sim.writeDurable(defs ++ "/dev/recipe.toml", v2);
    sim.removeDurable(defs ++ "/dev/lock.json");
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));

    _ = try registry.register(gpa, "dev", v2, r2, &diag);
    var loaded = try registry.load(gpa, "dev");
    loaded.deinit(gpa);
    try sim.expectNoLeaks();
}

/// A recipe and its lock as v0.1.0-preview.1 registered them (`fixtures.older_recipe`).
fn placeOlder(sim: *SimSys, text: []const u8, lock: []const u8) void {
    sim.writeDurable(defs ++ "/dev/recipe.toml", text);
    sim.writeDurable(defs ++ "/dev/lock.json", lock);
}

test "a recipe an earlier Ravine registered is told apart from a damaged one, keeps its text, and is registered again in its place" {
    var sim = newSim(77);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};
    // The folder as this build makes it, then the two files of that release in it.
    _ = try registry.register(gpa, "dev", v2, r2, &diag);
    // The second is a recipe of then that this one does not read.
    for ([_][]const u8{ fixtures.older_recipe, fixtures.older_recipe ++ "\n[agents]\nclaude-code = \"latest\"\n" }) |text| {
        placeOlder(&sim, text, fixtures.older_lock);
        try testing.expectError(error.Older, registry.load(gpa, "dev"));
    }
    var path_buf: sys.PathBuf = undefined;
    const kept = try s.readFileAlloc(gpa, try registry.textPath(&path_buf, "dev"), toml.limits.source_max);
    defer gpa.free(kept);
    try testing.expect(std.mem.startsWith(u8, kept, fixtures.older_recipe));
    // It is named with the others.
    const names = try registry.list(gpa);
    defer sys.freeNames(gpa, names);
    try testing.expectEqual(1, names.len);
    // A lock of today with a byte changed is damaged.
    const own = try lockTextOf(v2, r2);
    defer gpa.free(own);
    own[std.mem.indexOf(u8, own, "content_hash").? + 16] ^= 1;
    placeOlder(&sim, v2, own);
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));
    // An older lock is none for a recipe given with one, and gives its place to a new one.
    try testing.expectError(error.Older, registry.import(gpa, "dev", fixtures.older_recipe, fixtures.older_lock, &diag));
    placeOlder(&sim, fixtures.older_recipe, fixtures.older_lock);
    _ = try registry.register(gpa, "dev", v2, r2, &diag);
    var loaded = try registry.load(gpa, "dev");
    loaded.deinit(gpa);
    try sim.expectNoLeaks();
}

const Held = enum { nothing, first, second };

fn heldBy(registry: *const store.Registry, first: []const u8, second: []const u8) !Held {
    var loaded = registry.load(gpa, "dev") catch |err| switch (err) {
        error.NotFound => return .nothing,
        else => return err,
    };
    defer loaded.deinit(gpa);
    if (std.mem.eql(u8, loaded.source, first)) {
        try testing.expectEqualStrings(&(try hashOf(first)), &loaded.content_hash);
        return .first;
    }
    try testing.expectEqualStrings(second, loaded.source);
    try testing.expectEqualStrings(&(try hashOf(second)), &loaded.content_hash);
    return .second;
}

const stops = [_]io.sim_sys.Effect{ .crash, .crash_after, .torn, .crash_partial, .crash_zero_fill, .crash_out_of_order };

test "a registration stopped at any call leaves the old recipe with its lock or the new one with its own" {
    const calls: u64 = blk: {
        var sim = newSim(1);
        defer sim.deinit();
        const s = sim.ops();
        const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
        var diag: toml.Diagnostic = .{};
        _ = try registry.register(gpa, "dev", v1, r1, &diag);
        const before = sim.calls;
        _ = try registry.register(gpa, "dev", v2, r2, &diag);
        break :blk sim.calls - before;
    };
    try testing.expect(calls > 10);

    var seen = std.EnumArray(Held, usize).initFill(0);
    var acknowledged: usize = 0;
    for (stops, 0..) |effect, effect_index| {
        var k: u64 = 1;
        while (k <= calls) : (k += 1) {
            var sim = newSim(1000 * effect_index + k);
            defer sim.deinit();
            const s = sim.ops();
            const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
            var diag: toml.Diagnostic = .{};
            _ = try registry.register(gpa, "dev", v1, r1, &diag);

            sim.fault = .{ .at = sim.calls + k, .effect = effect };
            const done = if (registry.register(gpa, "dev", v2, r2, &diag)) |_| true else |_| false;
            try testing.expect(sim.struck);
            sim.restart();

            const held = try heldBy(&registry, v1, v2);
            seen.getPtr(held).* += 1;
            try testing.expect(held != .nothing);
            if (done) {
                acknowledged += 1;
                try testing.expectEqual(Held.second, held);
            }

            _ = try registry.register(gpa, "dev", v3, r3, &diag);
            try testing.expectEqual(Held.second, try heldBy(&registry, v1, v3));
            try testing.expectEqual(@as(usize, 1), try entriesOf(&s));
            try sim.expectNoLeaks();
        }
    }
    try testing.expect(seen.get(.first) > 0);
    try testing.expect(seen.get(.second) > 0);
    try testing.expect(acknowledged > 0);
}

test "a first registration stopped at any call leaves the recipe with its lock or nothing" {
    const calls: u64 = blk: {
        var sim = newSim(1);
        defer sim.deinit();
        const s = sim.ops();
        const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
        var diag: toml.Diagnostic = .{};
        _ = try registry.register(gpa, "dev", v1, r1, &diag);
        break :blk sim.calls;
    };
    var seen = std.EnumArray(Held, usize).initFill(0);
    for (stops, 0..) |effect, effect_index| {
        var k: u64 = 1;
        while (k <= calls) : (k += 1) {
            var sim = newSim(7000 + 1000 * effect_index + k);
            defer sim.deinit();
            const s = sim.ops();
            const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
            var diag: toml.Diagnostic = .{};
            sim.fault = .{ .at = k, .effect = effect };
            const done = if (registry.register(gpa, "dev", v1, r1, &diag)) |_| true else |_| false;
            try testing.expect(sim.struck);
            sim.restart();
            const held = try heldBy(&registry, v1, v2);
            seen.getPtr(held).* += 1;
            try testing.expect(held != .second);
            if (done) try testing.expectEqual(Held.first, held);
            _ = try registry.register(gpa, "dev", v2, r2, &diag);
            try testing.expectEqual(Held.second, try heldBy(&registry, v1, v2));
            try testing.expectEqual(@as(usize, 1), try entriesOf(&s));
            try sim.expectNoLeaks();
        }
    }
    try testing.expect(seen.get(.nothing) > 0);
    try testing.expect(seen.get(.first) > 0);
}

test "a removal stopped at any call leaves the recipe with its lock or nothing" {
    const calls: u64 = blk: {
        var sim = newSim(1);
        defer sim.deinit();
        const s = sim.ops();
        const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
        var diag: toml.Diagnostic = .{};
        _ = try registry.register(gpa, "dev", v1, r1, &diag);
        const before = sim.calls;
        try registry.remove(gpa, "dev");
        break :blk sim.calls - before;
    };
    var seen = std.EnumArray(Held, usize).initFill(0);
    for (stops, 0..) |effect, effect_index| {
        var k: u64 = 1;
        while (k <= calls) : (k += 1) {
            var sim = newSim(14000 + 1000 * effect_index + k);
            defer sim.deinit();
            const s = sim.ops();
            const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
            var diag: toml.Diagnostic = .{};
            _ = try registry.register(gpa, "dev", v1, r1, &diag);
            sim.fault = .{ .at = sim.calls + k, .effect = effect };
            const done = if (registry.remove(gpa, "dev")) |_| true else |_| false;
            try testing.expect(sim.struck);
            sim.restart();
            const held = try heldBy(&registry, v1, v2);
            seen.getPtr(held).* += 1;
            try testing.expect(held != .second);
            if (done) try testing.expectEqual(Held.nothing, held);
            _ = try registry.register(gpa, "other", v2, r2, &diag);
            try testing.expectEqual(@as(usize, if (held == .first) 2 else 1), try entriesOf(&s));
            try sim.expectNoLeaks();
        }
    }
    try testing.expect(seen.get(.nothing) > 0);
    try testing.expect(seen.get(.first) > 0);
}

test "a call that fails, the machine still up, fails the registration and keeps a recipe under the name" {
    const calls: u64 = blk: {
        var sim = newSim(1);
        defer sim.deinit();
        const s = sim.ops();
        const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
        var diag: toml.Diagnostic = .{};
        _ = try registry.register(gpa, "dev", v1, r1, &diag);
        const before = sim.calls;
        _ = try registry.register(gpa, "dev", v2, r2, &diag);
        break :blk sim.calls - before;
    };
    var failed: usize = 0;
    for ([_]io.sim_sys.Effect{ .fail, .fail_partial, .fail_dropping }) |effect| {
        var k: u64 = 1;
        while (k <= calls) : (k += 1) {
            var sim = newSim(21000 + k);
            defer sim.deinit();
            const s = sim.ops();
            const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
            var diag: toml.Diagnostic = .{};
            _ = try registry.register(gpa, "dev", v1, r1, &diag);
            sim.fault = .{ .at = sim.calls + k, .effect = effect };
            const done = if (registry.register(gpa, "dev", v2, r2, &diag)) |_| true else |err| blk: {
                try testing.expectEqual(error.IoFailed, err);
                break :blk false;
            };
            if (!done) failed += 1;
            const held = try heldBy(&registry, v1, v2);
            try testing.expect(held != .nothing);
            if (done) try testing.expectEqual(Held.second, held);
            try sim.expectNoLeaks();
            _ = try registry.register(gpa, "dev", v3, r3, &diag);
            try testing.expectEqual(@as(usize, 1), try entriesOf(&s));
        }
    }
    try testing.expect(failed > 0);
}

test "a lock is held by one writer, and the other is told it is busy or called off" {
    var sim = newSim(5);
    defer sim.deinit();
    const s = sim.ops();
    var held = try store.FileLock.acquire(&s, data_dir ++ "/x.lock", 0, 1, null);
    try testing.expectError(error.Busy, store.FileLock.acquire(&s, data_dir ++ "/x.lock", 0, 1, null));
    var stop: std.atomic.Value(bool) = .init(true);
    try testing.expectError(error.Cancelled, store.FileLock.acquire(&s, data_dir ++ "/x.lock", 60_000, 1, &stop));
    held.release();
    var again = try store.FileLock.acquire(&s, data_dir ++ "/x.lock", 0, 1, null);
    again.release();
    try sim.expectNoLeaks();
}

test "a kept disk is published only with the file that says what it was built from" {
    var sim = newSim(6);
    defer sim.deinit();
    const s = sim.ops();
    const key: store.CacheKey = .{ .arch = .arm64, .content_hash = fixtures.sha_a.* };
    var dir_buf: sys.PathBuf = undefined;
    const dir = try store.cachePath(&dir_buf, data_dir, &key, "");
    try testing.expectEqualStrings(data_dir ++ "/recipes/cache/arm64-" ++ fixtures.sha_a, dir);
    var disk_buf: sys.PathBuf = undefined;
    const disk = try store.cachePath(&disk_buf, data_dir, &key, store.disk_file);
    try testing.expectEqualStrings(data_dir ++ "/recipes/cache/arm64-" ++ fixtures.sha_a ++ "/disk.raw", disk);

    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1", 1));
    sim.mkdirDurable(data_dir ++ "/recipes");
    sim.mkdirDurable(data_dir ++ "/recipes/cache");
    sim.mkdirDurable(dir);
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1", 1));
    try testing.expectError(error.NotFound, store.readMeta(&s, gpa, dir));
    sim.writeDurable(disk, "a disk of sixteen");
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1", 1));

    const pin = nix.Pin.init(fixtures.rev_a, nix.default_nix_version).?;
    const meta = try store.Meta.init(key, pin, "base-1", 17);
    try store.writeMeta(&s, dir, &meta);
    const back = try store.readMeta(&s, gpa, dir);
    try testing.expectEqual(key.arch, back.key.arch);
    try testing.expectEqualStrings(&key.content_hash, &back.key.content_hash);
    try testing.expectEqualStrings("base-1", back.baseId());
    try testing.expectEqualStrings("2.31.3", back.pin.nixVersion());
    try testing.expectEqual(@as(u64, 17), back.disk_bytes);
    try testing.expect(try store.published(&s, gpa, data_dir, &key, "base-1", 1));

    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-2", 1));
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "", 1));
    const other_arch: store.CacheKey = .{ .arch = .x86_64, .content_hash = key.content_hash };
    try testing.expect(!try store.published(&s, gpa, data_dir, &other_arch, "base-1", 1));
    const other_hash: store.CacheKey = .{ .arch = .arm64, .content_hash = fixtures.sha_b.* };
    try testing.expect(!try store.published(&s, gpa, data_dir, &other_hash, "base-1", 1));

    sim.writeDurable(disk, "a shorter disk");
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1", 1));
    sim.writeDurable(disk, "");
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1", 1));
    sim.writeDurable(disk, "a disk of sixteen");
    try testing.expect(try store.published(&s, gpa, data_dir, &key, "base-1", 1));

    const wrong_hash = try store.Meta.init(other_hash, pin, "base-1", 17);
    try store.writeMeta(&s, dir, &wrong_hash);
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1", 1));
    const wrong_arch = try store.Meta.init(other_arch, pin, "base-1", 17);
    try store.writeMeta(&s, dir, &wrong_arch);
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1", 1));
    var meta_buf: sys.PathBuf = undefined;
    const meta_path = try store.cachePath(&meta_buf, data_dir, &key, store.meta_file);
    for ([_][]const u8{ "", "{}", "not json", "{\"meta_version\":2}", "[1]" }) |text| {
        sim.writeDurable(meta_path, text);
        try testing.expectError(error.Corrupt, store.readMeta(&s, gpa, dir));
        try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1", 1));
    }
    try testing.expectError(error.NameTooLong, store.Meta.init(key, pin, fixtures.repeat("b", store.base_id_max + 1), 1));
    try sim.expectNoLeaks();
}

/// The machine as another writer changes it in the middle of a call: `then` runs once, whole,
/// right before the first opening of a file whose path ends with `at`.
const Meanwhile = struct {
    var inner: *const sys.Sys = undefined;
    var vtable: sys.Sys.VTable = undefined;
    var at: []const u8 = "";
    var then: ?*const fn (*const store.Registry) anyerror!void = null;

    fn over(s: *const sys.Sys, path_end: []const u8, run: *const fn (*const store.Registry) anyerror!void) sys.Sys {
        inner = s;
        vtable = s.vtable.*;
        vtable.open = open;
        at = path_end;
        then = run;
        return .{ .ctx = s.ctx, .vtable = &vtable };
    }

    fn open(_: *anyopaque, path: [:0]const u8, mode: sys.OpenMode) sys.OpenError!sys.Fd {
        if (then) |run| if (std.mem.endsWith(u8, path, at)) {
            then = null;
            run(&.{ .s = inner, .data_dir = data_dir }) catch return error.OpenFailed;
        };
        return inner.open(path, mode);
    }
};

test "a recipe read while another takes its place is one of the two, whole" {
    var sim = newSim(1);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "dev", v1, r1, &diag);
    const Replaced = struct {
        fn run(r: *const store.Registry) anyerror!void {
            var d: toml.Diagnostic = .{};
            _ = try r.register(gpa, "dev", v2, r2, &d);
        }
        fn removed(r: *const store.Registry) anyerror!void {
            try r.remove(gpa, "dev");
        }
    };
    const between = Meanwhile.over(&s, "/dev/lock.json", Replaced.run);
    const reading: store.Registry = .{ .s = &between, .data_dir = data_dir };
    var loaded = try reading.load(gpa, "dev");
    defer loaded.deinit(gpa);
    try testing.expectEqualStrings(v2, loaded.source);
    try testing.expectEqualStrings(&(try hashOf(v2)), &loaded.content_hash);
    // Removed in between: it is not there, and it is not damaged.
    const gone = Meanwhile.over(&s, "/dev/lock.json", Replaced.removed);
    try testing.expectError(error.NotFound, (store.Registry{ .s = &gone, .data_dir = data_dir }).load(gpa, "dev"));
}

test "a recipe removed by two at once is not there for the second" {
    var sim = newSim(1);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "dev", v1, r1, &diag);
    const Other = struct {
        fn run(r: *const store.Registry) anyerror!void {
            try r.remove(gpa, "dev");
        }
    };
    const between = Meanwhile.over(&s, "/definitions/.lock", Other.run);
    try testing.expectError(error.NotFound, (store.Registry{ .s = &between, .data_dir = data_dir }).remove(gpa, "dev"));
}

test "what a lock cannot hold is refused when it is registered, never found damaged after" {
    // The most packages, each with as much to lock as one may have.
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    try src.writer.writeAll(fixtures.bare ++ "[packages]\n");
    const url = "https://example.com/" ++ fixtures.repeat("a", 200);
    const downloads: [nix.pkg_downloads_max][]const u8 = @splat(url);
    const unfree: [nix.pkg_unfree_names_max][]const u8 = @splat(fixtures.repeat("u", 128));
    var names: [toml.limits.packages_max][4]u8 = undefined;
    var pkgs: [toml.limits.packages_max]nix.ResolvedPackage = undefined;
    for (&names, &pkgs, 0..) |*name, *pkg, i| {
        _ = try std.fmt.bufPrint(name, "p{d:0>3}", .{i});
        try src.writer.print("{s} = \"latest\"\n", .{name});
        const arch: nix.NixpkgsArch = .{ .prebuilt = false, .downloads = &downloads };
        pkg.* = .{ .name = name, .version = "1.0", .kind = .{ .nixpkgs = .{ .unfree = true, .unfree_names = &unfree, .arm64 = arch, .x86_64 = arch } } };
    }
    const resolved: nix.Resolved = .{ .nixpkgs = &.{fixtures.commit_a}, .packages = &pkgs };
    var sim = newSim(1);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};
    try testing.expectError(error.BadLock, registry.register(gpa, "big", src.written(), &resolved, &diag));
    try testing.expectError(error.NotFound, registry.load(gpa, "big"));
}

const cache = data_dir ++ "/recipes/cache";

/// Where the disk of recipe `source` kept for `arch` is.
fn keptPath(buf: *sys.PathBuf, source: []const u8, arch: @FieldType(store.CacheKey, "arch"), leaf: []const u8) ![:0]const u8 {
    const key: store.CacheKey = .{ .arch = arch, .content_hash = try hashOf(source) };
    return store.cachePath(buf, data_dir, &key, leaf);
}

/// Keeps what a build leaves for recipe `source` on `arch`: its disk, what it was built from, its
/// log and the lock builds take in turn.
fn keepDisk(sim: *SimSys, source: []const u8, arch: @FieldType(store.CacheKey, "arch")) !void {
    sim.mkdirDurable(data_dir ++ "/recipes");
    sim.mkdirDurable(cache);
    var buf: sys.PathBuf = undefined;
    sim.mkdirDurable(try keptPath(&buf, source, arch, ""));
    for ([_][]const u8{ store.disk_file, store.meta_file, "build.log", store.build_lock_file }) |leaf| {
        sim.writeDurable(try keptPath(&buf, source, arch, leaf), "kept");
    }
}

fn isKept(s: *const sys.Sys, source: []const u8, arch: @FieldType(store.CacheKey, "arch")) !bool {
    var buf: sys.PathBuf = undefined;
    _ = s.stat(try keptPath(&buf, source, arch, store.disk_file)) catch |err| switch (err) {
        error.NotFound => return false,
        else => return err,
    };
    return true;
}

test "the disks built for a recipe go once no registered recipe has them, and no other does" {
    var sim = newSim(31);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "dev", v1, r1, &diag);
    _ = try registry.register(gpa, "same", v1, r1, &diag);
    _ = try registry.register(gpa, "other", v2, r2, &diag);
    try keepDisk(&sim, v1, .arm64);
    try keepDisk(&sim, v1, .x86_64);
    try keepDisk(&sim, v2, .arm64);
    // What Ravine did not name there is not its to remove.
    sim.mkdirDurable(cache ++ "/arm64-notes");
    sim.writeDurable(cache ++ "/arm64-notes/disk.raw", "mine");
    sim.writeDurable(cache ++ "/README", "mine");

    // Another recipe takes the name, and the one it had is registered under a second name.
    _ = try registry.register(gpa, "dev", v3, r3, &diag);
    try testing.expect(try isKept(&s, v1, .arm64));
    try testing.expect(try isKept(&s, v1, .x86_64));
    try registry.remove(gpa, "same");
    try testing.expect(!try isKept(&s, v1, .arm64));
    try testing.expect(!try isKept(&s, v1, .x86_64));
    var buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, s.stat(try keptPath(&buf, v1, .arm64, store.meta_file)));
    try testing.expect(try isKept(&s, v2, .arm64));

    // A new version of a recipe leaves the disk of the one before to nobody, as an update does.
    _ = try registry.register(gpa, "other", v1, r1, &diag);
    try testing.expect(!try isKept(&s, v2, .arm64));
    _ = try s.stat(cache ++ "/arm64-notes/disk.raw");
    _ = try s.stat(cache ++ "/README");
    try sim.expectNoLeaks();
}

test "a disk that is being built or copied is left alone until it is not" {
    var sim = newSim(32);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "dev", v1, r1, &diag);
    _ = try registry.register(gpa, "other", v2, r2, &diag);
    try keepDisk(&sim, v1, .arm64);
    var buf: sys.PathBuf = undefined;
    var building = try store.FileLock.acquire(&s, try keptPath(&buf, v1, .arm64, store.build_lock_file), 0, 1, null);
    try registry.remove(gpa, "dev");
    try testing.expect(try isKept(&s, v1, .arm64));
    building.release();
    try registry.remove(gpa, "other");
    try testing.expect(!try isKept(&s, v1, .arm64));
    // The lock stays where it was: a build that waited for it and one that comes later take the same one.
    _ = try s.stat(try keptPath(&buf, v1, .arm64, store.build_lock_file));
    try sim.expectNoLeaks();
}

test "no disk goes while a registered recipe does not say which is its own" {
    var sim = newSim(33);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "dev", v2, r2, &diag);
    _ = try registry.register(gpa, "other", v3, r3, &diag);
    try keepDisk(&sim, v1, .arm64);
    try keepDisk(&sim, v2, .arm64);
    placeOlder(&sim, fixtures.older_recipe, fixtures.older_lock);
    try registry.remove(gpa, "other");
    try testing.expect(try isKept(&s, v1, .arm64));
    try testing.expect(try isKept(&s, v2, .arm64));
    sim.writeDurable(defs ++ "/dev/lock.json", "damaged");
    _ = try registry.register(gpa, "other", v3, r3, &diag);
    try testing.expect(try isKept(&s, v1, .arm64));
    try testing.expect(try isKept(&s, v2, .arm64));
    try sim.expectNoLeaks();
}

test "a clean-up of unused disks stopped at any call leaves every recipe its disk, and the next one ends it" {
    const calls: u64 = blk: {
        var sim = newSim(1);
        defer sim.deinit();
        const s = sim.ops();
        const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
        var diag: toml.Diagnostic = .{};
        _ = try registry.register(gpa, "dev", v1, r1, &diag);
        _ = try registry.register(gpa, "other", v2, r2, &diag);
        try keepDisk(&sim, v1, .arm64);
        try keepDisk(&sim, v2, .arm64);
        const before = sim.calls;
        try registry.remove(gpa, "dev");
        break :blk sim.calls - before;
    };
    for (stops, 0..) |effect, effect_index| {
        var k: u64 = 1;
        while (k <= calls) : (k += 1) {
            var sim = newSim(41000 + 1000 * effect_index + k);
            defer sim.deinit();
            const s = sim.ops();
            const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
            var diag: toml.Diagnostic = .{};
            _ = try registry.register(gpa, "dev", v1, r1, &diag);
            _ = try registry.register(gpa, "other", v2, r2, &diag);
            try keepDisk(&sim, v1, .arm64);
            try keepDisk(&sim, v2, .arm64);
            errdefer std.debug.print("{t} at call {d} of {d}\n", .{ effect, k, calls });
            sim.fault = .{ .at = sim.calls + k, .effect = effect };
            _ = registry.remove(gpa, "dev") catch {};
            sim.restart();
            const held = try heldBy(&registry, v1, v2);
            if (held == .first) try testing.expect(try isKept(&s, v1, .arm64));
            try testing.expect(try isKept(&s, v2, .arm64));
            if (held == .first) try registry.remove(gpa, "dev") else _ = try registry.register(gpa, "third", v3, r3, &diag);
            try testing.expect(!try isKept(&s, v1, .arm64));
            try testing.expect(try isKept(&s, v2, .arm64));
            try sim.expectNoLeaks();
        }
    }
}
