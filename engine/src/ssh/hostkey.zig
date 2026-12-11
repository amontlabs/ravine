//! SSH-2 `ssh-ed25519` host key peeker (RFC 4253, RFC 8731 `curve25519-sha256`, RFC 8709
//! `ssh-ed25519`). Connects to a unix socket forwarding to guest port 22, completes the start of
//! key exchange through `SSH_MSG_KEX_ECDH_REPLY`, validates the server's `ssh-ed25519` host key
//! blob, and closes the connection. Used both by `ravine-helper` to pin a fork's host key on
//! first SSH connect and by `base_image` during the offline base-disk prep boot.

const std = @import("std");
const io = @import("io");

const sys = io.sys;
const Fd = sys.Fd;

/// The whole peek, from connect to the server's host key.
pub const peek_timeout_ms: u32 = 1500;
/// The longest packet read from the server: RFC 4253 asks every implementation to take 35000.
pub const packet_max: usize = 32 * 1024;
const banner_lines_max = 16;
const line_max = 255;
const skipped_max = 8;

const msg_disconnect = 1;
const msg_ignore = 2;
const msg_debug = 4;
const msg_kexinit = 20;
const msg_kex_ecdh_init = 30;
const msg_kex_ecdh_reply = 31;

const client_version = "SSH-2.0-RavinePin";

/// An `ssh-ed25519` public key blob: its type and its 32 bytes, each as an SSH string.
pub const key_prefix = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
pub const key_len = key_prefix.len + 32;
pub const Key = [key_len]u8;

pub const Error = error{
    /// The server could not be reached, or the connection failed or closed.
    Unreachable,
    TimedOut,
    /// The server said something an SSH server does not say, or too much of it.
    Protocol,
    /// The server offers no `curve25519-sha256` exchange or no `ssh-ed25519` host key.
    NoCommonAlgorithm,
    /// The host key the server sent is not one `ssh-ed25519` key.
    BadKey,
};

pub const b64_len = std.base64.standard.Encoder.calcSize(key_len);
/// The longest line `knownHostsLine` writes: the largest computer number, 20 digits.
pub const line_max_len = "ravine-".len + 20 + " ssh-ed25519 ".len + b64_len + 1;
/// The longest line `publicKeyLine` writes (`ssh-ed25519 <base64>\n`).
pub const pubkey_line_max_len = "ssh-ed25519 ".len + b64_len + 1;

/// `ravine-<computer> ssh-ed25519 <base64 of key>` and its end of line; null when `out` is short.
pub fn knownHostsLine(out: []u8, computer: u64, key: *const Key) ?[]const u8 {
    var b64: [b64_len]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64, key);
    return std.fmt.bufPrint(out, "ravine-{d} ssh-ed25519 {s}\n", .{ computer, enc }) catch null;
}

/// The line of `known_hosts` that pins the host key `text` (an OpenSSH `.pub`: `ssh-ed25519`,
/// the key's blob in base64 and maybe a comment, on one line) for `ravine-<computer>`; null when
/// `text` is not one such line or its blob is not one `ssh-ed25519` key.
pub fn knownHostsLineOfPublicKey(out: []u8, computer: u64, text: []const u8) ?[]const u8 {
    const line = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    for (line) |ch| if (ch < 0x20 or ch > 0x7e) return null;
    var parts = std.mem.splitScalar(u8, line, ' ');
    const kind = parts.next() orelse return null;
    const blob = parts.next() orelse return null;
    if (!std.mem.eql(u8, kind, "ssh-ed25519")) return null;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(blob) catch return null;
    if (n != key_len) return null;
    var key: Key = undefined;
    dec.decode(&key, blob) catch return null;
    if (!std.mem.eql(u8, key[0..key_prefix.len], key_prefix)) return null;
    return std.fmt.bufPrint(out, "ravine-{d} ssh-ed25519 {s}\n", .{ computer, blob }) catch null;
}

/// `ssh-ed25519 <base64 of key>\n` (matching OpenSSH `ssh_host_ed25519_key.pub`); null if short.
pub fn publicKeyLine(out: []u8, key: *const Key) ?[]const u8 {
    var b64: [b64_len]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64, key);
    return std.fmt.bufPrint(out, "ssh-ed25519 {s}\n", .{enc}) catch null;
}

