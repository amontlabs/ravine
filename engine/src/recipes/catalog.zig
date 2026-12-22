//! What Ravine knows of the world a recipe names (`made-from-a-recipe`, `recipe-format-v2`,
//! `packages-from-outside-nixpkgs`): the base systems, architectures, nixpkgs attributes,
//! versions, checksums, GitHub release references and https addresses. Ravine knows no vendor
//! and no coding agent by name. Nothing here reaches the system or allocates.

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
// Bounds and forms
// ---------------------------------------------------------------------------------------------

pub const package_name_max = 64;
pub const version_max = 64;
pub const latest = "latest";
pub const sha256_hex_len = 64;
pub const rev_len = 40;
/// A Nix SRI SHA-256 hash: `sha256-` and 44 base64 characters (32 bytes encoded).
pub const sri_len = 7 + 44;
pub const url_max = 256;
pub const repo_max = 128;
pub const asset_filter_max = 128;
pub const bin_path_max = 64;
pub const host_len_max = 253;
pub const host_label_max = 63;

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

/// Whether `text` is a direct package name (also used as its default command name on PATH):
/// starts with a letter or digit and holds only letters, digits, `_` and `-`.
pub fn validDirectName(text: []const u8) bool {
    if (text.len == 0 or text.len > package_name_max) return false;
    if (!std.ascii.isAlphanumeric(text[0])) return false;
    for (text) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '-')) return false;
    }
    return true;
}

/// Whether `text` is an exact version: starts with a digit and holds letters, digits, `.`, `-`
/// and `+`, with no two dots in a row and not ending with `.`, `-` or `+`. Safe in URLs and
/// Nix strings without escaping.
pub fn validVersion(text: []const u8) bool {
    if (text.len == 0 or text.len > version_max) return false;
    if (!std.ascii.isDigit(text[0])) return false;
    for (text, 0..) |b, i| {
        if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '-' or b == '+')) return false;
        if (b == '.' and i + 1 < text.len and text[i + 1] == '.') return false;
    }
    const last = text[text.len - 1];
    return last != '.' and last != '-' and last != '+';
}

/// Whether `text` is a version constraint a recipe may write: `latest`, `*`, or an exact version.
pub fn validAsks(text: []const u8) bool {
    return std.mem.eql(u8, text, latest) or std.mem.eql(u8, text, "*") or validVersion(text);
}

/// Normalizes `*` to `latest`; leaves other version strings as written.
pub fn normalizeAsks(text: []const u8) []const u8 {
    return if (std.mem.eql(u8, text, "*")) latest else text;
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

/// Whether `text` is a Git commit hash written as 40 lower-case hex digits.
pub fn validRev(text: []const u8) bool {
    if (text.len != rev_len) return false;
    for (text) |b| {
        switch (b) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        }
    }
    return true;
}

/// Whether `text` is a Nix SRI SHA-256 hash (`sha256-` followed by 43 standard base64 chars
/// and `=`). Safe in flake URLs and Nix strings without escaping.
pub fn validSri(text: []const u8) bool {
    if (text.len != sri_len) return false;
    if (!std.mem.startsWith(u8, text, "sha256-")) return false;
    if (text[text.len - 1] != '=') return false;
    for (text[7 .. text.len - 1]) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '+' or b == '/')) return false;
    }
    return true;
}

/// Whether `text` is a host name as a recipe writes one: labels of lower-case letters, digits
/// and `-`, none empty, none longer than 63 bytes, none starting or ending with `-`, separated
/// by `.`, 253 bytes at most. Every such name is one a computer's lease holds.
pub fn validHost(text: []const u8) bool {
    if (text.len == 0 or text.len > host_len_max) return false;
    var labels = std.mem.splitScalar(u8, text, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > host_label_max) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |b| {
            if (!(std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '-')) return false;
        }
    }
    return true;
}

/// Where a host a recipe names is.
pub const HostClass = enum {
    /// A name of the public internet.
    public,
    /// The computer itself.
    loopback,
    /// A name or an address that only a private network knows, or that no network routes.
    private,
    /// An address of the public internet, in any form a resolver reads one.
    address,
};

