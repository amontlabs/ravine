//! The computer's policy at the boundary, and its epochs (`network-modes-v2`,
//! `open-limited-or-closed`, `secrets-held-outside`).
//!
//! A policy is one `config.Config`: the network setting, the hosts, and the secrets attached to
//! the computer, numbered by `epoch`. `decide` says what a policy does with a connection from
//! what the program asked for. Every connection the boundary serves is in a `Registry`, with
//! what it was decided by: its ask, the decision, and a digest of each secret value it holds.
//!
//! A newer policy is applied in two steps, so that nothing it narrows outlives its
//! acknowledgement (`ConnsCut`, `NoPostRevocationTraffic`, `ValueWiped`):
//!
//! 1. `Registry.begin` installs it, so that every connection decided after reads it, and marks
//!    cut every registered connection it no longer allows, shutting its sockets down at once;
//! 2. `Registry.wait` returns once every connection marked cut has left the registry. A
//!    connection leaves only after its sockets are closed and every value it held is wiped.
//!
//! Only then may the helper confirm the epoch. Each request on a connection is also held to the
//! policy in force when it is read (`Registry.check`): a connection a newer policy no longer
//! allows is cut before its request goes on.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const swap = @import("swap.zig");
const mint = @import("mint.zig");
const net = @import("net.zig");
const rules = @import("rules.zig");
const c = std.c;

const Config = config.Config;

/// What the program asked for, as the boundary read it before deciding.
pub const Ask = struct {
    /// The name the program gave, lowercase; empty when it gave none, or an address.
    host: []const u8,
    /// The program gave an address as the name, or no name at all.
    no_name: bool = false,
    /// The program gave an address where a name goes.
    name_is_address: bool = false,
    /// The program's hello carries an encrypted name (ECH).
    ech: bool = false,
};

/// What a held connection becomes once your yes lets it go.
pub const Then = enum { pass, read };

/// What a policy does with a connection.
pub const Decision = union(enum) {
    /// Refused, and why, in the record's words.
    refuse: []const u8,
    /// Passed encrypted and unread.
    pass,
    /// The encryption ended, and the requests and replies read.
    read,
    /// Held for your answer before anything of it goes on (`held-requests-and-asks`), and then
    /// passed or read.
    hold: Then,

    /// Whether both do the same with a connection, whatever they say of a refusal.
    pub fn same(a: Decision, b: Decision) bool {
        return a.effect() == b.effect();
    }

    const Effect = enum { refused, passed, read, held_to_pass, held_to_read };

    fn effect(d: Decision) Effect {
        return switch (d) {
            .refuse => .refused,
            .pass => .passed,
            .read => .read,
            .hold => |then| switch (then) {
                .pass => .held_to_pass,
                .read => .held_to_read,
            },
        };
    }

    /// Whether Ravine reads the connection, now or once you allow it.
    fn reads(d: Decision) bool {
        return switch (d.effect()) {
            .read, .held_to_read => true,
            .refused, .passed, .held_to_pass => false,
        };
    }

    /// Whether the connection is refused: any other goes on, now or once you allow it.
    pub fn refused(d: Decision) bool {
        return switch (d) {
            .refuse => true,
            .pass, .read, .hold => false,
        };
    }
};

/// The rules' mode for a network setting.
fn rulesMode(m: config.NetworkMode) rules.Mode {
    return switch (m) {
        .open => .open,
        .limited => .limited,
        .closed => .closed,
    };
}

/// The verdict of `p`'s rules on what is known of a request. `later`: the connection is read, so
/// a rule that names a method or a path decides each of its requests, not the connection.
pub fn verdictOf(p: *const Config, f: rules.Facts, later: bool) rules.Verdict {
    return rules.decideFiltered(rulesMode(p.mode), p.allow, p.ask_unlisted, p.rules, f, later);
}

/// A rule's id and reason, copied out of the policy that holds them.
pub const RuleText = struct {
    id: [rules.id_max]u8,
    reason: [rules.reason_max]u8,
    reason_len: usize,
    /// The key of the field a service rule that decided a call matched; empty for none.
    field: [rules.field_max]u8 = undefined,
    field_len: usize = 0,

    pub fn fieldKey(t: *const RuleText) []const u8 {
        return t.field[0..t.field_len];
    }

    pub fn reasonText(t: *const RuleText) []const u8 {
        return t.reason[0..t.reason_len];
    }

    /// Copies the id, reason and optional service field key of `rule` into `t`, returning the id.
    pub fn setFrom(t: *RuleText, rule: ?*const rules.Rule) []const u8 {
        t.reason_len = 0;
        t.field_len = 0;
        const r = rule orelse return t.id[0..0];
        @memcpy(t.id[0..r.id.len], r.id);
        @memcpy(t.reason[0..r.reason.len], r.reason);
        t.reason_len = r.reason.len;
        if (r.field) |fm| {
            @memcpy(t.field[0..fm.key.len], fm.key);
            t.field_len = fm.key.len;
        }
        return t.id[0..r.id.len];
    }
};

/// What a refusal by `v` says in the record.
pub fn refusalOf(v: rules.Verdict) []const u8 {
    return switch (v.by) {
        .rule => "denied-by-rule",
        .closed => "network-closed",
        .list, .open, .ask_unlisted, .none => "host-not-on-the-list",
    };
}

/// The names a limited computer never reaches by name: they name a network inside, not a host
/// of the internet.
const inside_suffixes = [_][]const u8{ ".local", ".home.arpa", ".internal", ".localhost" };

/// Whether `host` names something inside: a single label, or a name under a suffix that is.
pub fn namesInside(host: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, host, ".");
    if (std.mem.findScalar(u8, trimmed, '.') == null) return true;
    for (inside_suffixes) |suffix| {
        if (std.ascii.endsWithIgnoreCase(trimmed, suffix)) return true;
        if (std.ascii.eqlIgnoreCase(trimmed, suffix[1..])) return true;
    }
    return false;
}

/// What `p` does with a connection that asked `ask`.
pub fn decide(p: *const Config, ask: Ask) Decision {
    switch (p.mode) {
        .closed => return .{ .refuse = "network-closed" },
        .open => {
            if (ask.no_name or ask.name_is_address) return .pass;
            // An encrypted name (ECH, or Chrome's GREASE of it) changes nothing on a host Ravine
            // reads: it ends the connection itself, and a client that really encrypted its name
            // stops at the certificate (`ech_required`).
            const read = p.isRead(ask.host);
            const v = verdictOf(p, .{ .host = ask.host }, read);
            const action = v.action orelse return .{ .refuse = refusalOf(v) };
            return switch (action) {
                .deny => .{ .refuse = refusalOf(v) },
                // A read host is held request by request, with what each carries.
                .hold => if (read) .read else .{ .hold = .pass },
                .allow => if (read) .read else .pass,
            };
        },
        .limited => {
            // A limited computer reaches hosts by name only, and only names of the internet.
            if (ask.no_name) return .{ .refuse = "no-server-name" };
            if (ask.name_is_address) return .{ .refuse = "address-as-server-name" };
            if (namesInside(ask.host)) return .{ .refuse = "name-inside" };
            // The list first: no host reaches past it, not a read host, a model host, nor a
            // host an attached secret goes to (`network-modes-v4`). A host no allow names is
            // refused, or held for your answer when the computer asks on unlisted hosts.
            const read = p.isRead(ask.host);
            const v = verdictOf(p, .{ .host = ask.host }, read);
            const action = v.action orelse return .{ .refuse = refusalOf(v) };
            // A rule that holds the host is named over the ask, and puts it on no list.
            const unlisted = !rules.listed(p.allow, p.rules, ask.host);
            switch (action) {
                .deny => return .{ .refuse = refusalOf(v) },
                .allow, .hold => {},
            }
            // A read host's connection Ravine ends itself: an encrypted name hides nothing there.
            // A read host on the list is held request by request; one not on it, as a whole.
            if (read) return switch (action) {
                .hold => if (unlisted) .{ .hold = .read } else .read,
                .allow, .deny => .read,
            };
            // A connection passed unread is allowed by the name it gives, which an encrypted
            // name may not be: refused.
            if (ask.ech) return .{ .refuse = "encrypted-server-name" };
            return switch (action) {
                .hold => .{ .hold = .pass },
                .allow, .deny => .pass,
            };
        },
    }
}

