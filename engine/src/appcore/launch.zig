//! How a window finds the engine it starts beside itself, and starts it: a program of its own
//! (`engine-own-program`), in a session of its own, so that the computers it runs go on when the window's
//! program ends (`processes`). One engine at most runs on a data directory, whose lock it holds.

const std = @import("std");
const io = @import("io");
const line_places = @import("line_places.zig");

const json = io.json;
const proc = io.proc;
const sys = io.sys;
const ObjectMap = std.json.ObjectMap;

/// What starts the engine.
pub const Plan = struct {
    executable: []const u8,
    arguments: []const []const u8,
    /// Whether it runs computers: its helper is there, and what a computer boots from is or can be made.
    uses_helper: bool,
    /// The file its errors go to, when one was asked for and is not in its data directory.
    log_path: ?[]const u8,
};

/// What a window says of itself and of the engine it wants, and the plan for it: null when it is not to
/// start one, or when none is there.
pub const Resolved = struct {
    v: u16 = json.form_version,
    plan: ?Plan,

    /// Answers `request`, a JSON object: `data_dir`; `executable_dir`, the folder of the window's own
    /// program, null when it is not known; `environment`, its own; `keychain_in_memory`, for tests alone;
    /// and `log_path`, null for none.
    pub fn of(arena: std.mem.Allocator, request: []const u8) error{ Damaged, OutOfMemory }!Resolved {
        const o = try json.objectOf(arena, request);
        const finder: Finder = .{
            .arena = arena,
            .data = try json.reqStr(o, "data_dir"),
            .beside = try optStr(o, "executable_dir"),
            .env = try line_places.objectOf(o.get("environment") orelse return error.Damaged),
        };
        const keychain_in_memory = switch (o.get("keychain_in_memory") orelse return error.Damaged) {
            .bool => |b| b,
            .null, .integer, .float, .number_string, .string, .array, .object => return error.Damaged,
        };
        return .{ .plan = try finder.plan(keychain_in_memory, try optStr(o, "log_path")) };
    }
};

