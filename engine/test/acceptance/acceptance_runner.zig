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

pub const scenario_workflow_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_workflow_name;
pub const scenario_hostile_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_hostile_name;
pub const scenario_import_name = "files imported: a folder copied in at setup lands whole with env and Git-ignored files left on the Mac";
pub const scenario_import_refused_name = "files imported: a link to outside the folder, env values and Git credentials never reach the computer, and an existing destination is kept";
pub const scenario_import_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_import_name;
pub const scenario_import_refused_at = "engine/test/acceptance/acceptance_runner.zig::" ++ scenario_import_refused_name;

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
        .name = scenario_import_name,
        .kind = .use,
        .clauses = &.{
            "copy-in-lands-whole",
            "env-and-ignored-left-on-mac",
            "import-recorded-outside",
        },
    },
    .{
        .name = scenario_import_refused_name,
        .kind = .failure,
        .clauses = &.{
            "outside-link-not-followed",
            "env-value-never-inside",
            "git-credentials-stripped",
            "existing-destination-kept",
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

    // What the real helper and its driver wrote is what the artifact registry names, while the
    // computer runs with its sockets open and once it is stopped (`feature-contracts-and-scenarios`).
    try expectRegistered(gpa, data_dir, 1, "running");
    {
        var r = try runRavineOk(gpa, tio, ravine_bin, data_dir, &.{ "computers", "stop", "1", "--json" }, null);
        r.deinit(gpa);
    }
    try waitForComputerState(gpa, tio, ravine_bin, data_dir, "1", "stopped", 30_000);
    try expectRegistered(gpa, data_dir, 1, "stopped");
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
