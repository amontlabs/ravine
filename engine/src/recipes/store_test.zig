//! The registry of recipes and what names a kept disk (`store.zig`), on the simulated machine
//! (`io.sim_sys`): a recipe registered, replaced, imported with its lock and removed, what is
//! stored held to itself when read, and the machine stopped at every call of every writer.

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

/// Three recipes that differ: what a name holds before, during and after a change.
const v1 = fixtures.packages_only;
const v2 = fixtures.full;
const v3 = fixtures.bare;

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
    var lock = try nix.lockAlloc(gpa, recipe, &nix.Pin.pinned);
    defer lock.deinit(gpa);
    return lock.content_hash;
}

fn lockTextOf(source: []const u8, pin: *const nix.Pin) ![]u8 {
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, source, &diag);
    var lock = try nix.lockAlloc(gpa, recipe, pin);
    errdefer lock.deinit(gpa);
    return lock.text;
}

/// The names in the registry's folder but its lock: recipes, and anything a writer left.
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

    // Nothing is registered before anything is.
    {
        const names = try registry.list(gpa);
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 0), names.len);
    }
    try testing.expectError(error.NotFound, registry.load(gpa, "dev"));

    const first = try registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag);
    try testing.expectEqualStrings(&(try hashOf(v1)), &first.content_hash);
    // The recipe as it was given, and its lock, where they are said to be.
    try testing.expectEqualStrings(v1, sim.contents(defs ++ "/dev/recipe.toml").?);
    const want_lock = try lockTextOf(v1, &nix.Pin.pinned);
    defer gpa.free(want_lock);
    try testing.expectEqualStrings(want_lock, sim.contents(defs ++ "/dev/lock.json").?);
    try testing.expectEqual(@as(usize, 1), try entriesOf(&s));

    {
        var loaded = try registry.load(gpa, "dev");
        defer loaded.deinit(gpa);
        try testing.expectEqualStrings(v1, loaded.source);
        try testing.expectEqualStrings(want_lock, loaded.lock_text);
        try testing.expectEqualStrings(&first.content_hash, &loaded.content_hash);
        try testing.expectEqualStrings(nix.default_nixpkgs_rev, &loaded.pin.nixpkgs_rev);
        try testing.expectEqual(@as(usize, 2), loaded.recipe.packages().len);
    }

    // Another recipe under the same name takes its place, and leaves nothing of the first.
    const second = try registry.register(gpa, "dev", v2, &nix.Pin.pinned, &diag);
    try testing.expect(!std.mem.eql(u8, &first.content_hash, &second.content_hash));
    try testing.expectEqualStrings(v2, sim.contents(defs ++ "/dev/recipe.toml").?);
    try testing.expectEqual(@as(usize, 1), try entriesOf(&s));
    {
        var loaded = try registry.load(gpa, "dev");
        defer loaded.deinit(gpa);
        try testing.expectEqualStrings(v2, loaded.source);
        try testing.expectEqualStrings(&second.content_hash, &loaded.content_hash);
    }

    _ = try registry.register(gpa, "bare", v3, &nix.Pin.pinned, &diag);
    _ = try registry.register(gpa, "a-first", v1, &nix.Pin.pinned, &diag);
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
    {
        const names = try registry.list(gpa);
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 2), names.len);
    }
    try testing.expectEqual(@as(usize, 2), try entriesOf(&s));
    try sim.expectNoLeaks();
}

test "what is no recipe, and a name that is no name, write nothing" {
    var sim = newSim(2);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};

    try testing.expectError(error.Unreadable, registry.register(gpa, "dev", "system = \"ubuntu-26.04\"\npieces = [\"x\"]\n", &nix.Pin.pinned, &diag));
    try testing.expectEqual(toml.Reason.pieces, diag.reason);
    try testing.expectEqual(@as(u32, 2), diag.line);
    for ([_][]const u8{ "", "../escape", "Dev", ".new-1", "a/b" }) |name| {
        try testing.expectError(error.BadName, registry.register(gpa, name, v1, &nix.Pin.pinned, &diag));
        try testing.expectError(error.BadName, registry.load(gpa, name));
        try testing.expectError(error.BadName, registry.remove(gpa, name));
    }
    // Not a file, not a folder: the machine was not asked for one.
    try testing.expect(!sim.exists(data_dir ++ "/recipes"));
    try sim.expectNoLeaks();
}

