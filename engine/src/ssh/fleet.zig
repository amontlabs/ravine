//! The SSH entries of the computers of other machines the user registered (`multi-host-fleet`):
//! `ssh api.devbox` for the computer `api` of the host `devbox`.
//!
//! A machine's own entries are written by its engine, which knows its computers (`config.zig`).
//! The computers of another machine are known only to that machine, so it is asked: `ravine
//! ssh-entries`, run there over ssh, prints what this file reads, one computer a line after a
//! first line that names the form.
//!
//! ```
//! ravine-ssh-entries 1
//! 3 api ravine AAAAC3NzaC1lZDI1NTE5AAAAI...
//! 5 try-bun ravine -
//! ```
//!
//! Each line is the computer's id there, its name, the user in it, and the base64 of the
//! `ssh-ed25519` host key pinned for it there, or `-` when none is pinned yet. Nothing of it is
//! secret. Every word is checked here before anything is written: what another machine says
//! becomes the name of a file and the words of an SSH settings file.
//!
//! What a host said is kept, so that the entries of every host are written whole when one host
//! is asked again or does not answer:
//!
//! ```
//! {data}/ssh/remote.conf                      the entries, which the user's SSH settings include
//! {data}/ssh/remote/<host>/entries            what the host last said, as it said it
//! {data}/ssh/remote/<host>/<id>.known_hosts   the host key pinned for one computer of it
//! ```
//!
//! A computer with no pinned host key has no entry: its block checks the host key strictly, and
//! would refuse every connection.

const std = @import("std");
const io = @import("io");
const names = @import("names.zig");
const config = @import("config.zig");
const hostkey = @import("hostkey.zig");
const clients = @import("clients.zig");
const cert = @import("cert.zig");

const sys = io.sys;
const hosts = io.hosts;
const Writer = std.Io.Writer;

/// The file of the entries, in `{data}/ssh`.
pub const conf_name = "remote.conf";
/// Per-server client SSH certificate stored under `{data}/ssh/remote/<host>/`.
pub const cert_name = "id_ed25519-cert.pub";
/// The directory of what the hosts said, in `{data}/ssh`.
const dir_name = "remote";
const entries_name = "entries";
const known_hosts_suffix = ".known_hosts";

/// The first line of a listing: the form of the lines after it.
pub const form_line = "ravine-ssh-entries 1";
/// The most computers of one host that are read.
pub const computers_max = 64;
/// The largest listing read.
pub const listing_max = 64 * 1024;

/// A computer as its machine lists it.
pub const Listed = struct {
    /// Its id on its machine, which `ravine proxy` is given.
    id: u64,
    name: []const u8,
    /// The user in the computer.
    user: []const u8,
    /// The base64 of its pinned `ssh-ed25519` host key; null when its machine has none pinned.
    key: ?[]const u8,
};

/// Writes the line of `e`, as `parseLine` reads it.
pub fn writeLine(w: *Writer, e: Listed) Writer.Error!void {
    try w.print("{d} {s} {s} {s}\n", .{ e.id, e.name, e.user, e.key orelse "-" });
}

/// Reads one line of a listing, without its end of line. Null when it is not one: four words
/// with one space between them, an id from 1 written as a plain number, a name ssh takes as a
/// host, a user name, and a key or `-`.
pub fn parseLine(line: []const u8) ?Listed {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const id_text = parts.next() orelse return null;
    const name = parts.next() orelse return null;
    const user = parts.next() orelse return null;
    const key = parts.next() orelse return null;
    if (parts.next() != null) return null;
    if (id_text.len == 0 or id_text[0] == '0') return null;
    for (id_text) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    const id = std.fmt.parseInt(u64, id_text, 10) catch return null;
    if (!names.validAlias(name) or !names.validUser(user)) return null;
    if (std.mem.eql(u8, key, "-")) return .{ .id = id, .name = name, .user = user, .key = null };
    if (!clients.validKey(key)) return null;
    return .{ .id = id, .name = name, .user = user, .key = key };
}

pub const ListError = error{
    /// The first line names no form this version reads.
    UnknownForm,
    /// A line is not one of a listing, or two lines name one computer.
    Damaged,
    TooMany,
};

/// The computers of the listing `text`, in `out`. Every line is read before one is used: a
/// listing with one bad line gives nothing.
pub fn read(out: *[computers_max]Listed, text: []const u8) ListError![]const Listed {
    const body = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    var lines = std.mem.splitScalar(u8, body, '\n');
    const first = lines.next() orelse return error.UnknownForm;
    if (!std.mem.eql(u8, first, form_line)) return error.UnknownForm;
    var n: usize = 0;
    while (lines.next()) |line| {
        const e = parseLine(line) orelse return error.Damaged;
        if (n == computers_max) return error.TooMany;
        // An engine holds no two computers of one id or of one name.
        for (out[0..n]) |earlier| {
            if (earlier.id == e.id or std.mem.eql(u8, earlier.name, e.name)) return error.Damaged;
        }
        out[n] = e;
        n += 1;
    }
    return out[0..n];
}

