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
const socket = io.socket;

fn sendAll(fd: sys.Fd, bytes: []const u8) sys.WriteError!void {
    if (sys.is_darwin) return sys.writeAll(fd, bytes);
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = std.c.send(fd, bytes[done..].ptr, bytes.len - done, std.c.MSG.NOSIGNAL);
        if (rc < 0) switch (std.c.errno(rc)) {
            .INTR => continue,
            else => return error.WriteFailed,
        };
        if (rc == 0) return error.WriteFailed;
        done += @intCast(rc);
    }
}

/// How an SSH session to a host is spawned.
pub const RunOpts = struct {
    ssh_path: [:0]const u8 = remote.ssh_default,
    connect_timeout_s: u16 = 10,
};

/// What a command run on a host printed, and how it ended.
pub const Said = struct {
    text: []u8,
    /// Whether it printed more than was read: what was read is then no whole answer.
    cut: bool,
    /// Whether it was given its whole input.
    sent: bool,
    ended: remote.Ended,
};

/// How a command run on a host went.
pub const Went = enum { done, unreachable_host, failed };

pub fn wentOf(said: *const Said) Went {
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
    const session = remote.spawn(opts.ssh_path, h.ssh_target, command, opts.connect_timeout_s) catch |err| switch (err) {
        error.BadWord, error.SpawnFailed => return null,
    };
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var cut = false;
    // A session that ended before it read its input says so by how it ended.
    var sent = true;
    if (input.len > 0) sendAll(session.fd, input) catch |err| switch (err) {
        error.WriteFailed => sent = false,
    };
    _ = std.c.shutdown(session.fd, std.c.SHUT.WR);
    var buf: [4096]u8 = undefined;
    while (sent) {
        const got = sys.readSome(session.fd, &buf) catch |err| switch (err) {
            error.ReadFailed => break,
        };
        if (got == 0) break;
        const room = max - text.items.len;
        if (got > room) cut = true;
        text.appendSlice(gpa, buf[0..@min(got, room)]) catch |err| switch (err) {
            error.OutOfMemory => {
                sys.close(session.fd);
                remote.reap(session.pid);
                return error.OutOfMemory;
            },
        };
    }
    sys.close(session.fd);
    const ended = remote.wait(session.pid);
    return .{ .text = try text.toOwnedSlice(gpa), .cut = cut, .sent = sent, .ended = ended };
}

const SaidWithStderr = struct {
    text: []u8,
    stderr: []u8,
    cut: bool,
    sent: bool,
    ended: remote.Ended,
};

