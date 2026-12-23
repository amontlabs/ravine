//! The preflight plan of a recipe (`recipe-format-v2`, `recipe-names-its-needs`,
//! `packages-from-outside-nixpkgs`): everything the recipe asks, optionally enriched with its
//! resolved v2 lock, for one architecture and one host, shown before a recipe is added or
//! updated.
//!
//! Making a plan changes nothing: the rules it shows are switched on when a computer is made.
//! A recipe that cannot be used gives no plan; `plan` fails closed and reports every line it
//! cannot use, not the first one alone:
//! - a package with no build or URL for the target architecture;
//! - a host (in `[rules] allow` or a direct package URL) that is loopback, private or an IP address;
//! - more distinct build hosts than the helper's lease can hold (`nix.build_hosts_max`);
//! - more CPUs, memory or disk than the host can give, or a disk no computer can have.
//!
//! Nothing here reaches the system or allocates.

const std = @import("std");
const catalog = @import("catalog.zig");
const toml = @import("toml.zig");
const nix = @import("nix.zig");
const storage = @import("storage");
const Machine = @import("machine.zig").Machine;

const Writer = std.Io.Writer;
const Recipe = toml.Recipe;
const Arch = catalog.Arch;

pub const HostClass = catalog.HostClass;
pub const classifyHost = catalog.classifyHost;

/// What a computer gets where its recipe says nothing.
pub const default_cpus: u8 = 4;
pub const default_memory_mib: u64 = 4096;
/// The base system's own disk.
pub const default_disk_mib: u64 = 8 * 1024;
/// The largest disk a computer starts with: one the store of its checkpoints opens. A recipe may
/// name a larger one (`toml.limits.disk_mib_max`), for one kept before this bound is still read,
/// and is refused before anything is built from it.
pub const disk_mib_max: u64 = storage.chain.disk_blocks_max * storage.image.block_size / (1024 * 1024);

/// The CPUs and the memory of `recipe`'s computers.
pub fn machineOf(recipe: *const Recipe) Machine {
    return .{ .cpus = recipe.computer.cpus orelse default_cpus, .memory_mib = @intCast(recipe.computer.memory_mib orelse default_memory_mib) };
}

/// The least a disk kept for `recipe` holds, in bytes: the size the recipe names. One that names
/// none takes the base system's own, whatever that is.
pub fn diskAsked(recipe: *const Recipe) u64 {
    return (recipe.computer.disk_mib orelse 0) * 1024 * 1024;
}

/// How large the disk of `recipe`'s computers is, in bytes.
pub fn diskBytes(recipe: *const Recipe) u64 {
    return (recipe.computer.disk_mib orelse default_disk_mib) * 1024 * 1024;
}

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
    package_arch_missing,
    host_loopback,
    host_private,
    host_address,
    too_many_build_hosts,
    cpus_exceed_host,
    memory_exceeds_host,
    disk_exceeds_host,
    disk_too_large,

    pub fn text(r: Reason) []const u8 {
        return switch (r) {
            .package_arch_missing => "this package is not offered for the computer's architecture",
            .host_loopback => "this host is the computer itself: a recipe cannot allow or download from loopback",
            .host_private => "this is a name or an address of a private network, which a recipe cannot allow or download from",
            .host_address => "this is an address: a recipe names hosts by DNS name",
            .too_many_build_hosts => "this recipe needs more distinct build hosts than a build computer's lease allows",
            .cpus_exceed_host => "this host does not have that many CPUs",
            .memory_exceeds_host => "this host does not have that much memory",
            .disk_exceeds_host => "this host does not have that much free disk",
            .disk_too_large => std.fmt.comptimePrint("a computer's disk is at most {d}G", .{disk_mib_max / 1024}),
        };
    }
};