/// Looks for the programs and files an engine is started with: where the environment says, then in the
/// app's bundle, whose files are signed with it, then in the data directory.
const Finder = struct {
    arena: std.mem.Allocator,
    data: []const u8,
    beside: ?[]const u8,
    env: ObjectMap,

    fn plan(f: Finder, keychain_in_memory: bool, log_path: ?[]const u8) error{OutOfMemory}!?Plan {
        if (isYes(f.named("RAVINE_NO_AUTOSTART_ENGINE"))) return null;
        if (!isPath(f.data)) return null;
        const executable = try f.first(.runs, &.{
            f.named("RAVINE_ENGINE_BIN"),
            if (f.beside) |dir| try f.join(std.fs.path.dirname(dir) orelse "/", "Helpers/RavineEngine.app/Contents/MacOS/ravine-engine") else null,
            if (f.beside) |dir| try f.join(dir, "ravine-engine") else null,
        }) orelse return null;

        // The engine is a bundle of its own in the app's, and the rest is in the app's.
        const engine_dir = std.fs.path.dirname(executable) orelse "/";
        const app = std.mem.cutSuffix(u8, engine_dir, "/Contents/Helpers/RavineEngine.app/Contents/MacOS");
        const contents = if (app) |root| try f.join(root, "Contents") else std.fs.path.dirname(engine_dir) orelse "/";
        const programs = if (app != null) try f.join(contents, "MacOS") else engine_dir;
        const base = try f.join(f.data, "base");
        const made_disk = try f.join(base, "disk.raw");

        const helper = try f.first(.runs, &.{ f.named("RAVINE_HELPER_BIN"), try f.join(programs, "ravine-helper") });
        const kernel = try f.first(.is_there, &.{ f.named("RAVINE_KERNEL"), try f.join(contents, "Resources/Image"), try f.join(base, "Image") });
        const libkrun = try f.first(.is_there, &.{ f.named("RAVINE_LIBKRUN"), try f.join(contents, "Frameworks/libkrun.dylib"), try f.join(base, "libkrun.dylib") });
        const gvproxy = try f.first(.runs, &.{ f.named("RAVINE_GVPROXY"), try f.join(programs, "gvproxy"), try f.join(base, "gvproxy") });
        const disk = try f.first(.is_there, &.{ f.named("RAVINE_BASE_DISK"), made_disk, try f.join(contents, "Resources/disk.raw") }) orelse disk: {
            // With what a computer boots from there, the engine makes the disk for the first one.
            if (kernel == null or libkrun == null or gvproxy == null) break :disk null;
            const to_make = f.named("RAVINE_BASE_DISK") orelse made_disk;
            break :disk if (isPath(to_make)) to_make else null;
        };

        var arguments: std.ArrayList([]const u8) = .empty;
        try arguments.appendSlice(f.arena, &.{ "--data", f.data, "--managed-by-app" });
        if (keychain_in_memory) try arguments.append(f.arena, "--keychain-in-memory");
        const uses_helper = helper != null and disk != null;
        if (uses_helper) {
            try arguments.appendSlice(f.arena, &.{ "--driver", "helper", "--helper", helper.?, "--base-disk", disk.? });
            for ([_]struct { []const u8, ?[]const u8 }{ .{ "--kernel", kernel }, .{ "--libkrun", libkrun }, .{ "--gvproxy", gvproxy } }) |given| {
                if (given[1]) |path| try arguments.appendSlice(f.arena, &.{ given[0], path });
            }
            if (isYes(f.named("RAVINE_ENGINE_LAUNCHD"))) try arguments.append(f.arena, "--launchd");
        }
        return .{
            .executable = executable,
            .arguments = arguments.items,
            .uses_helper = uses_helper,
            .log_path = if (log_path) |path| (if (isPath(path) and std.fs.path.isAbsolute(path) and !try f.isInData(path)) path else null) else null,
        };
    }

    /// What the environment holds under `key`, when that is not empty.
    fn named(f: Finder, key: []const u8) ?[]const u8 {
        return switch (f.env.get(key) orelse return null) {
            .string => |s| if (s.len > 0) s else null,
            .null, .bool, .integer, .float, .number_string, .array, .object => null,
        };
    }

    fn join(f: Finder, dir: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(f.arena, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name });
    }

    /// The first of `candidates` that `is` holds of.
    fn first(f: Finder, is: enum { is_there, runs }, candidates: []const ?[]const u8) error{OutOfMemory}!?[]const u8 {
        for (candidates) |candidate| {
            const path = candidate orelse continue;
            if (!isPath(path)) continue;
            const mode: c_uint = switch (is) {
                .is_there => std.c.F_OK,
                .runs => std.c.X_OK,
            };
            if (std.c.access(try f.arena.dupeSentinel(u8, path, 0), mode) == 0) return path;
        }
        return null;
    }

    /// Whether `path` lies in the data directory, which holds only what the engine puts there.
    fn isInData(f: Finder, path: []const u8) error{OutOfMemory}!bool {
        const data = try std.fs.path.resolvePosix(f.arena, &.{f.data});
        const rest = std.mem.cutPrefix(u8, try std.fs.path.resolvePosix(f.arena, &.{path}), data) orelse return false;
        return rest.len == 0 or rest[0] == '/' or std.mem.endsWith(u8, data, "/");
    }
};

/// Whether `path` is one: the engine would read a word that begins with `--` as a flag, and what comes after
/// a 0 is no part of the path opened.
fn isPath(path: []const u8) bool {
    return path.len > 0 and !std.mem.startsWith(u8, path, "--") and std.mem.indexOfScalar(u8, path, 0) == null;
}

fn isYes(value: ?[]const u8) bool {
    const word = std.mem.trim(u8, value orelse return false, &std.ascii.whitespace);
    for ([_][]const u8{ "1", "true", "yes", "on" }) |yes| if (std.ascii.eqlIgnoreCase(word, yes)) return true;
    return false;
}

/// What the engine has of the window's environment: the person's own, and what says where a computer's
/// files are. Not `RAVINE_DATA`, which `--data` says, nor what the window traces.
const inherited = [_][]const u8{
    "HOME",                         "PATH",                     "USER",                   "LOGNAME",       "TMPDIR",           "LANG",              "LC_ALL",                "TZ",
    // Where Git's own ignore file and settings are, which an import reads as Git does.
    "XDG_CONFIG_HOME",              "RAVINE_LIBKRUN",           "RAVINE_GVPROXY",         "RAVINE_KERNEL", "RAVINE_BASE_DISK", "RAVINE_HELPER_BIN", "RAVINE_ENGINE_LAUNCHD", "RAVINE_BASE_IMAGE_URL",
    "RAVINE_BASE_IMAGE_MIRROR_URL", "RAVINE_BASE_IMAGE_SHA256", "RAVINE_BASE_IMAGE_SIZE",
};

