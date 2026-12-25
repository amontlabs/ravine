//! The roots a computer's boundary trusts on a Mac: those macOS itself ships.
//!
//! `/etc/ssl/cert.pem` is OpenSSL's file, which no program of the Mac relies on: it lacks roots the
//! Mac trusts, and a host whose chain ends at one of them could be reached until its traffic was
//! read, then never. `read` asks Security.framework for the certificates of the system's own trust
//! settings (`SystemRootCertificates.keychain`), and leaves out each one a setting marks as not
//! trusted for a TLS server, whether macOS, an administrator or the person who uses the Mac said
//! so. A root somebody added to a keychain is never among them: only the system's domain is
//! listed, and the two others only take away.
//!
//! The answer comes from the framework and the services behind it, which may be slow or never
//! answer, so `Load` asks on a thread of its own and is waited for a bounded time.

const std = @import("std");
const io = @import("io");
const sys = io.sys;
const macos = io.macos;
const pemOf = @import("managed_net.zig").pemOf;

const Ref = macos.CFTypeRef;

/// More roots, or a larger one, than any system ships: past either the answer is not used.
pub const roots_max = 1024;
pub const root_bytes_max = 16 * 1024;

pub const Error = error{
    OutOfMemory,
    /// The framework did not open, or refused to say what the system trusts.
    Unavailable,
    /// More or larger certificates than a system ships.
    TooLarge,
    /// The system names no root: a boundary that trusts nothing reaches nothing.
    NoRoots,
    /// No answer in the time given.
    TimedOut,
};

/// What gives the roots, as PEM text the caller frees with `gpa`.
pub const ReadFn = *const fn (gpa: std.mem.Allocator) Error![]u8;

/// One entry of a certificate's trust settings, as far as a TLS server's certificate goes.
pub const Setting = struct {
    /// It is for every use, or for TLS.
    tls: bool,
    /// `kSecTrustSettingsResult`; an entry without one says the root is trusted.
    result: i32 = trust_root,
};

pub const trust_root: i32 = 1;
pub const trust_as_root: i32 = 2;
pub const deny: i32 = 3;
pub const unspecified: i32 = 4;

/// Whether the system's own settings trust a root for a TLS server: an empty list trusts it for
/// everything, any other only by an entry that does, and no entry may deny it.
pub fn trusted(settings: []const Setting) bool {
    if (settings.len == 0) return true;
    var any = false;
    for (settings) |s| {
        if (!s.tls) continue;
        if (s.result == deny) return false;
        if (s.result == trust_root or s.result == trust_as_root) any = true;
    }
    return any;
}

/// Whether settings a person or an administrator made take a root away for a TLS server.
pub fn denied(settings: []const Setting) bool {
    for (settings) |s| if (s.tls and s.result == deny) return true;
    return false;
}

const Domain = enum(u32) { user = 0, admin = 1, system = 2 };

const err_no_settings: macos.OSStatus = -25263;
const err_not_found: macos.OSStatus = -25300;

/// The functions of Security.framework only this file calls.
const Trust = struct {
    SecTrustSettingsCopyCertificates: *const fn (u32, *Ref) callconv(.c) macos.OSStatus,
    SecTrustSettingsCopyTrustSettings: *const fn (Ref, u32, *Ref) callconv(.c) macos.OSStatus,
    SecCertificateCopyData: *const fn (Ref) callconv(.c) Ref,
    SecPolicyCopyProperties: *const fn (Ref) callconv(.c) Ref,
    kSecPolicyOid: *const Ref,
    kSecPolicyAppleSSL: *const Ref,

    fn open() Error!Trust {
        // Never closed: the framework stays, as `macos.frameworks` keeps it, for the process.
        var lib = std.DynLib.open("/System/Library/Frameworks/Security.framework/Security") catch return error.Unavailable;
        var t: Trust = undefined;
        const info = @typeInfo(Trust).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            @field(t, name) = lib.lookup(T, name) orelse return error.Unavailable;
        }
        return t;
    }
};

const Keys = struct { policy: Ref, result: Ref };

