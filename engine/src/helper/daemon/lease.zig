//! A computer's lease: the one file, written by the engine and read by the computer's helper, that
//! says which helper generation may run the computer, with which network policy, disk and
//! secrets (`computers-linux-main-on-a-mac`, rules 2, 3, 5, 10, 11 and 12).
//!
//! The lease is written whole and durably: a new file, flushed (`F_FULLFSYNC` on macOS), renamed
//! over the old one, and the directory flushed (`sys.writeFileAtomic`). A reader sees the old
//! lease or the new one, never half of one, and a lease the engine acted on survives a power cut.
//!
//! Its format is binary, little endian, and ends with a CRC-32 of everything before it:
//!
//!   magic "RAVNLEAS" (8), version u16, flags u16 (bit 0: run), computer u64, generation u64,
//!   effect u64, fence_effect u64, disk u64, policy_epoch u64, mode u8, host count u8,
//!   secret count u8, read host count u8, each host as its length (u8) and bytes, each read
//!   host the same way, rule count u8, each rule (`putRule`), each secret ref (u64), crc32 u32.
//!   Flag bit 1 says the computer asks on unlisted hosts.
//!
//! Version 1, before the read hosts, had a zero byte where the read host count is; version 2
//! had no rules; version 3 had rules that matched no tool. `decode` refuses each as an
//! unsupported version (`BadVersion`), as it does any version but this one: nothing here reads
//! them or rewrites them. A helper waiting for its lock stops with that error; a
//! running helper that rereads it keeps the policy it applies.
//!
//! A start being given up is recorded by its fence: `run = false` with the start's effect in
//! `fence_effect`, written and flushed before the engine reads the lock (rule 10). The fence is
//! never proof that the helper is gone: `isDead` says so only on a free lock, or on a lease that
//! says not to run while no start is being given up (`Dead == Free \/ (~lease.run /\ ~Giving)`).

const std = @import("std");
const io = @import("io");
const lock = @import("lock.zig");

const sys = io.sys;

/// The name of the lease file in a computer's folder.
pub const file_name = "lease";

pub const magic = "RAVNLEAS".*;
pub const version: u16 = 4;

/// Hosts a limited computer may reach, at most; and hosts whose traffic is read, at most: as many
/// as the engine allows a computer of each.
pub const hosts_max = 64;
/// The longest host name DNS allows.
pub const host_len_max = 253;
/// Secrets attached to one computer, at most.
pub const secrets_max = 32;

/// Rules one computer holds, at most (`allow-hold-or-deny`); and the longest of each of a
/// rule's texts. The boundary checks its own bounds against these.
pub const rules_max = 32;
pub const rule_id_max = 64;
pub const rule_method_max = 16;
pub const rule_path_max = 256;
pub const rule_reason_max = 200;
/// The longest tool kind a tool rule names.
pub const rule_tool_kind_max = 64;
/// One rule at its longest: action, then id, host, method, path and reason, each with its length,
/// then the tools it matches and the length of the kind it names. A rule that names a kind names
/// no method or path, and its kind is shorter than they are together.
pub const rule_encoded_max = 1 + (1 + rule_id_max) + (1 + host_len_max) + (1 + rule_method_max) + (2 + rule_path_max) + (1 + rule_reason_max) + 1 + 1;

/// The longest lease the format allows.
/// Magic, version, flags, six u64 fields, mode and three counts, the hosts, the read hosts, the
/// rules with their count, the secrets, the CRC.
pub const encoded_max = 8 + 2 + 2 + 8 * 6 + 4 + 2 * hosts_max * (1 + host_len_max) + 1 + rules_max * rule_encoded_max + secrets_max * 8 + 4;

comptime {
    // Each count is one byte.
    if (hosts_max > std.math.maxInt(u8) or secrets_max > std.math.maxInt(u8) or rules_max > std.math.maxInt(u8)) @compileError("a lease's counts are one byte each");
    // A tool rule's kind takes the room of the method and the path it does not name.
    if (rule_tool_kind_max > rule_method_max + rule_path_max) @compileError("a tool rule's kind does not fit a rule's room");
}

/// A computer's network mode, from the narrowest to the widest.
pub const Mode = enum(u8) {
    closed = 0,
    limited = 1,
    open = 2,

    /// How much a mode lets through: a mode is narrower than another when its width is smaller.
    pub fn width(m: Mode) u8 {
        return switch (m) {
            .closed => 0,
            .limited => 1,
            .open => 2,
        };
    }
};

/// The hosts of a limited computer: names, each at most `host_len_max` bytes, kept in order.
pub const Hosts = struct {
    len: u8 = 0,
    lens: [hosts_max]u8 = @splat(0),
    names: [hosts_max][host_len_max]u8 = undefined,

    pub const AddError = error{ TooManyHosts, BadHost };

    pub fn add(h: *Hosts, name: []const u8) AddError!void {
        if (!validHost(name)) return error.BadHost;
        if (h.contains(name)) return;
        if (h.len >= hosts_max) return error.TooManyHosts;
        @memcpy(h.names[h.len][0..name.len], name);
        h.lens[h.len] = @intCast(name.len);
        h.len += 1;
    }

    pub fn get(h: *const Hosts, i: usize) []const u8 {
        return h.names[i][0..h.lens[i]];
    }

    pub fn contains(h: *const Hosts, name: []const u8) bool {
        var i: usize = 0;
        while (i < h.len) : (i += 1) {
            if (std.mem.eql(u8, h.get(i), name)) return true;
        }
        return false;
    }

    /// Whether every host of `h` is one of `other`.
    pub fn within(h: *const Hosts, other: *const Hosts) bool {
        var i: usize = 0;
        while (i < h.len) : (i += 1) {
            if (!other.contains(h.get(i))) return false;
        }
        return true;
    }
};

/// What a rule does with what it matches (`allow-hold-or-deny`).
pub const RuleAction = enum(u8) {
    allow = 1,
    hold = 2,
    deny = 3,
};

