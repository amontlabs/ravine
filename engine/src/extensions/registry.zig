//! The extensions Ravine knows: the ones it ships, read from the files of `extensions/` that the
//! build embeds, and the ones the user imported, each kept as the exact bytes of its manifest.
//!
//! Importing changes nothing (`importing-changes-nothing`): it reads and keeps a manifest, and
//! touches no computer and no policy. What enabling would change on one computer is computed by
//! `planEnable` against that computer's policy and shown before anything changes
//! (`rule-set-shows-grants`); applying the plan is the caller's step, after the user confirms it.
//! A refused import leaves the registry, and its directory on disk, as they were.

const std = @import("std");
const manifest = @import("manifest.zig");

const Manifest = manifest.Manifest;

/// The most extensions a registry holds, shipped and imported together.
pub const max_extensions = 32;

/// The extensions Ravine ships, as the files of `extensions/` in the repository hold them.
pub const shipped = [_]struct { id: []const u8, bytes: []const u8 }{
    .{ .id = "anthropic", .bytes = @embedFile("shipped_anthropic") },
    .{ .id = "openai", .bytes = @embedFile("shipped_openai") },
    .{ .id = "google", .bytes = @embedFile("shipped_google") },
    .{ .id = "github", .bytes = @embedFile("shipped_github") },
    .{ .id = "npm", .bytes = @embedFile("shipped_npm") },
    .{ .id = "pypi", .bytes = @embedFile("shipped_pypi") },
};

pub const Origin = enum { shipped, imported };

pub const Entry = struct {
    manifest: Manifest,
    origin: Origin,
};

pub const Error = manifest.Error || error{
    /// An extension with this id is already in the registry.
    AlreadyImported,
    /// The registry holds `max_extensions` already.
    RegistryFull,
    NotImported,
    /// An extension shipped with Ravine is not removed: it is part of Ravine.
    ShippedWithRavine,
    /// The manifest is not the one whose grants were shown: what was shown is shown again.
    ChangedSinceShown,
};

/// Where imported manifests are kept on disk: one file a manifest, `<id>.json`, in `dir`.
pub const Store = struct {
    io: std.Io,
    dir: std.Io.Dir,
};

