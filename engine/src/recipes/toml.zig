//! A recipe as text (`recipe-format-v2`, `made-from-a-recipe`): the part of TOML a recipe is
//! written in, read strictly, and the same recipe written back in one canonical form.
//!
//! ```toml
//! system = "ubuntu-26.04"
//!
//! [packages]
//! zig_0_17 = "latest"
//! nodejs_26 = "latest"
//! lychee = "0.24.2"
//! claude-code = "latest"
//! antigravity-cli = "latest"
//! codex = "github:openai/codex"
//!
//! [computer]
//! cpus = 4
//! memory = "8G"
//! disk = "30G"
//!
//! [rules]
//! allow = ["api.anthropic.com", "github.com"]
//!
//! [secrets]
//! require = ["GITHUB_TOKEN"]
//! ```
//!
//! The reader knows what each key takes and reads only that: a section, a key, a duplicate or a
//! value it does not know is a failure that names its line and its key, never something skipped.
//! Every package sits flat inside `[packages]`, as a string or an inline table. `modules` (and
//! the retired name `pieces`) are refused by name until `recipes-of-pieces` is built, and the
//! retired `[agents]` and `[tools]` sections are refused with guidance to use `[packages]`.
//!
//! Everything is bounded (`limits`), nothing allocates, and no input stops the reader: a
//! `Recipe` is one value of fixed size whose texts are slices of the source it was read from.

const std = @import("std");
const catalog = @import("catalog.zig");

const Writer = std.Io.Writer;
const Arch = catalog.Arch;

pub const validHost = catalog.validHost;

pub const limits = struct {
    /// The largest recipe, in bytes.
    pub const source_max: usize = 64 * 1024;
    /// The longest line, in bytes.
    pub const line_max: usize = 1024;
    /// The longest string a value holds.
    pub const string_max: usize = 256;
    pub const packages_max: usize = 128;
    /// The most direct (`github:` or `https://`) packages in one recipe.
    pub const direct_packages_max: usize = 16;
    pub const hosts_max: usize = 64;
    pub const host_len_max: usize = catalog.host_len_max;
    pub const host_label_max: usize = catalog.host_label_max;
    pub const secrets_max: usize = 32;
    pub const secret_name_max: usize = 63;
    pub const cpus_max: u8 = 64;
    pub const memory_mib_min: u64 = 512;
    pub const memory_mib_max: u64 = 1024 * 1024;
    /// A disk is never smaller than the base system's own.
    pub const disk_mib_min: u64 = 8 * 1024;
    /// The largest disk a recipe's text may name. A computer's is smaller still
    /// (`preflight.disk_mib_max`), which is what a person is told.
    pub const disk_mib_max: u64 = 4 * 1024 * 1024;
};

pub const Error = error{
    /// The recipe, a line or a string is larger than `limits` allows.
    TooLarge,
    /// The text is not the TOML a recipe is written in.
    Syntax,
    UnknownSection,
    UnknownKey,
    /// A key, a section, a package or an entry of a list given twice.
    DuplicateKey,
    InvalidValue,
    MissingSystem,
    UnknownSystem,
    /// `modules` (or retired `pieces`), which `recipes-of-pieces` will read.
    ModulesNotSupported,
    /// More packages, direct packages, hosts or secrets than a recipe holds.
    TooMany,
};

