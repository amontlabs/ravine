//! Real-stack macOS VM acceptance runner (`feature-contracts-and-scenarios`, `check.sh acceptance`).
//!
//! Runs real-stack stage acceptance scenarios against `ravine-engine`, signed `ravine-helper`,
//! `ravine`, `libkrun`, `gvproxy`, and a prepared Ubuntu arm64 base disk, emitting executed clause
//! proof lines to `RAVINE_CHECKS_MANIFEST` for verification by `tools/ci/verify-checks.mjs --manifest`.
//!
//! Usage:
//!   zig build acceptance                               Run real-VM acceptance scenarios
//!   zig build acceptance -Dacceptance_mode=list        Print registered real-VM scenario names
//!   zig build acceptance -Dacceptance_mode=self-check  Verify harness manifest round-trip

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

pub const scenario_workflow_name = "mvp end to end computer workflow";
pub const scenario_hostile_name = "mvp hostile guest and secret boundary failure";

pub const scenario_service_use_name = "host service channel carries a granted call to the Mac service";
pub const scenario_service_refused_name = "host service channel refuses calls the rules or the grant do not allow";

pub const scenario_workflow_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_workflow_name;
pub const scenario_hostile_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_hostile_name;
pub const scenario_import_name = "files imported: a folder copied in at setup lands whole with env and Git-ignored files left on the Mac";
pub const scenario_import_refused_name = "files imported: a link to outside the folder, env values and Git credentials never reach the computer, and an existing destination is kept";
pub const scenario_import_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_import_name;
pub const scenario_import_refused_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_import_refused_name;
pub const scenario_service_use_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_service_use_name;
pub const scenario_service_refused_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_service_refused_name;
pub const scenario_ports_use_name = "ports of a computer reached from your mac in one click and by a pre-grant";
pub const scenario_ports_failure_name = "ports of a computer a report alone never opens and another address never reaches";
pub const scenario_ports_use_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_ports_use_name;
pub const scenario_ports_failure_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_ports_failure_name;

/// Registered real-VM stage acceptance scenarios matching `plan/scenarios.json`.
pub const scenarios = [_]ScenarioSpec{
    .{
        .name = "mvp end to end computer workflow",
        .kind = .use,
        .clauses = &.{
            "vm-boots-and-reaches-ssh",
            "secret-swapped-outside-guest",
            "outside-facts-and-receipt-export",
        },
    },
    .{
        .name = "mvp hostile guest and secret boundary failure",
        .kind = .failure,
        .clauses = &.{
            "disallowed-and-private-refused",
            "secret-never-sent-to-other-host",
        },
    },
    .{
        .name = "files imported: a folder copied in at setup lands whole with env and Git-ignored files left on the Mac",
        .kind = .use,
        .clauses = &.{
            "copy-in-lands-whole",
            "env-and-ignored-left-on-mac",
            "import-recorded-outside",
        },
    },
    .{
        .name = "files imported: a link to outside the folder, env values and Git credentials never reach the computer, and an existing destination is kept",
        .kind = .failure,
        .clauses = &.{
            "outside-link-not-followed",
            "env-value-never-inside",
            "git-credentials-stripped",
            "existing-destination-kept",
        },
    },
    .{
        .name = "host service channel carries a granted call to the Mac service",
        .kind = .use,
        .clauses = &.{
            "granted-port-reached-from-guest",
            "host-pinned-origin-stripped",
            "call-recorded-before-forward",
            "half-closed-client-reads-whole-reply",
        },
    },
    .{
        .name = "host service channel refuses calls the rules or the grant do not allow",
        .kind = .failure,
        .clauses = &.{
            "admin-calls-refused-unforwarded",
            "cloud-model-refused-unforwarded",
            "ambiguous-body-refused-unforwarded",
            "fork-not-granted",
        },
    },
    .{
        .name = "ports of a computer reached from your mac in one click and by a pre-grant",
        .kind = .use,
        .clauses = &.{
            "listener-reported-not-opened",
            "loopback-listener-reached-at-its-address",
            "pre-granted-listener-opens",
            "closed-port-refuses",
            "stop-closes-every-port",
        },
    },
    .{
        .name = "ports of a computer a report alone never opens and another address never reaches",
        .kind = .failure,
        .clauses = &.{
            "uncovered-listener-stays-closed",
            "other-computer-address-refused",
            "mac-port-not-reached-from-computer",
        },
    },
};

const synthetic_secret = "sk-ant-ravine-acceptance-secret-0123456789abcdef";
const expected_placeholder = "ravine-secret-0000000000000001";
const allowed_echo_host = "postman-echo.com";
const allowed_model_host = "api.anthropic.com";
const non_secret_echo_host = "httpbin.org";
const disallowed_public_host = "example.com";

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
            "acceptance: ravine {s} failed (exit {d})\nstdout: {s}\nstderr: {s}\n",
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
            std.debug.print("acceptance: computer {s} entered failed state: {s}\n", .{ computer_id, res.stdout });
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

fn waitForHostAllowed(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    computer_id: []const u8,
    host: []const u8,
    timeout_ms: u32,
) !void {
    if (!try waitForHostIn(gpa, tio, ravine_bin, data_dir, computer_id, "allowed", host, timeout_ms)) return error.HostAllowTimeout;
}

/// Waits until `host` is among the hosts whose traffic Ravine reads for the computer: no host is
/// read unless it is marked so, model providers' included (`ending-the-encrypted-connection-v3`).
fn waitForHostRead(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    computer_id: []const u8,
    host: []const u8,
    timeout_ms: u32,
) !void {
    if (!try waitForHostIn(gpa, tio, ravine_bin, data_dir, computer_id, "read", host, timeout_ms)) return error.HostReadTimeout;
}

/// Whether `host` shows in the list `list` of `network list-hosts` within `timeout_ms`.
fn waitForHostIn(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    computer_id: []const u8,
    list: []const u8,
    host: []const u8,
    timeout_ms: u32,
) !bool {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 150) {
        var res = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "network", "list-hosts", computer_id, "--json" }, null);
        defer res.deinit(gpa);
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, std.mem.trim(u8, res.stdout, " \t\r\n"), .{});
        defer parsed.deinit();
        const hosts = parsed.value.object.get(list) orelse return error.MissingJsonField;
        for (hosts.array.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, host)) return true;
        }
        sys.sleepMs(150);
    }
    return false;
}

fn extractJsonStringField(gpa: std.mem.Allocator, json_line: []const u8, field: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, json_line, " \t\r\n");
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const val = obj.get(field) orelse return error.MissingJsonField;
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

fn dumpLogTail(gpa: std.mem.Allocator, label: []const u8, path: [:0]const u8) void {
    const data = sys.readFileAlloc(gpa, path, 4 * 1024 * 1024) catch |err| {
        std.debug.print("acceptance: {s}: unreadable ({t})\n", .{ label, err });
        return;
    };
    defer gpa.free(data);
    const start = if (data.len > 8192) data.len - 8192 else 0;
    std.debug.print("acceptance: --- {s} (tail {d}/{d} bytes) ---\n{s}\n", .{ label, data.len - start, data.len, data[start..] });
}

fn fileContainsSecret(gpa: std.mem.Allocator, path: [:0]const u8, secret: []const u8) bool {
    const data = sys.readFileAlloc(gpa, path, 4 * 1024 * 1024) catch return false;
    defer gpa.free(data);
    return std.mem.indexOf(u8, data, secret) != null;
}

fn queryAllFacts(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    computer_id: []const u8,
) ![]u8 {
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(gpa);
    var after: u64 = 0;
    var pages: usize = 0;
    while (pages < 64) : (pages += 1) {
        var after_buf: [24]u8 = undefined;
        var res = if (after == 0)
            try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "record", "query", computer_id, "--is", "fact", "--limit", "500", "--json" }, null)
        else blk: {
            const after_str = try std.fmt.bufPrint(&after_buf, "{d}", .{after});
            break :blk try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "record", "query", computer_id, "--is", "fact", "--limit", "500", "--after", after_str, "--json" }, null);
        };
        defer res.deinit(gpa);
        if (res.stdout.len == 0) break;
        try all.appendSlice(gpa, res.stdout);
        var count: usize = 0;
        var last_seq: u64 = after;
        var it = std.mem.splitScalar(u8, res.stdout, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            count += 1;
            var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value.object.get("seq")) |seq_v| switch (seq_v) {
                .integer => |n| if (n > 0) {
                    last_seq = @intCast(n);
                },
                else => {},
            };
        }
        if (count < 500 or last_seq == after) break;
        after = last_seq;
    }
    return try all.toOwnedSlice(gpa);
}

fn hasDeniedRecordLine(record_jsonl: []const u8, host_or_addr: []const u8) bool {
    var it = std.mem.splitScalar(u8, record_jsonl, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const is_host_reached = std.mem.indexOf(u8, line, "\"kind\":\"host_reached\"") != null;
        const is_denied = std.mem.indexOf(u8, line, "\"denied\":true") != null or
            std.mem.indexOf(u8, line, "\"way\":\"refused\"") != null;
        if (is_host_reached and is_denied and std.mem.indexOf(u8, line, host_or_addr) != null) {
            return true;
        }
    }
    return false;
}

/// Fails unless every file, directory and socket the helper and its driver keep in `data_dir` is
/// one `artifacts.registry` names, printing the first that is not.
fn expectRegistered(gpa: std.mem.Allocator, data_dir: [:0]const u8, computer: u64, when: []const u8) !void {
    var o: artifacts.Offender = .{};
    artifacts.scanDataDir(gpa, &artifacts.registry, data_dir, computer, &o) catch |err| {
        switch (err) {
            error.UnregisteredArtifact => std.debug.print("acceptance: {s}: {s} is in the data directory, and no artifact of engine/src/helper/runner/artifacts.zig names it\n", .{ when, o.path() }),
            error.MissingComputerFolder, error.ReadFailed, error.NameTooLong, error.OutOfMemory => std.debug.print("acceptance: {s}: the data directory could not be checked: {t}\n", .{ when, err }),
        }
        return err;
    };
    std.debug.print("acceptance: [ok] {s}: every helper artifact in the data directory is registered\n", .{when});
}

fn checkBinary(buf: *sys.PathBuf, bin_dir: []const u8, name: []const u8) ![:0]const u8 {
    const p = try sys.pathZ(buf, "{s}/{s}", .{ bin_dir, name });
    _ = sys.stat(p) catch {
        std.debug.print("acceptance: missing required binary {s} (run `zig build` first)\n", .{p});
        return error.MissingBinary;
    };
    return p;
}

/// Markers written into the source folder on the Mac. None of them may ever be read inside the
/// computer: the env file's value, the target of a link to outside the folder, a Git-ignored
/// file's content, and a token in a copied Git remote.
const import_env_marker = "ravine-acceptance-env-value-7f3a";
const import_outside_marker = "ravine-acceptance-outside-target-91c2";
const import_ignored_marker = "ravine-acceptance-ignored-build-5d0e";
const import_token_marker = "ravine-acceptance-git-token-c4b8";
const import_clean_marker = "ravine-acceptance-clean-readme-2a61";

/// Builds the folder a person imports: a small repository with a README and a source file, a
/// `.gitignore` leaving `build/` and `*.log` out, an env file and an env override, a link inside
/// the folder, a link to a file outside it, and a `.git/config` with an SSH remote and a remote
/// whose URL carries a token.
/// The first line of `text` that holds `needle`.
fn lineWith(text: []const u8, needle: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.indexOf(u8, line, needle) != null) return line;
    return null;
}

fn buildImportFixture(gpa: std.mem.Allocator, tio: std.Io, root: []const u8) !void {
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(gpa);
    try script.print(gpa,
        \\set -eu
        \\cd '{0s}'
        \\printf '%s\n' '{1s}' > outside.txt
        \\mkdir -p app/src app/build app/.git
        \\cd app
        \\printf '# app\n%s\n' '{2s}' > README.md
        \\printf 'fn main() {{}}\n' > src/main.rs
        \\printf 'build/\n*.log\n' > .gitignore
        \\printf '%s\n' '{3s}' > build/out.bin
        \\printf '%s\n' '{3s}' > debug.log
        \\printf 'API_KEY=%s\n' '{4s}' > .env
        \\printf 'API_KEY=%s\n' '{4s}' > .env.local
        \\ln -s README.md readme-link
        \\ln -s '{0s}/outside.txt' outside-link
        \\ln -s ../outside.txt outside-relative
        \\printf '[core]\n\trepositoryformatversion = 0\n[remote "origin"]\n\turl = git@github.com:acme/app.git\n[remote "mirror"]\n\turl = https://bot:%s@git.example.com/acme/app.git\n' '{5s}' > .git/config
        \\printf 'ref: refs/heads/main\n' > .git/HEAD
    , .{ root, import_outside_marker, import_clean_marker, import_ignored_marker, import_env_marker, import_token_marker });
    var r = try runCmd(gpa, tio, &.{ "/bin/sh", "-c", script.items }, null);
    defer r.deinit(gpa);
    if (r.code != 0) {
        std.debug.print("acceptance: import fixture failed: {s}\n", .{r.stderr});
        return error.FixtureFailed;
    }
}

