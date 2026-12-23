//! Which authorities the boundary accepts a host's certificate from.

const std = @import("std");
const builtin = @import("builtin");
const proto = @import("../boundary.zig");
const tls = proto.tls;

const testing = std.testing;

/// Certificates read from PEM text, in order.
const Chain = struct {
    arena: std.heap.ArenaAllocator,
    certs: [8][*]const u8 = undefined,
    lens: [8]usize = undefined,
    n: usize = 0,

    fn read(pem: []const u8) !Chain {
        var chain: Chain = .{ .arena = .init(testing.allocator) };
        errdefer chain.arena.deinit();
        const a = chain.arena.allocator();
        const begin = "-----BEGIN CERTIFICATE-----";
        var rest = pem;
        while (std.mem.find(u8, rest, begin)) |at| {
            const body = rest[at + begin.len ..];
            const end = std.mem.find(u8, body, "-----END") orelse return error.BadPem;
            const decoder = std.base64.standard.decoderWithIgnore("\r\n");
            const der = try a.alloc(u8, body.len);
            chain.certs[chain.n] = der.ptr;
            chain.lens[chain.n] = try decoder.decode(der, body[0..end]);
            chain.n += 1;
            rest = body[end..];
        }
        return chain;
    }

    fn check(chain: *const Chain, ctx: *tls.Ctx, host: [*:0]const u8, at: i64) c_long {
        return tls.stls_check_chain(ctx, host, at, &chain.certs, &chain.lens, chain.n);
    }
};

/// The chain example.com sent on 23 December 2026. Its authority, "SSL.com TLS ECC Root CA 2022",
/// and the one that signed it across, "AAA Certificate Services", are both roots of macOS and are
/// both missing from the file `/etc/ssl/cert.pem` of the same macOS.
const example_com = @embedFile("example_com_chain.pem");
/// A time every certificate of that chain is valid at.
const example_com_at = 1798042490;

test "on a Mac, a host whose authority macOS trusts is accepted when /etc/ssl/cert.pem lacks that authority" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    var chain = try Chain.read(example_com);
    defer chain.arena.deinit();
    var err: [200]u8 = undefined;
    const ctx = proto.host_trust.clientCtx("/etc/ssl/cert.pem", &err) orelse return error.TestUnexpectedResult;
    defer tls.stls_ctx_free(ctx);
    try testing.expectEqual(@as(c_long, 0), chain.check(ctx, "example.com", example_com_at));
}

test "on a Mac, that chain is still refused for another name, out of date, incomplete or altered" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    var chain = try Chain.read(example_com);
    defer chain.arena.deinit();
    var err: [200]u8 = undefined;
    const ctx = proto.host_trust.clientCtx("/etc/ssl/cert.pem", &err) orelse return error.TestUnexpectedResult;
    defer tls.stls_ctx_free(ctx);
    try testing.expect(chain.check(ctx, "example.org", example_com_at) != 0);
    const year = 365 * 24 * 60 * 60;
    try testing.expect(chain.check(ctx, "example.com", example_com_at + year) != 0);
    try testing.expect(chain.check(ctx, "example.com", example_com_at - year) != 0);
    chain.n = 1;
    try testing.expect(chain.check(ctx, "example.com", example_com_at) != 0);
    // The last bytes of the host's certificate are its signature.
    chain.n = 4;
    @constCast(chain.certs[0])[chain.lens[0] - 1] ^= 1;
    try testing.expect(chain.check(ctx, "example.com", example_com_at) != 0);
}

/// Two authorities, and a file that holds only the second's certificate.
const Authorities = struct {
    now: i64,
    host: proto.mint.Authority,
    other: proto.mint.Authority,
    tmp: testing.TmpDir,
    file: [:0]u8,

    fn make() !Authorities {
        const now = @divTrunc(proto.net.nowMs(), 1000);
        var host = try proto.mint.Authority.create(testing.allocator, @splat(1), "The host's authority", now, 30);
        errdefer host.deinit(testing.allocator);
        var other = try proto.mint.Authority.create(testing.allocator, @splat(2), "Another authority", now, 30);
        errdefer other.deinit(testing.allocator);
        const pem = try proto.mint.pem(testing.allocator, "CERTIFICATE", other.cert);
        defer testing.allocator.free(pem);
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "roots.pem", .data = pem });
        const file = try tmp.dir.realPathFileAlloc(testing.io, "roots.pem", testing.allocator);
        return .{ .now = now, .host = host, .other = other, .tmp = tmp, .file = file };
    }

    fn deinit(a: *Authorities) void {
        testing.allocator.free(a.file);
        a.tmp.cleanup();
        a.other.deinit(testing.allocator);
        a.host.deinit(testing.allocator);
    }
};