/// Why a recipe was refused.
pub const Reason = enum {
    too_large,
    line_too_long,
    bad_byte,
    syntax,
    escape,
    multiline_string,
    string_too_long,
    dotted_key,
    array_of_tables,
    not_a_string,
    not_a_list,
    not_a_package_value,
    unknown_section,
    agents_section,
    tools_section,
    nested_package,
    duplicate_section,
    unknown_key,
    duplicate_key,
    missing_system,
    unknown_system,
    modules,
    pieces,
    package_name,
    package_version,
    package_rev,
    package_github,
    package_url,
    package_asset,
    package_bin,
    package_conflict,
    package_origin_missing,
    duplicate_package,
    cpus,
    size,
    memory_range,
    disk_range,
    host,
    duplicate_host,
    secret_name,
    duplicate_secret,
    too_many,

    pub fn err(r: Reason) Error {
        return switch (r) {
            .too_large, .line_too_long, .string_too_long => error.TooLarge,
            .bad_byte, .syntax, .escape, .multiline_string, .dotted_key, .array_of_tables => error.Syntax,
            .unknown_section, .agents_section, .tools_section, .nested_package => error.UnknownSection,
            .unknown_key => error.UnknownKey,
            .duplicate_section, .duplicate_key, .duplicate_package, .duplicate_host, .duplicate_secret => error.DuplicateKey,
            .missing_system => error.MissingSystem,
            .unknown_system => error.UnknownSystem,
            .modules, .pieces => error.ModulesNotSupported,
            .too_many => error.TooMany,
            .not_a_string,
            .not_a_list,
            .not_a_package_value,
            .package_name,
            .package_version,
            .package_rev,
            .package_github,
            .package_url,
            .package_asset,
            .package_bin,
            .package_conflict,
            .package_origin_missing,
            .cpus,
            .size,
            .memory_range,
            .disk_range,
            .host,
            .secret_name,
            => error.InvalidValue,
        };
    }

    /// The reason as a person reads it, after the line and the key.
    pub fn text(r: Reason) []const u8 {
        return switch (r) {
            .too_large => "a recipe is at most 64 KiB",
            .line_too_long => "a line is at most 1024 bytes",
            .bad_byte => "this holds a byte a recipe cannot: a control character, text that is not UTF-8, or a character outside ASCII in a key or a value",
            .syntax => "this is not the TOML a recipe is written in",
            .escape => "a string holds no backslash: no value of a recipe needs an escape",
            .multiline_string => "a string stays on one line",
            .string_too_long => "a string is at most 256 bytes",
            .dotted_key => "a key holds no dot outside quotes: write a nixpkgs attribute with a dot in quotes, as in \"python313Packages.requests\" = \"latest\"",
            .array_of_tables => "a recipe has no [[list of tables]]",
            .not_a_string => "this key takes a string in quotes",
            .not_a_list => "this key takes a list of strings, as in [\"a\", \"b\"]",
            .not_a_package_value => "a package is a string (\"latest\", \"0.24.2\", \"github:owner/repo\", \"https://...\") or an inline table { ... }",
            .unknown_section => "a recipe has no such section: its sections are [packages], [computer], [rules] and [secrets]",
            .agents_section => "[agents] is replaced by [packages]: write coding agents as packages under [packages]",
            .tools_section => "recipes have no [tools] section: write every program under [packages]",
            .nested_package => "write every package flat inside [packages], as a string or an inline table",
            .duplicate_section => "this section is already written above",
            .unknown_key => "this key is not one a recipe has here",
            .duplicate_key => "this key is already written above",
            .missing_system => "a recipe names its system first, as in system = \"ubuntu-26.04\"",
            .unknown_system => "Ravine makes no computer from this system: a Linux recipe starts from \"ubuntu-26.04\"",
            .modules => "modules are not read yet: they come with `recipes-of-pieces`, and until then a recipe names its packages itself",
            .pieces => "pieces were renamed to modules, and modules are not read yet: write packages under [packages]",
            .package_name => "this is not a valid package name: use a nixpkgs attribute (or letters, digits, _ and - for direct packages)",
            .package_version => "a version is \"latest\", \"*\", or an exact version starting with a digit, as in \"0.24.2\"",
            .package_rev => "nixpkgs takes a 40-character lower-case hex commit hash",
            .package_github => "a GitHub release is written \"github:owner/repo\" or \"github:owner/repo@version\"",
            .package_url => "a direct package address must be a plain https:// URL with a lower-case host, a path, and no credentials, port, query or fragment",
            .package_asset => "an asset filter holds only letters, digits, ., _, -, + and *",
            .package_bin => "bin is a safe relative path inside the package, as in \"antigravity\" or \"bin/antigravity\"",
            .package_conflict => "this package combines incompatible keys: pick one origin (nixpkgs, github: via from, or url / arm64 & x86_64) and do not specify version twice",
            .package_origin_missing => "a package table must state its version, from = \"github:...\", url, or arm64/x86_64",
            .duplicate_package => "this package is already written above",
            .cpus => "cpus is a whole number from 1 to 64, without quotes",
            .size => "a size is a whole number and M, G or T in quotes, as in \"8G\"",
            .memory_range => "memory is from 512M to 1024G",
            .disk_range => "disk is from 8G, the size of the base system's disk, to 64G",
            .host => "this is not a host name: write it in lower case, as in \"api.anthropic.com\"",
            .duplicate_host => "this host is already in the list",
            .secret_name => "a secret's name is 1 to 63 letters, digits, _, - and .",
            .duplicate_secret => "this secret is already in the list",
            .too_many => "a recipe holds at most 128 packages (16 direct), 64 hosts and 32 secrets",
        };
    }
};

/// What a refused recipe is told: where, about which key, and why. Its texts are slices of the
/// recipe's source or constants, and hold only printable ASCII.
pub const Diagnostic = struct {
    /// The line, from 1; 0 when the reason is about the recipe as a whole.
    line: u32 = 0,
    reason: Reason = .syntax,
    /// The section the line is in, without its brackets; empty before the first section.
    section: []const u8 = "",
    /// The key, or the entry of a list, the reason is about; empty when it is about the line.
    key: []const u8 = "",

    /// `line 7, [packages] codex: ...`
    pub fn write(d: *const Diagnostic, w: *Writer) Writer.Error!void {
        if (d.line == 0) try w.writeAll("the recipe") else try w.print("line {d}", .{d.line});
        if (d.section.len != 0 or d.key.len != 0) try w.writeAll(",");
        if (d.section.len != 0) try w.print(" [{s}]", .{d.section});
        if (d.key.len != 0) try w.print(" {s}", .{d.key});
        try w.print(": {s}", .{d.reason.text()});
    }
};

