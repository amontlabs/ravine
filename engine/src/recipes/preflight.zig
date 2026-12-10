//! The preflight plan of a recipe (`recipe-format`, `recipe-names-its-needs`): everything the
//! recipe asks, resolved for one architecture and one host, to show before a computer is made.
//!
//! A plan lists each package with the nixpkgs attribute it resolves to, each coding agent with
//! the URL it is fetched from and the SHA-256 its download is held to, the hosts the build
//! reaches, the hosts the computer may reach, the secrets it needs, and its CPUs, memory and
//! disk. Making a plan changes nothing: the rules it shows are switched on when the computer
//! is made.
//!
//! A recipe that cannot be used gives no plan. `plan` fails closed and says every line it
//! cannot use, not the first one alone:
//! - a coding agent with no SHA-256 for the architecture the computer runs on;
//! - a host the computer may not be allowed: this machine itself, a name or an address only a
//!   private network knows, or an address in place of a name;
//! - more CPUs, memory or disk than the host can give.
//!
//! Nothing here reaches the system or allocates.

const std = @import("std");
const catalog = @import("catalog.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");

const Writer = std.Io.Writer;
const Recipe = toml.Recipe;
const Arch = catalog.Arch;
const Agent = catalog.Agent;

/// What a computer gets where its recipe says nothing.
pub const default_cpus: u8 = 4;
pub const default_memory_mib: u64 = 4096;
/// The base system's own disk.
pub const default_disk_mib: u64 = 8 * 1024;

/// What the host can give one computer.
pub const HostBounds = struct {
    cpus: u32,
    memory_mib: u64,
    disk_mib: u64,

    /// No bound: for a plan made where the host is not known yet.
    pub const none: HostBounds = .{ .cpus = std.math.maxInt(u32), .memory_mib = std.math.maxInt(u64), .disk_mib = std.math.maxInt(u64) };
};

/// Why a line of a recipe cannot be used.
pub const Reason = enum {
    agent_checksum_missing,
    host_loopback,
    host_private,
    host_address,
    cpus_exceed_host,
    memory_exceeds_host,
    disk_exceeds_host,

    pub fn text(r: Reason) []const u8 {
        return switch (r) {
            .agent_checksum_missing => "the recipe gives no SHA-256 of this agent's download for the computer's architecture",
            .host_loopback => "this host is the computer itself: a rule allows hosts outside it",
            .host_private => "this is a name or an address of a private network, which a recipe cannot allow",
            .host_address => "this is an address: a rule allows a host by its name",
            .cpus_exceed_host => "this host does not have that many CPUs",
            .memory_exceeds_host => "this host does not have that much memory",
            .disk_exceeds_host => "this host does not have that much free disk",
        };
    }
};

pub const Problem = struct {
    /// The line of the recipe; 0 for a default the recipe does not write.
    line: u32,
    reason: Reason,
    /// The agent, the host or the key the reason is about: a slice of the recipe's source or a
    /// constant.
    subject: []const u8,

    /// `line 14, claude-code: the recipe gives no SHA-256 ...`. What the recipe does not write,
    /// a default the host cannot give, has no line.
    pub fn write(p: *const Problem, w: *Writer) Writer.Error!void {
        if (p.line != 0) try w.print("line {d}, ", .{p.line});
        try w.print("{s}: {s}", .{ p.subject, p.reason.text() });
    }
};

/// Every line of a recipe that cannot be used: there is room for all of them.
pub const Problems = struct {
    buf: [max]Problem = undefined,
    len: usize = 0,

    /// Each host, each agent and each of the three resources can be one problem.
    pub const max = toml.limits.hosts_max + catalog.agent_count + 3;

    pub fn slice(p: *const Problems) []const Problem {
        return p.buf[0..p.len];
    }

    fn add(p: *Problems, problem: Problem) void {
        std.debug.assert(p.len < max);
        p.buf[p.len] = problem;
        p.len += 1;
    }
};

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

/// The four numbers of an IPv4 address written as such; null for any other text.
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