fn dottedQuad(host: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var n: usize = 0;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (n == 4 or label.len == 0 or label.len > 3) return null;
        if (label.len > 1 and label[0] == '0') return null;
        var value: u16 = 0;
        for (label) |b| {
            if (!std.ascii.isDigit(b)) return null;
            value = value * 10 + (b - '0');
        }
        if (value > 255) return null;
        out[n] = @intCast(value);
        n += 1;
    }
    return if (n == 4) out else null;
}

fn numericLabel(label: []const u8) bool {
    if (label.len == 0) return false;
    if (label.len > 2 and label[0] == '0' and label[1] == 'x') {
        for (label[2..]) |b| {
            if (!std.ascii.isHex(b)) return false;
        }
        return true;
    }
    for (label) |b| {
        if (!std.ascii.isDigit(b)) return false;
    }
    return true;
}

const private_suffixes = [_][]const u8{ ".local", ".localdomain", ".internal", ".lan", ".home", ".corp", ".intranet", ".private", ".home.arpa" };

/// Where `host`, a name `validHost` took, is: judged by the name as written, never by what
/// it resolves to.
pub fn classifyHost(host: []const u8) HostClass {
    if (dottedQuad(host)) |a| {
        if (a[0] == 127) return .loopback;
        const private = a[0] == 0 or a[0] == 10 or
            (a[0] == 100 and a[1] >= 64 and a[1] <= 127) or
            (a[0] == 169 and a[1] == 254) or
            (a[0] == 172 and a[1] >= 16 and a[1] <= 31) or
            (a[0] == 192 and a[1] == 168) or
            (a[0] == 192 and a[1] == 0 and a[2] == 0) or
            (a[0] == 198 and (a[1] == 18 or a[1] == 19)) or
            a[0] >= 224;
        return if (private) .private else .address;
    }
    const last_dot = std.mem.lastIndexOfScalar(u8, host, '.');
    const last = if (last_dot) |i| host[i + 1 ..] else host;
    if (numericLabel(last)) return .address;
    if (std.mem.eql(u8, host, "localhost") or std.mem.endsWith(u8, host, ".localhost")) return .loopback;
    if (last_dot == null) return .private;
    for (private_suffixes) |suffix| {
        if (std.mem.endsWith(u8, host, suffix)) return .private;
    }
    return .public;
}

/// Whether `text` is a GitHub repository in `owner/repo` form.
pub fn validGithubRepo(text: []const u8) bool {
    if (text.len == 0 or text.len > repo_max) return false;
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return false;
    if (std.mem.indexOfScalarPos(u8, text, slash + 1, '/') != null) return false;
    const owner = text[0..slash];
    const repo = text[slash + 1 ..];
    return validRepoSegment(owner) and validRepoSegment(repo);
}

fn validRepoSegment(seg: []const u8) bool {
    if (seg.len == 0) return false;
    if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    if (std.mem.indexOf(u8, seg, "..") != null) return false;
    for (seg) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '-')) return false;
    }
    return true;
}

/// Whether `text` is a glob pattern for disambiguating a GitHub release asset filename.
/// Allows `[A-Za-z0-9._-+*]` and the literal `{arch}` architecture placeholder.
pub fn validAssetPattern(text: []const u8) bool {
    if (text.len == 0 or text.len > asset_filter_max) return false;
    if (std.mem.indexOf(u8, text, "..") != null) return false;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '{') {
            if (!std.mem.startsWith(u8, text[i..], "{arch}")) return false;
            i += "{arch}".len;
            continue;
        }
        const b = text[i];
        if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '-' or b == '+' or b == '*')) return false;
        i += 1;
    }
    return true;
}

/// Whether `text` is a safe relative executable path inside an unpacked package archive
/// (for example `codex` or `bin/antigravity`). No leading `/`, no `.` or `..` segments.
pub fn validBinPath(text: []const u8) bool {
    if (text.len == 0 or text.len > bin_path_max) return false;
    if (text[0] == '/' or text[text.len - 1] == '/') return false;
    var segs = std.mem.splitScalar(u8, text, '/');
    while (segs.next()) |seg| {
        if (seg.len == 0) return false;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        for (seg) |b| {
            if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '-' or b == '+')) return false;
        }
    }
    return true;
}