/// The roots macOS ships and trusts for a TLS server, as PEM text.
pub fn read(gpa: std.mem.Allocator) Error![]u8 {
    if (!sys.is_darwin) return error.Unavailable;
    const f = try macos.frameworks();
    const t = try Trust.open();
    const policy_key = try f.string("kSecTrustSettingsPolicy");
    defer f.CFRelease(policy_key);
    const result_key = try f.string("kSecTrustSettingsResult");
    defer f.CFRelease(result_key);
    const keys: Keys = .{ .policy = policy_key, .result = result_key };

    var list: Ref = null;
    if (t.SecTrustSettingsCopyCertificates(@backingInt(Domain.system), &list) != 0) return error.Unavailable;
    const certs = list orelse return error.Unavailable;
    defer f.CFRelease(certs);
    const count = f.CFArrayGetCount(certs);
    if (count > roots_max) return error.TooLarge;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: macos.CFIndex = 0;
    while (i < count) : (i += 1) {
        const cert = f.CFArrayGetValueAtIndex(certs, i);
        if (!serves(f, &t, &keys, cert)) continue;
        const data = t.SecCertificateCopyData(cert) orelse return error.Unavailable;
        defer f.CFRelease(data);
        const len = std.math.cast(usize, f.CFDataGetLength(data)) orelse return error.Unavailable;
        if (len > root_bytes_max) return error.TooLarge;
        const der = (f.CFDataGetBytePtr(data) orelse return error.Unavailable)[0..len];
        const pem = try pemOf(gpa, der);
        defer gpa.free(pem);
        try out.appendSlice(gpa, pem);
    }
    if (out.items.len == 0) return error.NoRoots;
    return out.toOwnedSlice(gpa);
}

/// Whether `cert`, one of the system's, is trusted for a TLS server by the system and denied by
/// nobody. Settings that cannot be read leave it out.
fn serves(f: *const macos.Frameworks, t: *const Trust, keys: *const Keys, cert: Ref) bool {
    var buf: [settings_max]Setting = undefined;
    const own = settingsOf(f, t, keys, cert, .system, &buf) catch return false;
    if (!trusted(own orelse return false)) return false;
    for ([_]Domain{ .admin, .user }) |domain| {
        const added = settingsOf(f, t, keys, cert, domain, &buf) catch return false;
        if (denied(added orelse continue)) return false;
    }
    return true;
}

/// The most entries read of one certificate's settings in one domain.
const settings_max = 64;

/// The settings `domain` holds for `cert`; null when it holds none.
fn settingsOf(f: *const macos.Frameworks, t: *const Trust, keys: *const Keys, cert: Ref, domain: Domain, buf: *[settings_max]Setting) error{Unreadable}!?[]const Setting {
    var list: Ref = null;
    switch (t.SecTrustSettingsCopyTrustSettings(cert, @backingInt(domain), &list)) {
        0 => {},
        err_not_found, err_no_settings => return null,
        else => return error.Unreadable,
    }
    const entries = list orelse return error.Unreadable;
    defer f.CFRelease(entries);
    const n = std.math.cast(usize, f.CFArrayGetCount(entries)) orelse return error.Unreadable;
    if (n > buf.len) return error.Unreadable;
    for (buf[0..n], 0..) |*s, i| {
        const entry = f.CFArrayGetValueAtIndex(entries, @intCast(i));
        if (entry == null or f.CFGetTypeID(entry) != f.CFDictionaryGetTypeID()) return error.Unreadable;
        s.* = .{ .tls = isTls(f, t, f.CFDictionaryGetValue(entry, keys.policy)) };
        const result = f.CFDictionaryGetValue(entry, keys.result);
        if (result == null) continue;
        var v: i32 = 0;
        if (f.CFGetTypeID(result) != f.CFNumberGetTypeID() or f.CFNumberGetValue(result, macos.kCFNumberSInt32Type, &v) == 0) return error.Unreadable;
        s.result = v;
    }
    return buf[0..n];
}

/// Whether a setting for `policy` is for a TLS server: one for no policy in particular is. One
/// whose policy does not say what it is counts too, so that a refusal is never missed.
fn isTls(f: *const macos.Frameworks, t: *const Trust, policy: Ref) bool {
    if (policy == null) return true;
    const props = t.SecPolicyCopyProperties(policy) orelse return true;
    defer f.CFRelease(props);
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    const oid = textOf(f, f.CFDictionaryGetValue(props, t.kSecPolicyOid.*), &a) orelse return true;
    const ssl = textOf(f, t.kSecPolicyAppleSSL.*, &b) orelse return true;
    return std.mem.eql(u8, oid, ssl);
}

fn textOf(f: *const macos.Frameworks, ref: Ref, buf: *[128]u8) ?[]const u8 {
    if (ref == null or f.CFGetTypeID(ref) != f.CFStringGetTypeID()) return null;
    if (f.CFStringGetCString(ref, buf, buf.len, macos.kCFStringEncodingUTF8) == 0) return null;
    return std.mem.sliceTo(buf, 0);
}

