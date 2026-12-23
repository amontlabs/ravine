//! Placeholder addresses for names not on a limited computer's list (`name-lookups`,
//! `limited-ask-unlisted-hosts`).
//!
//! With "ask on unlisted hosts" on, Ravine's resolver answers a name not on the list with an
//! address of its own from `198.18.0.0/15`, and asks no upstream server about the name
//! (`NoUnlistedUpstreamDns`). The range is for benchmarking, never routed on the internet, and the
//! boundary's egress check refuses it: a connection to a placeholder never leaves the Mac. The
//! network stack refuses the range too, and hands its TCP connections to the boundary only because
//! the helper names it (`-handoff-placeholders`, `daemon/gvproxy.zig`). When the
//! computer connects to a placeholder, the boundary reads the host it stands for here, checks the
//! name in the handshake is that host, and holds the connection for your answer. Only a yes makes
//! Ravine look the real host up.
//!
//! A host's placeholder is chosen from a hash of its name, so that a helper started again, or a
//! fork's helper, gives the same host the same address the computer may still hold, without
//! writing anything down. Two hosts whose hashes meet take the next free address; that one is
//! known only to the helper that gave it, and a connection to it after a restart is refused until
//! the program looks the name up again.

const std = @import("std");
const net = @import("net.zig");
const c = std.c;

/// The range as the network stack is told it.
pub const cidr = "198.18.0.0/15";
/// `198.18.0.0/15`: 131,072 addresses. The first and last are not given.
pub const base: u32 = (198 << 24) | (18 << 16);
pub const size: u32 = 1 << 17;

/// The most names one helper gives placeholders to; the one given longest ago makes room.
pub const capacity = 4096;

/// Whether `a` is in the placeholder range.
pub fn isPlaceholder(a: net.Address) bool {
    if (a.ip6 != null) return false;
    const ip = std.mem.bigToNative(u32, a.ip);
    return ip >= base and ip < base + size;
}

/// The address a hash places `host` at first.
pub fn home(host: []const u8) u32 {
    var lower: [253]u8 = undefined;
    const n = @min(host.len, lower.len);
    const name = std.ascii.lowerString(lower[0..n], host[0..n]);
    const h = std.hash.Wyhash.hash(0x198_18_0000, name);
    return base + 1 + @as(u32, @intCast(h % (size - 2)));
}

const Entry = struct {
    ip: u32,
    host: [253]u8,
    host_len: u8,
    seq: u64,

    fn hostText(e: *const Entry) []const u8 {
        return e.host[0..e.host_len];
    }
};

const index_cap = capacity * 2;
const index_mask = index_cap - 1;

