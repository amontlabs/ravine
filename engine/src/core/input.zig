//! The one way into the core (`engine-inputs`). Calls, driver results, observations and the
//! clock all pass `validate`, which caps every field and returns an `Input`, the only type the
//! core accepts. This is the only file that builds an `Input`; the source check refuses any other.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const effects = @import("effects.zig");
const limits = @import("limits.zig");

/// What `secrets.add` brings into the core: everything but the secret's value, which stays with
/// the transport and the secret store and is never part of an input, the state or an event.
pub const SecretMeta = api.SealedSecretAdd;

/// A mutating call, by group and action.
pub const Call = union(enum(u8)) {
    computers_setup: api.Setup = 1,
    computers_start: api.ComputerRef = 2,
    computers_stop: api.ComputerRef = 3,
    computers_pause: api.ComputerRef = 4,
    computers_resume: api.ComputerRef = 5,
    computers_drop: api.ComputerRef = 6,
    network_set_mode: api.SetMode = 7,
    network_allow_host: api.HostChange = 8,
    network_revoke_host: api.HostChange = 9,
    secrets_add: SecretMeta = 10,
    secrets_attach: api.Attach = 11,
    secrets_detach: api.Detach = 12,
    secrets_delete: api.SecretRef = 13,
    checkpoints_create: api.CheckpointCreate = 14,
    checkpoints_restore: api.Restore = 15,
    checkpoints_fork: api.Fork = 16,
    links_approve: api.LinkRef = 17,
    links_deny: api.LinkRef = 18,
    ports_open: api.PortOpen = 19,
    ports_close: api.PortRef = 20,
    ports_grant: api.PortRange = 35,
    ports_revoke: api.PortRange = 36,
    network_read_host: api.HostChange = 21,
    network_unread_host: api.HostChange = 22,
    network_add_rule: api.RuleAdd = 23,
    network_remove_rule: api.RuleRef = 24,
    network_ask_unlisted: api.AskUnlisted = 25,
    network_answer_ask: api.AskAnswer = 26,
    network_dismiss_ask: api.AskDismiss = 27,
    extensions_install: api.SealedExtensionChange = 28,
    extensions_disable: api.ExtensionOnComputer = 29,
    extensions_enable: api.SealedExtensionChange = 30,
    extensions_remove: api.ExtensionRemove = 31,
    computers_import: api.ImportFiles = 32,
    network_grant_service: api.ServiceGrantChange = 33,
    network_revoke_service: api.ServiceRef = 34,
};

/// One thing an extension's install or enable adds to a computer that it lacks.
pub const ExtensionItem = union(enum(u8)) {
    host: api.Host = 1,
    read_host: api.Host = 2,
    /// A rule of the extension's manifest, as the computer holds it: its `extension` names the
    /// extension.
    rule: api.Rule = 3,
};

/// One part of an extension's change staged before the change is asked for: an install or an
/// enable adds more than one input of the log holds, so the engine stages each thing it adds as
/// an input of its own, numbered `index` of `total`, then hands the core the call. Only the
/// engine makes one, from the manifest it holds; no client frame decodes as one.
pub const ExtensionPart = struct {
    computer: ids.ComputerId,
    id: api.ExtensionId,
    /// The digest of the manifest the parts were read from.
    digest: [32]u8,
    index: u16,
    total: u16,
    item: ExtensionItem,
};

pub const Register = struct { origin: api.CallerOrigin };

pub const Request = struct {
    origin: api.CallerOrigin,
    /// The history the caller's session belongs to.
    history: ids.HistoryId,
    session: ids.SessionId,
    number: u64,
    /// SHA-256 of the call as the core holds it, so a repeat with other content is told apart.
    content_hash: [32]u8,
    call: Call,
};

/// A program inside a computer asked to open a URL in your Mac's browser, as its helper reports
/// it. The helper says nothing of a callback port: the core reads it from the URL itself.
pub const AskedLink = struct {
    computer: ids.ComputerId,
    /// The generation of the helper that reports it.
    helper_gen: u32,
    url: api.Url,
};

/// A link once validated: `callback_port` is the loopback port of its `redirect_uri`, read from
/// the URL by `callbackPort`, when it has one.
pub const LinkRequested = struct {
    computer: ids.ComputerId,
    helper_gen: u32,
    url: api.Url,
    callback_port: ?u16,
};

/// The helper of generation `helper_gen` of `computer` is gone.
pub const ComputerExited = struct { computer: ids.ComputerId, helper_gen: u32 };

/// A request or connection of `computer` is held for your answer, as its helper reports it.
pub const Held = struct {
    computer: ids.ComputerId,
    helper_gen: u32,
    fingerprint: [32]u8,
    host: api.Host,
    port: u16,
    method: api.RuleMethod,
    path: api.RulePath,
    body_sha256: ?[32]u8,
    rule_version: u64,
    /// How many copies of the request the helper holds now, this one with them: told again, it
    /// is the same count, so a request told twice is never counted twice.
    copies: u16 = 1,
    /// The id of the rule that holds it; empty when asking on unlisted hosts does.
    rule: api.RuleId = .{},
    /// The kind of the tool a tool rule holds it for; empty otherwise.
    tool: api.ToolKind = .{},
    /// The port of the service on your Mac a held call goes to; 0 for a request on the network,
    /// which names its host. A held call to a service names no host.
    service: u16 = 0,
};

/// The yes of line `line` was spent, or used up by a deny: the line is done.
pub const YesSpent = struct { computer: ids.ComputerId, helper_gen: u32, fingerprint: [32]u8, line: u32 };

/// How a held request ended without going on.
pub const HoldEnd = enum(u8) { limit = 1, closed = 2, stopped = 3, rule = 4, you = 5, other_copy = 6 };

/// A held request ended without going on: its line stays open. Or a rule decided it, whichever way, and
/// its line closes.
pub const HoldEnded = struct { computer: ids.ComputerId, helper_gen: u32, fingerprint: [32]u8, how: HoldEnd };

/// The engine's connection to the helper of generation `helper_gen` of `computer` was opened,
/// or opened again: every answer the helper has not confirmed can be sent to it now.
pub const HelperListening = struct { computer: ids.ComputerId, helper_gen: u32 };

/// The TCP ports a program in `computer` listens on, as its helper of generation `helper_gen`
/// reports them: lowest first, each once, none 0. A report says nothing the computer could not
/// lie about: it never opens a port by itself (`grant-needs-a-fact-or-you`).
pub const ListenersSeen = struct {
    computer: ids.ComputerId,
    helper_gen: u32,
    listeners: api.List(api.Listener, limits.listeners_per_computer),
};

/// The helper of generation `helper_gen` of `computer` answered that it holds the computer paused.
/// `cause` is why it paused it by itself, as it says with the answer; null when it named none.
pub const ComputerPaused = struct { computer: ids.ComputerId, helper_gen: u32, cause: ?api.PauseCause };

/// Names what a helper says until it is told that the engine has it: the computer and the generation
/// of the helper, and the number the helper gave it, or the port whose sign-in is done. It goes
/// beside the observation, never into the log.
pub const Said = struct { computer: ids.ComputerId, helper_gen: u32, n: u64 = 0, port: ?ids.PortId = null };

