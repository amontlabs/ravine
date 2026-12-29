//! `ravine-engine`: Ravine's engine as a program of its own (`engine-own-program`). It runs the core,
//! the server of its clients and the recorder, in one process, until it is told to stop.
//!
//! ```
//! ravine-engine [--data <dir>] [--keychain-in-memory | --keychain-file] [--managed-by-app]
//!             [--driver local|helper] [--helper <path>] [--base-disk <path>]
//!             [--libkrun <path>] [--gvproxy <path>] [--kernel <path>] [--launchd]
//!             [--systemd-scope]
//! ```
//!
//! The values of secrets are kept in the Mac's Keychain, and on a Linux host, which has none,
//! in an encrypted file of the data directory (`io.keychain.File`). `--keychain-in-memory` keeps
//! them in the engine's memory alone, lost when it stops: for tests, which never reach the
//! Keychain of the Mac they run on. `--keychain-file` keeps them on a Mac in the encrypted file
//! Linux uses: for a development engine, whose secrets outlive it and never reach the Keychain
//! either. On Linux it asks for what the engine does already. The two are refused together.
//!
//! `--driver` names what carries effects out: `local`, when it is not given, completes the
//! effects that change only the engine's own metadata and fails the others; `helper` runs every
//! computer under its own `ravine-helper` (`--helper`, required with it), each set up from the disk
//! `--base-disk` (required with it), with the libkrun, gvproxy and kernel the helper is given.
//! Helpers are started by the engine itself, unless `--launchd` makes each a launchd job, which
//! only a Mac has: the flag is refused anywhere else. On a Mac a helper outlives the engine either
//! way, and the engine started next takes it back. On Linux each helper runs in a scope of the
//! user's systemd whenever systemd gives the user one (`systemd-run --user --scope`), and then
//! outlives the engine as a launchd job does; where it gives none, each helper is the engine's own
//! child and ends with it. `--systemd-scope` asks for the scopes: with it, an engine whose user
//! gets none says so and does not start, and the flag is refused anywhere but on Linux. The helper
//! flags are refused with the local driver. Every flag that takes a value refuses another flag in
//! its place.
//!
//! On Linux the helper driver runs computers with KVM and forks their disks by sharing blocks:
//! an engine whose user cannot open `/dev/kvm`, or whose data directory is on a file system that
//! shares none, as ext4, says which and what puts it right, and does not start
//! (`drivers.linux_host`).
//!
//! The data directory is `--data`, else `$RAVINE_DATA`, else `~/Library/Application Support/Ravine`
//! on a Mac and `$XDG_DATA_HOME/ravine` or `~/.local/share/ravine` on Linux; a variable set to nothing
//! counts as not set (`io/default_data.zig`). SIGTERM and SIGINT stop
//! it cleanly. It exits 0 after a clean stop, and otherwise prints the named failure and exits 1.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");

const sys = io.sys;
const default_data = io.default_data;

var running: std.atomic.Value(?*loop.Engine) = .init(null);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    if (running.load(.acquire)) |e| e.requestStop();
}

