//! OpenSSH user certificate authority (`server-ssh-certificate-authority`): pure-Zig signing and
//! verification of `ssh-ed25519-cert-v01@openssh.com` user certificates per OpenSSH
//! `PROTOCOL.certkeys`.
//!
//! A server holds one Ed25519 user CA keypair under `{data}/base/user_ca` (`0o600`) and
//! `{data}/base/user_ca.pub`, created once under `prep.lock` and never overwritten. Its public key
//! is baked into the server's base image as `TrustedUserCAKeys /etc/ssh/ravine_user_ca.pub`.
//! When any Mac adds or syncs the server over SSH, the server signs that Mac's `id_ed25519.pub`
//! into a user certificate for principal `ravine`, with no expiry (so guest clocks cannot break
//! login) and extensions restricted strictly to `permit-port-forwarding` and `permit-pty`
//! (stripping agent forwarding, X11 forwarding and user-rc).

const std = @import("std");
const io = @import("io");
const clients = @import("clients.zig");
const hostkey = @import("hostkey.zig");
const keygen = @import("keygen.zig");
const wire = @import("wire.zig");

const sys = io.sys;
const Ed25519 = std.crypto.sign.Ed25519;
const putU32 = wire.putU32;
const putU64 = wire.putU64;
const putString = wire.putString;
const Reader = wire.Reader;

pub const ca_private_name = "user_ca";
pub const ca_public_name = "user_ca.pub";
pub const ca_comment = "ravine-user-ca";

pub const cert_type_name = "ssh-ed25519-cert-v01@openssh.com";
pub const ssh_cert_type_user: u32 = 1;
pub const client_key_id = "ravine-client";
pub const client_principal = "ravine";
pub const ext_port_forwarding = "permit-port-forwarding";
pub const ext_pty = "permit-pty";

pub const cert_line_max = 4096;
const ca_file_max = 16 * 1024;
const nonce_len = 32;
const min_nonce_len = 16;
const max_nonce_len = 128;
const key_id_max = 256;
const key_type = "ssh-ed25519";

/// Exact packed byte size of `valid principals` containing `"ravine"`.
const principals_payload_len = 4 + client_principal.len;
/// Exact packed byte size of `extensions` containing `permit-port-forwarding` then `permit-pty`.
const extensions_payload_len = (4 + ext_port_forwarding.len + 4) + (4 + ext_pty.len + 4);
/// Exact byte size of an `ssh-ed25519` public key blob (`string("ssh-ed25519") || string(pk32)`).
const sig_key_payload_len = hostkey.key_len;
/// Exact byte size of an `ssh-ed25519` signature blob (`string("ssh-ed25519") || string(sig64)`).
const sig_blob_payload_len = 4 + key_type.len + 4 + Ed25519.Signature.encoded_length;

/// Exact byte length of the to-be-signed prefix of a Ravine client certificate.
const tbs_len =
    (4 + cert_type_name.len) +
    (4 + nonce_len) +
    (4 + Ed25519.PublicKey.encoded_length) +
    8 + // serial
    4 + // cert type
    (4 + client_key_id.len) +
    (4 + principals_payload_len) +
    8 + // valid_after
    8 + // valid_before
    4 + // critical_options (empty)
    (4 + extensions_payload_len) +
    4 + // reserved (empty)
    (4 + sig_key_payload_len);

/// Exact total binary length of a signed Ravine client certificate blob.
const cert_blob_len = tbs_len + (4 + sig_blob_payload_len);

pub const Ca = struct {
    keypair: Ed25519.KeyPair,
    /// OpenSSH public key line (`ssh-ed25519 <base64> ravine-user-ca\n`), owned by `gpa`.
    public_line: []u8,

    pub fn deinit(self: *Ca, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, &self.keypair.secret_key.bytes);
        gpa.free(self.public_line);
    }
};

pub const CaError = error{
    /// Another operation (such as base-image preparation) holds `prep.lock`.
    Busy,
    /// Existing CA files are corrupt, mismatched, or missing one half: never overwritten.
    Damaged,
    /// Existing CA file is a symlink, not a regular file, another user's, or too permissive.
    Untrusted,
    /// The server has no CA, and a base image older than the CA: its computers trust none.
    ImageTrustsNone,
    EntropyFailed,
    ReadFailed,
    WriteFailed,
    NameTooLong,
    OutOfMemory,
};

/// What `ravine server sign-key` says of `ImageTrustsNone`, which the machine that asked reads
/// (`sync.zig`): its key is then let in instead, and what that is good for is said there.
pub const image_trusts_none = "the base image here is older than the key that signs others, so its computers trust no signing key: nothing was signed.";

pub const SignError = CaError || error{
    /// Subject public key line is not a valid `ssh-ed25519` public key.
    BadKey,
    SignFailed,
};

pub const VerifyError = error{
    BadCert,
    BadSubjectKey,
    BadCaKey,
    SubjectMismatch,
    CaMismatch,
    BadCertType,
    BadPrincipals,
    BadValidity,
    BadCriticalOptions,
    BadExtensions,
    BadSignature,
    OutOfMemory,
};

/// Loads `{data_dir}/base/user_ca` + `user_ca.pub` if already present, or creates them once under
/// `{data_dir}/base/prep.lock` (`ensureCaInBaseLocked`). Never overwrites a private key.
pub fn ensureCa(gpa: std.mem.Allocator, data_dir: []const u8) CaError!Ca {
    const trimmed = std.mem.trimEnd(u8, data_dir, "/");
    var data_buf: sys.PathBuf = undefined;
    const data_z = sys.pathZ(&data_buf, "{s}", .{trimmed}) catch return error.NameTooLong;
    var base_buf: sys.PathBuf = undefined;
    const base_z = sys.pathZ(&base_buf, "{s}/base", .{trimmed}) catch return error.NameTooLong;

    // Fast path without taking `prep.lock` when a valid CA pair already exists on disk.
    if (loadCaInBase(gpa, &sys.real, base_z)) |maybe_ca| {
        if (maybe_ca) |ca| return ca;
    } else |err| switch (err) {
        error.Untrusted => return error.Untrusted,
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong => return error.NameTooLong,
        // Looked at again under `prep.lock`: a creator may be between the two halves, or was stopped
        // there.
        error.Damaged, error.ReadFailed => {},
        error.Busy, error.ImageTrustsNone, error.EntropyFailed, error.WriteFailed => return err,
    }

    try makeBase(&sys.real, data_z, base_z);
    var lock = try clients.takeLock(base_z);
    defer lock.release();
    return ensureCaInBaseLocked(gpa, base_z);
}