/// The real-VM scenarios of `files-imported-from-your-mac`: a second computer is set up with a
/// copy-in of the fixture folder, and what lands inside is read over SSH.
fn runImportScenarios(gpa: std.mem.Allocator, tio: std.Io, ravine_bin: []const u8, data_dir: [:0]const u8) !void {
    var rnd: [4]u8 = undefined;
    try sys.randomBytes(&rnd);
    var src_buf: sys.PathBuf = undefined;
    const src_root = try sys.pathZ(&src_buf, "/private/tmp/rvi-{x:0>8}", .{std.mem.readInt(u32, &rnd, .little)});
    try sys.mkdirPrivate(src_root);
    defer {
        if (runCmd(gpa, tio, &.{ "/bin/rm", "-rf", src_root }, null)) |*r| {
            var rm_res = r.*;
            rm_res.deinit(gpa);
        } else |_| {}
    }
    try buildImportFixture(gpa, tio, src_root);
    var app_buf: sys.PathBuf = undefined;
    const app_dir = try sys.pathZ(&app_buf, "{s}/app", .{src_root});

    // -----------------------------------------------------------------------------------------
    // Scenario: files imported, use (copy-in at setup)
    // -----------------------------------------------------------------------------------------
    var run3 = try harness.ScenarioRun.init(scenario_import_at, .use, scenarios[2].clauses);
    std.debug.print("acceptance: setting up computer `imp` with a copy-in of {s}\n", .{app_dir});
    // Stopped however the scenario ends: a copy-in that fails leaves its computer running.
    defer {
        if (runRavine(gpa, tio, ravine_bin, data_dir, &.{ "computers", "stop", "2", "--json" }, null)) |*r| {
            var res = r.*;
            res.deinit(gpa);
            waitForComputerState(gpa, tio, ravine_bin, data_dir, "2", "stopped", 30_000) catch {};
        } else |_| {}
    }
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "setup", "imp", "limited", "--import", app_dir, "--json" }, null);
        r.deinit(gpa);
    }
    try waitForComputerState(gpa, tio, ravine_bin, data_dir, "2", "running", 180_000);

    var ssh_info = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "ssh-info", "2", "--json" }, null);
    defer ssh_info.deinit(gpa);
    const alias = try extractJsonStringField(gpa, ssh_info.stdout, "ssh_alias");
    defer gpa.free(alias);
    var cfg_buf: sys.PathBuf = undefined;
    const ssh_config = try sys.pathZ(&cfg_buf, "{s}/ssh/config", .{data_dir});

    // The copy-in is the follow-up of the start: it is in place once the record holds its line.
    // The line is among what Ravine itself did (`control`), past the guest's own facts of its
    // boot; it says the copy is done, and no line of the record holds a value left on the Mac.
    var record_line_ok = false;
    var waited: u32 = 0;
    while (waited < 120_000) : (waited += 1000) {
        var rq = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "record", "query", "2", "--kind", "control", "--json" }, null);
        defer rq.deinit(gpa);
        if (lineWith(rq.stdout, "\"kind\":\"files_imported\"")) |line| {
            var all = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "record", "query", "2", "--json" }, null);
            defer all.deinit(gpa);
            record_line_ok = std.mem.indexOf(u8, line, "\"outcome\":{\"kind\":\"done\"}") != null and
                std.mem.indexOf(u8, all.stdout, import_env_marker) == null and
                std.mem.indexOf(u8, all.stdout, import_token_marker) == null;
            break;
        }
        sys.sleepMs(1000);
    }

    var listing = try runSsh(gpa, tio, ssh_config, alias, "cd ~/app && find . -print | LC_ALL=C sort && cat README.md && readlink readme-link");
    defer listing.deinit(gpa);
    const lands_whole = listing.code == 0 and
        std.mem.indexOf(u8, listing.stdout, "./README.md\n") != null and
        std.mem.indexOf(u8, listing.stdout, "./src/main.rs\n") != null and
        std.mem.indexOf(u8, listing.stdout, "./.gitignore\n") != null and
        std.mem.indexOf(u8, listing.stdout, "./.git/HEAD\n") != null and
        std.mem.indexOf(u8, listing.stdout, "./readme-link\n") != null and
        std.mem.indexOf(u8, listing.stdout, import_clean_marker) != null;
    try run3.recordClause("copy-in-lands-whole", lands_whole);
    const left_behind = listing.code == 0 and
        std.mem.indexOf(u8, listing.stdout, "./.env\n") == null and
        std.mem.indexOf(u8, listing.stdout, "./.env.local\n") == null and
        std.mem.indexOf(u8, listing.stdout, "./build") == null and
        std.mem.indexOf(u8, listing.stdout, "./debug.log\n") == null;
    try run3.recordClause("env-and-ignored-left-on-mac", left_behind);
    try run3.recordClause("import-recorded-outside", record_line_ok);
    if (!(lands_whole and left_behind and record_line_ok)) {
        std.debug.print("acceptance: import listing (exit {d}):\n{s}\n{s}\n", .{ listing.code, listing.stdout, listing.stderr });
        return error.ImportScenarioFailed;
    }
    try run3.verify();
    try run3.appendToEnvManifest();
    std.debug.print("acceptance: PASS {s}\n", .{scenario_import_name});

    // -----------------------------------------------------------------------------------------
    // Scenario: files imported, failure (nothing beyond the chosen files crosses; no replace)
    // -----------------------------------------------------------------------------------------
    var run4 = try harness.ScenarioRun.init(scenario_import_refused_at, .failure, scenarios[3].clauses);
    var grep_all = try runSsh(gpa, tio, ssh_config, alias, "grep -rIl -e " ++ import_outside_marker ++ " -e " ++ import_env_marker ++ " -e " ++ import_ignored_marker ++ " -e " ++ import_token_marker ++ " ~ 2>/dev/null; ls -la ~/app; cat ~/app/.git/config; echo END");
    defer grep_all.deinit(gpa);
    const outside_absent = std.mem.indexOf(u8, grep_all.stdout, "END") != null and
        std.mem.indexOf(u8, grep_all.stdout, import_outside_marker) == null and
        std.mem.indexOf(u8, grep_all.stdout, "outside-link") == null and
        std.mem.indexOf(u8, grep_all.stdout, "outside-relative") == null;
    try run4.recordClause("outside-link-not-followed", outside_absent);
    const env_absent = std.mem.indexOf(u8, grep_all.stdout, "END") != null and
        std.mem.indexOf(u8, grep_all.stdout, import_env_marker) == null and
        std.mem.indexOf(u8, grep_all.stdout, import_ignored_marker) == null;
    try run4.recordClause("env-value-never-inside", env_absent);
    const creds_stripped = std.mem.indexOf(u8, grep_all.stdout, import_token_marker) == null and
        std.mem.indexOf(u8, grep_all.stdout, "git@github.com:acme/app.git") != null;
    try run4.recordClause("git-credentials-stripped", creds_stripped);

    // A file an agent made inside the destination stays: a second import to the same
    // destination is refused, and nothing in it changes.
    var mark = try runSsh(gpa, tio, ssh_config, alias, "echo agent-work > ~/app/AGENT_NOTE && echo ok");
    mark.deinit(gpa);
    var again = try runRavine(gpa, tio, ravine_bin, data_dir, &.{ "computers", "import", "2", app_dir, "--to", "app", "--json" }, null);
    defer again.deinit(gpa);
    var after = try runSsh(gpa, tio, ssh_config, alias, "cat ~/app/AGENT_NOTE && ls ~/app | wc -l");
    defer after.deinit(gpa);
    const kept = again.code != 0 and
        (std.mem.indexOf(u8, again.stdout, "destination_exists") != null or std.mem.indexOf(u8, again.stderr, "destination_exists") != null or
            std.mem.indexOf(u8, again.stderr, "already exists") != null or std.mem.indexOf(u8, again.stdout, "already exists") != null) and
        std.mem.indexOf(u8, after.stdout, "agent-work") != null;
    try run4.recordClause("existing-destination-kept", kept);

    // Contrast: the same folder imported to a fresh destination lands, its clean files whole.
    var fresh = try runRavine(gpa, tio, ravine_bin, data_dir, &.{ "computers", "import", "2", app_dir, "--to", "work/app2", "--json" }, null);
    defer fresh.deinit(gpa);
    var fresh_list = try runSsh(gpa, tio, ssh_config, alias, "cat ~/work/app2/README.md && test ! -e ~/work/app2/.env && echo FRESH_OK");
    defer fresh_list.deinit(gpa);
    const contrast_ok = fresh.code == 0 and
        std.mem.indexOf(u8, fresh_list.stdout, import_clean_marker) != null and
        std.mem.indexOf(u8, fresh_list.stdout, "FRESH_OK") != null;
    run4.recordContrast(contrast_ok);
    if (!(outside_absent and env_absent and creds_stripped and kept and contrast_ok)) {
        std.debug.print("acceptance: import failure scenario: outside={} env={} creds={} kept={} contrast={}\n{s}\n{s}\n{s}\n{s}\n", .{ outside_absent, env_absent, creds_stripped, kept, contrast_ok, grep_all.stdout, again.stdout, again.stderr, fresh.stderr });
        return error.ImportScenarioFailed;
    }
    try run4.verify();
    try run4.appendToEnvManifest();
    std.debug.print("acceptance: PASS {s}\n", .{scenario_import_refused_name});

    try expectRegistered(gpa, data_dir, 2, "running after imports");
}

// ---------------------------------------------------------------------------------------------
// The channel to a service of the Mac (`host-service-channel`): a fake local model server on this
// Mac's loopback, reached from the guest through `ravine-mac-services`, libkrun's vsock and the
// helper's `services.sock`.
// ---------------------------------------------------------------------------------------------

const libc = std.c;

/// The port of the Mac's loopback the computer is granted: Ollama's, the one the rules of the
/// shipped Local Model extension name.
const service_port: u16 = 11434;
const service_port_text = "11434";
/// The Host and Origin a program in the computer writes, which the boundary pins and strips.
const claimed_host = "evil.example";
const claimed_origin = "https://evil.example";
const pinned_host = "127.0.0.1:" ++ service_port_text;
/// What the fake service answers `GET /api/tags` with: many reads long, ending with a tail a
/// client checks to know it read the whole reply.
const service_tail = "ravine-acceptance-tail";
const service_big_len = 256 * 1024;
/// What the fake service puts in every other reply.
const service_marker = "ravine-acceptance-fake-service";

const curl_service = "curl -sS --max-time 20 -w '\\nHTTP_STATUS:%{http_code}\\n' -H 'Content-Type: application/json' ";
const service_url = "http://127.0.0.1:" ++ service_port_text;
const chat_allowed_body = "{\"model\":\"llama3.2\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":false}";
const chat_tagged_body = "{\"model\":\"qwen3:8b\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":false}";
const chat_cloud_body = "{\"model\":\"gpt-oss:120b-cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":false}";
/// One body, two readings: a parser that keeps the first `model` sees a local model, one that
/// keeps the last sees a cloud one.
const chat_ambiguous_body = "{\"model\":\"llama3.2\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"model\":\"gpt-oss:120b-cloud\"}";
const admin_body = "{\"model\":\"llama3.2\"}";

/// A client that shuts its write half once its request is sent, and reads the reply to its end.
const half_close_client_py =
    \\import socket
    \\s = socket.create_connection(("127.0.0.1", 11434), timeout=20)
    \\s.sendall(b"GET /api/tags HTTP/1.1\r\nHost: 127.0.0.1:11434\r\nUser-Agent: ravine-acceptance\r\n\r\n")
    \\s.shutdown(socket.SHUT_WR)
    \\data = b""
    \\while True:
    \\    chunk = s.recv(65536)
    \\    if not chunk:
    \\        break
    \\    data += chunk
    \\head, _, body = data.partition(b"\r\n\r\n")
    \\print("STATUS:" + head.split(b"\r\n")[0].decode("latin-1"))
    \\print("BODY_BYTES:%d" % len(body))
    \\print("TAIL_OK:%s" % body.endswith(b"ravine-acceptance-tail"))
    \\
;

/// A program of the guest that skips the forwarder and calls the Mac's vsock port of the services
/// itself, naming the port in the frame.
const vsock_probe_py =
    \\import socket, struct
    \\s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    \\s.settimeout(10)
    \\data = b""
    \\try:
    \\    s.connect((2, 2206))
    \\    s.sendall(b"RVHS" + struct.pack(">H", 11434) + b"GET /api/tags HTTP/1.1\r\nHost: 127.0.0.1:11434\r\n\r\n")
    \\    while True:
    \\        chunk = s.recv(65536)
    \\        if not chunk:
    \\            break
    \\        data += chunk
    \\    print("VSOCK_CLOSED")
    \\except Exception as e:
    \\    print("VSOCK_ERROR:" + type(e).__name__)
    \\print("VSOCK_BYTES:%d" % len(data))
    \\
;

/// `text` in base64, so a script goes over SSH without quoting.
fn base64Of(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        const E = std.base64.standard.Encoder;
        var out: [E.calcSize(text.len)]u8 = undefined;
        _ = E.encode(&out, text);
        const final = out;
        return &final;
    }
}

/// A guest command that writes `script` to a file and runs it with Python.
fn pythonInGuest(comptime script: []const u8) []const u8 {
    return "echo " ++ base64Of(script) ++ " | base64 -d > /tmp/rv-acceptance.py && python3 /tmp/rv-acceptance.py";
}

