//! Recipe definitions, preflight, and cached disks. A remote build sends the recipe and its
//! lock through the registered host's SSH session. On either host, the helper builds in an
//! isolated computer and the builder checks the resulting disk before it enters the cache.

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");
const recipes = @import("recipes");
const calls = @import("calls.zig");
const parse = @import("parse.zig");
const Failure = @import("failure.zig").Failure;

const sys = io.sys;
const socket = io.socket;
const remote = io.remote;
const c = std.c;
const World = calls.World;
const Registry = recipes.Registry;
const store = recipes.store;
const toml = recipes.toml;
const preflight = recipes.preflight;
const builder = recipes.builder;
const helper_build = recipes.helper_build;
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
        .add, .list, .show, .remove, .build, .import_and_build, .stamp => {},
    }
    var data_buf: sys.PathBuf = undefined;
    const data = req.data orelse (io.default_data.defaultData(&data_buf, world.env, world.darwin) catch return .data_dir_too_long) orelse return .no_data_dir;
    const registry: Registry = .{ .s = &sys.real, .data_dir = data };
    return switch (args) {
        .add => |a| add(world, &registry, a.name, a.file),
        .list => list(world, &registry),
        .show => |name| show(world, &registry, name),
        .plan => |p| planNamed(world, &registry, p.source, p.arch orelse native_arch, req.json),
        .remove => |name| remove(world, &registry, name),
        .build => |b| build(world, &registry, b.name, req.host, b.paths),
        .import_and_build => |name| importAndBuild(world, &registry, name),
        .stamp => |s| stamp(world, &registry, s.name, s.dir, s.disk_mib),
    };
}

fn isFile(source: []const u8) bool {
    return std.mem.endsWith(u8, source, ".toml") or std.mem.indexOfScalar(u8, source, '/') != null;
}

const SourceError = error{ OutOfMemory, SourceUnreadable, SourceTooLarge };

fn readSource(gpa: std.mem.Allocator, file: []const u8) SourceError![]u8 {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}", .{file}) catch return error.SourceUnreadable;
    return sys.readFileAlloc(gpa, path, toml.limits.source_max) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.SourceTooLarge,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => error.SourceUnreadable,
    };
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
        error.Busy => .{ .recipe = .recipe_registry_busy },
        error.IoFailed => .{ .recipe = .recipe_io_failed },
        error.Unreadable => .{ .recipe = .recipe_preflight_refused },
    };
}

fn readPreflight(report: *preflight.Report, source: []const u8, arch: Arch) ?*const preflight.Plan {
    return preflight.check(report, source, arch, .none) catch |err| switch (err) {
        error.Unreadable, error.Refused => null,
    };
}

fn sayPreflight(world: *const World, report: *const preflight.Report, json: bool) Writer.Error!void {
    if (json) return report.writeJson(world.out);
    return report.writeText(world.out);
}

fn add(world: *const World, registry: *const Registry, name: []const u8, file: []const u8) Error!?Failure {
    if (!store.validName(name)) return .{ .recipe = .invalid_recipe_name };
    const source = readSource(world.gpa, file) catch |err| return try sourceFailure(err);
    defer world.gpa.free(source);
    const report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(report);

    // Registration is independent of which host will build. Prefer the local architecture
    // when both are supported, and accept a recipe pinned only for the other architecture.
    const other: Arch = switch (native_arch) {
        .arm64 => .x86_64,
        .x86_64 => .arm64,
    };
    const planned = readPreflight(report, source, native_arch) orelse readPreflight(report, source, other) orelse {
        _ = readPreflight(report, source, native_arch);
        try sayPreflight(world, report, false);
        return .{ .recipe = .recipe_preflight_refused };
    };
    const canonical = try toml.canonicalAlloc(world.gpa, planned.recipe);
    defer world.gpa.free(canonical);
    if (!makeDataDir(registry.data_dir)) return .{ .recipe = .recipe_io_failed };
    var diag: toml.Diagnostic = .{};
    const registered = registry.register(world.gpa, name, canonical, &.pinned, &diag) catch |err| {
        switch (err) {
            error.Unreadable => {
                try diag.write(world.out);
                try world.out.writeByte('\n');
            },
            error.BadName, error.BadLock, error.LockMismatch, error.Busy, error.IoFailed, error.OutOfMemory => {},
        }
        return try registryFailure(err);
    };
    try world.out.print("Registered {s} ({s})\nContent hash {s}\nNix {s} at nixpkgs {s}\n\n", .{
        name, planned.arch.name(), &registered.content_hash, registered.pin.nixVersion(), &registered.pin.nixpkgs_rev,
    });
    try sayPreflight(world, report, false);
    return null;
}

