//! What the boundary is told: the computer it serves, the computer's network setting, the hosts
//! whose encrypted connections it ends, where it reaches each host, the one file of roots it
//! checks hosts against, and the computer's secrets.
//!
//! It is JSON. A secret's places are written as short texts: `header:x-api-key`,
//! `authorization:Bearer`, `basic-password`, `query:key`, `cookie:sid`, `path-segment`.
//!
//! The network setting and the attached secrets are the computer's policy, numbered by `epoch`
//! (`network-modes-v2`): the boundary is started with one, and handed each newer one as a whole
//! configuration of its own (`policy.zig`). Every string is copied into the configuration's own
//! memory, and the values of secrets are wiped when it is freed.

const std = @import("std");
const swap = @import("swap.zig");
const match = @import("match.zig");
const net = @import("net.zig");
const rules_mod = @import("rules.zig");

pub const NetworkMode = enum { open, limited, closed };

/// A subscription sign-in of this computer on a model host: a credential of that account is the
/// computer's own (`foreign-credential-on-a-secret-host`).
pub const Subscription = struct { host: []const u8, account: []const u8 };

/// A service of your Mac granted to the computer (`host-service-channel`): its port on the Mac's
/// loopback, the label you gave it, and its grant's id, the number of the policy that made it.
pub const Service = struct { port: u16, name: []const u8 = "", grant: u64 };

/// The most services one computer is granted.
pub const services_max = 8;

const File = struct {
    computer: []const u8,
    /// The policy's number: each change the engine makes to the computer's network setting or
    /// attached secrets has a higher one.
    epoch: u64 = 0,
    mode: NetworkMode = .open,
    allow: []const []const u8 = &.{},
    read: []const []const u8 = &.{},
    /// Hosts whose read requests are held to a model provider's rules (a foreign credential
    /// refused, a whole request parsed before it goes on). Never a reason to reach or read a
    /// host: `allow` and `read` decide that.
    model_hosts: []const []const u8 = &.{},
    resolve: []const struct { host: []const u8, address: []const u8 } = &.{},
    roots: []const u8,
    secrets: []const struct {
        name: []const u8,
        computer: []const u8,
        placeholder: []const u8,
        value: []const u8 = "",
        hosts: []const []const u8 = &.{},
        places: []const []const u8 = &.{},
        /// How many leading bytes of the value are known to anyone, such as the 13 bytes every Anthropic API key starts with.
        known_prefix: usize = 0,
    } = &.{},
    subscriptions: []const Subscription = &.{},
    removal: match.Mode = .runs,
    window: usize = 12,
    /// A compressed reply with a length up to this is held whole and searched before any of it
    /// goes on, so a value in it is replaced and the reply is not cut.
    hold_whole_max: usize = 1024 * 1024,
    tls13_only_inside: bool = false,
    /// The computer's rules (`allow-hold-or-deny`): data the engine issues at this epoch, which
    /// is their rule version.
    rules: []const struct {
        id: []const u8,
        action: []const u8,
        host: []const u8,
        method: ?[]const u8 = null,
        path_prefix: ?[]const u8 = null,
        reason: []const u8 = "",
        /// The tools of a model call a tool rule matches: `any`, `equals` or
        /// `versioned_prefix`, the last two of `tool_kind`. None for a rule that matches requests.
        tool: ?[]const u8 = null,
        tool_kind: []const u8 = "",
        /// The port of the service a service rule decides calls to; 0 for a rule on the
        /// network.
        service: u16 = 0,
        /// The field of a call's body a service rule matches: its key, `equals`, `prefix` or
        /// `suffix`, and the values.
        field: ?struct { key: []const u8, op: []const u8, values: []const []const u8 } = null,
    } = &.{},
    /// The services of your Mac the computer may reach, each on its own channel, in every mode.
    services: []const Service = &.{},
    /// The version the rules are issued at: the engine's policy epoch. 0: the configuration's
    /// own epoch.
    rule_version: u64 = 0,
    /// In a limited computer, whether a host not on the list is held for your answer rather than
    /// refused at once (`limited-ask-unlisted-hosts`). Off unless the engine turns it on.
    ask_unlisted: bool = false,
    /// How long a hold lasts before Ravine ends it (`hold-limit-length`): 90 seconds where the
    /// client is not known.
    hold_limit_ms: u32 = 90_000,
    /// How long a request a yes released waits for its host's address upstream.
    resolve_limit_ms: u32 = 10_000,
};

