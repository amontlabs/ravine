//! The keys that sign in to a machine's computers (`computer-reached-over-ssh`,
//! `multi-host-fleet`), kept beside its base image:
//!
//! ```
//! {data}/base/id_ed25519              this machine's own key, which never leaves it
//! {data}/base/id_ed25519.pub          its public half
//! {data}/base/authorized_clients.pub  the public keys of the other machines let in, one a line
//! ```
//!
//! A base image is prepared to sign in the machine's own key, and every computer is made from
//! it. A computer of another machine the user registered is reached with this machine's own key
//! too: only its public half is sent, and the other machine keeps it in `authorized_clients.pub`.
//! A base image prepared there signs in every key of that file beside the machine's own. An
//! image is prepared once, so one prepared before a key was let in does not sign that key in.
//!
//! A key is one `ssh-ed25519` public key, and is kept as `ssh-ed25519 <base64>` with no comment:
//! the line goes into the image's setup as it is, so nothing but those two words is taken from
//! what another machine sends.
//!
//! The machine's own pair is made once and never replaced: the image signs in the pair it was
//! prepared with. Making the pair, letting a key in and preparing the image each hold
//! `prep.lock` of the directory, so that an image is never prepared from half of a change.

const std = @import("std");
const io = @import("io");
const hostkey = @import("hostkey.zig");
const keygen = @import("keygen.zig");

const sys = io.sys;

pub const identity_name = "id_ed25519";
pub const public_name = "id_ed25519.pub";
pub const authorized_name = "authorized_clients.pub";
/// The lock of the directory, which the preparation of the base image holds while it runs.
pub const lock_name = "prep.lock";

pub const key_type = "ssh-ed25519";
/// The length of a key as it is kept: `ssh-ed25519 <base64>`.
pub const line_len = key_type.len + 1 + hostkey.b64_len;
/// The most keys of other machines one machine lets in.
pub const clients_max = 32;
/// The largest file read here.
const file_max = 64 * 1024;

const private_header = "-----BEGIN OPENSSH PRIVATE KEY-----\n";

/// Whether `key` is the base64 of one `ssh-ed25519` public key: its type and its 32 bytes.
pub fn validKey(key: []const u8) bool {
    if (key.len != hostkey.b64_len) return false;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(key) catch return false;
    if (size != hostkey.key_len) return false;
    var blob: hostkey.Key = undefined;
    decoder.decode(&blob, key) catch return false;
    return std.mem.eql(u8, blob[0..hostkey.key_prefix.len], hostkey.key_prefix);
}

/// The base64 of the key the OpenSSH public key line `text` holds (`ssh-ed25519 <base64>`, and
/// maybe a comment); null when `text` is not one such line, or its key is not one `ssh-ed25519`
/// key.
pub fn keyOf(text: []const u8) ?[]const u8 {
    const line = std.mem.trimEnd(u8, text, "\r\n");
    for (line) |ch| {
        if (ch < 0x20 or ch > 0x7e) return null;
    }
    var parts = std.mem.splitScalar(u8, line, ' ');
    const kind = parts.next() orelse return null;
    const key = parts.next() orelse return null;
    if (!std.mem.eql(u8, kind, key_type)) return null;
    return if (validKey(key)) key else null;
}

/// The key of `text` as it is kept, `ssh-ed25519 <base64>`, in `out`; null when `text` holds
/// none.
pub fn lineOf(out: *[line_len]u8, text: []const u8) ?[]const u8 {
    const key = keyOf(text) orelse return null;
    return std.fmt.bufPrint(out, key_type ++ " {s}", .{key}) catch null;
}

pub const ReadError = error{
    /// The file is a link, not a regular file, another user's, or one others can write: what it
    /// holds is not this user's word.
    Untrusted,
    ReadFailed,
    NameTooLong,
    OutOfMemory,
};

/// The whole of the file `name` of `dir`, read through the descriptor that was checked: a
/// regular file of this user that no one else can write. Null when it is not there.
fn readOwn(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) ReadError!?[]u8 {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, name }) catch return error.NameTooLong;
    const fd = sys.open(path, .read) catch |err| switch (err) {
        error.NotFound => return null,
        error.NameTooLong => return error.NameTooLong,
        // Opening refuses a link and anything that is not a regular file.
        error.AccessDenied => return error.Untrusted,
        error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };
    defer sys.close(fd);
    const info = sys.fstat(fd) catch return error.ReadFailed;
    if (info.uid != sys.geteuid()) return error.Untrusted;
    if (info.mode & 0o022 != 0) return error.Untrusted;
    if (info.size > file_max) return error.ReadFailed;
    const size: usize = @intCast(info.size);
    const text = try gpa.alloc(u8, size);
    errdefer gpa.free(text);
    const n = sys.readFull(fd, text) catch return error.ReadFailed;
    if (n != size) return error.ReadFailed;
    return text;
}

