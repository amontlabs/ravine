const std = @import("std");
/// The package: its version is the one `ravine --version` and `ravine --llms` give.
const package = @import("build.zig.zon");

/// A module of the engine: the name it is imported by, its root, the modules it imports, and
/// whether `zig build test` runs its tests (`every-check-runs`). The source check reads this
/// table: every file that holds a test must be a root here whose tests run, or be named by
/// `_ = ...` in a test of one.
const Mod = struct {
    name: []const u8,
    root: []const u8,
    imports: []const []const u8,
    /// Whether it links libc, as everything that reaches the system does.
    libc: bool = true,
    /// Whether `zig build test` runs its tests. A module that is not is listed with its reason.
    tested: bool = true,
    /// Whether `zig build test -Dlimits_profile=tiny` runs this module's tests. Modules that never
    /// touch `core/limits.zig` compile and run the same code under both profiles.
    tiny: bool = true,
    /// Whether it imports the C header as C reads it, as `ravine_client_h`.
    header: bool = false,
    /// Whether it imports the path of the `ravine` program this build makes, as `ravine_bin`.
    ravine_bin: bool = false,
    /// Whether it links the boundary's C: its TLS and decoders' glue, and the libraries under them.
    native: bool = false,
    /// Whether `zig build test` builds this module in `ReleaseSafe` by default when `-Doptimize` is
    /// omitted (for CPU-bound test suites where `.safe` wins net wall time over `.debug`).
    test_safe: bool = false,
    /// A step of its own that runs its tests, and what the step says.
    step: ?[]const u8 = null,
    about: []const u8 = "",
};

