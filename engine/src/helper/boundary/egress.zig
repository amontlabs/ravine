//! Where the boundary's own traffic leaves the Mac, and which addresses it never reaches.
//!
//! Every socket the boundary opens on a computer's behalf, to a host or to the resolver it asks,
//! leaves by the interface of the default route only (`IP_BOUND_IF`, `IPV6_BOUND_IF`), so no
//! route a VPN adds carries it, and nothing is sent at all when the default route itself is a
//! tunnel. It is the network stack's rule (`vm/gvproxy/egress/route_darwin.go`), held by the
//! boundary for the connections it opens itself.
//!
//! On a Linux host the default route is read from the kernel's own lists, `/proc/net/route` and
//! `/proc/net/ipv6_route`, and the socket is bound to its interface by name (`SO_BINDTODEVICE`,
//! which a program that is not root may ask since Linux 5.7; before it the bind fails and
//! nothing is sent). `/proc/net/route` lists the main routing table alone: a VPN that takes
//! every packet through a table of its own and a rule, as `wg-quick` and a Tailscale exit node
//! do, leaves the main table's default route as it was, and the socket bound to that route's
//! interface leaves by it, not by the VPN.
//!
//! And no connection the boundary opens reaches this Mac or a network inside, whatever a name
//! resolved to (`device-out-of-reach`): `isDeniedIp` is the network stack's deny list
//! (`vm/gvproxy/patches/0020`) with this Mac's own addresses. The network stack hands over
//! connections to the placeholder range (`placeholders.zig`), so for it this check is the only one.

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net.zig");
const c = std.c;

const is_darwin = builtin.os.tag.isDarwin();
const is_linux = switch (builtin.os.tag) {
    .linux => true,
    else => false,
};

pub const Error = error{
    /// The routing table has no default route of that family, or could not be read.
    NoRoute,
    /// The default route leaves by a tunnel: nothing is sent, rather than send through the VPN.
    TunnelDefault,
    /// The socket could not be bound to the interface.
    BindFailed,
};

/// An interface of this Mac.
pub const Interface = struct {
    index: u32,
    name_buf: [16]u8 = @splat(0),
    name_len: u8 = 0,
    flags: u32 = 0,

    pub fn name(i: *const Interface) []const u8 {
        return i.name_buf[0..i.name_len];
    }
};

/// `IFF_POINTOPOINT`, the same on macOS and Linux.
pub const iff_pointopoint: u32 = 0x10;

/// The names macOS gives tunnels, and VPN clients theirs: utun for Network Extension VPNs,
/// WireGuard and Tailscale; ipsec and ppp for the built-in ones; gpd for GlobalProtect. On
/// Linux, also the names WireGuard, Tailscale and ZeroTier give theirs, and the kernel's own
/// tunnels: ZeroTier's is not point to point, and is known by its name alone.
const tunnel_prefixes = [_][]const u8{ "utun", "ipsec", "ppp", "gpd", "tun", "tap", "gif", "stf" } ++
    (if (is_linux) [_][]const u8{ "wg", "tailscale", "zt", "vti", "gre", "sit", "ip6tnl" } else [_][]const u8{});

/// Whether an interface carries a VPN or another tunnel: point to point, or named as one.
pub fn isTunnel(name: []const u8, flags: u32) bool {
    if (flags & iff_pointopoint != 0) return true;
    for (tunnel_prefixes) |p| {
        if (std.mem.startsWith(u8, name, p)) return true;
    }
    return false;
}

// ---- libc the standard library does not declare ------------------------------------------------

const ifaddrs = extern struct {
    next: ?*ifaddrs,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*c.sockaddr,
    netmask: ?*c.sockaddr,
    dstaddr: ?*c.sockaddr,
    data: ?*anyopaque,
};
extern "c" fn getifaddrs(out: *?*ifaddrs) c_int;
extern "c" fn freeifaddrs(list: ?*ifaddrs) void;
extern "c" fn if_indextoname(index: c_uint, name: [*]u8) ?[*:0]u8;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

const siocgifflags: c_ulong = if (is_darwin) 0xc0206911 else 0x8913;
const IfReq = extern struct {
    name: [c.IFNAMESIZE]u8 = @splat(0),
    flags: u16 = 0,
    pad: [22]u8 = @splat(0),
};

// ---- The routing table (macOS) -----------------------------------------------------------------

/// `struct rt_metrics` of `<net/route.h>`.
const RtMetrics = extern struct {
    locks: u32,
    mtu: u32,
    hopcount: u32,
    expire: i32,
    recvpipe: u32,
    sendpipe: u32,
    ssthresh: u32,
    rtt: u32,
    rttvar: u32,
    pksent: u32,
    state: u32,
    filler: [3]u32,
};

