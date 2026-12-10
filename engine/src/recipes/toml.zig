//! A recipe as text (`recipe-format`, `made-from-a-recipe`): the part of TOML a recipe is
//! written in, read strictly, and the same recipe written back in one canonical form.
//!
//! ```toml
//! system = "ubuntu-26.04"
//!
//! [packages]
//! node = "22"
//! ripgrep = "latest"
//!
//! [agents]
//! claude-code = { version = "2.1.345", sha256_arm64 = "<64 hex>", sha256_x86_64 = "<64 hex>" }
//!
//! [computer]
//! cpus = 4
//! memory = "8G"
//! disk = "20G"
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
//! Of TOML it takes comments, bare and quoted keys, strings in `"` or `'` on one line with no
//! escapes, whole numbers, lists of strings over several lines, and an agent as an inline table
//! or as a table of its own (`[agents.claude-code]`). `pieces` is refused by name until
//! `recipes-of-pieces` is built.
//!
//! Everything is bounded (`limits`), nothing allocates, and no input stops the reader: a
//! `Recipe` is one value of fixed size whose texts are slices of the source it was read from.

const std = @import("std");
const catalog = @import("catalog.zig");

const Writer = std.Io.Writer;
const Agent = catalog.Agent;
const Arch = catalog.Arch;

pub const limits = struct {
    /// The largest recipe, in bytes.
    pub const source_max: usize = 64 * 1024;
    /// The longest line, in bytes.
    pub const line_max: usize = 1024;
    /// The longest string a value holds.
    pub const string_max: usize = 256;
    pub const packages_max: usize = 128;
    pub const hosts_max: usize = 64;
    pub const host_len_max: usize = 253;
    pub const host_label_max: usize = 63;
    pub const secrets_max: usize = 32;
    pub const secret_name_max: usize = 63;
    pub const cpus_max: u8 = 64;
    pub const memory_mib_min: u64 = 512;
    pub const memory_mib_max: u64 = 1024 * 1024;
    /// A disk is never smaller than the base system's own.
    pub const disk_mib_min: u64 = 8 * 1024;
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
    /// `pieces`, which `recipes-of-pieces` will read: no recipe that names pieces is read before.
    PiecesNotSupported,
    /// More packages, hosts or secrets than a recipe holds.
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
    not_a_table,
    unknown_section,
    duplicate_section,
    unknown_key,
    duplicate_key,
    missing_system,
    unknown_system,
    pieces,
    package_name,
    package_version,
    package_version_shape,
    package_version_needs_attr,
    duplicate_package,
    unknown_agent,
    agent_version_missing,
    agent_version,
    agent_sha256,
    agent_sha256_missing,
    agent_sha256_conflict,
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
            .unknown_section => error.UnknownSection,
            .unknown_key, .unknown_agent => error.UnknownKey,
            .duplicate_section, .duplicate_key, .duplicate_package, .duplicate_host, .duplicate_secret => error.DuplicateKey,
            .missing_system => error.MissingSystem,
            .unknown_system => error.UnknownSystem,
            .pieces => error.PiecesNotSupported,
            .too_many => error.TooMany,
            .not_a_string,
            .not_a_list,
            .not_a_table,
            .package_name,
            .package_version,
            .package_version_shape,
            .package_version_needs_attr,
            .agent_version_missing,
            .agent_version,
            .agent_sha256,
            .agent_sha256_missing,
            .agent_sha256_conflict,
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
            .not_a_table => "an agent is written as { version = \"...\", sha256 = \"...\" }",
            .unknown_section => "a recipe has no such section: its sections are [packages], [agents], [computer], [rules] and [secrets]",
            .duplicate_section => "this section is already written above",
            .unknown_key => "this key is not one a recipe has here",
            .duplicate_key => "this key is already written above",
            .missing_system => "a recipe names its system first, as in system = \"ubuntu-26.04\"",
            .unknown_system => "Ravine makes no computer from this system: a Linux recipe starts from \"ubuntu-26.04\"",
            .pieces => "pieces are not read yet: they come with `recipes-of-pieces`, and until then a recipe names its packages and agents itself",
            .package_name => "this is not a package name: write the name nixpkgs gives it, in letters, digits, _ and -",
            .package_version => "a version is \"latest\" or digits and dots, as in \"22\" or \"3.13\"",
            .package_version_shape => "nixpkgs does not name this package by such a version: Node, Postgres and Java take a major version (\"22\"), Python, Go and Ruby a major and a minor (\"3.13\")",
            .package_version_needs_attr => "Ravine does not know how nixpkgs names this version: write the nixpkgs attribute itself and \"latest\", as in go_1_24 = \"latest\"",
            .duplicate_package => "this package is already written above, under this name or another of its names",
            .unknown_agent => "Ravine fetches no such coding agent: a recipe may include claude-code and codex",
            .agent_version_missing => "an agent is pinned to a version, as in version = \"2.1.345\"",
            .agent_version => "this is not a version an agent is pinned to: write it as the vendor does, as in \"2.1.345\"",
            .agent_sha256 => "a checksum is the SHA-256 of the download, in 64 lower-case hex digits",
            .agent_sha256_missing => "an agent comes with the SHA-256 of its download: sha256, or sha256_arm64 and sha256_x86_64",
            .agent_sha256_conflict => "write sha256 alone, or sha256_arm64 and sha256_x86_64: together they do not say which one holds",
            .cpus => "cpus is a whole number from 1 to 64, without quotes",
            .size => "a size is a whole number and M, G or T in quotes, as in \"8G\"",
            .memory_range => "memory is from 512M to 1024G",
            .disk_range => "disk is from 8G, the size of the base system's disk, to 4096G",
            .host => "this is not a host name: write it in lower case, as in \"api.anthropic.com\"",
            .duplicate_host => "this host is already in the list",
            .secret_name => "a secret's name is 1 to 63 letters, digits, _, - and .",
            .duplicate_secret => "this secret is already in the list",
            .too_many => "a recipe holds at most 128 packages, 64 hosts and 32 secrets",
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

    /// `line 7, [agents.claude-code] sha256: a checksum is ...`
    pub fn write(d: *const Diagnostic, w: *Writer) Writer.Error!void {
        if (d.line == 0) try w.writeAll("the recipe") else try w.print("line {d}", .{d.line});
        if (d.section.len != 0 or d.key.len != 0) try w.writeAll(",");
        if (d.section.len != 0) try w.print(" [{s}]", .{d.section});
        if (d.key.len != 0) try w.print(" {s}", .{d.key});
        try w.print(": {s}", .{d.reason.text()});
    }
};

