//! Real-stack Linux x86_64 VM acceptance runner (`linux-server-host`).
//!
//! Runs real-stack x86_64 KVM acceptance scenarios against `ravine-engine`, `ravine-helper`,
//! `ravine`, `libkrun.so`, `gvproxy`, x86_64 `vmlinux`, and a prepared Ubuntu amd64 base disk on
//! an XFS or Btrfs reflink-capable store, emitting executed clause proof lines to
//! `RAVINE_CHECKS_MANIFEST` for verification by `tools/ci/verify-checks.mjs --manifest`.
//!
//! Usage:
//!   zig build acceptance-linux                               Run real x86_64 Linux VM acceptance
//!   zig build acceptance-linux -Dacceptance_mode=list        Print registered Linux scenario names
//!   zig build acceptance-linux -Dacceptance_mode=self-check  Verify harness manifest round-trip

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const harness = @import("acceptance_harness");
const artifacts = @import("helper_runner").artifacts;

const sys = io.sys;

pub const ScenarioSpec = struct {
    name: []const u8,
    kind: harness.ScenarioKind,
    clauses: []const []const u8,
};

pub const scenario_linux_host_name = "linux host boots x86_64 vm and forks via reflink";
pub const scenario_linux_host_at = "engine/test/acceptance/linux_acceptance_runner.zig::" ++ scenario_linux_host_name;

pub const scenarios = [_]ScenarioSpec{
    .{
        .name = "linux host boots x86_64 vm and forks via reflink",
        .kind = .use,
        .clauses = &.{
            "x86-64-guest-boots-with-report-ring",
            "fork-clones-via-ficlone",
        },
    },
};

const CmdResult = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *CmdResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

fn runCmd(
    gpa: std.mem.Allocator,
    tio: std.Io,
    argv: []const []const u8,
    stdin_bytes: ?[]const u8,
) !CmdResult {
    var child = try std.process.spawn(tio, .{
        .argv = argv,
        .stdin = if (stdin_bytes != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer child.kill(tio);
    if (stdin_bytes) |bytes| {
        try child.stdin.?.writeStreamingAll(tio, bytes);
        child.stdin.?.close(tio);
        child.stdin = null;
    }
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, tio, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (reader.fill(64, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try reader.checkAnyError();
    const term = try child.wait(tio);
    const out = try reader.toOwnedSlice(0);
    errdefer gpa.free(out);
    const err_out = try reader.toOwnedSlice(1);
    const code: u8 = switch (term) {
        .exited => |c| c,
        .signal => |sig| @intCast(128 +% (@backingInt(sig) & 0x7f)),
        .stopped, .unknown => 255,
    };
    return .{ .code = code, .stdout = out, .stderr = err_out };
}

fn runRavine(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    extra: []const []const u8,
    stdin_bytes: ?[]const u8,
) !CmdResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ ravine_bin, "--data", data_dir });
    try argv.appendSlice(gpa, extra);
    return runCmd(gpa, tio, argv.items, stdin_bytes);
}

fn runRavineOk(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    extra: []const []const u8,
    stdin_bytes: ?[]const u8,
) !CmdResult {
    var res = try runRavine(gpa, tio, ravine_bin, data_dir, extra, stdin_bytes);
    if (res.code != 0) {
        std.debug.print(
            "acceptance-linux: ravine {s} failed (exit {d})\nstdout: {s}\nstderr: {s}\n",
            .{ if (extra.len > 0) extra[0] else "", res.code, res.stdout, res.stderr },
        );
        res.deinit(gpa);
        return error.CommandFailed;
    }
    return res;
}

fn runSsh(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ssh_config: []const u8,
    alias: []const u8,
    remote_cmd: []const u8,
) !CmdResult {
    return runCmd(gpa, tio, &.{
        "/usr/bin/ssh",
        "-F",
        ssh_config,
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=15",
        alias,
        remote_cmd,
    }, null);
}

fn waitForSsh(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ssh_config: []const u8,
    alias: []const u8,
    timeout_ms: u32,
) !void {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 1000) {
        var r = runSsh(gpa, tio, ssh_config, alias, "echo SSH_READY") catch {
            sys.sleepMs(1000);
            continue;
        };
        defer r.deinit(gpa);
        if (r.code == 0 and std.mem.indexOf(u8, r.stdout, "SSH_READY") != null) return;
        sys.sleepMs(1000);
    }
    return error.SshReadyTimeout;
}

fn waitForEngineReady(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    timeout_ms: u32,
) !void {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 100) {
        var res = runRavine(gpa, tio, ravine_bin, data_dir, &.{ "engine", "status", "--json" }, null) catch {
            sys.sleepMs(100);
            continue;
        };
        defer res.deinit(gpa);
        if (res.code == 0 and std.mem.indexOf(u8, res.stdout, "\"computers_count\"") != null) return;
        sys.sleepMs(100);
    }
    return error.EngineStartTimeout;
}