/// Where a package comes from.
pub const Origin = union(enum) {
    /// From nixpkgs (the package's key is its nixpkgs attribute).
    nixpkgs: struct {
        /// Optional explicit 40-hex nixpkgs commit hash requested by the recipe.
        rev: ?[]const u8 = null,
    },
    /// From a GitHub repository's Releases (`github:owner/repo`).
    github: struct {
        repo: []const u8,
        /// Optional filename glob when a release has multiple matching Linux assets.
        asset: ?[]const u8 = null,
        /// Optional executable path inside an archive; defaults to the package's name.
        bin: ?[]const u8 = null,
    },
    /// From direct https URL(s).
    url: struct {
        any: ?[]const u8 = null,
        arm64: ?[]const u8 = null,
        x86_64: ?[]const u8 = null,
        /// Optional executable path inside an archive; defaults to the package's name.
        bin: ?[]const u8 = null,
    },
};

/// A package a recipe adds under `[packages]`.
pub const Package = struct {
    /// The key in `[packages]`: nixpkgs attribute for `.nixpkgs`, command/package name for direct.
    name: []const u8,
    /// What version the recipe asks: `"latest"`, an exact version, or `""` for a direct URL
    /// without an explicit version.
    asks: []const u8,
    origin: Origin,
    line: u32,

    pub fn isLatest(p: *const Package) bool {
        return std.mem.eql(u8, p.asks, catalog.latest);
    }

    pub fn isDirect(p: *const Package) bool {
        return switch (p.origin) {
            .nixpkgs => false,
            .github, .url => true,
        };
    }

    /// For a direct `.url` package, the URL configured for `arch`, or null if absent.
    pub fn directUrl(p: *const Package, arch: Arch) ?[]const u8 {
        return switch (p.origin) {
            .url => |u| if (u.any) |any| any else switch (arch) {
                .arm64 => u.arm64,
                .x86_64 => u.x86_64,
            },
            .nixpkgs, .github => null,
        };
    }

    /// Executable path inside an unpacked direct package, or the package name by default.
    pub fn binPath(p: *const Package) []const u8 {
        return switch (p.origin) {
            .nixpkgs => p.name,
            .github => |g| g.bin orelse p.name,
            .url => |u| u.bin orelse p.name,
        };
    }

    /// Command name installed into `$out/bin/` for a direct package.
    pub fn commandName(p: *const Package) []const u8 {
        return catalog.binBasename(p.binPath());
    }
};

/// What the recipe asks of its computer; null where it leaves Ravine's default.
pub const Computer = struct {
    cpus: ?u8 = null,
    memory_mib: ?u64 = null,
    disk_mib: ?u64 = null,
    cpus_line: u32 = 0,
    memory_line: u32 = 0,
    disk_line: u32 = 0,
};

/// An entry of a list: a host the computer may reach, or a secret it needs.
pub const Entry = struct {
    text: []const u8,
    line: u32,
};

/// A recipe as read: its packages by name, its hosts and its secrets each in order.
/// Its texts are slices of the source, which outlives it.
pub const Recipe = struct {
    system: catalog.System = .ubuntu_26_04,
    package_buf: [limits.packages_max]Package = undefined,
    package_count: usize = 0,
    direct_count: usize = 0,
    computer: Computer = .{},
    allow_buf: [limits.hosts_max]Entry = undefined,
    allow_count: usize = 0,
    secret_buf: [limits.secrets_max]Entry = undefined,
    secret_count: usize = 0,

    pub fn packages(r: *const Recipe) []const Package {
        return r.package_buf[0..r.package_count];
    }

    pub fn hasDirectPackages(r: *const Recipe) bool {
        return r.direct_count != 0;
    }

    pub fn findPackage(r: *const Recipe, name: []const u8) ?*const Package {
        for (r.packages()) |*p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }

    /// The hosts its computer may reach (`[rules] allow`).
    pub fn allow(r: *const Recipe) []const Entry {
        return r.allow_buf[0..r.allow_count];
    }

    /// The secrets its computer needs (`[secrets] require`).
    pub fn secrets(r: *const Recipe) []const Entry {
        return r.secret_buf[0..r.secret_count];
    }
};

/// Whether `text` is a secret's name: the form the engine takes one in (`core/input.zig`).
pub fn validSecretName(text: []const u8) bool {
    if (text.len == 0 or text.len > limits.secret_name_max) return false;
    for (text) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '-' or b == '.')) return false;
    }
    return true;
}

/// A size written as a whole number and `M`, `G` or `T`, in MiB; null when it is not written so.
pub fn parseSize(text: []const u8) ?u64 {
    if (text.len < 2 or text.len > 8) return null;
    const unit: u64 = switch (text[text.len - 1]) {
        'M' => 1,
        'G' => 1024,
        'T' => 1024 * 1024,
        else => return null,
    };
    const digits = text[0 .. text.len - 1];
    if (digits[0] == '0') return null;
    var n: u64 = 0;
    for (digits) |b| {
        if (!std.ascii.isDigit(b)) return null;
        n = n * 10 + (b - '0');
    }
    return n * unit;
}

/// Reads a recipe. On a failure, `diag` says where and why.
pub fn parse(source: []const u8, diag: *Diagnostic) Error!Recipe {
    var recipe: Recipe = .{};
    try parseInto(&recipe, source, diag);
    return recipe;
}