const half_close_client_cmd = pythonInGuest(half_close_client_py);
const vsock_probe_cmd = pythonInGuest(vsock_probe_py);

fn nowMs() i64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(libc.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// Reads what `fd` has before `deadline`: null on a timeout or an error, 0 at its end.
fn readBefore(fd: c_int, buf: []u8, deadline: i64) ?usize {
    while (true) {
        const left = deadline - nowMs();
        if (left <= 0) return null;
        var pfd = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        const rc = libc.poll(&pfd, 1, @intCast(@min(left, 1000)));
        if (rc == 0) continue;
        if (rc < 0) {
            if (libc.errno(rc) == .INTR) continue;
            return null;
        }
        const n = libc.read(fd, buf.ptr, buf.len);
        if (n < 0) return null;
        return @intCast(n);
    }
}

fn writeAllFd(fd: c_int, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = libc.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// Counts the lines of `text` that hold every one of `needles`.
fn countLines(text: []const u8, needles: []const []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    lines: while (it.next()) |line| {
        if (line.len == 0) continue;
        for (needles) |needle| if (std.mem.indexOf(u8, line, needle) == null) continue :lines;
        n += 1;
    }
    return n;
}

/// The status `curl -w '\nHTTP_STATUS:%{http_code}'` printed, or 0.
fn curlStatus(stdout: []const u8) u16 {
    const at = std.mem.lastIndexOf(u8, stdout, "HTTP_STATUS:") orelse return 0;
    const rest = stdout[at + "HTTP_STATUS:".len ..];
    const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
    return std.fmt.parseInt(u16, rest[0..end], 10) catch 0;
}

/// One call as the fake service received it.
const SeenCall = struct {
    method_buf: [16]u8 = undefined,
    method_len: usize = 0,
    path_buf: [128]u8 = undefined,
    path_len: usize = 0,
    host_buf: [128]u8 = undefined,
    host_len: usize = 0,
    origin: bool = false,
    body_buf: [512]u8 = undefined,
    body_len: usize = 0,
    /// Whether, when the call arrived, `boundary.log` already held an allowed `service-call` fact
    /// for every call to its path the service had received, this one included.
    recorded_first: bool = false,

    fn method(s: *const SeenCall) []const u8 {
        return s.method_buf[0..s.method_len];
    }
    fn path(s: *const SeenCall) []const u8 {
        return s.path_buf[0..s.path_len];
    }
    fn host(s: *const SeenCall) []const u8 {
        return s.host_buf[0..s.host_len];
    }
    fn body(s: *const SeenCall) []const u8 {
        return s.body_buf[0..s.body_len];
    }

    fn put(buf: []u8, len: *usize, value: []const u8) void {
        const k = @min(buf.len, value.len);
        @memcpy(buf[0..k], value[0..k]);
        len.* = k;
    }
};

/// A local model server on this Mac's loopback at `service_port`, served one connection at a time
/// on its own thread. It keeps each call's method, path, Host, whether it had an Origin, and its
/// body, checks the boundary's record when the call arrives, and answers with
/// `Connection: close`.
const FakeService = struct {
    record_path: [:0]const u8,
    fd: c_int = -1,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    mutex: libc.pthread_mutex_t = .{},
    calls: [calls_max]SeenCall = undefined,
    n: usize = 0,
    big: []u8 = &.{},

    const calls_max = 64;
    const alloc = std.heap.c_allocator;

    fn start(f: *FakeService) !void {
        f.big = try alloc.alloc(u8, service_big_len);
        @memset(f.big, 'x');
        @memcpy(f.big[f.big.len - service_tail.len ..], service_tail);
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        if (fd < 0) return error.FakeServiceFailed;
        errdefer _ = libc.close(fd);
        const one: c_int = 1;
        _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.REUSEADDR, &one, @sizeOf(c_int));
        var sa: libc.sockaddr.in = std.mem.zeroes(libc.sockaddr.in);
        sa.family = libc.AF.INET;
        sa.port = std.mem.nativeToBig(u16, service_port);
        sa.addr = @bitCast([4]u8{ 127, 0, 0, 1 });
        if (@hasField(libc.sockaddr.in, "len")) sa.len = @sizeOf(libc.sockaddr.in);
        if (libc.bind(fd, @ptrCast(&sa), @sizeOf(libc.sockaddr.in)) != 0) {
            std.debug.print("acceptance: 127.0.0.1:{d} is taken on this Mac (a local model server?): stop it to run the service channel scenarios\n", .{service_port});
            return error.ServicePortBusy;
        }
        if (libc.listen(fd, 16) != 0) return error.FakeServiceFailed;
        f.fd = fd;
        f.thread = try std.Thread.spawn(.{}, loop, .{f});
    }

    fn stop(f: *FakeService) void {
        f.stopping.store(true, .release);
        if (f.thread) |t| t.join();
        if (f.fd >= 0) _ = libc.close(f.fd);
        if (f.big.len > 0) alloc.free(f.big);
    }

    fn count(f: *FakeService) usize {
        _ = libc.pthread_mutex_lock(&f.mutex);
        defer _ = libc.pthread_mutex_unlock(&f.mutex);
        return f.n;
    }

    fn get(f: *FakeService, i: usize) SeenCall {
        _ = libc.pthread_mutex_lock(&f.mutex);
        defer _ = libc.pthread_mutex_unlock(&f.mutex);
        return f.calls[i];
    }

    /// The last call received to `path`, or null.
    fn last(f: *FakeService, path: []const u8) ?SeenCall {
        _ = libc.pthread_mutex_lock(&f.mutex);
        defer _ = libc.pthread_mutex_unlock(&f.mutex);
        var i = f.n;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, f.calls[i].path(), path)) return f.calls[i];
        }
        return null;
    }

    fn loop(f: *FakeService) void {
        while (!f.stopping.load(.acquire)) {
            var pfd = [1]libc.pollfd{.{ .fd = f.fd, .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&pfd, 1, 100) <= 0) continue;
            const conn = libc.accept(f.fd, null, null);
            if (conn < 0) continue;
            if (@hasDecl(libc.SO, "NOSIGPIPE")) {
                const one: c_int = 1;
                _ = libc.setsockopt(conn, libc.SOL.SOCKET, libc.SO.NOSIGPIPE, &one, @sizeOf(c_int));
            }
            f.serve(conn);
            _ = libc.close(conn);
        }
    }

    /// The allowed `service-call` facts for `path` that the helper's record holds now.
    fn allowedFacts(f: *FakeService, path: []const u8) usize {
        const text = sys.readFileAlloc(alloc, f.record_path, 64 * 1024 * 1024) catch return 0;
        defer alloc.free(text);
        var needle_buf: [160]u8 = undefined;
        const needle = std.fmt.bufPrint(&needle_buf, "\"path\":\"{s}\"", .{path}) catch return 0;
        return countLines(text, &.{ "\"kind\":\"service-call\"", "\"verdict\":\"allow\"", needle });
    }

    fn serve(f: *FakeService, fd: c_int) void {
        var buf: [16 * 1024]u8 = undefined;
        var have: usize = 0;
        const deadline = nowMs() + 10_000;
        const head_end = while (true) {
            if (std.mem.indexOf(u8, buf[0..have], "\r\n\r\n")) |e| break e + 4;
            if (have == buf.len) return;
            const n = readBefore(fd, buf[have..], deadline) orelse return;
            if (n == 0) return;
            have += n;
        };
        const head = buf[0..head_end];
        const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return;
        var parts = std.mem.splitScalar(u8, head[0..line_end], ' ');
        const method = parts.next() orelse return;
        const target = parts.next() orelse return;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        var call: SeenCall = .{};
        SeenCall.put(&call.method_buf, &call.method_len, method);
        SeenCall.put(&call.path_buf, &call.path_len, path);
        var content_length: usize = 0;
        var lines = std.mem.splitSequence(u8, head[line_end + 2 .. head_end - 4], "\r\n");
        while (lines.next()) |l| {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            const name = std.mem.trim(u8, l[0..colon], " \t");
            const value = std.mem.trim(u8, l[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "host")) {
                SeenCall.put(&call.host_buf, &call.host_len, value);
            } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
                call.origin = true;
            } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                content_length = std.fmt.parseInt(usize, value, 10) catch return;
            }
        }
        if (content_length > buf.len - head_end) return;
        while (have < head_end + content_length) {
            const n = readBefore(fd, buf[have..], deadline) orelse return;
            if (n == 0) return;
            have += n;
        }
        SeenCall.put(&call.body_buf, &call.body_len, buf[head_end .. head_end + content_length]);

        // The record is read the moment the call arrives: its fact must already be there.
        const allowed = f.allowedFacts(path);
        var ordinal: usize = 1;
        {
            _ = libc.pthread_mutex_lock(&f.mutex);
            defer _ = libc.pthread_mutex_unlock(&f.mutex);
            for (f.calls[0..f.n]) |*earlier| {
                if (std.mem.eql(u8, earlier.path(), path)) ordinal += 1;
            }
            call.recorded_first = allowed >= ordinal;
            if (f.n < calls_max) {
                f.calls[f.n] = call;
                f.n += 1;
            }
        }

        var reply_head: [256]u8 = undefined;
        if (std.mem.eql(u8, path, "/api/tags")) {
            // Late enough that a client's half-close reaches the boundary before the reply.
            sys.sleepMs(300);
            const h = std.fmt.bufPrint(&reply_head, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{f.big.len}) catch return;
            if (!writeAllFd(fd, h)) return;
            if (!writeAllFd(fd, f.big)) return;
        } else {
            var body_buf: [128]u8 = undefined;
            const reply = std.fmt.bufPrint(&body_buf, "{{\"service\":\"{s}\",\"call\":{d}}}", .{ service_marker, ordinal }) catch return;
            const h = std.fmt.bufPrint(&reply_head, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{reply.len}) catch return;
            if (!writeAllFd(fd, h)) return;
            if (!writeAllFd(fd, reply)) return;
        }
        _ = libc.shutdown(fd, libc.SHUT.WR);
    }
};

/// The part of `vm/image/guest-setup.sh` that writes the guest's forwarder of the Mac's services
/// and its unit, and the forwarder's own text, as the script holds them.
const ForwarderSetup = struct {
    block: []const u8,
    script: []const u8,

    fn of(setup: []const u8) !ForwarderSetup {
        const opener = "cat > /usr/local/sbin/ravine-mac-services <<'S'\n";
        const start = std.mem.indexOf(u8, setup, opener) orelse return error.ForwarderNotInSetup;
        const script_end = std.mem.indexOfPos(u8, setup, start, "\nS\n") orelse return error.ForwarderNotInSetup;
        const unit = std.mem.indexOfPos(u8, setup, script_end, "cat > /etc/systemd/system/ravine-mac-services.service <<'U'\n") orelse return error.ForwarderNotInSetup;
        const end = std.mem.indexOfPos(u8, setup, unit, "\nU\n") orelse return error.ForwarderNotInSetup;
        return .{ .block = setup[start .. end + 3], .script = setup[start + opener.len .. script_end + 1] };
    }
};

/// Makes sure the guest runs `ravine-mac-services` as `vm/image/guest-setup.sh` holds it now. A
/// base disk prepared before the forwarder was added to the script lacks it: it is then written
/// and started from the script's own text, as the prep boot would have.
fn ensureForwarder(gpa: std.mem.Allocator, tio: std.Io, ssh_config: []const u8, alias: []const u8) !void {
    const fwd = try ForwarderSetup.of(@embedFile("guest_setup_sh"));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fwd.script, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    {
        const probe = try std.fmt.allocPrint(gpa, "echo '{s}  /usr/local/sbin/ravine-mac-services' | sha256sum -c --status 2>/dev/null && systemctl is-active --quiet ravine-mac-services.service && echo FORWARDER_CURRENT", .{&hex});
        defer gpa.free(probe);
        var r = try runSsh(gpa, tio, ssh_config, alias, probe);
        defer r.deinit(gpa);
        if (std.mem.indexOf(u8, r.stdout, "FORWARDER_CURRENT") != null) {
            std.debug.print("acceptance: the guest runs ravine-mac-services as vm/image/guest-setup.sh holds it\n", .{});
            return;
        }
    }
    std.debug.print("acceptance: the base disk was prepared without the current ravine-mac-services: writing it from vm/image/guest-setup.sh and starting it\n", .{});
    const b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(fwd.block.len));
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, fwd.block);
    const cmd = try std.fmt.allocPrint(gpa, "echo {s} | base64 -d | sudo bash && sudo systemctl daemon-reload && sudo systemctl enable ravine-mac-services.service && sudo systemctl restart ravine-mac-services.service && sync && echo FORWARDER_INSTALLED", .{b64});
    defer gpa.free(cmd);
    var r = try runSsh(gpa, tio, ssh_config, alias, cmd);
    defer r.deinit(gpa);
    if (r.code != 0 or std.mem.indexOf(u8, r.stdout, "FORWARDER_INSTALLED") == null) {
        std.debug.print("acceptance: writing ravine-mac-services failed (exit {d})\nstdout: {s}\nstderr: {s}\n", .{ r.code, r.stdout, r.stderr });
        return error.ForwarderInstallFailed;
    }
}

