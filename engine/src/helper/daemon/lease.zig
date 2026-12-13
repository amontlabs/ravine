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
//!   host the same way, rule count u8, each rule (`putRule`), service count u8, each service
//!   (`putService`), each secret ref (u64), crc32 u32. Flag bit 1 says the computer asks on
//!   unlisted hosts.
//!
//! Version 1, before the read hosts, had a zero byte where the read host count is; version 2
//! had no rules; version 3 had rules that matched no tool. `decode` refuses versions below
//! `min_version_read` as `BadVersion`, and versions above `version` as `VersionNewer` (after
//! checking the CRC-32 so torn or corrupt files still fail with `BadChecksum`). Version 4 (no
//! services and no service/field rules, at most `rules_max_v4` rules) is read and, via
//! `encodeForVersion`, written for running helpers adopted across an in-place engine upgrade.
//! A helper waiting for its lock stops on a version it does not read; a running helper that
//! rereads one keeps the policy it applies.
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
pub const version: u16 = 5;
/// The oldest lease version `decode` reads, for adopting running helpers across an in-place
/// upgrade without stopping their computers (`server-updated-and-uninstalled`).
pub const min_version_read: u16 = 4;
/// Every lease version `decode` reads, oldest first.
pub const versions_read = [_]u16{ 4, 5 };

/// Hosts a limited computer may reach, at most; and hosts whose traffic is read, at most: as many
/// as the engine allows a computer of each.
pub const hosts_max = 64;
/// The longest host name DNS allows.
pub const host_len_max = 253;
/// Secrets attached to one computer, at most.
pub const secrets_max = 32;

/// Rules one computer holds, at most (`allow-hold-or-deny`); and the longest of each of a
/// rule's texts. The boundary checks its own bounds against these.
pub const rules_max = 64;
/// The rule limit in lease version 4, before service rules doubled `rules_max`.
pub const rules_max_v4 = 32;
pub const rule_id_max = 64;
pub const rule_method_max = 16;
pub const rule_path_max = 256;
pub const rule_reason_max = 200;
/// The longest tool kind a tool rule names.
pub const rule_tool_kind_max = 64;
/// The longest key of a body's field a service rule names, and the longest of each value it
/// compares it with; and the most values it names.
pub const rule_field_max = 64;
pub const rule_field_values_max = 8;
/// Services of your Mac granted to one computer, at most, and the longest label of one.
pub const services_max = 8;
pub const service_name_max = 32;
/// The lowest port a service is granted on.
pub const service_port_min: u16 = 1024;
/// One rule at its longest: action, then id, host, method, path and reason, each with its length,
/// then the tools it matches and the length of the kind it names, then the service's port and
/// the comparison of the field it matches, then the field's key and its values, each with its
/// length. A rule that names a kind names no method, path or service, and its kind is shorter
/// than they are together; a service rule names no host and no kind, and only it names a field,
/// which takes more room than a host.
pub const rule_encoded_max = 1 + (1 + rule_id_max) + 1 + (1 + rule_method_max) + (2 + rule_path_max) + (1 + rule_reason_max) + 1 + 1 + 2 + 1 +
    @max(host_len_max, (1 + rule_field_max) + 1 + rule_field_values_max * (1 + rule_field_max));
/// One service: its port, its grant's id, and its label with its length.
pub const service_encoded_max = 2 + 8 + 1 + service_name_max;

/// The longest lease the format allows.
/// Magic, version, flags, six u64 fields, mode and three counts, the hosts, the read hosts, the
/// rules with their count, the services with their count, the secrets, the CRC.
pub const encoded_max = 8 + 2 + 2 + 8 * 6 + 4 + 2 * hosts_max * (1 + host_len_max) + 1 + rules_max * rule_encoded_max + 1 + services_max * service_encoded_max + secrets_max * 8 + 4;