/// `parse` into a recipe the caller holds: a `Recipe` is some 16 KiB.
pub fn parseInto(recipe: *Recipe, source: []const u8, diag: *Diagnostic) Error!void {
    recipe.* = .{};
    diag.* = .{};
    var p: Parser = .{ .src = source, .diag = diag, .recipe = recipe };
    try p.scan();
    try p.run();
    p.section = .top;
    if (!p.seen_system) return p.failAt(0, .missing_system, "");
    std.mem.sort(Package, recipe.package_buf[0..recipe.package_count], {}, packageBefore);
    std.mem.sort(Entry, recipe.allow_buf[0..recipe.allow_count], {}, entryBefore);
    std.mem.sort(Entry, recipe.secret_buf[0..recipe.secret_count], {}, entryBefore);
}

fn packageBefore(_: void, a: Package, b: Package) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn entryBefore(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.text, b.text);
}

const Section = enum {
    top,
    packages,
    computer,
    rules,
    secrets,

    fn name(s: Section) []const u8 {
        return switch (s) {
            .top => "",
            .packages => "packages",
            .computer => "computer",
            .rules => "rules",
            .secrets => "secrets",
        };
    }
};

const List = enum { hosts, secrets };

const InlineDraft = struct {
    version: ?[]const u8 = null,
    nixpkgs: ?[]const u8 = null,
    from: ?[]const u8 = null,
    url: ?[]const u8 = null,
    arm64: ?[]const u8 = null,
    x86_64: ?[]const u8 = null,
    asset: ?[]const u8 = null,
    bin: ?[]const u8 = null,
};

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    diag: *Diagnostic,
    recipe: *Recipe,
    section: Section = .top,
    seen_system: bool = false,
    seen_packages: bool = false,
    seen_computer: bool = false,
    seen_rules: bool = false,
    seen_secrets: bool = false,
    seen_allow: bool = false,
    seen_require: bool = false,

    fn failAt(p: *Parser, line: u32, reason: Reason, key: []const u8) Error {
        p.diag.* = .{ .line = line, .reason = reason, .section = p.section.name(), .key = printable(key) };
        return reason.err();
    }

    fn fail(p: *Parser, reason: Reason, key: []const u8) Error {
        return p.failAt(p.line, reason, key);
    }

    // -----------------------------------------------------------------------------------------
    // The text as a whole
    // -----------------------------------------------------------------------------------------

    /// Refuses a recipe that is too large, a line that is too long, a control character, and
    /// text that is not UTF-8, before anything is read.
    fn scan(p: *Parser) Error!void {
        if (p.src.len > limits.source_max) return p.failAt(0, .too_large, "");
        var line: u32 = 1;
        var start: usize = 0;
        for (p.src, 0..) |b, i| {
            switch (b) {
                '\n' => {
                    if (!std.unicode.utf8ValidateSlice(p.src[start..i])) return p.failAt(line, .bad_byte, "");
                    line += 1;
                    start = i + 1;
                    continue;
                },
                '\t' => {},
                '\r' => if (i + 1 >= p.src.len or p.src[i + 1] != '\n') return p.failAt(line, .bad_byte, ""),
                0...8, 11, 12, 14...31, 127 => return p.failAt(line, .bad_byte, ""),
                else => {},
            }
            if (i + 1 - start > limits.line_max) return p.failAt(line, .line_too_long, "");
        }
        if (!std.unicode.utf8ValidateSlice(p.src[start..])) return p.failAt(line, .bad_byte, "");
    }

    fn atEnd(p: *const Parser) bool {
        return p.pos >= p.src.len;
    }

    fn peek(p: *const Parser) u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else 0;
    }

    fn skipSpace(p: *Parser) void {
        while (p.pos < p.src.len) : (p.pos += 1) {
            switch (p.src[p.pos]) {
                ' ', '\t', '\r' => {},
                else => return,
            }
        }
    }

    fn skipComment(p: *Parser) void {
        while (p.pos < p.src.len and p.src[p.pos] != '\n') p.pos += 1;
    }

    fn skipLines(p: *Parser) void {
        while (true) {
            p.skipSpace();
            switch (p.peek()) {
                '#' => p.skipComment(),
                '\n' => {
                    p.pos += 1;
                    p.line += 1;
                },
                else => return,
            }
            if (p.atEnd()) return;
        }
    }

    fn endOfLine(p: *Parser, key: []const u8) Error!void {
        p.skipSpace();
        if (p.peek() == '#') p.skipComment();
        if (p.atEnd()) return;
        if (p.peek() != '\n') return p.fail(.syntax, key);
        p.pos += 1;
        p.line += 1;
    }

    fn run(p: *Parser) Error!void {
        while (true) {
            p.skipLines();
            if (p.atEnd()) return;
            if (p.peek() == '[') {
                try p.header();
            } else {
                try p.entry();
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Keys and values
    // -----------------------------------------------------------------------------------------

    fn readKey(p: *Parser) Error![]const u8 {
        const b = p.peek();
        if (b == '"' or b == '\'') {
            const key = try p.readString("");
            if (key.len == 0) return p.fail(.syntax, "");
            return key;
        }
        const start = p.pos;
        while (p.pos < p.src.len) : (p.pos += 1) {
            const k = p.src[p.pos];
            if (!(std.ascii.isAlphanumeric(k) or k == '_' or k == '-')) break;
        }
        if (p.pos == start) return p.fail(if (b >= 0x80) .bad_byte else .syntax, "");
        return p.src[start..p.pos];
    }

    fn readString(p: *Parser, key: []const u8) Error![]const u8 {
        const quote = p.peek();
        if (quote != '"' and quote != '\'') return p.fail(.not_a_string, key);
        const triple: []const u8 = if (quote == '"') "\"\"\"" else "'''";
        if (std.mem.startsWith(u8, p.src[p.pos..], triple)) return p.fail(.multiline_string, key);
        p.pos += 1;
        const start = p.pos;
        while (true) : (p.pos += 1) {
            if (p.atEnd()) return p.fail(.syntax, key);
            const b = p.src[p.pos];
            if (b == quote) break;
            if (b == '\n' or b == '\r') return p.fail(.syntax, key);
            if (b == '\\' and quote == '"') return p.fail(.escape, key);
            if (b < 0x20 or b > 0x7e) return p.fail(.bad_byte, key);
        }
        const text = p.src[start..p.pos];
        p.pos += 1;
        if (text.len > limits.string_max) return p.fail(.string_too_long, key);
        return text;
    }

    fn readNumber(p: *Parser) ?u32 {
        const start = p.pos;
        var n: u32 = 0;
        while (p.pos < p.src.len and std.ascii.isDigit(p.src[p.pos])) : (p.pos += 1) {
            if (p.pos - start >= 6) return null;
            n = n * 10 + (p.src[p.pos] - '0');
        }
        if (p.pos == start) return null;
        if (p.pos - start > 1 and p.src[start] == '0') return null;
        switch (p.peek()) {
            0, ' ', '\t', '\r', '\n', '#' => return n,
            else => return null,
        }
    }

    fn readKeyAndEquals(p: *Parser) Error![]const u8 {
        const key = try p.readKey();
        p.skipSpace();
        if (p.peek() == '.') return p.fail(.dotted_key, key);
        if (p.peek() != '=') return p.fail(.syntax, key);
        p.pos += 1;
        p.skipSpace();
        return key;
    }

    // -----------------------------------------------------------------------------------------
    // Sections
    // -----------------------------------------------------------------------------------------

    fn header(p: *Parser) Error!void {
        p.section = .top;
        p.pos += 1;
        if (p.peek() == '[') return p.fail(.array_of_tables, "");
        p.skipSpace();
        const name = try p.readKey();
        p.skipSpace();
        var sub: ?[]const u8 = null;
        if (p.peek() == '.') {
            p.pos += 1;
            p.skipSpace();
            sub = try p.readKey();
            p.skipSpace();
            if (p.peek() == '.') return p.fail(.unknown_section, name);
        }
        if (p.peek() != ']') return p.fail(.syntax, name);
        p.pos += 1;

        if (std.mem.eql(u8, name, "modules")) return p.fail(.modules, "modules");
        if (std.mem.eql(u8, name, "pieces")) return p.fail(.pieces, "pieces");
        if (std.mem.eql(u8, name, "agents")) return p.fail(.agents_section, "agents");
        if (std.mem.eql(u8, name, "tools")) return p.fail(.tools_section, "tools");
        if (sub != null) {
            if (std.mem.eql(u8, name, "packages")) return p.fail(.nested_package, name);
            return p.fail(.unknown_section, name);
        }
        const Known = struct { name: []const u8, section: Section, seen: *bool };
        const known = [_]Known{
            .{ .name = "packages", .section = .packages, .seen = &p.seen_packages },
            .{ .name = "computer", .section = .computer, .seen = &p.seen_computer },
            .{ .name = "rules", .section = .rules, .seen = &p.seen_rules },
            .{ .name = "secrets", .section = .secrets, .seen = &p.seen_secrets },
        };
        const found: Known = for (known) |k| {
            if (std.mem.eql(u8, k.name, name)) break k;
        } else return p.fail(.unknown_section, name);
        p.section = found.section;
        if (found.seen.*) return p.fail(.duplicate_section, "");
        found.seen.* = true;
        try p.endOfLine("");
    }

    fn entry(p: *Parser) Error!void {
        const key = try p.readKeyAndEquals();
        switch (p.section) {
            .top => {
                if (std.mem.eql(u8, key, "modules")) return p.fail(.modules, key);
                if (std.mem.eql(u8, key, "pieces")) return p.fail(.pieces, key);
                if (!std.mem.eql(u8, key, "system")) return p.fail(.unknown_key, key);
                if (p.seen_system) return p.fail(.duplicate_key, key);
                const text = try p.readString(key);
                p.recipe.system = catalog.System.parse(text) orelse return p.fail(.unknown_system, key);
                p.seen_system = true;
            },
            .packages => try p.package(key),
            .computer => try p.computerKey(key),
            .rules => {
                if (!std.mem.eql(u8, key, "allow")) return p.fail(.unknown_key, key);
                if (p.seen_allow) return p.fail(.duplicate_key, key);
                p.seen_allow = true;
                try p.list(.hosts, key);
            },
            .secrets => {
                if (!std.mem.eql(u8, key, "require")) return p.fail(.unknown_key, key);
                if (p.seen_require) return p.fail(.duplicate_key, key);
                p.seen_require = true;
                try p.list(.secrets, key);
            },
        }
        try p.endOfLine(key);
    }

    // -----------------------------------------------------------------------------------------
    // Packages
    // -----------------------------------------------------------------------------------------

    fn package(p: *Parser, name: []const u8) Error!void {
        const r = p.recipe;
        for (r.packages()) |*had| {
            if (std.mem.eql(u8, had.name, name)) return p.fail(.duplicate_package, name);
        }
        if (r.package_count == limits.packages_max) return p.fail(.too_many, name);

        const pkg: Package = switch (p.peek()) {
            '"', '\'' => try p.stringPackage(name),
            '{' => try p.inlinePackage(name),
            else => return p.fail(.not_a_package_value, name),
        };
        if (pkg.isDirect()) {
            if (r.direct_count == limits.direct_packages_max) return p.fail(.too_many, name);
            r.direct_count += 1;
        }
        r.package_buf[r.package_count] = pkg;
        r.package_count += 1;
    }

    fn stringPackage(p: *Parser, name: []const u8) Error!Package {
        const text = try p.readString(name);
        if (std.mem.startsWith(u8, text, "github:")) {
            if (!catalog.validDirectName(name)) return p.fail(.package_name, name);
            const gh = catalog.parseGithubSpec(text) orelse return p.fail(.package_github, name);
            return .{ .name = name, .asks = gh.asks, .origin = .{ .github = .{ .repo = gh.repo } }, .line = p.line };
        }
        if (std.mem.startsWith(u8, text, "https://") or std.mem.startsWith(u8, text, "http://")) {
            if (!catalog.validDirectName(name)) return p.fail(.package_name, name);
            _ = catalog.parseHttpsUrl(text) orelse return p.fail(.package_url, name);
            return .{ .name = name, .asks = "", .origin = .{ .url = .{ .any = text } }, .line = p.line };
        }
        if (!catalog.validAttr(name)) return p.fail(.package_name, name);
        if (!catalog.validAsks(text)) return p.fail(.package_version, name);
        return .{
            .name = name,
            .asks = catalog.normalizeAsks(text),
            .origin = .{ .nixpkgs = .{} },
            .line = p.line,
        };
    }

    fn inlinePackage(p: *Parser, name: []const u8) Error!Package {
        const pkg_line = p.line;
        p.pos += 1; // '{'
        var draft: InlineDraft = .{};
        p.skipSpace();
        if (p.peek() != '}') {
            while (true) {
                p.skipSpace();
                const field = try p.readKeyAndEquals();
                try p.inlinePackageField(&draft, field);
                p.skipSpace();
                if (p.peek() == ',') {
                    p.pos += 1;
                    continue;
                }
                if (p.peek() != '}') return p.fail(.syntax, field);
                break;
            }
        }
        p.pos += 1; // '}'
        return p.finishInlinePackage(name, pkg_line, &draft);
    }

    fn inlinePackageField(p: *Parser, draft: *InlineDraft, key: []const u8) Error!void {
        const Field = struct { name: []const u8, slot: *?[]const u8 };
        const fields = [_]Field{
            .{ .name = "version", .slot = &draft.version },
            .{ .name = "nixpkgs", .slot = &draft.nixpkgs },
            .{ .name = "from", .slot = &draft.from },
            .{ .name = "url", .slot = &draft.url },
            .{ .name = "arm64", .slot = &draft.arm64 },
            .{ .name = "x86_64", .slot = &draft.x86_64 },
            .{ .name = "asset", .slot = &draft.asset },
            .{ .name = "bin", .slot = &draft.bin },
        };
        const field: Field = for (fields) |f| {
            if (std.mem.eql(u8, f.name, key)) break f;
        } else return p.fail(.unknown_key, key);
        if (field.slot.* != null) return p.fail(.duplicate_key, key);
        field.slot.* = try p.readString(key);
    }

    fn finishInlinePackage(p: *Parser, name: []const u8, pkg_line: u32, draft: *const InlineDraft) Error!Package {
        const has_from = draft.from != null;
        const has_url_any = draft.url != null;
        const has_url_arch = draft.arm64 != null or draft.x86_64 != null;
        const has_url = has_url_any or has_url_arch;
        const has_nixpkgs = draft.nixpkgs != null;

        const origins: u8 = @as(u8, @intFromBool(has_from)) + @as(u8, @intFromBool(has_url)) + @as(u8, @intFromBool(has_nixpkgs));
        if (origins > 1) return p.failAt(pkg_line, .package_conflict, name);

        if (draft.from) |from_text| {
            if (!catalog.validDirectName(name)) return p.failAt(pkg_line, .package_name, name);
            const gh = catalog.parseGithubSpec(from_text) orelse return p.failAt(pkg_line, .package_github, name);
            const from_had_at = std.mem.indexOfScalar(u8, from_text, '@') != null;
            var asks = gh.asks;
            if (draft.version) |ver| {
                if (from_had_at) return p.failAt(pkg_line, .package_conflict, name);
                if (!catalog.validAsks(ver)) return p.failAt(pkg_line, .package_version, name);
                asks = catalog.normalizeAsks(ver);
            }
            if (draft.asset) |pat| {
                if (!catalog.validAssetPattern(pat)) return p.failAt(pkg_line, .package_asset, name);
            }
            if (draft.bin) |bin| {
                if (!catalog.validBinPath(bin)) return p.failAt(pkg_line, .package_bin, name);
            }
            return .{
                .name = name,
                .asks = asks,
                .origin = .{ .github = .{ .repo = gh.repo, .asset = draft.asset, .bin = draft.bin } },
                .line = pkg_line,
            };
        }

        if (has_url) {
            if (!catalog.validDirectName(name)) return p.failAt(pkg_line, .package_name, name);
            if (has_url_any and has_url_arch) return p.failAt(pkg_line, .package_conflict, name);
            if (draft.asset != null) return p.failAt(pkg_line, .package_conflict, name);
            if (draft.url) |u| {
                _ = catalog.parseHttpsUrl(u) orelse return p.failAt(pkg_line, .package_url, name);
            }
            if (draft.arm64) |u| {
                _ = catalog.parseHttpsUrl(u) orelse return p.failAt(pkg_line, .package_url, name);
            }
            if (draft.x86_64) |u| {
                _ = catalog.parseHttpsUrl(u) orelse return p.failAt(pkg_line, .package_url, name);
            }
            var asks: []const u8 = "";
            if (draft.version) |ver| {
                if (!catalog.validVersion(ver)) return p.failAt(pkg_line, .package_version, name);
                asks = ver;
            }
            if (draft.bin) |bin| {
                if (!catalog.validBinPath(bin)) return p.failAt(pkg_line, .package_bin, name);
            }
            return .{
                .name = name,
                .asks = asks,
                .origin = .{ .url = .{ .any = draft.url, .arm64 = draft.arm64, .x86_64 = draft.x86_64, .bin = draft.bin } },
                .line = pkg_line,
            };
        }

        // Nixpkgs inline table: `{ version = "...", [nixpkgs = "<rev>"] }`.
        if (draft.asset != null or draft.bin != null) return p.failAt(pkg_line, .package_conflict, name);
        const ver = draft.version orelse return p.failAt(pkg_line, .package_origin_missing, name);
        if (!catalog.validAttr(name)) return p.failAt(pkg_line, .package_name, name);
        if (!catalog.validAsks(ver)) return p.failAt(pkg_line, .package_version, name);
        if (draft.nixpkgs) |rev| {
            if (!catalog.validRev(rev)) return p.failAt(pkg_line, .package_rev, name);
        }
        return .{
            .name = name,
            .asks = catalog.normalizeAsks(ver),
            .origin = .{ .nixpkgs = .{ .rev = draft.nixpkgs } },
            .line = pkg_line,
        };
    }

    // -----------------------------------------------------------------------------------------
    // Computer, rules and secrets
    // -----------------------------------------------------------------------------------------

    fn computerKey(p: *Parser, key: []const u8) Error!void {
        const c = &p.recipe.computer;
        if (std.mem.eql(u8, key, "cpus")) {
            if (c.cpus != null) return p.fail(.duplicate_key, key);
            const n = p.readNumber() orelse return p.fail(.cpus, key);
            if (n < 1 or n > limits.cpus_max) return p.fail(.cpus, key);
            c.cpus = @intCast(n);
            c.cpus_line = p.line;
        } else if (std.mem.eql(u8, key, "memory")) {
            if (c.memory_mib != null) return p.fail(.duplicate_key, key);
            const mib = parseSize(try p.readString(key)) orelse return p.fail(.size, key);
            if (mib < limits.memory_mib_min or mib > limits.memory_mib_max) return p.fail(.memory_range, key);
            c.memory_mib = mib;
            c.memory_line = p.line;
        } else if (std.mem.eql(u8, key, "disk")) {
            if (c.disk_mib != null) return p.fail(.duplicate_key, key);
            const mib = parseSize(try p.readString(key)) orelse return p.fail(.size, key);
            if (mib < limits.disk_mib_min or mib > limits.disk_mib_max) return p.fail(.disk_range, key);
            c.disk_mib = mib;
            c.disk_line = p.line;
        } else return p.fail(.unknown_key, key);
    }

    fn list(p: *Parser, which: List, key: []const u8) Error!void {
        if (p.peek() != '[') return p.fail(.not_a_list, key);
        p.pos += 1;
        while (true) {
            p.skipLines();
            if (p.atEnd()) return p.fail(.syntax, key);
            if (p.peek() == ']') break;
            const line = p.line;
            const text = try p.readString(key);
            try p.listEntry(which, text, line);
            p.skipLines();
            if (p.peek() == ',') {
                p.pos += 1;
                continue;
            }
            if (p.peek() != ']') return p.fail(.syntax, key);
            break;
        }
        p.pos += 1;
    }

    fn listEntry(p: *Parser, which: List, text: []const u8, line: u32) Error!void {
        const r = p.recipe;
        switch (which) {
            .hosts => {
                if (!validHost(text)) return p.failAt(line, .host, text);
                for (r.allow()) |had| {
                    if (std.mem.eql(u8, had.text, text)) return p.failAt(line, .duplicate_host, text);
                }
                if (r.allow_count == limits.hosts_max) return p.failAt(line, .too_many, text);
                r.allow_buf[r.allow_count] = .{ .text = text, .line = line };
                r.allow_count += 1;
            },
            .secrets => {
                if (!validSecretName(text)) return p.failAt(line, .secret_name, text);
                for (r.secrets()) |had| {
                    if (std.mem.eql(u8, had.text, text)) return p.failAt(line, .duplicate_secret, text);
                }
                if (r.secret_count == limits.secrets_max) return p.failAt(line, .too_many, text);
                r.secret_buf[r.secret_count] = .{ .text = text, .line = line };
                r.secret_count += 1;
            },
        }
    }
};

fn printable(text: []const u8) []const u8 {
    return text[0..@min(text.len, 64)];
}

// ---------------------------------------------------------------------------------------------
// The canonical form
// ---------------------------------------------------------------------------------------------

fn bareKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '-')) return false;
    }
    return true;
}