/// A package a recipe adds.
pub const Package = struct {
    /// The name the recipe gives it.
    name: []const u8,
    /// The version the recipe asks: `latest`, or digits and dots.
    version: []const u8,
    line: u32,
    attr_buf: [catalog.attr_max]u8,
    attr_len: u8,

    /// The nixpkgs attribute it resolves to.
    pub fn attr(p: *const Package) []const u8 {
        return p.attr_buf[0..p.attr_len];
    }
};

/// A coding agent a recipe includes, pinned to a version and to the checksum of its download.
pub const AgentPin = struct {
    agent: Agent,
    version: []const u8,
    /// The checksum for whichever architecture the recipe is built for.
    sha256: ?[]const u8 = null,
    sha256_arm64: ?[]const u8 = null,
    sha256_x86_64: ?[]const u8 = null,
    line: u32,

    /// The checksum its download for `arch` is held to; null when the recipe gives none.
    pub fn digest(a: *const AgentPin, arch: Arch) ?[]const u8 {
        if (a.sha256) |any| return any;
        return switch (arch) {
            .arm64 => a.sha256_arm64,
            .x86_64 => a.sha256_x86_64,
        };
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

/// A recipe as read: its packages by name, its agents, its hosts and its secrets each in order.
/// Its texts are slices of the source, which outlives it.
pub const Recipe = struct {
    system: catalog.System = .ubuntu_26_04,
    package_buf: [limits.packages_max]Package = undefined,
    package_count: usize = 0,
    agent_buf: [catalog.agent_count]AgentPin = undefined,
    agent_count: usize = 0,
    computer: Computer = .{},
    allow_buf: [limits.hosts_max]Entry = undefined,
    allow_count: usize = 0,
    secret_buf: [limits.secrets_max]Entry = undefined,
    secret_count: usize = 0,

    pub fn packages(r: *const Recipe) []const Package {
        return r.package_buf[0..r.package_count];
    }

    pub fn agents(r: *const Recipe) []const AgentPin {
        return r.agent_buf[0..r.agent_count];
    }

    /// The hosts its computer may reach (`[rules] allow`).
    pub fn allow(r: *const Recipe) []const Entry {
        return r.allow_buf[0..r.allow_count];
    }

    /// The secrets its computer needs (`[secrets] require`).
    pub fn secrets(r: *const Recipe) []const Entry {
        return r.secret_buf[0..r.secret_count];
    }

    pub fn agent(r: *const Recipe, which: Agent) ?*const AgentPin {
        for (r.agents()) |*a| {
            if (a.agent == which) return a;
        }
        return null;
    }
};

/// Whether `text` is a host name as a recipe writes one: labels of lower-case letters, digits
/// and `-`, none empty, none longer than 63 bytes, none starting or ending with `-`, separated
/// by `.`, 253 bytes at most. Every such name is one a computer's lease holds.
pub fn validHost(text: []const u8) bool {
    if (text.len == 0 or text.len > limits.host_len_max) return false;
    var labels = std.mem.splitScalar(u8, text, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > limits.host_label_max) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |b| {
            if (!(std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '-')) return false;
        }
    }
    return true;
}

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

/// `parse` into a recipe the caller holds: a `Recipe` is some 20 KiB.
pub fn parseInto(recipe: *Recipe, source: []const u8, diag: *Diagnostic) Error!void {
    recipe.* = .{};
    diag.* = .{};
    var p: Parser = .{ .src = source, .diag = diag, .recipe = recipe };
    try p.scan();
    try p.run();
    try p.closeAgent();
    p.section = .top;
    if (!p.seen_system) return p.failAt(0, .missing_system, "");
    std.mem.sort(Package, recipe.package_buf[0..recipe.package_count], {}, packageBefore);
    std.mem.sort(AgentPin, recipe.agent_buf[0..recipe.agent_count], {}, agentBefore);
    std.mem.sort(Entry, recipe.allow_buf[0..recipe.allow_count], {}, entryBefore);
    std.mem.sort(Entry, recipe.secret_buf[0..recipe.secret_count], {}, entryBefore);
}

fn packageBefore(_: void, a: Package, b: Package) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn agentBefore(_: void, a: AgentPin, b: AgentPin) bool {
    return @backingInt(a.agent) < @backingInt(b.agent);
}

fn entryBefore(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.text, b.text);
}