/// `struct rt_msghdr` of `<net/route.h>`: 92 bytes.
const RtMsghdr = extern struct {
    msglen: u16,
    version: u8,
    type: u8,
    index: u16,
    flags: c_int,
    addrs: c_int,
    pid: c.pid_t,
    seq: c_int,
    errno: c_int,
    use: c_int,
    inits: u32,
    rmx: RtMetrics,
};

comptime {
    if (is_darwin) std.debug.assert(@sizeOf(RtMsghdr) == 92);
}

const rtm_version = 5;
const rtm_get = 4;
const rtf_up = 0x1;
const rta_dst = 0x1;
const af_route = 17;
const ip_bound_if = 25;
const ipv6_bound_if = 125;
/// How long the routing socket's answer may take.
const route_answer_ms = 1000;

var route_seq: std.atomic.Value(i32) = .init(0);

/// Which interface the kernel's routing table sends a packet to `dst` by, as `route -n get`
/// does: an `RTM_GET` on a routing socket. The unspecified address asks for the default route.
pub fn routeInterface(dst: net.Address) Error!Interface {
    if (!is_darwin) return error.NoRoute;
    const fd = net.socketCloexec(af_route, c.SOCK.RAW, 0);
    if (fd < 0) return error.NoRoute;
    defer net.close(fd);

    var msg: extern struct { h: RtMsghdr, sa: [28]u8 } = undefined;
    msg.sa = @splat(0);
    var sa_len: usize = undefined;
    if (dst.ip6) |bytes| {
        sa_len = 28;
        msg.sa[0] = 28;
        msg.sa[1] = c.AF.INET6;
        msg.sa[8..24].* = bytes;
    } else {
        sa_len = 16;
        msg.sa[0] = 16;
        msg.sa[1] = c.AF.INET;
        msg.sa[4..8].* = @bitCast(dst.ip);
    }
    const seq = route_seq.fetchAdd(1, .monotonic) + 1;
    msg.h = std.mem.zeroes(RtMsghdr);
    msg.h.msglen = @intCast(@sizeOf(RtMsghdr) + sa_len);
    msg.h.version = rtm_version;
    msg.h.type = rtm_get;
    msg.h.flags = rtf_up;
    msg.h.addrs = rta_dst;
    msg.h.seq = seq;
    const bytes: [*]const u8 = @ptrCast(&msg);
    // No route at all: the kernel refuses the write itself (ESRCH).
    if (c.write(fd, bytes, msg.h.msglen) != msg.h.msglen) return error.NoRoute;

    // The socket hears every routing message of the system: ours is the RTM_GET with our
    // sequence number and process.
    const pid = c.getpid();
    var buf: [2048]u8 align(@alignOf(RtMsghdr)) = undefined;
    const deadline = net.monotonicMs() + route_answer_ms;
    while (true) {
        const left = deadline - net.monotonicMs();
        if (left <= 0) return error.NoRoute;
        net.wait(fd, true, @intCast(left)) catch return error.NoRoute;
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) {
            switch (c.errno(n)) {
                .INTR => continue,
                else => return error.NoRoute,
            }
        }
        if (n < @sizeOf(RtMsghdr)) continue;
        const r: *const RtMsghdr = @ptrCast(&buf);
        if (r.type != rtm_get or r.seq != seq or r.pid != pid) continue;
        if (r.errno != 0 or r.index == 0) return error.NoRoute;
        return interfaceByIndex(r.index);
    }
}

/// The interface numbered `index`, with its name and flags.
pub fn interfaceByIndex(index: u32) Error!Interface {
    var out: Interface = .{ .index = index };
    var ifr: IfReq = .{};
    const name = if_indextoname(index, &ifr.name) orelse return error.NoRoute;
    const span = std.mem.span(name);
    if (span.len > out.name_buf.len) return error.NoRoute;
    @memcpy(out.name_buf[0..span.len], span);
    out.name_len = @intCast(span.len);
    // Without its flags an interface could be a tunnel not named as one: none is used.
    const fd = net.socketCloexec(c.AF.INET, c.SOCK.DGRAM, 0);
    if (fd < 0) return error.NoRoute;
    defer net.close(fd);
    if (ioctl(fd, siocgifflags, &ifr) != 0) return error.NoRoute;
    out.flags = ifr.flags;
    return out;
}

// ---- The routing table (Linux) -----------------------------------------------------------------

/// `RTF_REJECT` of `<linux/route.h>`: a route that refuses what it matches, as the one the
/// kernel keeps for IPv6 when no route leads out.
const rtf_reject = 0x0200;