/// What a driver saw without being asked, as it reports it.
pub const RawObservation = union(enum(u8)) {
    link_requested: AskedLink = 1,
    /// A one-shot callback port forwarded its one response.
    port_finished: api.PortRef = 2,
    computer_exited: ComputerExited = 3,
    held: Held = 4,
    yes_spent: YesSpent = 5,
    hold_ended: HoldEnded = 6,
    helper_listening: HelperListening = 7,
    listeners_seen: ListenersSeen = 8,
    computer_paused: ComputerPaused = 9,
};

/// What a driver saw without being asked, once validated.
pub const Observation = union(enum(u8)) {
    link_requested: LinkRequested = 1,
    port_finished: api.PortRef = 2,
    computer_exited: ComputerExited = 3,
    held: Held = 4,
    yes_spent: YesSpent = 5,
    hold_ended: HoldEnded = 6,
    helper_listening: HelperListening = 7,
    listeners_seen: ListenersSeen = 8,
    computer_paused: ComputerPaused = 9,
};

pub const Clock = struct { awake_ns: u64 };

pub const Body = union(enum(u8)) {
    register: Register = 1,
    request: Request = 2,
    driver: effects.DriverResult = 3,
    observation: Observation = 4,
    clock: Clock = 5,
    extension_part: ExtensionPart = 6,
};

const Seal = enum(u8) { validated = 1 };

/// A validated input. Only `validate` and `fromLog` build one.
pub const Input = struct {
    seal: Seal,
    body: Body,
};

/// A message as it arrived on the engine's socket, once the transport checked its frame and
/// sealed its body with `api.seal`: a secret's value never reaches the core, only its digest.
pub const Frame = struct {
    origin: api.CallerOrigin,
    header: api.Header,
    /// The `api.SealedRequest` of a request; empty for a register.
    sealed: []const u8,
};

pub const Raw = union(enum) {
    frame: Frame,
    driver: effects.DriverResult,
    observation: RawObservation,
    clock: Clock,
    /// Made by the engine from a manifest it holds, never read from a socket.
    extension_part: ExtensionPart,
};

pub const ValidationError = error{
    InvalidInput,
    InvalidHost,
    VersionUnsupported,
};

/// The named failure a client is told for a refused input.
pub fn refusal(err: ValidationError) api.ErrorCode {
    return switch (err) {
        error.InvalidInput => .invalid_input,
        error.InvalidHost => .invalid_host,
        error.VersionUnsupported => .version_unsupported,
    };
}

pub fn validate(raw: *const Raw) ValidationError!Input {
    var out: Input = .{ .seal = .validated, .body = undefined };
    switch (raw.*) {
        .frame => |*frame| try fromFrameInto(frame, &out.body),
        .driver => |d| out.body = .{ .driver = d },
        .observation => |*o| try observedInto(o, &out.body),
        .clock => |c| out.body = .{ .clock = c },
        .extension_part => |*p| out.body = .{ .extension_part = p.* },
    }
    try check(&out.body, false);
    return out;
}

fn observedInto(o: *const RawObservation, out: *Body) ValidationError!void {
    out.* = .{ .observation = undefined };
    const dst = api.caseOf(Body, "observation", out);
    switch (o.*) {
        .link_requested => |*l| {
            const cb = try callbackPort(try text(&l.url));
            dst.* = .{ .link_requested = undefined };
            const lr = api.caseOf(Observation, "link_requested", dst);
            lr.computer = l.computer;
            lr.helper_gen = l.helper_gen;
            lr.url = l.url;
            lr.callback_port = cb;
        },
        .port_finished => |p| dst.* = .{ .port_finished = p },
        .computer_exited => |e| dst.* = .{ .computer_exited = e },
        .held => |*h| dst.* = .{ .held = h.* },
        .yes_spent => |y| dst.* = .{ .yes_spent = y },
        .hold_ended => |e| dst.* = .{ .hold_ended = e },
        .helper_listening => |l| dst.* = .{ .helper_listening = l },
        .computer_paused => |p| dst.* = .{ .computer_paused = p },
        .listeners_seen => |*l| dst.* = .{ .listeners_seen = l.* },
    }
}

/// Builds the input a slot of the engine's log holds. The slot passed `validate` when it was
/// written; it passes the same checks again, but for the one an older build did not make
/// (`PublicPort`).
pub fn fromLog(body: *const Body) ValidationError!Input {
    try check(body, true);
    return .{ .seal = .validated, .body = body.* };
}

fn fromFrameInto(frame: *const Frame, out: *Body) ValidationError!void {
    if (std.mem.indexOfScalar(u16, &api.versions_read, frame.header.version) == null) {
        return error.VersionUnsupported;
    }
    switch (frame.header.kind) {
        .register => {
            if (frame.header.session != 0 or frame.header.number != 0) return error.InvalidInput;
            if (frame.header.body_size != 0 or frame.sealed.len != 0) return error.InvalidInput;
            out.* = .{ .register = .{ .origin = frame.origin } };
        },
        .request => {
            if (frame.header.session == 0 or frame.header.number == 0) return error.InvalidInput;
            var wire: api.SealedRequest = undefined;
            api.decodeAll(api.SealedRequest, frame.sealed, &wire) catch |err| switch (err) {
                error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.InvalidInput,
            };
            out.* = .{ .request = undefined };
            const req = api.caseOf(Body, "request", out);
            req.origin = frame.origin;
            req.history = wire.history;
            req.session = ids.make(ids.SessionId, frame.header.session);
            req.number = frame.header.number;
            mutationInto(&wire.call, &req.call);
            req.content_hash = callDigest(&req.call);
        },
        .hello, .welcome, .registered, .reply, .read, .state, .follow, .events, .resync, .error_msg, .stop_engine => return error.InvalidInput,
    }
}

/// SHA-256 of the call as its caller sent it: without the count of parts the engine staged for an
/// extension's change, which it counts again for a repeat, from a state that may have changed
/// since. A repeat is told apart by what its caller asked, never by what the engine staged.
fn callDigest(call: *Call) [32]u8 {
    switch (call.*) {
        .extensions_install, .extensions_enable => |*c| {
            const saved = c.total;
            c.total = 0;
            const digest = api.digest(Call, call);
            c.total = saved;
            return digest;
        },
        .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import => return api.digest(Call, call),
        .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host => return api.digest(Call, call),
        .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask => return api.digest(Call, call),
        .network_grant_service, .network_revoke_service => return api.digest(Call, call),
        .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete => return api.digest(Call, call),
        .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny, .ports_open, .ports_close => return api.digest(Call, call),
        .ports_grant, .ports_revoke, .extensions_disable, .extensions_remove => return api.digest(Call, call),
    }
}

