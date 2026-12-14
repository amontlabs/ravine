//! `ravine host sync-ssh [<name>]` and `ravine host authorize-key`: how `ssh api.devbox` comes to
//! reach the computer `api` of the registered host `devbox` (`multi-host-fleet`), with this
//! machine's private key never leaving it.
//!
//! `sync-ssh` runs on the machine that registered the host. For each host asked, over ssh
//! (`reaching-a-host`):
//!
//! 1. it sends this machine's public key, `{data}/base/id_ed25519.pub`, to `ravine host
//!    authorize-key` run there, which keeps it in the host's `{data}/base/authorized_clients.pub`
//!    (`ssh/clients.zig`). A machine that has no key yet is given its pair first;
//! 2. it reads what `ravine ssh-entries` prints there, the host's computers with the host key
//!    pinned for each, and keeps it (`ssh/fleet.zig`).
//!
//! Then it writes `{data}/ssh/remote.conf`, the entries of the computers of every registered
//! host, from what is kept: a host that did not answer keeps the entries it had. `ravine
//! ssh-install` includes that file in the user's SSH settings.
//!
//! `authorize-key` runs on the host: it reads one `ssh-ed25519` public key from standard input,
//! and lets it in. A base image signs in the keys let in when it is prepared, so a key let in
//! after the host's image was prepared is not signed in by the computers made from that image,
//! and the command says so.
//!
//! Neither is an action of the API or takes `--json`. `sync-ssh` exits 0 when every host asked
//! was read and the entries written; 1 when what was asked is refused; 3 when a host did not
//! answer over ssh; 2 for any other failure.

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");
const calls = @import("calls.zig");
const self_program = @import("self.zig");
const table = @import("table.zig");

const sys = io.sys;
const hosts = io.hosts;
const remote = io.remote;
const fleet = ssh.fleet;
const clients = ssh.clients;
const ssh_sync = ssh.sync;
const Exit = table.Exit;
const World = calls.World;
const Writer = std.Io.Writer;

/// The most that is read of a public key on standard input: one line.
const key_input_max = 1024;

// ---------------------------------------------------------------------------------------------
// On the host: letting a key in
// ---------------------------------------------------------------------------------------------

/// Carries out `ravine server sign-key`, and returns its exit code: reads one `ssh-ed25519`
/// public key line from standard input (at most 1024 bytes), signs it with `{data}/base/user_ca`,
/// and writes the `ssh-ed25519-cert-v01@openssh.com` line to standard output.
pub fn signKey(world: *const World, data: []const u8) Writer.Error!u8 {
    var input: [key_input_max]u8 = undefined;
    const line = readLine(world.stdin, &input) orelse return fail(world, "standard input holds no public key: one line, as ssh-ed25519 AAAA..., of at most 1024 bytes.", .refused);
    const cert_line = ssh.cert.signUserKey(world.gpa, data, line) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.BadKey => return fail(world, "what standard input holds is not one ssh-ed25519 public key, as ssh-ed25519 AAAA...: nothing was signed.", .refused),
        error.Busy => return fail(world, "this server is preparing its base image: nothing was signed. Run this again once the image is ready.", .failed),
        error.Damaged, error.Untrusted => return fail(world, "base/user_ca in the data directory is damaged or untrusted: it is left as it is, and nothing was signed.", .failed),
        error.ReadFailed => return fail(world, "base/user_ca in the data directory could not be read.", .failed),
        error.EntropyFailed => return fail(world, "the system gave no randomness to sign the key.", .failed),
        error.WriteFailed, error.NameTooLong => return fail(world, "the user CA could not be written in base/ of the data directory.", .failed),
        error.SignFailed => return fail(world, "the key could not be signed.", .failed),
    };
    defer world.gpa.free(cert_line);
    try world.out.writeAll(cert_line);
    return 0;
}