/// Which tools of a model call a rule matches (`tools-the-provider-runs`): `none` for a rule
/// that matches requests; `equals` and `versioned_prefix` name a kind.
pub const ToolMatch = enum(u8) {
    none = 1,
    any = 2,
    equals = 3,
    versioned_prefix = 4,
};

/// One rule of a computer, as data: an id, an action, a host, and optionally the method and the
/// path prefix of a request Ravine reads, or the tools of a model call it matches; with the words
/// a refusal by it says.
pub const Rule = struct {
    action: RuleAction = .deny,
    id_len: u8 = 0,
    id_buf: [rule_id_max]u8 = undefined,
    host_len: u8 = 0,
    host_buf: [host_len_max]u8 = undefined,
    method_len: u8 = 0,
    method_buf: [rule_method_max]u8 = undefined,
    path_len: u16 = 0,
    path_buf: [rule_path_max]u8 = undefined,
    reason_len: u8 = 0,
    reason_buf: [rule_reason_max]u8 = undefined,
    tool: ToolMatch = .none,
    tool_kind_len: u8 = 0,
    tool_kind_buf: [rule_tool_kind_max]u8 = undefined,

    pub fn id(r: *const Rule) []const u8 {
        return r.id_buf[0..r.id_len];
    }
    pub fn host(r: *const Rule) []const u8 {
        return r.host_buf[0..r.host_len];
    }
    /// Empty when the rule names no method.
    pub fn method(r: *const Rule) []const u8 {
        return r.method_buf[0..r.method_len];
    }
    /// Empty when the rule names no path.
    pub fn path(r: *const Rule) []const u8 {
        return r.path_buf[0..r.path_len];
    }
    pub fn reason(r: *const Rule) []const u8 {
        return r.reason_buf[0..r.reason_len];
    }
    /// Empty when the rule names no tool kind.
    pub fn toolKind(r: *const Rule) []const u8 {
        return r.tool_kind_buf[0..r.tool_kind_len];
    }

    pub const Error = error{BadRule};

    /// A rule of these texts; refused when one is out of its bounds: an id of plain text, a
    /// host as a lease holds one, a method of capital letters, a path that starts with `/`, a
    /// reason of plain text.
    pub fn init(action: RuleAction, id_text: []const u8, host_text: []const u8, method_text: []const u8, path_text: []const u8, reason_text: []const u8) Error!Rule {
        if (id_text.len == 0 or id_text.len > rule_id_max or !ruleText(id_text)) return error.BadRule;
        if (!validHost(host_text)) return error.BadRule;
        if (method_text.len > rule_method_max) return error.BadRule;
        for (method_text) |b| if (!std.ascii.isUpper(b)) return error.BadRule;
        if (path_text.len > rule_path_max or !ruleText(path_text)) return error.BadRule;
        if (path_text.len > 0 and path_text[0] != '/') return error.BadRule;
        if (reason_text.len > rule_reason_max or !ruleText(reason_text)) return error.BadRule;
        var r: Rule = .{ .action = action };
        @memcpy(r.id_buf[0..id_text.len], id_text);
        r.id_len = @intCast(id_text.len);
        @memcpy(r.host_buf[0..host_text.len], host_text);
        r.host_len = @intCast(host_text.len);
        @memcpy(r.method_buf[0..method_text.len], method_text);
        r.method_len = @intCast(method_text.len);
        @memcpy(r.path_buf[0..path_text.len], path_text);
        r.path_len = @intCast(path_text.len);
        @memcpy(r.reason_buf[0..reason_text.len], reason_text);
        r.reason_len = @intCast(reason_text.len);
        return r;
    }

    /// `r` made a tool rule, matching `match` and naming `kind`; refused when it names a method
    /// or a path, when `any` names a kind, or when `equals` or `versioned_prefix` names none, or
    /// one not of 1 to `rule_tool_kind_max` visible ASCII bytes other than a quote or a back
    /// slash.
    pub fn withTool(r: Rule, match: ToolMatch, kind: []const u8) Error!Rule {
        var out = r;
        switch (match) {
            .none => if (kind.len > 0) return error.BadRule,
            .any => if (kind.len > 0 or r.method_len > 0 or r.path_len > 0) return error.BadRule,
            .equals, .versioned_prefix => if (!validToolKind(kind) or r.method_len > 0 or r.path_len > 0) return error.BadRule,
        }
        out.tool = match;
        @memcpy(out.tool_kind_buf[0..kind.len], kind);
        out.tool_kind_len = @intCast(kind.len);
        return out;
    }

    /// Whether `a` and `b` are the same rule, every field alike.
    pub fn same(a: *const Rule, b: *const Rule) bool {
        return a.action == b.action and std.mem.eql(u8, a.id(), b.id()) and std.mem.eql(u8, a.host(), b.host()) and
            std.mem.eql(u8, a.method(), b.method()) and std.mem.eql(u8, a.path(), b.path()) and std.mem.eql(u8, a.reason(), b.reason()) and
            a.tool == b.tool and std.mem.eql(u8, a.toolKind(), b.toolKind());
    }
};

/// Text a rule carries: UTF-8 with no control byte, no quote and no backslash, so that it is
/// written into a frame or a record as it is.
pub fn ruleText(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |b| if (b < 0x20 or b == 0x7f or b == '"' or b == '\\') return false;
    return true;
}

/// A tool kind a rule names: 1 to `rule_tool_kind_max` visible ASCII bytes, no quote or back
/// slash.
pub fn validToolKind(text: []const u8) bool {
    if (text.len == 0 or text.len > rule_tool_kind_max) return false;
    for (text) |b| if (b <= 0x20 or b >= 0x7f or b == '"' or b == '\\') return false;
    return true;
}

