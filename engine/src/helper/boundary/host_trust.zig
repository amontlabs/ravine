//! Which authorities a host's certificate is checked against: the file of roots the policy names
//! and, on a Mac whose file is the system's own, the roots of Apple's that macOS trusts.
//!
//! `/etc/ssl/cert.pem` comes with macOS and lacks roots macOS itself trusts, so a host every other
//! program of the Mac reaches would be refused by the file alone. The roots are not copied out of
//! the system's list: macOS holds some of them to some uses only, and nothing public says which. It
//! is asked about each chain instead, and names the root it trusts that chain by. The TLS library
//! then makes its own whole check with that root (`tlsglue.c`).

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net.zig");
const tls = @import("tls.zig");
const c = std.c;

const is_darwin = builtin.os.tag.isDarwin();

/// The file of roots macOS comes with.
const mac_file = "/etc/ssl/cert.pem";

/// A context for the side that faces the host, trusting `roots`. Another file than the system's own
/// is one somebody chose, and is all there is to trust.
pub fn clientCtx(roots: [:0]const u8, err: *[200]u8) ?*tls.Ctx {
    const ctx = tls.stls_ctx_new(0, roots.ptr, 0, err, err.len) orelse return null;
    if (is_darwin and std.mem.eql(u8, roots, mac_file)) tls.stls_ctx_set_root_finder(ctx, appleRoot);
    return ctx;
}

/// The context for the side that faces the hosts, which a boundary may start without: on a Mac the
/// roots come from macOS's own services, which take a while to give them. A connection that needs it
/// before then waits, and none goes on without it.
pub const HostSide = struct {
    /// Null until it is given, and from then on when there is none to have.
    ctx: std.atomic.Value(?*tls.Ctx) = .init(null),
    /// A pipe nothing is written to: its writing end is closed once `ctx` is what it stays, which
    /// ends every wait on the other. -1 when nothing is awaited.
    read_fd: net.Fd = -1,
    write_fd: net.Fd = -1,

    /// One that takes `ctx` over and never waits.
    pub fn ready(ctx: *tls.Ctx) HostSide {
        return .{ .ctx = .init(ctx) };
    }

    /// One whose context `give` brings.
    pub fn awaited() error{NoPipe}!HostSide {
        var ends: [2]net.Fd = undefined;
        if (!net.pipeCloexec(&ends)) return error.NoPipe;
        return .{ .read_fd = ends[0], .write_fd = ends[1] };
    }

    /// Brings the context of one that is awaited, once, and takes it over. Null when no roots can be
    /// had: each connection that needs it is refused.
    pub fn give(h: *HostSide, ctx: ?*tls.Ctx) void {
        h.ctx.store(ctx, .release);
        net.close(h.write_fd);
        h.write_fd = -1;
    }

    /// The context, waited for at most `timeout_ms`, or until `cancel` or `also` ends the wait as they
    /// end those of `net`.
    pub fn get(h: *const HostSide, timeout_ms: i32, cancel: net.Fd, also: net.Fd) (net.Error || error{NotSetUp})!*tls.Ctx {
        return h.getUntil(net.deadlineIn(timeout_ms), cancel, also);
    }

    /// As `get`, bounded by an absolute monotonic `deadline` in milliseconds.
    pub fn getUntil(h: *const HostSide, deadline: i64, cancel: net.Fd, also: net.Fd) (net.Error || error{NotSetUp})!*tls.Ctx {
        if (h.ctx.load(.acquire)) |ctx| return ctx;
        if (h.read_fd < 0) return error.NotSetUp;
        net.waitUntilEither(h.read_fd, true, deadline, cancel, also) catch |err| switch (err) {
            error.TimedOut => if (h.ctx.load(.acquire)) |ctx| return ctx else return error.TimedOut,
            else => |e| return e,
        };
        return h.ctx.load(.acquire) orelse error.NotSetUp;
    }

    /// Frees it, once no connection asks for it and nobody gives it.
    pub fn deinit(h: *HostSide) void {
        if (h.ctx.load(.acquire)) |ctx| tls.stls_ctx_free(ctx);
        for ([_]net.Fd{ h.read_fd, h.write_fd }) |fd| if (fd >= 0) net.close(fd);
        h.* = .{};
    }
};

const Ref = ?*const anyopaque;