/// Makes the folder the key is kept in, and the data directory when it is not there, each with its
/// entry on the disk: a stop would take a folder away with a key already given.
fn makeBase(ops: *const sys.Sys, data: [:0]const u8, base: [:0]const u8) CaError!void {
    try makeDir(ops, data, std.fs.path.dirname(data) orelse ".");
    try makeDir(ops, base, data);
}

/// Makes the directory `path` in `parent` when it is not there. One whose entry could not be flushed
/// is taken away again, so that the next call makes it anew: the system may have dropped the entry,
/// and no later flush would write it. The entry of one found is flushed too, for a call before this
/// one may have stopped before it did; a folder that has long been there refuses no key for that.
fn makeDir(ops: *const sys.Sys, path: [:0]const u8, parent: []const u8) CaError!void {
    var parent_buf: sys.PathBuf = undefined;
    const parent_z = sys.pathZ(&parent_buf, "{s}", .{parent}) catch return error.NameTooLong;
    if (ops.stat(path)) |_| {
        ops.flushDir(parent_z) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        return;
    } else |err| switch (err) {
        error.NotFound => {},
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    }
    try ops.mkdirPrivate(path);
    ops.flushDir(parent_z) catch |err| {
        ops.rmdir(path) catch |rmdir_err| switch (rmdir_err) {
            // The call already failed and says so.
            error.WriteFailed => {},
        };
        return err;
    };
}

/// Loads or creates `{base_dir}/user_ca` + `{base_dir}/user_ca.pub`. Caller MUST hold
/// `{base_dir}/prep.lock` (as `base_image.ensureReady` does).
///
/// A private key there is never overwritten by another. It is on the disk before the public half
/// is made from it, so a stop at any moment leaves none, the private half alone, or both. Found
/// alone it is written again, for the flush of its name may have failed, and then the public half.
///
/// Until a base image is there nothing trusts a public half: one that is alone, or not the private
/// half's, is replaced. Once one is there its computers trust that key, and it is `Damaged`. An
/// image with neither half beside it trusts none, and none is made: what it signed would let nobody
/// in, and say that it does.
pub fn ensureCaInBaseLocked(gpa: std.mem.Allocator, base_dir: []const u8) CaError!Ca {
    return ensureCaOn(gpa, &sys.real, base_dir);
}

/// `ensureCaInBaseLocked`, on the machine `ops`.
fn ensureCaOn(gpa: std.mem.Allocator, ops: *const sys.Sys, base_dir: []const u8) CaError!Ca {
    const trimmed = std.mem.trimEnd(u8, base_dir, "/");
    var dir_buf: sys.PathBuf = undefined;
    const dir_z = sys.pathZ(&dir_buf, "{s}", .{trimmed}) catch return error.NameTooLong;

    if (loadCaInBase(gpa, ops, dir_z)) |maybe_ca| {
        if (maybe_ca) |ca| return ca;
    } else |err| switch (err) {
        // Halves that do not go together: which of them is there says what can be done.
        error.Damaged => {},
        error.Busy, error.Untrusted, error.ImageTrustsNone, error.EntropyFailed, error.ReadFailed, error.WriteFailed, error.NameTooLong, error.OutOfMemory => return err,
    }

    const private = try readCaFile(gpa, ops, dir_z, ca_private_name, true);
    defer if (private) |p| {
        std.crypto.secureZero(u8, p);
        gpa.free(p);
    };
    const public = try fileThere(ops, dir_z, ca_public_name);
    if ((public or private == null) and try imageThere(ops, dir_z)) return if (public) error.Damaged else error.ImageTrustsNone;

    var gen = if (private) |pem| blk: {
        var kp = keygen.parsePrivateKey(gpa, pem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidKey => return error.Damaged,
        };
        defer std.crypto.secureZero(u8, &kp.secret_key.bytes);
        var seed = kp.secret_key.seed();
        defer std.crypto.secureZero(u8, &seed);
        break :blk keygen.generateFromSeed(gpa, seed, 1, ca_comment);
    } else keygen.generate(gpa, ca_comment);
    const made = if (gen) |*g| g else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EntropyFailed, error.IdentityElement => return error.EntropyFailed,
    };
    defer made.deinit(gpa);
    const pem = private orelse made.private_pem;
    var kp = keygen.parsePrivateKey(gpa, pem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidKey => return error.EntropyFailed,
    };
    errdefer std.crypto.secureZero(u8, &kp.secret_key.bytes);
    const public_line = try gpa.dupe(u8, made.public_line);
    errdefer gpa.free(public_line);

    try ops.writeFileAtomic(dir_z, ca_private_name, pem);
    ops.writeFileAtomic(dir_z, ca_public_name, public_line) catch |err| {
        // Its name may be there and not on the disk: the next call would take the two halves as
        // they are, and put in an image a key a stop then takes away.
        var path_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir_z, ca_public_name }) catch return err;
        ops.unlink(path) catch |unlink_err| switch (unlink_err) {
            // The call already failed and says so.
            error.WriteFailed => {},
        };
        return err;
    };
    return .{ .keypair = kp, .public_line = public_line };
}

/// Whether anything stands at `name` in `dir`.
fn fileThere(ops: *const sys.Sys, dir: [:0]const u8, name: []const u8) CaError!bool {
    return try infoOf(ops, dir, name) != null;
}

/// Whether a base image is there: its computers trust the public half that was there when it was
/// made (`drivers/base_image.zig`).
fn imageThere(ops: *const sys.Sys, dir: [:0]const u8) CaError!bool {
    const info = try infoOf(ops, dir, "disk.raw") orelse return false;
    return info.kind != .file or info.size > 0;
}

fn infoOf(ops: *const sys.Sys, dir: [:0]const u8, name: []const u8) CaError!?sys.Info {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, name }) catch return error.NameTooLong;
    return ops.stat(path) catch |err| switch (err) {
        error.NotFound => null,
        error.NameTooLong => error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => error.ReadFailed,
    };
}

/// Signs `subject_pubkey_line` using the server's user CA under `{data_dir}/base/`, creating the
/// CA first if it does not yet exist. Returns the OpenSSH certificate line
/// `ssh-ed25519-cert-v01@openssh.com <base64> ravine-client\n`, owned by `gpa`.
pub fn signUserKey(gpa: std.mem.Allocator, data_dir: []const u8, subject_pubkey_line: []const u8) SignError![]u8 {
    const subject_pk = parseValidEd25519Public(subject_pubkey_line) catch return error.BadKey;
    var ca = try ensureCa(gpa, data_dir);
    defer ca.deinit(gpa);

    var nonce: [nonce_len]u8 = undefined;
    sys.randomBytes(&nonce) catch return error.EntropyFailed;
    var serial_bytes: [8]u8 = undefined;
    sys.randomBytes(&serial_bytes) catch return error.EntropyFailed;
    const serial = std.mem.readInt(u64, &serial_bytes, .big);

    return signWithKeyPair(gpa, ca.keypair, subject_pk, nonce, serial) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SignFailed => error.SignFailed,
    };
}

