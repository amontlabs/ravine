//! Shared host SSH sync, entry cleanup and platform inspection used by both `ravine host`
//! (`command/host_ssh.zig`, `command/host.zig`) and `libravine_client` (`client/c.zig`), so the
//! Mac app and the CLI write the exact same `remote.conf`, pinned keys and refusals.

const std = @import("std");
const io = @import("io");
const cert = @import("cert.zig");
const clients = @import("clients.zig");
const fleet = @import("fleet.zig");
const include = @import("include.zig");

const sys = io.sys;
const hosts = io.hosts;
const remote = io.remote;

/// How an SSH session to a host is spawned.
pub const RunOpts = struct {
    ssh_path: [:0]const u8 = remote.ssh_default,
    connect_timeout_s: u16 = 10,
    /// Total deadline for the whole SSH command in milliseconds (`null` uses `remote.runBounded` default).
    total_timeout_ms: ?u32 = null,
};

/// What a command run on a host printed, and how it ended.
pub const Said = struct {
    text: []u8,
    /// Whether it printed more than was read: what was read is then no whole answer.
    cut: bool,
    /// Whether it was given its whole input.
    sent: bool,
    ended: remote.Ended,
    /// Its time passed before it ended.
    timed_out: bool = false,
};

/// How a command run on a host went.
pub const Went = enum { done, unreachable_host, failed };

pub fn wentOf(said: *const Said) Went {
    if (said.timed_out) return .unreachable_host;
    return switch (said.ended) {
        // ssh's own failure, 255, is a host that did not answer.
        .exited => |code| switch (code) {
            0 => if (said.cut or !said.sent) .failed else .done,
            255 => .unreachable_host,
            1...254 => .failed,
        },
        .signalled, .gone => .failed,
    };
}

/// The words of `<ravine> <words...> [--data <dir>]` as run on `h`, in `out`.
pub fn commandOn(out: *[6][]const u8, h: *const hosts.Host, words: []const []const u8) []const []const u8 {
    out[0] = h.remote_ravine_path orelse "ravine";
    var n: usize = 1;
    for (words) |word| {
        out[n] = word;
        n += 1;
    }
    if (h.remote_data_dir) |d| {
        out[n] = "--data";
        out[n + 1] = d;
        n += 2;
    }
    return out[0..n];
}

/// Runs `command` on the host `h` over ssh, gives it `input` on its standard input, and reads
/// what it prints, `max` bytes of it at most. Null when the session could not be started.
pub fn runOn(
    gpa: std.mem.Allocator,
    opts: RunOpts,
    h: *const hosts.Host,
    command: []const []const u8,
    input: []const u8,
    max: usize,
) error{OutOfMemory}!?Said {
    const ran = try session(gpa, opts, h.ssh_target, command, .{ .input = input, .stdout_max = max }) orelse return null;
    // Nothing of its standard error was asked for: only the output is held.
    std.debug.assert(ran.stderr.len == 0);
    return .{ .text = ran.stdout, .cut = ran.cut, .sent = ran.sent and !ran.timed_out, .ended = ran.ended, .timed_out = ran.timed_out };
}

/// `remote.runBounded` with the ssh and the times of `opts`.
fn session(gpa: std.mem.Allocator, opts: RunOpts, target: []const u8, command: []const []const u8, bounds: remote.BoundedOpts) error{OutOfMemory}!?remote.BoundedResult {
    var timed = bounds;
    timed.connect_timeout_s = opts.connect_timeout_s;
    timed.total_timeout_ms = opts.total_timeout_ms;
    return remote.runBounded(gpa, opts.ssh_path, target, command, timed);
}

/// What `uname -sm` answered on a host: the first two words, in lowercase.
pub const Uname = struct {
    os_buf: [hosts.meta_max]u8 = undefined,
    os_len: usize = 0,
    arch_buf: [hosts.meta_max]u8 = undefined,
    arch_len: usize = 0,

    pub fn os(self: *const Uname) ?[]const u8 {
        return if (self.os_len == 0) null else self.os_buf[0..self.os_len];
    }

    pub fn arch(self: *const Uname) ?[]const u8 {
        return if (self.arch_len == 0) null else self.arch_buf[0..self.arch_len];
    }

    /// A word the list of hosts does not take is not kept.
    fn keep(buf: *[hosts.meta_max]u8, word: []const u8) usize {
        if (!hosts.validMeta(word)) return 0;
        for (word, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
        return word.len;
    }
};

/// Runs `uname -sm` on `ssh_target` over ssh. Null when ssh reaches no host or fails.
pub fn probePlatform(opts: RunOpts, ssh_target: []const u8) ?Uname {
    const gpa = std.heap.page_allocator;
    const ran = (session(gpa, opts, ssh_target, &.{ "uname", "-sm" }, .{ .stdout_max = 128 + remote.greeting_max }) catch return null) orelse return null;
    defer ran.deinit(gpa);
    // The answer comes last: of one cut short it is not there.
    if (ran.timed_out or ran.cut) return null;
    switch (ran.ended) {
        .exited => |code| if (code != 0) return null,
        .signalled, .gone => return null,
    }
    var out: Uname = .{};
    // The answer is the last line. What a shell printed before it may have no end of line, as what
    // sets a terminal's title, which ends with a control character.
    const text = std.mem.trimEnd(u8, ran.stdout, "\r\n");
    var from = text.len;
    while (from > 0 and !std.ascii.isControl(text[from - 1])) from -= 1;
    var words = std.mem.tokenizeScalar(u8, text[from..], ' ');
    if (words.next()) |first| out.os_len = Uname.keep(&out.os_buf, first);
    if (words.next()) |second| out.arch_len = Uname.keep(&out.arch_buf, second);
    return out;
}

/// Ensures this machine has its SSH identity in `{real_data}/base/` and writes the public key
/// line ending in `'\n'` into `buf`.
pub fn ensureIdentityLine(gpa: std.mem.Allocator, real_data: []const u8, buf: *[clients.line_len + 1]u8) clients.IdentityError![]const u8 {
    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{real_data});
    const key = try clients.ensureIdentity(gpa, base, buf[0..clients.line_len]);
    buf[key.len] = '\n';
    return buf[0 .. key.len + 1];
}

