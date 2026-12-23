//! The manifest of a data-only extension (`declarative-extensions-need-no-computer`): its
//! presets (hosts, the hosts read by default, secret templates and the services of your Mac it
//! asks to reach), its rules, its decoders and its panels, read from plain JSON and refused whole
//! when any part of it is wrong.
//!
//! The extensions Ravine ships use the same manifest as any other
//! (`shipped-extensions-use-the-manifest`, `shipped-as-readable-files`). Reading one makes no
//! computer and changes no policy: `grants` states everything enabling it would grant, before
//! anything is enabled (`importing-changes-nothing`, `rule-set-shows-grants`).
//!
//! Every list and every text has a fixed limit (`limits`), so a manifest of at most
//! `limits.manifest_bytes` takes a bounded amount of memory to read, whatever its bytes.

const std = @import("std");
const writeObjectFields = @import("panels").writeObjectFields;

/// The only version of the manifest this build reads.
pub const version: i64 = 1;

pub const limits = struct {
    /// The largest manifest read, in bytes.
    pub const manifest_bytes = 64 * 1024;
    pub const id_bytes = 64;
    pub const name_bytes = 80;
    pub const about_bytes = 200;
    pub const hosts = 32;
    pub const secrets = 8;
    pub const secret_hosts = 8;
    pub const places = 8;
    pub const place_bytes = 72;
    /// The hosts to allow, hosts to read and rules a computer takes from one extension, all together
    /// (`core.limits.extension_items`).
    pub const installed = 32;
    /// The longest variable the engine attaches a secret under (`api.EnvVar`).
    pub const env_var_bytes = 63;
    pub const prefix_bytes = 32;
    pub const rules = 64;
    /// The services of your Mac a manifest may name (`api.services_max`).
    pub const services = 8;
    /// The lowest port of your Mac a service may be on: below it, only a privileged program
    /// listens (`core.input.service_port_min`).
    pub const port_min = 1024;
    pub const port_max = 65535;
    /// The longest method and path prefix of a rule (`api.RuleMethod`, `api.RulePath`).
    pub const method_bytes = 16;
    pub const path_bytes = 256;
    /// How many values a field match names, and the longest key or value
    /// (`api.field_values_max`, `api.FieldKey`).
    pub const field_values = 8;
    pub const field_bytes = 64;
    pub const ask_bytes = 200;
    pub const fact_bytes = 64;
    /// The longest kind of a tool a rule names (`api.ToolKind`).
    pub const match_bytes = 64;
    /// The longest one of a manifest already in the store.
    const match_bytes_kept = 128;
    pub const decoders = 16;
    pub const panels = 16;
    pub const file_bytes = 64;
    /// How deep a panel written in the manifest may nest its objects and arrays.
    pub const panel_depth = 8;
    /// How deep a whole manifest may nest its objects and arrays: its own levels and a panel's.
    pub const depth = panel_depth + 4;
    /// How many values a manifest may hold, counted as its `,` and its `[` and `{`: what its
    /// lists hold at their limits, with room for its panels' layouts.
    pub const values = 4096;
};

/// Why a manifest was refused. Every refusal leaves whatever read it as it was.
pub const Error = error{
    OutOfMemory,
    /// Larger than `limits.manifest_bytes`.
    TooLarge,
    /// Not JSON, or JSON with something after its value.
    NotJson,
    /// An object that names one key twice.
    DuplicateKey,
    /// A key this version of the manifest does not have.
    UnknownField,
    MissingField,
    /// A value of the wrong JSON type.
    WrongType,
    /// `v` is not 1.
    BadVersion,
    /// `kind` is not `declarative`: an extension with a computer is not read by this build.
    UnsupportedKind,
    /// An id, a template name or a rule id outside `[a-z0-9-]`.
    BadId,
    /// A text that is empty, too long, not UTF-8, or holds a control or an invisible character.
    BadText,
    /// A host that is not a public DNS name: an address, a single label, a wildcard, upper case,
    /// or a name of a private or reserved zone.
    BadHost,
    /// A port outside 1024 to 65535.
    BadPort,
    /// A rule on a service that the manifest does not name in `presets.services`.
    ServiceNotListed,
    /// A host read by default, one a secret goes to, or one a rule applies to, that the manifest
    /// does not allow.
    HostNotListed,
    BadEnvVar,
    /// A secret's place outside those the boundary swaps a secret into.
    BadPlace,
    BadPrefix,
    /// A rule's action outside `allow`, `hold` and `deny`.
    BadAction,
    /// A held rule with no question, or a question on a rule that does not hold.
    BadAsk,
    BadRule,
    /// A decoder or panel file that is not a plain file name beside the manifest.
    BadPath,
    BadPanel,
    /// A tool this build does not offer: a data-only extension runs no program, so it uses none.
    UnknownTool,
    /// A list longer than its limit, or a panel nested deeper than its limit.
    TooMany,
    /// A list that names one entry twice.
    DuplicateEntry,
};