pub const Problem = struct {
    /// The line of the recipe; 0 for a bound on the whole recipe.
    line: u32,
    reason: Reason,
    subject: []const u8,

    pub fn write(p: *const Problem, w: *Writer) Writer.Error!void {
        if (p.line != 0) try w.print("line {d}, ", .{p.line});
        try w.print("{s}: {s}", .{ p.subject, p.reason.text() });
    }
};

/// Every line of a recipe that cannot be used: there is room for all of them.
pub const Problems = struct {
    buf: [max]Problem = undefined,
    len: usize = 0,

    pub const max = toml.limits.hosts_max + toml.limits.packages_max + 4;

    pub fn slice(p: *const Problems) []const Problem {
        return p.buf[0..p.len];
    }

    fn add(p: *Problems, problem: Problem) void {
        std.debug.assert(p.len < max);
        p.buf[p.len] = problem;
        p.len += 1;
    }
};

/// A recipe planned for one architecture and one host, optionally with resolved lock facts.
/// Holds pointers to `recipe` (and `resolved`, if given), which outlive it.
pub const Plan = struct {
    recipe: *const Recipe,
    resolved: ?*const nix.Resolved = null,
    arch: Arch,
    /// The hosts the build reaches, with attribution for each.
    build_hosts: nix.BuildHosts,
    cpus: u8,
    memory_mib: u64,
    disk_mib: u64,
    /// The direct packages, by their place, whose checksum nothing vouched for before this plan
    /// (`markFirstSeen`).
    first_seen: std.StaticBitSet(toml.limits.packages_max) = .empty,

    pub fn packages(p: *const Plan) []const toml.Package {
        return p.recipe.packages();
    }

    pub fn allow(p: *const Plan) []const toml.Entry {
        return p.recipe.allow();
    }

    pub fn secrets(p: *const Plan) []const toml.Entry {
        return p.recipe.secrets();
    }

    pub fn unfreeCount(p: *const Plan) usize {
        const res = p.resolved orelse return 0;
        var n: usize = 0;
        for (res.packages) |*lp| {
            if (lp.isUnfree()) n += 1;
        }
        return n;
    }

    pub fn directCount(p: *const Plan) usize {
        return p.recipe.direct_count;
    }

    /// Marks each direct package with a checksum that `previous`, the lock this one takes the
    /// place of, does not hold: it is taken on first use.
    pub fn markFirstSeen(p: *Plan, previous: ?*const nix.Resolved) void {
        const res = p.resolved orelse return;
        for (res.packages, 0..) |*lp, i| {
            const old: ?*const nix.ResolvedPackage = if (previous) |prev| prev.findPackage(lp.name) else null;
            switch (lp.kind) {
                .nixpkgs => {},
                .direct => for (std.enums.values(Arch)) |arch| {
                    const now = lp.directArch(arch) orelse continue;
                    const had = if (old) |o| o.directArch(arch) else null;
                    if (had == null or !std.mem.eql(u8, &had.?.sha256, &now.sha256)) p.first_seen.set(i);
                },
            }
        }
    }

    /// The version of Nix the lock builds with, when it is not the one this Ravine installs.
    pub fn otherNix(p: *const Plan) ?[]const u8 {
        const res = p.resolved orelse return null;
        return if (std.mem.eql(u8, res.nix_version, nix.default_nix_version)) null else res.nix_version;
    }
};

pub const Error = error{
    Refused,
};

fn hostProblem(host: []const u8) ?Reason {
    return switch (classifyHost(host)) {
        .public => null,
        .loopback => .host_loopback,
        .private => .host_private,
        .address => .host_address,
    };
}