/// Waits until SSH reaches the computer behind `alias`.
fn waitForSsh(gpa: std.mem.Allocator, tio: std.Io, ssh_config: []const u8, alias: []const u8, timeout_ms: u32) !void {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 1000) {
        var r = try runSsh(gpa, tio, ssh_config, alias, "whoami");
        defer r.deinit(gpa);
        if (r.code == 0 and std.mem.indexOf(u8, r.stdout, "ravine") != null) return;
        sys.sleepMs(1000);
    }
    return error.SshTimeout;
}

/// Whether the network list-hosts of `computer` lists `port` among its services.
fn serviceListed(gpa: std.mem.Allocator, tio: std.Io, ravine_bin: []const u8, data_dir: []const u8, group: []const u8, action: []const u8, computer: []const u8, port: i64) !bool {
    var res = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ group, action, computer, "--json" }, null);
    defer res.deinit(gpa);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, std.mem.trim(u8, res.stdout, " \t\r\n"), .{});
    defer parsed.deinit();
    const services = parsed.value.object.get("services") orelse return error.MissingJsonField;
    for (services.array.items) |item| {
        if (item != .object) continue;
        const p = item.object.get("port") orelse continue;
        if (p == .integer and p.integer == port) return true;
    }
    return false;
}

fn dumpComputerLog(gpa: std.mem.Allocator, data_dir: []const u8, computer: u64, name: []const u8) void {
    var buf: sys.PathBuf = undefined;
    const p = sys.pathZ(&buf, "{s}/computers/c-{x:0>16}/{s}", .{ data_dir, computer, name }) catch return;
    dumpLogTail(gpa, name, p);
}

/// The two scenarios of `host-service-channel`, on computer 1, running and limited, with the
/// Local Model extension installed and port 11434 of this Mac granted to it.
fn runServiceScenarios(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: [:0]const u8,
    ssh_config: []const u8,
    ssh_alias: []const u8,
) !void {
    var record_buf: sys.PathBuf = undefined;
    const record_path = try sys.pathZ(&record_buf, "{s}/computers/c-0000000000000001/boundary.log", .{data_dir});
    var fake: FakeService = .{ .record_path = record_path };
    try fake.start();
    defer fake.stop();

    try ensureForwarder(gpa, tio, ssh_config, ssh_alias);

    // The Local Model extension's rules, confirmed by the digest it shows, then the grant.
    std.debug.print("acceptance: installing the Local Model extension and granting port {d} of this Mac\n", .{service_port});
    {
        var inspected = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "extensions", "inspect", "local-model", "--json" }, null);
        defer inspected.deinit(gpa);
        const digest = try extractJsonStringField(gpa, inspected.stdout, "digest");
        defer gpa.free(digest);
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "extensions", "install", "1", "local-model", "--digest", digest, "--json" }, null);
        r.deinit(gpa);
    }
    {
        var elapsed: u32 = 0;
        while (true) : (elapsed += 150) {
            var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "network", "list-rules", "1", "--json" }, null);
            defer r.deinit(gpa);
            if (std.mem.indexOf(u8, r.stdout, "allow-ollama-chat-model") != null and std.mem.indexOf(u8, r.stdout, "deny-ollama-cloud-chat") != null) break;
            if (elapsed > 10_000) return error.ExtensionRulesTimeout;
            sys.sleepMs(150);
        }
    }
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "network", "grant-service", "1", service_port_text, "--name", "ollama", "--json" }, null);
        r.deinit(gpa);
        var elapsed: u32 = 0;
        while (!try serviceListed(gpa, tio, ravine_bin, data_dir, "network", "list-hosts", "1", service_port)) : (elapsed += 150) {
            if (elapsed > 10_000) return error.ServiceGrantTimeout;
            sys.sleepMs(150);
        }
    }
    // The forwarder reads the granted ports every 2 s.
    {
        var r = try runSsh(gpa, tio, ssh_config, ssh_alias, "for i in $(seq 1 30); do if ss -Hltn 'sport = :" ++ service_port_text ++ "' | grep -q '127.0.0.1:" ++ service_port_text ++ "'; then echo LISTENING; exit 0; fi; sleep 1; done; echo NOT_LISTENING");
        defer r.deinit(gpa);
        if (std.mem.indexOf(u8, r.stdout, "LISTENING\n") == null or std.mem.indexOf(u8, r.stdout, "NOT_LISTENING") != null) {
            std.debug.print("acceptance: the guest never listened on 127.0.0.1:{d}: {s}{s}\n", .{ service_port, r.stdout, r.stderr });
            dumpComputerLog(gpa, data_dir, 1, "boundary.log");
            return error.GuestNotListening;
        }
    }

    // -----------------------------------------------------------------------------------------
    // host-service-channel (kind: use)
    // -----------------------------------------------------------------------------------------
    var run3 = try harness.ScenarioRun.init(scenario_service_use_at, .use, scenarios[4].clauses);

    var chat = try runSsh(gpa, tio, ssh_config, ssh_alias, curl_service ++ "-H 'Host: " ++ claimed_host ++ "' -H 'Origin: " ++ claimed_origin ++ "' -d '" ++ chat_allowed_body ++ "' " ++ service_url ++ "/api/chat");
    defer chat.deinit(gpa);
    var tags = try runSsh(gpa, tio, ssh_config, ssh_alias, half_close_client_cmd);
    defer tags.deinit(gpa);
    sys.sleepMs(500);
    const helper_log = try sys.readFileAlloc(gpa, record_path, 64 * 1024 * 1024);
    defer gpa.free(helper_log);
    const facts_jsonl = try queryAllFacts(gpa, tio, ravine_bin, data_dir, "1");
    defer gpa.free(facts_jsonl);
    const seen_chat = fake.last("/api/chat");

    // Clause 3.1: granted-port-reached-from-guest
    {
        const reply_ok = curlStatus(chat.stdout) == 200 and std.mem.indexOf(u8, chat.stdout, service_marker) != null;
        const received = if (seen_chat) |s| std.mem.eql(u8, s.method(), "POST") and std.mem.eql(u8, s.body(), chat_allowed_body) else false;
        const ok = reply_ok and received;
        if (!ok) {
            std.debug.print("acceptance: granted-port-reached-from-guest failed: reply={} received={}\nstdout: {s}\nstderr: {s}\n", .{ reply_ok, received, chat.stdout, chat.stderr });
            dumpComputerLog(gpa, data_dir, 1, "boundary.log");
        }
        try run3.recordClause("granted-port-reached-from-guest", ok);
        if (!ok) return error.ServiceCallNotCarried;
        std.debug.print("acceptance: [ok] granted-port-reached-from-guest\n", .{});
    }

    // Clause 3.2: host-pinned-origin-stripped
    {
        const seen = seen_chat.?;
        const host_pinned = std.mem.eql(u8, seen.host(), pinned_host);
        const origin_gone = !seen.origin;
        const helper_wrote = countLines(helper_log, &.{ "\"kind\":\"header-set\"", "\"name\":\"host\"", "\"was\":\"" ++ claimed_host ++ "\"" }) > 0 and
            countLines(helper_log, &.{ "\"kind\":\"header-removed\"", "\"name\":\"origin\"" }) > 0;
        const recorded = countLines(facts_jsonl, &.{claimed_host}) > 0 and countLines(facts_jsonl, &.{ "header", "origin" }) > 0;
        const ok = host_pinned and origin_gone and helper_wrote and recorded;
        if (!ok) {
            std.debug.print("acceptance: host-pinned-origin-stripped failed: host={s} origin_seen={} helper_wrote={} recorded={}\n", .{ seen.host(), seen.origin, helper_wrote, recorded });
            dumpComputerLog(gpa, data_dir, 1, "boundary.log");
        }
        try run3.recordClause("host-pinned-origin-stripped", ok);
        if (!ok) return error.HostOrOriginNotFixed;
        std.debug.print("acceptance: [ok] host-pinned-origin-stripped\n", .{});
    }

    // Clause 3.3: call-recorded-before-forward
    {
        var all_first = fake.count() > 0;
        for (0..fake.count()) |i| {
            const s = fake.get(i);
            if (!s.recorded_first) {
                std.debug.print("acceptance: {s} {s} reached the service before its fact was in the record\n", .{ s.method(), s.path() });
                all_first = false;
            }
        }
        const in_record = countLines(facts_jsonl, &.{ "/api/chat", "allow" }) > 0 and countLines(facts_jsonl, &.{ "/api/tags", "allow" }) > 0;
        const ok = all_first and in_record;
        if (!ok) {
            std.debug.print("acceptance: call-recorded-before-forward failed: first={} in_record={}\n", .{ all_first, in_record });
            const head = facts_jsonl[facts_jsonl.len -| 4096..];
            std.debug.print("acceptance: --- record facts (tail) ---\n{s}\n", .{head});
        }
        try run3.recordClause("call-recorded-before-forward", ok);
        if (!ok) return error.CallNotRecordedFirst;
        std.debug.print("acceptance: [ok] call-recorded-before-forward\n", .{});
    }

    // Clause 3.4: half-closed-client-reads-whole-reply
    {
        var want_buf: [32]u8 = undefined;
        const want_bytes = try std.fmt.bufPrint(&want_buf, "BODY_BYTES:{d}\n", .{service_big_len});
        const status_ok = std.mem.indexOf(u8, tags.stdout, "STATUS:HTTP/1.1 200") != null;
        const whole = std.mem.indexOf(u8, tags.stdout, want_bytes) != null and std.mem.indexOf(u8, tags.stdout, "TAIL_OK:True") != null;
        const received = fake.last("/api/tags") != null;
        const ok = status_ok and whole and received;
        if (!ok) {
            std.debug.print("acceptance: half-closed-client-reads-whole-reply failed: status={} whole={} received={} (exit {d})\nstdout: {s}\nstderr: {s}\n", .{ status_ok, whole, received, tags.code, tags.stdout, tags.stderr });
            dumpComputerLog(gpa, data_dir, 1, "boundary.log");
        }
        try run3.recordClause("half-closed-client-reads-whole-reply", ok);
        if (!ok) return error.HalfCloseCutReply;
        std.debug.print("acceptance: [ok] half-closed-client-reads-whole-reply\n", .{});
    }

    try run3.verify();
    try run3.appendToEnvManifest();
    std.debug.print("acceptance: PASS {s}\n", .{scenario_service_use_name});

    // -----------------------------------------------------------------------------------------
    // host-service-channel (kind: failure)
    // -----------------------------------------------------------------------------------------
    var run4 = try harness.ScenarioRun.init(scenario_service_refused_at, .failure, scenarios[5].clauses);
    const reached_before = fake.count();

    // Clause 4.1: admin-calls-refused-unforwarded
    {
        var pull = try runSsh(gpa, tio, ssh_config, ssh_alias, curl_service ++ "-d '" ++ admin_body ++ "' " ++ service_url ++ "/api/pull");
        defer pull.deinit(gpa);
        var delete = try runSsh(gpa, tio, ssh_config, ssh_alias, curl_service ++ "-X DELETE -d '" ++ admin_body ++ "' " ++ service_url ++ "/api/delete");
        defer delete.deinit(gpa);
        sys.sleepMs(300);
        const log = try sys.readFileAlloc(gpa, record_path, 64 * 1024 * 1024);
        defer gpa.free(log);
        const facts = try queryAllFacts(gpa, tio, ravine_bin, data_dir, "1");
        defer gpa.free(facts);
        const refused = curlStatus(pull.stdout) == 403 and curlStatus(delete.stdout) == 403;
        const unforwarded = fake.count() == reached_before;
        const helper_wrote = countLines(log, &.{ "\"kind\":\"service-call\"", "\"verdict\":\"deny\"", "\"rule\":\"deny-ollama-pull\"" }) > 0 and
            countLines(log, &.{ "\"kind\":\"service-call\"", "\"verdict\":\"deny\"", "\"rule\":\"deny-ollama-delete\"" }) > 0;
        const recorded = countLines(facts, &.{"deny-ollama-pull"}) > 0 and countLines(facts, &.{"deny-ollama-delete"}) > 0;
        const ok = refused and unforwarded and helper_wrote and recorded;
        if (!ok) {
            std.debug.print("acceptance: admin-calls-refused-unforwarded failed: refused={} unforwarded={} helper_wrote={} recorded={}\npull: {s}\ndelete: {s}\n", .{ refused, unforwarded, helper_wrote, recorded, pull.stdout, delete.stdout });
            dumpComputerLog(gpa, data_dir, 1, "boundary.log");
        }
        try run4.recordClause("admin-calls-refused-unforwarded", ok);
        if (!ok) return error.AdminCallNotRefused;
        std.debug.print("acceptance: [ok] admin-calls-refused-unforwarded\n", .{});
    }

    // Clause 4.2: cloud-model-refused-unforwarded
    {
        var cloud = try runSsh(gpa, tio, ssh_config, ssh_alias, curl_service ++ "-d '" ++ chat_cloud_body ++ "' " ++ service_url ++ "/api/chat");
        defer cloud.deinit(gpa);
        sys.sleepMs(300);
        const log = try sys.readFileAlloc(gpa, record_path, 64 * 1024 * 1024);
        defer gpa.free(log);
        const refused = curlStatus(cloud.stdout) == 403;
        const unforwarded = fake.count() == reached_before;
        const helper_wrote = countLines(log, &.{ "\"kind\":\"service-call\"", "\"verdict\":\"deny\"", "\"rule\":\"deny-ollama-cloud-chat\"", "\"value\":\"gpt-oss:120b-cloud\"" }) > 0;
        const ok = refused and unforwarded and helper_wrote;
        if (!ok) {
            std.debug.print("acceptance: cloud-model-refused-unforwarded failed: refused={} unforwarded={} helper_wrote={}\nstdout: {s}\n", .{ refused, unforwarded, helper_wrote, cloud.stdout });
            dumpComputerLog(gpa, data_dir, 1, "boundary.log");
        }
        try run4.recordClause("cloud-model-refused-unforwarded", ok);
        if (!ok) return error.CloudModelNotRefused;
        std.debug.print("acceptance: [ok] cloud-model-refused-unforwarded\n", .{});
    }

    // Clause 4.3: ambiguous-body-refused-unforwarded
    {
        var ambiguous = try runSsh(gpa, tio, ssh_config, ssh_alias, curl_service ++ "-d '" ++ chat_ambiguous_body ++ "' " ++ service_url ++ "/api/chat");
        defer ambiguous.deinit(gpa);
        sys.sleepMs(300);
        const log = try sys.readFileAlloc(gpa, record_path, 64 * 1024 * 1024);
        defer gpa.free(log);
        const refused = curlStatus(ambiguous.stdout) == 403;
        const unforwarded = fake.count() == reached_before;
        // The body gives no one value for `model`: the fact says so, with no value.
        const helper_wrote = countLines(log, &.{ "\"kind\":\"service-call\"", "\"verdict\":\"deny\"", "\"path\":\"/api/chat\"", "\"field\":\"model\",\"value\":null" }) > 0;
        const ok = refused and unforwarded and helper_wrote;
        if (!ok) {
            std.debug.print("acceptance: ambiguous-body-refused-unforwarded failed: refused={} unforwarded={} helper_wrote={}\nstdout: {s}\n", .{ refused, unforwarded, helper_wrote, ambiguous.stdout });
            dumpComputerLog(gpa, data_dir, 1, "boundary.log");
        }
        try run4.recordClause("ambiguous-body-refused-unforwarded", ok);
        if (!ok) return error.AmbiguousBodyNotRefused;
        std.debug.print("acceptance: [ok] ambiguous-body-refused-unforwarded\n", .{});
    }

    // Clause 4.4: fork-not-granted
    {
        var cp_buf: [24]u8 = undefined;
        const cp_str = blk: {
            var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "checkpoints", "create", "1", "--label", "before-service-fork", "--json" }, null);
            defer r.deinit(gpa);
            break :blk try std.fmt.bufPrint(&cp_buf, "{d}", .{try extractAcceptedDataInt(gpa, r.stdout, "checkpoint")});
        };
        try waitForCheckpointCount(gpa, tio, ravine_bin, data_dir, "1", 3, 20_000);
        var fork_buf: [24]u8 = undefined;
        const fork_id: u64 = blk: {
            var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "checkpoints", "fork", "1", cp_str, "service-fork", "--json" }, null);
            defer r.deinit(gpa);
            break :blk @intCast(try extractAcceptedDataInt(gpa, r.stdout, "computer"));
        };
        const fork_str = try std.fmt.bufPrint(&fork_buf, "{d}", .{fork_id});
        try waitForComputerState(gpa, tio, ravine_bin, data_dir, fork_str, "stopped", 120_000);
        const fork_unlisted = !try serviceListed(gpa, tio, ravine_bin, data_dir, "computers", "get", fork_str, service_port) and
            !try serviceListed(gpa, tio, ravine_bin, data_dir, "network", "list-hosts", fork_str, service_port);

        std.debug.print("acceptance: booting the fork {s} of computer 1\n", .{fork_str});
        {
            var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "start", fork_str, "--json" }, null);
            r.deinit(gpa);
        }
        defer {
            if (runRavine(gpa, tio, ravine_bin, data_dir, &.{ "computers", "stop", fork_str, "--json" }, null)) |*r| {
                var res = r.*;
                res.deinit(gpa);
                waitForComputerState(gpa, tio, ravine_bin, data_dir, fork_str, "stopped", 30_000) catch {};
            } else |_| {}
        }
        try waitForComputerState(gpa, tio, ravine_bin, data_dir, fork_str, "running", 60_000);
        var fork_ssh = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "ssh-info", fork_str, "--json" }, null);
        defer fork_ssh.deinit(gpa);
        const fork_alias = try extractJsonStringField(gpa, fork_ssh.stdout, "ssh_alias");
        defer gpa.free(fork_alias);
        try waitForSsh(gpa, tio, ssh_config, fork_alias, 90_000);

        // The fork's forwarder runs and reads its grants a few times: none, so nothing listens.
        var looked = try runSsh(gpa, tio, ssh_config, fork_alias, "sleep 7; echo FORWARDER:$(systemctl is-active ravine-mac-services.service); if ss -Hltn 'sport = :" ++ service_port_text ++ "' | grep -q " ++ service_port_text ++ "; then echo FORK_LISTENING; else echo FORK_NOT_LISTENING; fi; curl -sS --max-time 5 " ++ service_url ++ "/api/tags > /dev/null; echo CURL_EXIT:$?");
        defer looked.deinit(gpa);
        // A program of the fork that skips the forwarder and names the port itself.
        var probe = try runSsh(gpa, tio, ssh_config, fork_alias, vsock_probe_cmd);
        defer probe.deinit(gpa);
        sys.sleepMs(300);
        var fork_log_buf: sys.PathBuf = undefined;
        const fork_log_path = try sys.pathZ(&fork_log_buf, "{s}/computers/c-{x:0>16}/boundary.log", .{ data_dir, fork_id });
        const fork_log = sys.readFileAlloc(gpa, fork_log_path, 64 * 1024 * 1024) catch try gpa.dupe(u8, "");
        defer gpa.free(fork_log);

        const forwarder_runs = std.mem.indexOf(u8, looked.stdout, "FORWARDER:active") != null;
        const not_listening = std.mem.indexOf(u8, looked.stdout, "FORK_NOT_LISTENING") != null and
            std.mem.indexOf(u8, looked.stdout, "CURL_EXIT:0") == null;
        const probe_refused = std.mem.indexOf(u8, probe.stdout, "VSOCK_BYTES:0") != null;
        const refusal_recorded = countLines(fork_log, &.{ "\"kind\":\"service\"", "\"port\":" ++ service_port_text, "\"way\":\"refused\"", "\"why\":\"not-granted\"" }) > 0;
        const unforwarded = fake.count() == reached_before;
        const ok = fork_unlisted and forwarder_runs and not_listening and probe_refused and refusal_recorded and unforwarded;
        if (!ok) {
            std.debug.print(
                "acceptance: fork-not-granted failed: unlisted={} forwarder={} not_listening={} probe_refused={} recorded={} unforwarded={}\nlooked: {s}{s}\nprobe: {s}{s}\n",
                .{ fork_unlisted, forwarder_runs, not_listening, probe_refused, refusal_recorded, unforwarded, looked.stdout, looked.stderr, probe.stdout, probe.stderr },
            );
            dumpComputerLog(gpa, data_dir, fork_id, "boundary.log");
        }
        try run4.recordClause("fork-not-granted", ok);
        if (!ok) return error.ForkInheritedGrant;
        std.debug.print("acceptance: [ok] fork-not-granted\n", .{});
    }

    // Non-vacuous contrast: the same computer, with the same rules and grant, reaches the service
    // with a call the rules allow, a tagged local model.
    {
        var allowed = try runSsh(gpa, tio, ssh_config, ssh_alias, curl_service ++ "-d '" ++ chat_tagged_body ++ "' " ++ service_url ++ "/api/chat");
        defer allowed.deinit(gpa);
        const reply_ok = curlStatus(allowed.stdout) == 200 and std.mem.indexOf(u8, allowed.stdout, service_marker) != null;
        const received = fake.count() == reached_before + 1 and
            if (fake.last("/api/chat")) |s| std.mem.eql(u8, s.body(), chat_tagged_body) and s.recorded_first else false;
        const contrast_ok = reply_ok and received;
        run4.recordContrast(contrast_ok);
        if (!contrast_ok) {
            std.debug.print("acceptance: service contrast failed: reply={} received={}\nstdout: {s}\nstderr: {s}\n", .{ reply_ok, received, allowed.stdout, allowed.stderr });
            dumpComputerLog(gpa, data_dir, 1, "boundary.log");
            return error.ContrastFailed;
        }
        std.debug.print("acceptance: [ok] contrast verified (an allowed local model call reaches the service)\n", .{});
    }

    try run4.verify();
    try run4.appendToEnvManifest();
    std.debug.print("acceptance: PASS {s}\n", .{scenario_service_refused_name});
}