pub const Resolve = struct { host: []const u8, address: net.Address };

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    computer: []const u8,
    epoch: u64,
    mode: NetworkMode,
    allow: []const []const u8,
    read: []const []const u8,
    model_hosts: []const []const u8,
    resolve: []const Resolve,
    roots: [:0]const u8,
    secrets: []const swap.Secret,
    known_prefix: []const usize,
    subscriptions: []const Subscription,
    removal: match.Mode,
    window: usize,
    hold_whole_max: usize,
    tls13_only_inside: bool,
    rules: []const rules_mod.Rule,
    /// The services granted, at most one per port.
    services: []const Service,
    ask_unlisted: bool,
    /// The version the rules are issued at (`rule_version`): what every decision is stamped with.
    rule_version: u64,
    hold_limit_ms: u32,
    resolve_limit_ms: u32,

    /// Frees the configuration, with every secret's value wiped first.
    pub fn deinit(self: *Config) void {
        for (self.secrets) |s| std.crypto.secureZero(u8, @constCast(s.value));
        self.arena.deinit();
    }

    /// Whether the secret is this computer's, with a value it holds.
    pub fn holds(self: *const Config, s: swap.Secret) bool {
        return s.value.len > 0 and std.mem.eql(u8, s.computer, self.computer);
    }

    pub fn inList(list: []const []const u8, host: []const u8) bool {
        for (list) |h| {
            if (std.ascii.eqlIgnoreCase(h, host)) return true;
        }
        return false;
    }

    /// Whether a secret of this computer may go to `host`. It is swapped in only when the host
    /// is also read: attaching a secret never turns reading on.
    pub fn hostGetsSecret(self: *const Config, host: []const u8) bool {
        for (self.secrets) |s| {
            if (!self.holds(s)) continue;
            if (inList(s.hosts, host)) return true;
        }
        return false;
    }

    /// Whether the boundary ends the encrypted connection to `host`: only a host explicitly
    /// marked read, in every mode (`ending-the-encrypted-connection-v3`). Neither a model host
    /// nor a host an attached secret goes to is read unless it is marked read.
    pub fn isRead(self: *const Config, host: []const u8) bool {
        return inList(self.read, host);
    }

    pub fn addressOf(self: *const Config, host: []const u8) ?net.Address {
        for (self.resolve) |r| {
            if (std.ascii.eqlIgnoreCase(r.host, host)) return r.address;
        }
        return null;
    }
};

pub const Error = error{ OutOfMemory, BadConfig, BadPlace, BadAddress, BadRule };

/// The tools a rule matches, by the name of its match and the kind it names; a kind given to a
/// match that names none, or none given to one that does, is no rule.
fn toolMatchOf(match_name: ?[]const u8, kind: []const u8) Error!rules_mod.ToolMatch {
    const name = match_name orelse {
        if (kind.len > 0) return error.BadRule;
        return .none;
    };
    const Name = enum { any, equals, versioned_prefix };
    return switch (std.meta.stringToEnum(Name, name) orelse return error.BadRule) {
        .any => if (kind.len > 0) error.BadRule else .any,
        .equals => .{ .equals = kind },
        .versioned_prefix => .{ .versioned_prefix = kind },
    };
}

fn parsePlace(text: []const u8) Error!swap.Place {
    if (std.mem.eql(u8, text, "basic-password")) return .basic_password;
    if (std.mem.eql(u8, text, "path-segment")) return .path_segment;
    const colon = std.mem.findScalar(u8, text, ':') orelse return error.BadPlace;
    const kind = text[0..colon];
    const arg = text[colon + 1 ..];
    if (arg.len == 0) return error.BadPlace;
    if (std.mem.eql(u8, kind, "header")) return .{ .header = arg };
    if (std.mem.eql(u8, kind, "authorization")) return .{ .authorization = arg };
    if (std.mem.eql(u8, kind, "query")) return .{ .query = arg };
    if (std.mem.eql(u8, kind, "cookie")) return .{ .cookie = arg };
    return error.BadPlace;
}

/// Wipes every block before it goes back to `inner`. A text that stops being a configuration
/// part-way leaves the values read so far in blocks nothing points at.
const Wiping = struct {
    inner: std.mem.Allocator,

    fn allocator(w: *Wiping) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        return w.inner.rawAlloc(n, alignment, ra);
    }

    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        if (n < mem.len) std.crypto.secureZero(u8, mem[n..]);
        return w.inner.rawResize(mem, alignment, n, ra);
    }

    /// Moves nothing itself: a block the inner allocator moved would be freed unwiped.
    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, mem, alignment, n, ra)) mem.ptr else null;
    }

    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, mem);
        w.inner.rawFree(mem, alignment, ra);
    }
};

