//! Recipe definitions, isolated resolution, preflight, updates, and cached disks. A lock that comes
//! from elsewhere is used once each nixpkgs commit it names is known to be on the branch recipes
//! are built from (`holdToBranch`), before it is sent to a server too. A remote build
//! sends the recipe and its lock through the registered host's SSH session. On either host, the
//! helper builds in an isolated computer and the builder checks the resulting disk before it
//! enters the cache.
//!
//! `computers setup --recipe` (`calls.zig`) makes a computer from a recipe with what is here:
//! `ready` checks the recipe for this machine and keeps its disk, `Ready.claim` lays the copy
//! the engine's setup takes, and `setupOnHost` has a registered host do the whole of it.

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");
const recipes = @import("recipes");
const calls = @import("calls.zig");
const parse = @import("parse.zig");
const text = @import("text.zig");
const Failure = @import("failure.zig").Failure;
const RecipeFailure = @import("failure.zig").RecipeFailure;

const sys = io.sys;
const socket = io.socket;
const remote = io.remote;
const c = std.c;
const World = calls.World;
const Registry = recipes.Registry;
const store = recipes.store;
const checked = recipes.checked;
const toml = recipes.toml;
const nix = recipes.nix;
const preflight = recipes.preflight;
const builder = recipes.builder;
const helper_build = recipes.helper_build;
const resolve = recipes.resolve;
const Arch = recipes.catalog.Arch;
const Writer = std.Io.Writer;

const native_arch = Arch.native;

const Error = Writer.Error || error{OutOfMemory};

pub fn execute(world: *const World, req: *const parse.Request, args: parse.RecipeArgs) error{OutOfMemory}!?Failure {
    return act(world, req, args) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => @as(Failure, .output_failed),
    };
}

fn act(world: *const World, req: *const parse.Request, args: parse.RecipeArgs) Error!?Failure {
    // Preflight of a file has no dependency on the registry or an engine.
    switch (args) {
        .plan => |p| if (isFile(p.source)) return planFile(world, p.source, p.arch orelse native_arch, req.json),
        .add, .update, .list, .show, .remove, .build, .import_and_build, .stamp => {},
        .holds_locks => {
            try world.out.writeAll(holds_locks_line ++ "\n");
            return null;
        },
    }
    var data_buf: sys.PathBuf = undefined;
    const data = req.data orelse (io.default_data.defaultData(&data_buf, world.env, world.darwin) catch return .data_dir_too_long) orelse return .no_data_dir;
    const registry: Registry = .{ .s = &sys.real, .data_dir = data };
    return switch (args) {
        .add => |a| add(world, &registry, a.name, a.file, a.lock, a.yes, a.paths, askInComputer),
        .update => |u| update(world, &registry, u.name, u.package, u.yes, u.paths),
        .list => list(world, &registry),
        .show => |name| show(world, &registry, name),
        .plan => |p| planNamed(world, &registry, p.source, p.arch orelse native_arch, req.json),
        .remove => |name| remove(world, &registry, name),
        .build => |b| build(world, &registry, b.name, req.host, b.paths),
        .import_and_build => |name| importAndBuild(world, &registry, name, askInComputer),
        // Answered above: it takes no data directory.
        .holds_locks => null,
        .stamp => |s| stamp(world, &registry, s.name, s.dir, s.disk_mib),
    };
}

fn isFile(source: []const u8) bool {
    return std.mem.endsWith(u8, source, ".toml") or std.mem.indexOfScalar(u8, source, '/') != null;
}

const SourceError = error{ OutOfMemory, SourceUnreadable, SourceTooLarge };

fn readBoundedFile(gpa: std.mem.Allocator, file: []const u8, max_bytes: usize) SourceError![]u8 {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}", .{file}) catch return error.SourceUnreadable;
    return sys.readFileAlloc(gpa, path, max_bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.SourceTooLarge,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => error.SourceUnreadable,
    };
}

fn readSource(gpa: std.mem.Allocator, file: []const u8) SourceError![]u8 {
    return readBoundedFile(gpa, file, toml.limits.source_max);
}

fn sourceFailure(err: SourceError) error{OutOfMemory}!Failure {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SourceUnreadable => .{ .recipe = .recipe_source_unreadable },
        error.SourceTooLarge => .{ .recipe = .recipe_source_too_large },
    };
}

fn registryFailure(err: (store.RegisterError || store.LoadError || store.RemoveError)) error{OutOfMemory}!Failure {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadName => .{ .recipe = .invalid_recipe_name },
        error.NotFound => .{ .recipe = .recipe_not_found },
        error.Corrupt, error.BadLock, error.LockMismatch => .{ .recipe = .recipe_lock_invalid },
        error.Older => .{ .recipe = .recipe_lock_older },
        error.Busy => .{ .recipe = .recipe_registry_busy },
        error.IoFailed => .{ .recipe = .recipe_io_failed },
        error.Unreadable => .{ .recipe = .recipe_preflight_refused },
    };
}

/// Why the registered recipe `name` could not be read. Of one an earlier Ravine registered it says
/// where its text is, which may be the only copy, and how the recipe is registered again.
fn loadFailure(world: *const World, registry: *const Registry, name: []const u8, err: store.LoadError) Error!Failure {
    switch (err) {
        error.Older => try sayOlder(world, registry, name, "."),
        error.BadName, error.NotFound, error.Corrupt, error.IoFailed, error.OutOfMemory => {},
    }
    return registryFailure(err);
}

/// Says that an earlier Ravine registered the recipe `name`, and how it is registered again: with its
/// kept text when `add` takes it as it is. That Ravine read what this one refuses, such as `[agents]`:
/// what to change is then said, for a copy, since the kept text is Ravine's own.
fn sayOlder(world: *const World, registry: *const Registry, name: []const u8, so: []const u8) Error!void {
    try world.err.writeAll("Recipe ");
    try io.printable.writeEscaped(world.err, name);
    try world.err.writeAll(" was registered by an earlier Ravine");
    try world.err.writeAll(so);
    var buf: sys.PathBuf = undefined;
    const path = registry.textPath(&buf, name) catch |err| switch (err) {
        // Too long to name: the failure says how it is registered again.
        error.IoFailed => {
            try world.err.writeByte('\n');
            return world.err.flush();
        },
    };
    const report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(report);
    const source: ?[]u8 = readSource(world.gpa, path) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.SourceUnreadable, error.SourceTooLarge => null,
    };
    defer if (source) |s| world.gpa.free(s);
    const taken = if (source) |s| readEither(report, s, null) != null else false;
    if (taken) {
        try world.err.writeAll(" Its text is kept: ravine recipe add ");
        try io.printable.writeEscaped(world.err, name);
        try world.err.writeByte(' ');
        try text.writeQuoted(world.err, path);
        try world.err.writeAll(" registers it again.\n");
    } else {
        try world.err.writeAll(" Its text is kept in ");
        try text.writeQuoted(world.err, path);
        try world.err.writeAll(". Copy it, change the copy, and register that: ravine recipe add ");
        try io.printable.writeEscaped(world.err, name);
        try world.err.writeAll(" <file.toml>\n");
        if (source != null) try report.writeText(world.err);
    }
    try world.err.flush();
}

/// Writes the end of the log of a computer that resolved or built, and ends its last line. The
/// computer wrote it: no character of it reaches the terminal as a command to it. The carriage
/// return at a line's end is left out: `ssh` writes one, and the console's is in the log as the
/// two characters `\r`.
fn writeLogTail(world: *const World, tail: []const u8) Error!void {
    if (tail.len == 0) return;
    var lines = std.mem.splitScalar(u8, std.mem.cutSuffix(u8, tail, "\n") orelse tail, '\n');
    while (lines.next()) |line| {
        try text.writeLines(world.err, std.mem.cutSuffix(u8, line, "\\r") orelse std.mem.trimEnd(u8, line, "\r"), .text);
        try world.err.writeByte('\n');
    }
}

fn resolveFailure(world: *const World, err: resolve.Error, report: *const resolve.Report) Error!Failure {
    const pkg = report.package();
    const detail = report.detail();
    // The computer that resolved wrote the log, and what the detail quotes: no character of
    // either reaches the terminal as a command to it.
    if (detail.len != 0) {
        try world.err.writeAll(if (pkg.len != 0) "Package " else "Resolve");
        try text.writeLines(world.err, pkg, .text);
        try world.err.writeAll(": ");
        try text.writeLines(world.err, detail, .text);
        try world.err.writeByte('\n');
    }
    try writeLogTail(world, report.logTail());
    try world.err.flush();
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PackageNotFound => .{ .recipe = .recipe_package_not_found },
        error.PinUnsatisfied => .{ .recipe = .recipe_pin_unsatisfied },
        error.AmbiguousAsset => .{ .recipe = .recipe_ambiguous_asset },
        error.UnstatedDownloads => .{ .recipe = .recipe_unstated_downloads },
        error.BranchUnverified,
        error.TooManyCommits,
        error.TooManyBuildHosts,
        error.DownloadFailed,
        error.ResolveFailed,
        error.IoFailed,
        => .{ .recipe = .recipe_resolve_failed },
        error.BaseMissing => .{ .recipe = .recipe_base_missing },
        error.ResolveTimedOut => .{ .recipe = .recipe_build_timed_out },
        error.Cancelled => .{ .recipe = .recipe_cancelled },
    };
}

fn readPreflight(report: *preflight.Report, source: []const u8, resolved: ?*const nix.Resolved, arch: Arch) ?*const preflight.Plan {
    return readPreflightFor(.none, report, source, resolved, arch);
}

fn readPreflightFor(bounds: preflight.HostBounds, report: *preflight.Report, source: []const u8, resolved: ?*const nix.Resolved, arch: Arch) ?*const preflight.Plan {
    return preflight.check(report, source, resolved, arch, bounds) catch |err| switch (err) {
        error.Unreadable, error.Refused => null,
    };
}

/// The CPUs and the memory of this machine, which one of its computers can have. What the machine
/// does not say bounds nothing.
fn machineBounds() preflight.HostBounds {
    const none: preflight.HostBounds = .none;
    return .{
        .cpus = std.math.lossyCast(u32, std.Thread.getCpuCount() catch none.cpus),
        .memory_mib = memoryBoundMib(std.process.totalSystemMemory() catch std.math.maxInt(u64)),
        .disk_mib = none.disk_mib,
    };
}

/// The MiB one computer of a machine that says it has `bytes` of memory may have: rounded up to
/// a whole GiB, since Linux leaves out what its kernel and the firmware keep, and a machine of
/// 8 GiB says 7.7.
fn memoryBoundMib(bytes: u64) u64 {
    const gib = 1024 * 1024 * 1024;
    return (bytes / gib + @intFromBool(bytes % gib != 0)) * 1024;
}

fn sayPreflight(world: *const World, report: *const preflight.Report, json: bool) Writer.Error!void {
    if (json) return report.writeJson(world.out);
    return report.writeText(world.out);
}

/// The recipe's plan for this machine, or for the other architecture when it only fits there.
/// Null when it gives neither: `report` then holds why not here, and it is said.
fn planForEither(world: *const World, report: *preflight.Report, source: []const u8, resolved: ?*const nix.Resolved) Writer.Error!?*const preflight.Plan {
    if (readEither(report, source, resolved)) |plan| return plan;
    try sayPreflight(world, report, false);
    return null;
}

/// `planForEither`, with nothing said.
fn readEither(report: *preflight.Report, source: []const u8, resolved: ?*const nix.Resolved) ?*const preflight.Plan {
    if (readPreflight(report, source, resolved, native_arch)) |plan| return plan;
    if (readPreflight(report, source, resolved, otherArch(native_arch))) |plan| return plan;
    _ = readPreflight(report, source, resolved, native_arch);
    return null;
}

fn otherArch(arch: Arch) Arch {
    return switch (arch) {
        .arm64 => .x86_64,
        .x86_64 => .arm64,
    };
}

/// Asks for explicit y/N approval on a terminal, or accepts immediately with `--yes`.
/// Without a terminal and without `--yes`, refuses fail-closed (`recipe_not_approved`).
fn askApproval(world: *const World, yes: bool, prompt: []const u8) Writer.Error!bool {
    if (yes) return true;
    if (c.isatty(world.stdin) != 1) return false;
    try world.out.writeAll(prompt);
    try world.out.flush();
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        var one: [1]u8 = undefined;
        const n = sys.readSome(world.stdin, &one) catch return false;
        if (n == 0) break;
        if (one[0] == '\n') break;
        buf[len] = one[0];
        len += 1;
    }
    const answer = std.mem.trim(u8, buf[0..len], " \t\r");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

/// Returns whether resolving `recipe` under `(previous, mode, scope)` will contact any direct
/// (outside-nixpkgs) host.
fn willResolveDirect(recipe: *const toml.Recipe, previous: ?*const nix.Resolved, mode: resolve.Mode, scope: resolve.Scope) bool {
    for (recipe.packages()) |*rp| {
        const direct = switch (rp.origin) {
            .nixpkgs => false,
            .github, .url => true,
        };
        if (!direct) continue;
        if (resolve.shouldKeepPrevious(rp, previous, mode, scope) == null) return true;
    }
    return false;
}

/// Lists every direct (non-nixpkgs) host `recipe` will contact during resolution and asks the
/// user before talking to them (`packages-from-outside-nixpkgs`).
fn confirmDirectResolve(world: *const World, recipe: *const toml.Recipe, previous: ?*const nix.Resolved, mode: resolve.Mode, scope: resolve.Scope, yes: bool) Writer.Error!bool {
    if (!willResolveDirect(recipe, previous, mode, scope)) return true;
    if (yes) return true;
    const hosts = nix.resolveHosts(recipe) catch return false;
    try world.out.writeAll("This recipe names packages outside nixpkgs. Resolving them will contact:\n");
    for (hosts.slice()) |h| {
        if (isNixBaseHost(h)) continue;
        try world.out.print("  {s}\n", .{h});
    }
    return askApproval(world, false, "Contact these hosts to resolve direct packages? [y/N] ");
}

fn isNixBaseHost(host: []const u8) bool {
    for (nix.nix_hosts) |h| {
        if (std.mem.eql(u8, h, host)) return true;
    }
    return false;
}

/// Where a lock comes from, as to the nixpkgs commits it names.
const Source = union(enum) {
    /// A resolve of this Ravine, which went on from the lock given when there was one: it found on
    /// the branch itself each commit it did not take from there.
    resolved_from: ?*const nix.Resolved,
    /// Anywhere else: a file, another machine, or a data directory written before commits were
    /// noted (`recipes.checked`).
    elsewhere,
};

/// Asks GitHub whether nixpkgs commits are on the branch recipes are built from, and gives null
/// when all are: `askInComputer`, or a test's stand-in.
const Ask = *const fn (world: *const World, data: []const u8, commits: []const nix.NixpkgsCommit, paths: parse.RecipePaths) Error!?Failure;