/// A whole handshake with a host named `a.example` whose certificate `by` signed, on a client that
/// asks for `name`: why the host was refused, or 0.
fn handshake(a: *const Authorities, by: *const proto.mint.Authority, name: [*:0]const u8, finder: ?tls.RootFinder) !c_long {
    var err: [200]u8 = undefined;
    const client_ctx = proto.host_trust.clientCtx(a.file, &err) orelse return error.TestUnexpectedResult;
    defer tls.stls_ctx_free(client_ctx);
    if (finder) |f| tls.stls_ctx_set_root_finder(client_ctx, f);
    const server_ctx = tls.stls_ctx_new(1, null, 0, &err, err.len) orelse return error.TestUnexpectedResult;
    defer tls.stls_ctx_free(server_ctx);

    const key = try proto.mint.KeyPair.generateDeterministic(@splat(3));
    var key_buf: [160]u8 = undefined;
    const key_der = try proto.mint.privateKeyDer(key, &key_buf);
    try testing.expectEqual(@as(c_int, 1), tls.stls_ctx_set_server_creds(server_ctx, by.cert.ptr, by.cert.len, key_der.ptr, key_der.len));
    const leaf = try proto.mint.leafCertificate(testing.allocator, by, key.public_key, "a.example", @splat(4), a.now, 10);
    defer testing.allocator.free(leaf);

    var pair: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| proto.net.close(fd);
    for (pair) |fd| try proto.net.setNonBlocking(fd);
    const server = tls.stls_server_new(server_ctx, pair[0], leaf.ptr, leaf.len, null) orelse return error.TestUnexpectedResult;
    defer tls.stls_free(server);
    const client = tls.stls_client_new(client_ctx, pair[1], name, "", 0) orelse return error.TestUnexpectedResult;
    defer tls.stls_free(client);
    for (0..100) |_| {
        switch (tls.stls_handshake(client)) {
            tls.done => return 0,
            tls.failed => {
                var f: tls.Fail = undefined;
                tls.stls_failure(client, &f);
                try testing.expect(f.verify != 0);
                return f.verify;
            },
            else => _ = tls.stls_handshake(server),
        }
    }
    return error.TestUnexpectedResult;
}

/// What the stand-in for the system answers, and what it was asked.
var named: []const u8 = &.{};
var asked: usize = 0;
var asked_for: [32]u8 = undefined;
var asked_certs: usize = 0;

fn standIn(host: [*:0]const u8, _: i64, _: [*]const [*]const u8, _: [*]const usize, n: usize, out: [*]u8, out_cap: usize) callconv(.c) usize {
    asked += 1;
    asked_certs = n;
    @memset(&asked_for, 0);
    const text = std.mem.span(host);
    @memcpy(asked_for[0..text.len], text);
    std.debug.assert(named.len <= out_cap);
    @memcpy(out[0..named.len], named);
    return named.len;
}

test "in a handshake, a root the system names is one more root to check against, and never the answer itself" {
    var a = try Authorities.make();
    defer a.deinit();
    asked = 0;
    // The file is enough, or is all there is: nothing is asked.
    try testing.expectEqual(@as(c_long, 0), try handshake(&a, &a.other, "a.example", standIn));
    try testing.expect(try handshake(&a, &a.host, "a.example", null) != 0);
    try testing.expectEqual(@as(usize, 0), asked);

    // The system names the root the certificate leads to.
    named = a.host.cert;
    try testing.expectEqual(@as(c_long, 0), try handshake(&a, &a.host, "a.example", standIn));
    try testing.expectEqual(@as(usize, 1), asked);
    try testing.expectEqualStrings("a.example", std.mem.sliceTo(&asked_for, 0));
    try testing.expectEqual(@as(usize, 2), asked_certs);

    // The right root does not make up for the wrong name.
    try testing.expectEqualStrings("certificate-for-another-name", whyOf(try handshake(&a, &a.host, "b.example", standIn)));
    // Nor does a root the certificate does not lead to, no root, or bytes that are no certificate.
    for ([_][]const u8{ a.other.cert, "", "not a certificate" }) |answer| {
        named = answer;
        try testing.expectEqualStrings("certificate-from-an-unknown-authority", whyOf(try handshake(&a, &a.host, "a.example", standIn)));
    }
}

test "on a Mac, an authority macOS does not know is refused, and a file of roots somebody chose is all there is" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    var a = try Authorities.make();
    defer a.deinit();
    var err: [200]u8 = undefined;

    const mac = proto.host_trust.clientCtx("/etc/ssl/cert.pem", &err) orelse return error.TestUnexpectedResult;
    defer tls.stls_ctx_free(mac);
    const key = try proto.mint.KeyPair.generateDeterministic(@splat(3));
    const leaf = try proto.mint.leafCertificate(testing.allocator, &a.host, key.public_key, "a.example", @splat(4), a.now, 10);
    defer testing.allocator.free(leaf);
    const certs = [_][*]const u8{ leaf.ptr, a.host.cert.ptr };
    const lens = [_]usize{ leaf.len, a.host.cert.len };
    try testing.expect(tls.stls_check_chain(mac, "a.example", a.now, &certs, &lens, 2) != 0);

    const chosen = proto.host_trust.clientCtx(a.file, &err) orelse return error.TestUnexpectedResult;
    defer tls.stls_ctx_free(chosen);
    var chain = try Chain.read(example_com);
    defer chain.arena.deinit();
    try testing.expect(chain.check(chosen, "example.com", example_com_at) != 0);
}

fn whyOf(verify: c_long) []const u8 {
    var f: tls.Fail = std.mem.zeroes(tls.Fail);
    f.verify = verify;
    return tls.whyHostSide(&f);
}
