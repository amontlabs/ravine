//! Held requests, and your answers to their asks (`held-requests-and-asks`, `what-an-ask-holds`,
//! `asks-for-a-burst`, `hold-sentence`, `how-a-hold-ends`, `program-gives-up-first`,
//! `limited-ask-unlisted-hosts`). It is the helper's side of the protocol checked in
//! `research/2026-12-08-holds-and-unlisted-hosts-tla/`, whose names this file keeps.
//!
//! - **Only the held request waits.** Each connection runs on its own thread: a request a rule
//!   holds parks that thread here, and every other connection of the computer goes on.
//! - **A fingerprint names the exact request** (`ApprovalBindsExactBody`): its computer, host, port,
//!   method, whole target (path and query) and the SHA-256 of its body as the program sent it; a
//!   connection held as a whole is named by its host and port, and is one Ravine does not read. Your answer, a held request and a late yes
//!   match only by fingerprint. A client request id never joins copies with different bodies:
//!   it is not part of the fingerprint at all.
//! - **Every hold ends** (`EveryHoldEnds`): at Ravine's limit, when the program closes its
//!   connection, or when the computer is paused, stopped or dropped. The request is then refused
//!   as held and not answered, and its ask stays open in the engine.
//! - **An answer is applied under its version** (`AnswerVersionFence`): an answer names the rule
//!   version it was given under, and waits here until the helper holds that version.
//! - **A deny always wins** (`DenyAlwaysWins`): a request a yes releases is decided again by the
//!   rules in force, at release and once more before it is forwarded, and a deny then uses the
//!   yes up.
//! - **A yes is spent once** (`YesSpentOnce`): it is written as spent, durably, before the request
//!   it lets through is forwarded, and the engine is told once it is. While a released request is
//!   on its way, its line takes no other answer, and a yes a deny used up meanwhile lets nothing
//!   through.
//! - **A yes is never lost** (`YesNeverLost`): an answer is written durably when it arrives; a
//!   request a yes released that ends without being forwarded gives the yes back, for the next
//!   exact copy, unless the rules in force now let that copy through or deny it: then the yes is
//!   spent. One there is no room to keep is let go: the engine's line still holds it, and it
//!   sends the answer again once the next copy is held.
//! - **An answer refused leaves nothing**: room for it, on disk and here, is made sure of before
//!   it is applied, so that an answer the engine is told failed never takes effect later.
//! - **A deny needs no room**: it uses the yes up in memory at once, and on disk by a line of its
//!   own or, on a full disk, by writing over the line that holds the yes.
//!
//! - **What a held request is outlives the helper.** It is kept in the log as it is held, so that a yes
//!   that comes after a restart is one the rules can decide, as any other, before a copy comes.
//!
//! The durable log, `answers.log` in the helper's own folder, is outside every checkpoint and
//! never copied into a fork: a fork's requests are not the requests you answered.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const Sha256 = std.crypto.hash.sha2.Sha256;
const http1 = @import("http1.zig");
const model = @import("model.zig");
const net = @import("net.zig");
const rules = @import("rules.zig");

pub const monotonicMs = net.monotonicMs;

pub const Key = [32]u8;

/// The most fields of a held call to a service its fingerprint keeps: every key its rules can
/// name. One left out would be unclear, and a rule that denies by it would refuse the call your
/// yes let go.
pub const fields_kept = rules.rules_max;

/// One field of a held call to a service: its key, and its one value when it read as one.
pub const KeptField = struct {
    key_buf: [rules.field_max]u8 = undefined,
    key_len: u8 = 0,
    value_buf: [rules.field_max]u8 = undefined,
    value_len: u8 = 0,
    one: bool = false,
};

/// The port a request Ravine reads goes to when nothing says otherwise: HTTPS's.
pub const usual_port = 443;

/// The longest host, method and target an ask shows.
pub const host_max = 253;
pub const method_max = 16;
pub const path_shown_max = 256;
/// The longest of what an ask says a request asks for besides (`Fingerprint.asks`).
pub const asks_max = 128;
/// The longest path the rules are asked about again once the request's head is gone. A longer
/// one is not decided here: its request stays held, and the relay decides it on the whole path.
pub const rule_path_max = 1024;