/// Holds a lock to the branch recipes are built from (`nix-under-recipes-v2`): it builds with a Nix
/// that checks what it fetches (`nix.holdsCommits`), and each nixpkgs commit of `resolved` is known
/// to be on the branch, or asked about now. The lock is refused when one is not, or when GitHub
/// cannot be asked. A commit once found there is not asked about again.
fn holdToBranch(world: *const World, data: []const u8, resolved: *const nix.Resolved, source: Source, paths: parse.RecipePaths, ask: Ask) Error!?Failure {
    const s = &sys.real;
    if (!nix.holdsCommits(resolved.nix_version)) {
        try world.err.print("The lock builds with Nix {s}. Ravine builds with Nix {s}.\n", .{ resolved.nix_version, nix.default_nix_version });
        try world.err.flush();
        return .{ .recipe = .recipe_nix_untrusted };
    }
    switch (source) {
        .elsewhere => {},
        .resolved_from => |previous| checked.note(s, data, checked.found(resolved, previous).slice()) catch return .{ .recipe = .recipe_io_failed },
    }
    const left = checked.unknown(s, data, resolved);
    if (left.len == 0) return null;
    if (!makeDataDir(data)) return .{ .recipe = .recipe_io_failed };
    try world.err.print("Asking GitHub, from a computer with no secret, whether {s} on {s}.\n", .{ if (left.len == 1) "the lock's nixpkgs commit is" else "the lock's nixpkgs commits are", nix.nixpkgs_branch });
    try world.err.flush();
    if (try ask(world, data, left.slice(), paths)) |failed| return failed;
    checked.note(s, data, left.slice()) catch return .{ .recipe = .recipe_io_failed };
    return null;
}

fn askInComputer(world: *const World, data: []const u8, commits: []const nix.NixpkgsCommit, paths: parse.RecipePaths) Error!?Failure {
    var arena_state: std.heap.ArenaAllocator = .init(world.gpa);
    defer arena_state.deinit();
    const vm = switch (try locateLocalVmPaths(arena_state.allocator(), world, data, paths)) {
        .ok => |v| v,
        .failed => |f| return f,
    };
    if (vm.noRoom()) |failed| return failed;
    var local_vm: LocalVm = undefined;
    local_vm.init(world, &vm);
    const cfg = local_vm.config(data, world, &vm);
    if (world.building_recipe) |building| building.store(true, .release);
    defer if (world.building_recipe) |building| building.store(false, .release);
    var report: resolve.Report = .{};
    resolve.checkCommits(world.gpa, &cfg, commits, &report) catch |err| {
        if (world.stop) |stopping| if (stopping.load(.acquire)) return .{ .recipe = .recipe_cancelled };
        return try askFailure(world, err, &report);
    };
    return null;
}

/// Says why the commits of a lock were not found on the branch. Whatever kept GitHub from being
/// asked leaves them unasked, and the lock unused.
fn askFailure(world: *const World, err: resolve.Error, report: *const resolve.Report) Error!Failure {
    const failure = try resolveFailure(world, err, report);
    return switch (err) {
        error.BranchUnverified => .{ .recipe = .recipe_branch_unverified },
        error.DownloadFailed, error.ResolveFailed, error.ResolveTimedOut => .{ .recipe = .recipe_branch_unasked },
        error.PackageNotFound,
        error.PinUnsatisfied,
        error.AmbiguousAsset,
        error.UnstatedDownloads,
        error.BaseMissing,
        error.Cancelled,
        error.TooManyCommits,
        error.TooManyBuildHosts,
        error.IoFailed,
        error.OutOfMemory,
        => failure,
    };
}

fn add(world: *const World, registry: *const Registry, name: []const u8, file: []const u8, lock_file: ?[]const u8, yes: bool, paths: parse.RecipePaths, ask: Ask) Error!?Failure {
    if (!store.validName(name)) return .{ .recipe = .invalid_recipe_name };
    const source = readSource(world.gpa, file) catch |err| return try sourceFailure(err);
    defer world.gpa.free(source);
    const static_report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(static_report);

    const planned = try planForEither(world, static_report, source, null) orelse return .{ .recipe = .recipe_preflight_refused };
    const canonical = try toml.canonicalAlloc(world.gpa, planned.recipe);
    defer world.gpa.free(canonical);

    const locked_report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(locked_report);

    // The recipe registered under this name, whose place this one takes.
    var prev_loaded: ?store.Loaded = registry.load(world.gpa, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound, error.BadName, error.Corrupt, error.Older, error.IoFailed => null,
    };
    defer if (prev_loaded) |*pl| pl.deinit(world.gpa);
    const previous: ?*const nix.Resolved = if (prev_loaded) |*pl| &pl.resolved.value else null;

    if (lock_file) |lf| {
        const lock_bytes = readBoundedFile(world.gpa, lf, nix.lock_max) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SourceUnreadable, error.SourceTooLarge => .{ .recipe = .recipe_lock_invalid },
        };
        defer world.gpa.free(lock_bytes);
        var verified = nix.verifyLock(world.gpa, planned.recipe, lock_bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge, error.BadLock, error.LockMismatch => .{ .recipe = .recipe_lock_invalid },
            error.Older => .{ .recipe = .recipe_lock_older },
        };
        defer verified.deinit();
        if (try holdToBranch(world, registry.data_dir, &verified.resolved.value, .elsewhere, paths, ask)) |failed| return failed;

        const locked_plan = try planForEither(world, locked_report, canonical, &verified.resolved.value) orelse return .{ .recipe = .recipe_preflight_refused };
        locked_report.outcome.plan.markFirstSeen(previous);
        try sayPreflight(world, locked_report, false);
        if (!try askApproval(world, yes, "\nApprove and register this recipe? [y/N] ")) {
            return .{ .recipe = .recipe_not_approved };
        }
        if (!makeDataDir(registry.data_dir)) return .{ .recipe = .recipe_io_failed };
        var diag: toml.Diagnostic = .{};
        return sayRegistered(world, name, locked_plan.arch, registry.import(world.gpa, name, canonical, lock_bytes, &diag), &diag);
    }

    // Live resolve in an isolated computer; reuse unchanged entries from an existing recipe of
    // the same name if one is already registered.
    if (!try confirmDirectResolve(world, planned.recipe, previous, .add, .all, yes)) {
        return .{ .recipe = .recipe_not_approved };
    }

    if (!makeDataDir(registry.data_dir)) return .{ .recipe = .recipe_io_failed };
    var res_report: resolve.Report = .{};
    var resolved = switch (try resolveLocal(world, registry.data_dir, planned.recipe, previous, .add, .all, paths, &res_report)) {
        .ok => |r| r,
        .failed => |f| return f,
    };
    defer resolved.deinit();
    if (try holdToBranch(world, registry.data_dir, &resolved.value, .{ .resolved_from = previous }, paths, ask)) |failed| return failed;

    const locked_plan = try planForEither(world, locked_report, canonical, &resolved.value) orelse return .{ .recipe = .recipe_preflight_refused };
    locked_report.outcome.plan.markFirstSeen(previous);
    try sayPreflight(world, locked_report, false);
    if (!try askApproval(world, yes, "\nApprove and register this recipe? [y/N] ")) {
        return .{ .recipe = .recipe_not_approved };
    }
    var diag: toml.Diagnostic = .{};
    return sayRegistered(world, name, locked_plan.arch, registry.register(world.gpa, name, canonical, &resolved.value, &diag), &diag);
}

/// Says that the recipe `name` is registered, or why it is not.
fn sayRegistered(world: *const World, name: []const u8, arch: Arch, result: store.RegisterError!store.Registered, diag: *const toml.Diagnostic) Error!?Failure {
    const registered = result catch |err| {
        switch (err) {
            error.Unreadable => {
                try diag.write(world.out);
                try world.out.writeByte('\n');
            },
            error.BadName, error.BadLock, error.LockMismatch, error.Older, error.Busy, error.IoFailed, error.OutOfMemory => {},
        }
        return try registryFailure(err);
    };
    try world.out.print("\nRegistered {s} ({s})\nContent hash {s}\nNix {s} at nixpkgs {s}\n", .{
        name, arch.name(), &registered.content_hash, registered.pin.nixVersion(), &registered.pin.nixpkgs_rev,
    });
    return null;
}

fn update(world: *const World, registry: *const Registry, name: []const u8, package: ?[]const u8, yes: bool, paths: parse.RecipePaths) Error!?Failure {
    if (!store.validName(name)) return .{ .recipe = .invalid_recipe_name };
    var loaded = registry.load(world.gpa, name) catch |err| return try loadFailure(world, registry, name, err);
    defer loaded.deinit(world.gpa);

    const scope: resolve.Scope = if (package) |pkg| blk: {
        if (loaded.recipe.findPackage(pkg) == null) {
            try world.err.print("Recipe {s} has no package {s}.\n", .{ name, pkg });
            try world.err.flush();
            return .{ .recipe = .recipe_package_not_found };
        }
        break :blk .{ .one = pkg };
    } else .all;

    if (!try confirmDirectResolve(world, loaded.recipe, &loaded.resolved.value, .update, scope, yes)) {
        return .{ .recipe = .recipe_not_approved };
    }

    var res_report: resolve.Report = .{};
    var next = switch (try resolveLocal(world, registry.data_dir, loaded.recipe, &loaded.resolved.value, .update, scope, paths, &res_report)) {
        .ok => |r| r,
        .failed => |f| return f,
    };
    defer next.deinit();

    var next_lock = nix.lockAlloc(world.gpa, loaded.recipe, &next.value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
    defer next_lock.deinit(world.gpa);

    if (std.mem.eql(u8, &next_lock.content_hash, &loaded.content_hash)) {
        try world.out.print("Recipe {s} is already up to date.\n", .{name});
        return null;
    }
    if (try holdToBranch(world, registry.data_dir, &next.value, .{ .resolved_from = &loaded.resolved.value }, paths, askInComputer)) |failed| return failed;

    try writeUpdateDiff(world.out, loaded.recipe, scope, &loaded.resolved.value, &next.value);
    try world.out.writeByte('\n');

    const locked_report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(locked_report);
    _ = try planForEither(world, locked_report, loaded.source, &next.value) orelse return .{ .recipe = .recipe_preflight_refused };
    locked_report.outcome.plan.markFirstSeen(&loaded.resolved.value);
    try sayPreflight(world, locked_report, false);
    if (!try askApproval(world, yes, "\nApprove and update this recipe? [y/N] ")) {
        return .{ .recipe = .recipe_not_approved };
    }
    var diag: toml.Diagnostic = .{};
    const registered = registry.register(world.gpa, name, loaded.source, &next.value, &diag) catch |err| return try registryFailure(err);
    try world.out.print("\nUpdated {s}\nContent hash {s}\nExisting computers keep their previous versions; new computers use the updated lock.\n", .{
        name, &registered.content_hash,
    });
    return null;
}

/// The versions that change from `old` to `next`, packages whose nixpkgs commit moved without a
/// version change, and (when the whole recipe is updated) packages that stayed on an earlier commit
/// than others.
fn writeUpdateDiff(w: *Writer, recipe: *const toml.Recipe, scope: resolve.Scope, old: *const nix.Resolved, next: *const nix.Resolved) Writer.Error!void {
    try w.writeAll("Changes:\n");
    var any = false;
    for (recipe.packages()) |*rp| {
        const op = old.findPackage(rp.name);
        const np = next.findPackage(rp.name) orelse continue;
        const old_ver = if (op) |p| p.version else "(new)";
        if (!std.mem.eql(u8, old_ver, np.version)) {
            try w.print("  {s}  {s} -> {s}\n", .{ rp.name, old_ver, np.version });
            any = true;
        } else {
            switch (np.kind) {
                .nixpkgs => |nk| {
                    const old_rev: ?[]const u8 = if (op) |p| switch (p.kind) {
                        .nixpkgs => |ok| if (ok.nixpkgs_index < old.nixpkgs.len) old.nixpkgs[ok.nixpkgs_index].rev[0..12] else null,
                        .direct => null,
                    } else null;
                    const new_rev: ?[]const u8 = if (nk.nixpkgs_index < next.nixpkgs.len) next.nixpkgs[nk.nixpkgs_index].rev[0..12] else null;
                    if (old_rev != null and new_rev != null and !std.mem.eql(u8, old_rev.?, new_rev.?)) {
                        try w.print("  {s}  {s} (nixpkgs {s} -> {s})\n", .{ rp.name, np.version, old_rev.?, new_rev.? });
                        any = true;
                    } else switch (scope) {
                        .all => if (nk.nixpkgs_index > 0 and nk.nixpkgs_index < next.nixpkgs.len) {
                            const cmt = next.nixpkgs[nk.nixpkgs_index];
                            try w.print("  {s}  {s} (kept on earlier nixpkgs {s})\n", .{ rp.name, np.version, cmt.rev[0..12] });
                            any = true;
                        },
                        .one => {},
                    }
                },
                .direct => {},
            }
        }
    }
    if (!any) try w.writeAll("  No version changes (lock metadata updated).\n");
}

fn makeDataDir(data: []const u8) bool {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}", .{data}) catch return false;
    sys.mkdirPrivate(path) catch return false;
    return true;
}

fn show(world: *const World, registry: *const Registry, name: []const u8) Error!?Failure {
    var loaded = registry.load(world.gpa, name) catch |err| return try loadFailure(world, registry, name, err);
    defer loaded.deinit(world.gpa);
    try world.out.writeAll("recipe.toml\n");
    try toml.writeCanonical(loaded.recipe, world.out);
    try world.out.writeAll("\nlock.json\n");
    try world.out.writeAll(loaded.lock_text);
    if (!std.mem.endsWith(u8, loaded.lock_text, "\n")) try world.out.writeByte('\n');
    return null;
}

fn list(world: *const World, registry: *const Registry) Error!?Failure {
    const names = registry.list(world.gpa) catch |err| return try registryFailure(err);
    defer sys.freeNames(world.gpa, names);
    if (names.len == 0) {
        try world.out.writeAll("No recipes are registered.\n");
        return null;
    }
    try world.out.print("NAME  SYSTEM  PACKAGES  COMMIT  CONTENT HASH  BUILT ({s})\n", .{native_arch.name()});
    // One that cannot be read is named, and the others are listed all the same: the command then
    // ends with what was wrong with the first.
    var failed: ?Failure = null;
    for (names) |name| {
        listOne(world, registry, name) catch |err| switch (err) {
            error.WriteFailed => |e| return e,
            // Taken out since the names were read.
            error.NotFound => {},
            error.Older => |e| {
                try sayOlder(world, registry, name, ", and is not listed.");
                failed = failed orelse try registryFailure(e);
            },
            error.OutOfMemory, error.BadName, error.Corrupt, error.IoFailed => |e| {
                const why = try registryFailure(e);
                try world.err.writeAll("Recipe ");
                try io.printable.writeEscaped(world.err, name);
                try world.err.writeAll(" cannot be read, and is not listed.");
                switch (e) {
                    // What is kept of it is damaged.
                    error.Corrupt => {
                        try world.err.writeAll(" ravine recipe remove ");
                        try io.printable.writeEscaped(world.err, name);
                        try world.err.writeAll(" takes it out.");
                    },
                    error.OutOfMemory, error.BadName, error.IoFailed => {},
                }
                try world.err.writeByte('\n');
                failed = failed orelse why;
            },
        };
    }
    return failed;
}

/// Writes the row of the recipe `name`, whole or not at all.
fn listOne(world: *const World, registry: *const Registry, name: []const u8) (store.LoadError || store.PublishedError || Writer.Error)!void {
    var loaded = try registry.load(world.gpa, name);
    defer loaded.deinit(world.gpa);
    const key: store.CacheKey = .{ .arch = native_arch, .content_hash = loaded.content_hash };
    const built = try cacheMeta(world.gpa, registry.data_dir, &key, preflight.diskAsked(loaded.recipe)) != null;
    try world.out.print("{s}  {s}  {d}  {s}  {s}  {s}\n", .{
        name,
        loaded.recipe.system.name(),
        loaded.recipe.packages().len,
        loaded.pin.nixpkgs_rev[0..12],
        loaded.content_hash[0..12],
        if (built) "yes" else "no",
    });
}