pub fn parse(gpa: std.mem.Allocator, text: []const u8) Error!Config {
    var wiping: Wiping = .{ .inner = gpa };
    var arena = std.heap.ArenaAllocator.init(wiping.allocator());
    errdefer arena.deinit();
    const a = arena.allocator();
    // Every string copied: a value never stays in the caller's text, which the caller wipes.
    const file = std.json.parseFromSliceLeaky(File, a, text, .{ .ignore_unknown_fields = false, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadConfig,
    };
    const resolve = try a.alloc(Resolve, file.resolve.len);
    for (file.resolve, resolve) |r, *out| {
        out.* = .{ .host = r.host, .address = net.Address.parse(r.address) orelse return error.BadAddress };
    }
    const secrets = try a.alloc(swap.Secret, file.secrets.len);
    const known = try a.alloc(usize, file.secrets.len);
    for (file.secrets, secrets, known) |s, *out, *k| {
        const places = try a.alloc(swap.Place, s.places.len);
        for (s.places, places) |p, *place| place.* = try parsePlace(p);
        out.* = .{ .name = s.name, .computer = s.computer, .placeholder = s.placeholder, .value = s.value, .hosts = s.hosts, .places = places };
        k.* = s.known_prefix;
    }
    if (file.rules.len > rules_mod.rules_max) return error.BadRule;
    const rules = try a.alloc(rules_mod.Rule, file.rules.len);
    for (file.rules, rules) |r, *out| {
        out.* = .{
            .id = r.id,
            .action = rules_mod.Action.parse(r.action) orelse return error.BadRule,
            .host = r.host,
            .method = r.method,
            .path_prefix = r.path_prefix,
            .reason = r.reason,
            .tool = try toolMatchOf(r.tool, r.tool_kind),
            .service = r.service,
            .field = if (r.field) |f| .{
                .key = f.key,
                .op = rules_mod.FieldOp.parse(f.op) orelse return error.BadRule,
                .values = f.values,
            } else null,
        };
        if (!out.valid()) return error.BadRule;
        if (out.path_prefix) |p| {
            var norm_buf: [rules_mod.path_max + 1]u8 = undefined;
            if (rules_mod.normalizePath(p, &norm_buf, .segments)) |norm| {
                out.normalized_prefix = try a.dupe(u8, norm);
            }
        }
    }
    if (file.services.len > services_max) return error.BadConfig;
    for (file.services, 0..) |sv, i| {
        if (sv.port < rules_mod.service_port_min or sv.grant == 0) return error.BadConfig;
        for (file.services[0..i]) |earlier| if (earlier.port == sv.port) return error.BadConfig;
    }
    // Everything is allocated before the arena is handed over: an allocation after would grow
    // the copy left behind, and what it took would never be freed.
    const roots = try a.dupeSentinel(u8, file.roots, 0);
    // `wiping` ends with this call; the blocks are the inner allocator's own, and `deinit` wipes
    // the values it can now reach.
    arena.child_allocator = gpa;
    return .{
        .arena = arena,
        .computer = file.computer,
        .epoch = file.epoch,
        .mode = file.mode,
        .allow = file.allow,
        .read = file.read,
        .model_hosts = file.model_hosts,
        .resolve = resolve,
        .roots = roots,
        .secrets = secrets,
        .known_prefix = known,
        .subscriptions = file.subscriptions,
        .removal = file.removal,
        .window = file.window,
        .hold_whole_max = file.hold_whole_max,
        .tls13_only_inside = file.tls13_only_inside,
        .rules = rules,
        .services = file.services,
        .ask_unlisted = file.ask_unlisted,
        .rule_version = if (file.rule_version == 0) file.epoch else file.rule_version,
        .hold_limit_ms = file.hold_limit_ms,
        .resolve_limit_ms = file.resolve_limit_ms,
    };
}

test "a configuration is read, with its secrets' places" {
    const text =
        \\{"computer":"c1","mode":"limited","allow":["github.com"],"read":["registry.npmjs.org"],
        \\ "model_hosts":["api.anthropic.com"],"resolve":[{"host":"api.anthropic.com","address":"127.0.0.1:9443"}],
        \\ "roots":"/tmp/roots.pem","removal":"whole",
        \\ "secrets":[{"name":"anthropic","computer":"c1","placeholder":"sk-ant-
    ++ "api03-ph\",\"value\":\"sk-ant-" ++ "api03-real\",\n" ++
        \\   "hosts":["api.anthropic.com"],"places":["header:x-api-key","authorization:Bearer","basic-password","query:key","cookie:sid","path-segment"],"known_prefix":13}]}
    ;
    var cfg = try parse(std.testing.allocator, text);
    defer cfg.deinit();
    try std.testing.expectEqual(NetworkMode.limited, cfg.mode);
    try std.testing.expectEqual(match.Mode.whole, cfg.removal);
    try std.testing.expectEqual(@as(usize, 6), cfg.secrets[0].places.len);
    try std.testing.expectEqualStrings("x-api-key", cfg.secrets[0].places[0].header);
    // Only the host marked read is read: neither a model host nor a host a secret goes to is.
    try std.testing.expect(cfg.isRead("registry.npmjs.org") and !cfg.isRead("github.com"));
    try std.testing.expect(cfg.hostGetsSecret("api.anthropic.com") and !cfg.isRead("api.anthropic.com"));
    try std.testing.expectEqual(@as(u16, 9443), cfg.addressOf("API.anthropic.com").?.port);
    try std.testing.expectError(error.BadConfig, parse(std.testing.allocator, "{\"computer\":1}"));
    try std.testing.expectError(error.BadPlace, parse(std.testing.allocator, "{\"computer\":\"c\",\"roots\":\"r\",\"secrets\":[{\"name\":\"n\",\"computer\":\"c\",\"placeholder\":\"p\",\"places\":[\"body\"]}]}"));
}

test "a configuration carries its rules and whether it asks on unlisted hosts, and refuses a rule it cannot read" {
    var cfg = try parse(std.testing.allocator,
        \\{"computer":"c1","epoch":4,"mode":"limited","roots":"r","ask_unlisted":true,"hold_limit_ms":5000,
        \\ "rules":[{"id":"r1","action":"deny","host":"noisy.example"},{"id":"r2","action":"hold","host":"api.example.com","method":"POST","path_prefix":"/v1/charges","reason":"charges"}]}
    );
    defer cfg.deinit();
    try std.testing.expect(cfg.ask_unlisted);
    try std.testing.expectEqual(@as(u32, 5000), cfg.hold_limit_ms);
    try std.testing.expectEqual(@as(usize, 2), cfg.rules.len);
    try std.testing.expectEqualStrings("/v1/charges", cfg.rules[1].path_prefix orelse "");
    try std.testing.expectError(error.BadRule, parse(std.testing.allocator,
        \\{"computer":"c1","roots":"r","rules":[{"id":"r1","action":"block","host":"x.example"}]}
    ));
    try std.testing.expectError(error.BadRule, parse(std.testing.allocator,
        \\{"computer":"c1","roots":"r","rules":[{"id":"r1","action":"deny","host":"X.example"}]}
    ));
}

test "a configuration carries its tool rules, and refuses one that names a method or a kind it does not take" {
    var cfg = try parse(std.testing.allocator,
        \\{"computer":"c1","epoch":4,"mode":"limited","roots":"r","rules":[
        \\ {"id":"s","action":"allow","host":"api.anthropic.com","tool":"versioned_prefix","tool_kind":"web_search_"},
        \\ {"id":"f","action":"hold","host":"api.anthropic.com","tool":"equals","tool_kind":"web_fetch_20250910","reason":"Fetch?"},
        \\ {"id":"a","action":"deny","host":"api.anthropic.com","tool":"any"}]}
    );
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 3), cfg.rules.len);
    try std.testing.expectEqualStrings("web_search_", cfg.rules[0].tool.versioned_prefix);
    try std.testing.expectEqualStrings("web_fetch_20250910", cfg.rules[1].tool.equals);
    try std.testing.expect(cfg.rules[2].isTool() and !cfg.rules[2].narrow());
    for ([_][]const u8{
        \\{"computer":"c1","roots":"r","rules":[{"id":"t","action":"deny","host":"x.example","tool":"every"}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"t","action":"deny","host":"x.example","tool":"equals"}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"t","action":"deny","host":"x.example","tool":"any","tool_kind":"x"}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"t","action":"deny","host":"x.example","tool_kind":"x"}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"t","action":"deny","host":"x.example","method":"POST","tool":"any"}]}
        ,
    }) |bad| try std.testing.expectError(error.BadRule, parse(std.testing.allocator, bad));
}