/// Outcome of signing this machine's public key with a remote server's SSH user CA.
pub const SignKeyResult = enum {
    /// Server returned a valid certificate, which passed strict verification and was saved.
    signed,
    /// Remote `ravine` exited non-zero (for example an older version without `server sign-key`).
    unsupported,
    spawn_failed,
    unreachable_host,
    /// Server returned an invalid, tampered, or unsafe certificate, or the stream failed.
    refused,
    write_failed,
    /// The server is no more the one registered under this name: the certificate was not saved.
    unregistered,
};

/// Whether `h` is still the server registered under its name in `real_data`, its address, its data
/// directory and the time it was added being those of the list. An error when the list cannot tell.
fn registered(gpa: std.mem.Allocator, real_data: []const u8, h: *const hosts.Host) error{ WriteFailed, NameTooLong, OutOfMemory }!bool {
    var list = hosts.Registry.load(gpa, real_data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong => return error.NameTooLong,
        error.Damaged, error.ReadFailed => return error.WriteFailed,
    };
    defer list.deinit();
    const now = list.find(h.name) orelse return false;
    const same_data = if (now.remote_data_dir) |a| if (h.remote_data_dir) |b| std.mem.eql(u8, a, b) else false else h.remote_data_dir == null;
    return same_data and now.added_at_ns == h.added_at_ns and std.mem.eql(u8, now.ssh_target, h.ssh_target);
}

/// What a server said, being kept in this machine's entries. They are locked meanwhile, and a
/// server's removal takes the lock too, after it is off the list: what is kept of one that is no
/// more is either not kept here or removed there.
const Keeping = struct {
    gpa: std.mem.Allocator,
    real_data: []const u8,
    h: *const hosts.Host,
    lock: sys.FileLock,

    const Error = error{ Unregistered, WriteFailed, NameTooLong, OutOfMemory };

    /// Refused when `h` is not registered any more as it was. The caller releases `lock`.
    fn begin(gpa: std.mem.Allocator, real_data: []const u8, h: *const hosts.Host) Error!Keeping {
        var lock = try fleet.lockEntries(real_data);
        errdefer lock.release();
        if (!try registered(gpa, real_data, h)) return error.Unregistered;
        return .{ .gpa = gpa, .real_data = real_data, .h = h, .lock = lock };
    }

    /// Once it is kept: a server taken off the list since `begin` has it removed again.
    fn end(self: *const Keeping) Error!void {
        if (try registered(self.gpa, self.real_data, self.h)) return;
        fleet.forgetLocked(self.gpa, self.real_data, self.h.name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NameTooLong => return error.NameTooLong,
            error.BadHost, error.WriteFailed, error.ReadFailed => return error.WriteFailed,
        };
        return error.Unregistered;
    }
};

/// Returns true only when `ravine server sign-key` failed because the remote server runs an
/// older `ravine` without `server sign-key` (or exited 127), or has a base image that trusts no key
/// it could sign with. Real CA errors (damaged/untrusted/
/// busy CA or generic exit 2) return false so sync never silently downgrades to `authorize-key`.
fn isUnsupportedSignKey(code: u8, stderr: []const u8) bool {
    if (code == 127) return true;
    const has = std.ascii.findIgnoreCase;
    for ([_][]const u8{
        "there is no group",
        "has no action",
        "unknown command",
        "unknown subcommand",
        "unrecognized command",
        "unrecognized subcommand",
        cert.image_trusts_none,
    }) |said| {
        if (has(stderr, said) != null) return true;
    }
    return has(stderr, "takes one of:") != null and has(stderr, "sign-key") == null;
}

/// Signs `key_line` via `ravine server sign-key [--data <remote_data>]` on `h`, strictly verifies
/// the returned certificate against `key_line`, and saves it to
/// `{real_data}/ssh/remote/<host>/id_ed25519-cert.pub`.
pub fn signKeyOnHost(
    gpa: std.mem.Allocator,
    opts: RunOpts,
    real_data: []const u8,
    h: *const hosts.Host,
    key_line: []const u8,
) error{OutOfMemory}!SignKeyResult {
    var words: [6][]const u8 = undefined;
    const said = try session(gpa, opts, h.ssh_target, commandOn(&words, h, &.{ "server", "sign-key" }), .{
        .input = key_line,
        .stdout_max = cert.cert_line_max + remote.greeting_max,
        .stderr_max = 4096,
    }) orelse return .spawn_failed;
    defer said.deinit(gpa);
    if (said.timed_out) return .unreachable_host;
    switch (said.ended) {
        .exited => |code| switch (code) {
            0 => {
                if (said.cut or !said.sent) return .refused;
                const line = remote.afterGreeting(said.stdout, cert.cert_type_name ++ " ");
                cert.verifyClientCert(gpa, line, key_line, null) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadCert,
                    error.BadSubjectKey,
                    error.BadCaKey,
                    error.SubjectMismatch,
                    error.CaMismatch,
                    error.BadCertType,
                    error.BadPrincipals,
                    error.BadValidity,
                    error.BadCriticalOptions,
                    error.BadExtensions,
                    error.BadSignature,
                    => return .refused,
                };
                saveCertOf(gpa, real_data, h, line) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unregistered => return .unregistered,
                    error.BadHost, error.BadCert, error.WriteFailed, error.NameTooLong => return .write_failed,
                };
                return .signed;
            },
            255 => return .unreachable_host,
            1...254 => return if (isUnsupportedSignKey(code, said.stderr)) .unsupported else .refused,
        },
        .signalled, .gone => return .refused,
    }
}

fn saveCertOf(gpa: std.mem.Allocator, real_data: []const u8, h: *const hosts.Host, line: []const u8) (Keeping.Error || fleet.CertError)!void {
    var keeping = try Keeping.begin(gpa, real_data, h);
    defer keeping.lock.release();
    try fleet.saveCert(gpa, real_data, h.name, line);
    try keeping.end();
}

fn removeCertOf(gpa: std.mem.Allocator, real_data: []const u8, h: *const hosts.Host) (Keeping.Error || error{BadHost})!void {
    var keeping = try Keeping.begin(gpa, real_data, h);
    defer keeping.lock.release();
    try fleet.removeCert(real_data, h.name);
}