fn cacheMeta(gpa: std.mem.Allocator, data: []const u8, key: *const store.CacheKey, disk_min: u64) store.PublishedError!?store.Meta {
    var dir_buf: sys.PathBuf = undefined;
    const dir = store.cachePath(&dir_buf, data, key, "") catch return error.IoFailed;
    const meta = store.readMeta(&sys.real, gpa, dir) catch |err| switch (err) {
        error.NotFound, error.Corrupt => return null,
        error.IoFailed, error.OutOfMemory => |e| return e,
    };
    return if (try store.published(&sys.real, gpa, data, key, meta.baseId(), disk_min)) meta else null;
}

fn planFile(world: *const World, path: []const u8, arch: Arch, json: bool) Error!?Failure {
    const source = readSource(world.gpa, path) catch |err| return try sourceFailure(err);
    defer world.gpa.free(source);
    return showPlan(world, source, null, arch, json);
}

fn planNamed(world: *const World, registry: *const Registry, name: []const u8, arch: Arch, json: bool) Error!?Failure {
    const gpa = world.gpa;
    var loaded = registry.load(gpa, name) catch |err| return try loadFailure(world, registry, name, err);
    defer loaded.deinit(gpa);
    return showPlan(world, loaded.source, &loaded.resolved.value, arch, json);
}

fn showPlan(world: *const World, source: []const u8, resolved: ?*const nix.Resolved, arch: Arch, json: bool) Error!?Failure {
    const report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(report);
    const planned = readPreflight(report, source, resolved, arch);
    try sayPreflight(world, report, json);
    return if (planned == null) .{ .recipe = .recipe_preflight_refused } else null;
}

fn remove(world: *const World, registry: *const Registry, name: []const u8) Error!?Failure {
    registry.remove(world.gpa, name) catch |err| return try registryFailure(err);
    try world.out.print("Removed recipe {s}.\n", .{name});
    return null;
}

fn build(world: *const World, registry: *const Registry, name: []const u8, host: ?[]const u8, paths: parse.RecipePaths) Error!?Failure {
    var loaded = registry.load(world.gpa, name) catch |err| return try loadFailure(world, registry, name, err);
    defer loaded.deinit(world.gpa);
    if (host) |h| return buildOnHost(world, world.out, registry.data_dir, h, name, &loaded, paths);
    const report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(report);
    // The disk it builds is for computers of this machine.
    const planned = readPreflightFor(machineBounds(), report, loaded.source, &loaded.resolved.value, native_arch) orelse {
        try sayPreflight(world, report, false);
        return .{ .recipe = .recipe_preflight_refused };
    };
    return buildHere(world, registry.data_dir, planned, &loaded.resolved.value, loaded.content_hash, paths, .why);
}

// This frame is private to the SSH command. Length bounds apply before allocation and again
// to the decoded fields. Paths are data too, so no path can become a word of the remote shell.
const Transfer = struct {
    source: []const u8,
    lock: []const u8,
    paths: parse.RecipePaths = .{},

    const max = 6 * (toml.limits.source_max + nix.lock_max + 5 * sys.path_max) + 1024;

    fn valid(t: Transfer) bool {
        if (t.source.len > toml.limits.source_max or t.lock.len > nix.lock_max) return false;
        inline for (comptime std.meta.fieldNames(parse.RecipePaths)) |field| {
            if (@field(t.paths, field)) |path| {
                if (path.len == 0 or path.len >= sys.path_max or std.mem.indexOfScalar(u8, path, 0) != null) return false;
            }
        }
        return true;
    }

    fn send(t: Transfer, gpa: std.mem.Allocator, fd: sys.Fd) (error{OutOfMemory} || socket.SendError)!void {
        var encoded: Writer.Allocating = .init(gpa);
        defer encoded.deinit();
        std.json.Stringify.value(t, .{}, &encoded.writer) catch return error.OutOfMemory;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(encoded.written().len), .big);
        try socket.sendAll(fd, &len);
        try socket.sendAll(fd, encoded.written());
    }

    fn read(gpa: std.mem.Allocator, fd: sys.Fd) error{ OutOfMemory, InvalidTransfer }!std.json.Parsed(Transfer) {
        var len: [4]u8 = undefined;
        if ((sys.readFull(fd, &len) catch return error.InvalidTransfer) != len.len) return error.InvalidTransfer;
        const size = std.mem.readInt(u32, &len, .big);
        if (size == 0 or size > max) return error.InvalidTransfer;
        const bytes = try gpa.alloc(u8, size);
        defer gpa.free(bytes);
        if ((sys.readFull(fd, bytes) catch return error.InvalidTransfer) != bytes.len) return error.InvalidTransfer;
        var extra: [1]u8 = undefined;
        if ((sys.readSome(fd, &extra) catch return error.InvalidTransfer) != 0) return error.InvalidTransfer;
        const parsed = std.json.parseFromSlice(Transfer, gpa, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Overflow,
            error.InvalidCharacter,
            error.UnexpectedToken,
            error.InvalidNumber,
            error.InvalidEnumTag,
            error.DuplicateField,
            error.UnknownField,
            error.MissingField,
            error.LengthMismatch,
            error.SyntaxError,
            error.UnexpectedEndOfInput,
            error.BufferUnderrun,
            error.ValueTooLong,
            => return error.InvalidTransfer,
        };
        errdefer parsed.deinit();
        if (!parsed.value.valid()) return error.InvalidTransfer;
        return parsed;
    }
};

/// Runs `words` on `ssh_target`, optionally sending `send_transfer` to stdin first, printing
/// its output, lines of `form`, on `out` as it comes, and mapping exit codes to `Failure`.
fn runRemoteSsh(
    world: *const World,
    out: *Writer,
    form: text.Lines,
    ssh_target: []const u8,
    words: []const []const u8,
    send_transfer: ?*const Transfer,
    read_fail: RecipeFailure,
    refused_fail: RecipeFailure,
    remote_fail: RecipeFailure,
) Error!?Failure {
    const opts = calls.optionsFor(world, true);
    const child = remote.spawn(opts.ssh_path, ssh_target, words, opts.ssh_connect_timeout_s) catch return .host_unreachable;
    var reaped = false;
    defer if (!reaped) {
        sys.close(child.fd);
        remote.reap(child.pid);
    };
    // All the time a connection to it may take.
    const connecting = calls.within(world.server_limits.ready(opts.ssh_connect_timeout_s));
    // A server that takes no more of what it is sent holds no send past this.
    socket.setTimeouts(child.fd, world.server_limits.stall_ms);
    const sent = if (send_transfer) |tr| (if (tr.send(world.gpa, child.fd)) |_| true else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SendFailed => false,
    }) else true;
    _ = c.shutdown(child.fd, c.SHUT.WR);
    // One that did not take it all has nothing to do: only what it says of it is waited for.
    const deadline = calls.within(if (sent) world.server_limits.build_ms else world.server_limits.ready(opts.ssh_connect_timeout_s));
    var pulse: remote.Pulse = .start(opts.ssh_path, ssh_target, opts.ssh_connect_timeout_s, world.server_limits.pulse);
    defer pulse.end();
    const said = switch (remote.first(child.fd, deadline, &pulse)) {
        .said => true,
        .nothing => false,
        .gone => return .server_stopped,
    };
    if (said) switch (form) {
        .text => {},
        // A shell that greets every command puts a line of its own before the first JSON line.
        .json => _ = remote.passGreeting(child.fd, "{\"", @intCast(deadline.remainingMs() catch 0)),
    };
    const output_failed = !(calls.passOn(out, child.fd, form, deadline) catch |err| switch (err) {
        error.ReadFailed => return .{ .recipe = read_fail },
        error.TimedOut => return .server_stopped,
    });
    const ended = remote.waitUntil(child.pid, deadline) orelse return .server_stopped;
    reaped = true;
    sys.close(child.fd);
    if (output_failed) return .output_failed;
    switch (ended) {
        .exited => |code| {
            // ssh's own failure. Of a server that had been reached, it says that the way to it was cut:
            // the server knows nothing of that and goes on. Its word shows it was, or the time.
            if (code == 255) return if (said or connecting.expired()) .server_stopped else .host_unreachable;
            if (code == 3) return .host_unreachable;
            if (!sent) return .{ .recipe = read_fail };
            if (code == 0) return null;
            if (code == 1) return .{ .recipe = refused_fail };
        },
        .signalled, .gone => {},
    }
    return .{ .recipe = remote_fail };
}

/// What `ravine recipe holds-locks` prints: a `ravine` that knows the words asks about the commits
/// of a lock it is sent (`importAndBuild`), and an older one does not know them.
const holds_locks_line = "ravine-holds-locks 1";

/// Holds a lock to the branch before it is sent to the server `name`: here when this machine has
/// a base system to ask from, else by the server, when its `ravine` asks by itself. A lock whose
/// commits are known is sent at once.
fn holdBeforeSending(world: *const World, data: []const u8, name: []const u8, ssh_target: []const u8, ravine: []const u8, resolved: *const nix.Resolved) Error!?Failure {
    const known = nix.holdsCommits(resolved.nix_version) and checked.unknown(&sys.real, data, resolved).len == 0;
    if (known) return null;
    // The paths given with the command are the server's: here only this machine's own are used.
    var base_buf: sys.PathBuf = undefined;
    const base = (if (world.env.get("RAVINE_BASE_DISK")) |given|
        sys.pathZ(&base_buf, "{s}", .{given})
    else
        sys.pathZ(&base_buf, "{s}/base/disk.raw", .{data})) catch return .{ .recipe = .recipe_io_failed };
    const base_here = store.nonEmptyFile(&sys.real, base);
    if (base_here or !nix.holdsCommits(resolved.nix_version)) return holdToBranch(world, data, resolved, .elsewhere, .{}, askInComputer);
    return switch (try holdsLocks(world, ssh_target, ravine)) {
        .yes => null,
        .no => {
            try world.err.print("Update the server: ravine server update {s} --bundle <dir>\n", .{name});
            try world.err.flush();
            return .{ .recipe = .recipe_server_outdated };
        },
        .failed => |f| f,
    };
}

/// Whether the server's own `ravine` asks about the commits of a lock it is sent. What an older one
/// says of words it does not know is for no one, and is not printed.
fn holdsLocks(world: *const World, ssh_target: []const u8, ravine: []const u8) Error!union(enum) { yes, no, failed: Failure } {
    const opts = calls.optionsFor(world, true);
    const ran = (try remote.runBounded(world.gpa, opts.ssh_path, ssh_target, &.{ ravine, "recipe", "holds-locks" }, .{
        .connect_timeout_s = opts.ssh_connect_timeout_s,
        .total_timeout_ms = world.server_limits.ready(opts.ssh_connect_timeout_s),
        .stdout_max = remote.greeting_max + holds_locks_line.len,
        .stderr_max = 4096,
    })) orelse return .{ .failed = .host_unreachable };
    defer ran.deinit(world.gpa);
    if (ran.timed_out) return .{ .failed = .server_stopped };
    return switch (ran.ended) {
        // With 255 it is ssh that failed, and `runBounded` has printed what it said.
        .exited => |code| if (code == 255)
            .{ .failed = .host_unreachable }
        else if (code == 0 and std.mem.indexOf(u8, ran.stdout, holds_locks_line) != null)
            .yes
        else if (code == 0 and ran.cut)
            .{ .failed = .{ .recipe = .recipe_transfer_failed } }
        else
            .no,
        .signalled, .gone => .{ .failed = .host_unreachable },
    };
}

/// Sends the recipe and its lock to the registered host `name`, which checks them for its own
/// architecture and keeps the recipe's disk, building it when it is not kept. What the host
/// prints is written to `out`.
fn buildOnHost(world: *const World, out: *Writer, data: []const u8, name: []const u8, recipe_name: []const u8, loaded: *const store.Loaded, paths: parse.RecipePaths) Error!?Failure {
    const transfer: Transfer = .{ .source = loaded.source, .lock = loaded.lock_text, .paths = paths };
    if (!transfer.valid()) return .{ .recipe = .recipe_transfer_invalid };
    var hosts = switch (try calls.loadHosts(world.gpa, data)) {
        .ok => |registry| registry,
        .failed => |f| return f,
    };
    defer hosts.deinit();
    const host = hosts.find(name) orelse return .unknown_host;
    if (try holdBeforeSending(world, data, name, host.ssh_target, host.remote_ravine_path orelse "ravine", &loaded.resolved.value)) |failed| return failed;
    const command = [_][]const u8{ host.remote_ravine_path orelse "ravine", "recipe", "import-and-build", recipe_name, "--data", host.remote_data_dir orelse "" };
    const words = if (host.remote_data_dir != null) command[0..] else command[0..4];
    return runRemoteSsh(world, out, .text, host.ssh_target, words, &transfer, .recipe_transfer_failed, .recipe_remote_refused, .recipe_remote_failed);
}

/// The words of `ravine computers setup <computer> <mode> --recipe=<recipe>` as a host runs
/// them: each flag with its value in one word, so the whole is never more than a session takes.
fn hostSetupWords(out: *[remote.words_max][]const u8, words_text: *[sys.path_max + store.name_max + 32]u8, computer: []const u8, mode: []const u8, recipe_name: []const u8, remote_data: ?[]const u8, remote_ravine: ?[]const u8, json: bool) error{NameTooLong}![]const []const u8 {
    var used: usize = 0;
    var n: usize = 0;
    for ([_][]const u8{ remote_ravine orelse "ravine", "computers", "setup", computer, mode }) |word| {
        out[n] = word;
        n += 1;
    }
    const recipe_flag = std.fmt.bufPrint(words_text[used..], "--recipe={s}", .{recipe_name}) catch return error.NameTooLong;
    used += recipe_flag.len;
    out[n] = recipe_flag;
    n += 1;
    if (remote_data) |dir| {
        const data_flag = std.fmt.bufPrint(words_text[used..], "--data={s}", .{dir}) catch return error.NameTooLong;
        out[n] = data_flag;
        n += 1;
    }
    if (json) {
        out[n] = "--json";
        n += 1;
    }
    return out[0..n];
}

/// `computers setup --recipe` for the registered host `host_name`.
pub fn setupOnHost(world: *const World, data: []const u8, host_name: []const u8, computer: []const u8, mode: []const u8, recipe_name: []const u8, json: bool) Error!?Failure {
    const registry: Registry = .{ .s = &sys.real, .data_dir = data };
    var loaded = registry.load(world.gpa, recipe_name) catch |err| return try loadFailure(world, &registry, recipe_name, err);
    defer loaded.deinit(world.gpa);
    if (try buildOnHost(world, if (json) world.err else world.out, data, host_name, recipe_name, &loaded, .{})) |failed| return failed;
    try world.out.flush();
    try world.err.flush();

    var hosts = switch (try calls.loadHosts(world.gpa, data)) {
        .ok => |found| found,
        .failed => |f| return f,
    };
    defer hosts.deinit();
    const host = hosts.find(host_name) orelse return .unknown_host;
    var words_buf: [remote.words_max][]const u8 = undefined;
    var text_buf: [sys.path_max + store.name_max + 32]u8 = undefined;
    const words = hostSetupWords(&words_buf, &text_buf, computer, mode, recipe_name, host.remote_data_dir, host.remote_ravine_path, json) catch return .{ .recipe = .recipe_host_setup_failed };
    return runRemoteSsh(world, world.out, if (json) .json else .text, host.ssh_target, words, null, .recipe_host_setup_failed, .recipe_host_setup_refused, .recipe_host_setup_failed);
}

