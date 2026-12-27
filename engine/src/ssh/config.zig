//! The file of managed SSH entries: one `Host` block for each computer, written whole by one
//! rename each time the list of computers changes and at each start (`agent-programs-reach-every-
//! computer`). The block is the part of the defence that holds in the Mac's own ssh: it turns
//! off every way in and every link back that an option can turn off, and it takes its first
//! value over the user's general settings, which come after it. What an option on the command
//! line can still turn on is `guard.zig`'s to refuse.
//!
//! A block is not written with `ClearAllForwardings yes`: a local forward (`-L`), which an editor
//! or T3 Code needs, carries nothing of the Mac into the computer, and no option clears only
//! the forwards that do. `ravine proxy` refuses those instead.
//!
//! A computer of another machine the user registered (`multi-host-fleet`) has a block too, under
//! `<computer>.<host>`. Its proxy is the same `ravine proxy`, run on this Mac with `--host`: it
//! checks the connection here, before anything reaches the other machine, and only then opens
//! the hop to it. The key it names is this Mac's own, which never leaves it, and the host key the
//! one pinned for that computer.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const names = @import("names.zig");
const include = @import("include.zig");

const sys = io.sys;
const Writer = std.Io.Writer;

/// What one computer's block is written from. Each text is checked by `render`.
pub const Entry = struct {
    /// What `ssh` is given to reach the computer: `main`, or `api.devbox` for a computer of the
    /// host `devbox`.
    alias: []const u8,
    /// The registered host the computer is on, the second half of its alias; null for a
    /// computer of this machine.
    host: ?[]const u8 = null,
    /// The user in the computer.
    user: []const u8,
    /// The private key ssh signs in with: this computer's own, or for a computer of another
    /// machine this Mac's (`{data}/base/id_ed25519`), which never leaves it.
    identity_file: []const u8,
    /// Optional OpenSSH user certificate file (`id_ed25519-cert.pub`) paired with `identity_file`.
    certificate_file: ?[]const u8 = null,
    /// The computer's own `known_hosts` file, which pins its host key.
    known_hosts_file: []const u8,
    /// The computer's id on its machine, which `ravine proxy` is given.
    computer: u64,

    /// Whether the alias is one of this entry's machine: a bare name for this one, and
    /// `<computer>.<host>` with that very host for another.
    fn aliasValid(e: *const Entry) bool {
        const host = e.host orelse return names.validAlias(e.alias);
        const parts = names.remoteParts(e.alias) orelse return false;
        return std.mem.eql(u8, parts.host, host);
    }
};

/// The most blocks one file holds.
pub const entries_max = 256;
/// The largest file `render` writes.
pub const text_max = 256 * 1024;

pub const RenderError = error{
    TooManyEntries,
    /// The alias, the user or a path is not a word `names.zig` takes: the entry named is the
    /// place of the first bad one.
    BadAlias,
    BadUser,
    BadPath,
    /// Two blocks with one alias: the second would never apply, and the first is not the one the
    /// owner meant.
    DuplicateAlias,
    BadComputer,
    /// The file does not fit the buffer.
    TooLarge,
};

/// What every file of entries begins with, and all a file with no entry holds.
pub const header = include.managed_header;