/// The default route with the lowest metric among the lines of one of the kernel's lists of
/// routes, which is the one the kernel sends by.
pub const DefaultRoute = struct {
    name_buf: [16]u8 = @splat(0),
    name_len: u8 = 0,
    metric: u64 = 0,
    found: bool = false,
    /// A line did not read as the kernel writes them: the list is not trusted.
    unread: bool = false,

    /// The interface of the default route, or null when the list has none or did not read.
    pub fn name(d: *const DefaultRoute) ?[]const u8 {
        if (d.unread or !d.found) return null;
        return d.name_buf[0..d.name_len];
    }

    fn take(d: *DefaultRoute, interface: []const u8, metric: u64) void {
        if (interface.len == 0 or interface.len > d.name_buf.len) {
            d.unread = true;
            return;
        }
        // Of two with the same metric, the first listed.
        if (d.found and metric >= d.metric) return;
        @memcpy(d.name_buf[0..interface.len], interface);
        d.name_len = @intCast(interface.len);
        d.metric = metric;
        d.found = true;
    }

    /// One line of `/proc/net/route`: the interface, the destination, the gateway, the flags,
    /// two counts, the metric and the mask, then what is not read here. Its first line names
    /// the columns.
    pub fn lineV4(d: *DefaultRoute, line: []const u8) void {
        var fields = std.mem.tokenizeAny(u8, line, "\t ");
        var f: [8][]const u8 = undefined;
        for (&f) |*field| field.* = fields.next() orelse {
            // An empty line is no route; a line cut short is a list not read.
            if (std.mem.trim(u8, line, "\t ").len != 0) d.unread = true;
            return;
        };
        if (std.mem.eql(u8, f[0], "Iface")) return;
        const flags = std.fmt.parseInt(u32, f[3], 16) catch {
            d.unread = true;
            return;
        };
        const metric = std.fmt.parseInt(u64, f[6], 10) catch {
            d.unread = true;
            return;
        };
        if (!std.mem.eql(u8, f[1], "00000000") or !std.mem.eql(u8, f[7], "00000000")) return;
        if (flags & rtf_up == 0 or flags & rtf_reject != 0) return;
        d.take(f[0], metric);
    }

    /// One line of `/proc/net/ipv6_route`: the destination and its length, the source and its
    /// length, the next hop, the metric, two counts, the flags and the interface, every number
    /// in hexadecimal.
    pub fn lineV6(d: *DefaultRoute, line: []const u8) void {
        var fields = std.mem.tokenizeAny(u8, line, "\t ");
        var f: [10][]const u8 = undefined;
        for (&f) |*field| field.* = fields.next() orelse {
            if (std.mem.trim(u8, line, "\t ").len != 0) d.unread = true;
            return;
        };
        const metric = std.fmt.parseInt(u64, f[5], 16) catch {
            d.unread = true;
            return;
        };
        const flags = std.fmt.parseInt(u32, f[8], 16) catch {
            d.unread = true;
            return;
        };
        if (f[0].len != 32 or !std.mem.allEqual(u8, f[0], '0') or !std.mem.eql(u8, f[1], "00")) return;
        // A route for packets of some sources only is not everyone's default route.
        if (!std.mem.eql(u8, f[3], "00")) return;
        if (flags & rtf_up == 0 or flags & rtf_reject != 0) return;
        d.take(f[9], metric);
    }
};

/// Hands each line of the file at `path` to `line`, through a buffer no line of the kernel's
/// outgrows.
fn scanRoutes(path: [*:0]const u8, d: *DefaultRoute, comptime line: fn (*DefaultRoute, []const u8) void) Error!void {
    const fd = c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    if (fd < 0) return error.NoRoute;
    defer net.close(fd);
    var buf: [4096]u8 = undefined;
    var held: usize = 0;
    while (true) {
        const n = c.read(fd, buf[held..].ptr, buf.len - held);
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            else => return error.NoRoute,
        };
        if (n == 0) break;
        const end = held + @as(usize, @intCast(n));
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, buf[0..end], start, '\n')) |newline| {
            line(d, buf[start..newline]);
            start = newline + 1;
        }
        // What a read cut of a line waits for the rest of it.
        held = end - start;
        if (held == buf.len) return error.NoRoute;
        std.mem.copyForwards(u8, buf[0..held], buf[start..end]);
    }
    if (held != 0) line(d, buf[0..held]);
}

/// The interface of Linux's default route of one family, with its number and flags.
fn linuxDefaultInterface(v6: bool) Error!Interface {
    var d: DefaultRoute = .{};
    if (v6) try scanRoutes("/proc/net/ipv6_route", &d, DefaultRoute.lineV6) else try scanRoutes("/proc/net/route", &d, DefaultRoute.lineV4);
    return interfaceNamed(d.name() orelse return error.NoRoute);
}

/// The interface named `name`, with its number and flags.
pub fn interfaceNamed(name: []const u8) Error!Interface {
    var z: [c.IFNAMESIZE:0]u8 = @splat(0);
    if (name.len == 0 or name.len > c.IFNAMESIZE - 1) return error.NoRoute;
    @memcpy(z[0..name.len], name);
    const index = c.if_nametoindex(&z);
    if (index <= 0) return error.NoRoute;
    return interfaceByIndex(@intCast(index));
}

