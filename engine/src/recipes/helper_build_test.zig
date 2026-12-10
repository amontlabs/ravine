//! The build computer as a helper runs one (`helper_build.zig`), with a shell script started in
//! `ravine-helper`'s place: the folder, the lease and the arguments it is started with, what of
//! the engine's environment reaches it, where its disk goes and comes back to, and what is left
//! when it fails, when the script cannot be put in the computer, and when it is ended.
//!
//! Only a Mac starts a helper (`helper_daemon.spawn`): elsewhere a start is refused, and that
//! is what is checked there. No `ravine-helper` and no guest run here.

const std = @import("std");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const helper_build = @import("helper_build.zig");
const builder = @import("builder.zig");
const nix = @import("nix.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;
const sys = io.sys;
const lease = helper_daemon.lease;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// What stands in for `ravine-helper run --computer <hex16> --data <dir> ...`: it copies its
/// lease, its environment and its arguments to where the test reads them, and appends to the
/// disk it was given, as a build would write to it.
const helper_ok =
    \\#!/bin/sh
    \\dir="$5/computers/c-$3"
    \\cp "$dir/lease" "$5/lease.copy" || exit 4
    \\env > "$5/env.txt"
    \\printf '%s\n' "$*" > "$5/args.txt"
    \\[ -f "$dir/disk.raw" ] || exit 3
    \\printf 'built' >> "$dir/disk.raw"
    \\echo "hello from the helper"
    \\exit 0
    \\
;

/// A helper whose computer fails.
const helper_fails =
    \\#!/bin/sh
    \\echo "the machine did not boot" >&2
    \\exit 7
    \\
;

/// A helper whose computer never powers off.
const helper_hangs =
    \\#!/bin/sh
    \\exec sleep 600
    \\
;

const Delivered = struct {
    count: u32 = 0,
    computer: u64 = 0,
    fails: bool = false,
    /// Whether the folder held the lease and the disk when the script was to be delivered.
    folder_ready: bool = false,
    data_dir: []const u8 = "",

    fn deliver(d: *Delivered) helper_build.Deliver {
        return .{ .ctx = d, .start_fn = start };
    }

    fn start(ctx: *anyopaque, computer: u64, launch: *const builder.BuildLaunch) error{DeliverFailed}!void {
        const d: *Delivered = @ptrCast(@alignCast(ctx));
        d.count += 1;
        d.computer = computer;
        var name_buf: [18]u8 = undefined;
        var buf: sys.PathBuf = undefined;
        const folder = lease.folderName(&name_buf, computer);
        const has_lease = if (sys.pathZ(&buf, "{s}/computers/{s}/lease", .{ d.data_dir, folder })) |p| fixtures.exists(p) else |_| false;
        const has_disk = if (sys.pathZ(&buf, "{s}/computers/{s}/disk.raw", .{ d.data_dir, folder })) |p| fixtures.exists(p) else |_| false;
        d.folder_ready = has_lease and has_disk and launch.script.len != 0;
        if (d.fails) return error.DeliverFailed;
    }
};

const Setup = struct {
    tmp: fixtures.TmpDir,
    data_buf: sys.PathBuf = undefined,
    data_len: usize = 0,
    helper_buf: sys.PathBuf = undefined,
    helper_len: usize = 0,
    disk_buf: sys.PathBuf = undefined,
    disk_len: usize = 0,
    log_buf: sys.PathBuf = undefined,
    log_len: usize = 0,
    hash: [nix.hash_hex_len]u8 = fixtures.sha_a.*,

    fn init(helper_script: []const u8) !Setup {
        var s: Setup = .{ .tmp = try fixtures.TmpDir.init() };
        errdefer s.tmp.deinit();
        s.data_len = (try sys.pathZ(&s.data_buf, "{s}/build", .{s.tmp.path()})).len;
        const helper_path = try sys.pathZ(&s.helper_buf, "{s}/ravine-helper", .{s.tmp.path()});
        s.helper_len = helper_path.len;
        try fixtures.writeFile(helper_path, helper_script);
        try sys.chmod(helper_path, 0o700);
        const disk_path = try sys.pathZ(&s.disk_buf, "{s}/disk.raw.tmp", .{s.tmp.path()});
        s.disk_len = disk_path.len;
        try fixtures.writeFile(disk_path, "a disk");
        s.log_len = (try sys.pathZ(&s.log_buf, "{s}/build.log", .{s.tmp.path()})).len;
        return s;
    }

    fn deinit(s: *Setup) void {
        s.tmp.deinit();
    }

    fn dataDir(s: *const Setup) [:0]const u8 {
        return s.data_buf[0..s.data_len :0];
    }
    fn helper(s: *const Setup) [:0]const u8 {
        return s.helper_buf[0..s.helper_len :0];
    }
    fn disk(s: *const Setup) [:0]const u8 {
        return s.disk_buf[0..s.disk_len :0];
    }
    fn log(s: *const Setup) [:0]const u8 {
        return s.log_buf[0..s.log_len :0];
    }

    fn launch(s: *const Setup, hosts: []const []const u8) builder.BuildLaunch {
        return .{
            .disk_path = s.disk(),
            .script = "#!/bin/sh\necho the build script\n",
            .script_path = s.log(),
            .allow_hosts = hosts,
            .arch = .arm64,
            .content_hash = &s.hash,
            .cpus = 2,
            .mem_mib = 2048,
            .log_path = s.log(),
        };
    }

    /// How many build computers have a folder.
    fn folders(s: *const Setup) !usize {
        var buf: sys.PathBuf = undefined;
        const names = sys.listDir(gpa, try sys.pathZ(&buf, "{s}/computers", .{s.dataDir()})) catch |err| switch (err) {
            error.NotFound => return 0,
            else => return err,
        };
        defer sys.freeNames(gpa, names);
        return names.len;
    }

    fn read(s: *const Setup, name: []const u8) ![]u8 {
        var buf: sys.PathBuf = undefined;
        return fixtures.readFile(try sys.pathZ(&buf, "{s}/{s}", .{ s.dataDir(), name }));
    }
};

/// Polls `child` until its computer has ended, for ten seconds at most.
fn waitFor(child: builder.BuildChild) !builder.ChildStatus {
    for (0..2000) |_| {
        switch (child.poll()) {
            .running => sys.sleepMs(5),
            .exited_ok => return .exited_ok,
            .exited_failed => return .exited_failed,
        }
    }
    return error.TestUnexpectedResult;
}

const build_hosts = [_][]const u8{ "releases.nixos.org", "cache.nixos.org", "github.com" };

test "a build computer is a helper with a lease limited to the build's hosts, no secret, and none of the engine's environment" {
    var setup = try Setup.init(helper_ok);
    defer setup.deinit();
    // What the engine's own environment may hold.
    try testing.expectEqual(@as(c_int, 0), setenv("RAVINE_RECIPES_TEST_SECRET", "hunter2-not-for-a-build", 1));
    try testing.expectEqual(@as(c_int, 0), setenv("GITHUB_TOKEN", "ghp_not-for-a-build", 1));

    var delivered: Delivered = .{ .data_dir = setup.dataDir() };
    var runner: helper_build.HelperBuildRunner = .{ .cfg = .{
        .build_data_dir = setup.dataDir(),
        .helper_bin = setup.helper(),
        .deliver = delivered.deliver(),
    } };
    const launch = setup.launch(&build_hosts);

    if (!sys.is_darwin) {
        // No helper is started off a Mac: the start is refused, and the disk stays where the
        // builder removes it.
        try testing.expectError(error.RunnerFailed, runner.runner().spawn(&launch));
        try testing.expect(fixtures.exists(setup.disk()));
        try testing.expectEqual(@as(usize, 0), try setup.folders());
        try testing.expectEqual(@as(u32, 0), delivered.count);
        return;
    }

    const child = try runner.runner().spawn(&launch);
    try testing.expectEqual(builder.ChildStatus.exited_ok, try waitFor(child));
    // Asked again, it says the same.
    try testing.expectEqual(builder.ChildStatus.exited_ok, child.poll());

    // The script was handed over once, when the folder held the lease and the disk.
    try testing.expectEqual(@as(u32, 1), delivered.count);
    try testing.expect(delivered.folder_ready);

    // The helper was started as `ravine-helper run` for that computer, in the build's own data
    // directory, with the launch's CPUs and memory.
    var hex: [16]u8 = undefined;
    lease.hex16(&hex, delivered.computer);
    const args = try setup.read("args.txt");
    defer gpa.free(args);
    var want_buf: [2 * sys.path_max]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "run --computer {s} --data {s} --generation 1 --cpus 2 --mem 2048\n", .{ &hex, setup.dataDir() }), args);

    // Its lease: this helper may run it, limited to the build's hosts, with no secret.
    const lease_bytes = try setup.read("lease.copy");
    defer gpa.free(lease_bytes);
    const held = try lease.decode(lease_bytes);
    try testing.expectEqual(delivered.computer, held.computer);
    try testing.expect(held.names(delivered.computer, 1));
    try testing.expectEqual(lease.Mode.limited, held.policy.mode);
    try testing.expectEqual(build_hosts.len, @as(usize, held.policy.hosts.len));
    for (build_hosts, 0..) |host, i| try testing.expectEqualStrings(host, held.policy.hosts.get(i));
    try testing.expectEqual(@as(u8, 0), held.secret_count);
    try testing.expectEqual(@as(usize, 0), @as(usize, held.policy.read_hosts.len));
    try testing.expectEqual(@as(usize, 0), held.policy.rules.slice().len);
    try testing.expectEqual(@as(usize, 0), held.policy.services.slice().len);
    try testing.expect(!held.policy.ask_unlisted);

    // Nothing the engine was given is in its environment.
    const env = try setup.read("env.txt");
    defer gpa.free(env);
    for ([_][]const u8{ "RAVINE_RECIPES_TEST_SECRET", "hunter2", "GITHUB_TOKEN", "ghp_", "HOME=", "USER=", "SSH_AUTH_SOCK" }) |refused| {
        if (std.mem.indexOf(u8, env, refused) != null) {
            std.debug.print("the helper's environment holds {s}:\n{s}\n", .{ refused, env });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.indexOf(u8, env, "PATH=/usr/bin:/bin:/usr/sbin:/sbin\n") != null);

    // The disk the build wrote to is back where the builder checks it, the computer's folder is
    // gone, and what the helper printed is in the build's log.
    const disk = try fixtures.readFile(setup.disk());
    defer gpa.free(disk);
    try testing.expectEqualStrings("a diskbuilt", disk);
    try testing.expectEqual(@as(usize, 0), try setup.folders());
    const log = try fixtures.readFile(setup.log());
    defer gpa.free(log);
    try testing.expectEqualStrings("hello from the helper\n", log);
}