fn importAndBuild(world: *const World, registry: *const Registry, name: []const u8, ask: Ask) Error!?Failure {
    if (!store.validName(name)) return .{ .recipe = .invalid_recipe_name };
    const parsed = Transfer.read(world.gpa, world.stdin) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTransfer => return .{ .recipe = .recipe_transfer_invalid },
    };
    defer parsed.deinit();
    const transfer = parsed.value;

    const recipe = try world.gpa.create(toml.Recipe);
    defer world.gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    toml.parseInto(recipe, transfer.source, &diag) catch {
        const report = try world.gpa.create(preflight.Report);
        defer world.gpa.destroy(report);
        _ = readPreflight(report, transfer.source, null, native_arch);
        try sayPreflight(world, report, false);
        return .{ .recipe = .recipe_preflight_refused };
    };
    var verified = nix.verifyLock(world.gpa, recipe, transfer.lock) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge, error.BadLock, error.LockMismatch => .{ .recipe = .recipe_lock_invalid },
        error.Older => .{ .recipe = .recipe_lock_older },
    };
    defer verified.deinit();

    const report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(report);
    // The disk is built for computers of this machine: a recipe that names more than it has is
    // refused before anything is kept or built.
    const planned = readPreflightFor(machineBounds(), report, transfer.source, &verified.resolved.value, native_arch) orelse {
        try sayPreflight(world, report, false);
        return .{ .recipe = .recipe_preflight_refused };
    };
    if (try holdToBranch(world, registry.data_dir, &verified.resolved.value, .elsewhere, transfer.paths, ask)) |failed| return failed;
    if (!makeDataDir(registry.data_dir)) return .{ .recipe = .recipe_io_failed };
    const registered = registry.import(world.gpa, name, transfer.source, transfer.lock, &diag) catch |err| return try registryFailure(err);
    return buildHere(world, registry.data_dir, planned, &verified.resolved.value, registered.content_hash, transfer.paths, .where);
}

/// What a build that fails says on standard error, before its one sentence.
const Said = enum {
    /// Why it failed, and then where its log is.
    why,
    /// Where its log is: for the app, which has room for a few lines, and for errors in JSON.
    where,
};

/// Writes why a build failed: the end of its log, and the file its disk holds and should not,
/// which is in no log.
fn writeBuildReport(world: *const World, report: *const builder.Report) Error!void {
    try writeLogTail(world, report.logTail());
    switch (report.failure) {
        .disk_identity => {},
        .none, .script, .runner, .exited, .timed_out, .disk_unclean, .disk_unfinished => return,
    }
    try world.err.writeAll("The built disk holds ");
    try io.printable.writeEscaped(world.err, report.refused);
    try world.err.writeByte('\n');
}

fn buildFailure(err: builder.Error) error{OutOfMemory}!Failure {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BaseMissing => .{ .recipe = .recipe_base_missing },
        error.BuildFailed => .{ .recipe = .recipe_build_failed },
        error.BuildTimedOut => .{ .recipe = .recipe_build_timed_out },
        error.DiskRefused => .{ .recipe = .recipe_disk_refused },
        error.NotBuilt => .{ .recipe = .recipe_not_built },
        error.AlreadyThere => .{ .recipe = .recipe_disk_exists },
        error.Busy => .{ .recipe = .recipe_registry_busy },
        error.Cancelled => .{ .recipe = .recipe_cancelled },
        error.NoSpace => .{ .recipe = .recipe_no_space },
        error.IoFailed => .{ .recipe = .recipe_io_failed },
    };
}

/// Resolved local VM asset paths for a build or resolve computer.
const LocalVmPaths = struct {
    exe: []const u8,
    base: []const u8,
    base_id: []const u8,
    build_data: []const u8,
    helper_bin: []const u8,
    kernel_path: []const u8,
    libkrun_path: []const u8,
    gvproxy_path: []const u8,

    /// Why no build computer can start, or null: the socket its helper would listen on is in the build
    /// data directory, whose path is longer than the engine's, and has no room there. The helper would
    /// end, and only its log would say why.
    fn noRoom(vm: *const LocalVmPaths) ?Failure {
        var buf: [io.socket.path_len_max + 1]u8 = undefined;
        // Every id is as long as any other in the path.
        _ = io.socket.helperSocketPath(&buf, vm.build_data, 1) catch |err| switch (err) {
            error.PathTooLong, error.BadPath => return .socket_path_too_long,
        };
        return null;
    }
};

fn locateLocalVmPaths(arena: std.mem.Allocator, world: *const World, data: []const u8, paths: parse.RecipePaths) error{OutOfMemory}!union(enum) { ok: LocalVmPaths, failed: Failure } {
    var exe_buf: sys.PathBuf = undefined;
    const exe_raw = ssh.procargs.exePath(c.getpid(), &exe_buf) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    const exe = try arena.dupe(u8, exe_raw);
    const bin_dir = std.fs.path.dirname(exe) orelse return .{ .failed = .{ .recipe = .recipe_io_failed } };
    const base = paths.base_disk orelse world.env.get("RAVINE_BASE_DISK") orelse
        try std.fmt.allocPrint(arena, "{s}/base/disk.raw", .{data});
    var base_buf: sys.PathBuf = undefined;
    const base_path = sys.pathZ(&base_buf, "{s}", .{base}) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    const info = sys.stat(base_path) catch |err| switch (err) {
        error.NotFound => return .{ .failed = .{ .recipe = .recipe_base_missing } },
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return .{ .failed = .{ .recipe = .recipe_io_failed } },
    };
    // Not the number of its volume, which names one only until it is mounted again.
    const base_id = try std.fmt.allocPrint(arena, "{x}:{x}:{x}", .{ info.ino, info.size, info.mtime_ns });
    var data_buf: sys.PathBuf = undefined;
    const data_path = sys.pathZ(&data_buf, "{s}", .{data}) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    var real_buf: sys.PathBuf = undefined;
    const absolute = sys.realpath(data_path, &real_buf) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    const build_data = try std.fmt.allocPrint(arena, "{s}/rb", .{absolute});
    return .{ .ok = .{
        .exe = exe,
        .base = base,
        .base_id = base_id,
        .build_data = build_data,
        .helper_bin = paths.helper orelse world.env.get("RAVINE_HELPER_BIN") orelse try beside(arena, bin_dir, world.darwin, "ravine-helper"),
        .kernel_path = paths.kernel orelse world.env.get("RAVINE_KERNEL") orelse try runtimeAsset(arena, data, bin_dir, if (world.darwin) "../Resources/Image" else "vmlinux", if (world.darwin) "Image" else "vmlinux"),
        .libkrun_path = paths.libkrun orelse world.env.get("RAVINE_LIBKRUN") orelse try runtimeAsset(arena, data, bin_dir, if (world.darwin) "../Frameworks/libkrun.dylib" else "libkrun.so", if (world.darwin) "libkrun.dylib" else "libkrun.so"),
        .gvproxy_path = paths.gvproxy orelse world.env.get("RAVINE_GVPROXY") orelse try runtimeAsset(arena, data, bin_dir, if (world.darwin) "../MacOS/gvproxy" else "gvproxy", "gvproxy"),
    } };
}

/// Local VM build runner wiring shared by `resolveLocal` and `keep`.
const LocalVm = struct {
    delivery: helper_build.SshDeliver,
    helper: helper_build.HelperBuildRunner,

    fn init(self: *LocalVm, world: *const World, vm: *const LocalVmPaths) void {
        self.delivery = .{
            .build_data_dir = vm.build_data,
            .base_dir = std.fs.path.dirname(vm.base) orelse ".",
            .ravine_bin = vm.exe,
            .ssh_path = calls.optionsFor(world, false).ssh_path,
            .stopping = world.stop,
        };
        self.helper = .{
            .cfg = .{
                .build_data_dir = vm.build_data,
                .helper_bin = vm.helper_bin,
                .kernel_path = vm.kernel_path,
                .libkrun_path = vm.libkrun_path,
                .gvproxy_path = vm.gvproxy_path,
                .deliver = self.delivery.deliver(),
            },
        };
    }

    fn config(self: *LocalVm, data: []const u8, world: *const World, vm: *const LocalVmPaths) builder.Config {
        return .{
            .data_dir = data,
            .base_disk_path = vm.base,
            .base_id = vm.base_id,
            .runner = self.helper.runner(),
            .stopping = world.stop,
        };
    }
};

fn resolveLocal(
    world: *const World,
    data: []const u8,
    recipe: *const toml.Recipe,
    previous: ?*const nix.Resolved,
    mode: resolve.Mode,
    scope: resolve.Scope,
    paths: parse.RecipePaths,
    report: *resolve.Report,
) Error!union(enum) { ok: nix.OwnedResolved, failed: Failure } {
    var arena_state: std.heap.ArenaAllocator = .init(world.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const vm = switch (try locateLocalVmPaths(arena, world, data, paths)) {
        .ok => |v| v,
        .failed => |f| return .{ .failed = f },
    };
    var local_vm: LocalVm = undefined;
    local_vm.init(world, &vm);
    var cfg = local_vm.config(data, world, &vm);
    // A recipe whose lock holds all it names is resolved with no computer.
    if (vm.noRoom() != null) cfg.runner.spawn_fn = refuseBuild;
    if (world.building_recipe) |building| building.store(true, .release);
    defer if (world.building_recipe) |building| building.store(false, .release);
    const resolved = resolve.resolveInVm(world.gpa, &cfg, recipe, previous, mode, scope, report) catch |err| {
        if (world.stop) |stopping| if (stopping.load(.acquire)) return .{ .failed = .{ .recipe = .recipe_cancelled } };
        if (vm.noRoom()) |failed| return .{ .failed = failed };
        return .{ .failed = try resolveFailure(world, err, report) };
    };
    return .{ .ok = resolved };
}

/// A recipe's disk as this machine keeps it.
const Kept = struct {
    entry: builder.Entry,
    base_id_buf: [store.base_id_max]u8 = undefined,
    base_id_len: u8 = 0,

    fn baseId(k: *const Kept) []const u8 {
        return k.base_id_buf[0..k.base_id_len];
    }
};

fn buildHere(world: *const World, data: []const u8, planned: *const preflight.Plan, resolved: *const nix.Resolved, content_hash: [nix.hash_hex_len]u8, paths: parse.RecipePaths, said: Said) Error!?Failure {
    var kept: Kept = undefined;
    if (try keep(world, data, planned, resolved, content_hash, paths, said, &kept)) |failed| return failed;
    var disk_buf: sys.PathBuf = undefined;
    const disk = store.cachePath(&disk_buf, data, &kept.entry.key, store.disk_file) catch return .{ .recipe = .recipe_io_failed };
    try world.out.print("{s} recipe disk ", .{if (kept.entry.built) "Built" else "Found cached"});
    try io.printable.writeEscaped(world.out, disk);
    try world.out.print("\nContent hash {s}\n", .{&kept.entry.key.content_hash});
    return null;
}

/// Makes sure this machine keeps the disk of `planned` at `resolved`, building it in a computer
/// of its own when it does not. A build that fails says what `said` asks for.
fn keep(world: *const World, data: []const u8, planned: *const preflight.Plan, resolved: *const nix.Resolved, content_hash: [nix.hash_hex_len]u8, paths: parse.RecipePaths, said: Said, kept: *Kept) Error!?Failure {
    var arena_state: std.heap.ArenaAllocator = .init(world.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const vm = switch (try locateLocalVmPaths(arena, world, data, paths)) {
        .ok => |v| v,
        .failed => |f| return f,
    };
    var local_vm: LocalVm = undefined;
    local_vm.init(world, &vm);
    const cfg = local_vm.config(data, world, &vm);
    // A disk that is kept was built already, and takes no network. A lock an earlier Ravine
    // registered may be from anywhere: its commits are asked about before it is built.
    const key: store.CacheKey = .{ .arch = planned.arch, .content_hash = content_hash };
    const kept_already = store.published(&sys.real, world.gpa, data, &key, vm.base_id, preflight.diskAsked(planned.recipe)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IoFailed => return .{ .recipe = .recipe_io_failed },
    };
    if (!kept_already) {
        if (vm.noRoom()) |failed| return failed;
        if (try holdToBranch(world, data, resolved, .elsewhere, paths, askInComputer)) |failed| return failed;
    }
    var report: builder.Report = .{};
    if (world.building_recipe) |building| building.store(true, .release);
    defer if (world.building_recipe) |building| building.store(false, .release);
    const entry = builder.ensureBuilt(world.gpa, &cfg, planned, resolved, &report) catch |err| {
        if (world.stop) |stopping| if (stopping.load(.acquire)) return .{ .recipe = .recipe_cancelled };
        switch (said) {
            .why => try writeBuildReport(world, &report),
            .where => {},
        }
        var log_buf: sys.PathBuf = undefined;
        if (store.cachePath(&log_buf, data, &key, builder.log_file)) |log| {
            if (store.nonEmptyFile(&sys.real, log)) {
                try world.err.writeAll("Recipe build log ");
                try io.printable.writeEscaped(world.err, log);
                try world.err.writeByte('\n');
            }
        } else |path_err| switch (path_err) {
            error.NameTooLong => {},
        }
        try world.err.flush();
        return try buildFailure(err);
    };
    if (vm.base_id.len > kept.base_id_buf.len) return .{ .recipe = .recipe_io_failed };
    kept.* = .{ .entry = entry, .base_id_len = @intCast(vm.base_id.len) };
    @memcpy(kept.base_id_buf[0..vm.base_id.len], vm.base_id);
    return null;
}

/// Starts no build computer: for a builder that only copies kept disks, and for a data directory with no
/// room for one (`LocalVmPaths.noRoom`).
fn refuseBuild(_: *anyopaque, _: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
    return error.RunnerFailed;
}

/// A registered recipe ready for a computer of this machine: read with its lock, planned for
/// this machine's architecture, and its disk kept.
pub const Ready = struct {
    loaded: store.Loaded,
    report: *preflight.Report,
    kept: Kept,

    pub fn plan(r: *const Ready) *const preflight.Plan {
        return &r.report.outcome.plan;
    }

    pub fn built(r: *const Ready) bool {
        return r.kept.entry.built;
    }

    pub fn claim(r: *const Ready, world: *const World, data: []const u8, computer: []const u8) error{OutOfMemory}!union(enum) { laid: recipes.claim.Claim, failed: Failure } {
        var unused: u8 = 0;
        const cfg: builder.Config = .{
            .data_dir = data,
            .base_disk_path = "",
            .base_id = r.kept.baseId(),
            .runner = .{ .ctx = &unused, .spawn_fn = refuseBuild },
            .stopping = world.stop,
        };
        const laid = recipes.claim.Claim.make(world.gpa, &cfg, &r.kept.entry.key, computer, .of(r.plan().recipe), recipes.claim.Claim.turn_wait_ms) catch |err| switch (err) {
            error.Busy => return .{ .failed = .{ .recipe = .recipe_claim_busy } },
            error.OutOfMemory => return error.OutOfMemory,
            error.BaseMissing, error.BuildFailed, error.BuildTimedOut, error.DiskRefused, error.NotBuilt, error.AlreadyThere, error.Cancelled, error.NoSpace, error.IoFailed => |e| return .{ .failed = try buildFailure(e) },
        };
        return .{ .laid = laid };
    }

    pub fn deinit(r: *Ready, gpa: std.mem.Allocator) void {
        gpa.destroy(r.report);
        r.loaded.deinit(gpa);
        r.* = undefined;
    }
};

/// Makes the registered recipe `name` ready for a computer of this machine.
pub fn ready(world: *const World, data: []const u8, name: []const u8, json: bool) Error!union(enum) { ready: Ready, failed: Failure } {
    const registry: Registry = .{ .s = &sys.real, .data_dir = data };
    var loaded = registry.load(world.gpa, name) catch |err| return .{ .failed = try loadFailure(world, &registry, name, err) };
    errdefer loaded.deinit(world.gpa);
    const report = try world.gpa.create(preflight.Report);
    errdefer world.gpa.destroy(report);
    const planned = readPreflightFor(machineBounds(), report, loaded.source, &loaded.resolved.value, native_arch) orelse {
        try sayPreflight(world, report, json);
        world.gpa.destroy(report);
        loaded.deinit(world.gpa);
        return .{ .failed = .{ .recipe = .recipe_preflight_refused } };
    };
    var kept: Kept = undefined;
    if (try keep(world, data, planned, &loaded.resolved.value, loaded.content_hash, .{}, .where, &kept)) |failed| {
        world.gpa.destroy(report);
        loaded.deinit(world.gpa);
        return .{ .failed = failed };
    }
    return .{ .ready = .{ .loaded = loaded, .report = report, .kept = kept } };
}

fn beside(gpa: std.mem.Allocator, bin: []const u8, darwin: bool, name: []const u8) error{OutOfMemory}![]const u8 {
    if (darwin) {
        var buf: sys.PathBuf = undefined;
        if (sys.pathZ(&buf, "{s}/../MacOS/{s}", .{ bin, name })) |bundled| {
            if (sys.stat(bundled)) |_| return gpa.dupe(u8, bundled) else |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
            }
        } else |err| switch (err) {
            error.NameTooLong => {},
        }
    }
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ bin, name });
}