/// A stand-in for the default route's interface, for a test that needs a tunnel or a route this
/// Mac does not have. Read only in tests.
pub var test_default_interface: ?*const fn (v6: bool) Error!Interface = null;

/// The interface of the default route, IPv4 or IPv6.
pub fn defaultInterface(v6: bool) Error!Interface {
    if (builtin.is_test) {
        if (test_default_interface) |f| return f(v6);
    }
    if (is_linux) return linuxDefaultInterface(v6);
    return routeInterface(if (v6) .{ .ip6 = @splat(0), .port = 0 } else .{ .ip = 0, .port = 0 });
}

/// Binds `fd` to the interface of the default route of its family, so that the kernel sends
/// every packet of it by that interface whatever more specific route a VPN added. Fails, and
/// the socket must not be used, when there is no default route or it leaves by a tunnel.
/// Elsewhere than macOS and Linux, where the boundary does not ship, it binds nothing.
pub fn bindToDefault(fd: net.Fd, v6: bool) Error!void {
    if (!is_darwin and !is_linux) return;
    const ifi = try defaultInterface(v6);
    if (isTunnel(ifi.name(), ifi.flags)) return error.TunnelDefault;
    return bindTo(fd, v6, &ifi);
}

/// Binds `fd`, a socket of the family `v6` says, to the interface `ifi`: by its number on
/// macOS, by its name on Linux.
fn bindTo(fd: net.Fd, v6: bool, ifi: *const Interface) Error!void {
    if (is_linux) {
        const name = ifi.name();
        if (c.setsockopt(fd, c.SOL.SOCKET, std.os.linux.SO.BINDTODEVICE, name.ptr, @intCast(name.len)) != 0) return error.BindFailed;
        return;
    }
    const index: c_int = @intCast(ifi.index);
    const rc = if (v6)
        c.setsockopt(fd, c.IPPROTO.IPV6, ipv6_bound_if, &index, @sizeOf(c_int))
    else
        c.setsockopt(fd, c.IPPROTO.IP, ip_bound_if, &index, @sizeOf(c_int));
    if (rc != 0) return error.BindFailed;
}

// ---- Addresses never reached ----------------------------------------------------------------

/// Whether the boundary refuses to connect to `a`, whoever named it: an address no name may open
/// (`net.isPublic`: private, shared, loopback, link-local and cloud metadata, Azure's WireServer
/// `168.63.129.16/32`, NAT64, 6to4, `198.18.0.0/15`, `192.0.0.0/24`, multicast, unspecified,
/// broadcast, an IPv4-mapped one by the IPv4 address it carries), one of this Mac's own addresses,
/// or one on a network it is attached to (`host-networks`).
pub fn isDeniedIp(a: net.Address) bool {
    if (!net.isPublic(a)) return true;
    return host_addrs.contains(a);
}

/// How stale this Mac's own addresses may be: they change when it joins a network.
const host_addrs_ttl_ms = 1000;
const host_addrs_max = 256;

/// An address of this Mac and the network it is attached to, in 16 bytes (an IPv4 one
/// IPv4-mapped, its length counted from the mapped prefix: an IPv4 /24 is 120).
pub const HostPrefix = struct {
    addr: [16]u8,
    bits: u8,

    fn contains(p: HostPrefix, want: [16]u8) bool {
        const full = p.bits / 8;
        if (!std.mem.eql(u8, p.addr[0..full], want[0..full])) return false;
        const rest: u3 = @intCast(p.bits % 8);
        if (rest == 0) return true;
        const mask: u8 = @as(u8, 0xff) << @intCast(8 - @as(u4, rest));
        return p.addr[full] & mask == want[full] & mask;
    }
};

/// Reads this Mac's addresses into `out`; null when they could not be read, or not all of them.
pub const HostReader = *const fn (out: []HostPrefix) ?usize;

/// This Mac's addresses and the networks it is attached to, read again once a second. While
/// they are not known, every address may be one of them, and is refused: before the first read,
/// and whenever a read fails or finds more than it can hold.
const HostAddrs = struct {
    mutex: c.pthread_mutex_t = .{},
    prefixes: [host_addrs_max]HostPrefix = undefined,
    len: usize = 0,
    valid: bool = false,
    /// When they were last read, on the monotonic clock.
    read_at: i64 = 0,
    reader: HostReader = readInterfaces,

    fn contains(h: *HostAddrs, a: net.Address) bool {
        const want = as16(a);
        _ = c.pthread_mutex_lock(&h.mutex);
        defer _ = c.pthread_mutex_unlock(&h.mutex);
        const now = net.monotonicMs();
        if (!h.valid or now - h.read_at >= host_addrs_ttl_ms) {
            var got: [host_addrs_max]HostPrefix = undefined;
            if (h.reader(&got)) |n| {
                @memcpy(h.prefixes[0..n], got[0..n]);
                h.len = n;
                h.valid = true;
                h.read_at = now;
            } else {
                h.valid = false;
            }
        }
        if (!h.valid) return true;
        for (h.prefixes[0..h.len]) |p| {
            if (p.contains(want)) return true;
        }
        return false;
    }
};