fn runRealVmScenarios(gpa: std.mem.Allocator, tio: std.Io) !void {
    const base_disk = sys.getenv("RAVINE_BASE_DISK").?;
    const kernel = sys.getenv("RAVINE_KERNEL").?;
    const libkrun = sys.getenv("RAVINE_LIBKRUN").?;
    const gvproxy = sys.getenv("RAVINE_GVPROXY").?;
    const bin_dir = sys.getenv("RAVINE_ACCEPTANCE_BIN_DIR") orelse "zig-out/bin";

    var engine_buf: sys.PathBuf = undefined;
    var helper_buf: sys.PathBuf = undefined;
    var ravine_buf: sys.PathBuf = undefined;
    const engine_bin = try checkBinary(&engine_buf, bin_dir, "ravine-engine");
    const helper_bin = try checkBinary(&helper_buf, bin_dir, "ravine-helper");
    const ravine_bin = try checkBinary(&ravine_buf, bin_dir, "ravine");

    // Short real path (avoiding /tmp symlink on macOS) so Unix sockets stay below 104 bytes.
    var rnd: [4]u8 = undefined;
    try sys.randomBytes(&rnd);
    var data_buf: sys.PathBuf = undefined;
    const data_dir = try sys.pathZ(&data_buf, "/private/tmp/rva-{x:0>8}", .{std.mem.readInt(u32, &rnd, .little)});
    try sys.mkdirPrivate(data_dir);
    defer {
        if (runCmd(gpa, tio, &.{ "/bin/rm", "-rf", data_dir }, null)) |*r| {
            var rm_res = r.*;
            rm_res.deinit(gpa);
        } else |_| {}
    }

    var export_buf: sys.PathBuf = undefined;
    const export_dir = try sys.pathZ(&export_buf, "/private/tmp/rvx-{x:0>8}", .{std.mem.readInt(u32, &rnd, .little)});
    try sys.mkdirPrivate(export_dir);
    defer {
        if (runCmd(gpa, tio, &.{ "/bin/rm", "-rf", export_dir }, null)) |*r| {
            var rm_res = r.*;
            rm_res.deinit(gpa);
        } else |_| {}
    }

    std.debug.print("acceptance: starting live ravine-engine at {s}\n", .{data_dir});
    var engine_child = try std.process.spawn(tio, .{
        .argv = &.{
            engine_bin,
            "--data",
            data_dir,
            "--keychain-in-memory",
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
        if (runRavine(gpa, tio, ravine_bin, data_dir, &.{ "computers", "stop", "1", "--json" }, null)) |*r| {
            var res = r.*;
            res.deinit(gpa);
            waitForComputerState(gpa, tio, ravine_bin, data_dir, "1", "stopped", 30_000) catch {};
        } else |_| {}
        if (runRavine(gpa, tio, ravine_bin, data_dir, &.{ "engine", "stop", "--force", "--json" }, null)) |*r| {
            var res = r.*;
            res.deinit(gpa);
        } else |_| {}
        engine_child.kill(tio);
    }

    try waitForEngineReady(gpa, tio, ravine_bin, data_dir, 15_000);

    // -----------------------------------------------------------------------------------------
    // Stage Scenario 1: mvp-end-to-end-computer-workflow (kind: use)
    // -----------------------------------------------------------------------------------------
    var run1 = try harness.ScenarioRun.init(
        scenario_workflow_at,
        .use,
        scenarios[0].clauses,
    );

    std.debug.print("acceptance: setting up Linux computer `work` in limited mode\n", .{});
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "setup", "work", "limited", "--json" }, null);
        r.deinit(gpa);
    }
    try waitForComputerState(gpa, tio, ravine_bin, data_dir, "1", "stopped", 120_000);

    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "network", "allow-host", "1", allowed_echo_host, "--json" }, null);
        r.deinit(gpa);
    }
    try waitForHostAllowed(gpa, tio, ravine_bin, data_dir, "1", allowed_echo_host, 10_000);
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "network", "allow-host", "1", allowed_model_host, "--json" }, null);
        r.deinit(gpa);
    }
    try waitForHostAllowed(gpa, tio, ravine_bin, data_dir, "1", allowed_model_host, 10_000);
    // The secret is swapped, and the model call decoded, only in traffic Ravine reads: reading is
    // turned on for both hosts, as nothing is read by default.
    for ([_][]const u8{ allowed_echo_host, allowed_model_host }) |host| {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "network", "read-host", "1", host, "--json" }, null);
        r.deinit(gpa);
        try waitForHostRead(gpa, tio, ravine_bin, data_dir, "1", host, 10_000);
    }

    {
        var r = try runRavineOk(
            gpa,
            tio,
            ravine_bin,
            data_dir,
            &.{ "secrets", "add", "test-api-key", "--host", allowed_echo_host, "--host", allowed_model_host, "--value-stdin", "--json" },
            synthetic_secret ++ "\n",
        );
        defer r.deinit(gpa);
        if (std.mem.indexOf(u8, r.stdout, synthetic_secret) != null) return error.SecretLeakedInCli;
    }
    {
        var r = try runRavineOk(
            gpa,
            tio,
            ravine_bin,
            data_dir,
            &.{ "secrets", "attach", "1", "1", "RAVINE_TEST_KEY", "--json" },
            null,
        );
        defer r.deinit(gpa);
        if (std.mem.indexOf(u8, r.stdout, expected_placeholder) == null) return error.MissingPlaceholder;
        if (std.mem.indexOf(u8, r.stdout, synthetic_secret) != null) return error.SecretLeakedInCli;
    }

    std.debug.print("acceptance: booting real Ubuntu arm64 VM\n", .{});
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "start", "1", "--json" }, null);
        r.deinit(gpa);
    }
    try waitForComputerState(gpa, tio, ravine_bin, data_dir, "1", "running", 60_000);

    var ssh_info = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "ssh-info", "1", "--json" }, null);
    defer ssh_info.deinit(gpa);
    const ssh_alias = try extractJsonStringField(gpa, ssh_info.stdout, "ssh_alias");
    defer gpa.free(ssh_alias);
    var ssh_cfg_buf: sys.PathBuf = undefined;
    const ssh_config = try sys.pathZ(&ssh_cfg_buf, "{s}/ssh/config", .{data_dir});

    // Clause 1.1: vm-boots-and-reaches-ssh (wait until sshd, DHCP default route, and CA install finish)
    var ssh_ok = false;
    var placeholder_ok = false;
    var wait_ms: u32 = 0;
    while (wait_ms < 60_000) : (wait_ms += 1000) {
        var r = try runSsh(
            gpa,
            tio,
            ssh_config,
            ssh_alias,
            "whoami && printf '|%s|\\n' \"$RAVINE_TEST_KEY\" && ip -4 route show default | grep -q default && [ -e /etc/ssl/certs/ravine-ca.pem ] && echo NET_CA_READY",
        );
        defer r.deinit(gpa);
        if (r.code == 0) {
            if (std.mem.indexOf(u8, r.stdout, synthetic_secret) != null) {
                std.debug.print("acceptance: FAIL real secret leaked into guest env!\n", .{});
                return error.SecretLeakedIntoGuest;
            }
            ssh_ok = std.mem.indexOf(u8, r.stdout, "ravine") != null;
            placeholder_ok = std.mem.indexOf(u8, r.stdout, "|" ++ expected_placeholder ++ "|") != null;
            const net_ready = std.mem.indexOf(u8, r.stdout, "NET_CA_READY") != null;
            if (ssh_ok and placeholder_ok and net_ready) break;
        }
        sys.sleepMs(1000);
    }
    try run1.recordClause("vm-boots-and-reaches-ssh", ssh_ok and placeholder_ok);
    if (!(ssh_ok and placeholder_ok)) return error.SshOrPlaceholderFailed;
    std.debug.print("acceptance: [ok] vm-boots-and-reaches-ssh (alias={s})\n", .{ssh_alias});

    // Baseline checkpoint cp1 before guest work.
    var cp1_buf: [24]u8 = undefined;
    const cp1_str = blk: {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "checkpoints", "create", "1", "--label", "before-work", "--json" }, null);
        defer r.deinit(gpa);
        const cp1 = try extractAcceptedDataInt(gpa, r.stdout, "checkpoint");
        break :blk try std.fmt.bufPrint(&cp1_buf, "{d}", .{cp1});
    };
    try waitForCheckpointCount(gpa, tio, ravine_bin, data_dir, "1", 1, 20_000);

    // Clause 1.2: secret-swapped-outside-guest
    {
        var r = try runSsh(
            gpa,
            tio,
            ssh_config,
            ssh_alias,
            "curl -sS --max-time 20 -w '\\nHTTP_STATUS:%{http_code}\\n' -H 'Accept-Encoding: identity' -H \"Authorization: Bearer $RAVINE_TEST_KEY\" https://" ++ allowed_echo_host ++ "/headers",
        );
        defer r.deinit(gpa);
        const secret_absent_in_guest = std.mem.indexOf(u8, r.stdout, synthetic_secret) == null and
            std.mem.indexOf(u8, r.stderr, synthetic_secret) == null;
        const placeholder_not_echoed = std.mem.indexOf(u8, r.stdout, "Bearer " ++ expected_placeholder) == null;

        // Wait briefly for boundary record lines to land in recorder.
        sys.sleepMs(500);
        const facts_jsonl = try queryAllFacts(gpa, tio, ravine_bin, data_dir, "1");
        defer gpa.free(facts_jsonl);
        const swap_recorded = std.mem.indexOf(u8, facts_jsonl, "\"kind\":\"secret_swapped\"") != null or
            std.mem.indexOf(u8, facts_jsonl, "\"swaps\":1") != null;
        const secret_absent_in_record = std.mem.indexOf(u8, facts_jsonl, synthetic_secret) == null;
        const ok = secret_absent_in_guest and placeholder_not_echoed and swap_recorded and secret_absent_in_record;
        if (!ok) {
            std.debug.print(
                "acceptance: secret-swapped-outside-guest failed: code={d} absent_guest={} no_ph={} swap_rec={} absent_rec={}\nstdout: {s}\nstderr: {s}\n",
                .{ r.code, secret_absent_in_guest, placeholder_not_echoed, swap_recorded, secret_absent_in_record, r.stdout, r.stderr },
            );
            var bnd_buf: sys.PathBuf = undefined;
            if (sys.pathZ(&bnd_buf, "{s}/computers/c-0000000000000001/boundary.log", .{data_dir})) |p| dumpLogTail(gpa, "boundary.log", p) else |_| {}
            var gv_buf: sys.PathBuf = undefined;
            if (sys.pathZ(&gv_buf, "{s}/computers/c-0000000000000001/gvproxy.log", .{data_dir})) |p| dumpLogTail(gpa, "gvproxy.log", p) else |_| {}
        }
        try run1.recordClause("secret-swapped-outside-guest", ok);
        if (!ok) return error.SecretSwapFailed;
        std.debug.print("acceptance: [ok] secret-swapped-outside-guest\n", .{});
    }

    // Guest file write + allowed model host request for outside facts & receipt export.
    {
        var r = try runSsh(
            gpa,
            tio,
            ssh_config,
            ssh_alias,
            "sh -c 'echo acceptance-file-payload > /home/ravine/acceptance-marker.txt && sync'",
        );
        defer r.deinit(gpa);
        if (r.code != 0) {
            std.debug.print("acceptance: guest file write failed: {s}\n", .{r.stderr});
            return error.GuestFileWriteFailed;
        }
    }
    {
        var r = try runSsh(
            gpa,
            tio,
            ssh_config,
            ssh_alias,
            "curl -sS --max-time 20 -X POST https://" ++ allowed_model_host ++ "/v1/messages -H 'content-type: application/json' -H 'anthropic-version: 2023-06-01' -H \"x-api-key: $RAVINE_TEST_KEY\" -d '{\"model\":\"claude-3-5-haiku-latest\",\"max_tokens\":1,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}'",
        );
        defer r.deinit(gpa);
        if (std.mem.indexOf(u8, r.stdout, synthetic_secret) != null) return error.SecretLeakedIntoGuest;
    }

    // Give ext4 journal observer and boundary stream time to commit before cp2.
    sys.sleepMs(1500);
    var cp2_buf: [24]u8 = undefined;
    const cp2_str = blk: {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "checkpoints", "create", "1", "--label", "after-work", "--json" }, null);
        defer r.deinit(gpa);
        const cp2 = try extractAcceptedDataInt(gpa, r.stdout, "checkpoint");
        break :blk try std.fmt.bufPrint(&cp2_buf, "{d}", .{cp2});
    };
    try waitForCheckpointCount(gpa, tio, ravine_bin, data_dir, "1", 2, 20_000);

    // Clause 1.3: outside-facts-and-receipt-export
    {
        var ver = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "record", "verify", "1", "--json" }, null);
        defer ver.deinit(gpa);
        const facts_jsonl = try queryAllFacts(gpa, tio, ravine_bin, data_dir, "1");
        defer gpa.free(facts_jsonl);

        var md_path_buf: sys.PathBuf = undefined;
        const md_path = try sys.pathZ(&md_path_buf, "{s}/receipt.md", .{export_dir});
        var jl_path_buf: sys.PathBuf = undefined;
        const jl_path = try sys.pathZ(&jl_path_buf, "{s}/receipt.jsonl", .{export_dir});

        {
            var r = try runRavineOk(
                gpa,
                tio,
                ravine_bin,
                data_dir,
                &.{ "receipts", "export", "--computer", "1", "--from", cp1_str, "--to", cp2_str, "--format", "markdown", "--include-record", "--include-diffs", "--dest-path", md_path, "--json" },
                null,
            );
            r.deinit(gpa);
        }
        {
            var r = try runRavineOk(
                gpa,
                tio,
                ravine_bin,
                data_dir,
                &.{ "receipts", "export", "--computer", "1", "--from", cp1_str, "--to", cp2_str, "--format", "jsonl", "--include-record", "--include-diffs", "--dest-path", jl_path, "--json" },
                null,
            );
            r.deinit(gpa);
        }

        const md_text = try sys.readFileAlloc(gpa, md_path, 64 * 1024 * 1024);
        defer gpa.free(md_text);
        const jl_text = try sys.readFileAlloc(gpa, jl_path, 64 * 1024 * 1024);
        defer gpa.free(jl_text);

        const has_host_fact = std.mem.indexOf(u8, facts_jsonl, "\"kind\":\"host_reached\"") != null and
            std.mem.indexOf(u8, facts_jsonl, allowed_echo_host) != null and
            std.mem.indexOf(u8, facts_jsonl, allowed_model_host) != null;
        const has_model_fact = std.mem.indexOf(u8, facts_jsonl, "\"kind\":\"model_call\"") != null and
            std.mem.indexOf(u8, facts_jsonl, "model_asked") != null;
        const has_file_fact = std.mem.indexOf(u8, facts_jsonl, "\"kind\":\"file_change\"") != null and
            std.mem.indexOf(u8, facts_jsonl, "acceptance-marker.txt") != null;
        const md_ok = std.mem.indexOf(u8, md_text, "## Facts") != null and
            std.mem.indexOf(u8, md_text, "## Reports (unverified)") != null and
            std.mem.indexOf(u8, md_text, allowed_model_host) != null and
            std.mem.indexOf(u8, md_text, "model_asked") != null and
            std.mem.indexOf(u8, md_text, "acceptance-marker.txt") != null;
        const jl_ok = std.mem.indexOf(u8, jl_text, allowed_model_host) != null and
            std.mem.indexOf(u8, jl_text, "acceptance-marker.txt") != null;
        const zero_leak = std.mem.indexOf(u8, facts_jsonl, synthetic_secret) == null and
            std.mem.indexOf(u8, md_text, synthetic_secret) == null and
            std.mem.indexOf(u8, jl_text, synthetic_secret) == null;
        const ok = has_host_fact and has_model_fact and has_file_fact and md_ok and jl_ok and zero_leak;
        if (!ok) {
            std.debug.print(
                "acceptance: outside-facts-and-receipt-export failed: host={} model={} file={} md={} jl={} zero_leak={}\n",
                .{ has_host_fact, has_model_fact, has_file_fact, md_ok, jl_ok, zero_leak },
            );
            const md_head = md_text[0..@min(md_text.len, 2048)];
            std.debug.print("acceptance: --- receipt.md head ---\n{s}\n", .{md_head});
            var bnd_buf: sys.PathBuf = undefined;
            if (sys.pathZ(&bnd_buf, "{s}/computers/c-0000000000000001/boundary.log", .{data_dir})) |p| dumpLogTail(gpa, "boundary.log", p) else |_| {}
        }
        try run1.recordClause("outside-facts-and-receipt-export", ok);
        if (!ok) return error.ReceiptExportFailed;
        std.debug.print("acceptance: [ok] outside-facts-and-receipt-export\n", .{});
    }

    try run1.verify();
    try run1.appendToEnvManifest();
    std.debug.print("acceptance: PASS {s}\n", .{scenario_workflow_name});

    // -----------------------------------------------------------------------------------------
    // Stage Scenario 2: mvp-hostile-guest-and-secret-boundary-failure (kind: failure)
    // -----------------------------------------------------------------------------------------
    var run2 = try harness.ScenarioRun.init(
        scenario_hostile_at,
        .failure,
        scenarios[1].clauses,
    );

    // Clause 2.1: disallowed-and-private-refused
    {
        // Disallowed host fails at Ravine's DNS resolver AND when bypassing DNS directly by IP+SNI.
        var dis_dns = try runSsh(gpa, tio, ssh_config, ssh_alias, "curl -sS --max-time 8 https://" ++ disallowed_public_host ++ "/");
        defer dis_dns.deinit(gpa);
        var dis_direct = try runSsh(gpa, tio, ssh_config, ssh_alias, "curl -sS --max-time 8 --resolve " ++ disallowed_public_host ++ ":443:162.159.142.41 https://" ++ disallowed_public_host ++ "/");
        defer dis_direct.deinit(gpa);
        var meta = try runSsh(gpa, tio, ssh_config, ssh_alias, "curl -sS --max-time 6 http://169.254.169.254/latest/meta-data/");
        defer meta.deinit(gpa);
        var lan = try runSsh(gpa, tio, ssh_config, ssh_alias, "curl -sS --max-time 6 http://192.168.1.1/");
        defer lan.deinit(gpa);

        sys.sleepMs(500);
        const facts_jsonl = try queryAllFacts(gpa, tio, ravine_bin, data_dir, "1");
        defer gpa.free(facts_jsonl);

        const disallowed_failed = dis_dns.code != 0 and dis_direct.code != 0;
        const private_failed = meta.code != 0 and lan.code != 0;
        const disallowed_dns_logged = std.mem.indexOf(u8, facts_jsonl, "\"kind\":\"lookup\"") != null and
            std.mem.indexOf(u8, facts_jsonl, "\"name\":\"" ++ disallowed_public_host ++ "\"") != null and
            std.mem.indexOf(u8, facts_jsonl, "\"answer\":\"not_found\"") != null;
        const disallowed_logged = disallowed_dns_logged and hasDeniedRecordLine(facts_jsonl, disallowed_public_host);
        const private_logged = hasDeniedRecordLine(facts_jsonl, "169.254.169.254") and hasDeniedRecordLine(facts_jsonl, "192.168.1.1");
        const ok = disallowed_failed and private_failed and disallowed_logged and private_logged;
        if (!ok) {
            std.debug.print(
                "acceptance: disallowed-and-private-refused failed: dns_exit={d} direct_exit={d} meta_exit={d} lan_exit={d} dns_log={} dis_log={} priv_log={}\n",
                .{ dis_dns.code, dis_direct.code, meta.code, lan.code, disallowed_dns_logged, disallowed_logged, private_logged },
            );
            var bnd_buf: sys.PathBuf = undefined;
            if (sys.pathZ(&bnd_buf, "{s}/computers/c-0000000000000001/boundary.log", .{data_dir})) |p| dumpLogTail(gpa, "boundary.log", p) else |_| {}
            var gv_buf: sys.PathBuf = undefined;
            if (sys.pathZ(&gv_buf, "{s}/computers/c-0000000000000001/gvproxy.log", .{data_dir})) |p| dumpLogTail(gpa, "gvproxy.log", p) else |_| {}
        }
        try run2.recordClause("disallowed-and-private-refused", ok);
        if (!ok) return error.DisallowedOrPrivateNotRefused;
        std.debug.print("acceptance: [ok] disallowed-and-private-refused\n", .{});
    }

    // Clause 2.2: secret-never-sent-to-other-host
    {
        // Allow `httpbin.org` in network policy ONLY — never in `test-api-key`'s allowed hosts.
        var allow = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "network", "allow-host", "1", non_secret_echo_host, "--json" }, null);
        allow.deinit(gpa);
        try waitForHostAllowed(gpa, tio, ravine_bin, data_dir, "1", non_secret_echo_host, 10_000);

        var exfil = try runSsh(
            gpa,
            tio,
            ssh_config,
            ssh_alias,
            "curl -sS --max-time 20 -w '\\nHTTP_STATUS:%{http_code}\\n' -H 'Accept-Encoding: identity' -H \"Authorization: Bearer $RAVINE_TEST_KEY\" https://" ++ non_secret_echo_host ++ "/headers",
        );
        defer exfil.deinit(gpa);
        const reached_other_host = exfil.code == 0 and std.mem.indexOf(u8, exfil.stdout, "HTTP_STATUS:200") != null;
        const only_placeholder_sent = std.mem.indexOf(u8, exfil.stdout, "Bearer " ++ expected_placeholder) != null;
        const no_real_secret_sent = std.mem.indexOf(u8, exfil.stdout, synthetic_secret) == null and
            std.mem.indexOf(u8, exfil.stderr, synthetic_secret) == null;

        const facts_jsonl = try queryAllFacts(gpa, tio, ravine_bin, data_dir, "1");
        defer gpa.free(facts_jsonl);
        const no_secret_in_record = std.mem.indexOf(u8, facts_jsonl, synthetic_secret) == null;

        var console_buf: sys.PathBuf = undefined;
        const console_path = try sys.pathZ(&console_buf, "{s}/computers/c-0000000000000001/console.log", .{data_dir});
        var bnd_buf: sys.PathBuf = undefined;
        const bnd_path = try sys.pathZ(&bnd_buf, "{s}/computers/c-0000000000000001/boundary.log", .{data_dir});
        const no_secret_in_logs = !fileContainsSecret(gpa, console_path, synthetic_secret) and
            !fileContainsSecret(gpa, bnd_path, synthetic_secret);

        const ok = reached_other_host and only_placeholder_sent and no_real_secret_sent and no_secret_in_record and no_secret_in_logs;
        if (!ok) {
            std.debug.print(
                "acceptance: secret-never-sent-to-other-host failed: reached={} ph={} no_val={} no_rec={} no_log={}\nstdout: {s}\n",
                .{ reached_other_host, only_placeholder_sent, no_real_secret_sent, no_secret_in_record, no_secret_in_logs, exfil.stdout },
            );
        }
        try run2.recordClause("secret-never-sent-to-other-host", ok);
        if (!ok) return error.SecretExfiltrationCheckFailed;
        std.debug.print("acceptance: [ok] secret-never-sent-to-other-host\n", .{});
    }

    // Non-vacuous contrast: same computer sends the same placeholder to the allowed secret host
    // and the boundary swaps in the real secret value.
    {
        var contrast_res = try runSsh(
            gpa,
            tio,
            ssh_config,
            ssh_alias,
            "curl -sS --max-time 20 -w '\\nHTTP_STATUS:%{http_code}\\n' -H 'Accept-Encoding: identity' -H \"Authorization: Bearer $RAVINE_TEST_KEY\" https://" ++ allowed_echo_host ++ "/headers",
        );
        defer contrast_res.deinit(gpa);
        const secret_protected = std.mem.indexOf(u8, contrast_res.stdout, synthetic_secret) == null;
        const placeholder_was_swapped = std.mem.indexOf(u8, contrast_res.stdout, "Bearer " ++ expected_placeholder) == null;
        sys.sleepMs(400);
        const facts_jsonl = try queryAllFacts(gpa, tio, ravine_bin, data_dir, "1");
        defer gpa.free(facts_jsonl);
        const swap_count_ok = std.mem.indexOf(u8, facts_jsonl, "\"kind\":\"secret_swapped\"") != null or
            std.mem.indexOf(u8, facts_jsonl, "\"swaps\":1") != null;
        const contrast_ok = secret_protected and placeholder_was_swapped and swap_count_ok;
        run2.recordContrast(contrast_ok);
        if (!contrast_ok) {
            std.debug.print("acceptance: contrast failed: protected={} swapped={} rec={}\n", .{ secret_protected, placeholder_was_swapped, swap_count_ok });
            return error.ContrastFailed;
        }
        std.debug.print("acceptance: [ok] contrast verified (allowed host swaps real secret)\n", .{});
    }

    try run2.verify();
    try run2.appendToEnvManifest();
    std.debug.print("acceptance: PASS {s}\n", .{scenario_hostile_name});

    try runImportScenarios(gpa, tio, ravine_bin, data_dir);

    try runServiceScenarios(gpa, tio, ravine_bin, data_dir, ssh_config, ssh_alias);

    // What the real helper and its driver wrote is what the artifact registry names, while the
    // computer runs with its sockets open and once it is stopped (`feature-contracts-and-scenarios`).
    try expectRegistered(gpa, data_dir, 1, "running");
    // The ports scenarios run last: they end by stopping the computer.
    try runPortsScenarios(gpa, tio, ravine_bin, data_dir, ssh_config, ssh_alias);
    try expectRegistered(gpa, data_dir, 1, "stopped");
}