fn runtimeAsset(gpa: std.mem.Allocator, data: []const u8, bin: []const u8, bundled: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    var buf: sys.PathBuf = undefined;
    if (sys.pathZ(&buf, "{s}/{s}", .{ bin, bundled })) |path| {
        if (sys.stat(path)) |_| return gpa.dupe(u8, path) else |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
        }
    } else |err| switch (err) {
        error.NameTooLong => {},
    }
    if (sys.pathZ(&buf, "{s}/{s}", .{ bin, name })) |sibling| {
        if (sys.stat(sibling)) |_| return gpa.dupe(u8, sibling) else |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
        }
    } else |err| switch (err) {
        error.NameTooLong => {},
    }
    if (std.fs.path.dirname(data)) |parent| {
        if (sys.pathZ(&buf, "{s}/ravine-vm/{s}", .{ parent, name })) |staged| {
            if (sys.stat(staged)) |_| return gpa.dupe(u8, staged) else |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
            }
        } else |err| switch (err) {
            error.NameTooLong => {},
        }
    }
    return std.fmt.allocPrint(gpa, "{s}/base/{s}", .{ data, name });
}

const PinnedStampDir = union(enum) {
    ok: sys.Fd,
    failed: Failure,
};

/// Walks every component of a canonical absolute directory path from `/` with
/// `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, checking `fstat(fd) != data_info` on every opened
/// descriptor (including `/`). Returns the pinned descriptor on success.
fn walkCanonicalDir(canonical: []const u8, data_info: sys.Info) PinnedStampDir {
    if (canonical.len == 0 or canonical[0] != '/') return .{ .failed = .{ .recipe = .recipe_io_failed } };
    var cur_fd = sys.openDir("/") catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    var keep_fd = false;
    defer if (!keep_fd) sys.close(cur_fd);
    const root_info = sys.fstat(cur_fd) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    if (root_info.sameFile(data_info)) return .{ .failed = .{ .recipe = .recipe_io_failed } };
    if (canonical.len > 1) {
        var parts = std.mem.splitScalar(u8, canonical[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
                return .{ .failed = .{ .recipe = .recipe_io_failed } };
            }
            var part_buf: sys.PathBuf = undefined;
            const part_z = sys.pathZ(&part_buf, "{s}", .{part}) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
            const next_fd = sys.openDirAt(cur_fd, part_z) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
            sys.close(cur_fd);
            cur_fd = next_fd;
            const info = sys.fstat(cur_fd) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
            if (info.sameFile(data_info)) return .{ .failed = .{ .recipe = .recipe_io_failed } };
        }
    }
    keep_fd = true;
    return .{ .ok = cur_fd };
}

/// Validates `dir` (relative to `cwd orelse "."`) and returns a pinned
/// `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` descriptor for it. Canonicalizes the parent directory
/// (or whole path when basename is `.` or `..`) so OS root symlinks like macOS `/tmp` ->
/// `/private/tmp` and `/var` -> `/private/var`, `..`, and `//` work cleanly, while walking every
/// component of the canonical path with `O_DIRECTORY | O_NOFOLLOW`, rejecting `<ravine-data>` or
/// any path inside `<ravine-data>` by `(dev, ino)` on every opened descriptor, and opening or
/// creating the leaf component without following symlinks.
fn pinStampDir(cwd: ?[]const u8, data_dir: []const u8, dir: []const u8) PinnedStampDir {
    if (dir.len == 0 or std.mem.indexOfScalar(u8, dir, 0) != null) return .{ .failed = .{ .recipe = .recipe_io_failed } };
    var data_z_buf: sys.PathBuf = undefined;
    const data_z = sys.pathZ(&data_z_buf, "{s}", .{data_dir}) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    var data_real_buf: [sys.path_max]u8 = undefined;
    const data_real = sys.realpath(data_z, &data_real_buf) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    var data_real_z_buf: sys.PathBuf = undefined;
    const data_real_z = sys.pathZ(&data_real_z_buf, "{s}", .{data_real}) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    const data_info = sys.stat(data_real_z) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };

    var joined_buf: sys.PathBuf = undefined;
    const joined = (if (dir[0] == '/')
        sys.pathZ(&joined_buf, "{s}", .{dir})
    else
        sys.pathZ(&joined_buf, "{s}/{s}", .{ cwd orelse ".", dir })) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    var path: []const u8 = joined;
    while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    if (std.mem.eql(u8, path, "/")) return .{ .failed = .{ .recipe = .recipe_io_failed } };

    const base = std.fs.path.basename(path);
    var real_buf: [sys.path_max]u8 = undefined;
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
        var whole_buf: sys.PathBuf = undefined;
        const whole = sys.pathZ(&whole_buf, "{s}", .{path}) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
        const real = sys.realpath(whole, &real_buf) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
        if (real.len < 2 or real[0] != '/') return .{ .failed = .{ .recipe = .recipe_io_failed } };
        return walkCanonicalDir(real, data_info);
    }

    var parent_buf: sys.PathBuf = undefined;
    const parent = sys.pathZ(&parent_buf, "{s}", .{std.fs.path.dirname(path) orelse "/"}) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    const real_parent = sys.realpath(parent, &real_buf) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    const parent_fd = switch (walkCanonicalDir(real_parent, data_info)) {
        .ok => |fd| fd,
        .failed => |f| return .{ .failed = f },
    };
    defer sys.close(parent_fd);

    var leaf_buf: sys.PathBuf = undefined;
    const leaf_z = sys.pathZ(&leaf_buf, "{s}", .{base}) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
    const dest_fd = sys.openDirAt(parent_fd, leaf_z) catch |err| switch (err) {
        error.NotFound => blk: {
            sys.mkdirExclusiveAt(parent_fd, leaf_z) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
            const made = sys.openDirAt(parent_fd, leaf_z) catch return .{ .failed = .{ .recipe = .recipe_io_failed } };
            sys.flushDirFd(parent_fd) catch {
                sys.close(made);
                return .{ .failed = .{ .recipe = .recipe_io_failed } };
            };
            break :blk made;
        },
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return .{ .failed = .{ .recipe = .recipe_io_failed } },
    };
    const dest_info = sys.fstat(dest_fd) catch {
        sys.close(dest_fd);
        return .{ .failed = .{ .recipe = .recipe_io_failed } };
    };
    if (dest_info.sameFile(data_info)) {
        sys.close(dest_fd);
        return .{ .failed = .{ .recipe = .recipe_io_failed } };
    }
    return .{ .ok = dest_fd };
}

fn stamp(world: *const World, registry: *const Registry, name: []const u8, dir: []const u8, disk_mib: ?u64) Error!?Failure {
    var loaded = registry.load(world.gpa, name) catch |err| return try loadFailure(world, registry, name, err);
    defer loaded.deinit(world.gpa);
    var key: store.CacheKey = .{ .arch = native_arch, .content_hash = loaded.content_hash };
    const meta = (cacheMeta(world.gpa, registry.data_dir, &key, preflight.diskAsked(loaded.recipe)) catch |err| return try registryFailure(err)) orelse
        return .{ .recipe = .recipe_not_built };
    var asked: builder.Asked = .of(loaded.recipe);
    if (disk_mib) |mib| asked.disk_mib = mib;
    if (asked.disk_mib > preflight.disk_mib_max) {
        const report = try world.gpa.create(preflight.Report);
        defer world.gpa.destroy(report);
        _ = readPreflight(report, loaded.source, &loaded.resolved.value, native_arch);
        try sayPreflight(world, report, false);
        return .{ .recipe = .recipe_preflight_refused };
    }
    const dest_fd = switch (pinStampDir(world.cwd, registry.data_dir, dir)) {
        .ok => |fd| fd,
        .failed => |f| return f,
    };
    defer sys.close(dest_fd);
    sys.lockExclusive(dest_fd) catch |err| switch (err) {
        error.AlreadyLocked => return .{ .recipe = .recipe_registry_busy },
        error.LockFailed => return .{ .recipe = .recipe_io_failed },
    };
    const cfg: builder.Config = .{
        .data_dir = registry.data_dir,
        .base_id = meta.baseId(),
        .base_disk_path = "",
        .runner = .{ .ctx = &key, .spawn_fn = struct {
            fn refuse(_: *anyopaque, _: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
                return error.RunnerFailed;
            }
        }.refuse },
        .stopping = world.stop,
    };
    const stamped = builder.stampAt(world.gpa, &cfg, &key, dest_fd, asked) catch |err| return try buildFailure(err);
    try world.out.writeAll("Stamped ");
    try io.printable.writeEscaped(world.out, dir);
    try world.out.print("/disk.raw ({d} bytes) with a fresh fork.token.\n", .{stamped.disk_bytes});
    return null;
}

test "recipe transfer rejects incomplete and oversized frames" {
    const gpa = std.testing.allocator;
    var ends: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    defer sys.close(ends[1]);
    defer sys.close(ends[0]);
    try sys.writeAll(ends[0], "\x00\x00\x00\x08{}");
    try std.testing.expectEqual(@as(c_int, 0), c.shutdown(ends[0], c.SHUT.WR));
    try std.testing.expectError(error.InvalidTransfer, Transfer.read(gpa, ends[1]));

    var oversized: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &oversized));
    defer sys.close(oversized[0]);
    defer sys.close(oversized[1]);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, Transfer.max + 1, .big);
    try sys.writeAll(oversized[0], &len);
    try std.testing.expectError(error.InvalidTransfer, Transfer.read(gpa, oversized[1]));
}

test "the programs ravine starts are found in the app bundle's MacOS folder when ravine is in its Helpers, and beside it elsewhere" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var root_buf: sys.PathBuf = undefined;
    const root = try sys.pathZ(&root_buf, "/tmp/ravine-bundle-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(root);
    var helpers_buf: sys.PathBuf = undefined;
    const helpers = try sys.pathZ(&helpers_buf, "{s}/Helpers", .{root});
    var macos_buf: sys.PathBuf = undefined;
    const macos = try sys.pathZ(&macos_buf, "{s}/MacOS", .{root});
    try sys.mkdirPrivate(helpers);
    try sys.mkdirPrivate(macos);
    try sys.writeFileAtomic(macos, "ravine-helper", "x");
    var file_buf: sys.PathBuf = undefined;
    defer {
        sys.unlink(sys.pathZ(&file_buf, "{s}/ravine-helper", .{macos}) catch unreachable) catch {};
        sys.rmdir(macos) catch {};
        sys.rmdir(helpers) catch {};
        sys.rmdir(root) catch {};
    }
    const bundled = try beside(gpa, helpers, true, "ravine-helper");
    defer gpa.free(bundled);
    var want_buf: sys.PathBuf = undefined;
    try std.testing.expectEqualStrings(try sys.pathZ(&want_buf, "{s}/../MacOS/ravine-helper", .{helpers}), bundled);
    const missing = try beside(gpa, helpers, true, "gvproxy");
    defer gpa.free(missing);
    try std.testing.expectEqualStrings(try sys.pathZ(&want_buf, "{s}/gvproxy", .{helpers}), missing);
    const linux = try beside(gpa, helpers, false, "ravine-helper");
    defer gpa.free(linux);
    try std.testing.expectEqualStrings(try sys.pathZ(&want_buf, "{s}/ravine-helper", .{helpers}), linux);
}

test "runtimeAsset finds staged Linux VM assets in sibling ravine-vm directory" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var root_buf: sys.PathBuf = undefined;
    const root = try sys.pathZ(&root_buf, "/tmp/ravine-vm-asset-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(root);
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/ravine", .{root});
    var vm_buf: sys.PathBuf = undefined;
    const vm_dir = try sys.pathZ(&vm_buf, "{s}/ravine-vm", .{root});
    var bin_buf: sys.PathBuf = undefined;
    const bin_dir = try sys.pathZ(&bin_buf, "{s}/bin", .{root});
    try sys.mkdirPrivate(data);
    try sys.mkdirPrivate(vm_dir);
    try sys.mkdirPrivate(bin_dir);
    try sys.writeFileAtomic(vm_dir, "vmlinux", "elf");
    var file_buf: sys.PathBuf = undefined;
    defer {
        sys.unlink(sys.pathZ(&file_buf, "{s}/vmlinux", .{vm_dir}) catch unreachable) catch {};
        sys.rmdir(bin_dir) catch {};
        sys.rmdir(vm_dir) catch {};
        sys.rmdir(data) catch {};
        sys.rmdir(root) catch {};
    }
    const found = try runtimeAsset(gpa, data, bin_dir, "vmlinux", "vmlinux");
    defer gpa.free(found);
    var want_buf: sys.PathBuf = undefined;
    try std.testing.expectEqualStrings(try sys.pathZ(&want_buf, "{s}/vmlinux", .{vm_dir}), found);
}

test "hostSetupWords honors configured remote_ravine_path and defaults to ravine" {
    var words_buf: [remote.words_max][]const u8 = undefined;
    var text_buf: [sys.path_max + store.name_max + 32]u8 = undefined;
    const default_words = try hostSetupWords(&words_buf, &text_buf, "api", "limited", "dev", "/srv/ravine", null, true);
    try std.testing.expectEqualStrings("ravine", default_words[0]);
    try std.testing.expectEqualStrings("--recipe=dev", default_words[5]);
    try std.testing.expectEqualStrings("--data=/srv/ravine", default_words[6]);
    try std.testing.expectEqualStrings("--json", default_words[7]);

    const custom_words = try hostSetupWords(&words_buf, &text_buf, "api", "open", "dev", null, "/opt/bin/ravine", false);
    try std.testing.expectEqualStrings("/opt/bin/ravine", custom_words[0]);
    try std.testing.expectEqual(@as(usize, 6), custom_words.len);
}