pub const Registry = struct {
    gpa: std.mem.Allocator,
    entries: [max_extensions]Entry = undefined,
    len: usize = 0,
    store: ?Store = null,

    pub fn init(gpa: std.mem.Allocator) Registry {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Registry) void {
        for (self.entries[0..self.len]) |*e| e.manifest.deinit();
        self.len = 0;
    }

    pub fn list(self: *const Registry) []const Entry {
        return self.entries[0..self.len];
    }

    pub fn find(self: *const Registry, id: []const u8) ?*const Entry {
        for (self.entries[0..self.len]) |*e| {
            if (std.mem.eql(u8, e.manifest.id, id)) return e;
        }
        return null;
    }

    /// Reads every extension Ravine ships into the registry. Each is refused like any manifest
    /// would be; one refused leaves the registry as it was.
    pub fn loadShipped(self: *Registry) Error!void {
        if (self.len + shipped.len > max_extensions) return error.RegistryFull;
        const start = self.len;
        errdefer self.dropFrom(start);
        for (shipped) |s| {
            var m = try manifest.parseAndValidate(self.gpa, s.bytes, null);
            errdefer m.deinit();
            if (!std.mem.eql(u8, m.id, s.id)) return error.BadId;
            try self.add(m, .shipped);
        }
    }

    /// Reads `bytes` as a manifest and keeps it, enabled nowhere: no computer is made and no
    /// policy changes. With a store, the manifest is written to it before the registry holds it.
    /// A refusal names its error and leaves the registry and its store as they were.
    pub fn importManifest(self: *Registry, bytes: []const u8, diag: ?*manifest.Diagnostic) (Error || StoreError)!*const Entry {
        if (self.len == max_extensions) return error.RegistryFull;
        var m = try manifest.parseAndValidate(self.gpa, bytes, diag);
        errdefer m.deinit();
        if (self.find(m.id) != null) return error.AlreadyImported;
        if (self.store) |s| try save(s, &m);
        try self.add(m, .imported);
        return &self.entries[self.len - 1];
    }

    /// Reads every `<id>.json` of the store into the registry, as imported. One refused file
    /// refuses them all and leaves the registry as it was.
    pub fn loadStore(self: *Registry) (Error || StoreError)!void {
        const s = self.store orelse return;
        const start = self.len;
        errdefer self.dropFrom(start);
        var it = s.dir.iterate();
        while (try it.next(s.io)) |item| {
            switch (item.kind) {
                .file => {},
                else => continue,
            }
            if (!std.mem.endsWith(u8, item.name, ".json")) continue;
            const bytes = s.dir.readFileAlloc(s.io, item.name, self.gpa, .limited(manifest.limits.manifest_bytes + 1)) catch |err| switch (err) {
                error.StreamTooLong => return error.TooLarge,
                else => |e| return e,
            };
            defer self.gpa.free(bytes);
            var m = try manifest.parseAndValidate(self.gpa, bytes, null);
            errdefer m.deinit();
            // A file holds the manifest its name says, so a file renamed by hand is refused.
            if (!std.mem.eql(u8, item.name[0 .. item.name.len - ".json".len], m.id)) return error.BadId;
            if (self.find(m.id) != null) return error.AlreadyImported;
            if (self.len == max_extensions) return error.RegistryFull;
            try self.add(m, .imported);
        }
    }

    /// What enabling the extension would grant, from its manifest alone.
    pub fn inspect(self: *const Registry, id: []const u8) Error!manifest.GrantSummary {
        const e = self.find(id) orelse return error.NotImported;
        return e.manifest.grants();
    }

    /// What enabling the extension on a computer with `policy` would change: the hosts it would
    /// allow and read, and the rules it would add, that the computer does not have yet. `shown`
    /// is the digest of the manifest whose grants the user saw: a manifest changed since is
    /// refused, so what is enabled is what was shown.
    pub fn planEnable(self: *const Registry, gpa: std.mem.Allocator, id: []const u8, shown: [32]u8, policy: Policy) Error!EnablePlan {
        const e = self.find(id) orelse return error.NotImported;
        const m = &e.manifest;
        if (!std.mem.eql(u8, &m.digest, &shown)) return error.ChangedSinceShown;
        var plan: EnablePlan = .{ .arena = std.heap.ArenaAllocator.init(gpa), .id = m.id, .digest = m.digest };
        errdefer plan.deinit();
        const a = plan.arena.allocator();
        plan.hosts_to_allow = try missing(a, m.hosts, policy.hosts);
        plan.hosts_to_read = try missing(a, m.read, policy.read);
        var rules: std.ArrayList(manifest.Rule) = .empty;
        for (m.rules) |r| {
            if (!policy.hasRule(m.id, r.id)) try rules.append(a, r);
        }
        plan.rules_to_add = rules.items;
        return plan;
    }

    /// Removes an imported extension, from the store first. It is the caller's to disable it
    /// first on every computer where it is enabled.
    pub fn remove(self: *Registry, id: []const u8) (Error || StoreError)!void {
        const index = for (self.entries[0..self.len], 0..) |e, i| {
            if (std.mem.eql(u8, e.manifest.id, id)) break i;
        } else return error.NotImported;
        switch (self.entries[index].origin) {
            .shipped => return error.ShippedWithRavine,
            .imported => {},
        }
        if (self.store) |s| try unsave(s, id);
        self.entries[index].manifest.deinit();
        std.mem.copyForwards(Entry, self.entries[index .. self.len - 1], self.entries[index + 1 .. self.len]);
        self.len -= 1;
    }

    fn add(self: *Registry, m: Manifest, origin: Origin) Error!void {
        if (self.len == max_extensions) return error.RegistryFull;
        if (self.find(m.id) != null) return error.AlreadyImported;
        self.entries[self.len] = .{ .manifest = m, .origin = origin };
        self.len += 1;
    }

    fn dropFrom(self: *Registry, start: usize) void {
        for (self.entries[start..self.len]) |*e| e.manifest.deinit();
        self.len = start;
    }
};

pub const StoreError = std.Io.Dir.WriteFileError || std.Io.Dir.RenameError || std.Io.Dir.DeleteFileError ||
    std.Io.Dir.ReadFileAllocError || std.Io.Dir.Iterator.Error;