test "the helper is told where libkrun, gvproxy and the kernel are when the driver knows" {
    var setup = try Setup.init(helper_ok);
    defer setup.deinit();
    var delivered: Delivered = .{ .data_dir = setup.dataDir() };
    var runner: helper_build.HelperBuildRunner = .{ .cfg = .{
        .build_data_dir = setup.dataDir(),
        .helper_bin = setup.helper(),
        .libkrun_path = "/opt/ravine/libkrun.dylib",
        .gvproxy_path = "/opt/ravine/gvproxy",
        .kernel_path = "/opt/ravine/Image",
        .deliver = delivered.deliver(),
    } };
    const launch = setup.launch(&build_hosts);
    if (!sys.is_darwin) {
        try testing.expectError(error.RunnerFailed, runner.runner().spawn(&launch));
        return;
    }
    const child = try runner.runner().spawn(&launch);
    try testing.expectEqual(builder.ChildStatus.exited_ok, try waitFor(child));
    const args = try setup.read("args.txt");
    defer gpa.free(args);
    try testing.expect(std.mem.endsWith(u8, args, " --cpus 2 --mem 2048 --libkrun /opt/ravine/libkrun.dylib --gvproxy /opt/ravine/gvproxy --kernel /opt/ravine/Image\n"));

    // The same runner builds again, in a computer of another id.
    const first = delivered.computer;
    try fixtures.writeFile(setup.disk(), "a disk");
    const again = try runner.runner().spawn(&launch);
    try testing.expectEqual(builder.ChildStatus.exited_ok, try waitFor(again));
    try testing.expect(first != delivered.computer);
    try testing.expectEqual(@as(usize, 0), try setup.folders());
}