fn makeDataDir(data: []const u8) bool {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}", .{data}) catch return false;
    sys.mkdirPrivate(path) catch return false;
    return true;
}

fn show(world: *const World, registry: *const Registry, name: []const u8) Error!?Failure {
    var loaded = registry.load(world.gpa, name) catch |err| return try registryFailure(err);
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
    try world.out.print("NAME  SYSTEM  PACKAGES  AGENTS  CONTENT HASH  BUILT ({s})\n", .{native_arch.name()});
    for (names) |name| {
        var loaded = registry.load(world.gpa, name) catch |err| return try registryFailure(err);
        defer loaded.deinit(world.gpa);
        const key: store.CacheKey = .{ .arch = native_arch, .content_hash = loaded.content_hash };
        const built = (cacheMeta(world.gpa, registry.data_dir, &key) catch |err| return try registryFailure(err)) != null;
        try world.out.print("{s}  {s}  {d}  {d}  {s}  {s}\n", .{
            name,                       loaded.recipe.system.name(), loaded.recipe.packages().len, loaded.recipe.agents().len,
            loaded.content_hash[0..12], if (built) "yes" else "no",
        });
    }
    return null;
}

fn cacheMeta(gpa: std.mem.Allocator, data: []const u8, key: *const store.CacheKey) store.PublishedError!?store.Meta {
    var dir_buf: sys.PathBuf = undefined;
    const dir = store.cachePath(&dir_buf, data, key, "") catch return error.IoFailed;
    const meta = store.readMeta(&sys.real, gpa, dir) catch |err| switch (err) {
        error.NotFound, error.Corrupt => return null,
        error.IoFailed, error.OutOfMemory => |e| return e,
    };
    return if (try store.published(&sys.real, gpa, data, key, meta.baseId())) meta else null;
}

fn planFile(world: *const World, path: []const u8, arch: Arch, json: bool) Error!?Failure {
    const source = readSource(world.gpa, path) catch |err| return try sourceFailure(err);
    defer world.gpa.free(source);
    return showPlan(world, source, arch, json);
}

fn planNamed(world: *const World, registry: *const Registry, name: []const u8, arch: Arch, json: bool) Error!?Failure {
    const gpa = world.gpa;
    var loaded = registry.load(gpa, name) catch |err| return try registryFailure(err);
    defer loaded.deinit(gpa);
    return showPlan(world, loaded.source, arch, json);
}

fn showPlan(world: *const World, source: []const u8, arch: Arch, json: bool) Error!?Failure {
    const report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(report);
    const planned = readPreflight(report, source, arch);
    try sayPreflight(world, report, json);
    return if (planned == null) .{ .recipe = .recipe_preflight_refused } else null;
}

fn remove(world: *const World, registry: *const Registry, name: []const u8) Error!?Failure {
    registry.remove(world.gpa, name) catch |err| return try registryFailure(err);
    try world.out.print("Removed recipe {s}.\n", .{name});
    return null;
}

fn build(world: *const World, registry: *const Registry, name: []const u8, host: ?[]const u8, paths: parse.RecipePaths) Error!?Failure {
    var loaded = registry.load(world.gpa, name) catch |err| return try registryFailure(err);
    defer loaded.deinit(world.gpa);
    if (host) |h| return buildOnHost(world, registry.data_dir, h, name, &loaded, paths);
    const report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(report);
    const planned = readPreflight(report, loaded.source, native_arch) orelse {
        try sayPreflight(world, report, false);
        return .{ .recipe = .recipe_preflight_refused };
    };
    return buildHere(world, registry.data_dir, planned, &loaded.pin, loaded.content_hash, paths);
}