/// What was kept of a host: its computers, and those of them with a pinned host key, which
/// have an entry.
pub const Kept = struct {
    computers: usize,
    pinned: usize,
};

pub const KeepError = ListError || error{ BadHost, WriteFailed, ReadFailed, NameTooLong, OutOfMemory };
pub const CertError = error{ BadHost, BadCert, WriteFailed, NameTooLong, OutOfMemory };

/// `{data}/ssh/remote/<host>` in `buf`.
fn hostDir(buf: *sys.PathBuf, data: []const u8, host: []const u8) error{NameTooLong}![:0]const u8 {
    return sys.pathZ(buf, "{s}/ssh/{s}/{s}", .{ std.mem.trimEnd(u8, data, "/"), dir_name, host });
}

/// Atomically writes a verified client SSH certificate for `host_name` to
/// `{data_dir}/ssh/remote/<host_name>/id_ed25519-cert.pub` with mode `0o600`.
pub fn saveCert(gpa: std.mem.Allocator, data_dir: []const u8, host_name: []const u8, cert_line: []const u8) CertError!void {
    if (!hosts.validName(host_name)) return error.BadHost;
    var trimmed = cert_line;
    if (std.mem.endsWith(u8, trimmed, "\n")) trimmed = trimmed[0 .. trimmed.len - 1];
    if (std.mem.endsWith(u8, trimmed, "\r")) trimmed = trimmed[0 .. trimmed.len - 1];
    if (trimmed.len == 0 or trimmed.len > cert.cert_line_max) return error.BadCert;
    if (!std.mem.startsWith(u8, trimmed, cert.cert_type_name ++ " ")) return error.BadCert;
    for (trimmed) |ch| {
        if (ch < 0x20 or ch > 0x7e) return error.BadCert;
    }

    const base_data = std.mem.trimEnd(u8, data_dir, "/");
    var path_buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "ssh", "ssh/" ++ dir_name }) |sub| {
        try sys.mkdirPrivate(sys.pathZ(&path_buf, "{s}/{s}", .{ base_data, sub }) catch return error.NameTooLong);
    }
    var dir_buf: sys.PathBuf = undefined;
    const dir = try hostDir(&dir_buf, base_data, host_name);
    try sys.mkdirPrivate(dir);

    const normalized = try std.mem.concat(gpa, u8, &.{ trimmed, "\n" });
    defer gpa.free(normalized);
    try sys.writeFileAtomic(dir, cert_name, normalized);
}

/// Removes `{data_dir}/ssh/remote/<host_name>/id_ed25519-cert.pub` if present. A missing file
/// or directory is ignored.
pub fn removeCert(data_dir: []const u8, host_name: []const u8) error{ BadHost, WriteFailed, NameTooLong }!void {
    if (!hosts.validName(host_name)) return error.BadHost;
    const base_data = std.mem.trimEnd(u8, data_dir, "/");
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/ssh/{s}/{s}/{s}", .{ base_data, dir_name, host_name, cert_name });
    try sys.unlink(path);
}

/// Returns `{data_dir}/ssh/remote/<host_name>/id_ed25519-cert.pub` in `buf` when a regular,
/// non-empty, user-owned certificate file exists there; null otherwise.
pub fn certPathIfPresent(buf: *sys.PathBuf, data_dir: []const u8, host_name: []const u8) error{ BadHost, NameTooLong }!?[:0]const u8 {
    if (!hosts.validName(host_name)) return error.BadHost;
    const base_data = std.mem.trimEnd(u8, data_dir, "/");
    const path = try sys.pathZ(buf, "{s}/ssh/{s}/{s}/{s}", .{ base_data, dir_name, host_name, cert_name });
    const info = sys.stat(path) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return null,
        error.NameTooLong => return error.NameTooLong,
    };
    return switch (info.kind) {
        .file => if (info.size > 0 and info.uid == sys.geteuid() and info.mode & 0o022 == 0) path else null,
        .directory, .socket, .symlink, .other => null,
    };
}

