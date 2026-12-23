//! Who is on the other end of the engine's socket (`who-can-call-the-engine-v2`): the peer's
//! audit token, as the kernel gives it (`LOCAL_PEERTOKEN`), never what a call says, and the
//! program it names: its path and how its code is signed. A program signed ad hoc, as every
//! development build is, is said to be `ad_hoc`, and never claims more.
//!
//! The engine records who called as a fact. The challenge below is the check every message after
//! the welcome carries: the engine reads the peer's token, sends a random nonce in its welcome,
//! and takes a message only when its header echoes the nonce and the token read again after it
//! arrived is the same, byte for byte, so a program that `exec`s another, or exits and leaves its
//! socket to another, after the first read is refused.
//!
//! Linux has no audit token. The eight words hold instead what its kernel says of the peer
//! (`linuxToken`): the user, the group and the process id of whoever connected the socket
//! (`SO_PEERCRED`), then, read from `/proc` each time, when the process of that id started and
//! which file it runs. A process that ended, one whose id another process took, and one that
//! `exec`ed another program each read as another token. Nothing on Linux says who made a
//! program: a peer's signing is `unknown` there, and its path is the one the kernel names for
//! its process id, when the kernel lets the engine read it. It does not for a program that made
//! itself not dumpable, as `ravine` does before it reads a secret: that peer has no path, and
//! its token cannot tell an `exec`. Nor can that of a peer `/proc` does not show at all, as one
//! mounted with `hidepid` hides such a program even from its own user: the kernel is then asked for
//! the process that connected itself (`hiddenToken`).

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const macos = @import("macos.zig");

const c = std.c;
const CFTypeRef = macos.CFTypeRef;

const is_linux = builtin.os.tag == .linux;

/// Whether this system's kernel says who a socket's peer is: a Mac's and Linux's do. Elsewhere
/// no peer has a token.
pub const kernel_gives_tokens = sys.is_darwin or is_linux;

/// The kernel's audit token of a process: eight words, the second its user and the sixth its
/// process id. On Linux, the words of `linuxToken`, with the user and the process id in the
/// same places.
pub const AuditToken = [8]u32;

/// How the peer's code is signed.
pub const Signing = enum {
    /// Its signature could not be read: an engine off a Mac, where nothing says who made a
    /// program, or a process gone.
    unknown,
    /// Not signed at all.
    unsigned,
    /// Signed ad hoc, with no identity: a development build. Nothing about who made it.
    ad_hoc,
    /// Signed, and its code checked valid against its signature: its team named when it has one
    /// (code of the system has none).
    signed,
    /// Signed, and its code does not check valid against its signature: changed since, or not
    /// what it says. Nothing it claims, its team included, is taken.
    invalid,

    pub fn name(s: Signing) []const u8 {
        return @tagName(s);
    }
};

pub const path_max = 1024;
pub const team_max = 32;
pub const identifier_max = 128;

/// What the engine knows of a peer, read from the kernel and the peer's code. Fixed in size:
/// reading it allocates nothing.
pub const Identity = struct {
    /// Whether the kernel gave a token: false where it has none to give, and for a socket that
    /// is not a peer's.
    known: bool = false,
    token: AuditToken = @splat(0),
    pid: u32 = 0,
    path_buf: [path_max]u8 = undefined,
    path_len: u16 = 0,
    signing: Signing = .unknown,
    team_buf: [team_max]u8 = undefined,
    team_len: u8 = 0,
    identifier_buf: [identifier_max]u8 = undefined,
    identifier_len: u8 = 0,
    /// Whether the peer's code checked valid against its own signature when it was read.
    valid: bool = false,

    pub fn path(id: *const Identity) ?[]const u8 {
        return if (id.path_len == 0) null else id.path_buf[0..id.path_len];
    }

    pub fn team(id: *const Identity) ?[]const u8 {
        return if (id.team_len == 0) null else id.team_buf[0..id.team_len];
    }

    pub fn identifier(id: *const Identity) ?[]const u8 {
        return if (id.identifier_len == 0) null else id.identifier_buf[0..id.identifier_len];
    }

    /// A value too long to keep is not known: cut, it would be another's.
    pub fn setPath(id: *Identity, p: []const u8) void {
        const n = if (p.len > path_max) 0 else p.len;
        @memcpy(id.path_buf[0..n], p[0..n]);
        id.path_len = @intCast(n);
    }

    pub fn setTeam(id: *Identity, t: []const u8) void {
        const n = if (t.len > team_max) 0 else t.len;
        @memcpy(id.team_buf[0..n], t[0..n]);
        id.team_len = @intCast(n);
    }

    pub fn setIdentifier(id: *Identity, t: []const u8) void {
        const n = if (t.len > identifier_max) 0 else t.len;
        @memcpy(id.identifier_buf[0..n], t[0..n]);
        id.identifier_len = @intCast(n);
    }
};