/// The lock of a base directory, held until `release`. It is never waited for: the preparation
/// of a base image holds it for minutes.
const Lock = struct {
    fd: sys.Fd,

    fn take(base_dir: []const u8) error{ Busy, WriteFailed, NameTooLong }!Lock {
        var path_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&path_buf, "{s}/{s}", .{ base_dir, lock_name }) catch return error.NameTooLong;
        const fd = sys.open(path, .read_write_create) catch |err| switch (err) {
            error.NameTooLong => return error.NameTooLong,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
        };
        errdefer sys.close(fd);
        sys.lockExclusive(fd) catch |err| switch (err) {
            error.AlreadyLocked => return error.Busy,
            error.LockFailed => return error.WriteFailed,
        };
        return .{ .fd = fd };
    }

    /// Lets go: closing the descriptor releases the lock.
    fn release(self: *const Lock) void {
        sys.close(self.fd);
    }
};

fn makeDir(base_dir: []const u8) error{ WriteFailed, NameTooLong }!void {
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}", .{base_dir}) catch return error.NameTooLong;
    try sys.mkdirPrivate(dir);
}

// ---------------------------------------------------------------------------------------------
// The keys of other machines
// ---------------------------------------------------------------------------------------------

pub const ListError = ReadError || error{
    /// The file holds a line that is no `ssh-ed25519` key, or more keys than a machine lets in:
    /// nothing of it is used, and it is left as it is.
    Damaged,
};