/// The id a pinned key's file is named for (`<id>.known_hosts`); null for any other name.
fn pinnedId(file_name: []const u8) ?u64 {
    if (!std.mem.endsWith(u8, file_name, known_hosts_suffix)) return null;
    const digits = file_name[0 .. file_name.len - known_hosts_suffix.len];
    if (digits.len == 0 or digits[0] == '0') return null;
    for (digits) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

/// Keeps the listing `text` the registered host `host` printed, in the data directory `data`,
/// which must be there: each pinned host key in a file of its own, then the listing, each
/// written whole by one rename and private to the user, then the pinned keys of computers the
/// host no longer lists are removed. A listing that does not read changes nothing. The entries
/// themselves are `writeConf`'s to write.
pub fn keep(gpa: std.mem.Allocator, data: []const u8, host: []const u8, text: []const u8) KeepError!Kept {
    if (!hosts.validName(host)) return error.BadHost;
    var listed_buf: [computers_max]Listed = undefined;
    const listed = try read(&listed_buf, text);

    var path_buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "ssh", "ssh/" ++ dir_name }) |sub| {
        try sys.mkdirPrivate(sys.pathZ(&path_buf, "{s}/{s}", .{ data, sub }) catch return error.NameTooLong);
    }
    var dir_buf: sys.PathBuf = undefined;
    const dir = try hostDir(&dir_buf, data, host);
    try sys.mkdirPrivate(dir);

    var said: Writer.Allocating = .init(gpa);
    defer said.deinit();
    said.writer.writeAll(form_line ++ "\n") catch return error.OutOfMemory;
    var pinned: usize = 0;
    for (listed) |e| {
        writeLine(&said.writer, e) catch return error.OutOfMemory;
        const key = e.key orelse continue;
        pinned += 1;
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{d}" ++ known_hosts_suffix, .{e.id}) catch return error.NameTooLong;
        var line_buf: [hostkey.line_max_len]u8 = undefined;
        // The alias the entry names as `HostKeyAlias`.
        const line = std.fmt.bufPrint(&line_buf, "ravine-{d} ssh-ed25519 {s}\n", .{ e.id, key }) catch return error.NameTooLong;
        try sys.writeFileAtomic(dir, name, line);
    }
    try sys.writeFileAtomic(dir, entries_name, said.written());

    const found = sys.listDir(gpa, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong => return error.NameTooLong,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };
    defer sys.freeNames(gpa, found);
    for (found) |file_name| {
        const id = pinnedId(file_name) orelse continue;
        const still = for (listed) |e| {
            if (e.id == id and e.key != null) break true;
        } else false;
        if (still) continue;
        var gone_buf: sys.PathBuf = undefined;
        try sys.unlink(sys.pathZ(&gone_buf, "{s}/{s}", .{ dir, file_name }) catch return error.NameTooLong);
    }
    return .{ .computers = listed.len, .pinned = pinned };
}

/// Held while what a host said is kept or removed, and while the entries are made of it.
const lock_name = ".remote.conf.lock";

/// Waits for the lock of the entries of the data directory `data`, which must be there, and takes
/// it. The caller releases it.
pub fn lockEntries(data: []const u8) error{ WriteFailed, NameTooLong }!sys.FileLock {
    var path_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&path_buf, "{s}/ssh", .{data}));
    return sys.FileLock.acquire(try sys.pathZ(&path_buf, "{s}/ssh/{s}", .{ data, lock_name }), true) catch |err| switch (err) {
        error.NameTooLong => error.NameTooLong,
        error.AlreadyLocked, error.LockFailed => error.WriteFailed,
    };
}

pub const ForgetError = error{ BadHost, WriteFailed, ReadFailed, NameTooLong, OutOfMemory };

/// Removes what is kept of `host`: its listing, its pinned keys, and their directory. A host of
/// which nothing is kept is done already. Called once the host is off the list: a sync of it that
/// ends later keeps nothing.
pub fn forget(gpa: std.mem.Allocator, data: []const u8, host: []const u8) ForgetError!void {
    // Nothing is kept where there is no directory for it, and none is made for that.
    var path_buf: sys.PathBuf = undefined;
    _ = sys.stat(try sys.pathZ(&path_buf, "{s}/ssh", .{data})) catch |err| switch (err) {
        error.NotFound => return if (hosts.validName(host)) {} else error.BadHost,
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };
    var lock = try lockEntries(data);
    defer lock.release();
    return forgetLocked(gpa, data, host);
}

/// `forget`, for a caller that holds the lock.
pub fn forgetLocked(gpa: std.mem.Allocator, data: []const u8, host: []const u8) ForgetError!void {
    if (!hosts.validName(host)) return error.BadHost;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try hostDir(&dir_buf, data, host);
    const found = sys.listDir(gpa, dir) catch |err| switch (err) {
        error.NotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };
    defer sys.freeNames(gpa, found);
    for (found) |file_name| {
        // Only what `keep` and `saveCert` write there, and the new file a write cut short left.
        if (pinnedId(file_name) == null and !std.mem.eql(u8, file_name, entries_name) and !std.mem.eql(u8, file_name, cert_name) and !sys.isNewFileName(file_name)) continue;
        var file_buf: sys.PathBuf = undefined;
        try sys.unlink(sys.pathZ(&file_buf, "{s}/{s}", .{ dir, file_name }) catch return error.NameTooLong);
    }
    try sys.rmdir(dir);
}

/// The listing kept of `host`, read whole into `arena`; null when none is kept.
fn kept(arena: std.mem.Allocator, out: *[computers_max]Listed, data: []const u8, host: []const u8) error{ Unread, NameTooLong, OutOfMemory }!?[]const Listed {
    var dir_buf: sys.PathBuf = undefined;
    const dir = try hostDir(&dir_buf, data, host);
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, entries_name }) catch return error.NameTooLong;
    const text = sys.readFileAlloc(arena, path, listing_max) catch |err| switch (err) {
        error.NotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong => return error.NameTooLong,
        error.TooLarge, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.ReadFailed => return error.Unread,
    };
    return read(out, text) catch |err| switch (err) {
        error.UnknownForm, error.Damaged, error.TooMany => return error.Unread,
    };
}