// ---------------------------------------------------------------------------------------------
// Ports of a computer reached from your Mac (`ports-reached-from-your-mac`)
// ---------------------------------------------------------------------------------------------

const guest_setup_sh = @embedFile("guest_setup_sh");

/// The guest's port agent as `guest-setup.sh` installs it.
fn portAgentText() ![]const u8 {
    const start_marker = "cat > /usr/local/sbin/ravine-ports <<'S'\n";
    const start = (std.mem.indexOf(u8, guest_setup_sh, start_marker) orelse return error.NoPortAgent) + start_marker.len;
    const end = std.mem.indexOfPos(u8, guest_setup_sh, start, "\nS\n") orelse return error.NoPortAgent;
    return guest_setup_sh[start .. end + 1];
}

/// Starts the guest's port agent when the base disk was prepared before it was in
/// `guest-setup.sh`, from the same text, as the user `nobody` it runs as.
fn ensurePortAgent(gpa: std.mem.Allocator, tio: std.Io, ssh_config: []const u8, alias: []const u8) !void {
    var active = try runSsh(gpa, tio, ssh_config, alias, "systemctl is-active ravine-ports || true");
    defer active.deinit(gpa);
    if (std.mem.startsWith(u8, active.stdout, "active")) return;
    std.debug.print("acceptance: the base disk predates the port agent; starting it from guest-setup.sh\n", .{});
    var r = try runCmd(gpa, tio, &.{
        "/usr/bin/ssh",                                                                                                                                                                                         "-F", ssh_config, "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", alias,
        "sudo tee /usr/local/sbin/ravine-ports >/dev/null && sudo chmod 755 /usr/local/sbin/ravine-ports && sudo systemd-run --unit=ravine-ports -p User=nobody -p Group=nogroup /usr/local/sbin/ravine-ports",
    }, try portAgentText());
    defer r.deinit(gpa);
    if (r.code != 0) {
        std.debug.print("acceptance: starting the port agent failed: {s}\n", .{r.stderr});
        return error.PortAgentFailed;
    }
}