// This frame is private to the SSH command. Length bounds apply before allocation and again
// to the decoded fields. Paths are data too, so no path can become a word of the remote shell.
const Transfer = struct {
    source: []const u8,
    lock: []const u8,
    paths: parse.RecipePaths = .{},

    const max = 6 * (toml.limits.source_max + recipes.nix.lock_max + 5 * sys.path_max) + 1024;

    fn valid(t: Transfer) bool {
        if (t.source.len > toml.limits.source_max or t.lock.len > recipes.nix.lock_max) return false;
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

fn buildOnHost(world: *const World, data: []const u8, name: []const u8, recipe_name: []const u8, loaded: *const store.Loaded, paths: parse.RecipePaths) Error!?Failure {
    const transfer: Transfer = .{ .source = loaded.source, .lock = loaded.lock_text, .paths = paths };
    if (!transfer.valid()) return .{ .recipe = .recipe_transfer_invalid };
    var hosts = switch (try calls.loadHosts(world.gpa, data)) {
        .ok => |registry| registry,
        .failed => |f| return f,
    };
    defer hosts.deinit();
    const host = hosts.find(name) orelse return .unknown_host;
    const command = [_][]const u8{ "ravine", "recipe", "import-and-build", recipe_name, "--data", host.remote_data_dir orelse "" };
    const words = if (host.remote_data_dir != null) command[0..] else command[0..4];
    const opts = calls.optionsFor(world, true);
    const child = remote.spawn(opts.ssh_path, host.ssh_target, words, opts.ssh_connect_timeout_s) catch return .host_unreachable;
    var reaped = false;
    defer if (!reaped) {
        sys.close(child.fd);
        remote.reap(child.pid);
    };
    const sent = if (transfer.send(world.gpa, child.fd)) |_| true else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SendFailed => false,
    };
    _ = c.shutdown(child.fd, c.SHUT.WR);
    var buf: [4096]u8 = undefined;
    var output_failed = false;
    while (true) {
        const n = sys.readSome(child.fd, &buf) catch return .{ .recipe = .recipe_transfer_failed };
        if (n == 0) break;
        if (!output_failed) {
            world.out.writeAll(buf[0..n]) catch |err| switch (err) {
                error.WriteFailed => output_failed = true,
            };
        }
    }
    sys.close(child.fd);
    const ended = remote.wait(child.pid);
    reaped = true;
    if (output_failed) return .output_failed;
    switch (ended) {
        .exited => |code| {
            if (code == 255 or code == 3) return .host_unreachable;
            if (!sent) return .{ .recipe = .recipe_transfer_failed };
            if (code == 0) return null;
            if (code == 1) return .{ .recipe = .recipe_remote_refused };
        },
        .signalled, .gone => {},
    }
    return .{ .recipe = .recipe_remote_failed };
}

fn importAndBuild(world: *const World, registry: *const Registry, name: []const u8) Error!?Failure {
    if (!store.validName(name)) return .{ .recipe = .invalid_recipe_name };
    const parsed = Transfer.read(world.gpa, world.stdin) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTransfer => return .{ .recipe = .recipe_transfer_invalid },
    };
    defer parsed.deinit();
    const transfer = parsed.value;
    const report = try world.gpa.create(preflight.Report);
    defer world.gpa.destroy(report);
    const planned = readPreflight(report, transfer.source, native_arch) orelse {
        try sayPreflight(world, report, false);
        return .{ .recipe = .recipe_preflight_refused };
    };
    if (!makeDataDir(registry.data_dir)) return .{ .recipe = .recipe_io_failed };
    var diag: toml.Diagnostic = .{};
    const registered = registry.import(world.gpa, name, transfer.source, transfer.lock, &diag) catch |err| return try registryFailure(err);
    return buildHere(world, registry.data_dir, planned, &registered.pin, registered.content_hash, transfer.paths);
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

fn buildHere(world: *const World, data: []const u8, planned: *const preflight.Plan, pin: *const recipes.Pin, content_hash: [recipes.nix.hash_hex_len]u8, paths: parse.RecipePaths) Error!?Failure {
    var arena_state: std.heap.ArenaAllocator = .init(world.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var exe_buf: sys.PathBuf = undefined;
    const exe = ssh.procargs.exePath(c.getpid(), &exe_buf) catch return .{ .recipe = .recipe_io_failed };
    const bin_dir = std.fs.path.dirname(exe) orelse return .{ .recipe = .recipe_io_failed };
    const base = paths.base_disk orelse world.env.get("RAVINE_BASE_DISK") orelse
        try std.fmt.allocPrint(arena, "{s}/base/disk.raw", .{data});
    var base_buf: sys.PathBuf = undefined;
    const base_path = sys.pathZ(&base_buf, "{s}", .{base}) catch return .{ .recipe = .recipe_io_failed };
    const info = sys.stat(base_path) catch |err| switch (err) {
        error.NotFound => return .{ .recipe = .recipe_base_missing },
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return .{ .recipe = .recipe_io_failed },
    };
    const base_id = try std.fmt.allocPrint(arena, "{x}:{x}:{x}:{x}", .{ info.dev, info.ino, info.size, info.mtime_ns });
    // The helper's control and guest sockets have the system's Unix socket path limit.
    var data_buf: sys.PathBuf = undefined;
    const data_path = sys.pathZ(&data_buf, "{s}", .{data}) catch return .{ .recipe = .recipe_io_failed };
    var real_buf: sys.PathBuf = undefined;
    const absolute = sys.realpath(data_path, &real_buf) catch return .{ .recipe = .recipe_io_failed };
    const build_data = try std.fmt.allocPrint(arena, "{s}/rb", .{absolute});
    var delivery: Delivery = .{ .gpa = arena, .build_data = build_data, .base = base, .ravine = exe, .stopping = world.stop };
    var helper: helper_build.HelperBuildRunner = .{ .cfg = .{
        .build_data_dir = build_data,
        .helper_bin = paths.helper orelse world.env.get("RAVINE_HELPER_BIN") orelse try std.fmt.allocPrint(arena, "{s}/ravine-helper", .{bin_dir}),
        .kernel_path = paths.kernel orelse world.env.get("RAVINE_KERNEL") orelse try runtimeAsset(arena, data, bin_dir, if (world.darwin) "../Resources/Image" else "vmlinux", if (world.darwin) "Image" else "vmlinux"),
        .libkrun_path = paths.libkrun orelse world.env.get("RAVINE_LIBKRUN") orelse try runtimeAsset(arena, data, bin_dir, if (world.darwin) "../Frameworks/libkrun.dylib" else "libkrun.so", if (world.darwin) "libkrun.dylib" else "libkrun.so"),
        .gvproxy_path = paths.gvproxy orelse world.env.get("RAVINE_GVPROXY") orelse try runtimeAsset(arena, data, bin_dir, "gvproxy", "gvproxy"),
        .deliver = .{ .ctx = &delivery, .start_fn = Delivery.start },
    } };
    const cfg: builder.Config = .{
        .data_dir = data,
        .base_disk_path = base,
        .base_id = base_id,
        .runner = helper.runner(),
        .stopping = world.stop,
    };
    var report: builder.Report = .{};
    if (world.building_recipe) |building| building.store(true, .release);
    defer if (world.building_recipe) |building| building.store(false, .release);
    const entry = builder.ensureBuilt(world.gpa, &cfg, planned, pin, &report) catch |err| {
        if (world.stop) |stopping| if (stopping.load(.acquire)) return .{ .recipe = .recipe_cancelled };
        const key: store.CacheKey = .{ .arch = planned.arch, .content_hash = content_hash };
        var log_buf: sys.PathBuf = undefined;
        if (store.cachePath(&log_buf, data, &key, builder.log_file)) |log| {
            if (store.nonEmptyFile(&sys.real, log)) {
                try world.err.writeAll("Recipe build log ");
                try io.printable.writeEscaped(world.err, log);
                try world.err.writeByte('\n');
                try world.err.flush();
            }
        } else |path_err| switch (path_err) {
            error.NameTooLong => {},
        }
        return try buildFailure(err);
    };
    var disk_buf: sys.PathBuf = undefined;
    const disk = builder.diskPath(&disk_buf, &cfg, &entry.key) catch |err| return try buildFailure(err);
    try world.out.print("{s} recipe disk ", .{if (entry.built) "Built" else "Found cached"});
    try io.printable.writeEscaped(world.out, disk);
    try world.out.print("\nContent hash {s}\n", .{&entry.key.content_hash});
    return null;
}

fn runtimeAsset(gpa: std.mem.Allocator, data: []const u8, bin: []const u8, bundled: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/{s}", .{ bin, bundled }) catch return std.fmt.allocPrint(gpa, "{s}/base/{s}", .{ data, name });
    if (sys.stat(path)) |_| return gpa.dupe(u8, path) else |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
    }
    const sibling = sys.pathZ(&buf, "{s}/{s}", .{ bin, name }) catch return std.fmt.allocPrint(gpa, "{s}/base/{s}", .{ data, name });
    if (sys.stat(sibling)) |_| return gpa.dupe(u8, sibling) else |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
    }
    return std.fmt.allocPrint(gpa, "{s}/base/{s}", .{ data, name });
}