const Section = union(enum) {
    top,
    packages,
    agents,
    /// `[agents.<name>]`: the agent's keys follow, one a line.
    agent: Agent,
    computer,
    rules,
    secrets,

    fn name(s: Section) []const u8 {
        return switch (s) {
            .top => "",
            .packages => "packages",
            .agents => "agents",
            .agent => |a| agentSection(a),
            .computer => "computer",
            .rules => "rules",
            .secrets => "secrets",
        };
    }
};

fn agentSection(a: Agent) []const u8 {
    return switch (a) {
        .claude_code => "agents.claude-code",
        .codex => "agents.codex",
    };
}

/// An agent while its keys are read.
const AgentDraft = struct {
    agent: Agent,
    line: u32,
    version: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    sha256_arm64: ?[]const u8 = null,
    sha256_x86_64: ?[]const u8 = null,
};

const List = enum { hosts, secrets };

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    diag: *Diagnostic,
    recipe: *Recipe,
    section: Section = .top,
    seen_system: bool = false,
    seen_packages: bool = false,
    seen_agents: bool = false,
    seen_computer: bool = false,
    seen_rules: bool = false,
    seen_secrets: bool = false,
    seen_allow: bool = false,
    seen_require: bool = false,
    /// The agent of the `[agents.<name>]` table being read.
    open_agent: ?AgentDraft = null,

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
                // A carriage return only ends a line, before its line feed.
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

    /// The byte at the cursor; 0 at the end, which `scan` leaves no text holding.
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

    /// Spaces, comments and ends of lines: what may stand between the entries of a list.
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

    /// After a header or a value: nothing but a comment up to the end of the line.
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

    /// A bare key of letters, digits, `_` and `-`, or one in quotes.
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

    /// A string in `"` or `'`, on one line, of printable ASCII, with no escape.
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

    /// A whole number written in digits alone; null when the value is anything else.
    fn readNumber(p: *Parser) ?u32 {
        const start = p.pos;
        var n: u32 = 0;
        while (p.pos < p.src.len and std.ascii.isDigit(p.src[p.pos])) : (p.pos += 1) {
            if (p.pos - start >= 6) return null;
            n = n * 10 + (p.src[p.pos] - '0');
        }
        if (p.pos == start) return null;
        // `04` is no number in TOML, and `4x` or `4.5` is not a whole one.
        if (p.pos - start > 1 and p.src[start] == '0') return null;
        switch (p.peek()) {
            0, ' ', '\t', '\r', '\n', '#' => return n,
            else => return null,
        }
    }

    /// `key =`, the cursor left on the value.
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
        try p.closeAgent();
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
        if (std.mem.eql(u8, name, "pieces")) return p.fail(.pieces, "pieces");
        if (sub) |agent_name| {
            if (!std.mem.eql(u8, name, "agents")) return p.fail(.unknown_section, name);
            const which = Agent.parse(agent_name) orelse {
                p.section = .agents;
                return p.fail(.unknown_agent, agent_name);
            };
            p.section = .{ .agent = which };
            if (p.recipe.agent(which) != null) return p.fail(.duplicate_section, "");
            p.open_agent = .{ .agent = which, .line = p.line };
        } else {
            const Known = struct { name: []const u8, section: Section, seen: *bool };
            const known = [_]Known{
                .{ .name = "packages", .section = .packages, .seen = &p.seen_packages },
                .{ .name = "agents", .section = .agents, .seen = &p.seen_agents },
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
        }
        try p.endOfLine("");
    }

    fn entry(p: *Parser) Error!void {
        const key = try p.readKeyAndEquals();
        switch (p.section) {
            .top => {
                if (std.mem.eql(u8, key, "pieces")) return p.fail(.pieces, key);
                if (!std.mem.eql(u8, key, "system")) return p.fail(.unknown_key, key);
                if (p.seen_system) return p.fail(.duplicate_key, key);
                const text = try p.readString(key);
                p.recipe.system = catalog.System.parse(text) orelse return p.fail(.unknown_system, key);
                p.seen_system = true;
            },
            .packages => try p.package(key),
            .agents => {
                const which = Agent.parse(key) orelse return p.fail(.unknown_agent, key);
                try p.inlineAgent(which, key);
            },
            .agent => {
                if (p.open_agent) |*draft| try p.agentField(draft, key);
            },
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

    fn package(p: *Parser, name: []const u8) Error!void {
        const version = try p.readString(name);
        const r = p.recipe;
        if (r.package_count == limits.packages_max) return p.fail(.too_many, name);
        const slot = &r.package_buf[r.package_count];
        slot.* = .{ .name = name, .version = version, .line = p.line, .attr_buf = undefined, .attr_len = 0 };
        switch (catalog.resolvePackage(&slot.attr_buf, name, version)) {
            .attr => |attr| slot.attr_len = @intCast(attr.len),
            .problem => |problem| return p.fail(switch (problem) {
                .bad_name => .package_name,
                .bad_version => .package_version,
                .version_shape => .package_version_shape,
                .version_needs_attr => .package_version_needs_attr,
            }, name),
        }
        // Two names of one package, as `node` and `nodejs`, are the package twice.
        for (r.packages()) |*had| {
            if (std.mem.eql(u8, had.attr(), slot.attr())) return p.fail(.duplicate_package, name);
        }
        r.package_count += 1;
    }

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

    /// `["a", "b"]`, over one line or several, a comma after the last entry or not.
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

    // -----------------------------------------------------------------------------------------
    // Agents
    // -----------------------------------------------------------------------------------------

    /// `claude-code = { version = "...", sha256 = "..." }`, on one line.
    fn inlineAgent(p: *Parser, which: Agent, key: []const u8) Error!void {
        if (p.recipe.agent(which) != null) return p.fail(.duplicate_key, key);
        if (p.peek() != '{') return p.fail(.not_a_table, key);
        p.pos += 1;
        // What is wrong inside the table is told of the agent, not of `[agents]`.
        p.section = .{ .agent = which };
        defer p.section = .agents;
        var draft: AgentDraft = .{ .agent = which, .line = p.line };
        p.skipSpace();
        if (p.peek() != '}') {
            while (true) {
                p.skipSpace();
                const field = try p.readKeyAndEquals();
                try p.agentField(&draft, field);
                p.skipSpace();
                if (p.peek() == ',') {
                    p.pos += 1;
                    continue;
                }
                if (p.peek() != '}') return p.fail(.syntax, field);
                break;
            }
        }
        p.pos += 1;
        try p.finishAgent(&draft);
    }

    fn agentField(p: *Parser, draft: *AgentDraft, key: []const u8) Error!void {
        const Field = struct { name: []const u8, slot: *?[]const u8, sha: bool };
        const fields = [_]Field{
            .{ .name = "version", .slot = &draft.version, .sha = false },
            .{ .name = "sha256", .slot = &draft.sha256, .sha = true },
            .{ .name = "sha256_arm64", .slot = &draft.sha256_arm64, .sha = true },
            .{ .name = "sha256_x86_64", .slot = &draft.sha256_x86_64, .sha = true },
        };
        const field: Field = for (fields) |f| {
            if (std.mem.eql(u8, f.name, key)) break f;
        } else return p.fail(.unknown_key, key);
        if (field.slot.* != null) return p.fail(.duplicate_key, key);
        const text = try p.readString(key);
        if (field.sha) {
            if (!catalog.validSha256(text)) return p.fail(.agent_sha256, key);
        } else {
            if (!catalog.validAgentVersion(text)) return p.fail(.agent_version, key);
        }
        field.slot.* = text;
    }

    /// The agent of the table being read, once its last key is.
    fn closeAgent(p: *Parser) Error!void {
        if (p.open_agent) |*draft| {
            p.section = .{ .agent = draft.agent };
            try p.finishAgent(draft);
        }
        p.open_agent = null;
    }

    fn finishAgent(p: *Parser, draft: *const AgentDraft) Error!void {
        const version = draft.version orelse return p.failAt(draft.line, .agent_version_missing, "");
        const per_arch = draft.sha256_arm64 != null or draft.sha256_x86_64 != null;
        if (draft.sha256 != null and per_arch) return p.failAt(draft.line, .agent_sha256_conflict, "");
        if (draft.sha256 == null and !per_arch) return p.failAt(draft.line, .agent_sha256_missing, "");
        const r = p.recipe;
        // An agent is written once, so there is room for each.
        std.debug.assert(r.agent_count < r.agent_buf.len);
        r.agent_buf[r.agent_count] = .{
            .agent = draft.agent,
            .version = version,
            .sha256 = draft.sha256,
            .sha256_arm64 = draft.sha256_arm64,
            .sha256_x86_64 = draft.sha256_x86_64,
            .line = draft.line,
        };
        r.agent_count += 1;
    }
};

/// `text` as a diagnostic holds it: a key's and a string's bytes are printable ASCII already,
/// and one that is long is cut.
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

/// Writes `recipe` in its one canonical form: the sections in a fixed order, each only when it
/// holds something, their entries sorted, sizes in MiB, no comment. Two recipes that ask the
/// same thing are written the same, whatever their spacing, order and comments were, and the
/// text read again is the same recipe. No value needs an escape: none holds a quote or a
/// backslash.
pub fn writeCanonical(recipe: *const Recipe, w: *Writer) Writer.Error!void {
    try w.print("system = \"{s}\"\n", .{recipe.system.name()});
    if (recipe.package_count != 0) {
        try w.writeAll("\n[packages]\n");
        for (recipe.packages()) |*p| {
            try writeKey(w, p.name);
            try w.print(" = \"{s}\"\n", .{p.version});
        }
    }
    if (recipe.agent_count != 0) {
        try w.writeAll("\n[agents]\n");
        for (recipe.agents()) |*a| {
            try w.print("{s} = {{ version = \"{s}\"", .{ a.agent.name(), a.version });
            if (a.sha256) |h| try w.print(", sha256 = \"{s}\"", .{h});
            if (a.sha256_arm64) |h| try w.print(", sha256_arm64 = \"{s}\"", .{h});
            if (a.sha256_x86_64) |h| try w.print(", sha256_x86_64 = \"{s}\"", .{h});
            try w.writeAll(" }\n");
        }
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