/// Where a manifest was refused, as a path into it, such as `presets.hosts[2]`.
pub const Diagnostic = struct {
    buf: [96]u8 = undefined,
    len: usize = 0,

    pub fn field(self: *const Diagnostic) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Action = enum { allow, hold, deny };

/// What part of a fact a rule matches beyond its host and its fact.
pub const Match = union(enum) {
    /// Any item of the fact.
    any,
    /// An item whose kind begins with this text, such as `web_search_` for `web_search_20250305`.
    versioned_prefix: []const u8,
    /// An item whose kind is exactly this text.
    equals: []const u8,
};

/// A service of your Mac an extension asks to reach: a port of `127.0.0.1` and the name it is
/// shown by. Enabling the extension never grants it; the grant is a call of its own.
pub const Service = struct {
    id: []const u8,
    name: []const u8,
    port: u16,
};

/// How a field match compares a body's field with each of its values.
pub const FieldOp = enum { equals, prefix, suffix };

/// A top-level field of a request's JSON body a service rule matches (`api.FieldMatch`).
pub const Field = struct {
    key: []const u8,
    op: FieldOp,
    values: []const []const u8,
};

/// A rule an extension brings, shown before it is enabled. How it is enforced is the rules'
/// own (`allow-hold-or-deny`); the manifest says only what it applies to and what it does.
///
/// A rule is on a host (`host` and `fact`, and `match` on the kind), or on a service of your Mac
/// (`service`, which names a port of `presets.services`, and no host, fact or kind, with a
/// `method`, a `path` prefix and a `field` of the body to narrow it).
pub const Rule = struct {
    id: []const u8,
    host: []const u8,
    fact: []const u8,
    match: Match,
    action: Action,
    /// The question a hold asks; only a hold has one.
    ask: ?[]const u8,
    /// The SHA-256 of all of the above (`ruleDigest`): a changed rule is a new one.
    digest: [32]u8,
    /// The port of the service the rule is on; 0 for a rule on a host.
    service: u16 = 0,
    /// Upper-case letters; empty when the rule names no method. Only on a service rule.
    method: []const u8 = "",
    /// A path prefix; empty when the rule names none. Only on a service rule.
    path: []const u8 = "",
    field: ?Field = null,
};

/// A secret template: what the Add Secret form is filled with. It holds no value.
pub const SecretTemplate = struct {
    template: []const u8,
    env_var: []const u8,
    /// The hosts the secret goes to. The boundary swaps it in only on hosts that are read.
    hosts: []const []const u8,
    /// Where in a request the secret goes, as the boundary writes it (`header:x-api-key`).
    places: []const []const u8,
    /// The text every value of this secret begins with, known to anyone; empty when none is.
    known_prefix: []const u8,
};

/// A panel: a file beside the manifest, or one written in it. Only its name is read here; its
/// layout is read by the panels' own reader.
pub const Panel = union(enum) {
    file: []const u8,
    spec: struct { id: []const u8, title: []const u8 },

    pub fn name(self: Panel) []const u8 {
        return switch (self) {
            .file => |f| f,
            .spec => |s| s.id,
        };
    }
};

/// A manifest read whole and held to every rule of this file. Its strings live in its own
/// memory, with the exact bytes it was read from and their SHA-256.
pub const Manifest = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    name: []const u8,
    about: []const u8,
    hosts: []const []const u8,
    read: []const []const u8,
    secrets: []const SecretTemplate,
    services: []const Service,
    rules: []const Rule,
    decoders: []const []const u8,
    panels: []const Panel,
    source: []const u8,
    digest: [32]u8,

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
    }

    /// The manifest as it was read, as the app takes it (`ravine_extension_manifest_read`): one
    /// JSON object of the manifest's own fields in its own form, every field always written and
    /// always in this order, with `digest` after `about`. A field the manifest leaves out is
    /// written as what reading it gave: `null` for `about`, a rule's `ask` and `kind` and a
    /// secret's `known_prefix`, an empty list for a list.
    pub fn writeJson(self: *const Manifest, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var s: std.json.Stringify = .{ .writer = w };
        try s.beginObject();
        try writeObjectFields(&s, .{
            .v = version,
            .kind = "declarative",
            .id = self.id,
            .name = self.name,
            // A text is never empty (`validText`): an empty one is one the manifest left out.
            .about = if (self.about.len == 0) null else self.about,
            .digest = &digestHex(self.digest),
        });
        try s.objectField("presets");
        try s.beginObject();
        try writeObjectFields(&s, .{ .hosts = self.hosts, .read = self.read });
        try s.objectField("secrets");
        try s.beginArray();
        for (self.secrets) |t| {
            try s.beginObject();
            try writeObjectFields(&s, .{
                .template = t.template,
                .env_var = t.env_var,
                .hosts = t.hosts,
                .places = t.places,
                // A prefix is never empty (`validPrefix`): an empty one is one left out.
                .known_prefix = if (t.known_prefix.len == 0) null else t.known_prefix,
            });
            try s.endObject();
        }
        try s.endArray();
        try s.objectField("services");
        try s.beginArray();
        for (self.services) |svc| try writeServiceJson(&s, svc);
        try s.endArray();
        try s.endObject();
        try s.objectField("rules");
        try s.beginArray();
        for (self.rules) |r| {
            try s.beginObject();
            try writeObjectFields(&s, .{ .id = r.id });
            try s.objectField("when");
            try s.beginObject();
            if (r.service != 0) {
                try writeServiceWhenFields(&s, r);
            } else {
                try writeObjectFields(&s, .{ .host = r.host, .fact = r.fact });
                try s.objectField("kind");
                switch (r.match) {
                    .any => try s.write(null),
                    .versioned_prefix => |p| {
                        try s.beginObject();
                        try writeObjectFields(&s, .{ .versioned_prefix = p });
                        try s.endObject();
                    },
                    .equals => |e| {
                        try s.beginObject();
                        try writeObjectFields(&s, .{ .equals = e });
                        try s.endObject();
                    },
                }
            }
            try s.endObject();
            try writeObjectFields(&s, .{ .action = @tagName(r.action), .ask = r.ask });
            try s.endObject();
        }
        try s.endArray();
        try writeObjectFields(&s, .{ .decoders = self.decoders });
        try s.objectField("panels");
        try s.beginArray();
        for (self.panels) |p| switch (p) {
            .file => |f| try s.write(f),
            .spec => |spec| {
                try s.beginObject();
                try writeObjectFields(&s, .{ .id = spec.id, .title = spec.title });
                try s.endObject();
            },
        };
        try s.endArray();
        try s.objectField("tools");
        try s.beginArray();
        try s.endArray();
        try s.endObject();
    }

    /// Everything enabling this extension would grant, as it is shown before it is enabled.
    pub fn grants(self: *const Manifest) GrantSummary {
        var counts: RuleCounts = .{};
        for (self.rules) |r| switch (r.action) {
            .allow => counts.allow += 1,
            .hold => counts.hold += 1,
            .deny => counts.deny += 1,
        };
        return .{
            .id = self.id,
            .name = self.name,
            .digest = self.digest,
            .needs_computer = false,
            .hosts_to_allow = self.hosts,
            .hosts_to_read = self.read,
            .secret_templates = self.secrets,
            .services = self.services,
            .rule_counts = counts,
            .rules = self.rules,
            .decoders = self.decoders,
            .panels = self.panels,
            .tools = &.{},
        };
    }
};

pub const RuleCounts = struct { allow: usize = 0, hold: usize = 0, deny: usize = 0 };

/// What enabling an extension would grant, computed from its manifest alone
/// (`rule-set-shows-grants`). It borrows the manifest's memory.
pub const GrantSummary = struct {
    id: []const u8,
    name: []const u8,
    /// The SHA-256 of the manifest shown: enabling takes it back, so that what is enabled is
    /// what was shown (`Registry.planEnable`).
    digest: [32]u8,
    /// Always false: a data-only extension runs in Ravine and makes no computer.
    needs_computer: bool,
    hosts_to_allow: []const []const u8,
    hosts_to_read: []const []const u8,
    secret_templates: []const SecretTemplate,
    /// The services of your Mac the extension asks to reach. Enabling never grants one.
    services: []const Service,
    rule_counts: RuleCounts,
    rules: []const Rule,
    decoders: []const []const u8,
    panels: []const Panel,
    /// Always empty: a data-only extension runs no program, so it uses no tool.
    tools: []const []const u8,

    /// The summary as JSON, one object, its fields always in this order.
    pub fn writeJson(self: GrantSummary, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var s: std.json.Stringify = .{ .writer = w };
        try s.beginObject();
        try writeObjectFields(&s, .{
            .id = self.id,
            .name = self.name,
            .digest = &digestHex(self.digest),
            .kind = "declarative",
            .needs_computer = self.needs_computer,
            .hosts_to_allow = self.hosts_to_allow,
            .hosts_to_read = self.hosts_to_read,
        });
        try s.objectField("services");
        try s.beginArray();
        for (self.services) |svc| try writeServiceJson(&s, svc);
        try s.endArray();
        try s.objectField("secret_templates");
        try s.beginArray();
        for (self.secret_templates) |t| {
            try s.beginObject();
            try writeObjectFields(&s, .{
                .template = t.template,
                .env_var = t.env_var,
                .hosts = t.hosts,
                .places = t.places,
                .known_prefix = t.known_prefix,
            });
            try s.endObject();
        }
        try s.endArray();
        try s.objectField("rules");
        try s.beginObject();
        try writeObjectFields(&s, .{
            .allow = self.rule_counts.allow,
            .hold = self.rule_counts.hold,
            .deny = self.rule_counts.deny,
        });
        try s.objectField("list");
        try s.beginArray();
        for (self.rules) |r| {
            try s.beginObject();
            try writeObjectFields(&s, .{ .id = r.id, .action = @tagName(r.action) });
            if (r.service != 0) {
                try writeServiceWhenFields(&s, r);
            } else {
                try writeObjectFields(&s, .{ .host = r.host, .fact = r.fact });
                switch (r.match) {
                    .any => {},
                    .versioned_prefix => |p| try writeObjectFields(&s, .{ .versioned_prefix = p }),
                    .equals => |e| try writeObjectFields(&s, .{ .equals = e }),
                }
            }
            if (r.ask) |ask| try writeObjectFields(&s, .{ .ask = ask });
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();
        try writeObjectFields(&s, .{ .decoders = self.decoders });
        try s.objectField("panels");
        try s.beginArray();
        for (self.panels) |p| try s.write(p.name());
        try s.endArray();
        try writeObjectFields(&s, .{ .tools = self.tools });
        try s.endObject();
    }

    /// The summary as a person reads it, one grant a line.
    pub fn writeText(self: GrantSummary, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s} ({s}): data only, makes no computer\n", .{ self.name, self.id });
        try writeList(w, "Hosts allowed", self.hosts_to_allow);
        try writeList(w, "Hosts read", self.hosts_to_read);
        for (self.services) |svc| try w.print("Asks to reach port {d} on your Mac ({s})\n", .{ svc.port, svc.name });
        if (self.secret_templates.len == 0) try w.writeAll("Secret templates: none\n");
        if (self.secret_templates.len > 0) try w.writeAll("Secret templates:\n");
        for (self.secret_templates) |t| {
            try w.print("  {s}: {s}, sent to ", .{ t.template, t.env_var });
            try writeJoined(w, t.hosts);
            try w.writeAll(" in ");
            try writeJoined(w, t.places);
            if (t.known_prefix.len > 0) try w.print(", begins with {s}", .{t.known_prefix});
            try w.writeAll("\n");
        }
        try w.print("Rules: {d} allow, {d} hold, {d} deny\n", .{ self.rule_counts.allow, self.rule_counts.hold, self.rule_counts.deny });
        for (self.rules) |r| {
            if (r.service != 0) {
                try w.print("  {s} {s}: port {d}", .{ @tagName(r.action), r.id, r.service });
                if (r.method.len > 0) try w.print(", method {s}", .{r.method});
                if (r.path.len > 0) try w.print(", path {s}", .{r.path});
                if (r.field) |f| {
                    const word = switch (f.op) {
                        .equals => "equals",
                        .prefix => "starts with",
                        .suffix => "ends with",
                    };
                    try w.print(", field {s} {s} ", .{ f.key, word });
                    for (f.values, 0..) |v, i| try w.print("{s}\"{s}\"", .{ if (i == 0) "" else " or ", v });
                }
                if (r.ask) |ask| try w.print(", asks \"{s}\"", .{ask});
                try w.writeAll("\n");
                continue;
            }
            try w.print("  {s} {s}: {s} on {s}", .{ @tagName(r.action), r.id, r.fact, r.host });
            switch (r.match) {
                .any => {},
                .versioned_prefix => |p| try w.print(", kind {s}*", .{p}),
                .equals => |e| try w.print(", kind {s}", .{e}),
            }
            if (r.ask) |ask| try w.print(", asks \"{s}\"", .{ask});
            try w.writeAll("\n");
        }
        try writeList(w, "Decoders", self.decoders);
        try w.writeAll("Panels: ");
        if (self.panels.len == 0) try w.writeAll("none");
        for (self.panels, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(p.name());
        }
        try w.writeAll("\n");
        try writeList(w, "Tools", self.tools);
        try w.print("Digest: {s}\n", .{&digestHex(self.digest)});
    }
};

