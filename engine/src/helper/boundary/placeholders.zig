//! Placeholder addresses for names not on a limited computer's list (`name-lookups`,
//! `limited-ask-unlisted-hosts`).
//!
//! With "ask on unlisted hosts" on, Ravine's resolver answers a name not on the list with an
//! address of its own from `198.18.0.0/15`, and asks no upstream server about the name
//! (`NoUnlistedUpstreamDns`). The range is for benchmarking, never routed on the internet, and the
//! boundary's egress check refuses it: a connection to a placeholder never leaves the Mac. When the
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

pub const Placeholders = struct {
    mutex: c.pthread_mutex_t = .{},
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    seq: u64 = 0,

    /// The placeholder for `host`, given now or before. Null for a name too long to keep.
    pub fn give(p: *Placeholders, host: []const u8) ?u32 {
        if (host.len == 0 or host.len > 253) return null;
        _ = c.pthread_mutex_lock(&p.mutex);
        defer _ = c.pthread_mutex_unlock(&p.mutex);
        p.seq += 1;
        for (p.entries[0..p.len]) |*e| if (std.ascii.eqlIgnoreCase(e.hostText(), host)) {
            e.seq = p.seq;
            return e.ip;
        };
        var ip = home(host);
        // Taken by another host: the next free one.
        while (p.taken(ip)) ip = if (ip + 1 >= base + size - 1) base + 1 else ip + 1;
        const at = if (p.len < capacity) blk: {
            p.len += 1;
            break :blk p.len - 1;
        } else p.oldest();
        const e = &p.entries[at];
        e.ip = ip;
        _ = std.ascii.lowerString(e.host[0..host.len], host);
        e.host_len = @intCast(host.len);
        e.seq = p.seq;
        return ip;
    }

    fn taken(p: *const Placeholders, ip: u32) bool {
        for (p.entries[0..p.len]) |*e| if (e.ip == ip) return true;
        return false;
    }

    fn oldest(p: *const Placeholders) usize {
        var at: usize = 0;
        for (p.entries[0..p.len], 0..) |*e, i| if (e.seq < p.entries[at].seq) {
            at = i;
        };
        return at;
    }

    /// Whether `a` is the placeholder Ravine gives `host`: the one it gave, or, for a host it has
    /// not given one since it started, the one a hash places it at.
    pub fn standsFor(p: *Placeholders, a: net.Address, host: []const u8) bool {
        if (!isPlaceholder(a)) return false;
        const ip = std.mem.bigToNative(u32, a.ip);
        _ = c.pthread_mutex_lock(&p.mutex);
        defer _ = c.pthread_mutex_unlock(&p.mutex);
        for (p.entries[0..p.len]) |*e| {
            if (std.ascii.eqlIgnoreCase(e.hostText(), host)) return e.ip == ip;
        }
        return home(host) == ip and !p.taken(ip);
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
    const ip = p.give("new.example").?;
    try testing.expect(isPlaceholder(address(ip, 443)));
    try testing.expectEqual(ip, p.give("NEW.example").?);
    try testing.expect(p.standsFor(address(ip, 443), "new.example"));
    try testing.expect(!p.standsFor(address(ip, 443), "other.example"));
    // A helper started again gives the same address, and knows it without having given it.
    var again: Placeholders = .{};
    try testing.expect(again.standsFor(address(ip, 443), "new.example"));
    try testing.expectEqual(ip, again.give("new.example").?);
    // An address outside the range is never a placeholder.
    try testing.expect(!isPlaceholder(.{ .ip = std.mem.nativeToBig(u32, (93 << 24) | 184), .port = 443 }));
}

test "two hosts never share a placeholder, however full the table" {
    var p: Placeholders = .{};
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
