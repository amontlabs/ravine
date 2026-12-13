//! Pure-Zig Ed25519 OpenSSH keypair generator (`computer-image`, `computers-linux-main-on-a-mac`):
//! produces a unique per-machine `id_ed25519` (unencrypted `openssh-key-v1` PEM) and
//! `id_ed25519.pub` (`ssh-ed25519 <base64> ravine-base\n`) with zero external `ssh-keygen`
//! dependency. `clients.zig` keeps the pair a machine has.

const std = @import("std");
const io = @import("io");

const sys = io.sys;
const Ed25519 = std.crypto.sign.Ed25519;

pub const Error = error{
    EntropyFailed,
    IdentityElement,
    OutOfMemory,
};

pub const ParseError = error{
    InvalidKey,
    OutOfMemory,
};

pub const comment_default = "ravine-base";
const key_type = "ssh-ed25519";
const openssh_magic = "openssh-key-v1\x00";
const pem_header = "-----BEGIN OPENSSH PRIVATE KEY-----\n";
const pem_footer = "-----END OPENSSH PRIVATE KEY-----\n";
const pem_header_line = "-----BEGIN OPENSSH PRIVATE KEY-----";
const pem_footer_line = "-----END OPENSSH PRIVATE KEY-----";
const pem_max = 16 * 1024;
const pub_blob_prefix = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
const pub_blob_len = pub_blob_prefix.len + Ed25519.PublicKey.encoded_length;

pub const Generated = struct {
    private_pem: []u8,
    public_line: []u8,

    pub fn deinit(self: *Generated, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.private_pem);
        gpa.free(self.private_pem);
        gpa.free(self.public_line);
    }
};

/// Generates a fresh Ed25519 OpenSSH keypair from system entropy.
pub fn generate(gpa: std.mem.Allocator, comment: []const u8) Error!Generated {
    var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    sys.randomBytes(&seed) catch return error.EntropyFailed;
    var check_bytes: [4]u8 = undefined;
    sys.randomBytes(&check_bytes) catch return error.EntropyFailed;
    const check_int = std.mem.readInt(u32, &check_bytes, .big);
    return generateFromSeed(gpa, seed, check_int, comment);
}