/// The keys the machine whose base directory is `base_dir` lets in beside its own, each as it is
/// kept and ended by a newline, in the order they were let in. Empty when there is none. A blank
/// line and one that begins with `#` hold no key.
pub fn authorized(gpa: std.mem.Allocator, base_dir: []const u8) ListError![]u8 {
    const text = try readOwn(gpa, base_dir, authorized_name) orelse return gpa.alloc(u8, 0);
    defer gpa.free(text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var keys: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var kept_buf: [line_len]u8 = undefined;
        const kept = lineOf(&kept_buf, line) orelse return error.Damaged;
        if (holds(out.items, kept)) continue;
        if (keys == clients_max) return error.Damaged;
        keys += 1;
        try out.appendSlice(gpa, kept);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

/// Whether the kept lines `list` hold the kept line `line`.
fn holds(list: []const u8, line: []const u8) bool {
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |l| {
        if (std.mem.eql(u8, l, line)) return true;
    }
    return false;
}

/// How many keys the kept lines `list` hold.
pub fn count(list: []const u8) usize {
    return std.mem.count(u8, list, "\n");
}

/// What `authorize` did: let the key in, or found it let in already.
pub const Authorized = enum { added, kept };

pub const AuthorizeError = ListError || error{
    /// `text` is not one `ssh-ed25519` public key.
    BadKey,
    /// The machine lets in `clients_max` keys already.
    Full,
    /// The base image is being prepared: nothing was changed.
    Busy,
    WriteFailed,
};

/// Lets the key of the OpenSSH public key line `text` in on the machine whose base directory is
/// `base_dir`, which is made when it is not there; its parent must be. The file is written whole
/// by one rename, private to the user. A file that does not read is never written over.
pub fn authorize(gpa: std.mem.Allocator, base_dir: []const u8, text: []const u8) AuthorizeError!Authorized {
    var line_buf: [line_len]u8 = undefined;
    const line = lineOf(&line_buf, text) orelse return error.BadKey;
    try makeDir(base_dir);
    const lock = try Lock.take(base_dir);
    defer lock.release();
    const have = try authorized(gpa, base_dir);
    defer gpa.free(have);
    if (holds(have, line)) return .kept;
    if (count(have) == clients_max) return error.Full;
    const next = try std.mem.concat(gpa, u8, &.{ have, line, "\n" });
    defer gpa.free(next);
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}", .{base_dir}) catch return error.NameTooLong;
    try sys.writeFileAtomic(dir, authorized_name, next);
    return .added;
}

// ---------------------------------------------------------------------------------------------
// The machine's own key
// ---------------------------------------------------------------------------------------------

/// The pair of the machine whose base directory is `base_dir`: its private key as the file
/// holds it and its public line. Null when it has none that reads as a pair, a private key in
/// OpenSSH's form with one `ssh-ed25519` public key beside it.
pub fn identity(gpa: std.mem.Allocator, base_dir: []const u8) error{OutOfMemory}!?keygen.Generated {
    const private = readOwn(gpa, base_dir, identity_name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Untrusted, error.ReadFailed, error.NameTooLong => return null,
    } orelse return null;
    var kept = false;
    defer if (!kept) {
        std.crypto.secureZero(u8, private);
        gpa.free(private);
    };
    const public = readOwn(gpa, base_dir, public_name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Untrusted, error.ReadFailed, error.NameTooLong => return null,
    } orelse return null;
    if (!std.mem.startsWith(u8, private, private_header) or keyOf(public) == null) {
        gpa.free(public);
        return null;
    }
    kept = true;
    return .{ .private_pem = private, .public_line = public };
}

pub const IdentityError = error{
    /// The base image is being prepared, and makes the machine's key: nothing was changed.
    Busy,
    /// The machine has a private key with no public half beside it that reads: it is left as it
    /// is, and no other is made in its place.
    Damaged,
    EntropyFailed,
    WriteFailed,
    NameTooLong,
    OutOfMemory,
};

/// The public key of the machine whose base directory is `base_dir`, as another machine keeps
/// it, in `out`. A machine that has no key yet is given one: the directory is made when it is
/// not there, its parent must be, and the pair is written private to the user, the public half
/// first, so that a private key is never there without it.
pub fn ensureIdentity(gpa: std.mem.Allocator, base_dir: []const u8, out: *[line_len]u8) IdentityError![]const u8 {
    if (try publicOf(gpa, base_dir, out)) |line| return line;
    try makeDir(base_dir);
    const lock = try Lock.take(base_dir);
    defer lock.release();
    // The preparation of a base image may have made the pair before the lock was taken.
    if (try publicOf(gpa, base_dir, out)) |line| return line;
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}", .{base_dir}) catch return error.NameTooLong;
    var private_buf: sys.PathBuf = undefined;
    const private_path = sys.pathZ(&private_buf, "{s}/{s}", .{ base_dir, identity_name }) catch return error.NameTooLong;
    // A private key that is there, in any state, is the one an image may sign in.
    if (sys.stat(private_path)) |_| return error.Damaged else |err| switch (err) {
        error.NotFound => {},
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.Damaged,
    }
    var made = keygen.generate(gpa, keygen.comment_default) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A seed that is no key is the entropy's fault.
        error.EntropyFailed, error.IdentityElement => return error.EntropyFailed,
    };
    defer made.deinit(gpa);
    const line = lineOf(out, made.public_line) orelse return error.EntropyFailed;
    try sys.writeFileAtomic(dir, public_name, made.public_line);
    switch (try sys.writeFileNew(dir, identity_name, made.private_pem)) {
        .written => return line,
        // Another writer's key, put there against the lock: its public half is not this one.
        .kept => return error.Damaged,
    }
}

/// The public line of the pair in `base_dir`, in `out`; null when it has no pair.
fn publicOf(gpa: std.mem.Allocator, base_dir: []const u8, out: *[line_len]u8) error{OutOfMemory}!?[]const u8 {
    var pair = try identity(gpa, base_dir) orelse return null;
    defer pair.deinit(gpa);
    return lineOf(out, pair.public_line);
}

const testing = std.testing;
const testdir = @import("testdir.zig");

/// A key made from `seed`: its pair, the same at every run.
fn testPair(seed: u8) !keygen.Generated {
    return keygen.generateFromSeed(testing.allocator, @splat(seed), 7, keygen.comment_default);
}

fn fileOf(buf: *sys.PathBuf, dir: []const u8, name: []const u8) ![:0]const u8 {
    return sys.pathZ(buf, "{s}/{s}", .{ dir, name });
}

fn writeFile(path: [:0]const u8, bytes: []const u8, mode: u32) !void {
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
    try sys.chmod(path, @intCast(mode));
}