/// Deterministic signing helper for tests and callers that already hold the CA `Ed25519.KeyPair`.
pub fn signUserKeyDeterministic(
    gpa: std.mem.Allocator,
    ca_keypair: Ed25519.KeyPair,
    subject_pubkey_line: []const u8,
    nonce: [nonce_len]u8,
    serial: u64,
) error{ BadKey, SignFailed, OutOfMemory }![]u8 {
    const subject_pk = parseValidEd25519Public(subject_pubkey_line) catch return error.BadKey;
    return signWithKeyPair(gpa, ca_keypair, subject_pk, nonce, serial);
}

fn signWithKeyPair(
    gpa: std.mem.Allocator,
    ca_keypair: Ed25519.KeyPair,
    subject_pk: Ed25519.PublicKey,
    nonce: [nonce_len]u8,
    serial: u64,
) error{ SignFailed, OutOfMemory }![]u8 {
    var blob: [cert_blob_len]u8 = undefined;
    var pos: usize = 0;

    pos = putString(&blob, pos, cert_type_name);
    pos = putString(&blob, pos, &nonce);
    pos = putString(&blob, pos, &subject_pk.bytes);
    pos = putU64(&blob, pos, serial);
    pos = putU32(&blob, pos, ssh_cert_type_user);
    pos = putString(&blob, pos, client_key_id);

    // Valid principals: string(string("ravine")).
    var principals_buf: [principals_payload_len]u8 = undefined;
    _ = putString(&principals_buf, 0, client_principal);
    pos = putString(&blob, pos, &principals_buf);

    // Valid forever: 0 .. maxInt(u64) so guest clock skew cannot break login.
    pos = putU64(&blob, pos, 0);
    pos = putU64(&blob, pos, std.math.maxInt(u64));

    // Critical options: empty.
    pos = putString(&blob, pos, "");

    // Extensions: strictly lexically ordered `permit-port-forwarding`, `permit-pty`.
    var ext_buf: [extensions_payload_len]u8 = undefined;
    var ep: usize = 0;
    ep = putString(&ext_buf, ep, ext_port_forwarding);
    ep = putString(&ext_buf, ep, "");
    ep = putString(&ext_buf, ep, ext_pty);
    ep = putString(&ext_buf, ep, "");
    std.debug.assert(ep == extensions_payload_len);
    pos = putString(&blob, pos, &ext_buf);

    // Reserved: empty.
    pos = putString(&blob, pos, "");

    // Signature key: string(string("ssh-ed25519") || string(ca_pk32)).
    var sig_key_buf: [sig_key_payload_len]u8 = undefined;
    var skp: usize = 0;
    skp = putString(&sig_key_buf, skp, key_type);
    skp = putString(&sig_key_buf, skp, &ca_keypair.public_key.bytes);
    std.debug.assert(skp == sig_key_payload_len);
    pos = putString(&blob, pos, &sig_key_buf);
    std.debug.assert(pos == tbs_len);

    // Ed25519 signature over every preceding byte.
    const sig = ca_keypair.sign(blob[0..tbs_len], null) catch return error.SignFailed;
    const sig_bytes = sig.toBytes();

    var sig_blob_buf: [sig_blob_payload_len]u8 = undefined;
    var sbp: usize = 0;
    sbp = putString(&sig_blob_buf, sbp, key_type);
    sbp = putString(&sig_blob_buf, sbp, &sig_bytes);
    std.debug.assert(sbp == sig_blob_payload_len);
    pos = putString(&blob, pos, &sig_blob_buf);
    std.debug.assert(pos == cert_blob_len);

    const b64_len = std.base64.standard.Encoder.calcSize(blob.len);
    const total_len = cert_type_name.len + 1 + b64_len + 1 + client_key_id.len + 1;
    const out = try gpa.alloc(u8, total_len);
    var w: usize = 0;
    @memcpy(out[w..][0..cert_type_name.len], cert_type_name);
    w += cert_type_name.len;
    out[w] = ' ';
    w += 1;
    _ = std.base64.standard.Encoder.encode(out[w..][0..b64_len], &blob);
    w += b64_len;
    out[w] = ' ';
    w += 1;
    @memcpy(out[w..][0..client_key_id.len], client_key_id);
    w += client_key_id.len;
    out[w] = '\n';
    w += 1;
    std.debug.assert(w == total_len);
    return out;
}