/// What a held request is, exactly: its key is the digest of every part, and the rest is what
/// its ask shows.
pub const Fingerprint = struct {
    key: Key,
    host_buf: [host_max]u8 = undefined,
    host_len: u8 = 0,
    /// The port its ask names: a connection's, or a request's when it is not the usual one; 0 for a
    /// request on `usual_port`.
    port: u16 = 0,
    method_buf: [method_max]u8 = undefined,
    method_len: u8 = 0,
    /// The target the ask shows: path and query, with secrets taken out.
    path_buf: [path_shown_max]u8 = undefined,
    path_len: u16 = 0,
    /// The target, with secrets taken out, was longer than the ask shows: how long it was, and
    /// the first 8 bytes of its SHA-256, which tell it from another that begins the same.
    path_cut: ?struct { bytes: u64, digest: [8]u8 } = null,
    /// The path the rules match, without its query, as the request sent it. Kept in memory
    /// only: it may hold a value of a secret.
    rule_buf: [rule_path_max]u8 = undefined,
    rule_len: u16 = 0,
    /// The rule path was longer than kept here.
    rule_cut: bool = false,
    /// The rule path as the answers log keeps it: with every value of a secret written `*`.
    logged_buf: [rule_path_max]u8 = undefined,
    logged_len: u16 = 0,
    /// The logged rule path was longer than kept here.
    logged_cut: bool = false,
    /// The SHA-256 of the body; all zero on a connection Ravine does not read.
    body: [32]u8 = @splat(0),
    /// Whether Ravine read the request: false for a connection named by host and port alone.
    read: bool = false,
    /// Whether the request asks its server to take another method or path than `method` and
    /// the rule path: the rules then match it as one whose method or path is not known.
    overridden: rules.Overridden = .{},
    /// The request asks to turn its connection into a WebSocket: let through, every message after
    /// it passes too, with no rule and no ask.
    opens_websocket: bool = false,
    /// What it asks for besides its method and target, in the words of an ask, with secrets taken
    /// out: a WebSocket, another method, another path. A yes lets that pass too.
    asks_buf: [asks_max]u8 = undefined,
    asks_len: u8 = 0,
    /// The id of the rule that holds it, as its ask names it; empty when asking on unlisted
    /// hosts holds it. Not part of the key: it is what the ask shows of why.
    held_rule_buf: [rules.id_max]u8 = undefined,
    held_rule_len: u8 = 0,
    /// The kind of the tool a tool rule holds it for; empty when a rule on the request holds it,
    /// or when the tool's kind could not be read.
    held_tool_buf: [rules.tool_kind_max]u8 = undefined,
    held_tool_len: u8 = 0,
    /// Whether a tool rule holds it.
    by_tool: bool = false,
    /// A limited computer's model call: the tools it turns on that may run past the boundary,
    /// which the tool rules decide again each time the request is (`tools_ruled`). They follow
    /// from the body, which the key holds.
    tools: [model.tools_max]model.DeclaredTool = undefined,
    tools_len: u8 = 0,
    /// It turns on more of them than are kept: no rule lets it through.
    tools_overflow: bool = false,
    /// Whether the tool rules decide it.
    tools_ruled: bool = false,
    /// The port of the service of your Mac a held call goes to (`host-service-channel`); 0 for a
    /// request on the network. A call to a service names no host.
    service: u16 = 0,
    /// What its body gave for the keys of the service's rules when it was held, which the rules
    /// decide it by again while it waits. A key not kept is read as unclear. Kept in memory only:
    /// after a restart every key is unclear, which never lets more through.
    fields: [fields_kept]KeptField = undefined,
    fields_len: u8 = 0,
    /// The tools whose kind holds a value of a secret of the computer: the answers log keeps
    /// each as a tool whose kind could not be read, so that no byte of the value is written down
    /// and, after a restart, only a deny matches it.
    tools_hidden: [model.tools_max]bool = @splat(false),

    pub fn host(f: *const Fingerprint) []const u8 {
        return f.host_buf[0..f.host_len];
    }

    /// Keeps what the body gave for each key of `facts` that fits, up to `fields_kept` of them.
    pub fn keepFields(f: *Fingerprint, facts: []const rules.FieldFact) void {
        f.fields_len = 0;
        for (facts) |ff| {
            if (f.fields_len == fields_kept) break;
            if (ff.key.len > rules.field_max) continue;
            const k = &f.fields[f.fields_len];
            k.key_len = @intCast(ff.key.len);
            @memcpy(k.key_buf[0..ff.key.len], ff.key);
            switch (ff.read) {
                .one => |v| {
                    if (v.len > rules.field_max) continue;
                    k.one = true;
                    k.value_len = @intCast(v.len);
                    @memcpy(k.value_buf[0..v.len], v);
                },
                .unclear => {
                    k.one = false;
                    k.value_len = 0;
                },
            }
            f.fields_len += 1;
        }
    }

    /// The fields kept, as the rules read them, in `buf`.
    pub fn keptFields(f: *const Fingerprint, buf: *[fields_kept]rules.FieldFact) []const rules.FieldFact {
        for (f.fields[0..f.fields_len], buf[0..f.fields_len]) |*k, *out| {
            out.* = .{ .key = k.key_buf[0..k.key_len], .read = if (k.one) .{ .one = k.value_buf[0..k.value_len] } else .unclear };
        }
        return buf[0..f.fields_len];
    }
    /// The id of the rule that holds it; empty when asking on unlisted hosts does.
    pub fn heldRule(f: *const Fingerprint) []const u8 {
        return f.held_rule_buf[0..f.held_rule_len];
    }
    /// The kind of the tool a tool rule holds it for.
    pub fn heldTool(f: *const Fingerprint) []const u8 {
        return f.held_tool_buf[0..f.held_tool_len];
    }

    /// Says which rule holds it, and, for a tool rule, the kind of the tool, each cut to what
    /// is kept.
    pub fn heldBy(f: *Fingerprint, rule_id: []const u8, tool: ?[]const u8) void {
        f.held_rule_len = @intCast(@min(rule_id.len, f.held_rule_buf.len));
        @memcpy(f.held_rule_buf[0..f.held_rule_len], rule_id[0..f.held_rule_len]);
        const kind = tool orelse "";
        f.by_tool = tool != null;
        f.held_tool_len = @intCast(@min(kind.len, f.held_tool_buf.len));
        @memcpy(f.held_tool_buf[0..f.held_tool_len], kind[0..f.held_tool_len]);
    }

    /// Keeps the tools of a model call for the tool rules to decide again.
    pub fn ruleTools(f: *Fingerprint, tools: []const model.DeclaredTool, overflow: bool) void {
        const n = @min(tools.len, f.tools.len);
        @memcpy(f.tools[0..n], tools[0..n]);
        f.tools_len = @intCast(n);
        f.tools_overflow = overflow or tools.len > n;
        f.tools_ruled = true;
        f.tools_hidden = @splat(false);
    }

    /// Says the kind of tool `i` holds a value of a secret (`tools_hidden`).
    pub fn hideTool(f: *Fingerprint, i: usize) void {
        f.tools_hidden[i] = true;
    }

    /// The tools the tool rules decide, as they read them, in `buf`.
    pub fn ruledTools(f: *const Fingerprint, buf: *[model.tools_max]rules.Tool) []const rules.Tool {
        return model.ruledTools(f.tools[0..f.tools_len], buf);
    }
    pub fn method(f: *const Fingerprint) []const u8 {
        return f.method_buf[0..f.method_len];
    }
    pub fn path(f: *const Fingerprint) []const u8 {
        return f.path_buf[0..f.path_len];
    }
    pub fn asks(f: *const Fingerprint) []const u8 {
        return f.asks_buf[0..f.asks_len];
    }

    /// What an ask shows after the method: the target, and before it, in brackets, what the request
    /// asks for besides. A target starts with `/`, so none reads as those words; they come first, so
    /// that a long one does not push them out of sight.
    pub fn shownTarget(f: *const Fingerprint, buf: *[path_shown_max]u8) []const u8 {
        if (f.asks_len == 0) return f.path();
        const said = std.fmt.bufPrint(buf, "({s}) ", .{f.asks()}) catch return f.path();
        const n = @min(f.path_len, buf.len - said.len);
        @memcpy(buf[said.len..][0..n], f.path_buf[0..n]);
        return buf[0 .. said.len + n];
    }

    /// The path the rules match, or null when it was too long to keep.
    pub fn rulePath(f: *const Fingerprint) ?[]const u8 {
        if (f.rule_cut) return null;
        return f.rule_buf[0..f.rule_len];
    }

    /// What the ask shows of the target, given already cleared of secrets: at most
    /// `path_shown_max` bytes of it.
    pub fn show(f: *Fingerprint, shown: []const u8) void {
        f.path_len = @intCast(@min(shown.len, path_shown_max));
        @memcpy(f.path_buf[0..f.path_len], shown[0..f.path_len]);
        f.path_cut = null;
        if (shown.len <= path_shown_max) return;
        var sum: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(shown, &sum, .{});
        f.path_cut = .{ .bytes = shown.len, .digest = sum[0..8].* };
    }

    /// The method the ask shows, given already cleared of secrets.
    pub fn showMethod(f: *Fingerprint, shown: []const u8) void {
        f.method_len = @intCast(@min(shown.len, method_max));
        @memcpy(f.method_buf[0..f.method_len], shown[0..f.method_len]);
    }

    /// The path the rules match, and the answers log keeps until `logRulePath` says otherwise.
    pub fn setRulePath(f: *Fingerprint, rule_path: []const u8) void {
        f.rule_cut = rule_path.len > rule_path_max;
        f.rule_len = if (f.rule_cut) 0 else @intCast(rule_path.len);
        @memcpy(f.rule_buf[0..f.rule_len], rule_path[0..f.rule_len]);
        f.logRulePath(rule_path);
    }

    /// What the answers log keeps of the rule path, given already cleared of secrets.
    pub fn logRulePath(f: *Fingerprint, cleared: []const u8) void {
        f.logged_cut = cleared.len > rule_path_max;
        f.logged_len = if (f.logged_cut) 0 else @intCast(cleared.len);
        @memcpy(f.logged_buf[0..f.logged_len], cleared[0..f.logged_len]);
    }

    /// A request Ravine reads: the host, port, method, whole target and body hash make the key.
    pub fn ofRequest(host_name: []const u8, port_number: u16, method_name: []const u8, target: []const u8, body_sha: [32]u8) Fingerprint {
        var b = Begun.of(host_name, port_number, method_name, target);
        return b.finish(body_sha);
    }

    /// A request's fingerprint begun from its head, finished once its body was read: the head's
    /// bytes are not kept that long.
    pub const Begun = struct {
        h: Sha256,
        f: Fingerprint,

        /// Begun from the request's whole target, path and query: both are part of what was
        /// asked for. The ask shows the target and the rules match its path until the caller
        /// sets them otherwise (`show`, `setRulePath`).
        pub fn of(host_name: []const u8, port_number: u16, method_name: []const u8, target: []const u8) Begun {
            var h = Sha256.init(.{});
            part(&h, "request-on-port");
            part(&h, host_name);
            var p: [2]u8 = undefined;
            std.mem.writeInt(u16, &p, port_number, .big);
            h.update(&p);
            part(&h, method_name);
            part(&h, target);
            var f: Fingerprint = .{ .key = @splat(0), .read = true, .port = if (port_number == usual_port) 0 else port_number };
            f.setHost(host_name);
            f.method_len = @intCast(@min(method_name.len, method_max));
            @memcpy(f.method_buf[0..f.method_len], method_name[0..f.method_len]);
            f.show(target);
            const q = std.mem.findScalar(u8, target, '?') orelse target.len;
            f.setRulePath(target[0..q]);
            return .{ .h = h, .f = f };
        }

        /// A call to the service on `port` under grant `grant_id`, begun from its whole target:
        /// the port, the grant, method, target and body make its key, and its ask names no host.
        /// A yes kept for the next copy is a yes under that grant: a revoke and a new grant of
        /// the port make another key, which no yes given before matches.
        pub fn ofService(port_number: u16, grant_id: u64, method_name: []const u8, target: []const u8) Begun {
            var b = of("", usual_port, method_name, target);
            var h = Sha256.init(.{});
            part(&h, "service");
            var p: [2]u8 = undefined;
            std.mem.writeInt(u16, &p, port_number, .big);
            h.update(&p);
            var g: [8]u8 = undefined;
            std.mem.writeInt(u64, &g, grant_id, .big);
            h.update(&g);
            part(&h, method_name);
            part(&h, target);
            b.h = h;
            b.f.service = port_number;
            return b;
        }

        /// Says the request asks its server to take another method or path, by a header with
        /// this value or by its query (`value` empty): the key then holds that, so that a yes for
        /// the request is not a yes for it with another override.
        pub fn override(b: *Begun, what: enum { method, path }, value: []const u8) void {
            switch (what) {
                .method => {
                    part(&b.h, "override-method");
                    b.f.overridden.method = true;
                },
                .path => {
                    part(&b.h, "override-path");
                    b.f.overridden.path = true;
                },
            }
            part(&b.h, value);
        }

        /// Says every override `request` carries (`http1.Request.overrides`): each header that
        /// asks for one with its value, and `_method` in its query, which the target holds.
        pub fn overridesOf(b: *Begun, request: *const http1.Request, head: []const u8) void {
            if (request.query) |q| if (http1.queryOverridesMethod(q.of(head))) b.override(.method, "");
            for (request.headers()) |h| switch (http1.overrideOf(h.name.of(head)) orelse continue) {
                .method => b.override(.method, h.value.of(head)),
                .path => b.override(.path, h.value.of(head)),
            };
        }

        /// Says the request asks for another protocol on its connection (`Upgrade`): the key then
        /// holds that, so that a yes for the plain request is not a yes for the channel, whether or
        /// not the rest of its handshake is there.
        pub fn upgradeOf(b: *Begun, request: *const http1.Request) void {
            if (request.fields.upgrade_websocket) {
                part(&b.h, "upgrade-websocket");
                b.f.opens_websocket = true;
            }
            if (request.fields.upgrade_other) part(&b.h, "upgrade-other");
        }

        pub fn finish(b: *Begun, body_sha: [32]u8) Fingerprint {
            b.h.update(&body_sha);
            var f = b.f;
            f.key = b.h.finalResult();
            f.body = body_sha;
            return f;
        }
    };

    /// A connection held as a whole, which Ravine does not read: its host and port make the key.
    /// The word before them says it is unread: a yes for a host while it was read, or one kept by
    /// a helper that did not tell the two apart, is no yes for a tunnel that carries anything.
    pub fn ofConnection(host_name: []const u8, port_number: u16) Fingerprint {
        var h = Sha256.init(.{});
        part(&h, "connection-unread");
        part(&h, host_name);
        var p: [2]u8 = undefined;
        std.mem.writeInt(u16, &p, port_number, .big);
        h.update(&p);
        var f: Fingerprint = .{ .key = h.finalResult(), .port = port_number };
        f.setHost(host_name);
        return f;
    }

    fn setHost(f: *Fingerprint, host_name: []const u8) void {
        f.host_len = @intCast(@min(host_name.len, host_max));
        for (host_name[0..f.host_len], f.host_buf[0..f.host_len]) |ch, *out| out.* = std.ascii.toLower(ch);
    }
};

fn part(h: *Sha256, bytes: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, bytes.len, .little);
    h.update(&len);
    h.update(bytes);
}

/// The SHA-256 of a body.
pub fn bodyHash(body: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(body, &out, .{});
    return out;
}