// ---------------------------------------------------------------------------------------------
// The challenge
// ---------------------------------------------------------------------------------------------

pub const nonce_size = 32;

/// A challenge sent to a peer: a random nonce, and the token read before it was sent.
pub const Challenge = struct {
    nonce: [nonce_size]u8,
    token: AuditToken,

    /// A challenge to the peer whose token is `token`. No nonce is made without the system's
    /// random bytes.
    pub fn begin(ops: *const sys.Sys, token: AuditToken) sys.EntropyError!Challenge {
        var ch: Challenge = .{ .nonce = undefined, .token = token };
        try ops.randomBytes(&ch.nonce);
        return ch;
    }

    /// Whether a call is taken: it echoes the nonce, and the peer's token read again after the
    /// call is the one read before the nonce was sent, byte for byte. A token that cannot be
    /// read again refuses the call.
    pub fn accepts(ch: *const Challenge, echoed: *const [nonce_size]u8, token_after: ?AuditToken) bool {
        const after = token_after orelse return false;
        const same_nonce = std.crypto.timing_safe.eql([nonce_size]u8, ch.nonce, echoed.*);
        const same_token = std.mem.eql(u32, &ch.token, &after);
        return same_nonce and same_token;
    }
};

// ---------------------------------------------------------------------------------------------
// The real machine
// ---------------------------------------------------------------------------------------------

/// `SOL_LOCAL` and `LOCAL_PEERTOKEN`, from `<sys/un.h>`.
const sol_local: c_int = 0;
const local_peertoken: c_int = 0x006;
/// `kSecCSSigningInformation` and `kSecCodeSignatureAdhoc`.
const signing_information: u32 = 1 << 1;
const signature_adhoc: u32 = 0x0002;

extern "c" fn proc_pidpath(pid: c_int, buf: [*]u8, size: u32) c_int;

/// The token of the peer of the Unix socket `fd`: a Mac's audit token, or Linux's
/// `linuxToken`. Null when the kernel gives none, and on any other system.
pub fn peerToken(fd: sys.Fd) ?AuditToken {
    if (comptime is_linux) return linuxToken(fd);
    if (comptime !sys.is_darwin) return null;
    var token: AuditToken = undefined;
    var len: c.socklen_t = @sizeOf(AuditToken);
    if (c.getsockopt(fd, sol_local, local_peertoken, std.mem.asBytes(&token), &len) != 0) return null;
    if (len != @sizeOf(AuditToken)) return null;
    return token;
}

// ---------------------------------------------------------------------------------------------
// Linux
// ---------------------------------------------------------------------------------------------

/// `struct ucred` of `<sys/socket.h>`: who connected a socket, as the kernel knew them then.
const Ucred = extern struct { pid: c.pid_t, uid: c.uid_t, gid: c.gid_t };