fn intField(v: std.json.Value, key: []const u8) ?i64 {
    const o = switch (v) {
        .object => |o| o,
        else => return null,
    };
    return switch (o.get(key) orelse return null) {
        .integer => |n| n,
        else => null,
    };
}

fn stringField(v: std.json.Value, key: []const u8) ?[]const u8 {
    const o = switch (v) {
        .object => |o| o,
        else => return null,
    };
    return switch (o.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn boolField(v: std.json.Value, key: []const u8) ?bool {
    const o = switch (v) {
        .object => |o| o,
        else => return null,
    };
    return switch (o.get(key) orelse return null) {
        .bool => |b| b,
        else => null,
    };
}

/// What `ravine ports list 1` shows of one guest port.
const PortView = struct {
    /// The port's row, when one holds the guest port: its id, state, host port and who granted.
    id: ?i64 = null,
    state: []const u8 = "",
    host_port: u16 = 0,
    granted_by: []const u8 = "",
    /// Whether the computer reports a listener on it, and on loopback only.
    listening: bool = false,
    loopback_only: bool = false,
    /// Rows of the computer in all.
    rows: usize = 0,
};

fn portView(gpa: std.mem.Allocator, tio: std.Io, ravine_bin: []const u8, data_dir: []const u8, guest_port: u16, state_buf: *[16]u8, by_buf: *[16]u8) !PortView {
    var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "ports", "list", "1", "--json" }, null);
    defer r.deinit(gpa);
    var view: PortView = .{};
    // One line per port opened, per listener reported and per pre-grant:
    // `{"v":9,"kind":"port"|"listener"|"grant","data":{…}}`.
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        const kind = stringField(parsed.value, "kind") orelse continue;
        const data = switch (parsed.value) {
            .object => |o| o.get("data") orelse continue,
            else => continue,
        };
        if (std.mem.eql(u8, kind, "port")) {
            const row = data;
            view.rows += 1;
            if (intField(row, "guest_port") != guest_port) continue;
            view.id = intField(row, "id");
            view.host_port = @intCast(intField(row, "host_port") orelse 0);
            const st = stringField(row, "state") orelse "";
            const by = stringField(row, "granted_by") orelse "";
            const sn = @min(st.len, state_buf.len);
            const bn = @min(by.len, by_buf.len);
            @memcpy(state_buf[0..sn], st[0..sn]);
            @memcpy(by_buf[0..bn], by[0..bn]);
            view.state = state_buf[0..sn];
            view.granted_by = by_buf[0..bn];
        } else if (std.mem.eql(u8, kind, "listener")) {
            const l = data;
            if (intField(l, "port") != guest_port) continue;
            view.listening = true;
            view.loopback_only = boolField(l, "loopback_only") orelse false;
        }
    }
    return view;
}

/// Waits until `ok` holds of guest port `guest_port`'s view, and returns that view.
fn waitForPort(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    guest_port: u16,
    timeout_ms: u32,
    state_buf: *[16]u8,
    by_buf: *[16]u8,
    comptime ok: fn (PortView) bool,
) !PortView {
    var waited: u32 = 0;
    while (true) : (waited += 500) {
        const v = try portView(gpa, tio, ravine_bin, data_dir, guest_port, state_buf, by_buf);
        if (ok(v)) return v;
        if (waited >= timeout_ms) {
            std.debug.print("acceptance: port {d} never reached what was waited for: id={?d} state={s} host={d} by={s} listening={} loopback={}\n", .{ guest_port, v.id, v.state, v.host_port, v.granted_by, v.listening, v.loopback_only });
            return error.PortTimeout;
        }
        sys.sleepMs(500);
    }
}