/// Writes the manifest's exact bytes to `<id>.json`, through a file of its own renamed over it,
/// so the store never holds half a manifest.
fn save(s: Store, m: *const Manifest) StoreError!void {
    var tmp_buf: [file_name_bytes]u8 = undefined;
    var name_buf: [file_name_bytes]u8 = undefined;
    const tmp = fileName(&tmp_buf, m.id, ".json.tmp");
    const name = fileName(&name_buf, m.id, ".json");
    try s.dir.writeFile(s.io, .{ .sub_path = tmp, .data = m.source });
    errdefer s.dir.deleteFile(s.io, tmp) catch |err| switch (err) {
        // The rename already failed and says so. A `.tmp` file left beside the manifests is
        // never read: `loadStore` reads only `.json` files.
        else => {},
    };
    try s.dir.rename(tmp, s.dir, name, s.io);
}

fn unsave(s: Store, id: []const u8) StoreError!void {
    var name_buf: [file_name_bytes]u8 = undefined;
    s.dir.deleteFile(s.io, fileName(&name_buf, id, ".json")) catch |err| switch (err) {
        // Already gone: what remove wants.
        error.FileNotFound => {},
        else => |e| return e,
    };
}

const file_name_bytes = manifest.limits.id_bytes + ".json.tmp".len;

/// `<id><suffix>` in `buf`. An id the manifest accepted is at most `limits.id_bytes`, which
/// `buf` holds with either suffix.
fn fileName(buf: *[file_name_bytes]u8, id: []const u8, comptime suffix: []const u8) []const u8 {
    std.debug.assert(id.len <= manifest.limits.id_bytes);
    @memcpy(buf[0..id.len], id);
    @memcpy(buf[id.len..][0..suffix.len], suffix);
    return buf[0 .. id.len + suffix.len];
}

fn missing(a: std.mem.Allocator, wanted: []const []const u8, have: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (wanted) |w| {
        const present = for (have) |h| {
            if (std.ascii.eqlIgnoreCase(h, w)) break true;
        } else false;
        if (!present) try out.append(a, w);
    }
    return out.items;
}

/// A rule of an extension, by the extension's id and its own.
pub const RuleRef = struct { extension: []const u8, rule: []const u8 };

/// A computer's boundary policy, as far as enabling an extension reads and changes it.
pub const Policy = struct {
    hosts: []const []const u8 = &.{},
    read: []const []const u8 = &.{},
    rules: []const RuleRef = &.{},

    pub fn hasRule(self: Policy, extension: []const u8, rule: []const u8) bool {
        for (self.rules) |r| {
            if (std.mem.eql(u8, r.extension, extension) and std.mem.eql(u8, r.rule, rule)) return true;
        }
        return false;
    }
};

/// What enabling one extension on one computer would change, shown before it changes. Secret
/// templates are not part of it: a template only fills the Add Secret form.
pub const EnablePlan = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    digest: [32]u8,
    hosts_to_allow: []const []const u8 = &.{},
    hosts_to_read: []const []const u8 = &.{},
    rules_to_add: []const manifest.Rule = &.{},

    pub fn deinit(self: *EnablePlan) void {
        self.arena.deinit();
    }

    /// Whether enabling grants nothing the computer cannot do now: then it takes one step and
    /// shows nothing (`rule-set-shows-grants`).
    pub fn grantsNothing(self: *const EnablePlan) bool {
        return self.hosts_to_allow.len == 0 and self.hosts_to_read.len == 0 and self.rules_to_add.len == 0;
    }

    /// The policy once the plan is applied: `policy` with exactly what the plan shows added.
    pub fn applyTo(self: *const EnablePlan, gpa: std.mem.Allocator, policy: Policy) error{OutOfMemory}!OwnedPolicy {
        var out: OwnedPolicy = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer out.deinit();
        const a = out.arena.allocator();
        out.policy.hosts = try std.mem.concat(a, []const u8, &.{ policy.hosts, self.hosts_to_allow });
        out.policy.read = try std.mem.concat(a, []const u8, &.{ policy.read, self.hosts_to_read });
        const rules = try a.alloc(RuleRef, policy.rules.len + self.rules_to_add.len);
        @memcpy(rules[0..policy.rules.len], policy.rules);
        for (self.rules_to_add, rules[policy.rules.len..]) |r, *ref| ref.* = .{ .extension = self.id, .rule = r.id };
        out.policy.rules = rules;
        return out;
    }
};

pub const OwnedPolicy = struct {
    arena: std.heap.ArenaAllocator,
    policy: Policy = .{},

    pub fn deinit(self: *OwnedPolicy) void {
        self.arena.deinit();
    }
};