fn writeKey(w: *Writer, key: []const u8) Writer.Error!void {
    if (bareKey(key)) try w.writeAll(key) else try w.print("\"{s}\"", .{key});
}

fn writeList(w: *Writer, key: []const u8, entries: []const Entry) Writer.Error!void {
    try w.print("{s} = [", .{key});
    for (entries, 0..) |e, i| {
        if (i != 0) try w.writeAll(", ");
        try w.print("\"{s}\"", .{e.text});
    }
    try w.writeAll("]\n");
}

fn writePackage(w: *Writer, pkg: *const Package) Writer.Error!void {
    try writeKey(w, pkg.name);
    try w.writeAll(" = ");
    switch (pkg.origin) {
        .nixpkgs => |n| {
            if (n.rev) |rev| {
                try w.print("{{ version = \"{s}\", nixpkgs = \"{s}\" }}\n", .{ pkg.asks, rev });
            } else {
                try w.print("\"{s}\"\n", .{pkg.asks});
            }
        },
        .github => |g| {
            if (g.asset == null and g.bin == null) {
                if (pkg.isLatest()) {
                    try w.print("\"github:{s}\"\n", .{g.repo});
                } else {
                    try w.print("\"github:{s}@{s}\"\n", .{ g.repo, pkg.asks });
                }
            } else {
                try w.writeAll("{ from = \"github:");
                try w.writeAll(g.repo);
                if (!pkg.isLatest()) try w.print("@{s}", .{pkg.asks});
                try w.writeAll("\"");
                if (g.asset) |pat| try w.print(", asset = \"{s}\"", .{pat});
                if (g.bin) |bin| try w.print(", bin = \"{s}\"", .{bin});
                try w.writeAll(" }\n");
            }
        },
        .url => |u| {
            if (u.any != null and pkg.asks.len == 0 and u.bin == null) {
                try w.print("\"{s}\"\n", .{u.any orelse ""});
            } else {
                try w.writeAll("{ ");
                var first = true;
                if (pkg.asks.len != 0) {
                    try w.print("version = \"{s}\"", .{pkg.asks});
                    first = false;
                }
                if (u.any) |any| {
                    if (!first) try w.writeAll(", ");
                    try w.print("url = \"{s}\"", .{any});
                    first = false;
                }
                if (u.arm64) |a| {
                    if (!first) try w.writeAll(", ");
                    try w.print("arm64 = \"{s}\"", .{a});
                    first = false;
                }
                if (u.x86_64) |x| {
                    if (!first) try w.writeAll(", ");
                    try w.print("x86_64 = \"{s}\"", .{x});
                    first = false;
                }
                if (u.bin) |bin| {
                    if (!first) try w.writeAll(", ");
                    try w.print("bin = \"{s}\"", .{bin});
                }
                try w.writeAll(" }\n");
            }
        },
    }
}