const Table = struct {
    entries: [capacity]Entry = undefined,
    /// Open-addressed index by lowercased host: `entry_index + 1`, or 0 for empty.
    host_index: [index_cap]u16 = @splat(0),
    /// Open-addressed index by IPv4 address: `entry_index + 1`, or 0 for empty.
    ip_index: [index_cap]u16 = @splat(0),
    len: usize = 0,
    seq: u64 = 0,

    fn hostHash(lower: []const u8) usize {
        return @intCast(std.hash.Wyhash.hash(0x198_18_0001, lower) & index_mask);
    }

    fn ipHash(ip: u32) usize {
        return @intCast(((ip *% 0x9E3779B1) >> 19) & index_mask);
    }

    fn findHost(t: *const Table, lower: []const u8) ?usize {
        var slot = hostHash(lower);
        while (t.host_index[slot] != 0) : (slot = (slot + 1) & index_mask) {
            const idx: usize = t.host_index[slot] - 1;
            if (std.mem.eql(u8, t.entries[idx].hostText(), lower)) return idx;
        }
        return null;
    }

    fn findIp(t: *const Table, ip: u32) ?usize {
        var slot = ipHash(ip);
        while (t.ip_index[slot] != 0) : (slot = (slot + 1) & index_mask) {
            const idx: usize = t.ip_index[slot] - 1;
            if (t.entries[idx].ip == ip) return idx;
        }
        return null;
    }

    fn insertSlot(index: *[index_cap]u16, start: usize, val: u16) void {
        var s = start;
        while (index[s] != 0) s = (s + 1) & index_mask;
        index[s] = val;
    }

    fn removeSlot(t: *const Table, index: *[index_cap]u16, start: usize, val: u16, comptime homeFn: fn (*const Table, usize) usize) void {
        var s = start;
        while (index[s] != 0) : (s = (s + 1) & index_mask) {
            if (index[s] != val) continue;
            var hole = s;
            var cur = (hole + 1) & index_mask;
            while (index[cur] != 0) : (cur = (cur + 1) & index_mask) {
                const h = homeFn(t, index[cur] - 1);
                if (((hole -% h) & index_mask) < ((cur -% h) & index_mask)) {
                    index[hole] = index[cur];
                    hole = cur;
                }
            }
            index[hole] = 0;
            return;
        }
    }

    fn entryHostHash(t: *const Table, idx: usize) usize {
        return hostHash(t.entries[idx].hostText());
    }

    fn entryIpHash(t: *const Table, idx: usize) usize {
        return ipHash(t.entries[idx].ip);
    }

    fn insertIndices(t: *Table, idx: usize) void {
        const val: u16 = @intCast(idx + 1);
        insertSlot(&t.host_index, entryHostHash(t, idx), val);
        insertSlot(&t.ip_index, entryIpHash(t, idx), val);
    }

    fn removeIndices(t: *Table, idx: usize) void {
        const val: u16 = @intCast(idx + 1);
        removeSlot(t, &t.host_index, entryHostHash(t, idx), val, entryHostHash);
        removeSlot(t, &t.ip_index, entryIpHash(t, idx), val, entryIpHash);
    }

    fn oldest(t: *const Table) usize {
        var at: usize = 0;
        for (t.entries[0..t.len], 0..) |*e, i| if (e.seq < t.entries[at].seq) {
            at = i;
        };
        return at;
    }
};

pub const Placeholders = struct {
    mutex: c.pthread_mutex_t = .{},
    /// Allocated lazily on the first `give`, avoiding ~1.1 MiB inline footprint when unused.
    table: ?*Table = null,

    pub fn deinit(p: *Placeholders) void {
        if (p.table) |t| {
            std.heap.page_allocator.destroy(t);
            p.table = null;
        }
        _ = c.pthread_mutex_destroy(&p.mutex);
    }

    /// The placeholder for `host`, given now or before. Null for a name too long to keep.
    pub fn give(p: *Placeholders, host: []const u8) ?u32 {
        if (host.len == 0 or host.len > 253) return null;
        var lower_buf: [253]u8 = undefined;
        const lower = std.ascii.lowerString(lower_buf[0..host.len], host);
        _ = c.pthread_mutex_lock(&p.mutex);
        defer _ = c.pthread_mutex_unlock(&p.mutex);
        const t = p.table orelse blk: {
            const allocated = std.heap.page_allocator.create(Table) catch return null;
            allocated.* = .{};
            p.table = allocated;
            break :blk allocated;
        };
        t.seq += 1;
        if (t.findHost(lower)) |idx| {
            t.entries[idx].seq = t.seq;
            return t.entries[idx].ip;
        }
        var ip = home(lower);
        // Taken by another host: the next free one.
        while (t.findIp(ip) != null) ip = if (ip + 1 >= base + size - 1) base + 1 else ip + 1;
        const at = if (t.len < capacity) blk: {
            t.len += 1;
            break :blk t.len - 1;
        } else blk: {
            const evict = t.oldest();
            t.removeIndices(evict);
            break :blk evict;
        };
        const e = &t.entries[at];
        e.ip = ip;
        @memcpy(e.host[0..lower.len], lower);
        e.host_len = @intCast(lower.len);
        e.seq = t.seq;
        t.insertIndices(at);
        return ip;
    }

    /// Whether `a` is a placeholder given to some host since this helper started.
    pub fn given(p: *Placeholders, a: net.Address) bool {
        if (!isPlaceholder(a)) return false;
        _ = c.pthread_mutex_lock(&p.mutex);
        defer _ = c.pthread_mutex_unlock(&p.mutex);
        const t = p.table orelse return false;
        return t.findIp(std.mem.bigToNative(u32, a.ip)) != null;
    }

    /// Whether `a` is the placeholder Ravine gives `host`: the one it gave, or, for a host it has
    /// not given one since it started, the one a hash places it at.
    pub fn standsFor(p: *Placeholders, a: net.Address, host: []const u8) bool {
        if (!isPlaceholder(a)) return false;
        const ip = std.mem.bigToNative(u32, a.ip);
        var lower_buf: [253]u8 = undefined;
        const n = @min(host.len, lower_buf.len);
        const lower = std.ascii.lowerString(lower_buf[0..n], host[0..n]);
        _ = c.pthread_mutex_lock(&p.mutex);
        defer _ = c.pthread_mutex_unlock(&p.mutex);
        const t = p.table orelse return home(lower) == ip;
        if (host.len <= 253) {
            if (t.findHost(lower)) |idx| return t.entries[idx].ip == ip;
        }
        return home(lower) == ip and t.findIp(ip) == null;
    }
};

