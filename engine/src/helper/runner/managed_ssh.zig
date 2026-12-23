//! The guest's SSH host key, pinned at the first SSH connection to a computer that has none
//! pinned: a fork makes its own host keys at its first boot, and the managed SSH entry checks
//! them strictly (`StrictHostKeyChecking yes`) against `{computer}/ssh/known_hosts`.
//!
//! Before the first connection is handed over, the helper connects to the guest's SSH itself and
//! runs the start of an SSH-2 key exchange (RFC 4253, with `curve25519-sha256` of RFC 8731 and
//! `ssh-ed25519` of RFC 8709) as far as the server's `SSH_MSG_KEX_ECDH_REPLY`, whose first field
//! is the server's host key. That key is written as `ravine-<computer> ssh-ed25519 <base64>`, the
//! alias the managed entry names as `HostKeyAlias`, and the connection is dropped. Everything the
//! guest sends is bounded: `peek_timeout_ms` in all, `packet_max` bytes a packet, a few lines
//! before its version and a few messages passed over. When anything fails nothing is written,
//! and the connection goes ahead as it would have.

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");

const sys = io.sys;
const Fd = sys.Fd;

pub const hostkey = ssh.hostkey;
pub const peek_timeout_ms = hostkey.peek_timeout_ms;
pub const packet_max = hostkey.packet_max;
pub const key_prefix = hostkey.key_prefix;
pub const key_len = hostkey.key_len;
pub const Key = hostkey.Key;
pub const Error = hostkey.Error;
pub const line_max_len = hostkey.line_max_len;
pub const knownHostsLine = hostkey.knownHostsLine;
pub const peekHostKey = hostkey.peekHostKey;

/// Pins the host key of the SSH server at `sock` in `{dir}/ssh/known_hosts` for computer
/// `computer`, unless that file is already there: a pinned key is never replaced. The check
/// first only spares the exchange; the write itself creates the file or leaves the one another
/// writer put there meanwhile. One with nothing in it pins no key and counts as none: what a person
/// who took the key out with `ssh-keygen -R`, as ssh itself advises, is left with.
pub fn ensureKnownHosts(dir: [:0]const u8, computer: u64, sock: [:0]const u8) void {
    ensureKnownHostsWithin(dir, computer, sock, peek_timeout_ms);
}

pub fn ensureKnownHostsWithin(dir: [:0]const u8, computer: u64, sock: [:0]const u8, timeout_ms: u32) void {
    var kh_buf: sys.PathBuf = undefined;
    const kh = sys.pathZ(&kh_buf, "{s}/ssh/known_hosts", .{dir}) catch return;
    const emptied = if (sys.stat(kh)) |info| switch (info.kind) {
        .file => if (info.size == 0) true else return,
        .directory, .symlink, .socket, .other => return,
    } else |err| switch (err) {
        error.NotFound => false,
        else => return,
    };
    var key: Key = undefined;
    peekHostKey(sock, timeout_ms, &key) catch return;
    var line: [line_max_len]u8 = undefined;
    const text = knownHostsLine(&line, computer, &key) orelse return;
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}) catch return;
    sys.mkdirPrivate(ssh_dir) catch return;
    // The caller pins for one session at a time; what else was written there meanwhile stays.
    if (emptied) {
        const info = sys.stat(kh) catch return;
        if (info.size == 0) sys.unlink(kh) catch return;
    }
    _ = sys.writeFileNew(ssh_dir, "known_hosts", text) catch return;
}

const msg_ignore = 2;
const msg_kexinit = 20;
const msg_kex_ecdh_reply = 31;

// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const daemon = @import("helper_daemon");

/// What the stand-in server sends.
const Script = struct {
    banner: []const u8 = "SSH-2.0-OpenSSH_9.9\r\n",
    kex: []const u8 = "curve25519-sha256,sntrup761x25519-sha512",
    hostkey: []const u8 = "rsa-sha2-512,ssh-ed25519",
    /// The host key blob in the reply.
    key: []const u8 = &test_key,
    /// A packet length the server claims for its KEXINIT instead of the real one.
    forged_len: ?u32 = null,
    /// The padding of the server's KEXINIT instead of the one that aligns it with 4 or more, and
    /// whether the packet is still made a multiple of 8, with bytes after the KEXINIT's fields.
    pad: ?struct { len: usize, aligned: bool } = null,
    /// Sends nothing after its banner.
    stall: bool = false,
    /// A known_hosts another pin writes while the exchange runs, before the server's reply.
    pinned_meanwhile: ?[]const u8 = null,
    /// Whether the folder has a known_hosts with nothing in it before the exchange.
    emptied: bool = false,
};