/// The options each block sets. Each is one an agent in the computer, or a command line, could
/// otherwise use to reach back into the Mac or to sign in by another way than the key.
///
/// ssh reads every block of its settings for every host, and stops at a name it does not know: an
/// option here that some ssh has not got would end `ssh` and `git push` to each of the user's other
/// hosts. So only those the oldest ssh Ravine runs beside knows are here: OpenSSH 8.9 on Linux, and on
/// a Mac the macOS OpenSSH options (`EnableEscapeCommandline` and `NoHostAuthenticationForProxyCommand`)
/// too. `IgnoreUnknown` cannot let a newer one pass: it counts only in a block that applies, and there
/// it takes the place of the user's own. On Linux, `EnableEscapeCommandline` and
/// `NoHostAuthenticationForProxyCommand` are off by default unless the user's settings or a command
/// line turn them on, which `guard.zig` refuses whenever ssh prints them.
pub const fixed_options = [_][]const u8{
    "IdentitiesOnly yes",
    "StrictHostKeyChecking yes",
    "GlobalKnownHostsFile /dev/null",
    "NoHostAuthenticationForLocalhost no",
    "PreferredAuthentications publickey",
    "PasswordAuthentication no",
    "KbdInteractiveAuthentication no",
    "PermitLocalCommand no",
    "PKCS11Provider none",
    "ForwardAgent no",
    "ForwardX11 no",
    "ForwardX11Trusted no",
    "ControlMaster no",
    "ControlPath none",
    "ControlPersist no",
    "IdentityAgent none",
    "AddKeysToAgent no",
    "UpdateHostKeys no",
    "GSSAPIDelegateCredentials no",
    "Tunnel no",
    "KnownHostsCommand none",
} ++ (if (builtin.os.tag == .macos) [_][]const u8{
    "EnableEscapeCommandline no",
    "NoHostAuthenticationForProxyCommand no",
} else [_][]const u8{});

/// What every block is written with.
pub const Options = struct {
    /// The path of the `ravine` program the entries run as their proxy.
    ravine: []const u8,
    /// The data directory the proxy is given with `--data`, when the engine does not run in the
    /// default one.
    data_dir: ?[]const u8 = null,
};

/// Writes the blocks of `entries` into `out`, and returns what was written.
pub fn render(out: []u8, opts: Options, entries: []const Entry) RenderError![]const u8 {
    if (!names.validPath(opts.ravine)) return error.BadPath;
    if (opts.data_dir) |d| if (!names.validPath(d)) return error.BadPath;
    if (entries.len > entries_max) return error.TooManyEntries;
    for (entries, 0..) |e, i| {
        if (!e.aliasValid()) return error.BadAlias;
        if (!names.validUser(e.user)) return error.BadUser;
        if (!names.validPath(e.identity_file) or !names.validPath(e.known_hosts_file)) return error.BadPath;
        if (e.certificate_file) |cf| if (!names.validPath(cf)) return error.BadPath;
        if (e.computer == 0) return error.BadComputer;
        for (entries[0..i]) |earlier| {
            if (std.ascii.eqlIgnoreCase(earlier.alias, e.alias)) return error.DuplicateAlias;
        }
    }
    var w: Writer = .fixed(out);
    write(&w, opts, entries) catch |err| switch (err) {
        error.WriteFailed => return error.TooLarge,
    };
    return w.buffered();
}

fn write(w: *Writer, opts: Options, entries: []const Entry) Writer.Error!void {
    try w.writeAll(header);
    for (entries) |e| {
        try w.print("\nHost {s}\n", .{e.alias});
        try w.print("  User {s}\n", .{e.user});
        try w.print("  HostKeyAlias ravine-{d}\n", .{e.computer});
        try w.print("  IdentityFile \"{s}\"\n", .{e.identity_file});
        if (e.certificate_file) |cf| try w.print("  CertificateFile \"{s}\"\n", .{cf});
        try w.print("  UserKnownHostsFile \"{s}\"\n", .{e.known_hosts_file});
        for (fixed_options) |line| try w.print("  {s}\n", .{line});
        try w.print("  ProxyCommand \"{s}\" proxy {d}", .{ opts.ravine, e.computer });
        if (e.host) |h| try w.print(" --host {s}", .{h});
        if (opts.data_dir) |d| try w.print(" --data \"{s}\"", .{d});
        // The proxy of a computer of another machine stays for the whole connection: it holds
        // the hop to that machine, relays through it, and ends it.
        try w.print("\n  ProxyUseFdpass {s}\n", .{if (e.host == null) "yes" else "no"});
        // A paused computer answers nothing until it is resumed, and ssh cannot tell it from one
        // that is gone: a connection is never ended for its silence. Written out, for one under
        // `Host *` in the user's settings would count here. A computer that is gone ends it all the
        // same: its machine closes the connection, and the proxy sees the end of a server.
        try w.writeAll("  ServerAliveInterval 0\n");
    }
}