/// What Linux says of the peer of `fd`, in the eight words of a token:
///
/// | word | holds |
/// |---|---|
/// | 0 | the device of the file its process runs, 0 when the kernel does not say |
/// | 1, 2 | the user and the group that connected the socket |
/// | 3, 4 | when the process of its id started, in the kernel's ticks since boot, 0 when `/proc` hides it |
/// | 5 | its process id |
/// | 6, 7 | the inode of the file its process runs, 0 when the kernel does not say |
///
/// Null when the process of that id is gone, or ended and only waits to be reaped: a message
/// on the socket then comes from another process.
fn linuxToken(fd: sys.Fd) ?AuditToken {
    const cred = credOf(fd) orelse return null;
    const pid: u32 = @intCast(cred.pid);
    var path_buf: [40]u8 = undefined;
    const stat_path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return null;
    var text_buf: [1024]u8 = undefined;
    const stat_fd = c.open(stat_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    if (stat_fd < 0) return hiddenToken(fd, cred);
    const n = sys.readFull(stat_fd, &text_buf) catch {
        sys.close(stat_fd);
        return null;
    };
    sys.close(stat_fd);
    const started = runningSince(text_buf[0..n]) orelse return null;
    const program: Program = programOf(pid) orelse .{ .dev = 0, .ino = 0 };
    return .{
        program.dev,
        cred.uid,
        cred.gid,
        @truncate(started),
        @truncate(started >> 32),
        pid,
        @truncate(program.ino),
        @truncate(program.ino >> 32),
    };
}

fn credOf(fd: sys.Fd) ?Ucred {
    var cred: Ucred = undefined;
    var len: c.socklen_t = @sizeOf(Ucred);
    if (c.getsockopt(fd, c.SOL.SOCKET, std.os.linux.SO.PEERCRED, &cred, &len) != 0) return null;
    return if (len == @sizeOf(Ucred) and cred.pid > 0) cred else null;
}

/// `SO_PEERPIDFD`, since Linux 6.5.
const so_peerpidfd = 77;

/// The token of the peer of `fd` when `/proc` shows no process of its id: it ended, or it is hidden.
/// The kernel gives a descriptor of the very process that connected, which is never another's that
/// took its id since, and which reads as ready once that process ended. Null then, and on a kernel
/// that gives none: the id alone could be another process's by now.
fn hiddenToken(fd: sys.Fd, cred: Ucred) ?AuditToken {
    var held: c_int = -1;
    var len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, c.SOL.SOCKET, so_peerpidfd, &held, &len) != 0 or held < 0) return null;
    defer sys.close(held);
    var fds = [_]c.pollfd{.{ .fd = held, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&fds, 1, 0) != 0) return null;
    return .{ 0, cred.uid, cred.gid, 0, 0, @intCast(cred.pid), 0, 0 };
}

/// When the process a `/proc/<pid>/stat` line is of started, in ticks since boot: its 22nd
/// field. Null for a line that does not read, and for a process that ended (`Z`, a zombie its
/// parent has not reaped, and `X`). The second field, the program's name in brackets, may hold
/// spaces and brackets of its own: the fields are counted from the last closing bracket.
pub fn runningSince(stat: []const u8) ?u64 {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeAny(u8, stat[close + 1 ..], " \n");
    const state = fields.next() orelse return null;
    if (state.len != 1) return null;
    switch (state[0]) {
        'Z', 'X', 'x' => return null,
        else => {},
    }
    // The state is the 3rd field: 18 more lie between it and the 22nd.
    for (0..18) |_| _ = fields.next() orelse return null;
    return std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch null;
}

const Program = struct { dev: u32, ino: u64 };

/// Which file the process `pid` runs: the device and the inode behind `/proc/<pid>/exe`, which
/// stay the same when the file is renamed or removed. Null when the kernel does not let this
/// process look, as for a program that made itself not dumpable, or when the process is gone.
fn programOf(pid: u32) ?Program {
    const linux = std.os.linux;
    var path_buf: [40]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/exe", .{pid}, 0) catch return null;
    var stx: linux.Statx = undefined;
    // The link is followed: it is the file run that is asked about.
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .INO = true }, &stx)) != .SUCCESS) return null;
    if (!stx.mask.INO) return null;
    // A device number is 12 bits of major and 20 of minor in the kernel.
    return .{ .dev = (stx.dev_major << 20) | (stx.dev_minor & 0xfffff), .ino = stx.ino };
}

/// The path the kernel names for the program of process `pid`, as it names it: with ` (deleted)`
/// after it once the file was removed. Null when the kernel does not let this process look.
fn programPath(pid: u32, buf: []u8) ?[]const u8 {
    var path_buf: [40]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/exe", .{pid}, 0) catch return null;
    const n = c.readlink(path, buf.ptr, buf.len);
    if (n <= 0 or n >= buf.len) return null;
    return buf[0..@intCast(n)];
}