/// How many leading bits of `mask` are set.
fn leadingOnes(mask: []const u8) u8 {
    var n: u8 = 0;
    for (mask) |b| {
        if (b == 0xff) {
            n += 8;
            continue;
        }
        n += @clz(~b);
        break;
    }
    return n;
}

/// Each address of each interface, with the network its netmask names. A loopback or point to
/// point interface, or one with no netmask, gives its address alone.
fn readInterfaces(out: []HostPrefix) ?usize {
    var list: ?*ifaddrs = null;
    if (getifaddrs(&list) != 0) return null;
    defer freeifaddrs(list);
    var n: usize = 0;
    var it = list;
    while (it) |ifa| : (it = ifa.next) {
        const sa = ifa.addr orelse continue;
        const alone = ifa.flags & (0x8 | iff_pointopoint) != 0; // IFF_LOOPBACK, IFF_POINTOPOINT
        var p: HostPrefix = undefined;
        switch (sa.family) {
            c.AF.INET => {
                p.addr = as16(.{ .ip = @as(*const c.sockaddr.in, @ptrCast(@alignCast(sa))).addr, .port = 0 });
                const ones: u8 = if (ifa.netmask) |m| leadingOnes(std.mem.asBytes(&@as(*const c.sockaddr.in, @ptrCast(@alignCast(m))).addr)) else 0;
                p.bits = if (alone or ones == 0) 128 else 96 + @as(u8, @min(ones, 32));
            },
            c.AF.INET6 => {
                p.addr = @as(*const c.sockaddr.in6, @ptrCast(@alignCast(sa))).addr;
                const ones: u8 = if (ifa.netmask) |m| leadingOnes(&@as(*const c.sockaddr.in6, @ptrCast(@alignCast(m))).addr) else 0;
                p.bits = if (alone or ones == 0) 128 else @as(u8, @min(ones, 128));
            },
            else => continue,
        }
        // More addresses than room: the ones past it are not known, so none are trusted.
        if (n == out.len) return null;
        out[n] = p;
        n += 1;
    }
    return n;
}

var host_addrs: HostAddrs = .{};

/// `a` as 16 bytes: an IPv4 address IPv4-mapped, so both forms compare equal.
pub fn as16(a: net.Address) [16]u8 {
    if (a.ip6) |b| return b;
    var out: [16]u8 = @splat(0);
    out[10] = 0xff;
    out[11] = 0xff;
    out[12..16].* = @bitCast(a.ip);
    return out;
}

// ---- Tests ------------------------------------------------------------------------------------

const testing = std.testing;

test "tunnels are known by their flag or their name" {
    for ([_][]const u8{ "utun3", "ipsec0", "ppp0", "gpd0", "tun1", "tap0", "gif0", "stf0" }) |n| {
        try testing.expect(isTunnel(n, 0));
    }
    try testing.expect(isTunnel("en9", iff_pointopoint));
    for ([_][]const u8{ "en0", "en1", "bridge0", "lo0", "eth0", "enp3s0", "wlan0", "lo" }) |n| try testing.expect(!isTunnel(n, 0x8843));
    // Linux's own: ZeroTier's interface is not point to point, and is known by its name.
    if (is_linux) {
        for ([_][]const u8{ "wg0", "tailscale0", "ztabcdef12", "sit1", "gre1", "vti0", "ip6tnl0" }) |n| try testing.expect(isTunnel(n, 0));
    }
}

test "the routing table names the interface a destination leaves by" {
    // The routing socket is macOS's: elsewhere there is nothing to read.
    if (!is_darwin) return;
    // 127.0.0.1 leaves by the loopback interface on every Mac: the RTM_GET is written and its
    // answer read back, by sequence number and process.
    const lo = try routeInterface(net.Address.loopback(0));
    try testing.expectEqualStrings("lo0", lo.name());
    try testing.expect(lo.index != 0);
    try testing.expect(lo.flags & 0x8 != 0); // IFF_LOOPBACK
    const lo6 = try routeInterface(.{ .ip6 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .port = 0 });
    try testing.expectEqualStrings("lo0", lo6.name());
}

fn fakeTunnel(_: bool) Error!Interface {
    var i: Interface = .{ .index = 1, .flags = iff_pointopoint };
    @memcpy(i.name_buf[0..5], "utun4");
    i.name_len = 5;
    return i;
}