/// What `writeConf` wrote.
pub const Written = struct {
    /// The entries of the file.
    entries: usize,
    /// The hosts whose kept listing did not read: they have no entry until they are asked again.
    unread: usize,
    /// Remote `<computer>.<host>` aliases excluded because they match a registered server's SSH
    /// target address in `hosts.json`, which would hijack connections to that server.
    skipped: usize = 0,
};

pub const ConfError = config.WriteError;

/// Writes `{data}/ssh/remote.conf` from what is kept of each host of `host_names`, the
/// registered hosts, in their order: a block for each computer with a pinned host key, under
/// `<computer>.<host>`. Each block's proxy is `ravine`, this machine's own program, told the
/// host and this data directory; its key is this machine's own (`clients.identity_name`), and
/// its host key the one pinned for that computer. Excludes any alias that matches a registered
/// server's target address in `{data}/hosts.json`. Refused, with nothing written, when a `Host`
/// line of the user's settings `user_config` names one of the computers.
pub fn writeConf(gpa: std.mem.Allocator, data: []const u8, host_names: []const []const u8, ravine: []const u8, user_config: ?[:0]const u8) ConfError!Written {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry: ?hosts.Registry = hosts.Registry.read(gpa, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Damaged, error.ReadFailed, error.NameTooLong => null,
    };
    defer if (registry) |*reg| reg.deinit();
    const registered: []const hosts.Host = if (registry) |*reg| reg.hosts.items else &.{};
    var entries: std.ArrayList(config.Entry) = .empty;
    var unread: usize = 0;
    var skipped: usize = 0;
    const identity = try std.fmt.allocPrint(arena, "{s}/base/{s}", .{ data, clients.identity_name });
    for (host_names) |host| {
        if (!hosts.validName(host)) return error.BadAlias;
        var listed_buf: [computers_max]Listed = undefined;
        const listed = kept(arena, &listed_buf, data, host) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NameTooLong => return error.NameTooLong,
            error.Unread => {
                unread += 1;
                continue;
            },
        } orelse continue;
        var cert_buf: sys.PathBuf = undefined;
        const cert_file: ?[]const u8 = if (certPathIfPresent(&cert_buf, data, host) catch |err| switch (err) {
            error.BadHost => return error.BadAlias,
            error.NameTooLong => return error.NameTooLong,
        }) |p| try arena.dupe(u8, p) else null;
        for (listed) |e| {
            if (e.key == null) continue;
            const alias = try std.fmt.allocPrint(arena, "{s}.{s}", .{ e.name, host });
            const shadows_server = for (registered) |*srv| {
                if (std.ascii.eqlIgnoreCase(hosts.addressOf(srv.ssh_target), alias)) break true;
            } else false;
            if (shadows_server) {
                skipped += 1;
                continue;
            }
            if (entries.items.len == config.entries_max) return error.TooManyEntries;
            try entries.append(arena, .{
                .alias = alias,
                .host = host,
                .user = e.user,
                .identity_file = identity,
                .certificate_file = cert_file,
                .known_hosts_file = try std.fmt.allocPrint(arena, "{s}/ssh/{s}/{s}/{d}" ++ known_hosts_suffix, .{ data, dir_name, host, e.id }),
                .computer = e.id,
            });
        }
    }
    const text = try arena.alloc(u8, config.text_max);
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}/ssh", .{data}) catch return error.NameTooLong;
    try config.writeManaged(gpa, dir, conf_name, text, .{ .ravine = ravine, .data_dir = data }, entries.items, user_config);
    return .{ .entries = entries.items.len, .unread = unread, .skipped = skipped };
}

const testing = std.testing;
const testdir = @import("io").testdir;
const keygen = @import("keygen.zig");

/// The base64 of a host key made from `seed`, in `out`.
fn testKey(out: *[hostkey.b64_len]u8, seed: u8) ![]const u8 {
    var pair = try keygen.generateFromSeed(testing.allocator, @splat(seed), 1, "");
    defer pair.deinit(testing.allocator);
    @memcpy(out, clients.keyOf(pair.public_line).?);
    return out;
}

fn readAll(dir: []const u8, name: []const u8) ![]u8 {
    var buf: sys.PathBuf = undefined;
    return sys.readFileAlloc(testing.allocator, try sys.pathZ(&buf, "{s}/{s}", .{ dir, name }), 1 << 16);
}