test "a host a lease does not hold starts no helper" {
    var setup = try Setup.init(helper_ok);
    defer setup.deinit();
    var delivered: Delivered = .{ .data_dir = setup.dataDir() };
    var runner: helper_build.HelperBuildRunner = .{ .cfg = .{
        .build_data_dir = setup.dataDir(),
        .helper_bin = setup.helper(),
        .deliver = delivered.deliver(),
    } };
    const launch = setup.launch(&.{ "cache.nixos.org", "Not A Host" });
    try testing.expectError(error.RunnerFailed, runner.runner().spawn(&launch));
    try testing.expectEqual(@as(u32, 0), delivered.count);
    try testing.expectEqual(@as(usize, 0), try setup.folders());
    const disk = try fixtures.readFile(setup.disk());
    defer gpa.free(disk);
    try testing.expectEqualStrings("a disk", disk);
    var buf: sys.PathBuf = undefined;
    try testing.expect(!fixtures.exists(try sys.pathZ(&buf, "{s}/args.txt", .{setup.dataDir()})));
}

test "a helper that fails, cannot be handed the script, or is ended leaves no folder and no disk" {
    if (!sys.is_darwin) {
        // Off a Mac no helper starts at all: the first test of this file holds that.
        var setup = try Setup.init(helper_fails);
        defer setup.deinit();
        var delivered: Delivered = .{ .data_dir = setup.dataDir() };
        var runner: helper_build.HelperBuildRunner = .{ .cfg = .{ .build_data_dir = setup.dataDir(), .helper_bin = setup.helper(), .deliver = delivered.deliver() } };
        const launch = setup.launch(&build_hosts);
        try testing.expectError(error.RunnerFailed, runner.runner().spawn(&launch));
        return;
    }

    // The computer fails: the helper ends with a failure, which its log holds.
    {
        var setup = try Setup.init(helper_fails);
        defer setup.deinit();
        var delivered: Delivered = .{ .data_dir = setup.dataDir() };
        var runner: helper_build.HelperBuildRunner = .{ .cfg = .{ .build_data_dir = setup.dataDir(), .helper_bin = setup.helper(), .deliver = delivered.deliver() } };
        const launch = setup.launch(&build_hosts);
        const child = try runner.runner().spawn(&launch);
        try testing.expectEqual(builder.ChildStatus.exited_failed, try waitFor(child));
        try testing.expectEqual(@as(usize, 0), try setup.folders());
        try testing.expect(!fixtures.exists(setup.disk()));
        const log = try fixtures.readFile(setup.log());
        defer gpa.free(log);
        try testing.expectEqualStrings("the machine did not boot\n", log);
    }
    // The script cannot be put in the computer: the helper is ended, and the start fails.
    {
        var setup = try Setup.init(helper_hangs);
        defer setup.deinit();
        var delivered: Delivered = .{ .data_dir = setup.dataDir(), .fails = true };
        var runner: helper_build.HelperBuildRunner = .{ .cfg = .{ .build_data_dir = setup.dataDir(), .helper_bin = setup.helper(), .deliver = delivered.deliver() } };
        const launch = setup.launch(&build_hosts);
        try testing.expectError(error.RunnerFailed, runner.runner().spawn(&launch));
        try testing.expectEqual(@as(u32, 1), delivered.count);
        try testing.expectEqual(@as(usize, 0), try setup.folders());
        try testing.expect(!fixtures.exists(setup.disk()));
    }
    // The build is called off: the helper is ended at once, and waited for.
    {
        var setup = try Setup.init(helper_hangs);
        defer setup.deinit();
        var delivered: Delivered = .{ .data_dir = setup.dataDir() };
        var runner: helper_build.HelperBuildRunner = .{ .cfg = .{ .build_data_dir = setup.dataDir(), .helper_bin = setup.helper(), .deliver = delivered.deliver() } };
        const launch = setup.launch(&build_hosts);
        const child = try runner.runner().spawn(&launch);
        try testing.expectEqual(builder.ChildStatus.running, child.poll());
        // A second build is not started while the first runs.
        try testing.expectError(error.RunnerFailed, runner.runner().spawn(&launch));
        child.killAndWait();
        try testing.expectEqual(builder.ChildStatus.exited_failed, child.poll());
        try testing.expectEqual(@as(usize, 0), try setup.folders());
        try testing.expect(!fixtures.exists(setup.disk()));
    }
    // A program that is not there starts nothing, and the disk stays for the builder to remove.
    {
        var setup = try Setup.init(helper_ok);
        defer setup.deinit();
        var delivered: Delivered = .{ .data_dir = setup.dataDir() };
        var runner: helper_build.HelperBuildRunner = .{ .cfg = .{ .build_data_dir = setup.dataDir(), .helper_bin = "/nonexistent/ravine-helper", .deliver = delivered.deliver() } };
        const launch = setup.launch(&build_hosts);
        try testing.expectError(error.RunnerFailed, runner.runner().spawn(&launch));
        try testing.expectEqual(@as(u32, 0), delivered.count);
        try testing.expectEqual(@as(usize, 0), try setup.folders());
        try testing.expect(fixtures.exists(setup.disk()));
    }
}