const modules = [_]Mod{
    // The core and the protocol: no libc, no system.
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{}, .libc = false, .test_safe = true, .step = "test-core", .about = "The core and the protocol: state machine, invariants and codec" },
    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false, .step = "test-io", .about = "The reach outside the process: system calls, the socket and its frames, JSON, the hosts a client reaches and the ssh session to one" },
    // How a Mac reaches a computer over SSH: the managed entries, the include line, and the check `ravine proxy` makes.
    .{ .name = "ssh", .root = "src/ssh/ssh.zig", .imports = &.{"io"}, .tiny = false, .step = "test-ssh", .about = "SSH access: the entries file, the include line, the proxy's check of ssh -G, descriptor passing and the relay" },
    // The sign-in's helper side (`sign-in-from-a-computer`): link reading, the one-shot callback port on the Mac, the opener and the guest's `BROWSER` command. It reaches the system and imports no other module.
    .{ .name = "signin", .root = "src/helper/signin/signin.zig", .imports = &.{}, .tested = false, .tiny = false, .step = "test-signin", .about = "The sign-in's strict link reading, its one-shot loopback callback port, its opener and the guest's BROWSER command, live on loopback" },
    // The helper of a computer on a Mac: its lease and lock, its launchd job, gvproxy, and its
    // readers of the computer's report rings and console.
    .{ .name = "helper_daemon", .root = "src/helper/daemon/daemon.zig", .imports = &.{"io"}, .tested = false, .tiny = false, .step = "test-helper-daemon", .about = "The helper: lease, lock, launchd job, gvproxy, report rings, console, sign-in ports and secrets" },
    .{ .name = "matcher", .root = "src/receipts/matcher/matcher.zig", .imports = &.{}, .libc = false, .tested = false, .tiny = false, .step = "test-matcher", .about = "The report-to-fact matcher: the audit's synthetic runs and the trial MatcherRing's cases" },
    .{ .name = "storage", .root = "src/helper/storage/storage.zig", .imports = &.{"matcher"}, .tiny = false, .test_safe = true, .step = "test-storage", .about = "The helper's storage: deltas, restores, forks, thinning, the journal's observer and their fuzz targets" },
    // Recipes (`made-from-a-recipe`): a recipe's TOML read strictly, its preflight plan, the flake,
    // lock and build script Nix builds it from, the registry of recipes, and the disk kept for
    // each: built once in a computer of its own, checked as ext4 with the storage's reader, and
    // copied for every computer made from it. It never touches the core's limits.
    .{ .name = "recipes", .root = "src/recipes/recipes.zig", .imports = &.{ "io", "helper_daemon", "storage", "ssh" }, .tested = false, .tiny = false, .step = "test-recipes", .about = "Recipes: the TOML a recipe is written in and its fuzz target, the preflight plan and its refusals, the Nix flake, lock and build script, the registry on a simulated machine stopped at every call, and a disk built in a stand-in computer, checked, kept and copied for two computers" },
    // The drivers: the local one, the mock of the tests, and the helper driver, which carries
    // effects out with the helpers, their storage, the SSH entries and the sign-in's opener.
    .{ .name = "drivers", .root = "src/drivers/driver.zig", .imports = &.{ "engine", "io", "helper_daemon", "storage", "ssh", "signin", "recipes" }, .test_safe = true, .step = "test-drivers", .about = "The drivers: the sink, the local and mock drivers, and the helper driver against fake helpers" },
    .{ .name = "recorder", .root = "src/recorder/recorder.zig", .imports = &.{ "engine", "io" }, .tested = false, .tiny = false, .step = "test-recorder", .about = "The recorder: its lines, segments, counts, queries and the kinds a stored line names" },
    .{ .name = "receipts", .root = "src/receipts/export.zig", .imports = &.{ "engine", "io", "recorder" }, .tiny = false, .step = "test-receipts", .about = "Receipts: their sections, gaps and exports" },
    // Panels: an extension's declarative views of the record, folded by the engine. No libc, no system, no other module.
    .{ .name = "panels", .root = "src/panels/panels.zig", .imports = &.{}, .libc = false, .tested = false, .tiny = false, .step = "test-panels", .about = "Panels: their specs checked against fixed limits, the record folded into them, and their fuzz targets" },
    // The helper's decoders of model calls: no libc, no system, no other module. The reading maps
    // of the extensions Ravine ships are embedded from `extensions/` (`shipped_files`).
    .{ .name = "decoders", .root = "src/helper/decoders/decoders.zig", .imports = &.{}, .libc = false, .tested = false, .tiny = false, .test_safe = true, .step = "test-decoders", .about = "The decoders of model calls, read with the shipped reading maps: their facts, the program's account, the tools the provider runs, the readings of the decoders they replaced, and their fuzz targets" },
    // Data-only extensions: their manifest, the grants it shows and the registry, with the
    // manifests of `extensions/` that Ravine ships and their files embedded, and why an import is
    // refused: the maps and panels beside a manifest are read with the decoders and the panels. The
    // helper's adapters read the model hosts from it; it never touches the core's limits.
    .{ .name = "extensions", .root = "src/extensions/extensions.zig", .imports = &.{ "decoders", "panels" }, .tested = false, .tiny = false, .step = "test-extensions", .about = "Data-only extensions: every shipped manifest and its reading maps and panels, imports that change nothing, refusals, limits, the manifest parity corpus and the manifest's fuzz target" },
    .{ .name = "loop", .root = "src/loop/server.zig", .imports = &.{ "engine", "io", "drivers", "recorder", "receipts", "extensions", "panels" }, .step = "test-loop", .about = "The engine's loop: its server, the store, the record and its server, the vault, and its reads" },
    .{ .name = "client", .root = "src/client/client.zig", .imports = &.{ "engine", "io" }, .tested = false, .step = "test-client", .about = "The client: sessions, reads and followers pinned to a history, on the engine's socket or through an ssh relay" },
    // What the hosts of a window share beside the client: how they read, hold and draw a record, what they offer, and the checks they make.
    .{ .name = "appcore", .root = "src/appcore/appcore.zig", .imports = &.{ "engine", "io", "ssh", "recipes", "receipts" }, .tested = false, .step = "test-appcore", .about = "What the hosts of a window share: how they read, hold and draw a record and cut its receipts, History, the recipes and the names they offer, and the checks they make before they send or open anything" },
    .{ .name = "ravine_client", .root = "src/client/c.zig", .imports = &.{ "engine", "io", "client", "extensions", "ssh", "appcore" }, .tested = false, .step = "test-ravine-client", .about = "The C client wrapper's unit tests" },
    .{ .name = "main_engine", .root = "src/main_engine.zig", .imports = &.{ "io", "loop", "drivers" }, .tested = false, .step = "test-main-engine", .about = "ravine-engine's command line and failure names" },
    // `ravine`, the command, on the client.
    .{ .name = "command", .root = "src/command/command.zig", .imports = &.{ "engine", "io", "client", "ssh", "recipes", "extensions" }, .tested = false, .step = "test-command-unit", .about = "The ravine command's unit tests: parsing, formatting, manifest and help" },
    // The helper's network boundary: TLS, HTTP/1.1, WebSocket, the secret swap and the search of
    // replies. It links OpenSSL, zstd, brotli and zlib (`linkBoundary`).
    .{ .name = "boundary", .root = "src/helper/boundary/boundary.zig", .imports = &.{}, .tiny = false, .native = true, .test_safe = true, .step = "test-boundary", .about = "The network boundary: TLS, HTTP/1.1, WebSocket, the secret swap, the search of replies, the policy's epochs, and the audits' exploits" },
    // The checks.
    .{ .name = "source_check", .root = "check/source_check.zig", .imports = &.{}, .libc = false, .tiny = false, .test_safe = true },
    .{ .name = "sim", .root = "sim/sim.zig", .imports = &.{"engine"}, .libc = false, .test_safe = true },
    .{ .name = "matcher_sim", .root = "sim/matcher_sim.zig", .imports = &.{"matcher"}, .libc = false, .tested = false, .tiny = false, .test_safe = true, .step = "test-matcher-sim", .about = "The matcher's simulator's fixed seeds, scripted traces and planted faults" },
    // The helper's adapters: the decoders as the boundary reaches them, with the model hosts of
    // the shipped extensions that hold a reading map, the report rings and the journal's observer
    // fed to the matcher, and the write hook over the delta store. It links no C of its own: the
    // boundary's comes with its module.
    .{ .name = "helper_adapters", .root = "src/helper/adapters/adapters.zig", .imports = &.{ "decoders", "extensions", "boundary", "helper_daemon", "matcher", "storage", "io" }, .tested = false, .tiny = false, .step = "test-helper-adapters", .about = "The helper's adapters: decoders for the boundary with the shipped extensions' reading maps and model hosts, report rings and the observer into the matcher, and the write hook over the delta store" },
    // `ravine-helper`'s runs: the prep boot, a computer's managed helper, the control socket served
    // to every connection, and the process's own path, libkrun, signals and pty.
    .{ .name = "helper_runner", .root = "src/helper/runner.zig", .imports = &.{ "io", "helper_daemon", "helper_adapters", "boundary", "decoders", "storage", "matcher", "signin", "ssh" }, .tiny = false, .step = "test-helper-runner", .about = "ravine-helper's runs: the prep boot, the managed helper against a stand-in libkrun, its control socket, boundary, storage and gvproxy" },
    // `ravine-helper`, the helper's program: its command line and its three ways of running.
    .{ .name = "main_helper", .root = "src/main_helper.zig", .imports = &.{ "io", "helper_daemon", "helper_runner" }, .tested = false, .tiny = false, .step = "test-main-helper", .about = "ravine-helper's command line: the guard, the prep boot and run" },
    .{ .name = "storage_sim", .root = "sim/storage_sim.zig", .imports = &.{"storage"}, .tested = false, .tiny = false, .test_safe = true, .step = "test-storage-sim", .about = "The storage's simulator's fixed seeds and planted faults" },
    .{ .name = "loop_sim", .root = "sim/loop_sim.zig", .imports = &.{ "engine", "io", "recorder", "receipts", "loop" }, .test_safe = true, .step = "test-loop-sim", .about = "The loop's simulator's fixed seeds and planted faults" },
    .{ .name = "helper_sim", .root = "sim/helper_sim.zig", .imports = &.{"helper_daemon"}, .tested = false, .tiny = false, .test_safe = true, .step = "test-helper-sim", .about = "The helper world's simulator: fixed seeds, every action fired, every planted fault caught" },
    // What the suites share; its own code is tested through them, and it holds no test.
    .{ .name = "support", .root = "test/support.zig", .imports = &.{ "engine", "io", "loop", "drivers", "client", "recorder" }, .tested = false },
    .{ .name = "test_auth", .root = "test/auth_hostile.zig", .imports = &suite_imports, .header = true, .step = "test-auth", .about = "Every call is authenticated: hostile peers, frames and secrets" },
    .{ .name = "test_record_version", .root = "test/record_version_test.zig", .imports = &.{ "engine", "io", "recorder", "support" }, .tested = false, .step = "test-record-version", .about = "Old records stay readable" },
    .{ .name = "test_record_reads", .root = "test/record_reads_test.zig", .imports = &suite_imports, .test_safe = true, .step = "test-record-reads", .about = "Reads of a record, its checkpoints and receipts, against a reading of the whole record" },
    .{ .name = "test_c_api", .root = "test/c_api_test.zig", .imports = &suite_imports, .header = true, .ravine_bin = true, .step = "test-c-api", .about = "The C interface: handles, buffers, leaks and clients in lockstep" },
    .{ .name = "test_engine", .root = "test/engine_test.zig", .imports = &suite_imports, .header = true, .step = "test-engine", .about = "The engine's loop: durability, replay, restart and the record" },
    .{ .name = "test_oom", .root = "test/oom_test.zig", .imports = &suite_imports, .step = "test-oom", .about = "Every allocation of every entry point that allocates, failed" },
    .{ .name = "test_server_oom", .root = "test/server_oom_test.zig", .imports = &suite_imports, .step = "test-server-oom", .about = "The server on its socket: every allocation of every step it takes, failed" },
    .{ .name = "test_fuzz", .root = "test/fuzz_test.zig", .imports = &suite_imports, .tested = false, .step = "test-fuzz", .about = "Every parser on its corpus, its limits and its round trips; with --fuzz, fuzzed" },
    .{ .name = "test_command", .root = "test/command_test.zig", .imports = &(suite_imports ++ [_][]const u8{"recipes"}), .ravine_bin = true, .step = "test-command", .about = "The ravine command against a live engine: every group, its JSON lines, its exit codes and its secrets" },
    .{ .name = "test_older_log", .root = "test/older_log_test.zig", .imports = &.{ "engine", "io", "loop" }, .tested = false, .step = "test-older-log", .about = "The logs an older build wrote replay to what that build held" },
    .{ .name = "test_persistence", .root = "test/persistence_test.zig", .imports = &suite_imports, .tested = false, .step = "test-persistence", .about = "Secrets, the record and the data directory in the cases the simulators do not generate" },
    .{ .name = "test_record_stream", .root = "test/record_stream_test.zig", .imports = &(suite_imports ++ [_][]const u8{ "helper_runner", "helper_daemon", "storage", "matcher" }), .step = "test-record-stream", .about = "A helper's lines sent over record.sock to a live engine, and read back through its reads" },
    .{ .name = "test_extension_rules", .root = "test/extension_rules_test.zig", .imports = &.{ "engine", "io", "drivers", "client", "support", "extensions", "helper_daemon", "helper_runner", "boundary", "storage" }, .tested = false, .step = "test-extension-rules", .about = "The shipped model extensions' rules installed together on one computer through a live engine, in its lease, and decided by the boundary" },
    .{ .name = "test_known_red", .root = "test/known_red.zig", .imports = &.{ "engine", "io", "drivers", "client", "support", "appcore", "helper_adapters", "helper_daemon", "helper_runner", "boundary", "storage" }, .step = "test-known-red", .about = "The bugs known and not fixed yet: each still reproduces, or its quarantine is over" },
    .{ .name = "test_driver_contract", .root = "test/driver_contract_test.zig", .imports = &.{ "engine", "io", "drivers", "helper_daemon", "storage", "signin", "helper_runner" }, .tested = false, .step = "test-driver-contract", .about = "Parametric contract matrix over every API call, effect, and MockDriver vs HelperDriver parity" },
    .{ .name = "test_said_once", .root = "test/said_once_test.zig", .imports = &.{ "engine", "io", "loop", "drivers", "client", "support", "helper_daemon", "helper_runner", "signin", "boundary" }, .tested = false, .step = "test-said-once", .about = "What a helper says once, from its real socket server through the real driver into an engine" },
    .{ .name = "acceptance_harness", .root = "test/acceptance/harness.zig", .imports = &.{"io"}, .tested = false, .tiny = false, .step = "test-acceptance-harness", .about = "Scenario clause tracker, contrast non-vacuity checks, and executed-checks JSONL manifest writer" },
    // Real-VM acceptance runners: compiled by `zig build test` and run by `zig build acceptance` / `zig build acceptance-linux`; hold no `test` blocks.
    .{ .name = "acceptance", .root = "test/acceptance/acceptance_runner.zig", .imports = &.{ "io", "acceptance_harness", "helper_runner" }, .tested = false },
    .{ .name = "acceptance_linux", .root = "test/acceptance/linux_acceptance_runner.zig", .imports = &.{ "io", "acceptance_harness", "helper_runner" }, .tested = false },
    .{ .name = "e2e_engine", .root = "test/e2e_engine.zig", .imports = &.{ "engine", "io", "drivers", "recorder", "loop", "client", "support" }, .tested = false, .step = "test-e2e-engine", .about = "The test-only E2E engine harness: its command line, its commands and its lifecycle" },
    // What reads of a large record cost the engine: a program that measures, and holds no test.
    .{ .name = "bench", .root = "test/read_bench.zig", .imports = &(suite_imports ++ [_][]const u8{"storage"}), .tested = false },
    // Grouped fast test roots for `zig build test` (preserving every standalone `test-*` step above).
    .{ .name = "fast_tiny_client_tests", .root = "src/fast_tiny_client_test.zig", .imports = &.{ "engine", "io", "loop", "drivers", "ssh", "recipes", "receipts" } },
    .{ .name = "fast_tiny_cli_tests", .root = "src/fast_tiny_cli_test.zig", .imports = &.{ "engine", "io", "client", "extensions", "ssh", "recipes", "appcore" } },
    .{ .name = "fast_unit_base_tests", .root = "src/fast_unit_base_test.zig", .imports = &.{}, .libc = false, .tiny = false, .test_safe = true },
    .{ .name = "fast_unit_records_tests", .root = "src/fast_unit_records_test.zig", .imports = &.{ "engine", "io", "decoders", "panels" }, .tiny = false, .test_safe = true },
    .{ .name = "fast_unit_adapters_tests", .root = "src/fast_unit_adapters_test.zig", .imports = &.{ "decoders", "extensions", "boundary", "helper_daemon", "matcher", "storage", "io" }, .tiny = false },
    .{ .name = "fast_unit_helper_tests", .root = "src/fast_unit_helper_test.zig", .imports = &.{ "io", "helper_daemon", "helper_runner", "storage", "ssh" }, .tiny = false },
    .{ .name = "fast_sim_tests", .root = "sim/fast_sim_test.zig", .imports = &.{ "matcher", "storage", "helper_daemon" }, .tiny = false, .test_safe = true },
    .{ .name = "fast_suite_tests", .root = "test/fast_suite_test.zig", .imports = &.{ "engine", "io", "drivers", "recorder", "receipts", "loop", "client", "command", "support", "extensions", "helper_daemon", "helper_runner", "boundary", "storage", "signin" } },
};