/// Carries out `ravine host authorize-key`, and returns its exit code.
pub fn authorizeKey(world: *const World, data: []const u8) Writer.Error!u8 {
    var input: [key_input_max]u8 = undefined;
    const line = readLine(world.stdin, &input) orelse return fail(world, "standard input holds no public key: one line, as ssh-ed25519 AAAA..., of at most 1024 bytes.", .refused);
    var base_buf: sys.PathBuf = undefined;
    const base = sys.pathZ(&base_buf, "{s}/base", .{std.mem.trimEnd(u8, data, "/")}) catch |err| switch (err) {
        error.NameTooLong => return fail(world, "the data directory's path is too long.", .failed),
    };
    const done = clients.authorize(world.gpa, base, line) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.BadKey => return fail(world, "what standard input holds is not one ssh-ed25519 public key, as ssh-ed25519 AAAA...: nothing was changed.", .refused),
        error.Full => return fail(world, "this machine lets in as many keys as it holds already: take one out of base/authorized_clients.pub in the data directory first.", .refused),
        error.Busy => return fail(world, "this machine is preparing its base image: nothing was changed. Run this again once the image is ready.", .refused),
        error.Damaged, error.Untrusted => return fail(world, "base/authorized_clients.pub in the data directory is not a list of ssh-ed25519 keys that only you can write: it is left as it is, and nothing was changed.", .failed),
        error.ReadFailed => return fail(world, "base/authorized_clients.pub in the data directory could not be read.", .failed),
        error.WriteFailed, error.NameTooLong => return fail(world, "the key could not be written in base/ of the data directory. The engine makes the data directory when it first starts; --data names another.", .failed),
    };
    switch (done) {
        .kept => try world.out.writeAll("The key is let in already. A base image signs in the keys let in when it is prepared.\n"),
        .added => {
            var disk_buf: sys.PathBuf = undefined;
            const prepared = if (sys.pathZ(&disk_buf, "{s}/disk.raw", .{base})) |disk| exists(disk) else |err| switch (err) {
                error.NameTooLong => false,
            };
            try world.out.writeAll(if (prepared)
                "Let the key in. The base image here was prepared before it: computers made from that image do not sign the key in. A base image prepared again does.\n"
            else
                "Let the key in. The base image prepared here signs it in to every computer made from it.\n");
        },
    }
    return 0;
}

fn exists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    };
    return true;
}

/// The first line of what `fd` gives, without its end, in `buf`. Null when it gives nothing, or
/// a line longer than `buf`.
fn readLine(fd: sys.Fd, buf: []u8) ?[]const u8 {
    var filled: usize = 0;
    while (true) {
        if (std.mem.indexOfScalar(u8, buf[0..filled], '\n')) |end| return buf[0..end];
        if (filled == buf.len) return null;
        const got = sys.readSome(fd, buf[filled..]) catch |err| switch (err) {
            error.ReadFailed => return null,
        };
        if (got == 0) return if (filled == 0) null else buf[0..filled];
        filled += got;
    }
}

// ---------------------------------------------------------------------------------------------
// On this machine: a host's key and entries
// ---------------------------------------------------------------------------------------------

/// Where this machine's entries are written from: its data directory as ssh is given it,
/// absolute and with every link resolved, and the `ravine` program the entries name.
const Place = struct {
    data_buf: [sys.path_max]u8 = undefined,
    data: []const u8 = "",
    ravine_buf: sys.PathBuf = undefined,
    ravine: []const u8 = "",
    config_buf: sys.PathBuf = undefined,
    /// The user's own SSH settings, whose `Host` lines the entries never take the place of.
    user_config: ?[:0]const u8 = null,

    /// Finds them; the sentence that says why not, when it cannot.
    fn find(self: *Place, world: *const World, data: []const u8) ?[]const u8 {
        var given_buf: sys.PathBuf = undefined;
        const given = sys.pathZ(&given_buf, "{s}", .{data}) catch |err| switch (err) {
            error.NameTooLong => return "the data directory's path is too long.",
        };
        self.data = sys.realpath(given, &self.data_buf) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return "the data directory could not be read.",
        };
        if (!ssh.names.validPath(self.data)) return "the data directory's path holds a character an SSH settings file does not take between quotes: give another with --data.";
        self.ravine = self_program.path(&self.ravine_buf) orelse return "the system did not say where this ravine program is, which the SSH entries name.";
        if (!ssh.names.validPath(self.ravine)) return "the path of this ravine program holds a character an SSH settings file does not take between quotes: install it under another path.";
        if (world.env.get("HOME")) |home| {
            self.user_config = sys.pathZ(&self.config_buf, "{s}/.ssh/config", .{home}) catch |err| switch (err) {
                error.NameTooLong => return "the path of your SSH settings is too long.",
            };
        }
        return null;
    }
};

/// How a command run on a host went.
const Went = ssh_sync.Went;

/// Writes what a host said, each line after the host's name, with nothing a terminal would
/// read as more than text.
fn sayOf(w: *Writer, host: []const u8, text: []const u8) Writer.Error!void {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try w.print("{s}: ", .{host});
        for (line) |ch| try w.writeByte(if (ch < 0x20 or ch > 0x7e) '?' else ch);
        try w.writeAll("\n");
    }
}