/// Connects to the SSH server at `sock` and reads its `ssh-ed25519` host key into `out`, within
/// `timeout_ms` in all.
pub fn peekHostKey(sock: [:0]const u8, timeout_ms: u32, out: *Key) Error!void {
    const now = sys.tryAwakeNs() catch return error.TimedOut;
    const started = io.socket.connectStarted(sock) catch return error.Unreachable;
    var conn: Conn = .{ .fd = started.fd, .until = now + @as(u64, timeout_ms) * std.time.ns_per_ms };
    defer sys.close(conn.fd);
    if (started.pending) {
        try conn.wait(io.socket.poll_out);
        if (!io.socket.connectEnded(conn.fd)) return error.Unreachable;
    }
    try conn.sendAll(client_version ++ "\r\n");
    try conn.readVersion();
    const server_init = try conn.readMessage(msg_kexinit);
    try offersCurveAndEd25519(server_init);
    try conn.sendPacket(&client_kexinit);
    var seed: [32]u8 = undefined;
    sys.randomBytes(&seed) catch return error.Unreachable;
    const pair = std.crypto.dh.X25519.KeyPair.generateDeterministic(seed);
    var init_msg: [1 + 4 + 32]u8 = undefined;
    init_msg[0] = msg_kex_ecdh_init;
    std.mem.writeInt(u32, init_msg[1..5], 32, .big);
    @memcpy(init_msg[5..], &pair.public_key);
    try conn.sendPacket(&init_msg);
    const reply = try conn.readMessage(msg_kex_ecdh_reply);
    if (reply.len < 5) return error.Protocol;
    const n = std.mem.readInt(u32, reply[1..5], .big);
    if (n != key_len or reply.len < 5 + key_len) return error.BadKey;
    const blob = reply[5..][0..key_len];
    if (!std.mem.eql(u8, blob[0..key_prefix.len], key_prefix)) return error.BadKey;
    out.* = blob.*;
}

const client_kexinit = blk: {
    const lists = [_][]const u8{
        "curve25519-sha256,curve25519-sha256@libssh.org",
        "ssh-ed25519",
        "chacha20-poly1305@openssh.com,aes128-ctr,aes256-gcm@openssh.com",
        "chacha20-poly1305@openssh.com,aes128-ctr,aes256-gcm@openssh.com",
        "hmac-sha2-256-etm@openssh.com,hmac-sha2-256",
        "hmac-sha2-256-etm@openssh.com,hmac-sha2-256",
        "none",
        "none",
        "",
        "",
    };
    var len: usize = 1 + 16 + 1 + 4;
    for (lists) |l| len += 4 + l.len;
    var b: [len]u8 = @splat(0);
    b[0] = msg_kexinit;
    var at: usize = 17;
    for (lists) |l| {
        std.mem.writeInt(u32, b[at..][0..4], l.len, .big);
        @memcpy(b[at + 4 ..][0..l.len], l);
        at += 4 + l.len;
    }
    break :blk b;
};

fn offersCurveAndEd25519(payload: []const u8) Error!void {
    if (payload.len < 17) return error.Protocol;
    var at: usize = 17;
    const kex = try nameList(payload, &at);
    const hostkey = try nameList(payload, &at);
    if (!has(kex, "curve25519-sha256") and !has(kex, "curve25519-sha256@libssh.org")) return error.NoCommonAlgorithm;
    if (!has(hostkey, "ssh-ed25519")) return error.NoCommonAlgorithm;
}

fn nameList(payload: []const u8, at: *usize) Error![]const u8 {
    if (payload.len - at.* < 4) return error.Protocol;
    const n = std.mem.readInt(u32, payload[at.*..][0..4], .big);
    if (n > payload.len - at.* - 4) return error.Protocol;
    const list = payload[at.* + 4 ..][0..n];
    at.* += 4 + n;
    return list;
}