/// The command name placed under `$out/bin/` for a relative `bin` path.
pub fn binBasename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| return path[slash + 1 ..];
    return path;
}

/// A parsed `https://<host><path>` address with no credentials, port, query or fragment.
pub const ParsedUrl = struct {
    host: []const u8,
    path: []const u8,
};

/// Parses a plain `https://` download URL. Refuses credentials, ports, queries, fragments,
/// non-ASCII, quotes, shell metacharacters, spaces and `..` path segments.
pub fn parseHttpsUrl(text: []const u8) ?ParsedUrl {
    const prefix = "https://";
    if (text.len <= prefix.len or text.len > url_max) return null;
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const rest = text[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const host = rest[0..slash];
    const path = rest[slash..];
    if (!validHost(host)) return null;
    // Path must hold at least one character after `/`.
    if (path.len < 2) return null;
    var segs = std.mem.splitScalar(u8, path[1..], '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return null;
        for (seg) |b| {
            if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '~' or b == '+' or b == '-')) return null;
        }
    }
    return .{ .host = host, .path = path };
}

/// A parsed `github:owner/repo[@version]` specification.
pub const ParsedGithub = struct {
    repo: []const u8,
    /// Normalized constraint: `latest` or an exact version (`validVersion`).
    asks: []const u8,
};

/// Parses `github:owner/repo`, `github:owner/repo@latest`, `github:owner/repo@*` or
/// `github:owner/repo@<version>`.
pub fn parseGithubSpec(text: []const u8) ?ParsedGithub {
    const prefix = "github:";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const rest = text[prefix.len..];
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        const repo = rest[0..at];
        const ver = rest[at + 1 ..];
        if (!validGithubRepo(repo)) return null;
        if (!validAsks(ver)) return null;
        return .{ .repo = repo, .asks = normalizeAsks(ver) };
    }
    if (!validGithubRepo(rest)) return null;
    return .{ .repo = rest, .asks = latest };
}

/// How a direct download is unpacked inside the Nix derivation.
pub const ArchiveFormat = enum {
    binary,
    tar_gz,
    tar_xz,
    tar_zst,
    zip,

    pub fn name(f: ArchiveFormat) []const u8 {
        return switch (f) {
            .binary => "binary",
            .tar_gz => "tar.gz",
            .tar_xz => "tar.xz",
            .tar_zst => "tar.zst",
            .zip => "zip",
        };
    }

    pub fn parse(text: []const u8) ?ArchiveFormat {
        for (std.enums.values(ArchiveFormat)) |f| {
            if (std.mem.eql(u8, f.name(), text)) return f;
        }
        return null;
    }
};

/// Infers archive format from a download URL's path suffix.
pub fn formatOfUrl(url: []const u8) ArchiveFormat {
    if (std.mem.endsWith(u8, url, ".tar.gz") or std.mem.endsWith(u8, url, ".tgz")) return .tar_gz;
    if (std.mem.endsWith(u8, url, ".tar.xz") or std.mem.endsWith(u8, url, ".txz")) return .tar_xz;
    if (std.mem.endsWith(u8, url, ".tar.zst") or std.mem.endsWith(u8, url, ".tzst")) return .tar_zst;
    if (std.mem.endsWith(u8, url, ".zip")) return .zip;
    return .binary;
}

/// Whether `url` names, by its end, an archive or a compressed file the build does not unpack:
/// `formatOfUrl` takes it for the program itself, and it would be installed as one.
pub fn unknownArchive(url: []const u8) bool {
    if (formatOfUrl(url) != .binary) return false;
    const ends = [_][]const u8{
        ".tar.gz", ".tgz", ".tar.xz", ".txz",  ".tar.zst", ".tzst", ".zip", ".tar", ".gz",  ".xz",  ".zst",
        ".bz2",    ".tbz", ".tbz2",   ".lzma", ".lz",      ".lz4",  ".br",  ".7z",  ".rar", ".deb", ".rpm",
        ".apk",
    };
    for (ends) |end| {
        if (std.ascii.endsWithIgnoreCase(url, end)) return true;
    }
    return false;
}