/// A computer's rules, in the order the engine gives them; their order decides nothing.
pub const Rules = struct {
    len: u8 = 0,
    items: [rules_max]Rule = undefined,

    pub fn add(rs: *Rules, r: Rule) error{TooManyRules}!void {
        if (rs.has(&r)) return;
        if (rs.len >= rules_max) return error.TooManyRules;
        rs.items[rs.len] = r;
        rs.len += 1;
    }

    pub fn slice(rs: *const Rules) []const Rule {
        return rs.items[0..rs.len];
    }

    pub fn has(rs: *const Rules, r: *const Rule) bool {
        for (rs.slice()) |*x| if (x.same(r)) return true;
        return false;
    }

    /// Whether every rule of `rs` is one of `other`.
    pub fn within(rs: *const Rules, other: *const Rules) bool {
        for (rs.slice()) |*x| if (!other.has(x)) return false;
        return true;
    }
};

/// A host name as a lease holds it: 1 to 253 bytes of lowercase letters, digits, `-` and `.`.
pub fn validHost(name: []const u8) bool {
    if (name.len == 0 or name.len > host_len_max) return false;
    for (name) |b| {
        const ok = (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '-' or b == '.';
        if (!ok) return false;
    }
    return true;
}

/// A network policy: the mode, the hosts of a limited computer, the hosts whose encrypted
/// traffic Ravine reads, and the epoch that names it. A policy with a larger epoch is newer;
/// epochs only grow.
pub const Policy = struct {
    epoch: u64 = 0,
    mode: Mode = .closed,
    hosts: Hosts = .{},
    /// The hosts whose encrypted traffic the boundary ends and reads, in an open or limited
    /// computer (`ending-the-encrypted-connection-v3`). Reading never makes a host reachable:
    /// a limited computer reads a host only when it is also in `hosts`.
    read_hosts: Hosts = .{},
    /// The computer's rules (`allow-hold-or-deny`): issued at `epoch`, their rule version.
    rules: Rules = .{},
    /// In a limited computer, whether a host off its list is held for your answer rather than
    /// refused (`limited-ask-unlisted-hosts`).
    ask_unlisted: bool = false,

    /// Whether the policy lets a connection to `host` through.
    pub fn allows(p: *const Policy, host: []const u8) bool {
        return switch (p.mode) {
            .closed => false,
            .limited => p.hosts.contains(host),
            .open => true,
        };
    }

    /// Whether the boundary reads a connection to `host`: one the policy lets through and marks
    /// read. A closed computer reads nothing, and a limited one nothing off its list.
    pub fn reads(p: *const Policy, host: []const u8) bool {
        return p.allows(host) and p.read_hosts.contains(host);
    }

    /// Whether `p` lets through or reads anything `other` does not. Going from `p` to `other`
    /// is then a narrowing (`network-modes-v4`): a host revoked, the mode narrowed, or reading
    /// turned off for a host, each of which cuts live connections before it is in force. A
    /// change can widen and narrow at once; it is a narrowing all the same.
    pub fn widerThan(p: *const Policy, other: *const Policy) bool {
        if (p.mode.width() > other.mode.width()) return true;
        const both_limited = switch (p.mode) {
            .limited => switch (other.mode) {
                .limited => true,
                .closed, .open => false,
            },
            .closed, .open => false,
        };
        if (both_limited and !p.hosts.within(&other.hosts)) return true;
        // A rule added may hold or deny what passed, and an allow rule taken away no longer
        // lets its host through; asking on unlisted hosts turned off refuses what was held.
        if (!other.rules.within(&p.rules)) return true;
        for (p.rules.slice()) |*r| switch (r.action) {
            .allow => if (!other.rules.has(r)) return true,
            .hold, .deny => {},
        };
        if (p.ask_unlisted and !other.ask_unlisted) return true;
        // A closed computer reads nothing, whatever its list says.
        return switch (p.mode) {
            .closed => false,
            .limited, .open => !p.read_hosts.within(&other.read_hosts),
        };
    }
};

/// Whether `a` and `b` say the same thing, whatever their epochs: the same mode, hosts and read
/// hosts, in any order.
pub fn samePayload(a: *const Policy, b: *const Policy) bool {
    return a.mode == b.mode and a.ask_unlisted == b.ask_unlisted and
        a.hosts.within(&b.hosts) and b.hosts.within(&a.hosts) and
        a.read_hosts.within(&b.read_hosts) and b.read_hosts.within(&a.read_hosts) and
        a.rules.within(&b.rules) and b.rules.within(&a.rules);
}

/// The policy that lets through and reads only what both `a` and `b` do, at `a`'s epoch: never
/// wider than either.
pub fn narrowest(a: *const Policy, b: *const Policy) Policy {
    const mode = if (a.mode.width() <= b.mode.width()) a.mode else b.mode;
    var out: Policy = .{ .epoch = a.epoch, .mode = mode };
    switch (mode) {
        .closed => return out,
        .open => {},
        // Each of `a` and `b` is limited or open: an open one lets every host of the other's list.
        .limited => out.hosts = switch (a.mode) {
            .limited => switch (b.mode) {
                .limited => bothOf(&a.hosts, &b.hosts),
                .closed, .open => a.hosts,
            },
            .closed, .open => b.hosts,
        },
    }
    out.read_hosts = bothOf(&a.read_hosts, &b.read_hosts);
    // Every rule that holds or denies, of either; the allow rules both have. Rules that do not
    // fit narrow it all the way.
    out.ask_unlisted = a.ask_unlisted and b.ask_unlisted;
    for ([_]*const Policy{ a, b }) |p| for (p.rules.slice()) |r| {
        const keep = switch (r.action) {
            .hold, .deny => true,
            .allow => a.rules.has(&r) and b.rules.has(&r),
        };
        if (keep) out.rules.add(r) catch return .{ .epoch = a.epoch, .mode = .closed };
    };
    return out;
}

/// The hosts of `a` that are also in `b`, in `a`'s order.
fn bothOf(a: *const Hosts, b: *const Hosts) Hosts {
    var out: Hosts = .{};
    var i: usize = 0;
    while (i < a.len) : (i += 1) {
        const h = a.get(i);
        if (!b.contains(h)) continue;
        @memcpy(out.names[out.len][0..h.len], h);
        out.lens[out.len] = @intCast(h.len);
        out.len += 1;
    }
    return out;
}

/// The newer of two policies, by epoch: what a helper that starts gvproxy again gives it
/// (`GvLease`: the newer of the epoch it applies and its lease file's).
pub fn newer(a: *const Policy, b: *const Policy) *const Policy {
    return if (b.epoch > a.epoch) b else a;
}

pub const Lease = struct {
    /// The computer's id: random, 64 bits, never 0, never given twice (rule 11, A3).
    computer: u64,
    /// The helper generation the lease names. A generation is started at most once.
    generation: u64 = 0,
    /// Whether the named helper may run the computer. False with `fence_effect` set: a start
    /// being given up, or given up.
    run: bool = false,
    /// The effect that wrote the lease last: an older command changes nothing (rule 3).
    effect: u64 = 0,
    /// The effect of the start a fence gives up; 0 when the lease holds no fence.
    fence_effect: u64 = 0,
    /// The effect of the restore whose disk swap the computer runs on (rule 5); 0: the first disk.
    disk: u64 = 0,
    policy: Policy = .{},
    secrets: [secrets_max]u64 = @splat(0),
    secret_count: u8 = 0,

    /// Whether the lease lets helper `generation` of `computer` run.
    pub fn names(l: *const Lease, computer: u64, generation: u64) bool {
        return l.run and l.computer == computer and l.generation == generation;
    }

    /// Whether the lease attaches the secret `ref`.
    pub fn attaches(l: *const Lease, ref: u64) bool {
        for (l.secrets[0..l.secret_count]) |s| {
            if (s == ref) return true;
        }
        return false;
    }

    /// The lease with a start's fence: not to run, with the effect of the start given up.
    pub fn fenced(l: Lease, start_effect: u64) Lease {
        var f = l;
        f.run = false;
        f.fence_effect = start_effect;
        if (start_effect > f.effect) f.effect = start_effect;
        return f;
    }
};

/// Whether a helper is proved gone: its lock is free, or the lease says not to run while no
/// start is being given up. The fence of a start being given up is never that proof: a helper
/// may still hold the lock under it, having read the lease before it was fenced.
pub fn isDead(lock_free: bool, lease_run: bool, giving_up: bool) bool {
    return lock_free or (!lease_run and !giving_up);
}

pub const DecodeError = error{ Truncated, BadMagic, BadVersion, BadChecksum, BadField, TooLong };

/// Encodes `l` into `buf`, which holds `encoded_max` bytes.
pub fn encode(l: *const Lease, buf: *[encoded_max]u8) []const u8 {
    var w: usize = 0;
    put(buf, &w, &magic);
    putInt(u16, buf, &w, version);
    putInt(u16, buf, &w, @as(u16, @intFromBool(l.run)) | (@as(u16, @intFromBool(l.policy.ask_unlisted)) << 1));
    putInt(u64, buf, &w, l.computer);
    putInt(u64, buf, &w, l.generation);
    putInt(u64, buf, &w, l.effect);
    putInt(u64, buf, &w, l.fence_effect);
    putInt(u64, buf, &w, l.disk);
    putInt(u64, buf, &w, l.policy.epoch);
    putInt(u8, buf, &w, @backingInt(l.policy.mode));
    putInt(u8, buf, &w, l.policy.hosts.len);
    putInt(u8, buf, &w, l.secret_count);
    putInt(u8, buf, &w, l.policy.read_hosts.len);
    putHosts(buf, &w, &l.policy.hosts);
    putHosts(buf, &w, &l.policy.read_hosts);
    putInt(u8, buf, &w, l.policy.rules.len);
    for (l.policy.rules.slice()) |*r| putRule(buf, &w, r);
    for (l.secrets[0..l.secret_count]) |s| putInt(u64, buf, &w, s);
    putInt(u32, buf, &w, std.hash.Crc32.hash(buf[0..w]));
    return buf[0..w];
}

/// A rule: its action (u8), then its id, host, method, path and reason, each as its length
/// (u8; u16 for the path) and bytes, then the tools it matches (u8) and the kind it names, as
/// its length (u8) and bytes. An empty method, path or kind names none.
fn putRule(buf: []u8, w: *usize, r: *const Rule) void {
    putInt(u8, buf, w, @backingInt(r.action));
    putInt(u8, buf, w, r.id_len);
    put(buf, w, r.id());
    putInt(u8, buf, w, r.host_len);
    put(buf, w, r.host());
    putInt(u8, buf, w, r.method_len);
    put(buf, w, r.method());
    putInt(u16, buf, w, r.path_len);
    put(buf, w, r.path());
    putInt(u8, buf, w, r.reason_len);
    put(buf, w, r.reason());
    putInt(u8, buf, w, @backingInt(r.tool));
    putInt(u8, buf, w, r.tool_kind_len);
    put(buf, w, r.toolKind());
}

fn takeRule(r: *Reader) DecodeError!Rule {
    const action: RuleAction = switch (try r.int(u8)) {
        1 => .allow,
        2 => .hold,
        3 => .deny,
        else => return error.BadField,
    };
    const id_text = try r.take(try r.int(u8));
    const host_text = try r.take(try r.int(u8));
    const method_text = try r.take(try r.int(u8));
    const path_text = try r.take(try r.int(u16));
    const reason_text = try r.take(try r.int(u8));
    const tool: ToolMatch = switch (try r.int(u8)) {
        1 => .none,
        2 => .any,
        3 => .equals,
        4 => .versioned_prefix,
        else => return error.BadField,
    };
    const kind_text = try r.take(try r.int(u8));
    const plain = Rule.init(action, id_text, host_text, method_text, path_text, reason_text) catch |err| switch (err) {
        error.BadRule => return error.BadField,
    };
    return plain.withTool(tool, kind_text) catch |err| switch (err) {
        error.BadRule => error.BadField,
    };
}

fn putHosts(buf: []u8, w: *usize, hosts: *const Hosts) void {
    var i: usize = 0;
    while (i < hosts.len) : (i += 1) {
        const h = hosts.get(i);
        putInt(u8, buf, w, @intCast(h.len));
        put(buf, w, h);
    }
}

fn put(buf: []u8, w: *usize, bytes: []const u8) void {
    @memcpy(buf[w.*..][0..bytes.len], bytes);
    w.* += bytes.len;
}

fn putInt(comptime T: type, buf: []u8, w: *usize, v: T) void {
    std.mem.writeInt(T, buf[w.*..][0..@sizeOf(T)], v, .little);
    w.* += @sizeOf(T);
}

/// A reader of bytes that fails, never stops, on a short input.
const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(r: *Reader, n: usize) DecodeError![]const u8 {
        if (n > r.bytes.len - r.at) return error.Truncated;
        const s = r.bytes[r.at..][0..n];
        r.at += n;
        return s;
    }

    fn int(r: *Reader, comptime T: type) DecodeError!T {
        const s = try r.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }
};

