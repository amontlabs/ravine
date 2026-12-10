//! The preflight plan (`preflight.zig`): a recipe resolved for each architecture, every line
//! that cannot be used told at once, where each host a recipe names is, and the plan and its
//! refusals as text and as JSON.

const std = @import("std");
const preflight = @import("preflight.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");
const catalog = @import("catalog.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;

const sys_line = "system = \"ubuntu-26.04\"\n";
/// A Mac that gives a computer up to 8 CPUs, 16 GiB of memory and 100 GiB of disk.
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

test "a plan resolves each package, each agent for the architecture, the hosts, the secrets and the computer" {
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);

    const arm = try preflight.check(report, fixtures.full, .arm64, mac);
    try testing.expectEqual(catalog.Arch.arm64, arm.arch);
    try testing.expectEqual(@as(usize, 6), arm.packages().len);
    try testing.expectEqualStrings("nodejs_22", arm.packages()[2].attr());
    try testing.expectEqual(@as(usize, 2), arm.agents().len);
    try testing.expectEqual(catalog.Agent.claude_code, arm.agents()[0].agent);
    try testing.expectEqualStrings("https://downloads.claude.ai/claude-code-releases/2.1.345/linux-arm64/claude", arm.agents()[0].url());
    try testing.expectEqualStrings(fixtures.sha_b, arm.agents()[0].sha256);
    try testing.expectEqualStrings("https://github.com/openai/codex/releases/download/rust-v0.50.0/codex-aarch64-unknown-linux-musl.tar.gz", arm.agents()[1].url());
    try testing.expectEqualStrings(fixtures.sha_c, arm.agents()[1].sha256);
    try testing.expectEqual(@as(u8, 4), arm.cpus);
    try testing.expectEqual(@as(u64, 8192), arm.memory_mib);
    try testing.expectEqual(@as(u64, 20480), arm.disk_mib);
    try testing.expectEqual(@as(usize, 2), arm.allow().len);
    try testing.expectEqual(@as(usize, 1), arm.secrets().len);
    try testing.expectEqual(nix.build_hosts.len, arm.build_hosts.slice().len);

    // The same recipe on the other architecture: the other download, the other checksum.
    const x86 = try preflight.check(report, fixtures.full, .x86_64, mac);
    try testing.expectEqualStrings("https://downloads.claude.ai/claude-code-releases/2.1.345/linux-x64/claude", x86.agents()[0].url());
    try testing.expectEqualStrings(fixtures.sha_a, x86.agents()[0].sha256);
    try testing.expectEqualStrings("https://github.com/openai/codex/releases/download/rust-v0.50.0/codex-x86_64-unknown-linux-musl.tar.gz", x86.agents()[1].url());
    try testing.expectEqualStrings(fixtures.sha_c, x86.agents()[1].sha256);

    // A recipe that asks nothing of its computer gets Ravine's defaults.
    const bare = try preflight.check(report, fixtures.bare, .arm64, mac);
    try testing.expectEqual(preflight.default_cpus, bare.cpus);
    try testing.expectEqual(preflight.default_memory_mib, bare.memory_mib);
    try testing.expectEqual(preflight.default_disk_mib, bare.disk_mib);
    try testing.expectEqual(@as(usize, 0), bare.agents().len);
    try testing.expectEqual(@as(usize, 5), bare.build_hosts.slice().len);
}

test "an agent with no checksum for the computer's architecture gives no plan there, and one on the other" {
    const source = sys_line ++ "\n[agents]\nclaude-code = { version = \"2.1.345\", sha256_arm64 = \"" ++ fixtures.sha_b ++ "\" }\n";
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);

    try testing.expectError(error.Refused, preflight.check(report, source, .x86_64, mac));
    const problems = report.outcome.refused.slice();
    try testing.expectEqual(@as(usize, 1), problems.len);
    try testing.expectEqual(preflight.Reason.agent_checksum_missing, problems[0].reason);
    try testing.expectEqual(@as(u32, 4), problems[0].line);
    try testing.expectEqualStrings("claude-code", problems[0].subject);

    // The same recipe is used where it does give the checksum.
    const arm = try preflight.check(report, source, .arm64, mac);
    try testing.expectEqualStrings(fixtures.sha_b, arm.agents()[0].sha256);
}