const test_key: Key = key_prefix.* ++ @as([32]u8, @splat(0x5a));

fn packetOf(gpa: std.mem.Allocator, payload: []const u8) ![]u8 {
    var pad: usize = 8 - (5 + payload.len) % 8;
    if (pad < 4) pad += 8;
    return packetPadded(gpa, payload, pad);
}

fn packetPadded(gpa: std.mem.Allocator, payload: []const u8, pad: usize) ![]u8 {
    const len = 1 + payload.len + pad;
    const pkt = try gpa.alloc(u8, 4 + len);
    @memset(pkt, 0);
    std.mem.writeInt(u32, pkt[0..4], @intCast(len), .big);
    pkt[4] = @intCast(pad);
    @memcpy(pkt[5..][0..payload.len], payload);
    return pkt;
}

/// A stand-in SSH server on a socket of its own, serving one connection as `script` says.
const Server = struct {
    path_buf: sys.PathBuf = undefined,
    path: [:0]const u8 = undefined,
    listener: Fd = -1,
    dir: [:0]const u8 = undefined,
    script: Script,
    thread: std.Thread = undefined,
    /// How the server's one connection ended: a client that gives up ends it early.
    ended: anyerror!void = {},

    fn start(s: *Server, dir: [:0]const u8) !void {
        s.dir = dir;
        s.path = try sys.pathZ(&s.path_buf, "{s}/ssh.sock", .{dir});
        s.listener = try io.socket.listen(s.path);
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
    }

    fn join(s: *Server) void {
        s.thread.join();
        sys.close(s.listener);
    }

    fn serve(s: *Server) void {
        s.ended = s.serveOne();
    }

    fn serveOne(s: *Server) !void {
        const gpa = std.heap.page_allocator;
        const fd = while (true) {
            if (try io.socket.acceptNext(s.listener)) |a| break a;
            if (!try io.socket.pollReadable(s.listener, 3000)) return error.TimedOut;
        };
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 3000);
        try io.socket.sendAll(fd, "a line before the version\r\n");
        try io.socket.sendAll(fd, s.script.banner);
        if (s.script.stall) {
            var one: [256]u8 = undefined;
            while ((io.socket.recvFull(fd, &one) catch 0) > 0) {}
            return;
        }
        // An ignored message, then KEXINIT.
        const ignore = try packetOf(gpa, "\x02\x00\x00\x00\x00");
        defer gpa.free(ignore);
        try io.socket.sendAll(fd, ignore);
        var kexinit: std.ArrayList(u8) = .empty;
        defer kexinit.deinit(gpa);
        try kexinit.append(gpa, msg_kexinit);
        try kexinit.appendNTimes(gpa, 0x11, 16);
        for ([_][]const u8{ s.script.kex, s.script.hostkey, "aes128-ctr", "aes128-ctr", "hmac-sha2-256", "hmac-sha2-256", "none", "none", "", "" }) |l| {
            var n: [4]u8 = undefined;
            std.mem.writeInt(u32, &n, @intCast(l.len), .big);
            try kexinit.appendSlice(gpa, &n);
            try kexinit.appendSlice(gpa, l);
        }
        try kexinit.appendNTimes(gpa, 0, 5);
        if (s.script.pad) |p| {
            const want: usize = if (p.aligned) 0 else 1;
            while ((5 + kexinit.items.len + p.len) % 8 != want) try kexinit.append(gpa, 0);
        }
        const kpkt = if (s.script.pad) |p| try packetPadded(gpa, kexinit.items, p.len) else try packetOf(gpa, kexinit.items);
        defer gpa.free(kpkt);
        if (s.script.forged_len) |l| std.mem.writeInt(u32, kpkt[0..4], l, .big);
        try io.socket.sendAll(fd, kpkt);
        if (s.script.forged_len != null) return;
        // The client's version line, KEXINIT and ECDH_INIT are read and not checked here.
        if (s.script.pinned_meanwhile) |text| {
            var b: sys.PathBuf = undefined;
            const ssh_dir = try sys.pathZ(&b, "{s}/ssh", .{s.dir});
            try sys.mkdirPrivate(ssh_dir);
            try writeTestKnownHosts(ssh_dir, text);
        }
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(gpa);
        try reply.append(gpa, msg_kex_ecdh_reply);
        var n: [4]u8 = undefined;
        std.mem.writeInt(u32, &n, @intCast(s.script.key.len), .big);
        try reply.appendSlice(gpa, &n);
        try reply.appendSlice(gpa, s.script.key);
        try reply.appendNTimes(gpa, 0x22, 4 + 32 + 4 + 83);
        const rpkt = try packetOf(gpa, reply.items);
        defer gpa.free(rpkt);
        try io.socket.sendAll(fd, rpkt);
        var rest: [4096]u8 = undefined;
        _ = io.socket.recvFull(fd, &rest) catch 0;
    }
};