/// Carries out `ravine host sync-ssh [<only>]` over the hosts of `registry`, and returns its
/// exit code.
pub fn syncSsh(world: *const World, data: []const u8, registry: *const hosts.Registry, only: ?[]const u8) (Writer.Error || error{OutOfMemory})!u8 {
    const w = world.out;
    if (only) |name| {
        if (registry.find(name) == null) return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused);
    } else if (registry.hosts.items.len == 0) {
        try w.writeAll("No host is registered: every computer is this machine's, and its SSH entries are the engine's to write.\n");
        return 0;
    }
    var place: Place = .{};
    if (place.find(world, data)) |why| return fail(world, why, .failed);

    // This machine's public key: the only half that is sent.
    var key_buf: [clients.line_len + 1]u8 = undefined;
    const key_line = ssh_sync.ensureIdentityLine(world.gpa, place.data, &key_buf) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => return fail(world, "this machine is preparing its base image, which makes its SSH key: nothing was sent. Run this again once the image is ready.", .refused),
        error.Damaged => return fail(world, "base/id_ed25519 in the data directory, this machine's SSH key, has no public half beside it that reads: it is left as it is, and nothing was sent.", .failed),
        error.EntropyFailed => return fail(world, "the system gave no randomness to make this machine's SSH key from.", .failed),
        error.WriteFailed, error.NameTooLong => return fail(world, "this machine's SSH key could not be written in base/ of the data directory.", .failed),
    };

    var down: usize = 0;
    var failed: usize = 0;
    for (registry.hosts.items) |*h| {
        if (only) |name| {
            if (!std.mem.eql(u8, h.name, name)) continue;
        }
        switch (try syncOne(world, &place, h, key_line)) {
            .done => {},
            .unreachable_host => down += 1,
            .failed => failed += 1,
        }
    }
    try w.flush();
    // The entries of every registered host, from what is kept of each.
    if (writeEntries(world, &place, registry)) |code| return code;
    try sayWhereEntriesAre(world, &place);
    if (down > 0) return @backingInt(Exit.engine_unreachable);
    return if (failed > 0) @backingInt(Exit.failed) else 0;
}

/// Has this machine's key let in on `h`, and keeps what `h` lists of its computers.
fn syncOne(world: *const World, place: *const Place, h: *const hosts.Host, key_line: []const u8) (Writer.Error || error{OutOfMemory})!Went {
    const w = world.out;
    const c_opts = calls.optionsFor(world, true);
    const run_opts: ssh_sync.RunOpts = .{ .ssh_path = c_opts.ssh_path, .connect_timeout_s = c_opts.ssh_connect_timeout_s };
    switch (try ssh_sync.syncHost(world.gpa, run_opts, place.data, h, key_line)) {
        .done => |done| {
            defer world.gpa.free(done.authorize_text);
            try sayOf(w, h.name, done.authorize_text);
            try w.print("{s}: {d} computer{s}, {d} with an SSH entry.", .{ h.name, done.kept.computers, if (done.kept.computers == 1) "" else "s", done.kept.pinned });
            if (done.kept.pinned < done.kept.computers) try w.writeAll(" A computer has an entry once the host has pinned its host key, at its first SSH connection there: connect to it on the host, then run this again.");
            try w.writeAll("\n");
            return .done;
        },
        .spawn_failed => {
            try w.print("{s}: the ssh session to it could not be started.\n", .{h.name});
            return .unreachable_host;
        },
        .unreachable_host => {
            try w.print("{s}: unreachable. ssh {s} did not answer, or refused your key.\n", .{ h.name, h.ssh_target });
            return .unreachable_host;
        },
        .authorize_failed => {
            try w.print("{s}: its ravine did not let this machine's key in. Have ravine on the PATH ssh gives a command there, at this version or a later one.\n", .{h.name});
            return .failed;
        },
        .entries_failed => {
            try w.print("{s}: its ravine did not list its computers. ravine host status {s} says whether its engine answers.\n", .{ h.name, h.name });
            return .failed;
        },
        .unknown_form => {
            try w.print("{s}: its ravine lists its computers in a form this one does not read: update Ravine on one of the two.\n", .{h.name});
            return .failed;
        },
        .damaged_listing => {
            try w.print("{s}: what it printed is no list of its computers: nothing of it is kept.\n", .{h.name});
            return .failed;
        },
        .write_failed => {
            try w.print("{s}: what it listed could not be written in ssh/remote/ of the data directory.\n", .{h.name});
            return .failed;
        },
    }
}