test "where a host is, by its name as written" {
    const cases = [_]struct { []const u8, preflight.HostClass }{
        .{ "github.com", .public },
        .{ "api.anthropic.com", .public },
        .{ "registry.npmjs.org", .public },
        .{ "xn--bcher-kva.example", .public },
        .{ "local.example.com", .public },
        .{ "localhost.example.com", .public },
        .{ "internal.example.com", .public },
        .{ "1e100.net", .public },
        .{ "localhost", .loopback },
        .{ "db.localhost", .loopback },
        .{ "127.0.0.1", .loopback },
        .{ "127.255.255.254", .loopback },
        .{ "0.0.0.0", .private },
        .{ "10.0.0.5", .private },
        .{ "100.64.0.1", .private },
        .{ "100.127.255.255", .private },
        .{ "169.254.169.254", .private },
        .{ "172.16.0.1", .private },
        .{ "172.31.255.255", .private },
        .{ "192.168.1.1", .private },
        .{ "192.0.0.1", .private },
        .{ "198.18.0.1", .private },
        .{ "224.0.0.1", .private },
        .{ "255.255.255.255", .private },
        .{ "intranet", .private },
        .{ "printer.local", .private },
        .{ "db.internal", .private },
        .{ "nas.lan", .private },
        .{ "router.home", .private },
        .{ "wiki.corp", .private },
        .{ "host.localdomain", .private },
        .{ "printer.home.arpa", .private },
        // An address of the public internet is still no name.
        .{ "8.8.8.8", .address },
        .{ "100.63.255.255", .address },
        .{ "100.128.0.1", .address },
        .{ "172.15.0.1", .address },
        .{ "172.32.0.1", .address },
        .{ "192.169.1.1", .address },
        .{ "198.20.0.1", .address },
        // The forms a resolver reads as this machine's or another's address.
        .{ "2130706433", .address },
        .{ "127.1", .address },
        .{ "0x7f.1", .address },
        .{ "0x7f000001", .address },
        .{ "017700000001", .address },
        .{ "127.0.0.01", .address },
        .{ "1.2.3.4.5", .address },
        .{ "256.1.1.1", .address },
        .{ "example.123", .address },
    };
    for (cases) |case| {
        try testing.expect(toml.validHost(case[0]));
        const got = preflight.classifyHost(case[0]);
        if (got != case[1]) {
            std.debug.print("{s} is {t}, expected {t}\n", .{ case[0], got, case[1] });
            return error.TestUnexpectedResult;
        }
    }
}