/// Your four answers to an ask line (`limited-ask-unlisted-hosts`).
pub const Answer = enum(u8) {
    /// This exact request passes once; nothing else changes.
    once = 1,
    /// The host joins the computer's list, at a new rule version.
    add = 2,
    /// This attempt is refused; nothing else changes.
    deny = 3,
    /// A deny rule for the host, at a new rule version.
    always = 4,

    pub fn parse(text: []const u8) ?Answer {
        if (std.mem.eql(u8, text, "allow-once")) return .once;
        if (std.mem.eql(u8, text, "allow-and-add")) return .add;
        if (std.mem.eql(u8, text, "deny")) return .deny;
        if (std.mem.eql(u8, text, "always-deny")) return .always;
        return null;
    }

    pub fn name(a: Answer) []const u8 {
        return switch (a) {
            .once => "allow-once",
            .add => "allow-and-add",
            .deny => "deny",
            .always => "always-deny",
        };
    }

    pub fn yes(a: Answer) bool {
        return switch (a) {
            .once, .add => true,
            .deny, .always => false,
        };
    }
};

/// One answer, as the engine sends it: the line it answers, by fingerprint and the line's
/// generation, and the rule version it was given under.
pub const Given = struct {
    key: Key,
    /// The engine's number of the ask line for this fingerprint: a line answered and done opens a
    /// new generation for the next copy.
    gen: u32,
    answer: Answer,
    version: u64,
};

/// A yes a request carries until it is forwarded or given back.
pub const Yes = struct { key: Key, gen: u32, version: u64 };

/// Why a hold ended without the request going on.
pub const Ended = enum {
    /// Ravine's limit passed.
    limit,
    /// The program closed its connection, or cancelled the request.
    closed,
    /// The computer is paused, stopped or dropped, or the helper ends.
    stopped,
    /// A deny rule in force matched it.
    rule,
    /// You answered Deny or Always deny.
    you,
    /// Another copy of the same request was let through by the yes: a yes lets pass only its
    /// newest copy.
    other_copy,
    /// Too many requests of the computer are held already: this one is refused at once.
    full,
};

/// What becomes of a request when it reaches the boundary.
pub const Admitted = union(enum) {
    /// Goes on, with the late yes it matched, if any.
    go: ?Yes,
    /// Refused at once.
    refuse: Ended,
    /// Parked: the caller waits on it with `wait`.
    parked,
};

/// What becomes of a parked request once its hold ended.
pub const Outcome = union(enum) {
    /// Goes on. A yes it carries is spent before it is forwarded, or given back.
    go: ?Yes,
    /// Refused, and why.
    refuse: Ended,
};

/// A request parked on its thread.
pub const Waiter = struct {
    fp: Fingerprint,
    /// Set once the hold ends; read by the parked thread.
    outcome: ?Outcome = null,
    /// Monotonic admission sequence: the newest copy is the one a yes releases.
    seq: u64 = 0,
    next: ?*Waiter = null,
    linked: bool = false,
};

/// What the table tells the engine, and asks of the rules in force. Every function is called
/// with the table's lock held: none may call back into the table.
pub const Hooks = struct {
    ctx: *anyopaque,
    /// A request is held: it opens or joins a line of the computer's open ask.
    held: *const fn (ctx: *anyopaque, fp: *const Fingerprint, copies: u16) void,
    /// A yes was spent by the request it let go: the engine marks its line done.
    spent: *const fn (ctx: *anyopaque, key: Key, gen: u32) void,
    /// A line is done though no request went on by a yes of it, and why: the engine marks it done.
    /// Null: said by `spent`.
    used_up: ?*const fn (ctx: *anyopaque, key: Key, gen: u32, why: UsedUp) void = null,
    /// The same yes said spent again, to an engine that may not have heard it: nothing happened
    /// now. Null: said by `spent`.
    spent_again: ?*const fn (ctx: *anyopaque, key: Key, gen: u32) void = null,
    /// The action the rules in force give a request with this fingerprint now, or null when no
    /// rule matches.
    decide: *const fn (ctx: *anyopaque, fp: *const Fingerprint) ?Action,
    /// A held request ended without going on: its line stays open, and shows how it ended.
    /// Told once no other copy of it waits: until then the line is still one of a held request.
    ended: ?*const fn (ctx: *anyopaque, fp: *const Fingerprint, why: Ended) void = null,
    /// A yes there was no room to keep, or that a damaged log named, was let go: the engine's line
    /// holds it still.
    let_go: ?*const fn (ctx: *anyopaque, key: Key, gen: u32) void = null,
};

pub const Action = enum { allow, hold, deny };

/// What closed an answered line without a request going on by its yes.
pub const UsedUp = enum {
    /// Your Deny, on a line that had no yes.
    denied,
    /// The answer was taken back before its yes was used: you set its line aside, or the rule an
    /// Allow & add adds failed. The engine says so with a Deny of the line.
    withdrawn,
    /// Your rules or your network settings decide the request the yes was for: a rule that names it,
    /// its host on the list, or the network open or closed.
    rule,
    /// An older helper kept the yes under a name no request has any more.
    older,
};

/// The most late yeses one helper keeps, the most answers that wait for their rule version, and
/// the most requests it holds at once. Spent yeses are all kept: each is one answer you gave, and one forgotten could let its
/// request through again.
pub const late_max = 256;
pub const pending_max = 256;
pub const parked_max = 64;
/// How many of the yeses spent last a reconnected engine is told again.
pub const reraised_spent_max = 64;
/// The fingerprints of requests held lately, kept to decide an answer that comes after its
/// hold ended.
const seen_max = 64;

/// The log's file name in the helper's folder.
pub const log_name = "answers.log";
/// Past this size, and twice the size it had when last written again, the log is written again
/// with only what is live.
const log_compact_bytes = 256 * 1024;

/// A yes kept for the next exact copy. Its fingerprint is known when a copy was held since the
/// helper started: the rules can then decide it before any copy comes. `logged` says the log
/// holds it as a late yes, not only as the answer that gave it.
const Late = struct {
    key: Key,
    gen: u32,
    version: u64,
    fp: ?Fingerprint = null,
    logged: bool = false,
    /// Read back from the line of a helper that named requests and connections in another way: no
    /// request matches its key any more.
    ended: bool = false,

    /// What stands before the version in its line when the line says what it is for: a line without
    /// it was written by a helper whose keys no request or connection has any more. Read as a
    /// number's sign, it changes nothing for such a helper.
    fn mark(l: *const Late) []const u8 {
        return if (l.fp != null) key_mark else "";
    }

    fn yes(l: *const Late) Yes {
        return .{ .key = l.key, .gen = l.gen, .version = l.version };
    }
};
const key_mark = "+";
const Spent = struct { key: Key, gen: u32 };

pub const Error = error{ Full, LogFailed };

/// Tests only: faults planted in the table, so that a test of the protocol's laws shows each
/// law is checked on what the table does. Outside tests none is ever on.
pub const Faults = struct {
    /// An answer is applied before the helper holds its rule version.
    ignore_version: bool = false,
    /// A yes releases a request a deny in force matches.
    release_under_deny: bool = false,
    /// A hold past Ravine's limit stays parked.
    keep_parked: bool = false,
    /// A yes given after its hold ended is dropped.
    forget_late: bool = false,
    /// A yes releases nothing.
    hold_released: bool = false,
    /// A newer rule version is never taken.
    stale_version: bool = false,
    /// What is written is not made durable: for a history whose crashes end the helper, never
    /// the Mac, so that the log holds every write either way.
    unflushed: bool = false,
    /// How many times from now what is written is not made durable, and the disk says so.
    flush_fails: usize = 0,
    /// The log cannot be cut back.
    cut_fails: bool = false,
    /// The folder's entry for a log written again is never made durable.
    folder_flush_fails: bool = false,
    /// What the disk takes of the log.
    disk: Disk = .ok,
    /// An answer the disk did not take is applied when the next version comes.
    keep_failed: bool = false,
    /// A yes a deny used up is not written spent, nor remembered as owed.
    forget_used_up: bool = false,
};

/// Tests only: what a disk takes. A full one lets what is there be written over.
pub const Disk = enum {
    ok,
    full,
    dead,

    /// Whether a new line fits.
    pub fn grows(d: Disk) bool {
        return switch (d) {
            .ok => true,
            .full, .dead => false,
        };
    }

    /// Whether anything is written at all.
    pub fn writes(d: Disk) bool {
        return switch (d) {
            .ok, .full => true,
            .dead => false,
        };
    }
};