test "a line of a listing is read back as it was written, and nothing else is a line" {
    var key_buf: [hostkey.b64_len]u8 = undefined;
    const key = try testKey(&key_buf, 3);
    var buf: [256]u8 = undefined;
    for ([_]Listed{
        .{ .id = 3, .name = "api", .user = "ravine", .key = key },
        .{ .id = 18446744073709551615, .name = "try-bun", .user = "_svc.x", .key = null },
    }) |e| {
        var w: Writer = .fixed(&buf);
        try writeLine(&w, e);
        const line = w.buffered();
        try testing.expectEqual(@as(u8, '\n'), line[line.len - 1]);
        const got = parseLine(line[0 .. line.len - 1]).?;
        try testing.expectEqual(e.id, got.id);
        try testing.expectEqualStrings(e.name, got.name);
        try testing.expectEqualStrings(e.user, got.user);
        if (e.key) |k| try testing.expectEqualStrings(k, got.key.?) else try testing.expect(got.key == null);
    }
    var line_buf: [256]u8 = undefined;
    const hostile = [_][]const u8{
        "",
        "3 api ravine",
        "3 api ravine - more",
        "3  api ravine -",
        "0 api ravine -",
        "03 api ravine -",
        "+3 api ravine -",
        "-3 api ravine -",
        "18446744073709551616 api ravine -",
        "x api ravine -",
        // A name ssh would read as a pattern, an option, another host's or more than a word.
        "3 * ravine -",
        "3 api.devbox ravine -",
        "3 Api ravine -",
        "3 -oProxyCommand=x ravine -",
        "3 localhost ravine -",
        "3 api root\tx -",
        "3 api -l -",
        "3 api ravine AAAA",
        "3 api ravine ssh-ed25519",
        "3 api ravine -\r",
        try std.fmt.bufPrint(&line_buf, "3 api ravine {s}=", .{key}),
    };
    for (hostile) |line| try testing.expect(parseLine(line) == null);
}

test "a listing is read whole or not at all" {
    var out: [computers_max]Listed = undefined;
    try testing.expectEqual(@as(usize, 0), (try read(&out, form_line ++ "\n")).len);
    try testing.expectEqual(@as(usize, 0), (try read(&out, form_line)).len);
    const two = try read(&out, form_line ++ "\n3 api ravine -\n5 try-bun ravine -\n");
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqual(@as(u64, 5), two[1].id);
    for ([_][]const u8{ "", "\n", "ravine-ssh-entries 2\n3 api ravine -\n", "3 api ravine -\n", "command not found: ravine\n" }) |text| {
        try testing.expectError(error.UnknownForm, read(&out, text));
    }
    for ([_][]const u8{
        form_line ++ "\n3 api ravine -\nnot a line\n",
        form_line ++ "\n\n",
        form_line ++ "\n3 api ravine -\n\n",
        // Two computers of one id, and two of one name.
        form_line ++ "\n3 api ravine -\n3 web ravine -\n",
        form_line ++ "\n3 api ravine -\n4 api ravine -\n",
    }) |text| try testing.expectError(error.Damaged, read(&out, text));
    var many: Writer.Allocating = .init(testing.allocator);
    defer many.deinit();
    try many.writer.writeAll(form_line ++ "\n");
    for (1..computers_max + 2) |i| try many.writer.print("{d} c{d} ravine -\n", .{ i, i });
    try testing.expectError(error.TooMany, read(&out, many.written()));
}