const Dir = struct {
    root: daemon.lock.TestDir = undefined,
    path: [:0]const u8 = undefined,

    fn make(d: *Dir) !void {
        d.root = try daemon.lock.TestDir.make();
        d.path = d.root.path();
    }

    fn remove(d: *Dir) void {
        var b: sys.PathBuf = undefined;
        for ([_][]const u8{ "ssh/known_hosts", "ssh.sock" }) |n| {
            const p = sys.pathZ(&b, "{s}/{s}", .{ d.path, n }) catch continue;
            sys.unlink(p) catch |err| switch (err) {
                // Left behind: the next test's folder has a name of its own.
                error.WriteFailed => {},
            };
        }
        if (sys.pathZ(&b, "{s}/ssh", .{d.path})) |p| {
            sys.rmdir(p) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        } else |err| switch (err) {
            error.NameTooLong => {},
        }
        d.root.remove();
    }

    fn knownHosts(d: *const Dir, out: []u8) !?[]const u8 {
        var b: sys.PathBuf = undefined;
        const p = try sys.pathZ(&b, "{s}/ssh/known_hosts", .{d.path});
        const fd = sys.open(p, .read) catch |err| switch (err) {
            error.NotFound => return null,
            else => return err,
        };
        defer sys.close(fd);
        try testing.expectEqual(@as(u32, 0o600), (try sys.stat(p)).mode & 0o777);
        return out[0..try sys.readFull(fd, out)];
    }
};

/// What a pin against a stand-in server left: its folder and the known_hosts written, if any.
const Pinned = struct {
    dir: Dir = .{},
    buf: [256]u8 = undefined,
    len: ?usize = null,

    fn text(p: *const Pinned) ?[]const u8 {
        return if (p.len) |n| p.buf[0..n] else null;
    }
};

fn writeTestKnownHosts(ssh_dir: [:0]const u8, text: []const u8) !void {
    var pb: sys.PathBuf = undefined;
    const path = try sys.pathZ(&pb, "{s}/known_hosts", .{ssh_dir});
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, text);
}

fn pinWith(p: *Pinned, script: Script) !void {
    try pinWithTimeout(p, script, peek_timeout_ms);
}

fn pinWithTimeout(p: *Pinned, script: Script, timeout_ms: u32) !void {
    p.* = .{};
    try p.dir.make();
    errdefer p.dir.remove();
    if (script.emptied) {
        var b: sys.PathBuf = undefined;
        const ssh_dir = try sys.pathZ(&b, "{s}/ssh", .{p.dir.path});
        try sys.mkdirPrivate(ssh_dir);
        try writeTestKnownHosts(ssh_dir, "");
    }
    var s: Server = .{ .script = script };
    try s.start(p.dir.path);
    ensureKnownHostsWithin(p.dir.path, 42, s.path, timeout_ms);
    // One that made no connection leaves the server waiting for its first.
    if (script.emptied) sys.close(try io.socket.connect(s.path));
    s.join();
    if (try p.dir.knownHosts(&p.buf)) |t| p.len = t.len;
}

test "the host key of the guest's SSH is pinned for ravine-<computer>, private to the user" {
    var r: Pinned = undefined;
    try pinWith(&r, .{});
    defer r.dir.remove();
    var want: [line_max_len]u8 = undefined;
    try testing.expectEqualStrings(knownHostsLine(&want, 42, &test_key).?, r.text() orelse return error.TestUnexpectedResult);
    var widest: [line_max_len]u8 = undefined;
    try testing.expect(knownHostsLine(&widest, std.math.maxInt(u64), &test_key) != null);
    try testing.expect(std.mem.startsWith(u8, r.text().?, "ravine-42 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI"));
}