/// What was read of a peer, kept by its audit token: the kernel gives every process, and every
/// program a process `exec`s, a token of its own, so an identity read once is the same for every
/// later connection of that token. A few are kept, the oldest given up first.
const Cache = struct {
    mutex: sys.Mutex = .{},
    entries: [16]Identity = @splat(.{}),
    next: usize = 0,
    hits: u64 = 0,

    fn get(self: *Cache, token: *const AuditToken, out: *Identity) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.entries) |*e| if (e.known and std.mem.eql(u32, &e.token, token)) {
            out.* = e.*;
            self.hits += 1;
            return true;
        };
        return false;
    }

    fn put(self: *Cache, id: *const Identity) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.entries[self.next] = id.*;
        self.next = (self.next + 1) % self.entries.len;
    }
};

var cache: Cache = .{};

/// Fills `out` with what the kernel and the peer's code say of the peer of `fd`. What cannot be
/// read is left unknown: the identity never claims more than was read.
pub fn identify(fd: sys.Fd, out: *Identity) void {
    out.* = .{};
    const token = peerToken(fd) orelse return;
    if (cache.get(&token, out)) return;
    out.known = true;
    out.token = token;
    out.pid = token[5];
    readSigning(&token, out);
    // The path the code was loaded from, bound to the token; else the one the process id
    // names now, which a process that ended may have handed on.
    if (out.path_len == 0) if (comptime sys.is_darwin) {
        var buf: [4 * path_max]u8 = undefined;
        const n = proc_pidpath(@intCast(out.pid), &buf, buf.len);
        if (n > 0) out.setPath(buf[0..@intCast(n)]);
    } else if (comptime is_linux) {
        var buf: [4 * path_max]u8 = undefined;
        if (programPath(out.pid, &buf)) |p| out.setPath(p);
    };
    // Only what was read whole is kept: a reading Security.framework failed is tried again at
    // the next connection of the token, never handed out from the cache for good. On Linux there
    // is no code signing, so cache once the executable path was resolved.
    switch (out.signing) {
        .unsigned, .ad_hoc, .signed, .invalid => cache.put(out),
        .unknown => if (comptime is_linux) {
            if (out.path_len > 0) cache.put(out);
        },
    }
}

/// How a peer's code is signed, from what its signature says and whether it checked valid.
pub fn classify(read: struct { has_identifier: bool, valid: bool, ad_hoc: bool }) Signing {
    if (!read.has_identifier) return .unsigned;
    if (!read.valid) return .invalid;
    if (read.ad_hoc) return .ad_hoc;
    return .signed;
}

/// How this process's own code is signed: what the Keychain asks of it before it keeps items
/// anywhere but where a signed build keeps them.
pub fn selfSigning() Signing {
    const f = macos.frameworks() catch return .unknown;
    var code: CFTypeRef = null;
    if (f.SecCodeCopySelf(0, &code) != 0 or code == null) return .unknown;
    defer f.CFRelease(code);
    var id: Identity = .{};
    signingOf(f, code, &id);
    return id.signing;
}

/// How the code of the process `token` names is signed, and the path it was loaded from,
/// through Security.framework. Off a Mac there is none to ask: the signing stays `unknown`.
fn readSigning(token: *const AuditToken, out: *Identity) void {
    if (comptime !sys.is_darwin) return;
    const f = macos.frameworks() catch return;
    const token_data = f.data(std.mem.asBytes(token)) catch return;
    defer f.CFRelease(token_data);
    const attrs = f.dict(&.{f.kSecGuestAttributeAudit.*}, &.{token_data}) catch return;
    defer f.CFRelease(attrs);
    var code: CFTypeRef = null;
    if (f.SecCodeCopyGuestWithAttributes(null, attrs, 0, &code) != 0 or code == null) return;
    defer f.CFRelease(code);
    var url: CFTypeRef = null;
    if (f.SecCodeCopyPath(code, 0, &url) == 0 and url != null) {
        defer f.CFRelease(url);
        var buf: [4 * path_max]u8 = undefined;
        if (f.CFURLGetFileSystemRepresentation(url, 1, &buf, buf.len) != 0) out.setPath(std.mem.sliceTo(&buf, 0));
    }
    signingOf(f, code, out);
}