/// Decodes a lease. Any byte out of place is an error: a lease the helper cannot read whole is
/// one it does not run under.
pub fn decode(bytes: []const u8) DecodeError!Lease {
    if (bytes.len > encoded_max) return error.TooLong;
    if (bytes.len < 4) return error.Truncated;
    const body = bytes[0 .. bytes.len - 4];
    const sum = std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
    var r: Reader = .{ .bytes = body };
    if (!std.mem.eql(u8, try r.take(8), &magic)) return error.BadMagic;
    if (try r.int(u16) != version) return error.BadVersion;
    if (std.hash.Crc32.hash(body) != sum) return error.BadChecksum;
    const flags = try r.int(u16);
    if (flags > 3) return error.BadField;
    var l: Lease = .{ .computer = try r.int(u64) };
    if (l.computer == 0) return error.BadField;
    l.run = flags & 1 != 0;
    l.policy.ask_unlisted = flags & 2 != 0;
    l.generation = try r.int(u64);
    l.effect = try r.int(u64);
    l.fence_effect = try r.int(u64);
    l.disk = try r.int(u64);
    l.policy.epoch = try r.int(u64);
    l.policy.mode = switch (try r.int(u8)) {
        0 => .closed,
        1 => .limited,
        2 => .open,
        else => return error.BadField,
    };
    const host_count = try r.int(u8);
    const secret_count = try r.int(u8);
    const read_count = try r.int(u8);
    if (host_count > hosts_max or read_count > hosts_max or secret_count > secrets_max) return error.BadField;
    try takeHosts(&r, host_count, &l.policy.hosts);
    try takeHosts(&r, read_count, &l.policy.read_hosts);
    const rule_count = try r.int(u8);
    if (rule_count > rules_max) return error.BadField;
    for (0..rule_count) |_| {
        const rule = try takeRule(&r);
        // A rule given twice is a lease the engine never writes.
        if (l.policy.rules.has(&rule)) return error.BadField;
        l.policy.rules.add(rule) catch return error.BadField;
    }
    var i: usize = 0;
    while (i < secret_count) : (i += 1) {
        const s = try r.int(u64);
        if (s == 0 or l.attaches(s)) return error.BadField;
        l.secrets[i] = s;
        l.secret_count += 1;
    }
    if (r.at != body.len) return error.BadField;
    return l;
}