/// Deterministic variant for unit tests.
pub fn generateFromSeed(gpa: std.mem.Allocator, seed: [Ed25519.KeyPair.seed_length]u8, check_int: u32, comment: []const u8) Error!Generated {
    var kp = Ed25519.KeyPair.generateDeterministic(seed) catch return error.IdentityElement;
    defer std.crypto.secureZero(u8, &kp.secret_key.bytes);

    // Public key blob: string("ssh-ed25519") || string(pub32) = 4+11+4+32 = 51 bytes.
    var pub_blob: [4 + key_type.len + 4 + 32]u8 = undefined;
    var p: usize = 0;
    p = putSshString(&pub_blob, p, key_type);
    p = putSshString(&pub_blob, p, &kp.public_key.bytes);

    const b64_pub_len = std.base64.standard.Encoder.calcSize(pub_blob.len);
    const pub_line_len = key_type.len + 1 + b64_pub_len + (if (comment.len > 0) 1 + comment.len else 0) + 1;
    const public_line = try gpa.alloc(u8, pub_line_len);
    errdefer gpa.free(public_line);
    var pos: usize = 0;
    @memcpy(public_line[pos..][0..key_type.len], key_type);
    pos += key_type.len;
    public_line[pos] = ' ';
    pos += 1;
    _ = std.base64.standard.Encoder.encode(public_line[pos..][0..b64_pub_len], &pub_blob);
    pos += b64_pub_len;
    if (comment.len > 0) {
        public_line[pos] = ' ';
        pos += 1;
        @memcpy(public_line[pos..][0..comment.len], comment);
        pos += comment.len;
    }
    public_line[pos] = '\n';

    // Private section (unencrypted, 8-byte block padded with 1, 2, 3, ...):
    //   uint32 check1, uint32 check2,
    //   string("ssh-ed25519"), string(pub32), string(seed32 || pub32), string(comment), padding.
    const priv_raw_unpadded = 4 + 4 + (4 + key_type.len) + (4 + 32) + (4 + 64) + (4 + comment.len);
    const pad_len = (8 - (priv_raw_unpadded % 8)) % 8;
    const priv_section_len = priv_raw_unpadded + pad_len;

    const priv_section = try gpa.alloc(u8, priv_section_len);
    defer {
        std.crypto.secureZero(u8, priv_section);
        gpa.free(priv_section);
    }
    var q: usize = 0;
    std.mem.writeInt(u32, priv_section[q..][0..4], check_int, .big);
    q += 4;
    std.mem.writeInt(u32, priv_section[q..][0..4], check_int, .big);
    q += 4;
    q = putSshString(priv_section, q, key_type);
    q = putSshString(priv_section, q, &kp.public_key.bytes);
    q = putSshString(priv_section, q, &kp.secret_key.bytes);
    q = putSshString(priv_section, q, comment);
    for (0..pad_len) |i| {
        priv_section[q + i] = @intCast(i + 1);
    }

    // Outer openssh-key-v1 binary blob:
    //   "openssh-key-v1\0", string("none"), string("none"), string(""), uint32(1),
    //   string(pub_blob), string(priv_section).
    const outer_len = openssh_magic.len + (4 + 4) + (4 + 4) + (4 + 0) + 4 + (4 + pub_blob.len) + (4 + priv_section.len);
    const outer = try gpa.alloc(u8, outer_len);
    defer {
        std.crypto.secureZero(u8, outer);
        gpa.free(outer);
    }
    var r: usize = 0;
    @memcpy(outer[r..][0..openssh_magic.len], openssh_magic);
    r += openssh_magic.len;
    r = putSshString(outer, r, "none");
    r = putSshString(outer, r, "none");
    r = putSshString(outer, r, "");
    std.mem.writeInt(u32, outer[r..][0..4], 1, .big);
    r += 4;
    r = putSshString(outer, r, &pub_blob);
    r = putSshString(outer, r, priv_section);

    // Base64 encode and wrap at 70 columns per OpenSSH sshkey.c convention.
    const b64_len = std.base64.standard.Encoder.calcSize(outer.len);
    const b64_raw = try gpa.alloc(u8, b64_len);
    defer {
        std.crypto.secureZero(u8, b64_raw);
        gpa.free(b64_raw);
    }
    _ = std.base64.standard.Encoder.encode(b64_raw, outer);

    const wrap = 70;
    const lines = (b64_len + wrap - 1) / wrap;
    const pem_len = pem_header.len + b64_len + lines + pem_footer.len;
    const private_pem = try gpa.alloc(u8, pem_len);
    errdefer {
        std.crypto.secureZero(u8, private_pem);
        gpa.free(private_pem);
    }
    var w: usize = 0;
    @memcpy(private_pem[w..][0..pem_header.len], pem_header);
    w += pem_header.len;
    var off: usize = 0;
    while (off < b64_len) {
        const take = @min(wrap, b64_len - off);
        @memcpy(private_pem[w..][0..take], b64_raw[off..][0..take]);
        w += take;
        private_pem[w] = '\n';
        w += 1;
        off += take;
    }
    @memcpy(private_pem[w..][0..pem_footer.len], pem_footer);

    return .{
        .private_pem = private_pem,
        .public_line = public_line,
    };
}

fn putSshString(dst: []u8, offset: usize, bytes: []const u8) usize {
    std.mem.writeInt(u32, dst[offset..][0..4], @intCast(bytes.len), .big);
    @memcpy(dst[offset + 4 ..][0..bytes.len], bytes);
    return offset + 4 + bytes.len;
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn readU32(self: *Reader) error{InvalidKey}!u32 {
        if (self.bytes.len - self.pos < 4) return error.InvalidKey;
        const v = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .big);
        self.pos += 4;
        return v;
    }

    fn readString(self: *Reader) error{InvalidKey}![]const u8 {
        const n = try self.readU32();
        if (n > self.bytes.len - self.pos) return error.InvalidKey;
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    fn remaining(self: *const Reader) []const u8 {
        return self.bytes[self.pos..];
    }
};