/// `AliasCollision`: a `Host` line of the user's settings names a computer. `UserConfigUnsafe`:
/// the user's settings could not be read as safe to trust.
pub const WriteError = RenderError || error{ NameTooLong, WriteFailed, AliasCollision, UserConfigUnsafe, OutOfMemory };

/// Writes the managed entries as the file `name` in `dir`, in place of any file there: a new
/// file beside it, private to the user, flushed, renamed over it, and the directory flushed, so
/// that ssh reads the old file or the new one and never a part. `dir` is made, private to the
/// user, when it is not there; its parent must be.
pub fn writeManaged(gpa: std.mem.Allocator, dir: [:0]const u8, name: []const u8, buf: []u8, opts: Options, entries: []const Entry, user_config: ?[:0]const u8) WriteError!void {
    if (!names.validFileName(name)) return error.BadPath;
    const text = try render(buf, opts, entries);
    // A computer never takes the name of a host the user has a `Host` line for.
    if (user_config) |cfg| {
        // Those of this machine from the front, those of servers from the back.
        var given: [entries_max][]const u8 = undefined;
        var here: usize = 0;
        var servers_from: usize = given.len;
        for (entries) |e| {
            if (e.host == null) {
                given[here] = e.alias;
                here += 1;
            } else {
                servers_from -= 1;
                given[servers_from] = e.alias;
            }
        }
        include.checkEntries(gpa, cfg, given[0..here], given[servers_from..]) catch |err| switch (err) {
            error.AliasCollision => return error.AliasCollision,
            error.BadPath, error.NotRegular, error.NotYours, error.WritableByOthers, error.TooLarge, error.Busy => return error.UserConfigUnsafe,
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed, error.WriteFailed => return error.UserConfigUnsafe,
            error.NameTooLong => return error.NameTooLong,
        };
    }
    try sys.mkdirPrivate(dir);
    try sys.writeFileAtomic(dir, name, text);
}

const testing = std.testing;
const testdir = @import("io").testdir;

const sample_ravine: Options = .{ .ravine = "/usr/local/bin/ravine" };
fn sample(alias: []const u8, id: u64) Entry {
    return .{
        .alias = alias,
        .user = "polarzero",
        .identity_file = "/Users/me/Library/Application Support/Ravine/computers/1/ssh/id_ed25519",
        .known_hosts_file = "/Users/me/Library/Application Support/Ravine/computers/1/ssh/known_hosts",
        .computer = id,
    };
}

test "a block holds every option of the defence, the proxy and its descriptor passing" {
    var buf: [4096]u8 = undefined;
    const text = try render(&buf, sample_ravine, &.{sample("main", 1)});
    for (fixed_options) |line| {
        var want: [96]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, text, try std.fmt.bufPrint(&want, "  {s}\n", .{line})) != null);
    }
    for ([_][]const u8{
        "\nHost main\n",
        "  User polarzero\n",
        "  HostKeyAlias ravine-1\n",
        "  ProxyCommand \"/usr/local/bin/ravine\" proxy 1\n",
        "  ProxyUseFdpass yes\n",
        "  IdentityFile \"/Users/me/Library/Application Support/Ravine/computers/1/ssh/id_ed25519\"\n",
    }) |line| try testing.expect(std.mem.indexOf(u8, text, line) != null);
    // `-L` must keep working: nothing clears every forward.
    try testing.expect(std.mem.indexOf(u8, text, "ClearAllForwardings") == null);
    // Every line is a comment, blank, `Host`, or indented two spaces.
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        try testing.expect(l.len == 0 or l[0] == '#' or l[0] == ' ' or std.mem.startsWith(u8, l, "Host "));
    }
}