test "a key is one ssh-ed25519 public key, with or without a comment, and nothing else" {
    var pair = try testPair(1);
    defer pair.deinit(testing.allocator);
    const key = keyOf(pair.public_line).?;
    try testing.expectEqual(hostkey.b64_len, key.len);
    var buf: [line_len]u8 = undefined;
    const kept = lineOf(&buf, pair.public_line).?;
    try testing.expect(std.mem.startsWith(u8, kept, "ssh-ed25519 "));
    try testing.expect(std.mem.endsWith(u8, kept, key));
    // The comment is not kept, and the line reads the same without it.
    try testing.expect(std.mem.indexOf(u8, kept, "ravine-base") == null);
    try testing.expectEqualStrings(key, keyOf(kept).?);
    var two_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(key, keyOf(try std.fmt.bufPrint(&two_buf, "ssh-ed25519 {s} me@mac two words\r\n", .{key})).?);

    // 51 bytes that are no ed25519 key, in base64 of the right length.
    var zeros: [hostkey.b64_len]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&zeros, &@as([hostkey.key_len]u8, @splat(0)));
    var bad_buf: [300]u8 = undefined;
    const bad = [_][]const u8{
        "",
        "ssh-ed25519",
        "ssh-ed25519 ",
        "ssh-ed25519 AAAA",
        try std.fmt.bufPrint(bad_buf[0..100], "ssh-ed25519 {s}", .{zeros}),
        try std.fmt.bufPrint(bad_buf[100..200], "ssh-rsa {s}", .{key}),
        try std.fmt.bufPrint(bad_buf[200..], " ssh-ed25519 {s}", .{key}),
    };
    for (bad) |text| try testing.expect(keyOf(text) == null);
    // A line that holds more than a line, a quote that is part of the key, or a tab for a space.
    var hostile_buf: [256]u8 = undefined;
    try testing.expect(keyOf(try std.fmt.bufPrint(&hostile_buf, "ssh-ed25519 {s}\nssh-ed25519 {s}", .{ key, key })) == null);
    try testing.expect(keyOf(try std.fmt.bufPrint(&hostile_buf, "ssh-ed25519\t{s}", .{key})) == null);
    try testing.expect(keyOf(try std.fmt.bufPrint(&hostile_buf, "ssh-ed25519 {s}\"", .{key})) == null);
    try testing.expect(keyOf(try std.fmt.bufPrint(&hostile_buf, "ssh-ed25519 {s}\x00", .{key})) == null);
}

test "a key is let in once, kept whole and private, and a second one after it" {
    var td = try testdir.make();
    defer td.remove();
    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{td.path()});
    var a = try testPair(1);
    defer a.deinit(testing.allocator);
    var b = try testPair(2);
    defer b.deinit(testing.allocator);

    // No file, no directory: no key is let in.
    {
        const none = try authorized(testing.allocator, base);
        defer testing.allocator.free(none);
        try testing.expectEqualStrings("", none);
    }
    try testing.expectEqual(Authorized.added, try authorize(testing.allocator, base, a.public_line));
    try testing.expectEqual(Authorized.kept, try authorize(testing.allocator, base, a.public_line));
    try testing.expectEqual(Authorized.added, try authorize(testing.allocator, base, b.public_line));
    var a_buf: [line_len]u8 = undefined;
    var b_buf: [line_len]u8 = undefined;
    var want_buf: [2 * (line_len + 1)]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "{s}\n{s}\n", .{ lineOf(&a_buf, a.public_line).?, lineOf(&b_buf, b.public_line).? });
    const got = try authorized(testing.allocator, base);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
    try testing.expectEqual(@as(usize, 2), count(got));
    var file_buf: sys.PathBuf = undefined;
    const file = try fileOf(&file_buf, base, authorized_name);
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(file)).mode & 0o777);
    try testing.expectEqual(@as(u32, 0o700), (try sys.stat(base)).mode & 0o777);
    // What is no key is refused, and changes nothing.
    try testing.expectError(error.BadKey, authorize(testing.allocator, base, "ssh-rsa AAAA me"));
    try testing.expectError(error.BadKey, authorize(testing.allocator, base, ""));
    const after = try sys.readFileAlloc(testing.allocator, file, 4096);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(want, after);
}