test "a known_hosts left empty, as ssh-keygen -R leaves it, pins nothing: the key is pinned again" {
    var r: Pinned = undefined;
    try pinWith(&r, .{ .emptied = true });
    defer r.dir.remove();
    try testing.expect(std.mem.startsWith(u8, r.text() orelse return error.TestUnexpectedResult, "ravine-42 ssh-ed25519 "));
}

test "a server that offers no ed25519 key, sends another type, a malformed or an oversized packet, has nothing pinned" {
    const scripts = [_]Script{
        .{ .hostkey = "rsa-sha2-512" },
        .{ .kex = "diffie-hellman-group14-sha256" },
        .{ .key = "\x00\x00\x00\x07ssh-rsa\x00\x00\x00\x03\x01\x00\x01" },
        .{ .key = key_prefix ++ "short" },
        .{ .banner = "SSH-1.5-old\r\n" },
        .{ .forged_len = packet_max + 1 },
        .{ .forged_len = 3 },
        // RFC 4253, 6: padding under 4 bytes, and a packet not a multiple of 8.
        .{ .pad = .{ .len = 2, .aligned = true } },
        .{ .pad = .{ .len = 4, .aligned = false } },
    };
    for (scripts) |sc| {
        var r: Pinned = undefined;
        try pinWith(&r, sc);
        defer r.dir.remove();
        try testing.expectEqual(@as(?[]const u8, null), r.text());
    }
}

test "a server's KEXINIT with more padding than it needs is read" {
    var r: Pinned = undefined;
    try pinWith(&r, .{ .pad = .{ .len = 12, .aligned = true } });
    defer r.dir.remove();
    try testing.expect(r.text() != null);
}

test "a known_hosts already there is never replaced, and no connection is made for it" {
    var d: Dir = .{};
    try d.make();
    defer d.remove();
    var b: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&b, "{s}/ssh", .{d.path});
    try sys.mkdirPrivate(ssh_dir);
    try writeTestKnownHosts(ssh_dir, "ravine-42 ssh-ed25519 KEPT\n");
    // No server listens: a connection would fail, and nothing changes either way.
    var sb: sys.PathBuf = undefined;
    ensureKnownHosts(d.path, 42, try sys.pathZ(&sb, "{s}/ssh.sock", .{d.path}));
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("ravine-42 ssh-ed25519 KEPT\n", (try d.knownHosts(&out)).?);
}

test "a server that stalls after its version is left at the peek's time in all, and nothing is pinned" {
    const timeout_ms: u32 = 150;
    const start = try sys.tryAwakeNs();
    var r: Pinned = undefined;
    try pinWithTimeout(&r, .{ .stall = true }, timeout_ms);
    defer r.dir.remove();
    const took = (try sys.tryAwakeNs()) - start;
    try testing.expectEqual(@as(?[]const u8, null), r.text());
    try testing.expect(took >= (timeout_ms - 50) * std.time.ns_per_ms);
    try testing.expect(took < (timeout_ms + 1000) * std.time.ns_per_ms);
}

test "a known_hosts another pin writes while the exchange runs is kept, never replaced" {
    var r: Pinned = undefined;
    try pinWith(&r, .{ .pinned_meanwhile = "ravine-42 ssh-ed25519 FIRST\n" });
    defer r.dir.remove();
    try testing.expectEqualStrings("ravine-42 ssh-ed25519 FIRST\n", r.text() orelse return error.TestUnexpectedResult);
}

test "a listener whose queue is full holds the peek no longer than its time in all" {
    var d: Dir = .{};
    try d.make();
    defer d.remove();
    var b: sys.PathBuf = undefined;
    const path = try sys.pathZ(&b, "{s}/ssh.sock", .{d.path});
    const listener = try io.socket.listen(path);
    defer sys.close(listener);
    // Connections nobody takes, until the queue refuses or holds the next one.
    var held: [256]Fd = undefined;
    var n: usize = 0;
    defer for (held[0..n]) |fd| sys.close(fd);
    while (n < held.len) {
        const s = io.socket.connectStarted(path) catch break;
        held[n] = s.fd;
        n += 1;
        if (s.pending) break;
    }
    const start = try sys.tryAwakeNs();
    var key: Key = undefined;
    if (peekHostKey(path, 100, &key)) |_| return error.TestUnexpectedResult else |err| switch (err) {
        error.Unreachable, error.TimedOut => {},
        error.Protocol, error.NoCommonAlgorithm, error.BadKey => return error.TestUnexpectedResult,
    }
    try testing.expect((try sys.tryAwakeNs()) - start < 1100 * std.time.ns_per_ms);
}
