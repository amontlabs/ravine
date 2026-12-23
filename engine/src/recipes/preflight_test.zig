//! The preflight plan (`preflight.zig`): unified packages (unlocked and locked), attributed
//! build hosts, unfree and first-seen notices, host classification for rules and direct URLs,
//! missing architectures, and text/JSON rendering.

const std = @import("std");
const preflight = @import("preflight.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");
const catalog = @import("catalog.zig");
const storage = @import("storage");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;

const sys_line = "system = \"ubuntu-26.04\"\n";
const mac: preflight.HostBounds = .{ .cpus = 8, .memory_mib = 16 * 1024, .disk_mib = 100 * 1024 };

fn textOf(report: *const preflight.Report) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try report.writeText(&aw.writer);
    return aw.toOwnedSlice();
}

fn jsonOf(report: *const preflight.Report) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try report.writeJson(&aw.writer);
    return aw.toOwnedSlice();
}

test "a locked plan shows packages, unfree licences, direct checksums, attributed build hosts and bounds" {
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);

    const arm = try preflight.check(report, fixtures.full, &fixtures.full_resolved, .arm64, mac);
    try testing.expectEqual(catalog.Arch.arm64, arm.arch);
    try testing.expectEqual(@as(usize, 6), arm.packages().len);
    try testing.expectEqual(@as(usize, 2), arm.unfreeCount());
    try testing.expectEqual(@as(usize, 1), arm.directCount());
    try testing.expectEqual(@as(u8, 4), arm.cpus);
    try testing.expectEqual(@as(u64, 8192), arm.memory_mib);
    try testing.expectEqual(@as(u64, 20480), arm.disk_mib);

    // 5 nix hosts + storage.googleapis.com + downloads.claude.ai + release-assets.githubusercontent.com = 8.
    try testing.expectEqual(@as(usize, 8), arm.build_hosts.slice().len);
    try testing.expect(arm.build_hosts.contains("storage.googleapis.com"));
    try testing.expect(arm.build_hosts.contains("downloads.claude.ai"));
    try testing.expect(arm.build_hosts.contains("release-assets.githubusercontent.com"));

    const text = try textOf(report);
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "antigravity-cli") != null);
    try testing.expect(std.mem.indexOf(u8, text, "UNFREE") != null);
    try testing.expect(std.mem.indexOf(u8, text, "storage.googleapis.com (antigravity-cli)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "downloads.claude.ai (claude-code)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "release-assets.githubusercontent.com (codex)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "2 unfree packages under vendor licence: antigravity-cli, claude-code") != null);

    const json = try jsonOf(report);
    defer gpa.free(json);
    try testing.expect(std.mem.startsWith(u8, json, "{\"ok\":true,"));
    try testing.expect(std.mem.indexOf(u8, json, "\"licence\":\"unfree\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"asked_by\":\"claude-code\"") != null);
}

test "a plan names each checksum nothing vouched for before, and a Nix that is not Ravine's own" {
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    try toml.parseInto(recipe, sys_line ++ "[packages]\ncodex = \"github:openai/codex\"\ntool = \"https://example.com/tool.tar.gz\"\n", &diag);
    var old = try fixtures.resolveRecipe(gpa, recipe, fixtures.commit_a);
    defer old.deinit();
    var next = try fixtures.resolveRecipe(gpa, recipe, fixtures.commit_a);
    defer next.deinit();
    const changed = try next.arena.allocator().dupe(nix.ResolvedPackage, next.value.packages);
    changed[1].kind.direct.x86_64.?.sha256 = fixtures.sha_d.*;
    next.value.packages = changed;

    const T = struct { previous: ?*const nix.Resolved, version: []const u8 = nix.default_nix_version, first: usize, codex: bool };
    for ([_]T{
        .{ .previous = null, .first = 2, .codex = true },
        // Of the two, only the one that changed is new.
        .{ .previous = &old.value, .first = 1, .codex = false },
        .{ .previous = &next.value, .version = "2.18.1", .first = 0, .codex = false },
    }) |case| {
        next.value.nix_version = case.version;
        var problems: preflight.Problems = .{};
        var plan = try preflight.plan(recipe, &next.value, .arm64, .none, &problems);
        plan.markFirstSeen(case.previous);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try preflight.writePlanText(&plan, &out.writer);
        const text = out.written();
        try testing.expectEqual(case.first, std.mem.count(u8, text, ", checksum first seen now"));
        try testing.expectEqual(case.codex, std.mem.indexOf(u8, text, "github:openai/codex, checksum first seen now") != null);
        try testing.expectEqual(case.first == 1, std.mem.indexOf(u8, text, "  1 direct package checksum seen for the first time now.") != null);
        const other = !std.mem.eql(u8, case.version, nix.default_nix_version);
        try testing.expectEqual(other, std.mem.indexOf(u8, text, "builds with Nix 2.18.1, not " ++ nix.default_nix_version) != null);
        try testing.expectEqual(other or case.first != 0, std.mem.indexOf(u8, text, "Read before you say yes") != null);
    }
}

test "a package without a URL for the target architecture refuses there and passes on the other" {
    const source = sys_line ++ "\n[packages]\nagy = { arm64 = \"https://storage.googleapis.com/a/arm.tar.gz\" }\n";
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);

    try testing.expectError(error.Refused, preflight.check(report, source, null, .x86_64, mac));
    const problems = report.outcome.refused.slice();
    try testing.expectEqual(@as(usize, 1), problems.len);
    try testing.expectEqual(preflight.Reason.package_arch_missing, problems[0].reason);
    try testing.expectEqual(@as(u32, 4), problems[0].line);
    try testing.expectEqualStrings("agy", problems[0].subject);

    const arm = try preflight.check(report, source, null, .arm64, mac);
    try testing.expect(arm.build_hosts.contains("storage.googleapis.com"));
}