/// What a policy does with a lookup of a name (`name-lookups`).
pub const Lookup = enum {
    /// Answered `REFUSED`: a closed computer looks nothing up.
    refuse,
    /// Answered "no such name" by Ravine, and asked of no other server.
    not_found,
    /// An open computer's: asked of Ravine's upstream resolver as it came.
    forward,
    /// A limited computer's host on its lists: asked of Ravine's upstream resolver in one form only,
    /// its name lowercase and its type a standard one, so that nothing else a program chooses
    /// leaves the Mac in it.
    listed,
    /// A limited computer's host not on its lists, while it asks on unlisted hosts: answered with
    /// a placeholder address, and asked of no other server (`NoUnlistedUpstreamDns`).
    placeholder,
    /// A host a deny rule names whole: answered "no such name" by Ravine, asked of no other
    /// server (`AlwaysDenyNoUpstream`), and recorded with the rule that denies it.
    denied,
};

/// What `p` does with a lookup of `name`, lowercase and without its last dot. A limited computer
/// looks up only the hosts on its list, so a name not on it never leaves the Mac.
pub fn lookupBy(p: *const Config, name: []const u8) Lookup {
    // A host a deny rule names whole is never asked about upstream (`AlwaysDenyNoUpstream`).
    return switch (p.mode) {
        .closed => .refuse,
        .open => if (rules.hostDenied(p.rules, name)) .denied else .forward,
        .limited => if (rules.hostDenied(p.rules, name))
            .denied
        else if (rules.listed(p.allow, p.rules, name))
            .listed
        else if (p.ask_unlisted)
            .placeholder
        else
            .not_found,
    };
}

/// What a policy does with a lookup, its rule version, and the id of the rule that denies the
/// name, empty for none.
pub const LookupAndRule = struct { how: Lookup, version: u64, rule: []const u8 };

/// `lookupBy`, with the rule that denies the name copied into `text`.
pub fn lookupAndRule(p: *const Config, name: []const u8, text: *RuleText) LookupAndRule {
    const how = lookupBy(p, name);
    const by: ?usize = switch (how) {
        // Only a rule that denies the host whole refuses its name.
        .denied => verdictOf(p, .{ .host = name }, true).rule(),
        .refuse, .not_found, .forward, .listed, .placeholder => null,
    };
    return .{ .how = how, .version = p.rule_version, .rule = text.setFrom(if (by) |i| &p.rules[i] else null) };
}

/// A secret a connection holds the value of: its name, and a digest of what it swaps by, to
/// tell whether a newer policy still gives the connection the same.
pub const Held = struct {
    name: []const u8,
    digest: [32]u8,
};

/// A digest of what a connection swaps a secret by: its value, its placeholder and the places
/// it may be swapped in. A newer policy that changes any of them, a place taken away or a
/// placeholder rotated, no longer gives a connection what it holds, and cuts it.
pub fn digestOf(s: swap.Secret) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const part = struct {
        fn f(hh: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
            var len: [8]u8 = undefined;
            std.mem.writeInt(u64, &len, bytes.len, .little);
            hh.update(&len);
            hh.update(bytes);
        }
    }.f;
    part(&h, s.value);
    part(&h, s.placeholder);
    for (s.places) |place| {
        part(&h, @tagName(place));
        part(&h, switch (place) {
            .header, .authorization, .query, .cookie => |arg| arg,
            .basic_password, .path_segment => "",
        });
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return d;
}

/// Whether `p` gives a connection to `host` the value `held` names, unchanged.
pub fn gives(p: *const Config, host: []const u8, held: Held) bool {
    for (p.secrets) |s| {
        if (!p.holds(s) or !std.mem.eql(u8, s.name, held.name)) continue;
        if (!Config.inList(s.hosts, host)) return false;
        return std.mem.eql(u8, &digestOf(s), &held.digest);
    }
    return false;
}

/// A digest of the rules `p` holds each request to `host` by, past the decision: the network
/// setting, whether the host is a model host, and the subscription sign-ins known for it. A
/// connection keeps the policy it was decided by for its requests, so one whose rules a newer
/// policy changes is cut rather than held to rules no longer in force.
pub fn rulesOf(p: *const Config, host: []const u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(@tagName(p.mode));
    h.update(if (Config.inList(p.model_hosts, host)) "\x01" else "\x00");
    for (p.subscriptions) |s| {
        if (!std.ascii.eqlIgnoreCase(s.host, host)) continue;
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, s.account.len, .little);
        h.update(&len);
        h.update(s.account);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return d;
}

/// Whether policy `p` still allows a connection that asked `ask`, was decided `was` under the
/// rules `rules` (`rulesOf`), and holds `held`: the same decision, the same rules, and exactly
/// the values it holds attached to this computer for its host, unchanged. A connection Ravine
/// reads is searched for the values it holds and no others, so one to a host that a secret was
/// attached to since would show the program that value once its host has it.
pub fn stillAllows(p: *const Config, ask: Ask, was: Decision, rules_digest: [32]u8, held: []const Held, released: bool) bool {
    const now = decide(p, ask);
    // A held connection your yes let go is allowed until a rule refuses it: it was allowed by
    // the yes, not by the rules. Whether it is read is not in the yes. One still held is cut only
    // by a refusal: a policy that now lets it through ends its hold, and it goes on as that policy
    // decides it (`Registry.redecide`). One held request by request is read already: it is cut
    // once its host is not read any more.
    if (released) {
        if (now.refused() or now.reads() != was.reads()) return false;
    } else switch (was) {
        .hold => |after| if (now.refused() or switch (after) {
            .read => !now.reads(),
            .pass => false,
        }) return false,
        .refuse, .pass, .read => if (!now.same(was)) return false,
    }
    if (!std.mem.eql(u8, &rulesOf(p, ask.host), &rules_digest)) return false;
    for (held) |h| {
        if (!gives(p, ask.host, h)) return false;
    }
    if (was.reads()) for (p.secrets) |s| {
        if (!p.holds(s) or !Config.inList(s.hosts, ask.host)) continue;
        const known = for (held) |h| {
            if (std.mem.eql(u8, h.name, s.name)) break true;
        } else false;
        if (!known) return false;
    };
    return true;
}

/// The grant of the service on `port` that `p` holds, if any.
pub fn grantOf(p: *const Config, port: u16) ?config.Service {
    for (p.services) |sv| if (sv.port == port) return sv;
    return null;
}

/// Whether `p` still holds the grant a service connection was admitted under: the same port,
/// with the same grant id.
fn holdsGrant(p: *const Config, port: u16, grant: u64, by_port: bool) bool {
    const sv = grantOf(p, port) orelse return false;
    // Tests only: the planted fault `CutByGrantId` of the protocol model, a grant matched by
    // its port alone.
    if (builtin.is_test and by_port) return true;
    return sv.grant == grant;
}

/// Whether the service rules of `p` still let a call on the service on `port` go on, decided
/// again on what was read of it: a call your yes let go while no rule denies it, any other
/// while a rule allows it, as when it was decided (`DenyAlwaysWins`).
pub fn callStillAllowed(p: *const Config, port: u16, call: *const rules.ServiceFacts, by_you: bool) bool {
    return stillGoes(rules.decideService(p.rules, port, call.*).action, by_you);
}

/// A request on its way to its host, as the rules decide it. It stays where it is and unchanged
/// from `Registry.requestOn` to `Registry.requestOff`.
pub const Request = struct {
    facts: rules.Facts,
    /// The tools of a model call the tool rules decide; null when they do not decide it.
    tools: ?struct { list: []const rules.Tool, overflow: bool } = null,
    /// Your yes let it go, not a rule.
    by_you: bool = false,
};

/// Whether the rules of `p` still let `q` go on: one your yes let go while they hold it or allow
/// it, any other while they allow it (`DenyAlwaysWins`).
fn requestStillAllowed(p: *const Config, q: *const Request) bool {
    const v = verdictOf(p, q.facts, false);
    if (!stillGoes(v.action orelse return false, q.by_you)) return false;
    const t = q.tools orelse return true;
    return stillGoes(rules.decideTools(p.rules, q.facts.host, t.list, t.overflow).action, q.by_you);
}

fn stillGoes(a: rules.Action, by_you: bool) bool {
    return switch (a) {
        .allow => true,
        .hold => by_you,
        .deny => false,
    };
}

/// The most secrets one connection holds the values of.
pub const held_max = 32;