fn keepOf(gpa: std.mem.Allocator, real_data: []const u8, h: *const hosts.Host, listing: []const u8) (Keeping.Error || fleet.KeepError)!fleet.Kept {
    var keeping = try Keeping.begin(gpa, real_data, h);
    defer keeping.lock.release();
    const kept = try fleet.keep(gpa, real_data, h.name, listing);
    try keeping.end();
    return kept;
}

/// What syncing one host over SSH produced.
pub const HostSyncResult = union(enum) {
    done: struct {
        kept: fleet.Kept,
        /// Status message describing how this machine's key was authorized or signed; owned by caller.
        authorize_text: []u8,
        /// True when the server signed this machine's key with its SSH user CA.
        cert_signed: bool = false,
    },
    spawn_failed,
    unreachable_host,
    authorize_failed,
    entries_failed,
    unknown_form,
    damaged_listing,
    write_failed,
    /// The server is no more the one registered under this name: nothing more of it was kept.
    unregistered,
};

/// Signs this machine's public key `key_line` with `h`'s SSH user CA via `ravine server sign-key`
/// (falling back to `ravine host authorize-key` on older servers without `server sign-key`),
/// fetches `ssh-entries`, keeps what `h` listed in `{real_data}/ssh/remote/<host>/`, and ensures
/// `{real_data}/ssh/ravine.conf` is in place. Nothing is kept of a server that is no more the one
/// `h` names once it answered.
pub fn syncHost(
    gpa: std.mem.Allocator,
    opts: RunOpts,
    real_data: []const u8,
    h: *const hosts.Host,
    key_line: []const u8,
) error{OutOfMemory}!HostSyncResult {
    var words: [6][]const u8 = undefined;
    // What the host said of the key: handed to the caller with a sync that is done.
    var auth_text: ?[]u8 = null;
    defer if (auth_text) |text| gpa.free(text);
    const signing = try signKeyOnHost(gpa, opts, real_data, h, key_line);
    switch (signing) {
        .signed => auth_text = try gpa.dupe(u8, "Signed SSH key with server CA.\n"),
        .spawn_failed => return .spawn_failed,
        .unreachable_host => return .unreachable_host,
        .refused => return .authorize_failed,
        .write_failed => return .write_failed,
        .unregistered => return .unregistered,
        .unsupported => {
            const said = try runOn(gpa, opts, h, commandOn(&words, h, &.{ "host", "authorize-key" }), key_line, 4096 + remote.greeting_max) orelse return .spawn_failed;
            auth_text = said.text;
            switch (wentOf(&said)) {
                .done => {},
                .unreachable_host => return .unreachable_host,
                .failed => return .authorize_failed,
            }
            removeCertOf(gpa, real_data, h) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unregistered => return .unregistered,
                error.BadHost, error.WriteFailed, error.NameTooLong => return .write_failed,
            };
        },
    }

    const entries = try runOn(gpa, opts, h, commandOn(&words, h, &.{"ssh-entries"}), "", fleet.listing_max + remote.greeting_max) orelse return .spawn_failed;
    defer gpa.free(entries.text);
    switch (wentOf(&entries)) {
        .done => {},
        .unreachable_host => return .unreachable_host,
        .failed => return .entries_failed,
    }
    const kept = keepOf(gpa, real_data, h, remote.afterGreeting(entries.text, fleet.form_line ++ "\n")) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unregistered => .unregistered,
        error.UnknownForm => .unknown_form,
        error.Damaged, error.TooMany => .damaged_listing,
        error.BadHost, error.WriteFailed, error.ReadFailed, error.NameTooLong => .write_failed,
    };
    include.ensureRavineConf(gpa, real_data) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadPath, error.WriteFailed, error.NameTooLong => .write_failed,
    };
    const authorize_text = auth_text.?;
    auth_text = null;
    return .{ .done = .{ .kept = kept, .authorize_text = authorize_text, .cert_signed = signing == .signed } };
}

/// Writes `{real_data}/ssh/remote.conf` for every registered host (optionally excluding
/// `skip_host`) and ensures `{real_data}/ssh/ravine.conf` is in place. The hosts are those of
/// `hosts.json` as it is now: `registry` was read before a session that took a while, and a host
/// may have come or gone since. It is used as it is when there is no file, or none that reads.
pub fn writeRemoteConf(
    gpa: std.mem.Allocator,
    real_data: []const u8,
    registry: *const hosts.Registry,
    skip_host: ?[]const u8,
    ravine_path: []const u8,
    user_config: ?[:0]const u8,
) fleet.ConfError!fleet.Written {
    // Of two runs, the last to write has read what both kept.
    var lock = try fleet.lockEntries(real_data);
    defer lock.release();

    var path_buf: sys.PathBuf = undefined;
    var current: ?hosts.Registry = if (sys.stat(try sys.pathZ(&path_buf, "{s}/{s}", .{ real_data, hosts.file_name }))) |_|
        hosts.Registry.load(gpa, real_data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => null,
        }
    else |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => null,
    };
    defer if (current) |*read| read.deinit();
    const listed = if (current) |*read| read.hosts.items else registry.hosts.items;
    var names: [hosts.hosts_max][]const u8 = undefined;
    var n: usize = 0;
    for (listed) |*h| {
        if (skip_host) |skip| if (std.mem.eql(u8, h.name, skip)) continue;
        names[n] = h.name;
        n += 1;
    }
    const written = try fleet.writeConf(gpa, real_data, names[0..n], ravine_path, user_config);
    try include.ensureRavineConf(gpa, real_data);
    return written;
}

const testing = std.testing;
const testdir = @import("io").testdir;

const writeFixtureFile = testdir.writeFile;
const runCasesParallel = testdir.runCasesParallel;

/// Makes `h` the one server registered in `data`.
fn register(gpa: std.mem.Allocator, data: []const u8, h: *const hosts.Host) !void {
    var reg: hosts.Registry = .init(gpa);
    defer reg.deinit();
    try reg.add(h.*);
    try reg.save(gpa, data);
}