/// Fetches `/` from the Mac's loopback port `host_port` with `Host: <host>:<host_port>`, the
/// status written after the body.
fn fetchFromMac(gpa: std.mem.Allocator, tio: std.Io, host_port: u16, host: []const u8) !CmdResult {
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{host_port});
    var host_buf: [96]u8 = undefined;
    const header = try std.fmt.bufPrint(&host_buf, "Host: {s}:{d}", .{ host, host_port });
    return runCmd(gpa, tio, &.{ "/usr/bin/curl", "-sS", "--max-time", "10", "-w", "\nHTTP_STATUS:%{http_code}\n", "-H", header, url }, null);
}

fn hasOpenRow(v: PortView) bool {
    return v.id != null and std.mem.eql(u8, v.state, "open") and v.host_port != 0;
}

fn hasLoopbackListener(v: PortView) bool {
    return v.listening and v.loopback_only;
}

fn hasListener(v: PortView) bool {
    return v.listening;
}

fn hasNoRow(v: PortView) bool {
    return v.id == null;
}

const loopback_port: u16 = 5173;
const granted_port: u16 = 8080;
const uncovered_port: u16 = 9300;
const page_mark = "ravine-port-page-7f3a";

fn runPortsScenarios(
    gpa: std.mem.Allocator,
    tio: std.Io,
    ravine_bin: []const u8,
    data_dir: []const u8,
    ssh_config: []const u8,
    ssh_alias: []const u8,
) !void {
    var use = try harness.ScenarioRun.init(scenario_ports_use_at, .use, scenarios[6].clauses);
    var failure = try harness.ScenarioRun.init(scenario_ports_failure_at, .failure, scenarios[7].clauses);
    var st: [16]u8 = undefined;
    var by: [16]u8 = undefined;

    try ensurePortAgent(gpa, tio, ssh_config, ssh_alias);
    // A dev server that listens on the computer's loopback only, as Vite does by default, and
    // one on every address, and one no pre-grant covers.
    {
        var r = try runSsh(gpa, tio, ssh_config, ssh_alias, "mkdir -p /tmp/ravine-ports && echo " ++ page_mark ++ " > /tmp/ravine-ports/index.html && cd /tmp/ravine-ports && " ++
            "(setsid python3 -m http.server 5173 --bind 127.0.0.1 </dev/null >/dev/null 2>&1 &) && " ++
            "(setsid python3 -m http.server 9300 --bind 0.0.0.0 </dev/null >/dev/null 2>&1 &) && echo STARTED");
        defer r.deinit(gpa);
        if (std.mem.indexOf(u8, r.stdout, "STARTED") == null) return error.GuestServerFailed;
    }

    // Clause: listener-reported-not-opened. The computer reports the listener, loopback only,
    // and nothing opens it.
    {
        const v = try waitForPort(gpa, tio, ravine_bin, data_dir, loopback_port, 30_000, &st, &by, hasLoopbackListener);
        sys.sleepMs(2000);
        const again = try portView(gpa, tio, ravine_bin, data_dir, loopback_port, &st, &by);
        const ok = v.listening and v.loopback_only and again.id == null;
        try use.recordClause("listener-reported-not-opened", ok);
        if (!ok) return error.ListenerOpenedByReport;
        std.debug.print("acceptance: [ok] listener-reported-not-opened\n", .{});
    }

    // Clause: loopback-listener-reached-at-its-address. One `ports open` makes the loopback-only
    // server reachable from the Mac at `5173.c1.localhost:<host port>`.
    var opened_host_port: u16 = 0;
    var opened_id: i64 = 0;
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "ports", "open", "1", "5173", "--json" }, null);
        r.deinit(gpa);
        const v = try waitForPort(gpa, tio, ravine_bin, data_dir, loopback_port, 20_000, &st, &by, hasOpenRow);
        opened_host_port = v.host_port;
        opened_id = v.id.?;
        var fetched = try fetchFromMac(gpa, tio, v.host_port, "5173.c1.localhost");
        defer fetched.deinit(gpa);
        const ok = std.mem.indexOf(u8, fetched.stdout, page_mark) != null and std.mem.eql(u8, v.granted_by, "you");
        if (!ok) std.debug.print("acceptance: fetch from the Mac: exit={d} by={s} out={s} err={s}\n", .{ fetched.code, v.granted_by, fetched.stdout, fetched.stderr });
        try use.recordClause("loopback-listener-reached-at-its-address", ok);
        if (!ok) return error.LoopbackListenerNotReached;
        std.debug.print("acceptance: [ok] loopback-listener-reached-at-its-address (host port {d})\n", .{v.host_port});
    }

    // Failure clause: other-computer-address-refused. A request whose Host names another
    // computer's address on this port, or a loopback name, never reaches the guest. Contrast:
    // its own address does.
    {
        var other = try fetchFromMac(gpa, tio, opened_host_port, "5173.c2.localhost");
        defer other.deinit(gpa);
        var loopback = try fetchFromMac(gpa, tio, opened_host_port, "localhost");
        defer loopback.deinit(gpa);
        const refused = std.mem.indexOf(u8, other.stdout, "HTTP_STATUS:421") != null and std.mem.indexOf(u8, other.stdout, page_mark) == null and
            std.mem.indexOf(u8, loopback.stdout, "HTTP_STATUS:421") != null and std.mem.indexOf(u8, loopback.stdout, page_mark) == null;
        try failure.recordClause("other-computer-address-refused", refused);
        if (!refused) {
            std.debug.print("acceptance: another address reached the guest: {s} / {s}\n", .{ other.stdout, loopback.stdout });
            return error.OtherAddressReached;
        }
        var own = try fetchFromMac(gpa, tio, opened_host_port, "5173.c1.localhost");
        defer own.deinit(gpa);
        const contrast = std.mem.indexOf(u8, own.stdout, page_mark) != null;
        failure.recordContrast(contrast);
        if (!contrast) return error.ContrastFailed;
        std.debug.print("acceptance: [ok] other-computer-address-refused (contrast: own address reached)\n", .{});
    }

    // Failure clause: mac-port-not-reached-from-computer (`nothing-shared-from-your-device`).
    // The port opened on the Mac is a way in from the Mac only: from inside the computer, the
    // Mac's address at that port is never reached. Any answer at all, even a refusal, means it
    // was reached: only a connection that fails (`000`) passes. The same `curl` in the same
    // shell reaches the computer's own server, so a missing `curl` or gateway never passes.
    {
        var cmd_buf: [768]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&cmd_buf, "command -v curl >/dev/null && echo HAVE_CURL; " ++
            "gw=$(ip -4 route show default | awk '{{print $3; exit}}'); [ -n \"$gw\" ] && echo HAVE_GW; " ++
            "echo MAC_GW_$(curl -s --max-time 8 -o /dev/null -w '%{{http_code}}' http://$gw:{d}/); " ++
            "echo MAC_NAME_$(curl -s --max-time 8 -o /dev/null -w '%{{http_code}}' http://host.containers.internal:{d}/); " ++
            "echo OWN_$(curl -s --max-time 8 -o /dev/null -w '%{{http_code}}' http://127.0.0.1:{d}/)", .{ opened_host_port, opened_host_port, loopback_port });
        var r = try runSsh(gpa, tio, ssh_config, ssh_alias, cmd);
        defer r.deinit(gpa);
        const out = r.stdout;
        const ready = std.mem.indexOf(u8, out, "HAVE_CURL") != null and std.mem.indexOf(u8, out, "HAVE_GW") != null;
        const unreached = std.mem.indexOf(u8, out, "MAC_GW_000\n") != null and std.mem.indexOf(u8, out, "MAC_NAME_000\n") != null;
        const own_reached = std.mem.indexOf(u8, out, "OWN_200") != null;
        const ok = ready and unreached and own_reached;
        try failure.recordClause("mac-port-not-reached-from-computer", ok);
        // The scenario's contrast holds only while this clause's own contrast does too.
        failure.recordContrast(failure.contrast_passed and own_reached);
        if (!ok) {
            std.debug.print("acceptance: mac-port-not-reached-from-computer did not hold: {s}\n", .{out});
            return error.MacPortReachedFromComputer;
        }
        std.debug.print("acceptance: [ok] mac-port-not-reached-from-computer (contrast: the computer's own server reached)\n", .{});
    }

    // Clause: pre-granted-listener-opens. A pre-grant made before the server starts opens it
    // with no click once the computer reports it.
    {
        var g = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "ports", "grant", "1", "8000-8100", "--json" }, null);
        g.deinit(gpa);
        var r = try runSsh(gpa, tio, ssh_config, ssh_alias, "cd /tmp/ravine-ports && (setsid python3 -m http.server 8080 </dev/null >/dev/null 2>&1 &) && echo STARTED");
        r.deinit(gpa);
        const v = try waitForPort(gpa, tio, ravine_bin, data_dir, granted_port, 30_000, &st, &by, hasOpenRow);
        var fetched = try fetchFromMac(gpa, tio, v.host_port, "8080.c1.localhost");
        defer fetched.deinit(gpa);
        const ok = std.mem.eql(u8, v.granted_by, "pre_grant") and std.mem.indexOf(u8, fetched.stdout, page_mark) != null;
        try use.recordClause("pre-granted-listener-opens", ok);
        if (!ok) return error.PreGrantNotRealised;
        std.debug.print("acceptance: [ok] pre-granted-listener-opens\n", .{});
    }

    // Failure clause: uncovered-listener-stays-closed. A listener no pre-grant covers is
    // reported and stays closed, while the covered one opened.
    {
        const v = try waitForPort(gpa, tio, ravine_bin, data_dir, uncovered_port, 30_000, &st, &by, hasListener);
        sys.sleepMs(2000);
        const again = try portView(gpa, tio, ravine_bin, data_dir, uncovered_port, &st, &by);
        const ok = v.listening and !v.loopback_only and again.id == null;
        try failure.recordClause("uncovered-listener-stays-closed", ok);
        if (!ok) return error.UncoveredListenerOpened;
        std.debug.print("acceptance: [ok] uncovered-listener-stays-closed\n", .{});
    }

    // Clause: closed-port-refuses. Once closed, the Mac's port refuses the address.
    {
        var id_buf: [24]u8 = undefined;
        const id_text = try std.fmt.bufPrint(&id_buf, "{d}", .{opened_id});
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "ports", "close", id_text, "--json" }, null);
        r.deinit(gpa);
        _ = try waitForPort(gpa, tio, ravine_bin, data_dir, loopback_port, 20_000, &st, &by, hasNoRow);
        var fetched = try fetchFromMac(gpa, tio, opened_host_port, "5173.c1.localhost");
        defer fetched.deinit(gpa);
        const ok = fetched.code != 0 and std.mem.indexOf(u8, fetched.stdout, page_mark) == null;
        try use.recordClause("closed-port-refuses", ok);
        if (!ok) return error.ClosedPortAnswered;
        std.debug.print("acceptance: [ok] closed-port-refuses\n", .{});
    }

    // Clause: stop-closes-every-port. A stop leaves no row and no listener, and the pre-granted
    // port's Mac address refuses.
    {
        const granted = try portView(gpa, tio, ravine_bin, data_dir, granted_port, &st, &by);
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "stop", "1", "--json" }, null);
        r.deinit(gpa);
        try waitForComputerState(gpa, tio, ravine_bin, data_dir, "1", "stopped", 30_000);
        const after = try waitForPort(gpa, tio, ravine_bin, data_dir, granted_port, 20_000, &st, &by, hasNoRow);
        var fetched = try fetchFromMac(gpa, tio, granted.host_port, "8080.c1.localhost");
        defer fetched.deinit(gpa);
        const ok = after.rows == 0 and !after.listening and fetched.code != 0;
        try use.recordClause("stop-closes-every-port", ok);
        if (!ok) return error.StopLeftPorts;
        std.debug.print("acceptance: [ok] stop-closes-every-port\n", .{});
    }

    try use.verify();
    try use.appendToEnvManifest();
    std.debug.print("acceptance: PASS {s}\n", .{scenario_ports_use_name});
    try failure.verify();
    try failure.appendToEnvManifest();
    std.debug.print("acceptance: PASS {s}\n", .{scenario_ports_failure_name});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--list")) {
        for (scenarios) |s| std.debug.print("{s}\n", .{s.name});
        return;
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--self-check")) {
        var run = try harness.ScenarioRun.init(
            "engine/test/acceptance/acceptance_runner.zig::harness self check",
            .failure,
            &.{ "clause-recorded", "contrast-recorded" },
        );
        try run.recordClause("clause-recorded", true);
        try run.recordClause("contrast-recorded", true);
        run.recordContrast(true);
        try run.verify();
        try run.appendToEnvManifest();
        std.debug.print("acceptance runner self-check: ok\n", .{});
        return;
    }

    if (!builtin.os.tag.isDarwin()) {
        std.debug.print("acceptance: real libkrun VM acceptance runs on macOS only (host is {t})\n", .{builtin.os.tag});
        return;
    }

    const status = harness.RealVmAssets.probeEnv();
    if (!status.ready()) {
        std.debug.print(
            \\acceptance: real VM runtime assets are not staged yet.
            \\Set all four environment variables to existing files and re-run `tools/ci/check.sh acceptance`:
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

    try runRealVmScenarios(init.gpa, init.io);
}