/// Strictly verifies an OpenSSH user certificate line returned by a server:
/// - single-line `ssh-ed25519-cert-v01@openssh.com <base64> [comment]`
/// - `type == SSH_CERT_TYPE_USER` (1)
/// - `subject public key` matches `expected_subject_pubkey_line`
/// - `valid principals` is strictly `["ravine"]`
/// - `valid_after == 0` and `valid_before == maxInt(u64)`
/// - `critical options` is empty and `reserved` is empty
/// - `extensions` is strictly `{permit-port-forwarding, permit-pty}` in lexical order
/// - `signature key` matches `expected_ca_pubkey_line` (when provided)
/// - Ed25519 signature verifies strictly over all preceding bytes
pub fn verifyClientCert(
    gpa: std.mem.Allocator,
    cert_line: []const u8,
    expected_subject_pubkey_line: []const u8,
    expected_ca_pubkey_line: ?[]const u8,
) VerifyError!void {
    const expected_subject = parseValidEd25519Public(expected_subject_pubkey_line) catch return error.BadSubjectKey;
    const expected_ca: ?Ed25519.PublicKey = if (expected_ca_pubkey_line) |ca_line|
        parseValidEd25519Public(ca_line) catch return error.BadCaKey
    else
        null;

    const line = trimSingleLineEnd(cert_line);
    if (line.len == 0 or line.len > cert_line_max) return error.BadCert;
    for (line) |ch| {
        if (ch < 0x20 or ch > 0x7e) return error.BadCert;
    }

    var parts = std.mem.splitScalar(u8, line, ' ');
    const kind = parts.next() orelse return error.BadCert;
    const b64 = parts.next() orelse return error.BadCert;
    if (!std.mem.eql(u8, kind, cert_type_name)) return error.BadCert;
    if (b64.len == 0) return error.BadCert;

    const dec = std.base64.standard.Decoder;
    const blob_len = dec.calcSizeForSlice(b64) catch return error.BadCert;
    if (blob_len < 64 or blob_len > cert_line_max) return error.BadCert;
    const blob = try gpa.alloc(u8, blob_len);
    defer gpa.free(blob);
    dec.decode(blob, b64) catch return error.BadCert;

    var r: Reader = .{ .bytes = blob };
    const wire_type = r.readString() catch return error.BadCert;
    if (!std.mem.eql(u8, wire_type, cert_type_name)) return error.BadCert;

    const nonce = r.readString() catch return error.BadCert;
    if (nonce.len < min_nonce_len or nonce.len > max_nonce_len) return error.BadCert;

    const subject_bytes = r.readString() catch return error.BadCert;
    if (subject_bytes.len != Ed25519.PublicKey.encoded_length) return error.BadCert;
    if (!std.mem.eql(u8, subject_bytes, &expected_subject.bytes)) return error.SubjectMismatch;

    _ = r.readU64() catch return error.BadCert; // serial

    const cert_type = r.readU32() catch return error.BadCert;
    if (cert_type != ssh_cert_type_user) return error.BadCertType;

    const key_id = r.readString() catch return error.BadCert;
    if (key_id.len > key_id_max) return error.BadCert;
    for (key_id) |ch| {
        if (ch < 0x20 or ch > 0x7e) return error.BadCert;
    }

    // Valid principals: strictly single principal `"ravine"`.
    const principals = r.readString() catch return error.BadCert;
    var pr: Reader = .{ .bytes = principals };
    const p0 = pr.readString() catch return error.BadPrincipals;
    if (!std.mem.eql(u8, p0, client_principal)) return error.BadPrincipals;
    if (pr.remaining().len != 0) return error.BadPrincipals;

    const valid_after = r.readU64() catch return error.BadCert;
    const valid_before = r.readU64() catch return error.BadCert;
    if (valid_after != 0 or valid_before != std.math.maxInt(u64)) return error.BadValidity;

    const critical = r.readString() catch return error.BadCert;
    if (critical.len != 0) return error.BadCriticalOptions;

    // Extensions: strictly `{permit-port-forwarding, permit-pty}` in lexical order, empty values.
    const extensions = r.readString() catch return error.BadCert;
    var er: Reader = .{ .bytes = extensions };
    const ext1_name = er.readString() catch return error.BadExtensions;
    const ext1_val = er.readString() catch return error.BadExtensions;
    const ext2_name = er.readString() catch return error.BadExtensions;
    const ext2_val = er.readString() catch return error.BadExtensions;
    if (er.remaining().len != 0) return error.BadExtensions;
    if (!std.mem.eql(u8, ext1_name, ext_port_forwarding) or ext1_val.len != 0) return error.BadExtensions;
    if (!std.mem.eql(u8, ext2_name, ext_pty) or ext2_val.len != 0) return error.BadExtensions;

    const reserved = r.readString() catch return error.BadCert;
    if (reserved.len != 0) return error.BadCert;

    // Signature key: `string("ssh-ed25519") || string(ca_pk32)`.
    const sig_key_bytes = r.readString() catch return error.BadCert;
    var skr: Reader = .{ .bytes = sig_key_bytes };
    const sig_key_type = skr.readString() catch return error.BadCert;
    const ca_pk_slice = skr.readString() catch return error.BadCert;
    if (skr.remaining().len != 0) return error.BadCert;
    if (!std.mem.eql(u8, sig_key_type, key_type)) return error.BadCert;
    if (ca_pk_slice.len != Ed25519.PublicKey.encoded_length) return error.BadCert;
    if (expected_ca) |want_ca| {
        if (!std.mem.eql(u8, ca_pk_slice, &want_ca.bytes)) return error.CaMismatch;
    }
    const ca_pk = Ed25519.PublicKey.fromBytes(ca_pk_slice[0..Ed25519.PublicKey.encoded_length].*) catch return error.BadCert;

    const signed_end = r.pos;

    // Signature: `string("ssh-ed25519") || string(sig64)`, and nothing after it.
    const sig_blob = r.readString() catch return error.BadCert;
    if (r.remaining().len != 0) return error.BadCert;
    var sr: Reader = .{ .bytes = sig_blob };
    const sig_alg = sr.readString() catch return error.BadSignature;
    const sig_raw = sr.readString() catch return error.BadSignature;
    if (sr.remaining().len != 0) return error.BadSignature;
    if (!std.mem.eql(u8, sig_alg, key_type)) return error.BadSignature;
    if (sig_raw.len != Ed25519.Signature.encoded_length) return error.BadSignature;

    const sig = Ed25519.Signature.fromBytes(sig_raw[0..Ed25519.Signature.encoded_length].*);
    sig.verifyStrict(blob[0..signed_end], ca_pk) catch return error.BadSignature;
}

// ---------------------------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------------------------

fn trimSingleLineEnd(text: []const u8) []const u8 {
    var out = text;
    if (std.mem.endsWith(u8, out, "\n")) out = out[0 .. out.len - 1];
    if (std.mem.endsWith(u8, out, "\r")) out = out[0 .. out.len - 1];
    return out;
}

fn parseValidEd25519Public(line: []const u8) error{InvalidKey}!Ed25519.PublicKey {
    const pk = try keygen.parsePublicKey(line);
    const pt = Ed25519.Curve.fromBytes(pk.bytes) catch return error.InvalidKey;
    pt.rejectIdentity() catch return error.InvalidKey;
    return pk;
}