fn writeServiceJson(s: *std.json.Stringify, svc: Service) std.Io.Writer.Error!void {
    try s.beginObject();
    try writeObjectFields(s, .{ .id = svc.id, .name = svc.name, .port = svc.port });
    try s.endObject();
}

/// The keys that say where a rule on a service applies: its port, and `null` for a method, path
/// or field the rule leaves out.
fn writeServiceWhenFields(s: *std.json.Stringify, r: Rule) std.Io.Writer.Error!void {
    try writeObjectFields(s, .{
        .service = r.service,
        .method = if (r.method.len == 0) null else r.method,
        .path = if (r.path.len == 0) null else r.path,
    });
    try s.objectField("field");
    if (r.field) |f| {
        try s.beginObject();
        try writeObjectFields(s, .{ .key = f.key, .op = @tagName(f.op), .values = f.values });
        try s.endObject();
    } else try s.write(null);
}

/// A digest as the grants write it: 64 lower-case hex digits.
pub fn digestHex(digest: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

/// A digest written as `digestHex` writes it, or null.
pub fn parseDigest(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return null,
    };
    return out;
}

/// A refusal's reason as the app names it: the error's name with its first letter in lower
/// case, such as `badHost` for `error.BadHost`.
pub fn reasonName(err: Error) []const u8 {
    return switch (err) {
        inline else => |e| comptime lowerFirst(@errorName(e)),
    };
}

fn lowerFirst(comptime name: []const u8) *const [name.len]u8 {
    var out: [name.len]u8 = name[0..name.len].*;
    out[0] = std.ascii.toLower(out[0]);
    const done = out;
    return &done;
}

/// A refusal as the app reads it: `{"error":"<reason>","field":"<path>"}`, the reason as
/// `reasonName` writes it and the path as `diag` names it, empty for the manifest as a whole.
pub fn writeRefusal(err: Error, diag: *const Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try writeObjectFields(&s, .{ .@"error" = reasonName(err), .field = diag.field() });
    try s.endObject();
}

/// What the app is answered for the bytes of a manifest: the manifest read, as
/// `Manifest.writeJson` writes it, or why it was refused, as `writeRefusal` writes it. The text
/// is the caller's, allocated with the allocator given to `answer`.
pub const Answer = union(enum) {
    manifest: []u8,
    refused: []u8,
};

/// Reads `bytes` as `parseAndValidate` does and answers as the app takes it. Only running out
/// of memory fails it: a refusal is an answer.
pub fn answer(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Answer {
    var diag: Diagnostic = .{};
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    if (parseAndValidate(gpa, bytes, &diag)) |read| {
        var m = read;
        defer m.deinit();
        m.writeJson(&out.writer) catch |err| switch (err) {
            // The writer writes into memory: it fails only when there is none.
            error.WriteFailed => return error.OutOfMemory,
        };
        return .{ .manifest = try out.toOwnedSlice() };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| {
            writeRefusal(refusal, &diag, &out.writer) catch |e| switch (e) {
                error.WriteFailed => return error.OutOfMemory,
            };
            return .{ .refused = try out.toOwnedSlice() };
        },
    }
}

fn writeList(w: *std.Io.Writer, label: []const u8, items: []const []const u8) std.Io.Writer.Error!void {
    try w.print("{s}: ", .{label});
    if (items.len == 0) try w.writeAll("none");
    try writeJoined(w, items);
    try w.writeAll("\n");
}

fn writeJoined(w: *std.Io.Writer, items: []const []const u8) std.Io.Writer.Error!void {
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(item);
    }
}

/// Reads `bytes` as a manifest and holds it to every rule of this file. A refusal names its
/// error, and `diag`, when given, says where. The bytes are copied first: what is checked,
/// hashed and kept is one copy, whatever the caller does with its buffer.
pub fn parseAndValidate(gpa: std.mem.Allocator, bytes: []const u8, diag: ?*Diagnostic) Error!Manifest {
    return readAs(gpa, bytes, .{ .diag = diag });
}

/// The places the boundary puts a secret in: `secret_places` of `helper/runner/managed_net.zig`.
pub const secret_places = [_][]const u8{ "authorization:Bearer", "authorization:token", "header:x-api-key", "header:x-goog-api-key", "header:api-key", "basic-password", "query:key" };

/// The one fact the engine makes a rule on a host of: a computer holds no rule on another.
const ruled_fact = "tool_declared";

/// Whether some computer could take what the manifest brings. One that none could is refused at its
/// import, rather than at each install, or as a secret that never reaches its host; one the store
/// holds already still loads.
pub fn checkInstallable(m: *const Manifest, diag: ?*Diagnostic) Error!void {
    const r: Reader = .{ .diag = diag };
    for (m.secrets, 0..) |*s, i| for (s.places, 0..) |given, j| {
        for (secret_places) |place| {
            if (samePlace(place, given)) break;
        } else return r.fail(error.BadPlace, "presets.secrets[{d}].places[{d}]", .{ i, j });
    };
    for (m.rules, 0..) |*rule, i| {
        if (rule.service == 0 and !std.mem.eql(u8, rule.fact, ruled_fact)) return r.fail(error.BadRule, "rules[{d}].when.fact", .{i});
    }
    if (m.hosts.len + m.read.len + m.rules.len > limits.installed) return r.fail(error.TooMany, "presets", .{});
}