/// Sends the generated script to the prepared guest over the helper's authenticated SSH relay.
/// The base's host key pins this connection, and the base's login key stays on this host.
const Delivery = struct {
    gpa: std.mem.Allocator,
    build_data: []const u8,
    base: []const u8,
    ravine: []const u8,
    stopping: ?*const std.atomic.Value(bool),

    const upload_command = "sudo -n /bin/sh -c 'umask 077; cat > /run/ravine-recipe-build.sh && " ++
        "systemd-run --quiet --unit=ravine-recipe-build --property=StandardOutput=journal+console " ++
        "--property=StandardError=journal+console /bin/sh /run/ravine-recipe-build.sh'";

    fn start(ctx: *anyopaque, computer: u64, launch: *const builder.BuildLaunch) error{DeliverFailed}!void {
        const d: *Delivery = @ptrCast(@alignCast(ctx));
        const base_dir = std.fs.path.dirname(d.base) orelse ".";
        var base_buf: sys.PathBuf = undefined;
        const beside = sys.pathZ(&base_buf, "{s}", .{base_dir}) catch return error.DeliverFailed;
        var real_buf: sys.PathBuf = undefined;
        const absolute = sys.realpath(beside, &real_buf) catch return error.DeliverFailed;
        if (!ssh.names.validPath(d.ravine) or !ssh.names.validPath(d.build_data) or !ssh.names.validPath(absolute)) return error.DeliverFailed;
        var identity_buf: sys.PathBuf = undefined;
        const identity = sys.pathZ(&identity_buf, "{s}/id_ed25519", .{absolute}) catch return error.DeliverFailed;
        var host_key_buf: sys.PathBuf = undefined;
        const host_key = sys.pathZ(&host_key_buf, "{s}/ssh_host_ed25519_key.pub", .{absolute}) catch return error.DeliverFailed;
        const public_key = sys.readFileAlloc(d.gpa, host_key, 4096) catch return error.DeliverFailed;
        defer d.gpa.free(public_key);
        const pin = baseHostPin(computer, public_key, d.gpa) catch return error.DeliverFailed;
        defer d.gpa.free(pin);

        var ssh_dir_buf: sys.PathBuf = undefined;
        const ssh_dir = sys.pathZ(&ssh_dir_buf, "{s}/computers/c-{x:0>16}/ssh", .{ d.build_data, computer }) catch return error.DeliverFailed;
        sys.mkdirPrivate(ssh_dir) catch return error.DeliverFailed;
        sys.writeFileAtomic(ssh_dir, "known_hosts", pin) catch return error.DeliverFailed;
        const known_hosts = std.fmt.allocPrintSentinel(d.gpa, "UserKnownHostsFile=\"{s}/known_hosts\"", .{ssh_dir}, 0) catch return error.DeliverFailed;
        const proxy = std.fmt.allocPrintSentinel(d.gpa, "ProxyCommand=\"{s}\" proxy-vm {d} --data \"{s}\"", .{ d.ravine, computer, d.build_data }, 0) catch return error.DeliverFailed;
        const alias = std.fmt.allocPrintSentinel(d.gpa, "ravine-{d}", .{computer}, 0) catch return error.DeliverFailed;

        var argv = [_:null]?[*:0]const u8{
            remote.ssh_default, "-F",                        "/dev/null", "-T",
            "-o",               "BatchMode=yes",             "-o",        "IdentitiesOnly=yes",
            "-o",               "StrictHostKeyChecking=yes", "-o",        "GlobalKnownHostsFile=/dev/null",
            "-o",               "ClearAllForwardings=yes",   "-o",        "ForwardAgent=no",
            "-o",               "ConnectTimeout=5",          "-o",        "LogLevel=QUIET",
            "-o",               known_hosts,                 "-o",        proxy,
            "-i",               identity,                    "-l",        "ravine",
            alias,              "true",
        };
        const begun = sys.tryAwakeNs() catch return error.DeliverFailed;
        while (!guestCommand(&argv, "")) {
            if (d.stopping) |stopping| if (stopping.load(.acquire)) return error.DeliverFailed;
            const now = sys.tryAwakeNs() catch return error.DeliverFailed;
            if (now - begun >= 90 * std.time.ns_per_s) return error.DeliverFailed;
            sys.sleepMs(250);
        }
        argv[argv.len - 1] = upload_command;
        if (!guestCommand(&argv, launch.script)) return error.DeliverFailed;
    }
};