/// The options of a block that the oldest ssh the entries are read by knows: OpenSSH 8.9 on Linux, and
/// on a Mac the macOS OpenSSH options too.
const known_to_old_ssh = [_][]const u8{
    "User",                             "HostKeyAlias",              "IdentityFile",   "CertificateFile",
    "UserKnownHostsFile",               "GlobalKnownHostsFile",      "IdentitiesOnly", "StrictHostKeyChecking",
    "NoHostAuthenticationForLocalhost", "PreferredAuthentications",  "ProxyCommand",   "PasswordAuthentication",
    "KbdInteractiveAuthentication",     "PermitLocalCommand",        "PKCS11Provider", "ForwardAgent",
    "ForwardX11",                       "ForwardX11Trusted",         "ControlMaster",  "ControlPath",
    "ControlPersist",                   "IdentityAgent",             "AddKeysToAgent", "UpdateHostKeys",
    "ProxyUseFdpass",                   "GSSAPIDelegateCredentials", "Tunnel",         "ServerAliveInterval",
    "KnownHostsCommand",
} ++ (if (builtin.os.tag == .macos) [_][]const u8{
    "EnableEscapeCommandline",
    "NoHostAuthenticationForProxyCommand",
} else [_][]const u8{});

test "a block holds no option an older ssh stops at, for whatever host it is asked" {
    var buf: [8192]u8 = undefined;
    var remote = remoteSample("api.devbox", "devbox", 3);
    remote.certificate_file = "/Users/me/id_ed25519-cert.pub";
    const text = try render(&buf, sample_ravine, &.{ sample("main", 1), remote });
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  ")) continue;
        const name = line[2..std.mem.indexOfScalarPos(u8, line, 2, ' ').?];
        for (known_to_old_ssh) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else {
            std.debug.print("not of every ssh: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

fn remoteSample(alias: []const u8, host: []const u8, id: u64) Entry {
    return .{
        .alias = alias,
        .host = host,
        .user = "ravine",
        .identity_file = "/Users/me/Library/Application Support/Ravine/base/id_ed25519",
        .known_hosts_file = "/Users/me/Library/Application Support/Ravine/hosts/devbox/computers/3/known_hosts",
        .computer = id,
    };
}

test "a computer of another machine has a block whose proxy runs on this Mac, with the same defence" {
    var buf: [8192]u8 = undefined;
    const text = try render(&buf, .{ .ravine = "/usr/local/bin/ravine", .data_dir = "/Users/me/Library/Application Support/Ravine" }, &.{ sample("api", 3), remoteSample("api.devbox", "devbox", 3) });
    const local = std.mem.indexOf(u8, text, "\nHost api\n").?;
    const remote = std.mem.indexOf(u8, text, "\nHost api.devbox\n").?;
    try testing.expect(local < remote);
    const block = text[remote..];
    // Every option of the defence, as for a computer of this machine.
    for (fixed_options) |line| {
        var want: [96]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, block, try std.fmt.bufPrint(&want, "  {s}\n", .{line})) != null);
    }
    for ([_][]const u8{
        "  StrictHostKeyChecking yes\n",
        "  ForwardAgent no\n",
        // The proxy is this Mac's own program, told which host: no command of the other machine.
        "  ProxyCommand \"/usr/local/bin/ravine\" proxy 3 --host devbox --data \"/Users/me/Library/Application Support/Ravine\"\n",
        "  ProxyUseFdpass no\n",
        // This Mac's key, and the host key pinned for that computer.
        "  IdentityFile \"/Users/me/Library/Application Support/Ravine/base/id_ed25519\"\n",
        "  UserKnownHostsFile \"/Users/me/Library/Application Support/Ravine/hosts/devbox/computers/3/known_hosts\"\n",
    }) |line| try testing.expect(std.mem.indexOf(u8, block, line) != null);
    // The block of this machine's `api` names no host, and hands its descriptor over.
    const here = text[local..remote];
    try testing.expect(std.mem.indexOf(u8, here, "--host") == null);
    try testing.expect(std.mem.indexOf(u8, here, "  ProxyUseFdpass yes\n") != null);
    // Nothing of the block names the other machine's address or a command run there.
    try testing.expect(std.mem.indexOf(u8, block, "HostName") == null);
    try testing.expect(std.mem.indexOf(u8, block, "proxy-vm") == null);
}

test "a remote alias is the computer and its own host, and a hostile one never reaches the file" {
    var buf: [4096]u8 = undefined;
    // The same computer name on this machine and on two hosts: three aliases, none colliding.
    _ = try render(&buf, sample_ravine, &.{ sample("api", 1), remoteSample("api.devbox", "devbox", 1), remoteSample("api.mini", "mini", 1) });
    try testing.expectError(error.DuplicateAlias, render(&buf, sample_ravine, &.{ remoteSample("api.devbox", "devbox", 1), remoteSample("api.devbox", "devbox", 2) }));
    const bad = [_]Entry{
        // The alias names another host than the entry's.
        remoteSample("api.mini", "devbox", 1),
        // A bare name is this machine's, never a host's.
        remoteSample("api", "devbox", 1),
        // A dotted name is a host's, never this machine's.
        sample("api.devbox", 1),
        remoteSample("api.devbox.x", "devbox", 1),
        remoteSample("api.local", "local", 1),
        remoteSample("api.localhost", "localhost", 1),
        remoteSample("*.devbox", "devbox", 1),
        remoteSample("api.*", "*", 1),
        remoteSample("api.dev box", "dev box", 1),
        remoteSample("api.devbox\n  ProxyCommand evil", "devbox\n  ProxyCommand evil", 1),
        remoteSample("api.-oProxyCommand=x", "-oProxyCommand=x", 1),
        remoteSample("api.devbox --data /evil", "devbox --data /evil", 1),
    };
    for (bad) |e| try testing.expectError(error.BadAlias, render(&buf, sample_ravine, &.{e}));
}

test "several blocks are written in order, and an empty list writes only the header" {
    var buf: [8192]u8 = undefined;
    const text = try render(&buf, sample_ravine, &.{ sample("main", 1), sample("try-bun", 2) });
    const a = std.mem.indexOf(u8, text, "Host main\n").?;
    const b = std.mem.indexOf(u8, text, "Host try-bun\n").?;
    try testing.expect(a < b);
    try testing.expect(std.mem.indexOf(u8, text, "proxy 2\n") != null);
    const none = try render(&buf, sample_ravine, &.{});
    try testing.expect(std.mem.indexOf(u8, none, "Host") == null);
    try testing.expect(std.mem.startsWith(u8, none, "# Written by Ravine"));
}

test "a hostile name never reaches the file" {
    var buf: [4096]u8 = undefined;
    const hostile = [_][]const u8{
        "main\nProxyCommand evil",
        "main\rHost *",
        "main extra",
        "main\tx",
        "*",
        "ma?n",
        "!main",
        "main\"",
        "-oProxyCommand=x",
        "a%hb",
        "",
    };
    for (hostile) |alias| {
        try testing.expectError(error.BadAlias, render(&buf, sample_ravine, &.{sample(alias, 1)}));
    }
    var e = sample("main", 1);
    e.user = "root\nHost *";
    try testing.expectError(error.BadUser, render(&buf, sample_ravine, &.{e}));
    e = sample("main", 1);
    e.identity_file = "/x\"\n  ProxyCommand evil";
    try testing.expectError(error.BadPath, render(&buf, sample_ravine, &.{e}));
    e = sample("main", 1);
    e.known_hosts_file = "/a/%h/known";
    try testing.expectError(error.BadPath, render(&buf, sample_ravine, &.{e}));
    e = sample("main", 1);
    e.certificate_file = "/a\"\n  ProxyCommand evil";
    try testing.expectError(error.BadPath, render(&buf, sample_ravine, &.{e}));
    e = sample("main", 1);
    e.certificate_file = "relative-cert.pub";
    try testing.expectError(error.BadPath, render(&buf, sample_ravine, &.{e}));
    try testing.expectError(error.BadPath, render(&buf, .{ .ravine = "/bin/ravine $(id)" }, &.{sample("main", 1)}));
    try testing.expectError(error.BadPath, render(&buf, .{ .ravine = "ravine" }, &.{sample("main", 1)}));
    try testing.expectError(error.BadPath, render(&buf, .{ .ravine = "/bin/ravine", .data_dir = "/d\" --x \"" }, &.{sample("main", 1)}));
    try testing.expectError(error.BadPath, render(&buf, .{ .ravine = "/bin/ravine", .data_dir = "relative" }, &.{sample("main", 1)}));
    try testing.expectError(error.BadComputer, render(&buf, sample_ravine, &.{sample("main", 0)}));
    try testing.expectError(error.DuplicateAlias, render(&buf, sample_ravine, &.{ sample("main", 1), sample("main", 2) }));
    try testing.expectError(error.BadAlias, render(&buf, sample_ravine, &.{sample("Main", 1)}));
    try testing.expectError(error.BadAlias, render(&buf, sample_ravine, &.{sample("localhost", 1)}));
}

test "a list of entries too long, or a buffer too small, is refused" {
    var buf: [4096]u8 = undefined;
    try testing.expectError(error.TooLarge, render(buf[0..64], sample_ravine, &.{sample("main", 1)}));
    var many: [entries_max + 1]Entry = undefined;
    for (&many) |*m| m.* = sample("main", 1);
    try testing.expectError(error.TooManyEntries, render(&buf, sample_ravine, &many));
}

test "the entries file is written whole, private, and replaced by a rename" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/ssh", .{td.path()});
    var buf: [4096]u8 = undefined;
    try writeManaged(testing.allocator, dir, "ravine.conf", &buf, sample_ravine, &.{sample("main", 1)}, null);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/ravine.conf", .{dir});
    const info = try sys.stat(file);
    try testing.expectEqual(@as(u32, 0o600), info.mode & 0o777);
    const dinfo = try sys.stat(dir);
    try testing.expectEqual(@as(u32, 0o700), dinfo.mode & 0o777);
    const first = try sys.readFileAlloc(testing.allocator, file, 1 << 16);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "Host main\n") != null);

    // A second write replaces it whole, and leaves no other file in the directory.
    try writeManaged(testing.allocator, dir, "ravine.conf", &buf, sample_ravine, &.{sample("try-bun", 2)}, null);
    const second = try sys.readFileAlloc(testing.allocator, file, 1 << 16);
    defer testing.allocator.free(second);
    try testing.expect(std.mem.indexOf(u8, second, "Host main\n") == null);
    try testing.expect(std.mem.indexOf(u8, second, "Host try-bun\n") != null);
    const left = try sys.listDir(testing.allocator, dir);
    defer sys.freeNames(testing.allocator, left);
    try testing.expectEqual(@as(usize, 1), left.len);

    // A refused entry leaves the file as it was.
    try testing.expectError(error.BadAlias, writeManaged(testing.allocator, dir, "ravine.conf", &buf, sample_ravine, &.{sample("a b", 3)}, null));
    const third = try sys.readFileAlloc(testing.allocator, file, 1 << 16);
    defer testing.allocator.free(third);
    try testing.expectEqualStrings(second, third);
    try testing.expectError(error.BadPath, writeManaged(testing.allocator, dir, "../x", &buf, sample_ravine, &.{}, null));
    try sys.unlink(file);
    try sys.rmdir(dir);
}