/// `parseAndValidate` for a manifest of the store, imported before.
pub fn parseKept(gpa: std.mem.Allocator, bytes: []const u8) Error!Manifest {
    return readAs(gpa, bytes, .{ .diag = null, .kept = true });
}

fn readAs(gpa: std.mem.Allocator, bytes: []const u8, reader: Reader) Error!Manifest {
    var r = reader;
    const diag = r.diag;
    if (bytes.len > limits.manifest_bytes) return r.fail(error.TooLarge, "", .{});
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    r.a = arena.allocator();
    const source = try r.a.dupe(u8, bytes);
    // Nesting and the number of values are bounded before the tree is built, so that the tree
    // of any bytes takes memory in proportion to what a manifest's parts can hold.
    const shape = shapeOf(source);
    if (shape.depth > limits.depth or shape.values > limits.values) return r.fail(error.TooMany, "", .{});
    // The JSON tree is read into memory of its own, and only what is kept is copied out of it.
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), source, .{
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_if_needed,
        .max_value_len = limits.manifest_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DuplicateField => {
            if (diag) |d| try duplicateKeyAt(gpa, source, d);
            return error.DuplicateKey;
        },
        else => return r.fail(error.NotJson, "", .{}),
    };

    const top = try r.object(root, "");
    try r.only(top, &.{ "v", "kind", "id", "name", "about", "presets", "rules", "decoders", "panels", "tools" });
    switch (try r.need(top, "v")) {
        .integer => |n| if (n != version) return r.fail(error.BadVersion, "v", .{}),
        else => return r.fail(error.BadVersion, "v", .{}),
    }
    const kind = try r.string(try r.need(top, "kind"), "kind");
    if (!std.mem.eql(u8, kind, "declarative")) return r.fail(error.UnsupportedKind, "kind", .{});
    const id = try r.ident(try r.need(top, "id"), "id");
    const name = try r.text(try r.need(top, "name"), limits.name_bytes, "name");
    const about = if (top.get("about")) |x| try r.text(x, limits.about_bytes, "about") else "";

    var hosts: []const []const u8 = &.{};
    var read: []const []const u8 = &.{};
    var secrets: []const SecretTemplate = &.{};
    var services: []const Service = &.{};
    if (top.get("presets")) |p| {
        const presets = try r.object(p, "presets");
        const mark = r.enter("presets.", .{});
        try r.only(presets, &.{ "hosts", "read", "secrets", "services" });
        hosts = try r.hostList(presets.get("hosts"), limits.hosts, "hosts", null);
        read = try r.hostList(presets.get("read"), limits.hosts, "read", hosts);
        secrets = try r.secretList(presets.get("secrets"), hosts);
        services = try r.serviceList(presets.get("services"));
        r.leave(mark);
    }
    const rules = try r.ruleList(top.get("rules"), hosts, services);
    const decoders = try r.fileList(top.get("decoders"), limits.decoders, ".rvn", "decoders");
    const panels = try r.panelList(top.get("panels"));
    if (top.get("tools")) |t| {
        const tools = try r.array(t, limits.decoders, "tools");
        for (tools, 0..) |tool, i| {
            _ = try r.itemString(tool, "tools", i);
            return r.fail(error.UnknownTool, "tools[{d}]", .{i});
        }
    }

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    return .{
        .arena = arena,
        .id = id,
        .name = name,
        .about = about,
        .hosts = hosts,
        .read = read,
        .secrets = secrets,
        .services = services,
        .rules = rules,
        .decoders = decoders,
        .panels = panels,
        .source = source,
        .digest = digest,
    };
}

/// Writes into `d` where the first key named twice in `bytes` is, as a path such as
/// `presets.hosts` or `panels[1].layout.x`. The tree's own parse refuses such a manifest without
/// saying where, so this reads the bytes again, token by token, only when it has. Its nesting
/// is already bounded by `limits.depth`.
fn duplicateKeyAt(gpa: std.mem.Allocator, bytes: []const u8, d: *Diagnostic) error{OutOfMemory}!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var frames: std.ArrayList(KeyFrame) = .empty;
    var scanner = std.json.Scanner.initCompleteInput(a, bytes);
    d.len = 0;
    while (true) {
        const token = scanner.nextAlloc(a, .alloc_always) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The tree's parse met the key named twice before any other fault, so none is met
            // here first; were one met, the path stays empty.
            else => return,
        };
        switch (token) {
            .object_begin => try frames.append(a, .{ .object = true }),
            .array_begin => try frames.append(a, .{ .object = false }),
            .object_end, .array_end => {
                _ = frames.pop();
                if (valueDone(frames.items, d)) return;
            },
            .allocated_string => |text| {
                const n = frames.items.len;
                if (n > 0 and frames.items[n - 1].object and frames.items[n - 1].awaiting_key) {
                    const f = &frames.items[n - 1];
                    for (f.keys.items) |k| {
                        if (std.mem.eql(u8, k, text)) f.named_twice = true;
                    }
                    try f.keys.append(a, text);
                    f.key = text;
                    f.awaiting_key = false;
                } else {
                    if (valueDone(frames.items, d)) return;
                }
            },
            .end_of_document => return,
            else => if (valueDone(frames.items, d)) return,
        }
    }
}

/// An object or an array being read by `duplicateKeyAt`.
const KeyFrame = struct {
    object: bool,
    keys: std.ArrayList([]const u8) = .empty,
    key: []const u8 = "",
    index: usize = 0,
    awaiting_key: bool = true,
    /// The key being read was named before in this object.
    named_twice: bool = false,
};

/// The frame a value just ended in: an object waits for its next key, an array counts it. The
/// tree's parse refuses a key named twice once its value is read, so a key named twice inside
/// that value is the one refused first; the path of a key named twice is written here, when
/// its value ends, and whether one was is returned.
fn valueDone(frames: []KeyFrame, d: *Diagnostic) bool {
    if (frames.len == 0) return false;
    const f = &frames[frames.len - 1];
    if (f.object) {
        if (f.named_twice) {
            writePath(d, frames[0 .. frames.len - 1], f.key);
            return true;
        }
        f.awaiting_key = true;
    } else {
        f.index += 1;
    }
    return false;
}

/// `outer`'s path, each object by the key being read and each array by its index, then `key`,
/// cut to the diagnostic's buffer.
fn writePath(d: *Diagnostic, outer: []const KeyFrame, key: []const u8) void {
    var len: usize = 0;
    for (outer) |f| {
        if (f.object) {
            if (len > 0) len = appendCut(&d.buf, len, ".");
            var key_buf: KeyText = undefined;
            len = appendCut(&d.buf, len, keyText(&key_buf, f.key));
        } else {
            var num: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&num, "[{d}]", .{f.index}) catch |err| switch (err) {
                // A `usize` in brackets fits in 24 bytes.
                error.NoSpaceLeft => "[]",
            };
            len = appendCut(&d.buf, len, text);
        }
    }
    if (len > 0) len = appendCut(&d.buf, len, ".");
    var key_buf: KeyText = undefined;
    d.len = appendCut(&d.buf, len, keyText(&key_buf, key));
}

fn appendCut(buf: []u8, len: usize, text: []const u8) usize {
    const n = @min(text.len, buf.len - len);
    @memcpy(buf[len..][0..n], text[0..n]);
    return len + n;
}

/// How deeply `bytes` nests `[` and `{` outside strings, and how many `,`, `[` and `{` it holds
/// there. Bytes that are not JSON are refused by the parser after; here they are only counted.
fn shapeOf(bytes: []const u8) struct { depth: usize, values: usize } {
    var depth: usize = 0;
    var deepest: usize = 0;
    var values: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                values += 1;
                deepest = @max(deepest, depth);
            },
            ']', '}' => depth -|= 1,
            ',' => values += 1,
            else => {},
        }
    }
    return .{ .depth = deepest, .values = values };
}

fn listed(list: []const []const u8, item: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, item)) return true;
    }
    return false;
}