pub const Table = struct {
    mutex: c.pthread_mutex_t = .{},
    changed: c.pthread_cond_t = .{},
    hooks: Hooks,
    /// The rule version in force.
    version: u64,
    head: ?*Waiter = null,
    parked_n: usize = 0,
    next_seq: u64 = 0,
    late: std.ArrayList(Late) = .empty,
    pending: std.ArrayList(Given) = .empty,
    spent: std.AutoArrayHashMapUnmanaged(Spent, void) = .empty,
    /// Yeses a released request carries now, each with that request's fingerprint: their lines take
    /// no other answer until the yes is spent or given back.
    going: std.ArrayList(Late) = .empty,
    /// Yeses spent here that the log does not say are spent yet: the disk took no write.
    owed: std.ArrayList(Spent) = .empty,
    seen: std.ArrayList(Fingerprint) = .empty,
    gpa: std.mem.Allocator,
    /// The durable log, or -1 when the table keeps nothing on disk (a test that says so).
    log_fd: c.fd_t = -1,
    log_dir: ?[:0]const u8 = null,
    /// The bytes of the log's whole lines, each of them durable but those of held requests since the
    /// last that is (`keepSeen`).
    log_bytes: usize = 0,
    /// A write that failed may have left more than `log_bytes` in the file.
    torn: bool = false,
    /// What lies past `log_bytes` is the line of an answer that was taken: it is not cut off, the log
    /// is written again.
    unsure: bool = false,
    /// The log was written again, and its folder may still name the one before after a crash.
    folder_unsure: bool = false,
    /// The log's size when it was last written again.
    compacted_bytes: usize = 0,
    /// Past this size, and twice `compacted_bytes`, the log is written again.
    compact_bytes: usize = log_compact_bytes,
    /// Tests only (`Faults`).
    faults: Faults = .{},

    /// Initializes `t` in place at rule version `version`, with what `dir/answers.log` holds read
    /// back. `dir` null keeps nothing on disk. Preferred over `init` whenever `t` is already at
    /// its final address, so `pthread_cond_t` is initialized in place.
    pub fn initInPlace(t: *Table, gpa: std.mem.Allocator, hooks: Hooks, version: u64, dir: ?[:0]const u8) Error!void {
        return t.initWith(gpa, hooks, version, dir, .{});
    }

    /// `initInPlace` with `faults` planted before the log is read. Tests only.
    pub fn initWith(t: *Table, gpa: std.mem.Allocator, hooks: Hooks, version: u64, dir: ?[:0]const u8, faults: Faults) Error!void {
        t.* = .{ .gpa = gpa, .hooks = hooks, .version = version, .faults = faults };
        errdefer t.deinit();
        net.monotonicCond(&t.changed);
        if (dir) |d| {
            const owned = gpa.dupeSentinel(u8, d, 0) catch return error.Full;
            t.log_dir = owned;
            // No other thread holds the table yet, so its lock is not taken (and never copied
            // while held).
            try t.load(owned);
        }
    }

    /// A table at rule version `version`, with what `dir/answers.log` holds read back. `dir`
    /// null keeps nothing on disk.
    pub fn init(gpa: std.mem.Allocator, hooks: Hooks, version: u64, dir: ?[:0]const u8) Error!Table {
        var t: Table = undefined;
        try t.initInPlace(gpa, hooks, version, dir);
        return t;
    }

    /// Makes room in memory for one more live yes, whatever becomes of it: from here to its end
    /// nothing that happens to it can fail for want of memory.
    fn reserveYes(t: *Table) error{Full}!void {
        const live = t.late.items.len + t.going.items.len + t.pending.items.len + 1;
        t.late.ensureTotalCapacity(t.gpa, live) catch return error.Full;
        t.going.ensureTotalCapacity(t.gpa, live) catch return error.Full;
        t.pending.ensureTotalCapacity(t.gpa, live) catch return error.Full;
        t.spent.ensureUnusedCapacity(t.gpa, live) catch return error.Full;
        t.owed.ensureUnusedCapacity(t.gpa, live) catch return error.Full;
    }

    pub fn deinit(t: *Table) void {
        t.late.deinit(t.gpa);
        t.pending.deinit(t.gpa);
        t.spent.deinit(t.gpa);
        t.going.deinit(t.gpa);
        t.owed.deinit(t.gpa);
        t.seen.deinit(t.gpa);
        if (t.log_dir) |d| {
            t.gpa.free(d);
            t.log_dir = null;
        }
        if (t.log_fd >= 0) _ = c.close(t.log_fd);
        t.log_fd = -1;
        _ = c.pthread_cond_destroy(&t.changed);
        _ = c.pthread_mutex_destroy(&t.mutex);
    }

    fn lock(t: *Table) void {
        _ = c.pthread_mutex_lock(&t.mutex);
    }
    fn unlock(t: *Table) void {
        t.compactIfGrown();
        _ = c.pthread_mutex_unlock(&t.mutex);
    }

    // --- the durable log

    fn load(t: *Table, dir: [:0]const u8) Error!void {
        var path_buf: [1024]u8 = undefined;
        const path = std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir, log_name }, 0) catch return error.LogFailed;
        const fd = c.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.LogFailed;
        t.log_fd = fd;
        var answers: std.ArrayList(Given) = .empty;
        defer answers.deinit(t.gpa);
        var lates: std.ArrayList(Late) = .empty;
        defer lates.deinit(t.gpa);
        var buf: [64 * 1024]u8 = undefined;
        var carry: usize = 0;
        var damaged = false;
        // Past the start of a line longer than any this file writes.
        var in_long = false;
        _ = c.lseek(fd, 0, c.SEEK.SET);
        while (true) {
            const n = c.read(fd, buf[carry..].ptr, buf.len - carry);
            if (n < 0) return error.LogFailed;
            const have = carry + @as(usize, @intCast(n));
            var start: usize = 0;
            while (std.mem.findScalarPos(u8, buf[0..have], start, '\n')) |nl| {
                if (in_long) in_long = false else t.replay(buf[start..nl], &answers, &lates) catch |err| switch (err) {
                    error.OutOfMemory => return error.Full,
                    error.Bad => damaged = true,
                };
                start = nl + 1;
            }
            std.mem.copyForwards(u8, buf[0 .. have - start], buf[start..have]);
            carry = have - start;
            t.log_bytes += @intCast(n);
            if (n == 0) break;
            if (carry == buf.len) {
                damaged = true;
                in_long = true;
                carry = 0;
            }
        }
        // A last line with no newline is one a crash cut: it never counted, and it goes, so that
        // the next line written starts a line of its own.
        if (carry > 0) {
            t.log_bytes -= carry;
            if (c.ftruncate(fd, @intCast(t.log_bytes)) != 0) return error.LogFailed;
        }
        // What is live: late yeses not spent, each once however often it was given back, and
        // answers neither spent nor turned into a late yes, which are applied again (a request
        // they released ended with the helper). Those there is no room for are let go, and all are
        // when a line cannot be read: it may be the one that said a yes was spent.
        var let_go = false;
        for (lates.items) |l| {
            if (t.isSpent(l.key, l.gen) or t.findLate(l.key, l.gen) != null) continue;
            try t.reserveYes();
            // One that can let nothing go is spent, so that its ask line closes: it would take the
            // place of another for good. The engine is told now, and each time it connects.
            if (l.ended) {
                const sp: Spent = .{ .key = l.key, .gen = l.gen };
                t.spent.putAssumeCapacity(sp, {});
                t.owed.appendAssumeCapacity(sp);
                t.sayUsedUp(l.key, l.gen, .older);
            } else if (damaged or t.late.items.len >= late_max) {
                t.letGo(l.key, l.gen);
                let_go = true;
            } else t.late.appendAssumeCapacity(l);
        }
        // All of them wait before the first is applied: applying one can write the log again, from
        // what the table holds.
        for (answers.items) |a| {
            if (t.isSpent(a.key, a.gen) or t.findLate(a.key, a.gen) != null or t.findPending(a.key, a.gen) != null) continue;
            try t.reserveYes();
            t.pending.appendAssumeCapacity(a);
        }
        // Those before `i` wait for a later version.
        var i: usize = 0;
        while (i < t.pending.items.len) {
            const a = t.pending.items[i];
            const waits = a.version > t.version;
            if (a.answer.yes() and (damaged or (if (waits) i >= pending_max else t.late.items.len >= late_max))) {
                _ = t.pending.orderedRemove(i);
                t.letGo(a.key, a.gen);
                let_go = true;
            } else if (waits and i < pending_max) {
                i += 1;
            } else t.applyLocked(t.pending.orderedRemove(i));
        }
        // Written again without what was let go, so that no later start finds it. A log that could
        // not be is read whole next time.
        if (let_go or damaged or t.log_bytes > log_compact_bytes) t.compact() catch |err| switch (err) {
            error.LogFailed, error.Full => {},
        };
        t.settleOwed();
        t.compacted_bytes = t.log_bytes;
    }

    fn replay(t: *Table, line: []const u8, answers: *std.ArrayList(Given), lates: *std.ArrayList(Late)) error{ Bad, OutOfMemory }!void {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = it.next() orelse return;
        var key: Key = undefined;
        _ = std.fmt.hexToBytes(&key, it.next() orelse return error.Bad) catch return error.Bad;
        const gen = std.fmt.parseInt(u32, it.next() orelse return error.Bad, 10) catch return error.Bad;
        if (std.mem.eql(u8, kind, "S")) {
            // Of a line no ask has: what a held request was (`keepSeen`).
            if (gen == held_gen) {
                if (fpRead(key, &it) catch null) |fp| _ = t.remember(&fp);
            } else try t.markSpent(key, gen);
        } else if (std.mem.eql(u8, kind, "A")) {
            const given = Answer.parse(it.next() orelse return error.Bad) orelse return error.Bad;
            const version = std.fmt.parseInt(u64, it.next() orelse return error.Bad, 10) catch return error.Bad;
            try answers.append(t.gpa, .{ .key = key, .gen = gen, .answer = given, .version = version });
        } else if (std.mem.eql(u8, kind, "L")) {
            const text = it.next() orelse return error.Bad;
            const version = std.fmt.parseInt(u64, text, 10) catch return error.Bad;
            const fp = try fpRead(key, &it);
            // The key of a call to a service is made as it always was.
            const ended = if (fp) |*f| f.service == 0 and !std.mem.startsWith(u8, text, key_mark) else false;
            try lates.append(t.gpa, .{ .key = key, .gen = gen, .version = version, .fp = fp, .logged = true, .ended = ended });
        } else return error.Bad;
    }

    /// Appends one line to `text`.
    fn addLine(t: *Table, text: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) Error!void {
        var buf: [line_max]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return error.LogFailed;
        text.appendSlice(t.gpa, line) catch return error.Full;
    }

    /// Appends one line to the log and makes it durable before returning. One that fails leaves
    /// nothing of it: what a full disk took of the line, or a line that is not durable, goes.
    /// `Unsure` when the whole line is there, neither durable nor to be cut off: a start may read
    /// it, or not.
    fn append(t: *Table, comptime fmt: []const u8, args: anytype) error{ LogFailed, Unsure }!void {
        if (t.log_fd < 0) return;
        var buf: [line_max]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return error.LogFailed;
        if (builtin.is_test and !t.faults.disk.grows()) return error.LogFailed;
        try t.mend();
        const whole = writeAll(t.log_fd, line);
        if (whole and t.makeDurable(t.log_fd)) {
            t.log_bytes += line.len;
            return;
        }
        t.torn = true;
        if (t.cutBack()) return error.LogFailed;
        // A line with no end is never read.
        return if (whole) error.Unsure else error.LogFailed;
    }

    /// Cuts the log back to its whole lines after a write that failed. Returns whether it is.
    fn cutBack(t: *Table) bool {
        if (builtin.is_test and t.faults.cut_fails) return false;
        if (c.ftruncate(t.log_fd, @intCast(t.log_bytes)) != 0 or !t.makeDurable(t.log_fd)) return false;
        t.torn = false;
        return true;
    }

    /// Mends the log after a write that failed, before anything else is written: nothing goes past
    /// what is not known to be there or gone. What cannot be cut off, or must not be, goes by
    /// writing the log again.
    fn mend(t: *Table) error{LogFailed}!void {
        if (t.torn and (t.unsure or !t.cutBack())) t.compact() catch |err| switch (err) {
            error.LogFailed, error.Full => return error.LogFailed,
        };
        if (!t.settleFolder()) return error.LogFailed;
    }

    /// Makes the folder's entry for a log written again durable. Until it is, a crash may bring back
    /// the log before, without what was written since.
    fn settleFolder(t: *Table) bool {
        if (!t.folder_unsure) return true;
        if (builtin.is_test and t.faults.folder_flush_fails) return false;
        const dir = t.log_dir orelse return false;
        const dfd = c.open(dir.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
        if (dfd < 0) return false;
        defer _ = c.close(dfd);
        if (!t.makeDurable(dfd)) return false;
        t.folder_unsure = false;
        return true;
    }

    /// Says in the log that a yes is spent, durably: by a line of its own, or, when the disk has
    /// no room for one, by writing over the line that holds the yes, which takes none.
    fn writeSpent(t: *Table, key: Key, gen: u32) bool {
        t.append("S {x} {d}", .{ key, gen }) catch return t.writeOver(key, gen);
        return true;
    }

    /// Turns the log's line of a live yes into one that says it is spent: its first letter, `A` or
    /// `L`, becomes `S`, and a line of `S` is read by its key and number alone. Returns whether the
    /// log says it, durably. Any one line of the yes is enough: spent wins over the others.
    fn writeOver(t: *Table, key: Key, gen: u32) bool {
        const dir = t.log_dir orelse return false;
        if (builtin.is_test and !t.faults.disk.writes()) return false;
        if (!t.settleFolder()) return false;
        var path_buf: [1024]u8 = undefined;
        const path = std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir, log_name }, 0) catch return false;
        // Opened again: a file open to append writes at its end whatever place it is given.
        const fd = c.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, @as(c.mode_t, 0));
        if (fd < 0) return false;
        defer _ = c.close(fd);
        var name_buf: [96]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, " {x} {d} ", .{ key, gen }) catch return false;
        var buf: [64 * 1024]u8 = undefined;
        // Up to the file's end: the line of an answer taken may lie past the durable ones.
        const end_at = c.lseek(fd, 0, c.SEEK.END);
        if (end_at < 0) return false;
        const size: usize = @intCast(end_at);
        var at: usize = 0;
        while (at < size) {
            const n = c.pread(fd, &buf, @min(buf.len, size - at), @intCast(at));
            if (n <= 0) return false;
            const have = buf[0..@intCast(n)];
            var start: usize = 0;
            while (std.mem.findScalarPos(u8, have, start, '\n')) |nl| {
                const line = have[start..nl];
                if (line.len > name.len and (line[0] == 'A' or line[0] == 'L') and std.mem.startsWith(u8, line[1..], name)) {
                    return c.pwrite(fd, "S", 1, @intCast(at + start)) == 1 and t.makeDurable(fd);
                }
                start = nl + 1;
            }
            if (start == 0) return false;
            at += start;
        }
        return false;
    }

    /// Writes down the yeses spent while the disk took no write, each that it takes now: a full disk
    /// takes one with a line to write over, and not one that needs a line of its own.
    fn settleOwed(t: *Table) void {
        var i: usize = 0;
        while (i < t.owed.items.len) {
            const sp = t.owed.items[i];
            const written = t.writeSpent(sp.key, sp.gen);
            // A log written again on the way holds every spend, and nothing is owed any more.
            if (t.owed.items.len == 0) return;
            if (written) _ = t.owed.orderedRemove(i) else i += 1;
        }
    }

    /// Writes the log again with only what is live, once it doubled since it was last written
    /// again. Called as the lock is let go, so that it writes what the table holds once a change
    /// is whole: a yes just spent is written spent, never as the late yes it was a moment before.
    fn compactIfGrown(t: *Table) void {
        if (t.log_fd < 0 or t.log_bytes <= t.compact_bytes or t.log_bytes / 2 <= t.compacted_bytes) return;
        t.compact() catch |err| switch (err) {
            error.LogFailed, error.Full => {},
        };
        t.compacted_bytes = t.log_bytes;
    }

    /// Writes what is live to a new file, makes it durable once, puts it in the log's place and
    /// makes the folder's new entry durable.
    fn compact(t: *Table) Error!void {
        const dir = t.log_dir orelse return;
        if (builtin.is_test and !t.faults.disk.grows()) return error.LogFailed;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(t.gpa);
        for (t.spent.keys()) |sp| try t.addLine(&text, "S {x} {d}", .{ sp.key, sp.gen });
        var fp_buf: [fp_text_max]u8 = undefined;
        for (t.seen.items) |*f| if (keptWhole(f)) try t.addLine(&text, "S {x} {d}{s}", .{ f.key, held_gen, fpText(f, &fp_buf) });
        for (t.late.items) |*l| try t.addLine(&text, "L {x} {d} {s}{d}{s}", .{ l.key, l.gen, l.mark(), l.version, fpText(if (l.fp) |*f| f else null, &fp_buf) });
        // A yes a released request carries comes back as a late yes if the helper crashes
        // before it is spent: the answer that gave it is not written again.
        for (t.going.items) |*y| try t.addLine(&text, "L {x} {d} {s}{d}{s}", .{ y.key, y.gen, y.mark(), y.version, fpText(if (y.fp) |*f| f else null, &fp_buf) });
        for (t.pending.items) |a| try t.addLine(&text, "A {x} {d} {s} {d}", .{ a.key, a.gen, a.answer.name(), a.version });
        var tmp_buf: [1024]u8 = undefined;
        var path_buf: [1024]u8 = undefined;
        const tmp = std.mem.printSentinel(&tmp_buf, "{s}/{s}.new", .{ dir, log_name }, 0) catch return error.LogFailed;
        const path = std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir, log_name }, 0) catch return error.LogFailed;
        const fd = c.open(tmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.LogFailed;
        if (!writeAll(fd, text.items) or !t.makeDurable(fd) or c.rename(tmp.ptr, path.ptr) != 0) {
            _ = c.close(fd);
            _ = c.unlink(tmp.ptr);
            return error.LogFailed;
        }
        _ = c.close(t.log_fd);
        t.log_fd = fd;
        t.log_bytes = text.items.len;
        t.torn = false;
        t.unsure = false;
        for (t.late.items) |*l| l.logged = true;
        for (t.going.items) |*y| y.logged = true;
        t.folder_unsure = true;
        if (!t.settleFolder()) return error.LogFailed;
        // The new log holds every yes spent.
        t.owed.clearRetainingCapacity();
    }

    fn makeDurable(t: *Table, fd: c.fd_t) bool {
        if (builtin.is_test and t.faults.flush_fails > 0) {
            t.faults.flush_fails -= 1;
            return false;
        }
        if (builtin.is_test and t.faults.unflushed) return true;
        return flush(fd);
    }

    // --- the sets

    fn isSpent(t: *const Table, key: Key, gen: u32) bool {
        return t.spent.contains(.{ .key = key, .gen = gen });
    }

    fn markSpent(t: *Table, key: Key, gen: u32) error{OutOfMemory}!void {
        try t.spent.put(t.gpa, .{ .key = key, .gen = gen }, {});
    }

    fn findPending(t: *const Table, key: Key, gen: u32) ?usize {
        for (t.pending.items, 0..) |p, i| if (p.gen == gen and std.mem.eql(u8, &p.key, &key)) return i;
        return null;
    }

    fn findGoing(t: *const Table, key: Key, gen: u32) ?usize {
        for (t.going.items, 0..) |y, i| if (y.gen == gen and std.mem.eql(u8, &y.key, &key)) return i;
        return null;
    }

    /// The fingerprint of a request with this key held lately, if any.
    fn seenFp(t: *const Table, key: Key) ?*const Fingerprint {
        for (t.seen.items) |*f| if (std.mem.eql(u8, &f.key, &key)) return f;
        return null;
    }

    /// Returns whether it was not remembered yet.
    fn remember(t: *Table, fp: *const Fingerprint) bool {
        for (t.seen.items, 0..) |*f, i| if (std.mem.eql(u8, &f.key, &fp.key)) {
            // The one held last is the last to be forgotten.
            std.mem.rotate(Fingerprint, t.seen.items[i..], 1);
            return false;
        };
        if (t.seen.items.len == seen_max) _ = t.seen.orderedRemove(0);
        // Not remembered when memory is short: an answer after the hold is then decided when
        // the next copy comes.
        t.seen.append(t.gpa, fp.*) catch |err| switch (err) {
            error.OutOfMemory => return false,
        };
        return true;
    }

    /// Keeps in the log what the request held now is, so that the rules can decide a yes for it that
    /// comes after a restart. The line is not made durable by itself: a computer has requests held as
    /// fast as it likes, and a power cut that takes the line leaves the request known by its key alone.
    /// So does a disk that takes none.
    fn keepSeen(t: *Table, fp: *const Fingerprint) void {
        if (t.log_fd < 0 or t.torn or t.folder_unsure or !keptWhole(fp)) return;
        if (builtin.is_test and !t.faults.disk.grows()) return;
        var fp_buf: [fp_text_max]u8 = undefined;
        var buf: [line_max]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "S {x} {d}{s}\n", .{ fp.key, held_gen, fpText(fp, &fp_buf) }) catch return;
        if (writeAll(t.log_fd, line)) {
            t.log_bytes += line.len;
            return;
        }
        t.torn = true;
        _ = t.cutBack();
    }

    /// Keeps a yes for the next exact copy, or lets it go when as many are kept as may be. The log
    /// holds it already, as the answer that gave it: its line here only adds the request, so that
    /// the rules can decide it after a restart, and a disk that takes none changes nothing.
    fn keepLate(t: *Table, late: Late) void {
        if (t.isSpent(late.key, late.gen) or t.findLate(late.key, late.gen) != null) return;
        if (builtin.is_test and t.faults.forget_late) return;
        if (t.late.items.len >= late_max) return t.letGo(late.key, late.gen);
        // In the table before its line is written: that write can write the log again, from what the
        // table holds, and without it the yes would have no line at all.
        t.late.appendAssumeCapacity(late);
        const l = &t.late.items[t.late.items.len - 1];
        if (l.logged) return;
        var fp_buf: [fp_text_max]u8 = undefined;
        t.append("L {x} {d} {s}{d}{s}", .{ l.key, l.gen, l.mark(), l.version, fpText(if (l.fp) |*f| f else null, &fp_buf) }) catch |err| switch (err) {
            error.LogFailed, error.Unsure => return,
        };
        l.logged = true;
    }

    /// Forgets a yes there is no room to keep. It is not spent: the engine's line stays answered,
    /// and the next copy held brings the answer again.
    fn letGo(t: *Table, key: Key, gen: u32) void {
        if (t.hooks.let_go) |f| f(t.hooks.ctx, key, gen);
    }

    fn useUpLateAt(t: *Table, idx: usize, why: UsedUp) void {
        const l = t.late.orderedRemove(idx);
        t.useUpLocked(l.key, l.gen, why);
    }

    fn sayUsedUp(t: *Table, key: Key, gen: u32, why: UsedUp) void {
        if (t.hooks.used_up) |f| f(t.hooks.ctx, key, gen, why) else t.hooks.spent(t.hooks.ctx, key, gen);
    }

    /// Whether the rules in force decide a request with this fingerprint without holding it: a
    /// yes for it is then spent, since the rule lets the next copy through or a deny uses the
    /// yes up.
    fn rulesDecide(t: *Table, fp: *const Fingerprint) bool {
        const a = t.hooks.decide(t.hooks.ctx, fp) orelse return false;
        return switch (a) {
            .allow, .deny => true,
            .hold => false,
        };
    }

    pub fn findLate(t: *const Table, key: Key, gen: u32) ?usize {
        for (t.late.items, 0..) |l, i| if (l.gen == gen and std.mem.eql(u8, &l.key, &key)) return i;
        return null;
    }

    fn lateFor(t: *const Table, key: Key) ?usize {
        for (t.late.items, 0..) |l, i| if (std.mem.eql(u8, &l.key, &key)) return i;
        return null;
    }

    /// Spends the yes `key`, `gen`, whatever the disk does, and tells the engine: a rule decided
    /// its request, or you denied it. What the log could not take is written once it can. Room for
    /// it was made when the yes came (`reserveYes`).
    fn useUpLocked(t: *Table, key: Key, gen: u32, why: UsedUp) void {
        if (t.isSpent(key, gen)) return;
        t.spent.putAssumeCapacity(.{ .key = key, .gen = gen }, {});
        const forget = builtin.is_test and t.faults.forget_used_up;
        if (!forget and !t.writeSpent(key, gen) and t.log_fd >= 0) t.owed.appendAssumeCapacity(.{ .key = key, .gen = gen });
        t.sayUsedUp(key, gen, why);
    }

    // --- a request reaches the boundary

    /// What becomes of a request the rules gave `action` (null: no rule matched). A held request
    /// is parked on `w`, which the caller then waits on with `wait`.
    pub fn admit(t: *Table, w: *Waiter, action: ?Action) Error!Admitted {
        t.lock();
        defer t.unlock();
        t.settleOwed();
        const late = t.lateFor(w.fp.key);
        // A late yes is spent by a rule that decides its request: an allow lets this copy through
        // anyway, and a deny uses the yes up (`hold-sentence`).
        if (action) |a| switch (a) {
            .allow => {
                if (late) |i| t.useUpLateAt(i, .rule);
                return .{ .go = null };
            },
            .deny => {
                if (late) |i| t.useUpLateAt(i, .rule);
                return .{ .refuse = .rule };
            },
            .hold => {},
        };
        // A late yes lets this exact copy pass, once.
        if (late) |i| {
            var l = t.late.orderedRemove(i);
            l.fp = w.fp;
            t.going.appendAssumeCapacity(l);
            return .{ .go = l.yes() };
        }
        if (action == null) return .{ .refuse = .rule };
        if (t.parked_n >= parked_max) return .{ .refuse = .full };
        w.outcome = null;
        t.next_seq += 1;
        w.seq = t.next_seq;
        w.next = t.head;
        w.linked = true;
        t.head = w;
        t.parked_n += 1;
        if (t.remember(&w.fp)) t.keepSeen(&w.fp);
        t.hooks.held(t.hooks.ctx, &w.fp, t.copiesOf(&w.fp.key));
        return .parked;
    }

    /// Whether a late yes is kept. While one is, each request the rules decide is told to
    /// `decidedByRules`: a new version of them may leave a yes whose request it decides, one not
    /// seen since the helper started, or one with a path or fields too long to keep.
    pub fn keepsLate(t: *Table) bool {
        t.lock();
        defer t.unlock();
        return t.late.items.len > 0;
    }

    /// The rules let a request with this key through, or a rule refused it, without holding it: a
    /// late yes for it is spent, as `admit` spends it. Taking the rule away later brings no yes
    /// back.
    pub fn decidedByRules(t: *Table, key: Key) void {
        t.lock();
        defer t.unlock();
        while (t.lateFor(key)) |i| t.useUpLateAt(i, .rule);
    }

    /// How many requests of fingerprint `key` are parked now: told with each, so a copy told
    /// again is never counted twice.
    fn copiesOf(t: *const Table, key: *const Key) u16 {
        var n: u16 = 0;
        var it = t.head;
        while (it) |w| : (it = w.next) {
            if (std.mem.eql(u8, &w.fp.key, key)) n +|= 1;
        }
        return n;
    }

    /// Whether `w` is parked: `admit` parked it, and it has not ended.
    pub fn parked(t: *Table, w: *const Waiter) bool {
        t.lock();
        defer t.unlock();
        return w.linked;
    }

    fn unlink(t: *Table, w: *Waiter) void {
        if (!w.linked) return;
        var link = &t.head;
        while (link.*) |cur| {
            if (cur == w) {
                link.* = cur.next;
                break;
            }
            link = &cur.next;
        }
        w.linked = false;
        w.next = null;
        t.parked_n -= 1;
    }

    fn end(t: *Table, w: *Waiter, o: Outcome) void {
        t.unlink(w);
        w.outcome = o;
        switch (o) {
            // While another copy waits, the line is still one of a held request, and is told so
            // once that one ends.
            .refuse => |why| if (t.newestParked(w.fp.key) == null) {
                if (t.hooks.ended) |f| f(t.hooks.ctx, &w.fp, why);
            },
            .go => {},
        }
        _ = c.pthread_cond_broadcast(&t.changed);
    }

    /// Waits on a parked request until its hold ends: an answer or a rule releases or refuses it,
    /// Ravine's limit `deadline_ms` (monotonic) passes, or `gone` says the program left. `gone`
    /// is asked about every `slice_ms`, with the table's lock let go.
    pub fn wait(t: *Table, w: *Waiter, deadline_ms: i64, gone_ctx: anytype, comptime gone: fn (@TypeOf(gone_ctx)) bool, slice_ms: i64) Outcome {
        while (true) {
            t.lock();
            if (w.outcome) |o| {
                t.unlock();
                return o;
            }
            const now = monotonicMs();
            if (now >= deadline_ms) {
                if (builtin.is_test and t.faults.keep_parked) {
                    t.unlock();
                    return .{ .refuse = .limit };
                }
                t.end(w, .{ .refuse = .limit });
                t.unlock();
                return .{ .refuse = .limit };
            }
            net.condTimedWait(&t.changed, &t.mutex, @min(deadline_ms - now, slice_ms));
            const o = w.outcome;
            t.unlock();
            if (o) |out| return out;
            if (gone(gone_ctx)) {
                t.lock();
                defer t.unlock();
                // An answer that came meanwhile wins: what it released goes nowhere now, and a
                // yes it carries is given back by the caller.
                if (w.outcome) |out| return out;
                t.end(w, .{ .refuse = .closed });
                return .{ .refuse = .closed };
            }
        }
    }

    /// Admits `w` with `action` and, if parked, waits until `deadline_ms` or `gone(gone_ctx)`
    /// reports the program left.
    pub fn admitAndWait(t: *Table, w: *Waiter, action: ?Action, deadline_ms: i64, gone_ctx: anytype, comptime gone: fn (@TypeOf(gone_ctx)) bool, slice_ms: i64) Error!Outcome {
        return switch (try t.admit(w, action)) {
            .go => |y| .{ .go = y },
            .refuse => |why| .{ .refuse = why },
            .parked => t.wait(w, deadline_ms, gone_ctx, gone, slice_ms),
        };
    }

    /// Ends every parked request: the computer is paused, stopped or dropped.
    pub fn endAll(t: *Table) void {
        t.lock();
        defer t.unlock();
        while (t.head) |w| t.end(w, .{ .refuse = .stopped });
    }

    /// Raises again the ask of every request still parked: the engine's connection came back.
    pub fn reraise(t: *Table) void {
        t.lock();
        defer t.unlock();
        // The yeses spent last are told first: an answer whose confirmation was lost closes its
        // line, and is never sent for a yes that cannot be given twice. A request still held is
        // told after, so it opens a line of its own rather than joining one about to close.
        const keys = t.spent.keys();
        const told = keys[keys.len -| reraised_spent_max..];
        for (told) |sp| t.saySpentAgain(sp.key, sp.gen);
        var it = t.head;
        while (it) |w| : (it = w.next) t.hooks.held(t.hooks.ctx, &w.fp, t.copiesOf(&w.fp.key));
    }

    fn saySpentAgain(t: *Table, key: Key, gen: u32) void {
        (t.hooks.spent_again orelse t.hooks.spent)(t.hooks.ctx, key, gen);
    }

    /// Calls `each` for every request parked now, once, with its newest copy, the rule version in
    /// force and how many copies wait, then `after`. As the hooks, both are called with the table's lock
    /// held, and may not call back into the table: what they say of a request comes before the word of
    /// what becomes of it next.
    pub fn eachParked(t: *Table, ctx: anytype, comptime each: fn (@TypeOf(ctx), fp: *const Fingerprint, version: u64, copies: u16) void, comptime after: fn (@TypeOf(ctx)) void) void {
        t.lock();
        defer t.unlock();
        defer after(ctx);
        var it = t.head;
        while (it) |w| : (it = w.next) {
            if (t.newestParked(w.fp.key) == w) each(ctx, &w.fp, t.version, t.copiesOf(&w.fp.key));
        }
    }

    // --- after a request was released

    /// Spends the yes a request carries, durably, before it is forwarded. Called once the rules
    /// in force were asked again and still let it through (`DenyAlwaysWins`). True only when this
    /// call spent it: a yes already spent, or one the table did not hand out, lets nothing through
    /// (`YesSpentOnce`). When it cannot be written spent, the caller still carries it, and gives it
    /// back.
    pub fn spend(t: *Table, y: Yes) error{LogFailed}!bool {
        t.lock();
        defer t.unlock();
        t.settleOwed();
        const i = t.findGoing(y.key, y.gen) orelse return false;
        if (!t.writeSpent(y.key, y.gen)) return error.LogFailed;
        _ = t.going.orderedRemove(i);
        t.spent.putAssumeCapacity(.{ .key = y.key, .gen = y.gen }, {});
        t.hooks.spent(t.hooks.ctx, y.key, y.gen);
        t.askAgain(y.key);
        return true;
    }

    /// Uses up the yes a request carries: a rule refuses the request it let go
    /// (`DenyAlwaysWins`).
    pub fn useUp(t: *Table, y: Yes) void {
        t.lock();
        defer t.unlock();
        t.settleOwed();
        const i = t.findGoing(y.key, y.gen) orelse return;
        _ = t.going.orderedRemove(i);
        t.useUpLocked(y.key, y.gen, .rule);
        t.askAgain(y.key);
    }

    /// A copy parked while a yes was on its way: the yes's line is done, so the copy asks again, on
    /// a line of its own.
    fn askAgain(t: *Table, key: Key) void {
        if (t.newestParked(key)) |w| t.hooks.held(t.hooks.ctx, &w.fp, t.copiesOf(&w.fp.key));
    }

    /// A request a yes released ended without being forwarded: the program left, Ravine's limit
    /// on the wait for its address passed, or the lookup failed. The yes goes back for the next
    /// exact copy, once, unless the rules in force now let that copy through or deny it: then it
    /// is spent (`YesNeverLost`).
    pub fn giveBack(t: *Table, y: Yes, fp: *const Fingerprint) void {
        t.lock();
        defer t.unlock();
        t.settleOwed();
        var late: Late = .{ .key = y.key, .gen = y.gen, .version = y.version };
        if (t.findGoing(y.key, y.gen)) |i| {
            late = t.going.orderedRemove(i);
        } else {
            t.reserveYes() catch return t.letGo(y.key, y.gen);
        }
        late.fp = fp.*;
        if (t.isSpent(y.key, y.gen) or t.findLate(y.key, y.gen) != null) return;
        if (t.rulesDecide(fp)) return t.useUpLocked(y.key, y.gen, .rule);
        // A copy parked while the yes was on its way goes on with it now.
        if (t.newestParked(y.key)) |w| return t.release(w, late);
        t.keepLate(late);
    }

    // --- your answers, and the rules

    /// What `answer` did with an answer.
    pub const Applied = enum {
        /// Already spent: the engine is told so again.
        spent,
        /// Written down; it waits until the helper holds its rule version.
        waiting,
        /// Applied.
        applied,
    };

    /// Takes one answer from the engine. A yes, or an answer that waits for its version, is written
    /// durably before anything is done with it, so that a helper that crashes applies it again
    /// when it starts; room for all it may lead to is made sure of before that, so that one
    /// refused is neither written nor kept, and one that may be read back is not refused. A Deny in force needs no line: applied again, it
    /// changes nothing.
    pub fn answer(t: *Table, g: Given) Error!Applied {
        t.lock();
        defer t.unlock();
        t.settleOwed();
        if (t.isSpent(g.key, g.gen)) {
            t.saySpentAgain(g.key, g.gen);
            return .spent;
        }
        // A Deny on a line whose yes is kept for the next copy, or waits for its version, uses
        // that yes up: the same line answered again is never let through by the earlier answer.
        if (t.findLate(g.key, g.gen)) |i| {
            if (!g.answer.yes()) t.useUpLateAt(i, .withdrawn);
            return .applied;
        }
        // The line's yes is on its way with a released request: the same yes again changes
        // nothing, and a Deny uses it up, so the request is not forwarded (`spend` says it is
        // not fresh) and is not kept for the next copy when it comes back (`giveBack`).
        if (t.findGoing(g.key, g.gen)) |i| {
            if (!g.answer.yes()) {
                _ = t.going.orderedRemove(i);
                t.useUpLocked(g.key, g.gen, .withdrawn);
                t.endKey(g.key, .{ .refuse = .you }, null);
            }
            return .applied;
        }
        if (t.findPending(g.key, g.gen)) |i| {
            if (g.answer.yes() or !t.pending.items[i].answer.yes()) return .waiting;
            _ = t.pending.orderedRemove(i);
            t.useUpLocked(g.key, g.gen, .withdrawn);
            t.endKey(g.key, .{ .refuse = .you }, null);
            return .applied;
        }
        try t.reserveYes();
        const waits = g.version > t.version and !(builtin.is_test and t.faults.ignore_version);
        if (!waits and !g.answer.yes()) {
            t.applyLocked(g);
            return .applied;
        }
        if (waits) {
            if (t.pending.items.len >= pending_max) return error.Full;
        } else if (t.newestParked(g.key) == null and t.late.items.len >= late_max) {
            // Only a yes with no request to let go needs a place among the late ones.
            const decided = if (t.seenFp(g.key)) |f| t.rulesDecide(f) else false;
            if (!decided) return error.Full;
        }
        t.append("A {x} {d} {s} {d}", .{ g.key, g.gen, g.answer.name(), g.version }) catch |err| {
            switch (err) {
                error.LogFailed => {
                    if (builtin.is_test and t.faults.keep_failed) t.pending.appendAssumeCapacity(g);
                    return error.LogFailed;
                },
                // A start may read it: said failed, it could take effect after you were asked
                // again. It is taken. Should a crash lose the line, the engine's line is still
                // answered, and it sends the answer again.
                error.Unsure => t.unsure = true,
            }
        };
        if (waits) {
            t.pending.appendAssumeCapacity(g);
            return .waiting;
        }
        t.applyLocked(g);
        return .applied;
    }

    /// Applies an answer whose version is in force. Nothing of it can fail: `reserveYes` made its
    /// room.
    fn applyLocked(t: *Table, g: Given) void {
        // The requests this line holds: every parked copy with its fingerprint. The newest is
        // the one a yes lets through.
        switch (g.answer) {
            .deny, .always => {
                t.endKey(g.key, .{ .refuse = .you }, null);
                t.useUpLocked(g.key, g.gen, .denied);
            },
            .once, .add => {
                const late: Late = .{ .key = g.key, .gen = g.gen, .version = g.version };
                const w = t.newestParked(g.key) orelse {
                    // The hold ended already: the yes waits for the next exact copy, unless the
                    // rules in force let that copy through (an Allow & add whose rule is in
                    // force) or deny it, when it is spent now.
                    // Of a request not seen since the helper started nothing is known but its key:
                    // an Allow & add is spent all the same, since the version in force came with
                    // the rule it added, and that rule decides the next copy.
                    const f = t.seenFp(g.key) orelse return switch (g.answer) {
                        .add => t.useUpLocked(g.key, g.gen, .rule),
                        .once, .deny, .always => t.keepLate(late),
                    };
                    if (t.rulesDecide(f)) return t.useUpLocked(g.key, g.gen, .rule);
                    var known = late;
                    known.fp = f.*;
                    return t.keepLate(known);
                };
                // Decided again at release: a deny in force, or no rule that matches any more,
                // uses the yes up.
                const now = t.hooks.decide(t.hooks.ctx, &w.fp) orelse .deny;
                switch (now) {
                    .deny => if (!(builtin.is_test and t.faults.release_under_deny)) {
                        t.endKey(g.key, .{ .refuse = .rule }, null);
                        return t.useUpLocked(g.key, g.gen, .rule);
                    },
                    .allow, .hold => {},
                }
                if (builtin.is_test and t.faults.hold_released) return;
                t.release(w, late);
            },
        }
    }

    /// The newest copy parked with fingerprint `key`: the one a yes lets through.
    fn newestParked(t: *const Table, key: Key) ?*Waiter {
        var newest: ?*Waiter = null;
        var it = t.head;
        while (it) |w| : (it = w.next) {
            if (!std.mem.eql(u8, &w.fp.key, &key)) continue;
            const newer = if (newest) |n| w.seq > n.seq else true;
            if (newer) newest = w;
        }
        return newest;
    }

    /// Lets `w` go on with yes `late`; the other copies parked with it end.
    fn release(t: *Table, w: *Waiter, late: Late) void {
        var y = late;
        y.fp = w.fp;
        t.going.appendAssumeCapacity(y);
        t.endKey(y.key, .{ .refuse = .other_copy }, w);
        t.end(w, .{ .go = y.yes() });
    }

    /// Ends every parked request with fingerprint `key` but `except`.
    fn endKey(t: *Table, key: Key, o: Outcome, except: ?*Waiter) void {
        var it = t.head;
        while (it) |w| {
            const next = w.next;
            if (w != except and std.mem.eql(u8, &w.fp.key, &key)) t.end(w, o);
            it = next;
        }
    }

    /// The helper now holds rule version `version`: every parked request is decided again, so a
    /// new deny refuses it and a new allow lets it go, and every answer that waited for this
    /// version is applied.
    pub fn applyVersion(t: *Table, version: u64) void {
        t.lock();
        defer t.unlock();
        t.settleOwed();
        if (version <= t.version) return;
        if (builtin.is_test and t.faults.stale_version) return;
        t.version = version;
        var it = t.head;
        while (it) |w| {
            const next = w.next;
            switch (t.hooks.decide(t.hooks.ctx, &w.fp) orelse .deny) {
                .deny => t.end(w, if (builtin.is_test and t.faults.release_under_deny) .{ .go = null } else .{ .refuse = .rule }),
                .allow => t.end(w, .{ .go = null }),
                .hold => {},
            }
            it = next;
        }
        // A deny uses up the yes a request carries now, before the request asks: one that left, or
        // a helper that crashed, would otherwise bring the yes back once the deny is gone.
        var i: usize = 0;
        while (i < t.going.items.len) {
            const y = &t.going.items[i];
            const action = if (y.fp) |*f| t.hooks.decide(t.hooks.ctx, f) else null;
            const denied = if (action) |a| switch (a) {
                .deny => true,
                .allow, .hold => false,
            } else false;
            if (denied and !(builtin.is_test and t.faults.release_under_deny)) {
                const gone = t.going.orderedRemove(i);
                t.useUpLocked(gone.key, gone.gen, .rule);
            } else i += 1;
        }
        // A late yes the rules now decide is spent: a deny uses it up, and an allow lets its
        // next copy through anyway. One whose request is not known whole is decided when that copy
        // comes (`decidedByRules`).
        i = 0;
        while (i < t.late.items.len) {
            const decided = if (t.late.items[i].fp) |*f| t.rulesDecide(f) else false;
            if (decided) t.useUpLateAt(i, .rule) else i += 1;
        }
        // Every answer that waited for this version. A yes there is no room to keep is let go.
        i = 0;
        while (i < t.pending.items.len) {
            if (t.pending.items[i].version > t.version) {
                i += 1;
                continue;
            }
            t.applyLocked(t.pending.orderedRemove(i));
        }
    }

    /// How many requests are parked, late yeses kept and answers waiting.
    pub fn counts(t: *Table) struct { parked: usize, late: usize, pending: usize, spent: usize } {
        t.lock();
        defer t.unlock();
        return .{ .parked = t.parked_n, .late = t.late.items.len, .pending = t.pending.items.len, .spent = t.spent.count() };
    }

    /// Whether `key`, `gen` is spent.
    pub fn spentYes(t: *Table, key: Key, gen: u32) bool {
        t.lock();
        defer t.unlock();
        return t.isSpent(key, gen);
    }
};