test "a recipe that comes with its lock is taken at the lock's pins, only when the lock is its own" {
    var sim = newSim(3);
    defer sim.deinit();
    const s = sim.ops();
    const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
    var diag: toml.Diagnostic = .{};

    // The lock another host made, at pins that are not this host's defaults.
    const their_pin = nix.Pin.init(fixtures.repeat("0123456789abcdef0123", 2), "2.32.0").?;
    const their_lock = try lockTextOf(v2, &their_pin);
    defer gpa.free(their_lock);

    const taken = try registry.import(gpa, "dev", v2, their_lock, &diag);
    try testing.expectEqualStrings(&their_pin.nixpkgs_rev, &taken.pin.nixpkgs_rev);
    try testing.expectEqualStrings("2.32.0", taken.pin.nixVersion());
    {
        var loaded = try registry.load(gpa, "dev");
        defer loaded.deinit(gpa);
        try testing.expectEqualStrings(their_lock, loaded.lock_text);
        try testing.expectEqualStrings("2.32.0", loaded.pin.nixVersion());
        try testing.expectEqualStrings(&taken.content_hash, &loaded.content_hash);
    }

    // The lock of another recipe, a lock that was changed, and what is no lock: each is
    // refused, and what was registered stays.
    const other_lock = try lockTextOf(v1, &their_pin);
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
    _ = try registry.register(gpa, "dev", v2, &nix.Pin.pinned, &diag);
    {
        var loaded = try registry.load(gpa, "dev");
        loaded.deinit(gpa);
    }

    // The lock of another recipe put beside this one by hand.
    const other_lock = try lockTextOf(v1, &nix.Pin.pinned);
    defer gpa.free(other_lock);
    sim.writeDurable(defs ++ "/dev/lock.json", other_lock);
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));

    // The recipe changed by hand under its lock.
    const own_lock = try lockTextOf(v2, &nix.Pin.pinned);
    defer gpa.free(own_lock);
    sim.writeDurable(defs ++ "/dev/lock.json", own_lock);
    {
        var loaded = try registry.load(gpa, "dev");
        loaded.deinit(gpa);
    }
    const edited = try std.mem.replaceOwned(u8, gpa, v2, "node = \"22\"", "node = \"24\"");
    defer gpa.free(edited);
    sim.writeDurable(defs ++ "/dev/recipe.toml", edited);
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));

    // A recipe that is no recipe any more, and a lock that is gone.
    sim.writeDurable(defs ++ "/dev/recipe.toml", "pieces = 1\n");
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));
    sim.writeDurable(defs ++ "/dev/recipe.toml", v2);
    sim.removeDurable(defs ++ "/dev/lock.json");
    try testing.expectError(error.Corrupt, registry.load(gpa, "dev"));

    // Registering it again puts it right.
    _ = try registry.register(gpa, "dev", v2, &nix.Pin.pinned, &diag);
    var loaded = try registry.load(gpa, "dev");
    loaded.deinit(gpa);
    try sim.expectNoLeaks();
}

/// What the name `dev` may hold after a writer was stopped.
const Held = enum { nothing, first, second };