test "every line that cannot be used is told at once, each with its line" {
    const source = sys_line ++
        "[agents]\n" ++
        "claude-code = { version = \"2.1.345\", sha256_x86_64 = \"" ++ fixtures.sha_a ++ "\" }\n" ++
        "[computer]\n" ++
        "cpus = 16\n" ++
        "memory = \"64G\"\n" ++
        "disk = \"500G\"\n" ++
        "[rules]\n" ++
        "allow = [\n" ++
        "  \"github.com\",\n" ++
        "  \"localhost\",\n" ++
        "  \"10.0.0.5\",\n" ++
        "  \"8.8.8.8\",\n" ++
        "  \"db.internal\",\n" ++
        "]\n";
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    try testing.expectError(error.Refused, preflight.check(report, source, .arm64, mac));

    const Want = struct { u32, preflight.Reason, []const u8 };
    // Hosts are told in the order the recipe keeps them, by name.
    const want = [_]Want{
        .{ 3, .agent_checksum_missing, "claude-code" },
        .{ 12, .host_private, "10.0.0.5" },
        .{ 13, .host_address, "8.8.8.8" },
        .{ 14, .host_private, "db.internal" },
        .{ 11, .host_loopback, "localhost" },
        .{ 5, .cpus_exceed_host, "cpus" },
        .{ 6, .memory_exceeds_host, "memory" },
        .{ 7, .disk_exceeds_host, "disk" },
    };
    const got = report.outcome.refused.slice();
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(w[0], g.line);
        try testing.expectEqual(w[1], g.reason);
        try testing.expectEqualStrings(w[2], g.subject);
    }

    const text = try textOf(report);
    defer gpa.free(text);
    try testing.expectEqualStrings(
        \\No computer is made from this recipe:
        \\  line 3, claude-code: the recipe gives no SHA-256 of this agent's download for the computer's architecture
        \\  line 12, 10.0.0.5: this is a name or an address of a private network, which a recipe cannot allow
        \\  line 13, 8.8.8.8: this is an address: a rule allows a host by its name
        \\  line 14, db.internal: this is a name or an address of a private network, which a recipe cannot allow
        \\  line 11, localhost: this host is the computer itself: a rule allows hosts outside it
        \\  line 5, cpus: this host does not have that many CPUs
        \\  line 6, memory: this host does not have that much memory
        \\  line 7, disk: this host does not have that much free disk
        \\
    , text);

    const json = try jsonOf(report);
    defer gpa.free(json);
    try testing.expect(std.mem.endsWith(u8, json, "\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, json, "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(false, parsed.value.object.get("ok").?.bool);
    const listed = parsed.value.object.get("problems").?.array.items;
    try testing.expectEqual(want.len, listed.len);
    try testing.expectEqual(@as(i64, 3), listed[0].object.get("line").?.integer);
    try testing.expectEqualStrings("agent_checksum_missing", listed[0].object.get("reason").?.string);
    try testing.expectEqualStrings("claude-code", listed[0].object.get("subject").?.string);
    try testing.expectEqualStrings(preflight.Reason.agent_checksum_missing.text(), listed[0].object.get("text").?.string);

    // Each of the same lines, made right, is used: nothing else in the recipe was in the way.
    const fixed = sys_line ++
        "[agents]\nclaude-code = { version = \"2.1.345\", sha256 = \"" ++ fixtures.sha_a ++ "\" }\n" ++
        "[computer]\ncpus = 8\nmemory = \"16G\"\ndisk = \"100G\"\n" ++
        "[rules]\nallow = [\"github.com\"]\n";
    const made = try preflight.check(report, fixed, .arm64, mac);
    try testing.expectEqual(@as(u8, 8), made.cpus);
    try testing.expectEqual(@as(u64, 16 * 1024), made.memory_mib);
    try testing.expectEqual(@as(u64, 100 * 1024), made.disk_mib);
}

test "a resource is refused one past what the host gives, and taken at it" {
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    const source = sys_line ++ "[computer]\ncpus = 8\nmemory = \"16G\"\ndisk = \"100G\"\n";
    _ = try preflight.check(report, source, .arm64, mac);
    for ([_]struct { preflight.HostBounds, preflight.Reason }{
        .{ .{ .cpus = 7, .memory_mib = mac.memory_mib, .disk_mib = mac.disk_mib }, .cpus_exceed_host },
        .{ .{ .cpus = mac.cpus, .memory_mib = mac.memory_mib - 1, .disk_mib = mac.disk_mib }, .memory_exceeds_host },
        .{ .{ .cpus = mac.cpus, .memory_mib = mac.memory_mib, .disk_mib = mac.disk_mib - 1 }, .disk_exceeds_host },
    }) |case| {
        try testing.expectError(error.Refused, preflight.check(report, source, .arm64, case[0]));
        try testing.expectEqual(@as(usize, 1), report.outcome.refused.slice().len);
        try testing.expectEqual(case[1], report.outcome.refused.slice()[0].reason);
    }

    // A default the host cannot give is refused too, with no line to name.
    const small: preflight.HostBounds = .{ .cpus = 2, .memory_mib = 2048, .disk_mib = 4096 };
    try testing.expectError(error.Refused, preflight.check(report, fixtures.bare, .arm64, small));
    try testing.expectEqual(@as(usize, 3), report.outcome.refused.slice().len);
    const text = try textOf(report);
    defer gpa.free(text);
    try testing.expectEqualStrings(
        \\No computer is made from this recipe:
        \\  cpus: this host does not have that many CPUs
        \\  memory: this host does not have that much memory
        \\  disk: this host does not have that much free disk
        \\
    , text);

    // With no bound, whatever a recipe may write is planned.
    const largest = sys_line ++ "[computer]\ncpus = 64\nmemory = \"1024G\"\ndisk = \"4T\"\n";
    const made = try preflight.check(report, largest, .x86_64, preflight.HostBounds.none);
    try testing.expectEqual(@as(u8, 64), made.cpus);
}

test "a recipe with every host refused has room for every refusal" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, sys_line ++ "[agents]\n" ++
        "claude-code = { version = \"2.1.345\", sha256_x86_64 = \"" ++ fixtures.sha_a ++ "\" }\n" ++
        "codex = { version = \"0.50.0\", sha256_x86_64 = \"" ++ fixtures.sha_a ++ "\" }\n" ++
        "[computer]\ncpus = 64\nmemory = \"1024G\"\ndisk = \"4T\"\n[rules]\nallow = [\n");
    for (0..toml.limits.hosts_max) |i| try text.print(gpa, "  \"10.0.0.{d}\",\n", .{i});
    try text.appendSlice(gpa, "]\n");
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    try testing.expectError(error.Refused, preflight.check(report, text.items, .arm64, mac));
    try testing.expectEqual(preflight.Problems.max, report.outcome.refused.slice().len);
}