test "the proxy is given the data directory when the engine runs in another" {
    var buf: [4096]u8 = undefined;
    const text = try render(&buf, .{ .ravine = "/usr/local/bin/ravine", .data_dir = "/Users/me/Library/Application Support/Ravine" }, &.{sample("main", 1)});
    try testing.expect(std.mem.indexOf(u8, text, "  ProxyCommand \"/usr/local/bin/ravine\" proxy 1 --data \"/Users/me/Library/Application Support/Ravine\"\n") != null);
    // Without one, the proxy finds the default, and the line ends at its id.
    const plain_text = try render(&buf, sample_ravine, &.{sample("main", 1)});
    try testing.expect(std.mem.indexOf(u8, plain_text, "proxy 1\n") != null);
    try testing.expect(std.mem.indexOf(u8, plain_text, "--data") == null);
}

test "the entries are not written over a Host line of the user's settings that names a computer" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/Ravine", .{td.path()});
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{td.path()});
    {
        const fd = try sys.open(cfg, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "Host prod\n  HostName prod.example.com\n");
    }
    var buf: [4096]u8 = undefined;
    try testing.expectError(error.AliasCollision, writeManaged(testing.allocator, dir, "ravine.conf", &buf, sample_ravine, &.{ sample("main", 1), sample("prod", 2) }, cfg));
    // Nothing was written, not even the directory.
    try testing.expectError(error.NotFound, sys.stat(dir));
    try writeManaged(testing.allocator, dir, "ravine.conf", &buf, sample_ravine, &.{ sample("main", 1), sample("try-bun", 2) }, cfg);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/ravine.conf", .{dir});
    _ = try sys.stat(file);
}