test "commandOn uses configured remote_ravine_path and remote_data_dir when set" {
    var words: [6][]const u8 = undefined;
    const plain: hosts.Host = .{ .name = "devbox", .ssh_target = "me@devbox", .added_at_ns = 1 };
    const w1 = commandOn(&words, &plain, &.{"ssh-entries"});
    try testing.expectEqual(@as(usize, 2), w1.len);
    try testing.expectEqualStrings("ravine", w1[0]);
    try testing.expectEqualStrings("ssh-entries", w1[1]);

    const custom: hosts.Host = .{
        .name = "devbox",
        .ssh_target = "me@devbox",
        .remote_data_dir = "/srv/ravine",
        .remote_ravine_path = "/home/u/.local/bin/ravine",
        .added_at_ns = 1,
    };
    const w2 = commandOn(&words, &custom, &.{ "host", "authorize-key" });
    try testing.expectEqual(@as(usize, 5), w2.len);
    try testing.expectEqualStrings("/home/u/.local/bin/ravine", w2[0]);
    try testing.expectEqualStrings("host", w2[1]);
    try testing.expectEqualStrings("authorize-key", w2[2]);
    try testing.expectEqualStrings("--data", w2[3]);
    try testing.expectEqualStrings("/srv/ravine", w2[4]);
}

test "probePlatform parses uname -sm in lowercase and returns null on failure" {
    var td = try testdir.make();
    defer td.remove();
    var ok_buf: sys.PathBuf = undefined;
    const ok_ssh = try remote.writeFakeSsh(td.path(), "ssh-mac", "echo 'Darwin arm64'", &ok_buf);
    const mac = probePlatform(.{ .ssh_path = ok_ssh }, "me@mini").?;
    try testing.expectEqualStrings("darwin", mac.os().?);
    try testing.expectEqualStrings("arm64", mac.arch().?);

    // A word the list of hosts takes no server by is not kept, and the other one is.
    var evil_buf: sys.PathBuf = undefined;
    const evil_ssh = try remote.writeFakeSsh(td.path(), "ssh-evil", "echo 'Linux x86_64!'", &evil_buf);
    const evil = probePlatform(.{ .ssh_path = evil_ssh }, "me@evil").?;
    try testing.expectEqualStrings("linux", evil.os().?);
    try testing.expectEqual(null, evil.arch());

    // A shell that greets every command, and one that sets a terminal's title.
    for ([_][]const u8{ "echo 'Welcome to mini, a Mac'", "printf '\\033]0;mini a b\\007'" }, 0..) |greets, i| {
        var name_buf: [16]u8 = undefined;
        var body_buf: [128]u8 = undefined;
        var greet_buf: sys.PathBuf = undefined;
        const greeting = try remote.writeFakeSsh(td.path(), try std.fmt.bufPrint(&name_buf, "ssh-greet-{d}", .{i}), try std.fmt.bufPrint(&body_buf, "{s}\necho 'Darwin arm64'", .{greets}), &greet_buf);
        const greeted = probePlatform(.{ .ssh_path = greeting }, "me@mini").?;
        try testing.expectEqualStrings("darwin", greeted.os() orelse "");
        try testing.expectEqualStrings("arm64", greeted.arch() orelse "");
    }

    var fail_buf: sys.PathBuf = undefined;
    const fail_ssh = try remote.writeFakeSsh(td.path(), "ssh-fail", "exit 255", &fail_buf);
    try testing.expect(probePlatform(.{ .ssh_path = fail_ssh }, "me@mini") == null);
}

const keygen = @import("keygen.zig");

test "syncHost signs second Mac key via server sign-key, verifies and saves cert, ensures ravine.conf, and writeRemoteConf emits CertificateFile" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();

    var mac_b_buf: sys.PathBuf = undefined;
    const mac_b_data = try sys.pathZ(&mac_b_buf, "{s}/mac-b", .{td.path()});
    try sys.mkdirPrivate(mac_b_data);
    var srv_buf: sys.PathBuf = undefined;
    const srv_data = try sys.pathZ(&srv_buf, "{s}/server", .{td.path()});
    try sys.mkdirPrivate(srv_data);

    // Ensure Mac B's SSH identity and pre-sign it using the server's real user CA.
    var key_buf: [clients.line_len + 1]u8 = undefined;
    const key_line = try ensureIdentityLine(gpa, mac_b_data, &key_buf);
    const signed_cert = try cert.signUserKey(gpa, srv_data, key_line);
    defer gpa.free(signed_cert);
    try writeFixtureFile(srv_data, "cert.out", signed_cert);

    var host_pair = try keygen.generateFromSeed(gpa, @splat(0x51), 1, "");
    defer host_pair.deinit(gpa);
    const host_key = clients.keyOf(host_pair.public_line).?;
    var listing_buf: [512]u8 = undefined;
    const listing = try std.fmt.bufPrint(&listing_buf, fleet.form_line ++ "\n3 api ravine {s}\n", .{host_key});
    try writeFixtureFile(srv_data, "listing.out", listing);

    var body_buf: [2048]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\echo "$*" >> "{0s}/calls"
        \\case "$2:$3" in
        \\  server:sign-key) cat > "{0s}/received.pub"; cat "{0s}/cert.out" ;;
        \\  ssh-entries:*) cat "{0s}/listing.out" ;;
        \\  *) exit 2 ;;
        \\esac
    , .{srv_data});
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(td.path(), "ssh-ca", body, &ssh_buf);

    const h: hosts.Host = .{
        .name = "devbox",
        .ssh_target = "me@devbox",
        .remote_data_dir = "/srv/ravine",
        .added_at_ns = 1,
    };
    try register(gpa, mac_b_data, &h);
    const res = try syncHost(gpa, .{ .ssh_path = fake_ssh }, mac_b_data, &h, key_line);
    switch (res) {
        .done => |done| {
            defer gpa.free(done.authorize_text);
            try testing.expect(done.cert_signed);
            try testing.expectEqual(@as(usize, 1), done.kept.computers);
            try testing.expectEqual(@as(usize, 1), done.kept.pinned);
        },
        else => return error.TestUnexpectedResult,
    }

    // Verify exact commands and stdin sent to server.
    var calls_buf: sys.PathBuf = undefined;
    const calls = try sys.readFileAlloc(gpa, try sys.pathZ(&calls_buf, "{s}/calls", .{srv_data}), 4096);
    defer gpa.free(calls);
    try testing.expectEqualStrings("ravine server sign-key --data /srv/ravine\nravine ssh-entries --data /srv/ravine\n", calls);
    var recv_buf: sys.PathBuf = undefined;
    const recv = try sys.readFileAlloc(gpa, try sys.pathZ(&recv_buf, "{s}/received.pub", .{srv_data}), 4096);
    defer gpa.free(recv);
    try testing.expectEqualStrings(key_line, recv);

    // Verify cert saved at 0o600 and passes verification against Mac B + server CA.
    var cert_path_buf: sys.PathBuf = undefined;
    const saved_cert_path = (try fleet.certPathIfPresent(&cert_path_buf, mac_b_data, "devbox")).?;
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(saved_cert_path)).mode & 0o777);
    const saved_cert = try sys.readFileAlloc(gpa, saved_cert_path, cert.cert_line_max);
    defer gpa.free(saved_cert);
    var ca = try cert.ensureCa(gpa, srv_data);
    defer ca.deinit(gpa);
    try cert.verifyClientCert(gpa, saved_cert, key_line, ca.public_line);

    // Verify ravine.conf was created and writeRemoteConf emits CertificateFile.
    var ravine_conf_buf: sys.PathBuf = undefined;
    _ = try sys.stat(try sys.pathZ(&ravine_conf_buf, "{s}/ssh/{s}", .{ mac_b_data, include.ravine_conf_name }));

    var reg: hosts.Registry = .init(gpa);
    defer reg.deinit();
    try reg.add(h);
    const written = try writeRemoteConf(gpa, mac_b_data, &reg, null, "/usr/local/bin/ravine", null);
    try testing.expectEqual(@as(usize, 1), written.entries);
    var conf_buf: sys.PathBuf = undefined;
    const conf = try sys.readFileAlloc(gpa, try sys.pathZ(&conf_buf, "{s}/ssh/{s}", .{ mac_b_data, fleet.conf_name }), 16384);
    defer gpa.free(conf);
    var want_buf: [1024]u8 = undefined;
    const want_cert = try std.fmt.bufPrint(&want_buf, "  CertificateFile \"{s}\"\n", .{saved_cert_path});
    try testing.expect(std.mem.indexOf(u8, conf, want_cert) != null);
}