/// Whether two places name the same place: a header's name and an authorization's scheme are
/// read by HTTP whatever their case, a query's or a cookie's name is not.
pub fn samePlace(a: []const u8, b: []const u8) bool {
    const folded = [_][]const u8{ "header:", "authorization:" };
    for (folded) |kind| {
        if (std.mem.startsWith(u8, a, kind) and std.mem.startsWith(u8, b, kind)) return std.ascii.eqlIgnoreCase(a, b);
    }
    return std.mem.eql(u8, a, b);
}

fn hashPart(h: *std.crypto.hash.sha2.Sha256, part: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, part.len, .little);
    h.update(&len);
    h.update(part);
}

/// The SHA-256 of what a rule does: its id, host, fact, match, action and question, and for a
/// rule on a service its port, method, path and field. A rule whose digest differs is another
/// rule, even under the same id.
fn ruleDigest(r: Rule) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const match_tag: []const u8, const match_text: []const u8 = switch (r.match) {
        .any => .{ "any", "" },
        .versioned_prefix => |p| .{ "versioned_prefix", p },
        .equals => |e| .{ "equals", e },
    };
    for ([_][]const u8{ r.id, r.host, r.fact, match_tag, match_text, @tagName(r.action), r.ask orelse "" }) |part| hashPart(&h, part);
    h.update(if (r.ask == null) "\x00" else "\x01");
    // What only a rule on a service has is hashed only when it is one, so that the digest of a
    // rule on a host, which an installed computer holds, stays what it was.
    if (r.service != 0) {
        var port: [2]u8 = undefined;
        std.mem.writeInt(u16, &port, r.service, .little);
        h.update(&port);
        for ([_][]const u8{ r.method, r.path }) |part| hashPart(&h, part);
        if (r.field) |f| {
            h.update("\x01");
            for ([_][]const u8{ f.key, @tagName(f.op) }) |part| hashPart(&h, part);
            var count: [8]u8 = undefined;
            std.mem.writeInt(u64, &count, f.values.len, .little);
            h.update(&count);
            for (f.values) |v| hashPart(&h, v);
        } else h.update("\x00");
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// Reads the parts of a manifest out of its JSON tree, copying what it keeps into `a`, and
/// keeps the path of the part it reads, such as `rules[3].when.`, for a refusal to name.
const Reader = struct {
    diag: ?*Diagnostic,
    /// Whether the manifest comes from the store: it is held to what an import was held to when
    /// it was made, since one the store refuses would keep every import out.
    kept: bool = false,
    a: std.mem.Allocator = undefined,
    path: [48]u8 = undefined,
    path_len: usize = 0,

    /// Adds to the path, and returns what `leave` takes to restore it.
    fn enter(self: *Reader, comptime fmt: []const u8, args: anytype) usize {
        const mark = self.path_len;
        const written = std.fmt.bufPrint(self.path[self.path_len..], fmt, args) catch |e| switch (e) {
            // A path longer than the buffer is cut to it.
            error.NoSpaceLeft => self.path[self.path_len..],
        };
        self.path_len += written.len;
        return mark;
    }

    fn leave(self: *Reader, mark: usize) void {
        self.path_len = mark;
    }

    fn fail(self: *const Reader, err: Error, comptime fmt: []const u8, args: anytype) Error {
        if (self.diag) |d| {
            const n = @min(self.path_len, d.buf.len);
            @memcpy(d.buf[0..n], self.path[0..n]);
            const written = std.fmt.bufPrint(d.buf[n..], fmt, args) catch |e| switch (e) {
                error.NoSpaceLeft => d.buf[n..],
            };
            d.len = n + written.len;
            // A path that ends at an object, such as `presets.` for the manifest's own key, is
            // named without its dot.
            if (d.len > 0 and d.buf[d.len - 1] == '.') d.len -= 1;
        }
        return err;
    }

    fn object(self: *const Reader, v: std.json.Value, comptime at: []const u8) Error!std.json.ObjectMap {
        return switch (v) {
            .object => |o| o,
            else => self.fail(error.WrongType, at, .{}),
        };
    }

    fn array(self: *const Reader, v: std.json.Value, max: usize, comptime at: []const u8) Error![]const std.json.Value {
        const items = switch (v) {
            .array => |a| a.items,
            else => return self.fail(error.WrongType, at, .{}),
        };
        if (items.len > max) return self.fail(error.TooMany, at, .{});
        return items;
    }

    fn string(self: *const Reader, v: std.json.Value, comptime at: []const u8) Error![]const u8 {
        return switch (v) {
            .string => |s| s,
            else => self.fail(error.WrongType, at, .{}),
        };
    }

    /// Item `i` of the list `at` as a string.
    fn itemString(self: *const Reader, v: std.json.Value, comptime at: []const u8, i: usize) Error![]const u8 {
        return switch (v) {
            .string => |s| s,
            else => self.fail(error.WrongType, at ++ "[{d}]", .{i}),
        };
    }

    fn need(self: *const Reader, o: std.json.ObjectMap, comptime key: []const u8) Error!std.json.Value {
        return o.get(key) orelse self.fail(error.MissingField, key, .{});
    }

    /// Refuses a key of `o` that is not in `keys`.
    fn only(self: *const Reader, o: std.json.ObjectMap, comptime keys: []const []const u8) Error!void {
        for (o.keys()) |k| {
            const known = inline for (keys) |key| {
                if (std.mem.eql(u8, k, key)) break true;
            } else false;
            var key_buf: KeyText = undefined;
            if (!known) return self.fail(error.UnknownField, "{s}", .{keyText(&key_buf, k)});
        }
    }

    fn ident(self: *const Reader, v: std.json.Value, comptime at: []const u8) Error![]const u8 {
        const s = try self.string(v, at);
        if (!validId(s)) return self.fail(error.BadId, at, .{});
        return self.a.dupe(u8, s);
    }

    fn text(self: *const Reader, v: std.json.Value, max: usize, comptime at: []const u8) Error![]const u8 {
        const s = try self.string(v, at);
        if (!validTextIn(s, max, if (self.kept) invisibleWhenKept else invisible)) return self.fail(error.BadText, at, .{});
        return self.a.dupe(u8, s);
    }

    /// A list of hosts, each one in `allowed` when that is given.
    fn hostList(self: *const Reader, v: ?std.json.Value, max: usize, comptime at: []const u8, allowed: ?[]const []const u8) Error![]const []const u8 {
        const items = try self.array(v orelse return &.{}, max, at);
        const out = try self.a.alloc([]const u8, items.len);
        for (items, out, 0..) |item, *o, i| {
            const h = try self.itemString(item, at, i);
            if (!validHost(h)) return self.fail(error.BadHost, at ++ "[{d}]", .{i});
            if (listed(out[0..i], h)) return self.fail(error.DuplicateEntry, at ++ "[{d}]", .{i});
            if (allowed) |list| {
                if (!listed(list, h)) return self.fail(error.HostNotListed, at ++ "[{d}]", .{i});
            }
            o.* = try self.a.dupe(u8, h);
        }
        return out;
    }

    fn secretList(self: *Reader, v: ?std.json.Value, allowed: []const []const u8) Error![]const SecretTemplate {
        const items = try self.array(v orelse return &.{}, limits.secrets, "secrets");
        const out = try self.a.alloc(SecretTemplate, items.len);
        for (items, out, 0..) |item, *o, i| {
            const mark = self.enter("secrets[{d}].", .{i});
            const s = try self.object(item, "");
            try self.only(s, &.{ "template", "env_var", "hosts", "places", "known_prefix" });
            const template = try self.ident(try self.need(s, "template"), "template");
            for (out[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.template, template)) return self.fail(error.DuplicateEntry, "template", .{});
            }
            const env_var = try self.string(try self.need(s, "env_var"), "env_var");
            if (!validEnvVar(env_var)) return self.fail(error.BadEnvVar, "env_var", .{});
            const hosts = try self.hostList(try self.need(s, "hosts"), limits.secret_hosts, "hosts", allowed);
            if (hosts.len == 0) return self.fail(error.MissingField, "hosts", .{});
            const place_items = try self.array(try self.need(s, "places"), limits.places, "places");
            if (place_items.len == 0) return self.fail(error.MissingField, "places", .{});
            const places = try self.a.alloc([]const u8, place_items.len);
            for (place_items, places, 0..) |p, *place, j| {
                const t = try self.itemString(p, "places", j);
                if (!validPlace(t)) return self.fail(error.BadPlace, "places[{d}]", .{j});
                for (places[0..j]) |earlier| {
                    if (samePlace(earlier, t)) return self.fail(error.DuplicateEntry, "places[{d}]", .{j});
                }
                place.* = try self.a.dupe(u8, t);
            }
            var prefix: []const u8 = "";
            if (s.get("known_prefix")) |p| {
                prefix = try self.string(p, "known_prefix");
                if (!validPrefix(prefix)) return self.fail(error.BadPrefix, "known_prefix", .{});
            }
            o.* = .{
                .template = template,
                .env_var = try self.a.dupe(u8, env_var),
                .hosts = hosts,
                .places = places,
                .known_prefix = try self.a.dupe(u8, prefix),
            };
            self.leave(mark);
        }
        return out;
    }

    /// A port: an integer of 1024 to 65535.
    fn port(self: *const Reader, v: std.json.Value, comptime at: []const u8) Error!u16 {
        const n = switch (v) {
            .integer => |n| n,
            else => return self.fail(error.WrongType, at, .{}),
        };
        if (n < limits.port_min or n > limits.port_max) return self.fail(error.BadPort, at, .{});
        return @intCast(n);
    }

    /// The services of `presets.services`: an id, a name and a port each, none twice.
    fn serviceList(self: *Reader, v: ?std.json.Value) Error![]const Service {
        const items = try self.array(v orelse return &.{}, limits.services, "services");
        const out = try self.a.alloc(Service, items.len);
        for (items, out, 0..) |item, *o, i| {
            const mark = self.enter("services[{d}].", .{i});
            const s = try self.object(item, "");
            try self.only(s, &.{ "id", "name", "port" });
            const id = try self.ident(try self.need(s, "id"), "id");
            const name = try self.text(try self.need(s, "name"), limits.name_bytes, "name");
            const given = try self.port(try self.need(s, "port"), "port");
            for (out[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.id, id)) return self.fail(error.DuplicateEntry, "id", .{});
                if (earlier.port == given) return self.fail(error.DuplicateEntry, "port", .{});
            }
            o.* = .{ .id = id, .name = name, .port = given };
            self.leave(mark);
        }
        return out;
    }

    /// The `field` of a rule on a service: a key and one of `equals`, `prefix` and `suffix`, each
    /// naming 1 to `limits.field_values` texts.
    fn field(self: *Reader, v: std.json.Value) Error!Field {
        const f = try self.object(v, "field");
        const mark = self.enter("field.", .{});
        try self.only(f, &.{ "key", "equals", "prefix", "suffix" });
        const key = try self.string(try self.need(f, "key"), "key");
        if (!validFieldText(key)) return self.fail(error.BadRule, "key", .{});
        var found: ?Field = null;
        inline for (.{ "equals", "prefix", "suffix" }) |name| {
            if (f.get(name)) |list| {
                // One comparison: a field named with two is as ambiguous as a key named twice.
                if (found != null) return self.fail(error.BadRule, name, .{});
                const items = try self.array(list, limits.field_values, name);
                if (items.len == 0) return self.fail(error.BadRule, name, .{});
                const values = try self.a.alloc([]const u8, items.len);
                for (items, values, 0..) |item, *value, i| {
                    const text_value = try self.itemString(item, name, i);
                    if (!validFieldText(text_value)) return self.fail(error.BadRule, name ++ "[{d}]", .{i});
                    if (listed(values[0..i], text_value)) return self.fail(error.DuplicateEntry, name ++ "[{d}]", .{i});
                    value.* = try self.a.dupe(u8, text_value);
                }
                found = .{ .key = try self.a.dupe(u8, key), .op = @field(FieldOp, name), .values = values };
            }
        }
        const out = found orelse return self.fail(error.MissingField, "equals", .{});
        self.leave(mark);
        return out;
    }

    /// The rules, each on a host the manifest allows or a service it names: a rule never reaches
    /// a host the grants do not list, nor a port of your Mac they do not.
    fn ruleList(self: *Reader, v: ?std.json.Value, allowed: []const []const u8, services: []const Service) Error![]const Rule {
        const items = try self.array(v orelse return &.{}, limits.rules, "rules");
        const out = try self.a.alloc(Rule, items.len);
        for (items, out, 0..) |item, *o, i| {
            const mark = self.enter("rules[{d}].", .{i});
            const r = try self.object(item, "");
            try self.only(r, &.{ "id", "when", "action", "ask" });
            const id = try self.ident(try self.need(r, "id"), "id");
            // The engine adds a rule of such a name for each answer to an ask, and takes none from
            // elsewhere: no computer could ever have it.
            if (!self.kept and std.mem.startsWith(u8, id, ask_rule_prefix)) return self.fail(error.BadId, "id", .{});
            for (out[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.id, id)) return self.fail(error.DuplicateEntry, "id", .{});
            }
            const action_text = try self.string(try self.need(r, "action"), "action");
            const action = std.meta.stringToEnum(Action, action_text) orelse return self.fail(error.BadAction, "action", .{});
            const ask: ?[]const u8 = if (r.get("ask")) |x| try self.text(x, limits.ask_bytes, "ask") else null;
            // A computer's rule holds its question as it is in the frames and the record, with no
            // quote and no backslash (`core.input.validRuleText`): with one, no computer could
            // ever have the rule.
            if (ask) |question| {
                if (!self.kept and std.mem.findAny(u8, question, "\"\\") != null) return self.fail(error.BadText, "ask", .{});
            }
            const holds = switch (action) {
                .hold => true,
                .allow, .deny => false,
            };
            if (holds != (ask != null)) return self.fail(error.BadAsk, "ask", .{});
            const when = try self.object(try self.need(r, "when"), "when");
            const when_mark = self.enter("when.", .{});
            try self.only(when, &.{ "host", "fact", "kind", "service", "method", "path", "field" });
            var host: []const u8 = "";
            var fact: []const u8 = "";
            var service: u16 = 0;
            var method: []const u8 = "";
            var path: []const u8 = "";
            var field_match: ?Field = null;
            if (when.get("service")) |sv| {
                service = try self.port(sv, "service");
                var named = false;
                for (services) |svc| {
                    if (svc.port == service) named = true;
                }
                if (!named) return self.fail(error.ServiceNotListed, "service", .{});
                // A rule is on a host or on a service, never on both.
                inline for (.{ "host", "fact", "kind" }) |key| {
                    if (when.get(key) != null) return self.fail(error.BadRule, key, .{});
                }
                if (when.get("method")) |m| {
                    const given = try self.string(m, "method");
                    if (!validMethod(given)) return self.fail(error.BadRule, "method", .{});
                    method = try self.a.dupe(u8, given);
                }
                if (when.get("path")) |pv| {
                    const given = try self.string(pv, "path");
                    if (!validPrefixPath(given)) return self.fail(error.BadRule, "path", .{});
                    // A `?` or a `#` ends a request's path, and a `%` begins an escape there: an allow
                    // on any other path would match none, and a deny could match them all.
                    if (!self.kept and (std.mem.findAny(u8, given, "?#") != null or !escapesWhole(given))) return self.fail(error.BadRule, "path", .{});
                    path = try self.a.dupe(u8, given);
                }
                if (when.get("field")) |fv| field_match = try self.field(fv);
            } else {
                host = try self.string(try self.need(when, "host"), "host");
                if (!validHost(host)) return self.fail(error.BadHost, "host", .{});
                if (!listed(allowed, host)) return self.fail(error.HostNotListed, "host", .{});
                fact = try self.string(try self.need(when, "fact"), "fact");
                if (!validFact(fact)) return self.fail(error.BadRule, "fact", .{});
                // What narrows a call to a service means nothing on a host.
                inline for (.{ "method", "path", "field" }) |key| {
                    if (when.get(key) != null) return self.fail(error.BadRule, key, .{});
                }
            }
            var match: Match = .any;
            if (service == 0) if (when.get("kind")) |k| {
                const kind = try self.object(k, "kind");
                if (kind.count() != 1) return self.fail(error.BadRule, "kind", .{});
                const kind_mark = self.enter("kind.", .{});
                try self.only(kind, &.{ "versioned_prefix", "equals" });
                const key = kind.keys()[0];
                const value = switch (kind.values()[0]) {
                    .string => |given| given,
                    else => return self.fail(error.WrongType, "{s}", .{key}),
                };
                if (!validMatch(value, if (self.kept) limits.match_bytes_kept else limits.match_bytes)) return self.fail(error.BadRule, "{s}", .{key});
                self.leave(kind_mark);
                const copy = try self.a.dupe(u8, value);
                match = if (std.mem.eql(u8, key, "equals")) .{ .equals = copy } else .{ .versioned_prefix = copy };
            };
            self.leave(when_mark);
            o.* = .{
                .id = id,
                .host = try self.a.dupe(u8, host),
                .fact = try self.a.dupe(u8, fact),
                .match = match,
                .action = action,
                .ask = ask,
                .digest = undefined,
                .service = service,
                .method = method,
                .path = path,
                .field = field_match,
            };
            o.digest = ruleDigest(o.*);
            self.leave(mark);
        }
        return out;
    }

    fn fileList(self: *const Reader, v: ?std.json.Value, max: usize, comptime ext: []const u8, comptime at: []const u8) Error![]const []const u8 {
        const items = try self.array(v orelse return &.{}, max, at);
        const out = try self.a.alloc([]const u8, items.len);
        for (items, out, 0..) |item, *o, i| {
            const f = try self.itemString(item, at, i);
            if (!validFile(f, ext)) return self.fail(error.BadPath, at ++ "[{d}]", .{i});
            if (listed(out[0..i], f)) return self.fail(error.DuplicateEntry, at ++ "[{d}]", .{i});
            o.* = try self.a.dupe(u8, f);
        }
        return out;
    }

    fn panelList(self: *Reader, v: ?std.json.Value) Error![]const Panel {
        const items = try self.array(v orelse return &.{}, limits.panels, "panels");
        const out = try self.a.alloc(Panel, items.len);
        for (items, out, 0..) |item, *o, i| {
            const mark = self.enter("panels[{d}]", .{i});
            o.* = switch (item) {
                .string => |f| file: {
                    if (!validFile(f, ".json")) return self.fail(error.BadPath, "", .{});
                    break :file .{ .file = try self.a.dupe(u8, f) };
                },
                .object => |p| spec: {
                    const field_mark = self.enter(".", .{});
                    const id = try self.ident(try self.need(p, "id"), "id");
                    const title = try self.text(try self.need(p, "title"), limits.name_bytes, "title");
                    self.leave(field_mark);
                    if (!withinDepth(item, limits.panel_depth)) return self.fail(error.TooMany, "", .{});
                    break :spec .{ .spec = .{ .id = id, .title = title } };
                },
                else => return self.fail(error.BadPanel, "", .{}),
            };
            for (out[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.name(), o.name())) return self.fail(error.DuplicateEntry, "", .{});
            }
            self.leave(mark);
        }
        return out;
    }
};