/// Parses one OpenSSH `ssh-ed25519 <base64> [comment]` public key line into its 32-byte Ed25519
/// public key. Rejects control characters, multi-line input, non-Ed25519 keys, and non-canonical
/// encodings.
pub fn parsePublicKey(text: []const u8) error{InvalidKey}!Ed25519.PublicKey {
    const line = std.mem.trimEnd(u8, text, "\r\n");
    if (line.len == 0 or line.len > 4096) return error.InvalidKey;
    for (line) |ch| {
        if (ch < 0x20 or ch > 0x7e) return error.InvalidKey;
    }
    var parts = std.mem.splitScalar(u8, line, ' ');
    const kind = parts.next() orelse return error.InvalidKey;
    const b64 = parts.next() orelse return error.InvalidKey;
    if (!std.mem.eql(u8, kind, key_type)) return error.InvalidKey;
    if (b64.len == 0) return error.InvalidKey;
    const dec = std.base64.standard.Decoder;
    const decoded_len = dec.calcSizeForSlice(b64) catch return error.InvalidKey;
    if (decoded_len != pub_blob_len) return error.InvalidKey;
    var blob: [pub_blob_len]u8 = undefined;
    dec.decode(&blob, b64) catch return error.InvalidKey;
    if (!std.mem.eql(u8, blob[0..pub_blob_prefix.len], pub_blob_prefix)) return error.InvalidKey;
    return Ed25519.PublicKey.fromBytes(blob[pub_blob_prefix.len..][0..Ed25519.PublicKey.encoded_length].*) catch return error.InvalidKey;
}