test "direct package URLs pointing at loopback, private or IP hosts are refused fail-closed" {
    const cases = [_]struct { host: []const u8, reason: preflight.Reason }{
        .{ .host = "localhost", .reason = .host_loopback },
        .{ .host = "127.0.0.1", .reason = .host_loopback },
        .{ .host = "10.0.0.5", .reason = .host_private },
        .{ .host = "printer.local", .reason = .host_private },
        .{ .host = "1.1.1.1", .reason = .host_address },
    };
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    for (cases) |case| {
        var buf: [256]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "{s}\n[packages]\ncli = \"https://{s}/cli.tar.gz\"\n", .{ sys_line, case.host });
        try testing.expectError(error.Refused, preflight.check(report, src, null, .arm64, mac));
        try testing.expectEqual(case.reason, report.outcome.refused.slice()[0].reason);
    }
}

test "where a host is, by its name as written" {
    const cases = [_]struct { []const u8, preflight.HostClass }{
        .{ "github.com", .public },
        .{ "api.anthropic.com", .public },
        .{ "storage.googleapis.com", .public },
        .{ "localhost", .loopback },
        .{ "db.localhost", .loopback },
        .{ "127.0.0.1", .loopback },
        .{ "10.0.0.5", .private },
        .{ "100.64.0.1", .private },
        .{ "169.254.169.254", .private },
        .{ "172.16.0.1", .private },
        .{ "192.168.1.1", .private },
        .{ "intranet", .private },
        .{ "printer.local", .private },
        .{ "1.1.1.1", .address },
        .{ "2130706433", .address },
        .{ "0x7f.1", .address },
    };
    for (cases) |case| try testing.expectEqual(case[1], preflight.classifyHost(case[0]));
}

test "every host and resource exceeding the host bounds is reported in one pass" {
    const source = sys_line ++
        \\[computer]
        \\cpus = 16
        \\memory = "32G"
        \\disk = "200G"
        \\
        \\[rules]
        \\allow = ["127.0.0.1", "10.0.0.2", "1.1.1.1"]
        \\
    ;
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    try testing.expectError(error.Refused, preflight.check(report, source, null, .arm64, mac));
    try testing.expectEqual(@as(usize, 6), report.outcome.refused.slice().len);
}

test "only the CPUs, the memory and the disk a recipe names are held to the host" {
    const small: preflight.HostBounds = .{ .cpus = 2, .memory_mib = 3900, .disk_mib = 4 * 1024 };
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    // A computer without a recipe is asked for with the same defaults, whatever the host has.
    const defaults = try preflight.check(report, sys_line, null, .arm64, small);
    try testing.expectEqual(preflight.default_cpus, defaults.cpus);
    try testing.expectEqual(preflight.default_memory_mib, defaults.memory_mib);
    for ([_]struct { []const u8, preflight.Reason }{
        .{ "cpus = 4", .cpus_exceed_host },
        .{ "memory = \"4G\"", .memory_exceeds_host },
        .{ "disk = \"8G\"", .disk_exceeds_host },
    }) |case| {
        const source = try std.fmt.allocPrint(gpa, sys_line ++ "[computer]\n{s}\n", .{case[0]});
        defer gpa.free(source);
        try testing.expectError(error.Refused, preflight.check(report, source, null, .arm64, small));
        const problems = report.outcome.refused.slice();
        try testing.expectEqual(@as(usize, 1), problems.len);
        try testing.expectEqual(case[1], problems[0].reason);
        try testing.expect(problems[0].line != 0);
    }
}

test "a disk larger than a computer's checkpoints can be kept of is refused wherever it is built, and the largest is not" {
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const largest = try preflight.check(report, sys_line ++ "[computer]\ndisk = \"64G\"\n", null, .arm64, .none);
    // What a start of the computer opens, and a checkpoint of it.
    try testing.expectEqual(@as(u64, storage.chain.disk_blocks_max) * storage.image.block_size, largest.disk_mib * 1024 * 1024);
    for ([_][]const u8{ "65537M", "100G", "4096G" }) |size| {
        const source = try std.fmt.allocPrint(gpa, sys_line ++ "[computer]\ndisk = \"{s}\"\n", .{size});
        defer gpa.free(source);
        // A recipe kept before the bound still reads: it is listed, shown and removed.
        try testing.expectError(error.Refused, preflight.check(report, source, null, .arm64, .none));
        const problems = report.outcome.refused.slice();
        try testing.expectEqual(@as(usize, 1), problems.len);
        var said: std.Io.Writer.Allocating = .init(gpa);
        defer said.deinit();
        try problems[0].write(&said.writer);
        try testing.expect(std.mem.endsWith(u8, said.written(), "disk: a computer's disk is at most 64G"));
    }
}