/// The extensions Ravine ships, each a folder of `extensions/` holding its `manifest.json`.
const shipped_extensions = [_][]const u8{ "anthropic", "openai", "google", "github", "npm", "pypi", "local-model" };

/// The files beside a shipped manifest that it names, each the one copy of its text: the
/// extension, the file, and the name the modules embed it by. The decoders embed the reading
/// maps (`rmap/providers.zig`), and the extensions' registry every file (`registry.zig`).
const shipped_files = [_]struct { ext: []const u8, file: []const u8, embed: []const u8 }{
    .{ .ext = "anthropic", .file = "messages.rvn", .embed = "map_anthropic_messages" },
    .{ .ext = "anthropic", .file = "traffic.json", .embed = "panel_anthropic_traffic" },
    .{ .ext = "openai", .file = "responses.rvn", .embed = "map_openai_responses" },
    .{ .ext = "openai", .file = "chat.rvn", .embed = "map_openai_chat" },
    .{ .ext = "openai", .file = "responses-traffic.json", .embed = "panel_openai_responses_traffic" },
    .{ .ext = "openai", .file = "chat-traffic.json", .embed = "panel_openai_chat_traffic" },
    .{ .ext = "google", .file = "gemini.rvn", .embed = "map_gemini" },
    .{ .ext = "google", .file = "traffic.json", .embed = "panel_google_traffic" },
};