/// Loads `{base_dir}/user_ca` + `{base_dir}/user_ca.pub`. Returns null ONLY when neither file
/// exists. Returns `error.Damaged` if one half is missing, corrupt, or mismatched, and
/// `error.Untrusted` if either file is a symlink, not a regular file, another user's, or has
/// unsafe permissions (`0o077` on private key, `0o022` on public key).
fn loadCaInBase(gpa: std.mem.Allocator, ops: *const sys.Sys, base_dir: [:0]const u8) CaError!?Ca {
    const priv_opt = try readCaFile(gpa, ops, base_dir, ca_private_name, true);
    var priv_wiped = false;
    defer if (priv_opt) |priv| {
        if (!priv_wiped) std.crypto.secureZero(u8, priv);
        gpa.free(priv);
    };

    const pub_opt = try readCaFile(gpa, ops, base_dir, ca_public_name, false);
    var pub_owned = true;
    defer if (pub_owned) {
        if (pub_opt) |pub_bytes| gpa.free(pub_bytes);
    };

    if (priv_opt == null and pub_opt == null) return null;
    const priv_bytes = priv_opt orelse return error.Damaged;
    const pub_bytes = pub_opt orelse return error.Damaged;

    var kp = keygen.parsePrivateKey(gpa, priv_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidKey => return error.Damaged,
    };
    std.crypto.secureZero(u8, priv_bytes);
    priv_wiped = true;
    errdefer std.crypto.secureZero(u8, &kp.secret_key.bytes);

    const pub_pk = parseValidEd25519Public(pub_bytes) catch return error.Damaged;
    if (!std.mem.eql(u8, &kp.public_key.bytes, &pub_pk.bytes)) return error.Damaged;

    // Ensure the stored public line is a clean single line ending in `\n`.
    const trimmed_pub = trimSingleLineEnd(pub_bytes);
    if (trimmed_pub.len + 1 == pub_bytes.len and pub_bytes[pub_bytes.len - 1] == '\n') {
        pub_owned = false;
        return .{ .keypair = kp, .public_line = pub_bytes };
    }
    const normalized = try std.mem.concat(gpa, u8, &.{ trimmed_pub, "\n" });
    return .{ .keypair = kp, .public_line = normalized };
}

/// The bytes of the file `name`, null when none is there. As `sys.readTrustedFile`: a regular file
/// of this user's that no one else can write, nor read when it is `private`, and never through a
/// link.
fn readCaFile(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, name: []const u8, private: bool) CaError!?[]u8 {
    const there = try infoOf(ops, dir, name) orelse return null;
    if (there.kind != .file) return error.Untrusted;
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, name }) catch return error.NameTooLong;
    const fd = ops.open(path, .read) catch |err| switch (err) {
        error.NotFound => return null,
        error.NameTooLong => return error.NameTooLong,
        error.OpenFailed, error.AlreadyExists, error.AccessDenied => return error.ReadFailed,
    };
    defer ops.close(fd);
    const info = ops.fstat(fd) catch return error.ReadFailed;
    if (info.kind != .file or info.uid != ops.geteuid()) return error.Untrusted;
    if (info.mode & @as(u32, if (private) 0o077 else 0o022) != 0) return error.Untrusted;
    if (info.size == 0 or info.size > ca_file_max) return error.Damaged;
    const bytes = try gpa.alloc(u8, @intCast(info.size));
    errdefer {
        if (private) std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }
    const n = ops.readFull(fd, bytes) catch return error.ReadFailed;
    if (n != bytes.len) return error.ReadFailed;
    return bytes;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const testdir = @import("io").testdir;

/// Builds a custom certificate line for negative verification tests (wrong type, principals,
/// expiry, critical options, or forbidden extensions).
fn buildCustomCert(
    gpa: std.mem.Allocator,
    ca_kp: Ed25519.KeyPair,
    subject_pk: Ed25519.PublicKey,
    opts: struct {
        cert_type: u32 = ssh_cert_type_user,
        principals: []const []const u8 = &.{client_principal},
        valid_after: u64 = 0,
        valid_before: u64 = std.math.maxInt(u64),
        critical: []const [2][]const u8 = &.{},
        extensions: []const [2][]const u8 = &.{
            .{ ext_port_forwarding, "" },
            .{ ext_pty, "" },
        },
        reserved: []const u8 = "",
    },
) ![]u8 {
    var blob: std.ArrayList(u8) = .empty;
    defer blob.deinit(gpa);

    try appendStr(gpa, &blob, cert_type_name);
    const nonce: [nonce_len]u8 = @splat(0x55);
    try appendStr(gpa, &blob, &nonce);
    try appendStr(gpa, &blob, &subject_pk.bytes);
    try appendU64(gpa, &blob, 42);
    try appendU32(gpa, &blob, opts.cert_type);
    try appendStr(gpa, &blob, client_key_id);

    var pbuf: std.ArrayList(u8) = .empty;
    defer pbuf.deinit(gpa);
    for (opts.principals) |p| try appendStr(gpa, &pbuf, p);
    try appendStr(gpa, &blob, pbuf.items);

    try appendU64(gpa, &blob, opts.valid_after);
    try appendU64(gpa, &blob, opts.valid_before);

    var cbuf: std.ArrayList(u8) = .empty;
    defer cbuf.deinit(gpa);
    for (opts.critical) |kv| {
        try appendStr(gpa, &cbuf, kv[0]);
        try appendStr(gpa, &cbuf, kv[1]);
    }
    try appendStr(gpa, &blob, cbuf.items);

    var ebuf: std.ArrayList(u8) = .empty;
    defer ebuf.deinit(gpa);
    for (opts.extensions) |kv| {
        try appendStr(gpa, &ebuf, kv[0]);
        try appendStr(gpa, &ebuf, kv[1]);
    }
    try appendStr(gpa, &blob, ebuf.items);

    try appendStr(gpa, &blob, opts.reserved);

    var skbuf: [sig_key_payload_len]u8 = undefined;
    var skp: usize = 0;
    skp = putString(&skbuf, skp, key_type);
    skp = putString(&skbuf, skp, &ca_kp.public_key.bytes);
    try appendStr(gpa, &blob, &skbuf);

    const sig = try ca_kp.sign(blob.items, null);
    const sig_bytes = sig.toBytes();
    var sbuf: [sig_blob_payload_len]u8 = undefined;
    var sp: usize = 0;
    sp = putString(&sbuf, sp, key_type);
    sp = putString(&sbuf, sp, &sig_bytes);
    try appendStr(gpa, &blob, &sbuf);

    const b64_len = std.base64.standard.Encoder.calcSize(blob.items.len);
    const b64 = try gpa.alloc(u8, b64_len);
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, blob.items);
    return std.fmt.allocPrint(gpa, "{s} {s} {s}\n", .{ cert_type_name, b64, client_key_id });
}

fn appendU32(gpa: std.mem.Allocator, list: *std.ArrayList(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    try list.appendSlice(gpa, &b);
}

fn appendU64(gpa: std.mem.Allocator, list: *std.ArrayList(u8), v: u64) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .big);
    try list.appendSlice(gpa, &b);
}

fn appendStr(gpa: std.mem.Allocator, list: *std.ArrayList(u8), s: []const u8) !void {
    try appendU32(gpa, list, @intCast(s.len));
    try list.appendSlice(gpa, s);
}

