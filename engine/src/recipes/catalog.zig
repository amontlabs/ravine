//! What Ravine knows of the world a recipe names (`made-from-a-recipe`, `recipe-format`,
//! `claude-code-fetched-by-recipe`): the systems a recipe starts from, the architectures a
//! computer runs on, how nixpkgs names a package and a version of it, and where each vendor
//! publishes its coding agent. Nothing here reaches the system or allocates.

const std = @import("std");

/// A base system a Linux recipe starts from.
pub const System = enum {
    ubuntu_26_04,

    pub fn name(s: System) []const u8 {
        return switch (s) {
            .ubuntu_26_04 => "ubuntu-26.04",
        };
    }

    pub fn parse(text: []const u8) ?System {
        for (std.enums.values(System)) |s| {
            if (std.mem.eql(u8, s.name(), text)) return s;
        }
        return null;
    }
};

/// The architecture of the computer a recipe is built for.
pub const Arch = enum {
    arm64,
    x86_64,

    pub const native: Arch = switch (@import("builtin").cpu.arch) {
        .aarch64 => .arm64,
        .x86_64 => .x86_64,
        else => @compileError("recipes require an arm64 or x86_64 host"),
    };

    pub fn name(a: Arch) []const u8 {
        return switch (a) {
            .arm64 => "arm64",
            .x86_64 => "x86_64",
        };
    }

    /// The name Nix gives a Linux system of this architecture.
    pub fn nixSystem(a: Arch) []const u8 {
        return switch (a) {
            .arm64 => "aarch64-linux",
            .x86_64 => "x86_64-linux",
        };
    }

    pub fn parse(text: []const u8) ?Arch {
        for (std.enums.values(Arch)) |a| {
            if (std.mem.eql(u8, a.name(), text)) return a;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------------------------
// Packages
// ---------------------------------------------------------------------------------------------

/// The longest name a recipe gives a package, and the longest nixpkgs attribute it resolves to.
pub const package_name_max = 64;
pub const attr_max = 80;
/// The longest version a recipe asks of a package.
pub const version_max = 16;
/// The version that means whichever one the pinned nixpkgs holds.
pub const latest = "latest";

/// How nixpkgs writes a version into the attribute of a package it holds several versions of.
const Style = enum {
    /// The major version after the prefix: `nodejs_22`, `postgresql_17`, `jdk21`.
    major,
    /// The major and minor versions joined: Python 3.13 is `python313`.
    major_minor_joined,
    /// The major and minor versions with `_` between them: Go 1.24 is `go_1_24`.
    major_minor_underscored,
};

/// A package nixpkgs holds several versions of, by the names a recipe may give it.
const Family = struct {
    names: []const []const u8,
    /// The attribute of the version nixpkgs calls current.
    current: []const u8,
    /// What the version is written after.
    prefix: []const u8,
    style: Style,
};

const families = [_]Family{
    .{ .names = &.{ "node", "nodejs" }, .current = "nodejs", .prefix = "nodejs_", .style = .major },
    .{ .names = &.{ "python", "python3" }, .current = "python3", .prefix = "python", .style = .major_minor_joined },
    .{ .names = &.{ "postgres", "postgresql" }, .current = "postgresql", .prefix = "postgresql_", .style = .major },
    .{ .names = &.{"go"}, .current = "go", .prefix = "go_", .style = .major_minor_underscored },
    .{ .names = &.{"ruby"}, .current = "ruby", .prefix = "ruby_", .style = .major_minor_underscored },
    .{ .names = &.{ "java", "jdk" }, .current = "jdk", .prefix = "jdk", .style = .major },
};

/// Why a package of a recipe resolves to no nixpkgs attribute.
pub const PackageProblem = enum {
    /// The name is neither a package Ravine knows several versions of nor a nixpkgs attribute.
    bad_name,
    /// The version is neither `latest` nor digits separated by dots.
    bad_version,
    /// The version does not have the parts nixpkgs names this package by.
    version_shape,
    /// A version of a package whose versions Ravine does not know how nixpkgs names.
    version_needs_attr,
};

pub const Resolved = union(enum) {
    attr: []const u8,
    problem: PackageProblem,
};

/// Whether `text` is a nixpkgs attribute a recipe may name: segments of letters, digits, `_`
/// and `-` that start with a letter or `_`, separated by `.`. Nothing in it needs escaping in
/// a Nix string.
pub fn validAttr(text: []const u8) bool {
    if (text.len == 0 or text.len > package_name_max) return false;
    var segments = std.mem.splitScalar(u8, text, '.');
    while (segments.next()) |seg| {
        if (seg.len == 0) return false;
        if (!(std.ascii.isAlphabetic(seg[0]) or seg[0] == '_')) return false;
        for (seg) |b| {
            if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '-')) return false;
        }
    }
    return true;
}

/// The parts of a version written as digits separated by dots, at most three; null when it is
/// not written so.
fn versionParts(text: []const u8, out: *[3][]const u8) ?[]const []const u8 {
    if (text.len == 0 or text.len > version_max) return null;
    var n: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (n == out.len or part.len == 0) return null;
        for (part) |b| {
            if (!std.ascii.isDigit(b)) return null;
        }
        out[n] = part;
        n += 1;
    }
    return out[0..n];
}