/// What the suites of `test/` import: every module of the engine.
const suite_imports = [_][]const u8{ "engine", "io", "drivers", "recorder", "receipts", "loop", "client", "ravine_client", "command", "support" };

const LimitsProfile = enum { prod, tiny };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // The engine ships with runtime safety checks on (`tigerstyle-by-place`).
    const opt_arg = b.option(std.builtin.Optimize, "optimize", "Optimization mode: safe (default) or debug");
    const optimize = opt_arg orelse .safe;
    const debug_optimize = opt_arg orelse .debug;
    switch (optimize) {
        .debug, .safe => {},
        // Every build of the engine keeps its runtime safety checks.
        .fast, .small => std.process.fatal("the engine is built only with runtime safety checks on: -Doptimize=safe or debug, not {t}", .{optimize}),
    }
    switch (b.graph.release_mode) {
        .off, .any, .safe => {},
        .fast, .small => std.process.fatal("the engine is built only with runtime safety checks on: --release=safe, not {t}", .{b.graph.release_mode}),
    }
    // The limits the core's tables are built with: `prod`, or `tiny` so that a short run fills
    // every table, wraps the ring and evicts sessions.
    const limits_profile = b.option(LimitsProfile, "limits_profile", "Limits of the core's tables: prod (default) or tiny") orelse .prod;
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name holds this text") orelse &.{};
    const roots_arg = b.option([]const u8, "roots", "Comma-separated tested module names to run in `zig build test`");
    const sims_arg = b.option([]const u8, "sims", "Comma-separated simulator names to run in `zig build sims` (sim, sim-tiny, loop-sim, matcher-sim, storage-sim, helper-sim)");
    var selected_roots: [modules.len]bool = @splat(false);
    if (roots_arg) |raw| {
        if (raw.len == 0) std.process.fatal("empty -Droots list: pass comma-separated tested module names", .{});
        var it = std.mem.splitScalar(u8, raw, ',');
        while (it.next()) |name| {
            if (name.len == 0) std.process.fatal("empty entry in -Droots: {s}", .{raw});
            const idx = for (modules, 0..) |m, i| {
                if (std.mem.eql(u8, m.name, name)) break i;
            } else std.process.fatal("unknown module in -Droots: {s}", .{name});
            const m = modules[idx];
            if (!m.tested) {
                std.process.fatal("module {s} in -Droots is not a `zig build test` root", .{name});
            }
            if (limits_profile == .tiny and !m.tiny) {
                std.process.fatal("module {s} in -Droots is excluded from -Dlimits_profile=tiny", .{name});
            }
            if (selected_roots[idx]) {
                std.process.fatal("duplicate module in -Droots: {s}", .{name});
            }
            selected_roots[idx] = true;
        }
    }
    // Strip DWARF debug info only when requested (e.g. bundled Linux server binaries pushed over SSH).
    const strip = b.option(bool, "strip", "Strip debug info from built modules") orelse false;
    // A step whose result is cached says no count: the check runs every step again, so that each
    // says how many tests it ran (`every-check-runs`).
    const rerun = b.option(bool, "rerun", "Run every test step again, even when its result is cached") orelse false;

    // The source check reads the tree where it is: its paths, for its own test.
    const paths = b.addOptions();
    paths.addOptionPathDirectory("src_dir", b.path("src"));
    paths.addOptionPathUntracked("engine_dir", b.path("."));
    paths.addOptionPathDirectory("planted_dir", b.path("check/planted"));
    // The C header as C reads it, so a test can hold its numbers and layouts against the library's.
    const header_mod = b.addTranslateC(.{
        .root_source_file = b.path("include/ravine_client.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();

    // Where the boundary's libraries are: on macOS, Homebrew's, linked statically.
    const native: Native = .{
        .homebrew = b.option([]const u8, "homebrew", "Prefix that holds zstd and brotli on macOS (default /opt/homebrew)") orelse "/opt/homebrew",
        .tls = b.option([]const u8, "tls", "Prefix of OpenSSL on macOS (default <homebrew>/opt/openssl@3.6)"),
        .boundary_prefix = b.option([]const u8, "boundary_prefix", "Prefix holding static include/ and lib/ archives (OpenSSL, zstd, brotli, zlib) for non-macOS builds"),
    };

    const build_info = b.addOptions();
    build_info.addOption([]const u8, "version", package.version);
    const build_info_mod = build_info.createModule();
    // The boundary's relay and service channel as text, so that the recorder's test reads every
    // kind they write from the files themselves. Copies, not modules of their own.
    const text_copies = b.addWriteFiles();
    const relay_text = text_copies.addCopyFile(b.path("src/helper/boundary/relay.zig"), "relay.zig.txt");
    const service_text = text_copies.addCopyFile(b.path("src/helper/boundary/service.zig"), "service.zig.txt");
    const shared: SharedInputs = .{
        .paths = paths,
        .build_info = build_info_mod,
        .relay_text = relay_text,
        .service_text = service_text,
    };

    const made = makeModules(b, target, optimize, limits_profile, strip, header_mod, native, shared);
    // Test roots (unless marked `.test_safe = true`) and test-only harness executables (`gvguard`,
    // `ravine-e2e-engine`, `ravine-acceptance`, `ravine-acceptance-linux`, and `test`'s bitrot
    // check of `bench`) never ship: default them to fast `Debug` (keeping 100% runtime safety
    // checks) while honoring explicit `-Doptimize=...` and `-Dlimits_profile=...`, and keeping all
    // shipped binaries, simulators, `source-check`, `zig build bench`, and CPU-bound `.test_safe`
    // roots in `optimize` (`ReleaseSafe`).
    const debug_header_mod = if (debug_optimize == optimize) header_mod else b.addTranslateC(.{
        .root_source_file = b.path("include/ravine_client.h"),
        .target = target,
        .optimize = debug_optimize,
    }).createModule();
    const debug_made = if (debug_optimize == optimize) made else makeModules(b, target, debug_optimize, limits_profile, strip, debug_header_mod, native, shared);

    // `gvguard`, gvproxy's guard as a program of its own, and its path for the helper's tests.
    // Its module is gvproxy's file alone, so that the helper's module, which the tests import
    // with the path, is not part of it. Never ships: defaults to `Debug` unless `-Doptimize` is set.
    const guard_mod = b.createModule(.{ .root_source_file = b.path("src/helper/daemon/gvproxy.zig"), .target = target, .optimize = debug_optimize, .link_libc = true });
    guard_mod.addImport("io", moduleOf(debug_made, "io"));
    const guard_main = b.createModule(.{ .root_source_file = b.path("src/helper/daemon/gvguard_main.zig"), .target = target, .optimize = debug_optimize, .link_libc = true });
    guard_main.addImport("helper_guard", guard_mod);
    const gvguard_exe = b.addExecutable(.{ .name = "gvguard", .root_module = guard_main });
    const gvguard = b.addOptions();
    gvguard.addOptionPath("path", gvguard_exe.getEmittedBin());
    moduleOf(made, "helper_daemon").addOptions("gvguard", gvguard);
    moduleOf(made, "fast_unit_records_tests").addOptions("gvguard", gvguard);

    // The runner's tests start gvproxy under `gvguard` too. Its options hold the path under a
    // name of their own: two modules of one file would not build.
    const runner_guard = b.addOptions();
    runner_guard.addOptionPath("gvguard_path", gvguard_exe.getEmittedBin());
    moduleOf(made, "helper_runner").addOptions("runner_guard", runner_guard);
    if (debug_optimize != optimize) {
        moduleOf(debug_made, "helper_daemon").addOptions("gvguard", gvguard);
        moduleOf(debug_made, "fast_unit_records_tests").addOptions("gvguard", gvguard);
        moduleOf(debug_made, "helper_runner").addOptions("runner_guard", runner_guard);
    }

    // `ravine`, the command, and its path for the suite that runs it as a program.
    const ravine_exe = b.addExecutable(.{ .name = "ravine", .root_module = moduleOf(made, "command") });
    const ravine_bin = b.addOptions();
    ravine_bin.addOptionPath("path", ravine_exe.getEmittedBin());
    for (modules, made) |m, mod| {
        if (m.ravine_bin) mod.addOptions("ravine_bin", ravine_bin);
    }
    if (debug_optimize != optimize) {
        for (modules, debug_made) |m, mod| {
            if (m.ravine_bin) mod.addOptions("ravine_bin", ravine_bin);
        }
    }

    // Tests: every module the table says runs its tests, plus every standalone `test-*` developer
    // step (whether `zig build test` runs it directly or through a grouped fast test root).
    const test_step = b.step("test", "Run every test: the engine, its checks, the simulators' fixed seeds, OOM and fuzz corpora");
    for (modules, 0..) |m, i| {
        if (!m.tested and m.step == null) continue;
        const test_opt = if (m.test_safe) optimize else debug_optimize;
        const mod = if (m.test_safe) made[i] else debug_made[i];
        // A module with the boundary's C is tested as a module of its own, which also links
        // the compressors its tests make replies with: none of them ships.
        const root = if (m.native) tested: {
            const t_mod = b.createModule(.{ .root_source_file = b.path(m.root), .target = target, .optimize = test_opt, .link_libc = m.libc, .strip = strip });
            linkBoundary(b, t_mod, target, native, true);
            // The Local Model extension's manifest as Ravine ships it, so that the service
            // channel's test decides real calls with its rules.
            if (std.mem.eql(u8, m.name, "boundary")) {
                t_mod.addAnonymousImport("shipped_local_model", .{ .root_source_file = b.path("../extensions/local-model/manifest.json") });
                t_mod.addAnonymousImport("gvproxy_patches", .{ .root_source_file = gvproxyPatches(b) });
            }
            break :tested t_mod;
        } else mod;
        const t = b.addTest(.{ .root_module = root, .filters = test_filters });
        const run = b.addRunArtifact(t);
        run.has_side_effects = rerun;
        const include_in_test = if (roots_arg != null)
            selected_roots[i]
        else
            m.tested and (limits_profile == .prod or m.tiny);
        if (include_in_test) {
            test_step.dependOn(&run.step);
        }
        if (m.step) |name| b.step(name, m.about).dependOn(&run.step);
    }

    // The source check, over every file of `src/`, the planted files and the tree's tests.
    const check_exe = b.addExecutable(.{ .name = "source-check", .root_module = moduleOf(made, "source_check") });
    const run_check = b.addRunArtifact(check_exe);
    run_check.addDirectoryArg(b.path("src"));
    run_check.addDirectoryArg(b.path("."));
    run_check.addDirectoryArg(b.path("check/planted"));
    // It reads files a directory argument does not hash, `build.zig` and `test/` among them:
    // it runs every time.
    run_check.has_side_effects = true;
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("check"), b.path("sim"), b.path("test") },
        .check = true,
    });
    const check_step = b.step("check-source", "Read every file of src for refused forms, check every test runs, and check formatting");
    check_step.dependOn(&run_check.step);
    check_step.dependOn(&fmt.step);

    // The simulator of the core, over a range of seeds, with the limits of the build or `tiny`.
    const seed = b.option(u64, "seed", "First seed of the simulator (default 1)") orelse 1;
    const seeds = b.option(u64, "seeds", "Number of seeds the simulator runs (default 48)") orelse 48;
    const steps = b.option(u64, "steps", "Steps of each simulated history (default 24000)") orelse 24000;
    const sim_args = [_][]const u8{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{seeds}), b.fmt("{d}", .{steps}) };
    const sim_exe = b.addExecutable(.{ .name = "sim", .root_module = moduleOf(made, "sim") });
    const run_sim = b.addRunArtifact(sim_exe);
    passSimArgs(run_sim, &sim_args);
    b.step("sim", "Run the simulator over a range of seeds").dependOn(&run_sim.step);
    const engine_tiny = engineModule(b, target, optimize, .tiny, strip);
    const sim_tiny_mod = b.createModule(.{
        .root_source_file = b.path("sim/sim.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "engine", .module = engine_tiny }},
    });
    const sim_tiny_exe = b.addExecutable(.{ .name = "sim-tiny", .root_module = sim_tiny_mod });
    const run_sim_tiny = b.addRunArtifact(sim_tiny_exe);
    passSimArgs(run_sim_tiny, &sim_args);
    b.step("sim-tiny", "Run the simulator with the tiny limits, which fill every table").dependOn(&run_sim_tiny.step);

    // The loop's simulator: every call of the scripted history, then random histories and the
    // secret's two values, over a range of seeds.
    const loop_sim_exe = b.addExecutable(.{ .name = "loop-sim", .root_module = moduleOf(made, "loop_sim") });
    const run_loop_sim = b.addRunArtifact(loop_sim_exe);
    const loop_steps = b.option(u64, "loop_steps", "Steps of each random history of the loop's simulator (default 2000)") orelse 2000;
    const stride = b.option(u64, "stride", "The loop's simulator strikes every stride-th call of its scripted history (default 1)") orelse 1;
    passSimArgs(run_loop_sim, &.{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{@min(seeds, 4)}), b.fmt("{d}", .{loop_steps}), b.fmt("{d}", .{stride}) });
    b.step("loop-sim", "Run the loop's simulator: every call of its history struck, random histories, the secret's two values").dependOn(&run_loop_sim.step);

    // The matcher's simulator: the kernel ring, the disk source, the boundary and the matcher,
    // with two runs, one hostile, over a range of seeds, then every planted fault caught.
    const matcher_sim_exe = b.addExecutable(.{ .name = "matcher-sim", .root_module = moduleOf(made, "matcher_sim") });
    const run_matcher_sim = b.addRunArtifact(matcher_sim_exe);
    const matcher_steps = b.option(u64, "matcher_steps", "Steps of each history of the matcher's simulator (default 400)") orelse 400;
    passSimArgs(run_matcher_sim, &.{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{@max(seeds, 64)}), b.fmt("{d}", .{matcher_steps}) });
    b.step("matcher-sim", "Run the matcher's simulator: MatcherRing's laws over a range of seeds, and every planted fault caught").dependOn(&run_matcher_sim.step);

    // The storage's simulator: the delta store, restores, forks and thinning on a simulated
    // machine, struck at every call by each crash and by a full volume, then every planted
    // fault caught.
    const storage_sim_exe = b.addExecutable(.{ .name = "storage-sim", .root_module = moduleOf(made, "storage_sim") });
    const run_storage_sim = b.addRunArtifact(storage_sim_exe);
    const storage_seeds = b.option(u64, "storage_seeds", "Seeds of the storage simulator (default 64)") orelse 64;
    const storage_steps = b.option(u64, "storage_steps", "Steps of each random history of the storage's simulator (default 300)") orelse 300;
    passSimArgs(run_storage_sim, &.{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{storage_seeds}), b.fmt("{d}", .{storage_steps}) });
    b.step("storage-sim", "Run the storage's simulator: every call struck by every crash and a full volume, random histories, and every planted fault caught").dependOn(&run_storage_sim.step);

    // The helper world's simulator: random histories with faults, each settled within its
    // number of steps and probed when it had no fault, then every planted fault caught.
    const helper_sim_exe = b.addExecutable(.{ .name = "helper-sim", .root_module = moduleOf(made, "helper_sim") });
    const run_helper_sim = b.addRunArtifact(helper_sim_exe);
    const helper_seeds = b.option(u64, "helper_seeds", "Seeds of the helper world's simulator (default 300)") orelse 300;
    const helper_steps = b.option(u64, "helper_steps", "Steps of each history of the helper world's simulator (default 400)") orelse 400;
    passSimArgs(run_helper_sim, &.{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{helper_seeds}), b.fmt("{d}", .{helper_steps}) });
    b.step("helper-sim", "Run the helper world's simulator: random histories, settles, probes and planted faults").dependOn(&run_helper_sim.step);

    // Every simulator concurrently in one build graph (or the subset selected by `-Dsims`).
    const all_sims = [_]struct { name: []const u8, step: *std.Build.Step }{
        .{ .name = "sim", .step = &run_sim.step },
        .{ .name = "sim-tiny", .step = &run_sim_tiny.step },
        .{ .name = "loop-sim", .step = &run_loop_sim.step },
        .{ .name = "matcher-sim", .step = &run_matcher_sim.step },
        .{ .name = "storage-sim", .step = &run_storage_sim.step },
        .{ .name = "helper-sim", .step = &run_helper_sim.step },
    };
    const sims_step = b.step("sims", "Run every simulator concurrently: core (prod and tiny), loop, matcher, storage and helper");
    if (sims_arg) |raw| {
        if (raw.len == 0) std.process.fatal("empty -Dsims list: expected one or more of sim, sim-tiny, loop-sim, matcher-sim, storage-sim, helper-sim", .{});
        var selected_sims: [all_sims.len]bool = @splat(false);
        var it = std.mem.splitScalar(u8, raw, ',');
        while (it.next()) |name| {
            if (name.len == 0) std.process.fatal("empty entry in -Dsims: {s}", .{raw});
            const idx = for (all_sims, 0..) |s, i| {
                if (std.mem.eql(u8, s.name, name)) break i;
            } else std.process.fatal("unknown simulator in -Dsims: {s} (expected one of: sim, sim-tiny, loop-sim, matcher-sim, storage-sim, helper-sim)", .{name});
            if (selected_sims[idx]) {
                std.process.fatal("duplicate simulator in -Dsims: {s}", .{name});
            }
            selected_sims[idx] = true;
        }
        for (all_sims, selected_sims) |s, on| {
            if (on) sims_step.dependOn(s.step);
        }
    } else {
        for (all_sims) |s| sims_step.dependOn(s.step);
    }

    // `ravine-engine`, the engine's program.
    const engine_exe = b.addExecutable(.{ .name = "ravine-engine", .root_module = moduleOf(made, "main_engine") });
    const install_engine = b.addInstallArtifact(engine_exe, .{});
    b.getInstallStep().dependOn(&install_engine.step);

    // `ravine-helper`, the helper of a computer, and gvproxy's guard as `--gvproxy-guard`.
    const helper_exe = b.addExecutable(.{ .name = "ravine-helper", .root_module = moduleOf(made, "main_helper") });
    const install_helper = b.addInstallArtifact(helper_exe, .{});
    b.getInstallStep().dependOn(&install_helper.step);

    // `ravine`, the command.
    const install_ravine = b.addInstallArtifact(ravine_exe, .{});
    b.getInstallStep().dependOn(&install_ravine.step);

    // `server-bins`: the three programs pushed to a Linux server (`ravine`, `ravine-engine`,
    // `ravine-helper`), without `libravine_client.a`.
    const server_bins = b.step("server-bins", "Build ravine, ravine-engine and ravine-helper without libravine_client");
    server_bins.dependOn(&install_engine.step);
    server_bins.dependOn(&install_helper.step);
    server_bins.dependOn(&install_ravine.step);

    // `libravine_client`, the client's C interface, and its header.
    const lib = b.addLibrary(.{ .linkage = .static, .name = "ravine_client", .root_module = moduleOf(made, "ravine_client") });
    lib.installHeader(b.path("include/ravine_client.h"), "ravine_client.h");
    b.installArtifact(lib);

    // `ravine-e2e-engine`, the engine with a mock driver for the Mac app's end-to-end tests. Only
    // its own step installs it: it is not a product, and `zig build` never installs it. Built in
    // `Debug` so cold builds of `e2e-engine` and `zig build test` skip redundant LLVM optimization
    // (RavineE2ETests runtime is identical: ~15.7s vs ~16.0s in ReleaseSafe).
    const e2e_exe = b.addExecutable(.{ .name = "ravine-e2e-engine", .root_module = moduleOf(debug_made, "e2e_engine") });
    const install_e2e = b.addInstallArtifact(e2e_exe, .{});
    b.step("e2e-engine", "Build the test-only E2E engine harness, the engine with a mock driver").dependOn(&install_e2e.step);

    // `acceptance`, the real-stack macOS VM acceptance runner. `zig build check-bitrot` (and
    // `zig build test` under `prod` without `-Droots`) compiles it so it never bitrots;
    // `zig build acceptance` runs it (or `-Dacceptance_mode=list|self-check`).
    const acceptance_exe = b.addExecutable(.{ .name = "ravine-acceptance", .root_module = moduleOf(debug_made, "acceptance") });
    const run_acceptance = b.addRunArtifact(acceptance_exe);
    const acceptance_mode = b.option([]const u8, "acceptance_mode", "Mode for `zig build acceptance`: run (default), list, or self-check") orelse "run";
    if (std.mem.eql(u8, acceptance_mode, "list")) {
        run_acceptance.addArg("--list");
    } else if (std.mem.eql(u8, acceptance_mode, "self-check")) {
        run_acceptance.addArg("--self-check");
    }
    run_acceptance.has_side_effects = true;
    b.step("acceptance", "Run real-stack macOS VM acceptance scenarios and emit executed-checks JSONL manifest").dependOn(&run_acceptance.step);

    const acceptance_linux_exe = b.addExecutable(.{ .name = "ravine-acceptance-linux", .root_module = moduleOf(debug_made, "acceptance_linux") });
    const run_acceptance_linux = b.addRunArtifact(acceptance_linux_exe);
    if (std.mem.eql(u8, acceptance_mode, "list")) {
        run_acceptance_linux.addArg("--list");
    } else if (std.mem.eql(u8, acceptance_mode, "self-check")) {
        run_acceptance_linux.addArg("--self-check");
    }
    run_acceptance_linux.has_side_effects = true;
    b.step("acceptance-linux", "Run real-stack x86_64 Linux KVM VM acceptance scenarios and emit executed-checks JSONL manifest").dependOn(&run_acceptance_linux.step);

    // `bench`, which measures what reads of a large record cost the engine. `zig build check-bitrot`
    // (and `zig build test` under `prod` without `-Droots`) compile-checks it in fast `Debug`
    // (unless `-Doptimize` is set) so it never bitrots; `zig build bench` builds and runs it with
    // `optimize` (`ReleaseSafe`) so measurements match what ships.
    const bench_check_exe = b.addExecutable(.{ .name = "bench-check", .root_module = moduleOf(debug_made, "bench") });
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = moduleOf(made, "bench") });
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_mode = b.option([]const u8, "bench", "What `zig build bench` measures: reads, startup, vault, secrets, ingest, export or first-touch (default reads)") orelse "reads";
    const bench_n = b.option(u64, "bench_n", "Lines of the record, scopes, secrets, or blocks of a disk `zig build bench` measures with (default 20000)") orelse 20000;
    run_bench.addArgs(&.{ bench_mode, b.fmt("{d}", .{bench_n}) });
    run_bench.has_side_effects = true;
    b.step("bench", "Measure what reads of a large record cost the engine, and what a checkpoint costs the writes after it: -Dbench=reads|startup|vault|secrets|ingest|export|first-touch -Dbench_n=<lines|scopes|secrets|blocks>").dependOn(&run_bench.step);

    // Compile-check the non-tested harness executables so they never bitrot. `zig build test`
    // depends on this under `prod` when `-Droots` is omitted; `tiny` runs only tests that depend
    // on `limits_profile` and skips re-compiling these non-tested executables.
    const check_bitrot_step = b.step("check-bitrot", "Compile-check non-tested harness executables (e2e-engine, acceptance, acceptance-linux, bench) in Debug");
    check_bitrot_step.dependOn(&e2e_exe.step);
    check_bitrot_step.dependOn(&acceptance_exe.step);
    check_bitrot_step.dependOn(&acceptance_linux_exe.step);
    check_bitrot_step.dependOn(&bench_check_exe.step);
    if (limits_profile == .prod and roots_arg == null) {
        test_step.dependOn(check_bitrot_step);
    }
}