/// Writes the core's form of a mutating call directly into `out`. A request holds nothing else:
/// a read does not decode as one (`api.MutationCall`).
fn mutationInto(wire: *const api.SealedCall, out: *Call) void {
    const GTag = std.meta.Tag(api.SealedCall);
    const gtag = api.tagOf(api.SealedCall, wire);
    inline for (@typeInfo(api.SealedCall).@"union".field_names, @typeInfo(api.SealedCall).@"union".field_types) |gname, G| {
        if (gtag == @field(GTag, gname)) {
            const g = api.constCaseOf(api.SealedCall, gname, wire);
            const ATag = std.meta.Tag(G);
            const atag = api.tagOf(G, g);
            inline for (@typeInfo(G).@"union".field_names) |aname| {
                if (atag == @field(ATag, aname)) {
                    const cname = gname ++ "_" ++ aname;
                    out.* = @unionInit(Call, cname, undefined);
                    api.caseOf(Call, cname, out).* = api.constCaseOf(G, aname, g).*;
                    return;
                }
            }
        }
    }
}

fn check(body: *const Body, comptime from_log: bool) ValidationError!void {
    switch (body.*) {
        .register => {},
        .request => |*r| {
            if (ids.raw(r.session) == 0 or r.number == 0) return error.InvalidInput;
            try checkCall(&r.call, from_log);
        },
        .driver => |d| {
            if (ids.raw(d.effect) == 0 or ids.raw(d.op) == 0) return error.InvalidInput;
        },
        .observation => |*o| switch (o.*) {
            .link_requested => |*l| {
                const url = try text(&l.url);
                if (!validUrl(url)) return error.InvalidInput;
                // The port is the URL's, never one a computer names apart from it. `validate`
                // just derived `callback_port` via `callbackPort`; `fromLog` re-verifies it.
                if (comptime from_log) {
                    if (try callbackPortWith(url, .any) != l.callback_port) return error.InvalidInput;
                }
            },
            .port_finished, .computer_exited, .yes_spent, .hold_ended, .helper_listening, .computer_paused => {},
            .listeners_seen => |*l| {
                const ports = l.listeners.checkedSlice() orelse return error.InvalidInput;
                // Lowest first, each once: a listener is told apart by its port alone.
                for (ports, 0..) |p, i| {
                    if (p.port == 0) return error.InvalidInput;
                    if (i > 0 and ports[i - 1].port >= p.port) return error.InvalidInput;
                }
            },
            .held => |*h| {
                // A held call to a service names its port and no host; any other names a host.
                if (h.service != 0) {
                    if ((try text(&h.host)).len != 0 or h.port != 0) return error.InvalidInput;
                } else if (!validHeldHost(try text(&h.host))) return error.InvalidHost;
                if (!validHeldMethod(try text(&h.method))) return error.InvalidInput;
                if (!validShownText(try text(&h.path))) return error.InvalidInput;
                const rule = try text(&h.rule);
                if (rule.len > 0 and !validRuleId(rule)) return error.InvalidInput;
                if (!validRuleText(try text(&h.tool))) return error.InvalidInput;
            },
        },
        .clock => {},
        .extension_part => |*p| try checkPart(p),
    }
}

/// A part names an extension, is one of at most `limits.extension_items`, and adds a host the
/// boundary takes, or a rule of that extension held to every rule's checks.
fn checkPart(p: *const ExtensionPart) ValidationError!void {
    if (!validExtensionId(try text(&p.id))) return error.InvalidInput;
    if (p.total == 0 or p.total > limits.extension_items or p.index >= p.total) return error.InvalidInput;
    switch (p.item) {
        .host, .read_host => |*h| if (!validHost(try text(h))) return error.InvalidHost,
        .rule => |*r| {
            try checkExtensionRule(r);
            if (!r.extension.eql(&p.id)) return error.InvalidInput;
        },
    }
}

/// An extension's id, as its manifest has it: 1 to 64 bytes of `[a-z0-9-]`.
pub fn validExtensionId(id: []const u8) bool {
    if (id.len == 0 or id.len > api.ExtensionId.capacity) return false;
    for (id) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

/// A rule an extension brings: every check of a rule you add, but that it names its extension.
pub fn checkExtensionRule(r: *const api.Rule) ValidationError!void {
    try checkRuleText(r);
    if (!validExtensionId(try text(&r.extension))) return error.InvalidInput;
}

/// The bytes of a text field, refusing a length past its bound before anything reads it.
fn text(t: anytype) ValidationError![]const u8 {
    return t.checkedSlice() orelse error.InvalidInput;
}

fn checkCall(call: *const Call, from_log: bool) ValidationError!void {
    switch (call.*) {
        .computers_setup => |*a| {
            try checkName(try text(&a.name));
            if (a.copy_in) |*spec| try checkImport(spec);
        },
        .computers_import => |*a| try checkImport(&a.spec),
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {},
        .network_set_mode, .network_ask_unlisted => {},
        .network_add_rule => |*a| {
            try checkRule(&a.rule);
            // Held to more than a rule in the log is: an engine that refused one there would not
            // start on the data of a build that took it.
            if (!from_log and !inARequestPath(try text(&a.rule.path))) return error.InvalidInput;
        },
        .network_remove_rule => |*a| {
            if (!validRuleId(try text(&a.id))) return error.InvalidInput;
        },
        .network_answer_ask => |a| {
            if (a.line == 0) return error.InvalidInput;
        },
        .network_dismiss_ask => |a| {
            if (a.line == 0) return error.InvalidInput;
        },
        .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host => |*a| {
            if (!validHost(try text(&a.host))) return error.InvalidHost;
        },
        // The port is the core's to refuse, by name (`invalid_port`); the label is checked here.
        .network_grant_service => |*a| if (!validServiceName(try text(&a.name))) return error.InvalidInput,
        .network_revoke_service => {},
        .secrets_add => |*a| {
            if (!validSecretName(try text(&a.name))) return error.InvalidInput;
            const hosts = a.allowed_hosts.checkedSlice() orelse return error.InvalidInput;
            for (hosts, 0..) |*host, i| {
                if (!validHost(try text(host))) return error.InvalidHost;
                for (hosts[0..i]) |*earlier| {
                    if (earlier.eql(host)) return error.InvalidInput;
                }
            }
        },
        .secrets_attach => |*a| {
            if (!validEnvVar(try text(&a.env_var))) return error.InvalidInput;
        },
        .secrets_detach, .secrets_delete => {},
        .checkpoints_create => |*a| if (a.label) |*label| {
            if (!validLabel(try text(label))) return error.InvalidInput;
        },
        .checkpoints_restore => |a| {
            if (ids.raw(a.checkpoint) == 0) return error.InvalidInput;
        },
        .checkpoints_fork => |*a| {
            if (ids.raw(a.checkpoint) == 0) return error.InvalidInput;
            try checkName(try text(&a.name));
        },
        .links_approve, .links_deny => {},
        // A forward names the computer's port; the preview proxy names none.
        .ports_open => |a| switch (a.kind) {
            .forward, .oneshot_callback => if (a.guest_port == 0) return error.InvalidInput,
            .preview => if (a.guest_port != 0) return error.InvalidInput,
        },
        .ports_close => {},
        .ports_grant, .ports_revoke => |a| {
            if (a.first < api.grant_port_min or a.first > a.last) return error.InvalidInput;
        },
        .extensions_install, .extensions_enable => |*a| {
            if (!validExtensionId(try text(&a.id))) return error.InvalidInput;
            if (a.total > limits.extension_items) return error.InvalidInput;
        },
        .extensions_disable => |*a| if (!validExtensionId(try text(&a.id))) return error.InvalidInput,
        .extensions_remove => |*a| if (!validExtensionId(try text(&a.id))) return error.InvalidInput,
    }
}

fn checkRule(r: *const api.Rule) ValidationError!void {
    try checkRuleText(r);
    // A rule you add names no extension: only enabling an extension adds one that does.
    if ((try text(&r.extension)).len != 0) return error.InvalidInput;
}

/// What every rule is held to, whoever brings it.
fn checkRuleText(r: *const api.Rule) ValidationError!void {
    const id = try text(&r.id);
    // `ask-<line>` names the rule an answer to an ask adds, so no other rule takes it.
    if (!validRuleId(id) or std.mem.startsWith(u8, id, ask_rule_prefix)) return error.InvalidInput;
    try checkTarget(r);
    if (!validMethod(try text(&r.method), true)) return error.InvalidInput;
    if (!validRulePath(try text(&r.path))) return error.InvalidInput;
    if (!validRuleText(try text(&r.reason))) return error.InvalidInput;
    try checkToolMatch(r);
    try checkFieldMatch(r);
}

/// A rule names exactly one of a host and a service. A service rule names a port a service may
/// be granted on, no host and no tool: a channel to a service is not the network.
fn checkTarget(r: *const api.Rule) ValidationError!void {
    if (r.service == 0) {
        if (!validHost(try text(&r.host))) return error.InvalidHost;
        return;
    }
    if (r.service < service_port_min or (try text(&r.host)).len != 0) return error.InvalidInput;
    switch (r.tool) {
        .none => {},
        .any, .equals, .versioned_prefix => return error.InvalidInput,
    }
}

/// A field match is on a service rule alone, and names a key and 1 to `api.field_values_max`
/// values, each of `validFieldText`.
pub fn checkFieldMatch(r: *const api.Rule) ValidationError!void {
    const f = if (r.field) |*f| f else return;
    if (r.service == 0) return error.InvalidInput;
    if (!validFieldText(try text(&f.key))) return error.InvalidInput;
    const values = f.values.checkedSlice() orelse return error.InvalidInput;
    if (values.len == 0) return error.InvalidInput;
    for (values) |*v| if (!validFieldText(try text(v))) return error.InvalidInput;
}

/// A body field's key or a value a rule compares it with: 1 to 64 bytes, each visible ASCII
/// other than `"` and `\`, so a frame, a lease and the record carry it as it is.
pub fn validFieldText(t: []const u8) bool {
    if (t.len == 0 or t.len > api.FieldKey.capacity) return false;
    for (t) |c| if (c <= 0x20 or c >= 0x7f or c == '"' or c == '\\') return false;
    return true;
}

/// The lowest port of your Mac a service may be granted on: below it, only a privileged program
/// listens.
pub const service_port_min: u16 = 1024;

/// A service's label: 1 to 32 bytes of lowercase letters, digits and `-`, starting with a
/// letter.
pub fn validServiceName(name: []const u8) bool {
    if (name.len == 0 or name.len > api.ServiceName.capacity) return false;
    if (!std.ascii.isLower(name[0])) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    }
    return true;
}