/// Starts the engine as `plan_json`, a `Plan`, says, with what it has of the environment `env_json`, in a
/// session of its own: it goes on after the program that started it, which is to wait for its end. It reads
/// nothing and says nothing, but for its errors, which go to `log_path`: a file private to the person, made
/// with its folder when it is not there, never through a link. They go nowhere when it cannot be had.
pub fn spawn(arena: std.mem.Allocator, plan_json: []const u8, log_path: ?[]const u8, env_json: []const u8) (error{ Damaged, OutOfMemory } || proc.SpawnError)!proc.Pid {
    const plan = try json.objectOf(arena, plan_json);
    const env = try json.objectOf(arena, env_json);
    const executable = try textZ(arena, try json.reqStr(plan, "executable"));
    const arguments = try line_places.arrayOf(plan, "arguments");
    const argv = try arena.allocSentinel(?[*:0]const u8, arguments.len + 1, null);
    argv[0] = executable;
    for (argv[1..], arguments) |*arg, v| arg.* = switch (v) {
        .string => |s| try textZ(arena, s),
        .null, .bool, .integer, .float, .number_string, .array, .object => return error.Damaged,
    };

    var pairs: std.ArrayList(?[*:0]const u8) = .empty;
    for (inherited) |key| {
        const value = switch (env.get(key) orelse continue) {
            .string => |s| s,
            .null, .bool, .integer, .float, .number_string, .array, .object => return error.Damaged,
        };
        if (value.len > 0) try pairs.append(arena, try textZ(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ key, value })));
    }

    const log = if (log_path) |path| try openLog(path) else null;
    defer if (log) |fd| sys.close(fd);
    return proc.spawn(.{
        .path = executable,
        .argv = argv,
        .env = try pairs.toOwnedSliceSentinel(arena, null),
        .stdin = .dev_null,
        .stdout = .dev_null,
        .stderr = if (log) |fd| .{ .fd = fd } else .dev_null,
        .new_session = true,
    });
}

fn textZ(arena: std.mem.Allocator, text: []const u8) error{ Damaged, OutOfMemory }![:0]const u8 {
    if (std.mem.indexOfScalar(u8, text, 0) != null) return error.Damaged;
    return arena.dupeSentinel(u8, text, 0);
}

/// The log at `path`, to be added to; null when it cannot be had, or is not the person's own.
fn openLog(path: []const u8) error{Damaged}!?sys.Fd {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.Damaged;
    if (!std.fs.path.isAbsolute(path)) return null;
    var buf: sys.PathBuf = undefined;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, at + 1, '/')) |end| : (at = end) {
        const folder = sys.pathZ(&buf, "{s}", .{path[0..end]}) catch return null;
        sys.mkdirPrivate(folder) catch |err| switch (err) {
            // The file is then not there to open.
            error.WriteFailed => {},
        };
    }
    const fd = sys.open(sys.pathZ(&buf, "{s}", .{path}) catch return null, .append_create) catch return null;
    const info = sys.fstat(fd) catch {
        sys.close(fd);
        return null;
    };
    if (info.uid == sys.geteuid()) return fd;
    sys.close(fd);
    return null;
}

/// Whether no engine runs on `data`: none holds its lock, or there is no such directory.
pub fn isLockFree(data: []const u8) bool {
    // With a `/` after its name, a link would be followed.
    const name = std.mem.trimEnd(u8, data, "/");
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return false;
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}", .{name}) catch return false;
    const fd = sys.openDir(path) catch |err| return switch (err) {
        error.NotFound => true,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => false,
    };
    // Closing it lets the lock go.
    defer sys.close(fd);
    return if (sys.lockExclusive(fd)) |_| true else |_| false;
}

fn optStr(o: ObjectMap, key: []const u8) error{Damaged}!?[]const u8 {
    return switch (o.get(key) orelse return null) {
        .null => null,
        .string => |s| s,
        .bool, .integer, .float, .number_string, .array, .object => error.Damaged,
    };
}