/// A Zig file whose `all` is the text of every patch of `vm/gvproxy/patches`, in their order, so
/// that a test reads what gvproxy refuses from the series it is built from. A patch added to the
/// folder is in it at the next build.
fn gvproxyPatches(b: *std.Build) std.Build.LazyPath {
    const folder = "../vm/gvproxy/patches";
    b.dependOnDirectoryContents(b.path(folder));
    const io = b.graph.io;
    var dir = b.root.openDir(io, folder, .{ .iterate = true }) catch |err| std.process.fatal("{s}: {t}", .{ folder, err });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| std.process.fatal("{s}: {t}", .{ folder, err })) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".patch")) names.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn before(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.before);
    const files = b.addWriteFiles();
    var text: std.ArrayList(u8) = .empty;
    text.appendSlice(b.allocator, "pub const all = [_][]const u8{\n") catch @panic("OOM");
    for (names.items) |name| {
        _ = files.addCopyFile(b.path(b.fmt("{s}/{s}", .{ folder, name })), name);
        text.appendSlice(b.allocator, b.fmt("    @embedFile(\"{s}\"),\n", .{name})) catch @panic("OOM");
    }
    text.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    return files.add("gvproxy_patches.zig", text.items);
}

const SharedInputs = struct {
    paths: *std.Build.Step.Options,
    build_info: *std.Build.Module,
    relay_text: std.Build.LazyPath,
    service_text: std.Build.LazyPath,
};