/// Writes `recipe` in its one canonical form: the sections in a fixed order, each only when it
/// holds something, their entries sorted, sizes in MiB, no comment. Two recipes that ask the
/// same thing are written the same, whatever their spacing, order and comments were, and the
/// text read again is the same recipe. No value needs an escape: none holds a quote or a
/// backslash.
pub fn writeCanonical(recipe: *const Recipe, w: *Writer) Writer.Error!void {
    try w.print("system = \"{s}\"\n", .{recipe.system.name()});
    if (recipe.package_count != 0) {
        try w.writeAll("\n[packages]\n");
        for (recipe.packages()) |*p| try writePackage(w, p);
    }
    const c = recipe.computer;
    if (c.cpus != null or c.memory_mib != null or c.disk_mib != null) {
        try w.writeAll("\n[computer]\n");
        if (c.cpus) |n| try w.print("cpus = {d}\n", .{n});
        if (c.memory_mib) |n| try w.print("memory = \"{d}M\"\n", .{n});
        if (c.disk_mib) |n| try w.print("disk = \"{d}M\"\n", .{n});
    }
    if (recipe.allow_count != 0) {
        try w.writeAll("\n[rules]\n");
        try writeList(w, "allow", recipe.allow());
    }
    if (recipe.secret_count != 0) {
        try w.writeAll("\n[secrets]\n");
        try writeList(w, "require", recipe.secrets());
    }
}

/// The canonical form of `recipe`, in memory the caller frees.
pub fn canonicalAlloc(gpa: std.mem.Allocator, recipe: *const Recipe) error{OutOfMemory}![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeCanonical(recipe, &aw.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}
