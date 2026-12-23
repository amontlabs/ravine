//! The build computer as a helper runs one (`helper_build.zig`), with a shell script started in
//! `ravine-helper`'s place: the folder, the lease and the arguments it is started with, what of
//! the engine's environment reaches it, where its disk goes and comes back to, and what is left
//! when it fails, when the script cannot be put in the computer, and when it is ended.
//!
//! A Mac and Linux start a helper (`helper_daemon.spawn`): elsewhere a start is refused, and
//! that is what is checked there. No `ravine-helper` and no guest run here.
//!
//! The script's way into the computer (`SshDeliver`) is held to its command line, word for
//! word, and run against a shell script started in ssh's place: what it is handed, what of
//! this process's environment reaches it, and what is left and said when the computer does not
//! answer, refuses the script, or the base system's keys are not there.

const std = @import("std");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const ssh = @import("ssh");
const helper_build = @import("helper_build.zig");
const builder = @import("builder.zig");
const nix = @import("nix.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;
const sys = io.sys;
const lease = helper_daemon.lease;

/// Whether `helper_daemon.spawn` starts a helper on this system: a Mac and Linux.
const spawns_helpers = sys.is_darwin or switch (@import("builtin").os.tag) {
    .linux => true,
    else => false,
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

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

/// Helpers that write the computer's console where `ravine-helper` does, and say a word of their
/// own: one whose script fails and powers the computer off, and one that never powers off.
const helper_console =
    \\#!/bin/sh
    \\dir="$5/computers/c-$3"
    \\echo "the helper's own word"
    \\printf 'booting\nravine-recipe: failed at stage nix-build (exit 1)\n' > "$dir/console.log"
    \\
;
const helper_console_hangs = helper_console ++
    \\: > "$5/written"
    \\exec sleep 600
    \\
;

const Delivered = struct {
    count: u32 = 0,
    computer: u64 = 0,
    fails: bool = false,
    /// Whether the helper is given the time to write what it writes before the script is handed.
    waits: bool = false,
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
        if (d.waits) for (0..2000) |_| {
            if (fixtures.exists(sys.pathZ(&buf, "{s}/written", .{d.data_dir}) catch break)) break;
            sys.sleepMs(5);
        };
        if (d.fails) {
            const fd = sys.open(launch.log_path, .append_create) catch return error.DeliverFailed;
            defer sys.close(fd);
            sys.writeAll(fd, builder.failed_at ++ "deliver (no answer)\n") catch return error.DeliverFailed;
            return error.DeliverFailed;
        }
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
    defer _ = unsetenv("RAVINE_RECIPES_TEST_SECRET");
    try testing.expectEqual(@as(c_int, 0), setenv("GITHUB_TOKEN", "ghp_not-for-a-build", 1));
    defer _ = unsetenv("GITHUB_TOKEN");

    var delivered: Delivered = .{ .data_dir = setup.dataDir() };
    var runner: helper_build.HelperBuildRunner = .{ .cfg = .{
        .build_data_dir = setup.dataDir(),
        .helper_bin = setup.helper(),
        .deliver = delivered.deliver(),
    } };
    const launch = setup.launch(&build_hosts);

    if (!spawns_helpers) {
        // No helper is started on unsupported platforms: the start is refused, and the disk
        // stays where the builder removes it.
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
    if (!spawns_helpers) {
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
    if (!spawns_helpers) {
        // Elsewhere no helper starts at all: the first test of this file holds that.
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
        // What a helper that is killed leaves of its sockets.
        const folder = runner.folder_buf[0..runner.folder_len];
        const sockets: helper_daemon.control.Sockets = .{ .data_dir = setup.dataDir(), .computer = try std.fmt.parseInt(u64, folder[folder.len - 16 ..], 16) };
        var h_buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&h_buf, "{s}/h", .{setup.dataDir()}));
        var left_buf: [io.socket.path_len_max + 1]u8 = undefined;
        const left = try sockets.path(&left_buf, .ssh);
        sys.close(try io.socket.listen(left));
        child.killAndWait();
        try testing.expectEqual(builder.ChildStatus.exited_failed, child.poll());
        try testing.expect(!fixtures.exists(left));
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

test "what a build computer printed is in the build's log however the build ended, and why it did not start is last" {
    if (!spawns_helpers) return;
    const printed = "booting\nravine-recipe: failed at stage nix-build (exit 1)\n";
    const said = "the helper's own word\n";
    // Its script failed: the computer powers off, and the helper ends well.
    {
        var setup = try Setup.init(helper_console);
        defer setup.deinit();
        var delivered: Delivered = .{ .data_dir = setup.dataDir() };
        var runner: helper_build.HelperBuildRunner = .{ .cfg = .{ .build_data_dir = setup.dataDir(), .helper_bin = setup.helper(), .deliver = delivered.deliver() } };
        const launch = setup.launch(&build_hosts);
        const child = try runner.runner().spawn(&launch);
        try testing.expectEqual(builder.ChildStatus.exited_ok, try waitFor(child));
        const log = try fixtures.readFile(setup.log());
        defer gpa.free(log);
        try testing.expectEqualStrings(printed ++ said, log);
        try testing.expectEqual(@as(usize, 0), try setup.folders());
    }
    // The build is ended at its time's end, and says at which stage the computer was.
    {
        var setup = try Setup.init(helper_console_hangs);
        defer setup.deinit();
        var delivered: Delivered = .{ .data_dir = setup.dataDir(), .waits = true };
        var runner: helper_build.HelperBuildRunner = .{ .cfg = .{ .build_data_dir = setup.dataDir(), .helper_bin = setup.helper(), .deliver = delivered.deliver() } };
        const launch = setup.launch(&build_hosts);
        const cfg: builder.Config = .{ .data_dir = setup.dataDir(), .base_disk_path = "", .runner = runner.runner(), .build_timeout_ms = 20, .poll_ms = 1 };
        var report: builder.Report = .{};
        try testing.expectError(error.BuildTimedOut, builder.runBuild(&cfg, &launch, &report));
        try testing.expectEqualStrings(printed, report.logTail());
        try testing.expectEqualStrings("nix-build", report.stage());
    }
    // The script never reached it: the reason comes after what the computer printed.
    {
        var setup = try Setup.init(helper_console_hangs);
        defer setup.deinit();
        var delivered: Delivered = .{ .data_dir = setup.dataDir(), .waits = true, .fails = true };
        var runner: helper_build.HelperBuildRunner = .{ .cfg = .{ .build_data_dir = setup.dataDir(), .helper_bin = setup.helper(), .deliver = delivered.deliver() } };
        const launch = setup.launch(&build_hosts);
        const cfg: builder.Config = .{ .data_dir = setup.dataDir(), .base_disk_path = "", .runner = runner.runner() };
        var report: builder.Report = .{};
        try testing.expectError(error.BuildFailed, builder.runBuild(&cfg, &launch, &report));
        try testing.expectEqual(builder.Report.Failure.runner, report.failure);
        try testing.expectEqualStrings(printed ++ said ++ builder.failed_at ++ "deliver (no answer)\n", report.logTail());
        try testing.expectEqualStrings("deliver", report.stage());
    }
}

// ---------------------------------------------------------------------------------------------
// The script sent over SSH
// ---------------------------------------------------------------------------------------------

test "the script is sent by an ssh that reads no settings, asks and forwards nothing, offers one key and holds the computer to one host key" {
    const session: helper_build.SshSession = .{
        .ssh_path = "/usr/bin/ssh",
        .known_hosts = "/Users/me/Library/Application Support/Ravine/rb/computers/c-000000000000002a/ssh/known_hosts",
        .identity = "/Users/me/Library/Application Support/Ravine/base/id_ed25519",
        .ravine_bin = "/Applications/Ravine.app/Contents/MacOS/ravine",
        .build_data_dir = "/Users/me/Library/Application Support/Ravine/rb",
        .computer = 42,
    };
    var args: helper_build.Args = .{};
    try session.arguments(&args, helper_build.start_command);
    const want = [_][]const u8{
        "/usr/bin/ssh",
        "-F",
        "/dev/null",
        "-T",
        "-o",
        "BatchMode=yes",
        "-o",
        "IdentitiesOnly=yes",
        "-o",
        "IdentityAgent=none",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "GlobalKnownHostsFile=/dev/null",
        "-o",
        "UpdateHostKeys=no",
        "-o",
        "UserKnownHostsFile=\"/Users/me/Library/Application Support/Ravine/rb/computers/c-000000000000002a/ssh/known_hosts\"",
        "-o",
        "ForwardAgent=no",
        "-o",
        "ClearAllForwardings=yes",
        "-o",
        "ConnectTimeout=5",
        "-o",
        "LogLevel=ERROR",
        "-o",
        "ProxyCommand=\"/Applications/Ravine.app/Contents/MacOS/ravine\" proxy-vm 42 --data \"/Users/me/Library/Application Support/Ravine/rb\"",
        "-i",
        "/Users/me/Library/Application Support/Ravine/base/id_ed25519",
        "-l",
        "ravine",
        "ravine-42",
        "sudo -n /bin/sh -c 'umask 077; cat > /run/ravine-recipe-build.sh && systemd-run --quiet --unit=ravine-recipe-build --property=StandardOutput=journal+console --property=StandardError=journal+console /bin/sh /run/ravine-recipe-build.sh'",
    };
    try testing.expectEqual(want.len, args.len);
    for (want, 0..) |word, i| try testing.expectEqualStrings(word, args.get(i));
    // The list ssh is started with ends where the words do.
    try testing.expectEqual(@as(?[*:0]const u8, null), args.ptrs[args.len]);

    // The same session asks whether the computer answers with another last word, and no other.
    var probe: helper_build.Args = .{};
    try session.arguments(&probe, helper_build.probe_command);
    try testing.expectEqual(want.len, probe.len);
    for (want[0 .. want.len - 1], 0..) |word, i| try testing.expectEqualStrings(word, probe.get(i));
    try testing.expectEqualStrings("true", probe.get(want.len - 1));
}

test "a path that ssh or a shell would read as more than itself gives no command line" {
    const good: helper_build.SshSession = .{
        .ssh_path = "/usr/bin/ssh",
        .known_hosts = "/data/rb/computers/c-0000000000000001/ssh/known_hosts",
        .identity = "/data/base/id_ed25519",
        .ravine_bin = "/usr/local/bin/ravine",
        .build_data_dir = "/data/rb",
        .computer = 1,
    };
    var args: helper_build.Args = .{};
    try good.arguments(&args, helper_build.probe_command);
    for ([_][]const u8{
        // What ssh puts something else in the place of.
        "/data/%h",
        "/data/~root",
        // What ends the quotes, or a shell reads between them.
        "/data/a\" -o ProxyCommand=\"evil",
        "/data/$(id)",
        "/data/`id`",
        "/data/a\\b",
        "/data/a\nb",
        // Not a place of its own.
        "data/rb",
        "/data/../etc",
        "",
    }) |bad| {
        inline for (.{ "ssh_path", "known_hosts", "identity", "ravine_bin", "build_data_dir" }) |field| {
            var session = good;
            @field(session, field) = bad;
            try testing.expectError(error.StartFailed, session.arguments(&args, helper_build.probe_command));
        }
    }
}

/// What stands in for ssh: it counts its runs, keeps each one's words and environment, and
/// answers the question whether the computer is there as `probe` says and the script as
/// `script` says, the script kept as it came on its standard input.
const FakeSsh = struct {
    /// The shell that answers `true`: `$n` is the number of this run, from 1.
    probe: []const u8 = "exit 0",
    /// The shell that answers the script, once it is kept.
    script: []const u8 = "echo 'the unit is started'; exit 0",
};

const Sent = struct {
    tmp: fixtures.TmpDir,
    ssh_buf: sys.PathBuf = undefined,
    ssh_len: usize = 0,
    base_buf: sys.PathBuf = undefined,
    base_len: usize = 0,
    data_buf: sys.PathBuf = undefined,
    data_len: usize = 0,
    log_buf: sys.PathBuf = undefined,
    log_len: usize = 0,
    hash: [nix.hash_hex_len]u8 = fixtures.sha_a.*,

    const computer: u64 = 0x2a;
    const script = "#!/bin/sh\necho the build script\n";
    /// The base system's host key, as `prep-base.sh` saves it beside the disk.
    const host_key: ssh.hostkey.Key = ssh.hostkey.key_prefix.* ++ @as([32]u8, @splat(0x42));

    fn init(fake: FakeSsh) !Sent {
        var s: Sent = .{ .tmp = try fixtures.TmpDir.init() };
        errdefer s.tmp.deinit();
        const root = s.tmp.path();
        var body_buf: [2048]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf,
            \\#!/bin/sh
            \\dir='{s}'
            \\n=$(cat "$dir/runs" 2>/dev/null || echo 0)
            \\n=$((n + 1))
            \\echo "$n" > "$dir/runs"
            \\for word in "$@"; do printf '%s\n' "$word"; done > "$dir/words.$n"
            \\env > "$dir/env.$n"
            \\for last in "$@"; do :; done
            \\if [ "$last" = true ]; then
            \\  {s}
            \\fi
            \\cat > "$dir/script.$n"
            \\{s}
            \\
        , .{ root, fake.probe, fake.script });
        const ssh_path = try sys.pathZ(&s.ssh_buf, "{s}/ssh", .{root});
        s.ssh_len = ssh_path.len;
        try fixtures.writeFile(ssh_path, body);
        try sys.chmod(ssh_path, 0o700);

        const base_dir = try sys.pathZ(&s.base_buf, "{s}/base", .{root});
        s.base_len = base_dir.len;
        try sys.mkdirPrivate(base_dir);
        try sys.writeFileAtomic(base_dir, helper_build.identity_file, "the base system's login key\n");
        var pub_buf: [ssh.hostkey.pubkey_line_max_len]u8 = undefined;
        try sys.writeFileAtomic(base_dir, helper_build.host_key_file, ssh.hostkey.publicKeyLine(&pub_buf, &host_key).?);

        // The build computer's folder, as the runner makes it before the script is sent.
        const data_dir = try sys.pathZ(&s.data_buf, "{s}/rb", .{root});
        s.data_len = data_dir.len;
        try sys.mkdirPrivate(data_dir);
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/computers", .{data_dir}));
        var name_buf: [18]u8 = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/computers/{s}", .{ data_dir, lease.folderName(&name_buf, computer) }));
        s.log_len = (try sys.pathZ(&s.log_buf, "{s}/build.log", .{root})).len;
        return s;
    }

    fn deinit(s: *Sent) void {
        s.tmp.deinit();
    }

    fn base(s: *const Sent) [:0]const u8 {
        return s.base_buf[0..s.base_len :0];
    }
    fn data(s: *const Sent) [:0]const u8 {
        return s.data_buf[0..s.data_len :0];
    }
    fn log(s: *const Sent) [:0]const u8 {
        return s.log_buf[0..s.log_len :0];
    }

    fn sender(s: *const Sent) helper_build.SshDeliver {
        return .{
            .build_data_dir = s.data(),
            .base_dir = s.base(),
            .ravine_bin = "/usr/local/bin/ravine",
            .ssh_path = s.ssh_buf[0..s.ssh_len :0],
            .boot_wait_ms = 10_000,
            .session_timeout_ms = 10_000,
            .poll_ms = 5,
        };
    }

    fn launch(s: *const Sent) builder.BuildLaunch {
        return .{
            .disk_path = s.log(),
            .script = script,
            .script_path = s.log(),
            .allow_hosts = &build_hosts,
            .arch = .arm64,
            .content_hash = &s.hash,
            .cpus = 2,
            .mem_mib = 2048,
            .log_path = s.log(),
        };
    }

    fn send(s: *const Sent, d: *helper_build.SshDeliver) error{DeliverFailed}!void {
        const l = s.launch();
        return d.deliver().start(computer, &l);
    }

    /// The file `name` of the folder the stand-in writes in; null when it is not there.
    fn read(s: *const Sent, comptime fmt: []const u8, args: anytype) !?[]u8 {
        var name_buf: [64]u8 = undefined;
        var buf: sys.PathBuf = undefined;
        const path = try sys.pathZ(&buf, "{s}/{s}", .{ s.tmp.path(), try std.fmt.bufPrint(&name_buf, fmt, args) });
        if (!fixtures.exists(path)) return null;
        return try fixtures.readFile(path);
    }

    /// How many times ssh was run.
    fn runs(s: *const Sent) !u32 {
        const text = try s.read("runs", .{}) orelse return 0;
        defer gpa.free(text);
        return std.fmt.parseInt(u32, std.mem.trim(u8, text, " \n"), 10);
    }

    fn logHolds(s: *const Sent, needle: []const u8) !void {
        const text = try fixtures.readFile(s.log());
        defer gpa.free(text);
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the build's log does not hold {s}:\n{s}\n", .{ needle, text });
            return error.TestUnexpectedResult;
        }
    }
};

test "the script reaches a computer that answers after a while, whole, with the base system's host key pinned and none of this process's environment" {
    // The computer's SSH server is not up for the first two tries.
    var sent = try Sent.init(.{ .probe = "[ \"$n\" -ge 3 ] && exit 0; echo 'kex_exchange_identification: Connection closed' >&2; exit 255" });
    defer sent.deinit();
    try testing.expectEqual(@as(c_int, 0), setenv("RAVINE_RECIPES_TEST_SECRET", "hunter2-not-for-a-build", 1));
    defer _ = unsetenv("RAVINE_RECIPES_TEST_SECRET");
    try testing.expectEqual(@as(c_int, 0), setenv("SSH_AUTH_SOCK", "/tmp/an-agent-not-for-a-build", 1));
    defer _ = unsetenv("SSH_AUTH_SOCK");

    var d = sent.sender();
    try sent.send(&d);

    // Three tries to reach it, then the one session that starts the script.
    try testing.expectEqual(@as(u32, 4), try sent.runs());
    const script = (try sent.read("script.4", .{})).?;
    defer gpa.free(script);
    try testing.expectEqualStrings(Sent.script, script);
    for (1..4) |n| try testing.expectEqual(@as(?[]u8, null), try sent.read("script.{d}", .{n}));

    // Every run is the session of the test above: its last word says which.
    var name_buf: [18]u8 = undefined;
    var known_buf: sys.PathBuf = undefined;
    const known_hosts = try sys.pathZ(&known_buf, "{s}/computers/{s}/ssh/known_hosts", .{ sent.data(), lease.folderName(&name_buf, Sent.computer) });
    var real_buf: sys.PathBuf = undefined;
    const real_base = try sys.realpath(sent.base(), &real_buf);
    var identity_buf: sys.PathBuf = undefined;
    const session: helper_build.SshSession = .{
        .ssh_path = d.ssh_path,
        .known_hosts = known_hosts,
        .identity = try sys.pathZ(&identity_buf, "{s}/{s}", .{ real_base, helper_build.identity_file }),
        .ravine_bin = d.ravine_bin,
        .build_data_dir = d.build_data_dir,
        .computer = Sent.computer,
    };
    for ([_]struct { n: u32, command: []const u8 }{
        .{ .n = 1, .command = helper_build.probe_command },
        .{ .n = 3, .command = helper_build.probe_command },
        .{ .n = 4, .command = helper_build.start_command },
    }) |run| {
        var args: helper_build.Args = .{};
        try session.arguments(&args, run.command);
        const words = (try sent.read("words.{d}", .{run.n})).?;
        defer gpa.free(words);
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, words, "\n"), '\n');
        // The stand-in is not told its own name.
        for (1..args.len) |i| try testing.expectEqualStrings(args.get(i), it.next().?);
        try testing.expectEqual(@as(?[]const u8, null), it.next());
    }

    // The one host key ssh takes for this computer is the base system's.
    const pinned = try fixtures.readFile(known_hosts);
    defer gpa.free(pinned);
    var line_buf: [ssh.hostkey.line_max_len]u8 = undefined;
    try testing.expectEqualStrings(ssh.hostkey.knownHostsLine(&line_buf, Sent.computer, &Sent.host_key).?, pinned);

    // Nothing this process was given is in ssh's environment: no agent, no secret.
    const env = (try sent.read("env.4", .{})).?;
    defer gpa.free(env);
    for ([_][]const u8{ "RAVINE_RECIPES_TEST_SECRET", "hunter2", "SSH_AUTH_SOCK", "HOME=", "USER=" }) |refused| {
        if (std.mem.indexOf(u8, env, refused) != null) {
            std.debug.print("ssh's environment holds {s}:\n{s}\n", .{ refused, env });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.indexOf(u8, env, "PATH=/usr/bin:/bin:/usr/sbin:/sbin\n") != null);

    // What the session that started the script printed is in the build's log; the tries that
    // found no computer yet left nothing there.
    const log = try fixtures.readFile(sent.log());
    defer gpa.free(log);
    try testing.expectEqualStrings("the unit is started\n", log);
}

test "a computer that refuses the script fails the delivery, and the build's log says what it said" {
    var sent = try Sent.init(.{ .script = "echo 'sudo: a password is required' >&2; exit 1" });
    defer sent.deinit();
    var d = sent.sender();
    try testing.expectError(error.DeliverFailed, sent.send(&d));
    try testing.expectEqual(@as(u32, 2), try sent.runs());
    try sent.logHolds("sudo: a password is required\n");
    try sent.logHolds(builder.failed_at ++ "deliver (the build script could not be started in the build computer)\n");
}

test "a computer that never answers is given up after its time, the script never sent" {
    var sent = try Sent.init(.{ .probe = "echo 'Connection timed out during banner exchange' >&2; exit 255" });
    defer sent.deinit();
    var d = sent.sender();
    d.boot_wait_ms = 150;
    try testing.expectError(error.DeliverFailed, sent.send(&d));
    const runs = try sent.runs();
    try testing.expect(runs >= 2);
    for (1..runs + 1) |n| try testing.expectEqual(@as(?[]u8, null), try sent.read("script.{d}", .{n}));
    // The last try's own words are kept, once, with the stage the build failed at.
    const log = try fixtures.readFile(sent.log());
    defer gpa.free(log);
    try testing.expectEqualStrings("Connection timed out during banner exchange\n" ++ builder.failed_at ++ "deliver (the build computer did not answer on SSH within 0 s)\n", log);
}

test "an ssh that hangs is ended at its time: neither a try nor the script's session outlasts it" {
    // The try to reach the computer hangs.
    {
        var sent = try Sent.init(.{ .probe = "exec sleep 600" });
        defer sent.deinit();
        var d = sent.sender();
        d.session_timeout_ms = 100;
        d.boot_wait_ms = 150;
        const begun = try sys.tryAwakeNs();
        try testing.expectError(error.DeliverFailed, sent.send(&d));
        try testing.expect(try sys.tryAwakeNs() - begun < 20 * std.time.ns_per_s);
        try sent.logHolds("did not answer on SSH");
    }
    // The session that takes the script hangs once it has it.
    {
        var sent = try Sent.init(.{ .script = "exec sleep 600" });
        defer sent.deinit();
        var d = sent.sender();
        d.session_timeout_ms = 100;
        const begun = try sys.tryAwakeNs();
        try testing.expectError(error.DeliverFailed, sent.send(&d));
        try testing.expect(try sys.tryAwakeNs() - begun < 20 * std.time.ns_per_s);
        try sent.logHolds("could not be started");
    }
}

test "without the base system's keys beside its disk, with a host key that is not one, or on a path ssh would read as more, no ssh is run" {
    // No host key to hold the computer to.
    {
        var sent = try Sent.init(.{});
        defer sent.deinit();
        var buf: sys.PathBuf = undefined;
        try sys.unlink(try sys.pathZ(&buf, "{s}/{s}", .{ sent.base(), helper_build.host_key_file }));
        var d = sent.sender();
        try testing.expectError(error.DeliverFailed, sent.send(&d));
        try testing.expectEqual(@as(u32, 0), try sent.runs());
        try sent.logHolds(builder.failed_at ++ "deliver (the base system's host key is not beside its disk, or is not one ssh-ed25519 key)\n");
    }
    // A host key file that would pin two hosts, or none.
    for ([_][]const u8{ "ssh-rsa AAAAB3NzaC1yc2E=\n", "ssh-ed25519 AAAA\nevil ssh-ed25519 AAAA\n", "" }) |text| {
        var sent = try Sent.init(.{});
        defer sent.deinit();
        try sys.writeFileAtomic(sent.base(), helper_build.host_key_file, text);
        var d = sent.sender();
        try testing.expectError(error.DeliverFailed, sent.send(&d));
        try testing.expectEqual(@as(u32, 0), try sent.runs());
    }
    // No key to sign in with.
    {
        var sent = try Sent.init(.{});
        defer sent.deinit();
        var buf: sys.PathBuf = undefined;
        try sys.unlink(try sys.pathZ(&buf, "{s}/{s}", .{ sent.base(), helper_build.identity_file }));
        var d = sent.sender();
        try testing.expectError(error.DeliverFailed, sent.send(&d));
        try testing.expectEqual(@as(u32, 0), try sent.runs());
        try sent.logHolds(builder.failed_at ++ "deliver (the base system's login key is not beside its disk)\n");
    }
    // A `ravine` whose path would end the quotes of the ProxyCommand.
    {
        var sent = try Sent.init(.{});
        defer sent.deinit();
        var d = sent.sender();
        d.ravine_bin = "/usr/local/bin/ravine\" -o ProxyCommand=\"/bin/sh";
        try testing.expectError(error.DeliverFailed, sent.send(&d));
        try testing.expectEqual(@as(u32, 0), try sent.runs());
        try sent.logHolds(builder.failed_at ++ "deliver (a path of this build is not one ssh takes between quotes)\n");
    }
}

test "a build called off sends nothing more" {
    var sent = try Sent.init(.{ .probe = "exit 255" });
    defer sent.deinit();
    var stopping: std.atomic.Value(bool) = .init(true);
    var d = sent.sender();
    d.stopping = &stopping;
    try testing.expectError(error.DeliverFailed, sent.send(&d));
    try testing.expectEqual(@as(u32, 0), try sent.runs());
    try sent.logHolds(builder.failed_at ++ "deliver (the build was called off)\n");
}

test "the runner hands its build computer to the real delivery: the helper is started, then the script sent to that computer" {
    var setup = try Setup.init(helper_hangs);
    defer setup.deinit();
    var sent = try Sent.init(.{});
    defer sent.deinit();
    var d = sent.sender();
    d.build_data_dir = setup.dataDir();
    var runner: helper_build.HelperBuildRunner = .{ .cfg = .{
        .build_data_dir = setup.dataDir(),
        .helper_bin = setup.helper(),
        .deliver = d.deliver(),
    } };
    const launch = setup.launch(&build_hosts);
    if (!spawns_helpers) {
        try testing.expectError(error.RunnerFailed, runner.runner().spawn(&launch));
        return;
    }
    const child = try runner.runner().spawn(&launch);
    defer child.killAndWait();
    try testing.expectEqual(builder.ChildStatus.running, child.poll());

    // One try found the computer, and one session took the script, for the computer the
    // runner made: its folder holds the pinned host key.
    try testing.expectEqual(@as(u32, 2), try sent.runs());
    const script = (try sent.read("script.2", .{})).?;
    defer gpa.free(script);
    try testing.expectEqualStrings(launch.script, script);
    var buf: sys.PathBuf = undefined;
    const names = try sys.listDir(gpa, try sys.pathZ(&buf, "{s}/computers", .{setup.dataDir()}));
    defer sys.freeNames(gpa, names);
    try testing.expectEqual(@as(usize, 1), names.len);
    try testing.expect(fixtures.exists(try sys.pathZ(&buf, "{s}/computers/{s}/ssh/known_hosts", .{ setup.dataDir(), names[0] })));
    const words = (try sent.read("words.2", .{})).?;
    defer gpa.free(words);
    var alias_buf: [32]u8 = undefined;
    const alias = try std.fmt.bufPrint(&alias_buf, "\nravine-{d}\n", .{try std.fmt.parseInt(u64, names[0][2..], 16)});
    try testing.expect(std.mem.indexOf(u8, words, alias) != null);

    // Ended, the build keeps nothing: the folder goes, the pinned key with it.
    child.killAndWait();
    try testing.expectEqual(@as(usize, 0), try setup.folders());
}

test "the folder and disk of a build whose process was killed are removed by the next build, and those of a build under way are not" {
    if (!spawns_helpers) return;
    var setup = try Setup.init(helper_hangs);
    defer setup.deinit();
    var delivered: Delivered = .{ .data_dir = setup.dataDir() };
    const cfg: helper_build.Config = .{ .build_data_dir = setup.dataDir(), .helper_bin = setup.helper(), .deliver = delivered.deliver() };
    // A build under way, as another `ravine`'s.
    var other: helper_build.HelperBuildRunner = .{ .cfg = cfg };
    const other_launch = setup.launch(&build_hosts);
    const under_way = try other.runner().spawn(&other_launch);
    defer under_way.killAndWait();
    // What a killed one left, one whose helper runs on without it, and two an earlier version
    // left with nothing to say whose they are: one two days ago, and one it may still work in,
    // whose disk is written now.
    var bufs: [5]sys.PathBuf = undefined;
    const left = try sys.pathZ(&bufs[0], "{s}/computers/c-00000000000000aa", .{setup.dataDir()});
    const runs_on = try sys.pathZ(&bufs[1], "{s}/computers/c-00000000000000bb", .{setup.dataDir()});
    const old = try sys.pathZ(&bufs[3], "{s}/computers/c-00000000000000cc", .{setup.dataDir()});
    const recent = try sys.pathZ(&bufs[4], "{s}/computers/c-00000000000000dd", .{setup.dataDir()});
    for ([_][:0]const u8{ left, runs_on, old, recent }) |dir| {
        try sys.mkdirPrivate(dir);
        var buf: sys.PathBuf = undefined;
        const disk = try sys.pathZ(&buf, "{s}/disk.raw", .{dir});
        try fixtures.writeFile(disk, "gigabytes");
        if (dir.ptr == left.ptr or dir.ptr == runs_on.ptr) {
            var owner_buf: sys.PathBuf = undefined;
            try fixtures.writeFile(try sys.pathZ(&owner_buf, "{s}/owner", .{dir}), "");
        }
        if (dir.ptr == old.ptr) try fixtures.changedAgo(disk, 2 * std.time.s_per_day);
        if (dir.ptr == old.ptr or dir.ptr == recent.ptr) try fixtures.changedAgo(dir, 2 * std.time.s_per_day);
    }
    // A folder of a name no build gives, though it says that its owner is gone.
    var other_buf: sys.PathBuf = undefined;
    const not_a_build = try sys.pathZ(&other_buf, "{s}/computers/c-00000000000000aa-mine", .{setup.dataDir()});
    try sys.mkdirPrivate(not_a_build);
    {
        var buf: sys.PathBuf = undefined;
        try fixtures.writeFile(try sys.pathZ(&buf, "{s}/owner", .{not_a_build}), "");
    }
    // A link of such a name, to a folder that is not a build's.
    var link_buf: sys.PathBuf = undefined;
    var target_buf: sys.PathBuf = undefined;
    var file_buf: sys.PathBuf = undefined;
    const target = try sys.pathZ(&target_buf, "{s}/elsewhere", .{setup.dataDir()});
    try sys.mkdirPrivate(target);
    for ([_][]const u8{ "owner", "precious" }) |name| try fixtures.writeFile(try sys.pathZ(&file_buf, "{s}/{s}", .{ target, name }), "");
    const link = try sys.pathZ(&link_buf, "{s}/computers/c-00000000000000ee", .{setup.dataDir()});
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target.ptr, link.ptr));
    defer _ = std.c.unlink(link.ptr);
    var held = (try helper_daemon.lock.tryTake(try sys.pathZ(&bufs[2], "{s}/{s}", .{ runs_on, helper_daemon.lock.file_name }))).?;
    defer held.release();

    var mine: helper_build.HelperBuildRunner = .{ .cfg = cfg };
    try fixtures.writeFile(setup.disk(), "a disk");
    const launch = setup.launch(&build_hosts);
    const child = try mine.runner().spawn(&launch);
    try testing.expect(!fixtures.exists(left));
    try testing.expect(fixtures.exists(runs_on));
    try testing.expect(!fixtures.exists(old));
    try testing.expect(fixtures.exists(recent));
    try testing.expect(fixtures.exists(not_a_build));
    try testing.expect(fixtures.exists(try sys.pathZ(&file_buf, "{s}/precious", .{target})));
    try testing.expectEqual(@as(usize, 6), try setup.folders());
    try testing.expectEqual(builder.ChildStatus.running, under_way.poll());
    child.killAndWait();
    try testing.expectEqual(@as(usize, 5), try setup.folders());
}