/// Writes `remote.conf` from what is kept of the hosts of `registry`; the exit code when it
/// could not.
fn writeEntries(world: *const World, place: *const Place, registry: *const hosts.Registry) ?u8 {
    const written = ssh_sync.writeRemoteConf(world.gpa, place.data, registry, null, place.ravine, place.user_config) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.AliasCollision => return fail(world, "a Host line of your SSH settings names one of these computers, as api.devbox: the entries were not written. Rename the host there or the computer.", .refused),
        error.UserConfigUnsafe => return fail(world, "your SSH settings could not be read as yours alone to write, so no computer's name was checked against them: the entries were not written.", .refused),
        error.TooManyEntries => return fail(world, "the hosts hold more computers than one file of entries takes: the entries were not written.", .failed),
        error.BadAlias, error.BadUser, error.BadPath, error.DuplicateAlias, error.BadComputer, error.TooLarge => return fail(world, "what is kept of the hosts' computers is not what SSH entries are written from: the entries were not written.", .failed),
        error.WriteFailed, error.NameTooLong => return fail(world, "ssh/remote.conf could not be written in the data directory.", .failed),
    };
    say: {
        world.out.print("Wrote {d} SSH entr{s} of other machines' computers in {s}/ssh/{s}.\n", .{ written.entries, if (written.entries == 1) "y" else "ies", place.data, fleet.conf_name }) catch break :say;
        if (written.unread > 0) world.out.print("What was kept of {d} host{s} did not read: ravine host sync-ssh reads {s} again.\n", .{ written.unread, if (written.unread == 1) "" else "s", if (written.unread == 1) "it" else "them" }) catch break :say;
    }
    return null;
}

/// Says how ssh comes to read the entries, when the user's settings do not include them yet.
fn sayWhereEntriesAre(world: *const World, place: *const Place) Writer.Error!void {
    var ravine_buf: sys.PathBuf = undefined;
    const ravine_conf = sys.pathZ(&ravine_buf, "{s}/ssh/{s}", .{ place.data, ssh.include.ravine_conf_name }) catch |err| switch (err) {
        error.NameTooLong => return,
    };
    const included = if (place.user_config) |cfg| blk: {
        var st = ssh.include.ravineState(world.gpa, cfg, place.data) catch |err| switch (err) {
            // Settings that cannot be read include nothing this command can say.
            error.BadPath, error.NotRegular, error.NotYours, error.WritableByOthers, error.TooLarge, error.Busy, error.AliasCollision, error.OutOfMemory, error.ReadFailed, error.WriteFailed, error.NameTooLong => break :blk false,
        };
        defer st.deinit(world.gpa);
        break :blk switch (st.state) {
            .first => true,
            .absent, .misplaced => false,
        };
    } else false;
    if (included) return;
    try world.out.print("Your SSH settings do not include them yet: ravine ssh-install adds them. Until then: ssh -F \"{s}\" <computer>.<server>\n", .{ravine_conf});
}

/// Takes what is kept of the host `name`, which was just taken off the list of `registry`, out
/// of this machine's entries. Null when it is done, or when nothing was kept of it; else the exit
/// code, said.
pub fn dropHost(world: *const World, data: []const u8, registry: *const hosts.Registry, name: []const u8) ?u8 {
    var kept_buf: sys.PathBuf = undefined;
    const kept_dir = sys.pathZ(&kept_buf, "{s}/ssh/remote/{s}", .{ std.mem.trimEnd(u8, data, "/"), name }) catch |err| switch (err) {
        error.NameTooLong => return null,
    };
    if (!exists(kept_dir)) return null;
    var place: Place = .{};
    if (place.find(world, data)) |why| return fail(world, why, .failed);
    fleet.forget(world.gpa, place.data, name) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.BadHost, error.WriteFailed, error.ReadFailed, error.NameTooLong => return fail(world, "the host is off the list, but what was kept of its computers in ssh/remote/ of the data directory could not be removed.", .failed),
    };
    return writeEntries(world, &place, registry);
}

/// Says `message` on standard error, and gives the exit code.
fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    say: {
        world.err.print("ravine host: {s}\n", .{message}) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(exit);
}

const testing = std.testing;
const default_data = io.default_data;
const host_command = @import("host.zig");
const parse = @import("parse.zig");

const Ran = struct {
    code: u8,
    out: []u8,
    err: []u8,

    fn deinit(self: *const Ran) void {
        testing.allocator.free(self.out);
        testing.allocator.free(self.err);
    }
};

const RunOpts = struct {
    home: []const u8 = "",
    ssh_path: ?[:0]const u8 = null,
    stdin: sys.Fd = 0,
};

fn runHost(data: []const u8, args: parse.HostArgs, opts: RunOpts) !Ran {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    // The user's SSH settings are those of the test's own home, never the real one's.
    const env: default_data.TestEnv = .{ .pairs = &.{.{ "HOME", opts.home }} };
    var world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = env.env(), .stdin = opts.stdin };
    if (opts.ssh_path) |p| world.client.ssh_path = p;
    const code = host_command.run(&world, data, args);
    const o = try out.toOwnedSlice();
    errdefer testing.allocator.free(o);
    return .{ .code = code, .out = o, .err = try err.toOwnedSlice() };
}