/// The module of every row of `modules`, in its order.
fn makeModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    profile: LimitsProfile,
    strip: bool,
    header: *std.Build.Module,
    native: Native,
    shared: SharedInputs,
) [modules.len]*std.Build.Module {
    var made: [modules.len]*std.Build.Module = undefined;
    for (modules, 0..) |m, i| {
        if (std.mem.eql(u8, m.name, "engine")) {
            made[i] = engineModule(b, target, optimize, profile, strip);
            continue;
        }
        const mod = b.createModule(.{
            .root_source_file = b.path(m.root),
            .target = target,
            .optimize = optimize,
            .link_libc = m.libc,
            .strip = strip,
        });
        for (m.imports) |name| {
            // A module imports only modules listed before it.
            const index = for (modules[0..i], 0..) |earlier, j| {
                if (std.mem.eql(u8, earlier.name, name)) break j;
            } else std.process.fatal("module {s} imports {s}, which the table does not list before it", .{ m.name, name });
            mod.addImport(name, made[index]);
        }
        if (m.header) mod.addImport("ravine_client_h", header);
        if (m.native) linkBoundary(b, mod, target, native, false);
        if (std.mem.eql(u8, m.name, "source_check")) mod.addOptions("paths", shared.paths);
        // The acceptance runner reads the guest's forwarder of the Mac's services and installs the
        // guest's port agent from the same script, to put them on a computer whose base disk was
        // prepared before them.
        if (std.mem.eql(u8, m.name, "drivers") or std.mem.eql(u8, m.name, "acceptance")) {
            mod.addAnonymousImport("guest_setup_sh", .{ .root_source_file = b.path("../vm/image/guest-setup.sh") });
        }
        if (std.mem.eql(u8, m.name, "test_known_red")) {
            mod.addAnonymousImport("known_red_list", .{ .root_source_file = b.path("../tools/ci/known-red.json") });
        }
        if (std.mem.eql(u8, m.name, "recorder") or std.mem.eql(u8, m.name, "fast_unit_records_tests")) {
            mod.addAnonymousImport("boundary_relay_text", .{ .root_source_file = shared.relay_text });
            mod.addAnonymousImport("boundary_service_text", .{ .root_source_file = shared.service_text });
        }
        if (std.mem.eql(u8, m.name, "extensions") or std.mem.eql(u8, m.name, "fast_unit_records_tests")) {
            for (shipped_extensions) |id| {
                mod.addAnonymousImport(b.fmt("shipped_{s}", .{std.mem.replaceOwned(u8, b.allocator, id, "-", "_") catch @panic("OOM")}), .{ .root_source_file = b.path(b.fmt("../extensions/{s}/manifest.json", .{id})) });
            }
        }
        if (std.mem.eql(u8, m.name, "extensions") or std.mem.eql(u8, m.name, "decoders") or std.mem.eql(u8, m.name, "fast_unit_base_tests") or std.mem.eql(u8, m.name, "fast_unit_records_tests")) {
            const maps_only = std.mem.eql(u8, m.name, "decoders") or std.mem.eql(u8, m.name, "fast_unit_base_tests");
            for (shipped_files) |f| {
                // The decoders take only the reading maps.
                if (maps_only and !std.mem.endsWith(u8, f.file, ".rvn")) continue;
                mod.addAnonymousImport(f.embed, .{ .root_source_file = b.path(b.fmt("../extensions/{s}/{s}", .{ f.ext, f.file })) });
            }
        }
        if (std.mem.eql(u8, m.name, "command") or std.mem.eql(u8, m.name, "ravine_client") or std.mem.eql(u8, m.name, "fast_tiny_cli_tests")) {
            mod.addImport("build_info", shared.build_info);
        }
        made[i] = mod;
    }
    return made;
}