test "what a host said is kept, its pinned keys each in a file, and its entries are written with this machine's key" {
    var td = try testdir.make();
    defer td.remove();
    const data = td.path();
    var api_buf: [hostkey.b64_len]u8 = undefined;
    const api_key = try testKey(&api_buf, 3);
    var web_buf: [hostkey.b64_len]u8 = undefined;
    const web_key = try testKey(&web_buf, 4);
    var text_buf: [512]u8 = undefined;
    const said = try std.fmt.bufPrint(&text_buf, form_line ++ "\n3 api ravine {s}\n4 web ravine {s}\n5 try-bun ravine -\n", .{ api_key, web_key });
    try testing.expectEqual(Kept{ .computers = 3, .pinned = 2 }, try keep(testing.allocator, data, "devbox", said));

    var dir_buf: sys.PathBuf = undefined;
    const dir = try hostDir(&dir_buf, data, "devbox");
    try testing.expectEqual(@as(u32, 0o700), (try sys.stat(dir)).mode & 0o777);
    {
        const pin = try readAll(dir, "3.known_hosts");
        defer testing.allocator.free(pin);
        var want_buf: [hostkey.line_max_len]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "ravine-3 ssh-ed25519 {s}\n", .{api_key}), pin);
        var pin_buf: sys.PathBuf = undefined;
        try testing.expectEqual(@as(u32, 0o600), (try sys.stat(try sys.pathZ(&pin_buf, "{s}/3.known_hosts", .{dir}))).mode & 0o777);
        const listing = try readAll(dir, entries_name);
        defer testing.allocator.free(listing);
        try testing.expectEqualStrings(said, listing);
    }

    // A second host, with a computer of the same name; a host of which nothing is kept has none.
    var mini_key_buf: [hostkey.b64_len]u8 = undefined;
    var mini_text_buf: [256]u8 = undefined;
    const mini_said = try std.fmt.bufPrint(&mini_text_buf, form_line ++ "\n3 api me {s}\n", .{try testKey(&mini_key_buf, 9)});
    try testing.expectEqual(Kept{ .computers = 1, .pinned = 1 }, try keep(testing.allocator, data, "mini", mini_said));
    const written = try writeConf(testing.allocator, data, &.{ "devbox", "mini", "never-asked" }, "/usr/local/bin/ravine", null);
    try testing.expectEqual(Written{ .entries = 3, .unread = 0 }, written);
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/ssh", .{data});
    {
        const conf = try readAll(ssh_dir, conf_name);
        defer testing.allocator.free(conf);
        var want_buf: [1024]u8 = undefined;
        for ([_][]const u8{
            "\nHost api.devbox\n",
            "\nHost web.devbox\n",
            "\nHost api.mini\n",
            "  User me\n",
            "  HostKeyAlias ravine-3\n",
            "  StrictHostKeyChecking yes\n",
            "  ProxyUseFdpass no\n",
            try std.fmt.bufPrint(want_buf[0..256], "  IdentityFile \"{s}/base/id_ed25519\"\n", .{data}),
            try std.fmt.bufPrint(want_buf[256..512], "  UserKnownHostsFile \"{s}/ssh/remote/devbox/3.known_hosts\"\n", .{data}),
            try std.fmt.bufPrint(want_buf[512..768], "  ProxyCommand \"/usr/local/bin/ravine\" proxy 3 --host devbox --data \"{s}\"\n", .{data}),
            try std.fmt.bufPrint(want_buf[768..], "  ProxyCommand \"/usr/local/bin/ravine\" proxy 3 --host mini --data \"{s}\"\n", .{data}),
        }) |line| try testing.expect(std.mem.indexOf(u8, conf, line) != null);
        // The computer with no pinned host key has no entry, and no local proxy is named.
        try testing.expect(std.mem.indexOf(u8, conf, "try-bun") == null);
        try testing.expect(std.mem.indexOf(u8, conf, "ProxyUseFdpass yes") == null);
        var conf_buf: sys.PathBuf = undefined;
        try testing.expectEqual(@as(u32, 0o600), (try sys.stat(try sys.pathZ(&conf_buf, "{s}/{s}", .{ ssh_dir, conf_name }))).mode & 0o777);
    }

    // Asked again, the host lists `web` no more and has pinned `try-bun`: the pin of the one goes,
    // and its entry with it.
    const again = try std.fmt.bufPrint(&text_buf, form_line ++ "\n3 api ravine {s}\n5 try-bun ravine {s}\n", .{ api_key, web_key });
    try testing.expectEqual(Kept{ .computers = 2, .pinned = 2 }, try keep(testing.allocator, data, "devbox", again));
    var gone_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&gone_buf, "{s}/4.known_hosts", .{dir})));
    _ = try writeConf(testing.allocator, data, &.{ "devbox", "mini" }, "/usr/local/bin/ravine", null);
    {
        const conf = try readAll(ssh_dir, conf_name);
        defer testing.allocator.free(conf);
        try testing.expect(std.mem.indexOf(u8, conf, "Host web.devbox") == null);
        try testing.expect(std.mem.indexOf(u8, conf, "Host try-bun.devbox") != null);
    }

    // A listing that does not read changes nothing of what is kept.
    for ([_][]const u8{ "", form_line ++ "\n3 api ravine -\n3 api ravine -\n", form_line ++ "\n9 *.x ravine -\n" }) |bad| {
        if (keep(testing.allocator, data, "devbox", bad)) |_| return error.TestUnexpectedResult else |_| {}
        const listing = try readAll(dir, entries_name);
        defer testing.allocator.free(listing);
        try testing.expectEqualStrings(again, listing);
    }
    try testing.expectError(error.BadHost, keep(testing.allocator, data, "../x", form_line ++ "\n"));
    try testing.expectError(error.BadHost, keep(testing.allocator, data, "local", form_line ++ "\n"));

    // A host taken off the list has no entry, and nothing kept of it once it is forgotten.
    try forget(testing.allocator, data, "mini");
    try forget(testing.allocator, data, "mini");
    var mini_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try hostDir(&mini_buf, data, "mini")));
    try testing.expectEqual(Written{ .entries = 2, .unread = 0 }, try writeConf(testing.allocator, data, &.{"devbox"}, "/usr/local/bin/ravine", null));

    // A kept listing that no longer reads gives its host no entry, and is said.
    try sys.writeFileAtomic(dir, entries_name, "not a listing\n");
    try testing.expectEqual(Written{ .entries = 0, .unread = 1 }, try writeConf(testing.allocator, data, &.{"devbox"}, "/usr/local/bin/ravine", null));
    const empty = try readAll(ssh_dir, conf_name);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings(config.header, empty);
}