const testing = std.testing;

/// A folder that stands for a disk: the app's bundle, a data directory, and what the test puts in them.
const Disk = struct {
    dir: io.testdir.TestDir,
    arena: std.mem.Allocator,

    fn path(d: *const Disk, rel: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(d.arena, "{s}/{s}", .{ d.dir.path(), rel }, 0);
    }

    fn put(d: *const Disk, rel: []const u8, text: []const u8, mode: std.c.mode_t) !void {
        const at = try d.path(rel);
        var end = d.dir.path().len;
        while (std.mem.indexOfScalarPos(u8, at, end + 1, '/')) |next| : (end = next) try sys.mkdirPrivate(try d.arena.dupeSentinel(u8, at[0..next], 0));
        try io.testdir.writeFile(d.dir.path(), rel, text);
        try sys.chmod(at, mode);
    }

    /// The plan for the bundle's program, with the environment `env`, as JSON.
    fn plan(d: *const Disk, env: []const u8) !?Plan {
        const request = try std.fmt.allocPrint(d.arena, "{{\"data_dir\":\"{s}/data\",\"executable_dir\":\"{s}/App/Contents/MacOS\",\"environment\":{s},\"keychain_in_memory\":false,\"log_path\":\"{s}/log/engine.log\"}}", .{ d.dir.path(), d.dir.path(), env, d.dir.path() });
        return (try Resolved.of(d.arena, request)).plan;
    }

    /// Fails unless the plan's arguments are `want`, where `@` stands for the disk's folder.
    fn expectArguments(d: *const Disk, want: []const []const u8, found: ?Plan) !void {
        const got = found orelse return error.TestUnexpectedResult;
        try testing.expectEqual(want.len, got.arguments.len);
        for (want, got.arguments) |w, g| try testing.expectEqualStrings(try std.mem.replaceOwned(u8, d.arena, w, "@", d.dir.path()), g);
    }
};

const alone = [_][]const u8{ "--data", "@/data", "--managed-by-app" };
const with_helper = alone ++ [_][]const u8{ "--driver", "helper", "--helper", "@/App/Contents/MacOS/ravine-helper", "--base-disk", "@/data/base/disk.raw" };
const with_runtime = with_helper ++ [_][]const u8{
    "--kernel", "@/App/Contents/Resources/Image", "--libkrun", "@/App/Contents/Frameworks/libkrun.dylib", "--gvproxy", "@/App/Contents/MacOS/gvproxy",
};

test "the engine is the bundle's, with what a computer boots from: where the environment says, then the app's, then the data directory's" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var d: Disk = .{ .dir = try io.testdir.make(), .arena = state.allocator() };
    defer d.dir.remove();
    try testing.expectEqual(null, try d.plan("{}"));

    // The engine alone, then its helper with no disk nor what makes one: it runs no computer.
    try d.put("App/Contents/MacOS/ravine-engine", "", 0o600);
    try testing.expectEqual(null, try d.plan("{}"));
    try d.put("App/Contents/MacOS/ravine-engine", "", 0o700);
    try d.expectArguments(&alone, try d.plan("{}"));
    try d.put("App/Contents/MacOS/ravine-helper", "", 0o700);
    try d.put("App/Contents/Resources/Image", "", 0o600);
    try d.put("App/Contents/Frameworks/libkrun.dylib", "", 0o600);
    try d.expectArguments(&alone, try d.plan("{}"));
    // With all of it, the disk is made for the first computer.
    try d.put("App/Contents/MacOS/gvproxy", "", 0o700);
    try d.expectArguments(&with_runtime, try d.plan("{}"));
    try testing.expect((try d.plan("{}")).?.uses_helper);
    // The data directory's copies are used only for what the bundle lacks.
    for ([_][]const u8{ "disk.raw", "Image", "libkrun.dylib", "gvproxy" }) |name| {
        try d.put(try std.fmt.allocPrint(d.arena, "data/base/{s}", .{name}), "", 0o700);
    }
    try d.expectArguments(&with_runtime, try d.plan("{}"));
    try sys.unlink(try d.path("App/Contents/Resources/Image"));
    try d.expectArguments(&(with_helper ++ [_][]const u8{ "--kernel", "@/data/base/Image" } ++ with_runtime[with_helper.len + 2 ..].*), try d.plan("{}"));
    try d.put("dev/Image", "", 0o600);
    const env = try std.fmt.allocPrint(d.arena, "{{\"RAVINE_KERNEL\":\"{s}\",\"RAVINE_LIBKRUN\":\"--flag\",\"RAVINE_GVPROXY\":\"\",\"RAVINE_ENGINE_LAUNCHD\":\" Yes \"}}", .{try d.path("dev/Image")});
    try d.expectArguments(&(with_helper ++ [_][]const u8{ "--kernel", "@/dev/Image" } ++ with_runtime[with_helper.len + 2 ..].* ++ [_][]const u8{"--launchd"}), try d.plan(env));

    // The engine in a bundle of its own comes first, and the rest is still the app's.
    try d.put("App/Contents/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine", "", 0o700);
    try testing.expectEqualStrings(try d.path("App/Contents/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine"), (try d.plan("{}")).?.executable);
    try d.put("App/Contents/Resources/Image", "", 0o600);
    try d.expectArguments(&with_runtime, try d.plan("{}"));
}