fn fakeNoRoute(_: bool) Error!Interface {
    return error.NoRoute;
}

test "a socket is not bound, and must not be used, when the default route is a tunnel or missing" {
    if (!is_darwin and !is_linux) return;
    defer test_default_interface = null;
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try testing.expect(fd >= 0);
    defer net.close(fd);
    test_default_interface = fakeTunnel;
    try testing.expectError(error.TunnelDefault, bindToDefault(fd, false));
    try testing.expectError(error.TunnelDefault, bindToDefault(fd, true));
    test_default_interface = fakeNoRoute;
    try testing.expectError(error.NoRoute, bindToDefault(fd, false));
    // A real interface that is no tunnel: the socket is bound to it.
    test_default_interface = null;
    const lo = if (is_linux) try interfaceNamed("lo") else try routeInterface(net.Address.loopback(0));
    try testing.expect(!isTunnel(lo.name(), lo.flags));
    try bindTo(fd, false, &lo);
}

test "the default route is the one of the lowest metric the kernel lists, and a list that does not read gives none" {
    const v4 =
        "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT                                                       \n" ++
        "wlan0\t00000000\t0101A8C0\t0003\t0\t0\t600\t00000000\t0\t0\t0\n" ++
        "eth0\t00000000\t0102A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n" ++
        "eth1\t00000000\t0103A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n" ++
        "down0\t00000000\t0104A8C0\t0002\t0\t0\t1\t00000000\t0\t0\t0\n" ++
        "none0\t00000000\t00000000\t0201\t0\t0\t2\t00000000\t0\t0\t0\n" ++
        "eth0\t0002A8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0\n" ++
        "tun0\t00000000\t00000000\t0001\t0\t0\t50\t00000080\t0\t0\t0\n";
    var d: DefaultRoute = .{};
    var lines = std.mem.splitScalar(u8, v4, '\n');
    while (lines.next()) |line| d.lineV4(line);
    // Not the one that is down, the one that refuses, nor the half of the addresses a VPN took.
    try testing.expectEqualStrings("eth0", d.name().?);

    // No default route among the routes: none, and a list of nothing likewise.
    d = .{};
    d.lineV4("Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT");
    d.lineV4("eth0\t0002A8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0");
    d.lineV4("");
    try testing.expect(d.name() == null);
    try testing.expect(!d.unread);
    // A line cut short, or a number that is none: the route found before it is not trusted.
    for ([_][]const u8{
        "eth9\t00000000\t0102A8C0\t0003\t0\t0",
        "eth9\t00000000\t0102A8C0\tzzzz\t0\t0\t100\t00000000\t0\t0\t0",
        "eth9\t00000000\t0102A8C0\t0003\t0\t0\tmany\t00000000\t0\t0\t0",
        "an-interface-name-too-long\t00000000\t0102A8C0\t0003\t0\t0\t1\t00000000\t0\t0\t0",
    }) |bad| {
        d = .{};
        d.lineV4("eth0\t00000000\t0102A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0");
        d.lineV4(bad);
        try testing.expect(d.name() == null);
    }

    const v6 =
        "fe800000000000000000000000000000 40 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001     eth0\n" ++
        "00000000000000000000000000000000 00 00000000000000000000000000000000 00 fe800000000000000000000000000001 00000400 00000002 00000000 00000003     eth0\n" ++
        "00000000000000000000000000000000 00 00000000000000000000000000000000 00 fe800000000000000000000000000001 00000064 00000002 00000000 00000003      wg0\n" ++
        "00000000000000000000000000000000 00 20010db8000000000000000000000000 20 fe800000000000000000000000000001 00000001 00000002 00000000 00000003     src0\n" ++
        "00000000000000000000000000000000 00 00000000000000000000000000000000 00 00000000000000000000000000000000 ffffffff 00000001 00000000 00200200       lo\n";
    d = .{};
    lines = std.mem.splitScalar(u8, v6, '\n');
    while (lines.next()) |line| d.lineV6(line);
    // The metric is hexadecimal: 0x64 comes before 0x400. The route for one source's packets is
    // not the default route.
    try testing.expectEqualStrings("wg0", d.name().?);
    // A host with no way out for IPv6 lists only the route that refuses: no default route.
    d = .{};
    d.lineV6("00000000000000000000000000000000 00 00000000000000000000000000000000 00 00000000000000000000000000000000 ffffffff 00000001 00000000 00200200       lo");
    try testing.expect(d.name() == null);
    try testing.expect(!d.unread);
    d.lineV6("00000000000000000000000000000000 00 00000000000000000000000000000000 00");
    try testing.expect(d.unread);
}