fn say(comptime fmt: []const u8, args: anytype) void {
    // Room for a path of the longest kind and the words around it.
    var buf: [sys.path_max + 1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch |err| switch (err) {
        error.NoSpaceLeft => return,
    };
    sys.writeAll(std.c.STDERR_FILENO, text) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

/// The driver `--driver` names.
const DriverKind = enum { local, helper };

/// What the command line asks for.
const Args = union(enum) {
    /// Run, on the data directory given with `--data`, or on the default one when null; with
    /// the values of secrets in memory alone when `--keychain-in-memory` is given, and in an
    /// encrypted file of the data directory when `--keychain-file` is.
    run: Run,
    /// `--data` with nothing after it, or a flag in its directory's place.
    data_without_dir,
    /// Another flag that takes a value, with nothing after it or a flag in its place.
    missing_value: []const u8,
    /// `--driver` with a name it does not take.
    bad_driver: []const u8,
    /// `--driver helper` without a flag it needs.
    helper_needs: []const u8,
    /// A flag of the helper driver given with the local one.
    helper_only: []const u8,
    /// `--keychain-in-memory` and `--keychain-file`, which name two places for the same values.
    conflicting_keychain,
    /// An argument the program does not take.
    unknown: []const u8,
};

const Run = struct {
    data: ?[]const u8 = null,
    keychain_in_memory: bool = false,
    keychain_file: bool = false,
    managed_by_app: bool = false,
    driver: DriverKind = .local,
    helper: ?[]const u8 = null,
    base_disk: ?[]const u8 = null,
    libkrun: ?[]const u8 = null,
    gvproxy: ?[]const u8 = null,
    kernel: ?[]const u8 = null,
    launchd: bool = false,
    systemd_scope: bool = false,
};

/// The flags of the helper driver that take a path, and where each goes.
const path_flags = [_]struct { flag: []const u8, field: []const u8 }{
    .{ .flag = "--helper", .field = "helper" },
    .{ .flag = "--base-disk", .field = "base_disk" },
    .{ .flag = "--libkrun", .field = "libkrun" },
    .{ .flag = "--gvproxy", .field = "gvproxy" },
    .{ .flag = "--kernel", .field = "kernel" },
};

/// Reads the arguments after the program's name, from `it`, which has `next() ?[]const u8`.
fn parseArgs(it: anytype) Args {
    var run: Run = .{};
    // The helper driver's flags given, for a refusal with the local driver.
    var helper_flag: ?[]const u8 = null;
    next: while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--data")) {
            const dir = it.next() orelse return .data_without_dir;
            // A flag in the directory's place is a directory missing: taken as one, it would
            // drop the flag, as `--data --keychain-in-memory` would the Keychain in memory.
            if (std.mem.startsWith(u8, dir, "--")) return .data_without_dir;
            run.data = dir;
        } else if (std.mem.eql(u8, arg, "--keychain-in-memory")) {
            run.keychain_in_memory = true;
        } else if (std.mem.eql(u8, arg, "--keychain-file")) {
            run.keychain_file = true;
        } else if (std.mem.eql(u8, arg, "--managed-by-app")) {
            run.managed_by_app = true;
        } else if (std.mem.eql(u8, arg, "--driver")) {
            const name = it.next() orelse return .{ .missing_value = arg };
            if (std.mem.startsWith(u8, name, "--")) return .{ .missing_value = arg };
            run.driver = std.meta.stringToEnum(DriverKind, name) orelse return .{ .bad_driver = name };
        } else if (std.mem.eql(u8, arg, "--launchd")) {
            run.launchd = true;
            helper_flag = arg;
        } else if (std.mem.eql(u8, arg, "--systemd-scope")) {
            run.systemd_scope = true;
            helper_flag = arg;
        } else {
            inline for (path_flags) |p| {
                if (std.mem.eql(u8, arg, p.flag)) {
                    const path = it.next() orelse return .{ .missing_value = arg };
                    if (std.mem.startsWith(u8, path, "--")) return .{ .missing_value = arg };
                    @field(run, p.field) = path;
                    helper_flag = arg;
                    continue :next;
                }
            }
            return .{ .unknown = arg };
        }
    }
    if (run.keychain_in_memory and run.keychain_file) return .conflicting_keychain;
    switch (run.driver) {
        .local => if (helper_flag) |flag| return .{ .helper_only = flag },
        .helper => {
            if (run.helper == null) return .{ .helper_needs = "--helper" };
            if (run.base_disk == null) return .{ .helper_needs = "--base-disk" };
        },
    }
    return .{ .run = run };
}

const usage = "usage: ravine-engine [--data <dir>] [--keychain-in-memory | --keychain-file] [--managed-by-app] [--driver local|helper] [--helper <path>] [--base-disk <path>] [--libkrun <path>] [--gvproxy <path>] [--kernel <path>] [--launchd] [--systemd-scope]";

/// The `ravine` program beside `ravine-engine`, for the SSH entries' proxy: beside the program as the
/// system names it, whatever path it was started by, else beside `argv0` when that names it by an
/// absolute path; null when neither does.
fn ravineBeside(buf: *sys.PathBuf, argv0: []const u8) ?[]const u8 {
    var exe_buf: sys.PathBuf = undefined;
    const exe = selfPath(&exe_buf) orelse argv0;
    return ravineBesideOf(buf, exe);
}

/// The outer `Ravine.app/Contents` directory when `exe` is bundled inside `Ravine.app` (either
/// `Contents/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine` or legacy
/// `Contents/MacOS/ravine-engine`), else null.
fn appContentsDir(exe: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirname(exe) orelse return null;
    if (!std.fs.path.isAbsolute(dir)) return null;
    const nested = "/Contents/Helpers/RavineEngine.app/Contents/MacOS";
    if (std.mem.endsWith(u8, dir, nested)) {
        return dir[0 .. dir.len - "/Helpers/RavineEngine.app/Contents/MacOS".len];
    }
    if (std.mem.endsWith(u8, dir, "/Contents/MacOS")) {
        return std.fs.path.dirname(dir);
    }
    return null;
}

fn ravineBesideOf(buf: *sys.PathBuf, exe: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirname(exe) orelse return null;
    if (!std.fs.path.isAbsolute(dir)) return null;
    // Inside a macOS `.app` bundle, `Contents/MacOS/Ravine` is the Mac app binary (case-colliding
    // with `ravine` on default APFS), so the CLI lives at `Contents/Helpers/ravine`.
    if (appContentsDir(exe)) |contents| {
        return sys.pathZ(buf, "{s}/Helpers/ravine", .{contents}) catch null;
    }
    const p = sys.pathZ(buf, "{s}/ravine", .{dir}) catch return null;
    return p;
}

fn bundledKernelPathOf(buf: *sys.PathBuf, exe: []const u8) ?[:0]const u8 {
    const contents = appContentsDir(exe) orelse return null;
    return sys.pathZ(buf, "{s}/Resources/Image", .{contents}) catch null;
}

/// The bundled arm64 Linux kernel at `Ravine.app/Contents/Resources/Image`, or null when absent.
fn bundledKernel(buf: *sys.PathBuf, argv0: []const u8) ?[]const u8 {
    var exe_buf: sys.PathBuf = undefined;
    const exe = selfPath(&exe_buf) orelse argv0;
    const p = bundledKernelPathOf(buf, exe) orelse return null;
    _ = sys.stat(p) catch return null;
    return p;
}