fn waitForComputerState(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    computer_id: []const u8,
    want_state: []const u8,
    timeout_ms: u32,
) !void {
    var want_buf: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&want_buf, "\"state\":\"{s}\"", .{want_state});
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 250) {
        var res = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "get", computer_id, "--json" }, null);
        defer res.deinit(gpa);
        if (std.mem.indexOf(u8, res.stdout, needle) != null) return;
        if (std.mem.indexOf(u8, res.stdout, "\"state\":\"failed\"") != null) {
            std.debug.print("acceptance-linux: computer {s} entered failed state: {s}\n", .{ computer_id, res.stdout });
            return error.ComputerFailed;
        }
        sys.sleepMs(250);
    }
    return error.ComputerStateTimeout;
}

fn waitForCheckpointCount(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    computer_id: []const u8,
    min_count: usize,
    timeout_ms: u32,
) !void {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 200) {
        var res = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "checkpoints", "list", computer_id, "--json" }, null);
        defer res.deinit(gpa);
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, res.stdout, '\n');
        while (it.next()) |line| {
            if (line.len > 0) count += 1;
        }
        if (count >= min_count) return;
        sys.sleepMs(200);
    }
    return error.CheckpointTimeout;
}

fn extractJsonStringField(gpa: std.mem.Allocator, json_line: []const u8, field: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, json_line, " \t\r\n");
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{});
    defer parsed.deinit();
    const val = parsed.value.object.get(field) orelse return error.MissingJsonField;
    return switch (val) {
        .string => |s| try gpa.dupe(u8, s),
        else => error.UnexpectedJsonType,
    };
}

fn extractAcceptedDataInt(gpa: std.mem.Allocator, json_line: []const u8, field: []const u8) !i64 {
    const trimmed = std.mem.trim(u8, json_line, " \t\r\n");
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{});
    defer parsed.deinit();
    const outer = parsed.value.object;
    const data_str = switch (outer.get("data") orelse return error.MissingJsonField) {
        .string => |s| s,
        .object => |inner| {
            const v = inner.get(field) orelse return error.MissingJsonField;
            return switch (v) {
                .integer => |n| n,
                else => error.UnexpectedJsonType,
            };
        },
        else => return error.UnexpectedJsonType,
    };
    var inner_parsed = try std.json.parseFromSlice(std.json.Value, gpa, data_str, .{});
    defer inner_parsed.deinit();
    const v = inner_parsed.value.object.get(field) orelse return error.MissingJsonField;
    return switch (v) {
        .integer => |n| n,
        else => error.UnexpectedJsonType,
    };
}

fn checkBinary(buf: *sys.PathBuf, bin_dir: []const u8, name: []const u8) ![:0]const u8 {
    const p = try sys.pathZ(buf, "{s}/{s}", .{ bin_dir, name });
    _ = sys.stat(p) catch {
        std.debug.print("acceptance-linux: missing required binary {s} (run `zig build` first)\n", .{p});
        return error.MissingBinary;
    };
    return p;
}

const FiemapSummary = struct {
    mapped_extents: u32,
    shared_extents: u32,
    shared_bytes: u64,
};