/// Parses an unencrypted `openssh-key-v1` Ed25519 private key PEM (the exact format written by
/// `generate` and `ssh-keygen -t ed25519 -N ''`) into an `Ed25519.KeyPair`.
/// Caller must wipe `kp.secret_key.bytes` with `std.crypto.secureZero` when done.
pub fn parsePrivateKey(gpa: std.mem.Allocator, pem: []const u8) ParseError!Ed25519.KeyPair {
    if (pem.len == 0 or pem.len > pem_max) return error.InvalidKey;
    if (!std.mem.startsWith(u8, pem, pem_header_line)) return error.InvalidKey;
    var body_start: usize = pem_header_line.len;
    if (body_start < pem.len and pem[body_start] == '\r') body_start += 1;
    if (body_start >= pem.len or pem[body_start] != '\n') return error.InvalidKey;
    body_start += 1;

    const footer_at = std.mem.indexOfPos(u8, pem, body_start, pem_footer_line) orelse return error.InvalidKey;
    const tail = pem[footer_at + pem_footer_line.len ..];
    if (!(tail.len == 0 or std.mem.eql(u8, tail, "\n") or std.mem.eql(u8, tail, "\r\n"))) {
        return error.InvalidKey;
    }

    const raw_body = pem[body_start..footer_at];
    const b64_clean = try gpa.alloc(u8, raw_body.len);
    defer {
        std.crypto.secureZero(u8, b64_clean);
        gpa.free(b64_clean);
    }
    var b64_len: usize = 0;
    for (raw_body) |ch| {
        if (ch == '\n' or ch == '\r') continue;
        if (ch < 0x21 or ch > 0x7e) return error.InvalidKey;
        b64_clean[b64_len] = ch;
        b64_len += 1;
    }
    if (b64_len == 0) return error.InvalidKey;

    const dec = std.base64.standard.Decoder;
    const outer_len = dec.calcSizeForSlice(b64_clean[0..b64_len]) catch return error.InvalidKey;
    if (outer_len < openssh_magic.len) return error.InvalidKey;
    const outer = try gpa.alloc(u8, outer_len);
    defer {
        std.crypto.secureZero(u8, outer);
        gpa.free(outer);
    }
    dec.decode(outer, b64_clean[0..b64_len]) catch return error.InvalidKey;

    if (!std.mem.startsWith(u8, outer, openssh_magic)) return error.InvalidKey;
    var r: Reader = .{ .bytes = outer[openssh_magic.len..] };
    const ciphername = try r.readString();
    const kdfname = try r.readString();
    const kdfoptions = try r.readString();
    const num_keys = try r.readU32();
    if (!std.mem.eql(u8, ciphername, "none")) return error.InvalidKey;
    if (!std.mem.eql(u8, kdfname, "none")) return error.InvalidKey;
    if (kdfoptions.len != 0) return error.InvalidKey;
    if (num_keys != 1) return error.InvalidKey;

    const pub_blob = try r.readString();
    if (pub_blob.len != pub_blob_len) return error.InvalidKey;
    if (!std.mem.eql(u8, pub_blob[0..pub_blob_prefix.len], pub_blob_prefix)) return error.InvalidKey;
    const outer_pk = pub_blob[pub_blob_prefix.len..][0..Ed25519.PublicKey.encoded_length];

    const priv_section = try r.readString();
    if (r.remaining().len != 0) return error.InvalidKey;
    if (priv_section.len == 0 or priv_section.len % 8 != 0) return error.InvalidKey;

    var pr: Reader = .{ .bytes = priv_section };
    const check1 = try pr.readU32();
    const check2 = try pr.readU32();
    if (check1 != check2) return error.InvalidKey;
    const priv_type = try pr.readString();
    if (!std.mem.eql(u8, priv_type, key_type)) return error.InvalidKey;
    const priv_pk = try pr.readString();
    if (priv_pk.len != Ed25519.PublicKey.encoded_length) return error.InvalidKey;
    if (!std.mem.eql(u8, priv_pk, outer_pk)) return error.InvalidKey;
    const priv_sk = try pr.readString();
    if (priv_sk.len != Ed25519.SecretKey.encoded_length) return error.InvalidKey;
    if (!std.mem.eql(u8, priv_sk[Ed25519.KeyPair.seed_length..], outer_pk)) return error.InvalidKey;
    _ = try pr.readString(); // comment

    const pad = pr.remaining();
    if (pad.len >= 8) return error.InvalidKey;
    for (pad, 0..) |b, i| {
        if (b != @as(u8, @intCast(i + 1))) return error.InvalidKey;
    }

    var seed: [Ed25519.KeyPair.seed_length]u8 = priv_sk[0..Ed25519.KeyPair.seed_length].*;
    defer std.crypto.secureZero(u8, &seed);
    var kp = Ed25519.KeyPair.generateDeterministic(seed) catch return error.InvalidKey;
    if (!std.mem.eql(u8, &kp.public_key.bytes, outer_pk)) {
        std.crypto.secureZero(u8, &kp.secret_key.bytes);
        return error.InvalidKey;
    }
    return kp;
}

const testing = std.testing;

