//! Real-stack macOS VM acceptance runner (`feature-contracts-and-scenarios`, `check.sh acceptance`).
//!
//! Runs real-stack acceptance scenarios against `ravine-engine`, `ravine-helper`, `ravine`,
//! `libkrun`, `gvproxy`, and a prepared Linux base disk, emitting executed clause proof lines to
//! `RAVINE_CHECKS_MANIFEST` for verification by `tools/ci/verify-checks.mjs --manifest`.
//!
//! Usage:
//!   zig build acceptance                 Run real-VM acceptance scenarios (fails loudly if VM assets are missing)
//!   zig build acceptance -- --list       Print registered real-VM scenario names
//!   zig build acceptance -- --self-check Verify harness manifest round-trip without VM assets

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const harness = @import("acceptance_harness");

const sys = io.sys;

pub const ScenarioSpec = struct {
    name: []const u8,
    kind: harness.ScenarioKind,
    clauses: []const []const u8,
};

/// Real-VM acceptance scenarios populated as VM assets are staged and MVP scenarios are taken.
pub const scenarios = [_]ScenarioSpec{};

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

    if (scenarios.len == 0) {
        std.debug.print("acceptance: VM assets staged, 0 real-VM scenarios registered yet\n", .{});
        return;
    }

    _ = sys;
}