fn writeRawFile(path: [:0]const u8, bytes: []const u8, mode: u32) !void {
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
    try sys.chmod(path, @intCast(mode));
}

test "ensureCa creates CA once with strict permissions, reuses it, and refuses corrupt or untrusted state" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});

    var first = try ensureCa(gpa, data);
    defer first.deinit(gpa);
    try testing.expect(std.mem.startsWith(u8, first.public_line, "ssh-ed25519 "));
    try testing.expect(std.mem.endsWith(u8, first.public_line, " " ++ ca_comment ++ "\n"));

    var priv_buf: sys.PathBuf = undefined;
    const priv_path = try sys.pathZ(&priv_buf, "{s}/base/{s}", .{ data, ca_private_name });
    var pub_buf: sys.PathBuf = undefined;
    const pub_path = try sys.pathZ(&pub_buf, "{s}/base/{s}", .{ data, ca_public_name });
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(priv_path)).mode & 0o777);
    const priv_before = try sys.readFileAlloc(gpa, priv_path, ca_file_max);
    defer gpa.free(priv_before);

    // Second call returns the exact same CA without modifying disk.
    var second = try ensureCa(gpa, data);
    defer second.deinit(gpa);
    try testing.expectEqualSlices(u8, &first.keypair.public_key.bytes, &second.keypair.public_key.bytes);
    try testing.expectEqualStrings(first.public_line, second.public_line);

    // Group/world-readable or writable private key is Untrusted.
    try sys.chmod(priv_path, 0o644);
    try testing.expectError(error.Untrusted, ensureCa(gpa, data));
    try sys.chmod(priv_path, 0o620);
    try testing.expectError(error.Untrusted, ensureCa(gpa, data));
    try sys.chmod(priv_path, 0o600);

    // Group/world-writable public key is Untrusted.
    try sys.chmod(pub_path, 0o664);
    try testing.expectError(error.Untrusted, ensureCa(gpa, data));
    try sys.chmod(pub_path, 0o600);

    // A public half that is not there is made again from the private one, which stays as it was.
    try sys.unlink(pub_path);
    var third = try ensureCa(gpa, data);
    defer third.deinit(gpa);
    try testing.expectEqualStrings(first.public_line, third.public_line);
    const priv_after = try sys.readFileAlloc(gpa, priv_path, ca_file_max);
    defer gpa.free(priv_after);
    try testing.expectEqualStrings(priv_before, priv_after);
    const pub_after = try sys.readFileAlloc(gpa, pub_path, ca_file_max);
    defer gpa.free(pub_after);
    try testing.expectEqualStrings(first.public_line, pub_after);

    // From here on there is a base image, whose computers trust a public half.
    var image_buf: sys.PathBuf = undefined;
    try writeRawFile(try sys.pathZ(&image_buf, "{s}/base/disk.raw", .{data}), "image", 0o600);
    try sys.unlink(pub_path);

    // Mismatched public key is Damaged.
    var other = try keygen.generateFromSeed(gpa, @splat(0x77), 2, ca_comment);
    defer other.deinit(gpa);
    try writeRawFile(pub_path, other.public_line, 0o600);
    try testing.expectError(error.Damaged, ensureCa(gpa, data));

    // Symlinked private key is Untrusted.
    var target_buf: sys.PathBuf = undefined;
    const target = try sys.pathZ(&target_buf, "{s}/real_ca", .{td.path()});
    try writeRawFile(target, priv_before, 0o600);
    try sys.unlink(priv_path);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target.ptr, priv_path.ptr));
    try testing.expectError(error.Untrusted, ensureCa(gpa, data));
    try sys.unlink(priv_path);

    // Missing private half with public half present is Damaged.
    try testing.expectError(error.Damaged, ensureCa(gpa, data));

    // Corrupt private key is Damaged.
    try writeRawFile(priv_path, "not an openssh key\n", 0o600);
    try testing.expectError(error.Damaged, ensureCa(gpa, data));
}

test "ensureCa respects prep.lock when creating a CA and reads an existing CA without blocking" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});
    try sys.mkdirPrivate(data);
    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{data});
    try sys.mkdirPrivate(base);

    var lock_buf: sys.PathBuf = undefined;
    const lock_path = try sys.pathZ(&lock_buf, "{s}/{s}", .{ base, clients.lock_name });
    const held = try sys.open(lock_path, .read_write_create);
    try sys.lockExclusive(held);
    try testing.expectError(error.Busy, ensureCa(gpa, data));

    // Caller holding prep.lock can create via ensureCaInBaseLocked.
    var created = try ensureCaInBaseLocked(gpa, base);
    defer created.deinit(gpa);
    // While prep.lock is still held, ensureCa reads the already-published CA cleanly.
    var read_while_locked = try ensureCa(gpa, data);
    defer read_while_locked.deinit(gpa);
    try testing.expectEqualStrings(created.public_line, read_while_locked.public_line);
    sys.close(held);
}

test "signUserKey produces a valid certificate accepted by verifyClientCert and real ssh-keygen -L" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});

    var subject = try keygen.generateFromSeed(gpa, @splat(0x11), 9, "mac-b");
    defer subject.deinit(gpa);

    const cert_line = try signUserKey(gpa, data, subject.public_line);
    defer gpa.free(cert_line);
    try testing.expect(std.mem.startsWith(u8, cert_line, cert_type_name ++ " "));
    try testing.expect(std.mem.endsWith(u8, cert_line, " " ++ client_key_id ++ "\n"));

    var ca = try ensureCa(gpa, data);
    defer ca.deinit(gpa);

    // Self-consistent verification and CA-pinned verification both succeed.
    try verifyClientCert(gpa, cert_line, subject.public_line, null);
    try verifyClientCert(gpa, cert_line, subject.public_line, ca.public_line);

    // Verify with real `/usr/bin/ssh-keygen -L -f <tmpcert>` when available.
    const keygen_path: [:0]const u8 = "/usr/bin/ssh-keygen";
    if (sys.stat(keygen_path)) |_| {
        try sys.writeFileAtomic(td.path(), "client-cert.pub", cert_line);
        var cert_path_buf: sys.PathBuf = undefined;
        const cert_path = try sys.pathZ(&cert_path_buf, "{s}/client-cert.pub", .{td.path()});

        var out_buf: [4096]u8 = undefined;
        const out = try testdir.outputOf(&out_buf, &.{ keygen_path, "-L", "-f", cert_path });
        try testing.expect(std.mem.indexOf(u8, out, "Type: ssh-ed25519-cert-v01@openssh.com user certificate") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Key ID: \"ravine-client\"") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Valid: forever") != null);
        try testing.expect(std.mem.indexOf(u8, out, "\n                ravine\n") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Critical Options: (none)") != null);
        try testing.expect(std.mem.indexOf(u8, out, "permit-port-forwarding") != null);
        try testing.expect(std.mem.indexOf(u8, out, "permit-pty") != null);
        try testing.expect(std.mem.indexOf(u8, out, "permit-agent-forwarding") == null);
        try testing.expect(std.mem.indexOf(u8, out, "permit-X11-forwarding") == null);
        try testing.expect(std.mem.indexOf(u8, out, "permit-user-rc") == null);
    } else |_| {}
}

