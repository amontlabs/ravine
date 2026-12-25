//! Ravine's resolver (`name-lookups`): every lookup a computer makes is answered here, on this
//! Mac's loopback, where the network stack sends it (`-dns-upstream`).
//!
//! - A closed computer looks nothing up: `REFUSED`, and nothing is sent anywhere.
//! - A limited computer looks up only the hosts on its lists. Any other name, a name inside
//!   (`.local`, a single label) and a reverse lookup is answered "no such name" here, and asked of
//!   no other server, so the name never leaves the Mac: it cannot carry data out.
//! - An open computer's lookups go to Ravine's upstream resolver, but for names inside and reverse
//!   lookups of addresses inside, answered "no such name" here: Ravine's resolver answers public
//!   names only, and the local network is never asked.
//!
//! Every answer that comes back is rewritten: `HTTPS` and `SVCB` records are left out, so no
//! program finds the keys that would hide its host's name in the handshake (Encrypted Client
//! Hello), and every address no connection may reach is left out (`device-out-of-reach`). Each
//! address kept is remembered with the name it answered (`ResolvedCache`): a limited computer's
//! connection is allowed only to an address Ravine gave for the host its handshake names.
//!
//! The boundary's own lookups, of the hosts it connects to, go the same way (`resolveHost`).
//! Every socket to the upstream resolver is bound to the default route (`egress.zig`).

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net.zig");
const egress = @import("egress.zig");
const policy = @import("policy.zig");
const placeholders = @import("placeholders.zig");
const c = std.c;

pub const Lookup = policy.Lookup;

pub const type_a: u16 = 1;
pub const type_ns: u16 = 2;
pub const type_cname: u16 = 5;
pub const type_soa: u16 = 6;
pub const type_ptr: u16 = 12;
pub const type_mx: u16 = 15;
pub const type_aaaa: u16 = 28;
pub const type_srv: u16 = 33;
pub const type_dname: u16 = 39;
pub const type_opt: u16 = 41;
pub const type_svcb: u16 = 64;
pub const type_https: u16 = 65;
pub const type_ixfr: u16 = 251;
pub const type_axfr: u16 = 252;
const class_in: u16 = 1;

pub const rcode_noerror: u4 = 0;
pub const rcode_formerr: u4 = 1;
pub const rcode_servfail: u4 = 2;
pub const rcode_nxdomain: u4 = 3;
pub const rcode_notimp: u4 = 4;
pub const rcode_refused: u4 = 5;

const flag_qr: u16 = 0x8000;
const flag_aa: u16 = 0x0400;
const flag_tc: u16 = 0x0200;
const flag_rd: u16 = 0x0100;
const flag_ra: u16 = 0x0080;

/// The largest message, over TCP.
pub const message_max = 65535;
/// What Ravine tells the upstream resolver it takes over UDP (the DNS flag day's size).
const edns_size: u16 = 1232;
/// The longest TTL an answer keeps: what the computer caches is never longer than what Ravine does.
const ttl_max: u32 = 3600;

/// Where Ravine's upstream resolver is, and how it is reached.
pub const Upstream = struct {
    /// A public resolver, reached by the default route. Which one the Mac's users should get is
    /// still to rule (`name-lookups`, audit notes: a proxy in fake-IP mode).
    address: net.Address = .{ .ip = net.ipv4(1, 1, 1, 1), .port = 53 },
    /// Tests only, to reach a resolver on loopback (`net.Dial`).
    dial: net.Dial = .{},
    /// How long one try waits for an answer.
    timeout_ms: i32 = 2000,
    /// How many times a query is sent over UDP before giving up.
    tries: u8 = 2,
    /// Ends every wait on the resolver when readable (`net.waitOr`): the server stops. -1 for none.
    cancel: net.Fd = -1,
    /// Ends the lookup as `cancel` does: the connection it is for was cut. -1 for none.
    cut: net.Fd = -1,

    /// How long one exchange may take in all: every try over UDP, then one over TCP.
    pub fn budgetMs(up: Upstream) i64 {
        return @as(i64, up.timeout_ms) * (@as(i64, up.tries) + 1);
    }

    /// This resolver with each wait cut so that a lookup of a host, both its address types with
    /// every try, ends within `ms` in all.
    pub fn within(up: Upstream, ms: u32) Upstream {
        var out = up;
        const per = @divTrunc(@as(i64, ms), 2 * (@as(i64, up.tries) + 1));
        out.timeout_ms = @intCast(@max(1, @min(per, @as(i64, up.timeout_ms))));
        return out;
    }
};

/// What Ravine said to one lookup, for the record.
pub const Outcome = enum { refused, not_found, empty, forwarded, failed, malformed, placeholder };

/// What the resolver tells whoever keeps the record.
pub const Facts = struct {
    ptr: *anyopaque,
    lookupFn: *const fn (ptr: *anyopaque, name: []const u8, qtype: u16, outcome: Outcome) void,
    /// A name a deny rule names, with the rule's id and reason and the version it is in.
    deniedFn: *const fn (ptr: *anyopaque, name: []const u8, qtype: u16, rule: []const u8, reason: []const u8, version: u64) void,
    /// The first lookup of a name: the earliest sign of a host seen for the first time.
    firstSeenFn: *const fn (ptr: *anyopaque, name: []const u8) void,
    /// A lookup that failed because the resolver could not be dialed, and why.
    /// Null uses the ordinary failed-lookup callback.
    notAskedFn: ?*const fn (ptr: *anyopaque, name: []const u8, qtype: u16, why: net.NotDialed) void = null,
};

/// The policy the resolver answers by: the one in force when each lookup is answered.
pub const Policy = struct {
    ptr: *anyopaque,
    /// The verdict and the rule it names come from one policy (`policy.lookupAndRule`).
    lookupFn: *const fn (ptr: *anyopaque, name: []const u8, text: *policy.RuleText) policy.LookupAndRule,
};

// ---- Names -----------------------------------------------------------------------------------

/// A name as text: lowercase, its labels joined by dots, without the last dot.
pub const Name = struct {
    buf: [254]u8 = undefined,
    len: u8 = 0,

    pub fn text(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

/// Reads the uncompressed name at `msg[at..]` into `out`, and returns where it ends. A label that
/// holds a dot, a space, a control byte or a byte past ASCII has no unambiguous text and is
/// refused, as is a compression pointer: a query's name is written whole.
fn readQueryName(msg: []const u8, at: usize, out: *Name) ?usize {
    var i = at;
    out.len = 0;
    while (true) {
        if (i >= msg.len) return null;
        const l = msg[i];
        i += 1;
        if (l == 0) return i;
        if (l > 63) return null;
        if (i + l > msg.len) return null;
        if (out.len != 0) {
            if (out.len + 1 > 253) return null;
            out.buf[out.len] = '.';
            out.len += 1;
        }
        if (@as(usize, out.len) + l > 253) return null;
        for (msg[i .. i + l]) |b| {
            if (b <= 0x20 or b >= 0x7f or b == '.') return null;
            out.buf[out.len] = std.ascii.toLower(b);
            out.len += 1;
        }
        i += l;
    }
}

/// Reads a name that may be compressed into its wire form, lowercase, in `out`. Returns where
/// the name ends in `msg` and how long the wire form is.
fn readWireName(msg: []const u8, at: usize, out: *[255]u8) ?struct { end: usize, len: usize } {
    var i = at;
    var n: usize = 0;
    var end: ?usize = null;
    while (true) {
        if (i >= msg.len) return null;
        const l = msg[i];
        if (l & 0xc0 == 0xc0) {
            if (i + 1 >= msg.len) return null;
            if (end == null) end = i + 2;
            const to = (@as(usize, l & 0x3f) << 8) | msg[i + 1];
            // A pointer goes back, so a name cannot point into itself for ever.
            if (to >= i) return null;
            i = to;
            continue;
        }
        if (l & 0xc0 != 0) return null;
        if (n + 1 + l > out.len) return null;
        out[n] = l;
        n += 1;
        i += 1;
        if (l == 0) return .{ .end = end orelse i, .len = n };
        if (i + l > msg.len) return null;
        for (msg[i .. i + l], 0..) |b, k| out[n + k] = std.ascii.toLower(b);
        n += l;
        i += l;
    }
}

/// `text` in wire form, lowercase, in `out`; null when it is no name.
fn wireOf(text: []const u8, out: *[255]u8) ?[]const u8 {
    const t = std.mem.trimEnd(u8, text, ".");
    if (t.len == 0 or t.len > 253) return null;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, t, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return null;
        out[n] = @intCast(label.len);
        n += 1;
        for (label) |b| {
            out[n] = std.ascii.toLower(b);
            n += 1;
        }
    }
    out[n] = 0;
    return out[0 .. n + 1];
}

/// Whether `name` is a reverse lookup Ravine answers itself: any whose address is one no
/// connection reaches, and any that names no single address. A reverse lookup of a home
/// address, sent on, is answered by the home router (`name-lookups`, audit notes).
pub fn isPrivateReverse(name: []const u8) bool {
    if (std.mem.endsWith(u8, name, ".in-addr.arpa") or std.mem.eql(u8, name, "in-addr.arpa")) {
        const head = if (name.len > "in-addr.arpa".len) name[0 .. name.len - ".in-addr.arpa".len] else return true;
        var octets: [4]u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, head, '.');
        while (it.next()) |label| {
            if (n == 4) return true;
            octets[3 - n] = std.fmt.parseInt(u8, label, 10) catch return true;
            n += 1;
        }
        if (n != 4) return true;
        return egress.isDeniedIp(.{ .ip = @bitCast(octets), .port = 0 });
    }
    if (std.mem.endsWith(u8, name, ".ip6.arpa") or std.mem.eql(u8, name, "ip6.arpa")) {
        const head = if (name.len > "ip6.arpa".len) name[0 .. name.len - ".ip6.arpa".len] else return true;
        var bytes: [16]u8 = @splat(0);
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, head, '.');
        while (it.next()) |label| {
            if (n == 32 or label.len != 1) return true;
            const d = std.fmt.charToDigit(label[0], 16) catch return true;
            const pos = 31 - n;
            bytes[pos / 2] |= if (pos % 2 == 0) d << 4 else d;
            n += 1;
        }
        if (n != 32) return true;
        return egress.isDeniedIp(.{ .ip6 = bytes, .port = 0 });
    }
    return false;
}

/// Whether `name` is written as an address in another notation (`127.1`, `0x7f000001`): its
/// last label starts with a digit, which no top-level domain does.
fn looksLikeAddress(name: []const u8) bool {
    const t = std.mem.trimEnd(u8, name, ".");
    const last = if (std.mem.findScalarLast(u8, t, '.')) |i| t[i + 1 ..] else t;
    return last.len == 0 or std.ascii.isDigit(last[0]);
}

fn isHostNameText(host: []const u8) bool {
    const t = std.mem.trimEnd(u8, host, ".");
    if (t.len == 0 or t.len > 253) return false;
    var label: usize = 0;
    for (t) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {
            label += 1;
            if (label > 63) return false;
        },
        '.' => {
            if (label == 0) return false;
            label = 0;
        },
        else => return false,
    };
    return label != 0;
}

// ---- Messages --------------------------------------------------------------------------------

/// A query, as read.
pub const Query = struct {
    id: u16,
    rd: bool,
    opcode: u4,
    name: Name = .{},
    qtype: u16 = 0,
    qclass: u16 = 0,
    /// The question as it came, its name's case kept: what the answer repeats.
    question: []const u8 = "",
    /// The question asked upstream, when it is not `question`: a limited computer's in its one
    /// form (`policy.Lookup.listed`).
    asked: []const u8 = "",
    /// What the computer takes over UDP: 512, or what its OPT record says.
    udp_size: u16 = 512,
    has_opt: bool = false,
    /// The header could be read, the question could not.
    malformed: bool = false,
};

fn askedOf(q: *const Query) []const u8 {
    return if (q.asked.len > 0) q.asked else q.question;
}

/// The types a limited computer's listed host is looked up by. Any other is answered empty here:
/// a type a program chooses is one more thing it could say to the servers on the way.
fn isStandardType(qtype: u16) bool {
    return switch (qtype) {
        type_a, type_ns, type_cname, type_soa, type_ptr, type_mx, 16, type_aaaa, type_srv, 257 => true,
        else => false,
    };
}

fn readU16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

fn writeU16(b: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, b[at..][0..2], v, .big);
}

/// Whether two questions are the same: the name in any case, the type and class exactly.
fn sameQuestion(a: []const u8, b: []const u8) bool {
    if (a.len != b.len or a.len < 5) return false;
    const n = a.len - 4;
    return std.ascii.eqlIgnoreCase(a[0..n], b[0..n]) and std.mem.eql(u8, a[n..], b[n..]);
}

/// Reads a query. Null when it is not even one to answer: shorter than a header, an answer, or
/// anything but one question alone. The network stack makes each of its queries of one question,
/// whatever a program sent it: any other message on the resolver's port is another program's of this
/// machine, or a web page's request, and neither is a lookup of the computer's.
pub fn parseQuery(msg: []const u8) ?Query {
    if (msg.len < 12) return null;
    const flags = readU16(msg, 2);
    if (flags & flag_qr != 0) return null;
    if (readU16(msg, 4) != 1 or readU16(msg, 6) != 0 or readU16(msg, 8) != 0) return null;
    var q: Query = .{ .id = readU16(msg, 0), .rd = flags & flag_rd != 0, .opcode = @intCast((flags >> 11) & 0xf) };
    const end = readQueryName(msg, 12, &q.name) orelse {
        q.malformed = true;
        return q;
    };
    if (end + 4 > msg.len) {
        q.malformed = true;
        return q;
    }
    q.qtype = readU16(msg, end);
    q.qclass = readU16(msg, end + 2);
    q.question = msg[12 .. end + 4];
    // An OPT record in the additional section says how large an answer over UDP may be.
    var at = end + 4;
    var ar = readU16(msg, 10);
    while (ar > 0) : (ar -= 1) {
        if (at + 11 > msg.len) break;
        if (msg[at] != 0) break;
        if (readU16(msg, at + 1) == type_opt) {
            q.has_opt = true;
            q.udp_size = std.math.clamp(readU16(msg, at + 3), 512, 4096);
        }
        at += 11 + readU16(msg, at + 9);
    }
    return q;
}

/// Writes an answer Ravine gives itself, with no record: `rcode`, and the question as asked.
fn local(q: *const Query, rcode: u4, out: []u8) []const u8 {
    var flags: u16 = flag_qr | flag_ra | @as(u16, q.opcode) << 11 | rcode;
    if (q.rd) flags |= flag_rd;
    writeU16(out, 0, q.id);
    writeU16(out, 2, flags);
    const has_question = !q.malformed and q.question.len > 0;
    writeU16(out, 4, if (has_question) 1 else 0);
    writeU16(out, 6, 0);
    writeU16(out, 8, 0);
    writeU16(out, 10, 0);
    var n: usize = 12;
    if (has_question) {
        @memcpy(out[12..][0..q.question.len], q.question);
        n += q.question.len;
        if (q.has_opt) {
            n += writeOpt(out[n..]);
            writeU16(out, 10, 1);
        }
    }
    return out[0..n];
}