/// The longest key text: `key_text_bytes` bytes of a key, each written as `\xNN`.
const key_text_bytes = 32;
pub const KeyText = [4 * key_text_bytes + 2]u8;

/// A key as a diagnostic names it: its first `key_text_bytes` bytes, each byte that is not
/// printable ASCII, or that a path uses (`.`, `[`, `]`, `\`), written `\xNN`, and an empty key
/// written `""`. No key is left out of a path, and no key reads as two parts of it.
pub fn keyText(buf: *KeyText, key: []const u8) []const u8 {
    if (key.len == 0) {
        buf[0..2].* = "\"\"".*;
        return buf[0..2];
    }
    var len: usize = 0;
    for (key[0..@min(key.len, key_text_bytes)]) |c| {
        const plain = c >= 0x21 and c <= 0x7e and c != '.' and c != '[' and c != ']' and c != '\\';
        if (plain) {
            buf[len] = c;
            len += 1;
        } else {
            const hex = std.fmt.bytesToHex([1]u8{c}, .lower);
            buf[len..][0..4].* = .{ '\\', 'x', hex[0], hex[1] };
            len += 4;
        }
    }
    return buf[0..len];
}

/// Whether `v` nests objects and arrays no deeper than `depth`.
fn withinDepth(v: std.json.Value, depth: usize) bool {
    if (depth == 0) return false;
    switch (v) {
        .object => |o| for (o.values()) |x| {
            if (!withinDepth(x, depth - 1)) return false;
        },
        .array => |a| for (a.items) |x| {
            if (!withinDepth(x, depth - 1)) return false;
        },
        .null, .bool, .integer, .float, .number_string, .string => {},
    }
    return true;
}