/// Queries the Linux kernel (`FS_IOC_FIEMAP`) for extent sharing on `path` so block sharing via
/// `FICLONE` is verified directly against filesystem metadata without external tools.
fn probeFiemapShared(path: [:0]const u8) !FiemapSummary {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const linux = std.os.linux;
    const fs_ioc_fiemap: u32 = 0xC020660B;
    const fiemap_flag_sync: u32 = 0x00000001;
    const fiemap_extent_shared: u32 = 0x00002000;
    const fiemap_extent_last: u32 = 0x00000001;

    const FiemapExtent = extern struct {
        fe_logical: u64,
        fe_physical: u64,
        fe_length: u64,
        fe_reserved64: [2]u64,
        fe_flags: u32,
        fe_reserved: [3]u32,
    };
    const batch = 64;
    const FiemapReq = extern struct {
        fm_start: u64,
        fm_length: u64,
        fm_flags: u32,
        fm_mapped_extents: u32,
        fm_extent_count: u32,
        fm_reserved: u32,
        fm_extents: [batch]FiemapExtent,
    };

    const fd = try sys.open(path, .read);
    defer sys.close(fd);

    var summary: FiemapSummary = .{ .mapped_extents = 0, .shared_extents = 0, .shared_bytes = 0 };
    var start: u64 = 0;
    var rounds: usize = 0;
    while (rounds < 256) : (rounds += 1) {
        var req: FiemapReq = std.mem.zeroes(FiemapReq);
        req.fm_start = start;
        req.fm_length = std.math.maxInt(u64) - start;
        req.fm_flags = fiemap_flag_sync;
        req.fm_extent_count = batch;

        const rc = linux.ioctl(fd, fs_ioc_fiemap, @intFromPtr(&req));
        if (linux.errno(rc) != .SUCCESS) return error.FiemapFailed;
        if (req.fm_mapped_extents == 0) break;

        var saw_last = false;
        var next_start = start;
        for (req.fm_extents[0..req.fm_mapped_extents]) |ext| {
            summary.mapped_extents += 1;
            if ((ext.fe_flags & fiemap_extent_shared) != 0) {
                summary.shared_extents += 1;
                summary.shared_bytes += ext.fe_length;
            }
            if ((ext.fe_flags & fiemap_extent_last) != 0) saw_last = true;
            const end = ext.fe_logical +| ext.fe_length;
            if (end > next_start) next_start = end;
        }
        if (saw_last or next_start <= start) break;
        start = next_start;
    }
    return summary;
}

fn expectRegistered(gpa: std.mem.Allocator, data_dir: [:0]const u8, computer: u64, when: []const u8) !void {
    var o: artifacts.Offender = .{};
    artifacts.scanDataDir(gpa, &artifacts.registry, data_dir, computer, &o) catch |err| {
        switch (err) {
            error.UnregisteredArtifact => std.debug.print("acceptance-linux: {s}: {s} is in the data directory, and no artifact of engine/src/helper/runner/artifacts.zig names it\n", .{ when, o.path() }),
            error.MissingComputerFolder, error.ReadFailed, error.NameTooLong, error.OutOfMemory => std.debug.print("acceptance-linux: {s}: the data directory could not be checked: {t}\n", .{ when, err }),
        }
        return err;
    };
    std.debug.print("acceptance-linux: [ok] {s}: every helper artifact in the data directory is registered\n", .{when});
}