fn tmpRoot(buf: *sys.PathBuf) ![:0]const u8 {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const p = try sys.pathZ(buf, "/tmp/ravine-host-ssh-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(p);
    return p;
}

fn removeTree(dir: [:0]const u8, depth: u8) void {
    if (depth > 6) return;
    const found = sys.listDir(testing.allocator, dir) catch return;
    defer sys.freeNames(testing.allocator, found);
    for (found) |name| {
        var buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        const info = sys.stat(child) catch continue;
        switch (info.kind) {
            .directory => removeTree(child, depth + 1),
            .file, .socket, .symlink, .other => sys.unlink(child) catch continue,
        }
    }
    sys.rmdir(dir) catch return;
}

fn subDir(buf: *sys.PathBuf, root: []const u8, name: []const u8) ![:0]const u8 {
    const p = try sys.pathZ(buf, "{s}/{s}", .{ root, name });
    try sys.mkdirPrivate(p);
    return p;
}

fn readAll(dir: []const u8, name: []const u8) ![]u8 {
    var buf: sys.PathBuf = undefined;
    return sys.readFileAlloc(testing.allocator, try sys.pathZ(&buf, "{s}/{s}", .{ dir, name }), 1 << 16);
}

fn holds(text: []const u8, part: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, text, part) != null);
}

/// A pipe that gives `bytes` and then its end.
fn pipeOf(bytes: []const u8) !sys.Fd {
    var ends: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&ends));
    try sys.writeAll(ends[1], bytes);
    sys.close(ends[1]);
    return ends[0];
}