/// How the name of a rule that an answer to an ask adds begins: `core.input.ask_rule_prefix`,
/// which this module cannot import.
pub const ask_rule_prefix = "ask-";

/// An id: `[a-z0-9]`, with `-` between, up to `limits.id_bytes`.
pub fn validId(s: []const u8) bool {
    if (s.len == 0 or s.len > limits.id_bytes) return false;
    if (s[0] == '-' or s[s.len - 1] == '-') return false;
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
        if (!ok) return false;
    }
    return true;
}

/// A text a person reads: UTF-8 of 1 to `max` bytes, with no control character and none of the
/// invisible or direction-changing characters that would make it read as something else.
pub fn validText(s: []const u8, max: usize) bool {
    return validTextIn(s, max, invisible);
}

fn validTextIn(s: []const u8, max: usize, unseen: *const fn (u21) bool) bool {
    if (s.len == 0 or s.len > max) return false;
    const view = std.unicode.Utf8View.init(s) catch |err| switch (err) {
        error.InvalidUtf8 => return false,
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
        if (unseen(cp)) return false;
    }
    return true;
}

/// A code point that shows nothing or changes how the text around it reads: soft hyphen,
/// combining grapheme joiner, Arabic letter mark, Mongolian variation selectors and vowel
/// separator, Hangul fillers,
/// zero-width and direction marks, line and paragraph separators, direction embeddings and
/// isolates, word joiner and invisible operators, variation selectors, the byte order mark,
/// interlinear annotations and tag characters.
/// Every character Unicode ignores when it is shown is one, assigned or not: the list of
/// `io/printable.zig`, which this module cannot import.
pub fn invisible(cp: u21) bool {
    if (invisibleWhenKept(cp)) return true;
    const rest = [_][2]u21{
        .{ 0x17b4, 0x17b5 },   .{ 0x180f, 0x180f },   .{ 0xfff0, 0xfff8 },   .{ 0x1bca0, 0x1bca3 },
        .{ 0x1d173, 0x1d17a }, .{ 0xe0080, 0xe00ff }, .{ 0xe01f0, 0xe0fff },
    };
    for (rest) |r| {
        if (cp >= r[0] and cp <= r[1]) return true;
    }
    return false;
}