test "a plan is shown as text a person reads before saying yes" {
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    _ = try preflight.check(report, fixtures.full, .arm64, mac);
    const text = try textOf(report);
    defer gpa.free(text);
    try testing.expectEqualStrings("A computer of ubuntu-26.04 on arm64\n" ++
        "\n" ++
        "Packages, built by Nix: 6\n" ++
        "  git latest\n" ++
        "  jq latest\n" ++
        "  node 22 (nixpkgs nodejs_22)\n" ++
        "  postgres 17 (nixpkgs postgresql_17)\n" ++
        "  python 3.13 (nixpkgs python313)\n" ++
        "  ripgrep latest\n" ++
        "\n" ++
        "Coding agents, fetched from their vendor and held to a SHA-256: 2\n" ++
        "  claude-code 2.1.345\n" ++
        "    https://downloads.claude.ai/claude-code-releases/2.1.345/linux-arm64/claude\n" ++
        "    sha256 " ++ fixtures.sha_b ++ "\n" ++
        "  codex 0.50.0\n" ++
        "    https://github.com/openai/codex/releases/download/rust-v0.50.0/codex-aarch64-unknown-linux-musl.tar.gz\n" ++
        "    sha256 " ++ fixtures.sha_c ++ "\n" ++
        "\n" ++
        "Hosts the build reaches, in a computer with no secret: 7\n" ++
        "  releases.nixos.org\n" ++
        "  cache.nixos.org\n" ++
        "  github.com\n" ++
        "  codeload.github.com\n" ++
        "  api.github.com\n" ++
        "  downloads.claude.ai\n" ++
        "  objects.githubusercontent.com\n" ++
        "\n" ++
        "The computer\n" ++
        "  4 CPUs\n" ++
        "  8192 MiB of memory\n" ++
        "  20480 MiB of disk\n" ++
        "\n" ++
        "Hosts the computer may reach: 2\n" ++
        "  api.anthropic.com\n" ++
        "  github.com\n" ++
        "\n" ++
        "Secrets the computer needs: 1\n" ++
        "  GITHUB_TOKEN\n", text);

    // What the recipe leaves to Ravine is said to be Ravine's.
    _ = try preflight.check(report, fixtures.bare, .x86_64, mac);
    const bare = try textOf(report);
    defer gpa.free(bare);
    try testing.expectEqualStrings("A computer of ubuntu-26.04 on x86_64\n" ++
        "\n" ++
        "Packages, built by Nix: 0\n" ++
        "\n" ++
        "Coding agents, fetched from their vendor and held to a SHA-256: 0\n" ++
        "\n" ++
        "Hosts the build reaches, in a computer with no secret: 5\n" ++
        "  releases.nixos.org\n" ++
        "  cache.nixos.org\n" ++
        "  github.com\n" ++
        "  codeload.github.com\n" ++
        "  api.github.com\n" ++
        "\n" ++
        "The computer\n" ++
        "  4 CPUs (Ravine's default)\n" ++
        "  4096 MiB of memory (Ravine's default)\n" ++
        "  8192 MiB of disk (Ravine's default)\n" ++
        "\n" ++
        "Hosts the computer may reach: 0\n" ++
        "\n" ++
        "Secrets the computer needs: 0\n", bare);
}