fn runLinuxVmAcceptance(gpa: std.mem.Allocator, tio: std.Io) !void {
    const base_disk = sys.getenv("RAVINE_BASE_DISK").?;
    const kernel = sys.getenv("RAVINE_KERNEL").?;
    const libkrun = sys.getenv("RAVINE_LIBKRUN").?;
    const gvproxy = sys.getenv("RAVINE_GVPROXY").?;
    const bin_dir = sys.getenv("RAVINE_ACCEPTANCE_BIN_DIR") orelse "zig-out/bin";
    const data_parent = sys.getenv("RAVINE_LINUX_ACCEPTANCE_DATA_PARENT") orelse "/tmp";

    var engine_buf: sys.PathBuf = undefined;
    var helper_buf: sys.PathBuf = undefined;
    var ravine_buf: sys.PathBuf = undefined;
    const engine_bin = try checkBinary(&engine_buf, bin_dir, "ravine-engine");
    const helper_bin = try checkBinary(&helper_buf, bin_dir, "ravine-helper");
    const ravine_bin = try checkBinary(&ravine_buf, bin_dir, "ravine");

    var rnd: [4]u8 = undefined;
    try sys.randomBytes(&rnd);
    var data_buf: sys.PathBuf = undefined;
    const data_dir = try sys.pathZ(&data_buf, "{s}/.rvl-{x:0>8}", .{ std.mem.trimEnd(u8, data_parent, "/"), std.mem.readInt(u32, &rnd, .little) });
    try sys.mkdirPrivate(data_dir);
    defer {
        if (runCmd(gpa, tio, &.{ "/bin/rm", "-rf", data_dir }, null)) |*r| {
            var rm_res = r.*;
            rm_res.deinit(gpa);
        } else |_| {}
    }

    std.debug.print("acceptance-linux: starting live x86_64 ravine-engine at {s}\n", .{data_dir});
    var engine_child = try std.process.spawn(tio, .{
        .argv = &.{
            engine_bin,
            "--data",
            data_dir,
            "--driver",
            "helper",
            "--helper",
            helper_bin,
            "--base-disk",
            base_disk,
            "--libkrun",
            libkrun,
            "--gvproxy",
            gvproxy,
            "--kernel",
            kernel,
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer {
        for ([_][]const u8{ "2", "1" }) |cid| {
            if (runRavine(gpa, tio, ravine_bin, data_dir, &.{ "computers", "stop", cid, "--json" }, null)) |*r| {
                var res = r.*;
                res.deinit(gpa);
                waitForComputerState(gpa, tio, ravine_bin, data_dir, cid, "stopped", 30_000) catch {};
            } else |_| {}
        }
        if (runRavine(gpa, tio, ravine_bin, data_dir, &.{ "engine", "stop", "--force", "--json" }, null)) |*r| {
            var res = r.*;
            res.deinit(gpa);
        } else |_| {}
        engine_child.kill(tio);
    }

    try waitForEngineReady(gpa, tio, ravine_bin, data_dir, 15_000);

    var run = try harness.ScenarioRun.init(scenario_linux_host_at, .use, scenarios[0].clauses);

    // 1. Setup and boot x86_64 Linux guest over /dev/kvm with Ravine's locked-down kernel.
    std.debug.print("acceptance-linux: setting up x86_64 computer `linux-acc`\n", .{});
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "setup", "linux-acc", "open", "--json" }, null);
        r.deinit(gpa);
    }
    try waitForComputerState(gpa, tio, ravine_bin, data_dir, "1", "stopped", 120_000);
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "start", "1", "--json" }, null);
        r.deinit(gpa);
    }
    try waitForComputerState(gpa, tio, ravine_bin, data_dir, "1", "running", 90_000);

    var ssh_info = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "ssh-info", "1", "--json" }, null);
    defer ssh_info.deinit(gpa);
    const alias = try extractJsonStringField(gpa, ssh_info.stdout, "ssh_alias");
    defer gpa.free(alias);
    var cfg_buf: sys.PathBuf = undefined;
    const ssh_config = try sys.pathZ(&cfg_buf, "{s}/ssh/config", .{data_dir});

    try waitForSsh(gpa, tio, ssh_config, alias, 90_000);

    const marker = "ravine-x86-linux-host-marker-9a4e";
    var guest_probe = try runSsh(
        gpa,
        tio,
        ssh_config,
        alias,
        "uname -m && printf '" ++ marker ++ "\\n' > /home/ravine/parent-marker && sync && /bin/echo RING_OK",
    );
    defer guest_probe.deinit(gpa);
    const ssh_x86_ok = guest_probe.code == 0 and
        std.mem.indexOf(u8, guest_probe.stdout, "x86_64") != null and
        std.mem.indexOf(u8, guest_probe.stdout, "RING_OK") != null;

    var ring_report_ok = false;
    var waited: u32 = 0;
    while (waited < 15_000) : (waited += 500) {
        var rq = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "record", "query", "1", "--is", "report", "--limit", "50", "--json" }, null);
        defer rq.deinit(gpa);
        if (std.mem.indexOf(u8, rq.stdout, "\"kernel_ring\"") != null and
            std.mem.indexOf(u8, rq.stdout, "\"kind\":\"process\"") != null)
        {
            ring_report_ok = true;
            break;
        }
        sys.sleepMs(500);
    }

    const clause1_ok = ssh_x86_ok and ring_report_ok;
    try run.recordClause("x86-64-guest-boots-with-report-ring", clause1_ok);
    if (!clause1_ok) {
        std.debug.print("acceptance-linux: x86_64 boot/ring check failed (ssh_ok={}, ring_ok={}, out={s}, err={s})\n", .{
            ssh_x86_ok,
            ring_report_ok,
            guest_probe.stdout,
            guest_probe.stderr,
        });
        return error.GuestBootOrRingFailed;
    }
    std.debug.print("acceptance-linux: [ok] x86-64-guest-boots-with-report-ring\n", .{});
    try expectRegistered(gpa, data_dir, 1, "x86_64 parent running");

    // 2. Checkpoint and fork via FICLONE; verify shared extents directly via FS_IOC_FIEMAP and
    // confirm the fork boots and retains the checkpointed marker file.
    var cp_buf: [24]u8 = undefined;
    const cp_str = blk: {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "checkpoints", "create", "1", "--label", "before-ficlone-fork", "--json" }, null);
        defer r.deinit(gpa);
        break :blk try std.fmt.bufPrint(&cp_buf, "{d}", .{try extractAcceptedDataInt(gpa, r.stdout, "checkpoint")});
    };
    try waitForCheckpointCount(gpa, tio, ravine_bin, data_dir, "1", 1, 30_000);

    var fork_buf: [24]u8 = undefined;
    const fork_id: u64 = blk: {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "checkpoints", "fork", "1", cp_str, "linux-acc-fork", "--json" }, null);
        defer r.deinit(gpa);
        break :blk @intCast(try extractAcceptedDataInt(gpa, r.stdout, "computer"));
    };
    const fork_str = try std.fmt.bufPrint(&fork_buf, "{d}", .{fork_id});
    try waitForComputerState(gpa, tio, ravine_bin, data_dir, fork_str, "stopped", 120_000);

    var fork_disk_buf: sys.PathBuf = undefined;
    const fork_disk = try sys.pathZ(&fork_disk_buf, "{s}/computers/c-{x:0>16}/disk.raw", .{ data_dir, fork_id });
    const fiemap = try probeFiemapShared(fork_disk);
    const shared_ok = fiemap.mapped_extents > 0 and fiemap.shared_extents > 0 and fiemap.shared_bytes > 0;
    std.debug.print("acceptance-linux: fork disk FIEMAP mapped={d} shared={d} shared_bytes={d}\n", .{
        fiemap.mapped_extents,
        fiemap.shared_extents,
        fiemap.shared_bytes,
    });

    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "start", fork_str, "--json" }, null);
        r.deinit(gpa);
    }
    try waitForComputerState(gpa, tio, ravine_bin, data_dir, fork_str, "running", 90_000);

    var fork_ssh = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "ssh-info", fork_str, "--json" }, null);
    defer fork_ssh.deinit(gpa);
    const fork_alias = try extractJsonStringField(gpa, fork_ssh.stdout, "ssh_alias");
    defer gpa.free(fork_alias);
    try waitForSsh(gpa, tio, ssh_config, fork_alias, 90_000);

    var fork_probe = try runSsh(gpa, tio, ssh_config, fork_alias, "uname -m && cat /home/ravine/parent-marker");
    defer fork_probe.deinit(gpa);
    const fork_boot_ok = fork_probe.code == 0 and
        std.mem.indexOf(u8, fork_probe.stdout, "x86_64") != null and
        std.mem.indexOf(u8, fork_probe.stdout, marker) != null;

    const clause2_ok = shared_ok and fork_boot_ok;
    try run.recordClause("fork-clones-via-ficlone", clause2_ok);
    if (!clause2_ok) {
        std.debug.print("acceptance-linux: FICLONE fork check failed (shared_ok={}, fork_boot_ok={}, out={s}, err={s})\n", .{
            shared_ok,
            fork_boot_ok,
            fork_probe.stdout,
            fork_probe.stderr,
        });
        return error.FicloneForkFailed;
    }
    std.debug.print("acceptance-linux: [ok] fork-clones-via-ficlone\n", .{});
    try expectRegistered(gpa, data_dir, fork_id, "x86_64 fork running");

    try run.verify();
    try run.appendToEnvManifest();
    std.debug.print("acceptance-linux: PASS {s}\n", .{scenario_linux_host_name});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--list")) {
        for (scenarios) |s| std.debug.print("{s}\n", .{s.name});
        return;
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--self-check")) {
        var run = try harness.ScenarioRun.init(
            "engine/test/acceptance/linux_acceptance_runner.zig::harness self check",
            .use,
            &.{"clause-recorded"},
        );
        try run.recordClause("clause-recorded", true);
        try run.verify();
        try run.appendToEnvManifest();
        std.debug.print("acceptance-linux runner self-check: ok\n", .{});
        return;
    }

    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) {
        std.debug.print("acceptance-linux: real KVM x86_64 acceptance runs on x86_64 Linux only (host is {t}-{t})\n", .{ builtin.cpu.arch, builtin.os.tag });
        return;
    }

    const status = harness.RealVmAssets.probeEnv();
    if (!status.ready()) {
        std.debug.print(
            \\acceptance-linux: real Linux VM runtime assets are not set.
            \\Set all four environment variables to existing files:
            \\  RAVINE_BASE_DISK  ({s})
            \\  RAVINE_KERNEL     ({s})
            \\  RAVINE_LIBKRUN    ({s})
            \\  RAVINE_GVPROXY    ({s})
            \\
        , .{
            if (status.base_disk_ok) "ok" else "MISSING",
            if (status.kernel_ok) "ok" else "MISSING",
            if (status.libkrun_ok) "ok" else "MISSING",
            if (status.gvproxy_ok) "ok" else "MISSING",
        });
        std.process.exit(1);
    }

    try runLinuxVmAcceptance(init.gpa, init.io);
}