fn reported(world_err: *Writer, report: *const resolve.Report) !Failure {
    var out: Writer.Discarding = .init(&.{});
    const world: World = .{ .gpa = std.testing.allocator, .out = &out.writer, .err = world_err, .env = io.default_data.Env.process };
    return resolveFailure(&world, error.ResolveFailed, report);
}

test "what a resolve computer wrote reaches the terminal as text, never as a command to it" {
    var err: Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var report: resolve.Report = .{};
    report.setDetail("asked 22, nixpkgs holds \x1b[2J");
    const tail = "building\n\x1b]0;owned\x07 caf\u{e9}\ttab\nlast";
    @memcpy(report.log_tail_buf[0..tail.len], tail);
    report.log_tail_len = tail.len;
    try std.testing.expectEqual(RecipeFailure.recipe_resolve_failed, (try reported(&err.writer, &report)).recipe);
    try std.testing.expectEqualStrings("Resolve: asked 22, nixpkgs holds \\x1b[2J\nbuilding\n\\x1b]0;owned\\x07 caf\u{e9}\ttab\nlast\n", err.written());
}

test "what a build computer wrote reaches the terminal as text, and so does the file its disk was refused for" {
    var err: Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    const world: World = .{ .gpa = std.testing.allocator, .out = &err.writer, .err = &err.writer, .env = io.default_data.Env.process };
    var report: builder.Report = .{ .failure = .exited };
    try writeBuildReport(&world, &report);
    try std.testing.expectEqualStrings("", err.written());
    const tail = "building\\r\nclosed by remote host\r\n\n\x1b]0;owned\x07 no room left\\r\n";
    @memcpy(report.log_tail_buf[0..tail.len], tail);
    report.log_tail_len = tail.len;
    try writeBuildReport(&world, &report);
    try std.testing.expectEqualStrings("building\nclosed by remote host\n\n\\x1b]0;owned\\x07 no room left\n", err.written());
    err.clearRetainingCapacity();
    report = .{ .failure = .disk_identity, .refused = nix.identity_files[0] };
    try writeBuildReport(&world, &report);
    try std.testing.expectEqualStrings("The built disk holds /var/lib/dbus/machine-id\n", err.written());
}

test "what a host prints of a recipe reaches the terminal as text, and its JSON stays the JSON it was" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var root_buf: sys.PathBuf = undefined;
    const root = try sys.pathZ(&root_buf, "/tmp/ravine-recipe-host-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(root);
    defer sys.removeTreeQuiet(gpa, root, 2);
    var ssh_buf: sys.PathBuf = undefined;
    const fake = try remote.writeFakeSsh(root, "ssh", "printf '{\"a\":\"\\342\\200\\256x\"}\\n'", &ssh_buf);
    for ([_]struct { bool, []const u8 }{ .{ false, "{\"a\":\"\\u{202e}x\"}\n" }, .{ true, "{\"a\":\"\\u202ex\"}\n" } }) |case| {
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Writer.Discarding = .init(&.{});
        var world: World = .{ .gpa = gpa, .out = &out.writer, .err = &err.writer, .env = io.default_data.Env.process };
        world.client.ssh_path = fake;
        const failed = try runRemoteSsh(&world, &out.writer, if (case[0]) .json else .text, "me@devbox", &.{ "ravine", "computers", "setup" }, null, .recipe_transfer_failed, .recipe_remote_refused, .recipe_remote_failed);
        try std.testing.expect(failed == null);
        try std.testing.expectEqualStrings(case[1], out.written());
    }
    // What the server's shell greets every command with is no JSON.
    const greets = try remote.writeFakeSsh(root, "ssh-greets", "printf 'Welcome to devbox\\n\\033]0;devbox\\007'\nprintf '{\"a\":1}\\n'", &ssh_buf);
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Writer.Discarding = .init(&.{});
    var world: World = .{ .gpa = gpa, .out = &out.writer, .err = &err.writer, .env = io.default_data.Env.process };
    world.client.ssh_path = greets;
    try std.testing.expect(try runRemoteSsh(&world, &out.writer, .json, "me@devbox", &.{ "ravine", "computers", "setup" }, null, .recipe_transfer_failed, .recipe_remote_refused, .recipe_remote_failed) == null);
    try std.testing.expectEqualStrings("{\"a\":1}\n", out.written());
}

test "a server that stops answering while a recipe is sent to it or built there is left once its time passed" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var root_buf: sys.PathBuf = undefined;
    const root = try sys.pathZ(&root_buf, "/tmp/ravine-recipe-silent-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(root);
    defer sys.removeTreeQuiet(gpa, root, 2);
    // More than a session's socket holds, so that a server that reads nothing holds the send.
    const lock = try gpa.alloc(u8, 400 * 1024);
    defer gpa.free(lock);
    @memset(lock, 'x');
    const transfer: Transfer = .{ .source = "s", .lock = lock };
    for ([_]struct { body: []const u8, sent: ?*const Transfer }{
        .{ .body = "exec sleep 6", .sent = &transfer },
        .{ .body = "cat >/dev/null\nexec sleep 6", .sent = &transfer },
        .{ .body = "i=0; while [ $i -lt 120 ]; do echo noise; sleep 0.05; i=$((i+1)); done", .sent = null },
        .{ .body = "exec </dev/null >/dev/null\nexec sleep 6", .sent = null },
    }, 0..) |case, i| {
        var name_buf: [16]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const fake = try remote.writeFakeSsh(root, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{i}), case.body, &ssh_buf);
        var out: Writer.Discarding = .init(&.{});
        var err: Writer.Discarding = .init(&.{});
        var world: World = .{ .gpa = gpa, .out = &out.writer, .err = &err.writer, .env = io.default_data.Env.process };
        world.client.ssh_path = fake;
        world.server_limits = .{ .ready_ms = 200, .stall_ms = 200, .finish_ms = 200, .build_ms = 200 };
        const deadline = try socket.Deadline.afterMs(4_000);
        const failed = try runRemoteSsh(&world, &out.writer, .text, "me@devbox", &.{ "ravine", "recipe", "import-and-build", "x" }, case.sent, .recipe_transfer_failed, .recipe_remote_refused, .recipe_remote_failed);
        try std.testing.expect(!deadline.expired());
        try std.testing.expect(failed.? == .server_stopped);
    }
}

test "a session cut while the server works is not told as a server never reached" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var root_buf: sys.PathBuf = undefined;
    const root = try sys.pathZ(&root_buf, "/tmp/ravine-recipe-cut-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(root);
    defer sys.removeTreeQuiet(gpa, root, 2);
    const transfer: Transfer = .{ .source = "s", .lock = "l" };
    // ssh ends with 255 for both. A recipe fits in what a session holds, so that it was sent says nothing.
    for ([_]struct { body: []const u8, ready_ms: u32, want: std.meta.Tag(Failure) }{
        .{ .body = "cat >/dev/null\necho 'Checking the lock'\nexit 255", .ready_ms = 60_000, .want = .server_stopped },
        // A build says nothing until it is done.
        .{ .body = "cat >/dev/null\nsleep 0.3\nexit 255", .ready_ms = 100, .want = .server_stopped },
        .{ .body = "exit 255", .ready_ms = 60_000, .want = .host_unreachable },
    }, 0..) |case, i| {
        var name_buf: [16]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const fake = try remote.writeFakeSsh(root, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{i}), case.body, &ssh_buf);
        var out: Writer.Discarding = .init(&.{});
        var err: Writer.Discarding = .init(&.{});
        var world: World = .{ .gpa = gpa, .out = &out.writer, .err = &err.writer, .env = io.default_data.Env.process };
        world.client.ssh_path = fake;
        world.server_limits.ready_ms = case.ready_ms;
        const failed = try runRemoteSsh(&world, &out.writer, .text, "me@devbox", &.{ "ravine", "recipe", "import-and-build", "x" }, &transfer, .recipe_transfer_failed, .recipe_remote_refused, .recipe_remote_failed);
        try std.testing.expectEqual(case.want, std.meta.activeTag(failed.?));
    }
}

test "a build on a server that died behind the user's shared connection is left long before a build's own limit" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var root_buf: sys.PathBuf = undefined;
    const root = try sys.pathZ(&root_buf, "/tmp/ravine-recipe-shared-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(root);
    defer sys.removeTreeQuiet(gpa, root, 2);
    // Neither the session nor the machine asked over the same connection ever says a word.
    var ssh_buf: sys.PathBuf = undefined;
    const fake = try remote.writeFakeSsh(root, "ssh", "exec sleep 20", &ssh_buf);
    try io.testdir.writeFile(root, "ssh.shared", "");
    var out: Writer.Discarding = .init(&.{});
    var err: Writer.Discarding = .init(&.{});
    var world: World = .{ .gpa = gpa, .out = &out.writer, .err = &err.writer, .env = io.default_data.Env.process };
    world.client.ssh_path = fake;
    world.server_limits.pulse = .{ .quiet_ms = 50, .answer_ms = 200 };
    const deadline = try socket.Deadline.afterMs(10_000);
    const failed = try runRemoteSsh(&world, &out.writer, .text, "me@devbox", &.{ "ravine", "recipe", "import-and-build", "x" }, null, .recipe_transfer_failed, .recipe_remote_refused, .recipe_remote_failed);
    try std.testing.expect(!deadline.expired());
    try std.testing.expect(failed.? == .server_stopped);
}