test "the entries are not written over a Host line of the user's settings that names a host's computer" {
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});
    try sys.mkdirPrivate(data);
    var key_buf: [hostkey.b64_len]u8 = undefined;
    var text_buf: [256]u8 = undefined;
    _ = try keep(testing.allocator, data, "devbox", try std.fmt.bufPrint(&text_buf, form_line ++ "\n3 api ravine {s}\n", .{try testKey(&key_buf, 3)}));
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{td.path()});
    {
        const fd = try sys.open(cfg, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "Host *.devbox\n  User me\n");
    }
    try testing.expectError(error.AliasCollision, writeConf(testing.allocator, data, &.{"devbox"}, "/usr/local/bin/ravine", cfg));
    var conf_buf: sys.PathBuf = undefined;
    const conf = try sys.pathZ(&conf_buf, "{s}/ssh/{s}", .{ data, conf_name });
    try testing.expectError(error.NotFound, sys.stat(conf));
    // A program or a data directory ssh would not read as one path is refused too.
    try testing.expectError(error.BadPath, writeConf(testing.allocator, data, &.{"devbox"}, "ravine", null));
    try testing.expectError(error.BadPath, writeConf(testing.allocator, "relative/data", &.{}, "/usr/local/bin/ravine", null));
    try testing.expectError(error.NotFound, sys.stat(conf));
}

test "saveCert stores 0600 per-server cert, writeConf emits CertificateFile, and forget cleans it up" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const data = td.path();

    var api_buf: [hostkey.b64_len]u8 = undefined;
    const api_key = try testKey(&api_buf, 3);
    var mini_buf: [hostkey.b64_len]u8 = undefined;
    const mini_key = try testKey(&mini_buf, 4);
    var said_buf: [256]u8 = undefined;
    _ = try keep(gpa, data, "devbox", try std.fmt.bufPrint(&said_buf, form_line ++ "\n3 api ravine {s}\n", .{api_key}));
    _ = try keep(gpa, data, "mini", try std.fmt.bufPrint(&said_buf, form_line ++ "\n7 web ravine {s}\n", .{mini_key}));

    var ca_data_buf: sys.PathBuf = undefined;
    const ca_data = try sys.pathZ(&ca_data_buf, "{s}/ca-host", .{td.path()});
    var subject = try keygen.generateFromSeed(gpa, @splat(0x41), 1, "mac-b");
    defer subject.deinit(gpa);
    const signed = try cert.signUserKey(gpa, ca_data, subject.public_line);
    defer gpa.free(signed);

    // No cert before saveCert.
    var pbuf: sys.PathBuf = undefined;
    try testing.expectEqual(@as(?[:0]const u8, null), try certPathIfPresent(&pbuf, data, "devbox"));

    try saveCert(gpa, data, "devbox", signed);
    const saved_path = (try certPathIfPresent(&pbuf, data, "devbox")).?;
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(saved_path)).mode & 0o777);
    var mini_pbuf: sys.PathBuf = undefined;
    try testing.expectEqual(@as(?[:0]const u8, null), try certPathIfPresent(&mini_pbuf, data, "mini"));

    // writeConf emits CertificateFile for devbox entries and omits it for mini entries.
    _ = try writeConf(gpa, data, &.{ "devbox", "mini" }, "/usr/local/bin/ravine", null);
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/ssh", .{data});
    const conf = try readAll(ssh_dir, conf_name);
    defer gpa.free(conf);
    const devbox_at = std.mem.indexOf(u8, conf, "\nHost api.devbox\n").?;
    const mini_at = std.mem.indexOf(u8, conf, "\nHost web.mini\n").?;
    const devbox_block = conf[devbox_at..mini_at];
    const mini_block = conf[mini_at..];
    var want_cert_buf: [1024]u8 = undefined;
    const want_cert = try std.fmt.bufPrint(&want_cert_buf, "  CertificateFile \"{s}\"\n", .{saved_path});
    try testing.expect(std.mem.indexOf(u8, devbox_block, want_cert) != null);
    try testing.expect(std.mem.indexOf(u8, mini_block, "CertificateFile") == null);

    // Bad cert input is refused.
    try testing.expectError(error.BadCert, saveCert(gpa, data, "devbox", "not-a-cert\n"));
    try testing.expectError(error.BadHost, saveCert(gpa, data, "../evil", signed));

    // forget removes id_ed25519-cert.pub along with entries and known_hosts and deletes the dir.
    try forget(gpa, data, "devbox");
    var dir_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try hostDir(&dir_buf, data, "devbox")));
}