/// Whether `text` is a version a recipe may ask of a package.
pub fn validVersion(text: []const u8) bool {
    if (std.mem.eql(u8, text, latest)) return true;
    var parts: [3][]const u8 = undefined;
    return versionParts(text, &parts) != null;
}

/// The nixpkgs attribute of package `name` at `version`, written into `buf`.
///
/// A package Ravine knows several versions of takes a version: `node = "22"` is `nodejs_22`.
/// Any other name is the nixpkgs attribute itself and takes only `latest`, since nothing says
/// how nixpkgs names its other versions: a recipe writes that attribute instead, as in
/// `go_1_24 = "latest"`.
pub fn resolvePackage(buf: *[attr_max]u8, name: []const u8, version: []const u8) Resolved {
    if (!validAttr(name)) return .{ .problem = .bad_name };
    if (!validVersion(version)) return .{ .problem = .bad_version };
    const is_latest = std.mem.eql(u8, version, latest);
    const family: ?Family = for (families) |f| {
        const named = for (f.names) |n| {
            if (std.mem.eql(u8, n, name)) break true;
        } else false;
        if (named) break f;
    } else null;
    const f = family orelse {
        if (!is_latest) return .{ .problem = .version_needs_attr };
        return .{ .attr = copyInto(buf, name) orelse return .{ .problem = .bad_name } };
    };
    if (is_latest) return .{ .attr = copyInto(buf, f.current) orelse return .{ .problem = .bad_name } };
    var parts_buf: [3][]const u8 = undefined;
    const parts = versionParts(version, &parts_buf) orelse return .{ .problem = .bad_version };
    const written = switch (f.style) {
        .major => if (parts.len != 1) return .{ .problem = .version_shape } else std.fmt.bufPrint(buf, "{s}{s}", .{ f.prefix, parts[0] }),
        .major_minor_joined => if (parts.len != 2) return .{ .problem = .version_shape } else std.fmt.bufPrint(buf, "{s}{s}{s}", .{ f.prefix, parts[0], parts[1] }),
        .major_minor_underscored => if (parts.len != 2) return .{ .problem = .version_shape } else std.fmt.bufPrint(buf, "{s}{s}_{s}", .{ f.prefix, parts[0], parts[1] }),
    };
    return .{ .attr = written catch |err| switch (err) {
        error.NoSpaceLeft => return .{ .problem = .bad_version },
    } };
}

fn copyInto(buf: *[attr_max]u8, text: []const u8) ?[]const u8 {
    if (text.len > buf.len) return null;
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

// ---------------------------------------------------------------------------------------------
// Coding agents
// ---------------------------------------------------------------------------------------------

/// A coding agent a recipe may include. Ravine ships no copy of one: the recipe's build fetches
/// it from its vendor and checks it against the recipe's checksum.
pub const Agent = enum {
    claude_code,
    codex,

    /// The name a recipe gives it.
    pub fn name(a: Agent) []const u8 {
        return switch (a) {
            .claude_code => "claude-code",
            .codex => "codex",
        };
    }

    /// The command it is run by, in the computer.
    pub fn command(a: Agent) []const u8 {
        return switch (a) {
            .claude_code => "claude",
            .codex => "codex",
        };
    }

    pub fn parse(text: []const u8) ?Agent {
        for (std.enums.values(Agent)) |a| {
            if (std.mem.eql(u8, a.name(), text)) return a;
        }
        return null;
    }
};

pub const agent_count = std.enums.values(Agent).len;
/// The longest version a recipe pins an agent to.
pub const agent_version_max = 32;
/// The longest URL an agent is fetched from.
pub const url_max = 160;
/// A SHA-256 as a recipe writes it: 64 lower-case hex digits.
pub const sha256_hex_len = 64;

/// Whether `text` is a version an agent may be pinned to: it starts with a digit and holds
/// letters, digits, `.` and `-`, with no two dots in a row. It is written into a URL as it is.
pub fn validAgentVersion(text: []const u8) bool {
    if (text.len == 0 or text.len > agent_version_max) return false;
    if (!std.ascii.isDigit(text[0])) return false;
    for (text, 0..) |b, i| {
        if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '-')) return false;
        if (b == '.' and i + 1 < text.len and text[i + 1] == '.') return false;
    }
    const last = text[text.len - 1];
    return last != '.' and last != '-';
}