test "no engine is planned when none is to be started, and its log is never in its data directory" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{ "1", "true", " YES\\n", "on" }) |yes| {
        const request = try std.fmt.allocPrint(arena, "{{\"data_dir\":\"/d\",\"executable_dir\":null,\"environment\":{{\"RAVINE_ENGINE_BIN\":\"/bin/sh\",\"RAVINE_NO_AUTOSTART_ENGINE\":\"{s}\"}},\"keychain_in_memory\":true}}", .{yes});
        try testing.expectEqual(null, (try Resolved.of(arena, request)).plan);
    }
    for ([_]struct { []const u8, []const u8, ?bool }{
        .{ "/d", "/l/engine.log", true },                            .{ "/d", "/d/engine.log", false },        .{ "/d/", "/x/../d/engine.log", false }, .{ "/d", "/data/engine.log", true },
        // What comes after a 0 is no part of the file opened.
        .{ "/d", "/d/engine.log\\u0000/../../l/engine.log", false }, .{ "/d", "/l/engine.log\\u0000", false }, .{ "/d", "l/engine.log", false },        .{ "/d", "", false },
        .{ "--keychain-in-memory", "", null },                       .{ "", "", null },
    }) |case| {
        const request = try std.fmt.allocPrint(arena, "{{\"data_dir\":\"{s}\",\"executable_dir\":null,\"environment\":{{\"RAVINE_ENGINE_BIN\":\"/bin/sh\",\"RAVINE_NO_AUTOSTART_ENGINE\":\"0\"}},\"keychain_in_memory\":true,\"log_path\":\"{s}\"}}", .{ case[0], case[1] });
        const plan = (try Resolved.of(arena, request)).plan;
        try testing.expectEqual(case[2] == null, plan == null);
        if (case[2]) |has_log| try testing.expectEqual(has_log, plan.?.log_path != null);
        if (plan) |p| try testing.expectEqualStrings("--keychain-in-memory", p.arguments[3]);
    }
    for ([_][]const u8{ "", "{}", "{\"data_dir\":\"/d\",\"environment\":{}}", "{\"data_dir\":\"/d\",\"environment\":[],\"keychain_in_memory\":false}" }) |bad| {
        try testing.expectError(error.Damaged, Resolved.of(arena, bad));
    }
}

/// Starts `script` as the engine, and waits for its end.
fn run(d: *const Disk, script: []const u8, log: ?[]const u8, env: []const u8) !void {
    try d.put("engine", try std.mem.concat(d.arena, u8, &.{ "#!/bin/sh\n", script }), 0o700);
    const plan = try std.fmt.allocPrint(d.arena, "{{\"executable\":\"{s}/engine\",\"arguments\":[\"--data\",\"a b\"]}}", .{d.dir.path()});
    try testing.expectEqual(proc.Ended{ .exited = 0 }, proc.wait(try spawn(d.arena, plan, log, env)));
}