/// One connection, as the registry knows it.
pub const Entry = struct {
    ask: Ask = .{ .host = "" },
    host_buf: [254]u8 = undefined,
    decision: Decision = .pass,
    /// The rules it was decided under (`rulesOf`).
    rules: [32]u8 = @splat(0),
    held: [held_max]Held = undefined,
    held_names: [held_max][64]u8 = undefined,
    held_len: usize = 0,
    /// The epoch it was last checked against.
    epoch: u64 = 0,
    /// The network setting of the policy it was last checked against: a limited computer's
    /// requests to a model host are read before they are sent.
    mode: config.NetworkMode = .open,
    /// Its sockets, shut down when it is cut. -1 when it has none yet.
    fds: [2]net.Fd = .{ -1, -1 },
    /// A newer policy no longer allows it: it must end, and nothing more of it goes on.
    cut: std.atomic.Value(bool) = .init(false),
    /// Held, and let go by your yes (`Registry.release`).
    released: bool = false,
    /// A connection on the channel to a service of your Mac (`host-service-channel`): the
    /// service's port, and the id of the grant it was admitted under. 0 for one on the network.
    /// It is allowed while the policy in force holds that grant, by its id: a revoke cuts it,
    /// and so does a revoke then a new grant of the same port.
    service: u16 = 0,
    grant: u64 = 0,
    /// The call on it decided and not yet answered whole: what was read of it, owned by the
    /// connection, which takes it back (`Registry.callOff`) before that memory changes. A newer
    /// policy whose rules no longer let it go on cuts the connection, whether the call is being
    /// dialed, sent or answered. Null between calls, which the next call's decision covers.
    call: ?*const rules.ServiceFacts = null,
    /// The call was let go by your yes, not by a rule.
    call_by_you: bool = false,
    /// The request on it that is on its way, or whose reply is: a newer policy whose rules no
    /// longer let it go on cuts the connection. Null between requests, which the next one's
    /// decision covers.
    request: ?*const Request = null,
    /// The label of the service's grant, as the record names it.
    label_buf: [64]u8 = undefined,
    label_len: u8 = 0,
    /// The denying rule id and version recorded atomically when `enter` refuses by rule.
    refused_rule_buf: [rules.id_max]u8 = undefined,
    refused_rule_len: u8 = 0,
    refused_version: u64 = 0,
    registered: bool = false,
    next: ?*Entry = null,

    pub fn isCut(e: *const Entry) bool {
        return e.cut.load(.acquire);
    }

    pub fn refusedRule(e: *const Entry) []const u8 {
        return e.refused_rule_buf[0..e.refused_rule_len];
    }

    pub fn heldSlice(e: *const Entry) []const Held {
        return e.held[0..e.held_len];
    }

    /// The label of the service it calls.
    pub fn label(e: *const Entry) []const u8 {
        return e.label_buf[0..e.label_len];
    }

    fn shutDown(e: *Entry) void {
        for (e.fds) |fd| {
            if (fd >= 0) _ = c.shutdown(fd, c.SHUT.RDWR);
        }
    }
};

pub const ApplyError = error{
    /// The epoch is not newer than the one in force.
    NotNewer,
    /// Connections the narrowing cut did not end in time: the helper ends the computer's
    /// network instead.
    TimedOut,
};

/// Ends a wait of a connection that has no socket the registry knows yet, a lookup or a dial, once
/// a newer policy cuts it: the registry is handed one of a pair of sockets in place of the one to
/// come, and shuts it down with the rest. The policy is then not kept waiting for the connection
/// to leave.
pub const Wake = struct {
    registry: *Registry,
    entry: *Entry,
    slot: u1,
    pair: [2]net.Fd,

    /// Null when the connection is cut already.
    pub fn start(r: *Registry, e: *Entry, slot: u1) ?Wake {
        var w: Wake = .{ .registry = r, .entry = e, .slot = slot, .pair = .{ -1, -1 } };
        // The planted fault dials whether the connection is cut or not.
        if (builtin.is_test and r.test_gate_skipped) return w;
        // Without a pair the wait lasts as long as it may, and the connection leaves after.
        if (!net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &w.pair)) w.pair = .{ -1, -1 };
        if (r.attach(e, slot, w.pair[0])) return w;
        w.close();
        return null;
    }

    /// Readable once the connection is cut; -1 for none.
    pub fn fd(w: *const Wake) net.Fd {
        return w.pair[1];
    }

    pub fn end(w: *Wake) void {
        w.registry.detach(w.entry, w.slot);
        w.close();
    }

    fn close(w: *Wake) void {
        for (w.pair) |s| if (s >= 0) net.close(s);
    }
};