/// What `dev` holds: a recipe with its own lock, or nothing. Anything else fails the test.
fn heldBy(registry: *const store.Registry, first: []const u8, second: []const u8) !Held {
    var loaded = registry.load(gpa, "dev") catch |err| switch (err) {
        error.NotFound => return .nothing,
        else => return err,
    };
    defer loaded.deinit(gpa);
    // `load` held the lock to the recipe: only which recipe it is is left to say.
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
    // How many calls a registration over another makes.
    const calls: u64 = blk: {
        var sim = newSim(1);
        defer sim.deinit();
        const s = sim.ops();
        const registry: store.Registry = .{ .s = &s, .data_dir = data_dir };
        var diag: toml.Diagnostic = .{};
        _ = try registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag);
        const before = sim.calls;
        _ = try registry.register(gpa, "dev", v2, &nix.Pin.pinned, &diag);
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
            _ = try registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag);

            sim.fault = .{ .at = sim.calls + k, .effect = effect };
            const done = if (registry.register(gpa, "dev", v2, &nix.Pin.pinned, &diag)) |_| true else |_| false;
            try testing.expect(sim.struck);
            sim.restart();

            const held = try heldBy(&registry, v1, v2);
            seen.getPtr(held).* += 1;
            // The name never loses its recipe to a registration.
            try testing.expect(held != .nothing);
            // A registration that returned is on the disk.
            if (done) {
                acknowledged += 1;
                try testing.expectEqual(Held.second, held);
            }

            // The next writer finds a registry it can write, and leaves only recipes in it.
            _ = try registry.register(gpa, "dev", v3, &nix.Pin.pinned, &diag);
            try testing.expectEqual(Held.second, try heldBy(&registry, v1, v3));
            try testing.expectEqual(@as(usize, 1), try entriesOf(&s));
            try sim.expectNoLeaks();
        }
    }
    // The sweep saw the registry before the change and after it, and a registration that
    // returned although the machine stopped under its last steps.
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
        _ = try registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag);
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
            const done = if (registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag)) |_| true else |_| false;
            try testing.expect(sim.struck);
            sim.restart();
            const held = try heldBy(&registry, v1, v2);
            seen.getPtr(held).* += 1;
            try testing.expect(held != .second);
            if (done) try testing.expectEqual(Held.first, held);
            _ = try registry.register(gpa, "dev", v2, &nix.Pin.pinned, &diag);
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
        _ = try registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag);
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
            _ = try registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag);
            sim.fault = .{ .at = sim.calls + k, .effect = effect };
            const done = if (registry.remove(gpa, "dev")) |_| true else |_| false;
            try testing.expect(sim.struck);
            sim.restart();
            const held = try heldBy(&registry, v1, v2);
            seen.getPtr(held).* += 1;
            try testing.expect(held != .second);
            if (done) try testing.expectEqual(Held.nothing, held);
            // The next writer sweeps what the removal left.
            _ = try registry.register(gpa, "other", v2, &nix.Pin.pinned, &diag);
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
        _ = try registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag);
        const before = sim.calls;
        _ = try registry.register(gpa, "dev", v2, &nix.Pin.pinned, &diag);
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
            _ = try registry.register(gpa, "dev", v1, &nix.Pin.pinned, &diag);
            sim.fault = .{ .at = sim.calls + k, .effect = effect };
            const done = if (registry.register(gpa, "dev", v2, &nix.Pin.pinned, &diag)) |_| true else |err| blk: {
                try testing.expectEqual(error.IoFailed, err);
                break :blk false;
            };
            if (!done) failed += 1;
            // Without a stop, a reader sees the old pair or the new pair at once.
            const held = try heldBy(&registry, v1, v2);
            try testing.expect(held != .nothing);
            if (done) try testing.expectEqual(Held.second, held);
            try sim.expectNoLeaks();
            _ = try registry.register(gpa, "dev", v3, &nix.Pin.pinned, &diag);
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

    // No folder, an empty folder, a disk alone, what says what it was built from alone.
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1"));
    sim.mkdirDurable(data_dir ++ "/recipes");
    sim.mkdirDurable(data_dir ++ "/recipes/cache");
    sim.mkdirDurable(dir);
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1"));
    try testing.expectError(error.NotFound, store.readMeta(&s, gpa, dir));
    sim.writeDurable(disk, "a disk of sixteen");
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1"));

    const meta = try store.Meta.init(key, nix.Pin.pinned, "base-1", 17);
    try store.writeMeta(&s, dir, &meta);
    const back = try store.readMeta(&s, gpa, dir);
    try testing.expectEqual(key.arch, back.key.arch);
    try testing.expectEqualStrings(&key.content_hash, &back.key.content_hash);
    try testing.expectEqualStrings("base-1", back.baseId());
    try testing.expectEqualStrings("2.31.3", back.pin.nixVersion());
    try testing.expectEqual(@as(u64, 17), back.disk_bytes);
    try testing.expect(try store.published(&s, gpa, data_dir, &key, "base-1"));

    // Another base system, another architecture, another recipe: each is another disk.
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-2"));
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, ""));
    const other_arch: store.CacheKey = .{ .arch = .x86_64, .content_hash = key.content_hash };
    try testing.expect(!try store.published(&s, gpa, data_dir, &other_arch, "base-1"));
    const other_hash: store.CacheKey = .{ .arch = .arm64, .content_hash = fixtures.sha_b.* };
    try testing.expect(!try store.published(&s, gpa, data_dir, &other_hash, "base-1"));

    // A disk of another size than the one that was published, and none at all.
    sim.writeDurable(disk, "a shorter disk");
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1"));
    sim.writeDurable(disk, "");
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1"));
    sim.writeDurable(disk, "a disk of sixteen");
    try testing.expect(try store.published(&s, gpa, data_dir, &key, "base-1"));

    // A file that names another recipe or architecture than its folder's, and what is not one.
    const wrong_hash = try store.Meta.init(other_hash, nix.Pin.pinned, "base-1", 17);
    try store.writeMeta(&s, dir, &wrong_hash);
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1"));
    const wrong_arch = try store.Meta.init(other_arch, nix.Pin.pinned, "base-1", 17);
    try store.writeMeta(&s, dir, &wrong_arch);
    try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1"));
    var meta_buf: sys.PathBuf = undefined;
    const meta_path = try store.cachePath(&meta_buf, data_dir, &key, store.meta_file);
    for ([_][]const u8{ "", "{}", "not json", "{\"meta_version\":2}", "[1]" }) |text| {
        sim.writeDurable(meta_path, text);
        try testing.expectError(error.Corrupt, store.readMeta(&s, gpa, dir));
        try testing.expect(!try store.published(&s, gpa, data_dir, &key, "base-1"));
    }
    try testing.expectError(error.NameTooLong, store.Meta.init(key, nix.Pin.pinned, fixtures.repeat("b", store.base_id_max + 1), 1));
    try sim.expectNoLeaks();
}