/// The address `ip` as a connection's address, on `port`.
pub fn address(ip: u32, port: u16) net.Address {
    return .{ .ip = std.mem.nativeToBig(u32, ip), .port = port };
}

// Tests.

const testing = std.testing;

test "a placeholder is in 198.18.0.0/15, the same for a host after a restart, and stands for that host alone" {
    var p: Placeholders = .{};
    defer p.deinit();
    const ip = p.give("new.example").?;
    try testing.expect(isPlaceholder(address(ip, 443)));
    try testing.expectEqual(ip, p.give("NEW.example").?);
    try testing.expect(p.standsFor(address(ip, 443), "new.example"));
    try testing.expect(p.given(address(ip, 443)) and !p.given(address(ip ^ 1, 443)));
    try testing.expect(!p.standsFor(address(ip, 443), "other.example"));
    // A helper started again gives the same address, and knows it without having given it.
    var again: Placeholders = .{};
    defer again.deinit();
    try testing.expect(again.standsFor(address(ip, 443), "new.example"));
    try testing.expectEqual(ip, again.give("new.example").?);
    // An address outside the range is never a placeholder.
    try testing.expect(!isPlaceholder(.{ .ip = std.mem.nativeToBig(u32, (93 << 24) | 184), .port = 443 }));
}

test "two hosts never share a placeholder, however full the table" {
    var p: Placeholders = .{};
    defer p.deinit();
    var seen = std.AutoHashMap(u32, void).init(testing.allocator);
    defer seen.deinit();
    var name_buf: [32]u8 = undefined;
    for (0..capacity) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "h{d}.example", .{i});
        const ip = p.give(name).?;
        try testing.expect(!seen.contains(ip));
        try seen.put(ip, {});
    }
    // Past capacity the oldest makes room, and the new host still gets an address of its own.
    const ip = p.give("one-more.example").?;
    try testing.expect(p.standsFor(address(ip, 443), "one-more.example"));
}