const selfPath = sys.selfPath;

/// Whether this Linux host lacks what the helper driver needs to run computers from `dir`
/// (`drivers.linux_host`): said on standard error, by its name and with what puts it right.
fn refusedHost(dir: []const u8) bool {
    var dir_buf: sys.PathBuf = undefined;
    const dir_z = sys.pathZ(&dir_buf, "{s}", .{dir}) catch |err| switch (err) {
        // The engine names a path too long when it starts.
        error.NameTooLong => return false,
    };
    const problem = drivers.linux_host.check(dir_z, .{}) orelse return false;
    switch (problem) {
        .kvm_unavailable => say("ravine-engine: {s}: /dev/kvm is not there", .{problem.name()}),
        .kvm_not_permitted => say("ravine-engine: {s}: /dev/kvm is there, and this user cannot open it", .{problem.name()}),
        .store_shares_no_blocks => {
            // What the directory is on, when the system says.
            const on: io.xfs_store.Text = if (io.xfs_store.status(dir_z)) |s| s.type_name else |err| switch (err) {
                error.NotFound, error.Unavailable => .{},
            };
            const fs = if (on.len == 0) "a file system" else on.slice();
            say("ravine-engine: {s}: the data directory {s} is on {s}, which shares no blocks between a computer's disk and its forks", .{ problem.name(), dir, fs });
        },
        .store_not_checked => say("ravine-engine: {s}: the data directory {s} could not be asked whether it shares blocks", .{ problem.name(), dir }),
        .store_full => say("ravine-engine: {s}: the volume of the data directory {s} is full", .{ problem.name(), dir }),
    }
    say("ravine-engine: {s}", .{problem.remedy()});
    return true;
}

/// The system the engine runs on, as far as how helpers are started goes.
const Host = enum { mac, linux, other };

const host: Host = if (sys.is_darwin) .mac else switch (builtin.os.tag) {
    .linux => .linux,
    else => .other,
};

/// How the helper driver starts helpers, or why the engine does not start.
const Launch = union(enum) {
    mode: drivers.helper.LaunchMode,
    /// `--launchd` anywhere but on a Mac.
    launchd_off_mac,
    /// `--systemd-scope` anywhere but on Linux.
    scope_off_linux,
    /// `--systemd-scope` where the user's systemd gives no scope.
    scope_unavailable,
};

/// What the flags and the host come to. `scopes`: whether the user's systemd gives a scope
/// (`drivers.linux_host.scopes`), asked on Linux alone. Without a flag, Linux takes the scopes
/// when it has them and starts each helper itself when it has not.
fn launchOf(run: *const Run, on: Host, scopes: bool) Launch {
    if (run.launchd) switch (on) {
        .mac => {},
        .linux, .other => return .launchd_off_mac,
    };
    if (run.systemd_scope) switch (on) {
        .linux => {},
        .mac, .other => return .scope_off_linux,
    };
    if (run.launchd) return .{ .mode = .launchd };
    if (run.systemd_scope) return if (scopes) .{ .mode = .systemd_scope } else .scope_unavailable;
    return switch (on) {
        .linux => .{ .mode = if (scopes) .systemd_scope else .direct },
        .mac, .other => .{ .mode = .direct },
    };
}

const hardenProcess = sys.hardenProcess;