/// The longest line of the log: a late yes with its request's host, method and rule path in hex.
const line_max = 160 + fp_text_max;
const fp_text_max = 8 + 2 * (host_max + method_max + rule_path_max) + tools_text_max + service_text_max + override_text_max;
/// An override as a line keeps it: `m`, `p` or both.
const override_text_max = 2;
/// A call to a service's port as a line keeps it: ` S` and up to five digits.
const service_text_max = 7;
/// The tools of a model call as a line keeps them: ` T`, `!` when there were more, and each
/// tool's runner and kind in hex, with a comma between two.
const tools_text_max = 3 + model.tools_max * (2 + 2 * model.tool_kind_max);

/// The number of the lines that say what a held request was: `S`, which every helper reads as a yes
/// spent, of an ask line that is never given out.
const held_gen = 0;

/// Whether a line keeps all that the rules decide `f` by. The fields of a call to a service are not
/// kept: a rule that denies by one would take a field it cannot see for a match, and use the yes up.
fn keptWhole(f: *const Fingerprint) bool {
    return f.fields_len == 0;
}

/// What a late yes's line keeps of its request, so that the rules decide it after a restart
/// before any copy comes: whether Ravine read it, `R` or `C`, and what it asks its server to take
/// instead, `m` for another method and `p` for another path, in that one word; then its host, method
/// and the path the rules match cleared of secrets (`logRulePath`), each in hex after an `x` (`-` for
/// a path too long to keep), then, when the tool rules decide it, its tools (`toolsText`). Empty when
/// not known. The helper of v0.1.0-preview.1 starts on no log with a word after the path that it does
/// not know, and takes a first word it does not know for a request Ravine did not read.
fn fpText(fp: ?*const Fingerprint, buf: *[fp_text_max]u8) []const u8 {
    const f = fp orelse return "";
    const plain = std.fmt.bufPrint(buf, " {s}{s}{s} x{x} x{x} {s}{x}", .{
        if (f.read) "R" else "C", if (f.overridden.method) "m" else "", if (f.overridden.path) "p" else "", f.host(), f.method(), if (f.logged_cut) "-" else "x", f.logged_buf[0..f.logged_len],
    }) catch return "";
    // A call to a service: ` S` and its port, so that its rules decide it after a restart.
    const service = if (f.service == 0) "" else std.fmt.bufPrint(buf[plain.len..], " S{d}", .{f.service}) catch return "";
    const head = buf[0 .. plain.len + service.len];
    if (!f.tools_ruled) return head;
    const tools = toolsText(f, buf[head.len..]) catch return "";
    return buf[0 .. head.len + tools.len];
}