test "on Linux the default route read from the kernel names an interface of this host, and a socket binds to it" {
    if (!is_linux) return;
    for ([_]bool{ false, true }) |v6| {
        const ifi = defaultInterface(v6) catch |err| switch (err) {
            // A host with no way out for this family: nothing to bind to.
            error.NoRoute => continue,
            error.TunnelDefault, error.BindFailed => return err,
        };
        try testing.expect(ifi.index != 0);
        try testing.expect(ifi.name().len != 0);
        try testing.expect(!std.mem.eql(u8, ifi.name(), "lo"));
        const same = try interfaceNamed(ifi.name());
        try testing.expectEqual(ifi.index, same.index);
        const fd = c.socket(if (v6) c.AF.INET6 else c.AF.INET, c.SOCK.STREAM, 0);
        try testing.expect(fd >= 0);
        defer net.close(fd);
        if (bindToDefault(fd, v6)) |_| {
            // The kernel says the socket is bound to that interface.
            var name: [c.IFNAMESIZE]u8 = @splat(0);
            var len: c.socklen_t = name.len;
            try testing.expectEqual(@as(c_int, 0), c.getsockopt(fd, c.SOL.SOCKET, std.os.linux.SO.BINDTODEVICE, &name, &len));
            try testing.expectEqualStrings(ifi.name(), std.mem.sliceTo(&name, 0));
        } else |err| switch (err) {
            // This host leaves by a VPN: nothing is bound, and nothing would be sent.
            error.TunnelDefault => try testing.expect(isTunnel(ifi.name(), ifi.flags)),
            error.NoRoute, error.BindFailed => return err,
        }
    }
    try testing.expectError(error.NoRoute, interfaceNamed("no-such-if0"));
    try testing.expectError(error.NoRoute, interfaceNamed(""));
}

test "addresses the boundary never connects to" {
    const v6 = struct {
        fn of(text: []const u8) net.Address {
            const a = std.Io.net.Ip6Address.parse(text, 443) catch unreachable;
            return .{ .ip6 = a.bytes, .port = 443 };
        }
    };
    for ([_][]const u8{
        "10.0.0.1:443",    "172.16.5.4:443",  "192.168.0.1:443", "127.0.0.1:443",  "169.254.169.254:80",
        "100.64.0.1:443",  "100.127.0.1:443", "198.18.0.1:443",  "198.19.1.1:443", "192.0.0.170:443",
        "192.0.0.171:443", "224.0.0.251:53",  "239.1.1.1:443",   "0.0.0.0:443",    "255.255.255.255:443",
        "240.0.0.1:443",
    }) |t| try testing.expect(isDeniedIp(net.Address.parse(t).?));
    for ([_][]const u8{
        "fc00::1",         "fd00:1::1",        "fe80::1",           "::1",                    "::",
        "64:ff9b::a00:1",  "64:ff9b::101:101", "64:ff9b:1::1",      "2002:c000:201::1",       "ff02::1",
        "::ffff:10.0.0.1", "::ffff:127.0.0.1", "::ffff:198.18.0.1", "::ffff:169.254.169.254",
    }) |t| try testing.expect(isDeniedIp(v6.of(t)));
    for ([_][]const u8{ "1.1.1.1:443", "198.20.0.1:443", "100.128.0.1:443", "8.8.8.8:53" }) |t| {
        try testing.expect(!isDeniedIp(net.Address.parse(t).?));
    }
    try testing.expect(!isDeniedIp(v6.of("2606:4700::1111")));
    try testing.expect(!isDeniedIp(v6.of("::ffff:1.1.1.1")));
}

test "this Mac's own addresses are refused, whatever range they are in" {
    // Every address of every interface, read the way `isDeniedIp` reads them: each is refused.
    var list: ?*ifaddrs = null;
    try testing.expectEqual(@as(c_int, 0), getifaddrs(&list));
    defer freeifaddrs(list);
    var seen: usize = 0;
    var it = list;
    while (it) |ifa| : (it = ifa.next) {
        const sa = ifa.addr orelse continue;
        const a: net.Address = switch (sa.family) {
            c.AF.INET => .{ .ip = @as(*const c.sockaddr.in, @ptrCast(@alignCast(sa))).addr, .port = 0 },
            c.AF.INET6 => .{ .ip6 = @as(*const c.sockaddr.in6, @ptrCast(@alignCast(sa))).addr, .port = 0 },
            else => continue,
        };
        try testing.expect(isDeniedIp(a));
        seen += 1;
    }
    try testing.expect(seen > 0);
}