/// Whether `label` is a number as a resolver reads one: digits, or `0x` and hex digits.
fn numeric(label: []const u8) bool {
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

/// The ends of names that only a private network answers for.
const private_suffixes = [_][]const u8{ ".local", ".localdomain", ".internal", ".lan", ".home", ".corp", ".intranet", ".private", ".home.arpa" };

/// Where `host`, a name `toml.validHost` took, is: judged by the name as written, never by
/// what it resolves to.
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
    // `2130706433`, `127.1` and `0x7f.1` are addresses to a resolver, and this machine among
    // them: no public name ends in a number, so each is refused as an address.
    if (numeric(last)) return .address;
    if (std.mem.eql(u8, host, "localhost") or std.mem.endsWith(u8, host, ".localhost")) return .loopback;
    if (last_dot == null) return .private;
    for (private_suffixes) |suffix| {
        if (std.mem.endsWith(u8, host, suffix)) return .private;
    }
    return .public;
}

/// A coding agent as the build fetches it for the plan's architecture.
pub const PlannedAgent = struct {
    agent: Agent,
    version: []const u8,
    /// The checksum its download is held to: 64 hex digits.
    sha256: []const u8,
    line: u32,
    url_buf: [catalog.url_max]u8,
    url_len: u8,

    pub fn url(a: *const PlannedAgent) []const u8 {
        return a.url_buf[0..a.url_len];
    }
};

/// A recipe resolved for one architecture and one host. It holds a pointer to its recipe, which
/// outlives it.
pub const Plan = struct {
    recipe: *const Recipe,
    arch: Arch,
    agent_buf: [catalog.agent_count]PlannedAgent = undefined,
    agent_count: usize = 0,
    /// The hosts the build reaches, and no other.
    build_hosts: nix.BuildHosts,
    cpus: u8,
    memory_mib: u64,
    disk_mib: u64,

    pub fn packages(p: *const Plan) []const toml.Package {
        return p.recipe.packages();
    }

    pub fn agents(p: *const Plan) []const PlannedAgent {
        return p.agent_buf[0..p.agent_count];
    }

    /// The hosts the computer may reach once it is made.
    pub fn allow(p: *const Plan) []const toml.Entry {
        return p.recipe.allow();
    }

    /// The secrets the computer needs.
    pub fn secrets(p: *const Plan) []const toml.Entry {
        return p.recipe.secrets();
    }
};

pub const Error = error{
    /// The recipe cannot be used as it is: `Problems` says each line and why.
    Refused,
};

/// The plan of `recipe` for a computer of `arch` on a host that can give `bounds`. On
/// `Refused`, `problems` holds every line that cannot be used, in the recipe's order of
/// agents, hosts, then resources.
pub fn plan(recipe: *const Recipe, arch: Arch, bounds: HostBounds, problems: *Problems) Error!Plan {
    problems.* = .{};
    var out: Plan = .{
        .recipe = recipe,
        .arch = arch,
        .build_hosts = nix.buildHosts(recipe),
        .cpus = recipe.computer.cpus orelse default_cpus,
        .memory_mib = recipe.computer.memory_mib orelse default_memory_mib,
        .disk_mib = recipe.computer.disk_mib orelse default_disk_mib,
    };
    for (recipe.agents()) |*a| {
        const digest = a.digest(arch) orelse {
            problems.add(.{ .line = a.line, .reason = .agent_checksum_missing, .subject = a.agent.name() });
            continue;
        };
        const slot = &out.agent_buf[out.agent_count];
        slot.* = .{ .agent = a.agent, .version = a.version, .sha256 = digest, .line = a.line, .url_buf = undefined, .url_len = 0 };
        slot.url_len = @intCast(catalog.agentUrl(&slot.url_buf, a.agent, a.version, arch).len);
        out.agent_count += 1;
    }
    for (recipe.allow()) |host| {
        const reason: Reason = switch (classifyHost(host.text)) {
            .public => continue,
            .loopback => .host_loopback,
            .private => .host_private,
            .address => .host_address,
        };
        problems.add(.{ .line = host.line, .reason = reason, .subject = host.text });
    }
    // What the recipe leaves to Ravine's default is held to the host too: a default the host
    // cannot give makes no computer either.
    if (out.cpus > bounds.cpus) problems.add(.{ .line = recipe.computer.cpus_line, .reason = .cpus_exceed_host, .subject = "cpus" });
    if (out.memory_mib > bounds.memory_mib) problems.add(.{ .line = recipe.computer.memory_line, .reason = .memory_exceeds_host, .subject = "memory" });
    if (out.disk_mib > bounds.disk_mib) problems.add(.{ .line = recipe.computer.disk_line, .reason = .disk_exceeds_host, .subject = "disk" });
    if (problems.len != 0) return error.Refused;
    return out;
}