/// How long a computer keeps a placeholder: a minute, so that a name you allowed is looked up
/// again soon and reaches its real address.
pub const placeholder_ttl_s: u32 = 60;

/// A local answer of one address record, `ip`, to the question of `q`.
fn localA(q: *const Query, ip: u32, out: []u8) []const u8 {
    var n = local(q, rcode_noerror, out).len;
    // The answer goes before any OPT record, which is the last thing `local` wrote.
    if (q.has_opt) n -= opt_len;
    writeU16(out, 6, 1);
    out[n] = 0xc0;
    out[n + 1] = 12;
    writeU16(out, n + 2, type_a);
    writeU16(out, n + 4, class_in);
    std.mem.writeInt(u32, out[n + 6 ..][0..4], placeholder_ttl_s, .big);
    writeU16(out, n + 10, 4);
    std.mem.writeInt(u32, out[n + 12 ..][0..4], ip, .big);
    n += 16;
    if (q.has_opt) n += writeOpt(out[n..]);
    return out[0..n];
}

const opt_len = 11;

/// An OPT record with no option: Ravine passes none of the computer's on, and none back.
fn writeOpt(out: []u8) usize {
    out[0] = 0;
    writeU16(out, 1, type_opt);
    writeU16(out, 3, edns_size);
    @memset(out[5..9], 0);
    writeU16(out, 9, 0);
    return opt_len;
}

/// The query Ravine asks upstream: its own id, recursion desired, the question as the computer
/// asked it, and an OPT record of its own.
fn upstreamQuery(id: u16, question: []const u8, out: []u8) []const u8 {
    writeU16(out, 0, id);
    writeU16(out, 2, flag_rd);
    writeU16(out, 4, 1);
    writeU16(out, 6, 0);
    writeU16(out, 8, 0);
    writeU16(out, 10, 1);
    @memcpy(out[12..][0..question.len], question);
    const n = 12 + question.len;
    return out[0 .. n + writeOpt(out[n..])];
}

/// An address an answer gave, and for how long.
pub const Found = struct { address: net.Address, ttl: u32 };

/// What a rewrite kept of an answer.
pub const Rewritten = struct {
    bytes: []const u8,
    rcode: u4,
    found: [32]Found = undefined,
    found_len: usize = 0,
    /// Addresses left out because no connection may reach them.
    denied: usize = 0,
};

pub const RewriteError = error{ Malformed, Mismatch, TooLong };

/// Rewrites the upstream answer `msg`, asked under `upstream_id`, to the query `q`, into `out`:
/// - the answer section keeps only the records of the name asked and the names it is an alias
///   of (CNAME), with no `HTTPS` or `SVCB` record and no address no connection reaches, nor any
///   address when the answer is an error;
/// - the authority section keeps only its SOA, for the time a "no such name" is remembered;
/// - the additional section keeps nothing but Ravine's own OPT record, if the computer sent one.
/// Every name is written uncompressed, and every TTL at most `ttl_max`.
pub fn rewrite(q: *const Query, upstream_id: u16, msg: []const u8, out: []u8) RewriteError!Rewritten {
    if (msg.len < 12) return error.Malformed;
    if (readU16(msg, 0) != upstream_id) return error.Mismatch;
    const flags = readU16(msg, 2);
    if (flags & flag_qr == 0) return error.Mismatch;
    if (readU16(msg, 4) != 1) return error.Mismatch;
    const asked = askedOf(q);
    if (12 + asked.len > msg.len) return error.Mismatch;
    if (!sameQuestion(msg[12..][0..asked.len], asked)) return error.Mismatch;
    const rcode: u4 = @intCast(flags & 0xf);
    var r: Rewritten = .{ .bytes = &.{}, .rcode = rcode };

    var w: Writer = .{ .out = out };
    w.int16(q.id);
    var oflags: u16 = flag_qr | flag_ra | rcode | (flags & flag_aa);
    if (q.rd) oflags |= flag_rd;
    w.int16(oflags);
    w.int16(1);
    const counts_at = w.n;
    w.int16(0);
    w.int16(0);
    w.int16(0);
    w.bytes(q.question);

    // The names the answer may be about: the one asked, and each it is an alias of.
    var chain: [16][255]u8 = undefined;
    var chain_len: [16]usize = undefined;
    var chains: usize = 1;
    const qwire = wireOf(q.name.text(), &chain[0]) orelse return error.Malformed;
    chain_len[0] = qwire.len;

    var at = 12 + asked.len;
    var kept = [2]u16{ 0, 0 };
    const counts = [2]u16{ readU16(msg, 6), readU16(msg, 8) };
    for (counts, 0..) |count, section| {
        for (0..count) |_| {
            var owner: [255]u8 = undefined;
            const o = readWireName(msg, at, &owner) orelse return error.Malformed;
            at = o.end;
            if (at + 10 > msg.len) return error.Malformed;
            const rtype = readU16(msg, at);
            const rclass = readU16(msg, at + 2);
            const ttl = @min(std.mem.readInt(u32, msg[at + 4 ..][0..4], .big), ttl_max);
            const rdlen = readU16(msg, at + 8);
            const rdata_at = at + 10;
            if (rdata_at + rdlen > msg.len) return error.Malformed;
            at = rdata_at + rdlen;
            if (section == 1) {
                // Only the SOA of a "no such name" or of an empty answer.
                if (rtype != type_soa) continue;
                try w.record(owner[0..o.len], rtype, rclass, ttl, msg, rdata_at, rdlen);
                kept[1] += 1;
                continue;
            }
            if (rtype == type_https or rtype == type_svcb) continue;
            var in_chain = false;
            for (0..chains) |k| {
                if (std.mem.eql(u8, chain[k][0..chain_len[k]], owner[0..o.len])) in_chain = true;
            }
            if (!in_chain) continue;
            switch (rtype) {
                type_a, type_aaaa => {
                    const a: net.Address = if (rtype == type_a) a: {
                        if (rdlen != 4) return error.Malformed;
                        break :a .{ .ip = @bitCast(msg[rdata_at..][0..4].*), .port = 0 };
                    } else a: {
                        if (rdlen != 16) return error.Malformed;
                        break :a .{ .ip6 = msg[rdata_at..][0..16].*, .port = 0 };
                    };
                    // An answer that says it failed, or that there is no such name, gives none.
                    if (rcode != rcode_noerror) continue;
                    if (egress.isDeniedIp(a)) {
                        r.denied += 1;
                        continue;
                    }
                    // No more addresses than Ravine remembers: each one the computer gets, it may
                    // connect to.
                    if (r.found_len == r.found.len) continue;
                    r.found[r.found_len] = .{ .address = a, .ttl = ttl };
                    r.found_len += 1;
                },
                type_cname => if (chains < chain.len) {
                    const t = readWireName(msg, rdata_at, &chain[chains]) orelse return error.Malformed;
                    chain_len[chains] = t.len;
                    chains += 1;
                },
                else => {},
            }
            try w.record(owner[0..o.len], rtype, rclass, ttl, msg, rdata_at, rdlen);
            kept[0] += 1;
        }
    }
    if (q.has_opt) {
        if (w.n + 11 > w.out.len) return error.TooLong;
        w.n += writeOpt(w.out[w.n..]);
    }
    if (w.failed) return error.TooLong;
    writeU16(out, counts_at, kept[0]);
    writeU16(out, counts_at + 2, kept[1]);
    writeU16(out, counts_at + 4, if (q.has_opt) 1 else 0);
    r.bytes = out[0..w.n];
    return r;
}

/// Writes a message into a buffer; `failed` once it would not fit.
const Writer = struct {
    out: []u8,
    n: usize = 0,
    failed: bool = false,

    fn bytes(w: *Writer, b: []const u8) void {
        if (w.failed or w.n + b.len > w.out.len) {
            w.failed = true;
            return;
        }
        @memcpy(w.out[w.n..][0..b.len], b);
        w.n += b.len;
    }

    fn int16(w: *Writer, v: u16) void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .big);
        w.bytes(&b);
    }

    fn int32(w: *Writer, v: u32) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .big);
        w.bytes(&b);
    }

    fn name(w: *Writer, msg: []const u8, at: usize) RewriteError!usize {
        var buf: [255]u8 = undefined;
        const n = readWireName(msg, at, &buf) orelse return error.Malformed;
        w.bytes(buf[0..n.len]);
        return n.end;
    }

    /// One record, every name in its data written whole: a name compressed against a record
    /// left out would point at nothing.
    fn record(w: *Writer, owner: []const u8, rtype: u16, rclass: u16, ttl: u32, msg: []const u8, rdata_at: usize, rdlen: u16) RewriteError!void {
        w.bytes(owner);
        w.int16(rtype);
        w.int16(rclass);
        w.int32(ttl);
        const len_at = w.n;
        w.int16(0);
        const start = w.n;
        const end = rdata_at + rdlen;
        // Every name read must end inside the record's data.
        const rdata = msg[0..end];
        var at = rdata_at;
        switch (rtype) {
            type_cname, type_ns, type_ptr, type_dname => at = try w.name(rdata, at),
            type_mx => {
                if (rdlen < 3) return error.Malformed;
                w.bytes(msg[at..][0..2]);
                at = try w.name(rdata, at + 2);
            },
            type_srv => {
                if (rdlen < 7) return error.Malformed;
                w.bytes(msg[at..][0..6]);
                at = try w.name(rdata, at + 6);
            },
            type_soa => {
                at = try w.name(rdata, at);
                at = try w.name(rdata, at);
                if (at + 20 > end) return error.Malformed;
                w.bytes(msg[at..][0..20]);
                at += 20;
            },
            else => {
                w.bytes(msg[at..end]);
                at = end;
            },
        }
        if (at != end) return error.Malformed;
        if (w.failed) return;
        const len = w.n - start;
        if (len > 0xffff) return error.TooLong;
        writeU16(w.out, len_at, @intCast(len));
    }
};

// ---- What Ravine resolved ----------------------------------------------------------------------

/// The addresses Ravine's answers gave, each with the name it answered, for as long as a computer
/// may still connect to it: a limited computer reaches only an address Ravine gave for the host
/// its handshake names. Bounded: past its size an entry that has ended makes room, else the one
/// given longest ago, never one just given. Times are on the monotonic clock.
pub const ResolvedCache = struct {
    mutex: c.pthread_mutex_t = .{},
    entries: [capacity]Entry = undefined,
    /// Open-addressed hash index into `entries`: `entry_index + 1`, or 0 for empty.
    index: [index_cap]u16 = @splat(0),
    len: usize = 0,
    /// Counts every address given, so that the one given longest ago is always one entry, even
    /// among several given in the same millisecond.
    given: u64 = 0,

    pub const capacity = 4096;
    const index_cap = capacity * 2;
    const index_mask = index_cap - 1;
    /// However short a TTL, an address stays this long: a program connects just after it looks up.
    pub const min_keep_s: u32 = 60;
    /// And this much longer than its TTL, for a connection opened as the TTL ends.
    pub const grace_s: u32 = 60;

    const Entry = struct {
        ip: [16]u8,
        host: [253]u8,
        host_len: u8,
        given_seq: u64,
        expires_ms: i64,

        fn hostText(e: *const Entry) []const u8 {
            return e.host[0..e.host_len];
        }
    };

    fn key(a: net.Address) [16]u8 {
        return egress.as16(a);
    }

    fn hashEntry(ip: *const [16]u8, lower_host: []const u8) usize {
        var h = std.hash.Wyhash.init(0x5110ca5e);
        h.update(ip);
        h.update(lower_host);
        return @intCast(h.final() & index_mask);
    }

    fn findSlot(self: *const ResolvedCache, ip: *const [16]u8, lower_host: []const u8) ?usize {
        var slot = hashEntry(ip, lower_host);
        while (self.index[slot] != 0) : (slot = (slot + 1) & index_mask) {
            const e = &self.entries[self.index[slot] - 1];
            if (std.mem.eql(u8, &e.ip, ip) and std.mem.eql(u8, e.hostText(), lower_host)) return slot;
        }
        return null;
    }

    fn indexInsert(self: *ResolvedCache, idx: usize) void {
        const e = &self.entries[idx];
        var slot = hashEntry(&e.ip, e.hostText());
        while (self.index[slot] != 0) slot = (slot + 1) & index_mask;
        self.index[slot] = @intCast(idx + 1);
    }

    fn indexRemove(self: *ResolvedCache, idx: usize) void {
        const e = &self.entries[idx];
        const val: u16 = @intCast(idx + 1);
        var slot = hashEntry(&e.ip, e.hostText());
        while (self.index[slot] != 0) : (slot = (slot + 1) & index_mask) {
            if (self.index[slot] == val) {
                var hole = slot;
                var cur = (hole + 1) & index_mask;
                while (self.index[cur] != 0) : (cur = (cur + 1) & index_mask) {
                    const ce = &self.entries[self.index[cur] - 1];
                    const home_s = hashEntry(&ce.ip, ce.hostText());
                    if (((hole -% home_s) & index_mask) < ((cur -% home_s) & index_mask)) {
                        self.index[hole] = self.index[cur];
                        hole = cur;
                    }
                }
                self.index[hole] = 0;
                return;
            }
        }
    }

    /// Remembers that `a` answered `host` for `ttl_s` seconds.
    pub fn put(self: *ResolvedCache, a: net.Address, host: []const u8, ttl_s: u32) void {
        if (host.len == 0 or host.len > 253) return;
        const ip = key(a);
        var lower_buf: [253]u8 = undefined;
        const lower = std.ascii.lowerString(lower_buf[0..host.len], host);
        const now = net.monotonicMs();
        const expires = now + @as(i64, @max(ttl_s, min_keep_s) + grace_s) * 1000;
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.findSlot(&ip, lower)) |slot| {
            const e = &self.entries[self.index[slot] - 1];
            e.expires_ms = @max(e.expires_ms, expires);
            self.given += 1;
            e.given_seq = self.given;
            return;
        }
        const i: usize = if (self.len < capacity) blk: {
            self.len += 1;
            break :blk self.len - 1;
        } else blk: {
            var ended: ?usize = null;
            var oldest: usize = 0;
            for (self.entries[0..self.len], 0..) |*e, k| {
                if (ended == null and e.expires_ms <= now) {
                    ended = k;
                    break;
                }
                if (e.given_seq < self.entries[oldest].given_seq) oldest = k;
            }
            const evict = ended orelse oldest;
            self.indexRemove(evict);
            break :blk evict;
        };
        const e = &self.entries[i];
        e.ip = ip;
        @memcpy(e.host[0..lower.len], lower);
        e.host_len = @intCast(lower.len);
        self.given += 1;
        e.given_seq = self.given;
        e.expires_ms = expires;
        self.indexInsert(i);
    }

    /// Whether Ravine gave `a` as an address of `host`, and it may still be connected to.
    pub fn allows(self: *ResolvedCache, a: net.Address, host: []const u8) bool {
        if (host.len == 0 or host.len > 253) return false;
        const ip = key(a);
        var lower_buf: [253]u8 = undefined;
        const lower = std.ascii.lowerString(lower_buf[0..host.len], host);
        const now = net.monotonicMs();
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const slot = self.findSlot(&ip, lower) orelse return false;
        return self.entries[self.index[slot] - 1].expires_ms > now;
    }
};