test "a list of keys that does not read, or is not the user's alone, is never used or written over" {
    var td = try testdir.make();
    defer td.remove();
    var a = try testPair(1);
    defer a.deinit(testing.allocator);
    var file_buf: sys.PathBuf = undefined;
    const file = try fileOf(&file_buf, td.path(), authorized_name);

    // Comments and blank lines hold no key; a key said twice is one key.
    var text_buf: [512]u8 = undefined;
    try writeFile(file, try std.fmt.bufPrint(&text_buf, "# the laptop\n\n{s}  \r\n{s}", .{ a.public_line, a.public_line }), 0o600);
    {
        const got = try authorized(testing.allocator, td.path());
        defer testing.allocator.free(got);
        try testing.expectEqual(@as(usize, 1), count(got));
    }
    for ([_][]const u8{ "ssh-rsa AAAA me\n", "not a key\n", "ssh-ed25519 AAAA\n" }) |damaged| {
        try writeFile(file, damaged, 0o600);
        try testing.expectError(error.Damaged, authorized(testing.allocator, td.path()));
        try testing.expectError(error.Damaged, authorize(testing.allocator, td.path(), a.public_line));
        const kept = try sys.readFileAlloc(testing.allocator, file, 4096);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings(damaged, kept);
    }
    // A file others can write is not the user's word, and neither is a link.
    try writeFile(file, a.public_line, 0o666);
    try testing.expectError(error.Untrusted, authorized(testing.allocator, td.path()));
    try testing.expectError(error.Untrusted, authorize(testing.allocator, td.path(), a.public_line));
    try sys.unlink(file);
    var target_buf: sys.PathBuf = undefined;
    const target = try fileOf(&target_buf, td.path(), "elsewhere");
    try writeFile(target, a.public_line, 0o600);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target.ptr, file.ptr));
    try testing.expectError(error.Untrusted, authorized(testing.allocator, td.path()));
    try sys.unlink(file);

    // No more than a machine lets in.
    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(testing.allocator);
    for (0..clients_max) |i| {
        var pair = try testPair(@intCast(10 + i));
        defer pair.deinit(testing.allocator);
        try full.appendSlice(testing.allocator, pair.public_line);
    }
    try writeFile(file, full.items, 0o600);
    try testing.expectEqual(Authorized.kept, try authorize(testing.allocator, td.path(), full.items[0 .. std.mem.indexOfScalar(u8, full.items, '\n').? + 1]));
    try testing.expectError(error.Full, authorize(testing.allocator, td.path(), a.public_line));
}

test "a machine with no key is given a pair once, and one that has a key keeps it" {
    var td = try testdir.make();
    defer td.remove();
    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{td.path()});
    try testing.expect(try identity(testing.allocator, base) == null);

    var first_buf: [line_len]u8 = undefined;
    const first = try ensureIdentity(testing.allocator, base, &first_buf);
    try testing.expect(keyOf(first) != null);
    var second_buf: [line_len]u8 = undefined;
    try testing.expectEqualStrings(first, try ensureIdentity(testing.allocator, base, &second_buf));

    var private_buf: sys.PathBuf = undefined;
    const private = try fileOf(&private_buf, base, identity_name);
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(private)).mode & 0o777);
    var pair = (try identity(testing.allocator, base)).?;
    defer pair.deinit(testing.allocator);
    try testing.expect(std.mem.startsWith(u8, pair.private_pem, private_header));
    try testing.expectEqualStrings(keyOf(first).?, keyOf(pair.public_line).?);
    // The public half says nothing of the private one.
    try testing.expect(std.mem.indexOf(u8, first, "PRIVATE") == null);

    // A private key with no public half that reads is left as it is: no other takes its place.
    var public_buf: sys.PathBuf = undefined;
    const public = try fileOf(&public_buf, base, public_name);
    try sys.unlink(public);
    try testing.expect(try identity(testing.allocator, base) == null);
    try testing.expectError(error.Damaged, ensureIdentity(testing.allocator, base, &second_buf));
    const kept = try sys.readFileAlloc(testing.allocator, private, 4096);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(pair.private_pem, kept);
    try testing.expectError(error.NotFound, sys.stat(public));
}

test "while the base image is prepared, no key is made and none is let in" {
    var td = try testdir.make();
    defer td.remove();
    var a = try testPair(1);
    defer a.deinit(testing.allocator);
    var lock_buf: sys.PathBuf = undefined;
    const held = try sys.open(try fileOf(&lock_buf, td.path(), lock_name), .read_write_create);
    try sys.lockExclusive(held);
    var buf: [line_len]u8 = undefined;
    try testing.expectError(error.Busy, ensureIdentity(testing.allocator, td.path(), &buf));
    try testing.expectError(error.Busy, authorize(testing.allocator, td.path(), a.public_line));
    var file_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try fileOf(&file_buf, td.path(), identity_name)));
    try testing.expectError(error.NotFound, sys.stat(try fileOf(&file_buf, td.path(), authorized_name)));
    sys.close(held);
    _ = try ensureIdentity(testing.allocator, td.path(), &buf);
    try testing.expectEqual(Authorized.added, try authorize(testing.allocator, td.path(), a.public_line));
    // A machine that has its key gives it while an image is prepared: nothing is written.
    const again = try sys.open(try fileOf(&lock_buf, td.path(), lock_name), .read_write_create);
    defer sys.close(again);
    try sys.lockExclusive(again);
    var other: [line_len]u8 = undefined;
    try testing.expectEqualStrings(buf[0..line_len], try ensureIdentity(testing.allocator, td.path(), &other));
}