/// Whether `text` is a SHA-256 written as 64 lower-case hex digits.
pub fn validSha256(text: []const u8) bool {
    if (text.len != sha256_hex_len) return false;
    for (text) |b| {
        switch (b) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        }
    }
    return true;
}

/// The URL `agent` at `version` is fetched from for `arch`, written into `buf`. The version is
/// one `validAgentVersion` takes.
pub fn agentUrl(buf: *[url_max]u8, agent: Agent, version: []const u8, arch: Arch) []const u8 {
    std.debug.assert(validAgentVersion(version));
    const parts: [5][]const u8 = switch (agent) {
        .claude_code => .{
            "https://downloads.claude.ai/claude-code-releases/", version, "/linux-",
            switch (arch) {
                .arm64 => "arm64",
                .x86_64 => "x64",
            },
            "/claude",
        },
        .codex => .{ "https://github.com/openai/codex/releases/download/rust-v", version, "/", codexMember(arch), ".tar.gz" },
    };
    var len: usize = 0;
    for (parts) |part| {
        // The longest URL holds a version of `agent_version_max` bytes, which `url_max` fits.
        std.debug.assert(len + part.len <= buf.len);
        @memcpy(buf[len..][0..part.len], part);
        len += part.len;
    }
    return buf[0..len];
}