test "verifyClientCert rejects tampered signatures, wrong subject, wrong CA, wrong validity, wrong principals, critical options, and unsafe extensions" {
    const gpa = testing.allocator;
    const ca_kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x21));
    const other_ca_kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x22));
    var other_ca_gen = try keygen.generateFromSeed(gpa, @splat(0x22), 1, ca_comment);
    defer other_ca_gen.deinit(gpa);

    var subject = try keygen.generateFromSeed(gpa, @splat(0x31), 1, "mac-a");
    defer subject.deinit(gpa);
    var other_subject = try keygen.generateFromSeed(gpa, @splat(0x32), 1, "mac-b");
    defer other_subject.deinit(gpa);
    const subject_pk = try keygen.parsePublicKey(subject.public_line);

    const good = try signUserKeyDeterministic(gpa, ca_kp, subject.public_line, @splat(0x44), 7);
    defer gpa.free(good);
    try verifyClientCert(gpa, good, subject.public_line, null);

    // Wrong subject key.
    try testing.expectError(error.SubjectMismatch, verifyClientCert(gpa, good, other_subject.public_line, null));
    // Wrong expected CA.
    try testing.expectError(error.CaMismatch, verifyClientCert(gpa, good, subject.public_line, other_ca_gen.public_line));
    // Bad subject key line.
    try testing.expectError(error.BadSubjectKey, verifyClientCert(gpa, good, "ssh-rsa AAAA\n", null));
    // Bad cert line shapes.
    try testing.expectError(error.BadCert, verifyClientCert(gpa, "", subject.public_line, null));
    try testing.expectError(error.BadCert, verifyClientCert(gpa, "ssh-ed25519 AAAA\n", subject.public_line, null));
    {
        const multi = try std.mem.concat(gpa, u8, &.{ good, "extra\n" });
        defer gpa.free(multi);
        try testing.expectError(error.BadCert, verifyClientCert(gpa, multi, subject.public_line, null));
    }

    // Flip one bit inside the signature bytes of a decoded valid cert.
    {
        var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, good, "\n"), ' ');
        _ = parts.next().?;
        const b64 = parts.next().?;
        var raw: [cert_blob_len]u8 = undefined;
        try std.base64.standard.Decoder.decode(&raw, b64);
        raw[raw.len - 1] ^= 0x01;
        var bad_b64: [std.base64.standard.Encoder.calcSize(cert_blob_len)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&bad_b64, &raw);
        const bad_sig_line = try std.fmt.allocPrint(gpa, "{s} {s} {s}\n", .{ cert_type_name, bad_b64, client_key_id });
        defer gpa.free(bad_sig_line);
        try testing.expectError(error.BadSignature, verifyClientCert(gpa, bad_sig_line, subject.public_line, null));
    }

    // Wrong cert type (host cert = 2).
    {
        const c = try buildCustomCert(gpa, ca_kp, subject_pk, .{ .cert_type = 2 });
        defer gpa.free(c);
        try testing.expectError(error.BadCertType, verifyClientCert(gpa, c, subject.public_line, null));
    }
    // Wrong principal / empty / multiple principals.
    for ([_][]const []const u8{
        &.{},
        &.{"root"},
        &.{ "ravine", "root" },
    }) |principals| {
        const c = try buildCustomCert(gpa, ca_kp, subject_pk, .{ .principals = principals });
        defer gpa.free(c);
        try testing.expectError(error.BadPrincipals, verifyClientCert(gpa, c, subject.public_line, null));
    }
    // Non-zero valid_after or finite valid_before.
    {
        const c1 = try buildCustomCert(gpa, ca_kp, subject_pk, .{ .valid_after = 1 });
        defer gpa.free(c1);
        try testing.expectError(error.BadValidity, verifyClientCert(gpa, c1, subject.public_line, null));
        const c2 = try buildCustomCert(gpa, ca_kp, subject_pk, .{ .valid_before = 1_900_000_000 });
        defer gpa.free(c2);
        try testing.expectError(error.BadValidity, verifyClientCert(gpa, c2, subject.public_line, null));
    }
    // Non-empty critical options (e.g. force-command).
    {
        const c = try buildCustomCert(gpa, ca_kp, subject_pk, .{ .critical = &.{.{ "force-command", "/bin/true" }} });
        defer gpa.free(c);
        try testing.expectError(error.BadCriticalOptions, verifyClientCert(gpa, c, subject.public_line, null));
    }
    // Unsafe or wrong extensions (agent forwarding, X11, user-rc, wrong order, extra, missing).
    for ([_][]const [2][]const u8{
        &.{},
        &.{.{ ext_pty, "" }},
        &.{ .{ ext_pty, "" }, .{ ext_port_forwarding, "" } },
        &.{ .{ "permit-agent-forwarding", "" }, .{ ext_port_forwarding, "" }, .{ ext_pty, "" } },
        &.{ .{ "permit-X11-forwarding", "" }, .{ ext_port_forwarding, "" }, .{ ext_pty, "" } },
        &.{ .{ ext_port_forwarding, "" }, .{ ext_pty, "" }, .{ "permit-user-rc", "" } },
        &.{ .{ ext_port_forwarding, "nonempty" }, .{ ext_pty, "" } },
    }) |exts| {
        const c = try buildCustomCert(gpa, ca_kp, subject_pk, .{ .extensions = exts });
        defer gpa.free(c);
        try testing.expectError(error.BadExtensions, verifyClientCert(gpa, c, subject.public_line, null));
    }
    // Non-empty reserved field.
    {
        const c = try buildCustomCert(gpa, ca_kp, subject_pk, .{ .reserved = "x" });
        defer gpa.free(c);
        try testing.expectError(error.BadCert, verifyClientCert(gpa, c, subject.public_line, null));
    }
    // Signed by another CA passes self-consistent check, fails CA-pinned check.
    {
        const c = try buildCustomCert(gpa, other_ca_kp, subject_pk, .{});
        defer gpa.free(c);
        try verifyClientCert(gpa, c, subject.public_line, other_ca_gen.public_line);
        var ca1_gen = try keygen.generateFromSeed(gpa, @splat(0x21), 1, ca_comment);
        defer ca1_gen.deinit(gpa);
        try testing.expectError(error.CaMismatch, verifyClientCert(gpa, c, subject.public_line, ca1_gen.public_line));
    }
}