test "a configuration carries its services and its service rules, and refuses one it cannot read" {
    var cfg = try parse(std.testing.allocator,
        \\{"computer":"c1","epoch":7,"mode":"closed","roots":"r",
        \\ "services":[{"port":11434,"name":"ollama","grant":5}],
        \\ "rules":[{"id":"tags","action":"allow","host":"","service":11434,"method":"GET","path_prefix":"/api/tags"},
        \\  {"id":"chat","action":"allow","host":"","service":11434,"method":"POST","path_prefix":"/api/chat","field":{"key":"model","op":"prefix","values":["llama3:","qwen2.5:"]}}]}
    );
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.services.len);
    try std.testing.expectEqual(@as(u16, 11434), cfg.services[0].port);
    try std.testing.expectEqual(@as(u64, 5), cfg.services[0].grant);
    try std.testing.expectEqualStrings("ollama", cfg.services[0].name);
    try std.testing.expect(cfg.rules[0].isService() and cfg.rules[0].field == null);
    const f = cfg.rules[1].field orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(rules_mod.FieldOp.prefix, f.op);
    try std.testing.expectEqualStrings("qwen2.5:", f.values[1]);
    for ([_][]const u8{
        // A service rule that names a host, one below 1024, a field on a rule on the network,
        // a field with no value, an unknown comparison, a tool on a service rule.
        \\{"computer":"c1","roots":"r","rules":[{"id":"x","action":"allow","host":"x.example","service":11434}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"x","action":"allow","host":"","service":80}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"x","action":"allow","host":"x.example","field":{"key":"model","op":"equals","values":["a"]}}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"x","action":"allow","host":"","service":11434,"field":{"key":"model","op":"equals","values":[]}}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"x","action":"allow","host":"","service":11434,"field":{"key":"model","op":"like","values":["a"]}}]}
        ,
        \\{"computer":"c1","roots":"r","rules":[{"id":"x","action":"deny","host":"","service":11434,"tool":"any"}]}
        ,
    }) |bad| try std.testing.expectError(error.BadRule, parse(std.testing.allocator, bad));
    // Two services on one port, and one below 1024.
    try std.testing.expectError(error.BadConfig, parse(std.testing.allocator,
        \\{"computer":"c1","roots":"r","services":[{"port":11434,"grant":1},{"port":11434,"grant":2}]}
    ));
    try std.testing.expectError(error.BadConfig, parse(std.testing.allocator,
        \\{"computer":"c1","roots":"r","services":[{"port":80,"grant":1}]}
    ));
}