test "a server whose shell greets every command still signs the key and lists its computers" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/mac", .{td.path()});
    var srv_buf: sys.PathBuf = undefined;
    const srv = try sys.pathZ(&srv_buf, "{s}/server", .{td.path()});
    for ([_][:0]const u8{ data, srv }) |dir| try sys.mkdirPrivate(dir);
    var key_buf: [clients.line_len + 1]u8 = undefined;
    const key_line = try ensureIdentityLine(gpa, data, &key_buf);
    const signed_cert = try cert.signUserKey(gpa, srv, key_line);
    defer gpa.free(signed_cert);
    try writeFixtureFile(srv, "cert.out", signed_cert);
    var host_pair = try keygen.generateFromSeed(gpa, @splat(0x51), 1, "");
    defer host_pair.deinit(gpa);
    var listing_buf: [512]u8 = undefined;
    try writeFixtureFile(srv, "listing.out", try std.fmt.bufPrint(&listing_buf, fleet.form_line ++ "\n3 api ravine {s}\n", .{clients.keyOf(host_pair.public_line).?}));
    // A line, then a terminal's title, which has no end of line.
    var body_buf: [2048]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\printf 'Welcome to devbox\n\033]0;devbox\007'
        \\case "$2:$3" in
        \\  server:sign-key) cat >/dev/null; cat "{0s}/cert.out" ;;
        \\  ssh-entries:*) cat "{0s}/listing.out" ;;
        \\  *) exit 2 ;;
        \\esac
    , .{srv});
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(td.path(), "ssh", body, &ssh_buf);
    const h: hosts.Host = .{ .name = "devbox", .ssh_target = "me@devbox", .added_at_ns = 1 };
    try register(gpa, data, &h);
    switch (try syncHost(gpa, .{ .ssh_path = fake_ssh }, data, &h, key_line)) {
        .done => |done| {
            defer gpa.free(done.authorize_text);
            try testing.expect(done.cert_signed);
            try testing.expectEqual(@as(usize, 1), done.kept.pinned);
        },
        else => |other| {
            std.debug.print("synced: {t}\n", .{other});
            return error.TestUnexpectedResult;
        },
    }
    // What is kept is the certificate alone.
    var cert_buf: sys.PathBuf = undefined;
    const saved = try sys.readFileAlloc(gpa, (try fleet.certPathIfPresent(&cert_buf, data, "devbox")).?, cert.cert_line_max);
    defer gpa.free(saved);
    try testing.expectEqualStrings(signed_cert, saved);
}