test "a server is given one signing key, whatever call of making it fails or stops, and is refused none while no image trusts one" {
    const From = enum { no_folder, folder_not_flushed, nothing, public_alone, private_alone, both, two_keys, image_and_both, image_and_private, image_and_public, image_and_two_keys, image_alone };
    const Public = [Ed25519.PublicKey.encoded_length]u8;
    const dir = "/data/base";
    const effects = std.enums.values(io.sim_sys.Effect);
    const Case = struct {
        var struck: std.atomic.Value(u32) = .init(0);

        /// As `ensureCa`, but for the lock, which is the system's own.
        fn ask(gpa: std.mem.Allocator, ops: *const sys.Sys, base: [:0]const u8) CaError!Ca {
            if (loadCaInBase(gpa, ops, base)) |found| {
                if (found) |ca| return ca;
            } else |err| if (err != error.Damaged) return err;
            try makeBase(ops, "/data", base);
            return ensureCaOn(gpa, ops, base);
        }

        fn run(idx: usize, gpa: std.mem.Allocator, _: void) anyerror!void {
            const from = std.enums.values(From)[idx];
            var mine = try keygen.generateFromSeed(gpa, @splat(0x11), 1, ca_comment);
            defer mine.deinit(gpa);
            var other = try keygen.generateFromSeed(gpa, @splat(0x22), 1, ca_comment);
            defer other.deinit(gpa);
            for (effects) |effect| for (0..switch (effect) {
                .fail, .fail_partial, .fail_dropping => 2,
                // The fault is a stop already.
                .crash, .crash_after, .torn, .crash_partial, .crash_zero_fill, .crash_out_of_order => 1,
            }) |turn| {
                // The machine stops after the calls of one turn, or of the other.
                var at: u64 = 1;
                while (true) : (at += 1) {
                    var sim: io.sim_sys.SimSys = .init(gpa, .{ .seed = at });
                    defer sim.deinit();
                    const ops = sim.ops();
                    switch (from) {
                        .no_folder => {},
                        // As a call that stopped, and not the machine, leaves it.
                        .folder_not_flushed => for ([_][:0]const u8{ "/data", dir }) |path| try ops.mkdirPrivate(path),
                        else => sim.mkdirDurable(dir),
                    }
                    const private = switch (from) {
                        .private_alone, .both, .two_keys, .image_and_both, .image_and_private, .image_and_two_keys => true,
                        .no_folder, .folder_not_flushed, .nothing, .public_alone, .image_and_public, .image_alone => false,
                    };
                    const public: ?[]const u8 = switch (from) {
                        .both, .image_and_both, .public_alone, .image_and_public => mine.public_line,
                        .two_keys, .image_and_two_keys => other.public_line,
                        .no_folder, .folder_not_flushed, .nothing, .private_alone, .image_and_private, .image_alone => null,
                    };
                    const image = switch (from) {
                        .image_and_both, .image_and_private, .image_and_public, .image_and_two_keys, .image_alone => true,
                        .no_folder, .folder_not_flushed, .nothing, .public_alone, .private_alone, .both, .two_keys => false,
                    };
                    if (private) sim.writeDurable(dir ++ "/" ++ ca_private_name, mine.private_pem);
                    if (public) |line| sim.writeDurable(dir ++ "/" ++ ca_public_name, line);
                    if (image) sim.writeDurable(dir ++ "/disk.raw", "image");

                    sim.fault = .{ .at = at, .effect = effect };
                    // What an image trusts, or a private half says, is the key there is.
                    // The calls the first two take: a later one only loads what they left.
                    var two: u64 = 0;
                    var given: ?Public = if (private) (try parseValidEd25519Public(mine.public_line)).bytes else null;
                    // Calls one after another, one of them struck. The machine stops after some of them,
                    // whether they gave a key, which is then there still, or failed.
                    for (0..3) |call| {
                        if (call == 2) two = sim.calls;
                        const before = sim.struck;
                        if (ask(gpa, &ops, dir)) |made| {
                            var ca = made;
                            defer ca.deinit(gpa);
                            const key = ca.keypair.public_key.bytes;
                            if (given) |g| try testing.expectEqualSlices(u8, &g, &key);
                            given = key;
                            try testing.expectEqualSlices(u8, &key, &(try parseValidEd25519Public(ca.public_line)).bytes);
                            // The key goes in the first image, and the directory is flushed with it.
                            if (!image and call == 1) sim.writeDurable(dir ++ "/disk.raw", "image");
                        } else |err| switch (from) {
                            // Its computers trust a key whose private half is gone, or is not this one.
                            .image_and_public, .image_and_two_keys => try testing.expect(err == error.Damaged or (sim.struck and !before)),
                            // Its computers trust no key.
                            .image_alone => try testing.expect(err == error.ImageTrustsNone or (sim.struck and !before)),
                            else => try testing.expect(sim.struck and !before and (err == error.WriteFailed or err == error.ReadFailed)),
                        }
                        if (sim.crashed) sim.restart() else if (call % 2 == turn) {
                            sim.crashAs(@fromBackingInt(@as(u2, @intCast((at / 2) % 4))));
                            sim.restart();
                        }
                    }
                    const past_the_last = sim.fault != null or at > two;
                    sim.fault = null;
                    switch (from) {
                        .image_and_public, .image_and_two_keys => {
                            // Refused each time, and left as they were.
                            try testing.expectEqualStrings(public.?, sim.contents(dir ++ "/" ++ ca_public_name).?);
                            try testing.expectError(error.Damaged, ensureCaOn(gpa, &ops, dir));
                        },
                        .image_alone => {
                            try testing.expect(given == null and sim.contents(dir ++ "/" ++ ca_private_name) == null);
                            try testing.expectError(error.ImageTrustsNone, ensureCaOn(gpa, &ops, dir));
                        },
                        else => try testing.expect(given != null),
                    }
                    try sim.expectNoLeaks();
                    if (past_the_last) break;
                    _ = struck.fetchAdd(1, .monotonic);
                }
            };
        }
    };
    try testdir.runCasesParallel(std.enums.values(From).len, {}, Case.run);
    try testing.expect(Case.struck.load(.monotonic) > 500);
}