fn runOnWithStderr(
    gpa: std.mem.Allocator,
    opts: RunOpts,
    h: *const hosts.Host,
    command: []const []const u8,
    input: []const u8,
    max: usize,
    stderr_max: usize,
) error{OutOfMemory}!?SaidWithStderr {
    const session = remote.spawnWithStderr(opts.ssh_path, h.ssh_target, command, opts.connect_timeout_s) catch |err| switch (err) {
        error.BadWord, error.SpawnFailed => return null,
    };
    var out_closed = false;
    var err_closed = false;
    var reaped = false;
    errdefer {
        if (!out_closed) sys.close(session.fd);
        if (!err_closed) sys.close(session.stderr_fd);
        if (!reaped) remote.reap(session.pid);
    }

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var err_text: std.ArrayList(u8) = .empty;
    errdefer err_text.deinit(gpa);
    var cut = false;

    var sent = true;
    if (input.len > 0) sendAll(session.fd, input) catch |err| switch (err) {
        error.WriteFailed => sent = false,
    };
    _ = std.c.shutdown(session.fd, std.c.SHUT.WR);

    var out_open = true;
    var err_open = true;
    var buf: [4096]u8 = undefined;
    while (out_open or err_open) {
        var fds: [2]socket.PollFd = undefined;
        var n: usize = 0;
        var out_idx: ?usize = null;
        var err_idx: ?usize = null;
        if (out_open) {
            out_idx = n;
            fds[n] = .{ .fd = session.fd, .events = socket.poll_in, .revents = 0 };
            n += 1;
        }
        if (err_open) {
            err_idx = n;
            fds[n] = .{ .fd = session.stderr_fd, .events = socket.poll_in, .revents = 0 };
            n += 1;
        }
        _ = socket.pollMany(fds[0..n], -1) catch |err| switch (err) {
            error.PollFailed => break,
        };
        if (out_idx) |i| if (fds[i].revents & (socket.poll_readable | std.c.POLL.NVAL) != 0) {
            const got = sys.readSome(session.fd, &buf) catch |err| switch (err) {
                error.ReadFailed => blk: {
                    out_open = false;
                    break :blk 0;
                },
            };
            if (got == 0) {
                out_open = false;
            } else {
                const room = max - text.items.len;
                if (got > room) cut = true;
                try text.appendSlice(gpa, buf[0..@min(got, room)]);
            }
        };
        if (err_idx) |i| if (fds[i].revents & (socket.poll_readable | std.c.POLL.NVAL) != 0) {
            const got = sys.readSome(session.stderr_fd, &buf) catch |err| switch (err) {
                error.ReadFailed => blk: {
                    err_open = false;
                    break :blk 0;
                },
            };
            if (got == 0) {
                err_open = false;
            } else {
                const room = stderr_max - err_text.items.len;
                if (room > 0) try err_text.appendSlice(gpa, buf[0..@min(got, room)]);
            }
        };
    }

    sys.close(session.fd);
    out_closed = true;
    sys.close(session.stderr_fd);
    err_closed = true;
    const ended = remote.wait(session.pid);
    reaped = true;
    const out_slice = try text.toOwnedSlice(gpa);
    errdefer gpa.free(out_slice);
    const err_slice = try err_text.toOwnedSlice(gpa);
    return .{ .text = out_slice, .stderr = err_slice, .cut = cut, .sent = sent, .ended = ended };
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

    fn keep(buf: *[hosts.meta_max]u8, word: []const u8) usize {
        if (word.len > buf.len) return 0;
        for (word, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
        return word.len;
    }
};

/// Runs `uname -sm` on `ssh_target` over ssh. Null when ssh reaches no host or fails.
pub fn probePlatform(opts: RunOpts, ssh_target: []const u8) ?Uname {
    const session = remote.spawn(opts.ssh_path, ssh_target, &.{ "uname", "-sm" }, opts.connect_timeout_s) catch |err| switch (err) {
        error.BadWord, error.SpawnFailed => return null,
    };
    var said: [128]u8 = undefined;
    var filled: usize = 0;
    while (filled < said.len) {
        const got = sys.readSome(session.fd, said[filled..]) catch |err| switch (err) {
            error.ReadFailed => break,
        };
        if (got == 0) break;
        filled += got;
    }
    sys.close(session.fd);
    switch (remote.wait(session.pid)) {
        .exited => |code| if (code != 0) return null,
        .signalled, .gone => return null,
    }
    var out: Uname = .{};
    var words = std.mem.tokenizeAny(u8, said[0..filled], " \t\r\n");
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
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Returns true only when `ravine server sign-key` failed because the remote server runs an
/// older `ravine` without `server sign-key` (or exited 127). Real CA errors (damaged/untrusted/
/// busy CA or generic exit 2) return false so sync never silently downgrades to `authorize-key`.
fn isUnsupportedSignKey(code: u8, stderr: []const u8) bool {
    if (code == 127) return true;
    if (containsIgnoreCase(stderr, "there is no group")) return true;
    if (containsIgnoreCase(stderr, "has no action")) return true;
    if (containsIgnoreCase(stderr, "unknown command")) return true;
    if (containsIgnoreCase(stderr, "unknown subcommand")) return true;
    if (containsIgnoreCase(stderr, "unrecognized command")) return true;
    if (containsIgnoreCase(stderr, "unrecognized subcommand")) return true;
    if (containsIgnoreCase(stderr, "takes one of:") and !containsIgnoreCase(stderr, "sign-key")) {
        return true;
    }
    return false;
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
    const said = try runOnWithStderr(gpa, opts, h, commandOn(&words, h, &.{ "server", "sign-key" }), key_line, cert.cert_line_max, 4096) orelse {
        return .spawn_failed;
    };
    defer gpa.free(said.text);
    defer gpa.free(said.stderr);
    switch (said.ended) {
        .exited => |code| switch (code) {
            0 => {
                if (said.cut or !said.sent) return .refused;
                cert.verifyClientCert(gpa, said.text, key_line, null) catch |err| switch (err) {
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
                fleet.saveCert(gpa, real_data, h.name, said.text) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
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
};

/// Signs this machine's public key `key_line` with `h`'s SSH user CA via `ravine server sign-key`
/// (falling back to `ravine host authorize-key` on older servers without `server sign-key`),
/// fetches `ssh-entries`, keeps what `h` listed in `{real_data}/ssh/remote/<host>/`, and ensures
/// `{real_data}/ssh/ravine.conf` is in place.
pub fn syncHost(
    gpa: std.mem.Allocator,
    opts: RunOpts,
    real_data: []const u8,
    h: *const hosts.Host,
    key_line: []const u8,
) error{OutOfMemory}!HostSyncResult {
    var words: [6][]const u8 = undefined;
    var cert_signed = false;
    const auth_text: []u8 = switch (try signKeyOnHost(gpa, opts, real_data, h, key_line)) {
        .signed => blk: {
            cert_signed = true;
            break :blk try gpa.dupe(u8, "Signed SSH key with server CA.\n");
        },
        .spawn_failed => return .spawn_failed,
        .unreachable_host => return .unreachable_host,
        .refused => return .authorize_failed,
        .write_failed => return .write_failed,
        .unsupported => blk: {
            const auth_said = try runOn(gpa, opts, h, commandOn(&words, h, &.{ "host", "authorize-key" }), key_line, 4096) orelse {
                return .spawn_failed;
            };
            errdefer gpa.free(auth_said.text);
            switch (wentOf(&auth_said)) {
                .done => {
                    fleet.removeCert(real_data, h.name) catch |err| switch (err) {
                        error.BadHost, error.WriteFailed, error.NameTooLong => {
                            gpa.free(auth_said.text);
                            return .write_failed;
                        },
                    };
                    break :blk auth_said.text;
                },
                .unreachable_host => {
                    gpa.free(auth_said.text);
                    return .unreachable_host;
                },
                .failed => {
                    gpa.free(auth_said.text);
                    return .authorize_failed;
                },
            }
        },
    };
    errdefer gpa.free(auth_text);

    const entries_said = try runOn(gpa, opts, h, commandOn(&words, h, &.{"ssh-entries"}), "", fleet.listing_max) orelse {
        gpa.free(auth_text);
        return .spawn_failed;
    };
    defer gpa.free(entries_said.text);
    switch (wentOf(&entries_said)) {
        .done => {},
        .unreachable_host => {
            gpa.free(auth_text);
            return .unreachable_host;
        },
        .failed => {
            gpa.free(auth_text);
            return .entries_failed;
        },
    }
    const kept = fleet.keep(gpa, real_data, h.name, entries_said.text) catch |err| {
        gpa.free(auth_text);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnknownForm => .unknown_form,
            error.Damaged, error.TooMany => .damaged_listing,
            error.BadHost, error.WriteFailed, error.ReadFailed, error.NameTooLong => .write_failed,
        };
    };
    include.ensureRavineConf(gpa, real_data) catch |err| {
        gpa.free(auth_text);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadPath, error.WriteFailed, error.NameTooLong => .write_failed,
        };
    };
    return .{ .done = .{ .kept = kept, .authorize_text = auth_text, .cert_signed = cert_signed } };
}

/// Writes `{real_data}/ssh/remote.conf` for every registered host of `registry` (optionally
/// excluding `skip_host`) and ensures `{real_data}/ssh/ravine.conf` is in place.
pub fn writeRemoteConf(
    gpa: std.mem.Allocator,
    real_data: []const u8,
    registry: *const hosts.Registry,
    skip_host: ?[]const u8,
    ravine_path: []const u8,
    user_config: ?[:0]const u8,
) fleet.ConfError!fleet.Written {
    var names: [hosts.hosts_max][]const u8 = undefined;
    var n: usize = 0;
    for (registry.hosts.items) |*h| {
        if (skip_host) |skip| if (std.mem.eql(u8, h.name, skip)) continue;
        names[n] = h.name;
        n += 1;
    }
    const written = try fleet.writeConf(gpa, real_data, names[0..n], ravine_path, user_config);
    try include.ensureRavineConf(gpa, real_data);
    return written;
}

const testing = std.testing;
const testdir = @import("testdir.zig");

fn writeFixtureFile(dir: [:0]const u8, name: []const u8, bytes: []const u8) !void {
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/{s}", .{ dir, name });
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

fn runCasesParallel(
    comptime count: usize,
    ctx: anytype,
    comptime func: fn (usize, std.mem.Allocator, @TypeOf(ctx)) anyerror!void,
) !void {
    const Worker = struct {
        idx: usize = 0,
        ctx: @TypeOf(ctx) = undefined,
        gpa: std.heap.DebugAllocator(.{}) = .init,
        err: ?anyerror = null,

        fn run(w: *@This()) void {
            func(w.idx, w.gpa.allocator(), w.ctx) catch |err| {
                w.err = err;
            };
        }
    };
    var workers: [count]Worker = @splat(.{});
    var threads: [count]std.Thread = undefined;
    var spawned: usize = 0;
    var deinited = false;
    defer {
        for (0..spawned) |i| threads[i].join();
        if (!deinited) {
            for (0..count) |i| _ = workers[i].gpa.deinit();
        }
    }
    for (0..count) |i| {
        workers[i] = .{ .idx = i, .ctx = ctx };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    spawned = 0;
    deinited = true;
    var leaked = false;
    for (0..count) |i| {
        switch (workers[i].gpa.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    for (workers) |w| {
        if (w.err) |err| return err;
    }
    try testing.expect(!leaked);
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
