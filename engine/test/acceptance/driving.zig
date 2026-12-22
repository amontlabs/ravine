//! What the two real-VM acceptance runners share: running `ravine` and ssh against the engine
//! under test, waiting for what they answer, and reading it. Each runner drives its own host's
//! engine and holds its own scenarios.

const std = @import("std");
const io = @import("io");
const harness = @import("acceptance_harness");
const artifacts = @import("helper_runner").artifacts;

const sys = io.sys;

pub const ScenarioSpec = struct {
    name: []const u8,
    kind: harness.ScenarioKind,
    clauses: []const []const u8,
};

pub const CmdResult = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *CmdResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// The calls of a runner whose lines on standard error start with `label`.
pub fn Driving(comptime label: []const u8) type {
    return struct {
        pub fn runCmd(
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

        pub fn runRavine(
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

        pub fn runRavineOk(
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
                    label ++ ": ravine {s} failed (exit {d})\nstdout: {s}\nstderr: {s}\n",
                    .{ if (extra.len > 0) extra[0] else "", res.code, res.stdout, res.stderr },
                );
                res.deinit(gpa);
                return error.CommandFailed;
            }
            return res;
        }

        pub fn runSsh(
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

        pub fn waitForEngineReady(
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

        pub fn waitForComputerState(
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
                    std.debug.print(label ++ ": computer {s} entered failed state: {s}\n", .{ computer_id, res.stdout });
                    return error.ComputerFailed;
                }
                sys.sleepMs(250);
            }
            return error.ComputerStateTimeout;
        }

        pub fn waitForCheckpointCount(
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

        pub fn extractJsonStringField(gpa: std.mem.Allocator, json_line: []const u8, field: []const u8) ![]u8 {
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

        pub fn extractAcceptedDataInt(gpa: std.mem.Allocator, json_line: []const u8, field: []const u8) !i64 {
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

        /// Fails unless every file, directory and socket the helper and its driver keep in `data_dir` is
        /// one `artifacts.registry` names, printing the first that is not.
        pub fn expectRegistered(gpa: std.mem.Allocator, data_dir: [:0]const u8, computer: u64, when: []const u8) !void {
            var o: artifacts.Offender = .{};
            artifacts.scanDataDir(gpa, &artifacts.registry, data_dir, computer, &o) catch |err| {
                switch (err) {
                    error.UnregisteredArtifact => std.debug.print(label ++ ": {s}: {s} is in the data directory, and no artifact of engine/src/helper/runner/artifacts.zig names it\n", .{ when, o.path() }),
                    error.MissingComputerFolder, error.ReadFailed, error.NameTooLong, error.OutOfMemory => std.debug.print(label ++ ": {s}: the data directory could not be checked: {t}\n", .{ when, err }),
                }
                return err;
            };
            std.debug.print(label ++ ": [ok] {s}: every helper artifact in the data directory is registered\n", .{when});
        }

        pub fn checkBinary(buf: *sys.PathBuf, bin_dir: []const u8, name: []const u8) ![:0]const u8 {
            const p = try sys.pathZ(buf, "{s}/{s}", .{ bin_dir, name });
            _ = sys.stat(p) catch {
                std.debug.print(label ++ ": missing required binary {s} (run `zig build` first)\n", .{p});
                return error.MissingBinary;
            };
            return p;
        }
    };
}