test "a server asked about its locks is heard whatever it says beside its answer, and holds no more than an answer's room" {
    const gpa = std.testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var root_buf: sys.PathBuf = undefined;
    const root = try sys.pathZ(&root_buf, "/tmp/ravine-recipe-locks-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(root);
    defer sys.removeTreeQuiet(gpa, root, 2);
    for ([_]struct { body: []const u8, ready_ms: u32, want: enum { yes, no, server_stopped, host_unreachable } }{
        .{ .body = "echo '" ++ holds_locks_line ++ "'", .ready_ms = 60_000, .want = .yes },
        // The longest greeting a server's shell may print before the answer.
        .{ .body = "head -c 65536 /dev/zero | tr '\\0' 'g'\necho '" ++ holds_locks_line ++ "'", .ready_ms = 60_000, .want = .yes },
        // More on its standard error than a pipe holds, before its answer.
        .{ .body = "head -c 300000 /dev/zero | tr '\\0' 'x' >&2\necho '" ++ holds_locks_line ++ "'", .ready_ms = 60_000, .want = .yes },
        .{ .body = "echo 'ravine: Wrong arguments.' >&2\nexit 2", .ready_ms = 60_000, .want = .no },
        .{ .body = "exec yes", .ready_ms = 500, .want = .server_stopped },
        .{ .body = "exit 255", .ready_ms = 60_000, .want = .host_unreachable },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var name_buf: [16]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const fake = try remote.writeFakeSsh(root, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{i}), case.body, &ssh_buf);
        var held: std.testing.FailingAllocator = .init(gpa, .{});
        var out: Writer.Discarding = .init(&.{});
        var err: Writer.Discarding = .init(&.{});
        var world: World = .{ .gpa = held.allocator(), .out = &out.writer, .err = &err.writer, .env = io.default_data.Env.process };
        world.client.ssh_path = fake;
        world.server_limits.ready_ms = case.ready_ms;
        switch (try holdsLocks(&world, "me@devbox", "ravine")) {
            .yes => try std.testing.expectEqual(case.want, .yes),
            .no => try std.testing.expectEqual(case.want, .no),
            .failed => |f| try std.testing.expectEqualStrings(@tagName(case.want), @tagName(f)),
        }
        try std.testing.expect(held.allocated_bytes < 512 * 1024);
    }
}

/// Stands in for GitHub: what it was asked, and what it says.
const FakeAsk = struct {
    var asked: usize = 0;
    var says: ?RecipeFailure = null;

    fn ask(_: *const World, _: []const u8, commits: []const nix.NixpkgsCommit, _: parse.RecipePaths) Error!?Failure {
        asked += commits.len;
        return if (says) |failure| .{ .recipe = failure } else null;
    }
};

/// A recipe, its lock at two commits, and a data directory of their own.
const LockFromElsewhere = struct {
    dir_buf: sys.PathBuf = undefined,
    dir: [:0]const u8 = undefined,
    source_buf: sys.PathBuf = undefined,
    source: [:0]const u8 = undefined,
    lock_buf: sys.PathBuf = undefined,
    lock: [:0]const u8 = undefined,
    lock_text: []u8 = undefined,
    out: Writer.Allocating = .init(std.testing.allocator),
    err: Writer.Allocating = .init(std.testing.allocator),

    const recipe_text = "system = \"ubuntu-26.04\"\n\n[packages]\njq = \"latest\"\nripgrep = \"latest\"\n";
    const rev_a = "0123456789abcdef0123456789abcdef01234567";
    const rev_b = "fedcba9876543210fedcba9876543210fedcba98";
    const nar = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
    const resolved: nix.Resolved = .{
        .nixpkgs = &.{ nix.NixpkgsCommit.init(rev_a, nar).?, nix.NixpkgsCommit.init(rev_b, nar).? },
        .packages = &.{
            .{ .name = "jq", .version = "1.7.1", .kind = .{ .nixpkgs = .{ .nixpkgs_index = 0, .arm64 = .{}, .x86_64 = .{} } } },
            .{ .name = "ripgrep", .version = "15.1.0", .kind = .{ .nixpkgs = .{ .nixpkgs_index = 1, .arm64 = .{}, .x86_64 = .{} } } },
        },
    };

    fn make(l: *LockFromElsewhere) !void {
        return l.makeWith(nix.default_nix_version);
    }

    /// `make`, the lock one that builds with Nix `version`.
    fn makeWith(l: *LockFromElsewhere, version: []const u8) !void {
        const gpa = std.testing.allocator;
        l.* = .{};
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        l.dir = try sys.pathZ(&l.dir_buf, "/tmp/ravine-lock-{x}", .{std.mem.readInt(u64, &rnd, .little)});
        try sys.mkdirExclusive(l.dir);
        var diag: toml.Diagnostic = .{};
        const recipe = try gpa.create(toml.Recipe);
        defer gpa.destroy(recipe);
        try toml.parseInto(recipe, recipe_text, &diag);
        var facts = resolved;
        facts.nix_version = version;
        const lock = try nix.lockAlloc(gpa, recipe, &facts);
        l.lock_text = lock.text;
        try sys.writeFileAtomic(l.dir, "demo.toml", recipe_text);
        try sys.writeFileAtomic(l.dir, "demo.json", l.lock_text);
        l.source = try sys.pathZ(&l.source_buf, "{s}/demo.toml", .{l.dir});
        l.lock = try sys.pathZ(&l.lock_buf, "{s}/demo.json", .{l.dir});
        FakeAsk.asked = 0;
        FakeAsk.says = null;
    }

    fn world(l: *LockFromElsewhere) World {
        return .{ .gpa = std.testing.allocator, .out = &l.out.writer, .err = &l.err.writer, .env = io.default_data.Env.process };
    }

    fn registry(l: *const LockFromElsewhere) Registry {
        return .{ .s = &sys.real, .data_dir = l.dir };
    }

    fn isRegistered(l: *const LockFromElsewhere) !bool {
        var loaded = l.registry().load(std.testing.allocator, "demo") catch |err| return switch (err) {
            error.NotFound => false,
            error.BadName, error.Corrupt, error.Older, error.IoFailed, error.OutOfMemory => |e| e,
        };
        loaded.deinit(std.testing.allocator);
        return true;
    }

    fn deinit(l: *LockFromElsewhere) void {
        std.testing.allocator.free(l.lock_text);
        l.out.deinit();
        l.err.deinit();
        sys.removeTreeQuiet(std.testing.allocator, l.dir, 5);
    }
};

test "a lock from a file is shown and registered only once each of its commits is on the branch, and asked about once" {
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    const world = l.world();
    const registry = l.registry();
    for ([_]RecipeFailure{ .recipe_branch_unverified, .recipe_branch_unasked }) |no| {
        FakeAsk.says = no;
        const refused = try add(&world, &registry, "demo", l.source, l.lock, true, .{}, FakeAsk.ask);
        try std.testing.expectEqual(no, refused.?.recipe);
        try std.testing.expect(!try l.isRegistered());
        try std.testing.expectEqualStrings("", l.out.written());
    }
    // Both were asked about each time: a refusal vouches for none.
    try std.testing.expectEqual(@as(usize, 4), FakeAsk.asked);
    FakeAsk.says = null;
    try std.testing.expect(try add(&world, &registry, "demo", l.source, l.lock, true, .{}, FakeAsk.ask) == null);
    try std.testing.expect(try l.isRegistered());
    try std.testing.expectEqual(@as(usize, 6), FakeAsk.asked);
    try std.testing.expect(try add(&world, &registry, "again", l.source, l.lock, true, .{}, FakeAsk.ask) == null);
    try std.testing.expectEqual(@as(usize, 6), FakeAsk.asked);
}

test "a lock sent to a host is registered there only once its commits are on the branch" {
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    const registry = l.registry();
    for ([_]?RecipeFailure{ .recipe_branch_unverified, null }) |says| {
        FakeAsk.says = says;
        var ends: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
        defer sys.close(ends[1]);
        {
            defer sys.close(ends[0]);
            const transfer: Transfer = .{ .source = LockFromElsewhere.recipe_text, .lock = l.lock_text };
            try transfer.send(std.testing.allocator, ends[0]);
        }
        var world = l.world();
        world.stdin = ends[1];
        // What a host without a base system says once the lock is taken.
        const failed = try importAndBuild(&world, &registry, "demo", FakeAsk.ask);
        try std.testing.expectEqual(says orelse .recipe_base_missing, failed.?.recipe);
        try std.testing.expectEqual(says == null, try l.isRegistered());
    }
}

test "a resolve vouches for the commits it found, and what it kept of an earlier lock is asked about" {
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    const world = l.world();
    const earlier: nix.Resolved = .{ .nixpkgs = LockFromElsewhere.resolved.nixpkgs[1..] };
    try std.testing.expect(try holdToBranch(&world, l.dir, &LockFromElsewhere.resolved, .{ .resolved_from = &earlier }, .{}, FakeAsk.ask) == null);
    try std.testing.expectEqual(@as(usize, 1), FakeAsk.asked);
    try std.testing.expect(try holdToBranch(&world, l.dir, &LockFromElsewhere.resolved, .elsewhere, .{}, FakeAsk.ask) == null);
    try std.testing.expectEqual(@as(usize, 1), FakeAsk.asked);
}

/// What a resolve computer writes that found jq 1.7.1 and a `ripgrep` on the newest commit, `rev`.
fn foundOn(comptime rev: []const u8, comptime ripgrep: []const u8) []const u8 {
    const package =
        \\{{"name":"{s}","status":"ok","version":"{s}","arm64":{{"prebuilt":true}},"x86_64":{{"prebuilt":true}}}}
    ;
    return comptime std.fmt.comptimePrint("{{\"nixpkgs_head\":{{\"rev\":\"{s}\",\"nar_hash\":\"{s}\"}},\"packages\":[" ++ package ++ "," ++ package ++ "]}}", .{ rev, LockFromElsewhere.nar, "jq", "1.7.1", "ripgrep", ripgrep });
}

test "only an update of the whole recipe names the packages it keeps on an earlier commit" {
    const gpa = std.testing.allocator;
    const rev_a = LockFromElsewhere.rev_a;
    const rev_b = LockFromElsewhere.rev_b;
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    for ([_]struct { ripgrep: []const u8, scope: resolve.Scope, found: []const u8, says: []const u8 }{
        // jq alone moves to the newest commit, which holds the version it had.
        .{ .ripgrep = "latest", .scope = .{ .one = "jq" }, .found = foundOn(rev_b, "15.1.0"), .says = "  jq  1.7.1 (nixpkgs " ++ rev_a[0..12] ++ " -> " ++ rev_b[0..12] ++ ")\n" },
        // jq moves again, and only the earlier commit holds the version the recipe asks of ripgrep.
        .{ .ripgrep = "15.1.0", .scope = .all, .found = foundOn(rev_b, "15.2.0"), .says = "  jq  1.7.1 (nixpkgs " ++ rev_a[0..12] ++ " -> " ++ rev_b[0..12] ++ ")\n  ripgrep  15.1.0 (kept on earlier nixpkgs " ++ rev_a[0..12] ++ ")\n" },
    }) |case| {
        var text_buf: [128]u8 = undefined;
        var diag: toml.Diagnostic = .{};
        try toml.parseInto(recipe, try std.fmt.bufPrint(&text_buf, "system = \"ubuntu-26.04\"\n\n[packages]\njq = \"latest\"\nripgrep = \"{s}\"\n", .{case.ripgrep}), &diag);
        var report: resolve.Report = .{};
        var old = try resolve.parseAndMerge(gpa, recipe, null, .add, .all, foundOn(rev_a, "15.1.0"), &report);
        defer old.deinit();
        var next = try resolve.parseAndMerge(gpa, recipe, &old.value, .update, case.scope, case.found, &report);
        defer next.deinit();
        try std.testing.expectEqualStrings(rev_b, &next.value.nixpkgs[next.value.findPackage("jq").?.kind.nixpkgs.nixpkgs_index].rev);
        var said_buf: [256]u8 = undefined;
        var said: Writer = .fixed(&said_buf);
        try writeUpdateDiff(&said, recipe, case.scope, &old.value, &next.value);
        try std.testing.expectEqualStrings(case.says, said.buffered()["Changes:\n".len..]);
    }
}

test "a lock that builds with a Nix that trusts its checksum is refused before anything is asked, at each door" {
    for ([_][]const u8{ "2.24.9", "2.18.1", "2.31.2", "2.31.30", "3.0.0" }) |version| {
        var l: LockFromElsewhere = undefined;
        try l.makeWith(version);
        defer l.deinit();
        var world = l.world();
        const registry = l.registry();
        const added = try add(&world, &registry, "demo", l.source, l.lock, true, .{}, FakeAsk.ask);
        try std.testing.expectEqual(RecipeFailure.recipe_nix_untrusted, added.?.recipe);
        try std.testing.expect(std.mem.indexOf(u8, l.err.written(), version) != null);

        var ends: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
        defer sys.close(ends[1]);
        {
            defer sys.close(ends[0]);
            const transfer: Transfer = .{ .source = LockFromElsewhere.recipe_text, .lock = l.lock_text };
            try transfer.send(std.testing.allocator, ends[0]);
        }
        world.stdin = ends[1];
        const sent = try importAndBuild(&world, &registry, "demo", FakeAsk.ask);
        try std.testing.expectEqual(RecipeFailure.recipe_nix_untrusted, sent.?.recipe);
        try std.testing.expect(!try l.isRegistered());
        try std.testing.expectEqual(@as(usize, 0), FakeAsk.asked);
        try std.testing.expectEqualStrings("", l.out.written());
    }
}

test "a recipe that asks for more than this machine has makes no computer here, and names the line" {
    const gpa = std.testing.allocator;
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    const world = l.world();
    const registry = l.registry();
    // It is one another machine may hold: it is registered and planned all the same.
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "large", LockFromElsewhere.recipe_text ++ "\n[computer]\nmemory = \"1024G\"\n", &LockFromElsewhere.resolved, &diag);
    try std.testing.expect(try planNamed(&world, &registry, "large", native_arch, false) == null);
    l.out.clearRetainingCapacity();
    switch (try ready(&world, l.dir, "large", false)) {
        .ready => return error.TestUnexpectedResult,
        .failed => |f| try std.testing.expectEqual(RecipeFailure.recipe_preflight_refused, f.recipe),
    }
    try std.testing.expect(std.mem.indexOf(u8, l.out.written(), "this host does not have that much memory") != null);
    // Nor is its disk built here, where no computer could be made from it.
    l.out.clearRetainingCapacity();
    try std.testing.expectEqual(RecipeFailure.recipe_preflight_refused, (try build(&world, &registry, "large", null, .{})).?.recipe);
    try std.testing.expect(std.mem.indexOf(u8, l.out.written(), "this host does not have that much memory") != null);

    // One it can hold goes on to its disk, whose base system is not here.
    _ = try registry.register(gpa, "small", LockFromElsewhere.recipe_text, &LockFromElsewhere.resolved, &diag);
    switch (try ready(&world, l.dir, "small", false)) {
        .ready => return error.TestUnexpectedResult,
        .failed => |f| try std.testing.expectEqual(RecipeFailure.recipe_base_missing, f.recipe),
    }
    try std.testing.expectEqual(RecipeFailure.recipe_base_missing, (try build(&world, &registry, "small", null, .{})).?.recipe);
}

test "a machine that says a little less than the memory it was sold with may give it all, and no more" {
    const gpa = std.testing.allocator;
    const mib = 1024 * 1024;
    // 7.7 GiB, as Linux says of a machine of 8.
    const bounds: preflight.HostBounds = .{ .cpus = 8, .memory_mib = memoryBoundMib(7885 * mib), .disk_mib = preflight.HostBounds.none.disk_mib };
    for ([_]struct { []const u8, bool }{ .{ "7G", true }, .{ "8G", true }, .{ "9G", false }, .{ "16G", false } }) |case| {
        const source = try std.fmt.allocPrint(gpa, "{s}\n[computer]\nmemory = \"{s}\"\n", .{ LockFromElsewhere.recipe_text, case[0] });
        defer gpa.free(source);
        const report = try gpa.create(preflight.Report);
        defer gpa.destroy(report);
        try std.testing.expectEqual(case[1], readPreflightFor(bounds, report, source, &LockFromElsewhere.resolved, native_arch) != null);
    }
    const gib = 1024 * mib;
    try std.testing.expectEqual(8 * 1024, memoryBoundMib(8 * gib));
    try std.testing.expectEqual(9 * 1024, memoryBoundMib(8 * gib + 1));
    // What a machine that says nothing is taken for bounds nothing.
    try std.testing.expect(memoryBoundMib(std.math.maxInt(u64)) > 1 << 32);
}

test "a host that lacks what a recipe names refuses it before it keeps or builds anything" {
    const gpa = std.testing.allocator;
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    const registry = l.registry();
    const source = LockFromElsewhere.recipe_text ++ "\n[computer]\nmemory = \"1024G\"\n";
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, source, &diag);
    const lock = try nix.lockAlloc(gpa, recipe, &LockFromElsewhere.resolved);
    defer gpa.free(lock.text);
    var ends: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    defer sys.close(ends[1]);
    {
        defer sys.close(ends[0]);
        const transfer: Transfer = .{ .source = source, .lock = lock.text };
        try transfer.send(gpa, ends[0]);
    }
    var world = l.world();
    world.stdin = ends[1];
    const failed = try importAndBuild(&world, &registry, "demo", FakeAsk.ask);
    try std.testing.expectEqual(RecipeFailure.recipe_preflight_refused, failed.?.recipe);
    try std.testing.expect(std.mem.indexOf(u8, l.out.written(), "memory: this host does not have that much memory") != null);
    try std.testing.expect(!try l.isRegistered());
    try std.testing.expectEqual(@as(usize, 0), FakeAsk.asked);
}

test "a recipe an earlier Ravine registered is never called damaged: each door says that its text is kept, and how it is registered again" {
    const gpa = std.testing.allocator;
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    const world = l.world();
    const registry = l.registry();
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "demo", LockFromElsewhere.recipe_text, &LockFromElsewhere.resolved, &diag);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/recipes/definitions/demo", .{l.dir});
    // What v0.1.0-preview.1 kept of a recipe: a lock of the first form.
    try sys.writeFileAtomic(dir, "lock.json", "{\"lock_version\":1,\"system\":\"ubuntu-26.04\",\"nix_version\":\"2.31.3\",\"nixpkgs_rev\":\"" ++ LockFromElsewhere.rev_a ++ "\",\"packages\":[],\"agents\":[]}\n");
    const Door = enum { list, show, plan, update, build, ready };
    for (std.enums.values(Door)) |door| {
        l.err.clearRetainingCapacity();
        l.out.clearRetainingCapacity();
        const failed: Failure = switch (door) {
            .list => (try list(&world, &registry)).?,
            .show => (try show(&world, &registry, "demo")).?,
            .plan => (try planNamed(&world, &registry, "demo", native_arch, false)).?,
            .update => (try update(&world, &registry, "demo", null, true, .{})).?,
            .build => (try build(&world, &registry, "demo", null, .{})).?,
            .ready => switch (try ready(&world, l.dir, "demo", false)) {
                .ready => return error.TestUnexpectedResult,
                .failed => |f| f,
            },
        };
        const said = l.err.written();
        errdefer std.debug.print("{t}: {t}, {s}\n", .{ door, failed.recipe, said });
        try std.testing.expect(std.mem.startsWith(u8, said, "Recipe demo was registered by an earlier Ravine"));
        const again = try std.fmt.allocPrint(gpa, "ravine recipe add demo \"{s}/recipe.toml\"", .{dir});
        defer gpa.free(again);
        try std.testing.expect(std.mem.indexOf(u8, said, again) != null);
        try std.testing.expect(std.mem.indexOf(u8, said, "remove") == null);
        try std.testing.expectEqualStrings("recipe_lock_older", @tagName(failed.recipe));
    }
}