/// The file Codex's archive holds for `arch`: the program itself, under this name.
pub fn codexMember(arch: Arch) []const u8 {
    return switch (arch) {
        .arm64 => "codex-aarch64-unknown-linux-musl",
        .x86_64 => "codex-x86_64-unknown-linux-musl",
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// `text` written `n` times.
fn repeat(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    const made = comptime blk: {
        var out: [text.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        break :blk out;
    };
    return &made;
}

fn expectAttr(name: []const u8, version: []const u8, want: []const u8) !void {
    var buf: [attr_max]u8 = undefined;
    switch (resolvePackage(&buf, name, version)) {
        .attr => |a| try testing.expectEqualStrings(want, a),
        .problem => |p| {
            std.debug.print("{s} = \"{s}\" resolved to no attribute: {t}\n", .{ name, version, p });
            return error.TestUnexpectedResult;
        },
    }
}

fn expectProblem(name: []const u8, version: []const u8, want: PackageProblem) !void {
    var buf: [attr_max]u8 = undefined;
    switch (resolvePackage(&buf, name, version)) {
        .attr => |a| {
            std.debug.print("{s} = \"{s}\" resolved to {s}\n", .{ name, version, a });
            return error.TestUnexpectedResult;
        },
        .problem => |p| try testing.expectEqual(want, p),
    }
}

test "a package Ravine knows several versions of resolves to the attribute nixpkgs gives that version" {
    try expectAttr("node", "22", "nodejs_22");
    try expectAttr("nodejs", "22", "nodejs_22");
    try expectAttr("node", "latest", "nodejs");
    try expectAttr("python", "3.13", "python313");
    try expectAttr("python3", "3.13", "python313");
    try expectAttr("python", "latest", "python3");
    try expectAttr("postgres", "17", "postgresql_17");
    try expectAttr("postgresql", "latest", "postgresql");
    try expectAttr("go", "1.24", "go_1_24");
    try expectAttr("ruby", "3.4", "ruby_3_4");
    try expectAttr("java", "21", "jdk21");
}

test "any other name is the nixpkgs attribute itself, at the version nixpkgs holds" {
    try expectAttr("ripgrep", "latest", "ripgrep");
    try expectAttr("git", "latest", "git");
    try expectAttr("jq", "latest", "jq");
    try expectAttr("nodejs_22", "latest", "nodejs_22");
    try expectAttr("python313Packages.requests", "latest", "python313Packages.requests");
    try expectAttr("_7zz", "latest", "_7zz");
}

test "a package that resolves to no attribute says why" {
    try expectProblem("ripgrep", "14", .version_needs_attr);
    try expectProblem("node", "22.1", .version_shape);
    try expectProblem("python", "3", .version_shape);
    try expectProblem("go", "1", .version_shape);
    try expectProblem("node", "v22", .bad_version);
    try expectProblem("node", "", .bad_version);
    try expectProblem("node", "22.", .bad_version);
    try expectProblem("node", "1.2.3.4", .bad_version);
    try expectProblem("node", "99999999999999999", .bad_version);
    try expectProblem("", "latest", .bad_name);
    try expectProblem("9lives", "latest", .bad_name);
    try expectProblem("a..b", "latest", .bad_name);
    try expectProblem("a.", "latest", .bad_name);
    try expectProblem("git; rm -rf /", "latest", .bad_name);
    try expectProblem("git\"", "latest", .bad_name);
    try expectProblem("${pkgs.git}", "latest", .bad_name);
    try expectProblem(repeat("a", package_name_max + 1), "latest", .bad_name);
}

test "an agent's version and checksum are held to their forms" {
    for ([_][]const u8{ "2.1.345", "0.50.0", "0.51.0-alpha.2", "1" }) |v| try testing.expect(validAgentVersion(v));
    for ([_][]const u8{ "", "v1.2", "1..2", "1.2.", "1.2-", "1/2", "1.2 ", "../1", repeat("1", agent_version_max + 1) }) |v| try testing.expect(!validAgentVersion(v));

    const good = repeat("ab", 32);
    try testing.expect(validSha256(good));
    try testing.expect(!validSha256(repeat("AB", 32)));
    try testing.expect(!validSha256(repeat("ab", 31)));
    try testing.expect(!validSha256(repeat("ab", 33)));
    try testing.expect(!validSha256(repeat("zz", 32)));
    try testing.expect(!validSha256(""));
}

test "each agent is fetched from its vendor, by version and architecture" {
    var buf: [url_max]u8 = undefined;
    try testing.expectEqualStrings(
        "https://downloads.claude.ai/claude-code-releases/2.1.345/linux-x64/claude",
        agentUrl(&buf, .claude_code, "2.1.345", .x86_64),
    );
    try testing.expectEqualStrings(
        "https://downloads.claude.ai/claude-code-releases/2.1.345/linux-arm64/claude",
        agentUrl(&buf, .claude_code, "2.1.345", .arm64),
    );
    try testing.expectEqualStrings(
        "https://github.com/openai/codex/releases/download/rust-v0.50.0/codex-x86_64-unknown-linux-musl.tar.gz",
        agentUrl(&buf, .codex, "0.50.0", .x86_64),
    );
    try testing.expectEqualStrings(
        "https://github.com/openai/codex/releases/download/rust-v0.50.0/codex-aarch64-unknown-linux-musl.tar.gz",
        agentUrl(&buf, .codex, "0.50.0", .arm64),
    );
    // The longest version still fits.
    const longest = repeat("1", agent_version_max);
    for (std.enums.values(Agent)) |agent| {
        for (std.enums.values(Arch)) |arch| try testing.expect(agentUrl(&buf, agent, longest, arch).len <= url_max);
    }
}

test "systems and architectures are read by the names a recipe and a host give them" {
    try testing.expectEqual(System.ubuntu_26_04, System.parse("ubuntu-26.04").?);
    try testing.expectEqual(@as(?System, null), System.parse("ubuntu-24.04"));
    try testing.expectEqual(@as(?System, null), System.parse("macos-26"));
    try testing.expectEqual(Arch.arm64, Arch.parse("arm64").?);
    try testing.expectEqual(Arch.x86_64, Arch.parse("x86_64").?);
    try testing.expectEqual(@as(?Arch, null), Arch.parse("aarch64"));
    try testing.expectEqualStrings("aarch64-linux", Arch.arm64.nixSystem());
    try testing.expectEqualStrings("x86_64-linux", Arch.x86_64.nixSystem());
}