/// How the running code `code` is signed.
fn signingOf(f: *const macos.Frameworks, code: CFTypeRef, out: *Identity) void {
    // The running code's validity, as the kernel keeps it page by page: a dynamic check, which
    // never hashes the resources of a bundle again on the engine's one thread.
    out.valid = f.SecCodeCheckValidity(code, 0, null) == 0;
    var info: CFTypeRef = null;
    if (f.SecCodeCopySigningInformation(code, signing_information, &info) != 0 or info == null) return;
    defer f.CFRelease(info);
    const identifier_ref = f.CFDictionaryGetValue(info, f.kSecCodeInfoIdentifier.*);
    const has_identifier = identifier_ref != null and f.CFGetTypeID(identifier_ref) == f.CFStringGetTypeID();
    // One too long to keep is still an identifier: the code is signed.
    if (stringOf(f, identifier_ref)) |t| out.setIdentifier(t.slice());
    const flags_ref = f.CFDictionaryGetValue(info, f.kSecCodeInfoFlags.*);
    var flags: u32 = 0;
    const has_flags = flags_ref != null and f.CFGetTypeID(flags_ref) == f.CFNumberGetTypeID() and
        f.CFNumberGetValue(flags_ref, macos.kCFNumberSInt32Type, &flags) != 0;
    out.signing = classify(.{ .has_identifier = has_identifier, .valid = out.valid, .ad_hoc = has_flags and flags & signature_adhoc != 0 });
    switch (out.signing) {
        .signed => if (stringOf(f, f.CFDictionaryGetValue(info, f.kSecCodeInfoTeamIdentifier.*))) |t| out.setTeam(t.slice()),
        .unknown, .unsigned, .ad_hoc, .invalid => {},
    }
}

const Text = struct {
    buf: [identifier_max + 1]u8 = undefined,
    len: usize = 0,

    fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
};

fn stringOf(f: *const macos.Frameworks, ref: CFTypeRef) ?Text {
    if (ref == null or f.CFGetTypeID(ref) != f.CFStringGetTypeID()) return null;
    var t: Text = .{};
    if (f.CFStringGetCString(ref, &t.buf, t.buf.len, macos.kCFStringEncodingUTF8) == 0) return null;
    t.len = std.mem.indexOfScalar(u8, &t.buf, 0) orelse return null;
    return t;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a challenge takes a call only with its nonce echoed and the same token read again" {
    const token: AuditToken = .{ 1, 501, 20, 501, 20, 4242, 100000, 7 };
    var ch: Challenge = .{ .nonce = @splat(3), .token = token };
    var echoed = ch.nonce;
    try testing.expect(ch.accepts(&echoed, token));
    // A process that exec'd another, or a new process on the socket: another token.
    var other = token;
    other[7] += 1;
    try testing.expect(!ch.accepts(&echoed, other));
    try testing.expect(!ch.accepts(&echoed, null));
    echoed[0] ^= 1;
    try testing.expect(!ch.accepts(&echoed, token));
    ch = try Challenge.begin(&sys.real, token);
    try testing.expect(!std.mem.allEqual(u8, &ch.nonce, 0));
}

test "a line of /proc/<pid>/stat gives when its process started, and none for a process that ended" {
    try testing.expectEqual(@as(?u64, 8731), runningSince("4242 (ravine) S 1 4242 4242 0 -1 4194560 123 0 0 0 5 2 0 0 20 0 1 0 8731 2203648 400 18446744073709551615 1 1 0 0 0 0 0 4096 0 0 0 0 17 3 0 0 0 0 0\n"));
    // A name with spaces and brackets of its own is not read as fields.
    try testing.expectEqual(@as(?u64, 77), runningSince("9 (a) b) Z (c) R 1 9 9 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 77 0 0\n"));
    // Ended, and not reaped yet: nothing it sends is its own.
    try testing.expectEqual(@as(?u64, null), runningSince("4242 (ravine) Z 1 4242 4242 0 -1 4194560 123 0 0 0 5 2 0 0 20 0 1 0 8731 0 0\n"));
    try testing.expectEqual(@as(?u64, null), runningSince("4242 (ravine) X 1 4242 4242 0 -1 4194560 123 0 0 0 5 2 0 0 20 0 1 0 8731 0 0\n"));
    // Cut short, not a number, or no line at all: never read as 0.
    try testing.expectEqual(@as(?u64, null), runningSince("4242 (ravine) S 1 4242 4242 0 -1 4194560 123 0 0 0 5 2 0 0 20 0 1 0"));
    try testing.expectEqual(@as(?u64, null), runningSince("4242 (ravine) S 1 4242 4242 0 -1 4194560 123 0 0 0 5 2 0 0 20 0 1 0 soon 0"));
    try testing.expectEqual(@as(?u64, null), runningSince("4242 ravine S 1"));
    try testing.expectEqual(@as(?u64, null), runningSince(""));
}