/// What is used of CoreFoundation and Security.framework, opened at run time as the engine does: a
/// build off a Mac needs neither.
const Apple = struct {
    CFRelease: *const fn (Ref) callconv(.c) void,
    CFStringCreateWithCString: *const fn (Ref, [*:0]const u8, u32) callconv(.c) Ref,
    CFDataCreate: *const fn (Ref, [*]const u8, isize) callconv(.c) Ref,
    CFDataGetLength: *const fn (Ref) callconv(.c) isize,
    CFDataGetBytePtr: *const fn (Ref) callconv(.c) ?[*]const u8,
    CFDateCreate: *const fn (Ref, f64) callconv(.c) Ref,
    CFArrayCreate: *const fn (Ref, [*]const Ref, isize, *const anyopaque) callconv(.c) Ref,
    CFArrayGetCount: *const fn (Ref) callconv(.c) isize,
    CFArrayGetValueAtIndex: *const fn (Ref, isize) callconv(.c) Ref,
    CFEqual: *const fn (Ref, Ref) callconv(.c) u8,
    kCFTypeArrayCallBacks: *const anyopaque,

    SecCertificateCreateWithData: *const fn (Ref, Ref) callconv(.c) Ref,
    SecCertificateCopyData: *const fn (Ref) callconv(.c) Ref,
    SecPolicyCreateSSL: *const fn (u8, Ref) callconv(.c) Ref,
    SecTrustCreateWithCertificates: *const fn (Ref, Ref, *Ref) callconv(.c) i32,
    SecTrustSetNetworkFetchAllowed: *const fn (Ref, u8) callconv(.c) i32,
    SecTrustSetVerifyDate: *const fn (Ref, Ref) callconv(.c) i32,
    SecTrustEvaluateWithError: *const fn (Ref, ?*Ref) callconv(.c) bool,
    SecTrustGetTrustResult: *const fn (Ref, *u32) callconv(.c) i32,
    SecTrustCopyCertificateChain: *const fn (Ref) callconv(.c) Ref,
    SecTrustCopyAnchorCertificates: *const fn (*Ref) callconv(.c) i32,

    fn open() ?Apple {
        const cf = c.dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", .{ .LAZY = true }) orelse return null;
        const sec = c.dlopen("/System/Library/Frameworks/Security.framework/Security", .{ .LAZY = true }) orelse return null;
        var a: Apple = undefined;
        const info = @typeInfo(Apple).@"struct";
        inline for (info.field_names) |name| {
            const from = if (comptime std.mem.startsWith(u8, name, "Sec")) sec else cf;
            @field(a, name) = @ptrCast(@alignCast(c.dlsym(from, name) orelse return null));
        }
        return a;
    }
};

const utf8: u32 = 0x08000100;
/// `kSecTrustResultUnspecified`: trusted by the system's own list. A chain trusted because someone
/// added a certificate to a keychain is `kSecTrustResultProceed`.
const trusted_by_the_system: u32 = 4;
/// Seconds from 1970 to 2001, where CoreFoundation counts from.
const cf_epoch = 978307200;

/// The root of Apple's list that macOS trusts these certificates by, for a TLS server named `host`
/// (`tls.RootFinder`). A root someone added to a keychain is not one. Nothing is fetched.
fn appleRoot(host: [*:0]const u8, at: i64, certs: [*]const [*]const u8, lens: [*]const usize, n: usize, out: [*]u8, out_cap: usize) callconv(.c) usize {
    // The frameworks stay loaded: opening them again only finds them.
    const a = Apple.open() orelse return 0;
    var sent: [16]Ref = undefined;
    var made: usize = 0;
    defer for (sent[0..made]) |cert| a.CFRelease(cert);
    for (certs[0..@min(n, sent.len)], lens[0..@min(n, sent.len)]) |der, len| {
        const data = a.CFDataCreate(null, der, @intCast(len)) orelse return 0;
        defer a.CFRelease(data);
        sent[made] = a.SecCertificateCreateWithData(null, data) orelse return 0;
        made += 1;
    }
    const chain = a.CFArrayCreate(null, &sent, @intCast(made), a.kCFTypeArrayCallBacks) orelse return 0;
    defer a.CFRelease(chain);
    const name = a.CFStringCreateWithCString(null, host, utf8) orelse return 0;
    defer a.CFRelease(name);
    const policy = a.SecPolicyCreateSSL(1, name) orelse return 0;
    defer a.CFRelease(policy);
    var trust: Ref = null;
    if (a.SecTrustCreateWithCertificates(chain, policy, &trust) != 0) return 0;
    defer a.CFRelease(trust);
    if (a.SecTrustSetNetworkFetchAllowed(trust, 0) != 0) return 0;
    if (at != 0) {
        const date = a.CFDateCreate(null, @floatFromInt(at - cf_epoch)) orelse return 0;
        defer a.CFRelease(date);
        if (a.SecTrustSetVerifyDate(trust, date) != 0) return 0;
    }
    if (!a.SecTrustEvaluateWithError(trust, null)) return 0;
    var result: u32 = 0;
    if (a.SecTrustGetTrustResult(trust, &result) != 0 or result != trusted_by_the_system) return 0;

    const path = a.SecTrustCopyCertificateChain(trust) orelse return 0;
    defer a.CFRelease(path);
    const count = a.CFArrayGetCount(path);
    if (count < 1) return 0;
    const root = a.CFArrayGetValueAtIndex(path, count - 1);
    if (!isApples(&a, root)) return 0;
    const der = a.SecCertificateCopyData(root) orelse return 0;
    defer a.CFRelease(der);
    const len: usize = @intCast(a.CFDataGetLength(der));
    const bytes = a.CFDataGetBytePtr(der) orelse return 0;
    if (len > out_cap) return 0;
    @memcpy(out[0..len], bytes[0..len]);
    return len;
}

/// Apple's list of roots, read once and kept: reading it takes 40 ms, and judging a chain takes 1. An
/// update of macOS that drops a root still counts at once, since macOS judges every chain itself.
var apple_list: std.atomic.Value(Ref) = .init(null);

/// Whether `root` is in the list of roots macOS comes with.
fn isApples(a: *const Apple, root: Ref) bool {
    const list = apple_list.load(.acquire) orelse read: {
        var fresh: Ref = null;
        if (a.SecTrustCopyAnchorCertificates(&fresh) != 0) return false;
        // Two connections may read it at once: the first to finish is kept.
        const kept = apple_list.cmpxchgStrong(null, fresh, .acq_rel, .acquire) orelse break :read fresh;
        a.CFRelease(fresh);
        break :read kept;
    };
    for (0..@intCast(a.CFArrayGetCount(list))) |i| {
        if (a.CFEqual(a.CFArrayGetValueAtIndex(list, @intCast(i)), root) != 0) return true;
    }
    return false;
}