/// A stand-in for this Mac's interfaces, for the tests of the snapshot.
const FakeHost = struct {
    var entries: []const HostPrefix = &.{};
    var fail = false;
    var reads: usize = 0;

    fn read(out: []HostPrefix) ?usize {
        reads += 1;
        if (fail or entries.len > out.len) return null;
        @memcpy(out[0..entries.len], entries);
        return entries.len;
    }

    fn v6(text: []const u8) net.Address {
        const a = std.Io.net.Ip6Address.parse(text, 0) catch return .{ .ip = 0, .port = 0 };
        return .{ .ip6 = a.bytes, .port = 0 };
    }

    /// Runs `body` with the fake reader in place of the interfaces, and puts them back after.
    fn with(comptime body: fn () anyerror!void) !void {
        _ = c.pthread_mutex_lock(&host_addrs.mutex);
        host_addrs.reader = read;
        host_addrs.valid = false;
        _ = c.pthread_mutex_unlock(&host_addrs.mutex);
        defer {
            _ = c.pthread_mutex_lock(&host_addrs.mutex);
            host_addrs.reader = readInterfaces;
            host_addrs.valid = false;
            _ = c.pthread_mutex_unlock(&host_addrs.mutex);
            entries = &.{};
            fail = false;
        }
        try body();
    }

    /// Makes the snapshot stale, so the next check reads again.
    fn expire() void {
        _ = c.pthread_mutex_lock(&host_addrs.mutex);
        host_addrs.read_at -= host_addrs_ttl_ms + 1;
        _ = c.pthread_mutex_unlock(&host_addrs.mutex);
    }
};

test "a device on a network this Mac is attached to is refused, one off it is not" {
    try FakeHost.with(struct {
        fn run() !void {
            // A LAN with public IPv6 addresses, /64: the Mac's address and its network.
            const entries = [_]HostPrefix{
                .{ .addr = as16(FakeHost.v6("2a00:1450:1234:5678::1")), .bits = 64 },
                .{ .addr = as16(net.Address.parse("203.0.114.7:0") orelse return error.TestUnexpectedResult), .bits = 96 + 24 },
            };
            FakeHost.entries = &entries;
            try testing.expect(isDeniedIp(FakeHost.v6("2a00:1450:1234:5678::1")));
            try testing.expect(isDeniedIp(net.Address.parse("203.0.114.200:443") orelse return error.TestUnexpectedResult));
            try testing.expect(!isDeniedIp(net.Address.parse("203.0.115.1:443") orelse return error.TestUnexpectedResult));
            try testing.expect(isDeniedIp(FakeHost.v6("2a00:1450:1234:5678::2")));
            try testing.expect(!isDeniedIp(FakeHost.v6("2a00:1450:1234:5679::2")));
        }
    }.run);
}

test "a snapshot that cannot be read again, or not whole, refuses every address until one can" {
    try FakeHost.with(struct {
        fn run() !void {
            const public = net.Address.parse("203.0.114.7:0") orelse return error.TestUnexpectedResult;
            const entries = [_]HostPrefix{.{ .addr = as16(FakeHost.v6("2a00:1450:1234:5678::1")), .bits = 64 }};
            FakeHost.entries = &entries;
            try testing.expect(!isDeniedIp(public));
            // Stale, and the read fails: refused.
            FakeHost.expire();
            FakeHost.fail = true;
            try testing.expect(isDeniedIp(public));
            // Read again whole: allowed again.
            FakeHost.fail = false;
            try testing.expect(!isDeniedIp(public));
            // Stale, and more addresses than the snapshot holds: refused.
            var many: [host_addrs_max + 1]HostPrefix = undefined;
            for (&many, 0..) |*m, i| m.* = .{ .addr = as16(.{ .ip = net.ipv4(8, 9, @intCast(i >> 8), @intCast(i & 0xff)), .port = 0 }), .bits = 128 };
            FakeHost.entries = &many;
            FakeHost.expire();
            try testing.expect(isDeniedIp(public));
            try testing.expect(isDeniedIp(public));
        }
    }.run);
}

test "this Mac's own public address is refused" {
    try FakeHost.with(struct {
        fn run() !void {
            const public = net.Address.parse("203.0.114.7:0") orelse return error.TestUnexpectedResult;
            try testing.expect(!isDeniedIp(public));
            FakeHost.expire();
            const entries = [_]HostPrefix{.{ .addr = as16(public), .bits = 128 }};
            FakeHost.entries = &entries;
            try testing.expect(isDeniedIp(public));
        }
    }.run);
}

test "a dial says whether the default route is a tunnel or missing" {
    if (!is_darwin and !is_linux) return;
    defer test_default_interface = null;
    const public = net.Address.parse("1.1.1.1:443") orelse return error.TestUnexpectedResult;
    test_default_interface = fakeTunnel;
    try testing.expectError(error.TunnelDefault, net.connectTcp(public, 100));
    test_default_interface = fakeNoRoute;
    try testing.expectError(error.NoRoute, net.connectTcp(public, 100));
    try testing.expectError(error.NoRoute, net.udpSocket(public, .{}));
}