/// The tools the tool rules decide of `f`: ` T`, then `!` when it turns on more than are
/// kept, then each tool as `p` (the provider runs it) or `u` (a kind Ravine does not know)
/// and its kind in hex, a comma between two.
fn toolsText(f: *const Fingerprint, out: []u8) error{NoSpaceLeft}![]const u8 {
    var n: usize = 0;
    const head = try std.fmt.bufPrint(out, " T{s}", .{if (f.tools_overflow) "!" else ""});
    n += head.len;
    for (f.tools[0..f.tools_len], 0..) |*t, i| {
        const hidden = f.tools_hidden[i];
        const runs: []const u8 = if (hidden) "u" else switch (t.runs) {
            .provider => "p",
            .unknown => "u",
        };
        const kind = if (hidden) "" else t.kind();
        const one = try std.fmt.bufPrint(out[n..], "{s}{s}{x}", .{ if (i > 0) "," else "", runs, kind });
        n += one.len;
    }
    return out[0..n];
}

/// Reads back the tools `toolsText` wrote, without its leading space, into `f`.
fn toolsRead(f: *Fingerprint, text: []const u8) error{Bad}!void {
    if (text.len == 0 or text[0] != 'T') return error.Bad;
    var rest = text[1..];
    f.tools_ruled = true;
    f.tools_len = 0;
    f.tools_overflow = false;
    if (rest.len > 0 and rest[0] == '!') {
        f.tools_overflow = true;
        rest = rest[1..];
    }
    if (rest.len == 0) return;
    var it = std.mem.splitScalar(u8, rest, ',');
    while (it.next()) |one| {
        if (one.len == 0 or f.tools_len == model.tools_max) return error.Bad;
        const runs: model.DeclaredTool.Runs = switch (one[0]) {
            'p' => .provider,
            'u' => .unknown,
            else => return error.Bad,
        };
        var kind_buf: [model.tool_kind_max]u8 = undefined;
        if ((one.len - 1) / 2 > kind_buf.len) return error.Bad;
        const kind = std.fmt.hexToBytes(&kind_buf, one[1..]) catch return error.Bad;
        f.tools[f.tools_len] = .of(runs, kind);
        f.tools_len += 1;
    }
}