/// Every connection of one computer, and the policy in force.
pub const Registry = struct {
    mutex: c.pthread_mutex_t = .{},
    changed: c.pthread_cond_t = .{},
    cond_monotonic: bool = false,
    /// The policy in force. Owned by the caller of `init` and of each `begin`, and freed by
    /// `retire` once a newer one is in force.
    policy: *const Config,
    head: ?*Entry = null,
    /// Connections marked cut that have not left yet.
    cutting: usize = 0,
    /// Tests only: a service connection is kept while its port is granted, whatever the grant's
    /// id (the planted fault `CutByGrantId`). Outside tests it is never on.
    test_cut_by_port: bool = false,
    /// Tests only: a service connection is kept whatever its call's rules now say (a planted
    /// fault). Outside tests it is never on.
    test_call_kept: bool = false,
    /// Tests only: `gate` lets every connection on, cut or not (a planted fault of
    /// `NoCallWithoutGrant`). Outside tests it is never on.
    test_gate_skipped: bool = false,

    pub fn init(policy: *const Config) Registry {
        return .{ .policy = policy };
    }

    pub fn initInPlace(r: *Registry, policy: *const Config) void {
        r.* = .{ .policy = policy };
        net.monotonicCond(&r.changed);
        r.cond_monotonic = true;
    }

    pub fn deinit(r: *Registry) void {
        _ = c.pthread_cond_destroy(&r.changed);
        _ = c.pthread_mutex_destroy(&r.mutex);
    }

    fn lock(r: *Registry) void {
        _ = c.pthread_mutex_lock(&r.mutex);
    }
    fn unlock(r: *Registry) void {
        _ = c.pthread_mutex_unlock(&r.mutex);
    }

    /// Decides a new connection by the policy in force, and registers it with what it holds:
    /// `hold` is called, under the registry's lock, with the policy it was decided by, to copy
    /// what the connection needs of it. Returns the decision.
    pub fn enter(r: *Registry, e: *Entry, ask: Ask, hold: anytype) Decision {
        r.lock();
        defer r.unlock();
        const n = @min(ask.host.len, e.host_buf.len);
        @memcpy(e.host_buf[0..n], ask.host[0..n]);
        e.ask = ask;
        e.ask.host = e.host_buf[0..n];
        e.fds = .{ -1, -1 };
        e.service = 0;
        e.grant = 0;
        e.request = null;
        r.fill(e, hold);
        e.cut.store(false, .release);
        e.released = false;
        e.registered = true;
        e.next = r.head;
        r.head = e;
        return e.decision;
    }

    /// Admits a connection on the channel to the service on `port`, by the grant the policy in
    /// force holds for it, and registers it under that grant's id. Returns the grant, or null,
    /// without registering it, when the port is not granted.
    pub fn enterService(r: *Registry, e: *Entry, port: u16) ?config.Service {
        r.lock();
        defer r.unlock();
        const sv = grantOf(r.policy, port) orelse return null;
        e.* = .{};
        e.service = port;
        e.grant = sv.grant;
        e.label_len = @intCast(@min(sv.name.len, e.label_buf.len));
        @memcpy(e.label_buf[0..e.label_len], sv.name[0..e.label_len]);
        e.epoch = r.policy.epoch;
        e.mode = r.policy.mode;
        e.decision = .read;
        e.registered = true;
        e.next = r.head;
        r.head = e;
        return sv;
    }

    /// Decides again, by the policy in force, a held connection a rule let go: it goes on as a
    /// connection that policy lets through, holding what it holds of it, and `hold` is called as
    /// in `enter`. Returns the decision; a refusal when the connection was cut meanwhile.
    pub fn redecide(r: *Registry, e: *Entry, hold: anytype) Decision {
        r.lock();
        defer r.unlock();
        if (e.isCut()) return .{ .refuse = "policy-narrowed" };
        r.fill(e, hold);
        e.released = false;
        return e.decision;
    }

    /// Decides `e` by the policy in force and copies what it holds of it.
    fn fill(r: *Registry, e: *Entry, hold: anytype) void {
        e.decision = decide(r.policy, e.ask);
        e.rules = rulesOf(r.policy, e.ask.host);
        e.epoch = r.policy.epoch;
        e.mode = r.policy.mode;
        e.held_len = 0;
        e.refused_rule_len = 0;
        e.refused_version = r.policy.rule_version;
        switch (e.decision) {
            .refuse => |why| if (std.mem.eql(u8, why, "denied-by-rule") and e.ask.host.len > 0) {
                // As `decide` read the rules, so that it is the rule that refused it.
                if (verdictOf(r.policy, .{ .host = e.ask.host }, r.policy.isRead(e.ask.host)).rule()) |i| {
                    const id = r.policy.rules[i].id;
                    e.refused_rule_len = @intCast(@min(id.len, e.refused_rule_buf.len));
                    @memcpy(e.refused_rule_buf[0..e.refused_rule_len], id[0..e.refused_rule_len]);
                }
            },
            .pass, .read, .hold => {},
        }
        if (e.decision.reads()) for (r.policy.secrets) |s| {
            if (!r.policy.holds(s) or !Config.inList(s.hosts, e.ask.host)) continue;
            if (e.held_len == held_max or s.name.len > e.held_names[0].len) {
                // More than a connection can follow: refused rather than held unseen.
                e.decision = .{ .refuse = "too-many-secrets" };
                break;
            }
            const name = e.held_names[e.held_len][0..s.name.len];
            @memcpy(name, s.name);
            e.held[e.held_len] = .{ .name = name, .digest = digestOf(s) };
            e.held_len += 1;
        };
        switch (e.decision) {
            .refuse => {},
            .pass, .read, .hold => hold.take(r.policy, e.decision),
        }
    }

    /// Gives the registry a socket of the connection, to shut down if it is cut. Returns false
    /// when it is already cut: the caller closes the socket and ends.
    pub fn attach(r: *Registry, e: *Entry, slot: u1, fd: net.Fd) bool {
        r.lock();
        defer r.unlock();
        e.fds[slot] = fd;
        if (e.isCut()) {
            e.fds[slot] = -1;
            return false;
        }
        return true;
    }

    /// Whether a request read now may go on: the connection is not cut, and the policy in
    /// force still allows it. One it no longer allows is cut here.
    pub fn check(r: *Registry, e: *Entry) bool {
        return r.gate(e) != null;
    }

    /// `check`, with the network setting in force when the request goes on, or null when it
    /// does not.
    pub fn gate(r: *Registry, e: *Entry) ?config.NetworkMode {
        r.lock();
        defer r.unlock();
        if (builtin.is_test and r.test_gate_skipped) return r.policy.mode;
        if (e.isCut()) return null;
        if (e.epoch == r.policy.epoch) return e.mode;
        if (r.allows(r.policy, e)) {
            follow(r.policy, e);
            e.epoch = r.policy.epoch;
            e.mode = r.policy.mode;
            return e.mode;
        }
        r.markCut(e);
        return null;
    }

    /// Takes a socket of the connection back from the registry, before the connection closes
    /// it: a number closed may be given to another connection's socket, which a cut must never
    /// shut down.
    pub fn detach(r: *Registry, e: *Entry, slot: u1) void {
        r.lock();
        defer r.unlock();
        e.fds[slot] = -1;
    }

    /// Lets a held connection go, `by_you` or by a rule, which `redecide` follows. One your yes
    /// let go is allowed from now on until a rule refuses it. Returns false when a newer policy
    /// cut it meanwhile, or turned reading on or off for its host: a yes lets it go only the way
    /// it was held.
    pub fn release(r: *Registry, e: *Entry, by_you: bool) bool {
        r.lock();
        defer r.unlock();
        if (e.isCut()) return false;
        if (!by_you) return true;
        if (decide(r.policy, e.ask).reads() != e.decision.reads()) {
            r.markCut(e);
            return false;
        }
        e.released = true;
        follow(r.policy, e);
        return true;
    }

    /// Whether policy `p` still allows registered connection `e`: a service connection while
    /// `p` holds the grant it was admitted under and its rules let its call in flight go on,
    /// any other as `stillAllows` says.
    fn allows(r: *const Registry, p: *const Config, e: *const Entry) bool {
        if (e.service != 0) {
            if (!holdsGrant(p, e.service, e.grant, r.test_cut_by_port)) return false;
            if (builtin.is_test and r.test_call_kept) return true;
            const call = e.call orelse return true;
            return callStillAllowed(p, e.service, call, e.call_by_you);
        }
        if (!stillAllows(p, e.ask, e.decision, e.rules, e.heldSlice(), e.released)) return false;
        return requestStillAllowed(p, e.request orelse return true);
    }

    /// Registers the request connection `e` is about to send: from now until `requestOff`, a newer
    /// policy whose rules no longer let it go on cuts the connection. Returns false, registering
    /// nothing, when the connection is cut or the policy in force no longer lets the request go:
    /// one that came into force since it was decided.
    pub fn requestOn(r: *Registry, e: *Entry, q: *const Request) bool {
        r.lock();
        defer r.unlock();
        if (e.isCut() or !requestStillAllowed(r.policy, q)) return false;
        e.request = q;
        return true;
    }

    /// Takes back the request `requestOn` registered: its reply ended.
    pub fn requestOff(r: *Registry, e: *Entry) void {
        r.lock();
        defer r.unlock();
        e.request = null;
    }

    /// A held connection takes the decision of a policy that lists its host: from then on it is
    /// there by the list, as one opened since is, and a policy that takes the host off again cuts
    /// it. One still held as a whole takes it when it goes on (`redecide`).
    fn follow(p: *const Config, e: *Entry) void {
        const after = switch (e.decision) {
            .hold => |after| after,
            .refuse, .pass, .read => return,
        };
        const now = decide(p, e.ask);
        switch (now) {
            .read => if (!e.decision.reads()) return,
            .pass => switch (after) {
                .read => return,
                .pass => if (!e.released) return,
            },
            .refuse, .hold => return,
        }
        e.decision = now;
        e.released = false;
    }

    /// Registers the call service connection `e` is about to dial or send, decided as `call`
    /// says, let go by your yes when `by_you`: from now until `callOff`, a newer policy whose
    /// rules no longer let it go on cuts the connection. `call` stays where it is and unchanged
    /// until then. Returns false, registering nothing, when the connection is cut or the policy
    /// in force no longer lets the call go on: one that came into force since it was decided.
    pub fn callOn(r: *Registry, e: *Entry, call: *const rules.ServiceFacts, by_you: bool) bool {
        r.lock();
        defer r.unlock();
        if (e.isCut() or !holdsGrant(r.policy, e.service, e.grant, r.test_cut_by_port)) return false;
        if (!callStillAllowed(r.policy, e.service, call, by_you)) return false;
        e.call = call;
        e.call_by_you = by_you;
        e.epoch = r.policy.epoch;
        e.mode = r.policy.mode;
        return true;
    }

    /// Takes back the call `callOn` registered: it was answered whole, or ended.
    pub fn callOff(r: *Registry, e: *Entry) void {
        r.lock();
        defer r.unlock();
        e.call = null;
        e.call_by_you = false;
    }

    /// The verdict of the service rules in force on a call to the service on `port`
    /// (`rules.decideService`), the rule version it is given under, and the id of the rule that
    /// gave it, empty when none did, copied with its reason into `text`.
    pub fn serviceVerdict(r: *Registry, port: u16, f: rules.ServiceFacts, text: *RuleText) struct { v: rules.ServiceVerdict, version: u64, rule: []const u8 } {
        r.lock();
        defer r.unlock();
        const v = rules.decideService(r.policy.rules, port, f);
        return .{ .v = v, .version = r.policy.rule_version, .rule = r.ruleText(v.rule, text) };
    }

    pub const ServiceHeadCheck = struct {
        denied: ?struct { version: u64, rule: []const u8 },
        reads_body: bool,
    };

    /// What the service rules in force say of a call to the service on `port` by its method and
    /// path alone (`rules.decideServiceHead`): the deny they give it whatever its body, with the
    /// rule version and the id of the rule that gave it, copied with its reason into `text`, and
    /// whether they read its body.
    pub fn serviceHeadCheck(r: *Registry, port: u16, method: []const u8, path: []const u8, overridden: rules.Overridden, text: *RuleText) ServiceHeadCheck {
        r.lock();
        defer r.unlock();
        const head = rules.decideServiceHead(r.policy.rules, port, method, path, overridden);
        return .{
            .denied = if (head.verdict) |v| .{ .version = r.policy.rule_version, .rule = r.ruleText(v.rule, text) } else null,
            .reads_body = head.reads_body,
        };
    }

    /// Copies the text of rule `which` of the policy in force into `text`. Returns its id, empty
    /// for none. Called with the lock held.
    fn ruleText(r: *Registry, which: ?usize, text: *RuleText) []const u8 {
        return text.setFrom(if (which) |i| &r.policy.rules[i] else null);
    }

    /// The keys of a call's body the service rules in force on `port` name, each once, copied
    /// into `out`. Returns how many.
    pub fn serviceKeys(r: *Registry, port: u16, out: *[rules.rules_max][rules.field_max]u8, lens: *[rules.rules_max]usize) usize {
        r.lock();
        defer r.unlock();
        var n: usize = 0;
        for (r.policy.rules) |rule| {
            if (rule.service != port) continue;
            const fm = rule.field orelse continue;
            const known = for (out[0..n], lens[0..n]) |*k, len| {
                if (std.mem.eql(u8, k[0..len], fm.key)) break true;
            } else false;
            if (known or n == out.len) continue;
            @memcpy(out[n][0..fm.key.len], fm.key);
            lens[n] = fm.key.len;
            n += 1;
        }
        return n;
    }

    /// The id of the grant of `port` the policy in force holds; null when it holds none.
    pub fn grantNow(r: *Registry, port: u16) ?u64 {
        r.lock();
        defer r.unlock();
        const sv = grantOf(r.policy, port) orelse return null;
        return sv.grant;
    }

    /// The ports the policy in force grants, in `out`. Returns how many.
    pub fn grantedPorts(r: *Registry, out: *[config.services_max]u16) usize {
        r.lock();
        defer r.unlock();
        const n = @min(r.policy.services.len, out.len);
        for (r.policy.services[0..n], out[0..n]) |sv, *o| o.* = sv.port;
        return n;
    }

    /// The verdict of the rules in force on `f`, the rule version it is given under, and the id
    /// of the rule that decided it, copied with its reason into `text`. A connection to a read
    /// host, asked about by its host alone, is decided as `decide` does: a rule that names a
    /// method or a path decides its requests.
    pub fn verdict(r: *Registry, f: rules.Facts, later: bool, text: *RuleText) struct { v: rules.Verdict, version: u64, rule: []const u8 } {
        r.lock();
        defer r.unlock();
        const whole = f.method == null and f.path == null and r.policy.isRead(f.host);
        const v = verdictOf(r.policy, f, later or whole);
        return .{ .v = v, .version = r.policy.rule_version, .rule = r.ruleText(v.rule(), text) };
    }

    /// The verdict of the tool rules in force on a limited computer's model call to `host` that
    /// turns on `tools` past the boundary, or more than are read (`rules.decideTools`), the rule
    /// version it is given under, and the id of the rule that gave it, empty when none did,
    /// copied with its reason into `text`.
    pub fn toolVerdict(r: *Registry, host: []const u8, tools: []const rules.Tool, overflow: bool, text: *RuleText) struct { v: rules.ToolVerdict, version: u64, rule: []const u8 } {
        r.lock();
        defer r.unlock();
        const v = rules.decideTools(r.policy.rules, host, tools, overflow);
        return .{ .v = v, .version = r.policy.rule_version, .rule = r.ruleText(v.rule, text) };
    }

    /// The hold limit and the limit on a released request's wait for its address, in force.
    pub fn limits(r: *Registry) struct { hold_ms: u32, resolve_ms: u32 } {
        r.lock();
        defer r.unlock();
        return .{ .hold_ms = r.policy.hold_limit_ms, .resolve_ms = r.policy.resolve_limit_ms };
    }

    /// What the policy in force does with a lookup of `name` (`lookupAndRule`).
    pub fn lookup(r: *Registry, name: []const u8, text: *RuleText) LookupAndRule {
        r.lock();
        defer r.unlock();
        return lookupAndRule(r.policy, name, text);
    }

    /// The network setting of the policy in force.
    pub fn mode(r: *Registry) config.NetworkMode {
        r.lock();
        defer r.unlock();
        return r.policy.mode;
    }

    fn markCut(r: *Registry, e: *Entry) void {
        if (e.isCut()) return;
        e.cut.store(true, .release);
        r.cutting += 1;
        e.shutDown();
    }

    /// Takes the connection out. Its sockets are closed and its values wiped before.
    pub fn leave(r: *Registry, e: *Entry) void {
        r.lock();
        defer r.unlock();
        if (!e.registered) return;
        var link = &r.head;
        while (link.*) |cur| {
            if (cur == e) {
                link.* = cur.next;
                break;
            }
            link = &cur.next;
        }
        e.registered = false;
        e.fds = .{ -1, -1 };
        if (e.isCut()) {
            r.cutting -= 1;
            _ = c.pthread_cond_broadcast(&r.changed);
        }
    }

    /// Installs `next` and cuts every connection it no longer allows. Returns the policy it
    /// replaced, which the caller frees once `wait` returns: nothing reads it after.
    pub fn begin(r: *Registry, next: *const Config) ApplyError!*const Config {
        r.lock();
        defer r.unlock();
        if (next.epoch <= r.policy.epoch) return error.NotNewer;
        const old = r.policy;
        r.policy = next;
        var it = r.head;
        while (it) |e| : (it = e.next) {
            if (e.isCut()) continue;
            if (r.allows(next, e)) {
                follow(next, e);
                e.epoch = next.epoch;
                e.mode = next.mode;
            } else r.markCut(e);
        }
        return old;
    }

    /// Waits until every connection marked cut has left, for at most `timeout_ms`.
    pub fn wait(r: *Registry, timeout_ms: i64) ApplyError!void {
        const deadline = net.monotonicMs() + timeout_ms;
        r.lock();
        defer r.unlock();
        if (!r.cond_monotonic) {
            net.monotonicCond(&r.changed);
            r.cond_monotonic = true;
        }
        while (r.cutting > 0) {
            const now = net.monotonicMs();
            if (now >= deadline) return error.TimedOut;
            net.condTimedWait(&r.changed, &r.mutex, @min(deadline - now, 50));
        }
    }

    /// The epoch in force.
    pub fn epoch(r: *Registry) u64 {
        r.lock();
        defer r.unlock();
        return r.policy.epoch;
    }

    /// The version of the rules in force: the engine's policy epoch they were issued at.
    pub fn ruleVersion(r: *Registry) u64 {
        r.lock();
        defer r.unlock();
        return r.policy.rule_version;
    }

    /// How many connections are registered, and how many of them are cut.
    pub fn counts(r: *Registry) struct { live: usize, cut: usize } {
        r.lock();
        defer r.unlock();
        var live: usize = 0;
        var it = r.head;
        while (it) |e| : (it = e.next) live += 1;
        return .{ .live = live, .cut = r.cutting };
    }
};