/// Iterative `*` glob match (case-sensitive, zero recursion).
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star: ?usize = null;
    var match_ti: usize = 0;
    while (ti < text.len) {
        if (pi < pattern.len and pattern[pi] == '*') {
            star = pi;
            match_ti = ti;
            pi += 1;
        } else if (pi < pattern.len and pattern[pi] == text[ti]) {
            pi += 1;
            ti += 1;
        } else if (star) |s| {
            pi = s + 1;
            match_ti += 1;
            ti = match_ti;
        } else return false;
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
}

/// Matches a GitHub release asset filename against `pattern` for `arch`. When `pattern`
/// contains `{arch}`, it expands against the architecture's standard filename tokens
/// (`aarch64`/`arm64` for arm64; `x86_64`/`amd64`/`x64` for x86_64).
pub fn assetMatch(pattern: []const u8, arch: Arch, text: []const u8) bool {
    if (std.mem.indexOf(u8, pattern, "{arch}") == null) return globMatch(pattern, text);
    const tokens: []const []const u8 = switch (arch) {
        .arm64 => &.{ "aarch64", "arm64" },
        .x86_64 => &.{ "x86_64", "amd64", "x64" },
    };
    for (tokens) |tok| {
        var buf: [asset_filter_max * 2]u8 = undefined;
        var out_len: usize = 0;
        var i: usize = 0;
        var ok = true;
        while (i < pattern.len) {
            if (std.mem.startsWith(u8, pattern[i..], "{arch}")) {
                if (out_len + tok.len > buf.len) {
                    ok = false;
                    break;
                }
                @memcpy(buf[out_len..][0..tok.len], tok);
                out_len += tok.len;
                i += "{arch}".len;
            } else {
                if (out_len >= buf.len) {
                    ok = false;
                    break;
                }
                buf[out_len] = pattern[i];
                out_len += 1;
                i += 1;
            }
        }
        if (ok and globMatch(buf[0..out_len], text)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn repeat(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    const made = comptime blk: {
        var out: [text.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        break :blk out;
    };
    return &made;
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

test "nixpkgs attributes and direct package names are held to safe forms" {
    for ([_][]const u8{ "ripgrep", "zig_0_17", "nodejs_26", "claude-code", "antigravity-cli", "python313Packages.requests", "_7zz" }) |a| {
        try testing.expect(validAttr(a));
    }
    for ([_][]const u8{ "", "9lives", "a..b", "a.", ".a", "git; rm -rf /", "git\"", "${pkgs.git}", repeat("a", package_name_max + 1) }) |a| {
        try testing.expect(!validAttr(a));
    }
    for ([_][]const u8{ "codex", "my-cli", "tool_2", "0day" }) |n| try testing.expect(validDirectName(n));
    for ([_][]const u8{ "", "a.b", "a/b", "-cli", "cli$", repeat("a", package_name_max + 1) }) |n| try testing.expect(!validDirectName(n));
}

test "versions, checksums, commits and SRI hashes are held to their forms" {
    for ([_][]const u8{ "0.24.2", "2.1.345", "1.5.29-6487878381993984", "0.51.0-alpha.2", "1.0.0+build1", "1" }) |v| {
        try testing.expect(validVersion(v));
        try testing.expect(validAsks(v));
    }
    try testing.expect(validAsks("latest"));
    try testing.expect(validAsks("*"));
    try testing.expectEqualStrings("latest", normalizeAsks("*"));
    for ([_][]const u8{ "", "v1.2", "1..2", "1.2.", "1.2-", "1.2+", "1/2", "1.2 ", "../1", repeat("1", version_max + 1) }) |v| {
        try testing.expect(!validVersion(v));
    }

    const good_sha = repeat("ab", 32);
    try testing.expect(validSha256(good_sha));
    try testing.expect(!validSha256(repeat("AB", 32)));
    try testing.expect(!validSha256(repeat("ab", 31)));

    const good_rev = repeat("0123456789abcdef0123", 2);
    try testing.expect(validRev(good_rev));
    try testing.expect(!validRev(good_rev[0..39]));
    try testing.expect(!validRev(repeat("AB", 20)));

    const good_sri = "sha256-" ++ repeat("A", 43) ++ "=";
    try testing.expect(validSri(good_sri));
    try testing.expect(!validSri("sha256-" ++ repeat("A", 44)));
    try testing.expect(!validSri("sha512-" ++ repeat("A", 43) ++ "="));
    try testing.expect(!validSri("sha256-bad$char" ++ repeat("A", 35) ++ "="));
}

test "github specs, direct https URLs, bin paths and globs are parsed strictly" {
    const gh_latest = parseGithubSpec("github:openai/codex").?;
    try testing.expectEqualStrings("openai/codex", gh_latest.repo);
    try testing.expectEqualStrings("latest", gh_latest.asks);

    const gh_star = parseGithubSpec("github:openai/codex@*").?;
    try testing.expectEqualStrings("latest", gh_star.asks);

    const gh_pin = parseGithubSpec("github:openai/codex@0.177.4").?;
    try testing.expectEqualStrings("openai/codex", gh_pin.repo);
    try testing.expectEqualStrings("0.177.4", gh_pin.asks);

    for ([_][]const u8{ "openai/codex", "github:", "github:openai", "github:openai/codex/extra", "github:../codex", "github:openai/codex@v1.0", "github:openai/codex@" }) |bad| {
        try testing.expectEqual(@as(?ParsedGithub, null), parseGithubSpec(bad));
    }

    const u = parseHttpsUrl("https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.29-6487878381993984/linux-arm/cli_linux_arm64.tar.gz").?;
    try testing.expectEqualStrings("storage.googleapis.com", u.host);
    try testing.expectEqual(ArchiveFormat.tar_gz, formatOfUrl(u.path));
    try testing.expectEqual(ArchiveFormat.tar_zst, formatOfUrl("https://downloads.claude.ai/x/claude.tar.zst"));
    try testing.expectEqual(ArchiveFormat.binary, formatOfUrl("https://downloads.claude.ai/x/claude"));

    for ([_][]const u8{
        "http://example.com/a",
        "https://example.com",
        "https://example.com/",
        "https://user:pass@example.com/a",
        "https://example.com:8443/a",
        "https://example.com/a?x=1",
        "https://example.com/a#frag",
        "https://example.com/a/../b",
        "https://example.com/a b",
        "https://Example.COM/a",
        "https://example.com/\"a\"",
        "https://example.com/$a",
    }) |bad| {
        try testing.expectEqual(@as(?ParsedUrl, null), parseHttpsUrl(bad));
    }

    try testing.expect(validBinPath("antigravity"));
    try testing.expect(validBinPath("bin/antigravity"));
    try testing.expectEqualStrings("antigravity", binBasename("bin/antigravity"));
    for ([_][]const u8{ "", "/abs", "a/../b", ".", "..", "a//b", "a/b/" }) |bad| try testing.expect(!validBinPath(bad));

    try testing.expect(globMatch("*-musl.tar.gz", "codex-aarch64-unknown-linux-musl.tar.gz"));
    try testing.expect(!globMatch("*-musl.tar.gz", "codex-aarch64-unknown-linux-gnu.tar.gz"));
    try testing.expect(globMatch("codex*", "codex"));

    try testing.expect(validAssetPattern("codex-{arch}-unknown-linux-musl.tar.gz"));
    try testing.expect(!validAssetPattern("codex-{os}-unknown-linux-musl.tar.gz"));
    try testing.expect(!validAssetPattern("codex-{arch"));
    try testing.expect(!validAssetPattern("codex-arch}"));
    try testing.expect(assetMatch("codex-{arch}-unknown-linux-musl.tar.gz", .arm64, "codex-aarch64-unknown-linux-musl.tar.gz"));
    try testing.expect(assetMatch("codex-{arch}-unknown-linux-musl.tar.gz", .x86_64, "codex-x86_64-unknown-linux-musl.tar.gz"));
    try testing.expect(!assetMatch("codex-{arch}-unknown-linux-musl.tar.gz", .arm64, "codex-app-server-aarch64-unknown-linux-musl.tar.gz"));
    try testing.expect(!assetMatch("codex-{arch}-unknown-linux-musl.tar.gz", .arm64, "codex-x86_64-unknown-linux-musl.tar.gz"));
}