/// Plans `recipe` (with optional `resolved` lock) for `arch` on a host with `bounds`.
pub fn plan(recipe: *const Recipe, resolved: ?*const nix.Resolved, arch: Arch, bounds: HostBounds, problems: *Problems) Error!Plan {
    problems.* = .{};
    var out: Plan = .{
        .recipe = recipe,
        .resolved = resolved,
        .arch = arch,
        .build_hosts = .{},
        .cpus = recipe.computer.cpus orelse default_cpus,
        .memory_mib = recipe.computer.memory_mib orelse default_memory_mib,
        .disk_mib = recipe.computer.disk_mib orelse default_disk_mib,
    };

    for (recipe.packages(), 0..) |*rp, i| {
        switch (rp.origin) {
            .url => {
                if (rp.directUrl(arch)) |u| {
                    if (catalog.parseHttpsUrl(u)) |parsed| {
                        if (hostProblem(parsed.host)) |reason| {
                            problems.add(.{ .line = rp.line, .reason = reason, .subject = parsed.host });
                        }
                    }
                } else {
                    problems.add(.{ .line = rp.line, .reason = .package_arch_missing, .subject = rp.name });
                }
            },
            .nixpkgs, .github => {},
        }
        if (resolved) |res| {
            if (i < res.packages.len) {
                const lp = &res.packages[i];
                if (!lp.hasArch(arch)) {
                    // Avoid duplicate missing-arch problem when `.url` already recorded it.
                    if (rp.origin != .url) {
                        problems.add(.{ .line = rp.line, .reason = .package_arch_missing, .subject = rp.name });
                    }
                } else switch (lp.kind) {
                    .nixpkgs => {
                        if (lp.nixpkgsArch(arch)) |na| {
                            for (na.downloads) |dl| {
                                if (catalog.parseHttpsUrl(dl)) |parsed| {
                                    if (hostProblem(parsed.host)) |reason| {
                                        problems.add(.{ .line = rp.line, .reason = reason, .subject = parsed.host });
                                    }
                                }
                            }
                        }
                    },
                    .direct => {
                        if (lp.directArch(arch)) |da| {
                            for (da.hosts) |h| {
                                if (hostProblem(h)) |reason| {
                                    problems.add(.{ .line = rp.line, .reason = reason, .subject = h });
                                }
                            }
                        }
                    },
                }
            }
        }
    }

    out.build_hosts = nix.buildHosts(recipe, resolved, arch) catch blk: {
        problems.add(.{ .line = 0, .reason = .too_many_build_hosts, .subject = "build_hosts" });
        break :blk .{};
    };

    for (recipe.allow()) |host| {
        if (hostProblem(host.text)) |reason| {
            problems.add(.{ .line = host.line, .reason = reason, .subject = host.text });
        }
    }

    // Only what the recipe names is held to the host. A computer without a recipe is asked for with
    // the same defaults on any host, so they refuse no recipe either.
    const asks = &recipe.computer;
    if (asks.cpus) |cpus| if (cpus > bounds.cpus) problems.add(.{ .line = asks.cpus_line, .reason = .cpus_exceed_host, .subject = "cpus" });
    if (asks.memory_mib) |mib| if (mib > bounds.memory_mib) problems.add(.{ .line = asks.memory_line, .reason = .memory_exceeds_host, .subject = "memory" });
    if (asks.disk_mib) |mib| {
        if (mib > disk_mib_max) {
            problems.add(.{ .line = asks.disk_line, .reason = .disk_too_large, .subject = "disk" });
        } else if (mib > bounds.disk_mib) problems.add(.{ .line = asks.disk_line, .reason = .disk_exceeds_host, .subject = "disk" });
    }

    if (problems.len != 0) return error.Refused;
    return out;
}

// ---------------------------------------------------------------------------------------------
// A recipe's text checked in one call
// ---------------------------------------------------------------------------------------------

pub const CheckError = error{
    Unreadable,
    Refused,
};

/// A recipe's text read and planned: the plan, or why there is none.
pub const Report = struct {
    recipe: Recipe = .{},
    outcome: Outcome = .{ .unreadable = .{} },

    pub const Outcome = union(enum) {
        plan: Plan,
        unreadable: toml.Diagnostic,
        refused: Problems,
    };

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

    pub fn writeJson(r: *const Report, w: *Writer) Writer.Error!void {
        switch (r.outcome) {
            .plan => |*p| try writePlanJson(p, w),
            .unreadable => |*diag| try writeDiagnosticJson(diag, w),
            .refused => |*problems| try writeProblemsJson(problems, w),
        }
    }
};