// Tests.

const testing = std.testing;

fn parsePolicy(text: []const u8) !Config {
    return config.parse(testing.allocator, text);
}

const NoHold = struct {
    pub fn take(_: NoHold, _: *const Config, _: Decision) void {}
};

test "a limited computer refuses names inside, addresses, encrypted names and hosts not listed" {
    var p = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["github.com","registry.npmjs.org"],"read":["registry.npmjs.org"],"roots":"r"}
    );
    defer p.deinit();
    try testing.expect(decide(&p, .{ .host = "github.com" }).same(.pass));
    try testing.expect(decide(&p, .{ .host = "registry.npmjs.org" }).same(.read));
    for ([_][]const u8{ "printer.local", "router.home.arpa", "db.internal", "intranet", "x.localhost", "home.arpa" }) |host| {
        try testing.expectEqualStrings("name-inside", decide(&p, .{ .host = host }).refuse);
    }
    try testing.expectEqualStrings("address-as-server-name", decide(&p, .{ .host = "", .name_is_address = true }).refuse);
    try testing.expectEqualStrings("no-server-name", decide(&p, .{ .host = "", .no_name = true }).refuse);
    try testing.expectEqualStrings("encrypted-server-name", decide(&p, .{ .host = "github.com", .ech = true }).refuse);
    // An encrypted name is refused where the name decides a connection passed unread, and
    // changes nothing where Ravine ends the connection itself.
    try testing.expect(decide(&p, .{ .host = "registry.npmjs.org", .ech = true }).same(.read));
    try testing.expectEqualStrings("host-not-on-the-list", decide(&p, .{ .host = "example.com" }).refuse);
}