test "on Linux the peer of a socket pair of this process is this process, with its path, and its signing unknown" {
    if (!is_linux) return error.SkipZigTest;
    var fds: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    defer for (fds) |fd| sys.close(fd);
    var id: Identity = .{};
    identify(fds[0], &id);
    try testing.expect(id.known);
    try testing.expectEqual(@as(u32, @intCast(c.getpid())), id.pid);
    try testing.expectEqual(@as(u32, @intCast(c.getpid())), id.token[5]);
    try testing.expectEqual(@as(u32, sys.geteuid()), id.token[1]);
    var self_buf: [4 * path_max]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &self_buf, self_buf.len);
    try testing.expect(n > 0);
    try testing.expectEqualStrings(self_buf[0..@intCast(n)], id.path().?);
    // Nothing on Linux says who made a program: nothing is claimed of it.
    try testing.expectEqual(Signing.unknown, id.signing);
    try testing.expect(id.team() == null and id.identifier() == null and !id.valid);
    // The file this process runs is in the token, and the token reads the same again.
    try testing.expect(id.token[6] != 0 or id.token[7] != 0);
    try testing.expectEqual(peerToken(fds[0]).?, peerToken(fds[1]).?);
}

/// A child of this test, forked: `connected` is the test's end of a socket the child made, so
/// the kernel names the child as its peer. The child does what `after` says once a byte is
/// written to `go`.
const PeerChild = struct {
    pid: c.pid_t,
    connected: sys.Fd,
    go: sys.Fd,

    const After = enum { wait, exec_another, not_dumpable };

    fn start(after: After) !PeerChild {
        // The child makes a socket pair after the fork and passes one end back over `carry`.
        var carry: [2]c.fd_t = undefined;
        var go: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &carry) != 0) return error.SocketPairFailed;
        if (c.pipe(&go) != 0) return error.PipeFailed;
        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            sys.close(carry[0]);
            sys.close(go[1]);
            var made: [2]c.fd_t = undefined;
            if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &made) != 0) c._exit(10);
            @import("fdpass.zig").send(carry[1], made[0]) catch c._exit(11);
            sys.close(made[0]);
            var b: [1]u8 = undefined;
            if (c.read(go[0], &b, 1) != 1) c._exit(12);
            switch (after) {
                .wait => {},
                .exec_another => {
                    const argv = [_:null]?[*:0]const u8{ "sleep", "30" };
                    const env = [_:null]?[*:0]const u8{};
                    _ = c.execve("/bin/sleep", &argv, &env);
                    c._exit(13);
                },
                .not_dumpable => sys.disableCoreDumps() catch c._exit(14),
            }
            // Tells the test it is done, then waits to be ended.
            _ = c.write(made[1], "d", 1);
            _ = c.read(go[0], &b, 1);
            c._exit(0);
        }
        sys.close(carry[1]);
        sys.close(go[0]);
        defer sys.close(carry[0]);
        const connected = try @import("fdpass.zig").recv(carry[0]);
        return .{ .pid = pid, .connected = connected, .go = go[1] };
    }

    fn proceed(p: *const PeerChild) !void {
        try testing.expectEqual(@as(isize, 1), c.write(p.go, "g", 1));
    }

    fn done(p: *const PeerChild) !void {
        var b: [1]u8 = undefined;
        try testing.expectEqual(@as(isize, 1), c.read(p.connected, &b, 1));
    }

    /// Ends the child and reaps it. The test's end of the socket stays open.
    fn reap(p: *const PeerChild) void {
        _ = c.kill(p.pid, .KILL);
        var status: c_int = 0;
        _ = c.waitpid(p.pid, &status, 0);
    }

    fn end(p: *const PeerChild) void {
        p.reap();
        sys.close(p.connected);
        sys.close(p.go);
    }
};