test "the entries are written when the user's settings are a link, and the names are checked through it" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/Ravine", .{td.path()});
    var target_buf: sys.PathBuf = undefined;
    const target = try sys.pathZ(&target_buf, "{s}/dotfiles-ssh-config", .{td.path()});
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{td.path()});
    {
        const fd = try sys.open(target, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "Host prod\n  HostName prod.example.com\n");
    }
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target.ptr, cfg.ptr));
    var buf: [4096]u8 = undefined;
    // A computer named as a host behind the link is a collision.
    try testing.expectError(error.AliasCollision, writeManaged(testing.allocator, dir, "ravine.conf", &buf, sample_ravine, &.{sample("prod", 2)}, cfg));
    try testing.expectError(error.NotFound, sys.stat(dir));
    // Otherwise the entries are written, and the link stays what it was.
    try writeManaged(testing.allocator, dir, "ravine.conf", &buf, sample_ravine, &.{sample("main", 1)}, cfg);
    try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(cfg)).kind);
    var file_buf: sys.PathBuf = undefined;
    _ = try sys.stat(try sys.pathZ(&file_buf, "{s}/ravine.conf", .{dir}));
}

test "a block with CertificateFile writes it right after IdentityFile, and omits it when null" {
    var buf: [4096]u8 = undefined;
    const plain_text = try render(&buf, sample_ravine, &.{remoteSample("api.devbox", "devbox", 3)});
    try testing.expect(std.mem.indexOf(u8, plain_text, "CertificateFile") == null);

    var with_cert = remoteSample("api.devbox", "devbox", 3);
    with_cert.certificate_file = "/Users/me/Library/Application Support/Ravine/ssh/remote/devbox/id_ed25519-cert.pub";
    const text = try render(&buf, sample_ravine, &.{with_cert});
    const want =
        "  IdentityFile \"/Users/me/Library/Application Support/Ravine/base/id_ed25519\"\n" ++
        "  CertificateFile \"/Users/me/Library/Application Support/Ravine/ssh/remote/devbox/id_ed25519-cert.pub\"\n" ++
        "  UserKnownHostsFile \"/Users/me/Library/Application Support/Ravine/hosts/devbox/computers/3/known_hosts\"\n";
    try testing.expect(std.mem.indexOf(u8, text, want) != null);
}