// ---- Asking upstream -------------------------------------------------------------------------

pub const ExchangeError = error{
    Unreachable,
    Malformed,
    /// Nothing was sent: the default route leaves by a tunnel, or there is none.
    TunnelDefault,
    NoRoute,
};

/// Why the resolver could not be dialed.
fn undialed(err: net.DialError) ExchangeError {
    return switch (err) {
        error.TunnelDefault => error.TunnelDefault,
        error.NoRoute => error.NoRoute,
        error.Denied, error.Closed, error.TimedOut => error.Unreachable,
    };
}

/// The route error that prevented an attempt to reach the resolver.
fn notDialed(err: ExchangeError) ?net.NotDialed {
    return switch (err) {
        error.TunnelDefault => .tunnel_default,
        error.NoRoute => .no_route,
        error.Unreachable, error.Malformed => null,
    };
}

/// Asks `up` the question of `q`, and rewrites its answer into `out`. Over UDP first, `tries`
/// times; over TCP when the answer was cut, or when `tcp` says the computer asked over TCP.
pub fn exchange(up: Upstream, q: *const Query, tcp: bool, out: []u8) ExchangeError!Rewritten {
    return exchangeBy(up, q, tcp, out, net.monotonicMs() + up.budgetMs());
}

/// `exchange`, every step of it by one `deadline` on the monotonic clock: the route, the
/// connection, each write and each read share it, and bytes that trickle in never extend it.
pub fn exchangeBy(up: Upstream, q: *const Query, tcp: bool, out: []u8, deadline: i64) ExchangeError!Rewritten {
    // Its time may have run out while it waited for its turn: it asks nothing then.
    _ = net.leftMs(deadline) catch return error.Unreachable;
    var id_bytes: [2]u8 = undefined;
    net.entropy(&id_bytes);
    const id = std.mem.readInt(u16, &id_bytes, .big);
    var query_buf: [12 + 260 + 11]u8 = undefined;
    const query = upstreamQuery(id, askedOf(q), &query_buf);
    var answer_buf: [message_max]u8 = undefined;
    if (!tcp) {
        const answer = try askUdp(up, id, q, query, &answer_buf, deadline);
        if (readU16(answer, 2) & flag_tc == 0) return rewrite(q, id, answer, out) catch error.Malformed;
    }
    const answer = try askTcp(up, query, &answer_buf, deadline);
    // The resolver names the length itself: it may be less than a header.
    if (answer.len < 12) return error.Malformed;
    // Cut over TCP as well: what it holds is not the whole answer, and none of it is given.
    if (readU16(answer, 2) & flag_tc != 0) return error.Malformed;
    return rewrite(q, id, answer, out) catch error.Malformed;
}

fn askUdp(up: Upstream, id: u16, q: *const Query, query: []const u8, buf: []u8, deadline: i64) ExchangeError![]const u8 {
    const fd = net.udpSocket(up.address, up.dial) catch |err| return undialed(err);
    defer net.close(fd);
    var tries: u8 = 0;
    while (tries < up.tries) : (tries += 1) {
        net.sendTo(fd, query, up.address) catch return error.Unreachable;
        const try_deadline = @min(net.monotonicMs() + up.timeout_ms, deadline);
        while (true) {
            const left = net.leftMs(try_deadline) catch break;
            const got = net.recvFromEither(fd, buf, left, up.cancel, up.cut) catch |err| switch (err) {
                error.TimedOut => break,
                error.Closed => return error.Unreachable,
            };
            // Only the resolver asked, with the id and the question asked: anything else is a
            // guess at them, and is dropped.
            if (!sameAddress(got.from, up.address)) continue;
            const answer = buf[0..got.n];
            const asked = askedOf(q);
            if (answer.len < 12 + asked.len or readU16(answer, 0) != id) continue;
            if (!sameQuestion(answer[12..][0..asked.len], asked)) continue;
            return answer;
        }
        if (net.monotonicMs() >= deadline) break;
    }
    return error.Unreachable;
}

fn askTcp(up: Upstream, query: []const u8, buf: []u8, deadline: i64) ExchangeError![]const u8 {
    // A lookup whose connection was cut asks nothing more.
    if (readableNow(up.cut)) return error.Unreachable;
    var dial = up.dial;
    dial.cancel = up.cancel;
    dial.also = up.cut;
    const fd = net.connectTcpWith(up.address, net.leftMs(deadline) catch return error.Unreachable, dial) catch |err| return undialed(err);
    var s: net.Stream = .{ .fd = fd, .cancel = up.cancel, .also = up.cut };
    defer s.end(false);
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(query.len), .big);
    s.writeAll(&len_buf, net.leftMs(deadline) catch return error.Unreachable) catch return error.Unreachable;
    s.writeAll(query, net.leftMs(deadline) catch return error.Unreachable) catch return error.Unreachable;
    readFull(&s, &len_buf, deadline) catch return error.Unreachable;
    const len = std.mem.readInt(u16, &len_buf, .big);
    if (len > buf.len) return error.Malformed;
    readFull(&s, buf[0..len], deadline) catch return error.Unreachable;
    return buf[0..len];
}

/// Whether `fd` is readable now: the wake end of a cut connection is. False for -1.
fn readableNow(fd: net.Fd) bool {
    if (fd < 0) return false;
    var p = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    return c.poll(&p, 1, 0) > 0;
}

/// Fills `buf` by `deadline`, on the monotonic clock, however the bytes come.
fn readFull(s: *net.Stream, buf: []u8, deadline: i64) net.Error!void {
    var got: usize = 0;
    while (got < buf.len) {
        const n = try s.read(buf[got..], try net.leftMs(deadline));
        if (n == 0) return error.Closed;
        got += n;
    }
}

fn sameAddress(a: net.Address, b: net.Address) bool {
    if (a.port != b.port) return false;
    return std.mem.eql(u8, &ResolvedCache.key(a), &ResolvedCache.key(b));
}

// ---- Answering a computer --------------------------------------------------------------------

/// What the resolver works with.
pub const Resolver = struct {
    policy: Policy,
    upstream: Upstream = .{},
    cache: *ResolvedCache,
    /// Where a limited computer that asks on unlisted hosts gets its placeholder addresses.
    placeholders: ?*placeholders.Placeholders = null,
    facts: ?Facts = null,
    /// The names looked up so far, by a hash, for `first-seen-host`. Cleared when nearly full: a
    /// host may then be told again, never missed.
    seen: [seen_max]u64 = @splat(0),
    seen_len: usize = 0,
    seen_mutex: c.pthread_mutex_t = .{},

    const seen_max = 4096;

    fn fact(r: *Resolver, name: []const u8, qtype: u16, outcome: Outcome) void {
        const f = r.facts orelse return;
        f.lookupFn(f.ptr, name, qtype, outcome);
    }

    fn notAsked(r: *Resolver, name: []const u8, qtype: u16, why: net.NotDialed) void {
        const f = r.facts orelse return;
        const tell = f.notAskedFn orelse return r.fact(name, qtype, .failed);
        tell(f.ptr, name, qtype, why);
    }

    fn firstSeen(r: *Resolver, name: []const u8) void {
        const f = r.facts orelse return;
        const h = std.hash.Wyhash.hash(0x51105eed, name) | 1;
        _ = c.pthread_mutex_lock(&r.seen_mutex);
        if (r.seen_len >= seen_max * 3 / 4) {
            r.seen = @splat(0);
            r.seen_len = 0;
        }
        var slot = h % seen_max;
        const fresh = while (true) : (slot = (slot + 1) % seen_max) {
            if (r.seen[slot] == h) break false;
            if (r.seen[slot] == 0) {
                r.seen[slot] = h;
                r.seen_len += 1;
                break true;
            }
        };
        _ = c.pthread_mutex_unlock(&r.seen_mutex);
        if (fresh) f.firstSeenFn(f.ptr, name);
    }

    /// The answer to the query `msg`, in `out`, which holds `message_max` bytes; null when it is
    /// not one to answer.
    pub fn answer(r: *Resolver, msg: []const u8, tcp: bool, out: []u8) ?[]const u8 {
        return r.answerBy(msg, tcp, out, net.monotonicMs() + r.upstream.budgetMs(), r.upstream.cancel);
    }

    /// What the policy and the query itself say, before anything is asked upstream.
    const Local = union(enum) {
        /// Not a query to answer.
        drop,
        answered: []const u8,
        /// To ask upstream. `canonical` is the question to ask in place of the computer's own;
        /// empty when its own goes as it came.
        upstream: struct { q: Query, canonical: [255 + 4]u8, canonical_len: usize },
    };

    /// Records `outcome` and answers `q` with `rcode` and no record.
    fn answered(r: *Resolver, q: *const Query, outcome: Outcome, rcode: u4, out: []u8) Local {
        r.fact(q.name.text(), q.qtype, outcome);
        return .{ .answered = local(q, rcode, out) };
    }

    /// Answers `msg` by the policy in force when that takes no other server.
    fn answerLocal(r: *Resolver, msg: []const u8, out: []u8) Local {
        const q = parseQuery(msg) orelse return .drop;
        if (q.malformed) {
            r.fact("", 0, .malformed);
            return .{ .answered = local(&q, rcode_formerr, out) };
        }
        const name = q.name.text();
        if (q.opcode != 0) return r.answered(&q, .refused, rcode_notimp, out);
        var rule_text: policy.RuleText = undefined;
        const looked = r.policy.lookupFn(r.policy.ptr, name, &rule_text);
        switch (looked.how) {
            // A closed computer looks nothing up, a name inside or not.
            .refuse => return r.answered(&q, .refused, rcode_refused, out),
            // A host a deny rule names: no such name, and the record says which rule.
            .denied => {
                if (r.facts) |f| f.deniedFn(f.ptr, name, q.qtype, looked.rule, rule_text.reasonText(), looked.version);
                return .{ .answered = local(&q, rcode_nxdomain, out) };
            },
            .not_found, .forward, .listed, .placeholder => {},
        }
        if (q.qclass != class_in or q.qtype == type_axfr or q.qtype == type_ixfr) return r.answered(&q, .refused, rcode_refused, out);
        // Names inside, and reverse lookups of addresses inside, are answered here in every mode.
        if (name.len == 0 or policy.namesInside(name) or isPrivateReverse(name)) return r.answered(&q, .not_found, rcode_nxdomain, out);
        const listed = switch (looked.how) {
            .listed => true,
            .forward => false,
            // In a limited computer, every name not on its lists is answered here too.
            .placeholder => return r.answerPlaceholder(&q, out),
            .refuse, .denied, .not_found => return r.answered(&q, .not_found, rcode_nxdomain, out),
        };
        // The keys that would hide the host's name in the handshake: never given.
        if (q.qtype == type_https or q.qtype == type_svcb) return r.answered(&q, .empty, rcode_noerror, out);
        var ask: Local = .{ .upstream = .{ .q = q, .canonical = undefined, .canonical_len = 0 } };
        // A limited computer's host is asked in one form: its name lowercase, a standard type.
        if (listed) {
            if (!isStandardType(q.qtype)) return r.answered(&q, .empty, rcode_noerror, out);
            const question = &ask.upstream.canonical;
            const w = wireOf(name, question[0..255]) orelse return .{ .answered = local(&q, rcode_formerr, out) };
            writeU16(question, w.len, q.qtype);
            writeU16(question, w.len + 2, q.qclass);
            ask.upstream.canonical_len = w.len + 4;
        }
        return ask;
    }

    /// A name not on the lists of a limited computer that asks on unlisted hosts: a placeholder
    /// of Ravine's own, and nothing asked of any other server.
    fn answerPlaceholder(r: *Resolver, q: *const Query, out: []u8) Local {
        const name = q.name.text();
        // A reverse name stands for no host a program connects to by name.
        const table = if (std.ascii.endsWithIgnoreCase(name, ".arpa")) null else r.placeholders;
        const t = table orelse return r.answered(q, .not_found, rcode_nxdomain, out);
        if (q.qtype != type_a) return r.answered(q, .empty, rcode_noerror, out);
        const ip = t.give(name) orelse return r.answered(q, .not_found, rcode_nxdomain, out);
        r.firstSeen(name);
        r.fact(name, q.qtype, .placeholder);
        return .{ .answered = localA(q, ip, out) };
    }

    fn answerUpstream(r: *Resolver, q_in: *const Query, canonical: []const u8, tcp: bool, out: []u8, deadline: i64, cancel: net.Fd) []const u8 {
        var q = q_in.*;
        if (canonical.len > 0) q.asked = canonical;
        const name = q.name.text();
        r.firstSeen(name);
        var up = r.upstream;
        up.cancel = cancel;
        const got = exchangeBy(up, &q, tcp, out, deadline) catch |err| {
            if (notDialed(err)) |why| r.notAsked(name, q.qtype, why) else r.fact(name, q.qtype, .failed);
            return local(&q, rcode_servfail, out);
        };
        r.fact(name, q.qtype, .forwarded);
        // Too large for the computer over UDP: cut, and it asks again over TCP. None of its
        // addresses reached the computer, so none is remembered.
        if (!tcp and got.bytes.len > q.udp_size) {
            const cut = local(&q, got.rcode, out);
            writeU16(out, 2, readU16(cut, 2) | flag_tc);
            return cut;
        }
        // Remembered only once the answer that carries them is the one given.
        for (got.found[0..got.found_len]) |f| r.cache.put(f.address, name, f.ttl);
        return got.bytes;
    }

    /// `answer`, by `deadline` on the monotonic clock, its waits on the upstream ended as soon
    /// as `cancel` is readable.
    pub fn answerBy(r: *Resolver, msg: []const u8, tcp: bool, out: []u8, deadline: i64, cancel: net.Fd) ?[]const u8 {
        return switch (r.answerLocal(msg, out)) {
            .drop => null,
            .answered => |reply| reply,
            .upstream => |u| r.answerUpstream(&u.q, u.canonical[0..u.canonical_len], tcp, out, deadline, cancel),
        };
    }
};