/// Reads `source` and plans it (with optional `resolved` lock) for `arch` and `bounds`.
pub fn check(report: *Report, source: []const u8, resolved: ?*const nix.Resolved, arch: Arch, bounds: HostBounds) CheckError!*const Plan {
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
        error.ModulesNotSupported,
        error.TooMany,
        => {
            report.outcome = .{ .unreadable = diag };
            return error.Unreadable;
        },
    };
    var problems: Problems = .{};
    const made = plan(&report.recipe, resolved, arch, bounds, &problems) catch |err| switch (err) {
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

pub fn writePlanText(p: *const Plan, w: *Writer) Writer.Error!void {
    try w.print("A computer of {s} on {s}", .{ p.recipe.system.name(), p.arch.name() });
    if (p.resolved) |res| {
        try w.print(" (Nix {s})", .{res.nix_version});
    }
    try w.writeAll("\n");

    try w.print("\nPackages: {d}\n", .{p.packages().len});
    for (p.packages(), 0..) |*rp, i| {
        const lp: ?*const nix.ResolvedPackage = if (p.resolved) |res| (if (i < res.packages.len) &res.packages[i] else null) else null;
        try w.print("  {s}", .{rp.name});
        if (lp) |resolved_pkg| {
            try w.print("  {s}", .{resolved_pkg.version});
            if (rp.asks.len != 0) try w.print(" (asks {s})", .{rp.asks});
            switch (resolved_pkg.kind) {
                .nixpkgs => |n| {
                    const commit = &p.resolved.?.nixpkgs[n.nixpkgs_index];
                    try w.print("  nixpkgs @ {s}", .{commit.rev[0..12]});
                    if (n.unfree) try w.writeAll(", UNFREE");
                    if (resolved_pkg.nixpkgsArch(p.arch)) |na| {
                        if (na.prebuilt) {
                            try w.writeAll(", prebuilt");
                        } else {
                            try w.writeAll(", downloads from");
                            for (na.downloads, 0..) |dl, di| {
                                if (di != 0) try w.writeAll(",");
                                if (catalog.parseHttpsUrl(dl)) |parsed| {
                                    try w.print(" {s}", .{parsed.host});
                                } else {
                                    try w.print(" {s}", .{dl});
                                }
                            }
                        }
                    } else {
                        try w.print(", not offered for {s}", .{p.arch.name()});
                    }
                    try w.writeAll("\n");
                },
                .direct => {
                    switch (rp.origin) {
                        .github => |g| try w.print("  github:{s}", .{g.repo}),
                        .url => try w.writeAll("  direct url"),
                        .nixpkgs => {},
                    }
                    if (p.first_seen.isSet(i)) try w.writeAll(", checksum first seen now");
                    try w.writeAll("\n");
                    if (resolved_pkg.directArch(p.arch)) |da| {
                        try w.print("    {s}\n    sha256 {s}\n", .{ da.url, &da.sha256 });
                    }
                },
            }
        } else {
            switch (rp.origin) {
                .nixpkgs => |n| {
                    try w.print("  {s}  nixpkgs", .{rp.asks});
                    if (n.rev) |rev| try w.print(" @ {s}", .{rev[0..12]});
                    try w.writeAll(" (unresolved)\n");
                },
                .github => |g| try w.print("  {s}  github:{s} (unresolved)\n", .{ rp.asks, g.repo }),
                .url => {
                    if (rp.asks.len != 0) try w.print("  {s}", .{rp.asks});
                    if (rp.directUrl(p.arch)) |u| {
                        try w.print("  {s} (unresolved)\n", .{u});
                    } else {
                        try w.writeAll("  direct url (unresolved)\n");
                    }
                },
            }
        }
    }

    try w.print("\nHosts the build reaches, in a computer with no secret: {d}\n", .{p.build_hosts.slice().len});
    for (p.build_hosts.slice()) |host| {
        try w.print("  {s} (", .{host});
        var first = true;
        for (p.build_hosts.entries()) |e| {
            if (!std.mem.eql(u8, e.host, host)) continue;
            if (!first) try w.writeAll(", ");
            try w.writeAll(e.asked_by);
            first = false;
        }
        try w.writeAll(")\n");
    }

    const unfree_n = p.unfreeCount();
    const first_n = p.first_seen.count();
    if (unfree_n != 0 or first_n != 0 or p.otherNix() != null) {
        try w.writeAll("\nRead before you say yes\n");
        if (unfree_n != 0) {
            try w.print("  {d} unfree package{s} under vendor licence:", .{ unfree_n, if (unfree_n == 1) "" else "s" });
            if (p.resolved) |res| {
                var first = true;
                for (res.packages) |*lp| {
                    if (!lp.isUnfree()) continue;
                    try w.print("{s} {s}", .{ if (first) "" else ",", lp.name });
                    first = false;
                }
            }
            try w.writeAll("\n");
        }
        if (first_n != 0) {
            try w.print("  {d} direct package checksum{s} seen for the first time now.\n", .{ first_n, if (first_n == 1) "" else "s" });
        }
        if (p.otherNix()) |version| {
            try w.print("  The lock builds with Nix {s}, not {s}, the version this Ravine installs.\n", .{ version, nix.default_nix_version });
        }
    }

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

pub fn writePlanJson(p: *const Plan, w: *Writer) Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(true);
    try jw.objectField("system");
    try jw.write(p.recipe.system.name());
    try jw.objectField("arch");
    try jw.write(p.arch.name());
    if (p.resolved) |res| {
        try jw.objectField("nix_version");
        try jw.write(res.nix_version);
    }

    try jw.objectField("packages");
    try jw.beginArray();
    for (p.packages(), 0..) |*rp, i| {
        const lp: ?*const nix.ResolvedPackage = if (p.resolved) |res| (if (i < res.packages.len) &res.packages[i] else null) else null;
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(rp.name);
        try jw.objectField("origin");
        try jw.write(switch (rp.origin) {
            .nixpkgs => "nixpkgs",
            .github => "github",
            .url => "url",
        });
        try jw.objectField("asks");
        try jw.write(rp.asks);
        if (lp) |resolved_pkg| {
            try jw.objectField("version");
            try jw.write(resolved_pkg.version);
            switch (resolved_pkg.kind) {
                .nixpkgs => |n| {
                    const commit = &p.resolved.?.nixpkgs[n.nixpkgs_index];
                    try jw.objectField("nixpkgs_rev");
                    try jw.write(@as([]const u8, &commit.rev));
                    try jw.objectField("licence");
                    try jw.write(if (n.unfree) "unfree" else "free");
                    if (resolved_pkg.nixpkgsArch(p.arch)) |na| {
                        try jw.objectField("prebuilt");
                        try jw.write(na.prebuilt);
                    }
                },
                .direct => {
                    if (resolved_pkg.directArch(p.arch)) |da| {
                        try jw.objectField("url");
                        try jw.write(da.url);
                        try jw.objectField("sha256");
                        try jw.write(@as([]const u8, &da.sha256));
                    }
                },
            }
        }
        try jw.objectField("line");
        try jw.write(rp.line);
        try jw.endObject();
    }
    try jw.endArray();

    try jw.objectField("build_hosts");
    try jw.beginArray();
    for (p.build_hosts.slice()) |h| try jw.write(h);
    try jw.endArray();

    try jw.objectField("build_host_sources");
    try jw.beginArray();
    for (p.build_hosts.entries()) |e| {
        try jw.beginObject();
        try jw.objectField("host");
        try jw.write(e.host);
        try jw.objectField("asked_by");
        try jw.write(e.asked_by);
        try jw.endObject();
    }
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