test "syncHost refuses tampered or wrong-subject certificate from a hostile server without fallback" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();

    var mac_b_buf: sys.PathBuf = undefined;
    const mac_b_data = try sys.pathZ(&mac_b_buf, "{s}/mac-b", .{td.path()});
    try sys.mkdirPrivate(mac_b_data);
    var srv_buf: sys.PathBuf = undefined;
    const srv_data = try sys.pathZ(&srv_buf, "{s}/server", .{td.path()});
    try sys.mkdirPrivate(srv_data);

    var key_buf: [clients.line_len + 1]u8 = undefined;
    const key_line = try ensureIdentityLine(gpa, mac_b_data, &key_buf);

    // Case 1: cert signed for a DIFFERENT subject key.
    var other = try keygen.generateFromSeed(gpa, @splat(0x73), 1, "attacker");
    defer other.deinit(gpa);
    const wrong_subject_cert = try cert.signUserKey(gpa, srv_data, other.public_line);
    defer gpa.free(wrong_subject_cert);

    // Case 2: valid cert with one bit flipped in signature.
    const valid_cert = try cert.signUserKey(gpa, srv_data, key_line);
    defer gpa.free(valid_cert);
    const tampered_cert = try gpa.dupe(u8, valid_cert);
    defer gpa.free(tampered_cert);
    const space1 = std.mem.indexOfScalar(u8, tampered_cert, ' ').?;
    const space2 = std.mem.indexOfScalarPos(u8, tampered_cert, space1 + 1, ' ').?;
    const mid = space2 - 4;
    tampered_cert[mid] = if (tampered_cert[mid] == 'A') 'B' else 'A';

    const h: hosts.Host = .{ .name = "evil", .ssh_target = "me@evil", .added_at_ns = 1 };
    const bad_certs = [_][]const u8{
        wrong_subject_cert,
        tampered_cert,
        "ssh-ed25519-cert-v01@openssh.com not-base64!!\n",
    };
    const Ctx = struct {
        td_path: [:0]const u8,
        srv_data: [:0]const u8,
        key_line: []const u8,
        host: *const hosts.Host,
        bad_certs: []const []const u8,
    };
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, ctx: Ctx) !void {
            var mac_dir_buf: sys.PathBuf = undefined;
            const case_mac_data = try sys.pathZ(&mac_dir_buf, "{s}/mac-b-{d}", .{ ctx.td_path, idx });
            try sys.mkdirPrivate(case_mac_data);
            var cert_name_buf: [32]u8 = undefined;
            const cert_name = try std.fmt.bufPrint(&cert_name_buf, "bad-{d}.cert", .{idx});
            try writeFixtureFile(ctx.srv_data, cert_name, ctx.bad_certs[idx]);
            var calls_name_buf: [32]u8 = undefined;
            const calls_name = try std.fmt.bufPrint(&calls_name_buf, "calls-{d}", .{idx});
            var body_buf: [1024]u8 = undefined;
            const body = try std.fmt.bufPrint(&body_buf,
                \\echo "$*" >> "{0s}/{1s}"
                \\case "$2" in
                \\  server) cat > /dev/null; cat "{0s}/{2s}" ;;
                \\  host) echo "FALLBACK_SHOULD_NOT_RUN" ;;
                \\  *) exit 2 ;;
                \\esac
            , .{ ctx.srv_data, calls_name, cert_name });
            var ssh_buf: sys.PathBuf = undefined;
            var script_name_buf: [32]u8 = undefined;
            const fake_ssh = try remote.writeFakeSsh(ctx.td_path, try std.fmt.bufPrint(&script_name_buf, "ssh-evil-{d}", .{idx}), body, &ssh_buf);

            try register(w_gpa, case_mac_data, ctx.host);
            const res = try syncHost(w_gpa, .{ .ssh_path = fake_ssh }, case_mac_data, ctx.host, ctx.key_line);
            switch (res) {
                .authorize_failed => {},
                .done => |done| {
                    w_gpa.free(done.authorize_text);
                    return error.TestUnexpectedResult;
                },
                else => return error.TestUnexpectedResult,
            }
            // No certificate saved on disk, and no fallback to `host authorize-key`.
            var pbuf: sys.PathBuf = undefined;
            try testing.expectEqual(@as(?[:0]const u8, null), try fleet.certPathIfPresent(&pbuf, case_mac_data, "evil"));
            var cpath_buf: sys.PathBuf = undefined;
            const calls = try sys.readFileAlloc(w_gpa, try sys.pathZ(&cpath_buf, "{s}/{s}", .{ ctx.srv_data, calls_name }), 4096);
            defer w_gpa.free(calls);
            try testing.expectEqualStrings("ravine server sign-key\n", calls);
        }
    };
    try runCasesParallel(bad_certs.len, Ctx{
        .td_path = td.path(),
        .srv_data = srv_data,
        .key_line = key_line,
        .host = &h,
        .bad_certs = &bad_certs,
    }, Runner.run);
}

test "syncHost falls back to host authorize-key on older servers without server sign-key" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();

    var mac_buf: sys.PathBuf = undefined;
    const mac_data = try sys.pathZ(&mac_buf, "{s}/mac", .{td.path()});
    try sys.mkdirPrivate(mac_data);
    var srv_buf: sys.PathBuf = undefined;
    const srv_data = try sys.pathZ(&srv_buf, "{s}/old-server", .{td.path()});
    try sys.mkdirPrivate(srv_data);

    var key_buf: [clients.line_len + 1]u8 = undefined;
    const key_line = try ensureIdentityLine(gpa, mac_data, &key_buf);
    var host_pair = try keygen.generateFromSeed(gpa, @splat(0x61), 1, "");
    defer host_pair.deinit(gpa);
    const host_key = clients.keyOf(host_pair.public_line).?;
    var listing_buf: [512]u8 = undefined;
    try writeFixtureFile(srv_data, "listing", try std.fmt.bufPrint(&listing_buf, fleet.form_line ++ "\n2 web ravine {s}\n", .{host_key}));

    var body_buf: [1024]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\case "$2" in
        \\  host) cat > /dev/null; echo "Let the key in." ;;
        \\  ssh-entries) cat "{0s}/listing" ;;
        \\  *) echo "ravine: There is no group \`$2\`." >&2; exit 2 ;;
        \\esac
    , .{srv_data});
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(td.path(), "ssh-old", body, &ssh_buf);

    const h: hosts.Host = .{ .name = "legacy", .ssh_target = "me@legacy", .added_at_ns = 1 };
    try register(gpa, mac_data, &h);
    const res = try syncHost(gpa, .{ .ssh_path = fake_ssh }, mac_data, &h, key_line);
    switch (res) {
        .done => |done| {
            defer gpa.free(done.authorize_text);
            try testing.expect(!done.cert_signed);
            try testing.expectEqualStrings("Let the key in.\n", done.authorize_text);
            try testing.expectEqual(@as(usize, 1), done.kept.pinned);
        },
        else => return error.TestUnexpectedResult,
    }
    var pbuf: sys.PathBuf = undefined;
    try testing.expectEqual(@as(?[:0]const u8, null), try fleet.certPathIfPresent(&pbuf, mac_data, "legacy"));

    // Out of memory at any of the last steps, each thing held is freed, and once.
    var counted: testing.FailingAllocator = .init(gpa, .{});
    const again = try syncHost(counted.allocator(), .{ .ssh_path = fake_ssh }, mac_data, &h, key_line);
    gpa.free(again.done.authorize_text);
    const all = counted.alloc_index;
    for (all -| 24..all) |fail_index| {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        const got = syncHost(failing.allocator(), .{ .ssh_path = fake_ssh }, mac_data, &h, key_line);
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, got);
        } else {
            // Memory that grew where it was asked for fewer times than the run counted.
            gpa.free((try got).done.authorize_text);
        }
    }
}

test "a server whose computers trust no signing key is asked to let the key in" {
    const said = "ravine server: " ++ cert.image_trusts_none ++ "\n";
    try testing.expect(isUnsupportedSignKey(2, said));
}