fn takeHosts(r: *Reader, count: u8, hosts: *Hosts) DecodeError!void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const n = try r.int(u8);
        const name = try r.take(n);
        hosts.add(name) catch |err| switch (err) {
            error.BadHost, error.TooManyHosts => return error.BadField,
        };
    }
    // A name given twice is a lease the engine never writes.
    if (hosts.len != count) return error.BadField;
}

pub const WriteError = sys.WriteError || error{NameTooLong};
pub const ReadError = sys.OpenError || sys.ReadError || DecodeError;

/// Writes the lease into `dir` durably: once this returns, a power cut keeps it.
pub fn write(dir: [:0]const u8, l: *const Lease) WriteError!void {
    var buf: [encoded_max]u8 = undefined;
    try sys.writeFileAtomic(dir, file_name, encode(l, &buf));
}

/// Reads the lease of `dir`.
pub fn read(dir: [:0]const u8) ReadError!Lease {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, file_name }) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
    };
    const fd = try sys.open(path, .read);
    defer sys.close(fd);
    var buf: [encoded_max + 1]u8 = undefined;
    const n = try sys.preadFull(fd, &buf, 0);
    if (n > encoded_max) return error.TooLong;
    return decode(buf[0..n]);
}

/// How a start being given up ended its first step.
pub const GiveUp = enum {
    /// The lock was free once the fence was flushed: the start may be recorded as failed.
    failed,
    /// A helper holds the lock under the fence: it may run the computer still. The engine sends
    /// it "stop", and kills it once the start's deadline has passed; only a free lock ends this.
    helper_may_live,
};

/// Gives up a start (rule 10): writes and flushes the fence, `run = false` with the start's
/// effect, and only then reads the lock. Returns the fenced lease through `out`.
pub fn giveUpStart(dir: [:0]const u8, current: *const Lease, start_effect: u64, out: *Lease) (WriteError || lock.ProbeError)!GiveUp {
    out.* = current.fenced(start_effect);
    try write(dir, out);
    var path_buf: sys.PathBuf = undefined;
    const lock_path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, lock.file_name }) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
    };
    return if (try lock.probeFree(lock_path)) .failed else .helper_may_live;
}

/// A new computer id: 64 random bits, never 0 (rule 11, A3). No two histories give the same one,
/// even after the engine loses its record.
pub fn newComputerId() sys.EntropyError!u64 {
    while (true) {
        var b: [8]u8 = undefined;
        try sys.randomBytes(&b);
        const id = std.mem.readInt(u64, &b, .little);
        if (id != 0) return id;
    }
}