test "sync-ssh sends a host this machine's public key alone, keeps what it lists, and writes its computers' entries" {
    var root_buf: sys.PathBuf = undefined;
    const root = try tmpRoot(&root_buf);
    defer removeTree(root, 0);
    var dirs: [3]sys.PathBuf = undefined;
    const data = try subDir(&dirs[0], root, "data");
    const home = try subDir(&dirs[1], root, "home");
    const on_host = try subDir(&dirs[2], root, "devbox");
    var real_buf: [sys.path_max]u8 = undefined;
    const real = try sys.realpath(data, &real_buf);

    var reg: hosts.Registry = .init(testing.allocator);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "me@devbox", .remote_data_dir = "/srv/ravine", .added_at_ns = 1 });
    try reg.add(.{ .name = "mini", .ssh_target = "mini", .added_at_ns = 2 });
    try reg.save(testing.allocator, data);

    // The host: it keeps the keys it is sent, and lists two computers, one with a pinned host key.
    var pair = try ssh.keygen.generateFromSeed(testing.allocator, @splat(3), 1, "");
    defer pair.deinit(testing.allocator);
    const host_key = clients.keyOf(pair.public_line).?;
    var listing_buf: [512]u8 = undefined;
    try sys.writeFileAtomic(on_host, "listing", try std.fmt.bufPrint(&listing_buf, fleet.form_line ++ "\n3 api ravine {s}\n5 try-bun ravine -\n", .{host_key}));
    var body_buf: [2048]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\[ "$RAVINE_TARGET" = mini ] && exit 255
        \\echo "$*" >> "{0s}/asked"
        \\case "$2" in
        \\  host) IFS= read -r key; printf '%s\n' "$key" >> "{0s}/keys"; echo "Let the key in." ;;
        \\  ssh-entries) cat "{0s}/listing" ;;
        \\  *) echo "ravine: There is no group \`$2\`." >&2; exit 2 ;;
        \\esac
    , .{on_host});
    var ssh_buf: sys.PathBuf = undefined;
    const fake = try remote.writeFakeSsh(root, "ssh", body, &ssh_buf);
    const opts: RunOpts = .{ .home = home, .ssh_path = fake };

    var self_buf: sys.PathBuf = undefined;
    const program = self_program.path(&self_buf).?;
    var want_buf: [4096]u8 = undefined;
    {
        const ran = try runHost(data, .{ .sync_ssh = null }, opts);
        defer ran.deinit();
        // The host that does not answer is said by name, and the other is read all the same.
        try testing.expectEqual(@as(u8, 3), ran.code);
        try testing.expectEqualStrings("", ran.err);
        try holds(ran.out, "devbox: Let the key in.\n");
        try holds(ran.out, "devbox: 2 computers, 1 with an SSH entry. A computer has an entry once the host has pinned its host key");
        try holds(ran.out, "mini: unreachable. ssh mini did not answer, or refused your key.\n");
        try holds(ran.out, try std.fmt.bufPrint(&want_buf, "Wrote 1 SSH entry of other machines' computers in {s}/ssh/remote.conf.\n", .{real}));
        try holds(ran.out, try std.fmt.bufPrint(&want_buf, "ravine ssh-install adds them. Until then: ssh -F \"{s}/ssh/ravine.conf\" <computer>.<server>\n", .{real}));
    }
    // Each command was run on the host with its data directory.
    {
        const asked = try readAll(on_host, "asked");
        defer testing.allocator.free(asked);
        try testing.expectEqualStrings("ravine server sign-key --data /srv/ravine\nravine host authorize-key --data /srv/ravine\nravine ssh-entries --data /srv/ravine\n", asked);
    }
    // What the host was sent is this machine's public key, and nothing of the private one.
    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{data});
    var own_buf: [clients.line_len]u8 = undefined;
    const own = blk: {
        const public = try readAll(base, clients.public_name);
        defer testing.allocator.free(public);
        break :blk clients.lineOf(&own_buf, public).?;
    };
    {
        const sent = try readAll(on_host, "keys");
        defer testing.allocator.free(sent);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}\n", .{own}), sent);
        const private = try readAll(base, clients.identity_name);
        defer testing.allocator.free(private);
        try testing.expect(std.mem.startsWith(u8, private, "-----BEGIN OPENSSH PRIVATE KEY-----"));
        var private_path: sys.PathBuf = undefined;
        try testing.expectEqual(@as(u32, 0o600), (try sys.stat(try sys.pathZ(&private_path, "{s}/{s}", .{ base, clients.identity_name }))).mode & 0o777);
    }
    // The entry of the computer with a pinned host key: this machine's proxy, key and pin.
    var ssh_dir_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_dir_buf, "{s}/ssh", .{data});
    {
        const conf = try readAll(ssh_dir, fleet.conf_name);
        defer testing.allocator.free(conf);
        try holds(conf, "\nHost api.devbox\n  User ravine\n  HostKeyAlias ravine-3\n");
        try holds(conf, try std.fmt.bufPrint(&want_buf, "  IdentityFile \"{s}/base/id_ed25519\"\n  UserKnownHostsFile \"{s}/ssh/remote/devbox/3.known_hosts\"\n", .{ real, real }));
        try holds(conf, try std.fmt.bufPrint(&want_buf, "  ProxyCommand \"{s}\" proxy 3 --host devbox --data \"{s}\"\n  ProxyUseFdpass no\n", .{ program, real }));
        try holds(conf, "  StrictHostKeyChecking yes\n");
        try testing.expect(std.mem.indexOf(u8, conf, "try-bun") == null);
        const pin = try readAll(ssh_dir, "remote/devbox/3.known_hosts");
        defer testing.allocator.free(pin);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "ravine-3 ssh-ed25519 {s}\n", .{host_key}), pin);
    }

    // One host by its name: done, with the key this machine already has.
    {
        const ran = try runHost(data, .{ .sync_ssh = "devbox" }, opts);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        const sent = try readAll(on_host, "keys");
        defer testing.allocator.free(sent);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{0s}\n{0s}\n", .{own}), sent);
    }
    {
        const ran = try runHost(data, .{ .sync_ssh = "nowhere" }, opts);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 1), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.err, "ravine host: no host is registered under this name"));
    }

    // A host that lists what is no computer changes nothing of what is kept or written.
    try sys.writeFileAtomic(on_host, "listing", fleet.form_line ++ "\n3 *.evil ravine -\n4 api ravine -\n");
    {
        const ran = try runHost(data, .{ .sync_ssh = "devbox" }, opts);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 2), ran.code);
        try holds(ran.out, "devbox: what it printed is no list of its computers: nothing of it is kept.\n");
        const conf = try readAll(ssh_dir, fleet.conf_name);
        defer testing.allocator.free(conf);
        try holds(conf, "\nHost api.devbox\n");
        try testing.expect(std.mem.indexOf(u8, conf, "evil") == null);
    }
    try sys.writeFileAtomic(on_host, "listing", "ravine: command not found\n");
    {
        const ran = try runHost(data, .{ .sync_ssh = "devbox" }, opts);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 2), ran.code);
        try holds(ran.out, "devbox: its ravine lists its computers in a form this one does not read");
    }

    // A Host line of the user's own settings that names the computer: the entries are not
    // written over it.
    try sys.writeFileAtomic(on_host, "listing", try std.fmt.bufPrint(&listing_buf, fleet.form_line ++ "\n3 api ravine {s}\n4 web ravine {s}\n", .{ host_key, host_key }));
    var dot_ssh_buf: sys.PathBuf = undefined;
    const dot_ssh = try subDir(&dot_ssh_buf, home, ".ssh");
    try sys.writeFileAtomic(dot_ssh, "config", "Host web.devbox\n  HostName 10.0.0.9\n");
    {
        const ran = try runHost(data, .{ .sync_ssh = "devbox" }, opts);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 1), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.err, "ravine host: a Host line of your SSH settings names one of these computers"));
        const conf = try readAll(ssh_dir, fleet.conf_name);
        defer testing.allocator.free(conf);
        try testing.expect(std.mem.indexOf(u8, conf, "web.devbox") == null);
    }
    // With the entries included in the user's settings, nothing more is said of how to read them.
    try sys.writeFileAtomic(dot_ssh, "config", try std.fmt.bufPrint(&want_buf, "Include \"{s}/ssh/config\"\nInclude \"{s}/ssh/remote.conf\"\n", .{ real, real }));
    {
        const ran = try runHost(data, .{ .sync_ssh = "devbox" }, opts);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try holds(ran.out, "devbox: 2 computers, 2 with an SSH entry.\n");
        try holds(ran.out, "Wrote 2 SSH entries of other machines' computers");
        try testing.expect(std.mem.indexOf(u8, ran.out, "ssh-install") == null);
    }

    // A host taken off the list has no entry any more, and nothing is kept of it.
    {
        const ran = try runHost(data, .{ .remove = "devbox" }, opts);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try holds(ran.out, "Removed host devbox");
        try holds(ran.out, "Wrote 0 SSH entries");
        const conf = try readAll(ssh_dir, fleet.conf_name);
        defer testing.allocator.free(conf);
        try testing.expectEqualStrings(ssh.config.header, conf);
        var kept_buf: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&kept_buf, "{s}/remote/devbox", .{ssh_dir})));
    }
}