/// The part of `invisible` a manifest already in the store is held to: the store was filled by
/// engines that looked for no other, and one manifest it refuses would keep every import out.
fn invisibleWhenKept(cp: u21) bool {
    const ranges = [_][2]u21{
        .{ 0x00ad, 0x00ad }, .{ 0x034f, 0x034f },   .{ 0x061c, 0x061c },   .{ 0x115f, 0x1160 },
        .{ 0x180b, 0x180e }, .{ 0x200b, 0x200f },   .{ 0x2028, 0x202e },   .{ 0x2060, 0x206f },
        .{ 0x3164, 0x3164 }, .{ 0xfe00, 0xfe0f },   .{ 0xfeff, 0xfeff },   .{ 0xffa0, 0xffa0 },
        .{ 0xfff9, 0xfffb }, .{ 0xe0000, 0xe007f }, .{ 0xe0100, 0xe01ef },
    };
    for (ranges) |r| {
        if (cp >= r[0] and cp <= r[1]) return true;
    }
    return false;
}

/// Zones that never name a public host: names of one machine or one network, and reserved ones.
const private_zones = [_][]const u8{
    "localhost", "local", "localdomain", "internal", "intranet", "lan",  "home", "corp",
    "private",   "test",  "invalid",     "example",  "onion",    "arpa",
};

/// A public DNS name, as the hosts of a computer are written: lower case, two labels at least,
/// each of `[a-z0-9-]` with no `-` at either end, and a last label of letters (or `xn--`), so no
/// address, wildcard or port is one. Names in a private or reserved zone are not.
pub fn validHost(h: []const u8) bool {
    if (h.len == 0 or h.len > 253) return false;
    var labels: usize = 0;
    var last: []const u8 = "";
    var it = std.mem.splitScalar(u8, h, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
            if (!ok) return false;
        }
        labels += 1;
        last = label;
    }
    if (labels < 2) return false;
    const idn = std.mem.startsWith(u8, last, "xn--");
    if (!idn) for (last) |c| {
        if (c < 'a' or c > 'z') return false;
    };
    for (private_zones) |zone| {
        if (std.mem.eql(u8, last, zone)) return false;
    }
    return true;
}

/// Variables a program, a shell or an interpreter reads to find, load or start code, to know
/// the user, or to choose where its connections go and which certificates it trusts. A secret
/// put in one would change how programs run rather than be read by the one that wants it.
pub const system_env_vars = [_][]const u8{
    "PATH",          "HOME",                "USER",            "SHELL",       "TMPDIR",        "PWD",
    "ENV",           "BASH_ENV",            "NODE_OPTIONS",    "PYTHONPATH",  "PYTHONSTARTUP", "PERL5OPT",
    "PERL5LIB",      "RUBYOPT",             "HTTP_PROXY",      "HTTPS_PROXY", "ALL_PROXY",     "NO_PROXY",
    "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "GIT_SSH_COMMAND",
};

/// A variable that carries a secret: `[A-Z_][A-Z0-9_]*`, and none of `system_env_vars` or of
/// the dynamic loader's (`LD_`, `DYLD_`).
pub fn validEnvVar(s: []const u8) bool {
    if (s.len == 0 or s.len > limits.env_var_bytes) return false;
    if (s[0] >= '0' and s[0] <= '9') return false;
    for (s) |c| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
        if (!ok) return false;
    }
    for (system_env_vars) |name| {
        if (std.mem.eql(u8, s, name)) return false;
    }
    if (std.mem.startsWith(u8, s, "LD_") or std.mem.startsWith(u8, s, "DYLD_")) return false;
    return true;
}

/// A place the boundary swaps a secret into, as its configuration writes it
/// (`helper/boundary/config.zig`): `basic-password`, `path-segment`, or `header:`,
/// `authorization:`, `query:` or `cookie:` and a name.
pub fn validPlace(s: []const u8) bool {
    if (s.len > limits.place_bytes) return false;
    if (std.mem.eql(u8, s, "basic-password") or std.mem.eql(u8, s, "path-segment")) return true;
    const colon = std.mem.findScalar(u8, s, ':') orelse return false;
    const kind = s[0..colon];
    const arg = s[colon + 1 ..];
    if (arg.len == 0) return false;
    const known = std.mem.eql(u8, kind, "header") or std.mem.eql(u8, kind, "authorization") or
        std.mem.eql(u8, kind, "query") or std.mem.eql(u8, kind, "cookie");
    if (!known) return false;
    for (arg) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.';
        if (!ok) return false;
    }
    return true;
}

/// The known beginning of a secret's values: printable ASCII with no space.
pub fn validPrefix(s: []const u8) bool {
    if (s.len == 0 or s.len > limits.prefix_bytes) return false;
    for (s) |c| {
        if (c < 0x21 or c > 0x7e) return false;
    }
    return true;
}

fn validFact(s: []const u8) bool {
    if (s.len == 0 or s.len > limits.fact_bytes) return false;
    if (s[0] < 'a' or s[0] > 'z') return false;
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_';
        if (!ok) return false;
    }
    return true;
}

fn validMatch(s: []const u8, max: usize) bool {
    if (s.len == 0 or s.len > max) return false;
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.' or c == ':' or c == '/';
        if (!ok) return false;
    }
    return true;
}

/// A rule's method: 1 to `limits.method_bytes` capital letters (`core.input.validMethod`).
pub fn validMethod(s: []const u8) bool {
    if (s.len == 0 or s.len > limits.method_bytes) return false;
    for (s) |c| {
        if (c < 'A' or c > 'Z') return false;
    }
    return true;
}

/// A key of a body or a value a field is compared with: 1 to `limits.field_bytes` visible ASCII
/// bytes other than `"` and `\` (`core.input.validFieldText`).
pub fn validFieldText(s: []const u8) bool {
    if (s.len == 0 or s.len > limits.field_bytes) return false;
    for (s) |c| {
        if (c <= 0x20 or c >= 0x7f or c == '"' or c == '\\') return false;
    }
    return true;
}

/// Whether each `%` of `path` is followed by two hexadecimal digits.
fn escapesWhole(path: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, path, i, '%')) |at| : (i = at + 3) {
        if (path.len - at < 3 or !std.ascii.isHex(path[at + 1]) or !std.ascii.isHex(path[at + 2])) return false;
    }
    return true;
}

/// A rule's path prefix as the rules of a computer hold it (`core.input.validRulePath`, never
/// empty here): it starts with a slash and reads the same to every host, with no path parameter,
/// escaped slash or back slash, and no `.` or `..` segment, escaped or not.
pub fn validPrefixPath(path: []const u8) bool {
    if (path.len == 0 or path.len > limits.path_bytes) return false;
    // A request's path is visible ASCII, so a prefix of any other byte could never match one.
    for (path) |c| {
        if (c <= 0x20 or c >= 0x7f or c == '"' or c == '\\') return false;
    }
    if (path[0] != '/' or std.mem.findScalar(u8, path, ';') != null) return false;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, path, i, '%')) |at| : (i = at + 1) {
        if (path.len - at < 3) continue;
        const code = path[at + 1 .. at + 3];
        if (std.ascii.eqlIgnoreCase(code, "2f") or std.ascii.eqlIgnoreCase(code, "5c")) return false;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        var dots: usize = 0;
        var j: usize = 0;
        const only_dots = while (j < seg.len) {
            if (seg[j] == '.') {
                j += 1;
            } else if (seg.len - j >= 3 and seg[j] == '%' and std.ascii.eqlIgnoreCase(seg[j + 1 .. j + 3], "2e")) {
                j += 3;
            } else break false;
            dots += 1;
        } else true;
        if (only_dots and (dots == 1 or dots == 2)) return false;
    }
    return true;
}

/// A file beside the manifest: a plain name of `[a-z0-9_-]` ending in `ext`, so neither `..`, a
/// directory nor an absolute path can be one.
pub fn validFile(s: []const u8, comptime ext: []const u8) bool {
    if (s.len <= ext.len or s.len > limits.file_bytes) return false;
    if (!std.mem.endsWith(u8, s, ext)) return false;
    const stem = s[0 .. s.len - ext.len];
    if (stem[0] == '-' or stem[0] == '_') return false;
    for (stem) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}