/// Looks `host` up for a connection the boundary opens itself, through Ravine's upstream resolver,
/// IPv4 then IPv6, and returns the first address a connection may reach. A name written as an
/// address, a name inside and a reverse name are never asked. Nothing is remembered: what a
/// computer may connect to is only what Ravine answered it (`ResolvedCache`). `no_answer` when the
/// resolver could not be reached or answered with an error, apart from a name that has no address.
pub fn resolveHost(up: Upstream, host: []const u8, port: u16) net.Resolved {
    if (!isHostNameText(host) or looksLikeAddress(host) or policy.namesInside(host) or isPrivateReverse(host)) return .not_found;
    var refused = false;
    var failed = false;
    var not_dialed: ?net.NotDialed = null;
    var wire: [255]u8 = undefined;
    const w = wireOf(host, &wire) orelse return .not_found;
    for ([_]u16{ type_a, type_aaaa }) |qtype| {
        var q: Query = .{ .id = 0, .rd = true, .opcode = 0, .qtype = qtype, .qclass = class_in };
        var question: [255 + 4]u8 = undefined;
        @memcpy(question[0..w.len], w);
        writeU16(&question, w.len, qtype);
        writeU16(&question, w.len + 2, class_in);
        q.question = question[0 .. w.len + 4];
        const trimmed = std.mem.trimEnd(u8, host, ".");
        q.name.len = @intCast(trimmed.len);
        _ = std.ascii.lowerString(q.name.buf[0..trimmed.len], trimmed);
        var buf: [message_max]u8 = undefined;
        const got = exchange(up, &q, false, &buf) catch |err| {
            failed = true;
            if (notDialed(err)) |why| not_dialed = why;
            continue;
        };
        if (got.found_len > 0) {
            var a = got.found[0].address;
            a.port = port;
            return .{ .found = a };
        }
        if (got.denied > 0) refused = true;
        // An answer that is an error says nothing of the name.
        if (got.rcode != rcode_noerror and got.rcode != rcode_nxdomain) failed = true;
    }
    if (refused) return .refused;
    if (not_dialed) |why| return .{ .not_dialed = why };
    if (failed) return .no_answer;
    return .not_found;
}

// ---- The server on loopback ------------------------------------------------------------------

const Pair = struct { udp: net.Fd, tcp: net.Fd, port: u16 };

/// Binds TCP and UDP on `127.0.0.1` on the same ephemeral port. TCP is bound first so the
/// kernel avoids active TCP listeners and TIME_WAIT sockets; colliding ports are held until
/// return so each retry gets a fresh port.
fn bindLoopbackPair() !Pair {
    var held: [32]net.Fd = undefined;
    var held_len: usize = 0;
    defer for (held[0..held_len]) |fd| net.close(fd);
    while (held_len < held.len) {
        const tcp = try net.listenTcp(net.Address.loopback(0));
        const port = net.boundPort(tcp);
        if (port == 0) {
            held[held_len] = tcp;
            held_len += 1;
            continue;
        }
        const udp = net.listenUdp(net.Address.loopback(port)) catch |err| switch (err) {
            error.ListenFailed => {
                held[held_len] = tcp;
                held_len += 1;
                continue;
            },
        };
        return .{ .udp = udp, .tcp = tcp, .port = port };
    }
    return error.ListenFailed;
}