/// The roots being read on a thread of their own. Whoever comes last of the thread and the one
/// who asked frees it, so an answer that comes after nobody waits for it is dropped.
pub const Load = struct {
    gpa: std.mem.Allocator,
    read_fn: ReadFn,
    mutex: sys.Mutex = .{},
    wake: sys.Wake,
    answer: ?(Error![]u8) = null,
    abandoned: bool = false,

    pub fn begin(gpa: std.mem.Allocator, read_fn: ReadFn) error{ OutOfMemory, OpenFailed, ThreadFailed }!*Load {
        const l = try gpa.create(Load);
        errdefer gpa.destroy(l);
        l.* = .{ .gpa = gpa, .read_fn = read_fn, .wake = try sys.Wake.init() };
        errdefer l.wake.deinit();
        const t = std.Thread.spawn(.{}, run, .{l}) catch return error.ThreadFailed;
        t.detach();
        return l;
    }

    fn run(l: *Load) void {
        const got = l.read_fn(l.gpa);
        l.mutex.lock();
        if (!l.abandoned) {
            l.answer = got;
            l.wake.signal();
            l.mutex.unlock();
            return;
        }
        l.mutex.unlock();
        const late: []u8 = got catch &.{};
        l.gpa.free(late);
        l.free();
    }

    /// The roots, or why there are none, within `timeout_ms`; once `stop` is readable, the time is up
    /// too, -1 for none. Once, and `l` is gone after.
    pub fn take(l: *Load, timeout_ms: u32, stop: sys.Fd) Error![]u8 {
        var until = (sys.tryAwakeNs() catch 0) + @as(u64, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            {
                l.mutex.lock();
                if (l.answer) |got| {
                    l.mutex.unlock();
                    l.free();
                    return got;
                }
                const now = sys.tryAwakeNs() catch until;
                if (now >= until) {
                    l.abandoned = true;
                    l.mutex.unlock();
                    return error.TimedOut;
                }
                l.mutex.unlock();
            }
            const now = sys.tryAwakeNs() catch until;
            var fds = [_]io.socket.PollFd{
                .{ .fd = l.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
                .{ .fd = stop, .events = io.socket.poll_in, .revents = 0 },
            };
            _ = io.socket.pollMany(&fds, @intCast((until -| now) / std.time.ns_per_ms + 1)) catch sys.sleepMs(1);
            if (fds[1].revents != 0) until = 0;
        }
    }

    fn free(l: *Load) void {
        l.wake.deinit();
        l.gpa.destroy(l);
    }
};

/// A list held in memory, at a path that gives it to whoever opens and reads it, once: OpenSSL takes
/// roots from a file only, and there may be no room for one. It stays where it is while open.
pub const InMemory = struct {
    pem: []const u8,
    read_fd: sys.Fd,
    write_fd: sys.Fd,
    thread: std.Thread,
    path_buf: [32]u8,
    path_len: usize,

    pub fn open(m: *InMemory, pem: []const u8) error{ OpenFailed, ThreadFailed }!void {
        const ends = try sys.pipe();
        errdefer for (ends) |fd| sys.close(fd);
        m.* = .{ .pem = pem, .read_fd = ends[0], .write_fd = ends[1], .thread = undefined, .path_buf = undefined, .path_len = 0 };
        const text = std.fmt.bufPrintSentinel(&m.path_buf, "/dev/fd/{d}", .{m.read_fd}, 0) catch return error.OpenFailed;
        m.path_len = text.len;
        m.thread = std.Thread.spawn(.{}, give, .{m}) catch return error.ThreadFailed;
    }

    pub fn path(m: *const InMemory) [:0]const u8 {
        return m.path_buf[0..m.path_len :0];
    }

    fn give(m: *InMemory) void {
        // The reading end stays open until this ends: the pipe never breaks.
        sys.writeAll(m.write_fd, m.pem) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        sys.close(m.write_fd);
    }

    pub fn close(m: *InMemory) void {
        // What nobody read is taken here, or the writer would wait for ever.
        var rest: [4096]u8 = undefined;
        while (true) {
            const n = io.socket.recvSome(m.read_fd, &rest) catch break;
            if ((n orelse 0) == 0) break;
        }
        m.thread.join();
        sys.close(m.read_fd);
    }
};

const testing = std.testing;

test "a list in memory reads as a file does, and is let go unread, or read in part" {
    const pem = try testing.allocator.alloc(u8, 300_000);
    defer testing.allocator.free(pem);
    for (pem, 0..) |*b, i| b.* = @truncate(i *% 7);
    for ([_]usize{ pem.len, 10, 0 }) |much| {
        var m: InMemory = undefined;
        try m.open(pem);
        defer m.close();
        if (much == 0) continue;
        const fd = std.c.open(m.path().ptr, .{ .ACCMODE = .RDONLY });
        try testing.expect(fd >= 0);
        defer sys.close(fd);
        const got = try testing.allocator.alloc(u8, much);
        defer testing.allocator.free(got);
        try testing.expectEqual(much, try sys.readFull(fd, got));
        try testing.expectEqualSlices(u8, pem[0..much], got);
    }
}

test "a root serves a TLS server only when macOS trusts it for one and nobody denies it" {
    const all: Setting = .{ .tls = true };
    const tls_denied: Setting = .{ .tls = true, .result = deny };
    const mail_denied: Setting = .{ .tls = false, .result = deny };
    try testing.expect(trusted(&.{}));
    try testing.expect(trusted(&.{all}));
    try testing.expect(trusted(&.{ mail_denied, .{ .tls = true, .result = trust_as_root } }));
    try testing.expect(!trusted(&.{ all, tls_denied }));
    try testing.expect(!trusted(&.{.{ .tls = false }}));
    try testing.expect(!trusted(&.{.{ .tls = true, .result = unspecified }}));
    try testing.expect(denied(&.{ all, tls_denied }));
    try testing.expect(!denied(&.{ all, mail_denied }));
    try testing.expect(!denied(&.{}));
}

test "roots that come too late are dropped, and a failure to read them is said" {
    const Slow = struct {
        var gate: std.atomic.Value(bool) = .init(false);
        var left: std.atomic.Value(bool) = .init(false);
        fn late(gpa: std.mem.Allocator) Error![]u8 {
            while (!gate.load(.acquire)) sys.sleepMs(1);
            defer left.store(true, .release);
            return gpa.dupe(u8, "late");
        }
        fn refused(_: std.mem.Allocator) Error![]u8 {
            return error.Unavailable;
        }
        fn there(gpa: std.mem.Allocator) Error![]u8 {
            return gpa.dupe(u8, "roots");
        }
    };
    // The thread frees what it holds after nobody waits: not with the test's own allocator, which
    // would look for leaks before that.
    const gpa = std.heap.c_allocator;
    try testing.expectError(error.TimedOut, (try Load.begin(gpa, Slow.late)).take(20, -1));
    var stop = try sys.Wake.init();
    defer stop.deinit();
    stop.signal();
    const asked = try sys.tryAwakeNs();
    try testing.expectError(error.TimedOut, (try Load.begin(gpa, Slow.late)).take(60_000, stop.read_fd));
    try testing.expect(try sys.tryAwakeNs() - asked < 30 * std.time.ns_per_s);
    Slow.gate.store(true, .release);
    while (!Slow.left.load(.acquire)) sys.sleepMs(1);
    try testing.expectError(error.Unavailable, (try Load.begin(gpa, Slow.refused)).take(5000, -1));
    const got = try (try Load.begin(gpa, Slow.there)).take(5000, -1);
    defer gpa.free(got);
    try testing.expectEqualStrings("roots", got);
}

/// The certificates of PEM text, each as its base64 with the lines joined.
fn certsOf(gpa: std.mem.Allocator, pem: []const u8, out: *std.StringHashMapUnmanaged(void)) !void {
    var rest = pem;
    while (std.mem.indexOf(u8, rest, "-----BEGIN CERTIFICATE-----")) |a| {
        const from = a + "-----BEGIN CERTIFICATE-----".len;
        const to = std.mem.indexOfPos(u8, rest, from, "-----END CERTIFICATE-----") orelse return error.BadPem;
        const one = try std.mem.replaceOwned(u8, gpa, rest[from..to], "\n", "");
        try out.put(gpa, one, {});
        rest = rest[to..];
    }
}

test "on a Mac the roots are the system's own, and hold what OpenSSL's file lacks" {
    if (!sys.is_darwin) return testing.expectError(error.Unavailable, read(testing.allocator));
    const pem = try read(testing.allocator);
    defer testing.allocator.free(pem);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var shipped: std.StringHashMapUnmanaged(void) = .empty;
    try certsOf(gpa, pem, &shipped);
    try testing.expect(shipped.count() > 100);
    var file: std.StringHashMapUnmanaged(void) = .empty;
    try certsOf(gpa, try sys.readFileAlloc(gpa, "/etc/ssl/cert.pem", 4 << 20), &file);
    var only_shipped: usize = 0;
    var it = shipped.keyIterator();
    while (it.next()) |k| only_shipped += @intFromBool(!file.contains(k.*));
    try testing.expect(only_shipped > 0);
}