test "the command named for a recipe an earlier Ravine registered is one this Ravine takes" {
    const gpa = std.testing.allocator;
    const agents = "\n[agents]\nclaude-code = { version = \"2.1.345\", sha256_arm64 = \"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\", sha256_x86_64 = \"fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210\" }\n";
    const Case = struct { text: []const u8, says: ?[]const u8 };
    for ([_]Case{
        .{ .text = LockFromElsewhere.recipe_text, .says = null },
        // Read then, and by this one only as `[packages]`.
        .{ .text = LockFromElsewhere.recipe_text ++ agents, .says = "[agents] is replaced by [packages]" },
        // Read by both, and past the most this one makes.
        .{ .text = LockFromElsewhere.recipe_text ++ "\n[computer]\ndisk = \"102400M\"\n", .says = "a computer's disk is at most" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.says orelse "none"});
        var l: LockFromElsewhere = undefined;
        try l.make();
        defer l.deinit();
        const world = l.world();
        const registry = l.registry();
        var diag: toml.Diagnostic = .{};
        _ = try registry.register(gpa, "demo", LockFromElsewhere.recipe_text, &LockFromElsewhere.resolved, &diag);
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}/recipes/definitions/demo", .{l.dir});
        // What v0.1.0-preview.1 kept of a recipe: its own text, and a lock of the first form.
        try sys.writeFileAtomic(dir, "recipe.toml", case.text);
        try sys.writeFileAtomic(dir, "lock.json", "{\"lock_version\":1,\"system\":\"ubuntu-26.04\",\"nix_version\":\"2.31.3\",\"nixpkgs_rev\":\"" ++ LockFromElsewhere.rev_a ++ "\",\"packages\":[],\"agents\":[]}\n");
        try std.testing.expectEqual(RecipeFailure.recipe_lock_older, (try show(&world, &registry, "demo")).?.recipe);
        const said = l.err.written();
        var path_buf: sys.PathBuf = undefined;
        const path = try registry.textPath(&path_buf, "demo");
        try std.testing.expect(std.mem.indexOf(u8, said, path) != null);
        try std.testing.expectEqual(case.says == null, std.mem.indexOf(u8, said, "registers it again") != null);
        if (case.says) |why| {
            try std.testing.expect(std.mem.indexOf(u8, said, why) != null);
            // The command it does not name is refused before anything is asked or built.
            try std.testing.expectEqual(RecipeFailure.recipe_preflight_refused, (try add(&world, &registry, "demo", path, null, true, .{}, FakeAsk.ask)).?.recipe);
            try std.testing.expectEqual(@as(usize, 0), FakeAsk.asked);
        }
    }
}

test "a recipe build that fails says why, and then where its log is, or only where" {
    const gpa = std.testing.allocator;
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    const world = l.world();
    const registry = l.registry();
    var diag: toml.Diagnostic = .{};
    _ = try registry.register(gpa, "demo", LockFromElsewhere.recipe_text, &LockFromElsewhere.resolved, &diag);
    var registered = try registry.load(gpa, "demo");
    defer registered.deinit(gpa);
    const lock = &registered.resolved.value;
    try checked.note(&sys.real, l.dir, lock.nixpkgs);
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = readPreflight(report, registered.source, lock, native_arch).?;
    // The helper starts, and no login key is beside this base disk: the script cannot be sent.
    const paths: parse.RecipePaths = .{ .base_disk = l.source, .helper = "/usr/bin/true", .kernel = "/nonexistent", .libkrun = "/nonexistent", .gvproxy = "/nonexistent" };
    const why = "ravine-recipe: failed at stage deliver (the base system's login key is not beside its disk)\n";
    for ([_]Said{ .why, .where }, [_][]const u8{ why ++ "Recipe build log ", "Recipe build log " }) |said, first| {
        l.err.clearRetainingCapacity();
        const failed = (try buildHere(&world, l.dir, plan, lock, registered.content_hash, paths, said)).?;
        try std.testing.expectEqual(RecipeFailure.recipe_build_failed, failed.recipe);
        errdefer std.debug.print("said: {s}\n", .{l.err.written()});
        try std.testing.expect(std.mem.startsWith(u8, l.err.written(), first));
        try std.testing.expect(std.mem.endsWith(u8, l.err.written(), "/build.log\n"));
        try std.testing.expectEqualStrings("", l.out.written());
    }
}

test "a data directory with no room for the socket of a build computer is refused by name, and only when one would start" {
    const gpa = std.testing.allocator;
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    const world = l.world();
    const registry = l.registry();
    var diag: toml.Diagnostic = .{};
    const paths: parse.RecipePaths = .{ .base_disk = l.source, .helper = "/nonexistent", .kernel = "/nonexistent", .libkrun = "/nonexistent", .gvproxy = "/nonexistent" };
    _ = try registry.register(gpa, "demo", LockFromElsewhere.recipe_text, &LockFromElsewhere.resolved, &diag);
    var registered = try registry.load(gpa, "demo");
    defer registered.deinit(gpa);
    const lock = &registered.resolved.value;
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const plan = readPreflight(report, registered.source, lock, native_arch).?;
    var real_buf: sys.PathBuf = undefined;
    const real = try sys.realpath(l.dir, &real_buf);
    const too_long: Failure = .socket_path_too_long;
    // The engine takes a directory of up to 79 bytes, and the build computer's own is in it, at `rb`.
    for ([_]usize{ 76, 77, 79 }) |len| {
        errdefer std.debug.print("a directory of {d} bytes\n", .{len});
        const name: [79]u8 = @splat('d');
        var data_buf: sys.PathBuf = undefined;
        const data = try sys.pathZ(&data_buf, "{s}/{s}", .{ real, name[0 .. len - real.len - 1] });
        try sys.mkdirExclusive(data);
        const asked = (try askInComputer(&world, data, lock.nixpkgs, paths)).?;
        try std.testing.expectEqual(len > 76, std.meta.eql(too_long, asked));
        // A lock that holds every package of the recipe already needs no computer.
        var why: resolve.Report = .{};
        switch (try resolveLocal(&world, data, registered.recipe, lock, .add, .all, paths, &why)) {
            .ok => |r| {
                var kept = r;
                kept.deinit();
            },
            .failed => return error.TestUnexpectedResult,
        }
        if (len == 76) continue;
        switch (try resolveLocal(&world, data, registered.recipe, lock, .update, .all, paths, &why)) {
            .ok => return error.TestUnexpectedResult,
            .failed => |f| try std.testing.expectEqual(too_long, f),
        }
        try std.testing.expectEqual(too_long, (try buildHere(&world, data, plan, lock, registered.content_hash, paths, .where)).?);
    }
}

test "HIGH-2: recipe stamp refuses data dir targets and pre-existing machine.json or fork.token without clobbering" {
    const gpa = std.testing.allocator;
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    var real_data_buf: [sys.path_max]u8 = undefined;
    const data_real = try sys.realpath(l.dir, &real_data_buf);
    var data_z_buf: sys.PathBuf = undefined;
    const data_z = try sys.pathZ(&data_z_buf, "{s}", .{data_real});

    const registry: Registry = .{ .s = &sys.real, .data_dir = data_z };
    var diag: toml.Diagnostic = .{};
    const reg = try registry.register(gpa, "demo", LockFromElsewhere.recipe_text, &LockFromElsewhere.resolved, &diag);
    const key: store.CacheKey = .{ .arch = native_arch, .content_hash = reg.content_hash };
    var cache_root_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&cache_root_buf, "{s}/recipes/cache", .{data_z}));
    var cache_buf: sys.PathBuf = undefined;
    const cache = try store.cachePath(&cache_buf, data_z, &key, "");
    try sys.mkdirPrivate(cache);
    const disk_bytes = "cached recipe disk";
    try sys.writeFileAtomic(cache, store.disk_file, disk_bytes);
    const meta = try store.Meta.init(key, reg.pin, "base-1", disk_bytes.len);
    try store.writeMeta(&sys.real, cache, &meta);

    var eng_buf: sys.PathBuf = undefined;
    const eng_dir = try sys.pathZ(&eng_buf, "{s}/engine", .{data_z});
    try sys.mkdirPrivate(eng_dir);
    try sys.writeFileAtomic(eng_dir, "seal.key", "secret-seal");

    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var raw_out_buf: sys.PathBuf = undefined;
    const raw_out = try sys.pathZ(&raw_out_buf, "/tmp/ravine-stamp-out-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(raw_out);
    defer sys.removeTreeQuiet(gpa, raw_out, 6);
    var out_real_buf: [sys.path_max]u8 = undefined;
    const out_real = try sys.realpath(raw_out, &out_real_buf);

    const world = l.world();
    // 1. Targeting <ravine-data>/engine or a symlink aliasing <ravine-data> is refused and writes nothing.
    try std.testing.expect((try stamp(&world, &registry, "demo", eng_dir, 1)) != null);
    var link_buf: sys.PathBuf = undefined;
    const link_to_data = try sys.pathZ(&link_buf, "{s}/link-data", .{out_real});
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(data_z.ptr, link_to_data.ptr));
    var link_eng_buf: sys.PathBuf = undefined;
    const link_eng = try sys.pathZ(&link_eng_buf, "{s}/engine", .{link_to_data});
    try std.testing.expect((try stamp(&world, &registry, "demo", link_eng, 1)) != null);
    try std.testing.expect((try stamp(&world, &registry, "demo", data_z, 1)) != null);
    var p_buf: sys.PathBuf = undefined;
    try std.testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/disk.raw", .{eng_dir})));
    try std.testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/machine.json", .{eng_dir})));
    try std.testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/fork.token", .{eng_dir})));
    const seal = try sys.readFileAlloc(gpa, try sys.pathZ(&p_buf, "{s}/seal.key", .{eng_dir}), 64);
    defer gpa.free(seal);
    try std.testing.expectEqualStrings("secret-seal", seal);

    // 2. Targeting a dir with existing machine.json refuses without modifying machine.json.
    var has_m_buf: sys.PathBuf = undefined;
    const has_m = try sys.pathZ(&has_m_buf, "{s}/has-machine", .{out_real});
    try sys.mkdirExclusive(has_m);
    try sys.writeFileAtomic(has_m, "machine.json", "{\"keep\":true}\n");
    const m_res = try stamp(&world, &registry, "demo", has_m, 1);
    try std.testing.expect(m_res != null);
    try std.testing.expectEqual(RecipeFailure.recipe_disk_exists, m_res.?.recipe);
    const m_after = try sys.readFileAlloc(gpa, try sys.pathZ(&p_buf, "{s}/machine.json", .{has_m}), 64);
    defer gpa.free(m_after);
    try std.testing.expectEqualStrings("{\"keep\":true}\n", m_after);
    try std.testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/disk.raw", .{has_m})));
    try std.testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/fork.token", .{has_m})));

    // 3. Targeting a dir with existing fork.token refuses without modifying fork.token.
    var has_t_buf: sys.PathBuf = undefined;
    const has_t = try sys.pathZ(&has_t_buf, "{s}/has-token", .{out_real});
    try sys.mkdirExclusive(has_t);
    try sys.writeFileAtomic(has_t, "fork.token", "original-token");
    const t_res = try stamp(&world, &registry, "demo", has_t, 1);
    try std.testing.expect(t_res != null);
    try std.testing.expectEqual(RecipeFailure.recipe_disk_exists, t_res.?.recipe);
    const t_after = try sys.readFileAlloc(gpa, try sys.pathZ(&p_buf, "{s}/fork.token", .{has_t}), 64);
    defer gpa.free(t_after);
    try std.testing.expectEqualStrings("original-token", t_after);
    try std.testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/disk.raw", .{has_t})));
    try std.testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/machine.json", .{has_t})));
}

test "pinStampDir accepts /tmp prefix, ../sibling, ., and extra slashes while refusing ancestor and leaf symlinks to data" {
    const gpa = std.testing.allocator;
    var l: LockFromElsewhere = undefined;
    try l.make();
    defer l.deinit();
    var real_data_buf: [sys.path_max]u8 = undefined;
    const data_real = try sys.realpath(l.dir, &real_data_buf);
    var data_z_buf: sys.PathBuf = undefined;
    const data_z = try sys.pathZ(&data_z_buf, "{s}", .{data_real});

    const registry: Registry = .{ .s = &sys.real, .data_dir = data_z };
    var diag: toml.Diagnostic = .{};
    const reg = try registry.register(gpa, "demo", LockFromElsewhere.recipe_text, &LockFromElsewhere.resolved, &diag);
    const key: store.CacheKey = .{ .arch = native_arch, .content_hash = reg.content_hash };
    var cache_root_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&cache_root_buf, "{s}/recipes/cache", .{data_z}));
    var cache_buf: sys.PathBuf = undefined;
    const cache = try store.cachePath(&cache_buf, data_z, &key, "");
    try sys.mkdirPrivate(cache);
    const disk_bytes = "cached recipe disk";
    try sys.writeFileAtomic(cache, store.disk_file, disk_bytes);
    const meta = try store.Meta.init(key, reg.pin, "base-1", disk_bytes.len);
    try store.writeMeta(&sys.real, cache, &meta);

    var eng_buf: sys.PathBuf = undefined;
    const eng_dir = try sys.pathZ(&eng_buf, "{s}/engine", .{data_z});
    try sys.mkdirPrivate(eng_dir);

    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var raw_out_buf: sys.PathBuf = undefined;
    // Deliberately keep `/tmp/...` unresolved (symlink on macOS).
    const raw_out = try sys.pathZ(&raw_out_buf, "/tmp/ravine-stamp-ux-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(raw_out);
    defer sys.removeTreeQuiet(gpa, raw_out, 6);

    var world = l.world();
    var p_buf: sys.PathBuf = undefined;

    // 1. `/tmp/<out>/via-tmp` succeeds even when `/tmp` is a symlink on macOS.
    var via_tmp_buf: sys.PathBuf = undefined;
    const via_tmp = try sys.pathZ(&via_tmp_buf, "{s}/via-tmp", .{raw_out});
    try std.testing.expectEqual(@as(?Failure, null), try stamp(&world, &registry, "demo", via_tmp, 1));
    _ = try sys.stat(try sys.pathZ(&p_buf, "{s}/disk.raw", .{via_tmp}));

    // 2. Extra slash `{raw_out}//dup-slash` succeeds.
    var dup_buf: sys.PathBuf = undefined;
    const dup_slash = try sys.pathZ(&dup_buf, "{s}//dup-slash", .{raw_out});
    try std.testing.expectEqual(@as(?Failure, null), try stamp(&world, &registry, "demo", dup_slash, 1));
    _ = try sys.stat(try sys.pathZ(&p_buf, "{s}/dup-slash/disk.raw", .{raw_out}));

    // 3. Relative `../sibling` and `.` honor `world.cwd`.
    var sub_buf: sys.PathBuf = undefined;
    const sub = try sys.pathZ(&sub_buf, "{s}/sub", .{raw_out});
    try sys.mkdirExclusive(sub);
    world.cwd = sub;
    try std.testing.expectEqual(@as(?Failure, null), try stamp(&world, &registry, "demo", "../sibling", 1));
    _ = try sys.stat(try sys.pathZ(&p_buf, "{s}/sibling/disk.raw", .{raw_out}));

    var dot_buf: sys.PathBuf = undefined;
    const dot_dir = try sys.pathZ(&dot_buf, "{s}/dot-dir", .{raw_out});
    try sys.mkdirExclusive(dot_dir);
    world.cwd = dot_dir;
    try std.testing.expectEqual(@as(?Failure, null), try stamp(&world, &registry, "demo", ".", 1));
    _ = try sys.stat(try sys.pathZ(&p_buf, "{s}/disk.raw", .{dot_dir}));

    // 4. Symlinks into `<ravine-data>` via `/tmp` (both ancestor and leaf) and `.` inside `<data>/engine` are refused.
    world.cwd = null;
    var link_buf: sys.PathBuf = undefined;
    const link_to_data = try sys.pathZ(&link_buf, "{s}/link-to-data", .{raw_out});
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(data_z.ptr, link_to_data.ptr));
    var link_eng_buf: sys.PathBuf = undefined;
    const link_eng = try sys.pathZ(&link_eng_buf, "{s}/engine", .{link_to_data});
    try std.testing.expect((try stamp(&world, &registry, "demo", link_eng, 1)) != null);
    try std.testing.expect((try stamp(&world, &registry, "demo", link_to_data, 1)) != null);
    world.cwd = eng_dir;
    try std.testing.expect((try stamp(&world, &registry, "demo", ".", 1)) != null);
    try std.testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/disk.raw", .{eng_dir})));
}