/// The folder of computer `id`, under the engine's computers directory.
pub fn folderName(buf: *[18]u8, id: u64) []const u8 {
    buf[0..2].* = "c-".*;
    hex16(buf[2..18], id);
    return buf;
}

/// `id` as 16 lowercase hex digits.
pub fn hex16(out: *[16]u8, id: u64) void {
    const digits = "0123456789abcdef";
    var v = id;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        out[i] = digits[@as(usize, @intCast(v & 0xf))];
        v >>= 4;
    }
}

const testing = std.testing;

fn sampleLease() !Lease {
    var l: Lease = .{ .computer = 0x1234_5678_9abc_def0, .generation = 3, .run = true, .effect = 9, .disk = 4 };
    l.policy = .{ .epoch = 7, .mode = .limited };
    try l.policy.hosts.add("api.example.com");
    try l.policy.hosts.add("h2");
    try l.policy.read_hosts.add("api.example.com");
    l.secrets[0] = 11;
    l.secrets[1] = 12;
    l.secret_count = 2;
    return l;
}

test "a lease reads back as it was written, and every cut or flipped byte is refused" {
    const l = try sampleLease();
    var buf: [encoded_max]u8 = undefined;
    const bytes = encode(&l, &buf);
    const back = try decode(bytes);
    try testing.expectEqual(l.computer, back.computer);
    try testing.expectEqual(l.generation, back.generation);
    try testing.expect(back.run);
    try testing.expectEqual(l.policy.epoch, back.policy.epoch);
    try testing.expect(back.policy.allows("h2"));
    try testing.expect(!back.policy.allows("h3"));
    try testing.expect(back.attaches(12));
    try testing.expectEqual(@as(u8, 1), back.policy.read_hosts.len);
    try testing.expectEqualStrings("api.example.com", back.policy.read_hosts.get(0));
    var n: usize = 0;
    while (n < bytes.len) : (n += 1) {
        try testing.expect(std.meta.isError(decode(bytes[0..n])));
        var copy = buf;
        copy[n] ^= 0x40;
        try testing.expect(std.meta.isError(decode(copy[0..bytes.len])));
    }
}

test "random bytes never pass as a lease and never stop the reader" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var buf: [encoded_max + 8]u8 = undefined;
    var i: usize = 0;
    while (i < 20_000) : (i += 1) {
        const n = r.uintAtMost(usize, buf.len);
        r.bytes(buf[0..n]);
        // Half the inputs start as a lease does, so the reader goes past its magic.
        if (n >= 10 and r.boolean()) {
            @memcpy(buf[0..8], &magic);
            std.mem.writeInt(u16, buf[8..10], version, .little);
        }
        try testing.expect(std.meta.isError(decode(buf[0..n])));
    }
}

test "the fence of a start being given up is never proof that its helper is gone" {
    // A free lock is proof, whatever the lease says.
    try testing.expect(isDead(true, true, true));
    try testing.expect(isDead(true, false, true));
    // A fenced lease while the start is being given up is not.
    try testing.expect(!isDead(false, false, true));
    // A lease that says to run is not.
    try testing.expect(!isDead(false, true, false));
    // A lease that says not to run, with no start being given up, is.
    try testing.expect(isDead(false, false, false));
    const l = try sampleLease();
    const f = l.fenced(20);
    try testing.expect(!f.run);
    try testing.expectEqual(@as(u64, 20), f.fence_effect);
    try testing.expect(!f.names(l.computer, l.generation));
    try testing.expect(l.names(l.computer, l.generation));
    try testing.expect(!l.names(l.computer, l.generation + 1));
    try testing.expect(!l.names(l.computer + 1, l.generation));
}

test "a policy is wider than another only when it lets more through, and newer takes the epoch" {
    var closed: Policy = .{ .epoch = 5, .mode = .closed };
    var limited: Policy = .{ .epoch = 4, .mode = .limited };
    try limited.hosts.add("a");
    var limited2: Policy = .{ .epoch = 6, .mode = .limited };
    try limited2.hosts.add("a");
    try limited2.hosts.add("b");
    const open: Policy = .{ .epoch = 1, .mode = .open };
    try testing.expect(limited.widerThan(&closed));
    try testing.expect(!closed.widerThan(&limited));
    try testing.expect(limited2.widerThan(&limited));
    try testing.expect(!limited.widerThan(&limited2));
    try testing.expect(open.widerThan(&limited2));
    try testing.expectEqual(@as(u64, 5), newer(&limited, &closed).epoch);
    try testing.expectEqual(@as(u64, 5), newer(&closed, &limited).epoch);
    closed.epoch = 4;
    // At the same epoch the first is kept.
    try testing.expectEqual(Mode.limited, newer(&limited, &closed).mode);
    try testing.expectError(error.BadHost, limited.hosts.add("Bad Host"));
    try testing.expectError(error.BadHost, limited.hosts.add(""));
}

test "turning reading on for a host widens a policy, and turning it off narrows it" {
    var unread: Policy = .{ .epoch = 1, .mode = .limited };
    try unread.hosts.add("a");
    var reading = unread;
    reading.epoch = 2;
    try reading.read_hosts.add("a");
    try testing.expect(reading.widerThan(&unread));
    try testing.expect(!unread.widerThan(&reading));
    // The same in open mode.
    const open_unread: Policy = .{ .epoch = 1, .mode = .open };
    var open_read = open_unread;
    try open_read.read_hosts.add("a");
    try testing.expect(open_read.widerThan(&open_unread));
    try testing.expect(!open_unread.widerThan(&open_read));
    // Reading moved from one host to another both widens and narrows: a narrowing, either way.
    var other = unread;
    try other.read_hosts.add("b");
    try testing.expect(other.widerThan(&reading) and reading.widerThan(&other));
    // Opening a computer while reading is turned off still narrows its reading.
    try testing.expect(reading.widerThan(&open_unread));
    // A closed computer reads nothing, so its read hosts widen nothing.
    var closed_read: Policy = .{ .epoch = 1, .mode = .closed };
    try closed_read.read_hosts.add("a");
    const closed: Policy = .{ .epoch = 2, .mode = .closed };
    try testing.expect(!closed_read.widerThan(&closed));
}