fn has(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

const Conn = struct {
    fd: Fd,
    until: u64,
    buf: [packet_max + 4]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn wait(conn: *Conn, events: i16) Error!void {
        while (true) {
            const now = sys.tryAwakeNs() catch return error.TimedOut;
            if (now >= conn.until) return error.TimedOut;
            const ms: i32 = @intCast(@min((conn.until - now) / std.time.ns_per_ms + 1, 1000));
            var fds = [_]io.socket.PollFd{.{ .fd = conn.fd, .events = events, .revents = 0 }};
            _ = io.socket.pollMany(&fds, ms) catch return error.Unreachable;
            if (fds[0].revents != 0) return;
        }
    }

    fn sendAll(conn: *Conn, bytes: []const u8) Error!void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = io.socket.sendSome(conn.fd, bytes[done..]) catch return error.Unreachable;
            done += n;
            if (n == 0) try conn.wait(io.socket.poll_out);
        }
    }

    fn sendPacket(conn: *Conn, payload: []const u8) Error!void {
        var pkt: [1024]u8 = @splat(0);
        var pad: usize = 8 - (5 + payload.len) % 8;
        if (pad < 4) pad += 8;
        const len = 1 + payload.len + pad;
        if (4 + len > pkt.len) return error.Protocol;
        std.mem.writeInt(u32, pkt[0..4], @intCast(len), .big);
        pkt[4] = @intCast(pad);
        @memcpy(pkt[5..][0..payload.len], payload);
        try conn.sendAll(pkt[0 .. 4 + len]);
    }

    fn fill(conn: *Conn, n: usize) Error!void {
        if (n > conn.buf.len) return error.Protocol;
        if (conn.start + n > conn.buf.len) {
            std.mem.copyForwards(u8, conn.buf[0 .. conn.end - conn.start], conn.buf[conn.start..conn.end]);
            conn.end -= conn.start;
            conn.start = 0;
        }
        while (conn.end - conn.start < n) {
            const got = io.socket.recvSome(conn.fd, conn.buf[conn.end..]) catch return error.Unreachable;
            const k = got orelse {
                try conn.wait(io.socket.poll_in);
                continue;
            };
            if (k == 0) return error.Unreachable;
            conn.end += k;
        }
    }

    fn readVersion(conn: *Conn) Error!void {
        for (0..banner_lines_max + 1) |_| {
            var len: usize = 0;
            while (true) {
                if (len == line_max) return error.Protocol;
                try conn.fill(len + 1);
                len += 1;
                if (conn.buf[conn.start + len - 1] == '\n') break;
            }
            const line = conn.buf[conn.start..][0..len];
            conn.start += len;
            if (std.mem.startsWith(u8, line, "SSH-2.0-")) return;
            if (std.mem.startsWith(u8, line, "SSH-")) return error.Protocol;
        }
        return error.Protocol;
    }

    fn readMessage(conn: *Conn, want: u8) Error![]const u8 {
        for (0..skipped_max + 1) |_| {
            try conn.fill(4);
            const len = std.mem.readInt(u32, conn.buf[conn.start..][0..4], .big);
            if (len < 5 or len > packet_max) return error.Protocol;
            try conn.fill(4 + len);
            const pkt = conn.buf[conn.start + 4 ..][0..len];
            conn.start += 4 + len;
            const pad = pkt[0];
            if (pad < 4 or pad >= len - 1 or (4 + len) % 8 != 0) return error.Protocol;
            const payload = pkt[1 .. len - pad];
            switch (payload[0]) {
                msg_ignore, msg_debug => continue,
                msg_disconnect => return error.Unreachable,
                else => {},
            }
            if (payload[0] != want) return error.Protocol;
            return payload;
        }
        return error.Protocol;
    }
};

const testing = std.testing;

test "publicKeyLine and knownHostsLine format an ssh-ed25519 blob cleanly" {
    const sample: Key = key_prefix.* ++ @as([32]u8, @splat(0x42));
    var pub_buf: [pubkey_line_max_len]u8 = undefined;
    const pub_line = publicKeyLine(&pub_buf, &sample).?;
    try testing.expect(std.mem.startsWith(u8, pub_line, "ssh-ed25519 "));
    try testing.expect(std.mem.endsWith(u8, pub_line, "\n"));

    var kh_buf: [line_max_len]u8 = undefined;
    const kh_line = knownHostsLine(&kh_buf, 7, &sample).?;
    try testing.expect(std.mem.startsWith(u8, kh_line, "ravine-7 ssh-ed25519 "));
    try testing.expectEqualStrings(pub_line, kh_line["ravine-7 ".len..]);
}

test "a public key file pins its one ssh-ed25519 key, comment or not, and nothing else is pinned" {
    const sample: Key = key_prefix.* ++ @as([32]u8, @splat(0x42));
    var pub_buf: [pubkey_line_max_len]u8 = undefined;
    const pub_line = publicKeyLine(&pub_buf, &sample).?;
    var want_buf: [line_max_len]u8 = undefined;
    const want = knownHostsLine(&want_buf, 9, &sample).?;

    var out: [line_max_len + 64]u8 = undefined;
    try testing.expectEqualStrings(want, knownHostsLineOfPublicKey(&out, 9, pub_line).?);
    var commented_buf: [pubkey_line_max_len + 16]u8 = undefined;
    const commented = try std.fmt.bufPrint(&commented_buf, "{s} root@base\n", .{pub_line[0 .. pub_line.len - 1]});
    try testing.expectEqualStrings(want, knownHostsLineOfPublicKey(&out, 9, commented).?);

    for ([_][]const u8{
        "",
        "ssh-ed25519",
        "ssh-rsa AAAAB3NzaC1yc2E=\n",
        "ssh-ed25519 not-base64!\n",
        "ssh-ed25519 AAAA\n",
        // Two lines would pin a second host.
        "ssh-ed25519 AAAA\nother ssh-ed25519 AAAA\n",
    }) |text| try testing.expectEqual(@as(?[]const u8, null), knownHostsLineOfPublicKey(&out, 9, text));
}