pub fn main(init: std.process.Init.Minimal) u8 {
    hardenProcess() catch |err| switch (err) {
        error.OpenFailed => {
            say("ravine-engine: standard input, output and error could not be opened", .{});
            return 1;
        },
        error.LimitFailed => {
            say("ravine-engine: core dumps could not be turned off", .{});
            return 1;
        },
    };
    var it = init.args.iterate();
    const argv0 = it.next() orelse "";
    const run = switch (parseArgs(&it)) {
        .run => |r| r,
        .data_without_dir => {
            say("ravine-engine: --data needs a directory", .{});
            return 2;
        },
        .missing_value => |flag| {
            say("ravine-engine: {s} needs a value", .{flag});
            return 2;
        },
        .bad_driver => |name| {
            say("ravine-engine: no driver {s}: --driver local or --driver helper", .{name});
            return 2;
        },
        .helper_needs => |flag| {
            say("ravine-engine: --driver helper needs {s}", .{flag});
            return 2;
        },
        .helper_only => |flag| {
            say("ravine-engine: {s} is for --driver helper", .{flag});
            return 2;
        },
        .conflicting_keychain => {
            say("ravine-engine: --keychain-file and --keychain-in-memory exclude each other: one keeps the values of secrets in the data directory, the other in memory alone", .{});
            return 2;
        },
        .unknown => |arg| {
            say("ravine-engine: unknown argument {s}\n" ++ usage, .{arg});
            return 2;
        },
    };
    const given = run.data;
    var data_buf: sys.PathBuf = undefined;
    const found = if (given) |d| d else default_data.defaultData(&data_buf, default_data.Env.process, sys.is_darwin) catch |err| switch (err) {
        error.NameTooLong => {
            say("ravine-engine: the default data directory's path is too long: give --data", .{});
            return 2;
        },
    };
    const dir = found orelse {
        say("ravine-engine: no data directory: give --data or set HOME", .{});
        return 2;
    };

    // Where systemd's programs find the user's systemd, and whether it gives a scope: asked
    // only where helpers could get one.
    var runtime_buf: sys.PathBuf = undefined;
    var runtime_dir: []const u8 = "";
    var scopes = false;
    if (host == .linux and run.driver == .helper and !run.launchd) {
        if (drivers.linux_host.runtimeDir(&runtime_buf, default_data.Env.process.get("XDG_RUNTIME_DIR"), sys.geteuid())) |found_dir| {
            runtime_dir = found_dir;
            scopes = drivers.linux_host.scopes(.{ .runtime_dir = found_dir });
        } else |err| switch (err) {
            // A place too long to name is none to ask.
            error.NoSpaceLeft => {},
        }
    }
    const launch_mode: drivers.helper.LaunchMode = switch (launchOf(&run, host, scopes)) {
        .mode => |m| m,
        .launchd_off_mac => {
            say("ravine-engine: --launchd is for a Mac: on Linux each helper gets a scope of the user's systemd (--systemd-scope), and elsewhere the engine starts each itself", .{});
            return 2;
        },
        .scope_off_linux => {
            say("ravine-engine: --systemd-scope is for Linux: on a Mac each helper is a launchd job (--launchd)", .{});
            return 2;
        },
        .scope_unavailable => {
            say("ravine-engine: scopes_unavailable: systemd gives this user no scope (systemd-run --user --scope, asked at {s})", .{runtime_dir});
            say("ravine-engine: start the engine from a session of the user's, or let the user's systemd run without one (sudo loginctl enable-linger \"$USER\"); without --systemd-scope the engine starts each helper itself, and they end with it", .{});
            return 1;
        },
    };
    if (builtin.os.tag == .linux and run.driver == .helper) {
        if (refusedHost(dir)) return 1;
        switch (launch_mode) {
            .systemd_scope => say("ravine-engine: each helper runs in a systemd scope of its own (ravine-helper-<folder>-<id>.scope) and outlives the engine", .{}),
            .direct => say("ravine-engine: systemd gives this user no scope: each helper is the engine's child and ends with it", .{}),
            .launchd => {},
        }
    }

    var local: drivers.LocalDriver = .{};
    const gpa = std.heap.c_allocator;
    var ravine_buf: sys.PathBuf = undefined;
    // The user's own SSH settings, read to tell whether they include Ravine's entries.
    var user_ssh_buf: sys.PathBuf = undefined;
    const user_ssh: ?[]const u8 = if (default_data.Env.process.get("HOME")) |home| sys.pathZ(&user_ssh_buf, "{s}/.ssh/config", .{home}) catch |err| switch (err) {
        error.NameTooLong => null,
    } else null;
    var bundled_kernel_buf: sys.PathBuf = undefined;
    const kernel_path: []const u8 = run.kernel orelse bundledKernel(&bundled_kernel_buf, argv0) orelse "";
    const helper: ?*drivers.HelperDriver = switch (run.driver) {
        .local => null,
        .helper => drivers.HelperDriver.init(gpa, .{
            .data_dir = dir,
            .helper_bin = run.helper orelse "",
            .base_disk_path = run.base_disk orelse "",
            .libkrun_path = run.libkrun orelse "",
            .gvproxy_path = run.gvproxy orelse "",
            .kernel_path = kernel_path,
            .auto_prepare_base_image = kernel_path.len > 0,
            .launch_mode = launch_mode,
            .runtime_dir = runtime_dir,
            .ravine_bin = ravineBeside(&ravine_buf, argv0) orelse "/usr/local/bin/ravine",
            .user_ssh_config = user_ssh,
        }) catch |err| switch (err) {
            error.OutOfMemory => {
                say("ravine-engine: out_of_memory", .{});
                return 1;
            },
        },
    };
    // The helper driver is freed after the engine, which lets it go first.
    defer if (helper) |h| h.deinit();
    const chosen = if (helper) |h| h.driver() else local.driver();
    // On a Linux host, and on a Mac asked for it, an encrypted file of the data directory stands
    // in for the Keychain.
    var vault: ?io.keychain.File = if ((builtin.os.tag == .linux or run.keychain_file) and !run.keychain_in_memory)
        io.keychain.File.init(gpa, dir, default_data.Env.process) catch |err| switch (err) {
            error.NameTooLong => {
                say("ravine-engine: name_too_long", .{});
                return 1;
            },
        }
    else
        null;
    defer if (vault) |*v| v.deinit();
    const vault_keychain: ?io.keychain.Keychain = if (vault) |*v| v.keychain() else null;
    // In memory: null, the engine's own Keychain in its memory.
    const kc: ?*const io.keychain.Keychain = if (run.keychain_in_memory) null else if (vault_keychain) |*k| k else &io.keychain.system;
    const engine = loop.Engine.start(gpa, .{ .data = dir, .driver = chosen, .keychain = kc, .managed_by_app = run.managed_by_app }) catch |err| {
        say("ravine-engine: {s}", .{failureName(err)});
        switch (err) {
            error.VersionUnsupported => if (loop.store_mod.newerFormat(&io.sys.real, dir)) |newer| {
                say("ravine-engine: a newer Ravine wrote this data ({t} format {d}, and this one reads up to {d}). Open it with that version or a later one.", .{ newer.what, newer.format, newer.reads() });
            },
            else => {},
        }
        // The vault says why it did not hand the values back.
        if (vault) |*v| switch (v.problem) {
            .none => {},
            else => |problem| say("ravine-engine: {s} ({s})", .{ problem.text(), v.keyPath() }),
        };
        return 1;
    };
    running.store(engine, .release);
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);

    say("ravine-engine: running, data at {s}", .{dir});
    const result = engine.run();
    act.handler = .{ .handler = std.posix.SIG.IGN };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
    running.store(null, .release);
    if (result) |_| {
        engine.deinit(.clean);
        return 0;
    } else |err| {
        say("ravine-engine: {s}", .{failureName(err)});
        engine.deinit(.crash);
        return 1;
    }
}