/// Reads back what `fpText` wrote, if anything.
fn fpRead(key: Key, it: *std.mem.TokenIterator(u8, .scalar)) error{Bad}!?Fingerprint {
    const kind = it.next() orelse return null;
    var f: Fingerprint = .{ .key = key, .read = kind[0] == 'R' };
    try overrideRead(&f, kind[1..]);
    var host_buf: [host_max]u8 = undefined;
    f.setHost(try hexField(it.next(), &host_buf));
    const m = try hexField(it.next(), &f.method_buf);
    f.method_len = @intCast(m.len);
    const rule = it.next() orelse return error.Bad;
    if (std.mem.eql(u8, rule, "-")) {
        f.rule_cut = true;
        f.logged_cut = true;
    } else {
        var rule_buf: [rule_path_max]u8 = undefined;
        f.setRulePath(try hexField(rule, &rule_buf));
    }
    // A line written before tools were kept has none: the tool rules do not decide it. One
    // written before services has no port: it is a request on the network.
    while (it.next()) |more| {
        if (more.len > 0 and more[0] == 'S') {
            f.service = std.fmt.parseInt(u16, more[1..], 10) catch return error.Bad;
            if (f.service == 0) return error.Bad;
        } else if (more.len > 0 and more[0] == 'O') {
            // An override as builds between two releases wrote it: a word of its own.
            try overrideRead(&f, more[1..]);
            if (!f.overridden.any()) return error.Bad;
        } else try toolsRead(&f, more);
    }
    return f;
}

/// Reads what a request asks its server to take instead into `f`: `m` for another method, `p` for
/// another path.
fn overrideRead(f: *Fingerprint, letters: []const u8) error{Bad}!void {
    for (letters) |ch| switch (ch) {
        'm' => f.overridden.method = true,
        'p' => f.overridden.path = true,
        else => return error.Bad,
    };
}

fn hexField(field: ?[]const u8, out: []u8) error{Bad}![]u8 {
    const text = field orelse return error.Bad;
    if (text.len == 0 or text[0] != 'x' or (text.len - 1) / 2 > out.len) return error.Bad;
    return std.fmt.hexToBytes(out, text[1..]) catch return error.Bad;
}

fn writeAll(fd: c.fd_t, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// Makes what was written to `fd` durable: `F_FULLFSYNC` on macOS, whose plain `fsync` leaves
/// data in the drive's cache.
fn flush(fd: c.fd_t) bool {
    if (builtin.os.tag.isDarwin()) {
        if (c.fcntl(fd, c.F.FULLFSYNC) != -1) return true;
    }
    return c.fsync(fd) == 0;
}

test {
    _ = @import("test/hold_test.zig");
}