test "generated OpenSSH Ed25519 private key matches its public key and is accepted by ssh-keygen" {
    const gpa = testing.allocator;
    var gen = try generate(gpa, comment_default);
    defer gen.deinit(gpa);

    try testing.expect(std.mem.startsWith(u8, gen.private_pem, pem_header));
    try testing.expect(std.mem.endsWith(u8, gen.private_pem, pem_footer));
    try testing.expect(std.mem.startsWith(u8, gen.public_line, "ssh-ed25519 "));
    try testing.expect(std.mem.endsWith(u8, gen.public_line, " ravine-base\n"));

    // Verify with real /usr/bin/ssh-keygen -y -f when available on the host.
    const keygen_path: [:0]const u8 = "/usr/bin/ssh-keygen";
    if (sys.stat(keygen_path)) |_| {
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-kg-{x}", .{std.mem.readInt(u64, &rnd, .little)});
        try sys.mkdirExclusive(dir);
        defer {
            var k_buf: sys.PathBuf = undefined;
            if (sys.pathZ(&k_buf, "{s}/id_ed25519", .{dir})) |kp| {
                sys.unlink(kp) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            } else |_| {}
            sys.rmdir(dir) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        }
        try sys.writeFileAtomic(dir, "id_ed25519", gen.private_pem);
        var key_buf: sys.PathBuf = undefined;
        const key_path = try sys.pathZ(&key_buf, "{s}/id_ed25519", .{dir});

        var pipe_fds: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&pipe_fds));
        const pid = std.c.fork();
        try testing.expect(pid >= 0);
        if (pid == 0) {
            _ = std.c.close(pipe_fds[0]);
            _ = std.c.dup2(pipe_fds[1], std.c.STDOUT_FILENO);
            _ = std.c.close(pipe_fds[1]);
            const argv = [_:null]?[*:0]const u8{ keygen_path.ptr, "-y", "-f", key_path.ptr };
            const envp = [_:null]?[*:0]const u8{};
            _ = std.c.execve(keygen_path.ptr, &argv, &envp);
            std.c._exit(127);
        }
        _ = std.c.close(pipe_fds[1]);
        var out_buf: [512]u8 = undefined;
        const n = try sys.readFull(pipe_fds[0], &out_buf);
        _ = std.c.close(pipe_fds[0]);
        var status: c_int = 0;
        try testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
        const st: u32 = @bitCast(status);
        try testing.expect(std.c.W.IFEXITED(st) and std.c.W.EXITSTATUS(st) == 0);

        // `ssh-keygen -y` prints `ssh-ed25519 <b64>` (older OpenSSH) or `ssh-ed25519 <b64> <comment>` (OpenSSH 8.2+).
        const want_full = std.mem.trimEnd(u8, gen.public_line, "\r\n");
        const want_prefix = want_full[0 .. want_full.len - (" " ++ comment_default).len];
        const got = std.mem.trimEnd(u8, out_buf[0..n], "\r\n");
        try testing.expect(std.mem.eql(u8, got, want_full) or std.mem.eql(u8, got, want_prefix));
    } else |_| {}
}

test "parsePrivateKey and parsePublicKey round-trip generated keys and reject tampered inputs" {
    const gpa = testing.allocator;
    const seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x3a);
    var gen = try generateFromSeed(gpa, seed, 0x12345678, "ravine-user-ca");
    defer gen.deinit(gpa);

    var kp = try parsePrivateKey(gpa, gen.private_pem);
    defer std.crypto.secureZero(u8, &kp.secret_key.bytes);
    const pk = try parsePublicKey(gen.public_line);
    try testing.expectEqualSlices(u8, &kp.public_key.bytes, &pk.bytes);
    try testing.expectEqualSlices(u8, &seed, &kp.secret_key.seed());

    // Without trailing newline or comment still parses.
    const no_comment_end = std.mem.lastIndexOfScalar(u8, gen.public_line, ' ').?;
    const pk2 = try parsePublicKey(gen.public_line[0..no_comment_end]);
    try testing.expectEqualSlices(u8, &pk.bytes, &pk2.bytes);

    // Reject malformed/tampered keys.
    try testing.expectError(error.InvalidKey, parsePublicKey(""));
    try testing.expectError(error.InvalidKey, parsePublicKey("ssh-rsa AAAA\n"));
    try testing.expectError(error.InvalidKey, parsePublicKey("ssh-ed25519 AAAA\n"));
    try testing.expectError(error.InvalidKey, parsePrivateKey(gpa, ""));
    try testing.expectError(error.InvalidKey, parsePrivateKey(gpa, "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n"));

    const flipped = try gpa.dupe(u8, gen.private_pem);
    defer gpa.free(flipped);
    // Corrupt one base64 character inside the PEM body.
    const body_idx = pem_header.len + 10;
    flipped[body_idx] = if (flipped[body_idx] == 'A') 'B' else 'A';
    try testing.expectError(error.InvalidKey, parsePrivateKey(gpa, flipped));
}