// ---------------------------------------------------------------------------------------------
// A recipe's text checked in one call
// ---------------------------------------------------------------------------------------------

pub const CheckError = error{
    /// The text is not a recipe: `Report.outcome.unreadable` says the line and why.
    Unreadable,
    /// The recipe cannot be used: `Report.outcome.refused` says each line and why.
    Refused,
};

/// A recipe's text read and planned: the plan, or why there is none. It holds the recipe its
/// plan points to, so it stays where it is while its plan is used, and its texts are slices of
/// the source it was checked from.
pub const Report = struct {
    recipe: Recipe = .{},
    outcome: Outcome = .{ .unreadable = .{} },

    pub const Outcome = union(enum) {
        plan: Plan,
        unreadable: toml.Diagnostic,
        refused: Problems,
    };

    /// The plan as text, or why there is none.
    pub fn writeText(r: *const Report, w: *Writer) Writer.Error!void {
        switch (r.outcome) {
            .plan => |*p| try writePlanText(p, w),
            .unreadable => |*diag| {
                try w.writeAll("No computer is made from this recipe:\n  ");
                try diag.write(w);
                try w.writeAll("\n");
            },
            .refused => |*problems| try writeProblemsText(problems, w),
        }
    }

    /// The plan as one line of JSON, or why there is none: `"ok"` says which.
    pub fn writeJson(r: *const Report, w: *Writer) Writer.Error!void {
        switch (r.outcome) {
            .plan => |*p| try writePlanJson(p, w),
            .unreadable => |*diag| try writeDiagnosticJson(diag, w),
            .refused => |*problems| try writeProblemsJson(problems, w),
        }
    }
};

/// Reads `source` and plans it for a computer of `arch` on a host that can give `bounds`,
/// into `report`. The plan it returns is `report`'s own.
pub fn check(report: *Report, source: []const u8, arch: Arch, bounds: HostBounds) CheckError!*const Plan {
    report.* = .{};
    var diag: toml.Diagnostic = .{};
    toml.parseInto(&report.recipe, source, &diag) catch |err| switch (err) {
        error.TooLarge,
        error.Syntax,
        error.UnknownSection,
        error.UnknownKey,
        error.DuplicateKey,
        error.InvalidValue,
        error.MissingSystem,
        error.UnknownSystem,
        error.PiecesNotSupported,
        error.TooMany,
        => {
            report.outcome = .{ .unreadable = diag };
            return error.Unreadable;
        },
    };
    var problems: Problems = .{};
    const made = plan(&report.recipe, arch, bounds, &problems) catch |err| switch (err) {
        error.Refused => {
            report.outcome = .{ .refused = problems };
            return error.Refused;
        },
    };
    report.outcome = .{ .plan = made };
    return &report.outcome.plan;
}

// ---------------------------------------------------------------------------------------------
// The plan as a person reads it
// ---------------------------------------------------------------------------------------------

/// Writes the plan as text for a person to read before they say yes.
pub fn writePlanText(p: *const Plan, w: *Writer) Writer.Error!void {
    try w.print("A computer of {s} on {s}\n", .{ p.recipe.system.name(), p.arch.name() });

    try w.print("\nPackages, built by Nix: {d}\n", .{p.packages().len});
    for (p.packages()) |*pkg| {
        try w.print("  {s} {s}", .{ pkg.name, pkg.version });
        if (!std.mem.eql(u8, pkg.name, pkg.attr())) try w.print(" (nixpkgs {s})", .{pkg.attr()});
        try w.writeAll("\n");
    }

    try w.print("\nCoding agents, fetched from their vendor and held to a SHA-256: {d}\n", .{p.agents().len});
    for (p.agents()) |*a| {
        try w.print("  {s} {s}\n    {s}\n    sha256 {s}\n", .{ a.agent.name(), a.version, a.url(), a.sha256 });
    }

    try w.print("\nHosts the build reaches, in a computer with no secret: {d}\n", .{p.build_hosts.slice().len});
    for (p.build_hosts.slice()) |h| try w.print("  {s}\n", .{h});

    const c = p.recipe.computer;
    try w.writeAll("\nThe computer\n");
    try w.print("  {d} CPUs{s}\n", .{ p.cpus, defaultNote(c.cpus == null) });
    try w.print("  {d} MiB of memory{s}\n", .{ p.memory_mib, defaultNote(c.memory_mib == null) });
    try w.print("  {d} MiB of disk{s}\n", .{ p.disk_mib, defaultNote(c.disk_mib == null) });

    try w.print("\nHosts the computer may reach: {d}\n", .{p.allow().len});
    for (p.allow()) |h| try w.print("  {s}\n", .{h.text});

    try w.print("\nSecrets the computer needs: {d}\n", .{p.secrets().len});
    for (p.secrets()) |s| try w.print("  {s}\n", .{s.text});
}