/// Every failure the engine stops with, at start or while it runs.
const Failure = loop.StartError || loop.RunError;

/// The named failure, as the protocol and the plan name it. Every failure has its name: one
/// added to the engine does not compile until it is named here.
fn failureName(err: Failure) []const u8 {
    return switch (err) {
        error.InsecurePermissions => "insecure_permissions",
        error.SocketPathTooLong => "socket_path_too_long",
        error.EngineAlreadyRunning => "engine_already_running",
        error.WriteFailed => "write_failed",
        error.ReadFailed => "read_failed",
        error.NameTooLong => "name_too_long",
        error.StateDamaged => "state_damaged",
        error.LogDamaged => "log_damaged",
        // A record that does not read on start: damage the recorder found.
        error.Damaged => "record_damaged",
        error.RecordAheadOfEngine => "record_ahead_of_engine",
        // A record whose files lost lines that the ring of events no longer holds.
        error.RecordLinesLost => "record_lines_lost",
        error.VersionUnsupported => "version_unsupported",
        error.CountersExhausted => "counters_exhausted",
        error.OutOfMemory => "out_of_memory",
        error.ClockFailed => "clock_failed",
        error.EntropyFailed => "entropy_failed",
        error.ListenFailed => "listen_failed",
        error.OpenFailed => "open_failed",
        error.WaitFailed => "wait_failed",
        error.Crashed => "crashed",
        // The data directory was moved or removed while the engine ran.
        error.DataDirectoryGone => "data_directory_gone",
        // The Keychain did not hand back the values of secrets: locked, which a later start may
        // pass, or refused.
        error.KeychainLocked => "keychain_locked",
        error.KeychainUnavailable => "keychain_unavailable",
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// The arguments of a test, as the process's iterator hands them out.
const ArgList = struct {
    args: []const []const u8,
    at: usize = 0,

    fn next(self: *ArgList) ?[]const u8 {
        if (self.at == self.args.len) return null;
        defer self.at += 1;
        return self.args[self.at];
    }
};

fn parsed(args: []const []const u8) Args {
    var list: ArgList = .{ .args = args };
    return parseArgs(&list);
}

test "the arguments: --data and its directory, nothing, a missing directory, an unknown one, the Keychain in memory" {
    try testing.expectEqualDeep(Args{ .run = .{} }, parsed(&.{}));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d" } }, parsed(&.{ "--data", "/d" }));
    // The last `--data` given wins.
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/e" } }, parsed(&.{ "--data", "/d", "--data", "/e" }));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d", .keychain_in_memory = true } }, parsed(&.{ "--keychain-in-memory", "--data", "/d" }));
    try testing.expectEqualDeep(Args{ .run = .{ .keychain_in_memory = true } }, parsed(&.{"--keychain-in-memory"}));
    try testing.expectEqualDeep(Args{ .run = .{ .managed_by_app = true } }, parsed(&.{"--managed-by-app"}));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d", .managed_by_app = true } }, parsed(&.{ "--managed-by-app", "--data", "/d" }));
    // A flag where the directory should be is no directory: refused, never taken as one, so
    // `--data --keychain-in-memory` cannot run on the Keychain of the Mac.
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--data", "--keychain-in-memory" }));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--data", "--data", "/d" }));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--keychain-in-memory", "--data", "--verbose" }));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{"--data"}));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--data", "/d", "--data" }));
    try testing.expectEqualDeep(Args{ .unknown = "--verbose" }, parsed(&.{"--verbose"}));
    try testing.expectEqualDeep(Args{ .unknown = "/d" }, parsed(&.{"/d"}));
    try testing.expectEqualDeep(Args{ .unknown = "-x" }, parsed(&.{ "--data", "/d", "-x" }));
}