test "authorize-key lets in the one public key standard input holds, and says what the base image here signs in" {
    var root_buf: sys.PathBuf = undefined;
    const root = try tmpRoot(&root_buf);
    defer removeTree(root, 0);
    var data_buf: sys.PathBuf = undefined;
    const data = try subDir(&data_buf, root, "data");
    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{data});
    var laptop = try ssh.keygen.generateFromSeed(testing.allocator, @splat(1), 1, "laptop");
    defer laptop.deinit(testing.allocator);
    var mini = try ssh.keygen.generateFromSeed(testing.allocator, @splat(2), 1, "");
    defer mini.deinit(testing.allocator);
    var laptop_buf: [clients.line_len]u8 = undefined;
    const laptop_line = clients.lineOf(&laptop_buf, laptop.public_line).?;
    var want_buf: [512]u8 = undefined;

    for ([_][]const u8{
        "Let the key in. The base image prepared here signs it in to every computer made from it.\n",
        "The key is let in already. A base image signs in the keys let in when it is prepared.\n",
    }) |says| {
        const stdin = try pipeOf(laptop.public_line);
        defer sys.close(stdin);
        const ran = try runHost(data, .authorize_key, .{ .stdin = stdin });
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try testing.expectEqualStrings("", ran.err);
        try testing.expectEqualStrings(says, ran.out);
        const kept = try readAll(base, clients.authorized_name);
        defer testing.allocator.free(kept);
        // Kept without its comment.
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}\n", .{laptop_line}), kept);
    }
    // What is no key, or no line at all, is refused and changes nothing.
    var long: [key_input_max + 1]u8 = @splat('A');
    long[key_input_max] = '\n';
    for ([_][]const u8{ "", "\n", "ssh-rsa AAAA laptop\n", "-----BEGIN OPENSSH PRIVATE KEY-----\n", &long }) |given| {
        const stdin = try pipeOf(given);
        defer sys.close(stdin);
        const ran = try runHost(data, .authorize_key, .{ .stdin = stdin });
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 1), ran.code);
        try testing.expectEqualStrings("", ran.out);
        try testing.expect(std.mem.startsWith(u8, ran.err, "ravine host: "));
        const kept = try readAll(base, clients.authorized_name);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}\n", .{laptop_line}), kept);
    }
    // A key let in once the base image is prepared: said, since that image does not sign it in.
    try sys.writeFileAtomic(base, "disk.raw", "an image");
    const stdin = try pipeOf(mini.public_line);
    defer sys.close(stdin);
    const ran = try runHost(data, .authorize_key, .{ .stdin = stdin });
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 0), ran.code);
    try testing.expectEqualStrings("Let the key in. The base image here was prepared before it: computers made from that image do not sign the key in. A base image prepared again does.\n", ran.out);
    const kept = try readAll(base, clients.authorized_name);
    defer testing.allocator.free(kept);
    try testing.expectEqual(@as(usize, 2), clients.count(kept));
    // A data directory that is not there holds no key.
    const none = try pipeOf(mini.public_line);
    defer sys.close(none);
    const refused = try runHost("/nonexistent-ravine-data", .authorize_key, .{ .stdin = none });
    defer refused.deinit();
    try testing.expectEqual(@as(u8, 2), refused.code);
}