test "a host pattern in a file the settings include keeps no computer of a server from its entry, nor the include from its place" {
    const include = @import("include.zig");
    const effective = @import("effective.zig");
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    var bufs: [4]sys.PathBuf = undefined;
    const data = try sys.pathZ(&bufs[0], "{s}/data", .{td.path()});
    const dot_ssh = try sys.pathZ(&bufs[1], "{s}/.ssh", .{td.path()});
    const more = try sys.pathZ(&bufs[2], "{s}/.ssh/config.d", .{td.path()});
    for ([_][:0]const u8{ data, dot_ssh, more }) |dir| try sys.mkdirPrivate(dir);
    try sys.writeFileAtomic(more, "work", "Host dev*\n  User deploy\n");
    const cfg = try sys.pathZ(&bufs[3], "{s}/config", .{dot_ssh});
    var text_buf: [1024]u8 = undefined;
    try sys.writeFileAtomic(dot_ssh, "config", try std.fmt.bufPrint(&text_buf, "Include {s}/*\n", .{more}));

    var key_buf: [hostkey.b64_len]u8 = undefined;
    const key = try testKey(&key_buf, 3);
    var list_buf: [512]u8 = undefined;
    _ = try keep(gpa, data, "devbox", try std.fmt.bufPrint(&list_buf, form_line ++ "\n3 api ravine {s}\n", .{key}));
    _ = try keep(gpa, data, "mini", try std.fmt.bufPrint(&list_buf, form_line ++ "\n4 dev ravine {s}\n", .{key}));
    try testing.expectEqual(Written{ .entries = 2, .unread = 0 }, try writeConf(gpa, data, &.{ "devbox", "mini" }, "/usr/local/bin/ravine", cfg));
    // SSH is turned on, off and on again. The entry comes first, so it is the one that counts.
    try testing.expect(try include.installRavine(gpa, cfg, data));
    try testing.expect(try include.uninstallRavine(gpa, cfg, data));
    try testing.expect(try include.installRavine(gpa, cfg, data));
    var out: [1 << 16]u8 = undefined;
    const said = try effective.run(gpa, &out, "/usr/bin/ssh", &.{ "-F", cfg, "dev.mini" });
    try testing.expect(std.mem.indexOf(u8, said, "proxy 4 --host mini") != null);
    try testing.expect(std.mem.indexOf(u8, said, "\nuser ravine\n") != null);

    // A name in the settings themselves is still the user's, and so is a computer of this machine's
    // in a file they include.
    try sys.writeFileAtomic(dot_ssh, "config", "Host dev*\n  User deploy\n");
    try testing.expectError(error.AliasCollision, writeConf(gpa, data, &.{ "devbox", "mini" }, "/usr/local/bin/ravine", cfg));
    try testing.expectError(error.AliasCollision, include.installRavine(gpa, cfg, data));
}

test "writeConf excludes computer.server aliases that collide with any registered server ssh_target address" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const data = td.path();

    // Register two servers: `prod` reaches `me@API.DEVBOX` (case-insensitively matching `api.devbox`),
    // and `devbox` itself reaches `me@10.0.0.2`.
    var reg: hosts.Registry = .init(gpa);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "me@10.0.0.2", .added_at_ns = 1 });
    try reg.add(.{ .name = "prod", .ssh_target = "me@API.DEVBOX", .added_at_ns = 2 });
    try reg.save(gpa, data);

    var k1_buf: [hostkey.b64_len]u8 = undefined;
    const k1 = try testKey(&k1_buf, 11);
    var k2_buf: [hostkey.b64_len]u8 = undefined;
    const k2 = try testKey(&k2_buf, 12);
    var list_buf: [512]u8 = undefined;
    _ = try keep(gpa, data, "devbox", try std.fmt.bufPrint(&list_buf, form_line ++ "\n3 api ravine {s}\n4 db ravine {s}\n", .{ k1, k2 }));

    const written = try writeConf(gpa, data, &.{ "devbox", "prod" }, "/usr/local/bin/ravine", null);
    try testing.expectEqual(Written{ .entries = 1, .unread = 0, .skipped = 1 }, written);

    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/ssh", .{data});
    const conf = try readAll(ssh_dir, conf_name);
    defer gpa.free(conf);
    try testing.expect(std.mem.indexOf(u8, conf, "\nHost db.devbox\n") != null);
    try testing.expect(std.mem.indexOf(u8, conf, "Host api.devbox") == null);

    // Partial hosts.json with one invalid entry still excludes aliases shadowing valid servers.
    try sys.writeFileAtomic(data, hosts.file_name,
        \\{"v":1,"hosts":[{"name":"Bad Name","ssh_target":"h","added_at_ns":1},{"name":"devbox","ssh_target":"me@10.0.0.2","added_at_ns":2},{"name":"prod","ssh_target":"me@API.DEVBOX","added_at_ns":3}]}
    );
    const partial = try writeConf(gpa, data, &.{ "devbox", "prod" }, "/usr/local/bin/ravine", null);
    try testing.expectEqual(Written{ .entries = 1, .unread = 0, .skipped = 1 }, partial);
    const partial_conf = try readAll(ssh_dir, conf_name);
    defer gpa.free(partial_conf);
    try testing.expect(std.mem.indexOf(u8, partial_conf, "\nHost db.devbox\n") != null);
    try testing.expect(std.mem.indexOf(u8, partial_conf, "Host api.devbox") == null);
}