test "a limited computer checks its list before anything else: a read host or a secret's host not on it is refused" {
    // Read and a secret's host, neither on the list: both refused and never looked up, with an
    // encrypted name or not. A model host on no list is refused too.
    var p = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["github.com"],"read":["registry.npmjs.org"],
        \\ "model_hosts":["api.anthropic.com"],"roots":"r","secrets":[{"name":"k","computer":"c1","placeholder":"placeholder-k",
        \\ "value":"value-k-0123456789","hosts":["api.example.com"],"places":["header:x-api-key"]}]}
    );
    defer p.deinit();
    for ([_][]const u8{ "registry.npmjs.org", "api.example.com", "api.anthropic.com" }) |host| {
        try testing.expectEqualStrings("host-not-on-the-list", decide(&p, .{ .host = host }).refuse);
        try testing.expectEqualStrings("host-not-on-the-list", decide(&p, .{ .host = host, .ech = true }).refuse);
        try testing.expectEqual(Lookup.not_found, lookupBy(&p, host));
    }
    try testing.expectEqual(Lookup.listed, lookupBy(&p, "github.com"));
}

test "a host is read only when it is marked read: not a model host, not a secret's host" {
    // In open and limited mode alike, a provider host and a host an attached secret goes to
    // pass encrypted and unread unless reading is turned on for them.
    const secret =
        \\"secrets":[{"name":"k","computer":"c1","placeholder":"placeholder-k","value":"value-k-0123456789","hosts":["api.anthropic.com"],"places":["header:x-api-key"]}]
    ;
    inline for (.{ "open", "limited" }) |mode| {
        var unread = try parsePolicy("{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"" ++ mode ++
            "\",\"allow\":[\"api.anthropic.com\",\"api.openai.com\"],\"model_hosts\":[\"api.anthropic.com\",\"api.openai.com\"],\"roots\":\"r\"," ++ secret ++ "}");
        defer unread.deinit();
        try testing.expect(decide(&unread, .{ .host = "api.anthropic.com" }).same(.pass));
        try testing.expect(decide(&unread, .{ .host = "api.openai.com" }).same(.pass));
        var read = try parsePolicy("{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"" ++ mode ++
            "\",\"allow\":[\"api.anthropic.com\",\"api.openai.com\"],\"read\":[\"api.anthropic.com\"],\"roots\":\"r\"," ++ secret ++ "}");
        defer read.deinit();
        try testing.expect(decide(&read, .{ .host = "api.anthropic.com" }).same(.read));
        try testing.expect(decide(&read, .{ .host = "api.openai.com" }).same(.pass));
    }
}

test "turning reading on or off cuts the live connections it changes before the epoch is acknowledged" {
    const unread_text =
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"roots":"r"}
    ;
    const read_text =
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r"}
    ;
    const unread_again_text =
        \\{"computer":"c1","epoch":3,"mode":"limited","allow":["api.example.com"],"roots":"r"}
    ;
    var unread = try parsePolicy(unread_text);
    defer unread.deinit();
    var read = try parsePolicy(read_text);
    defer read.deinit();
    var unread_again = try parsePolicy(unread_again_text);
    defer unread_again.deinit();
    var reg = Registry.init(&unread);

    // Reading turned on: a connection passed unread is cut, and the epoch waits for it.
    var passed: Entry = .{};
    try testing.expect(reg.enter(&passed, .{ .host = "api.example.com" }, NoHold{}).same(.pass));
    _ = try reg.begin(&read);
    try testing.expect(passed.isCut());
    try testing.expectError(error.TimedOut, reg.wait(20));
    reg.leave(&passed);
    try reg.wait(20);

    // Reading turned off: a connection Ravine reads is cut, and the epoch waits for it.
    var read_conn: Entry = .{};
    try testing.expect(reg.enter(&read_conn, .{ .host = "api.example.com" }, NoHold{}).same(.read));
    _ = try reg.begin(&unread_again);
    try testing.expect(read_conn.isCut());
    try testing.expect(!reg.check(&read_conn));
    try testing.expectError(error.TimedOut, reg.wait(20));
    reg.leave(&read_conn);
    try reg.wait(20);
    try testing.expectEqual(@as(u64, 3), reg.epoch());
}

test "a held connection your yes let go is cut when reading is turned on or off for its host" {
    const texts = [2][]const u8{
        \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"roots":"r"}
        ,
        \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"read":["new.example.com"],"roots":"r"}
    };
    // Reading turned on, then off; while the connection is held, then once your yes let it go.
    for ([_]usize{ 0, 1 }) |was| for ([_]bool{ true, false }) |while_held| {
        var before = try parsePolicy(texts[was]);
        defer before.deinit();
        var after = try parsePolicy(texts[1 - was]);
        defer after.deinit();
        after.epoch = 2;
        var reg = Registry.init(&before);
        var e: Entry = .{};
        const decision = reg.enter(&e, .{ .host = "new.example.com" }, NoHold{});
        defer reg.leave(&e);
        try testing.expect(decision.same(.{ .hold = if (was == 1) .read else .pass }));
        if (while_held) {
            // One held as a whole stays held: it is not yet decided whether it goes on. One held
            // request by request is read already, and is no connection to pass unread.
            _ = try reg.begin(&after);
            try testing.expectEqual(was == 1, e.isCut());
            try testing.expect(!reg.release(&e, true));
        } else {
            try testing.expect(reg.release(&e, true));
            _ = try reg.begin(&after);
        }
        try testing.expect(e.isCut());
        try testing.expect(!reg.check(&e));
    };
}

test "a read host not on the list is held as a whole when the computer asks, whatever rule holds its requests" {
    // Taken for a host to read at once, it would be looked up and reached before your yes.
    var p = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"allow":["listed.example"],"read":["new.example","listed.example"],"roots":"r","rules":[
        \\ {"id":"h","action":"hold","host":"new.example"},
        \\ {"id":"l","action":"hold","host":"listed.example"}]}
    );
    defer p.deinit();
    var text: RuleText = undefined;
    try testing.expectEqual(Lookup.placeholder, lookupAndRule(&p, "new.example", &text).how);
    try testing.expect(decide(&p, .{ .host = "new.example" }).same(.{ .hold = .read }));
    // On the list, its requests are held one by one.
    try testing.expect(decide(&p, .{ .host = "listed.example" }).same(.read));
}

test "a held connection takes the decision of a policy that lists its host, so that taking the host off cuts it" {
    const form = "{{\"computer\":\"c1\",\"epoch\":{d},\"mode\":\"limited\",\"ask_unlisted\":true,\"roots\":\"r\"{s}{s}}}";
    const list = ",\"allow\":[\"new.example\"]";
    for ([_][]const u8{ "", ",\"read\":[\"new.example\"]" }) |read| for ([_]bool{ true, false }) |listed| {
        var bufs: [3][256]u8 = undefined;
        var before = try parsePolicy(try std.fmt.bufPrint(&bufs[0], form, .{ 1, read, "" }));
        defer before.deinit();
        var during = try parsePolicy(try std.fmt.bufPrint(&bufs[1], form, .{ 2, read, if (listed) list else "" }));
        defer during.deinit();
        var after = try parsePolicy(try std.fmt.bufPrint(&bufs[2], form, .{ 3, read, "" }));
        defer after.deinit();
        var reg = Registry.init(&before);
        var e: Entry = .{};
        _ = reg.enter(&e, .{ .host = "new.example" }, NoHold{});
        defer reg.leave(&e);
        // One not read is let go as a whole by your yes; one read is, request by request.
        if (read.len == 0) try testing.expect(reg.release(&e, true));
        _ = try reg.begin(&during);
        try testing.expect(!e.isCut());
        _ = try reg.begin(&after);
        try testing.expectEqual(listed, e.isCut());
    };
}

test "a held connection to a read host is decided again as it was held, not by a rule on some of its requests" {
    var p = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"read":["new.example"],"roots":"r","rules":[
        \\ {"id":"d","action":"deny","host":"new.example","method":"POST"}]}
    );
    defer p.deinit();
    var reg = Registry.init(&p);
    var e: Entry = .{};
    try testing.expect(reg.enter(&e, .{ .host = "new.example" }, NoHold{}).same(.{ .hold = .read }));
    defer reg.leave(&e);
    var text: RuleText = undefined;
    // Asked of the connection by its host alone, as when your yes lets it go.
    try testing.expectEqual(rules.Action.hold, reg.verdict(.{ .host = "new.example" }, false, &text).v.action.?);
    // Its requests are still decided by the rule.
    try testing.expectEqual(rules.Action.deny, reg.verdict(.{ .host = "new.example", .method = "POST", .path = "/" }, false, &text).v.action.?);
}