fn baseHostPin(computer: u64, public_key: []const u8, gpa: std.mem.Allocator) error{ BadBaseHostKey, OutOfMemory }![]u8 {
    var words = std.mem.tokenizeAny(u8, public_key, " \t\r\n");
    const kind = words.next() orelse return error.BadBaseHostKey;
    if (!std.mem.eql(u8, kind, "ssh-ed25519")) return error.BadBaseHostKey;
    const blob = words.next() orelse return error.BadBaseHostKey;
    var key: ssh.hostkey.Key = undefined;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(blob) catch return error.BadBaseHostKey;
    if (size != key.len) return error.BadBaseHostKey;
    decoder.decode(&key, blob) catch return error.BadBaseHostKey;
    if (!std.mem.startsWith(u8, &key, ssh.hostkey.key_prefix)) return error.BadBaseHostKey;
    var line: [ssh.hostkey.line_max_len]u8 = undefined;
    return gpa.dupe(u8, ssh.hostkey.knownHostsLine(&line, computer, &key) orelse return error.BadBaseHostKey);
}

fn guestCommand(argv: [*:null]const ?[*:0]const u8, input: []const u8) bool {
    const child = remote.run(remote.ssh_default, argv) catch return false;
    var reaped = false;
    defer if (!reaped) {
        sys.close(child.fd);
        remote.reap(child.pid);
    };
    socket.setTimeouts(child.fd, 10_000);
    socket.sendAll(child.fd, input) catch return false;
    if (c.shutdown(child.fd, c.SHUT.WR) != 0) return false;
    var buf: [512]u8 = undefined;
    while ((sys.readSome(child.fd, &buf) catch return false) != 0) {}
    sys.close(child.fd);
    const ended = remote.wait(child.pid);
    reaped = true;
    return switch (ended) {
        .exited => |code| code == 0,
        .signalled, .gone => false,
    };
}