test "the narrowest of two random policies lets through and reads exactly what both do, and a payload is the same in any order" {
    const names = [_][]const u8{ "a", "b", "c", "d" };
    const modes = [_]Mode{ .closed, .limited, .open };
    var prng = std.Random.DefaultPrng.init(0x7a11);
    const rand = prng.random();
    var round: usize = 0;
    while (round < 2000) : (round += 1) {
        var ps: [2]Policy = undefined;
        for (&ps, 0..) |*p, k| {
            p.* = .{ .epoch = @intCast(1 + k), .mode = modes[rand.uintLessThan(usize, modes.len)] };
            for (names) |h| {
                if (rand.boolean()) try p.hosts.add(h);
                if (rand.boolean()) try p.read_hosts.add(h);
            }
        }
        const q = narrowest(&ps[0], &ps[1]);
        try testing.expectEqual(ps[0].epoch, q.epoch);
        try testing.expect(!q.widerThan(&ps[0]));
        try testing.expect(!q.widerThan(&ps[1]));
        for (names) |h| {
            try testing.expectEqual(ps[0].allows(h) and ps[1].allows(h), q.allows(h));
            try testing.expectEqual(ps[0].reads(h) and ps[1].reads(h), q.reads(h));
        }
        try testing.expect(samePayload(&ps[0], &ps[0]));
        try testing.expect(samePayload(&q, &narrowest(&q, &ps[0])));
        // Hosts added in another order are the same payload; one host more is not.
        var reversed: Policy = .{ .epoch = 9, .mode = ps[0].mode };
        var i: usize = ps[0].hosts.len;
        while (i > 0) : (i -= 1) try reversed.hosts.add(ps[0].hosts.get(i - 1));
        i = ps[0].read_hosts.len;
        while (i > 0) : (i -= 1) try reversed.read_hosts.add(ps[0].read_hosts.get(i - 1));
        try testing.expect(samePayload(&ps[0], &reversed));
        if (!reversed.read_hosts.contains("e")) {
            try reversed.read_hosts.add("e");
            try testing.expect(!samePayload(&ps[0], &reversed));
        }
    }
}

test "a version 1, 2 or 3 lease is refused, and so are too many or bad read hosts" {
    var l = try sampleLease();
    var buf: [encoded_max]u8 = undefined;
    var bytes = buf[0..encode(&l, &buf).len];
    // The same lease, said to be an older version, with its checksum made right.
    for ([_]u16{ 1, 2, 3 }) |old| {
        std.mem.writeInt(u16, bytes[8..10], old, .little);
        std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
        try testing.expectError(error.BadVersion, decode(bytes));
    }

    // The read host count byte follows the mode and the two other counts.
    const count_at = 8 + 2 + 2 + 8 * 6 + 3;
    l = try sampleLease();
    bytes = buf[0..encode(&l, &buf).len];
    try testing.expectEqual(@as(u8, 1), bytes[count_at]);
    bytes[count_at] = hosts_max + 1;
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
    try testing.expectError(error.BadField, decode(bytes));

    // A read host that is not a host name.
    l = try sampleLease();
    bytes = buf[0..encode(&l, &buf).len];
    const last = std.mem.findLast(u8, bytes, "api.example.com").?;
    bytes[last] = 'A';
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
    try testing.expectError(error.BadField, decode(bytes));
}

test "a computer id is never 0, and its folder holds all of it" {
    var seen: [64]u64 = undefined;
    for (&seen, 0..) |*s, i| {
        s.* = try newComputerId();
        try testing.expect(s.* != 0);
        for (seen[0..i]) |o| try testing.expect(o != s.*);
    }
    var buf: [18]u8 = undefined;
    try testing.expectEqualStrings("c-00000000000000ff", folderName(&buf, 0xff));
}

test "a lease of 64 hosts and 64 read hosts, as many as the engine allows, is read back whole" {
    var l: Lease = .{ .computer = 7, .generation = 3 };
    l.policy = .{ .epoch = 9, .mode = .limited };
    var name_buf: [32]u8 = undefined;
    for (0..64) |i| {
        try l.policy.hosts.add(try std.fmt.bufPrint(&name_buf, "host{d}.example.com", .{i}));
        try l.policy.read_hosts.add(try std.fmt.bufPrint(&name_buf, "read{d}.example.com", .{i}));
    }
    var buf: [encoded_max]u8 = undefined;
    const back = try decode(encode(&l, &buf));
    try testing.expectEqual(@as(u8, 64), back.policy.hosts.len);
    try testing.expectEqual(@as(u8, 64), back.policy.read_hosts.len);
    for (0..64) |i| {
        try testing.expectEqualStrings(try std.fmt.bufPrint(&name_buf, "host{d}.example.com", .{i}), back.policy.hosts.get(i));
        try testing.expectEqualStrings(try std.fmt.bufPrint(&name_buf, "read{d}.example.com", .{i}), back.policy.read_hosts.get(i));
    }
}

test "the longest lease the format allows is exactly encoded_max bytes" {
    var l: Lease = .{ .computer = 1, .secret_count = secrets_max };
    l.policy.mode = .limited;
    var name: [host_len_max]u8 = @splat('a');
    var i: usize = 0;
    while (i < hosts_max) : (i += 1) {
        name[0] = 'a' + @as(u8, @intCast(i % 26));
        name[1] = 'a' + @as(u8, @intCast(i / 26));
        try l.policy.hosts.add(&name);
        try l.policy.read_hosts.add(&name);
    }
    var id: [rule_id_max]u8 = @splat('r');
    var path: [rule_path_max]u8 = @splat('p');
    path[0] = '/';
    const method: [rule_method_max]u8 = @splat('P');
    const reason: [rule_reason_max]u8 = @splat('w');
    for (0..rules_max) |k| {
        id[0] = 'a' + @as(u8, @intCast(k % 26));
        id[1] = 'a' + @as(u8, @intCast(k / 26));
        try l.policy.rules.add(try Rule.init(.hold, &id, &name, &method, &path, &reason));
    }
    l.policy.ask_unlisted = true;
    for (&l.secrets, 1..) |*s, k| s.* = k;
    var buf: [encoded_max]u8 = undefined;
    const bytes = encode(&l, &buf);
    try testing.expectEqual(encoded_max, bytes.len);
    const back = try decode(bytes);
    try testing.expect(samePayload(&back.policy, &l.policy));
}