/// Where the boundary's C libraries are found.
const Native = struct {
    homebrew: []const u8,
    /// OpenSSL's prefix; null for Homebrew's `openssl@3.6`.
    tls: ?[]const u8,
    /// Optional prefix holding static `include/` and `lib/` archives (OpenSSL, zstd, brotli, zlib)
    /// for non-macOS builds, so Linux server binaries cross-compile from macOS and carry no
    /// runtime dependency on host TLS or compression shared libraries.
    boundary_prefix: ?[]const u8,
};

/// Links the boundary's C into `mod`: its TLS glue over OpenSSL 3 and its decoders' glue over
/// zlib, zstd and brotli; with `tests`, also the compressors its tests make replies with, and
/// brotli's encoder they use. On macOS, OpenSSL, zstd and brotli are Homebrew's static archives
/// (`brew install openssl@3.6 zstd brotli`) and zlib the system's; elsewhere, `-Dboundary_prefix`
/// links static archives from that prefix when set, or otherwise every one is the system's
/// (`libssl-dev libzstd-dev libbrotli-dev zlib1g-dev` on Debian and Ubuntu, which CI installs).
fn linkBoundary(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, native: Native, tests: bool) void {
    const flags: []const []const u8 = &.{ "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror" };
    const shipped = [_][]const u8{ "src/helper/boundary/c/tlsglue.c", "src/helper/boundary/c/codec.c" };
    const glue: []const []const u8 = if (tests) &(shipped ++ [_][]const u8{"src/helper/boundary/c/test_codec.c"}) else &shipped;
    const brotli: []const []const u8 = if (tests) &.{ "brotlidec", "brotlienc", "brotlicommon" } else &.{ "brotlidec", "brotlicommon" };
    if (target.result.os.tag == .macos) {
        const tls = native.tls orelse b.pathJoin(&.{ native.homebrew, "opt", "openssl@3.6" });
        // Read before every system folder: Zig puts Homebrew's own among those of a build for this
        // Mac, ahead of the ones named here, and the headers there are of whichever OpenSSL is
        // linked, not of the archives below.
        mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ tls, "include" }) });
        mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ native.homebrew, "include" }) });
        for (glue) |file| mod.addCSourceFile(.{ .file = b.path(file), .flags = flags });
        for ([_][]const u8{ "libssl.a", "libcrypto.a" }) |lib| mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ tls, "lib", lib }) });
        mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ native.homebrew, "lib", "libzstd.a" }) });
        for (brotli) |lib| {
            mod.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/lib{s}.a", .{ native.homebrew, lib }) });
        }
        // zlib is the SDK's. Zig searches the SDK on its own only for this Mac's own version: a
        // build for another, as the app's for its oldest macOS, is pointed at it here.
        if (!target.query.isNativeOs() and b.graph.host.result.os.tag == .macos) {
            if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
                mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "lib" }) });
            }
        }
        mod.linkSystemLibrary("z", .{});
    } else if (native.boundary_prefix) |prefix| {
        mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
        for (glue) |file| mod.addCSourceFile(.{ .file = b.path(file), .flags = flags });
        for ([_][]const u8{ "libssl.a", "libcrypto.a", "libzstd.a" }) |lib| {
            mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib", lib }) });
        }
        for (brotli) |lib| {
            mod.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/lib{s}.a", .{ prefix, lib }) });
        }
        mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib", "libz.a" }) });
    } else {
        for (glue) |file| mod.addCSourceFile(.{ .file = b.path(file), .flags = flags });
        for ([_][]const u8{ "ssl", "crypto", "zstd", "z" }) |lib| mod.linkSystemLibrary(lib, .{});
        for (brotli) |lib| mod.linkSystemLibrary(lib, .{});
    }
}

/// The engine's module, built with the limits of `profile`.
fn engineModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, profile: LimitsProfile, strip: bool) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(LimitsProfile, "limits_profile", profile);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/engine.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    mod.addOptions("build_options", options);
    return mod;
}

/// Runs a simulator with the values of its options, then `--` and what `zig build` was given after
/// its own `--`, which this script cannot read: `sim/args.zig` lays the second over the first.
fn passSimArgs(run: *std.Build.Step.Run, options: []const []const u8) void {
    run.addArgs(options);
    run.addArg("--");
    run.addPassthruArgs();
}

fn moduleOf(made: [modules.len]*std.Build.Module, name: []const u8) *std.Build.Module {
    for (modules, made) |m, mod| {
        if (std.mem.eql(u8, m.name, name)) return mod;
    }
    std.process.fatal("no module {s} in the table", .{name});
}