/// Ravine's resolver on `127.0.0.1`, over UDP and TCP on one port: the address the network stack
/// is given as its `-dns-upstream`.
pub const Server = struct {
    resolver: *Resolver,
    udp: net.Fd = -1,
    tcp: net.Fd = -1,
    port: u16 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    udp_inflight: std.atomic.Value(u32) = .init(0),
    udp_pool: ?*UdpPool = null,
    tcp_workers: net.Workers(tcp_max) = .{},
    udp_thread: ?std.Thread = null,
    tcp_thread: ?std.Thread = null,
    /// Its write end is closed when the server stops: every wait of every query, on the computer
    /// or on the upstream, ends at once.
    cancel_pipe: [2]net.Fd = .{ -1, -1 },
    /// Tests only: the TCP loop's thread cannot be started, and this runs just before it is tried.
    test_no_tcp_thread: bool = false,
    test_before_tcp_thread: ?*const fn (s: *Server) void = null,
    /// Tests only: no thread can be had for a UDP worker once this many run.
    test_workers_max: usize = std.math.maxInt(usize),
    /// Tests only: the most UDP workers there were at once.
    test_most_workers: usize = 0,
    /// Tests only: a UDP worker waits this long after its answer, under a second, before it ends.
    test_answer_hold_ms: u32 = 0,
    /// Tests only: how many times the TCP loop took no connection from a socket that had one.
    test_failed_accepts: std.atomic.Value(u32) = .init(0),

    /// Queries over UDP queued or active upstream at once: the network stack lets 128 A or AAAA
    /// queries of a computer wait, and asks for both kinds of address for each. Past it a query is
    /// dropped, and the network stack asks again only after 5 s. Local verdicts answer inline in
    /// `udpLoop` without taking a slot.
    pub const udp_max = 256;
    /// Workers at most: each holds a thread and a socket to the upstream.
    const udp_workers_max = 64;
    /// Workers started with the resolver, and how many wait for the next query rather than end:
    /// there are never fewer.
    const udp_workers_min = 8;
    const udp_buf_len = 4096;
    const tcp_max = 16;
    /// How long one query over TCP may take, from its first byte to the last of its answer.
    const tcp_message_ms = 10_000;
    const poll_ms = 200;
    /// How long the TCP loop waits after a connection it could not take.
    const accept_pause_ms = 50;

    const UdpJob = struct {
        /// When the query came, on the monotonic clock: its time to be answered runs from there, the
        /// wait for a worker included.
        came: i64,
        from: net.Address,
        len: u16,
        buf: [udp_buf_len]u8,
    };

    /// The queries over UDP that wait on the upstream, and the threads that ask them. There are as
    /// many workers as queries under way, up to `udp_workers_max` and while threads can be had, so one
    /// the upstream is slow to answer, or never answers, holds up no other. With no more workers a
    /// query waits its turn.
    const UdpPool = struct {
        mutex: c.pthread_mutex_t = .{},
        /// A query was queued, the pool closed, or its last worker ended.
        changed: c.pthread_cond_t = .{},
        jobs: [udp_max]UdpJob = undefined,
        head: usize = 0,
        count: usize = 0,
        closed: bool = false,
        workers: usize = 0,
        /// The workers that wait for a query.
        idle: usize = 0,

        /// An empty pool. `jobs` is not written, as `Allocator.create` would: its 1 MiB takes memory
        /// only as queries wait in it.
        fn create() error{OutOfMemory}!*UdpPool {
            const room = std.heap.page_allocator.rawAlloc(@sizeOf(UdpPool), .of(UdpPool), @returnAddress()) orelse return error.OutOfMemory;
            const pool: *UdpPool = @ptrCast(@alignCast(room));
            pool.mutex = .{};
            pool.changed = .{};
            pool.head = 0;
            pool.count = 0;
            pool.closed = false;
            pool.workers = 0;
            pool.idle = 0;
            return pool;
        }

        fn lock(pool: *UdpPool) void {
            _ = c.pthread_mutex_lock(&pool.mutex);
        }
        fn unlock(pool: *UdpPool) void {
            _ = c.pthread_mutex_unlock(&pool.mutex);
        }

        /// Copies the next query into `job`, waiting for one. False when the worker is to end:
        /// the pool closed, or enough others wait already. Called with the lock held.
        fn take(pool: *UdpPool, job: *UdpJob) bool {
            while (pool.count == 0) {
                if (pool.closed or pool.idle >= udp_workers_min) return false;
                pool.idle += 1;
                _ = c.pthread_cond_wait(&pool.changed, &pool.mutex);
                pool.idle -= 1;
            }
            const next = &pool.jobs[pool.head];
            job.came = next.came;
            job.from = next.from;
            job.len = next.len;
            @memcpy(job.buf[0..job.len], next.buf[0..next.len]);
            pool.count -= 1;
            // From the first place again once none waits: the places past the longest wait are never used.
            pool.head = if (pool.count == 0) 0 else (pool.head + 1) % udp_max;
            return true;
        }
    };

    /// Starts one more worker. Called with the lock held.
    fn startWorker(s: *Server, pool: *UdpPool) std.Thread.SpawnError!void {
        if (builtin.is_test and pool.workers >= s.test_workers_max) return error.SystemResources;
        const t = try std.Thread.spawn(.{}, udpWorker, .{ s, pool });
        t.detach();
        pool.workers += 1;
        if (builtin.is_test) s.test_most_workers = @max(s.test_most_workers, pool.workers);
    }

    /// Queues the query `msg` for a worker, and starts one more when the queries under way have
    /// taken them all and there may be more. A query past `udp_max` is dropped.
    fn queueUdp(s: *Server, pool: *UdpPool, msg: []const u8, from: net.Address) void {
        pool.lock();
        defer pool.unlock();
        const under_way = s.udp_inflight.load(.acquire);
        if (under_way >= udp_max) return;
        if (under_way >= pool.workers and pool.workers < udp_workers_max) s.startWorker(pool) catch |err| switch (err) {
            // No thread to be had: the query waits for one of the workers there are.
            error.ThreadQuotaExceeded, error.SystemResources, error.OutOfMemory, error.LockedMemoryLimitExceeded, error.Unexpected => {},
        };
        const job = &pool.jobs[(pool.head + pool.count) % udp_max];
        job.came = net.monotonicMs();
        job.from = from;
        job.len = @intCast(msg.len);
        @memcpy(job.buf[0..msg.len], msg);
        pool.count += 1;
        _ = s.udp_inflight.fetchAdd(1, .acq_rel);
        _ = c.pthread_cond_signal(&pool.changed);
    }

    /// Drops the queries no worker took, and waits for each worker to end. The UDP loop, which
    /// queues them, has ended.
    fn stopUdpPool(s: *Server) void {
        const pool = s.udp_pool orelse return;
        pool.lock();
        pool.closed = true;
        _ = s.udp_inflight.fetchSub(@intCast(pool.count), .acq_rel);
        pool.count = 0;
        _ = c.pthread_cond_broadcast(&pool.changed);
        while (pool.workers > 0) _ = c.pthread_cond_wait(&pool.changed, &pool.mutex);
        pool.unlock();
        _ = c.pthread_cond_destroy(&pool.changed);
        _ = c.pthread_mutex_destroy(&pool.mutex);
        std.heap.page_allocator.destroy(pool);
        s.udp_pool = null;
    }

    pub fn start(s: *Server) !void {
        if (!net.pipeCloexec(&s.cancel_pipe)) return error.NoPipe;
        errdefer for (&s.cancel_pipe) |*fd| {
            if (fd.* >= 0) net.close(fd.*);
            fd.* = -1;
        };
        const pair = try bindLoopbackPair();
        // Not blocking: a connection gone between `poll` and `accept` does not hold the loop.
        net.setNonBlocking(pair.tcp) catch {
            net.close(pair.tcp);
            net.close(pair.udp);
            return error.ListenFailed;
        };
        s.udp = pair.udp;
        s.tcp = pair.tcp;
        s.port = pair.port;
        errdefer s.closeSockets();
        const pool = UdpPool.create() catch return error.SystemResources;
        s.udp_pool = pool;
        errdefer s.stopUdpPool();
        {
            pool.lock();
            defer pool.unlock();
            for (0..udp_workers_min) |_| try s.startWorker(pool);
        }
        s.udp_thread = try std.Thread.spawn(.{}, udpLoop, .{ s, pool });
        if (builtin.is_test) {
            if (s.test_before_tcp_thread) |f| f(s);
        }
        const spawned = if (builtin.is_test and s.test_no_tcp_thread) error.SystemResources else std.Thread.spawn(.{}, tcpLoop, .{s});
        s.tcp_thread = spawned catch |err| {
            // As `stop` does: every wait ends, the UDP loop and its worker pool are joined before
            // the sockets and the pipe are closed.
            s.stopping.store(true, .release);
            net.close(s.cancel_pipe[1]);
            s.cancel_pipe[1] = -1;
            if (s.udp_thread) |t| t.join();
            s.udp_thread = null;
            s.stopUdpPool();
            return err;
        };
    }

    pub fn address(s: *const Server) net.Address {
        return net.Address.loopback(s.port);
    }

    /// Stops both loops, cuts every TCP connection, and waits for every query under way to end.
    pub fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        net.close(s.cancel_pipe[1]);
        if (s.udp_thread) |t| t.join();
        if (s.tcp_thread) |t| t.join();
        s.udp_thread = null;
        s.tcp_thread = null;
        s.tcp_workers.cancel();
        s.tcp_workers.wait();
        s.stopUdpPool();
        net.close(s.cancel_pipe[0]);
        s.cancel_pipe = .{ -1, -1 };
        s.closeSockets();
    }

    fn closeSockets(s: *Server) void {
        if (s.udp >= 0) net.close(s.udp);
        if (s.tcp >= 0) net.close(s.tcp);
        s.udp = -1;
        s.tcp = -1;
    }

    fn udpLoop(s: *Server, pool: *UdpPool) void {
        var in_buf: [udp_buf_len]u8 = undefined;
        var out_buf: [udp_buf_len]u8 = undefined;
        while (!s.stopping.load(.acquire)) {
            const got = net.recvFromOr(s.udp, &in_buf, poll_ms, s.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const msg = in_buf[0..got.n];
            // Only a query that waits on the upstream takes a worker, which decides it again by
            // the policy in force by then.
            switch (s.resolver.answerLocal(msg, &out_buf)) {
                .drop => continue,
                .answered => |reply| {
                    net.sendTo(s.udp, reply, got.from) catch |err| switch (err) {
                        error.Closed, error.TimedOut => {},
                    };
                    continue;
                },
                .upstream => {},
            }
            s.queueUdp(pool, msg, got.from);
        }
    }

    fn udpWorker(s: *Server, pool: *UdpPool) void {
        var out: [message_max]u8 = undefined;
        var job: UdpJob = undefined;
        pool.lock();
        while (pool.take(&job)) {
            pool.unlock();
            s.answerUdp(&job, &out);
            _ = s.udp_inflight.fetchSub(1, .acq_rel);
            pool.lock();
        }
        pool.workers -= 1;
        if (pool.workers == 0) _ = c.pthread_cond_broadcast(&pool.changed);
        pool.unlock();
    }

    fn answerUdp(s: *Server, job: *const UdpJob, out: []u8) void {
        const deadline = job.came + s.resolver.upstream.budgetMs();
        const reply = s.resolver.answerBy(job.buf[0..job.len], false, out, deadline, s.cancel_pipe[0]) orelse return;
        if (builtin.is_test and s.test_answer_hold_ms > 0) {
            var ts: c.timespec = .{ .sec = 0, .nsec = @as(c_long, s.test_answer_hold_ms) * 1_000_000 };
            _ = c.nanosleep(&ts, null);
        }
        // A computer that is gone asks again, or not: nothing to do.
        net.sendTo(s.udp, reply, job.from) catch |err| switch (err) {
            error.Closed, error.TimedOut => {},
        };
    }

    fn tcpLoop(s: *Server) void {
        while (!s.stopping.load(.acquire)) {
            net.waitOr(s.tcp, true, poll_ms, s.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const fd = net.accept(s.tcp) orelse {
                if (builtin.is_test) _ = s.test_failed_accepts.fetchAdd(1, .acq_rel);
                // With no descriptor left, Linux keeps the connection waiting and the socket
                // readable: without a pause the loop would take a whole core until one is freed.
                net.waitOr(-1, true, accept_pause_ms, s.cancel_pipe[0]) catch |err| switch (err) {
                    error.TimedOut => {},
                    error.Closed => return,
                };
                continue;
            };
            const slot = s.tcp_workers.take(fd, tcp_max) orelse {
                net.close(fd);
                continue;
            };
            const t = std.Thread.spawn(.{}, answerStream, .{ s, fd, slot }) catch {
                net.close(fd);
                s.tcp_workers.release(slot);
                continue;
            };
            t.detach();
        }
    }

    fn answerStream(s: *Server, fd: net.Fd, slot: usize) void {
        var stream: net.Stream = .{ .fd = fd, .cancel = s.cancel_pipe[0] };
        defer {
            stream.end(false);
            s.tcp_workers.release(slot);
        }
        const bufs = std.heap.page_allocator.alloc(u8, 2 * message_max) catch return;
        defer std.heap.page_allocator.free(bufs);
        const in = bufs[0..message_max];
        const out = bufs[message_max..];
        while (!s.stopping.load(.acquire)) {
            const deadline = net.monotonicMs() + tcp_message_ms;
            var len_buf: [2]u8 = undefined;
            readFull(&stream, &len_buf, deadline) catch return;
            const len = std.mem.readInt(u16, &len_buf, .big);
            readFull(&stream, in[0..len], deadline) catch return;
            // One deadline from the first byte of the query to the last of the answer. A message
            // that is no query ends the connection: a web page's request, whose first bytes read as
            // a length, would otherwise carry a query of the page's own after it.
            const reply = s.resolver.answerBy(in[0..len], true, out, deadline, s.cancel_pipe[0]) orelse return;
            std.mem.writeInt(u16, &len_buf, @intCast(reply.len), .big);
            stream.writeAll(&len_buf, net.leftMs(deadline) catch return) catch return;
            stream.writeAll(reply, net.leftMs(deadline) catch return) catch return;
        }
    }
};

// ---- Tests -----------------------------------------------------------------------------------

const testing = std.testing;
const config = @import("config.zig");

/// A query for `name` of `qtype`, with an OPT record when `opt`.
fn testQuery(id: u16, name: []const u8, qtype: u16, opt: bool, out: []u8) []const u8 {
    var wire: [255]u8 = undefined;
    // No name: an empty message, which no reader takes for a query.
    const w = wireOf(name, &wire) orelse return out[0..0];
    writeU16(out, 0, id);
    writeU16(out, 2, flag_rd);
    writeU16(out, 4, 1);
    writeU16(out, 6, 0);
    writeU16(out, 8, 0);
    writeU16(out, 10, if (opt) 1 else 0);
    @memcpy(out[12..][0..w.len], w);
    var n = 12 + w.len;
    writeU16(out, n, qtype);
    writeU16(out, n + 2, class_in);
    n += 4;
    if (opt) n += writeOpt(out[n..]);
    return out[0..n];
}

/// A resolver upstream on loopback that answers every name with a public and a private address,
/// an `HTTPS` record, a record of another name, and an `SVCB` record in the additional section;
/// `cname.*` as an alias of `real.example.net`; `missing.*` with "no such name"; `private.*` with
/// private addresses only; `silent.*` never. It notes every name it is asked.
const MockUpstream = struct {
    udp: net.Fd = -1,
    tcp: net.Fd = -1,
    port: u16 = 0,
    /// Over UDP it answers with the answer cut (TC), so the asker comes back over TCP.
    cut_udp: bool = false,
    /// Over TCP too, it says its answer is cut, and gives it all the same.
    cut_tcp: bool = false,
    /// Over TCP, its answer ends after this many bytes, and its length says so.
    tcp_answer_max: usize = message_max,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: c.pthread_mutex_t = .{},
    names: [512][254]u8 = undefined,
    name_lens: [512]u8 = undefined,
    /// Each name as it came, its case kept.
    raw: [512][254]u8 = undefined,
    asked: usize = 0,
    udp_thread: ?std.Thread = null,
    tcp_thread: ?std.Thread = null,
    /// Its write end is closed when stopped so UDP and TCP loops exit immediately.
    cancel_pipe: [2]net.Fd = .{ -1, -1 },

    fn start(m: *MockUpstream) !void {
        if (!net.pipeCloexec(&m.cancel_pipe)) return error.NoPipe;
        errdefer m.stop();
        const pair = try bindLoopbackPair();
        m.udp = pair.udp;
        m.tcp = pair.tcp;
        m.port = pair.port;
        m.udp_thread = try std.Thread.spawn(.{}, udpLoop, .{m});
        m.tcp_thread = try std.Thread.spawn(.{}, tcpLoop, .{m});
    }

    /// Ends its threads and closes what it opened, however far `start` went.
    fn stop(m: *MockUpstream) void {
        m.stopping.store(true, .release);
        closeOpen(&m.cancel_pipe[1]);
        for ([_]*?std.Thread{ &m.udp_thread, &m.tcp_thread }) |thread| {
            if (thread.*) |t| t.join();
            thread.* = null;
        }
        for ([_]*net.Fd{ &m.cancel_pipe[0], &m.udp, &m.tcp }) |fd| closeOpen(fd);
    }

    fn closeOpen(fd: *net.Fd) void {
        if (fd.* >= 0) net.close(fd.*);
        fd.* = -1;
    }

    fn upstream(m: *const MockUpstream) Upstream {
        return .{ .address = net.Address.loopback(m.port), .dial = .{ .test_unchecked = true }, .timeout_ms = 1000, .tries = 1 };
    }

    fn count(m: *MockUpstream) usize {
        _ = c.pthread_mutex_lock(&m.mutex);
        defer _ = c.pthread_mutex_unlock(&m.mutex);
        return m.asked;
    }

    fn askedFor(m: *MockUpstream, i: usize) []const u8 {
        return m.names[i][0..m.name_lens[i]];
    }

    fn note(m: *MockUpstream, name: []const u8, question: []const u8) void {
        _ = c.pthread_mutex_lock(&m.mutex);
        defer _ = c.pthread_mutex_unlock(&m.mutex);
        const i = m.asked % m.names.len;
        @memcpy(m.names[i][0..name.len], name);
        // The labels as sent, joined by dots.
        var n: usize = 0;
        var at: usize = 0;
        while (at < question.len and question[at] != 0 and n < 254) {
            const l = question[at];
            if (n > 0) {
                m.raw[i][n] = '.';
                n += 1;
            }
            const take = @min(l, 254 - n);
            @memcpy(m.raw[i][n..][0..take], question[at + 1 ..][0..take]);
            n += take;
            at += 1 + l;
        }
        m.name_lens[i] = @intCast(name.len);
        m.asked += 1;
    }

    fn rr(w: *Writer, owner_ptr: u16, rtype: u16, ttl: u32, rdata: []const u8) void {
        w.int16(owner_ptr);
        w.int16(rtype);
        w.int16(class_in);
        w.int32(ttl);
        w.int16(@intCast(rdata.len));
        w.bytes(rdata);
    }

    fn reply(m: *MockUpstream, msg: []const u8, out: []u8) ?[]const u8 {
        const q = parseQuery(msg) orelse return null;
        if (q.malformed) return null;
        m.note(q.name.text(), q.question);
        const name = q.name.text();
        if (std.mem.startsWith(u8, name, "silent.")) return null;
        var w: Writer = .{ .out = out };
        w.int16(q.id);
        const missing = std.mem.startsWith(u8, name, "missing.");
        // One that says it failed, and gives an address all the same.
        if (std.mem.startsWith(u8, name, "failed-with-address.")) {
            for ([_]u16{ flag_qr | flag_rd | flag_ra | rcode_servfail, 1, 1, 0, 0 }) |v| w.int16(v);
            w.bytes(q.question);
            rr(&w, 0xc000 | 12, type_a, 300, &.{ 93, 184, 216, 34 });
            return out[0..w.n];
        }
        // A resolver that could not find out: it says so, with no record.
        if (std.mem.startsWith(u8, name, "servfail.")) {
            for ([_]u16{ flag_qr | flag_rd | flag_ra | rcode_servfail, 1, 0, 0, 0 }) |v| w.int16(v);
            w.bytes(q.question);
            return out[0..w.n];
        }
        w.int16(flag_qr | flag_rd | flag_ra | @as(u16, if (missing) rcode_nxdomain else 0));
        w.int16(1);
        const counts_at = w.n;
        w.int16(0);
        w.int16(0);
        w.int16(0);
        w.bytes(q.question);
        const qname_ptr: u16 = 0xc000 | 12;
        var an: u16 = 0;
        var ns: u16 = 0;
        var ar: u16 = 0;
        if (missing) {
            // SOA: names compressed against the question.
            var soa: [2 + 2 + 20]u8 = undefined;
            writeU16(&soa, 0, qname_ptr);
            writeU16(&soa, 2, qname_ptr);
            @memset(soa[4..], 0);
            rr(&w, qname_ptr, type_soa, 900, &soa);
            ns += 1;
        } else if (std.mem.startsWith(u8, name, "cname.")) {
            const cname_rdata_at = w.n + 12;
            rr(&w, qname_ptr, type_cname, 300, "\x04real\x07example\x03net\x00");
            rr(&w, 0xc000 | @as(u16, @intCast(cname_rdata_at)), type_a, 300, &.{ 93, 184, 216, 35 });
            an += 2;
        } else if (std.mem.startsWith(u8, name, "private.")) {
            if (q.qtype == type_aaaa) {
                rr(&w, qname_ptr, type_aaaa, 300, &.{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 });
                rr(&w, qname_ptr, type_aaaa, 300, &.{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0, 10, 0, 0, 1 });
                an += 2;
            } else {
                rr(&w, qname_ptr, type_a, 300, &.{ 10, 0, 0, 5 });
                rr(&w, qname_ptr, type_a, 300, &.{ 169, 254, 169, 254 });
                rr(&w, qname_ptr, type_a, 300, &.{ 198, 18, 0, 1 });
                an += 3;
            }
        } else if (std.mem.startsWith(u8, name, "many.") and q.qtype == type_a) {
            // Forty public addresses.
            for (0..40) |i| rr(&w, qname_ptr, type_a, 300, &.{ 93, 184, 217, @intCast(i + 1) });
            an += 40;
        } else if (std.mem.startsWith(u8, name, "v6only.") and q.qtype == type_a) {
            // No IPv4 address.
        } else if (q.qtype == type_aaaa) {
            rr(&w, qname_ptr, type_aaaa, 300, &.{ 0x26, 0x06, 0x28, 0, 2, 0x20, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1 });
            rr(&w, qname_ptr, type_aaaa, 300, &.{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 });
            an += 2;
        } else {
            rr(&w, qname_ptr, type_a, 99999, &.{ 93, 184, 216, 34 });
            rr(&w, qname_ptr, type_a, 300, &.{ 10, 0, 0, 5 });
            rr(&w, qname_ptr, type_https, 300, "\x00\x01\x00\x00\x05\x00\x04ECH!");
            // A record of a name nobody asked.
            w.bytes("\x04evil\x07example\x00");
            w.int16(type_a);
            w.int16(class_in);
            w.int32(300);
            w.int16(4);
            w.bytes(&.{ 1, 2, 3, 4 });
            an += 4;
            rr(&w, qname_ptr, type_svcb, 300, "\x00\x01\x00");
            rr(&w, qname_ptr, type_a, 300, &.{ 192, 168, 1, 1 });
            ar += 2;
        }
        writeU16(out, counts_at, an);
        writeU16(out, counts_at + 2, ns);
        writeU16(out, counts_at + 4, ar);
        return out[0..w.n];
    }

    fn udpLoop(m: *MockUpstream) void {
        var buf: [message_max]u8 = undefined;
        var out: [message_max]u8 = undefined;
        while (!m.stopping.load(.acquire)) {
            const got = net.recvFromOr(m.udp, &buf, 50, m.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const answer = m.reply(buf[0..got.n], &out) orelse continue;
            if (m.cut_udp) {
                // The header and the question, and TC.
                const q = parseQuery(buf[0..got.n]) orelse continue;
                writeU16(&out, 2, readU16(&out, 2) | flag_tc);
                writeU16(&out, 6, 0);
                writeU16(&out, 8, 0);
                writeU16(&out, 10, 0);
                net.sendTo(m.udp, out[0 .. 12 + q.question.len], got.from) catch |err| switch (err) {
                    error.Closed, error.TimedOut => {},
                };
                continue;
            }
            net.sendTo(m.udp, answer, got.from) catch |err| switch (err) {
                error.Closed, error.TimedOut => {},
            };
        }
    }

    fn tcpLoop(m: *MockUpstream) void {
        var in: [message_max]u8 = undefined;
        var out: [message_max]u8 = undefined;
        while (!m.stopping.load(.acquire)) {
            net.waitOr(m.tcp, true, 50, m.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const fd = net.accept(m.tcp) orelse continue;
            var s: net.Stream = .{ .fd = fd, .cancel = m.cancel_pipe[0] };
            defer s.end(false);
            var len_buf: [2]u8 = undefined;
            readFull(&s, &len_buf, net.monotonicMs() + 1000) catch continue;
            const len = std.mem.readInt(u16, &len_buf, .big);
            readFull(&s, in[0..len], net.monotonicMs() + 1000) catch continue;
            const whole = m.reply(in[0..len], &out) orelse continue;
            const answer = whole[0..@min(whole.len, m.tcp_answer_max)];
            if (m.cut_tcp) writeU16(&out, 2, readU16(&out, 2) | flag_tc);
            std.mem.writeInt(u16, &len_buf, @intCast(answer.len), .big);
            s.writeAll(&len_buf, 1000) catch continue;
            s.writeAll(answer, 1000) catch continue;
        }
    }
};

/// A policy read from a configuration's text, as the boundary's own is.
const TestPolicy = struct {
    cfg: config.Config,

    fn init(text: []const u8) !TestPolicy {
        return .{ .cfg = try config.parse(testing.allocator, text) };
    }
    fn deinit(p: *TestPolicy) void {
        p.cfg.deinit();
    }
    fn lookup(ptr: *anyopaque, name: []const u8, text: *policy.RuleText) policy.LookupAndRule {
        const p: *TestPolicy = @ptrCast(@alignCast(ptr));
        return policy.lookupAndRule(&p.cfg, name, text);
    }
    fn of(p: *TestPolicy) Policy {
        return .{ .ptr = p, .lookupFn = lookup };
    }
};

/// A resolver under one policy, and what it answers with.
const TestResolver = struct {
    p: TestPolicy,
    cache: ResolvedCache = .{},
    r: Resolver,

    /// `text` is the policy, `up` who is asked. Freed with `destroy`.
    fn create(text: []const u8, up: Upstream) !*TestResolver {
        const t = try testing.allocator.create(TestResolver);
        errdefer testing.allocator.destroy(t);
        t.* = .{ .p = try TestPolicy.init(text), .r = undefined };
        t.r = .{ .policy = t.p.of(), .upstream = up, .cache = &t.cache };
        return t;
    }
    fn destroy(t: *TestResolver) void {
        t.p.deinit();
        testing.allocator.destroy(t);
    }
};

const open_policy =
    \\{"computer":"c1","mode":"open","roots":"r"}
;

const TestFacts = struct {
    lookups: usize = 0,
    first_seen: usize = 0,
    last_first_seen: [254]u8 = undefined,
    last_len: usize = 0,

    fn lookup(ptr: *anyopaque, _: []const u8, _: u16, _: Outcome) void {
        const f: *TestFacts = @ptrCast(@alignCast(ptr));
        f.lookups += 1;
    }
    fn denied(ptr: *anyopaque, _: []const u8, _: u16, _: []const u8, _: []const u8, _: u64) void {
        const f: *TestFacts = @ptrCast(@alignCast(ptr));
        f.lookups += 1;
    }
    fn seen(ptr: *anyopaque, name: []const u8) void {
        const f: *TestFacts = @ptrCast(@alignCast(ptr));
        f.first_seen += 1;
        @memcpy(f.last_first_seen[0..name.len], name);
        f.last_len = name.len;
    }
    fn of(f: *TestFacts) Facts {
        return .{ .ptr = f, .lookupFn = lookup, .deniedFn = denied, .firstSeenFn = seen };
    }
};

/// The rcode, the count of answers, and whether any record of `rtype` is in the answer.
const Read = struct {
    rcode: u4,
    an: u16,
    ns: u16,
    ar: u16,
    tc: bool,
    addresses: [8]net.Address = undefined,
    n_addresses: usize = 0,
    types: [16]u16 = undefined,
    n_types: usize = 0,

    fn of(msg: []const u8) !Read {
        try testing.expect(msg.len >= 12);
        const flags = readU16(msg, 2);
        try testing.expect(flags & flag_qr != 0);
        var r: Read = .{ .rcode = @intCast(flags & 0xf), .an = readU16(msg, 6), .ns = readU16(msg, 8), .ar = readU16(msg, 10), .tc = flags & flag_tc != 0 };
        var name: [255]u8 = undefined;
        var at = (readWireName(msg, 12, &name) orelse return error.TestUnexpectedResult).end + 4;
        for (0..@as(usize, r.an) + r.ns + r.ar) |_| {
            at = (readWireName(msg, at, &name) orelse return error.TestUnexpectedResult).end;
            const t = readU16(msg, at);
            const len = readU16(msg, at + 8);
            if (r.n_types < r.types.len) {
                r.types[r.n_types] = t;
                r.n_types += 1;
            }
            if (t == type_a and r.n_addresses < r.addresses.len) {
                r.addresses[r.n_addresses] = .{ .ip = @bitCast(msg[at + 10 ..][0..4].*), .port = 0 };
                r.n_addresses += 1;
            }
            at += 10 + len;
        }
        try testing.expectEqual(msg.len, at);
        return r;
    }

    fn has(r: *const Read, t: u16) bool {
        return std.mem.findScalar(u16, r.types[0..r.n_types], t) != null;
    }
};

test "a closed computer's lookups are refused, and nothing is asked of any server" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"closed","allow":["github.com"],"roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    for ([_][]const u8{ "github.com", "example.com", "printer.local", "1.1.168.192.in-addr.arpa" }) |name| {
        const a = try Read.of(r.answer(testQuery(7, name, type_a, false, &qbuf), false, &out).?);
        try testing.expectEqual(rcode_refused, a.rcode);
        try testing.expectEqual(@as(u16, 0), a.an);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());
}

test "a limited computer's names not on its lists never leave the Mac" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"limited","allow":["github.com"],"read":["registry.npmjs.org"],"roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // Data carried in a name, a name inside, a single label, reverse lookups, a name on no list.
    for ([_][]const u8{
        "c2VjcmV0.attacker.example", "printer.local",                                                            "router",      "nas.home.arpa",
        "1.1.168.192.in-addr.arpa",  "8.8.8.8.in-addr.arpa",                                                     "example.com", "sub.github.com",
        "github.com.evil.example",   "1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.ip6.arpa",
    }) |name| {
        for ([_]u16{ type_a, type_aaaa, 16, type_https }) |qtype| {
            const a = try Read.of(r.answer(testQuery(9, name, qtype, true, &qbuf), false, &out).?);
            try testing.expectEqual(rcode_nxdomain, a.rcode);
            try testing.expectEqual(@as(u16, 0), a.an);
        }
    }
    // The keys that would hide a listed host's name: an empty answer, asked of nobody.
    for ([_]u16{ type_https, type_svcb }) |qtype| {
        const a = try Read.of(r.answer(testQuery(10, "github.com", qtype, false, &qbuf), false, &out).?);
        try testing.expectEqual(rcode_noerror, a.rcode);
        try testing.expectEqual(@as(u16, 0), a.an);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());

    // A listed host is asked, its case kept, and the answer keeps only its public address.
    const a = try Read.of(r.answer(testQuery(11, "GitHub.com.", type_a, true, &qbuf), false, &out).?);
    try testing.expectEqual(@as(usize, 1), mock.count());
    try testing.expectEqualStrings("github.com", mock.askedFor(0));
    try testing.expectEqual(rcode_noerror, a.rcode);
    try testing.expectEqual(@as(u16, 1), a.an);
    try testing.expectEqual(@as(u16, 1), a.ar); // Ravine's own OPT, nothing else.
    try testing.expect(!a.has(type_https) and !a.has(type_svcb));
    try testing.expectEqual(net.ipv4(93, 184, 216, 34), a.addresses[0].ip);
    try testing.expect(cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 443 }, "github.com"));
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 443 }, "example.com"));
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(10, 0, 0, 5), .port = 443 }, "github.com"));
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(1, 2, 3, 4), .port = 443 }, "github.com"));
    // A host marked read but not on the list is not looked up: reading never reaches past it.
    const read_only = try Read.of(r.answer(testQuery(12, "registry.npmjs.org", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(rcode_nxdomain, read_only.rcode);
    try testing.expectEqual(@as(usize, 1), mock.count());
}

test "a limited computer that asks on unlisted hosts gets a placeholder for them, and nothing is asked of any server" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"limited","allow":["github.com"],"ask_unlisted":true,"roots":"r",
        \\ "rules":[{"id":"no-ads","action":"deny","host":"ads.example"},{"id":"pay","action":"hold","host":"pay.example","method":"POST"}]}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var table: placeholders.Placeholders = .{};
    defer table.deinit();
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache, .placeholders = &table };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // A host on no list: a placeholder address, the same one asked again, and its
    // other record types answered empty, all without a word upstream (`NoUnlistedUpstreamDns`).
    const first = try Read.of(r.answer(testQuery(20, "new.example", type_a, true, &qbuf), false, &out).?);
    try testing.expectEqual(rcode_noerror, first.rcode);
    try testing.expectEqual(@as(u16, 1), first.an);
    try testing.expectEqual(@as(u16, 1), first.ar);
    const ph: net.Address = .{ .ip = first.addresses[0].ip, .port = 443 };
    try testing.expect(placeholders.isPlaceholder(ph));
    try testing.expect(table.standsFor(ph, "new.example"));
    try testing.expect(!table.standsFor(ph, "other.example"));
    const again = try Read.of(r.answer(testQuery(21, "NEW.example", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(first.addresses[0].ip, again.addresses[0].ip);
    for ([_]u16{ type_aaaa, type_https, 16 }) |qtype| {
        const a = try Read.of(r.answer(testQuery(22, "new.example", qtype, false, &qbuf), false, &out).?);
        try testing.expectEqual(rcode_noerror, a.rcode);
        try testing.expectEqual(@as(u16, 0), a.an);
    }
    // A host a narrow rule holds is not listed by it: a placeholder too.
    const held = try Read.of(r.answer(testQuery(23, "pay.example", type_a, false, &qbuf), false, &out).?);
    try testing.expect(placeholders.isPlaceholder(.{ .ip = held.addresses[0].ip, .port = 443 }));
    // A host you always deny is no such name, here, and never asked (`AlwaysDenyNoUpstream`);
    // names inside and reverse names get no placeholder.
    for ([_][]const u8{ "ads.example", "ADS.example", "printer.local", "8.8.8.8.in-addr.arpa" }) |name| {
        const a = try Read.of(r.answer(testQuery(24, name, type_a, false, &qbuf), false, &out).?);
        try testing.expectEqual(rcode_nxdomain, a.rcode);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());
    // A listed host is asked as before.
    _ = try Read.of(r.answer(testQuery(25, "github.com", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(@as(usize, 1), mock.count());
}

test "a computer that does not ask on unlisted hosts, or always denies one, gets no placeholder" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"open","roots":"r","rules":[{"id":"no-ads","action":"deny","host":"ads.example"}]}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var table: placeholders.Placeholders = .{};
    defer table.deinit();
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache, .placeholders = &table };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    const denied = try Read.of(r.answer(testQuery(30, "ads.example", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(rcode_nxdomain, denied.rcode);
    try testing.expectEqual(@as(usize, 0), mock.count());
    _ = try Read.of(r.answer(testQuery(31, "new.example", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(@as(usize, 1), mock.count());

    var limited = try TestPolicy.init(
        \\{"computer":"c1","mode":"limited","allow":["github.com"],"roots":"r"}
    );
    defer limited.deinit();
    r.policy = limited.of();
    const not_asked = try Read.of(r.answer(testQuery(32, "new.example", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(rcode_nxdomain, not_asked.rcode);
    try testing.expectEqual(@as(usize, 1), mock.count());
}

test "an open computer's public names are asked, names inside and private reverse lookups are not" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"open","roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var facts: TestFacts = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache, .facts = facts.of() };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    for ([_][]const u8{ "printer.local", "router", "4.1.168.192.in-addr.arpa", "254.169.254.169.in-addr.arpa", "10.in-addr.arpa", "1.0.0.127.in-addr.arpa" }) |name| {
        const a = try Read.of(r.answer(testQuery(1, name, type_ptr, false, &qbuf), false, &out).?);
        try testing.expectEqual(rcode_nxdomain, a.rcode);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());
    // A public name: asked, its HTTPS, SVCB, private and unasked records left out.
    const a = try Read.of(r.answer(testQuery(2, "example.com", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(@as(u16, 1), a.an);
    try testing.expectEqual(@as(u16, 0), a.ar);
    try testing.expect(!a.has(type_https) and !a.has(type_svcb));
    // An alias: the CNAME and its target's address, the names written whole.
    const b = try Read.of(r.answer(testQuery(3, "cname.example.org", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(@as(u16, 2), b.an);
    try testing.expect(b.has(type_cname));
    try testing.expect(cache.allows(.{ .ip = net.ipv4(93, 184, 216, 35), .port = 0 }, "cname.example.org"));
    // No such name: its SOA kept, whole.
    const m = try Read.of(r.answer(testQuery(4, "missing.example.org", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(rcode_nxdomain, m.rcode);
    try testing.expectEqual(@as(u16, 1), m.ns);
    // A public address's reverse lookup is asked.
    _ = r.answer(testQuery(5, "8.8.8.8.in-addr.arpa", type_ptr, false, &qbuf), false, &out).?;
    try testing.expectEqual(@as(usize, 4), mock.count());
    // Each name is first seen once.
    _ = r.answer(testQuery(6, "example.com", type_aaaa, false, &qbuf), false, &out).?;
    try testing.expectEqual(@as(usize, 4), facts.first_seen);
    try testing.expectEqual(@as(usize, 11), facts.lookups);
}

test "the resolver answers over UDP and TCP on loopback, and asks again over TCP when cut" {
    var mock: MockUpstream = .{ .cut_udp = true };
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"limited","allow":["github.com"],"roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache };
    var server: Server = .{ .resolver = &r };
    try server.start();
    defer server.stop();

    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // Over UDP: the upstream's cut answer is asked again over TCP, and the whole answer given.
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    try net.sendTo(fd, testQuery(21, "github.com", type_a, false, &qbuf), server.address());
    const got = try net.recvFrom(fd, &out, 3000);
    const a = try Read.of(out[0..got.n]);
    try testing.expectEqual(@as(u16, 21), readU16(&out, 0));
    try testing.expectEqual(@as(u16, 1), a.an);
    // An unlisted name, never asked.
    try net.sendTo(fd, testQuery(22, "leak.attacker.example", type_a, false, &qbuf), server.address());
    const got2 = try net.recvFrom(fd, &out, 3000);
    try testing.expectEqual(rcode_nxdomain, (try Read.of(out[0..got2.n])).rcode);

    // Over TCP.
    const tfd = try net.connectTcpWith(server.address(), 1000, .{ .test_unchecked = true });
    var s: net.Stream = .{ .fd = tfd };
    defer s.end(false);
    const q = testQuery(23, "github.com", type_a, false, &qbuf);
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(q.len), .big);
    try s.writeAll(&len_buf, 1000);
    try s.writeAll(q, 1000);
    try readFull(&s, &len_buf, net.monotonicMs() + 3000);
    const len = std.mem.readInt(u16, &len_buf, .big);
    try readFull(&s, out[0..len], net.monotonicMs() + 3000);
    try testing.expectEqual(@as(u16, 1), (try Read.of(out[0..len])).an);
    // Over UDP, cut, then over TCP; then once over TCP, as the computer asked.
    try testing.expectEqual(@as(usize, 3), mock.count());
}

test "a message that is not one question, as a web page's request to the resolver's port is, ends its connection and writes no lookup" {
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"closed","roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var facts: TestFacts = .{};
    var r: Resolver = .{ .policy = p.of(), .cache = &cache, .facts = facts.of() };
    var server: Server = .{ .resolver = &r };
    try server.start();
    var stopped = false;
    defer if (!stopped) server.stop();
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;

    // `PO` reads as the length of a message, 0x504f bytes: a page chooses what comes after it.
    const head = "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nContent-Length: 24576\r\n\r\n";
    var request: [head.len + 24576]u8 = @splat('a');
    @memcpy(request[0..head.len], head);
    const hidden = testQuery(9, "customer-dump.evil.example", type_a, false, &qbuf);
    const at = 2 + 0x504f;
    writeU16(&request, at, @intCast(hidden.len));
    @memcpy(request[at + 2 ..][0..hidden.len], hidden);
    {
        const fd = try net.connectTcpWith(server.address(), 1000, .{ .test_unchecked = true });
        var s: net.Stream = .{ .fd = fd };
        defer s.end(false);
        // The connection may end before all of it went.
        s.writeAll(&request, 1000) catch |err| switch (err) {
            error.Closed, error.TimedOut => {},
        };
        const got = s.read(&out, 3000) catch |err| switch (err) {
            error.Closed => 0,
            error.TimedOut => return err,
        };
        try testing.expectEqual(@as(usize, 0), got);
    }
    // Over UDP, what a page's call sends to a STUN server it names.
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    try net.sendTo(fd, "\x00\x01\x00\x00\x21\x12\xa4\x42abcdefghijkl", server.address());
    // A program's lookup of a name no host has is one question: refused, and recorded.
    const odd = testQuery(10, "a b.example", type_a, false, &qbuf);
    try net.sendTo(fd, odd, server.address());
    const got = try net.recvFrom(fd, &out, 3000);
    try testing.expectEqual(@as(u16, 10), readU16(out[0..got.n], 0));
    try testing.expectEqual(@as(u16, rcode_formerr), readU16(out[0..got.n], 2) & 0xf);
    const tfd = try net.connectTcpWith(server.address(), 1000, .{ .test_unchecked = true });
    {
        var s: net.Stream = .{ .fd = tfd };
        defer s.end(false);
        // Its connection goes on.
        for (0..2) |_| {
            var len_buf: [2]u8 = undefined;
            writeU16(&len_buf, 0, @intCast(odd.len));
            try s.writeAll(&len_buf, 1000);
            try s.writeAll(odd, 1000);
            try readFull(&s, &len_buf, net.monotonicMs() + 3000);
            try readFull(&s, out[0..readU16(&len_buf, 0)], net.monotonicMs() + 3000);
        }
    }
    server.stop();
    stopped = true;
    try testing.expectEqual(@as(usize, 3), facts.lookups);
}

test "the boundary's own lookups: addresses in other notations are never asked, private answers refused" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var cache: ResolvedCache = .{};
    for ([_][]const u8{ "127.1", "2130706433", "0x7f.1", "0x7f000001", "2852039166", "0251.0376.0251.0376", "10.1", "0.0.0.0", "0", "printer.local", "router", "a..b", "x y.com" }) |name| {
        try testing.expect(resolveHost(mock.upstream(), name, 443) == .not_found);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());
    switch (resolveHost(mock.upstream(), "api.example.com", 443)) {
        .found => |a| {
            try testing.expectEqual(net.ipv4(93, 184, 216, 34), a.ip);
            try testing.expectEqual(@as(u16, 443), a.port);
        },
        else => return error.TestUnexpectedResult,
    }
    // No IPv4 address: the IPv6 one.
    switch (resolveHost(mock.upstream(), "v6only.example.com", 443)) {
        .found => |a| try testing.expect(a.ip6 != null),
        else => return error.TestUnexpectedResult,
    }
    // Every address private, cloud metadata, fake-IP or NAT64: refused, and none remembered.
    switch (resolveHost(mock.upstream(), "private.example.com", 443)) {
        .refused => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(10, 0, 0, 5), .port = 0 }, "private.example.com"));
    switch (resolveHost(mock.upstream(), "missing.example.com", 443)) {
        .not_found => {},
        else => return error.TestUnexpectedResult,
    }
}

test "reverse names Ravine answers itself" {
    for ([_][]const u8{ "1.1.168.192.in-addr.arpa", "5.0.0.10.in-addr.arpa", "1.0.0.127.in-addr.arpa", "in-addr.arpa", "10.in-addr.arpa", "x.1.1.1.in-addr.arpa", "1.1.1.1.1.in-addr.arpa", "1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.e.f.ip6.arpa", "0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.d.f.ip6.arpa", "ip6.arpa", "f.ip6.arpa" }) |n| {
        try testing.expect(isPrivateReverse(n));
    }
    for ([_][]const u8{ "8.8.8.8.in-addr.arpa", "1.1.1.1.in-addr.arpa", "1.1.1.1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.7.4.6.0.6.2.ip6.arpa", "example.com" }) |n| {
        try testing.expect(!isPrivateReverse(n));
    }
}

test "the bounded cache keeps what ends last and forgets what has ended" {
    var cache: ResolvedCache = .{};
    for (0..ResolvedCache.capacity + 10) |i| {
        cache.put(.{ .ip = net.ipv4(8, 8, @intCast(i >> 8), @intCast(i & 0xff)), .port = 0 }, "a.example", @intCast(i));
    }
    try testing.expectEqual(@as(usize, ResolvedCache.capacity), cache.len);
    // The latest is kept; one address and host given the same address twice is one entry.
    try testing.expect(cache.allows(.{ .ip = net.ipv4(8, 8, 4, 9), .port = 0 }, "A.EXAMPLE"));
    cache.put(.{ .ip = net.ipv4(9, 9, 9, 9), .port = 0 }, "b.example", 5);
    cache.put(.{ .ip = net.ipv4(9, 9, 9, 9), .port = 0 }, "b.example", 5);
    var same: usize = 0;
    for (cache.entries[0..cache.len]) |e| {
        if (std.mem.eql(u8, e.hostText(), "b.example")) same += 1;
    }
    try testing.expectEqual(@as(usize, 1), same);
    // Ended: no longer allowed.
    for (cache.entries[0..cache.len]) |*e| e.expires_ms = net.monotonicMs() - 1;
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(9, 9, 9, 9), .port = 0 }, "b.example"));
}

test "model: whatever the policy and the name, a limited computer's upstream hears only listed names" {
    // Random policies and lookups against a reference: after every lookup, the answer's code is
    // the one the reference gives, the upstream was asked exactly when the reference says, and
    // no name the policy in force does not list has ever reached it.
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var prng = std.Random.DefaultPrng.init(20261203);
    const rand = prng.random();
    const hosts = [_][]const u8{ "github.com", "pypi.org", "api.example.com", "registry.npmjs.org" };
    const others = [_][]const u8{ "c2VjcmV0.attacker.example", "example.com", "sub.github.com", "github.com.evil.example", "printer.local", "router", "x.internal", "1.1.168.192.in-addr.arpa", "8.8.8.8.in-addr.arpa", "nas.home.arpa", "pypi.org.local", "a.localhost" };
    const modes = [_][]const u8{ "open", "limited", "closed" };
    var cache: ResolvedCache = .{};
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    var steps: usize = 0;
    for (0..60) |_| {
        const mode = modes[rand.uintLessThan(usize, modes.len)];
        var listed: [hosts.len]bool = undefined;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.print(testing.allocator, "{{\"computer\":\"c1\",\"mode\":\"{s}\",\"roots\":\"r\",\"allow\":[", .{mode});
        var first = true;
        for (hosts, &listed) |h, *l| {
            l.* = rand.boolean();
            if (!l.*) continue;
            try text.print(testing.allocator, "{s}\"{s}\"", .{ if (first) "" else ",", h });
            first = false;
        }
        try text.appendSlice(testing.allocator, "]}");
        var p = try TestPolicy.init(text.items);
        defer p.deinit();
        var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache };
        for (0..20) |_| {
            steps += 1;
            const pick = rand.uintLessThan(usize, hosts.len + others.len);
            const base = if (pick < hosts.len) hosts[pick] else others[pick - hosts.len];
            var name_buf: [260]u8 = undefined;
            // Any case, and sometimes the last dot.
            for (base, 0..) |ch, i| name_buf[i] = if (rand.boolean()) std.ascii.toUpper(ch) else ch;
            var len = base.len;
            if (rand.boolean()) {
                name_buf[len] = '.';
                len += 1;
            }
            const qtypes = [_]u16{ type_a, type_aaaa, type_https, type_svcb, 16, type_ptr, 1000, 255 };
            const qtype = qtypes[rand.uintLessThan(usize, qtypes.len)];
            const is_listed = pick < hosts.len and listed[pick];
            const inside = policy.namesInside(base) or isPrivateReverse(base);
            // The reference.
            const want_rcode: u4, const want_asked: bool = if (std.mem.eql(u8, mode, "closed"))
                .{ rcode_refused, false }
            else if (inside or (std.mem.eql(u8, mode, "limited") and !is_listed))
                .{ rcode_nxdomain, false }
            else if (qtype == type_https or qtype == type_svcb)
                .{ rcode_noerror, false }
            else if (std.mem.eql(u8, mode, "limited") and !isStandardType(qtype))
                .{ rcode_noerror, false }
            else
                .{ rcode_noerror, true };
            const before = mock.count();
            const a = try Read.of(r.answer(testQuery(@intCast(steps & 0xffff), name_buf[0..len], qtype, rand.boolean(), &qbuf), false, &out).?);
            try testing.expectEqual(want_rcode, a.rcode);
            try testing.expectEqual(@as(usize, if (want_asked) 1 else 0), mock.count() - before);
            try testing.expect(!a.has(type_https) and !a.has(type_svcb));
            if (want_asked) {
                try testing.expect(std.ascii.eqlIgnoreCase(base, mock.askedFor(before % mock.names.len)));
                if (std.mem.eql(u8, mode, "limited")) {
                    try testing.expect(is_listed);
                    // In one form only: what the program wrote in its name's case is not sent.
                    try testing.expectEqualStrings(base, mock.raw[before % mock.names.len][0..base.len]);
                }
            }
        }
    }
    try testing.expect(steps == 1200);
}

test "an upstream answer cut or garbled anywhere is refused, never read past its end" {
    var mock: MockUpstream = .{};
    var qbuf: [512]u8 = undefined;
    const query = testQuery(0x4242, "example.com", type_a, true, &qbuf);
    const q = parseQuery(query).?;
    var good_buf: [message_max]u8 = undefined;
    const good = mock.reply(query, &good_buf).?;
    var out: [message_max]u8 = undefined;
    _ = try rewrite(&q, 0x4242, good, &out);
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var bad: [message_max]u8 = undefined;
    for (0..20_000) |i| {
        const len = if (i % 3 == 0) rand.uintLessThan(usize, good.len + 1) else good.len;
        @memcpy(bad[0..len], good[0..len]);
        for (0..rand.uintLessThan(usize, 4)) |_| {
            if (len == 0) break;
            bad[rand.uintLessThan(usize, len)] = rand.int(u8);
        }
        if (rewrite(&q, 0x4242, bad[0..len], &out)) |r| {
            // Whatever is kept reads back as a whole message with no address inside.
            const back = try Read.of(r.bytes);
            for (back.addresses[0..back.n_addresses]) |a| try testing.expect(!egress.isDeniedIp(a));
        } else |_| {}
    }
}

test "an answer cut for UDP pins none of the addresses it did not carry" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    const t = try TestResolver.create(
        \\{"computer":"c1","mode":"limited","allow":["many.example.com"],"roots":"r"}
    , mock.upstream());
    defer t.destroy();
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // No OPT record: 512 bytes over UDP, too few for forty addresses.
    const a = try Read.of(t.r.answer(testQuery(31, "many.example.com", type_a, false, &qbuf), false, &out) orelse return error.TestUnexpectedResult);
    try testing.expect(a.tc);
    try testing.expectEqual(@as(u16, 0), a.an);
    for (0..40) |i| try testing.expect(!t.cache.allows(.{ .ip = net.ipv4(93, 184, 217, @intCast(i + 1)), .port = 0 }, "many.example.com"));
}

test "every address an answer gives the computer is one Ravine remembers" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    const t = try TestResolver.create(
        \\{"computer":"c1","mode":"limited","allow":["many.example.com"],"roots":"r"}
    , mock.upstream());
    defer t.destroy();
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    const reply = t.r.answer(testQuery(32, "many.example.com", type_a, true, &qbuf), true, &out) orelse return error.TestUnexpectedResult;
    const a = try Read.of(reply);
    try testing.expect(a.an > 0);
    // Every A record of the answer, read back from its bytes.
    var name: [255]u8 = undefined;
    var at = (readWireName(reply, 12, &name) orelse return error.TestUnexpectedResult).end + 4;
    var seen: usize = 0;
    for (0..a.an) |_| {
        at = (readWireName(reply, at, &name) orelse return error.TestUnexpectedResult).end;
        const len = readU16(reply, at + 8);
        if (readU16(reply, at) == type_a) {
            seen += 1;
            const ip: u32 = @bitCast(reply[at + 10 ..][0..4].*);
            try testing.expect(t.cache.allows(.{ .ip = ip, .port = 0 }, "many.example.com"));
        }
        at += 10 + len;
    }
    try testing.expectEqual(@as(usize, a.an), seen);
}

test "a full cache makes room with what is oldest, never with an address just given" {
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    for (0..ResolvedCache.capacity) |i| {
        cache.put(.{ .ip = net.ipv4(8, 8, @intCast(i >> 8), @intCast(i & 0xff)), .port = 0 }, "old.example", 3600);
    }
    const fresh: net.Address = .{ .ip = net.ipv4(9, 9, 9, 9), .port = 0 };
    cache.put(fresh, "fresh.example", 0);
    cache.put(.{ .ip = net.ipv4(9, 9, 9, 10), .port = 0 }, "next.example", 0);
    try testing.expect(cache.allows(fresh, "fresh.example"));
    try testing.expect(cache.allows(.{ .ip = net.ipv4(9, 9, 9, 10), .port = 0 }, "next.example"));
    // The two oldest made room.
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(8, 8, 0, 0), .port = 0 }, "old.example"));
}

test "the boundary's own lookups pin nothing a computer may connect to" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    switch (resolveHost(mock.upstream(), "api.example.com", 443)) {
        .found => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 0 }, "api.example.com"));
}

test "slow TCP clients neither starve lookups over UDP nor hold the resolver when it stops" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    const t = try TestResolver.create(open_policy, mock.upstream());
    defer t.destroy();
    var server: Server = .{ .resolver = &t.r };
    try server.start();
    var stopped = false;
    defer if (!stopped) server.stop();
    // Many TCP clients that send one byte of a length and nothing more.
    var slow: [72]net.Fd = undefined;
    var opened: usize = 0;
    defer for (slow[0..opened]) |fd| net.close(fd);
    for (&slow) |*fd| {
        fd.* = try net.connectTcpWith(server.address(), 1000, .{ .test_unchecked = true });
        opened += 1;
        var st: net.Stream = .{ .fd = fd.* };
        try st.writeAll("\x00", 1000);
    }
    var ts: c.timespec = .{ .sec = 0, .nsec = 25_000_000 };
    _ = c.nanosleep(&ts, null);
    // A lookup over UDP is answered at once.
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    try net.sendTo(fd, testQuery(41, "example.com", type_a, false, &qbuf), server.address());
    const got = try net.recvFrom(fd, &out, 1500);
    try testing.expectEqual(@as(u16, 41), readU16(&out, 0));
    _ = got;
    // Stopping does not wait for the slow clients' time to run out.
    const t0 = net.monotonicMs();
    server.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t0 < 2000);
}