test "the Keychain in a file: asked for by its flag, and refused with the Keychain in memory" {
    try testing.expectEqualDeep(Args{ .run = .{ .keychain_file = true } }, parsed(&.{"--keychain-file"}));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d", .keychain_file = true, .managed_by_app = true } }, parsed(&.{ "--keychain-file", "--managed-by-app", "--data", "/d" }));
    // Given twice, it asks for the same thing.
    try testing.expectEqualDeep(Args{ .run = .{ .keychain_file = true } }, parsed(&.{ "--keychain-file", "--keychain-file" }));
    // It is a flag of either driver.
    const helper = parsed(&.{ "--driver", "helper", "--helper", "/h", "--base-disk", "/b", "--keychain-file" });
    try testing.expect(helper.run.keychain_file and !helper.run.keychain_in_memory);
    // Neither one is on unless its own flag is given.
    try testing.expect(!parsed(&.{}).run.keychain_file);
    try testing.expect(!parsed(&.{"--keychain-in-memory"}).run.keychain_file);
    // Both at once are refused in either order, with either driver, and never one silently chosen.
    try testing.expectEqualDeep(Args.conflicting_keychain, parsed(&.{ "--keychain-file", "--keychain-in-memory" }));
    try testing.expectEqualDeep(Args.conflicting_keychain, parsed(&.{ "--keychain-in-memory", "--data", "/d", "--keychain-file" }));
    try testing.expectEqualDeep(Args.conflicting_keychain, parsed(&.{ "--driver", "helper", "--helper", "/h", "--base-disk", "/b", "--keychain-in-memory", "--keychain-file" }));
    // In the place of a directory it is a directory missing, as any flag is.
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--data", "--keychain-file" }));
    try testing.expectEqualDeep(Args{ .unknown = "--keychain-files" }, parsed(&.{"--keychain-files"}));
}

test "the driver: local when not given, the helper with its paths, and launchd only when asked" {
    try testing.expectEqualDeep(Args{ .run = .{ .driver = .local } }, parsed(&.{ "--driver", "local" }));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d", .keychain_in_memory = true } }, parsed(&.{ "--data", "/d", "--keychain-in-memory" }));
    try testing.expectEqualDeep(Args{ .run = .{
        .driver = .helper,
        .helper = "/b/ravine-helper",
        .base_disk = "/b/base.raw",
        .libkrun = "/b/libkrun.dylib",
        .gvproxy = "/b/gvproxy",
        .kernel = "/b/kernel",
        .data = "/d",
    } }, parsed(&.{ "--driver", "helper", "--helper", "/b/ravine-helper", "--base-disk", "/b/base.raw", "--libkrun", "/b/libkrun.dylib", "--gvproxy", "/b/gvproxy", "--kernel", "/b/kernel", "--data", "/d" }));
    // Started by the engine unless launchd is asked for.
    const direct = parsed(&.{ "--driver", "helper", "--helper", "/h", "--base-disk", "/b" });
    try testing.expect(!direct.run.launchd);
    const job = parsed(&.{ "--launchd", "--driver", "helper", "--helper", "/h", "--base-disk", "/b" });
    try testing.expect(job.run.launchd);
    // The flags may come in any order; the last of one flag wins.
    try testing.expectEqualStrings("/h2", parsed(&.{ "--helper", "/h1", "--base-disk", "/b", "--helper", "/h2", "--driver", "helper" }).run.helper.?);
    // Scopes are asked for by their own flag, a flag of the helper driver as `--launchd` is.
    try testing.expect(!direct.run.systemd_scope);
    const scoped = parsed(&.{ "--driver", "helper", "--helper", "/h", "--base-disk", "/b", "--systemd-scope" });
    try testing.expect(scoped.run.systemd_scope);
    try testing.expect(!scoped.run.launchd);
    try testing.expectEqualDeep(Args{ .helper_only = "--systemd-scope" }, parsed(&.{"--systemd-scope"}));
}

test "how helpers are started: launchd on a Mac when asked, a scope on Linux when systemd gives one, and the engine itself otherwise" {
    const plain: Run = .{ .driver = .helper };
    const job: Run = .{ .driver = .helper, .launchd = true };
    const scoped: Run = .{ .driver = .helper, .systemd_scope = true };
    const both: Run = .{ .driver = .helper, .launchd = true, .systemd_scope = true };
    const LaunchMode = drivers.helper.LaunchMode;

    // With no flag: Linux takes the scopes when it has them, and falls back to its own children
    // when it has not. A Mac starts its own unless asked, whatever is said of scopes.
    try testing.expectEqual(Launch{ .mode = LaunchMode.systemd_scope }, launchOf(&plain, .linux, true));
    try testing.expectEqual(Launch{ .mode = LaunchMode.direct }, launchOf(&plain, .linux, false));
    try testing.expectEqual(Launch{ .mode = LaunchMode.direct }, launchOf(&plain, .mac, false));
    try testing.expectEqual(Launch{ .mode = LaunchMode.direct }, launchOf(&plain, .mac, true));
    try testing.expectEqual(Launch{ .mode = LaunchMode.direct }, launchOf(&plain, .other, true));

    // Asked for, scopes are had or the engine does not start: never its own children in their
    // place, which would end with it.
    try testing.expectEqual(Launch{ .mode = LaunchMode.systemd_scope }, launchOf(&scoped, .linux, true));
    try testing.expectEqual(Launch.scope_unavailable, launchOf(&scoped, .linux, false));
    try testing.expectEqual(Launch.scope_off_linux, launchOf(&scoped, .mac, true));
    try testing.expectEqual(Launch.scope_off_linux, launchOf(&scoped, .other, true));

    // launchd is a Mac's alone, and stays refused on Linux whatever systemd gives.
    try testing.expectEqual(Launch{ .mode = LaunchMode.launchd }, launchOf(&job, .mac, false));
    try testing.expectEqual(Launch.launchd_off_mac, launchOf(&job, .linux, true));
    try testing.expectEqual(Launch.launchd_off_mac, launchOf(&job, .linux, false));
    try testing.expectEqual(Launch.launchd_off_mac, launchOf(&job, .other, false));

    // Both at once are one too many on any system.
    try testing.expectEqual(Launch.scope_off_linux, launchOf(&both, .mac, true));
    try testing.expectEqual(Launch.launchd_off_mac, launchOf(&both, .linux, true));
}

