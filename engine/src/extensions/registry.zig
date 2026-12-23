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

/// A file beside a shipped manifest that the manifest names: a reading map (`.rvn`) or a panel
/// (`.json`), as `extensions/<id>/<name>` holds it. The build embeds the one file in the
/// repository: the decoders read the same bytes (`decoders.rmap.providers`).
pub const File = struct { name: []const u8, bytes: []const u8 };

pub const Shipped = struct {
    id: []const u8,
    bytes: []const u8,
    files: []const File = &.{},
};

/// The extensions Ravine ships, as the files of `extensions/` in the repository hold them.
pub const shipped = [_]Shipped{
    .{ .id = "anthropic", .bytes = @embedFile("shipped_anthropic"), .files = &.{
        .{ .name = "messages.rvn", .bytes = @embedFile("map_anthropic_messages") },
        .{ .name = "traffic.json", .bytes = @embedFile("panel_anthropic_traffic") },
    } },
    .{ .id = "openai", .bytes = @embedFile("shipped_openai"), .files = &.{
        .{ .name = "responses.rvn", .bytes = @embedFile("map_openai_responses") },
        .{ .name = "chat.rvn", .bytes = @embedFile("map_openai_chat") },
        .{ .name = "responses-traffic.json", .bytes = @embedFile("panel_openai_responses_traffic") },
        .{ .name = "chat-traffic.json", .bytes = @embedFile("panel_openai_chat_traffic") },
    } },
    .{ .id = "google", .bytes = @embedFile("shipped_google"), .files = &.{
        .{ .name = "gemini.rvn", .bytes = @embedFile("map_gemini") },
        .{ .name = "traffic.json", .bytes = @embedFile("panel_google_traffic") },
    } },
    .{ .id = "github", .bytes = @embedFile("shipped_github") },
    .{ .id = "npm", .bytes = @embedFile("shipped_npm") },
    .{ .id = "pypi", .bytes = @embedFile("shipped_pypi") },
    .{ .id = "local-model", .bytes = @embedFile("shipped_local_model") },
};

/// The bytes of the file `name` beside the shipped manifest of `id`, or null when it ships none.
pub fn shippedFile(id: []const u8, name: []const u8) ?[]const u8 {
    for (shipped) |s| {
        if (!std.mem.eql(u8, s.id, id)) continue;
        for (s.files) |f| {
            if (std.mem.eql(u8, f.name, name)) return f.bytes;
        }
    }
    return null;
}

pub const Origin = enum { shipped, imported };

/// Whether `id` is the id of an extension Ravine ships, whether or not the registry read it.
pub fn isShippedId(id: []const u8) bool {
    for (shipped) |s| {
        if (std.mem.eql(u8, s.id, id)) return true;
    }
    return false;
}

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
    /// An extension shipped with Ravine is not removed, and its id is never another's: it is
    /// part of Ravine.
    ShippedWithRavine,
    /// The manifest is not the one whose grants were shown: what was shown is shown again.
    ChangedSinceShown,
    /// The import's file is in the store, and could neither be synced into its directory nor
    /// taken back out: the registry holds it too, as the store does.
    ImportedWithoutSync,
    /// The removed extension's file is gone from the store but its directory was not synced:
    /// the registry no longer holds it either, as the store does not.
    RemovedWithoutSync,
};

/// Where imported manifests are kept on disk: one file a manifest, `<id>.json`, in `dir`.
pub const Store = struct {
    io: std.Io,
    dir: std.Io.Dir,
    /// How the store's directory is synced: `syncDir`, or a test's stand-in that fails.
    sync_dir: *const fn (Store) StoreError!void = syncDir,
    /// The random part of an import's temporary file name, given by a test that names the file;
    /// null takes a random one each time.
    nonce: ?[8]u8 = null,
};