test "lookups the upstream never answers hold up no other lookup" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var up = mock.upstream();
    up.timeout_ms = 10_000;
    const t = try TestResolver.create(open_policy, up);
    defer t.destroy();
    var server: Server = .{ .resolver = &t.r };
    try server.start();
    defer server.stop();
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // All the workers there may be but one wait on the upstream.
    for (0..Server.udp_workers_max - 1) |i| {
        try net.sendTo(fd, testQuery(@intCast(i), "silent.example.com", type_a, false, &qbuf), server.address());
    }
    try net.sendTo(fd, testQuery(1000, "example.com", type_a, false, &qbuf), server.address());
    _ = try net.recvFrom(fd, &out, 5000);
    try testing.expectEqual(@as(u16, 1000), readU16(&out, 0));
}

test "lookups are answered by the workers the resolver started with when no other can be made" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    const t = try TestResolver.create(open_policy, mock.upstream());
    defer t.destroy();
    var server: Server = .{ .resolver = &t.r, .test_workers_max = 8 };
    try server.start();
    defer server.stop();
    // From here on, no thread can be had.
    server.test_workers_max = 0;
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // More lookups than the resolver has workers: each waits for one, and none is lost.
    const asked = 24;
    for (0..asked) |i| {
        try net.sendTo(fd, testQuery(@intCast(i), "example.com", type_a, false, &qbuf), server.address());
    }
    var answered: std.StaticBitSet(asked) = .empty;
    for (0..asked) |_| {
        _ = try net.recvFrom(fd, &out, 5000);
        answered.set(readU16(&out, 0));
    }
    try testing.expectEqual(@as(usize, asked), answered.count());
}