test "the driver's flags: a value missing, a flag in a value's place, a driver unknown, and what the helper needs" {
    for ([_][]const u8{ "--driver", "--helper", "--base-disk", "--libkrun", "--gvproxy", "--kernel" }) |flag| {
        // Nothing after it.
        try testing.expectEqualDeep(Args{ .missing_value = flag }, parsed(&.{flag}));
        // Another flag in its value's place is never taken as its value.
        try testing.expectEqualDeep(Args{ .missing_value = flag }, parsed(&.{ flag, "--keychain-in-memory" }));
        try testing.expectEqualDeep(Args{ .missing_value = flag }, parsed(&.{ flag, "--data", "/d" }));
    }
    try testing.expectEqualDeep(Args{ .bad_driver = "mock" }, parsed(&.{ "--driver", "mock" }));
    try testing.expectEqualDeep(Args{ .bad_driver = "Helper" }, parsed(&.{ "--driver", "Helper" }));
    try testing.expectEqualDeep(Args{ .bad_driver = "" }, parsed(&.{ "--driver", "" }));
    // The helper driver needs its program and the disk computers start from.
    try testing.expectEqualDeep(Args{ .helper_needs = "--helper" }, parsed(&.{ "--driver", "helper" }));
    try testing.expectEqualDeep(Args{ .helper_needs = "--helper" }, parsed(&.{ "--driver", "helper", "--base-disk", "/b" }));
    try testing.expectEqualDeep(Args{ .helper_needs = "--base-disk" }, parsed(&.{ "--driver", "helper", "--helper", "/h" }));
    // Its flags mean nothing to the local driver: refused, never ignored.
    try testing.expectEqualDeep(Args{ .helper_only = "--helper" }, parsed(&.{ "--helper", "/h" }));
    try testing.expectEqualDeep(Args{ .helper_only = "--launchd" }, parsed(&.{ "--driver", "local", "--launchd" }));
    try testing.expectEqualDeep(Args{ .helper_only = "--kernel" }, parsed(&.{ "--kernel", "/k", "--data", "/d" }));
    // `--data` keeps its own refusal.
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--driver", "helper", "--data", "--helper" }));
    try testing.expectEqualDeep(Args{ .unknown = "--helpers" }, parsed(&.{"--helpers"}));
}

test "the ravine program is looked for beside the engine as the system names it, or its absolute argv0" {
    var buf: sys.PathBuf = undefined;
    try testing.expectEqualStrings("/a/bin/ravine", ravineBesideOf(&buf, "/a/bin/ravine-engine").?);
    try testing.expectEqualStrings(
        "/Applications/Ravine.app/Contents/Helpers/ravine",
        ravineBesideOf(&buf, "/Applications/Ravine.app/Contents/MacOS/ravine-engine").?,
    );
    try testing.expectEqualStrings(
        "/Applications/Ravine.app/Contents/Helpers/ravine",
        ravineBesideOf(&buf, "/Applications/Ravine.app/Contents/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine").?,
    );
    try testing.expectEqualStrings(
        "/Applications/Ravine.app/Contents/Resources/Image",
        bundledKernelPathOf(&buf, "/Applications/Ravine.app/Contents/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine").?,
    );
    try testing.expectEqualStrings(
        "/Applications/Ravine.app/Contents/Resources/Image",
        bundledKernelPathOf(&buf, "/Applications/Ravine.app/Contents/MacOS/ravine-engine").?,
    );
    try testing.expect(bundledKernelPathOf(&buf, "/a/bin/ravine-engine") == null);
    try testing.expect(ravineBesideOf(&buf, "ravine-engine") == null);
    try testing.expect(ravineBesideOf(&buf, "bin/ravine-engine") == null);
    // Started through `$PATH`, by its name alone: the program's own path still names its folder.
    var exe_buf: sys.PathBuf = undefined;
    const exe = selfPath(&exe_buf).?;
    try testing.expect(std.fs.path.isAbsolute(exe));
    var want_buf: sys.PathBuf = undefined;
    const want = try sys.pathZ(&want_buf, "{s}/ravine", .{std.fs.path.dirname(exe).?});
    try testing.expectEqualStrings(want, ravineBeside(&buf, "ravine-engine").?);
}

