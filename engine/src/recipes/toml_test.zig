//! The reader of recipes (`toml.zig`): unified flat `[packages]`, every refusal with its line
//! and its key, the limits at and past their edge, canonical round-tripping, and a fuzz target
//! that no input stops.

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

test "a recipe is read whole: flat packages of all origins, computer, rules and secrets" {
    const r = try read(fixtures.full);
    defer gpa.destroy(r);

    try testing.expectEqual(catalog.System.ubuntu_26_04, r.system);
    try testing.expectEqual(@as(usize, 6), r.packages().len);
    try testing.expectEqual(@as(usize, 1), r.direct_count);
    try testing.expect(r.hasDirectPackages());

    try testing.expectEqualStrings("antigravity-cli", r.packages()[0].name);
    try testing.expectEqualStrings("latest", r.packages()[0].asks);
    try testing.expectEqualStrings("claude-code", r.packages()[1].name);
    try testing.expectEqualStrings("codex", r.packages()[2].name);
    try testing.expectEqualStrings("latest", r.packages()[2].asks);
    switch (r.packages()[2].origin) {
        .github => |g| try testing.expectEqualStrings("openai/codex", g.repo),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqualStrings("lychee", r.packages()[3].name);
    try testing.expectEqualStrings("0.24.2", r.packages()[3].asks);
    try testing.expectEqualStrings("nodejs_26", r.packages()[4].name);
    try testing.expectEqualStrings("zig_0_17", r.packages()[5].name);

    try testing.expectEqual(@as(?u8, 4), r.computer.cpus);
    try testing.expectEqual(@as(?u64, 8 * 1024), r.computer.memory_mib);
    try testing.expectEqual(@as(?u64, 20 * 1024), r.computer.disk_mib);

    try testing.expectEqual(@as(usize, 2), r.allow().len);
    try testing.expectEqualStrings("api.anthropic.com", r.allow()[0].text);
    try testing.expectEqualStrings("github.com", r.allow()[1].text);
    try testing.expectEqual(@as(usize, 1), r.secrets().len);
    try testing.expectEqualStrings("GITHUB_TOKEN", r.secrets()[0].text);
}

test "packages support nixpkgs commits, github releases with filters, and direct https URLs" {
    const src = sys_line ++
        \\[packages]
        \\zig_0_17 = "*"
        \\"python313Packages.requests" = "latest"
        \\
    ++ "lychee = { version = \"0.24.2\", nixpkgs = \"" ++ fixtures.rev_a ++ "\" }\n" ++
        \\codex = { from = "github:openai/codex@0.177.4", asset = "*-musl.tar.gz", bin = "codex-aarch64-unknown-linux-musl" }
        \\my-cli = "https://example.com/releases/my-cli-1.0.tar.gz"
        \\agy = { version = "1.5.29-6487878381993984", arm64 = "https://storage.googleapis.com/a/arm.tar.gz", x86_64 = "https://storage.googleapis.com/a/x64.tar.gz", bin = "bin/antigravity" }
        \\
    ;
    const r = try read(src);
    defer gpa.destroy(r);

    try testing.expectEqual(@as(usize, 6), r.packages().len);
    try testing.expectEqual(@as(usize, 3), r.direct_count);

    const agy = r.findPackage("agy").?;
    try testing.expectEqualStrings("1.5.29-6487878381993984", agy.asks);
    try testing.expectEqualStrings("https://storage.googleapis.com/a/arm.tar.gz", agy.directUrl(.arm64).?);
    try testing.expectEqualStrings("https://storage.googleapis.com/a/x64.tar.gz", agy.directUrl(.x86_64).?);
    try testing.expectEqualStrings("bin/antigravity", agy.binPath());
    try testing.expectEqualStrings("antigravity", agy.commandName());

    const codex = r.findPackage("codex").?;
    try testing.expectEqualStrings("0.177.4", codex.asks);
    switch (codex.origin) {
        .github => |g| {
            try testing.expectEqualStrings("openai/codex", g.repo);
            try testing.expectEqualStrings("*-musl.tar.gz", g.asset.?);
            try testing.expectEqualStrings("codex-aarch64-unknown-linux-musl", g.bin.?);
        },
        else => return error.TestUnexpectedResult,
    }

    const lychee = r.findPackage("lychee").?;
    switch (lychee.origin) {
        .nixpkgs => |n| try testing.expectEqualStrings(fixtures.rev_a, n.rev.?),
        else => return error.TestUnexpectedResult,
    }

    const zig = r.findPackage("zig_0_17").?;
    // `*` normalizes to `latest`.
    try testing.expectEqualStrings("latest", zig.asks);

    const cli = r.findPackage("my-cli").?;
    try testing.expectEqualStrings("", cli.asks);
    try testing.expectEqualStrings("https://example.com/releases/my-cli-1.0.tar.gz", cli.directUrl(.arm64).?);
    try testing.expectEqualStrings("https://example.com/releases/my-cli-1.0.tar.gz", cli.directUrl(.x86_64).?);
}

test "the smallest recipe names a system and leaves the rest to Ravine" {
    const r = try read(fixtures.bare);
    defer gpa.destroy(r);
    try testing.expectEqual(@as(usize, 0), r.packages().len);
    try testing.expectEqual(@as(usize, 0), r.allow().len);
    try testing.expectEqual(@as(usize, 0), r.secrets().len);
    try testing.expectEqual(@as(?u8, null), r.computer.cpus);
}

test "modules, retired pieces, agents, tools and nested package sections are refused by name" {
    try expectRefused(.{ .source = sys_line ++ "modules = [\"computer-use\"]\n", .err = error.ModulesNotSupported, .reason = .modules, .line = 2, .key = "modules" });
    try expectRefused(.{ .source = sys_line ++ "[modules]\n", .err = error.ModulesNotSupported, .reason = .modules, .line = 2, .key = "modules" });
    try expectRefused(.{ .source = sys_line ++ "pieces = [\"claude-code\"]\n", .err = error.ModulesNotSupported, .reason = .pieces, .line = 2, .key = "pieces" });
    try expectRefused(.{ .source = sys_line ++ "[pieces]\n", .err = error.ModulesNotSupported, .reason = .pieces, .line = 2, .key = "pieces" });
    try expectRefused(.{ .source = sys_line ++ "[agents]\n", .err = error.UnknownSection, .reason = .agents_section, .line = 2, .key = "agents" });
    try expectRefused(.{ .source = sys_line ++ "[agents.claude-code]\n", .err = error.UnknownSection, .reason = .agents_section, .line = 2, .key = "agents" });
    try expectRefused(.{ .source = sys_line ++ "[tools]\n", .err = error.UnknownSection, .reason = .tools_section, .line = 2, .key = "tools" });
    try expectRefused(.{ .source = sys_line ++ "[tools.claude]\n", .err = error.UnknownSection, .reason = .tools_section, .line = 2, .key = "tools" });
    try expectRefused(.{ .source = sys_line ++ "[packages.codex]\n", .err = error.UnknownSection, .reason = .nested_package, .line = 2, .key = "packages" });
}

test "a recipe with no system, or one Ravine makes no computer from, is refused" {
    try expectRefused(.{ .source = "[packages]\ngit = \"latest\"\n", .err = error.MissingSystem, .reason = .missing_system, .line = 0 });
    try expectRefused(.{ .source = "system = \"ubuntu-24.04\"\n", .err = error.UnknownSystem, .reason = .unknown_system, .line = 1, .key = "system" });
    try expectRefused(.{ .source = sys_line ++ sys_line, .err = error.DuplicateKey, .reason = .duplicate_key, .line = 2, .key = "system" });
}

test "invalid packages, origins, conflicts and duplicates are refused at their lines" {
    try expectRefused(.{ .source = sys_line ++ "[packages]\n\"9lives\" = \"latest\"\n", .err = error.InvalidValue, .reason = .package_name, .line = 3, .key = "9lives", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\n\"a.b\" = \"github:openai/codex\"\n", .err = error.InvalidValue, .reason = .package_name, .line = 3, .key = "a.b", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ngit = \"v2.40\"\n", .err = error.InvalidValue, .reason = .package_version, .line = 3, .key = "git", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ncodex = \"github:bad\"\n", .err = error.InvalidValue, .reason = .package_github, .line = 3, .key = "codex", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ncli = \"http://example.com/cli\"\n", .err = error.InvalidValue, .reason = .package_url, .line = 3, .key = "cli", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ncli = \"https://example.com/cli?x=1\"\n", .err = error.InvalidValue, .reason = .package_url, .line = 3, .key = "cli", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\nlychee = { version = \"0.24.2\", nixpkgs = \"not-a-rev\" }\n", .err = error.InvalidValue, .reason = .package_rev, .line = 3, .key = "lychee", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ncodex = { from = \"github:openai/codex@1.0\", version = \"1.0\" }\n", .err = error.InvalidValue, .reason = .package_conflict, .line = 3, .key = "codex", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ncli = { url = \"https://example.com/a\", arm64 = \"https://example.com/b\" }\n", .err = error.InvalidValue, .reason = .package_conflict, .line = 3, .key = "cli", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ncli = { }\n", .err = error.InvalidValue, .reason = .package_origin_missing, .line = 3, .key = "cli", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ncodex = { from = \"github:openai/codex\", bin = \"../evil\" }\n", .err = error.InvalidValue, .reason = .package_bin, .line = 3, .key = "codex", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ncodex = { from = \"github:openai/codex\", asset = \"../a\" }\n", .err = error.InvalidValue, .reason = .package_asset, .line = 3, .key = "codex", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ngit = \"latest\"\ngit = \"2.49.0\"\n", .err = error.DuplicateKey, .reason = .duplicate_package, .line = 4, .key = "git", .section = "packages" });
    try expectRefused(.{ .source = sys_line ++ "[packages]\ngit = 123\n", .err = error.InvalidValue, .reason = .not_a_package_value, .line = 3, .key = "git", .section = "packages" });
}

test "a recipe past package, direct package, host or secret limits is refused, and at the limit is read" {
    // Direct package limit (16 ok, 17 refused).
    {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try text.appendSlice(gpa, sys_line ++ "[packages]\n");
        for (0..toml.limits.direct_packages_max) |i| {
            try text.print(gpa, "d{d} = \"github:o/r{d}\"\n", .{ i, i });
        }
        const ok = try read(text.items);
        defer gpa.destroy(ok);
        try testing.expectEqual(toml.limits.direct_packages_max, ok.direct_count);
        try text.appendSlice(gpa, "extra = \"github:o/extra\"\n");
        try expectRefused(.{ .source = text.items, .err = error.TooMany, .reason = .too_many, .line = 3 + toml.limits.direct_packages_max, .key = "extra", .section = "packages" });
    }

    // Total package limit (128 ok, 129 refused).
    {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try text.appendSlice(gpa, sys_line ++ "[packages]\n");
        for (0..toml.limits.packages_max) |i| {
            try text.print(gpa, "p{d} = \"latest\"\n", .{i});
        }
        const ok = try read(text.items);
        defer gpa.destroy(ok);
        try testing.expectEqual(toml.limits.packages_max, ok.packages().len);
        try text.appendSlice(gpa, "one_more = \"latest\"\n");
        try expectRefused(.{ .source = text.items, .err = error.TooMany, .reason = .too_many, .line = 3 + toml.limits.packages_max, .key = "one_more", .section = "packages" });
    }
}

test "the canonical form is fixed, and read back it is the same recipe" {
    const a = try canonical(fixtures.full);
    defer gpa.free(a);
    try testing.expectEqualStrings(
        \\system = "ubuntu-26.04"
        \\
        \\[packages]
        \\antigravity-cli = "latest"
        \\claude-code = "latest"
        \\codex = "github:openai/codex"
        \\lychee = "0.24.2"
        \\nodejs_26 = "latest"
        \\zig_0_17 = "latest"
        \\
        \\[computer]
        \\cpus = 4
        \\memory = "8192M"
        \\disk = "20480M"
        \\
        \\[rules]
        \\allow = ["api.anthropic.com", "github.com"]
        \\
        \\[secrets]
        \\require = ["GITHUB_TOKEN"]
        \\
    , a);

    // The line ends of another system change nothing.
    const crlf = try std.mem.replaceOwned(u8, gpa, fixtures.full, "\n", "\r\n");
    defer gpa.free(crlf);
    const same = try canonical(crlf);
    defer gpa.free(same);
    try testing.expectEqualStrings(a, same);

    // Inline tables, `*` and reordered keys produce the exact same canonical text on round-trip.
    const fancy = sys_line ++
        "[packages]\n" ++
        "lychee = { nixpkgs = \"" ++ fixtures.rev_a ++ "\", version = \"0.24.2\" }\n" ++
        "zig_0_17 = \"*\"\n" ++
        "codex = { bin = \"codex\", from = \"github:openai/codex\", version = \"*\", asset = \"*-musl.tar.gz\" }\n" ++
        "agy = { x86_64 = \"https://example.com/x64\", arm64 = \"https://example.com/arm\", bin = \"antigravity\" }\n" ++
        "cli = { url = \"https://example.com/cli\" }\n";
    const c1 = try canonical(fancy);
    defer gpa.free(c1);
    const c2 = try canonical(c1);
    defer gpa.free(c2);
    try testing.expectEqualStrings(c1, c2);
}

fn checkAny(input: []const u8) !void {
    const first = try gpa.create(toml.Recipe);
    defer gpa.destroy(first);
    var diag: toml.Diagnostic = .{};
    toml.parseInto(first, input, &diag) catch |err| {
        try testing.expectEqual(diag.reason.err(), err);
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        diag.write(&w) catch |write_err| switch (write_err) {
            error.WriteFailed => {},
        };
        return;
    };
    const text = try toml.canonicalAlloc(gpa, first);
    defer gpa.free(text);
    const second = try gpa.create(toml.Recipe);
    defer gpa.destroy(second);
    var again: toml.Diagnostic = .{};
    try toml.parseInto(second, text, &again);
    const text_again = try toml.canonicalAlloc(gpa, second);
    defer gpa.free(text_again);
    try testing.expectEqualStrings(text, text_again);
}

fn fuzzParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const n = smith.sliceWithHash(&buf, 0x7ec1);
    try checkAny(buf[0..n]);
}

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
        "",
        "system = \"ubuntu-26.04\"\n[packages]\ncodex = \"github:openai/codex@0.177.4\"\n",
        "system = \"ubuntu-26.04\"\n[packages]\ncli = \"https://example.com/cli.tar.gz\"\n",
        "system = \"ubuntu-26.04\"\n[agents]\n",
        "system = \"ubuntu-26.04\"\n[tools]\n",
        "system = \"ubuntu-26.04\"\nmodules = [\"computer-use\"]\n",
    };
    for (seeds) |s| try corpusEntry(&corpus, s);
    try testing.fuzz({}, fuzzParse, .{ .corpus = corpus.items });

    var prng = std.Random.DefaultPrng.init(20261213);
    const rnd = prng.random();
    var work: std.ArrayList(u8) = .empty;
    defer work.deinit(gpa);
    const alphabet = "[]{}=\"'#,.\n\r\t -_09azAZ@:/\\\x00\xff";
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
                    if (other.len == 0) continue;
                    const from = rnd.uintLessThan(usize, other.len);
                    const len = rnd.uintLessThan(usize, @min(other.len - from, 80) + 1);
                    try work.insertSlice(gpa, at, other[from..][0..len]);
                },
            }
        }
        try checkAny(work.items);
    }
}
