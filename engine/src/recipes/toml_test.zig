//! The reader of recipes (`toml.zig`): a recipe read whole, every refusal with its line and its
//! key, the limits at and past their edge, the forms of TOML it takes, the canonical form read
//! back, and a fuzz target that no input stops.

const std = @import("std");
const toml = @import("toml.zig");
const catalog = @import("catalog.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Smith = std.testing.Smith;

fn read(source: []const u8) !*toml.Recipe {
    const recipe = try gpa.create(toml.Recipe);
    errdefer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    toml.parseInto(recipe, source, &diag) catch |err| {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        diag.write(&w) catch |write_err| switch (write_err) {
            // A reason too long for the buffer is printed cut.
            error.WriteFailed => {},
        };
        std.debug.print("refused ({t}): {s}\n{s}\n", .{ err, w.buffered(), source });
        return err;
    };
    return recipe;
}

const Refusal = struct {
    source: []const u8,
    err: toml.Error,
    reason: toml.Reason,
    line: u32,
    key: []const u8 = "",
    section: []const u8 = "",
};

fn expectRefused(want: Refusal) !void {
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    if (toml.parseInto(recipe, want.source, &diag)) |_| {
        std.debug.print("read, and it should be refused ({t}):\n{s}\n", .{ want.reason, want.source });
        return error.TestUnexpectedResult;
    } else |err| {
        const same = err == want.err and diag.reason == want.reason and diag.line == want.line and
            std.mem.eql(u8, diag.key, want.key) and std.mem.eql(u8, diag.section, want.section);
        if (!same) {
            std.debug.print("refused as {t} ({t}) at line {d}, [{s}] {s}; expected {t} ({t}) at line {d}, [{s}] {s}:\n{s}\n", .{
                err,         diag.reason, diag.line, diag.section, diag.key,
                want.err,    want.reason, want.line, want.section, want.key,
                want.source,
            });
            return error.TestUnexpectedResult;
        }
        // The reason's failure is the one returned, and its text is told.
        try testing.expectEqual(diag.reason.err(), err);
        try testing.expect(diag.reason.text().len != 0);
    }
}

fn canonical(source: []const u8) ![]u8 {
    const recipe = try read(source);
    defer gpa.destroy(recipe);
    return toml.canonicalAlloc(gpa, recipe);
}

const sys_line = "system = \"ubuntu-26.04\"\n";

test "a recipe is read whole: its system, packages, agents, computer, rules and secrets" {
    const r = try read(fixtures.full);
    defer gpa.destroy(r);

    try testing.expectEqual(catalog.System.ubuntu_26_04, r.system);

    // Packages by name, each with the attribute nixpkgs gives it.
    const want = [_][3][]const u8{
        .{ "git", "latest", "git" },
        .{ "jq", "latest", "jq" },
        .{ "node", "22", "nodejs_22" },
        .{ "postgres", "17", "postgresql_17" },
        .{ "python", "3.13", "python313" },
        .{ "ripgrep", "latest", "ripgrep" },
    };
    try testing.expectEqual(want.len, r.packages().len);
    for (want, r.packages()) |w, *p| {
        try testing.expectEqualStrings(w[0], p.name);
        try testing.expectEqualStrings(w[1], p.version);
        try testing.expectEqualStrings(w[2], p.attr());
    }
    try testing.expectEqual(@as(u32, 9), r.packages()[0].line);

    try testing.expectEqual(@as(usize, 2), r.agents().len);
    const claude = r.agent(.claude_code).?;
    try testing.expectEqualStrings("2.1.345", claude.version);
    try testing.expectEqualStrings(fixtures.sha_a, claude.digest(.x86_64).?);
    try testing.expectEqualStrings(fixtures.sha_b, claude.digest(.arm64).?);
    try testing.expectEqual(@as(u32, 13), claude.line);
    const codex = r.agent(.codex).?;
    try testing.expectEqualStrings("0.50.0", codex.version);
    // One checksum holds for whichever architecture the recipe is built for.
    try testing.expectEqualStrings(fixtures.sha_c, codex.digest(.x86_64).?);
    try testing.expectEqualStrings(fixtures.sha_c, codex.digest(.arm64).?);

    try testing.expectEqual(@as(?u8, 4), r.computer.cpus);
    try testing.expectEqual(@as(?u64, 8 * 1024), r.computer.memory_mib);
    try testing.expectEqual(@as(?u64, 20 * 1024), r.computer.disk_mib);

    try testing.expectEqual(@as(usize, 2), r.allow().len);
    try testing.expectEqualStrings("api.anthropic.com", r.allow()[0].text);
    try testing.expectEqualStrings("github.com", r.allow()[1].text);
    try testing.expectEqual(@as(usize, 1), r.secrets().len);
    try testing.expectEqualStrings("GITHUB_TOKEN", r.secrets()[0].text);
}

test "the smallest recipe names a system and leaves the rest to Ravine" {
    const r = try read(fixtures.bare);
    defer gpa.destroy(r);
    try testing.expectEqual(@as(usize, 0), r.packages().len);
    try testing.expectEqual(@as(usize, 0), r.agents().len);
    try testing.expectEqual(@as(?u8, null), r.computer.cpus);
    try testing.expectEqual(@as(?u64, null), r.computer.memory_mib);
    try testing.expectEqual(@as(?u64, null), r.computer.disk_mib);
    try testing.expectEqual(@as(usize, 0), r.allow().len);
    try testing.expectEqual(@as(usize, 0), r.secrets().len);
}

test "pieces are refused by name, as a key, a section or a section of their own" {
    try expectRefused(.{ .source = sys_line ++ "pieces = [\"claude-code\"]\n", .err = error.PiecesNotSupported, .reason = .pieces, .line = 2, .key = "pieces" });
    try expectRefused(.{ .source = "pieces = \"x\"\n" ++ sys_line, .err = error.PiecesNotSupported, .reason = .pieces, .line = 1, .key = "pieces" });
    try expectRefused(.{ .source = sys_line ++ "\n[pieces]\nclaude-code = \"latest\"\n", .err = error.PiecesNotSupported, .reason = .pieces, .line = 3, .key = "pieces" });
    try expectRefused(.{ .source = sys_line ++ "[pieces.claude-code]\n", .err = error.PiecesNotSupported, .reason = .pieces, .line = 2, .key = "pieces" });
    // What it is told says where pieces come from.
    try testing.expect(std.mem.indexOf(u8, toml.Reason.pieces.text(), "recipes-of-pieces") != null);
}

test "a recipe with no system, or one Ravine makes no computer from, is refused" {
    try expectRefused(.{ .source = "", .err = error.MissingSystem, .reason = .missing_system, .line = 0 });
    try expectRefused(.{ .source = "# only a comment\n\n", .err = error.MissingSystem, .reason = .missing_system, .line = 0 });
    try expectRefused(.{ .source = "[packages]\ngit = \"latest\"\n", .err = error.MissingSystem, .reason = .missing_system, .line = 0 });
    try expectRefused(.{ .source = "system = \"macos-26\"\n", .err = error.UnknownSystem, .reason = .unknown_system, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = \"ubuntu-24.04\"\n", .err = error.UnknownSystem, .reason = .unknown_system, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = \"\"\n", .err = error.UnknownSystem, .reason = .unknown_system, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = 26\n", .err = error.InvalidValue, .reason = .not_a_string, .line = 1, .key = "system" });
    try expectRefused(.{ .source = sys_line ++ sys_line, .err = error.DuplicateKey, .reason = .duplicate_key, .line = 2, .key = "system" });
}

test "an unknown section or key is refused where it is written" {
    try expectRefused(.{ .source = sys_line ++ "colour = \"red\"\n", .err = error.UnknownKey, .reason = .unknown_key, .line = 2, .key = "colour" });
    try expectRefused(.{ .source = sys_line ++ "\n[network]\nopen = true\n", .err = error.UnknownSection, .reason = .unknown_section, .line = 3, .key = "network" });
    try expectRefused(.{ .source = sys_line ++ "[packages.extra]\n", .err = error.UnknownSection, .reason = .unknown_section, .line = 2, .key = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[agents.claude-code.env]\n", .err = error.UnknownSection, .reason = .unknown_section, .line = 2, .key = "agents" });
    try expectRefused(.{ .source = sys_line ++ "[computer]\ngpu = 1\n", .err = error.UnknownKey, .reason = .unknown_key, .line = 3, .key = "gpu", .section = "computer" });
    try expectRefused(.{ .source = sys_line ++ "[rules]\ndeny = [\"example.com\"]\n", .err = error.UnknownKey, .reason = .unknown_key, .line = 3, .key = "deny", .section = "rules" });
    try expectRefused(.{ .source = sys_line ++ "[secrets]\noptional = [\"A\"]\n", .err = error.UnknownKey, .reason = .unknown_key, .line = 3, .key = "optional", .section = "secrets" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\n[packages]\n", .err = error.DuplicateKey, .reason = .duplicate_section, .line = 3, .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[rules]\nallow = []\nallow = []\n", .err = error.DuplicateKey, .reason = .duplicate_key, .line = 4, .key = "allow", .section = "rules" });
    try expectRefused(.{ .source = sys_line ++ "[secrets]\nrequire = []\nrequire = []\n", .err = error.DuplicateKey, .reason = .duplicate_key, .line = 4, .key = "require", .section = "secrets" });
}

test "a package is refused for its name, its version, or being written twice" {
    const head = sys_line ++ "[packages]\n";
    try expectRefused(.{ .source = head ++ "node = 22\n", .err = error.InvalidValue, .reason = .not_a_string, .line = 3, .key = "node", .section = "packages" });
    try expectRefused(.{ .source = head ++ "node = true\n", .err = error.InvalidValue, .reason = .not_a_string, .line = 3, .key = "node", .section = "packages" });
    try expectRefused(.{ .source = head ++ "node = \"v22\"\n", .err = error.InvalidValue, .reason = .package_version, .line = 3, .key = "node", .section = "packages" });
    try expectRefused(.{ .source = head ++ "node = \"\"\n", .err = error.InvalidValue, .reason = .package_version, .line = 3, .key = "node", .section = "packages" });
    try expectRefused(.{ .source = head ++ "python = \"3\"\n", .err = error.InvalidValue, .reason = .package_version_shape, .line = 3, .key = "python", .section = "packages" });
    try expectRefused(.{ .source = head ++ "ripgrep = \"14\"\n", .err = error.InvalidValue, .reason = .package_version_needs_attr, .line = 3, .key = "ripgrep", .section = "packages" });
    try expectRefused(.{ .source = head ++ "\"bad name\" = \"latest\"\n", .err = error.InvalidValue, .reason = .package_name, .line = 3, .key = "bad name", .section = "packages" });
    try expectRefused(.{ .source = head ++ "\"${pkgs.git}\" = \"latest\"\n", .err = error.InvalidValue, .reason = .package_name, .line = 3, .key = "${pkgs.git}", .section = "packages" });
    try expectRefused(.{ .source = head ++ "9lives = \"latest\"\n", .err = error.InvalidValue, .reason = .package_name, .line = 3, .key = "9lives", .section = "packages" });
    try expectRefused(.{ .source = head ++ "python313Packages.requests = \"latest\"\n", .err = error.Syntax, .reason = .dotted_key, .line = 3, .key = "python313Packages", .section = "packages" });
    try expectRefused(.{ .source = head ++ "git = \"latest\"\njq = \"latest\"\ngit = \"latest\"\n", .err = error.DuplicateKey, .reason = .duplicate_package, .line = 5, .key = "git", .section = "packages" });
    // Two names of one package are the package twice.
    try expectRefused(.{ .source = head ++ "node = \"22\"\nnodejs = \"22\"\n", .err = error.DuplicateKey, .reason = .duplicate_package, .line = 4, .key = "nodejs", .section = "packages" });
    try expectRefused(.{ .source = head ++ "node = \"22\"\nnodejs_22 = \"latest\"\n", .err = error.DuplicateKey, .reason = .duplicate_package, .line = 4, .key = "nodejs_22", .section = "packages" });

    // Two versions of one package are two packages.
    const r = try read(head ++ "node = \"22\"\nnodejs_20 = \"latest\"\n\"python313Packages.requests\" = \"latest\"\n");
    defer gpa.destroy(r);
    try testing.expectEqual(@as(usize, 3), r.packages().len);
    try testing.expectEqualStrings("python313Packages.requests", r.packages()[2].attr());
}

test "an agent is refused without its version, without a checksum of 64 hex digits, or unknown" {
    const head = sys_line ++ "[agents]\n";
    const a = fixtures.sha_a;
    const claude = "agents.claude-code";
    try expectRefused(.{ .source = head ++ "cursor = { version = \"1.0\", sha256 = \"" ++ a ++ "\" }\n", .err = error.UnknownKey, .reason = .unknown_agent, .line = 3, .key = "cursor", .section = "agents" });
    try expectRefused(.{ .source = head ++ "claude-code = \"2.1.345\"\n", .err = error.InvalidValue, .reason = .not_a_table, .line = 3, .key = "claude-code", .section = "agents" });
    try expectRefused(.{ .source = head ++ "claude-code = {}\n", .err = error.InvalidValue, .reason = .agent_version_missing, .line = 3, .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { sha256 = \"" ++ a ++ "\" }\n", .err = error.InvalidValue, .reason = .agent_version_missing, .line = 3, .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\" }\n", .err = error.InvalidValue, .reason = .agent_sha256_missing, .line = 3, .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"latest\", sha256 = \"" ++ a ++ "\" }\n", .err = error.InvalidValue, .reason = .agent_version, .line = 3, .key = "version", .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1/../x\", sha256 = \"" ++ a ++ "\" }\n", .err = error.InvalidValue, .reason = .agent_version, .line = 3, .key = "version", .section = claude });
    // A checksum of 63 digits, of 65, in upper case, and one that is no hex.
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", sha256 = \"" ++ a[0..63] ++ "\" }\n", .err = error.InvalidValue, .reason = .agent_sha256, .line = 3, .key = "sha256", .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", sha256 = \"" ++ a ++ "0\" }\n", .err = error.InvalidValue, .reason = .agent_sha256, .line = 3, .key = "sha256", .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", sha256_arm64 = \"" ++ fixtures.repeat("A1", 32) ++ "\" }\n", .err = error.InvalidValue, .reason = .agent_sha256, .line = 3, .key = "sha256_arm64", .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", sha256_x86_64 = \"" ++ fixtures.repeat("zz", 32) ++ "\" }\n", .err = error.InvalidValue, .reason = .agent_sha256, .line = 3, .key = "sha256_x86_64", .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", sha256 = \"\" }\n", .err = error.InvalidValue, .reason = .agent_sha256, .line = 3, .key = "sha256", .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", sha256 = \"" ++ a ++ "\", sha256_arm64 = \"" ++ a ++ "\" }\n", .err = error.InvalidValue, .reason = .agent_sha256_conflict, .line = 3, .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", url = \"https://example.com/claude\", sha256 = \"" ++ a ++ "\" }\n", .err = error.UnknownKey, .reason = .unknown_key, .line = 3, .key = "url", .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", version = \"2.1.346\", sha256 = \"" ++ a ++ "\" }\n", .err = error.DuplicateKey, .reason = .duplicate_key, .line = 3, .key = "version", .section = claude });
    const one = "claude-code = { version = \"2.1.345\", sha256 = \"" ++ a ++ "\" }\n";
    try expectRefused(.{ .source = head ++ one ++ one, .err = error.DuplicateKey, .reason = .duplicate_key, .line = 4, .key = "claude-code", .section = "agents" });
    try expectRefused(.{ .source = head ++ one ++ "[agents.claude-code]\nversion = \"2.1.345\"\n", .err = error.DuplicateKey, .reason = .duplicate_section, .line = 4, .section = claude });
    // An inline table stays on one line and ends with no comma.
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\",\n  sha256 = \"" ++ a ++ "\" }\n", .err = error.Syntax, .reason = .syntax, .line = 3, .section = claude });
    try expectRefused(.{ .source = head ++ "claude-code = { version = \"2.1.345\", sha256 = \"" ++ a ++ "\", }\n", .err = error.Syntax, .reason = .syntax, .line = 3, .section = claude });
    // A table of its own, left without what an agent needs, is refused at its header.
    try expectRefused(.{ .source = sys_line ++ "[agents.codex]\nversion = \"0.50.0\"\n\n[rules]\nallow = []\n", .err = error.InvalidValue, .reason = .agent_sha256_missing, .line = 2, .section = "agents.codex" });
    try expectRefused(.{ .source = sys_line ++ "[agents.codex]\nsha256 = \"" ++ a ++ "\"\n", .err = error.InvalidValue, .reason = .agent_version_missing, .line = 2, .section = "agents.codex" });
    try expectRefused(.{ .source = sys_line ++ "[agents.cursor]\nversion = \"1\"\n", .err = error.UnknownKey, .reason = .unknown_agent, .line = 2, .key = "cursor", .section = "agents" });
}

test "what a recipe asks of its computer is held to its bounds" {
    const head = sys_line ++ "[computer]\n";
    for ([_][]const u8{ "0", "65", "\"4\"", "4.5", "-1", "+4", "04", "4_0", "0x4", "1000000", "four", "" }) |v| {
        var buf: [128]u8 = undefined;
        const source = try std.fmt.bufPrint(&buf, "{s}cpus = {s}\n", .{ head, v });
        try expectRefused(.{ .source = source, .err = error.InvalidValue, .reason = .cpus, .line = 3, .key = "cpus", .section = "computer" });
    }
    for ([_][]const u8{ "8", "8GB", "8g", "G", "08G", "0G", "8.5G", " 8G", "8 G", "99999999G", "" }) |v| {
        var buf: [128]u8 = undefined;
        const source = try std.fmt.bufPrint(&buf, "{s}memory = \"{s}\"\n", .{ head, v });
        try expectRefused(.{ .source = source, .err = error.InvalidValue, .reason = .size, .line = 3, .key = "memory", .section = "computer" });
    }
    try expectRefused(.{ .source = head ++ "memory = 8\n", .err = error.InvalidValue, .reason = .not_a_string, .line = 3, .key = "memory", .section = "computer" });
    try expectRefused(.{ .source = head ++ "memory = \"511M\"\n", .err = error.InvalidValue, .reason = .memory_range, .line = 3, .key = "memory", .section = "computer" });
    try expectRefused(.{ .source = head ++ "memory = \"1025G\"\n", .err = error.InvalidValue, .reason = .memory_range, .line = 3, .key = "memory", .section = "computer" });
    try expectRefused(.{ .source = head ++ "disk = \"7G\"\n", .err = error.InvalidValue, .reason = .disk_range, .line = 3, .key = "disk", .section = "computer" });
    try expectRefused(.{ .source = head ++ "disk = \"5T\"\n", .err = error.InvalidValue, .reason = .disk_range, .line = 3, .key = "disk", .section = "computer" });
    try expectRefused(.{ .source = head ++ "cpus = 2\ncpus = 4\n", .err = error.DuplicateKey, .reason = .duplicate_key, .line = 4, .key = "cpus", .section = "computer" });
    try expectRefused(.{ .source = head ++ "memory = \"1G\"\nmemory = \"2G\"\n", .err = error.DuplicateKey, .reason = .duplicate_key, .line = 4, .key = "memory", .section = "computer" });
    try expectRefused(.{ .source = head ++ "disk = \"8G\"\ndisk = \"9G\"\n", .err = error.DuplicateKey, .reason = .duplicate_key, .line = 4, .key = "disk", .section = "computer" });

    // Each bound itself is taken.
    const r = try read(head ++ "cpus = 64\nmemory = \"1024G\"\ndisk = \"4T\"\n");
    defer gpa.destroy(r);
    try testing.expectEqual(@as(?u8, 64), r.computer.cpus);
    try testing.expectEqual(@as(?u64, 1024 * 1024), r.computer.memory_mib);
    try testing.expectEqual(@as(?u64, 4 * 1024 * 1024), r.computer.disk_mib);
    const low = try read(head ++ "cpus = 1\nmemory = \"512M\"\ndisk = \"8G\"\n");
    defer gpa.destroy(low);
    try testing.expectEqual(@as(?u8, 1), low.computer.cpus);
    try testing.expectEqual(@as(?u64, 512), low.computer.memory_mib);
    try testing.expectEqual(@as(?u64, 8 * 1024), low.computer.disk_mib);
}

test "a host or a secret's name that is not one is refused at its own line" {
    const rules = sys_line ++ "[rules]\n";
    try expectRefused(.{ .source = rules ++ "allow = \"github.com\"\n", .err = error.InvalidValue, .reason = .not_a_list, .line = 3, .key = "allow", .section = "rules" });
    for ([_][]const u8{ "GitHub.com", "a..b", ".a.com", "a.com.", "-a.com", "a-.com", "a_b.com", "https://a.com", "a.com:443", "a.com/x", "*.a.com", "[::1]", "a b.com", "" }) |h| {
        var buf: [128]u8 = undefined;
        const source = try std.fmt.bufPrint(&buf, "{s}allow = [\"{s}\"]\n", .{ rules, h });
        try expectRefused(.{ .source = source, .err = error.InvalidValue, .reason = .host, .line = 3, .key = h, .section = "rules" });
    }
    // The entry's own line, in a list over several.
    try expectRefused(.{ .source = rules ++ "allow = [\n  \"github.com\", # the forge\n  \"Not.A.Host\",\n]\n", .err = error.InvalidValue, .reason = .host, .line = 5, .key = "Not.A.Host", .section = "rules" });
    try expectRefused(.{ .source = rules ++ "allow = [\"github.com\",\n \"github.com\"]\n", .err = error.DuplicateKey, .reason = .duplicate_host, .line = 4, .key = "github.com", .section = "rules" });
    try expectRefused(.{ .source = rules ++ "allow = [\"github.com\" \"gitlab.com\"]\n", .err = error.Syntax, .reason = .syntax, .line = 3, .key = "allow", .section = "rules" });
    try expectRefused(.{ .source = rules ++ "allow = [\"github.com\"\n", .err = error.Syntax, .reason = .syntax, .line = 4, .key = "allow", .section = "rules" });
    try expectRefused(.{ .source = rules ++ "allow = [github.com]\n", .err = error.InvalidValue, .reason = .not_a_string, .line = 3, .key = "allow", .section = "rules" });
    try expectRefused(.{ .source = rules ++ "allow = [[\"github.com\"]]\n", .err = error.InvalidValue, .reason = .not_a_string, .line = 3, .key = "allow", .section = "rules" });

    const secrets = sys_line ++ "[secrets]\n";
    for ([_][]const u8{ "BAD NAME", "A/B", "A=B", "$A", "", fixtures.repeat("A", 64) }) |s| {
        var buf: [160]u8 = undefined;
        const source = try std.fmt.bufPrint(&buf, "{s}require = [\"{s}\"]\n", .{ secrets, s });
        try expectRefused(.{ .source = source, .err = error.InvalidValue, .reason = .secret_name, .line = 3, .key = s, .section = "secrets" });
    }
    try expectRefused(.{ .source = secrets ++ "require = [\"A\", \"B\", \"A\"]\n", .err = error.DuplicateKey, .reason = .duplicate_secret, .line = 3, .key = "A", .section = "secrets" });

    // The longest host and the longest secret's name are taken.
    const label = fixtures.repeat("a", 63);
    const longest_host = label ++ "." ++ label ++ "." ++ label ++ "." ++ fixtures.repeat("b", 61);
    try testing.expectEqual(@as(usize, 253), longest_host.len);
    try testing.expect(toml.validHost(longest_host));
    try testing.expect(!toml.validHost(longest_host ++ "b"));
    try testing.expect(!toml.validHost(fixtures.repeat("a", 64) ++ ".com"));
    try testing.expect(toml.validSecretName(fixtures.repeat("A", 63)));
}

test "text that is not the TOML a recipe is written in is refused at its line" {
    try expectRefused(.{ .source = "system \"ubuntu-26.04\"\n", .err = error.Syntax, .reason = .syntax, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = \"ubuntu-26.04\" and more\n", .err = error.Syntax, .reason = .syntax, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = \"ubuntu-26.04\n", .err = error.Syntax, .reason = .syntax, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = \"ubuntu-26.04", .err = error.Syntax, .reason = .syntax, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system =\n", .err = error.InvalidValue, .reason = .not_a_string, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "= \"ubuntu-26.04\"\n", .err = error.Syntax, .reason = .syntax, .line = 1 });
    try expectRefused(.{ .source = "\"\" = \"ubuntu-26.04\"\n", .err = error.Syntax, .reason = .syntax, .line = 1 });
    try expectRefused(.{ .source = sys_line ++ "[packages\n", .err = error.Syntax, .reason = .syntax, .line = 2, .key = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages] git = \"latest\"\n", .err = error.Syntax, .reason = .syntax, .line = 2, .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[]\n", .err = error.Syntax, .reason = .syntax, .line = 2 });
    try expectRefused(.{ .source = sys_line ++ "[[packages]]\n", .err = error.Syntax, .reason = .array_of_tables, .line = 2 });
    try expectRefused(.{ .source = "system = \"\"\"ubuntu-26.04\"\"\"\n", .err = error.Syntax, .reason = .multiline_string, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = '''ubuntu-26.04'''\n", .err = error.Syntax, .reason = .multiline_string, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = \"ubuntu\\u002d26.04\"\n", .err = error.Syntax, .reason = .escape, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "system = \"ubuntu-26.04\"\n\x01\n", .err = error.Syntax, .reason = .bad_byte, .line = 2 });
    try expectRefused(.{ .source = "system = \"ubuntu-26.04\"\x00\n", .err = error.Syntax, .reason = .bad_byte, .line = 1 });
    try expectRefused(.{ .source = "system = \"ubuntu-26.04\"\r[packages]\n", .err = error.Syntax, .reason = .bad_byte, .line = 1 });
    try expectRefused(.{ .source = sys_line ++ "# \xff\xfe\n", .err = error.Syntax, .reason = .bad_byte, .line = 2 });
    try expectRefused(.{ .source = sys_line ++ "# cut short \xe2\x82", .err = error.Syntax, .reason = .bad_byte, .line = 2 });
    try expectRefused(.{ .source = "system = \"ubuntu\xe2\x80\x9126.04\"\n", .err = error.Syntax, .reason = .bad_byte, .line = 1, .key = "system" });
    try expectRefused(.{ .source = "syst\xc3\xa8me = \"ubuntu-26.04\"\n", .err = error.Syntax, .reason = .syntax, .line = 1, .key = "syst" });
    try expectRefused(.{ .source = "\xc3\xa9 = \"ubuntu-26.04\"\n", .err = error.Syntax, .reason = .bad_byte, .line = 1 });
    try expectRefused(.{ .source = "system = \"ubuntu\t26.04\"\n", .err = error.Syntax, .reason = .bad_byte, .line = 1, .key = "system" });
}

test "a recipe past a limit is refused, and one at the limit is read" {
    // The largest recipe: comments up to the last byte.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, sys_line);
    while (text.items.len + 64 <= toml.limits.source_max) try text.appendSlice(gpa, "# " ++ fixtures.repeat("-", 61) ++ "\n");
    while (text.items.len < toml.limits.source_max) try text.append(gpa, '\n');
    try testing.expectEqual(toml.limits.source_max, text.items.len);
    gpa.destroy(try read(text.items));
    try text.append(gpa, '\n');
    try expectRefused(.{ .source = text.items, .err = error.TooLarge, .reason = .too_large, .line = 0 });

    // The longest line.
    text.clearRetainingCapacity();
    try text.appendSlice(gpa, sys_line ++ "#");
    try text.appendNTimes(gpa, 'x', toml.limits.line_max - 1);
    gpa.destroy(try read(text.items));
    try text.append(gpa, 'x');
    try expectRefused(.{ .source = text.items, .err = error.TooLarge, .reason = .line_too_long, .line = 2 });

    // The longest string.
    text.clearRetainingCapacity();
    try text.appendSlice(gpa, "system = \"");
    try text.appendNTimes(gpa, 'u', toml.limits.string_max + 1);
    try text.appendSlice(gpa, "\"\n");
    try expectRefused(.{ .source = text.items, .err = error.TooLarge, .reason = .string_too_long, .line = 1, .key = "system" });

    // As many packages as a recipe holds, then one more.
    text.clearRetainingCapacity();
    try text.appendSlice(gpa, sys_line ++ "[packages]\n");
    for (0..toml.limits.packages_max) |i| try text.print(gpa, "pkg{d} = \"latest\"\n", .{i});
    {
        const r = try read(text.items);
        defer gpa.destroy(r);
        try testing.expectEqual(toml.limits.packages_max, r.packages().len);
    }
    try text.appendSlice(gpa, "one-more = \"latest\"\n");
    try expectRefused(.{ .source = text.items, .err = error.TooMany, .reason = .too_many, .line = 3 + toml.limits.packages_max, .key = "one-more", .section = "packages" });

    // As many hosts.
    text.clearRetainingCapacity();
    try text.appendSlice(gpa, sys_line ++ "[rules]\nallow = [\n");
    for (0..toml.limits.hosts_max) |i| try text.print(gpa, "  \"h{d}.example.com\",\n", .{i});
    const hosts_len = text.items.len;
    try text.appendSlice(gpa, "]\n");
    {
        const r = try read(text.items);
        defer gpa.destroy(r);
        try testing.expectEqual(toml.limits.hosts_max, r.allow().len);
    }
    text.shrinkRetainingCapacity(hosts_len);
    try text.appendSlice(gpa, "  \"one-more.example.com\",\n]\n");
    try expectRefused(.{ .source = text.items, .err = error.TooMany, .reason = .too_many, .line = 4 + toml.limits.hosts_max, .key = "one-more.example.com", .section = "rules" });

    // As many secrets.
    text.clearRetainingCapacity();
    try text.appendSlice(gpa, sys_line ++ "[secrets]\nrequire = [");
    for (0..toml.limits.secrets_max) |i| try text.print(gpa, "\"S{d}\", ", .{i});
    const secrets_len = text.items.len;
    try text.appendSlice(gpa, "]\n");
    {
        const r = try read(text.items);
        defer gpa.destroy(r);
        try testing.expectEqual(toml.limits.secrets_max, r.secrets().len);
    }
    text.shrinkRetainingCapacity(secrets_len);
    try text.appendSlice(gpa, "\"ONE_MORE\"]\n");
    try expectRefused(.{ .source = text.items, .err = error.TooMany, .reason = .too_many, .line = 3, .key = "ONE_MORE", .section = "secrets" });
}

test "the forms of TOML a recipe may be written in all read as the same recipe" {
    const tidy = try canonical(fixtures.full);
    defer gpa.free(tidy);

    // Windows line ends, single quotes, quoted keys, comments after values, a list over several
    // lines, sizes in other units, sections in another order, and each agent as its own table.
    const messy = "\t# A development computer.\r\n" ++
        "system = 'ubuntu-26.04' # the base\r\n" ++
        "\r\n" ++
        "[secrets]\r\n" ++
        "require = [ 'GITHUB_TOKEN' , ]\r\n" ++
        "[ rules ]\r\n" ++
        "allow = [\r\n" ++
        "  \"github.com\", # the forge\r\n" ++
        "\r\n" ++
        "  # the model\r\n" ++
        "  \"api.anthropic.com\"\r\n" ++
        "]\r\n" ++
        "[computer]\r\n" ++
        "disk=\"20480M\"\r\n" ++
        "memory   =   \"8192M\"\r\n" ++
        "cpus = 4#four\r\n" ++
        "[agents.codex]\r\n" ++
        "sha256 = \"" ++ fixtures.sha_c ++ "\"\r\n" ++
        "version = \"0.50.0\"\r\n" ++
        "[agents.claude-code]\r\n" ++
        "version = \"2.1.345\"\r\n" ++
        "sha256_arm64 = \"" ++ fixtures.sha_b ++ "\"\r\n" ++
        "sha256_x86_64 = \"" ++ fixtures.sha_a ++ "\"\r\n" ++
        "[packages]\r\n" ++
        "\"jq\" = \"latest\"\r\n" ++
        "'git' = \"latest\"\r\n" ++
        "ripgrep = \"latest\"\r\n" ++
        "postgres = \"17\"\r\n" ++
        "python = \"3.13\"\r\n" ++
        "node = \"22\"";
    const same = try canonical(messy);
    defer gpa.free(same);
    try testing.expectEqualStrings(tidy, same);

    // `[agents]` may stand before an agent's own table, and hold another agent inline.
    const mixed = try canonical(sys_line ++ "[agents]\ncodex = { version = \"0.50.0\", sha256 = \"" ++ fixtures.sha_c ++ "\" }\n[agents.claude-code]\nversion = \"2.1.345\"\nsha256 = \"" ++ fixtures.sha_a ++ "\"\n");
    defer gpa.free(mixed);
    const inline_both = try canonical(sys_line ++ "[agents]\nclaude-code = { version = \"2.1.345\", sha256 = \"" ++ fixtures.sha_a ++ "\" }\ncodex = { version = \"0.50.0\", sha256 = \"" ++ fixtures.sha_c ++ "\" }\n");
    defer gpa.free(inline_both);
    try testing.expectEqualStrings(inline_both, mixed);

    // Empty sections and empty lists say nothing.
    const empty = try canonical(sys_line ++ "[packages]\n[agents]\n[computer]\n[rules]\nallow = []\n[secrets]\nrequire = [\n]\n");
    defer gpa.free(empty);
    try testing.expectEqualStrings(fixtures.bare, empty);
}

test "the canonical form is fixed, and read back it is the same recipe" {
    const text = try canonical(fixtures.full);
    defer gpa.free(text);
    try testing.expectEqualStrings("system = \"ubuntu-26.04\"\n" ++
        "\n" ++
        "[packages]\n" ++
        "git = \"latest\"\n" ++
        "jq = \"latest\"\n" ++
        "node = \"22\"\n" ++
        "postgres = \"17\"\n" ++
        "python = \"3.13\"\n" ++
        "ripgrep = \"latest\"\n" ++
        "\n" ++
        "[agents]\n" ++
        "claude-code = { version = \"2.1.345\", sha256_arm64 = \"" ++ fixtures.sha_b ++ "\", sha256_x86_64 = \"" ++ fixtures.sha_a ++ "\" }\n" ++
        "codex = { version = \"0.50.0\", sha256 = \"" ++ fixtures.sha_c ++ "\" }\n" ++
        "\n" ++
        "[computer]\n" ++
        "cpus = 4\n" ++
        "memory = \"8192M\"\n" ++
        "disk = \"20480M\"\n" ++
        "\n" ++
        "[rules]\n" ++
        "allow = [\"api.anthropic.com\", \"github.com\"]\n" ++
        "\n" ++
        "[secrets]\n" ++
        "require = [\"GITHUB_TOKEN\"]\n", text);

    const again = try canonical(text);
    defer gpa.free(again);
    try testing.expectEqualStrings(text, again);

    // A nixpkgs attribute with a dot keeps its quotes.
    const dotted = try canonical(sys_line ++ "[packages]\n\"python313Packages.requests\" = \"latest\"\n");
    defer gpa.free(dotted);
    try testing.expectEqualStrings(sys_line ++ "\n[packages]\n\"python313Packages.requests\" = \"latest\"\n", dotted);
    const dotted_again = try canonical(dotted);
    defer gpa.free(dotted_again);
    try testing.expectEqualStrings(dotted, dotted_again);
}

test "a refusal is told with its line, its section and its key" {
    var diag: toml.Diagnostic = .{};
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var buf: [512]u8 = undefined;

    try testing.expectError(error.InvalidValue, toml.parseInto(recipe, sys_line ++ "\n[agents]\nclaude-code = { version = \"2.1.345\", sha256 = \"abc\" }\n", &diag));
    var w: std.Io.Writer = .fixed(&buf);
    try diag.write(&w);
    try testing.expectEqualStrings("line 4, [agents.claude-code] sha256: a checksum is the SHA-256 of the download, in 64 lower-case hex digits", w.buffered());

    try testing.expectError(error.UnknownKey, toml.parseInto(recipe, sys_line ++ "colour = \"red\"\n", &diag));
    w = .fixed(&buf);
    try diag.write(&w);
    try testing.expectEqualStrings("line 2, colour: this key is not one a recipe has here", w.buffered());

    try testing.expectError(error.MissingSystem, toml.parseInto(recipe, "", &diag));
    w = .fixed(&buf);
    try diag.write(&w);
    try testing.expectEqualStrings("the recipe: a recipe names its system first, as in system = \"ubuntu-26.04\"", w.buffered());

    // A key far longer than a line of a terminal is cut.
    const long_key = "\"" ++ fixtures.repeat("k", 200) ++ "\" = 1\n";
    try testing.expectError(error.UnknownKey, toml.parseInto(recipe, sys_line ++ long_key, &diag));
    try testing.expectEqual(@as(usize, 64), diag.key.len);

    // A recipe read after a refusal leaves no reason behind.
    try toml.parseInto(recipe, fixtures.bare, &diag);
    try testing.expectEqual(@as(u32, 0), diag.line);
}

// ---------------------------------------------------------------------------------------------
// Fuzzing
// ---------------------------------------------------------------------------------------------

/// What holds of any text: it is read or refused, never anything else; a refusal names a line
/// the text has; and a recipe that is read is written in a canonical form that reads back as
/// itself.
fn checkAny(source: []const u8) !void {
    const recipe = try gpa.create(toml.Recipe);
    defer gpa.destroy(recipe);
    var diag: toml.Diagnostic = .{};
    if (toml.parseInto(recipe, source, &diag)) |_| {
        const text = try toml.canonicalAlloc(gpa, recipe);
        defer gpa.free(text);
        const again = try gpa.create(toml.Recipe);
        defer gpa.destroy(again);
        var diag2: toml.Diagnostic = .{};
        toml.parseInto(again, text, &diag2) catch |err| {
            std.debug.print("the canonical form was refused ({t}, {t}, line {d}):\n{s}\n", .{ err, diag2.reason, diag2.line, text });
            return error.TestUnexpectedResult;
        };
        const text2 = try toml.canonicalAlloc(gpa, again);
        defer gpa.free(text2);
        try testing.expectEqualStrings(text, text2);
        // What was read is within every bound.
        try testing.expect(recipe.packages().len <= toml.limits.packages_max);
        for (recipe.packages()) |*p| try testing.expect(catalog.validAttr(p.attr()));
        for (recipe.allow()) |h| try testing.expect(toml.validHost(h.text));
        for (recipe.secrets()) |s| try testing.expect(toml.validSecretName(s.text));
        for (recipe.agents()) |*a| {
            try testing.expect(catalog.validAgentVersion(a.version));
            for ([_]?[]const u8{ a.sha256, a.sha256_arm64, a.sha256_x86_64 }) |h| {
                if (h) |hex| try testing.expect(catalog.validSha256(hex));
            }
        }
    } else |err| {
        try testing.expectEqual(diag.reason.err(), err);
        const lines = std.mem.count(u8, source, "\n") + 1;
        try testing.expect(diag.line <= lines);
        try testing.expect(diag.key.len <= 64);
        for (diag.key) |b| try testing.expect(b >= 0x20 and b <= 0x7e);
    }
}

fn fuzzRecipe(_: void, smith: *Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const n = smith.sliceWithHash(&buf, 0x7ec1);
    try checkAny(buf[0..n]);
}

/// A corpus entry as `Smith.sliceWithHash` reads it.
fn corpusEntry(list: *std.ArrayList([]const u8), data: []const u8) !void {
    const out = try gpa.alloc(u8, 4 + data.len);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..], data);
    try list.append(gpa, out);
}

test "fuzz: any text is read or refused, and what is read is written back the same" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer {
        for (corpus.items) |e| gpa.free(e);
        corpus.deinit(gpa);
    }
    const seeds = [_][]const u8{
        fixtures.full,
        fixtures.bare,
        fixtures.packages_only,
        sys_line ++ "[agents.codex]\nversion = \"0.50.0\"\nsha256 = \"" ++ fixtures.sha_c ++ "\"\n",
        sys_line ++ "[rules]\nallow = [\n  \"github.com\", # the forge\n]\n",
        sys_line ++ "[packages]\n\"python313Packages.requests\" = 'latest'\r\n",
    };
    for (seeds) |s| try corpusEntry(&corpus, s);
    try testing.fuzz({}, fuzzRecipe, .{ .corpus = corpus.items });

    // The same, on random edits of the seeds: a byte changed, removed, added, or a piece of
    // another seed put in.
    var prng = std.Random.DefaultPrng.init(20261210);
    const rnd = prng.random();
    var work: std.ArrayList(u8) = .empty;
    defer work.deinit(gpa);
    const alphabet = "[]{}=\"'#,.\n\r\t -_09azAZ\\\x00\xff";
    for (0..4000) |round| {
        work.clearRetainingCapacity();
        try work.appendSlice(gpa, seeds[round % seeds.len]);
        for (0..1 + rnd.uintLessThan(usize, 6)) |_| {
            if (work.items.len == 0) break;
            const at = rnd.uintLessThan(usize, work.items.len);
            switch (rnd.uintLessThan(u8, 5)) {
                0 => work.items[at] = alphabet[rnd.uintLessThan(usize, alphabet.len)],
                1 => _ = work.orderedRemove(at),
                2 => try work.insert(gpa, at, alphabet[rnd.uintLessThan(usize, alphabet.len)]),
                3 => work.shrinkRetainingCapacity(at),
                else => {
                    const other = seeds[rnd.uintLessThan(usize, seeds.len)];
                    const from = rnd.uintLessThan(usize, other.len);
                    const len = rnd.uintLessThan(usize, @min(other.len - from, 80) + 1);
                    try work.insertSlice(gpa, at, other[from..][0..len]);
                },
            }
        }
        try checkAny(work.items);
    }
}