test "sync-ssh uses the host's configured remote_ravine_path when bare ravine is not on PATH" {
    var root_buf: sys.PathBuf = undefined;
    const root = try tmpRoot(&root_buf);
    defer removeTree(root, 0);
    var dirs: [3]sys.PathBuf = undefined;
    const data = try subDir(&dirs[0], root, "data");
    const home = try subDir(&dirs[1], root, "home");
    const on_host = try subDir(&dirs[2], root, "devbox");

    try sys.writeFileAtomic(data, hosts.file_name,
        \\{"v":1,"hosts":[{"name":"devbox","ssh_target":"me@devbox","remote_data_dir":"/srv/ravine","remote_ravine_path":"/home/u/.local/bin/ravine","added_at_ns":1}]}
        \\
    );
    var pair = try ssh.keygen.generateFromSeed(testing.allocator, @splat(8), 1, "");
    defer pair.deinit(testing.allocator);
    const host_key = clients.keyOf(pair.public_line).?;
    var listing_buf: [512]u8 = undefined;
    try sys.writeFileAtomic(on_host, "listing", try std.fmt.bufPrint(&listing_buf, fleet.form_line ++ "\n3 api ravine {s}\n", .{host_key}));

    // Fake ssh that knows no bare `ravine` on PATH (exit 127), only the full remote_ravine_path.
    var body_buf: [2048]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\if [ "$1" = ravine ]; then exit 127; fi
        \\if [ "$1" != /home/u/.local/bin/ravine ]; then exit 2; fi
        \\echo "$*" >> "{0s}/asked"
        \\case "$2" in
        \\  host) IFS= read -r key; echo "Let the key in." ;;
        \\  ssh-entries) cat "{0s}/listing" ;;
        \\  *) echo "ravine: There is no group \`$2\`." >&2; exit 2 ;;
        \\esac
    , .{on_host});
    var ssh_buf: sys.PathBuf = undefined;
    const fake = try remote.writeFakeSsh(root, "ssh", body, &ssh_buf);

    const ran = try runHost(data, .{ .sync_ssh = "devbox" }, .{ .home = home, .ssh_path = fake });
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 0), ran.code);
    try testing.expectEqualStrings("", ran.err);
    const asked = try readAll(on_host, "asked");
    defer testing.allocator.free(asked);
    try testing.expectEqualStrings(
        "/home/u/.local/bin/ravine server sign-key --data /srv/ravine\n/home/u/.local/bin/ravine host authorize-key --data /srv/ravine\n/home/u/.local/bin/ravine ssh-entries --data /srv/ravine\n",
        asked,
    );
}

test "sign-key signs one ssh-ed25519 public key from standard input and rejects invalid keys or damaged CA" {
    var root_buf: sys.PathBuf = undefined;
    const root = try tmpRoot(&root_buf);
    defer removeTree(root, 0);
    var data_buf: sys.PathBuf = undefined;
    const data = try subDir(&data_buf, root, "data");

    var laptop = try ssh.keygen.generateFromSeed(testing.allocator, @splat(0x21), 1, "laptop");
    defer laptop.deinit(testing.allocator);

    const stdin = try pipeOf(laptop.public_line);
    defer sys.close(stdin);
    const ran = try runHost(data, .sign_key, .{ .stdin = stdin });
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 0), ran.code);
    try testing.expectEqualStrings("", ran.err);
    try testing.expect(std.mem.startsWith(u8, ran.out, ssh.cert.cert_type_name ++ " "));
    var ca = try ssh.cert.ensureCa(testing.allocator, data);
    defer ca.deinit(testing.allocator);
    try ssh.cert.verifyClientCert(testing.allocator, ran.out, laptop.public_line, ca.public_line);

    // Invalid key exits 1.
    const bad_in = try pipeOf("ssh-rsa AAAA bad\n");
    defer sys.close(bad_in);
    const bad = try runHost(data, .sign_key, .{ .stdin = bad_in });
    defer bad.deinit();
    try testing.expectEqual(@as(u8, 1), bad.code);
    try testing.expectEqualStrings("", bad.out);

    // Damaged CA exits 2.
    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{data});
    try sys.writeFileAtomic(base, ssh.cert.ca_private_name, "corrupt");
    const good_in = try pipeOf(laptop.public_line);
    defer sys.close(good_in);
    const damaged = try runHost(data, .sign_key, .{ .stdin = good_in });
    defer damaged.deinit();
    try testing.expectEqual(@as(u8, 2), damaged.code);
    try testing.expectEqualStrings("", damaged.out);
}