comptime {
    // Each count is one byte.
    if (hosts_max > std.math.maxInt(u8) or secrets_max > std.math.maxInt(u8) or rules_max > std.math.maxInt(u8) or services_max > std.math.maxInt(u8)) @compileError("a lease's counts are one byte each");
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

/// How a service rule compares a field of a call's JSON body with each value it names.
pub const FieldOp = enum(u8) {
    equals = 1,
    prefix = 2,
    suffix = 3,
};

/// One rule of a computer, as data: an id, an action, a host or the port of a service of your
/// Mac, and optionally the method and the path prefix of a request Ravine reads, a field of a
/// service call's body, or the tools of a model call it matches; with the words a refusal by it
/// says.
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
    /// The port of the service of your Mac a service rule matches calls to; 0 for a rule on the
    /// network, which names a host.
    service: u16 = 0,
    /// The comparison of the body's field a service rule matches; null when it names none.
    field_op: ?FieldOp = null,
    field_key_len: u8 = 0,
    field_key_buf: [rule_field_max]u8 = undefined,
    field_values_len: u8 = 0,
    field_value_lens: [rule_field_values_max]u8 = @splat(0),
    field_value_bufs: [rule_field_values_max][rule_field_max]u8 = undefined,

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
    /// Empty when the rule names no field.
    pub fn fieldKey(r: *const Rule) []const u8 {
        return r.field_key_buf[0..r.field_key_len];
    }
    pub fn fieldValue(r: *const Rule, i: usize) []const u8 {
        return r.field_value_bufs[i][0..r.field_value_lens[i]];
    }

    pub const Error = error{BadRule};

    /// A rule of these texts; refused when one is out of its bounds: an id of plain text, a
    /// host as a lease holds one, a method of capital letters, a path that starts with `/`, a
    /// reason of plain text.
    pub fn init(action: RuleAction, id_text: []const u8, host_text: []const u8, method_text: []const u8, path_text: []const u8, reason_text: []const u8) Error!Rule {
        if (!validHost(host_text)) return error.BadRule;
        return initOn(action, id_text, host_text, 0, method_text, path_text, reason_text);
    }

    /// A rule on calls to the service of your Mac on `port`: it names no host. Refused below
    /// `service_port_min`.
    pub fn initService(action: RuleAction, id_text: []const u8, port: u16, method_text: []const u8, path_text: []const u8, reason_text: []const u8) Error!Rule {
        if (port < service_port_min) return error.BadRule;
        return initOn(action, id_text, "", port, method_text, path_text, reason_text);
    }

    fn initOn(action: RuleAction, id_text: []const u8, host_text: []const u8, service: u16, method_text: []const u8, path_text: []const u8, reason_text: []const u8) Error!Rule {
        if (id_text.len == 0 or id_text.len > rule_id_max or !ruleText(id_text)) return error.BadRule;
        if (method_text.len > rule_method_max) return error.BadRule;
        for (method_text) |b| if (!std.ascii.isUpper(b)) return error.BadRule;
        if (path_text.len > rule_path_max or !ruleText(path_text)) return error.BadRule;
        if (path_text.len > 0 and path_text[0] != '/') return error.BadRule;
        if (reason_text.len > rule_reason_max or !ruleText(reason_text)) return error.BadRule;
        var r: Rule = .{ .action = action, .service = service };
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
            // A service rule matches calls to its service, never the tools of a model call.
            .any, .equals, .versioned_prefix => if (r.service != 0) return error.BadRule,
        }
        switch (match) {
            .none => {},
            .any => if (kind.len > 0 or r.method_len > 0 or r.path_len > 0) return error.BadRule,
            .equals, .versioned_prefix => if (!validToolKind(kind) or r.method_len > 0 or r.path_len > 0) return error.BadRule,
        }
        out.tool = match;
        @memcpy(out.tool_kind_buf[0..kind.len], kind);
        out.tool_kind_len = @intCast(kind.len);
        return out;
    }

    /// `r`, a service rule, made to match the body's field `key` compared by `op` with each of
    /// `values`: 1 to `rule_field_values_max` of them, each, as the key, of `validFieldText`.
    pub fn withField(r: Rule, op: FieldOp, key: []const u8, values: []const []const u8) Error!Rule {
        if (r.service == 0 or !validFieldText(key)) return error.BadRule;
        if (values.len == 0 or values.len > rule_field_values_max) return error.BadRule;
        var out = r;
        out.field_op = op;
        @memcpy(out.field_key_buf[0..key.len], key);
        out.field_key_len = @intCast(key.len);
        for (values, 0..) |v, i| {
            if (!validFieldText(v)) return error.BadRule;
            @memcpy(out.field_value_bufs[i][0..v.len], v);
            out.field_value_lens[i] = @intCast(v.len);
        }
        out.field_values_len = @intCast(values.len);
        return out;
    }

    /// Whether `a` and `b` are the same rule, every field alike.
    pub fn same(a: *const Rule, b: *const Rule) bool {
        if (!(a.action == b.action and std.mem.eql(u8, a.id(), b.id()) and std.mem.eql(u8, a.host(), b.host()) and
            std.mem.eql(u8, a.method(), b.method()) and std.mem.eql(u8, a.path(), b.path()) and std.mem.eql(u8, a.reason(), b.reason()) and
            a.tool == b.tool and std.mem.eql(u8, a.toolKind(), b.toolKind()))) return false;
        if (a.service != b.service or a.field_op != b.field_op) return false;
        if (a.field_op == null) return true;
        if (!std.mem.eql(u8, a.fieldKey(), b.fieldKey()) or a.field_values_len != b.field_values_len) return false;
        for (0..a.field_values_len) |i| if (!std.mem.eql(u8, a.fieldValue(i), b.fieldValue(i))) return false;
        return true;
    }
};