test "a plan is written as one line of JSON that holds all of it" {
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    _ = try preflight.check(report, fixtures.full, .x86_64, mac);
    const json = try jsonOf(report);
    defer gpa.free(json);
    try testing.expect(std.mem.endsWith(u8, json, "}\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, json, "\n"));
    try testing.expect(std.mem.startsWith(u8, json, "{\"ok\":true,"));

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqual(true, root.get("ok").?.bool);
    try testing.expectEqualStrings("ubuntu-26.04", root.get("system").?.string);
    try testing.expectEqualStrings("x86_64", root.get("arch").?.string);
    const packages = root.get("packages").?.array.items;
    try testing.expectEqual(@as(usize, 6), packages.len);
    try testing.expectEqualStrings("postgres", packages[3].object.get("name").?.string);
    try testing.expectEqualStrings("17", packages[3].object.get("version").?.string);
    try testing.expectEqualStrings("postgresql_17", packages[3].object.get("attr").?.string);
    try testing.expectEqual(@as(i64, 7), packages[3].object.get("line").?.integer);
    const agents = root.get("agents").?.array.items;
    try testing.expectEqual(@as(usize, 2), agents.len);
    try testing.expectEqualStrings("claude-code", agents[0].object.get("name").?.string);
    try testing.expectEqualStrings("https://downloads.claude.ai/claude-code-releases/2.1.345/linux-x64/claude", agents[0].object.get("url").?.string);
    try testing.expectEqualStrings(fixtures.sha_a, agents[0].object.get("sha256").?.string);
    try testing.expectEqual(@as(usize, 7), root.get("build_hosts").?.array.items.len);
    const computer = root.get("computer").?.object;
    try testing.expectEqual(@as(i64, 4), computer.get("cpus").?.integer);
    try testing.expectEqual(@as(i64, 8192), computer.get("memory_mib").?.integer);
    try testing.expectEqual(@as(i64, 20480), computer.get("disk_mib").?.integer);
    try testing.expectEqualStrings("api.anthropic.com", root.get("allow_hosts").?.array.items[0].string);
    try testing.expectEqualStrings("github.com", root.get("allow_hosts").?.array.items[1].string);
    try testing.expectEqualStrings("GITHUB_TOKEN", root.get("secrets").?.array.items[0].string);
}

test "text that is no recipe is reported with its line, as text and as JSON" {
    const report = try gpa.create(preflight.Report);
    defer gpa.destroy(report);
    try testing.expectError(error.Unreadable, preflight.check(report, sys_line ++ "\n[agents]\nclaude-code = { version = \"2.1.345\", sha256 = \"abc\" }\n", .arm64, mac));
    try testing.expectEqual(toml.Reason.agent_sha256, report.outcome.unreadable.reason);

    const text = try textOf(report);
    defer gpa.free(text);
    try testing.expectEqualStrings(
        \\No computer is made from this recipe:
        \\  line 4, [agents.claude-code] sha256: a checksum is the SHA-256 of the download, in 64 lower-case hex digits
        \\
    , text);

    const json = try jsonOf(report);
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(false, parsed.value.object.get("ok").?.bool);
    const problem = parsed.value.object.get("problems").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 4), problem.get("line").?.integer);
    try testing.expectEqualStrings("agent_sha256", problem.get("reason").?.string);
    try testing.expectEqualStrings("agents.claude-code", problem.get("section").?.string);
    try testing.expectEqualStrings("sha256", problem.get("subject").?.string);

    // A report used again holds only its last check.
    _ = try preflight.check(report, fixtures.bare, .arm64, mac);
    try testing.expect(report.outcome == .plan);
}