fn defaultNote(is_default: bool) []const u8 {
    return if (is_default) " (Ravine's default)" else "";
}

/// Writes why a recipe gives no plan: each line that cannot be used.
pub fn writeProblemsText(problems: *const Problems, w: *Writer) Writer.Error!void {
    try w.writeAll("No computer is made from this recipe:\n");
    for (problems.slice()) |*problem| {
        try w.writeAll("  ");
        try problem.write(w);
        try w.writeAll("\n");
    }
}

// ---------------------------------------------------------------------------------------------
// The plan as JSON
// ---------------------------------------------------------------------------------------------

/// Writes the plan as one JSON object on one line, `"ok": true` first.
pub fn writePlanJson(p: *const Plan, w: *Writer) Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(true);
    try jw.objectField("system");
    try jw.write(p.recipe.system.name());
    try jw.objectField("arch");
    try jw.write(p.arch.name());

    try jw.objectField("packages");
    try jw.beginArray();
    for (p.packages()) |*pkg| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(pkg.name);
        try jw.objectField("version");
        try jw.write(pkg.version);
        try jw.objectField("attr");
        try jw.write(pkg.attr());
        try jw.objectField("line");
        try jw.write(pkg.line);
        try jw.endObject();
    }
    try jw.endArray();

    try jw.objectField("agents");
    try jw.beginArray();
    for (p.agents()) |*a| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(a.agent.name());
        try jw.objectField("version");
        try jw.write(a.version);
        try jw.objectField("url");
        try jw.write(a.url());
        try jw.objectField("sha256");
        try jw.write(a.sha256);
        try jw.objectField("line");
        try jw.write(a.line);
        try jw.endObject();
    }
    try jw.endArray();

    try jw.objectField("build_hosts");
    try jw.beginArray();
    for (p.build_hosts.slice()) |h| try jw.write(h);
    try jw.endArray();

    try jw.objectField("computer");
    try jw.beginObject();
    try jw.objectField("cpus");
    try jw.write(p.cpus);
    try jw.objectField("memory_mib");
    try jw.write(p.memory_mib);
    try jw.objectField("disk_mib");
    try jw.write(p.disk_mib);
    try jw.endObject();

    try jw.objectField("allow_hosts");
    try jw.beginArray();
    for (p.allow()) |h| try jw.write(h.text);
    try jw.endArray();

    try jw.objectField("secrets");
    try jw.beginArray();
    for (p.secrets()) |s| try jw.write(s.text);
    try jw.endArray();

    try jw.endObject();
    try w.writeAll("\n");
}

/// Writes why a recipe gives no plan as one JSON object on one line, `"ok": false` first.
pub fn writeProblemsJson(problems: *const Problems, w: *Writer) Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(false);
    try jw.objectField("problems");
    try jw.beginArray();
    for (problems.slice()) |problem| {
        try jw.beginObject();
        try jw.objectField("line");
        try jw.write(problem.line);
        try jw.objectField("reason");
        try jw.write(@tagName(problem.reason));
        try jw.objectField("subject");
        try jw.write(problem.subject);
        try jw.objectField("text");
        try jw.write(problem.reason.text());
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try w.writeAll("\n");
}

/// Writes why a recipe could not be read as one JSON object on one line, in the shape
/// `writeProblemsJson` gives.
pub fn writeDiagnosticJson(diag: *const toml.Diagnostic, w: *Writer) Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(false);
    try jw.objectField("problems");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("line");
    try jw.write(diag.line);
    try jw.objectField("reason");
    try jw.write(@tagName(diag.reason));
    try jw.objectField("section");
    try jw.write(diag.section);
    try jw.objectField("subject");
    try jw.write(diag.key);
    try jw.objectField("text");
    try jw.write(diag.reason.text());
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
    try w.writeAll("\n");
}