test "syncHost surfaces real CA errors (exit 2) without silently downgrading to host authorize-key" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();

    var mac_buf: sys.PathBuf = undefined;
    const mac_data = try sys.pathZ(&mac_buf, "{s}/mac", .{td.path()});
    try sys.mkdirPrivate(mac_data);
    var srv_buf: sys.PathBuf = undefined;
    const srv_data = try sys.pathZ(&srv_buf, "{s}/srv", .{td.path()});
    try sys.mkdirPrivate(srv_data);

    var key_buf: [clients.line_len + 1]u8 = undefined;
    const key_line = try ensureIdentityLine(gpa, mac_data, &key_buf);
    const h: hosts.Host = .{ .name = "prod", .ssh_target = "me@prod", .added_at_ns = 1 };

    const ca_errors = [_][]const u8{
        "ravine host: base/user_ca in the data directory is damaged or untrusted: it is left as it is, and nothing was signed.",
        "ravine host: this server is preparing its base image: nothing was signed. Run this again once the image is ready.",
        "",
    };
    const Ctx = struct {
        td_path: [:0]const u8,
        srv_data: [:0]const u8,
        key_line: []const u8,
        host: *const hosts.Host,
        ca_errors: []const []const u8,
    };
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, ctx: Ctx) !void {
            var mac_dir_buf: sys.PathBuf = undefined;
            const case_mac_data = try sys.pathZ(&mac_dir_buf, "{s}/mac-{d}", .{ ctx.td_path, idx });
            try sys.mkdirPrivate(case_mac_data);
            var calls_name_buf: [32]u8 = undefined;
            const calls_name = try std.fmt.bufPrint(&calls_name_buf, "calls-{d}", .{idx});
            var body_buf: [1024]u8 = undefined;
            const body = try std.fmt.bufPrint(&body_buf,
                \\echo "$*" >> "{0s}/{1s}"
                \\case "$2" in
                \\  server) printf '%s\n' "{2s}" >&2; exit 2 ;;
                \\  host) echo "FALLBACK_MUST_NOT_RUN"; exit 0 ;;
                \\  *) exit 2 ;;
                \\esac
            , .{ ctx.srv_data, calls_name, ctx.ca_errors[idx] });
            var ssh_buf: sys.PathBuf = undefined;
            var script_name_buf: [32]u8 = undefined;
            const fake_ssh = try remote.writeFakeSsh(ctx.td_path, try std.fmt.bufPrint(&script_name_buf, "ssh-ca-err-{d}", .{idx}), body, &ssh_buf);

            try register(w_gpa, case_mac_data, ctx.host);
            const res = try syncHost(w_gpa, .{ .ssh_path = fake_ssh }, case_mac_data, ctx.host, ctx.key_line);
            switch (res) {
                .authorize_failed => {},
                .done => |done| {
                    w_gpa.free(done.authorize_text);
                    return error.TestUnexpectedResult;
                },
                else => return error.TestUnexpectedResult,
            }
            var cpath_buf: sys.PathBuf = undefined;
            const calls = try sys.readFileAlloc(w_gpa, try sys.pathZ(&cpath_buf, "{s}/{s}", .{ ctx.srv_data, calls_name }), 4096);
            defer w_gpa.free(calls);
            try testing.expectEqualStrings("ravine server sign-key\n", calls);
        }
    };
    try runCasesParallel(ca_errors.len, Ctx{
        .td_path = td.path(),
        .srv_data = srv_data,
        .key_line = key_line,
        .host = &h,
        .ca_errors = &ca_errors,
    }, Runner.run);
}

test "syncHost removes stale id_ed25519-cert.pub when falling back to host authorize-key" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();

    var mac_buf: sys.PathBuf = undefined;
    const mac_data = try sys.pathZ(&mac_buf, "{s}/mac", .{td.path()});
    try sys.mkdirPrivate(mac_data);
    var srv_buf: sys.PathBuf = undefined;
    const srv_data = try sys.pathZ(&srv_buf, "{s}/srv", .{td.path()});
    try sys.mkdirPrivate(srv_data);

    var key_buf: [clients.line_len + 1]u8 = undefined;
    const key_line = try ensureIdentityLine(gpa, mac_data, &key_buf);
    const stale_cert = try cert.signUserKey(gpa, srv_data, key_line);
    defer gpa.free(stale_cert);
    try fleet.saveCert(gpa, mac_data, "legacy", stale_cert);

    // Verify stale cert exists before fallback sync.
    var pbuf: sys.PathBuf = undefined;
    try testing.expect((try fleet.certPathIfPresent(&pbuf, mac_data, "legacy")) != null);

    var host_pair = try keygen.generateFromSeed(gpa, @splat(0x62), 1, "");
    defer host_pair.deinit(gpa);
    const host_key = clients.keyOf(host_pair.public_line).?;
    var listing_buf: [512]u8 = undefined;
    try writeFixtureFile(srv_data, "listing", try std.fmt.bufPrint(&listing_buf, fleet.form_line ++ "\n2 web ravine {s}\n", .{host_key}));

    var body_buf: [1024]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\case "$2" in
        \\  host) cat > /dev/null; echo "Let the key in." ;;
        \\  ssh-entries) cat "{0s}/listing" ;;
        \\  *) echo "ravine: ravine host takes one of: add, list, remove, status, sync-ssh, authorize-key." >&2; exit 2 ;;
        \\esac
    , .{srv_data});
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(td.path(), "ssh-legacy-stale", body, &ssh_buf);

    const h: hosts.Host = .{ .name = "legacy", .ssh_target = "me@legacy", .added_at_ns = 1 };
    try register(gpa, mac_data, &h);
    const res = try syncHost(gpa, .{ .ssh_path = fake_ssh }, mac_data, &h, key_line);
    switch (res) {
        .done => |done| {
            defer gpa.free(done.authorize_text);
            try testing.expect(!done.cert_signed);
            try testing.expectEqual(@as(usize, 1), done.kept.pinned);
        },
        else => return error.TestUnexpectedResult,
    }

    // Stale cert was removed, so writeRemoteConf emits no CertificateFile line.
    try testing.expectEqual(@as(?[:0]const u8, null), try fleet.certPathIfPresent(&pbuf, mac_data, "legacy"));
    var reg: hosts.Registry = .init(gpa);
    defer reg.deinit();
    try reg.add(h);
    const written = try writeRemoteConf(gpa, mac_data, &reg, null, "/usr/local/bin/ravine", null);
    try testing.expectEqual(@as(usize, 1), written.entries);
    var conf_buf: sys.PathBuf = undefined;
    const conf = try sys.readFileAlloc(gpa, try sys.pathZ(&conf_buf, "{s}/ssh/{s}", .{ mac_data, fleet.conf_name }), 16384);
    defer gpa.free(conf);
    try testing.expect(std.mem.indexOf(u8, conf, "CertificateFile") == null);
}