test "on Linux a peer that exec'd another program, or ended, no longer has the token it was welcomed with" {
    if (!is_linux) return error.SkipZigTest;
    const poll_budget_ns: u64 = 2_000 * std.time.ns_per_ms;
    const Sleep = struct {
        fn backoff(waited_ns: *u64, step_ns: *u64) void {
            const ts: c.timespec = .{ .sec = 0, .nsec = @intCast(step_ns.*) };
            _ = c.nanosleep(&ts, null);
            waited_ns.* += step_ns.*;
            step_ns.* = @min(step_ns.* * 2, 1 * std.time.ns_per_ms);
        }
    };
    // Another process is another token, and names that process.
    {
        const child = try PeerChild.start(.wait);
        defer child.end();
        const token = peerToken(child.connected) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u32, @intCast(child.pid)), token[5]);
        var own: [2]c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &own));
        defer for (own) |fd| sys.close(fd);
        try testing.expect(!std.mem.eql(u32, &token, &peerToken(own[0]).?));
        const ch: Challenge = .{ .nonce = @splat(9), .token = token };
        try testing.expect(ch.accepts(&ch.nonce, peerToken(child.connected)));
        // Ended, though not reaped yet, and then reaped: the socket still names its id, and no
        // token is read of it.
        try testing.expectEqual(@as(c_int, 0), c.kill(child.pid, .KILL));
        var waited_ns: u64 = 0;
        var step_ns: u64 = 50 * std.time.ns_per_us;
        while (waited_ns < poll_budget_ns) {
            if (peerToken(child.connected) == null) break;
            Sleep.backoff(&waited_ns, &step_ns);
        }
        try testing.expect(!ch.accepts(&ch.nonce, peerToken(child.connected)));
        child.reap();
        try testing.expect(peerToken(child.connected) == null);
    }
    // The same process, running another program: its id and its start are the same, the file
    // it runs is not.
    {
        const child = try PeerChild.start(.exec_another);
        defer child.end();
        const before = peerToken(child.connected) orelse return error.TestUnexpectedResult;
        const ch: Challenge = .{ .nonce = @splat(9), .token = before };
        try child.proceed();
        // The exec closes nothing of the socket; the token changes once the new program runs.
        var after = peerToken(child.connected);
        var waited_ns: u64 = 0;
        var step_ns: u64 = 50 * std.time.ns_per_us;
        while (waited_ns < poll_budget_ns) {
            if (after) |t| if (!std.mem.eql(u32, &t, &before)) break;
            Sleep.backoff(&waited_ns, &step_ns);
            after = peerToken(child.connected);
        }
        const now = after orelse return error.TestUnexpectedResult;
        try testing.expectEqual(before[5], now[5]);
        try testing.expectEqual(before[3], now[3]);
        try testing.expect(before[6] != now[6] or before[7] != now[7] or before[0] != now[0]);
        try testing.expect(!ch.accepts(&ch.nonce, now));
        var id: Identity = .{};
        identify(child.connected, &id);
        try testing.expect(std.mem.endsWith(u8, id.path().?, "/sleep"));
    }
}

test "a path, a team or an identifier too long to keep is not known, never said cut to another" {
    var id: Identity = .{};
    const long: [path_max + 1]u8 = @splat('p');
    id.setPath(long[0..path_max]);
    try testing.expectEqual(path_max, id.path().?.len);
    id.setPath(&long);
    try testing.expect(id.path() == null);
    id.setTeam(long[0 .. team_max + 1]);
    try testing.expect(id.team() == null);
    id.setIdentifier(long[0 .. identifier_max + 1]);
    try testing.expect(id.identifier() == null);
}