/// A store in a directory of the disk, `path`, read and written through an `Io` of its own: the
/// engine's `<data>/extensions/`. The directory is made, private, when it is not there.
pub const DiskStore = struct {
    threaded: std.Io.Threaded = .init_single_threaded,
    dir: ?std.Io.Dir = null,

    pub const OpenError = std.Io.Dir.CreateDirError || std.Io.Dir.OpenError;

    pub fn open(self: *DiskStore, gpa: std.mem.Allocator, path: []const u8) OpenError!void {
        self.threaded = .init_single_threaded;
        self.threaded.allocator = gpa;
        const io = self.threaded.io();
        std.Io.Dir.cwd().createDir(io, path, std.Io.File.Permissions.fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        };
        self.dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    }

    /// The store a registry reads and writes, once the directory is open.
    pub fn store(self: *DiskStore) ?Store {
        const dir = self.dir orelse return null;
        return .{ .io = self.threaded.io(), .dir = dir };
    }

    pub fn close(self: *DiskStore) void {
        if (self.dir) |d| d.close(self.threaded.io());
        self.dir = null;
    }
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
        var held = false;
        errdefer if (!held) m.deinit();
        if (isShippedId(m.id)) return error.ShippedWithRavine;
        if (self.find(m.id) != null) return error.AlreadyImported;
        try manifest.checkInstallable(&m, diag);
        if (self.store) |s| save(s, &m) catch |err| switch (err) {
            // The file stayed in the store, so the registry holds the manifest too.
            error.ImportedWithoutSync => {
                try self.add(m, .imported);
                held = true;
                return error.ImportedWithoutSync;
            },
            else => |e| return e,
        };
        try self.add(m, .imported);
        held = true;
        return &self.entries[self.len - 1];
    }

    /// Reads every `<id>.json` of the store into the registry, as imported. One refused file
    /// refuses them all and leaves the registry as it was. A file whose id Ravine ships, imported
    /// before it did, is passed over: the one Ravine ships is there in its place.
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
            var m = try manifest.parseKept(self.gpa, bytes);
            errdefer m.deinit();
            // A file holds the manifest its name says, so a file renamed by hand is refused.
            if (!std.mem.eql(u8, item.name[0 .. item.name.len - ".json".len], m.id)) return error.BadId;
            if (isShippedId(m.id)) {
                m.deinit();
                continue;
            }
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
    /// allow and read, and the rules it would add, that the computer does not have yet, the
    /// services of your Mac it asks to reach and the
    /// computer's rules of an earlier version of this extension that its rules of the same id
    /// replace. `shown` is the digest of the manifest whose grants the user saw
    /// (`GrantSummary.digest`): a manifest changed since is refused, so what is enabled is what
    /// was shown. The plan holds copies of everything it names, so it outlives the extension.
    pub fn planEnable(self: *const Registry, gpa: std.mem.Allocator, id: []const u8, shown: [32]u8, policy: Policy) Error!EnablePlan {
        const e = self.find(id) orelse return error.NotImported;
        const m = &e.manifest;
        if (!std.mem.eql(u8, &m.digest, &shown)) return error.ChangedSinceShown;
        var plan: EnablePlan = .{ .arena = std.heap.ArenaAllocator.init(gpa), .id = "", .digest = m.digest };
        errdefer plan.deinit();
        const a = plan.arena.allocator();
        plan.id = try a.dupe(u8, m.id);
        plan.hosts_to_allow = try missing(a, m.hosts, policy.hosts);
        plan.hosts_to_read = try missing(a, m.read, policy.read);
        var services: std.ArrayList(manifest.Service) = .empty;
        for (m.services) |svc| {
            const granted = std.mem.findScalar(u16, policy.services, svc.port) != null;
            if (!granted) try services.append(a, try copyService(a, svc));
        }
        plan.services_to_reach = services.items;
        var rules: std.ArrayList(manifest.Rule) = .empty;
        for (m.rules) |r| {
            if (!policy.hasRule(m.id, r.id, r.digest)) try rules.append(a, try copyRule(a, r));
        }
        plan.rules_to_add = rules.items;
        var replaced: std.ArrayList(RuleRef) = .empty;
        for (policy.rules) |old| {
            if (!std.mem.eql(u8, old.extension, m.id)) continue;
            const kept = for (m.rules) |r| {
                if (std.mem.eql(u8, r.id, old.rule) and std.mem.eql(u8, &r.digest, &old.digest)) break true;
            } else false;
            const same_id = for (m.rules) |r| {
                if (std.mem.eql(u8, r.id, old.rule)) break true;
            } else false;
            if (same_id and !kept) try replaced.append(a, try copyRef(a, old));
        }
        plan.rules_replaced = replaced.items;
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
        if (self.store) |s| unsave(s, id) catch |err| switch (err) {
            // The file is gone, so the registry lets the extension go too.
            error.RemovedWithoutSync => {
                self.drop(index);
                return error.RemovedWithoutSync;
            },
            else => |e| return e,
        };
        self.drop(index);
    }

    fn drop(self: *Registry, index: usize) void {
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

pub const StoreError = std.Io.Dir.WriteFileError || std.Io.Dir.RenamePreserveError || std.Io.Dir.DeleteFileError ||
    std.Io.Dir.ReadFileAllocError || std.Io.Dir.Iterator.Error || std.Io.File.SyncError;

/// Writes the manifest's exact bytes to `<id>.json` through a file of its own, created new under
/// a random name, synced, then given the name `<id>.json` only if nothing has it, in one step;
/// and syncs the directory after. A crash leaves no `<id>.json` or a whole one, never an empty or
/// a cut one, and nothing already named `<id>.json` (a file the registry does not hold, or a
/// link, even to nothing) is ever written over or followed: the import is refused.
fn save(s: Store, m: *const Manifest) (Error || StoreError)!void {
    var tmp_buf: [tmp_name_bytes]u8 = undefined;
    var name_buf: [file_name_bytes]u8 = undefined;
    const tmp = tmpName(&tmp_buf, s, m.id);
    const name = fileName(&name_buf, m.id, ".json");
    {
        const file = s.dir.createFile(s.io, tmp, .{ .exclusive = true }) catch |err| switch (err) {
            // A store that cannot be written to may still hold a file or a link of the id:
            // that import is refused as one already made, as a store that can be written to
            // refuses it.
            error.AccessDenied => {
                if (s.dir.statFile(s.io, name, .{ .follow_symlinks = false })) |_| {
                    return error.AlreadyImported;
                } else |stat_err| switch (stat_err) {
                    else => return err,
                }
            },
            else => |e| return e,
        };
        defer file.close(s.io);
        errdefer s.dir.deleteFile(s.io, tmp) catch |err| switch (err) {
            // Writing already failed and says so. A `.tmp` file left beside the manifests is
            // never read: `loadStore` reads only `.json` files.
            else => {},
        };
        try file.writeStreamingAll(s.io, m.source);
        try file.sync(s.io);
    }
    // The temporary name is the import's until the file takes its own name; after, another
    // writer may hold it, and it is never removed.
    var tmp_owned = true;
    errdefer if (tmp_owned) s.dir.deleteFile(s.io, tmp) catch |err| switch (err) {
        // Naming the file already failed and says so; see above.
        else => {},
    };
    s.dir.renamePreserve(tmp, s.dir, name, s.io) catch |err| switch (err) {
        error.PathAlreadyExists => return error.AlreadyImported,
        else => |e| return e,
    };
    tmp_owned = false;
    s.sync_dir(s) catch |sync_err| {
        // The rename may not survive a crash, and the import is refused: the file is taken
        // back out, so the store holds what the registry holds.
        s.dir.deleteFile(s.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return error.ImportedWithoutSync,
        };
        s.sync_dir(s) catch |err| switch (err) {
            // Should the removal not survive a crash either, the file comes back as an import
            // `loadStore` reads whole, and the registry read from the store again holds it.
            else => {},
        };
        return sync_err;
    };
}

/// Syncs the store's directory, so a rename or a removal in it survives a crash.
fn syncDir(s: Store) StoreError!void {
    const dir = try s.dir.openFile(s.io, ".", .{});
    defer dir.close(s.io);
    try dir.sync(s.io);
}

fn unsave(s: Store, id: []const u8) (Error || StoreError)!void {
    var name_buf: [file_name_bytes]u8 = undefined;
    s.dir.deleteFile(s.io, fileName(&name_buf, id, ".json")) catch |err| switch (err) {
        // Already gone: what remove wants.
        error.FileNotFound => {},
        else => |e| return e,
    };
    s.sync_dir(s) catch |err| switch (err) {
        else => return error.RemovedWithoutSync,
    };
}

const file_name_bytes = manifest.limits.id_bytes + ".json".len;
const tmp_name_bytes = manifest.limits.id_bytes + ".0123456789abcdef.json.tmp".len;

/// `<id>.<16 random hex digits>.json.tmp` in `buf`: a name no other import of the same id picks.
fn tmpName(buf: *[tmp_name_bytes]u8, s: Store, id: []const u8) []const u8 {
    std.debug.assert(id.len <= manifest.limits.id_bytes);
    var nonce: [8]u8 = undefined;
    if (s.nonce) |given| nonce = given else s.io.random(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    var len: usize = 0;
    for ([_][]const u8{ id, ".", &hex, ".json.tmp" }) |part| {
        @memcpy(buf[len..][0..part.len], part);
        len += part.len;
    }
    return buf[0..len];
}

/// `<id><suffix>` in `buf`. An id the manifest accepted is at most `limits.id_bytes`, which
/// `buf` holds with either suffix.
fn fileName(buf: *[file_name_bytes]u8, id: []const u8, comptime suffix: []const u8) []const u8 {
    std.debug.assert(id.len <= manifest.limits.id_bytes);
    @memcpy(buf[0..id.len], id);
    @memcpy(buf[id.len..][0..suffix.len], suffix);
    return buf[0 .. id.len + suffix.len];
}

/// The hosts of `wanted` not in `have`, copied into `a`.
fn missing(a: std.mem.Allocator, wanted: []const []const u8, have: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (wanted) |w| {
        const present = for (have) |h| {
            if (std.ascii.eqlIgnoreCase(h, w)) break true;
        } else false;
        if (!present) try out.append(a, try a.dupe(u8, w));
    }
    return out.items;
}

fn copyService(a: std.mem.Allocator, svc: manifest.Service) error{OutOfMemory}!manifest.Service {
    return .{ .id = try a.dupe(u8, svc.id), .name = try a.dupe(u8, svc.name), .port = svc.port };
}

fn copyField(a: std.mem.Allocator, f: manifest.Field) error{OutOfMemory}!manifest.Field {
    const values = try a.alloc([]const u8, f.values.len);
    for (f.values, values) |v, *out| out.* = try a.dupe(u8, v);
    return .{ .key = try a.dupe(u8, f.key), .op = f.op, .values = values };
}

fn copyRule(a: std.mem.Allocator, r: manifest.Rule) error{OutOfMemory}!manifest.Rule {
    return .{
        .id = try a.dupe(u8, r.id),
        .host = try a.dupe(u8, r.host),
        .fact = try a.dupe(u8, r.fact),
        .match = switch (r.match) {
            .any => .any,
            .versioned_prefix => |p| .{ .versioned_prefix = try a.dupe(u8, p) },
            .equals => |e| .{ .equals = try a.dupe(u8, e) },
        },
        .action = r.action,
        .ask = if (r.ask) |ask| try a.dupe(u8, ask) else null,
        .digest = r.digest,
        .service = r.service,
        .method = try a.dupe(u8, r.method),
        .path = try a.dupe(u8, r.path),
        .field = if (r.field) |f| try copyField(a, f) else null,
    };
}

fn copyRef(a: std.mem.Allocator, r: RuleRef) error{OutOfMemory}!RuleRef {
    return .{ .extension = try a.dupe(u8, r.extension), .rule = try a.dupe(u8, r.rule), .action = r.action, .digest = r.digest };
}

fn copyAll(a: std.mem.Allocator, lists: []const []const []const u8) error{OutOfMemory}![]const []const u8 {
    var n: usize = 0;
    for (lists) |l| n += l.len;
    const out = try a.alloc([]const u8, n);
    var i: usize = 0;
    for (lists) |l| for (l) |item| {
        out[i] = try a.dupe(u8, item);
        i += 1;
    };
    return out;
}

/// A rule of an extension on a computer: the extension's id, the rule's own, what it does and
/// the digest of the version of it that was enabled (`Rule.digest`).
pub const RuleRef = struct {
    extension: []const u8,
    rule: []const u8,
    action: manifest.Action,
    digest: [32]u8,
};

/// A computer's boundary policy, as far as enabling an extension reads and changes it.
pub const Policy = struct {
    hosts: []const []const u8 = &.{},
    read: []const []const u8 = &.{},
    rules: []const RuleRef = &.{},
    /// The ports of your Mac the computer may already reach (`ComputerRow.services`).
    services: []const u16 = &.{},

    /// Whether this exact version of the rule is on the computer: the same id with another
    /// digest is another rule.
    pub fn hasRule(self: Policy, extension: []const u8, rule: []const u8, digest: [32]u8) bool {
        for (self.rules) |r| {
            if (std.mem.eql(u8, r.extension, extension) and std.mem.eql(u8, r.rule, rule) and std.mem.eql(u8, &r.digest, &digest)) return true;
        }
        return false;
    }
};

/// What enabling one extension on one computer would change, shown before it changes. Secret
/// templates are not part of it: a template only fills the Add Secret form. It holds copies of
/// everything it names, in its own memory.
pub const EnablePlan = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    digest: [32]u8,
    hosts_to_allow: []const []const u8 = &.{},
    hosts_to_read: []const []const u8 = &.{},
    rules_to_add: []const manifest.Rule = &.{},
    /// The services of your Mac the extension asks to reach that the computer may not reach yet.
    /// They are shown and never granted: enabling installs rules only, and the grant is a call of
    /// its own (`grant-needs-a-fact-or-you`).
    services_to_reach: []const manifest.Service = &.{},
    /// The computer's rules of an earlier version of this extension that rules of the same id
    /// in `rules_to_add` replace.
    rules_replaced: []const RuleRef = &.{},

    pub fn deinit(self: *EnablePlan) void {
        self.arena.deinit();
    }

    /// Whether enabling grants nothing the computer cannot do now: then it takes one step and
    /// shows nothing (`rule-set-shows-grants`). A host allowed or read grants, and so does a
    /// rule that allows. A rule that holds or denies only takes away, but replacing one takes
    /// its hold or deny away, which grants.
    pub fn grantsNothing(self: *const EnablePlan) bool {
        if (self.hosts_to_allow.len > 0 or self.hosts_to_read.len > 0) return false;
        for (self.rules_to_add) |r| switch (r.action) {
            .allow => return false,
            .hold, .deny => {},
        };
        for (self.rules_replaced) |r| switch (r.action) {
            .hold, .deny => return false,
            .allow => {},
        };
        return true;
    }

    /// The policy once the plan is applied: `policy` with exactly what the plan shows added and
    /// the rules it replaces taken out. It holds copies of everything, in its own memory.
    pub fn applyTo(self: *const EnablePlan, gpa: std.mem.Allocator, policy: Policy) error{OutOfMemory}!OwnedPolicy {
        var out: OwnedPolicy = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer out.deinit();
        const a = out.arena.allocator();
        out.policy.hosts = try copyAll(a, &.{ policy.hosts, self.hosts_to_allow });
        out.policy.read = try copyAll(a, &.{ policy.read, self.hosts_to_read });
        var rules: std.ArrayList(RuleRef) = .empty;
        for (policy.rules) |r| {
            const replaced = for (self.rules_replaced) |old| {
                if (std.mem.eql(u8, old.extension, r.extension) and std.mem.eql(u8, old.rule, r.rule) and std.mem.eql(u8, &old.digest, &r.digest)) break true;
            } else false;
            if (!replaced) try rules.append(a, try copyRef(a, r));
        }
        for (self.rules_to_add) |r| {
            try rules.append(a, .{ .extension = try a.dupe(u8, self.id), .rule = try a.dupe(u8, r.id), .action = r.action, .digest = r.digest });
        }
        out.policy.rules = rules.items;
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