test "runOn enforces total_timeout_ms deadline and handles interleaved write/read" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    var slow_buf: sys.PathBuf = undefined;
    const slow_ssh = try remote.writeFakeSsh(td.path(), "ssh-slow", "exec sleep 10", &slow_buf);
    const h: hosts.Host = .{ .name = "slow", .ssh_target = "me@slow", .added_at_ns = 1 };
    const said = (try runOn(gpa, .{ .ssh_path = slow_ssh, .total_timeout_ms = 120 }, &h, &.{"ssh-entries"}, "hello", 4096)).?;
    defer gpa.free(said.text);
    // It said nothing in its time: a host that did not answer, not a `ravine` that failed there.
    try testing.expectEqual(Went.unreachable_host, wentOf(&said));
    try testing.expect(!said.sent);
    const data = td.path();
    var key_buf: [clients.line_len + 1]u8 = undefined;
    const key_line = try ensureIdentityLine(gpa, data, &key_buf);
    try testing.expectEqual(SignKeyResult.unreachable_host, try signKeyOnHost(gpa, .{ .ssh_path = slow_ssh, .total_timeout_ms = 120 }, data, &h, key_line));
}

test "the entries written after a session hold a host added while it ran, and none removed meanwhile" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const data = td.path();
    var pair = try keygen.generateFromSeed(gpa, @splat(0x64), 1, "");
    defer pair.deinit(gpa);
    var listing_buf: [512]u8 = undefined;
    const listing = try std.fmt.bufPrint(&listing_buf, fleet.form_line ++ "\n2 web ravine {s}\n", .{clients.keyOf(pair.public_line).?});

    // The list as it was when the session to `first` began, with `gone` on it.
    var before: hosts.Registry = .init(gpa);
    defer before.deinit();
    for ([_][]const u8{ "first", "gone" }) |name| try before.add(.{ .name = name, .ssh_target = "me@x", .added_at_ns = 1 });
    // As it is when it ends.
    var now: hosts.Registry = .init(gpa);
    defer now.deinit();
    for ([_][]const u8{ "first", "second" }) |name| try now.add(.{ .name = name, .ssh_target = "me@x", .added_at_ns = 1 });
    try now.save(gpa, data);
    for ([_][]const u8{ "first", "second", "gone" }) |name| _ = try fleet.keep(gpa, data, name, listing);

    const written = try writeRemoteConf(gpa, data, &before, null, "/usr/local/bin/ravine", null);
    try testing.expectEqual(@as(usize, 2), written.entries);
    var path_buf: sys.PathBuf = undefined;
    const text = try sys.readFileAlloc(gpa, try sys.pathZ(&path_buf, "{s}/ssh/{s}", .{ data, fleet.conf_name }), 1 << 16);
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\nHost web.first\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\nHost web.second\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\nHost web.gone\n") == null);
}

test "a sync keeps nothing of a server whose name became another's while it ran" {
    const gpa = testing.allocator;
    // The name changes hands while the key is signed, or while the computers are listed.
    for ([_][]const u8{ "sign-key", "ssh-entries" }) |during| {
        var td = try testdir.make();
        defer td.remove();
        const data = td.path();
        var key_buf: [clients.line_len + 1]u8 = undefined;
        const key_line = try ensureIdentityLine(gpa, data, &key_buf);
        const h: hosts.Host = .{ .name = "devbox", .ssh_target = "me@old", .added_at_ns = 1 };
        // The same address registered again is another registration too.
        const next: hosts.Host = .{ .name = "devbox", .ssh_target = "me@old", .added_at_ns = 2 };
        for ([_]*const hosts.Host{ &next, &h }) |entry| {
            var reg: hosts.Registry = .init(gpa);
            defer reg.deinit();
            try reg.add(entry.*);
            try reg.save(gpa, data);
            if (entry == &next) {
                var from_buf: sys.PathBuf = undefined;
                var to_buf: sys.PathBuf = undefined;
                try sys.rename(try sys.pathZ(&from_buf, "{s}/hosts.json", .{data}), try sys.pathZ(&to_buf, "{s}/next.json", .{data}));
            }
        }
        var srv_buf: sys.PathBuf = undefined;
        const srv = try sys.pathZ(&srv_buf, "{s}/server", .{data});
        try sys.mkdirPrivate(srv);
        const signed = try cert.signUserKey(gpa, srv, key_line);
        defer gpa.free(signed);
        try writeFixtureFile(srv, "cert.out", signed);
        try writeFixtureFile(srv, "listing.out", fleet.form_line ++ "\n3 api ravine -\n");
        var body_buf: [1024]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf,
            \\case "$*" in *{0s}*) mv "{1s}/next.json" "{1s}/hosts.json" ;; esac
            \\case "$*" in
            \\  *sign-key*) cat > /dev/null; cat "{1s}/server/cert.out" ;;
            \\  *) cat "{1s}/server/listing.out" ;;
            \\esac
        , .{ during, data });
        var ssh_buf: sys.PathBuf = undefined;
        const fake_ssh = try remote.writeFakeSsh(data, "ssh-moves", body, &ssh_buf);
        switch (try syncHost(gpa, .{ .ssh_path = fake_ssh }, data, &h, key_line)) {
            .unregistered => {},
            .done => |done| {
                gpa.free(done.authorize_text);
                return error.TestUnexpectedResult;
            },
            else => return error.TestUnexpectedResult,
        }
        var path_buf: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&path_buf, "{s}/ssh/remote/devbox/entries", .{data})));
        // What the first kept while the name was its own is the next one's to replace.
        const kept_cert = try fleet.certPathIfPresent(&path_buf, data, "devbox") != null;
        try testing.expectEqual(!std.mem.eql(u8, during, "sign-key"), kept_cert);
    }
}