/// A field's key or a value a service rule compares it with: 1 to `rule_field_max` visible ASCII
/// bytes, no quote or back slash, so that a frame and the record carry it as it is.
pub fn validFieldText(text: []const u8) bool {
    if (text.len == 0 or text.len > rule_field_max) return false;
    for (text) |b| if (b <= 0x20 or b >= 0x7f or b == '"' or b == '\\') return false;
    return true;
}

/// A service's label: 1 to `service_name_max` bytes of `a-z`, `0-9` and `-`, starting with a
/// letter.
pub fn validServiceName(text: []const u8) bool {
    if (text.len == 0 or text.len > service_name_max) return false;
    if (!(text[0] >= 'a' and text[0] <= 'z')) return false;
    for (text) |b| if (!((b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '-')) return false;
    return true;
}

/// A service of your Mac granted to the computer: its port on the Mac's loopback, the id of its
/// grant, which is the number of the policy that made it, and the label you gave it.
pub const Service = struct {
    port: u16 = 0,
    grant: u64 = 0,
    name_len: u8 = 0,
    name_buf: [service_name_max]u8 = undefined,

    pub fn name(sv: *const Service) []const u8 {
        return sv.name_buf[0..sv.name_len];
    }

    /// A service of these fields; refused on a port below `service_port_min`, a grant id of 0,
    /// or a label `validServiceName` refuses.
    pub fn init(port: u16, grant: u64, name_text: []const u8) error{BadService}!Service {
        if (port < service_port_min or grant == 0 or !validServiceName(name_text)) return error.BadService;
        var sv: Service = .{ .port = port, .grant = grant };
        @memcpy(sv.name_buf[0..name_text.len], name_text);
        sv.name_len = @intCast(name_text.len);
        return sv;
    }

    pub fn same(a: *const Service, b: *const Service) bool {
        return a.port == b.port and a.grant == b.grant and std.mem.eql(u8, a.name(), b.name());
    }
};

/// The services granted to a computer, at most one per port.
pub const Services = struct {
    len: u8 = 0,
    items: [services_max]Service = undefined,

    pub fn add(ss: *Services, sv: Service) error{ TooManyServices, PortTaken }!void {
        if (ss.byPort(sv.port)) |had| {
            if (had.same(&sv)) return;
            return error.PortTaken;
        }
        if (ss.len >= services_max) return error.TooManyServices;
        ss.items[ss.len] = sv;
        ss.len += 1;
    }

    pub fn slice(ss: *const Services) []const Service {
        return ss.items[0..ss.len];
    }

    pub fn byPort(ss: *const Services, port: u16) ?*const Service {
        for (ss.slice()) |*sv| if (sv.port == port) return sv;
        return null;
    }

    /// Whether the service on `port` is granted under the grant `grant`.
    pub fn holds(ss: *const Services, port: u16, grant: u64) bool {
        const sv = ss.byPort(port) orelse return false;
        return sv.grant == grant;
    }

    /// Whether every service of `ss` is one of `other`, label included.
    pub fn within(ss: *const Services, other: *const Services) bool {
        for (ss.slice()) |*sv| {
            const o = other.byPort(sv.port) orelse return false;
            if (!o.same(sv)) return false;
        }
        return true;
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
    /// The services of your Mac the computer may reach on their own channel, in every mode
    /// (`host-service-channel`).
    services: Services = .{},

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
        // A grant taken away, or granted again under another id, cuts every call the grant
        // before let through (`RevokeAckedOnlyAfterCut`).
        for (p.services.slice()) |*sv| if (!other.services.holds(sv.port, sv.grant)) return true;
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
        a.rules.within(&b.rules) and b.rules.within(&a.rules) and
        a.services.within(&b.services) and b.services.within(&a.services);
}

/// The policy that lets through and reads only what both `a` and `b` do, at `a`'s epoch: never
/// wider than either.
pub fn narrowest(a: *const Policy, b: *const Policy) Policy {
    const mode = if (a.mode.width() <= b.mode.width()) a.mode else b.mode;
    var out: Policy = .{ .epoch = a.epoch, .mode = mode };
    // The services both grant under the same grant: a service's channel is not the network, and
    // a closed computer keeps it.
    for (a.services.slice()) |sv| {
        if (b.services.holds(sv.port, sv.grant)) out.services.add(sv) catch return .{ .epoch = a.epoch, .mode = .closed };
    }
    switch (mode) {
        // A closed computer reaches no host and reads none.
        .closed => {},
        .open => out.read_hosts = bothOf(&a.read_hosts, &b.read_hosts),
        // Each of `a` and `b` is limited or open: an open one lets every host of the other's list.
        .limited => {
            out.hosts = switch (a.mode) {
                .limited => switch (b.mode) {
                    .limited => bothOf(&a.hosts, &b.hosts),
                    .closed, .open => a.hosts,
                },
                .closed, .open => b.hosts,
            };
            out.read_hosts = bothOf(&a.read_hosts, &b.read_hosts);
        },
    }
    // Every rule that holds or denies, of either; the allow rules both have. A closed computer
    // keeps them too: its services' rules decide the calls on their channels. Rules that do not
    // fit narrow it all the way.
    out.ask_unlisted = a.ask_unlisted and b.ask_unlisted;
    for ([_]*const Policy{ a, b }) |p| for (p.rules.slice()) |r| {
        const keep = switch (r.action) {
            .hold, .deny => true,
            .allow => a.rules.has(&r) and b.rules.has(&r),
        };
        if (keep) out.rules.add(r) catch return .{ .epoch = a.epoch, .mode = .closed, .services = out.services };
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
    /// The wire format version this lease was decoded from (or targets when written for an
    /// adopted older helper). Defaults to the current `version`.
    lease_version: u16 = version,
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

pub const DecodeError = error{ Truncated, BadMagic, BadVersion, VersionNewer, BadChecksum, BadField, TooLong };
pub const EncodeVersionError = error{ HelperUpgradeRequired, BadVersion };

/// Whether `p` can be represented in lease format `target_version`. Version 4 carries no granted
/// services, no service or body-field rules, and at most `rules_max_v4` rules.
pub fn supportsPolicyVersion(p: *const Policy, target_version: u16) bool {
    return switch (target_version) {
        version => true,
        4 => blk: {
            if (p.services.len > 0) break :blk false;
            if (p.rules.len > rules_max_v4) break :blk false;
            for (p.rules.slice()) |*r| {
                if (r.service != 0 or r.field_op != null) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

/// Encodes `l` into `buf`, which holds `encoded_max` bytes, in the current lease format.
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
    putInt(u8, buf, &w, l.policy.services.len);
    for (l.policy.services.slice()) |*sv| putService(buf, &w, sv);
    for (l.secrets[0..l.secret_count]) |s| putInt(u64, buf, &w, s);
    putInt(u32, buf, &w, std.hash.Crc32.hash(buf[0..w]));
    return buf[0..w];
}

/// Encodes `l` into `buf` in lease format `target_version`. Returns `error.HelperUpgradeRequired`
/// when `target_version` cannot carry `l.policy` (for example, granted services or service rules
/// on a version 4 helper), and `error.BadVersion` for any unsupported version.
pub fn encodeForVersion(l: *const Lease, buf: *[encoded_max]u8, target_version: u16) EncodeVersionError![]const u8 {
    return switch (target_version) {
        version => encode(l, buf),
        4 => encodeV4(l, buf),
        else => error.BadVersion,
    };
}

fn encodeV4(l: *const Lease, buf: *[encoded_max]u8) EncodeVersionError![]const u8 {
    if (!supportsPolicyVersion(&l.policy, 4)) return error.HelperUpgradeRequired;
    var w: usize = 0;
    put(buf, &w, &magic);
    putInt(u16, buf, &w, 4);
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
    for (l.policy.rules.slice()) |*r| putRuleV4(buf, &w, r);
    for (l.secrets[0..l.secret_count]) |s| putInt(u64, buf, &w, s);
    putInt(u32, buf, &w, std.hash.Crc32.hash(buf[0..w]));
    return buf[0..w];
}

/// A version 4 rule: action, id, host, method, path, reason, tool match, and tool kind (no
/// service port or body-field match).
fn putRuleV4(buf: []u8, w: *usize, r: *const Rule) void {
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

fn takeRuleV4(r: *Reader) DecodeError!Rule {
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

/// A service: its port (u16), its grant's id (u64), its label as its length (u8) and bytes.
fn putService(buf: []u8, w: *usize, sv: *const Service) void {
    putInt(u16, buf, w, sv.port);
    putInt(u64, buf, w, sv.grant);
    putInt(u8, buf, w, sv.name_len);
    put(buf, w, sv.name());
}

fn takeService(r: *Reader) DecodeError!Service {
    const port = try r.int(u16);
    const grant = try r.int(u64);
    const name_text = try r.take(try r.int(u8));
    return Service.init(port, grant, name_text) catch |err| switch (err) {
        error.BadService => error.BadField,
    };
}

/// A rule: its action (u8), then its id, host, method, path and reason, each as its length
/// (u8; u16 for the path) and bytes, then the tools it matches (u8) and the kind it names, as
/// its length (u8) and bytes, then the port of the service it names (u16, 0 for none) and the
/// comparison of the field it matches (u8, 0 for none), and when it names one, the field's key
/// and its values' count (u8) and each value, as its length (u8) and bytes. An empty host,
/// method, path or kind names none.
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
    putInt(u16, buf, w, r.service);
    const op = r.field_op orelse {
        putInt(u8, buf, w, 0);
        return;
    };
    putInt(u8, buf, w, @backingInt(op));
    putInt(u8, buf, w, r.field_key_len);
    put(buf, w, r.fieldKey());
    putInt(u8, buf, w, r.field_values_len);
    for (0..r.field_values_len) |i| {
        putInt(u8, buf, w, r.field_value_lens[i]);
        put(buf, w, r.fieldValue(i));
    }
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
    const service = try r.int(u16);
    const made = if (service == 0)
        Rule.init(action, id_text, host_text, method_text, path_text, reason_text)
    else if (host_text.len != 0)
        error.BadRule
    else
        Rule.initService(action, id_text, service, method_text, path_text, reason_text);
    const plain = made catch |err| switch (err) {
        error.BadRule => return error.BadField,
    };
    const tooled = plain.withTool(tool, kind_text) catch |err| switch (err) {
        error.BadRule => return error.BadField,
    };
    const op: FieldOp = switch (try r.int(u8)) {
        0 => return tooled,
        1 => .equals,
        2 => .prefix,
        3 => .suffix,
        else => return error.BadField,
    };
    const key = try r.take(try r.int(u8));
    const count = try r.int(u8);
    if (count == 0 or count > rule_field_values_max) return error.BadField;
    var values: [rule_field_values_max][]const u8 = undefined;
    for (values[0..count]) |*v| v.* = try r.take(try r.int(u8));
    return tooled.withField(op, key, values[0..count]) catch |err| switch (err) {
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

/// Decodes a lease. Checks magic, header length, and CRC-32 before checking the version so
/// torn or corrupted files fail with `Truncated`/`BadChecksum`, unsupported newer versions fail
/// with `VersionNewer`, and unsupported older versions fail with `BadVersion`.
pub fn decode(bytes: []const u8) DecodeError!Lease {
    if (bytes.len > encoded_max) return error.TooLong;
    if (bytes.len < 4) return error.Truncated;
    const body = bytes[0 .. bytes.len - 4];
    const sum = std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
    var r: Reader = .{ .bytes = body };
    if (!std.mem.eql(u8, try r.take(8), &magic)) return error.BadMagic;
    const lease_ver = try r.int(u16);
    if (std.hash.Crc32.hash(body) != sum) return error.BadChecksum;
    if (lease_ver > version) return error.VersionNewer;
    if (lease_ver < min_version_read) return error.BadVersion;
    const flags = try r.int(u16);
    if (flags > 3) return error.BadField;
    var l: Lease = .{ .lease_version = lease_ver, .computer = try r.int(u64) };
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
    const max_rules: u8 = if (lease_ver == 4) rules_max_v4 else rules_max;
    if (rule_count > max_rules) return error.BadField;
    for (0..rule_count) |_| {
        const rule = if (lease_ver == 4) try takeRuleV4(&r) else try takeRule(&r);
        // A rule given twice is a lease the engine never writes.
        if (l.policy.rules.has(&rule)) return error.BadField;
        l.policy.rules.add(rule) catch return error.BadField;
    }
    if (lease_ver >= 5) {
        const service_count = try r.int(u8);
        if (service_count > services_max) return error.BadField;
        for (0..service_count) |_| {
            const sv = try takeService(&r);
            // Two services on one port is a lease the engine never writes.
            if (l.policy.services.byPort(sv.port) != null) return error.BadField;
            l.policy.services.add(sv) catch return error.BadField;
        }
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
pub const WriteVersionError = WriteError || EncodeVersionError;
pub const ReadError = sys.OpenError || sys.ReadError || DecodeError;

/// Writes the lease into `dir` durably: once this returns, a power cut keeps it.
pub fn write(dir: [:0]const u8, l: *const Lease) WriteError!void {
    var buf: [encoded_max]u8 = undefined;
    try sys.writeFileAtomic(dir, file_name, encode(l, &buf));
}

/// Writes `l` into `dir` durably in lease format `target_version`.
pub fn writeForVersion(dir: [:0]const u8, l: *const Lease, target_version: u16) WriteVersionError!void {
    var buf: [encoded_max]u8 = undefined;
    const bytes = try encodeForVersion(l, &buf, target_version);
    try sys.writeFileAtomic(dir, file_name, bytes);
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

test "a version 1, 2 or 3 lease is refused, a newer version fails with VersionNewer after CRC, and bad read hosts are refused" {
    var l = try sampleLease();
    var buf: [encoded_max]u8 = undefined;
    var bytes = buf[0..encode(&l, &buf).len];
    // Versions below `min_version_read` are refused as `BadVersion` once their CRC passes.
    for ([_]u16{ 1, 2, 3 }) |old| {
        std.mem.writeInt(u16, bytes[8..10], old, .little);
        std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
        try testing.expectError(error.BadVersion, decode(bytes));
    }
    // A v5 body merely stamped with version 4 has the extra v5 service_count byte and fails as BadField.
    std.mem.writeInt(u16, bytes[8..10], 4, .little);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
    try testing.expectError(error.BadField, decode(bytes));
    // A future version with a valid CRC fails with VersionNewer; with a corrupt CRC it fails with BadChecksum.
    std.mem.writeInt(u16, bytes[8..10], 99, .little);
    try testing.expectError(error.BadChecksum, decode(bytes));
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
    try testing.expectError(error.VersionNewer, decode(bytes));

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
    // A service rule with a field at its longest takes more room than one that names a host.
    const value: [rule_field_max]u8 = @splat('v');
    const values: [rule_field_values_max][]const u8 = @splat(&value);
    for (0..rules_max) |k| {
        id[0] = 'a' + @as(u8, @intCast(k % 26));
        id[1] = 'a' + @as(u8, @intCast(k / 26));
        const plain = try Rule.initService(.hold, &id, 11434, &method, &path, &reason);
        try l.policy.rules.add(try plain.withField(.prefix, &value, &values));
    }
    var label: [service_name_max]u8 = @splat('s');
    for (0..services_max) |k| try l.policy.services.add(try Service.init(@intCast(5000 + k), k + 1, &label));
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

test "a service rule with its field, and the services granted, read back; a bad one is refused" {
    var l: Lease = .{ .computer = 3, .generation = 1, .run = true };
    l.policy = .{ .epoch = 9, .mode = .closed };
    const chat = try (try Rule.initService(.allow, "chat", 11434, "POST", "/api/chat", "")).withField(.prefix, "model", &.{ "llama3:", "qwen2.5:" });
    const pull = try Rule.initService(.deny, "no-pull", 11434, "POST", "/api/pull", "no pulls");
    try l.policy.rules.add(chat);
    try l.policy.rules.add(pull);
    try l.policy.services.add(try Service.init(11434, 7, "ollama"));
    var buf: [encoded_max]u8 = undefined;
    const back = try decode(encode(&l, &buf));
    try testing.expect(samePayload(&back.policy, &l.policy));
    try testing.expect(back.policy.rules.has(&chat) and back.policy.rules.has(&pull));
    try testing.expectEqual(@as(u64, 7), back.policy.services.byPort(11434).?.grant);
    try testing.expectEqualStrings("ollama", back.policy.services.byPort(11434).?.name());
    try testing.expectEqualStrings("qwen2.5:", back.policy.rules.slice()[0].fieldValue(1));
    // A service rule below 1024, one that names a tool, a field on a rule on the network, a field
    // with no value or with a value of a space, and a service on a port below 1024 or with a grant
    // id of 0, or a label in capitals.
    try testing.expectError(error.BadRule, Rule.initService(.allow, "x", 80, "", "", ""));
    try testing.expectError(error.BadRule, (try Rule.initService(.deny, "x", 11434, "", "", "")).withTool(.any, ""));
    try testing.expectError(error.BadRule, (try Rule.init(.allow, "x", "api.example.com", "", "", "")).withField(.equals, "model", &.{"a"}));
    try testing.expectError(error.BadRule, (try Rule.initService(.allow, "x", 11434, "", "", "")).withField(.equals, "model", &.{}));
    try testing.expectError(error.BadRule, (try Rule.initService(.allow, "x", 11434, "", "", "")).withField(.equals, "model", &.{"a b"}));
    try testing.expectError(error.BadService, Service.init(80, 1, "ollama"));
    try testing.expectError(error.BadService, Service.init(11434, 0, "ollama"));
    try testing.expectError(error.BadService, Service.init(11434, 1, "Ollama"));
    // Two services on one port is a lease the engine never writes.
    var two = l;
    two.policy.services.items[1] = two.policy.services.items[0];
    two.policy.services.items[1].grant = 8;
    two.policy.services.len = 2;
    try testing.expectError(error.BadField, decode(encode(&two, &buf)));
}

test "a grant removed, or granted again under another id, narrows a policy, and the narrowest holds only the grants both hold under one id" {
    var granted: Policy = .{ .epoch = 3, .mode = .closed };
    try granted.services.add(try Service.init(11434, 2, "ollama"));
    try granted.services.add(try Service.init(5000, 3, "web"));
    // Another grant added widens; none taken away.
    var wider = granted;
    wider.epoch = 4;
    try wider.services.add(try Service.init(6000, 4, "more"));
    try testing.expect(!granted.widerThan(&wider));
    try testing.expect(wider.widerThan(&granted));
    // A grant removed narrows.
    var removed: Policy = .{ .epoch = 4, .mode = .closed };
    try removed.services.add(try Service.init(5000, 3, "web"));
    try testing.expect(granted.widerThan(&removed));
    try testing.expect(!removed.widerThan(&granted));
    // The same port granted again, revoked in between: its id changed, and that narrows, though
    // the port is granted in both.
    var again: Policy = .{ .epoch = 6, .mode = .closed };
    try again.services.add(try Service.init(11434, 6, "ollama"));
    try again.services.add(try Service.init(5000, 3, "web"));
    try testing.expect(granted.widerThan(&again));
    try testing.expect(again.widerThan(&granted));
    try testing.expect(!samePayload(&granted, &again));
    // The narrowest holds the grant both hold under one id, and not the port granted under two;
    // a closed computer keeps its services.
    const both = narrowest(&granted, &again);
    try testing.expectEqual(@as(u8, 1), both.services.len);
    try testing.expectEqual(@as(u16, 5000), both.services.slice()[0].port);
    try testing.expect(!both.widerThan(&granted) and !both.widerThan(&again));
    try testing.expect(samePayload(&narrowest(&granted, &granted), &granted));
    // A grant's label alone changed: the same grant, and the same id.
    var relabelled: Policy = .{ .epoch = 3, .mode = .closed };
    try relabelled.services.add(try Service.init(11434, 2, "other"));
    try relabelled.services.add(try Service.init(5000, 3, "web"));
    try testing.expect(!granted.widerThan(&relabelled));
    try testing.expect(!samePayload(&granted, &relabelled));
}

test "the narrowest of two policies, one closed, keeps their service rules as it keeps any rule: a hold or a deny of either, an allow of both" {
    const chat = try (try Rule.initService(.allow, "allow-chat", 11434, "POST", "/api/chat", "")).withField(.prefix, "model", &.{"llama3.2:"});
    const tags = try Rule.initService(.allow, "allow-tags", 11434, "GET", "/api/tags", "");
    const pull = try Rule.initService(.deny, "deny-pull", 11434, "", "/api/pull", "no pulls");
    const show = try Rule.initService(.hold, "hold-show", 11434, "POST", "/api/show", "");
    for ([_]Mode{ .closed, .limited, .open }) |mode| {
        var a: Policy = .{ .epoch = 5, .mode = mode };
        try a.services.add(try Service.init(11434, 2, "ollama"));
        try a.rules.add(chat);
        try a.rules.add(tags);
        try a.rules.add(pull);
        var b: Policy = .{ .epoch = 5, .mode = .closed };
        try b.services.add(try Service.init(11434, 2, "ollama"));
        try b.rules.add(chat);
        try b.rules.add(show);
        for ([_][2]*const Policy{ .{ &a, &b }, .{ &b, &a } }) |pair| {
            const n = narrowest(pair[0], pair[1]);
            try testing.expectEqual(Mode.closed, n.mode);
            try testing.expect(n.services.holds(11434, 2));
            // The allow both have, and the deny and the hold that one has each; not the allow
            // only one has.
            try testing.expect(n.rules.has(&chat) and n.rules.has(&pull) and n.rules.has(&show));
            try testing.expect(!n.rules.has(&tags));
            try testing.expectEqual(@as(u8, 3), n.rules.len);
            try testing.expectEqual(@as(u8, 0), n.hosts.len + n.read_hosts.len);
        }
    }
}

test "a version 4 lease decodes with lease_version 4, encodes back to v4 for compatible policies, and refuses v5-only features with HelperUpgradeRequired" {
    var l = try sampleLease();
    l.policy.ask_unlisted = true;
    const req = try Rule.init(.hold, "charges", "api.example.com", "POST", "/v1/charges", "money moves");
    const tool = try (try Rule.init(.deny, "no-fetch", "api.example.com", "", "", "no fetch")).withTool(.versioned_prefix, "web_fetch_");
    try l.policy.rules.add(req);
    try l.policy.rules.add(tool);

    var buf4: [encoded_max]u8 = undefined;
    const bytes4 = try encodeForVersion(&l, &buf4, 4);
    try testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, bytes4[8..10], .little));
    // Version 4 omits the 1-byte service count and the 3-byte (service u16 + field_op u8) suffix on each rule.
    var buf5: [encoded_max]u8 = undefined;
    const bytes5 = encode(&l, &buf5);
    try testing.expectEqual(bytes5.len - 1 - 2 * 3, bytes4.len);

    const decoded = try decode(bytes4);
    try testing.expectEqual(@as(u16, 4), decoded.lease_version);
    try testing.expectEqual(l.computer, decoded.computer);
    try testing.expectEqual(l.generation, decoded.generation);
    try testing.expectEqual(l.run, decoded.run);
    try testing.expectEqual(l.effect, decoded.effect);
    try testing.expectEqual(l.fence_effect, decoded.fence_effect);
    try testing.expectEqual(l.disk, decoded.disk);
    try testing.expectEqual(l.policy.epoch, decoded.policy.epoch);
    try testing.expect(samePayload(&decoded.policy, &l.policy));
    try testing.expectEqual(@as(u8, 0), decoded.policy.services.len);
    try testing.expectEqual(@as(u8, 2), decoded.secret_count);
    try testing.expect(decoded.attaches(11) and decoded.attaches(12));

    // A granted service cannot be encoded into v4.
    var with_service = l;
    try with_service.policy.services.add(try Service.init(11434, 7, "ollama"));
    try testing.expect(!supportsPolicyVersion(&with_service.policy, 4));
    try testing.expectError(error.HelperUpgradeRequired, encodeForVersion(&with_service, &buf4, 4));

    // A service rule cannot be encoded into v4.
    var with_svc_rule = l;
    try with_svc_rule.policy.rules.add(try Rule.initService(.deny, "no-pull", 11434, "POST", "/api/pull", "no pulls"));
    try testing.expect(!supportsPolicyVersion(&with_svc_rule.policy, 4));
    try testing.expectError(error.HelperUpgradeRequired, encodeForVersion(&with_svc_rule, &buf4, 4));

    // More than rules_max_v4 rules cannot be encoded into v4.
    var many_rules: Lease = .{ .computer = 9, .generation = 1, .run = true };
    many_rules.policy = .{ .epoch = 2, .mode = .limited };
    var id_buf: [16]u8 = undefined;
    for (0..rules_max_v4 + 1) |k| {
        const rid = try std.fmt.bufPrint(&id_buf, "r-{d}", .{k});
        try many_rules.policy.rules.add(try Rule.init(.deny, rid, "a.example", "", "", ""));
    }
    try testing.expect(!supportsPolicyVersion(&many_rules.policy, 4));
    try testing.expectError(error.HelperUpgradeRequired, encodeForVersion(&many_rules, &buf4, 4));

    // Unsupported target versions return BadVersion.
    try testing.expectError(error.BadVersion, encodeForVersion(&l, &buf4, 3));
    try testing.expectError(error.BadVersion, encodeForVersion(&l, &buf4, 99));
}