test "names that come and go for long keep an address each, and one that made room stands for no other" {
    var p: Placeholders = .{};
    defer p.deinit();
    var name_buf: [32]u8 = undefined;
    const rounds = 5 * capacity;
    var ips: [rounds]u32 = undefined;
    for (0..rounds) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "n{d}.example", .{i});
        ips[i] = p.give(name).?;
        try testing.expect(p.standsFor(address(ips[i], 443), name));
    }
    const kept = rounds - capacity;
    for (kept..rounds) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "N{d}.example", .{i});
        try testing.expect(p.standsFor(address(ips[i], 443), name));
        try testing.expectEqual(ips[i], p.give(name).?);
    }
    var taken = std.AutoHashMap(u32, void).init(testing.allocator);
    defer taken.deinit();
    for (ips[kept..]) |ip| try taken.put(ip, {});
    try testing.expectEqual(@as(u32, capacity), taken.count());
    for (0..kept) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "n{d}.example", .{i});
        if (taken.contains(ips[i])) try testing.expect(!p.standsFor(address(ips[i], 443), name));
    }
}

/// The networks gvproxy refuses a sealed computer, read from the patches it is built from: the
/// prefixes of `pkg/outbound/deny.go`, without those of the word `all`, which only a closed
/// computer is given.
fn gvproxyRefuses(out: *std.ArrayList([]const u8)) !void {
    for (@import("gvproxy_patches").all) |patch| {
        var in_list = false;
        var lines = std.mem.splitScalar(u8, patch, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "+++ ")) in_list = std.mem.endsWith(u8, line, "/pkg/outbound/deny.go");
            if (!in_list or line.len == 0 or (line[0] != '+' and line[0] != '-')) continue;
            var rest = line;
            const open = "MustParsePrefix(\"";
            while (std.mem.find(u8, rest, open)) |at| {
                rest = rest[at + open.len ..];
                const prefix = rest[0 .. std.mem.findScalar(u8, rest, '"') orelse return error.BadPatch];
                if (std.mem.endsWith(u8, prefix, "/0")) continue;
                if (line[0] == '+') {
                    try out.append(testing.allocator, prefix);
                } else for (out.items, 0..) |had, i| {
                    if (!std.mem.eql(u8, had, prefix)) continue;
                    _ = out.orderedRemove(i);
                    break;
                } else return error.BadPatch;
            }
        }
    }
}

test "gvproxy hands over a connection to any placeholder: each is in the range it is named, and the boundary dials none" {
    var refused: std.ArrayList([]const u8) = .empty;
    defer refused.deinit(testing.allocator);
    try gvproxyRefuses(&refused);
    // The list was read: it holds the networks of the word `private` and those refused always.
    for ([_][]const u8{ "10.0.0.0/8", cidr, "168.63.129.16/32" }) |want| {
        for (refused.items) |had| {
            if (std.mem.eql(u8, had, want)) break;
        } else return error.NotRead;
    }
    // The gvproxy those patches build takes the flag that names the range.
    for (@import("gvproxy_patches").all) |patch| {
        if (std.mem.find(u8, patch, "\"handoff-placeholders\"") != null) break;
    } else return error.NoFlag;
    var p: Placeholders = .{};
    defer p.deinit();
    var name_buf: [32]u8 = undefined;
    for (0..2 * capacity) |i| {
        const a = address(p.give(try std.fmt.bufPrint(&name_buf, "h{d}.example", .{i})).?, 443);
        try testing.expect(!net.isPublic(a));
        try testing.expect(try holds(cidr, std.mem.bigToNative(u32, a.ip)));
    }
}

/// Whether network `prefix` holds the IPv4 address `ip`.
fn holds(prefix: []const u8, ip: u32) !bool {
    if (std.mem.findScalar(u8, prefix, ':') != null) return false;
    const slash = std.mem.findScalar(u8, prefix, '/') orelse return error.BadPrefix;
    const bits = try std.fmt.parseInt(u6, prefix[slash + 1 ..], 10);
    var text: [32]u8 = undefined;
    const of = net.Address.parse(try std.fmt.bufPrint(&text, "{s}:0", .{prefix[0..slash]})) orelse return error.BadPrefix;
    return (ip ^ std.mem.bigToNative(u32, of.ip)) >> @intCast(32 - bits) == 0;
}