/// A rule that matches tools names a kind of 1 to 64 visible bytes, or none for `any`, and no
/// method or path: it matches a model call's tools, not its request line.
pub fn checkToolMatch(r: *const api.Rule) ValidationError!void {
    switch (r.tool) {
        .none => return,
        .any => {},
        .equals, .versioned_prefix => |*k| if (!validToolKind(try text(k))) return error.InvalidInput,
    }
    if ((try text(&r.method)).len != 0 or (try text(&r.path)).len != 0) return error.InvalidInput;
}

/// A tool's kind as a rule names it: 1 to 64 bytes, each visible ASCII other than `"` and `\`.
pub fn validToolKind(kind: []const u8) bool {
    comptime std.debug.assert(api.ToolKind.capacity == api.FieldKey.capacity);
    return validFieldText(kind);
}

/// Whether a rule can name the one tool a held line shows as `kind`: none of its bytes were replaced
/// (`?`) or masked of a secret (`*`).
pub fn namesOneTool(kind: []const u8) bool {
    return validToolKind(kind) and std.mem.indexOfAny(u8, kind, "?*") == null;
}

/// The start of the id of a rule an answer to an ask adds: `ask-<line>`.
pub const ask_rule_prefix = "ask-";

fn validIdent(s: []const u8, max: usize) bool {
    if (s.len == 0 or s.len > max) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

/// A rule's id: 1 to 64 bytes of letters, digits, `-`, `_` and `.`.
pub fn validRuleId(id: []const u8) bool {
    return validIdent(id, api.RuleId.capacity);
}

/// A method: capital letters; empty when `may_be_empty`, for a rule that names none.
pub fn validMethod(m: []const u8, may_be_empty: bool) bool {
    if (m.len == 0) return may_be_empty;
    for (m) |c| if (!std.ascii.isUpper(c)) return false;
    return true;
}

/// A rule's path prefix: empty, or a path that starts with a slash and reads the same to every
/// host: no path parameter, escaped slash or back slash, and no `.` or `..` segment, escaped or
/// not. The helper refuses any other (`rules.oneReading`), so a prefix never names more paths
/// once normalized than it says.
pub fn validRulePath(path: []const u8) bool {
    if (!validRuleText(path)) return false;
    if (path.len == 0) return true;
    if (path[0] != '/' or std.mem.indexOfScalar(u8, path, ';') != null) return false;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '%')) |at| : (i = at + 1) {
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

/// The host of a held request as the boundary reads one: any name a program can connect to, in
/// lowercase, `_app.example.com` among them. No rule may name every one of them (`validHost`).
pub fn validHeldHost(host: []const u8) bool {
    if (host.len == 0 or host.len > api.Host.capacity) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        for (label) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

/// The method of a held request, as the program sent it: an HTTP token of any case, which a rule's
/// is not; empty for a connection.
pub fn validHeldMethod(m: []const u8) bool {
    for (m) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    return true;
}

/// Text an ask only shows: UTF-8 with no control byte.
pub fn validShownText(t: []const u8) bool {
    if (!validUtf8(t)) return false;
    for (t) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Whether a request's path can hold `path`: visible ASCII, neither `?` nor `#`, which end it, and
/// each `%` the start of an escape. A rule for any other path does not do what it says: an allow
/// matches no request, and a deny may match every one of its host.
pub fn inARequestPath(path: []const u8) bool {
    for (path) |c| if (c <= 0x20 or c >= 0x7f or c == '?' or c == '#') return false;
    return escapesWhole(path);
}

/// Whether each `%` of `path` is followed by two hexadecimal digits.
fn escapesWhole(path: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '%')) |at| : (i = at + 3) {
        if (path.len - at < 3 or !std.ascii.isHex(path[at + 1]) or !std.ascii.isHex(path[at + 2])) return false;
    }
    return true;
}

/// A rule's path or reason: UTF-8 with no control byte, quote or backslash, so the helper's
/// frame and record carry it as it is.
pub fn validRuleText(t: []const u8) bool {
    if (!validUtf8(t)) return false;
    for (t) |c| if (c < 0x20 or c == 0x7f or c == '"' or c == '\\') return false;
    return true;
}

/// Whether `t` is UTF-8: each sequence as long as its first byte says, of continuation bytes,
/// with no overlong form, no surrogate and nothing above U+10FFFF.
pub fn validUtf8(t: []const u8) bool {
    var i: usize = 0;
    while (i < t.len) {
        const b = t[i];
        const n: usize = switch (b) {
            0x00...0x7f => 1,
            0xc2...0xdf => 2,
            0xe0...0xef => 3,
            0xf0...0xf4 => 4,
            0x80...0xc1, 0xf5...0xff => return false,
        };
        if (t.len - i < n) return false;
        for (t[i + 1 .. i + n]) |c| {
            if (c & 0xc0 != 0x80) return false;
        }
        if (n > 1) {
            const second = t[i + 1];
            // An overlong form, a surrogate, or a code point above U+10FFFF.
            if ((b == 0xe0 and second < 0xa0) or (b == 0xed and second > 0x9f)) return false;
            if ((b == 0xf0 and second < 0x90) or (b == 0xf4 and second > 0x8f)) return false;
        }
        i += n;
    }
    return true;
}

fn checkImport(spec: *const api.ImportSpec) ValidationError!void {
    if (!validImportSource(try text(&spec.source))) return error.InvalidInput;
    if (!validGuestPath(try text(&spec.dest))) return error.InvalidInput;
}

/// The file or folder an import copies from your Mac: an absolute path with no control byte.
pub fn validImportSource(path: []const u8) bool {
    if (path.len == 0 or path.len > api.Path.capacity or path[0] != '/') return false;
    for (path) |c| {
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// Where an import lands in a computer, relative to its user's home: names separated by `/`,
/// none empty, `.` or `..`, none starting with `-` (never read as an option), no control byte,
/// and a first name other than `.ravine`, where the import stages its copy. So it never leaves
/// the home nor lands in an import's own files, and the guest's scripts read it only as a path.
pub fn validGuestPath(path: []const u8) bool {
    if (path.len == 0 or path.len > api.GuestPath.capacity) return false;
    const first = std.mem.indexOfScalar(u8, path, '/') orelse path.len;
    if (std.mem.eql(u8, path[0..first], ".ravine")) return false;
    var names = std.mem.splitScalar(u8, path, '/');
    while (names.next()) |name| {
        if (name.len == 0 or name[0] == '-') return false;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
        for (name) |c| {
            if (c < 0x20 or c == 0x7f) return false;
        }
    }
    return true;
}

fn checkName(name: []const u8) ValidationError!void {
    if (!validComputerName(name)) return error.InvalidInput;
}

/// A computer's name: 1 to 32 bytes of lowercase letters, digits and `-`, starting with a letter.
pub fn validComputerName(name: []const u8) bool {
    comptime std.debug.assert(api.ComputerName.capacity == api.ServiceName.capacity);
    return validServiceName(name);
}

/// A secret's name: 1 to 63 bytes of letters, digits, `_`, `-` and `.`.
pub fn validSecretName(name: []const u8) bool {
    return validIdent(name, api.SecretName.capacity);
}

/// An environment variable: an uppercase letter or `_`, then uppercase letters, digits and `_`.
pub fn validEnvVar(name: []const u8) bool {
    if (name.len == 0 or name.len > api.EnvVar.capacity) return false;
    if (!(std.ascii.isUpper(name[0]) or name[0] == '_')) return false;
    for (name) |c| {
        if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return true;
}

/// A label: printable ASCII, up to `api.Label.capacity` bytes.
pub fn validLabel(label: []const u8) bool {
    if (label.len > api.Label.capacity) return false;
    for (label) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

/// A URL to open in your Mac's browser (`link-channel-rule`): `https` to a public host, printable
/// ASCII with no space. The host is a name or public IPv4/IPv6 address `validUrlHost` takes, with
/// an optional port.
pub fn validUrl(url: []const u8) bool {
    for (url) |c| {
        if (c <= 0x20 or c > 0x7e) return false;
    }
    if (!std.mem.startsWith(u8, url, "https://")) return false;
    const rest = url["https://".len..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    if (authority.len == 0) return false;
    // Credentials in the URL are refused: they would be shown as part of the host.
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return false;
    const host = if (authority[0] == '[') blk: {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return false;
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return false;
            _ = parsePort(after[1..]) orelse return false;
        }
        break :blk authority[0 .. close + 1];
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| blk: {
        _ = parsePort(authority[colon + 1 ..]) orelse return false;
        break :blk authority[0..colon];
    } else authority;
    return validUrlHost(host);
}

/// The lowest callback port a link may name: below it are ports only a privileged program binds.
pub const callback_port_min: u16 = 1024;

/// The port of the loopback `redirect_uri` of `url`, read from its query; null when it has no
/// `redirect_uri`, or one to a public host. The query ends where a fragment starts, and a
/// parameter's name is read decoded. A loopback `redirect_uri` with no port, a port below
/// `callback_port_min`, a value that does not decode or holds a control byte, a second
/// `redirect_uri`, or a host that is neither `localhost`, `127.0.0.1`, `[::1]` nor a public host
/// (another spelling of this Mac, a private address) is refused: the link is never opened with a
/// callback the engine cannot bind, nor with one it would take for another machine's.
pub fn callbackPort(url: []const u8) ValidationError!?u16 {
    return callbackPortWith(url, .reads);
}

/// What the port of a `redirect_uri` to a public host has to be. A new link's must read. One in
/// the log may be anything: builds up to 0.1.0-preview.1 kept such a link without reading its
/// port, and an engine that refused it now would not start on their data.
const PublicPort = enum { reads, any };

fn callbackPortWith(url: []const u8, public_port: PublicPort) ValidationError!?u16 {
    const end = std.mem.indexOfScalar(u8, url, '#') orelse url.len;
    const before_fragment = url[0..end];
    const query_start = (std.mem.indexOfScalar(u8, before_fragment, '?') orelse return null) + 1;
    var params = std.mem.splitScalar(u8, before_fragment[query_start..], '&');
    var found: ?u16 = null;
    var seen = false;
    var name_buf: [api.Url.capacity]u8 = undefined;
    var buf: [api.Url.capacity]u8 = undefined;
    while (params.next()) |param| {
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse param.len;
        // Every parameter's name and value decode and hold no control byte, whatever its name:
        // what a browser and the engine read of the query is then the same text.
        const raw_name = param[0..eq];
        const name = if (raw_name.len < name_buf.len and std.mem.indexOfScalar(u8, raw_name, '%') == null)
            raw_name
        else
            percentDecode(raw_name, &name_buf) orelse return error.InvalidInput;
        const raw_val = if (eq == param.len) "" else param[eq + 1 ..];
        const value = if (raw_val.len < buf.len and std.mem.indexOfScalar(u8, raw_val, '%') == null)
            raw_val
        else
            percentDecode(raw_val, &buf) orelse return error.InvalidInput;
        if (holdsControl(name) or holdsControl(value)) return error.InvalidInput;
        if (!std.mem.eql(u8, name, "redirect_uri")) continue;
        // Two `redirect_uri` would let the browser and the engine read different ones.
        if (seen) return error.InvalidInput;
        seen = true;
        if (eq == param.len) return error.InvalidInput;
        for (value) |c| {
            if (c <= 0x20 or c > 0x7e) return error.InvalidInput;
        }
        found = try loopbackPort(value, public_port);
    }
    return found;
}

/// Whether `bytes` holds a control byte: one below a space, or delete.
fn holdsControl(bytes: []const u8) bool {
    for (bytes) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

/// The port of `uri` when it is `http` to `localhost`, `127.0.0.1` or `[::1]`; null for a URI to
/// a public host, or of another scheme.
fn loopbackPort(uri: []const u8, public_port: PublicPort) ValidationError!?u16 {
    const scheme = "http://";
    if (!std.ascii.startsWithIgnoreCase(uri, scheme)) return null;
    const rest = uri[scheme.len..];
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidInput;
    // The host ends at the port's colon: after a bracketed address's `]`, or at the last one.
    const host_end = if (std.mem.startsWith(u8, authority, "["))
        (std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidInput) + 1
    else
        std.mem.lastIndexOfScalar(u8, authority, ':') orelse authority.len;
    const host = authority[0..host_end];
    const port_text: ?[]const u8 = if (host_end == authority.len)
        null
    else if (authority[host_end] == ':')
        authority[host_end + 1 ..]
    else
        return error.InvalidInput;
    const loopbacks = [_][]const u8{ "localhost", "127.0.0.1", "[::1]" };
    for (loopbacks) |loopback| {
        if (std.ascii.eqlIgnoreCase(host, loopback)) {
            // A loopback `redirect_uri` with no port names port 80, which no computer is given.
            const port = parsePort(port_text orelse return error.InvalidInput) orelse return error.InvalidInput;
            if (port < callback_port_min) return error.InvalidInput;
            return port;
        }
    }
    // Any other host is a public one, or one that names this Mac or a machine near it in another
    // spelling: refused, never taken for another machine's.
    switch (public_port) {
        .reads => if (port_text) |digits| {
            _ = parsePort(digits) orelse return error.InvalidInput;
        },
        .any => {},
    }
    if (!validUrlHost(host)) return error.InvalidInput;
    return null;
}

/// A decimal port from 1 to 65535, with no sign, no leading zero and nothing else.
fn parsePort(digits: []const u8) ?u16 {
    if (digits.len == 0 or digits.len > 5 or digits[0] == '0') return null;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(u16, digits, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}

/// `text` with each `%XX` decoded into `buf`; null for a `%` not followed by two hex digits.
fn percentDecode(text_in: []const u8, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text_in.len) : (len += 1) {
        if (len == buf.len) return null;
        if (text_in[i] == '%') {
            if (i + 3 > text_in.len) return null;
            const hi = std.fmt.charToDigit(text_in[i + 1], 16) catch |err| switch (err) {
                error.InvalidCharacter => return null,
            };
            const lo = std.fmt.charToDigit(text_in[i + 2], 16) catch |err| switch (err) {
                error.InvalidCharacter => return null,
            };
            buf[len] = hi * 16 + lo;
            i += 3;
        } else {
            buf[len] = text_in[i];
            i += 1;
        }
    }
    return buf[0..len];
}

/// A host a computer may reach on its allowlist or secret host list (`network-modes-v3`,
/// `boundary/policy.zig`): a lowercase public DNS name with at least two labels, which may hold `_`
/// inside a label other than the last, `my_app.example.com` among them. Bare IP
/// addresses, single-label names, `.localhost`, `.local`, `.home.arpa`, `.internal`, ports,
/// wildcards and trailing dots are refused to match limited mode at the boundary.
pub fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > api.Host.capacity) return false;
    if (isInsideName(host)) return false;
    var all_numeric = true;
    var labels: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |label| {
        labels += 1;
        if (label.len == 0 or label.len > 63) return false;
        for ([_]u8{ label[0], label[label.len - 1] }) |c| if (c == '-' or c == '_') return false;
        var numeric = true;
        for (label) |c| {
            if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
            if (!std.ascii.isDigit(c)) numeric = false;
        }
        if (!numeric) all_numeric = false;
    }
    if (all_numeric) return false;
    if (labels < 2) return false;
    // A last label that starts with a digit reads as a number to `inet_aton` and the resolvers
    // built on it, in decimal, octal or hex: the name would be an address no check above saw.
    // Every label has a first byte: an empty one is refused above.
    const last_start = if (std.mem.lastIndexOfScalar(u8, host, '.')) |dot| dot + 1 else 0;
    return std.ascii.isLower(host[last_start]) and std.mem.indexOfScalar(u8, host[last_start..], '_') == null;
}

/// Whether the builds before version 9 of a slot take `host`, which `validHost` takes: they take no `_`.
pub fn olderTakesHost(host: []const u8) bool {
    return std.mem.indexOfScalar(u8, host, '_') == null;
}

/// A host allowed in a sign-in link URL (`link-channel-rule`, aligned with `signin/url.zig`):
/// a public DNS name (case-insensitive), a public IPv4 dotted quad, or a bracketed public IPv6
/// literal.
pub fn validUrlHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (host[0] == '[') {
        if (host.len < 3 or host[host.len - 1] != ']') return false;
        const groups = parseIpv6(host[1 .. host.len - 1]) orelse return false;
        return ipv6IsPublic(groups);
    }
    if (host.len > api.Host.capacity) return false;
    var lower_buf: [api.Host.capacity]u8 = undefined;
    const lower = std.ascii.lowerString(&lower_buf, host);
    if (publicIpv4(lower)) return true;
    // `signin/url.zig` reads no name with `_`.
    if (!validHost(lower) or std.mem.indexOfScalar(u8, lower, '_') != null) return false;
    const last_start = if (std.mem.lastIndexOfScalar(u8, lower, '.')) |dot| dot + 1 else 0;
    const last = lower[last_start..];
    for ([_][]const u8{ "localdomain", "lan", "home", "corp", "intranet", "arpa" }) |tail| {
        if (std.mem.eql(u8, last, tail)) return false;
    }
    return true;
}

fn isInsideName(host: []const u8) bool {
    for ([_][]const u8{ ".local", ".home.arpa", ".internal", ".localhost" }) |suffix| {
        if (std.mem.endsWith(u8, host, suffix)) return true;
        if (std.mem.eql(u8, host, suffix[1..])) return true;
    }
    return false;
}

fn parseIpv6(raw: []const u8) ?[8]u16 {
    if (raw.len < 2 or raw.len > 39) return null;
    var head: [8]u16 = undefined;
    var tail: [8]u16 = undefined;
    var head_len: usize = 0;
    var tail_len: usize = 0;
    const gap = std.mem.indexOf(u8, raw, "::");
    if (gap) |at| {
        if (std.mem.indexOf(u8, raw[at + 1 ..], "::") != null) return null;
        head_len = readIpv6Groups(raw[0..at], &head) orelse return null;
        tail_len = readIpv6Groups(raw[at + 2 ..], &tail) orelse return null;
        if (head_len + tail_len > 7) return null;
    } else {
        head_len = readIpv6Groups(raw, &head) orelse return null;
        if (head_len != 8) return null;
    }
    var groups: [8]u16 = @splat(0);
    @memcpy(groups[0..head_len], head[0..head_len]);
    @memcpy(groups[8 - tail_len ..], tail[0..tail_len]);
    return groups;
}

fn readIpv6Groups(raw: []const u8, out: *[8]u16) ?usize {
    if (raw.len == 0) return 0;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, raw, ':');
    while (parts.next()) |part| {
        if (count == 8 or part.len == 0 or part.len > 4) return null;
        var value: u16 = 0;
        for (part) |byte| {
            const digit = std.fmt.charToDigit(byte, 16) catch |err| switch (err) {
                error.InvalidCharacter => return null,
            };
            value = value * 16 + digit;
        }
        out[count] = value;
        count += 1;
    }
    return count;
}

/// Global unicast (2000::/3) outside special-purpose prefixes (Teredo, documentation, 6to4).
fn ipv6IsPublic(g: [8]u16) bool {
    if (g[0] & 0xe000 != 0x2000) return false;
    if (g[0] == 0x2001 and g[1] == 0) return false;
    if (g[0] == 0x2001 and g[1] == 0x0db8) return false;
    if (g[0] == 0x2002) return false;
    if (g[0] == 0x3fff and g[1] & 0xf000 == 0) return false;
    return true;
}

/// Whether `host` is four decimal parts naming an address IANA's special-purpose registry does
/// not mark as unreachable from the internet: not this network, private, shared, loopback,
/// link-local, IETF protocol assignments, documentation, benchmarking, multicast, reserved or
/// broadcast.
fn publicIpv4(host: []const u8) bool {
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |label| {
        if (count == 4) return false;
        if (label.len > 1 and label[0] == '0') return false;
        octets[count] = std.fmt.parseInt(u8, label, 10) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return false,
        };
        count += 1;
    }
    if (count != 4) return false;
    const a = octets[0];
    const b = octets[1];
    if (a == 0 or a == 10 or a == 127 or a >= 224) return false;
    if (a == 169 and b == 254) return false;
    if (a == 172 and b >= 16 and b <= 31) return false;
    if (a == 192 and b == 168) return false;
    if (a == 100 and b >= 64 and b <= 127) return false;
    const c = octets[2];
    if (a == 192 and b == 0 and (c == 0 or c == 2)) return false;
    if (a == 198 and (b == 18 or b == 19)) return false;
    if (a == 198 and b == 51 and c == 100) return false;
    if (a == 203 and b == 0 and c == 113) return false;
    return true;
}

test "a rule's text is UTF-8: no overlong form, surrogate, stray continuation or code point above U+10FFFF" {
    for ([_][]const u8{ "", "/v1/", "caf\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80", "\xf4\x8f\xbf\xbf", "\xed\x9f\xbf" }) |t| {
        try std.testing.expect(validUtf8(t));
    }
    for ([_][]const u8{ "\x80", "\xc0\xaf", "\xc3", "\xe0\x80\xaf", "\xed\xa0\x80", "\xf0\x80\x80\xaf", "\xf4\x90\x80\x80", "\xf5\x80\x80\x80", "a\xe2\x82" }) |t| {
        try std.testing.expect(!validUtf8(t));
    }
}

test "a rule's path prefix has one reading: no path parameter, escaped slash or dot segment" {
    for ([_][]const u8{ "/files;public", "/a%2Fb", "/a%2fb", "/a%5Cb", "/a%5cb", "/a/../b", "/a/./b", "/..", "/.", "/a/..", "/a/%2e%2e/b", "/a/%2E/b", "a" }) |p| {
        try std.testing.expect(!validRulePath(p));
    }
    for ([_][]const u8{ "", "/", "/v1/", "/a//b", "/a.b/c..d", "/%7euser", "/a/...", "/files%3Bpublic" }) |p| {
        try std.testing.expect(validRulePath(p));
    }
}

test "a rule is added only with a path a request can have, and one an older build took is still read from the log" {
    const buf = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(buf);
    const base: api.Rule = .{ .id = try api.RuleId.init("no-force"), .action = .deny, .host = try api.Host.init("api.example.com"), .method = .{}, .path = .{}, .reason = .{} };
    for ([_]struct { path: []const u8, taken: bool }{
        .{ .path = "", .taken = true },
        .{ .path = "/v1/delete", .taken = true },
        .{ .path = "/caf%C3%A9", .taken = true },
        .{ .path = "/v1/delete?force=true", .taken = false },
        .{ .path = "/a#b", .taken = false },
        .{ .path = "/a b", .taken = false },
        .{ .path = "/caf\xc3\xa9", .taken = false },
        // An escape is a `%` and two digits: no path with another reads the same to every host.
        .{ .path = "/50%25off", .taken = true },
        .{ .path = "/50%off", .taken = false },
        .{ .path = "/50%", .taken = false },
        .{ .path = "/50%2", .taken = false },
    }) |k| {
        var rule = base;
        rule.path = try api.RulePath.init(k.path);
        const history = std.mem.zeroes(ids.HistoryId);
        const wire: api.SealedRequest = .{ .history = history, .call = .{ .network = .{ .add_rule = .{ .computer = @fromBackingInt(1), .rule = rule } } } };
        const sealed = try api.encodeToBuffer(api.SealedRequest, &wire, buf);
        const raw: Raw = .{ .frame = .{
            .origin = .host,
            .header = .{ .version = api.version, .kind = .request, .session = 1, .number = 1, .body_size = @intCast(sealed.len), .body_crc = 0 },
            .sealed = sealed,
        } };
        if (validate(&raw)) |_| {
            try std.testing.expect(k.taken);
        } else |err| {
            try std.testing.expectEqual(error.InvalidInput, err);
            try std.testing.expect(!k.taken);
        }
        const logged: Body = .{ .request = .{ .origin = .host, .history = history, .session = @fromBackingInt(1), .number = 1, .content_hash = @splat(0), .call = .{ .network_add_rule = .{ .computer = @fromBackingInt(1), .rule = rule } } } };
        _ = try fromLog(&logged);
    }
}

test "every request the boundary can hold reaches the core: a host no rule can name, a method of any case, a path with a quote or a back slash" {
    const Case = struct { host: []const u8 = "api.example.com", method: []const u8 = "GET", path: []const u8 = "/v1/x", taken: bool = true };
    for ([_]Case{
        .{},
        .{ .method = "patch" },
        .{ .method = "M-SEARCH" },
        .{ .path = "/search?q=\"a\"" },
        .{ .path = "/a\\b" },
        .{ .host = "my_app.example.com", .method = "", .path = "" },
        .{ .host = "_dmarc.example.com", .method = "", .path = "" },
        .{ .host = "a-.example.com", .method = "", .path = "" },
        .{ .host = "", .taken = false },
        .{ .host = "a..example.com", .taken = false },
        .{ .host = "exa mple.com", .taken = false },
        .{ .host = "Example.com", .taken = false },
        .{ .method = "GE T", .taken = false },
        .{ .method = "GET\r\n", .taken = false },
        .{ .path = "/a\x1b[2J", .taken = false },
        .{ .path = "/a\xff", .taken = false },
    }) |k| {
        const raw: Raw = .{ .observation = .{ .held = .{
            .computer = @fromBackingInt(1),
            .helper_gen = 1,
            .fingerprint = @splat(7),
            .host = try api.Host.init(k.host),
            .port = 443,
            .method = try api.RuleMethod.init(k.method),
            .path = try api.RulePath.init(k.path),
            .body_sha256 = null,
            .rule_version = 1,
        } } };
        const taken = if (validate(&raw)) |_| true else |_| false;
        std.testing.expectEqual(k.taken, taken) catch |err| {
            std.debug.print("host {s}, method {s}, path {s}\n", .{ k.host, k.method, k.path });
            return err;
        };
    }
}

test "a link's callback port is read from its loopback redirect_uri, never below 1024" {
    try std.testing.expectEqual(@as(?u16, 8085), try callbackPort("https://auth.example.com/a?client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A8085%2Fcb&state=s"));
    try std.testing.expectEqual(@as(?u16, 1455), try callbackPort("https://auth.example.com/a?redirect_uri=http://127.0.0.1:1455/auth/callback"));
    try std.testing.expectEqual(@as(?u16, 4000), try callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2F%5B%3A%3A1%5D%3A4000"));
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a?redirect_uri=https%3A%2F%2Fapp.example.com%2Fcb"));
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A80%2Fcb"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%2Fcb"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A99999"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A8085&redirect_uri=http%3A%2F%2Flocalhost%3A9000"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=%zz"));
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a?redirect_uri=http://app.example.com:8080/cb"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http://app.example.com:99999/cb"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http://app.example.com:abc/cb"));
    const over_label: [api.Label.capacity + 1]u8 = @splat('a');
    try std.testing.expect(validLabel(over_label[0..api.Label.capacity]));
    try std.testing.expect(!validLabel(&over_label));
}

test "a link an older build logged, whose redirect_uri names a public host with a port that does not read, still loads" {
    const url = "https://auth.example.com/a?redirect_uri=http://app.example.com:99999/cb";
    const asked: RawObservation = .{ .link_requested = .{ .computer = ids.make(ids.ComputerId, 1), .helper_gen = 1, .url = try api.Url.init(url) } };
    try std.testing.expectError(error.InvalidInput, validate(&.{ .observation = asked }));
    var logged: Body = .{ .observation = .{ .link_requested = .{ .computer = ids.make(ids.ComputerId, 1), .helper_gen = 1, .url = try api.Url.init(url), .callback_port = null } } };
    _ = try fromLog(&logged);
    // A port the URL does not name is still damage.
    logged.observation.link_requested.callback_port = 8085;
    try std.testing.expectError(error.InvalidInput, fromLog(&logged));
}

test "a link opens only https to a public host" {
    try std.testing.expect(validUrl("https://auth.example.com/authorize?x=1"));
    try std.testing.expect(validUrl("https://auth.example.com:8443/authorize"));
    try std.testing.expect(!validUrl("http://auth.example.com/authorize"));
    try std.testing.expect(!validUrl("https://localhost/authorize"));
    try std.testing.expect(!validUrl("https://192.168.1.4/authorize"));
    try std.testing.expect(!validUrl("https://user@auth.example.com/"));
    try std.testing.expect(!validUrl("https://auth.example.com:0/"));
    try std.testing.expect(!validUrl("file:///etc/passwd"));
}

test "B14: validUrl accepts mixed-case hosts, public IPv6 literals, and OAuth URLs over 1024 bytes" {
    try std.testing.expect(validUrl("https://Auth.Example.COM/oauth2/authorize?client_id=abc"));
    try std.testing.expect(validUrl("https://[2001:4860:4860::8888]/oauth2/authorize"));
    try std.testing.expect(validUrl("https://[2001:4860:4860::8888]:8443/oauth2/authorize"));
    try std.testing.expect(!validUrl("https://[::1]/oauth"));
    try std.testing.expect(!validUrl("https://[fe80::1]/oauth"));
    try std.testing.expect(!validUrl("https://[fc00::1]/oauth"));
    try std.testing.expect(!validUrl("https://[::ffff:127.0.0.1]/oauth"));
    try std.testing.expect(!validUrl("https://[64:ff9b::808:808]/oauth"));
    try std.testing.expect(!validUrl("https://[2002:7f00:1::]/oauth"));
    try std.testing.expect(api.Url.capacity >= 3072);
}

test "a callback port is read only from the query, by the decoded name, and only of a canonical loopback" {
    // A fragment is never read as the query.
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a#x?redirect_uri=http://localhost:8085/"));
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a?x=1#redirect_uri=http://localhost:8085/"));
    // A name spelled with escapes is the same name.
    try std.testing.expectEqual(@as(?u16, 8085), try callbackPort("https://auth.example.com/a?redirect%5Furi=http://localhost:8085/"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http://localhost:8085/&redirect%5furi=http://localhost:9000/"));
    // Control bytes, once decoded, are refused.
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http://localhost:8085/%0a"));
    // Other spellings of the loopback are refused, never taken for an outside host.
    for ([_][]const u8{ "127.1", "127.0.0.2", "0.0.0.0", "localhost.", "[::ffff:127.0.0.1]", "[0:0:0:0:0:0:0:1]", "2130706433" }) |host| {
        var buf: [256]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://auth.example.com/a?redirect_uri=http://{s}:8085/", .{host});
        std.testing.expectError(error.InvalidInput, callbackPort(url)) catch |err| {
            std.debug.print("taken: {s}\n", .{host});
            return err;
        };
    }
}

test "a control byte is refused in any parameter of the query, named redirect_uri or not" {
    for ([_][]const u8{ "?foo%00bar=1", "?foo%0abar=1", "?foo=a%0db", "?foo=%7f", "?x%1f=1&redirect_uri=http://localhost:8085/" }) |query| {
        var buf: [256]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://auth.example.com/a{s}", .{query});
        std.testing.expectError(error.InvalidInput, callbackPort(url)) catch |err| {
            std.debug.print("taken: {s}\n", .{query});
            return err;
        };
    }
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a?foo=bar%20baz"));
}

test "an import's destination stays in the home: no empty, dot or option-like name, no control byte" {
    for ([_][]const u8{ "app", "code/app", "a b/c.d", "é/x", ".config/app", "x..y", "a/.ravine", ".ravine2" }) |ok| {
        try std.testing.expect(validGuestPath(ok));
    }
    for ([_][]const u8{ "", "/app", "app/", "a//b", ".", "..", "a/../b", "./a", "-rf", "a/-x", "a\x00b", "a\nb", "a\x7fb", ".ravine", ".ravine/import/x" }) |bad| {
        try std.testing.expect(!validGuestPath(bad));
    }
    const long: [256]u8 = @splat('a');
    try std.testing.expect(!validGuestPath(&long));
    try std.testing.expect(validImportSource("/Users/me/app"));
    for ([_][]const u8{ "", "app", "~/app", "/a\x00b", "/a\tb" }) |bad| {
        try std.testing.expect(!validImportSource(bad));
    }
}