test "ssh never ends a connection to a computer for its silence, whatever the user's settings ask of other hosts" {
    var td = try testdir.make();
    defer td.remove();
    var conf_buf: [8192]u8 = undefined;
    const entries = try render(&conf_buf, sample_ravine, &.{ sample("main", 1), remoteSample("api.devbox", "devbox", 3) });
    var text_buf: [8192]u8 = undefined;
    try testdir.writeFile(td.path(), "config", try std.fmt.bufPrint(&text_buf, "{s}\nHost *\n  ServerAliveInterval 10\n  ServerAliveCountMax 2\n", .{entries}));
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{td.path()});
    // What the system's ssh would do, asked of itself. It connects to nothing.
    const effective = @import("effective.zig");
    const said = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(said);
    for ([_]struct { host: []const u8, every: []const u8 }{
        .{ .host = "main", .every = "\nserveraliveinterval 0\n" },
        .{ .host = "api.devbox", .every = "\nserveraliveinterval 0\n" },
        .{ .host = "example.com", .every = "\nserveraliveinterval 10\n" },
    }) |case| {
        const settings = try effective.run(testing.allocator, said, io.remote.ssh_default, &.{ "-F", file, case.host });
        try testing.expect(std.mem.indexOf(u8, settings, case.every) != null);
    }
}