test "a policy's rules and its asking on unlisted hosts read back, and bad rules are refused" {
    var l: Lease = .{ .computer = 3, .generation = 1, .run = true };
    l.policy = .{ .epoch = 7, .mode = .limited, .ask_unlisted = true };
    try l.policy.hosts.add("api.example.com");
    try l.policy.rules.add(try Rule.init(.deny, "no-ads", "ads.example", "", "", ""));
    try l.policy.rules.add(try Rule.init(.hold, "charges", "api.example.com", "POST", "/v1/charges", "money moves"));
    var buf: [encoded_max]u8 = undefined;
    const back = try decode(encode(&l, &buf));
    try testing.expect(back.run and back.policy.ask_unlisted);
    try testing.expectEqual(@as(u8, 2), back.policy.rules.len);
    try testing.expectEqualStrings("/v1/charges", back.policy.rules.items[1].path());
    try testing.expectEqualStrings("money moves", back.policy.rules.items[1].reason());
    try testing.expect(samePayload(&back.policy, &l.policy));
    // A rule whose text cannot be written as it is, or out of bounds.
    for ([_][4][]const u8{
        .{ "", "a.example", "", "" },
        .{ "r\"1", "a.example", "", "" },
        .{ "r1", "A.example", "", "" },
        .{ "r1", "a.example", "post", "" },
        .{ "r1", "a.example", "", "v1" },
        .{ "r1", "a.example", "", "/a\\b" },
    }) |t| try testing.expectError(error.BadRule, Rule.init(.deny, t[0], t[1], t[2], t[3], ""));
}

test "a tool rule reads back with the tools it matches, and one that names a method, a path or a bad kind is refused" {
    var l: Lease = .{ .computer = 3, .generation = 1, .run = true };
    l.policy = .{ .epoch = 7, .mode = .limited };
    try l.policy.hosts.add("api.anthropic.com");
    const plain = try Rule.init(.hold, "hold-fetch", "api.anthropic.com", "", "", "Fetch pages?");
    const fetch = try plain.withTool(.versioned_prefix, "web_fetch_");
    const any = try (try Rule.init(.deny, "no-tools", "api.anthropic.com", "", "", "")).withTool(.any, "");
    try l.policy.rules.add(fetch);
    try l.policy.rules.add(any);
    // The same rule matching requests is another rule.
    try l.policy.rules.add(plain);
    try testing.expect(!plain.same(&fetch));
    var buf: [encoded_max]u8 = undefined;
    const back = try decode(encode(&l, &buf));
    try testing.expectEqual(@as(u8, 3), back.policy.rules.len);
    try testing.expectEqual(ToolMatch.versioned_prefix, back.policy.rules.items[0].tool);
    try testing.expectEqualStrings("web_fetch_", back.policy.rules.items[0].toolKind());
    try testing.expectEqual(ToolMatch.any, back.policy.rules.items[1].tool);
    try testing.expectEqual(ToolMatch.none, back.policy.rules.items[2].tool);
    try testing.expect(samePayload(&back.policy, &l.policy));
    const narrow = try Rule.init(.deny, "r", "a.example", "POST", "", "");
    try testing.expectError(error.BadRule, narrow.withTool(.any, ""));
    try testing.expectError(error.BadRule, plain.withTool(.any, "x"));
    try testing.expectError(error.BadRule, plain.withTool(.equals, ""));
    try testing.expectError(error.BadRule, plain.withTool(.equals, "a b"));
    try testing.expectError(error.BadRule, plain.withTool(.none, "x"));
    const long: [rule_tool_kind_max + 1]u8 = @splat('k');
    try testing.expectError(error.BadRule, plain.withTool(.versioned_prefix, &long));
    // A tool byte out of its range is refused as the lease is read.
    var one: Lease = .{ .computer = 3, .generation = 1 };
    one.policy = .{ .epoch = 7, .mode = .limited };
    try one.policy.rules.add(fetch);
    const bytes = buf[0..encode(&one, &buf).len];
    const at = std.mem.find(u8, bytes, "web_fetch_").? - 2;
    try testing.expectEqual(@as(u8, 4), bytes[at]);
    bytes[at] = 5;
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
    try testing.expectError(error.BadField, decode(bytes));
}

test "a rule added or an allow rule taken away narrows a policy; asking turned off narrows it" {
    var base: Policy = .{ .epoch = 1, .mode = .limited };
    try base.hosts.add("a.example");
    const allow = try Rule.init(.allow, "allow-b", "b.example", "", "", "");
    const deny = try Rule.init(.deny, "deny-c", "c.example", "", "", "");
    var with_allow = base;
    try with_allow.rules.add(allow);
    var with_deny = base;
    try with_deny.rules.add(deny);
    try testing.expect(with_allow.widerThan(&base));
    try testing.expect(base.widerThan(&with_deny));
    try testing.expect(!with_deny.widerThan(&base));
    var asking = base;
    asking.ask_unlisted = true;
    try testing.expect(asking.widerThan(&base));
    try testing.expect(!base.widerThan(&asking));
    // The narrowest keeps every rule that holds or denies, and only allow rules both have.
    var both = with_allow;
    try both.rules.add(deny);
    const n = narrowest(&with_allow, &with_deny);
    try testing.expect(n.rules.has(&deny) and !n.rules.has(&allow));
    try testing.expect(!n.ask_unlisted);
    try testing.expect(!samePayload(&both, &with_allow));
}