test "an open computer passes addresses and reads its read hosts; a closed one refuses all" {
    var open = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["registry.npmjs.org"],"roots":"r"}
    );
    defer open.deinit();
    try testing.expect(decide(&open, .{ .host = "", .name_is_address = true }).same(.pass));
    try testing.expect(decide(&open, .{ .host = "example.com", .ech = true }).same(.pass));
    try testing.expect(decide(&open, .{ .host = "registry.npmjs.org" }).same(.read));
    try testing.expect(decide(&open, .{ .host = "registry.npmjs.org", .ech = true }).same(.read));
    var closed = try parsePolicy(
        \\{"computer":"c1","epoch":2,"mode":"closed","roots":"r"}
    );
    defer closed.deinit();
    try testing.expectEqualStrings("network-closed", decide(&closed, .{ .host = "registry.npmjs.org" }).refuse);
}

/// The registry's model: what each connection must be after each step, said again plainly.
const Model = struct {
    /// What a policy must do with a connection: in a limited computer the list first, with no
    /// exception, and in every mode only a host marked read is read (`network-modes-v4`).
    fn decision(p: *const Config, ask: Ask) Decision {
        return switch (p.mode) {
            .closed => .{ .refuse = "network-closed" },
            .open => if (ask.no_name or ask.name_is_address or !Config.inList(p.read, ask.host)) .pass else .read,
            .limited => if (ask.no_name or ask.name_is_address or namesInside(ask.host) or !Config.inList(p.allow, ask.host))
                .{ .refuse = "" }
            else if (Config.inList(p.read, ask.host))
                .read
            else if (ask.ech)
                .{ .refuse = "" }
            else
                .pass,
        };
    }

    /// The action of a service's rules on a call to `path`, as the history writes them: each
    /// rule names the whole service or a path, an allow that path and the paths under it, a
    /// hold or a deny every path that starts with it; the strictest that names the call's path
    /// wins, and a call none names is denied.
    fn serviceAction(p: *const Config, port: u16, path: []const u8) rules.Action {
        var best: ?rules.Action = null;
        for (p.rules) |r| {
            if (r.service != port) continue;
            if (r.path_prefix) |pre| {
                const starts = std.mem.startsWith(u8, path, pre);
                const under = starts and (path.len == pre.len or path[pre.len] == '/');
                if (!(if (r.action.allows()) under else starts)) continue;
            }
            const stricter = if (best) |b| r.action.rank() > b.rank() else true;
            if (stricter) best = r.action;
        }
        return best orelse .deny;
    }

    fn allowed(p: *const Config, e: *const Entry) bool {
        // A call to a service: while the grant it was admitted under, by its id, is held, and
        // the rules let its call in flight go on: by a rule, or by your yes while none denies it.
        if (e.service != 0) {
            const granted = for (p.services) |sv| {
                if (sv.port == e.service) break sv.grant == e.grant;
            } else false;
            if (!granted) return false;
            const call = e.call orelse return true;
            return switch (serviceAction(p, e.service, call.path orelse return false)) {
                .allow => true,
                .hold => e.call_by_you,
                .deny => false,
            };
        }
        if (!decision(p, e.ask).same(e.decision)) return false;
        if (!std.mem.eql(u8, &rulesOf(p, e.ask.host), &e.rules)) return false;
        for (e.heldSlice()) |h| {
            var found = false;
            for (p.secrets) |s| {
                if (!std.mem.eql(u8, s.name, h.name) or !p.holds(s)) continue;
                found = Config.inList(s.hosts, e.ask.host) and std.mem.eql(u8, &digestOf(s), &h.digest);
            }
            if (!found) return false;
        }
        return true;
    }
};

/// Random histories of connections opening, requests read and policies applied, each checked
/// after every step against the model: once `wait` returns, every connection still registered is
/// one the policy in force allows (`ConnsCut`), and a request on a connection it does not allow
/// never goes on (`NoPostRevocationTraffic`). Calls to the services of your Mac are among the
/// connections, and grants, revokes and grants again of a port among the policies
/// (`RevokeAckedOnlyAfterCut`); so are the calls in flight on them, and service rules narrowed
/// and widened. `fault` plants `CutByGrantId`, or a call kept whatever its rules now say.
const ModelFault = enum { none, cut_by_port, call_kept };