test "on Linux a peer that made itself not dumpable is known by its user and process, and has no path" {
    if (!is_linux) return error.SkipZigTest;
    const child = try PeerChild.start(.not_dumpable);
    defer child.end();
    var id: Identity = .{};
    identify(child.connected, &id);
    try testing.expect(id.path() != null);
    try child.proceed();
    try child.done();
    identify(child.connected, &id);
    try testing.expect(id.known);
    try testing.expectEqual(@as(u32, @intCast(child.pid)), id.pid);
    try testing.expectEqual(@as(u32, sys.geteuid()), id.token[1]);
    try testing.expectEqual(Signing.unknown, id.signing);
    // The kernel does not let another process of the user read what it runs: nothing is said.
    try testing.expect(id.path() == null);
    try testing.expectEqual(@as(u32, 0), id.token[6]);
    try testing.expectEqual(@as(u32, 0), id.token[7]);
    // It is still told from a process that ended.
    try testing.expectEqual(id.token, peerToken(child.connected).?);
}

test "on Linux a peer /proc does not show is known by its user and process while it runs, and is nobody once it ended" {
    if (!is_linux) return error.SkipZigTest;
    const child = try PeerChild.start(.wait);
    defer child.end();
    const cred = credOf(child.connected) orelse return error.TestUnexpectedResult;
    // A kernel before 6.5 names no such process.
    var held: c_int = -1;
    var len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(child.connected, c.SOL.SOCKET, so_peerpidfd, &held, &len) != 0) return error.SkipZigTest;
    sys.close(held);
    const token = hiddenToken(child.connected, cred) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(AuditToken{ 0, sys.geteuid(), std.os.linux.getegid(), 0, 0, @intCast(child.pid), 0, 0 }, token);
    try testing.expectEqual(token, hiddenToken(child.connected, cred).?);
    try testing.expectEqual(@as(c_int, 0), c.kill(child.pid, .KILL));
    // Ended and not reaped, then reaped: the socket still names its id.
    for (0..2_000) |_| {
        if (hiddenToken(child.connected, cred) == null) break;
        sys.sleepMs(1);
    }
    try testing.expect(hiddenToken(child.connected, cred) == null);
    child.reap();
    try testing.expect(hiddenToken(child.connected, cred) == null);
}

test "the peer of a socket pair of this process is this process, with its path, and its signing is said as read" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var fds: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    defer for (fds) |fd| sys.close(fd);
    var id: Identity = .{};
    identify(fds[0], &id);
    try testing.expect(id.known);
    try testing.expectEqual(@as(u32, @intCast(c.getpid())), id.pid);
    var self_buf: [4 * path_max]u8 = undefined;
    const n = proc_pidpath(c.getpid(), &self_buf, self_buf.len);
    try testing.expect(n > 0);
    try testing.expectEqualStrings(self_buf[0..@intCast(n)], id.path().?);
    // A test binary is signed ad hoc by the linker, or not at all: never with a team.
    switch (id.signing) {
        .ad_hoc, .unsigned, .unknown => try testing.expect(id.team() == null),
        .signed, .invalid => return error.TestUnexpectedResult,
    }
    // Read again: from what was kept for its token.
    const hits = cache.hits;
    var again: Identity = .{};
    identify(fds[1], &again);
    try testing.expectEqual(hits + 1, cache.hits);
    try testing.expectEqualStrings(id.path().?, again.path().?);
}

test "this process, a test signed by the linker, is signed ad hoc or not at all" {
    if (!sys.is_darwin) return error.SkipZigTest;
    switch (selfSigning()) {
        .ad_hoc, .unsigned => {},
        .unknown, .signed, .invalid => return error.TestUnexpectedResult,
    }
}

test "a peer's code is said signed only when it checks valid, and an identifier too long to keep is still an identifier" {
    try testing.expectEqual(Signing.unsigned, classify(.{ .has_identifier = false, .valid = true, .ad_hoc = false }));
    try testing.expectEqual(Signing.unsigned, classify(.{ .has_identifier = false, .valid = false, .ad_hoc = false }));
    try testing.expectEqual(Signing.invalid, classify(.{ .has_identifier = true, .valid = false, .ad_hoc = false }));
    try testing.expectEqual(Signing.invalid, classify(.{ .has_identifier = true, .valid = false, .ad_hoc = true }));
    try testing.expectEqual(Signing.ad_hoc, classify(.{ .has_identifier = true, .valid = true, .ad_hoc = true }));
    try testing.expectEqual(Signing.signed, classify(.{ .has_identifier = true, .valid = true, .ad_hoc = false }));
}