/// Tells when a block is freed with the secret still in it.
const Spy = struct {
    inner: std.mem.Allocator,
    secret: []const u8,
    leaked: bool = false,

    fn allocator(s: *@This()) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, n: usize, align_val: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *@This() = @ptrCast(@alignCast(ctx));
        return s.inner.rawAlloc(n, align_val, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, align_val: std.mem.Alignment, n: usize, ra: usize) bool {
        const s: *@This() = @ptrCast(@alignCast(ctx));
        return s.inner.rawResize(mem, align_val, n, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, align_val: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const s: *@This() = @ptrCast(@alignCast(ctx));
        return s.inner.rawRemap(mem, align_val, n, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, align_val: std.mem.Alignment, ra: usize) void {
        const s: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, mem, s.secret) != null) s.leaked = true;
        s.inner.rawFree(mem, align_val, ra);
    }
};

test "config.parse wipes secret values on validation error before freeing" {
    var spy: Spy = .{ .inner = std.testing.allocator, .secret = "VAL-secret-wiped-on-err-123456" };
    // Invalid place triggers error.BadPlace after JSON parsing copied the secret value into the arena.
    try std.testing.expectError(error.BadPlace, parse(spy.allocator(),
        \\{"computer":"c1","roots":"r","secrets":[{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-secret-wiped-on-err-123456","hosts":["a.example"],"places":["unknown:place"]}]}
    ));
    try std.testing.expect(!spy.leaked);
}

test "a configuration that is not one leaves no secret's value in the memory it frees" {
    var spy: Spy = .{ .inner = std.testing.allocator, .secret = "VAL-secret-wiped-on-err-123456" };
    // The value is read before the key the configuration does not know, and before the text ends.
    for ([_][]const u8{
        \\{"computer":"c1","roots":"r","secrets":[{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-secret-wiped-on-err-123456","hosts":["a.example"]}],"later":1}
        ,
        \\{"computer":"c1","roots":"r","secrets":[{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-secret-wiped-on-err-123456"
        ,
    }) |bad| {
        try std.testing.expectError(error.BadConfig, parse(spy.allocator(), bad));
        try std.testing.expect(!spy.leaked);
    }
}