test "the engine is given its arguments and what it has of the environment, and says its errors in a private log" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var d: Disk = .{ .dir = try io.testdir.make(), .arena = state.allocator() };
    defer d.dir.remove();
    const log = try d.path("logs/ravine/engine.log");
    try run(&d, "echo \"$1|$2\" >&2\necho out\n/usr/bin/env >&2\n", log, "{\"HOME\":\"/h\",\"RAVINE_KERNEL\":\"/k\",\"RAVINE_DATA\":\"/other\",\"RAVINE_TRACE\":\"full\",\"LANG\":\"\",\"XDG_CONFIG_HOME\":\"/x\",\"RAVINE_BASE_IMAGE_URL\":\"https://i\"}");
    try run(&d, "echo again >&2\n", log, "{}");
    const said = try sys.readFileAlloc(d.arena, log, 4096);
    try testing.expect(std.mem.startsWith(u8, said, "--data|a b\n") and std.mem.endsWith(u8, said, "again\n"));
    for ([_][]const u8{ "\nHOME=/h\n", "\nRAVINE_KERNEL=/k\n", "\nXDG_CONFIG_HOME=/x\n", "\nRAVINE_BASE_IMAGE_URL=https://i\n" }) |has| try testing.expect(std.mem.indexOf(u8, said, has) != null);
    for ([_][]const u8{ "RAVINE_DATA", "RAVINE_TRACE", "LANG=", "out\n" }) |hasnt| try testing.expect(std.mem.indexOf(u8, said, hasnt) == null);
    try testing.expectEqual(0o600, (try sys.stat(log)).mode & 0o777);
    try testing.expectEqual(0o700, (try sys.stat(try d.path("logs/ravine"))).mode & 0o777);

    // A link in the log's place is not followed, and the engine starts all the same.
    try d.put("mine", "kept", 0o600);
    try testing.expectEqual(0, std.c.symlink((try d.path("mine")).ptr, (try d.path("link.log")).ptr));
    try run(&d, "echo lost >&2\n", try d.path("link.log"), "{}");
    try testing.expectEqualStrings("kept", try sys.readFileAlloc(d.arena, try d.path("mine"), 64));

    try testing.expectError(error.ExecFailed, spawn(d.arena, "{\"executable\":\"/nonexistent/engine\",\"arguments\":[]}", null, "{}"));
    for ([_][2][]const u8{ .{ "{}", "{}" }, .{ "{\"executable\":\"/bin/sh\",\"arguments\":[1]}", "{}" }, .{ "{\"executable\":\"/bin/sh\",\"arguments\":[\"a\\u0000b\"]}", "{}" }, .{ "{\"executable\":\"/bin/sh\",\"arguments\":[]}", "[]" } }) |bad| {
        try testing.expectError(error.Damaged, spawn(d.arena, bad[0], null, bad[1]));
    }
    const cut = try std.mem.concat(d.arena, u8, &.{ try d.path("cut.log"), "\x00/../../elsewhere.log" });
    try testing.expectError(error.Damaged, spawn(d.arena, "{\"executable\":\"/usr/bin/true\",\"arguments\":[]}", cut, "{}"));
    try testing.expectError(error.NotFound, sys.stat(try d.path("cut.log")));
}

test "a data directory is free when no engine holds its lock, and one that is not there is" {
    var dir = try io.testdir.make();
    defer dir.remove();
    try testing.expect(isLockFree(dir.path()));
    try testing.expect(isLockFree("/nonexistent/ravine/data"));
    var buf: sys.PathBuf = undefined;
    const held = try sys.openDir(try sys.pathZ(&buf, "{s}", .{dir.path()}));
    try sys.lockExclusive(held);
    try testing.expect(!isLockFree(dir.path()));
    sys.close(held);
    try testing.expect(isLockFree(dir.path()));

    // The engine runs on no link, whatever comes after its name.
    var link_buf: sys.PathBuf = undefined;
    const link = try sys.pathZ(&link_buf, "{s}/link", .{dir.path()});
    try testing.expectEqual(0, std.c.symlink(dir.path(), link));
    for ([_][]const u8{ "", "/", "//" }) |after| {
        try testing.expect(!isLockFree(try sys.pathZ(&buf, "{s}{s}", .{ link, after })));
    }
    try testing.expect(isLockFree(try sys.pathZ(&buf, "{s}//", .{dir.path()})));
    for ([_][]const u8{ "", "/", "/nonexistent\x00/data" }) |none| try testing.expect(!isLockFree(none));
}