test "the engine's process can write no core file, nor raise its limit to write one" {
    try hardenProcess();
    var limit: std.c.rlimit = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.getrlimit(.CORE, &limit));
    if (limit.cur != 0 or limit.max != 0) {
        std.debug.print("a core file of up to {d} bytes, and a limit raised up to {d}\n", .{ limit.cur, limit.max });
        return error.TestUnexpectedResult;
    }
    // On Linux a core pattern that pipes the core to a program ignores the limit: the process
    // must not be dumpable.
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const dumpable = linux.prctl(@backingInt(linux.PR.GET_DUMPABLE), 0, 0, 0, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(dumpable));
        if (dumpable != 0) {
            std.debug.print("the process is dumpable: {d}\n", .{dumpable});
            return error.TestUnexpectedResult;
        }
    }
}

/// What a child process told with its exit status, after `fork`.
fn exitOf(pid: std.c.pid_t) !u8 {
    var status: c_int = 0;
    try testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    const st: u32 = @bitCast(status);
    try testing.expect(std.c.W.IFEXITED(st));
    return std.c.W.EXITSTATUS(st);
}

test "a file the engine opens never takes descriptor 0, 1 or 2, though it started with them closed" {
    // The engine's first files, its lock and its log, are regular files in a directory of its
    // own: so is the file each child opens here.
    var bytes: [8]u8 = undefined;
    try sys.randomBytes(&bytes);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-fds-{x}", .{std.mem.readInt(u64, &bytes, .little)});
    try sys.mkdirPrivate(dir);
    defer sys.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => @panic("the test directory cannot be removed"),
    };
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/lock", .{dir});
    defer sys.unlink(file) catch |err| switch (err) {
        error.WriteFailed => @panic("the test file cannot be removed"),
    };
    const fd_none = sys.open(file, .read_write_create) catch |err| return err;
    sys.close(fd_none);

    // Each standard descriptor closed alone, two, all three, and none. A child exits with the
    // number its file took, or with 100 and up for what went wrong first.
    const cases = [_][]const sys.Fd{ &.{}, &.{0}, &.{1}, &.{2}, &.{ 1, 2 }, &.{ 0, 1, 2 } };
    for (cases) |closed| {
        const pid = std.c.fork();
        try testing.expect(pid >= 0);
        if (pid == 0) {
            // With nothing closed, the file must take the number it takes before any hardening:
            // a descriptor opened for nothing would push it up.
            var before: sys.Fd = -1;
            if (closed.len == 0) {
                before = sys.open(file, .read) catch std.c._exit(110);
                sys.close(before);
            }
            for (closed) |fd| _ = std.c.close(fd);
            hardenProcess() catch |err| switch (err) {
                error.OpenFailed => std.c._exit(100),
                error.LimitFailed => std.c._exit(101),
            };
            for ([_]sys.Fd{ 0, 1, 2 }) |fd| if (!sys.isOpen(fd)) std.c._exit(102);
            const fd = sys.open(file, .read) catch |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => std.c._exit(103),
            };
            if (closed.len == 0 and fd != before) std.c._exit(104);
            std.c._exit(@intCast(@min(fd, 99)));
        }
        const got = try exitOf(pid);
        if (got <= std.c.STDERR_FILENO or got >= 100) {
            std.debug.print("closed {any}: the engine's first file took descriptor {d} (100 and up: what failed first): what it says on standard error is written into it\n", .{ closed, got });
            return error.TestUnexpectedResult;
        }
    }

    // `/dev/null` cannot be opened, as when the process may open no more files: the program is
    // told, and stops, rather than run with a standard descriptor closed.
    const pid = std.c.fork();
    try testing.expect(pid >= 0);
    if (pid == 0) {
        _ = std.c.close(std.c.STDOUT_FILENO);
        _ = std.c.close(std.c.STDERR_FILENO);
        var limit: std.c.rlimit = undefined;
        if (std.c.getrlimit(.NOFILE, &limit) != 0) std.c._exit(110);
        limit.cur = 1;
        if (std.c.setrlimit(.NOFILE, &limit) != 0) std.c._exit(111);
        hardenProcess() catch |err| switch (err) {
            error.OpenFailed => std.c._exit(0),
            error.LimitFailed => std.c._exit(101),
        };
        std.c._exit(@intFromBool(sys.isOpen(std.c.STDOUT_FILENO)) + 1);
    }
    const got = try exitOf(pid);
    if (got != 0) {
        std.debug.print("with no descriptor left to open, hardening ended with {d}, not OpenFailed\n", .{got});
        return error.TestUnexpectedResult;
    }
}

test "every failure the engine stops with has a name of its own" {
    const errors = @typeInfo(Failure).error_set.error_names.?;
    var names: [errors.len][]const u8 = undefined;
    inline for (errors, 0..) |e, i| {
        const name = failureName(@field(Failure, e));
        names[i] = name;
        try testing.expect(name.len > 0);
        for (name) |ch| try testing.expect(std.ascii.isLower(ch) or ch == '_');
        for (names[0..i]) |other| {
            if (std.mem.eql(u8, other, name)) {
                std.debug.print("two failures are named {s}\n", .{name});
                return error.TestUnexpectedResult;
            }
        }
    }
    try testing.expectEqualStrings("wait_failed", failureName(error.WaitFailed));
    try testing.expectEqualStrings("clock_failed", failureName(error.ClockFailed));
    try testing.expectEqualStrings("record_damaged", failureName(error.Damaged));
}