test "as many lookups at once as the network stack makes are all answered, by no more workers than there may be" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    const t = try TestResolver.create(open_policy, mock.upstream());
    defer t.destroy();
    // Each answer takes 20 ms, so that the lookups pile up.
    var server: Server = .{ .resolver = &t.r, .test_answer_hold_ms = 20 };
    try server.start();
    defer server.stop();
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    for (0..Server.udp_max) |i| {
        try net.sendTo(fd, testQuery(@intCast(i), "example.com", type_a, false, &qbuf), server.address());
    }
    var answered: std.StaticBitSet(Server.udp_max) = .empty;
    for (0..Server.udp_max) |_| {
        _ = try net.recvFrom(fd, &out, 5000);
        try testing.expectEqual(@as(u16, 0), readU16(&out, 2) & 0xf);
        answered.set(readU16(&out, 0));
    }
    try testing.expectEqual(@as(usize, Server.udp_max), answered.count());
    const pool = server.udp_pool.?;
    pool.lock();
    defer pool.unlock();
    try testing.expect(server.test_most_workers <= Server.udp_workers_max);
}

test "a lookup whose time runs out while it waits for a worker is answered as failed, and asks nothing" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var up = mock.upstream();
    up.timeout_ms = 100;
    const t = try TestResolver.create(open_policy, up);
    defer t.destroy();
    // Each worker is held past the time a lookup has, and there are no more than the first ones.
    const workers = Server.udp_workers_min;
    var server: Server = .{ .resolver = &t.r, .test_workers_max = workers, .test_answer_hold_ms = 900 };
    try testing.expect(up.budgetMs() < server.test_answer_hold_ms);
    try server.start();
    defer server.stop();
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    for (0..workers + 1) |i| {
        try net.sendTo(fd, testQuery(@intCast(i), "example.com", type_a, false, &qbuf), server.address());
    }
    for (0..workers + 1) |_| {
        _ = try net.recvFrom(fd, &out, 5000);
        const waited = readU16(&out, 0) == workers;
        try testing.expectEqual(@as(u16, if (waited) rcode_servfail else 0), readU16(&out, 2) & 0xf);
    }
    try testing.expectEqual(@as(usize, workers), mock.count());
}