fn stamp(world: *const World, registry: *const Registry, name: []const u8, dir: []const u8, disk_mib: ?u64) Error!?Failure {
    var loaded = registry.load(world.gpa, name) catch |err| return try registryFailure(err);
    defer loaded.deinit(world.gpa);
    var key: store.CacheKey = .{ .arch = native_arch, .content_hash = loaded.content_hash };
    const meta = (cacheMeta(world.gpa, registry.data_dir, &key) catch |err| return try registryFailure(err)) orelse
        return .{ .recipe = .recipe_not_built };
    var dir_buf: sys.PathBuf = undefined;
    const dest = sys.pathZ(&dir_buf, "{s}", .{dir}) catch return .{ .recipe = .recipe_io_failed };
    sys.mkdirPrivate(dest) catch return .{ .recipe = .recipe_io_failed };
    const dest_fd = sys.openDir(dest) catch return .{ .recipe = .recipe_io_failed };
    defer sys.close(dest_fd);
    // Two different recipes can be stamped to the same destination. Serialize on that
    // directory as well as on the per-recipe cache lock acquired by the builder.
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
    const size = disk_mib orelse loaded.recipe.computer.disk_mib orelse preflight.default_disk_mib;
    const stamped = builder.stamp(world.gpa, &cfg, &key, dest, size) catch |err| return try buildFailure(err);
    try world.out.writeAll("Stamped ");
    try io.printable.writeEscaped(world.out, dest);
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