fn registryModel(fault: ModelFault) !void {
    const ports = [_]u16{ 2000, 3000, 4000 };
    const call_paths = [_][]const u8{ "/a", "/a/x", "/ab", "/b" };
    const hosts = [_][]const u8{ "api.anthropic.com", "github.com", "example.com", "printer.local" };
    const modes = [_][]const u8{ "open", "limited", "closed" };
    const values = [_][]const u8{ "value-one-aaaaaaaaaaaa", "value-two-bbbbbbbbbbbb" };
    var prng = std.Random.DefaultPrng.init(20261202);
    const r = prng.random();

    var policies: std.ArrayList(*Config) = .empty;
    defer {
        for (policies.items) |p| {
            p.deinit();
            testing.allocator.destroy(p);
        }
        policies.deinit(testing.allocator);
    }
    var epoch: u64 = 1;
    // The grant id of each of the first two ports, 0 while not granted.
    var grants: [2]u64 = @splat(0);
    const makePolicy = struct {
        fn f(rr: std.Random, e: u64, list: *std.ArrayList(*Config), granted: *[2]u64) !*Config {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(testing.allocator);
            try text.print(testing.allocator, "{{\"computer\":\"c1\",\"epoch\":{d},\"mode\":\"{s}\",\"roots\":\"r\",\"allow\":[", .{ e, modes[rr.uintLessThan(usize, modes.len)] });
            var first = true;
            for (hosts) |h| {
                if (rr.boolean()) {
                    try text.print(testing.allocator, "{s}\"{s}\"", .{ if (first) "" else ",", h });
                    first = false;
                }
            }
            // Reading and model hosts drawn apart from the list, so that a host is often read,
            // a model host or a secret's host without being on it.
            inline for (.{ "read", "model_hosts" }) |key| {
                try text.appendSlice(testing.allocator, "],\"" ++ key ++ "\":[");
                first = true;
                for (hosts) |h| {
                    if (rr.boolean()) {
                        try text.print(testing.allocator, "{s}\"{s}\"", .{ if (first) "" else ",", h });
                        first = false;
                    }
                }
            }
            try text.appendSlice(testing.allocator, "],\"secrets\":[");
            const n = rr.uintLessThan(usize, 3);
            for (0..n) |i| {
                try text.print(testing.allocator, "{s}{{\"name\":\"s{d}\",\"computer\":\"c1\",\"placeholder\":\"placeholder-{d}\",\"value\":\"{s}\",\"hosts\":[\"{s}\"],\"places\":[\"header:x-api-key\"]}}", .{
                    if (i == 0) "" else ",", i, i, values[rr.uintLessThan(usize, values.len)], hosts[rr.uintLessThan(usize, 2)],
                });
            }
            // Each port revoked, kept, or granted again with the policy's number as its id.
            try text.appendSlice(testing.allocator, "],\"services\":[");
            first = true;
            for (granted, 0..) |*g, i| {
                switch (rr.uintLessThan(u8, 3)) {
                    0 => g.* = 0,
                    1 => if (g.* == 0) {
                        g.* = e;
                    },
                    else => g.* = e,
                }
                if (g.* == 0) continue;
                try text.print(testing.allocator, "{s}{{\"port\":{d},\"name\":\"s\",\"grant\":{d}}}", .{ if (first) "" else ",", ports[i], g.* });
                first = false;
            }
            // Each granted port's rules, drawn anew: All calls, a path allowed, held or denied,
            // so that a call in flight is often narrowed out, and often widened or kept.
            try text.appendSlice(testing.allocator, "],\"rules\":[");
            first = true;
            for (ports[0..2], 0..) |port, i| {
                const shapes = [_][]const u8{
                    "\"action\":\"allow\"",
                    "\"action\":\"allow\",\"path_prefix\":\"/a\"",
                    "\"action\":\"hold\",\"path_prefix\":\"/a\"",
                    "\"action\":\"deny\",\"path_prefix\":\"/b\"",
                    "\"action\":\"deny\",\"path_prefix\":\"/a\"",
                };
                for (0..rr.uintLessThan(usize, 3)) |k| {
                    try text.print(testing.allocator, "{s}{{\"id\":\"s{d}{d}\",\"host\":\"\",\"service\":{d},{s}}}", .{ if (first) "" else ",", i, k, port, shapes[rr.uintLessThan(usize, shapes.len)] });
                    first = false;
                }
            }
            try text.appendSlice(testing.allocator, "]}");
            const p = try testing.allocator.create(Config);
            errdefer testing.allocator.destroy(p);
            p.* = try config.parse(testing.allocator, text.items);
            try list.append(testing.allocator, p);
            return p;
        }
    }.f;

    var reg = Registry.init(try makePolicy(r, epoch, &policies, &grants));
    switch (fault) {
        .none => {},
        .cut_by_port => reg.test_cut_by_port = true,
        .call_kept => reg.test_call_kept = true,
    }
    var entries: [8]Entry = @splat(.{});
    // The call each service connection has in flight, as it was read.
    var calls: [8]rules.ServiceFacts = undefined;
    var call_cuts: usize = 0;
    var service_cuts: usize = 0;
    var forwarded_while_disallowed: usize = 0;
    var cuts: usize = 0;
    var steps: usize = 0;
    while (steps < 4000) : (steps += 1) {
        const slot = r.uintLessThan(usize, entries.len);
        const e = &entries[slot];
        switch (r.uintLessThan(u8, 5)) {
            // On a service connection, a call is decided and goes on, its rules permitting, or
            // the one in flight is answered whole.
            4 => if (e.registered and e.service != 0) {
                if (e.call != null) {
                    reg.callOff(e);
                } else {
                    const path = call_paths[r.uintLessThan(usize, call_paths.len)];
                    calls[slot] = .{ .method = "POST", .path = path };
                    const action = rules.decideService(reg.policy.rules, e.service, calls[slot]).action;
                    try testing.expectEqual(Model.serviceAction(reg.policy, e.service, path), action);
                    // A held call goes on only by your yes; a denied one never.
                    const by_you, const goes = switch (action) {
                        .allow => .{ false, true },
                        .hold => .{ true, true },
                        .deny => .{ false, false },
                    };
                    const on = reg.callOn(e, &calls[slot], by_you);
                    try testing.expectEqual(goes, on);
                    if (on) try testing.expect(Model.allowed(reg.policy, e));
                }
            },
            // A connection opens, or one ends.
            0 => if (e.registered) reg.leave(e) else if (r.uintLessThan(u8, 3) == 0) {
                // A call to a service: admitted only under a grant the policy holds.
                const port = ports[r.uintLessThan(usize, ports.len)];
                const got = reg.enterService(e, port);
                try testing.expectEqual(grantOf(reg.policy, port), got);
                if (got) |sv| try testing.expectEqual(sv.grant, e.grant) else try testing.expect(!e.registered);
            } else {
                const ask: Ask = .{ .host = hosts[r.uintLessThan(usize, hosts.len)], .ech = r.uintLessThan(u8, 8) == 0 };
                const got = reg.enter(e, ask, NoHold{});
                // Decided as the model says, except a connection refused for holding more
                // secrets than it can follow.
                const too_many = switch (got) {
                    .refuse => |why| std.mem.eql(u8, why, "too-many-secrets"),
                    .pass, .read, .hold => false,
                };
                if (!too_many) try testing.expect(Model.decision(reg.policy, ask).same(got));
                switch (got) {
                    .refuse => reg.leave(e),
                    .pass, .read, .hold => {},
                }
            },
            // A request is read on a connection: it goes on only if `check` says so.
            1 => if (e.registered) {
                const goes = reg.check(e);
                if (goes and !Model.allowed(reg.policy, e)) forwarded_while_disallowed += 1;
                // A connection told to end ends.
                if (!goes) reg.leave(e);
            },
            // A newer policy, applied: the connections it cut leave, as their threads do.
            else => {
                epoch += 1 + r.uintLessThan(u64, 2);
                const next = try makePolicy(r, epoch, &policies, &grants);
                _ = try reg.begin(next);
                for (&entries) |*x| {
                    if (x.registered and x.isCut()) {
                        cuts += 1;
                        if (x.service != 0) service_cuts += 1;
                        // Cut by its call's rules alone: its grant still held.
                        if (x.call != null) if (grantOf(reg.policy, x.service)) |sv| {
                            if (sv.grant == x.grant) call_cuts += 1;
                        };
                        reg.leave(x);
                    }
                }
                try reg.wait(1000);
                // After the acknowledgement, every connection left is one the policy allows.
                for (&entries) |*x| {
                    if (x.registered) try testing.expect(Model.allowed(reg.policy, x));
                }
                // An older epoch is refused.
                try testing.expectError(error.NotNewer, reg.begin(next));
            },
        }
        try testing.expectEqual(@as(usize, 0), forwarded_while_disallowed);
    }
    // The history narrowed often enough to cut connections, calls to services among them, and
    // calls whose grant still held but whose rules no longer let them go on.
    try testing.expect(cuts > 0);
    try testing.expect(service_cuts > 0);
    try testing.expect(call_cuts > 0);
}

test "model: after every policy applied, no connection the policy in force does not allow is left, and none of them is let through" {
    try registryModel(.none);
}

test "planted: a registry that keeps a call to a service while its port is granted again under another id is caught" {
    if (registryModel(.cut_by_port)) |_| return error.TestUnexpectedResult else |err| switch (err) {
        error.TestUnexpectedResult => {},
        else => return err,
    }
}

test "planted: a registry that keeps a call to a service its narrowed rules no longer let go on is caught" {
    if (registryModel(.call_kept)) |_| return error.TestUnexpectedResult else |err| switch (err) {
        error.TestUnexpectedResult => {},
        else => return err,
    }
}

test "a host denied whole is refused under the rule that denies it whole, not one that denies some of its requests" {
    // The narrow rule has the smaller id. A lookup is refused by the other alone, and so is a
    // connection to a host whose requests are read.
    var p = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["x.example"],"roots":"r","rules":[
        \\ {"id":"a","action":"deny","host":"x.example","method":"POST","reason":"no posts"},
        \\ {"id":"b","action":"deny","host":"x.example","reason":"no such host here"}]}
    );
    defer p.deinit();
    var text: RuleText = undefined;
    const looked = lookupAndRule(&p, "x.example", &text);
    try testing.expectEqual(Lookup.denied, looked.how);
    try testing.expectEqualStrings("b", looked.rule);
    try testing.expectEqualStrings("no such host here", text.reasonText());
    var reg = Registry.init(&p);
    var e: Entry = .{};
    try testing.expectEqualStrings("denied-by-rule", reg.enter(&e, .{ .host = "x.example" }, NoHold{}).refuse);
    defer reg.leave(&e);
    try testing.expectEqualStrings("b", e.refusedRule());
}

test "a connection refused by a rule whose id is longer than an id may be keeps as much of the id as it holds" {
    var cfg = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    );
    defer cfg.deinit();
    // `config.parse` refuses such a rule: it is put in the policy past it.
    const id: [rules.id_max + 1]u8 = @splat('r');
    cfg.rules = &.{.{ .id = &id, .action = .deny, .host = "bad.example.com" }};
    var reg = Registry.init(&cfg);
    var e: Entry = .{};
    try testing.expect(reg.enter(&e, .{ .host = "bad.example.com" }, NoHold{}).same(.{ .refuse = "denied-by-rule" }));
    defer reg.leave(&e);
    try testing.expectEqualStrings(id[0..rules.id_max], e.refusedRule());
}

test "a narrowing shuts the sockets of the connections it cuts and waits for them to leave" {
    var open = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["api.example.com"],"roots":"r","secrets":[{"name":"k","computer":"c1","placeholder":"placeholder-k","value":"value-k-0123456789","hosts":["api.example.com"],"places":["header:x-api-key"]}]}
    );
    defer open.deinit();
    var detached = try parsePolicy(
        \\{"computer":"c1","epoch":2,"mode":"open","read":["api.example.com"],"roots":"r","secrets":[]}
    );
    defer detached.deinit();
    var reg = Registry.init(&open);
    var e: Entry = .{};
    try testing.expect(reg.enter(&e, .{ .host = "api.example.com" }, NoHold{}).same(.read));
    try testing.expectEqual(@as(usize, 1), e.held_len);
    var pair: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    try testing.expect(reg.attach(&e, 0, pair[0]));
    try testing.expect(reg.check(&e));

    // Detaching the secret cuts the connection that holds its value.
    _ = try reg.begin(&detached);
    try testing.expect(e.isCut());
    // Its socket is shut down: a write on it fails, and the peer reads the end.
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), c.read(pair[1], &b, 1));
    try testing.expect(!reg.check(&e));
    // Not acknowledged while it is still there.
    try testing.expectError(error.TimedOut, reg.wait(20));
    reg.leave(&e);
    try reg.wait(20);
    try testing.expectEqual(@as(u64, 2), reg.epoch());
}