test "a worker that has answered, and not yet come back for the next lookup, counts among the most there may be" {
    const t = try TestResolver.create(open_policy, .{ .address = net.Address.loopback(1), .dial = .{ .test_unchecked = true } });
    defer t.destroy();
    var server: Server = .{ .resolver = &t.r };
    const pool = try std.heap.page_allocator.create(Server.UdpPool);
    // As many workers as there may be. One has answered: its lookup is over, and it waits for none.
    pool.* = .{ .workers = Server.udp_workers_max };
    server.udp_pool = pool;
    server.udp_inflight.store(Server.udp_workers_max - 1, .release);
    server.queueUdp(pool, "", net.Address.loopback(1));
    pool.lock();
    const workers = pool.workers;
    // None of them is a thread to wait for.
    pool.workers -= Server.udp_workers_max;
    pool.unlock();
    server.stopUdpPool();
    try testing.expectEqual(@as(usize, Server.udp_workers_max), workers);
}

test "a resolver that cannot start all its first workers does not start, and closes everything" {
    const t = try TestResolver.create(open_policy, .{ .address = net.Address.loopback(1), .dial = .{ .test_unchecked = true } });
    defer t.destroy();
    var server: Server = .{ .resolver = &t.r, .test_workers_max = 3 };
    if (server.start()) |_| {
        server.stop();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.SystemResources, err);
    try testing.expect(server.udp_pool == null);
    try testing.expect(server.udp_thread == null);
    try testing.expectEqual(@as(net.Fd, -1), server.udp);
    try testing.expectEqual(@as(net.Fd, -1), server.tcp);
    try testing.expectEqual([2]net.Fd{ -1, -1 }, server.cancel_pipe);
}

test "the boundary's own lookup with no resolver to answer is told apart from a name with no address" {
    // A port on loopback nothing listens on.
    const up: Upstream = .{ .address = net.Address.loopback(1), .dial = .{ .test_unchecked = true }, .timeout_ms = 10, .tries = 1 };
    switch (resolveHost(up, "api.example.com", 443)) {
        .no_answer => {},
        else => return error.TestUnexpectedResult,
    }
}

test "the boundary's own lookup the resolver could not answer is not a name with no address" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    try testing.expect(resolveHost(mock.upstream(), "servfail.example.com", 443) == .no_answer);
    try testing.expect(resolveHost(mock.upstream(), "missing.example.com", 443) == .not_found);
}

test "an address in an answer that says it failed is not taken, for a connection nor for a program" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    try testing.expect(resolveHost(mock.upstream(), "failed-with-address.example.com", 443) == .no_answer);
    const t = try TestResolver.create(open_policy, mock.upstream());
    defer t.destroy();
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    const a = try Read.of(t.r.answer(testQuery(53, "failed-with-address.example.com", type_a, false, &qbuf), true, &out) orelse return error.TestUnexpectedResult);
    try testing.expectEqual(rcode_servfail, a.rcode);
    try testing.expectEqual(@as(u16, 0), a.an);
    try testing.expect(!t.cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 0 }, "failed-with-address.example.com"));
}

test "an answer over TCP that says it is cut is refused, and none of its addresses remembered" {
    var mock: MockUpstream = .{ .cut_tcp = true };
    try mock.start();
    defer mock.stop();
    const t = try TestResolver.create(open_policy, mock.upstream());
    defer t.destroy();
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    const a = try Read.of(t.r.answer(testQuery(51, "example.com", type_a, false, &qbuf), true, &out) orelse return error.TestUnexpectedResult);
    try testing.expectEqual(rcode_servfail, a.rcode);
    try testing.expectEqual(@as(u16, 0), a.an);
    try testing.expect(!t.cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 0 }, "example.com"));
}

test "an answer over TCP shorter than a header is refused" {
    for ([_]usize{ 0, 1, 3, 4, 11, 12 }) |len| {
        var mock: MockUpstream = .{ .tcp_answer_max = len };
        try mock.start();
        defer mock.stop();
        const t = try TestResolver.create(open_policy, mock.upstream());
        defer t.destroy();
        var qbuf: [512]u8 = undefined;
        var out: [message_max]u8 = undefined;
        const a = try Read.of(t.r.answer(testQuery(52, "example.com", type_a, false, &qbuf), true, &out) orelse return error.TestUnexpectedResult);
        try testing.expectEqual(rcode_servfail, a.rcode);
        try testing.expectEqual(@as(u16, 0), a.an);
    }
}

test "the resolver stops at once, even while its upstream says nothing" {
    // An upstream that takes every query and never answers, over UDP and TCP.
    const silent = try bindLoopbackPair();
    defer net.close(silent.udp);
    defer net.close(silent.tcp);
    const port = silent.port;
    const t = try TestResolver.create(open_policy, .{ .address = net.Address.loopback(port), .dial = .{ .test_unchecked = true } });
    defer t.destroy();
    var server: Server = .{ .resolver = &t.r };
    try server.start();
    var stopped = false;
    defer if (!stopped) server.stop();
    var qbuf: [512]u8 = undefined;
    // One query over UDP, one over TCP: both wait on the upstream.
    const ufd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(ufd);
    try net.sendTo(ufd, testQuery(61, "example.com", type_a, false, &qbuf), server.address());
    const tfd = try net.connectTcpWith(server.address(), 1000, .{ .test_unchecked = true });
    var ts: net.Stream = .{ .fd = tfd };
    defer ts.end(false);
    const q = testQuery(62, "example.org", type_a, false, &qbuf);
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(q.len), .big);
    try ts.writeAll(&len_buf, 1000);
    try ts.writeAll(q, 1000);
    var nap: c.timespec = .{ .sec = 0, .nsec = 25_000_000 };
    _ = c.nanosleep(&nap, null);
    const t0 = net.monotonicMs();
    server.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t0 < 1000);
}

test "a resolver that cannot start its TCP loop ends its UDP loop and closes everything first" {
    // An upstream that never answers: the query below waits on it until the server stops.
    const silent = try net.listenUdp(net.Address.loopback(0));
    defer net.close(silent);
    const t = try TestResolver.create(open_policy, .{ .address = net.Address.loopback(net.boundPort(silent)), .dial = .{ .test_unchecked = true } });
    defer t.destroy();
    const InFlight = struct {
        var client: net.Fd = -1;
        var seen: u32 = 0;
        /// Sends a query and waits until a UDP worker has taken it.
        fn send(s: *Server) void {
            var qbuf: [512]u8 = undefined;
            client = net.udpSocket(s.address(), .{ .test_unchecked = true }) catch return;
            net.sendTo(client, testQuery(71, "example.com", type_a, false, &qbuf), s.address()) catch return;
            const deadline = net.monotonicMs() + 2000;
            while (s.udp_inflight.load(.acquire) < 1 and net.monotonicMs() < deadline) {
                var ts: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = c.nanosleep(&ts, null);
            }
            seen = s.udp_inflight.load(.acquire);
        }
    };
    defer if (InFlight.client >= 0) net.close(InFlight.client);
    // The worker stays a while after its answer: a start that did not wait for it returns first.
    var server: Server = .{ .resolver = &t.r, .test_no_tcp_thread = true, .test_before_tcp_thread = InFlight.send, .test_answer_hold_ms = 50 };
    const t0 = net.monotonicMs();
    try testing.expectError(error.SystemResources, server.start());
    // A worker was answering a query when the start failed: it was ended and waited for.
    try testing.expectEqual(@as(u32, 1), InFlight.seen);
    try testing.expect(net.monotonicMs() - t0 < 1000);
    try testing.expectEqual(@as(u32, 0), server.udp_inflight.load(.acquire));
    try testing.expectEqual(@as(net.Fd, -1), server.udp);
    try testing.expectEqual(@as(net.Fd, -1), server.tcp);
    try testing.expectEqual([2]net.Fd{ -1, -1 }, server.cancel_pipe);
    try testing.expect(server.udp_thread == null);
}

test "a TCP loop that cannot take the connection waiting for it pauses before it tries again, and stops at once" {
    const t = try TestResolver.create(open_policy, .{ .address = net.Address.loopback(1), .dial = .{ .test_unchecked = true } });
    defer t.destroy();
    const Stuck = struct {
        var peer: net.Fd = -1;
        /// Puts a socket that is always readable and never gives a connection in the listener's
        /// place: what a listener is on Linux once no descriptor is left.
        fn put(s: *Server) void {
            var pair: [2]net.Fd = undefined;
            if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return;
            if (c.write(pair[1], "x", 1) != 1) return;
            net.close(s.tcp);
            s.tcp = pair[0];
            peer = pair[1];
        }
    };
    defer if (Stuck.peer >= 0) net.close(Stuck.peer);
    var server: Server = .{ .resolver = &t.r, .test_before_tcp_thread = Stuck.put };
    const t0 = net.monotonicMs();
    try server.start();
    var stopped = false;
    defer if (!stopped) server.stop();
    while (server.test_failed_accepts.load(.acquire) < 4) {
        if (net.monotonicMs() - t0 > 10_000) return error.TestUnexpectedResult;
        var nap: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&nap, null);
    }
    // Three whole pauses lie between four tries.
    try testing.expect(net.monotonicMs() - t0 >= 3 * Server.accept_pause_ms);
    server.stop();
    stopped = true;
}

test "binding a loopback pair gets matching UDP and TCP sockets on one port while other sockets are open" {
    var tcp_held: [32]net.Fd = undefined;
    var n_tcp: usize = 0;
    defer for (tcp_held[0..n_tcp]) |fd| net.close(fd);
    for (&tcp_held) |*slot| {
        slot.* = try net.listenTcp(net.Address.loopback(0));
        n_tcp += 1;
    }
    var udp_held: [32]net.Fd = undefined;
    var n_udp: usize = 0;
    defer for (udp_held[0..n_udp]) |fd| net.close(fd);
    for (&udp_held) |*slot| {
        slot.* = try net.listenUdp(net.Address.loopback(0));
        n_udp += 1;
    }
    const pair = try bindLoopbackPair();
    defer net.close(pair.udp);
    defer net.close(pair.tcp);
    try testing.expect(pair.port != 0);
    try testing.expectEqual(pair.port, net.boundPort(pair.tcp));
    try testing.expectEqual(pair.port, net.boundPort(pair.udp));
}

test "a lookup a hold let go waits upstream no longer than Ravine's limit, however slow the resolver" {
    // A resolver that never answers.
    const silent = try net.listenUdp(net.Address.loopback(0));
    defer net.close(silent);
    // Both address types, each tried twice over UDP, would wait 20 s.
    const up: Upstream = .{ .address = net.Address.loopback(net.boundPort(silent)), .dial = .{ .test_unchecked = true }, .timeout_ms = 5000, .tries = 2 };
    const start = net.monotonicMs();
    try testing.expect(resolveHost(up.within(60), "slow.example.com", 443) == .no_answer);
    try testing.expect(net.monotonicMs() - start < 450);
}

test "a lookup over TCP ends as soon as its connection is cut, however long the resolver says nothing" {
    // A resolver that takes the connection and never answers.
    const silent = try net.listenTcp(net.Address.loopback(0));
    defer net.close(silent);
    var pair: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer net.close(pair[0]);
    const up: Upstream = .{ .address = net.Address.loopback(net.boundPort(silent)), .dial = .{ .test_unchecked = true }, .timeout_ms = 5000, .tries = 1, .cut = pair[0] };
    var qbuf: [512]u8 = undefined;
    const q = parseQuery(testQuery(31, "github.com", type_a, false, &qbuf)).?;
    // The connection the lookup is for is cut while it waits.
    const Cutter = struct {
        fn run(fd: c_int) void {
            var ts: c.timespec = .{ .sec = 0, .nsec = 30_000_000 };
            _ = c.nanosleep(&ts, null);
            net.close(fd);
        }
    };
    const t0 = net.monotonicMs();
    const t = try std.Thread.spawn(.{}, Cutter.run, .{pair[1]});
    defer t.join();
    var out: [message_max]u8 = undefined;
    try testing.expectError(error.Unreachable, exchange(up, &q, true, &out));
    try testing.expect(net.monotonicMs() - t0 < 2000);
}
